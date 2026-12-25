defmodule GPUI.Inspector.VirtualListsTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector
  alias GPUI.Inspector.Model

  # A virtual collection of four messages, the first two drawn, then a footer. Numbered
  # in pre-order as the native renderer numbers it: root 0, collection 1, then each item
  # and its text (2-3, 4-5, 6-7, 8-9); the fourth also has a click handler (10, its text
  # 11) and a button (12, text 13); footer 14.
  defp collection_tree do
    %{
      type: :div,
      attrs: %{},
      children: [
        %{
          type: :ui_virtual_collection,
          attrs: %{id: "messages", label: "Messages"},
          children: Enum.map(1..4, &message/1)
        },
        %{type: :text, attrs: %{id: "footer"}, children: ["Footer"]}
      ]
    }
  end

  defp message(4) do
    %{
      type: :ui_virtual_item,
      attrs: %{id: "message-4"},
      children: [
        text(["Message ", 4]),
        %{type: :div, attrs: %{"phx-click": "archive"}, children: [text(["Archive"])]},
        %{type: :button, attrs: %{}, children: [text(["Open"])]}
      ]
    }
  end

  defp message(n),
    do: %{type: :ui_virtual_item, attrs: %{id: "message-#{n}"}, children: [text(["Message ", n])]}

  defp text(children), do: %{type: :text, attrs: %{}, children: children}

  defp element(index, tag, {x, y, w, h}, extra \\ []) do
    %{
      id: extra[:id],
      index: index,
      tag: tag,
      x: x / 1,
      y: y / 1,
      width: w / 1,
      height: h / 1,
      order: index,
      features: extra[:features] || [],
      role: nil,
      label: nil,
      text: extra[:text],
      scroll: extra[:scroll]
    }
  end

  defp collection_elements do
    [
      element(0, "div", {0, 0, 400, 300}),
      element(1, "ui_virtual_collection", {0, 0, 400, 100},
        id: "messages",
        features: ["scroll"],
        scroll: [0.0, 0.0, 0.0, 120.0]
      ),
      element(2, "ui_virtual_item", {0, 0, 400, 50}, id: "message-1"),
      element(3, "text", {10, 10, 100, 20}, text: "Message 1"),
      element(4, "ui_virtual_item", {0, 50, 400, 50}, id: "message-2"),
      element(5, "text", {10, 60, 100, 20}, text: "Message 2"),
      element(14, "text", {0, 100, 100, 20}, text: "Footer")
    ]
  end

  defp model do
    Model.build(
      %{frame: 1, width: 400.0, height: 300.0, elements: collection_elements()},
      collection_tree()
    )
  end

  defmodule LazyDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts),
      do: Agent.start_link(fn -> %{events: [], snapshots: [], elements: opts[:elements]} end)

    @impl GPUI.Display
    def sync(display, snapshot),
      do: Agent.update(display, &%{&1 | snapshots: [snapshot | &1.snapshots]})

    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      elements = Agent.get(display, & &1.elements)

      {:ok,
       %{
         window_id: window_id,
         frame: 1,
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: elements
       }}
    end
  end

  defmodule LazyView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns), do: to_element(assigns.tree)

    defp to_element(%{type: type, attrs: attrs, children: children}),
      do: %GPUI.Element{
        type: type,
        attrs: Map.to_list(attrs),
        children: Enum.map(children, &to_element/1)
      }

    defp to_element(other), do: other
  end

  defp shift_for_viewport(elements),
    do: Enum.map(elements, &%{&1 | index: &1.index + 1})

  defmodule LazyApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(tree) do
      {:ok,
       [
         window "Lazy" do
           size(400, 300)
           root(LazyView, tree: tree)
         end
       ]}
    end
  end

  test "a virtual collection reads as a list of list items with scroll state and keeps following indices" do
    model = model()
    by_id = Map.new(model.elements, &{&1.id, &1})

    assert %{role: "list", name: "Messages", scroll: scroll} = by_id["messages"]
    assert scroll == %{offset: [0.0, 0.0], max: [0.0, 120.0]}

    assert %{role: "listitem", name: "Message 2", visible: true} = by_id["message-2"]
    assert %{role: "text", id: "footer"} = by_id["footer"]

    assert [
             %{
               role: "list",
               id: "messages",
               children: [%{role: "listitem", name: "Message 1"}, %{name: "Message 2"}]
             },
             %{role: "text", name: "Footer"}
           ] = Model.aria(model, 0)
  end

  test "undrawn items are offstage so find/3 with nth: counts every item consistently" do
    offstage = Map.new(Model.offstage(model()), &{&1.index, &1})

    # The undrawn items and their children; nothing drawn, nothing outside the collection.
    assert offstage |> Map.keys() |> Enum.sort() == Enum.to_list(6..13)

    assert %{id: "message-4", role: "listitem", name: "Message 4 Archive Open", visible: false} =
             offstage[8]

    assert %{role: "button", name: "Archive"} = offstage[10]
    assert %{role: "button", name: "Open"} = offstage[12]

    runtime =
      start_runtime!(LazyApp,
        args: collection_tree(),
        display: LazyDisplay,
        display_opts: [elements: shift_for_viewport(collection_elements())]
      )

    # Drawn items are returned at their nth index; undrawn nth returns [] instead of wrapping.
    assert [%{id: "message-1"}] = Inspector.find(runtime, role: "listitem", nth: 0)
    assert [%{id: "message-2"}] = Inspector.find(runtime, role: "listitem", nth: 1)
    assert [] = Inspector.find(runtime, role: "listitem", nth: 2)
    assert [] = Inspector.find(runtime, role: "listitem", nth: -1)
  end

  test "uniform lists, trees, and data tables report roles and 2D scroll state" do
    # 0: div, 1: ui_virtual_list, 2: ui_virtual_list_item, 3: text,
    # 4: ui_tree, 5: ui_tree_item, 6: text,
    # 7: ui_data_table, 8: ui_table_column, 9: ui_table_row, 10: text
    tree = %{
      type: :div,
      attrs: %{},
      children: [
        %{
          type: :ui_virtual_list,
          attrs: %{id: "vlist", label: "Files"},
          children: [
            %{type: :ui_virtual_list_item, attrs: %{id: "f1"}, children: [text(["mix.exs"])]}
          ]
        },
        %{
          type: :ui_tree,
          attrs: %{id: "outline", label: "Outline"},
          children: [
            %{type: :ui_tree_item, attrs: %{id: "n1"}, children: [text(["Root"])]}
          ]
        },
        %{
          type: :ui_data_table,
          attrs: %{id: "grid", label: "Metrics"},
          children: [
            %{type: :ui_table_column, attrs: %{id: "c1", label: "Name"}, children: []},
            %{type: :ui_table_row, attrs: %{id: "r1"}, children: [text(["CPU"])]}
          ]
        }
      ]
    }

    elements = [
      element(0, "div", {0, 0, 400, 300}),
      element(1, "ui_virtual_list", {0, 0, 400, 80},
        id: "vlist",
        features: ["scroll", "focus"],
        scroll: [0.0, 24.0, 0.0, 200.0]
      ),
      element(2, "ui_virtual_list_item", {0, 0, 400, 24}, id: "f1", features: ["click"]),
      element(3, "text", {8, 4, 80, 16}, text: "mix.exs"),
      element(4, "ui_tree", {0, 90, 400, 80},
        id: "outline",
        features: ["scroll", "focus"],
        scroll: [0.0, 0.0, 0.0, 40.0]
      ),
      element(5, "ui_tree_item", {0, 90, 400, 24}, id: "n1", features: ["click"]),
      element(6, "text", {8, 94, 60, 16}, text: "Root"),
      element(7, "ui_data_table", {0, 180, 400, 100},
        id: "grid",
        features: ["scroll", "scroll_x", "focus"],
        scroll: [15.0, 30.0, 120.0, 300.0]
      ),
      element(9, "ui_table_row", {0, 200, 400, 24}, id: "r1", features: ["click"]),
      element(10, "text", {8, 204, 40, 16}, text: "CPU")
    ]

    runtime =
      start_runtime!(LazyApp,
        args: tree,
        display: LazyDisplay,
        display_opts: [elements: shift_for_viewport(elements)]
      )

    assert [%{role: "listbox", scroll: vlist_scroll}] = Inspector.find(runtime, "vlist")
    assert vlist_scroll == %{offset: [0.0, 24.0], max: [0.0, 200.0]}

    assert [%{role: "option", name: "mix.exs"}] = Inspector.find(runtime, "f1")
    assert [%{role: "tree", scroll: tree_scroll}] = Inspector.find(runtime, "outline")
    assert tree_scroll == %{offset: [0.0, 0.0], max: [0.0, 40.0]}
    assert [%{role: "treeitem", name: "Root"}] = Inspector.find(runtime, "n1")

    assert [
             %{
               role: "grid",
               features: ["scroll", "scroll_x", "focus"],
               scroll: %{offset: [15.0, 30.0], max: [120.0, 300.0]}
             }
           ] = Inspector.find(runtime, "grid")

    assert [%{role: "row", name: "CPU"}] = Inspector.find(runtime, "r1")
  end
end
