defmodule GPUI.Inspector.Client do
  @moduledoc """
  The client side of `GPUI.Inspector.Server`: discovers running inspectable applications
  from their endpoint files and sends them commands over loopback TCP.

      {:ok, endpoint} = GPUI.Inspector.Client.endpoint(app: "MyApp")
      {:ok, found} = GPUI.Inspector.Client.request(endpoint, "find", %{"query" => "Save"})

  An endpoint is the decoded discovery file (string keys `port`, `token`, `app`, `os_pid`,
  `cwd`, `started_at`) plus the `file` it was read from.
  """

  alias GPUI.Inspector.Server

  @default_timeout 120_000
  @default_step_timeout 60_000
  @step_margin_ms 5_000
  @timeout_headroom 15_000

  @type endpoint :: %{optional(String.t()) => term()}

  @doc """
  Endpoints of running applications that still answer, from `GPUI.Inspector.Server.directory/0`
  and `GPUI_INSPECT_FILE` when set. Stale discovery files left in `Server.directory/0` by
  exited applications are removed.
  """
  @spec endpoints() :: [endpoint()]
  def endpoints do
    dir = Path.expand(Server.directory())

    listed =
      case File.ls(dir) do
        {:ok, names} ->
          for name <- names, String.ends_with?(name, ".json"), do: Path.join(dir, name)

        {:error, _} ->
          []
      end

    env_path =
      case System.get_env("GPUI_INSPECT_FILE") do
        <<_, _::binary>> = path -> Path.expand(path)
        _ -> nil
      end

    paths =
      listed
      |> then(&if(env_path, do: [env_path | &1], else: &1))
      |> Enum.uniq()

    paths
    |> Task.async_stream(
      fn path ->
        with {:ok, endpoint} <- read(path) do
          case status(endpoint) do
            :running ->
              {:running, endpoint}

            :exited ->
              maybe_forget(endpoint, path, dir, env_path)
              :exited

            :unknown ->
              :unknown
          end
        end
      end,
      max_concurrency: max(length(paths), 1),
      timeout: :infinity
    )
    |> Enum.flat_map(fn
      {:ok, {:running, %{} = endpoint}} -> [endpoint]
      _other -> []
    end)
  end

  defp status(endpoint) do
    case listening(endpoint) do
      :yes -> :running
      :refused -> :exited
      :unknown -> if os_process_alive?(endpoint["os_pid"]), do: :unknown, else: :exited
    end
  end

  # Only remove a file inside the default directory (never `GPUI_INSPECT_FILE`) that looks
  # like an inspector discovery file (`token` present) and whose OS process is gone.
  defp maybe_forget(endpoint, path, default_dir, env_path) do
    expanded = Path.expand(path)

    if expanded != env_path and
         Path.dirname(expanded) == default_dir and
         is_binary(endpoint["token"]) and endpoint["token"] != "" and
         not os_process_alive?(endpoint["os_pid"]) do
      forget(endpoint, expanded)
    end
  end

  # Guard against removing a file that another app replaced since it was read.
  defp forget(endpoint, path) do
    case read(path) do
      {:ok, current} ->
        if Map.take(current, ["port", "token"]) == Map.take(endpoint, ["port", "token"]),
          do: File.rm(path)

      {:error, _gone} ->
        :ok
    end
  end

  @doc """
  Selects a running endpoint. Options: `:file` (explicit discovery file), `:app`
  (substring of the application module name), `:pid` (its OS pid). The most recently
  started match wins.
  """
  @spec endpoint(keyword()) :: {:ok, endpoint()} | {:error, String.t()}
  def endpoint(opts \\ []) do
    if file = opts[:file] do
      from_file(file)
    else
      select(endpoints(), opts[:app], opts[:pid] && to_string(opts[:pid]))
    end
  end

  defp from_file(file) do
    case read(file) do
      {:ok, endpoint} ->
        if status(endpoint) == :exited,
          do: {:error, "the app that wrote #{file} (pid #{endpoint["os_pid"]}) has exited"},
          else: {:ok, endpoint}

      {:error, reason} ->
        {:error, "can't read endpoint file #{file}: #{reason}"}
    end
  end

  defp select(live, app, pid) do
    case Enum.filter(live, &matches?(&1, app, pid)) do
      [] ->
        {:error,
         "no running GPUI app to inspect#{filter_note(app, pid)}: start it with GPUI_INSPECT=1"}

      found ->
        {:ok, Enum.max_by(found, & &1["started_at"])}
    end
  end

  defp matches?(endpoint, app, pid) do
    (is_nil(app) or String.contains?(endpoint["app"] || "", app)) and
      (is_nil(pid) or to_string(endpoint["os_pid"]) == pid)
  end

  defp filter_note(nil, nil), do: ""

  defp filter_note(app, pid),
    do: " matching #{Enum.reject([app, pid], &is_nil/1) |> Enum.join(", ")}"

  defp os_process_alive?(nil), do: false

  defp os_process_alive?(os_pid) do
    os_pid = to_string(os_pid)

    case :os.type() do
      {:win32, _} ->
        {out, _status} =
          System.cmd("tasklist", ["/FI", "PID eq #{os_pid}", "/NH", "/FO", "CSV"],
            stderr_to_stdout: true
          )

        String.contains?(out, ~s("#{os_pid}"))

      _unix ->
        {_out, status} = System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)
        status == 0
    end
  end

  @doc """
  Computes a reply wait (in ms) that exceeds both the default client timeout and the
  time `cmd` with `args` may legitimately take (including `run_flow` across all steps
  and any command with its own `"timeout"`).
  """
  @spec reply_timeout(String.t(), map()) :: pos_integer()
  def reply_timeout("run_flow", %{"steps" => steps} = args) when is_list(steps) do
    base =
      case args["step_timeout"] do
        ms when is_integer(ms) and ms > 0 -> ms
        _default -> @default_step_timeout
      end

    total =
      Enum.reduce(steps, 0, fn step, acc ->
        own = if is_map(step) and is_map(step["args"]), do: step["args"]["timeout"]
        step_ms = if is_integer(own) and own > 0, do: max(base, own + @step_margin_ms), else: base
        acc + step_ms
      end)

    max(@default_timeout, total + @timeout_headroom)
  end

  def reply_timeout(_cmd, %{"timeout" => timeout}) when is_integer(timeout) and timeout > 0,
    do: max(@default_timeout, timeout + @timeout_headroom)

  def reply_timeout(_cmd, _args), do: @default_timeout

  @doc """
  Sends `cmd` with `args` (a map; `nil` values are dropped) and returns the decoded result
  or the endpoint's error string. `timeout` bounds the whole reply in ms (defaulting to
  `reply_timeout/2`).
  """
  @spec request(endpoint(), String.t(), map(), timeout()) ::
          {:ok, term()} | {:error, String.t()}
  def request(endpoint, cmd, args \\ %{}, timeout \\ nil) do
    timeout = timeout || reply_timeout(cmd, args)
    args = Map.reject(args, fn {_key, value} -> is_nil(value) end)
    line = JSON.encode!(%{token: endpoint["token"], cmd: cmd, args: args})

    case :gen_tcp.connect(
           ~c"127.0.0.1",
           endpoint["port"],
           [:binary, packet: :line, active: false],
           5_000
         ) do
      {:ok, socket} ->
        try do
          with :ok <- :gen_tcp.send(socket, [line, "\n"]),
               {:ok, body} <- recv_line(socket, [], deadline(timeout)) do
            case JSON.decode(body) do
              {:ok, %{"ok" => true, "result" => result}} -> {:ok, result}
              {:ok, %{"error" => error}} -> {:error, error}
              _ -> {:error, "unreadable answer from the app"}
            end
          else
            {:error, reason} -> {:error, "no answer from the app: #{inspect(reason)}"}
          end
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, "can't reach the app on port #{endpoint["port"]}: #{inspect(reason)}"}
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Long replies (such as inline screenshots) arrive in several line-mode chunks.
  defp recv_line(socket, acc, deadline) do
    case :gen_tcp.recv(socket, 0, remaining(deadline)) do
      {:ok, data} ->
        if String.ends_with?(data, "\n"),
          do: {:ok, IO.iodata_to_binary([acc, data])},
          else: recv_line(socket, [acc, data], deadline)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"port" => port} = endpoint} when is_integer(port) <- JSON.decode(body) do
      {:ok, Map.put(endpoint, "file", path)}
    else
      {:error, reason} -> {:error, inspect(reason)}
      {:ok, _other} -> {:error, "not an endpoint file"}
    end
  end

  defp listening(%{"port" => port}) when is_integer(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary], 5_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :yes

      {:error, :econnrefused} ->
        :refused

      {:error, _other} ->
        :unknown
    end
  end

  defp listening(_endpoint), do: :refused
end
