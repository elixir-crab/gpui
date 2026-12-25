use crate::*;

#[cfg(feature = "real-gpui")]
pub(crate) type WindowCommandReply = std::sync::mpsc::SyncSender<Result<(), String>>;

#[cfg(feature = "real-gpui")]
pub(crate) type WindowGenerationReply = std::sync::mpsc::SyncSender<Result<u64, String>>;

#[cfg(feature = "real-gpui")]
#[derive(Clone)]
pub(crate) struct CommandBinding {
    id: String,
    shortcut: gpui::KeybindingKeystroke,
}

/// The operating system whose shortcut conventions `secondary-` follows. The NIF
/// only runs native hosts, so the build target decides it.
#[cfg(feature = "real-gpui")]
pub(crate) fn host_os() -> gpui::OperatingSystem {
    if cfg!(target_os = "macos") {
        gpui::OperatingSystem::Mac
    } else if cfg!(target_os = "windows") {
        gpui::OperatingSystem::Windows
    } else if cfg!(target_os = "linux") {
        gpui::OperatingSystem::Linux
    } else if cfg!(target_os = "freebsd") {
        gpui::OperatingSystem::FreeBsd
    } else {
        gpui::OperatingSystem::Unknown
    }
}

#[cfg(feature = "real-gpui")]
impl CommandBinding {
    pub(crate) fn new(id: String, shortcut: String) -> Result<Self, &'static str> {
        if !gpui_core::window_codec::valid_command(&id, &shortcut) {
            return Err("invalid_command");
        }

        let shortcut = shortcut
            .split('-')
            .map(|part| if part == "primary" { "secondary" } else { part })
            .collect::<Vec<_>>()
            .join("-");
        let shortcut = gpui::Keystroke::parse_with_os(&shortcut, host_os())
            .map_err(|_error| "invalid_command")?;
        if !(shortcut.modifiers.platform || shortcut.modifiers.control || shortcut.modifiers.alt) {
            return Err("invalid_command");
        }

        Ok(Self {
            id,
            shortcut: gpui::KeybindingKeystroke::from_keystroke(shortcut),
        })
    }

    fn matches(&self, keystroke: &gpui::Keystroke) -> bool {
        keystroke.should_match(&self.shortcut)
    }
}

#[cfg(feature = "real-gpui")]
fn native_editing_shortcut(keystroke: &gpui::Keystroke) -> bool {
    (keystroke.modifiers.platform || keystroke.modifiers.control)
        && !keystroke.modifiers.alt
        && matches!(keystroke.key.as_str(), "a" | "c" | "v" | "x" | "y" | "z")
}

#[cfg(all(test, feature = "real-gpui"))]
mod command_tests {
    use super::{native_editing_shortcut, CommandBinding};

    #[test]
    fn primary_shortcuts_use_gpui_platform_matching() {
        let command = CommandBinding::new("refresh".to_string(), "primary-r".to_string())
            .expect("valid command");
        let matching = zed_gpui::Keystroke::parse_with_os("secondary-r", super::host_os())
            .expect("valid keystroke");
        let unmodified = zed_gpui::Keystroke::parse("r").expect("valid keystroke");

        assert!(command.matches(&matching));
        assert!(!command.matches(&unmodified));
    }

    #[test]
    fn native_editing_shortcuts_are_reserved_while_an_input_is_focused() {
        let select_all = zed_gpui::Keystroke::parse("ctrl-a").expect("valid keystroke");
        let refresh = zed_gpui::Keystroke::parse("ctrl-r").expect("valid keystroke");

        assert!(native_editing_shortcut(&select_all));
        assert!(!native_editing_shortcut(&refresh));
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) struct WindowState {
    tree: Mutex<ElementNode>,
    /// The window's tree generation `tree` is (a dialog's content: of the window's tree it
    /// is part of), written with `tree` under its lock: what a frame drawing it drew.
    tree_generation: std::sync::atomic::AtomicU64,
    /// Absolute pre-order tree position of `tree`'s root (0 for a window root, or the
    /// `:ui_dialog_content` node's position for a dialog root), written with `tree`.
    tree_base: std::sync::atomic::AtomicUsize,
    commands: Vec<CommandBinding>,
    requested_generation: std::sync::atomic::AtomicU64,
    rendered_generation: std::sync::atomic::AtomicU64,
    scheduled_frame_generation: std::sync::atomic::AtomicU64,
    completed_frame_generation: std::sync::atomic::AtomicU64,
    frame_waiters: Mutex<Vec<(u64, WindowCommandReply)>>,
    next_frame_waiters: Mutex<Vec<(u64, WindowCommandReply)>>,
}

#[cfg(feature = "real-gpui")]
impl WindowState {
    pub(crate) fn new(tree: ElementNode, commands: Vec<CommandBinding>) -> Self {
        Self {
            tree: Mutex::new(tree),
            tree_generation: std::sync::atomic::AtomicU64::new(1),
            tree_base: std::sync::atomic::AtomicUsize::new(0),
            commands,
            requested_generation: std::sync::atomic::AtomicU64::new(1),
            rendered_generation: std::sync::atomic::AtomicU64::new(0),
            scheduled_frame_generation: std::sync::atomic::AtomicU64::new(0),
            completed_frame_generation: std::sync::atomic::AtomicU64::new(0),
            frame_waiters: Mutex::new(Vec::new()),
            next_frame_waiters: Mutex::new(Vec::new()),
        }
    }

