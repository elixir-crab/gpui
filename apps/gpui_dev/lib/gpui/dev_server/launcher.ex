defmodule GPUI.DevServer.Launcher do
  @moduledoc false
  # Starts, stops and restarts application processes for the dev server. Each launched
  # application is a `GPUI.DevServer.Launcher.App` under a dynamic supervisor, named by
  # its handle in a registry.

  use Supervisor

  alias GPUI.DevServer.Launcher.{App, WindowsElixir}

  @registry GPUI.DevServer.Launcher.Registry
  @apps GPUI.DevServer.Launcher.Apps
  @default_command "mix run --no-halt"
  @default_timeout 120_000

  # On Unix, runs the command as `"$@"` (never interpolated into the script) so the app
  # is stopped (SIGTERM, then SIGKILL after 5 s) both when `stop` signals the wrapper and
  # when the server VM dies abruptly and closes stdin. Traps are installed before the app
  # and stdin watcher start; only the main shell signals `$app` while it is unreaped, and
  # both watcher and timer subshells are cleaned up as soon as `$app` exits.
  @unix_wrapper ~S"""
  exec 3<&0
  app=
  wrapper=$$
  done=0
  stopping=0
  pending=0
  interrupted=0
  killer=

  on_term() {
    interrupted=1
    [ -z "$app" ] && pending=1
    if [ "$done" -eq 0 ] && [ "$stopping" -eq 0 ] && [ -n "$app" ]; then
      stopping=1
      kill -s TERM "$app" 2>/dev/null
      (
        sleep 5
        kill -s USR1 "$wrapper" 2>/dev/null
      ) </dev/null >/dev/null 2>&1 &
      killer=$!
    fi
  }

  on_usr1() {
    interrupted=1
    if [ "$done" -eq 0 ] && [ -n "$app" ]; then
      kill -s KILL "$app" 2>/dev/null
    fi
  }

  trap on_term TERM
  trap on_usr1 USR1

  "$@" </dev/null 3<&- &
  app=$!
  [ "$pending" -eq 1 ] && on_term

  (
    IFS= read -r _ <&3
    kill -s TERM "$wrapper" 2>/dev/null
  ) >/dev/null 2>&1 &
  watcher=$!
  exec 3<&-

  while true; do
    interrupted=0
    wait "$app"
    status=$?
    [ "$interrupted" -eq 1 ] && continue
    done=1
    break
  done
  trap '' TERM USR1
  # KILL, because a TERM can be lost while a subshell is still starting.
  [ -n "$killer" ] && kill -s KILL "$killer" 2>/dev/null
  kill -s KILL "$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  [ -n "$killer" ] && wait "$killer" 2>/dev/null
  exit "$status"
  """

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: @registry},
        {DynamicSupervisor, name: @apps, strategy: :one_for_one}
      ],
      strategy: :one_for_all
    )
  end

  @doc "The command `launch/1` runs when none is given."
  @spec default_command() :: String.t()
  def default_command, do: @default_command

  @doc """
  Starts an application process and waits until its inspector endpoint answers.

  `spec` (string keys): `command` (a string split with `OptionParser.split/1`, or a list;
  default `mix run --no-halt`), `cwd` (default the server's), `env` (a map of extra
  environment variables), `headless` (`true` runs it with `GPUI_HEADLESS=1`), `name`
  (the handle; `app-N` otherwise), `timeout` (ms to wait for the endpoint). Returns the
  application's info; its `status` is still `starting` when the wait timed out.
  `restart/2` keeps all of these.
  """
  @spec launch(map()) :: {:ok, map()} | {:error, String.t()}
  def launch(spec) do
    with {:ok, run} <- run_spec(spec),
         {:ok, timeout} <- validate_timeout(spec["timeout"]),
         {:ok, name} <- parse_name(spec["name"]),
         {:ok, handle} <- free_handle(name),
         {:ok, pid} <- start_app(handle, run) do
      App.await_ready(pid, timeout)
    end
  end

  @doc "Stops the application `handle` (gracefully, then by force); its output is kept."
  @spec stop(String.t()) :: {:ok, map()} | {:error, String.t()}
  def stop(handle), do: with_app(handle, &App.stop/1)

  @doc "Stops and starts the application `handle` again with the same command."
  @spec restart(String.t(), timeout() | nil) :: {:ok, map()} | {:error, String.t()}
  def restart(handle, timeout \\ nil) do
    with {:ok, wait} <- validate_timeout(timeout) do
      with_app(handle, &restart_app(&1, wait))
    end
  end

  defp restart_app(pid, wait) do
    with {:ok, _stopped} <- App.stop(pid),
         :ok <- App.start_again(pid) do
      App.await_ready(pid, wait)
    end
  end

  @doc """
  The application's captured stdout/stderr: lines after mark `since` (the first `limit`
  of them), or the last `limit` lines without one. `next` is the mark to pass next time.
  """
  @spec output(String.t(), non_neg_integer() | nil, pos_integer() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def output(handle, since \\ nil, limit \\ nil) do
    with {:ok, since} <- validate_since(since),
         {:ok, limit} <- validate_limit(limit) do
      with_app(handle, &App.output(&1, since, limit))
    end
  end

  @doc "Every launched application's info, oldest first."
  @spec list() :: [map()]
  def list do
    @apps
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn {_, pid, _, _} ->
      try do
        [App.info(pid)]
      catch
        :exit, _gone -> []
      end
    end)
    |> Enum.sort_by(& &1.launched_at, DateTime)
  end

  @doc """
  The handle host tools act on when none is given: the most recently launched app that is
  still starting or running, else the most recently launched one.
  """
  @spec latest() :: {:ok, String.t()} | {:error, String.t()}
  def latest do
    case Enum.reverse(list()) do
      [] ->
        {:error, "no app has been launched; use launch first"}

      [newest | _] = apps ->
        live = Enum.find(apps, newest, &(&1.status in [:starting, :running]))
        {:ok, live.handle}
    end
  end

  @doc "The launched application `handle`'s info."
  @spec info(String.t()) :: {:ok, map()} | {:error, String.t()}
  def info(handle), do: with_app(handle, &{:ok, App.info(&1)})

  @doc "Forgets a launched application, stopping it first when it still runs."
  @spec remove(String.t()) :: :ok | {:error, String.t()}
  def remove(handle) do
    with_app(handle, fn pid ->
      App.stop(pid)
      DynamicSupervisor.terminate_child(@apps, pid)
      :ok
    end)
  end

  defp with_app(handle, fun) do
    case Registry.lookup(@registry, handle) do
      [{pid, _}] -> fun.(pid)
      [] -> {:error, "no launched app #{inspect(handle)}"}
    end
  catch
    :exit, {:noproc, _} -> {:error, "no launched app #{inspect(handle)}"}
  end

  defp start_app(handle, run) do
    child = {App, handle: handle, run: run, name: {:via, Registry, {@registry, handle}}}

    case DynamicSupervisor.start_child(@apps, child) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, _pid}} -> {:error, "an app named #{handle} is running"}
      {:error, reason} -> {:error, "can't start #{handle}: #{inspect(reason)}"}
    end
  end

  # A named handle may be reused once its earlier app stopped.
  defp free_handle(name) when is_binary(name) and name != "" do
    case info(name) do
      {:ok, %{status: status}} when status in [:exited, :stopped] -> remove(name)
      _other -> :ok
    end

    {:ok, name}
  end

  defp free_handle(_none) do
    taken = MapSet.new(list(), & &1.handle)
    {:ok, Enum.find_value(Stream.iterate(1, &(&1 + 1)), &free("app-#{&1}", taken))}
  end

  defp free(handle, taken), do: if(handle in taken, do: nil, else: handle)

  defp run_spec(spec) do
    with {:ok, [program | args] = argv} <- argv(spec["command"]),
         {:ok, cwd} <- parse_cwd(spec["cwd"]),
         {:ok, executable} <- executable(program, cwd),
         {:ok, env} <- env(spec["env"]),
         {:ok, env} <- headless(env, spec["headless"]) do
      {executable, args} = platform_command(executable, args, env)
      {:ok, %{cwd: cwd, argv: argv, executable: executable, args: args, env: env}}
    end
  end

  # On Unix, wraps the command in `@unix_wrapper` with arguments passed as argv so the app
  # stops if the server VM dies abruptly. On Windows, starts `elixir`/`mix` via erl.exe
  # directly (avoiding cmd.exe re-parsing quotes/parens) and other `.bat`/`.cmd` via cmd.
  defp platform_command(executable, args, env) do
    if match?({:win32, _}, :os.type()) do
      windows_batch(executable, args, env)
    else
      sh = System.find_executable("sh") || "/bin/sh"
      {sh, ["-c", @unix_wrapper, "gpui-app", executable | args]}
    end
  end

  defp windows_batch(executable, args, env) do
    cond do
      erl = WindowsElixir.command(executable, args, env) ->
        erl

      String.downcase(Path.extname(executable)) in [".bat", ".cmd"] ->
        {System.find_executable("cmd") || "cmd.exe", ["/c", executable | args]}

      true ->
        {executable, args}
    end
  end

  defp headless(env, headless) when headless in [nil, false], do: {:ok, env}
  defp headless(env, true), do: {:ok, Map.put(env, "GPUI_HEADLESS", "1")}
  defp headless(_env, _other), do: {:error, "headless must be true or false"}

  defp argv(nil), do: argv(@default_command)

  defp argv(command) when is_binary(command) do
    case String.trim(command) do
      "" -> {:error, "command must be a non-empty string or list of strings"}
      _non_empty -> split_command(command)
    end
  end

  defp argv([_ | _] = argv) do
    if Enum.all?(argv, &is_binary/1),
      do: {:ok, argv},
      else: {:error, "command must be a non-empty string or list of strings"}
  end

  defp argv(_other), do: {:error, "command must be a non-empty string or list of strings"}

  defp split_command(command) do
    {:ok, OptionParser.split(command)}
  rescue
    error in RuntimeError ->
      {:error, "command has invalid quoting: #{Exception.message(error)}"}
  end

  defp parse_cwd(nil), do: {:ok, Path.expand(File.cwd!())}

  defp parse_cwd(<<_, _::binary>> = dir) do
    cwd = Path.expand(dir)
    if File.dir?(cwd), do: {:ok, cwd}, else: {:error, "cwd: no such directory: #{cwd}"}
  end

  defp parse_cwd(_other), do: {:error, "cwd must be a non-empty string"}

  defp parse_name(nil), do: {:ok, nil}
  defp parse_name(<<_, _::binary>> = name), do: {:ok, name}
  defp parse_name(_other), do: {:error, "name must be a non-empty string"}

  defp executable(program, cwd) do
    found =
      if Path.type(program) == :relative and String.contains?(program, ["/", "\\"]),
        do: Path.expand(program, cwd) |> then(&if(File.regular?(&1), do: &1)),
        else: System.find_executable(program)

    if found, do: {:ok, found}, else: {:error, "command not found: #{program}"}
  end

  defp env(nil), do: {:ok, %{}}

  defp env(%{} = env) do
    if Enum.all?(env, fn {k, v} -> is_binary(k) and (is_binary(v) or is_nil(v)) end),
      do: {:ok, env},
      else: {:error, "env must map names to string values"}
  end

  defp env(_other), do: {:error, "env must map names to string values"}

  @doc false
  @spec validate_timeout(term()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def validate_timeout(nil), do: {:ok, @default_timeout}
  def validate_timeout(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  def validate_timeout(_other), do: {:error, "timeout must be a non-negative integer"}

  @doc false
  @spec validate_since(term()) :: {:ok, non_neg_integer() | nil} | {:error, String.t()}
  def validate_since(nil), do: {:ok, nil}
  def validate_since(mark) when is_integer(mark) and mark >= 0, do: {:ok, mark}
  def validate_since(_other), do: {:error, "since must be a non-negative integer"}

  @doc false
  @spec validate_limit(term()) :: {:ok, pos_integer()} | {:error, String.t()}
  def validate_limit(nil), do: {:ok, 200}
  def validate_limit(limit) when is_integer(limit) and limit > 0, do: {:ok, limit}
  def validate_limit(_other), do: {:error, "limit must be a positive integer"}
end
