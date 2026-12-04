# PR 2: the AI agent as an optional add-on

Branch `agent-addon` is one commit on top of `ebjerk01/labradoor:main`: the same tree as the working branch
`setup-wizard`, without the fork's history and without `docs/pr-*.md` and `docs/erling-feedback.md`.

**Open it:** https://github.com/ebjerk01/labradoor/compare/main...Gogojka:labradoor-cli:agent-addon?expand=1

Title: `Optional add-on: an AI agent (Claude Code / Codex) in a VM of its own`

---

## What

Labradoor's `ai` module proposes changes and a person clicks. This adds, for people who want it, the part that
**acts**: a Claude Code and/or Codex CLI in a VM of its own, with its own Proxmox token (full rights only in a pool
`agent`, read-only everywhere else), a guard hook that asks before destructive, public or credential-touching
commands, the `lab` command, and access from the Claude app.

It is strictly an add-on:

- **New folders only:** `tools/` (installer, agent tools, dev tests), `modules/agent/`, `install-agent.sh`,
  `docs/agent.md`, two test files in `tests/`.
- **One change to an existing file's behaviour:** `install.sh` asks one question after a fresh install,
  `Add the AI agent? [y/N]` (default no; `--agent` for unattended runs). +33 lines, nothing else in it changes.
- **One README line** (the documentation table) and one `.gitignore` entry (`tools/dev/results/`).
- The `ai` module, the gateway, the SDK, the deploy scripts and every other module are untouched.

### The pieces

| | |
|---|---|
| `install-agent.sh` + `tools/installer/` | the installer, on the Proxmox host. A wizard with presets (Enter = recommended), then one list of steps per command: `configure` applies only what changed, `check` is silent when all is fine, `allow`, `rotate-token`, `quick`, `update` do only their own thing |
| `tools/agent/` | what runs in the agent VM: `lab`, the guard hook, the runbook, `pve`, `pve-new-vm`, and the extras (each a folder, each optional) |
| `modules/agent/` | manifest v2, started from `modules/_template`. Read-only: a wall tile, a view `~/agent` (VM state, AI and mode, extras, "Open in Claude app", how to change the setup), a section in the VM's object panel, three alerts |
| `docs/agent.md` | everything a user needs: install, wizard, commands, safeguards, the module, turning it off |

### The module, in your format

- `"manifest": 2`, `category: tools`, `requires: [{"id": "proxmox", "optional": true}]`, one route: `GET /api/status`.
- **No connector, no `delegate`, no `backend.auth`.** It is the "own backend" pattern from docs/modules.md: the
  gateway signs `X-Lab-Auth`, and a ~150-line stdlib status page on the agent VM verifies it
  (`sdk/python/labauth.py`, copied as the docs say), also checks the caller's address, and answers setup choices and
  versions only. Nothing new runs in the Labradoor container.
- UI uses `ctx` and `$lab/*` only; `ctx.peer('proxmox')` is declared. `tests/module_isolation.test.mjs` passes with
  it, and it builds as a package (`vite.module.config.js`), so it can ship from a catalog instead.
- The agent's installer wires it with your own tools: `lab-admin keygen agent` (only if there is no key),
  `lab-admin config agent url=…`, the gateway restart `lab-admin` asks for, then one signed test request.

## Why

A dashboard that proposes and a person who clicks is the right default. But a lot of homelab work is "install this
and make it run", and for that an agent with a shell is the tool, as long as it sits in its own VM and Proxmox, not
the model, decides what it can touch. Keeping it next to Labradoor (same host, same release, visible in the
dashboard) is more useful than a separate project; keeping it optional keeps Labradoor what it is.

## What "no" means

Someone who answers no (or presses Enter, or uses `--yes`) gets the same containers, files and services as before
this PR. The one visible difference: the bundled module list in Settings → `~/modules` has one more entry, `agent`,
in the state every unused module is in ("needs setup": nobody sees it anywhere else; `tests/test_agent.py` asserts
that not even the owner can use it). If you would rather not bundle it at all, your own switch does it:
`deploy/make-release.sh --exclude-modules agent`, and ship it from a catalog; the module builds as a package.

## How to try

Tests (no Proxmox needed):