    /// Replaces the window's tree, returning its new generation.
    pub(crate) fn replace_tree(&self, tree: ElementNode) -> Option<u64> {
        use std::sync::atomic::Ordering;

        let mut guard = self.tree.lock().ok()?;
        *guard = tree;
        let generation = self.requested_generation.fetch_add(1, Ordering::AcqRel) + 1;
        self.tree_generation.store(generation, Ordering::Release);
        Some(generation)
    }

    /// Replaces a dialog content view's tree with the window generation and absolute tree
    /// position of its `:ui_dialog_content` node.
    #[cfg(feature = "components")]
    pub(crate) fn set_tree(&self, tree: ElementNode, generation: u64, tree_base: usize) {
        use std::sync::atomic::Ordering;

        if let Ok(mut guard) = self.tree.lock() {
            *guard = tree;
            self.tree_generation.store(generation, Ordering::Release);
            self.tree_base.store(tree_base, Ordering::Release);
        }
    }

    pub(crate) fn tree_generation(&self) -> u64 {
        self.tree_generation
            .load(std::sync::atomic::Ordering::Acquire)
    }

    fn tree(&self) -> (ElementNode, u64, usize) {
        use std::sync::atomic::Ordering;

        match self.tree.lock() {
            Ok(tree) => (
                tree.clone(),
                self.tree_generation(),
                self.tree_base.load(Ordering::Acquire),
            ),
            Err(_) => (ElementNode::empty_root(), 0, 0),
        }
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) type SharedWindow = Arc<WindowState>;

#[cfg(all(feature = "real-gpui", feature = "components"))]
type DialogKeyHandler = Arc<dyn Fn(&gpui::KeyDownEvent, &mut gpui::Window, &mut gpui::App)>;

#[cfg(feature = "real-gpui")]
pub(crate) struct ElixirRoot {
    pub(crate) window_state: SharedWindow,
    pub(crate) runtime: SharedRuntime,
    pub(crate) window_id: u64,
    inspect_layer: u64,
    id_namespace: String,
    input_entities: HashMap<String, gpui::Entity<NativeTextInput>>,
    #[cfg(feature = "components")]
    pub(crate) components: crate::element::component_registry::ComponentRegistry,
    command_subscription: Option<gpui::Subscription>,
    activation_subscription: Option<gpui::Subscription>,
    focus_window: bool,
    blur_window: bool,
    observe_commands: bool,
    #[cfg(feature = "components")]
    dialog_focus: Option<gpui::FocusHandle>,
    #[cfg(feature = "components")]
    dialog_key_handler: Option<DialogKeyHandler>,
    #[cfg(feature = "components")]
    dialog_config: Option<Arc<Mutex<crate::element::component_registry::DialogConfig>>>,
}

#[cfg(feature = "real-gpui")]
impl ElixirRoot {
    pub(crate) fn new(
        window_state: SharedWindow,
        runtime: SharedRuntime,
        window_id: u64,
        focus_window: bool,
        blur_window: bool,
    ) -> Self {
        Self {
            window_state,
            runtime,
            window_id,
            inspect_layer: crate::inspect::CONTENT_LAYER,
            id_namespace: "root".to_string(),
            input_entities: HashMap::new(),
            #[cfg(feature = "components")]
            components: crate::element::component_registry::ComponentRegistry::default(),
            command_subscription: None,
            activation_subscription: None,
            focus_window,
            blur_window,
            observe_commands: true,
            #[cfg(feature = "components")]
            dialog_focus: None,
            #[cfg(feature = "components")]
            dialog_key_handler: None,
            #[cfg(feature = "components")]
            dialog_config: None,
        }
    }

    #[cfg(feature = "components")]
    pub(crate) fn new_dialog(
        window_state: SharedWindow,
        runtime: SharedRuntime,
        window_id: u64,
        focus: gpui::FocusHandle,
        key_handler: DialogKeyHandler,
        config: Arc<Mutex<crate::element::component_registry::DialogConfig>>,
    ) -> Self {
        let layer = crate::inspect::next_dialog_layer();
        let mut root = Self::new(window_state, runtime, window_id, false, false);
        root.inspect_layer = layer;
        root.id_namespace = format!("dialog-{layer}");
        root.observe_commands = false;
        root.dialog_focus = Some(focus);
        root.dialog_key_handler = Some(key_handler);
        root.dialog_config = Some(config);
        root
    }

    fn observe_window_activation(
        &mut self,
        window: &mut gpui::Window,
        cx: &mut gpui::Context<Self>,
    ) {
        if self.activation_subscription.is_some() || (!self.focus_window && !self.blur_window) {
            return;
        }

        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        let focus_window = self.focus_window;
        let blur_window = self.blur_window;
        self.activation_subscription = Some(cx.observe_window_activation(
            window,
            move |_root, window, _cx| {
                let focused = window.is_window_active();
                if (focused && focus_window) || (!focused && blur_window) {
                    let _ = push_event(&runtime, NativeEvent::WindowFocus { focused, window_id });
                }
            },
        ));
    }

