use crate::controls::{emit_string_change, radio_key_target};
use crate::host::ComponentHost;
use crate::rendered_control::{Accessibility, KeyDownHandler, RenderedControl};
use crate::RadioGroupNode;
use zed_gpui as gpui;

/// Prepaint callback receiving the laid-out bounds of each rendered radio option.
pub type OptionBoundsRecorder =
    Box<dyn Fn(Vec<gpui::Bounds<gpui::Pixels>>, &mut gpui::Window, &mut gpui::App)>;

pub struct RadioContext<'a> {
    pub window_id: u64,
    pub host: ComponentHost,
    pub window: &'a mut gpui::Window,
    pub cx: &'a mut gpui::App,
    pub on_option_bounds: Option<OptionBoundsRecorder>,
}

pub fn render(node: RadioGroupNode, context: &mut RadioContext<'_>) -> RenderedControl {
    use gpui::{IntoElement, ParentElement, Styled};
    use gpui_component::{h_flex, radio::Radio, v_flex, Sizable};
    let horizontal = node.orientation.as_deref() == Some("horizontal");
    let selected = node.value.clone();
    // One handle for the group, whichever option is checked, so focus survives a change.
    let group_focus = context
        .window
        .use_keyed_state(format!("{}-group-focus", node.id), context.cx, |_, cx| {
            cx.focus_handle()
        })
        .read(context.cx)
        .clone();
    let tab_index = node
        .options
        .iter()
        .position(|option| {
            selected.as_ref() == Some(&option.value) && !node.disabled && !option.disabled
        })
        .or_else(|| {
            node.options
                .iter()
                .position(|option| !node.disabled && !option.disabled)
        });
    let host = context.host.clone();
    let event = node.change.clone();
    let window_id = context.window_id;
    let size = node.size.clone();
    let key_down = (!node.disabled).then(|| {
        // Arrow keys check the next or previous enabled option, from the checked one, as in
        // a native radio group. The app's value stays authoritative: it rerenders the group
        // with what it accepted.
        let values = node
            .options
            .iter()
            .map(|option| option.value.clone())
            .collect::<Vec<_>>();
        let enabled = node
            .options
            .iter()
            .map(|option| !option.disabled)
            .collect::<Vec<_>>();
        let current = values
            .iter()
            .position(|value| selected.as_ref() == Some(value));
        let host = host.clone();
        let event = event.clone();
        let group_focus = group_focus.clone();
        Box::new(
            move |key: &gpui::KeyDownEvent, window: &mut gpui::Window, cx: &mut gpui::App| {
                let modifiers = key.keystroke.modifiers;
                if modifiers.platform || modifiers.control || modifiers.alt {
                    return;
                }
                let Some(target) = radio_key_target(key.keystroke.key.as_str(), current, &enabled)
                else {
                    return;
                };
                // A radio the user tabbed to would keep the focus after losing the check.
                group_focus.focus(window, cx);
                emit_string_change(&host, window_id, event.as_ref(), &values[target]);
                cx.stop_propagation();
            },
        ) as KeyDownHandler
    });
    let radios = node.options.into_iter().enumerate().map(|(index, option)| {
        let value = option.value;
        let host = host.clone();
        let event = event.clone();
        let mut radio = Radio::new(format!("{}-{value}", node.id))
            .label(option.label)
            .checked(selected.as_ref() == Some(&value))
            .disabled(node.disabled || option.disabled)
            .tab_stop(tab_index == Some(index))
            .tab_index(if tab_index == Some(index) { 0 } else { -1 })
            .on_click(move |checked, _, _| {
                if *checked {
                    emit_string_change(&host, window_id, event.as_ref(), &value);
                }
            });
        radio = match size.as_deref() {
            Some("xs") => radio.xsmall(),
            Some("sm") => radio.small(),
            Some("lg") => radio.large(),
            _ => radio,
        };
        radio
    });
    let mut group = if horizontal {
        h_flex().w_full().flex_wrap()
    } else {
        v_flex()
    }
    .gap_3()
    .children(radios);
    if let Some(recorder) = context.on_option_bounds.take() {
        group = group.on_children_prepainted(recorder);
    }
    let group = group.into_any_element();
    RenderedControl {
        element: group,
        test_id: node.id,
        primary_focus: tab_index.map(|_| group_focus),
        accessibility: Accessibility::group(
            node.label,
            if horizontal {
                gpui::Orientation::Horizontal
            } else {
                gpui::Orientation::Vertical
            },
            node.disabled,
        ),
        key_down,
    }
}
