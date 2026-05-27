#!/usr/bin/env bash
# Start the claude-huddle broker + spawn each agent in its own tmux pane.
# After running this, `tmux attach -t huddle` to see everything.

set -euo pipefail

# -- Instance namespacing ----------------------------------------------------
# HUDDLE_INSTANCE lets several fully-isolated brokers run at once. Each instance
# gets its own tmux session, HTTP port, and ~/.huddle state dir, so messages
# never cross between groups. No instance (the default) reproduces the
# single-broker layout exactly: session "huddle", port 7777, ~/.huddle.
INSTANCE="${HUDDLE_INSTANCE:-}"
SESSION="huddle${INSTANCE:+-$INSTANCE}"
BROKER_DIR="$(cd "$(dirname "$0")" && pwd)"
HUDDLE_DIR="$HOME/.huddle${INSTANCE:+/$INSTANCE}"

# Port: explicit HUDDLE_PORT wins; default instance pins 7777 for back-compat;
# any named instance grabs a free ephemeral port (agents are told which via
# --mcp-config, so the exact number never needs to be remembered).
if [ -n "${HUDDLE_PORT:-}" ]; then
  BROKER_PORT="$HUDDLE_PORT"
elif [ -z "$INSTANCE" ]; then
  BROKER_PORT="7777"
else
  BROKER_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
fi

# -- Known agent registry ----------------------------------------------------
# The registry lives in agents.json (agent_id -> repo path), managed via
# ./huddle.sh register|list|remove. This script just loads it into the internal
# "agent_id|path" form the rest of the logic expects, so adding an agent never
# means editing this file. Uses python3 (already required below) to parse JSON.
REGISTRY_FILE="$BROKER_DIR/agents.json"
if [ ! -f "$REGISTRY_FILE" ]; then
  echo "registry not found: $REGISTRY_FILE (register agents with ./huddle.sh register)"; exit 1
fi

KNOWN_AGENTS=()
while IFS= read -r line; do
  [ -n "$line" ] && KNOWN_AGENTS+=("$line")
done < <(python3 - "$REGISTRY_FILE" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except (json.JSONDecodeError, OSError) as e:
    sys.exit(f"failed to read registry: {e}")
for k, v in data.items():
    print(f"{k}|{v}")
PY
)

if [ "${#KNOWN_AGENTS[@]}" -eq 0 ]; then
  echo "registry is empty: add agents with ./huddle.sh register <id> <path>"; exit 1
fi

# -- Resolve which agents to spawn (CLI args > interactive prompt) -----------
AGENTS=()
if [ "$#" -gt 0 ]; then
  for name in "$@"; do
    matched=0
    for k in "${KNOWN_AGENTS[@]}"; do
      if [ "${k%%|*}" = "$name" ]; then
        AGENTS+=("$k"); matched=1; break
      fi
    done
    if [ "$matched" = "0" ]; then
      echo "unknown agent: $name"
      printf "known: "; for k in "${KNOWN_AGENTS[@]}"; do printf "%s " "${k%%|*}"; done; echo
      exit 1
    fi
  done
else
  echo "pick agents to spawn (space-separated numbers, min 2):"
  for i in "${!KNOWN_AGENTS[@]}"; do
    printf "  %d) %s\n" "$((i+1))" "${KNOWN_AGENTS[$i]%%|*}"
  done
  read -r -p "> [default: 1 2] " picks
  picks="${picks:-1 2}"

  seen=""
  for pick in $picks; do
    case " $seen " in
      *" $pick "*) continue ;;
    esac
    seen="$seen $pick"
    idx=$((pick - 1))
    if [ "$idx" -lt 0 ] || [ "$idx" -ge "${#KNOWN_AGENTS[@]}" ]; then
      echo "invalid pick: $pick"; exit 1
    fi
    AGENTS+=("${KNOWN_AGENTS[$idx]}")
  done
fi

if [ "${#AGENTS[@]}" -lt 2 ]; then
  echo "need at least 2 agents; got ${#AGENTS[@]}"; exit 1
fi

echo ">> spawning: $(for a in "${AGENTS[@]}"; do printf "%s " "${a%%|*}"; done)"

# -- Sanity checks -----------------------------------------------------------
command -v tmux >/dev/null || { echo "tmux not found"; exit 1; }
command -v uv   >/dev/null || { echo "uv not found"; exit 1; }
command -v claude >/dev/null || { echo "claude CLI not found"; exit 1; }