    fn editable_input_focused(&self, window: &gpui::Window, cx: &gpui::App) -> bool {
        use gpui::Focusable;

        let primitive_input_focused = self
            .input_entities
            .values()
            .any(|input| input.read(cx).focus_handle(cx).is_focused(window));

        #[cfg(feature = "components")]
        let component_input_focused = self.components.editable_input_focused(window, cx);
        #[cfg(not(feature = "components"))]
        let component_input_focused = false;

        primitive_input_focused || component_input_focused
    }

    fn observe_commands(&mut self, window: &gpui::Window, cx: &mut gpui::Context<Self>) {
        if !self.observe_commands
            || self.command_subscription.is_some()
            || self.window_state.commands.is_empty()
        {
            return;
        }

        let expected_window = window.window_handle();
        let commands = self.window_state.commands.clone();
        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        self.command_subscription = Some(cx.observe_keystrokes(move |root, event, window, cx| {
            if window.window_handle() != expected_window
                || (native_editing_shortcut(&event.keystroke)
                    && root.editable_input_focused(window, cx))
            {
                return;
            }

            if let Some(command) = commands
                .iter()
                .find(|command| command.matches(&event.keystroke))
            {
                let _ = push_event(
                    &runtime,
                    NativeEvent::Command {
                        window_id,
                        event: command.id.clone(),
                    },
                );
            }
        }));
    }
}

#[cfg(feature = "real-gpui")]
impl Drop for ElixirRoot {
    fn drop(&mut self) {
        #[cfg(feature = "components")]
        if self.inspect_layer != crate::inspect::CONTENT_LAYER {
            self.runtime
                .inspector
                .forget_layer(self.window_id, self.inspect_layer);
            let input_prefix = format!(
                "gpui-elixir-input-{}-{}-",
                self.window_id, self.id_namespace
            );
            if let Ok(mut input_values) = self.runtime.input_values.lock() {
                input_values.retain(|input_id, _value| !input_id.starts_with(&input_prefix));
            }
        }
    }
}

#[cfg(feature = "real-gpui")]
impl gpui::Render for ElixirRoot {
    fn render(
        &mut self,
        _window: &mut gpui::Window,
        cx: &mut gpui::Context<Self>,
    ) -> impl gpui::IntoElement {
        self.observe_commands(_window, cx);
        self.observe_window_activation(_window, cx);

        let (tree, generation, tree_base) = self.window_state.tree();
        let mut active_input_ids = HashSet::new();
        #[cfg(feature = "components")]
        self.components.begin_render();
        let layer = self.inspect_layer;
        let element = crate::inspect::in_layer(layer, generation, || {
            tree.render(&mut ElementRenderContext {
                runtime: self.runtime.clone(),
                window_id: self.window_id,
                next_element_id: 0,
                tree_index: tree_base,
                id_namespace: self.id_namespace.clone(),
                active_input_ids: &mut active_input_ids,
                input_entities: &mut self.input_entities,
                #[cfg(feature = "components")]
                components: &mut self.components,
                window: _window,
                cx,
            })
        });
        self.input_entities
            .retain(|input_id, _entity| active_input_ids.contains(input_id));
        #[cfg(feature = "components")]
        self.components.finish_render(_window, cx);

        let input_prefix = format!(
            "gpui-elixir-input-{}-{}-",
            self.window_id, self.id_namespace
        );
        if let Ok(mut input_values) = self.runtime.input_values.lock() {
            input_values.retain(|input_id, _value| {
                !input_id.starts_with(&input_prefix) || active_input_ids.contains(input_id)
            });
        }

        #[cfg(feature = "components")]
        if let (Some(focus), Some(key_handler)) =
            (self.dialog_focus.clone(), self.dialog_key_handler.clone())
        {
            use gpui::{InteractiveElement, IntoElement, ParentElement, Styled};

            // Recorded inside the dialog's own layer right after `begin_frame` runs, so
            // it never wipes or leaks into the content layer and shares the dialog's
            // generation and paint order.
            let panel_observer = self
                .dialog_config
                .as_ref()
                .filter(|_| self.runtime.inspector.enabled())
                .and_then(|config| config.lock().ok().map(|config| config.clone()))
                .map(|config| {
                    crate::inspect::layer_observer(
                        crate::inspect::InspectMeta {
                            id: Some(config.id),
                            role: Some("dialog".to_string()),
                            focus: Some(focus.clone()),
                            ..crate::inspect::InspectMeta::leaf(
                                config.tree_index,
                                "ui_dialog",
                                Some(config.title),
                                None,
                            )
                        },
                        self.runtime.clone(),
                        (self.window_id, self.inspect_layer),
                    )
                });
            let element = gpui::div()
                .id("gpui-elixir-dialog-content")
                .relative()
                .track_focus(&focus.tab_stop(true))
                .on_key_down(move |event, window, cx| key_handler(event, window, cx))
                .children(panel_observer)
                .child(element)
                .into_any_element();
            return acknowledge_frame(element, self, generation);
        }

        acknowledge_frame(element, self, generation)
    }
}

#[cfg(feature = "real-gpui")]
fn acknowledge_frame(
    element: gpui::AnyElement,
    root: &ElixirRoot,
    generation: u64,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement, Styled};
    use std::sync::atomic::Ordering;

