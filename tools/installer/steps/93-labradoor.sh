# step: link the agent to Labradoor's module `agent` (extra "labradoor"): module key + status address
# Sourced by install-agent.sh (needs lib.sh). Touches only the module's own config in the Labradoor container:
# `lab-admin keygen agent`, `lab-admin config agent url=...`, and the gateway restart lab-admin asks for.

STATUS_PORT=8377
ct() { pct exec "$LAB_CT" -- "$@"; }
dashboard() {
  step "Labradoor module"
  if [[ ",$FEATURES," != *",labradoor,"* ]]; then info "extra 'labradoor' is off: nothing linked"; return 0; fi
  local ids=() id n key from url cur changed=0
  for id in $(pct list 2>/dev/null | awk 'NR>1 && $2=="running"{print $1}'); do
    if pct config "$id" 2>/dev/null | grep -Eq '^tags:.*(^|[ ,;])labradoor([ ,;]|$)'; then ids+=("$id"); fi; done
  n=${#ids[@]}
  if [ "$n" = 0 ]; then info "no running Labradoor container on this node: the agent works without it (re-run after installing Labradoor)"; return 0; fi
  LAB_CT="${LABRADOOR_CTID:-${SAVED[LABRADOOR_CTID]:-${ids[0]}}}"
  [ "$n" = 1 ] || [ -n "${LABRADOOR_CTID:-${SAVED[LABRADOOR_CTID]:-}}" ] || warn "several Labradoor containers (${ids[*]}): using $LAB_CT (other: LABRADOOR_CTID=<id>)"
  if ! ct lab-admin modules 2>/dev/null | grep -q '^agent '; then
    info "Labradoor in container $LAB_CT has no module 'agent' (older release): skipped, the agent works without it"; return 0; fi
  save LABRADOOR_CTID "$LAB_CT"
  from="$(ct sh -c "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1 | head -1" 2>/dev/null || true)"
  # the module key: made in the container, copied to the VM over ssh stdin, never shown. Kept when both sides agree.
  if [ "$(ct sh -c 'sha256sum < /etc/lab/keys/agent.key 2>/dev/null' | awk '{print $1}')" != "$(vm 'sha256sum < ~/.config/labagent/labradoor.key 2>/dev/null' | awk '{print $1}')" ] \
     || ! ct test -s /etc/lab/keys/agent.key; then
    key="$(ct lab-admin keygen agent --force 2>/dev/null | tail -n 1)" || true
    [[ "$key" =~ ^[0-9a-f]{64}$ ]] || die "lab-admin keygen agent failed in container $LAB_CT"
    printf '%s\n' "$key" | vm 'umask 077; mkdir -p ~/.config/labagent && cat > ~/.config/labagent/labradoor.key' || die "copying the module key to the VM failed"
    key=""; changed=1; info "module key created in container $LAB_CT and copied to the VM (never shown)"
  fi
  printf '%s\n' "$from" | vm 'umask 077; cat > ~/.config/labagent/labradoor.from' || die "writing the gateway address to the VM failed"
  vm "bash ~/$RDIR/tools/agent/features/labradoor/enable.sh" 2>&1 | sed 's/^/      /' || warn "the status service did not start on the VM"
  url="http://$AGENT_ADDR:$STATUS_PORT"
  cur="$(ct lab-admin config agent 2>/dev/null | awk '$1=="url"{print $NF}')"
  if [ "$cur" != "$url" ]; then ct lab-admin config agent "url=$url" >/dev/null || die "lab-admin config agent failed in container $LAB_CT"; changed=1; fi
  if [ "$changed" = 1 ]; then ct systemctl restart lab || warn "could not restart the gateway in container $LAB_CT (systemctl restart lab)"; fi
  # reachable from the container? An unsigned request must be refused with 401: that proves both the path and the lock.
  local code=""; for _ in 1 2 3 4 5; do code="$(ct curl -s -o /dev/null -m 5 -w '%{http_code}' "$url/api/status" 2>/dev/null || true)"; [ "$code" = 401 ] && break; sleep 2; done
  if [ "$code" = 401 ]; then ok "Labradoor (container $LAB_CT) shows the agent: module 'agent' -> $url (signed requests only)"
  else warn "container $LAB_CT cannot reach $url (got '${code:-nothing}'): check a firewall between them"; fi
}
