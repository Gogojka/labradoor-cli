# step: Proxmox user, role, pool and API token
# Sourced by install-agent.sh (needs lib.sh). 

permissions() {
  step "Proxmox permissions and API token"
  local rot=0; [ "$ROTATE" = 1 ] && rot=1
  run_tool env STORAGE="$STORAGE" TSTORAGE="$SNIP" BRIDGE="$BRIDGE" ROTATE="$rot" ACCESS="$PVE_ACCESS" INSTALLER=1 bash "$T/pve-agent-setup.sh" \
    || die "pve-agent-setup.sh failed (output above)"
  ROTATE=0
  if [ "$PVE_ACCESS" = pool ]; then ok "pool agent, user labagent@pve, role LabAgent; read-only on everything else"
  else ok "user labagent@pve: read-only everywhere (setup: Proxmox access read-only)"; fi
}

