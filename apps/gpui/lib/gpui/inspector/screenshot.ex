defmodule GPUI.Inspector.Screenshot do
  @moduledoc """
  Screenshot assertions, as Playwright's `toHaveScreenshot`: the window (or one element)
  must look like a baseline image kept with the app's code.

      GPUI.Inspector.expect(runtime, nil, screenshot: "settings")
      GPUI.Inspector.expect(runtime, "login-form", screenshot: "login-form", mask: ["clock"])

  ## How it decides

  The window is captured until two captures in a row are identical (it has stopped
  changing), and that capture is compared with the baseline, again until it matches or
  `:timeout` ms pass (default 5000).

  Pixels are compared using perceptual YIQ color distance (alpha blended over white):
  two pixels differ when their distance exceeds `:threshold`, from 0 (any change) to 1
  (nothing), default 0.2. The assertion passes when at most `:max_diff_pixels` pixels
  differ (default 0), or a `:max_diff_pixel_ratio` fraction of them; with both, the
  smaller limit. Images of different sizes never match.

  `:mask` is a list of targets painted magenta (`#FF00FF`) in both images before they are
  compared, covering every element each target matches (a clock, an avatar, anything that
  changes from run to run).

  ## Baselines

  One per platform (since fonts and rendering differ) and per display scale (since a
  capture has the window's device pixels): `<dir>/<name>-<platform>.png` at scale 1 and
  `<dir>/<name>-<platform>@<scale>x.png` otherwise (`settings-darwin@2x.png`,
  `settings-windows@1.5x.png`), with platform `darwin`, `linux`, or `windows`. `dir` is
  `:dir`, else `GPUI_SCREENSHOTS_DIR`, else `test/screenshots`, relative to the working
  directory.

  A missing baseline is written from the capture and the assertion fails saying so: check
  it, then run again. In update mode (`update: true` or `GPUI_UPDATE_SCREENSHOTS=1`) a
  baseline that doesn't match, or is missing, is rewritten from the capture and the
  assertion passes. Baselines are never overwritten silently on a mismatch.

  ## Failures

  On a mismatch, `<name>-expected.png` (the baseline), `<name>-actual.png` (the capture),
  and `<name>-diff.png` (differing pixels in red over a faded copy of the baseline) are
  written to `_build/gpui_screenshots/` (or `:results_dir`), and the error names them with
  the count and ratio of differing pixels.
  """

  alias GPUI.Inspector
  alias GPUI.Inspector.{Drawn, PNG}

  @default_dir "test/screenshots"
  @results_dir "_build/gpui_screenshots"
  @timeout 5_000
  @threshold 0.2
  @mask_color <<255, 0, 255, 255>>
  # pixelmatch's largest YIQ distance, squared: black against white.
  @max_yiq_delta 35_215

  @typedoc "What `compare/3` reports."
  @type comparison :: %{
          pass: boolean(),
          width: pos_integer(),
          height: pos_integer(),
          diff_pixels: non_neg_integer(),
          diff_ratio: float(),
          allowed: number(),
          diff_png: binary() | nil
        }

  @doc """
  Compares two PNGs pixel by pixel. Options: `:threshold`, `:max_diff_pixels`,
  `:max_diff_pixel_ratio` (as for the assertion) and `:mask`, rects `{x, y, width,
  height}` in pixels painted over in both. `diff_png` is the diff image when any pixel
  differs. Images of different sizes are an error.
  """
  @spec compare(binary(), binary(), keyword()) :: {:ok, comparison()} | {:error, String.t()}
  def compare(expected_png, actual_png, opts \\ []) do
    limits = limits(Map.new(opts))
    masks = for {x, y, w, h} <- Keyword.get(opts, :mask, []), do: {x, y, x + w, y + h}

    with {:ok, expected} <- PNG.decode(expected_png),
         {:ok, actual} <- PNG.decode(actual_png),
         :ok <- same_size(expected, actual) do
      expected = paint(expected, masks)
      actual = paint(actual, masks)
      result = diff(expected, actual, limits)
      diff_png = if result.diff_pixels > 0, do: diff_png(expected, actual, limits)
      {:ok, Map.put(result, :diff_png, diff_png)}
    end
  end

  defp same_size(%{width: w, height: h}, %{width: w, height: h}), do: :ok

  defp same_size(expected, actual),
    do: {:error, "the images differ in size: expected #{size(expected)}, actual #{size(actual)}"}

  defp size(%{width: width, height: height}), do: "#{width}×#{height}"

  @doc """
  Where a baseline named `name` for captures at display `scale` is:
  `<dir>/<name>-<platform>.png`, or `<dir>/<name>-<platform>@<scale>x.png` at a scale
  other than 1.
  """
  @spec baseline_path(String.t(), Path.t() | nil, number()) :: Path.t()
  def baseline_path(name, dir \\ nil, scale \\ 1) do
    dir = dir || System.get_env("GPUI_SCREENSHOTS_DIR") |> nonblank() || @default_dir
    Path.join(Path.expand(dir), "#{name!(name)}-#{platform()}#{scale_suffix(scale)}.png")
  end

  defp scale_suffix(scale) do
    case scale_text(scale) do
      "1" -> ""
      text -> "@#{text}x"
    end
  end

  defp scale_text(scale) when scale == trunc(scale), do: Integer.to_string(trunc(scale))
  defp scale_text(scale), do: :erlang.float_to_binary(scale / 1, [:compact, decimals: 3])

  @doc "This platform's baseline suffix: `darwin`, `linux`, or `windows`."
  @spec platform() :: String.t()
  def platform do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {:win32, _} -> "windows"
      {_family, name} -> Atom.to_string(name)
    end
  end

  defp nonblank(""), do: nil
  defp nonblank(value), do: value

  ## The assertion

  @doc false
  # `GPUI.Inspector.expect/4` with a `screenshot:` assertion.
  @spec expect(GenServer.server(), Inspector.target() | nil, map(), keyword()) :: map()
  def expect(runtime, target, assertion, opts) do
    settings = settings(Map.merge(Map.new(opts), assertion))
    await(runtime, target, settings)
  end

  defp settings(all) do
    name = name!(all.screenshot)

    Map.merge(limits(all), %{
      name: name,
      dir: all[:dir],
      # Named once a capture gives the display's scale.
      baseline: nil,
      results: Path.expand(all[:results_dir] || @results_dir),
      default_results?: is_nil(all[:results_dir]),
      update?:
        all[:update] == true or
          System.get_env("GPUI_UPDATE_SCREENSHOTS") in ["1", "true"],
      mask: List.wrap(all[:mask]),
      timeout: Map.get(all, :timeout, @timeout),
      capture: Enum.filter([window: all[:window], force: all[:force]], &elem(&1, 1))
    })
  end

  defp name!(name) do
    name = name |> to_string() |> String.replace_suffix(".png", "")

    if name =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/,
      do: name,
      else:
        raise(
          ArgumentError,
          "a screenshot name is letters, digits, _, . and - (no path); got #{inspect(name)}"
        )
  end

  defp limits(all) do
    threshold = Map.get(all, :threshold, @threshold)
    pixels = all[:max_diff_pixels]
    ratio = all[:max_diff_pixel_ratio]

    check!(fraction?(threshold), "threshold is a number from 0 to 1", threshold)
    check!(is_nil(pixels) or count?(pixels), "max_diff_pixels is a count", pixels)
    check!(is_nil(ratio) or fraction?(ratio), "max_diff_pixel_ratio is from 0 to 1", ratio)

    %{
      threshold: threshold,
      max_delta: @max_yiq_delta * threshold * threshold,
      pixels: pixels,
      ratio: ratio
    }
  end

  defp fraction?(value), do: is_number(value) and value >= 0 and value <= 1
  defp count?(value), do: is_integer(value) and value >= 0

  defp check!(true, _message, _value), do: :ok

  defp check!(false, message, value),
    do: raise(ArgumentError, "#{message}; got #{inspect(value)}")

  # Captures until two in a row are the same, compares that with the baseline, and
  # retries until it matches or the deadline runs out.
  defp await(runtime, target, settings) do
    deadline = System.monotonic_time(:millisecond) + settings.timeout
    headless? = Drawn.headless?(runtime)
    attempt(runtime, target, settings, deadline, headless?, nil, nil)
  end

  defp attempt(runtime, target, settings, deadline, headless?, previous, mismatch) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    shot =
      runtime
      |> Inspector.capture(
        [target: target, mask: settings.mask, timeout: remaining] ++ settings.capture
      )
      |> observe()

    settings = %{settings | baseline: baseline_path(settings.name, settings.dir, shot.scale)}

    case outcome(shot, previous, mismatch, settings) do
      {:done, result} ->
        result

      {:retry, mismatch} ->
        if System.monotonic_time(:millisecond) >= deadline do
          fail!(settings, mismatch, shot)
        else
          Process.sleep(50)
          left = max(deadline - System.monotonic_time(:millisecond), 0)
          _ = Drawn.await_frame(runtime, shot.window_id, Drawn.budget(left), headless?)
          attempt(runtime, target, settings, deadline, headless?, shot, mismatch)
        end
    end
  end

  # What a capture shows once masked: its bytes when nothing is masked, else its pixels
  # with the masks painted (kept as `image` for the comparison), so what changes under a
  # mask doesn't keep it from being stable.
  defp observe(%{masks: []} = shot), do: Map.put(shot, :seen, shot.png)

  defp observe(shot) do
    image = shot.png |> PNG.decode!() |> paint(shot.masks)
    Map.merge(shot, %{image: image, seen: {image.width, image.height, image.pixels}})
  end

  # Only a capture that looks like the one before (nothing moving) is compared, and not
  # again when it looks like the one that just didn't match.
  defp outcome(shot, previous, mismatch, settings) do
    stable? = previous != nil and previous.seen == shot.seen

    if stable? and not (mismatch != nil and mismatch.seen == shot.seen),
      do: judge(shot, settings),
      else: {:retry, mismatch}
  end

  # A stable capture against the baseline: `{:done, result}`, or `{:retry, mismatch}`.
  defp judge(shot, settings) do
    case File.read(settings.baseline) do
      {:ok, png} when png == shot.png ->
        {:done, passed(settings, shot, %{diff_pixels: 0, diff_ratio: 0.0}, false)}

      {:ok, png} ->
        judge(png, shot, settings)

      {:error, :enoent} ->
        write_baseline!(settings, shot)

        if settings.update?,
          do: {:done, passed(settings, shot, %{diff_pixels: 0, diff_ratio: 0.0}, true)},
          else:
            raise(
              ArgumentError,
              "expect screenshot #{inspect(settings.name)}: there was no baseline, so this " <>
                "capture (#{shot.width}×#{shot.height}) was written as #{settings.baseline}; " <>
                "check it and run again"
            )

      {:error, reason} ->
        raise ArgumentError,
              "can't read the baseline #{settings.baseline}: #{:file.format_error(reason)}"
    end
  end

  defp judge(baseline_png, shot, settings) do
    expected = baseline_png |> decode_baseline!(settings) |> paint(shot.masks)
    actual = actual_image(shot)

    mismatch = %{seen: shot.seen, baseline: baseline_png, expected: expected, actual: actual}

    cond do
      same_size(expected, actual) != :ok and settings.update? ->
        write_baseline!(settings, shot)
        {:done, passed(settings, shot, %{diff_pixels: nil, diff_ratio: nil}, true)}

      same_size(expected, actual) != :ok ->
        {:retry, Map.put(mismatch, :result, nil)}

      true ->
        result = diff(expected, actual, settings)

        cond do
          result.pass ->
            {:done, passed(settings, shot, result, false)}

          settings.update? ->
            {:done, passed(settings, shot, result, write_baseline!(settings, shot))}

          true ->
            {:retry, Map.put(mismatch, :result, result)}
        end
    end
  end

  defp decode_baseline!(png, settings) do
    case PNG.decode(png) do
      {:ok, image} ->
        image

      {:error, reason} ->
        raise ArgumentError, "can't read the baseline #{settings.baseline}: #{reason}"
    end
  end

  # The capture's pixels, its masks painted.
  defp actual_image(%{image: image}), do: image
  defp actual_image(shot), do: PNG.decode!(shot.png)

  # The capture as the baseline: as captured, or with its masks painted over.
  defp write_baseline!(settings, shot) do
    File.mkdir_p!(Path.dirname(settings.baseline))
    File.write!(settings.baseline, actual_png(shot))
    true
  end

  defp actual_png(%{masks: [], png: png}), do: png

  defp actual_png(%{image: image}), do: PNG.encode(image.pixels, image.width, image.height)

  defp passed(settings, shot, result, updated) do
    if settings.default_results?, do: Enum.each(result_files(settings), &File.rm/1)

    %{
      pass: true,
      assertion: %{screenshot: settings.name},
      observed:
        Map.merge(
          %{width: shot.width, height: shot.height},
          Map.take(result, [:diff_pixels, :diff_ratio])
        ),
      baseline: settings.baseline,
      updated: updated
    }
  end

  defp result_files(settings),
    do:
      for(
        kind <- ~w(expected actual diff),
        do: Path.join(settings.results, "#{settings.name}-#{kind}.png")
      )

  defp fail!(settings, nil, shot) do
    [_expected, actual, _diff] = result_files(settings)
    File.mkdir_p!(settings.results)
    File.write!(actual, shot.png)

    raise ArgumentError,
          "expect screenshot #{inspect(settings.name)} failed after #{settings.timeout}ms: " <>
            "the window never looked the same twice in a row (something is still changing; " <>
            "mask what moves or wait for it to settle); last capture #{actual}"
  end

  defp fail!(settings, mismatch, shot) do
    [expected, actual, diff] = result_files(settings)
    File.mkdir_p!(settings.results)
    File.write!(expected, mismatch.baseline)

    File.write!(
      actual,
      PNG.encode(mismatch.actual.pixels, mismatch.actual.width, mismatch.actual.height)
    )

    why =
      case mismatch.result do
        nil ->
          File.rm(diff)

          "the capture is #{size(mismatch.actual)} pixels, the baseline #{size(mismatch.expected)} " <>
            "(both at display scale #{scale_text(shot.scale)}: the window's size or layout changed); " <>
            "baseline #{settings.baseline}, expected #{expected}, actual #{actual}"

        result ->
          File.write!(diff, diff_png(mismatch.expected, mismatch.actual, settings))
          percent = :erlang.float_to_binary(result.diff_ratio * 100, decimals: 2)

          "#{result.diff_pixels} pixels (#{percent}%) differ from the baseline, " <>
            "#{allowed_text(result.allowed)} allowed (threshold #{settings.threshold}); " <>
            "baseline #{settings.baseline}, expected #{expected}, actual #{actual}, diff #{diff}"
      end

    raise ArgumentError,
          "expect screenshot #{inspect(settings.name)} failed after #{settings.timeout}ms: " <>
            why <>
            ". If the change is intended, update the baseline (update: true or " <>
            "GPUI_UPDATE_SCREENSHOTS=1)"
  end

  defp allowed_text(allowed) when is_integer(allowed), do: Integer.to_string(allowed)
  defp allowed_text(allowed), do: :erlang.float_to_binary(allowed / 1, decimals: 1)

  ## Pixels

  defp diff(expected, actual, limits) do
    %{width: width, height: height} = expected
    count = count_rows(expected.pixels, actual.pixels, width * 4, limits.max_delta, 0)
    total = width * height

    allowed =
      case {limits.pixels, limits.ratio} do
        {nil, nil} -> 0
        {pixels, nil} -> pixels
        {nil, ratio} -> ratio * total
        {pixels, ratio} -> min(pixels, ratio * total)
      end

    %{
      pass: count <= allowed,
      width: width,
      height: height,
      diff_pixels: count,
      diff_ratio: count / total,
      allowed: allowed
    }
  end

  defp count_rows(<<>>, <<>>, _stride, _max, count), do: count

  defp count_rows(expected, actual, stride, max, count) do
    <<e::binary-size(^stride), expected::binary>> = expected
    <<a::binary-size(^stride), actual::binary>> = actual
    count = if e == a, do: count, else: count_pixels(e, a, max, count)
    count_rows(expected, actual, stride, max, count)
  end

  defp count_pixels(<<>>, <<>>, _max, count), do: count

  defp count_pixels(<<same::32, e::binary>>, <<same::32, a::binary>>, max, count),
    do: count_pixels(e, a, max, count)

  defp count_pixels(<<r1, g1, b1, a1, e::binary>>, <<r2, g2, b2, a2, a::binary>>, max, count) do
    count = if delta({r1, g1, b1, a1}, {r2, g2, b2, a2}) > max, do: count + 1, else: count
    count_pixels(e, a, max, count)
  end

  # pixelmatch's color distance: the squared YIQ difference, alpha blended over white.
  defp delta(p1, p2) do
    {r1, g1, b1} = blend(p1)
    {r2, g2, b2} = blend(p2)
    y = luma(r1, g1, b1) - luma(r2, g2, b2)

    i =
      r1 * 0.59597799 - g1 * 0.27417610 - b1 * 0.32180189 -
        (r2 * 0.59597799 - g2 * 0.27417610 - b2 * 0.32180189)

    q =
      r1 * 0.21147017 - g1 * 0.52261711 + b1 * 0.31114694 -
        (r2 * 0.21147017 - g2 * 0.52261711 + b2 * 0.31114694)

    0.5053 * y * y + 0.299 * i * i + 0.1957 * q * q
  end

  defp blend({r, g, b, 255}), do: {r, g, b}

  defp blend({r, g, b, a}) do
    alpha = a / 255
    {255 + (r - 255) * alpha, 255 + (g - 255) * alpha, 255 + (b - 255) * alpha}
  end

  defp luma(r, g, b), do: r * 0.29889531 + g * 0.58662247 + b * 0.11448223

  # Red where the pixels differ, elsewhere the expected pixel's brightness faded to a
  # tenth over white.
  defp diff_png(expected, actual, limits) do
    pixels = diff_pixels(expected.pixels, actual.pixels, limits.max_delta, <<>>)
    PNG.encode(pixels, expected.width, expected.height)
  end

  defp diff_pixels(<<>>, <<>>, _max, acc), do: acc

  defp diff_pixels(<<r1, g1, b1, a1, e::binary>>, <<r2, g2, b2, a2, a::binary>>, max, acc) do
    p1 = {r1, g1, b1, a1}

    pixel =
      if p1 != {r2, g2, b2, a2} and delta(p1, {r2, g2, b2, a2}) > max do
        <<255, 0, 0, 255>>
      else
        value = round(255 + (luma(r1, g1, b1) - 255) * 0.1 * a1 / 255)
        <<value, value, value, 255>>
      end

    diff_pixels(e, a, max, <<acc::binary, pixel::binary>>)
  end

  # Paints `rects` ({x0, y0, x1, y1} pixels, clipped to the image) in the mask color.
  defp paint(image, []), do: image

  defp paint(%{width: width, height: height, pixels: pixels} = image, rects) do
    stride = width * 4

    rects =
      for {x0, y0, x1, y1} <- rects,
          rect = {max(x0, 0), max(y0, 0), min(x1, width), min(y1, height)},
          elem(rect, 2) > elem(rect, 0) and elem(rect, 3) > elem(rect, 1),
          do: rect

    rows =
      for y <- 0..(height - 1) do
        paint_row(binary_part(pixels, y * stride, stride), spans(rects, y))
      end

    %{image | pixels: IO.iodata_to_binary(rows)}
  end

  # The rects' {x0, x1} on row `y`, left to right.
  defp spans(rects, y),
    do: Enum.sort(for {x0, y0, x1, y1} <- rects, y >= y0 and y < y1, do: {x0, x1})

  defp paint_row(row, []), do: row

  defp paint_row(row, spans) do
    {parts, done} =
      Enum.reduce(spans, {[], 0}, fn {x0, x1}, {parts, done} ->
        x0 = max(x0, done)

        if x1 > x0,
          do:
            {[
               parts,
               binary_part(row, done * 4, (x0 - done) * 4),
               :binary.copy(@mask_color, x1 - x0)
             ], x1},
          else: {parts, done}
      end)

    [parts, binary_part(row, done * 4, byte_size(row) - done * 4)]
  end
end
