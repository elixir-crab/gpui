defmodule GPUI.Native.InteractivityE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.TestSupport.Desktop
  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  setup context do
    Desktop.setup(context, [])
  end

  @moduletag :e2e
  @moduletag timeout: 30_000

  defmodule InteractiveView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-[420px] h-[360px] p-4 gap-4 bg-slate-900">
        <button class="w-[160px] h-[48px] bg-blue-600 text-white" phx-click="increment">
          Increment
        </button>
        <text_input class="w-[240px] h-[48px]" value={assigns.primary} phx-change="change-primary" phx-keydown="keydown" phx-keyup="keyup" />
        <text_input class="w-[240px] h-[48px]" value={assigns.secondary} phx-change="change-secondary" />
        <button class="w-[160px] h-[48px] bg-green-600 text-white" phx-click="reset">
          Reset
        </button>
        <text class="text-white">Count: {assigns.count}; Primary: {assigns.primary}; Secondary: {assigns.secondary}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("increment", _event, assigns),
      do: {:noreply, %{assigns | count: assigns.count + 1}}

    def handle_event("change-primary", %{value: value}, assigns),
      do: {:noreply, %{assigns | primary: value}}

    def handle_event("change-secondary", %{value: value}, assigns),
      do: {:noreply, %{assigns | secondary: value}}

    def handle_event("reset", _event, assigns),
      do: {:noreply, %{assigns | primary: "server"}}

    def handle_event("select_all_conflict", _event, assigns),
      do: {:noreply, %{assigns | command_conflicts: assigns.command_conflicts + 1}}

    def handle_event("keydown", %{value: key}, assigns),
      do: {:noreply, %{assigns | keydowns: [key | assigns.keydowns]}}

    def handle_event("keyup", %{value: key}, assigns),
      do: {:noreply, %{assigns | keyups: [key | assigns.keyups]}}
  end

  defmodule InteractiveApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(420, 360)
           shortcut("increment", "primary-i")
           shortcut("select_all_conflict", "primary-a")

           root(InteractiveView,
             count: 0,
             command_conflicts: 0,
             primary: "",
             secondary: "",
             keydowns: [],
             keyups: []
           )
         end
       ]}
    end
  end

  test "desktop delivers real pointer input", %{desktop: desktop} do
    title = "GPUI Interactivity E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: InteractiveApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)
    assert %{count: 0} = assigns(runtime)
    assert Process.alive?(runtime)
  end

  test "the primary modifier selects all, copies and pastes in a text input", %{desktop: desktop} do
    title = "GPUI Input Shortcuts E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: InteractiveApp, args: %{title: title})
    :ok = GPUI.Runtime.subscribe(runtime)
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)
    Desktop.click!(desktop, window, at: {40, 104})

    Desktop.type!(desktop, window, "one")
    assert_primary(runtime, "one")
    Desktop.press!(desktop, window, "primary+a")
    Desktop.press!(desktop, window, "primary+c")
    Desktop.type!(desktop, window, "two")
    assert_primary(runtime, "two")
    Desktop.press!(desktop, window, "primary+v")
    assert_primary(runtime, "twoone")
    assert %{command_conflicts: 0} = assigns(runtime)
  end

  defp assert_primary(runtime, value) do
    assert_receive {:gpui, ^runtime,
                    %GPUI.Runtime.Update{
                      snapshot: %{windows: [%{root: %{assigns: %{primary: ^value}}}]}
                    }},
                   3_000
  end

  defp assigns(runtime) do
    %{windows: [%{root: %{assigns: assigns}}]} = GPUI.Runtime.snapshot!(runtime)
    assigns
  end
end
