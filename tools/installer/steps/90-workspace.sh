# step: agent workspace ~/lab, features, host lab command
# Sourced by install-agent.sh (needs lib.sh). 

labradoor() {
  step "Agent workspace and Labradoor"
  # the Claude-app connection is a user service: lingering lets it run with nobody logged in (root, via guest agent)
  qm guest exec "$AGENT_VMID" --timeout 30 -- loginctl enable-linger "$AGENT_USER" >/dev/null 2>&1 \
    || warn "could not enable lingering for $AGENT_USER: the Claude-app connection stops when nobody is logged in"
  vm "bash ~/$RDIR/tools/agent/setup.sh" 2>&1 | sed 's/^/      /' || die "setting up the agent workspace failed (output above)"
  ok "~/lab: runbook, guard hook, lab / ask-codex / pve-new-vm"
  if [ "$MODE" != quick ]; then allow_guests; backup_jobs; fi   # quick: scripts only, no guest access or backup jobs
  # `lab` on the Proxmox host too: opens the agent in the VM over ssh (installer key), so no console login is needed
  local hl="$LAB_BIN_DIR/lab"
  if [ ! -e "$hl" ] || grep -q 'install-agent.sh' "$hl"; then
    cat > "$hl" <<EOF
#!/bin/sh
# written by install-agent.sh: start the homelab agent in VM $AGENT_VMID (lab, or lab "install n8n")
S="ssh -t -i $KEY -o UserKnownHostsFile=$KH -o StrictHostKeyChecking=accept-new $AGENT_USER@$AGENT_ADDR"
rc=0
if [ \$# -eq 0 ]; then \$S .local/bin/lab || rc=\$?
# the request travels base64-encoded: no quoting problems through ssh
else \$S ".local/bin/lab --b64 \$(printf '%s' "\$*" | base64 | tr -d '\\n')" || rc=\$?; fi
# if the session ended abruptly, the terminal can be left in mouse/paste mode (mouse moves type garbage): reset it
printf '\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?1015l\\033[?2004l\\033[?25h'; stty sane 2>/dev/null
exit \$rc
EOF
    chmod 755 "$hl" && ok "command 'lab' on this host opens the agent (VM $AGENT_VMID, $AGENT_ADDR)"
  else warn "$hl exists and is not ours: not replaced"; fi
}

