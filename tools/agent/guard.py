#!/usr/bin/env python3
"""Claude Code PreToolUse hook: the agent's three safeguards, enforced outside the model.

Asks the owner first (permissionDecision "ask") for:
  1. destructive operations on existing VMs or data
  2. exposing services publicly
  3. reading or printing credentials
Everything else passes untouched (the hook prints nothing). A command wrapped in ssh/sudo/bash -c is checked as a
whole string, so `ssh host 'rm -rf /srv'` is caught too. This is a pattern list, not a sandbox: the hard limits are
the Proxmox token's rights and the credentials the agent does not have (docs/agent.md).

Precision rules (each has selftest cases): newlines separate commands like `;` does; `ssh -R` is only a tunnel when
-R is an option of ssh itself (not `ssh-keygen -R`, not `ssh host grep -R`); `git rm --cached` deletes nothing;
redirections are not rm targets and /tmp paths are normalised; the body of a heredoc that only writes a file
(`cat > f <<'EOF'`, `tee f <<EOF`) is text, not commands, unless it has `$(…)`/backticks in an unquoted heredoc,
is piped into an interpreter, or the written file is used again later in the same command.

  python3 guard.py < hook-input.json      (how Claude Code calls it)
  python3 guard.py --selftest             (runs the cases at the bottom)
"""
import json
import os
import posixpath
import re
import shlex
import sys

# Which safeguards ask, chosen in the setup: ~/lab/.claude/guard.json {"safeguards": ["destructive", "exposure",
# "secrets"]}. Missing or unreadable file: all three (never fail open because of a config problem).
ALL = ("destructive", "exposure", "secrets")


def enabled_safeguards():
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "guard.json")) as f:
            got = json.load(f).get("safeguards")
        if isinstance(got, list):
            return set(g for g in got if g in ALL)
    except Exception:
        pass
    return set(ALL)


ON = set(ALL)

SAFE_RM_DIRS = ("/tmp", "/var/tmp")          # anything *below* these (not the directory itself)
SAFE_RM_RELATIVE = ("./tmp/", "tmp/")

# (reason, regex) checked against the full command text, case-insensitive. [^|;&\n] keeps a match inside one command.
DESTRUCTIVE = [
    ("deletes a Proxmox guest or snapshot", r"\b(qm|pct)\s+(destroy|delsnapshot|rollback)\b"),
    ("Proxmox API delete or rollback", r"\bpve\s+delete\b|/snapshot/[^ ]+/rollback\b"),
    ("formats or wipes a disk", r"\b(mkfs(\.\w+)?|wipefs|sgdisk\s+(-Z|--zap)|blkdiscard)\b"),
    ("writes raw to a device", r"\bdd\b[^|;&\n]*\bof=/dev/"),
    ("repartitions a disk", r"\b(fdisk|parted|sfdisk)\b(?![^\n]*\s-l\b)"),
    ("removes LVM/ZFS storage", r"\b(lvremove|vgremove|pvremove|zfs\s+destroy|zpool\s+(destroy|labelclear))\b"),
    # shred of a file is no worse than rm of it (allowed, and how the agent wipes temp copies of keys); a disk is not
    ("shreds a disk", r"\bshred\b[^|;&\n]*\s/dev/"),
    ("deletes Docker data", r"\bdocker\s+(volume\s+(rm|prune)|system\s+prune|rm\s+(-\w*v|--volumes))"
                           r"|\bdocker(-|\s+)compose\b[^|;&\n]*\bdown\b[^|;&\n]*(\s-v\b|--volumes)"),
    ("drops a database or table", r"\b(drop\s+(database|schema|table)|truncate\s+table)\b"),
    ("wipes a database volume or data dir", r"\b(dropdb|mysqladmin\s+drop)\b"),
]
EXPOSURE = [
    ("opens a public tunnel", r"\b(cloudflared|ngrok|frpc|localtunnel|lt\s+--port|bore\s+local|zrok)\b"),
    ("Tailscale funnel/serve", r"\btailscale\s+(funnel|serve)\b"),
    ("UPnP port forward", r"\bupnpc\b"),
]   # reverse SSH tunnels: ssh_reverse_tunnel() below
SECRET_PATHS = [r"\.config/labagent/token", r"\.config/labagent/[\w.-]*\.key\b", r"\.codex/auth\.json",
                r"\.claude/\.credentials\.json",
                r"\.ssh/(id_|labagent_)[\w-]+(?!\.pub)(?![\w-])", r"/etc/pve/priv/", r"\.secrets/"]
