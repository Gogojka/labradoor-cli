# Plan: Claude Code and Codex CLI as providers for the `ai` module

Status: draft 1 (2026-11-29). Fork: Gogojka/labradoor-cli, upstream: ebjerk01/labradoor.

## Goal

Run Labradoor's assistant on the owner's own Claude and ChatGPT subscriptions through the official CLIs
(`claude`, `codex`), with no separately billed API calls, and grow it step by step into a remote ops console for the
homelab: chat, Claude → Codex delegation, project work, and controlled infrastructure actions.

## Hard rules

1. **No API billing, no silent fallback.** A CLI provider never uses an API key. The connector strips
   `ANTHROPIC_*`, `OPENAI_API_KEY`, `OPENAI_BASE_URL`, `CODEX_API_KEY`, `CLAUDE_CODE_USE_BEDROCK/VERTEX` from the child
   environment and checks the auth mode on every run (Claude: `apiKeySource` in the stream-json `init` event must be
   `none`; Codex: `-c forced_login_method=chatgpt`, plus `codex login status` at startup). Wrong mode → the turn fails
   with a clear error. It never switches provider by itself.
2. **The API provider stays** as an option (`provider = api`), unchanged, only used when the owner selects it.
3. **Owner only** for CLI providers. A personal subscription is not shared with admins or guests (subscription
   terms, and usage limits are per account). Admin/guest access keeps working only with `provider = api`.
4. **The click stays the boundary.** Anything that changes state (module actions, ssh commands outside a read-only
   allowlist, deploys) becomes a proposal the owner approves in the UI. Same model as today's `propose_action`.
5. **Secrets stay out of Git.** CLI logins live in the connector's state dir (0700, its own user). Nothing new in the
   repo holds hosts, keys or tokens; `.gitleaks.toml` already scans.
6. **Small diff against upstream.** Changes stay inside `connectors/ai`, `modules/ai` and `docs/`; no gateway changes
   unless unavoidable, so upstream merges stay easy.

## What exists (upstream)

- `connectors/ai/connector.py`: HTTP service on 127.0.0.1:8117. Conversations in SQLite, `Turn` objects with an
  event list the browser polls (`/live`, ~3/s), cancel flag, `MAX_CHATS` semaphore, budget checks, triage + morning
  summary jobs, proposals.
- `connectors/ai/agent.py`: the Claude API tool loop (`Agent.run` → `_stream`). The client is injected (the tests use a
  fake), so a second backend fits without touching the rest.
- `executor()` in connector.py: the lab tools (`current_alerts`, `find_objects`, `list_routes`, `lab_get`,
  `search_logs`, `drift_series`, `propose_action`). Reads go through the gateway's `/api/delegate` with the user's
  15-minute token; results are wrapped as untrusted data.
- UI (`modules/ai/ui`): chat, triage, usage ($), proposal cards, `ai` facet on objects.

## What we take from `claude-projects/claude-codex/ask-codex.ps1`

Patterns, not code (it is PowerShell/Windows; the bridge itself stays untouched):

- Codex flags: `exec --json -c model_provider=openai -c forced_login_method=chatgpt -c sandbox_mode=<mode>
  --skip-git-repo-check -C <dir>`; `exec resume <session-id> -` for threads; `--image` for attachments;
  `exec review --base <marker>` for diff reviews.
- Env scrubbing of API-key variables (rule 1).
- Thread = stored session id + turn count; resume on the next call.
- Timeout → kill the whole process tree; stdin written async, then closed.
- Exchange log record (`id, title, kind, mode, dir, started, finished, seconds, status, prompt, answer, error, note`)
  → becomes the "delegations" table and view.

## Design

### 1. Provider layer

New `connectors/ai/providers/`:

- `base.py`: `Provider.run_turn(conv, prompt, tools, on_event, cancelled, timeout) -> {stop, text, session_id, usage}`.
- `api.py`: wraps today's `agent.Agent` (no behaviour change).
- `claude_cli.py`: `claude -p --output-format stream-json --verbose --input-format text`
  `--mcp-config <turn file> --strict-mcp-config`, built-in tools off, `--resume <session>` for follow-ups,
  `--append-system-prompt` with lab's system text, `--max-turns` from `max_tool_calls`.
- `codex_cli.py`: `codex exec --json ... -s read-only` with the lab MCP server set via `-c mcp_servers.lab...`,
  `exec resume <session>` for follow-ups.

Each maps its JSONL events onto the existing `Turn` events (`text`, `note`, `tool_start`, `tool`, `tool_done`,
`done`, `error`), so the UI's polling and rendering stay as they are. Module setting `provider`:
`api | claude | codex` (default `api` upstream, `claude` in our install). `api_key` stops being required unless
`provider = api`.

### 2. Lab tools over MCP

The CLIs run their own tool loop, so lab's tools are handed to them as an MCP server:

- `connectors/ai/lab_mcp.py`: stdio MCP server, stdlib only (initialize, tools/list, tools/call). The CLI spawns it.
- It does not hold the delegation token. It forwards each call to the connector on loopback
  (`POST /_mcp/call`) with a **per-turn secret** passed in its env; the connector looks up the running turn and calls
  the existing `executor()`. The secret dies with the turn. Tool schemas come from `agent.TOOL_DEFS`, one source.
- Net effect: same tools, same untrusted wrappers, same proposals, same audit "<user> via ai".

### 3. Sessions, concurrency, timeouts, cancel, limits

- **Sessions:** new column `conversations.cli_session` (+ `provider`). First turn stores the CLI's session id, later
  turns resume it. The CLI's own transcript is a cache; lab's SQLite history stays the record shown in the UI. Switching
  provider in an existing chat starts a fresh CLI session seeded with a short recap.
- **Homes:** `CLAUDE_CONFIG_DIR` / `CODEX_HOME` point into the state dir, so logins and sessions survive restarts
  and updates and are separate from any other user on the box.
- **Concurrency:** per-provider semaphore (default 2 claude, 2 codex) inside the existing `MAX_CHATS`; the 409/429
  behaviour stays.
- **Timeouts:** per-turn wall clock (setting `cli_timeout`, default 600 s); child runs in its own process group,
  timeout or cancel → SIGTERM, then SIGKILL after 5 s.
- **Cancel:** existing `/stop` sets `turn.cancel`; the provider's reader loop sees it and kills the group.
- **Usage limits:** no dollars on a subscription. Record tokens per turn (from the result/usage events), show
  limit status where the CLI reports it (Codex rate-limit info in its events; Claude limit errors in the result).
  A limit hit → turn error "usage limit reached, resets …"; no retry, no fallback. Usage page shows tokens and limit
  hits instead of $ for CLI providers.
- **Background jobs** (triage, morning summary) burn subscription usage: off by default for CLI providers, opt-in
  with the existing daily max.

### 4. Claude → Codex delegation

- Lab MCP gets an `ask_codex` tool (only when provider = claude): `{title, prompt, mode: read|write, thread?, dir?}`.
- The connector runs Codex like ask-codex.ps1 does (fresh or thread, read-only unless `write` and the dir is in the
  workspace), logs an exchange row, streams Codex's events into the same turn as nested activity, returns Codex's
  final message to Claude.
- UI: a "delegations" tab listing exchanges (title, status, time, prompt, answer, note), the web version of
  `viewer.html`.
- `mode: write` and reviews come with the workspace (phase 3).

### 5. Workspace: projects, files, terminal (phase 3)

- A workspace dir (`/srv/lab-work/<project>`) with git checkouts. Claude Code gets its built-in file and shell tools
  **only inside the workspace**; Codex runs `workspace-write` there.
