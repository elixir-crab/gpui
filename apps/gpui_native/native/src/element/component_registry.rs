use super::component::code_viewer::ComponentCodeViewer;
use super::component::data_table::ComponentDataTable;
use super::component::drop_target::ComponentDropTarget;
use super::component::rich_text::ComponentRichText;
use super::component::tree::ComponentTree;
use super::component::virtual_collection::ComponentVirtualCollection;
use super::component::virtual_list::ComponentVirtualList;
use super::controlled::SharedBinding;
use crate::element::component::split::ComponentSplit;
use crate::element::component::text_surface::ComponentTextSurface;
use crate::{gpui, push_event, EventValue, InputKind, NativeEvent, SharedRuntime};
use gpui_component::{
    combobox::ComboboxState,
    input::InputState,
    menu::PopupMenu,
    searchable_list::{SearchableListDelegate, SearchableListItem},
    select::SelectState,
    IndexPath,
};
use gpui_components::slider::ComponentSlider;
use std::{
    collections::{HashMap, HashSet},
    hash::Hash,
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
        Arc, Mutex,
    },
};

#[derive(Clone)]
pub(crate) struct NativeSelectOption {
    pub(crate) label: gpui::SharedString,
    pub(crate) value: gpui::SharedString,
    /// Its row in an open select's list and where it records itself there for the
    /// inspector; none in a combobox.
    pub(crate) recorder: Option<(usize, Arc<OptionRecorder>)>,
}

/// Options are the same when they read and act the same: where one records itself is the
/// select's, not the option's.
impl PartialEq for NativeSelectOption {
    fn eq(&self, other: &Self) -> bool {
        self.label == other.label && self.value == other.value
    }
}

impl Eq for NativeSelectOption {}

impl std::fmt::Debug for NativeSelectOption {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NativeSelectOption")
            .field("label", &self.label)
            .field("value", &self.value)
            .finish()
    }
}

impl SearchableListItem for NativeSelectOption {
    type Value = gpui::SharedString;

    fn title(&self) -> gpui::SharedString {
        self.label.clone()
    }

    fn value(&self) -> &Self::Value {
        &self.value
    }

    fn render(&self, _window: &mut gpui::Window, _cx: &mut gpui::App) -> impl gpui::IntoElement {
        use gpui::{IntoElement, ParentElement, Styled};

        match &self.recorder {
            Some((row, recorder)) if recorder.runtime.inspector.enabled() => gpui::div()
                .relative()
                .child(self.label.clone())
                .child(recorder.observer(*row, self))
                .into_any_element(),
            _ => self.label.clone().into_any_element(),
        }
    }
}

/// Records an open select's options in the inspector's layout, as parts of the select
/// (`InspectElement::owner`): the list draws them outside the window's rendered tree.
pub(crate) struct OptionRecorder {
    runtime: SharedRuntime,
    window_id: u64,
    /// The select's tree position and layer, as of its last render.
    owner: AtomicU32,
    layer: AtomicU64,
}

impl OptionRecorder {
    pub(crate) fn new(runtime: SharedRuntime, window_id: u64) -> Self {
        Self {
            runtime,
            window_id,
            owner: AtomicU32::new(0),
            layer: AtomicU64::new(crate::inspect::CONTENT_LAYER),
        }
    }

    /// Where the select is in this render.
    pub(crate) fn place(&self, owner: usize) {
        self.owner.store(owner as u32, Ordering::Relaxed);
        self.layer
            .store(crate::inspect::current_layer(), Ordering::Relaxed);
    }

    fn observer(&self, row: usize, option: &NativeSelectOption) -> gpui::AnyElement {
        let meta = crate::inspect::InspectMeta {
            index: row as u32,
            owner: Some(self.owner.load(Ordering::Relaxed)),
            tag: "ui_select_option".to_string(),
            features: vec!["click".to_string()],
            role: Some("option".to_string()),
            label: Some(option.label.to_string()),
            value: Some(option.value.to_string()),
            ..Default::default()
        };
        crate::inspect::layer_observer(
            meta,
            self.runtime.clone(),
            (self.window_id, self.layer.load(Ordering::Relaxed)),
        )
    }
}

