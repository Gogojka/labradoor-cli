# Feedback for Labradoor (drafts, not posted)

Found on 2026-12-04 while installing Labradoor 0.1.0 on a clean Proxmox VE 9.3.1 (kernel 7.0.14-pve, one directory
storage `local`), following only the README. Each entry is written so it can be pasted as an issue.

The install itself worked first time: container created, release verified, gateway healthy, first-run link printed.

---

## 1. docs/install.md still says there is no public release server

**What.** `README.md` gives the real one-liner (`raw.githubusercontent.com/…/install.sh` + `releases/latest/download/index.json`).
`docs/install.md` → "Install" still opens with "Before 0.1.0 there is no public release server", uses
`https://RELEASE-SERVER/` in every command, and the options table says `--index` has "no built-in default before
0.1.0". Someone who follows the README's link "Full options … are in docs/install.md" lands on commands that cannot be
copied.

**Reproduce.** Read README → Install, then docs/install.md → Install.

**Suggested fix.** Replace the note and the `RELEASE-SERVER` placeholders in docs/install.md with the GitHub URLs from
the README (also in "Uninstall"), and keep one sentence for people who run their own release server.

---

## 2. A release built from the public repository cannot be installed over the official 0.1.0

**What.** `install.sh --reinstall --release-file <a release built from main>` fails in the container:

```
REFUSED: live release 753ea9dc04f357263f1daf48662f0ee52cbe8d08 is not part of <commit>'s history (someone deployed newer code?). Pull and retry.
ERROR: deploy/install.sh failed in the container
```

The official 0.1.0 tarball was built from commit `753ea9d…`, which is not in the public history (`git cat-file -t
753ea9d` fails on a fresh clone; tag `v0.1.0` points at `7d44bbb…`). So `ANCESTRY` of anything built from the public
`main` never contains the live commit, and the ancestry gate in `deploy/install.sh` refuses it.

**Reproduce.** Install 0.1.0 with the README one-liner. Clone the repository, `deploy/make-release.sh --out out
--key <a test key> --pub <its .pub>`, then on the host `install.sh --reinstall --release-file out/labradoor-0.1.0.tar.gz
--release-pub <its .pub>`.

**Why it matters.** Forks and contributors cannot test a change on an existing installation, and it is the documented
way to do that (`--release-pub`, "for forks"). It will also bite the next official release if it is built from the
public history. Work-around today: a fresh container.

**Suggested fix.** Build releases from commits that are in the public history (or push the release commit / move the
tag), and let the error say what to do: "`LAB_DEPLOY_ANY=1` installs it anyway" is in the code but not in the message
or the docs.

---

## 3. Interrupting the installer at its last question says the container was "left as it is"

**What.** On a fresh install the question "Trust modules published by the Labradoor project? [y/N]" comes after
Labradoor is installed and running. Ctrl-C (or a dropped ssh session) there prints

```
Container 100 was left as it is for a look; remove it with: install.sh --uninstall --ctid 100
```

which reads like a failed install, though everything is in place; only the gateway restart and the first-run link
are missing. Re-running the one-liner finishes fine (as the docs promise).

**Reproduce.** Run the one-liner, press Ctrl-C at the trust question.

**Suggested fix.** Set `NEW_CT=0` right after `deploy/install.sh` succeeded (before the settings and questions), or
make the trap's message say "re-run the installer to finish" at that stage.

---

## 4. The first install pauses for a 124 MB template download with no hint about time

**What.** "downloading the Debian 13 template to local" prints wget's raw progress; on a slow line it looks stuck
between "Create it? [y/N]" and the next `==>` line (about a minute here).

**Suggested fix.** Cosmetic: one line before it, e.g. "(about 125 MB, once per host)".

---

## 5. `lab-admin keygen` writes a key the gateway cannot read when the caller's umask is 077

**What.** `keygen` creates `/etc/lab/keys/<id>.key` with `os.open(path, …, 0o640)` and then sets the group to `lab`.
The mode is still subject to the caller's umask, and `pct exec` hands the *host* shell's umask into the container. Run
from a root shell or script with `umask 077` (common in hardened setups and in installers), the file comes out
`-rw------- root lab`, and every request to that module then fails with HTTP 500:

```
ERROR lab unhandled error on GET /api/m/<id>/api/status
PermissionError: [Errno 13] Permission denied: '/etc/lab/keys/<id>.key'
```

**Reproduce.** On the Proxmox host: `( umask 077; pct exec <ctid> -- lab-admin keygen demo )`, then
`pct exec <ctid> -- ls -l /etc/lab/keys/demo.key`.

**Suggested fix.** `os.fchmod(fd, 0o640)` after opening (the same for any other file `lab-admin` creates for the
gateway), and answer 503 "module key unreadable" instead of an unhandled 500 in `proxy.py`. `lab-admin modules` could
flag it next to `NO KEY`.

(The agent installer in PR 2 hit this; it now runs `pct exec` with umask 022 and checks the key as user `lab`.)

---

## 6. Small doc gaps met on the way

- **Proxmox installed on plain Debian** (no `local-lvm`): the installer's default storage is then `local`, which only
  works after `pvesm set local --content …,rootdir`. docs/install.md → Requirements could say "a storage with content
  type *Container*" and show that command.
- **`lab-admin modules`** prints `NO KEY` for a module with its own backend and no key, but docs/modules.md only says
  "Create its key with `lab-admin keygen <id>`"; it does not say where the key file ends up (`/etc/lab/keys/<id>.key`,
  group `lab`) or that `keygen` prints the key exactly once. Both matter to anyone writing a backend.
- **`lab-admin config`** does not run the manifest's `config.validate` (the UI form does). A line in docs/modules.md
  would save a surprise: after CLI config, test the connection yourself.
- **docs/modules.md → "backend"**: the "own backend" pattern (no `backend.auth`, `X-Lab-Auth`) is one paragraph; a
  10-line example server next to `sdk/python/labauth.py` (or a `backends/_template`) would make it as easy to start
  as a connector.
