defmodule GPUI.Dev.PowerShell do
  @moduledoc false

  @termination_timeout 1_000

  @doc """
  Runs `script` with the extra environment `env`. Returns `:error` when the
  executables are missing, startup fails, output is not UTF-8, or the script
  fails or exceeds `timeout` ms. Process-tree termination gets an additional
  bounded #{@termination_timeout} ms; ports are always closed afterward.
  """
  @spec run(String.t(), [{String.t(), String.t()}], non_neg_integer()) ::
          {:ok, String.t()} | :error
  def run(script, env, timeout) do
    case {System.find_executable("powershell"), System.find_executable("taskkill")} do
      {nil, _taskkill} -> :error
      {_powershell, nil} -> :error
      {powershell, taskkill} -> start(powershell, taskkill, script, env, timeout)
    end
  end

  defp start(powershell, taskkill, script, env, timeout) do
    encoded =
      ("$ProgressPreference = 'SilentlyContinue'\n" <> script)
      |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
      |> Base.encode64()

    port =
      Port.open({:spawn_executable, powershell}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
        env:
          Enum.map(env, fn {name, value} ->
            {String.to_charlist(name), String.to_charlist(value)}
          end)
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    collect({port, os_pid, taskkill}, System.monotonic_time(:millisecond) + timeout, [])
  rescue
    ErlangError -> :error
  end

  defp collect({port, _os_pid, _taskkill} = process, deadline, output) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      timed_out(process)
    else
      receive do
        {^port, {:data, data}} ->
          collect(process, deadline, [output, data])

        {^port, {:exit_status, 0}} ->
          validate_output(output)

        {^port, {:exit_status, _failed}} ->
          :error
      after
        remaining -> timed_out(process)
      end
    end
  end

  defp validate_output(output) do
    output = IO.iodata_to_binary(output)
    if String.valid?(output), do: {:ok, output}, else: :error
  end

  defp timed_out(process) do
    terminate(process)
    :error
  end

  defp terminate({port, os_pid, taskkill}) do
    kill_process_tree(os_pid, taskkill)
  after
    close_and_flush(port)
  end

  defp kill_process_tree(nil, _taskkill), do: :ok

  defp kill_process_tree(os_pid, taskkill) do
    port =
      Port.open({:spawn_executable, taskkill}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: ["/F", "/T", "/PID", Integer.to_string(os_pid)]
      ])

    try do
      await_termination(port, System.monotonic_time(:millisecond) + @termination_timeout)
    after
      close_and_flush(port)
    end
  rescue
    ErlangError -> :ok
  end

  defp await_termination(port, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      receive do
        {^port, {:data, _data}} -> await_termination(port, deadline)
        {^port, {:exit_status, _status}} -> :ok
      after
        remaining -> :ok
      end
    else
      :ok
    end
  end

  defp close_and_flush(port) do
    close_port(port)
    flush(port)
  end

  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end
end
