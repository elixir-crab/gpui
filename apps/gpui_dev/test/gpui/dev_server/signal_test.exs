defmodule GPUI.DevServer.SignalTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Launcher.Signal

  test "each process once, whether its pid is a number or a string" do
    assert Signal.targets([700, nil]) == ["700"]
    assert Signal.targets([700, "700", "701"]) == ["700", "701"]
  end

  test "never the caller itself, pid 1, a group or anything that isn't a pid" do
    caller = System.pid()

    assert Signal.targets([String.to_integer(caller), caller]) == []
    assert Signal.targets([700, 1, "1", 0, -1, "-1", -700, "-700", "700x", ""]) == ["700"]
  end
end
