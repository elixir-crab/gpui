#[cfg(not(feature = "components"))]
use super::render_component_fallback;
#[cfg(feature = "components")]
use super::{apply_component_styles, component_input_height, constrain_full_size_component};
#[cfg(feature = "components")]
use crate::element::component_registry::{
    filter_options, ComponentCombobox, ComponentInput, ComponentSelect, NativeComboboxDelegate,
    NativeSelectOption, OptionRecorder, SharedEvent, SharedQuery,
};
#[cfg(feature = "components")]
use crate::element::controlled::{ControlledBinding, SharedBinding};
#[cfg(not(feature = "components"))]
use crate::InputNode;
#[cfg(feature = "components")]
use crate::SelectOptionNode;
use crate::{
    gpui, ComboboxComponentNode, ElementRenderContext, InputComponentNode, SelectComponentNode,
};
#[cfg(feature = "components")]
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};

#[cfg(feature = "components")]
#[derive(Debug, PartialEq)]
struct InputAccessibility {
    label: String,
    role: gpui::Role,
    value: Option<String>,
    placeholder: Option<String>,
}

#[cfg(feature = "components")]
fn input_accessibility(
    label: String,
    value: String,
    placeholder: Option<String>,
    masked: bool,
) -> InputAccessibility {
    InputAccessibility {
        label,
        role: if masked {
            gpui::Role::PasswordInput
        } else {
            gpui::Role::TextInput
        },
        value: (!masked).then_some(value),
        placeholder,
    }
}

#[cfg(feature = "components")]
#[derive(Debug, PartialEq)]
struct ChoiceAccessibility {
    label: String,
    value: Option<String>,
    placeholder: Option<String>,
}

#[cfg(feature = "components")]
fn choice_accessibility(
    label: String,
    value: Option<&str>,
    placeholder: Option<String>,
    options: &[SelectOptionNode],
) -> ChoiceAccessibility {
    ChoiceAccessibility {
        label,
        value: selected_choice_label(value, options),
        placeholder,
    }
}

#[cfg(feature = "components")]
fn selected_choice_label(value: Option<&str>, options: &[SelectOptionNode]) -> Option<String> {
    value.and_then(|value| {
        options
            .iter()
            .find(|option| option.value == value)
            .map(|option| option.label.clone())
    })
}