- Approvals for Claude via `--permission-prompt-tool mcp__lab__approve`: the tool creates a pending approval card in
  the chat and blocks until the owner clicks allow/deny (or the turn times out). Read/edit in the workspace can be
  pre-allowed; shell commands go through the card unless on an allowlist.
- Codex `exec` has no interactive approvals: it runs sandboxed (`workspace-write`, no network) or not at all.
- Agents run as a separate OS user (`lab-agent`) that owns only the workspace and the CLI homes, not the connector's
  SQLite or the gateway.

### 6. Infrastructure access (phase 3)

- **Proxmox and other modules:** already covered: reads via `lab_get`, writes via `propose_action` → click. No change.
- **SSH:** a `lab_ssh` MCP tool, not raw ssh in the agent's shell. Hosts and keys configured in the module
  (sealed like other secrets). Commands matching a per-host read-only allowlist (`systemctl status`, `journalctl`,
  `df`, `ip a` …) run directly; everything else becomes an approval card showing host + exact command. Output wrapped
  as untrusted. On the target: a dedicated `labagent` user with sudo limited by sudoers, key restricted by `from=`.
- Every run logged in lab's audit (`<owner> via ai ssh <host>: <command>`).

### 7. Images

- Codex can generate images; expose through `ask_codex` with an `images` output dir; files land in the state dir,
  served by a new GET route and shown inline in the chat. Image attachments from the browser → `--image`
  (Codex) / file path in the prompt (Claude). Phase 4.

### 8. Deployment and remote access

- Upstream installs into a 512 MB unprivileged LXC. The CLIs need more (RAM, disk for sessions and checkouts) and
  phase 3 needs real isolation, so the target is a **dedicated Debian 13 VM** (2 cores, 4 GB, 32 GB), with
  Labradoor installed inside it. Open: whether install.sh can target an existing VM or we add a small
  `--in-place` path.
- CLI install pinned by version in our install step (`claude` native binary, `codex` standalone), updated on purpose,
  not automatically.
- Login on the VM once over ssh: `claude setup-token` / `claude login`, `codex login --device-auth`. Labradoor shows
  login state and the command to run; it never handles the login itself.
- Remote access from phone/other PCs: through a VPN (Tailscale or WireGuard on the VM/router) to Labradoor's normal
  login + 2FA; not exposed to the internet. The existing reverse-proxy docs apply if that changes.

## Phases

| | what | done when |
|---|---|---|
| 0 | spike on the VM: both CLIs logged in by subscription; record stream-json / `--json` samples; confirm `apiKeySource`, MCP config flags, `--permission-prompt-tool`, limit-error shapes, Codex rate-limit events | samples saved as test fixtures; every "confirm" in this plan answered |
| 1 | provider layer + `claude` provider + lab MCP; owner-only chat with existing tools and proposals | chat works on the subscription; API provider untouched; tests with fake CLI binaries |
| 2 | `codex` provider + `ask_codex` + delegations view | Claude delegates a read-only task, the exchange shows in lab |
| 3 | workspace, approval cards, `lab_ssh`, `lab-agent` user | an approved command runs on a test host; a denied one doesn't |
| 4 | VM install path, VPN access, usage page, images | used from the phone |

Each phase: Claude builds, Codex reviews the diff (`ask-codex.ps1 -Review`), owner tries it.

## Upstream sync

`git fetch upstream && git merge upstream/main` on a schedule we choose; our changes are additive files plus small
edits in `connector.py`, `manifest.json` and the UI, so conflicts stay small. Upstream push is disabled locally.

## To confirm in phase 0

- Claude: flag to switch off built-in tools in `-p` mode; `apiKeySource` value under OAuth/setup-token; how usage
  limits appear in stream-json; `--permission-prompt-tool` contract.
- Codex: MCP servers via `-c` vs `config.toml` in `CODEX_HOME`; rate-limit fields in `--json` events; whether
  read-only sandbox on Linux blocks network; `--device-auth` login.
- Subscription terms for running the CLIs headless on a home server for one person.
