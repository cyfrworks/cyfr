# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ReagentFeatures do
  @moduledoc """
  The WebAssembly features a reagent may not use, and the check that
  refuses one that does. Every reagent is validated with them turned
  off before it is stored as runnable (`Prima.Wasm.validate/1`, which
  the registry's publish and registration and both builders call), by
  the pinned `wasm-tools` (`scripts/wasm-tools.sh`), and again when the
  runner compiles one (`apps/locus/runner`, its `engine` module): its
  engine is configured with every refused feature off, so its compile
  refuses a reagent that uses one, and only then does the runner
  validate the reagent as `check/1` does, to name that refusal in
  this module's sentence. `wasm-tools`' wasmparser is the engine's own
  release (0.263, which Wasmtime 51.0.0 and wasm-tools 1.263.0 both
  use), so both decode the async canonical options and builtins alike,
  and `tests/fixtures/reagent_features.json` holds the two to the
  same answers. The refusal at compile is what holds a reagent stored
  before an admission check existed: no stored row runs a refused
  feature.

  ## Admission policy

  Wasmtime 51.0.0's defaults turn on `gc`, `gc-types`, `exceptions`,
  `cm-async` and `threads`. The runner builds its engine with Wasmtime's
  `component-model-async` feature and names every switch: base async on,
  its extensions off, and GC, threads, the component model's error
  context and memory64 off. Each refused feature is off there, or a
  variant of one that is or built on one, so refusing them here keeps the
  validator's answer and the engine's the same. The advisories these refusals once answered
  (GHSA-32h6-97mm-8q3c, GHSA-cfhf-m2cr-62wj, GHSA-hw8m-q44c-ggrf) are
  fixed in that Wasmtime; what holds each refusal now is its own merit:

    * GC (`gc`, `gc-types`) and exception handling (`exceptions`,
      `legacy-exceptions`): Wasmtime allocates their objects in a GC
      heap apart from linear memory, and the store's limiter bounds that
      heap's growth by its per-memory size on its own, so a run could
      hold a second allowance beside the linear memory that the
      runner's store bounds.
    * The component model's async extensions (`cm-async-stackful`,
      `cm-more-async-builtins`, `cm-error-context`, `cm-threading`), each
      built on the base async a reagent's interfaces use, `cm-async`,
      which is admitted: no reagent needs them, they would give untrusted
      code a surface beside that base, and the engine builds none of
      them.
    * Threads (`threads`: atomic instructions and shared memories): a
      run is one guest on one thread, which the runner gives no second
      thread, and an atomic wait on a shared memory parks the thread it
      runs on where the run's budget, an epoch deadline, cannot end it,
      which is what the runner exists to prevent.
    * 64-bit memories (`memory64`), the component model's map type and
      `implements` annotation (`cm-map`, `cm-implements`) and compact
      import sections (`compact-imports`): the validator's defaults admit
      them, and the engine turns memory64 off by name and leaves the
      others off, so refusing them here keeps the two answers the same.

  The list is every feature the pinned wasm-tools admits by default that
  the runner's engine does not turn on. It is checked again whenever
  either is bumped.

  Wide arithmetic (`wide-arithmetic`: `i64.add128`, `i64.sub128`,
  `i64.mul_wide_s`, `i64.mul_wide_u`) is admitted. The engine turns it on
  by default since Wasmtime 49. It is integer arithmetic on values the
  guest already holds and grants no host capability;
  `tests/fixtures/reagent_features.json` names a guest that uses it,
  which both checks admit. A default a later engine turns on is decided
  the same way: admitted here by name, with a guest that uses it, or
  refused.

  ## The validator

  `install!/0` reads the validator's absolute path (`config :prima,
  :wasm_tools`), never a PATH lookup, and refuses a path that is not an
  executable file; each application that admits or compiles reagents
  installs it as it starts. `check/1` hands it the reagent on its
  standard input, through `/bin/sh` and `head -c` of exactly the
  reagent's size, so it reads to an end and nothing of the reagent
  is written anywhere: the validator runs with an empty environment
  (`sh` and `head` named by absolute path) and a deadline at which its
  whole process group is killed. A process of its own, trapping exits,
  owns each run, so a port that fails ends the check and never its
  caller. Nothing the validator prints reaches a refusal or a log line:
  it can quote the reagent's own names. The check fails closed: a
  validator not installed, not started, killed at its deadline or ending
  other than valid or invalid refuses the reagent. Runs are bounded by
  their callers: at most one per publish, registration or build, none for
  bytes the validator has already passed (below), and one per compile
  the runtime's cache misses.

  ## Passes remembered

  A pass, `check/1`'s `:ok` or `wit/1`'s decoded answer, is remembered,
  and the same question of the same input is answered from memory rather
  than run again. It is keyed by the input's SHA-256 (a folder's by that
  of its files as given) and by the validator's file as it stands: its
  device, inode, size and modification and change times, so a validator
  replaced (the pinned installer renames a new one into place) or
  rewritten is another one, and asks again. A refusal and a missing answer
  are never remembered. The one change the key cannot see is a validator
  rewritten in place at the same size within the second of its earlier
  write: the file system's times are read to the second.

  What is remembered is the installation's: `install!/0` makes a table of
  its own and deletes the one before it, and the table ends with the
  process that called `install!/0`, an application's start; every call
  after that runs the validator. It holds at most 32 MiB of answers,
  counted in their external size: a pass that would bring it past that
  empties it first.

  ## A reagent's WIT

  `wit/1` runs the same validator, under the same isolation, deadline and
  empty environment, as `wasm-tools component wit --json`: of a
  reagent's bytes on its standard input, or of a WIT folder written for
  the run alone to a private temporary folder and removed after it. Its
  decoded answer is what `Prima.JsonForm.functions/2` compares
  (registration, `Compendium.Registry`). Its standard output is read up
  to `wit_max_bytes/0`; its standard error goes nowhere. Anything the
  validator does not read, a folder file whose path is not `wit_path?/1`
  or is named twice, and an answer past its bound or not a JSON object
  are `:wit_invalid`; no validator, or no answer by the
  deadline, is `:reagent_validator_unavailable`.
  """

  require Logger

  # wasmparser's names, as the pinned wasm-tools spells them, by the
  # family a refusal's log line names.
  @families [
    async: ~w(cm-async-stackful cm-more-async-builtins cm-error-context cm-threading),
    gc: ~w(gc gc-types),
    exceptions: ~w(exceptions legacy-exceptions),
    threads: ~w(threads),
    memory64: ~w(memory64),
    component: ~w(cm-map cm-implements),
    compact_imports: ~w(compact-imports)
  ]

  @refused Enum.flat_map(@families, &elem(&1, 1))

  # How long one run may take before it is killed and the reagent
  # refused unchecked.
  @timeout_ms 10_000

  # The most of `component wit --json`'s answer a run reads.
  @wit_max_bytes 16 * 1_048_576

  @key {__MODULE__, :validator}

  # The most memory the remembered passes hold before the next pass
  # empties them ("Passes remembered" above).
  @remembered_max_bytes 32 * 1_048_576

  @typedoc "Why a reagent was refused, as `Prima.Refusal` classifies it."
  @type refusal ::
          {:reagent_feature_refused, String.t()}
          | {:reagent_invalid, String.t()}
          | :reagent_validator_unavailable

  @typedoc "A WIT folder as unit files: each file's path segments under the folder, and its bytes."
  @type wit_folder :: {:folder, [{[String.t()], binary()}]}

  @doc "The features a reagent may not use, by wasmparser's names."
  @spec refused() :: [String.t()]
  def refused, do: @refused

  @doc """
  The refused features by family, the family a refusal's log line names:
  `refused/0` is their concatenation, in this order.
  """
  @spec families() :: [{atom(), [String.t()]}]
  def families, do: @families

  @doc """
  Check the configured validator and hold it for `check/1`. Raises when
  `config :prima, :wasm_tools` is unset or names no executable file by
  an absolute path.
  """
  @spec install!() :: :ok
  def install! do
    path = Application.fetch_env!(:prima, :wasm_tools)

    case executable(path) do
      :ok ->
        forget_passes(:persistent_term.get(@key, nil))
        passes = :ets.new(__MODULE__, [:public, :set, read_concurrency: true])
        :persistent_term.put(@key, {path, passes})

      {:error, why} ->
        raise ArgumentError,
              "config :prima, :wasm_tools #{why}; scripts/wasm-tools.sh install DIR " <>
                "installs the pinned wasm-tools"
    end
  end

  @doc "Whether `install!/0` would hold the configured validator, without installing it."
  @spec validator_available?() :: boolean()
  def validator_available?, do: executable(Application.get_env(:prima, :wasm_tools)) == :ok

  defp executable(path) when is_binary(path) do
    # arca:bypass-ok=D — the validator binary, an OS tool of the deployment.
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.stat(path),
         true <- Bitwise.band(mode, 0o111) != 0 do
      :ok
    else
      :relative -> {:error, "is not an absolute path"}
      :volumerelative -> {:error, "is not an absolute path"}
      _ -> {:error, "names no executable file (#{path})"}
    end
  end

  defp executable(_path), do: {:error, "is not a path"}

  @doc """
  `:ok` when the reagent uses none of the refused features and is
  valid WebAssembly; otherwise the refusal, naming the reagent by its
  digest. The feature a refusal was for is in the log line alone.
  """
  @spec check(binary()) :: :ok | {:error, refusal()}
  def check(bytes) when is_binary(bytes) do
    digest = Prima.Digest.sha256(bytes)

    case :persistent_term.get(@key, nil) do
      nil ->
        unavailable(digest, "no validator is installed")

      {validator, passes} ->
        remembered(passes, validator, {:check, digest}, fn ->
          isolated(fn -> classify(validator, bytes, digest) end, digest)
        end)
    end
  end

  @doc """
  `wasm-tools component wit --json` of a reagent's bytes or of a WIT
  folder, decoded (see "A reagent's WIT" above).
  """
  @spec wit(binary() | wit_folder()) ::
          {:ok, map()} | {:error, :wit_invalid | :reagent_validator_unavailable}
  def wit(input) when is_binary(input) or (is_tuple(input) and elem(input, 0) == :folder) do
    label = if is_binary(input), do: Prima.Digest.sha256(input), else: "a WIT folder"

    case :persistent_term.get(@key, nil) do
      nil ->
        unavailable(label, "no validator is installed")

      {validator, passes} ->
        remembered(passes, validator, {:wit, input_digest(input, label)}, fn ->
          isolated(fn -> describe(validator, input, label) end, label)
        end)
    end
  end

  defp input_digest(bytes, digest) when is_binary(bytes), do: digest

  defp input_digest(folder, _label),
    do: Prima.Digest.sha256(:erlang.term_to_binary(folder, [:deterministic]))

  # A pass the validator, as its file stands, already gave for `ask`, or
  # the run's answer, remembered when it passes. The table is read and
  # written from the caller: a table whose installer has ended is gone,
  # and every call then runs ("Passes remembered" above).
  defp remembered(passes, validator, ask, run) do
    case validator_file(validator) do
      nil ->
        run.()

      file ->
        key = {file, ask}

        case recall(passes, key) do
          {:ok, answer} ->
            answer

          :none ->
            answer = run.()
            if passed?(answer), do: remember(passes, key, answer)
            answer
        end
    end
  end

  defp passed?(:ok), do: true
  defp passed?({:ok, _decoded}), do: true
  defp passed?(_refused), do: false

  defp validator_file(validator) do
    # arca:bypass-ok=D — the validator binary, an OS tool of the deployment.
    case File.stat(validator, time: :posix) do
      {:ok, %File.Stat{} = stat} ->
        {stat.major_device, stat.inode, stat.size, stat.mtime, stat.ctime}

      {:error, _reason} ->
        nil
    end
  end

  defp recall(passes, key) do
    case :ets.lookup(passes, key) do
      [{^key, answer}] -> {:ok, answer}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  # The table counts what it holds, in external bytes, under `:bytes`: ETS
  # counts no binary held off its heap, and a WIT answer's long strings
  # are. A pass that brings the count past the bound empties it first.
  defp remember(passes, key, answer) do
    size = :erlang.external_size({key, answer})

    if :ets.update_counter(passes, :bytes, size, {:bytes, 0}) > @remembered_max_bytes do
      :ets.delete_all_objects(passes)
      :ets.insert(passes, {:bytes, size})
    end

    :ets.insert(passes, {key, answer})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The passes the validator held before: gone already when the process
  # that installed it has ended.
  defp forget_passes({_validator, passes}) do
    :ets.delete(passes)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp forget_passes(_none), do: :ok

  @doc "The most bytes of `wasm-tools component wit --json`'s answer `wit/1` reads."
  @spec wit_max_bytes() :: pos_integer()
  def wit_max_bytes, do: @wit_max_bytes

  @doc """
  Whether `path` names a file of a WIT folder: a relative path that
  `Prima.PathSafety` admits, ending `.wit`. A folder names each file once.
  """
  @spec wit_path?(term()) :: boolean()
  def wit_path?(path) do
    is_binary(path) and Prima.PathSafety.validate_relative_path(path) == :ok and
      String.ends_with?(path, ".wit")
  end

  @wit_bytes ~S(exec 2>/dev/null; size=$0; validator=$1; /usr/bin/head -c "$size" | "$validator" component wit --json)
  @wit_folder ~S(exec 2>/dev/null </dev/null; "$0" component wit --json "$1")

  defp describe(validator, bytes, label) when is_binary(bytes) do
    ["-c", @wit_bytes, Integer.to_string(byte_size(bytes)), validator]
    |> wit_run(bytes)
    |> wit_answer(label)
  end

  defp describe(validator, {:folder, files}, label) do
    with {:ok, files} <- wit_files(files) do
      dir =
        Path.join(
          System.tmp_dir!(),
          "cyfr-wit-#{System.pid()}-#{self() |> :erlang.pid_to_list() |> to_string() |> String.replace(~r/[^0-9]+/, "-")}"
        )

      try do
        case write_folder(dir, files) do
          :ok -> ["-c", @wit_folder, validator, dir] |> wit_run("") |> wit_answer(label)
          {:error, reason} -> folder_unwritable(label, reason)
        end
      after
        # arca:bypass-ok=D — the run's own temporary folder, a toolchain sandbox.
        File.rm_rf(dir)
      end
    end
  end

  # Every file's path `wit_path?/1`, named once.
  defp wit_files(files) when is_list(files) do
    files
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn
      {segments, bytes}, {:ok, acc, seen}
      when is_list(segments) and segments != [] and is_binary(bytes) ->
        path = if Enum.all?(segments, &is_binary/1), do: Enum.join(segments, "/")

        if wit_path?(path) and not MapSet.member?(seen, path),
          do: {:cont, {:ok, [{path, bytes} | acc], MapSet.put(seen, path)}},
          else: {:halt, {:error, :wit_invalid}}

      _file, _acc ->
        {:halt, {:error, :wit_invalid}}
    end)
    |> case do
      {:ok, files, _seen} -> {:ok, files}
      {:error, _} = error -> error
    end
  end

  defp wit_files(_files), do: {:error, :wit_invalid}

  # A folder only this node's user reads, written whole before the run.
  # Its name is the OS process's and the run's own process's, unique while
  # the run lives, not secret: File.mkdir/1 refuses a path that is already
  # there, a link included, so a folder made ahead of it only makes the run
  # unavailable.
  defp write_folder(dir, files) do
    # arca:bypass-ok=D — the run's own temporary folder, a toolchain sandbox.
    with :ok <- File.mkdir(dir),
         # arca:bypass-ok=D — the run's own temporary folder.
         :ok <- File.chmod(dir, 0o700),
         :ok <-
           Enum.reduce_while(files, :ok, fn {path, bytes}, :ok ->
             target = Path.join(dir, path)

             # arca:bypass-ok=D — a file of the run's own temporary folder.
             with :ok <- File.mkdir_p(Path.dirname(target)),
                  # arca:bypass-ok=D — a file of the run's own temporary folder.
                  :ok <- File.write(target, bytes) do
               {:cont, :ok}
             else
               {:error, reason} -> {:halt, {:error, reason}}
             end
           end) do
      :ok
    end
  end

  defp wit_answer({:output, output}, label) do
    case Jason.decode(output) do
      {:ok, %{} = decoded} ->
        {:ok, decoded}

      _ ->
        Logger.warning("[Prima.ReagentFeatures] #{label}: its WIT answer is not a JSON object")
        {:error, :wit_invalid}
    end
  end

  defp wit_answer(:invalid, label) do
    Logger.warning("[Prima.ReagentFeatures] #{label}: the validator does not read its WIT")
    {:error, :wit_invalid}
  end

  defp wit_answer(:too_large, label) do
    Logger.warning(
      "[Prima.ReagentFeatures] #{label}: its WIT answer passes #{@wit_max_bytes} bytes"
    )

    {:error, :wit_invalid}
  end

  defp wit_answer({:unavailable, why}, label), do: unavailable(label, why)

  # The runs' ports are owned by a process of their own that traps exits:
  # a port closed under a write sends its owner an exit signal, which
  # must end the check, not the caller.
  defp isolated(fun, digest) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        send(parent, {ref, fun.()})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        unavailable(digest, "its check ended without an answer")
    end
  end

  # With every refused feature off first; only a refusal is asked again,
  # with the validator's own defaults, so that a reagent it refuses
  # either way is invalid rather than a feature's, and then with each
  # family off alone, for the log line.
  defp classify(validator, bytes, digest) do
    case run(validator, bytes, @refused) do
      :valid ->
        :ok

      :invalid ->
        case run(validator, bytes, []) do
          :valid ->
            family =
              Enum.find_value(@families, fn {family, flags} ->
                run(validator, bytes, flags) == :invalid and family
              end)

            Logger.warning(
              "[Prima.ReagentFeatures] #{digest} refused: it uses " <>
                "#{if family, do: "the #{family} feature", else: "a refused feature"}"
            )

            {:error, {:reagent_feature_refused, digest}}

          :invalid ->
            Logger.warning(
              "[Prima.ReagentFeatures] #{digest} refused: it is not valid WebAssembly"
            )

            {:error, {:reagent_invalid, digest}}

          {:unavailable, why} ->
            unavailable(digest, why)
        end

      {:unavailable, why} ->
        unavailable(digest, why)
    end
  end

  defp unavailable(digest, why) do
    Logger.error("[Prima.ReagentFeatures] #{digest} refused unchecked: #{why}")
    {:error, :reagent_validator_unavailable}
  end

  # The file system's term reaches the log line alone.
  defp folder_unwritable(label, reason) do
    Logger.error(
      "[Prima.ReagentFeatures] #{label} refused unchecked: its folder could not be " <>
        "written (#{inspect(reason)})"
    )

    {:error, :reagent_validator_unavailable}
  end

  # `head -c` ends the validator's input after exactly the reagent's
  # bytes: a port cannot close the write end of its program's input and
  # still read its exit status.
  @feed ~S(size=$0; validator=$1; shift; /usr/bin/head -c "$size" | "$validator" validate "$@")

  # One run of the validator: valid on exit 0, invalid on exit 1 (what
  # wasm-tools answers a module it refuses), and anything else (a usage
  # error, a signal, its deadline, a closed port) is no answer at all.
  defp run(validator, bytes, flags) do
    features =
      case flags do
        [] -> []
        flags -> ["--features=" <> Enum.map_join(flags, ",", &("-" <> &1))]
      end

    args = ["-c", @feed, Integer.to_string(byte_size(bytes)), validator | features]

    case shell(args, bytes, [:stderr_to_stdout], :discard) do
      {:exit, 0, _output} -> :valid
      {:exit, 1, _output} -> :invalid
      {:exit, status, _output} -> {:unavailable, "it ended with status #{status}"}
      {:unavailable, _why} = unavailable -> unavailable
    end
  end

  # A `wit/1` run: its output on exit 0, invalid on any other exit (what
  # wasm-tools answers WIT or a component it cannot read), too large past
  # the bound.
  defp wit_run(args, input) do
    case shell(args, input, [], {[], 0}) do
      {:exit, 0, :overflow} -> :too_large
      {:exit, 0, output} -> {:output, output}
      {:exit, _status, _output} -> :invalid
      {:unavailable, _why} = unavailable -> unavailable
    end
  end

  # One run of `/bin/sh` with `args`, `input` on its standard input,
  # an empty environment and the deadline; its standard output kept
  # (`{iodata, size}`, up to `@wit_max_bytes`) or discarded.
  defp shell(args, input, options, keep) do
    port =
      Port.open(
        {:spawn_executable, "/bin/sh"},
        [
          :binary,
          :exit_status,
          args: args,
          cd: "/",
          env:
            Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end)
        ] ++ options
      )

    # A writer of its own: a busy port suspends the process that writes
    # to it, and the deadline below must not wait on that.
    writer = spawn(fn -> feed(port, input) end)
    answer = await(port, System.monotonic_time(:millisecond) + @timeout_ms, keep)
    Process.exit(writer, :kill)
    answer
  rescue
    # spawn_executable raises when the shell cannot be executed.
    ErlangError -> {:unavailable, "it could not be started"}
  end

  defp feed(_port, ""), do: :ok

  defp feed(port, bytes) do
    Port.command(port, bytes)
  rescue
    # The port closed first: its run answers for itself.
    ArgumentError -> :ok
  end

  defp await(port, deadline, keep) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        await(port, deadline, kept(keep, data))

      {^port, {:exit_status, status}} ->
        flush(port)
        {:exit, status, output(keep)}

      {:EXIT, ^port, _reason} ->
        flush(port)
        {:unavailable, "its port closed before it answered"}
    after
      remaining ->
        kill(port)
        {:unavailable, "it did not answer within #{@timeout_ms} ms and was killed"}
    end
  end

  defp kept(:discard, _data), do: :discard
  defp kept(:overflow, _data), do: :overflow

  defp kept({iodata, size}, data) do
    size = size + byte_size(data)
    if size > @wit_max_bytes, do: :overflow, else: {[iodata | data], size}
  end

  defp output(:discard), do: ""
  defp output(:overflow), do: :overflow
  defp output({iodata, _size}), do: IO.iodata_to_binary(iodata)

  # The shell leads a process group of its own; closing the port alone
  # leaves the group running, so the group is killed, with the shell's own
  # `kill`: the slim images carry no `kill` executable.
  defp kill(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    if os_pid do
      System.cmd("/bin/sh", ["-c", ~S(kill -9 "-$0"), Integer.to_string(os_pid)],
        env: [],
        stderr_to_stdout: true
      )
    end

    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    flush(port)
  end

  # What the port sent before it closed, and its exit signal, stay out of
  # the checking process's mailbox.
  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
      {:EXIT, ^port, _reason} -> flush(port)
    after
      0 -> :ok
    end
  end
end
