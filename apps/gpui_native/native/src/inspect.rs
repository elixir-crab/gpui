//! Layout inspection and input injection for running windows (`GPUI.Inspector`): where
//! each element was laid out in the last complete frame, its paint order, interactive
//! features, text runs, and scroll state where supported, plus mouse, wheel, keyboard,
//! focus, and lazy-list reveal input dispatched through GPUI's own event pipeline.
//!
//! Layout recording is off until the first `inspect_layout` call, so a window that nobody
//! inspects pays nothing. While on, every container, text run, image, input, and control
//! records its bounds and metadata each frame; a frame's layout is published when its last
//! element has been prepainted.

use crate::*;
use std::sync::atomic::{AtomicBool, Ordering};

/// One element as laid out in a frame. Coordinates are window points, origin at the
/// window content's top-left.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct InspectElement {
    /// The element's stable `id`, when it has one.
    pub(crate) id: Option<String>,
    /// Pre-order position in the rendered tree (every element and text run counts).
    pub(crate) index: u32,
    pub(crate) tag: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
    /// Prepaint order in the frame: a later element is drawn over an earlier one.
    pub(crate) order: u32,
    /// Interactions the element handles: `click`, `file_drop`, `focus`, `scroll`, `scroll_x`.
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    /// A text run's text, in full even when it is drawn truncated.
    pub(crate) text: Option<String>,
    /// A text run drawn shortened with an ellipsis: `text` is more than shows.
    pub(crate) truncated: bool,
    /// Whether the element (a text input: its field) has keyboard focus.
    pub(crate) focused: bool,
    /// A text input's current text; an open select option's value.
    pub(crate) value: Option<String>,
    /// A part of a control drawn outside the rendered tree (an open select's option):
    /// the control's tree position. `index` is then the part's row among its parts.
    pub(crate) owner: Option<u32>,
    /// The clip in force where the element is painted, `[x, y, width, height]`: the
    /// bounds of its clipping and scrolling ancestors intersected, else the window's.
    pub(crate) clip: Vec<f64>,
    /// A scrollable collection's `[offset_x, offset_y, max_x, max_y]`: how far its content
    /// is scrolled and can be, in window points.
    pub(crate) scroll: Option<Vec<f64>>,
}

/// What scrolls a scrollable element, read when it is recorded.
#[derive(Clone)]
pub(crate) enum InspectScroll {
    /// A uniform list's scroll handle: its bounds are the handle's viewport.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    Handle(gpui::ScrollHandle),
    /// A virtual collection's list (`GPUI.UI.virtual_collection/1`): its bounds are the
    /// list's viewport, once it has been laid out.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    List(gpui::ListState),
    /// A data table's rows (a uniform list's handle) and columns, which scroll sideways on
    /// their own: its bounds are the rows' view.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    Grid {
        rows: gpui::ScrollHandle,
        columns: gpui::ScrollHandle,
    },
}

impl InspectScroll {
    /// The scrolled view's bounds; a list's are `bounds` (the element's own) until the list
    /// has been laid out.
    fn view(&self, bounds: gpui::Bounds<gpui::Pixels>) -> gpui::Bounds<gpui::Pixels> {
        match self {
            Self::Handle(handle) => handle.bounds(),
            Self::Grid { rows, .. } => rows.bounds(),
            Self::List(list) => {
                let view = list.viewport_bounds();
                if view.size.width > gpui::px(0.0) && view.size.height > gpui::px(0.0) {
                    view
                } else {
                    bounds
                }
            }
        }
    }
}

/// What an element contributes to the layout, besides its bounds.
#[derive(Default)]
pub(crate) struct InspectMeta {
    pub(crate) id: Option<String>,
    pub(crate) index: u32,
    pub(crate) tag: String,
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    pub(crate) text: Option<String>,
    /// The handle saying whether it is focused; else the one registered under its id.
    pub(crate) focus: Option<gpui::FocusHandle>,
    /// The `input_values` key of a text input's current text.
    pub(crate) value_key: Option<String>,
    /// A value that doesn't change while it is shown (an open select option's).
    pub(crate) value: Option<String>,
    /// `InspectElement::owner`.
    pub(crate) owner: Option<u32>,
    /// A text run's layout, prepainted before its record: what it draws of `text`.
    pub(crate) drawn: Option<gpui::TextLayout>,
    /// `InspectElement::scroll`.
    pub(crate) scroll: Option<InspectScroll>,
}

/// What a record observed while the element was prepainted.
struct Observed {
    focused: bool,
    value: Option<String>,
    clip: Vec<f64>,
    truncated: bool,
    scroll: Option<Vec<f64>>,
}

impl InspectMeta {
    /// A text run or image: no id, no interactions.
    pub(crate) fn leaf(
        index: usize,
        tag: &str,
        label: Option<String>,
        text: Option<String>,
    ) -> Self {
        Self {
            id: None,
            index: index as u32,
            tag: tag.to_string(),
            features: Vec::new(),
            role: None,
            label,
            text,
            focus: None,
            value_key: None,
            value: None,
            owner: None,
            drawn: None,
            scroll: None,
        }
    }
}

#[derive(Default)]
struct WindowLayout {
    /// Whether anything in the window had keyboard focus when the frame ended.
    focus: bool,
    building: Vec<InspectElement>,
    published: Vec<InspectElement>,
    /// The tree generation the frame being built draws, and the published one drew.
    building_generation: u64,
    generation: u64,
    /// The window draw (counted by the content layer's begin markers) the frame being
    /// built belongs to, and the published one: a dialog layer stands in the window's
    /// layout only when it was drawn in the content's latest draw (a closed dialog's
    /// content can stay mounted, no longer drawn).
    draws: u64,
    building_draw: u64,
    published_draw: u64,
    /// Sequence of dialog layers begun during the current window draw, so `snapshot`
    /// appends open dialogs in paint order after the content layer.
    layer_seq: u64,
    building_order: u64,
    published_order: u64,
    frame: u64,
    /// The frame being built was published: what is still painted corrects that one.
    closed: bool,
    viewport: (f64, f64),
}

/// Layer id of a window's own content. Each open dialog root gets a distinct non-zero id
/// (`next_dialog_layer`) because gpui renders each dialog as its own view.
pub(crate) const CONTENT_LAYER: u64 = 0;

/// Allocates a unique layer id for a dialog root (`> CONTENT_LAYER`).
#[cfg(any(feature = "components", test))]
pub(crate) fn next_dialog_layer() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