#[cfg(feature = "components")]
pub(crate) fn render_input_component(
    _element_id: usize,
    node: InputComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, Focusable, InteractiveElement, IntoElement, ParentElement,
        StatefulInteractiveElement, Styled,
    };
    use gpui_component::{
        input::{Input, InputEvent, InputState},
        Sizable,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let accessibility = input_accessibility(
        node.label.clone(),
        node.value.clone(),
        node.placeholder.clone(),
        node.masked,
    );

    if context.components.input_mut(&node.id).is_none() {
        let state = context.cx.new(|cx| {
            let mut state = InputState::new(context.window, cx)
                .default_value(node.value.clone())
                .placeholder(node.placeholder.clone().unwrap_or_default());
            if node.masked {
                state = state.masked(true);
            }
            state
        });
        let binding: SharedBinding<String> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let submit_event: SharedEvent = Arc::new(Mutex::new(node.submit.clone()));
        let runtime = context.runtime.clone();
        let runtime_for_subscription = runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let event_submit = submit_event.clone();
        let event_value_key = input_value_key(window_id, &context.id_namespace, &node.id);
        let recorded_value = RecordedValue {
            runtime: runtime.clone(),
            key: event_value_key.clone(),
        };
        let masked_flag = Arc::new(AtomicBool::new(node.masked));
        let event_masked = masked_flag.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, state, event: &InputEvent, _window, cx| {
                let value = state.read(cx).value().to_string();
                let masked = event_masked.load(Ordering::Relaxed);
                if runtime_for_subscription.inspector.enabled() && !masked {
                    if let Ok(mut values) = runtime_for_subscription.input_values.lock() {
                        values.insert(event_value_key.clone(), value.clone());
                    }
                }

                match event {
                    InputEvent::Change => {
                        let event = event_binding.lock().ok().and_then(|mut binding| {
                            binding.event.clone().inspect(|_event| {
                                binding.push_pending(value.clone());
                            })
                        });

                        if let Some(event) = event {
                            let result = push_event(
                                &runtime_for_subscription,
                                NativeEvent::Input {
                                    kind: InputKind::Change,
                                    window_id,
                                    event,
                                    value: Some(EventValue::String(value)),
                                    masked,
                                },
                            );
                            if result.is_err() {
                                if let Ok(mut binding) = event_binding.lock() {
                                    binding.pop_pending();
                                }
                            }
                        }
                    }
                    InputEvent::PressEnter { .. } => {
                        let event = event_submit.lock().ok().and_then(|event| event.clone());
                        if let Some(event) = event {
                            let _ = push_event(
                                &runtime_for_subscription,
                                NativeEvent::Input {
                                    kind: InputKind::Submit,
                                    window_id,
                                    event,
                                    value: Some(EventValue::String(value)),
                                    masked,
                                },
                            );
                        }
                    }
                    InputEvent::Focus | InputEvent::Blur => {}
                }
            },
        );

        let input_id = node.id.clone();
        let focus_event = node.focus.clone();
        let blur_event = node.blur.clone();
        let runtime_for_focus = runtime.clone();
        let focus_handle = state.focus_handle(context.cx);
        if let Ok(mut bindings) = runtime_for_focus.focus_bindings.lock() {
            bindings.insert((window_id, input_id.clone()), (focus_event, blur_event));
        }
        let install_focus = runtime_for_focus
            .focus_observers
            .lock()
            .map(|mut observers| observers.insert((window_id, input_id.clone())))
            .unwrap_or(false);
        if install_focus {
            crate::element::install_focus_observers(
                focus_handle,
                input_id,
                runtime_for_focus,
                window_id,
                context.window,
                context.cx,
            );
        }
        context.components.insert_input(
            &node.id,
            ComponentInput {
                state,
                binding,
                submit_event,
                focus_request: 0,
                placeholder: node.placeholder.clone().unwrap_or_default(),
                masked: node.masked,
                masked_flag,
                _recorded_value: recorded_value,
                loading: false,
                _subscription: subscription,
            },
        );
    }

    let input = context
        .components
        .input_mut(&node.id)
        .expect("component input should exist");
    let apply_value = input
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.value)
        })
        .unwrap_or(true);
    if let Ok(mut submit_event) = input.submit_event.lock() {
        *submit_event = node.submit.clone();
    }
    if let Ok(mut bindings) = context.runtime.focus_bindings.lock() {
        bindings.insert(
            (context.window_id, node.id.clone()),
            (node.focus.clone(), node.blur.clone()),
        );
    }
    let request_focus = input.focus_request != node.focus_request;
    input.focus_request = node.focus_request;
    let current_value = input.state.read(context.cx).value();
    if apply_value && current_value.as_ref() != node.value {
        input.state.update(context.cx, |state, cx| {
            state.set_value(node.value.clone(), context.window, cx)
        });
    }
    let inspecting = context.runtime.inspector.enabled();
    if inspecting {
        let value_key = input_value_key(context.window_id, &context.id_namespace, &node.id);
        let shown = (!node.masked).then(|| input.state.read(context.cx).value().to_string());
        if let Ok(mut values) = context.runtime.input_values.lock() {
            match shown {
                Some(shown) => {
                    context.active_input_ids.insert(value_key.clone());
                    values.insert(value_key, shown);
                }
                None => {
                    values.remove(&value_key);
                }
            }
        }
    }

    let placeholder = node.placeholder.unwrap_or_default();
    if input.placeholder != placeholder {
        input.placeholder = placeholder.clone();
        input.state.update(context.cx, |state, cx| {
            state.set_placeholder(placeholder, context.window, cx)
        });
    }
    if input.masked != node.masked {
        input.masked = node.masked;
        input.masked_flag.store(node.masked, Ordering::Relaxed);
        input.state.update(context.cx, |state, cx| {
            state.set_masked(node.masked, context.window, cx)
        });
    }
    if input.loading != node.loading {
        input.loading = node.loading;
        input.state.update(context.cx, |state, cx| {
            state.set_loading(node.loading, context.window, cx)
        });
    }

    let accessibility_value = accessibility
        .value
        .as_ref()
        .map(|_value| input.state.read(context.cx).value().to_string());
    let focus_handle = input.state.focus_handle(context.cx);
    if inspecting {
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((context.window_id, node.id.clone()), focus_handle.clone());
        }
    }
    if request_focus && node.focus_request > 0 {
        let requested_focus = focus_handle.clone();
        context.window.defer(context.cx, move |window, cx| {
            requested_focus.focus(window, cx)
        });
    }
    let mut element = Input::new(&input.state)
        .role(gpui::Role::GenericContainer)
        .disabled(node.disabled)
        .cleanable(node.cleanable);
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };
    if node.masked {
        element = element.mask_toggle();
    }

    let mut accessible_element = gpui::div()
        .id(format!("input-accessibility-{}", node.id))
        .role(accessibility.role)
        .aria_label(accessibility.label)
        .track_focus(&focus_handle.tab_stop(!node.disabled))
        .on_key_down(|event, _window, cx| {
            if event.keystroke.key == "enter" {
                cx.stop_propagation();
            }
        })
        .flex()
        .w_full()
        .h(gpui::px(component_height));
    if let Some(value) = accessibility_value {
        accessible_element = accessible_element.aria_value(value);
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }

    accessible_element
        .child(apply_component_styles(element, node.style))
        .into_any_element()
}

