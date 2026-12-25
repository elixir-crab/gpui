defmodule GPUI.DevServer.SmokeIntegrationTest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector.Flow
  alias Mix.Tasks.Gpui.Smoke, as: SmokeTask

  @fake_app Path.expand("../support/fake_app.exs", __DIR__)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    :ok
  end

  defp write_flow!(dir, filename, name, steps) do
    path = Path.join(dir, filename)
    Flow.write!(path, %{"name" => name, "steps" => steps})
    path
  end

  defp drain_shell do
    receive do
      {:mix_shell, _kind, [msg]} -> [msg | drain_shell()]
    after
      0 -> []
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

  @tag :tmp_dir
  test "runs multiple flows in name order on one shared app instance, writes JUnit, and stops the app",
       %{tmp_dir: tmp} do
    order_file = Path.join(tmp, "order.log")
    junit = Path.join(tmp, "junit.xml")
    flows_dir = Path.join(tmp, "flows")

    write_flow!(flows_dir, "z_first.json", "beta", [
      %{"cmd" => "click", "args" => %{"target" => "fake-warn"}}
    ])

    write_flow!(flows_dir, "a_second.json", "alpha", [
      %{"cmd" => "click", "args" => %{"target" => "ok"}}
    ])

    SmokeTask.run([
      flows_dir,
      "--command",
      "elixir #{@fake_app}",
      "--env",
      "FAKE_APP_ORDER_FILE=#{order_file}",
      "--timeout",
      "30000",
      "--junit",
      junit
    ])

    output = Enum.join(drain_shell(), "\n")
    assert output =~ "All 2 flow(s) passed."
    assert output =~ "warning:"

    entries =
      order_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, ":", parts: 2))

    # Same OS pid for every flow, executed in name order (alpha before beta).
    assert [[pid1, "alpha"], [pid2, "beta"]] = entries
    assert pid1 == pid2
    refute os_process_alive?(pid1)

    xml = File.read!(junit)
    assert {doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    assert elem(doc, 0) == :xmlElement
    assert xml =~ ~s(tests="2" failures="0" errors="0" skipped="0")
  end

  @tag :tmp_dir
  test "failing flow writes valid JUnit, stops the app, respects --fail-fast, and raises",
       %{tmp_dir: tmp} do
    order_file = Path.join(tmp, "order.log")
    junit = Path.join(tmp, "junit.xml")
    flows_dir = Path.join(tmp, "flows")

    write_flow!(flows_dir, "01.json", "01-fail", [
      %{"cmd" => "click", "args" => %{"target" => "fake-fail"}}
    ])

    write_flow!(flows_dir, "02.json", "02-skip", [
      %{"cmd" => "click", "args" => %{"target" => "ok"}}
    ])

    assert_raise Mix.Error, ~r/gpui\.smoke failed/, fn ->
      SmokeTask.run([
        flows_dir,
        "--command",
        "elixir #{@fake_app}",
        "--env",
        "FAKE_APP_ORDER_FILE=#{order_file}",
        "--timeout",
        "30000",
        "--junit",
        junit,
        "--fail-fast"
      ])
    end

    [[pid, "01-fail"]] =
      order_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, ":", parts: 2))

    refute os_process_alive?(pid)

    xml = File.read!(junit)
    assert {_doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    assert xml =~ ~s(tests="2" failures="1" errors="0" skipped="1")
    assert xml =~ "<skipped"
  end

  @tag :tmp_dir
  test "when the app dies mid-run, remaining flows fail immediately with the exit reason",
       %{tmp_dir: tmp} do
    junit = Path.join(tmp, "junit.xml")
    flows_dir = Path.join(tmp, "flows")

    write_flow!(flows_dir, "01.json", "01-crash", [
      %{"cmd" => "click", "args" => %{"target" => "fake-crash"}}
    ])

    write_flow!(flows_dir, "02.json", "02-after", [
      %{"cmd" => "click", "args" => %{"target" => "ok"}}
    ])

    write_flow!(flows_dir, "03.json", "03-after", [
      %{"cmd" => "click", "args" => %{"target" => "ok"}}
    ])

    started = System.monotonic_time(:millisecond)

    err =
      assert_raise Mix.Error, fn ->
        SmokeTask.run([
          flows_dir,
          "--command",
          "elixir #{@fake_app}",
          "--timeout",
          "30000",
          "--step-timeout",
          "10000",
          "--junit",
          junit
        ])
      end

    elapsed = System.monotonic_time(:millisecond) - started
    assert err.message =~ "02-after: the app exited (exit status 3)"
    assert err.message =~ "03-after: the app exited (exit status 3)"
    # Remaining flows failed immediately, not after waiting for timeouts.
    assert elapsed < 10_000

    xml = File.read!(junit)
    assert {_doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    assert xml =~ ~s(tests="3" failures="3" errors="0" skipped="0")
  end
end
