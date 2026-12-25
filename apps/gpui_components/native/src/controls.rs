use crate::host::ComponentHost;
use crate::host_contract::{
    ComponentEvent, ComponentEventEnvelope, ComponentValue, ComponentValueEvent,
};

pub fn emit_string_change(
    host: &ComponentHost,
    window_id: u64,
    event: Option<&String>,
    value: &str,
) {
    let Some(event) = event else {
        return;
    };
    let _ = host.emit(ComponentEvent::Change(ComponentValueEvent {
        envelope: ComponentEventEnvelope {
            window_id,
            event: event.clone(),
        },
        value: ComponentValue::String(value.to_owned()),
    }));
}

pub fn tab_key_target(key: &str, current: usize, len: usize) -> Option<usize> {
    if len == 0 {
        return None;
    }
    match key {
        "left" | "up" => Some((current + len - 1) % len),
        "right" | "down" => Some((current + 1) % len),
        "home" => Some(0),
        "end" => Some(len - 1),
        "enter" | "space" => Some(current),
        _ => None,
    }
}

/// The option an arrow key checks in a radio group: Right/Down the next enabled option after
/// `current`, Left/Up the previous one, wrapping around and skipping disabled options. With
/// nothing checked an arrow checks the first enabled option.
pub fn radio_key_target(key: &str, current: Option<usize>, enabled: &[bool]) -> Option<usize> {
    let len = enabled.len();
    let forward = match key {
        "right" | "down" => true,
        "left" | "up" => false,
        _ => return None,
    };
    let Some(current) = current else {
        return enabled.iter().position(|enabled| *enabled);
    };
    (1..len)
        .map(|offset| {
            if forward {
                (current + offset) % len
            } else {
                (current + len - offset) % len
            }
        })
        .find(|&index| enabled[index])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keyboard_navigation_wraps_and_supports_endpoints() {
        assert_eq!(tab_key_target("left", 0, 3), Some(2));
        assert_eq!(tab_key_target("right", 2, 3), Some(0));
        assert_eq!(tab_key_target("home", 2, 3), Some(0));
        assert_eq!(tab_key_target("end", 0, 3), Some(2));
    }

    #[test]
    fn radio_arrows_wrap_and_skip_disabled_options() {
        let enabled = [true, false, true];
        assert_eq!(radio_key_target("right", Some(0), &enabled), Some(2));
        assert_eq!(radio_key_target("down", Some(2), &enabled), Some(0));
        assert_eq!(radio_key_target("left", Some(0), &enabled), Some(2));
        assert_eq!(radio_key_target("up", Some(2), &enabled), Some(0));
        assert_eq!(radio_key_target("right", None, &[false, true]), Some(1));
        assert_eq!(radio_key_target("right", Some(0), &[true, false]), None);
        assert_eq!(radio_key_target("left", None, &[]), None);
        assert_eq!(radio_key_target("space", Some(0), &enabled), None);
    }
}
