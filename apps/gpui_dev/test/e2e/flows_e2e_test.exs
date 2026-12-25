defmodule GPUI.DevServer.FlowsE2ETest do
  # Headless desktop E2E: launches a small GPUI app with a masked password input, records
  # fill/click/expect (using `hunter2`) over the inspector endpoint, verifies the flow
  # file contains `"secret": "password"` and never `hunter2`, then replays the recorded
  # flow via `mix gpui.smoke` in its own OS process against a fresh app instance — once
  # passing and once failing — asserting `hunter2` never appears in the flow file, stdout,
  # or JUnit output.
  use ExUnit.Case, async: false

  alias GPUI.DevServer.Launcher
  alias GPUI.Inspector.Client

  @moduletag :e2e
  @moduletag timeout: 120_000

  @repo_root Path.expand("../../../..", __DIR__)

  test "records a flow with a masked field and replays it with mix gpui.smoke without leaking hunter2" do
    suffix = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-flows-e2e-#{suffix}")
    File.mkdir_p!(tmp)

    script_file = Path.join(tmp, "app.exs")
    flow_file = Path.join(tmp, "login.json")
    pass_junit = Path.join(tmp, "pass.xml")
    fail_junit = Path.join(tmp, "fail.xml")

    File.write!(script_file, app_script("GPUI Flows E2E #{suffix}"))
    on_exit(fn -> File.rm_rf(tmp) end)
    start_supervised!(Launcher)

    # 1. Launch headless app and record fill + click + expect with a masked field.
    {:ok, %{status: :running, endpoint_file: ep_file}} =
      Launcher.launch(%{
        "command" => "mix run --no-halt #{script_file}",
        "cwd" => @repo_root,
        "env" => %{"MIX_ENV" => "e2e"},
        "headless" => true,
        "name" => "record-app",
        "timeout" => 60_000
      })

    try do
      {:ok, endpoint} = Client.endpoint(file: ep_file)

      assert {:ok, %{"recording" => true}} =
               Client.request(endpoint, "record_start", %{"name" => "login"})

      assert {:ok, _} =
               Client.request(endpoint, "fill", %{"target" => "password", "text" => "hunter2"})

      assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "submit-btn"})

      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "status",
                 "text" => "Accepted (len=7)",
                 "exact" => true
               })

      assert {:ok, stopped} =
               Client.request(endpoint, "record_stop", %{"path" => flow_file})

      refute inspect(stopped) =~ "hunter2"
    after
      _ = Launcher.stop("record-app")
    end

    flow_json = File.read!(flow_file)
    refute flow_json =~ "hunter2"
    assert flow_json =~ ~s("secret":"password") or flow_json =~ ~s("secret": "password")

    # 2. Replay passing with `mix gpui.smoke` in its own OS process against a fresh instance.
    smoke_args = [
      "gpui.smoke",
      flow_file,
      "--command",
      "mix run --no-halt #{script_file}",
      "--cwd",
      @repo_root,
      "--env",
      "MIX_ENV=e2e",
      "--headless",
      "--timeout",
      "60000"
    ]

    {pass_out, pass_status} =
      System.cmd("mix", smoke_args ++ ["--junit", pass_junit],
        cd: @repo_root,
        env: [{"MIX_ENV", "e2e"}, {"GPUI_SECRET_PASSWORD", "hunter2"}],
        stderr_to_stdout: true
      )

    assert pass_status == 0, "expected mix gpui.smoke to pass:\n#{pass_out}"
    refute pass_out =~ "hunter2"
    pass_xml = File.read!(pass_junit)
    refute pass_xml =~ "hunter2"
    assert {_doc, []} = :xmerl_scan.string(String.to_charlist(pass_xml), quiet: true)

    # 3. Replay failing (wrong password length) and verify non-zero exit + no secret leak.
    {fail_out, fail_status} =
      System.cmd("mix", smoke_args ++ ["--junit", fail_junit],
        cd: @repo_root,
        env: [{"MIX_ENV", "e2e"}, {"GPUI_SECRET_PASSWORD", "hunter2-wrong"}],
        stderr_to_stdout: true
      )

    assert fail_status != 0
    assert fail_out =~ "step 3 (expect"
    refute fail_out =~ "hunter2"
    fail_xml = File.read!(fail_junit)
    refute fail_xml =~ "hunter2"
    assert {_doc, []} = :xmerl_scan.string(String.to_charlist(fail_xml), quiet: true)
  end

  defp app_script(title) do
    """
    defmodule GPUIFlowsE2EView do
      use GPUI.View
      alias GPUI.UI

      @impl GPUI.View
      def render(assigns) do
        ~GPUI\"\"\"
        <div id="root" class="flex flex-col gap-3 p-4 bg-slate-900 text-slate-100">
          <UI.input
            id="password"
            label="Password"
            value={assigns.password}
            masked={true}
            phx-change="pw_changed"
          />
          <UI.button id="submit-btn" label="Submit" phx-click="submit" />
          <text id="status">{assigns.status}</text>
        </div>
        \"\"\"
      end

      @impl GPUI.View
      def handle_event("pw_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | password: value}}

      def handle_event("submit", _event, assigns) do
        {:noreply, %{assigns | status: "Accepted (len=" <> Integer.to_string(byte_size(assigns.password)) <> ")"}}
      end
    end

    defmodule GPUIFlowsE2EApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args) do
        {:ok,
         [
           window #{inspect(title)} do
             size(360, 240)
             root(GPUIFlowsE2EView, password: "", status: "Waiting")
           end
         ]}
      end
    end

    {:ok, _runtime} =
      GPUI.Runtime.start_link(
        app: GPUIFlowsE2EApp,
        display: GPUI.Display.Native,
        display_opts: [headless: true],
        name: nil
      )

    Process.sleep(:infinity)
    """
  end
end
