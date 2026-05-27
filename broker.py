#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp[cli]>=1.2.0"]
# ///
"""
claude-huddle broker — let two (or more) Claude CLI sessions message each other.

Each agent is identified by an `agent_id` (string). The broker keeps an inbox
per agent and uses `tmux send-keys` to wake the target session by injecting
a short user prompt into its pane.

Run as a daemon (one process for all agents):
    uv run broker.py

Then in each Claude session register the MCP server once (user scope):
    claude mcp add --transport http --scope user huddle http://localhost:7777/mcp
"""

from __future__ import annotations

import json
import os
import subprocess
import time
from collections import defaultdict, deque
from pathlib import Path

from mcp.server.fastmcp import FastMCP

# ---------------------------------------------------------------------------
# Per-instance config (set by start.sh; defaults reproduce single-instance use)
# ---------------------------------------------------------------------------
# HUDDLE_DIR namespaces targets.json + broker.log so several brokers can run
# side by side; HUDDLE_PORT is the HTTP port this broker binds. Defaults match
# the single-instance layout (~/.huddle, port 7777).
HUDDLE_DIR = Path(os.environ.get("HUDDLE_DIR", str(Path.home() / ".huddle")))
PORT = int(os.environ.get("HUDDLE_PORT", "7777"))

# ---------------------------------------------------------------------------
# Agent registry
# ---------------------------------------------------------------------------
# Targets are tmux pane IDs (e.g. "%23") written by start.sh after it spawns
# each pane. The broker has no hardcoded list — start.sh is the source of
# truth, broker just reads targets.json on every send. This way the registry
# automatically reflects whichever agents the user picked at launch.
TARGETS_FILE = HUDDLE_DIR / "targets.json"
LOG_FILE = HUDDLE_DIR / "broker.log"
LOG_FILE.parent.mkdir(parents=True, exist_ok=True)


def _agents() -> dict[str, str]:
    """Live-read agent_id -> tmux pane id. Empty if start.sh hasn't run yet."""
    if not TARGETS_FILE.exists():
        return {}
    try:
        return json.loads(TARGETS_FILE.read_text())
    except (json.JSONDecodeError, OSError):
        return {}

MAX_HOPS = 10  # safety: refuse to forward messages that have bounced too many times

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
queues: dict[str, deque] = defaultdict(deque)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def _log(event: str, **fields) -> None:
    """Append a JSON line to the broker log."""
    entry = {"ts": time.time(), "event": event, **fields}
    with LOG_FILE.open("a") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def _poke(target: str, prompt: str) -> bool:
    """Inject a user prompt into a tmux pane to wake the agent there.

    Returns False if the target pane is gone (tmux send-keys exits non-zero),
    so the caller can tell the sender the wake didn't land instead of silently
    reporting success.

    Why three calls:
    - `-l` (literal) on the text so content that happens to spell a tmux key
      name ("Enter", "Up", etc.) is typed as characters instead of pressed.
    - Enter is a separate call. Sending text + Enter together wraps both in
      a bracketed-paste sequence, and Claude's TUI then treats the Enter as
      a newline inside the paste instead of a submit.
    """
    r = subprocess.run(["tmux", "send-keys", "-l", "-t", target, prompt], check=False)
    if r.returncode != 0:
        return False
    time.sleep(0.05)
    subprocess.run(["tmux", "send-keys", "-t", target, "Enter"], check=False)
    return True


# ---------------------------------------------------------------------------
# MCP server
# ---------------------------------------------------------------------------
mcp = FastMCP("huddle", host="127.0.0.1", port=PORT)


@mcp.tool()
async def send_message(to: str, sender: str, content: str, hops: int = 0) -> str:
    """Send a message to another agent and wake their session.

    Args:
        to:      Destination agent_id (see list_agents).
        sender:  Your own agent_id (e.g. "agent-a").
        content: The message body.
        hops:    Auto-tracked, do not set manually. Prevents infinite ping-pong.
    """
    agents = _agents()
    if to not in agents:
        return f"unknown agent {to!r}. available: {list(agents)}"
    if hops >= MAX_HOPS:
        _log("dropped_max_hops", to=to, sender=sender, hops=hops)
        return f"refused: hop limit ({MAX_HOPS}) reached, conversation halted"

    msg = {
        "from": sender,
        "content": content,
        "ts": time.time(),
        "hops": hops + 1,
    }
    queues[to].append(msg)
    _log("send", to=to, sender=sender, hops=msg["hops"], bytes=len(content))

    # Wake the target session and let the human see the content inline.
    # The full message is also queued so check_inbox can drain it if the
    # agent prefers a structured read or several messages have stacked up.
    MAX_INLINE = 800
    inline = content if len(content) <= MAX_INLINE else (
        content[:MAX_INLINE] + "\n…[truncated, call check_inbox for full]"
    )
    if not _poke(agents[to], f"📬 from {sender}:\n{inline}"):
        # Pane is gone (agent exited, or targets.json is stale). The message
        # is still queued, so don't pretend it was delivered live.
        _log("poke_failed", to=to, sender=sender, target=agents[to])
        return (
            f"queued for {to}, but their pane could not be woken (it may have "
            f"exited). They'll see it only if they call check_inbox or restart."
        )

    return f"delivered to {to}; they will respond in their session."


@mcp.tool()
async def check_inbox(agent_id: str) -> list[dict]:
    """Drain pending messages for this agent (non-blocking)."""
    msgs = list(queues[agent_id])
    queues[agent_id].clear()
    _log("check_inbox", agent_id=agent_id, count=len(msgs))
    return msgs


@mcp.tool()
async def list_agents() -> dict[str, str]:
    """Discover which agents are reachable."""
    return dict(_agents())


@mcp.tool()
async def inbox_size(agent_id: str) -> int:
    """Peek at how many messages are pending without draining."""
    return len(queues[agent_id])


# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------
if __name__ == "__main__":
    _log("startup", agents=list(_agents()), log=str(LOG_FILE), targets_file=str(TARGETS_FILE))
    mcp.run(transport="streamable-http")
