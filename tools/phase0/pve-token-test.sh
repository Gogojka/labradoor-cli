#!/usr/bin/env bash
# Phase 0, step 5. Run in the agent VM. Proves what the labagent token can and cannot do.
#   PVE_URL=https://<pve-ip>:8006 NODE=<node name> TOKEN_FILE=~/.config/labagent/token bash pve-token-test.sh
# Optional: STORAGE (local-lvm), TSTORAGE (local), BRIDGE (vmbr0), OTHER_VMID (an existing guest NOT in the agent
# pool, e.g. 101: only its effective rights are read, nothing is written), PVE_CACERT (PVE's CA file).
# Creates ONE test container in pool `agent`, starts it, ssh's in, stops and deletes it. Touches nothing else.
set -uo pipefail
PVE_URL="${PVE_URL:?}"; NODE="${NODE:?}"; TOKEN_FILE="${TOKEN_FILE:-$HOME/.config/labagent/token}"
STORAGE="${STORAGE:-local-lvm}"; TSTORAGE="${TSTORAGE:-local}"; BRIDGE="${BRIDGE:-vmbr0}"
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$HERE/results/pve-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"; SUM="$OUT/summary.txt"
TLS=(-k); [ -n "${PVE_CACERT:-}" ] && TLS=(--cacert "$PVE_CACERT")
[ -r "$TOKEN_FILE" ] || { echo "no token file $TOKEN_FILE"; exit 1; }
AUTH="Authorization: PVEAPIToken=$(head -1 "$TOKEN_FILE")"

note() { echo "$*" | tee -a "$SUM"; }
# api METHOD PATH [curl data args...] -> prints "HTTP <code> <body>"
api() { local m="$1" p="$2"; shift 2
  curl -sS "${TLS[@]}" -X "$m" -H "$AUTH" -w '\n%{http_code}' "$@" "$PVE_URL/api2/json$p" \
    | { body="$(cat)"; code="${body##*$'\n'}"; echo "HTTP $code ${body%$'\n'*}"; }; }
code() { echo "$1" | awk '{print $2}'; }
data() { echo "$1" | cut -d' ' -f3- | jq -r "$2" 2>/dev/null; }
wait_task() { local upid="$1" r; for _ in $(seq 1 90); do
    r="$(api GET "/nodes/$NODE/tasks/$(jq -rn --arg u "$upid" '$u|@uri')/status")"
    [ "$(data "$r" .data.status)" = stopped ] && { data "$r" .data.exitstatus; return; }; sleep 2; done; echo timeout; }
[ -z "${PVE_CACERT:-}" ] && note "NOTE: TLS not verified (set PVE_CACERT=/path/to/pve-root-ca.pem for real use)"

r="$(api GET /version)"; note "version: $(code "$r") $(data "$r" .data.version)"
r="$(api GET /cluster/resources)"; note "guests visible to token: $(data "$r" '[.data[]|select(.type=="lxc" or .type=="qemu")|.vmid]|join(",")')"
if [ -n "${OTHER_VMID:-}" ]; then
  # Rights read from /access/permissions: no write is attempted against the guest.
  r="$(api GET "/access/permissions?path=/vms/$OTHER_VMID")"
  P="$(data "$r" '.data["/vms/'"$OTHER_VMID"'"] | keys | join(",")')"
  [ "$(code "$r")" = 200 ] && [ -n "$P" ] || { note "!! could not read rights on $OTHER_VMID: $(code "$r")"; exit 1; }
  note "rights on guest $OTHER_VMID (outside pool): $P"
  echo "$P" | grep -q 'VM.Audit' || { note "!! token cannot even read guest $OTHER_VMID (PVEAuditor on / missing?)"; exit 1; }
  if echo "$P" | grep -qE 'VM\.(Allocate|PowerMgmt|Config|Snapshot|Clone|Backup|Migrate)'; then
    note "!! token can change guest $OTHER_VMID: fix the ACLs"; exit 1; fi
  note "guest $OTHER_VMID: read-only for the token (good)"
fi

r="$(api GET "/nodes/$NODE/storage/$TSTORAGE/content?content=vztmpl")"
TPL="$(data "$r" '[.data[].volid|select(test("debian-13"))]|sort|last // empty')"
note "templates readable: $(code "$r"), debian-13 template: ${TPL:-NONE (on the host: pveam update; pveam download $TSTORAGE debian-13-standard_<ver>_amd64.tar.zst)}"
[ -n "$TPL" ] || exit 1
VMID="$(data "$(api GET /cluster/nextid)" .data)"; note "next free id: $VMID"
[[ "$VMID" =~ ^[0-9]+$ ]] || { note "no valid next id"; exit 1; }

