#!/usr/bin/env bash
# Live, human-readable view of a pi subagent session, meant to run in a tmux
# pane opened by pi-run.sh. Follows the log named in <base>.current across
# turns (pi-run.sh rewrites that pointer file each turn) and never exits.
#
# Usage: pi-pane-view.sh <session.jsonl | base> [status-file]
#
# Shows: the prompt (minus the STATUS PROTOCOL block), assistant text as it
# streams, thinking (dimmed), one line per tool call, the first
# PI_VIEW_RESULT_LINES (default 10) lines of each tool result, errors, and a
# usage line when pi-run.sh marks the turn finished.
set -u -o pipefail

arg=${1:?session file required}
base=${arg%.jsonl}
status=${2:-$base.status}
exec python3 - "$base" "$status" <<'PY'
import json, os, re, sys, time

base, status_f = sys.argv[1], sys.argv[2]
ptr = base + ".current"   # pi-run.sh writes the current log's path here
res_lines = int(os.environ.get("PI_VIEW_RESULT_LINES") or 10)

RST, DIM, BOLD = "\033[0m", "\033[2m", "\033[1m"
RED, GRN, YEL, CYN, MAG = "\033[31m", "\033[32m", "\033[33m", "\033[36m", "\033[35m"
STATUS_RE = re.compile(r"""^\s*(?:printf|echo)\b[^\n]*?>\s*['"]?[^\s'";]*\.status['"]?\s*;?\s*""")
PROTO_SPLIT = "\n\n---\nSTATUS PROTOCOL"

out = sys.stdout
col0 = True          # cursor at column 0?
mode = None          # "text" | "thinking" while streaming


def w(s):
    global col0
    if not s:
        return
    out.write(s)
    out.flush()
    col0 = s.endswith("\n")


def nl():
    if not col0:
        w(RST + "\n")


def block(text, style="", indent=""):
    nl()
    for line in text.rstrip("\n").split("\n"):
        w(f"{style}{indent}{line}{RST}\n")


def text_of(content):
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(p.get("text") or "" for p in content
                     if isinstance(p, dict) and p.get("type") == "text")


def one_line(s):
    return " ".join(str(s).split())


def tool_label(name, args):
    """Return the one-line label, or None for a status-protocol-only call."""
    args = args if isinstance(args, dict) else {}
    if name == "bash":
        cmd = str(args.get("command") or "")
        cmd = STATUS_RE.sub("", cmd, count=1).strip()
        cmd = re.sub(r"^&&\s*", "", cmd).strip()
        if not cmd:
            return None
        return "bash: " + one_line(cmd)[:200]
    path = (args.get("path") or args.get("file_path") or args.get("filePath")
            or args.get("file") or "")
    if path:
        return f"{name}: {path}"
    return f"tool: {name}" if name else "tool"


class Turn:
    def __init__(self):
        self.hidden = set()      # toolCallIds of status-only writes
        self.model = ""
        self.turns = self.tin = self.tout = 0
        self.cost = 0.0
        self.last_text = ""
        self.finished = False


