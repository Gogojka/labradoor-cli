# Development tests

Not needed to install: `install-agent.sh` does that (see [docs/install-agent.md](../../docs/install-agent.md)).

| script | where | does |
|---|---|---|
| `test-installer.sh` | any machine with bash + perl | runs `install-agent.sh` against a mock Proxmox host (stub `qm`, `pvesh`, `ssh` …); scenarios: reuse an existing install, fresh install, IP conflicts, taken VMIDs, wrong machine, token rotation. Run before every installer commit; add a scenario for each installation bug fixed. |
| `pve-token-test.sh` | agent VM (or `install-agent.sh --full-test`) | proves the token's rights for real: create refused outside the pool, clone the template in the pool, tags after, guest agent IP, ssh, snapshot, CT with nesting; deletes every test guest |
| `spike.sh` + `mcp_echo.py` | agent VM | CLI behaviour on subscription logins: stream-json events, auth source, MCP tools, resume, long tool calls, cancel, Codex sandbox and per-tool MCP approval. Re-run before bumping `tools/install/versions.env`. |

Results land in `results/` (gitignored). Read them before copying anything into the repo as fixtures.

Phase 0 answers so far: [docs/cli-providers-plan.md](../../docs/cli-providers-plan.md) ("Phase 0a results").
