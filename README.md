# tmux-dispatch

A Claude Code skill for spawning and managing multiple Claude Code sessions
in tmux. Lets a "driver" Claude Code session spawn other sessions in tmux
windows, send them prompts, and reliably wait for replies — useful for
research → plan → refine loops or for fanning out parallel work to multiple
child sessions.

## Contents

```
tmux-dispatch/
├── README.md                          # ← you are here
├── SKILL.md                           # spawning + tmux reference
├── hooks/
│   ├── stop-sentinel.sh               # Stop-hook script (the wake-up signal)
│   └── driver-child-settings.json     # --settings file that attaches the hook
└── references/
    └── driving.md                     # full driver pattern (spawn + drive child)
```

## Install

Drop the folder into your Claude Code skills directory. The conventional
location is:

```
~/.claude/skills/tmux-dispatch/
```

Make the hook script executable:

```bash
chmod +x ~/.claude/skills/tmux-dispatch/hooks/stop-sentinel.sh
```

## Required edit

**`hooks/driver-child-settings.json`** ships with a placeholder hook path.
JSON does not expand `~` or environment variables, so the path must be an
absolute literal. Replace `REPLACE_WITH_ABSOLUTE_PATH_TO_HOOK` with the real
absolute path to `stop-sentinel.sh` on your machine. Example after editing:

```json
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "/home/yourname/.claude/skills/tmux-dispatch/hooks/stop-sentinel.sh",
            "timeout": 5
          }
        ]
      }
    ]
  }
}
```

If you forget this step, spawned child sessions will run fine but the Stop
hook won't fire, so the driver pattern in `references/driving.md` will not
work.

## Optional configuration

These are conventions the skill assumes. None of them are wrong by default,
but if your setup is different, do a search-and-replace across `SKILL.md`
and `references/driving.md`.

| Convention | Default | When to change |
|---|---|---|
| Projects directory | `~/Projects` | You keep code in `~/code`, `~/dev`, etc. |
| tmux session name | `dispatcher` | You want a different home-base name |
| `claude` binary | found on `$PATH` | You installed Claude Code to a non-standard location and need an absolute path |

### Spawn-command flags

The default spawn command includes `--dangerously-skip-permissions` because
this skill is built around one Claude Code session spawning and driving
others, which doesn't work if the child blocks on permission prompts. The
trade-off: spawned sessions have full tool access from the first message.
Remove this flag if you want the child to ask before running tools.

The default spawn command does **not** include `--remote-control`. Add it
in `SKILL.md` if you connect to Claude Code from a phone or remote client
and want spawned sessions reachable.

### Default model and effort

The skill leaves model and effort to your Claude Code user settings unless
the person asking specifies one. If you want spawned sessions to default to
a specific model or effort regardless of user settings, edit the "Set the
model" and "Set the effort level" sections of `SKILL.md`.
