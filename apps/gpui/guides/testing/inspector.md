# Inspecting and driving a running app

`GPUI.Inspector` inspects and drives a running `GPUI.Runtime`: where every element and
text run is laid out on screen, what is under a point, an accessibility outline of the
window, its rendered tree, handled events, root assigns, waiting assertions that retry
until a condition holds, and mouse and keyboard actions dispatched through GPUI's own
event pipeline.

Layout recording in `GPUI.Display.Native` stays off until something asks for a layout,
so an application that is not inspected does not record bounds or extra per-render
inspection state. Input injection likewise adds no work to an application nobody
inspects. Once layout recording is enabled, it remains on for the lifetime of that
runtime and `GPUI.Display.Native` retains up to 64 recent synchronized trees per window
to pair each frame with the tree it drew.

## Finding runtimes and windows

```elixir
[runtime | _] = GPUI.Inspector.runtimes()
GPUI.Inspector.windows(runtime)
#=> [%{id: 1, title: "Inbox", size: [800, 600]}]
```

Every inspection function takes a `GPUI.Runtime` and an optional `:window` id (the first
window by default).

## Reading the window

### Accessibility outline

`GPUI.Inspector.aria_snapshot/2` outlines every visible element with a role, its
accessible name, its `#id` when it has one, its state, and the text runs between them:

```elixir
%{snapshot: outline} = GPUI.Inspector.aria_snapshot(runtime)
```

```text
- textbox "Title" #title: Invoice 7
- checkbox "Send copy" #copy [checked]
- combobox "Language" #language: rust
- button "Save" #save [disabled]
```

Pass `format: :tree` for structured maps (`role`, `name`, `id`, state, a select's or
combobox's `options`, `children`), or `within: target` to scope the snapshot to one
element.

### Layout, queries, and hit stacks

- `GPUI.Inspector.layout/2` returns the window viewport and every laid-out element with
  bounds (`x`, `y`, `width`, `height` in window points from the content top-left), paint
  `order` (later is drawn over earlier), `features` (`click`, `file_drop`, `focus`,
  `scroll`, `scroll_x`), `role`, `name`, `label`, `text`, state (`visible`, `enabled`,
  `checked`, `selected`, `expanded`, `value`, `focused`, `editable`), and `scroll`
  (`offset` and `max`) on scrollable collections (`GPUI.UI.virtual_collection/1`,
  `GPUI.UI.virtual_list/1`, `GPUI.UI.tree/1`, `GPUI.UI.data_table/1`).
- `GPUI.Inspector.find/3` searches laid-out elements by string (exact id first, then
  exact label/name/text, then case-insensitive substring) or by a
  `GPUI.Inspector.Locator` selector.
- `GPUI.Inspector.at/3` returns what is under `{x, y}`: `top`, the full `stack` topmost
  first (respecting container clips), and `handlers` mapping each interaction feature to
  the topmost element that handles it.
- `GPUI.Inspector.tree/2` returns the rendered element tree joined with layout bounds,
  features, and state (pass `all: true` to keep unlabelled wrapper containers). On a
  display without layout, `tree/2` still returns the rendered tree alone.
- `GPUI.Inspector.events/2` returns the most recent handled events (default 50),
  replacing the `:value` of events from masked `GPUI.UI.input/1` controls with
  `"[masked]"`.
- `GPUI.Inspector.assigns/2` returns the window's root view assigns as they are: any
  secret the application stores in assigns (such as a password) is visible here,
  including in a failing `expect(runtime, nil, assigns: ..., equals: ...)`.

## Targets and selectors

A target (`GPUI.Inspector.Locator`) is one of:

- a string: matched against element `id`, then accessibility label, then exact text run
  text, then `#id` (as written by `aria_snapshot/2`);
- `{x, y}`: a point in window coordinates;
- a selector map or keyword list with any combination of:

| Key | Matches |
| --- | --- |
| `role:` | accessibility role (`"button"`, `"textbox"`, `"checkbox"`, …; a clickable element without a role is `"button"`) |
| `name:` | accessible name (label, else text inside) |
| `text:` | text run's text, or a control's own label |
| `label:` | accessibility label |
| `test_id:` | exact element `id` |
| `tag:` | element tag (`"div"`, `"ui_button"`, `"text_input"`, …) |
| `has_text:` | text anywhere inside the element |
| `within:` | another target the element must be inside |
| `nth:` | pick one match in document order (`0` first, `-1` last); in `find/3`, counts undrawn items of lazy collections too |
| `exact:` | `true` for whole-string, case-sensitive matching instead of case-insensitive substring |

String patterns written `"/pattern/flags"` or Elixir `Regex` values match as regular
expressions. A selector passed to `expect/4` or `within:` must match exactly one element
unless `nth:` is given; ambiguous selectors raise with the list of matches, and missing
targets suggest the closest candidates.

## Waiting and assertions

```elixir
GPUI.Inspector.wait_for(runtime, "Saved", timeout: 2_000)
GPUI.Inspector.wait_for(runtime, %{role: "dialog"}, gone: true)

GPUI.Inspector.expect(runtime, "status", [text: "Saved", exact: true])
GPUI.Inspector.expect(runtime, [role: "button", name: "Save"], disabled: true)
GPUI.Inspector.expect(runtime, [role: "listitem", within: "inbox"], count: 3)
GPUI.Inspector.expect(runtime, nil, assigns: [:document, :title], equals: "Invoice 8")
```

Supported `expect/4` assertions: `text:` (with optional `exact: true`), `value:`,
`visible:`, `hidden: true`, `enabled:`, `disabled: true`, `checked:`, `focused:`,
`selected:`, `expanded:`, `count:`, and `assigns: path, equals: value`.

Both `wait_for/3` and `expect/4` retry across frames until `:timeout` ms (default 5000)
pass, raising `ArgumentError` with the last observed value on timeout. String `wait_for`
and non-exact `text:` assertions include a `:note` when they only matched a substring of
longer text.

## Acting on the window

Actions dispatch through GPUI's own event pipeline (`Window::dispatch_event` and
`Window::dispatch_keystroke`), never calling view handlers directly. Hit testing, focus,
and key bindings are the application's real ones, and positions are window content
coordinates converted once natively.

