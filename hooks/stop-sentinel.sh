#!/bin/bash
# Stop hook used by the tmux-dispatch "driving" pattern.
# Writes a sentinel file when the child Claude Code session finishes a turn,
# so a driver session can wait on the file with `until [ -f ... ]; do sleep N; done`
# in a Bash run_in_background — getting exactly one notification when the
# child stops responding.
#
# Sentinel path:    /tmp/claude-stop-sentinels/<pane_id_no_%>.done
# Sentinel content: <nanosecond_timestamp>\n<raw hook JSON>
#
# The JSON includes `last_assistant_message` so the driver can read the
# child's reply without parsing tmux capture-pane output.
#
# Attach this script via --settings (see hooks/driver-child-settings.json),
# not via your user-level settings.json — otherwise it fires on every Claude
# Code session you start.

set -eu
exec 2>/dev/null
mkdir -p /tmp/claude-stop-sentinels

payload=$(cat || true)

if [ -n "${TMUX_PANE:-}" ]; then
    # Inside a tmux pane — use pane id stripped of leading % (e.g. "%5" -> "5")
    target=$(printf '%s' "$TMUX_PANE" | tr -d '%')
else
    # Fallback: session_id from the hook JSON
    target=$(printf '%s' "$payload" \
        | grep -o '"session_id"[^,}]*' \
        | head -1 \
        | sed 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/')
    target="${target:-unknown-$$}"
fi

sentinel="/tmp/claude-stop-sentinels/${target}.done"
tmpfile="${sentinel}.tmp.$$"

{
    date +%s%N
    printf '%s\n' "$payload"
} > "$tmpfile"
mv -f "$tmpfile" "$sentinel"  # atomic rename so a polling driver never sees a partial file

exit 0
