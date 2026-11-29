#!/usr/bin/env bash
# Phase 0, step 2. Run as root on the Proxmox VE host.
# Creates the VM the agent (and later Labradoor) runs in: Debian 13 cloud image, 2 cores, 4 GB, 32 GB, DHCP,
# cloud-init user with your ssh key. The image is checked against Debian's SHA512SUMS before use.
#   VMID=... SSHKEY=/root/ivan.pub bash pve-create-agent-vm.sh
set -euo pipefail

VMID="${VMID:?set VMID to a free id}"
SSHKEY="${SSHKEY:?set SSHKEY to a public key file (e.g. id_ed25519.pub from your PC)}"
NAME="${NAME:-labradoor-agent}"
STORAGE="${STORAGE:-local-lvm}"
BRIDGE="${BRIDGE:-vmbr0}"
CIUSER="${CIUSER:-ivan}"
BASE=https://cloud.debian.org/images/cloud/trixie/latest
IMGNAME=debian-13-genericcloud-amd64.qcow2
IMG="/var/tmp/$IMGNAME"

[ "$(id -u)" = 0 ] || { echo "run as root on the PVE host"; exit 1; }
qm status "$VMID" >/dev/null 2>&1 && { echo "VMID $VMID already exists"; exit 1; }
[ -s "$SSHKEY" ] || { echo "no key in $SSHKEY"; exit 1; }

if [ ! -s "$IMG" ]; then
  curl -fL --proto '=https' -o "$IMG.part" "$BASE/$IMGNAME"
  curl -fsSL --proto '=https' "$BASE/SHA512SUMS" | awk -v f="$IMGNAME" -v p="$IMG.part" '$2==f {print $1"  "p}' > "$IMG.sha"
  [ -s "$IMG.sha" ] || { echo "image not listed in SHA512SUMS"; exit 1; }
  sha512sum -c "$IMG.sha"
  mv "$IMG.part" "$IMG"; rm -f "$IMG.sha"
fi

qm create "$VMID" --name "$NAME" --cores 2 --memory 4096 --cpu host --ostype l26 \
  --net0 "virtio,bridge=$BRIDGE" --scsihw virtio-scsi-single --agent enabled=1 \
  --serial0 socket --vga serial0 --onboot 1 --tags labradoor
qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$IMG,discard=on,ssd=1"
qm resize "$VMID" scsi0 32G
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 \
  --ciuser "$CIUSER" --sshkeys "$SSHKEY" --ipconfig0 ip=dhcp
qm start "$VMID"
echo "VM $VMID started. Its IP: in your router's DHCP list, or after step 3 installs the guest agent:"
echo "  qm guest cmd $VMID network-get-interfaces"
echo "Then: ssh $CIUSER@<ip>"
