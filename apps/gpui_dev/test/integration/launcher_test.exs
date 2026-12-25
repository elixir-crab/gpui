defmodule GPUI.DevServer.LauncherTest do
  use GPUI.TestSupport.DevServer.Case, async: false

  alias GPUI.DevServer.{Apps, Launcher, Tools}
  alias GPUI.DevServer.Launcher.App
  alias GPUI.Inspector.Client

  @fake_app Path.expand("../support/fake_app.exs", __DIR__)

  defp await_line(handle, line, since \\ 0, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_line(handle, line, since, deadline)
  end

  defp do_await_line(handle, line, since, deadline) do
    {:ok, %{lines: lines}} = Launcher.output(handle, since, 10_000)

    cond do
      line in lines ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "timed out waiting for #{inspect(line)} in output of #{handle}; saw #{inspect(lines)}"
        )

      true ->
        Process.sleep(25)
        do_await_line(handle, line, since, deadline)
    end
  end

  defp pgid(os_pid) do
    {out, 0} = System.cmd("ps", ["-o", "pgid=", "-p", to_string(os_pid)])
    String.trim(out)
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

  defp launch!(spec) do
    assert {:ok, info} = Launcher.launch(Map.put_new(spec, "timeout", 30_000))
    on_exit(fn -> File.rm(info.endpoint_file) end)
    info
  end

  test "launches an app with inspection on, drives it, returns output fields only, and stops it" do
    info = launch!(%{"command" => "elixir #{@fake_app}", "name" => "fake"})

    assert info.handle == "fake"
    assert info.status == :running
    assert info.app == "FakeLaunchedApp"

    assert {:ok, endpoint} = Apps.endpoint("fake")
    assert {:ok, %{"hello" => "there"}} = Client.request(endpoint, "echo", %{"hello" => "there"})
    assert Enum.any?(Apps.list(), &(&1.handle == "fake" and &1.launched))

    await_line("fake", "fake app ready")

    assert {:ok, %{status: :stopped}} = Launcher.stop("fake")
    assert {:ok, output} = Launcher.output("fake")
    assert Map.keys(output) |> Enum.sort() == [:exit_status, :lines, :next, :status]
    assert "fake app stopping" in output.lines
    refute File.exists?(info.endpoint_file)
    assert {:error, message} = Apps.endpoint("fake")
    assert message =~ "stopped"
  end

  # A `kill` that records what it is asked and refuses what could reach beyond the app it
  # was meant for: a negative operand before `--` (Ubuntu 24.04's procps 4.0.4 reads
  # `-TERM -1443247` as kill(-1), every process the user owns: on CI the runner itself),
  # or this VM's own group.
  defp recording_kill(dir) do
    log = Path.join(dir, "kill.log")
    shim = Path.join(dir, "kill")

    File.write!(shim, """
    #!/bin/sh
    log="${0%/*}/kill.log"
    printf '%s\\n' "$*" >> "$log"
    after=
    for arg in "$@"; do
      case "$arg" in
        --) after=1 ;;
        -#{pgid(System.pid())}) echo refused >> "$log"; exit 1 ;;
        -[0-9]*) [ -n "$after" ] || { echo refused >> "$log"; exit 1; } ;;
      esac
    done
    exec #{System.find_executable("kill")} "$@"
    """)

    File.chmod!(shim, 0o755)
    {dir, log}
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp record_kills_in_this_vm(dir) do
    {bin, log} = recording_kill(dir)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
    log
  end

  @tag :tmp_dir
  @tag skip: match?({:win32, _}, :os.type()) && "process groups are Unix-only"
  test "stopping an app never signals the server, even when the app signals its own group",
       %{tmp_dir: tmp} do
    {bin, log} = recording_kill(tmp)

    info =
      launch!(%{
        "command" => "elixir #{@fake_app}",
        "name" => "group",
        "env" => %{
          "FAKE_APP_SIGNAL_GROUP" => "1",
          "FAKE_APP_SERVER_PGID" => pgid(System.pid()),
          "PATH" => bin <> ":" <> System.get_env("PATH")
        }
      })

    app_group = pgid(info.os_pid)
    refute app_group == pgid(System.pid())
    assert {:ok, %{status: :stopped}} = Launcher.stop("group")
    assert {:ok, %{lines: lines}} = Launcher.output("group")
    assert "fake app stopping" in lines
    assert calls(log) == ["-s TERM -- -#{app_group}"]
  end

  test "host tools act on the most recent live app when no app is given" do
    assert {:error, "no app has been launched" <> _} = Tools.call("output", %{})

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "older"})
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "newer"})
    await_line("newer", "fake app ready")

    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "newer", "status" => "stopped"} = JSON.decode!(text)

    # The newest one stopped, so the default is the newest app still running.
    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "older", "status" => "stopped"} = JSON.decode!(text)

    # Nothing runs any more: the default is the newest app, whatever its state.
    assert {:ok, [%{"text" => text}]} = Tools.call("output", %{})
    assert "fake app ready" in JSON.decode!(text)["lines"]
    assert {:ok, %{lines: lines}} = Launcher.output("newer")
    assert JSON.decode!(text)["lines"] == lines
  end

  test "restart runs the same command again" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "again"})
    {:ok, %{next: mark}} = Launcher.output("again")

    assert {:ok, %{status: :running}} = Launcher.restart("again", 30_000)
    await_line("again", "fake app booting", mark)
    assert {:ok, %{lines: lines}} = Launcher.output("again", mark)
    assert Enum.any?(lines, &(&1 =~ "restarting"))

    Launcher.stop("again")
  end

  test "headless runs the app with GPUI_HEADLESS=1, and restart keeps it" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "hidden", "headless" => true})
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    assert {:ok, %{status: :running}} = Launcher.restart("hidden", 30_000)
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    Launcher.stop("hidden")

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "shown"})
    assert {:ok, endpoint} = Apps.endpoint("shown")

    assert {:ok, %{"value" => nil}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    Launcher.stop("shown")

    assert {:error, "headless must be true or false"} =
             Launcher.launch(%{"command" => "elixir #{@fake_app}", "headless" => "yes"})
  end

  test "launched apps do not inherit GPUI_DEV_TOKEN or GPUI_DEV_SERVER_FILE unless explicit env sets them" do
    prev_token = System.get_env("GPUI_DEV_TOKEN")
    prev_file = System.get_env("GPUI_DEV_SERVER_FILE")
    System.put_env("GPUI_DEV_TOKEN", "inherited-secret")
    System.put_env("GPUI_DEV_SERVER_FILE", "/tmp/inherited-server.json")

    on_exit(fn ->
      restore_env("GPUI_DEV_TOKEN", prev_token)
      restore_env("GPUI_DEV_SERVER_FILE", prev_file)
    end)

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "stripped"})
    assert {:ok, endpoint} = Apps.endpoint("stripped")

    assert {:ok, %{"value" => nil}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_DEV_TOKEN"})

    assert {:ok, %{"value" => nil}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_DEV_SERVER_FILE"})

    Launcher.stop("stripped")

    launch!(%{
      "command" => "elixir #{@fake_app}",
      "name" => "explicit",
      "env" => %{
        "GPUI_DEV_TOKEN" => "explicit-tok",
        "GPUI_DEV_SERVER_FILE" => "/tmp/explicit.json"
      }
    })

    assert {:ok, endpoint} = Apps.endpoint("explicit")

    assert {:ok, %{"value" => "explicit-tok"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_DEV_TOKEN"})

    assert {:ok, %{"value" => "/tmp/explicit.json"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_DEV_SERVER_FILE"})

    Launcher.stop("explicit")
  end

  test "default handles count up" do
    a = launch!(%{"command" => "elixir #{@fake_app}"})
    b = launch!(%{"command" => "elixir #{@fake_app}"})
    assert a.handle != b.handle
    assert a.handle =~ ~r/^app-\d+$/
    Launcher.stop(a.handle)
    Launcher.stop(b.handle)
  end

  test "an app that exits before it can be driven reports its exact exit status and output" do
    command = ["elixir", "-e", "IO.puts(\"boom: missing config\"); System.halt(7)"]

    assert {:error, message} =
             Launcher.launch(%{"command" => command, "name" => "exit7", "timeout" => 30_000})

    assert message =~ "exited with status 7"
    assert message =~ "boom: missing config"
    assert {:ok, %{exit_status: 7, status: :exited}} = Launcher.info("exit7")
    assert {:ok, %{exit_status: 7, status: :exited}} = Launcher.output("exit7")
  end

  test "no shell interprets the command string" do
    # Shell metacharacters are passed literally as argv, never expanded by sh.
    command = ~s|elixir -e "IO.inspect(System.argv()); System.halt(2)" -- "$(echo nope)" ";id"|

    assert {:error, message} = Launcher.launch(%{"command" => command, "timeout" => 30_000})
    assert message =~ ~s|["$(echo nope)", ";id"]|
  end

  test "a launch that exits while a copy of the app runs names that copy" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt"],
               "name" => "handed-off",
               "timeout" => 30_000
             })

    assert message =~
             "endpoint #{running.endpoint_file} belongs to pid #{running.os_pid} " <>
               "(FakeLaunchedApp), which is still running"

    assert {:ok, %{handoff: %{os_pid: os_pid}}} = Launcher.info("handed-off")
    assert to_string(os_pid) == to_string(running.os_pid)
    assert {:error, reason} = Apps.endpoint("handed-off")
    assert reason =~ "belongs to pid #{running.os_pid}"
    Launcher.stop("running-copy")
  end

  test "a launch that crashes while a copy of the app runs is reported as a crash" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt(3)"],
               "name" => "crashed",
               "timeout" => 30_000
             })

    assert message =~ "crashed exited with status 3"
    refute message =~ "belongs to pid #{running.os_pid}"
    assert {:ok, %{handoff: nil}} = Launcher.info("crashed")
    Launcher.stop("running-copy")
  end

  @tag :tmp_dir
  test "stop works during startup before an endpoint opens, delivering TERM to the app itself",
       %{tmp_dir: tmp} do
    script = """
    trap 'echo app-got-term; exit 0' TERM
    echo "starting-pid=$$"
    while true; do sleep 1; done
    """

    assert {:ok, %{status: :starting, handle: handle, os_pid: wrapper_pid}} =
             Launcher.launch(%{
               "command" => ["sh", "-c", script],
               "name" => "starting-stop",
               "timeout" => 200
             })

    app_pid = await_prefixed_line!(handle, "starting-pid=")
    assert is_binary(app_pid) and app_pid != ""
    unix? = not match?({:win32, _}, :os.type())
    log = if unix?, do: record_kills_in_this_vm(tmp)

    assert {:ok, %{status: :stopped}} = Launcher.stop(handle)
    if unix?, do: assert(calls(log) == ["-s TERM -- #{wrapper_pid}"])

    {:ok, %{lines: after_lines}} = Launcher.output(handle)
    assert "app-got-term" in after_lines
    refute os_process_alive?(app_pid)
  end

  @tag skip: match?({:win32, _}, :os.type()) && "POSIX signals are Unix-only"
  test "an app that ignores TERM is killed after 5 s on stop" do
    script = ~S[trap '' TERM; echo "stubborn-pid=$$"; exec sleep 30]

    assert {:ok, %{status: :starting, handle: handle}} =
             Launcher.launch(%{
               "command" => ["sh", "-c", script],
               "name" => "stubborn",
               "timeout" => 200
             })

    app_pid = await_prefixed_line!(handle, "stubborn-pid=")
    assert os_process_alive?(app_pid)

    assert {:ok, %{status: :stopped, exit_status: 137}} = Launcher.stop(handle)
    refute os_process_alive?(app_pid)
  end

  test "output pages forward, bounds lines and line length, preserves multi-byte UTF-8, and sanitizes invalid bytes" do
    script = "for i <- 1..5, do: IO.puts(\"line \#{i}\"); Process.sleep(:infinity)"

    {:ok, %{handle: handle}} =
      Launcher.launch(%{"command" => ["elixir", "-e", script], "timeout" => 0})

    await_line(handle, "line 5")

    assert {:ok, %{lines: ["line 1", "line 2"], next: next}} = Launcher.output(handle, 0, 2)
    assert {:ok, %{lines: ["line 3", "line 4", "line 5"]}} = Launcher.output(handle, next, 10)
    Launcher.stop(handle)

    # Multi-byte UTF-8 straddling the 16,384-byte line cap, a long line with no newline,
    # and invalid UTF-8 bytes must all stay valid JSON without splitting UTF-8 characters.
    utf8_script = """
    :io.setopts(:standard_io, encoding: :latin1)
    IO.binwrite(String.duplicate("a", 16_383) <> "😀" <> "tail\\n")
    IO.binwrite(<<0xFF, 0xFE, "ok", "\\n">>)
    IO.binwrite(String.duplicate("z", 40_000) <> "\\n")
    System.stop(1)
    """

    assert {:error, _exited} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", utf8_script],
               "name" => "utf8-cap",
               "timeout" => 30_000
             })

    assert {:ok, output} = Launcher.output("utf8-cap", 0, 50)
    assert is_binary(JSON.encode!(output))
    assert Enum.all?(output.lines, &(byte_size(&1) <= App.max_line_bytes() * 3))
    assert String.duplicate("a", 16_383) in output.lines
    assert "😀tail" in output.lines
    assert "\uFFFD\uFFFDok" in output.lines
    # A 40,000-byte line is split into chunks of at most 16,384 bytes.
    z_lines = Enum.filter(output.lines, &String.starts_with?(&1, "z"))
    assert Enum.map(z_lines, &byte_size/1) == [16_384, 16_384, 7_232]

    # Even with no newline ever, partial flushes once it reaches 16,384 bytes.
    no_nl =
      ~S[:io.setopts(:standard_io, encoding: :latin1); IO.binwrite(String.duplicate("q", 35_000)); Process.sleep(:infinity)]

    assert {:ok, %{handle: no_nl_handle}} =
             Launcher.launch(%{"command" => ["elixir", "-e", no_nl], "timeout" => 0})

    await_line(no_nl_handle, String.duplicate("q", 16_384))
    assert {:ok, %{lines: q_lines}} = Launcher.output(no_nl_handle, 0, 10)
    assert Enum.count(q_lines, &(&1 == String.duplicate("q", 16_384))) == 2
    Launcher.stop(no_nl_handle)

    # Total line history is bounded to App.max_lines().
    total = App.max_lines() + 100
    flood = "for i <- 1..#{total}, do: IO.puts(\"flood \#{i}\"); System.halt(1)"

    assert {:error, _exited} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", flood],
               "name" => "flood",
               "timeout" => 30_000
             })

    assert {:ok, %{lines: lines}} = Launcher.output("flood", 0, total + 10)
    assert length(lines) == App.max_lines()
    refute "flood 1" in lines
    assert "flood #{total}" in lines
  end

  test "bad launch specs and output options are errors" do
    assert {:error, "command not found: no-such-gpui-command"} =
             Launcher.launch(%{"command" => "no-such-gpui-command"})

    assert {:error, "cwd: no such directory: " <> _} =
             Launcher.launch(%{"command" => "elixir", "cwd" => "/no/such/dir"})

    assert {:error, "timeout must be a non-negative integer"} =
             Launcher.launch(%{"command" => "elixir", "timeout" => -1})

    assert {:error, "limit must be a positive integer"} = Launcher.output("any", nil, 0)
    assert {:error, "since must be a non-negative integer"} = Launcher.output("any", -1, 10)
    assert {:error, _} = Launcher.stop("never-launched")
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  defp await_prefixed_line!(handle, prefix, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_prefixed_line!(handle, prefix, deadline)
  end

  defp do_await_prefixed_line!(handle, prefix, deadline) do
    {:ok, %{lines: lines}} = Launcher.output(handle)

    case Enum.find_value(lines, fn line ->
           if String.starts_with?(line, prefix), do: String.replace_prefix(line, prefix, "")
         end) do
      value when is_binary(value) ->
        String.trim(value)

      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for #{inspect(prefix)} in #{inspect(lines)}")
        else
          Process.sleep(25)
          do_await_prefixed_line!(handle, prefix, deadline)
        end
    end
  end
end
