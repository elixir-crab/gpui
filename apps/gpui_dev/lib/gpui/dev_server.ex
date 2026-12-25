defmodule GPUI.DevServer do
  @moduledoc """
  The local MCP development server for GPUI applications started by `mix gpui.server`.

  It listens on `127.0.0.1` and serves `/mcp`, a
  [Model Context Protocol](https://modelcontextprotocol.io) endpoint (Streamable HTTP,
  JSON-RPC 2.0) that lets a coding agent launch, stop and restart GPUI applications, read
  their stdout/stderr, and inspect and drive their windows with every `GPUI.Inspector`
  command (`find`, `click`, `type`, `fill`, `expect`, `screenshot`, ...). Every request
  to `/mcp` needs `Authorization: Bearer <token>`, and requests carrying a non-localhost
  `Origin` header are refused.

  Applications are reached through their inspector endpoints (`GPUI.Inspector.Server`,
  turned on by `GPUI_INSPECT=1`). Applications the server launches get that environment
  automatically; any other application started with `GPUI_INSPECT=1` is discovered too.

  On start the server writes its URL and token to `connection_file/0` with owner-only
  permissions (atomically on Unix). The file is removed when the server shuts down
  normally; Ctrl+C or killing the VM leaves it behind with a token that no longer works,
  and a later start replaces it.

  HTTP is served by [Bandit](https://hex.pm/packages/bandit), an optional dependency of
  `gpui_dev`: add `{:bandit, "~> 1.16", only: :dev}` to your application's deps to run the
  server.
  """

  alias GPUI.DevServer.{Auth, ConnectionFile, Launcher, MCP}

  @default_port 4050
  @http_server GPUI.DevServer.HTTP

  @type info :: %{
          port: :inet.port_number(),
          token: String.t(),
          url: String.t(),
          mcp_url: String.t(),
          file: Path.t() | nil
        }

  @doc "The port `mix gpui.server` listens on unless told otherwise."
  @spec default_port() :: :inet.port_number()
  def default_port, do: @default_port

  @doc """
  Where the running server's connection details are written: `GPUI_DEV_SERVER_FILE`, or
  `server.json` under the user cache directory's `gpui/dev`.
  """
  @spec connection_file() :: Path.t()
  def connection_file do
    case System.get_env("GPUI_DEV_SERVER_FILE") do
      <<_, _::binary>> = path -> path
      _unset -> Path.join([:filename.basedir(:user_cache, "gpui"), "dev", "server.json"])
    end
  end

  @doc """
  Starts the server under a supervisor linked to the caller.

  Options: `:port` (`0` picks a free one; default #{@default_port}), `:token` (default:
  random), `:file` (default `connection_file/0`; `false` writes none).
  """
  @spec start(keyword()) :: {:ok, pid(), info()} | {:error, term()}
  def start(opts \\ []) do
    if Code.ensure_loaded?(Bandit),
      do: serve(opts),
      else: {:error, :bandit_missing}
  end

  defp serve(opts) do
    token =
      case opts[:token] do
        <<_, _::binary>> = given -> given
        _missing -> Auth.generate_token()
      end

    token_fn = fn -> token end
    port = Keyword.get(opts, :port, @default_port)
    {file, default_file?} = resolve_file(opts)

    with {:ok, _started} <- Application.ensure_all_started(:gpui_dev),
         {:ok, _bandit} <- Application.ensure_all_started(:bandit),
         {:ok, sup} <-
           Supervisor.start_link(
             children(port, token_fn, file, default_file?),
             strategy: :rest_for_one,
             name: GPUI.DevServer.Supervisor
           ) do
      {:ok, sup, ConnectionFile.info()}
    end
  end

  @doc "How to connect an agent to the server described by `info`, for printing."
  @spec instructions(info()) :: String.t()
  def instructions(info) do
    config =
      JSON.encode!(%{
        mcpServers: %{
          gpui: %{
            type: "http",
            url: info.mcp_url,
            headers: %{Authorization: "Bearer #{info.token}"}
          }
        }
      })

    """
    GPUI MCP dev server
      MCP: #{info.mcp_url}  (Authorization: Bearer #{info.token})

    Connect Claude Code:
      claude mcp add --transport http gpui #{info.mcp_url} --header "Authorization: Bearer #{info.token}"

    Other MCP clients (Streamable HTTP):
      #{config}
    #{if info.file, do: "\nConnection details: #{info.file}\n", else: ""}\
    """
  end

  defp resolve_file(opts) do
    case Keyword.fetch(opts, :file) do
      {:ok, false} -> {nil, false}
      {:ok, nil} -> {nil, false}
      {:ok, path} -> {path, false}
      :error -> {connection_file(), true}
    end
  end

  defp children(port, token_fn, file, default_file?) do
    [
      Launcher,
      {
        Bandit,
        # MCP is plain HTTP/1.1 requests: the rest is only more to attack.
        http_2_options: [enabled: false],
        websocket_options: [enabled: false],
        plug: {MCP.Plug, token: token_fn},
        scheme: :http,
        ip: {127, 0, 0, 1},
        port: port,
        startup_log: false,
        thousand_island_options: [supervisor_options: [name: @http_server]]
      },
      {ConnectionFile,
       http_server: @http_server, token: token_fn, file: file, default_file?: default_file?}
    ]
  end
end
