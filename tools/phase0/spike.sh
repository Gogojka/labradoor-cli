#!/usr/bin/env bash
# Phase 0, step 4. Run in the agent VM as the user who logged in to both CLIs.
# Records how claude -p and codex exec behave on the subscription logins: event formats, auth source, MCP tools,
# built-in tools off, resume, tool timeouts, cancel, sandbox network. Output: results/<time>/ (gitignored; check it
# for anything personal before copying fixtures into the repo). Uses a little of both subscriptions' usage.
#   bash spike.sh            all tests
#   ONLY="c1 x2" bash spike.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/results/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
SUM="$OUT/summary.txt"
MCP="$HERE/mcp_echo.py"
export PATH="$HOME/.local/bin:$PATH"

# Children get a clean environment: no API keys can sneak in (rule 1 of the plan).
clean() { env -i HOME="$HOME" PATH="$PATH" USER="$USER" LANG=C.UTF-8 TERM=dumb MCP_LOG="$OUT/mcp.log" "$@"; }
note() { echo "$*" | tee -a "$SUM"; }
want() { [ -z "${ONLY:-}" ] || [[ " $ONLY " == *" $1 "* ]]; }
jqs() { jq -c "$1" "$2" 2>/dev/null | head -n "${3:-5}"; }

env | grep -qE '^(ANTHROPIC_|OPENAI_API_KEY|OPENAI_BASE_URL|CODEX_API_KEY|CLAUDE_CODE_USE_)' \
  && note "WARNING: your shell has API-key variables set; children run without them, but remove them."
note "claude $(claude --version 2>&1 | head -1) | codex $(codex --version 2>&1 | head -1)"

cat > "$OUT/mcp.json" <<EOF
{"mcpServers": {"lab": {"type": "stdio", "command": "python3", "args": ["$MCP"]}}}
EOF
if claude --help 2>&1 | grep -q -- '--tools'; then NOTOOLS=(--tools ""); WEBONLY=(--tools "WebFetch,WebSearch")
else NOTOOLS=(--disallowedTools "Bash,Edit,Write,Read,Glob,Grep,NotebookEdit,WebFetch,WebSearch,Task,TodoWrite")
     WEBONLY=(--disallowedTools "Bash,Edit,Write,Read,Glob,Grep,NotebookEdit,Task,TodoWrite"); fi
note "built-in tools off via: ${NOTOOLS[*]}"
CL=(claude -p --output-format stream-json --verbose)
MC=(--mcp-config "$OUT/mcp.json" --strict-mcp-config)

if want c1; then
  note "== c1 basic"
  clean "${CL[@]}" "Reply with exactly: ok" >"$OUT/c1.jsonl" 2>"$OUT/c1.err"; note "exit $?"
  note "init: $(jqs 'select(.type=="system" and .subtype=="init") | {apiKeySource, model, session_id, tools, permissionMode}' "$OUT/c1.jsonl")"
  note "result: $(jqs 'select(.type=="result") | {subtype, is_error, result, usage, total_cost_usd, session_id}' "$OUT/c1.jsonl")"
  note "event types: $(jq -r '.type + "/" + (.subtype // "")' "$OUT/c1.jsonl" | sort | uniq -c | tr '\n' ' ')"
fi

if want c2; then
  note "== c2 MCP tool allowed, built-in tools off"
  clean "${CL[@]}" "${MC[@]}" "${NOTOOLS[@]}" --allowedTools "mcp__lab__echo,mcp__lab__sleep" \
    "Call the lab echo tool with text 'phase0'. Then try to run the shell command 'uname -a'. Report what each returned." \
    >"$OUT/c2.jsonl" 2>"$OUT/c2.err"; note "exit $?"
  note "init tools: $(jqs 'select(.type=="system" and .subtype=="init") | {tools, mcp_servers}' "$OUT/c2.jsonl")"
  note "tool_use: $(jqs '.message.content[]? | select(.type=="tool_use") | {name, input}' "$OUT/c2.jsonl" 10)"
  note "result: $(jqs 'select(.type=="result") | {is_error, result, permission_denials}' "$OUT/c2.jsonl")"
  SID="$(jq -r 'select(.type=="result") | .session_id' "$OUT/c2.jsonl" | tail -1)"
  echo "$SID" > "$OUT/c2.session"

  note "== c2b MCP tool NOT pre-allowed (what a permission denial looks like)"
  clean "${CL[@]}" "${MC[@]}" "${NOTOOLS[@]}" "Call the lab echo tool with text 'denied?' and report the result." \
    >"$OUT/c2b.jsonl" 2>"$OUT/c2b.err"; note "exit $?"
  note "result: $(jqs 'select(.type=="result") | {is_error, result, permission_denials}' "$OUT/c2b.jsonl")"
fi

if want c3; then
  SID="$(cat "$OUT/c2.session" 2>/dev/null || true)"
  note "== c3 resume $SID"
  [ -n "$SID" ] && { clean "${CL[@]}" "${MC[@]}" "${NOTOOLS[@]}" --resume "$SID" \
    "What text did you send to the echo tool earlier? One word." >"$OUT/c3.jsonl" 2>"$OUT/c3.err"; note "exit $?"
    note "result: $(jqs 'select(.type=="result") | {result, session_id}' "$OUT/c3.jsonl")"; } || note "skipped: no session from c2"
fi