### Pointer actions

- `GPUI.Inspector.click/3` moves to the target's center (or `at: {dx, dy}` from its
  top-left), presses, and releases. Options: `:button` (`"left"`, `"right"`, `"middle"`),
  `:modifiers` (any of `"shift"`, `"alt"`, `"option"`, `"ctrl"`, `"control"`, `"cmd"`,
  `"command"`, `"super"`, `"win"`, `"platform"`, `"primary"`, `"secondary"`, `"fn"`),
  `:at`, `:click_count`, `:option` (on a select, combobox, tabs, or radio group, chooses
  that option), `:timeout`, `:force`.
- `GPUI.Inspector.dblclick/3` double-clicks a target (`click_count: 2`).
- `GPUI.Inspector.hover/3` moves the pointer onto a target (or `at: {dx, dy}`) once it is
  visible, stable, and uncovered.
- `GPUI.Inspector.move/3`, `GPUI.Inspector.down/3`, and `GPUI.Inspector.up/3` send
  individual pointer moves, presses, and releases (with optional `at: {dx, dy}`) without
  waiting on actionability checks.
- `GPUI.Inspector.drag/4` presses on `from` (or `from_at: {dx, dy}`), glides to `to` (or
  `to_at: {dx, dy}`) in `:steps` frames (default 12), and releases. When both endpoints
  live inside the same scrollable container, it scrolls while holding the button; if
  anything fails while the button is held, it releases outside the window.
- `GPUI.Inspector.scroll/4` turns the mouse wheel by `{dx, dy}` (positive `dy` scrolls
  down) over a target, verifying that scrollable collections reporting `scroll` follow
  the requested delta.
- `GPUI.Inspector.scroll_to/3` scrolls scrollable containers holding a target—including
  offstage items of lazy collections (`GPUI.UI.virtual_collection/1`,
  `GPUI.UI.virtual_list/1`, `GPUI.UI.tree/1`, `GPUI.UI.data_table/1`)—until the target is
  in view.

### Keyboard, text, and controls

- `GPUI.Inspector.press/3` sends a keystroke (`"enter"`, `"shift-tab"`, `"primary-s"`, …)
  with optional `modifiers:` and `target:` (focused first). Pressing Tab reports which
  element received focus (`focused:`).
- `GPUI.Inspector.type/3` types characters one keystroke at a time into the focused input
  (or clicks `into: target` first).
- `GPUI.Inspector.fill/4` waits until an input is visible, enabled, and editable, focuses
  it, selects all, types the text, and waits until the input shows that text—failing with
  what the input shows instead if the application rewrote or refused it.
