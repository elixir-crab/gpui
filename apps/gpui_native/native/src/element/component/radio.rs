use crate::element::ElementRenderContext;
use crate::{gpui, RadioGroupComponentNode};

#[cfg(not(feature = "components"))]
use super::render_component_fallback;

#[cfg(feature = "components")]
pub(crate) fn render(
    node: RadioGroupComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let on_option_bounds = context.runtime.inspector.enabled().then(|| {
        let owner_index = context.current_tree_index() as u32;
        let metas = node
            .options
            .iter()
            .enumerate()
            .map(|(row, option)| {
                let option_disabled = node.disabled || option.disabled;
                let features = if option_disabled {
                    Vec::new()
                } else {
                    vec!["click".to_string()]
                };
                (
                    row,
                    crate::inspect::InspectMeta {
                        index: row as u32,
                        owner: Some(owner_index),
                        tag: "ui_radio_option".to_string(),
                        features,
                        role: Some("radio".to_string()),
                        label: Some(option.label.clone()),
                        value: Some(option.value.clone()),
                        ..Default::default()
                    },
                )
            })
            .collect::<Vec<_>>();
        Box::new(crate::inspect::children_recorder(
            metas,
            context.runtime.clone(),
            context.window_id,
        )) as gpui_components::radio::OptionBoundsRecorder
    });
    let owner = crate::radio_group_to_owner(node);
    let rendered = gpui_components::radio::render(
        owner,
        &mut gpui_components::radio::RadioContext {
            window_id: context.window_id,
            host: context.runtime.component_host().clone(),
            window: context.window,
            cx: context.cx,
            on_option_bounds,
        },
    );
    crate::rendered_control::attach_rendered_control(rendered, context)
}

#[cfg(not(feature = "components"))]
pub(crate) fn render(
    node: RadioGroupComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, Some(node.label), Vec::new(), context)
}
