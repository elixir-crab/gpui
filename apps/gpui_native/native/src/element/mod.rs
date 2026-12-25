use crate::*;

pub(crate) mod component;
#[cfg(feature = "components")]
pub(crate) mod component_registry;
#[cfg(feature = "components")]
pub(crate) mod controlled;
pub(crate) mod event;

use event::{apply_click_event, apply_input_events};

#[cfg(feature = "real-gpui")]
pub(crate) struct ElementRenderContext<'a, 'cx> {
    pub(crate) runtime: SharedRuntime,
    pub(crate) window_id: u64,
    pub(crate) next_element_id: usize,
    /// Pre-order position in the rendered tree, used only for `InspectMeta::index`.
    /// Never used for GPUI element ids, input keys, scroll keys, or focus keys.
    pub(crate) tree_index: usize,
    pub(crate) id_namespace: String,
    pub(crate) active_input_ids: &'a mut HashSet<String>,
    pub(crate) input_entities: &'a mut HashMap<String, gpui::Entity<NativeTextInput>>,
    #[cfg(feature = "components")]
    pub(crate) components: &'a mut component_registry::ComponentRegistry,
    pub(crate) window: &'a mut gpui::Window,
    pub(crate) cx: &'a mut gpui::Context<'cx, ElixirRoot>,
}

#[cfg(feature = "real-gpui")]
impl ElementRenderContext<'_, '_> {
    fn allocate_element_id(&mut self) -> usize {
        let element_id = self.next_element_id;
        self.next_element_id += 1;
        element_id
    }

    fn allocate_tree_index(&mut self) -> usize {
        let tree_index = self.tree_index;
        self.tree_index += 1;
        tree_index
    }

    /// The tree position allocated for the node currently being rendered.
    #[cfg(feature = "components")]
    pub(crate) fn current_tree_index(&self) -> usize {
        self.tree_index.saturating_sub(1)
    }

    /// Numbers what renders next from inside the node at tree position `index`: for a
    /// component that renders a child component's children itself, not through
    /// `ElementNode::render` (a popover's trigger, a sidebar's header).
    #[cfg(feature = "components")]
    pub(crate) fn enter_tree(&mut self, index: usize) {
        self.tree_index = index + 1;
    }

    /// Renders `node`, a child at tree position `index` of the component rendering it.
    #[cfg(feature = "components")]
    pub(crate) fn render_at_tree(&mut self, index: usize, node: ElementNode) -> gpui::AnyElement {
        self.tree_index = index;
        node.render(self)
    }
}

