defmodule Mix.Tasks.Gpui.ServerTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Gpui.Server

  test "parse_args!/1 accepts --port and --file" do
    assert Server.parse_args!([]) == []
    assert Server.parse_args!(["--port", "4051"]) == [port: 4051]
    assert Server.parse_args!(["--file", "/tmp/dev.json"]) == [file: "/tmp/dev.json"]

    assert Server.parse_args!(["--port", "0", "--file", "/tmp/dev.json"]) == [
             port: 0,
             file: "/tmp/dev.json"
           ]
  end

  test "parse_args!/1 raises on --token, unknown options, bad values, and leftover arguments" do
    assert_raise Mix.Error, ~r/unknown option --token/, fn ->
      Server.parse_args!(["--token", "secret"])
    end

    assert_raise Mix.Error, ~r/unknown option --nope/, fn ->
      Server.parse_args!(["--nope"])
    end

    assert_raise Mix.Error, ~r/invalid value "abc" for --port/, fn ->
      Server.parse_args!(["--port", "abc"])
    end

    assert_raise Mix.Error, ~r/unexpected argument "extra"/, fn ->
      Server.parse_args!(["extra"])
    end

    assert_raise Mix.Error, ~r/unexpected argument "leftover"/, fn ->
      Server.parse_args!(["--port", "4051", "leftover"])
    end
  end
end
