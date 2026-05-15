# Driving a child Claude Code session from your driver session

This is the reference for the case where a Claude Code session (the **driver**)
spawns another Claude Code session in tmux (the **child**) and then actually
**runs** it — sending prompts, waiting for replies, and acting on each
response — without polling or eyeballing the pane.

The base `tmux-dispatch` skill (SKILL.md) covers spawning. This doc covers
**driving**: the part after spawn.

> Path conventions used below: skill installed at `~/.claude/skills/tmux-dispatch/`,
> projects under `~/Projects/`, tmux home session `dispatcher`. Adjust for
> your setup (see `README.md`).

---

## TL;DR — the wake-up mechanism in 30 seconds

Naïve attempts (`tail -f log | grep DONE` in a Monitor, capture-pane polling
the spinner, sleeping a fixed amount) are all unreliable. The robust signal
is a **Claude Code Stop hook** on the child:

1. The child is spawned with `--settings` that registers a Stop hook.
2. The Stop hook (`stop-sentinel.sh`, shipped in this skill) fires once per
   child turn — *after the agentic loop has fully stopped* — and writes
   `/tmp/claude-stop-sentinels/<pane_id>.done` containing the hook JSON
   (which includes `last_assistant_message`).
3. The driver:
   - deletes the sentinel ("arms" it),
   - sends a prompt via `tmux send-keys`,
   - starts a `Bash` call with `run_in_background: true` running
     `until [ -f <sentinel> ]; do sleep N; done`.
4. When the child finishes, the file appears, the bash exits, and the driver
   is **re-invoked by the harness with a `<task-notification>`**. No polling.

That last bullet is the entire reason this is reliable: the driver does
*nothing* while the child works. It doesn't burn cache, doesn't poll, doesn't
sit in a Monitor. It just sleeps and gets a single push notification.

---

## Why other patterns fail

| Attempt | Failure mode |
|---|---|
| `Monitor` with `tail -f file \| grep DONE` | Unbounded — `tail -f` never exits even after DONE appears, so the monitor stays armed until its timeout. The driver wakes up *late* (or never), and the cache is repeatedly invalidated. |
| `tmux capture-pane` polling for `❯` prompt | ANSI escapes, line wrapping, status-line text containing `❯`, and the fact that `❯` also appears *while* Claude is busy (just dimmer) all make this brittle. |
| Fixed `sleep` matched to expected duration | Child runtime varies 10×+ across tasks. Either you wait too long or you wake up mid-execution. |
| `claude --print` (one-shot, no tmux) | Loses the multi-turn interactive session. Works for single-shot but not for the research→plan→refine loop. |

The Stop hook avoids all of these because Claude Code itself fires the event
exactly when the agent stops, and the harness already has push notifications
for `Bash run_in_background` completion.

---

## What ships in this skill

```
~/.claude/skills/tmux-dispatch/
├── SKILL.md                                    # spawning + tmux reference
├── README.md                                   # install + required edits
├── hooks/
│   ├── stop-sentinel.sh                        # the Stop-hook script
│   └── driver-child-settings.json              # --settings file to attach it
└── references/
    └── driving.md                              # ← you are here
```

The hook script writes `/tmp/claude-stop-sentinels/<pane_id_no_%>.done` on
every child turn. Sentinel contents:

```
<nanosecond_timestamp>
<raw Stop-hook JSON, including last_assistant_message>
```

It writes via tmpfile + atomic rename, so a polling driver can never read a
partial file.

---

## Spawn — the driver-mode variant

The vanilla spawn in SKILL.md doesn't attach the Stop hook. For driving, use
this variant. Two key additions: `--settings ...` and `-P -F '#{pane_id}'`
to capture the pane id.

```bash
PROJECT=halo
WINDOW=plan-issue-42                                  # any name you'll address it by

PANE_ID=$(tmux new-window -t dispatcher: -n "$WINDOW" \
  -c "$HOME/Projects/$PROJECT" \
  -P -F '#{pane_id}' \
  "claude --dangerously-skip-permissions --settings $HOME/.claude/skills/tmux-dispatch/hooks/driver-child-settings.json")

SENTINEL="/tmp/claude-stop-sentinels/$(printf '%s' "$PANE_ID" | tr -d '%').done"
echo "child pane=$PANE_ID  sentinel=$SENTINEL"
```

