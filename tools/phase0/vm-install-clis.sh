#!/usr/bin/env bash
# Phase 0, step 3. Run in the agent VM as your normal user (uses sudo for apt).
# Installs: guest agent, curl/jq/git/python3/nodejs, Claude Code (official native installer) and Codex CLI
# (npm, pinned). Versions: CLAUDE_VERSION (required), CODEX_VERSION (default below).
set -euo pipefail
CODEX_VERSION="${CODEX_VERSION:-0.164.0}"

sudo apt-get update -qq
sudo apt-get install -y -qq qemu-guest-agent curl jq git python3 nodejs npm ca-certificates openssh-client >/dev/null
sudo systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

# Claude Code: native binary into ~/.local/bin, explicit version (the installer checks the binary's checksum)
: "${CLAUDE_VERSION:?set CLAUDE_VERSION (e.g. the version 'claude --version' shows on your PC)}"
INST="$(mktemp)"; curl -fsSL --proto '=https' -o "$INST" https://claude.ai/install.sh
bash "$INST" "$CLAUDE_VERSION"; rm -f "$INST"
# Codex: pinned npm package (registry integrity check), user-local prefix, no sudo
npm config set prefix "$HOME/.local" >/dev/null
npm install -g "@openai/codex@$CODEX_VERSION" --no-fund --no-audit

grep -q 'HOME/.local/bin' ~/.bashrc || echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
export PATH="$HOME/.local/bin:$PATH"
echo
claude --version
codex --version
cat <<'EOF'

Now log in with your SUBSCRIPTIONS (no API keys):
  claude              -> /login, pick "Claude account with subscription"; or: claude setup-token
  codex login --device-auth   (pick "Sign in with ChatGPT")
Check:
  codex login status          must say ChatGPT
  env | grep -E 'ANTHROPIC|OPENAI'   must print nothing
Then run spike.sh.
EOF
