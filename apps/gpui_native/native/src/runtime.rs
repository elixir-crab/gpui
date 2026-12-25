use crate::event::NativeEvent;
use std::sync::{Arc, Mutex};

#[cfg(feature = "real-gpui")]
use crate::WindowCommand;
#[cfg(feature = "real-gpui")]
use futures::channel::mpsc;
#[cfg(feature = "real-gpui")]
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        OnceLock,
    },
};

#[cfg(feature = "real-gpui")]
pub(crate) type FocusBinding = (Option<String>, Option<String>);
#[cfg(feature = "real-gpui")]
type FocusBindingKey = (u64, String);

#[cfg(feature = "real-gpui")]
struct GpuiHost {
    commands: mpsc::UnboundedSender<WindowCommand>,
    headless: bool,
}

#[cfg(feature = "real-gpui")]
static NEXT_RUNTIME_ID: AtomicU64 = AtomicU64::new(1);
#[cfg(feature = "real-gpui")]
static GPUI_HOST: OnceLock<GpuiHost> = OnceLock::new();

pub(crate) struct RuntimeState {
    #[cfg(feature = "real-gpui")]
    pub(crate) headless: bool,
    pub(crate) events: Mutex<Vec<NativeEvent>>,
    #[cfg(feature = "components")]
    component_host: OnceLock<gpui_components::host::ComponentHost>,
    #[cfg(feature = "real-gpui")]
    pub(crate) resources: Mutex<HashMap<String, Arc<crate::gpui::RenderImage>>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) input_values: Mutex<HashMap<String, String>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_requests: Mutex<HashMap<(u64, String), u64>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_bindings: Mutex<HashMap<FocusBindingKey, FocusBinding>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_observers: Mutex<std::collections::HashSet<(u64, String)>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_handles: Mutex<HashMap<(u64, String), crate::gpui::FocusHandle>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) headless_focused: Mutex<HashMap<u64, HashMap<String, Option<String>>>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) element_bounds: Mutex<HashMap<(u64, String), crate::event::ElementBoundsGeometry>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) inspector: crate::inspect::Inspector,
}

pub(crate) type SharedRuntime = Arc<RuntimeState>;

impl RuntimeState {
    #[cfg(test)]
    pub(crate) fn new() -> Self {
        Self::with_headless(false)
    }

    pub(crate) fn with_headless(headless: bool) -> Self {
        #[cfg(not(feature = "real-gpui"))]
        let _ = headless;

        Self {
            #[cfg(feature = "real-gpui")]
            headless,
            events: Mutex::new(Vec::new()),
            #[cfg(feature = "components")]
            component_host: OnceLock::new(),
            #[cfg(feature = "real-gpui")]
            resources: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            input_values: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_requests: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_bindings: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_observers: Mutex::new(std::collections::HashSet::new()),
            #[cfg(feature = "real-gpui")]
            focus_handles: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            headless_focused: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            element_bounds: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            inspector: crate::inspect::Inspector::new(),
        }
    }

    #[cfg(feature = "components")]
    pub(crate) fn component_host(self: &Arc<Self>) -> &gpui_components::host::ComponentHost {
        self.component_host.get_or_init(|| {
            gpui_components::host::ComponentHost::new(Arc::new(
                crate::component_host::NifComponentEventSink::new(self.clone()),
            ))
        })
    }
}

pub struct RuntimeResource {
    pub(crate) state: SharedRuntime,
    #[cfg(feature = "real-gpui")]
    pub(crate) id: u64,
    #[cfg(feature = "real-gpui")]
    pub(crate) command_tx: mpsc::UnboundedSender<WindowCommand>,
    #[cfg(feature = "real-gpui")]
    pub(crate) stopped: AtomicBool,
}

#[rustler::resource_impl]
impl rustler::Resource for RuntimeResource {}

