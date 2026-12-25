defmodule GPUI.InspectorInputTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector
  alias GPUI.Runtime

  # In-memory display that serves configurable layouts and records injected inputs,
  # optionally running a callback to simulate how GPUI's event pipeline responds (focus,
  # scroll, reveals, and enqueued native events).
  defmodule InputDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          events: [],
          inputs: [],
          snapshots: [],
          layout_fn: Keyword.fetch!(opts, :layout_fn),
          on_input: Keyword.get(opts, :on_input, fn _input, state -> {:ok, state} end),
          layout_delay_ms: Keyword.get(opts, :layout_delay_ms, 0),
          width: Keyword.get(opts, :width, 400.0),
          height: Keyword.get(opts, :height, 300.0),
          frame: 1,
          extra: Keyword.get(opts, :initial, %{})
        }
      end)
    end

    def inputs(display), do: Agent.get(display, &Enum.reverse(&1.inputs))

    def put_extra(display, patch),
      do: Agent.update(display, &%{&1 | extra: Map.merge(&1.extra, patch)})

    def set_layout_delay(display, ms), do: Agent.update(display, &%{&1 | layout_delay_ms: ms})

    @impl GPUI.Display
    def sync(display, snapshot) do
      Agent.update(display, fn state ->
        %{state | snapshots: [snapshot | state.snapshots], frame: state.frame + 1}
      end)
    end

    @impl GPUI.Display
    def drain_events(display) do
      Agent.get_and_update(display, fn state ->
        {{:ok, Enum.reverse(state.events)}, %{state | events: []}}
      end)
    end

    @impl GPUI.Display
    def inject_event(display, event) do
      Agent.update(display, &%{&1 | events: [event | &1.events]})
      {:ok, :ok}
    end

    @impl GPUI.Display
    def presentation_capabilities(_display), do: {:ok, []}

    @impl GPUI.Display
    def await_frame(display, window_id, _timeout) do
      if Agent.get(display, &window_present?(&1, window_id)),
        do: :ok,
        else: {:error, :window_not_found}
    end

    @impl GPUI.Display
    def frame_token(display, window_id) do
      Agent.get(display, fn state ->
        if window_present?(state, window_id),
          do: {:ok, state.frame},
          else: {:error, :window_not_found}
      end)
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      delay = Agent.get(display, & &1.layout_delay_ms)
      if delay > 0, do: Process.sleep(delay)

      Agent.get_and_update(display, fn state ->
        case Enum.find(hd(state.snapshots).windows, &(&1.id == window_id)) do
          nil ->
            {{:error, :window_not_found}, state}

          window ->
            {elements, extra, layout_opts} =
              case state.layout_fn.(window, state.frame, state.extra) do
                {elements, extra, opts} -> {elements, extra, opts}
                {elements, extra} -> {elements, extra, []}
                elements -> {elements, state.extra, []}
              end

            layout =
              %{
                window_id: window_id,
                frame: state.frame,
                newly_enabled: false,
                width: state.width,
                height: state.height,
                elements: elements
              }
              |> maybe_put(:focus, Keyword.get(layout_opts, :focus))

            {{:ok, layout}, %{state | extra: extra}}
        end
      end)
    end

    @impl GPUI.Display
    def inject_input(display, window_id, input) do
      Agent.get_and_update(display, fn state ->
        if window_present?(state, window_id) do
          state = %{state | inputs: [input | state.inputs]}

          case state.on_input.(input, state) do
            {:ok, next_state} -> {:ok, next_state}
            {:error, reason, next_state} -> {{:error, reason}, next_state}
          end
        else
          {{:error, :window_not_found}, state}
        end
      end)
    end

    defp maybe_put(map, _key, nil), do: map
    defp maybe_put(map, key, value), do: Map.put(map, key, value)

    defp window_present?(%{snapshots: [snapshot | _]}, window_id),
      do: Enum.any?(snapshot.windows, &(&1.id == window_id))

    defp window_present?(_state, _window_id), do: false

    def element(index, tag, {x, y, w, h}, opts \\ []) do
      %{
        id: opts[:id],
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: Keyword.get(opts, :order, index),
        features: Keyword.get(opts, :features, []),
        role: opts[:role],
        label: opts[:label],
        text: opts[:text],
        truncated: Keyword.get(opts, :truncated, false),
        focused: Keyword.get(opts, :focused, false),
        value: opts[:value],
        owner: opts[:owner],
        clip: opts[:clip],
        scroll: opts[:scroll]
      }
    end
  end

  # Display with layout inspection only (no inject_input/3).
  defmodule LayoutOnlyDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts), do: InputDisplay.start_link(opts)
    @impl GPUI.Display
    def sync(display, snapshot), do: InputDisplay.sync(display, snapshot)
    @impl GPUI.Display
    def drain_events(display), do: InputDisplay.drain_events(display)
    @impl GPUI.Display
    def inject_event(display, event), do: InputDisplay.inject_event(display, event)
    @impl GPUI.Display
    def presentation_capabilities(display), do: InputDisplay.presentation_capabilities(display)
    @impl GPUI.Display
    def await_frame(display, window_id, timeout),
      do: InputDisplay.await_frame(display, window_id, timeout)

    @impl GPUI.Display
    def frame_token(display, window_id), do: InputDisplay.frame_token(display, window_id)
    @impl GPUI.Display
    def inspect_layout(display, window_id), do: InputDisplay.inspect_layout(display, window_id)
  end

  defmodule FormView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      el(:div, [id: "page"], [
        el(:ui_button, [id: "save-btn", label: "Save", "phx-click": "save"], []),
        el(
          :ui_button,
          [id: "disabled-btn", label: "Disabled", disabled: true, "phx-click": "nope"],
          []
        ),
        el(:ui_button, [id: "dup-1", label: "Run", "phx-click": "run_1"], []),
        el(:ui_button, [id: "dup-2", label: "Run", "phx-click": "run_2"], []),
        el(
          :ui_input,
          [
            id: "title-input",
            label: "Title",
            value: assigns.title,
            readonly: assigns.readonly,
            "phx-change": "title_changed"
          ],
          []
        ),
        el(
          :ui_input,
          [
            id: "password-input",
            label: "Password",
            masked: true,
            value: assigns.password,
            "phx-change": "pw_changed",
            "phx-submit": "pw_submit"
          ],
          []
        ),
        el(
          :ui_checkbox,
          [
            id: "agree-box",
            label: "Agree",
            checked: assigns.agree,
            "phx-change": "agree_changed"
          ],
          []
        ),
        el(
          :ui_select,
          [
            id: "lang-select",
            label: "Language",
            value: assigns.lang,
            options: [
              %{label: "Elixir", value: "ex"},
              %{label: "Disabled", value: "off", disabled: true},
              %{label: "Rust", value: "rs"},
              %{label: "Reset action", value: "reset"}
            ],
            "phx-change": "lang_changed"
          ],
          []
        ),
        el(:div, [id: "cover-panel", "phx-click": "cover"], []),
        el(:ui_dialog, [id: "confirm-dlg", title: "Confirm"], [
          el(:ui_button, [id: "dlg-ok", label: "OK", "phx-click": "dlg_ok"], [])
        ])
      ])
    end

    @impl GPUI.View
    def handle_event("save", _params, assigns),
      do: {:noreply, %{assigns | saves: assigns.saves + 1}}

    def handle_event("title_changed", %{value: value}, assigns) do
      stored = if assigns.rewrite_title, do: assigns.rewrite_title.(value), else: value
      {:noreply, %{assigns | title: stored}}
    end

    def handle_event("pw_changed", %{value: value} = params, assigns) do
      if assigns.crash_on_pw, do: raise("bad password #{value}")
      if assigns.notify, do: send(assigns.notify, {:pw_params, params})
      {:noreply, %{assigns | password: value}}
    end

    def handle_event("pw_submit", %{value: value}, assigns) do
      if assigns.notify, do: send(assigns.notify, {:pw_submit, value})
      {:noreply, %{assigns | submitted: true}}
    end

    def handle_event("agree_changed", %{value: checked}, assigns),
      do: {:noreply, %{assigns | agree: checked}}

    def handle_event("lang_changed", %{value: "reset"}, assigns),
      do: {:noreply, %{assigns | resets: assigns.resets + 1}}

    def handle_event("lang_changed", %{value: lang}, assigns),
      do: {:noreply, %{assigns | lang: lang}}

    def handle_event(_event, _params, assigns), do: {:noreply, assigns}

    @impl GPUI.View
    def handle_info({:set, patch}, assigns), do: {:noreply, Map.merge(assigns, patch)}

    defp el(type, attrs, children),
      do: %GPUI.Element{type: type, attrs: attrs, children: children}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      initial =
        Map.merge(
          %{
            saves: 0,
            title: "Draft",
            readonly: false,
            rewrite_title: nil,
            password: "",
            crash_on_pw: false,
            submitted: false,
            agree: false,
            lang: "ex",
            resets: 0,
            notify: nil
          },
          Map.new(args)
        )

      {:ok,
       [
         window "Form" do
           size(400, 300)
           root(FormView, initial)
         end
       ]}
    end
  end

  # Pre-order tree indices for FormView (viewport is 0):
  # 1: div#page
  # 2: ui_button#save-btn
  # 3: ui_button#disabled-btn
  # 4: ui_button#dup-1
  # 5: ui_button#dup-2
  # 6: ui_input#title-input
  # 7: ui_input#password-input
  # 8: ui_checkbox#agree-box
  # 9: ui_select#lang-select
  # 10: div#cover-panel
  # 11: ui_dialog#confirm-dlg
  # 12: ui_button#dlg-ok
  defp form_layout(window, frame, extra) do
    assigns = window.root.assigns
    focused = extra[:focused]
    moving? = extra[:moving] == true
    save_x = if moving?, do: 10 + frame * 7, else: 10

    base = [
      InputDisplay.element(1, "div", {0, 0, 400, 300}, id: "page", order: 0),
      InputDisplay.element(2, "ui_button", {save_x, 10, 100, 32},
        id: "save-btn",
        label: "Save",
        features: ["click", "focus"],
        focused: focused == "save-btn",
        order: 1
      ),
      InputDisplay.element(3, "ui_button", {120, 10, 100, 32},
        id: "disabled-btn",
        label: "Disabled",
        features: ["click", "focus"],
        order: 2
      ),
      InputDisplay.element(4, "ui_button", {10, 50, 80, 28},
        id: "dup-1",
        label: "Run",
        features: ["click"],
        order: 3
      ),
      InputDisplay.element(5, "ui_button", {100, 50, 80, 28},
        id: "dup-2",
        label: "Run",
        features: ["click"],
        order: 4
      ),
      InputDisplay.element(6, "ui_input", {10, 90, 200, 30},
        id: "title-input",
        label: "Title",
        features: ["focus"],
        focused: focused == "title-input",
        value: extra[:title_value] || assigns.title,
        order: 5
      ),
      InputDisplay.element(7, "ui_input", {10, 130, 200, 30},
        id: "password-input",
        label: "Password",
        features: ["focus"],
        focused: focused == "password-input",
        order: 6
      ),
      InputDisplay.element(8, "ui_checkbox", {10, 170, 120, 24},
        id: "agree-box",
        label: "Agree",
        features: ["click"],
        order: 7
      ),
      InputDisplay.element(9, "ui_select", {10, 204, 160, 30},
        id: "lang-select",
        label: "Language",
        features: ["click", "focus"],
        focused: focused == "lang-select",
        value: assigns.lang,
        order: 8
      )
    ]

    cover =
      case extra[:cover] do
        nil ->
          []

        rect ->
          [
            InputDisplay.element(10, "div", rect,
              id: "cover-panel",
              features: ["click"],
              order: 20
            )
          ]
      end

    dialog =
      if extra[:dialog_open] do
        [
          InputDisplay.element(11, "ui_dialog", {40, 40, 260, 180},
            id: "confirm-dlg",
            label: "Confirm",
            role: "dialog",
            order: 30
          ),
          InputDisplay.element(12, "ui_button", {80, 120, 80, 30},
            id: "dlg-ok",
            label: "OK",
            features: ["click", "focus"],
            order: 31
          )
        ]
      else
        []
      end

    opts = if Map.has_key?(extra, :window_focus), do: [focus: extra.window_focus], else: []
    {base ++ cover ++ dialog, extra, opts}
  end

  defp start_form!(opts \\ []) do
    display_opts =
      Keyword.merge(
        [layout_fn: &form_layout/3, on_input: &simulate_form_input/2],
        Keyword.get(opts, :display_opts, [])
      )

    runtime =
      start_runtime!(FormApp,
        args: Keyword.get(opts, :args, []),
        display: Keyword.get(opts, :display, InputDisplay),
        display_opts: display_opts,
        poll_interval: 10
      )

    display = :sys.get_state(runtime).display
    {runtime, display}
  end

  # Minimal in-memory input handler so actions drive real Runtime events through the
  # display queue and advance frames when state changes.
  defp simulate_form_input(%{kind: "focus", key: "non-focusable"}, state),
    do: {:error, "not_focusable: non-focusable", state}

  defp simulate_form_input(%{kind: "focus", key: id}, state) do
    {:ok, %{state | frame: state.frame + 1, extra: Map.put(state.extra, :focused, id)}}
  end

  defp simulate_form_input(%{kind: "blur"}, state) do
    {:ok, %{state | frame: state.frame + 1, extra: Map.put(state.extra, :focused, nil)}}
  end

  defp simulate_form_input(%{kind: "up", button: "left", x: x, y: y}, state) do
    cond do
      in_rect?(x, y, {80, 120, 80, 30}) and state.extra[:dialog_open] ->
        event = %{type: :click, window_id: 1, event: "dlg_ok"}
        {:ok, %{state | events: [event | state.events], frame: state.frame + 1}}

      in_rect?(x, y, {10, 10, 100, 32}) ->
        event = %{type: :click, window_id: 1, event: "save"}
        {:ok, %{state | events: [event | state.events], frame: state.frame + 1}}

      in_rect?(x, y, {10, 90, 200, 30}) ->
        {:ok,
         %{state | frame: state.frame + 1, extra: Map.put(state.extra, :focused, "title-input")}}

      in_rect?(x, y, {10, 130, 200, 30}) ->
        {:ok,
         %{
           state
           | frame: state.frame + 1,
             extra: Map.put(state.extra, :focused, "password-input")
         }}

      in_rect?(x, y, {10, 170, 120, 24}) ->
        current =
          state.snapshots
          |> hd()
          |> Map.fetch!(:windows)
          |> hd()
          |> get_in([:root, :assigns, :agree])

        event = %{type: :change, window_id: 1, event: "agree_changed", value: not current}
        {:ok, %{state | events: [event | state.events], frame: state.frame + 1}}

      in_rect?(x, y, {10, 204, 160, 30}) ->
        current =
          state.snapshots
          |> hd()
          |> Map.fetch!(:windows)
          |> hd()
          |> get_in([:root, :assigns, :lang])

        enabled = ["ex", "rs", "reset"]
        idx = Enum.find_index(enabled, &(&1 == current)) || 0

        {:ok,
         %{
           state
           | frame: state.frame + 1,
             extra:
               state.extra
               |> Map.put(:select_open, true)
               |> Map.put(:select_idx, idx)
         }}

      true ->
        {:ok, state}
    end
  end

  defp simulate_form_input(%{kind: "key", key: "secondary-a"}, state) do
    {:ok, %{state | extra: Map.put(state.extra, :selected_all, true)}}
  end

  defp simulate_form_input(%{kind: "key", key: "backspace"}, state) do
    case state.extra[:focused] do
      "title-input" ->
        event = %{type: :change, window_id: 1, event: "title_changed", value: ""}

        {:ok,
         %{
           state
           | events: [event | state.events],
             extra: Map.merge(state.extra, %{selected_all: false, title_buf: ""})
         }}

      "password-input" ->
        event = %{type: :change, window_id: 1, event: "pw_changed", value: "", masked: true}

        {:ok,
         %{
           state
           | events: [event | state.events],
             extra: Map.merge(state.extra, %{selected_all: false, pw_buf: ""})
         }}

      _other ->
        {:ok, state}
    end
  end

  defp simulate_form_input(%{kind: "key", key: key}, %{extra: %{select_open: true}} = state)
       when key in ["down", "up", "enter"] do
    enabled = ["ex", "rs", "reset"]
    idx = state.extra[:select_idx] || 0

    case key do
      "down" ->
        {:ok,
         %{state | extra: Map.put(state.extra, :select_idx, min(idx + 1, length(enabled) - 1))}}

      "up" ->
        {:ok, %{state | extra: Map.put(state.extra, :select_idx, max(idx - 1, 0))}}

      "enter" ->
        chosen = Enum.at(enabled, idx)
        event = %{type: :change, window_id: 1, event: "lang_changed", value: chosen}

        {:ok,
         %{
           state
           | events: [event | state.events],
             frame: state.frame + 1,
             extra: Map.put(state.extra, :select_open, false)
         }}
    end
  end

  defp simulate_form_input(%{kind: "key", key: "tab"}, state) do
    next = if state.extra[:focused] == "save-btn", do: "title-input", else: "save-btn"
    {:ok, %{state | frame: state.frame + 1, extra: Map.put(state.extra, :focused, next)}}
  end

  defp simulate_form_input(
         %{kind: "key", key: "enter"},
         %{extra: %{focused: "password-input"}} = state
       ) do
    pw = state.extra[:pw_buf] || ""
    event = %{type: :submit, window_id: 1, event: "pw_submit", value: pw, masked: true}
    {:ok, %{state | events: [event | state.events], frame: state.frame + 1}}
  end

  defp simulate_form_input(%{kind: "text", key: char}, state) do
    selected? = state.extra[:selected_all] == true

    case state.extra[:focused] do
      "title-input" ->
        base =
          if selected?,
            do: "",
            else:
              state.extra[:title_buf] ||
                hd(state.snapshots).windows |> hd() |> get_in([:root, :assigns, :title])

        next = base <> char
        event = %{type: :change, window_id: 1, event: "title_changed", value: next}

        {:ok,
         %{
           state
           | events: [event | state.events],
             frame: state.frame + 1,
             extra: Map.merge(state.extra, %{selected_all: false, title_buf: next})
         }}

      "password-input" ->
        base = if selected?, do: "", else: state.extra[:pw_buf] || ""
        next = base <> char
        event = %{type: :change, window_id: 1, event: "pw_changed", value: next, masked: true}

        {:ok,
         %{
           state
           | events: [event | state.events],
             frame: state.frame + 1,
             extra: Map.merge(state.extra, %{selected_all: false, pw_buf: next})
         }}

      _other ->
        {:ok, state}
    end
  end

  defp simulate_form_input(_input, state), do: {:ok, state}

  defp in_rect?(x, y, {rx, ry, rw, rh}), do: x >= rx and x < rx + rw and y >= ry and y < ry + rh

  ## Actionability waiting & ambiguity

  test "waiting errors name covered, dialog-blocked, disabled, moving, missing, and ambiguous targets" do
    {runtime, display} = start_form!()

    # Covered at center by a sibling panel above in paint order, while an uncovered `at:` offset succeeds.
    InputDisplay.put_extra(display, %{cover: {40, 10, 80, 32}})

    err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "save-btn", timeout: 80)
      end

    assert err.message =~ "receiving input"
    assert err.message =~ "#cover-panel"

    result = Inspector.click(runtime, "save-btn", at: {10, 16})
    assert result.point == [20.0, 26.0]
    assert result.effect.verdict == "changed state"
    assert result.effect.assigns_changed == [:saves]

    # Open dialog blocks background elements while allowing elements inside the dialog.
    InputDisplay.put_extra(display, %{cover: nil, dialog_open: true})

    dlg_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "save-btn", timeout: 80)
      end

    assert dlg_err.message =~ "dialog"
    assert dlg_err.message =~ "Confirm"

    assert %{effect: %{handled: 1}} = Inspector.click(runtime, "dlg-ok")

    InputDisplay.put_extra(display, %{dialog_open: false})

    # Disabled button fails naming enabled check.
    disabled_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "disabled-btn", timeout: 80)
      end

    assert disabled_err.message =~ "enabled"
    assert disabled_err.message =~ "disabled"

    # Moving element times out naming stability.
    InputDisplay.put_extra(display, %{moving: true})

    moving_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "save-btn", timeout: 90)
      end

    assert moving_err.message =~ "stable"
    assert moving_err.message =~ "still moving"

    InputDisplay.put_extra(display, %{moving: false})

    # Missing element names close candidates.
    missing_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "save-bnt", timeout: 80)
      end

    assert missing_err.message =~ "nothing matches"
    assert missing_err.message =~ "#save-btn"

    # Ambiguous selector lists matches; nth: disambiguates.
    ambig_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, [role: "button", name: "Run"], timeout: 80)
      end

    assert ambig_err.message =~ "matches 2 elements"
    assert ambig_err.message =~ "#dup-1"
    assert ambig_err.message =~ "#dup-2"

    assert %{target: ~s(button "Run" #dup-2)} =
             Inspector.click(runtime, role: "button", name: "Run", nth: 1)
  end

  ## Pointer actions, modifiers, drag

  test "click buttons, modifiers, dblclick, hover, move, down, up, and drag dispatch expected inputs" do
    {runtime, display} = start_form!()

    Inspector.click(runtime, "save-btn", button: "right", modifiers: ["shift", "primary"])
    Inspector.dblclick(runtime, "save-btn")
    Inspector.hover(runtime, "save-btn", modifiers: ["alt"])
    Inspector.move(runtime, {15, 20})
    Inspector.down(runtime, {15, 20}, button: "middle")
    Inspector.up(runtime, {15, 20}, button: "middle")

    drag_res = Inspector.drag(runtime, "dup-1", "dup-2", steps: 2)
    assert drag_res.start_hit.top == "dup-1"
    assert drag_res.end_hit.top == "dup-2"
    assert drag_res.from == [50.0, 64.0]
    assert drag_res.to == [140.0, 64.0]

    inputs = InputDisplay.inputs(display)

    assert Enum.any?(
             inputs,
             &match?(
               %{kind: "down", button: "right", modifiers: ["shift", "primary"], clicks: 1},
               &1
             )
           )

    assert Enum.any?(inputs, &match?(%{kind: "down", button: "left", clicks: 2}, &1))
    assert Enum.any?(inputs, &match?(%{kind: "move", modifiers: ["alt"]}, &1))
    assert Enum.any?(inputs, &match?(%{kind: "down", button: "middle", x: 15.0, y: 20.0}, &1))
    assert Enum.any?(inputs, &match?(%{kind: "up", button: "middle", x: 15.0, y: 20.0}, &1))
  end

  test "drag supports from_at and to_at, rejects locator position:, and releases outside when a move fails" do
    # Drag with from_at:/to_at: aims at exact offsets from each element's top-left.
    {runtime, _display} = start_form!()

    dragged =
      Inspector.drag(runtime, "dup-1", "dup-2", from_at: {5, 6}, to_at: {12, 8}, steps: 2)

    assert dragged.from == [15.0, 56.0]
    assert dragged.to == [112.0, 58.0]

    assert_raise ArgumentError, ~r/unknown selector key :position/, fn ->
      Inspector.click(runtime, %{test_id: "save-btn", position: {5, 5}})
    end

    # When a move during an ordinary drag fails, holding/3 releases outside the window
    # and the next click is a plain click that succeeds normally.
    on_input = fn
      %{kind: "move", button: "left", x: x}, state when x > 0 ->
        if state.extra[:fail_drag_move] do
          {:error, :simulated_move_failure,
           %{state | extra: Map.put(state.extra, :fail_drag_move, false)}}
        else
          simulate_form_input(%{kind: "move", button: "left", x: x}, state)
        end

      %{kind: "down", button: "left"} = input, state ->
        {:ok, next} = simulate_form_input(input, state)
        {:ok, %{next | extra: Map.put(next.extra, :button_held, true)}}

      %{kind: "up", button: "left", x: -1, y: -1}, state ->
        {:ok, %{state | extra: Map.put(state.extra, :button_held, false)}}

      %{kind: "up", button: "left"} = input, state ->
        {:ok, next} = simulate_form_input(input, state)
        {:ok, %{next | extra: Map.put(next.extra, :button_held, false)}}

      input, state ->
        simulate_form_input(input, state)
    end

    {drag_rt, drag_display} =
      start_form!(
        display_opts: [
          layout_fn: &form_layout/3,
          on_input: on_input,
          initial: %{fail_drag_move: true, button_held: false}
        ]
      )

    assert_raise ArgumentError, ~r/input move failed: :simulated_move_failure/, fn ->
      Inspector.drag(drag_rt, "dup-1", "dup-2", steps: 2)
    end

    inputs = InputDisplay.inputs(drag_display)

    assert Enum.take(inputs, -2) == [
             %{kind: "move", x: -1, y: -1, button: "left"},
             %{kind: "up", x: -1, y: -1, button: "left"}
           ]

    assert Agent.get(drag_display, & &1.extra.button_held) == false

    # The next click is a plain click that succeeds cleanly.
    plain = Inspector.click(drag_rt, "save-btn")
    assert plain.effect.verdict == "changed state"
    assert plain.effect.assigns_changed == [:saves]
  end

  test "pointer and keyboard actions accept all modifier aliases and reject unknown modifiers" do
    {runtime, display} = start_form!()

    aliases =
      ~w(shift alt option ctrl control cmd command super win platform primary secondary fn)

    Inspector.click(runtime, "save-btn", modifiers: aliases)
    Inspector.hover(runtime, "save-btn", modifiers: ["control", "option", "command"])
    Inspector.scroll(runtime, "save-btn", {0, 20}, modifiers: ["secondary", "super", "platform"])

    inputs = InputDisplay.inputs(display)

    assert Enum.any?(inputs, &match?(%{kind: "down", modifiers: ^aliases}, &1))

    assert Enum.any?(
             inputs,
             &match?(%{kind: "move", modifiers: ["control", "option", "command"]}, &1)
           )

    assert Enum.any?(
             inputs,
             &match?(%{kind: "scroll", modifiers: ["secondary", "super", "platform"]}, &1)
           )

    for call <- [
          fn -> Inspector.click(runtime, "save-btn", modifiers: ["hyper"]) end,
          fn -> Inspector.hover(runtime, "save-btn", modifiers: ["hyper"]) end,
          fn -> Inspector.move(runtime, "save-btn", modifiers: ["hyper"]) end,
          fn -> Inspector.down(runtime, "save-btn", modifiers: ["hyper"]) end,
          fn -> Inspector.up(runtime, "save-btn", modifiers: ["hyper"]) end,
          fn -> Inspector.scroll(runtime, "save-btn", {0, 10}, modifiers: ["hyper"]) end,
          fn -> Inspector.press(runtime, "a", modifiers: ["hyper"]) end
        ] do
      err = assert_raise ArgumentError, call
      assert err.message =~ "unknown modifier"
      assert err.message =~ "hyper"
    end
  end

  ## Fill, rewritten value, clear, controls, focus/blur, press

  test "fill waits for the typed value and raises naming what the input shows when rewritten" do
    {runtime, _display} =
      start_form!(args: [rewrite_title: fn text -> String.upcase(text) end])

    err =
      assert_raise ArgumentError, fn ->
        Inspector.fill(runtime, "title-input", "hello", timeout: 120)
      end

    assert err.message =~ ~s(shows "HELLO")
    assert err.message =~ ~s(not "hello")

    # Non-editable (readonly) input fails naming editable.
    {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{readonly: true}})

    ro_err =
      assert_raise ArgumentError, fn ->
        Inspector.fill(runtime, "title-input", "abc", timeout: 80)
      end

    assert ro_err.message =~ "editable"
  end

  test "fill, clear, check/uncheck, select_option, focus/blur, and press work end to end" do
    {runtime, display} = start_form!()

    filled = Inspector.fill(runtime, "title-input", "Invoice 8")
    assert filled.filled == "Invoice 8"
    assert filled.value == "Invoice 8"
    assert filled.effect.verdict == "changed state"
    assert filled.effect.assigns_changed == [:title]
    refute Map.has_key?(filled.effect, :stub_calls)

    cleared = Inspector.clear(runtime, "title-input")
    assert cleared.filled == ""
    assert cleared.value == ""

    # Checkbox: check, already-checked no-op, uncheck.
    checked = Inspector.check(runtime, "agree-box")
    assert checked.checked == true
    assert checked.effect.assigns_changed == [:agree]

    again = Inspector.check(runtime, "agree-box")
    assert again.checked == true
    assert again.effect.verdict == "no action: already checked"

    unchecked = Inspector.uncheck(runtime, "agree-box")
    assert unchecked.checked == false

    # Select: skips disabled option, handles refused/action option, rejects disabled option.
    selected = Inspector.select_option(runtime, "lang-select", "Rust")
    assert selected.value == "rs"
    assert Inspector.assigns(runtime).lang == "rs"

    action_opt = Inspector.select_option(runtime, "lang-select", "Reset action")
    assert action_opt.value == "rs"
    assert action_opt.effect.verdict =~ ~s(the application kept "rs")
    assert Inspector.assigns(runtime).resets == 1

    assert_raise ArgumentError, ~r/disabled/, fn ->
      Inspector.select_option(runtime, "lang-select", "Disabled")
    end

    # Focus, Tab reporting focused element, primary modifier mapping, and blur.
    assert %{target: ~s(button "Save" #save-btn)} = Inspector.focus(runtime, "save-btn")
    tabbed = Inspector.press(runtime, "tab")
    assert tabbed.focused == ~s(textbox "Title" #title-input)

    Inspector.press(runtime, "primary-s")

    assert Enum.any?(
             InputDisplay.inputs(display),
             &(&1[:kind] == "key" and &1[:key] == "secondary-s")
           )

    assert %{blurred: true} = Inspector.blur(runtime)
  end

  ## Masked inputs

  test "masked inputs redact type, fill, clear, text-producing press, events, errors, and unknown focus" do
    {runtime, display} = start_form!(args: [notify: self()])

    # fill on masked input returns "[masked]" while delivering the real secret to the view
    # without :masked in params.
    filled = Inspector.fill(runtime, "password-input", "hunter2")
    assert filled.filled == "[masked]"
    assert filled.masked == true
    refute Map.has_key?(filled, :value)
    assert filled.effect.assigns_changed == [:password]
    refute inspect(filled) =~ "hunter2"
    refute inspect(Inspector.events(runtime)) =~ "hunter2"

    assert_receive {:pw_params, %{value: "hunter2"} = params}
    refute Map.has_key?(params, :masked)

    # clear on masked input returns "[masked]".
    cleared = Inspector.clear(runtime, "password-input")
    assert cleared.filled == "[masked]"
    assert cleared.masked == true

    # type with into: masked input returns "[masked]".
    typed = Inspector.type(runtime, "hunter2", into: "password-input")
    assert typed.typed == "[masked]"
    assert typed.masked == true
    refute inspect(typed) =~ "hunter2"

    # Non-text press ("enter") keeps its key name while redacting the submit event.
    enter = Inspector.press(runtime, "enter")
    assert enter.key == "enter"
    assert_receive {:pw_submit, "hunter2"}
    refute inspect(enter) =~ "hunter2"

    # Text-producing press on masked input returns key: "[masked]".
    char_press = Inspector.press(runtime, "h", target: "password-input")
    assert char_press.key == "[masked]"
    assert char_press.masked == true

    # Expect value: timeout on masked input redacts expected text.
    expect_err =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "password-input", [value: "hunter2"], timeout: 60)
      end

    assert expect_err.message =~ "[masked]"
    refute expect_err.message =~ "hunter2"

    # Unknown focus (unrecorded element has focus) treats type and text press as masked.
    InputDisplay.put_extra(display, %{focused: nil, window_focus: true})
    unknown_type = Inspector.type(runtime, "hunter2")
    assert unknown_type.typed == "[masked]"
    assert unknown_type.masked == true

    # Layout stall > 200 ms treats focus as unknown -> masked in result.
    InputDisplay.put_extra(display, %{focused: "title-input", window_focus: true})
    InputDisplay.set_layout_delay(display, 260)

    try do
      stalled = Inspector.press(runtime, "a")
      assert stalled.key == "[masked]"
      assert stalled.masked == true
    after
      InputDisplay.set_layout_delay(display, 0)
    end
  end

  @tag :capture_log
  test "a handler failure on a masked field masks both value and error in action results and events" do
    {runtime, _display} = start_form!(args: [crash_on_pw: true])

    result = Inspector.fill(runtime, "password-input", "hunter2")
    assert result.filled == "[masked]"
    assert result.masked == true
    assert Enum.any?(result.events, &(&1[:error] == "[masked]"))
    refute inspect(result) =~ "hunter2"

    events = Inspector.events(runtime)
    assert Enum.any?(events, &(&1[:error] == "[masked]"))
    refute inspect(events) =~ "hunter2"
  end

  ## Wheel scroll and lazy-list scroll_to

  defmodule LazyListView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      items =
        for n <- 1..10 do
          el(:ui_virtual_list_item, [id: "row-#{n}"], [el(:text, [], ["Row #{n}"])])
        end

      el(:div, [id: "list-page"], [
        el(:ui_virtual_list, [id: "rows", label: "Rows"], items)
      ])
    end

    defp el(type, attrs, children),
      do: %GPUI.Element{type: type, attrs: attrs, children: children}
  end

  defmodule LazyListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("List", do: root(LazyListView))]}
  end

  test "scroll verifies offset movement and scroll_to reveals offstage lazy-list items" do
    # Tree indices: 0 viewport, 1 div#list-page, 2 ui_virtual_list#rows,
    # then each item + text is 2 nodes: item n at 1 + 2*n, text at 2 + 2*n.
    layout_fn = fn _window, _frame, extra ->
      offset_y = extra[:offset_y] || 0.0
      first_drawn = extra[:first_drawn] || 1

      items =
        for n <- first_drawn..min(first_drawn + 2, 10),
            y = (n - first_drawn) * 32.0 do
          [
            InputDisplay.element(1 + 2 * n, "ui_virtual_list_item", {0, y, 200, 32},
              id: "row-#{n}",
              features: ["click"],
              clip: [0.0, 0.0, 200.0, 96.0],
              order: 10 + n
            ),
            InputDisplay.element(2 + 2 * n, "text", {8, y + 6, 100, 18},
              text: "Row #{n}",
              clip: [0.0, 0.0, 200.0, 96.0],
              order: 10 + n
            )
          ]
        end
        |> List.flatten()

      elements =
        [
          InputDisplay.element(1, "div", {0, 0, 400, 300}, id: "list-page", order: 0),
          InputDisplay.element(2, "ui_virtual_list", {0, 0, 200, 96},
            id: "rows",
            label: "Rows",
            features: ["scroll", "focus"],
            scroll: [0.0, offset_y, 0.0, 224.0],
            order: 1
          )
          | items
        ]

      {elements, extra}
    end

    on_input = fn
      %{kind: "scroll", delta_y: dy}, state ->
        if state.extra[:stuck] do
          {:ok, state}
        else
          next_y = ((state.extra[:offset_y] || 0.0) - dy) |> max(0.0) |> min(224.0)
          {:ok, %{state | frame: state.frame + 1, extra: Map.put(state.extra, :offset_y, next_y)}}
        end

      %{kind: "reveal", key: "rows", clicks: pos}, state ->
        next = %{offset_y: (pos * 32.0) |> min(224.0), first_drawn: pos + 1}
        {:ok, %{state | frame: state.frame + 1, extra: Map.merge(state.extra, next)}}

      _other, state ->
        {:ok, state}
    end

    runtime =
      start_runtime!(LazyListApp,
        display: InputDisplay,
        display_opts: [layout_fn: layout_fn, on_input: on_input],
        poll_interval: 10
      )

    display = :sys.get_state(runtime).display

    # Wheel scroll moves offset and reports moved delta.
    scrolled = Inspector.scroll(runtime, "rows", {0, 64})
    assert scrolled.scrolled.offset == [0.0, 64.0]
    assert scrolled.scrolled.moved == [0.0, 64.0]

    # Stuck scrollable area raises a clear error.
    InputDisplay.put_extra(display, %{stuck: true})

    assert_raise ArgumentError, ~r/left it at \[0\.0, 64\.0\]/, fn ->
      Inspector.scroll(runtime, "rows", {0, 40})
    end

    InputDisplay.put_extra(display, %{stuck: false})

    # Offstage lazy-list item (Row 9, position 8) is revealed via reveal input.
    assert Inspector.find(runtime, "Row 9") == []
    revealed = Inspector.scroll_to(runtime, "Row 9")
    assert revealed.visible == true
    assert revealed.scrolled.offset == [0.0, 224.0]
    assert Enum.any?(Inspector.find(runtime, "Row 9"), &(&1[:text] == "Row 9"))

    assert Enum.any?(
             InputDisplay.inputs(display),
             &(&1[:kind] == "reveal" and &1[:key] == "rows" and &1[:clicks] == 8)
           )
  end

  ## Unsupported displays

  test "a display without inject_input/3 returns a clear error" do
    # GPUI.Test.Display: no layout and no input injection.
    test_runtime = start_runtime!(FormApp)

    assert {:error, :unsupported} =
             Runtime.inject_input(test_runtime, 1, %{kind: "blur", x: 0, y: 0})

    assert_raise ArgumentError, ~r/cannot inject input/, fn -> Inspector.blur(test_runtime) end

    # A display with layout but without inject_input/3 raises clearly on actions.
    {layout_only, _display} = start_form!(display: LayoutOnlyDisplay)

    for call <- [
          fn -> Inspector.click(layout_only, "save-btn") end,
          fn -> Inspector.hover(layout_only, "save-btn") end,
          fn -> Inspector.press(layout_only, "enter") end,
          fn -> Inspector.focus(layout_only, "save-btn") end,
          fn -> Inspector.blur(layout_only) end
        ] do
      assert_raise ArgumentError, ~r/cannot inject input/, call
    end
  end

  ## Tabs and radio group options

  defmodule OptionsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      el(:div, [id: "options-page"], [
        el(
          :ui_tabs,
          [
            id: "section",
            value: assigns.section,
            disabled: assigns.tabs_disabled,
            options: [
              %{label: "General", value: "general"},
              %{label: "Advanced", value: "advanced"},
              %{label: "Shared", value: "shared"}
            ],
            "phx-change": "section_changed"
          ],
          []
        ),
        el(
          :ui_radio_group,
          [
            id: "plan",
            label: "Plan",
            value: assigns.plan,
            orientation: "vertical",
            options: [
              %{label: "Free", value: "free"},
              %{label: "Pro", value: "pro", disabled: true},
              %{label: "Team", value: "team"},
              %{label: "Shared", value: "shared_plan"}
            ],
            "phx-change": "plan_changed"
          ],
          []
        ),
        el(
          :ui_tabs,
          [
            id: "other-tabs",
            value: assigns.other,
            options: [
              %{label: "Overview", value: "overview"},
              %{label: "Shared", value: "other_shared"}
            ],
            "phx-change": "other_changed"
          ],
          []
        )
      ])
    end

    @impl GPUI.View
    def handle_event("section_changed", %{value: value}, assigns) do
      if assigns.refuse_section,
        do: {:noreply, assigns},
        else: {:noreply, %{assigns | section: value}}
    end

    def handle_event("plan_changed", %{value: value}, assigns) do
      if assigns.refuse_plan,
        do: {:noreply, assigns},
        else: {:noreply, %{assigns | plan: value}}
    end

    def handle_event("other_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | other: value}}

    @impl GPUI.View
    def handle_info({:set, patch}, assigns), do: {:noreply, Map.merge(assigns, patch)}

    defp el(type, attrs, children),
      do: %GPUI.Element{type: type, attrs: attrs, children: children}
  end

  defmodule OptionsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      initial =
        Map.merge(
          %{
            section: "general",
            tabs_disabled: false,
            plan: "free",
            other: "overview",
            refuse_section: false,
            refuse_plan: false
          },
          Map.new(args)
        )

      {:ok,
       [
         window "Options" do
           size(420, 320)
           root(OptionsView, initial)
         end
       ]}
    end
  end

  # Tree indices for OptionsView (viewport is 0):
  # 1: div#options-page
  # 2: ui_tabs#section
  # 3: ui_radio_group#plan
  # 4: ui_tabs#other-tabs
  #
  # Options carry lower `order` than their parent control, matching GPUI's
  # `on_children_prepainted` post-order recording of `component_meta`.
  defp options_layout(window, _frame, extra) do
    tabs_disabled = window.root.assigns.tabs_disabled

    elements = [
      InputDisplay.element(1, "div", {0, 0, 420, 320}, id: "options-page", order: 0),
      InputDisplay.element(0, "ui_tab", {10, 10, 90, 32},
        owner: 2,
        role: "tab",
        label: "General",
        value: "general",
        features: if(tabs_disabled, do: [], else: ["click", "focus"]),
        order: 1
      ),
      InputDisplay.element(1, "ui_tab", {104, 10, 96, 32},
        owner: 2,
        role: "tab",
        label: "Advanced",
        value: "advanced",
        features: if(tabs_disabled, do: [], else: ["click", "focus"]),
        order: 2
      ),
      InputDisplay.element(2, "ui_tab", {204, 10, 90, 32},
        owner: 2,
        role: "tab",
        label: "Shared",
        value: "shared",
        features: if(tabs_disabled, do: [], else: ["click", "focus"]),
        order: 3
      ),
      InputDisplay.element(2, "ui_tabs", {10, 10, 300, 32},
        id: "section",
        features: ["click"],
        order: 4
      ),
      InputDisplay.element(0, "ui_radio_option", {10, 60, 120, 24},
        owner: 3,
        role: "radio",
        label: "Free",
        value: "free",
        features: ["click"],
        order: 5
      ),
      InputDisplay.element(1, "ui_radio_option", {10, 92, 120, 24},
        owner: 3,
        role: "radio",
        label: "Pro",
        value: "pro",
        features: [],
        order: 6
      ),
      InputDisplay.element(2, "ui_radio_option", {10, 124, 120, 24},
        owner: 3,
        role: "radio",
        label: "Team",
        value: "team",
        features: ["click"],
        order: 7
      ),
      InputDisplay.element(3, "ui_radio_option", {10, 156, 120, 24},
        owner: 3,
        role: "radio",
        label: "Shared",
        value: "shared_plan",
        features: ["click"],
        order: 8
      ),
      InputDisplay.element(3, "ui_radio_group", {10, 60, 200, 140},
        id: "plan",
        label: "Plan",
        features: ["click"],
        order: 9
      ),
      InputDisplay.element(0, "ui_tab", {10, 220, 100, 32},
        owner: 4,
        role: "tab",
        label: "Overview",
        value: "overview",
        features: ["click", "focus"],
        order: 10
      ),
      InputDisplay.element(1, "ui_tab", {114, 220, 100, 32},
        owner: 4,
        role: "tab",
        label: "Shared",
        value: "other_shared",
        features: ["click", "focus"],
        order: 11
      ),
      InputDisplay.element(4, "ui_tabs", {10, 220, 240, 32},
        id: "other-tabs",
        features: ["click"],
        order: 12
      )
    ]

    {elements, extra}
  end

  defp simulate_options_input(%{kind: "up", button: "left", x: x, y: y}, state) do
    tabs_disabled =
      state.snapshots
      |> hd()
      |> Map.fetch!(:windows)
      |> hd()
      |> get_in([:root, :assigns, :tabs_disabled])

    event =
      cond do
        not tabs_disabled and in_rect?(x, y, {10, 10, 90, 32}) ->
          %{type: :change, window_id: 1, event: "section_changed", value: "general"}

        not tabs_disabled and in_rect?(x, y, {104, 10, 96, 32}) ->
          %{type: :change, window_id: 1, event: "section_changed", value: "advanced"}

        not tabs_disabled and in_rect?(x, y, {204, 10, 90, 32}) ->
          %{type: :change, window_id: 1, event: "section_changed", value: "shared"}

        in_rect?(x, y, {10, 60, 120, 24}) ->
          %{type: :change, window_id: 1, event: "plan_changed", value: "free"}

        in_rect?(x, y, {10, 124, 120, 24}) ->
          %{type: :change, window_id: 1, event: "plan_changed", value: "team"}

        in_rect?(x, y, {10, 156, 120, 24}) ->
          %{type: :change, window_id: 1, event: "plan_changed", value: "shared_plan"}

        in_rect?(x, y, {10, 220, 100, 32}) ->
          %{type: :change, window_id: 1, event: "other_changed", value: "overview"}

        in_rect?(x, y, {114, 220, 100, 32}) ->
          %{type: :change, window_id: 1, event: "other_changed", value: "other_shared"}

        true ->
          nil
      end

    if event,
      do: {:ok, %{state | events: [event | state.events], frame: state.frame + 1}},
      else: {:ok, state}
  end

  defp simulate_options_input(_input, state), do: {:ok, state}

  test "tabs and radio options support find, click, ambiguity, disabled checks, select_option, aria_snapshot, and tree" do
    runtime =
      start_runtime!(OptionsApp,
        display: InputDisplay,
        display_opts: [layout_fn: &options_layout/3, on_input: &simulate_options_input/2],
        poll_interval: 10
      )

    display = :sys.get_state(runtime).display

    # find/3 by role and name returns exact bounds, state, and parent owner.
    assert [
             %{
               role: "tab",
               name: "Advanced",
               tag: "ui_tab",
               value: "advanced",
               owner: 2,
               enabled: true,
               x: 104.0,
               y: 10.0,
               width: 96.0,
               height: 32.0
             }
           ] = Inspector.find(runtime, role: "tab", name: "Advanced")

    assert [%{role: "radio", name: "Pro", tag: "ui_radio_option", owner: 3, enabled: false}] =
             Inspector.find(runtime, role: "radio", name: "Pro")

    assert [%{role: "radio", name: "Free", checked: true, enabled: true} = free_radio] =
             Inspector.find(runtime, role: "radio", name: "Free")

    refute Map.has_key?(free_radio, :selected)

    # click/3 by name clicks the option's bounds and updates state.
    clicked_tab = Inspector.click(runtime, "Advanced")
    assert clicked_tab.point == [152.0, 26.0]
    assert clicked_tab.effect.assigns_changed == [:section]
    assert Inspector.assigns(runtime).section == "advanced"

    clicked_radio = Inspector.click(runtime, "Team")
    assert clicked_radio.point == [70.0, 136.0]
    assert clicked_radio.effect.assigns_changed == [:plan]
    assert Inspector.assigns(runtime).plan == "team"

    # Ambiguous selectors fail listing all matching tabs/radios; within: disambiguates.
    ambig =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, [role: "tab", name: "Shared"], timeout: 80)
      end

    assert ambig.message =~ "matches 2 elements"
    assert ambig.message =~ ~s(tab "Shared")

    assert %{effect: %{assigns_changed: [:other]}} =
             Inspector.click(runtime, role: "tab", name: "Shared", within: "other-tabs")

    assert Inspector.assigns(runtime).other == "other_shared"

    # Disabled radio option is reported as disabled and never clicked.
    before_count = length(InputDisplay.inputs(display))

    disabled_err =
      assert_raise ArgumentError, fn ->
        Inspector.click(runtime, "Pro", timeout: 80)
      end

    assert disabled_err.message =~ "enabled"
    assert disabled_err.message =~ ~s(radio "Pro" is disabled)
    assert length(InputDisplay.inputs(display)) == before_count

    # Disabled radio option also fails in select_option without clicking.
    assert_raise ArgumentError, ~r/option "Pro" \(pro\) is disabled/, fn ->
      Inspector.select_option(runtime, "plan", "Pro")
    end

    assert length(InputDisplay.inputs(display)) == before_count

    # select_option works for tabs and radio groups by label or value, and no-ops when already selected.
    assert %{value: "general", effect: %{assigns_changed: [:section]}} =
             Inspector.select_option(runtime, "section", "General")

    assert %{effect: %{verdict: "no action: already selected"}} =
             Inspector.select_option(runtime, "section", "general")

    assert %{value: "free", effect: %{assigns_changed: [:plan]}} =
             Inspector.select_option(runtime, "plan", "Free")

    # When the app refuses the selection, select_option fails naming what is selected instead.
    {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{refuse_section: true, refuse_plan: true}})

    tab_refused =
      assert_raise ArgumentError, fn ->
        Inspector.select_option(runtime, "section", "Advanced", timeout: 120)
      end

    assert tab_refused.message =~ ~s|"General" (general) is selected instead|

    radio_refused =
      assert_raise ArgumentError, fn ->
        Inspector.select_option(runtime, "plan", "Team", timeout: 120)
      end

    assert radio_refused.message =~ ~s|"Free" (free) is selected instead|

    # Disabling the tab bar marks every tab disabled and prevents clicking it.
    {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{tabs_disabled: true}})
    assert [%{enabled: false}] = Inspector.find(runtime, role: "tab", name: "Advanced")

    assert_raise ArgumentError, ~r/disabled/, fn ->
      Inspector.click(runtime, [role: "tab", name: "Advanced"], timeout: 80)
    end

    # aria_snapshot (outline and tree) shows each option once under its control, never as loose text.
    {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{tabs_disabled: false}})
    %{snapshot: outline} = Inspector.aria_snapshot(runtime)

    assert outline =~
             ~s(- tablist #section:\n  - tab "General" [selected]\n  - tab "Advanced"\n  - tab "Shared"\n)

    assert outline =~
             ~s(- radiogroup "Plan" #plan:\n  - radio "Free" [checked]\n  - radio "Pro" [disabled]\n  - radio "Team"\n  - radio "Shared"\n)

    refute outline =~ "- text: General"
    refute outline =~ "- text: Free"

    %{nodes: aria_nodes} = Inspector.aria_snapshot(runtime, format: :tree)
    section_aria = Enum.find(aria_nodes, &(&1[:id] == "section"))
    plan_aria = Enum.find(aria_nodes, &(&1[:id] == "plan"))
    refute Map.has_key?(section_aria, :options)
    refute Map.has_key?(plan_aria, :options)
    assert Enum.map(section_aria.children, & &1.name) == ["General", "Advanced", "Shared"]
    assert Enum.map(plan_aria.children, & &1.name) == ["Free", "Pro", "Team", "Shared"]

    # tree/2 shows each option once under its control, with no loose text nodes.
    tree = Inspector.tree(runtime)
    section_tree = Enum.find(tree.children, &(&1[:id] == "section"))
    plan_tree = Enum.find(tree.children, &(&1[:id] == "plan"))

    assert Enum.map(section_tree.children, &{&1.tag, &1.name, &1[:selected]}) == [
             {:ui_tab, "General", true},
             {:ui_tab, "Advanced", nil},
             {:ui_tab, "Shared", nil}
           ]

    assert Enum.map(
             plan_tree.children,
             &{&1.tag, &1.name, &1[:checked], &1[:selected], &1.enabled}
           ) ==
             [
               {:ui_radio_option, "Free", true, nil, true},
               {:ui_radio_option, "Pro", false, nil, false},
               {:ui_radio_option, "Team", false, nil, true},
               {:ui_radio_option, "Shared", false, nil, true}
             ]
  end

  test "Inspector.at and click hit name the option over a tab or radio, and the group between options" do
    runtime =
      start_runtime!(OptionsApp,
        display: InputDisplay,
        display_opts: [layout_fn: &options_layout/3, on_input: &simulate_options_input/2],
        poll_interval: 10
      )

    # Over the "Advanced" tab ({104, 10, 96, 32}): option is on top of ui_tabs#section.
    tab_at = Inspector.at(runtime, {152, 26})

    assert [%{tag: "ui_tab", label: "Advanced"}, %{id: "section", tag: "ui_tabs"} | _] =
             tab_at.stack

    assert tab_at.top =~ "ui_tab #"
    assert tab_at.handlers["click"] == tab_at.top

    clicked_tab = Inspector.click(runtime, "Advanced")
    assert clicked_tab.hit.top == tab_at.top
    assert clicked_tab.hit.handlers["click"] == tab_at.top
    assert [%{tag: "ui_tab", label: "Advanced"} | _] = clicked_tab.hit.stack

    # Between the "General" ({10..100}) and "Advanced" ({104..200}) tabs: group is on top.
    tab_gap = Inspector.at(runtime, {102, 26})
    assert [%{id: "section", tag: "ui_tabs"} | _] = tab_gap.stack
    assert tab_gap.top == "section"
    assert tab_gap.handlers["click"] == "section"

    # Over the "Team" radio option ({10, 124, 120, 24}): option is on top of ui_radio_group#plan.
    radio_at = Inspector.at(runtime, {70, 136})

    assert [%{tag: "ui_radio_option", label: "Team"}, %{id: "plan", tag: "ui_radio_group"} | _] =
             radio_at.stack

    assert radio_at.top =~ "ui_radio_option #"
    assert radio_at.handlers["click"] == radio_at.top

    clicked_radio = Inspector.click(runtime, "Team")
    assert clicked_radio.hit.top == radio_at.top
    assert clicked_radio.hit.handlers["click"] == radio_at.top
    assert [%{tag: "ui_radio_option", label: "Team"} | _] = clicked_radio.hit.stack

    # Between the "Free" ({60..84}) and "Pro" ({92..116}) radios: group is on top.
    radio_gap = Inspector.at(runtime, {70, 88})
    assert [%{id: "plan", tag: "ui_radio_group"} | _] = radio_gap.stack
    assert radio_gap.top == "plan"
    assert radio_gap.handlers["click"] == "plan"
  end

  test "determinate progress bars expose their value and indeterminate ones omit it" do
    tree = %{
      type: :div,
      attrs: %{id: "root"},
      children: [
        %{
          type: :ui_progress,
          attrs: %{id: "upload", label: "Upload", value: 60, max: 100, indeterminate: false},
          children: []
        },
        %{
          type: :ui_progress,
          attrs: %{id: "loading", label: "Loading", value: 0, max: 100, indeterminate: true},
          children: []
        }
      ]
    }

    layout = %{
      frame: 1,
      width: 300.0,
      height: 120.0,
      elements: [
        InputDisplay.element(0, "div", {0, 0, 300, 120}, id: "root", order: 0),
        InputDisplay.element(1, "ui_progress", {10, 10, 200, 20},
          id: "upload",
          label: "Upload",
          order: 1
        ),
        InputDisplay.element(2, "ui_progress", {10, 40, 200, 20},
          id: "loading",
          label: "Loading",
          order: 2
        )
      ]
    }

    model = GPUI.Inspector.Model.build(layout, tree)

    upload = Enum.find(model.elements, &(&1.id == "upload"))
    loading = Enum.find(model.elements, &(&1.id == "loading"))
    assert upload.role == "progressbar"
    assert upload.value == 60
    assert loading.role == "progressbar"
    assert loading.value == nil

    outline = model |> GPUI.Inspector.Model.aria(0) |> GPUI.Inspector.Model.outline()
    assert outline =~ ~s(- progressbar "Upload" #upload: 60\n)
    assert outline =~ ~s(- progressbar "Loading" #loading\n)
    refute outline =~ ~s(- progressbar "Loading" #loading: 0)
  end
end
