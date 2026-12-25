# gpui_dev

Optional development package for GPUI applications. `mix gpui.server` starts a local
[Model Context Protocol](https://modelcontextprotocol.io) (MCP) server on `127.0.0.1` so
a coding agent can launch, stop, restart, read the stdout/stderr of, inspect, and drive
running GPUI apps.

## Install

Add `gpui_dev` and `bandit` (an optional HTTP server dependency) to your project's
`mix.exs`:

```elixir
defp deps do
  [
    {:gpui_dev, "~> 0.2.0", only: :dev},
    {:bandit, "~> 1.16", only: :dev}
  ]
end
```

Then run `mix deps.get`. Neither `gpui`, `gpui_components`, nor `gpui_native` depends on
`gpui_dev`.

## Start

```sh
mix gpui.server
mix gpui.server --port 4050        # default; --port 0 picks a free port
mix gpui.server --file PATH        # or GPUI_DEV_SERVER_FILE
GPUI_DEV_TOKEN=SECRET mix gpui.server
```

To keep an interactive shell alongside the server:

```sh
iex -S mix gpui.server
```

Apps launched through the server start with `GPUI_INSPECT=1` automatically (and
`GPUI_HEADLESS=1` when `headless: true` is passed). Any other GPUI app already running
with `GPUI_INSPECT=1` is discovered too.

## Connect an agent

On start, `mix gpui.server` prints connection instructions and writes the URL and bearer
token to `GPUI.DevServer.connection_file/0` (default: `<user cache>/gpui/dev/server.json`).

Claude Code:

```sh
claude mcp add --transport http gpui http://127.0.0.1:4050/mcp \
  --header "Authorization: Bearer <token>"
```

Other MCP clients (Streamable HTTP):

```json
{
  "mcpServers": {
    "gpui": {
      "type": "http",
      "url": "http://127.0.0.1:4050/mcp",
      "headers": {
        "Authorization": "Bearer <token>"
      }
    }
  }
}
```

Set `GPUI_DEV_TOKEN` in the environment if you want the client configuration to survive
server restarts; otherwise a random token is generated per run.

## Tools

Host tools:

- `apps` — list launched apps and any other running app with `GPUI_INSPECT=1`.
- `launch` — start an app process (optionally with `command`, `cwd`, `env`, `headless`,
  `name`, `timeout`) and wait until its inspector endpoint answers.
- `stop` — stop a launched app (asks it to exit with `SIGTERM`, then kills it after 5 s).
- `restart` — stop a launched app and start it again with the same command.
- `output` — read captured stdout/stderr (`lines`, `next`, `status`, `exit_status`).

App tools in `tools/list` come from the most recently started app's `specs` command
(falling back to `GPUI.Inspector.Server.specs/0` when no app is running), including
`windows`, `layout`, `tree`, `find`, `at`, `aria_snapshot`, `assigns`, `events`, `logs`,
`capabilities`, `wait_for`, `expect`, `screenshot`, `click`, `dblclick`, `hover`, `move`,
`down`, `up`, `drag`, `scroll`, `scroll_to`, `press`, `type`, `fill`, `clear`, `check`,
`uncheck`, `select_option`, `focus`, `blur`, `record_start`, `record_stop`, and
`run_flow`. Every app tool accepts an optional `app` handle; the most recently started
app is the default.

## Smoke tests (`mix gpui.smoke`)

Replay recorded flow files (`GPUI.Inspector.Flow`) against your app:

```sh
mix gpui.smoke
mix gpui.smoke smoke/save_profile.json --headless
mix gpui.smoke flows/ --command "mix run --no-halt priv/app.exs" --junit _build/smoke.xml
```

Paths may be `.json` files or directories (default: `smoke/*.json`). Every flow in a run
shares the single launched app instance, in name order. If the app exits mid-run,
remaining flows fail immediately with that exit reason rather than timing out.

Options: `--command CMD`, `--cwd DIR`, `--env K=V` (repeatable), `--headless`,
`--timeout MS`, `--step-timeout MS`, `--junit PATH`, and `--fail-fast`. Masked input
steps (`"secret": "<id>"`) read `GPUI_SECRET_<ID>` from the environment. The task always
stops the launched app when it finishes and exits non-zero if any flow failed.

## Security

- **Localhost only**: listens on `127.0.0.1` and serves only `/mcp` (404 elsewhere).
- **Origin check**: requests with a non-localhost `Origin` header are refused (`403`)
  before authentication or body parsing.
- **Bearer token**: every `/mcp` request requires `Authorization: Bearer <token>`,
  checked in constant time; an unset or empty token matches nothing. Launched apps do not
  inherit `GPUI_DEV_TOKEN` or `GPUI_DEV_SERVER_FILE` (unless passed explicitly in `env`).
- **Connection file**: created with owner-only permissions (`0600` on Unix) from birth
  and moved into place atomically. It is removed when the server shuts down normally;
  Ctrl+C or killing the VM leaves it behind with a token that no longer works, and a
  later start replaces it.
- **Command execution**: `launch` runs commands as your OS user — that is its purpose.
  Treat the bearer token and connection file as equivalent to local shell access. No
  shell interprets your command: arguments are split with `OptionParser.split/1` and
  passed directly as argv (`"$@"`), never interpolated into a shell script.
- **Bounds and cleanup**: request bodies, individual output lines (16 KiB), and captured
  line history (10,000 lines) are bounded, unknown methods/tools never create atoms, and
  on Unix a short `sh` wrapper watches stdin so launched apps are stopped (`SIGTERM`,
  then `SIGKILL` after 5 s) even if the server VM halts, crashes, or is killed.

## Limits

- Streamable HTTP request/response only: `GET` and `DELETE` on `/mcp` return `405` (no
  server-initiated SSE stream), and JSON-RPC batches are rejected with `-32600`.
- Stopping an app does not stop programs it started itself, such as a `cargo` build that is
  still running while the app compiles.
- On Windows, launched apps are not wrapped: stopping the server normally kills them and
  Ctrl+C reaches the console group, while abruptly killing the server VM can leave
  launched apps running.
- When running apps with `headless: true`, windows stay hidden and never take focus; on
  Linux no X11/Wayland server is needed and `screenshot` is unavailable; on macOS and
  Windows the system clipboard is still shared with the host desktop.
