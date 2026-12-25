use crate::element::ElementRenderContext;
use crate::gpui;

#[cfg(feature = "components")]
#[allow(dead_code)]
pub(crate) fn attach_rendered_control(
    rendered: gpui_components::rendered_control::RenderedControl,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        InteractiveElement, IntoElement, ParentElement, StatefulInteractiveElement, Styled,
    };

    let accessibility = rendered.accessibility;
    let mut element = gpui::div()
        .id(format!("{}-component", rendered.test_id))
        .role(accessibility.role)
        .child(rendered.element);
    if let Some(label) = accessibility.label {
        element = element.aria_label(label);
    }
    if let Some(orientation) = accessibility.orientation {
        element = element.aria_orientation(orientation);
    }
    if let Some(toggled) = accessibility.toggled {
        element = element.aria_toggled(toggled);
    }
    // On the element that takes the control's focus, so its keys reach the handler whether
    // the control or something inside it (a radio the user tabbed to) has the focus.
    if let Some(key_down) = rendered.key_down {
        element = element
            .focus_visible(|style| style.border_2().border_color(gpui::rgb(0x60a5fa)))
            .on_key_down(move |event, window, cx| key_down(event, window, cx));
    }
    let focus = rendered.primary_focus.clone();
    let element = if accessibility.disabled {
        element.tab_index(-1)
    } else {
        element
    };
    crate::element::register_test_target(element, rendered.test_id, focus, context)
        .into_any_element()
}
