defmodule GPUI.InspectorScreenshotTest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{PNG, Screenshot}
  alias GPUI.Runtime

  defp solid_pixels(width, height, {r, g, b, a}),
    do: :binary.copy(<<r, g, b, a>>, width * height)

  defp solid_png(width, height, rgba),
    do: PNG.encode(solid_pixels(width, height, rgba), width, height)

  # Draws a `width` × `height` image filled with `bg`, painting each `{rect, rgba}` on top.
  defp paint_png(width, height, bg, boxes) do
    pixels =
      for y <- 0..(height - 1), x <- 0..(width - 1), into: <<>> do
        {r, g, b, a} =
          Enum.reduce(boxes, bg, fn {{bx, by, bw, bh}, rgba}, acc ->
            if x >= bx and x < bx + bw and y >= by and y < by + bh, do: rgba, else: acc
          end)

        <<r, g, b, a>>
      end

    PNG.encode(pixels, width, height)
  end

  defp pixel_at(%{width: width, pixels: pixels}, x, y) do
    <<r, g, b, a>> = binary_part(pixels, (y * width + x) * 4, 4)
    {r, g, b, a}
  end

  defp crop_png(png, {x, y, w, h}, scale) do
    %{width: iw, height: ih, pixels: pixels} = PNG.decode!(png)
    left = max(floor(x * scale), 0) |> min(iw)
    top = max(floor(y * scale), 0) |> min(ih)
    right = max(ceil((x + w) * scale), 0) |> min(iw)
    bottom = max(ceil((y + h) * scale), 0) |> min(ih)
    cw = right - left
    ch = bottom - top

    cropped =
      for row <- top..(bottom - 1), into: <<>> do
        binary_part(pixels, (row * iw + left) * 4, cw * 4)
      end

    {PNG.encode(cropped, cw, ch), cw, ch}
  end

  defmodule ShotDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          render_fn: Keyword.fetch!(opts, :render_fn),
          layout_fn: Keyword.get(opts, :layout_fn),
          scale: Keyword.get(opts, :scale, 1.0),
          capture_error: Keyword.get(opts, :capture_error),
          require_draw: Keyword.get(opts, :require_draw, false),
          snapshot: nil,
          drawn_snapshot: nil,
          drawn: false,
          frame: 0,
          captures: 0,
          await_calls: 0,
          stalled_awaits: 0,
          draw_calls: 0,
          rects: []
        }
      end)
    end

    def rects(display), do: Agent.get(display, &Enum.reverse(&1.rects))
    def await_calls(display), do: Agent.get(display, & &1.await_calls)
    def stalled_awaits(display), do: Agent.get(display, & &1.stalled_awaits)
    def draw_calls(display), do: Agent.get(display, & &1.draw_calls)

    def element(index, tag, {x, y, w, h}, opts \\ []) do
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
        role: Keyword.get(opts, :role),
        label: Keyword.get(opts, :label),
        text: Keyword.get(opts, :text),
        focused: false,
        value: Keyword.get(opts, :value)
      }
    end

    @impl GPUI.Display
    def sync(display, snapshot) do
      # Store the new snapshot without marking it drawn until await_frame runs, so tests
      # verify screenshot/3 waits for the frame drawing the latest change.
      Agent.update(display, fn state -> %{state | snapshot: snapshot, drawn: false} end)
    end

    @impl GPUI.Display
    def drain_events(_display), do: {:ok, []}

    @impl GPUI.Display
    def inject_event(_display, _event), do: {:ok, :ignored}

    @impl GPUI.Display
    def draw_window(display, _window_id) do
      Agent.update(display, fn state ->
        %{
          state
          | drawn_snapshot: state.snapshot,
            drawn: true,
            frame: state.frame + 1,
            draw_calls: state.draw_calls + 1
        }
      end)
    end

    @impl GPUI.Display
    def await_frame(display, _window_id, timeout) do
      {require_draw, drawn} =
        Agent.get_and_update(display, fn state ->
          next =
            if state.require_draw do
              stalled = if state.drawn, do: state.stalled_awaits, else: state.stalled_awaits + 1
              %{state | await_calls: state.await_calls + 1, stalled_awaits: stalled}
            else
              %{
                state
                | drawn_snapshot: state.snapshot,
                  drawn: true,
                  frame: state.frame + 1,
                  await_calls: state.await_calls + 1
              }
            end

          {{state.require_draw, state.drawn}, next}
        end)

      if require_draw and not drawn do
        Process.sleep(min(timeout, 500))
        {:error, :timeout}
      else
        :ok
      end
    end

    @impl GPUI.Display
    def frame_token(display, _window_id), do: {:ok, Agent.get(display, & &1.frame)}

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      Agent.get(display, fn state ->
        case state.layout_fn do
          nil ->
            {:error, :unsupported}

          fun ->
            snapshot = state.drawn_snapshot || state.snapshot

            {:ok,
             %{
               window_id: window_id,
               frame: max(state.frame, 1),
               newly_enabled: false,
               width: 200.0,
               height: 120.0,
               elements: fun.(snapshot)
             }}
        end
      end)
    end

    @impl GPUI.Display
    def capture_window(display, _window_id, opts) do
      Agent.get_and_update(display, fn state ->
        rect = Keyword.get(opts, :rect)
        state = %{state | captures: state.captures + 1, rects: [rect | state.rects]}

        case state.capture_error do
          nil ->
            snapshot = state.drawn_snapshot
            {png, width, height} = state.render_fn.(snapshot, state.captures, state.scale)

            {out_png, out_w, out_h} =
              case rect do
                nil -> {png, width, height}
                crop -> GPUI.InspectorScreenshotTest.do_crop(png, crop, state.scale)
              end

            reply =
              {:ok, %{png: out_png, width: out_w, height: out_h, scale: state.scale}}

            {reply, state}

          error ->
            {{:error, error}, state}
        end
      end)
    end
  end

  @doc false
  def do_crop(png, rect, scale), do: crop_png(png, rect, scale)

  defmodule ShotView do
    use GPUI.View

    defp el(type, attrs, children \\ []),
      do: %GPUI.Element{type: type, attrs: Map.to_list(attrs), children: children}

    @impl GPUI.View
    def render(assigns) do
      el(:div, %{id: "root"}, [
        el(:div, %{id: "swatch", class: assigns.color}),
        el(:div, %{id: "clock"}),
        el(:ui_input, %{id: "secret", label: "Password", masked: true, value: assigns.secret})
      ])
    end

    @impl GPUI.View
    def handle_info({:color, color}, assigns), do: {:noreply, %{assigns | color: color}}
    def handle_info({:secret, secret}, assigns), do: {:noreply, %{assigns | secret: secret}}
  end

  defmodule ShotApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      assigns = Keyword.merge([color: "red", secret: "hunter2"], args)

      {:ok,
       [
         window "Shot Test" do
           size(200, 120)
           root(ShotView, assigns)
         end
       ]}
    end
  end

  defp shot_layout(_snapshot) do
    [
      ShotDisplay.element(1, "div", {0, 0, 200, 120}, id: "root", order: 0),
      ShotDisplay.element(2, "div", {20, 15, 40, 30}, id: "swatch", order: 1),
      ShotDisplay.element(3, "div", {120, 10, 30, 20}, id: "clock", order: 2),
      ShotDisplay.element(4, "ui_input", {20, 60, 100, 24},
        id: "secret",
        label: "Password",
        features: ["focus"],
        order: 3
      )
    ]
  end

  defp shot_render(snapshot, _count, scale) do
    [%{root: %{assigns: %{color: color}}}] = snapshot.windows
    w = round(200 * scale)
    h = round(120 * scale)
    s = round(scale)

    swatch_rgba =
      case color do
        "blue" -> {0, 0, 255, 255}
        "green" -> {0, 255, 0, 255}
        _red -> {255, 0, 0, 255}
      end

    png =
      paint_png(w, h, {240, 240, 240, 255}, [
        {{20 * s, 15 * s, 40 * s, 30 * s}, swatch_rgba},
        {{120 * s, 10 * s, 30 * s, 20 * s}, {80, 80, 80, 255}}
      ])

    {png, w, h}
  end

  defp start_shot(opts) do
    display_opts =
      Keyword.merge([render_fn: &shot_render/3, layout_fn: &shot_layout/1, scale: 2.0], opts)

    runtime =
      start_supervised!(
        {Runtime, app: ShotApp, display: ShotDisplay, display_opts: display_opts},
        id: make_ref()
      )

    display = :sys.get_state(runtime).display
    {runtime, display}
  end

  defp tmp_dir do
    dir =
      Path.join(System.tmp_dir!(), "gpui-shots-test-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "PNG and Screenshot.compare/3" do
    test "compares equal, within threshold, over threshold, different sizes, and masks" do
      red = solid_png(20, 20, {255, 0, 0, 255})
      near_red = solid_png(20, 20, {250, 4, 4, 255})
      blue = solid_png(20, 20, {0, 0, 255, 255})
      small = solid_png(10, 10, {255, 0, 0, 255})

      # Equal images pass with zero diffs and no diff PNG.
      assert {:ok, %{pass: true, diff_pixels: 0, diff_ratio: +0.0, diff_png: nil}} =
               Screenshot.compare(red, red)

      # Red vs blue fails with every pixel differing.
      assert {:ok, %{pass: false, diff_pixels: 400, diff_ratio: 1.0}} =
               Screenshot.compare(red, blue)

      # Slight color difference within default threshold (0.2) passes; at threshold 0 it fails.
      assert {:ok, %{pass: true, diff_pixels: 0}} = Screenshot.compare(red, near_red)

      assert {:ok, %{pass: false, diff_pixels: 400, diff_png: diff_png}} =
               Screenshot.compare(red, near_red, threshold: 0)

      assert is_binary(diff_png)
      assert pixel_at(PNG.decode!(diff_png), 0, 0) == {255, 0, 0, 255}

      # 10×10 blue patch inside 20×20 red = 100 differing pixels (25% of 400).
      patched = paint_png(20, 20, {255, 0, 0, 255}, [{{5, 5, 10, 10}, {0, 0, 255, 255}}])

      assert {:ok, %{pass: true, diff_pixels: 100}} =
               Screenshot.compare(red, patched, max_diff_pixels: 100)

      assert {:ok, %{pass: false, diff_pixels: 100}} =
               Screenshot.compare(red, patched, max_diff_pixels: 99)

      assert {:ok, %{pass: true, diff_pixels: 100}} =
               Screenshot.compare(red, patched, max_diff_pixel_ratio: 0.25)

      # With both pixel and ratio limits, the smaller limit applies.
      assert {:ok, %{pass: false, diff_pixels: 100, allowed: 40.0}} =
               Screenshot.compare(red, patched, max_diff_pixels: 200, max_diff_pixel_ratio: 0.1)

      # Masking the differing region makes the comparison pass.
      assert {:ok, %{pass: true, diff_pixels: 0, diff_png: nil}} =
               Screenshot.compare(red, patched, mask: [{5, 5, 10, 10}])

      # Different sizes fail with a clear error.
      assert {:error, "the images differ in size: expected 20×20, actual 10×10"} =
               Screenshot.compare(red, small)
    end
  end

  describe "Inspector.screenshot/3" do
    test "captures whole window and cropped element with size and scale, waiting for Drawn" do
      {runtime, display} = start_shot(scale: 2.0)

      # Whole window as PNG bytes.
      shot = Inspector.screenshot(runtime, nil)
      assert %{png: png, mime: "image/png", width: 400, height: 240, scale: 2.0} = shot
      assert ShotDisplay.await_calls(display) >= 1
      image = PNG.decode!(png)
      assert pixel_at(image, 50, 40) == {255, 0, 0, 255}
      assert pixel_at(image, 4, 4) == {240, 240, 240, 255}

      # Element crop passes the element's rect in points and returns scaled device pixels.
      path = Path.join(tmp_dir(), "nested/swatch.png")
      cropped = Inspector.screenshot(runtime, path, target: "swatch")
      assert %{path: ^path, width: 80, height: 60, scale: 2.0} = cropped
      assert List.last(ShotDisplay.rects(display)) == {20.0, 15.0, 40.0, 30.0}
      assert pixel_at(PNG.decode!(File.read!(path)), 10, 10) == {255, 0, 0, 255}

      # A state change followed immediately by screenshot/3 waits for the newly drawn frame.
      {:ok, _} = Runtime.send_view(runtime, 1, {:color, "blue"})
      after_change = Inspector.screenshot(runtime, nil, target: "swatch")
      assert pixel_at(PNG.decode!(after_change.png), 10, 10) == {0, 0, 255, 255}

      # Point target is rejected cleanly.
      assert_raise ArgumentError, ~r/a screenshot target is an element/, fn ->
        Inspector.screenshot(runtime, nil, target: {10, 10})
      end
    end

    test "returns clear errors when display or build cannot capture" do
      # Display without capture_window callback (GPUI.Test.Display).
      test_runtime =
        start_supervised!({Runtime, app: ShotApp, display: GPUI.Test.Display}, id: make_ref())

      assert_raise ArgumentError, ~r/this display can't take screenshots/, fn ->
        Inspector.screenshot(test_runtime, nil)
      end

      # A library built without window capture.
      {prod_runtime, _} = start_shot(capture_error: :capture_not_built)

      assert_raise ArgumentError, ~r/window_capture: true/, fn ->
        Inspector.screenshot(prod_runtime, nil)
      end

      # Platform without capture (Linux in gpui-pre 0.3.16).
      {linux_runtime, _} =
        start_shot(
          capture_error:
            {:capture_unavailable, "window capture is not supported on Linux in gpui-pre 0.3.16"}
        )

      assert_raise ArgumentError, ~r/not supported on Linux/, fn ->
        Inspector.screenshot(linux_runtime, nil)
      end
    end
  end

  describe "Inspector.expect/4 with screenshot:" do
    test "writes missing baseline, matches on rerun, saves artifacts on mismatch without overwriting baseline, and supports update:" do
      {runtime, _display} = start_shot(scale: 2.0)
      dir = tmp_dir()
      results_dir = Path.join(dir, "results")
      baseline = Screenshot.baseline_path("card", dir, 2.0)
      assert String.ends_with?(baseline, "card-#{Screenshot.platform()}@2x.png")

      # Missing baseline: written and fails with a clear message.
      missing_err =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, "swatch",
            screenshot: "card",
            dir: dir,
            results_dir: results_dir,
            timeout: 200
          )
        end

      assert missing_err.message =~ "there was no baseline"
      assert missing_err.message =~ baseline
      assert File.exists?(baseline)
      original_baseline = File.read!(baseline)
      refute missing_err.message =~ "hunter2"

      # Second run matches the baseline.
      assert %{
               pass: true,
               assertion: %{screenshot: "card"},
               observed: %{width: 80, height: 60, diff_pixels: 0},
               baseline: ^baseline,
               updated: false
             } =
               Inspector.expect(runtime, "swatch",
                 screenshot: "card",
                 dir: dir,
                 results_dir: results_dir,
                 timeout: 300
               )

      # Change the swatch to blue: mismatch must NOT overwrite baseline and must save
      # expected, actual, and diff PNGs.
      {:ok, _} = Runtime.send_view(runtime, 1, {:color, "blue"})

      mismatch_err =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, "swatch",
            screenshot: "card",
            dir: dir,
            results_dir: results_dir,
            timeout: 150
          )
        end

      assert mismatch_err.message =~ "4800 pixels (100.00%) differ"
      refute mismatch_err.message =~ "hunter2"
      assert File.read!(baseline) == original_baseline

      expected_file = Path.join(results_dir, "card-expected.png")
      actual_file = Path.join(results_dir, "card-actual.png")
      diff_file = Path.join(results_dir, "card-diff.png")
      assert File.read!(expected_file) == original_baseline
      assert pixel_at(PNG.decode!(File.read!(actual_file)), 10, 10) == {0, 0, 255, 255}
      assert pixel_at(PNG.decode!(File.read!(diff_file)), 10, 10) == {255, 0, 0, 255}

      # update: true rewrites the baseline and passes.
      assert %{pass: true, updated: true, baseline: ^baseline} =
               Inspector.expect(runtime, "swatch",
                 screenshot: "card",
                 dir: dir,
                 results_dir: results_dir,
                 update: true,
                 timeout: 300
               )

      assert pixel_at(PNG.decode!(File.read!(baseline)), 10, 10) == {0, 0, 255, 255}
    end

    test "masks changing elements so dynamic regions do not cause instability or mismatches" do
      # Clock box changes color on every single capture.
      changing_render = fn snapshot, count, scale ->
        {base_png, w, h} = shot_render(snapshot, count, scale)
        %{pixels: _} = PNG.decode!(base_png)
        s = round(scale)
        clock_rgba = {rem(count * 73, 255), rem(count * 41, 255), 120, 255}

        png =
          paint_png(w, h, {240, 240, 240, 255}, [
            {{20 * s, 15 * s, 40 * s, 30 * s}, {255, 0, 0, 255}},
            {{120 * s, 10 * s, 30 * s, 20 * s}, clock_rgba}
          ])

        {png, w, h}
      end

      {runtime, _display} = start_shot(render_fn: changing_render, scale: 1.0)
      dir = tmp_dir()
      results_dir = Path.join(dir, "results")

      # Without mask, the capture never stabilizes.
      assert_raise ArgumentError, ~r/never looked the same twice in a row/, fn ->
        Inspector.expect(runtime, nil,
          screenshot: "masked-window",
          dir: dir,
          results_dir: results_dir,
          timeout: 150
        )
      end

      # With mask: ["clock"], it stabilizes, creates the masked baseline, and matches on rerun.
      assert %{pass: true, updated: true} =
               Inspector.expect(runtime, nil,
                 screenshot: "masked-window",
                 dir: dir,
                 results_dir: results_dir,
                 mask: ["clock"],
                 update: true,
                 timeout: 400
               )

      assert %{pass: true, updated: false, observed: %{diff_pixels: 0}} =
               Inspector.expect(runtime, nil,
                 screenshot: "masked-window",
                 dir: dir,
                 results_dir: results_dir,
                 mask: ["clock"],
                 timeout: 400
               )
    end

    test "size mismatch leaves baseline untouched and reports both dimensions" do
      {runtime, _display} = start_shot(scale: 1.0)
      dir = tmp_dir()
      results_dir = Path.join(dir, "results")
      baseline = Screenshot.baseline_path("sized", dir, 1.0)
      File.mkdir_p!(Path.dirname(baseline))
      small = solid_png(10, 10, {255, 0, 0, 255})
      File.write!(baseline, small)

      err =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, "swatch",
            screenshot: "sized",
            dir: dir,
            results_dir: results_dir,
            timeout: 150
          )
        end

      assert err.message =~ "40×30 pixels"
      assert err.message =~ "10×10"
      assert File.read!(baseline) == small
      refute File.exists?(Path.join(results_dir, "sized-diff.png"))
    end

    test "masked input text is never echoed in screenshot results or errors" do
      {runtime, _display} = start_shot(scale: 1.0)

      shot = Inspector.screenshot(runtime, nil)
      refute inspect(shot) =~ "hunter2"
      refute :binary.match(shot.png, "hunter2") != :nomatch
    end

    test "expect screenshot: on a headless runtime with changing tree draws without stalling" do
      {runtime, display} = start_shot(headless: true, require_draw: true, scale: 1.0)

      # Trigger a tree update right after the first capture so sync marks the window
      # undrawn before the retry waits for the next frame.
      updater =
        spawn_link(fn ->
          receive do
            :first_capture -> {:ok, _} = Runtime.send_view(runtime, 1, {:color, "blue"})
          end
        end)

      Agent.update(display, fn state ->
        %{
          state
          | render_fn: fn snapshot, count, scale ->
              if count == 1, do: send(updater, :first_capture)
              shot_render(snapshot, count, scale)
            end
        }
      end)

      dir = tmp_dir()
      results_dir = Path.join(dir, "results")
      baseline = Screenshot.baseline_path("headless-change", dir, 1.0)
      File.mkdir_p!(Path.dirname(baseline))
      File.write!(baseline, solid_png(40, 30, {0, 0, 255, 255}))

      started = System.monotonic_time(:millisecond)

      assert %{pass: true, updated: false, observed: %{diff_pixels: 0}} =
               Inspector.expect(runtime, "swatch",
                 screenshot: "headless-change",
                 dir: dir,
                 results_dir: results_dir,
                 timeout: 1_500
               )

      elapsed = System.monotonic_time(:millisecond) - started
      assert ShotDisplay.stalled_awaits(display) == 0
      assert ShotDisplay.draw_calls(display) >= 2
      assert elapsed < 450
    end
  end
end
