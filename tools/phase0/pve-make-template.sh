#!/usr/bin/env bash
# Phase 0b. Run as root on the Proxmox VE host, after pve-agent-setup.sh (needs pool `agent`).
# Builds the template the agent clones new VMs from: Debian 13 cloud image (SHA512-checked), cloud-init drive,
# vendor data that installs qemu-guest-agent on first boot (so the agent gets the VM's IP from the API), in pool
# `agent`. No user, key or tags baked in: the agent sets ciuser/sshkeys/ipconfig/tags per clone.
#   bash pve-make-template.sh                 (VMID 9000; override with VMID=...)
#   REBUILD=1 bash pve-make-template.sh       (replaces an existing template made by this script)
set -euo pipefail
VMID="${VMID:-9000}"; STORAGE="${STORAGE:-local-lvm}"; BRIDGE="${BRIDGE:-vmbr0}"; SNIP="${SNIP:-local}"
NAME=debian13-template
BASE=https://cloud.debian.org/images/cloud/trixie/latest
IMGNAME=debian-13-genericcloud-amd64.qcow2; IMG="/var/tmp/$IMGNAME"

[ "$(id -u)" = 0 ] || { echo "run as root on the PVE host"; exit 1; }
pvesh get /pools/agent >/dev/null 2>&1 || { echo "pool agent missing: run pve-agent-setup.sh first"; exit 1; }
if qm status "$VMID" >/dev/null 2>&1; then
  CONF="$(qm config "$VMID")"
  if [ "${REBUILD:-0}" = 1 ] && grep -q "^name: $NAME$" <<<"$CONF" && grep -q '^template: 1$' <<<"$CONF"; then
    echo "removing old template $VMID ($NAME)"; qm destroy "$VMID" --purge 1
  else echo "VMID $VMID already exists (REBUILD=1 replaces it only if it is $NAME and a template)"; exit 1; fi
fi

# Checksum checked on every run, cached image included; a mismatch means re-download.
SUM="$(curl -fsSL --proto '=https' "$BASE/SHA512SUMS" | awk -v f="$IMGNAME" '$2==f {print $1}')"
[ -n "$SUM" ] || { echo "image not listed in SHA512SUMS"; exit 1; }
if ! { [ -s "$IMG" ] && echo "$SUM  $IMG" | sha512sum -c --quiet - 2>/dev/null; }; then
  curl -fL --proto '=https' -o "$IMG.part" "$BASE/$IMGNAME"
  echo "$SUM  $IMG.part" | sha512sum -c -; mv "$IMG.part" "$IMG"
fi

# Vendor data snippet (needs 'snippets' content on $SNIP; added if missing).
CONTENT="$(pvesh get "/storage/$SNIP" --output-format json | perl -MJSON::PP -0777 -ne 'print decode_json($_)->{content}')"
case ",$CONTENT," in *,snippets,*) ;; *) echo "enabling snippets on storage $SNIP"; pvesm set "$SNIP" --content "$CONTENT,snippets";; esac
SNIPDIR="$(pvesm path "$SNIP:snippets/agent-vendor.yaml" | xargs dirname)"; mkdir -p "$SNIPDIR"
cat > "$SNIPDIR/agent-vendor.yaml" <<'YAML'
#cloud-config
packages: [qemu-guest-agent]
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
YAML

qm create "$VMID" --name "$NAME" --cores 2 --memory 2048 --cpu host --ostype l26 \
  --net0 "virtio,bridge=$BRIDGE" --scsihw virtio-scsi-single --agent enabled=1 \
  --serial0 socket --vga serial0 --pool agent
qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$IMG,discard=on,ssd=1"
qm resize "$VMID" scsi0 8G
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 --ipconfig0 ip=dhcp \
  --cicustom "vendor=$SNIP:snippets/agent-vendor.yaml"
qm template "$VMID"
echo "template $VMID ($NAME) ready in pool agent"
