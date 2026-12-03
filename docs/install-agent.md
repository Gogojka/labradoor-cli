# Installing the AI sysadmin agent

After installing: `ssh <user>@<agent VM>`, then `lab` (or `lab "install n8n"`).

One command on the Proxmox host sets up everything: Proxmox permissions and token, a Debian 13 template, the agent
VM, Claude Code and Codex in it, the subscription logins, and checks. Upstream's `install.sh` (Labradoor itself in a
container) is separate and unchanged.

```bash
# on the Proxmox host, as root
git clone https://github.com/Gogojka/labradoor-cli
bash labradoor-cli/install-agent.sh
```

It asks only what it cannot detect (with a terminal; `-y` takes the defaults), runs everything on the right machine
itself (Proxmox host locally, agent VM over ssh), and ends with a summary. Re-running is always safe: it detects what
exists, reuses what works, and continues where an earlier run stopped.

| command | does |
|---|---|
| `bash install-agent.sh` | install, resume, or repair |
| `bash install-agent.sh update` | `git pull`, CLIs to `tools/install/versions.env`, re-check |
| `bash install-agent.sh check` | read-only checks only |
| `bash install-agent.sh --full-test` | also the dev test that creates and deletes test guests |
| `bash install-agent.sh --rotate-token` | replace the agent's Proxmox token |
| `bash install-agent.sh --allow=167,168` | let the agent ssh in (root) to these existing guests to change things inside; Proxmox stays read-only for them; `--allow=none` revokes |

