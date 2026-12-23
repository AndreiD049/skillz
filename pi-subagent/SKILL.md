---
name: pi-subagent
description: Delegate a task to an external ("foreign") coding agent through the `pi` CLI (for example `pi --provider opencode-go --model gpt-6-luna`), keep a persistent session, answer its QUESTION: lines, and review its work over several rounds. Use when the user asks to run a pi subagent or a non-Claude model as a subagent, or to send it a task, edits or answers.
---

# Running an external subagent with `pi`

`$SCRATCH` below means the session's scratchpad directory.

## Provider and model confirmation (mandatory)

**Before starting any subagent process—including a smoke test—confirm the exact provider and model with the user. Never assume the CLI, script, environment, or prior session's default is acceptable.**

- If the user has not explicitly specified or approved both values for this task, ask them which provider and model to use, and wait. Do not start `pi`, `pi-run.sh`, or any test run until they confirm.
- If either value is missing, confirm the missing value too. Do not silently fill it from `PI_PROVIDER`, `PI_MODEL`, a script default, or a previous task/session.
- Once confirmed, run with those exact values, e.g. `PI_PROVIDER=<confirmed-provider> PI_MODEL=<confirmed-model> pi-run.sh ...`. State the pair in the launch update.
- Keep the confirmed pair for every turn in that session. If either value needs to change, get confirmation before starting the next run.

The script's defaults are fallback configuration only; they are **not** user confirmation.

## The open-pipe trap (read first)

`pi -p "<prompt>"` **reads stdin until EOF whenever stdin is not a TTY**. In a
background Bash call (`run_in_background`), or when you pipe into pi, stdin is
an open pipe that never closes. pi then hangs forever, prints **nothing** (not
even its first `session` event) and writes no session file.

- **Always** run pi with `< /dev/null`.
- Symptom check: empty log or empty output after 30 seconds or more, and no session file → stdin problem, not a slow model.
- Don't put `| tail` / `| head` on pi's output: it hides progress until exit. Log to a file instead.

`scripts/pi-run.sh` does all of this for you. Use it rather than calling pi by hand.

## Scripts