pub(crate) type SharedEvent = Arc<Mutex<Option<String>>>;
pub(crate) type SharedQuery = Arc<Mutex<String>>;

#[derive(Clone)]
pub(crate) struct NativeComboboxDelegate {
    all: Vec<NativeSelectOption>,
    filtered: Vec<NativeSelectOption>,
    runtime: SharedRuntime,
    window_id: u64,
    search_event: SharedEvent,
    query: SharedQuery,
}

impl NativeComboboxDelegate {
    pub(crate) fn new(
        all: Vec<NativeSelectOption>,
        runtime: SharedRuntime,
        window_id: u64,
        search_event: SharedEvent,
        query: SharedQuery,
    ) -> Self {
        let current_query = query.lock().map(|query| query.clone()).unwrap_or_default();
        let filtered = filter_options(&all, &current_query);
        Self {
            all,
            filtered,
            runtime,
            window_id,
            search_event,
            query,
        }
    }
}

impl SearchableListDelegate for NativeComboboxDelegate {
    type Item = NativeSelectOption;

    fn items_count(&self, section: usize) -> usize {
        if section == 0 {
            self.filtered.len()
        } else {
            0
        }
    }

    fn item(&self, index: IndexPath) -> Option<&Self::Item> {
        (index.section == 0)
            .then(|| self.filtered.get(index.row))
            .flatten()
    }

    fn position<V>(&self, value: &V) -> Option<IndexPath>
    where
        Self::Item: SearchableListItem<Value = V>,
        V: PartialEq,
    {
        self.filtered
            .iter()
            .position(|item| item.value() == value)
            .map(IndexPath::new)
    }

    fn perform_search(
        &mut self,
        query: &str,
        _window: &mut gpui::Window,
        _cx: &mut gpui::App,
    ) -> gpui::Task<()> {
        self.filtered = filter_options(&self.all, query);
        if let Ok(mut current_query) = self.query.lock() {
            *current_query = query.to_string();
        }

        let event = self
            .search_event
            .lock()
            .ok()
            .and_then(|event| event.clone());
        if let Some(event) = event {
            let _ = push_event(
                &self.runtime,
                NativeEvent::Input {
                    kind: InputKind::Search,
                    window_id: self.window_id,
                    event,
                    value: Some(EventValue::String(query.to_string())),
                    masked: false,
                },
            );
        }

        gpui::Task::ready(())
    }
}

pub(crate) fn filter_options(
    options: &[NativeSelectOption],
    query: &str,
) -> Vec<NativeSelectOption> {
    if query.is_empty() {
        return options.to_vec();
    }

    let query = query.to_lowercase();
    options
        .iter()
        .filter(|option| option.label.to_lowercase().contains(&query))
        .cloned()
        .collect()
}

pub(crate) struct ComponentInput {
    pub(crate) state: gpui::Entity<InputState>,
    pub(crate) binding: SharedBinding<String>,
    pub(crate) submit_event: SharedEvent,
    pub(crate) focus_request: u64,
    pub(crate) placeholder: String,
    pub(crate) masked: bool,
    pub(crate) masked_flag: Arc<AtomicBool>,
    pub(crate) _recorded_value: crate::element::component::form::RecordedValue,
    pub(crate) loading: bool,
    pub(crate) _subscription: gpui::Subscription,
}

pub(crate) struct ComponentSelect {
    pub(crate) state: gpui::Entity<SelectState<Vec<NativeSelectOption>>>,
    pub(crate) binding: SharedBinding<Option<String>>,
    pub(crate) options: Vec<NativeSelectOption>,
    pub(crate) recorder: Arc<OptionRecorder>,
    pub(crate) _subscription: gpui::Subscription,
}

pub(crate) struct ComponentCombobox {
    pub(crate) state: gpui::Entity<ComboboxState<NativeComboboxDelegate>>,
    pub(crate) binding: SharedBinding<Option<String>>,
    pub(crate) search_event: SharedEvent,
    pub(crate) query: SharedQuery,
    pub(crate) options: Vec<NativeSelectOption>,
    pub(crate) _subscription: gpui::Subscription,
}

