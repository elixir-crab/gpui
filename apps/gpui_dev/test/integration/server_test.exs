defmodule GPUI.DevServer.ServerTest do
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureLog

  alias GPUI.DevServer.ConnectionFile
  alias GPUI.TestSupport.DevServer.FakeInspector

  @moduletag :capture_log
  @fake_app Path.expand("../support/fake_app.exs", __DIR__)
  @png Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10>>)

  setup do
    {:ok, _} = Application.ensure_all_started(:inets)

    file =
      Path.join(System.tmp_dir!(), "gpui-dev-server-#{System.unique_integer([:positive])}.json")

    on_exit(fn -> File.rm(file) end)
    %{connection_file: file}
  end

  defp start_server!(opts) do
    {:ok, sup, info} = GPUI.DevServer.start(opts)
    Process.unlink(sup)

    on_exit(fn ->
      if Process.alive?(sup), do: Supervisor.stop(sup)
    end)

    {sup, info}
  end

  test "binds 127.0.0.1, writes owner-only connection file, redacts token in status, and removes file on normal stop",
       %{connection_file: file} do
    {sup, info} = start_server!(port: 0, file: file)

    assert {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(GPUI.DevServer.HTTP)
    assert port == info.port
    assert byte_size(info.token) >= 32

    # ConnectionFile never exposes the raw token in process status.
    status_text = inspect(:sys.get_status(ConnectionFile))
    refute status_text =~ info.token

    details = file |> File.read!() |> JSON.decode!()
    assert details["mcp_url"] == "http://127.0.0.1:#{info.port}/mcp"
    assert details["token"] == info.token
    assert details["os_pid"] == System.pid()
    refute Map.has_key?(details, "dashboard_url")

    unless match?({:win32, _}, :os.type()) do
      %{mode: mode} = File.stat!(file)
      assert band(mode, 0o777) == 0o600
    end

    assert GPUI.DevServer.instructions(info) =~
             ~s(claude mcp add --transport http gpui #{info.mcp_url} --header "Authorization: Bearer #{info.token}")

    :ok = Supervisor.stop(sup)
    refute File.exists?(file)
  end

  test "a failed second start leaves the running server working and ConnectionFile failures never leak the token",
       %{connection_file: file} do
    {_sup, info} = start_server!(port: 0, token: "first-server-token", file: file)

    assert {:error, {:already_started, _pid}} =
             GPUI.DevServer.start(port: 0, token: "second-server-token", file: false)

    # First server keeps working with its original token, and rejects the second token.
    {200, reply} = post_json(info, %{jsonrpc: "2.0", id: 1, method: "ping", params: %{}})
    assert reply["result"] == %{}

    {:ok, {{_, 401, _}, _, _}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", [{~c"authorization", ~c"Bearer second-server-token"}],
         ~c"application/json", ~s({"jsonrpc":"2.0","id":2,"method":"ping"})},
        [],
        []
      )

    # A failing ConnectionFile start (parent path is a regular file) never prints the token.
    blocker = Path.join(System.tmp_dir!(), "gpui-blocker-#{System.unique_integer([:positive])}")
    File.write!(blocker, "not a dir")
    on_exit(fn -> File.rm(blocker) end)

    secret = "never-print-this-secret-token"

    log =
      capture_log(fn ->
        result =
          GenServer.start(ConnectionFile,
            http_server: GPUI.DevServer.HTTP,
            token: fn -> secret end,
            file: Path.join(blocker, "server.json"),
            name: nil
          )

        assert {:error, reason} = result
        refute inspect(reason) =~ secret
      end)

    refute log =~ secret
  end

  test "full MCP round trip over real HTTP: initialize, notification, tools/list, tools/call, screenshot, security",
       %{connection_file: file} do
    {_sup, info} = start_server!(port: 0, token: "server-test-token", file: file)

    fake =
      FakeInspector.start(fn
        "specs", _args ->
          {:ok,
           [
             %{
               name: "find",
               description: "Find elements.",
               args: %{"type" => "object", "properties" => %{"query" => %{"type" => "string"}}}
             },
             %{
               name: "screenshot",
               description: "Capture window.",
               args: %{"type" => "object", "properties" => %{}}
             }
           ]}

        "find", %{"query" => query} ->
          {:ok, [%{id: "btn", text: query}]}

        "screenshot", _args ->
          {:ok, %{png: @png, mime: "image/png", width: 16, height: 12}}
      end)

    on_exit(fn -> FakeInspector.stop(fake) end)

    # Non-/mcp paths return 404.
    assert {:ok, {{_, 404, _}, _, _}} = :httpc.request(:get, {~c"#{info.url}/", []}, [], [])

    # Non-localhost Origin is refused (403) before auth.
    assert {:ok, {{_, 403, _}, _, _}} =
             :httpc.request(
               :post,
               {~c"#{info.mcp_url}", [{~c"origin", ~c"http://evil.example"}],
                ~c"application/json", ~s({"jsonrpc":"2.0","id":1,"method":"ping"})},
               [],
               []
             )

    # Missing bearer token is 401.
    assert {:ok, {{_, 401, _}, _, _}} =
             :httpc.request(
               :post,
               {~c"#{info.mcp_url}", [], ~c"application/json",
                ~s({"jsonrpc":"2.0","id":1,"method":"ping"})},
               [],
               []
             )

    # initialize
    {200, init_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{protocolVersion: "2025-06-18"}
      })

    assert init_reply["result"]["protocolVersion"] == "2025-06-18"
    assert init_reply["result"]["serverInfo"]["name"] == "gpui_dev"

    # notification -> 202 empty body
    {:ok, {{_, 202, _}, _headers, empty}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", auth_headers(info), ~c"application/json",
         JSON.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})},
        [],
        body_format: :binary
      )

    assert empty == ""

    # tools/list
    {200, list_reply} =
      post_json(info, %{jsonrpc: "2.0", id: 2, method: "tools/list", params: %{}})

    names = Enum.map(list_reply["result"]["tools"], & &1["name"])
    assert ~w(apps launch stop restart output find screenshot) -- names == []

    # tools/call (find)
    {200, find_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: %{name: "find", arguments: %{query: "Save", app: fake.app}}
      })

    assert find_reply["result"]["isError"] == false
    assert [%{"type" => "text", "text" => find_text}] = find_reply["result"]["content"]
    assert JSON.decode!(find_text) == [%{"id" => "btn", "text" => "Save"}]

    # tools/call (screenshot -> image content)
    {200, shot_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 4,
        method: "tools/call",
        params: %{name: "screenshot", arguments: %{app: fake.app}}
      })

    assert [
             %{"type" => "image", "data" => @png, "mimeType" => "image/png"},
             %{"type" => "text", "text" => shot_meta}
           ] = shot_reply["result"]["content"]

    assert JSON.decode!(shot_meta) == %{"width" => 16, "height" => 12}

    # Batch rejected over HTTP with 400 and JSON-RPC -32600.
    {400, batch_reply} = post_json(info, [%{jsonrpc: "2.0", id: 5, method: "ping"}])
    assert batch_reply["error"]["code"] == -32_600

    # Oversized body rejected over HTTP with 413.
    oversized = String.duplicate("x", 1_100_000)

    assert {:ok, {{_, 413, _}, _, _}} =
             :httpc.request(
               :post,
               {~c"#{info.mcp_url}", auth_headers(info), ~c"application/json", oversized},
               [],
               []
             )
  end

  test "stopping the server stops apps launched through it", %{connection_file: file} do
    {sup, info} = start_server!(port: 0, token: "stop-test-token", file: file)

    {200, launch_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          name: "launch",
          arguments: %{command: "elixir #{@fake_app}", name: "owned", timeout: 30_000}
        }
      })

    assert launch_reply["result"]["isError"] == false
    [%{"text" => text}] = launch_reply["result"]["content"]
    launched = JSON.decode!(text)
    os_pid = to_string(launched["os_pid"])
    assert os_process_alive?(os_pid)

    :ok = Supervisor.stop(sup)

    refute await_process_exit(os_pid, 5_000)
  end

  @tag skip: match?({:win32, _}, :os.type()) && "Unix stdin-watcher wrapper is Unix-only"
  test "SIGKILLing the server VM still stops launched apps, including ones that ignore TERM", %{
    connection_file: file
  } do
    # Start a separate BEAM VM running GPUI.DevServer using this build's ebin paths so it
    # boots immediately without recompiling.
    ebins =
      :code.get_path()
      |> Enum.map(&to_string/1)
      |> Enum.filter(&String.contains?(&1, "_build/"))
      |> Enum.flat_map(&["-pa", &1])

    boot = """
    {:ok, _sup, _info} = GPUI.DevServer.start(port: 0, file: #{inspect(file)})
    IO.puts("SERVER_READY")
    Process.sleep(:infinity)
    """

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ebins ++ ["-e", boot]
      ])

    {:os_pid, server_pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      if os_process_alive?(server_pid),
        do:
          System.cmd("kill", ["-s", "KILL", "--", to_string(server_pid)], stderr_to_stdout: true)
    end)

    details = await_connection_file!(file, 10_000)
    info = %{mcp_url: details["mcp_url"], token: details["token"]}

    # Launch a normal fake app and a stubborn app that ignores SIGTERM.
    {200, fake_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          name: "launch",
          arguments: %{command: "elixir #{@fake_app}", name: "child-fake", timeout: 30_000}
        }
      })

    assert fake_reply["result"]["isError"] == false
    [%{"text" => fake_text}] = fake_reply["result"]["content"]
    fake_pid = to_string(JSON.decode!(fake_text)["os_pid"])
    assert os_process_alive?(fake_pid)

    stubborn_script = ~S[trap '' TERM; echo "stubborn-pid=$$"; exec sleep 30]

    {200, stubborn_reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{
          name: "launch",
          arguments: %{
            command: ["sh", "-c", stubborn_script],
            name: "child-stubborn",
            timeout: 200
          }
        }
      })

    assert stubborn_reply["result"]["isError"] == false
    stubborn_pid = await_remote_prefixed_line!(info, "child-stubborn", "stubborn-pid=", 5_000)
    assert os_process_alive?(stubborn_pid)

    # SIGKILL the server BEAM VM directly: App.terminate cannot run, yet both children must die.
    System.cmd("kill", ["-s", "KILL", "--", to_string(server_pid)], stderr_to_stdout: true)
    refute await_process_exit(to_string(server_pid), 3_000)
    refute await_process_exit(fake_pid, 8_000)
    refute await_process_exit(stubborn_pid, 8_000)
  end

  defp auth_headers(info), do: [{~c"authorization", ~c"Bearer #{info.token}"}]

  defp post_json(info, payload) do
    {:ok, {{_, status, _}, _headers, body}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", auth_headers(info), ~c"application/json", JSON.encode!(payload)},
        [],
        body_format: :binary
      )

    {status, JSON.decode!(body)}
  end

  defp await_connection_file!(file, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_connection_file!(file, deadline)
  end

  defp do_await_connection_file!(file, deadline) do
    case File.read(file) do
      {:ok, raw} ->
        JSON.decode!(raw)

      {:error, _enoent} ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for connection file #{file}")
        else
          Process.sleep(50)
          do_await_connection_file!(file, deadline)
        end
    end
  end

  defp await_remote_prefixed_line!(info, app, prefix, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_remote_prefixed_line!(info, app, prefix, deadline)
  end

  defp do_await_remote_prefixed_line!(info, app, prefix, deadline) do
    {200, reply} =
      post_json(info, %{
        jsonrpc: "2.0",
        id: 99,
        method: "tools/call",
        params: %{name: "output", arguments: %{app: app}}
      })

    [%{"text" => text}] = reply["result"]["content"]
    lines = JSON.decode!(text)["lines"]

    case Enum.find_value(lines, fn line ->
           if String.starts_with?(line, prefix), do: String.replace_prefix(line, prefix, "")
         end) do
      value when is_binary(value) ->
        String.trim(value)

      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for #{inspect(prefix)} in #{inspect(lines)}")
        else
          Process.sleep(50)
          do_await_remote_prefixed_line!(info, app, prefix, deadline)
        end
    end
  end

  defp await_process_exit(os_pid, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_process_exit(os_pid, deadline)
  end

  defp do_await_process_exit(os_pid, deadline) do
    cond do
      not os_process_alive?(os_pid) ->
        false

      System.monotonic_time(:millisecond) >= deadline ->
        true

      true ->
        Process.sleep(50)
        do_await_process_exit(os_pid, deadline)
    end
  end

  defp os_process_alive?(os_pid) do
    case :os.type() do
      {:win32, _} ->
        {out, _status} =
          System.cmd("tasklist", ["/FI", "PID eq #{os_pid}", "/NH", "/FO", "CSV"],
            stderr_to_stdout: true
          )

        String.contains?(out, ~s("#{os_pid}"))

      _unix ->
        {_out, status} = System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true)
        status == 0
    end
  end
end