```
~/.claude/skills/pi-subagent/scripts/pi-run.sh <session.jsonl> <prompt | @prompt-file> [log.jsonl]
```
- Runs one turn in the current directory (the project folder pi should edit) and resumes the session when the file exists.
- Env: `PI_PROVIDER` (script fallback `opencode-go`) and `PI_MODEL` (script fallback `gpt-6-luna`) must be set to the user-confirmed values before every new session run; never rely on these fallbacks as confirmation. Also `PI_TIMEOUT` (default 600s), `PI_EXTRA_ARGS`, `PI_STATUS_FILE` (default `<base>.status`), `PI_REPLY_LINES` (default 40), `PI_TMUX` (default 1; `0` disables the tmux pane), `PI_TOOLS` / `PI_EXCLUDE_TOOLS` (pi's `--tools` / `--exclude-tools`), `PI_AUTO_APPROVE` (default 0), `PI_STATUS_PROTOCOL` (default `auto`). See **Permissions** below.
- Writes the event log as JSON lines, then prints the subagent's final text reply to stdout (truncated to `PI_REPLY_LINES`; a truncated reply ends with `[pi-run] reply truncated (N lines) -> <path>`). A trailing `QUESTION:` line is always printed in full.
- The reply goes to `<base>.reply.md` (rewritten every turn); `<base>.current` holds the latest log's path, one line (used by the watcher and the pane; a plain file, since Git Bash can't make real symlinks).
- Changed-files summary on stderr (`[pi-run] changed files:`): in a git work tree, `git status --short` (max 30 lines) plus `git diff` and the untracked list saved to `<base>.<ts>.diff`; otherwise files newer than `<base>.marker` under the cwd.
- Every run ends with `[pi-run] model=... turns=N tokens in=... out=... cost=$... duration=XmYYs` on stderr.
- Exit `0` = done, `3` = the reply's last non-empty line starts with `QUESTION:`, `124` = timeout, other = failure. On any failure (including timeout) the best available partial reply is written to `<base>.reply.md`, printed after a `[pi-run] partial reply:` header, and a short diagnostics summary of the log goes to stderr.
- **Status file.** The script appends a STATUS PROTOCOL to every prompt telling the subagent to overwrite the status file with a one-line activity ("building", "running tests", "finishing up", ...) each time it switches activity. The script writes `starting` before the run and `[pi-run] finished exit=<rc>` after it.
- **tmux live view.** When `$TMUX` is set (and `PI_TMUX` isn't `0`), the script opens a split pane running `pi-pane-view.sh` for the user to watch. The first pane goes to the right of the caller's pane at 50%; parallel sessions stack vertically in that column; focus never moves. There is one pane per session file, reused across turns (tagged with the pane option `@pi_session`). If the user closes it, the next turn opens a new one. tmux errors are ignored, and the run, reply and exit codes don't depend on the pane. It's for the user: keep using the Monitor watcher and the reply as described.
- For long prompts, write them to a file in the scratchpad and pass `@file`, which avoids quoting problems.

- **Permission denials.** When the log has asks that nobody could answer, stderr shows `[pi-run] permission denials: N` with up to 5 examples and a hint. The exit code doesn't change, because the subagent may have worked around them.

```
~/.claude/skills/pi-subagent/scripts/pi-pane-view.sh <session.jsonl> [status-file]
```
- Started by `pi-run.sh` in the tmux pane; you never run it yourself. Follows the log named in `<base>.current` across turns and never exits. It shows the prompt (without the STATUS PROTOCOL), streamed text, dimmed thinking, one line per tool call, the first `PI_VIEW_RESULT_LINES` (default 10) lines of each tool result, errors, and a finish line with exit code and usage.

```
~/.claude/skills/pi-subagent/scripts/pi-status-watch.sh <status-file> [poll-seconds]
```
- Meant as a Monitor command. Every line is `[pi status <elapsed>] <activity>`, e.g. `[pi status 3m12s] running tests`; exits after the `[pi-run] finished` line.
- Merges the status file with the newest `tool_execution_start` in the log named in `<base>.current` (`bash: <cmd>`, `write: <path>`, `edit: <path>`, `read: <path>`); the log is used once the status file has been idle for a while, so models that ignore the protocol still show activity. The log is read incrementally.
- Activity lines are rate-limited: at most one per `PI_STATUS_MIN_INTERVAL` seconds (default 30); inside a window only the newest is emitted when it opens, and the same text is never repeated. The finished line is always immediate.
- If the log's mtime is older than `PI_STALL_SECONDS` (default 120) and the run is not finished, prints one `no log activity for <N>s` warning (re-armed when the log moves).
- `PI_STATUS_QUIET=1` prints only the finished line and stall warnings; use it for short runs.

## Permissions (pi-permission-system)

If the user has the `pi-permission-system` extension (pi-run.sh checks `settings.json` and prints `[pi-run] permissions: ...`), every `ask` rule **denies** in `pi -p`, because there is no UI to answer it. With a typical `bash: "*": "ask"` config, the subagent can't run any command, and writes outside the cwd (including the status file) are denied too. You choose the subagent's permissions for each task:

- **Needs to run commands** (build, tests, git): `PI_AUTO_APPROVE=1`. This passes `--auto-approve`, which approves every `ask`; the user's `deny` rules still deny (verified: `rm -rf *: deny` still blocks).
- **Only reads and edits files**: leave auto-approve off and set `PI_TOOLS=read,edit,write,grep,find,ls` (no bash). The status protocol is dropped automatically in this case, and the watcher falls back to log activity.
- **Narrow the tool set** with `PI_TOOLS` (allowlist) or `PI_EXCLUDE_TOOLS` (denylist; `mcp__*` patterns work) whenever the task doesn't need a tool, especially with auto-approve on.
- Auto-approve grants more than the user's interactive policy does. Tell the user once that you're using it, and why. Don't use it if they asked for subagent actions to be approved, or for work outside the project folder they didn't ask for.
- Pick the setting in the first turn and keep it for every turn of the session. If a run reports `permission denials`, rerun the turn with the right setting instead of asking the subagent to work around it.
- `PI_STATUS_PROTOCOL=0|1` overrides the automatic choice (on, except under the permission system without auto-approve).

## Workflow

1. **Confirm provider/model, then set up.** Before any process launch, obtain the user's explicit confirmation of the exact provider and model (see **Provider and model confirmation** above). Set `PI_PROVIDER` and `PI_MODEL` to that pair on every invocation; do not omit them and fall through to script defaults. Put the session file in the scratchpad, e.g. `$SCRATCH/pi_session.jsonl`. Reuse the same path for every turn so the subagent keeps its context. If the confirmed model or provider is untested, you may run a smoke test only after confirmation, using that same pair.
2. **First prompt.** Include the full requirements and the output path, then add this protocol:
   > If you need clarification, end your reply with a line `QUESTION: <question>` and stop. I will resume this session with `ANSWER: <answer>`. I may later send review feedback in this same session asking for edits.
3. **Run in the background** with `run_in_background: true` (long tasks take several minutes) and wait for the completion notification. Don't poll or sleep.
   - **Right after starting each turn, arm a status monitor**: the `Monitor` tool with command `~/.claude/skills/pi-subagent/scripts/pi-status-watch.sh <base>.status`, a description like `pi subagent status`, and `timeout_ms` matching `PI_TIMEOUT` (max 1800000; re-arm on expiry if the run is still going). For short runs prefix `PI_STATUS_QUIET=1`.
   - On each activity event, tell the user in one short line what the subagent is doing now (e.g. "Subagent: running tests"). Don't do any other work for these events. Status events are rate-limited, so don't expect one per tool call.
   - The monitor exits on its own after the finished line. The Bash completion notification still tells you the turn's result.
4. **Later turns: send only the delta.** The session already holds the requirements. Send just an `ANSWER: ...` or a numbered list of edits, never the original requirements again.
5. **Exit 3 (QUESTION).** Answer from the user's request or sensible defaults. Ask the user only for a decision that is truly theirs. Resume with `pi-run.sh <same session> "ANSWER: ..."`.
6. **Review.** Read the produced files yourself; don't trust the subagent's summary. In round 2+ read the `[pi-run] changed files:` list and the `<base>.<ts>.diff` instead of whole files; in git repos the diff covers only this turn's changes. Check correctness, security (e.g. escaping) and the requirements, and run cheap checks (syntax check, grep for external dependencies). Send concrete, numbered edit requests to the **same session**, saying what to keep unchanged.
   - **Review-round budget.** If the user set a limit, treat it as a hard cap. Otherwise decide yourself: continue while each round fixes real problems (correctness, security, unmet requirements); stop when only nits remain, and don't spend a round on style alone.
   - **Checkpoint.** After 3 rounds, or earlier if the rounds stop making progress (the same issue comes back, a fix breaks something else, or the cost is growing quickly), stop and ask the user whether to continue. Give a short summary: what's fixed, what's still open, and the cost so far (from the `[pi-run]` usage line).
7. **Cancel a run** by stopping the background Bash task (TaskStop), then killing leftovers: `pgrep -af "pi .*--session <session>"` and `kill` the PIDs.
8. **Parallel subagents** are fine: give each one a distinct session file (and status file); logs and reply files derive from the session path.
9. **Report to the user.** Where the output is, what each round changed, which questions the subagent asked, anything you didn't verify (e.g. not clicked through in a browser), and the final usage/cost line.

## Troubleshooting

- `[pi-run] permission denials` or a reply like "approval isn't available" → see **Permissions**; rerun with `PI_AUTO_APPROVE=1` or a suitable `PI_TOOLS`.
- Hang with output → the model or API is slow or stalled. The watcher's stall warning covers this; no need to check log freshness by hand. Kill and retry once.
- Hang with no output → stdin wasn't `/dev/null`, or pi is waiting on an interactive auth or trust prompt. Try `PI_EXTRA_ARGS="--approve"` for project-local files, or `pi auth` (the user runs it with `! pi auth ...`).
- Status stuck while the log grows → the model ignores the status protocol. The watcher derives activity from tool events, and the log is still the source of truth; restate the protocol in the next turn's prompt.
- No `[pi-run] changed files:` output for a file pi says it wrote → check the diff file or run `git status` yourself; pi may have written outside the cwd.
- `pi --help` lists the flags; `pi --list-models <search>` finds model ids.
