defmodule GPUI.DevServer.Launcher.WindowsElixir do
  @moduledoc false
  # Starts `elixir` and `mix` on Windows without their batch files. Windows runs a batch
  # file through cmd.exe, and elixir.bat hands its arguments to cmd.exe's parser again
  # (in `if` blocks), so quotes and parentheses break them: `mix run -e "IO.puts(:hi)"`
  # fails with "... was unexpected at this time". Both batch files only start erl.exe;
  # the launcher starts it itself, with the arguments elixir.bat would give it.

  # elixir.bat's options before the script that it turns into erl.exe arguments: the
  # flag and how many values follow.
  @erl_options %{
    "--boot" => {["-boot"], 1},
    "--boot-var" => {["-boot_var"], 2},
    "--cookie" => {["-setcookie"], 1},
    "--hidden" => {["-hidden"], 0},
    "--erl-config" => {["-config"], 1},
    "--logger-otp-reports" => {["-logger", "handle_otp_reports"], 1},
    "--logger-sasl-reports" => {["-logger", "handle_sasl_reports"], 1},
    "--name" => {["-name"], 1},
    "--sname" => {["-sname"], 1},
    "--vm-args" => {["-args_file"], 1}
  }

  # Options before the script that only Elixir reads, and how many values follow.
  @elixir_options %{
    "-e" => 1,
    "--eval" => 1,
    "--rpc-eval" => 2,
    "-r" => 1,
    "-pr" => 1,
    "-pa" => 1,
    "-pz" => 1,
    "-v" => 0,
    "--version" => 0,
    "--no-halt" => 0,
    "--color" => 0,
    "--no-color" => 0,
    "--remsh" => 1,
    "--dot-iex" => 1,
    "--dbg" => 1,
    "+elixirc" => 0
  }

  @doc """
  erl.exe and its arguments for the batch file `executable` (`elixir.bat` or `mix.bat`
  in an Elixir installation) with `args`, or `nil` for any other program. `env` is the
  launched process's extra environment: its `ELIXIR_ERL_OPTIONS` wins over the server's.
  """
  @spec command(Path.t(), [String.t()], %{String.t() => String.t() | nil}) ::
          {Path.t(), [String.t()]} | nil
  def command(executable, args, env) do
    bin = Path.dirname(executable)
    lib = Path.expand("../lib", bin)

    script =
      case executable |> Path.basename() |> String.downcase() do
        "elixir.bat" -> []
        "mix.bat" -> [Path.join(bin, "mix")]
        _other -> nil
      end

    with script when is_list(script) <- script,
         true <- File.dir?(Path.join(lib, "elixir/ebin")),
         erl when is_binary(erl) <- System.find_executable("erl") do
      {erl, erl_args(lib, script ++ args, erl_options(env))}
    else
      _not_elixir -> nil
    end
  end

  @doc """
  The arguments elixir.bat passes to erl.exe for `args` (everything after `elixir`), with
  Elixir's library directory `lib` and the `ELIXIR_ERL_OPTIONS` switches `erl_options`.
  """
  @spec erl_args(Path.t(), [String.t()], [String.t()]) :: [String.t()]
  def erl_args(lib, args, erl_options) do
    {erl, switches, iex?} = options(args, [], [], false)
    start = if iex?, do: [], else: ["-s", "elixir", "start_cli"]

    erl_options ++
      erl ++
      ["-noshell", "-elixir_root", lib, "-pa", Path.join(lib, "elixir/ebin")] ++
      start ++ switches ++ ["-extra" | args]
  end

  # Reads options up to the first argument that isn't one (the script, or nothing left).
  defp options(["+iex" | rest], erl, switches, _iex?), do: options(rest, erl, switches, true)

  defp options(["--erl", more | rest], erl, switches, iex?),
    do: options(rest, erl, switches ++ split(more), iex?)

  defp options([option | rest], erl, switches, iex?) when is_map_key(@erl_options, option) do
    {flag, count} = @erl_options[option]
    {values, rest} = Enum.split(rest, count)
    options(rest, erl ++ flag ++ values, switches, iex?)
  end

  defp options([option | rest], erl, switches, iex?) when is_map_key(@elixir_options, option),
    do: options(Enum.drop(rest, @elixir_options[option]), erl, switches, iex?)

  defp options(_script_or_none, erl, switches, iex?), do: {erl, switches, iex?}

  defp erl_options(env) do
    case Map.fetch(env, "ELIXIR_ERL_OPTIONS") do
      {:ok, options} -> options
      :error -> System.get_env("ELIXIR_ERL_OPTIONS")
    end
    |> Kernel.||("")
    |> split()
  end

  @doc """
  Splits `text` into arguments as erl.exe reads the command line elixir.bat pastes it
  into (the Microsoft C runtime's rules): blanks separate, `"` quotes (`""` inside quotes
  is a `"`), and `\\` escapes only before `"`. `'` is an ordinary character.
  """
  @spec split(String.t()) :: [String.t()]
  def split(text), do: split(text, [], nil, false)

  # `current` is the argument being read, nil before one starts.
  defp split(<<blank, rest::binary>>, args, current, false) when blank in [?\s, ?\t],
    do: split(rest, push(args, current), nil, false)

  defp split(<<?\\, _::binary>> = text, args, current, quoted?) do
    {count, rest} = backslashes(text, 0)
    current = current || ""

    case rest do
      # 2n+1 backslashes and a quote: n backslashes and a literal quote.
      <<?", rest::binary>> when rem(count, 2) == 1 ->
        split(rest, args, current <> String.duplicate("\\", div(count, 2)) <> "\"", quoted?)

      # 2n backslashes and a quote: n backslashes; the quote quotes.
      <<?", _::binary>> ->
        split(rest, args, current <> String.duplicate("\\", div(count, 2)), quoted?)

      _no_quote ->
        split(rest, args, current <> String.duplicate("\\", count), quoted?)
    end
  end

  defp split(<<?", ?", rest::binary>>, args, current, true),
    do: split(rest, args, current <> "\"", true)

  defp split(<<?", rest::binary>>, args, current, quoted?),
    do: split(rest, args, current || "", not quoted?)

  defp split(<<byte, rest::binary>>, args, current, quoted?),
    do: split(rest, args, (current || "") <> <<byte>>, quoted?)

  defp split("", args, current, _quoted?), do: Enum.reverse(push(args, current))

  defp push(args, nil), do: args
  defp push(args, current), do: [current | args]

  defp backslashes(<<?\\, rest::binary>>, count), do: backslashes(rest, count + 1)
  defp backslashes(rest, count), do: {count, rest}
end
