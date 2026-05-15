---
name: tmux-dispatch
description: Spawn and manage Claude Code sessions in tmux. Use when the user asks to "spawn", "open", "start a session for", "split off", or "launch" a project or agent. Also a programmatic tmux reference for orchestrating many concurrent agents.
---

# tmux-dispatch

Spawn Claude Code sessions inside a single `dispatcher` tmux session and
manage them through shell commands (`tmux send-keys`, `tmux capture-pane`,
etc.).

For the case where one Claude Code session needs to *drive* another (send
prompts and wait for replies), see [`references/driving.md`](references/driving.md).

> Conventions this skill assumes: projects live under `~/Projects/`, `claude`
> is on `$PATH`, and the home-base tmux session is named `dispatcher`. See
> `README.md` if any of those don't match your setup.

---

## Part 1: Spawning a Claude Code Session

### Resolve the project

1. Treat the user's argument as a directory name under `~/Projects/`.
2. If the name is ambiguous, list: `ls ~/Projects/`
3. If the project doesn't exist, ask — don't guess or create it.

### Check for an existing window first

```bash
tmux list-windows -t dispatcher | grep <project>
```

If a window with that name already exists, tell the user and offer to switch
to it instead of opening a duplicate:

```bash
tmux select-window -t dispatcher:<project>
```

### Open the window

```bash
tmux new-window -t dispatcher: -n <project> -c ~/Projects/<project> \
  'claude --dangerously-skip-permissions'
```

`--dangerously-skip-permissions` lets the child run tools without
interactive approval, which is required for any agent-driving-agent
workflow. Remove it if you want the spawned session to prompt.

### Set the model

After the window opens, wait ~2 seconds for Claude Code to initialize, then
send the model command **only if the user specified one**:

