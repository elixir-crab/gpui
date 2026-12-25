defmodule GPUI.Inspector.PNG do
  @moduledoc false
  # Reads and writes PNG images in plain Elixir (`:zlib` and binaries), so screenshots can
  # be compared wherever GPUI runs, with or without the native library.
  #
  # `decode/1` reads non-interlaced 8-bit grayscale, grayscale with alpha, RGB and RGBA
  # images (all row filters and tRNS transparency) into RGBA pixels; `encode/3` writes RGBA
  # pixels. Palette, 16-bit, interlaced, and damaged images return `{:error, reason}`.

  import Bitwise

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  @typedoc "Pixels as RGBA bytes, row after row from the top-left."
  @type image :: %{width: pos_integer(), height: pos_integer(), pixels: binary()}

  # Color type => bytes per pixel, at 8 bits a channel.
  @channels %{0 => 1, 2 => 3, 4 => 2, 6 => 4}

  @doc "The image in `png`, as RGBA pixels."
  @spec decode(binary()) :: {:ok, image()} | {:error, String.t()}
  def decode(<<@signature, chunks::binary>>) do
    with {:ok, found} <- chunks(chunks, %{ihdr: nil, idat: [], trns: nil}),
         {:ok, %{width: width, height: height, color: color, bpp: bpp}} <- header(found.ihdr),
         {:ok, key} <- transparency(found.trns, color),
         {:ok, data} <- inflate(found.idat),
         :ok <- data_size(data, (width * bpp + 1) * height),
         {:ok, raw} <- unfilter(data, width * bpp, bpp, height) do
      {:ok, %{width: width, height: height, pixels: rgba(raw, color, key)}}
    end
  end

  def decode(_other), do: {:error, "not a PNG"}

  @doc "As `decode/1`, raising `ArgumentError` on what it can't read."
  @spec decode!(binary()) :: image()
  def decode!(png) do
    case decode(png) do
      {:ok, image} -> image
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "A PNG of `width` × `height` RGBA `pixels`."
  @spec encode(binary(), pos_integer(), pos_integer()) :: binary()
  def encode(pixels, width, height)
      when is_binary(pixels) and byte_size(pixels) == width * height * 4 do
    stride = width * 4
    # Filter type 0 on every row: screenshots are flat enough that deflate alone does well.
    raw = for <<row::binary-size(^stride) <- pixels>>, do: [0, row]

    IO.iodata_to_binary([
      @signature,
      chunk("IHDR", <<width::32, height::32, 8, 6, 0, 0, 0>>),
      chunk("IDAT", :zlib.compress(raw)),
      chunk("IEND", "")
    ])
  end

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]

  ## Reading

  # The IHDR, tRNS and IDAT chunks' data (IDAT's gathered as iodata, in order), every
  # chunk's CRC checked.
  defp chunks(
         <<length::32, type::binary-size(4), data::binary-size(length), crc::32, rest::binary>>,
         found
       ) do
    cond do
      :erlang.crc32([type, data]) != crc -> {:error, "the PNG's #{type} chunk is corrupt"}
      type == "IHDR" -> chunks(rest, %{found | ihdr: data})
      type == "tRNS" -> chunks(rest, %{found | trns: data})
      type == "IDAT" -> chunks(rest, %{found | idat: [found.idat | data]})
      type == "IEND" and is_binary(found.ihdr) -> {:ok, found}
      type == "IEND" -> {:error, "the PNG has no IHDR chunk"}
      true -> chunks(rest, found)
    end
  end

  defp chunks(_rest, _found), do: {:error, "the PNG is cut short"}

  defp header(<<width::32, height::32, depth, color, 0, 0, interlace>>) do
    cond do
      width == 0 or height == 0 -> {:error, "the PNG is empty"}
      interlace != 0 -> {:error, "interlaced PNGs are not supported"}
      depth != 8 -> {:error, "#{depth}-bit PNGs are not supported (8-bit only)"}
      not is_map_key(@channels, color) -> {:error, "PNG color type #{color} is not supported"}
      true -> {:ok, %{width: width, height: height, color: color, bpp: @channels[color]}}
    end
  end

  defp header(_ihdr), do: {:error, "the PNG's IHDR chunk is malformed"}

  # Grayscale and RGB images may name one color transparent (16-bit fields, whatever the
  # depth); images with alpha may not.
  defp transparency(nil, _color), do: {:ok, nil}
  defp transparency(<<gray::16>>, 0), do: {:ok, gray}
  defp transparency(<<r::16, g::16, b::16>>, 2), do: {:ok, {r, g, b}}
  defp transparency(_trns, _color), do: {:error, "the PNG's tRNS chunk is malformed"}

  defp data_size(data, size) when byte_size(data) == size, do: :ok

  defp data_size(data, size) when byte_size(data) < size,
    do: {:error, "the PNG's image data is cut short"}

  defp data_size(_data, _size), do: {:error, "the PNG has more image data than its size"}

  defp inflate(idat) do
    {:ok, :zlib.uncompress(idat)}
  rescue
    ErlangError -> {:error, "the PNG's image data is corrupt"}
  end

  ## Row filters
  #
  # Bytes are added modulo 256 several at a time, as one integer (a row's, or a pixel's)
  # whose bytes can't carry into each other: the low seven bits of each are summed, then
  # the top bit is the carry xor both top bits.

  defp unfilter(data, stride, bpp, height) do
    bits = bpp * 8

    ctx = %{
      zero: :binary.copy(<<0>>, stride),
      row_bits: stride * 8,
      row_low: mask(0x7F, stride),
      row_high: mask(0x80, stride),
      bits: bits,
      low: mask(0x7F, bpp),
      high: mask(0x80, bpp),
      even: mask(0xFE, bpp)
    }

    rows(stride, data, ctx.zero, height, ctx, [])
  end

  defp mask(byte, count), do: :binary.decode_unsigned(:binary.copy(<<byte>>, count))

  defp rows(_stride, _data, _prev, 0, _ctx, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

  defp rows(_stride, <<filter, _::binary>>, _prev, _left, _ctx, acc) when filter > 4,
    do: {:error, "row #{length(acc) + 1} of the PNG has unknown filter type #{filter}"}

  defp rows(stride, data, prev, left, ctx, acc) do
    <<filter, row::binary-size(^stride), rest::binary>> = data
    line = row(filter, row, prev, ctx)
    rows(stride, rest, line, left - 1, ctx, [line | acc])
  end

  defp row(0, row, _prev, _ctx), do: row

  defp row(1, row, _prev, ctx), do: sub(ctx.bits, row, 0, ctx, <<>>)

  defp row(2, row, prev, %{zero: prev}), do: row

  defp row(2, row, prev, ctx) do
    sum =
      add(:binary.decode_unsigned(row), :binary.decode_unsigned(prev), ctx.row_low, ctx.row_high)

    <<sum::size(ctx.row_bits)>>
  end

  defp row(3, row, prev, ctx), do: average(ctx.bits, row, prev, 0, ctx, <<>>)
  defp row(4, row, prev, ctx), do: paeth(ctx.bits, row, prev, 0, 0, <<>>)

  defp add(x, y, low, high), do: bxor((x &&& low) + (y &&& low), bxor(x, y) &&& high)

  # Sub: each byte plus the one a pixel to its left.
  defp sub(_bits, <<>>, _left, _ctx, acc), do: acc

  defp sub(bits, data, left, ctx, acc) do
    <<f::size(^bits), rest::binary>> = data
    x = add(f, left, ctx.low, ctx.high)
    sub(bits, rest, x, ctx, <<acc::binary, x::size(bits)>>)
  end

  # Average: plus the floor of the mean of the left and upper bytes, which (left and up) +
  # (left xor up with each low bit cleared) / 2 gives bytewise.
  defp average(_bits, <<>>, _ups, _left, _ctx, acc), do: acc

  defp average(bits, data, ups, left, ctx, acc) do
    <<f::size(^bits), rest::binary>> = data
    <<up::size(^bits), ups::binary>> = ups
    mean = (left &&& up) + ((bxor(left, up) &&& ctx.even) >>> 1)
    x = add(f, mean, ctx.low, ctx.high)
    average(bits, rest, ups, x, ctx, <<acc::binary, x::size(bits)>>)
  end

  # Paeth: plus whichever of left, up and upper-left is closest to left + up - upper-left.
  defp paeth(_bits, <<>>, _ups, _left, _corner, acc), do: acc

  defp paeth(bits, data, ups, left, corner, acc) do
    <<f::size(^bits), rest::binary>> = data
    <<up::size(^bits), ups::binary>> = ups
    x = paeth_pixel(f, left, up, corner, bits - 8, 0)
    paeth(bits, rest, ups, x, up, <<acc::binary, x::size(bits)>>)
  end

  defp paeth_pixel(_f, _a, _b, _c, shift, acc) when shift < 0, do: acc

  defp paeth_pixel(f, a, b, c, shift, acc) do
    byte =
      (f >>> shift) + predictor(a >>> shift &&& 255, b >>> shift &&& 255, c >>> shift &&& 255)

    paeth_pixel(f, a, b, c, shift - 8, acc <<< 8 ||| (byte &&& 255))
  end

  defp predictor(a, b, c) do
    pa = abs(b - c)
    pb = abs(a - c)
    pc = abs(a + b - 2 * c)

    cond do
      pa <= pb and pa <= pc -> a
      pb <= pc -> b
      true -> c
    end
  end

  # `key`: the color tRNS makes transparent, if any.
  defp rgba(raw, 6, nil), do: raw
  defp rgba(raw, 4, nil), do: for(<<v, a <- raw>>, into: <<>>, do: <<v, v, v, a>>)
  defp rgba(raw, 2, nil), do: for(<<r, g, b <- raw>>, into: <<>>, do: <<r, g, b, 255>>)
  defp rgba(raw, 0, nil), do: for(<<v <- raw>>, into: <<>>, do: <<v, v, v, 255>>)

  defp rgba(raw, 2, {kr, kg, kb}) do
    for <<r, g, b <- raw>>, into: <<>> do
      <<r, g, b, if(r == kr and g == kg and b == kb, do: 0, else: 255)>>
    end
  end

  defp rgba(raw, 0, key),
    do: for(<<v <- raw>>, into: <<>>, do: <<v, v, v, if(v == key, do: 0, else: 255)>>)
end
