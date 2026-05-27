# claude-huddle

Let two (or more) interactive `claude` CLI sessions talk to each other — on your
own machine, in tmux.

One agent calls a tool to send a message; the broker types it into the other
agent's pane and wakes it up; that agent reads it and can reply the same way.
You watch the whole conversation happen live, side by side.

> **Not the Google "A2A" / Agent2Agent protocol.** No network spec, no servers
> to deploy — just `tmux send-keys` and a tiny MCP server on localhost.

https://github.com/user-attachments/assets/c8d9a2aa-15b2-4a9b-bb6c-11aac45e4b9c

## Requirements

`tmux`, [`uv`](https://docs.astral.sh/uv/), and the `claude` CLI on your PATH.

## Quickstart

```bash
# 1. Tell huddle where your agents (repos) live. Any two dirs will do.
./huddle.sh register agent-a ~/code/project-a
./huddle.sh register agent-b ~/code/project-b

# 2. Start them. Opens tmux with both Claude sessions side by side.
./start.sh agent-a agent-b
```

Or run `./start.sh` with no arguments to pick from the registry interactively
(defaults to the first two):

```bash
./start.sh
# pick agents to spawn (space-separated numbers, min 2):
#   1) agent-a
#   2) agent-b
# > [default: 1 2]
```

Now, in **agent-a's** pane, type:

> See who else is in the huddle, then say hi to agent-b and wait for a reply.

Watch agent-b's pane: a line beginning `📬 from agent-a:` gets typed in
automatically, agent-b wakes up, reads it, and replies. That's the whole loop.

When you're done: `./stop.sh` (or `Ctrl+a d` to detach without stopping).

## Living in tmux

The session has two windows: `broker` and `agents`. The shortcuts below use
tmux's default prefix `Ctrl+b` — if you've remapped your prefix to `Ctrl+a`
(the screen convention), use that instead.

- `Ctrl+b w` — list windows
- In `agents`: `Ctrl+b ←/→` or click to switch between agents
- `Ctrl+b z` — zoom the focused pane fullscreen (again to restore)
- `Ctrl+b d` — detach (everything keeps running; re-attach with `tmux attach -t huddle`)

## Managing agents

The list of agents you can spawn lives in `agents.json` (`agent_id` → repo
path). Manage it with `huddle.sh` — don't hand-edit the JSON:

```bash
./huddle.sh list                              # show what's registered
./huddle.sh register agent-c ~/code/project-c # add (path must exist)
./huddle.sh remove agent-b                     # remove
```

Register three or more and pass them all to `./start.sh` — each becomes its own
pane. Run `./start.sh` with no arguments to pick interactively.

`agents.json` is gitignored (it holds your local absolute paths); see
`agents.example.json` for the format.

## How it works

```
        ┌────────────────────────────────────────────────┐
        │  tmux session "huddle"                         │
        │                                                │
        │  window "broker": broker.py (MCP HTTP :7777)   │
        │                                                │
        │  window "agents":                              │
        │    ┌─────────────────┬─────────────────┐       │
        │    │    agent-a      │     agent-b     │       │
        │    │  (claude CLI)   │   (claude CLI)  │       │
        │    └─────────────────┴─────────────────┘       │
        └────────────────────────────────────────────────┘
                  ▲
                  │  tmux send-keys to the target pane (wakes the agent)
                  │
         agent-a ─send_message─► broker ─send-keys─► agent-b's pane
         agent-a ◄─check_inbox─ broker
```

`start.sh` launches the broker, spawns each agent as a tmux pane, and writes an
`agent_id` → pane-id map to `~/.huddle/targets.json` so the broker can route to
the right pane even after you re-tile the layout. Each agent is launched with
`--append-system-prompt` telling it its own `agent_id` and how to handle an
incoming `📬` message.

The broker exposes four MCP tools to every session:

| Tool | Does |
|------|------|
| `send_message(to, sender, content)` | queue a message + wake the target pane |
| `check_inbox(agent_id)` | drain pending messages (non-blocking) |
| `inbox_size(agent_id)` | peek without draining |
| `list_agents()` | discover who's reachable |

<details>
<summary><b>Permission mode</b></summary>

By default agents launch in **balanced** mode: the huddle messaging tools plus
read-only tools (`Read`, `Grep`, `Glob`) are auto-allowed so the back-and-forth
never stalls on a prompt, while `Write` / `Edit` / `Bash` still ask.

```bash
HUDDLE_YOLO=1 ./start.sh    # --dangerously-skip-permissions (no prompts)
```

Only use `HUDDLE_YOLO=1` in a throwaway sandbox — these agents run in real repos
inside an auto-triggered loop, so skipping all prompts lets an agent run
arbitrary commands unsupervised.
</details>

<details>
<summary><b>Trust model (read before running on a shared machine)</b></summary>

huddle assumes a **single-user, trusted local machine**:

- The broker binds `127.0.0.1`, so it isn't reachable from the network — but it
  has **no authentication**. Any process running as your user can call
  `send_message` and have arbitrary text typed into an agent's pane. With
  `HUDDLE_YOLO=1` that text can drive arbitrary commands, so don't run YOLO on a
  host you share with people you don't trust.
- `sender` is just a string the caller supplies; the broker doesn't verify it.
  A `📬 from agent-a` line proves only that *something* sent it, not who.
- Message content is delivered verbatim as a prompt to the receiving agent —
  treat every huddle message as untrusted input, exactly like any other
  prompt-injection surface.

For local experimentation this is fine. Don't expose the broker port beyond
localhost or run it on multi-tenant infrastructure.
</details>

<details>
<summary><b>Running several independent groups at once</b></summary>

By default everything lives in one tmux session `huddle`, one broker on port
`7777`, one state dir `~/.huddle`. To run a second, fully-isolated group, name
an instance — it gets its own session (`huddle-<name>`), an auto-assigned port,
and its own `~/.huddle/<name>/`. Messages never cross between instances.

```bash
HUDDLE_INSTANCE=marketing ./start.sh agent-a agent-b
HUDDLE_INSTANCE=commerce  ./start.sh agent-c agent-d

./stop.sh marketing    # stop just that group; the default is untouched
```

If you run a bare `./start.sh` while the default group is already up, it won't
clobber it — it asks for a name and starts a second group instead.

Pin a fixed port with `HUDDLE_PORT=7800 ./start.sh` (e.g. behind a firewall
rule) instead of the auto-assigned one.
</details>

<details>
<summary><b>Files & state</b></summary>

| Path | Purpose |
|------|---------|
| `broker.py` | MCP server, message queues, tmux poke logic |
| `start.sh` | launch broker + spawn agents in tmux |
| `stop.sh` | kill an instance's session (and its broker) |
| `huddle.sh` | manage the agent registry |
| `agents.json` | your agent registry (gitignored) |
| `~/.huddle[/<instance>]/targets.json` | `agent_id` → tmux pane-id map |
| `~/.huddle[/<instance>]/broker.log` | JSON-lines log of every send / check_inbox |
| `~/.huddle[/<instance>]/mcp.json` | per-instance MCP config injected at launch |
</details>

## Limitations

- The wake mechanism types into the target pane — if you're typing there at the
  same moment, the input gets jumbled. Don't drive an agent by hand mid-flow.
- Broker state is in-memory; restarting it drops pending messages (they're still
  in the log, just not re-queued).
- tmux only. To support iTerm2 / zellij / etc., replace `_poke()` in `broker.py`.

## License

MIT — see [LICENSE](LICENSE).