# using a secret file without printing it (pve helper, ssh -i) is fine; anything else that names one asks
SECRET_OK_USES = [r"^\s*pve\s", r"\bssh\b[^|;&\n]*-i\s+\S*\.ssh/", r"\bscp\b[^|;&\n]*-i\s+\S*\.ssh/", r"\bssh-keygen\b"]

SEP = re.compile(r"[;&|\n]+|\$\(|`|\)")       # command separators once quotes are gone


# ---------------------------------------------------------------- splitting
def split_commands(cmd):
    """split on unquoted ; & | newline $( ` ) and return the pieces (quotes kept inside a piece)"""
    out, cur, q, i = [], [], None, 0
    while i < len(cmd):
        c = cmd[i]
        if q:
            cur.append(c)
            if c == "\\" and q == '"' and i + 1 < len(cmd):
                cur.append(cmd[i + 1])
                i += 1
            elif c == q:
                q = None
        elif c in "'\"":
            q = c
            cur.append(c)
        elif c == "\\" and i + 1 < len(cmd):
            if cmd[i + 1] != "\n":          # line continuation joins the lines
                cur.append(c + cmd[i + 1])
            i += 1
        elif c in ";&|\n`)" or cmd.startswith("$(", i):
            out.append("".join(cur))
            cur = []
            if c == "$":
                i += 1
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return [p for p in out if p.strip()]


def words_of(part):
    try:
        return shlex.split(part, comments=True)
    except ValueError:
        return part.split()


def views(cmd):
    """the command as word lists: once quote-aware, once with every quote removed (so the inside of
    `ssh host 'a; b'` or `bash -c "…"` is seen as commands too)"""
    for part in split_commands(cmd):
        yield words_of(part)
    for part in SEP.split(re.sub(r"['\"]", " ", cmd)):
        yield part.split()


# ---------------------------------------------------------------- heredocs
HEREDOC = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
INTERPRETER = re.compile(r"\|\s*(sudo\s+(-\S+\s+)*)?(\S*/)?(ba|da|z|k)?sh\b|\|\s*(\S*/)?(ssh|python\d*|perl|ruby|node|"
                         r"xargs|env|eval|source)\b|\|\s*\.\s")


