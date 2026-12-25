defmodule GPUI.Native.InspectorE2ETest do
  # What only a native window can show: reads come from the frame that drew the change,
  # whole, however its frames and the reads interleave. Each round races a frame.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Runtime.Update
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 90_000

  @rounds 50

  setup context do
    Desktop.setup(context, [])
  end

  defmodule PageView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="page" class="flex flex-col items-start w-full h-full p-[10px] gap-[6px] bg-slate-900 text-white">
        <text id="ticks">Ticks: {assigns.ticks}</text>
        {if assigns.live, do: [live()], else: []}
        <UI.Overlay.dialog id="rename" open={assigns.open} title="Rename" width={240} phx-change="changed">
          <:content>
            <div class="flex flex-col gap-2">
              <UI.input id="rename-name" label="Name" value="Draft" phx-change="named" />
              <UI.button id="rename-save" label="Save" phx-click="saved" />
            </div>
          </:content>
        </UI.Overlay.dialog>
        <text id="footer">Footer</text>
      </div>
      """
    end

    defp live do
      ~GPUI"""
      <div id="live" class="w-[96px] h-[54px] bg-blue-700"><text>Live</text></div>
      """
    end

    @impl GPUI.View
    def handle_event("changed", %{value: open}, assigns), do: {:noreply, %{assigns | open: open}}
    def handle_event(_event, _value, assigns), do: {:noreply, assigns}

    @impl GPUI.View
    def handle_info(:tick, assigns), do: {:noreply, %{assigns | ticks: assigns.ticks + 1}}
    def handle_info({:live, live}, assigns), do: {:noreply, %{assigns | live: live}}
    def handle_info({:open, open}, assigns), do: {:noreply, %{assigns | open: open}}
  end

  defmodule CoverView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div id="cover" class="flex items-center justify-center w-full h-full bg-black text-white">
        <text>Covering window</text>
      </div>
      """
    end
  end

  defmodule PageApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector E2E #{System.unique_integer([:positive])}" do
           size(360, 300)
           root(PageView, ticks: 0, live: true, open: false)
         end
       ]}
    end
  end

  defmodule ControlsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col items-start w-full h-full p-4 gap-4 bg-slate-900 text-white">
        <UI.button id="save" label="Save" phx-click="ignored" />
        <UI.input id="name" label="Name" value="Ada" phx-change="ignored" />
        <UI.checkbox id="agree" label="Agree" checked={true} phx-change="ignored" />
        <UI.switch id="sync" label="Sync" checked={false} phx-change="ignored" />
        <UI.select id="lang" label="Language" value="ex" options={[{"Elixir", "ex"}, {"Rust", "rs"}]} phx-change="ignored" />
        <UI.combobox id="city" label="City" value="lon" options={[{"London", "lon"}, {"Oslo", "osl"}]} phx-change="ignored" />
        <UI.radio_group id="plan" label="Plan" value="pro" options={[{"Free", "free"}, {"Pro", "pro"}]} phx-change="ignored" />
        <UI.tabs id="section" value="general" options={[{"General", "general"}, {"Advanced", "advanced"}]} phx-change="ignored" />
        <UI.slider id="volume" label="Volume" class="w-[200px] h-[24px]" value={30} min={0} max={100} step={1} disabled={true} phx-change="ignored" />
        <UI.progress id="import" label="Importing" class="w-[200px]" value={40} max={100} />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("ignored", _params, assigns), do: {:noreply, assigns}
  end

  defmodule ControlsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector Controls E2E #{System.unique_integer([:positive])}" do
           size(420, 560)
           root(ControlsView, [])
         end
       ]}
    end
  end

  defmodule ListsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex gap-3 w-full h-full p-3 bg-slate-900 text-white">
        <UI.virtual_collection id="messages" label="Messages" overdraw={40} class="w-[200px] h-[300px]">
          {Enum.map(1..60, &message/1)}
        </UI.virtual_collection>
        <UI.virtual_list id="rows" label="Rows" item_height={32} class="w-[200px] h-[300px]">
          {Enum.map(1..200, &row/1)}
        </UI.virtual_list>
        <text id="after">After</text>
      </div>
      """
    end

    defp message(n) do
      assigns = %{n: n}

      ~GPUI"""
      <UI.virtual_item id={"msg-#{assigns.n}"}>
        <div class="flex items-center h-[48px]"><text>Message {assigns.n}</text></div>
      </UI.virtual_item>
      """
    end

    defp row(n) do
      assigns = %{n: n}

      ~GPUI"""
      <UI.virtual_list_item id={"row-#{assigns.n}"}>
        <div class="flex items-center h-[32px]"><text>Row {assigns.n}</text></div>
      </UI.virtual_list_item>
      """
    end
  end

  defmodule ListsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector Lists E2E #{System.unique_integer([:positive])}" do
           size(560, 340)
           root(ListsView, [])
         end
       ]}
    end
  end

  defmodule MultiDialogView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="dialogs-page" class="flex flex-col items-start w-full h-full p-4 gap-3 bg-slate-900 text-white">
        <UI.Overlay.dialog
          id="first-dlg"
          open={assigns.first_open}
          title="First"
          width={240}
          phx-change="first_changed"
        >
          <:content>
            <div class="flex flex-col gap-2">
              <UI.button id="first-save" label="Save first" phx-click="first_saved" />
            </div>
          </:content>
        </UI.Overlay.dialog>
        <UI.Overlay.dialog id="second-dlg" title="Second" width={240}>
          <:trigger>
            <UI.button id="second-trigger" label="Open second" />
          </:trigger>
          <:content>
            <UI.button id="second-save" label="Save second" />
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("first_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | first_open: open}}

    def handle_event(_event, _value, assigns), do: {:noreply, assigns}

    @impl GPUI.View
    def handle_info({:first_open, open}, assigns), do: {:noreply, %{assigns | first_open: open}}
  end

  defmodule MultiDialogApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector MultiDialog E2E #{System.unique_integer([:positive])}" do
           size(420, 300)
           root(MultiDialogView, first_open: false)
         end
       ]}
    end
  end

  defmodule NestedDialogsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="nested-page" class="flex flex-col items-start w-full h-full p-4 gap-3 bg-slate-900 text-white">
        <UI.Overlay.dialog
          id="outer-dlg"
          open={assigns.outer_open}
          title="Outer"
          width={280}
          phx-change="outer_changed"
        >
          <:content>
            <div id="outer-body" class="flex flex-col gap-2">
              <UI.button id="outer-action" label="Outer action" />
              <UI.Overlay.dialog
                id="inner-dlg"
                open={assigns.inner_open}
                title="Inner"
                width={220}
                phx-change="inner_changed"
              >
                <:content>
                  <UI.button id="inner-action" label="Inner action" />
                </:content>
              </UI.Overlay.dialog>
            </div>
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("outer_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | outer_open: open}}

    def handle_event("inner_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | inner_open: open}}

    @impl GPUI.View
    def handle_info({:outer_open, open}, assigns), do: {:noreply, %{assigns | outer_open: open}}
    def handle_info({:inner_open, open}, assigns), do: {:noreply, %{assigns | inner_open: open}}
  end

  defmodule NestedDialogsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector NestedDialogs E2E #{System.unique_integer([:positive])}" do
           size(440, 320)
           root(NestedDialogsView, outer_open: false, inner_open: false)
         end
       ]}
    end
  end

  defmodule ComposerListView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-4 gap-3 bg-slate-900 text-white">
        <UI.virtual_list id="feed" label="Feed" item_height={28} class="w-[300px] h-[120px]">
          {Enum.map(assigns.items, &feed_item/1)}
        </UI.virtual_list>
        <text_input
          id="composer"
          class="w-[300px] h-[36px]"
          value={assigns.draft}
          placeholder="Message"
          focus_request={assigns.focus_request}
          phx-change="draft_changed"
          phx-focus="composer_focused"
          phx-blur="composer_blurred"
        />
      </div>
      """
    end

    defp feed_item(n) do
      assigns = %{n: n}

      ~GPUI"""
      <UI.virtual_list_item id={"feed-#{assigns.n}"}>
        <div class="flex items-center h-[28px]"><text>Item {assigns.n}</text></div>
      </UI.virtual_list_item>
      """
    end

    @impl GPUI.View
    def handle_event("draft_changed", %{value: draft}, assigns),
      do: {:noreply, %{assigns | draft: draft}}

    def handle_event("composer_focused", _params, assigns),
      do: {:noreply, %{assigns | focused: true}}

    def handle_event("composer_blurred", _params, assigns),
      do: {:noreply, %{assigns | focused: false, blurred: true}}

    @impl GPUI.View
    def handle_info({:add_item, n}, assigns),
      do: {:noreply, %{assigns | items: assigns.items ++ [n]}}
  end

  defmodule ComposerListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(380, 240)

           root(ComposerListView,
             items: [1, 2, 3],
             draft: "",
             focus_request: 1,
             focused: false,
             blurred: false
           )
         end
       ]}
    end
  end

  defmodule ComponentChildrenView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-3 gap-3 bg-slate-900 text-white">
        <UI.accordion id="details" expanded={["sec-1"]} phx-change="acc_changed">
          <UI.accordion_item id="sec-1" title="Section 1">
            <UI.button id="acc-btn" label="Accordion action" />
          </UI.accordion_item>
        </UI.accordion>
        <div class="w-full h-[100px]">
          <UI.split id="panes" sizes={[200, 200]} phx-change="split_changed">
            <UI.button id="split-btn" label="Split action" />
            <div id="split-other"><text>Other pane</text></div>
          </UI.split>
        </div>
        <UI.status_bar id="bar">
          <UI.status_item id="bar-left" side="left">
            <UI.button id="status-btn" label="Status action" />
          </UI.status_item>
        </UI.status_bar>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event(_event, _params, assigns), do: {:noreply, assigns}
  end

  defmodule ComponentChildrenApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector ComponentChildren E2E #{System.unique_integer([:positive])}" do
           size(440, 320)
           root(ComponentChildrenView, [])
         end
       ]}
    end
  end

  test "every control is found by its id, with its role, name and size", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ControlsApp)

    for {id, role, name} <- [
          {"save", "button", "Save"},
          {"name", "textbox", "Name"},
          {"agree", "checkbox", "Agree"},
          {"sync", "switch", "Sync"},
          {"lang", "combobox", "Language"},
          {"city", "combobox", "City"},
          {"plan", "radiogroup", "Plan"},
          {"section", "tablist", nil},
          {"volume", "slider", "Volume"},
          {"import", "progressbar", "Importing"}
        ] do
      assert [control] = Inspector.find(runtime, id), "#{id} is not found"
      assert {control.role, control[:name]} == {role, name}
      assert control.width > 0 and control.height > 0
    end

    assert [%{enabled: false}] = Inspector.find(runtime, "volume")
  end

  test "a read right after send_view sees what the view rendered", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PageApp)
    [%{id: window_id}] = Inspector.windows(runtime)
    assert [%{width: 96.0, height: 54.0}] = Inspector.find(runtime, test_id: "live")

    stale =
      Enum.flat_map(1..@rounds, fn round ->
        {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:live, false})
        hidden = Inspector.find(runtime, test_id: "live")
        {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:live, true})
        shown = Inspector.find(runtime, test_id: "live")

        if hidden == [] and match?([_live], shown), do: [], else: [{round, hidden, shown}]
      end)

    assert stale == []
  end

  test "an open dialog is read whole, from the frame that drew it, and gone once closed",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PageApp)
    [%{id: window_id}] = Inspector.windows(runtime)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:open, true})
    assert %{found: [_save]} = Inspector.wait_for(runtime, test_id: "rename-save")

    snapshot = Inspector.aria_snapshot(runtime, within: "rename").snapshot
    assert snapshot =~ ~r/^- dialog "Rename" #rename/
    assert snapshot =~ ~s(  - textbox "Name" #rename-name: Draft\n)
    assert snapshot =~ ~s(  - button "Save" #rename-save)

    # The display's own layout, as it stands between and during frames: the panel, its
    # controls and the page behind them are always there together.
    partial =
      while_ticking(runtime, window_id, fn round ->
        {:ok, %{elements: elements}} = GPUI.Runtime.inspect_layout(runtime, window_id)
        ids = for %{id: id} when is_binary(id) <- elements, do: id
        missing = ~w(page rename rename-name rename-save) -- ids
        if missing == [], do: [], else: [{round, missing}]
      end)

    assert partial == []

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:open, false})
    assert %{gone: true} = Inspector.wait_for(runtime, [test_id: "rename-save"], gone: true)
    assert %{gone: true} = Inspector.wait_for(runtime, [test_id: "rename"], gone: true)
    assert [%{text: "Footer"}] = Inspector.find(runtime, test_id: "footer")

    left =
      while_ticking(runtime, window_id, fn round ->
        found = Inspector.find(runtime, "rename")
        if found == [], do: [], else: [{round, found}]
      end)

    assert left == []
  end

  defmodule PasswordView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-4 bg-slate-900 text-white">
        <UI.input id="password" label="Password" masked={true} value={assigns.password} phx-change="typed" />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("typed", %{value: value}, assigns),
      do: {:noreply, %{assigns | password: value}}
  end

  defmodule PasswordApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(360, 160)
           root(PasswordView, password: "")
         end
       ]}
    end
  end

  test "text typed into a masked input reaches the app but no element or event read",
       %{desktop: desktop} do
    title = "GPUI Inspector Password E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: PasswordApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    assert %{found: [input]} = Inspector.wait_for(runtime, test_id: "password")
    center = {round(input.x + input.width / 2), round(input.y + input.height / 2)}
    Desktop.click!(desktop, window, at: center)
    assert %{pass: true} = Inspector.expect(runtime, "password", focused: true)
    Desktop.type!(desktop, window, "hunter2")

    assert %{pass: true} =
             Inspector.expect(runtime, nil, assigns: [:password], equals: "hunter2")

    refute inspect(Inspector.events(runtime)) =~ "hunter2"
    refute inspect(Inspector.layout(runtime)) =~ "hunter2"
    refute inspect(Inspector.tree(runtime, all: true)) =~ "hunter2"
    refute Inspector.aria_snapshot(runtime).snapshot =~ "hunter2"
    assert inspect(GPUI.Runtime.events(runtime)) =~ "hunter2"
  end

  test "lazy lists give each drawn item its own position and leave out the others",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ListsApp)
    assert %{found: [_item]} = Inspector.wait_for(runtime, test_id: "msg-1")

    indexes = Enum.map(Inspector.layout(runtime).elements, & &1.index)
    assert indexes == Enum.uniq(indexes)

    assert [%{id: "msg-3", role: "listitem", visible: true} = message] =
             Inspector.find(runtime, role: "listitem", name: "Message 3", exact: true)

    assert [%{id: "row-2", visible: true}] =
             Inspector.find(runtime, role: "option", name: "Row 2", exact: true)

    assert [%{text: "After"}] = Inspector.find(runtime, test_id: "after")
    assert Inspector.find(runtime, test_id: "msg-50") == []
    assert Inspector.find(runtime, test_id: "row-150") == []

    middle = {message.x + message.width / 2, message.y + message.height / 2}
    assert %{stack: stack} = Inspector.at(runtime, middle)
    assert Enum.any?(stack, &(&1[:id] == "msg-3"))
    refute Enum.any?(stack, &(&1[:id] == "msg-4"))
  end

  test "closing a dialog produces no duplicate ids and keeps element identities accurate",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PageApp)
    [%{id: window_id}] = Inspector.windows(runtime)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:open, true})
    assert %{found: [_save]} = Inspector.wait_for(runtime, test_id: "rename-save")

    # Close and sample continuously across the exit animation: no dialog element may adopt
    # a content element's id or index.
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:open, false})

    anomalies =
      while_ticking(runtime, window_id, fn round ->
        layout = Inspector.layout(runtime)
        ids = for %{id: id} when is_binary(id) <- layout.elements, do: id
        dup_ids = ids -- Enum.uniq(ids)
        pages = Enum.filter(layout.elements, &(&1[:id] == "page"))

        bad_save =
          Enum.filter(
            layout.elements,
            &(&1[:id] == "rename-save" and (&1.tag != "ui_button" or &1[:name] != "Save"))
          )

        if dup_ids == [] and length(pages) == 1 and bad_save == [],
          do: [],
          else: [{round, dup_ids, length(pages), bad_save}]
      end)

    assert anomalies == []
    assert %{gone: true} = Inspector.wait_for(runtime, [test_id: "rename"], gone: true)
    assert [%{id: "page", tag: "div"}] = Inspector.find(runtime, test_id: "page")
  end

  test "a trigger-driven dialog without open next to another dialog does not steal its identity",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: MultiDialogApp)
    [%{id: window_id}] = Inspector.windows(runtime)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:first_open, true})
    assert %{found: [_save]} = Inspector.wait_for(runtime, test_id: "first-save")

    assert [%{id: "first-save", role: "button", name: "Save first"}] =
             Inspector.find(runtime, test_id: "first-save")

    assert Inspector.find(runtime, test_id: "second-save") == []

    snapshot = Inspector.aria_snapshot(runtime, within: "first-dlg").snapshot
    assert snapshot =~ ~r/^- dialog "First" #first-dlg/
    assert snapshot =~ ~s(  - button "Save first" #first-save)
  end

  test "nested dialogs are both readable in paint order and closing the inner keeps the outer",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: NestedDialogsApp)
    [%{id: window_id}] = Inspector.windows(runtime)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:outer_open, true})
    assert %{found: [_outer]} = Inspector.wait_for(runtime, test_id: "outer-action")

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:inner_open, true})
    assert %{found: [_inner]} = Inspector.wait_for(runtime, test_id: "inner-action")

    elements = Inspector.layout(runtime).elements
    indexes = Enum.map(elements, & &1.index)
    assert indexes == Enum.uniq(indexes)

    outer = Enum.find(elements, &(&1[:id] == "outer-action"))
    inner = Enum.find(elements, &(&1[:id] == "inner-action"))
    assert outer != nil and inner != nil
    assert outer.order < inner.order

    snapshot = Inspector.aria_snapshot(runtime).snapshot
    assert snapshot =~ ~s(- dialog "Outer" #outer-dlg)
    assert snapshot =~ ~s(- button "Outer action" #outer-action)
    assert snapshot =~ ~s(- dialog "Inner" #inner-dlg)
    assert snapshot =~ ~s(- button "Inner action" #inner-action)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:inner_open, false})
    assert %{gone: true} = Inspector.wait_for(runtime, [test_id: "inner-action"], gone: true)
    assert [%{id: "outer-action"}] = Inspector.find(runtime, test_id: "outer-action")
  end

  test "a button directly inside a dialog trigger slot is laid out and found",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: MultiDialogApp)

    assert %{found: [%{id: "second-trigger", width: w, height: h}]} =
             Inspector.wait_for(runtime, test_id: "second-trigger")

    assert w > 0.0 and h > 0.0

    assert [%{id: "second-trigger", visible: true}] =
             Inspector.find(runtime, role: "button", name: "Open second", exact: true)
  end

  test "a text input after a virtual_list keeps its typed text and focus when an item is added without inspecting",
       %{desktop: desktop} do
    title = "GPUI Inspector Composer E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: ComposerListApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)
    # The input takes the focus it asks for after the frame that first draws it.
    Desktop.await_frame!(desktop, runtime, 1, window)

    Desktop.type!(desktop, window, "hel")

    assert_receive {:gpui, ^runtime,
                    %Update{
                      snapshot: %{windows: [%{root: %{assigns: %{draft: "hel"}}}]}
                    }},
                   3_000

    # Grow the virtual_list while nothing is inspecting: the composer after it must keep
    # its native input entity, typed text, and focus.
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, 1, {:add_item, 4})
    Desktop.await_frame!(desktop, runtime, 1, window)

    Desktop.type!(desktop, window, "lo")

    assert_receive {:gpui, ^runtime,
                    %Update{
                      snapshot: %{
                        windows: [%{root: %{assigns: %{draft: "hello", blurred: false}}}]
                      }
                    }},
                   3_000
  end

  test "buttons directly inside an accordion item, status item, and split pane are found with non-zero size",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ComponentChildrenApp)

    for id <- ~w(acc-btn status-btn split-btn) do
      assert %{found: [%{id: ^id, width: width, height: height}]} =
               Inspector.wait_for(runtime, test_id: id)

      assert width > 0.0 and height > 0.0
    end
  end

  test "a window fully covered by another window is readable across changes and after uncovering",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PageApp)
    [%{id: window_id}] = Inspector.windows(runtime)

    assert [%{text: "Ticks: 0"}] = Inspector.find(runtime, [test_id: "ticks"], window: window_id)

    assert [%{width: 96.0, height: 54.0}] =
             Inspector.find(runtime, [test_id: "live"], window: window_id)

    # Open a larger centered window of the same app so the first window is fully covered.
    cover_spec = %GPUI.WindowSpec{
      key: "cover",
      title: "GPUI Inspector Cover #{System.unique_integer([:positive])}",
      size: {640, 520},
      root: {CoverView, []}
    }

    {:ok, cover_id, _snapshot} = GPUI.Runtime.open_window(runtime, cover_spec)
    assert [%{id: "cover"}] = Inspector.find(runtime, [test_id: "cover"], window: cover_id)

    # Change the covered window several times and read every change with find and expect.
    for tick <- 1..4 do
      live? = rem(tick, 2) == 0
      {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick)
      {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:live, live?})
      expected = "Ticks: #{tick}"

      assert [%{text: ^expected}] =
               Inspector.find(runtime, [test_id: "ticks"], window: window_id)

      assert %{pass: true, observed: ^expected} =
               Inspector.expect(runtime, "ticks", [text: expected, exact: true],
                 window: window_id
               )

      if live? do
        assert [%{width: 96.0, height: 54.0}] =
                 Inspector.find(runtime, [test_id: "live"], window: window_id)

        assert %{pass: true} =
                 Inspector.expect(runtime, "live", [visible: true], window: window_id)
      else
        assert [] == Inspector.find(runtime, [test_id: "live"], window: window_id)

        assert %{pass: true} =
                 Inspector.expect(runtime, "live", [hidden: true], window: window_id)
      end
    end

    # Close the cover window and confirm reads continue to work once uncovered.
    {:ok, _snapshot} = GPUI.Runtime.close_window(runtime, cover_id)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick)

    assert [%{text: "Ticks: 5"}] = Inspector.find(runtime, [test_id: "ticks"], window: window_id)

    assert %{pass: true, observed: "Ticks: 5"} =
             Inspector.expect(runtime, "ticks", [text: "Ticks: 5", exact: true],
               window: window_id
             )
  end

  # Runs `read` for each round while the view keeps rendering; returns what it reports.
  defp while_ticking(runtime, window_id, read) do
    ticker =
      Task.async(fn ->
        Enum.reduce_while(Stream.repeatedly(fn -> :tick end), 0, fn :tick, sent ->
          {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick)

          receive do
            :stop -> {:halt, sent + 1}
          after
            1 -> {:cont, sent + 1}
          end
        end)
      end)

    reports = Enum.flat_map(1..(@rounds * 4), read)
    send(ticker.pid, :stop)
    assert Task.await(ticker) > 0
    reports
  end
end