thread_local! {
    /// The layer of the root being rendered: observers created meanwhile record into it.
    static LAYER: std::cell::Cell<u64> = const { std::cell::Cell::new(CONTENT_LAYER) };
    /// The generation of the window tree being rendered.
    static GENERATION: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

/// Runs `render`, the rendering of a window's tree of `generation`, so the observers it
/// creates record into `layer`.
pub(crate) fn in_layer<R>(layer: u64, generation: u64, render: impl FnOnce() -> R) -> R {
    let previous = LAYER.with(|current| current.replace(layer));
    let previous_generation = GENERATION.with(|current| current.replace(generation));
    let result = render();
    LAYER.with(|current| current.set(previous));
    GENERATION.with(|current| current.set(previous_generation));
    result
}

pub(crate) fn current_layer() -> u64 {
    LAYER.with(|current| current.get())
}

/// The generation of the window tree being rendered (`in_layer`): a dialog's content or
/// lazy list item is part of it.
#[cfg(feature = "components")]
pub(crate) fn current_generation() -> u64 {
    GENERATION.with(|current| current.get())
}

pub(crate) type LayerKey = (u64, u64);

pub(crate) struct Inspector {
    enabled: AtomicBool,
    layers: Mutex<HashMap<LayerKey, WindowLayout>>,
    /// Guarded by an atomic flag so collections pay no lock cost when no reveal is pending.
    has_reveals: AtomicBool,
    /// One-shot item reveals requested by `scroll_to` for lazily rendered collections,
    /// keyed by `(window_id, collection_id)`.
    reveals: Mutex<HashMap<(u64, String), usize>>,
}

/// A published layout: the frame number, the window's content size in points, its
/// elements in paint order (open dialogs after the window's own), whether anything
/// had keyboard focus, and the generation of the window tree the frame drew.
pub(crate) struct WindowSnapshot {
    pub(crate) frame: u64,
    pub(crate) viewport: (f64, f64),
    pub(crate) elements: Vec<InspectElement>,
    pub(crate) focus: bool,
    pub(crate) generation: u64,
}

impl Inspector {
    pub(crate) fn new() -> Self {
        Self {
            enabled: AtomicBool::new(false),
            layers: Mutex::new(HashMap::new()),
            has_reveals: AtomicBool::new(false),
            reveals: Mutex::new(HashMap::new()),
        }
    }

    pub(crate) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    /// Turns recording on; true when it was off (the caller should request a frame).
    pub(crate) fn enable(&self) -> bool {
        !self.enabled.swap(true, Ordering::AcqRel)
    }

    fn begin_frame(&self, key: LayerKey, viewport: (f64, f64), generation: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            let content = layers.entry((key.0, CONTENT_LAYER)).or_default();
            if key.1 == CONTENT_LAYER {
                content.draws += 1;
                content.layer_seq = 0;
            } else {
                content.layer_seq += 1;
            }
            let draw = content.draws;
            let order = content.layer_seq;
            let layout = layers.entry(key).or_default();
            layout.building.clear();
            layout.closed = false;
            layout.viewport = viewport;
            layout.building_generation = generation;
            layout.building_draw = draw;
            layout.building_order = order;
        }
    }

    fn record(
        &self,
        key: LayerKey,
        meta: &InspectMeta,
        bounds: gpui::Bounds<gpui::Pixels>,
        observed: Observed,
    ) {
        if let Ok(mut layers) = self.layers.lock() {
            let building = &mut layers.entry(key).or_default().building;
            let order = building.len() as u32;
            building.push(InspectElement {
                id: meta.id.clone(),
                index: meta.index,
                tag: meta.tag.clone(),
                x: f32::from(bounds.origin.x) as f64,
                y: f32::from(bounds.origin.y) as f64,
                width: f32::from(bounds.size.width) as f64,
                height: f32::from(bounds.size.height) as f64,
                order,
                features: meta.features.clone(),
                role: meta.role.clone(),
                label: meta.label.clone(),
                text: meta.text.clone(),
                truncated: observed.truncated,
                focused: observed.focused,
                value: observed.value,
                owner: meta.owner,
                clip: observed.clip,
                scroll: observed.scroll,
            });
        }
    }

    /// Sets the bounds and scroll of the scrollable element at tree position `index` in
    /// `key`'s last record of it (a list's, once it has been laid out).
    fn set_scroll(
        &self,
        key: LayerKey,
        index: u32,
        bounds: gpui::Bounds<gpui::Pixels>,
        scroll: Vec<f64>,
    ) {
        if let Ok(mut layers) = self.layers.lock() {
            if let Some(layout) = layers.get_mut(&key) {
                let target = if layout.closed {
                    &mut layout.published
                } else {
                    &mut layout.building
                };
                if let Some(element) = target
                    .iter_mut()
                    .rev()
                    .find(|e| e.index == index && e.owner.is_none())
                {
                    element.x = f32::from(bounds.origin.x) as f64;
                    element.y = f32::from(bounds.origin.y) as f64;
                    element.width = f32::from(bounds.size.width) as f64;
                    element.height = f32::from(bounds.size.height) as f64;
                    element.scroll = Some(scroll);
                }
            }
        }
    }

    /// Publishes the window's current draw, its content and any open dialogs' together, so
    /// a reader never sees one without the other. Dialog layers from a different tree
    /// generation (for example, a dialog removed from the tree while still animating out)
    /// are left out. `focus` is whether anything in the window has keyboard focus.
    fn publish(&self, window_id: u64, focus: bool) {
        if let Ok(mut layers) = self.layers.lock() {
            let Some((draw, content_generation)) = layers
                .get(&(window_id, CONTENT_LAYER))
                .map(|content| (content.draws, content.building_generation))
            else {
                return;
            };
            for ((id, layer), layout) in layers.iter_mut() {
                if *id != window_id || layout.building_draw != draw {
                    continue;
                }
                if *layer != CONTENT_LAYER && layout.building_generation != content_generation {
                    layout.building.clear();
                    layout.closed = true;
                    continue;
                }
                layout.published = std::mem::take(&mut layout.building);
                layout.generation = layout.building_generation;
                layout.published_draw = draw;
                layout.published_order = layout.building_order;
                layout.closed = true;
                layout.focus = focus;
                layout.frame += 1;
            }
        }
        self.clear_reveals(window_id);
    }

    pub(crate) fn snapshot(&self, window_id: u64) -> Option<WindowSnapshot> {
        let layers = self.layers.lock().ok()?;
        let content = layers.get(&(window_id, CONTENT_LAYER))?;
        let mut elements = content.published.clone();
        let generation = content.generation;

        // Open dialogs drawn in the same window draw as the content, in paint order.
        if content.published_draw > 0 {
            let mut dialogs: Vec<_> = layers
                .iter()
                .filter(|((id, layer), dialog)| {
                    *id == window_id
                        && *layer != CONTENT_LAYER
                        && dialog.published_draw == content.published_draw
                        && dialog.generation == generation
                })
                .collect();
            dialogs.sort_by_key(|((_id, layer), dialog)| (dialog.published_order, *layer));

            for (_key, dialog) in dialogs {
                let offset = elements.len() as u32;
                elements.extend(dialog.published.iter().map(|element| InspectElement {
                    order: element.order + offset,
                    ..element.clone()
                }));
            }
        }
        Some(WindowSnapshot {
            frame: content.frame,
            viewport: content.viewport,
            elements,
            focus: content.focus,
            generation,
        })
    }

    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.retain(|(id, _layer), _layout| *id != window_id);
        }
        self.clear_reveals(window_id);
    }

    /// Drops any unconsumed reveal requests for `window_id` once a frame has drawn, so a
    /// reveal for a missing collection cannot act on a later one and subsequent frames take
    /// no lock.
    pub(crate) fn clear_reveals(&self, window_id: u64) {
        if !self.has_reveals.load(Ordering::Acquire) {
            return;
        }
        if let Ok(mut reveals) = self.reveals.lock() {
            reveals.retain(|(id, _collection), _position| *id != window_id);
            if reveals.is_empty() {
                self.has_reveals.store(false, Ordering::Release);
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn has_reveals(&self) -> bool {
        self.has_reveals.load(Ordering::Acquire)
    }

    /// Asks the lazy collection `collection` in `window_id` to scroll item `position`
    /// into view when it next renders.
    pub(crate) fn request_reveal(&self, window_id: u64, collection: String, position: usize) {
        if let Ok(mut reveals) = self.reveals.lock() {
            reveals.insert((window_id, collection), position);
            self.has_reveals.store(true, Ordering::Release);
        }
    }

    /// Consumes a pending reveal request for `collection` in `window_id`, if any.
    #[cfg(any(feature = "components", test))]
    pub(crate) fn take_reveal(&self, window_id: u64, collection: &str) -> Option<usize> {
        if !self.has_reveals.load(Ordering::Acquire) {
            return None;
        }
        let mut reveals = self.reveals.lock().ok()?;
        let position = reveals.remove(&(window_id, collection.to_string()));
        if reveals.is_empty() {
            self.has_reveals.store(false, Ordering::Release);
        }
        position
    }

    /// A dialog closed: its content is no longer on screen.
    #[cfg(any(feature = "components", test))]
    pub(crate) fn forget_layer(&self, window_id: u64, layer: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.remove(&(window_id, layer));
        }
    }
}

/// What a control component (button, input, checkbox, select, combobox, switch) or a text
/// surface records: its id, kind and label. Components draw their own elements, so their
/// parent records their bounds (`children_recorder`). None for other nodes.
#[cfg(feature = "components")]
pub(crate) fn component_meta(
    node: &ElementNode,
    index: usize,
    window_id: u64,
    namespace: &str,
) -> Option<InspectMeta> {
    // A text input reads what it shows now, not what the view last rendered.
    let value_key = match node {
        ElementNode::InputComponent(n) if !n.masked => Some(
            crate::element::component::form::input_value_key(window_id, namespace, &n.id),
        ),
        _ => None,
    };
    let no_label = String::new();
    let (tag, id, label, features): (&str, &String, &String, &[&str]) = match node {
        ElementNode::ButtonComponent(n) => ("ui_button", &n.id, &n.label, &["click", "focus"]),
        ElementNode::InputComponent(n) => ("ui_input", &n.id, &n.label, &["focus"]),
        ElementNode::CheckboxComponent(n) => ("ui_checkbox", &n.id, &n.label, &["click"]),
        ElementNode::SelectComponent(n) => ("ui_select", &n.id, &n.label, &["click", "focus"]),
        ElementNode::ComboboxComponent(n) => ("ui_combobox", &n.id, &n.label, &["click", "focus"]),
        ElementNode::SwitchComponent(n) => ("ui_switch", &n.id, &n.label, &["click"]),
        ElementNode::SliderComponent(n) => ("ui_slider", &n.id, &n.label, &["click"]),
        ElementNode::RadioGroupComponent(n) => ("ui_radio_group", &n.id, &n.label, &["click"]),
        ElementNode::TabsComponent(n) => ("ui_tabs", &n.id, &no_label, &["click"]),
        ElementNode::ProgressComponent(n) => (
            "ui_progress",
            &n.id,
            n.label.as_ref().unwrap_or(&no_label),
            &[],
        ),
        ElementNode::TextSurface(n) => ("text_surface", &n.id, &no_label, &["focus"]),
        _ => return None,
    };
    Some(InspectMeta {
        id: Some(id.clone()),
        index: index as u32,
        tag: tag.to_string(),
        features: features.iter().map(|f| f.to_string()).collect(),
        role: None,
        label: (!label.is_empty()).then(|| label.clone()),
        text: None,
        focus: None,
        value_key,
        value: None,
        owner: None,
        drawn: None,
        scroll: None,
    })
}

#[cfg(not(feature = "components"))]
pub(crate) fn component_meta(
    _node: &ElementNode,
    _index: usize,
    _window_id: u64,
    _namespace: &str,
) -> Option<InspectMeta> {
    None
}

/// Records the bounds of a container's component children, given as (position among the
/// container's children, meta) pairs.
pub(crate) fn children_recorder(
    metas: Vec<(usize, InspectMeta)>,
    runtime: SharedRuntime,
    window_id: u64,
) -> impl Fn(Vec<gpui::Bounds<gpui::Pixels>>, &mut gpui::Window, &mut gpui::App) + 'static {
    let key = (window_id, current_layer());
    move |bounds, window, _cx| {
        for (position, meta) in &metas {
            if let Some(child) = bounds.get(*position).copied() {
                observe(&runtime, key, meta, child, window);
            }
        }
    }
}

