defmodule GPUI.DevServer.MCPTest do
  use GPUI.TestSupport.DevServer.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias GPUI.DevServer.MCP
  alias GPUI.TestSupport.DevServer.FakeInspector

  @token "test-token"

  @specs [
    %{
      name: "find",
      description: "Elements whose id, label or text contains query.",
      args: %{
        "type" => "object",
        "properties" => %{"query" => %{"type" => "string"}, "window" => %{"type" => "integer"}},
        "required" => ["query"]
      }
    },
    %{
      name: "screenshot",
      description: "PNG of the window.",
      args: %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}
    }
  ]

  @png Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10>>)

  setup do
    fake =
      FakeInspector.start(fn
        "specs", _args -> {:ok, @specs}
        "find", %{"query" => query} -> {:ok, [%{id: "save", text: query}]}
        "screenshot", %{"path" => path} -> {:ok, %{path: path, width: 10, height: 8}}
        "screenshot", _args -> {:ok, %{png: @png, mime: "image/png", width: 10, height: 8}}
        cmd, _args -> {:error, "unknown command #{inspect(cmd)}"}
      end)

    on_exit(fn -> FakeInspector.stop(fake) end)

    %{fake: fake}
  end

  defp random_name(prefix) do
    prefix <> "_" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
  end

  defp assert_not_existing_atom(name) do
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "initialize negotiates the protocol version" do
    reply = rpc!("initialize", %{"protocolVersion" => "2025-06-18", "capabilities" => %{}})
    assert reply["result"]["protocolVersion"] == "2025-06-18"
    assert reply["result"]["capabilities"]["tools"]
    assert reply["result"]["serverInfo"]["name"] == "gpui_dev"

    reply = rpc!("initialize", %{"protocolVersion" => "1999-01-01"})
    assert reply["result"]["protocolVersion"] == hd(MCP.versions())
  end

  test "notifications are accepted without a body" do
    conn = post_mcp(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    assert conn.status == 202
    assert conn.resp_body == ""
  end

  test "ping and unknown methods return proper responses without creating atoms" do
    assert rpc!("ping", %{})["result"] == %{}

    unknown = random_name("unknown_method")
    reply = rpc!(unknown, %{})
    assert reply["error"]["code"] == -32_601
    assert_not_existing_atom(unknown)
  end

  test "requests without the run's bearer token or with an unset/empty plug token are refused" do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}

    conn = conn(:post, "/mcp", JSON.encode!(message)) |> MCP.Plug.call(token: @token)
    assert conn.status == 401
    assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="gpui_dev")]

    assert post_mcp(message, token: "wrong").status == 401

    for plug_opts <- [[], [token: nil], [token: ""], [token: fn -> nil end]] do
      refused =
        conn(:post, "/mcp", JSON.encode!(message))
        |> authorize("")
        |> MCP.Plug.call(plug_opts)

      assert refused.status == 401
    end
  end

  test "non-localhost Origin headers are refused with 403 before auth, localhost is allowed" do
    body = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

    for origin <- ["http://evil.example", "https://localhost.evil.example", "null"] do
      unauthed =
        conn(:post, "/mcp", body)
        |> put_req_header("origin", origin)
        |> MCP.Plug.call(token: @token)

      assert unauthed.status == 403

      authed =
        conn(:post, "/mcp", body)
        |> put_req_header("origin", origin)
        |> authorize(@token)
        |> MCP.Plug.call(token: @token)

      assert authed.status == 403
    end

    for origin <- ["http://localhost:3000", "http://127.0.0.1:4050", "http://[::1]:4050"] do
      ok =
        conn(:post, "/mcp", body)
        |> put_req_header("origin", origin)
        |> authorize(@token)
        |> MCP.Plug.call(token: @token)

      assert ok.status == 200
    end
  end

  test "non-/mcp paths return 404 and non-POST /mcp methods return 405" do
    assert (conn(:get, "/") |> MCP.Plug.call(token: @token)).status == 404

    assert (conn(:post, "/other", "{}")
            |> authorize(@token)
            |> MCP.Plug.call(token: @token)).status ==
             404

    get_conn = conn(:get, "/mcp") |> authorize(@token) |> MCP.Plug.call(token: @token)
    assert get_conn.status == 405
    assert get_resp_header(get_conn, "allow") == ["POST"]

    del_conn = conn(:delete, "/mcp") |> authorize(@token) |> MCP.Plug.call(token: @token)
    assert del_conn.status == 405
  end

  test "an unsupported MCP-Protocol-Version header is a bad request" do
    conn =
      conn(:post, "/mcp", JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))
      |> put_req_header("mcp-protocol-version", "1999-01-01")
      |> authorize(@token)
      |> MCP.Plug.call(token: @token)

    assert conn.status == 400
  end

  test "oversized request bodies are rejected with 413" do
    big = String.duplicate("a", 128)

    conn =
      conn(:post, "/mcp", big) |> authorize(@token) |> MCP.Plug.call(token: @token, max_body: 64)

    assert conn.status == 413
  end

  test "malformed JSON and batches return JSON-RPC errors without crashing or creating atoms" do
    bad_key = random_name("malformed_key")

    malformed =
      conn(:post, "/mcp", ~s({"#{bad_key}))
      |> authorize(@token)
      |> MCP.Plug.call(token: @token)

    assert malformed.status == 400
    assert JSON.decode!(malformed.resp_body)["error"]["code"] == -32_700
    assert_not_existing_atom(bad_key)

    batch_method = random_name("batch_method")

    for batch <- [
          [],
          [
            %{"jsonrpc" => "2.0", "id" => 1, "method" => batch_method},
            %{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"}
          ]
        ] do
      conn = post_mcp(batch)
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32_600
    end

    assert_not_existing_atom(batch_method)
  end

  test "tools/list has the host tools and one tool per app command, excluding specs" do
    tools = rpc!("tools/list", %{})["result"]["tools"]
    names = Enum.map(tools, & &1["name"])

    assert ~w(apps launch stop restart output find screenshot) -- names == []
    refute "specs" in names

    find = Enum.find(tools, &(&1["name"] == "find"))
    assert find["description"] =~ "contains query"
    assert find["inputSchema"]["required"] == ["query"]
    assert find["inputSchema"]["properties"]["query"] == %{"type" => "string"}
    assert find["inputSchema"]["properties"]["app"]["type"] == "string"
    assert_received {:inspector_request, "specs", _}
  end

  test "tools/call routes to the selected app without the app argument, defaulting to most recent",
       %{fake: older} do
    result = call!("find", %{"query" => "Save", "app" => older.app})

    assert result["isError"] == false
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert JSON.decode!(text) == [%{"id" => "save", "text" => "Save"}]
    assert_received {:inspector_request, "find", %{"query" => "Save"} = args}
    refute Map.has_key?(args, "app")

    newer =
      FakeInspector.start(
        fn "find", %{"query" => query} -> {:ok, [%{id: "newer-hit", text: query}]} end,
        started_at: DateTime.add(DateTime.utc_now(), 60, :second)
      )

    on_exit(fn -> FakeInspector.stop(newer) end)

    default_result = call!("find", %{"query" => "Recent"})
    assert [%{"type" => "text", "text" => default_text}] = default_result["content"]
    assert JSON.decode!(default_text) == [%{"id" => "newer-hit", "text" => "Recent"}]
  end

  test "a screenshot without a path is image content", %{fake: fake} do
    result = call!("screenshot", %{"app" => fake.app})

    assert [image, text] = result["content"]
    assert image == %{"type" => "image", "data" => @png, "mimeType" => "image/png"}
    assert JSON.decode!(text["text"]) == %{"width" => 10, "height" => 8}

    result = call!("screenshot", %{"app" => fake.app, "path" => "/tmp/shot.png"})
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert JSON.decode!(text)["path"] == "/tmp/shot.png"
  end

  test "wrong types for any host-tool argument return isError naming the argument" do
    cases = [
      {"launch", %{"command" => 123}, "command"},
      {"launch", %{"command" => ""}, "command"},
      {"launch", %{"command" => ~s(mix run "unclosed)}, "command"},
      {"launch", %{"cwd" => 123}, "cwd"},
      {"launch", %{"cwd" => ""}, "cwd"},
      {"launch", %{"env" => "not-a-map"}, "env"},
      {"launch", %{"env" => %{"KEY" => 123}}, "env"},
      {"launch", %{"headless" => "yes"}, "headless"},
      {"launch", %{"name" => 123}, "name"},
      {"launch", %{"name" => ""}, "name"},
      {"launch", %{"timeout" => "5000"}, "timeout"},
      {"launch", %{"timeout" => -1}, "timeout"},
      {"restart", %{"timeout" => "fast"}, "timeout"},
      {"restart", %{"app" => 123}, "app"},
      {"stop", %{"app" => 123}, "app"},
      {"output", %{"app" => 123}, "app"},
      {"output", %{"since" => "0"}, "since"},
      {"output", %{"since" => -1}, "since"},
      {"output", %{"limit" => "10"}, "limit"},
      {"output", %{"limit" => 0}, "limit"}
    ]

    for {tool, args, expected_arg} <- cases do
      result = call!(tool, args)
      assert result["isError"] == true, "#{tool}(#{inspect(args)}) should be isError"
      assert [%{"type" => "text", "text" => text}] = result["content"]

      assert text =~ expected_arg,
             "#{tool}(#{inspect(args)}) error #{inspect(text)} should name #{expected_arg}"
    end
  end

  test "exceptions and exits inside a tool call become isError (HTTP 200) and scrub the bearer token",
       %{fake: fake} do
    # An error containing the bearer token is scrubbed.
    FakeInspector.stop(fake)

    leaking =
      FakeInspector.start(fn _cmd, _args -> {:error, "failed with #{@token}"} end, app: fake.app)

    on_exit(fn -> FakeInspector.stop(leaking) end)

    leaked = call!("wait_for", %{"target" => "save", "app" => fake.app})
    assert leaked["isError"] == true
    assert [%{"type" => "text", "text" => text}] = leaked["content"]
    refute text =~ @token
    assert text =~ "[redacted]"

    # Stopping the Launcher forces `Tools.call("apps", %{})` to exit with :noproc; MCP must
    # catch it and return HTTP 200 with isError: true rather than crashing with HTTP 500.
    :ok = stop_supervised(GPUI.DevServer.Launcher)

    conn =
      post_mcp(%{
        "jsonrpc" => "2.0",
        "id" => 9,
        "method" => "tools/call",
        "params" => %{"name" => "apps", "arguments" => %{}}
      })

    assert conn.status == 200
    reply = JSON.decode!(conn.resp_body)
    assert reply["result"]["isError"] == true
    assert [%{"type" => "text", "text" => exit_text}] = reply["result"]["content"]
    assert exit_text =~ "tool apps failed"
    refute exit_text =~ @token
  end

  test "an unknown tool is an invalid-params error without creating atoms", %{fake: fake} do
    unknown = random_name("no_such_tool")

    reply = rpc!("tools/call", %{"name" => unknown, "arguments" => %{"app" => fake.app}})
    assert reply["error"]["code"] == -32_602
    assert_not_existing_atom(unknown)

    # Also returns -32602 when no matching app is running.
    FakeInspector.stop(fake)
    unknown_no_app = random_name("no_such_tool_idle")
    reply_no_app = rpc!("tools/call", %{"name" => unknown_no_app, "arguments" => %{}})
    assert reply_no_app["error"]["code"] == -32_602
    assert_not_existing_atom(unknown_no_app)
  end

  test "a tool call for an app that isn't running is a tool error" do
    result = call!("find", %{"query" => "x", "app" => "NoSuchApp#{System.unique_integer()}"})
    assert result["isError"] == true
    assert [%{"text" => text}] = result["content"]
    assert text =~ "no running GPUI app"
  end

  test "host tools: apps lists the inspectable app", %{fake: fake} do
    [%{"text" => text}] = call!("apps", %{})["content"]
    assert Enum.any?(JSON.decode!(text), &(&1["app"] == fake.app and &1["launched"] == false))
  end

  describe "masked inputs through MCP" do
    defmodule MaskedDisplay do
      @behaviour GPUI.Display

      @impl GPUI.Display
      defdelegate start_link(opts), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate sync(display, snapshot), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate drain_events(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate inject_event(display, event), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, window_id) do
        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 200.0,
           elements: [
             %{
               id: nil,
               index: 1,
               tag: "div",
               x: 0.0,
               y: 0.0,
               width: 400.0,
               height: 200.0,
               order: 0,
               features: []
             },
             %{
               id: "password",
               index: 2,
               tag: "ui_input",
               x: 10.0,
               y: 10.0,
               width: 200.0,
               height: 30.0,
               order: 1,
               features: ["focus"],
               focused: true
             }
           ]
         }}
      end

      @impl GPUI.Display
      def inject_input(_display, _window_id, input) do
        runtime = :persistent_term.get({__MODULE__, :runtime})

        case input do
          %{kind: "key", key: "secondary-a"} ->
            :persistent_term.put({__MODULE__, :selected}, true)

          %{kind: "text", key: char} ->
            selected = :persistent_term.get({__MODULE__, :selected}, false)
            :persistent_term.put({__MODULE__, :selected}, false)
            current = if selected, do: "", else: GPUI.Inspector.assigns(runtime).password

            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: current <> char,
              masked: true
            })

          _other ->
            :ok
        end

        :ok
      end
    end

    defmodule MaskedView do
      use GPUI.View

      @impl GPUI.View
      def render(assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            %GPUI.Element{
              type: :ui_input,
              attrs: [
                id: "password",
                label: "Password",
                value: assigns.password,
                masked: true,
                "phx-change": "pw_changed"
              ]
            }
          ]
        }
      end

      @impl GPUI.View
      def handle_event("pw_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | password: value}}
    end

    defmodule MaskedApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args), do: {:ok, [window("Secret", do: root(MaskedView, password: "init-pw"))]}
    end

    test "MCP replies never leak masked input values" do
      :persistent_term.put({MaskedDisplay, :selected}, false)

      runtime =
        start_supervised!({GPUI.Runtime, app: MaskedApp, display: MaskedDisplay, name: nil})

      :persistent_term.put({MaskedDisplay, :runtime}, runtime)
      app_name = inspect(MaskedApp)

      {:ok, server} = GenServer.start(GPUI.Inspector.Server, runtime: runtime, app: MaskedApp)

      on_exit(fn ->
        try do
          if Process.alive?(server), do: GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end)

      assert is_pid(server)

      for {tool, args} <- [
            {"layout", %{"app" => app_name}},
            {"find", %{"query" => "password", "app" => app_name}},
            {"tree", %{"app" => app_name}},
            {"aria_snapshot", %{"app" => app_name}}
          ] do
        reply = call!(tool, args)
        assert reply["isError"] == false
        refute inspect(reply) =~ "init-pw"
      end

      fill_reply =
        call!("fill", %{"target" => "password", "text" => "mcp-secret", "app" => app_name})

      assert fill_reply["isError"] == false
      refute inspect(fill_reply) =~ "mcp-secret"
      assert GPUI.Inspector.assigns(runtime).password == "mcp-secret"

      events_reply = call!("events", %{"app" => app_name})
      assert events_reply["isError"] == false
      refute inspect(events_reply) =~ "mcp-secret"
      assert inspect(events_reply) =~ "[masked]"

      expect_reply =
        call!("expect", %{
          "target" => "password",
          "value" => "mcp-secret",
          "timeout" => 50,
          "app" => app_name
        })

      assert expect_reply["isError"] == true
      refute inspect(expect_reply) =~ "mcp-secret"
    end
  end

  defp call!(name, arguments),
    do: rpc!("tools/call", %{"name" => name, "arguments" => arguments})["result"]

  defp rpc!(method, params) do
    conn = post_mcp(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    JSON.decode!(conn.resp_body)
  end

  defp post_mcp(message, opts \\ []) do
    conn(:post, "/mcp", JSON.encode!(message))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> authorize(Keyword.get(opts, :token, @token))
    |> MCP.Plug.call(token: fn -> @token end)
  end

  defp authorize(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")
end
