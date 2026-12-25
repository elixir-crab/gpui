defmodule GPUI.Inspector.FrameSyncTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector

  # Plays a renderer whose window draws the tree it was given on its next frame (the one
  # `await_frame` waits for), as the native display's does: its layout is that of the
  # last frame drawn, which can be a tree behind the display's. Laid-out elements carry no
  # id (as native text runs and images don't): the inspector takes it from the tree node at
  # their position. After `report_generations/1` each layout names the tree its frame drew
  # (`generation` and `tree`), as `GPUI.Display.Native`'s do; `forget_trees/1` has it no
  # longer keep them. After `stop_drawing/1` no frame comes (within min(timeout, 200)ms so
  # tests stay fast); after `cover/1` one comes only when the window is told to draw.
  defmodule NextFrameDisplay do
    @behaviour GPUI.Display

    @places %{
      "live" => {0.0, 96.0},
      "first" => {100.0, 10.0},
      "second" => {200.0, 20.0},
      "name" => {250.0, 50.0}
    }

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          events: [],
          snapshots: [],
          owner: Keyword.get(opts, :owner),
          newly_enabled: Keyword.get(opts, :newly_enabled, false)
        }
      end)
    end

    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    def stop_drawing(display), do: Agent.update(display, &Map.put(&1, :stopped, true))

    def cover(display),
      do: Agent.update(display, &Map.merge(&1, %{stopped: true, covered: true}))

    # Covered, and the application changes its view right after the first draw.
    def cover_then_change(display, runtime, change),
      do:
        Agent.update(
          display,
          &Map.merge(&1, %{stopped: true, covered: :each_draw, after_draw: {runtime, change}})
        )

    @impl GPUI.Display
    def draw_window(display, window_id) do
      change =
        Agent.get_and_update(display, fn
          %{covered: true} = state ->
            {nil, %{state | stopped: false}}

          %{covered: :each_draw, snapshots: [latest | _earlier]} = state ->
            {state.after_draw, %{state | drawn: latest, frame: state.frame + 1, after_draw: nil}}

          state ->
            {nil, state}
        end)

      with {runtime, change} <- change,
           do: {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, change)

      :ok
    end

    def report_generations(display), do: Agent.update(display, &Map.put(&1, :generations, true))
    def forget_trees(display), do: Agent.update(display, &Map.put(&1, :forget, true))
    def fail_sync(display), do: Agent.update(display, &Map.put(&1, :fail_sync, true))

    def after_next_frame(display, runtime, message),
      do: Agent.update(display, &Map.put(&1, :after_frame, {:once, runtime, message}))

    def keep_changing(display, runtime, change \\ :toggle),
      do: Agent.update(display, &Map.put(&1, :after_frame, {:every, runtime, change}))

    @impl GPUI.Display
    def sync(display, snapshot) do
      if Agent.get(display, &Map.get(&1, :fail_sync, false)) do
        {:error, :rejected}
      else
        :ok = GPUI.Test.Display.sync(display, snapshot)

        Agent.update(display, fn state ->
          state = Map.update(state, :latest_generation, 1, &(&1 + 1))

          state
          |> Map.put_new(:drawn, snapshot)
          |> Map.put_new(:frame, 1)
          |> Map.put_new(:drawn_generation, 1)
        end)
      end
    end

    @impl GPUI.Display
    def await_frame(display, window_id, timeout) do
      %{drawn: drawn, snapshots: [latest | _earlier]} = state = Agent.get(display, & &1)

      cond do
        state[:newly_enabled] ->
          Agent.update(display, &%{&1 | drawn: latest, frame: &1.frame + 1, newly_enabled: false})
          :ok

        drawn == latest ->
          with {:every, _runtime, _change} = every <- Map.get(state, :after_frame),
               do: after_frame(display, window_id, every),
               else: (_none -> :ok)

        state[:stopped] ->
          Process.sleep(min(timeout, 200))
          {:error, :timeout}

        true ->
          Agent.update(
            display,
            &%{&1 | drawn: latest, frame: &1.frame + 1, drawn_generation: &1.latest_generation}
          )

          after_frame(display, window_id, Map.get(state, :after_frame))
      end
    end

    defp after_frame(_display, _window_id, nil), do: :ok

    defp after_frame(display, window_id, {times, runtime, change}) do
      if times == :once, do: Agent.update(display, &Map.delete(&1, :after_frame))
      {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, change)
      :ok
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      state = Agent.get(display, & &1)

      if state[:newly_enabled] do
        {:ok,
         %{
           window_id: window_id,
           frame: 0,
           newly_enabled: true,
           width: 400.0,
           height: 300.0,
           elements: []
         }}
      else
        layout = layout(window_id, state.drawn, state.frame)

        if state[:generations] do
          %{windows: [%{root: %{tree: tree}}]} = state.drawn
          tree = if state[:forget], do: nil, else: tree
          {:ok, Map.merge(layout, %{generation: state.drawn_generation, tree: tree})}
        else
          {:ok, layout}
        end
      end
    end

    defp layout(window_id, %{windows: [%{root: %{tree: tree}}]}, frame) do
      {elements, _next} = place(tree, 0, [])

      %{
        window_id: window_id,
        frame: frame,
        newly_enabled: false,
        width: 400.0,
        height: 300.0,
        elements: Enum.reverse(elements)
      }
    end

    defp place(%{type: :text, children: children}, index, acc) do
      text = children |> Enum.filter(&is_binary/1) |> Enum.join()
      {[record(index, "text", {0.0, 1.0}, text: text) | acc], index + 1}
    end

    defp place(%{type: type, attrs: attrs, children: children}, index, acc) do
      place_at = Map.get(@places, attrs[:id], {0.0, 1.0})
      acc = [record(index, Atom.to_string(type), place_at) | acc]
      Enum.reduce(children, {acc, index + 1}, fn child, {acc, at} -> place(child, at, acc) end)
    end

    defp place(text, index, acc) when is_binary(text),
      do: {[record(index, "text", {0.0, 1.0}, text: text) | acc], index + 1}

    defp place(_other, index, acc), do: {acc, index}

    defp record(index, tag, {y, width}, extra \\ []) do
      %{
        id: nil,
        index: index,
        tag: tag,
        x: 0.0,
        y: y,
        width: width,
        height: 10.0,
        order: index,
        features: [],
        role: nil,
        label: nil,
        text: extra[:text]
      }
    end
  end

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="root">
        {if assigns.extra, do: ~GPUI(<div id="live"><text>Live</text></div>), else: []}
        <div id="first"><text>One</text></div>
        <div id="second"><text>Two</text></div>
        <text_input id="name" value={assigns.name} />
      </div>
      """
    end

    @impl GPUI.View
    def handle_info(:toggle, assigns), do: {:noreply, %{assigns | extra: not assigns.extra}}
    def handle_info({:rename, name}, assigns), do: {:noreply, %{assigns | name: name}}
  end

  defmodule App do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Sync" do
           root(View, extra: false, name: "initial")
         end
       ]}
    end
  end

  defp display_of(runtime), do: :sys.get_state(runtime).display

  test "reads wait for the frame drawing the latest tree after send_view" do
    runtime = start_runtime!(App, display: NextFrameDisplay)

    assert [%{id: "first", y: 100.0, width: 10.0}] = Inspector.find(runtime, "first")

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, 1, :toggle)

    # Without waiting for the next frame, `first` would take `live`'s position (y=0, width=96).
    assert [%{id: "live", y: y, width: 96.0}, %{text: "Live"}] = Inspector.find(runtime, "live")
    assert y == 0.0
    assert [%{id: "first", y: 100.0, width: 10.0}] = Inspector.find(runtime, "first")
  end

  test "a covered window is drawn again when its view changes right after a draw" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    NextFrameDisplay.cover_then_change(display_of(runtime), runtime, {:rename, "later"})
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, 1, :toggle)

    started = System.monotonic_time(:millisecond)
    assert %{pass: true} = Inspector.expect(runtime, "name", value: "later")
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  test "newly enabled recording requests a frame and returns the first recorded layout" do
    runtime =
      start_runtime!(App, display: NextFrameDisplay, display_opts: [newly_enabled: true])

    assert [%{id: "first", y: 100.0, width: 10.0}] = Inspector.find(runtime, "first")
  end

  test "a display that names each frame's tree pairs exact layout even while the view keeps changing" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)
    NextFrameDisplay.report_generations(display)
    NextFrameDisplay.keep_changing(display, runtime, :toggle)

    assert [%{id: "first", y: 100.0, width: 10.0}] = Inspector.find(runtime, "first")
    assert [%{id: "second", y: 200.0, width: 20.0}] = Inspector.find(runtime, "second")
  end

  test "a display that forgot the frame's tree fails with a clear error naming the generation" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)
    NextFrameDisplay.report_generations(display)
    NextFrameDisplay.forget_trees(display)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "first", [visible: true], timeout: 80)
      end

    assert error.message =~ "no longer keeps"
    assert error.message =~ "generation 1"
  end

  test "a display whose synchronization fails reports unsynchronized instead of stale bounds" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)
    NextFrameDisplay.report_generations(display)
    NextFrameDisplay.forget_trees(display)
    NextFrameDisplay.fail_sync(display)

    {:error, {:display_sync_failed, :rejected}} = GPUI.Runtime.send_view(runtime, 1, :toggle)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "first", [visible: true], timeout: 80)
      end

    assert error.message =~ "synchronized?: false"
  end

  test "a display without generations retries when the tree changes mid-read and errors if it never settles" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)

    # One change right after the frame: retries and returns the consistent pair.
    NextFrameDisplay.after_next_frame(display, runtime, :toggle)
    {:ok, _} = GPUI.Runtime.send_view(runtime, 1, {:rename, "updated"})

    assert [%{id: "first", y: 100.0, width: 10.0}] = Inspector.find(runtime, "first")

    # Continuous changes on a non-generation display: fails clearly after timeout.
    NextFrameDisplay.keep_changing(display, runtime, :toggle)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "first", [visible: true], timeout: 80)
      end

    assert error.message =~ "tree changed while each read"
  end

  test "a window that stops drawing fails reads within timeout instead of returning stale layout" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)
    NextFrameDisplay.stop_drawing(display)

    {:ok, _} = GPUI.Runtime.send_view(runtime, 1, :toggle)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "first", [visible: true], timeout: 120)
      end

    assert error.message =~ "hadn't drawn its latest change"
    assert error.message =~ "out of date"
  end

  test "a covered window is told to draw what it is read for" do
    runtime = start_runtime!(App, display: NextFrameDisplay)
    display = display_of(runtime)
    assert [] = Inspector.find(runtime, "live")

    NextFrameDisplay.cover(display)
    {:ok, _} = GPUI.Runtime.send_view(runtime, 1, :toggle)

    assert [%{id: "live"} | _] = Inspector.find(runtime, "live")
  end
end