Keep `PANE_ID`, `WINDOW`, and `SENTINEL` for the rest of the session. The
pane id is stable for the lifetime of the window and **globally unique**, so
multiple drivers driving multiple children never collide.

### Wait for Claude to finish booting

Don't send a prompt before the welcome screen finishes rendering — your
keystrokes will be eaten or queued in the wrong context. Poll for the
ready-marker:

```bash
# Wait up to 20s for the input prompt to be ready.
for i in $(seq 1 40); do
    if tmux capture-pane -t "$PANE_ID" -p | grep -q 'bypass permissions on'; then
        break
    fi
    sleep 0.5
done
```

### Handle the workspace-trust dialog

The first time Claude Code opens an unfamiliar directory it shows a
"Quick safety check: Is this a project you created or one you trust?"
dialog. `--dangerously-skip-permissions` does **not** suppress it. Auto-accept
if present:

```bash
if tmux capture-pane -t "$PANE_ID" -p | grep -q 'trust this folder'; then
    tmux send-keys -t "$PANE_ID" Enter
    sleep 2
fi
```

(Directories the user has previously trusted do not re-prompt.)

### Set model and effort

For driving work, **sonnet** is almost always the right choice — driver costs
are dominated by the child's tokens, so use the smallest model that does the
job:

```bash
tmux send-keys -t "$PANE_ID" '/model sonnet' Enter
sleep 1
tmux send-keys -t "$PANE_ID" '/effort high' Enter
sleep 1
```

Slash commands like `/model` and `/effort` do **not** fire the Stop hook, so
don't try to wait on a sentinel for them.

---

## Drive — one turn

The canonical four-step pattern. **All four steps every turn.**

```bash
# 1. ARM: delete the sentinel so we can detect the *new* completion.
rm -f "$SENTINEL"

# 2. SEND: -l makes send-keys treat the string as literal (preserves newlines,
#    quotes, etc); the 0.3s gap prevents the Enter from racing the buffer load
#    on long prompts.
tmux send-keys -t "$PANE_ID" -l "$PROMPT"
sleep 0.3
tmux send-keys -t "$PANE_ID" C-m
```

Then in the driver session, run this as a **Bash tool call with
`run_in_background: true`**:

```bash
# 3. WAIT: exits the instant the sentinel appears. One notification only.
until [ -f "$SENTINEL" ]; do sleep 5; done
echo "DONE"
# 4. READ payload for the caller.
tail -1 "$SENTINEL" | python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
print(d.get("last_assistant_message", ""))
'
```

When the bash exits, the harness re-invokes the driver with a
`<task-notification>`. The driver Reads the output file and continues with
the child's reply in hand.

**Critical:** do not `Read` the sentinel in the foreground before the
notification fires. The point of this whole pattern is that the driver
**sleeps cheaply** while the child works.

---

## Reading the child's reply

Two paths, pick by size.

### Small replies — read from the sentinel JSON

The Stop hook JSON includes the full text of the child's final message in
`last_assistant_message`. Verified working up to ~4 KB; treat anything under
~10 KB as safe to read inline.

```bash
tail -1 "$SENTINEL" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["last_assistant_message"])'
```

### Large replies — instruct the child to write a file

For research notes, plans, generated code, etc., always tell the child to
write to a known path and end with a short acknowledgement marker. The
driver reads the file (not the message):

```text
PROMPT="Research <topic>. Write your findings as Markdown to
/tmp/drv/<window>/research.md. When the file is written, reply with exactly:
ARTIFACT WRITTEN"
```

Then in the wait/read step:

```bash
until [ -f "$SENTINEL" ]; do sleep 5; done
# Sanity: child confirmed it wrote the file
grep -q 'ARTIFACT WRITTEN' "$SENTINEL" || { echo "child did not confirm artifact"; exit 1; }
[ -s /tmp/drv/<window>/research.md ] || { echo "artifact missing"; exit 1; }
```

This pattern is also better for diffable workflows (the driver can review
the file across turns) and survives transcript compaction.

---

## Drive — many turns

Each turn is independent: arm → send → wait → read → decide next prompt.
There is no setup to repeat between turns. The child is the same Claude Code
session across turns, with its full memory of the prior conversation.

