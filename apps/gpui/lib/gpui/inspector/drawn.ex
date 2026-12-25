defmodule GPUI.Inspector.Drawn do
  @moduledoc false
  # A window as drawn: the layout of a frame with the very tree that frame drew.
  # `GPUI.Inspector.Model` matches the two up by tree position, so they must be the same
  # tree: a layout matched to a tree the window drew before or after it shifts every
  # position after the change, and laid-out elements take their neighbours' ids and roles.
  #
  # A read waits for the frame that draws the display's latest tree (the runtime
  # synchronizes a tree to the display before it answers anything else, so that is at
  # least the tree the read started from), then reads the layout:
  #
  #   * a display that says which tree a frame drew (`GPUI.Display.Native`: the layout's
  #     `generation` and `tree`) gives the exact pair, whatever the application renders
  #     meanwhile; a frame of a tree it no longer keeps is read again;
  #   * for any other display the window's tree is read before the wait and again after
  #     the layout: unchanged (and the display synchronized), the layout is that tree's;
  #     otherwise it is read again.
  #
  # Until the deadline: then an error says why, never a layout matched to another tree.

  alias GPUI.Runtime

  @layout_attempts 20
  # A window that draws by itself has drawn by then.
  @unasked_frame_ms 100
  @min_reads 3

  @typedoc "A wait: its deadline (monotonic ms) and the timeout to name when it runs out."
  @type budget :: {integer(), non_neg_integer()}

  @typedoc """
  A read: the window's tree, the layout of a frame that drew it (nil when the display has
  no layout to inspect), and what identifies the pair (`{:generation, n}` or
  `{:tree, hash}`; nil without a layout).
  """
  @type t :: %{tree: map(), layout: map() | nil, version: term()}

  @doc "A wait of `timeout` ms from now."
  @spec budget(non_neg_integer()) :: budget()
  def budget(timeout), do: {now() + timeout, timeout}

  @doc "Window `window_id`'s layout and the tree its frame drew, within `budget`."
  @spec read(GenServer.server(), pos_integer(), budget()) :: {:ok, t()} | {:error, String.t()}
  def read(runtime, window_id, budget),
    do: read(runtime, window_id, budget, headless?(runtime))

  @spec read(GenServer.server(), pos_integer(), budget(), boolean()) ::
          {:ok, t()} | {:error, String.t()}
  def read(runtime, window_id, budget, headless?),
    do: read(runtime, window_id, budget, headless?, 1)

  defp read(runtime, window_id, {deadline, timeout} = budget, headless?, reads) do
    with {:ok, tree} <- tree(runtime, window_id),
         {:ok, layout} <- drawn_layout(runtime, window_id, budget, headless?) do
      case pair(runtime, window_id, tree, layout) do
        {:ok, drawn} ->
          {:ok, drawn}

        {:again, _why} when reads < @min_reads ->
          read(runtime, window_id, budget, headless?, reads + 1)

        {:again, why} ->
          if now() < deadline,
            do: read(runtime, window_id, budget, headless?, reads + 1),
            else: {:error, message(why, window_id, timeout)}
      end
    end
  end

  defp pair(_runtime, _window_id, tree, nil), do: {:ok, drawn(tree, nil, nil)}

  # The display named the tree the frame drew.
  defp pair(_runtime, _window_id, _tree, %{tree: drawn, generation: generation} = layout)
       when is_map(drawn),
       do: {:ok, drawn(drawn, Map.delete(layout, :tree), {:generation, generation})}

  # A tree the display no longer keeps; when its synchronization fails, that is why.
  defp pair(runtime, _window_id, _tree, %{tree: nil, generation: generation}) do
    case Runtime.info(runtime) do
      %{synchronized?: false} -> {:again, :unsynchronized}
      _synchronized -> {:again, {:forgotten, generation}}
    end
  end

  # It didn't: the window's tree, unchanged since before the wait, is the one drawn.
  defp pair(runtime, window_id, before, layout) do
    with {:ok, ^before} <- tree(runtime, window_id),
         %{synchronized?: true} <- Runtime.info(runtime) do
      {:ok, drawn(before, layout, {:tree, :erlang.phash2(before)})}
    else
      %{synchronized?: false} -> {:again, :unsynchronized}
      _changed -> {:again, :changed}
    end
  end

  @spec drawn(map(), map() | nil, term()) :: t()
  defp drawn(tree, layout, version), do: %{tree: tree, layout: layout, version: version}

  defp message({:forgotten, generation}, window_id, timeout),
    do:
      "window #{window_id}'s frames drew trees its display no longer keeps (the latest " <>
        "read, generation #{generation}) until the #{timeout}ms timeout ran out: the " <>
        "application changed it faster than it drew, so its layout couldn't be matched " <>
        "to the tree it drew"

  defp message(:unsynchronized, window_id, _timeout),
    do:
      "window #{window_id}'s display hasn't taken the application's latest tree " <>
        "(synchronizing it fails: GPUI.Runtime.info/1 reads synchronized?: false), so its " <>
        "layout can't be matched to the tree"

  defp message(:changed, window_id, timeout),
    do:
      "window #{window_id}'s tree changed while each read of its layout waited for its " <>
        "frame, for #{timeout}ms, so its layout couldn't be matched to the tree it drew " <>
        "(this display doesn't say which tree a frame drew)"

  defp tree(runtime, window_id) do
    case Runtime.snapshot(runtime) do
      {:ok, snapshot} ->
        case Enum.find(snapshot.windows, &(&1.id == window_id)) do
          nil -> {:error, "no window #{window_id}"}
          window -> {:ok, window.root.tree}
        end

      {:error, reason} ->
        {:error, "no snapshot: #{inspect(reason)}"}
    end
  end

  # The layout once the window drew the display's latest tree; nil when the display has
  # no layout.
  defp drawn_layout(runtime, window_id, budget, headless?) do
    with :ok <- await_drawn(runtime, window_id, budget, headless?),
         do: read_layout(runtime, window_id, budget, headless?, @layout_attempts)
  end

  defp read_layout(runtime, window_id, budget, headless?, attempts) do
    case Runtime.inspect_layout(runtime, window_id) do
      {:ok, %{frame: frame, newly_enabled: false} = layout} when frame > 0 ->
        {:ok, layout}

      {:ok, _not_yet} when attempts > 0 ->
        # Recording was just turned on, or no frame has been drawn since: draw one.
        _ = Runtime.request_frame(runtime)

        with :ok <- await_drawn(runtime, window_id, budget, headless?) do
          unless headless?, do: Process.sleep(16)
          read_layout(runtime, window_id, budget, headless?, attempts - 1)
        end

      {:ok, layout} ->
        {:ok, layout}

      {:error, :unsupported} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, "layout unavailable: #{inspect(reason)}"}
    end
  end

  # Waits until the window drew the display's latest tree. A window that still hasn't has
  # the layout of the frame before: an error, rather than that layout as if it were
  # current. A display without frame barriers has only the layout as it stands.
  defp await_drawn(runtime, window_id, {_deadline, timeout} = budget, headless?) do
    case await_frame(runtime, window_id, budget, headless?) do
      :ok ->
        :ok

      {:error, :unsupported} ->
        :ok

      {:error, :timeout} ->
        {:error,
         "window #{window_id} hadn't drawn its latest change when the #{timeout}ms " <>
           "timeout ran out, so its layout is out of date"}

      {:error, reason} ->
        {:error, "layout unavailable: window #{window_id}: #{inspect(reason)}"}
    end
  end

  @doc """
  Waits until window `window_id` drew the display's latest tree, within `budget`.

  The system asks no frames of a headless window, or of one that other windows cover, so
  that window is told to draw. Its tree can change again before the wait for that frame
  starts, so it is told again until a frame has the latest one.
  """
  @spec await_frame(GenServer.server(), pos_integer(), budget(), boolean()) ::
          :ok | {:error, term()}
  def await_frame(runtime, window_id, budget),
    do: await_frame(runtime, window_id, budget, headless?(runtime))

  def await_frame(runtime, window_id, budget, true),
    do: draw_until_latest(runtime, window_id, budget)

  def await_frame(runtime, window_id, budget, false) do
    case Runtime.await_frame(runtime, window_id, @unasked_frame_ms) do
      {:error, :timeout} -> draw_until_latest(runtime, window_id, budget)
      reply -> reply
    end
  end

  defp draw_until_latest(runtime, window_id, {deadline, _timeout} = budget) do
    _ = Runtime.draw_window(runtime, window_id)

    case Runtime.await_frame(runtime, window_id, @unasked_frame_ms) do
      {:error, :timeout} = timeout ->
        if now() < deadline, do: draw_until_latest(runtime, window_id, budget), else: timeout

      reply ->
        reply
    end
  end

  @doc "Whether `runtime`'s display is running headless."
  @spec headless?(GenServer.server()) :: boolean()
  def headless?(runtime), do: Map.get(Runtime.info(runtime), :headless?, false)

  defp now, do: System.monotonic_time(:millisecond)
end
