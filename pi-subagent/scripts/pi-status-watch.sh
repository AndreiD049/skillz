#!/usr/bin/env bash
# Print activity lines for a pi subagent; exit when pi-run.sh marks the turn
# finished. Meant as a Monitor command.
#
# Usage: pi-status-watch.sh <status-file> [poll-seconds (default 1)]
#
# Log path: read from <base>.current, where base = status path minus
# `.status` (pi-run.sh writes the current turn's log path there each turn).
# Env: PI_STATUS_MIN_INTERVAL (default 30s between activity lines),
#      PI_STALL_SECONDS (default 120; warn once when the log stops moving),
#      PI_STATUS_QUIET=1 (only finished + stall lines).
set -u -o pipefail

f=${1:?status file required}
iv=${2:-1}
exec python3 - "$f" "$iv" <<'PY'
import json, os, re, sys, time

f, iv = sys.argv[1], float(sys.argv[2])
base = f[:-len(".status")] if f.endswith(".status") else f
ptr = base + ".current"   # one line: path of the current turn's log
min_iv = float(os.environ.get("PI_STATUS_MIN_INTERVAL") or 30)
stall_s = float(os.environ.get("PI_STALL_SECONDS") or 120)
quiet = os.environ.get("PI_STATUS_QUIET", "") not in ("", "0")
STATUS_RE = re.compile(r"""^\s*(?:printf|echo)\b[^\n]*?>\s*['"]?[^\s'";]*\.status['"]?\s*;?\s*""")

t0 = time.monotonic()
wall0 = time.time()
last_emit = -1e9
last_text = None
last_status = None
status_at = t0          # when the status file last changed
pending = None          # newest candidate inside the rate-limit window
offset = 0              # bytes of log already parsed
log_target = None       # log path last read from the pointer file
latest_log = None       # (activity, monotonic time it arrived)
warned_mtime = None


def elapsed():
    s = int(time.monotonic() - t0)
    return f"{s}s" if s < 60 else f"{s // 60}m{s % 60:02d}s"


def emit(text):
    global last_emit, last_text
    print(f"[pi status {elapsed()}] {text}", flush=True)
    last_emit = time.monotonic()
    last_text = text


def one_line(s):
    return " ".join(s.split())


def parse(line):
    try:
        d = json.loads(line)
    except ValueError:
        return None
    if not isinstance(d, dict) or d.get("type") != "tool_execution_start":
        return None
    name = d.get("toolName") or ""
    args = d.get("args") if isinstance(d.get("args"), dict) else {}
    if name == "bash":
        cmd = str(args.get("command") or "")
        # Drop the leading status-protocol printf, if any.
        cmd = STATUS_RE.sub("", cmd, count=1).strip()
        cmd = re.sub(r"^&&\s*", "", cmd).strip()
        if not cmd:            # event was only the status write
            return None
        return "bash: " + one_line(cmd)[:60]
    path = (args.get("path") or args.get("file_path") or args.get("filePath")
            or args.get("file") or "")
    if path:
        return f"{name}: {path}" if name else f"path: {path}"
    return f"tool: {name}" if name else None


while True:
    now = time.monotonic()

    # (a) status file -------------------------------------------------------
    try:
        st = os.stat(f)
        with open(f, "rb") as fh:
            cur = one_line(fh.read(400).decode("utf-8", "replace"))
    except OSError:
        st, cur = None, ""
    if cur != last_status:
        last_status = cur
        status_at = now
        if cur.startswith("[pi-run] finished"):
            # Ignore a finished line written before this watcher started.
            if st is not None and st.st_mtime >= wall0 - 5:
                emit(cur)
                sys.exit(0)
        elif cur and not quiet:
            pending = cur

    # (b) log activity ------------------------------------------------------
    mtime = size = None
    fresh = False
    log = None
    try:
        with open(ptr, encoding="utf-8", errors="replace") as fh:
            log = fh.readline().strip() or None
        if log is not None:
            if log != log_target:   # new turn -> new log file
                log_target, offset, latest_log = log, 0, None
            lst = os.stat(log)
            mtime, size = lst.st_mtime, lst.st_size
            # A log from an earlier turn (written before this watcher
            # started) is ignored: no activity, no stall check.
            fresh = mtime >= wall0 - 5
    except OSError:
        pass
    if not quiet and fresh and size is not None:
        if size < offset:
            offset = 0
        chunk = b""
        try:
            with open(log, "rb") as fh:
                fh.seek(offset)
                chunk = fh.read()
        except OSError:
            pass
        cut = chunk.rfind(b"\n")
        if cut >= 0:
            data = chunk[:cut + 1]
            offset += len(data)
            for line in data.splitlines():
                act = parse(line)
                if act:
                    latest_log = (act, now)

        # Once the status file has been idle for a while, trust the log,
        # including activity seen before the idle threshold was reached.
        if latest_log and latest_log[1] >= status_at and now - status_at >= 10:
            pending = latest_log[0]

    # Stall warning (always emitted, bypasses the rate limit) ---------------
    if fresh and mtime is not None:
        age = time.time() - mtime
        if age > stall_s and warned_mtime != mtime:
            text = f"no log activity for {int(age)}s"
            if text != last_text:
                emit(text)
            warned_mtime = mtime

    # Rate-limited activity emission ---------------------------------------
    if pending is not None and now - last_emit >= min_iv:
        if pending != last_text:
            emit(pending)
        pending = None

    time.sleep(iv)
PY
