# step: read-only checks and the summary
# Sourced by install-agent.sh (needs lib.sh). 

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
  cv="-"; xv="-"
  [ "$AI" = codex ] || cv="$(vm 'claude --version 2>/dev/null' | awk '{print $1}')"
  [ "$AI" = claude ] || xv="$(vm 'codex --version 2>/dev/null' | awk '{print $NF}')"
  printf '\n\033[1mSummary\033[0m\n'
  printf '  %-14s %s\n' "Proxmox" "VE $PVEVER, node $NODE, storage $STORAGE, bridge $BRIDGE" \
    "Agent VM" "$AGENT_VMID at $AGENT_ADDR, user $AGENT_USER$( [ "${REUSED:-0}" = 1 ] && echo ' (existing, reused)')" \
    "Setup" "$PRESET: $AI ($PRIMARY works), permissions $PERMS, extras ${FEATURES:-none} (change: install-agent.sh configure)" \
    "Start agent" "lab   (here on the host, or in the VM; e.g. lab 'install n8n')" \
    "Template" "$TEMPLATE_VMID (pool agent; new guests: VMIDs $VMID_MIN-$VMID_MAX)" \
    "CLIs" "Claude Code ${cv:-?}, Codex ${xv:-?} (update: bash install-agent.sh update)" \
    "Checks" "$( [ "${VALID:-0}" = 1 ] && echo 'all passed' || echo 'FAILED: see the lines above')" \
    "Log / answers" "$LOG / $CONF"
  [ ${#WARNINGS[@]} = 0 ] || { printf '\n  Warnings:\n'; printf '   - %s\n' "${WARNINGS[@]}"; }
  [ "${VALID:-0}" = 1 ]
}