/// The `input_values` key of a `UI.input`'s text, rendered in `namespace`.
#[cfg(feature = "components")]
pub(crate) fn input_value_key(window_id: u64, namespace: &str, id: &str) -> String {
    format!("gpui-elixir-input-{window_id}-{namespace}-ui-{id}")
}

/// A `UI.input`'s entry in `input_values`, kept for `GPUI.Inspector` and removed with the
/// input. By its exact key: ids may contain `-`, so a prefix can match another's text.
#[cfg(feature = "components")]
pub(crate) struct RecordedValue {
    runtime: crate::SharedRuntime,
    key: String,
}

#[cfg(feature = "components")]
impl Drop for RecordedValue {
    fn drop(&mut self) {
        if let Ok(mut values) = self.runtime.input_values.lock() {
            values.remove(&self.key);
        }
    }
}

#[cfg(all(test, feature = "components"))]
mod recorded_value_tests {
    use super::{input_value_key, RecordedValue};

    #[test]
    fn a_removed_input_takes_only_its_own_text() {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        let key = input_value_key(1, "table-orders", "name");
        let other = input_value_key(1, "table-orders-archive", "name");
        {
            let mut values = runtime.input_values.lock().unwrap();
            values.insert(key.clone(), "gone".to_string());
            values.insert(other.clone(), "still typing".to_string());
        }

        drop(RecordedValue {
            runtime: runtime.clone(),
            key: key.clone(),
        });

        let values = runtime.input_values.lock().unwrap();
        assert_eq!(values.get(&key), None);
        assert_eq!(values.get(&other).map(String::as_str), Some("still typing"));
    }
}

