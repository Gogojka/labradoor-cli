#!/usr/bin/env bash
# Agent VM, as the login user. Run by install-agent.sh (step 9). Sets up the agent's workspace ~/lab:
# runbook (CLAUDE.md) + settings + guard hook (managed: replaced on every run), inventory/notes (yours: never touched),
# the agent's ssh key for guests it creates, and the commands lab, ask-codex, pve-new-vm. Safe to re-run.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ ! -e /etc/pve ] || { echo "this is the Proxmox host: run in the agent VM"; exit 1; }
[ "$(id -u)" != 0 ] || { echo "run as the VM's login user, not root"; exit 1; }

L="$HOME/lab"; mkdir -p "$L/.claude" "$L/notes" "$L/codex-log" "$HOME/.local/bin"
install -m 644 "$HERE/CLAUDE.md" "$L/CLAUDE.md"
install -m 644 "$HERE/settings.json" "$L/.claude/settings.json"
install -m 755 "$HERE/guard.py" "$L/.claude/guard.py"
for f in lab ask-codex pve-new-vm; do install -m 755 "$HERE/$f" "$HOME/.local/bin/$f"; done
[ -f "$L/inventory.md" ] || printf '# Inventory (kept by the agent)\n\n| VMID | name | IP | service | port | path | since |\n|---|---|---|---|---|---|---|\n' > "$L/inventory.md"
[ -f "$L/.gitignore" ] || printf 'codex-log/\n.claude/settings.local.json\n' > "$L/.gitignore"
if [ ! -d "$L/.git" ]; then git -C "$L" init -q && git -C "$L" add -A && git -C "$L" -c user.name=agent -c user.email=agent@localhost commit -qm "lab workspace"; fi

# The agent's own key for the guests it creates (pve-new-vm puts the public half in), used for user `agent`.
K="$HOME/.ssh/labagent_ed25519"; mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
[ -f "$K" ] || ssh-keygen -q -t ed25519 -N '' -C "labagent@$(hostname)" -f "$K"
C="$HOME/.ssh/config"; touch "$C"; chmod 600 "$C"
grep -q 'labagent_ed25519' "$C" || printf '\n# install-agent.sh: guests created by the agent\nMatch user agent\n  IdentityFile %s\n  StrictHostKeyChecking accept-new\n' "$K" >> "$C"

python3 "$L/.claude/guard.py" --selftest
echo "workspace ~/lab ready; start the agent with: lab"