    let element = crate::inspect::frame_bracket(
        element,
        root.runtime.clone(),
        root.window_id,
        root.inspect_layer,
        generation,
    );
    let window_state = root.window_state.clone();
    let is_content = root.inspect_layer == crate::inspect::CONTENT_LAYER;
    let clear_runtime = root.runtime.clone();
    let headless = root.runtime.headless;
    let window_id = root.window_id;
    let barrier = gpui::canvas(
        move |_bounds, window, _cx| {
            let generation = window_state.requested_generation.load(Ordering::Acquire);
            let frame_generation = window_state
                .scheduled_frame_generation
                .fetch_add(1, Ordering::AcqRel)
                + 1;
            // Headless windows receive no compositor frame callbacks, so registering
            // `on_next_frame` would pile up closures that never run; `draw_gpui_window`
            // calls `complete_frame` directly.
            if !headless {
                let window_state = window_state.clone();
                window.on_next_frame(move |_window, _cx| {
                    complete_frame(&window_state, generation, frame_generation)
                });
            }
        },
        move |_bounds, _prepaint, _window, _cx| {
            // Drop any reveal targeting a collection that did not render in this frame.
            if is_content {
                clear_runtime.inspector.clear_reveals(window_id);
            }
        },
    )
    .absolute()
    .size_full();

    gpui::div()
        .relative()
        .size_full()
        .child(barrier)
        .child(element)
        .into_any_element()
}

#[cfg(feature = "real-gpui")]
fn complete_frame(window_state: &SharedWindow, generation: u64, frame_generation: u64) {
    use std::sync::atomic::Ordering;

    window_state
        .rendered_generation
        .fetch_max(generation, Ordering::AcqRel);
    window_state
        .completed_frame_generation
        .fetch_max(frame_generation, Ordering::AcqRel);

    complete_waiters(&window_state.frame_waiters, generation);
    complete_waiters(&window_state.next_frame_waiters, frame_generation);
}

#[cfg(feature = "real-gpui")]
fn complete_waiters(waiters: &Mutex<Vec<(u64, WindowCommandReply)>>, generation: u64) {
    if let Ok(mut waiters) = waiters.lock() {
        let mut pending = Vec::new();
        for (target, reply) in std::mem::take(&mut *waiters) {
            if target <= generation {
                send_reply(reply, Ok(()));
            } else {
                pending.push((target, reply));
            }
        }
        *waiters = pending;
    }
}

#[cfg(feature = "real-gpui")]
fn await_generation(
    completed: &std::sync::atomic::AtomicU64,
    waiters: &Mutex<Vec<(u64, WindowCommandReply)>>,
    target: u64,
    reply: WindowCommandReply,
) {
    use std::sync::atomic::Ordering;

    if completed.load(Ordering::Acquire) >= target {
        send_reply(reply, Ok(()));
        return;
    }

    match waiters.lock() {
        Ok(mut waiters) => {
            if completed.load(Ordering::Acquire) >= target {
                send_reply(reply, Ok(()));
            } else {
                waiters.push((target, reply));
            }
        }
        Err(_error) => send_reply(reply, Err("runtime_lock_failed".to_string())),
    }
}

#[cfg(feature = "real-gpui")]
#[derive(Clone, Copy)]
pub(crate) enum NativeThemeMode {
    Light,
    Dark,
}

#[cfg(feature = "real-gpui")]
pub(crate) enum WindowCommand {
    Open {
        runtime_id: u64,
        title: String,
        window_id: u64,
        width: f32,
        height: f32,
        min_size: Option<(f32, f32)>,
        resizable: bool,
        content_chrome: bool,
        close_request: bool,
        focus: bool,
        blur: bool,
        window_state: SharedWindow,
        runtime: SharedRuntime,
        reply: WindowCommandReply,
    },
    Update {
        runtime_id: u64,
        window_id: u64,
        tree: Box<ElementNode>,
        /// Answered with the tree's generation.
        reply: WindowGenerationReply,
    },
    Close {
        runtime_id: u64,
        window_id: u64,
        reply: WindowCommandReply,
    },
    AwaitFrame {
        runtime_id: u64,
        window_id: u64,
        reply: WindowCommandReply,
    },
    FrameToken {
        runtime_id: u64,
        window_id: u64,
        reply: WindowGenerationReply,
    },
    AwaitFrameAfter {
        runtime_id: u64,
        window_id: u64,
        generation: u64,
        reply: WindowCommandReply,
    },
    Draw {
        runtime_id: u64,
        window_id: u64,
        reply: WindowCommandReply,
    },
    Inject {
        runtime_id: u64,
        window_id: u64,
        inputs: Vec<crate::inspect::InjectedAction>,
        reply: WindowCommandReply,
    },
    Capture {
        runtime_id: u64,
        window_id: u64,
        reply: std::sync::mpsc::SyncSender<Result<crate::inspect::CapturedFrame, String>>,
    },
    ShutdownRuntime {
        runtime_id: u64,
        reply: Option<WindowCommandReply>,
    },
    SetAppIdentity {
        identifier: String,
        name: String,
        reply: WindowCommandReply,
    },
    SetTheme {
        mode: NativeThemeMode,
        reply: WindowCommandReply,
    },
    PlatformClosed {
        platform_id: gpui::WindowId,
    },
    /// Frees the GPU texture of an image that is no longer installed as a resource.
    DropImage {
        image: std::sync::Arc<gpui::RenderImage>,
    },
}

#[cfg(all(feature = "real-gpui", feature = "components"))]
type NativeWindowRoot = gpui_component::Root;

#[cfg(all(feature = "real-gpui", not(feature = "components")))]
type NativeWindowRoot = ElixirRoot;

#[cfg(feature = "real-gpui")]
struct ManagedWindow {
    handle: gpui::WindowHandle<NativeWindowRoot>,
    view: gpui::Entity<ElixirRoot>,
    state: SharedWindow,
    runtime: SharedRuntime,
}

/// A window GPUI opens on its next tick. The command loop awaits it before the
/// next command, so later commands for the window find it registered.
#[cfg(feature = "real-gpui")]
struct PendingOpen {
    key: WindowKey,
    task: gpui::Task<gpui::Result<gpui::WindowHandle<NativeWindowRoot>>>,
    view: gpui::Entity<ElixirRoot>,
    state: SharedWindow,
    runtime: SharedRuntime,
    reply: WindowCommandReply,
}

#[cfg(feature = "real-gpui")]
type WindowKey = (u64, u64);

#[cfg(feature = "real-gpui")]
pub(crate) fn run_gpui(
    mut commands: mpsc::UnboundedReceiver<WindowCommand>,
    command_tx: mpsc::UnboundedSender<WindowCommand>,
    ready: std::sync::mpsc::SyncSender<Result<(), &'static str>>,
    headless: bool,
) {
    use gpui::App;

    let application = gpui_platform::application().with_quit_mode(gpui::QuitMode::Explicit);

    // On macOS, `WindowingRequest::Headless` selects `ActivationPolicy::Accessory` (no Dock
    // icon or menu bar) while still allowing hidden `NSWindow`s and Metal `render_to_image`.
    // On Linux, it starts `DisplayConnection::Headless` with `HeadlessWindow`s and no display
    // server (X11/Wayland ignore `show: false`). Windows stays windowed because
    // `WindowsPlatform` refuses `open_window` when started headless; windows stay hidden via
    // `WindowOptions { show: false, focus: false }`.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let application = if headless {
        application.with_windowing(gpui::WindowingRequest::Headless)
    } else {
        application
    };

