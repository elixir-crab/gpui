defmodule GPUI.DevServer.Auth do
  @moduledoc false
  # Per-run bearer-token authentication for `mix gpui.server`.

  import Plug.Conn

  @spec generate_token() :: String.t()
  def generate_token,
    do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc """
  Whether `given` matches `expected`, compared in constant time. An unset or empty
  expected token matches nothing.
  """
  @spec valid?(term(), term()) :: boolean()
  def valid?(given, expected)
      when is_binary(given) and is_binary(expected) and expected != "",
      do: Plug.Crypto.secure_compare(given, expected)

  def valid?(_given, _expected), do: false

  @doc "Whether the request carries `Authorization: Bearer <expected>`."
  @spec bearer?(Plug.Conn.t(), term()) :: boolean()
  def bearer?(conn, expected) do
    expected = if is_function(expected, 0), do: expected.(), else: expected

    case get_req_header(conn, "authorization") do
      ["Bearer " <> given | _] -> valid?(String.trim(given), expected)
      _missing_or_other -> false
    end
  end
end
