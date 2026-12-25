defmodule GPUI.DevServer.SmokeTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.{Smoke, Tools}
  alias Mix.Tasks.Gpui.Smoke, as: SmokeTask

  @tag :tmp_dir
  test "flow_files/2 finds files and directories, deduplicates, and sorts", %{tmp_dir: tmp} do
    a = Path.join(tmp, "b.json")
    b = Path.join(tmp, "a.json")
    File.write!(a, "{}")
    File.write!(b, "{}")
    File.write!(Path.join(tmp, ".hidden.json"), "{}")
    File.write!(Path.join(tmp, "notes.txt"), "hi")

    assert {:ok, [^b, ^a]} = Smoke.flow_files([tmp], "smoke")
    assert {:ok, [^b, ^a]} = Smoke.flow_files([b, tmp], "smoke")
    assert {:error, msg} = Smoke.flow_files([Path.join(tmp, "missing.json")], "smoke")
    assert msg =~ "no such flow file or directory"
  end

  test "sort_flows/1 orders flows by name" do
    flows = [
      %{name: "zebra", file: "a.json"},
      %{name: "alpha", file: "z.json"},
      %{name: "middle", file: "m.json"}
    ]

    assert Enum.map(Smoke.sort_flows(flows), & &1.name) == ~w(alpha middle zebra)
  end

  test "junit/1 accepts a name that is not valid UTF-8" do
    result = %{name: "caf\xE9", file: "smoke/a.json", status: :not_run}
    xml = Smoke.junit([result])
    assert String.valid?(xml)
    assert {_doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
  end

  test "junit/1 escapes XML entities, strips XML 1.0 forbidden characters, and parses with :xmerl_scan" do
    results = [
      %{
        name: "ok & <\"pass\">",
        file: "smoke/a.json",
        status: :passed,
        report: %{"duration_ms" => 12, "executed" => 2, "steps" => 2}
      },
      %{
        name: "bad\x00\x07\x0B\x0C\x1F" <> <<0xEF, 0xBF, 0xBE>> <> " 'name'",
        file: "smoke/b.json",
        status: :failed,
        report: %{
          "duration_ms" => 5,
          "executed" => 1,
          "steps" => 2,
          "failed" => %{
            "index" => 1,
            "cmd" => "click",
            "args" => %{"target" => "<bad & \"quoted\">"},
            "error" => "boom\x00\x01\x08 <tag> & 'x'"
          },
          "health" => %{"checked" => true, "findings" => []}
        }
      },
      %{
        name: "skipped",
        file: "smoke/c.json",
        status: :not_run
      }
    ]

    xml = Smoke.junit(results)
    assert {doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    assert elem(doc, 0) == :xmlElement
    assert xml =~ ~s(tests="3" failures="1" errors="0" skipped="1")
    refute xml =~ "\x00"
  end

  test "Mix.Tasks.Gpui.Smoke.parse_args!/1 accepts supported options and rejects out-of-scope ones" do
    assert {opts, ["smoke/a.json"]} =
             SmokeTask.parse_args!([
               "smoke/a.json",
               "--command",
               "elixir app.exs",
               "--cwd",
               ".",
               "--env",
               "A=1",
               "--env",
               "B=2",
               "--headless",
               "--timeout",
               "5000",
               "--step-timeout",
               "2000",
               "--junit",
               "out.xml",
               "--fail-fast"
             ])

    assert opts[:headless] == true
    assert opts[:fail_fast] == true
    assert Keyword.get_values(opts, :env) == ["A=1", "B=2"]

    for bad <- [
          ["--jobs", "2"],
          ["--retries", "1"],
          ["--secret", "pw=x"],
          ["--endpoint", "a.json"],
          ["--app", "Foo"],
          ["--artifacts-dir", "tmp"],
          ["--unknown"],
          ["--env", "NOEQUALS"],
          ["--step-timeout", "0"],
          ["--timeout", "-1"]
        ] do
      assert_raise Mix.Error, fn -> SmokeTask.parse_args!(bad) end
    end
  end

  test "Tools.reply_timeout/2 covers multi-step run_flow durations" do
    steps = Enum.map(1..3, fn _ -> %{"cmd" => "click", "args" => %{"target" => "ok"}} end)

    assert Tools.reply_timeout("run_flow", %{"steps" => steps, "step_timeout" => 60_000}) >
             180_000
  end
end
