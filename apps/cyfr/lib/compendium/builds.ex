# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Builds do
  @moduledoc """
  Building an entry of the local namespace: its sources are read from
  the athanor's entry tree, built on the Locus builds service
  (`Compendium.Builds.Client`), and the verified result is published back
  into the unit — a reagent's `reagent.wasm` beside its sources, with the
  WIT its crate was built against as the unit's `wit/` folder, which
  registration compares with the bytes, and the `Cargo.lock` the build
  used; or a tincture's `dist/` — before the entry is registered.

  A tincture with a package manifest builds only from its lockfile: one
  whose `package.json` ships without it is refused here before any request
  (`Compendium.TinctureValidator.check_lockfile/1`), and the builder
  installs exactly what it pins, under its isolation, with no credential
  in the build's environment. The bundle the build answers keeps the
  notices of the packages it ships (`dist/third-party-notices.json`), and
  replaces the unit's `dist/` whole.

  This server runs no toolchain. It builds exactly when a builds service
  is configured (`Cyfr.RuntimeConfig.builds_enabled?/0`); otherwise every
  build is refused before a row is written or a request made. It keeps no
  build slots either: the builds service caps the builds it runs at once,
  whoever asks, and refuses one past the cap as `capacity`, which is
  answered here as a refusal to retry, never queued.

  ## A staged build

  `build_staged/3` builds a tincture from sources held in memory and
  answers the verified files without storing anything: the caller commits
  them with the sources in one unit (`Compendium.Canvas`, which builds a
  canvas version before allocating it, so no version's bytes are ever
  replaced). It writes no build row and registers nothing. A server with
  no builds service refuses it `unavailable`, before any request.

  ## A build's life

  `compile/3` runs a build on the caller's process and answers its result.
  `start/3` records the build as started (`Arca.BuildRecords`), runs the
  same build under `Compendium.Builds.TaskSupervisor` and answers its id
  at once; the row then carries the outcome, and a build whose process
  ends before it recorded one is recorded as failed by a second process
  watching it. That watcher holds a ticket of the CYFR's opening for the
  build's whole life (`Cyfr.Instances.Gate`), taken before anything is
  written: a CYFR that is closing refuses the build `:closing`, with no
  row and nothing run. Nothing is published for a build that did not end in a
  verified result: a refusal, a deadline, a disconnect, a result that does
  not verify, and a caller cancelled or killed while the builder worked
  all leave the unit as it was.

  A build ends when its entry is registered, before it answers: its own
  unit and no other, under the context the build was admitted with, in
  the caller's athanor (`Compendium.Registry.register_from_arca/3`).
  Registered, or standing unchanged, with a row that holds the files this
  build saved, the build succeeds with that `registration`. Refused — a
  manifest its validator refuses, pins its bytes do not hold, anything
  registration refuses — the build is refused in that refusal's sentence,
  saying the files it built are kept in the unit; a row that holds another
  build's files, saved over this one's before it was registered, refuses
  it too, saying to build again. `compile/3` answers the refusal, a
  started build's row is recorded failed with it (`status/2`), and the
  build page and the command line show it as a failure.

  A build has 270 seconds: the deadline the builder is sent and the client
  holds, inside the five minutes a tool call may take.

  ## A reagent's libraries

  The libraries a reagent's manifest pins (`Prima.Manifest.Embeds`) are
  resolved under the caller, in the caller's own athanor, and sent with
  its sources: each one's bytes and the `.wit` files at the top of its
  `wit/` folder, at most `Prima.BuilderProtocol.max_library_wit_files/0`
  of them. The sources and the libraries are held to the one bound of
  `Prima.BuilderProtocol.max_source_bytes/0` on what the libraries
  measure, before a byte of any library is read: each one's bytes by the
  size its registry row stores, its WIT by what its files hold in its
  unit. A file then read holding more than it measured is refused, so
  what the build keeps and sends of the libraries never passes what the
  bound was checked on.

  ## Progress

  `:on_progress` is called with `t:progress/0` for each progress line the
  builder writes, in order, from the process that reads them, and then
  once more here: `:complete` when the result is published, `:error` when
  the build or its publication failed. The same events are
  `[:cyfr, :locus, :build, :start | :progress | :stop]` telemetry, with
  the build id, reference, athanor and person in the metadata.
  """

  use Prima.InstanceParticipant

  require Logger

  alias Arca.BuildRecords
  alias Compendium.Builds.Client
  alias Compendium.EntryPath
  alias Prima.BuilderProtocol
  alias Sanctum.Context

  @supervisor Compendium.Builds.TaskSupervisor
  @in_flight Compendium.Builds.InFlight
  @budget_ms 270_000
  @build_id ~r/^[A-Za-z0-9_-]{1,64}$/

  # A tincture's build output lands under `dist/`, which is not build input.
  @dist "dist"

  @typedoc """
  One step of a build as its watchers see it: a stage the builder reported
  (`t:Prima.BuilderProtocol.stage/0`), or `:complete` or `:error` at its end.
  """
  @type progress :: %{build_id: String.t(), phase: atom(), message: String.t()}

  @typedoc """
  `:build_id`, the caller's own id for the build (minted when absent);
  `:resolve`, resolve a reagent's crates afresh and keep the new
  `Cargo.lock`; `:on_progress`, called with each `t:progress/0`;
  `:budget_ms`, the build's budget in place of the default.
  """
  @type option ::
          {:build_id, String.t() | nil}
          | {:resolve, boolean()}
          | {:on_progress, (progress() -> any())}
          | {:budget_ms, pos_integer()}

  @doc """
  Build `reference` (a local entry, its version resolved when absent),
  publish its output and register the entry.

  Answers the operation's result — `status`, `reference`, `digest`,
  `size`, `files`, `exports`, `language`, `target_type` and
  `registration`, `"registered"` or `"unchanged"` — or a refusal
  `Sanctum.Refusals.render/1` renders. A build whose entry registration
  refuses is refused in the registration's sentence, its built files kept
  in the unit, and one whose entry holds another build's files by then is
  refused too (see "A build's life").
  """
  @spec compile(Context.t(), String.t(), [option()]) :: {:ok, map()} | {:error, term()}
  def compile(%Context{} = ctx, reference, opts \\ []) when is_binary(reference) do
    with {:ok, build} <- admit(ctx, reference, opts), do: run(build)
  end

  @doc """
  Start a build of `reference` off the caller's process and answer
  `%{status: "started", build_id:, reference:}`. The build's row
  (`status/2`) reads `"started"` until it carries the outcome.
  """
  @spec start(Context.t(), String.t(), [option()]) :: {:ok, map()} | {:error, term()}
  def start(%Context{} = ctx, reference, opts \\ []) when is_binary(reference) do
    with {:ok, build} <- admit(ctx, reference, opts), do: run_recorded(build)
  end

  @doc """
  Build a tincture from `sources` (relative path to bytes, the build's
  whole input: its package manifest and lockfile, its configuration and
  its sources, no `dist/`) on the builds service, and answer the verified
  result's files (relative to the tincture's `dist/`) with their file-set
  digest and size. Nothing is stored and no build row is written.

  A server with no builds service is refused `unavailable` with the
  builds sentence before any request; sources whose `package.json` ships
  without its lockfile are refused before any request too
  (`Compendium.TinctureValidator.check_lockfile/1`). Every other way the
  build ends is answered as `compile/3` answers it: the builder's refusal
  (a failed build, its own timeout, capacity), `timeout` past the deadline,
  a disconnect, or an answer that does not verify. A caller cancelled or
  killed while the builder works takes the request with it
  (`Compendium.Builds.Client`).

  `opts`: `:reference`, the entry the build is for, in the build's
  telemetry; `:on_progress` and `:budget_ms` as `t:option/0` says.
  """
  @spec build_staged(Context.t(), %{String.t() => binary()}, [option() | {:reference, String.t()}]) ::
          {:ok, %{files: %{String.t() => binary()}, digest: String.t(), size: non_neg_integer()}}
          | {:error, term()}
  def build_staged(%Context{} = ctx, sources, opts \\ []) when is_map(sources) do
    with :ok <- staged_enabled(),
         :ok <- Compendium.TinctureValidator.check_lockfile(Map.keys(sources)) do
      build = %{
        ctx: ctx,
        reference: Keyword.get(opts, :reference),
        build_id: Prima.UUID7.generate_id("build"),
        resolve?: false,
        on_progress: Keyword.get(opts, :on_progress, fn _progress -> :ok end),
        budget_ms: Keyword.get(opts, :budget_ms, @budget_ms)
      }

      instrumented(build, fn build ->
        with {:ok, built} <- build(build, %{kind: "t", sources: sources}) do
          {:ok, %{files: built.output_files, digest: built.digest, size: built.size}}
        end
      end)
    end
  end

  @doc """
  The builds of the context's athanor that run now, each
  `%{build_id, reference}`, a staged build's reference nil when it names
  none: every build this server runs, however it was started. A build
  whose process ended is not among them.
  """
  @spec in_flight(Context.t()) :: [%{build_id: String.t(), reference: String.t() | nil}]
  def in_flight(%Context{} = ctx) do
    for {_pid, build} <- Registry.lookup(@in_flight, flight_key(ctx)), do: build
  end

  defp flight_key(%Context{instance: instance, athanor_id: athanor_id}),
    do: {instance, athanor_id}

  @doc "A started build's row, as `build.status` answers it."
  @spec status(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def status(%Context{} = ctx, build_id) when is_binary(build_id) do
    case BuildRecords.get(Context.actor(ctx), build_id) do
      {:ok, record} -> {:ok, record}
      {:error, :not_found} -> {:error, {:not_found, "Build", build_id}}
      # The store could not say. A build that exists and one that never
      # did both read as this, so neither may be answered as "no such
      # build" — the caller is told to look again, not that it is gone.
      {:error, :database_error} -> {:error, :unavailable}
    end
  end

  @doc """
  The toolchains builds run with, by language: what the builds service
  reports, and every language unavailable on a server that has none.
  """
  @spec toolchains() :: {:ok, %{toolchains: map()}} | {:error, term()}
  def toolchains do
    case Client.toolchains() do
      {:ok, toolchains} ->
        {:ok, %{toolchains: toolchains}}

      {:error, :not_configured} ->
        unavailable = %{available: false, command: nil, description: nil}
        {:ok, %{toolchains: Map.new(BuilderProtocol.languages(), &{&1, unavailable})}}

      {:error, outcome} ->
        {:error, refusal(outcome)}
    end
  end

  # ---------------------------------------------------------------------------
  # Admission
  # ---------------------------------------------------------------------------

  defp admit(ctx, reference, opts) do
    with :ok <- enabled(),
         {:ok, build_id} <- settle_build_id(ctx, Keyword.get(opts, :build_id)) do
      {:ok,
       %{
         ctx: ctx,
         reference: reference,
         build_id: build_id,
         resolve?: Keyword.get(opts, :resolve, false) == true,
         on_progress: Keyword.get(opts, :on_progress, fn _progress -> :ok end),
         budget_ms: Keyword.get(opts, :budget_ms, @budget_ms)
       }}
    end
  end

  @disabled "builds are disabled on this server: no builds service is configured " <>
              "(CYFR_LOCUS_BUILDS_KEY)"

  # Refused in the one place every surface reaches — wire, console and
  # in-chain — and before anything else, so a server without a builds
  # service writes no row and makes no request.
  defp enabled do
    if Cyfr.RuntimeConfig.builds_enabled?(), do: :ok, else: {:error, @disabled}
  end

  # A staged build is a step of another operation, which answers the
  # missing service as the outage it is, in the same sentence.
  defp staged_enabled do
    if Cyfr.RuntimeConfig.builds_enabled?(),
      do: :ok,
      else:
        {:error,
         %Prima.Refusal{class: :unavailable, reason: :builds_disabled, message: @disabled}}
  end

  # A caller may mint the id — a console subscribes to the progress topic
  # before it starts the build — but it lands in topic names and rows, so
  # its shape is bounded, and an id naming a build still in flight is
  # refused rather than refreshing that build's row under its subscriber
  # (`Arca.BuildRecords.record_started/3` overwrites the caller's own row).
  defp settle_build_id(_ctx, nil), do: {:ok, Prima.UUID7.generate_id("build")}

  defp settle_build_id(ctx, id) when is_binary(id) do
    cond do
      not Regex.match?(@build_id, id) ->
        {:error, {:invalid_argument, "build_id must be 1-64 characters of [A-Za-z0-9_-]"}}

      match?({:ok, %{"status" => "started"}}, BuildRecords.get(Context.actor(ctx), id)) ->
        {:error, {:invalid_argument, "build_id names a build still in flight"}}

      true ->
        {:ok, id}
    end
  end

  defp settle_build_id(_ctx, _other),
    do: {:error, {:invalid_argument, "build_id must be a string"}}

  # ---------------------------------------------------------------------------
  # A started build: its row, its process and the process watching it
  # ---------------------------------------------------------------------------

  # The build's watcher is its first process and holds the build's ticket
  # of its CYFR's opening (`Cyfr.Instances.Gate`): it admits itself before
  # anything is written, so a closing CYFR refuses the build `:closing`
  # with no row and no runner, and the caller, whose own ticket is still
  # out, answers only once it has heard. The watcher then writes the row,
  # starts the runner and outlives it, so its ticket covers the runner's
  # whole life and the watcher's own last write.
  defp run_recorded(%{build_id: build_id} = build) do
    caller = self()
    tag = make_ref()
    logger_metadata = Prima.LoggerContext.capture()

    started =
      Task.Supervisor.start_child(@supervisor, fn ->
        Prima.LoggerContext.restore(logger_metadata)
        held(build, caller, tag, logger_metadata)
      end)

    case started do
      {:ok, watcher} ->
        answer(watcher, tag, build_id)

      {:error, reason} ->
        Logger.error("[Compendium.Builds] could not start build #{build_id}: #{inspect(reason)}")
        not_started(build_id)
    end
  end

  defp not_started(build_id), do: {:error, "Could not start build #{build_id} — retry shortly"}

  # The watcher's answer: the build started, or why not. A watcher that
  # ends before it answers started nothing it still watches.
  defp answer(watcher, tag, build_id) do
    monitor = Process.monitor(watcher)

    receive do
      {^tag, answer} ->
        Process.demonitor(monitor, [:flush])
        answer

      {:DOWN, ^monitor, :process, ^watcher, _reason} ->
        not_started(build_id)
    end
  end

  defp held(%{ctx: ctx, build_id: build_id, reference: reference} = build, caller, tag, logger) do
    with :ok <- admitted(ctx.instance),
         :ok <- record_started(build),
         {:ok, runner} <- start_runner(build, logger) do
      send(caller, {tag, {:ok, %{status: "started", build_id: build_id, reference: reference}}})
      watch(build, runner)
    else
      {:error, _reason} = refused -> send(caller, {tag, refused})
    end
  end

  # The watcher's ticket, or the refusal its caller answers: `:closing`, or
  # an opening that no longer acts refused as every admission refuses it.
  defp admitted(instance) do
    case Cyfr.Instances.Gate.admit(instance) do
      {:ok, _ticket} -> :ok
      {:error, :closing} = closing -> closing
      {:error, :closed} -> {:error, :control_plane_lost}
    end
  end

  defp record_started(%{ctx: ctx, build_id: build_id, reference: reference}) do
    case BuildRecords.record_started(Context.actor(ctx), build_id, reference) do
      :ok -> :ok
      {:error, _} -> {:error, "Could not record build start for #{build_id}"}
    end
  end

  # A runner the supervisor refused would leave a row reading "started"
  # with nothing running it.
  defp start_runner(%{ctx: ctx, build_id: build_id} = build, logger_metadata) do
    started =
      Task.Supervisor.start_child(@supervisor, fn ->
        Prima.LoggerContext.restore(logger_metadata)
        record_outcome(build, run(build))
      end)

    with {:error, reason} <- started do
      Logger.error("[Compendium.Builds] could not start build #{build_id}: #{inspect(reason)}")

      BuildRecords.record_finished(
        Context.actor(ctx),
        build_id,
        "failed",
        "the build could not be started"
      )

      not_started(build_id)
    end
  end

  defp record_outcome(%{ctx: ctx, build_id: build_id}, {:ok, result}),
    do: BuildRecords.record_finished(Context.actor(ctx), build_id, "compiled", result)

  defp record_outcome(%{ctx: ctx, build_id: build_id}, {:error, reason}) do
    sentence = Sanctum.Refusals.render(reason)

    BuildRecords.record_finished(Context.actor(ctx), build_id, "failed", sentence)
  end

  # A runner that is killed records nothing, and its row would read
  # "started" until retention called it orphaned. The watcher outlives it:
  # whatever ended the runner, a row it left reading "started" is closed
  # as failed. The runner is gone by then and the id cannot be taken by
  # another build while its row reads "started", so nothing else writes
  # the row between the read and the write.
  defp watch(%{ctx: ctx, build_id: build_id}, runner) do
    ref = Process.monitor(runner)

    receive do
      {:DOWN, ^ref, :process, ^runner, _reason} -> close_unfinished(ctx, build_id)
    end
  end

  defp close_unfinished(ctx, build_id) do
    with {:ok, %{"status" => "started"}} <- BuildRecords.get(Context.actor(ctx), build_id) do
      BuildRecords.record_finished(
        Context.actor(ctx),
        build_id,
        "failed",
        "The build's process ended before its outcome was recorded"
      )
    end
  end

  # ---------------------------------------------------------------------------
  # One build
  # ---------------------------------------------------------------------------

  defp run(build), do: instrumented(build, &build_and_publish/1)

  # A build's start, progress and stop telemetry around `fun`, which is
  # handed the build with its telemetry metadata.
  defp instrumented(%{ctx: ctx, build_id: build_id, reference: reference} = build, fun) do
    meta = %{
      build_id: build_id,
      reference: reference,
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id
    }

    build = Map.put(build, :meta, meta)

    # Named while it runs, by the process that runs it, before its start is
    # announced and until just before its stop is: whoever hears either
    # reads the builds in flight as they then stand.
    in_flight = %{build_id: build_id, reference: reference}
    {:ok, _owner} = Registry.register(@in_flight, flight_key(ctx), in_flight)

    :telemetry.execute(
      [:cyfr, :locus, :build, :start],
      %{system_time: System.system_time()},
      meta
    )

    started = System.monotonic_time()

    # A build that raises under a caller that outlives it is in flight no longer.
    outcome =
      try do
        fun.(build)
      after
        Registry.unregister_match(@in_flight, flight_key(ctx), in_flight)
      end

    duration_ms =
      System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

    :telemetry.execute(
      [:cyfr, :locus, :build, :stop],
      %{duration_ms: duration_ms},
      Map.merge(meta, %{
        status: if(match?({:ok, _}, outcome), do: :ok, else: :error),
        error: if(match?({:error, _}, outcome), do: elem(outcome, 1), else: nil)
      })
    )

    outcome
  end

  defp build_and_publish(%{ctx: ctx, reference: reference} = build) do
    with {:ok, unit} <- inputs(ctx, reference) do
      with {:ok, built} <- build(build, unit),
           :ok <- publish(ctx, unit, built),
           {:ok, registration} <- register(ctx, unit, built) do
        progress(build, :complete, completed(built))
        {:ok, result(build, built, registration)}
      else
        {:error, _reason} = error ->
          progress(build, :error, "Build failed")
          error
      end
    end
  end

  defp result(%{reference: reference}, built, registration) do
    %{
      status: "compiled",
      reference: reference,
      digest: built.digest,
      size: built.size,
      files: built |> Map.get(:output_files, %{}) |> Map.keys(),
      exports: built.exports,
      language: built.language,
      target_type: built.target_type,
      registration: registration
    }
  end

  defp completed(%{output_files: files, size: size}),
    do: "Build complete — #{size} bytes, #{map_size(files)} file(s)"

  defp completed(%{size: size, exports: exports}),
    do: "Build complete — #{size} bytes, #{length(exports)} export(s)"

  defp progress(
         %{build_id: build_id, meta: %{instance: _} = meta, on_progress: on_progress},
         phase,
         message
       ) do
    :telemetry.execute(
      [:cyfr, :locus, :build, :progress],
      %{system_time: System.system_time()},
      Map.merge(meta, %{phase: phase, message: message})
    )

    on_progress.(%{build_id: build_id, phase: phase, message: message})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Sources
  # ---------------------------------------------------------------------------

  # `Prima.EntryRef.parse/1` and the entry kinds gate the kind (a grant
  # source's `agent:` is no entry to build) and the namespace policy the
  # namespace. Sources, version resolution and the published artifact all
  # use the local publisher, so a reference of another namespace is refused
  # rather than renamespaced.
  defp parse_reference(reference) do
    with {:ok, ref} <- Prima.EntryRef.parse(reference),
         :ok <- Prima.EntryRef.validate_kind(ref.kind) do
      case Compendium.NamespacePolicy.require_local_build(ref.namespace) do
        :ok -> {:ok, ref.kind, ref.name, ref.version}
        {:error, _} = refusal -> refusal
      end
    else
      {:error, reason} -> {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
    end
  end

  defp resolve_version(_ctx, _reference, version) when is_binary(version), do: {:ok, version}

  defp resolve_version(ctx, reference, nil) do
    case Compendium.Resolver.resolve(ctx, reference) do
      {:ok, resolved_ref, _metadata} ->
        {:ok, parsed} = Prima.EntryRef.parse(resolved_ref)
        {:ok, parsed.version}

      {:error, reason} ->
        {:error, "Cannot resolve version for #{reference}: #{Sanctum.Refusals.render(reason)}"}
    end
  end

  # Builds are of the local namespace alone — the tree the scanner indexes
  # and directory registration accepts.
  defp publisher, do: EntryPath.default_publisher()

  @doc """
  The file whose presence makes the tincture at `base`, a version's
  folder, one a build compiles: its package manifest at the folder's root.
  A tincture without it is vanilla: nothing to compile, and it is
  registered as it stands. The one rule for which a tincture is, read by
  compile and by a fork's next step (`Compendium.Fork`).
  """
  @spec package_manifest([String.t()]) :: [String.t()]
  def package_manifest(base) when is_list(base), do: base ++ ["package.json"]

  @doc """
  Whether compile accepts the local entry `reference` names: the check
  compile itself runs on an entry before it asks the builds service
  (`inputs/2`), so Builds' picker offers exactly what compile would build
  and compile refuses the rest with that check's reason.
  """
  @spec compiles?(Sanctum.Context.t(), String.t()) :: boolean()
  def compiles?(ctx, reference) when is_binary(reference),
    do: match?({:ok, _unit}, inputs(ctx, reference))

  # What a build of `reference` sends the builds service, or the reason
  # compile refuses it: the entry's sources (a tincture's package manifest
  # with its lockfile, a reagent's Rust source) and the libraries it pins,
  # within the inputs' bounds. Compile's one check of an entry, and
  # `compiles?/2`'s.
  defp inputs(ctx, reference) do
    with {:ok, kind, name, version} <- parse_reference(reference),
         {:ok, version} <- resolve_version(ctx, reference, version),
         {:ok, sources} <- read_sources(ctx, kind, name, version),
         {:ok, pins} <- libraries(ctx, kind, name, version),
         :ok <- within_inputs(sources, pins),
         {:ok, libraries} <- read_libraries(ctx, pins) do
      {:ok, %{kind: kind, name: name, version: version, sources: sources, libraries: libraries}}
    end
  end

  # The one file whose presence makes an entry's version one a build
  # compiles, read by the sources' read.
  defp source_marker("t", name, version),
    do: package_manifest(EntryPath.version_dir("t", publisher(), name, version))

  defp source_marker("r", name, version),
    do: rust_base(name, version) ++ ["src", "lib.rs"]

  defp rust_base(name, version),
    do: EntryPath.version_dir("r", publisher(), name, version) ++ ["src"]

  defp read_sources(ctx, "t", name, version) do
    base = EntryPath.version_dir("t", publisher(), name, version)
    package = source_marker("t", name, version)

    case Arca.get(Sanctum.Context.actor(ctx), package) do
      # Refused here as well as by the builder, so a unit without its
      # lockfile never reaches the builds service.
      {:ok, _} ->
        sources = collect(ctx, base, &tincture_source?/1)

        with :ok <- Compendium.TinctureValidator.check_lockfile(Map.keys(sources)),
             do: {:ok, sources}

      {:error, _} ->
        {:error,
         "No package.json found at #{Enum.join(package, "/")}. " <>
           "Vanilla tinctures don't need compilation: " <>
           Compendium.Scaffold.registered_as_written()}
    end
  end

  defp read_sources(ctx, "r", name, version) do
    base = rust_base(name, version)
    lib_rs = source_marker("r", name, version)

    case Arca.get(Sanctum.Context.actor(ctx), lib_rs) do
      {:ok, _} ->
        {:ok, collect(ctx, base, &rust_source?/1)}

      {:error, _} ->
        {:error,
         "Source not found at #{Enum.join(lib_rs, "/")}. " <>
           "Use the entry tool's create action to scaffold the reagent first."}
    end
  end

  defp read_sources(_ctx, kind, _name, _version),
    do:
      {:error,
       {:invalid_argument, "A build compiles a tincture or a reagent, not a #{kind} entry"}}

  # One subtree read, without the build droppings every tree copy excludes
  # (`target/`, `node_modules/`, `.git/`).
  defp collect(ctx, base, keep?) do
    case Arca.read_subtree(Sanctum.Context.actor(ctx), base) do
      {:ok, pairs} ->
        for {rel, content} <- pairs,
            not Arca.Storage.build_dropping?(rel),
            keep?.(rel),
            into: %{},
            do: {Path.join(rel), content}

      {:error, _} ->
        %{}
    end
  end

  # ---------------------------------------------------------------------------
  # The libraries a reagent embeds
  # ---------------------------------------------------------------------------

  # The libraries the unit's manifest pins (`Prima.Manifest.Embeds`), none
  # of them the unit's own reference, each resolved under the caller, in
  # the caller's own athanor, and measured: what the build would send of
  # it, its bytes by the size its row stores and its own package's WIT by
  # what its files hold, so the inputs' bound is checked before a byte of
  # any library is read (`read_libraries/2`). A tincture embeds none, and
  # neither does a unit without a manifest, which registration refuses
  # later.
  defp libraries(_ctx, "t", _name, _version), do: {:ok, []}

  defp libraries(ctx, "r", name, version) do
    path = EntryPath.manifest_path("r", publisher(), name, version)
    own = Prima.EntryRef.build("r", publisher(), name, version)

    with {:ok, text} <- Arca.get(Context.actor(ctx), path),
         {:ok, manifest} <- Prima.Manifest.decode_strict(text) do
      case Prima.Manifest.Embeds.validate(manifest, own) do
        :ok -> resolve_all(ctx, Prima.Manifest.Embeds.from_manifest(manifest))
        {:error, refused} -> {:error, {:invalid_manifest, [refused]}}
      end
    else
      _no_manifest_to_read -> {:ok, []}
    end
  end

  defp resolve_all(ctx, pins), do: each(pins, &resolve(ctx, &1))

  # Each of `items` through `fun`, in order, or the first refusal.
  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, done ++ [result]}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
  end

  # One pin, read as the caller reads the Compendium: the row of its
  # reference in the caller's athanor, then the files of its unit the
  # build sends, listed and measured, none of them read. A library of
  # another athanor is never read, and the caller is told only what it is
  # told of one that does not exist.
  defp resolve(ctx, %{reference: reference, digest: digest}) do
    {:ok, %Prima.EntryRef{namespace: publisher, name: name, version: version}} =
      Prima.EntryRef.parse(reference)

    with {:ok, row} <- library_row(ctx, reference, name, version, publisher),
         :ok <- pinned(reference, digest, row.digest),
         :ok <- embeddable(row, reference),
         {:ok, wasm} <- measured_wasm(reference, row),
         {:ok, wit} <- measured_wit(ctx, reference, row) do
      {:ok, %{reference: reference, digest: digest, wasm: wasm, wit: wit}}
    end
  end

  defp library_row(ctx, reference, name, version, publisher) do
    case Compendium.Registry.get(ctx, name, version, publisher, "r") do
      {:ok, row} ->
        {:ok, row}

      {:error, :not_found} ->
        refused("embeds pins #{reference}, which is not in this athanor's Compendium")

      {:error, _reason} = error ->
        error
    end
  end

  defp pinned(_reference, digest, digest), do: :ok

  defp pinned(reference, digest, held) do
    refused(
      "embeds pins #{reference} at #{digest}, and this athanor's #{reference} is #{held}; " <>
        "pin the digest it holds, or the version that has the bytes you want"
    )
  end

  defp embeddable(row, reference) do
    case Prima.Manifest.Embeds.why_not(row.manifest, row.imports, reference) do
      :ok -> :ok
      {:error, sentence} -> refused(sentence)
    end
  end

  # The library's component in its unit, `{path, bytes}`: the size its
  # row stores, which registration took of the bytes the row's digest
  # names, the digest its pin was just held to (`pinned/3`).
  defp measured_wasm(_reference, %{size: bytes} = row) when is_integer(bytes),
    do: {:ok, {EntryPath.wasm_path(row.publisher, row.name, row.version), bytes}}

  defp measured_wasm(reference, _row), do: unread_bytes(reference)

  defp unread_bytes(reference),
    do: refused("the bytes of #{reference} could not be read; register it again")

  # A library's own package: the `.wit` files at the top of its version's
  # `wit/` folder, not the packages under its `deps/`, each
  # `{name, path, bytes it holds}`. They are counted from the folder's
  # listing, and a library of more than a build sends is refused before
  # any is measured.
  defp measured_wit(ctx, reference, row) do
    actor = Context.actor(ctx)
    folder = EntryPath.wit_dir(row.publisher, row.name, row.version)
    max = BuilderProtocol.max_library_wit_files()

    names =
      case Arca.list_typed(actor, folder) do
        {:ok, entries} ->
          for {file, :file} <- entries, Prima.ReagentFeatures.wit_path?(file), do: file

        {:error, _reason} ->
          []
      end

    cond do
      names == [] ->
        refused("#{reference} has no WIT of its own in its wit/ folder to build against")

      length(names) > max ->
        refused(
          "#{reference} has #{length(names)} WIT files at the top of its wit/ folder, and a " <>
            "build sends at most #{max} of one library; put its package in #{max} files or fewer"
        )

      true ->
        names
        |> Enum.sort()
        |> each(fn file ->
          case Arca.usage(actor, folder ++ [file]) do
            {:ok, %{files: 1, bytes: bytes}} -> {:ok, {file, folder ++ [file], bytes}}
            _missing_or_unreadable -> unread_wit(reference)
          end
        end)
    end
  end

  defp unread_wit(reference),
    do: refused("the WIT of #{reference} could not be read; register it again")

  # What a library is charged against the inputs' bound: its bytes and its
  # WIT, as its unit holds them.
  defp charged(%{wasm: {_path, bytes}, wit: wit}),
    do: bytes + Enum.sum(for {_file, _path, size} <- wit, do: size)

  # The sources and the libraries are the build's inputs together, under
  # the one bound the builder reads them within, checked on what the
  # libraries' files measure. Sources alone past it are the build wire's
  # refusal, as they always were.
  defp within_inputs(_sources, []), do: :ok

  defp within_inputs(sources, pins) do
    max = BuilderProtocol.max_source_bytes()
    from_sources = Enum.sum(for {_path, bytes} <- sources, do: byte_size(bytes))
    total = from_sources + Enum.sum(Enum.map(pins, &charged/1))

    if total <= max do
      :ok
    else
      named =
        Enum.map_join(pins, " and ", &"#{&1.reference} (#{charged(&1)} bytes of WASM and WIT)")

      refused(
        "The sources (#{from_sources} bytes) and the libraries #{named} come to #{total} " <>
          "bytes, and a build reads at most #{max} bytes (1 MiB) of sources and libraries " <>
          "together; embed a smaller library or fewer, or make the sources smaller"
      )
    end
  end

  # The libraries the bound allowed, read: each one's bytes, verified
  # against its pin (a unit whose bytes moved since they were registered is
  # not the library pinned), and the WIT files it was measured by, as the
  # build sends them (`Prima.BuilderProtocol`). Each file is held to what
  # it measured (`as_measured/4`) before anything of it is kept.
  defp read_libraries(ctx, pins), do: each(pins, &read_library(Context.actor(ctx), &1))

  defp read_library(actor, %{reference: reference, digest: digest, wasm: wasm, wit: wit}) do
    with {:ok, bytes} <- library_bytes(actor, reference, digest, wasm),
         {:ok, files} <- each(wit, &wit_file(actor, reference, &1)) do
      {:ok, %{reference: reference, digest: digest, wasm: bytes, wit: Map.new(files)}}
    end
  end

  defp library_bytes(actor, reference, digest, {path, measured}) do
    case Arca.get(actor, path) do
      {:ok, bytes} ->
        with :ok <- as_measured(reference, EntryPath.wasm_name(), measured, bytes) do
          held = Prima.Digest.sha256(bytes)
          if held == digest, do: {:ok, bytes}, else: pinned(reference, digest, held)
        end

      {:error, _reason} ->
        unread_bytes(reference)
    end
  end

  defp wit_file(actor, reference, {file, path, measured}) do
    case Arca.get(actor, path) do
      {:ok, bytes} ->
        with :ok <- as_measured(reference, "#{EntryPath.wit_name()}/#{file}", measured, bytes),
             do: {:ok, {file, bytes}}

      {:error, _reason} ->
        unread_wit(reference)
    end
  end

  # Arca reads a file whole and has no bounded read, so a file that grew
  # after it was measured, an edit landing between the two, is refused
  # once read, before any of it is kept or sent: what the build keeps and
  # sends of a library never passes what the bound was checked on.
  defp as_measured(_reference, _file, measured, bytes) when byte_size(bytes) <= measured,
    do: :ok

  defp as_measured(reference, file, measured, bytes) do
    refused(
      "#{reference} changed while the build was reading it: its #{file} held #{measured} " <>
        "bytes, then #{byte_size(bytes)}; build again"
    )
  end

  defp with_libraries(request, []), do: request
  defp with_libraries(request, libraries), do: Map.put(request, :libraries, libraries)

  defp refused(sentence), do: {:error, {:invalid_argument, sentence <> "."}}

  defp rust_source?(rel) do
    name = List.last(rel)

    String.ends_with?(name, ".rs") or String.ends_with?(name, ".wit") or
      name in ["Cargo.toml", "Cargo.lock"]
  end

  defp tincture_source?(rel), do: @dist not in rel

  # ---------------------------------------------------------------------------
  # The build, and how each way it ends is answered
  # ---------------------------------------------------------------------------

  defp build(%{ctx: ctx, resolve?: resolve?, budget_ms: budget_ms} = build, unit) do
    request =
      %{
        athanor_id: ctx.athanor_id,
        target_type: target_type(unit.kind),
        resolve: resolve?,
        sources: unit.sources
      }
      |> with_libraries(Map.get(unit, :libraries, []))

    opts = [
      deadline: System.system_time(:millisecond) + budget_ms,
      on_progress: &progress(build, &1, &2)
    ]

    case Client.build(ctx.instance, request, opts) do
      {:ok, built} -> {:ok, built}
      {:error, outcome} -> {:error, refusal(outcome)}
    end
  end

  # The build target of an entry's kind (`Prima.BuilderProtocol`).
  defp target_type("r"), do: :reagent
  defp target_type("t"), do: :tincture

  defp refusal(:not_configured),
    do: "builds are disabled on this server: no builds service is configured"

  defp refusal({:sources, error}) do
    {:invalid_argument,
     "The entry's sources cannot be sent to the builder: " <> BuilderProtocol.describe(error)}
  end

  defp refusal(:unreachable) do
    Logger.warning(
      "[Compendium.Builds] the builds service is unreachable — check CYFR_LOCUS_BACKENDS_URL " <>
        "and the locus service"
    )

    {:unavailable, "The builder service"}
  end

  defp refusal(:disconnected) do
    Logger.warning("[Compendium.Builds] the builds service's answer ended before its build did")
    "The builder's answer ended before the build finished, so nothing was saved — retry shortly"
  end

  defp refusal(:deadline),
    do: {:timeout, "The build passed its deadline and was ended; nothing was saved"}

  # The builds service caps the builds it runs at once, whoever asks: a
  # refusal to retry, never a queue.
  defp refusal({:refused, {:capacity, max}, _diagnostics}),
    do: "Build capacity is full (#{max} concurrent) — retry shortly"

  defp refusal({:refused, {:timeout, budget_ms}, _diagnostics}),
    do: {:timeout, "Compilation timed out after #{budget_ms} ms"}

  # An output the builder refuses (no WASM, no dist/) ends the build with
  # status 0, a number read as success: the sentence leaves it out.
  defp refusal({:refused, {:failed, {:status, 0}}, diagnostics}),
    do: "The build failed, and nothing was saved: " <> Enum.join(diagnostics, "\n")

  defp refusal({:refused, {:failed, {:status, status}}, diagnostics}),
    do: "Compilation failed (exit #{status}): " <> Enum.join(diagnostics, "\n")

  defp refusal({:refused, {:unauthorized, _why} = refused, _diagnostics}) do
    "Builder: " <>
      BuilderProtocol.describe_refusal(refused) <>
      " (CYFR_LOCUS_BUILDS_KEY here, LOCUS_BUILDS_KEY on the builds service)"
  end

  defp refusal({:refused, {:malformed, _sentence} = refused, _diagnostics}) do
    Logger.error("[Compendium.Builds] " <> BuilderProtocol.describe_refusal(refused))
    "Builder: " <> BuilderProtocol.describe_refusal(refused)
  end

  # `memory` with its bound or its cause, `unavailable` naming what is
  # missing, and a build killed by a signal: the builder's own sentence.
  defp refusal({:refused, refused, _diagnostics}),
    do: "Builder: " <> BuilderProtocol.describe_refusal(refused)

  # Both ends' versions and the remedy, for an operator to match the images.
  defp refusal({:protocol_mismatch, builder, client}),
    do: "Builder: " <> BuilderProtocol.describe_refusal({:protocol_mismatch, builder, client})

  # A reagent too large for a runner to fetch is refused in `Prima.Refusal`'s
  # sentence, as registration refuses it.
  defp refusal({:too_large, _size, _max} = too_large), do: too_large

  # The reason can carry text of the builder's choosing — a path, a field
  # name — so what is logged of it is bounded.
  defp refusal({:malformed, reason}) do
    Logger.error(
      "[Compendium.Builds] the builder's answer was refused: " <>
        inspect(reason, limit: 8, printable_limit: 256)
    )

    "The builder's answer was refused: it is not the builder protocol's, or its result " <>
      "did not verify — see the server log"
  end

  # ---------------------------------------------------------------------------
  # Publication
  # ---------------------------------------------------------------------------

  defp publish(ctx, unit, %{output_files: files}) do
    ctx
    |> store_output(unit, [@dist], files)
    |> published()
  end

  # The WIT folder the build compiled against replaces the unit's `wit/`
  # whole, as a tincture's `dist/` is replaced, so a file the crate no
  # longer has does not stay to disagree with the bytes; then the bytes.
  # Registration, after this, compares the two. The tenant's storage cap
  # applies to the artifact as to any write.
  defp publish(ctx, unit, %{wasm_bytes: wasm_bytes, wit_files: wit_files} = built) do
    wasm_path = EntryPath.wasm_path(publisher(), unit.name, unit.version)

    published(
      with :ok <- store_output(ctx, unit, [EntryPath.wit_name()], wit_files),
           :ok <- Arca.put(Sanctum.Context.actor(ctx), wasm_path, wasm_bytes),
           do: keep_lockfile(ctx, unit, built)
    )
  end

  defp published(:ok), do: :ok
  defp published({:error, :not_owner} = refused), do: refused

  defp published({:error, reason}) do
    Logger.error("[Compendium.Builds] the built artifact was not saved: #{inspect(reason)}")
    {:error, {:unavailable, "The build store"}}
  end

  # The Cargo.lock a Rust build used becomes the unit's, so the next build
  # of the same sources is locked to it.
  defp keep_lockfile(ctx, unit, %{lockfile: lockfile}) when is_binary(lockfile) do
    if Map.get(unit.sources, "Cargo.lock") == lockfile do
      :ok
    else
      path = EntryPath.version_dir(unit.kind, publisher(), unit.name, unit.version)
      Arca.put(Sanctum.Context.actor(ctx), path ++ ["src", "Cargo.lock"], lockfile)
    end
  end

  defp keep_lockfile(_ctx, _unit, _built), do: :ok

  # Publish a build's output folder into its version directory, a
  # tincture's `dist/` or a reagent's `wit/`: the build replaces it whole,
  # as a new revision of the unit (`Arca.Overlay.replace_subtree/5`). The revision's row commit publishes
  # it, and the rest of the unit — its manifest, its source and its other
  # files — is carried over as it is. A version with no manifest
  # publishes nothing (`{:error, :not_found}`), and a commit that landed on
  # the unit meanwhile refuses this one (`{:error, :stale_revision}`).
  #
  # What a reader sees while the new revision is moved into place is the
  # adapter's (`Arca.Overlay`): on a filesystem, the previous folder whole
  # and then the new one; on an object store, which has no rename, some
  # files of each until the move finishes.
  defp store_output(%Context{} = ctx, unit, subtree, output_files) do
    dir = EntryPath.version_dir(unit.kind, publisher(), unit.name, unit.version)
    files = Enum.map(output_files, fn {rel, content} -> {Path.split(rel), content} end)
    total_bytes = Enum.reduce(files, 0, fn {_segs, content}, acc -> acc + byte_size(content) end)

    Arca.Overlay.replace_subtree(Sanctum.Context.actor(ctx), dir, subtree, files,
      cap: {:checked, total_bytes}
    )
  end

  # ---------------------------------------------------------------------------
  # Registration
  # ---------------------------------------------------------------------------

  # The build registers its own unit and no other, under the context it
  # was admitted with, and answers from the row that registration leaves:
  # success only when the row holds the files this build saved. Another
  # build of the version may save its files between this one's save and
  # its registration, and the row is then that build's: this build is
  # refused rather than answered with a digest its entry does not hold.
  defp register(ctx, unit, built) do
    dir = EntryPath.version_dir(unit.kind, publisher(), unit.name, unit.version)

    with {:ok, registration} <- registration(ctx, dir),
         {:ok, row} <- row(ctx, unit),
         :ok <- holds(ctx, dir, row, built) do
      {:ok, registration}
    end
  end

  defp registration(ctx, dir) do
    case Compendium.Registry.register_from_arca(ctx, dir) do
      {:ok, :unchanged} -> {:ok, "unchanged"}
      {:ok, _row} -> {:ok, "registered"}
      {:error, reason} -> kept(Sanctum.Refusals.render(reason))
    end
  end

  defp row(ctx, unit) do
    case Compendium.Registry.get(ctx, unit.name, unit.version, publisher(), unit.kind) do
      {:ok, row} -> {:ok, row}
      {:error, reason} -> kept(Sanctum.Refusals.render(reason))
    end
  end

  # A reagent's row and its build are both the digest of its component. A
  # tincture's row is the file set of its whole unit
  # (`Compendium.TinctureValidator.validate_from_pairs/1`), its build's
  # that of its `dist/` alone, keyed below it: the unit, read once, holds
  # this build's files only when it is what the row was derived from and
  # its `dist/` is what the build saved. Any other answer refuses.
  defp holds(_ctx, _dir, %{kind: "r", digest: digest}, %{digest: digest}), do: :ok

  defp holds(ctx, dir, %{kind: "t", digest: digest}, %{digest: built}) do
    case Arca.read_subtree(Context.actor(ctx), dir) do
      {:ok, pairs} -> if holds_tincture?(pairs, digest, built), do: :ok, else: replaced()
      {:error, _reason} -> {:error, {:unavailable, "The build store"}}
    end
  end

  defp holds(_ctx, _dir, _row, _built), do: replaced()

  defp holds_tincture?(pairs, digest, built) do
    dist = for {[@dist | rel], bytes} <- pairs, into: %{}, do: {Enum.join(rel, "/"), bytes}

    match?({:ok, %{digest: ^digest}}, Compendium.TinctureValidator.validate_from_pairs(pairs)) and
      match?({^built, _size}, Prima.Digest.file_set(dist))
  end

  defp replaced do
    {:error,
     {:conflict,
      "The build's files were saved in the entry, but another build's files replaced them " <>
        "before the entry was registered; build it again."}}
  end

  defp kept(why) do
    {:error,
     {:invalid_argument,
      "The build's files are saved in the entry, but this build was not registered. " <> why}}
  end
end
