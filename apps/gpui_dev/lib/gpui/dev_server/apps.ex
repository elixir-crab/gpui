defmodule GPUI.DevServer.Apps do
  @moduledoc false
  # The applications the dev server can reach: the ones it launched and any other running
  # application started with `GPUI_INSPECT=1`, and how an `app` argument picks one.

  alias GPUI.DevServer.Launcher
  alias GPUI.Inspector.Client

  @doc """
  Every known application, launched ones first. An application the server didn't launch
  has its OS pid as its handle.
  """
  @spec list() :: [map()]
  def list do
    launched = Launcher.list()
    files = MapSet.new(launched, & &1.endpoint_file)

    discovered =
      for endpoint <- Client.endpoints(), endpoint["file"] not in files do
        %{
          handle: to_string(endpoint["os_pid"]),
          status: :running,
          launched: false,
          app: endpoint["app"],
          os_pid: endpoint["os_pid"],
          cwd: endpoint["cwd"],
          started_at: endpoint["started_at"],
          endpoint_file: endpoint["file"]
        }
      end

    Enum.map(launched, &Map.put(&1, :launched, true)) ++ discovered
  end

  @doc """
  The inspector endpoint for `app`: a launched app's handle, an OS pid, or part of an
  application module's name; the most recently started running application when `nil`.
  """
  @spec endpoint(String.t() | nil) :: {:ok, Client.endpoint()} | {:error, String.t()}
  def endpoint(app) when app in [nil, ""], do: Client.endpoint()

  def endpoint(app) when is_binary(app) do
    case Launcher.info(app) do
      {:ok, %{status: :running, endpoint_file: file}} ->
        Client.endpoint(file: file)

      {:ok, %{status: status, handoff: %{message: handoff}}} ->
        {:error, "#{app} is #{status}: #{handoff}"}

      {:ok, %{status: status}} ->
        {:error, "#{app} is #{status}; see the output tool, or launch/restart it"}

      {:error, _not_launched} ->
        if app =~ ~r/^\d+$/, do: Client.endpoint(pid: app), else: Client.endpoint(app: app)
    end
  end

  def endpoint(other), do: endpoint(to_string(other))
end
