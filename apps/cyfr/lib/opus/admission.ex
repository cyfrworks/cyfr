# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Admission do
  @moduledoc """
  Whether and how an execution runs, decided before anything runs: the
  authority it runs under, and the admission of one run under it.

  A root selects a profile for its reference and loads that profile's head
  consent into a `Prima.Authority`, fail-closed (`authority_for/4`,
  `authority_and_stamp_for/4`, `root_edge/4`). A child advances its
  caller's authority through the transition relation and runs under the
  child authority that falls out — bound, or zero (`step_invoke/4`).

  A child never selects or loads a profile: profile resolution is
  unreachable from `step_invoke/4`, so a running chain cannot root a
  fresh authority of its own choosing.

  Every resolver-supplied transition input — the target's activation
  digest, the calling node's declared needs — is derived here or passed in
  by the host-owned closure. Nothing in a guest request can influence
  them.

  A run is admitted by `admit/4`: its call document read, its reference
  resolved to a reagent, its consented limits, rates and policy enforced, its bytes fetched and their
  attestation checked, its row admitted for the worker service it is
  dispatched to and its `Opus.Attempt` opened. The cached standing is
  a fast path and never the authority: the transaction that admits the
  row verifies the member's slot on the database (`Arca.Execution.admit/2`)
  and refuses `:not_owner` as a barrier, recording nothing. A refusal at any
  stage after the row is built closes the row failed
  (`Opus.Close`) before it answers. `Opus.Dispatch`
  signs the run's assignment and starts it on the worker service, or claims
  it for a runner that already runs; the run's vault edge is unsealed when
  its runner attaches.
  """

  require Logger

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Prima.Authority.RootSelect
  alias Opus.{Artifacts, Assignments, Attempt, Attestation, Close}
  alias Opus.{Record, Telemetry}
  alias Sanctum.Context

  @typedoc """
  The decision produced for one in-chain invocation. `slot` is the key
  its step took a slot of the root's budget under, which the caller holds
  and must release (`Sanctum.Authority.release_invoke/2`), or nil: a root
  edge's step takes none.
  """
  @type child_decision :: %{
          authority: Authority.t(),
          entry: map() | nil,
          reference: String.t(),
          need: String.t() | nil,
          bound?: boolean(),
          slot: Sanctum.Authority.BudgetGuard.key() | nil
        }

  @typedoc "A loaded root: its authority, the activation stamp the loader verified and the profile selected."
  @type root :: %{authority: Authority.t(), stamp: map() | nil, profile: map()}

  @typedoc """
  An admitted run: its execution id, its open attempt, what its assignment
  is signed from (`t:Opus.Assignments.admitted/0`), its
  consented timeout and the state its waiter (`Opus.Dispatch`) closes it
  lost with.
  """
  @type admitted :: %{
          execution_id: String.t(),
          attempt: pid(),
          assignment: Assignments.admitted(),
          timeout_ms: pos_integer(),
          close: Close.t()
        }

  @doc """
  Load the root authority a reference would execute under, without
  executing anything.

  `profile_selector` is a `t:Prima.Authority.RootSelect.selector/0`:
  `{:id, _}` or `{:label, _}` to pin, `:default` for the single active
  owner profile — which fails on ambiguity rather than choosing.

  Each run a turn of Aqua's starts roots here, on its reagent's own
  grant: a model's call and describe under the profile the turn pinned
  for its brain (`{:id, pinned}`), a hand or a launched app under its
  own. The policy that decides a call (`Aqua.Loop.Policy`) never
  supplies authority.

  ## Options

  - `:route` — `:public` or `:protected` for routed ingresses; public
    selection ignores authentication entirely and the selector is unused.
  - `:live_shape_digest`, `:budget_id` —
    see `Sanctum.Consent.Loader.load_root/3`.
  - `:connection` — the account the root's own calls name: the root's
    vault is the named binding its profile's ingress holds under that
    name, with its own binding key, and a name the ingress does not bind
    is `{:error, :connection_not_granted}` before anything runs
    (`Prima.Authority.root/3`). Absent or nil, the ingress's default.

  A context carrying `approved_entry` (`Sanctum.Context`, set by
  `Aqua.Launch` alone, for a launch naming an account) roots only where
  the loaded root's binding names
  that entry under the name its binding stored. Another entry, another
  stored name, a vault that binds none, or a name the ingress no longer
  binds is `{:error, :approved_entry_moved}` before anything runs, in
  place of `:connection_not_granted`.

  The graph of reagents the consent is judged against is read before the
  loader is asked (`Compendium.resolve_verified_activation/2`). One that
  cannot be read right now is `{:error, {:unavailable, "The graph of
  reagents this run needs"}}`, and one whose stored rows do not hash, or a node of which
  holds a stored manifest that does not decode, is
  `{:error, {:corrupt, {:entry_graph, ref}}}`, `ref` the root's own
  reference: an outage and damage, never a setup to make.

  The selected profile's own stored grant, or the release it runs, that
  the loader cannot trust (`Sanctum.Consent.Loader.damage?/1`) is damage
  in the loader's one reading of it
  (`Sanctum.Consent.Loader.damage_refusal/3`), never the loader's own
  term: a profile and head that cannot root an authority is
  `{:error, {:corrupt, {:profile, id}}}`; a running release that does not
  re-derive from its row is `{:error, {:corrupt, {:entry_graph,
  ref}}}`, `ref` the root's own reference; and an active profile with
  no head, or a head whose bytes fail their digest or do not parse, whose
  revision, bindings or stored references do not agree, or whose grant
  holds no node or ingress of its own, is `{:error, {:head_corrupt, id}}`,
  `id` the profile's. A lender's refusals and every other answer of the
  loader stand as the loader gave them.
  """
  @spec authority_for(Context.t(), RootSelect.selector(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, term()}
  def authority_for(%Context{} = ctx, profile_selector, reference, opts \\ []) do
    with {:ok, %{authority: authority}} <-
           authority_and_stamp_for(ctx, profile_selector, reference, opts) do
      {:ok, authority}
    end
  end

  @doc """
  `authority_for/4` with what a root row records beside the authority:
  the activation stamp the loader verified and the profile selected.
  """
  @spec authority_and_stamp_for(Context.t(), RootSelect.selector(), String.t(), keyword()) ::
          {:ok, root()} | {:error, term()}
  def authority_and_stamp_for(%Context{} = ctx, profile_selector, reference, opts \\ []) do
    {select, pinned} =
      case {Keyword.get(opts, :route), profile_selector} do
        {nil, {:id, id}} -> {&RootSelect.select(&1, profile_selector), id}
        {nil, _selector} -> {&RootSelect.select(&1, profile_selector), nil}
        {route, _selector} -> {&RootSelect.select_for_route(&1, route, ctx.authenticated), nil}
      end

    load(ctx, reference, select, pinned, opts)
  end

  @doc """
  Root at a profile's source and step one edge from it — the routed
  ingress shape: a tincture, whose profile owns the authority, invoking
  one of its dependencies. Answers the root and the decision for
  `reference` under it: bound to the source→dependency edge, inert, or
  denied exactly as the transition relation decides.

  `opts[:route]` is required — `:public` | `:protected` — and is the
  profile selection, public-first: authentication never upgrades a public
  route. There is no selector to fall back to, so a call without a route
  raises. `opts[:need]` names the edge's need; the other options are
  `authority_for/4`'s. The dependency runs as the root execution, and a
  root holds no slot of its own budget, so the step charges nothing.
  """
  @spec root_edge(Context.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{root: root(), decision: child_decision()}} | {:error, term()}
  def root_edge(%Context{} = ctx, source_ref, reference, opts) do
    route = Keyword.fetch!(opts, :route)

    with {:ok, root} <-
           load(
             ctx,
             source_ref,
             &RootSelect.select_for_route(&1, route, ctx.authenticated),
             nil,
             opts
           ),
         {:ok, decision} <-
           step_invoke(root.authority, reference, Keyword.get(opts, :need),
             ctx: ctx,
             as_root: true
           ) do
      {:ok, %{root: root, decision: decision}}
    end
  end

  @doc """
  Advance `authority` through one in-chain invocation of `reference`:
  resolve the target, step the transition relation and answer the child
  authority without executing.

  Required option: `:ctx`. `:declared_needs` is host-threaded by the
  caller's attempt. Every invocation steps as a call (`:call`): a child
  is one async call its guest awaits or drops.
  `:connection` is the account the call asks its edge for: the child
  holds that account's binding, or the edge's default for nil (the
  default), and an account the edge does not bind is denied
  `:connection_not_granted` (`Prima.Authority.Transition`). A step that
  starts a child charges the root's invoke budget
  under the key its decision names as `slot`: the child's charge id
  (`opts[:charge]`) where it has one, so the settlement that gives back the
  charge gives back the slot, else a key of its own; the caller releases it
  (`Sanctum.Authority.release_invoke/2`). A denial charges nothing, and so
  does `:as_root` (`root_edge/4`), whose decision's `slot` is nil: its
  child runs as the root, which holds no slot of its own budget.
  """
  @spec step_invoke(Authority.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, child_decision()} | {:error, term()}
  def step_invoke(%Authority{} = authority, reference, need, opts) do
    ctx = Keyword.fetch!(opts, :ctx)

    with {:ok, name_ref} <- name_level(reference),
         {:ok, need} <- validate_need(need) do
      entry =
        case inspect_entry(ctx, reference) do
          {:ok, _ref, entry} -> entry
          {:error, _} -> nil
        end

      target =
        {:invoke,
         %{
           reference: name_ref,
           need: need,
           # `inspect_entry/2` answers string keys; a nil digest drops
           # a bound child to zero authority.
           activation_digest: entry && entry["release_digest"],
           declared_needs: Keyword.get(opts, :declared_needs, []),
           connection: Keyword.get(opts, :connection)
         }}

      as_root? = Keyword.get(opts, :as_root, false)

      slot = if not as_root?, do: slot_key(opts)
      decision = %{entry: entry, reference: reference, need: need, slot: slot}

      outcome =
        if as_root?,
          do: Prima.Authority.Transition.step(authority, :call, target),
          else: Sanctum.Authority.step(ctx.instance, authority, :call, target, {:guarded, slot})

      case outcome do
        {:child, child} -> {:ok, Map.merge(decision, %{authority: child, bound?: true})}
        {:child_zero, zero} -> {:ok, Map.merge(decision, %{authority: zero, bound?: false})}
        {:deny, reason} -> {:error, {:invoke_denied, reason}}
        {:invalid, reason} -> {:error, {:invoke_invalid, reason}}
      end
    end
  end

  # The key a child's slot is held under: its charge's id, else one of its
  # own for a child under no attempt.
  defp slot_key(opts) do
    case Keyword.get(opts, :charge) do
      %{id: id} -> id
      nil -> Prima.UUID7.generate_id("slot")
    end
  end

  # The storage root the entry registry projects (`Prima.EntryPath`).
  @entries_root hd(Prima.EntryPath.base_prefix())

  @doc """
  The registry row for `reference` in the context's athanor, with string
  keys, and its canonical reference (the row's `entry_ref`):
  `{:ok, entry_ref, entry}`. Its kind is its reference's letter. A row read from the
  registry is cached for five minutes under the athanor and the
  reference, beside the projection epoch the athanor's entry
  registry had acknowledged before the row was read
  (`Compendium.acknowledged_projection_epoch/3`, after its barrier); a
  cached row answers only a read that finds that epoch still standing, so
  a delete, a republish or a re-pull on any server of the CYFR is a miss
  here from the read after it. An unresolvable reference answers
  Compendium's own refusal (`{:not_found, {:entry, reference}}` for
  one the registry does not hold), and a registry whose epoch cannot be
  read answers that refusal.
  """
  @spec inspect_entry(Context.t(), String.t()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def inspect_entry(%Context{} = ctx, reference) do
    cache_key = Arca.Cache.Keys.entry_meta(Sanctum.Context.actor(ctx), reference)

    with {:ok, epoch} <- Compendium.acknowledged_projection_epoch(ctx, @entries_root) do
      case Arca.Cache.get(cache_key) do
        {:ok, {^epoch, cached}} ->
          {:ok, entry_ref(cached), cached}

        _stale_or_absent ->
          case Compendium.inspect_entry(ctx, reference) do
            {:ok, entry} ->
              Arca.Cache.put(cache_key, {epoch, entry}, :timer.minutes(5))
              {:ok, entry_ref(entry), entry}

            {:error, reason} ->
              {:error, reason}
          end
      end
    end
  end

  # The canonical reference an inspected row answers
  # (`Compendium.inspect_entry/2`).
  defp entry_ref(entry), do: entry["entry_ref"]

  @doc """
  Admit one run of `reference` with `input`, its call document
  (`Prima.Call`), in `ctx`, under `opts[:authority]`.

  In order: this opening must believe it holds the lease, from its
  cached standing alone (`Arca.ControlPlane.held?/0`, a fast path that
  refuses `{:error, :control_plane_lost}` with no query) and must not be
  closing (`Cyfr.Instances.Gate.state/1`, refused `{:error, :closing}`
  with nothing written); the input must
  be a call document, exactly `function`, a canonical function name, and
  `args`, an object, refused `{:invalid_argument, sentence}` with no row;
  it must nest no deeper than `Prima.RunnerControl.max_input_depth/0`, the
  most a runner reads, refused with no row; the run's grant
  is read — a root's athanor standing now, a child's its parent's stored stamp —
  and one that does not stand refuses with no row
  (`{:error, :not_standing}`); a version-less reference is resolved to
  the pinned one; the registry row must be a reagent's, its reference's
  letter `r` (a tincture is never run here, refused
  `{:invalid_reference, sentence}` with no row); the row's release
  digest, a root's or a child's, must re-derive from its digest and
  manifest, as each node of a root's static graph must when its consent
  loads (refused `{:corrupt, {:entry_graph, ref}}` with no row, `ref` its
  own reference); the node's consented timeout must parse; the input's
  bytes (`Prima.Call.encode/1`) must fit the node's `max_request_size`;
  the node's rate bucket (and, for a public profile, the profile's and
  the caller's address buckets) must have room;
  the policy consultation is recorded; the bytes must match the registry
  digest and their attestation must satisfy `opts[:verify]` and the
  signed-pulls setting; the row is admitted with its barriers, the last
  of which is the member's slot, verified on the database in the
  admitting transaction; and the attempt opens, owned by the calling
  process.

  Options: `:authority` (required — admitting without one raises, and the
  raise closes the row failed), `:verify`, `:execution_id`,
  `:parent_execution_id`, `:child_key` (the key the parent's runner minted
  for this child, which the row carries), `:root_execution_id`,
  `:profile_id`, `:retention_class`, `:retained_input`, `:schedule_id`,
  `:turn_id` (the turn of Aqua's a root runs for, which its row names)
  and `:read_threads` (that turn's, which the root is seeded with),
  `:caller` (the tincture or webhook a root records as its caller, which
  only its ingress hands in: `Opus.Record.new/4`), `:activation_stamp`,
  `:activation_digest`, `:dep_ref`, `:need`, `:client_ip`, the barriers
  `:charge`, `:step` (`%{id, generation}`, the loop step a child or a
  turn's root is bound to), `:occurrence_id` and `:parent_attempt` (the attempt
  of `:parent_execution_id` a child is admitted under), `:step_spans`,
  and what the attempt is opened with
  (`Opus.Attempt.open/1`): `:service_id` and `:boot_id` (the
  worker service the run is dispatched to and the boot of it dispatch
  selected, which are also the row's and the assignment's), `:worker`
  (that worker service's `Prima.WorkerAPI` module) and `:held_invoke` (the
  key of the charged invoke-budget slot of a child that the calling
  process holds, with `:charge` naming its row).

  Answers `{:ok, admitted}`. A reference that cannot be resolved, or is
  not a reagent's, answers `{:error, reason}` with no row. A row an admission barrier
  refuses (`Arca.Execution.barrier_refusal?/1`) — an expired hold, a
  superseded step, an occurrence not claimed, a child whose parent
  attempt no longer owns its running parent, or a member whose slot the
  database no longer names (`:not_owner`) — is not written, and the
  refusal is answered (`Opus.Close.barred/1`) with no lifecycle
  telemetry: nothing may run, or be recorded, past a barrier. A child
  whose `child_key` another child of the same parent already carries is
  refused the same way, `{:error, :duplicate_child_key}`, for the caller
  to answer with that child (`Arca.Execution.child_by_key/3`). Any other
  later refusal closes the row failed first and answers what
  `Opus.Close.fail/3` answers.

  The context the run is admitted with, which its row, its close and its
  attempt carry on, holds no `approved_entry` (`Sanctum.Context`): a
  launch's is compared where its root is loaded (`authority_for/4`) and
  consumed here.
  """
  @spec admit(Context.t(), String.t(), map(), keyword()) :: {:ok, admitted()} | {:error, term()}
  def admit(%Context{} = ctx, reference, input, opts)
      when is_binary(reference) and is_map(input) and is_list(opts) do
    # Every road into the engine — root, child, cron, webhook — is admitted
    # here, so a member that holds no slot admits nothing. This
    # term read is the fast path only: the admitting transaction verifies
    # the slot on the database and refuses `:not_owner` as a barrier.
    #
    # A closing opening admits nothing either, with nothing written: the
    # attempt a run opens would be refused its ticket (`Opus.Attempt`).
    cond do
      not Arca.ControlPlane.held?(ctx.instance) -> {:error, :control_plane_lost}
      Cyfr.Instances.Gate.state(ctx.instance) == :closing -> {:error, :closing}
      true -> admit_held(ctx, reference, input, opts)
    end
  end

  defp admit_held(ctx, reference, input, opts) do
    ctx = if ctx.request_id, do: ctx, else: %{ctx | request_id: Prima.UUID7.request_id()}
    # A launch's entry was compared where its root was loaded;
    # the context the run carries on (its row, its close, its attempt and
    # so its chain, its children and its calls) holds none, so nothing
    # later in the run compares against it.
    #
    # A launch's stamp seeds the root's row and is cleared the
    # same way: it reaches the record as an option taken off the
    # context here alone, never from the caller's options.
    launch = if is_nil(opts[:parent_execution_id]), do: ctx.launch
    ctx = %{ctx | approved_entry: nil, launch: nil}
    opts = opts |> Keyword.delete(:launch) |> launch_opts(launch)
    admit_owned(ctx, reference, input, opts)
  end

  defp admit_owned(ctx, reference, input, opts) do
    with {:ok, call} <- call_document(input),
         :ok <- check_input_depth(input),
         {:ok, grant} <- grant(ctx, opts),
         {:ok, pinned, resolution} <- resolve(ctx, reference),
         {:ok, entry_ref, entry} <- inspect_entry(ctx, pinned),
         :ok <- reagent(entry_ref),
         :ok <- intact(ctx, entry_ref, entry, opts) do
      record = new_record(ctx, pinned, call, opts, entry, resolution)

      Prima.LoggerContext.set_execution_id(record.id)

      run = %{
        ctx: ctx,
        reference: pinned,
        entry: entry,
        entry_ref: entry_ref,
        opts: opts,
        close: %Close{
          ctx: ctx,
          record: record,
          step_spans: opts[:step_spans],
          setup_stream: opts[:root_execution_id] || opts[:parent_execution_id],
          signature_verified: entry["signature_verified"] || false,
          admission:
            opts
            |> Keyword.take([
              :retained_input,
              :charge,
              :step,
              :parent_attempt,
              :occurrence_id,
              :service_id,
              :boot_id
            ])
            |> Keyword.merge(
              grant: grant,
              retention_class: opts[:retention_class] || Record.default_retention_class(ctx),
              reservation: reservation(opts),
              consent_id: root_consent(opts)
            )
        }
      }

      with {:ok, run} <- stage(run, &enforce_policy(&1, call)),
           {:ok, run} <- stage(run, &fetch_and_verify/1),
           {:ok, run} <- stage(run, &admit_row/1),
           {:ok, admitted} <- stage(run, &open_attempt(&1, input)) do
        {:ok, admitted}
      else
        {:error, run, reason} ->
          if reason == :duplicate_child_key or Arca.Execution.barrier_refusal?(reason),
            do: Close.barred(reason),
            else: Close.fail(run.close, [], reason)
      end
    end
  end

  # The standing the run is admitted under, before anything is resolved: a
  # root's athanor as it stands now, a child's parent's stored stamp
  # (`Opus.Record.inherited_grant/3`). The admission transaction checks
  # it again under the database's write lock.
  defp grant(ctx, opts) do
    case opts[:parent_execution_id] do
      nil -> Sanctum.ExecutionStanding.capture(ctx)
      parent -> Record.inherited_grant(ctx.instance, ctx.athanor_id, parent)
    end
  end

  # Each stage answers its refusal with the run it was given, a raise
  # included, so a refusal closes the row as far as the run got: admitted
  # or not.
  defp stage(run, fun) do
    case fun.(run) do
      {:error, reason} -> {:error, run, reason}
      ok -> ok
    end
  rescue
    exception -> {:error, run, Close.exception_message(exception, __STACKTRACE__)}
  end

  defp resolve(ctx, reference) do
    case Compendium.resolve(ctx, reference) do
      {:ok, pinned, %{was_resolved: true} = meta} ->
        {:ok, pinned, %{resolved_from: reference, resolver_digest: meta[:digest]}}

      {:ok, pinned, _metadata} ->
        {:ok, pinned, %{}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The row a run is admitted from is the one its assignment is signed
  # from, its count of libraries among it, so its release digest must
  # re-derive from its digest and manifest (`Compendium.release_integrity/1`),
  # the check the consent loader makes of each node of a root's static
  # graph. A dynamic child lies outside that graph, so the row is checked
  # here for every run, root and child alike; one that does not re-derive
  # raises the root's integrity alarm (`Sanctum.Consent.Loader.integrity_alarm/2`),
  # by the executions the run is admitted under, and is the run's damaged
  # graph of reagents.
  defp intact(ctx, entry_ref, entry, opts) do
    case Compendium.release_integrity(activation_row(entry)) do
      :ok ->
        :ok

      :mismatch ->
        :ok =
          Sanctum.Consent.Loader.integrity_alarm([entry_ref], %{
            athanor_id: ctx.athanor_id,
            root_execution_id: opts[:root_execution_id],
            parent_execution_id: opts[:parent_execution_id]
          })

        {:error, {:corrupt, {:entry_graph, entry_ref}}}
    end
  end

  # A run's input is its call document, read as it crosses into the
  # engine: exactly a canonical `function` and an object of `args`
  # (`Prima.Call`). Nothing here reads the function's types; the runner
  # converts the args and refuses a misfit with its path.
  defp call_document(%{"function" => function, "args" => args} = input)
       when map_size(input) == 2 do
    case Prima.Call.new(function, args) do
      {:ok, call} ->
        {:ok, call}

      {:error, :function} ->
        {:error, {:invalid_argument, "Invalid function: not a canonical function name"}}

      {:error, :args} ->
        {:error, {:invalid_argument, "Invalid args: the arguments are an object"}}
    end
  end

  defp call_document(_input),
    do:
      {:error,
       {:invalid_argument, "Invalid input: a run's input is exactly its function and its args"}}

  # Only a reagent runs here: a tincture runs in its frame, never on a
  # runner, so its reference admits nothing.
  defp reagent(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %Prima.EntryRef{kind: "r"}} ->
        :ok

      {:ok, %Prima.EntryRef{}} ->
        {:error, {:invalid_reference, "#{reference} is not a reagent, and only a reagent runs"}}

      {:error, reason} ->
        {:error, {:invalid_reference, reason}}
    end
  end

  defp new_record(ctx, reference, call, opts, entry, resolution) do
    record_opts =
      [
        function: call["function"],
        parent_execution_id: opts[:parent_execution_id],
        child_key: opts[:child_key],
        root_execution_id: opts[:root_execution_id],
        # A child walks its parent's authority and roots no profile of its
        # own, so it records none.
        profile_id: opts[:profile_id],
        schedule_id: opts[:schedule_id],
        # A root a turn started names its turn and is seeded with the
        # turn's read threads; a child is given its parent's where it is
        # admitted (`Arca.Execution.admit/3`).
        turn_id: if(is_nil(opts[:parent_execution_id]), do: opts[:turn_id]),
        read_threads: opts[:read_threads]
      ]
      |> maybe_put(:execution_id, opts[:execution_id])
      |> maybe_put(:launch, opts[:launch])
      |> maybe_put(:caller, opts[:caller])

    ctx
    |> Record.new(reference, call, record_opts)
    |> Map.merge(resolution)
    |> stamp_activation(ctx, entry, opts)
  end

  # The consent revision a root's authority was loaded at; a child, like
  # its profile, records none.
  defp root_consent(opts) do
    case {opts[:parent_execution_id], opts[:authority]} do
      {nil, %Authority{consent_id: consent_id}} -> consent_id
      _child_or_none -> nil
    end
  end

  # A root mints its invocation reservation at admission, from the budget
  # its authority was minted with; a child charges its root's. A root is a
  # run with no parent, whether or not its caller named it its own root (a
  # stream does, so its events are its own).
  defp reservation(opts) do
    case {opts[:parent_execution_id], opts[:authority]} do
      {nil, %Authority{budget: %Authority.Budget{id: id, cap: cap}}} -> %{budget_id: id, cap: cap}
      _ -> nil
    end
  end

  # The code that actually ran. A root records the full node ->
  # release-digest map; a child's graph is a subgraph of its root's, so a
  # child under an authority records only its root's digest, and any other
  # child records nothing. An activation that cannot be resolved or encoded
  # records nothing and never fails the run.
  defp stamp_activation(record, ctx, entry, opts) do
    cond do
      # An authority-rooted execution resolved and verified its activation
      # in the consent loader; the row records what was authorized.
      stamp = opts[:activation_stamp] ->
        case Compendium.encode_activation_graph(stamp.activation_graph) do
          {:ok, encoded} ->
            %{record | activation_digest: stamp.activation_digest, activation_graph: encoded}

          {:error, _} ->
            record
        end

      digest = opts[:activation_digest] ->
        %{record | activation_digest: digest}

      is_nil(opts[:parent_execution_id]) ->
        with {:ok, %{digest: digest, graph: graph}} <-
               Compendium.resolve_activation(ctx, activation_row(entry)),
             {:ok, encoded} <- Compendium.encode_activation_graph(graph) do
          %{record | activation_digest: digest, activation_graph: encoded}
        else
          {:error, _reason} -> record
        end

      true ->
        record
    end
  rescue
    e ->
      Logger.debug(
        "[Opus.Admission] activation not recorded: #{Prima.LogFilter.exception_message(e)}"
      )

      record
  end

  # Capability was computed once at consent time and frozen into the
  # authority: limits come from the current node, resources from the
  # current edge, and nothing is re-resolved here. A missing authority is
  # a caller bug and raises rather than running with ambient permissions.
  defp enforce_policy(run, input) do
    case run.opts[:authority] do
      %Authority{} = authority ->
        enforce_authority(run, authority, input)

      other ->
        raise ArgumentError,
              "execution without an authority is not a thing: #{Prima.LoggerContext.shape(other)}"
    end
  end

  defp enforce_authority(run, authority, input) do
    limits = Authority.limits(authority)
    edge = edge_resources(authority)

    # An unparseable consented timeout refuses the run: a default would run
    # the node under a ceiling nobody consented to.
    with {:ok, timeout_ms} <- node_timeout_ms(limits, run.entry_ref, authority),
         {:ok, timeout_ms, deadline} <- within_parent_deadline(run, timeout_ms),
         :ok <- check_input_size(run, input, limits),
         :ok <- check_rate(run, run.entry_ref, limits),
         :ok <- check_public_rate_buckets(run, authority, limits) do
      Sanctum.Policy.Enforcement.record(
        Map.merge(
          %{
            ctx: run.ctx,
            entry_ref: run.entry_ref,
            event_type: :policy_consultation,
            decision: :allowed,
            execution_id: run.close.record.id,
            host_policy_snapshot: host_policy(edge, limits)
          },
          authority_audit(run, authority)
        )
      )

      {:ok,
       run
       |> Map.merge(%{limits: limits, edge: edge, timeout_ms: timeout_ms, deadline: deadline})
       |> put_in([:close, Access.key!(:limits)], limits)}
    end
  end

  # A consented timeout that does not parse is a damaged profile row:
  # nothing the caller can change, and no default stands in for it.
  defp node_timeout_ms(limits, entry_ref, authority) do
    case Prima.Limits.timeout_ms(limits) do
      {:ok, ms} ->
        {:ok, ms}

      {:error, reason} ->
        Logger.error(
          "[Opus.Admission] the consented timeout for #{entry_ref} does not parse: " <>
            reason
        )

        {:error, {:corrupt, {:profile, authority.profile_id}}}
    end
  end

  # A child's timeout is the smaller of its own consented timeout and what
  # remains of its parent's subtree deadline, and its deadline is the
  # parent's at most, so no descendant outlives the subtree; a parent whose
  # deadline has passed admits nothing. One clock read decides both.
  defp within_parent_deadline(run, timeout_ms) do
    now = System.system_time(:millisecond)

    case run.opts[:parent_deadline] do
      nil ->
        {:ok, timeout_ms, now + timeout_ms}

      parent_deadline when is_integer(parent_deadline) ->
        remaining = parent_deadline - now

        if remaining > 0,
          do: {:ok, min(timeout_ms, remaining), min(now + timeout_ms, parent_deadline)},
          else: {:error, {:timeout, :parent_deadline}}
    end
  end

  # Runtime facts; attribution is joined from the immutable consent rows on
  # read.
  defp authority_audit(run, %Authority{} = authority) do
    %{
      consent_id: authority.consent_id,
      activation_digest: run.opts[:activation_digest],
      dep_ref: run.opts[:dep_ref],
      need: run.opts[:need],
      cursor_state: cursor_state(authority.cursor),
      chain: authority.chain,
      value_source: value_source(authority.resources)
    }
  end

  defp edge_resources(%Authority{resources: %Edge{} = edge}), do: edge
  defp edge_resources(%Authority{resources: :none}), do: nil

  defp cursor_state({:bound, node}), do: "bound:" <> node
  defp cursor_state(:unbound), do: "unbound"

  defp value_source(%Edge{vault: %{entry_id: entry_id}}),
    do: Prima.VaultRef.build(entry_id)

  defp value_source(_resources), do: nil

  # The enforced edge and limits, for forensic replay of what a run was
  # allowed to do. The key names are stable serialization labels that audit
  # consumers read.
  defp host_policy(edge, %Prima.Limits{} = limits) do
    %{
      allowed_domains: Edge.domains(edge),
      rate_limit: limits.rate_limit,
      max_memory_bytes: limits.max_memory_bytes,
      timeout: limits.timeout,
      allowed_tools: Edge.tools(edge),
      allowed_paths: Edge.paths(edge),
      allowed_actions: Edge.actions(edge)
    }
  end

  # The runner reads an input no deeper than this, so an input nesting
  # deeper is refused here, before a runner is taken for it. The walk
  # stops at the first level past the bound.
  @max_input_depth Prima.RunnerControl.max_input_depth()

  defp check_input_depth(input) do
    if within_depth?([input], 1),
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "Input nests arrays and objects deeper than #{@max_input_depth} levels, " <>
            "the most a run's input may nest"}}
  end

  defp within_depth?([], _level), do: true
  defp within_depth?(_values, level) when level > @max_input_depth, do: false

  defp within_depth?(values, level) do
    values
    |> Enum.flat_map(fn
      value when is_map(value) -> Map.values(value)
      value when is_list(value) -> value
      _scalar -> []
    end)
    |> Enum.filter(&(is_map(&1) or is_list(&1)))
    |> within_depth?(level + 1)
  end

  # The input's bytes are its call document's (`Prima.Call.encode/1`): the
  # bytes the runner reads, whose digest its assignment signs.
  defp check_input_size(run, call, %Prima.Limits{max_request_size: max_size}) do
    case Prima.Call.encode(call) do
      {:ok, input_json} when byte_size(input_json) > max_size ->
        size = byte_size(input_json)

        Sanctum.Policy.Enforcement.record(%{
          ctx: run.ctx,
          entry_ref: run.entry_ref,
          event_type: :request_size,
          decision: :denied,
          decision_reason: "input size #{size} bytes exceeds maximum #{max_size} bytes"
        })

        {:error,
         {:invalid_argument, "Input size (#{size} bytes) exceeds maximum (#{max_size} bytes)"}}

      {:ok, _input_json} ->
        :ok

      # The encoder's own message can quote the value it refused.
      {:error, _reason} ->
        {:error, {:invalid_argument, "Input must be JSON-serializable"}}
    end
  end

  # A public profile's run draws on two more buckets: per caller address for
  # fairness, and per (profile, node) so an address-hopping crowd cannot
  # multiply the credential and spend exposure. An owner profile's run
  # draws on the node bucket alone.
  defp check_public_rate_buckets(run, %Authority{profile_kind: :public} = authority, limits) do
    node = run.entry_ref
    ip = run.opts[:client_ip] || "unknown"

    with :ok <- check_rate(run, "pub:#{authority.profile_id}:#{node}", limits) do
      check_rate(run, "pub:#{authority.profile_id}:#{node}:#{ip}", limits)
    end
  end

  defp check_public_rate_buckets(_run, _authority, _limits), do: :ok

  # Buckets key on the {athanor, bucket} pair, so every credential of an
  # athanor shares them, in the CYFR's file, which is where the count
  # lives. A rate authority that cannot answer refuses: a configured
  # limit must be enforceable. A refusal of the limit is recorded as a
  # policy denial of the run's reagent, naming the bucket that refused.
  defp check_rate(run, bucket, %Prima.Limits{} = limits) do
    case Opus.Rates.check(Context.actor(run.ctx), bucket, %{rate_limit: limits.rate_limit}) do
      {:ok, _remaining} ->
        :ok

      {:error, :rate_limited, retry_after} ->
        record_rate_denial(run, bucket, "rate limit exceeded (retry in #{retry_after}ms)")
        {:error, {:rate_limited, div(retry_after, 1000)}}

      {:error, :unavailable} ->
        Logger.error(
          "[Opus.Admission] the rate authority could not answer — " <>
            "failing CLOSED (denying) for #{bucket}."
        )

        record_rate_denial(run, bucket, "rate authority unavailable (fail closed)")
        {:error, :unavailable}

      {:error, reason} ->
        Logger.error(
          "[Opus.Admission] the rate check for #{bucket} failed: #{inspect(reason)} — " <>
            "failing CLOSED (denying)."
        )

        {:error, :unavailable}
    end
  end

  defp record_rate_denial(run, bucket, reason) do
    Sanctum.Policy.Enforcement.record(%{
      ctx: run.ctx,
      entry_ref: run.entry_ref,
      event_type: :rate_limit,
      decision: :denied,
      decision_reason: "#{reason}, bucket #{bucket}"
    })
  end

  # The bytes are fetched by the registry digest and verified on their way
  # into the cache (`Opus.Artifacts`), then their attestation is
  # checked. The runner fetches them again by the same digest.
  defp fetch_and_verify(run) do
    digest = run.entry["digest"]

    with :ok <- artifact(run, digest),
         :ok <- verify_attestation(run) do
      record = %{
        run.close.record
        | reference_digest: digest,
          host_policy: host_policy(run.edge, run.limits)
      }

      {:ok, put_in(run, [:close, Access.key!(:record)], record)}
    end
  end

  defp artifact(run, digest) do
    case Artifacts.fetch(run.ctx, digest, run.reference) do
      {:ok, _bytes} ->
        :ok

      {:error, :blob_not_found} ->
        {:error, {:not_found, {:blob, digest}}}

      {:error, {:corrupt, {:artifact, _digest}}} = corrupt ->
        corrupt

      {:error, reason} ->
        Logger.error(
          "[Opus.Admission] the bytes of #{run.reference} could not be fetched: " <>
            inspect(reason)
        )

        {:error, :unavailable}
    end
  end

  # Every run's recorded attestation is checked. The signed-pulls setting
  # decides whether unsigned OCI code runs; a signer mismatch and an
  # unclassifiable source always refuse.
  defp verify_attestation(run) do
    {identity, issuer} = pinned_signer(run.opts[:verify])

    case Attestation.attestation(run.entry) do
      :unsigned when not is_nil(identity) or not is_nil(issuer) ->
        attestation_failed(
          run,
          :pinned_signer_unverified,
          "a signer was pinned, but the reagent was pulled without signature verification"
        )

      :unsigned ->
        if Cyfr.RuntimeConfig.require_signed_pulls?() do
          attestation_failed(
            run,
            :signed_pulls_required,
            "it was pulled without signature verification and this server requires " <>
              "signed pulls (CYFR_REQUIRE_SIGNED_PULLS)"
          )
        else
          note_unsigned_execution(run)
        end

      attested when attested in [:trusted, :signed] ->
        verify_signer(run, identity, issuer)

      {:unknown_source, _} ->
        {:error, reason} = Attestation.verify(run.entry, identity, issuer)
        attestation_failed(run, :unknown_source, reason)
    end
  end

  defp verify_signer(run, identity, issuer) do
    case Attestation.verify(run.entry, identity, issuer) do
      :ok -> :ok
      {:error, reason} -> attestation_failed(run, :signer_mismatch, reason)
    end
  end

  # The caller reads the table's one sentence; the operator reads which
  # check refused and why, here.
  defp attestation_failed(run, what, detail) do
    Logger.warning(
      "[Opus.Admission] signature verification of #{run.reference} failed: #{detail}"
    )

    {:error, {:attestation_failed, what}}
  end

  defp pinned_signer(verify) when is_map(verify), do: {verify["identity"], verify["issuer"]}

  defp pinned_signer(_), do: {nil, nil}

  # Running unsigned code is the operator's posture, made visible where a
  # refusal would have been.
  defp note_unsigned_execution(run) do
    Logger.warning(
      "[Opus.Admission] executing #{run.reference} with no verified signature " <>
        "(CYFR_REQUIRE_SIGNED_PULLS is off)"
    )

    :telemetry.execute(
      [:cyfr, :opus, :execution, :unsigned],
      %{count: 1},
      %{reference: run.reference, athanor_id: run.ctx.athanor_id}
    )

    :ok
  end

  # The opening the run is admitted for is read once, here: the admission
  # verifies it in its own transaction (`Arca.Execution.admit/2`: the
  # holder of an attempt held here, the claimant of a dispatched one), and
  # the attempt acts for that same activation, never for one read again
  # after the commit. With no opening acting the run is refused as a lost
  # slot, with nothing written.
  defp admit_row(run) do
    with {:ok, activation} <- acting(run.ctx.instance),
         :ok <-
           Record.write_started(
             run.ctx,
             run.close.record,
             held_by(run.close.admission, activation)
           ) do
      Telemetry.execute_start(run.close.record)

      {:ok,
       run |> put_in([:close, Access.key!(:started)], true) |> Map.put(:activation, activation)}
    end
  end

  defp acting(instance) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, activation} -> {:ok, activation}
      :none -> {:error, :not_owner}
    end
  end

  defp held_by(admission, activation) do
    if Keyword.get(admission, :service_id),
      do: Keyword.put(admission, :claimant, activation),
      else: Keyword.put_new(admission, :boot_id, activation)
  end

  # The attempt opens last, once nothing after it can refuse the run.
  defp open_attempt(run, input) do
    record = run.close.record
    root_execution_id = run.opts[:root_execution_id] || record.id

    opened =
      Attempt.open(
        execution_id: record.id,
        attempt: record.attempt,
        call_id: record.admitted.call_id,
        ctx: run.ctx,
        authority: run.opts[:authority],
        entry_ref: run.entry_ref,
        need: run.opts[:need],
        limits: run.limits,
        close: run.close,
        grant: Keyword.fetch!(run.close.admission, :grant),
        stream_id: if(root_stream?(run), do: root_execution_id, else: record.id),
        budget_id: root_execution_id,
        root_execution_id: root_execution_id,
        declared_needs: declared_needs(run),
        activation_digest: activation_digest(run),
        step_spans: run.opts[:step_spans],
        worker: run.opts[:worker],
        service_id: run.opts[:service_id],
        boot_id: run.opts[:boot_id] || run.activation,
        activation: run.activation,
        deadline: run.deadline,
        digest: run.entry["digest"],
        # The release admitted, as the row the executable was selected from
        # names it: what a question the run asks is bound to.
        release_digest: run.entry["release_digest"],
        held_invoke: run.opts[:held_invoke],
        charge: if(run.opts[:held_invoke], do: run.opts[:charge]),
        # What the attempt's assignment is signed from, kept so a child
        # admitted under a key can be handed to its runner again.
        assignment: assignment(run, input)
      )

    case opened do
      {:ok, pid} ->
        {:ok,
         %{
           execution_id: record.id,
           attempt: pid,
           assignment: assignment(run, input),
           timeout_ms: run.timeout_ms,
           close: run.close
         }}

      {:error, reason} ->
        Logger.error("[Opus.Admission] attempt of #{record.id} did not open: #{inspect(reason)}")

        {:error,
         if(reason in [:outcome_unknown, :closing, :control_plane_lost],
           do: reason,
           else: :unavailable
         )}
    end
  end

  # What the run's assignment is signed from. The declared needs and the
  # activation digest are the resolver's, from the manifest the host
  # fetched, never the guest's. So is the count of libraries composed into
  # the reagent: the pins of the row's manifest, which registration
  # proved against this row's bytes before it wrote the row
  # (`Prima.Manifest.Embeds.verify/2`), read from the same row as the
  # digest the runner fetches by, whose release digest admission
  # verified (`intact/2`). None is no member.
  defp assignment(run, input) do
    reagent = %{
      ref: run.entry_ref,
      digest: run.entry["digest"],
      declared_needs: declared_needs(run),
      activation_digest: activation_digest(run)
    }

    %{
      ctx: run.ctx,
      record: run.close.record,
      authority: run.opts[:authority],
      reagent: with_libraries(reagent, libraries(run)),
      input: input,
      timeout_ms: run.timeout_ms,
      deadline: run.deadline,
      step: run.opts[:step],
      service: run.opts[:service_id],
      boot: run.opts[:boot_id] || run.activation
    }
  end

  defp activation_digest(run),
    do: run.opts[:activation_digest] || run.close.record.activation_digest

  defp libraries(run), do: run |> manifest() |> Prima.Manifest.Embeds.from_manifest() |> length()

  defp with_libraries(reagent, 0), do: reagent
  defp with_libraries(reagent, count), do: Map.put(reagent, :libraries, count)

  # The needs a manifest declares name the reagent's own dependency roles
  # — the caller's vocabulary, never the callee's. Sorted for stability.
  defp declared_needs(run) do
    run
    |> manifest()
    |> Map.get("needs", %{})
    |> Map.keys()
    |> Enum.sort()
  end

  # A run whose manifest names a dependency or a tool has its events on its
  # root's stream, which the caller watching the whole run subscribes to;
  # any other run's go on its own (`Prima.Manifest.declares_dependencies?/1`,
  # `declares_tools?/1`).
  defp root_stream?(run) do
    manifest = manifest(run)
    Prima.Manifest.declares_dependencies?(manifest) or Prima.Manifest.declares_tools?(manifest)
  end

  # A manifest that does not decode declares nothing. The line names the
  # reagent, never the manifest's bytes.
  defp manifest(run) do
    case Prima.Manifest.decode_strict(run.entry["manifest"]) do
      {:ok, manifest} ->
        manifest

      {:error, :malformed_manifest} ->
        Logger.warning("[Opus.Admission] manifest malformed: #{run.entry_ref}")
        %{}
    end
  end

  defp load(ctx, reference, select, pinned, opts) do
    with {:ok, name_ref} <- name_level(reference),
         {:ok, entries} <- read_profiles(ctx, name_ref),
         {:ok, candidates} <- RootSelect.candidates(entries, pinned),
         {:ok, profile} <- select.(candidates),
         {:ok, _ref, entry} <- inspect_entry(ctx, reference),
         {:ok, authority, stamp} <-
           ctx
           |> approved_root(load_authority(ctx, profile, entry, opts))
           |> at_revision(opts[:consent_id]) do
      {:ok, %{authority: authority, stamp: stamp, profile: profile}}
    end
  end

  # A retry roots only at the consent revision its failed run rooted at
  # (`execution.retry`, `:consent_id`): a grant changed since is not the
  # one the person ran it under, so it is refused before anything starts.
  defp at_revision(loaded, nil), do: loaded

  defp at_revision({:ok, authority, _stamp} = loaded, consent_id) when is_binary(consent_id) do
    if authority.consent_id == consent_id, do: loaded, else: {:error, :retry_grant_moved}
  end

  defp at_revision(refused, _consent_id), do: refused

  # A launch roots only on the account its decision
  # resolved (the context's `approved_entry`, which `Aqua.Launch` alone
  # sets), judged on the loader's own answer: the same read of the head
  # that picked the root's named binding, with none between. The root's
  # binding must name that entry under the name its binding stored.
  # Another entry, another stored name, a vault that binds none, or a name
  # the ingress no longer binds at all (`:connection_not_granted` from the
  # pick) is the same stale launch, refused before anything starts.
  defp approved_root(%Context{approved_entry: nil}, loaded), do: loaded

  defp approved_root(%Context{approved_entry: approved}, {:ok, authority, _stamp} = loaded) do
    if approved_binding?(authority, approved),
      do: loaded,
      else: {:error, :approved_entry_moved}
  end

  defp approved_root(_ctx, {:error, :connection_not_granted}), do: {:error, :approved_entry_moved}
  defp approved_root(_ctx, refused), do: refused

  # The binding's key spells the name it was stored under
  # (`Prima.Authority.Blob.binding_key/3`), compared exactly: a name the
  # head now stores in another case is another stored name.
  defp approved_binding?(
         %Authority{resources: %Edge{vault: %{entry_id: entry, binding_key: key}}},
         %{entry: entry, name: name}
       ),
       do: match?({:ok, {_node, _edge, ^name}}, Blob.parse_binding_key(key))

  defp approved_binding?(_authority, _approved), do: false

  defp read_profiles(ctx, name_ref) do
    case Sanctum.Consent.profiles(ctx, name_ref) do
      {:ok, entries} -> {:ok, entries}
      {:error, :unavailable} -> {:error, {:unavailable, "Consent profiles"}}
      {:error, _no_tenant} = refusal -> refusal
    end
  end

  defp name_level(reference) do
    case Prima.EntryRef.to_name_ref(reference) do
      {:ok, name_ref} -> {:ok, name_ref}
      {:error, reason} -> {:error, {:invalid_reference, reason}}
    end
  end

  # The need travels in a guest request, so its grammar is checked before it
  # touches edge-key composition: non-empty, no separator. nil stays nil —
  # the transition relation owns the omission rules.
  defp validate_need(nil), do: {:ok, nil}
  defp validate_need(""), do: {:ok, nil}

  defp validate_need(need) when is_binary(need) do
    if String.contains?(need, "|") do
      {:error, {:invalid_need, need}}
    else
      {:ok, need}
    end
  end

  defp validate_need(other), do: {:error, {:invalid_need, other}}

  # The registry row an activation is resolved from, atom-keyed as
  # `Compendium.Activation` reads a row, taken from the string-keyed answer
  # of `inspect_entry/2`.
  defp activation_row(entry) do
    %{
      name: entry["name"],
      publisher: entry["publisher"],
      kind: entry["kind"],
      digest: entry["digest"],
      release_digest: entry["release_digest"],
      manifest: entry["manifest"]
    }
  end

  defp load_authority(ctx, profile, entry, opts) do
    with {:ok, live} <- live_activation(ctx, entry) do
      # An unchanged live shape permits versionless consent. Derivation failure
      # leaves the shape unknown and requires fresh consent.
      opts =
        Keyword.put_new_lazy(opts, :live_shape_digest, fn ->
          case Sanctum.Consent.ShapeDerivation.live_digest(ctx, profile.source_ref) do
            {:ok, digest} -> digest
            {:error, _} -> nil
          end
        end)

      ctx
      |> Sanctum.Consent.Loader.load_root(
        profile,
        [live: live, shape_diff: shape_diff_fn(ctx, profile)] ++
          Keyword.take(opts, [:live_shape_digest, :budget_id, :connection])
      )
      |> case do
        {:error, reason} ->
          {:error, root_refusal(reason, profile.id, entry_ref(entry))}

        loaded ->
          loaded
      end
    end
  end

  # The root load's answer for the loader's refusal `reason` of the profile
  # `profile_id`, rooting the reagent `source_ref`: its own grant, or the
  # release it runs, read damaged (`Sanctum.Consent.Loader.damage?/1`) is
  # the loader's one reading of that damage
  # (`Sanctum.Consent.Loader.damage_refusal/3`), a reason the router
  # answers typed, in class `corrupt` and its own sentence, never as an
  # outcome that could not be confirmed. Any other reason stands.
  defp root_refusal(reason, profile_id, source_ref) do
    if Sanctum.Consent.Loader.damage?(reason),
      do: Sanctum.Consent.Loader.damage_refusal(reason, profile_id, source_ref),
      else: reason
  end

  # The graph of reagents the loader judges the consent against, or why it
  # cannot be judged, decided before the loader is asked. A graph the
  # store could not give right now (its projection not caught up, or a
  # store that did not answer) is an outage, and one whose stored rows do
  # not hash (a release digest or name that is not text, which only a row
  # written outside the publish path carries) or a node of which holds a
  # stored manifest that does not decode is damage: neither is a setup to
  # make. An incomplete graph is the loader's to judge.
  defp live_activation(ctx, entry) do
    case Compendium.resolve_verified_activation(ctx, activation_row(entry)) do
      {:ok, _} = verified ->
        {:ok, verified}

      {:error, {:incomplete, _}} = incomplete ->
        {:ok, incomplete}

      {:error, outage} when outage in [:projection_unavailable, :unavailable, :database_error] ->
        {:error, {:unavailable, "The graph of reagents this run needs"}}

      {:error, {:invalid_graph, _}} ->
        {:error, {:corrupt, {:entry_graph, entry_ref(entry)}}}

      {:error, {:corrupt, {:manifest, _node_key}}} ->
        {:error, {:corrupt, {:entry_graph, entry_ref(entry)}}}

      # `:no_athanor` among them, which never reaches here: the profile
      # read before it refuses a context with no athanor.
      {:error, _other} ->
        {:ok, {:error, {:incomplete, :invalid_graph}}}
    end
  end

  # Only called when the loader has already decided re-consent is needed,
  # so the delta sheet can show what changed rather than the whole grant.
  # A head that cannot be read shows nothing; the loader's refusal stands.
  defp shape_diff_fn(ctx, profile) do
    fn ->
      case held_diff(ctx, profile.id, profile.source_ref) do
        {:error, {:head, _unread}} -> {:ok, []}
        diff_or_damage -> diff_or_damage
      end
    end
  end

  @doc """
  The head of the grant `profile_id` held against what `source_ref` asks
  for as its closure resolves now (`Sanctum.Consent.ShapeDiff.compute/3`):
  the diff a refusal for re-consent carries, read for a grant that still
  loads too. A head the store cannot give is `{:error, {:head, reason}}`
  (`Sanctum.Consent.head_consent/2`'s reason); a side that cannot be read
  is the diff's own refusal.
  """
  @spec held_diff(Context.t(), String.t(), String.t()) ::
          {:ok, [Sanctum.Consent.ShapeDiff.entry()]} | {:error, term()}
  def held_diff(%Context{} = ctx, profile_id, source_ref)
      when is_binary(profile_id) and is_binary(source_ref) do
    case Sanctum.Consent.head_consent(ctx, profile_id) do
      {:ok, consent} ->
        Sanctum.Consent.ShapeDiff.compute(ctx, source_ref, consent.resolved_policy)

      {:error, reason} ->
        {:error, {:head, reason}}
    end
  end

  # An option is kept only when it carries a value.
  # A launched root runs under its step's pre-minted id, so the loop can
  # read its row whatever the launch answers.
  defp launch_opts(opts, nil), do: opts

  defp launch_opts(opts, %{execution_id: id} = launch) when is_binary(id),
    do: opts |> Keyword.put(:launch, launch) |> Keyword.put_new(:execution_id, id)

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
