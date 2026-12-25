defmodule Mix.Tasks.Gpui.Server do
  @shortdoc "Starts the GPUI MCP dev server on 127.0.0.1:4050"
  @moduledoc """
  Starts `GPUI.DevServer`: the local MCP server an agent connects to in order to launch,
  stop, restart, read the output of, inspect and drive GPUI applications.

      mix gpui.server
      mix gpui.server --port 4050        # default; --port 0 picks a free port
      mix gpui.server --file PATH        # or GPUI_DEV_SERVER_FILE
      GPUI_DEV_TOKEN=SECRET mix gpui.server

  It prints how to connect, for example:

      claude mcp add --transport http gpui http://127.0.0.1:4050/mcp --header "Authorization: Bearer TOKEN"

  and writes the URL and token to `GPUI.DevServer.connection_file/0` with owner-only
  permissions. Every request to `/mcp` needs `Authorization: Bearer TOKEN`. Set
  `GPUI_DEV_TOKEN` in the environment to keep a fixed token across restarts; otherwise a
  random token is generated per run.

  The connection file is removed when the server shuts down normally. Stopping with Ctrl+C
  leaves the file behind with a token that no longer works; a later start replaces it.

  The server runs until you press Ctrl+C. For an interactive shell alongside it:

      iex -S mix gpui.server
  """

  use Mix.Task

  @switches [port: :integer, file: :string]

  @impl Mix.Task
  def run(args) do
    opts = parse_args!(args)

    token =
      case System.get_env("GPUI_DEV_TOKEN") do
        <<_, _::binary>> = value -> value
        _unset -> nil
      end

    server_opts =
      [port: opts[:port] || GPUI.DevServer.default_port(), token: token]
      |> Keyword.merge(if opts[:file], do: [file: Path.expand(opts[:file])], else: [])

    case GPUI.DevServer.start(server_opts) do
      {:ok, sup, info} ->
        Mix.shell().info(GPUI.DevServer.instructions(info))
        keep_running(sup)

      {:error, reason} ->
        Mix.raise(failure(reason))
    end
  end

  @doc false
  @spec parse_args!([String.t()]) :: keyword()
  def parse_args!(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        opts

      {_opts, _rest, [{flag, value} | _]} ->
        if flag in ~w(--port --file),
          do: Mix.raise("invalid value #{inspect(value)} for #{flag} in mix gpui.server"),
          else: Mix.raise("unknown option #{flag} for mix gpui.server")

      {_opts, [arg | _], []} ->
        Mix.raise("unexpected argument #{inspect(arg)} for mix gpui.server")
    end
  end

  defp failure(:bandit_missing) do
    """
    mix gpui.server needs Bandit, its HTTP server, which gpui_dev leaves optional.
    Add it to your mix.exs deps and run mix deps.get:

        {:bandit, "~> 1.16", only: :dev}
    """
  end

  defp failure(reason), do: "GPUI dev server didn't start: #{inspect(reason)}"

  defp keep_running(sup) do
    if IEx.started?() do
      # Survive this task process returning to the shell.
      Process.unlink(sup)
    else
      Mix.shell().info("Press Ctrl+C to stop.")
      Process.sleep(:infinity)
    end
  end
end
