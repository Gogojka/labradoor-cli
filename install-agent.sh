#!/usr/bin/env bash
# Labradoor CLI: install the AI sysadmin agent. Run as root on a Proxmox VE host, from a clone of this repo:
#   git clone https://github.com/Gogojka/labradoor-cli && bash labradoor-cli/install-agent.sh
# (Upstream's install.sh installs Labradoor itself in a container; this sets up the agent VM.)
#
#   bash install-agent.sh                install (first run: a short setup asks how you want it), or resume / repair
#   bash install-agent.sh configure      change the setup (AI, permissions, safeguards, extras, backups) and apply it
#   --preset=recommended|cautious|lookonly   setup without questions (with -y, or no terminal: recommended)
#   --config=FILE                        answers from a file (KEY=value lines, same keys as install.conf)
#   bash install-agent.sh update         git pull, update the CLIs to tools/install/versions.env, re-check
#   bash install-agent.sh check          read-only checks only
#   bash install-agent.sh quick          git pull, copy the scripts and lab command to the agent VM only (seconds)
#   bash install-agent.sh --full-test    also run the dev test that creates and deletes test guests
#   bash install-agent.sh --rotate-token replace the agent's Proxmox token
#   bash install-agent.sh --allow=167,168 let the agent log in (ssh, root) to these existing guests to change things
#                                        inside them; Proxmox stays read-only for them. --allow=none revokes all.
#   -y / YES=1                           take detected defaults, ask nothing
# Answers can be preset: AGENT_VMID AGENT_NAME AGENT_USER AGENT_IP(dhcp|a.b.c.d/nn) AGENT_GW AGENT_DNS AGENT_CORES
# AGENT_MEM(MB) AGENT_DISK(GB) STORAGE BRIDGE SNIP TEMPLATE_VMID SSH_PUBKEYS(file), and the setup choices: AI PRIMARY
# PERMS SAFEGUARDS PVE_ACCESS FEATURES NOTES_GIT_REMOTE BACKUPS BACKUP_TIME KEEP_BACKUPS VMID_MIN VMID_MAX. They are saved in
# /root/.labradoor-agent/install.conf (no secrets) and reused on the next run. Details: docs/install-agent.md
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="${TOOLS_DIR:-$REPO/tools/install}"                 # TOOLS_DIR / PVE_ETC / LABAGENT_STATE: for tools/dev/test-installer.sh
PVE_ETC="${PVE_ETC:-/etc/pve}"; STATE="${LABAGENT_STATE:-/root/.labradoor-agent}"
CONF="$STATE/install.conf"; LOG="$STATE/install.log"; KEY="$STATE/id_ed25519"; KH="$STATE/known_hosts"
TOKEN_OUT="${LABAGENT_TOKEN_OUT:-/root/labagent-token}"   # where pve-agent-setup.sh puts a NEW token secret
LAB_BIN_DIR="${LAB_BIN_DIR:-/usr/local/bin}"; RDIR='.local/share/labradoor-agent'                   # tools on the VM, relative to the user's home
MODE=install; FULLTEST=0; ROTATE=0; UPDATE_CLIS=0; YES="${YES:-0}"; PRESET_ARG=""
for a in "$@"; do case "$a" in
  update) MODE=update; UPDATE_CLIS=1;; check) MODE=check;; quick) MODE=quick;; configure) MODE=configure;;
  --preset=*) PRESET_ARG="${a#--preset=}";;
  --config=*) CFG="${a#--config=}"; [ -r "$CFG" ] || { echo "cannot read $CFG"; exit 2; }
              while IFS='=' read -r k v; do [[ "$k" =~ ^[A-Z_]+$ ]] && [ -z "${!k:-}" ] && export "$k=$v"; done < "$CFG";; --full-test) FULLTEST=1;; --rotate-token) ROTATE=1;;
  --update-clis) UPDATE_CLIS=1;; -y|--yes) YES=1;; -h|--help) sed -n '2,22p' "$0"; exit 0;;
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


. "$REPO/tools/installer/lib.sh"
. "$REPO/tools/installer/wizard.sh"
for f in "$REPO"/tools/installer/steps/*.sh; do . "$f"; done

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
choices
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