#[cfg(feature = "components")]
pub(crate) fn render_select_component(
    node: SelectComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, Focusable, InteractiveElement, IntoElement, ParentElement,
        StatefulInteractiveElement, Styled,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let inspecting = context.runtime.inspector.enabled();
    let tree_index = context.current_tree_index();
    let recorder = context
        .components
        .select_mut(&node.id)
        .map(|select| select.recorder.clone())
        .unwrap_or_else(|| {
            Arc::new(OptionRecorder::new(
                context.runtime.clone(),
                context.window_id,
            ))
        });
    if inspecting {
        recorder.place(tree_index);
    }
    let mut accessibility = choice_accessibility(
        node.label.clone(),
        node.value.as_deref(),
        node.placeholder.clone(),
        &node.options,
    );
    use gpui_component::{
        select::{Select, SelectEvent, SelectState},
        IndexPath, Sizable,
    };

    let options = native_select_options(&node.options, Some(&recorder));

    if context.components.select_mut(&node.id).is_none() {
        let selected_index = node.value.as_ref().and_then(|value| {
            options
                .iter()
                .position(|option| option.value.as_ref() == value)
                .map(IndexPath::new)
        });
        let state = context
            .cx
            .new(|cx| SelectState::new(options.clone(), selected_index, context.window, cx));
        let binding: SharedBinding<Option<String>> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let runtime = context.runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, _state, event: &SelectEvent<Vec<NativeSelectOption>>, _window, _cx| {
                let SelectEvent::Confirm(value) = event;
                let value = value.as_ref().map(ToString::to_string);
                let event = event_binding.lock().ok().and_then(|mut binding| {
                    binding.event.clone().inspect(|_event| {
                        binding.push_pending(value.clone());
                    })
                });

                if let Some(event) = event {
                    let event_value = value
                        .clone()
                        .map(EventValue::String)
                        .unwrap_or(EventValue::Nil);
                    let result = push_event(
                        &runtime,
                        NativeEvent::Input {
                            kind: InputKind::Change,
                            window_id,
                            event,
                            value: Some(event_value),
                            masked: false,
                        },
                    );
                    if result.is_err() {
                        if let Ok(mut binding) = event_binding.lock() {
                            binding.pop_pending();
                        }
                    }
                }
            },
        );

        context.components.insert_select(
            &node.id,
            ComponentSelect {
                state,
                binding,
                options: options.clone(),
                recorder,
                _subscription: subscription,
            },
        );
    }

    let select = context
        .components
        .select_mut(&node.id)
        .expect("component select should exist");
    let options_changed = select.options != options;
    if options_changed {
        select.options = options.clone();
        select.state.update(context.cx, |state, cx| {
            state.set_items(options, context.window, cx)
        });
    }

    let apply_value = select
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.value)
        })
        .unwrap_or(true)
        || options_changed;
    let current_value = select
        .state
        .read(context.cx)
        .selected_value()
        .map(ToString::to_string);
    if apply_value && current_value != node.value {
        let value = node.value.clone();
        select.state.update(context.cx, |state, cx| match value {
            Some(value) => state.set_selected_value(&value.into(), context.window, cx),
            None => state.set_selected_index(None, context.window, cx),
        });
    }

    let current_accessibility_value = select
        .state
        .read(context.cx)
        .selected_value()
        .map(ToString::to_string);
    accessibility.value =
        selected_choice_label(current_accessibility_value.as_deref(), &node.options);
    let focus_handle = select.state.focus_handle(context.cx);
    if inspecting {
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((context.window_id, node.id.clone()), focus_handle.clone());
        }
    }
    let mut element = Select::new(&select.state)
        .disabled(node.disabled)
        .cleanable(node.cleanable);
    if let Some(placeholder) = node.placeholder {
        element = element.placeholder(placeholder);
    }
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };

    let mut accessible_element = gpui::div()
        .id(format!("select-accessibility-{}", node.id))
        .role(gpui::Role::ComboBox)
        .aria_label(accessibility.label)
        .track_focus(&focus_handle.tab_stop(!node.disabled))
        .flex()
        .h(gpui::px(component_height));
    if let Some(value) = accessibility.value {
        accessible_element = accessible_element.aria_value(value);
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }

    accessible_element
        .child(apply_component_styles(element, node.style))
        .into_any_element()
}

