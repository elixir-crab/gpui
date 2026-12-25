defmodule GPUI.TestSupport.DevServer.Case do
  @moduledoc false
  # Starts the dev server's launcher (no HTTP listener) for a test.

  use ExUnit.CaseTemplate

  using do
    quote do
      import GPUI.TestSupport.DevServer.Case
    end
  end

  setup do
    start_supervised!(GPUI.DevServer.Launcher)
    :ok
  end
end
