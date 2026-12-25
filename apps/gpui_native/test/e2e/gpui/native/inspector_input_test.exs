defmodule GPUI.Native.InspectorInputE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 90_000

  setup context do
    Desktop.setup(context, [])
  end

  defmodule ControlsView do
    use GPUI.View

    alias GPUI.UI
    alias GPUI.UI.Overlay

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="controls-page" class="flex flex-col items-start w-full h-full p-4 gap-3 bg-slate-900 text-white">
        <div class="flex items-center gap-3">
          <UI.button id="inc-btn" label="Increment" phx-click="increment" />
          <Overlay.tooltip id="help-tip" delay={50}>
            <:trigger>
              <UI.button id="help-btn" label="Help" phx-click="help_clicked" />
            </:trigger>
            <:content>Quick help</:content>
          </Overlay.tooltip>
          <text id="count-text">Count: {assigns.count}</text>
          <text id="shortcut-text">Shortcuts: {assigns.shortcuts}</text>
        </div>

        <UI.input
          id="title-input"
          label="Title"
          value={assigns.title}
          phx-change="title_changed"
        />

        <UI.input
          id="password-input"
          label="Password"
          value={assigns.password}
          masked={true}
          phx-change="pw_changed"
          phx-submit="pw_submit"
        />
        <text id="auth-status">{assigns.auth_status}</text>

        <div class="flex items-center gap-4">
          <UI.checkbox
            id="agree-box"
            label="Agree"
            checked={assigns.agree}
            phx-change="agree_changed"
          />
          <div class="w-[200px]">
            <UI.select
              id="lang-select"
              label="Language"
              value={assigns.lang}
              options={[{"Rust", "rust"}, {"Elixir", "elixir"}, {"Zig", "zig"}]}
              phx-change="lang_changed"
            />
          </div>
        </div>

        <div class="w-[240px]">
          <UI.slider
            id="volume-slider"
            label="Volume"
            value={assigns.volume}
            min={0}
            max={100}
            step={1}
            phx-change="volume_changed"
          />
        </div>
        <div class="flex items-center gap-4">
          <div id="drag-from" class="w-[80px] h-[28px] bg-slate-700"><text>From</text></div>
          <div id="drag-to" class="w-[80px] h-[28px] bg-slate-700"><text>To</text></div>
        </div>
        <text_input
          id="shift-probe"
          class="w-[240px] h-[36px]"
          value={assigns.probe}
          phx-change="probe_changed"
        />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("increment", _params, assigns),
      do: {:noreply, %{assigns | count: assigns.count + 1}}

    def handle_event("shortcut_inc", _params, assigns),
      do: {:noreply, %{assigns | shortcuts: assigns.shortcuts + 1}}

    def handle_event("help_clicked", _params, assigns),
      do: {:noreply, %{assigns | help_clicks: assigns.help_clicks + 1}}

    def handle_event("title_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | title: value}}

    def handle_event("probe_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | probe: value}}

    def handle_event("pw_changed", %{value: value} = params, assigns) do
      if assigns.notify, do: send(assigns.notify, {:pw_changed, params})
      {:noreply, %{assigns | password: value}}
    end

    def handle_event("pw_submit", %{value: value} = params, assigns) do
      if assigns.notify, do: send(assigns.notify, {:pw_submit, params})
      status = if value == "hunter2", do: "Signed in", else: "Denied"
      {:noreply, %{assigns | auth_status: status}}
    end

    def handle_event("agree_changed", %{value: checked}, assigns),
      do: {:noreply, %{assigns | agree: checked}}

    def handle_event("lang_changed", %{value: lang}, assigns),
      do: {:noreply, %{assigns | lang: lang}}

    def handle_event("volume_changed", %{value: volume}, assigns),
      do: {:noreply, %{assigns | volume: volume}}
  end

  defmodule ControlsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      title = "GPUI Inspector Input E2E #{System.unique_integer([:positive])}"

      {:ok,
       [
         window title do
           size(520, 460)
           shortcut("shortcut_inc", "primary-i")

           root(ControlsView,
             count: 0,
             shortcuts: 0,
             help_clicks: 0,
             title: "Start",
             probe: "abcdef",
             password: "",
             auth_status: "Signed out",
             agree: false,
             lang: "rust",
             volume: 10,
             notify: args[:notify]
           )
         end
       ]}
    end
  end

  defmodule TreeAndListView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex gap-4 w-full h-full p-4 bg-slate-900 text-white">
        <UI.tree
          id="nav-tree"
          label="Navigation"
          selected={assigns.selected}
          item_height={36}
          total_count={2}
          offset={0}
          phx-change="tree_selected"
          phx-toggle="tree_toggled"
          class="w-[180px] h-[240px]"
        >
          <UI.tree_item id="folder" level={1} branch={true} expanded={assigns.expanded}>
            <div class="flex items-center h-[36px] px-2"><text>Folder</text></div>
          </UI.tree_item>
          <UI.tree_item id="readme" level={1} branch={false} expanded={false}>
            <div class="flex items-center h-[36px] px-2"><text>Readme</text></div>
          </UI.tree_item>
        </UI.tree>

        <UI.virtual_list id="rows" label="Rows" item_height={32} class="w-[220px] h-[240px]">
          {Enum.map(1..120, &row/1)}
        </UI.virtual_list>
      </div>
      """
    end

    defp row(n) do
      assigns = %{n: n}

      ~GPUI"""
      <UI.virtual_list_item id={"row-#{assigns.n}"}>
        <div class="flex items-center h-[32px] px-2"><text>Row {assigns.n}</text></div>
      </UI.virtual_list_item>
      """
    end

    @impl GPUI.View
    def handle_event("tree_selected", %{value: id}, assigns),
      do: {:noreply, %{assigns | selected: id}}

    def handle_event("tree_toggled", %{value: "folder"}, assigns),
      do: {:noreply, %{assigns | expanded: not assigns.expanded}}
  end

  defmodule TreeAndListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      title = "GPUI Inspector Lists Input E2E #{System.unique_integer([:positive])}"

      {:ok,
       [
         window title do
           size(460, 300)
           root(TreeAndListView, selected: nil, expanded: false)
         end
       ]}
    end
  end

  defmodule TabsAndRadiosView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="options-page" class="flex flex-col items-start w-full h-full p-4 gap-4 bg-slate-900 text-white">
        <UI.tabs
          id="section"
          value={assigns.section}
          options={[{"General", "general"}, {"Advanced", "advanced"}, {"Billing", "billing"}]}
          phx-change="section_changed"
        />

        <UI.radio_group
          id="plan-vertical"
          label="Vertical plan"
          orientation="vertical"
          value={assigns.vertical_plan}
          options={[
            %{label: "Free", value: "free"},
            %{label: "Pro", value: "pro", disabled: true},
            %{label: "Team", value: "team"}
          ]}
          phx-change="vertical_changed"
        />

        <UI.radio_group
          id="plan-horizontal"
          label="Horizontal plan"
          orientation="horizontal"
          value={assigns.horizontal_plan}
          options={[
            %{label: "Monthly", value: "monthly"},
            %{label: "Quarterly", value: "quarterly", disabled: true},
            %{label: "Yearly", value: "yearly"}
          ]}
          phx-change="horizontal_changed"
        />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("section_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | section: value}}

    def handle_event("vertical_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | vertical_plan: value}}

    def handle_event("horizontal_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | horizontal_plan: value}}
  end

  defmodule TabsAndRadiosApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      title = "GPUI Inspector Options E2E #{System.unique_integer([:positive])}"

      {:ok,
       [
         window title do
           size(480, 340)

           root(TabsAndRadiosView,
             section: "general",
             vertical_plan: "free",
             horizontal_plan: "monthly"
           )
         end
       ]}
    end
  end

  defp start_controls!(desktop, args \\ []) do
    runtime = start_runtime!(desktop, app: ControlsApp, args: args)
    assert %{elements: [_ | _]} = Inspector.layout(runtime)
    runtime
  end

  test "click and right click", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    right = Inspector.click(runtime, "inc-btn", button: "right")
    assert right.events == []
    assert Inspector.assigns(runtime).count == 0

    left = Inspector.click(runtime, "inc-btn")
    assert left.effect.verdict == "changed state"
    assert left.effect.assigns_changed == [:count]
    assert %{pass: true} = Inspector.expect(runtime, "count-text", text: "Count: 1", exact: true)

    Inspector.click(runtime, "inc-btn", at: {12, 12})
    assert %{pass: true} = Inspector.expect(runtime, "count-text", text: "Count: 2", exact: true)
  end

  test "hover moves pointer onto target without clicking it", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    hovered = Inspector.hover(runtime, "help-btn")
    assert hovered.target =~ "#help-btn"
    assert Inspector.assigns(runtime).help_clicks == 0
  end

  test "drag between elements and across a slider", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    dragged = Inspector.drag(runtime, "drag-from", "drag-to", steps: 4)
    assert Enum.any?(dragged.start_hit.stack, &(&1[:id] == "drag-from"))
    assert Enum.any?(dragged.end_hit.stack, &(&1[:id] == "drag-to"))

    Inspector.drag(
      runtime,
      "volume-slider",
      "volume-slider",
      from_at: {12, 12},
      to_at: {220, 12},
      steps: 6
    )

    assert Inspector.assigns(runtime).volume > 50
  end

  test "shift-click and shift-tab leave no shift modifier held afterwards", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    # First prove shift-click selects the text from start to end.
    Inspector.click(runtime, "shift-probe", at: {1, 18})
    Inspector.click(runtime, "shift-probe", at: {220, 18}, modifiers: ["shift"])
    Inspector.type(runtime, "X")
    assert %{pass: true} = Inspector.expect(runtime, "shift-probe", value: "X")

    # Now restore text, shift-click to select, then do a plain click: because shift is no
    # longer held, the plain click collapses the selection rather than extending it.
    Inspector.fill(runtime, "shift-probe", "abcdef")
    Inspector.click(runtime, "shift-probe", at: {1, 18})
    Inspector.click(runtime, "shift-probe", at: {220, 18}, modifiers: ["shift"])
    Inspector.click(runtime, "shift-probe", at: {220, 18})
    Inspector.type(runtime, "!")
    assert %{pass: true} = Inspector.expect(runtime, "shift-probe", value: "abcdef!")

    # shift-tab leaves no shift modifier behind for a subsequent plain primary-i shortcut.
    Inspector.press(runtime, "shift-tab")
    Inspector.press(runtime, "primary-i")

    assert %{pass: true} =
             Inspector.expect(runtime, "shortcut-text", text: "Shortcuts: 1", exact: true)
  end

  test "typing, fill, and clear in a controlled input", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    Inspector.type(runtime, "ed", into: "title-input")
    assert %{pass: true} = Inspector.expect(runtime, "title-input", value: "Started")

    filled = Inspector.fill(runtime, "title-input", "Invoice 42")
    assert filled.filled == "Invoice 42"
    assert filled.value == "Invoice 42"
    assert Inspector.assigns(runtime).title == "Invoice 42"

    cleared = Inspector.clear(runtime, "title-input")
    assert cleared.value == ""
    assert Inspector.assigns(runtime).title == ""
  end

  test "masked input keeps secrets out of results and events", %{desktop: desktop} do
    runtime = start_controls!(desktop, notify: self())

    pw_fill = Inspector.fill(runtime, "password-input", "hunter2")
    assert pw_fill.filled == "[masked]"
    assert pw_fill.masked == true
    refute inspect(pw_fill) =~ "hunter2"

    assert_receive {:pw_changed, %{value: "hunter2"} = pw_params}, 3_000
    refute Map.has_key?(pw_params, :masked)

    Inspector.press(runtime, "enter")
    assert_receive {:pw_submit, %{value: "hunter2"} = submit_params}, 3_000
    refute Map.has_key?(submit_params, :masked)

    assert %{pass: true} =
             Inspector.expect(runtime, "auth-status", text: "Signed in", exact: true)

    refute inspect(Inspector.events(runtime)) =~ "hunter2"
  end

  test "window key binding triggers through GPUI key dispatch", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    Inspector.blur(runtime)
    Inspector.press(runtime, "primary-i")

    assert %{pass: true} =
             Inspector.expect(runtime, "shortcut-text", text: "Shortcuts: 1", exact: true)
  end

  test "checkbox check and uncheck", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    assert %{checked: true} = Inspector.check(runtime, "agree-box")
    assert Inspector.assigns(runtime).agree == true
    assert %{checked: false} = Inspector.uncheck(runtime, "agree-box")
    assert Inspector.assigns(runtime).agree == false
  end

  test "select chooses an option by label", %{desktop: desktop} do
    runtime = start_controls!(desktop)

    assert %{value: "elixir"} = Inspector.select_option(runtime, "lang-select", "Elixir")
    assert Inspector.assigns(runtime).lang == "elixir"
  end

  test "double click toggles a tree branch", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: TreeAndListApp)
    assert %{elements: [_ | _]} = Inspector.layout(runtime)

    assert Inspector.assigns(runtime).expanded == false
    Inspector.dblclick(runtime, "folder")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: :expanded, equals: true)
  end

  test "wheel scroll moves a lazy list", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: TreeAndListApp)
    assert %{elements: [_ | _]} = Inspector.layout(runtime)

    scrolled = Inspector.scroll(runtime, "rows", {0, 160})
    assert [0.0, y] = scrolled.scrolled.offset
    assert y > 0
  end

  test "scroll_to reveals an offstage item in a lazy list", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: TreeAndListApp)
    assert %{elements: [_ | _]} = Inspector.layout(runtime)

    assert Inspector.find(runtime, "Row 95") == []
    revealed = Inspector.scroll_to(runtime, "Row 95")
    assert revealed.visible == true
    assert Enum.any?(Inspector.find(runtime, "Row 95"), &(&1[:text] == "Row 95"))
  end

  test "tabs and radio options (vertical and horizontal) can be chosen by name and disabled options refuse",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: TabsAndRadiosApp)
    assert %{elements: [_ | _]} = Inspector.layout(runtime)

    # Choose a tab by name with click and with select_option.
    assert [%{role: "tab", name: "Advanced"}] =
             Inspector.find(runtime, role: "tab", name: "Advanced")

    Inspector.click(runtime, "Advanced")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: :section, equals: "advanced")

    assert %{value: "billing"} = Inspector.select_option(runtime, "section", "Billing")
    assert Inspector.assigns(runtime).section == "billing"

    # Choose vertical and horizontal radio options by name.
    Inspector.click(runtime, "Team")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: :vertical_plan, equals: "team")

    assert %{value: "free"} = Inspector.select_option(runtime, "plan-vertical", "Free")
    assert Inspector.assigns(runtime).vertical_plan == "free"

    Inspector.click(runtime, "Yearly")

    assert %{pass: true} =
             Inspector.expect(runtime, nil, assigns: :horizontal_plan, equals: "yearly")

    assert %{value: "monthly"} = Inspector.select_option(runtime, "plan-horizontal", "Monthly")
    assert Inspector.assigns(runtime).horizontal_plan == "monthly"

    # Disabled radio options refuse both click and select_option.
    assert_raise ArgumentError, ~r/disabled/, fn ->
      Inspector.click(runtime, "Pro", timeout: 250)
    end

    assert_raise ArgumentError, ~r/disabled/, fn ->
      Inspector.select_option(runtime, "plan-horizontal", "Quarterly")
    end

    assert Inspector.assigns(runtime).vertical_plan == "free"
    assert Inspector.assigns(runtime).horizontal_plan == "monthly"

    # aria_snapshot shows tabs and radios under their controls once each.
    %{snapshot: outline} = Inspector.aria_snapshot(runtime)
    assert outline =~ ~s(- tab "Billing" [selected])
    assert outline =~ ~s(- radio "Free" [checked])
    assert outline =~ ~s(- radio "Pro" [disabled])
    assert outline =~ ~s(- radio "Monthly" [checked])
    assert outline =~ ~s(- radio "Quarterly" [disabled])
  end
end