def strip_file_heredocs(cmd):
    """drop the bodies of heredocs that only write a file; keep every other heredoc body (it runs)"""
    lines, out, i = cmd.split("\n"), [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        for m in HEREDOC.finditer(line):
            dash, quote, tag = m.groups()
            j = i
            while j < len(lines) and (lines[j].lstrip("\t") if dash else lines[j]) != tag:
                j += 1
            body = lines[i:j]
            target = _heredoc_file_target(line, m.start())
            runs_later = target and _used_later(target, "\n".join(lines[j + 1:]))
            subst = not quote and any("$(" in b or "`" in b for b in body)
            if target and not runs_later and not subst:
                i = min(j, len(lines))      # skip the body; the closing tag line is kept below
            break                           # one heredoc per line is all the agent writes
    return "\n".join(out)


USES_FILE = {"bash", "sh", "dash", "zsh", "ksh", "source", ".", "python", "python3", "perl", "ruby", "node", "ssh",
             "scp", "rsync", "cp", "mv", "install", "crontab", "at", "xargs", "eval", "exec", "env", "pve"}


def _used_later(target, rest):
    """is the written file run, sourced, copied elsewhere or fed to something later in the same command?"""
    base = posixpath.basename(target)
    for part in split_commands(rest):
        w = words_of(part)
        while w and (w[0] in ("sudo", "nohup", "time", "command") or re.match(r"^\w+=", w[0])):
            w = w[1:]
        if not w:
            continue
        if posixpath.basename(w[0]) == base or (w[0].split("/")[-1] in USES_FILE or re.match(r"python\d", w[0])) \
                and any(posixpath.basename(x.lstrip("<@")) == base for x in w[1:]):
            return True
    return False


def _heredoc_file_target(line, pos):
    """the file a `cat >f <<EOF` / `tee [-a] f <<EOF` line writes, or None if the body goes anywhere else"""
    seg = split_commands(line[:pos] + " ")[-1] if line[:pos].strip() else ""
    after = line[pos:]
    if INTERPRETER.search(after):
        return None
    w = words_of(seg + " " + re.sub(r"<<-?\s*(['\"]?)[A-Za-z_][\w.-]*\1", " ", after))
    while w and (w[0] in ("sudo", "command") or w[0].startswith("-")):
        w = w[1:]
    if not w:
        return None
    if w[0] == "cat":
        for k, x in enumerate(w):
            if x in (">", ">>") and k + 1 < len(w):
                return w[k + 1]
            if re.match(r"^>>?\S", x):
                return x.lstrip(">")
        return None
    if w[0] == "tee":
        files = [x for x in w[1:] if not x.startswith("-") and not x.startswith(">")]
        return files[0] if files else None
    return None


# ---------------------------------------------------------------- rm
def rm_outside_tmp(cmd):
    """recursive rm whose targets are not all below a temp dir (also inside quoted ssh/bash -c strings)"""
    return any(_rm_in(words) for words in views(cmd))


def _safe_rm_target(t):
    if t.startswith(SAFE_RM_RELATIVE) and ".." not in t.split("/"):
        return True
    if not t.startswith("/"):
        return False
    p = posixpath.normpath(t)
    return any(p.startswith(d + "/") and len(p) > len(d) + 1 for d in SAFE_RM_DIRS)


def _rm_in(words):
    for i, w in enumerate(words):
        if w.split("/")[-1] != "rm":
            continue
        if _git_subcommand(words, i):
            if "--cached" in words[i + 1:]:
                continue                     # `git rm --cached` only unstages; the files stay
        args = []
        skip = False
        for a in words[i + 1:]:
            if a in ("&&", "||", "|", ";", "then", "do", "fi", "done", "else", "}"):
                break                        # end of this rm (word lists from unparsable text)
            if skip:
                skip = False
                continue
            if re.match(r"^\d*[<>]{1,2}&?\S*$", a) or re.match(r"^&>>?", a):   # 2>/dev/null, >log, 2>&1, &>f
                skip = bool(re.match(r"^\d*[<>]{1,2}$|^&>>?$", a))             # bare `>`: the file is next
                continue
            args.append(a.rstrip(";"))
            if a.endswith(";"):
                break
        short = "".join(a[1:] for a in args if a.startswith("-") and not a.startswith("--"))
        if "r" not in short.lower() and "--recursive" not in args:
            continue
        targets = [a for a in args if not a.startswith("-")]
        if not targets or not all(_safe_rm_target(t) for t in targets):
            return True
    return False


def _git_subcommand(words, i):
    """is words[i] the subcommand of a `git [-C dir] [-c k=v] …` call?"""
    j = i - 1
    while j >= 0 and words[j].startswith("-") or (j >= 1 and words[j - 1] in ("-C", "-c", "--git-dir", "--work-tree")):
        j -= 1
    return j >= 0 and words[j].split("/")[-1] == "git"


# ---------------------------------------------------------------- ssh -R
SSH_ARG_OPTS = set("BbcDEeFIiJLlmOoPpQRSWw")


def ssh_reverse_tunnel(cmd):
    """ssh/autossh started with -R (or -o RemoteForward), as an option of ssh itself"""
    return any(_ssh_r_in(words) for words in views(cmd))


def _ssh_r_in(words):
    for i, w in enumerate(words):
        prog = w.split("/")[-1]
        if prog not in ("ssh", "autossh"):
            continue
        takes_value = SSH_ARG_OPTS | ({"M"} if prog == "autossh" else set())
        k = i + 1
        while k < len(words) and words[k].startswith("-") and words[k] != "--":
            opt = words[k][1:]
            for n, c in enumerate(opt):
                if c == "R":
                    return True
                if c == "o":
                    val = opt[n + 1:] or (words[k + 1] if k + 1 < len(words) else "")
                    if re.match(r"(?i)\s*remoteforward\b", val):
                        return True
                if c in takes_value:
                    if not opt[n + 1:]:
                        k += 1               # the option's value is the next word
                    break
            k += 1
        # words[k] is the host; whatever follows is the remote command (nested ssh is found by the outer loop)
    return False


# ---------------------------------------------------------------- checks
def check_command(cmd):
    cmd = strip_file_heredocs(cmd)
    if "destructive" in ON:
        for reason, rx in DESTRUCTIVE:
            if re.search(rx, cmd, re.I):
                return "safeguard 1 (" + reason + ")"
        if rm_outside_tmp(cmd):
            return "safeguard 1 (recursive delete outside /tmp)"
    if "exposure" in ON:
        for reason, rx in EXPOSURE:
            if re.search(rx, cmd, re.I):
                return "safeguard 2 (" + reason + ")"
        if ssh_reverse_tunnel(cmd):
            return "safeguard 2 (reverse SSH tunnel)"
    if "secrets" in ON:
        for line in cmd.split("\n"):
            for rx in SECRET_PATHS:
                if re.search(rx, line) and not any(re.search(ok, line) for ok in SECRET_OK_USES):
                    return "safeguard 3 (touches a credential file)"
    return None


def check_tool(name, inp):
    if name == "Bash":
        return check_command(inp.get("command", ""))
    if name in ("Read", "Edit", "Write", "MultiEdit", "NotebookEdit"):
        path = inp.get("file_path", "") or inp.get("notebook_path", "")
        if "secrets" in ON and any(re.search(rx, path) for rx in SECRET_PATHS):
            return "safeguard 3 (credential file)"
    return None


def main():
    global ON
    ON = enabled_safeguards()
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 0  # not our business to break the tool call on bad input
    reason = check_tool(data.get("tool_name", ""), data.get("tool_input") or {})
    if reason:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse", "permissionDecision": "ask",
            "permissionDecisionReason": "Owner approval needed: " + reason}}))
    return 0


