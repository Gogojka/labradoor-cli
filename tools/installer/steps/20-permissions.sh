# step: Proxmox user, role, pool and API token
# Sourced by install-agent.sh (needs lib.sh). 

permissions() {
  step "Proxmox permissions and API token"
  local rot=0; [ "$ROTATE" = 1 ] && rot=1
  run_tool env STORAGE="$STORAGE" TSTORAGE="$SNIP" BRIDGE="$BRIDGE" ROTATE="$rot" INSTALLER=1 bash "$T/pve-agent-setup.sh" \
    || die "pve-agent-setup.sh failed (output above)"
  ROTATE=0
  ok "pool agent, user labagent@pve, role LabAgent; read-only on everything else"
}

