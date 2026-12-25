defmodule GPUI.Inspector.HeadlessTest do
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Client, Drawn, Server}
  alias GPUI.Runtime

  # Records `display_opts` passed to `start_link/1` and every `await_frame`/`draw_window`
  # call in order. When a window has never been drawn (`drawn == false`), `await_frame/3`
  # simulates a hidden window that receives no OS frame callbacks by sleeping for `timeout`
  # and returning `{:error, :timeout}` until `draw_window/2` runs.
  defmodule RecordingDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          opts: opts,
          events: [],
          snapshots: [],
          calls: [],
          drawn: false,
          frame: 0,
          generation: 1
        }
      end)
    end

    def recorded_opts(display), do: Agent.get(display, & &1.opts)
    def calls(display), do: Agent.get(display, &Enum.reverse(&1.calls))
    def clear_calls(display), do: Agent.update(display, &%{&1 | calls: []})

    @impl GPUI.Display
    def sync(display, snapshot) do
      Agent.update(display, fn state ->
        %{
          state
          | snapshots: [snapshot | state.snapshots],
            drawn: false,
            generation: state.generation + 1
        }
      end)
    end

    @impl GPUI.Display
    def drain_events(display) do
      Agent.get_and_update(display, fn state ->
        {{:ok, Enum.reverse(state.events)}, %{state | events: []}}
      end)
    end

    @impl GPUI.Display
    def inject_event(display, event) do
      Agent.update(display, &%{&1 | events: [event | &1.events]})
      {:ok, :ok}
    end

    @impl GPUI.Display
    def presentation_capabilities(_display), do: {:ok, []}

    @impl GPUI.Display
    def frame_token(display, _window_id), do: {:ok, Agent.get(display, & &1.frame)}

    @impl GPUI.Display
    def draw_window(display, window_id) do
      Agent.update(display, fn state ->
        %{
          state
          | calls: [{:draw_window, window_id} | state.calls],
            drawn: true,
            frame: state.frame + 1
        }
      end)
    end

    @impl GPUI.Display
    def await_frame(display, window_id, timeout) do
      drawn =
        Agent.get_and_update(display, fn state ->
          {state.drawn, %{state | calls: [{:await_frame, window_id, timeout} | state.calls]}}
        end)

      if drawn do
        :ok
      else
        Process.sleep(min(timeout, 150))
        {:error, :timeout}
      end
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      state = Agent.get(display, & &1)
      [latest | _] = state.snapshots
      [window] = latest.windows

      {:ok,
       %{
         window_id: window_id,
         frame: state.frame,
         generation: state.generation,
         tree: window.root.tree,
         width: 320.0,
         height: 200.0,
         newly_enabled: false,
         elements: [
           %{
             id: "save-btn",
             index: 1,
             tag: "button",
             role: "button",
             label: "Save",
             x: 10.0,
             y: 10.0,
             width: 80.0,
             height: 32.0,
             order: 1,
             features: ["click"],
             focused: false
           },
           %{
             id: "ping-btn",
             index: 2,
             tag: "button",
             role: "button",
             label: "Ping",
             x: 100.0,
             y: 10.0,
             width: 80.0,
             height: 32.0,
             order: 2,
             features: ["click"],
             focused: false
           },
           %{
             id: "control-btn",
             index: 3,
             tag: "button",
             role: "button",
             label: "Open",
             x: 190.0,
             y: 10.0,
             width: 80.0,
             height: 32.0,
             order: 3,
             features: ["click"],
             focused: false
           },
           %{
             id: "noop-box",
             index: 4,
             tag: "div",
             x: 10.0,
             y: 90.0,
             width: 80.0,
             height: 32.0,
             order: 4,
             features: [],
             focused: false
           },
           %{
             id: "status",
             index: 5,
             tag: "text",
             text: latest_status(window.root.assigns),
             x: 10.0,
             y: 52.0,
             width: 120.0,
             height: 20.0,
             order: 5,
             features: [],
             focused: false
           }
         ]
       }}
    end

    @impl GPUI.Display
    def inject_input(display, window_id, %{kind: "up", x: x, y: y}) do
      cond do
        x >= 10.0 and x <= 90.0 and y >= 10.0 and y <= 42.0 ->
          Agent.update(display, fn state ->
            event = %{type: :click, window_id: window_id, event: "save"}
            %{state | events: [event | state.events]}
          end)

        x >= 100.0 and x <= 180.0 and y >= 10.0 and y <= 42.0 ->
          Agent.update(display, fn state ->
            event = %{type: :click, window_id: window_id, event: "ping"}
            %{state | events: [event | state.events]}
          end)

        x >= 190.0 and x <= 270.0 and y >= 10.0 and y <= 42.0 ->
          # Simulates a control's own redraw (such as a dropdown opening) without an app event.
          Agent.update(display, fn state -> %{state | frame: state.frame + 1} end)

        true ->
          :ok
      end
    end

    def inject_input(_display, _window_id, _input), do: :ok

    defp latest_status(%{status: status}), do: status
  end

  defmodule DemoView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="root">
        <button id="save-btn" phx-click="save">Save</button>
        <button id="ping-btn" phx-click="ping">Ping</button>
        <button id="control-btn">Open</button>
        <div id="noop-box"></div>
        <text id="status">{assigns.status}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("save", _event, assigns),
      do: {:noreply, %{assigns | status: "Saved"}}

    def handle_event("ping", _event, assigns),
      do: {:noreply, assigns}
  end

  defmodule DemoApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Headless Demo" do
           size(320, 200)
           root(DemoView, status: "Draft")
         end
       ]}
    end
  end

  setup do
    prev_env = System.get_env("GPUI_HEADLESS")
    prev_cfg = Application.get_env(:gpui, :headless, :__unset__)

    System.delete_env("GPUI_HEADLESS")
    Application.delete_env(:gpui, :headless)

    on_exit(fn ->
      if is_nil(prev_env),
        do: System.delete_env("GPUI_HEADLESS"),
        else: System.put_env("GPUI_HEADLESS", prev_env)

      case prev_cfg do
        :__unset__ -> Application.delete_env(:gpui, :headless)
        value -> Application.put_env(:gpui, :headless, value)
      end
    end)

    :ok
  end

  defp display_of(runtime), do: :sys.get_state(runtime).display

  test "headless is off by default and does not alter display_opts" do
    refute Runtime.headless?()

    runtime = start_runtime!(DemoApp, display: RecordingDisplay)
    display = display_of(runtime)

    refute Keyword.has_key?(RecordingDisplay.recorded_opts(display), :headless)
    assert %{headless?: false} = Runtime.info(runtime)
  end

  test "GPUI_HEADLESS=1 passes headless: true to the display and Runtime.info/1" do
    System.put_env("GPUI_HEADLESS", "1")
    assert Runtime.headless?()

    runtime = start_runtime!(DemoApp, display: RecordingDisplay)
    display = display_of(runtime)

    assert Keyword.get(RecordingDisplay.recorded_opts(display), :headless) == true
    assert %{headless?: true} = Runtime.info(runtime)
  end

  test "config :gpui, headless: true passes headless: true to the display and Runtime.info/1" do
    Application.put_env(:gpui, :headless, true)
    assert Runtime.headless?()

    runtime = start_runtime!(DemoApp, display: RecordingDisplay)
    display = display_of(runtime)

    assert Keyword.get(RecordingDisplay.recorded_opts(display), :headless) == true
    assert %{headless?: true} = Runtime.info(runtime)
  end

  test "explicit display_opts headless: false overrides GPUI_HEADLESS=1" do
    System.put_env("GPUI_HEADLESS", "1")

    runtime =
      start_runtime!(DemoApp, display: RecordingDisplay, display_opts: [headless: false])

    display = display_of(runtime)

    assert Keyword.get(RecordingDisplay.recorded_opts(display), :headless) == false
    assert %{headless?: false} = Runtime.info(runtime)
  end

  test "Drawn skips the 100ms unasked-frame wait when the display is headless" do
    System.put_env("GPUI_HEADLESS", "1")
    runtime = start_runtime!(DemoApp, display: RecordingDisplay)
    display = display_of(runtime)
    RecordingDisplay.clear_calls(display)

    started = System.monotonic_time(:millisecond)
    assert {:ok, %{layout: %{frame: 1}}} = Drawn.read(runtime, 1, Drawn.budget(1_000))
    elapsed = System.monotonic_time(:millisecond) - started

    assert [{:draw_window, 1}, {:await_frame, 1, _timeout}] = RecordingDisplay.calls(display)
    assert elapsed < 90
  end

  test "Drawn still waits for a frame before calling draw_window when not headless" do
    runtime = start_runtime!(DemoApp, display: RecordingDisplay)
    display = display_of(runtime)
    RecordingDisplay.clear_calls(display)

    assert {:ok, %{layout: %{frame: 1}}} = Drawn.read(runtime, 1, Drawn.budget(1_000))

    assert [
             {:await_frame, 1, 100},
             {:draw_window, 1},
             {:await_frame, 1, _timeout}
           ] = RecordingDisplay.calls(display)
  end

  test "Inspector actions settle via draw_window directly without blocking when headless" do
    Application.put_env(:gpui, :headless, true)

    runtime =
      start_runtime!(DemoApp, display: RecordingDisplay, poll_interval: 10)

    display = display_of(runtime)
    RecordingDisplay.clear_calls(display)

    started = System.monotonic_time(:millisecond)
    assert %{effect: %{handled: 1}} = Inspector.click(runtime, "save-btn")
    elapsed = System.monotonic_time(:millisecond) - started

    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Saved", exact: true)

    # The window is told to draw before every wait.
    calls = display |> RecordingDisplay.calls() |> Enum.chunk_every(2)
    assert calls != []
    assert Enum.all?(calls, &match?([{:draw_window, 1}, {:await_frame, 1, _timeout}], &1))
    assert elapsed < 1_000
  end

  test "headless effect verdicts distinguish handled events from unhandled clicks and forced draws" do
    Application.put_env(:gpui, :headless, true)
    runtime = start_runtime!(DemoApp, display: RecordingDisplay, poll_interval: 10)

    # 1. A click nothing handles does not falsely report a redraw from the forced draw.
    assert %{
             effect: %{
               handled: 0,
               assigns_changed: [],
               redrawn: nil,
               verdict: "no app event; headless" <> _
             }
           } = Inspector.click(runtime, "noop-box")

    # 2. A click an app event handles reports the handled event (with and without state change).
    assert %{
             effect: %{
               handled: 1,
               assigns_changed: [],
               redrawn: nil,
               verdict: "handled, no state change"
             }
           } = Inspector.click(runtime, "ping-btn")

    assert %{
             effect: %{
               handled: 1,
               assigns_changed: [:status],
               redrawn: nil,
               verdict: "changed state"
             }
           } = Inspector.click(runtime, "save-btn")

    # 3. A control's own redraw (no app event) cannot be told apart from a forced draw in headless.
    assert %{
             effect: %{
               handled: 0,
               assigns_changed: [],
               redrawn: nil,
               verdict: "no app event; headless" <> _
             }
           } = Inspector.click(runtime, "control-btn")
  end

  test "windowed effect verdict still reports a control's own redraw" do
    runtime = start_runtime!(DemoApp, display: RecordingDisplay, poll_interval: 10)

    assert %{
             effect: %{
               handled: 0,
               assigns_changed: [],
               redrawn: true,
               verdict: "no app event; the window redrew (a control's own change or hover)"
             }
           } = Inspector.click(runtime, "control-btn")
  end

  test "Inspector.Server capabilities reports headless mode" do
    Application.put_env(:gpui, :headless, true)
    runtime = start_runtime!(DemoApp, display: RecordingDisplay)

    file =
      Path.join(
        System.tmp_dir!(),
        "gpui-headless-caps-#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(file) end)

    _server =
      start_supervised!(
        {Server, runtime: runtime, app: DemoApp, file: file},
        id: :headless_caps_server
      )

    assert {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, %{"headless" => true, "layout" => true, "input" => true}} =
             Client.request(endpoint, "capabilities")
  end
end