/// Appends `children` to `element`, attaching a `children_recorder` when inspection is
/// enabled so component controls directly inside `element` (slots, lazy items, table
/// cells, the root viewport, plain containers) record their bounds. `offset` is the
/// number of synthetic children already added to `element` before `children`.
#[cfg(feature = "real-gpui")]
pub(crate) fn render_inspected_children(
    mut element: gpui::Div,
    offset: usize,
    children: Vec<ElementNode>,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::Div {
    use gpui::ParentElement;

    let inspecting = context.runtime.inspector.enabled();
    let mut component_metas = Vec::new();
    for (position, child) in children.into_iter().enumerate() {
        if inspecting {
            if let Some(meta) = crate::inspect::component_meta(
                &child,
                context.tree_index,
                context.window_id,
                &context.id_namespace,
            ) {
                component_metas.push((offset + position, meta));
            }
        }
        element = element.child(child.render(context));
    }
    if !component_metas.is_empty() {
        element = element.on_children_prepainted(crate::inspect::children_recorder(
            component_metas,
            context.runtime.clone(),
            context.window_id,
        ));
    }
    element
}

/// Renders `child`, attaching a layout-transparent observer when inspection is enabled
/// and `child` is a component control, so controls placed directly in non-`Div` widget
/// slots (accordion items, sidebar headers, split panes, buttons, checkboxes) are
/// recorded without adding wrapper elements.
#[cfg(all(feature = "real-gpui", feature = "components"))]
pub(crate) fn render_inspected_child(
    child: ElementNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let meta = context.runtime.inspector.enabled().then(|| {
        crate::inspect::component_meta(
            &child,
            context.tree_index,
            context.window_id,
            &context.id_namespace,
        )
    });
    let rendered = child.render(context);
    match meta.flatten() {
        Some(meta) => crate::inspect::observe_element(
            rendered,
            meta,
            context.runtime.clone(),
            context.window_id,
        ),
        None => rendered,
    }
}

/// The tree position of each of `children`, the children of the node at `index`.
#[cfg(feature = "components")]
pub(crate) fn child_positions(index: usize, children: &[ElementNode]) -> Vec<usize> {
    let mut next = index + 1;
    children
        .iter()
        .map(|child| {
            let position = next;
            next += child.tree_len();
            position
        })
        .collect()
}

/// Records a lazily rendered item (a virtual list's row) at tree position `index`: its
/// element, a child of the item's own `div`, reports that div's bounds.
#[cfg(feature = "components")]
pub(crate) fn item_observer(
    index: usize,
    id: &str,
    tag: &str,
    clickable: bool,
    runtime: &SharedRuntime,
    window_id: u64,
) -> Option<gpui::AnyElement> {
    runtime.inspector.enabled().then(|| {
        let meta = crate::inspect::InspectMeta {
            id: Some(id.to_string()),
            features: if clickable {
                vec!["click".to_string()]
            } else {
                Vec::new()
            },
            ..crate::inspect::InspectMeta::leaf(index, tag, None, None)
        };
        crate::inspect::element_observer(meta, runtime.clone(), window_id)
    })
}

/// Records a lazily rendering collection at tree position `index`, scrolled by `scroll`
/// (feature `scroll_x` when it scrolls sideways too, as a data table's columns do) and,
/// when it takes keyboard focus, focused through `focus`. Its element is its first
/// child, so it is recorded before (under) its items.
#[cfg(feature = "components")]
pub(crate) fn collection_observer(
    index: usize,
    id: &str,
    tag: &str,
    scroll: crate::inspect::InspectScroll,
    focus: Option<gpui::FocusHandle>,
    context: &ElementRenderContext<'_, '_>,
) -> Option<gpui::AnyElement> {
    context.runtime.inspector.enabled().then(|| {
        let mut features = vec!["scroll".to_string()];
        if matches!(scroll, crate::inspect::InspectScroll::Grid { .. }) {
            features.push("scroll_x".to_string());
        }
        if focus.is_some() {
            features.push("focus".to_string());
        }
        let meta = crate::inspect::InspectMeta {
            id: Some(id.to_string()),
            features,
            focus,
            scroll: Some(scroll),
            ..crate::inspect::InspectMeta::leaf(index, tag, None, None)
        };
        crate::inspect::element_observer(meta, context.runtime.clone(), context.window_id)
    })
}

#[cfg(feature = "real-gpui")]
impl ElementNode {
    pub(crate) fn empty_root() -> Self {
        Self::Div(ContainerNode {
            tag: GeneratedElementTag::Div,
            style: StyleAttrs::default(),
            id: None,
            accessibility: AccessibilitySemantics::default(),
            children: Vec::new(),
            click: None,
            bounds_change: None,
            focus_request: 0,
            focus: None,
            blur: None,
            motion_request: 0,
            motion_duration: 180,
            motion_delay: 0,
            motion_easing: "ease_out".to_string(),
            motion_policy: "respect_system".to_string(),
            motion_from_opacity: 1.0,
            motion_from_x: 0.0,
            motion_from_y: 0.0,
            window_control: None,
        })
    }

    pub(crate) fn render(self, context: &mut ElementRenderContext<'_, '_>) -> gpui::AnyElement {
        let element_id = context.allocate_element_id();
        let tree_index = context.allocate_tree_index();
        let inspecting = context.runtime.inspector.enabled();

        match self {
            Self::Viewport(node) => render_viewport_primitive(node.children, context),
            Self::Text(node) => {
                if inspecting {
                    let full_text = node.text.clone();
                    let styled = apply_generated_render_styles(gpui::div(), node.style);
                    let styled_text = gpui::StyledText::new(gpui::SharedString::from(node.text));
                    let mut meta = crate::inspect::InspectMeta::leaf(
                        tree_index,
                        "text",
                        None,
                        Some(full_text),
                    );
                    meta.drawn = Some(styled_text.layout().clone());
                    let observer = crate::inspect::element_observer(
                        meta,
                        context.runtime.clone(),
                        context.window_id,
                    );
                    render_inspected_text_primitive(styled, styled_text, observer)
                } else {
                    render_text_primitive(node.text, node.style)
                }
            }
            Self::Image(node) => {
                let observer = inspecting.then(|| {
                    let meta = crate::inspect::InspectMeta::leaf(
                        tree_index,
                        "img",
                        node.label.clone(),
                        None,
                    );
                    crate::inspect::element_observer(
                        meta,
                        context.runtime.clone(),
                        context.window_id,
                    )
                });
                render_image_primitive(
                    node.image,
                    node.style,
                    node.label,
                    format!("{}-image-{element_id}", context.id_namespace),
                    context.runtime.clone(),
                    context.window_id,
                    observer,
                )
            }
            Self::Input(input) => render_input_primitive(element_id, tree_index, input, context),
            Self::AnchoredLayer(layer) => render_anchored_layer_primitive(layer, context),
            Self::TextSurface(surface) => {
                render_text_surface_primitive(element_id, surface, context)
            }
            Self::Div(node) => render_container_primitive(element_id, tree_index, node, context),
            component => {
                if inspecting {
                    // A component takes exactly the tree positions of its nodes, however
                    // many elements it draws (a virtual list renders only visible items):
                    // what follows it stands where the tree has it.
                    let end = tree_index + component.tree_len();
                    let element = render_generated_component_node(component, element_id, context);
                    debug_assert!(
                        context.tree_index <= end,
                        "component rendered past its tree positions: {} > {end}",
                        context.tree_index
                    );
                    context.tree_index = end;
                    element
                } else {
                    render_generated_component_node(component, element_id, context)
                }
            }
        }
    }

    /// Number of pre-order tree positions this node and its descendants occupy.
    pub(crate) fn tree_len(&self) -> usize {
        1 + self.children().iter().map(Self::tree_len).sum::<usize>()
    }

    #[cfg(feature = "components")]
    fn children(&self) -> &[ElementNode] {
        match self {
            Self::Viewport(node) => &node.children,
            Self::Div(node) => &node.children,
            Self::AnchoredLayer(node) => &node.children,
            Self::EdgeFadeComponent(node) => &node.children,
            Self::FrostComponent(node) => &node.children,
            Self::DropTargetComponent(node) => &node.children,
            Self::SplitComponent(node) => &node.children,
            Self::ButtonComponent(node) => &node.children,
            Self::PopoverComponent(node) => &node.children,
            Self::PopoverTriggerComponent(node) => &node.children,
            Self::PopoverContentComponent(node) => &node.children,
            Self::TooltipComponent(node) => &node.children,
            Self::TooltipTriggerComponent(node) => &node.children,
            Self::DialogComponent(node) => &node.children,
            Self::DialogTriggerComponent(node) => &node.children,
            Self::DialogContentComponent(node) => &node.children,
            Self::DropdownMenuComponent(node) => &node.children,
            Self::DropdownMenuTriggerComponent(node) => &node.children,
            Self::CheckboxComponent(node) => &node.children,
            Self::AccordionComponent(node) => &node.children,
            Self::AccordionItemComponent(node) => &node.children,
            Self::VirtualListComponent(node) => &node.children,
            Self::VirtualListItemComponent(node) => &node.children,
            Self::VirtualCollectionComponent(node) => &node.children,
            Self::VirtualItemComponent(node) => &node.children,
            Self::DataTableComponent(node) => &node.children,
            Self::TableRowComponent(node) => &node.children,
            Self::TreeComponent(node) => &node.children,
            Self::TreeItemComponent(node) => &node.children,
            Self::CodeViewerComponent(node) => &node.children,
            Self::SidebarComponent(node) => &node.children,
            Self::SidebarHeaderComponent(node) => &node.children,
            Self::SidebarGroupComponent(node) => &node.children,
            Self::SidebarMenuComponent(node) => &node.children,
            Self::StatusBarComponent(node) => &node.children,
            Self::StatusItemComponent(node) => &node.children,
            Self::TextSurface(_)
            | Self::Input(_)
            | Self::PaintComponent(_)
            | Self::ProgressComponent(_)
            | Self::DropdownMenuItemComponent(_)
            | Self::InputComponent(_)
            | Self::SelectComponent(_)
            | Self::ComboboxComponent(_)
            | Self::SwitchComponent(_)
            | Self::RadioGroupComponent(_)
            | Self::RichTextComponent(_)
            | Self::TableColumnComponent(_)
            | Self::CodeLineComponent(_)
            | Self::SidebarItemComponent(_)
            | Self::SeparatorComponent(_)
            | Self::TabsComponent(_)
            | Self::SliderComponent(_)
            | Self::Image(_)
            | Self::Text(_) => &[],
        }
    }

    #[cfg(not(feature = "components"))]
    fn children(&self) -> &[ElementNode] {
        match self {
            Self::Viewport(node) => &node.children,
            Self::Div(node) => &node.children,
            Self::AnchoredLayer(node) => &node.children,
            Self::EdgeFadeComponent(node) => &node.children,
            Self::FrostComponent(node) => &node.children,
            Self::TextSurface(_)
            | Self::Input(_)
            | Self::PaintComponent(_)
            | Self::Image(_)
            | Self::Text(_) => &[],
        }
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_anchored_layer_primitive(
    layer: AnchoredLayerNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        anchored, deferred, point, px, Anchor, AnchoredPositionMode, IntoElement, ParentElement,
    };

    let _stable_id = layer.id;
    let anchor = match layer.anchor.as_str() {
        "top_right" => Anchor::TopRight,
        "bottom_left" => Anchor::BottomLeft,
        "bottom_right" => Anchor::BottomRight,
        "top_center" => Anchor::TopCenter,
        "bottom_center" => Anchor::BottomCenter,
        "left_center" => Anchor::LeftCenter,
        "right_center" => Anchor::RightCenter,
        _ => Anchor::TopLeft,
    };
    let mut element = anchored()
        .anchor(anchor)
        .position_mode(if layer.position_mode == "window" {
            AnchoredPositionMode::Window
        } else {
            AnchoredPositionMode::Local
        })
        .offset(point(px(layer.offset_x as f32), px(layer.offset_y as f32)));
    if let (Some(x), Some(y)) = (layer.position_x, layer.position_y) {
        element = element.position(point(px(x as f32), px(y as f32)));
    }
    element = match layer.fit.as_str() {
        "snap_to_window" => element.snap_to_window(),
        "snap_with_margin" => element.snap_to_window_with_margin(px(layer.margin as f32)),
        _ => element,
    };
    for child in layer.children {
        element = element.child(child.render(context));
    }
    deferred(element)
        .with_priority(layer.priority as usize)
        .into_any_element()
}

#[cfg(feature = "real-gpui")]
pub(crate) fn install_focus_observers(
    focus_handle: gpui::FocusHandle,
    id: String,
    runtime: SharedRuntime,
    window_id: u64,
    window: &mut gpui::Window,
    cx: &mut gpui::App,
) {
    // GPUI clears `WindowFocusEvent` paths while `window.active` is false, so `on_focus_in`
    // and `on_focus_out` never fire in hidden headless windows; `sync_headless_focus` tracks
    // `FocusHandle::is_focused` / `contains_focused` across headless draws instead.
    if runtime.headless {
        return;
    }

    let runtime_for_focus = runtime.clone();
    let id_for_focus = id.clone();
    window
        .on_focus_in(&focus_handle, cx, move |_window, _cx| {
            let event = runtime_for_focus
                .focus_bindings
                .lock()
                .ok()
                .and_then(|bindings| bindings.get(&(window_id, id_for_focus.clone())).cloned())
                .and_then(|(event, _blur)| event);
            if let Some(event) = event {
                let _ = push_event(
                    &runtime_for_focus,
                    NativeEvent::Focus {
                        kind: InputKind::Focus,
                        window_id,
                        event,
                        id: id_for_focus.clone(),
                    },
                );
            }
        })
        .detach();
    let runtime_for_blur = runtime.clone();
    let id_for_blur = id;
    window
        .on_focus_out(&focus_handle, cx, move |_event, _window, _cx| {
            let event = runtime_for_blur
                .focus_bindings
                .lock()
                .ok()
                .and_then(|bindings| bindings.get(&(window_id, id_for_blur.clone())).cloned())
                .and_then(|(_focus, event)| event);
            if let Some(event) = event {
                let _ = push_event(
                    &runtime_for_blur,
                    NativeEvent::Focus {
                        kind: InputKind::Blur,
                        window_id,
                        event,
                        id: id_for_blur.clone(),
                    },
                );
            }
        })
        .detach();
}

/// Emits `phx-blur` and `phx-focus` events for a hidden headless window by comparing the
/// currently rendered, focused handles (`FocusHandle::is_rendered` + `contains`, neither of
/// which requires OS window activation) against the previous draw's set. Elements that leave
/// the tree stop being rendered and receive one `phx-blur` using the binding they had.
#[cfg(feature = "real-gpui")]
pub(crate) fn sync_headless_focus(
    runtime: &SharedRuntime,
    window_id: u64,
    window: &gpui::Window,
    cx: &gpui::App,
) {
    let focused_handle = window
        .focused(cx)
        .filter(|focused| focused.is_rendered(window));

    let bindings_snapshot: Vec<(String, crate::runtime::FocusBinding)> = runtime
        .focus_bindings
        .lock()
        .map(|bindings| {
            bindings
                .iter()
                .filter(|((win_id, _id), _binding)| *win_id == window_id)
                .map(|((_win_id, id), binding)| (id.clone(), binding.clone()))
                .collect()
        })
        .unwrap_or_default();

    let handles: HashMap<String, gpui::FocusHandle> = runtime
        .focus_handles
        .lock()
        .map(|handles| {
            bindings_snapshot
                .iter()
                .filter_map(|(id, _binding)| {
                    handles
                        .get(&(window_id, id.clone()))
                        .cloned()
                        .map(|handle| (id.clone(), handle))
                })
                .collect()
        })
        .unwrap_or_default();

    let mut now_focused: HashMap<String, Option<String>> = HashMap::new();
    let mut focus_events: HashMap<String, Option<String>> = HashMap::new();
    if let Some(focused_handle) = focused_handle {
        for (id, (focus_event, blur_event)) in bindings_snapshot {
            if handles.get(&id).is_some_and(|handle| {
                handle.is_rendered(window) && handle.contains(&focused_handle, window)
            }) {
                now_focused.insert(id.clone(), blur_event);
                focus_events.insert(id, focus_event);
            }
        }
    }

    let (mut blurred, mut focused) = {
        let Ok(mut states) = runtime.headless_focused.lock() else {
            return;
        };
        let previous = states.entry(window_id).or_default();
        let blurred: Vec<(String, Option<String>)> = previous
            .iter()
            .filter(|(id, _blur)| !now_focused.contains_key(*id))
            .map(|(id, blur)| (id.clone(), blur.clone()))
            .collect();
        let focused: Vec<String> = now_focused
            .keys()
            .filter(|id| !previous.contains_key(*id))
            .cloned()
            .collect();
        if blurred.is_empty() && focused.is_empty() {
            // Keep stored blur bindings up to date in case an element's phx-blur changed.
            *previous = now_focused;
            return;
        }
        *previous = now_focused;
        (blurred, focused)
    };
    blurred.sort_by(|a, b| a.0.cmp(&b.0));
    focused.sort();

    for (id, saved_blur) in blurred {
        let event = runtime
            .focus_bindings
            .lock()
            .ok()
            .and_then(|bindings| bindings.get(&(window_id, id.clone())).cloned())
            .map_or(saved_blur, |(_focus, blur)| blur);
        if let Some(event) = event {
            let _ = push_event(
                runtime,
                NativeEvent::Focus {
                    kind: InputKind::Blur,
                    window_id,
                    event,
                    id,
                },
            );
        }
    }

    for id in focused {
        if let Some(Some(event)) = focus_events.remove(&id) {
            let _ = push_event(
                runtime,
                NativeEvent::Focus {
                    kind: InputKind::Focus,
                    window_id,
                    event,
                    id,
                },
            );
        }
    }
}

#[cfg(feature = "real-gpui")]
fn request_native_focus(
    focus_handle: &gpui::FocusHandle,
    id: String,
    focus_request: u64,
    runtime: SharedRuntime,
    window_id: u64,
    context: &mut ElementRenderContext<'_, '_>,
) {
    let request = runtime
        .focus_requests
        .lock()
        .map(|mut requests| {
            let previous = requests.insert((window_id, id), focus_request).unwrap_or(0);
            focus_request > 0 && focus_request != previous
        })
        .unwrap_or(false);
    if request {
        let requested_focus = focus_handle.clone();
        context.window.defer(context.cx, move |window, cx| {
            requested_focus.focus(window, cx)
        });
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_focus_contract(
    mut element: gpui::Div,
    id: String,
    focus_request: u64,
    focus_event: Option<String>,
    blur_event: Option<String>,
    tab_stop: bool,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::Div {
    use gpui::InteractiveElement;

    let focus_handle = context
        .runtime
        .focus_handles
        .lock()
        .ok()
        .map(|mut handles| {
            handles
                .entry((context.window_id, id.clone()))
                .or_insert_with(|| context.cx.focus_handle())
                .clone()
        })
        .unwrap_or_else(|| context.cx.focus_handle());
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    if let Ok(mut bindings) = runtime.focus_bindings.lock() {
        bindings.insert((window_id, id.clone()), (focus_event, blur_event));
    }
    let install = runtime
        .focus_observers
        .lock()
        .map(|mut observers| observers.insert((window_id, id.clone())))
        .unwrap_or(false);
    if install {
        install_focus_observers(
            focus_handle.clone(),
            id.clone(),
            runtime.clone(),
            window_id,
            context.window,
            context.cx,
        );
    }
    request_native_focus(
        &focus_handle,
        id,
        focus_request,
        runtime,
        window_id,
        context,
    );
    element = element.track_focus(&focus_handle.tab_stop(tab_stop));
    element
}

#[cfg(all(feature = "real-gpui", feature = "components"))]
pub(crate) fn register_test_target(
    element: gpui::Stateful<gpui::Div>,
    id: String,
    focus: Option<gpui::FocusHandle>,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::Stateful<gpui::Div> {
    use gpui::InteractiveElement;

    let element = element.debug_selector(|| id.clone());
    if let Some(focus) = focus {
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((context.window_id, id), focus.clone());
        }
        element.track_focus(&focus)
    } else {
        element
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_viewport_primitive(
    children: Vec<ElementNode>,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, IntoElement, Styled};

    let viewport_size = context.window.viewport_size();
    let element = div()
        .absolute()
        .inset_0()
        .w(viewport_size.width)
        .h(viewport_size.height)
        .flex()
        .flex_col();

    render_inspected_children(element, 0, children, context).into_any_element()
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_text_primitive(text: String, style: StyleAttrs) -> gpui::AnyElement {
    use gpui::{div, IntoElement, ParentElement};

    apply_generated_render_styles(div(), style)
        .child(text)
        .into_any_element()
}

#[cfg(feature = "real-gpui")]
fn render_inspected_text_primitive(
    styled: gpui::Div,
    text: gpui::StyledText,
    observer: gpui::AnyElement,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    styled.child(text).child(observer).into_any_element()
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_image_primitive(
    image: ImageData,
    style: StyleAttrs,
    label: Option<String>,
    element_id: String,
    runtime: SharedRuntime,
    window_id: u64,
    observer: Option<gpui::AnyElement>,
) -> gpui::AnyElement {
    use gpui::{
        div, img, InteractiveElement, IntoElement, ParentElement, Role, StatefulInteractiveElement,
    };

    let image = match image {
        ImageData::Raster(raster) => img(raster.into_render_image()).into_any_element(),
        ImageData::Ref(resource_id) => {
            if let Some(render_image) = runtime
                .resources
                .lock()
                .ok()
                .and_then(|resources| resources.get(&resource_id).cloned())
            {
                img(render_image).into_any_element()
            } else {
                let _ = push_event(
                    &runtime,
                    NativeEvent::MissingResource {
                        window_id,
                        id: resource_id,
                    },
                );
                render_missing_resource_placeholder()
            }
        }
    };

    let mut element = apply_generated_render_styles(div(), style)
        .child(image)
        .children(observer)
        .id(element_id);
    if let Some(label) = label {
        element = element.role(Role::Image).aria_label(label);
    }
    element.into_any_element()
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_missing_resource_placeholder() -> gpui::AnyElement {
    gpui_core::render::missing_resource_placeholder()
}

#[cfg(feature = "real-gpui")]
fn write_accessibility_info(
    node: &mut gpui::accesskit::Node,
    accessibility: &AccessibilitySemantics,
) {
    if let Some(label) = &accessibility.label {
        node.set_label(label.clone());
    }
    if let Some(description) = &accessibility.description {
        node.set_description(description.clone());
    }
    if let Some(value) = &accessibility.value {
        node.set_value(value.clone());
    }
    if let Some(selected) = accessibility.selected {
        node.set_selected(selected);
    }
    if let Some(expanded) = accessibility.expanded {
        node.set_expanded(expanded);
    }
    if let Some(checked) = &accessibility.checked {
        node.set_toggled(checked.toggled());
    }
    if let Some(orientation) = &accessibility.orientation {
        node.set_orientation(orientation.gpui_orientation());
    }
    if accessibility.disabled {
        node.set_disabled();
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_accessibility_semantics(
    mut element: gpui::Stateful<gpui::Div>,
    accessibility: AccessibilitySemantics,
) -> gpui::Stateful<gpui::Div> {
    use gpui::StatefulInteractiveElement;

    if let Some(role) = accessibility.role {
        element = element.role(role.gpui_role());
    }
    if let Some(label) = accessibility.label {
        element = element.aria_label(label);
    }
    if let Some(description) = accessibility.description {
        element = element.aria_description(description);
    }
    if let Some(value) = accessibility.value {
        element = element.aria_value(value);
    }
    if let Some(selected) = accessibility.selected {
        element = element.aria_selected(selected);
    }
    if let Some(expanded) = accessibility.expanded {
        element = element.aria_expanded(expanded);
    }
    if let Some(checked) = accessibility.checked {
        element = element.aria_toggled(checked.toggled());
    }
    if let Some(orientation) = accessibility.orientation {
        element = element.aria_orientation(orientation.gpui_orientation());
    }
    if accessibility.disabled {
        element = element.a11y_synthetic_children(|builder| {
            builder.parent_node().set_disabled();
        });
    }
    element
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_container_semantics(element: gpui::Div, tag: GeneratedElementTag) -> gpui::Div {
    use gpui::Styled;

    match tag {
        GeneratedElementTag::Button => element
            .cursor(gpui::CursorStyle::PointingHand)
            .rounded(gpui::px(6.0))
            .px(gpui::px(10.0))
            .py(gpui::px(6.0)),
        GeneratedElementTag::Scroll => element,
        GeneratedElementTag::List | GeneratedElementTag::Item | GeneratedElementTag::Span => {
            element
        }
        _ => element,
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_text_surface_primitive(
    element_id: usize,
    surface: TextSurfaceNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    component::text_surface::render(element_id, surface, context)
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_input_primitive(
    element_id: usize,
    tree_index: usize,
    input_node: InputNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, AppContext, ParentElement};

    let InputNode {
        style,
        id: stable_id,
        value,
        placeholder,
        focus_request,
        change,
        keydown,
        keyup,
        focus,
        blur,
    } = input_node;
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    let input_id = format!(
        "gpui-elixir-input-{window_id}-{}-{element_id}",
        context.id_namespace
    );
    let focus_enabled = focus_request > 0 || focus.is_some() || blur.is_some();
    let public_id = stable_id.unwrap_or_else(|| input_id.clone());
    if focus_enabled {
        if let Ok(mut bindings) = runtime.focus_bindings.lock() {
            bindings.insert(
                (window_id, public_id.clone()),
                (focus.clone(), blur.clone()),
            );
        }
    }
    context.active_input_ids.insert(input_id.clone());
    let input = if let Some(input) = context.input_entities.get(&input_id).cloned() {
        context.cx.update_entity(&input, |input, _cx| {
            input.update_props(value.clone(), placeholder.clone(), change.clone());
        });
        input
    } else {
        let input = context.cx.new(|cx| {
            NativeTextInput::new(
                input_id.clone(),
                runtime.clone(),
                window_id,
                value.clone(),
                placeholder.clone(),
                change.clone(),
                cx,
            )
        });
        context
            .input_entities
            .insert(input_id.clone(), input.clone());
        input
    };

    let focus_handle = input.read(context.cx).native_focus_handle();
    let inspecting = runtime.inspector.enabled();
    if inspecting {
        if let Ok(mut handles) = runtime.focus_handles.lock() {
            handles.insert((window_id, public_id.clone()), focus_handle.clone());
        }
    }
    let observer = inspecting.then(|| {
        crate::inspect::element_observer(
            crate::inspect::InspectMeta {
                id: Some(public_id.clone()),
                index: tree_index as u32,
                tag: "text_input".to_string(),
                features: vec!["focus".to_string()],
                role: Some("textbox".to_string()),
                label: placeholder.clone(),
                text: None,
                focus: Some(focus_handle.clone()),
                value_key: Some(input_id.clone()),
                value: None,
                owner: None,
                drawn: None,
                scroll: None,
            },
            runtime.clone(),
            window_id,
        )
    });
    let install = if focus_enabled {
        runtime
            .focus_observers
            .lock()
            .map(|mut observers| observers.insert((window_id, public_id.clone())))
            .unwrap_or(false)
    } else {
        false
    };
    if install {
        install_focus_observers(
            focus_handle.clone(),
            public_id.clone(),
            runtime.clone(),
            window_id,
            context.window,
            context.cx,
        );
    }
    if focus_enabled {
        request_native_focus(
            &focus_handle,
            public_id,
            focus_request,
            runtime.clone(),
            window_id,
            context,
        );
    }

    let element = apply_generated_render_styles(div(), style)
        .child(input)
        .children(observer);
    apply_input_events(element, input_id, keydown, keyup, runtime, window_id)
}

#[cfg(feature = "real-gpui")]
pub(crate) struct ContainerMotion {
    stable_id: String,
    request: u64,
    duration_ms: u64,
    delay_ms: u64,
    easing: String,
    enabled: bool,
    from_opacity: f64,
    from_x: f64,
    from_y: f64,
}

impl<E: gpui::IntoElement + 'static> gpui::Element for MotionElement<E> {
    type RequestLayoutState = <gpui::AnimationElement<E> as gpui::Element>::RequestLayoutState;
    type PrepaintState = <gpui::AnimationElement<E> as gpui::Element>::PrepaintState;

    fn id(&self) -> Option<gpui::ElementId> {
        gpui::Element::id(&self.animation)
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        gpui::Element::source_location(&self.animation)
    }

    fn a11y_role(&self) -> Option<gpui::Role> {
        self.accessibility
            .role
            .as_ref()
            .map(AccessibilityRole::gpui_role)
    }

    fn write_a11y_info(&self, node: &mut gpui::accesskit::Node) {
        write_accessibility_info(node, &self.accessibility);
        for action in &self.actions {
            node.add_action(*action);
        }
    }

    fn request_layout(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> (gpui::LayoutId, Self::RequestLayoutState) {
        self.animation.request_layout(id, inspector_id, window, cx)
    }

    fn prepaint(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        state: &mut Self::RequestLayoutState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> Self::PrepaintState {
        self.animation
            .prepaint(id, inspector_id, bounds, state, window, cx)
    }

    fn paint(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        request_layout: &mut Self::RequestLayoutState,
        prepaint: &mut Self::PrepaintState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) {
        self.animation.paint(
            id,
            inspector_id,
            bounds,
            request_layout,
            prepaint,
            window,
            cx,
        );
    }
}

#[cfg(feature = "real-gpui")]
struct MotionElement<E> {
    animation: gpui::AnimationElement<E>,
    accessibility: AccessibilitySemantics,
    actions: Vec<gpui::AccessibleAction>,
}

#[cfg(feature = "real-gpui")]
fn apply_container_motion(
    element: gpui::Stateful<gpui::Div>,
    motion: ContainerMotion,
    accessibility: AccessibilitySemantics,
    actions: Vec<gpui::AccessibleAction>,
) -> gpui::AnyElement {
    use gpui::{Animation, AnimationExt, IntoElement, Styled};
    use std::time::Duration;

    if !motion.enabled {
        return apply_accessibility_semantics(element, accessibility).into_any_element();
    }

    let id = format!("gpui-motion-{}-{}", motion.stable_id, motion.request);
    let duration_ms = motion.duration_ms.max(1);
    let total_ms = duration_ms.saturating_add(motion.delay_ms);
    let easing = motion.easing;
    let delay_ms = motion.delay_ms;
    let animation = Animation::new(Duration::from_millis(total_ms)).with_easing(move |delta| {
        let elapsed_ms = delta * total_ms as f32;
        let progress = ((elapsed_ms - delay_ms as f32) / duration_ms as f32).clamp(0.0, 1.0);
        motion_easing(&easing, progress)
    });
    let from_opacity = motion.from_opacity;
    let from_x = motion.from_x;
    let from_y = motion.from_y;

    MotionElement {
        animation: element
            .relative()
            .with_animation(id, animation, move |element, delta| {
                element
                    .opacity(lerp(from_opacity as f32, 1.0, delta))
                    .left(gpui::px(lerp(from_x as f32, 0.0, delta)))
                    .top(gpui::px(lerp(from_y as f32, 0.0, delta)))
            }),
        accessibility,
        actions,
    }
    .into_any_element()
}

#[cfg(feature = "real-gpui")]
fn motion_easing(easing: &str, delta: f32) -> f32 {
    gpui_core::render::motion_easing(easing, delta)
}

#[cfg(feature = "real-gpui")]
fn lerp(from: f32, to: f32, delta: f32) -> f32 {
    gpui_core::render::lerp(from, to, delta)
}

#[cfg(all(test, feature = "real-gpui"))]
mod motion_tests {
    use super::{lerp, motion_easing};

    #[test]
    fn easing_presets_are_bounded_and_reach_endpoints() {
        for easing in ["linear", "ease_in", "ease_out", "ease_in_out"] {
            assert_eq!(motion_easing(easing, 0.0), 0.0);
            assert_eq!(motion_easing(easing, 1.0), 1.0);
            assert!((0.0..=1.0).contains(&motion_easing(easing, 0.5)));
        }
    }

    #[test]
    fn interpolation_reaches_declared_endpoints() {
        assert_eq!(lerp(-12.0, 0.0, 0.0), -12.0);
        assert_eq!(lerp(-12.0, 0.0, 1.0), 0.0);
        assert_eq!(lerp(0.25, 1.0, 0.5), 0.625);
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_window_control(
    mut element: gpui::Stateful<gpui::Div>,
    control: Option<String>,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::Stateful<gpui::Div> {
    use gpui::{InteractiveElement, MouseButton, StatefulInteractiveElement, WindowControlArea};

    #[cfg(not(target_os = "windows"))]
    let headless = runtime.headless;

    match control.as_deref() {
        Some("drag") => {
            element = element.window_control_area(WindowControlArea::Drag);
            #[cfg(not(target_os = "windows"))]
            if !headless {
                element = element.on_mouse_down(MouseButton::Left, move |event, window, _cx| {
                    if event.click_count == 2 {
                        #[cfg(target_os = "macos")]
                        window.titlebar_double_click();
                        #[cfg(not(target_os = "macos"))]
                        window.zoom_window();
                    } else {
                        window.start_window_move();
                    }
                });
            }
        }
        Some("close") => {
            element = element.window_control_area(WindowControlArea::Close);
            #[cfg(not(target_os = "windows"))]
            {
                element = element.on_click(move |_event, _window, _cx| {
                    let _ = push_event(&runtime, NativeEvent::WindowCloseRequest { window_id });
                });
            }
        }
        Some("maximize") => {
            element = element.window_control_area(WindowControlArea::Max);
            #[cfg(not(target_os = "windows"))]
            if !headless {
                element = element.on_click(|_event, window, _cx| window.zoom_window());
            }
        }
        Some("minimize") => {
            element = element.window_control_area(WindowControlArea::Min);
            #[cfg(not(target_os = "windows"))]
            if !headless {
                element = element.on_click(|_event, window, _cx| window.minimize_window());
            }
        }
        _ => {}
    }

    element
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_container_primitive(
    element_id: usize,
    tree_index: usize,
    node: ContainerNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, InteractiveElement, ParentElement, StatefulInteractiveElement};

    let ContainerNode {
        tag,
        style,
        id: stable_id,
        accessibility,
        children,
        click,
        bounds_change,
        focus_request,
        focus,
        blur,
        motion_request,
        motion_duration,
        motion_delay,
        motion_easing,
        motion_policy,
        motion_from_opacity,
        motion_from_x,
        motion_from_y,
        window_control,
    } = node;
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    let mut element = apply_generated_render_styles(div(), style);
    element = apply_container_semantics(element, tag);

    let inspecting = runtime.inspector.enabled();
    let synthetic_children = usize::from(bounds_change.is_some()) + usize::from(inspecting);

    if let Some(event) = bounds_change {
        use gpui::Styled;

        let id = stable_id
            .clone()
            .expect("bounds-observed containers require stable IDs");
        let runtime_for_bounds = runtime.clone();
        let observer = gpui::canvas(
            move |bounds, _window, _cx| {
                let value = crate::event::ElementBoundsGeometry {
                    id: id.clone(),
                    x: f32::from(bounds.origin.x) as f64,
                    y: f32::from(bounds.origin.y) as f64,
                    width: f32::from(bounds.size.width) as f64,
                    height: f32::from(bounds.size.height) as f64,
                    coordinate_space: "window_native_pixels".to_string(),
                };
                let changed = runtime_for_bounds
                    .element_bounds
                    .lock()
                    .map(|mut known| {
                        let key = (window_id, id.clone());
                        if known.get(&key) == Some(&value)
                            || (known.len() >= 256 && !known.contains_key(&key))
                        {
                            false
                        } else {
                            known.insert(key, value.clone());
                            true
                        }
                    })
                    .unwrap_or(false);
                if changed {
                    let _ = push_event(
                        &runtime_for_bounds,
                        NativeEvent::Bounds {
                            window_id,
                            event: event.clone(),
                            value,
                        },
                    );
                }
            },
            |_bounds, _prepaint, _window, _cx| {},
        )
        .absolute()
        .inset_0();
        element = element.child(observer);
    }

    if inspecting {
        let features = [
            (click.is_some(), "click"),
            (
                focus_request > 0 || focus.is_some() || blur.is_some(),
                "focus",
            ),
            (tag == GeneratedElementTag::Scroll, "scroll"),
        ]
        .into_iter()
        .filter(|(has, _name)| *has)
        .map(|(_has, name)| name.to_string())
        .collect();
        let meta = crate::inspect::InspectMeta {
            id: stable_id.clone(),
            index: tree_index as u32,
            tag: format!("{tag:?}").to_lowercase(),
            features,
            role: accessibility
                .role
                .map(|role| format!("{role:?}").to_lowercase()),
            label: accessibility.label.clone(),
            text: None,
            focus: None,
            value_key: None,
            value: None,
            owner: None,
            drawn: None,
            scroll: None,
        };
        element = element.child(crate::inspect::element_observer(
            meta,
            runtime.clone(),
            window_id,
        ));
    }

    element = render_inspected_children(element, synthetic_children, children, context);

    let motion = |stable_id: String| ContainerMotion {
        stable_id,
        request: motion_request,
        duration_ms: motion_duration,
        delay_ms: motion_delay,
        easing: motion_easing,
        enabled: motion_request > 0 && motion_policy != "disabled",
        from_opacity: motion_from_opacity,
        from_x: motion_from_x,
        from_y: motion_from_y,
    };

    let mut accessibility = accessibility;
    if tag == GeneratedElementTag::Button {
        accessibility.role = Some(AccessibilityRole::Button);
    }

    if focus_request > 0 || focus.is_some() || blur.is_some() {
        let id = stable_id
            .clone()
            .expect("focus-enabled containers require stable IDs");
        element = apply_focus_contract(element, id, focus_request, focus, blur, true, context);
    }

    if tag == GeneratedElementTag::Scroll {
        let scroll_id = stable_id.clone().unwrap_or_else(|| {
            format!(
                "gpui-elixir-scroll-{window_id}-{}-{element_id}",
                context.id_namespace
            )
        });
        let element = element.id(scroll_id.clone()).overflow_y_scroll();
        let element = apply_window_control(element, window_control, runtime.clone(), window_id);
        let element = if let Some(event) = click {
            let runtime_for_click = runtime.clone();
            element.on_click(move |_event, _window, _cx| {
                let _ = push_event(
                    &runtime_for_click,
                    NativeEvent::Click {
                        window_id,
                        event: event.clone(),
                    },
                );
            })
        } else {
            element
        };
        apply_container_motion(element, motion(scroll_id), accessibility, vec![])
    } else {
        let element_id =
            stable_id.unwrap_or_else(|| format!("{}-{element_id}", context.id_namespace));
        let element_motion = motion(element_id.clone());
        apply_click_event(
            element,
            element_id,
            click,
            accessibility,
            runtime,
            window_id,
            element_motion,
            window_control,
        )
    }
}
