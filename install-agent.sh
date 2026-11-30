#!/usr/bin/env bash
# Labradoor CLI: install the AI sysadmin agent. Run as root on a Proxmox VE host, from a clone of this repo:
#   git clone https://github.com/Gogojka/labradoor-cli && bash labradoor-cli/install-agent.sh
# (Upstream's install.sh installs Labradoor itself in a container; this sets up the agent VM.)
#
#   bash install-agent.sh                install, or resume / repair an existing install (safe to re-run)
#   bash install-agent.sh update         git pull, update the CLIs to tools/install/versions.env, re-check
#   bash install-agent.sh check          read-only checks only
#   bash install-agent.sh quick          git pull, copy the scripts and lab command to the agent VM only (seconds)
#   bash install-agent.sh --full-test    also run the dev test that creates and deletes test guests
#   bash install-agent.sh --rotate-token replace the agent's Proxmox token
#   bash install-agent.sh --allow=167,168 let the agent log in (ssh, root) to these existing guests to change things
#                                        inside them; Proxmox stays read-only for them. --allow=none revokes all.
#   -y / YES=1                           take detected defaults, ask nothing
# Answers can be preset: AGENT_VMID AGENT_NAME AGENT_USER AGENT_IP(dhcp|a.b.c.d/nn) AGENT_GW AGENT_DNS AGENT_CORES
# AGENT_MEM(MB) AGENT_DISK(GB) STORAGE BRIDGE SNIP TEMPLATE_VMID SSH_PUBKEYS(file). They are saved in
# /root/.labradoor-agent/install.conf (no secrets) and reused on the next run. Details: docs/install-agent.md
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="${TOOLS_DIR:-$REPO/tools/install}"                 # TOOLS_DIR / PVE_ETC / LABAGENT_STATE: for tools/dev/test-installer.sh
PVE_ETC="${PVE_ETC:-/etc/pve}"; STATE="${LABAGENT_STATE:-/root/.labradoor-agent}"
CONF="$STATE/install.conf"; LOG="$STATE/install.log"; KEY="$STATE/id_ed25519"; KH="$STATE/known_hosts"
TOKEN_OUT="${LABAGENT_TOKEN_OUT:-/root/labagent-token}"   # where pve-agent-setup.sh puts a NEW token secret
LAB_BIN_DIR="${LAB_BIN_DIR:-/usr/local/bin}"; KEEP_BACKUPS="${KEEP_BACKUPS:-3}"; RDIR='.local/share/labradoor-agent'                   # tools on the VM, relative to the user's home
MODE=install; FULLTEST=0; ROTATE=0; UPDATE_CLIS=0; YES="${YES:-0}"
for a in "$@"; do case "$a" in
  update) MODE=update; UPDATE_CLIS=1;; check) MODE=check;; quick) MODE=quick;; --full-test) FULLTEST=1;; --rotate-token) ROTATE=1;;
  --update-clis) UPDATE_CLIS=1;; -y|--yes) YES=1;; -h|--help) sed -n '2,17p' "$0"; exit 0;;
  --allow=*) ALLOW_GUESTS="${a#--allow=}"; [[ "$ALLOW_GUESTS" =~ ^(none|[0-9]+(,[0-9]+)*)$ ]] \
               || { echo "--allow=ID,ID,... or --allow=none"; exit 2; };;
  *) echo "unknown argument: $a (see --help)"; exit 2;; esac; done

# Right machine, right user: checked before anything is written. The usual mistake is running it in the agent VM.
if ! { command -v pveversion >/dev/null && [ -d "$PVE_ETC/nodes" ]; }; then
  echo "install-agent.sh runs on the Proxmox VE host, as root. This machine ($(hostname 2>/dev/null)) is not a Proxmox host."
  PVEHOST=""; [ -r "$HOME/.config/labagent/env" ] && PVEHOST="$(sed -n 's#^PVE_URL=https://\([^:/]*\).*#\1#p' "$HOME/.config/labagent/env")"
  if [ -d "$HOME/.local/share/labradoor-agent" ] || [ -r "$HOME/.config/labagent/env" ] || [ "$(hostname 2>/dev/null)" = labradoor-agent ]; then
    echo "It looks like the agent VM. The installer reaches this VM itself over ssh."; fi
  echo "On the Proxmox host:"
  echo "  ssh root@${PVEHOST:-<proxmox-host>}"
  echo "  git clone https://github.com/Gogojka/labradoor-cli   # or: git -C labradoor-cli pull"
  echo "  bash labradoor-cli/install-agent.sh $*"
  exit 1
fi
[ "$(id -u)" = 0 ] || { echo "install-agent.sh needs root on the Proxmox host: sudo -i, then bash $0 $*"; exit 1; }

umask 077; mkdir -p "$STATE"
exec 3>&1 4>&2                                        # 3/4: the real terminal (logins bypass the log)
exec > >(tee -a "$LOG") 2>&1
echo "=== $(date -Is) install-agent.sh $* (mode $MODE)" >> "$LOG"
HAVE_TTY=0; { : </dev/tty; } 2>/dev/null && [ "$YES" != 1 ] && HAVE_TTY=1

# ---------- output
STEP=0; NSTEPS=10; [ "$MODE" = check ] && NSTEPS=4; [ "$MODE" = quick ] && NSTEPS=5; CUR=start; WARNINGS=(); DIED=""
step() { STEP=$((STEP+1)); CUR="$1"; printf '\n\033[1m[%d/%d] %s\033[0m\n' "$STEP" "$NSTEPS" "$1"; }
ok()   { printf '  \033[32mok\033[0m  %s\n' "$*"; }
info() { printf '  ..  %s\n' "$*"; }
warn() { printf '  \033[33m!!\033[0m  %s\n' "$*"; WARNINGS+=("$*"); }
die()  { DIED=1; printf '\n\033[31mERROR\033[0m in "%s": %s\n' "$CUR" "$1"; [ -z "${2:-}" ] || printf '  fix:  %s\n' "$2"
         printf '  then: bash %s   (re-running resumes; nothing done so far is repeated or lost)\n  log:  %s\n' "$0" "$LOG"; exit 1; }
