defmodule GPUI.Dev.LongNamesTest do
  use ExUnit.Case, async: false

  alias GPUI.Dev.{PowerShell, Reload}

  setup context do
    case Map.fetch(context, :tmp_dir) do
      {:ok, tmp} -> on_exit(fn -> File.rm_rf!(tmp) end)
      :error -> :ok
    end
  end

  test "each path gets the long name on its line; one without keeps no entry" do
    paths = ["C:/Users/RUNNER~1/a.exs", "C:/Users/RUNNER~1/gone.exs", "C:/PROGRA~1/b.exs"]
    output = "C:\\Users\\runneradmin\\a.exs\r\n\r\nC:\\Program Files\\b.exs\r\n"

    assert Reload.long_names(paths, output) == %{
             "C:/Users/RUNNER~1/a.exs" => Path.expand("C:\\Users\\runneradmin\\a.exs"),
             "C:/PROGRA~1/b.exs" => Path.expand("C:\\Program Files\\b.exs")
           }
  end

  test "a missing long name on the first line does not shift later paths" do
    paths = ["C:/Users/RUNNER~1/gone.exs", "C:/PROGRA~1/b.exs"]
    output = "\r\nC:\\Program Files\\b.exs\r\n"

    assert Reload.long_names(paths, output) == %{
             "C:/PROGRA~1/b.exs" => Path.expand("C:\\Program Files\\b.exs")
           }
  end

  test "output cut short names only the paths it reached" do
    assert Reload.long_names(["C:/A~1/x", "C:/B~1/y"], "C:\\Alpha\\x\n") ==
             %{"C:/A~1/x" => Path.expand("C:\\Alpha\\x")}

    assert Reload.long_names(["C:/A~1/x", "C:/B~1/y"], "C:\\Alpha\\x") ==
             %{"C:/A~1/x" => Path.expand("C:\\Alpha\\x")}

    assert Reload.long_names(["C:/A~1/x"], "") == %{}
  end

  test "preserves Unicode whitespace in literal resolved filenames" do
    path = "C:/A~1/file.exs\u00A0"
    long = "C:\\Alpha\\file.exs\u00A0"

    assert Reload.long_names([path], long <> "\r\n") == %{path => Path.expand(long)}
  end

  test "strips a leading UTF-8 BOM without shifting alignment" do
    paths = ["C:/A~1/x", "C:/B~1/y"]
    output = "\uFEFFC:\\Alpha\\x\r\nC:\\Beta\\y\r\n"

    assert Reload.long_names(paths, output) == %{
             "C:/A~1/x" => Path.expand("C:\\Alpha\\x"),
             "C:/B~1/y" => Path.expand("C:\\Beta\\y")
           }
  end

  @tag :tmp_dir
  @tag skip: not match?({:win32, _}, :os.type()) && "PowerShell runs on Windows"
  test "a PowerShell run that outlives its time is ended, and is an error", %{tmp_dir: tmp} do
    pid_file = Path.join(tmp, "pid")

    script = """
    $childScript = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 30'))
    $child = Start-Process -FilePath "$PSHOME/powershell.exe" -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $childScript) -PassThru -WindowStyle Hidden
    @($PID, $child.Id) | Set-Content -LiteralPath $env:GPUI_PID_FILE
    Start-Sleep -Seconds 30
    """

    started = System.monotonic_time(:millisecond)
    assert PowerShell.run(script, [{"GPUI_PID_FILE", pid_file}], 5_000) == :error
    assert System.monotonic_time(:millisecond) - started < 7_000

    os_pids = pid_file |> File.read!() |> String.split()
    assert length(os_pids) == 2
    {tasks, 0} = System.cmd("tasklist", ["/FO", "CSV", "/NH"])

    for os_pid <- os_pids do
      refute tasks =~ ~s("#{os_pid}")
    end
  end

  @tag :tmp_dir
  @tag skip: not match?({:win32, _}, :os.type()) && "PowerShell runs on Windows"
  test "a stalled termination command cannot hold the caller or its ports open", %{tmp_dir: tmp} do
    powershell = System.find_executable("powershell")
    taskkill = System.find_executable("taskkill")
    original_path = System.fetch_env!("PATH")
    fixture = Path.expand(Path.join(tmp, "taskkill.exe"))
    target_pid_file = Path.expand(Path.join(tmp, "target-pid"))
    killer_pid_file = Path.expand(Path.join(tmp, "killer-pid"))

    # A real child executable that stalls instead of terminating its target.
    script = """
    $ErrorActionPreference = 'Stop'
    Add-Type -TypeDefinition @'
    public class SlowTaskKill {
      public static void Main(string[] args) {
        System.IO.File.WriteAllText(System.Environment.GetEnvironmentVariable("GPUI_TARGET_PID"), args[args.Length - 1]);
        System.IO.File.WriteAllText(System.Environment.GetEnvironmentVariable("GPUI_KILLER_PID"), System.Diagnostics.Process.GetCurrentProcess().Id.ToString());
        System.Threading.Thread.Sleep(30000);
      }
    }
    '@ -OutputType ConsoleApplication -OutputAssembly $env:GPUI_SLOW_KILLER
    """

    encoded = script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()

    {_output, 0} =
      System.cmd(powershell, ["-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
        env: [{"GPUI_SLOW_KILLER", fixture}],
        stderr_to_stdout: true
      )

    on_exit(fn ->
      System.put_env("PATH", original_path)

      for file <- [target_pid_file, killer_pid_file] do
        case File.read(file) do
          {:ok, pid} ->
            System.cmd(taskkill, ["/F", "/T", "/PID", String.trim(pid)], stderr_to_stdout: true)

          {:error, :enoent} ->
            :ok
        end
      end
    end)

    System.put_env("PATH", Path.dirname(fixture) <> ";" <> original_path)
    started = System.monotonic_time(:millisecond)

    assert PowerShell.run(
             "Start-Sleep -Seconds 30",
             [{"GPUI_TARGET_PID", target_pid_file}, {"GPUI_KILLER_PID", killer_pid_file}],
             300
           ) == :error

    assert System.monotonic_time(:millisecond) - started < 3_000
    assert File.regular?(target_pid_file)
    assert File.regular?(killer_pid_file)
    refute Enum.any?(Port.list(), &(Port.info(&1, :connected) == {:connected, self()}))
  end

  @tag skip: not match?({:win32, _}, :os.type()) && "PowerShell runs on Windows"
  test "PowerShell output, UTF-8 handling, and failing exit" do
    assert {:ok, "a\r\nb\r\n"} =
             PowerShell.run("Write-Output a; Write-Output $env:GPUI_X", [{"GPUI_X", "b"}], 10_000)

    assert {:ok, "café ζ\r\n"} =
             PowerShell.run(
               "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); Write-Output \"café $env:GPUI_X\"",
               [{"GPUI_X", "ζ"}],
               10_000
             )

    assert PowerShell.run("exit 3", [], 10_000) == :error

    invalid_utf8_script =
      "$s = [Console]::OpenStandardOutput(); $s.Write([byte[]]@(0xFF, 0xFE), 0, 2); $s.Flush()"

    assert PowerShell.run(invalid_utf8_script, [], 10_000) == :error
  end
end