fn positive(value: f32) -> f64 {
    if value > 0.0 {
        value as f64
    } else {
        0.0
    }
}

fn handle_scroll(handle: &gpui::ScrollHandle) -> Vec<f64> {
    let offset = handle.offset();
    let max = handle.max_offset();
    vec![
        positive(-f32::from(offset.x)),
        positive(-f32::from(offset.y)),
        positive(f32::from(max.x)),
        positive(f32::from(max.y)),
    ]
}

/// A list's scroll record (`InspectElement::scroll`): it scrolls vertically only.
fn list_scroll(list: &gpui::ListState) -> Vec<f64> {
    let offset = -f32::from(list.scroll_px_offset_for_scrollbar().y);
    let max = f32::from(list.max_offset_for_scrollbar().y);
    vec![0.0, positive(offset), 0.0, positive(max)]
}

/// Records `meta` at `bounds` with what the window says about it now: whether it has
/// focus, a text input's text, the clip in force and, for a scrollable collection, its
/// scroll offset and maximum.
fn observe(
    runtime: &SharedRuntime,
    key: LayerKey,
    meta: &InspectMeta,
    bounds: gpui::Bounds<gpui::Pixels>,
    window: &gpui::Window,
) {
    let registered = || {
        let id = meta.id.as_ref()?;
        let handles = runtime.focus_handles.lock().ok()?;
        handles.get(&(key.0, id.clone())).cloned()
    };
    let focused = meta
        .focus
        .clone()
        .or_else(registered)
        .is_some_and(|handle| handle.is_focused(window));
    let value = meta
        .value_key
        .as_ref()
        .and_then(|value_key| {
            let values = runtime.input_values.lock().ok()?;
            values.get(value_key).cloned()
        })
        .or_else(|| meta.value.clone());
    let mask = window.content_mask().bounds;
    let clip = vec![
        f32::from(mask.origin.x) as f64,
        f32::from(mask.origin.y) as f64,
        f32::from(mask.size.width) as f64,
        f32::from(mask.size.height) as f64,
    ];
    // The layout joins its lines with newlines as the text has them, so it differs from
    // the text only where truncation cut it short.
    let truncated = match (&meta.drawn, &meta.text) {
        (Some(drawn), Some(text)) => drawn.text() != *text,
        _ => false,
    };
    let (bounds, scroll) = match &meta.scroll {
        Some(InspectScroll::Handle(handle)) => (handle.bounds(), Some(handle_scroll(handle))),
        Some(InspectScroll::Grid { rows, columns }) => {
            let scroll = vec![
                positive(-f32::from(columns.offset().x)),
                positive(-f32::from(rows.offset().y)),
                positive(f32::from(columns.max_offset().x)),
                positive(f32::from(rows.max_offset().y)),
            ];
            (rows.bounds(), Some(scroll))
        }
        Some(view @ InspectScroll::List(list)) => (view.view(bounds), Some(list_scroll(list))),
        None => (bounds, None),
    };
    runtime.inspector.record(
        key,
        meta,
        bounds,
        Observed {
            focused,
            value,
            clip,
            truncated,
            scroll,
        },
    );
}