trap 'rc=$?; [ $rc = 0 ] || [ -n "$DIED" ] || printf "\n\033[31mFAILED\033[0m in \"%s\" (exit %s). Re-run to resume. Log: %s\n" "$CUR" "$rc" "$LOG"' EXIT

# ---------- answers: env wins, then the saved answer, then the detected default (asked only with a terminal)
declare -A SAVED=()
if [ -f "$CONF" ]; then while IFS='=' read -r k v; do [[ "$k" =~ ^[A-Z_]+$ ]] && SAVED[$k]="$v"; done < "$CONF"; fi
save() { printf -v "$1" '%s' "$2"; SAVED[$1]="$2"; local k
  { for k in "${!SAVED[@]}"; do printf '%s=%s\n' "$k" "${SAVED[$k]}"; done; } > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"; }
setting() { local k="$1" def="$2" q="$3" v
  if [ -n "${!k:-}" ]; then v="${!k}"
  elif [ -n "${SAVED[$k]:-}" ]; then v="${SAVED[$k]}"
  elif [ "$HAVE_TTY" = 1 ]; then read -r -p "  $q [$def]: " v </dev/tty || true; v="${v:-$def}"
  else v="$def"; fi
  save "$k" "$v"; }
# pick VAR "candidates" default question: asks only when there is a real choice (more than one candidate)
pick() { local k="$1" c="$2" def="$3" q="$4"
  if [ -z "${!k:-}" ] && [ -z "${SAVED[$k]:-}" ] && [ "$(wc -w <<<"$c")" -le 1 ]; then save "$k" "$def"; else setting "$k" "$def" "$q"; fi; }
confirm() { local q="$1" def="${2:-y}" a
  [ "$HAVE_TTY" = 1 ] || { [ "$def" = y ]; return; }
  read -r -p "  $q [$( [ "$def" = y ] && echo Y/n || echo y/N )]: " a </dev/tty || true
  a="${a:-$def}"; [[ "$a" =~ ^[Yy] ]]; }

# ---------- Proxmox helpers (host side; perl JSON::PP is always there on PVE, jq is not)
guests() { pvesh get /cluster/resources --type vm --output-format json | perl -MJSON::PP -0777 -ne \
  'for (@{decode_json($_)}) { print join("\t", map { $_ // "" } @$_{qw(vmid type name template pool tags node status)}), "\n" }'; }
vmid_used() { local f; guests | awk -F'\t' -v id="$1" '$1==id{f=1} END{exit !f}' && return 0
  for f in "$PVE_ETC"/nodes/*/qemu-server/"$1".conf "$PVE_ETC"/nodes/*/lxc/"$1".conf; do [ -e "$f" ] && return 0; done; return 1; }
qmconf() { qm config "$AGENT_VMID" 2>/dev/null | sed -n "s/^$1: //p" || true; }
vm_ip() { qm_ip "$AGENT_VMID"; }
qm_ip() { qm guest cmd "$1" network-get-interfaces 2>/dev/null | perl -MJSON::PP -0777 -ne '
  for my $i (@{decode_json($_)}) { next if $i->{name} =~ /^(lo|docker|br-|veth)/;
    for (@{$i->{"ip-addresses"}||[]}) { if ($_->{"ip-address-type"} eq "ipv4") { print $_->{"ip-address"}; exit } } }' 2>/dev/null || true; }
run_tool() { info "$*"; "$@" 2>&1 | sed 's/^/      /'; return "${PIPESTATUS[0]}"; }

# ---------- agent VM access (installer key; dedicated known_hosts; the remote side gets PATH + no auto-update)
SSHO=(-i "$KEY" -o UserKnownHostsFile="$KH" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -o LogLevel=ERROR)
vm()     { ssh "${SSHO[@]}" -o BatchMode=yes "$AGENT_USER@$AGENT_ADDR" "export PATH=\$HOME/.local/bin:\$PATH DISABLE_AUTOUPDATER=1; $*"; }
# vmcheck ARGS: the repo's CURRENT vm-validate.sh, streamed to the VM (check mode copies nothing, so an old copy
# on the VM must never be what runs)
vmcheck() { vm "f=\$(mktemp); cat > \$f; bash \$f $* </dev/null; r=\$?; rm -f \$f; exit \$r" < "$REPO/tools/install/vm-validate.sh"; }
vm_tty() { local rc=0   # full-screen programs (claude) can leave the terminal in raw mode: always restore it
  ssh -t "${SSHO[@]}" "$AGENT_USER@$AGENT_ADDR" "export PATH=\$HOME/.local/bin:\$PATH DISABLE_AUTOUPDATER=1; $*" </dev/tty >&3 2>&4 || rc=$?
  stty sane </dev/tty 2>/dev/null || true; printf '\n' >&3; return $rc; }

# ======================================================================================================
preflight() {
  step "Proxmox host"
  [ "$(id -u)" = 0 ] || die "must run as root" "sudo -i, then re-run"
  { command -v pveversion >/dev/null && [ -d "$PVE_ETC/nodes" ]; } \
    || die "this is not a Proxmox VE host" "run install-agent.sh on the Proxmox host itself (not in the agent VM or on your PC)"
  PVEVER="$(pveversion | sed -n 's#^pve-manager/\([0-9.]*\).*#\1#p')"; PVEMAJ="${PVEVER%%.*}"
  [ "${PVEMAJ:-0}" -ge 8 ] || die "Proxmox VE ${PVEVER:-?} is not supported" "upgrade to PVE 8 or 9"
  NODE="$(hostname -s)"; [ -d "$PVE_ETC/nodes/$NODE" ] || die "no node directory for '$NODE'" "hostname must match the Proxmox node name"
  ok "Proxmox VE $PVEVER, node $NODE"

  local need=() c; for c in curl perl openssl ssh ssh-keygen sha512sum tar; do command -v "$c" >/dev/null || need+=("$c"); done
  [ ${#need[@]} = 0 ] || apt_host curl perl openssl openssh-client coreutils tar
  perl -MJSON::PP -e1 2>/dev/null || apt_host perl-modules
  ok "host tools present"

  local br brs; br="$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')"
  brs="$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*//' | grep '^vmbr' || true)"
  [[ "$br" == vmbr* ]] || br="$(head -1 <<<"$brs")"
  pick BRIDGE "$brs" "${br:-vmbr0}" "Network bridge for the agent and its guests ($(tr '\n' ' ' <<<"$brs"))"
  ip link show "$BRIDGE" >/dev/null 2>&1 || die "bridge $BRIDGE not found" "BRIDGE=<name> bash install-agent.sh"
  HOST_CIDR="$(ip -4 -o addr show dev "$BRIDGE" | awk '{print $4; exit}')"; HOST_IP="${HOST_CIDR%/*}"
  [ -n "$HOST_IP" ] || die "the host has no IPv4 address on $BRIDGE" "pick the bridge that carries the LAN: BRIDGE=..."
  GW_DEF="$(ip -4 route show default | awk '{print $3; exit}')"
  DNS_DEF="$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  ok "network: $BRIDGE, host $HOST_CIDR, gateway ${GW_DEF:-none}"

  local st; st="$(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')"
  local def; def="$(grep -xE 'local-lvm|local-zfs' <<<"$st" | head -1)"; def="${def:-$(head -1 <<<"$st")}"
  [ -n "$def" ] || die "no active storage for VM disks" "enable 'Disk image' content on a storage"
  pick STORAGE "$st" "$def" "Storage for VM disks ($(tr '\n' ' ' <<<"$st"))"
  grep -qx "$STORAGE" <<<"$st" || die "storage $STORAGE cannot hold VM disks" "STORAGE=<one of: $(tr '\n' ' ' <<<"$st")>"
  local dirs; dirs="$(pvesm status 2>/dev/null | awk 'NR>1 && $2=="dir" && $3=="active"{print $1}')"
  pick SNIP "$dirs" "$(grep -x local <<<"$dirs" || head -1 <<<"$dirs")" "Directory storage for cloud-init snippets ($(tr '\n' ' ' <<<"$dirs"))"
  [ -n "$SNIP" ] || die "no directory storage for cloud-init snippets" "SNIP=<a dir storage>"
  STORE_FREE_GB="$(pvesm status 2>/dev/null | awk -v s="$STORAGE" '$1==s{printf "%d", $6/1048576}')"
  MEM_FREE_MB="$(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || true)"
  ok "storage $STORAGE (${STORE_FREE_GB:-?} GB free), snippets on $SNIP, ${MEM_FREE_MB:-?} MB RAM available"
}

apt_host() {   # only when a host tool is missing; handles the no-subscription enterprise repo (HTTP 401)
  info "installing on the host: $*"
  if ! apt-get update -qq 2>"$STATE/apt.err"; then
    if grep -qiE '401|enterprise' "$STATE/apt.err"; then
      warn "apt cannot use the Proxmox enterprise repository (no subscription)"
      confirm "Switch this host to the pve-no-subscription repository?" y \
        || die "apt update failed (enterprise repo)" "disable the enterprise repo by hand, or install: $*"
      fix_repos; apt-get update -qq 2>"$STATE/apt.err" || die "apt update still fails: $(tail -1 "$STATE/apt.err")" "check /etc/apt/sources.list.d"
    else die "apt update failed: $(tail -1 "$STATE/apt.err")" "check the host's network and apt sources"; fi
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null || die "apt install $* failed"
}
fix_repos() {
  local d=/etc/apt/sources.list.d f cn; cn="$(. /etc/os-release; echo "$VERSION_CODENAME")"
  for f in "$d"/*.list; do [ -f "$f" ] && grep -q enterprise.proxmox.com "$f" && sed -i '/enterprise.proxmox.com/s/^deb /# deb /' "$f"; done
  for f in "$d"/*.sources; do [ -f "$f" ] && grep -q enterprise.proxmox.com "$f" || continue
    if grep -q '^Enabled:' "$f"; then sed -i 's/^Enabled:.*/Enabled: no/' "$f"; else echo 'Enabled: no' >> "$f"; fi; done
  if ! grep -rqs 'pve-no-subscription' /etc/apt/sources.list "$d"; then
    if [ "$PVEMAJ" -ge 9 ]; then printf 'Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: %s\nComponents: pve-no-subscription\nSigned-By: /usr/share/keyrings/proxmox-archive-keyring.gpg\n' "$cn" > "$d/proxmox.sources"
    else echo "deb http://download.proxmox.com/debian/pve $cn pve-no-subscription" > "$d/pve-no-subscription.list"; fi
  fi
  ok "enterprise repo disabled, pve-no-subscription enabled"
}

# ======================================================================================================
permissions() {
  step "Proxmox permissions and API token"
  local rot=0; [ "$ROTATE" = 1 ] && rot=1
  run_tool env STORAGE="$STORAGE" TSTORAGE="$SNIP" BRIDGE="$BRIDGE" ROTATE="$rot" INSTALLER=1 bash "$T/pve-agent-setup.sh" \
    || die "pve-agent-setup.sh failed (output above)"
  ROTATE=0
  ok "pool agent, user labagent@pve, role LabAgent; read-only on everything else"
}

template() {
  step "Debian 13 template"
  local id="${TEMPLATE_VMID:-${SAVED[TEMPLATE_VMID]:-9000}}" line name tpl pool
  while :; do
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"
    [ -z "$line" ] && ! vmid_used "$id" && break
    name="$(cut -f3 <<<"$line")"; tpl="$(cut -f4 <<<"$line")"; pool="$(cut -f5 <<<"$line")"   # cut keeps empty fields
    if [ "$name" = debian13-template ] && [ "$tpl" = 1 ] && [ "$pool" = agent ]; then break; fi
    warn "VMID $id is used by '${name:-another guest}': not touching it, trying $((id+1))"; id=$((id+1))
  done
  save TEMPLATE_VMID "$id"
  if [ -n "$line" ]; then
    if qm config "$id" | grep -q '^cicustom:.*agent-vendor.yaml'; then ok "template $id exists (reused)"; return; fi
    info "template $id has no guest-agent vendor data: rebuilding it"
    run_tool env VMID="$id" STORAGE="$STORAGE" BRIDGE="$BRIDGE" SNIP="$SNIP" REBUILD=1 bash "$T/pve-make-template.sh" \
      || die "could not rebuild template $id" "it may have linked clones; remove them or set TEMPLATE_VMID=<free id>"
  else
    run_tool env VMID="$id" STORAGE="$STORAGE" BRIDGE="$BRIDGE" SNIP="$SNIP" bash "$T/pve-make-template.sh" \
      || die "could not build template $id"
  fi
  ok "template $id ready"
}

# ======================================================================================================
agent_vm() {
  step "Agent VM"
  [ -s "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C "labradoor-installer@$NODE" -f "$KEY"
  local id="${AGENT_VMID:-${SAVED[AGENT_VMID]:-}}" found n line
  if [ -z "$id" ]; then
    found="$(guests | awk -F'\t' '$2=="qemu" && ($3=="labradoor-agent" || $6 ~ /(^|;)labradoor-agent(;|$)/){print $1}')"
    n="$(wc -w <<<"$found")"
    [ "$n" -le 1 ] || die "several agent VMs found: $(tr '\n' ' ' <<<"$found")" "pick one: AGENT_VMID=<id> bash install-agent.sh"
    if [ "$n" = 1 ]; then
      confirm "Found agent VM $found ($(guests | awk -F'\t' -v id="$found" '$1==id{print $3}')). Use it (nothing in it is reset)?" y \
        || die "not using VM $found" "AGENT_VMID=<new free id> to create another"
      id="$found"
    fi
  fi
  if [ -n "$id" ] && qm status "$id" >/dev/null 2>&1; then
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"
    [ "$(cut -f2 <<<"$line")" = qemu ] || die "guest $id is not a VM" "AGENT_VMID=<the agent VM>"
    # Identity is checked every run, saved id or not: a deleted agent VM's id may belong to another guest now.
    if [ "$(cut -f3 <<<"$line")" != labradoor-agent ] && ! [[ "$(cut -f6 <<<"$line")" =~ (^|;)labradoor-agent(;|$) ]]; then
      die "VMID $id is '$(cut -f3 <<<"$line")', not an agent VM" "choose a free AGENT_VMID, or name/tag that VM labradoor-agent"
    fi
    save AGENT_VMID "$id"; REUSED=1
    AGENT_USER="${AGENT_USER:-${SAVED[AGENT_USER]:-$(qmconf ciuser)}}"
    setting AGENT_USER "${AGENT_USER:-agent}" "Login user on VM $id"
    if [ "$(qm status "$id" | awk '{print $2}')" != running ]; then
      [ "$MODE" != check ] || die "VM $id is not running (check mode changes nothing)" "qm start $id, then re-run check"
      [ "$MODE" != quick ] || die "VM $id is not running" "qm start $id, then re-run quick"
      info "starting VM $id"; qm start "$id" >/dev/null
    fi
    ok "using existing VM $id ($(cut -f3 <<<"$line")), user $AGENT_USER"
    return
  fi
  [ -z "$id" ] || ! vmid_used "$id" || die "VMID $id is used on another node" "choose another AGENT_VMID"
  [ "$MODE" != check ] && [ "$MODE" != quick ] || die "no agent VM found" "run without '$MODE' to create one"

  REUSED=0
  setting AGENT_VMID "${id:-$(pvesh get /cluster/nextid)}" "VMID for the new agent VM"
  vmid_used "$AGENT_VMID" && die "VMID $AGENT_VMID is already used" "AGENT_VMID=<free id>"
  setting AGENT_NAME labradoor-agent "VM name"
  setting AGENT_USER agent "Login user (cloud-init, passwordless sudo)"
  [[ "$AGENT_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid user name '$AGENT_USER'"
  setting AGENT_IP dhcp "Address: 'dhcp', or static a.b.c.d/${HOST_CIDR#*/}"
  local ipcfg=ip=dhcp
  if [ "$AGENT_IP" != dhcp ]; then
    [[ "$AGENT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] || die "'$AGENT_IP' is not an IPv4 address" "AGENT_IP=dhcp or a.b.c.d/nn"
    [[ "$AGENT_IP" == */* ]] || save AGENT_IP "$AGENT_IP/${HOST_CIDR#*/}"
    setting AGENT_GW "$GW_DEF" "Gateway"; setting AGENT_DNS "${DNS_DEF:-$AGENT_GW}" "DNS server"
    check_ip_free "${AGENT_IP%/*}"
    ipcfg="ip=$AGENT_IP,gw=$AGENT_GW"
  fi
  setting AGENT_CORES 2 "CPU cores"; setting AGENT_MEM 4096 "Memory (MB)"; setting AGENT_DISK 32 "Disk (GB)"
  [ -z "${MEM_FREE_MB:-}" ] || [ "$MEM_FREE_MB" -ge $((AGENT_MEM + 512)) ] || warn "only ${MEM_FREE_MB} MB RAM available for a ${AGENT_MEM} MB VM"
  [ -z "${STORE_FREE_GB:-}" ] || [ "$STORE_FREE_GB" -ge $((AGENT_DISK + 10)) ] \
    || die "storage $STORAGE has ${STORE_FREE_GB} GB free, need $((AGENT_DISK + 10))" "AGENT_DISK=<smaller> or STORAGE=<other>"

  local keys="$STATE/agent-keys.pub" src="${SSH_PUBKEYS:-/root/.ssh/authorized_keys}"
  { cat "$KEY.pub"; [ ! -r "$src" ] || grep -E '^(ssh-|ecdsa-|sk-)' "$src" || true; } | sort -u > "$keys"
  info "ssh keys for the VM: installer key + $(($(wc -l < "$keys") - 1)) from $src"
  run_tool env VMID="$AGENT_VMID" NAME="$AGENT_NAME" CIUSER="$AGENT_USER" SSHKEY="$keys" IPCFG="$ipcfg" \
    NAMESERVER="${AGENT_DNS:-}" CORES="$AGENT_CORES" MEMORY="$AGENT_MEM" DISK="$AGENT_DISK" STORAGE="$STORAGE" \
    BRIDGE="$BRIDGE" SNIP="$SNIP" bash "$T/pve-create-agent-vm.sh" || die "could not create VM $AGENT_VMID"
  ok "VM $AGENT_VMID created and started"
}

check_ip_free() {   # before creating anything: not the host, not in any guest's config, not answering on the LAN
  local ip="$1" re hit; re="ip=${1//./\\.}(/|,|\$)"
  [ "$ip" != "$HOST_IP" ] || die "$ip is this Proxmox host" "AGENT_IP=<free address>"
  hit="$(grep -rlsE "$re" "$PVE_ETC"/nodes/*/qemu-server/ "$PVE_ETC"/nodes/*/lxc/ 2>/dev/null | xargs -rn1 basename | tr '\n' ' ' || true)"
  if [ -n "$hit" ]; then
    die "$ip is configured on another guest ($hit)" "AGENT_IP=<free address>"
  fi
  if ping -c 2 -W 1 "$ip" >/dev/null 2>&1 || ip neigh show "$ip" 2>/dev/null | grep -qE 'REACHABLE|STALE|DELAY'; then
    die "$ip already answers on the network" "AGENT_IP=<free address> (or reserve one in your router's DHCP)"
  fi
  ok "$ip is free"
}

connect() {
  step "SSH to the agent VM"
  local i
  info "waiting for the VM's address (guest agent)"
  AGENT_ADDR=""
  for i in $(seq 1 60); do AGENT_ADDR="$(vm_ip)"; [ -n "$AGENT_ADDR" ] && break; sleep 5; done
  if [ -z "$AGENT_ADDR" ] && [ "${AGENT_IP:-dhcp}" != dhcp ]; then AGENT_ADDR="${AGENT_IP%/*}"; fi
  [ -n "$AGENT_ADDR" ] || die "no address for VM $AGENT_VMID after 5 min" "check the VM's console (qm terminal $AGENT_VMID); qemu-guest-agent must run in it"
  ok "VM $AGENT_VMID at $AGENT_ADDR"
  for i in $(seq 1 30); do vm true 2>/dev/null && break
    # check mode retries too (sshd may still be starting) but never adds keys
    if [ "$i" = 1 ] && [ "${REUSED:-0}" = 1 ] && [ "$MODE" != check ]; then add_key_via_agent; continue; fi; sleep 5; done
  vm true 2>/dev/null || die "ssh $AGENT_USER@$AGENT_ADDR with the installer key fails" "is AGENT_USER right? add $KEY.pub to ~$AGENT_USER/.ssh/authorized_keys in the VM"
  # Right machine? The VM reports the SMBIOS UUID Proxmox gave VM $AGENT_VMID (an IP conflict would show here).
  local want got; want="$(qmconf smbios1 | sed -n 's/.*uuid=\([0-9a-fA-F-]*\).*/\1/p')"
  got="$(vm 'sudo -n cat /sys/class/dmi/id/product_uuid' 2>/dev/null || true)"
  [ -n "$got" ] || die "user $AGENT_USER has no passwordless sudo on the VM" "in the VM: echo '$AGENT_USER ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/$AGENT_USER"
  [ -z "$want" ] || [ "${want,,}" = "${got,,}" ] || die "$AGENT_ADDR is not VM $AGENT_VMID (SMBIOS UUID differs): IP conflict?" "fix the address conflict, then re-run"
  vm '[ ! -e /etc/pve ]' || die "$AGENT_ADDR is a Proxmox host, not the agent VM"
  ok "ssh $AGENT_USER@$AGENT_ADDR works and it is VM $AGENT_VMID"
}

add_key_via_agent() {   # existing VM: authorize the installer key through the guest agent (no password needed)
  local pub; pub="$(cat "$KEY.pub")"
  info "authorizing the installer key in VM $AGENT_VMID via the guest agent"
  qm guest exec "$AGENT_VMID" --timeout 30 -- sh -c "h=\$(getent passwd '$AGENT_USER' | cut -d: -f6); [ -n \"\$h\" ] || exit 3
    mkdir -p \"\$h/.ssh\"; touch \"\$h/.ssh/authorized_keys\"; grep -qxF '$pub' \"\$h/.ssh/authorized_keys\" || echo '$pub' >> \"\$h/.ssh/authorized_keys\"
    chown -R '$AGENT_USER': \"\$h/.ssh\"; chmod 700 \"\$h/.ssh\"; chmod 600 \"\$h/.ssh/authorized_keys\"" 2>&1 \
    | grep -q '"exitcode" *: *0' || warn "could not add the key via the guest agent (user $AGENT_USER exists?)"
}

# ======================================================================================================
deploy_tools() {
  step "Tools and CLIs on the agent VM"
  tar -C "$REPO" --exclude=results --exclude=__pycache__ -czf - tools/install tools/agent tools/dev \
    | vm "rm -rf ~/$RDIR.new && mkdir -p ~/$RDIR.new && tar -xzf - -C ~/$RDIR.new && rm -rf ~/$RDIR && mv ~/$RDIR.new ~/$RDIR" \
    || die "copying tools to the VM failed"
  vm "mkdir -p ~/.local/bin && install -m 755 ~/$RDIR/tools/install/pve ~/.local/bin/pve" || die "installing the pve helper failed"
  ok "tools in ~/$RDIR, pve helper in ~/.local/bin"
  [ "$MODE" != quick ] || return 0
  vm "UPDATE=$UPDATE_CLIS bash ~/$RDIR/tools/install/vm-install-clis.sh" 2>&1 | sed 's/^/      /' \
    || die "installing the CLIs failed (output above)" "re-run; for apt errors check the VM's network"
  ok "Claude Code and Codex installed (pinned, auto-update off)"
}

credentials() {
  step "Proxmox token and certificate on the VM"
  local sans fqdn url hosts=""; fqdn="$(hostname -f 2>/dev/null || hostname)"
  sans="$(openssl x509 -in "$PVE_ETC/local/pve-ssl.pem" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' | sed 's/^ *//')"
  if grep -qx "IP Address:$HOST_IP" <<<"$sans"; then url="https://$HOST_IP:8006"
  elif grep -qx "DNS:$fqdn" <<<"$sans"; then url="https://$fqdn:8006"; hosts="$HOST_IP $fqdn"
  elif grep -qx "DNS:$NODE" <<<"$sans"; then url="https://$NODE:8006"; hosts="$HOST_IP $NODE"
  else die "the Proxmox certificate names neither $HOST_IP nor $fqdn" "pvecm updatecerts --force, then re-run"; fi
  [ -z "$hosts" ] || vm "grep -qxF '$hosts' /etc/hosts || echo '$hosts' | sudo -n tee -a /etc/hosts >/dev/null"
  vm 'umask 077; mkdir -p ~/.config/labagent && cat > ~/.config/labagent/pve-root-ca.pem' < "$PVE_ETC/pve-root-ca.pem" \
    || die "copying the CA certificate failed"
  # Static addresses for the guests the agent creates: a range outside the router's DHCP pool (asked once).
  local net="${HOST_IP%.*}"
  setting GUEST_IPS dhcp "Static IP range for new guests, outside your router's DHCP pool (e.g. $net.200-$net.249), or dhcp"
  if [ "$GUEST_IPS" != dhcp ]; then
    local a="${GUEST_IPS%%-*}" b="${GUEST_IPS#*-}"
    [[ "$GUEST_IPS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}-([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [ "${a%.*}" = "${b%.*}" ] \
      && [ "${a##*.}" -le "${b##*.}" ] && [ "${b##*.}" -le 254 ] \
      || die "GUEST_IPS '$GUEST_IPS' is not a range like $net.200-$net.249 (same /24)" "GUEST_IPS=a.b.c.X-a.b.c.Y bash install-agent.sh, or GUEST_IPS=dhcp"
    [ "${a%.*}" = "$net" ] || warn "range $GUEST_IPS is not in the host's network $HOST_CIDR"
  fi
  printf '%s\n' "# written by install-agent.sh (no secrets)" "PVE_URL=$url" "PVE_NODE=$NODE" \
    'PVE_CACERT=$HOME/.config/labagent/pve-root-ca.pem' 'TOKEN_FILE=$HOME/.config/labagent/token' "POOL=agent" \
    "STORAGE=$STORAGE" "BRIDGE=$BRIDGE" "TEMPLATE_VMID=$TEMPLATE_VMID" "VMID_MIN=300" "VMID_MAX=399" \
    "GATEWAY=$GW_DEF" "DNS=${DNS_DEF:-}" "PREFIX=${HOST_CIDR#*/}" "GUEST_IPS=$GUEST_IPS" | vm 'umask 077; cat > ~/.config/labagent/env' || die "writing the agent env failed"
  ok "CA + env on the VM: $url, TLS verified with the Proxmox CA"

  local tcheck="--token"
  if [ -s "$TOKEN_OUT" ]; then push_token
  elif vmcheck "$tcheck" >/dev/null 2>&1; then ok "existing token on the VM works (kept)"; return
  else
    warn "the VM has no working Proxmox token, and its secret cannot be read back from Proxmox"
    confirm "Create a new token (the old one stops working)?" y || die "no working token" "bash install-agent.sh --rotate-token"
    run_tool env STORAGE="$STORAGE" TSTORAGE="$SNIP" BRIDGE="$BRIDGE" ROTATE=1 INSTALLER=1 bash "$T/pve-agent-setup.sh" \
      || die "token rotation failed"
    push_token
  fi
  vmcheck "$tcheck" | sed 's/^/      /' || die "the token does not work from the VM (checks above)" "re-run with --rotate-token"
  shred -u "$TOKEN_OUT" 2>/dev/null || rm -f "$TOKEN_OUT"
  ok "token works from the VM; host copy shredded"
}
push_token() {
  vm 'umask 077; mkdir -p ~/.config/labagent && cat > ~/.config/labagent/token.new && mv ~/.config/labagent/token.new ~/.config/labagent/token' \
    < "$TOKEN_OUT" || die "copying the token to the VM failed" "the new token is still in $TOKEN_OUT; re-run"
  info "token copied over ssh (never shown)"
}

logins() {
  step "Subscription logins"
  login_one "Claude Code" --claude 'claude' \
    "A Claude session opens on the agent VM. Type /login, choose your Claude subscription (not API key), open the link, paste the code back, then type /exit."
  login_one "Codex" --codex 'codex login --device-auth' \
    "Codex shows a link and a code: open the link on any device, sign in with ChatGPT, enter the code."
}
login_one() { local what="$1" check="$2" cmd="$3" howto="$4" try
  local out
  if out="$(vmcheck "$check" 2>&1)"; then ok "$what: logged in with your subscription (kept)"; return; fi
  grep 'FAIL' <<<"$out" | sed 's/^ */      /'                    # always show why the check failed
  # Only a missing login is fixed by logging in; any other failure is reported, not answered with a login screen.
  if ! grep -q 'not logged in' <<<"$out"; then warn "$what check failed (lines above), not a login problem"; return; fi
  for try in 1 2; do
    if [ "$HAVE_TTY" != 1 ]; then warn "$what is not logged in. Later: ssh $AGENT_USER@$AGENT_ADDR, run: $cmd"; return; fi
    printf '\n  %s\n  %s\n' "$what login:" "$howto" >&3
    confirm "Start the $what login now?" y || { warn "$what login skipped: re-run install-agent.sh later"; return; }
    vm_tty "$cmd" || true
    info "checking the $what login (up to 2 min)"
    if out="$(vmcheck "$check" 2>&1)"; then ok "$what logged in"; return; fi
    grep 'FAIL' <<<"$out" | sed 's/^ */      /'
    warn "$what check still fails"
  done
}

labradoor() {
  step "Agent workspace and Labradoor"
  # the Claude-app connection is a user service: lingering lets it run with nobody logged in (root, via guest agent)
  qm guest exec "$AGENT_VMID" --timeout 30 -- loginctl enable-linger "$AGENT_USER" >/dev/null 2>&1 \
    || warn "could not enable lingering for $AGENT_USER: the Claude-app connection stops when nobody is logged in"
  vm "bash ~/$RDIR/tools/agent/setup.sh" 2>&1 | sed 's/^/      /' || die "setting up the agent workspace failed (output above)"
  ok "~/lab: runbook, guard hook, lab / ask-codex / pve-new-vm"
  if [ "$MODE" != quick ]; then allow_guests; backup_jobs; fi   # quick: scripts only, no guest access or backup jobs
  # `lab` on the Proxmox host too: opens the agent in the VM over ssh (installer key), so no console login is needed
  local hl="$LAB_BIN_DIR/lab"
  if [ ! -e "$hl" ] || grep -q 'install-agent.sh' "$hl"; then
    cat > "$hl" <<EOF
#!/bin/sh
# written by install-agent.sh: start the homelab agent in VM $AGENT_VMID (lab, or lab "install n8n")
S="ssh -t -i $KEY -o UserKnownHostsFile=$KH -o StrictHostKeyChecking=accept-new $AGENT_USER@$AGENT_ADDR"
rc=0
if [ \$# -eq 0 ]; then \$S .local/bin/lab || rc=\$?
# the request travels base64-encoded: no quoting problems through ssh
else \$S ".local/bin/lab --b64 \$(printf '%s' "\$*" | base64 | tr -d '\\n')" || rc=\$?; fi
# if the session ended abruptly, the terminal can be left in mouse/paste mode (mouse moves type garbage): reset it
printf '\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?1015l\\033[?2004l\\033[?25h'; stty sane 2>/dev/null
exit \$rc
EOF
    chmod 755 "$hl" && ok "command 'lab' on this host opens the agent (VM $AGENT_VMID, $AGENT_ADDR)"
  else warn "$hl exists and is not ours: not replaced"; fi
}

# ---------- existing guests the owner opened to the agent (ssh as root inside; Proxmox rights unchanged)
GUEST_SCRIPT='set -e
if ! command -v sshd >/dev/null 2>&1 && [ ! -x /usr/sbin/sshd ]; then
  if command -v apt-get >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server >/dev/null
  elif command -v apk >/dev/null 2>&1; then apk add -q openssh && rc-update add sshd default >/dev/null && rc-service sshd start >/dev/null
  else echo "no sshd and no apt/apk to install it"; exit 3; fi
fi
mkdir -p /root/.ssh && chmod 700 /root/.ssh && touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
grep -qxF "$K" /root/.ssh/authorized_keys || echo "$K" >> /root/.ssh/authorized_keys
systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1 || service ssh start >/dev/null 2>&1 || true'
REVOKE_SCRIPT='[ -f /root/.ssh/authorized_keys ] && sed -i "/ labagent@/d" /root/.ssh/authorized_keys; true'
guest_run() {   # guest_run TYPE ID SCRIPT K -> runs SCRIPT as root inside the guest (pct exec / guest agent)
  if [ "$1" = lxc ]; then pct exec "$2" -- env K="$4" sh -c "$3"
  else qm guest exec "$2" --timeout 300 -- env K="$4" sh -c "$3" | perl -MJSON::PP -0777 -ne \
      '$j=decode_json($_); print $j->{"out-data"}//""; print $j->{"err-data"}//""; exit($j->{exitcode}//1)'; fi; }
guest_ip() {
  if [ "$1" = lxc ]; then pct exec "$2" -- sh -c "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1 | head -1" 2>/dev/null || true
  else qm_ip "$2"; fi; }
allow_guests() {
  local want="${ALLOW_GUESTS:-${SAVED[ALLOW_GUESTS]:-}}" before="${SAVED[ALLOW_GUESTS]:-}" pub id line type name st ip rows=""
  [ -n "$want$before" ] || return 0
  [ "$want" = none ] && want=""
  pub="$(vm 'cat ~/.ssh/labagent_ed25519.pub')" || die "agent key missing on the VM"
  for id in ${before//,/ }; do   # revoked: in the old list, not in the new one
    [[ ",$want," == *",$id,"* ]] && continue
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"; [ -n "$line" ] || continue
    if guest_run "$(cut -f2 <<<"$line")" "$id" "$REVOKE_SCRIPT" "" >/dev/null 2>&1; then ok "guest $id: agent access removed"
    else warn "guest $id: could not remove the agent key (guest stopped?)"; fi
  done
  for id in ${want//,/ }; do
    line="$(guests | awk -F'\t' -v id="$id" '$1==id')"
    [ -n "$line" ] || { warn "guest $id not found: skipped"; continue; }
    type="$(cut -f2 <<<"$line")"; name="$(cut -f3 <<<"$line")"; st="$(cut -f8 <<<"$line")"
    { [ "$id" != "$AGENT_VMID" ] && [ "$(cut -f4 <<<"$line")" != 1 ]; } || { warn "guest $id is the agent VM or a template: skipped"; continue; }
    [ "$(cut -f7 <<<"$line")" = "$NODE" ] || { warn "guest $id is on node $(cut -f7 <<<"$line"): run the installer there"; continue; }
    [ "$st" = running ] || { warn "guest $id ($name) is not running: skipped (start it, re-run)"; continue; }
    if ! guest_run "$type" "$id" "$GUEST_SCRIPT" "$pub" 2>&1 | sed 's/^/      /'; then
      warn "guest $id ($name): could not set up ssh access$( [ "$type" = qemu ] && echo ' (needs qemu-guest-agent running in it)')"; continue; fi
    ip="$(guest_ip "$type" "$id")"
    [ -n "$ip" ] || { warn "guest $id ($name): key added but no IPv4 address found"; continue; }
    rows+="$id $name $ip root"$'\n'; ok "guest $id ($name, $ip): agent can ssh in as root"
  done
  save ALLOW_GUESTS "${want:-none}"
  # the VM's list + ssh config section, rewritten every run (empty list = no access)
  printf '%s' "$rows" | vm 'umask 077; cat > ~/.config/labagent/guests' || die "writing the guest list failed"
  printf '%s' "$rows" | vm 'c=~/.ssh/config; touch $c; sed -i "/^# BEGIN labagent guests/,/^# END labagent guests/d" $c
    { echo "# BEGIN labagent guests"; while read -r id n ip u; do [ -n "$ip" ] && printf "Host %s %s\n  HostName %s\n  User root\n  IdentityFile ~/.ssh/labagent_ed25519\n  StrictHostKeyChecking accept-new\n" "$n" "$ip" "$ip"; done; echo "# END labagent guests"; } >> $c' \
    || die "writing the ssh config failed"
}

# ---------- nightly backups of the agent VM and everything in pool agent (Proxmox jobs, no AI involved)
backup_jobs() {
  local st have
  st="$(pvesm status -content backup 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')"
  pick BACKUP_STORAGE "$st" "$(grep -x local <<<"$st" || head -1 <<<"$st")" "Storage for nightly backups ($(tr '\n' ' ' <<<"$st"))"
  [ -n "$BACKUP_STORAGE" ] || { warn "no storage allows backups: nightly backup not set up (enable 'VZDump backup file' on a storage)"; return 0; }
  # "comment<TAB>id<TAB>prune" per existing job
  have="$(pvesh get /cluster/backup --output-format json 2>/dev/null | perl -MJSON::PP -0777 -ne \
    'print join("\n", map { join("\t", $_->{comment} // "", $_->{id} // "", $_->{"prune-backups"} // "") } @{decode_json($_)})' 2>/dev/null || true)"
  bjob "labradoor-agent: agent VM $AGENT_VMID" --vmid "$AGENT_VMID"
  bjob "labradoor-agent: pool agent" --pool agent
  # Labradoor itself (upstream installer: container tagged "labradoor"), small, worth a nightly copy
  # every one on this node; not those in pool agent (already in the pool job)
  local lid; for lid in $(guests | awk -F'\t' -v n="$NODE" '$2=="lxc" && $7==n && $5!="agent" && $6 ~ /(^|;)labradoor(;|$)/ {print $1}'); do
    bjob "labradoor-agent: Labradoor CT $lid" --vmid "$lid"; done
}
bjob() {   # bjob COMMENT TARGET-ARGS...: create once, identified by its comment
  local c="$1" row id prune; shift
  row="$(awk -F'\t' -v c="$c" '$1==c' <<<"$have" | head -1)"
  if [ -n "$row" ]; then
    id="$(cut -f2 <<<"$row")"; prune="$(cut -f3 <<<"$row")"
    # older installs kept 7: on a small system disk that can fill it; keep KEEP_BACKUPS (default 3)
    if [ -n "$id" ] && [ "$prune" != "keep-last=$KEEP_BACKUPS" ]; then
      pvesh set "/cluster/backup/$id" --prune-backups "keep-last=$KEEP_BACKUPS" >/dev/null \
        && ok "backup job now keeps $KEEP_BACKUPS: $c" || warn "could not change retention of: $c"
    else ok "nightly backup exists: $c"; fi
    return
  fi
  pvesh create /cluster/backup --schedule "02:30" --storage "$BACKUP_STORAGE" --mode snapshot --compress zstd \
    --prune-backups "keep-last=$KEEP_BACKUPS" --enabled 1 --comment "$c" "$@" >/dev/null \
    && ok "nightly backup 02:30 to $BACKUP_STORAGE, last $KEEP_BACKUPS kept: $c" || warn "could not create the backup job: $c"
}

validate() {
  step "Checks"
  VALID=0
  if vmcheck --all | sed 's/^/    /'; then VALID=1; fi
  if [ "$FULLTEST" = 1 ]; then
    info "dev test: creates and deletes test guests in pool agent"
    local other; other="$(guests | awk -F'\t' -v a="$AGENT_VMID" '$5!="agent" && $1!=a && $4!=1 {print $1; exit}')"
    if ! vm "OTHER_VMID=${other:-$AGENT_VMID} bash ~/$RDIR/tools/dev/pve-token-test.sh" | sed 's/^/    /'; then VALID=0; fi
  fi
}

summary() {
  local cv xv
  cv="$(vm 'claude --version 2>/dev/null' | awk '{print $1}')"; xv="$(vm 'codex --version 2>/dev/null' | awk '{print $NF}')"
  printf '\n\033[1mSummary\033[0m\n'
  printf '  %-14s %s\n' "Proxmox" "VE $PVEVER, node $NODE, storage $STORAGE, bridge $BRIDGE" \
    "Agent VM" "$AGENT_VMID at $AGENT_ADDR, user $AGENT_USER$( [ "${REUSED:-0}" = 1 ] && echo ' (existing, reused)')" \
    "Start agent" "lab   (here on the host, or in the VM; e.g. lab 'install n8n')" \
    "Template" "$TEMPLATE_VMID (pool agent; new guests: VMIDs 300-399)" \
    "CLIs" "Claude Code ${cv:-?}, Codex ${xv:-?} (update: bash install-agent.sh update)" \
    "Checks" "$( [ "${VALID:-0}" = 1 ] && echo 'all passed' || echo 'FAILED: see the lines above')" \
    "Log / answers" "$LOG / $CONF"
  [ ${#WARNINGS[@]} = 0 ] || { printf '\n  Warnings:\n'; printf '   - %s\n' "${WARNINGS[@]}"; }
  [ "${VALID:-0}" = 1 ]
}

# ======================================================================================================
if { [ "$MODE" = update ] || [ "$MODE" = quick ]; } && [ -z "${LABAGENT_REEXEC:-}" ]; then
  CUR=update
  if git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$REPO" pull --ff-only || die "git pull failed" "resolve local changes in $REPO"
  else warn "$REPO is not a git clone: update it by hand"; fi
  ARGS=(); [ "$MODE" = update ] && ARGS=(--update-clis)
  for a in "$@"; do [ "$a" = update ] || ARGS+=("$a"); done   # keep every other option
  LABAGENT_REEXEC=1 exec bash "$REPO/install-agent.sh" "${ARGS[@]}"
fi

preflight
if [ "$MODE" = check ]; then
  agent_vm; connect; TEMPLATE_VMID="${SAVED[TEMPLATE_VMID]:-9000}"; validate; summary; exit $?
fi
if [ "$MODE" = quick ]; then   # script changes only: no Proxmox setup, template, CLI install or login checks
  agent_vm; connect; deploy_tools; labradoor
  printf '
  Done: scripts and lab updated on VM %s. Full re-check: bash install-agent.sh update
' "$AGENT_VMID"; exit 0
fi
permissions
template
agent_vm
connect
deploy_tools
credentials
logins
labradoor
validate
summary
