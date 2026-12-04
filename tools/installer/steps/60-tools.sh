# steps: copy the tools to the VM; install or update the CLIs
# Sourced by install-agent.sh (needs lib.sh). 

copy_tools() {
  step "Scripts on the agent VM"
  local extra=(); [ ! -f "$REPO/sdk/python/labauth.py" ] || extra=(sdk/python/labauth.py)   # for the Labradoor status extra
  tar -C "$REPO" --exclude=results --exclude=__pycache__ -czf - tools/install tools/agent tools/dev "${extra[@]}" \
    | vm "rm -rf ~/$RDIR.new && mkdir -p ~/$RDIR.new && tar -xzf - -C ~/$RDIR.new && rm -rf ~/$RDIR && mv ~/$RDIR.new ~/$RDIR" \
    || die "copying tools to the VM failed"
  vm "mkdir -p ~/.local/bin && install -m 755 ~/$RDIR/tools/install/pve ~/.local/bin/pve" || die "installing the pve helper failed"
  ok "tools in ~/$RDIR, pve helper in ~/.local/bin"
}

install_clis() {
  step "CLIs on the agent VM"
  vm "UPDATE=$UPDATE_CLIS CLIS=$AI bash ~/$RDIR/tools/install/vm-install-clis.sh" 2>&1 | sed 's/^/      /' \
    || die "installing the CLIs failed (output above)" "re-run; for apt errors check the VM's network"
  ok "$(case "$AI" in both) echo "Claude Code and Codex";; claude) echo "Claude Code";; *) echo Codex;; esac) $( [ "$UPDATE_CLIS" = 1 ] && echo 'at the pinned versions' || echo installed) (auto-update off)"
}
