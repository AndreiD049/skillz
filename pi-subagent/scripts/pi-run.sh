#!/usr/bin/env bash
# Run one turn of an external `pi` subagent and print its final reply.
#
# Usage: pi-run.sh <session.jsonl> <prompt | @prompt-file> [log.jsonl]
#
# Env: PI_PROVIDER (default opencode-go), PI_MODEL (default gpt-6-luna),
#      PI_TIMEOUT seconds (default 600), PI_EXTRA_ARGS (extra pi flags),
#      PI_STATUS_FILE (default <session-base>.status; the subagent writes its
#      current activity there, one line, overwritten on every change),
#      PI_REPLY_LINES (default 40; stdout truncation limit),
#      PI_TMUX (default 1; 0 disables the tmux live-view pane),
#      PI_TOOLS / PI_EXCLUDE_TOOLS (pi --tools / --exclude-tools lists),
#      PI_AUTO_APPROVE (default 0; 1 passes --auto-approve when the
#      pi-permission-system extension is installed: in `pi -p` nobody can
#      answer its `ask` rules, so they all deny unless auto-approved; its
#      `deny` rules still apply), PI_STATUS_PROTOCOL (default auto).
# Inside tmux, a split pane (pi-pane-view.sh) shows the session live; one pane
# per session, reused across turns.
# Runs in the current directory. Reusing the same session file resumes the conversation.
#
# Files next to the session: <base>.reply.md (last reply, rewritten every turn),
# <base>.current (one line: path of the latest log), <base>.<ts>.diff (this turn's
# git diff + new untracked files, git repos only), <base>.marker (non-git).
#
# Exit codes: 0 = reply printed, 3 = reply ends with a QUESTION: line,
#             124 = timed out, other = pi failure (see the log).
set -u -o pipefail

session=${1:?session file required}
prompt=${2:?prompt required}
base=${session%.jsonl}
ts=$(date +%s)
log=${3:-$base.$ts.log.jsonl}

if [[ $prompt == @* ]]; then prompt=$(cat "${prompt#@}"); fi

base=$(realpath -m -- "$base")
log=$(realpath -m -- "$log")
reply=$base.reply.md
status=${PI_STATUS_FILE:-$base.status}
status=$(realpath -m -- "$status")
marker=$base.marker
current=$base.current
diff=$base.$ts.diff

# Status file: the subagent overwrites it with its current activity so the
# caller can watch it (scripts/pi-status-watch.sh). Absolute path, because
# the subagent's shell may not share our cwd.
printf '%s\n' "starting" > "$status"

# <base>.current: one line, the absolute path of this turn's log. A plain
# pointer file, not a symlink: Git Bash's `ln -s` copies instead of linking
# and fails when the target doesn't exist yet. On Windows the path is written
# in C:/... form so native Python can open it. Written atomically, and AFTER
# the "starting" write: pi-pane-view.sh relies on that order to ignore the
# previous turn's finished line.
logp=$log
if command -v cygpath >/dev/null 2>&1; then logp=$(cygpath -m -- "$log"); fi
printf '%s\n' "$logp" > "$current.tmp" && mv -f -- "$current.tmp" "$current"

# --- tmux live view ----------------------------------------------------------
# Inside tmux (and unless PI_TMUX=0), show the session in a split pane running
# pi-pane-view.sh. One pane per session, reused across turns (found by the
# pane option @pi_session). The first pane goes right of the caller's pane at
# 50%; later ones stack vertically in that column. Focus never moves. Any
# tmux failure is ignored: the run itself never depends on the pane.
tmux_view() {
  local here viewer pane pi_pane cmd
  [[ -n ${TMUX:-} && ${PI_TMUX:-1} != 0 ]] || return 0
  command -v tmux >/dev/null 2>&1 || return 0
  here=${TMUX_PANE:-$(tmux display-message -p '#{pane_id}' 2>/dev/null)}
  [[ -n $here ]] || return 0

  # Already open for this session (anywhere in the server)? Keep it.
  # Dead panes (remain-on-exit) don't count.
  if tmux list-panes -a -F '#{pane_dead}#{@pi_session}' 2>/dev/null | grep -qxF -- "0$base"; then
    return 0
  fi

  viewer=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")/pi-pane-view.sh
  printf -v cmd '%q %q %q' "$viewer" "$base" "$status"

  # Newest pi pane in the caller's window -> stack under it; else split right.
  pi_pane=$(tmux list-panes -t "$here" -F '#{pane_dead}	#{@pi_session}	#{pane_id}' 2>/dev/null |
    awk -F '\t' '$1 == 0 && $2 != "" { p = $3 } END { print p }')
  if [[ -n $pi_pane ]]; then
    pane=$(tmux split-window -d -v -t "$pi_pane" -P -F '#{pane_id}' "$cmd" 2>/dev/null)
  else
    pane=$(tmux split-window -d -h -l 50% -t "$here" -P -F '#{pane_id}' "$cmd" 2>/dev/null ||
           tmux split-window -d -h -p 50 -t "$here" -P -F '#{pane_id}' "$cmd" 2>/dev/null)
  fi
  [[ -n $pane ]] || return 0
  tmux set-option -p -t "$pane" @pi_session "$base" 2>/dev/null
  tmux select-pane -t "$pane" -T "pi: ${base##*/}" 2>/dev/null
  return 0
}
tmux_view

