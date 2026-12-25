defmodule GPUI.Display.Native do
  @moduledoc """
  Local display backed by the native Rust GPUI runtime.

  A display owns one native runtime namespace while sharing the process-global
  GPUI application loop with other native displays.
  """

  use GenServer

  @behaviour GPUI.Display

  # Trees kept per window for layouts to name the one their frame drew, once something
  # reads layouts (before, only the latest): every tree since the one the window's last
  # layout read drew (a later layout draws one of those), up to this many.
  @kept_trees 64

  @impl GPUI.Display
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @impl GPUI.Display
  def sync(display, snapshot), do: GenServer.call(display, {:sync, snapshot})

  @impl GPUI.Display
  def drain_events(display), do: GenServer.call(display, :drain_events)

  @impl GPUI.Display
  def inject_event(display, event), do: GenServer.call(display, {:inject_event, event})

  @impl GPUI.Display
  def presentation_capabilities(_display) do
    supports = [
      {:edge_fade, [:linear_gradient, :theme_background]},
      {:frost, [:solid_fallback, :translucent_fallback, :reduced_transparency]},
      {:paint, [:rect, :line]}
    ]

    {:ok,
     Enum.map(supports, fn {id, capabilities} ->
       contract = GPUI.Schema.extension(id)
       {:ok, support} = GPUI.Schema.Extension.Support.new(id, contract.version, capabilities)
       support
     end)}
  end

  @doc "Waits until a complete native frame has followed the current window state."
  @spec await_frame(GenServer.server(), pos_integer(), pos_integer()) ::
          :ok | {:error, term()}
  @impl GPUI.Display
  def await_frame(display, window_id, timeout \\ 5_000)
      when is_integer(window_id) and window_id > 0 and is_integer(timeout) and timeout > 0 do
    GenServer.call(display, {:await_frame, window_id, timeout}, timeout + 1_000)
  end

  @doc "Returns the latest completed native frame generation for a window."
  @spec frame_token(GenServer.server(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  @impl GPUI.Display
  def frame_token(display, window_id) when is_integer(window_id) and window_id > 0 do
    GenServer.call(display, {:frame_token, window_id})
  end

  @doc "Waits for a native frame completed after the supplied generation."
  @spec await_frame_after(GenServer.server(), pos_integer(), non_neg_integer(), pos_integer()) ::
          :ok | {:error, term()}
  @impl GPUI.Display
  def await_frame_after(display, window_id, generation, timeout \\ 5_000)
      when is_integer(window_id) and window_id > 0 and is_integer(generation) and generation >= 0 and
             is_integer(timeout) and timeout > 0 do
    GenServer.call(
      display,
      {:await_frame_after, window_id, generation, timeout},
      timeout + 1_000
    )
  end

  @doc "Changes the process-global native component theme and refreshes every window."
  @spec set_theme(GenServer.server(), :light | :dark) :: :ok | {:error, term()}
  def set_theme(display, mode) when mode in [:light, :dark],
    do: GenServer.call(display, {:set_theme, mode})

  @doc """
  A window's laid-out elements in its last complete frame (`c:GPUI.Display.inspect_layout/2`,
  with the `:tree` that frame drew for its `:generation`, or `nil` when that tree is no
  longer kept).
  """
  @impl GPUI.Display
  def inspect_layout(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:inspect_layout, window_id})

  @doc "Draws a window now, whether or not the system asks it for a frame."
  @impl GPUI.Display
  def draw_window(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:draw_window, window_id})

  @doc "Dispatches an injected mouse, keyboard, focus, blur, or reveal input into a native window."
  @impl GPUI.Display
  def inject_input(display, window_id, input)
      when is_integer(window_id) and window_id > 0 and is_map(input),
      do: GenServer.call(display, {:inject_input, window_id, input})

  @doc """
  A window's pixels as PNG, rendered offscreen by GPUI from the window's last frame
  (`c:GPUI.Display.capture_window/3`). `rect: {x, y, width, height}` (window points) crops
  the capture.
  """
  @impl GPUI.Display
  def capture_window(display, window_id, opts \\ [])
      when is_integer(window_id) and window_id > 0 and is_list(opts) do
    rect =
      case Keyword.get(opts, :rect) do
        nil -> []
        {x, y, w, h} -> Enum.map([x, y, w, h], &(&1 / 1))
      end

    GenServer.call(display, {:capture_window, window_id, rect}, 30_000)
  end

  @impl GenServer
  def init(opts) do
    identity = Keyword.get(opts, :application_identity)
    headless? = Keyword.get_lazy(opts, :headless, &GPUI.Runtime.headless?/0) === true

    with :ok <- native_compiled(),
         {:ok, runtime} <- start_native_runtime(headless?, identity),
         :ok <- initialize_theme_or_stop(runtime, Keyword.get(opts, :theme)) do
      {:ok,
       %{
         runtime: runtime,
         headless?: headless?,
         windows: %{},
         # Each window's latest trees, newest first, by the generation the native window
         # gave them: a layout names the one its frame drew. More than the latest only
         # once a layout has been read (`inspected`).
         trees: %{},
         inspected: false,
         resources: %{}
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    GPUI.Native.Backend.stop_runtime(state.runtime)
    :ok
  catch
    :error, _reason -> :ok
    :exit, _reason -> :ok
  end

  @impl GenServer
  def handle_call({:sync, snapshot}, _from, state) do
    case sync_snapshot(state, snapshot) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:drain_events, _from, state) do
    case GPUI.Native.Backend.drain_events(state.runtime) do
      {:ok, events} -> {:reply, {:ok, events}, forget_closed_windows(state, events)}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:inject_event, event}, _from, state) do
    {:reply, GPUI.Native.Backend.inject_event(state.runtime, event), state}
  end

  def handle_call({:await_frame, window_id, timeout}, from, state) do
    async_frame_reply(from, fn ->
      GPUI.Native.Backend.await_frame(state.runtime, window_id, timeout)
    end)

    {:noreply, state}
  end

  def handle_call({:frame_token, window_id}, _from, state) do
    reply =
      case GPUI.Native.Backend.frame_token(state.runtime, window_id) do
        {:ok, generation} -> {:ok, generation}
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, "gpui_command_timeout"} -> {:error, :timeout}
        {:error, "gpui_runtime_stopped"} -> {:error, :runtime_stopped}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:await_frame_after, window_id, generation, timeout}, from, state) do
    async_frame_reply(from, fn ->
      GPUI.Native.Backend.await_frame_after(state.runtime, window_id, generation, timeout)
    end)

    {:noreply, state}
  end

  def handle_call({:set_theme, mode}, _from, state) do
    reply =
      case GPUI.Native.Backend.set_theme(state.runtime, mode) do
        {:ok, ^mode} -> :ok
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  # The layout of the window's last frame with the tree that frame drew (`:tree`, nil when
  # no longer kept), for `GPUI.Inspector` to pair the two exactly. Trees older than that
  # one are no frame's any more: they go.
  def handle_call({:inspect_layout, window_id}, _from, state) do
    case GPUI.Native.Backend.inspect_layout(state.runtime, window_id) do
      {:ok, %{generation: generation} = layout} when generation > 0 ->
        layout = Map.put(layout, :tree, drawn_tree(state, window_id, generation))
        state = forget_trees_before(%{state | inspected: true}, window_id, generation)
        {:reply, {:ok, layout}, state}

      other ->
        {:reply, other, state}
    end
  end

  def handle_call({:draw_window, window_id}, _from, state) do
    reply = GPUI.Native.Backend.draw_window(state.runtime, window_id)
    {:reply, normalize_frame_reply(reply), state}
  end

  def handle_call({:inject_input, window_id, input}, _from, state) do
    names = [
      Map.fetch!(input, :kind),
      Map.get(input, :button) || "",
      Map.get(input, :key) || ""
    ]

    numbers = Enum.map([:x, :y, :delta_x, :delta_y, :clicks], &((Map.get(input, &1) || 0) / 1))

    reply =
      case GPUI.Native.Backend.inject_input(
             state.runtime,
             window_id,
             names,
             numbers,
             Map.get(input, :modifiers) || []
           ) do
        {:ok, _result} -> :ok
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:capture_window, window_id, rect}, _from, state) do
    reply =
      case GPUI.Native.Backend.capture_window(state.runtime, window_id, rect) do
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, "capture_unsupported" <> _} -> {:error, :capture_not_built}
        {:error, "capture_unavailable: " <> reason} -> {:error, {:capture_unavailable, reason}}
        other -> other
      end

    {:reply, reply, state}
  end

  defp async_frame_reply(from, call),
    do: GPUI.Display.Support.async_reply(from, call, &normalize_frame_reply/1)

  defp normalize_frame_reply({:ok, _window_id}), do: :ok
  defp normalize_frame_reply({:error, "unknown_window"}), do: {:error, :window_not_found}
  defp normalize_frame_reply({:error, "window_closed"}), do: {:error, :window_closed}
  defp normalize_frame_reply({:error, "gpui_command_timeout"}), do: {:error, :timeout}
  defp normalize_frame_reply({:error, "gpui_runtime_stopped"}), do: {:error, :runtime_stopped}
  defp normalize_frame_reply({:error, reason}), do: {:error, reason}

  defp native_compiled do
    if GPUI.Native.available?() do
      :ok
    else
      {:error,
       {:native_not_compiled,
        "set `config :gpui_native, build_native: true` outside renderer-independent test environments"}}
    end
  end

  defp start_native_runtime(true, identity) do
    # Start the headless host before `set_app_identity`, which initializes the
    # process-global GPUI host if it isn't running yet.
    with {:ok, runtime} <- GPUI.Native.Backend.start_headless_runtime(),
         :ok <- initialize_identity_or_stop(runtime, identity) do
      {:ok, runtime}
    end
  end

  defp start_native_runtime(false, identity) do
    with :ok <- initialize_identity(identity) do
      GPUI.Native.Backend.start_runtime()
    end
  end

  defp initialize_identity_or_stop(runtime, identity) do
    case initialize_identity(identity) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        _ = GPUI.Native.Backend.stop_runtime(runtime)
        error
    end
  end

  defp initialize_theme_or_stop(runtime, mode) do
    case initialize_theme(runtime, mode) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        _ = GPUI.Native.Backend.stop_runtime(runtime)
        error
    end
  end

  defp initialize_identity(nil), do: :ok

  defp initialize_identity(%GPUI.Application.Identity{id: id, name: name}) do
    case GPUI.Native.Backend.set_app_identity(id, name) do
      {:ok, _value} ->
        :ok

      {:error, "application_identity_conflict"} ->
        {:error, {:application_identity_conflict, %{id: id, name: name}}}

      {:error, reason} ->
        {:error, {:application_identity_failed, reason}}
    end
  end

  defp initialize_theme(_runtime, nil), do: :ok

  defp initialize_theme(runtime, mode) when mode in [:light, :dark] do
    case GPUI.Native.Backend.set_theme(runtime, mode) do
      {:ok, ^mode} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp initialize_theme(_runtime, mode), do: {:error, {:invalid_theme, mode}}

  defp forget_closed_windows(state, events) do
    closed_ids =
      for %{type: :window_closed, window_id: window_id} <- events,
          into: MapSet.new(),
          do: window_id

    closed = MapSet.to_list(closed_ids)
    %{state | windows: Map.drop(state.windows, closed), trees: Map.drop(state.trees, closed)}
  end

  defp sync_snapshot(state, %{windows: windows, resources: resources}) do
    case sync_resources(state, resources) do
      {:ok, state} -> sync_windows(state, windows)
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_resources(state, resources) do
    removed_ids = Map.keys(state.resources) -- Map.keys(resources)

    with :ok <- each_ok(removed_ids, &drop_resource(state.runtime, &1)),
         :ok <-
           each_ok(
             changed_resources(state.resources, resources),
             &put_resource(state.runtime, &1)
           ) do
      {:ok, %{state | resources: resources}}
    end
  end

  defp changed_resources(previous, resources) do
    Enum.reject(resources, fn {id, resource} -> Map.get(previous, id) == resource end)
  end

  defp put_resource(runtime, {id, resource}) do
    case GPUI.Native.Backend.put_resource(runtime, to_string(id), resource) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp drop_resource(runtime, id) do
    case GPUI.Native.Backend.drop_resource(runtime, to_string(id)) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_windows(state, windows) do
    desired = Map.new(windows, &{&1.id, {window_open_config(&1), &1}})
    removed = Map.keys(state.windows) -- Map.keys(desired)

    with :ok <- each_ok(removed, &close_window(state.runtime, &1)),
         {:ok, trees} <- sync_each(state, desired) do
      windows = Map.new(desired, fn {id, {config, _window}} -> {id, config} end)
      {:ok, %{state | windows: windows, trees: trees}}
    end
  end

  defp sync_each(state, desired) do
    trees = Map.take(state.trees, Map.keys(desired))
    limit = if state.inspected, do: @kept_trees, else: 1

    Enum.reduce_while(desired, {:ok, trees}, fn {id, {config, window}}, {:ok, trees} ->
      case sync_window(state, window, config) do
        {:ok, how, generation} ->
          {:cont, {:ok, keep_tree(trees, id, {how, generation, window}, limit)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # The window's tree of `generation`, with at most `limit` kept: a window that opened
  # starts its list again (its generations do).
  defp keep_tree(trees, id, {how, generation, window}, limit) do
    tree = {generation, get_in(window, [:root, :tree])}
    kept = if how == :opened, do: [], else: Map.get(trees, id, [])
    Map.put(trees, id, Enum.take([tree | kept], limit))
  end

  defp drawn_tree(state, window_id, generation) do
    Enum.find_value(Map.get(state.trees, window_id, []), fn {kept, tree} ->
      if kept == generation, do: tree
    end)
  end

  defp forget_trees_before(state, window_id, generation) do
    case Map.fetch(state.trees, window_id) do
      {:ok, kept} ->
        kept = Enum.filter(kept, fn {kept, _tree} -> kept >= generation end)
        %{state | trees: Map.put(state.trees, window_id, kept)}

      :error ->
        state
    end
  end

  defp close_window(runtime, window_id) do
    case GPUI.Native.Backend.close_window(runtime, window_id) do
      {:ok, ^window_id} -> :ok
      {:error, "unknown_window"} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_window(state, %{id: id} = window, config) do
    case Map.fetch(state.windows, id) do
      {:ok, ^config} ->
        update_or_reopen_window(state.runtime, window)

      {:ok, _changed_config} ->
        with :ok <- close_window(state.runtime, id), do: open_window(state.runtime, window)

      :error ->
        open_window(state.runtime, window)
    end
  end

  defp window_open_config(window) do
    Map.take(window, [:title, :size, :min_size, :resizable, :chrome, :lifecycle, :commands])
  end

  defp update_or_reopen_window(runtime, %{id: id} = window) do
    case GPUI.Native.Backend.update_window(runtime, id, get_in(window, [:root, :tree])) do
      {:ok, generation} -> {:ok, :updated, generation}
      {:error, "unknown_window"} -> open_window(runtime, window)
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_window(runtime, window) do
    case GPUI.Native.Backend.open_window(runtime, window) do
      {:ok, generation} -> {:ok, :opened, generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp each_ok(values, fun) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case fun.(value) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
