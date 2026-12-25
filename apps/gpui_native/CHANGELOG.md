# Changelog

## Unreleased

### Fixed

- Install source-built NIF variants via a uniquely named sibling staging file
  and rename so rebuilding does not overwrite an already-mapped library in place
  on Unix.
- Install source-built NIF variants into Mix's copied `_build` `priv/native`
  directory when `priv` is a physical copy rather than a symlink (such as on
  Windows without Developer Mode).
- Raster images draw with their red and blue channels in the right order.
- An installed raster resource keeps one GPU texture across frames, and replacing
  or dropping the resource frees it.
- Bind select all, copy, cut and paste in `text_input` to Ctrl on Linux and Windows. They
  answered to Cmd only.

### Added

- Add on-demand native layout recording (`inspect_layout` NIF and
  `GPUI.Display.Native.inspect_layout/2`) with per-tree generation pairing, text run
  truncation detection, dialog layer recording, and pre-order tree-position numbering
  across nested components and lazy collections. A window that other windows cover is
  drawn when it is read (`GPUI.Display.Native.draw_window/2`).
- Add native input injection (`inject_input` NIF and `GPUI.Display.Native.inject_input/3`)
  dispatching pointer, wheel, keyboard, focus, blur, and lazy-collection reveal actions
  through GPUI's window event pipeline.
- Add offscreen window capture (`capture_window` NIF, `GPUI.Display.Native.capture_window/3`,
  and the `inspect` Cargo feature enabled for dev/test desktop source builds) using
  `Window::render_to_image` on macOS and Windows, returning a clear error on Linux in
  `gpui-pre` 0.3.16 and in builds compiled without `inspect`.
- Headless apps: windows stay hidden and never take the focus, and on Linux no display
  server is needed. System file dialogs fail with an error instead of opening.

### Compatibility

- Documented that native Windows windows require an interactive desktop session;
  OpenSSH sessions remain suitable for package and NIF validation.

## 0.2.0-rc.2 - 2026-09-03

### Added

- Added precompiled NIFs for Apple silicon macOS and x86-64 Windows MSVC, with
  vanilla and `gpui-component` variants for each platform.

### Compatibility

- Added no-Cargo native-host loading on Apple silicon macOS and x86-64 Windows
  alongside the existing x86-64 GNU/Linux support.

## 0.2.0-rc.1 - 2026-09-02

### Breaking changes

- Extracted native loading from `gpui` into this separately installed package.
- Native builds are complete immutable `:vanilla` or `:gpui_component` hosts;
  `GPUI.Native.Backend.host_info/0` reports the loaded artifact identity.

### Added

- Added separate verified precompiled archives for vanilla and
  `gpui-component` hosts.
- Added source fallback and no-Cargo loading for supported precompiled
  consumers.
- Added native application identity propagation and typed host capability
  inspection.

### Changed

- Native source packages resolve `gpui_core` and `gpui_components` from their
  coordinated Hex package sources while preserving host-specific dependency
  graphs.

### Compatibility

- Precompiled x86-64 Linux hosts target NIF ABI 2.15 and require no GLIBC newer
  than 2.35.
