#!/usr/bin/env bash
# Phase 0, step 3. Run in the agent VM as your normal user (uses sudo for apt).
# Installs: guest agent, curl/jq/git/python3/nodejs, Claude Code (official native installer) and Codex CLI
# (npm, pinned). Versions: CLAUDE_VERSION (required), CODEX_VERSION (default below). Safe to re-run: only
# reinstalls a CLI whose version differs.
set -euo pipefail
CODEX_VERSION="${CODEX_VERSION:-0.164.0}"

sudo apt-get update -qq
sudo apt-get install -y -qq qemu-guest-agent curl jq git python3 nodejs npm ca-certificates openssh-client >/dev/null
sudo systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

export PATH="$HOME/.local/bin:$PATH"
grep -q 'HOME/.local/bin' ~/.bashrc || echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc

# Claude Code: native binary into ~/.local/bin, explicit version (the installer checks the binary's checksum).
# The native install updates itself in the background (that is how 2.1.326 became 2.1.332 on first run), so the
# updater is switched off FIRST, for interactive use (settings.json env) and for scripts (~/.bashrc).
: "${CLAUDE_VERSION:?set CLAUDE_VERSION, e.g. 2.1.332}"
mkdir -p ~/.claude
S=~/.claude/settings.json; [ -s "$S" ] || echo '{}' > "$S"
jq '.env = ((.env // {}) + {"DISABLE_AUTOUPDATER": "1"})' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
grep -q DISABLE_AUTOUPDATER ~/.bashrc || echo 'export DISABLE_AUTOUPDATER=1' >> ~/.bashrc
export DISABLE_AUTOUPDATER=1
HAVE="$(claude --version 2>/dev/null | awk '{print $1}' || true)"
if [ "$HAVE" != "$CLAUDE_VERSION" ]; then
  INST="$(mktemp)"; curl -fsSL --proto '=https' -o "$INST" https://claude.ai/install.sh
  bash "$INST" "$CLAUDE_VERSION"; rm -f "$INST"
fi

# Codex: pinned npm package (registry integrity check) into ~/.local, no sudo. --prefix on the command itself:
# `npm config set prefix` was not enough on Debian 13's npm (EACCES on /usr/local).
HAVE="$(codex --version 2>/dev/null | awk '{print $NF}' || true)"
[ "$HAVE" = "$CODEX_VERSION" ] || npm install -g --prefix "$HOME/.local" "@openai/codex@$CODEX_VERSION" --no-fund --no-audit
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
