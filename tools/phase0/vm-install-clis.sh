#!/usr/bin/env bash
# Phase 0, step 3. Run in the agent VM as your normal user (uses sudo for apt).
# Installs: guest agent, curl/jq/git/python3/nodejs, Claude Code (official native installer) and Codex CLI
# (npm, pinned). Versions: CLAUDE_VERSION (default: installer's stable), CODEX_VERSION (default below).
set -euo pipefail
CODEX_VERSION="${CODEX_VERSION:-0.164.0}"

sudo apt-get update -qq
sudo apt-get install -y -qq qemu-guest-agent curl jq git python3 nodejs npm ca-certificates openssh-client >/dev/null
sudo systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

# Claude Code: native binary into ~/.local/bin
curl -fsSL --proto '=https' https://claude.ai/install.sh | bash -s ${CLAUDE_VERSION:-}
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
