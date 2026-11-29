#!/usr/bin/env bash
# Phase 0, step 1. Run as root on the Proxmox VE host.
# Creates what the AI agent may use and nothing more:
#   pool `agent`, user labagent@pve, role LabAgent on /pool/agent only,
#   PVEDatastoreUser on the disk + template storage, PVESDNUser on the bridge (PVE 8+),
#   API token labagent@pve!lab (inherits the user's narrow rights).
# Idempotent: re-running only fills in what is missing. The token secret is written to
# /root/labagent-token (0600), never printed. Undo: see the end of this file.
set -euo pipefail

STORAGE="${STORAGE:-local-lvm}"     # where agent guests' disks go
TSTORAGE="${TSTORAGE:-local}"       # where LXC templates live
BRIDGE="${BRIDGE:-vmbr0}"
POOL=agent USER=labagent@pve ROLE=LabAgent TOKEN=lab
OUT=/root/labagent-token

[ "$(id -u)" = 0 ] || { echo "run as root on the PVE host"; exit 1; }
command -v pveum >/dev/null || { echo "pveum not found: is this a Proxmox VE host?"; exit 1; }
PVEVER="$(pveversion | sed -n 's#^pve-manager/\([0-9]*\).*#\1#p')"
echo "PVE major version: $PVEVER  storage=$STORAGE templates=$TSTORAGE bridge=$BRIDGE"

PRIVS="VM.Allocate VM.Audit VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType"
PRIVS="$PRIVS VM.Config.Memory VM.Config.Network VM.Config.Options VM.PowerMgmt VM.Snapshot VM.Snapshot.Rollback Pool.Audit"

exists() { pvesh get "$1" >/dev/null 2>&1; }
exists "/pools/$POOL" || pveum pool add "$POOL" --comment "guests the Labradoor AI agent may manage"
if exists "/access/roles/$ROLE"; then
  pveum role modify "$ROLE" --privs "${PRIVS// /,}"
else
  pveum role add "$ROLE" --privs "${PRIVS// /,}"
fi
exists "/access/users/$USER" || pveum user add "$USER" --comment "Labradoor AI agent (token only, no password)"

pveum acl modify "/pool/$POOL" --users "$USER" --roles "$ROLE"
pveum acl modify "/storage/$STORAGE" --users "$USER" --roles PVEDatastoreUser
[ "$TSTORAGE" = "$STORAGE" ] || pveum acl modify "/storage/$TSTORAGE" --users "$USER" --roles PVEDatastoreUser
if [ "${PVEVER:-0}" -ge 8 ]; then
  pveum acl modify "/sdn/zones/localnetwork/$BRIDGE" --users "$USER" --roles PVESDNUser
fi

if exists "/access/users/$USER/token/$TOKEN"; then
  echo "token $USER!$TOKEN already exists; secret not shown again. To rotate: pveum user token remove $USER $TOKEN, then re-run."
else
  umask 077
  pveum user token add "$USER" "$TOKEN" --privsep 0 --comment "labradoor ai agent" --output-format json \
    | perl -MJSON::PP -0777 -ne '$j=decode_json($_); print "$j->{\"full-tokenid\"}=$j->{value}\n"' > "$OUT"
  echo "token written to $OUT (0600). Copy it to the agent VM, then delete it here: shred -u $OUT"
fi

echo
echo "Effective rights of $USER:"
pveum user permissions "$USER" | sed 's/^/  /'

# Undo everything:
#   pveum user token remove labagent@pve lab; pveum user delete labagent@pve
#   pveum role delete LabAgent; pveum pool delete agent   (pool must be empty)
