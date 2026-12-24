# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus do
  @moduledoc """
  How CYFR runs a reagent, follows its events and stops it.

  A run's input is its call document (`Prima.Call`): the canonical name of
  the function it calls and that function's args, in every entry point
  below, an in-chain child's included. A completed run answers its output, the reagent's result in its JSON
  form, whatever case it holds (`Opus.Close.complete/3`); only CYFR's own
  error fails it.

  Every way an execution starts is here. `run_root/4` is the external
  ingress: the reference runs under the authority its manifest builds
  (`Opus.Admission.root/3`), naming no profile; `start_root/4` roots the
  same way and answers once the run is admitted, a task of its own
  carrying it to its end. `run_root_edge/5` roots at a tincture's
  manifest and runs one of its dependencies under that edge.
  `admit_child/5` is the in-chain entry: the target runs under the child
  authority the caller's authority steps to, along an edge its manifest
  declares, admitted for the runner that runs the reagent, which runs it.
  A turn of Aqua's holds no execution: each run it starts is a root of
  `run_root/4`, naming its turn and its step. Every decision
  is taken before the run is dispatched or claimed
  (`Opus.Dispatch.run/4`, `Opus.Dispatch.claim/4`); a refusal runs nothing.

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
  and held under the guard by the process that admits it, with its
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
      Packs,
      Programs,
      Programs.Definition,
      Programs.Session,
      Programs.Words,
      Schedules.Scheduler,
      Supervisor,
      ToolServers.Proxy
    ],
    check: [aliases: true]

  alias Prima.Authority

  alias Opus.{
    Admission,
    Assignments,
    Attempt,
    Dispatch,
    Events,
    Record,
    StepSpans
  }

  alias Sanctum.Context

  # What each entry accepts of its caller, checked at its head
  # (`accepted!/2`): any other option is refused with an `ArgumentError`
  # before anything is decided. What says whose a run or a place is (a
  # run's root, a root's parent, a child's execution id, its charge, hold,
  # slot or holder) is derived inside, never accepted; what is accepted and
  # names another's (an execution id, a parent and its attempt, a step, an
  # occurrence, a share's use) is checked by the store in the admitting
  # transaction.
  @root_opts ~w(aqua caller class connection execution_id occurrence_id read_threads retention_class schedule_id step turn_id verify)a
  @root_edge_opts ~w(caller execution_id share_use)a
  @admit_child_opts ~w(activation_digest attempt boot_id child_key connection ctx declared_needs parent_deadline parent_execution_id runner service_id worker)a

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
  Root an execution chain at `reference` and run it with `input`, its call
  document, under the authority its manifest builds
  (`Opus.Admission.root/3`): no profile is named or read. A `:connection`
  names the vault entry the run uses, one of the person's own
  entries, else `{:error, :connection_not_granted}` with nothing run; it
  rides to the run's attempt, where a credential line applies it.

  A run a turn of Aqua's starts (a hand, a model's call or describe, a
  launched app) is rooted here like any other, on its reagent's own
  manifest, keyed by its athanor and counted against its cap: `:turn_id`
  names the turn, which its row and every descendant's carry, and
  `:step` (`%{id, generation}`) the turn's step it is bound to in its
  own admission (`Arca.TurnStorage.bind_child!/4`), refused
  `:step_superseded` when that step moved on; `:read_threads` are the
  turn's, which the run is seeded with. Its caller is Aqua
  (`Opus.Record.new/4`). A run that names its step is timed
  (`Opus.StepSpans`): its clock rides to admission as `:step_spans`.

  The other options it accepts: `:execution_id`, the run's id when its
  caller minted it ahead (a turn's step, a schedule's fire, a feed, a
  stream), refused `{:error, :execution_id_taken}` with nothing admitted
  when another run's row has it; `:aqua`, a run
  Aqua starts outside a turn; `:caller`, the tincture or webhook its
  ingress names (`Opus.Record.new/4`); `:class` (`:background`, the
  execution slot's class); `:occurrence_id` and `:schedule_id`, a
  schedule's fire, which the store starts only for the occurrence's
  claimant (`Arca.Execution.admit/3`); `:retention_class`; and
  `:verify`, the attestation the bytes must satisfy. Any other option is refused
  with an `ArgumentError`: a root names no parent, root, charge, hold or
  slot.
  """
  @spec run_root(Context.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_root(%Context{} = ctx, reference, input, opts) when is_binary(reference) do
    opts = accepted!(opts, @root_opts)

    case Keyword.get(opts, :step) do
      %{} ->
        clock = step_clock(ctx, reference, input, opts)

        try do
          run_root_now(ctx, reference, input, Keyword.put(opts, :step_spans, clock))
        after
          StepSpans.returned(clock)
        end

      nil ->
        run_root_now(ctx, reference, input, opts)
    end
  end

  defp run_root_now(ctx, reference, input, opts) do
    with {:ok, admitted, _execution_id} <- admit_root(ctx, reference, input, opts),
         do: Dispatch.dispatch(admitted)
  end

  # A turn's run is its own root: the clock names it as both.
  defp step_clock(ctx, reference, input, opts) do
    StepSpans.start(
      reference,
      input["function"],
      Keyword.merge(opts, ctx: ctx, root_execution_id: Keyword.get(opts, :execution_id))
    )
  end

  @doc """
  Root a run as `run_root/4` does and answer once it is admitted, its row
  written and its attempt open: `{:ok, execution_id}`, or the refusal
  `run_root/4` would answer before it, with nothing run. The run is
  admitted and carried to its end by a task under `Opus.TaskSupervisor`,
  its waiter, as the scheduler's task carries a fired run, so it outlives
  the caller; its outcome is the run's own, on its row and its events. A
  task that cannot be started, or ends before it answers, answers
  `{:error, :execution_unavailable}`. It accepts `run_root/4`'s options.
  """
  @spec start_root(Context.t(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def start_root(%Context{} = ctx, reference, input, opts) do
    opts = accepted!(opts, @root_opts)
    caller = self()
    answer = make_ref()
    logger_metadata = Prima.LoggerContext.capture()

    run = fn ->
      Prima.LoggerContext.restore(logger_metadata)

      case admit_root(ctx, reference, input, opts) do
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

  # Everything `run_root/4` decides before the run is dispatched: the
  # admission of the run in the calling process, its waiter.
  defp admit_root(ctx, reference, input, opts) do
    # A key narrowed to named tools starts no other, before anything else
    # about the run is asked, and an unavailable executor refuses before
    # any root is built or any row is written. Dispatch checks the worker
    # again when it runs.
    with :ok <- Sanctum.ApiKey.admit_tool(ctx, {:reagent, reference}),
         {:ok, _worker} <- Dispatch.worker(reference),
         {:ok, %{authority: authority, stamp: stamp}} <-
           Admission.root(ctx, reference, Keyword.take(opts, [:connection])) do
      exec_opts =
        Keyword.merge(opts,
          authority: authority,
          activation_stamp: stamp,
          # A chain threads its activation identity to every descendant
          # row from this digest.
          activation_digest: stamp.activation_digest
        )

      Dispatch.admit(ctx, reference, input, exec_opts)
    end
  end

  @doc """
  Root at a tincture's manifest and traverse one edge: the tincture
  invoking one of its dependencies. The dependency runs as the root
  execution, bound to the tincture→dependency edge's resources, or denied
  exactly as the transition relation decides
  (`Opus.Admission.root_edge/3`). A key narrowed to named tools that does
  not name the tincture is `{:error, :key_tool_not_named}`, as at
  `run_root/4`.

  It accepts `:execution_id` (a frame's invoke names its run, refused as
  `run_root/4` refuses one another run's row has), `:caller` (the
  tincture), and a visit's `:share_use`, the use of its share the store
  verifies and counts (`Arca.Execution.admit/3`), whose visitor the run's
  row names as the person it runs for: no caller names that person. Any
  other option is refused with an `ArgumentError`: the dependency runs as
  a root, naming no parent, root, charge or visitor.
  """
  @spec run_root_edge(Context.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_root_edge(%Context{} = ctx, source_ref, reference, input, opts) when is_list(opts) do
    opts = accepted!(opts, @root_edge_opts)

    # The tincture is the root a key starts here, so a key narrowed to
    # named tools opens only a listed tincture's route.
    with :ok <- Sanctum.ApiKey.admit_tool(ctx, {:reagent, source_ref}),
         {:ok, %{root: root, decision: decision}} <-
           Admission.root_edge(ctx, source_ref, reference) do
      # The dependency runs as the root: its decision holds no slot of its
      # own budget (`Opus.Admission.root_edge/3`).
      dispatch_child(
        decision,
        input,
        Keyword.merge(opts, ctx: ctx, activation_stamp: root.stamp),
        &Dispatch.run/4
      )
    end
  end

  @doc """
  The root authority a run of `reference` stands on
  (`Opus.Admission.authority_for/3`).
  """
  @spec authority_for(Context.t(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, term()}
  defdelegate authority_for(ctx, reference, opts \\ []), to: Admission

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
  Who holds what memory on each machine now, and who used what memory and
  processor time by day, as `ctx` may read it (`Opus.Memory.read/2`): the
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

  @doc "How a program stands, by what is known of it. See `Opus.Programs.Standing.state/1`."
  @spec program_state(Opus.Brain.known()) :: String.t()
  defdelegate program_state(known), to: Opus.Programs.Standing, as: :state

  @doc "The word of such a state. See `Opus.Programs.Standing.word/2`."
  @spec program_word(String.t(), :required | :optional) :: String.t()
  defdelegate program_word(state, sign_in), to: Opus.Programs.Standing, as: :word

  @doc "That state in the words every page gives it. See `Opus.Programs.Standing.words/2`."
  @spec program_words(Opus.Brain.known(), :required | :optional) ::
          String.t() | {String.t(), DateTime.t(), String.t()}
  defdelegate program_words(known, sign_in), to: Opus.Programs.Standing, as: :words

  @doc "Why a program did not answer its last status. See `Opus.Programs.Standing.unanswered/1`."
  @spec program_unanswered(Opus.Brain.known()) :: String.t() | nil
  defdelegate program_unanswered(known), to: Opus.Programs.Standing, as: :unanswered

  @doc "The most a status or a list of a program takes. See `Opus.Brain.ask_bound_ms/0`."
  @spec ask_bound_ms() :: pos_integer()
  defdelegate ask_bound_ms(), to: Opus.Brain

  @typedoc """
  A child admitted for the runner that runs its parent: what
  `Opus.Dispatch.claim/4` answers, with `:input`, the call document the
  child was admitted with, whose bytes (`Prima.Call.encode/1`) its
  assignment's `input_digest` binds. It carries no secret: only the
  child's attempt hands one to its run, at a credential line.
  """
  @type admitted_child :: %{
          :assignment => Prima.Assignment.token(),
          :attempt_keys => Prima.WorkerAuth.attempt_keys(),
          :input => Prima.Call.t(),
          optional(atom()) => term()
        }

  @doc """
  Advance a reagent's `authority` through one invocation of `reference`
  its guest asked for (`invoke.run`), with `input` its call document, and
  admit the child for the runner that runs the reagent, which runs it
  (`Opus.Dispatch.claim/4`).

  A child charges the root invoke budget and takes its
  charge row, both held by the child's attempt until its terminal write. A
  refusal charges nothing and admits nothing. The child's execution id is
  minted here and its charge by Sanctum, and its root is its parent's,
  derived by the store, so no caller names the execution that holds a
  place or the tree it holds it in.

  `:child_key` (required) is the key the runner minted for this child
  (`t:Prima.HostAPI.child_key/0`), which the child's row carries under its
  parent. The row decides a repeat, never anything held in a process: a
  key already carried by a child of `:parent_execution_id`
  (`Arca.Execution.child_by_key/3`) admits nothing and answers that child
  again — its assignment signed afresh from what it was admitted with, its
  attempt's keys, its secrets and its input — for the runner that holds
  its claim on the caller's service and boot; a key whose child has ended
  is refused `:lost`, as is one another runner holds. A key names the
  connection its child was admitted with, kept with what its assignment is
  signed from (`Opus.Admission.admit/4`): a repeat naming another, or
  naming one where the child was admitted with none or the reverse, is
  refused `{:child_key_reused, :connection}` and answers nothing of that
  child.
  Two admissions racing under one key are decided by the row's unique
  index: the loser admits nothing, gives back what it charged and answers
  the winner's child, under the same rule.

  Required too: `:ctx`, `:parent_execution_id` and `:attempt` (the
  parent's attempt, which a child is admitted under, and which the store
  checks owns its running parent and the reservation the child charges):
  a child that names no parent or no parent's attempt raises
  `ArgumentError`, and nothing is admitted. `:declared_needs` and
  `:activation_digest` are host-threaded by the caller. `:connection` is
  the vault entry the child's run uses (`t:Prima.HostAPI.connection/0`),
  by name: one that is none of the person's own entries is refused
  `{:invoke_denied, :connection_not_granted}` at the step
  (`Opus.Admission.step_invoke/4`), and no other entry is used in its
  place. The runner the child is claimed for is `:runner`, with
  `:service_id`, `:boot_id` and `:worker` naming its worker service, that
  service's boot and its `Prima.WorkerAPI` module, and `:parent_deadline`
  (Unix ms) caps the child's timeout at what remains of its parent's. Any
  other option is refused with an `ArgumentError`. Answers `{:ok, child}`
  (`t:admitted_child/0`) or `{:error, reason}`.
  """
  @spec admit_child(Authority.t(), String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, admitted_child()} | {:error, term()}
  def admit_child(%Authority{} = authority, reference, need, input, opts) when is_list(opts) do
    opts = accepted!(opts, @admit_child_opts)
    _named = named!(opts)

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
    opts = identify(opts)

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
  # its attempt answers what its assignment is signed from while the
  # calling runner holds its claim and the row is live
  # (`Opus.Attempt.admitted/3`), and the assignment is signed
  # afresh from that; its keys derive from the same attempt. A repeat
  # naming another connection than the child was admitted with is refused
  # before its assignment is signed or anything of it is answered.
  defp admitted_child(_caller, %{id: child_id}, opts) do
    holder = %{
      service_id: Keyword.fetch!(opts, :service_id),
      boot_id: Keyword.fetch!(opts, :boot_id),
      runner: Keyword.fetch!(opts, :runner)
    }

    %Sanctum.Context{instance: instance} = Keyword.fetch!(opts, :ctx)

    with {:ok, %{assignment: admitted}} <- Attempt.admitted(instance, child_id, holder),
         :ok <- same_connection(admitted, Keyword.get(opts, :connection)),
         {:ok, issued} <- Assignments.issue(admitted) do
      {:ok,
       %{
         assignment: issued.assignment,
         attempt_keys: issued.attempt_keys,
         input: admitted.input
       }}
    end
  end

  # A key never stands for two children: the connection a repeat names is
  # the one its child was admitted with, exactly.
  defp same_connection(admitted, connection) do
    if Map.get(admitted, :connection) == connection,
      do: :ok,
      else: {:error, {:child_key_reused, :connection}}
  end

  # A stepped invocation (`Opus.Admission.step_invoke/4`) run
  # under its child authority by `dispatch`. A decision whose step took a
  # slot (`slot`, its key) takes its charge row and holds the slot under
  # the guard until the child's attempt takes both over; a root edge's took
  # none, so it holds and releases nothing. A target that no longer
  # resolves is refused by its admission.
  defp dispatch_child(decision, input, opts, dispatch) do
    ctx = Keyword.fetch!(opts, :ctx)

    with :ok <- take_charge(decision, ctx, opts),
         do: dispatch.(ctx, decision.reference, input, dispatch_opts(decision, opts))
  end

  # The options an entry accepts, and only those: any other is refused.
  defp accepted!(opts, accepted), do: Keyword.validate!(opts, accepted)

  # A child's execution id is minted here, and it holds the charge
  # Sanctum mints for it under its parent's attempt
  # (`Sanctum.Authority.charge_identity/2`), so admission's hold barrier
  # can name it.
  defp identify(opts) do
    {_parent, attempt} = named!(opts)

    opts
    |> Keyword.put(:execution_id, Record.generate_id())
    |> Sanctum.Authority.charge_identity(attempt)
  end

  # Every child names its parent and that parent's attempt, or nothing is
  # admitted.
  defp named!(opts) do
    with parent when is_binary(parent) <- Keyword.get(opts, :parent_execution_id),
         attempt when is_binary(attempt) <- Keyword.get(opts, :attempt) do
      {parent, attempt}
    else
      _unnamed -> raise ArgumentError, "a child names its parent and the parent's attempt"
    end
  end

  # The step took the slot guarded, so this process holds it from that
  # instant (`Sanctum.Authority.step/5`). A child's row has no window: it
  # is given back with the slot, at the child's terminal write or when
  # its attempt stops, else reclaimed once its holder or attempt has
  # ended. A store that could not take the charge is answered classified:
  # the bare `:unavailable` is the HostAPI's own refusal of the host call
  # (`t:Prima.HostAPI.refusal/0`), and the child's guest reads the
  # service's sentence a tool's reads (`Opus.Host.Children`).
  defp take_charge(%{slot: nil}, _ctx, _opts), do: :ok

  defp take_charge(decision, ctx, opts) do
    case Sanctum.Authority.take_charge(
           Context.actor(ctx),
           decision.authority,
           Keyword.get(opts, :charge),
           decision.slot,
           nil
         ) do
      {:error, :unavailable} -> {:error, Sanctum.Refusals.classify(:unavailable)}
      taken_or_refused -> taken_or_refused
    end
  end

  defp dispatch_opts(decision, opts) do
    [authority: decision.authority]
    |> put(:parent_execution_id, Keyword.get(opts, :parent_execution_id))
    |> put(:parent_attempt, parent_attempt(opts))
    |> put(:child_key, Keyword.get(opts, :child_key))
    |> put(:activation_digest, Keyword.get(opts, :activation_digest))
    |> put(:activation_stamp, Keyword.get(opts, :activation_stamp))
    |> put(:execution_id, Keyword.get(opts, :execution_id))
    # The tincture a tincture-invoked root names as its caller, and a
    # visit's share use (`Opus.Tincture`).
    |> put(:caller, Keyword.get(opts, :caller))
    |> put(:share_use, Keyword.get(opts, :share_use))
    |> put(:connection, decision.connection)
    # The edge authorizing this hop, for audit attribution.
    |> put(:dep_ref, decision.reference)
    |> put(:need, decision.need)
    |> put(:charge, hold_of(decision.authority, opts))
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

  @doc """
  What follows the commit of a turn's end, for the runs its one terminal
  write cancelled (`Arca.TurnStorage.finish/4`'s `settled`): each
  announced, its budget slot given back by its charge once the store no
  longer holds that charge's row, and what runs it stopped
  (`Opus.Dispatch.settled/2`). `instance` is the CYFR the turn ran in.
  """
  @spec descendants_settled(Prima.Instance.t(), [map()]) :: :ok
  defdelegate descendants_settled(instance, settled), to: Dispatch, as: :settled

  @doc """
  Announce, after a turn's end or pause committed, the step questions that
  write closed in `athanor_id` (`Arca.TurnStorage.finish/4`'s and
  `Arca.TurnStorage.pause_uncertain/3`'s `closed_questions`), as a
  run's end announces its own
  (`Opus.Record.questions_ended/3`): a left one opens again as a left
  card, an ended one is withdrawn from its recipient's screens.
  """
  @spec questions_closed(Prima.Instance.t(), String.t(), [map()]) :: :ok
  defdelegate questions_closed(instance, athanor_id, closed), to: Record, as: :questions_ended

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
  through the scheduler's one ending, as the turn's row says (`turn_id`),
  or, for a turn that never started, as a claim this boot holds that did
  not start (`reason`). It decides nothing the caller says: see
  `Opus.Schedules.Scheduler.end_turn/4`.
  """
  @spec end_schedule_turn(Prima.Actor.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate end_schedule_turn(actor, occurrence_id, turn_id, reason),
    to: Opus.Schedules.Scheduler,
    as: :end_turn

  @doc "What a schedule's waiting end came to. See `Opus.Schedules.Answer.of/2`."
  @spec schedule_answer(Prima.Actor.t(), map()) ::
          {:ok, Opus.Schedules.Answer.t()} | {:error, term()}
  defdelegate schedule_answer(actor, ended), to: Opus.Schedules.Answer, as: :of

  @doc "An end's words. See `Opus.Schedules.Answer.text/1`."
  @spec schedule_answer_text(Opus.Schedules.Answer.t()) :: String.t()
  defdelegate schedule_answer_text(ended), to: Opus.Schedules.Answer, as: :text

  @doc "Announce a schedule whose waiting end was taken. See `Opus.Schedules.Scheduler.handed/2`."
  @spec schedule_end_handed(Prima.Actor.t(), String.t()) :: :ok
  defdelegate schedule_end_handed(actor, schedule_id),
    to: Opus.Schedules.Scheduler,
    as: :handed

  @doc "Record why a schedule's waiting end reached nobody. See `Opus.Schedules.Scheduler.refused/4`."
  @spec schedule_end_refused(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  defdelegate schedule_end_refused(actor, schedule_id, occurrence_id, said),
    to: Opus.Schedules.Scheduler,
    as: :refused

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
  A cron expression's fields as the scheduler reads them, each the values
  it fires on, or why it is no cron (`Opus.Schedules.Cron.parse/1`): what
  the Schedules page reads a schedule's time in words from.
  """
  @spec cron(String.t()) :: {:ok, Opus.Schedules.Cron.t()} | {:error, String.t()}
  defdelegate cron(expr), to: Opus.Schedules.Cron, as: :parse

  @doc "What a schedule's runs of a reagent would ask its person. See `Opus.Schedules.Asks.lines/4`."
  @spec schedule_asks(Sanctum.Context.t(), String.t(), map(), String.t() | nil) ::
          {:ok, [Opus.Schedules.Asks.row()]} | {:error, term()}
  defdelegate schedule_asks(ctx, ref, manifest, schedule_id),
    to: Opus.Schedules.Asks,
    as: :lines

  @doc "The workspace thread a schedule a turn asked for is made for. See `Opus.Schedules.Provider.asked_in/2`."
  @spec schedule_asked_in(Sanctum.Context.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  defdelegate schedule_asked_in(ctx, turn_id), to: Opus.Schedules.Provider, as: :asked_in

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

  @doc """
  Which of the admitted calls `call_ids` started a run that answered its
  reagent's `result` error case (`Arca.Execution.answered_err/2`), read as
  `count_by_request/2` reads.
  """
  @spec answered_err(Context.t(), [String.t()]) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def answered_err(%Context{} = ctx, call_ids) when is_list(call_ids) do
    with {:ok, actor} <- reader(ctx) do
      case Arca.Execution.answered_err(actor, call_ids) do
        %MapSet{} = ids -> {:ok, ids}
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
  event buffers and sequences, the sweeps, the
  worker and archive watches, usage reads, brain-row cleanup, browsers,
  terminals, programs and their MCP clients, the connections' processes
  and their reconciler, and schedules.
  """
  @spec participants() :: [module()]
  def participants do
    [
      Opus.Attempt,
      Opus.Dispatch,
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
      Opus.Programs.Mcp,
      Opus.ToolServers.ServerSupervisor,
      Opus.ToolServers.Reconciler,
      Opus.Programs.Terminal,
      Opus.Schedules.Scheduler
    ]
  end
end
