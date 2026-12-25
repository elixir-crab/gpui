defmodule GPUI.TestSupport.DevServer.FakeInspector do
  @moduledoc false
  # A stand-in for a running application's inspector endpoint (`GPUI.Inspector.Server`):
  # one JSON object per line each way, with a token, announced by an endpoint file. Each
  # request is sent to the owner as `{:inspector_request, cmd, args}` and answered by
  # `handler.(cmd, args)` (`{:ok, result}` or `{:error, message}`).

  @spec start((String.t(), map() -> {:ok, term()} | {:error, String.t()}), keyword()) :: map()
  def start(handler, opts \\ []) do
    owner = self()
    app = Keyword.get(opts, :app, "FakeApp#{System.unique_integer([:positive])}")
    token = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    started_at = Keyword.get_lazy(opts, :started_at, &DateTime.utc_now/0)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)

    file =
      Keyword.get_lazy(opts, :file, fn ->
        Path.join(GPUI.Inspector.Server.directory(), "test-#{app}.json")
      end)

    File.mkdir_p!(Path.dirname(file))

    File.write!(
      file,
      JSON.encode!(%{
        port: port,
        token: token,
        app: app,
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.to_iso8601(started_at)
      })
    )

    pid = spawn(fn -> accept(socket, token, handler, owner) end)
    :gen_tcp.controlling_process(socket, pid)
    %{app: app, file: file, port: port, pid: pid, socket: socket}
  end

  @spec stop(map()) :: :ok
  def stop(fake) do
    File.rm(fake.file)
    Process.exit(fake.pid, :kill)
    :gen_tcp.close(fake.socket)
    :ok
  end

  defp accept(socket, token, handler, owner) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        serve(client, token, handler, owner)
        accept(socket, token, handler, owner)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(client, token, handler, owner) do
    case :gen_tcp.recv(client, 0) do
      {:ok, line} ->
        reply = line |> JSON.decode!() |> answer(token, handler, owner)
        :gen_tcp.send(client, [JSON.encode!(reply), "\n"])
        serve(client, token, handler, owner)

      {:error, _closed} ->
        :gen_tcp.close(client)
    end
  end

  defp answer(%{"token" => token} = request, token, handler, owner) do
    send(owner, {:inspector_request, request["cmd"], request["args"]})

    case handler.(request["cmd"], request["args"]) do
      {:ok, result} -> %{ok: true, result: result}
      {:error, message} -> %{ok: false, error: message}
    end
  end

  defp answer(_request, _token, _handler, _owner), do: %{ok: false, error: "wrong token"}
end
