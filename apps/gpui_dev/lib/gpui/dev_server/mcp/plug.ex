defmodule GPUI.DevServer.MCP.Plug do
  @moduledoc false
  # The MCP Streamable HTTP transport at `/mcp`: JSON-RPC messages are POSTed and
  # answered with a JSON body (202 for notifications). There is no server-initiated
  # stream, so GET and DELETE are 405. Any other path returns 404.
  #
  # A browser `Origin` whose host isn't localhost is refused (403) before anything else.
  # Every `/mcp` request needs `Authorization: Bearer <token>`, passed in the plug's
  # options (never global application env). Request bodies are bounded, and JSON-RPC
  # batches are rejected with `-32600`.

  @behaviour Plug

  import Plug.Conn

  alias GPUI.DevServer.{Auth, MCP}

  @max_body 1_048_576

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["mcp"]} = conn, opts) do
    token = resolve_token(Keyword.get(opts, :token))

    cond do
      not local_origin?(conn) ->
        conn |> plain(403, "Forbidden origin\n") |> halt()

      not Auth.bearer?(conn, token) ->
        conn |> unauthorized() |> halt()

      not known_version?(conn) ->
        conn |> plain(400, "Unsupported MCP-Protocol-Version\n") |> halt()

      conn.method == "POST" ->
        conn |> post(opts, token) |> halt()

      true ->
        conn |> put_resp_header("allow", "POST") |> plain(405, "Method not allowed\n") |> halt()
    end
  end

  def call(conn, _opts), do: conn |> plain(404, "Not found\n") |> halt()

  defp post(conn, opts, token) do
    max_body = Keyword.get(opts, :max_body, @max_body)

    case read_body(conn, length: max_body, read_length: min(max_body, 65_536)) do
      {:ok, body, conn} -> respond(conn, decode(body), token)
      {:more, _partial, conn} -> plain(conn, 413, "Request too large\n")
      {:error, _reason} -> plain(conn, 400, "Unreadable body\n")
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> :parse_error
    end
  end

  defp respond(conn, :parse_error, _token),
    do: json(conn, 400, MCP.error(nil, -32_700, "parse error"))

  defp respond(conn, batch, _token) when is_list(batch),
    do: json(conn, 400, MCP.error(nil, -32_600, "JSON-RPC batches are not supported"))

  defp respond(conn, message, token) do
    case MCP.handle(message, token) do
      nil -> send_resp(conn, 202, "")
      reply -> json(conn, 200, reply)
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(body))
  end

  defp plain(conn, status, text) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, text)
  end

  defp unauthorized(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="gpui_dev"))
    |> plain(401, "Unauthorized: send Authorization: Bearer <token printed by mix gpui.server>\n")
  end

  defp known_version?(conn) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] -> true
      [version | _] -> version in MCP.versions()
    end
  end

  defp local_origin?(conn) do
    conn
    |> get_req_header("origin")
    |> Enum.all?(fn origin ->
      match?(
        %URI{scheme: scheme, host: host}
        when scheme in ["http", "https"] and host in ["localhost", "127.0.0.1", "::1", "[::1]"],
        URI.parse(origin)
      )
    end)
  end

  defp resolve_token(fun) when is_function(fun, 0), do: fun.()
  defp resolve_token(token), do: token
end