def handle(d, t):
    global mode
    typ = d.get("type") or ""
    if typ == "session":
        block(f"session {d.get('id', '?')}  cwd={d.get('cwd', '?')}", DIM)
    elif typ == "message_start":
        msg = d.get("message") or {}
        if msg.get("role") == "user":
            txt = text_of(msg.get("content")).split(PROTO_SPLIT, 1)[0].strip()
            if txt:
                block("▶ prompt", BOLD + CYN)
                block(txt, CYN, "  ")
    elif typ == "message_update":
        ev = d.get("assistantMessageEvent") or {}
        et = ev.get("type") or ""
        if et in ("text_start", "thinking_start"):
            nl()
            mode = "thinking" if et == "thinking_start" else "text"
            if mode == "thinking":
                w(DIM + "· thinking\n")
        elif et == "text_delta":
            if mode != "text":
                nl()
                mode = "text"
            w(RST + ev.get("delta", ""))
        elif et == "thinking_delta":
            if mode != "thinking":
                nl()
                mode = "thinking"
            w(DIM + ev.get("delta", "") + RST)
        elif et in ("text_end", "thinking_end"):
            nl()
            mode = None
    elif typ == "tool_execution_start":
        mode = None
        label = tool_label(d.get("toolName") or "", d.get("args"))
        if label is None:
            t.hidden.add(d.get("toolCallId"))
            return
        block("⚙ " + label, YEL)
    elif typ == "tool_execution_end":
        if d.get("toolCallId") in t.hidden:
            return
        txt = text_of((d.get("result") or {}).get("content")).rstrip()
        err = bool(d.get("isError"))
        if not txt and not err:
            return
        lines = txt.split("\n") if txt else ["(error)"]
        shown = lines[:res_lines]
        if len(lines) > res_lines:
            shown.append(f"… ({len(lines) - res_lines} more lines)")
        block("\n".join(shown), RED if err else DIM, "  │ ")
    elif typ == "turn_end":
        msg = d.get("message") or {}
        t.turns += 1
        t.model = msg.get("model") or t.model
        if text_of(msg.get("content")).strip():
            t.last_text = text_of(msg.get("content"))
        u = msg.get("usage") or {}
        try:
            t.tin += int(u.get("input") or 0)
            t.tout += int(u.get("output") or 0)
            c = u.get("cost") or 0
            t.cost += float(c.get("total") or 0) if isinstance(c, dict) else float(c)
        except (TypeError, ValueError):
            pass
        if msg.get("stopReason") == "error" or msg.get("errorMessage"):
            block("✗ " + one_line(msg.get("errorMessage") or "stopReason=error")[:300], RED)
    elif typ in ("error",) or d.get("error"):
        block("✗ " + one_line(d.get("error") or d)[:300], RED)


def finish(t, status_line):
    if t.finished:
        return
    t.finished = True
    m = re.search(r"exit=(\d+)", status_line)
    rc = int(m.group(1)) if m else -1
    # pi-run.sh turns rc 0 into 3 when the reply ends with a QUESTION: line.
    tail = [l for l in t.last_text.split("\n") if l.strip()][-1:]
    if rc == 0 and tail and re.match(r"\s*QUESTION:", tail[0]):
        rc = 3
    label = {0: "done", 3: "QUESTION", 124: "timeout"}.get(rc, "failed")
    color = GRN if rc in (0, 3) else RED
    block(f"■ turn finished: {label} (exit={rc})  model={t.model or '?'} "
          f"turns={t.turns} in={t.tin} out={t.tout} cost=${t.cost:.4f}",
          BOLD + color)


def main():
    block(f"pi session view: {os.path.basename(base)}", BOLD + MAG)
    block("waiting for a turn…", DIM)
    target, offset, t, buf = None, 0, None, b""
    while True:
        try:
            with open(ptr, encoding="utf-8", errors="replace") as fh:
                cur = fh.readline().strip() or None
        except OSError:
            cur = None
        if cur and cur != target:
            if t is not None and not t.finished:
                block("■ turn ended (new turn started)", DIM)
            target, offset, buf, t = cur, 0, b"", Turn()
            block("─" * 60, MAG)
            block(f"turn {time.strftime('%H:%M:%S')}  log={os.path.basename(cur)}", MAG)
        if target:
            # Read the status BEFORE the log: once pi-run.sh writes the
            # finished line, pi has exited, so the log read below is complete.
            done_line = None
            if not t.finished:
                try:
                    with open(status_f, encoding="utf-8", errors="replace") as fh:
                        line = fh.read(200).strip()
                    # pi-run.sh overwrites the status with "starting" BEFORE it
                    # repoints the symlink, so a finished line seen after a
                    # target change always belongs to this turn.
                    if line.startswith("[pi-run] finished"):
                        done_line = line
                except OSError:
                    pass
            try:
                with open(target, "rb") as fh:
                    fh.seek(offset)
                    chunk = fh.read()
                offset += len(chunk)
                buf += chunk
            except OSError:
                pass
            *lines, buf = buf.split(b"\n")
            if done_line and buf.strip():   # pi exited without a final newline
                lines.append(buf)
                buf = b""
            for raw in lines:
                if not raw.strip():
                    continue
                try:
                    d = json.loads(raw)
                except ValueError:
                    block(raw.decode("utf-8", "replace")[:300], RED)
                    continue
                if isinstance(d, dict):
                    handle(d, t)
            if done_line:
                finish(t, done_line)
        time.sleep(0.2)


try:
    main()
except KeyboardInterrupt:
    pass
PY