/// An absolutely positioned, zero-paint child that records its parent's bounds.
pub(crate) fn element_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    layer_observer(meta, runtime, (window_id, current_layer()))
}

/// Wraps a rendered element in a layout-transparent observer that records its exact
/// bounds during prepaint without adding a wrapper `Div` or changing layout/styling.
#[cfg(feature = "components")]
pub(crate) fn observe_element(
    child: gpui::AnyElement,
    meta: InspectMeta,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    InspectedElement {
        child,
        runtime,
        key: (window_id, current_layer()),
        meta,
    }
    .into_any_element()
}

#[cfg(feature = "components")]
struct InspectedElement {
    child: gpui::AnyElement,
    runtime: SharedRuntime,
    key: LayerKey,
    meta: InspectMeta,
}

#[cfg(feature = "components")]
impl gpui::Element for InspectedElement {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<gpui::ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> (gpui::LayoutId, Self::RequestLayoutState) {
        (self.child.request_layout(window, cx), ())
    }

    fn prepaint(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        _request_layout: &mut Self::RequestLayoutState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> Self::PrepaintState {
        observe(&self.runtime, self.key, &self.meta, bounds, window);
        self.child.prepaint(window, cx);
    }

    fn paint(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        _bounds: gpui::Bounds<gpui::Pixels>,
        _request_layout: &mut Self::RequestLayoutState,
        _prepaint: &mut Self::PrepaintState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) {
        self.child.paint(window, cx);
    }
}

/// An `element_observer` recording into `key`'s layer: for what is drawn outside the
/// render of the root that owns it (an open select's options, an open dialog's panel).
pub(crate) fn layer_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    key: LayerKey,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    // A list recorded before its items (under them) is laid out after its record: it
    // measures the items it brings into view and keeps its scroll within them then. Its
    // view and scroll are read again once it has been, as it is painted.
    let list = match &meta.scroll {
        Some(InspectScroll::List(list)) => Some((meta.index, list.clone())),
        _ => None,
    };
    let paint_runtime = runtime.clone();
    gpui::canvas(
        move |bounds, window, _cx| observe(&runtime, key, &meta, bounds, window),
        move |bounds, _prepaint, _window, _cx| {
            if let Some((index, list)) = &list {
                let view = InspectScroll::List(list.clone()).view(bounds);
                paint_runtime
                    .inspector
                    .set_scroll(key, *index, view, list_scroll(list));
            }
        },
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Wraps a root (a window's content, or a dialog's) drawn from the window's tree of
/// `generation` so each frame's layout starts empty before its first element is
/// prepainted. The content publishes the window's layout as it is painted: gpui prepaints
/// everything first, including the dialogs and popovers drawn after and over the content.
pub(crate) fn frame_bracket(
    element: gpui::AnyElement,
    runtime: SharedRuntime,
    window_id: u64,
    layer: u64,
    generation: u64,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    if !runtime.inspector.enabled() {
        return element;
    }
    let key = (window_id, layer);
    let begin_runtime = runtime.clone();
    let begin = gpui::canvas(
        move |_bounds, window, _cx| {
            let size = window.viewport_size();
            begin_runtime.inspector.begin_frame(
                key,
                (f32::from(size.width) as f64, f32::from(size.height) as f64),
                generation,
            );
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_full();
    let publish = (layer == CONTENT_LAYER).then(|| {
        gpui::canvas(
            |_bounds, _window, _cx| {},
            move |_bounds, _prepaint, window, cx| {
                let focus = window.focused(cx).is_some();
                runtime.inspector.publish(window_id, focus)
            },
        )
        .absolute()
        .size_full()
    });

    gpui::div()
        .relative()
        .size_full()
        .child(begin)
        .child(element)
        .children(publish)
        .into_any_element()
}

pub(crate) fn inspect_layout_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    let newly_enabled = runtime.state.inspector.enable();
    let snapshot = runtime.state.inspector.snapshot(window_id);
    let (frame, (width, height), elements, focus, generation) = match snapshot {
        Some(snapshot) => (
            snapshot.frame,
            snapshot.viewport,
            snapshot.elements,
            snapshot.focus,
            snapshot.generation,
        ),
        None => (0, (0.0, 0.0), Vec::new(), false, 0),
    };
    let layout = InspectLayout {
        window_id,
        frame,
        newly_enabled,
        width,
        height,
        elements,
        focus,
        generation,
    };
    Ok((atoms::ok(), layout).encode(env))
}

#[derive(NifMap)]
struct InspectLayout {
    window_id: u64,
    frame: u64,
    newly_enabled: bool,
    width: f64,
    height: f64,
    elements: Vec<InspectElement>,
    /// Whether anything in the window has keyboard focus, recorded element or not.
    focus: bool,
    /// The generation of the window tree the frame drew (`open_window`/`update_window`'s
    /// reply); 0 before the first frame has been published.
    generation: u64,
}

/// Decoded input request passed from Elixir into `platform_inputs`.
pub(crate) struct InjectedInput {
    pub(crate) kind: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) button: String,
    pub(crate) modifiers: Vec<String>,
    pub(crate) key: String,
    pub(crate) delta_x: f64,
    pub(crate) delta_y: f64,
    pub(crate) clicks: usize,
}

/// A native window action produced from an `InjectedInput`.
pub(crate) enum InjectedAction {
    Platform(gpui::PlatformInput),
    Keystroke(gpui::Keystroke),
    Focus(String),
    Blur,
    Reveal { collection: String, position: usize },
}

fn mouse_button(name: &str) -> Option<gpui::MouseButton> {
    match name {
        "left" => Some(gpui::MouseButton::Left),
        "right" => Some(gpui::MouseButton::Right),
        "middle" => Some(gpui::MouseButton::Middle),
        _ => None,
    }
}

fn modifiers(names: &[String]) -> Result<gpui::Modifiers, String> {
    let mut modifiers = gpui::Modifiers::default();
    for name in names {
        match name.to_ascii_lowercase().as_str() {
            "shift" => modifiers.shift = true,
            "alt" | "option" => modifiers.alt = true,
            "ctrl" | "control" => modifiers.control = true,
            "cmd" | "command" | "platform" | "super" | "win" => modifiers.platform = true,
            "primary" | "secondary" => {
                if crate::window::host_os() == gpui::OperatingSystem::Mac {
                    modifiers.platform = true;
                } else {
                    modifiers.control = true;
                }
            }
            "fn" => modifiers.function = true,
            _ => return Err(format!("unknown_modifier: {name}")),
        }
    }
    Ok(modifiers)
}

/// Converts `input` into the GPUI events or window actions to dispatch: pointer moves,
/// button presses and releases, wheel scroll, keystrokes, typed text, focus, blur, or a
/// lazy-collection reveal.
pub(crate) fn platform_inputs(input: &InjectedInput) -> Result<Vec<InjectedAction>, String> {
    use InjectedAction::Platform;

    let position = gpui::point(gpui::px(input.x as f32), gpui::px(input.y as f32));
    let held = modifiers(&input.modifiers)?;
    let button = mouse_button(&input.button);
    let click_count = input.clicks.max(1);

    match input.kind.as_str() {
        "move" => Ok(vec![Platform(gpui::PlatformInput::MouseMove(
            gpui::MouseMoveEvent {
                position,
                pressed_button: button,
                modifiers: held,
            },
        ))]),
        "down" => Ok(vec![Platform(gpui::PlatformInput::MouseDown(
            gpui::MouseDownEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count,
                first_mouse: false,
            },
        ))]),
        "up" => Ok(vec![Platform(gpui::PlatformInput::MouseUp(
            gpui::MouseUpEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count,
            },
        ))]),
        "scroll" => Ok(vec![Platform(gpui::PlatformInput::Scroll(
            gpui::ScrollEvent {
                position,
                delta: gpui::ScrollDelta::Pixels(gpui::point(
                    gpui::px(input.delta_x as f32),
                    gpui::px(input.delta_y as f32),
                )),
                modifiers: held,
                touch_phase: gpui::TouchPhase::Moved,
                source: gpui::ScrollSource::Pointer,
            },
        ))]),
        "key" if input.key.trim().is_empty() => Err("a key needs a keystroke".to_string()),
        "key" => {
            let keystroke = gpui::Keystroke::parse_with_os(&input.key, crate::window::host_os())
                .map_err(|_| format!("invalid_keystroke: {}", input.key))?;
            Ok(vec![InjectedAction::Keystroke(keystroke)])
        }
        "text" => Ok(input.key.chars().map(typed_keystroke).collect()),
        "focus" if input.key.is_empty() => Err("focus needs an element id".to_string()),
        "focus" => Ok(vec![InjectedAction::Focus(input.key.clone())]),
        "blur" => Ok(vec![InjectedAction::Blur]),
        "reveal" if input.key.is_empty() => Err("reveal needs a collection id".to_string()),
        "reveal" => Ok(vec![InjectedAction::Reveal {
            collection: input.key.clone(),
            position: input.clicks,
        }]),
        other => Err(format!("unknown_input_kind: {other}")),
    }
}