- `GPUI.Inspector.clear/3` empties an input (`fill(runtime, target, "")`).
- `GPUI.Inspector.focus/3` and `GPUI.Inspector.blur/2` move or clear keyboard focus.
- `GPUI.Inspector.check/3` and `GPUI.Inspector.uncheck/3` toggle checkboxes and switches
  and wait until their checked state matches.
- `GPUI.Inspector.select_option/4` chooses an option by label or value: on
  `GPUI.UI.select/1` and `GPUI.UI.combobox/1` it opens the list, navigates with arrow
  keys, and confirms with Enter; on `GPUI.UI.tabs/1` and `GPUI.UI.radio_group/1` it
  clicks the option directly and waits until it is selected. Individual tabs and radio
  options are also recorded under their control with roles `"tab"` and `"radio"`, so
  `find/3`, `click/3`, `aria_snapshot/2`, and `tree/2` can address them by name.

```elixir
GPUI.Inspector.fill(runtime, "title-input", "Invoice 8")
GPUI.Inspector.check(runtime, "send-copy")
GPUI.Inspector.select_option(runtime, "language", "Elixir")
GPUI.Inspector.click(runtime, [role: "button", name: "Save"])
```

### Waiting and action effects

Before acting, pointer and text actions wait (up to `:timeout`, default 5000 ms) until
the target is visible (scrolling it into view when inside a scrollable area), stable
across two frames, enabled, editable where text is entered, and not covered at the target
point (including by an open dialog). Timeouts name the check that failed and why.

Every action returns the handled `events` and an `effect` summary:

```elixir
%{
  handled: 1,
  assigns_changed: [:count],
  redrawn: true,
  verdict: "changed state"
}
```

### Masked inputs

When `type/3`, `fill/4`, `clear/3`, or a text-producing `press/3` acts on a masked
`GPUI.UI.input/1` (or when the focused element cannot be determined within 200 ms), the
returned text or key is replaced with `"[masked]"` and `:masked` is set to `true`.
Events returned in the action result go through the same redaction as `events/2` (which
also masks `:error` when a handler fails), and neither `effect` nor timeout errors echo
the secret.

## Screenshots and visual assertions

`screenshot/3` captures the window (or with `target:`, one element scrolled into view
first) after waiting for the frame that drew the window's latest change. GPUI renders
the window's last frame offscreen, so no screen-recording permission prompt is needed
and covered windows capture cleanly:

```elixir
# Return PNG bytes alongside device-pixel dimensions and scale
%{png: bytes, mime: "image/png", width: w, height: h, scale: scale} =
  GPUI.Inspector.screenshot(runtime, nil)

# Write one element's cropped PNG to disk
%{path: path, width: w, height: h, scale: scale} =
  GPUI.Inspector.screenshot(runtime, "tmp/card.png", target: "summary-card")
```

Masked `GPUI.UI.input/1` fields draw bullets natively, so secret text never appears in a
screenshot or its error output.

### Baseline comparisons

`expect/4` with `screenshot: name` captures until two consecutive frames match, then
compares the capture against a platform- and scale-specific baseline
(`<dir>/<name>-<platform>.png`, or `<dir>/<name>-<platform>@<scale>x.png` when `scale != 1`,
in `:dir`, `GPUI_SCREENSHOTS_DIR`, or `test/screenshots`):

```elixir
GPUI.Inspector.expect(runtime, nil, screenshot: "settings")

GPUI.Inspector.expect(runtime, "card",
  screenshot: "card",
  threshold: 0.2,
  max_diff_pixels: 12,
  mask: ["timestamp"]
)
```

- **Missing baseline**: writes the captured image to the baseline path and fails so you
  can inspect it before the next run.
- **Mismatch**: leaves the baseline untouched, writes `<name>-expected.png`,
  `<name>-actual.png`, and `<name>-diff.png` to `_build/gpui_screenshots/`, and fails
  with the differing pixel count, ratio, and file paths.
- **Updating baselines**: pass `update: true` or set `GPUI_UPDATE_SCREENSHOTS=1`.

### Turning on window capture

Capture needs GPUI features meant for testing, so the precompiled library doesn't have it.
Ask for it in `config/config.exs`, outside production, and build the library from source:

```elixir
config :gpui_native, window_capture: config_env() != :prod
```

```sh
GPUI_BUILD_FROM_SOURCE=1 mix deps.compile gpui_native --force
```

It works on macOS and Windows. GPUI 0.3.16 can't capture a window on Linux. Where capture
isn't available, `screenshot/3` raises an error that says why.