A typical research→plan loop from the driver:

```
turn 1: send research prompt with file-writing instruction
        wait for sentinel
        read research file
turn 2: based on research, send planning prompt with file-writing instruction
        wait for sentinel
        read plan file
turn 3: ask child for one targeted refinement
        wait for sentinel
        read inline reply
done — tmux kill-window if you're finished with the child
```

Each `wait` is its own `Bash run_in_background` call. The driver yields
between each one.

---

## Timeouts, hangs, and crashes

`Bash run_in_background` is capped at 600s (10 min). For child turns that
might exceed that — long research, big plans — you have two options:

**Option A: Monitor with persistent: true.** Use this when a single child
turn legitimately needs >10 min:

```bash
# In the driver, call Monitor with:
command:  until [ -f "$SENTINEL" ]; do sleep 10; done; echo COMPLETE
persistent: true
```

Each `echo COMPLETE` line becomes a notification. The condition variant
(emit nothing until the file appears, then exit) gives exactly one event.

**Option B: bounded wait with explicit timeout.** Keep using
`run_in_background`, but bake the deadline into the loop so it exits cleanly
on hang:

```bash
DEADLINE=$(($(date +%s) + 540))   # 9 min, just under the 600s cap
while [ ! -f "$SENTINEL" ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do
    sleep 5
done
if [ -f "$SENTINEL" ]; then
    echo "STATUS=ok"
    tail -1 "$SENTINEL"
else
    echo "STATUS=timeout"
    # Snapshot the pane for diagnosis
    tmux capture-pane -t "$PANE_ID" -p -S -200
fi
```

When the driver wakes and sees `STATUS=timeout`, decide whether to:

- send `C-c` to interrupt and re-prompt: `tmux send-keys -t "$PANE_ID" C-c`
- give up: `tmux kill-window -t "$PANE_ID"`
- wait another round.

**Hang detection (no progress, not just slow):** the pane status line shows
`esc to interrupt` while Claude is working, and removes it when idle.
Combined with no sentinel, that means "still running, expected." If the
status line shows neither `esc to interrupt` nor a sentinel after a long
gap, the child may be waiting on a permission prompt the bypass didn't
catch — capture-pane and look for a numbered choice list.

---

## Multiple children in parallel

Pane ids are globally unique, so sentinel paths never collide. Spawn N
children, drive them concurrently by issuing N parallel
`Bash run_in_background` calls, one per child. The harness delivers a
notification per completion in arrival order — the driver naturally
interleaves their results.

```bash
# Driver sketch
PANE_A=$(spawn_one halo plan-a)        # captures sentinel A
PANE_B=$(spawn_one halo plan-b)        # captures sentinel B

# Send to both
arm_and_send "$PANE_A" "$PROMPT_A"
arm_and_send "$PANE_B" "$PROMPT_B"

# Two run_in_background bash calls (one for A, one for B) → two notifications
```

For a *fan-in* "wake me when ALL are done" instead of "wake per child", a
single Monitor watching multiple files works:

```bash
# command in Monitor (persistent: false, with a reasonable timeout_ms)
while :; do
    found=$(ls /tmp/claude-stop-sentinels/{6,7,8}.done 2>/dev/null | wc -l)
    [ "$found" -eq 3 ] && { echo ALL_DONE; break; }
    sleep 5
done
```

---

## Other useful things to know

**Sending Enter.** `tmux send-keys ... Enter` and `tmux send-keys ... C-m`
are equivalent for Claude Code. Prefer `C-m` after `-l "..."` payloads;
prefer `Enter` for trivial one-token commands like `/model sonnet`.

**Multi-line prompts.** `-l` preserves newlines in the payload. Claude Code
treats embedded newlines as soft wraps, not submissions, so the whole
multi-line prompt enters as one block and submits on the final `C-m`.

**Interrupting the child mid-turn.** `tmux send-keys -t "$PANE_ID" C-c`.
The next Stop hook fires when the resulting (interrupted) turn ends, which
is usually immediate. Arm the sentinel before sending C-c if you want to
wait for that confirmation.

**Switching the child's model mid-session.** Slash commands work fine:
`tmux send-keys -t "$PANE_ID" '/model opus' Enter`. No Stop hook fires.
Sleep ~1s before the next prompt so the model switch is applied.