#[derive(Clone)]
pub(crate) struct DialogConfig {
    pub(crate) title: String,
    pub(crate) width: f32,
    pub(crate) overlay: bool,
    pub(crate) closable: bool,
    pub(crate) keyboard: bool,
    pub(crate) close_button: bool,
    pub(crate) style: crate::StyleAttrs,
    /// The dialog's `id` and absolute tree position as of its last render.
    pub(crate) id: String,
    pub(crate) tree_index: usize,
}

pub(crate) struct ComponentOverlayState {
    pub(crate) binding: SharedBinding<bool>,
    pub(crate) effective_open: Arc<Mutex<bool>>,
    pub(crate) trigger_focus: gpui::FocusHandle,
    pub(crate) content_focus: gpui::FocusHandle,
}

pub(crate) struct ComponentDialog {
    pub(crate) overlay: ComponentOverlayState,
    pub(crate) opened: Arc<Mutex<bool>>,
    pub(crate) keyboard: Arc<Mutex<bool>>,
    pub(crate) trigger_present: Arc<Mutex<bool>>,
    pub(crate) config: Arc<Mutex<DialogConfig>>,
    pub(crate) content: gpui::Entity<crate::ElixirRoot>,
    pub(crate) content_state: crate::SharedWindow,
}

pub(crate) struct ComponentPopover {
    pub(crate) overlay: ComponentOverlayState,
    pub(crate) previous_focus: Option<gpui::FocusHandle>,
    pub(crate) rendered_open: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct DropdownMenuItemConfig {
    pub(crate) value: String,
    pub(crate) label: String,
    pub(crate) disabled: bool,
    pub(crate) checked: bool,
}

pub(crate) struct ComponentDropdownMenu {
    pub(crate) overlay: ComponentOverlayState,
    pub(crate) menu: gpui::Entity<PopupMenu>,
    pub(crate) items: Vec<DropdownMenuItemConfig>,
    pub(crate) select_event: SharedEvent,
    pub(crate) rendered_open: bool,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct ComponentKey {
    kind: ComponentKind,
    id: String,
}

impl ComponentKey {
    fn new(kind: ComponentKind, id: &str) -> Self {
        Self {
            kind,
            id: id.to_string(),
        }
    }
}

#[derive(Default)]
pub(crate) struct ComponentRegistry {
    entries: HashMap<ComponentKey, StatefulComponent>,
    active: HashSet<ComponentKey>,
}

#[cfg(feature = "components")]
include!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/src/generated/component_registry.rs"
));
#[cfg(not(feature = "components"))]
include!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/src/generated/vanilla_component_registry.rs"
));

impl ComponentRegistry {
    pub(crate) fn editable_input_focused(&self, window: &gpui::Window, cx: &gpui::App) -> bool {
        use gpui::Focusable;

        self.entries.values().any(|component| match component {
            StatefulComponent::Input(input) => input.state.focus_handle(cx).is_focused(window),
            StatefulComponent::Combobox(combobox) => {
                combobox.state.focus_handle(cx).is_focused(window)
            }
            _component => false,
        })
    }

    pub(crate) fn begin_render(&mut self) {
        self.active.clear();
    }

    pub(crate) fn finish_render(&mut self, window: &mut gpui::Window, cx: &mut gpui::App) {
        use gpui_component::WindowExt;

        let mut close_dialog = false;
        for (key, component) in &self.entries {
            if !self.active.contains(key) {
                match component {
                    StatefulComponent::Dialog(dialog) => {
                        if let Ok(mut opened) = dialog.opened.lock() {
                            close_dialog |= *opened;
                            *opened = false;
                        }
                    }
                    StatefulComponent::DropTarget(target) => target.terminate_removed(),
                    _ => {}
                }
            }
        }
        self.entries
            .retain(|key, _component| self.active.contains(key));

        if close_dialog {
            window.defer(cx, |window, cx| window.close_dialog(cx));
        }
    }
}
