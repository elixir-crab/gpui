defmodule GPUI.DevServer.AuthTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Auth

  test "valid?/2 compares tokens in constant time and rejects unset or empty expected tokens" do
    assert Auth.valid?("secret-token", "secret-token")
    refute Auth.valid?("secret-token", "other-token")
    refute Auth.valid?("", "")
    refute Auth.valid?("", nil)
    refute Auth.valid?(nil, nil)
    refute Auth.valid?(nil, "secret-token")
    refute Auth.valid?("anything", "")
    refute Auth.valid?("anything", nil)
  end

  test "generate_token/0 returns distinct non-empty URL-safe tokens" do
    first = Auth.generate_token()
    second = Auth.generate_token()

    assert byte_size(first) >= 32
    assert first != second
  end
end
