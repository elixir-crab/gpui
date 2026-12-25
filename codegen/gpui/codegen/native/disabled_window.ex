defmodule GPUI.Codegen.Native.DisabledWindow do
  @moduledoc "Defines RustQ-owned fallbacks for window NIFs without real GPUI."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/disabled.rs"]

  alias RustQ.Type, as: R

  @nif schedule: :dirty_io
  @spec open_window(
          R.resource(RuntimeResource.t()),
          term()
        ) :: R.nif_result(term())
  defnif(open_window(_runtime, _window), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec update_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          term()
        ) :: R.nif_result(term())
  defnif(update_window(_runtime, _window_id, _tree), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec close_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(close_window(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec await_frame(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif(await_frame(_runtime, _window_id, _timeout_ms), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec frame_token(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(frame_token(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec await_frame_after(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif(await_frame_after(_runtime, _window_id, _generation, _timeout_ms),
    do: real_gpui_disabled()
  )

  @nif schedule: :dirty_io
  @spec set_theme(
          R.resource(RuntimeResource.t()),
          Theme.t()
        ) :: R.nif_result(term())
  defnif(set_theme(_runtime, _mode), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec inspect_layout(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(inspect_layout(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec draw_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(draw_window(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec inject_input(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [String.t()],
          [R.f64()],
          [String.t()]
        ) :: R.nif_result(term())
  defnif(inject_input(_runtime, _window_id, _names, _numbers, _modifiers),
    do: real_gpui_disabled()
  )

  @nif schedule: :dirty_io
  @spec capture_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [R.f64()]
        ) :: R.nif_result(term())
  defnif(capture_window(_runtime, _window_id, _rect), do: real_gpui_disabled())
end
