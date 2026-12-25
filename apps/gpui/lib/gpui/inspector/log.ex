defmodule GPUI.Inspector.Log do
  @moduledoc """
  Bounded buffer of recent `Logger` messages for `GPUI.Inspector.Server`.

  Nothing is started and no `:logger` handler is installed until an inspector endpoint
  attaches (`attach/1`). When the last attached endpoint stops, the `:logger` handler
  is removed and the buffer is dropped.

  Each entry has a rising `seq`, `time`, `level`, `message`, and, when known, `module`,
  `function`, and `line`. The buffer keeps the last 1,000 entries and truncates long
  messages to ~4,000 bytes on a UTF-8 boundary with a trailing `"…"`.
  """

  use GenServer

  @table __MODULE__
  @handler :gpui_inspector_log
  @limit 1_000
  @max_message_bytes 4_000
  @ellipsis "…"

  @doc false
  @spec attach(pid()) :: :ok
  def attach(owner) when is_pid(owner) do
    pid = ensure_started()
    GenServer.call(pid, {:attach, owner})
  catch
    # Owner process exited while the last server was stopping; retry once.
    :exit, {:noproc, _} -> attach(owner)
    :exit, {:normal, _} -> attach(owner)
  end

  @doc "Current log sequence number (0 when the buffer is not started)."
  @spec mark() :: non_neg_integer()
  def mark do
    case :ets.whereis(@table) do
      :undefined -> 0
      _table -> :ets.lookup_element(@table, :seq, 2)
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Entries after `since` (a `seq`), at or above `level` (`:debug` by default), oldest first."
  @spec since(non_neg_integer(), Logger.level()) :: [map()]
  def since(since \\ 0, level \\ :debug) do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _table ->
        :ets.select(@table, [{{{:entry, :"$1"}, :"$2"}, [{:>, :"$1", since}], [:"$2"]}])
        |> Enum.filter(&(Logger.compare_levels(&1.level, level) != :lt))
    end
  rescue
    ArgumentError -> []
  end

  @doc false
  # `:logger` handler callback.
  def log(%{level: level, msg: msg, meta: meta}, _config) do
    if :ets.whereis(@table) != :undefined do
      seq = :ets.update_counter(@table, :seq, 1)
      {module, function, line} = location(meta)

      :ets.insert(
        @table,
        {{:entry, seq},
         %{
           seq: seq,
           time: meta |> Map.get(:time, :os.system_time(:microsecond)) |> format_time(),
           level: level,
           message: msg |> message() |> truncate(@max_message_bytes),
           module: module,
           function: function,
           line: line
         }}
      )

      if seq > @limit, do: :ets.delete(@table, {:entry, seq - @limit})
    end

    :ok
  rescue
    # A handler that raises is removed by :logger; losing one entry is better. The table
    # can go between the check and the insert, and a message can be malformed chardata.
    _error in [ArgumentError, Protocol.UndefinedError] -> :ok
  end

  @impl GenServer
  def init([]) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:ordered_set, :public, :named_table])
      :ets.insert(@table, {:seq, 0})
    end

    case :logger.add_handler(@handler, __MODULE__, %{level: :all}) do
      :ok -> :ok
      {:error, {:already_exist, @handler}} -> :ok
    end

    {:ok, %{monitors: MapSet.new()}}
  end

  @impl GenServer
  def handle_call({:attach, owner}, _from, state) do
    ref = Process.monitor(owner)
    {:reply, :ok, %{state | monitors: MapSet.put(state.monitors, ref)}}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    monitors = MapSet.delete(state.monitors, ref)

    if MapSet.size(monitors) == 0 do
      {:stop, :normal, %{state | monitors: monitors}}
    else
      {:noreply, %{state | monitors: monitors}}
    end
  end

  @impl GenServer
  def terminate(_reason, _state) do
    _ = :logger.remove_handler(@handler)
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    :ok
  end

  defp ensure_started do
    case GenServer.start(__MODULE__, [], name: __MODULE__) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp location(%{mfa: {module, function, arity}} = meta),
    do: {inspect(module), "#{function}/#{arity}", meta[:line]}

  defp location(meta), do: {nil, nil, meta[:line]}

  defp message({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp message({:report, report}), do: inspect(report, limit: 50)

  defp message({format, args}) when is_list(args),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  defp message(other), do: inspect(other)

  # Truncate on a UTF-8 codepoint boundary so stored entries are bounded in memory and
  # never hit `Server.jsonable/1`'s binary-elision limit.
  defp truncate(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate(text, max_bytes) do
    cut = utf8_boundary(text, max_bytes - byte_size(@ellipsis))
    binary_part(text, 0, cut) <> @ellipsis
  end

  defp utf8_boundary(_text, pos) when pos <= 0, do: 0

  defp utf8_boundary(text, pos) do
    case :binary.at(text, pos) do
      byte when byte >= 0x80 and byte < 0xC0 -> utf8_boundary(text, pos - 1)
      _codepoint_start -> pos
    end
  end

  defp format_time(microseconds) do
    microseconds
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  end
end
