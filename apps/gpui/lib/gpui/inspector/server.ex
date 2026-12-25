defmodule GPUI.Inspector.Server do
  @moduledoc """
  A local endpoint that lets tools outside a running GPUI application (`mix gpui.inspect`,
  clients using `GPUI.Inspector.Client`) use `GPUI.Inspector` on it.

  Off by default. Started with each `GPUI.Runtime` only when `GPUI_INSPECT=1` is set in
  the environment or `config :gpui, inspect: true` is configured; otherwise nothing
  listens, no discovery file is written, and no `:logger` handler is installed.

  When enabled, the server listens on `127.0.0.1` on an OS-assigned free port and writes
  a discovery file at `<user cache>/gpui/inspect/<os pid>-<n>.json` (or `GPUI_INSPECT_FILE`
  when set) containing `port`, a random `token`, `app`, `os_pid`, `cwd`, and `started_at`.
  On Unix, the discovery file (`0600`) is created with owner-only permissions from birth
  and placed atomically, and the default directory (`0700`) is verified to be owned by
  the current user; on Windows, the default cache directory lives under `%LOCALAPPDATA%`,
  whose per-user NTFS ACL restricts access to the owning user, `SYSTEM`, and
  `Administrators`. The discovery file is removed when the runtime stops; files left by
  apps that died are removed by the next client.

  ## Protocol and security

  One JSON object per line each way:

      {"token": "...", "cmd": "find", "args": {"query": "Save"}}
      {"ok": true, "result": [...]}   # or {"ok": false, "error": "..."}

  The token is compared in constant time before the command name is read; a missing or
  wrong token closes the connection after one generic error. Line length, concurrent
  connections, and unauthenticated idle time are bounded. Malformed JSON, unknown
  commands, and unknown arguments return errors without crashing the runtime or leaking
  atoms.

  Because the endpoint runs as the application's OS user, any client holding the token can
  write files anywhere that user can (for example, via `screenshot` `path` or `expect`
  `screenshot` baselines).

  `specs/0` (also the `specs` command) describes every command with a JSON Schema of its
  arguments, written for an agent; `commands/0` lists their names.
  """

  use GenServer
  require Logger

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, Log}

  @max_line_bytes 262_144
  @max_connections 32
  # Few enough that a recording usually fits back into one `run_flow` request.
  @max_recorded_steps 1_000
  @flow_step_timeout_ms 60_000
  @auth_timeout_ms 5_000
  @idle_timeout_ms 60_000

  @log_levels %{
    "debug" => :debug,
    "info" => :info,
    "notice" => :notice,
    "warning" => :warning,
    "error" => :error,
    "critical" => :critical,
    "alert" => :alert,
    "emergency" => :emergency
  }

  @modifiers ~w(shift alt option ctrl control cmd command super win platform primary secondary fn)
  @buttons ~w(left right middle)

  @window %{"type" => "integer", "description" => "Window id (default: the first window)."}
  @timeout %{
    "type" => "integer",
    "description" => "Milliseconds to wait (default 5000)."
  }
  @force %{
    "type" => "boolean",
    "description" => "Skip actionability checks (visible, stable, enabled, receives input)."
  }
  @modifiers_schema %{
    "type" => "array",
    "items" => %{"type" => "string", "enum" => @modifiers},
    "description" => "Modifiers held: primary is cmd on macOS and ctrl elsewhere."
  }
  @button_schema %{"type" => "string", "enum" => @buttons, "description" => "Default left."}
  @point_offset %{
    "type" => "array",
    "items" => %{"type" => "number"},
    "minItems" => 2,
    "maxItems" => 2,
    "description" => "[dx, dy] offset in window points from the element's top-left."
  }
  @selector_properties %{
    "role" => %{
      "type" => "string",
      "description" =>
        "Accessibility role: button, textbox, checkbox, switch, combobox, slider, tab, " <>
          "radio, listitem, option, dialog, img, text, ... (a clickable element without a role is a button)."
    },
    "name" => %{"type" => "string", "description" => "Accessible name (label, else its text)."},
    "text" => %{"type" => "string", "description" => "A text run's text, or a control's label."},
    "label" => %{"type" => "string", "description" => "Accessibility label."},
    "test_id" => %{"type" => "string", "description" => "The element's exact id."},
    "tag" => %{"type" => "string", "description" => "Element tag: div, text, ui_button, ..."},
    "has_text" => %{"type" => "string", "description" => "Text anywhere inside the element."},
    "within" => %{"description" => "Another target the element must be inside."},
    "nth" => %{
      "type" => "integer",
      "description" => "Pick one match in document order: 0 first, -1 last."
    },
    "exact" => %{
      "type" => "boolean",
      "description" =>
        "Match name/text/label/has_text whole and case-sensitively (default: case-insensitive substring)."
    }
  }
  @target %{
    "description" =>
      "Element id or #id, accessibility label, text run's exact text, [x, y] window points, " <>
        "or a selector object such as {\"role\": \"button\", \"name\": \"Save\"}. " <>
        "Text values written /pattern/flags are regular expressions.",
    "oneOf" => [
      %{"type" => "string"},
      %{"type" => "array", "items" => %{"type" => "number"}, "minItems" => 2, "maxItems" => 2},
      %{"type" => "object", "properties" => @selector_properties, "additionalProperties" => false}
    ]
  }
  @action_result "Returns the handled events and an effect summary ({handled, assigns_changed, redrawn, verdict})."

  @specs [
    %{
      name: "windows",
      description: "List the runtime's windows: id, title, and size ([width, height] in points).",
      args: %{}
    },
    %{
      name: "aria_snapshot",
      description:
        "Accessibility outline of every visible element with a role, its accessible name, " <>
          "#id, state, and text runs. Returns {snapshot: text}, or {nodes: [...]} with format \"tree\".",
      args: %{
        "within" => Map.put(@target, "description", "Limit the snapshot to one element."),
        "format" => %{"type" => "string", "enum" => ~w(yaml tree)},
        "window" => @window
      }
    },
    %{
      name: "find",
      description:
        "Laid-out elements matching query, in paint order, with bounds, features, role, name, " <>
          "label, text, state, and scroll offset/max on scrollable collections. Returns an array.",
      args: %{
        "query" => Map.put(@target, "description", "String query or selector object."),
        "window" => @window
      },
      required: ["query"]
    },
    %{
      name: "layout",
      description:
        "Every laid-out element of the frame drawing the latest tree, with viewport width and height.",
      args: %{"window" => @window}
    },
    %{
      name: "tree",
      description:
        "Rendered element tree joined with layout bounds, features, and state. Without all: true, " <>
          "unlabelled wrapper nodes are flattened away.",
      args: %{
        "all" => %{"type" => "boolean", "description" => "Keep unlabelled wrapper containers."},
        "window" => @window
      }
    },
    %{
      name: "at",
      description:
        "Elements under a window point [x, y]: top, full stack topmost first, and per-feature handlers.",
      args: %{
        "x" => %{"type" => "number", "description" => "X coordinate in window points."},
        "y" => %{"type" => "number", "description" => "Y coordinate in window points."},
        "window" => @window
      },
      required: ["x", "y"]
    },
    %{
      name: "assigns",
      description:
        "The window's root view assigns as they are (secrets stored in assigns appear here).",
      args: %{"window" => @window}
    },
    %{
      name: "events",
      description:
        "Recent handled events (newest last, default 50), with masked input values redacted to \"[masked]\".",
      args: %{
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "Maximum number of events to return (default 50)."
        }
      }
    },
    %{
      name: "screenshot",
      description:
        "PNG of the window, or of one element with target (scrolled into view first). " <>
          "With path, writes the PNG there and returns {path, width, height, scale}; without path, " <>
          "returns {png: base64, mime: \"image/png\", width, height, scale}.",
      args: %{
        "path" => %{
          "type" => "string",
          "description" => "File path to write the PNG to; omit to return base64 PNG inline."
        },
        "target" =>
          Map.put(@target, "description", "Crop to this element instead of the window."),
        "window" => @window
      }
    },
    %{
      name: "wait_for",
      description:
        "Wait until query matches at least one laid-out element, or matches none when gone is true.",
      args: %{
        "query" => Map.put(@target, "description", "String query or selector object."),
        "gone" => %{"type" => "boolean", "description" => "Wait until nothing matches."},
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["query"]
    },
    %{
      name: "expect",
      description:
        "Assert one condition on target, retrying until it holds or timeout passes: text (with optional exact), " <>
          "value, visible, hidden, enabled, disabled, checked, focused, selected, expanded, count, " <>
          "assigns (with equals; target omitted/null), or screenshot (baseline name with optional threshold, " <>
          "max_diff_pixels, max_diff_pixel_ratio, mask, dir, results_dir, update).",
      args: %{
        "target" => @target,
        "text" => %{"type" => "string"},
        "exact" => %{"type" => "boolean"},
        "value" => %{},
        "visible" => %{"type" => "boolean"},
        "hidden" => %{"type" => "boolean"},
        "enabled" => %{"type" => "boolean"},
        "disabled" => %{"type" => "boolean"},
        "checked" => %{"type" => "boolean"},
        "focused" => %{"type" => "boolean"},
        "selected" => %{"type" => "boolean"},
        "expanded" => %{"type" => "boolean"},
        "count" => %{"type" => "integer", "minimum" => 0},
        "assigns" => %{
          "oneOf" => [
            %{"type" => "string"},
            %{
              "type" => "array",
              "items" => %{"oneOf" => [%{"type" => "string"}, %{"type" => "integer"}]}
            }
          ]
        },
        "equals" => %{},
        "screenshot" => %{"type" => "string"},
        "threshold" => %{"type" => "number"},
        "max_diff_pixels" => %{"type" => "integer", "minimum" => 0},
        "max_diff_pixel_ratio" => %{"type" => "number"},
        "mask" => %{"type" => "array", "items" => @target},
        "dir" => %{"type" => "string"},
        "results_dir" => %{"type" => "string"},
        "update" => %{"type" => "boolean"},
        "timeout" => @timeout,
        "window" => @window
      }
    },
    %{
      name: "click",
      description:
        "Click target (waiting until actionable). With option on a select, combobox, tabs, or radio group, " <>
          "chooses that option. " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "button" => @button_schema,
        "modifiers" => @modifiers_schema,
        "click_count" => %{"type" => "integer", "minimum" => 1},
        "option" => %{"type" => "string", "description" => "Option label or value to choose."},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "dblclick",
      description: "Double-click target (click_count 2). " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "button" => @button_schema,
        "modifiers" => @modifiers_schema,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "hover",
      description: "Move the pointer onto target once actionable. " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "move",
      description:
        "Move the pointer to target without waiting on actionability checks. " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "down",
      description: "Press a mouse button on target without releasing. " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "button" => @button_schema,
        "modifiers" => @modifiers_schema,
        "click_count" => %{"type" => "integer", "minimum" => 1},
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "up",
      description: "Release a mouse button on target. " <> @action_result,
      args: %{
        "target" => @target,
        "at" => @point_offset,
        "button" => @button_schema,
        "modifiers" => @modifiers_schema,
        "click_count" => %{"type" => "integer", "minimum" => 1},
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "drag",
      description:
        "Press on from, move to to in steps frames (default 12), and release. " <> @action_result,
      args: %{
        "from" => @target,
        "to" => @target,
        "from_at" => @point_offset,
        "to_at" => @point_offset,
        "steps" => %{"type" => "integer", "minimum" => 1},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["from", "to"]
    },
    %{
      name: "scroll",
      description:
        "Scroll the mouse wheel over target by [dx, dy] window points (positive dy scrolls down). " <>
          @action_result,
      args: %{
        "target" => @target,
        "dy" => %{"type" => "number", "description" => "Vertical delta (positive scrolls down)."},
        "dx" => %{"type" => "number", "description" => "Horizontal delta (default 0)."},
        "modifiers" => @modifiers_schema,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "dy"]
    },
    %{
      name: "scroll_to",
      description:
        "Scroll scrollable containers (including lazy collections) until target is in view.",
      args: %{
        "target" => @target,
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "press",
      description:
        "Send a keystroke (enter, shift-tab, primary-s, ...) through key bindings and focused input. " <>
          @action_result,
      args: %{
        "key" => %{
          "type" => "string",
          "description" => "Keystroke such as \"enter\" or \"primary-s\"."
        },
        "target" => Map.put(@target, "description", "Element to focus before pressing."),
        "modifiers" => @modifiers_schema,
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["key"]
    },
    %{
      name: "type",
      description:
        "Type text character by character into the focused input (or into target). " <>
          @action_result,
      args: %{
        "text" => %{"type" => "string"},
        "into" => Map.put(@target, "description", "Click this target to focus it before typing."),
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["text"]
    },
    %{
      name: "fill",
      description:
        "Focus an editable input, select all, type text, and verify the input shows it (masked inputs redact text). " <>
          @action_result,
      args: %{
        "target" => @target,
        "text" => %{"type" => "string"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "text"]
    },
    %{
      name: "clear",
      description: "Empty an editable input (fill with \"\"). " <> @action_result,
      args: %{
        "target" => @target,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "check",
      description: "Ensure a checkbox or switch is checked. " <> @action_result,
      args: %{
        "target" => @target,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "uncheck",
      description: "Ensure a checkbox or switch is unchecked. " <> @action_result,
      args: %{
        "target" => @target,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "select_option",
      description:
        "Choose an option by label or value on a select, combobox, tabs, or radio group. " <>
          @action_result,
      args: %{
        "target" => @target,
        "option" => %{"type" => "string", "description" => "Option label or value."},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "option"]
    },
    %{
      name: "focus",
      description: "Move keyboard focus to target. " <> @action_result,
      args: %{
        "target" => @target,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "blur",
      description: "Clear keyboard focus from the window. " <> @action_result,
      args: %{"window" => @window}
    },
    %{
      name: "logs",
      description:
        "Recent Logger messages buffered since inspection started, oldest first, each with seq, time, level, message, module, function, and line.",
      args: %{
        "since" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" => "Return only entries with seq greater than this value (default 0)."
        },
        "level" => %{
          "type" => "string",
          "enum" => ~w(debug info notice warning error critical alert emergency),
          "description" => "Minimum log level (default \"debug\")."
        }
      }
    },
    %{
      name: "capabilities",
      description: "What this running application's display and inspector support.",
      args: %{}
    },
    %{
      name: "specs",
      description: "Every command the endpoint serves with a JSON Schema of its arguments.",
      args: %{}
    },
    %{
      name: "record_start",
      description:
        "Start recording acting and checking commands from any client of this endpoint into a flow (only one recording at a time, bounded to 1,000 steps).",
      args: %{
        "name" => %{
          "type" => "string",
          "description" => "Flow name (default \"recorded\")."
        }
      }
    },
    %{
      name: "record_stop",
      description:
        "Stop the active recording and return the recorded flow (with masked inputs stored as secret placeholders). When path is given, also write the flow JSON there.",
      args: %{
        "path" => %{
          "type" => "string",
          "description" => "Optional file path to write the recorded flow JSON to."
        }
      }
    },
    %{
      name: "run_flow",
      description:
        "Replay a flow's steps in order, stopping at the first failure and checking runtime health and logged errors. Steps are not recorded. Masked placeholders read GPUI_SECRET_<ID> from the app's environment.",
      args: %{
        "name" => %{
          "type" => "string",
          "description" => "Flow name for the report (default \"flow\")."
        },
        "steps" => %{
          "type" => "array",
          "description" => "Non-empty list of {\"cmd\": ..., \"args\": {...}} steps to replay."
        },
        "step_timeout" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "Maximum milliseconds per step (default 60000)."
        },
        "health" => %{
          "type" => "boolean",
          "description" =>
            "Check runtime health and logged errors around the flow (default true)."
        }
      },
      required: ["steps"]
    }
  ]

  @commands Enum.map(@specs, & &1.name)
  @spec_by_name Map.new(@specs, &{&1.name, &1})

  @doc false
  @spec spec_for(String.t()) :: map() | nil
  def spec_for(cmd) when is_binary(cmd), do: Map.get(@spec_by_name, cmd)
  def spec_for(_other), do: nil

  @doc "Starts an endpoint for `runtime` when inspection is turned on; otherwise nothing."
  @spec maybe_start(pid(), module()) :: :ok
  def maybe_start(runtime, app) do
    if enabled?() do
      case GenServer.start(__MODULE__, runtime: runtime, app: app) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("GPUI inspector not started: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc "Starts an inspector endpoint linked to the caller (for tests or explicit embedding)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Whether `GPUI_INSPECT=1` or `config :gpui, inspect: true` turns inspection on."
  @spec enabled?() :: boolean()
  def enabled?,
    do:
      System.get_env("GPUI_INSPECT") == "1" or Application.get_env(:gpui, :inspect, false) == true

  @doc "Where discovery files are written by default."
  @spec directory() :: Path.t()
  def directory, do: Path.join(:filename.basedir(:user_cache, "gpui"), "inspect")

  @doc """
  Every command the endpoint serves: `name`, `description` (written for an agent), and
  `args` (a JSON Schema object for its arguments).
  """
  @spec specs() :: [%{name: String.t(), description: String.t(), args: map()}]
  def specs do
    for spec <- @specs do
      %{
        name: spec.name,
        description: spec.description,
        args: %{
          "type" => "object",
          "properties" => spec.args,
          "required" => Map.get(spec, :required, []),
          "additionalProperties" => false
        }
      }
    end
  end

  @doc "The command names the endpoint serves."
  @spec commands() :: [String.t()]
  def commands, do: @commands

  @impl GenServer
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)
    app = Keyword.fetch!(opts, :app)
    runtime_ref = Process.monitor(runtime)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    token_hash = :crypto.hash(:sha256, token)
    file = write_endpoint(port, token, app, Keyword.get(opts, :file))

    :ok = Log.attach(self())

    limits = %{
      max_line_bytes: Keyword.get(opts, :max_line_bytes, @max_line_bytes),
      max_connections: Keyword.get(opts, :max_connections, @max_connections),
      max_recorded_steps: Keyword.get(opts, :max_recorded_steps, @max_recorded_steps),
      auth_timeout_ms: Keyword.get(opts, :auth_timeout_ms, @auth_timeout_ms),
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, @idle_timeout_ms)
    }

    # Trap exits only after spawning helper ports in `write_endpoint/4`, so `terminate/2`
    # removes the discovery file on shutdown without reacting to completed port exits.
    Process.flag(:trap_exit, true)
    server = self()
    acceptor = spawn_link(fn -> accept(socket, server) end)

    {:ok,
     %{
       runtime: runtime,
       runtime_ref: runtime_ref,
       socket: socket,
       acceptor: acceptor,
       port: port,
       token_hash: token_hash,
       file: file,
       limits: limits,
       clients: MapSet.new(),
       recording: nil,
       flow: nil
     }}
  end

  @impl GenServer
  def handle_call({:accept_client, client}, _from, state) do
    if MapSet.size(state.clients) >= state.limits.max_connections do
      {:reply, :full, state}
    else
      %{runtime: runtime, token_hash: token_hash, limits: limits} = state
      server = self()
      pid = spawn(fn -> serve(server, client, runtime, token_hash, limits, false) end)
      ref = Process.monitor(pid)
      {:reply, {:ok, pid}, %{state | clients: MapSet.put(state.clients, ref)}}
    end
  end

  # One flow at a time: two would mix their input in the same windows.
  def handle_call(:flow_start, {pid, _tag}, %{flow: nil} = state),
    do: {:reply, :ok, %{state | flow: pid}}

  def handle_call(:flow_start, _from, state),
    do: {:reply, {:error, "a flow is already running"}, state}

  def handle_call(:flow_done, _from, state), do: {:reply, :ok, %{state | flow: nil}}

  def handle_call(:recording, _from, state),
    do: {:reply, state.recording && state.recording.id, state}

  def handle_call({:record_start, name}, _from, %{recording: nil} = state) do
    recording = %{
      id: make_ref(),
      name: name,
      steps: [],
      count: 0,
      limit: state.limits.max_recorded_steps,
      max_bytes: state.limits.max_line_bytes,
      dropped: 0
    }

    {:reply, {:ok, %{recording: true, name: name, limit: recording.limit}},
     %{state | recording: recording}}
  end

  def handle_call({:record_start, _name}, _from, state),
    do: {:reply, {:error, "a recording is already in progress"}, state}

  def handle_call({:record_step, id, step}, _from, %{recording: %{id: id} = rec} = state) do
    recording =
      if rec.count < rec.limit,
        do: %{rec | steps: [step | rec.steps], count: rec.count + 1},
        else: %{rec | dropped: rec.dropped + 1}

    {:reply, :ok, %{state | recording: recording}}
  end

  # The recording this step began under was stopped before it finished.
  def handle_call({:record_step, _id, _step}, _from, state), do: {:reply, :ok, state}

  def handle_call(:record_stop, _from, %{recording: nil} = state),
    do: {:reply, {:error, "no recording in progress"}, state}

  def handle_call(:record_stop, _from, %{recording: rec} = state) do
    flow = %{"name" => rec.name, "steps" => Enum.reverse(rec.steps)}
    {:reply, {:ok, flow, rec}, %{state | recording: nil}}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _runtime, _reason}, %{runtime_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, client, _reason}, state) do
    flow = if state.flow != client, do: state.flow
    {:noreply, %{state | clients: MapSet.delete(state.clients, ref), flow: flow}}
  end

  def handle_info({:EXIT, pid, _reason}, %{acceptor: pid} = state),
    do: {:stop, :normal, state}

  def handle_info({:EXIT, _other, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:stop, :normal, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = File.rm(state.file)
    :gen_tcp.close(state.socket)
    :ok
  end

  # `opts[:file]` or `GPUI_INSPECT_FILE` names the file directly; otherwise one per runtime
  # in `directory/0`. Created with owner-only permissions from birth on Unix and moved into
  # place atomically so readers never see partial JSON or broader permissions.
  defp write_endpoint(port, token, app, explicit_file) do
    file =
      case explicit_file || System.get_env("GPUI_INSPECT_FILE") do
        <<_, _::binary>> = path ->
          File.mkdir_p!(Path.dirname(path))
          path

        _default ->
          dir = directory()
          ensure_private_dir!(dir)
          Path.join(dir, "#{System.pid()}-#{System.unique_integer([:positive])}.json")
      end

    body =
      JSON.encode!(%{
        port: port,
        token: token,
        app: inspect(app),
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    write_private_file!(file, body)
    file
  end

  defp ensure_private_dir!(dir) do
    File.mkdir_p!(dir)

    case :os.type() do
      {:win32, _} ->
        :ok

      _unix ->
        %{uid: dir_uid} = File.stat!(dir)

        case current_uid() do
          {:ok, uid} when uid != dir_uid ->
            raise "refusing to use inspector directory #{dir}: owned by uid #{dir_uid}, expected #{uid}"

          _ok_or_unknown ->
            File.chmod!(dir, 0o700)
        end
    end
  end

  defp current_uid do
    with {out, 0} <- System.cmd("id", ["-u"], stderr_to_stdout: true),
         {uid, ""} <- out |> String.trim() |> Integer.parse() do
      {:ok, uid}
    else
      _error -> :error
    end
  end

  defp write_private_file!(file, body) do
    tmp =
      Path.join(
        Path.dirname(file),
        ".#{Path.basename(file)}.#{Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)}.tmp"
      )

    try do
      create_owner_only_file!(tmp)
      File.write!(tmp, body)
      File.rename!(tmp, file)
    after
      _ = File.rm(tmp)
    end
  end

  # On Unix, `umask 077` + `set -C` (`O_CREAT | O_EXCL`) creates the inode with mode 0600
  # from birth without mutating the BEAM process's umask or passing secrets in argv.
  # On Windows, `%LOCALAPPDATA%` inherits a per-user NTFS ACL.
  defp create_owner_only_file!(path) do
    case :os.type() do
      {:win32, _} ->
        :ok

      _unix ->
        case System.cmd("sh", ["-c", ~S(umask 077 && set -C && : > "$1"), "--", path],
               stderr_to_stdout: true
             ) do
          {_out, 0} -> :ok
          {out, status} -> raise "could not create #{path} (exit #{status}): #{out}"
        end
    end
  end

  defp accept(socket, server) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        case GenServer.call(server, {:accept_client, client}) do
          {:ok, pid} ->
            case :gen_tcp.controlling_process(client, pid) do
              :ok -> send(pid, :ready)
              {:error, _reason} -> :gen_tcp.close(client)
            end

          :full ->
            _ =
              :gen_tcp.send(client, [
                JSON.encode!(%{ok: false, error: "too many connections"}),
                "\n"
              ])

            :gen_tcp.close(client)
        end

        accept(socket, server)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept(socket, server)
    end
  end

  defp serve(server, client, runtime, token_hash, limits, authenticated?) do
    unless authenticated? do
      receive do
        :ready -> :ok
      after
        limits.auth_timeout_ms ->
          :gen_tcp.close(client)
          exit(:normal)
      end
    end

    timeout = if authenticated?, do: limits.idle_timeout_ms, else: limits.auth_timeout_ms
    deadline = System.monotonic_time(:millisecond) + timeout

    case recv_line(client, [], 0, deadline, limits.max_line_bytes) do
      {:ok, line} ->
        case handle_line(server, line, runtime, token_hash, authenticated?) do
          {:ok, reply} ->
            _ = :gen_tcp.send(client, [JSON.encode!(reply), "\n"])
            serve(server, client, runtime, token_hash, limits, true)

          {:close, reply} ->
            _ = :gen_tcp.send(client, [JSON.encode!(reply), "\n"])
            :gen_tcp.close(client)
        end

      {:error, :too_large} ->
        _ = :gen_tcp.send(client, [JSON.encode!(%{ok: false, error: "request too large"}), "\n"])
        :gen_tcp.close(client)

      {:error, _closed_or_timeout} ->
        :gen_tcp.close(client)
    end
  end

  defp recv_line(client, acc, size, deadline, max_bytes) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(client, 0, remaining) do
      {:ok, chunk} ->
        next_size = size + byte_size(chunk)

        cond do
          next_size > max_bytes ->
            {:error, :too_large}

          String.ends_with?(chunk, "\n") ->
            {:ok, IO.iodata_to_binary([acc, chunk])}

          true ->
            recv_line(client, [acc, chunk], next_size, deadline, max_bytes)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The token is verified in constant time before inspecting `cmd` or `args`.
  defp handle_line(server, line, runtime, token_hash, authenticated?) do
    case JSON.decode(line) do
      {:ok, %{} = request} ->
        if valid_token?(request["token"], token_hash) do
          {:ok, run_request(server, runtime, request)}
        else
          {:close, %{ok: false, error: "unauthorized"}}
        end

      _not_an_object ->
        reply = %{ok: false, error: "the request is not a JSON object"}
        if authenticated?, do: {:ok, reply}, else: {:close, reply}
    end
  end

  defp valid_token?(provided, token_hash) when is_binary(provided),
    do: :crypto.hash_equals(:crypto.hash(:sha256, provided), token_hash)

  defp valid_token?(_other, _token_hash), do: false

  defp run_request(server, runtime, request) do
    cmd = request["cmd"]
    args = request["args"]
    result = execute_request(server, runtime, cmd, args)
    %{ok: true, result: reply(cmd, result)}
  catch
    # Any failure is returned to the client without crashing the runtime or server.
    kind, reason -> %{ok: false, error: error_message(kind, reason, __STACKTRACE__)}
  end

  defp execute_request(server, runtime, cmd, raw_args) do
    spec = fetch_spec!(cmd)
    args = normalize_args!(raw_args)
    validate_args!(cmd, spec, args)

    case cmd do
      "record_start" ->
        start_recording!(server, args)

      "record_stop" ->
        stop_recording!(server, args)

      "run_flow" ->
        run_only_flow!(server, runtime, args)

      _other ->
        run_and_record(server, runtime, cmd, args)
    end
  end

  defp run_and_record(server, runtime, cmd, args) do
    recording = if Flow.recordable?(cmd), do: GenServer.call(server, :recording)
    pre_masking = if recording, do: check_secret_masking(runtime, cmd, args), else: :plain
    result = dispatch(runtime, cmd, args)

    if recording do
      recorded_args = recorded_step_args(cmd, args, pre_masking, result)
      GenServer.call(server, {:record_step, recording, %{"cmd" => cmd, "args" => recorded_args}})
    end

    result
  end

  defp check_secret_masking(runtime, cmd, args) do
    if Flow.secret_capable?(cmd, args) do
      target = Flow.secret_target(cmd, args)
      Inspector.recording_masking(runtime, target, opts(args, [:window]))
    else
      :plain
    end
  end

  defp recorded_step_args(cmd, args, pre_masking, result) do
    masked_result? = is_map(result) and result[:masked] == true

    if Flow.secret_capable?(cmd, args) and (pre_masking != :plain or masked_result?) do
      id =
        case pre_masking do
          {:masked, element_id} -> element_id
          _unknown_or_plain -> nil
        end

      key = Flow.secret_key(id, Flow.secret_target(cmd, args))
      Flow.redact_step_args(cmd, args, key)
    else
      args
    end
  end

  defp start_recording!(server, args) do
    name =
      case Map.get(args, "name", "recorded") do
        <<_, _::binary>> = value -> value
        other -> raise ArgumentError, "name must be a non-empty string; got #{inspect(other)}"
      end

    case GenServer.call(server, {:record_start, name}) do
      {:ok, info} -> info
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp stop_recording!(server, args) do
    path =
      case Map.get(args, "path") do
        nil -> nil
        <<_, _::binary>> = value -> Path.expand(value)
        other -> raise ArgumentError, "path must be a non-empty string; got #{inspect(other)}"
      end

    case GenServer.call(server, :record_stop) do
      {:ok, flow, rec} ->
        if path, do: Flow.write!(path, flow)
        warnings = recording_warnings(flow["steps"], rec)

        %{name: flow["name"], steps: flow["steps"], count: rec.count}
        |> then(&if(path, do: Map.put(&1, :path, path), else: &1))
        |> then(&if(rec.dropped > 0, do: Map.put(&1, :truncated, true), else: &1))
        |> then(&if(warnings != [], do: Map.put(&1, :warnings, warnings), else: &1))

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  defp recording_warnings(steps, rec) do
    limit_warning =
      if rec.dropped > 0 do
        [
          "recording reached the #{rec.limit}-step limit; #{rec.dropped} later step(s) were not recorded"
        ]
      else
        []
      end

    limit_warning ++ size_warning(steps, rec) ++ Flow.recording_warnings(steps)
  end

  # `run_flow` sends the steps in one request, with the token and the flow's name.
  defp size_warning(steps, rec) do
    size = byte_size(JSON.encode!(steps)) + byte_size(rec.name) + 1_024

    if size > rec.max_bytes,
      do: ["the flow is too long to replay in one run_flow; split it into shorter flows"],
      else: []
  end

  defp run_only_flow!(server, runtime, args) do
    case GenServer.call(server, :flow_start) do
      :ok ->
        try do
          run_flow!(runtime, args)
        after
          GenServer.call(server, :flow_done)
        end

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  defp run_flow!(runtime, args) do
    name = Map.get(args, "name", "flow")
    flow_input = %{"name" => name, "steps" => args["steps"]}

    flow =
      case Flow.parse(flow_input, "flow") do
        {:ok, parsed} -> parsed
        {:error, message} -> raise ArgumentError, message
      end

    step_timeout =
      case Map.get(args, "step_timeout") do
        nil ->
          @flow_step_timeout_ms

        ms when is_integer(ms) and ms > 0 ->
          ms

        other ->
          raise ArgumentError, "step_timeout must be a positive integer; got #{inspect(other)}"
      end

    health? =
      case Map.get(args, "health", true) do
        flag when is_boolean(flag) -> flag
        other -> raise ArgumentError, "health must be a boolean; got #{inspect(other)}"
      end

    Flow.run(runtime, flow, step_timeout: step_timeout, health: health?)
  end

  @doc false
  @spec run(GenServer.server(), term(), term()) :: term()
  def run(runtime, cmd, args \\ %{}) do
    spec = fetch_spec!(cmd)
    args = normalize_args!(args)
    validate_args!(cmd, spec, args)
    dispatch(runtime, cmd, args)
  end

  defp fetch_spec!(cmd) when is_binary(cmd) do
    case Map.fetch(@spec_by_name, cmd) do
      {:ok, spec} ->
        spec

      :error ->
        raise ArgumentError,
              "unknown command #{inspect(cmd)}; call specs to list available commands"
    end
  end

  defp fetch_spec!(cmd),
    do: raise(ArgumentError, "cmd must be a string; got #{inspect(cmd)}")

  defp normalize_args!(nil), do: %{}
  defp normalize_args!(%{} = args), do: args

  defp normalize_args!(other),
    do: raise(ArgumentError, "args must be a JSON object; got #{inspect(other)}")

  defp validate_args!(cmd, spec, args) do
    allowed = spec.args

    for {key, _value} <- args do
      unless is_binary(key) and Map.has_key?(allowed, key) do
        names = allowed |> Map.keys() |> Enum.sort() |> Enum.join(", ")
        allowed_note = if names == "", do: "none", else: names

        raise ArgumentError,
              "unknown argument #{inspect(key)} for #{cmd}; allowed: #{allowed_note}"
      end
    end

    for key <- Map.get(spec, :required, []) do
      case Map.fetch(args, key) do
        {:ok, value} when not is_nil(value) -> :ok
        _missing -> raise ArgumentError, "#{key} is required for #{cmd}"
      end
    end

    :ok
  end

  @simple_target_actions %{
    "click" =>
      {:click, [:at, :button, :modifiers, :click_count, :option, :timeout, :force, :window]},
    "dblclick" => {:dblclick, [:at, :button, :modifiers, :timeout, :force, :window]},
    "hover" => {:hover, [:at, :timeout, :force, :window]},
    "move" => {:move, [:at, :window]},
    "down" => {:down, [:at, :button, :modifiers, :click_count, :window]},
    "up" => {:up, [:at, :button, :modifiers, :click_count, :window]},
    "scroll_to" => {:scroll_to, [:timeout, :window]},
    "clear" => {:clear, [:timeout, :force, :window]},
    "check" => {:check, [:timeout, :force, :window]},
    "uncheck" => {:uncheck, [:timeout, :force, :window]},
    "focus" => {:focus, [:timeout, :force, :window]}
  }

  defp dispatch(runtime, "windows", _args), do: Inspector.windows(runtime)

  defp dispatch(runtime, "aria_snapshot", args),
    do: Inspector.aria_snapshot(runtime, opts(args, [:within, :format, :window]))

  defp dispatch(runtime, "find", args),
    do: Inspector.find(runtime, args["query"], opts(args, [:window]))

  defp dispatch(runtime, "layout", args),
    do: Inspector.layout(runtime, opts(args, [:window]))

  defp dispatch(runtime, "tree", args),
    do: Inspector.tree(runtime, opts(args, [:all, :window]))

  defp dispatch(runtime, "at", %{"x" => x, "y" => y} = args) when is_number(x) and is_number(y),
    do: Inspector.at(runtime, {x, y}, opts(args, [:window]))

  defp dispatch(_runtime, "at", _args),
    do: raise(ArgumentError, "at requires numeric x and y")

  defp dispatch(runtime, "assigns", args),
    do: Inspector.assigns(runtime, opts(args, [:window]))

  defp dispatch(runtime, "events", args) do
    case Map.get(args, "limit", 50) do
      limit when is_integer(limit) and limit > 0 -> Inspector.events(runtime, limit)
      other -> raise ArgumentError, "limit must be a positive integer; got #{inspect(other)}"
    end
  end

  defp dispatch(runtime, "screenshot", args) do
    case Inspector.screenshot(runtime, args["path"], opts(args, [:target, :window])) do
      %{png: png} = shot -> %{shot | png: Base.encode64(png)}
      written -> written
    end
  end

  defp dispatch(runtime, "wait_for", args),
    do: Inspector.wait_for(runtime, args["query"], opts(args, [:gone, :timeout, :window]))

  defp dispatch(runtime, "expect", args) do
    assertion = Map.drop(args, ~w(target timeout window))
    Inspector.expect(runtime, args["target"], assertion, opts(args, [:timeout, :window]))
  end

  defp dispatch(runtime, "drag", args) do
    Inspector.drag(
      runtime,
      args["from"],
      args["to"],
      opts(args, [:from_at, :to_at, :steps, :timeout, :force, :window])
    )
  end

  defp dispatch(runtime, "scroll", %{"dy" => dy} = args) when is_number(dy) do
    dx = Map.get(args, "dx", 0)
    unless is_number(dx), do: raise(ArgumentError, "dx must be a number; got #{inspect(dx)}")

    Inspector.scroll(
      runtime,
      args["target"],
      {dx, dy},
      opts(args, [:modifiers, :timeout, :force, :window])
    )
  end

  defp dispatch(_runtime, "scroll", _args),
    do: raise(ArgumentError, "scroll requires numeric dy")

  defp dispatch(runtime, "press", %{"key" => key} = args) when is_binary(key),
    do: Inspector.press(runtime, key, opts(args, [:target, :modifiers, :timeout, :window]))

  defp dispatch(_runtime, "press", _args),
    do: raise(ArgumentError, "press requires string key")

  defp dispatch(runtime, "type", %{"text" => text} = args) when is_binary(text),
    do: Inspector.type(runtime, text, opts(args, [:into, :timeout, :window]))

  defp dispatch(_runtime, "type", _args),
    do: raise(ArgumentError, "type requires string text")

  defp dispatch(runtime, "fill", %{"text" => text} = args) when is_binary(text),
    do: Inspector.fill(runtime, args["target"], text, opts(args, [:timeout, :force, :window]))

  defp dispatch(_runtime, "fill", _args),
    do: raise(ArgumentError, "fill requires string text")

  defp dispatch(runtime, "select_option", %{"option" => option} = args) when is_binary(option) do
    Inspector.select_option(
      runtime,
      args["target"],
      option,
      opts(args, [:timeout, :force, :window])
    )
  end

  defp dispatch(_runtime, "select_option", _args),
    do: raise(ArgumentError, "select_option requires string option")

  defp dispatch(runtime, "blur", args),
    do: Inspector.blur(runtime, opts(args, [:window]))

  defp dispatch(_runtime, "logs", args) do
    since =
      case Map.get(args, "since", 0) do
        n when is_integer(n) and n >= 0 ->
          n

        other ->
          raise ArgumentError, "since must be a non-negative integer; got #{inspect(other)}"
      end

    level_name = Map.get(args, "level", "debug")

    level =
      case Map.fetch(@log_levels, level_name) do
        {:ok, atom} ->
          atom

        :error ->
          raise ArgumentError,
                "unknown log level #{inspect(level_name)}; use one of debug, info, notice, warning, error, critical, alert, emergency"
      end

    Log.since(since, level)
  end

  defp dispatch(runtime, "capabilities", _args), do: capabilities(runtime)
  defp dispatch(_runtime, "specs", _args), do: specs()
  defp dispatch(runtime, "run_flow", args), do: run_flow!(runtime, args)

  defp dispatch(_runtime, cmd, _args) when cmd in ~w(record_start record_stop),
    do: raise(ArgumentError, "#{cmd} requires a running GPUI.Inspector.Server endpoint")

  defp dispatch(runtime, cmd, args) do
    {fun, opt_keys} = Map.fetch!(@simple_target_actions, cmd)
    apply(Inspector, fun, [runtime, args["target"], opts(args, opt_keys)])
  end

  defp capabilities(runtime) do
    info = GPUI.Runtime.info(runtime)
    module = info.display
    Code.ensure_loaded(module)

    %{
      commands: @commands,
      layout: function_exported?(module, :inspect_layout, 2),
      input: function_exported?(module, :inject_input, 3),
      headless: Map.get(info, :headless?, false),
      os: :os.type() |> Tuple.to_list() |> Enum.map_join("/", &to_string/1)
    }
  end

  defp opts(args, keys) do
    for key <- keys, value = args[Atom.to_string(key)], value != nil, do: {key, value}
  end

  @doc false
  def error_message(:error, reason, stacktrace),
    do: Exception.message(Exception.normalize(:error, reason, stacktrace))

  # Never inspect call arguments on an exit: a `GenServer.call` timeout while typing into
  # a masked input carries the keystroke in its `{mod, fun, args}` MFA tuple.
  def error_message(:exit, {reason, {_mod, _fun, _args}}, _stacktrace) when is_atom(reason),
    do: "the application didn't answer: #{inspect(reason)}"

  def error_message(:exit, reason, _stacktrace) when is_atom(reason),
    do: "the application didn't answer: #{inspect(reason)}"

  def error_message(:exit, _reason, _stacktrace),
    do: "the application didn't answer"

  def error_message(:throw, value, _stacktrace), do: "uncaught throw: #{inspect(value)}"

  # A screenshot's base64 PNG, an aria_snapshot outline, and a recorded flow travel whole.
  defp reply("screenshot", %{png: png} = shot),
    do: shot |> Map.delete(:png) |> jsonable() |> Map.put(:png, png)

  defp reply("aria_snapshot", %{snapshot: snapshot}), do: %{snapshot: snapshot}
  defp reply("record_stop", flow), do: flow
  defp reply(_cmd, result), do: jsonable(result)

  @calendar_types [DateTime, NaiveDateTime, Date, Time]

  @doc false
  def jsonable(%MapSet{} = set), do: Enum.map(set, &jsonable/1)
  def jsonable(%type{} = value) when type in @calendar_types, do: type.to_iso8601(value)
  def jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()

  def jsonable(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {json_key(k), jsonable(v)} end)

  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()

  def jsonable(value)
      when is_pid(value) or is_reference(value) or is_function(value) or is_port(value),
      do: inspect(value)

  def jsonable(text) when is_binary(text) do
    if String.valid?(text) and byte_size(text) <= 4_096,
      do: text,
      else: "<#{byte_size(text)} bytes>"
  end

  def jsonable(value), do: value

  defp json_key(k) when is_atom(k) or is_binary(k) or is_number(k), do: k
  defp json_key(k), do: inspect(k)
end