## Inspecting from outside the app

`GPUI.Inspector.Server` exposes `GPUI.Inspector` over a local loopback TCP endpoint so
tools outside the running application — including `mix gpui.inspect` and clients built
on `GPUI.Inspector.Client` — can inspect and drive it.

### Enabling and discovery

The endpoint is **off by default**: nothing listens, no file is written, and no `:logger`
handler is installed unless you start the app with `GPUI_INSPECT=1` or configure
`config :gpui, inspect: true`:

```sh
GPUI_INSPECT=1 mix run --no-halt
```

When enabled, each `GPUI.Runtime` listens on `127.0.0.1` on an OS-assigned free port and
writes a discovery JSON file (`port`, a 256-bit random `token`, `app`, `os_pid`, `cwd`,
and `started_at`) under `<user cache>/gpui/inspect/<os pid>-<n>.json` (or
`GPUI_INSPECT_FILE` when set). The file is removed when the runtime stops; files left by
apps that died are removed by the next client.

- **Unix (macOS and Linux)**: the discovery file (`0600`) is created with owner-only
  permissions from birth and moved into place atomically, and the default directory
  (`0700`) is verified to be owned by the current user.
- **Windows**: the default cache directory lives under `%LOCALAPPDATA%`, whose per-user
  NTFS ACL grants access only to the owning user, `SYSTEM`, and `Administrators`. If you
  override the location with `GPUI_INSPECT_FILE`, place it in a directory with equivalent
  per-user ACLs.

### Protocol and security

The wire protocol is one JSON object per line in each direction:

```json
{"token": "...", "cmd": "find", "args": {"query": "Save"}}
{"ok": true, "result": [...]}
```

- Tokens are compared in constant time before `cmd` or `args` are read; a missing or
  wrong token closes the connection after one generic `"unauthorized"` error.
- Line length, concurrent connections, and unauthenticated idle time are bounded.
- Malformed JSON, unknown commands, and unknown arguments return errors without crashing
  the runtime or creating atoms.
- Masked input redaction applies to replies, errors, and the `logs` buffer alike:
  failures while handling (or rendering after) a masked input event strip their arguments
  and error details before logging.
- The endpoint runs as the application's OS user, so any client with the token can write
  files anywhere that user can (for example via `screenshot` `path` or `expect`
  `screenshot` baselines/`dir`). Keep inspection disabled outside local development and
  testing, and never share the token or discovery file.

In addition to `GPUI.Inspector`'s read, wait, assert, action, and screenshot commands,
the endpoint provides:

- `specs` — every supported command with a JSON Schema of its arguments;
- `capabilities` — what this display supports (`commands`, `layout`, `input`, `os`);
- `logs` — recent `Logger` entries buffered while inspection is enabled (`since`,
  `level`).

### Command line (`mix gpui.inspect`)

```sh
mix gpui.inspect list
mix gpui.inspect aria_snapshot
mix gpui.inspect find Save
mix gpui.inspect fill title-input "Invoice 8"
printf %s "$PW" | mix gpui.inspect fill password -
mix gpui.inspect click '{"role":"button","name":"Save"}'
mix gpui.inspect expect status text "Saved" --exact
mix gpui.inspect screenshot tmp/screen.png --target summary-card
mix gpui.inspect logs --level warning
```

Pass `-` as the text to `fill` or `type` to read from stdin (one trailing newline is
removed), keeping secrets for masked fields out of shell history and process listings.
Pass `--json` for machine-readable JSON output on every command (including `list`,
`aria_snapshot`, `logs`, and errors on stdout with a non-zero exit), `--window ID` to
target a specific window, and `--app NAME`, `--pid OS_PID`, or `--file PATH` to choose
among multiple running apps. Commands exit non-zero with a clear error message on
failure.

## Frame synchronization and display support

Reads wait for the frame that drew the window's latest tree, so a read right after
`GPUI.Runtime.send_view/3` or another synchronized update sees what the view rendered.
Each layout is paired with the exact tree that frame drew: `GPUI.Display.Native` tags
each tree with a generation and returns the matching tree alongside the layout, while
custom displays that do not report generations are fenced by verifying the window's tree
did not change during the read.