impl RuntimeResource {
    #[cfg(feature = "real-gpui")]
    pub(crate) fn new() -> Result<Self, &'static str> {
        Self::new_with_headless(false)
    }

    #[cfg(feature = "real-gpui")]
    pub(crate) fn new_with_headless(headless: bool) -> Result<Self, &'static str> {
        let command_tx = gpui_command_sender_for_runtime(headless)?;
        Ok(Self {
            state: Arc::new(RuntimeState::with_headless(headless)),
            id: NEXT_RUNTIME_ID.fetch_add(1, Ordering::Relaxed),
            command_tx,
            stopped: AtomicBool::new(false),
        })
    }

    #[cfg(not(feature = "real-gpui"))]
    pub(crate) fn new() -> Self {
        Self::new_with_headless(false)
    }

    #[cfg(not(feature = "real-gpui"))]
    pub(crate) fn new_with_headless(headless: bool) -> Self {
        Self {
            state: Arc::new(RuntimeState::with_headless(headless)),
        }
    }
}

#[cfg(feature = "real-gpui")]
impl Drop for RuntimeResource {
    fn drop(&mut self) {
        if !self.stopped.swap(true, Ordering::AcqRel) {
            let _ = self
                .command_tx
                .unbounded_send(WindowCommand::ShutdownRuntime {
                    runtime_id: self.id,
                    reply: None,
                });
        }
    }
}

#[cfg(feature = "real-gpui")]
fn check_host_headless_compatibility(
    host_headless: bool,
    requested_headless: bool,
) -> Result<(), &'static str> {
    if !requested_headless && host_headless {
        return Err(
            "headless_host_mismatch: GPUI host was already started headless; \
             windowed runtimes cannot start after a headless one in the same process",
        );
    }
    #[cfg(target_os = "linux")]
    if requested_headless && !host_headless {
        return Err(
            "headless_host_mismatch: Linux GPUI host was already started windowed; \
             start the process with GPUI_HEADLESS=1 or config :gpui, headless: true",
        );
    }
    Ok(())
}

#[cfg(feature = "real-gpui")]
pub(crate) fn gpui_command_sender() -> Result<mpsc::UnboundedSender<WindowCommand>, &'static str> {
    start_or_get_command_sender(false, false)
}

#[cfg(feature = "real-gpui")]
fn gpui_command_sender_for_runtime(
    headless: bool,
) -> Result<mpsc::UnboundedSender<WindowCommand>, &'static str> {
    start_or_get_command_sender(headless, true)
}

#[cfg(feature = "real-gpui")]
fn start_or_get_command_sender(
    headless: bool,
    check_mode: bool,
) -> Result<mpsc::UnboundedSender<WindowCommand>, &'static str> {
    if let Some(host) = GPUI_HOST.get() {
        if host.commands.is_closed() {
            return Err("gpui_runtime_stopped");
        }
        if check_mode {
            check_host_headless_compatibility(host.headless, headless)?;
        }
        return Ok(host.commands.clone());
    }

    let (sender, receiver) = mpsc::unbounded();

    match GPUI_HOST.set(GpuiHost {
        commands: sender.clone(),
        headless,
    }) {
        Ok(()) => {
            crate::host::start(receiver, sender.clone(), headless)?;
            Ok(sender)
        }
        Err(_host) => {
            let host = GPUI_HOST.get().ok_or("gpui_runtime_start_failed")?;
            if host.commands.is_closed() {
                return Err("gpui_runtime_stopped");
            }
            if check_mode {
                check_host_headless_compatibility(host.headless, headless)?;
            }
            Ok(host.commands.clone())
        }
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod tests {
    use super::*;

    #[test]
    fn dropping_runtime_requests_non_blocking_shutdown() {
        let (command_tx, mut commands) = mpsc::unbounded();
        let runtime = RuntimeResource {
            state: Arc::new(RuntimeState::new()),
            id: 42,
            command_tx,
            stopped: AtomicBool::new(false),
        };

        drop(runtime);

        match commands
            .try_recv()
            .expect("shutdown command should be queued")
        {
            WindowCommand::ShutdownRuntime {
                runtime_id: 42,
                reply: None,
            } => {}
            _other => panic!("unexpected runtime drop command"),
        }
    }
}
