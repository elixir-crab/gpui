defmodule GPUI.Inspector.LocatorTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.Locator

  defp element(index, opts) do
    %{
      index: index,
      order: Keyword.get(opts, :order, index),
      id: opts[:id],
      tag: opts[:tag] || "div",
      role: opts[:role],
      label: opts[:label],
      name: opts[:name],
      text: opts[:text],
      content: opts[:content] || opts[:text] || "",
      ancestors: Keyword.get(opts, :ancestors, [])
    }
  end

  test "string matching prefers id, then label, then exact text, then #id and quoted #id" do
    model = %{
      elements: [
        element(1, id: "save", role: "button", name: "Save", label: "Save file", order: 1),
        element(2, tag: "text", role: "text", text: "Save", name: "Save", order: 2),
        element(3, tag: "text", role: "text", text: "#1", name: "#1", order: 3)
      ]
    }

    assert {:ok, %{index: 1}} = Locator.one(model, "save")
    assert {:ok, %{index: 1}} = Locator.one(model, "Save file")
    assert {:ok, %{index: 2}} = Locator.one(model, "Save")
    assert {:ok, %{index: 1}} = Locator.one(model, "#save")
    assert {:ok, %{index: 1}} = Locator.one(model, "'#save'")
    assert {:ok, %{index: 1}} = Locator.one(model, ~s("#save"))
    # Literal text starting with `#` still matches itself.
    assert {:ok, %{index: 3}} = Locator.one(model, "#1")
  end

  test "ambiguous selectors report every match with index and advise how to narrow" do
    model = %{
      elements: [
        element(1, id: "row-1", role: "listitem", name: "Alpha"),
        element(2, id: "row-2", role: "listitem", name: "Beta")
      ]
    }

    assert {:error, message} = Locator.one(model, role: "listitem")
    assert message =~ "matches 2 elements"
    assert message =~ ~s(0: listitem "Alpha" #row-1)
    assert message =~ ~s(1: listitem "Beta" #row-2)
    assert message =~ "add nth:, within: or a more exact selector"

    assert {:ok, %{id: "row-1"}} = Locator.one(model, role: "listitem", nth: 0)
    assert {:ok, %{id: "row-2"}} = Locator.one(model, role: "listitem", nth: -1)

    assert {:error, oob} = Locator.one(model, role: "listitem", nth: 5)
    assert oob =~ "matches 2, so there is no nth 5"
  end

  test "selectors support within:, has_text:, exact:, and regexes" do
    model = %{
      elements: [
        element(1, id: "panel-a", tag: "div"),
        element(2, id: "ok-a", role: "button", name: "Save draft", ancestors: [1]),
        element(3, id: "panel-b", tag: "div"),
        element(4, id: "ok-b", role: "button", name: "Save", content: "Save now", ancestors: [3])
      ]
    }

    assert {:ok, %{id: "ok-b"}} = Locator.one(model, role: "button", within: "panel-b")
    assert {:ok, %{id: "ok-b"}} = Locator.one(model, role: "button", name: "Save", exact: true)
    assert {:ok, %{id: "ok-b"}} = Locator.one(model, has_text: "/^Save now$/")
    assert {:ok, %{id: "ok-a"}} = Locator.one(model, name: ~r/draft$/)
  end

  test "rejects unknown selector keys, empty/modifier-only selectors, and bad regexes" do
    assert_raise ArgumentError, ~r/unknown selector key :bogus/, fn ->
      Locator.parse(%{bogus: "x"})
    end

    assert_raise ArgumentError, ~r/more than nth\/exact/, fn ->
      Locator.parse(%{nth: 0, exact: true})
    end

    assert_raise ArgumentError, ~r/bad regex/, fn ->
      Locator.regex("/[unclosed/")
    end
  end

  test "a target naming nothing suggests close candidates and generated-id peers, never empty text" do
    model = %{
      elements: [
        element(1, tag: "text", text: ""),
        element(2, role: "button", name: "Discard draft", id: "draft-9f3c51d0e2a84b7c"),
        element(3, role: "button", name: "Item", id: "item_9998887776661"),
        element(4, role: "button", name: "Card", id: "card:p8M2vR9qW4"),
        element(5, role: "button", name: "Save", id: "save")
      ]
    }

    assert Locator.one(model, "#draft-426aec762192fb0d1f0f8e089eedc504") ==
             {:error,
              ~s(nothing matches "#draft-426aec762192fb0d1f0f8e089eedc504"; ) <>
                ~s(close: button "Discard draft" #draft-9f3c51d0e2a84b7c)}

    assert {:error, digit_msg} = Locator.one(model, "item_1734567890123")
    assert digit_msg =~ ~s(close: button "Item" #item_9998887776661)

    assert {:error, mixed_msg} = Locator.one(model, "card:k3J9xQ2mZ8")
    assert mixed_msg =~ ~s(close: button "Card" #card:p8M2vR9qW4)

    # Quoted non-#id string explains that the quotes are part of it.
    assert {:error, quoted_msg} = Locator.one(model, "'save'")

    assert quoted_msg =~
             ~s(the quotes are part of it: without them, "save" is button "Save" #save)
  end
end
