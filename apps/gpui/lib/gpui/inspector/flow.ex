defmodule GPUI.Inspector.Flow do
  @moduledoc """
  Recorded UI flows for replaying against a running GPUI application.

  A flow is a JSON object whose steps are `GPUI.Inspector.Server` commands and arguments:

  ```json
  {
    "name": "save profile",
    "steps": [
      {"cmd": "fill", "args": {"target": "display-name", "text": "Grace Hopper"}},
      {"cmd": "click", "args": {"target": {"role": "button", "name": "Save"}}},
      {"cmd": "expect", "args": {"target": {"text": "Saved"}, "visible": true}}
    ]
  }
  ```

  Record a flow on a running app with `record_start` / `record_stop` (through
  `mix gpui.inspect` or the MCP server), save it with `write!/2`, load it with `load/1`
  or `parse/2`, and replay it with `run/3` or `mix gpui.smoke`.

  Steps entered into a masked `GPUI.UI.input/1` are recorded with `"secret": "<id>"`
  instead of their text. On replay, `run/3` reads `GPUI_SECRET_<ID>` from the
  environment (upper-cased, non-alphanumeric runs replaced with `_`) and scrubs secret
  values from errors and health findings.
  """

  alias GPUI.Inspector
  alias GPUI.Inspector.{Locator, Log, Server}

  @typedoc "A validated flow: its name and steps (`cmd` and string-keyed `args`)."
  @type t :: %{name: String.t(), steps: [%{cmd: String.t(), args: map()}]}

  @typedoc "One health finding: `failure` fails the run; `warning` and `note` do not."
  @type finding :: %{level: String.t(), message: String.t()}

  @typedoc "What `run/3` reports."
  @type report :: %{
          name: String.t(),
          passed: boolean(),
          steps: non_neg_integer(),
          executed: non_neg_integer(),
          failed: nil | %{index: pos_integer(), cmd: String.t(), args: map(), error: String.t()},
          health: %{checked: boolean(), findings: [finding()]},
          duration_ms: non_neg_integer()
        }

  @recorded ~w(
    click dblclick hover move down up drag scroll scroll_to
    press type fill clear check uncheck select_option focus blur
    wait_for expect
  )
  @ignored ~w(
    windows aria_snapshot find layout tree at assigns events
    screenshot logs capabilities specs
  )
  @meta ~w(record_start record_stop run_flow)
  @secret_commands ~w(fill type press expect)
  @target_keys ~w(target from to into query)
  @step_margin_ms 5_000

  @doc false
  @spec recorded_commands() :: [String.t()]
  def recorded_commands, do: @recorded

  @doc false
  @spec ignored_commands() :: [String.t()]
  def ignored_commands, do: @ignored

  @doc false
  @spec meta_commands() :: [String.t()]
  def meta_commands, do: @meta

  @doc false
  @spec recordable?(String.t()) :: boolean()
  def recordable?(cmd) when is_binary(cmd), do: cmd in @recorded
  def recordable?(_other), do: false

  @doc false
  @spec secret_capable?(String.t(), map()) :: boolean()
  def secret_capable?("fill", %{"text" => text}) when is_binary(text), do: true
  def secret_capable?("type", %{"text" => text}) when is_binary(text), do: true

  def secret_capable?("press", %{"key" => key} = args) when is_binary(key) do
    mods = if is_list(args["modifiers"]), do: args["modifiers"], else: []
    Inspector.text_producing_key?(key, mods)
  end

  def secret_capable?("expect", %{"value" => value}) when not is_nil(value), do: true
  def secret_capable?(_cmd, _args), do: false

  @doc false
  @spec secret_target(String.t(), map()) :: term()
  def secret_target("type", args), do: args["into"]
  def secret_target(_cmd, args), do: args["target"]

  @doc false
  @spec secret_key(String.t() | nil, term()) :: String.t()
  def secret_key(id, _target) when is_binary(id) and id != "", do: id

  def secret_key(_id, target) when is_binary(target) do
    case String.trim_leading(target, "#") do
      "" -> "secret"
      trimmed -> trimmed
    end
  end

  def secret_key(_id, %{"test_id" => id}) when is_binary(id) and id != "", do: id
  def secret_key(_id, _target), do: "secret"

  @doc false
  @spec redact_step_args(String.t(), map(), String.t()) :: map()
  def redact_step_args("press", args, key),
    do: args |> Map.delete("key") |> Map.put("secret", key)

  def redact_step_args("expect", args, key),
    do: args |> Map.delete("value") |> Map.put("secret", key)

  def redact_step_args(_cmd, args, key), do: args |> Map.delete("text") |> Map.put("secret", key)

  @doc false
  @spec recording_warnings([map()]) :: [String.t()]
  def recording_warnings(steps) do
    steps
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {%{"cmd" => cmd, "args" => args}, index} ->
      masked_key =
        if cmd == "press" and is_map_key(args, "secret"),
          do: [
            "step #{index} (press): a key pressed in a masked field can't be replayed; use fill"
          ],
          else: []

      generated =
        for key <- @target_keys, Map.has_key?(args, key), generated_target?(args[key]) do
          "step #{index} (#{cmd}): #{key} #{JSON.encode!(args[key])} looks generated and may " <>
            "change between runs; prefer a stable id or role/name selector"
        end

      masked_key ++ generated
    end)
    |> Kernel.++(repeated_secret_warnings(steps))
  end

  # A field's placeholder has one value on replay, whatever was entered each time.
  defp repeated_secret_warnings(steps) do
    entered =
      for %{"cmd" => cmd, "args" => %{"secret" => key}} when cmd in ~w(fill type) <- steps,
          do: key

    for {key, count} when count > 1 <- entered |> Enum.frequencies() |> Enum.sort() do
      "masked field #{inspect(key)} was entered #{count} times; a replay enters the same " <>
        "value each time, so keep one fill"
    end
  end

  defp generated_target?(id) when is_binary(id), do: Locator.generated_id?(id)

  defp generated_target?(%{} = selector) do
    Locator.generated_id?(selector["test_id"]) or generated_target?(selector["within"])
  end

  defp generated_target?(_other), do: false

  @doc "The environment variable name for a masked field (`GPUI_SECRET_<ID>`)."
  @spec secret_env_var(String.t()) :: String.t()
  def secret_env_var(id) when is_binary(id) do
    suffix =
      id
      |> String.upcase()
      |> String.replace(~r/[^A-Z0-9]+/, "_")
      |> String.trim("_")
      |> then(&if(&1 == "", do: "VALUE", else: &1))

    "GPUI_SECRET_" <> suffix
  end

  @doc "Writes a flow (string or atom keys) as readable JSON, one step per line."
  @spec write!(Path.t(), map()) :: :ok
  def write!(path, flow) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, [encode_pretty(flow), "\n"])
  end

  defp encode_pretty(flow) do
    name = flow["name"] || flow[:name] || "flow"
    steps = flow["steps"] || flow[:steps] || []

    lines =
      Enum.map(steps, fn step ->
        cmd = step["cmd"] || step[:cmd]
        args = step["args"] || step[:args] || %{}
        ~s(    {"cmd": #{JSON.encode!(cmd)}, "args": #{JSON.encode!(args)}})
      end)

    steps_json = if lines == [], do: "[]", else: ["[\n", Enum.intersperse(lines, ",\n"), "\n  ]"]
    ["{\n  \"name\": ", JSON.encode!(name), ",\n  \"steps\": ", steps_json, "\n}"]
  end

  @doc "Reads and validates a flow JSON file; its name defaults to the file basename."
  @spec load(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def load(path) do
    with {:ok, body} <- read_file(path),
         {:ok, decoded} <- decode_json(body, path) do
      parse(decoded, Path.basename(path, ".json"))
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, "can't read flow #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode_json(body, path) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, reason} -> {:error, "#{path} is not JSON: #{inspect(reason)}"}
    end
  end

  @doc """
  Validates a decoded flow (`%{"name" => ..., "steps" => [...]}` or a bare list of steps)
  before step 1 runs, without creating atoms.
  """
  @spec parse(map() | list(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(steps, name) when is_list(steps), do: parse(%{"steps" => steps}, name)

  def parse(%{"steps" => [_ | _] = steps} = flow, fallback_name) do
    with {:ok, name} <- parse_name(Map.get(flow, "name"), fallback_name),
         {:ok, parsed} <- parse_steps(steps, name) do
      {:ok, %{name: name, steps: parsed}}
    end
  end

  def parse(%{"steps" => []}, name), do: {:error, "#{name}: the flow has no steps"}

  def parse(%{"steps" => _not_a_list}, name),
    do: {:error, "#{name}: steps must be a non-empty list"}

  def parse(_other, name), do: {:error, "#{name}: a flow is an object with a steps list"}

  defp parse_name(nil, fallback), do: {:ok, to_string(fallback)}
  defp parse_name(<<_, _::binary>> = name, _fallback), do: {:ok, name}
  defp parse_name(_other, fallback), do: {:error, "#{fallback}: name must be a non-empty string"}

  defp parse_steps(steps, name) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {step, index}, {:ok, acc} ->
      case parse_step(step) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, message} -> {:halt, {:error, "#{name}: step #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp parse_step(%{"cmd" => cmd} = step) when is_binary(cmd) do
    args = Map.get(step, "args", %{})

    cond do
      cmd in @meta -> {:error, "#{cmd} can't run inside a flow"}
      not is_map(args) -> {:error, "args must be an object"}
      true -> validate_step_spec(cmd, args)
    end
  end

  defp parse_step(_other), do: {:error, ~s(a step is {"cmd": ..., "args": {...}})}

  defp validate_step_spec(cmd, args) do
    case Server.spec_for(cmd) do
      nil ->
        {:error, "unknown command #{inspect(cmd)}"}

      spec ->
        with :ok <- validate_secret_arg(cmd, args),
             :ok <- validate_step_args(cmd, spec, args) do
          {:ok, %{cmd: cmd, args: args}}
        end
    end
  end

  defp validate_secret_arg(cmd, %{"secret" => key} = args) do
    cond do
      cmd not in @secret_commands ->
        {:error, "secret is only allowed on fill, type, press, or expect"}

      not (is_binary(key) and key != "") ->
        {:error, "secret must be a non-empty string"}

      secret_conflicts?(cmd, args) ->
        {:error, "secret cannot be combined with literal input on #{cmd}"}

      true ->
        :ok
    end
  end

  defp validate_secret_arg(_cmd, _args), do: :ok

  defp secret_conflicts?("press", args), do: Map.has_key?(args, "key")
  defp secret_conflicts?("expect", args), do: Map.has_key?(args, "value")
  defp secret_conflicts?(_cmd, args), do: Map.has_key?(args, "text")

  defp validate_step_args(cmd, spec, args) do
    allowed = spec.args
    secret? = Map.has_key?(args, "secret")
    required = Map.get(spec, :required, [])

    with :ok <- check_arg_keys_and_types(cmd, allowed, args),
         :ok <- check_required_args(cmd, required, args, secret?) do
      :ok
    end
  end

  defp check_arg_keys_and_types(cmd, allowed, args) do
    Enum.reduce_while(args, :ok, fn
      {"secret", _value}, :ok ->
        {:cont, :ok}

      {key, value}, :ok ->
        case Map.fetch(allowed, key) do
          :error ->
            {:halt, {:error, "unknown argument #{inspect(key)} for #{cmd}"}}

          {:ok, schema} ->
            if valid_schema_type?(schema["type"], value),
              do: {:cont, :ok},
              else: {:halt, {:error, "invalid #{key} for #{cmd}: expected #{schema["type"]}"}}
        end
    end)
  end

  defp check_required_args(cmd, required, args, secret?) do
    Enum.reduce_while(required, :ok, fn key, :ok ->
      satisfied? =
        Map.get(args, key) != nil or
          (secret? and secret_satisfies?(cmd, key))

      if satisfied?, do: {:cont, :ok}, else: {:halt, {:error, "#{key} is required for #{cmd}"}}
    end)
  end

  defp secret_satisfies?(cmd, "text") when cmd in ~w(fill type), do: true
  defp secret_satisfies?("press", "key"), do: true
  defp secret_satisfies?(_cmd, _key), do: false

  defp valid_schema_type?(nil, _value), do: true
  defp valid_schema_type?("string", value), do: is_binary(value)
  defp valid_schema_type?("integer", value), do: is_integer(value)
  defp valid_schema_type?("number", value), do: is_number(value)
  defp valid_schema_type?("boolean", value), do: is_boolean(value)
  defp valid_schema_type?("array", value), do: is_list(value)
  defp valid_schema_type?("object", value), do: is_map(value)
  defp valid_schema_type?(_other, _value), do: true

  @doc """
  Replays a parsed `flow` on `runtime`, stopping at the first failing step.

  Options:

    * `:health` — check runtime/session/display liveness and logged errors/warnings
      around the flow (default `true`);
    * `:step_timeout` — maximum ms for each step (default `nil`, no per-step kill; a step
      with a longer `"timeout"` gets that plus 5,000 ms);
    * `:secrets` — optional `%{field => value}` map overriding `GPUI_SECRET_<FIELD>` env
      vars (primarily for in-process tests).
  """
  @spec run(GenServer.server(), t(), keyword()) :: report()
  def run(runtime, %{name: name, steps: steps}, opts \\ []) do
    overrides = normalize_secrets!(Keyword.get(opts, :secrets))
    resolved_secrets = resolve_all_secrets!(name, steps, overrides)
    secret_values = resolved_secrets |> Map.values() |> Enum.filter(&(is_binary(&1) and &1 != ""))

    started = System.monotonic_time(:millisecond)
    health? = Keyword.get(opts, :health, true)
    log_keeper = attach_log_keeper()

    try do
      mark = Log.mark()
      before = if health?, do: runtime_health(runtime)
      limit = opts[:step_timeout]
      {executed, failed} = replay(runtime, steps, limit, resolved_secrets)
      failed = scrub_values(failed, secret_values)

      findings =
        if health?,
          do:
            before
            |> health_findings(runtime_health(runtime), Log.since(mark, :warning))
            |> scrub_values(secret_values),
          else: []

      %{
        name: name,
        passed: failed == nil and not Enum.any?(findings, &(&1.level == "failure")),
        steps: length(steps),
        executed: executed,
        failed: failed,
        health: %{checked: health? and match?({:ok, _}, before), findings: findings},
        duration_ms: System.monotonic_time(:millisecond) - started
      }
    after
      send(log_keeper, :stop)
    end
  end

  defp attach_log_keeper do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    :ok = Log.attach(pid)
    pid
  end

  defp normalize_secrets!(nil), do: %{}

  defp normalize_secrets!(%{} = map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp normalize_secrets!(_other),
    do: raise(ArgumentError, "secrets must be a map of %{field => value}")

  defp resolve_all_secrets!(name, steps, overrides) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {%{cmd: cmd, args: args}, index}, acc ->
      case args do
        %{"secret" => key} when is_binary(key) ->
          step_label = "#{name}: step #{index} (#{cmd})"
          Map.put(acc, key, fetch_secret!(step_label, cmd, key, overrides))

        _plain ->
          acc
      end
    end)
  end

  defp fetch_secret!(step_label, "press", key, _overrides) do
    raise ArgumentError,
          "#{step_label} is a key pressed in masked field #{inspect(key)}, which was not " <>
            "recorded; replace it with a fill step taking that field's secret"
  end

  defp fetch_secret!(step_label, _cmd, key, overrides) do
    var = secret_env_var(key)

    case Map.fetch(overrides, key) do
      {:ok, value} when is_binary(value) ->
        value

      _not_overridden ->
        case System.fetch_env(var) do
          {:ok, value} ->
            value

          :error ->
            raise ArgumentError,
                  "#{step_label} needs environment variable #{var} for masked field #{inspect(key)}"
        end
    end
  end

  defp replay(runtime, steps, limit, secrets) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({0, nil}, fn {%{cmd: cmd, args: args}, index}, {executed, nil} ->
      exec_args = substitute_secret(cmd, args, secrets)

      case run_step(runtime, cmd, exec_args, step_limit(limit, exec_args)) do
        :ok ->
          {:cont, {executed + 1, nil}}

        {:error, error} ->
          # The flow may have stopped with the mouse button held; the next one shares the app.
          :ok =
            Inspector.release_held(runtime, if(id = args["window"], do: [window: id], else: []))

          {:halt, {executed + 1, %{index: index, cmd: cmd, args: args, error: error}}}
      end
    end)
  end

  defp substitute_secret("expect", %{"secret" => key} = args, secrets)
       when not is_map_key(args, "value"),
       do: args |> Map.delete("secret") |> Map.put("value", Map.fetch!(secrets, key))

  defp substitute_secret(_cmd, %{"secret" => key} = args, secrets)
       when not is_map_key(args, "text"),
       do: args |> Map.delete("secret") |> Map.put("text", Map.fetch!(secrets, key))

  defp substitute_secret(_cmd, args, _secrets), do: args

  defp step_limit(nil, _args), do: nil

  defp step_limit(limit, %{"timeout" => own}) when is_integer(own) and own > 0,
    do: max(limit, own + @step_margin_ms)

  defp step_limit(limit, _args), do: limit

  defp run_step(runtime, cmd, args, nil) do
    _ = Server.run(runtime, cmd, args)
    :ok
  catch
    kind, reason -> {:error, Server.error_message(kind, reason, __STACKTRACE__)}
  end

  defp run_step(runtime, cmd, args, limit) do
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result = run_step(runtime, cmd, args, nil)
        send(caller, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, Server.error_message(:exit, reason, [])}
    after
      limit ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, "step timed out after #{limit}ms"}
    end
  end

  @doc false
  @spec scrub_values(term(), [String.t()]) :: term()
  def scrub_values(term, []), do: term

  def scrub_values(text, secrets) when is_binary(text) do
    secrets
    |> Enum.flat_map(&spellings/1)
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(text, &(&2 |> String.replace(&1, "[masked]") |> scrub_cut(&1)))
  end

  def scrub_values(map, secrets) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, scrub_values(value, secrets)} end)

  def scrub_values(list, secrets) when is_list(list),
    do: Enum.map(list, &scrub_values(&1, secrets))

  def scrub_values(value, _secrets), do: value

  # A secret as it is, and as `inspect` and JSON quote it.
  defp spellings(secret) do
    quoted = [inspect(secret, printable_limit: :infinity)] ++ json_spelling(secret)
    [secret | Enum.map(quoted, &binary_part(&1, 1, byte_size(&1) - 2))]
  end

  defp json_spelling(secret), do: if(String.valid?(secret), do: [JSON.encode!(secret)], else: [])

  # A long log message is cut and ends in `…`, perhaps in the middle of a secret.
  defp scrub_cut(text, secret) do
    with true <- String.ends_with?(text, "…"),
         kept = binary_part(text, 0, byte_size(text) - byte_size("…")),
         size when size != nil <-
           Enum.find((byte_size(secret) - 1)..1//-1, fn size ->
             String.ends_with?(kept, binary_part(secret, 0, size))
           end) do
      binary_part(kept, 0, byte_size(kept) - size) <> "[masked]…"
    else
      _whole -> text
    end
  end

  defp runtime_health(runtime) do
    case GenServer.whereis(runtime) do
      nil ->
        {:error, "the runtime is not running"}

      pid ->
        state = :sys.get_state(pid, 5_000)
        {:ok, %{runtime: pid, session: state.session, display: state.display}}
    end
  catch
    :exit, reason -> {:error, "the runtime didn't answer: #{inspect(reason)}"}
  end

  defp health_findings(nil, _after, _logs), do: []

  defp health_findings({:error, reason}, _after, _logs),
    do: [%{level: "note", message: "health not checked: #{reason}"}]

  defp health_findings({:ok, _before}, {:error, reason}, logs),
    do:
      [
        %{
          level: "failure",
          message: "the runtime died or stopped answering during the flow: #{reason}"
        }
      ] ++ log_findings(logs)

  defp health_findings({:ok, before}, {:ok, now}, logs),
    do: process_findings(before, now) ++ log_findings(logs)

  defp process_findings(before, now) do
    dead =
      for name <- [:runtime, :session, :display],
          pid = now[name],
          not (is_pid(pid) and Process.alive?(pid)),
          do: %{level: "failure", message: "the #{name} process is not alive"}

    replaced =
      for name <- [:runtime, :session, :display],
          was = before[name],
          is = now[name],
          is_pid(was) and is_pid(is) and was != is,
          do: %{level: "failure", message: "the #{name} process was restarted during the flow"}

    dead ++ replaced
  end

  defp log_findings(logs) do
    {errors, warnings} =
      Enum.split_with(logs, &(Logger.compare_levels(&1.level, :error) != :lt))

    summarize_logs(errors, "failure", "error") ++ summarize_logs(warnings, "warning", "warning")
  end

  defp summarize_logs([], _level, _what), do: []

  defp summarize_logs([first | _] = entries, level, what) do
    n = length(entries)
    plural = if n == 1, do: what, else: what <> "s"
    [%{level: level, message: "#{n} #{plural} logged during the flow, first: #{first.message}"}]
  end
end
