defmodule GPUI.Inspector.Model do
  @moduledoc false
  # The window as `GPUI.Inspector` sees it: each laid-out element joined with its rendered
  # tree node (attributes and ancestors), and the state derived from both: visibility,
  # enabled, checked, selected, expanded, value, focus, editability, role and accessible
  # name.

  # Tags whose own role an element has unless it sets `accessibility_role`.
  @tag_roles %{
    ui_button: "button",
    ui_checkbox: "checkbox",
    ui_switch: "switch",
    ui_input: "textbox",
    text_input: "textbox",
    ui_select: "combobox",
    ui_select_option: "option",
    ui_combobox: "combobox",
    ui_slider: "slider",
    ui_progress: "progressbar",
    ui_radio_group: "radiogroup",
    ui_radio_option: "radio",
    ui_tabs: "tablist",
    ui_tab: "tab",
    ui_dialog: "dialog",
    ui_dropdown_menu_item: "menuitem",
    button: "button",
    ui_virtual_collection: "list",
    ui_virtual_item: "listitem",
    ui_virtual_list: "listbox",
    ui_virtual_list_item: "option",
    ui_tree: "tree",
    ui_tree_item: "treeitem",
    ui_data_table: "grid",
    ui_table_row: "row",
    ui_sidebar_item: "button",
    img: "img",
    scroll: "scrollable"
  }

  # Collections that render only the items in view (`GPUI.UI.virtual_collection/1` and the
  # uniform lists), and the type of their items.
  @lazy_items %{
    ui_virtual_collection: :ui_virtual_item,
    ui_virtual_list: :ui_virtual_list_item,
    ui_tree: :ui_tree_item,
    ui_data_table: :ui_table_row
  }

  # Owned option elements drawn by a control outside the rendered Elixir tree.
  @part_types %{
    ui_select: :ui_select_option,
    ui_combobox: :ui_select_option,
    ui_radio_group: :ui_radio_option,
    ui_tabs: :ui_tab
  }

  # Roles whose name comes from the text inside them when they have no label.
  @named_by_content ~w(button link tab menuitem option checkbox radio switch heading cell
                       row listitem treeitem tooltip dialog alert)

  @editable [:ui_input, :text_input]

  @doc false
  def build(layout, tree) do
    nodes = index_tree(tree)
    viewport = {0.0, 0.0, layout.width / 1, layout.height / 1}
    {laid_out, nodes} = place_parts(layout.elements, nodes)

    elements =
      laid_out
      |> Enum.map(&enrich(&1, nodes, viewport))
      |> Enum.sort_by(& &1.order)

    dialogs = for %{type: :ui_dialog, index: index} <- elements, do: index

    %{
      frame: layout.frame,
      viewport: viewport,
      elements: elements,
      nodes: nodes,
      dialogs: dialogs,
      # Whether anything in the window has keyboard focus, a recorded element or not.
      focus: Map.get(layout, :focus, Enum.any?(elements, & &1.focused))
    }
  end

  @doc "The fields of an element a caller reads (no internals)."
  def public(element) do
    element
    |> Map.drop([:attrs, :ancestors, :clip, :visible_rect, :type, :content, :masked])
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc "A short name for messages: `button \"Save\" #save`."
  def describe(%{} = element) do
    role = element[:role] || element[:tag]

    [
      role,
      element[:name] && inspect(element.name),
      element[:id] && "##{element.id}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc """
  The accessibility nodes under tree position `root`: visible elements with a role (with
  their name, state and children) and text runs; elements without a role give way to
  their children. Text a named element already says is left out of it.
  """
  def aria(model, root) do
    children =
      model.nodes
      |> Enum.group_by(fn {_index, node} -> List.first(node.ancestors) end, &elem(&1, 0))
      |> Map.new(fn {parent, indices} -> {parent, Enum.sort(indices)} end)

    by_index = Map.new(model.elements, &{&1.index, &1})
    aria_nodes(root, children, by_index, model.nodes)
  end

  defp aria_nodes(index, children, by_index, nodes) do
    inner = fn ->
      Enum.flat_map(children[index] || [], &aria_nodes(&1, children, by_index, nodes))
    end

    case by_index[index] do
      # Not laid out: a text node that isn't drawn says nothing; a wrapper may hold some.
      nil ->
        if match?(%{type: :text}, nodes[index]), do: [], else: inner.()

      %{visible: false} ->
        []

      %{role: "text"} = element ->
        text_node(element)

      %{role: nil} ->
        inner.()

      %{type: :ui_dialog} = element ->
        dialog_nodes(element, children, by_index, nodes)

      element ->
        [aria_node(element, unsaid(inner.(), element.name || ""))]
    end
  end

  # An open dialog: its content is inside it, its trigger stays where it is in the page,
  # and it is modal.
  defp dialog_nodes(dialog, children, by_index, nodes) do
    {triggers, inside} =
      Enum.split_with(children[dialog.index] || [], &(nodes[&1].type == :ui_dialog_trigger))

    under = fn indices ->
      Enum.flat_map(indices, &aria_nodes(&1, children, by_index, nodes))
    end

    node = dialog |> aria_node(unsaid(under.(inside), dialog.name || "")) |> Map.put(:modal, true)
    under.(triggers) ++ [node]
  end

  defp text_node(element) do
    case {squish(element[:text] || ""), element[:truncated]} do
      {"", _truncated} -> []
      {text, true} -> [%{role: "text", name: text, truncated: true}]
      {text, _truncated} -> [%{role: "text", name: text}]
    end
  end

  defp unsaid(nodes, said),
    do: Enum.reject(nodes, &(&1.role == "text" and String.contains?(said, &1.name)))

  defp aria_node(element, children) do
    %{
      role: element.role,
      name: element.name,
      description: element.description,
      id: element.id,
      checked: element.checked,
      selected: element.selected,
      expanded: element.expanded,
      focused: element.focused || nil,
      enabled: if(element.enabled, do: nil, else: false),
      value: if(element.role in ~w(textbox combobox slider progressbar), do: element.value),
      options: if(element.type in [:ui_select, :ui_combobox], do: options(element)),
      children: children
    }
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc "Formats `aria/2` nodes as a compact YAML-like accessibility outline."
  def outline(nodes), do: IO.iodata_to_binary(Enum.map(nodes, &outline(&1, 0)))

  # A text run drawn cut short reads in full, marked as more than shows.
  defp outline(%{role: "text", name: name, truncated: true}, depth),
    do: [indent(depth), "- text [truncated]: ", name, "\n"]

  defp outline(%{role: "text", name: name}, depth),
    do: [indent(depth), "- text: ", name, "\n"]

  defp outline(node, depth) do
    name = if node[:name], do: " #{inspect(node.name)}", else: ""
    id = if node[:id], do: " ##{node.id}", else: ""

    flags =
      for {key, value} <- [
            checked: node[:checked],
            selected: node[:selected],
            expanded: node[:expanded],
            modal: node[:modal],
            focused: node[:focused],
            disabled: node[:enabled] == false
          ],
          value not in [nil, false],
          do: if(value == true, do: "#{key}", else: "#{key}=#{value}")

    flags = if flags == [], do: "", else: " [#{Enum.join(flags, ", ")}]"
    value = if node[:value] in [nil, ""], do: "", else: ": #{node.value}"
    children = node[:children] || []
    head = [indent(depth), "- ", node.role, name, id, flags, value]

    if children == [],
      do: [head, "\n"],
      else: [head, ":\n" | Enum.map(children, &outline(&1, depth + 1))]
  end

  defp indent(depth), do: String.duplicate("  ", depth)

  @doc """
  A control's declared options (`ui_select`, `ui_combobox`, `ui_radio_group`, `ui_tabs`),
  each `%{label:, value:}` (with `disabled: true` when disabled), in order; `[]` for other
  elements.
  """
  def options(%{type: type, attrs: attrs})
      when type in [:ui_select, :ui_combobox, :ui_radio_group, :ui_tabs],
      do: Enum.map(attrs[:options] || [], &option/1)

  def options(_element), do: []

  defp option(%{label: label, value: value, disabled: true}),
    do: %{label: label, value: value, disabled: true}

  defp option(%{"label" => label, "value" => value, "disabled" => true}),
    do: %{label: label, value: value, disabled: true}

  defp option(%{label: label, value: value}), do: %{label: label, value: value}
  defp option(%{"label" => label, "value" => value}), do: %{label: label, value: value}
  defp option({label, value}), do: %{label: label, value: value}
  defp option(value) when is_binary(value), do: %{label: value, value: value}

  @doc "Whether `element` is `ancestor` or inside it in the rendered tree."
  def inside?(element, ancestor),
    do: element.index == ancestor.index or ancestor.index in element.ancestors

  ## Lazily rendered collections

  @doc """
  What the tree has in the items of lazy collections that aren't drawn (a virtual list
  renders only the items in view, and those around them): an element for each node
  inside such an item, laid out nowhere (no size, `visible: false`), with `reveal`: the
  tree positions of the `collection` to scroll and of the `item` to scroll it to
  (`item_position/2` says which of its items that is). The outermost undrawn item when
  they nest: it has to be drawn first.
  """
  def offstage(model) do
    laid_out = MapSet.new(model.elements, & &1.index)
    viewport = model.viewport

    for {index, node} <- model.nodes,
        not MapSet.member?(laid_out, index),
        reveal = undrawn_item(model.nodes, laid_out, [index | node.ancestors]) do
      %{
        index: index,
        id: nil,
        tag: Atom.to_string(node.type),
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 0.0,
        order: -1,
        # What it would record drawn: a click handler reads as a button.
        features: if(Map.has_key?(node.attrs, :"phx-click"), do: ["click"], else: []),
        role: nil,
        label: nil,
        text: if(node.type == :text, do: node.content)
      }
      |> enrich(model.nodes, viewport)
      |> Map.put(:reveal, reveal)
    end
  end

  # The outermost drawn lazy collection along `chain` (a node and its ancestors, nearest
  # first) whose item on it isn't drawn.
  defp undrawn_item(nodes, laid_out, chain) do
    chain
    |> Enum.reverse()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn [collection, item] ->
      item_type = @lazy_items[nodes[collection].type]

      if item_type != nil and nodes[item].type == item_type and
           MapSet.member?(laid_out, collection) and not MapSet.member?(laid_out, item),
         do: %{collection: collection, item: item}
    end)
  end

  @doc """
  Where an `offstage/1` element's item is among its collection's items, from 0 (the
  collection's other children, a table's columns, aren't items).
  """
  def item_position(model, %{reveal: %{collection: collection, item: item}}) do
    item_type = @lazy_items[model.nodes[collection].type]

    Enum.count(model.nodes, fn {index, node} ->
      index < item and node.type == item_type and List.first(node.ancestors) == collection
    end)
  end

  ## The rendered tree

  # Numbers the payload as the native renderer does (pre-order; every element and every
  # bare text child counts one; a <text> element's own string is part of it) and keeps
  # each node's type, attributes, ancestors and text content.
  defp index_tree(tree) do
    {_next, nodes, _text} = walk(tree, 0, [], %{})
    nodes
  end

  # A rich text's text is its content, as a <text>'s is.
  defp walk(%{type: :ui_rich_text, attrs: %{text: text} = attrs}, index, ancestors, nodes)
       when is_binary(text) do
    node = tree_node(:ui_rich_text, attrs, ancestors, text)
    {index + 1, Map.put(nodes, index, node), if(displayed?(attrs), do: text, else: "")}
  end

  defp walk(%{type: :text, attrs: attrs, children: children}, index, ancestors, nodes) do
    # Numbers and atoms are text there too (`Message {n}`), as natively.
    text =
      children
      |> Enum.filter(&(is_binary(&1) or is_number(&1) or is_atom(&1)))
      |> Enum.map_join(&to_string/1)

    node = tree_node(:text, attrs, ancestors, text)
    {index + 1, Map.put(nodes, index, node), if(displayed?(attrs), do: text, else: "")}
  end

  defp walk(%{type: type, attrs: attrs, children: children}, index, ancestors, nodes) do
    {next, nodes, texts} =
      Enum.reduce(children, {index + 1, nodes, []}, fn child, {at, nodes, texts} ->
        {next, nodes, text} = walk(child, at, [index | ancestors], nodes)
        {next, nodes, [text | texts]}
      end)

    content = texts |> Enum.reverse() |> Enum.reject(&(&1 == "")) |> Enum.join(" ")
    node = tree_node(type, attrs, ancestors, content)
    # Text that isn't displayed is no part of its container's name (as natively).
    {next, Map.put(nodes, index, node), if(displayed?(attrs), do: content, else: "")}
  end

  defp walk(text, index, ancestors, nodes) when is_binary(text),
    do: {index + 1, Map.put(nodes, index, tree_node(:text, %{}, ancestors, text)), text}

  defp walk(value, index, ancestors, nodes) when is_number(value) or is_atom(value),
    do: walk(to_string(value), index, ancestors, nodes)

  defp walk(_other, index, _ancestors, nodes), do: {index, nodes, ""}

  defp displayed?(%{style: style}) when is_list(style), do: style[:display] != :none
  defp displayed?(_attrs), do: true

  defp tree_node(type, attrs, ancestors, content),
    do: %{type: type, attrs: attrs, ancestors: ancestors, content: content}

  # Control options drawn outside the rendered tree (an open select's options, a radio
  # group's radios, a tab bar's tabs), each recorded with its parent control (`owner`):
  # each becomes a node of its own inside the parent, numbered past the tree's positions,
  # with the option's attributes (`disabled`, `selected`, and for radios `checked`).
  defp place_parts(elements, nodes) do
    next = (nodes |> Map.keys() |> Enum.max(fn -> -1 end)) + 1

    {elements, {nodes, _next}} =
      Enum.map_reduce(elements, {nodes, next}, fn
        %{owner: owner} = part, {nodes, index} when is_map_key(nodes, owner) ->
          parent = nodes[owner]
          type = part_type(part, parent.type)
          attrs = part_attrs(parent, part[:value])
          node = tree_node(type, attrs, [owner | parent.ancestors], part.label)
          {%{part | index: index}, {Map.put(nodes, index, node), index + 1}}

        element, acc ->
          {element, acc}
      end)

    {elements, nodes}
  end

  defp part_type(%{tag: "ui_radio_option"}, _parent_type), do: :ui_radio_option
  defp part_type(%{tag: "ui_tab"}, _parent_type), do: :ui_tab
  defp part_type(%{tag: "ui_select_option"}, _parent_type), do: :ui_select_option
  defp part_type(_part, parent_type), do: Map.get(@part_types, parent_type, :ui_select_option)

  defp part_attrs(parent, value) do
    option = Enum.find(options(parent), &(&1.value == value))
    selected? = parent.attrs[:value] == value

    base = %{
      value: value,
      disabled: (option && option[:disabled]) == true
    }

    if parent.type == :ui_radio_group,
      do: Map.put(base, :checked, selected?),
      else: Map.put(base, :selected, if(selected?, do: true))
  end

  ## Elements

  defp enrich(element, nodes, viewport) do
    node = Map.get_lazy(nodes, element.index, fn -> tree_node(nil, %{}, [], "") end)
    attrs = node.attrs
    type = node.type || tag_atom(element.tag)
    disabled = disabled?(attrs) or Enum.any?(node.ancestors, &disabled?(nodes[&1].attrs))
    clip = clip(element[:clip]) || viewport
    visible_rect = element |> rect() |> intersect(clip) |> intersect(viewport)
    role = role(element, attrs, type)
    label = label(element, attrs)

    Map.merge(element, %{
      # Text runs and images are laid out without their id; the tree has it.
      id: element.id || attrs[:id],
      scroll: scroll(element),
      type: type,
      attrs: attrs,
      ancestors: node.ancestors,
      content: if(element[:text], do: element.text, else: node.content),
      # A text run drawn cut short: `text` and the name are still its whole string.
      truncated: if(element[:truncated] == true, do: true),
      clip: clip,
      visible_rect: visible_rect,
      role: role,
      label: label,
      name: name(element, role, label, node.content, attrs),
      description: description(attrs, label),
      visible: visible_rect != nil,
      enabled: not disabled,
      checked: checked(attrs, role),
      selected: selected(attrs),
      expanded: flag(attrs[:accessibility_expanded]),
      masked: type == :ui_input and flag(attrs[:masked]) == true,
      value: value(element, type, attrs),
      editable: editable(type, disabled, attrs),
      focused: focused(element, type)
    })
  end

  # A scrollable area's offset and how far it can scroll (`[x, y]` window points each).
  defp scroll(%{scroll: [x, y, max_x, max_y]}), do: %{offset: [x, y], max: [max_x, max_y]}
  defp scroll(_element), do: nil

  defp label(element, attrs) do
    element[:label] || attrs[:accessibility_label] || attrs[:label] || attrs[:title] ||
      filled(attrs[:alt])
  end

  # A title names an element that has no other name and describes one that has.
  defp description(attrs, label) do
    filled(attrs[:accessibility_description]) ||
      if attrs[:title] != label, do: filled(attrs[:title])
  end

  defp filled(text) when is_binary(text) and text != "", do: text
  defp filled(_text), do: nil

  defp editable(type, disabled, attrs),
    do: if(type in @editable, do: not disabled and flag(attrs[:readonly]) != true)

  # Reported for what can take focus (and anything that has it).
  defp focused(element, type) do
    if "focus" in element.features or type in @editable or element[:focused],
      do: element[:focused] == true
  end

  defp tag_atom(tag) when is_binary(tag) do
    String.to_existing_atom(tag)
  rescue
    ArgumentError -> nil
  end

  defp tag_atom(_tag), do: nil

  defp disabled?(attrs),
    do: flag(attrs[:disabled]) == true or flag(attrs[:accessibility_disabled]) == true

  # Rendered attributes carry accessibility state as text ("true", "mixed"), component
  # attributes as booleans.
  defp flag(value) when value in [true, "true"], do: true
  defp flag(value) when value in [false, "false"], do: false
  defp flag(value) when value in [:mixed, "mixed"], do: "mixed"
  defp flag(_absent), do: nil

  defp role(element, attrs, type) do
    explicit = attrs[:accessibility_role] || element[:role]

    cond do
      # One spelling whichever side named it: `list_item` (attribute), `listitem` (native).
      explicit -> explicit |> to_string() |> String.downcase() |> String.replace("_", "")
      # `alt=""`: a decorative image, left out of the accessibility tree.
      type == :img and attrs[:alt] == "" and is_nil(filled(attrs[:label])) -> nil
      role = @tag_roles[type] -> role
      element.tag == "text" -> "text"
      # An element answering clicks without a role reads as the button it acts as.
      "click" in element.features -> "button"
      true -> nil
    end
  end

  defp name(element, role, label, content, attrs) do
    cond do
      label not in [nil, ""] -> label
      element[:text] -> element.text
      role in @named_by_content and content != "" -> squish(content)
      attrs[:placeholder] -> attrs[:placeholder]
      true -> nil
    end
  end

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  # A checkable role reads unchecked when nothing says otherwise (false attributes are
  # left out of the rendered tree).
  defp checked(attrs, role) do
    case flag(attrs[:checked]) || flag(attrs[:accessibility_checked]) do
      nil -> if role in ~w(checkbox switch radio menuitemcheckbox), do: false
      checked -> checked
    end
  end

  defp selected(attrs), do: flag(attrs[:selected]) || flag(attrs[:accessibility_selected])

  defp value(_element, :ui_progress, %{indeterminate: true}), do: nil

  defp value(element, _type, attrs) do
    cond do
      flag(attrs[:masked]) == true -> nil
      is_binary(element[:value]) -> element.value
      Map.has_key?(attrs, :value) -> attrs.value
      Map.has_key?(attrs, :accessibility_value) -> attrs.accessibility_value
      true -> nil
    end
  end

  defp clip([x, y, w, h]), do: {x, y, w, h}
  defp clip(_none), do: nil

  @doc false
  def intersect(nil, _rect), do: nil
  def intersect(_rect, nil), do: nil

  def intersect({x1, y1, w1, h1}, {x2, y2, w2, h2}) do
    left = max(x1, x2)
    top = max(y1, y2)
    right = min(x1 + w1, x2 + w2)
    bottom = min(y1 + h1, y2 + h2)
    if right > left and bottom > top, do: {left, top, right - left, bottom - top}
  end

  @doc """
  The point an action aims at: the centre of what is visible of it. A switch or checkbox
  is laid out as wide as its row but answers only on its toggle and label, which start
  at its left edge, so it is aimed at there.
  """
  def center(%{tag: tag, visible_rect: {x, y, w, h}}) when tag in ~w(ui_switch ui_checkbox),
    do: {x + min(w / 2, h), y + h / 2}

  def center(%{visible_rect: {x, y, w, h}}), do: {x + w / 2, y + h / 2}
  def center(element), do: {element.x + element.width / 2, element.y + element.height / 2}

  @doc "Laid-out elements containing a point, topmost first."
  def stack(model, {x, y}) do
    by_index = Map.new(model.elements, &{&1.index, &1})

    model.elements
    |> Enum.filter(&(within?({x, y}, rect(&1)) and within?({x, y}, &1.clip)))
    |> Enum.sort_by(&stack_order(&1, by_index), :desc)
  end

  # Owned parts (tabs, radio options) are painted inside their owner even though the
  # owner's component bounds are recorded after its children prepaint: put each part
  # above its owner so hit-testing picks the option, not the whole control.
  defp stack_order(%{owner: owner, order: order}, by_index) when is_integer(owner) do
    owner_order =
      case by_index[owner] do
        %{order: o} -> o
        nil -> order
      end

    {max(order, owner_order), 1, order}
  end

  defp stack_order(%{order: order}, _by_index), do: {order, 0, order}

  defp within?({x, y}, {rx, ry, rw, rh}), do: x >= rx and x < rx + rw and y >= ry and y < ry + rh
  defp rect(element), do: {element.x, element.y, element.width, element.height}

  @doc """
  What would take pointer input at `point` instead of `element`: an element drawn over it
  there that handles input and is not inside it, or an open dialog it is not in. Nil when
  the element receives it.
  """
  def covering(model, element, point) do
    above =
      model
      |> stack(point)
      |> Enum.take_while(&(&1.order > element.order))
      |> Enum.find(&(&1.features != [] and not inside?(&1, element) and not inside?(element, &1)))

    cond do
      above ->
        above

      model.dialogs != [] and not in_dialog?(model, element) ->
        dialog = List.last(model.dialogs)

        %{
          tag: "ui_dialog",
          role: "dialog",
          index: dialog,
          name: model.nodes[dialog].attrs[:title],
          id: model.nodes[dialog].attrs[:id]
        }

      true ->
        nil
    end
  end

  @doc "Whether `element` is in the topmost open dialog."
  def in_dialog?(%{dialogs: []}, _element), do: false

  def in_dialog?(%{dialogs: dialogs}, element),
    do: List.last(dialogs) in [element.index | element.ancestors]

  @doc """
  The nearest scrollable area holding `element`: among its ancestors, or by geometry for
  an element the rendered tree doesn't place.
  """
  def scroll_area(model, %{ancestors: []} = element) do
    model.elements
    |> Enum.filter(
      &("scroll" in &1.features and &1.index != element.index and contains?(&1, element))
    )
    |> Enum.min_by(&(&1.width * &1.height), fn -> nil end)
  end

  def scroll_area(model, element) do
    by_index = Map.new(model.elements, &{&1.index, &1})

    Enum.find_value(element.ancestors, &scrolling(by_index[&1]))
  end

  defp scrolling(%{features: features} = area), do: if("scroll" in features, do: area)
  defp scrolling(nil), do: nil

  defp contains?(area, element),
    do:
      element.x >= area.x - 1 and element.x + element.width <= area.x + area.width + 1 and
        (area.height == 0 or element.height <= area.height + 1)
end
