# step: subscription logins (Claude Code / Codex)
# Sourced by install-agent.sh (needs lib.sh). 

logins() {
  step "Subscription logins"
  [ "$AI" = codex ] || login_one "Claude Code" --claude 'claude' \
    "A Claude session opens on the agent VM. Type /login, choose your Claude subscription (not API key), open the link, paste the code back, then type /exit."
  [ "$AI" = claude ] || login_one "Codex" --codex 'codex login --device-auth' \
    "Codex shows a link and a code: open the link on any device, sign in with ChatGPT, enter the code."
}
login_one() { local what="$1" check="$2" cmd="$3" howto="$4" try
  local out
  if out="$(vmcheck "$check" 2>&1)"; then ok "$what: logged in with your subscription (kept)"; return; fi
  grep 'FAIL' <<<"$out" | sed 's/^ */      /'                    # always show why the check failed
  # Only a missing login is fixed by logging in; any other failure is reported, not answered with a login screen.
  if ! grep -q 'not logged in' <<<"$out"; then warn "$what check failed (lines above), not a login problem"; return; fi
  for try in 1 2; do
    if [ "$HAVE_TTY" != 1 ]; then warn "$what is not logged in. Later: ssh $AGENT_USER@$AGENT_ADDR, run: $cmd"; return; fi
    printf '\n  %s\n  %s\n' "$what login:" "$howto" >&3
    confirm "Start the $what login now?" y || { warn "$what login skipped: re-run install-agent.sh later"; return; }
    vm_tty "$cmd" || true
    info "checking the $what login (up to 2 min)"
    if out="$(vmcheck "$check" 2>&1)"; then ok "$what logged in"; return; fi
    grep 'FAIL' <<<"$out" | sed 's/^ */      /'
    warn "$what check still fails"
  done
}

