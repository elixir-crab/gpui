defmodule GPUI.DevServer.Launcher.Signal do
  @moduledoc false
  # Signals what the launcher started, process by process: never a process group (an
  # exited app's group id can be reused by an unrelated group before `kill` runs), never
  # the caller (a launched app's endpoint file could name it), pid 1 or anything that
  # isn't a pid.
  #
  # The operand always follows `--`. Without it, the procps `kill` of Ubuntu 24.04 (4.0.4,
  # Launchpad #2166756) keeps only a negative operand's first digit: `-TERM -1443247`
  # becomes kill(-1, SIGTERM), every process the user may signal.

  @doc """
  Asks `os_pids` to shut down cleanly (`SIGTERM` on Unix, `taskkill /T` without `/F` on
  Windows). Returns `:error` if Windows rejects graceful termination so callers can
  escalate immediately.
  """
  @spec terminate([integer() | String.t() | nil]) :: :ok | :error
  def terminate(os_pids) do
    statuses =
      for pid <- targets(os_pids) do
        case :os.type() do
          {:win32, _} ->
            {_out, status} = System.cmd("taskkill", ["/T", "/PID", pid], stderr_to_stdout: true)
            status

          _unix ->
            {_out, _status} =
              System.cmd("kill", ["-s", "TERM", "--", pid], stderr_to_stdout: true)

            0
        end
      end

    if Enum.all?(statuses, &(&1 == 0)), do: :ok, else: :error
  end

  @doc """
  Kills `os_pids` (the process the launcher started, and the application's process when
  the endpoint names another): `taskkill /F /T` on Windows, SIGKILL to the `targets/1`
  elsewhere.
  """
  @spec kill([integer() | String.t() | nil]) :: :ok
  def kill(os_pids) do
    for pid <- targets(os_pids) do
      case :os.type() do
        {:win32, _} ->
          System.cmd("taskkill", ["/F", "/T", "/PID", pid], stderr_to_stdout: true)

        _unix ->
          System.cmd("kill", ["-s", "KILL", "--", pid], stderr_to_stdout: true)
      end
    end

    :ok
  end

  @doc """
  The processes among `os_pids` that may be signalled, each once: positive pids other
  than 1 and the caller (`System.pid/0`).
  """
  @spec targets([integer() | String.t() | nil]) :: [String.t()]
  def targets(os_pids) do
    caller = String.to_integer(System.pid())

    os_pids
    |> Enum.map(&os_pid/1)
    |> Enum.reject(&(&1 in [nil, caller]))
    |> Enum.uniq()
    |> Enum.map(&Integer.to_string/1)
  end

  defp os_pid(pid) when is_integer(pid) and pid > 1, do: pid

  defp os_pid(pid) when is_binary(pid) do
    case Integer.parse(pid) do
      {pid, ""} -> os_pid(pid)
      _not_a_pid -> nil
    end
  end

  defp os_pid(_none), do: nil
end
