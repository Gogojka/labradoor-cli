# Phase 0: prove the risky parts

See [docs/cli-providers-plan.md](../../docs/cli-providers-plan.md). Nothing here is part of Labradoor itself.

| step | where | script |
|---|---|---|
| 1 | Proxmox host, root | `pve-agent-setup.sh`: pool `agent`, user + role + token for the agent. Token → `/root/labagent-token` |
| 2 | Proxmox host, root | `VMID=... SSHKEY=... pve-create-agent-vm.sh`: Debian 13 VM, 2 cores / 4 GB / 32 GB |
| 3 | agent VM, your user | `vm-install-clis.sh`, then log in to both CLIs with your subscriptions |
| 4 | agent VM | `spike.sh`: CLI event formats, auth source, MCP, resume, timeouts, cancel |
| 5 | Proxmox host, root | `pve-make-template.sh`: Debian 13 cloud-init template 9000 in pool `agent` (the agent clones it; `REBUILD=1` replaces an old one) |
| 6 | agent VM | token → `~/.config/labagent/token`, CA `/etc/pve/pve-root-ca.pem` → `~/.config/labagent/pve-root-ca.pem` (both chmod 600), then `PVE_URL=https://<name in cert>:8006 NODE=... OTHER_VMID=101 pve-token-test.sh` |

Get the scripts into the VM: `git clone https://github.com/Gogojka/labradoor-cli.git` (after the push).

Results land in `results/` (gitignored). Read them before copying anything into the repo as test fixtures.

## What phase 0 must answer

- [ ] c1: `apiKeySource` is `none` on the subscription login
- [ ] c2: MCP tool works with built-in tools off; shell refused
- [ ] c2b: shape of a permission denial
- [ ] c3 / x4: resume keeps context (claude / codex)
- [ ] c4: WebFetch/WebSearch alone can be enabled
- [ ] c5: what happens to an MCP call that takes 150 s
- [ ] c6: SIGTERM to the process group leaves no orphans
- [ ] x1: codex says ChatGPT login
- [ ] x2: codex event types, where usage / rate limits appear
- [ ] x5: network inside the codex read-only sandbox
- [ ] token: cannot create outside pool `agent`, can inside
- [ ] token: existing guests (`OTHER_VMID=101`) are read-only
- [ ] token: nesting + keyctl allowed or not (Docker-in-LXC)
- [ ] token: start, snapshot, stop, delete in the pool; ssh into the new guest with the injected key
