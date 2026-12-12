defmodule GPUI.Native.Source do
  @moduledoc "Compile-time detection of a GPUI source checkout, which builds the NIF from source."

  @doc """
  Returns whether `project_root`, the directory of `gpui_native`'s `mix.exs`, is part
  of a GPUI source checkout.

  A package fetched from Hex never is. Hex writes `hex_metadata.config` into it, and
  it sits in the `deps` directory of an application that is often a git repository
  itself. Otherwise the directory or one of its parents must contain `.git`: a
  directory in a clone, or a file in a linked worktree.
  """
  @spec checkout?(Path.t()) :: boolean()
  def checkout?(project_root) do
    project_root = Path.expand(project_root)

    not File.exists?(Path.join(project_root, "hex_metadata.config")) and
      project_root |> ancestors() |> Enum.any?(&File.exists?(Path.join(&1, ".git")))
  end

  defp ancestors(path) do
    Stream.unfold(path, fn
      nil ->
        nil

      path ->
        parent = Path.dirname(path)
        {path, if(parent == path, do: nil, else: parent)}
    end)
  end
end
