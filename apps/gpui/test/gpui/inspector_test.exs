defmodule GPUI.InspectorTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector
  alias GPUI.Runtime

  # In-memory display that pairs each synchronized snapshot with configurable laid-out
  # elements, without starting the native renderer.
  defmodule LayoutDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          events: [],
          snapshots: [],
          layout_fn: Keyword.fetch!(opts, :layout_fn),
          width: Keyword.get(opts, :width, 400.0),
          height: Keyword.get(opts, :height, 300.0),
          frame: 0
        }
      end)
    end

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
      Agent.get(display, fn state ->
        case Enum.find(hd(state.snapshots).windows, &(&1.id == window_id)) do
          nil ->
            {:error, :window_not_found}

          window ->
            {:ok,
             %{
               window_id: window_id,
               frame: max(state.frame, 1),
               newly_enabled: false,
               width: state.width,
               height: state.height,
               elements: state.layout_fn.(window)
             }}
        end
      end)
    end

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

  defmodule AppView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="root" class="flex flex-col">
        <div id="banner"><text>{assigns.status}</text></div>
        <div id="drop-zone" phx-click="open_zone">
          <button id="save-btn" phx-click="save" accessibility_label="Save draft"><text>Save</text></button>
          <button id="cancel-btn" phx-click="cancel" accessibility_disabled={assigns.cancel_disabled}><text>Cancel</text></button>
        </div>
        <text_input id="title-input" value={assigns.title} placeholder="Document title" />
        <div id="clipped-box" phx-click="hidden_click"><text>Offscreen</text></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("save", _params, assigns) do
      {:noreply, %{assigns | status: "Saved", saved_count: assigns.saved_count + 1}}
    end

    def handle_event(_event, _params, assigns), do: {:noreply, assigns}

    @impl GPUI.View
    def handle_info({:set, patch}, assigns) do
      {:noreply, Map.merge(assigns, patch)}
    end
  end

  defmodule TestApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      initial =
        Map.merge(
          %{
            status: "Draft changes saved as a new version",
            title: "Invoice 7",
            cancel_disabled: true,
            saved_count: 0,
            tags: MapSet.new([{:team, "core"}, {:env, "prod"}]),
            updated_at: ~U[2026-12-24 12:00:00Z]
          },
          Map.new(args)
        )

      {:ok,
       [
         window "Editor" do
           size(400, 300)
           root(AppView, initial)
         end
       ]}
    end
  end

  # Pre-order indices for AppView (Session.Support wraps the root in :viewport at 0):
  # 0: viewport
  # 1: div#root
  # 2: div#banner
  # 3: text (status)
  # 4: div#drop-zone
  # 5: button#save-btn
  # 6: text ("Save")
  # 7: button#cancel-btn
  # 8: text ("Cancel")
  # 9: text_input#title-input
  # 10: div#clipped-box
  # 11: text ("Offscreen")
  defp app_layout(window) do
    status = window.root.assigns.status
    title = window.root.assigns.title

    [
      LayoutDisplay.element(1, "div", {0, 0, 400, 300}, id: "root", order: 0),
      LayoutDisplay.element(2, "div", {0, 0, 400, 30}, id: "banner", order: 1),
      LayoutDisplay.element(3, "text", {8, 6, 200, 18},
        text: status,
        truncated: status == "Very long truncated status",
        order: 2
      ),
      LayoutDisplay.element(4, "div", {10, 40, 260, 100},
        id: "drop-zone",
        features: ["click", "file_drop", "scroll"],
        order: 3
      ),
      LayoutDisplay.element(5, "button", {20, 50, 90, 32},
        id: "save-btn",
        features: ["click", "focus"],
        order: 4
      ),
      LayoutDisplay.element(6, "text", {30, 58, 40, 16}, text: "Save", order: 5),
      LayoutDisplay.element(7, "button", {120, 50, 90, 32},
        id: "cancel-btn",
        features: ["click", "focus"],
        order: 6
      ),
      LayoutDisplay.element(8, "text", {130, 58, 50, 16}, text: "Cancel", order: 7),
      LayoutDisplay.element(9, "text_input", {10, 150, 240, 32},
        id: "title-input",
        features: ["focus"],
        focused: true,
        value: title,
        order: 8
      ),
      LayoutDisplay.element(10, "div", {10, 200, 100, 30},
        id: "clipped-box",
        features: ["click"],
        clip: [0.0, 0.0, 400.0, 190.0],
        order: 9
      ),
      LayoutDisplay.element(11, "text", {15, 205, 80, 18},
        text: "Offscreen",
        clip: [0.0, 0.0, 400.0, 190.0],
        order: 10
      )
    ]
  end

  defp start_layout_runtime!(args \\ %{}, layout_fn \\ &app_layout/1) do
    start_runtime!(TestApp,
      args: args,
      display: LayoutDisplay,
      display_opts: [layout_fn: layout_fn]
    )
  end

  test "runtimes/0, windows/1, assigns/2 and events/2 inspect the running app" do
    runtime = start_layout_runtime!()

    assert runtime in Inspector.runtimes()
    assert [%{id: 1, title: "Editor", size: [400, 300]}] = Inspector.windows(runtime)
    assert %{title: "Invoice 7", saved_count: 0} = Inspector.assigns(runtime)
    assert Inspector.events(runtime) == []

    assert {:ok, _handled, _snapshot} =
             Runtime.dispatch_event(runtime, %{type: :click, window_id: 1, event: "save"})

    assert [%{type: :click, event: "save"}] = Inspector.events(runtime)
    assert Inspector.events(runtime, 1) == [%{type: :click, window_id: 1, event: "save"}]
    assert %{status: "Saved", saved_count: 1} = Inspector.assigns(runtime)
  end

  test "at/3 reports the topmost element at a point, per-feature handlers, and respects clips" do
    runtime = start_layout_runtime!()

    # Inside save-btn's "Save" text (which sits inside save-btn, inside drop-zone).
    hit = Inspector.at(runtime, {40, 62})

    assert hit.point == [40, 62]
    assert hit.top == ~s(text "Save")

    assert hit.handlers == %{
             "click" => "save-btn",
             "focus" => "save-btn",
             "file_drop" => "drop-zone",
             "scroll" => "drop-zone"
           }

    assert Enum.map(hit.stack, &(&1[:id] || &1[:text])) == [
             "Save",
             "save-btn",
             "drop-zone",
             "root"
           ]

    # Inside clipped-box's rectangle (y=210), but outside its clip (y < 190): only root hits.
    clipped = Inspector.at(runtime, {30, 210})
    assert clipped.top == "root"
    assert clipped.handlers == %{}
  end

  test "layout/2 and find/3 prioritize exact id, then exact label/name/text, then substring" do
    runtime = start_layout_runtime!()

    layout = Inspector.layout(runtime)
    assert layout.window_id == 1
    assert layout.width == 400.0
    assert layout.height == 300.0
    assert Enum.any?(layout.elements, &(&1[:id] == "title-input" and &1[:focused] == true))

    # Exact id beats substring matches in label/text.
    matches = Inspector.find(runtime, "save-btn")
    assert [%{id: "save-btn", role: "button", name: "Save draft", visible: true}] = matches

    # "Save" matches exact text run first, then substring matches in paint order.
    save_matches = Inspector.find(runtime, "Save")

    assert [
             %{tag: "text", text: "Save"},
             %{tag: "text", text: "Draft changes saved as a new version"},
             %{id: "drop-zone"},
             %{id: "save-btn"}
           ] = save_matches

    # `#id` matches by id.
    assert [%{id: "cancel-btn", enabled: false}] = Inspector.find(runtime, "#cancel-btn")

    # Selectors filter by role, within, exact, regex and nth.
    assert [%{id: "cancel-btn"}] =
             Inspector.find(runtime, %{role: "button", within: "drop-zone", nth: -1})

    assert [%{id: "title-input", editable: true, value: "Invoice 7"}] =
             Inspector.find(runtime, role: "textbox", name: ~r/title/i)
  end

  test "aria_snapshot/2 outlines visible roles, states, truncation, and supports within: and format: :tree" do
    runtime = start_layout_runtime!(%{status: "Very long truncated status"})

    %{snapshot: outline} = Inspector.aria_snapshot(runtime)

    assert outline ==
             """
             - text [truncated]: Very long truncated status
             - button "Save Cancel" #drop-zone:
               - button "Save draft" #save-btn
               - button "Cancel" #cancel-btn [disabled]
             - textbox "Document title" #title-input [focused]: Invoice 7
             """

    refute outline =~ "Offscreen"

    %{snapshot: scoped} = Inspector.aria_snapshot(runtime, within: "drop-zone")
    assert scoped =~ ~s(- button "Save draft" #save-btn)
    refute scoped =~ "title-input"

    %{nodes: nodes} = Inspector.aria_snapshot(runtime, format: :tree)
    assert Enum.any?(nodes, &(&1[:id] == "title-input" and &1[:value] == "Invoice 7"))
  end

  test "wait_for/3 waits for appearance and disappearance, notes substring matches, and names timeout" do
    runtime = start_layout_runtime!()

    # Substring-only match carries a note recommending exact selector.
    found = Inspector.wait_for(runtime, "Saved")
    assert length(found.found) >= 1
    assert found.note =~ ~s(%{text: "Saved", exact: true})

    # Appears asynchronously after a delayed view update.
    Task.start(fn ->
      Process.sleep(30)
      {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{status: "Published"}})
    end)

    assert %{found: [%{text: "Published"}]} =
             Inspector.wait_for(runtime, %{text: "Published", exact: true}, timeout: 1_000)

    # Disappears asynchronously.
    Task.start(fn ->
      Process.sleep(30)
      {:ok, _} = Runtime.send_view(runtime, 1, {:set, %{status: "Archived"}})
    end)

    assert %{gone: true} =
             Inspector.wait_for(runtime, %{text: "Published", exact: true},
               gone: true,
               timeout: 1_000
             )

    # Timeout error names the query and direction.
    error =
      assert_raise ArgumentError, fn ->
        Inspector.wait_for(runtime, %{test_id: "never-appears"}, timeout: 80)
      end

    assert error.message =~ "timed out waiting for"
    assert error.message =~ "never-appears"
    assert error.message =~ "to appear"
  end

  test "expect/4 checks element states, text exactness, counts, assigns, and gives clear timeout messages" do
    runtime = start_layout_runtime!()

    # Non-exact text passes on substring with a note.
    partial = Inspector.expect(runtime, "banner", text: "Saved")
    assert partial.pass == true
    assert partial.note =~ "exact: true"

    # Exact text fails cleanly with last observed text.
    exact_err =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "banner", [text: "Saved", exact: true], timeout: 80)
      end

    assert exact_err.message =~ ~s(expect "banner" text "Saved" failed after 80ms)
    assert exact_err.message =~ ~s(observed "Draft changes saved as a new version")

    # Value, visibility, disabled, focused, count.
    assert %{pass: true} = Inspector.expect(runtime, "title-input", value: "Invoice 7")
    assert %{pass: true} = Inspector.expect(runtime, "title-input", focused: true)
    assert %{pass: true} = Inspector.expect(runtime, "cancel-btn", disabled: true)
    assert %{pass: true} = Inspector.expect(runtime, "clipped-box", hidden: true)
    assert %{pass: true} = Inspector.expect(runtime, "does-not-exist", hidden: true)

    assert %{pass: true} =
             Inspector.expect(runtime, %{role: "button", within: "drop-zone"}, count: 2)

    # Assigns: MapSet in any order with tuples, ISO 8601 DateTime, nested paths.
    assert %{pass: true} =
             Inspector.expect(runtime, nil,
               assigns: :tags,
               equals: [["env", "prod"], ["team", "core"]]
             )

    assert %{pass: true} =
             Inspector.expect(runtime, nil,
               assigns: :updated_at,
               equals: "2026-12-24T12:00:00Z"
             )

    # Ambiguous target fails with the list of matches.
    ambiguous_err =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, %{role: "button", within: "drop-zone"}, [enabled: true],
          timeout: 80
        )
      end

    assert ambiguous_err.message =~ "matches 2 elements"
    assert ambiguous_err.message =~ "add nth:, within: or a more exact selector"
  end

  test "a display without layout raises a clear error on layout reads while tree/2 still works" do
    runtime = start_runtime!(TestApp)

    assert [%{id: 1, title: "Editor"}] = Inspector.windows(runtime)
    assert %{title: "Invoice 7"} = Inspector.assigns(runtime)

    tree = Inspector.tree(runtime)
    assert tree.tag == :div
    assert tree.id == "root"
    assert Enum.any?(tree.children, &(&1[:id] == "drop-zone"))

    for call <- [
          fn -> Inspector.layout(runtime) end,
          fn -> Inspector.find(runtime, "save-btn") end,
          fn -> Inspector.at(runtime, {10, 10}) end,
          fn -> Inspector.aria_snapshot(runtime) end,
          fn -> Inspector.wait_for(runtime, "save-btn", timeout: 50) end,
          fn -> Inspector.expect(runtime, "save-btn", [visible: true], timeout: 50) end
        ] do
      assert_raise ArgumentError, ~r/no layout to inspect/, call
    end
  end

  # Nested components, dialogs (reporting absolute tree positions natively), masked inputs,
  # and open select options.
  defmodule DialogAndControlsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      el(:div, [id: "page"], [
        el(
          :ui_select,
          [
            id: "lang",
            label: "Language",
            value: assigns.lang,
            options: [
              %{label: "Elixir", value: "ex"},
              %{label: "Rust", value: "rs"}
            ]
          ],
          []
        ),
        el(:ui_dialog, [id: "confirm", title: "Delete file?", open: assigns.dialog_open], [
          el(:ui_dialog_trigger, [], [
            el(:ui_button, [id: "open-dlg", label: "Delete"], [])
          ]),
          el(:ui_dialog_content, [], [
            el(:text, [id: "dlg-msg"], ["Are you sure?"]),
            el(:ui_button, [id: "dlg-ok", label: "Confirm", selected: true], [])
          ])
        ]),
        el(
          :div,
          [
            id: "section",
            "phx-click": "toggle_details",
            accessibility_role: "button",
            accessibility_label: "Details",
            accessibility_expanded: assigns.expanded
          ],
          []
        ),
        el(
          :ui_input,
          [
            id: "secret-pw",
            label: "Password",
            masked: true,
            value: assigns.password
          ],
          []
        )
      ])
    end

    defp el(type, attrs, children),
      do: %GPUI.Element{type: type, attrs: attrs, children: children}
  end

  defmodule DialogApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      {:ok,
       [
         window "Controls" do
           size(400, 300)

           root(
             DialogAndControlsView,
             Map.merge(
               %{lang: "ex", dialog_open: true, expanded: true, password: "hunter2"},
               Map.new(args)
             )
           )
         end
       ]}
    end
  end

  # Pre-order indices for DialogAndControlsView (:viewport is 0):
  # 0: viewport
  # 1: div#page
  # 2: ui_select#lang
  # 3: ui_dialog#confirm
  # 4: ui_dialog_trigger
  # 5: ui_button#open-dlg
  # 6: ui_dialog_content
  # 7: text#dlg-msg
  # 8: ui_button#dlg-ok
  # 9: div#section
  # 10: ui_input#secret-pw
  defp dialog_layout(window) do
    open? = window.root.assigns.dialog_open

    base = [
      LayoutDisplay.element(1, "div", {0, 0, 400, 300}, id: "page", order: 0),
      LayoutDisplay.element(2, "ui_select", {10, 10, 150, 32},
        id: "lang",
        features: ["click", "focus"],
        label: "Language",
        order: 1
      ),
      # Open select options drawn outside the tree with owner = 2 (ui_select).
      LayoutDisplay.element(0, "ui_select_option", {10, 44, 150, 28},
        owner: 2,
        role: "option",
        label: "Elixir",
        value: "ex",
        features: ["click"],
        order: 2
      ),
      LayoutDisplay.element(1, "ui_select_option", {10, 72, 150, 28},
        owner: 2,
        role: "option",
        label: "Rust",
        value: "rs",
        features: ["click"],
        order: 3
      ),
      LayoutDisplay.element(5, "ui_button", {10, 110, 90, 32},
        id: "open-dlg",
        features: ["click", "focus"],
        label: "Delete",
        order: 4
      ),
      LayoutDisplay.element(9, "div", {10, 160, 120, 28},
        id: "section",
        features: ["click"],
        order: 5
      ),
      LayoutDisplay.element(10, "ui_input", {10, 200, 180, 32},
        id: "secret-pw",
        features: ["focus"],
        label: "Password",
        order: 6
      )
    ]

    dialog_elements =
      if open? do
        [
          LayoutDisplay.element(3, "ui_dialog", {60, 40, 280, 160},
            id: "confirm",
            role: "dialog",
            label: "Delete file?",
            order: 7
          ),
          LayoutDisplay.element(6, "div", {70, 80, 260, 110}, order: 8),
          LayoutDisplay.element(7, "text", {70, 85, 200, 20},
            text: "Are you sure?",
            order: 9
          ),
          LayoutDisplay.element(8, "ui_button", {180, 140, 90, 32},
            id: "dlg-ok",
            features: ["click", "focus"],
            label: "Confirm",
            order: 10
          )
        ]
      else
        []
      end

    base ++ dialog_elements
  end

  test "tree/2, aria_snapshot/2 and expect/4 handle nested components, open dialogs, and select options" do
    runtime =
      start_runtime!(DialogApp,
        display: LayoutDisplay,
        display_opts: [layout_fn: &dialog_layout/1]
      )

    # Dialog elements report their absolute tree positions natively and join onto
    # ui_dialog_content's children in tree/2.
    tree = Inspector.tree(runtime)
    dialog_node = Enum.find(tree.children, &(&1[:id] == "confirm"))
    assert dialog_node.tag == :ui_dialog
    assert dialog_node.bounds == %{x: 60.0, y: 40.0, width: 280.0, height: 160.0}

    confirm_btn =
      dialog_node.children
      |> Enum.find(&(&1[:id] == "dlg-ok"))

    assert confirm_btn.bounds == %{x: 180.0, y: 140.0, width: 90.0, height: 32.0}
    assert confirm_btn.selected == true

    # In aria_snapshot/2, the dialog's trigger stays outside the modal dialog node and its
    # content is nested inside the dialog [modal].
    %{snapshot: outline} = Inspector.aria_snapshot(runtime)

    assert outline =~ ~s(- button "Delete" #open-dlg)
    assert outline =~ ~s(- dialog "Delete file?" #confirm [modal]:)
    assert outline =~ ~s(  - text: Are you sure?)
    assert outline =~ ~s(  - button "Confirm" #dlg-ok [selected])
    assert outline =~ ~s(- button "Details" #section [expanded])

    # Select options recorded via owner appear as option children with selected state, and
    # format: :tree exposes the select's options list too.
    assert outline =~ ~s(- option "Elixir" [selected])
    assert outline =~ ~s(- option "Rust")

    %{nodes: nodes} = Inspector.aria_snapshot(runtime, format: :tree)
    select_node = Enum.find(nodes, &(&1[:id] == "lang"))

    assert select_node.options == [
             %{label: "Elixir", value: "ex"},
             %{label: "Rust", value: "rs"}
           ]

    # selected and expanded assertions on components.
    assert %{pass: true} = Inspector.expect(runtime, "dlg-ok", selected: true)
    assert %{pass: true} = Inspector.expect(runtime, "open-dlg", selected: false)
    assert %{pass: true} = Inspector.expect(runtime, "section", expanded: true)
    assert %{pass: true} = Inspector.expect(runtime, "open-dlg", expanded: false)
  end

  test "masked input never exposes its value in any public read or failing expect" do
    runtime =
      start_runtime!(DialogApp,
        display: LayoutDisplay,
        display_opts: [layout_fn: &dialog_layout/1]
      )

    # layout/2
    layout_pw = Enum.find(Inspector.layout(runtime).elements, &(&1[:id] == "secret-pw"))
    assert layout_pw.role == "textbox"
    assert layout_pw.name == "Password"
    refute Map.has_key?(layout_pw, :value)

    # find/3
    assert [found_pw] = Inspector.find(runtime, "secret-pw")
    refute Map.has_key?(found_pw, :value)
    assert Inspector.find(runtime, "hunter2") == []

    # tree/2 (default and all: true)
    tree = Inspector.tree(runtime)
    tree_pw = Enum.find(tree.children, &(&1[:id] == "secret-pw"))
    assert tree_pw.tag == :ui_input
    refute Map.has_key?(tree_pw, :value)
    refute inspect(tree) =~ "hunter2"
    refute inspect(Inspector.tree(runtime, all: true)) =~ "hunter2"

    # aria_snapshot/2 (outline and format: :tree)
    %{snapshot: outline} = Inspector.aria_snapshot(runtime)
    assert outline =~ ~s(- textbox "Password" #secret-pw\n)
    refute outline =~ "hunter2"

    %{nodes: nodes} = Inspector.aria_snapshot(runtime, format: :tree)
    aria_pw = Enum.find(nodes, &(&1[:id] == "secret-pw"))
    assert aria_pw.role == "textbox"
    refute Map.has_key?(aria_pw, :value)

    # expect/4: passes on value: nil and never leaks the secret when failing
    assert %{pass: true, observed: nil} = Inspector.expect(runtime, "secret-pw", value: nil)

    err =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "secret-pw", [value: "wrong-guess"], timeout: 60)
      end

    assert err.message =~ "observed nil"
    refute err.message =~ "hunter2"

    # tree/2 on a display without layout also never exposes the masked value.
    no_layout_runtime = start_runtime!(DialogApp)
    refute inspect(Inspector.tree(no_layout_runtime, all: true)) =~ "hunter2"
  end

  defmodule CrashingView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns), do: %GPUI.Element{type: :div, attrs: [], children: []}

    @impl GPUI.View
    def handle_event("changed", %{value: ""}, assigns), do: {:noreply, assigns}
  end

  defmodule CrashingApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Crashing", do: root(CrashingView))]}
  end

  @tag :capture_log
  test "events/2 leaves a masked input's text out of the error its event failed with" do
    runtime = start_runtime!(CrashingApp)

    for event <- [%{value: "hunter2", masked: true}, %{value: "Invoice 8"}] do
      assert {:ok, _handled, _snapshot} =
               Runtime.dispatch_event(
                 runtime,
                 Map.merge(event, %{type: :change, window_id: 1, event: "changed"})
               )
    end

    assert [masked, plain] = events = Inspector.events(runtime)
    assert masked.error == "[masked]"
    assert {:callback_failed, CrashingView, :handle_event, _reason, _stacktrace} = plain.error
    assert inspect(plain.error) =~ "Invoice 8"
    refute inspect(events) =~ "hunter2"
  end

  test "events/2 redacts masked input events while Runtime.events/1 and unmarked events stay unchanged" do
    runtime = start_layout_runtime!()

    assert {:ok, _handled, _snapshot} =
             Runtime.dispatch_event(runtime, %{
               type: :change,
               window_id: 1,
               event: "pw_changed",
               value: "hunter2",
               masked: true
             })

    assert {:ok, _handled, _snapshot} =
             Runtime.dispatch_event(runtime, %{
               type: :submit,
               window_id: 1,
               event: "pw_submitted",
               value: "hunter2",
               masked: true
             })

    assert {:ok, _handled, _snapshot} =
             Runtime.dispatch_event(runtime, %{
               type: :change,
               window_id: 1,
               event: "title_changed",
               value: "Invoice 8"
             })

    # Runtime.events/1 preserves the real event values for the application.
    assert [
             %{type: :change, event: "pw_changed", value: "hunter2", masked: true},
             %{type: :submit, event: "pw_submitted", value: "hunter2", masked: true},
             %{type: :change, event: "title_changed", value: "Invoice 8"}
           ] = Runtime.events(runtime)

    # Inspector.events/2 redacts marked events to "[masked]" and leaves unmarked ones alone.
    inspector_events = Inspector.events(runtime)

    assert [
             %{type: :change, event: "pw_changed", value: "[masked]", masked: true},
             %{type: :submit, event: "pw_submitted", value: "[masked]", masked: true},
             %{type: :change, event: "title_changed", value: "Invoice 8"}
           ] = inspector_events

    refute inspect(inspector_events) =~ "hunter2"
  end
end
