defmodule GPUI.DevServer.Launcher.App do
  @moduledoc false
  # One launched application process: owns its port, keeps a bounded ring of its stdout
  # and stderr lines, and watches for the inspector endpoint file it was told to write
  # (`GPUI_INSPECT_FILE`).

  use GenServer, restart: :temporary

  import Bitwise, only: [band: 2]

  alias GPUI.DevServer.Launcher.Signal
  alias GPUI.Inspector.Client

  @max_lines 10_000
  @max_line_bytes 16_384
  @poll_ms 200
  @stop_grace_ms 5_000
  @unix_fallback_kill_ms 7_000
  @kill_grace_ms 3_000
  @ansi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc "Maximum number of captured stdout/stderr lines retained per launched app."
  @spec max_lines() :: pos_integer()
  def max_lines, do: @max_lines

  @doc "Maximum byte length of a single captured line before it is split."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @spec info(pid()) :: map()
  def info(pid), do: GenServer.call(pid, :info)

  @doc "Replies once the endpoint answers, the process exits, or `timeout` ms pass."
  @spec await_ready(pid(), timeout()) :: {:ok, map()} | {:error, String.t()}
  def await_ready(pid, timeout), do: GenServer.call(pid, {:await_ready, timeout}, :infinity)

  @spec stop(pid()) :: {:ok, map()}
  def stop(pid), do: GenServer.call(pid, :stop, :infinity)

  @spec start_again(pid()) :: :ok | {:error, String.t()}
  def start_again(pid), do: GenServer.call(pid, :start_again)

  @spec output(pid(), non_neg_integer() | nil, pos_integer()) :: {:ok, map()}
  def output(pid, since, limit), do: GenServer.call(pid, {:output, since, limit})

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    handle = Keyword.fetch!(opts, :handle)

    state = %{
      handle: handle,
      run: Keyword.fetch!(opts, :run),
      launched_at: DateTime.utc_now(),
      started_at: nil,
      port: nil,
      os_pid: nil,
      status: :starting,
      exit_status: nil,
      handoff: nil,
      start_seq: 0,
      endpoint: nil,
      file: endpoint_file(handle),
      lines: :queue.new(),
      count: 0,
      seq: 0,
      partial: "",
      ready_waiters: [],
      stop_waiters: [],
      stopping: false
    }

    case open(state) do
      {:ok, state} -> {:ok, state}
      {:error, message} -> {:stop, message}
    end
  end

  @impl GenServer
  def handle_call(:info, _from, state), do: {:reply, describe(state), state}

  def handle_call({:await_ready, timeout}, from, %{status: :starting} = state),
    do: wait_for_ready(timeout, from, state)

  def handle_call({:await_ready, timeout}, from, %{handoff: :checking} = state),
    do: wait_for_ready(timeout, from, state)

  def handle_call({:await_ready, _timeout}, _from, state), do: {:reply, ready_reply(state), state}

  def handle_call(:stop, from, %{port: port} = state) when is_port(port) do
    state = if state.stopping, do: state, else: begin_stop(state)
    {:noreply, %{state | stop_waiters: [from | state.stop_waiters]}}
  end

  def handle_call(:stop, _from, state), do: {:reply, {:ok, describe(state)}, state}

  def handle_call(:start_again, _from, %{port: nil} = state) do
    state = append(state, "--- restarting #{Enum.join(state.run.argv, " ")} ---")

    case open(%{
           state
           | status: :starting,
             exit_status: nil,
             handoff: nil,
             endpoint: nil,
             stopping: false
         }) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call(:start_again, _from, state),
    do: {:reply, {:error, "#{state.handle} is still running"}, state}

  def handle_call({:output, since, limit}, _from, state) do
    lines = :queue.to_list(state.lines)

    picked =
      if since,
        do: lines |> Enum.drop_while(fn {seq, _} -> seq <= since end) |> Enum.take(limit),
        else: Enum.take(lines, -limit)

    next =
      case List.last(picked) do
        {seq, _text} -> seq
        nil -> since || state.seq
      end

    reply = %{
      lines: Enum.map(picked, &elem(&1, 1)),
      next: next,
      status: state.status,
      exit_status: state.exit_status
    }

    {:reply, {:ok, reply}, state}
  end

  @impl GenServer
  def handle_info({port, {:data, {kind, chunk}}}, %{port: port} = state) do
    {:noreply, ingest_chunk(state, kind, chunk)}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state),
    do: {:noreply, exited(state, code)}

  def handle_info({:handoff, seq, handoff}, %{handoff: :checking, start_seq: seq} = state) do
    state = %{state | handoff: handoff}
    {:noreply, reply_ready(state)}
  end

  def handle_info(:poll, %{status: :starting, port: port} = state) when is_port(port) do
    case Client.endpoint(file: state.file) do
      {:ok, endpoint} ->
        state = %{state | status: :running, endpoint: endpoint}
        {:noreply, reply_ready(state)}

      {:error, _not_yet} ->
        Process.send_after(self(), :poll, @poll_ms)
        {:noreply, state}
    end
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:ready_timeout, from}, state) do
    case List.keytake(state.ready_waiters, from, 0) do
      {{^from, _timer}, rest} ->
        GenServer.reply(from, ready_reply(state))
        {:noreply, %{state | ready_waiters: rest}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:kill, port}, %{port: port} = state) do
    kill(state)
    Process.send_after(self(), {:abandon, port}, @kill_grace_ms)
    {:noreply, state}
  end

  def handle_info({:abandon, port}, %{port: port} = state) do
    Port.close(port)
    {:noreply, exited(state, nil)}
  end

  def handle_info(_stale, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{port: port} = state) when is_port(port) do
    if match?({:win32, _}, :os.type()) do
      kill(state)
    else
      # Signal the wrapper and keep stdout open briefly so a clean SIGTERM handler isn't
      # blocked on EPIPE; if the app doesn't exit in time, closing the port leaves the
      # wrapper's 5 s SIGKILL escalation to finish it.
      Signal.terminate([state.os_pid])
      await_port_exit(port, 2_000)
    end

    File.rm(state.file)
  end

  def terminate(_reason, state), do: File.rm(state.file)

  defp await_port_exit(port, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_port_exit(port, deadline)
  end

  defp do_await_port_exit(port, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:exit_status, _code}} -> :ok
      {^port, {:data, _data}} -> do_await_port_exit(port, deadline)
    after
      remaining ->
        Port.close(port)
        :ok
    end
  end

  defp open(state) do
    %{executable: executable, args: args, cwd: cwd, env: env} = state.run
    File.mkdir_p!(Path.dirname(state.file))
    File.rm(state.file)

    env =
      %{"GPUI_DEV_TOKEN" => nil, "GPUI_DEV_SERVER_FILE" => nil}
      |> Map.merge(env)
      |> Map.merge(%{"GPUI_INSPECT" => "1", "GPUI_INSPECT_FILE" => state.file})
      |> Enum.map(fn {k, v} -> {String.to_charlist(k), v && String.to_charlist(v)} end)
      |> Enum.map(fn
        {k, nil} -> {k, false}
        pair -> pair
      end)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        {:line, @max_line_bytes},
        args: args,
        cd: cwd,
        env: env
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    send(self(), :poll)

    state = %{
      state
      | port: port,
        os_pid: os_pid,
        started_at: DateTime.utc_now(),
        start_seq: state.seq
    }

    {:ok, state}
  rescue
    error in ErlangError ->
      {:error, "can't start #{state.run.executable}: #{inspect(error.original)}"}
  end

  defp begin_stop(state) do
    if match?({:win32, _}, :os.type()) do
      begin_stop_windows(state)
    else
      # On Unix the wrapper handles TERM -> 5 s -> KILL directly on the app (including
      # before it opens an endpoint); schedule a slightly later fallback kill here in case
      # the wrapper itself stalls.
      Signal.terminate([state.os_pid])
      Process.send_after(self(), {:kill, state.port}, @unix_fallback_kill_ms)
    end

    %{state | stopping: true}
  end

  defp begin_stop_windows(state) do
    case Client.endpoint(file: state.file) do
      {:ok, endpoint} ->
        pids = Enum.uniq(Enum.reject([state.os_pid, endpoint["os_pid"]], &is_nil/1))

        case Signal.terminate(pids) do
          :ok -> Process.send_after(self(), {:kill, state.port}, @stop_grace_ms)
          :error -> send(self(), {:kill, state.port})
        end

      {:error, _not_running_yet} ->
        send(self(), {:kill, state.port})
    end
  end

  defp exited(state, code) do
    state = if state.partial == "", do: state, else: append(%{state | partial: ""}, state.partial)
    status = if state.stopping, do: :stopped, else: :exited
    state = %{state | port: nil, status: status, exit_status: code}
    state = append(state, "--- #{status}#{if code, do: " with status #{code}"} ---")
    File.rm(state.file)
    Enum.each(state.stop_waiters, &GenServer.reply(&1, {:ok, describe(state)}))
    state = %{state | stop_waiters: []}

    if handed_off?(state, code) do
      check_handoff(state)
    else
      reply_ready(state)
    end
  end

  # An application that allows one instance hands off to its running copy and exits
  # cleanly before it opens an endpoint; driving "the app" would then drive that copy. A
  # crash or a failed start is reported as such.
  defp handed_off?(state, code), do: state.status == :exited and code == 0 and !state.endpoint

  # Looks for the running copy off this process (probing endpoints can take seconds),
  # replying to those waiting for the launch once it is known.
  defp check_handoff(state) do
    owner = self()
    seq = state.start_seq
    Task.start(fn -> send(owner, {:handoff, seq, handoff(state)}) end)
    %{state | handoff: :checking}
  end

  # A running copy of the application started in the same directory.
  defp handoff(state) do
    own = state |> app_pids() |> Enum.map(&to_string/1)

    other =
      Client.endpoints()
      |> Enum.reject(&(to_string(&1["os_pid"]) in own))
      |> Enum.filter(&same_dir?(&1["cwd"], state.run.cwd))
      |> Enum.max_by(& &1["started_at"], fn -> nil end)

    if other do
      %{
        os_pid: other["os_pid"],
        app: other["app"],
        endpoint_file: other["file"],
        message:
          "the launched process #{state.os_pid} exited; endpoint #{other["file"]} belongs to " <>
            "pid #{other["os_pid"]} (#{other["app"]}), which is still running: an app that " <>
            "allows one instance hands off to its running copy and exits. Drive that copy, " <>
            "or stop it and launch again"
      }
    end
  end

  defp same_dir?(nil, _cwd), do: false
  defp same_dir?(dir, cwd), do: comparable_path(dir) == comparable_path(cwd)

  # Windows paths differ in case (`c:/` and `C:/`) and separators.
  defp comparable_path(path) do
    path = Path.expand(path)
    if match?({:win32, _}, :os.type()), do: String.downcase(path), else: path
  end

  defp app_pids(state),
    do:
      Enum.uniq(
        Enum.reject([state.os_pid, state.endpoint && state.endpoint["os_pid"]], &is_nil/1)
      )

  defp wait_for_ready(timeout, from, state) do
    timer = Process.send_after(self(), {:ready_timeout, from}, timeout)
    {:noreply, %{state | ready_waiters: [{from, timer} | state.ready_waiters]}}
  end

  defp reply_ready(state) do
    for {from, timer} <- state.ready_waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, ready_reply(state))
    end

    %{state | ready_waiters: []}
  end

  defp ready_reply(%{status: status} = state) when status in [:running, :starting],
    do: {:ok, describe(state)}

  defp ready_reply(state) do
    tail = state.lines |> :queue.to_list() |> Enum.take(-30) |> Enum.map_join("\n", &elem(&1, 1))
    handoff = if is_map(state.handoff), do: "#{state.handoff.message}.\n", else: ""

    {:error,
     "#{handoff}#{state.handle} #{state.status} with status #{state.exit_status}:\n#{tail}"}
  end

  # Kills what the port started and the application process its endpoint names (they
  # differ when a wrapper script didn't exec), each by its pid
  # (`GPUI.DevServer.Launcher.Signal`).
  defp kill(state), do: Signal.kill(app_pids(state))

  defp ingest_chunk(state, :eol, chunk) do
    text = state.partial <> chunk

    case flush_long_lines(state, text) do
      {flushed, ""} when text != "" -> %{flushed | partial: ""}
      {flushed, rest} -> append(%{flushed | partial: ""}, rest)
    end
  end

  defp ingest_chunk(state, :noeol, chunk) do
    {state, rest} = flush_long_lines(state, state.partial <> chunk)
    %{state | partial: rest}
  end

  defp flush_long_lines(state, text) when byte_size(text) < @max_line_bytes, do: {state, text}

  defp flush_long_lines(state, text) do
    prefix = binary_part(text, 0, @max_line_bytes)
    carry = trailing_incomplete_utf8(prefix)
    cut = @max_line_bytes - carry
    line = binary_part(text, 0, cut)
    rest = binary_part(text, cut, byte_size(text) - cut)
    flush_long_lines(append(state, line), rest)
  end

  # Number of trailing bytes (0..3) at the end of `bin` that form the incomplete start of
  # a valid multi-byte UTF-8 sequence, so line splits never cut a UTF-8 character in two.
  defp trailing_incomplete_utf8(bin) do
    len = byte_size(bin)
    cont = count_trailing_continuations(bin, len - 1, 0)
    lead_idx = len - 1 - cont

    if lead_idx >= 0 do
      lead = :binary.at(bin, lead_idx)
      incomplete_utf8_len(lead, cont)
    else
      0
    end
  end

  defp count_trailing_continuations(_bin, _idx, 3), do: 3
  defp count_trailing_continuations(_bin, idx, cont) when idx < 0, do: cont

  defp count_trailing_continuations(bin, idx, cont) do
    if band(:binary.at(bin, idx), 0xC0) == 0x80,
      do: count_trailing_continuations(bin, idx - 1, cont + 1),
      else: cont
  end

  defp incomplete_utf8_len(lead, 0) when lead in 0xC2..0xDF, do: 1
  defp incomplete_utf8_len(lead, cont) when lead in 0xE0..0xEF and cont < 2, do: cont + 1
  defp incomplete_utf8_len(lead, cont) when lead in 0xF0..0xF4 and cont < 3, do: cont + 1
  defp incomplete_utf8_len(_lead, _cont), do: 0

  # Replaces invalid UTF-8 bytes with U+FFFD so `JSON.encode!/1` never fails on raw output.
  defp sanitize_utf8(bin), do: bin |> sanitize_utf8_iodata([]) |> IO.iodata_to_binary()

  defp sanitize_utf8_iodata(bin, acc) do
    case :unicode.characters_to_binary(bin) do
      valid when is_binary(valid) ->
        Enum.reverse([valid | acc])

      {:incomplete, valid, _tail} ->
        Enum.reverse(["\uFFFD", valid | acc])

      {:error, valid, <<_bad, rest::binary>>} ->
        sanitize_utf8_iodata(rest, ["\uFFFD", valid | acc])
    end
  end

  defp append(state, text) do
    seq = state.seq + 1
    clean = text |> sanitize_utf8() |> String.replace(@ansi, "")
    lines = :queue.in({seq, clean}, state.lines)

    if state.count >= @max_lines,
      do: %{state | lines: :queue.drop(lines), seq: seq},
      else: %{state | lines: lines, seq: seq, count: state.count + 1}
  end

  defp describe(state) do
    endpoint = state.endpoint || %{}

    %{
      handle: state.handle,
      status: state.status,
      command: Enum.join(state.run.argv, " "),
      cwd: state.run.cwd,
      os_pid: endpoint["os_pid"] || state.os_pid,
      app: endpoint["app"],
      endpoint_file: state.file,
      launched_at: state.launched_at,
      started_at: state.started_at,
      exit_status: state.exit_status,
      handoff: if(is_map(state.handoff), do: state.handoff),
      output_mark: state.seq
    }
  end

  defp endpoint_file(handle) do
    name =
      "dev-#{String.replace(handle, ~r/[^\w.-]/, "_")}-#{System.unique_integer([:positive])}.json"

    Path.join(GPUI.Inspector.Server.directory(), name)
  end
end
