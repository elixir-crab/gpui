defmodule GPUI.DevServer.Smoke do
  @moduledoc false
  # Pure flow-file discovery, result formatting, summary tables, and XML 1.0-safe JUnit
  # output for `mix gpui.smoke`.

  @type result :: %{
          required(:name) => String.t(),
          required(:file) => Path.t(),
          required(:status) => :passed | :failed | :not_run,
          optional(:report) => map() | nil,
          optional(:error) => String.t() | nil
        }

  @doc """
  Returns the flow JSON files for `paths` (files or directories), defaulting to
  `default_dir/*.json`. Files within each directory are sorted by filename.
  """
  @spec flow_files([Path.t()], Path.t()) :: {:ok, [Path.t()]} | {:error, String.t()}
  def flow_files([], default_dir) do
    case json_files(default_dir) do
      [] ->
        {:error,
         "No smoke flows (*.json) in #{default_dir}/. Record one with `mix gpui.inspect record_start` " <>
           "and `mix gpui.inspect record_stop #{default_dir}/flow.json`."}

      files ->
        {:ok, files}
    end
  end

  def flow_files(paths, _default_dir) do
    paths
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      case files_at(path) do
        {:ok, files} -> {:cont, {:ok, Enum.reverse(files, acc)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, reversed |> Enum.reverse() |> Enum.uniq_by(&Path.expand/1)}
      error -> error
    end
  end

  defp files_at(path) do
    cond do
      File.regular?(path) -> {:ok, [path]}
      not File.dir?(path) -> {:error, "no such flow file or directory: #{path}"}
      (files = json_files(path)) != [] -> {:ok, files}
      true -> {:error, "no flows (*.json) in #{path}"}
    end
  end

  # Listed rather than globbed: `Path.wildcard` reads `\` in Windows paths as an escape.
  defp json_files(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) == ".json" and not String.starts_with?(&1, ".")))
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.sort()

      {:error, _missing} ->
        []
    end
  end

  @doc "Sorts loaded flows in deterministic name order (file path breaks ties)."
  @spec sort_flows([%{name: String.t(), file: Path.t()}]) :: [%{name: String.t(), file: Path.t()}]
  def sort_flows(flows), do: Enum.sort_by(flows, &{&1.name, Path.expand(&1.file)})

  @doc "Whether a `run_flow` reply represents a pass."
  @spec passed?(map() | nil) :: boolean()
  def passed?(%{"passed" => true}), do: true
  def passed?(_report), do: false

  @doc "Failure lines for one flow result, or `[]` when passed."
  @spec failure_lines(result()) :: [String.t()]
  def failure_lines(%{status: :passed}), do: []
  def failure_lines(%{status: :not_run}), do: ["not run (--fail-fast)"]
  def failure_lines(%{error: error}) when is_binary(error), do: [error]

  def failure_lines(%{report: report}) when is_map(report) do
    step =
      case report["failed"] do
        %{"index" => index, "cmd" => cmd, "error" => error} = failed ->
          ["step #{index} (#{cmd} #{JSON.encode!(failed["args"] || %{})}) failed: #{error}"]

        _none ->
          []
      end

    health =
      for %{"level" => "failure", "message" => message} <-
            get_in(report, ["health", "findings"]) || [],
          do: "health: #{message}"

    case step ++ health do
      [] -> ["failed"]
      lines -> lines
    end
  end

  def failure_lines(_result), do: ["failed"]

  @doc "Non-failing health findings (warnings and notes) as lines."
  @spec notes(result()) :: [String.t()]
  def notes(%{report: %{"health" => %{"findings" => findings}}}) do
    for %{"level" => level, "message" => message} <- findings,
        level != "failure",
        do: "#{level}: #{message}"
  end

  def notes(_result), do: []

  @doc "Flow display label, disambiguating duplicate names with relative file path."
  @spec label(%{name: String.t(), file: Path.t()}, MapSet.t()) :: String.t()
  def label(%{name: name, file: file}, shared) do
    if MapSet.member?(shared, name),
      do: "#{name} (#{Path.relative_to_cwd(file)})",
      else: name
  end

  @doc "Names shared by more than one flow in `flows`."
  @spec shared_names([%{name: String.t()}]) :: MapSet.t()
  def shared_names(flows) do
    flows
    |> Enum.frequencies_by(& &1.name)
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> MapSet.new(&elem(&1, 0))
  end

  @doc "`:ok` when every flow passed, or `{:error, lines}` naming every non-passing flow."
  @spec verdict([result()]) :: :ok | {:error, [String.t()]}
  def verdict([]), do: {:error, ["no flow was run"]}

  def verdict(results) do
    shared = shared_names(results)

    case for(
           result <- results,
           result.status != :passed,
           line <- failure_lines(result),
           do: "#{label(result, shared)}: #{line}"
         ) do
      [] -> :ok
      failures -> {:error, failures}
    end
  end

  @doc "Aligned summary table rows for `results`."
  @spec summary_lines([result()]) :: [String.t()]
  def summary_lines(results) do
    shared = shared_names(results)

    rows =
      for result <- results do
        report = result[:report] || %{}

        [
          label(result, shared),
          to_string(result.status),
          steps_cell(result.status, report),
          health_cell(result.status, report),
          if(is_integer(report["duration_ms"]), do: "#{report["duration_ms"]} ms", else: "-")
        ]
      end

    table = [["flow", "status", "steps", "health", "time"] | rows]

    widths =
      Enum.zip_with(table, fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.map(table, fn row ->
      row
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
      |> String.trim_trailing()
    end)
  end

  defp steps_cell(:not_run, _report), do: "-"

  defp steps_cell(_status, %{"executed" => executed, "steps" => steps}),
    do: "#{executed}/#{steps}"

  defp steps_cell(_status, _report), do: "-"

  defp health_cell(:not_run, _report), do: "-"

  defp health_cell(_status, %{"health" => %{"checked" => checked, "findings" => findings}}) do
    failures = Enum.count(findings, &(&1["level"] == "failure"))
    warnings = Enum.count(findings, &(&1["level"] == "warning"))

    cond do
      not checked -> "not checked"
      failures + warnings == 0 -> "ok"
      true -> "#{failures} failure(s), #{warnings} warning(s)"
    end
  end

  defp health_cell(_status, _report), do: "-"

  @doc "Renders a valid XML 1.0 JUnit report for `results`."
  @spec junit([result()]) :: String.t()
  def junit(results) do
    failures = Enum.count(results, &(&1.status == :failed))
    skipped = Enum.count(results, &(&1.status == :not_run))
    total_s = Enum.reduce(results, 0.0, &(seconds(&1) + &2))

    counts =
      ~s(tests="#{length(results)}" failures="#{failures}" errors="0" skipped="#{skipped}" time="#{format_s(total_s)}")

    cases = Enum.map(results, &junit_case/1)

    [
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n),
      ~s(<testsuites name="gpui.smoke" #{counts}>\n),
      ~s(  <testsuite name="gpui.smoke" #{counts}>\n),
      cases,
      "  </testsuite>\n</testsuites>\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp junit_case(result) do
    attrs =
      ~s(name="#{xml(result.name)}" classname="gpui.smoke.#{xml(Path.basename(result.file, ".json"))}" time="#{format_s(seconds(result))}")

    case result.status do
      :passed ->
        "    <testcase #{attrs}/>\n"

      :not_run ->
        "    <testcase #{attrs}>\n      <skipped message=\"not run (--fail-fast)\"/>\n    </testcase>\n"

      :failed ->
        lines = failure_lines(result)
        detail = Enum.join(lines ++ notes(result), "\n")

        "    <testcase #{attrs}>\n      <failure message=\"#{xml(hd(lines))}\" type=\"flow\">#{xml(detail)}</failure>\n    </testcase>\n"
    end
  end

  defp seconds(%{report: %{"duration_ms" => ms}}) when is_integer(ms), do: ms / 1_000
  defp seconds(_result), do: 0.0

  defp format_s(seconds), do: :erlang.float_to_binary(seconds / 1, decimals: 3)

  # Drops characters forbidden in XML 1.0 and escapes XML special characters.
  defp xml(text) do
    text
    |> to_string()
    |> String.replace_invalid("?")
    |> strip_invalid_xml_chars()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  defp strip_invalid_xml_chars(binary) do
    binary
    |> String.to_charlist()
    |> Enum.filter(&valid_xml_char?/1)
    |> List.to_string()
  end

  defp valid_xml_char?(c)
       when c in [0x9, 0xA, 0xD] or
              (c >= 0x20 and c <= 0xD7FF) or
              (c >= 0xE000 and c <= 0xFFFD) or
              (c >= 0x10000 and c <= 0x10FFFF),
       do: true

  defp valid_xml_char?(_c), do: false
end
