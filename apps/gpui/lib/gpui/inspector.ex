defmodule GPUI.Inspector do
  @moduledoc """
  Read-only inspection of a running GPUI application: where every element is laid out on
  screen and what state it is in, what is under a point, an accessibility outline of the
  window, its rendered tree, root assigns, handled events, and waiting assertions that
  retry until a condition holds.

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

  Layout comes from the display (`c:GPUI.Display.inspect_layout/2`; the native display
  records layout only once something asks). A renderer-independent test display has a
  tree, events and assigns, and returns a clear error for layout reads.
  """

  alias GPUI.Inspector.{Drawn, Locator, Model}
  alias GPUI.Runtime

  @timeout 5_000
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
                 count assigns)a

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
  defp model(runtime, window_id, budget \\ Drawn.budget(@timeout)) do
    case drawn!(runtime, window_id, budget) do
      %{layout: nil} ->
        raise ArgumentError, "this display has no layout to inspect (not GPUI.Display.Native)"

      %{layout: layout, tree: tree} ->
        Model.build(layout, tree)
    end
  end

  defp drawn!(runtime, window_id, budget) do
    case Drawn.read(runtime, window_id, budget) do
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
    {nodes, _next} = node(tree, 0, {by_id, by_index}, Keyword.get(opts, :all, false))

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

    node =
      compact(
        %{
          tag: type,
          id: id,
          text: if(texts == [], do: nil, else: Enum.join(texts, " ")),
          label: attrs[:accessibility_label] || attrs[:label] || attrs[:title],
          events: if(events == %{}, do: nil, else: events),
          class: if(all?, do: attrs[:class]),
          children: elements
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
  defp match({by_id, by_index}, id, index, same?) do
    cond do
      id && by_id[id] -> by_id[id]
      (element = by_index[index]) && element.id == id && same?.(element) -> element
      true -> nil
    end
  end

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
      `DateTime` / `NaiveDateTime` / `Date` / `Time` matching their ISO 8601 strings.
  """
  @spec expect(GenServer.server(), target() | nil, keyword() | map(), keyword()) :: map()
  def expect(runtime, target, assertion, opts \\ []) do
    assertion = Map.new(assertion, fn {key, value} -> {to_atom_key(key), value} end)
    window_id = window_id(runtime, opts)
    exact = assertion[:exact] == true or opts[:exact] == true
    {kind, expected, observe, holds?} = expectation(runtime, window_id, target, assertion, exact)

    case poll(runtime, window_id, opts, observe, holds?) do
      {:ok, observed} ->
        passed(kind, expected, observed)
        |> with_note(text_note(kind, expected, observed, exact))

      {:timeout, observed} ->
        subject = if kind == :assigns, do: "assigns", else: Locator.describe(target)

        raise ArgumentError,
              "expect #{subject} #{kind} #{inspect(expected)} failed after " <>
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
    Enum.find(@assertions ++ [:equals, :exact], &(Atom.to_string(&1) == key)) ||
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
    poll_loop(runtime, window_id, observe, done?, budget)
  end

  defp poll_loop(runtime, window_id, observe, done?, {deadline, _timeout} = budget) do
    # `{:observed, value}`, or `{:missing, why}` when there is nothing to observe yet.
    observed = observe.(model(runtime, window_id, budget))

    cond do
      match?({:observed, _}, observed) and done?.(elem(observed, 1)) ->
        {:ok, elem(observed, 1)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:timeout, elem(observed, 1)}

      true ->
        settle_frame(runtime, window_id, 50, budget)
        poll_loop(runtime, window_id, observe, done?, budget)
    end
  end

  defp settle_frame(runtime, window_id, ms, budget) do
    Process.sleep(ms)
    _ = Drawn.await_frame(runtime, window_id, budget)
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

  defp redact_event(%{masked: true} = event),
    do: event |> Map.replace(:value, "[masked]") |> Map.replace(:error, "[masked]")

  defp redact_event(event), do: event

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
end
