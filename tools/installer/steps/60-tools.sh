# step: copy tools to the VM, install the CLIs
# Sourced by install-agent.sh (needs lib.sh). 

deploy_tools() {
  step "Tools and CLIs on the agent VM"
  tar -C "$REPO" --exclude=results --exclude=__pycache__ -czf - tools/install tools/agent tools/dev \
    | vm "rm -rf ~/$RDIR.new && mkdir -p ~/$RDIR.new && tar -xzf - -C ~/$RDIR.new && rm -rf ~/$RDIR && mv ~/$RDIR.new ~/$RDIR" \
    || die "copying tools to the VM failed"
  vm "mkdir -p ~/.local/bin && install -m 755 ~/$RDIR/tools/install/pve ~/.local/bin/pve" || die "installing the pve helper failed"
  ok "tools in ~/$RDIR, pve helper in ~/.local/bin"
  [ "$MODE" != quick ] || return 0
  vm "UPDATE=$UPDATE_CLIS bash ~/$RDIR/tools/install/vm-install-clis.sh" 2>&1 | sed 's/^/      /' \
    || die "installing the CLIs failed (output above)" "re-run; for apt errors check the VM's network"
  ok "Claude Code and Codex installed (pinned, auto-update off)"
}

