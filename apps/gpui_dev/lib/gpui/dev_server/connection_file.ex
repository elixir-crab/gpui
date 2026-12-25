defmodule GPUI.DevServer.ConnectionFile do
  @moduledoc false
  # Owns the running dev server's connection info and optional connection file: queries the
  # bound Bandit port, writes the JSON file owner-only from birth and atomically on Unix,
  # and removes it on normal shutdown. The bearer token is passed as a zero-arity function
  # and never stored verbatim in process state or crash reports.

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec info(GenServer.server()) :: GPUI.DevServer.info()
  def info(server \\ __MODULE__), do: GenServer.call(server, :info)

  @impl GenServer
  def init(opts) do
    http_server = Keyword.fetch!(opts, :http_server)
    token_fn = Keyword.fetch!(opts, :token)
    file = Keyword.get(opts, :file)
    default_file? = Keyword.get(opts, :default_file?, false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(http_server)
    base = "http://127.0.0.1:#{port}"

    state = %{
      port: port,
      token_fn: token_fn,
      url: base,
      mcp_url: base <> "/mcp",
      file: file
    }

    if file, do: write_file!(state, default_file?)

    # Trap exits only after any Unix helper commands in `write_file!/2` finish, so
    # `terminate/2` removes the connection file on normal supervisor shutdown.
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:info, _from, state) do
    info = %{
      port: state.port,
      token: state.token_fn.(),
      url: state.url,
      mcp_url: state.mcp_url,
      file: state.file
    }

    {:reply, info, state}
  end

  @impl GenServer
  def format_status(status) do
    Map.update(status, :state, nil, &redact_state/1)
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.file, do: remove_own_file(state)
    :ok
  end

  defp redact_state(%{} = state), do: Map.drop(state, [:token, :token_fn])
  defp redact_state(other), do: other

  defp write_file!(state, default_file?) do
    dir = Path.dirname(state.file)

    if default_file?,
      do: ensure_owner_dir!(dir),
      else: File.mkdir_p!(dir)

    payload =
      JSON.encode!(%{
        url: state.url,
        mcp_url: state.mcp_url,
        token: state.token_fn.(),
        port: state.port,
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    atomic_private_write!(state.file, payload)
  end

  defp ensure_owner_dir!(dir) do
    File.mkdir_p!(dir)

    unless match?({:win32, _}, :os.type()) do
      %{uid: owner} = File.stat!(dir)
      verify_dir_owner!(dir, owner)
      File.chmod!(dir, 0o700)
    end
  end

  defp verify_dir_owner!(dir, owner) do
    with {out, 0} <- System.cmd("id", ["-u"], stderr_to_stdout: true),
         {uid, ""} when uid != owner <- Integer.parse(String.trim(out)) do
      raise "refusing to use dev server directory #{dir}: owned by uid #{owner}, expected #{uid}"
    else
      _match_or_unknown -> :ok
    end
  end

  # Creates a temporary file with mode 0600 from birth on Unix (without mutating the VM
  # umask or placing secrets in argv), writes the payload, and renames it into place.
  defp atomic_private_write!(path, payload) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    tmp = Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{suffix}.tmp")

    try do
      unless match?({:win32, _}, :os.type()) do
        case System.cmd("sh", ["-c", ~S(umask 077 && set -C && : > "$1"), "--", tmp],
               stderr_to_stdout: true
             ) do
          {_out, 0} -> :ok
          {out, code} -> raise "could not create #{tmp} (exit #{code}): #{out}"
        end
      end

      File.write!(tmp, payload)
      File.rename!(tmp, path)
    after
      _ = File.rm(tmp)
    end
  end

  # Only remove the file if it still describes this server run.
  defp remove_own_file(%{file: file, port: port, token_fn: token_fn}) do
    token = token_fn.()

    with {:ok, raw} <- File.read(file),
         {:ok, %{"port" => ^port, "token" => ^token}} <- JSON.decode(raw) do
      _ = File.rm(file)
    else
      _other -> :ok
    end
  end
end
