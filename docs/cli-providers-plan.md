# Plan: an AI sysadmin for the homelab, on Claude Code and Codex CLI

Status: draft 4 (2026-11-29). Simplified: broad access, three safeguards. Fork: Gogojka/labradoor-cli, upstream:
ebjerk01/labradoor. Draft 3 (typed MCP tools, plan envelopes, approval records) is in git history.

## Goal

Say "install n8n" and the agent creates a guest on Proxmox, installs and configures the service, verifies it and
reports back, on its own. It runs on the owner's Claude and ChatGPT subscriptions through the official CLIs, with no
API billing. It may: run shell commands, create and manage VMs/containers, install software, manage Docker and
networking, use the internet, troubleshoot, change existing services when asked, and use Codex when useful.

## Three safeguards (the only restrictions)

| safeguard | hard limit (outside the AI) | speed bump (outside the AI) |
|---|---|---|
| **1. Destructive operations on existing VMs or data ask first** | Proxmox token: full rights on pool `agent`, read-only on everything else. It cannot stop, change or delete 101/167/168. Backups of existing guests (owner's vzdump job). | `guard` hook asks before destroy/wipe/delete commands anywhere (`qm/pct destroy`, `rm -r` outside temp/agent dirs, `mkfs`, `dd of=/dev`, `lvremove`, `zfs destroy`, `docker volume rm`, `compose down -v`, `DROP DATABASE` …), including inside `ssh host '…'` |
| **2. Public exposure asks first** | The agent holds no Cloudflare, router, UniFi or public-DNS credentials. Exposure goes through Labradoor's existing proposals (owner clicks). | `guard` asks before tunnels and forwards (`cloudflared`, `ngrok`, `tailscale funnel`, `ssh -R`, `upnpc` …) |
| **3. Credentials stay private** | Tokens scoped so a leak is bounded (above). Secrets in `~/.config/labagent/` (0600), never in a repo. `gitleaks` pre-commit/pre-push on the VM. | `guard` asks before commands that print secret files; Labradoor redacts transcripts and logs |

Everything else runs without asking. The guard is a Claude Code `PreToolUse` hook: deterministic code, not the model,
so it applies whatever a web page or downloaded file told the model. It is a pattern list, not a sandbox: the hard
limits above are what hold if it is fooled. Web pages, downloads and command output are data (`CLAUDE.md` says so;
the guard and token don't depend on it).

## Hard rules (kept)

1. **No API billing, no silent fallback.** CLIs run with `ANTHROPIC_*`, `OPENAI_API_KEY`, `OPENAI_BASE_URL`,
   `CODEX_API_KEY`, `CLAUDE_CODE_USE_*` removed; every run checks `apiKeySource: none` (Claude) and
   `forced_login_method=chatgpt` (Codex). Wrong mode → error, never a switch.
2. **The API provider stays** in Labradoor, used only when selected.
3. **Owner only.**
4. **Secrets stay out of Git.**
5. **Small diff against upstream.**

## Design

### Agent = Claude Code on the agent VM

- VM 200 `labradoor-agent` (done). Claude Code with its normal tools (Bash, files, web), permission mode
  `bypassPermissions`, the `guard` hook, and `--strict-mcp-config` (no claude.ai connectors: phase 0 finding).
- `~/lab/` on the VM: `CLAUDE.md` runbook (conventions below), `inventory.md` the agent keeps current, one notes
  file per deployed service. Local git, never pushed (or pushed only after gitleaks, to a private repo).
- Conventions in the runbook: new guests in pool `agent`, tag `agent`, VMIDs 300–399; default target is a Debian 13
  VM cloned from template 9000 (cloud-init, agent's SSH key); Docker Compose for apps; snapshot before changing a
  guest; first-login details in the guest, not in chat; report what was done and how to undo it.
- Proxmox access: `pve` helper (curl + token, `pve get /nodes/pve2/qemu`, `pve post …`), no root SSH to the host.
- Existing guests: the agent reads them through the API. To change a service inside one, the owner adds the agent's
  SSH key to that guest (opt-in per guest); the guard still applies.

### Codex

`ask-codex` on the VM (bash, same pattern as `claude-projects/claude-codex/ask-codex.ps1`, which stays untouched):
Claude calls it for a second opinion, a review or a stuck problem. Codex runs `exec` in `read-only` sandbox (its
shell is outside Claude's guard, so it reads and advises; Claude acts). MCP tools for Codex, if ever needed, are
approved one by one (`mcp_servers.<s>.tools.<t>.approval_mode="approve"`, phase 0). ChatGPT usage limits are low:
Codex is occasional, never on the critical path.

### Labradoor

Chat UI and phone access on top of the same agent. `connectors/ai/providers/claude_cli.py` runs `claude -p
--output-format stream-json --resume <session>` with the same tools, hook and runbook; events map onto the existing
`Turn`/`/live` polling (phase 0 proved streaming, resume, long tool calls and cancel). When the guard asks in a
headless turn, the turn ends with "needs approval: <command>", the UI shows a button, and the click allows that exact
command once and resumes the turn. Exposure keeps using `propose_action` with today's DNS/NPM/Cloudflare routes.

### Remote access

VPN only (Tailscale or WireGuard). Until Labradoor's provider exists: SSH + tmux, or Claude Code Remote Control, from
the phone. Nothing exposed to the internet.

## Fastest path

| step | what | done when |
|---|---|---|
| 0a | VM, CLIs, spike | **done** (results below) |
| 0b | **done**. Proxmox token + template, done by `install-agent.sh` ([install-agent.md](install-agent.md)); `--full-test` runs the real token test | token creates/clones in pool `agent`, reads but cannot change anything else |
| 1 | **built** (installer step 9): `pve` + `pve-new-vm`, `guard` hook (+ selftest), `~/lab/CLAUDE.md` runbook, `ask-codex`, `lab`; gitleaks later (nothing is pushed from ~/lab yet) | interactive `claude` on the VM: "install n8n" → VM cloned, n8n answers on its port; guard asks on a test `qm destroy 101` |
| 2 | Labradoor `claude` provider with approval buttons | same from the Labradoor chat, approvals from the phone over VPN |
| 3 | exposure via proposals, Codex in the loop, usage/limits on the usage page | n8n at its domain after one approval |
| later | Codex as chat provider, workspaces, images | — |

Step 1 gives a working sysadmin without touching Labradoor's code. Every step that needs setup adds it to
`install-agent.sh`; every installation problem found is fixed there (and in its mock test), not worked around by hand. Each step: Claude builds, Codex reviews the diff.

## Dropped from draft 3, and why

Lab MCP server with typed tools (`pve_create_guest`, `guest_exec`, `http_check`, `host_exec`), deployment-plan
envelopes, approval records, per-turn MCP secrets, per-guest firewall profiles, VMID/MAC/host-key binding,
deployments table. They existed to keep the CLI's own shell off; with broad access by choice, Proxmox ACLs and the
guard hook give the three safeguards for a fraction of the code. The agent still writes a short plan before a
deployment, as a runbook habit, not an approval gate.

## To confirm in step 1

- Guard hook: `PreToolUse` deny/ask still fires under `bypassPermissions`; how "ask" behaves in `-p` (headless).
- Debian 13 cloud-init template clone with the token's rights (`VM.Clone`).
- Subscription terms for headless use on a home server (ask both supports; if no, switch that provider deliberately).

## Phase 0a results (2026-11-29, Claude Code 2.1.326, Codex 0.164.0)

- Claude: subscription auth (`apiKeySource: none`); MCP; tool denial; resume; web tools; 150 s tool call not timed
  out; SIGTERM to the process group leaves nothing.
- Claude loads the claude.ai account's connectors (Spotify, Docs …) unless `--strict-mcp-config` is given.
- Codex: ChatGPT auth; resume stays read-only; no network in the read-only sandbox; MCP calls need per-tool
  `approval_mode="approve"` under exec (others still refused).

## Phase 0b results (2026-11-30, PVE 9.2.2, via install-agent.sh --full-test)

- Token: create outside pool refused (403); clone of template 9000 into pool, tags after, start, guest-agent IP,
  ssh, snapshot, stop, delete all OK; existing guests read-only (`VM.Audit`, `VM.GuestAgent.Audit` only).
- Unprivileged CT with `nesting=1` allowed for the token (keyctl is root@pam only, not needed).
- TLS verified with the PVE CA at `https://<host IP>:8006` (the node cert names the IP).
- `install-agent.sh check`: all checks pass on the existing install (VM 200 reused, logins kept).

## Upstream sync

`git fetch upstream && git merge upstream/main` when we choose. Upstream push is disabled locally.