/// Converts `input` from window content coordinates (origin at `content`, see
/// `crate::window::content_bounds`) to GPUI window coordinates once at dispatch time.
pub(crate) fn to_window_position(
    mut input: gpui::PlatformInput,
    content: gpui::Point<gpui::Pixels>,
) -> gpui::PlatformInput {
    match &mut input {
        gpui::PlatformInput::MouseDown(event) => event.position += content,
        gpui::PlatformInput::MouseUp(event) => event.position += content,
        gpui::PlatformInput::MouseMove(event) => event.position += content,
        gpui::PlatformInput::Scroll(event) => event.position += content,
        _ => {}
    }
    input
}

/// The keystroke typing `character` produces.
fn typed_keystroke(character: char) -> InjectedAction {
    let keystroke = match character {
        '\n' => gpui::Keystroke::parse("enter").expect("enter is a keystroke"),
        '\t' => gpui::Keystroke::parse("tab").expect("tab is a keystroke"),
        ' ' => gpui::Keystroke {
            modifiers: gpui::Modifiers::default(),
            key: "space".into(),
            key_char: Some(" ".into()),
        },
        character => gpui::Keystroke {
            modifiers: gpui::Modifiers {
                shift: character.is_uppercase(),
                ..Default::default()
            },
            key: character.to_lowercase().to_string(),
            key_char: Some(character.to_string()),
        },
    };
    InjectedAction::Keystroke(keystroke)
}

/// `names` is `[kind, button, key]` and `numbers` is `[x, y, delta_x, delta_y, clicks]`
/// (the NIF boundary takes them packed to keep its arity small).
pub(crate) fn inject_input_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    names: Vec<String>,
    numbers: Vec<f64>,
    modifiers: Vec<String>,
) -> NifResult<Term<'a>> {
    let (Ok([kind, button, key]), Ok([x, y, delta_x, delta_y, clicks])) = (
        <[String; 3]>::try_from(names),
        <[f64; 5]>::try_from(numbers),
    ) else {
        return Err(rustler::Error::BadArg);
    };
    let input = InjectedInput {
        kind,
        x,
        y,
        button,
        modifiers,
        key,
        delta_x,
        delta_y,
        clicks: clicks as usize,
    };
    let inputs = match platform_inputs(&input) {
        Ok(inputs) => inputs,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Inject {
        runtime_id: runtime.id,
        window_id,
        inputs,
        reply,
    };

    encode_command_result(
        env,
        execute_window_command(&runtime, command, receiver).map(|()| atoms::ok()),
    )
}

/// A window's content in its last frame, rendered offscreen (whether or not the window is
/// visible or covered), in device pixels, with the window's scale factor.
pub(crate) struct CapturedFrame {
    pub(crate) image: image::RgbaImage,
    pub(crate) scale: f32,
}

/// Renders `window`'s last frame offscreen and crops to its content bounds. Runs on the
/// GPUI thread.
#[cfg(all(feature = "inspect", not(target_os = "linux")))]
pub(crate) fn capture_frame(window: &gpui::Window) -> Result<CapturedFrame, String> {
    let image = window
        .render_to_image()
        .map_err(|error| format!("capture_failed: {error:#}"))?;
    let scale = window.scale_factor();
    let content = crate::window::content_bounds(window);
    let [x, y, width, height] = crop_region(
        [
            f32::from(content.origin.x) as f64,
            f32::from(content.origin.y) as f64,
            f32::from(content.size.width) as f64,
            f32::from(content.size.height) as f64,
        ],
        scale as f64,
        image.dimensions(),
    )?;
    let image = if (x, y, width, height) == (0, 0, image.width(), image.height()) {
        image
    } else {
        image::imageops::crop_imm(&image, x, y, width, height).to_image()
    };
    Ok(CapturedFrame { image, scale })
}

#[cfg(all(feature = "inspect", target_os = "linux"))]
pub(crate) fn capture_frame(_window: &gpui::Window) -> Result<CapturedFrame, String> {
    Err(
        "capture_unavailable: window capture is not supported on Linux in gpui-pre 0.3.16 \
         (Window::render_to_image is unimplemented on Linux)"
            .to_string(),
    )
}

#[cfg(not(feature = "inspect"))]
pub(crate) fn capture_frame(_window: &gpui::Window) -> Result<CapturedFrame, String> {
    Err("capture_unsupported: built without the inspect feature".to_string())
}

/// The device-pixel region `[x, y, width, height]` (window points, scaled by `scale`)
/// covers in an image of `size` pixels: outward to whole pixels and clipped to the image.
fn crop_region(rect: [f64; 4], scale: f64, size: (u32, u32)) -> Result<[u32; 4], String> {
    let [x, y, width, height] = rect;
    let clamp = |value: f64, max: u32| value.clamp(0.0, max as f64) as u32;
    let left = clamp((x * scale).floor(), size.0);
    let top = clamp((y * scale).floor(), size.1);
    let right = clamp(((x + width) * scale).ceil(), size.0);
    let bottom = clamp(((y + height) * scale).ceil(), size.1);
    if right <= left || bottom <= top {
        return Err("empty_capture: the rect is outside the window".to_string());
    }
    Ok([left, top, right - left, bottom - top])
}