if tmux has-session -t "$SESSION" 2>/dev/null; then
  # A deliberately-named instance that already exists is a real conflict —
  # don't silently rename it out from under the user.
  if [ -n "$INSTANCE" ]; then
    echo "tmux session '$SESSION' (instance '$INSTANCE') already exists."
    echo "  attach:  tmux attach -t $SESSION"
    echo "  restart: $BROKER_DIR/stop.sh $INSTANCE && HUDDLE_INSTANCE=$INSTANCE $0"
    exit 1
  fi

  # Default group already running. Rather than just refuse, offer to start a
  # second, fully-isolated group — ask for a name instead of erroring out.
  echo "a default huddle group ('$SESSION') is already running."
  if [ ! -t 0 ]; then
    echo "to start a second independent group: HUDDLE_INSTANCE=<name> $0"
    echo "or stop the running one first: $BROKER_DIR/stop.sh"
    exit 1
  fi
  read -r -p "name a SECOND independent group to start it now (blank = cancel): " INSTANCE
  if [ -z "$INSTANCE" ]; then
    echo "cancelled. (attach the running one with: tmux attach -t $SESSION)"
    exit 1
  fi
  if ! printf '%s' "$INSTANCE" | grep -qE '^[A-Za-z0-9_-]+$'; then
    echo "invalid name '$INSTANCE' — use letters, digits, '-' or '_' only."
    exit 1
  fi

  # Re-derive every instance-scoped value for the chosen name.
  SESSION="huddle-$INSTANCE"
  HUDDLE_DIR="$HOME/.huddle/$INSTANCE"
  if [ -z "${HUDDLE_PORT:-}" ]; then
    BROKER_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
  fi
  if tmux has-session -t "$SESSION" 2>/dev/null; then
    echo "session '$SESSION' also already exists — pick another name, or stop it: $BROKER_DIR/stop.sh $INSTANCE"
    exit 1
  fi
  echo ">> starting second group as instance '$INSTANCE' (session '$SESSION', port $BROKER_PORT)"
fi

# -- MCP config (per-instance, injected at launch — NOT global) --------------
# Each agent connects to THIS instance's broker via --mcp-config, so the server
# is always named "huddle" (tool names stay mcp__huddle__*, system prompt
# unchanged) yet points at the right port even when several brokers run at once.
# We drop any stale user-scope "huddle" registration from older versions so it
# can't shadow the inline config (harmless if none exists).
claude mcp remove --scope user huddle >/dev/null 2>&1 || true
mkdir -p "$HUDDLE_DIR"
MCP_CONFIG_FILE="$HUDDLE_DIR/mcp.json"
cat > "$MCP_CONFIG_FILE" <<EOF
{"mcpServers":{"huddle":{"type":"http","url":"http://localhost:${BROKER_PORT}/mcp"}}}
EOF

# -- Permission mode ---------------------------------------------------------
# Default (balanced): auto-allow only the huddle messaging tools + read-only
# exploration, so the auto-conversation never stalls on a prompt, while
# Write / Edit / Bash still ask. HUDDLE_YOLO=1 skips ALL prompts — only sane in
# a throwaway sandbox, since these agents run in real repos in an auto loop.
if [ "${HUDDLE_YOLO:-0}" = "1" ]; then
  CLAUDE_FLAGS="--dangerously-skip-permissions"
  echo ">> permission mode: YOLO (skip all prompts)"
else
  CLAUDE_FLAGS="--allowedTools mcp__huddle__send_message,mcp__huddle__check_inbox,mcp__huddle__list_agents,mcp__huddle__inbox_size,Read,Grep,Glob"
  echo ">> permission mode: balanced (huddle + read-only auto-allowed; HUDDLE_YOLO=1 to skip all)"
fi

# -- Broker window -----------------------------------------------------------
echo ">> launching broker (instance='${INSTANCE:-default}', port=$BROKER_PORT)"
tmux new-session -d -s "$SESSION" -n broker \
  "cd '$BROKER_DIR' && HUDDLE_PORT='$BROKER_PORT' HUDDLE_DIR='$HUDDLE_DIR' uv run broker.py"