SCRATCH = "/tmp/claude-1000/-home-agent-lab/0b1c/scratchpad"
CASES = [  # (tool, input, should ask?)
    ("Bash", "qm destroy 101", True), ("Bash", "pct rollback 167 before", True),
    ("Bash", "pve delete /nodes/pve/qemu/301", True), ("Read", "/home/agent/.config/labagent/anthropic.key", True),
    ("Bash", "pve get /cluster/resources type=vm", False),
    ("Bash", "ssh agent@10.0.0.5 'sudo rm -rf /srv/n8n'", True), ("Bash", "rm -rf /tmp/build", False),
    ("Bash", "rm -r ./data", True), ("Bash", "rm file.txt", False), ("Bash", "rm -rf /var/tmp/x /tmp/y", False),
    ("Bash", "sudo mkfs.ext4 /dev/sdb1", True), ("Bash", "dd if=img of=/dev/sda bs=4M", True),
    ("Bash", "dd if=/dev/zero of=./file bs=1M count=1", False), ("Bash", "sudo fdisk -l", False),
    ("Bash", "docker compose down -v", True), ("Bash", "docker compose down", False),
    ("Bash", "docker volume prune -f", True), ("Bash", "docker compose up -d", False),
    ("Bash", "psql -c 'DROP DATABASE n8n'", True), ("Bash", "cloudflared tunnel --url http://localhost:5678", True),
    ("Bash", "sudo tailscale funnel 443", True), ("Bash", "ssh -R 80:localhost:5678 serveo.net", True),
    ("Bash", "ssh -i ~/.ssh/labagent_ed25519 agent@10.0.0.5 uptime", False),
    ("Bash", "cat ~/.config/labagent/token", True), ("Bash", "pve get /version", False),
    ("Bash", "cat ~/.ssh/labagent_ed25519.pub", False), ("Bash", "base64 ~/.codex/auth.json", True),
    ("Bash", "apt-get install -y docker.io", False), ("Bash", "curl -fsSL https://get.docker.com | sh", False),
    ("Read", "/home/agent/.config/labagent/token", True), ("Read", "/home/agent/lab/CLAUDE.md", False),
    ("Bash", "systemctl restart nginx", False), ("Bash", "shred -u je.json je.bak.json", False),
    ("Bash", "shred -n 3 /dev/sdb", True), ("Bash", "ssh root@10.0.0.5 'shred -vz /dev/sda'", True),
    ("Bash", "zfs destroy rpool/data/vm-101-disk-0", True),
    # false alarms that used to ask
    ("Bash", "ssh-keygen -R 192.168.1.201", False),
    ("Bash", "ssh-keygen -f ~/.ssh/known_hosts -R '[10.0.0.5]:2222' && ssh agent@10.0.0.5 true", False),
    ("Bash", "ssh agent@10.0.0.5 'uptime'\ngrep -R 'listen' /etc/nginx", False),
    ("Bash", "ssh agent@10.0.0.5 grep -R error /var/log/syslog", False),
    ("Bash", "ssh -o BatchMode=yes -p 22 agent@10.0.0.5 'docker ps'\nls -R /opt", False),
    ("Bash", "git rm -r --cached node_modules", False), ("Bash", "git -C ~/repo rm -r --cached tools/phase0", False),
    ("Bash", "rm -rf " + SCRATCH + "/build", False), ("Bash", "rm -rf " + SCRATCH + " 2>/dev/null", False),
    ("Bash", "rm -rf /tmp/x 2>/dev/null; ls ~/lab", False), ("Bash", "rm -rf /tmp/a\nls -la ~/lab/notes", False),
    ("Bash", "rm -rf /tmp/a >/dev/null 2>&1", False), ("Bash", "rm -rf /tmp/a > /tmp/log", False),
    ("Bash", "cat > notes/x.md <<'EOF'\nTo remove a guest: pve delete /nodes/pve/qemu/301\nrm -rf /srv/old\n"
             "ssh -R 80:localhost:80 x\nEOF\ngit add notes/x.md", False),
    ("Bash", "sudo tee /opt/app/README <<EOF\nnever run qm destroy here\nEOF", False),
    ("Bash", "cat <<'EOF' > docs/guard.md\ncat ~/.config/labagent/token is blocked\nEOF", False),
    # real dangers that still ask
    ("Bash", "ssh -fNR 8080:localhost:80 vps", True), ("Bash", "ssh -p 2222 -R 80:localhost:80 vps", True),
    ("Bash", "autossh -M 0 -R 80:localhost:80 vps", True), ("Bash", "ssh -o RemoteForward='80 localhost:80' vps", True),
    ("Bash", "/usr/bin/ssh -NR 9000:localhost:22 vps", True),
    ("Bash", "ssh agent@10.0.0.5 'ssh -R 80:localhost:80 vps'", True),
    ("Bash", "git rm -r tools/agent", True), ("Bash", "rm -rf /tmp/../home/agent/lab", True),
    ("Bash", "rm -rf /tmp", True), ("Bash", "rm -rf /tmpx/data", True),
    ("Bash", "rm -rf /tmp/a /srv/data 2>/dev/null", True), ("Bash", "echo ok\nrm -rf ~/lab", True),
    ("Bash", "cd /x && \\\n  rm -rf data", True), ("Bash", "bash -c 'rm -rf /opt/n8n'", True),
    ("Bash", "rm --recursive /srv/x", True), ("Bash", "sudo rm -fR /opt/n8n", True),
    ("Bash", "find /srv -name x -exec rm -rf {} +", True),
    ("Bash", "cat > /tmp/x.sh <<'EOF'\nqm destroy 101\nEOF\nbash /tmp/x.sh", True),
    ("Bash", "cat <<EOF | bash\nqm destroy 101\nEOF", True),
    ("Bash", "cat > /tmp/out <<EOF\n$(cat ~/.config/labagent/token)\nEOF", True),
    ("Bash", "bash <<'EOF'\nrm -rf /srv/n8n\nEOF", True), ("Bash", "ssh root@10.0.0.5 <<'EOF'\nqm destroy 101\nEOF", True),
    ("Bash", "python3 - <<'EOF'\nimport os; os.system('qm destroy 101')\nEOF", True),
    ("Bash", "cat > /tmp/job <<'EOF'\npve delete /nodes/pve/qemu/301\nEOF\nsudo cp /tmp/job /etc/cron.d/job", True),
    ("Bash", "cat > x.sh <<'EOF'\nqm destroy 101\nEOF\nchmod +x x.sh && ./x.sh", True),
    ("Bash", "ssh -M -S /tmp/c vps true", False),
    ("Bash", "tee /etc/cron.d/x <<EOF\nok\nEOF\npve delete /nodes/pve/qemu/301", True),
]


def selftest():
    global ON
    bad = 0
    ON = {"exposure", "secrets"}  # a switched-off safeguard really stops asking
    if check_tool("Bash", {"command": "qm destroy 101"}) or not check_tool("Bash", {"command": "ngrok http 80"}):
        bad += 1
        print("FAIL safeguard selection")
    ON = set(ALL)
    for tool, value, want in CASES:
        inp = {"command": value} if tool == "Bash" else {"file_path": value}
        got = check_tool(tool, inp) is not None
        if got != want:
            bad += 1
            print("FAIL %s %r: asks=%s, expected %s" % (tool, value, got, want))
    print("guard selftest: %d cases, %d failed" % (len(CASES), bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(selftest() if "--selftest" in sys.argv else main())
