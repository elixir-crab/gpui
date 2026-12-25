defmodule GPUI.InspectorFlowTest do
  use ExUnit.Case, async: false

  require Logger

  alias GPUI.Inspector.{Client, Flow, Server}
  alias GPUI.Runtime

  defmodule FlowDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          runtime: nil,
          snapshot: nil,
          focused: nil,
          selected: false,
          no_layout: Keyword.get(opts, :no_layout, false)
        }
      end)
    end

    def attach_runtime(display, runtime), do: Agent.update(display, &%{&1 | runtime: runtime})

    @impl GPUI.Display
    def sync(display, snapshot), do: Agent.update(display, &%{&1 | snapshot: snapshot})

    @impl GPUI.Display
    def drain_events(_display), do: {:ok, []}

    @impl GPUI.Display
    def inject_event(_display, _event), do: {:ok, :ignored}

    @impl GPUI.Display
    def presentation_capabilities(_display), do: {:ok, []}

    @impl GPUI.Display
    def await_frame(_display, _window_id, _timeout), do: :ok

    @impl GPUI.Display
    def frame_token(_display, _window_id), do: {:ok, 1}

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      state = Agent.get(display, & &1)

      if state.no_layout do
        {:error, :unsupported}
      else
        [window] = state.snapshot.windows
        assigns = window.root.assigns
        elements = build_elements(assigns, state.focused)

        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 300.0,
           elements: elements
         }}
      end
    end

    defp build_elements(assigns, focused) do
      base = [
        el(1, "div", {0, 0, 400, 300}, id: "root", order: 0),
        el(2, "ui_input", {10, 10, 200, 30},
          id: "name-input",
          label: "Name",
          value: assigns.name,
          features: ["focus"],
          focused: focused == "name-input",
          order: 1
        ),
        el(3, "ui_input", {10, 50, 200, 30},
          id: "password",
          label: "Password",
          features: ["focus"],
          focused: focused == "password",
          order: 2
        ),
        el(4, "ui_button", {10, 90, 100, 30},
          id: "save-btn",
          label: "Save",
          features: ["click", "focus"],
          order: 3
        ),
        el(5, "text", {10, 130, 200, 24},
          id: "status",
          text: assigns.status,
          order: 4
        )
      ]

      if assigns.generated_id do
        base ++
          [
            el(6, "ui_button", {10, 170, 100, 30},
              id: assigns.generated_id,
              label: "Draft",
              features: ["click"],
              order: 5
            )
          ]
      else
        base
      end
    end

    defp el(index, tag, {x, y, w, h}, opts) do
      %{
        id: Keyword.get(opts, :id),
        index: index,
        tag: tag,
        order: Keyword.get(opts, :order, index),
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        features: Keyword.get(opts, :features, []),
        label: Keyword.get(opts, :label),
        text: Keyword.get(opts, :text),
        value: Keyword.get(opts, :value),
        focused: Keyword.get(opts, :focused, false)
      }
    end

    @impl GPUI.Display
    def inject_input(display, _window_id, input) do
      state = Agent.get(display, & &1)
      runtime = state.runtime
      Agent.update(display, &Map.update(&1, :inputs, [input], fn seen -> [input | seen] end))

      case input do
        %{kind: "focus", key: id} ->
          Agent.update(display, &%{&1 | focused: id, selected: false})

        %{kind: "down", x: x, y: y} ->
          handle_click(display, runtime, x, y)

        %{kind: "key", key: "secondary-a"} ->
          Agent.update(display, &%{&1 | selected: true})

        %{kind: "key", key: "enter"} ->
          Runtime.dispatch_event(runtime, %{type: :click, window_id: 1, event: "save"})

        %{kind: "key", key: char} when byte_size(char) == 1 ->
          type_char(display, runtime, char)

        %{kind: "text", key: char} ->
          type_char(display, runtime, char)

        _other ->
          :ok
      end

      :ok
    end

    defp handle_click(display, runtime, _x, y) do
      cond do
        y >= 10 and y <= 40 ->
          Agent.update(display, &%{&1 | focused: "name-input", selected: false})

        y >= 50 and y <= 80 ->
          Agent.update(display, &%{&1 | focused: "password", selected: false})

        y >= 90 and y <= 120 ->
          Runtime.dispatch_event(runtime, %{type: :click, window_id: 1, event: "save"})

        y >= 170 and y <= 200 ->
          Runtime.dispatch_event(runtime, %{type: :click, window_id: 1, event: "draft"})

        true ->
          :ok
      end
    end

    defp type_char(display, runtime, char) do
      {focused, selected} =
        Agent.get_and_update(display, fn s ->
          {{s.focused, s.selected}, %{s | selected: false}}
        end)

      assigns = GPUI.Inspector.assigns(runtime)

      case focused do
        "name-input" ->
          current = if selected, do: "", else: assigns.name

          Runtime.dispatch_event(runtime, %{
            type: :change,
            window_id: 1,
            event: "name_changed",
            value: current <> char
          })

        "password" ->
          current = if selected, do: "", else: assigns.password

          Runtime.dispatch_event(runtime, %{
            type: :change,
            window_id: 1,
            event: "pw_changed",
            value: current <> char,
            masked: true
          })

        _other ->
          :ok
      end
    end
  end

  defmodule FlowView do
    use GPUI.View

    defp el(type, attrs, children \\ []),
      do: %GPUI.Element{type: type, attrs: Map.to_list(attrs), children: children}

    @impl GPUI.View
    def render(assigns) do
      extra =
        if assigns.generated_id,
          do: [el(:ui_button, %{id: assigns.generated_id, label: "Draft", "phx-click": "draft"})],
          else: []

      el(
        :div,
        %{id: "root"},
        [
          el(:ui_input, %{
            id: "name-input",
            label: "Name",
            value: assigns.name,
            "phx-change": "name_changed"
          }),
          el(:ui_input, %{
            id: "password",
            label: "Password",
            value: assigns.password,
            masked: true,
            "phx-change": "pw_changed"
          }),
          el(:ui_button, %{id: "save-btn", label: "Save", "phx-click": "save"}),
          el(:text, %{id: "status"}, [assigns.status])
        ] ++ extra
      )
    end

    @impl GPUI.View
    def handle_event("name_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | name: value}}

    def handle_event("pw_changed", %{value: value}, assigns) do
      {:noreply, %{assigns | password: value}}
    end

    def handle_event("save", _event, assigns) do
      if assigns.log_level == :error,
        do: Logger.error("save failed in background #{assigns.password}")

      if assigns.log_level == :warning, do: Logger.warning("slow save")
      if assigns.slow_ms > 0, do: Process.sleep(assigns.slow_ms)

      status =
        cond do
          assigns.broken -> "Broken"
          assigns.password != "" -> "Saved #{assigns.name} (pw=#{byte_size(assigns.password)})"
          true -> "Saved #{assigns.name}"
        end

      {:noreply, %{assigns | status: status}}
    end

    def handle_event("draft", _event, assigns), do: {:noreply, %{assigns | status: "Drafted"}}

    def handle_event("die_now", _event, _assigns), do: exit(:boom)

    @impl GPUI.View
    def handle_info({:set, key, value}, assigns), do: {:noreply, Map.put(assigns, key, value)}
  end

  defmodule FlowApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      assigns =
        Keyword.merge(
          [
            name: "",
            password: "",
            status: "Idle",
            broken: false,
            log_level: nil,
            slow_ms: 0,
            generated_id: nil
          ],
          args
        )

      {:ok, [window("Flow Test", do: root(FlowView, assigns))]}
    end
  end

  defp start_endpoint(opts \\ []) do
    app_args = Keyword.get(opts, :args, [])
    display_opts = Keyword.get(opts, :display_opts, [])

    runtime =
      start_supervised!(
        {Runtime, app: FlowApp, args: app_args, display: FlowDisplay, display_opts: display_opts},
        id: make_ref()
      )

    display = :sys.get_state(runtime).display
    FlowDisplay.attach_runtime(display, runtime)

    file =
      Path.join(System.tmp_dir!(), "gpui-flow-ep-#{System.unique_integer([:positive])}.json")

    server_opts =
      [runtime: runtime, app: FlowApp, file: file] ++
        Keyword.take(opts, [:max_recorded_steps, :max_line_bytes])

    server = start_supervised!({Server, server_opts}, id: make_ref())
    on_exit(fn -> File.rm(file) end)
    {:ok, endpoint} = Client.endpoint(file: file)
    %{runtime: runtime, display: display, server: server, endpoint: endpoint, file: file}
  end

  defp tmp_flow_path(name) do
    dir = Path.join(System.tmp_dir!(), "gpui-flow-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    Path.join(dir, name)
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  test "recorded, ignored, and meta command lists cover Server.commands/0 completely with no overlap" do
    recorded = Flow.recorded_commands()
    ignored = Flow.ignored_commands()
    meta = Flow.meta_commands()

    all = recorded ++ ignored ++ meta
    assert length(all) == length(Enum.uniq(all))
    assert MapSet.new(all) == MapSet.new(Server.commands())
  end

  test "Flow.parse/2 validates commands, types, empty steps, and meta commands without creating atoms" do
    bad_cmd = "no_such_cmd_#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}"
    bad_arg = "no_such_arg_#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}"

    assert {:error, "f: the flow has no steps"} = Flow.parse(%{"steps" => []}, "f")
    assert {:error, "f: steps must be a non-empty list"} = Flow.parse(%{"steps" => "no"}, "f")
    assert {:error, "f: a flow is an object with a steps list"} = Flow.parse("nope", "f")

    assert {:error, msg} = Flow.parse([%{"cmd" => bad_cmd, "args" => %{}}], "f")
    assert msg =~ "step 1" and msg =~ "unknown command"
    assert_raise ArgumentError, fn -> String.to_existing_atom(bad_cmd) end

    for meta <- ~w(run_flow record_start record_stop) do
      assert {:error, msg} = Flow.parse([%{"cmd" => meta, "args" => %{}}], "f")
      assert msg =~ "step 1" and msg =~ "can't run inside a flow"
    end

    assert {:error, msg} = Flow.parse([%{"cmd" => "click", "args" => "bad"}], "f")
    assert msg =~ "step 1" and msg =~ "args must be an object"

    assert {:error, msg} = Flow.parse([%{"cmd" => "click", "args" => %{bad_arg => 1}}], "f")
    assert msg =~ "step 1" and msg =~ "unknown argument"
    assert_raise ArgumentError, fn -> String.to_existing_atom(bad_arg) end

    assert {:error, msg} =
             Flow.parse(
               [%{"cmd" => "click", "args" => %{"target" => "ok", "timeout" => "no"}}],
               "f"
             )

    assert msg =~ "step 1" and msg =~ "timeout"

    assert {:error, msg} =
             Flow.parse(
               [%{"cmd" => "click", "args" => %{"target" => "ok", "secret" => "pw"}}],
               "f"
             )

    assert msg =~ "step 1" and msg =~ "secret"

    assert {:error, msg} =
             Flow.parse(
               [
                 %{
                   "cmd" => "fill",
                   "args" => %{"target" => "pw", "text" => "x", "secret" => "pw"}
                 }
               ],
               "f"
             )

    assert msg =~ "step 1" and msg =~ "secret"
  end

  test "run_flow does not accept a file path argument" do
    %{endpoint: endpoint} = start_endpoint()

    assert {:error, msg} =
             Client.request(endpoint, "run_flow", %{"path" => "/etc/passwd", "steps" => []})

    assert msg =~ "unknown argument \"path\""
  end

  test "record round trip over real endpoint socket, write, load, replay passes, then fails when app breaks" do
    %{runtime: runtime, endpoint: endpoint} = start_endpoint()
    path = tmp_flow_path("save_profile.json")

    assert {:ok, %{"recording" => true, "name" => "save profile"}} =
             Client.request(endpoint, "record_start", %{"name" => "save profile"})

    # Second recording while one is active fails.
    assert {:error, "a recording is already in progress"} =
             Client.request(endpoint, "record_start", %{})

    # Looking commands and failed commands must not be recorded.
    assert {:ok, _} = Client.request(endpoint, "windows")
    assert {:ok, _} = Client.request(endpoint, "find", %{"query" => "Save"})
    assert {:ok, _} = Client.request(endpoint, "layout")
    assert {:ok, _} = Client.request(endpoint, "tree")
    assert {:ok, _} = Client.request(endpoint, "logs")

    assert {:error, _} =
             Client.request(endpoint, "click", %{"target" => "no-such-id", "timeout" => 50})

    # Acting and checking commands from separate client requests are recorded in finish order.
    assert {:ok, _} =
             Client.request(endpoint, "fill", %{"target" => "name-input", "text" => "Grace"})

    assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "save-btn"})

    assert {:ok, _} =
             Client.request(endpoint, "expect", %{
               "target" => "status",
               "text" => "Saved Grace",
               "exact" => true
             })

    # Replaying a flow while recording does not add the replayed steps.
    assert {:ok, %{"passed" => true}} =
             Client.request(endpoint, "run_flow", %{
               "name" => "inner",
               "steps" => [%{"cmd" => "click", "args" => %{"target" => "save-btn"}}]
             })

    assert {:ok, stopped} = Client.request(endpoint, "record_stop", %{"path" => path})
    assert stopped["name"] == "save profile"
    assert stopped["count"] == 3
    assert stopped["path"] == Path.expand(path)
    assert Enum.map(stopped["steps"], & &1["cmd"]) == ~w(fill click expect)
    assert File.exists?(path)

    # Stopping again fails cleanly.
    assert {:error, "no recording in progress"} = Client.request(endpoint, "record_stop", %{})

    # Load and replay on a fresh runtime: passes.
    assert {:ok, flow} = Flow.load(path)
    %{runtime: fresh_runtime} = start_endpoint()
    report = Flow.run(fresh_runtime, flow)
    assert report.passed == true
    assert report.executed == 3
    assert report.failed == nil
    assert report.health.checked == true

    # Break the app: replay stops at step 3 with index, cmd, args, and error.
    {:ok, _} = Runtime.send_view(runtime, 1, {:set, :broken, true})
    failed_report = Flow.run(runtime, flow)
    assert failed_report.passed == false
    assert failed_report.executed == 3

    assert %{index: 3, cmd: "expect", args: %{"target" => "status"}, error: err} =
             failed_report.failed

    assert err =~ "Saved Grace"
  end

  test "bounded recording reports limit instead of dropping quietly, and warns on generated-looking ids" do
    %{endpoint: endpoint} =
      start_endpoint(
        args: [generated_id: "draft-426aec76"],
        max_recorded_steps: 2
      )

    assert {:ok, %{"limit" => 2}} =
             Client.request(endpoint, "record_start", %{"name" => "capped"})

    assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "draft-426aec76"})
    assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "save-btn"})
    assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "save-btn"})

    assert {:ok, stopped} = Client.request(endpoint, "record_stop", %{})
    assert stopped["count"] == 2
    assert stopped["truncated"] == true
    assert Enum.any?(stopped["warnings"], &(&1 =~ "2-step limit" and &1 =~ "1 later step"))
    assert Enum.any?(stopped["warnings"], &(&1 =~ "draft-426aec76" and &1 =~ "looks generated"))
    # Target is kept as sent.
    assert hd(stopped["steps"])["args"]["target"] == "draft-426aec76"
  end

  test "recording ends when the app stops" do
    %{server: server, endpoint: endpoint} = start_endpoint()
    assert {:ok, _} = Client.request(endpoint, "record_start", %{"name" => "ephemeral"})
    :ok = GenServer.stop(server)

    %{endpoint: next_endpoint} = start_endpoint()

    assert {:error, "no recording in progress"} =
             Client.request(next_endpoint, "record_stop", %{})
  end

  test "masked inputs record secret placeholders, read GPUI_SECRET_<ID> on replay, fail before step 1 when missing, and never leak values" do
    %{endpoint: endpoint} = start_endpoint()
    path = tmp_flow_path("secret.json")

    assert Flow.secret_env_var("password") == "GPUI_SECRET_PASSWORD"
    assert Flow.secret_env_var("my-pass.1") == "GPUI_SECRET_MY_PASS_1"

    assert {:ok, _} = Client.request(endpoint, "record_start", %{"name" => "login"})

    assert {:ok, _} =
             Client.request(endpoint, "fill", %{"target" => "name-input", "text" => "Ada"})

    assert {:ok, _} =
             Client.request(endpoint, "fill", %{"target" => "password", "text" => "hunter2"})

    assert {:ok, _} = Client.request(endpoint, "type", %{"text" => "!"})
    assert {:ok, _} = Client.request(endpoint, "press", %{"key" => "a"})
    # Non-character key press on masked input is kept as-is.
    assert {:ok, _} = Client.request(endpoint, "press", %{"key" => "enter"})

    # expect value on a plain input records the value; on a masked input it fails safely without echoing.
    assert {:ok, _} =
             Client.request(endpoint, "expect", %{"target" => "name-input", "value" => "Ada"})

    assert {:error, masked_expect_err} =
             Client.request(endpoint, "expect", %{
               "target" => "password",
               "value" => "hunter2",
               "timeout" => 50
             })

    refute masked_expect_err =~ "hunter2"

    assert {:ok, stopped} = Client.request(endpoint, "record_stop", %{"path" => path})
    raw_file = File.read!(path)
    refute raw_file =~ "hunter2"
    refute inspect(stopped) =~ "hunter2"

    [fill_name, fill_pw, type_pw, press_char, press_enter, expect_name] = stopped["steps"]
    assert fill_name == %{"cmd" => "fill", "args" => %{"target" => "name-input", "text" => "Ada"}}

    assert fill_pw == %{
             "cmd" => "fill",
             "args" => %{"target" => "password", "secret" => "password"}
           }

    assert type_pw == %{"cmd" => "type", "args" => %{"secret" => "password"}}
    assert press_char == %{"cmd" => "press", "args" => %{"secret" => "password"}}
    assert press_enter == %{"cmd" => "press", "args" => %{"key" => "enter"}}

    assert [press_warning, repeat_warning] = stopped["warnings"]
    assert press_warning =~ "step 4 (press)"
    assert repeat_warning =~ ~s(masked field "password" was entered 2 times)

    assert expect_name == %{
             "cmd" => "expect",
             "args" => %{"target" => "name-input", "value" => "Ada"}
           }

    # Verify Flow.redact_step_args handles expect with non-nil value on a masked element.
    assert Flow.secret_capable?("expect", %{"target" => "password", "value" => "hunter2"})

    assert %{"target" => "password", "secret" => "password"} ==
             Flow.redact_step_args(
               "expect",
               %{"target" => "password", "value" => "hunter2"},
               "password"
             )

    # Replay with a masked press placeholder fails before step 1 even when the secret is provided.
    {:ok, full_flow} = Flow.load(path)

    assert_raise ArgumentError, ~r/step 4 \(press\).*fill step/, fn ->
      Flow.run(start_endpoint().runtime, full_flow, secrets: %{"password" => "hunter2"})
    end

    # Build a replayable flow with fill + click + expect (using GPUI_SECRET_PASSWORD).
    {:ok, flow} =
      Flow.parse(
        %{
          "name" => "secret-replay",
          "steps" => [
            %{"cmd" => "fill", "args" => %{"target" => "name-input", "text" => "Ada"}},
            %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
            %{"cmd" => "click", "args" => %{"target" => "save-btn"}},
            %{
              "cmd" => "expect",
              "args" => %{"target" => "status", "text" => "Saved Ada (pw=7)", "exact" => true}
            }
          ]
        },
        "secret-replay"
      )

    # Missing GPUI_SECRET_PASSWORD fails before step 1 executes.
    prev = System.get_env("GPUI_SECRET_PASSWORD")
    System.delete_env("GPUI_SECRET_PASSWORD")
    on_exit(fn -> restore_env("GPUI_SECRET_PASSWORD", prev) end)

    %{runtime: untouched} = start_endpoint()

    assert_raise ArgumentError, ~r/GPUI_SECRET_PASSWORD/, fn ->
      Flow.run(untouched, flow)
    end

    assert GPUI.Inspector.assigns(untouched).name == ""

    # With GPUI_SECRET_PASSWORD set, replay succeeds.
    System.put_env("GPUI_SECRET_PASSWORD", "hunter2")
    %{runtime: ok_runtime} = start_endpoint()
    assert %{passed: true, executed: 4} = Flow.run(ok_runtime, flow)

    # When the app logs an error quoting the secret during replay, findings scrub it.
    %{runtime: noisy_runtime} = start_endpoint(args: [log_level: :error])
    noisy_report = Flow.run(noisy_runtime, flow)
    assert noisy_report.passed == false
    refute inspect(noisy_report) =~ "hunter2"
    assert inspect(noisy_report) =~ "[masked]"
  end

  test "when drawn model cannot be read, recording fails closed and does not record secret text" do
    # Display returns {:error, :unsupported} for inspect_layout -> recording_masking returns :unknown.
    %{runtime: runtime} = start_endpoint(display_opts: [no_layout: true])
    assert {:unknown, nil} = GPUI.Inspector.recording_masking(runtime, "password")
    assert {:unknown, nil} = GPUI.Inspector.recording_masking(runtime, nil)
  end

  test "health fails on logged errors, reports warnings without failing, and catches step timeout" do
    {:ok, flow} =
      Flow.parse([%{"cmd" => "click", "args" => %{"target" => "save-btn"}}], "health-test")

    %{runtime: warn_rt} = start_endpoint(args: [log_level: :warning])
    warn_report = Flow.run(warn_rt, flow)
    assert warn_report.passed == true
    assert Enum.any?(warn_report.health.findings, &(&1.level == "warning"))

    %{runtime: err_rt} = start_endpoint(args: [log_level: :error])
    err_report = Flow.run(err_rt, flow)
    assert err_report.passed == false
    assert Enum.any?(err_report.health.findings, &(&1.level == "failure"))

    # Step timeout stops a slow step and fails the flow.
    %{runtime: slow_rt} = start_endpoint(args: [slow_ms: 500])
    slow_report = Flow.run(slow_rt, flow, step_timeout: 50)
    assert slow_report.passed == false
    assert slow_report.failed.error =~ "step timed out after 50ms"

    # Replacing a named runtime during a flow fails health.
    rt_name = :"gpui_flow_replaced_#{System.unique_integer([:positive])}"
    {:ok, rt1} = Runtime.start_link(app: FlowApp, display: FlowDisplay, name: rt_name)
    FlowDisplay.attach_runtime(:sys.get_state(rt1).display, rt1)

    Process.unlink(rt1)

    # Swap out the registered runtime right as the flow runs.
    replacer =
      Task.async(fn ->
        Process.sleep(10)
        GenServer.stop(rt1)
        {:ok, rt2} = Runtime.start_link(app: FlowApp, display: FlowDisplay, name: rt_name)
        FlowDisplay.attach_runtime(:sys.get_state(rt2).display, rt2)
        Process.unlink(rt2)
        rt2
      end)

    {:ok, _} = Runtime.send_view(rt1, 1, {:set, :slow_ms, 80})

    {:ok, save_flow} =
      Flow.parse([%{"cmd" => "click", "args" => %{"target" => "save-btn"}}], "replaced")

    replaced_report = Flow.run(rt_name, save_flow)
    rt2 = Task.await(replacer)
    on_exit(fn -> if Process.alive?(rt2), do: GenServer.stop(rt2) end)
    assert replaced_report.passed == false
    assert Enum.any?(replaced_report.health.findings, &(&1.level == "failure"))
  end

  test "Client.reply_timeout/2 covers run_flow durations longer than the default timeout" do
    assert Client.reply_timeout("find", %{"query" => "x"}) == 120_000
    assert Client.reply_timeout("wait_for", %{"timeout" => 180_000}) > 180_000

    steps = Enum.map(1..4, fn _ -> %{"cmd" => "click", "args" => %{"target" => "save-btn"}} end)

    assert Client.reply_timeout("run_flow", %{"steps" => steps, "step_timeout" => 60_000}) >
             240_000

    long_steps = [%{"cmd" => "wait_for", "args" => %{"query" => "x", "timeout" => 200_000}}]

    assert Client.reply_timeout("run_flow", %{"steps" => long_steps, "step_timeout" => 60_000}) >
             205_000
  end

  test "a flow that fails with the mouse button held lets go of it" do
    %{runtime: runtime, display: display} = start_endpoint()

    {:ok, flow} =
      Flow.parse(
        [
          %{"cmd" => "down", "args" => %{"target" => "save-btn"}},
          %{
            "cmd" => "expect",
            "args" => %{"target" => "status", "text" => "never", "timeout" => 50}
          }
        ],
        "held"
      )

    assert %{passed: false, failed: %{index: 2}} = Flow.run(runtime, flow)
    assert %{kind: "up", button: "left", x: -1, y: -1} = hd(Agent.get(display, & &1.inputs))
  end

  test "a second run_flow is refused while one is running" do
    %{endpoint: endpoint} = start_endpoint(args: [slow_ms: 400])
    steps = [%{"cmd" => "click", "args" => %{"target" => "save-btn"}}]
    parent = self()

    first =
      Task.async(fn ->
        send(parent, :started)
        Client.request(endpoint, "run_flow", %{"steps" => steps})
      end)

    assert_receive :started
    Process.sleep(100)

    assert {:error, "a flow is already running"} =
             Client.request(endpoint, "run_flow", %{"steps" => steps})

    assert {:ok, %{"passed" => true}} = Task.await(first)
    assert {:ok, %{"passed" => true}} = Client.request(endpoint, "run_flow", %{"steps" => steps})
  end

  test "a step that began under a stopped recording is not added to the next one" do
    %{server: server, endpoint: endpoint} = start_endpoint()
    assert {:ok, _} = Client.request(endpoint, "record_start", %{"name" => "first"})
    first = GenServer.call(server, :recording)
    assert {:ok, _} = Client.request(endpoint, "record_stop", %{})
    assert {:ok, _} = Client.request(endpoint, "record_start", %{"name" => "second"})

    :ok = GenServer.call(server, {:record_step, first, %{"cmd" => "click", "args" => %{}}})
    assert {:ok, %{"count" => 0}} = Client.request(endpoint, "record_stop", %{})
  end

  test "record_stop warns when the flow is too long for one run_flow request" do
    %{endpoint: endpoint} = start_endpoint(max_line_bytes: 1_100)
    assert {:ok, _} = Client.request(endpoint, "record_start", %{"name" => "long"})

    for _ <- 1..3,
        do: assert({:ok, _} = Client.request(endpoint, "click", %{"target" => "save-btn"}))

    assert {:ok, %{"count" => 3, "warnings" => [warning]}} =
             Client.request(endpoint, "record_stop", %{})

    assert warning =~ "too long to replay"
  end

  test "secrets are scrubbed as inspect and JSON quote them, and when a long message is cut" do
    secret = ~S(hunter2"x\y)

    for text <- ["got #{secret}", "got #{inspect(secret)}", "got #{JSON.encode!(secret)}"] do
      refute Flow.scrub_values(text, [secret]) =~ "hunter2"
    end

    assert Flow.scrub_values("a long message hunt…", ["hunter2"]) == "a long message [masked]…"
  end

  test "mix gpui.inspect run_flow fails when the flow does" do
    %{endpoint: endpoint} = start_endpoint()
    path = tmp_flow_path("failing.json")

    Flow.write!(path, %{
      name: "failing",
      steps: [
        %{cmd: "expect", args: %{target: "status", text: "never shown", timeout: 50}}
      ]
    })

    assert_raise Mix.Error, "the flow failed at step 1 (expect)", fn ->
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Gpui.Inspect.run(["run_flow", path, "--file", endpoint["file"]])
      end)
    end

    # With --json the report is the only output.
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert {:shutdown, 1} =
                 catch_exit(
                   Mix.Tasks.Gpui.Inspect.run([
                     "run_flow",
                     path,
                     "--file",
                     endpoint["file"],
                     "--json"
                   ])
                 )
      end)

    assert %{"passed" => false} = JSON.decode!(output)
  end

  test "mix gpui.inspect record_start, record_stop, and run_flow work end to end" do
    %{file: ep_file} = start_endpoint()
    flow_path = tmp_flow_path("cli.json")

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    Mix.Tasks.Gpui.Inspect.run(["record_start", "cli flow", "--file", ep_file])
    assert_received {:mix_shell, :info, [start_json]}
    assert JSON.decode!(start_json)["recording"] == true

    Mix.Tasks.Gpui.Inspect.run(["fill", "name-input", "Linus", "--file", ep_file])
    assert_received {:mix_shell, :info, [_]}
    Mix.Tasks.Gpui.Inspect.run(["click", "save-btn", "--file", ep_file])
    assert_received {:mix_shell, :info, [_]}

    Mix.Tasks.Gpui.Inspect.run(["record_stop", flow_path, "--file", ep_file])
    assert_received {:mix_shell, :info, [stop_json]}
    assert JSON.decode!(stop_json)["count"] == 2
    assert File.exists?(flow_path)

    Mix.Tasks.Gpui.Inspect.run([
      "run_flow",
      flow_path,
      "--step-timeout",
      "5000",
      "--file",
      ep_file
    ])

    assert_received {:mix_shell, :info, [run_json]}
    assert JSON.decode!(run_json)["passed"] == true
  end
end
