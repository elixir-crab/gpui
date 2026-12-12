defmodule GPUI.Native.SourceTest do
  use ExUnit.Case, async: true

  alias GPUI.Native.Source

  @moduletag :tmp_dir

  test "a Hex package in a git application is not a source checkout", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, ".git"))
    package = Path.join(tmp, "deps/gpui_native")
    File.mkdir_p!(package)
    File.write!(Path.join(package, "hex_metadata.config"), "")

    refute Source.checkout?(package)
  end

  test "an app inside a clone is a source checkout", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, ".git"))
    app = Path.join(tmp, "apps/gpui_native")
    File.mkdir_p!(app)

    assert Source.checkout?(app)
  end

  test "an app inside a linked worktree is a source checkout", %{tmp_dir: tmp} do
    File.write!(Path.join(tmp, ".git"), "gitdir: /elsewhere/.git/worktrees/gpui\n")
    app = Path.join(tmp, "apps/gpui_native")
    File.mkdir_p!(app)

    assert Source.checkout?(app)
  end
end
