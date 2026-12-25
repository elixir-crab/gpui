defmodule Mix.Tasks.Gpui.Smoke do
  @shortdoc "Replays recorded UI flows against a GPUI app"
  @moduledoc """
  Launches the app with inspection turned on (`GPUI_INSPECT=1`), replays each recorded
  flow (`GPUI.Inspector.Flow`) in name order against that single app instance, prints one
  line per flow and a summary, stops the app, and exits non-zero when any flow failed.

      mix gpui.smoke
      mix gpui.smoke smoke/save_profile.json --headless
      mix gpui.smoke flows/ --command "mix run --no-halt priv/app.exs" --junit _build/smoke.xml

  Paths are flow `.json` files or directories of them; without paths, `smoke/*.json`.
  Every flow in a run shares the same app instance, in name order. If the app dies during
  a flow, remaining flows fail immediately with that exit reason.

  ## Options

    * `--command CMD` — command to start the app (default `mix run --no-halt`)
    * `--cwd DIR` — working directory for the app (default: current directory)
    * `--env K=V` — extra environment variable for the app (repeatable)
    * `--headless` — start the app with `GPUI_HEADLESS=1`
    * `--timeout MS` — milliseconds to wait for the app to become drivable (default 120000)
    * `--step-timeout MS` — maximum milliseconds per step (default 60000)
    * `--junit PATH` — write a JUnit XML report to `PATH`
    * `--fail-fast` — stop after the first failing flow

  Masked input steps (`"secret": "<id>"`) read `GPUI_SECRET_<ID>` from the environment.
  """

  use Mix.Task

  alias GPUI.DevServer.{Launcher, Smoke}
  alias GPUI.Inspector.{Client, Flow}

  @switches [
    command: :string,
    cwd: :string,
    env: :keep,
    headless: :boolean,
    timeout: :integer,
    step_timeout: :integer,
    junit: :string,
    fail_fast: :boolean
  ]

  @handle "smoke"
  @default_timeout 120_000
  @default_step_timeout 60_000

  @impl Mix.Task
  def run(args) do
    {opts, paths} = parse_args!(args)

    flows =
      case Smoke.flow_files(paths, "smoke") do
        {:ok, files} -> files |> Enum.map(&load_flow!/1) |> Smoke.sort_flows()
        {:error, message} -> Mix.raise(message)
      end

    {:ok, sup} = Supervisor.start_link([Launcher], strategy: :one_for_one)

    try do
      endpoint = launch_app!(opts)

      results =
        try do
          run_flows(flows, endpoint, opts)
        after
          _ = Launcher.stop(@handle)
        end

      report!(results, opts)
    after
      if Process.alive?(sup), do: Supervisor.stop(sup)
    end
  end

  @doc false
  @spec parse_args!([String.t()]) :: {keyword(), [Path.t()]}
  def parse_args!(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, paths, []} ->
        validate_opts!(opts)
        {opts, paths}

      {_opts, _paths, [{flag, _val} | _]} ->
        Mix.raise("unknown or invalid option #{flag} for mix gpui.smoke")
    end
  end

  defp validate_opts!(opts) do
    if Keyword.get(opts, :timeout, @default_timeout) < 0,
      do: Mix.raise("--timeout must be 0 or more")

    if Keyword.get(opts, :step_timeout, @default_step_timeout) < 1,
      do: Mix.raise("--step-timeout must be 1 or more")

    Enum.each(Keyword.get_values(opts, :env), &parse_env_pair!/1)
  end

  defp parse_env_pair!(pair) do
    case String.split(pair, "=", parts: 2) do
      [key, value] when key != "" -> {key, value}
      _other -> Mix.raise("--env expects KEY=VALUE, got #{inspect(pair)}")
    end
  end

  defp load_flow!(file) do
    case Flow.load(file) do
      {:ok, flow} -> Map.put(flow, :file, file)
      {:error, message} -> Mix.raise(message)
    end
  end

  defp launch_app!(opts) do
    env = Map.new(Keyword.get_values(opts, :env), &parse_env_pair!/1)
    command = opts[:command] || Launcher.default_command()
    headless? = opts[:headless] == true
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    spec = %{
      "command" => command,
      "cwd" => opts[:cwd],
      "env" => env,
      "headless" => headless?,
      "name" => @handle,
      "timeout" => timeout
    }

    Mix.shell().info("Launching #{command}#{if headless?, do: " (headless)", else: ""}")

    case Launcher.launch(spec) do
      {:ok, %{status: :running, endpoint_file: file}} ->
        case Client.endpoint(file: file) do
          {:ok, endpoint} -> endpoint
          {:error, message} -> Mix.raise("the app didn't answer: #{message}")
        end

      {:ok, %{status: status}} ->
        _ = Launcher.stop(@handle)
        Mix.raise("the app is still #{status} after #{timeout} ms")

      {:error, message} ->
        Mix.raise("the app didn't start: #{message}")
    end
  end

  defp run_flows(flows, endpoint, opts) do
    shared = Smoke.shared_names(flows)
    step_timeout = Keyword.get(opts, :step_timeout, @default_step_timeout)
    fail_fast? = opts[:fail_fast] == true

    {results, _state} =
      Enum.reduce(flows, {[], :running}, fn flow, {acc, state} ->
        cond do
          fail_fast? and Enum.any?(acc, &(&1.status != :passed)) ->
            result = %{name: flow.name, file: flow.file, status: :not_run}
            {[result | acc], state}

          match?({:dead, _reason}, state) ->
            {:dead, reason} = state
            result = failed_result(flow, reason)
            print_flow(result, shared)
            {[result | acc], state}

          true ->
            {result, next_state} = run_one(flow, endpoint, step_timeout)
            print_flow(result, shared)
            {[result | acc], next_state}
        end
      end)

    Enum.reverse(results)
  end

  defp run_one(flow, endpoint, step_timeout) do
    args = %{
      "name" => flow.name,
      "steps" => Enum.map(flow.steps, &%{"cmd" => &1.cmd, "args" => &1.args}),
      "step_timeout" => step_timeout,
      "health" => true
    }

    case Client.request(endpoint, "run_flow", args) do
      {:ok, report} ->
        status = if Smoke.passed?(report), do: :passed, else: :failed
        result = %{name: flow.name, file: flow.file, status: status, report: report}
        {result, app_state(status == :failed)}

      {:error, message} ->
        case app_state(true) do
          {:dead, reason} ->
            {failed_result(flow, reason), {:dead, reason}}

          :running ->
            {failed_result(flow, message), :running}
        end
    end
  end

  defp failed_result(flow, error),
    do: %{name: flow.name, file: flow.file, status: :failed, error: error}

  # When a request failed, give the launcher port a short window to deliver its exit status
  # so a dying app isn't mistaken for a running one on the next flow.
  defp app_state(check_exit?) do
    if check_exit?, do: Process.sleep(150)

    case Launcher.info(@handle) do
      {:ok, %{status: :running}} ->
        :running

      {:ok, %{status: status, exit_status: code}} ->
        suffix = if is_integer(code), do: " (exit status #{code})", else: ""
        {:dead, "the app #{status}#{suffix}"}

      {:error, message} ->
        {:dead, message}
    end
  end

  defp print_flow(%{status: :passed, report: report} = result, shared) do
    label = Smoke.label(result, shared)
    Mix.shell().info("  ✓ #{label}  #{report["executed"]} steps, #{report["duration_ms"]} ms")
    Enum.each(Smoke.notes(result), &Mix.shell().info("    " <> &1))
  end

  defp print_flow(result, shared) do
    Mix.shell().info("  ✗ #{Smoke.label(result, shared)}")
    Enum.each(Smoke.failure_lines(result) ++ Smoke.notes(result), &Mix.shell().info("    " <> &1))
  end

  defp report!(results, opts) do
    if path = opts[:junit] do
      path = Path.expand(path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Smoke.junit(results))
      Mix.shell().info("JUnit report: #{path}")
    end

    Mix.shell().info("\nSummary")
    Enum.each(Smoke.summary_lines(results), &Mix.shell().info("  " <> &1))

    case Smoke.verdict(results) do
      :ok ->
        Mix.shell().info("\nAll #{length(results)} flow(s) passed.")

      {:error, failures} ->
        Mix.raise(
          IO.iodata_to_binary(["gpui.smoke failed:\n  ", Enum.intersperse(failures, "\n  ")])
        )
    end
  end
end