    #[cfg(feature = "components")]
    let application = application.with_assets(gpui_kit_assets::Assets);

    application.run(move |cx: &mut App| {
        #[cfg(feature = "components")]
        gpui_component::init(cx);

        bind_input_keys(cx);

        let window_closed_subscription = cx.on_window_closed(move |_cx, platform_id| {
            let _ = command_tx.unbounded_send(WindowCommand::PlatformClosed { platform_id });
        });

        cx.spawn(async move |cx| {
            let _window_closed_subscription = window_closed_subscription;
            let mut windows = HashMap::<WindowKey, ManagedWindow>::new();
            let mut identity: Option<(String, String)> = None;

            while let Some(command) = commands.next().await {
                let pending =
                    cx.update(|cx| handle_window_command(command, &mut windows, &mut identity, cx));

                if let Some(pending) = pending {
                    let result = pending.task.await.map(|handle| {
                        windows.insert(
                            pending.key,
                            ManagedWindow {
                                handle,
                                view: pending.view,
                                state: pending.state,
                                runtime: pending.runtime,
                            },
                        );
                    });
                    send_reply(pending.reply, result.map_err(|error| error.to_string()));
                }
            }
        })
        .detach();

        if headless {
            cx.set_cursor_hide_mode(gpui::CursorHideMode::Never);
        } else {
            cx.activate(true);
        }
        let _ = ready.send(Ok(()));
    });
}

