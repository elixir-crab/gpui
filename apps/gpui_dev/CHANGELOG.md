# Changelog

## Unreleased

### Added

- Added `gpui_dev` with `mix gpui.server`, a local Streamable HTTP MCP server on
  `127.0.0.1` backed by `Plug` and optional `Bandit`.
- Added host tools (`apps`, `launch`, `stop`, `restart`, `output`) and dynamic
  inspector tools built from the running app's `specs` command.
