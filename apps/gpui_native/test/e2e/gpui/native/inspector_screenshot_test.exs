defmodule GPUI.Native.InspectorScreenshotE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.PNG
  alias GPUI.Runtime
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000
  @linux match?({:unix, :linux}, :os.type())

  setup context do
    Desktop.setup(context, [])
  end

  defmodule SwatchView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      swatch_class =
        case assigns.swatch do
          :blue -> "w-[60px] h-[40px] bg-[#0000ff]"
          :red -> "w-[60px] h-[40px] bg-[#ff0000]"
        end

      ~GPUI"""
      <div class="relative flex flex-col w-full h-full p-[24px] gap-3 bg-[#00ff00]">
        <div id="swatch" class={swatch_class}></div>
        <div id="blue-strip" class="w-[60px] h-[24px] bg-[#0000ff]"></div>
        <UI.button id="flip-btn" label="Flip" phx-click="flip" />
        <UI.input
          id="secret-input"
          label="Password"
          masked={true}
          value={assigns.password}
          phx-change="password_changed"
        />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("flip", _event, assigns) do
      next = if assigns.swatch == :red, do: :blue, else: :red
      {:noreply, %{assigns | swatch: next}}
    end

    def handle_event("password_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | password: value}}
  end

  defmodule CoverView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="w-full h-full bg-[#111111]">
        <text id="cover-label" class="text-white">Covering window</text>
      </div>
      """
    end
  end

  defmodule SwatchApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(320, 260)
           root(SwatchView, swatch: :red, password: "hunter2")
         end
       ]}
    end
  end

  defp start_swatch(desktop) do
    title = "GPUI Inspector Screenshot E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: SwatchApp, args: %{title: title})
    [%{id: window_id}] = Runtime.snapshot!(runtime).windows
    {runtime, window_id}
  end

  defp assert_color(image, {x, y}, scale, {r, g, b}) do
    px = trunc(x * scale)
    py = trunc(y * scale)
    <<pr, pg, pb, _pa>> = binary_part(image.pixels, (py * image.width + px) * 4, 4)

    assert abs(pr - r) <= 2 and abs(pg - g) <= 2 and abs(pb - b) <= 2,
           "expected RGB #{inspect({r, g, b})} at pixel #{inspect({px, py})}, got #{inspect({pr, pg, pb})}"
  end

  @tag skip: @linux && "window capture is unsupported on Linux in gpui-pre 0.3.16"
  test "captures a window and a cropped element with distinct red, green, and blue channels",
       %{desktop: desktop} do
    {runtime, _window_id} = start_swatch(desktop)
    layout = Inspector.layout(runtime)
    swatch = Enum.find(layout.elements, &(&1[:id] == "swatch"))
    blue_strip = Enum.find(layout.elements, &(&1[:id] == "blue-strip"))

    # Check red, blue, and green separately so any R/B channel swap fails immediately.
    whole = Inspector.screenshot(runtime, nil)
    assert %{png: whole_png, mime: "image/png", width: w, height: h, scale: scale} = whole
    assert {w, h} == {round(layout.width * scale), round(layout.height * scale)}

    whole_img = PNG.decode!(whole_png)
    assert_color(whole_img, {4, 4}, scale, {0, 255, 0})
    assert_color(whole_img, {swatch.x + 30, swatch.y + 20}, scale, {255, 0, 0})
    assert_color(whole_img, {blue_strip.x + 30, blue_strip.y + 12}, scale, {0, 0, 255})

    cropped = Inspector.screenshot(runtime, nil, target: "swatch")
    assert %{png: swatch_png, width: sw, height: sh, scale: ^scale} = cropped
    assert {sw, sh} == {round(60 * scale), round(40 * scale)}
    assert_color(PNG.decode!(swatch_png), {30, 20}, scale, {255, 0, 0})

    path =
      Path.join(System.tmp_dir!(), "gpui-shot-e2e-#{System.unique_integer([:positive])}.png")

    on_exit(fn -> File.rm(path) end)

    assert %{path: ^path, width: ^sw, height: ^sh, scale: ^scale} =
             Inspector.screenshot(runtime, path, target: "swatch")

    assert File.read!(path) == swatch_png
  end

  @tag skip: @linux && "window capture is unsupported on Linux in gpui-pre 0.3.16"
  test "captures updated pixels immediately after a state change", %{desktop: desktop} do
    {runtime, _window_id} = start_swatch(desktop)

    before = Inspector.screenshot(runtime, nil, target: "swatch")
    assert_color(PNG.decode!(before.png), {30, 20}, before.scale, {255, 0, 0})

    Inspector.click(runtime, "flip-btn")
    assert Inspector.assigns(runtime).swatch == :blue

    flipped = Inspector.screenshot(runtime, nil, target: "swatch")
    assert_color(PNG.decode!(flipped.png), {30, 20}, flipped.scale, {0, 0, 255})
  end

  @tag skip: @linux && "window capture is unsupported on Linux in gpui-pre 0.3.16"
  test "captures a window covered by another window", %{desktop: desktop} do
    {runtime, window_id} = start_swatch(desktop)

    cover_spec = %GPUI.WindowSpec{
      key: "cover",
      title: "GPUI Screenshot Cover #{System.unique_integer([:positive])}",
      size: {640, 520},
      root: {CoverView, []}
    }

    {:ok, cover_id, _snapshot} = Runtime.open_window(runtime, cover_spec)
    _ = Runtime.await_frame(runtime, cover_id)

    covered_shot = Inspector.screenshot(runtime, nil, window: window_id, target: "swatch")
    assert_color(PNG.decode!(covered_shot.png), {30, 20}, covered_shot.scale, {255, 0, 0})
  end

  @tag skip: @linux && "window capture is unsupported on Linux in gpui-pre 0.3.16"
  test "compares screenshots against baselines and keeps masked input text out of results",
       %{desktop: desktop} do
    {runtime, window_id} = start_swatch(desktop)

    dir =
      Path.join(System.tmp_dir!(), "gpui-shot-baselines-#{System.unique_integer([:positive])}")

    results_dir = Path.join(dir, "results")
    on_exit(fn -> File.rm_rf(dir) end)

    assert %{pass: true, updated: true, baseline: baseline} =
             Inspector.expect(runtime, "swatch",
               screenshot: "red-swatch",
               window: window_id,
               dir: dir,
               results_dir: results_dir,
               update: true
             )

    original = File.read!(baseline)

    assert %{pass: true, updated: false} =
             Inspector.expect(runtime, "swatch",
               screenshot: "red-swatch",
               window: window_id,
               dir: dir,
               results_dir: results_dir
             )

    Inspector.click(runtime, "flip-btn")
    assert Inspector.assigns(runtime).swatch == :blue

    err =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "swatch",
          screenshot: "red-swatch",
          window: window_id,
          dir: dir,
          results_dir: results_dir,
          timeout: 400
        )
      end

    assert err.message =~ "differ from the baseline"
    refute err.message =~ "hunter2"
    assert File.read!(baseline) == original
    assert File.exists?(Path.join(results_dir, "red-swatch-expected.png"))
    assert File.exists?(Path.join(results_dir, "red-swatch-actual.png"))
    assert File.exists?(Path.join(results_dir, "red-swatch-diff.png"))

    whole = Inspector.screenshot(runtime, nil, window: window_id)
    refute inspect(whole) =~ "hunter2"
  end

  @tag skip: not @linux && "Linux-only capture error assertion"
  test "returns a clear error on Linux where gpui-pre 0.3.16 lacks window capture",
       %{desktop: desktop} do
    {runtime, window_id} = start_swatch(desktop)

    assert {:error, {:capture_unavailable, reason}} = Runtime.capture_window(runtime, window_id)
    assert reason =~ "Linux"

    assert_raise ArgumentError, ~r/Linux/, fn ->
      Inspector.screenshot(runtime, nil)
    end
  end
end
