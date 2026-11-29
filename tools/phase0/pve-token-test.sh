#!/usr/bin/env bash
# Phase 0, step 5. Run in the agent VM. Proves what the labagent token can and cannot do.
#   PVE_URL=https://<pve-ip>:8006 NODE=<node name> TOKEN_FILE=~/.config/labagent/token bash pve-token-test.sh
# Optional: STORAGE (local-lvm), TSTORAGE (local), BRIDGE (vmbr0), OTHER_VMID (an existing guest NOT in the agent
# pool: only READ against it, expected 403), PVE_CACERT (PVE's CA file; without it TLS is not verified).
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
  r="$(api GET "/nodes/$NODE/lxc/$OTHER_VMID/config")"; note "read config of guest outside pool ($OTHER_VMID): $(code "$r") (want 403)"
fi

r="$(api GET "/nodes/$NODE/storage/$TSTORAGE/content?content=vztmpl")"
TPL="$(data "$r" '[.data[].volid|select(test("debian-13"))]|sort|last // empty')"
note "templates readable: $(code "$r"), debian-13 template: ${TPL:-NONE (on the host: pveam update; pveam download $TSTORAGE debian-13-standard_<ver>_amd64.tar.zst)}"
[ -n "$TPL" ] || exit 1
VMID="$(data "$(api GET /cluster/nextid)" .data)"; note "next free id: $VMID"

ssh-keygen -q -t ed25519 -N '' -C phase0-test -f "$OUT/key"
create() { api POST "/nodes/$NODE/lxc" --data-urlencode "vmid=$1" --data-urlencode "ostemplate=$TPL" \
  --data-urlencode "hostname=phase0-test" --data-urlencode "unprivileged=1" --data-urlencode "cores=1" \
  --data-urlencode "memory=512" --data-urlencode "rootfs=$STORAGE:4" \
  --data-urlencode "net0=name=eth0,bridge=$BRIDGE,ip=dhcp" --data-urlencode "ssh-public-keys@$OUT/key.pub" \
  --data-urlencode "tags=agent" "${@:2}"; }

r="$(create "$VMID")"; note "create WITHOUT pool: $(code "$r") (want 403) $(data "$r" '.errors // .message // empty' | head -c 200)"
if [ "$(code "$r")" = 200 ]; then note "!! token could create outside the pool; cleaning up"; wait_task "$(data "$r" .data)"; api DELETE "/nodes/$NODE/lxc/$VMID?purge=1" >/dev/null; exit 1; fi

r="$(create "$VMID" --data-urlencode "pool=agent" --data-urlencode "features=nesting=1,keyctl=1")"
note "create in pool WITH nesting+keyctl: $(code "$r") $(data "$r" '.errors // .message // empty' | head -c 300)"
FEAT=yes
if [ "$(code "$r")" != 200 ]; then
  FEAT=no
  r="$(create "$VMID" --data-urlencode "pool=agent")"
  note "create in pool, no features: $(code "$r") $(data "$r" '.errors // .message // empty' | head -c 300)"
fi
[ "$(code "$r")" = 200 ] || { note "cannot create in pool: fix rights and re-run"; exit 1; }
note "create task: $(wait_task "$(data "$r" .data)")"

r="$(api POST "/nodes/$NODE/lxc/$VMID/status/start")"; note "start: $(code "$r") $(wait_task "$(data "$r" .data)")"
IP=""; for _ in $(seq 1 30); do
  IP="$(data "$(api GET "/nodes/$NODE/lxc/$VMID/interfaces")" '[.data[]?|select(.name=="eth0")|.inet // empty]|first // empty' | cut -d/ -f1)"
  [ -n "$IP" ] && break; sleep 2; done
note "guest ip: ${IP:-not found}"
if [ -n "$IP" ]; then
  sleep 3
  SSHOUT="$(ssh -i "$OUT/key" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$OUT/known_hosts" \
    -o ConnectTimeout=10 root@"$IP" 'uname -a; id -u; cat /proc/self/status | grep -i ^Seccomp' 2>&1)"
  note "ssh into guest: $SSHOUT"
fi
r="$(api POST "/nodes/$NODE/lxc/$VMID/snapshot" --data-urlencode "snapname=phase0")"; note "snapshot: $(code "$r") $(wait_task "$(data "$r" .data)")"
r="$(api POST "/nodes/$NODE/lxc/$VMID/status/stop")"; note "stop: $(code "$r") $(wait_task "$(data "$r" .data)")"
r="$(api DELETE "/nodes/$NODE/lxc/$VMID?purge=1&destroy-unreferenced-disks=1")"; note "delete: $(code "$r") $(wait_task "$(data "$r" .data)")"
note "features nesting+keyctl allowed for the token: $FEAT"
note "done -> $OUT"
