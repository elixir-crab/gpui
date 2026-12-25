defmodule GPUI.DevServer.MCP do
  @moduledoc false
  # Model Context Protocol (JSON-RPC 2.0) message handling for the dev server's tools.
  # Transport-independent: `handle/2` takes one decoded message (and optional bearer token
  # to scrub from errors) and returns the response, or `nil` for notifications and responses.

  alias GPUI.DevServer.Tools

  @versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

  @instructions """
  Drive and inspect running GPUI desktop apps (Elixir apps rendered natively by Zed's GPUI).
  Typical loop: `launch` an app (or use one already running, see `apps`), then `windows`,
  `tree` or `find` to see what is on screen, act with `click`/`fill`/`type`/`press`/`drag`/`scroll`
  (each reports the events it caused and an `effect` verdict), `wait_for` or `expect` a result,
  and `screenshot` to look at it. `output` shows the app's stdout/stderr (compile errors,
  crashes), `logs` its Logger messages. Every app tool takes an optional `app` handle;
  the most recently started app is the default.
  """

  @doc "Protocol versions this server speaks, newest first."
  @spec versions() :: [String.t()]
  def versions, do: @versions

  @doc "Handles one JSON-RPC message."
  @spec handle(term(), String.t() | nil) :: map() | nil
  def handle(message, token \\ nil)

  def handle(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = message, token)
      when is_binary(method) do
    case request(method, message["params"] || %{}, token) do
      {:ok, result} -> %{"jsonrpc" => "2.0", "id" => id, "result" => result}
      {:error, code, text} -> error(id, code, scrub_token(text, token))
    end
  end

  # Notifications (`notifications/initialized`, `notifications/cancelled`, ...) and
  # responses to requests this server never sends need no answer.
  def handle(%{"jsonrpc" => "2.0", "method" => method}, _token) when is_binary(method), do: nil

  def handle(%{"jsonrpc" => "2.0", "id" => _id} = message, _token)
      when not is_map_key(message, "method"),
      do: nil

  def handle(message, _token), do: error(id(message), -32_600, "invalid JSON-RPC 2.0 request")

  @doc "A JSON-RPC error response."
  @spec error(term(), integer(), String.t()) :: map()
  def error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp id(%{"id" => id}), do: id
  defp id(_message), do: nil

  defp request("initialize", %{} = params, _token) do
    requested = params["protocolVersion"]

    {:ok,
     %{
       "protocolVersion" => if(requested in @versions, do: requested, else: hd(@versions)),
       "capabilities" => %{"tools" => %{"listChanged" => false}},
       "serverInfo" => %{"name" => "gpui_dev", "version" => version()},
       "instructions" => @instructions
     }}
  end

  defp request("initialize", _params, _token),
    do: {:error, -32_602, "initialize params must be an object"}

  defp request("ping", _params, _token), do: {:ok, %{}}
  defp request("tools/list", _params, _token), do: {:ok, %{"tools" => Tools.list()}}

  defp request("tools/call", params, token) do
    case params do
      %{"name" => name, "arguments" => %{} = arguments} when is_binary(name) ->
        tool_call(name, arguments, token)

      %{"name" => name} when is_binary(name) and not is_map_key(params, "arguments") ->
        tool_call(name, %{}, token)

      _invalid ->
        {:error, -32_602, "tools/call needs a tool name and an arguments object"}
    end
  end

  defp request(method, _params, _token), do: {:error, -32_601, "method not found: #{method}"}

  defp tool_call(name, arguments, token) do
    case Tools.call(name, arguments) do
      {:ok, content} ->
        {:ok, %{"content" => content, "isError" => false}}

      {:error, text} ->
        tool_error(text, token)

      :unknown ->
        {:error, -32_602, "unknown tool: #{name}"}
    end
  catch
    kind, reason ->
      banner = Exception.format_banner(kind, reason, __STACKTRACE__)
      tool_error("tool #{name} failed: #{banner}", token)
  end

  defp tool_error(text, token) do
    {:ok,
     %{"content" => [%{"type" => "text", "text" => scrub_token(text, token)}], "isError" => true}}
  end

  defp scrub_token(text, token) when is_binary(text) and is_binary(token) and token != "",
    do: String.replace(text, token, "[redacted]")

  defp scrub_token(text, _token), do: text

  defp version, do: to_string(Application.spec(:gpui_dev, :vsn) || "dev")
end