| User says | Command to send |
|-----------|----------------|
| "opus" | `/model opus` |
| "sonnet" | `/model sonnet` |
| "haiku" | `/model haiku` |
| nothing | (skip — leave at user's default) |

```bash
sleep 2
tmux send-keys -t dispatcher:<project> '/model sonnet' Enter
```

### Set the effort level

If the user specified an effort level, send it after the model:

| User says | Command |
|-----------|---------|
| "low" | `/effort low` |
| "medium" | `/effort medium` |
| "high" | `/effort high` |
| "max" | `/effort max` |
| nothing | (skip — leave at user's default) |

Some effort levels are model-gated (e.g. `xhigh` on certain Opus versions).
If the user asks for one and the chosen model doesn't support it, Claude
Code will return an error on the slash command — capture-pane and report it
back instead of assuming it worked.

```bash
tmux send-keys -t dispatcher:<project> '/effort high' Enter
```

### Confirm

```bash
tmux list-windows -t dispatcher
```

---

## Part 2: tmux mental model

```
Server  (single background process)
  └── Session  (named workspace — we use "dispatcher" for everything)
        └── Window  (each window = one Claude Code instance)
              └── Pane  (we use one pane per window)
```

You target any entity with `-t`:

- `-t dispatcher` — the session
- `-t dispatcher:<window_name>` — a specific window by name
- `-t dispatcher:<index>` — a window by index (0, 1, 2, ...)
- `-t %3` — a specific pane by its globally-unique pane id

Pane ids (`%0`, `%1`, ...) are issued in spawn order and never reused for the
lifetime of the server. They are the most reliable target — window names can
be renamed, indices can shift if windows close.

---

## Part 3: Inspecting state

```bash
# All sessions
tmux ls

# All windows in the dispatcher session
tmux list-windows -t dispatcher

# All panes in one window
tmux list-panes -t dispatcher:<window>

# Everything: every pane, what it's running, where
tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index}  #{window_name}  #{pane_current_command}  #{pane_current_path}' \
  | column -t

# Capture pane id at spawn time so you don't have to look it up later
PANE_ID=$(tmux new-window -t dispatcher: -n <name> -c <path> -P -F '#{pane_id}' '<command>')

# Is a specific pane still alive?
tmux list-panes -t dispatcher:<window> -F '#{pane_index} #{pane_alive} #{pane_current_command}'
```

---

## Part 4: Driving panes

### send-keys — issue input

```bash
# Send text + Enter
tmux send-keys -t dispatcher:<window> 'npm test' Enter

# Send literal text (preserves quotes, newlines, special chars). Use this
# whenever the prompt contains user-provided strings.
tmux send-keys -t dispatcher:<window> -l 'some long, "quoted" $payload'
sleep 0.3                                          # let the buffer load before submit
tmux send-keys -t dispatcher:<window> C-m          # submit (C-m == Enter)

# Send Ctrl+C to interrupt whatever is running
tmux send-keys -t dispatcher:<window> C-c
```

### capture-pane — read what's on screen

```bash
# Currently visible
tmux capture-pane -t dispatcher:<window> -p

# Last 200 lines of scrollback
tmux capture-pane -t dispatcher:<window> -p -S -200

# Save to a file
tmux capture-pane -t dispatcher:<window> -p > /tmp/<window>.txt
```

### pipe-pane — continuously log to a file

```bash
# Start streaming everything the pane outputs to a file
tmux pipe-pane -t dispatcher:<window> 'tee -a /tmp/<window>.log'

# Stop streaming
tmux pipe-pane -t dispatcher:<window>
```

Useful when you want a complete-history grep target (capture-pane is limited
to the visible viewport + scrollback buffer).

### kill / respawn

```bash
# Kill one window
tmux kill-window -t dispatcher:<window>

# Restart a dead pane with a new command
tmux respawn-pane -k -t dispatcher:<window> 'claude --dangerously-skip-permissions'
```

---

## Part 5: Useful format variables

Format vars work with `display-message -p`, `list-panes -F`, `list-windows -F`.
The set you actually need:

```
#{session_name}           dispatcher
#{window_name}            my-window
#{window_index}           3
#{pane_id}                %12        (globally unique, stable)
#{pane_current_command}   claude
#{pane_current_path}      /home/you/Projects/my-window
#{pane_alive}             1 or 0
```

---

## Part 6: Agentic patterns

### dispatcher as home base

All spawned Claude Code sessions live as **windows inside the single
`dispatcher` session**. Never create new top-level tmux sessions for projects.
This keeps everything addressable by `dispatcher:<window_name>`.

### Sending a task to a running agent

```bash
tmux send-keys -t dispatcher:<window> -l 'implement the drag-and-drop feature in tools/canvas.ts'
sleep 0.3
tmux send-keys -t dispatcher:<window> C-m
```

### Checking what an agent is doing

```bash
tmux capture-pane -t dispatcher:<window> -p | tail -30
```

A working session shows `esc to interrupt` in the status line. An idle
session shows the `❯` prompt with no `esc to interrupt`. Use these as
visual signals only — for reliable completion detection, see
[`references/driving.md`](references/driving.md).

### Interrupt and redirect

```bash
tmux send-keys -t dispatcher:<window> C-c
sleep 0.5
tmux send-keys -t dispatcher:<window> -l 'focus on fixing the auth bug first'
sleep 0.3
tmux send-keys -t dispatcher:<window> C-m
```

### Batch-spawn

```bash
for project in canvas-agent api-refactor test-writer; do
  tmux new-window -t dispatcher: -n $project -c ~/Projects/$project \
    'claude --dangerously-skip-permissions'
  sleep 2
done
```

### Autonomously driving a spawned session

When you need to send a prompt **and wait** for the child to finish before
deciding the next step (research → plan → refine loops), naive
`tail -f` / capture-pane polling is unreliable. Use the Stop-hook +
sentinel-file pattern documented in
[`references/driving.md`](references/driving.md). It ships with a hook
script and `--settings` file in `hooks/`, lets the driver sleep for free
while the child works, and delivers a single push notification on
completion.

---

## Quick reference

| Task | Command |
|------|---------|
| List all dispatched agents | `tmux list-panes -a -F '#{session_name}:#{window_index}  #{window_name}  #{pane_current_command}'` |
| Spawn an agent | `tmux new-window -t dispatcher: -n <n> -c <path> 'claude --dangerously-skip-permissions'` |
| Capture pane id at spawn | append `-P -F '#{pane_id}'` to `new-window` |
| Send a command to an agent | `tmux send-keys -t dispatcher:<n> -l '<text>'; sleep 0.3; tmux send-keys -t dispatcher:<n> C-m` |
| Capture agent output | `tmux capture-pane -t dispatcher:<n> -p` |
| Interrupt an agent | `tmux send-keys -t dispatcher:<n> C-c` |
| Kill a window | `tmux kill-window -t dispatcher:<n>` |
| Check a pane is still alive | `tmux list-panes -t dispatcher:<n> -F '#{pane_alive}'` |