```
npm ci && npm run build
python3 -m unittest discover -s tests          # includes tests/test_agent.py
node tests/agent_module.test.mjs && node tests/module_isolation.test.mjs && node tests/module_abi.test.mjs
bash tools/dev/test-installer.sh               # 60 scenarios against a fake Proxmox host
```

For real, on a test Proxmox (it creates a template and one VM in a pool `agent`, and touches no existing guest):

```
git clone -b agent-addon https://github.com/Gogojka/labradoor-cli && bash labradoor-cli/install-agent.sh
```

or, to see the question in `install.sh`, build a release of the branch with a test key
(`deploy/make-release.sh --out out --key KEY --pub KEY.pub`) and run
`bash install.sh --release-file out/labradoor-0.1.0.tar.gz --release-pub KEY.pub` on a host without Labradoor.

## How to turn it off

- Never answer yes: nothing is installed.
- Dashboard part only: switch the module `agent` off in Settings, or `lab-admin config agent --clear url`.
- The agent: shut its VM down; or remove it completely with the six commands in docs/agent.md → "Turning it off".

## Tested

**Your gates, with the add-on in the tree:** `npm run build`; every `tests/*.test.mjs` (incl. `module_isolation`:
25 v2 modules, none pending, and `module_abi`); `python3 -m unittest discover -s tests`: 261 tests OK; connector
tests OK; `deploy/make-release.sh` builds and signs a release of the branch (test key).

**Installer, mocked:** `bash tools/dev/test-installer.sh`: 60 scenarios pass (every command, every wizard choice,
sign-in by subscription and by API key, the module link, every extra alone / all / none).

**End to end, on a clean Proxmox VE 9.3.1** (kernel 7.0.14-pve, installed for this test, one directory storage):

1. Labradoor 0.1.0 installed with the README one-liner: worked.
2. A fresh container from a release of this branch, `install.sh --yes --agent`: the agent installer was unpacked
   from the verified tarball and ran; template, agent VM, token, CLIs, workspace, backup jobs, module linked
   (`lab-admin keygen` + `config`, signed test request answered 200), `~/agent` rendered in the dashboard.
3. Four setups, each applied with `configure` and each followed by `check` (exit 0, no output):

   | setup | how | `check` |
   |---|---|---|
   | recommended (Claude + Codex, guarded, 5 extras, backups) | first run, `-y` | pass |
   | Claude only + ask | `configure --preset=cautious` | pass |
   | Codex only + read-only (Proxmox token read-only) | `AI=codex PERMS=readonly configure` | pass (after a fix, below) |
   | minimal (no extras, no backups) | `configure --preset=minimal` | pass |

4. Each command on its own: `check -v`, `quick`, `update`, `rotate-token`, `allow 100` / `allow` / `allow none`,
   `configure` with nothing changed ("nothing changed", no step run).
5. From inside the agent VM with its real token: stopping a guest outside the pool is refused by Proxmox (403
   `VM.PowerMgmt`); the guard self-test passes.

**Not exercised end to end:** the sign-in itself (subscription login or API key) and the Claude app connection, which
need a person at a browser. On the test host the checks ran with `LABAGENT_NO_SIGNIN=1`, which skips exactly those
lines and says so. Both paths are covered by the mock scenarios, and the subscription path runs daily on the
installation this was developed on.

**Bugs the end-to-end run found (all fixed, each with a mock scenario where one is possible):** no storage default on
a host with only `local`; the installer's `umask 077` leaked into the container through `pct exec`, so the module
key was unreadable for the gateway; read-only Proxmox access left the pool role in place; a full run that changed
Proxmox access checked the token against the VM's old copy of the setup.

## Notes for review

- The installer run by `install.sh` is unpacked on the host from the tarball that run has just verified, never taken
  from the container. On a host where Labradoor is already installed there is no tarball at hand, so `--agent` then
  needs `--reinstall` (or a clone); it says so.
- The status page is plain HTTP on the LAN, like the gateway on :8100. Its answer has no secrets, and a replayed
  signed header (60 s) can only fetch the same status.
- Sign-in is by subscription login or by API key (`AUTH=apikey`); keys go over ssh stdin to a mode-600 file on the
  VM and never reach a log or a command line.
- Python tests for the installer live in `tools/dev/` and are not part of the release gate (they take ~2 minutes);
  the module and status-page tests are in `tests/` and are.
