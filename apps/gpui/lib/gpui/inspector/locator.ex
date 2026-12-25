defmodule GPUI.Inspector.Locator do
  @moduledoc """
  Targets for `GPUI.Inspector`: which element an action, query, wait or assertion is about.

  A target is one of:

    * `{x, y}` (or `[x, y]`): a window point;
    * a string: an element `id`, else an accessibility label, else a text run's exact
      text; the topmost when several match. `#id`, as `aria_snapshot/2` and errors write
      an id, is that id, and so is `'#id'` or `"#id"` with quotes kept, unless an
      element's id, label or text is the string itself;
    * a selector, a map or keyword list of any of:
      * `role:` an accessibility role (`"button"`, `"textbox"`, `"checkbox"`, ...; an
        element answering clicks without a role is a `"button"`), usually with
      * `name:` its accessible name (label, else its text);
      * `text:` a text run's text (or a control's label);
      * `label:` its accessibility label;
      * `test_id:` its `id`, exactly;
      * `tag:` its tag (`"div"`, `"ui_button"`, `"text_input"`, `"ui_input"`, ...);
      * `has_text:` text anywhere inside it;
      * `within:` another target the element must be inside;
      * `nth:` which of several matches, in document order (0 first, -1 last);
      * `exact: true` to match `name`, `text`, `label` and `has_text` whole and
        case-sensitively instead of as a case-insensitive substring.

  A text value written `/pattern/flags` (or a `Regex`) is a regular expression. A
  selector must match exactly one element unless it has `nth:`; otherwise the error lists
  the matches. A target that matches nothing is reported with the closest candidates.
  """

  alias GPUI.Inspector.Model

  @keys ~w(role name text label test_id tag has_text within nth exact)a
  @id_separators ~r/[-_:.]/

  @type t :: String.t() | {number(), number()} | map() | keyword()

  @doc false
  def parse({x, y}) when is_number(x) and is_number(y), do: {:point, {x / 1, y / 1}}
  def parse([x, y]) when is_number(x) and is_number(y), do: {:point, {x / 1, y / 1}}
  def parse(text) when is_binary(text), do: {:string, text}
  def parse(selector) when is_list(selector) and selector != [], do: parse(Map.new(selector))

  def parse(%{} = selector) when map_size(selector) > 0 do
    selector =
      Map.new(selector, fn {key, value} ->
        key = key(key)
        {key, if(key == :within, do: parse(value), else: value)}
      end)

    if Map.keys(selector) -- [:nth, :exact] == [],
      do: raise(ArgumentError, "a selector needs more than nth/exact: #{inspect(selector)}")

    {:selector, selector}
  end

  def parse({:point, _} = parsed), do: parsed
  def parse({:string, _} = parsed), do: parsed
  def parse({:selector, _} = parsed), do: parsed

  def parse(other) do
    keys = Enum.join(@keys, ", ")

    raise ArgumentError,
          "a target is an element id, label or text, [x, y], or a selector map with #{keys}; " <>
            "not #{inspect(other)}"
  end

  defp key(key) when is_atom(key) and key in @keys, do: key

  defp key(key) when is_binary(key) do
    case Enum.find(@keys, &(Atom.to_string(&1) == key)) do
      nil -> unknown_key(key)
      atom -> atom
    end
  end

  defp key(key), do: unknown_key(key)

  defp unknown_key(key),
    do:
      raise(
        ArgumentError,
        "unknown selector key #{inspect(key)}; selectors use #{Enum.join(@keys, ", ")}"
      )

  @doc "Every element `locator` matches, in document order (a selector's `nth` ignored)."
  def all(model, locator) do
    case parse(locator) do
      {:point, point} -> Model.stack(model, point) |> Enum.take(1)
      {:string, text} -> string_matches(model.elements, text)
      {:selector, selector} -> model |> select(Map.delete(selector, :nth)) |> document_order()
    end
  end

  @doc """
  The one element `locator` names: `{:ok, element}`, `{:point, point}` for a point, or
  `{:error, message}` naming what matched instead.
  """
  def one(model, locator) do
    case parse(locator) do
      {:point, point} ->
        {:point, point}

      {:string, text} ->
        case string_matches(model.elements, text) do
          [] -> {:error, "nothing matches #{describe(locator)}" <> unquoted(model, text)}
          matches -> {:ok, Enum.max_by(matches, & &1.order)}
        end

      {:selector, selector} ->
        matches = model |> select(Map.delete(selector, :nth)) |> document_order()
        pick(matches, selector, locator, model)
    end
  end

  defp pick([], selector, locator, model),
    do: {:error, "nothing matches #{describe(locator)}" <> close(model, words(selector))}

  defp pick([element], %{nth: nth}, _locator, _model) when nth in [0, -1], do: {:ok, element}

  defp pick([element], selector, _locator, _model) when not is_map_key(selector, :nth),
    do: {:ok, element}

  defp pick(matches, %{nth: nth}, locator, _model) when is_integer(nth) do
    case Enum.at(matches, nth) do
      nil ->
        {:error, "#{describe(locator)} matches #{length(matches)}, so there is no nth #{nth}"}

      element ->
        {:ok, element}
    end
  end

  defp pick(matches, _selector, locator, _model) do
    listed =
      matches
      |> Enum.take(8)
      |> Enum.with_index(&"#{&2}: #{Model.describe(&1)}")
      |> Enum.join("; ")

    {:error,
     "#{describe(locator)} matches #{length(matches)} elements (#{listed}); " <>
       "add nth:, within: or a more exact selector"}
  end

  # By id, then label, then a text run's exact text, then (`#id`, or `'#id'` / `"#id"` with
  # quotes kept) the id after the `#`.
  defp string_matches(elements, text) do
    Enum.find_value(
      [
        &(&1.id == text),
        &(&1.label == text),
        &(&1[:text] == text),
        &(is_binary(&1.id) and text in ["##{&1.id}", "'##{&1.id}'", ~s("##{&1.id}")])
      ],
      [],
      fn same? ->
        case Enum.filter(elements, same?) do
          [] -> nil
          found -> found
        end
      end
    )
  end

  defp select(model, selector) do
    exact = selector[:exact] == true

    scopes =
      case selector[:within] do
        nil -> nil
        within -> all(model, within)
      end

    Enum.filter(model.elements, fn element ->
      Enum.all?(selector, fn
        {:role, role} ->
          role_key(element.role) == role_key(role)

        {:name, pattern} ->
          text?(element.name, pattern, exact)

        {:text, pattern} ->
          text?(own_text(element), pattern, exact)

        {:label, pattern} ->
          text?(element.label, pattern, exact)

        {:test_id, id} ->
          element.id == id

        {:tag, tag} ->
          element.tag == to_string(tag)

        {:has_text, pattern} ->
          text?(element.content, pattern, exact) or text?(element.label, pattern, exact)

        {:within, _} ->
          Enum.any?(scopes, &(&1.index != element.index and Model.inside?(element, &1)))

        {:exact, _} ->
          true
      end)
    end)
  end

  defp document_order(elements), do: Enum.sort_by(elements, &{&1.index, &1.order})

  # A text run's text, or the label a control draws itself.
  defp own_text(%{text: text}) when is_binary(text), do: text
  defp own_text(%{tag: "ui_" <> _, label: label}), do: label
  defp own_text(_element), do: nil

  defp role_key(nil), do: nil

  defp role_key(role),
    do: role |> to_string() |> String.downcase() |> String.replace(["_", "-"], "")

  @doc false
  def text?(nil, _pattern, _exact), do: false
  def text?(value, %Regex{} = regex, _exact), do: Regex.match?(regex, to_string(value))

  def text?(value, pattern, exact) when is_binary(pattern) do
    case regex(pattern) do
      %Regex{} = regex -> Regex.match?(regex, to_string(value))
      nil when exact -> squish(to_string(value)) == squish(pattern)
      nil -> String.contains?(fold(value), fold(pattern))
    end
  end

  def text?(value, pattern, exact), do: text?(value, to_string(pattern), exact)

  @doc false
  def regex("/" <> rest) do
    case Regex.run(~r{\A(.*)/([imsux]*)\z}s, rest) do
      [_all, source, flags] when source != "" ->
        case Regex.compile(source, flags) do
          {:ok, regex} -> regex
          {:error, {reason, _at}} -> raise ArgumentError, "bad regex /#{source}/: #{reason}"
        end

      _not_a_regex ->
        nil
    end
  end

  def regex(_text), do: nil

  defp fold(text), do: text |> to_string() |> squish() |> String.downcase()
  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  @doc "A target as written, for messages."
  def describe({x, y}) when is_number(x), do: "point [#{x}, #{y}]"
  def describe(text) when is_binary(text), do: inspect(text)
  def describe({:point, point}), do: describe(point)
  def describe({:string, text}), do: describe(text)
  def describe({:selector, selector}), do: describe(selector)

  def describe(selector) when is_map(selector) or is_list(selector) do
    fields =
      Enum.map_join(selector, ", ", fn
        {:within, within} -> "within: #{describe(within)}"
        {key, %Regex{} = regex} -> "#{key}: #{inspect(regex)}"
        {key, value} -> "#{key}: #{inspect(value)}"
      end)

    "{#{fields}}"
  end

  def describe(other), do: inspect(other)

  defp words(selector) do
    for {key, value} <- selector,
        key in [:name, :text, :label, :test_id, :has_text, :role],
        is_binary(value),
        do: String.trim(value, "/")
  end

  # A target written with quotes ('#save'): what it names without them.
  defp unquoted(model, text) do
    with [_quote, inner] <- Regex.run(~r/\A(['"])(.*)\1\z/s, text, capture: :all_but_first),
         [_ | _] = matches <- string_matches(model.elements, inner) do
      "; the quotes are part of it: without them, #{inspect(inner)} is " <>
        Model.describe(Enum.max_by(matches, & &1.order))
    else
      _ -> close(model, [text])
    end
  end

  # The elements nearest the words in a failed target, for its error. An element with an
  # empty text, label or name is no candidate; one whose id is generated as the missing
  # one was (`draft-<random>` against `draft-<other random>`) is.
  defp close(_model, []), do: ""

  defp close(model, words) do
    words = Enum.map(words, &(&1 |> String.trim_leading("#") |> String.downcase()))

    candidates =
      model.elements
      |> Enum.map(fn element ->
        fields =
          [element.id, element.label, element.name, element[:text]]
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
          |> Enum.map(&String.downcase/1)

        score =
          for(word <- words, field <- fields, do: closeness(word, field))
          |> Enum.max(fn -> 0.0 end)

        {score, element}
      end)
      |> Enum.filter(fn {score, _element} -> score >= 0.75 end)
      |> Enum.sort_by(fn {score, element} -> {-score, -element.order} end)
      |> Enum.map(fn {_score, element} -> Model.describe(element) end)
      |> Enum.uniq()
      |> Enum.take(5)

    case candidates do
      [] -> ""
      found -> "; close: #{Enum.join(found, ", ")}"
    end
  end

  defp closeness(word, field) do
    cond do
      String.contains?(field, word) or String.contains?(word, field) -> 1.0
      generated_id?(word) and id_stem(word) == id_stem(field) -> 1.0
      true -> String.jaro_distance(word, field)
    end
  end

  # Whether `id` looks generated at run time, so that it differs from one run to the next:
  # a part of it (between `-`, `_`, `:` or `.`) is a long hex string (`426aec76…`, a UUID's),
  # ten or more digits, or ten or more letters and digits mixed like random base64
  # (`k3J9xQ2mZ8`). `row-12`, `page_2` and `saveButton` don't.
  @doc false
  @spec generated_id?(term()) :: boolean()
  def generated_id?(id) when is_binary(id),
    do: id |> String.trim_leading("#") |> String.split(@id_separators) |> Enum.any?(&random?/1)

  def generated_id?(_other), do: false

  defp random?(part) do
    cond do
      part =~ ~r/\A\d{10,}\z/ ->
        true

      part =~ ~r/\A[0-9a-f]{8,}\z/i ->
        part =~ ~r/\d/ and part =~ ~r/[a-f]/i

      part =~ ~r/\A[A-Za-z0-9]{10,}\z/ ->
        part =~ ~r/\d/ and class_changes(part) * 3 >= byte_size(part)

      true ->
        false
    end
  end

  # How often a run of letters and digits switches between digits, lower and upper case:
  # random text switches about every other character, words and numbers seldom.
  defp class_changes(part) do
    part
    |> String.to_charlist()
    |> Enum.map(fn
      char when char in ?0..?9 -> :digit
      char when char in ?a..?z -> :lower
      _upper -> :upper
    end)
    |> Enum.chunk_by(& &1)
    |> length()
    |> Kernel.-(1)
  end

  # An id with its generated parts blanked: what ids generated alike have in common.
  defp id_stem(id) do
    id
    |> String.split(@id_separators, include_captures: true)
    |> Enum.map_join(&if(random?(&1), do: "*", else: &1))
  end
end
