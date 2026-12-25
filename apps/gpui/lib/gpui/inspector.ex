defmodule GPUI.Inspector do
  @moduledoc """
  Inspect and drive a running GPUI application: where every element is laid out on screen
  and what state it is in, what is under a point, an accessibility outline of the window,
  its rendered tree, root assigns, handled events, waiting assertions that retry until a
  condition holds, and mouse and keyboard actions dispatched through GPUI's own event
  pipeline.

  Every function takes a `GPUI.Runtime` (`runtimes/0` lists this node's) and options:

    * `:window` - a window id; the first window by default.

  Positions are window points from the content's top-left. A *target* is an element id,
  an accessibility label, a text run's text, `{x, y}`, or a selector such as
  `[role: "button", name: "Save"]` or `%{text: "/^Total/", within: "summary"}` (see
  `GPUI.Inspector.Locator`).

  ## Elements and their state

  `layout/2`, `find/3` and `tree/2` give each element its bounds, `features` (the
  interactions it handles) and state: `visible` (non-zero size, inside the window and not
  clipped away by a scrolling or clipping container), `enabled`, `checked`, `selected`,
  `expanded`, `value` (inputs and selects), `focused`, `editable`, its `role` and
  accessible `name`. `aria_snapshot/2` gives the same as a compact accessibility tree.

  Reads wait for the frame that drew the window's latest tree: right after
  `GPUI.Runtime.send_view/3` (or anything else the runtime synchronized) returns, they
  wait for the window to draw what the view rendered, so they see it. A change the view
  makes later (a message sent with `send/2`, a timer, a task's result) isn't there yet:
  `wait_for/3` or `expect/4` waits for it. Each element's bounds come from the frame that
  drew the very tree its id, role and state come from. A display that names the tree each
  frame drew (`GPUI.Display.Native`) gives that exact pair even while the view keeps
  changing; with another display a read during which the window's tree changed is retried.
  Reads raise once `:timeout` (5000 ms by default) passes without such a read.

  ## Acting on the window

  `click/3`, `dblclick/3`, `hover/3`, `move/3`, `down/3`, `up/3`, `drag/4`, `scroll/4`,
  `scroll_to/3`, `press/3`, `type/3`, `fill/4`, `clear/3`, `focus/3`, `blur/2`, `check/3`,
  `uncheck/3`, and `select_option/4` drive the window through GPUI's own event dispatch
  (`Window::dispatch_event` and `Window::dispatch_keystroke`), so hit testing, focus, and
  key bindings are the application's real ones.

  Actions wait until their target is actionable (visible, stable across two frames,
  enabled, editable where text goes in, and not covered at the target point, including by
  an open dialog) and return what happened: the handled `events` and `effect`
  (`%{handled:, assigns_changed:, redrawn:, verdict:}`). Text typed or filled into a
  masked `GPUI.UI.input/1` (or when the focused element cannot be determined within 200 ms)
  is replaced with `"[masked]"` in results, events, and errors.

  Layout and input come from the display (`c:GPUI.Display.inspect_layout/2` and
  `c:GPUI.Display.inject_input/3`; the native display records layout only once something
  asks). A renderer-independent test display has a tree, events and assigns, and returns a
  clear error for layout reads and input injection.
  """

  alias GPUI.Inspector.{Drawn, Locator, Model, Screenshot}
  alias GPUI.Runtime

  @timeout 5_000
  @settle_ms 60
  @masking_read_ms 200
  @scroll_attempts 20
  @pointer_checks [:visible, :stable, :enabled, :receives]
  @hover_checks [:visible, :stable, :receives]
  @state_keys [
    :role,
    :name,
    :visible,
    :enabled,
    :checked,
    :selected,
    :expanded,
    :value,
    :focused,
    :editable
  ]
  @assertions ~w(text value visible hidden enabled disabled checked focused selected expanded
                 count assigns screenshot)a
  @assertion_extras ~w(equals exact max_diff_pixels max_diff_pixel_ratio threshold mask dir
                       update results_dir)a
  @non_text_keys ~w(tab enter return escape esc up down left right home end pageup pagedown
                    backspace delete)
  @modifiers ~w(shift alt option ctrl control cmd command super win platform primary secondary fn)

  @typedoc "An element id, label or text, a window point, or a selector (`GPUI.Inspector.Locator`)."
  @type target :: Locator.t()

  @doc "The `GPUI.Runtime` processes running on this node."
  @spec runtimes() :: [pid()]
  def runtimes do
    for pid <- Process.list(),
        match?({GPUI.Runtime, :init, 1}, initial_call(pid)),
        do: pid
  end

  defp initial_call(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> Keyword.get(dictionary, :"$initial_call")
      nil -> nil
    end
  end

  @doc "The runtime's windows: `id`, `title`, and `size` (`[width, height]` in window points)."
  @spec windows(GenServer.server()) :: [map()]
  def windows(runtime) do
    for window <- snapshot!(runtime).windows do
      %{id: window.id, title: window[:title], size: size(window[:size])}
    end
  end

  defp size({w, h}), do: [w, h]
  defp size(other), do: other

  @doc """
  The window's elements as laid out in the frame that drew its latest tree (containers,
  text runs, images, inputs and controls): `id` (when it has one), `index` (pre-order
  position in the tree), `tag`, `x`, `y`, `width`, `height`, paint `order` (later is
  drawn over earlier), `features` (`click`, `file_drop`, `focus`, `scroll`, and
  `scroll_x` for a data table whose columns scroll sideways), `role`, `name`, `label`,
  `text`, and state (`visible`, `enabled`, `checked`, `selected`, `expanded`, `value`,
  `focused`, `editable`, each when it applies). Collections whose scroll handles expose
  scroll state (`GPUI.UI.virtual_collection/1`, `GPUI.UI.virtual_list/1`,
  `GPUI.UI.tree/1`, `GPUI.UI.data_table/1`) also report `scroll`: `offset` and `max` as
  `[x, y]` in window points.
  """
  @spec layout(GenServer.server(), keyword()) :: map()
  def layout(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    model = model(runtime, window_id)

    %{
      window_id: window_id,
      frame: model.frame,
      width: elem(model.viewport, 2),
      height: elem(model.viewport, 3),
      elements: Enum.map(model.elements, &Model.public/1)
    }
  end

  # The window's model: its tree and the layout of the frame that drew it (`Drawn`),
  # waiting for that frame until `budget` (`Drawn.budget/1`) runs out.
  defp model(runtime, window_id, budget \\ Drawn.budget(@timeout), headless? \\ nil) do
    case drawn!(runtime, window_id, budget, headless?) do
      %{layout: nil} ->
        raise ArgumentError, "this display has no layout to inspect (not GPUI.Display.Native)"

      %{layout: layout, tree: tree} ->
        Model.build(layout, tree)
    end
  end

  defp drawn!(runtime, window_id, budget, headless? \\ nil) do
    result =
      if is_boolean(headless?),
        do: Drawn.read(runtime, window_id, budget, headless?),
        else: Drawn.read(runtime, window_id, budget)

    case result do
      {:ok, drawn} -> drawn
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  The window's rendered tree, each node with its `tag`, `id`, `text`, `label`, `events`
  (`phx-*` names and values) and, when laid out, `bounds`, `features` and its state
  (`role`, `name`, `visible`, `enabled`, `checked`, `selected`, `expanded`, `value`,
  `focused`, `editable`). Without `all: true`, nodes carrying none of those are left out
  and their children take their place. A display without layout (a test display) gives
  the tree alone; a window that hasn't drawn its latest change raises, as other reads do.
  """
  @spec tree(GenServer.server(), keyword()) :: map() | [map()]
  def tree(runtime, opts \\ []) do
    %{tree: tree, layout: layout} =
      drawn!(runtime, window_id(runtime, opts), Drawn.budget(@timeout))

    laid_out = if layout, do: Model.build(layout, tree).elements, else: []
    by_index = Map.new(laid_out, &{&1.index, &1})
    by_id = for %{id: id} = element <- laid_out, id != nil, into: %{}, do: {id, element}

    by_owner =
      laid_out
      |> Enum.filter(&is_integer(&1[:owner]))
      |> Enum.group_by(& &1.owner)

    {nodes, _next} = node(tree, 0, {by_id, by_index, by_owner}, Keyword.get(opts, :all, false))

    case nodes do
      [root] -> root
      many -> many
    end
  end

  # Walks the payload in the order the native renderer numbers it: every element and
  # every bare text child counts one; a <text> element's own string is part of it.
  defp node(%{type: :text, attrs: attrs, children: children}, index, laid_out, _all?) do
    text =
      children
      |> Enum.filter(&(is_binary(&1) or is_number(&1) or is_atom(&1)))
      |> Enum.map_join(&to_string/1)

    element = match(laid_out, attrs[:id], index, fn element -> element[:text] == text end)
    {[compact(%{tag: :text, id: attrs[:id], text: text}, element)], index + 1}
  end

  defp node(%{type: type, attrs: attrs, children: children}, index, laid_out, all?) do
    {children, next} =
      Enum.flat_map_reduce(children, index + 1, fn child, at ->
        node(child, at, laid_out, all?)
      end)

    {texts, elements} = Enum.split_with(children, &is_binary/1)
    id = attrs[:id]
    tag = Atom.to_string(type)
    element = match(laid_out, id, index, &(&1.tag == tag))

    events =
      for {key, value} <- attrs,
          name = Atom.to_string(key),
          String.starts_with?(name, "phx-"),
          into: %{},
          do: {String.replace_prefix(name, "phx-", ""), value}

    parts =
      laid_out
      |> elem(2)
      |> Map.get(index, [])
      |> Enum.map(&part_node/1)

    node =
      compact(
        %{
          tag: type,
          id: id,
          text: if(texts == [], do: nil, else: Enum.join(texts, " ")),
          label: attrs[:accessibility_label] || attrs[:label] || attrs[:title],
          events: if(events == %{}, do: nil, else: events),
          class: if(all?, do: attrs[:class]),
          children: elements ++ parts
        },
        element
      )

    keep? = all? or Enum.any?([:id, :text, :label, :events], &Map.has_key?(node, &1))
    {if(keep?, do: [node], else: elements), next}
  end

  defp node(text, index, _laid_out, _all?) when is_binary(text), do: {[text], index + 1}

  defp node(value, index, _laid_out, _all?) when is_number(value) or is_atom(value),
    do: {[to_string(value)], index + 1}

  defp node(_other, index, _laid_out, _all?), do: {[], index}

  # The laid-out element for a node: by id, else by tree position when it looks the same.
  defp match({by_id, by_index, _by_owner}, id, index, same?) do
    cond do
      id && by_id[id] -> by_id[id]
      (element = by_index[index]) && element.id == id && same?.(element) -> element
      true -> nil
    end
  end

  defp part_node(part), do: compact(%{tag: part.type, label: part.label}, part)

  defp compact(node, nil), do: Map.reject(node, fn {_key, value} -> value in [nil, []] end)

  defp compact(node, element) do
    node
    |> Map.merge(%{bounds: bounds(element), features: element.features})
    |> Map.merge(Map.take(element, @state_keys))
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc """
  Laid-out elements matching `query`. A string matches elements whose id, label, name or
  text contains it (case-insensitive; `#id` matches ids containing `id`): the element
  with exactly that id first, then those whose label, name or text it is, then the rest,
  each in paint order. A selector (see `GPUI.Inspector.Locator`) returns every match, or
  with `nth:` only that element, counted among a lazy collection's undrawn items too,
  once it is drawn (`[]` until then, or when there is none).
  """
  @spec find(GenServer.server(), String.t() | target(), keyword()) :: [map()]
  def find(runtime, query, opts \\ []) do
    window_id = window_id(runtime, opts)

    model(runtime, window_id)
    |> matching(query)
    |> Enum.map(&Model.public/1)
  end

  defp matching(model, query) when is_binary(query) do
    needle = String.downcase(query)
    id_needle = String.replace_prefix(needle, "#", "")
    texts = &Enum.filter([&1.label, &1.name, &1[:text]], fn text -> is_binary(text) end)
    contains? = &String.contains?(String.downcase(&1), &2)

    model.elements
    |> Enum.filter(fn element ->
      (is_binary(element.id) and contains?.(element.id, id_needle)) or
        Enum.any?(texts.(element), &contains?.(&1, needle))
    end)
    |> Enum.sort_by(fn element ->
      cond do
        is_binary(element.id) and String.downcase(element.id) == id_needle -> 0
        Enum.any?(texts.(element), &(String.downcase(&1) == needle)) -> 1
        true -> 2
      end
    end)
  end

  # A selector's `nth` counts among every item, drawn or not (a lazy list's items out of
  # view, `Model.offstage/1`), returning that element only when it is drawn.
  defp matching(model, selector) do
    case Locator.parse(selector) do
      {:selector, %{nth: nth}} when is_integer(nth) ->
        everything = %{model | elements: model.elements ++ Model.offstage(model)}

        case everything |> Locator.all(selector) |> Enum.at(nth) do
          nil -> []
          element -> Enum.filter(model.elements, &(&1.index == element.index))
        end

      _point_or_all ->
        Locator.all(model, selector)
    end
  end

  @doc """
  What is under a point: `stack` (every laid-out element containing it, topmost first),
  `top`, and per interaction the topmost element that handles it (`click`, `file_drop`,
  `focus`, `scroll`).
  """
  @spec at(GenServer.server(), {number(), number()}, keyword()) :: map()
  def at(runtime, {x, y}, opts \\ []) do
    hit(model(runtime, window_id(runtime, opts)), {x, y})
  end

  defp hit(model, point) do
    stack = Model.stack(model, point)

    handlers =
      for feature <- ~w(click file_drop focus scroll),
          element = Enum.find(stack, &(feature in &1.features)),
          into: %{},
          do: {feature, name(element)}

    %{
      point: Tuple.to_list(point),
      top: (top = List.first(stack)) && name(top),
      handlers: handlers,
      stack: Enum.map(stack, &summary/1)
    }
  end

  defp name(%{id: id}) when is_binary(id), do: id
  defp name(%{text: text}) when is_binary(text), do: "text #{inspect(text)}"
  defp name(%{tag: tag, index: index}), do: "#{tag} ##{index}"

  defp summary(element),
    do:
      element
      |> Map.take([:id, :tag, :features, :label, :text])
      |> Map.reject(&(elem(&1, 1) in [nil, []]))

  @doc """
  The window as an accessibility tree: each visible element with a role, its accessible
  name and state, and the text between them, nested as on screen. Returns
  `%{snapshot: text}` in a YAML-like outline, with an element's `#id` after its name when
  it has one:

      - button "Save" #save [disabled]
      - textbox "Title" #title: Invoice
      - checkbox "Send copy" #copy [checked]
      - list:
        - listitem "First" #row-1
        - text: More below

  `format: :tree` returns the nodes instead (`role`, `name`, `id`, state, a select's or
  combobox's `options` as `%{label:, value:}`, `children`).
  `within: target` limits it to one element.
  """
  @spec aria_snapshot(GenServer.server(), keyword()) :: map()
  def aria_snapshot(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    model = model(runtime, window_id)

    roots =
      case opts[:within] do
        nil ->
          [0]

        within ->
          case Locator.one(model, within) do
            {:ok, element} -> [element.index]
            {:point, _point} -> raise ArgumentError, "within: needs an element, not a point"
            {:error, message} -> raise ArgumentError, message
          end
      end

    nodes = Enum.flat_map(roots, &Model.aria(model, &1))

    case opts[:format] do
      format when format in [:tree, "tree"] -> %{nodes: nodes}
      _yaml -> %{snapshot: Model.outline(nodes)}
    end
  end

  ## Acting

  @doc """
  Clicks `target`: moves the pointer to its centre (or `at: {dx, dy}` from its top-left),
  presses and releases. Waits until it is visible, stable, enabled and receives the click.
  Options: `:button` (`"left"`, `"right"`, `"middle"`), `:modifiers` (any of
  `"shift"`, `"alt"`, `"option"`, `"ctrl"`, `"control"`, `"cmd"`, `"command"`, `"super"`,
  `"win"`, `"platform"`, `"primary"`, `"secondary"`, `"fn"`), `:at` (`{dx, dy}` or
  `[dx, dy]`), `:click_count`, `:option`, `:timeout`, `:force`, `:window`.

  On a select or combobox, `option:` (its label or value) opens it and chooses that
  option in one step, as `select_option/4` does. A click without it only opens the list:
  the effect's verdict then says to pass `option:`. An open select's options are in the
  layout too (role `option`, inside the select): `click` one as any other element.
  """
  @spec click(GenServer.server(), target(), keyword()) :: map()
  def click(runtime, target, opts \\ []) do
    case Keyword.pop(opts, :option) do
      {nil, opts} -> press_click(runtime, target, opts)
      {option, opts} -> select_option(runtime, target, option, opts)
    end
  end

  defp press_click(runtime, target, opts) do
    {result, _element} = click_element(runtime, target, opts)
    result
  end

  defp click_element(runtime, target, opts) do
    press = press_opts(opts)
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    clicks = max(Keyword.get(opts, :click_count, 1), 1)

    result =
      runtime
      |> act(window_id, aimed(element, point, model), fn ->
        input!(runtime, window_id, :move, point)

        for count <- 1..clicks do
          input!(runtime, window_id, :down, point, [clicks: count] ++ press)
          input!(runtime, window_id, :up, point, [clicks: count] ++ press)
        end
      end)
      |> opened_select(element)

    {result, element}
  end

  # Opening a select changes nothing in the app: say how to choose in it.
  defp opened_select(%{events: [], effect: effect} = result, %{type: type} = element)
       when type in [:ui_select, :ui_combobox] do
    hint =
      "; a click only opens #{Model.describe(element)}: click it with option: LABEL " <>
        "or use select_option to choose one"

    %{result | effect: %{effect | verdict: effect.verdict <> hint}}
  end

  defp opened_select(result, _element), do: result

  @doc "Double-clicks `target` (a second press and release with click count 2); as `click/3`."
  @spec dblclick(GenServer.server(), target(), keyword()) :: map()
  def dblclick(runtime, target, opts \\ []),
    do: click(runtime, target, Keyword.put(opts, :click_count, 2))

  @doc """
  Moves the pointer over `target` (or `at: {dx, dy}` from its top-left), once it is
  visible, stable and would receive it.
  """
  @spec hover(GenServer.server(), target(), keyword()) :: map()
  def hover(runtime, target, opts \\ []) do
    mods = validate_modifiers!(Keyword.get(opts, :modifiers, []))
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @hover_checks, opts)

    act(runtime, window_id, aimed(element, point, model), fn ->
      input!(runtime, window_id, :move, point, modifiers: mods)
    end)
  end

  @doc """
  Moves the pointer to `target` (or `at: {dx, dy}` from its top-left) without the checks
  `hover/3` waits for. With `button: "left"` the button counts as held, continuing a press
  made with `down/3`.
  """
  @spec move(GenServer.server(), target(), keyword()) :: map()
  def move(runtime, target, opts \\ []) do
    pointer(
      runtime,
      :move,
      target,
      Keyword.take(opts, [:window, :button, :modifiers, :at, :timeout])
    )
  end

  @doc """
  Moves to `target` (or `at: {dx, dy}` from its top-left) and presses the button there
  (and holds it; see `up/3`).
  """
  @spec down(GenServer.server(), target(), keyword()) :: map()
  def down(runtime, target, opts \\ []) do
    pointer(runtime, :down, target, Keyword.put_new(opts, :button, "left"))
  end

  @doc "Moves to `target` (or `at: {dx, dy}` from its top-left) with the button held and releases it there."
  @spec up(GenServer.server(), target(), keyword()) :: map()
  def up(runtime, target, opts \\ []) do
    pointer(runtime, :up, target, Keyword.put_new(opts, :button, "left"))
  end

  defp pointer(runtime, kind, target, opts) do
    press = pointer_opts(opts)
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, [], opts)

    act(runtime, window_id, aimed(element, point, model), fn ->
      if kind != :move,
        do: input!(runtime, window_id, :move, point, Keyword.take(press, [:button]))

      input!(runtime, window_id, kind, point, press)
    end)
  end

  defp aimed(element, point, model) do
    %{
      target: element && Model.describe(element),
      point: Tuple.to_list(point),
      hit: hit(model, point)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp press_opts(opts) do
    [
      button: to_string(Keyword.get(opts, :button, "left")),
      modifiers: validate_modifiers!(Keyword.get(opts, :modifiers, []))
    ]
  end

  defp pointer_opts(opts) do
    opts
    |> Keyword.take([:button, :modifiers])
    |> Keyword.update(:button, nil, &to_string/1)
    |> Keyword.update(:modifiers, nil, &validate_modifiers!/1)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  Presses at `from`, moves to `to` in `:steps` moves (default 12, a frame apart) and
  releases. Pass `from_at: {dx, dy}` or `to_at: {dx, dy}` to aim at an offset from either
  element's top-left instead of its center.

  When `to` is out of view in a scrollable area that also holds `from` (two rows of one
  list), scrolling it into view first would scroll `from` away. So the drag starts at
  `from` and, with the button held, the wheel scrolls the area under the pointer until
  `to` is in view (a lazy list first scrolls to an item it doesn't draw yet), before
  moving there and releasing; `scrolled` gives the area, its new `offset`, `max` and how
  far it `moved`. Should `from` move anyway while `to` is brought into view, the press
  aims at where it is now, or the drag fails saying where it went. If anything fails
  while the button is held, it is released outside the window so no drag is left behind.
  """
  @spec drag(GenServer.server(), target(), target(), keyword()) :: map()
  def drag(runtime, from, to, opts \\ []) do
    window_id = window_id(runtime, opts)
    from_at = opts[:from_at]
    to_at = opts[:to_at]
    from_opts = opts |> Keyword.drop([:from_at, :to_at, :at]) |> put_at(from_at)
    to_opts = opts |> Keyword.drop([:from_at, :to_at, :at]) |> put_at(to_at)
    {source, start, model} = locate!(runtime, window_id, from, @hover_checks, from_opts)
    steps = max(Keyword.get(opts, :steps, 12), 1)

    case shared_scroll_area(model, source, to) do
      nil ->
        {_target, finish, now} = locate!(runtime, window_id, to, [:visible, :stable], to_opts)
        {start, model} = source_now!(now, source, from, from_at, to) || {start, model}

        result =
          act(runtime, window_id, %{from: Tuple.to_list(start), to: Tuple.to_list(finish)}, fn ->
            input!(runtime, window_id, :move, start)

            holding(runtime, window_id, fn ->
              input!(runtime, window_id, :down, start, button: "left")
              glide(runtime, window_id, start, finish, steps)
              input!(runtime, window_id, :up, finish, button: "left")
            end)
          end)

        drag_result(runtime, window_id, result, hit(model, start), finish)

      area ->
        scrolling_drag(runtime, window_id, {source, start, model, area}, to, steps, to_opts)
    end
  end

  defp put_at(opts, nil), do: opts
  defp put_at(opts, at), do: Keyword.put(opts, :at, at)

  # The scrollable area `to` must be scrolled in to come into view (a lazy list's item it
  # doesn't draw included), when that area holds `source` too (scrolling it moves both).
  defp shared_scroll_area(_model, nil, _to), do: nil

  defp shared_scroll_area(model, source, to) do
    with {:scroll, area, _target} <- actionable(model, Locator.parse(to), [:visible], nil, nil),
         true <- area.index in source.ancestors or Model.scroll_area(model, source) == area do
      area
    else
      _not_shared -> nil
    end
  rescue
    # A malformed `to`: locating it says so.
    ArgumentError -> nil
  end

  # Where `source` is in `now`, after `to` was located (scrolled into view, perhaps):
  # nil when it hasn't moved, `{point, now}` when it moved and still takes the press.
  defp source_now!(_now, nil, _from, _from_at, _to), do: nil

  defp source_now!(now, source, from, from_at, to) do
    locator = same_source(source, Locator.parse(from))
    brought = "when #{Locator.describe(Locator.parse(to))} was brought into view"

    case Locator.one(now, locator) do
      {:ok, %{} = element} ->
        if same_place?(element, source),
          do: nil,
          else: moved_source!(now, locator, from_at, source, brought)

      _gone ->
        raise ArgumentError, "no drag: #{Model.describe(source)} went away #{brought}"
    end
  end

  defp same_source(%{id: id}, _from) when is_binary(id), do: Locator.parse(%{test_id: id})
  defp same_source(_source, from), do: from

  defp same_place?(a, b) do
    a
    |> rect()
    |> Tuple.to_list()
    |> Enum.zip(Tuple.to_list(rect(b)))
    |> Enum.all?(fn {p, q} -> abs(p - q) <= 0.5 end)
  end

  defp moved_source!(now, locator, from_at, source, brought) do
    case actionable(now, locator, [:visible, :receives], nil, from_at) do
      {:ok, _element, point} ->
        {point, now}

      {:scroll, area, _element} ->
        raise ArgumentError,
              "no drag: #{Model.describe(source)} scrolled out of view in " <>
                "#{Model.describe(area)} #{brought}"

      {:fail, _check, detail} ->
        raise ArgumentError, "no drag: #{Model.describe(source)} moved #{brought}: #{detail}"
    end
  end

  # Presses at `start`, then with the button held scrolls `area` until `to` is in view,
  # moves to it and releases.
  defp scrolling_drag(runtime, window_id, {source, start, model, area}, to, steps, to_opts) do
    {x0, y0} = start
    locator = Locator.parse(to)
    # Past the drag threshold, toward `to`, so the source has taken the drag before
    # anything under the pointer scrolls.
    nudge = {x0, y0 + if(target_below?(model, locator, source), do: 6, else: -6)}

    result =
      act(runtime, window_id, %{from: Tuple.to_list(start)}, fn ->
        input!(runtime, window_id, :move, start)

        holding(runtime, window_id, fn ->
          input!(runtime, window_id, :down, start, button: "left")
          glide(runtime, window_id, start, nudge, 2)
          {pointer, now} = scroll_held(runtime, window_id, locator, nudge, 0)

          {_target, finish, _model} =
            locate!(runtime, window_id, to, [:visible, :stable], to_opts)

          glide(runtime, window_id, pointer, finish, steps)
          input!(runtime, window_id, :up, finish, button: "left")
          moved = Enum.find(now.elements, &(&1.index == area.index))

          if area[:scroll] && moved[:scroll],
            do: %{to: Tuple.to_list(finish), scrolled: scrolled(area, moved.scroll)},
            else: %{to: Tuple.to_list(finish)}
        end)
      end)

    drag_result(runtime, window_id, result, hit(model, start), List.to_tuple(result.to))
  end

  # An item a lazy list doesn't draw has no place yet: its position in the tree says.
  defp target_below?(model, locator, source) do
    case resolve(model, locator, [:visible]) do
      {:ok, %{reveal: _} = target} -> target.index > source.index
      {:ok, target} -> target.y > source.y
      _unknown -> true
    end
  end

  # Scrolls with the button held until the element `locator` names needs no scrolling:
  # the wheel turns at `pointer` (over the area, else at its centre); a lazy list's item
  # it doesn't draw is scrolled to first.
  defp scroll_held(runtime, window_id, locator, pointer, turns),
    do: scroll_held(runtime, window_id, locator, pointer, turns, Drawn.headless?(runtime))

  defp scroll_held(runtime, window_id, locator, pointer, turns, headless?) do
    model = model(runtime, window_id, Drawn.budget(@timeout), headless?)

    case actionable(model, locator, [:visible], nil, nil) do
      {:scroll, area, target} when turns >= @scroll_attempts ->
        raise ArgumentError,
              "#{Model.describe(target)} won't scroll into view in #{Model.describe(area)} " <>
                "while the drag holds the button (#{turns} turns)"

      {:scroll, area, %{reveal: _} = target} ->
        scroll_step(runtime, window_id, model, area, target, headless?)
        scroll_held(runtime, window_id, locator, pointer, turns + 1, headless?)

      {:scroll, area, target} ->
        at = if within_area?(pointer, area), do: pointer, else: Model.center(area)
        if at != pointer, do: input!(runtime, window_id, :move, at, button: "left")
        {dx, dy} = scroll_delta(area, target)
        input!(runtime, window_id, :scroll, at, delta_x: -dx, delta_y: -dy)
        settle_frame(runtime, window_id, @settle_ms, Drawn.budget(@timeout), headless?)
        scroll_held(runtime, window_id, locator, at, turns + 1, headless?)

      # In view, or not to be had (locating it says why).
      _scrolled ->
        {pointer, model}
    end
  end

  # Runs `fun` with the button held; if it fails, the button is released outside the
  # window, where nothing takes a drop, before the error goes on.
  defp holding(runtime, window_id, fun) do
    fun.()
  catch
    kind, reason ->
      release_outside(runtime, window_id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc false
  # Lets go of the mouse button a failed or stopped flow step may have left held.
  @spec release_held(GenServer.server(), keyword()) :: :ok
  def release_held(runtime, opts) do
    _ = release_outside(runtime, window_id(runtime, opts))
    :ok
  rescue
    # No such window: nothing is held in it.
    ArgumentError -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp release_outside(runtime, window_id) do
    for kind <- ["move", "up"],
        do: Runtime.inject_input(runtime, window_id, %{kind: kind, x: -1, y: -1, button: "left"})
  catch
    # The runtime is gone with its display.
    :exit, _reason -> :ok
  end

  # Moves with the button held from `from` to `to` in `steps` moves, a frame apart.
  defp glide(runtime, window_id, {x0, y0}, {x1, y1}, steps) do
    headless? = Drawn.headless?(runtime)

    for step <- 1..steps do
      point = {x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps}
      input!(runtime, window_id, :move, point, button: "left")
      settle_frame(runtime, window_id, 16, Drawn.budget(@timeout), headless?)
    end
  end

  defp drag_result(runtime, window_id, result, start_hit, finish) do
    end_hit = hit(model(runtime, window_id), finish)

    Map.merge(result, %{
      start_hit: start_hit,
      end_hit: end_hit
    })
  end

  @doc """
  Scrolls by `{dx, dy}` points with the pointer over `target` (positive `dy` scrolls down).
  `modifiers:` are held while the wheel turns.

  Over a scrollable collection reporting `scroll` (`GPUI.UI.virtual_collection/1`,
  `GPUI.UI.virtual_list/1`, `GPUI.UI.tree/1`, `GPUI.UI.data_table/1`), it verifies where
  the wheel took it: `scrolled` gives its `target`, `offset`, `max` and how far it `moved`
  (`[0, 0]` when already at that end), raising when the area could scroll that way but its
  offset did not follow `{dx, dy}`.
  """
  @spec scroll(GenServer.server(), target(), {number(), number()}, keyword()) :: map()
  def scroll(runtime, target, {dx, dy}, opts \\ []) do
    modifiers = validate_modifiers!(Keyword.get(opts, :modifiers, []))
    window_id = window_id(runtime, opts)
    {_element, point, model} = locate!(runtime, window_id, target, [], opts)
    areas = model |> Model.stack(point) |> Enum.filter(& &1[:scroll])

    result =
      act(runtime, window_id, %{point: Tuple.to_list(point)}, fn ->
        input!(runtime, window_id, :move, point)

        input!(runtime, window_id, :scroll, point,
          delta_x: -dx,
          delta_y: -dy,
          modifiers: modifiers
        )
      end)

    if areas == [] or {dx, dy} == {0, 0} do
      result
    else
      now = Map.new(model(runtime, window_id).elements, &{&1.index, &1})
      Map.put(result, :scrolled, scrolled!(areas, now, {dx, dy}))
    end
  end

  # Where the wheel took the areas under the pointer: the innermost one that moved must be
  # where the delta takes it, and one that didn't move must have had no room to. How far
  # it can scroll is as it is after the turn: a virtual list measures the items it brings
  # into view as it goes.
  defp scrolled!(areas, now, {dx, dy}) do
    outcomes =
      for area <- areas, %{scroll: %{} = after_scroll} <- [now[area.index]] do
        {area, after_scroll, destination(area, after_scroll.max, {dx, dy})}
      end

    moved = Enum.find(outcomes, fn {area, now, _to} -> now.offset != area.scroll.offset end)
    stuck = Enum.find(outcomes, fn {area, _now, to} -> not near?(area.scroll.offset, to) end)

    case {moved, stuck, outcomes} do
      {{area, now, expected}, _stuck, _outcomes} ->
        unless near?(now.offset, expected) do
          raise ArgumentError,
                "scrolling #{Model.describe(area)} by #{inspect([dx, dy])} from " <>
                  "#{inspect(area.scroll.offset)} took it to #{inspect(now.offset)}, " <>
                  "not #{inspect(expected)} (it scrolls up to #{inspect(now.max)})"
        end

        scrolled(area, now)

      {nil, {area, now, expected}, _outcomes} ->
        raise ArgumentError,
              "scrolling #{Model.describe(area)} by #{inspect([dx, dy])} left it at " <>
                "#{inspect(now.offset)}; it should have reached #{inspect(expected)}"

      {nil, nil, [{area, now, _expected} | _rest]} ->
        scrolled(area, now)

      {nil, nil, []} ->
        nil
    end
  end

  # Where a turn of the wheel takes `area`. An area that scrolls sideways too (`scroll_x`: a
  # data table's columns) moves along the turn's larger axis; a vertical collection moves
  # vertically, and a sideways turn scrolls it vertically too.
  defp destination(%{scroll: %{offset: [x, y]}} = area, [max_x, max_y], {dx, dy}) do
    cond do
      "scroll_x" not in area.features -> [x, clamp(y + if(dy == 0, do: dx, else: dy), max_y)]
      abs(dx) > abs(dy) -> [clamp(x + dx, max_x), y]
      true -> [x, clamp(y + dy, max_y)]
    end
  end

  defp scrolled(area, now) do
    %{
      target: Model.describe(area),
      offset: now.offset,
      max: now.max,
      moved: Enum.zip_with(now.offset, area.scroll.offset, &(&1 - &2))
    }
  end

  defp clamp(value, max), do: value |> max(0) |> min(max)

  defp near?(offsets, expected),
    do: offsets |> Enum.zip_with(expected, &(abs(&1 - &2) <= 1)) |> Enum.all?()

  @doc """
  Scrolls the scrollable areas holding `target` until it is in view; returns its bounds,
  whether it is `visible` and, inside a scrollable collection that reports it, `scrolled`:
  that area's `target`, `offset` and `max`. A target in an item a lazy collection
  (`GPUI.UI.virtual_collection/1`, `GPUI.UI.virtual_list/1`, `GPUI.UI.tree/1`,
  `GPUI.UI.data_table/1`) doesn't draw yet is reached too: the collection scrolls to that
  item first.
  """
  @spec scroll_to(GenServer.server(), target(), keyword()) :: map()
  def scroll_to(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, _point, model} = locate!(runtime, window_id, target, [:visible], opts)
    result = %{target: Model.describe(element), bounds: bounds(element), visible: element.visible}

    case Model.scroll_area(model, element) do
      %{scroll: %{offset: offset, max: max}} = area ->
        Map.put(result, :scrolled, %{target: Model.describe(area), offset: offset, max: max})

      _none ->
        result
    end
  end

  @doc """
  Presses a keystroke (`"enter"`, `"down"`, `"shift-tab"`, `"ctrl-s"`, `"cmd-s"`,
  `"primary-s"`) through the window's key bindings and focused input. Options: `target:`
  focuses that element first (as `focus/3`); `modifiers:` adds held modifiers
  (`["shift", "primary"]`); `:window`; `:timeout`.

  When a text-producing keystroke targets a masked input (or the focused element cannot be
  determined within 200 ms), `:key` in the result is `"[masked]"`. Tab and Shift+Tab also
  return `focused`: the element that has focus (`button "Save" #save`), `"nothing"`, or
  `"unrecorded"`.
  """
  @spec press(GenServer.server(), String.t(), keyword()) :: map()
  def press(runtime, keystroke, opts \\ []) when is_binary(keystroke) do
    window_id = window_id(runtime, opts)
    keystroke = keystroke(Keyword.get(opts, :modifiers, []), keystroke)
    text_key? = text_producing_key?(keystroke)

    focused_element =
      if target = opts[:target] do
        {_result, element} = focus_element(runtime, target, Keyword.put(opts, :window, window_id))
        element
      end

    masking =
      cond do
        not text_key? -> :plain
        focused_element != nil -> element_masking_value(focused_element)
        true -> focus_masking(runtime, window_id, @masking_read_ms)
      end

    masked? = masking != :plain
    secret_field = if text_key?, do: :key

    result =
      act(
        runtime,
        window_id,
        %{key: keystroke},
        fn -> input!(runtime, window_id, :key, {0, 0}, key: keystroke) end,
        masked: masked?,
        secret_field: secret_field
      )

    if keystroke |> String.split("-") |> List.last() == "tab",
      do: Map.put(result, :focused, focused_name(model(runtime, window_id))),
      else: result
  end

  defp focused_name(model) do
    case focused_element(model) do
      %{} = element -> Model.describe(element)
      nil -> if model.focus, do: "unrecorded", else: "nothing"
    end
  end

  defp keystroke(modifiers, key) do
    names = modifiers |> validate_modifiers!() |> Enum.map(&keystroke_modifier/1)

    {inline_mods, base_key} = split_keystroke(key)
    inline_names = Enum.map(inline_mods, &keystroke_modifier/1)
    Enum.join(names ++ inline_names ++ [base_key], "-")
  end

  defp keystroke_modifier("primary"), do: "secondary"
  defp keystroke_modifier("control"), do: "ctrl"
  defp keystroke_modifier("option"), do: "alt"
  defp keystroke_modifier("command"), do: "cmd"
  defp keystroke_modifier("platform"), do: "cmd"
  defp keystroke_modifier(other), do: other

  defp validate_modifiers!(modifiers) when is_list(modifiers) do
    Enum.map(modifiers, fn modifier ->
      name = modifier |> to_string() |> String.downcase()

      if name in @modifiers do
        name
      else
        raise ArgumentError,
              "unknown modifier #{inspect(modifier)}; use any of #{Enum.join(@modifiers, ", ")}"
      end
    end)
  end

  defp validate_modifiers!(other) do
    raise ArgumentError,
          "modifiers must be a list of #{Enum.join(@modifiers, ", ")}; got #{inspect(other)}"
  end

  @doc """
  Types `text` into the focused input, a keystroke per character as a keyboard would.
  With `into: target` it clicks `target` first to focus it. On a masked input (or when the
  focused element cannot be determined within 200 ms), `typed` in the result is
  `"[masked]"`.
  """
  @spec type(GenServer.server(), String.t(), keyword()) :: map()
  def type(runtime, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)

    masking =
      case opts[:into] do
        nil ->
          focus_masking(runtime, window_id, @masking_read_ms)

        target ->
          {_clicked, element} =
            click_element(runtime, target, Keyword.put(opts, :window, window_id))

          element_masking_value(element)
      end

    act(
      runtime,
      window_id,
      %{typed: text},
      fn -> type_characters(runtime, window_id, text) end,
      masked: masking != :plain,
      secret_field: :typed
    )
  end

  # One character at a time, letting the application handle each before the next, as a
  # person types: a controlled input re-renders its value between keystrokes.
  defp type_characters(runtime, window_id, text) do
    headless? = Drawn.headless?(runtime)

    for character <- String.graphemes(text) do
      input!(runtime, window_id, :text, {0, 0}, key: character)
      settle_frame(runtime, window_id, 30, Drawn.budget(@timeout), headless?)
    end
  end

  @doc """
  Replaces the text of the input `target` with `text`: focuses it, selects all, and types
  `text` (a controlled input sees every keystroke, as from a keyboard). Waits until it is
  visible, enabled and editable, and afterwards until it shows `text`; fails naming what
  it shows instead when the application rewrote it. On a masked input, `filled` in the
  result is `"[masked]"` and the value is never echoed in results or errors.
  """
  @spec fill(GenServer.server(), target(), String.t(), keyword()) :: map()
  def fill(runtime, target, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)
    checks = [:visible, :enabled, :editable]
    {element, point, model} = locate!(runtime, window_id, target, checks, opts)
    masked? = element[:masked] == true

    result =
      act(
        runtime,
        window_id,
        Map.put(aimed(element, point, model), :filled, text),
        fn ->
          focus_for_typing(runtime, window_id, element, point)
          input!(runtime, window_id, :key, {0, 0}, key: "secondary-a")
          settle_frame(runtime, window_id, 30)

          if text == "",
            do: input!(runtime, window_id, :key, {0, 0}, key: "backspace"),
            else: type_characters(runtime, window_id, text)
        end,
        masked: masked?,
        secret_field: :filled
      )

    case {masked?, element.value} do
      {true, _value} ->
        result

      {false, nil} ->
        result

      {false, _reports_its_value} ->
        value =
          await_value!(runtime, window_id, element, text, "fill", result[:masked] == true, opts)

        if result[:masked] == true, do: result, else: Map.put(result, :value, value)
    end
  end

  @doc "Empties the input `target`; as `fill(runtime, target, \"\")`."
  @spec clear(GenServer.server(), target(), keyword()) :: map()
  def clear(runtime, target, opts \\ []), do: fill(runtime, target, "", opts)

  defp focus_for_typing(_runtime, _window_id, %{focused: true}, _point), do: :ok

  defp focus_for_typing(runtime, window_id, element, point) do
    case focus_by_id(runtime, window_id, element.id || "") do
      :ok ->
        :ok

      {:error, :unsupported} ->
        raise ArgumentError, "this display cannot inject input (not GPUI.Display.Native)"

      {:error, _not_focusable} ->
        # Not focusable by id: focus it as a person would, by clicking it.
        click_at(runtime, window_id, point)
        settle_frame(runtime, window_id, 30)
    end
  end

  defp await_value!(runtime, window_id, element, wanted, action, masked?, opts) do
    case poll(
           runtime,
           window_id,
           opts,
           fn model -> observe_same(model, element, :value) end,
           &(&1 == wanted)
         ) do
      {:ok, value} ->
        value

      {:timeout, observed} ->
        if masked? do
          raise ArgumentError,
                "#{action} #{Model.describe(element)}: value did not match [masked] " <>
                  "(the application rewrote or refused the input?)"
        else
          raise ArgumentError,
                "#{action} #{Model.describe(element)}: it shows #{inspect(observed)}, not " <>
                  "#{inspect(wanted)} (the application rewrote or refused the input?)"
        end
    end
  end

  # The same element in a later layout (by id, else tree position).
  defp same(model, element) do
    Enum.find(model.elements, fn e ->
      if element.id, do: e.id == element.id, else: e.index == element.index
    end)
  end

  defp observe_same(model, element, key) do
    case same(model, element) do
      nil -> {:missing, "#{Model.describe(element)} is gone"}
      found -> {:observed, Map.get(found, key)}
    end
  end

  @doc """
  Checks the checkbox or switch `target`: clicks it unless it is already checked, then
  waits until it reads checked. Fails if it has no checked state or stays unchecked.
  """
  @spec check(GenServer.server(), target(), keyword()) :: map()
  def check(runtime, target, opts \\ []), do: set_checked(runtime, target, true, opts)

  @doc "Unchecks `target`; as `check/3`."
  @spec uncheck(GenServer.server(), target(), keyword()) :: map()
  def uncheck(runtime, target, opts \\ []), do: set_checked(runtime, target, false, opts)

  defp set_checked(runtime, target, wanted, opts) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    word = if wanted, do: "checked", else: "unchecked"

    case element && element.checked do
      nil ->
        raise ArgumentError,
              "#{describe_target(element, target)} has no checked state " <>
                "(a checkbox, a switch, or accessibility_checked)"

      ^wanted ->
        aimed(element, point, model)
        |> Map.merge(%{checked: wanted, events: [], effect: no_action("already #{word}")})

      _other ->
        result =
          act(runtime, window_id, aimed(element, point, model), fn ->
            click_at(runtime, window_id, point)
          end)

        case poll(runtime, window_id, opts, &observe_same(&1, element, :checked), &(&1 == wanted)) do
          {:ok, _checked} ->
            Map.put(result, :checked, wanted)

          {:timeout, observed} ->
            raise ArgumentError,
                  "clicking #{Model.describe(element)} didn't make it #{word} " <>
                    "(it reads #{inspect(observed)}; handled #{result.effect.handled} events)"
        end
    end
  end

  defp click_at(runtime, window_id, point) do
    input!(runtime, window_id, :move, point)
    input!(runtime, window_id, :down, point, button: "left")
    input!(runtime, window_id, :up, point, button: "left")
  end

  defp describe_target(nil, target), do: Locator.describe(target)
  defp describe_target(element, _target), do: Model.describe(element)

  defp no_action(verdict),
    do: %{
      handled: 0,
      assigns_changed: [],
      redrawn: false,
      verdict: "no action: #{verdict}"
    }

  @doc """
  Chooses `option` (its value or its label) in a select, combobox, tab bar, or radio
  group `target`.

  For a select or combobox, opens it with a click, moves to the option with the arrow
  keys, confirms with enter, and succeeds once the application has handled the change
  (reporting what the control shows after).

  For tabs (`GPUI.UI.tabs/1`) or a radio group (`GPUI.UI.radio_group/1`), clicks that
  option directly and waits until it is selected, failing naming what is selected instead.
  Fails on a disabled option.
  """
  @spec select_option(GenServer.server(), target(), String.t(), keyword()) :: map()
  def select_option(runtime, target, option, opts \\ []) when is_binary(option) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)

    unless element && element.type in [:ui_select, :ui_combobox, :ui_tabs, :ui_radio_group],
      do:
        raise(
          ArgumentError,
          "#{describe_target(element, target)} is no select, combobox, tabs, or radio group " <>
            "(ui_select, ui_combobox, ui_tabs, ui_radio_group)"
        )

    options = Model.options(element)
    chosen = chosen!(element, options, option)
    aimed = Map.put(aimed(element, point, model), :selected, chosen)

    cond do
      chosen[:disabled] ->
        raise ArgumentError,
              "#{Model.describe(element)}: option #{inspect(chosen.label)} " <>
                "(#{chosen.value}) is disabled and can't be chosen"

      element.value == chosen.value ->
        Map.merge(aimed, %{events: [], effect: no_action("already selected")})

      element.type in [:ui_tabs, :ui_radio_group] ->
        select_clickable_option(runtime, window_id, element, target, options, chosen, opts)

      true ->
        keys = arrow_keys(options, element.value, chosen) ++ ["enter"]

        result =
          act(runtime, window_id, aimed, fn ->
            click_at(runtime, window_id, point)
            settle_frame(runtime, window_id, @settle_ms)
            Enum.each(keys, &press_key_step(runtime, window_id, &1))
            # The choice's change event is handled before the action's events are read.
            _ = Runtime.drain_events(runtime)
          end)

        chosen_result(runtime, window_id, element, chosen, result, opts)
    end
  end

  defp select_clickable_option(runtime, window_id, element, target, options, chosen, opts) do
    role = if element.type == :ui_tabs, do: "tab", else: "radio"
    scope = if element.id, do: %{test_id: element.id}, else: target

    nth =
      options
      |> Enum.filter(&(&1.label == chosen.label))
      |> Enum.find_index(&(&1.value == chosen.value)) || 0

    option_target = %{role: role, name: chosen.label, exact: true, within: scope, nth: nth}

    {opt_element, opt_point, opt_model} =
      locate!(runtime, window_id, option_target, @pointer_checks, opts)

    aimed = Map.put(aimed(opt_element, opt_point, opt_model), :selected, chosen)

    result =
      act(runtime, window_id, aimed, fn ->
        click_at(runtime, window_id, opt_point)
      end)

    case poll(
           runtime,
           window_id,
           opts,
           &observe_same(&1, element, :value),
           &(&1 == chosen.value)
         ) do
      {:ok, value} ->
        Map.put(result, :value, value)

      {:timeout, observed} ->
        raise ArgumentError,
              "select_option #{Model.describe(element)}: clicking #{inspect(chosen.label)} " <>
                "didn't select it; #{describe_selected(options, observed)} is selected instead"
    end
  end

  defp describe_selected(_options, nil), do: "nothing"

  defp describe_selected(options, value) do
    case Enum.find(options, &(&1.value == value)) do
      %{label: label, value: val} -> "#{inspect(label)} (#{val})"
      nil -> inspect(value)
    end
  end

  # The application got the choice: done, whether it shows it (a value) or keeps its
  # own (an option that starts an action, or a choice it refuses).
  defp chosen_result(runtime, window_id, element, chosen, result, opts) do
    if Enum.any?(result.events, &chose?(&1, element, chosen)) do
      {_observed, shown} = observe_same(model(runtime, window_id), element, :value)
      result = Map.put(result, :value, shown)

      if shown == chosen.value,
        do: result,
        else:
          update_in(
            result.effect.verdict,
            &(&1 <>
                "; the application kept #{inspect(shown)} (an option that starts an " <>
                "action, or a choice it refuses)")
          )
    else
      case poll(
             runtime,
             window_id,
             opts,
             &observe_same(&1, element, :value),
             &(&1 == chosen.value)
           ) do
        {:ok, value} ->
          Map.put(result, :value, value)

        {:timeout, observed} ->
          raise ArgumentError,
                "select_option #{Model.describe(element)}: choosing #{inspect(chosen.label)} " <>
                  "sent the application no change event; it shows #{inspect(observed)}"
      end
    end
  end

  defp chose?(event, element, chosen) do
    event[:type] == :change and event[:value] == chosen.value and
      event[:event] == (element.attrs[:"phx-change"] || event[:event])
  end

  defp chosen!(element, options, option) do
    Enum.find(options, &(&1.value == option)) || Enum.find(options, &(&1.label == option)) ||
      raise ArgumentError,
            "#{Model.describe(element)} has no option #{inspect(option)}; options: " <>
              Enum.map_join(options, ", ", &"#{inspect(&1.label)} (#{&1.value})")
  end

  # From the current option (the list opens on it; on none, down reaches the first). The
  # arrow keys pass over disabled options: count the enabled ones.
  defp arrow_keys(options, current, chosen) do
    enabled = Enum.reject(options, & &1[:disabled])
    to = Enum.find_index(enabled, &(&1 == chosen))

    case Enum.find_index(options, &(&1.value == current)) do
      nil ->
        List.duplicate("down", to + 1)

      at ->
        before = options |> Enum.take(at) |> Enum.count(&(&1[:disabled] != true))
        from = if Enum.at(options, at)[:disabled], do: before - 0.5, else: before

        if to >= from,
          do: List.duplicate("down", ceil(to - from)),
          else: List.duplicate("up", ceil(from - to))
    end
  end

  defp press_key_step(runtime, window_id, key) do
    input!(runtime, window_id, :key, {0, 0}, key: key)
    settle_frame(runtime, window_id, 30)
  end

  @doc """
  Moves keyboard focus to `target` without clicking it (its focus handle, as the window
  system would). Fails when it can't take focus.
  """
  @spec focus(GenServer.server(), target(), keyword()) :: map()
  def focus(runtime, target, opts \\ []) do
    {result, _element} = focus_element(runtime, target, opts)
    result
  end

  defp focus_element(runtime, target, opts) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, [], opts)

    unless element && element.id,
      do: raise(ArgumentError, "#{describe_target(element, target)} has no id to focus it by")

    result =
      act(runtime, window_id, aimed(element, point, model), fn ->
        case focus_by_id(runtime, window_id, element.id) do
          :ok ->
            :ok

          {:error, :unsupported} ->
            raise ArgumentError, "this display cannot inject input (not GPUI.Display.Native)"

          {:error, _not_focusable} ->
            raise ArgumentError, "#{Model.describe(element)} can't take keyboard focus"
        end
      end)

    {result, element}
  end

  defp focus_by_id(runtime, window_id, id),
    do: Runtime.inject_input(runtime, window_id, %{kind: "focus", x: 0, y: 0, key: id})

  @doc "Takes keyboard focus away from whatever has it in the window."
  @spec blur(GenServer.server(), keyword()) :: map()
  def blur(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    act(runtime, window_id, %{blurred: true}, fn -> input!(runtime, window_id, :blur, {0, 0}) end)
  end

  @doc """
  Waits until `query` (a string or `GPUI.Inspector.Locator` selector, as for `find/3`)
  matches at least one laid-out element, or with `gone: true` matches none. Options:
  `:timeout` (default 5000 ms), `:window`, `:gone`. Raises `ArgumentError` on timeout.
  """
  @spec wait_for(GenServer.server(), String.t() | target(), keyword()) :: map()
  def wait_for(runtime, query, opts \\ []) do
    window_id = window_id(runtime, opts)
    gone? = Keyword.get(opts, :gone, false)

    observe = fn model -> {:observed, matching(model, query)} end
    done? = if gone?, do: &(&1 == []), else: &(&1 != [])

    case poll(runtime, window_id, opts, observe, done?) do
      {:ok, []} ->
        %{query: query, gone: true}

      {:ok, found} ->
        %{query: query, found: Enum.map(found, &Model.public/1)}
        |> with_note(substring_note(query, found))

      {:timeout, _found} ->
        raise ArgumentError,
              "timed out waiting for #{Locator.describe(query)} to #{if gone?, do: "disappear", else: "appear"}"
    end
  end

  defp with_note(result, nil), do: result
  defp with_note(result, note), do: Map.put(result, :note, note)

  # A string query found only as part of longer text ("Saved" in "changes saved as a new
  # version") is often not what was meant: say so, and how to ask for the whole text.
  defp substring_note(query, found) when is_binary(query) do
    needle = query |> String.replace_prefix("#", "") |> String.downcase()

    whole? =
      Enum.any?(found, fn element ->
        Enum.any?(
          [element.id, element.label, element.name, element[:text]],
          &(is_binary(&1) and String.downcase(&1) == needle)
        )
      end)

    unless whole? do
      "#{inspect(query)} matched #{length(found)} element(s) as a case-insensitive part of " <>
        "their id, label, name or text, none exactly (first: #{Model.describe(hd(found))}); " <>
        "for the whole text use %{text: #{inspect(query)}, exact: true}"
    end
  end

  defp substring_note(_selector, _found), do: nil

  @doc """
  Asserts something about `target`, retrying until it holds or `:timeout` ms pass
  (default 5000). `assertion` is one of:

    * `text: pattern` - its text (a text run's, else the text inside it, else its label)
      contains `pattern` (case-insensitive), equals it with `exact: true`, or matches a
      `/regex/` or `Regex`. Prefer `exact: true`: `"Saved"` passes on "changes saved as a
      new version", and a pass on a part of the text carries a `note` saying so;
    * `value: value` - an input's or select's value;
    * `visible: boolean`, `hidden: true` (absent counts as hidden);
    * `enabled: boolean`, `disabled: true`;
    * `checked: boolean`, `focused: boolean`;
    * `selected: boolean`, `expanded: boolean` - its selected or expanded state, as
      `find/3` and `aria_snapshot/2` report them; one that says nothing reads `false`;
    * `count: n` - how many elements `target` matches;
    * `assigns: path, equals: value` - the root assigns at `path` (a key or list of keys)
      equal `value` (`target` is ignored; pass `nil`), with sets matching lists of the
      same elements in any order, tuples matching lists, atoms matching strings, and
      `DateTime` / `NaiveDateTime` / `Date` / `Time` matching their ISO 8601 strings;
    * `screenshot: name` - the window, or `target` when given, matches the baseline image
      `name`, with `:threshold`, `:max_diff_pixels`, `:max_diff_pixel_ratio`, `:mask`,
      `:dir`, and `:update` (see `GPUI.Inspector.Screenshot`).
  """
  @spec expect(GenServer.server(), target() | nil, keyword() | map(), keyword()) :: map()
  def expect(runtime, target, assertion, opts \\ []) do
    assertion = Map.new(assertion, fn {key, value} -> {to_atom_key(key), value} end)

    if Map.has_key?(assertion, :screenshot) do
      Screenshot.expect(runtime, target, assertion, opts)
    else
      expect_state(runtime, target, assertion, opts)
    end
  end

  defp expect_state(runtime, target, assertion, opts) do
    window_id = window_id(runtime, opts)
    exact = assertion[:exact] == true or opts[:exact] == true
    {kind, expected, observe, holds?} = expectation(runtime, window_id, target, assertion, exact)

    value_masking =
      if kind == :value and expected != nil do
        element_masking(runtime, window_id, target, @masking_read_ms)
      else
        :plain
      end

    case poll(runtime, window_id, opts, observe, holds?) do
      {:ok, observed} ->
        passed(kind, expected, observed)
        |> with_note(text_note(kind, expected, observed, exact))

      {:timeout, observed} ->
        subject = if kind == :assigns, do: "assigns", else: Locator.describe(target)

        final_masking =
          if kind == :value and expected != nil and value_masking == :unknown do
            element_masking(runtime, window_id, target, @masking_read_ms)
          else
            value_masking
          end

        shown_expected =
          if kind == :value and expected != nil and final_masking != :plain,
            do: "[masked]",
            else: inspect(expected)

        raise ArgumentError,
              "expect #{subject} #{kind} #{shown_expected} failed after " <>
                "#{Keyword.get(opts, :timeout, @timeout)}ms; observed #{inspect(observed)}"
    end
  end

  defp passed(kind, expected, observed),
    do: %{pass: true, assertion: %{kind => expected}, observed: observed}

  # A text assertion that held on part of the text only (or ignoring case) says so, as
  # "Saved" passing on "changes saved as a new version" rarely means what it should.
  defp text_note(:text, pattern, observed, false)
       when is_binary(pattern) and is_binary(observed) do
    unless Locator.regex(pattern) || Locator.text?(observed, pattern, true) do
      "#{inspect(pattern)} passed as a case-insensitive part of #{inspect(observed)}; " <>
        "exact: true asserts the whole text"
    end
  end

  defp text_note(_kind, _expected, _observed, _exact), do: nil

  defp to_atom_key(key) when is_atom(key), do: key

  defp to_atom_key(key) when is_binary(key) do
    Enum.find(@assertions ++ @assertion_extras, &(Atom.to_string(&1) == key)) ||
      raise ArgumentError,
            "unknown assertion #{inspect(key)}; use one of #{Enum.join(@assertions, ", ")}"
  end

  # `{kind, expected, observe, holds?}` for the one assertion in `assertion`.
  defp expectation(runtime, window_id, target, assertion, exact) do
    case Map.take(assertion, @assertions) |> Map.to_list() do
      [{:assigns, path}] ->
        expected = Map.fetch!(assertion, :equals)
        observe = fn _model -> {:observed, assigns_at(runtime, window_id, List.wrap(path))} end
        {:assigns, expected, observe, &same?(&1, expected)}

      [{kind, expected}] ->
        {observe, holds?} = holds(kind, expected, target, exact)
        {kind, expected, observe, holds?}

      _none_or_several ->
        raise ArgumentError,
              "expect takes one assertion of #{Enum.join(@assertions, ", ")}; got #{inspect(assertion)}"
    end
  end

  defp holds(:count, count, target, _exact),
    do: {&{:observed, length(Locator.all(&1, target))}, &(&1 == count)}

  defp holds(:hidden, true, target, _exact), do: {visibility(target), &(&1 != true)}

  defp holds(:visible, visible, target, _exact),
    do: {visibility(target), &(&1 == true == visible)}

  defp holds(:disabled, true, target, _exact), do: {state(target, :enabled), &(&1 == false)}

  defp holds(:text, pattern, target, exact),
    do: {state(target, :text), &(is_binary(&1) and Locator.text?(&1, pattern, exact))}

  defp holds(:value, value, target, _exact),
    do: {state(target, :value), &same?(&1, value)}

  defp holds(key, value, target, _exact) when key in [:enabled, :checked, :focused],
    do: {state(target, key), &(&1 == value)}

  # Left out of the tree when false: not saying so reads as not selected or expanded.
  defp holds(key, value, target, _exact) when key in [:selected, :expanded] and is_boolean(value),
    do: {state(target, key), &(&1 == true == value)}

  defp holds(kind, expected, _target, _exact),
    do: raise(ArgumentError, "expect #{kind}: #{inspect(expected)} is no assertion")

  # Nothing matching is absent (hidden); several matching is no answer at all.
  defp visibility(target) do
    fn model ->
      case Locator.one(model, target) do
        {:ok, element} ->
          {:observed, element.visible}

        {:point, _point} ->
          raise ArgumentError, "expect needs an element, not a point"

        {:error, message} ->
          if Locator.all(model, target) == [], do: {:observed, :absent}, else: {:missing, message}
      end
    end
  end

  defp state(target, key) do
    fn model ->
      case Locator.one(model, target) do
        {:ok, element} -> {:observed, observed(element, key)}
        {:point, _point} -> raise ArgumentError, "expect needs an element, not a point"
        {:error, message} -> {:missing, message}
      end
    end
  end

  defp observed(element, :text), do: element[:text] || nonblank(element.content) || element.label
  defp observed(element, key), do: Map.get(element, key)

  defp nonblank(""), do: nil
  defp nonblank(text), do: text |> String.split() |> Enum.join(" ")

  defp assigns_at(runtime, window_id, path) do
    Enum.reduce_while(path, assigns(runtime, window: window_id), fn key, value ->
      case fetch_key(value, key) do
        {:ok, next} -> {:cont, next}
        :error -> {:halt, {:missing, key}}
      end
    end)
  end

  defp fetch_key(%_{} = struct, key), do: fetch_key(Map.from_struct(struct), key)

  defp fetch_key(map, key) when is_map(map) do
    candidates = [key | if(is_binary(key), do: existing_atom(key), else: [])]

    Enum.find_value(candidates, :error, fn candidate ->
      with :error <- Map.fetch(map, candidate), do: nil
    end)
  end

  defp fetch_key(list, index) when is_list(list) and is_integer(index),
    do: Enum.fetch(list, index)

  defp fetch_key(_value, _key), do: :error

  defp existing_atom(key) do
    [String.to_existing_atom(key)]
  rescue
    ArgumentError -> []
  end

  defp same?(%MapSet{} = set, expected) when is_list(expected) or is_struct(expected, MapSet),
    do: same_set?(Enum.to_list(set), Enum.to_list(expected))

  defp same?(observed, %MapSet{} = set) when is_list(observed),
    do: same_set?(observed, Enum.to_list(set))

  defp same?(%MapSet{} = set, expected), do: comparable(set) == comparable(expected)

  defp same?(observed, expected) when is_tuple(observed),
    do: same?(Tuple.to_list(observed), expected)

  defp same?(observed, expected) when is_tuple(expected),
    do: same?(observed, Tuple.to_list(expected))

  defp same?(observed, expected) when is_list(observed) and is_list(expected),
    do:
      length(observed) == length(expected) and
        Enum.all?(Enum.zip_with(observed, expected, &same?/2))

  defp same?(%type{} = observed, expected)
       when type in [DateTime, NaiveDateTime, Date, Time] and is_binary(expected),
       do: type.to_iso8601(observed) == expected

  defp same?(%_{} = observed, expected), do: same?(Map.from_struct(observed), expected)
  defp same?(observed, %_{} = expected), do: same?(observed, Map.from_struct(expected))

  defp same?(observed, expected) when is_map(observed) and is_map(expected) do
    observed = Map.new(observed, fn {key, item} -> {comparable_key(key), item} end)
    expected = Map.new(expected, fn {key, item} -> {comparable_key(key), item} end)

    map_size(observed) == map_size(expected) and
      Enum.all?(observed, fn {key, item} ->
        Map.has_key?(expected, key) and same?(item, expected[key])
      end)
  end

  defp same?(observed, expected), do: comparable(observed) == comparable(expected)

  defp same_set?(observed, expected),
    do:
      all_found?(observed, expected, &same?/2) and all_found?(expected, observed, &same?(&2, &1))

  defp all_found?(items, others, same?),
    do: Enum.all?(items, fn item -> Enum.any?(others, &same?.(item, &1)) end)

  defp comparable(value) when is_boolean(value) or is_nil(value), do: value
  defp comparable(value) when is_atom(value), do: Atom.to_string(value)
  defp comparable(value) when is_tuple(value), do: value |> Tuple.to_list() |> comparable()
  defp comparable(value) when is_list(value), do: Enum.map(value, &comparable/1)
  defp comparable(%MapSet{} = set), do: set |> Enum.map(&comparable/1) |> Enum.sort()
  defp comparable(%_{} = value), do: value |> Map.from_struct() |> comparable()

  defp comparable(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {comparable_key(key), comparable(item)} end)

  defp comparable(value) when is_float(value) and value == trunc(value), do: trunc(value)
  defp comparable(value), do: value

  defp comparable_key(key) when is_atom(key) or is_binary(key) or is_number(key),
    do: to_string(key)

  defp comparable_key(key), do: inspect(key)

  # Observes the window each frame until `done?` holds for what `observe` reports, or the
  # timeout passes: `{:ok, observed}` or `{:timeout, last observed}`.
  defp poll(runtime, window_id, opts, observe, done?) do
    budget = Drawn.budget(Keyword.get(opts, :timeout, @timeout))
    poll_loop(runtime, window_id, observe, done?, budget, Drawn.headless?(runtime))
  end

  defp poll_loop(runtime, window_id, observe, done?, {deadline, _timeout} = budget, headless?) do
    # `{:observed, value}`, or `{:missing, why}` when there is nothing to observe yet.
    observed = observe.(model(runtime, window_id, budget, headless?))

    cond do
      match?({:observed, _}, observed) and done?.(elem(observed, 1)) ->
        {:ok, elem(observed, 1)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:timeout, elem(observed, 1)}

      true ->
        settle_frame(runtime, window_id, 50, budget, headless?)
        poll_loop(runtime, window_id, observe, done?, budget, headless?)
    end
  end

  defp settle_frame(runtime, window_id, ms, budget, headless?) do
    Process.sleep(ms)
    _ = Drawn.await_frame(runtime, window_id, budget, headless?)
    :ok
  end

  @doc """
  The last `limit` events the application handled (newest last). Values of events marked
  `masked: true` (changes and submits from a masked `GPUI.UI.input/1`) are replaced with
  `"[masked]"`, and so is the `error` of one whose handler failed: it holds the handler's
  arguments.
  """
  @spec events(GenServer.server(), pos_integer()) :: [map()]
  def events(runtime, limit \\ 50) do
    runtime
    |> Runtime.events()
    |> Enum.take(-limit)
    |> Enum.map(&redact_event/1)
  end

  defp redact_event(event, force? \\ false)

  defp redact_event(%{masked: true} = event, _force?),
    do: event |> Map.replace(:value, "[masked]") |> Map.replace(:error, "[masked]")

  defp redact_event(event, true),
    do: event |> Map.replace(:value, "[masked]") |> Map.replace(:error, "[masked]")

  defp redact_event(event, false), do: event

  ## Screenshots

  @doc """
  Captures a PNG screenshot of the window, or with `target:` (scrolled into view first)
  of just that element. Waits for the frame that drew the window's latest change before
  capturing. GPUI renders the last frame offscreen, so no screen-recording permission is
  needed and covered windows capture cleanly (macOS and Windows; Linux returns a clear
  error in `gpui-pre` 0.3.16).

  With a `path`, writes the PNG there and returns `%{path:, width:, height:, scale:}`;
  with `nil`, returns `%{png: bytes, mime: "image/png", width:, height:, scale:}`.
  Sizes are in device pixels (window points × `scale`).
  """
  @spec screenshot(GenServer.server(), Path.t() | nil, keyword()) :: map()
  def screenshot(runtime, path, opts \\ []) do
    %{png: png, width: width, height: height, scale: scale} = capture(runtime, opts)
    deliver_png(png, path, width, height, scale)
  end

  @doc false
  # A capture for `screenshot/3` and `GPUI.Inspector.Screenshot`: waits for the window's
  # latest frame, captures the PNG (`width`, `height`, `scale`), `window_id`, and `masks`
  # (pixel rects `{x0, y0, x1, y1}` inside the capture for every element matching `:mask`).
  @spec capture(GenServer.server(), keyword()) :: map()
  def capture(runtime, opts) do
    window_id = window_id(runtime, opts)
    {rect, model} = capture_rect(runtime, window_id, Keyword.get(opts, :target), opts)

    case Runtime.capture_window(runtime, window_id, if(rect, do: [rect: rect], else: [])) do
      {:ok, %{png: _png} = shot} ->
        scale = Map.get(shot, :scale, 1.0)
        masks = Keyword.get(opts, :mask, [])
        model = if masks != [], do: model || model(runtime, window_id)
        origin = if rect, do: {elem(rect, 0), elem(rect, 1)}, else: {0, 0}

        Map.merge(shot, %{
          scale: scale,
          window_id: window_id,
          masks: mask_rects(model, masks, origin, scale)
        })

      {:error, reason} ->
        capture_failed!(reason)
    end
  end

  defp capture_rect(runtime, window_id, nil, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    %{layout: layout, tree: tree} = drawn!(runtime, window_id, Drawn.budget(timeout))
    {nil, if(layout, do: Model.build(layout, tree))}
  end

  defp capture_rect(runtime, window_id, target, opts) do
    case locate!(runtime, window_id, target, [:visible], opts) do
      {nil, _point, _model} -> raise ArgumentError, "a screenshot target is an element"
      {element, _point, model} -> {rect(element), model}
    end
  end

  defp capture_failed!(reason) do
    case reason do
      :unsupported ->
        raise ArgumentError, "this display can't take screenshots"

      :capture_not_built ->
        raise ArgumentError,
              "this build of gpui_native can't take screenshots: set " <>
                "`config :gpui_native, window_capture: true` and build it from source " <>
                "(GPUI_BUILD_FROM_SOURCE=1)"

      {:capture_unavailable, detail} ->
        raise ArgumentError, "screenshots are unavailable here: #{detail}"

      other ->
        raise ArgumentError, "screenshot failed: #{inspect(other)}"
    end
  end

  # Pixels as the capture renders them: from the floor of the left/top edge to the
  # ceiling of the right/bottom one, relative to the capture's own top-left pixel, which
  # is the target's corner clamped into the window as the display crops it.
  defp mask_rects(nil, _masks, _origin, _scale), do: []

  defp mask_rects(model, masks, {ox, oy}, scale) do
    left = max(floor(ox * scale), 0)
    top = max(floor(oy * scale), 0)

    for mask <- masks, element <- Locator.all(model, mask) do
      {floor(element.x * scale) - left, floor(element.y * scale) - top,
       ceil((element.x + element.width) * scale) - left,
       ceil((element.y + element.height) * scale) - top}
    end
  end

  defp deliver_png(png, nil, width, height, scale),
    do: %{png: png, mime: "image/png", width: width, height: height, scale: scale}

  defp deliver_png(png, path, width, height, scale) do
    path = Path.expand(path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, png)
    %{path: path, width: width, height: height, scale: scale}
  end

  @doc false
  @spec text_producing_key?(String.t(), [String.t()]) :: boolean()
  def text_producing_key?(keystroke, modifiers \\ [])

  def text_producing_key?(keystroke, modifiers)
      when is_binary(keystroke) and is_list(modifiers) do
    full =
      if modifiers == [],
        do: keystroke,
        else: keystroke(modifiers, keystroke)

    {mods, key} = split_keystroke(full)
    key = String.downcase(key)
    alt? = "alt" in mods

    shortcut? =
      Enum.any?(mods, &(&1 in ~w(ctrl control cmd command super win secondary platform primary)))

    key != "" and (alt? or (not shortcut? and key not in @non_text_keys and not f_key?(key)))
  end

  def text_producing_key?(_keystroke, _modifiers), do: false

  defp split_keystroke(keystroke), do: do_split_keystroke(keystroke, [])

  defp do_split_keystroke(rest, mods) do
    lower = String.downcase(rest)

    case Enum.find(@modifiers, &String.starts_with?(lower, &1 <> "-")) do
      nil ->
        {Enum.reverse(mods), rest}

      mod ->
        norm = if mod == "option", do: "alt", else: mod
        prefix_bytes = byte_size(mod) + 1
        suffix = binary_part(rest, prefix_bytes, byte_size(rest) - prefix_bytes)

        if suffix == "",
          do: {Enum.reverse(mods), rest},
          else: do_split_keystroke(suffix, [norm | mods])
    end
  end

  defp f_key?("f" <> rest), do: match?({n, ""} when n in 1..24, Integer.parse(rest))
  defp f_key?(_key), do: false

  @doc false
  # Classifies whether `target` (or the focused element when `nil`) is masked in the
  # current drawn frame: `:plain`, `{:masked, element_id}`, or `{:unknown, nil}` (fails
  # closed when the drawn model or target cannot be read).
  @spec recording_masking(GenServer.server(), term(), keyword()) ::
          :plain | {:masked, String.t() | nil} | {:unknown, nil}
  def recording_masking(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)

    case safe_model(runtime, window_id, @masking_read_ms) do
      {:ok, model} -> classify_masking(model, target)
      :error -> {:unknown, nil}
    end
  catch
    _kind, _reason -> {:unknown, nil}
  end

  defp classify_masking(model, nil) do
    case focused_element(model) do
      %{masked: true, id: id} -> {:masked, id}
      %{} -> :plain
      nil -> if model.focus, do: {:unknown, nil}, else: :plain
    end
  end

  defp classify_masking(model, target) do
    case Locator.one(model, target) do
      {:ok, %{masked: true, id: id}} -> {:masked, id}
      {:ok, %{}} -> :plain
      {:point, point} -> classify_point_masking(model, point)
      {:error, _missing} -> {:unknown, nil}
    end
  end

  defp classify_point_masking(model, point) do
    case Model.stack(model, point) do
      [%{masked: true, id: id} | _] -> {:masked, id}
      [%{} | _] -> :plain
      [] -> {:unknown, nil}
    end
  end

  defp element_masking_value(%{masked: true}), do: :masked
  defp element_masking_value(_element), do: :plain

  defp element_masking(runtime, window_id, target, timeout) do
    with {:ok, model} <- safe_model(runtime, window_id, timeout),
         {:ok, element} <- Locator.one(model, target) do
      element_masking_value(element)
    else
      _error -> :unknown
    end
  end

  # Fails closed: returns `:plain` only when a non-masked element has focus or nothing in
  # the window has focus; otherwise `:masked` or `:unknown` (treated as masked).
  defp focus_masking(runtime, window_id, timeout) do
    case safe_model(runtime, window_id, timeout) do
      {:ok, model} ->
        case focused_element(model) do
          %{masked: true} -> :masked
          %{} -> :plain
          nil -> if model.focus, do: :unknown, else: :plain
        end

      :error ->
        :unknown
    end
  end

  defp safe_model(runtime, window_id, timeout) do
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          case Drawn.read(runtime, window_id, Drawn.budget(timeout)) do
            {:ok, %{layout: %{} = layout, tree: tree}} -> {:ok, Model.build(layout, tree)}
            _other -> :error
          end

        send(caller, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :error
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        :error
    end
  end

  defp focused_element(model) do
    model.elements |> Enum.filter(&(&1.focused == true)) |> Enum.max_by(& &1.order, fn -> nil end)
  end

  @doc """
  The window's root view assigns, returned as they are. Secrets the application keeps in
  assigns (such as a password) are visible here, including in a failing
  `expect(runtime, nil, assigns: ..., equals: ...)`.
  """
  @spec assigns(GenServer.server(), keyword()) :: map()
  def assigns(runtime, opts \\ []), do: window(runtime, opts).root.assigns

  ## Helpers

  defp snapshot!(runtime) do
    case Runtime.snapshot(runtime) do
      {:ok, snapshot} -> snapshot
      {:error, reason} -> raise ArgumentError, "no snapshot: #{inspect(reason)}"
    end
  end

  defp window(runtime, opts) do
    windows = snapshot!(runtime).windows

    case Keyword.get(opts, :window) do
      nil -> List.first(windows) || raise ArgumentError, "the application has no windows"
      id -> Enum.find(windows, &(&1.id == id)) || raise ArgumentError, "no window #{id}"
    end
  end

  defp window_id(runtime, opts),
    do: Keyword.get_lazy(opts, :window, fn -> window(runtime, []).id end)

  defp bounds(element), do: Map.take(element, [:x, :y, :width, :height])

  ## Actionability, input dispatch, and effects

  # Waits until `target` passes `checks` (with `force: true`, until it exists) and returns
  # `{element | nil, point, model}`: the element, where to aim at it, and the window then.
  defp locate!(runtime, window_id, target, checks, opts) do
    checks = if opts[:force], do: [], else: checks
    at = opts[:at]
    if at != nil, do: offset!(at)
    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    state = %{
      previous: nil,
      scrolls: 0,
      target: target,
      timeout: timeout,
      at: at,
      headless?: Drawn.headless?(runtime)
    }

    await_actionable(runtime, window_id, Locator.parse(target), checks, deadline, state)
  end

  defp await_actionable(runtime, window_id, locator, checks, deadline, state) do
    model = model(runtime, window_id, {deadline, state.timeout}, state.headless?)

    case actionable(model, locator, checks, state.previous, state.at) do
      {:ok, element, point} ->
        {element, point, model}

      {:scroll, area, element} when state.scrolls < @scroll_attempts ->
        scroll_step(runtime, window_id, model, area, element, state.headless?)
        state = %{state | scrolls: state.scrolls + 1, previous: nil}
        await_actionable(runtime, window_id, locator, checks, deadline, state)

      {:scroll, area, element} ->
        retry(
          runtime,
          window_id,
          locator,
          checks,
          deadline,
          state,
          :visible,
          "#{Model.describe(element)} won't scroll into view in #{Model.describe(area)}"
        )

      {:moving, previous} ->
        # Stable means unmoved across two frames: have the window draw another.
        _ = Runtime.request_frame(runtime)
        state = %{state | previous: previous}

        retry(
          runtime,
          window_id,
          locator,
          checks,
          deadline,
          state,
          :stable,
          "#{Locator.describe(state.target)} is still moving"
        )

      {:fail, check, detail} ->
        retry(runtime, window_id, locator, checks, deadline, state, check, detail)
    end
  end

  defp retry(runtime, window_id, locator, checks, deadline, state, check, detail) do
    if System.monotonic_time(:millisecond) >= deadline do
      raise ArgumentError,
            "timed out after #{state.timeout}ms waiting for #{Locator.describe(state.target)} " <>
              "to be #{check_word(check)}: #{detail}"
    else
      settle_frame(runtime, window_id, 16, {deadline, state.timeout}, state.headless?)
      await_actionable(runtime, window_id, locator, checks, deadline, state)
    end
  end

  defp check_word(:attached), do: "there"
  defp check_word(:visible), do: "visible"
  defp check_word(:enabled), do: "enabled"
  defp check_word(:editable), do: "editable"
  defp check_word(:stable), do: "stable"
  defp check_word(:receives), do: "the one receiving input there"

  defp actionable(model, locator, checks, previous, at) do
    case resolve(model, locator, checks) do
      {:point, point} ->
        if at != nil, do: raise(ArgumentError, "at: applies to an element target, not a point")
        {:ok, nil, point}

      {:error, message} ->
        {:fail, :attached, message}

      # In an item a lazy list doesn't draw: the list scrolls to it.
      {:ok, %{reveal: %{collection: collection}} = element} ->
        {:scroll, Enum.find(model.elements, &(&1.index == collection)), element}

      {:ok, element} ->
        point = aim_point(element, at)

        Enum.find_value(checks, {:ok, element, point}, fn
          :receives -> covered(element, model, point)
          check -> failed(check, element, model, previous)
        end)
    end
  end

  defp aim_point(element, nil), do: Model.center(element)

  defp aim_point(element, at) do
    {dx, dy} = offset!(at)
    {element.x + dx, element.y + dy}
  end

  defp offset!([x, y]) when is_number(x) and is_number(y), do: {x / 1, y / 1}
  defp offset!({x, y}) when is_number(x) and is_number(y), do: {x / 1, y / 1}

  defp offset!(other),
    do:
      raise(
        ArgumentError,
        "at offset must be {x, y} or [x, y] from the element's top-left, not #{inspect(other)}"
      )

  # Why `element` fails `check` now, or nil when it passes.
  defp failed(:visible, element, model, _previous) do
    cond do
      area = needs_scroll(model, element) -> {:scroll, area, element}
      not element.visible -> {:fail, :visible, hidden_reason(element, model)}
      true -> nil
    end
  end

  defp failed(:enabled, element, _model, _previous),
    do: if(not element.enabled, do: {:fail, :enabled, "#{Model.describe(element)} is disabled"})

  defp failed(:editable, element, _model, _previous) do
    if element.editable != true,
      do: {:fail, :editable, "#{Model.describe(element)} is no editable text input"}
  end

  # `previous` is the frame the element was last seen in and where: it is stable once a
  # later frame has it in the same place (an animation moves it between frames, so two
  # looks at one frame prove nothing).
  defp failed(:stable, element, model, previous) do
    place = rect(element)

    case previous do
      {frame, ^place} when model.frame > frame -> nil
      {frame, ^place} -> {:moving, {frame, place}}
      _other -> {:moving, {model.frame, place}}
    end
  end

  defp covered(element, model, point) do
    if cover = Model.covering(model, element, point) do
      [x, y] = Enum.map(Tuple.to_list(point), &round/1)

      {:fail, :receives,
       "#{Model.describe(cover)} would take input at [#{x}, #{y}] instead of " <>
         Model.describe(element)}
    end
  end

  # The element `locator` names. An action that waits for its target to be visible also
  # reaches what lazy collections don't draw (a virtual list's items far out of view,
  # `Model.offstage/1`): when nothing drawn matches, and for an `nth` match, which counts
  # every item, drawn or not, so it names the same item as the list scrolls.
  defp resolve(model, locator, checks) do
    drawn = Locator.one(model, locator)

    with true <- :visible in checks,
         true <- not match?({:ok, _}, drawn) or match?({:selector, %{nth: _}}, locator),
         [_ | _] = offstage <- Model.offstage(model),
         {:ok, _element} = found <-
           Locator.one(%{model | elements: model.elements ++ offstage}, locator) do
      found
    else
      _drawn_only -> drawn
    end
  end

  # The scrollable area to scroll when `element` isn't wholly inside it (or, taller than
  # it, isn't showing at all).
  defp needs_scroll(model, element) do
    with %{} = area <- Model.scroll_area(model, element) do
      inside? =
        element.y >= area.y - 0.5 and element.y + element.height <= area.y + area.height + 0.5 and
          element.x >= area.x - 0.5 and element.x + element.width <= area.x + area.width + 0.5

      showing? = Model.intersect(rect(element), rect(area)) != nil
      too_big? = element.height > area.height or element.width > area.width
      if not inside? and not (too_big? and showing?), do: area
    end
  end

  defp rect(element), do: {element.x, element.y, element.width, element.height}

  defp hidden_reason(element, model) do
    {_x, _y, width, height} = model.viewport

    cond do
      element.width <= 0 or element.height <= 0 ->
        "#{Model.describe(element)} has no size (#{element.width}×#{element.height})"

      Model.intersect(rect(element), model.viewport) == nil ->
        "#{Model.describe(element)} is outside the #{width}×#{height} window"

      true ->
        "#{Model.describe(element)} is clipped out of view by a container"
    end
  end

  # Not drawn: its collection scrolls its item to the top of its view. The wheel would
  # take a turn per few items, a virtual list measuring the items it passes.
  defp scroll_step(runtime, window_id, model, area, %{reveal: _} = element, headless?) do
    input!(runtime, window_id, :reveal, {0, 0},
      key: area.id,
      clicks: Model.item_position(model, element)
    )

    settle_frame(runtime, window_id, @settle_ms, Drawn.budget(@timeout), headless?)
  end

  defp scroll_step(runtime, window_id, _model, area, element, headless?) do
    {dx, dy} = scroll_delta(area, element)
    center = {area.x + area.width / 2, area.y + area.height / 2}
    input!(runtime, window_id, :move, center)
    input!(runtime, window_id, :scroll, center, delta_x: -dx, delta_y: -dy)
    settle_frame(runtime, window_id, @settle_ms, Drawn.budget(@timeout), headless?)
  end

  # How far `area` scrolls to show `element` whole, with a margin of 8 points.
  defp scroll_delta(area, element) do
    {past(element.x, element.width, area.x, area.width),
     past(element.y, element.height, area.y, area.height)}
  end

  defp past(start, _size, area_start, _area_size) when start < area_start,
    do: start - area_start - 8

  defp past(start, size, area_start, area_size) when start + size > area_start + area_size,
    do: start + size - (area_start + area_size) + 8

  defp past(_start, _size, _area_start, _area_size), do: 0

  defp within_area?({x, y}, area),
    do: x >= area.x and x < area.x + area.width and y >= area.y and y < area.y + area.height

  defp input!(runtime, window_id, kind, {x, y}, opts \\ []) do
    input =
      Map.merge(
        %{kind: Atom.to_string(kind), x: x, y: y},
        Map.new(opts, fn
          {:modifiers, mods} -> {:modifiers, validate_modifiers!(mods)}
          other -> other
        end)
      )

    case Runtime.inject_input(runtime, window_id, input) do
      :ok ->
        :ok

      {:error, :unsupported} ->
        raise ArgumentError, "this display cannot inject input (not GPUI.Display.Native)"

      {:error, reason} ->
        raise ArgumentError, "input #{kind} failed: #{inspect(reason)}"
    end
  end

  # Runs the input, waits for the application to handle what it caused and the window to
  # draw it, and returns `result` (with what the input returned, when a map) with the
  # handled events and the effect.
  defp act(runtime, window_id, result, fun, opts \\ []) do
    collector = start_collector(runtime)
    masked? = Keyword.get(opts, :masked, false)
    secret_field = Keyword.get(opts, :secret_field)
    headless? = Drawn.headless?(runtime)

    try do
      before = effect_probe(runtime, window_id, headless?)
      returned = fun.()
      settle_frame(runtime, window_id, @settle_ms, Drawn.budget(@timeout), headless?)
      raw_events = stop_collector(collector)
      masked_event? = Enum.any?(raw_events, &(&1[:masked] == true))
      redact_action? = masked? or (secret_field != nil and masked_event?)
      events = Enum.map(raw_events, &redact_event(&1, redact_action?))
      result = if is_map(returned), do: Map.merge(result, returned), else: result

      result =
        if redact_action? do
          result
          |> redact_secret_field(secret_field)
          |> Map.put(:masked, true)
        else
          result
        end

      Map.merge(result, %{
        events: events,
        effect: effect(before, effect_probe(runtime, window_id, headless?), events)
      })
    after
      stop_collector(collector)
    end
  end

  defp redact_secret_field(result, nil), do: result

  defp redact_secret_field(result, field) do
    case Map.fetch(result, field) do
      {:ok, value} when is_binary(value) -> Map.put(result, field, "[masked]")
      _other -> result
    end
  end

  # The events an action made the application handle, gathered by a process of their own:
  # subscribing the caller would take runtime updates out of its mailbox (a test or view
  # that subscribed itself) and end its own subscription afterwards.
  defp start_collector(runtime) do
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.monitor(caller)
        :ok = Runtime.subscribe(runtime)
        send(caller, {ref, :subscribed})
        gather(GenServer.whereis(runtime), ref, [])
      end)

    receive do
      {^ref, :subscribed} ->
        Process.demonitor(monitor, [:flush])
        {pid, ref}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit({:inspector_collector, reason})
    end
  end

  defp gather(source, ref, batches) do
    receive do
      {:gpui, ^source, %GPUI.Runtime.Update{events: events}} ->
        gather(source, ref, [events | batches])

      {^ref, :stop, caller} ->
        # Updates already sent before the stop request are in the mailbox ahead of it.
        send(caller, {ref, :events, batches |> Enum.reverse() |> Enum.concat()})

      # The caller is gone without stopping it.
      {:DOWN, _monitor, :process, _caller, _reason} ->
        :ok
    end
  end

  # The collected events; later calls (the `after` clean-up) return [] once it stopped.
  defp stop_collector({pid, ref}) do
    if Process.alive?(pid) do
      monitor = Process.monitor(pid)
      send(pid, {ref, :stop, self()})

      receive do
        {^ref, :events, events} ->
          Process.demonitor(monitor, [:flush])
          events

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          []
      end
    else
      []
    end
  end

  defp effect_probe(runtime, window_id, headless?) do
    assigns = window(runtime, window: window_id).root.assigns

    frame =
      if headless? do
        # Every read draws a headless window: a new frame says nothing about the action.
        :unknown
      else
        case Runtime.frame_token(runtime, window_id) do
          {:ok, generation} -> generation
          _unavailable -> nil
        end
      end

    {assigns, frame}
  end

  defp effect({assigns_before, frame_before}, {assigns_after, frame_after}, events) do
    changed =
      for key <- Enum.uniq(Map.keys(assigns_before) ++ Map.keys(assigns_after)),
          Map.get(assigns_before, key) != Map.get(assigns_after, key),
          do: key

    redrawn = if frame_before != :unknown, do: frame_before != nil and frame_after != frame_before

    %{
      handled: length(events),
      assigns_changed: Enum.sort(changed),
      redrawn: redrawn,
      verdict:
        cond do
          changed != [] ->
            "changed state"

          events != [] ->
            "handled, no state change"

          # A control's own state (a dropdown opening, hover) redraws without telling the app.
          redrawn ->
            "no app event; the window redrew (a control's own change or hover)"

          redrawn == nil ->
            "no app event; headless, so a control's own change would not show here"

          true ->
            "no effect: nothing handled"
        end
    }
  end

  defp settle_frame(runtime, window_id, ms) do
    Process.sleep(ms)
    _ = Drawn.await_frame(runtime, window_id, Drawn.budget(@timeout))
    :ok
  end
end
