defmodule GPUI.Native.InspectorHeadlessE2ETest do
  # Runs a real headless GPUI app in a fresh BEAM process with `GPUI_HEADLESS=1` and
  # `GPUI_INSPECT=1` so the singleton native GPUI host starts cold in headless mode
  # regardless of any windowed E2E tests that ran earlier in this VM.
  use ExUnit.Case, async: false

  alias GPUI.Inspector.{Client, PNG}

  @moduletag :e2e
  @moduletag timeout: 120_000

  @repo_root Path.expand("../../../../../..", __DIR__)
  @linux match?({:unix, :linux}, :os.type())
  @macos match?({:unix, :darwin}, :os.type())

  test "headless app works through the inspector without showing a window or taking focus" do
    suffix = System.unique_integer([:positive])
    title = "GPUI Headless E2E #{suffix}"

    endpoint_file =
      Path.join(System.tmp_dir!(), "gpui-headless-e2e-#{suffix}.json")

    script_file =
      Path.join(System.tmp_dir!(), "gpui-headless-e2e-#{suffix}.exs")

    shot_file =
      Path.join(System.tmp_dir!(), "gpui-headless-e2e-#{suffix}.png")

    on_exit(fn ->
      _ = File.rm(endpoint_file)
      _ = File.rm(script_file)
      _ = File.rm(shot_file)
    end)

    File.write!(script_file, child_app_script(title))

    refute window_visible?(title, nil)

    port = start_headless_child!(script_file, endpoint_file)

    try do
      endpoint = await_endpoint!(endpoint_file, port, 30_000)
      child_pid = String.to_integer(endpoint["os_pid"])

      # Before acting: window is absent from the OS visible list and the app is not frontmost.
      refute window_visible?(title, child_pid)
      if @macos, do: refute(macos_frontmost_pid!() == child_pid)

      assert {:ok, %{"headless" => true, "layout" => true, "input" => true}} =
               Client.request(endpoint, "capabilities")

      # Find, focus (phx-focus), type, click, blur (phx-blur), and assert through the inspector.
      assert {:ok, [%{"id" => "note-input"}]} =
               Client.request(endpoint, "find", %{"query" => %{"test_id" => "note-input"}})

      assert {:ok, _} = Client.request(endpoint, "focus", %{"target" => "note-input"})

      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "focus-log",
                 "text" => "focused",
                 "exact" => true
               })

      assert {:ok, %{"typed" => "Headless 42"}} =
               Client.request(endpoint, "type", %{
                 "into" => "note-input",
                 "text" => "Headless 42"
               })

      # During interaction: still no visible OS window, and not frontmost.
      refute window_visible?(title, child_pid)
      if @macos, do: refute(macos_frontmost_pid!() == child_pid)

      assert {:ok, %{"effect" => %{"handled" => handled}}} =
               Client.request(endpoint, "click", %{"target" => "save-btn"})

      assert handled >= 1

      assert {:ok, %{"pass" => true, "observed" => "Saved: Headless 42"}} =
               Client.request(endpoint, "expect", %{
                 "target" => "status",
                 "text" => "Saved: Headless 42",
                 "exact" => true
               })

      assert {:ok, _} = Client.request(endpoint, "blur", %{})

      assert {:ok, %{"pass" => true, "observed" => "focused,blurred"}} =
               Client.request(endpoint, "expect", %{
                 "target" => "focus-log",
                 "text" => "focused,blurred",
                 "exact" => true
               })

      # A click nothing handles says so, without claiming a redraw.
      assert {:ok,
              %{
                "effect" => %{
                  "handled" => 0,
                  "redrawn" => nil,
                  "verdict" => "no app event; headless" <> _
                }
              }} = Client.request(endpoint, "click", %{"target" => "inert-box"})

      # Removing a focused field from the tree sends one phx-blur using the binding it had.
      assert {:ok, _} = Client.request(endpoint, "focus", %{"target" => "temp-input"})

      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "temp-focus-log",
                 "text" => "focused",
                 "exact" => true
               })

      assert {:ok, _} =
               Client.request(endpoint, "press", %{
                 "target" => "temp-input",
                 "key" => "enter"
               })

      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "temp-focus-log",
                 "text" => "focused,blurred",
                 "exact" => true
               })

      # Confirm blur was sent once and not repeated on subsequent reads.
      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "temp-focus-log",
                 "text" => "focused,blurred",
                 "exact" => true
               })

      # Starting a windowed runtime after a headless host returns headless_host_mismatch.
      assert {:ok, _} = Client.request(endpoint, "click", %{"target" => "try-windowed-btn"})

      assert {:ok, %{"pass" => true}} =
               Client.request(endpoint, "expect", %{
                 "target" => "windowed-error",
                 "text" => "headless_host_mismatch"
               })

      # Screenshot: works on macOS and Windows, returns a clear Linux error on Linux.
      if @linux do
        assert {:error, message} =
                 Client.request(endpoint, "screenshot", %{"path" => shot_file})

        assert message =~ "Linux"
      else
        assert {:ok, %{"path" => ^shot_file, "width" => w, "height" => h, "scale" => scale}} =
                 Client.request(endpoint, "screenshot", %{
                   "path" => shot_file,
                   "target" => "swatch"
                 })

        assert {w, h} == {round(60 * scale), round(40 * scale)}
        image = shot_file |> File.read!() |> PNG.decode!()
        assert_color(image, {30, 20}, scale, {0, 0, 255})
      end

      # Still hidden and non-disruptive right before shutdown.
      refute window_visible?(title, child_pid)
      if @macos, do: refute(macos_frontmost_pid!() == child_pid)
    after
      stop_child(port)
    end

    refute window_visible?(title, nil)
  end

  defp child_app_script(title) do
    """
    defmodule GPUIHeadlessE2EView do
      use GPUI.View

      alias GPUI.UI

      @impl GPUI.View
      def render(assigns) do
        swatch_class =
          case assigns.swatch do
            :blue -> "shrink-0 w-[60px] h-[40px] bg-[#0000ff]"
            :red -> "shrink-0 w-[60px] h-[40px] bg-[#ff0000]"
          end

        temp_input =
          if assigns.show_temp do
            ~GPUI\"\"\"
            <UI.input
              id="temp-input"
              label="Temp"
              value=""
              phx-focus="temp_focused"
              phx-blur="temp_blurred"
              phx-change="temp_changed"
              phx-submit="hide_temp"
            />
            \"\"\"
          else
            []
          end

        ~GPUI\"\"\"
        <div class="flex flex-col items-start w-full h-full p-4 gap-3 bg-[#00ff00] text-white">
          <div id="swatch" class={swatch_class}></div>
          <UI.input
            id="note-input"
            label="Note"
            value={assigns.note}
            phx-focus="note_focused"
            phx-blur="note_blurred"
            phx-change="note_changed"
          />
          <UI.button id="save-btn" label="Save" phx-click="save" />
          <div id="inert-box" class="w-[80px] h-[24px] bg-slate-700">
            <text>Inert</text>
          </div>
          {temp_input}
          <UI.button id="try-windowed-btn" label="Try windowed" phx-click="try_windowed" />
          <text id="status">{assigns.status}</text>
          <text id="focus-log">{Enum.join(assigns.focus_events, ",")}</text>
          <text id="temp-focus-log">{Enum.join(assigns.temp_focus_events, ",")}</text>
          <text id="windowed-error">{assigns.windowed_error}</text>
        </div>
        \"\"\"
      end

      @impl GPUI.View
      def handle_event("note_focused", _event, assigns),
        do: {:noreply, %{assigns | focus_events: assigns.focus_events ++ ["focused"]}}

      def handle_event("note_blurred", _event, assigns),
        do: {:noreply, %{assigns | focus_events: assigns.focus_events ++ ["blurred"]}}

      def handle_event("temp_focused", _event, assigns),
        do: {:noreply, %{assigns | temp_focus_events: assigns.temp_focus_events ++ ["focused"]}}

      def handle_event("temp_blurred", _event, assigns),
        do: {:noreply, %{assigns | temp_focus_events: assigns.temp_focus_events ++ ["blurred"]}}

      def handle_event("temp_changed", _event, assigns), do: {:noreply, assigns}

      def handle_event("hide_temp", _event, assigns),
        do: {:noreply, %{assigns | show_temp: false}}

      def handle_event("try_windowed", _event, assigns) do
        error =
          case GPUI.Native.Backend.start_runtime() do
            {:error, reason} -> inspect(reason)
            {:ok, _runtime} -> "unexpectedly_started"
          end

        {:noreply, %{assigns | windowed_error: error}}
      end

      def handle_event("note_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | note: value}}

      def handle_event("save", _params, assigns),
        do: {:noreply, %{assigns | status: "Saved: \#{assigns.note}", swatch: :blue}}
    end

    defmodule GPUIHeadlessE2EApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args) do
        {:ok,
         [
           window #{inspect(title)} do
             size(360, 420)
             root(GPUIHeadlessE2EView,
               note: "",
               status: "Draft",
               swatch: :red,
               focus_events: [],
               show_temp: true,
               temp_focus_events: [],
               windowed_error: ""
             )
           end
         ]}
      end
    end

    {:ok, runtime} = GPUI.Runtime.start_link(app: GPUIHeadlessE2EApp)

    # Stay alive until the parent closes stdin, then stop cleanly so the discovery file goes away.
    _ = IO.read(:stdio, :eof)
    GenServer.stop(runtime)
    System.stop(0)
    """
  end

  defp start_headless_child!(script_file, endpoint_file) do
    env =
      [
        {~c"GPUI_HEADLESS", ~c"1"},
        {~c"GPUI_INSPECT", ~c"1"},
        {~c"GPUI_INSPECT_FILE", String.to_charlist(endpoint_file)},
        {~c"MIX_ENV", String.to_charlist(Atom.to_string(Mix.env()))}
      ] ++
        case System.get_env("MIX_BUILD_ROOT") do
          nil -> []
          root -> [{~c"MIX_BUILD_ROOT", String.to_charlist(root)}]
        end

    {executable, args} =
      case :os.type() do
        {:win32, _} ->
          cmd = System.find_executable("cmd") || flunk("cmd.exe not found")
          {cmd, ["/c", "mix", "run", "--no-compile", "--no-halt", script_file]}

        _unix ->
          mix = System.find_executable("mix") || flunk("mix executable not found")
          {mix, ["run", "--no-compile", "--no-halt", script_file]}
      end

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:args, args},
      {:cd, @repo_root},
      {:env, env}
    ])
  end

  defp await_endpoint!(file, port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_endpoint!(file, port, deadline, timeout_ms, [])
  end

  defp do_await_endpoint!(file, port, deadline, timeout_ms, output) do
    case Client.endpoint(file: file) do
      {:ok, endpoint} ->
        endpoint

      {:error, _not_ready} ->
        receive do
          {^port, {:data, chunk}} ->
            do_await_endpoint!(file, port, deadline, timeout_ms, [chunk | output])

          {^port, {:exit_status, status}} ->
            logs = output |> Enum.reverse() |> IO.iodata_to_binary()
            flunk("headless child exited early (#{status}): #{logs}")
        after
          50 ->
            if System.monotonic_time(:millisecond) >= deadline do
              logs = output |> Enum.reverse() |> IO.iodata_to_binary()

              flunk(
                "timed out after #{timeout_ms}ms waiting for headless endpoint #{file}; output: #{logs}"
              )
            else
              do_await_endpoint!(file, port, deadline, timeout_ms, output)
            end
        end
    end
  end

  defp stop_child(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  catch
    :error, _reason -> :ok
  end

  defp assert_color(image, {x, y}, scale, {r, g, b}) do
    px = trunc(x * scale)
    py = trunc(y * scale)
    <<pr, pg, pb, _pa>> = binary_part(image.pixels, (py * image.width + px) * 4, 4)

    assert abs(pr - r) <= 2 and abs(pg - g) <= 2 and abs(pb - b) <= 2,
           "expected RGB #{inspect({r, g, b})} at pixel #{inspect({px, py})}, got #{inspect({pr, pg, pb})}"
  end

  defp window_visible?(title, child_pid) do
    case :os.type() do
      {:unix, :darwin} -> macos_window_visible?(title, child_pid)
      {:unix, _} -> linux_window_visible?(title)
      {:win32, _} -> windows_window_visible?(title)
    end
  end

  defp macos_frontmost_pid! do
    script = """
    import AppKit
    print(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)
    """

    {output, 0} = System.cmd("swift", ["-e", script], stderr_to_stdout: true)
    pid = output |> String.trim() |> String.to_integer()
    assert pid > 0, "expected a valid macOS frontmost app pid, got #{inspect(output)}"
    pid
  end

  defp macos_window_visible?(title, child_pid) do
    pid_filter = if is_integer(child_pid), do: Integer.to_string(child_pid), else: "-1"

    script = """
    import CoreGraphics
    import Foundation
    let env = ProcessInfo.processInfo.environment
    let targetTitle = env["GPUI_CHECK_TITLE"] ?? ""
    let targetPid = Int32(env["GPUI_CHECK_PID"] ?? "-1") ?? -1
    let values = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    let found = values.contains { entry in
      guard let layer = entry[kCGWindowLayer as String] as? NSNumber, layer.intValue == 0 else { return false }
      let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
      guard alpha > 0 else { return false }
      let name = entry[kCGWindowName as String] as? String ?? ""
      let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
      return name == targetTitle || (targetPid > 0 && pid == targetPid)
    }
    print(found ? "true" : "false")
    """

    {output, 0} =
      System.cmd(
        "swift",
        ["-e", script],
        env: [{"GPUI_CHECK_TITLE", title}, {"GPUI_CHECK_PID", pid_filter}],
        stderr_to_stdout: true
      )

    String.trim(output) == "true"
  end

  defp linux_window_visible?(title) do
    with {output, 0} <-
           System.cmd(
             "xdotool",
             ["search", "--onlyvisible", "--name", "^#{title}$"],
             stderr_to_stdout: true
           ) do
      String.trim(output) != ""
    else
      _not_found -> false
    end
  end

  defp windows_window_visible?(title) do
    ps_script = """
    Add-Type -TypeDefinition @"
    using System;
    using System.Runtime.InteropServices;
    using System.Text;
    public static class WinEnum {
      public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
      [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
      [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
      [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
      public static bool HasVisibleTitle(string wanted) {
        bool found = false;
        EnumWindows((hwnd, _) => {
          if (!IsWindowVisible(hwnd)) return true;
          var sb = new StringBuilder(512);
          GetWindowText(hwnd, sb, sb.Capacity);
          if (sb.ToString() == wanted) { found = true; return false; }
          return true;
        }, IntPtr.Zero);
        return found;
      }
    }
    "@
    if ([WinEnum]::HasVisibleTitle($env:GPUI_CHECK_TITLE)) { "true" } else { "false" }
    """

    {output, 0} =
      System.cmd(
        "powershell",
        ["-NoProfile", "-NonInteractive", "-Command", ps_script],
        env: [{"GPUI_CHECK_TITLE", title}],
        stderr_to_stdout: true
      )

    String.trim(output) == "true"
  end
end