The window doesn't have to be in view: one that other windows cover, which the system
stops asking for frames, is drawn for the read, about a tenth of a second later. A window
that still hasn't drawn within the timeout raises an error instead of returning a stale
layout. A display that does not implement `c:GPUI.Display.inspect_layout/2` or
`c:GPUI.Display.inject_input/3` (such as `GPUI.Test.Display`) still supports `runtimes/0`,
`windows/1`, `tree/2`, `events/2`, and `assigns/2`, and raises a clear error on layout
reads or input injection.

## Running headless

Set `GPUI_HEADLESS=1`, configure `config :gpui, headless: true`, or pass
`display_opts: [headless: true]` to run an application with hidden windows (and no Dock
icon on macOS) that never take focus while `GPUI.Inspector` (and `GPUI_INSPECT=1` /
`mix gpui.inspect`) reads, drives, and screenshots it:

```sh
GPUI_HEADLESS=1 GPUI_INSPECT=1 mix run --no-halt
```

- **One mode per process**: the first runtime started in a BEAM process decides whether
  the native host is headless. Starting a windowed runtime after a headless one returns an
  error on every platform; on Linux, starting a headless runtime after a windowed one also
  returns an error.
- **On-demand drawing**: hidden windows only draw when `GPUI.Inspector` reads, acts on, or
  captures them, so animations and timer-driven redraws only advance when the window is
  read. Direct calls to `GPUI.Runtime.await_frame/3` or `GPUI.Runtime.await_frame_after/4`
  will time out without an inspector call.
- **Action results**: `redrawn` is `nil`, because every read draws the window. A click that
  only changes a control itself, such as opening a dropdown, reports no app event.
- **Clipboard and system UI**: on macOS and Windows, copy/cut/paste still uses the system
  clipboard (shared with the user); on Linux headless mode, clipboard reads return `nil`
  and writes do nothing. File dialogs fail immediately with an error event, the system
  bell is silenced, and custom window-chrome actions (drag, minimize, maximize) are
  ignored.
- **Focus**: element `phx-focus` and `phx-blur` events fire as focus moves or focused
  elements leave the tree, but window-level focus/blur events do not fire and popup
  controls that dismiss only on blur stay open until closed with Escape or a click.
- **Linux**: headless mode needs no X11 or Wayland display server, and (as in windowed
  mode) `screenshot/3` is unavailable on Linux.

## Recorded flows

You can record what an agent or `mix gpui.inspect` does to a running app, save it as a
JSON flow (`GPUI.Inspector.Flow`), and replay it later as a smoke test:

```sh
mix gpui.inspect record_start "save profile"
mix gpui.inspect fill display-name "Grace Hopper"
mix gpui.inspect click '{"role":"button","name":"Save"}'
mix gpui.inspect expect status text "Saved" --exact
mix gpui.inspect record_stop smoke/save_profile.json
```

- **What is recorded**: acting and checking commands (`click`, `fill`, `type`, `press`,
  `expect`, `wait_for`, ...) from any client of the endpoint that succeed, in the order
  they finish (up to 1,000 steps; hitting the limit is reported rather than dropped
  quietly). Read-only commands (`find`, `layout`, `tree`, `screenshot`, `logs`, ...) and
  steps replayed by `run_flow` are not recorded. Only one recording and one replay run at
  a time. A recording ends when the app stops, and leaves out a command still running at
  `record_stop`.
- **Targets**: targets are kept as sent. If a recorded target uses an ID that looks
  generated (such as a random hex or timestamp suffix), `record_stop` includes a warning
  suggesting a stable ID or role/name selector.
- **Masked inputs**: text entered into a masked `GPUI.UI.input/1` (`fill`, `type`,
  character `press`, or `expect` `value`) is never written to the flow file or returned
  by `record_stop`. Instead the step stores `"secret": "<element id>"`. A single key can't
  be replayed that way, so `record_stop` warns about it: use `fill` for masked inputs.
  Replay reads `GPUI_SECRET_<ID>` from the app's environment (upper-cased,
  non-alphanumeric runs replaced with `_`), fails before step 1 if the variable is
  missing, and scrubs the value from errors and health findings.
- **Replay**: `mix gpui.inspect run_flow smoke/save_profile.json` or
  `GPUI.Inspector.Flow.run/3` validates every step before running step 1, stops at the
  first failure (naming its 1-based step number, command, arguments, and error), and
  fails if the runtime/session/display died or was restarted, or if anything in the app's
  VM logged an error while the flow ran (warnings are reported without failing). With
  `gpui_dev`, `mix gpui.smoke` launches the app and replays a folder of flows against that
  single app instance in name order.
