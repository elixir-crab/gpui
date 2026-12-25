defmodule Mix.Tasks.Gpui.Inspect do
  @shortdoc "Inspects and drives a running GPUI app (started with GPUI_INSPECT=1)"
  @moduledoc """
  Talks to a running GPUI application's local inspector endpoint (`GPUI.Inspector.Server`).

  Start the application with `GPUI_INSPECT=1` (or `config :gpui, inspect: true`), for example:

      GPUI_INSPECT=1 mix run --no-halt

  ## Listing and looking

      mix gpui.inspect list [--json]
      mix gpui.inspect aria_snapshot [--within TARGET] [--format yaml|tree] [--json]
      mix gpui.inspect find QUERY
      mix gpui.inspect layout
      mix gpui.inspect tree [--all]
      mix gpui.inspect at X Y
      mix gpui.inspect windows | assigns | events [N] | capabilities | specs
      mix gpui.inspect logs [--since SEQ] [--level LEVEL] [--json]
      mix gpui.inspect screenshot [PATH] [--target TARGET]

  ## Waiting and asserting

      mix gpui.inspect wait_for QUERY [--gone] [--timeout MS]
      mix gpui.inspect expect TARGET KIND VALUE [--exact] [--timeout MS]
      mix gpui.inspect expect assigns PATH VALUE [--timeout MS]
      mix gpui.inspect expect screenshot NAME [--target TARGET] [--mask TARGET ...]
         [--threshold FLOAT] [--max-diff-pixels N] [--max-diff-pixel-ratio FLOAT]
         [--dir DIR] [--results-dir DIR] [--update] [--timeout MS]

  ## Acting

      mix gpui.inspect click TARGET [--option OPTION] [--at DX,DY] [--button left|right|middle]
         [--modifiers shift,primary] [--click-count N] [--force] [--timeout MS]
      mix gpui.inspect dblclick | hover TARGET [--at DX,DY] [--force] [--timeout MS]
      mix gpui.inspect move | down | up TARGET [--at DX,DY] [--button ...] [--modifiers ...]
      mix gpui.inspect drag FROM TO [--from-at DX,DY] [--to-at DX,DY] [--steps N] [--force]
      mix gpui.inspect scroll TARGET DY [DX] [--modifiers primary] [--force]
      mix gpui.inspect scroll_to TARGET [--timeout MS]
      mix gpui.inspect press KEY [--target TARGET] [--modifiers shift]
      mix gpui.inspect type TEXT|- [--into TARGET]
      mix gpui.inspect fill TARGET TEXT|- [--force]
      mix gpui.inspect clear | check | uncheck | focus TARGET [--force]
      mix gpui.inspect select_option TARGET OPTION [--force]
      mix gpui.inspect blur

  ## Recording and replaying flows

      mix gpui.inspect record_start [NAME]
      mix gpui.inspect record_stop [PATH]
      mix gpui.inspect run_flow PATH [--step-timeout MS]

  Pass `-` as `TEXT` to `fill` or `type` to read from stdin (one trailing newline is
  removed), keeping secrets for masked fields out of shell history and process listings:

      printf %s "$PW" | mix gpui.inspect fill password -

  ## Selecting an app and output format

    * `--app NAME`, `--pid OS_PID`, or `--file PATH` chooses among multiple running apps
      (the most recently started app is chosen by default).
    * `--window ID` selects a window (the first window by default).
    * `--json` prints machine-readable JSON for every command (including `list`,
      `aria_snapshot`, `logs`, and errors on stdout with a non-zero exit).
  """

  use Mix.Task

  alias GPUI.Inspector.{Client, Flow, Server}

  @switches [
    window: :integer,
    app: :string,
    pid: :string,
    file: :string,
    all: :boolean,
    at: :string,
    from_at: :string,
    to_at: :string,
    steps: :integer,
    modifiers: :string,
    button: :string,
    click_count: :integer,
    option: :string,
    into: :string,
    target: :string,
    within: :string,
    format: :string,
    gone: :boolean,
    exact: :boolean,
    force: :boolean,
    timeout: :integer,
    step_timeout: :integer,
    since: :integer,
    level: :string,
    mask: :keep,
    max_diff_pixels: :integer,
    max_diff_pixel_ratio: :float,
    threshold: :float,
    update: :boolean,
    dir: :string,
    results_dir: :string,
    json: :boolean
  ]

  @target_actions ~w(dblclick hover move down up scroll_to clear check uncheck focus)
  @no_arg_commands ~w(windows layout assigns blur capabilities specs)
  @boolean_assertions ~w(visible hidden enabled disabled checked focused selected expanded)

  @impl Mix.Task
  def run(argv) do
    json? = "--json" in argv

    try do
      case OptionParser.parse(argv, strict: @switches) do
        {opts, args, []} ->
          dispatch_cli(args, opts)

        {_opts, _args, invalid} ->
          bad = Enum.map_join(invalid, ", ", fn {flag, _val} -> flag end)
          Mix.raise("unknown or invalid option(s): #{bad} (mix help gpui.inspect)")
      end
    rescue
      error in Mix.Error ->
        if json? do
          print_json(%{ok: false, error: Exception.message(error)})
          exit({:shutdown, 1})
        else
          reraise error, __STACKTRACE__
        end
    end
  end

  defp dispatch_cli([], _opts), do: Mix.shell().info(@moduledoc)

  defp dispatch_cli(["list"], opts) do
    endpoints = Enum.map(Client.endpoints(), &Map.drop(&1, ["token"]))
    print_list(endpoints, opts)
  end

  defp dispatch_cli(["list" | extra], _opts) do
    Mix.raise("unexpected arguments for list: #{Enum.join(extra, " ")} (mix help gpui.inspect)")
  end

  defp dispatch_cli([cmd | rest], opts) do
    endpoint = endpoint!(opts)
    args = build_args(cmd, rest, opts)
    result = request!(endpoint, cmd, args)
    print_result(result, cmd, opts)
    check_flow!(cmd, result, opts)
  end

  # With --json the report just printed is the whole output.
  defp check_flow!("run_flow", %{"passed" => false} = report, opts) do
    if opts[:json], do: exit({:shutdown, 1})

    case report["failed"] do
      %{"index" => index, "cmd" => cmd} -> Mix.raise("the flow failed at step #{index} (#{cmd})")
      nil -> Mix.raise("the flow failed its health check")
    end
  end

  defp check_flow!(_cmd, _result, _opts), do: :ok

  defp build_args(cmd, rest, opts) do
    cmd
    |> command_args(rest, opts)
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> maybe_put("window", opts[:window])
    |> maybe_put("timeout", opts[:timeout])
    |> maybe_put("force", opts[:force])
    |> maybe_put("exact", opts[:exact])
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp command_args("tree", [], opts), do: %{all: opts[:all]}
  defp command_args("find", [query], _opts), do: %{query: target(query)}
  defp command_args("at", [x, y], _opts), do: %{x: number!(x), y: number!(y)}

  defp command_args("aria_snapshot", [], opts),
    do: %{within: opts[:within] && target(opts[:within]), format: opts[:format]}

  defp command_args("screenshot", [], opts),
    do: %{target: opts[:target] && target(opts[:target])}

  defp command_args("screenshot", [path], opts),
    do: %{path: Path.expand(path), target: opts[:target] && target(opts[:target])}

  defp command_args("click", [tgt], opts) do
    opts
    |> press_args()
    |> Map.merge(%{
      target: target(tgt),
      at: opts[:at] && point!(opts[:at], "--at"),
      click_count: opts[:click_count],
      option: opts[:option]
    })
  end

  defp command_args(action, [tgt], opts) when action in @target_actions do
    opts
    |> press_args()
    |> Map.merge(%{
      target: target(tgt),
      at: opts[:at] && point!(opts[:at], "--at"),
      click_count: opts[:click_count]
    })
  end

  defp command_args("drag", [from, to], opts) do
    %{
      from: target(from),
      to: target(to),
      from_at: opts[:from_at] && point!(opts[:from_at], "--from-at"),
      to_at: opts[:to_at] && point!(opts[:to_at], "--to-at"),
      steps: opts[:steps]
    }
  end

  defp command_args("scroll", [tgt, dy], opts),
    do: Map.merge(%{target: target(tgt), dy: number!(dy), dx: 0}, press_args(opts))

  defp command_args("scroll", [tgt, dy, dx], opts),
    do: Map.merge(%{target: target(tgt), dy: number!(dy), dx: number!(dx)}, press_args(opts))

  defp command_args("press", [key], opts) do
    %{
      key: key,
      target: opts[:target] && target(opts[:target]),
      modifiers: modifiers_opt(opts)
    }
  end

  defp command_args("type", [text], opts),
    do: %{text: read_text(text), into: opts[:into] && target(opts[:into])}

  defp command_args("fill", [tgt, text], _opts),
    do: %{target: target(tgt), text: read_text(text)}

  defp command_args("select_option", [tgt, option], _opts),
    do: %{target: target(tgt), option: option}

  defp command_args("wait_for", [query], opts),
    do: %{query: target(query), gone: opts[:gone]}

  defp command_args("expect", ["assigns", path, value], _opts),
    do: %{assigns: String.split(path, "."), equals: json_value(value)}

  defp command_args("expect", ["screenshot", name], opts) do
    masks =
      case Keyword.get_values(opts, :mask) do
        [] -> nil
        list -> Enum.map(list, &target/1)
      end

    %{
      screenshot: name,
      target: opts[:target] && target(opts[:target]),
      mask: masks,
      max_diff_pixels: opts[:max_diff_pixels],
      max_diff_pixel_ratio: opts[:max_diff_pixel_ratio],
      threshold: opts[:threshold],
      update: opts[:update],
      dir: opts[:dir] && Path.expand(opts[:dir]),
      results_dir: opts[:results_dir] && Path.expand(opts[:results_dir])
    }
  end

  defp command_args("expect", [tgt, kind, value], _opts),
    do: %{"target" => target(tgt), kind => expect_value(kind, value)}

  defp command_args("events", [], _opts), do: %{}
  defp command_args("events", [n], _opts), do: %{limit: integer!(n, "events limit")}

  defp command_args("logs", [], opts), do: %{since: opts[:since], level: opts[:level]}

  defp command_args("record_start", [], _opts), do: %{}
  defp command_args("record_start", [name], _opts), do: %{name: name}
  defp command_args("record_stop", [], _opts), do: %{}
  defp command_args("record_stop", [path], _opts), do: %{path: Path.expand(path)}

  defp command_args("run_flow", [path], opts) do
    case Flow.load(path) do
      {:ok, flow} ->
        %{
          name: flow.name,
          steps: Enum.map(flow.steps, &%{"cmd" => &1.cmd, "args" => &1.args}),
          step_timeout: opts[:step_timeout]
        }

      {:error, message} ->
        Mix.raise(message)
    end
  end

  defp command_args(cmd, [], _opts) when cmd in @no_arg_commands, do: %{}

  defp command_args(cmd, args, _opts) do
    if cmd in Server.commands() do
      Mix.raise(
        "unexpected arguments for #{cmd}: #{Enum.join(args, " ")} (mix help gpui.inspect)"
      )
    else
      Mix.raise("unknown command #{inspect(cmd)} (mix help gpui.inspect)")
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp press_args(opts), do: %{modifiers: modifiers_opt(opts), button: opts[:button]}

  defp modifiers_opt(opts) do
    if raw = opts[:modifiers], do: String.split(raw, ",", trim: true)
  end

  defp target("{" <> _ = json) do
    case JSON.decode(json) do
      {:ok, %{} = selector} -> selector
      _ -> Mix.raise("not a JSON selector: #{json}")
    end
  end

  defp target(text) do
    with [x, y] <- String.split(text, ","),
         {{x, ""}, {y, ""}} <- {Float.parse(x), Float.parse(y)} do
      [x, y]
    else
      _ -> text
    end
  end

  defp point!(text, flag) do
    with [x, y] <- String.split(text, ","),
         {{x, ""}, {y, ""}} <- {Float.parse(x), Float.parse(y)} do
      [x, y]
    else
      _ -> Mix.raise("#{flag} expects DX,DY numbers, got: #{text}")
    end
  end

  defp number!(text) do
    case Float.parse(text) do
      {value, ""} -> value
      _ -> Mix.raise("not a number: #{text}")
    end
  end

  defp integer!(text, what) do
    case Integer.parse(text) do
      {value, ""} -> value
      _ -> Mix.raise("#{what} must be an integer, got: #{text}")
    end
  end

  defp read_text("-") do
    case IO.read(:stdio, :eof) do
      :eof -> ""
      {:error, reason} -> Mix.raise("could not read text from stdin: #{inspect(reason)}")
      data -> trim_one_newline(data)
    end
  end

  defp read_text(text), do: text

  defp trim_one_newline(text) do
    cond do
      String.ends_with?(text, "\r\n") -> binary_part(text, 0, byte_size(text) - 2)
      String.ends_with?(text, "\n") -> binary_part(text, 0, byte_size(text) - 1)
      true -> text
    end
  end

  defp expect_value(kind, value) when kind in ~w(value equals count), do: json_value(value)
  defp expect_value(kind, "true") when kind in @boolean_assertions, do: true
  defp expect_value(kind, "false") when kind in @boolean_assertions, do: false
  defp expect_value(_kind, value), do: value

  defp json_value(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  defp endpoint!(opts) do
    case Client.endpoint(Keyword.take(opts, [:app, :pid, :file])) do
      {:ok, endpoint} -> endpoint
      {:error, reason} -> Mix.raise("#{reason} (mix help gpui.inspect)")
    end
  end

  defp request!(endpoint, cmd, args) do
    case Client.request(endpoint, cmd, args) do
      {:ok, result} -> result
      {:error, error} -> Mix.raise(error)
    end
  end

  defp print_list(endpoints, opts) do
    cond do
      opts[:json] ->
        print_json(endpoints)

      endpoints == [] ->
        Mix.shell().info("no running inspectable GPUI apps (start one with GPUI_INSPECT=1)")

      true ->
        for ep <- endpoints do
          Mix.shell().info(
            "#{ep["app"]}  pid=#{ep["os_pid"]}  port=#{ep["port"]}  file=#{ep["file"]}"
          )
        end
    end
  end

  defp print_result(%{"snapshot" => snapshot} = result, "aria_snapshot", opts)
       when map_size(result) == 1 and is_binary(snapshot) do
    if opts[:json],
      do: print_json(result),
      else: Mix.shell().info(String.trim_trailing(snapshot))
  end

  defp print_result(entries, "logs", opts) when is_list(entries) do
    cond do
      opts[:json] ->
        print_json(entries)

      entries == [] ->
        Mix.shell().info("(no logs)")

      true ->
        for entry <- entries do
          Mix.shell().info(
            "[#{entry["seq"]}] #{entry["time"]} [#{entry["level"]}] #{entry["message"]}"
          )
        end
    end
  end

  defp print_result(result, _cmd, _opts), do: print_json(result)

  defp print_json(value), do: Mix.shell().info(value |> JSON.encode!() |> pretty())

  defp pretty(json) do
    if Code.ensure_loaded?(:json) and function_exported?(:json, :format, 1),
      do: json |> :json.decode() |> :json.format() |> IO.iodata_to_binary(),
      else: json
  end
end
