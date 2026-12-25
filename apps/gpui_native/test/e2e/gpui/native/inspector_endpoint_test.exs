defmodule GPUI.Native.InspectorEndpointE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector.Client
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 90_000

  setup context do
    prev_inspect = System.get_env("GPUI_INSPECT")
    prev_file = System.get_env("GPUI_INSPECT_FILE")

    file =
      Path.join(
        System.tmp_dir!(),
        "gpui-endpoint-e2e-#{System.unique_integer([:positive])}.json"
      )

    System.put_env("GPUI_INSPECT", "1")
    System.put_env("GPUI_INSPECT_FILE", file)

    on_exit(fn ->
      if is_nil(prev_inspect),
        do: System.delete_env("GPUI_INSPECT"),
        else: System.put_env("GPUI_INSPECT", prev_inspect)

      if is_nil(prev_file),
        do: System.delete_env("GPUI_INSPECT_FILE"),
        else: System.put_env("GPUI_INSPECT_FILE", prev_file)

      _ = File.rm(file)
    end)

    {:ok, desktop_context} = Desktop.setup(context, [])
    {:ok, Keyword.put(desktop_context, :endpoint_file, file)}
  end

  defmodule FormView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col items-start w-full h-full p-4 gap-3 bg-slate-900 text-white">
        <UI.input
          id="note-input"
          label="Note"
          value={assigns.note}
          phx-change="note_changed"
        />
        <UI.button id="save-btn" label="Save" phx-click="save" />
        <text id="status">{assigns.status}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("note_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | note: value}}

    def handle_event("save", _params, assigns),
      do: {:noreply, %{assigns | status: "Saved: #{assigns.note}"}}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(360, 220)
           root(FormView, note: "", status: "Draft")
         end
       ]}
    end
  end

  test "drives a native app strictly through the local endpoint with find, fill, click, and expect",
       %{desktop: desktop, endpoint_file: file} do
    title = "GPUI Inspector Endpoint E2E #{System.unique_integer([:positive])}"
    _runtime = start_runtime!(desktop, app: FormApp, args: %{title: title})

    assert {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, [%{"id" => "note-input"}]} =
             Client.request(endpoint, "find", %{"query" => %{"test_id" => "note-input"}})

    assert {:ok, %{"filled" => "Invoice 9"}} =
             Client.request(endpoint, "fill", %{
               "target" => "note-input",
               "text" => "Invoice 9"
             })

    assert {:ok, %{"effect" => %{"handled" => handled}}} =
             Client.request(endpoint, "click", %{"target" => "save-btn"})

    assert handled >= 1

    assert {:ok, %{"pass" => true, "observed" => "Saved: Invoice 9"}} =
             Client.request(endpoint, "expect", %{
               "target" => "status",
               "text" => "Saved: Invoice 9",
               "exact" => true
             })
  end
end
