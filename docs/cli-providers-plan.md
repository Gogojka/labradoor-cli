# Plan: an AI sysadmin for the homelab, on Claude Code and Codex CLI

Status: draft 3 (2026-11-29, Codex review applied). Fork: Gogojka/labradoor-cli, upstream: ebjerk01/labradoor.

## Goal

Ask Labradoor "install n8n" and the agent provisions a guest on Proxmox, installs and configures the service,
puts it behind DNS and the reverse proxy, verifies it works and reports back. The owner approves the plan and every
sensitive step, from the phone if needed. It runs on the owner's Claude and ChatGPT subscriptions through the official
CLIs, with no API billing.

Everything else (Codex as a chat provider, project workspaces, images, triage on the subscription) comes after this
works end to end.

## Hard rules

1. **No API billing, no silent fallback.** CLI runs get an environment without `ANTHROPIC_*`, `OPENAI_API_KEY`,
   `OPENAI_BASE_URL`, `CODEX_API_KEY`, `CLAUDE_CODE_USE_BEDROCK/VERTEX`. Every run checks the auth mode (Claude:
   `apiKeySource` in the stream-json `init` event is `none`; Codex: `-c forced_login_method=chatgpt` and `codex login
   status`). Wrong mode → the turn fails with a clear error. The provider never switches by itself.
2. **The API provider stays** (`provider = api`), unchanged, used only when the owner selects it.
3. **Owner only** for the CLI provider and all ops tools (personal subscriptions; this agent changes infrastructure).
4. **Policy lives in the tool server, not in the model.** The agent changes infrastructure only through lab's own
   MCP tools, which check every call against what the owner approved. The CLI's own shell is off.
5. **Secrets stay out of Git.** Proxmox token, agent SSH key and CLI logins live sealed in module config or in the
   connector's state dir (0700, own user).
6. **Small diff against upstream.** New files in `connectors/ai`, small edits to `connector.py`, `modules/ai`
   manifest and UI, docs. No gateway changes unless unavoidable.

## What Labradoor already gives us

- `connectors/ai`: chat with history, polled live events (`/live`), cancel, concurrency cap, proposals, audit via the
  gateway. `agent.Agent` is the API tool loop; the client is injected, so a CLI backend slots in beside it.
- Read tools (`lab_get`, `find_objects`, `current_alerts`, `search_logs`, ...) that read every module as the owner.
- Write routes the owner can already approve as proposals: Proxmox start/stop/snapshot/rollback/resize/config,
  NPM proxy hosts, Technitium/Cloudflare DNS records, UniFi DHCP reservations.
- Missing: **creating** a guest, and running commands **inside** one. That is the new part. (Upstream's new-service
  wizard, port 8116, is private and not in the repo; the connector docs describe its pool-scoped Proxmox token,
  which we copy.)

## Design

### 1. Claude Code as the provider

`connectors/ai/providers/claude_cli.py` runs
`claude -p --output-format stream-json --verbose --mcp-config <turn file> --strict-mcp-config --resume <session>`
with built-in tools off except web reading (WebFetch/WebSearch, for install docs), lab's system prompt appended, and
`--max-turns` as a ceiling. Its JSONL events map onto the existing `Turn` events, so the chat UI and polling stay.
`providers/api.py` wraps today's `agent.Agent`. Module setting `provider = api | claude`.

Sessions: `conversations.cli_session` stores the CLI session id; follow-up turns resume it. `CLAUDE_CONFIG_DIR`
points into the state dir. Timeouts: per-turn wall clock, own process group, SIGTERM then SIGKILL; `/stop` does the
same. Usage limits: a limit error ends the turn with "limit reached, resets …"; no retry, no fallback. Tokens per turn
go to the usage table instead of dollars.

### 2. Lab MCP server

`connectors/ai/lab_mcp.py`, stdio, stdlib only, spawned by the CLI. It forwards each call to the connector on
loopback with a **per-turn secret** and holds no credentials itself. The connector runs the call in `executor()`.
Tools:

