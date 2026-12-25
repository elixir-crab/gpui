defmodule GPUI.DevServer.ToolsTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Tools

  test "an inspector command spec becomes an MCP tool with an app argument" do
    spec = %{
      "name" => "click",
      "description" => "Click a target.",
      "args" => %{
        "type" => "object",
        "properties" => %{"target" => %{"type" => ["string", "array"]}},
        "required" => ["target"]
      }
    }

    assert %{
             "name" => "click",
             "description" => "Click a target.",
             "inputSchema" => %{
               "type" => "object",
               "properties" => %{"target" => %{"type" => ["string", "array"]}, "app" => app},
               "required" => ["target"]
             }
           } = Tools.app_tool(spec)

    assert app["type"] == "string"
  end

  test "a command without arguments still gets an object schema" do
    assert %{"inputSchema" => %{"type" => "object", "properties" => %{"app" => _}}} =
             Tools.app_tool(%{"name" => "windows", "description" => "List.", "args" => %{}})
  end

  test "the server's own inspector specs all map to valid tools" do
    tools =
      for spec <- GPUI.Inspector.Server.specs() |> JSON.encode!() |> JSON.decode!() do
        tool = Tools.app_tool(spec)
        assert is_binary(tool["name"]) and tool["description"] not in [nil, ""]
        assert tool["inputSchema"]["type"] == "object"
        tool
      end

    by_name = Map.new(tools, &{&1["name"], &1})
    assert %{"query" => _} = by_name["find"]["inputSchema"]["properties"]
    assert %{"target" => _, "text" => _} = by_name["fill"]["inputSchema"]["properties"]
    assert %{"target" => _} = by_name["expect"]["inputSchema"]["properties"]
    assert by_name["screenshot"]
    assert by_name["logs"]
  end

  test "reply_timeout/1 exceeds the tool's own timeout when it is longer than the default" do
    default = Tools.reply_timeout(%{})
    assert default == 120_000
    assert Tools.reply_timeout(%{"timeout" => 5_000}) == default
    assert Tools.reply_timeout(%{"timeout" => 180_000}) > 180_000
    assert Tools.reply_timeout(%{"timeout" => -10}) == default
    assert Tools.reply_timeout(%{"timeout" => "invalid"}) == default
  end
end
