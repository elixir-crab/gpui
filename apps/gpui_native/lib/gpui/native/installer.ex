defmodule GPUI.Native.Installer do
  @moduledoc false

  @spec install_source_artifact!(Path.t(), Path.t(), String.t()) :: :ok
  def install_source_artifact!(project_root, app_path, source_artifact) do
    extension = if match?({:win32, _}, :os.type()), do: ".dll", else: ".so"
    project_priv = Path.join(Path.expand(project_root), "priv")
    build_priv = Path.join(Path.expand(app_path), "priv")
    source = Path.join(project_priv, "native/gpui_nif#{extension}")

    for priv <- Enum.uniq_by([project_priv, build_priv], &canonical_priv/1) do
      destination = Path.join(priv, "native/#{source_artifact}#{extension}")
      File.mkdir_p!(Path.dirname(destination))

      staged =
        "#{destination}.#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}.tmp"

      try do
        File.cp!(source, staged)
        File.rename!(staged, destination)
      after
        File.rm(staged)
      end
    end

    :ok
  end

  # Mix normally symlinks the build priv to the project's. Resolve those links
  # before deduplicating so a native library is not copied twice to the same file.
  defp canonical_priv(path) do
    path
    |> Path.split()
    |> Enum.reduce("", fn segment, parent ->
      candidate = if parent == "", do: segment, else: Path.join(parent, segment)

      case File.read_link(candidate) do
        {:ok, target} -> Path.expand(target, parent)
        {:error, _reason} -> candidate
      end
    end)
  end
end