#[cfg(feature = "components")]
pub(crate) fn render_combobox_component(
    node: ComboboxComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, Focusable, InteractiveElement, IntoElement, ParentElement,
        StatefulInteractiveElement, Styled,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let mut accessibility = choice_accessibility(
        node.label.clone(),
        node.value.as_deref(),
        node.placeholder.clone(),
        &node.options,
    );
    use gpui_component::{
        combobox::{Combobox, ComboboxEvent, ComboboxState},
        IndexPath, Sizable,
    };

    let options = native_select_options(&node.options, None);

    if context.components.combobox_mut(&node.id).is_none() {
        let selected_indices = node
            .value
            .as_ref()
            .and_then(|value| {
                options
                    .iter()
                    .position(|option| option.value.as_ref() == value)
            })
            .map(IndexPath::new)
            .into_iter()
            .collect::<Vec<_>>();
        let search_event: SharedEvent = Arc::new(Mutex::new(node.search.clone()));
        let query: SharedQuery = Arc::new(Mutex::new(String::new()));
        let delegate = NativeComboboxDelegate::new(
            options.clone(),
            context.runtime.clone(),
            context.window_id,
            search_event.clone(),
            query.clone(),
        );
        let state = context.cx.new(|cx| {
            ComboboxState::new(delegate, selected_indices, context.window, cx).searchable(true)
        });
        let binding: SharedBinding<Option<String>> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let runtime = context.runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, _state, event: &ComboboxEvent<NativeComboboxDelegate>, _window, _cx| {
                let ComboboxEvent::Change(values) = event else {
                    return;
                };
                let value = values.first().map(ToString::to_string);
                let event = event_binding.lock().ok().and_then(|mut binding| {
                    binding.event.clone().inspect(|_event| {
                        binding.push_pending(value.clone());
                    })
                });

                if let Some(event) = event {
                    let event_value = value
                        .clone()
                        .map(EventValue::String)
                        .unwrap_or(EventValue::Nil);
                    let result = push_event(
                        &runtime,
                        NativeEvent::Input {
                            kind: InputKind::Change,
                            window_id,
                            event,
                            value: Some(event_value),
                            masked: false,
                        },
                    );
                    if result.is_err() {
                        if let Ok(mut binding) = event_binding.lock() {
                            binding.pop_pending();
                        }
                    }
                }
            },
        );

        context.components.insert_combobox(
            &node.id,
            ComponentCombobox {
                state,
                binding,
                search_event,
                query,
                options: options.clone(),
                _subscription: subscription,
            },
        );
    }

    let combobox = context
        .components
        .combobox_mut(&node.id)
        .expect("component combobox should exist");
    if let Ok(mut search_event) = combobox.search_event.lock() {
        *search_event = node.search.clone();
    }

    let options_changed = combobox.options != options;
    if options_changed {
        combobox.options = options.clone();
        let delegate = NativeComboboxDelegate::new(
            options.clone(),
            context.runtime.clone(),
            context.window_id,
            combobox.search_event.clone(),
            combobox.query.clone(),
        );
        combobox.state.update(context.cx, |state, cx| {
            state.set_items(delegate, context.window, cx)
        });
    }

    let apply_value = combobox
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.value)
        })
        .unwrap_or(true)
        || options_changed;
    let current_value = combobox
        .state
        .read(context.cx)
        .selected_value()
        .map(|value| value.to_string());
    if apply_value && current_value != node.value {
        let query = combobox
            .query
            .lock()
            .map(|query| query.clone())
            .unwrap_or_default();
        let filtered = filter_options(&options, &query);
        let selected_indices = node
            .value
            .as_ref()
            .and_then(|value| {
                filtered
                    .iter()
                    .position(|option| option.value.as_ref() == value)
            })
            .map(IndexPath::new)
            .into_iter()
            .collect::<Vec<_>>();
        combobox.state.update(context.cx, |state, cx| {
            state.set_selected_indices(selected_indices, context.window, cx)
        });
    }

    let current_accessibility_value = combobox
        .state
        .read(context.cx)
        .selected_value()
        .map(|value| value.to_string());
    accessibility.value =
        selected_choice_label(current_accessibility_value.as_deref(), &node.options);
    if context.runtime.inspector.enabled() {
        let focus_handle = combobox.state.focus_handle(context.cx);
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((context.window_id, node.id.clone()), focus_handle);
        }
    }
    let mut element = Combobox::new(&combobox.state)
        .disabled(node.disabled || node.loading)
        .cleanable(node.cleanable)
        // The pinned upstream locale uses ComboBox, but its default lookup uses Combobox.
        .placeholder("Please select")
        .search_placeholder("Search...");
    if let Some(placeholder) = node.placeholder {
        element = element.placeholder(placeholder);
    }
    if let Some(search_placeholder) = node.search_placeholder {
        element = element.search_placeholder(search_placeholder);
    }
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };

    let mut accessible_element = gpui::div()
        .id(format!("combobox-accessibility-{}", node.id))
        .role(gpui::Role::Group)
        .aria_label(accessibility.label)
        .w_full();
    if let Some(value) = accessibility.value {
        accessible_element = accessible_element.aria_value(value);
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }

    accessible_element
        .child(constrain_full_size_component(
            apply_component_styles(element, node.style),
            component_height,
        ))
        .into_any_element()
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_combobox_component(
    node: ComboboxComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let label = node
        .value
        .as_ref()
        .and_then(|value| node.options.iter().find(|option| &option.value == value))
        .map(|option| option.label.clone())
        .or(node.placeholder);

    render_component_fallback(node.style, label, Vec::new(), context)
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_select_component(
    node: SelectComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let label = node
        .value
        .as_ref()
        .and_then(|value| node.options.iter().find(|option| &option.value == value))
        .map(|option| option.label.clone())
        .or(node.placeholder);

    render_component_fallback(node.style, label, Vec::new(), context)
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_input_component(
    element_id: usize,
    node: InputComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    super::super::render_input_primitive(
        element_id,
        context.current_tree_index(),
        InputNode {
            style: node.style,
            id: Some(node.id),
            value: node.value,
            placeholder: node.placeholder,
            focus_request: node.focus_request,
            change: node.change,
            keydown: None,
            keyup: None,
            focus: node.focus,
            blur: node.blur,
        },
        context,
    )
}

#[cfg(all(test, feature = "components"))]
mod tests {
    use super::{
        choice_accessibility, input_accessibility, ChoiceAccessibility, InputAccessibility,
    };
    use crate::SelectOptionNode;

    #[test]
    fn input_accessibility_hides_masked_values() {
        assert_eq!(
            input_accessibility(
                "Display name".to_string(),
                "Ada".to_string(),
                Some("Name".to_string()),
                false,
            ),
            InputAccessibility {
                label: "Display name".to_string(),
                role: crate::gpui::Role::TextInput,
                value: Some("Ada".to_string()),
                placeholder: Some("Name".to_string()),
            }
        );

        assert_eq!(
            input_accessibility("Password".to_string(), "secret".to_string(), None, true),
            InputAccessibility {
                label: "Password".to_string(),
                role: crate::gpui::Role::PasswordInput,
                value: None,
                placeholder: None,
            }
        );
    }

    #[test]
    fn choice_accessibility_uses_the_selected_visible_label() {
        let options = vec![SelectOptionNode {
            label: "Elixir".to_string(),
            value: "ex".to_string(),
        }];

        assert_eq!(
            choice_accessibility(
                "Language".to_string(),
                Some("ex"),
                Some("Choose a language".to_string()),
                &options,
            ),
            ChoiceAccessibility {
                label: "Language".to_string(),
                value: Some("Elixir".to_string()),
                placeholder: Some("Choose a language".to_string()),
            }
        );
    }
}

#[cfg(feature = "components")]
fn native_select_options(
    options: &[SelectOptionNode],
    recorder: Option<&Arc<OptionRecorder>>,
) -> Vec<NativeSelectOption> {
    options
        .iter()
        .enumerate()
        .map(|(row, option)| NativeSelectOption {
            label: option.label.clone().into(),
            value: option.value.clone().into(),
            recorder: recorder.map(|recorder| (row, recorder.clone())),
        })
        .collect()
}
