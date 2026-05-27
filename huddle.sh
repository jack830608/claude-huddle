#!/usr/bin/env bash
# huddle.sh — manage the claude-huddle known-agent registry (agents.json).
#
# The registry is the single source of truth for which agents start.sh can
# spawn. Editing it through this CLI avoids hand-editing JSON (and the trailing
# -comma mistakes that come with it). agents.json is gitignored (it holds your
# local absolute paths) — see agents.example.json for the format.
#
#   ./huddle.sh list
#   ./huddle.sh register <agent_id> <path/to/repo>
#   ./huddle.sh remove <agent_id>

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REGISTRY="$HERE/agents.json"

usage() {
  cat <<EOF
usage: huddle.sh <command>

  list                          show registered agents
  register <agent_id> <path>    add or update an agent (path must exist)
  remove <agent_id>             unregister an agent

registry: $REGISTRY
EOF
}

[ -f "$REGISTRY" ] || echo '{}' > "$REGISTRY"

cmd="${1:-}"
[ "$#" -gt 0 ] && shift || true

case "$cmd" in
  list|ls)
    python3 - "$REGISTRY" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
if not data:
    print("(registry empty)"); sys.exit(0)
w = max(len(k) for k in data)
for k, v in data.items():
    print(f"  {k.ljust(w)}  {v}")
PY
    ;;

  register|add)
    id="${1:-}"; path="${2:-}"
    if [ -z "$id" ] || [ -z "$path" ]; then
      echo "usage: huddle.sh register <agent_id> <path>"; exit 1
    fi
    if ! printf '%s' "$id" | grep -qE '^[A-Za-z0-9._-]+$'; then
      echo "invalid agent_id '$id' — use letters, digits, '.', '-', '_' only."; exit 1
    fi
    abs="$(cd "$path" 2>/dev/null && pwd)" || { echo "path not found: $path"; exit 1; }
    python3 - "$REGISTRY" "$id" "$abs" <<'PY'
import json, sys
f, id, path = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.load(open(f))
verb = "updated" if id in data else "registered"
data[id] = path
open(f, "w").write(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
print(f"{verb} {id} -> {path}")
PY
    ;;

  remove|rm)
    id="${1:-}"
    [ -n "$id" ] || { echo "usage: huddle.sh remove <agent_id>"; exit 1; }
    python3 - "$REGISTRY" "$id" <<'PY'
import json, sys
f, id = sys.argv[1], sys.argv[2]
data = json.load(open(f))
if id not in data:
    print(f"not registered: {id}"); sys.exit(1)
del data[id]
open(f, "w").write(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
print(f"removed {id}")
PY
    ;;

  ""|-h|--help|help)
    usage
    ;;

  *)
    echo "unknown command: $cmd"; echo; usage; exit 1
    ;;
esac