# Cleanup of the ONE test guest this script created, whatever happens (error, Ctrl-C, ssh hang).
CREATED=0
cleanup() {
  [ "$CREATED" = 1 ] || return 0
  CREATED=0
  local cfg; cfg="$(api GET "/nodes/$NODE/lxc/$VMID/config")"
  [ "$(data "$cfg" .data.hostname)" = phase0-test ] || { note "cleanup: $VMID is not phase0-test, left alone"; return 0; }
  api POST "/nodes/$NODE/lxc/$VMID/status/stop" >/dev/null; sleep 3
  local r; r="$(api DELETE "/nodes/$NODE/lxc/$VMID?purge=1&destroy-unreferenced-disks=1")"
  note "cleanup delete: $(code "$r") $(wait_task "$(data "$r" .data)")"
  [ "$(code "$(api GET "/nodes/$NODE/lxc/$VMID/status/current")")" = 200 ] && note "!! $VMID still exists: delete it by hand"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# run_task LABEL METHOD PATH [args] -> 0 only if the HTTP call is 200 AND the task ends with exitstatus OK
run_task() { local label="$1" r st; shift
  r="$(api "$@")"
  if [ "$(code "$r")" != 200 ]; then note "$label: HTTP $(code "$r") $(data "$r" '.errors // .message // empty' | head -c 300)"; return 1; fi
  st="$(wait_task "$(data "$r" .data)")"; note "$label: task $st"; [ "$st" = OK ]; }

ssh-keygen -q -t ed25519 -N '' -C phase0-test -f "$OUT/key"
create() { local extra=("${@:2}"); run_task "$1" POST "/nodes/$NODE/lxc" --data-urlencode "vmid=$VMID" --data-urlencode "ostemplate=$TPL" \
  --data-urlencode "hostname=phase0-test" --data-urlencode "unprivileged=1" --data-urlencode "cores=1" \
  --data-urlencode "memory=512" --data-urlencode "rootfs=$STORAGE:4" \
  --data-urlencode "net0=name=eth0,bridge=$BRIDGE,ip=dhcp" --data-urlencode "ssh-public-keys@$OUT/key.pub" \
  --data-urlencode "tags=agent" "${extra[@]}"; }

if create "create WITHOUT pool (want refused)"; then CREATED=1; note "!! token could create outside the pool"; exit 1; fi
[ "$(code "$(api GET "/nodes/$NODE/lxc/$VMID/status/current")")" = 200 ] && { CREATED=1; note "!! a guest exists after a refused create"; exit 1; }

FEAT=no
if create "create in pool WITH nesting+keyctl" --data-urlencode "pool=agent" --data-urlencode "features=nesting=1,keyctl=1"; then
  FEAT=yes; CREATED=1
else
  [ "$(code "$(api GET "/nodes/$NODE/lxc/$VMID/status/current")")" = 200 ] && { CREATED=1; cleanup; }
  create "create in pool, no features" --data-urlencode "pool=agent" || { note "cannot create in pool: fix rights and re-run"; exit 1; }
  CREATED=1
fi

run_task "start" POST "/nodes/$NODE/lxc/$VMID/status/start" || exit 1
# IP as Proxmox sees it inside this VMID
IP=""; for _ in $(seq 1 30); do
  IP="$(data "$(api GET "/nodes/$NODE/lxc/$VMID/interfaces")" '[.data[]?|select(.name=="eth0")|.inet // empty]|first // empty' | cut -d/ -f1)"
  [ -n "$IP" ] && break; sleep 2; done
note "guest ip (from PVE): ${IP:-not found}"
if [ -n "$IP" ]; then
  sleep 3
  SSHOUT="$(timeout 30 ssh -i "$OUT/key" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$OUT/known_hosts" \
    -o ConnectTimeout=10 -o BatchMode=yes root@"$IP" 'uname -a; id -u' 2>&1)"
  note "ssh into guest: $SSHOUT"
fi
run_task "snapshot" POST "/nodes/$NODE/lxc/$VMID/snapshot" --data-urlencode "snapname=phase0"
run_task "stop" POST "/nodes/$NODE/lxc/$VMID/status/stop"
cleanup
note "features nesting+keyctl allowed for the token: $FEAT"
note "done -> $OUT"