| tool | does | approval |
|---|---|---|
| existing read tools | read modules as the owner | none |
| `propose_action` | any module write route (DNS, proxy, start/stop …) | click per action (today's model) |
| `plan_deployment` | submits a deployment plan (below) | the owner approves the whole plan |
| `pve_create_guest` | creates the LXC/VM exactly as in the approved plan, in the agent's pool, tagged `agent` | covered by the plan |
| `pve_guest` | start/stop/snapshot/rollback of **agent-owned** guests in an active deployment | covered by the plan; delete always asks |
| `guest_exec` | ssh into an **agent-owned** guest as root, run a command, return output (capped, untrusted-wrapped) | covered by the plan |
| `http_check` | status-only GET/TCP check of the **deployment's own** guest IP, ports and domain; redirects re-checked; no loopback, link-local or management ranges; no bodies returned | none |
| `host_exec` (later) | fixed diagnostic operations on other hosts: typed argv, no shell, fixed paths, `PAGER=cat`, exact sudoers entries, time/output caps | read-only ops run; anything else asks |
| `ask_codex` | hands a task or review to Codex (phase 3) | none (read-only) |

### 3. Deployment plan = the approval unit

Clicking every `apt install` is useless; approving nothing is unsafe. So the agent first researches and writes a plan,
and the owner approves that once:

```
service: n8n            method: docker compose in a Debian 13 LXC
guest:   lxc on pve1, pool agent, 2 cores / 2 GB / 16 GB on local-lvm, vmbr0 DHCP,
         unprivileged, nesting=1 keyctl=1, hostname n8n, tags agent
steps:   create guest · install docker · write compose (n8n + postgres) · start · snapshot "installed"
expose:  DNS n8n.lab.example → guest IP (technitium) · NPM proxy host with LE cert
verify:  http 200 on :5678 and https://n8n.lab.example, containers healthy
undo:    stop + delete guest, remove DNS + proxy host
```

The card shows on the phone; **approve** stores the plan as an envelope. The tools then allow exactly that: one guest
with those parameters, shell inside that guest, checks. The exposure steps (DNS, proxy) still go through
`propose_action` so the owner sees each one, but the card can offer "approve all exposure steps" in one tap.

Always asks, plan or not: deleting or destroying anything, touching guests the agent didn't create, Proxmox host
shell, firewall and port-forward changes, anything that exposes a service to the internet (Cloudflare, port forwards),
rollbacks, and anything outside the approved plan.

Root inside the new guest is broad on purpose (installs vary too much to pin every command), so the guest itself is
the fence: agent guests get a Proxmox firewall profile (outbound internet + DNS, inbound only from the reverse proxy
and the agent VM, nothing to the management network or other guests). Every `guest_exec` is logged. Web pages and
tool output are data: the system prompt says so, and the tools enforce the envelope whatever the model was told.

An approval is a record, not a flag: plan hash and version, owner, conversation/deployment, the exact capabilities
granted (VMID, guest params, exposure steps), expiry, and consumed/revoked state. The connector re-checks it on every
tool call; the per-turn MCP secret only proves the call comes from this turn's CLI, never the owner's intent. A
changed plan needs a new approval.

Approvals don't block a tool call. The tool answers "waiting for approval #12" and the turn ends; the owner's click
starts a resumed turn ("approval #12 granted/denied"). This works when the owner approves hours later from the phone.

A `deployments` table records each one (plan, guest id, IP, status, steps done, verify results, undo list) and shows
in the UI as the service's history. The agent writes the service's own first-login details into the guest
(`/root/README-agent.md`), not into lab's database or the chat.

### 4. Proxmox and SSH credentials

- **Proxmox:** a token for user `labagent@pve` whose rights are `PVEVMAdmin` on pool `agent` only, plus
  `Datastore.AllocateSpace`/`AllocateTemplate` on the chosen storage and `SDN.Use` on the bridge. It can create and
  manage guests in its pool and nothing else. Reads of the rest of the cluster keep going through the proxmox module
  as the owner. Stored sealed in the `ai` module config (`uses`-style own credential, as the connector docs describe).
- **SSH into new guests:** an agent keypair generated on the VM; the public key goes in at `pve_create_guest`
  (`ssh-public-keys`). The deployment is bound to VMID, MAC (`hwaddr`) and pool. `guest_exec` takes the IP from the
  Proxmox API's view of that VMID (`/lxc/<id>/interfaces`), never from DHCP; on first contact it checks the
  endpoint's MAC matches the VMID's config, then pins the host key. Residual risk (a spoofed IP before the pin) is
  accepted for a home LAN; phase 0 checks the MAC test works.
- **Other hosts (`host_exec`, after phase 3):** per-host user `labagent`, key restricted by `from=`, sudoers listing
  exact commands; the tool offers typed operations (service status, journal for a unit, disk usage …), not a shell.
- Every tool call is audited (`<owner> via ai: guest_exec n8n: docker compose up -d`).

### 5. Codex

Phase 3: `ask_codex` lets Claude hand Codex a second opinion on a deployment plan before it goes to the owner, or a
read-only investigation, run like `ask-codex.ps1` (ChatGPT login, `read-only` sandbox, thread = stored session id,
timeout kills the process group), logged as an exchange and shown in a "delegations" list. Codex never gets the ops
tools.

### 6. Where it runs, remote access

- A **dedicated Debian 13 VM** (2 cores, 4 GB, 32 GB) with Labradoor installed inside it (upstream installs to a
  512 MB LXC; the CLIs and SSH sessions need more, and the agent's credentials deserve a VM boundary). Open question:
  install.sh into an existing VM, or a small `--in-place` path.
- The VM must reach the Proxmox API and the guest network (SSH to new guests).
- CLIs pinned by version, updated on purpose. Login once over ssh (`claude setup-token` or `claude login`;
  `codex login --device-auth`); Labradoor shows the login state and the command, never handles logins itself.
- Phone and other PCs: VPN (Tailscale or WireGuard) to Labradoor's normal login + 2FA. Not exposed to the internet.

## Phases

| | what | done when |
|---|---|---|
| 0a | agent VM, both CLIs logged in by subscription, `spike.sh` (no Proxmox changes) | CLI event samples saved as fixtures; auth source, MCP, resume, timeout, cancel answered |
| 0b | Proxmox pool `agent` + token, `pve-token-test.sh` (creates and deletes one test CT) | token creates in the pool and nothing outside it; nesting/keyctl answer; MAC check works |
| 1 | `claude` provider + lab MCP with the existing read tools and `propose_action`; approval records + checks, prompt-injection tests | owner chats on the subscription, reads the lab, approves a proposal; API provider unchanged |
| 2 | `plan_deployment`, approval cards + resumed turns, `pve_create_guest`, `pve_guest`, guest firewall profile, `guest_exec`, `http_check`, deployments table | "install n8n" on a test node: plan → approve → guest up → service answers on its port |
| 3 | exposure (DNS + NPM via proposals), verify over the domain, undo flow, `ask_codex` plan review, limits on the usage page | n8n reachable at its domain; "remove n8n" cleans up everything after one approval |
| 4 | phone access over VPN, `host_exec`, polish | a service deployed and approved from the phone |
| later | Codex as chat provider, project workspaces, images, triage/summary on the subscription | — |

Each phase: Claude builds, Codex reviews the diff (`ask-codex.ps1 -Review`), the owner tries it.

## What we take from `claude-projects/claude-codex/ask-codex.ps1`

Patterns, not code; the bridge stays untouched: Codex flags (`-c forced_login_method=chatgpt`, sandbox mode,
`exec resume <id>`), env scrubbing, thread = stored session id, timeout kills the process tree, the exchange record
shape for the delegations list.

## Upstream sync

`git fetch upstream && git merge upstream/main` when we choose; our changes are mostly new files, so conflicts stay
small. Upstream push is disabled locally.

## To confirm in phase 0

- Claude: how to switch built-in tools off but keep WebFetch/WebSearch in `-p` mode; `apiKeySource` under
  OAuth/setup-token; how limit errors look in stream-json; MCP tool timeout.
- Proxmox: exact privileges a pool-scoped token needs to create an LXC on PVE 8/9 (storage, bridge/SDN, templates);
  whether nesting/keyctl for Docker-in-LXC needs root@pam (if so: VM per service, or a privileged step that asks).
- Codex: rate-limit info in `--json` events; `--device-auth` login on a headless VM.
- Codex: `exec resume` must get `-c sandbox_mode="read-only"` (reported to fall back to the default sandbox
  otherwise); spike x4b checks it with a write canary.
- Subscription terms for running the CLIs headless on a home server for one person. Anthropic's consumer terms
  cover Claude Code; OpenAI's consumer terms have a clause on programmatic extraction of output while `codex exec`
  is an official automation interface. Ask both supports before relying on it; if either says no, that provider is
  switched to its paid/API option deliberately, never silently.
## Phase 0a results (2026-11-29, Claude Code 2.1.326, Codex 0.164.0, agent VM)

- Claude: subscription auth (`apiKeySource: none`); MCP tools with built-ins off; denial of a not-allowed tool;
  resume; web tools without Bash; 150 s MCP call not timed out; SIGTERM to the process group leaves nothing.
- Claude loads the claude.ai account's connectors (Spotify, Docs, ...) unless `--strict-mcp-config` is given;
  `--tools` only limits built-ins. The provider always passes `--strict-mcp-config` with only `lab`, and rejects
  a turn whose `init.mcp_servers` lists anything else.
- Codex: ChatGPT auth, resume stays read-only (canary not written), no network in the read-only sandbox.
- Codex exec runs with approval policy `never`: MCP calls needing approval fail. Per tool,
  `mcp_servers.lab.tools.<name>.approval_mode="approve"` lets just that tool through; the sandbox is unchanged and
  other tools are still refused (checked locally on 0.164.0). Codex gets only the read tools it needs this way.