#[cfg(feature = "real-gpui")]
fn handle_window_command(
    command: WindowCommand,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    identity: &mut Option<(String, String)>,
    cx: &mut gpui::App,
) -> Option<PendingOpen> {
    let mut pending = None;

    match command {
        WindowCommand::Open {
            runtime_id,
            title,
            window_id,
            width,
            height,
            min_size,
            resizable,
            content_chrome,
            close_request,
            focus,
            blur,
            window_state,
            runtime,
            reply,
        } => {
            let key = (runtime_id, window_id);
            if let Some(window) = windows.remove(&key) {
                clear_window_state(&window.runtime, window_id);
                let _ = close_managed_window(window, cx);
            }

            let (task, view) = open_gpui_window(
                WindowOpenConfig {
                    title,
                    window_id,
                    width,
                    height,
                    min_size,
                    resizable,
                    content_chrome,
                    close_request,
                    focus,
                    blur,
                },
                window_state.clone(),
                runtime.clone(),
                cx,
            );

            pending = Some(PendingOpen {
                key,
                task,
                view,
                state: window_state,
                runtime,
                reply,
            });
        }
        WindowCommand::Update {
            runtime_id,
            window_id,
            tree,
            reply,
        } => {
            let result = update_gpui_window(windows, (runtime_id, window_id), *tree, cx);
            let _ = reply.send(result);
        }
        WindowCommand::Close {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = close_gpui_window(windows, (runtime_id, window_id), cx);
            send_reply(reply, result);
        }
        WindowCommand::AwaitFrame {
            runtime_id,
            window_id,
            reply,
        } => await_gpui_frame(windows, (runtime_id, window_id), reply, cx),
        WindowCommand::FrameToken {
            runtime_id,
            window_id,
            reply,
        } => gpui_frame_token(windows, (runtime_id, window_id), reply),
        WindowCommand::AwaitFrameAfter {
            runtime_id,
            window_id,
            generation,
            reply,
        } => await_gpui_frame_after(windows, (runtime_id, window_id), generation, reply),
        WindowCommand::Draw {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = draw_gpui_window(windows, (runtime_id, window_id), cx);
            send_reply(reply, result);
        }
        WindowCommand::Inject {
            runtime_id,
            window_id,
            inputs,
            reply,
        } => {
            let result = inject_gpui_input(windows, (runtime_id, window_id), inputs, cx);
            send_reply(reply, result);
        }
        WindowCommand::Capture {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = windows
                .get(&(runtime_id, window_id))
                .ok_or_else(|| "unknown_window".to_string())
                .and_then(|window| {
                    let handle: gpui::AnyWindowHandle = window.handle.into();
                    handle
                        .update(cx, |_root, native_window, _cx| {
                            crate::inspect::capture_frame(native_window)
                        })
                        .map_err(|error| error.to_string())?
                });
            let _ = reply.send(result);
        }
        WindowCommand::ShutdownRuntime { runtime_id, reply } => {
            let keys = windows
                .keys()
                .filter(|(owner_id, _window_id)| *owner_id == runtime_id)
                .copied()
                .collect::<Vec<_>>();

            let result = keys
                .into_iter()
                .try_for_each(|key| close_gpui_window(windows, key, cx));

            if let Some(reply) = reply {
                send_reply(reply, result);
            }
        }
        WindowCommand::SetAppIdentity {
            identifier,
            name,
            reply,
        } => {
            let requested = (identifier, name);
            let result = match identity {
                Some(existing) if existing != &requested => {
                    Err("application_identity_conflict".to_string())
                }
                Some(_existing) => Ok(()),
                None => {
                    cx.set_app_identity(&requested.0, &requested.1);
                    *identity = Some(requested);
                    Ok(())
                }
            };
            send_reply(reply, result);
        }
        WindowCommand::SetTheme { mode, reply } => {
            let result = set_component_theme(mode, windows, cx);
            send_reply(reply, result);
        }
        WindowCommand::PlatformClosed { platform_id } => {
            handle_platform_window_closed(windows, platform_id);
        }
        WindowCommand::DropImage { image } => {
            cx.drop_image(image, None);
            // GPUI can present the last scene again without drawing, and that scene may
            // still use the freed texture.
            cx.refresh_windows();
        }
    }

    pending
}

#[cfg(feature = "components")]
fn set_component_theme(
    mode: NativeThemeMode,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let mode = match mode {
        NativeThemeMode::Light => gpui_component::ThemeMode::Light,
        NativeThemeMode::Dark => gpui_component::ThemeMode::Dark,
    };
    gpui_component::Theme::change(mode, None, cx);

    windows.values().try_for_each(|window| {
        window
            .handle
            .update(cx, |_root, native_window, _cx| native_window.refresh())
            .map_err(|error| error.to_string())
    })
}

#[cfg(all(feature = "real-gpui", not(feature = "components")))]
fn set_component_theme(
    _mode: NativeThemeMode,
    _windows: &mut HashMap<WindowKey, ManagedWindow>,
    _cx: &mut gpui::App,
) -> Result<(), String> {
    Err("components_disabled".to_string())
}

#[cfg(feature = "real-gpui")]
fn clear_window_state(runtime: &SharedRuntime, window_id: u64) {
    runtime.inspector.forget(window_id);
    let input_prefix = format!("gpui-elixir-input-{window_id}-");
    if let Ok(mut input_values) = runtime.input_values.lock() {
        input_values.retain(|input_id, _value| !input_id.starts_with(&input_prefix));
    }
    if let Ok(mut focus_handles) = runtime.focus_handles.lock() {
        focus_handles.retain(|(id, _element_id), _handle| *id != window_id);
    }
    if let Ok(mut focused) = runtime.headless_focused.lock() {
        focused.remove(&window_id);
    }
}

#[cfg(feature = "real-gpui")]
fn handle_platform_window_closed(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    platform_id: gpui::WindowId,
) {
    let key = windows
        .iter()
        .find_map(|(key, window)| (window.handle.window_id() == platform_id).then_some(*key));

    if let Some(key) = key {
        if let Some(window) = windows.remove(&key) {
            clear_window_state(&window.runtime, key.1);
            let _ = push_event(
                &window.runtime,
                NativeEvent::WindowClosed { window_id: key.1 },
            );
        }
    }
}

#[cfg(feature = "real-gpui")]
fn send_reply(reply: WindowCommandReply, result: Result<(), String>) {
    let _ = reply.send(result);
}