Preset answers (otherwise detected or asked once, then saved in `/root/.labradoor-agent/install.conf`):
`GUEST_IPS` (static range for guests the agent creates, e.g. `192.168.1.200-192.168.1.249`, or `dhcp`)
`AGENT_VMID AGENT_NAME AGENT_USER AGENT_IP` (`dhcp` or `a.b.c.d/nn`) `AGENT_GW AGENT_DNS AGENT_CORES AGENT_MEM`
(MB) `AGENT_DISK` (GB) `STORAGE BRIDGE SNIP TEMPLATE_VMID SSH_PUBKEYS` (file; default: root's `authorized_keys`).
Example: `AGENT_IP=192.168.1.50/24 bash install-agent.sh -y`.

## Steps

1. **Proxmox host**: root, PVE 8/9, node name, bridge (the default route's), host IP, gateway, DNS, a disk storage
   (prefers local-lvm/local-zfs), a directory storage for cloud-init snippets, free RAM/disk. Host tools are on every
   PVE install; if one is missing and apt hits the enterprise repo without a subscription (HTTP 401), it offers to
   switch to `pve-no-subscription`.
2. **Permissions**: `tools/install/pve-agent-setup.sh`: pool `agent`, user `labagent@pve`, role `LabAgent` on the
   pool, `PVEAuditor` (read-only) on `/`. Adds missing privileges to an existing role; keeps an existing token.
3. **Template**: `pve-make-template.sh`: Debian 13 cloud image (SHA512 checked every time), guest agent installed
   on first boot by cloud-init vendor data, no tags (PVE checks tag rights outside the pool). A template from an older
   version is rebuilt; a VMID used by anything else is skipped (9000 → 9001 …), never touched.
4. **Agent VM**: an existing one (name or tag `labradoor-agent`) is reused as it is, never recreated or reset.
   Otherwise `pve-create-agent-vm.sh`: free VMID, static IP or DHCP through cloud-init (no netplan by hand), the
   installer's ssh key plus root's authorized keys, passwordless sudo, guest agent. A static IP is refused if it is the
   host, is in any guest's config, or answers ping/ARP.
5. **SSH**: address from the guest agent. For an existing VM the installer key is added through the guest agent (no
   password). Then it proves it reached the right machine: the VM's SMBIOS UUID must match what Proxmox gave that VMID.
6. **Tools and CLIs**: `tools/` to `~/.local/share/labradoor-agent`, `pve` helper to `~/.local/bin`,
   `vm-install-clis.sh`: waits for cloud-init, apt, auto-updater off *before* installing Claude Code (pinned), Codex
   via `npm --prefix ~/.local` (no EACCES). Installed CLIs are kept unless `update`.
7. **Token and certificate**: the Proxmox CA goes to the VM, `PVE_URL` uses a name the certificate contains (TLS is
   verified, never `-k`), `~/.config/labagent/env` is written. A new token secret goes over ssh stdin, is checked from
   the VM, then shredded on the host. A working token on the VM is kept; a missing one is replaced only after asking.
8. **Logins**: kept if they work. Otherwise a guided session: `claude` → `/login` (subscription), and
   `codex login --device-auth` (link + code on any device). These run on the terminal directly, outside the log.
9. **Agent workspace**: `tools/agent/setup.sh` on the VM: `~/lab` with the runbook (`CLAUDE.md`), settings (tools
   allowed, no prompts) and the `guard` hook that asks before the three safeguards; `inventory.md`/`notes/` (kept);
   the agent's own ssh key for guests it creates; commands `lab` (start the agent), `pve-new-vm`, `ask-codex`.
   Also: `lab` on the Proxmox host; `lab` runs in tmux (closing the terminal leaves it working; `lab` reconnects;
   Ctrl+b d detaches); nightly backups 02:30 (keep 7) of the agent VM and pool `agent` (Proxmox jobs, created once).
   Labradoor itself: plan step 2.
10. **Checks**: `vm-validate.sh` (read-only): API + TLS, token rights on the pool, every guest outside the pool
    read-only, template, CLI versions, auto-update off, subscription logins (`apiKeySource: none`), no API keys.

## Secrets

Token secrets never appear on screen, in the log (`/root/.labradoor-agent/install.log`) or on a command line; they
move over ssh stdin and live only in `~/.config/labagent/token` (0600) on the VM. The CA certificate is public.
`install.conf` holds answers only. Nothing the installer writes is inside the repo.

## Existing installs

An install made by hand with the phase 0 scripts is picked up as it is: the VM (by name), its login user (from
cloud-init), the token on the VM (kept if it works), the CLI logins. Only an old template without the guest-agent
vendor data is rebuilt (fails safely if linked clones use it).

## Installation issues and their fixes

**Rule: every installation problem found is fixed in the repo, and gets a scenario in
`tools/dev/test-installer.sh` when it is about orchestration.** Add it to this table.

| problem | fix |
|---|---|
| npm global install: EACCES on /usr/local | `npm install -g --prefix ~/.local` |
| headless Codex login | `codex login --device-auth`, guided |
| Claude Code updated itself despite pinning | `DISABLE_AUTOUPDATER=1` in settings.json + profile, set before install |
| prompt swallowed by variadic CLI flags | prompt first (`claude -p "<prompt>" …`) in all scripts |
| claude.ai connectors loaded into headless runs | `--strict-mcp-config` with an explicit config |
| apt 401 on the enterprise repo | offer `pve-no-subscription` when apt is needed at all |
| static IP set by hand with netplan | cloud-init `ipconfig0`, conflicts checked first |
| token and CA copied by hand | over ssh stdin, verified, host copy shredded |
| commands run on the wrong machine | host/VM guards in every script; SMBIOS UUID check over ssh |
| installer started in the agent VM: `mkdir: cannot create directory '/root'` | host + root check before anything is written; message names the Proxmox host from the VM's env |
| 403 on create: tags checked outside the pool | no tags at create/clone; set after |
| `keyctl` refused for the token | root@pam only; `nesting=1` is enough, VMs are the default |
| template "200" was an HTTP code; VMID 100 picked | explicit template check; agent guests use 300–399 |
| `curl -k` | Proxmox CA + a certificate name in `PVE_URL` |
| cleanup deleted before the guest had stopped | wait for the stop task |
| apt lock on a fresh VM | wait for `cloud-init status --wait` |
| login offered although Claude was logged in; reason hidden | check output shown; login opened only for "not logged in" |
| terminal broken (`^?`) after the Claude login session; silent 2-min check looked hung | `stty sane` after every interactive session; "checking…" line |
| Claude login check failed over ssh ("no stdin data received"): `claude -p` waited for input | `</dev/null`, stderr kept apart from the JSON |
| asked for bridge/storage with only one possible answer | asks only when there are several candidates |
| `check` ran an outdated validator left on the VM | checks always run the repo's current `vm-validate.sh`, sent over ssh |
| `lab` from the host showed only `[exited]`: tmux started the relative path `.local/bin/lab` after `cd ~/lab` | `lab` re-runs itself by absolute path; a claude error now stays on screen until Enter |
| every small script fix needed the full 10-step `update` | `bash install-agent.sh quick`: git pull, copy scripts + `lab` to the agent VM, nothing else |
| after an agent session ended abruptly, mouse moves typed garbage into the pve2 shell | host `lab` switches mouse/paste modes off and runs `stty sane` when the session ends |
| a second chat needed tmux key combos (Ctrl+b c), which did not work for the owner | `lab --new ["request"]` opens another chat as a tmux window; the status bar shows the keys |
| starting Codex directly meant a long ssh command from pve2; then it asked about every command | `lab --codex ["request"]`: Codex in its own window as a read-only advisor (never asks; Codex hooks cannot ask the owner and fail open, so it does not change things), ChatGPT login forced |
| owner wants Codex for design, but `lab --codex` is read-only | `ask-codex --design`: Codex writes only in `~/design` (workspace-write, no network, never asks); Claude reviews and deploys; runbook tells the agent to use it for anything visual |
| chats in tmux windows kept closing and were hard to find again | the agent is always reachable from the Claude app (desktop/phone): user service `lab-app` runs `claude remote-control --name homelab` in ~/lab (own tmux server, lingering enabled by the installer); `lab --app` shows it; guard and allow-list apply (tested) |
| after every restart the app showed a new "homelab" chat | `lab-app-run` starts Remote Control with `--continue` first (picks the last chat up), fresh only if there is nothing to continue |
| two terminals running `lab` always showed the same chat (one tmux session, shared current window) | each terminal attaches through its own grouped view session (removed when it leaves); session `lab` only holds the chats |

## Development tests (not needed for installing)

`tools/dev/`: `test-installer.sh` (mock Proxmox, no real changes; run before every installer commit), `spike.sh`
(CLI behaviour), `pve-token-test.sh` (creates/deletes test guests; `install-agent.sh --full-test` runs it).
