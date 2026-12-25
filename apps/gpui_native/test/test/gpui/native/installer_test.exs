defmodule GPUI.Native.InstallerTest do
  use ExUnit.Case, async: true

  alias GPUI.Native.Installer

  @moduletag :tmp_dir
  @extension if match?({:win32, _}, :os.type()), do: ".dll", else: ".so"

  setup %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    :ok
  end

  test "updates both project and copied build priv libraries", %{tmp_dir: tmp} do
    {project, build} = paths(tmp)
    File.mkdir_p!(Path.join(build, "priv/native"))
    File.write!(library(build, "gpui_nif_vanilla"), "old-build")
    File.write!(library(project, "gpui_nif_vanilla"), "old-project")

    Installer.install_source_artifact!(project, build, "gpui_nif_vanilla")
    assert File.read!(library(project, "gpui_nif_vanilla")) == "new-library"
    assert File.read!(library(build, "gpui_nif_vanilla")) == "new-library"
    assert_no_stages(project, build)
  end

  test "creates the build priv when it is not present yet", %{tmp_dir: tmp} do
    {project, build} = paths(tmp)

    Installer.install_source_artifact!(project, build, "gpui_nif_gpui-component")

    assert File.read!(library(project, "gpui_nif_gpui-component")) == "new-library"
    assert File.read!(library(build, "gpui_nif_gpui-component")) == "new-library"
    assert_no_stages(project, build)
  end

  @tag skip:
         match?({:win32, _}, :os.type()) &&
           "copied priv is tested without Windows symlink privileges"
  test "keeps absolute and relative Mix priv symlinks intact", %{tmp_dir: tmp} do
    {project, _build} = paths(tmp)

    for {name, target} <- [
          {"absolute", Path.join(project, "priv")},
          {"relative", "../project/priv"}
        ] do
      build = Path.join(tmp, name)
      File.mkdir_p!(build)
      File.ln_s!(target, Path.join(build, "priv"))

      Installer.install_source_artifact!(project, build, "gpui_nif_vanilla")

      assert File.lstat!(Path.join(build, "priv")).type == :symlink
      assert File.read!(library(build, "gpui_nif_vanilla")) == "new-library"
      assert_no_stages(project, build)
    end
  end

  @tag skip: match?({:win32, _}, :os.type()) && "Unix mapped-inode replacement semantics"
  test "replaces the library without rewriting its old mapped inode", %{tmp_dir: tmp} do
    {project, build} = paths(tmp)
    destination = library(project, "gpui_nif_vanilla")
    mapped = Path.join(tmp, "mapped-old-library")
    File.write!(destination, "old-library")
    File.chmod!(library(project, "gpui_nif"), 0o755)
    File.ln!(destination, mapped)

    Installer.install_source_artifact!(project, build, "gpui_nif_vanilla")

    assert File.read!(destination) == "new-library"
    assert File.read!(mapped) == "old-library"
    assert Bitwise.band(File.stat!(destination).mode, 0o777) == 0o755
    assert_no_stages(project, build)
  end

  test "missing source leaves installed libraries unchanged", %{tmp_dir: tmp} do
    {project, build} = paths(tmp)
    File.mkdir_p!(Path.join(build, "priv/native"))
    File.write!(library(project, "gpui_nif_vanilla"), "installed-project")
    File.write!(library(build, "gpui_nif_vanilla"), "installed-build")
    File.rm!(library(project, "gpui_nif"))

    assert_raise File.CopyError, fn ->
      Installer.install_source_artifact!(project, build, "gpui_nif_vanilla")
    end

    assert File.read!(library(project, "gpui_nif_vanilla")) == "installed-project"
    assert File.read!(library(build, "gpui_nif_vanilla")) == "installed-build"
    assert_no_stages(project, build)
  end

  test "a failed rename removes its staged file without removing the target", %{tmp_dir: tmp} do
    {project, build} = paths(tmp)
    target = library(build, "gpui_nif_vanilla")
    File.mkdir_p!(target)
    sentinel = Path.join(target, "keep")
    File.write!(sentinel, "keep-existing-target")

    assert_raise File.RenameError, fn ->
      Installer.install_source_artifact!(project, build, "gpui_nif_vanilla")
    end

    assert File.read!(sentinel) == "keep-existing-target"
    assert_no_stages(project, build)
  end

  defp paths(tmp) do
    project = Path.join(tmp, "project")
    build = Path.join(tmp, "build")
    File.mkdir_p!(Path.join(project, "priv/native"))
    File.write!(library(project, "gpui_nif"), "new-library")
    {project, build}
  end

  defp library(root, artifact), do: Path.join(root, "priv/native/#{artifact}#{@extension}")

  defp assert_no_stages(project, build) do
    for root <- [project, build] do
      files = File.ls!(Path.join(root, "priv/native"))
      refute Enum.any?(files, &String.ends_with?(&1, ".tmp"))
    end
  end
end