# --- permissions -------------------------------------------------------------
# pi-permission-system turns every `ask` into a denial in `pi -p` (no UI), and
# that includes the status-file write below (outside the cwd). The caller
# decides per task: PI_AUTO_APPROVE=1 approves asks (denies still deny), and
# PI_TOOLS / PI_EXCLUDE_TOOLS limit which tools the subagent has at all.
agent_dir=${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}
perm=0
if grep -qs 'pi-permission-system' "$agent_dir/settings.json" .pi/settings.json; then
  perm=1
fi
pi_args=()
[[ -n ${PI_TOOLS:-} ]] && pi_args+=(--tools "$PI_TOOLS")
[[ -n ${PI_EXCLUDE_TOOLS:-} ]] && pi_args+=(--exclude-tools "$PI_EXCLUDE_TOOLS")
auto=0
if [[ ${PI_AUTO_APPROVE:-0} == 1 ]]; then
  if (( perm )); then
    auto=1
    pi_args+=(--auto-approve)   # a bare flag: always followed by another option
  else
    echo "[pi-run] PI_AUTO_APPROVE=1 ignored: pi-permission-system not installed" >&2
  fi
fi
(( perm )) && echo "[pi-run] permissions: pi-permission-system, auto-approve=$( ((auto)) && echo on || echo off)" >&2

# The status protocol needs a bash write outside the cwd; under the permission
# system without auto-approve every such write is denied, so leave it out.
proto=${PI_STATUS_PROTOCOL:-auto}
if [[ $proto == auto ]]; then
  proto=1
  (( perm && !auto )) && proto=0
fi

(( proto )) && prompt+="