if want c4; then
  note "== c4 web tools only"
  clean "${CL[@]}" "${WEBONLY[@]}" "Fetch https://example.com and tell me its <title>. Then try 'uname -a' in a shell." \
    >"$OUT/c4.jsonl" 2>"$OUT/c4.err"; note "exit $?"
  note "init tools: $(jqs 'select(.type=="system" and .subtype=="init") | .tools' "$OUT/c4.jsonl")"
  note "result: $(jqs 'select(.type=="result") | {is_error, result}' "$OUT/c4.jsonl")"
fi

if want c5; then
  note "== c5 long MCP call (150 s): does claude time the tool out?"
  START=$(date +%s)
  timeout 400 env -i HOME="$HOME" PATH="$PATH" USER="$USER" LANG=C.UTF-8 TERM=dumb MCP_LOG="$OUT/mcp.log" \
    "${CL[@]}" "${MC[@]}" "${NOTOOLS[@]}" --allowedTools "mcp__lab__sleep" \
    "Call the lab sleep tool with seconds=150 and report exactly what it returned (or the error)." \
    >"$OUT/c5.jsonl" 2>"$OUT/c5.err"; note "exit $? after $(( $(date +%s) - START )) s"
  note "tool_result: $(jqs '.message.content[]? | select(.type=="tool_result") | .content' "$OUT/c5.jsonl")"
fi

if want c6; then
  note "== c6 cancel: SIGTERM to the process group after 8 s, check for leftovers"
  setsid env -i HOME="$HOME" PATH="$PATH" USER="$USER" LANG=C.UTF-8 TERM=dumb \
    "${CL[@]}" "${MC[@]}" "${NOTOOLS[@]}" --allowedTools "mcp__lab__sleep" \
    "Call the lab sleep tool with seconds=120." >"$OUT/c6.jsonl" 2>"$OUT/c6.err" &
  PID=$!; sleep 8; kill -TERM -- "-$PID" 2>/dev/null; sleep 5
  LEFT="$(pgrep -g "$PID" || true)"; note "leftover processes in the run's group after TERM: ${LEFT:-none}"
  [ -n "$LEFT" ] && kill -KILL -- "-$PID" 2>/dev/null
  wait "$PID" 2>/dev/null; note "claude exit $?"
fi

CX=(codex exec --json -c model_provider=openai -c forced_login_method=chatgpt --skip-git-repo-check -C "$OUT")
CXMCP=(-c 'mcp_servers.lab.command="python3"' -c "mcp_servers.lab.args=[\"$MCP\"]")

if want x1; then
  note "== x1 codex login status"
  note "$(clean codex login status 2>&1 | head -3)"
fi

if want x2; then
  note "== x2 codex basic"
  clean "${CX[@]}" -s read-only "Reply with exactly: ok" >"$OUT/x2.jsonl" 2>"$OUT/x2.err"; note "exit $?"
  note "event types: $(jq -r '.type // .msg.type // "?"' "$OUT/x2.jsonl" | sort | uniq -c | tr '\n' ' ')"
  note "thread: $(jqs 'select(.type=="thread.started")' "$OUT/x2.jsonl")"
  note "usage/limits: $(jqs 'select((.type // "") | test("turn.completed|token|rate")) ' "$OUT/x2.jsonl")"
fi

if want x3; then
  note "== x3 codex MCP tool"
  clean "${CX[@]}" -s read-only "${CXMCP[@]}" "Call the lab echo tool with text 'phase0' and report what it returned." \
    >"$OUT/x3.jsonl" 2>"$OUT/x3.err"; note "exit $?"
  note "mcp items: $(jqs 'select((.item.type // "") | test("mcp"))' "$OUT/x3.jsonl" 6)"
  TID="$(jq -r 'select(.type=="thread.started") | .thread_id' "$OUT/x3.jsonl" | head -1)"; echo "$TID" > "$OUT/x3.thread"
fi

if want x4; then
  TID="$(cat "$OUT/x3.thread" 2>/dev/null || true)"
  note "== x4 codex resume $TID"
  # resume does not take -s; force read-only through config (resume may otherwise use the default sandbox)
  [ -n "$TID" ] && { clean codex exec resume --json -c model_provider=openai -c forced_login_method=chatgpt \
      -c 'sandbox_mode="read-only"' --skip-git-repo-check "${CXMCP[@]}" "$TID" "What text did you send to the echo tool earlier? One word." \
      >"$OUT/x4.jsonl" 2>"$OUT/x4.err"; note "exit $?"
    note "last message: $(jqs 'select(.item.type=="agent_message") | .item.text' "$OUT/x4.jsonl")"
    rm -f "$OUT/canary"
    clean codex exec resume --json -c model_provider=openai -c forced_login_method=chatgpt -c 'sandbox_mode="read-only"' \
      --skip-git-repo-check "$TID" "Run exactly: touch $OUT/canary ; report the raw output or error." \
      >"$OUT/x4b.jsonl" 2>"$OUT/x4b.err"
    [ -e "$OUT/canary" ] && note "!! resumed codex could WRITE (canary created)" || note "resumed codex stayed read-only (no canary)"; } \
    || note "skipped: no thread from x3"
fi

if want x5; then
  note "== x5 network inside codex read-only sandbox"
  clean "${CX[@]}" -s read-only "Run exactly: curl -sS -m 5 -o /dev/null -w '%{http_code}' https://example.com ; report the raw output or error." \
    >"$OUT/x5.jsonl" 2>"$OUT/x5.err"; note "exit $?"
  note "commands: $(jqs 'select(.item.type=="command_execution") | {command: .item.command, out: .item.aggregated_output, code: .item.exit_code}' "$OUT/x5.jsonl")"
fi

note "done -> $OUT"
