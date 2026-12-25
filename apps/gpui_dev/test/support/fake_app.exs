# A tiny stand-in for a GPUI application started with GPUI_INSPECT=1: prints a line,
# serves the inspector protocol on 127.0.0.1 and announces it in GPUI_INSPECT_FILE.
# Handles SIGTERM cleanly (printing "fake app stopping" and, with FAKE_APP_SIGNAL_GROUP=1,
# signalling its own process group first). `echo` returns its arguments; `getenv` an
# environment variable; `specs` returns minimal command specs.

{:ok, socket} =
  :gen_tcp.listen(0, [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

{:ok, port} = :inet.port(socket)
token = "fake-token"
inspect_file = System.fetch_env!("GPUI_INSPECT_FILE")

IO.puts("fake app booting")

defmodule FakeApp.SignalHandler do
  @behaviour :gen_event

  @impl :gen_event
  def init({file, _old}), do: {:ok, file}

  @impl :gen_event
  def handle_event(:sigterm, file) do
    # stdout may already be closed (EPIPE) if the server VM was SIGKILLed.
    try do
      IO.puts("fake app stopping")
    catch
      _, _ -> :ok
    end

    if System.get_env("FAKE_APP_SIGNAL_GROUP") == "1" do
      {pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])
      pgid = String.trim(pgid)
      server_pgid = System.get_env("FAKE_APP_SERVER_PGID")

      if pgid != "" and pgid != server_pgid,
        do: System.cmd("kill", ["-s", "TERM", "--", "-" <> pgid])
    end

    File.rm(file)
    System.stop()
    :remove_handler
  end

  def handle_event(_event, file), do: {:ok, file}

  @impl :gen_event
  def handle_call(_request, file), do: {:ok, :ok, file}

  @impl :gen_event
  def handle_info(_info, file), do: {:ok, file}

  @impl :gen_event
  def terminate(_reason, _file), do: :ok
end

unless match?({:win32, _}, :os.type()) do
  :ok =
    :gen_event.swap_handler(
      :erl_signal_server,
      {:erl_signal_handler, []},
      {FakeApp.SignalHandler, inspect_file}
    )
end

File.write!(
  inspect_file,
  JSON.encode!(%{
    port: port,
    token: token,
    app: "FakeLaunchedApp",
    os_pid: System.pid(),
    cwd: File.cwd!(),
    started_at: DateTime.utc_now() |> DateTime.to_iso8601()
  })
)

IO.puts("fake app ready")

defmodule FakeApp do
  def serve(client, token) do
    case :gen_tcp.recv(client, 0) do
      {:ok, line} ->
        reply = line |> JSON.decode!() |> reply(token)
        :gen_tcp.send(client, [JSON.encode!(reply), "\n"])
        serve(client, token)

      {:error, _closed} ->
        :ok
    end
  end

  def reply(%{"token" => token, "cmd" => "echo", "args" => args}, token),
    do: %{ok: true, result: args}

  def reply(%{"token" => token, "cmd" => "getenv", "args" => %{"name" => name}}, token),
    do: %{ok: true, result: %{value: System.get_env(name)}}

  def reply(%{"token" => token, "cmd" => "specs"}, token) do
    %{
      ok: true,
      result: [
        %{
          name: "echo",
          description: "Echo arguments.",
          args: %{"type" => "object", "properties" => %{}}
        }
      ]
    }
  end

  def reply(%{"token" => token, "cmd" => "run_flow", "args" => args}, token) do
    steps = args["steps"] || []
    if Enum.any?(steps, &(&1["args"]["target"] == "fake-crash")), do: System.halt(3)

    if order_file = System.get_env("FAKE_APP_ORDER_FILE") do
      File.write!(order_file, "#{System.pid()}:#{args["name"]}\n", [:append])
    end

    failed =
      steps
      |> Enum.with_index(1)
      |> Enum.find_value(fn {step, index} ->
        case step["args"] do
          %{"target" => "fake-fail"} ->
            %{
              index: index,
              cmd: step["cmd"],
              args: step["args"],
              error: "fake failure <with & \"special\" \x00 chars>"
            }

          _ok ->
            nil
        end
      end)

    findings =
      if Enum.any?(steps, &(&1["args"]["target"] == "fake-warn")),
        do: [%{level: "warning", message: "1 warning logged during the flow, first: heads up"}],
        else: []

    %{
      ok: true,
      result: %{
        name: args["name"],
        passed: failed == nil,
        steps: length(steps),
        executed: if(failed, do: failed.index, else: length(steps)),
        failed: failed,
        health: %{checked: true, findings: findings},
        duration_ms: 4
      }
    }
  end

  def reply(_request, _token), do: %{ok: false, error: "unknown command"}

  def accept(socket, token) do
    {:ok, client} = :gen_tcp.accept(socket)
    spawn(fn -> serve(client, token) end) |> then(&:gen_tcp.controlling_process(client, &1))
    accept(socket, token)
  end
end

FakeApp.accept(socket, token)