**Killing the child cleanly.** `tmux kill-window -t "$PANE_ID"`. The child's
state is lost — there's no graceful shutdown that preserves the conversation
for resume. If you want resume, capture the `session_id` from the sentinel
JSON before killing, and use `claude --resume <id>` later (note: would have
to be respawned by the driver).

**Don't put the Stop hook in user `settings.json`.** It would fire on every
Claude Code session you ever start, including the driver itself, writing a
sentinel nobody waits on. Attach it via `--settings` only on spawned
children, as shown above.

**`SubagentStop` is different.** That hook fires when the child's Agent /
Task tool subagents finish. We use `Stop`, which fires only when the
top-level child agent stops — exactly the event we care about.

---

## Full driver template

Self-contained, copy and edit. Designed so the driver Claude can paste this
verbatim into a single Bash call to spawn, then issue subsequent
`Bash run_in_background` calls per turn.

### Phase 1 — spawn (single Bash call)

```bash
PROJECT=halo
WINDOW=plan-issue-42

PANE_ID=$(tmux new-window -t dispatcher: -n "$WINDOW" \
  -c "$HOME/Projects/$PROJECT" \
  -P -F '#{pane_id}' \
  "claude --dangerously-skip-permissions --settings $HOME/.claude/skills/tmux-dispatch/hooks/driver-child-settings.json")

SENTINEL="/tmp/claude-stop-sentinels/$(printf '%s' "$PANE_ID" | tr -d '%').done"

# Wait for welcome screen
for i in $(seq 1 40); do
    tmux capture-pane -t "$PANE_ID" -p | grep -q 'bypass permissions on' && break
    sleep 0.5
done

# Auto-accept workspace trust if shown
if tmux capture-pane -t "$PANE_ID" -p | grep -q 'trust this folder'; then
    tmux send-keys -t "$PANE_ID" Enter
    sleep 2
fi

# Configure
tmux send-keys -t "$PANE_ID" '/model sonnet' Enter; sleep 1
tmux send-keys -t "$PANE_ID" '/effort high' Enter; sleep 1

echo "ready: pane=$PANE_ID sentinel=$SENTINEL"
```

The driver records `PANE_ID`, `WINDOW`, `SENTINEL` from stdout for later use.

### Phase 2 — one turn (run as `Bash run_in_background: true`)

```bash
PANE_ID='%6'                                                       # from phase 1
SENTINEL='/tmp/claude-stop-sentinels/6.done'
PROMPT='<your prompt here, possibly multi-line>'

rm -f "$SENTINEL"
tmux send-keys -t "$PANE_ID" -l "$PROMPT"
sleep 0.3
tmux send-keys -t "$PANE_ID" C-m

DEADLINE=$(($(date +%s) + 540))
while [ ! -f "$SENTINEL" ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do sleep 5; done

if [ -f "$SENTINEL" ]; then
    echo "STATUS=ok"
    tail -1 "$SENTINEL" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["last_assistant_message"])'
else
    echo "STATUS=timeout"
    tmux capture-pane -t "$PANE_ID" -p -S -200
fi
```

When the harness delivers the `<task-notification>` for this bash, the
driver `Read`s the output file, parses `STATUS=`, and decides whether to
fire the next turn or recover.

### Phase 3 — teardown

```bash
tmux kill-window -t "$PANE_ID"
rm -f "$SENTINEL"
```

---

## Verified facts (from experimentation, not just docs)

- Stop hook fires **exactly once per top-level turn**, after every tool call
  in that turn has completed. Confirmed with a turn that ran three Bash
  tool calls sequentially: one Stop, fired at the end.
- `last_assistant_message` contains the full final-message text, not a
  truncation, at least up to ~4 KB (tested with a 3,847-character essay).
- A `Bash run_in_background` `until [ -f ... ]; do sleep N; done` exits
  within `N` seconds of file creation and delivers a single
  `<task-notification>`. No polling on the driver's part.
- `tmux send-keys -l "..."` correctly handles multi-line and quoted text;
  the 0.3s gap before `C-m` is sufficient to prevent premature submission
  on long prompts.
- Pane ids issued by `tmux new-window -P -F '#{pane_id}'` are stable for
  the window's lifetime and globally unique, making them the right key for
  the sentinel filename.