/// Gives the window its new tree; returns the tree's generation.
#[cfg(feature = "real-gpui")]
fn update_gpui_window(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    tree: ElementNode,
    cx: &mut gpui::App,
) -> Result<u64, String> {
    let window = windows
        .get(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    let generation = window
        .state
        .replace_tree(tree)
        .ok_or_else(|| "runtime_lock_failed".to_string())?;

    let view = window.view.clone();

    let result = window.handle.update(cx, |_root, native_window, cx| {
        native_window.defer(cx, move |native_window, cx| {
            view.update(cx, |_view, cx| cx.notify());
            native_window.refresh();
            cx.refresh_windows();
        });
    });
    result
        .map(|()| generation)
        .map_err(|error| error.to_string())
}

#[cfg(feature = "real-gpui")]
fn await_gpui_frame(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    reply: WindowCommandReply,
    _cx: &mut gpui::App,
) {
    use std::sync::atomic::Ordering;

    let Some(window) = windows.get(&key) else {
        send_reply(reply, Err("unknown_window".to_string()));
        return;
    };

    let target = window.state.requested_generation.load(Ordering::Acquire);
    await_generation(
        &window.state.rendered_generation,
        &window.state.frame_waiters,
        target,
        reply,
    );
}

/// Draws a window now, for a read of one the system asks no frames of (other windows cover
/// it), and completes that frame: `acknowledge_frame` leaves that to the next frame the
/// system asks for, which comes only once the window can be seen.
#[cfg(feature = "real-gpui")]
fn draw_gpui_window(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    cx: &mut gpui::App,
) -> Result<(), String> {
    use std::sync::atomic::Ordering;

    let window = windows.get(&key).ok_or("unknown_window")?;
    // Read before drawing: the tree may be replaced from another thread meanwhile.
    let generation = window.state.requested_generation.load(Ordering::Acquire);
    let runtime = window.runtime.clone();
    let handle = gpui::AnyWindowHandle::from(window.handle);
    handle
        .update(cx, |_root, native_window, cx| {
            native_window.refresh();
            native_window.draw(cx).clear(cx);
        })
        .map_err(|error| error.to_string())?;
    if runtime.headless {
        let _ = handle.update(cx, |_root, native_window, cx| {
            crate::element::sync_headless_focus(&runtime, key.1, native_window, cx);
        });
    }
    let drawn = window
        .state
        .scheduled_frame_generation
        .load(Ordering::Acquire);
    complete_frame(&window.state, generation, drawn);
    Ok(())
}

#[cfg(feature = "real-gpui")]
fn gpui_frame_token(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    reply: WindowGenerationReply,
) {
    use std::sync::atomic::Ordering;

    let result = windows
        .get(&key)
        .map(|window| {
            window
                .state
                .completed_frame_generation
                .load(Ordering::Acquire)
        })
        .ok_or_else(|| "unknown_window".to_string());
    let _ = reply.send(result);
}

#[cfg(feature = "real-gpui")]
fn await_gpui_frame_after(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    generation: u64,
    reply: WindowCommandReply,
) {
    let Some(window) = windows.get(&key) else {
        send_reply(reply, Err("unknown_window".to_string()));
        return;
    };

    await_generation(
        &window.state.completed_frame_generation,
        &window.state.next_frame_waiters,
        generation.saturating_add(1),
        reply,
    );
}

/// The window's content bounds in window coordinates: upstream windows draw from
/// `(0, 0)` across the full viewport.
#[cfg(feature = "real-gpui")]
pub(crate) fn content_bounds(window: &gpui::Window) -> gpui::Bounds<gpui::Pixels> {
    gpui::Bounds {
        origin: gpui::point(gpui::px(0.0), gpui::px(0.0)),
        size: window.viewport_size(),
    }
}

/// Reports the modifier keys held, as a platform does around a keystroke. Not around pointer
/// input: those events carry their modifiers, and GPUI takes a modifier pressed and released
/// with no key between for a keystroke of its own, which can trigger a binding.
#[cfg(feature = "real-gpui")]
fn dispatch_modifiers(window: &mut gpui::Window, modifiers: gpui::Modifiers, cx: &mut gpui::App) {
    window.dispatch_event(
        gpui::PlatformInput::ModifiersChanged(gpui::ModifiersChangedEvent {
            modifiers,
            capslock: gpui::Capslock { on: false },
        }),
        cx,
    );
}

#[cfg(feature = "real-gpui")]
fn inject_gpui_input(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    inputs: Vec<crate::inspect::InjectedAction>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    use crate::inspect::InjectedAction;

    let window = windows
        .get(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    let runtime = window.runtime.clone();
    let focus_runtime = runtime.clone();
    let view = window.view.clone();
    let handle: gpui::AnyWindowHandle = window.handle.into();
    let result = handle
        .update(cx, |_root, native_window, cx| {
            for input in inputs {
                match input {
                    InjectedAction::Platform(input) => {
                        let input = crate::inspect::to_window_position(
                            input,
                            content_bounds(native_window).origin,
                        );
                        native_window.dispatch_event(input, cx);
                    }
                    // Pressed and released, as a keyboard does: a focused button activates
                    // on the release of Enter or Space. The release runs on a later turn of
                    // the main loop, as the platform's does, once what the press started
                    // (a text field's edit) has run.
                    InjectedAction::Keystroke(keystroke) => {
                        let has_modifiers = keystroke.modifiers != gpui::Modifiers::none();
                        if has_modifiers {
                            dispatch_modifiers(native_window, keystroke.modifiers, cx);
                        }
                        native_window.dispatch_keystroke(keystroke.clone(), cx);
                        native_window
                            .spawn(cx, async move |cx| {
                                let _ = cx.update(|window, cx| {
                                    window.dispatch_event(
                                        gpui::PlatformInput::KeyUp(gpui::KeyUpEvent { keystroke }),
                                        cx,
                                    );
                                    if has_modifiers {
                                        dispatch_modifiers(window, gpui::Modifiers::none(), cx);
                                    }
                                });
                            })
                            .detach();
                    }
                    InjectedAction::Focus(id) => {
                        let focus = runtime
                            .focus_handles
                            .lock()
                            .ok()
                            .and_then(|handles| handles.get(&(key.1, id.clone())).cloned())
                            .ok_or_else(|| format!("not_focusable: {id}"))?;
                        focus.focus(native_window, cx);
                    }
                    InjectedAction::Blur => native_window.blur(cx),
                    // The collection scrolls when it next renders.
                    InjectedAction::Reveal {
                        collection,
                        position,
                    } => {
                        runtime
                            .inspector
                            .request_reveal(key.1, collection, position);
                        view.update(cx, |_root, cx| cx.notify());
                    }
                }
            }
            Ok(())
        })
        .map_err(|error| error.to_string())?;
    if focus_runtime.headless && result.is_ok() {
        let _ = handle.update(cx, |_root, native_window, cx| {
            crate::element::sync_headless_focus(&focus_runtime, key.1, native_window, cx);
        });
    }
    result
}

#[cfg(feature = "real-gpui")]
fn close_gpui_window(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let window = windows
        .remove(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    let runtime = window.runtime.clone();
    clear_window_state(&runtime, key.1);
    close_managed_window(window, cx)?;
    push_event(&runtime, NativeEvent::WindowClosed { window_id: key.1 })
        .map_err(|_error| "runtime_lock_failed".to_string())
}

#[cfg(feature = "real-gpui")]
fn close_managed_window(window: ManagedWindow, cx: &mut gpui::App) -> Result<(), String> {
    window
        .handle
        .update(cx, |_root, native_window, _cx| {
            native_window.remove_window()
        })
        .map_err(|error| error.to_string())
}

#[cfg(feature = "real-gpui")]
struct WindowOpenConfig {
    title: String,
    window_id: u64,
    width: f32,
    height: f32,
    min_size: Option<(f32, f32)>,
    resizable: bool,
    content_chrome: bool,
    close_request: bool,
    focus: bool,
    blur: bool,
}

#[cfg(feature = "real-gpui")]
fn open_gpui_window(
    config: WindowOpenConfig,
    window_state: SharedWindow,
    runtime: SharedRuntime,
    cx: &mut gpui::App,
) -> (
    gpui::Task<gpui::Result<gpui::WindowHandle<NativeWindowRoot>>>,
    gpui::Entity<ElixirRoot>,
) {
    use gpui::{
        px, size, AppContext, Bounds, TitlebarOptions, WindowBounds, WindowDecorations,
        WindowOptions,
    };

    let WindowOpenConfig {
        title,
        window_id,
        width,
        height,
        min_size,
        resizable,
        content_chrome,
        close_request,
        focus,
        blur,
    } = config;
    let bounds = Bounds::centered(None, size(px(width), px(height)), cx);
    let window_min_size = min_size.map(|(width, height)| size(px(width), px(height)));
    let titlebar = content_chrome.then(|| TitlebarOptions {
        title: Some(title.clone().into()),
        appears_transparent: true,
        traffic_light_position: Some(gpui::point(px(9.0), px(9.0))),
    });
    let titlebar = if content_chrome {
        titlebar
    } else {
        Some(TitlebarOptions {
            title: Some(title.clone().into()),
            ..Default::default()
        })
    };
    let window_decorations = content_chrome.then_some(WindowDecorations::Client);
    let headless = runtime.headless;
    let view = cx.new(|_cx| ElixirRoot::new(window_state, runtime.clone(), window_id, focus, blur));
    let view_for_root = view.clone();

    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            focus: !headless,
            show: !headless,
            is_resizable: resizable,
            window_min_size,
            titlebar,
            app_owns_titlebar_drag: content_chrome,
            window_decorations,
            ..Default::default()
        },
        move |native_window, cx| {
            native_window.set_window_title(&title);
            #[cfg(target_os = "windows")]
            if headless {
                // `WindowsWindow::open` skips `SetWindowPlacement` when `show` is false,
                // leaving the hidden HWND at `CW_USEDEFAULT` and the D3D11 render target at
                // 1x1 until resized. `SetWindowPos` without `SWP_SHOWWINDOW` resizes it
                // while keeping it hidden.
                native_window.resize(size(px(width), px(height)));
            }
            if close_request {
                let runtime = runtime.clone();
                native_window.on_window_should_close(cx, move |_window, _cx| {
                    let _ = push_event(&runtime, NativeEvent::WindowCloseRequest { window_id });
                    false
                });
            }
            native_window_root(view_for_root.clone(), native_window, cx)
        },
    );

    (task, view)
}

#[cfg(feature = "components")]
fn native_window_root(
    view: gpui::Entity<ElixirRoot>,
    native_window: &mut gpui::Window,
    cx: &mut gpui::App,
) -> gpui::Entity<NativeWindowRoot> {
    use gpui::AppContext;

    cx.new(|cx| gpui_component::Root::new(view, native_window, cx))
}

#[cfg(not(feature = "components"))]
fn native_window_root(
    view: gpui::Entity<ElixirRoot>,
    _native_window: &mut gpui::Window,
    _cx: &mut gpui::App,
) -> gpui::Entity<NativeWindowRoot> {
    view
}
