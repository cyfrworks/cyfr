# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus do
  @moduledoc """
  How CYFR runs a reagent, follows its events and stops it.

  A run's input is its call document (`Prima.Call`): the canonical name of
  the function it calls and that function's args, in every entry point
  below, an in-chain child's included, and so is a `:retained_input`. A
  completed run answers its output, the reagent's result in its JSON
  form, whatever case it holds (`Opus.Close.complete/3`); only CYFR's own
  error fails it.

  Every way an execution starts is here. `run_root/5` is the external
  ingress: the reference runs under the authority its selected profile's
  consent grants; `start_root/5` roots the same way and answers once the
  run is admitted, a task of its own carrying it to its end.
  `run_root_edge/5` roots at a tincture's profile and runs one of its
  dependencies under that edge. `run_child/5` and
  `admit_child/5` are the in-chain entries: the target runs under the child
  authority the caller's authority steps to, bound or zero. `run_child/5`
  runs it on a worker service and waits for it; `admit_child/5` admits a
  reagent's child for the runner that runs the reagent, which runs it.
  `claim_turn_root/3` takes a turn's root without a guest. Every decision
  is taken before the run is dispatched (`Opus.Dispatch.run/4`,
  `Opus.Dispatch.claim/4`); a refusal runs nothing.

  A root's row records the origin of the context it is started in
  (`Prima.Origin`), which the admission entry that built the context set
  and no option names (`Opus.Record.write_started/3`). A child's row carries
  its parent's, read where it is admitted, so a chain rooted by a
  schedule stays `schedule` however deep it runs.

  A run of a reference is dispatched to the first worker service
  `config :cyfr, :locus_runtime_workers` names that runs the reference and
  answers; with none, `available?/1` is false for the reference and a
  dispatched run answers `{:error, :execution_unavailable}`. `available?/0`
  asks only whether any worker service answers.

  A child's invoke-budget slot is charged by its step
  and held under the guard by the process that dispatches it, with its
  charge row; the child's attempt takes both over and gives them back at its
  terminal write or when it stops, and a child refused before its attempt
  opens gives them back at once.

  An athanor's feeds, the operations its scheduler runs for a canvas to
  read, are read through `feeds/1`.
  """

  use Boundary,
    deps: [Compendium, Cyfr, Sanctum, Arca],
    exports: [
      Brain,
      Browser,
      Host.Children,
      Keys,
      Programs,
      Programs.Definition,
      Programs.Session,
      Programs.StatusRedaction,
      Programs.Words,
      Schedules.Scheduler,
      Supervisor
    ],
    check: [aliases: true]

  alias Prima.Authority
  alias Prima.Authority.{Blob, RootSelect}
  alias Prima.Authority.Blob.Edge

  alias Opus.{
    Admission,
    Assignments,
    Attempt,
    Charge,
    Dispatch,
    Events,
    Record,
    StepSpans,
    TurnRoot
  }

  alias Sanctum.Context

  @typedoc """
  What an event stream is scoped by: anything carrying the `:athanor_id`
  of the athanor that owns the execution — a `Sanctum.Context`, or the
  execution record itself where the viewer's context carries another
  athanor.
  """
  @typedoc """
  Whose event stream: a context, an actor or any map naming the CYFR
  (`instance`) and the athanor (`athanor_id`) that owns the execution.
  """
  @type event_scope ::
          Context.t()
          | Prima.Actor.t()
          | %{
              :instance => Prima.Instance.t(),
              :athanor_id => String.t(),
              optional(atom()) => any()
            }

  @doc "Whether a worker service is configured and answers, and the execution slots are up."
  @spec available?() :: boolean()
  def available? do
    is_pid(Process.whereis(Opus.Slots)) and match?({:ok, _}, Dispatch.worker())
  end

  @doc """
  Whether a run of `reference` has a worker service to go to, and the
  execution slots are up: the selection a dispatched run of it makes
  (`Opus.Dispatch.worker/1`), so a worker service that answers but does
  not run `reference` leaves it unavailable.
  """
  @spec available?(String.t()) :: boolean()
  def available?(reference) when is_binary(reference) do
    is_pid(Process.whereis(Opus.Slots)) and match?({:ok, _}, Dispatch.worker(reference))
  end

  @doc "The service label a run is logged as routed to (`Opus.Provider.service/0`)."
  @spec service() :: String.t()
  def service, do: Opus.Provider.service()

  @doc """
  Root an execution chain under a profile's consent and run `reference`
  with `input`, its call document, under the authority it grants.

  `profile_selector` and the options `:route`, `:live_shape_digest`,
  `:connection` and `:consent_id` are
  `Opus.Admission.authority_for/4`'s: a `:connection` roots the run
  under the named binding its profile's ingress holds under that name, and
  a name the ingress does not bind is `{:error, :connection_not_granted}`
  with nothing run; a `:consent_id` roots it only at that consent
  revision, else `{:error, :retry_grant_moved}` with nothing run.
  Remaining options pass through to `Opus.Dispatch.run/4`.
  """
  @spec run_root(Context.t(), RootSelect.selector(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_root(%Context{} = ctx, profile_selector, reference, input, opts) do
    with {:ok, admitted, _execution_id} <-
           admit_root(ctx, profile_selector, reference, input, opts),
         do: Dispatch.dispatch(admitted)
  end

  @doc """
  Root a run as `run_root/5` does and answer once it is admitted, its row
  written and its attempt open: `{:ok, execution_id}`, or the refusal
  `run_root/5` would answer before it, with nothing run. The run is
  admitted and carried to its end by a task under `Opus.TaskSupervisor`,
  its waiter, as the scheduler's task carries a fired run, so it outlives
  the caller; its outcome is the run's own, on its row and its events. A
  task that cannot be started, or ends before it answers, answers
  `{:error, :execution_unavailable}`.
  """
  @spec start_root(Context.t(), RootSelect.selector(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def start_root(%Context{} = ctx, profile_selector, reference, input, opts) do
    caller = self()
    answer = make_ref()
    logger_metadata = Prima.LoggerContext.capture()

    run = fn ->
      Prima.LoggerContext.restore(logger_metadata)

      case admit_root(ctx, profile_selector, reference, input, opts) do
        {:ok, admitted, execution_id} ->
          send(caller, {answer, {:ok, execution_id}})
          Dispatch.dispatch(admitted)

        refused ->
          send(caller, {answer, refused})
      end
    end

    case Task.Supervisor.start_child(Opus.TaskSupervisor, run) do
      {:ok, pid} -> await_admission(pid, answer)
      {:error, _max_children} -> {:error, :execution_unavailable}
    end
  end

  # The task answers once, before it carries the run on, so its exit after
  # an answer is dropped with the monitor; one that exits first admitted
  # nothing it can still answer for, and a run it admitted is killed with
  # it, as any waiter's is.
  defp await_admission(pid, answer) do
    monitor = Process.monitor(pid)

    receive do
      {^answer, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:error, :execution_unavailable}
    end
  end

  # Everything `run_root/5` decides before the run is dispatched: the
  # admission of the run in the calling process, its waiter.
  defp admit_root(ctx, profile_selector, reference, input, opts) do
    # A key narrowed to named tools starts no other, before anything else
    # about the run is asked. An athanor still being filled refuses as a
    # turn does, with the fill asked for, and an unavailable executor
    # refuses: both before any consent is resolved or any row is written.
    # Dispatch checks the worker again when it runs.
    with :ok <- Sanctum.ApiKey.admit_tool(ctx, {:reagent, reference}),
         :ok <- Sanctum.Provisioning.ready(ctx),
         {:ok, _worker} <- Dispatch.worker(reference),
         {:ok, %{authority: authority, stamp: stamp, profile: profile}} <-
           Admission.authority_and_stamp_for(ctx, profile_selector, reference, opts) do
      exec_opts =
        opts
        |> Keyword.drop([:route, :live_shape_digest, :connection, :consent_id])
        |> Keyword.merge(
          authority: authority,
          activation_stamp: stamp,
          # A chain threads its activation identity to every descendant
          # row from this digest.
          activation_digest: stamp.activation_digest,
          # The row records the consent it ran under.
          profile_id: profile.id
        )

      Dispatch.admit(ctx, reference, input, exec_opts)
    end
  end

  @doc """
  Root at a profile's source and traverse one edge: a tincture, whose
  profile owns the authority, invoking one of its dependencies. The
  dependency runs as the root execution, bound to the tincture→dependency
  edge's resources, or inert or denied exactly as the transition relation
  decides (`Opus.Admission.root_edge/4`).

  `:route` is required — `:public` or `:protected` — and is the profile
  selection, public-first: authentication never upgrades a public route.
  A call without a route raises. A key narrowed to named tools that does
  not name the tincture is `{:error, :key_tool_not_named}`, as at
  `run_root/5`.
  """
  @spec run_root_edge(Context.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_root_edge(%Context{} = ctx, source_ref, reference, input, opts) when is_list(opts) do
    # The tincture is the root a key starts here, so a key narrowed to
    # named tools opens only a listed tincture's route; what the tincture
    # runs stands on the person's grant of it, as it does for the person.
    with :ok <- Sanctum.ApiKey.admit_tool(ctx, {:reagent, source_ref}),
         {:ok, %{root: root, decision: decision}} <-
           Admission.root_edge(ctx, source_ref, reference, opts) do
      # The dependency runs as the root: its decision holds no slot of its
      # own budget (`Opus.Admission.root_edge/4`).
      dispatch_child(
        decision,
        input,
        Keyword.merge(opts, ctx: ctx, activation_stamp: root.stamp, profile_id: root.profile.id),
        &Dispatch.run/4
      )
    end
  end

  @doc """
  Derive, without running anything, the authority a `run_root/5` of this
  selector and reference would run under. See
  `Opus.Admission.authority_for/4`.
  """
  @spec authority_for(Context.t(), RootSelect.selector(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, term()}
  defdelegate authority_for(ctx, profile_selector, reference, opts \\ []), to: Admission

  @doc """
  What the grant `profile_id` of `source_ref` leaves against what the
  source asks for now, the diff a refusal for re-consent carries. See
  `Opus.Admission.held_diff/3`.
  """
  @spec held_diff(Context.t(), String.t(), String.t()) ::
          {:ok, [Sanctum.Consent.ShapeDiff.entry()]} | {:error, term()}
  defdelegate held_diff(ctx, profile_id, source_ref), to: Admission

  @doc """
  Why the name-level `source_ref` has no grant a run could stand on, once
  `authority_for/4` finds none: `:revoked` when its person revoked it,
  `:no_grant` when nobody granted it or a removal took it, as the record
  of who revoked it says (`Sanctum.Consent.ungranted/2`). Narrowed to
  `{:profile, id}`, the grant a turn pinned, it answers for that grant
  alone: `:revoked` only when its person revoked that very grant.
  """
  @spec ungranted(Context.t(), String.t() | {:profile, String.t()}) ::
          {:ok, :no_grant | :revoked} | {:error, :unavailable | :no_athanor}
  def ungranted(%Context{} = ctx, source_ref) when is_binary(source_ref),
    do: Sanctum.Consent.ungranted(ctx, source_ref)

  def ungranted(%Context{} = ctx, {:profile, profile_id} = pinned) when is_binary(profile_id),
    do: Sanctum.Consent.ungranted(ctx, pinned)

  @doc """
  Subscribe the calling process to an execution's event stream. Pass the
  scope of the CYFR and athanor that own the execution, and the same scope
  to `unsubscribe_events/2`.
  """
  @spec subscribe_events(String.t(), event_scope()) :: :ok | {:error, term()}
  defdelegate subscribe_events(execution_id, scope), to: Events, as: :subscribe

  @doc "Unsubscribe from an execution's event stream, with the scope it was subscribed with."
  @spec unsubscribe_events(String.t(), event_scope()) :: :ok
  defdelegate unsubscribe_events(execution_id, scope), to: Events, as: :unsubscribe

  @doc """
  The events of an execution of `instance`'s athanor `athanor_id` after
  the cursor `{durable, n}` — the last durable event delivered and, under
  it, the last delta — for replay on (re)connect.
  """
  @spec events_since(
          Prima.Instance.t(),
          String.t(),
          {non_neg_integer(), non_neg_integer()},
          String.t()
        ) :: [map()]
  defdelegate events_since(instance, execution_id, cursor, athanor_id), to: Events, as: :since

  @doc """
  Who used what memory, as `ctx` may read it (`Opus.Memory.read/2`): the
  person's own (`:mine`), or everyone's for the platform administrator
  (`:everyone`).
  """
  @spec memory(Sanctum.Context.t(), :mine | :everyone) ::
          {:ok, Opus.Memory.read()} | {:error, term()}
  defdelegate memory(ctx, scope), to: Opus.Memory, as: :read

  @doc """
  The ids of the worker services this CYFR dispatches runs to, as its
  configuration names them (`Opus.Memory.endpoints/1`'s runtime entries),
  for a page that says which of several has not answered.
  """
  @spec run_services() :: [String.t()]
  def run_services,
    do: for(%{service: :runtime, name: name} <- Opus.Memory.endpoints([]), do: name)

  @doc """
  Advance a running chain's `authority` through one invocation of
  `reference` and run it synchronously under the resulting child
  authority, with the chain's execution as its lineage, never as a fresh
  root.

  Required options: `:ctx`. `:parent_execution_id`,
  `:root_execution_id`, `:attempt` (the parent's attempt, which a child is
  admitted under), `:declared_needs` and `:activation_digest` are
  host-threaded by the caller. `:connection`
  is the account the call asks its edge for
  (`t:Prima.HostAPI.connection/0`), handed to the step
  (`Opus.Admission.step_invoke/4`): nil, the default, holds the edge's
  default binding, and an account the edge does not bind is refused
  `{:invoke_denied, :connection_not_granted}` with no default in its
  place.
  `:retained_input` is the call document the payload store keeps as the
  execution's input in place of `input`, for a request that carries
  transient content; the row's `input_hash` and envelope still describe
  `input`. `:charge` and `:step_id` name the hold and the loop step the
  child is admitted under.

  Answers `{:ok, result}` for a run that completed, `result.output` the
  reagent's result in its JSON form (an `err` case is a result, never a
  failure), or `{:error, reason}`, CYFR's own error.

  The call is timed (`Opus.StepSpans`): its clock rides to
  admission as `:step_spans`, replacing any the caller set.
  """
  @spec run_child(Authority.t(), String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_child(%Authority{} = authority, reference, need, input, opts) when is_list(opts) do
    clock = StepSpans.start(reference, input["function"], opts)

    try do
      opts = opts |> Keyword.put(:step_spans, clock) |> Charge.identify()

      with {:ok, decision} <- Admission.step_invoke(authority, reference, need, opts) do
        dispatch_child(decision, input, opts, &Dispatch.run/4)
      end
    after
      StepSpans.returned(clock)
    end
  end

  @typedoc """
  A child admitted for the runner that runs its parent: what
  `Opus.Dispatch.claim/4` answers, with `:input`, the call document the
  child was admitted with, whose bytes (`Prima.Call.encode/1`) its
  assignment's `input_digest` binds.
  Its `secrets` are what its edge discloses, disclosed fields and
  provided values only: an attach-only entry or a share bound to it is
  attached by CYFR to the requests it names a connection on.
  """
  @type admitted_child :: %{
          assignment: Prima.Assignment.token(),
          attempt_keys: Prima.WorkerAuth.attempt_keys(),
          secrets: %{optional(String.t()) => String.t()},
          input: Prima.Call.t()
        }

  @doc """
  Advance a reagent's `authority` through one invocation of `reference`
  its guest asked for (`invoke.run`), with `input` its call document, and
  admit the child for the runner that runs the reagent, which runs it
  (`Opus.Dispatch.claim/4`).

  A child charges the root invoke budget and takes its
  charge row, both held by the child's attempt until its terminal write. A
  refusal charges nothing and admits nothing.

  `:child_key` (required) is the key the runner minted for this child
  (`t:Prima.HostAPI.child_key/0`), which the child's row carries under its
  parent. The row decides a repeat, never anything held in a process: a
  key already carried by a child of `:parent_execution_id`
  (`Arca.Execution.child_by_key/3`) admits nothing and answers that child
  again — its assignment signed afresh from what it was admitted with, its
  attempt's keys, its secrets and its input — for the runner that holds
  its claim on the caller's service and boot; a key whose child has ended
  is refused `:lost`, as is one another runner holds. A key names the
  connection its child was admitted with, read from the key of the
  binding the child holds (`Prima.Authority.Blob.parse_binding_key/1`: a
  named binding's account, nil for any other), and nil for a self-call,
  which crosses no edge and holds its caller's own binding: a repeat
  naming another account, as account names compare
  (`Prima.Authority.Blob.same_account_name?/2`), is refused
  `{:child_key_reused, :connection}` and answers nothing of that child,
  and one spelling the same account in another case is the same call.
  Two admissions racing under one key are decided by the row's unique
  index: the loser admits nothing, gives back what it charged and answers
  the winner's child, under the same rule.

  Other options as `run_child/5`'s host-threaded ones (`:ctx`,
  `:parent_execution_id`, `:root_execution_id`, `:attempt`,
  `:declared_needs`, `:activation_digest`, `:connection`), and the runner the child is
  claimed for: `:runner`, with `:service_id`, `:boot_id` and `:worker`
  naming its worker service, that service's boot and its `Prima.WorkerAPI`
  module, and `:parent_deadline` (Unix ms), which caps the child's
  timeout at what remains of its parent's. Answers `{:ok, child}`
  (`t:admitted_child/0`) or `{:error, reason}`.
  """
  @spec admit_child(Authority.t(), String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, admitted_child()} | {:error, term()}
  def admit_child(%Authority{} = authority, reference, need, input, opts) when is_list(opts) do
    case child_under_key(opts) do
      :none -> admit_keyed_child(authority, reference, need, input, opts)
      {:ok, child} -> admitted_child(authority, child, opts)
      {:error, :unavailable} = refused -> refused
    end
  end

  # The child of `:parent_execution_id` already carrying `:child_key`, by
  # its row alone.
  defp child_under_key(opts) do
    case Arca.Execution.child_by_key(
           Sanctum.Context.actor(Keyword.fetch!(opts, :ctx)),
           Keyword.fetch!(opts, :parent_execution_id),
           Keyword.fetch!(opts, :child_key)
         ) do
      {:error, :database_error} -> {:error, :unavailable}
      answer -> answer
    end
  end

  # A fresh admission under the key. One that loses the row's unique index
  # to an identical admission charged nothing that was not given back
  # (`Opus.Dispatch.claim/4`), and answers the winner's child.
  defp admit_keyed_child(authority, reference, need, input, opts) do
    opts = Charge.identify(opts)

    with {:ok, decision} <- Admission.step_invoke(authority, reference, need, opts),
         {:ok, claimed} <- dispatch_child(decision, input, opts, &Dispatch.claim/4) do
      {:ok, Map.put(claimed, :input, input)}
    else
      {:error, :duplicate_child_key} ->
        case child_under_key(opts) do
          {:ok, child} -> admitted_child(authority, child, opts)
          :none -> {:error, :lost}
          {:error, :unavailable} = refused -> refused
        end

      {:error, _reason} = refused ->
        refused
    end
  end

  # The child already admitted under the key, handed to its runner again:
  # its attempt answers what its assignment is signed from and its secrets
  # while the calling runner holds its claim and the row is live
  # (`Opus.Attempt.admitted/3`), and the assignment is signed
  # afresh from that; its keys derive from the same attempt. A repeat
  # naming another connection than the child was admitted with by
  # `caller` is refused before its assignment is signed or anything of it
  # is answered.
  defp admitted_child(caller, %{id: child_id}, opts) do
    holder = %{
      service_id: Keyword.fetch!(opts, :service_id),
      boot_id: Keyword.fetch!(opts, :boot_id),
      runner: Keyword.fetch!(opts, :runner)
    }

    %Sanctum.Context{instance: instance} = Keyword.fetch!(opts, :ctx)

    with {:ok, %{assignment: admitted, secrets: secrets}} <-
           Attempt.admitted(instance, child_id, holder),
         :ok <- same_connection(caller, admitted.authority, Keyword.get(opts, :connection)),
         {:ok, issued} <- Assignments.issue(admitted) do
      {:ok,
       %{
         assignment: issued.assignment,
         attempt_keys: issued.attempt_keys,
         secrets: secrets,
         input: admitted.input
       }}
    end
  end

  # One account however it is spelled (`Blob.same_account_name?/2`): a
  # repeat spelling the child's account in another case is the same call,
  # and a key never stands for two children.
  defp same_connection(caller, child, connection) do
    if same_account?(admitted_connection(caller, child), connection),
      do: :ok,
      else: {:error, {:child_key_reused, :connection}}
  end

  defp same_account?(nil, nil), do: true

  defp same_account?(admitted, named) when is_binary(admitted) and is_binary(named),
    do: Blob.same_account_name?(admitted, named)

  defp same_account?(_admitted, _named), do: false

  # The account `caller` admitted `child` with. A self-call crosses no
  # edge, so it picks no account (`Prima.Authority.Transition` denies one):
  # its child holds its caller's own cursor and resources
  # (`Prima.Authority.self_child/2`), and names none whatever account
  # those carry from the edge that admitted the caller. Any other child
  # holds the binding its call picked, whose key names the account
  # (`<node>|<edge>|name:<account>`); a default binding, a provided value,
  # no binding at all and a zero child name none.
  defp admitted_connection(
         %Authority{cursor: cursor, resources: resources},
         %Authority{cursor: cursor, resources: resources}
       ),
       do: nil

  defp admitted_connection(_caller, %Authority{
         resources: %Edge{vault: %{binding_key: key}}
       })
       when is_binary(key) do
    case Blob.parse_binding_key(key) do
      {:ok, {_node, _edge, account}} -> account
      :error -> nil
    end
  end

  defp admitted_connection(_caller, _child), do: nil

  # A stepped invocation (`Opus.Admission.step_invoke/4`) run
  # under its child authority by `dispatch`. A decision whose step took a
  # slot (`slot`, its key) takes its charge row and holds the slot under
  # the guard until the child's attempt takes both over; a root edge's took
  # none, so it holds and releases nothing.
  #
  # A bound target that no longer resolves is `setup_required`: the consent
  # names a dependency the installed world cannot satisfy. An unresolvable
  # unbound target proceeds to admission and is refused there.
  defp dispatch_child(decision, input, opts, dispatch) do
    ctx = Keyword.fetch!(opts, :ctx)

    with :ok <- take_charge(decision, opts) do
      if decision.bound? and is_nil(decision.entry) do
        if decision.slot do
          Sanctum.Authority.release_invoke(
            ctx.instance,
            decision.authority.budget.id,
            decision.slot
          )

          Charge.give_back(decision.authority, opts)
        end

        {:error,
         {:setup_required,
          %{
            profile_id: decision.authority.profile_id,
            node_ref: decision.reference,
            need: decision.need || "",
            reason: :unresolvable_target
          }}}
      else
        dispatch.(ctx, decision.reference, input, dispatch_opts(decision, opts))
      end
    end
  end

  # The step took the slot guarded, so this process holds it from that
  # instant (`Sanctum.Authority.step/4`).
  defp take_charge(%{slot: nil}, _opts), do: :ok
  defp take_charge(decision, opts), do: Charge.take(decision.authority, decision.slot, opts)

  defp dispatch_opts(decision, opts) do
    [authority: decision.authority]
    |> put(:parent_execution_id, Keyword.get(opts, :parent_execution_id))
    |> put(:root_execution_id, Keyword.get(opts, :root_execution_id))
    |> put(:parent_attempt, parent_attempt(opts))
    |> put(:child_key, Keyword.get(opts, :child_key))
    |> put(:activation_digest, Keyword.get(opts, :activation_digest))
    |> put(:activation_stamp, Keyword.get(opts, :activation_stamp))
    |> put(:client_ip, Keyword.get(opts, :client_ip))
    |> put(:execution_id, Keyword.get(opts, :execution_id))
    # The tincture a tincture-invoked root names as its caller (`Opus.Tincture`).
    |> put(:caller, Keyword.get(opts, :caller))
    # Only a root carries a profile; an in-chain child walks its parent's
    # authority.
    |> put(:profile_id, Keyword.get(opts, :profile_id))
    # The edge authorizing this hop, for audit attribution.
    |> put(:dep_ref, decision.reference)
    |> put(:need, decision.need)
    |> put(:retention_class, Keyword.get(opts, :retention_class))
    |> put(:retained_input, Keyword.get(opts, :retained_input))
    |> put(:charge, hold_of(decision.authority, opts))
    |> put(:step, step_of(opts))
    |> put(:step_spans, Keyword.get(opts, :step_spans))
    |> put(:held_invoke, decision.slot)
    |> put(:runner, Keyword.get(opts, :runner))
    |> put(:parent_deadline, Keyword.get(opts, :parent_deadline))
    |> put(:service_id, Keyword.get(opts, :service_id))
    |> put(:boot_id, Keyword.get(opts, :boot_id))
    |> put(:worker, Keyword.get(opts, :worker))
  end

  defp put(opts, _key, nil), do: opts
  defp put(opts, key, value), do: Keyword.put(opts, key, value)

  # A child is admitted under its parent's attempt: a parent that is no
  # longer running admits nothing.
  defp parent_attempt(opts) do
    if Keyword.get(opts, :parent_execution_id), do: Keyword.get(opts, :attempt)
  end

  defp hold_of(%Authority{budget: budget}, opts) do
    case Keyword.get(opts, :charge) do
      %{id: id} -> %{reservation_id: budget.id, id: id}
      _ -> nil
    end
  end

  defp step_of(opts) do
    with step_id when is_binary(step_id) <- Keyword.get(opts, :step_id),
         %{generation: generation} <- Keyword.get(opts, :charge) do
      %{id: step_id, generation: generation}
    else
      _ -> nil
    end
  end

  @doc """
  Claim a turn's logical root: the `kind: "turn"` execution, its attempt,
  its reservation and a `:root` slot on the calling process, with the
  agent's authority loaded under its default profile and no guest
  started. `opts`: `:turn_id`, `:envelope` (the input keys the row
  records) and `:tick_ms`. Answers the claim the loop keeps
  (`t:Opus.TurnRoot.claim/0`).
  """
  @spec claim_turn_root(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate claim_turn_root(ctx, agent_ref, opts), to: TurnRoot, as: :claim

  @doc """
  Pause the turn root: keeper stopped, rows moved, slot released
  (`:turn_id`, `:fence`, `:reason`, `:launch_step_id`, `:claim`). With
  `:uncertain` (`%{step_id, generation, reason, content}`) the pause is
  the uncertain boundary: the step's mark, the covering aborted row and
  the pause in one transaction; the answer carries the `aborted` row.
  """
  @spec pause_turn_root(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate pause_turn_root(ctx, execution_id, opts), to: TurnRoot, as: :pause

  @doc "Resume a paused turn root from the calling process: slot first, then the rows, then a keeper (`:turn_id`, `:fence`)."
  @spec resume_turn_root(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate resume_turn_root(ctx, execution_id, opts), to: TurnRoot, as: :resume

  @doc "Adopt a turn root whose attempt a takeover already opened: slot and keeper only (`:attempt`)."
  @spec adopt_turn_root(Context.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate adopt_turn_root(ctx, execution_id, opts), to: TurnRoot, as: :adopt

  @doc "Local cleanup after the turn's terminal write: keeper stopped, slot released (`:claim`)."
  @spec release_turn_root(Context.t(), String.t(), keyword()) :: :ok
  defdelegate release_turn_root(ctx, execution_id, opts), to: TurnRoot, as: :release

  @doc """
  What follows the commit of a turn's end, for the descendants its one
  terminal write settled (`Arca.TurnStorage.finish/4`'s `settled`): each
  announced, its budget slot given back by its charge and what runs it
  stopped (`Opus.Dispatch.settled/2`). `instance` is the CYFR the turn ran in.
  """
  @spec descendants_settled(Prima.Instance.t(), [map()]) :: :ok
  defdelegate descendants_settled(instance, settled), to: Dispatch, as: :settled

  @doc """
  End every program session the turn `turn_id` of `instance`'s athanor
  started, as its turn ended (`Opus.Programs.end_turn/3`). Answers at once.
  """
  @spec end_turn_programs(Prima.Instance.t(), String.t(), String.t()) :: :ok
  defdelegate end_turn_programs(instance, athanor_id, turn_id),
    to: Opus.Programs,
    as: :end_turn

  @doc """
  Aqua's one way to end the occurrence a turn of a schedule's line ran:
  through the scheduler's one ending, as the turn's root execution row
  says (`execution_id`), or, for a turn that never started, as a claim
  this boot holds that did not start (`reason`). It decides nothing the
  caller says: see `Opus.Schedules.Scheduler.end_turn/4`.
  """
  @spec end_schedule_turn(Prima.Actor.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate end_schedule_turn(actor, occurrence_id, execution_id, reason),
    to: Opus.Schedules.Scheduler,
    as: :end_turn

  @doc """
  What a fire of a schedule's line for Aqua says, from the schedule's
  `maker` (none for the person's own) and `line`: the line, opened with
  who set it when a turn did. The one wording, which the schedule tool
  bounds at every write so a saved line always fits its fire, and which
  `Aqua.ScheduleTurns` sends. See `Opus.Schedules.Provider.fire_text/2`.
  """
  @spec schedule_fire_text(String.t() | nil, String.t()) :: String.t()
  defdelegate schedule_fire_text(maker, line),
    to: Opus.Schedules.Provider,
    as: :fire_text

  @doc """
  Cancel a running execution of the context's athanor; only a running
  execution can be cancelled. See `Opus.Dispatch.cancel/2`.
  """
  @spec cancel(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def cancel(%Context{} = ctx, execution_id), do: Dispatch.cancel(ctx, execution_id)

  @doc """
  The read threads of the execution `execution_id` in `ctx`'s athanor
  (`Arca.Execution.read_threads/2`): `{:ok, ids}`; `{:error, :not_found}`
  for a row no longer held — retention prunes a terminal run while its
  caller may still be closing the step that ran it, so absence says
  nothing about what ran; or `{:error, :unavailable}`. The loop reads a
  failed child's read threads into its turn here.
  """
  @spec read_threads(Context.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :not_found | :unavailable}
  def read_threads(%Context{} = ctx, execution_id) when is_binary(execution_id) do
    case Arca.Execution.read_threads(Context.actor(ctx), execution_id) do
      {:ok, ids} -> {:ok, ids}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unread} -> {:error, :unavailable}
    end
  end

  @doc "An execution record of the context's athanor by id."
  @spec get(Context.t(), String.t()) :: {:ok, Record.t()} | {:error, term()}
  defdelegate get(ctx, execution_id), to: Record

  @doc """
  The context's athanor's live feeds, by name, each with its binding id,
  its binding (its result shape and actions among it) and its latest
  accepted result (`Opus.Feeds.list/1`).
  """
  @spec feeds(Context.t()) ::
          {:ok, [Opus.Feeds.feed()]} | {:error, :no_athanor | :database_error}
  defdelegate feeds(ctx), to: Opus.Feeds, as: :list

  @doc """
  The executions the ingress request `request_id` started in the context's
  athanor, newest first, at most `limit` (`Arca.Execution.list_by_request/3`,
  under the context's actor). A context of `:platform` scope, the server's
  own, reads them in every athanor, as that read does for its actor.

  A context without `:storage_read`, or one on the guest plane, is the
  permission refusal `Sanctum.Context.require_permission/2` answers; a
  context with no athanor is `{:error, :no_athanor}`, whatever its scope.
  Both refuse before any row is read.
  """
  @spec list_by_request(Context.t(), String.t(), pos_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def list_by_request(%Context{} = ctx, request_id, limit)
      when is_binary(request_id) and is_integer(limit) and limit > 0 do
    with {:ok, actor} <- reader(ctx) do
      case Arca.Execution.list_by_request(actor, request_id, limit) do
        rows when is_list(rows) -> {:ok, rows}
        {:error, _} = refusal -> refusal
      end
    end
  end

  @doc """
  How many executions each of `request_ids` started in the context's
  athanor, as a map from request id to count; an id that started none is
  absent (`Arca.Execution.count_by_request/2`, under the context's actor).
  A context of `:platform` scope counts them in every athanor, and the same
  refusals as `list_by_request/3` come before any row is read.
  """
  @spec count_by_request(Context.t(), [String.t()]) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def count_by_request(%Context{} = ctx, request_ids) when is_list(request_ids) do
    with {:ok, actor} <- reader(ctx) do
      case Arca.Execution.count_by_request(actor, request_ids) do
        counts when is_map(counts) -> {:ok, counts}
        {:error, _} = refusal -> refusal
      end
    end
  end

  # The actor a surface's execution read runs under: a context holding
  # `:storage_read` on the external plane, in a resolved athanor. Its scope
  # travels on the actor, so a `:platform` one reads across athanors.
  defp reader(%Context{} = ctx) do
    with :ok <- Context.require_permission(ctx, :storage_read) do
      case Context.actor(ctx) do
        %Prima.Actor{athanor_id: id} = actor when is_binary(id) and id != "" -> {:ok, actor}
        %Prima.Actor{} -> {:error, :no_athanor}
      end
    end
  end

  @doc """
  Keep the lease of `attempt` of `instance`'s execution `execution_id`,
  held outside the engine by the calling process, exiting that process
  when the lease is lost (`Opus.LeaseWatch.start/4`).
  """
  @spec start_lease_watch(Prima.Instance.t(), String.t(), String.t(), keyword()) :: {:ok, pid()}
  defdelegate start_lease_watch(instance, execution_id, attempt, opts \\ []),
    to: Opus.LeaseWatch,
    as: :start

  @doc """
  Suspend a lease keeper before its holder moves the attempt out of
  `running`, a terminal write included; answers once the keeper will renew
  nothing more (`Opus.LeaseWatch.suspend/1`).
  """
  @spec suspend_lease_watch(pid()) :: :ok
  defdelegate suspend_lease_watch(keeper), to: Opus.LeaseWatch, as: :suspend

  @doc "Resume a suspended lease keeper whose move did not happen (`Opus.LeaseWatch.resume/1`)."
  @spec resume_lease_watch(pid()) :: :ok
  defdelegate resume_lease_watch(keeper), to: Opus.LeaseWatch, as: :resume

  @doc "Stop a lease keeper; a keeper that is gone answers `:ok` (`Opus.LeaseWatch.stop/1`)."
  @spec stop_lease_watch(pid()) :: :ok
  defdelegate stop_lease_watch(keeper), to: Opus.LeaseWatch, as: :stop

  @doc """
  Whether a program row's driver loads the athanor's packs as its
  program's own skills, from its driver word
  (`Opus.Programs.Definition.loads_packs?/1`).
  """
  @spec loads_packs?(String.t() | nil) :: boolean()
  defdelegate loads_packs?(driver), to: Opus.Programs.Definition

  @doc """
  Opus's modules that hold work for an opening of a CYFR between requests
  or have work due for it (`Prima.InstanceParticipant`), for the owner of
  the openings: runs and their attempts, handed-over and admitted runs,
  turns and their leases, event buffers and sequences, the sweeps, the
  worker and archive watches, usage reads, brain-row cleanup, browsers,
  terminals and programs, and schedules.
  """
  @spec participants() :: [module()]
  def participants do
    [
      Opus.Attempt,
      Opus.Dispatch,
      Opus.TurnRoot,
      Opus.LeaseWatch,
      Opus.Events,
      Opus.Events.Sequence,
      Opus.Sweeper,
      Opus.WorkerWatch,
      Opus.ArchiveWatch,
      Opus.Memory,
      Opus.Brain.Cleanup,
      Opus.Browser,
      Opus.Programs,
      Opus.Programs.Box,
      Opus.Programs.Terminal,
      Opus.Schedules.Scheduler
    ]
  end
end
