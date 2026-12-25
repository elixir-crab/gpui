defmodule GPUI.Display do
  @moduledoc """
  Behaviour for displays that present GPUI snapshots and return input events.

  Displays own renderer-specific lifecycle and resources while application
  sessions remain renderer-independent. Implementations provide process startup,
  snapshot synchronization, event draining, and deterministic event injection.
  Frame barriers and presentation capabilities are optional.

  Framework runtimes invoke this contract through an internal support layer that
  validates callback results and turns callback failures into structured errors.
  """

  @type snapshot :: GPUI.Snapshot.t()
  @type event :: GPUI.Event.payload()

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback sync(GenServer.server(), snapshot()) :: :ok | {:error, term()}
  @callback drain_events(GenServer.server()) :: {:ok, [event()]} | {:error, term()}
  @callback inject_event(GenServer.server(), map()) :: {:ok, term()} | {:error, term()}
  @callback await_frame(GenServer.server(), pos_integer(), pos_integer()) ::
              :ok | {:error, term()}
  @callback frame_token(GenServer.server(), pos_integer()) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback await_frame_after(
              GenServer.server(),
              pos_integer(),
              non_neg_integer(),
              pos_integer()
            ) :: :ok | {:error, term()}

  @callback presentation_capabilities(GenServer.server()) ::
              {:ok, [GPUI.Schema.Extension.Support.t()]} | {:error, term()}

  @doc """
  The last complete frame's layout of a window's elements, for `GPUI.Inspector`:
  `%{window_id:, frame:, width:, height:, newly_enabled:, elements: [...]}` with each
  element's `id`, `index`, `tag`, `x`, `y`, `width`, `height` (window points), paint
  `order`, `features`, `role`, `label`, `text` (a text run's whole string, with
  `truncated: true` when it is drawn cut short), `focused`, a text input's `value`,
  `scroll` (`[offset_x, offset_y, max_x, max_y]` where supported) and the `clip`
  (`[x, y, width, height]`) its clipping and scrolling ancestors impose; optionally
  `focus` (whether anything in the window has keyboard focus). A display that knows
  which tree the frame drew adds it as `tree` (nil when it no longer keeps it) with its
  `generation`: `GPUI.Inspector` then pairs the layout with that exact tree; without
  them it reads the window's tree before and after and uses the layout only when it held
  still.
  """
  @callback inspect_layout(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  Draws a window now, for `GPUI.Inspector` to read one the system asks no frames of
  because other windows cover it. `c:await_frame/3` then finds that frame drawn.
  """
  @callback draw_window(GenServer.server(), pos_integer()) :: :ok | {:error, term()}

  @doc """
  Dispatches a mouse, wheel, keyboard, focus, blur, or lazy-collection reveal input
  through the display window's own event pipeline, for `GPUI.Inspector`. Positions are
  window content coordinates in points.
  """
  @callback inject_input(GenServer.server(), pos_integer(), map()) :: :ok | {:error, term()}

  @doc """
  A window's pixels as PNG, for `GPUI.Inspector`: `%{png: binary, width:, height:, scale:}`
  (`width`/`height` in pixels). The display renders the window's last frame itself, so the
  window may be covered or off screen. `opts[:rect]` (`{x, y, width, height}` in window
  points) crops to that part of the window.
  """
  @callback capture_window(GenServer.server(), pos_integer(), keyword()) ::
              {:ok, %{png: binary(), width: pos_integer(), height: pos_integer(), scale: float()}}
              | {:error, term()}

  @optional_callbacks await_frame: 3,
                      frame_token: 2,
                      await_frame_after: 4,
                      presentation_capabilities: 1,
                      inspect_layout: 2,
                      draw_window: 2,
                      inject_input: 3,
                      capture_window: 3
end
