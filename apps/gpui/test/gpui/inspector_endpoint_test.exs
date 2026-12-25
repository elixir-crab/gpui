defmodule GPUI.InspectorEndpointTest do
  use GPUI.Test, async: false

  require Logger

  import ExUnit.CaptureIO, only: [capture_io: 2]

  alias GPUI.Inspector.{Client, Server}
  alias GPUI.Runtime

  defmodule FakeDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          events: [],
          snapshots: [],
          frame: 1,
          focused: nil,
          title: Keyword.get(opts, :title, "Initial"),
          status: Keyword.get(opts, :status, "Ready"),
          password: "",
          crash_password: Keyword.get(opts, :crash_password, false),
          key_delay_ms: Keyword.get(opts, :key_delay_ms, 0)
        }
      end)
    end

    @impl GPUI.Display
    def sync(display, snapshot) do
      Agent.update(display, fn state ->
        %{state | snapshots: [snapshot | state.snapshots], frame: state.frame + 1}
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
    def await_frame(display, window_id, _timeout) do
      if Agent.get(display, &window_present?(&1, window_id)),
        do: :ok,
        else: {:error, :window_not_found}
    end

    @impl GPUI.Display
    def frame_token(display, window_id) do
      Agent.get(display, fn state ->
        if window_present?(state, window_id),
          do: {:ok, state.frame},
          else: {:error, :window_not_found}
      end)
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      Agent.get(display, fn state ->
        if window_present?(state, window_id) do
          {:ok,
           %{
             window_id: window_id,
             frame: state.frame,
             newly_enabled: false,
             width: 400.0,
             height: 300.0,
             focus: state.focused != nil,
             elements: [
               element(1, "div", {0, 0, 400, 300}, id: "page", order: 0),
               element(2, "text", {20, 20, 120, 20}, id: "status", text: state.status, order: 1),
               element(3, "ui_button", {20, 50, 90, 32},
                 id: "save-btn",
                 label: "Save",
                 features: ["click", "focus"],
                 focused: state.focused == "save-btn",
                 order: 2
               ),
               element(4, "ui_input", {20, 96, 200, 32},
                 id: "title-input",
                 label: "Title",
                 features: ["focus"],
                 value: state.title,
                 focused: state.focused == "title-input",
                 order: 3
               ),
               element(5, "ui_input", {20, 140, 200, 32},
                 id: "password-input",
                 label: "Password",
                 features: ["focus"],
                 focused: state.focused == "password-input",
                 order: 4
               )
             ]
           }}
        else
          {:error, :window_not_found}
        end
      end)
    end

    @impl GPUI.Display
    def inject_input(display, window_id, input) do
      if input[:kind] in ["key", "text"] do
        delay = Agent.get(display, & &1.key_delay_ms)
        if delay > 0, do: Process.sleep(delay)
      end

      Agent.get_and_update(display, fn state ->
        if window_present?(state, window_id) do
          {:ok, apply_input(state, window_id, input)}
        else
          {{:error, :window_not_found}, state}
        end
      end)
    end

    defp apply_input(state, window_id, %{kind: "down", x: x, y: y}) do
      cond do
        in_rect?(x, y, {20, 50, 90, 32}) ->
          event = %{type: :click, window_id: window_id, event: "save"}
          %{state | focused: "save-btn", events: [event | state.events]}

        in_rect?(x, y, {20, 96, 200, 32}) ->
          %{state | focused: "title-input"}

        in_rect?(x, y, {20, 140, 200, 32}) ->
          %{state | focused: "password-input"}

        true ->
          state
      end
    end

    defp apply_input(state, _window_id, %{kind: "key", key: key})
         when key in ["secondary-a", "ctrl-a", "cmd-a"],
         do: state

    defp apply_input(state, window_id, %{kind: "key", key: "backspace"}) do
      case state.focused do
        "title-input" ->
          event = %{type: :change, window_id: window_id, event: "title_changed", value: ""}
          %{state | title: "", events: [event | state.events]}

        "password-input" ->
          event = %{
            type: :change,
            window_id: window_id,
            event: "password_changed",
            value: "",
            masked: true
          }

          %{state | password: "", events: [event | state.events]}

        _other ->
          state
      end
    end

    defp apply_input(state, window_id, %{kind: "key", key: key}) when is_binary(key) do
      if String.length(key) == 1 do
        case state.focused do
          "title-input" ->
            next = state.title <> key
            event = %{type: :change, window_id: window_id, event: "title_changed", value: next}
            %{state | title: next, events: [event | state.events]}

          "password-input" ->
            next = state.password <> key

            event = %{
              type: :change,
              window_id: window_id,
              event: "password_changed",
              value: next,
              masked: true
            }

            %{state | password: next, events: [event | state.events]}

          _other ->
            state
        end
      else
        state
      end
    end

    defp apply_input(state, _window_id, _input), do: state

    defp in_rect?(x, y, {rx, ry, rw, rh}),
      do: x >= rx and x <= rx + rw and y >= ry and y <= ry + rh

    defp window_present?(%{snapshots: [snapshot | _]}, window_id),
      do: Enum.any?(snapshot.windows, &(&1.id == window_id))

    defp window_present?(_state, _window_id), do: false

    defp element(index, tag, {x, y, w, h}, opts) do
      %{
        id: opts[:id],
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: Keyword.get(opts, :order, index),
        features: Keyword.get(opts, :features, []),
        role: opts[:role],
        label: opts[:label],
        text: opts[:text],
        truncated: false,
        focused: Keyword.get(opts, :focused, false),
        value: opts[:value],
        owner: nil,
        clip: [0.0, 0.0, 400.0, 300.0],
        scroll: nil
      }
    end
  end

  defmodule DemoView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      if Map.get(assigns, :crash_on_render, false) and assigns.password != "" do
        raise "render exploded with #{assigns.password}"
      end

      el(:div, [id: "page"], [
        el(:text, [id: "status"], [assigns.status]),
        el(:ui_button, [id: "save-btn", label: "Save", "phx-click": "save"], []),
        el(
          :ui_input,
          [
            id: "title-input",
            label: "Title",
            value: assigns.title,
            "phx-change": "title_changed"
          ],
          []
        ),
        el(
          :ui_input,
          [
            id: "password-input",
            label: "Password",
            masked: true,
            value: assigns.password,
            "phx-change": "password_changed"
          ],
          []
        )
      ])
    end

    @impl GPUI.View
    def handle_event("save", _params, assigns),
      do: {:noreply, %{assigns | status: "Saved", clicks: assigns.clicks + 1}}

    def handle_event("title_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | title: value}}

    def handle_event("password_changed", %{value: value}, assigns) do
      if Map.get(assigns, :crash_on_password, false) and value != "" do
        raise "password handler failed for #{value}"
      end

      {:noreply, %{assigns | password: value}}
    end

    defp el(type, attrs, children),
      do: %GPUI.Element{type: type, attrs: attrs, children: children}
  end

  defmodule AlphaApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      defaults = %{
        status: "Ready",
        clicks: 0,
        title: "Initial",
        password: "",
        crash_on_password: false,
        crash_on_render: false
      }

      {:ok,
       [
         window "Alpha" do
           size(400, 300)
           root(DemoView, Map.merge(defaults, Map.new(args)))
         end
       ]}
    end
  end

  defmodule BetaApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Beta" do
           size(400, 300)
           root(DemoView, %{status: "Beta", clicks: 0, title: "Second", password: ""})
         end
       ]}
    end
  end

  setup do
    prev_env = System.get_env("GPUI_INSPECT")
    prev_file = System.get_env("GPUI_INSPECT_FILE")
    prev_cfg = Application.get_env(:gpui, :inspect)
    prev_shell = Mix.shell()

    System.delete_env("GPUI_INSPECT")
    System.delete_env("GPUI_INSPECT_FILE")
    Application.delete_env(:gpui, :inspect)

    on_exit(fn ->
      restore_env("GPUI_INSPECT", prev_env)
      restore_env("GPUI_INSPECT_FILE", prev_file)

      if is_nil(prev_cfg),
        do: Application.delete_env(:gpui, :inspect),
        else: Application.put_env(:gpui, :inspect, prev_cfg)

      Mix.shell(prev_shell)
    end)

    :ok
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp unique_file(prefix) do
    dir = Path.join(System.tmp_dir!(), "gpui-ep-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    Path.join(dir, "#{prefix}.json")
  end

  defp start_demo!(app \\ AlphaApp, args \\ [], opts \\ []) do
    runtime_opts =
      Keyword.merge([app: app, args: args, display: FakeDisplay, poll_interval: 10], opts)

    start_supervised!(%{
      id: {GPUI.Runtime, make_ref()},
      start: {GPUI.Runtime, :start_link, [runtime_opts]},
      restart: :temporary
    })
  end

  defp wait_until(fun, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition did not become true within timeout")
      else
        Process.sleep(10)
        do_wait_until(fun, deadline)
      end
    end
  end

  defp raw_request(port, payload) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false], 2_000)

    try do
      :ok = :gen_tcp.send(socket, payload)
      reply = :gen_tcp.recv(socket, 0, 2_000)
      closed = :gen_tcp.recv(socket, 0, 200)
      {reply, closed}
    after
      :gen_tcp.close(socket)
    end
  end

  test "inspection is off by default: nothing listens, no file is written, no log handler installed" do
    file = unique_file("off")
    System.put_env("GPUI_INSPECT_FILE", file)

    refute Server.enabled?()
    _runtime = start_demo!()

    refute File.exists?(file)
    refute :gpui_inspector_log in :logger.get_handler_ids()
  end

  test "discovery file lifecycle, owner-only permissions on Unix, and cleanup on stop" do
    file = unique_file("lifecycle")
    System.put_env("GPUI_INSPECT", "1")
    System.put_env("GPUI_INSPECT_FILE", file)

    assert Server.enabled?()
    runtime = start_demo!()

    wait_until(fn -> File.regular?(file) end)
    assert :gpui_inspector_log in :logger.get_handler_ids()

    case :os.type() do
      {:unix, _} ->
        assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

      _other ->
        :ok
    end

    {:ok, endpoint} = Client.endpoint(file: file)
    assert is_integer(endpoint["port"]) and endpoint["port"] > 0
    assert is_binary(endpoint["token"]) and byte_size(endpoint["token"]) >= 32
    assert endpoint["app"] == inspect(AlphaApp)
    assert endpoint["os_pid"] == System.pid()
    assert is_binary(endpoint["cwd"])
    assert is_binary(endpoint["started_at"])

    assert {:ok, [%{"id" => 1, "title" => "Alpha", "size" => [400, 300]}]} =
             Client.request(endpoint, "windows")

    GenServer.stop(runtime)
    wait_until(fn -> not File.exists?(file) end)
    wait_until(fn -> :gpui_inspector_log not in :logger.get_handler_ids() end)
  end

  test "config :gpui, inspect: true starts the endpoint in the default private directory" do
    Application.put_env(:gpui, :inspect, true)
    assert Server.enabled?()

    runtime = start_demo!()

    wait_until(fn ->
      Enum.any?(Client.endpoints(), &(&1["app"] == inspect(AlphaApp)))
    end)

    {:ok, endpoint} = Client.endpoint(app: "AlphaApp")
    assert String.starts_with?(endpoint["file"], Server.directory())

    case :os.type() do
      {:unix, _} ->
        assert Bitwise.band(File.stat!(Server.directory()).mode, 0o777) == 0o700
        assert Bitwise.band(File.stat!(endpoint["file"]).mode, 0o777) == 0o600

      _other ->
        :ok
    end

    GenServer.stop(runtime)
    wait_until(fn -> not File.exists?(endpoint["file"]) end)
  end

  test "wrong or missing token returns one generic error and closes the connection immediately" do
    file = unique_file("auth")
    runtime = start_demo!()
    {:ok, _server} = start_supervised({Server, runtime: runtime, app: AlphaApp, file: file})
    {:ok, endpoint} = Client.endpoint(file: file)

    for bad <- [
          JSON.encode!(%{token: "wrong-token", cmd: "windows", args: %{}}) <> "\n",
          JSON.encode!(%{cmd: "windows", args: %{}}) <> "\n",
          JSON.encode!(%{token: 123, cmd: "definitely_unknown", args: %{}}) <> "\n"
        ] do
      {{:ok, line}, closed} = raw_request(endpoint["port"], bad)
      assert {:ok, %{"ok" => false, "error" => "unauthorized"}} = JSON.decode(line)
      assert closed == {:error, :closed}
    end

    # Valid requests still succeed afterwards.
    assert {:ok, [%{"title" => "Alpha"}]} = Client.request(endpoint, "windows")
  end

  test "unauthenticated idle connections time out and connection count is bounded" do
    file = unique_file("limits")
    runtime = start_demo!()

    {:ok, _server} =
      start_supervised(
        {Server,
         runtime: runtime, app: AlphaApp, file: file, auth_timeout_ms: 80, max_connections: 2}
      )

    {:ok, endpoint} = Client.endpoint(file: file)

    # Idle unauthenticated client is disconnected after auth_timeout_ms.
    {:ok, idle} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        endpoint["port"],
        [:binary, packet: :line, active: false],
        1_000
      )

    assert {:error, :closed} = :gen_tcp.recv(idle, 0, 500)
    :gen_tcp.close(idle)

    # Holding max_connections open causes an additional connection to be rejected.
    {:ok, s1} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        endpoint["port"],
        [:binary, packet: :line, active: false],
        1_000
      )

    {:ok, s2} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        endpoint["port"],
        [:binary, packet: :line, active: false],
        1_000
      )

    try do
      # Give the acceptor a moment to register s1 and s2.
      Process.sleep(20)
      {{:ok, line}, closed} = raw_request(endpoint["port"], "{}\n")
      assert {:ok, %{"ok" => false, "error" => "too many connections"}} = JSON.decode(line)
      assert closed == {:error, :closed}
    after
      :gen_tcp.close(s1)
      :gen_tcp.close(s2)
    end

    wait_until(fn -> match?({:ok, _}, Client.request(endpoint, "windows")) end)
  end

  test "oversized lines, malformed JSON, unknown commands and arguments fail safely without atom leaks" do
    file = unique_file("bounds")
    runtime = start_demo!()

    {:ok, _server} =
      start_supervised(
        {Server, runtime: runtime, app: AlphaApp, file: file, max_line_bytes: 1_024}
      )

    {:ok, endpoint} = Client.endpoint(file: file)

    # Oversized line returns an error and closes the connection.
    huge =
      ~s({"token":"#{endpoint["token"]}","cmd":"find","args":{"query":"#{String.duplicate("a", 2_000)}"}}\n)

    {{:ok, line}, closed} = raw_request(endpoint["port"], huge)
    assert {:ok, %{"ok" => false, "error" => "request too large"}} = JSON.decode(line)
    assert closed == {:error, :closed}

    # Malformed JSON and non-object JSON return clean errors without crashing the runtime.
    for bad <- ["{not json\n", "[1,2,3]\n", "\"hello\"\n"] do
      {{:ok, reply}, closed} = raw_request(endpoint["port"], bad)

      assert {:ok, %{"ok" => false, "error" => "the request is not a JSON object"}} =
               JSON.decode(reply)

      assert closed == {:error, :closed}
    end

    # Unknown commands and unknown arguments never create new atoms.
    assert {:error, err} = Client.request(endpoint, "eval", %{"code" => "1 + 1"})
    assert err =~ "unknown command"

    assert {:error, arg_err} =
             Client.request(endpoint, "find", %{"query" => "Save", "bogus_opt" => true})

    assert arg_err =~ "unknown argument"

    before_atoms = :erlang.system_info(:atom_count)

    for n <- 1..25 do
      assert {:error, _} = Client.request(endpoint, "never_a_cmd_#{n}", %{})

      assert {:error, _} =
               Client.request(endpoint, "find", %{"query" => "Save", "never_an_arg_#{n}" => 1})
    end

    after_atoms = :erlang.system_info(:atom_count)
    assert after_atoms - before_atoms < 5

    # Runtime and endpoint remain healthy.
    assert Process.alive?(runtime)
    assert {:ok, [%{"title" => "Alpha"}]} = Client.request(endpoint, "windows")
  end

  test "specs and capabilities match upstream scope and every spec's required arguments are enforced" do
    file = unique_file("specs")
    runtime = start_demo!()
    {:ok, _server} = start_supervised({Server, runtime: runtime, app: AlphaApp, file: file})
    {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, specs} = Client.request(endpoint, "specs")
    names = Enum.map(specs, & &1["name"])
    assert "find" in names
    assert "click" in names
    assert "fill" in names
    assert "expect" in names
    assert "screenshot" in names
    assert "logs" in names
    assert "capabilities" in names
    assert "specs" in names
    assert "record_start" in names
    assert "record_stop" in names
    assert "run_flow" in names

    for forbidden <-
          ~w(eval reload trace_start stub clock appearance clipboard os_a11y a11y_audit) do
      refute forbidden in names
    end

    assert {:ok, caps} = Client.request(endpoint, "capabilities")
    assert caps["commands"] == Server.commands()
    assert caps["layout"] == true
    assert caps["input"] == true
    refute Map.has_key?(caps, "screenshot")
    assert is_binary(caps["os"])

    # Every required argument declared by every spec is enforced over the socket.
    for spec <- specs do
      schema = spec["args"]
      assert schema["type"] == "object"
      assert schema["additionalProperties"] == false
      required = schema["required"]

      for missing <- required do
        partial =
          required
          |> Enum.reject(&(&1 == missing))
          |> Map.new(&{&1, sample_value(&1)})

        assert {:error, message} = Client.request(endpoint, spec["name"], partial),
               "expected #{spec["name"]} without #{missing} to fail"

        assert message =~ "#{missing} is required for #{spec["name"]}"
      end
    end
  end

  defp sample_value(key) when key in ["x", "y", "dx", "dy"], do: 10
  defp sample_value(_key), do: "sample"

  @tag :capture_log
  test "masked fill and masked event failures never leak the secret to replies, events, or logs" do
    file = unique_file("masked")

    # 1. Normal masked fill through the endpoint.
    runtime = start_demo!()
    {:ok, _server} = start_supervised({Server, runtime: runtime, app: AlphaApp, file: file})
    {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, filled} =
             Client.request(endpoint, "fill", %{"target" => "password-input", "text" => "hunter2"})

    assert filled["masked"] == true
    assert filled["filled"] == "[masked]"
    refute inspect(filled) =~ "hunter2"

    assert {:ok, events} = Client.request(endpoint, "events")
    refute inspect(events) =~ "hunter2"

    assert {:ok, logs} = Client.request(endpoint, "logs")
    refute inspect(logs) =~ "hunter2"

    # 2. Masked event handler crash: logged, but secret and arguments are scrubbed.
    crash_file = unique_file("masked-crash")
    crash_rt = start_demo!(AlphaApp, crash_on_password: true)

    {:ok, _srv2} =
      start_supervised({Server, runtime: crash_rt, app: AlphaApp, file: crash_file}, id: :srv2)

    {:ok, crash_ep} = Client.endpoint(file: crash_file)

    assert {:ok, before_logs} = Client.request(crash_ep, "logs")
    mark = List.last(before_logs)["seq"] || 0

    Logger.info("visible marker log")

    assert {:ok, _handled, _snapshot} =
             Runtime.dispatch_event(crash_rt, %{
               type: :change,
               window_id: 1,
               event: "password_changed",
               value: "hunter2",
               masked: true
             })

    assert {:ok, recent} = Client.request(crash_ep, "logs", %{"since" => mark})
    messages = Enum.map_join(recent, "\n", & &1["message"])
    assert messages =~ "visible marker log"
    assert messages =~ "while handling a masked input's event; its details are left out"
    refute messages =~ "hunter2"

    assert {:ok, crash_events} = Client.request(crash_ep, "events")
    refute inspect(crash_events) =~ "hunter2"

    # 3. Render crash after a masked event is also scrubbed in logs.
    render_file = unique_file("masked-render-crash")
    render_rt = start_demo!(AlphaApp, crash_on_render: true)

    {:ok, _srv3} =
      start_supervised({Server, runtime: render_rt, app: AlphaApp, file: render_file}, id: :srv3)

    {:ok, render_ep} = Client.endpoint(file: render_file)
    assert {:ok, before_render} = Client.request(render_ep, "logs")
    render_mark = List.last(before_render)["seq"] || 0

    assert {:error, {:render_failed, %RuntimeError{message: msg}, _stack}} =
             Runtime.dispatch_event(render_rt, %{
               type: :change,
               window_id: 1,
               event: "password_changed",
               value: "hunter2",
               masked: true
             })

    assert msg =~ "while rendering after a masked input's event; its details are left out"
    refute msg =~ "hunter2"

    assert {:ok, render_logs} = Client.request(render_ep, "logs", %{"since" => render_mark})
    render_messages = Enum.map_join(render_logs, "\n", & &1["message"])
    assert render_messages =~ "while rendering after a masked input's event"
    refute render_messages =~ "hunter2"
  end

  @tag :capture_log
  test "two apps run concurrently with independent endpoints and shared log buffer lifecycle" do
    Application.put_env(:gpui, :inspect, true)

    rt1 = start_demo!(AlphaApp)
    rt2 = start_demo!(BetaApp)

    wait_until(fn ->
      apps = Client.endpoints() |> Enum.map(& &1["app"])
      inspect(AlphaApp) in apps and inspect(BetaApp) in apps
    end)

    {:ok, ep1} = Client.endpoint(app: "AlphaApp")
    {:ok, ep2} = Client.endpoint(app: "BetaApp")
    assert ep1["file"] != ep2["file"]
    assert ep1["port"] != ep2["port"]

    assert {:ok, [%{"title" => "Alpha"}]} = Client.request(ep1, "windows")
    assert {:ok, [%{"title" => "Beta"}]} = Client.request(ep2, "windows")

    # Stopping the first app removes its file while keeping the second app and logs alive.
    GenServer.stop(rt1)
    wait_until(fn -> not File.exists?(ep1["file"]) end)
    assert File.exists?(ep2["file"])
    assert :gpui_inspector_log in :logger.get_handler_ids()

    Logger.info("still logging for beta")
    assert {:ok, logs} = Client.request(ep2, "logs")
    assert Enum.any?(logs, &(&1["message"] =~ "still logging for beta"))

    # Stopping the second app removes its file and uninstalls the log handler.
    GenServer.stop(rt2)
    wait_until(fn -> not File.exists?(ep2["file"]) end)
    wait_until(fn -> :gpui_inspector_log not in :logger.get_handler_ids() end)
  end

  test "mix gpui.inspect lists apps, runs passing commands with readable and --json output, and fails clearly" do
    file = unique_file("cli")
    System.put_env("GPUI_INSPECT", "1")
    System.put_env("GPUI_INSPECT_FILE", file)

    _runtime = start_demo!()
    wait_until(fn -> File.regular?(file) end)

    Mix.shell(Mix.Shell.Process)

    # list: readable and --json (token omitted from both).
    Mix.Tasks.Gpui.Inspect.run(["list"])
    list_text = collect_shell_info()
    assert list_text =~ "AlphaApp"
    refute list_text =~ File.read!(file) |> JSON.decode!() |> Map.fetch!("token")

    Mix.Tasks.Gpui.Inspect.run(["list", "--json"])
    assert {:ok, listed} = JSON.decode(collect_shell_info())
    assert Enum.any?(listed, &(&1["app"] == inspect(AlphaApp) and not Map.has_key?(&1, "token")))

    # Passing command: aria_snapshot readable vs --json.
    Mix.Tasks.Gpui.Inspect.run(["aria_snapshot", "--file", file])
    outline = collect_shell_info()
    assert outline =~ ~s(- button "Save" #save-btn)

    Mix.Tasks.Gpui.Inspect.run(["aria_snapshot", "--file", file, "--json"])
    assert {:ok, %{"snapshot" => json_outline}} = JSON.decode(collect_shell_info())
    assert json_outline =~ ~s(- button "Save" #save-btn)

    # Passing command: find.
    Mix.Tasks.Gpui.Inspect.run(["find", "Save", "--file", file])
    assert {:ok, [%{"id" => "save-btn"} | _]} = JSON.decode(collect_shell_info())

    # Failing commands raise Mix.Error (non-zero CLI exit).
    assert_raise Mix.Error, ~r/unknown command/, fn ->
      Mix.Tasks.Gpui.Inspect.run(["eval", "1+1", "--file", file])
    end

    assert_raise Mix.Error, ~r/unknown or invalid option/, fn ->
      Mix.Tasks.Gpui.Inspect.run(["windows", "--bogus"])
    end

    assert_raise Mix.Error, ~r/no running GPUI app/, fn ->
      Mix.Tasks.Gpui.Inspect.run(["windows", "--app", "NonExistentAppXYZ"])
    end

    # With --json, errors are JSON on stdout with a non-zero exit ({:shutdown, 1}).
    assert {:shutdown, 1} ==
             catch_exit(Mix.Tasks.Gpui.Inspect.run(["eval", "1+1", "--file", file, "--json"]))

    assert {:ok, %{"ok" => false, "error" => json_err}} = JSON.decode(collect_shell_info())
    assert json_err =~ "unknown command"

    assert {:shutdown, 1} ==
             catch_exit(Mix.Tasks.Gpui.Inspect.run(["windows", "--bogus", "--json"]))

    assert {:ok, %{"ok" => false, "error" => flag_err}} = JSON.decode(collect_shell_info())
    assert flag_err =~ "unknown or invalid option"

    # Reading text from stdin with `-` (one trailing newline stripped) for fill and type.
    capture_io("hunter2\n", fn ->
      Mix.Tasks.Gpui.Inspect.run(["fill", "password-input", "-", "--file", file])
    end)

    assert {:ok, %{"masked" => true, "filled" => "[masked]"}} = JSON.decode(collect_shell_info())

    capture_io("hello\n", fn ->
      Mix.Tasks.Gpui.Inspect.run(["type", "-", "--into", "title-input", "--file", file])
    end)

    assert {:ok, %{"typed" => "hello"}} = JSON.decode(collect_shell_info())

    # expect: boolean assertions decode booleans, while `text` stays a string (so `5` is "5").
    Mix.Tasks.Gpui.Inspect.run(["expect", "save-btn", "visible", "true", "--file", file])
    assert {:ok, %{"pass" => true}} = JSON.decode(collect_shell_info())
  end

  test "mix gpui.inspect expect text keeps numeric strings as text" do
    file = unique_file("expect-text")
    System.put_env("GPUI_INSPECT", "1")
    System.put_env("GPUI_INSPECT_FILE", file)

    _runtime = start_demo!(AlphaApp, [status: "5"], display_opts: [status: "5"])
    wait_until(fn -> File.regular?(file) end)

    Mix.shell(Mix.Shell.Process)
    Mix.Tasks.Gpui.Inspect.run(["expect", "status", "text", "5", "--exact", "--file", file])
    assert {:ok, %{"pass" => true, "observed" => "5"}} = JSON.decode(collect_shell_info())
  end

  @tag :capture_log
  test "type into a masked field whose display times out leaks no character in reply or logs" do
    file = unique_file("masked-timeout")

    runtime =
      start_demo!(AlphaApp, [], display_opts: [key_delay_ms: 5_500])

    {:ok, _server} = start_supervised({Server, runtime: runtime, app: AlphaApp, file: file})
    {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, before_logs} = Client.request(endpoint, "logs")
    mark = (List.last(before_logs) || %{})["seq"] || 0

    assert {:error, err} =
             Client.request(
               endpoint,
               "type",
               %{"text" => "hunter2", "into" => "password-input"},
               10_000
             )

    assert err == "the application didn't answer: :timeout"
    refute err =~ "\"h\""
    refute err =~ "hunter2"
    refute err =~ "inject_input"

    assert {:ok, after_logs} = Client.request(endpoint, "logs", %{"since" => mark})
    log_text = Enum.map_join(after_logs, "\n", & &1["message"])
    refute log_text =~ "hunter2"
    refute log_text =~ "inject_input"
  end

  @tag :capture_log
  test "logs truncates long multibyte messages on a UTF-8 boundary with a trailing ellipsis" do
    file = unique_file("long-log")
    runtime = start_demo!()
    {:ok, _server} = start_supervised({Server, runtime: runtime, app: AlphaApp, file: file})
    {:ok, endpoint} = Client.endpoint(file: file)

    assert {:ok, before_logs} = Client.request(endpoint, "logs")
    mark = (List.last(before_logs) || %{})["seq"] || 0

    long_msg = String.duplicate("🎉é", 1_500)
    assert byte_size(long_msg) > 4_096
    Logger.info(long_msg)

    assert {:ok, entries} = Client.request(endpoint, "logs", %{"since" => mark})
    entry = Enum.find(entries, &String.starts_with?(&1["message"], "🎉é"))
    assert entry != nil
    msg = entry["message"]
    assert String.valid?(msg)
    assert String.ends_with?(msg, "…")
    assert byte_size(msg) <= 4_000
    refute msg =~ ~r/^<\d+ bytes>$/
  end

  test "client only removes stale discovery files in the default directory with a token and dead pid" do
    dir = Server.directory()
    File.mkdir_p!(dir)

    dead_pid =
      case :os.type() do
        {:win32, _} -> "999999"
        _unix -> System.cmd("sh", ["-c", "echo $$"]) |> elem(0) |> String.trim()
      end

    # Closed ephemeral port guaranteed to refuse connections.
    {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, closed_port} = :inet.port(sock)
    :gen_tcp.close(sock)

    stale_default = Path.join(dir, "stale-dead-#{System.unique_integer([:positive])}.json")
    no_token = Path.join(dir, "no-token-#{System.unique_integer([:positive])}.json")
    live_pid_file = Path.join(dir, "live-pid-#{System.unique_integer([:positive])}.json")
    env_file = unique_file("env-dead")

    on_exit(fn ->
      Enum.each([stale_default, no_token, live_pid_file, env_file], &File.rm/1)
    end)

    File.write!(stale_default, JSON.encode!(%{port: closed_port, token: "abc", os_pid: dead_pid}))
    File.write!(no_token, JSON.encode!(%{port: closed_port, os_pid: dead_pid}))

    File.write!(
      live_pid_file,
      JSON.encode!(%{port: closed_port, token: "abc", os_pid: System.pid()})
    )

    File.write!(env_file, JSON.encode!(%{port: closed_port, token: "abc", os_pid: dead_pid}))

    System.put_env("GPUI_INSPECT_FILE", env_file)
    _ = Client.endpoints()

    refute File.exists?(stale_default)
    assert File.exists?(no_token)
    assert File.exists?(live_pid_file)
    assert File.exists?(env_file)
  end

  defp collect_shell_info do
    collect_shell_info([])
  end

  defp collect_shell_info(acc) do
    receive do
      {:mix_shell, :info, [line]} -> collect_shell_info([line | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end
end