# -- Wait for the broker to accept connections -------------------------------
# Agents launch with --mcp-config pointing at this port; if we spawn them
# before the broker is listening they fail to connect to huddle. On a machine's
# FIRST run `uv run broker.py` must download deps before it binds, which is
# exactly when the race bites. Poll the port until it accepts (or give up).
printf '>> waiting for broker on port %s ' "$BROKER_PORT"
if python3 - "$BROKER_PORT" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
deadline = time.time() + 60  # generous: first run may be installing deps
while time.time() < deadline:
    with socket.socket() as s:
        s.settimeout(0.5)
        if s.connect_ex(("127.0.0.1", port)) == 0:
            sys.exit(0)
    print(".", end="", flush=True)
    time.sleep(0.5)
sys.exit(1)
PY
then
  echo " up"
else
  echo
  echo "!! broker never came up on port $BROKER_PORT (waited 60s)."
  echo "   inspect it:  tmux attach -t $SESSION   (window 'broker')"
  echo "   likely causes: port already in use, or uv still fetching deps on a"
  echo "   slow first run — re-running start.sh usually clears the latter."
  tmux kill-session -t "$SESSION" 2>/dev/null || true
  exit 1
fi

# -- "agents" window: all agents side-by-side as panes -----------------------
# First agent opens the window, subsequent agents split into it. We capture
# the pane_id of each one and write the agent_id -> pane_id map to a JSON
# file the broker reads. pane_id (e.g. "%23") is stable across layout changes,
# so the user can resize / swap / re-tile panes freely.
TARGETS_FILE="$HUDDLE_DIR/targets.json"
mkdir -p "$(dirname "$TARGETS_FILE")"

FIRST=1
JSON_PARTS=()
for entry in "${AGENTS[@]}"; do
  AGENT_ID="${entry%%|*}"
  AGENT_CWD="${entry##*|}"

  if [ ! -d "$AGENT_CWD" ]; then
    echo "!! warning: $AGENT_CWD does not exist, skipping $AGENT_ID"
    continue
  fi

  SYS_PROMPT="You are a claude-huddle agent with agent_id='${AGENT_ID}'. \
When using any mcp__huddle__* tool, always pass agent_id='${AGENT_ID}' (and sender='${AGENT_ID}' for send_message). \
Huddle protocol: a user message starting with '📬 from <agent>:' is an incoming message from another agent — the lines after the colon ARE the content (no need to call check_inbox unless it says [truncated] or you suspect multiple messages are queued). \
React naturally: think about whether to reply, and if so call mcp__huddle__send_message with the other agent's id as 'to'. \
Speak to the human watching your pane in normal language (e.g. 'agent-b says ...'); do not echo the raw 📬 header."

  if [ "$FIRST" = "1" ]; then
    echo ">> launching $AGENT_ID (new 'agents' window)"
    PANE_ID=$(tmux new-window -P -F '#{pane_id}' -t "$SESSION" -n agents \
      "cd '$AGENT_CWD' && claude $CLAUDE_FLAGS --mcp-config '$MCP_CONFIG_FILE' --append-system-prompt \"$SYS_PROMPT\"")
    FIRST=0
  else
    echo ">> launching $AGENT_ID (split right)"
    PANE_ID=$(tmux split-window -P -F '#{pane_id}' -h -t "$SESSION:agents" \
      "cd '$AGENT_CWD' && claude $CLAUDE_FLAGS --mcp-config '$MCP_CONFIG_FILE' --append-system-prompt \"$SYS_PROMPT\"")
  fi

  JSON_PARTS+=("\"$AGENT_ID\": \"$PANE_ID\"")
done

# Even out pane widths
tmux select-layout -t "$SESSION:agents" even-horizontal

# Write the agent_id -> pane_id map
{
  printf '{'
  IFS=,; printf '%s' "${JSON_PARTS[*]}"; unset IFS
  printf '}\n'
} > "$TARGETS_FILE"
echo ">> wrote targets: $TARGETS_FILE"

# -- Done --------------------------------------------------------------------
tmux select-window -t "$SESSION:agents"

echo
echo "instance:              ${INSTANCE:-default}  (session '$SESSION', port $BROKER_PORT)"
echo "logs:                  $HUDDLE_DIR/broker.log"
echo "stop everything:       $BROKER_DIR/stop.sh ${INSTANCE:-}"
echo "attaching to tmux..."
exec tmux attach -t "$SESSION"
