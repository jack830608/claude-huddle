#!/usr/bin/env bash
# Kill a claude-huddle tmux session (also stops that instance's broker).
#
#   ./stop.sh            # default instance  -> session "huddle"
#   ./stop.sh foo        # named instance    -> session "huddle-foo"
#   HUDDLE_INSTANCE=foo ./stop.sh   # same, via env
set -euo pipefail

INSTANCE="${1:-${HUDDLE_INSTANCE:-}}"
SESSION="huddle${INSTANCE:+-$INSTANCE}"

if tmux has-session -t "$SESSION" 2>/dev/null; then
  tmux kill-session -t "$SESSION"
  echo "stopped tmux session '$SESSION'"
else
  echo "no tmux session named '$SESSION' running"
fi
