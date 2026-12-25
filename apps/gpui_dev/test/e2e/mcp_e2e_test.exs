defmodule GPUI.DevServer.MCPE2ETest do
  # Launches a real headless GPUI app through `GPUI.DevServer`'s MCP endpoint over HTTP,
  # drives it with `find`, `fill`, `click`, and `expect`, reads its `output`, and stops it.
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 120_000

  @repo_root Path.expand("../../../..", __DIR__)

  setup do
    {:ok, _} = Application.ensure_all_started(:inets)

    suffix = System.unique_integer([:positive])
    server_file = Path.join(System.tmp_dir!(), "gpui-mcp-e2e-server-#{suffix}.json")
    script_file = Path.join(System.tmp_dir!(), "gpui-mcp-e2e-app-#{suffix}.exs")

    {:ok, sup, info} = GPUI.DevServer.start(port: 0, file: server_file)
    Process.unlink(sup)

    on_exit(fn ->
      if Process.alive?(sup), do: Supervisor.stop(sup)
      File.rm(server_file)
      File.rm(script_file)
    end)

    %{info: info, script_file: script_file, suffix: suffix}
  end

  test "launches a headless GPUI app over MCP HTTP, drives it, reads output, and stops it", %{
    info: info,
    script_file: script_file,
    suffix: suffix
  } do
    File.write!(script_file, app_script("GPUI MCP E2E #{suffix}"))

    # MCP handshake over HTTP
    {200, init} =
      rpc(info, 1, "initialize", %{protocolVersion: "2025-06-18", capabilities: %{}})

    assert init["result"]["protocolVersion"] == "2025-06-18"

    assert {:ok, {{_, 202, _}, _, ""}} =
             :httpc.request(
               :post,
               {~c"#{info.mcp_url}", auth_headers(info), ~c"application/json",
                JSON.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})},
               [],
               body_format: :binary
             )

    # Launch the small headless GPUI app
    launched =
      call_tool!(info, 2, "launch", %{
        command: "mix run --no-halt #{script_file}",
        cwd: @repo_root,
        env: %{"MIX_ENV" => "e2e"},
        headless: true,
        name: "e2e-app",
        timeout: 60_000
      })

    assert launched["handle"] == "e2e-app"
    assert launched["status"] == "running"

    # Find the input element
    found =
      call_tool!(info, 3, "find", %{
        app: "e2e-app",
        query: %{"test_id" => "note-input"}
      })

    assert [%{"id" => "note-input"}] = found

    # Fill the input and click Save
    _filled =
      call_tool!(info, 4, "fill", %{
        app: "e2e-app",
        target: "note-input",
        text: "Hello MCP"
      })

    clicked =
      call_tool!(info, 5, "click", %{
        app: "e2e-app",
        target: "save-btn"
      })

    assert clicked["effect"]["handled"] >= 1

    # Expect the updated status text
    expected =
      call_tool!(info, 6, "expect", %{
        app: "e2e-app",
        target: "status",
        text: "Saved: Hello MCP",
        exact: true
      })

    assert expected["pass"] == true

    # Read captured stdout/stderr
    output = call_tool!(info, 7, "output", %{app: "e2e-app"})
    assert Map.keys(output) |> Enum.sort() == ["exit_status", "lines", "next", "status"]
    assert Enum.any?(output["lines"], &(&1 =~ "mcp-e2e-ready"))

    # Stop the launched app
    stopped = call_tool!(info, 8, "stop", %{app: "e2e-app"})
    assert stopped["status"] == "stopped"
  end

  defp auth_headers(info), do: [{~c"authorization", ~c"Bearer #{info.token}"}]

  defp rpc(info, id, method, params) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params})

    {:ok, {{_, status, _}, _headers, reply}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", auth_headers(info), ~c"application/json", body},
        [],
        body_format: :binary
      )

    {status, JSON.decode!(reply)}
  end

  defp call_tool!(info, id, name, arguments) do
    {200, reply} = rpc(info, id, "tools/call", %{name: name, arguments: arguments})
    result = reply["result"]
    assert result["isError"] == false, "tool #{name} failed: #{inspect(result)}"
    assert [%{"type" => "text", "text" => text} | _] = result["content"]
    JSON.decode!(text)
  end

  defp app_script(title) do
    """
    defmodule GPUIMCPE2EView do
      use GPUI.View
      alias GPUI.UI

      @impl GPUI.View
      def render(assigns) do
        ~GPUI\"\"\"
        <div id="root" class="flex flex-col gap-3 p-4 bg-slate-900 text-slate-100">
          <UI.input
            id="note-input"
            label="Note"
            value={assigns.note}
            phx-change="note_changed"
          />
          <UI.button id="save-btn" label="Save" phx-click="save" />
          <text id="status">{assigns.status}</text>
        </div>
        \"\"\"
      end

      @impl GPUI.View
      def handle_event("note_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | note: value}}

      def handle_event("save", _event, assigns),
        do: {:noreply, %{assigns | status: "Saved: " <> assigns.note}}
    end

    defmodule GPUIMCPE2EApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args) do
        {:ok,
         [
           window #{inspect(title)} do
             size(360, 240)
             root(GPUIMCPE2EView, note: "", status: "Draft")
           end
         ]}
      end
    end

    IO.puts("mcp-e2e-ready")

    {:ok, _runtime} =
      GPUI.Runtime.start_link(
        app: GPUIMCPE2EApp,
        display: GPUI.Display.Native,
        display_opts: [headless: true],
        name: nil
      )

    Process.sleep(:infinity)
    """
  end
end