#[derive(NifMap)]
struct CapturedWindow<'a> {
    png: rustler::Binary<'a>,
    width: u32,
    height: u32,
    scale: f64,
}

/// A window's pixels as PNG, rendered by gpui itself (no screen capture): the whole
/// window for an empty `rect`, else `[x, y, width, height]` of it in window points.
pub(crate) fn capture_window_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    rect: Vec<f64>,
) -> NifResult<Term<'a>> {
    let rect = match rect.len() {
        0 => None,
        _ => Some(<[f64; 4]>::try_from(rect).map_err(|_| rustler::Error::BadArg)?),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Capture {
        runtime_id: runtime.id,
        window_id,
        reply,
    };
    let frame = match execute_window_command_with_timeout(
        &runtime,
        command,
        receiver,
        std::time::Duration::from_secs(10),
    ) {
        Ok(frame) => frame,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let size = frame.image.dimensions();
    let image = match rect.map(|rect| crop_region(rect, frame.scale as f64, size)) {
        None => frame.image,
        Some(Ok([x, y, width, height])) => {
            image::imageops::crop_imm(&frame.image, x, y, width, height).to_image()
        }
        Some(Err(reason)) => return Ok((atoms::error(), reason).encode(env)),
    };

    let mut png = Vec::new();
    if let Err(error) = image.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
    {
        return Ok((atoms::error(), format!("png_encode_failed: {error}")).encode(env));
    }
    let mut binary = rustler::OwnedBinary::new(png.len()).ok_or(rustler::Error::BadArg)?;
    binary.as_mut_slice().copy_from_slice(&png);
    let captured = CapturedWindow {
        png: binary.release(env),
        width: image.width(),
        height: image.height(),
        scale: frame.scale as f64,
    };
    Ok((atoms::ok(), captured).encode(env))
}

#[cfg(all(test, feature = "real-gpui"))]
mod tests {
    use super::*;

    fn bounds(x: f32, y: f32, w: f32, h: f32) -> gpui::Bounds<gpui::Pixels> {
        gpui::Bounds::new(
            gpui::point(gpui::px(x), gpui::px(y)),
            gpui::size(gpui::px(w), gpui::px(h)),
        )
    }

    fn observed() -> Observed {
        Observed {
            focused: false,
            value: None,
            clip: vec![0.0, 0.0, 400.0, 300.0],
            truncated: false,
            scroll: None,
        }
    }

    fn meta(index: u32, id: &str, tag: &str) -> InspectMeta {
        InspectMeta {
            id: Some(id.to_string()),
            index,
            tag: tag.to_string(),
            ..Default::default()
        }
    }

    #[test]
    fn snapshot_includes_multiple_open_dialogs_in_paint_order_after_content() {
        let inspector = Inspector::new();
        let window_id = 1;
        let first_layer = next_dialog_layer();
        let second_layer = next_dialog_layer();

        // Draw content, then second_layer, then first_layer so paint order differs from layer id.
        inspector.begin_frame((window_id, CONTENT_LAYER), (400.0, 300.0), 3);
        inspector.record(
            (window_id, CONTENT_LAYER),
            &meta(1, "page", "div"),
            bounds(0.0, 0.0, 400.0, 300.0),
            observed(),
        );
        inspector.begin_frame((window_id, second_layer), (400.0, 300.0), 3);
        inspector.record(
            (window_id, second_layer),
            &meta(10, "outer", "ui_dialog"),
            bounds(20.0, 20.0, 300.0, 200.0),
            observed(),
        );
        inspector.record(
            (window_id, second_layer),
            &meta(12, "outer-btn", "ui_button"),
            bounds(40.0, 60.0, 80.0, 32.0),
            observed(),
        );
        inspector.begin_frame((window_id, first_layer), (400.0, 300.0), 3);
        inspector.record(
            (window_id, first_layer),
            &meta(20, "inner", "ui_dialog"),
            bounds(60.0, 50.0, 200.0, 120.0),
            observed(),
        );
        inspector.publish(window_id, true);

        let snap = inspector.snapshot(window_id).expect("published snapshot");
        assert_eq!(snap.frame, 1);
        assert_eq!(snap.generation, 3);
        assert!(snap.focus);
        let ids: Vec<_> = snap
            .elements
            .iter()
            .map(|e| (e.id.as_deref(), e.index, e.order))
            .collect();
        assert_eq!(
            ids,
            vec![
                (Some("page"), 1, 0),
                (Some("outer"), 10, 1),
                (Some("outer-btn"), 12, 2),
                (Some("inner"), 20, 3),
            ]
        );

        // Forgetting one dialog layer leaves the other intact on the next draw.
        inspector.forget_layer(window_id, first_layer);
        let snap = inspector
            .snapshot(window_id)
            .expect("snapshot after forget");
        let ids: Vec<_> = snap.elements.iter().map(|e| e.id.as_deref()).collect();
        assert_eq!(ids, vec![Some("page"), Some("outer"), Some("outer-btn")]);
    }

    #[test]
    fn publish_excludes_dialog_layer_with_stale_generation() {
        let inspector = Inspector::new();
        let window_id = 1;
        let closing_layer = next_dialog_layer();
        let current_layer = next_dialog_layer();

        // Draw 1: both dialogs match generation 4.
        inspector.begin_frame((window_id, CONTENT_LAYER), (400.0, 300.0), 4);
        inspector.record(
            (window_id, CONTENT_LAYER),
            &meta(1, "page", "div"),
            bounds(0.0, 0.0, 400.0, 300.0),
            observed(),
        );
        inspector.begin_frame((window_id, closing_layer), (400.0, 300.0), 4);
        inspector.record(
            (window_id, closing_layer),
            &meta(5, "closing", "ui_dialog"),
            bounds(20.0, 20.0, 200.0, 100.0),
            observed(),
        );
        inspector.begin_frame((window_id, current_layer), (400.0, 300.0), 4);
        inspector.record(
            (window_id, current_layer),
            &meta(9, "current", "ui_dialog"),
            bounds(40.0, 40.0, 200.0, 100.0),
            observed(),
        );
        inspector.publish(window_id, false);
        assert_eq!(inspector.snapshot(window_id).unwrap().elements.len(), 3);

        // Draw 2: content advances to generation 5; closing_layer still animates out with gen 4.
        inspector.begin_frame((window_id, CONTENT_LAYER), (400.0, 300.0), 5);
        inspector.record(
            (window_id, CONTENT_LAYER),
            &meta(1, "page", "div"),
            bounds(0.0, 0.0, 400.0, 300.0),
            observed(),
        );
        inspector.begin_frame((window_id, closing_layer), (400.0, 300.0), 4);
        inspector.record(
            (window_id, closing_layer),
            &meta(5, "closing", "ui_dialog"),
            bounds(20.0, 20.0, 200.0, 100.0),
            observed(),
        );
        inspector.begin_frame((window_id, current_layer), (400.0, 300.0), 5);
        inspector.record(
            (window_id, current_layer),
            &meta(9, "current", "ui_dialog"),
            bounds(40.0, 40.0, 200.0, 100.0),
            observed(),
        );
        inspector.publish(window_id, false);

        let snap = inspector.snapshot(window_id).expect("published snapshot");
        assert_eq!(snap.generation, 5);
        let ids: Vec<_> = snap.elements.iter().map(|e| e.id.as_deref()).collect();
        assert_eq!(ids, vec![Some("page"), Some("current")]);
    }

    #[test]
    fn publish_replaces_previous_layout_when_draw_records_nothing() {
        let inspector = Inspector::new();
        let window_id = 1;

        inspector.begin_frame((window_id, CONTENT_LAYER), (400.0, 300.0), 1);
        inspector.record(
            (window_id, CONTENT_LAYER),
            &meta(1, "old", "div"),
            bounds(0.0, 0.0, 400.0, 300.0),
            observed(),
        );
        inspector.publish(window_id, true);
        assert_eq!(inspector.snapshot(window_id).unwrap().elements.len(), 1);

        // Next draw records no elements: published layout clears instead of staying stale.
        inspector.begin_frame((window_id, CONTENT_LAYER), (400.0, 300.0), 2);
        inspector.publish(window_id, false);

        let snap = inspector.snapshot(window_id).expect("published snapshot");
        assert_eq!(snap.frame, 2);
        assert_eq!(snap.generation, 2);
        assert!(!snap.focus);
        assert!(snap.elements.is_empty());
    }

    #[test]
    fn set_scroll_updates_bounds_and_scroll_both_before_and_after_publish() {
        let inspector = Inspector::new();
        let window_id = 1;
        let key = (window_id, CONTENT_LAYER);

        inspector.begin_frame(key, (400.0, 300.0), 1);
        inspector.record(
            key,
            &meta(2, "list", "ui_virtual_collection"),
            bounds(0.0, 0.0, 10.0, 10.0),
            observed(),
        );
        // A part owned by another control at index 2 must not be touched by set_scroll(2).
        let part = InspectMeta {
            index: 2,
            owner: Some(7),
            tag: "ui_select_option".to_string(),
            ..Default::default()
        };
        inspector.record(key, &part, bounds(1.0, 2.0, 3.0, 4.0), observed());

        // Pre-publish update targets `building`.
        inspector.set_scroll(
            key,
            2,
            bounds(10.0, 20.0, 200.0, 150.0),
            vec![0.0, 12.0, 0.0, 480.0],
        );
        inspector.publish(window_id, false);

        let snap = inspector.snapshot(window_id).expect("published snapshot");
        let list = &snap.elements[0];
        assert_eq!(
            (list.x, list.y, list.width, list.height),
            (10.0, 20.0, 200.0, 150.0)
        );
        assert_eq!(list.scroll, Some(vec![0.0, 12.0, 0.0, 480.0]));
        assert_eq!(snap.elements[1].scroll, None);

        // Post-publish update (paint-phase correction) targets `published`.
        inspector.set_scroll(
            key,
            2,
            bounds(10.0, 20.0, 200.0, 180.0),
            vec![0.0, 24.0, 0.0, 500.0],
        );
        let snap = inspector.snapshot(window_id).expect("updated snapshot");
        let list = &snap.elements[0];
        assert_eq!(
            (list.x, list.y, list.width, list.height),
            (10.0, 20.0, 200.0, 180.0)
        );
        assert_eq!(list.scroll, Some(vec![0.0, 24.0, 0.0, 500.0]));
        assert_eq!(snap.elements[1].scroll, None);
    }

    fn input(kind: &str) -> InjectedInput {
        InjectedInput {
            kind: kind.to_string(),
            x: 0.0,
            y: 0.0,
            button: String::new(),
            modifiers: Vec::new(),
            key: String::new(),
            delta_x: 0.0,
            delta_y: 0.0,
            clicks: 0,
        }
    }

    #[test]
    fn modifiers_map_aliases_and_reject_unknown_names() {
        let parsed = modifiers(&[
            "shift".to_string(),
            "option".to_string(),
            "control".to_string(),
            "command".to_string(),
            "fn".to_string(),
        ])
        .expect("modifier aliases");
        assert!(parsed.shift);
        assert!(parsed.alt);
        assert!(parsed.control);
        assert!(parsed.platform);
        assert!(parsed.function);

        for platform_alias in ["cmd", "command", "platform", "super", "win"] {
            let m = modifiers(&[platform_alias.to_string()]).expect(platform_alias);
            assert!(m.platform, "expected platform for {platform_alias}");
        }

        for alt_alias in ["alt", "option"] {
            let m = modifiers(&[alt_alias.to_string()]).expect(alt_alias);
            assert!(m.alt, "expected alt for {alt_alias}");
        }

        for ctrl_alias in ["ctrl", "control"] {
            let m = modifiers(&[ctrl_alias.to_string()]).expect(ctrl_alias);
            assert!(m.control, "expected control for {ctrl_alias}");
        }

        for primary_alias in ["primary", "secondary"] {
            let m = modifiers(&[primary_alias.to_string()]).expect(primary_alias);
            let is_mac = crate::window::host_os() == gpui::OperatingSystem::Mac;
            assert_eq!(m.platform, is_mac);
            assert_eq!(m.control, !is_mac);
        }

        let err = modifiers(&["shift".to_string(), "hyper".to_string()])
            .expect_err("unknown modifier must error");
        assert!(err.contains("hyper"), "unexpected error: {err}");

        let mut bad_click = input("down");
        bad_click.modifiers = vec!["bogus".to_string()];
        let err = platform_inputs(&bad_click)
            .err()
            .expect("platform_inputs must propagate error");
        assert!(err.contains("bogus"), "unexpected error: {err}");
    }

    #[test]
    fn keystroke_parsing_handles_modifiers_and_rejects_empty_or_invalid() {
        let mut req = input("key");
        req.key = "shift-tab".to_string();
        let actions = platform_inputs(&req).expect("valid keystroke");
        assert_eq!(actions.len(), 1);
        match &actions[0] {
            InjectedAction::Keystroke(ks) => {
                assert_eq!(ks.key, "tab");
                assert!(ks.modifiers.shift);
                assert!(!ks.modifiers.control);
            }
            _ => panic!("expected keystroke action"),
        }

        let mut secondary = input("key");
        secondary.key = "secondary-a".to_string();
        let actions = platform_inputs(&secondary).expect("secondary keystroke");
        match &actions[0] {
            InjectedAction::Keystroke(ks) => {
                assert_eq!(ks.key, "a");
                assert!(ks.modifiers.platform || ks.modifiers.control);
            }
            _ => panic!("expected keystroke action"),
        }

        let mut empty = input("key");
        empty.key = "   ".to_string();
        assert!(platform_inputs(&empty).is_err());

        let mut bad = input("key");
        bad.key = "bogus-modifier-x".to_string();
        assert!(platform_inputs(&bad).is_err());
    }

    #[test]
    fn typed_text_produces_character_keystrokes_with_shift_and_control_chars() {
        let mut req = input("text");
        req.key = "Ab \n\t".to_string();
        let actions = platform_inputs(&req).expect("typed text");
        let summary: Vec<_> = actions
            .iter()
            .map(|action| match action {
                InjectedAction::Keystroke(ks) => {
                    (ks.key.clone(), ks.key_char.clone(), ks.modifiers.shift)
                }
                _ => panic!("expected keystroke"),
            })
            .collect();
        assert_eq!(
            summary,
            vec![
                ("a".to_string(), Some("A".to_string()), true),
                ("b".to_string(), Some("b".to_string()), false),
                ("space".to_string(), Some(" ".to_string()), false),
                ("enter".to_string(), None, false),
                ("tab".to_string(), None, false),
            ]
        );
    }

    #[test]
    fn mouse_and_scroll_inputs_set_buttons_click_count_and_deltas() {
        let mut down = input("down");
        down.x = 12.5;
        down.y = 34.0;
        down.button = "right".to_string();
        down.clicks = 2;
        down.modifiers = vec!["shift".to_string()];
        let actions = platform_inputs(&down).expect("mouse down");
        match &actions[0] {
            InjectedAction::Platform(gpui::PlatformInput::MouseDown(ev)) => {
                assert_eq!(ev.button, gpui::MouseButton::Right);
                assert_eq!(ev.position, gpui::point(gpui::px(12.5), gpui::px(34.0)));
                assert_eq!(ev.click_count, 2);
                assert!(ev.modifiers.shift);
            }
            _ => panic!("expected mouse down"),
        }

        // Default button is left and click_count clamps to at least 1.
        let up = input("up");
        let actions = platform_inputs(&up).expect("mouse up");
        match &actions[0] {
            InjectedAction::Platform(gpui::PlatformInput::MouseUp(ev)) => {
                assert_eq!(ev.button, gpui::MouseButton::Left);
                assert_eq!(ev.click_count, 1);
            }
            _ => panic!("expected mouse up"),
        }

        let mut wheel = input("scroll");
        wheel.x = 20.0;
        wheel.y = 40.0;
        wheel.delta_x = -10.0;
        wheel.delta_y = -80.0;
        let actions = platform_inputs(&wheel).expect("scroll");
        match &actions[0] {
            InjectedAction::Platform(gpui::PlatformInput::Scroll(ev)) => {
                assert_eq!(ev.position, gpui::point(gpui::px(20.0), gpui::px(40.0)));
                assert!(
                    matches!(ev.delta, gpui::ScrollDelta::Pixels(delta) if delta == gpui::point(gpui::px(-10.0), gpui::px(-80.0)))
                );
            }
            _ => panic!("expected scroll wheel"),
        }
    }

    #[test]
    fn to_window_position_offsets_pointer_and_wheel_coordinates_once() {
        let origin = gpui::point(gpui::px(10.0), gpui::px(24.0));
        let pos = gpui::point(gpui::px(5.0), gpui::px(8.0));
        let expected = gpui::point(gpui::px(15.0), gpui::px(32.0));

        let down = to_window_position(
            gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
                button: gpui::MouseButton::Left,
                position: pos,
                modifiers: gpui::Modifiers::default(),
                click_count: 1,
                first_mouse: false,
            }),
            origin,
        );
        assert!(matches!(
            down,
            gpui::PlatformInput::MouseDown(ev) if ev.position == expected
        ));

        let up = to_window_position(
            gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
                button: gpui::MouseButton::Middle,
                position: pos,
                modifiers: gpui::Modifiers::default(),
                click_count: 1,
            }),
            origin,
        );
        assert!(matches!(
            up,
            gpui::PlatformInput::MouseUp(ev) if ev.position == expected
        ));

        let moved = to_window_position(
            gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent {
                position: pos,
                pressed_button: None,
                modifiers: gpui::Modifiers::default(),
            }),
            origin,
        );
        assert!(matches!(
            moved,
            gpui::PlatformInput::MouseMove(ev) if ev.position == expected
        ));

        let wheel = to_window_position(
            gpui::PlatformInput::Scroll(gpui::ScrollEvent {
                position: pos,
                delta: gpui::ScrollDelta::Pixels(gpui::point(gpui::px(0.0), gpui::px(-20.0))),
                modifiers: gpui::Modifiers::default(),
                touch_phase: gpui::TouchPhase::Moved,
                source: gpui::ScrollSource::Pointer,
            }),
            origin,
        );
        assert!(matches!(
            wheel,
            gpui::PlatformInput::Scroll(ev) if ev.position == expected
        ));
    }

    #[test]
    fn focus_blur_reveal_and_unknown_input_kinds() {
        assert!(platform_inputs(&input("focus")).is_err());
        let mut focus = input("focus");
        focus.key = "title-input".to_string();
        assert!(matches!(
            platform_inputs(&focus).expect("focus").as_slice(),
            [InjectedAction::Focus(id)] if id == "title-input"
        ));

        assert!(matches!(
            platform_inputs(&input("blur")).expect("blur").as_slice(),
            [InjectedAction::Blur]
        ));

        assert!(platform_inputs(&input("reveal")).is_err());
        let mut reveal = input("reveal");
        reveal.key = "rows".to_string();
        reveal.clicks = 42;
        assert!(matches!(
            platform_inputs(&reveal).expect("reveal").as_slice(),
            [InjectedAction::Reveal { collection, position: 42 }] if collection == "rows"
        ));

        assert!(platform_inputs(&input("unknown")).is_err());

        let inspector = Inspector::new();
        inspector.request_reveal(1, "rows".to_string(), 19);
        assert_eq!(inspector.take_reveal(1, "rows"), Some(19));
        assert_eq!(inspector.take_reveal(1, "rows"), None);

        inspector.request_reveal(2, "rows".to_string(), 7);
        inspector.forget(2);
        assert_eq!(inspector.take_reveal(2, "rows"), None);
        assert!(!inspector.has_reveals());
    }

    #[test]
    fn unconsumed_reveal_is_dropped_once_the_window_publishes_a_frame() {
        let inspector = Inspector::new();
        inspector.request_reveal(1, "missing".to_string(), 5);
        inspector.request_reveal(2, "other".to_string(), 9);
        assert!(inspector.has_reveals());

        inspector.begin_frame((1, CONTENT_LAYER), (400.0, 300.0), 1);
        inspector.publish(1, false);

        // Window 1's unconsumed reveal is gone; window 2's stays until window 2 draws.
        assert_eq!(inspector.take_reveal(1, "missing"), None);
        assert!(inspector.has_reveals());

        inspector.begin_frame((2, CONTENT_LAYER), (400.0, 300.0), 1);
        inspector.publish(2, false);

        assert_eq!(inspector.take_reveal(2, "other"), None);
        assert!(!inspector.has_reveals());
    }

    #[test]
    fn crop_region_rounds_outward_clips_to_image_and_rejects_empty() {
        // 2x window: fractional edges round outward to cover whole device pixels.
        assert_eq!(
            crop_region([10.0, 5.5, 20.25, 10.0], 2.0, (400, 300)),
            Ok([20, 11, 41, 20])
        );
        // Clipped to the image bounds.
        assert_eq!(
            crop_region([-5.0, 140.0, 400.0, 50.0], 2.0, (400, 300)),
            Ok([0, 280, 400, 20])
        );
        // Outside the image or zero-sized is an error.
        assert!(crop_region([500.0, 0.0, 10.0, 10.0], 1.0, (400, 300)).is_err());
        assert!(crop_region([10.0, 10.0, 0.0, 10.0], 1.0, (400, 300)).is_err());
    }
}