---
STATUS PROTOCOL (always follow, every turn): keep a status file at
$status
Each time you switch activity (e.g. \"reading code\", \"writing <file>\",
\"building\", \"running tests\", \"fixing test failures\", \"finishing up\"),
FIRST overwrite it with one short line (under 80 chars) by running:
printf '%s\\n' '<activity>' > '$status'
Overwrite (>), never append. Before your final reply, write 'finishing up'."

# Snapshot for the changed-files summary: git status/diff in a work tree,
# otherwise a marker file used with `find -newer`.
cwd=$(pwd)
git_ok=0
git_head=0
snap=""
untracked_before=""
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git_ok=1
  if git rev-parse --verify -q HEAD >/dev/null 2>&1; then
    git_head=1
    # `git stash create` snapshots the tracked state (staged + unstaged)
    # without touching the worktree or the stash list, so the post-run diff
    # shows only this turn's changes. A clean tree has no snapshot commit.
    snap=$(git stash create 2>/dev/null)
    [[ -n $snap ]] || snap=HEAD
    untracked_before=${TMPDIR:-/tmp}/pi-run.$$.untracked
    git ls-files --others --exclude-standard > "$untracked_before" 2>/dev/null
  fi
fi
(( git_ok )) || touch -- "$marker"

# CRITICAL: `pi -p` reads stdin until EOF whenever stdin is not a TTY.
# In a background shell stdin is an open pipe that never closes, so pi
# hangs forever with zero output. Always redirect stdin from /dev/null.
start=$(date +%s)
# shellcheck disable=SC2086
timeout --kill-after=10 "${PI_TIMEOUT:-600}" pi \
  --provider "${PI_PROVIDER:-opencode-go}" \
  --model "${PI_MODEL:-gpt-6-luna}" \
  --session "$session" \
  "${pi_args[@]}" \
  --mode json ${PI_EXTRA_ARGS:-} \
  -p "$prompt" < /dev/null > "$log" 2>&1
rc=$?
end=$(date +%s)
printf '%s\n' "[pi-run] finished exit=$rc" > "$status"
echo "[pi-run] exit=$rc log=$log events=$(wc -l < "$log" 2>/dev/null || echo 0)" >&2

# --- changed files (stderr) ------------------------------------------------
if (( git_head )); then
  # Untracked files that did not exist before this turn.
  new_untracked() {
    git ls-files --others --exclude-standard 2>/dev/null |
      awk -v pre="$untracked_before" '
        BEGIN { while ((getline l < pre) > 0) old[l] = 1 }
        !($0 in old) { print }'
  }
  list=$(
    {
      git diff --name-status "$snap" 2>/dev/null
      new_untracked | awk '{ print "?? " $0 }'
    }
  )
  count=$(printf '%s\n' "$list" | awk 'NF { n++ } END { print n + 0 }')
  {
    echo "[pi-run] changed files:"
    printf '%s\n' "$list" | awk 'NF' | head -n 30
    (( count > 30 )) && echo "  ($((count - 30)) more)"
    (( count == 0 )) && echo "  (none)"
    {
      git diff "$snap" 2>/dev/null
      echo
      echo "--- untracked files ---"
      new_untracked
    } > "$diff"
    echo "[pi-run] diff -> $diff"
  } >&2
  rm -f -- "$untracked_before"
elif (( git_ok )); then
  # Repo without any commit: no snapshot base, use the whole-tree status.
  total=$(git status --short 2>/dev/null | wc -l)
  {
    echo "[pi-run] changed files:"
    git status --short 2>/dev/null | head -n 30
    (( total > 30 )) && echo "  ($((total - 30)) more)"
    (( total == 0 )) && echo "  (none)"
    {
      git diff
      echo
      echo "--- untracked files ---"
      git ls-files --others --exclude-standard
    } > "$diff" 2>/dev/null
    echo "[pi-run] diff -> $diff"
  } >&2
else
  # Exclude the session/log/status/reply files by absolute path, plus VCS noise.
  PI_EXCLUDES=$(printf '%s\n' "$base.jsonl" "$log" "$status" "$reply" "$marker" "$current" "$diff")
  export PI_EXCLUDES
  list=$(find . -newer "$marker" -type f \
           ! -path './.git/*' ! -path '*/node_modules/*' -print 2>/dev/null |
    awk -v cwd="$cwd" '
      BEGIN { n = split(ENVIRON["PI_EXCLUDES"], a, "\n"); for (i = 1; i <= n; i++) ex[a[i]] = 1 }
      { p = $0; sub(/^\.\//, "", p); if (ex[cwd "/" p]) next; print }' |
    LC_ALL=C sort)
  count=$(printf '%s\n' "$list" | awk 'NF { n++ } END { print n + 0 }')
  {
    echo "[pi-run] changed files:"
    printf '%s\n' "$list" | head -n 30
    (( count > 30 )) && echo "  ($((count - 30)) more)"
    (( count == 0 )) && echo "  (none)"
  } >&2
fi

# --- reply extraction, usage line, failure diagnostics (one python call) ----
python3 - "$log" "$reply" "$rc" "$start" "$end" <<'PY'
import json, re, sys

log, replyf, rc, start, end = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])

def assistant_text(msg):
    content = msg.get("content")
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(p.get("text") or "" for p in content
                     if isinstance(p, dict) and p.get("type") == "text")

agent_text = turn_text = msg_text = ""
DENY_MARK = "requires approval, but no interactive UI is available"
calls, denials = {}, []
model, turns, tin, tout, cost = "", 0, 0, 0, 0.0
types, errors, njson = [], [], 0
unparsed = []
raw = b""
try:
    with open(log, "rb") as fh:
        raw = fh.read()
except OSError:
    pass

def num(v):
    try:
        return int(v or 0)
    except (TypeError, ValueError):
        return 0

for line in raw.splitlines():
    try:
        d = json.loads(line)
    except ValueError:
        text_line = line.decode("utf-8", "replace").strip()
        if text_line:
            unparsed.append(" ".join(text_line.split())[:300])
        continue
    if not isinstance(d, dict):
        continue
    njson += 1
    t = d.get("type") or ""
    types.append(t)
    if t == "tool_execution_start":
        calls[d.get("toolCallId")] = d
    elif t == "tool_execution_end" and d.get("isError"):
        res = d.get("result") or {}
        txt = assistant_text(res) if isinstance(res, dict) else ""
        if DENY_MARK in txt:
            st = calls.get(d.get("toolCallId")) or {}
            args = st.get("args") if isinstance(st.get("args"), dict) else {}
            what = args.get("command") or args.get("path") or args.get("file_path") or ""
            m = re.search(r"This '([^']+)' call", txt)
            surface = m.group(1) if m else "?"
            tool = d.get("toolName") or "tool"
            label = tool if surface == tool else "%s (%s)" % (tool, surface)
            denials.append("%s: %s" % (label, " ".join(str(what).split())[:120]))
    if t == "turn_end":
        turns += 1
        msg = d.get("message") or {}
        model = msg.get("model") or model
        usage = msg.get("usage") or {}
        tin += num(usage.get("input"))
        tout += num(usage.get("output"))
        c = usage.get("cost") or 0
        try:
            cost += float(c.get("total") or 0) if isinstance(c, dict) else float(c)
        except (TypeError, ValueError):
            pass
        if (msg.get("stopReason") or "") == "error":
            errors.append("stopReason=error")
        text = assistant_text(msg)
        if text.strip():
            turn_text = text
    elif t == "agent_end":
        for msg in d.get("messages") or []:
            if isinstance(msg, dict) and msg.get("role") == "assistant":
                text = assistant_text(msg)
                if text.strip():
                    agent_text = text
    elif t == "message_end":
        msg = d.get("message") or {}
        if isinstance(msg, dict) and msg.get("role") == "assistant":
            text = assistant_text(msg)
            if text.strip():
                msg_text = text
    for holder in (d, d.get("message")):
        if not isinstance(holder, dict):
            continue
        for key in ("error", "errorMessage"):
            if holder.get(key):
                errors.append("%s %s: %s" % (t or "event", key, str(holder[key]).replace("\n", " ")))

text = agent_text or turn_text or msg_text
with open(replyf, "w", encoding="utf-8") as fh:
    if text.strip():
        fh.write(text.rstrip() + "\n")

dur = max(0, end - start)
print("[pi-run] model=%s turns=%d tokens in=%d out=%d cost=$%.4f duration=%dm%02ds"
      % (model or "unknown", turns, tin, tout, cost, dur // 60, dur % 60), file=sys.stderr)

if denials:
    print("[pi-run] permission denials: %d (asks nobody could answer in -p mode)" % len(denials),
          file=sys.stderr)
    for line in list(dict.fromkeys(denials))[:5]:
        print("  " + line, file=sys.stderr)
    print("  -> rerun with PI_AUTO_APPROVE=1 (deny rules still apply), "
          "optionally narrowed with PI_TOOLS / PI_EXCLUDE_TOOLS", file=sys.stderr)

if rc != 0:
    print("[pi-run] diagnostics:", file=sys.stderr)
    if njson == 0:
        tail = raw[-800:].decode("utf-8", "replace").strip()
        print(tail if tail else "(empty log)", file=sys.stderr)
    else:
        print("  last events: " + ", ".join(types[-5:]), file=sys.stderr)
        for line in unparsed[:3]:
            print("  raw: " + line, file=sys.stderr)
        shown = set()
        for err in errors:
            err = " ".join(str(err).split())[:300]
            if err in shown:
                continue
            shown.add(err)
            print("  " + err, file=sys.stderr)
            if len(shown) >= 8:
                break
        if not shown:
            print("  no error text in log", file=sys.stderr)
PY

# --- print the reply (stdout, truncated) -----------------------------------
limit=${PI_REPLY_LINES:-40}
total=$(awk 'END { print NR }' "$reply" 2>/dev/null || echo 0)
[[ -n $total ]] || total=0

if (( rc != 0 )) && (( total > 0 )); then
  printf '%s\n' "[pi-run] partial reply:" >&2
fi

if (( total > 0 )); then
  if (( total <= limit )); then
    cat -- "$reply"
  else
    head -n "$limit" -- "$reply"
    printf '[pi-run] reply truncated (%s lines) -> %s\n' "$total" "$reply"
    tail -n +"$((limit + 1))" -- "$reply" | grep -E '^[[:space:]]*QUESTION:' || true
  fi
fi

# Exit 3 only on success, and only when the LAST non-empty line is a QUESTION.
if (( rc == 0 )); then
  last=$(awk 'NF { l = $0 } END { print l }' "$reply")
  if [[ $last =~ ^[[:space:]]*QUESTION: ]]; then
    exit 3
  fi
fi
exit "$rc"
