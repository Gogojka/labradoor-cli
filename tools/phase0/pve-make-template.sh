#!/usr/bin/env bash
# Phase 0b. Run as root on the Proxmox VE host, after pve-agent-setup.sh (needs pool `agent`).
# Builds the template the agent clones new VMs from: Debian 13 cloud image (SHA512-checked), cloud-init drive,
# guest agent flag, in pool `agent`. No user or key baked in: the agent sets ciuser/sshkeys/ipconfig per clone.
#   bash pve-make-template.sh          (VMID 9000, override with VMID=...)
set -euo pipefail
VMID="${VMID:-9000}"; STORAGE="${STORAGE:-local-lvm}"; BRIDGE="${BRIDGE:-vmbr0}"
BASE=https://cloud.debian.org/images/cloud/trixie/latest
IMGNAME=debian-13-genericcloud-amd64.qcow2; IMG="/var/tmp/$IMGNAME"

[ "$(id -u)" = 0 ] || { echo "run as root on the PVE host"; exit 1; }
qm status "$VMID" >/dev/null 2>&1 && { echo "VMID $VMID already exists"; exit 1; }
pvesh get /pools/agent >/dev/null 2>&1 || { echo "pool agent missing: run pve-agent-setup.sh first"; exit 1; }

if [ ! -s "$IMG" ]; then
  curl -fL --proto '=https' -o "$IMG.part" "$BASE/$IMGNAME"
  curl -fsSL --proto '=https' "$BASE/SHA512SUMS" | awk -v f="$IMGNAME" -v p="$IMG.part" '$2==f {print $1"  "p}' > "$IMG.sha"
  [ -s "$IMG.sha" ] || { echo "image not listed in SHA512SUMS"; exit 1; }
  sha512sum -c "$IMG.sha"; mv "$IMG.part" "$IMG"; rm -f "$IMG.sha"
fi

qm create "$VMID" --name debian13-template --cores 2 --memory 2048 --cpu host --ostype l26 \
  --net0 "virtio,bridge=$BRIDGE" --scsihw virtio-scsi-single --agent enabled=1 \
  --serial0 socket --vga serial0 --tags agent --pool agent
qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$IMG,discard=on,ssd=1"
qm resize "$VMID" scsi0 8G
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 --ipconfig0 ip=dhcp
qm template "$VMID"
echo "template $VMID ready in pool agent"
