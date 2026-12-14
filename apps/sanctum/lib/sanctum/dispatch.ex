# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Dispatch do
  @moduledoc """
  The gate's dispatch: the two entries `Sanctum.Gate` delegates to, the
  admission each call passes, and the run of the admitted handler.

  `call_external/4`, `call_in_chain/5` and `call_in_turn/4` are reached
  only through `Sanctum.Gate`, the one admission entry; this module is not on
  Sanctum's exports, and nothing outside Sanctum names it. It reads the
  operation table through `Sanctum.Catalog`, which holds the table, its
  load, its lookups and its boot audits and dispatches nothing.

  ## One node, honestly

  The gate routes calls within the local node.

  ## The gate, as it is

  Who may run an operation is decided once, here, and the answer has
  three arms. A guest-planed context reaches the in-chain set — the
  actions whose annotation names the `:in_chain` plane, derived from the
  declarations and nothing else — under the caller's own permission, and
  only as one of two callers. A running chain's call is admitted under
  its attempt and through `Sanctum.Authority.step/4`, the transition
  relation with the call's budget charged, which answers for the chain's
  grants. A turn's call is admitted under the turn running at its fence,
  by the person's own rights alone, holding one of its turn's places
  (`Sanctum.Authority.take_turn_place/4`): what a turn's member is
  offered is its assistant's to choose and refuse, never the gate's. An
  external-plane caller, a person or a key, is judged by the annotations
  alone: plane, auth, permission, consent class, scope. There is no rule
  that depends on which runner is asking.

  ## What a handler is given

  The gate decides with the caller's full context. Only after
  authentication, consent, argument validation and lineage have run does
  the handler receive its input, projected once in `dispatch/4`'s handler
  closure: a provider declaring `context_kind: :actor`
  (`Prima.Provider.context_kind/1`) is given `Sanctum.Context.actor/1`
  of that context and nothing else, on either plane; every other provider
  is given the context. The boot audit refuses a provider that declares
  anything else.

  ## How a handler runs

  An admitted handler runs inline on the caller's process or supervised
  under `Sanctum.Gate.TaskSupervisor` with a timeout, registered with
  `Sanctum.RunningTasks` so a cancel stops it (`call_external/4`'s
  `:runner`).

  An in-chain call under its chain's attempt holds a budget charge
  Sanctum mints for it (`Sanctum.Authority.charge_identity/2`) for one
  window, the handler's timeout (`:holder_window_ms`, five minutes by
  default), and that window is one deadline: it is measured
  from just before the charge is taken, on this member's monotonic clock,
  and the handler is given what is left of it less a fixed margin for the
  give-back, never a timeout of its own. A call with nothing left is
  refused before its handler starts, and its charge given back. The
  charge's row is held until the same window has passed on the database's
  clock, from inside the transaction that writes it, after that starting
  instant (`Sanctum.Authority.take_charge/5`): a duration measured on
  one member carries no skew, so the handler has ended before the row can
  be reclaimed.

  A call of an action declared `waits: true` (`Sanctum.Catalog.waits?/2`,
  read from the operation's one definition) waits as long as it takes: its
  handler has no timeout and its charge no window, so the row has no
  `holder_deadline` and is reclaimed when its attempt ends
  (`Sanctum.Authority.sweep_charges/1`), at its holder's death
  (`Sanctum.Authority.BudgetGuard`), or at its own end. It is decided,
  admitted and charged as every call is; it ends at its answer, a cancel,
  its caller's end, or a wake (`Sanctum.RunningTasks.wake/1`), which
  answers it early (`Prima.Operation.woken_answer/0`) once its
  handler, past every check of its own, says it waits
  (`Sanctum.RunningTasks.waiting/0`): the gate and the handler decide a
  wait before anything answers it.

  ## A handler that does not answer

  A handler that raises, exits, times out or is cancelled once it may
  have run answers `{:error, {:uncertain, _}}` on either plane and under
  either runner, unless its action is declared `recovery: :replay_safe`:
  an effect it made before it stopped is not undone by its stopping, so
  its caller learns the outcome is unknown, never that it failed. A
  replay-safe action answers the ordinary `:crashed`, `:exit`, `:timeout`
  or `:cancelled`, as does a call cancelled before its handler started,
  and a raised authorization refusal is the refusal it is.
  """

  require Logger

  alias Sanctum.Annotations
  alias Sanctum.Catalog
  alias Sanctum.Refusals
  alias Prima.Operation
  alias Sanctum.Context

  # Default tool execution timeout (5 minutes)
  @tool_timeout_ms :timer.minutes(5)

  # What a charged call's handler leaves of its window for the give-back
  # of its charge.
  @give_back_margin_ms 1_000

  # The exit of a supervised task whose registration was refused: its
  # handler never ran.
  @not_started {__MODULE__, :not_started}

  # What each entry accepts of its caller, checked at its head: any other
  # option is refused with an `ArgumentError` before anything is decided
  # or recorded. What says whose a place is (a charge, a slot, a hold, an
  # outbound call's execution id, the chain's root) is derived inside.
  @external_opts [:call_id, :cancel_handle, :runner]
  @in_chain_opts [:call_id, :cancel_handle, :holder_window_ms, :lineage, :runner]
  @in_turn_opts [:call_id, :cancel_handle, :lineage, :runner, :server_digest]

  # What a chain's and a turn's lineage name, and nothing else: the
  # calling execution and its attempt, or the turn, its fence and its
  # step. Any other key of a lineage is dropped at the entry's head.
  @chain_lineage [:parent_execution_id, :attempt, :call_id]
  @turn_lineage [:turn_id, :fence, :step_id, :thread_id, :called_by_page]

  # A lineage that names no caller of its entry's kind.
  @unnamed_caller {:invalid_argument, "An in-chain call names the execution that makes it"}

  @doc """
  Call a tool from the **external plane** — an ingress outside any running
  reagent: the HTTP MCP surface, console LiveViews, the CLI.

  A context that has entered a guest closure is rejected here regardless of
  its permissions: whichever entry it reaches, a guest-planed context can
  never authorize an external-plane call. In-chain callers use
  `call_in_chain/5`; there is deliberately no plane-ambiguous entry point —
  a new call site must choose, at compile time.

  How the handler is run is the adapter's choice (`:runner`): `:inline`
  (the default) is a function call on the caller's own process — the
  gate, the contract and the handler, nothing else — for the console and
  the assistant, which already hold an authenticated context and a
  process of their own; `:supervised` runs it in a task under a timeout,
  registered under `ctx.request_id` so a transport whose caller
  disconnects can stop it (`Sanctum.RunningTasks.cancel/2`), for the wire.

  Every call is one admission decision (`Sanctum.Decisions`), recorded
  under `opts[:call_id]` — a `call_` id an entry minted before its own
  checks — or, without one, an id the gate mints before its first check.
  The call's row names the context's door (`Prima.Via`), never one the
  caller chooses.

  Options: `:call_id`, `:runner` and `:cancel_handle` (`call_in_chain/5`'s);
  any other is refused with an `ArgumentError`. The plane is this
  function's name, never an option: a caller cannot reach the in-chain
  arm (its consent-class and proxied-tool rules, its authority) by
  passing what `call_in_chain/5` or `call_in_turn/4` passes.
  """
  def call_external(name, ctx, args, opts \\ []),
    do: external(name, ctx, args, Keyword.validate!(opts, @external_opts))

  defp external(name, %Context{plane: :guest} = ctx, _args, opts) do
    head_refused(name, ctx, opts, :external, Refusals.admission({:guest_plane_call, name}))
  end

  defp external(name, %Context{} = ctx, args, opts) when is_map(args),
    do: do_call(name, ctx, args, opts)

  defp external(name, %Context{} = ctx, _args, opts),
    do: head_refused(name, ctx, opts, :external, not_an_object())

  @doc """
  Call a tool from **inside a running chain** — the only entry that accepts
  an authority.

  Authorization is a conjunction, decided once, at the gate
  (`do_call/4`), in order: the calling execution's grant must still
  stand; the action must be annotated in-chain-reachable; the caller's
  own authorization applies through the guest-plane permission branch;
  the arguments must cast; and the chain's authority must grant the tool
  (or the matching tool server) through the transition relation. All of
  it runs inside the control-plane fence, so a member that lost its slot
  takes no budget, and every in-chain call is recorded as one admission
  decision, a refusal included, whose parent call is `opts[:lineage]`'s
  `call_id` — the call that admitted the calling execution. Each refusal
  it makes carries `stage: :admission`. Guest-supplied lineage and call
  keys are discarded before dispatch. No person is asked at the call: an
  action the chain's grant names runs unattended once the conjunction
  admits it, an external action included.

  The grant is the one the calling execution's attempt stores, found by
  the host-stamped `opts[:lineage]`: its `attempt` must be an open attempt
  of its `parent_execution_id` in the caller's athanor, and the grant it
  stores must stand (`Sanctum.ExecutionStanding.verify/2`). A lineage
  that names no attempt, a mismatched one, or a grant whose athanor was
  archived admits nothing; nothing in `args` can supply it. The
  discovery predicates (`Sanctum.Catalog.in_chain_view/1`,
  `Sanctum.Catalog.chain_reachable?/2`) read no lineage and admit no call.

  The call holds a charge of the root invoke budget, taken inside the
  transition step and given back when the synchronous dispatch returns.

  Options: `:lineage`; `:cancel_handle`
  (a caller-owned name for this call, by which `Sanctum.RunningTasks.cancel_handle/2`
  stops the supervised handler alone); `:holder_window_ms`, the window
  of the call's own charge row (the handler's timeout when absent); and
  `call_external/4`'s `:call_id` and `:runner`. Any other is refused with
  an `ArgumentError`. The runner defaults to `:supervised` here: the
  handler runs on a guest's behalf, and a crash or a hang inside it must
  not take the chain's host process with it. A handler that does not
  answer is answered as on the external plane (the moduledoc's "A
  handler that does not answer").

  A chain's lineage names its run's root as the store holds it for the
  calling execution (`parent_execution_id`), never as the caller names
  it: the root the call is logged under and its provider reads
  (`Opus.Provider` scopes a chain's reads and cancels to it).
  """
  def call_in_chain(name, ctx, args, authority, opts \\ []),
    do: in_chain(name, ctx, args, authority, Keyword.validate!(opts, @in_chain_opts))

  defp in_chain(name, %Context{} = ctx, args, %Prima.Authority{} = authority, opts)
       when is_map(args) do
    case chain_lineage(ctx, Keyword.get(opts, :lineage)) do
      {:ok, %{attempt: attempt} = lineage} ->
        # An outbound call under a chain's attempt is an execution of its
        # own: its id is minted here, before the charge, so the hold names
        # it as its holder and admission can stamp the hold admitted. A
        # catalog call is no execution: its charge has no holder.
        opts =
          if String.contains?(name, ":"),
            do: Keyword.put(opts, :execution_id, Prima.UUID7.execution_id()),
            else: opts

        opts =
          opts
          |> Keyword.put(:lineage, lineage)
          |> Keyword.put(:arm, :chain)
          |> Keyword.put_new(:runner, :supervised)
          # The call holds a charge Sanctum mints, held by its outbound
          # execution or else by its window, and its slot is held under
          # the charge's id.
          |> Sanctum.Authority.charge_identity(attempt)
          |> then(&Keyword.put(&1, :slot, &1[:charge].id))
          # The authority is conjoined at the gate (`route/5`), after the
          # caller's own authorization and the arguments' cast: one
          # decision.
          |> Keyword.put(:authority, authority)

        do_call(name, ctx, Map.drop(args, Prima.Operation.host_stamped()), opts)

      :error ->
        head_refused(name, ctx, opts, :in_chain, Refusals.admission(@unnamed_caller))
    end
  end

  defp in_chain(name, %Context{} = ctx, _args, %Prima.Authority{}, opts),
    do: head_refused(name, ctx, opts, :in_chain, not_an_object())

  # A chain's lineage: the calling execution and its attempt, and the call
  # that admitted it, carrying its run's root as the calling execution's
  # stored row names it, read in the caller's own athanor; one the store
  # cannot read is none, and the call is refused with its lineage
  # (`chain_standing/2`) or seen outside every chain by its provider.
  defp chain_lineage(%Context{athanor_id: athanor_id} = ctx, %{} = lineage) do
    case Map.take(lineage, @chain_lineage) do
      %{parent_execution_id: parent, attempt: attempt} = named
      when is_binary(parent) and is_binary(attempt) ->
        root =
          with true <- is_binary(athanor_id),
               %{root_execution_id: root} <- Arca.Execution.get_tenant(Context.actor(ctx), parent) do
            root
          else
            _none_or_unread -> nil
          end

        {:ok, Map.put(named, :root_execution_id, root)}

      _unnamed ->
        :error
    end
  end

  defp chain_lineage(_ctx, _lineage), do: :error

  @doc """
  Call a tool from **inside a running turn**: a member's catalog or
  outside call, which its assistant chose to offer and to run.

  Authorization is a conjunction, decided once, at the gate
  (`do_call/4`), in order: the turn must be running at the lineage's
  fence in the caller's athanor, under the stamp it stored when it
  started (`Arca.TurnStorage.standing?/4`); the action must be annotated
  in-chain-reachable; the caller's own authorization applies through the
  guest-plane permission branch, which is the person's rights; and the
  arguments must cast. What the member was offered and whether its person
  is asked first are its assistant's, decided before the call reaches
  here, and nothing here reads them. Each refusal carries `stage:
  :admission`, and every call is recorded as one admission decision with
  no parent call: a turn has no admitting call.

  An admitted call holds one of its turn's places while it runs
  (`Sanctum.Authority.take_turn_place/4`), counted under the turn and the
  fence verified here, to the one limit `Prima.TurnStep.in_flight/0`
  defines; one more is refused `{:invoke_denied, :invoke_budget_exhausted}`.
  The place is given back when the dispatch returns, and at its holder's
  death.

  `opts[:lineage]` is host-stamped: the turn's `turn_id` and `fence`, the
  `step_id` that made the call, the `thread_id` it runs in and
  `called_by_page`, true for a page's call through the turn; any other
  key is dropped, so a turn's call names no run, parent or root. A
  lineage naming no turn admits nothing. The provider is handed these
  keys and never a guest's copy of them.

  An outside tool (`server:tool`) is called under the condition
  `opts[:server_digest]`, the digest of the server's revision the call
  was offered under: the server's owner refuses the call
  `{:server_moved, server}`, class conflict, when the server it reads now
  is of another revision, or when the call names none
  (`c:Sanctum.Proxy.resolve/4`). The condition can only refuse: the call
  it lets through is decided as one without it.

  Options: `:lineage`, `:server_digest`, and `call_in_chain/5`'s
  `:call_id`, `:cancel_handle` and `:runner` (supervised by default); any
  other is refused with an `ArgumentError`.
  """
  def call_in_turn(name, ctx, args, opts \\ []),
    do: in_turn(name, ctx, args, Keyword.validate!(opts, @in_turn_opts))

  defp in_turn(name, %Context{} = ctx, args, opts) when is_map(args) do
    case turn_lineage(Keyword.get(opts, :lineage)) do
      {:ok, lineage} ->
        opts =
          opts
          |> Keyword.put(:lineage, lineage)
          |> Keyword.put(:arm, :turn)
          |> Keyword.put_new(:runner, :supervised)
          # An outside call stands on the revision it was offered under,
          # and one naming none on no revision at all.
          |> Keyword.put_new(:server_digest, nil)

        do_call(name, ctx, Map.drop(args, Prima.Operation.host_stamped()), opts)

      :error ->
        head_refused(name, ctx, opts, :in_chain, Refusals.admission(@unnamed_caller))
    end
  end

  defp in_turn(name, %Context{} = ctx, _args, opts),
    do: head_refused(name, ctx, opts, :in_chain, not_an_object())

  defp turn_lineage(%{} = lineage) do
    case Map.take(lineage, @turn_lineage) do
      %{turn_id: turn_id, fence: fence} = named when is_binary(turn_id) and is_integer(fence) ->
        {:ok, named}

      _unnamed ->
        :error
    end
  end

  defp turn_lineage(_lineage), do: :error

  defp not_an_object, do: Refusals.admission({:invalid_argument, "Arguments must be an object"})

  # A refusal at the entry's head — a guest plane, arguments that are not
  # an object — made before `do_call/4` and its identity: recorded as the
  # gate records every refusal, under the entry's call id or a fresh one,
  # on the head's plane, with a call row when the caller has an
  # athanor. The refusal is the answer either way.
  defp head_refused(name, %Context{} = ctx, opts, plane, %Prima.Refusal{} = refusal) do
    # An internal caller with no ingress request is its own root, as in
    # `do_call/4`.
    decision =
      Sanctum.Decisions.refused(ctx, refusal,
        call_id: Keyword.get(opts, :call_id),
        request_id: ctx.request_id || Prima.UUID7.request_id(),
        plane: plane,
        parent_call_id: if(plane == :in_chain, do: parent_call_id(Keyword.get(opts, :lineage))),
        tool: name
      )

    Sanctum.Decisions.open(ctx, decision, %{input: %{}})

    {:error, refusal}
  end

  # The calling execution's grant, found by the host's lineage: an open
  # attempt of the parent execution, in the caller's own athanor, storing
  # a grant that stands.
  defp chain_standing(%Context{} = ctx, %{attempt: attempt, parent_execution_id: parent}) do
    case Arca.ExecutionAttempts.standing?(Context.actor(ctx), attempt, parent,
           grant: :stored,
           verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
         ) do
      true ->
        :ok

      {:error, reason} when reason in [:unavailable, :database_error] ->
        {:error, {:unavailable, "The calling execution's standing"}}

      _refused ->
        {:error, :archived}
    end
  end

  # A turn's call: the turn running at the lineage's fence in the
  # caller's own athanor, its stored stamp standing. A turn that ended,
  # or whose fence moved, admits nothing.
  defp turn_standing(%Context{} = ctx, %{turn_id: turn_id, fence: fence}) do
    case Arca.TurnStorage.standing?(Context.actor(ctx), turn_id, fence,
           grant: :stored,
           verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
         ) do
      true ->
        :ok

      {:error, reason} when reason in [:unavailable, :database_error] ->
        {:error, {:unavailable, "The calling turn's standing"}}

      _refused ->
        {:error, :archived}
    end
  end

  # The hold an outbound execution's admission stamps: the reservation the
  # chain's authority was minted with and the charge row taken at the gate.
  defp hold_of(%Prima.Authority{budget: %{id: reservation_id}}, %{id: id}),
    do: %{reservation_id: reservation_id, id: id}

  defp release_row(%Context{athanor_id: athanor_id} = ctx, authority, opts)
       when is_binary(athanor_id) do
    %{id: id} = Keyword.fetch!(opts, :charge)
    Sanctum.Authority.give_back_charge(Context.actor(ctx), authority.budget.id, id)
  end

  defp release_row(_ctx, _authority, _opts), do: :ok

  # Host-supplied lineage, re-injected after the guest's own keys were
  # dropped. This is the only channel a provider can trust for "which
  # chain is calling" — the execution provider uses it to keep cancel,
  # logs and list inside the caller's own subtree.
  defp put_lineage(args, nil), do: args

  defp put_lineage(args, lineage) when is_map(lineage) do
    args
    |> Prima.MapUtil.put_present("parent_execution_id", Map.get(lineage, :parent_execution_id))
    |> Prima.MapUtil.put_present("root_execution_id", Map.get(lineage, :root_execution_id))
    # The attempt of the calling execution, so a provider answering the
    # caller its own payload knows which attempt's it is.
    |> Prima.MapUtil.put_present("attempt", Map.get(lineage, :attempt))
    # The thread the calling turn runs in — host-stamped like the
    # execution ids, so a tool that records provenance reads it from here
    # and never from what the model wrote.
    |> Prima.MapUtil.put_present("thread_id", Map.get(lineage, :thread_id))
    # `true` when a page in Aqua's browser made the call through the turn
    # (`Aqua.Loop`'s step of purpose `page`): the page's call, which a
    # provider that answers only a turn's own call refuses.
    |> Prima.MapUtil.put_present(
      "called_by_page",
      if(Map.get(lineage, :called_by_page) == true, do: true)
    )
    # A turn's call: the turn, the fence it runs at and the step that
    # made the call, by which a provider finds the caller's own turn.
    |> Prima.MapUtil.put_present("turn_id", Map.get(lineage, :turn_id))
    |> Prima.MapUtil.put_present("fence", Map.get(lineage, :fence))
    |> Prima.MapUtil.put_present("step_id", Map.get(lineage, :step_id))
  end

  # `tools.list`'s answer after its handler, on either plane: inside a
  # running chain first kept to what the chain reaches, inside a turn to
  # what a turn's call may reach, then each declaration projected into
  # MCP's Tool object (`Prima.MCP.Message.tool/1`), the shape the
  # operation's callers read. The chain keeps internal actions through the
  # same two questions `call_in_chain/5` asks per call (the :in_chain plane
  # and the chain authority's tool grants), and external `server:tool`
  # entries only when the authority's tool_servers grants cover them; a
  # turn keeps internal actions on the :in_chain plane and its person's
  # outside tools, which the handler already narrowed to what the person
  # may call. Per-call enforcement stays with the gate; this keeps the
  # catalogue from advertising what a call would be denied, and the
  # untrusted upstream descriptions from reaching an agent that holds no
  # grant.
  defp discovered(
         {:admitted, {:ok, %{tools: tools} = listing}, meta, elapsed},
         "tools",
         %{"action" => "list"},
         ctx,
         scope
       )
       when is_list(tools) do
    listing =
      case scope do
        nil -> listing
        :turn -> %{tools: in_chain_tools(tools)}
        %Prima.Authority{} = authority -> %{tools: granted_tools(tools, ctx, authority)}
      end

    projected = Enum.map(listing.tools, &Prima.MCP.Message.tool/1)
    {:admitted, {:ok, %{listing | tools: projected}}, meta, elapsed}
  end

  defp discovered(outcome, _name, _args, _ctx, _scope), do: outcome

  # A turn's listing: each internal tool kept to its in-chain actions, and
  # every outside tool the handler listed.
  defp in_chain_tools(tools) do
    {internal, external} = Enum.split_with(tools, &(not String.contains?(&1.name, ":")))

    internal
    |> Enum.map(fn %{operations: operations} = tool ->
      Operation.restrict(tool, for(%{action: a, planes: p} <- operations, :in_chain in p, do: a))
    end)
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(external)
  end

  defp granted_tools(tools, ctx, authority) do
    {internal, external} = Enum.split_with(tools, &(not String.contains?(&1.name, ":")))

    granted_internal_tools(internal, authority) ++
      granted_external_tools(ctx, authority, external)
  end

  # The internal half: the plane question `Sanctum.Catalog.in_chain_view/1`
  # asks, conjoined with the authority's tool grants — mirroring dispatch,
  # where check_in_chain_reachable runs before the transition's tool_bound.
  # No resources, no catalogue: fail closed like the external arm.
  defp granted_internal_tools(_internal, %{resources: :none}), do: []

  defp granted_internal_tools(internal, authority) do
    internal
    |> Enum.map(&prune_to_granted(&1, authority))
    |> Enum.reject(&is_nil/1)
  end

  defp prune_to_granted(%{name: name, operations: operations} = tool, authority) do
    granted =
      for %{action: action, planes: planes} <- operations,
          :in_chain in planes,
          Prima.Authority.Transition.tool_granted?(authority, name, action),
          do: action

    Operation.restrict(tool, granted)
  end

  defp granted_external_tools(_ctx, _authority, []), do: []

  defp granted_external_tools(ctx, authority, external) do
    case authority.resources do
      %{tool_servers: [_ | _]} ->
        external
        |> Enum.group_by(fn %{name: name} -> name |> String.split(":", parts: 2) |> hd() end)
        |> Enum.flat_map(fn {server_name, tools} ->
          digest = resolve_server_digest(ctx, server_name)

          Enum.filter(tools, fn %{name: name} ->
            case String.split(name, ":", parts: 2) do
              [_, remote] ->
                Prima.Authority.Transition.external_tool_granted?(authority, digest, remote)

              _ ->
                false
            end
          end)
        end)
        |> Enum.sort_by(& &1.name)

      _ ->
        []
    end
  end

  # The transition's target, and — for a proxied tool — the server row
  # its digest was derived from, so dispatch speaks to that revision.
  defp in_chain_target(ctx, name, args) do
    case String.split(name, ":", parts: 2) do
      [server_name, remote_tool] ->
        # The edge names the server by digest, so patterns match the
        # REMOTE tool name — the server prefix would make every pattern
        # server-qualified twice.
        {server, digest} = resolve_server(ctx, server_name)
        {:ok, {:external_tool, %{server_digest: digest, tool: remote_tool}}, server}

      _ ->
        case args["action"] do
          action when is_binary(action) and action != "" ->
            {:ok, {:tool, %{tool: name, action: action}}, nil}

          _ ->
            {:error, "In-chain call to '#{name}' requires an action"}
        end
    end
  end

  # The named server's row and its consent identity, derived from the
  # row's stored configuration at every read: a cached digest is the copy
  # someone forgets to drop when the row changes, and the row itself is
  # handed on to dispatch so both see one revision. A missing or
  # unreadable server resolves to no row and a digest no edge can name —
  # fail closed, not fail absent. The row is read under the caller's actor,
  # so a chain reaches only a server its own athanor holds, and it is read
  # before the authority's step and any handler.
  defp resolve_server(ctx, server_name) do
    with {:ok, server} <- Sanctum.Proxy.impl!().server_row(ctx, server_name),
         {:ok, digest} <- Sanctum.ToolServerDigest.from_server(server) do
      {server, digest}
    else
      _ -> {nil, "sha256:unresolved-server"}
    end
  end

  defp resolve_server_digest(ctx, server_name), do: elem(resolve_server(ctx, server_name), 1)

  # A declared action is authorized before its remaining fields are
  # validated. Missing or unknown action identity stays a cast error so
  # every ingress reports the same refusal. Remote `server:tool` names
  # take the access every outside tool is declared with, then the storage
  # reserve's admission, before any budget is taken
  # (`Sanctum.Catalog.authorize_proxied/3`).
  defp authorize_declared_action(name, ctx, args, in_chain?) do
    if String.contains?(name, ":") do
      Catalog.authorize_proxied(name, ctx, in_chain?)
    else
      case Catalog.lookup(name) do
        {:ok, {_module, meta}} -> authorize_declared_action(name, meta, ctx, args, in_chain?)
        :miss -> :ok
      end
    end
  end

  defp authorize_declared_action(name, meta, ctx, args, in_chain?) when is_map(meta) do
    action = args["action"]

    if is_binary(action) and match?(%{}, Annotations.annotation(meta, action)) do
      Catalog.authorize_annotated_action(name, meta, ctx, args, in_chain?)
    else
      :ok
    end
  end

  # Remote tools carry their own schemas and are not local operation providers.
  defp validate_chain_arguments(name, args) do
    if String.contains?(name, ":"), do: {:ok, args}, else: Catalog.validate_arguments(name, args)
  end

  # The gate. Every call, on either plane, is decided here once: the
  # caller's authorization and the arguments' cast and, for a chain's call,
  # the calling execution's standing, the authority's step and its charge —
  # inside the control-plane fence, before any handler runs. A refusal
  # made here carries `stage: :admission`; what a handler or the call's
  # own ending answers is the execution's.
  #
  # Each decision is recorded once (`Sanctum.Decisions`): a refusal where
  # it is made, an admission after the last check and before the work
  # runs, and the admitted work's completion on this process once it
  # returns. The call's identity exists before the first check.
  defp do_call(name, %Context{} = ctx, args, opts) when is_map(args) do
    call_id = call_id!(Keyword.get(opts, :call_id))
    inserted_at = DateTime.utc_now()

    arm = Keyword.get(opts, :arm, :external)
    in_chain? = arm != :external
    opts = Keyword.put(opts, :in_chain, in_chain?)

    # Every call belongs to an ingress request. One that arrived over a
    # transport already carries it; an internal caller has none, so it becomes
    # its own root. The handler is handed the admission it runs inside.
    ctx = if is_nil(ctx.request_id), do: %{ctx | request_id: Prima.UUID7.request_id()}, else: ctx
    ctx = %{ctx | call_id: call_id}

    action = args["action"]
    # The call log never holds an argument's bulk content, only its
    # size and digest (`Sanctum.Catalog.logged_input/2`).
    logged_args = Catalog.logged_input(name, args)

    logged_args =
      if in_chain?, do: put_lineage(logged_args, Keyword.get(opts, :lineage)), else: logged_args

    audit = %{
      ctx: ctx,
      call_id: call_id,
      parent_call_id: if(in_chain?, do: parent_call_id(Keyword.get(opts, :lineage))),
      plane: if(in_chain?, do: :in_chain, else: :external),
      tool: bounded(name),
      name: name,
      inserted_at: inserted_at,
      recorded?: Sanctum.Catalog.recorded?(name, action),
      projection: %{input: logged_args},
      # The arguments as the caller sent them, held for a refusal's check
      # against their declarations (`undeclared_withheld/1`) and never
      # stored: the row holds `logged_args`.
      raw_input: args
    }

    opts =
      opts
      |> Keyword.put(:action, action)
      |> Keyword.put(:audit, audit)
      |> Keyword.put(:waits, Catalog.waits?(name, action))

    # An opening that lost the lease dispatches nothing, catalogued or
    # proxied, and takes no budget: the endpoint's plug refuses new
    # requests, but a connected console, an in-process caller and a
    # running chain's next call all arrive here without passing it.
    outcome =
      if Arca.ControlPlane.held?(ctx.instance),
        do: route(name, ctx, args, opts, arm),
        else: refused(opts, args, Refusals.admission(:control_plane_lost))

    settle(audit, outcome)
  end

  # The call's identity: the entry's, when it minted one before its own
  # checks, else a new one (`Sanctum.Decisions.call_id!/1`).
  defp call_id!(call_id), do: Sanctum.Decisions.call_id!(call_id)

  # The call that admitted the calling execution, as the host stamped it
  # on the lineage — never anything the guest's arguments carry. A turn's
  # lineage names none: a turn has no admitting call.
  defp parent_call_id(%{call_id: "call_" <> _ = call_id}), do: call_id
  defp parent_call_id(_lineage), do: nil

  # A decision's operation names, as stored (`Sanctum.Decisions.bounded/1`).
  defp bounded(value), do: Sanctum.Decisions.bounded(value)

  defp action_of(args), do: bounded(args["action"])

  # The call admitted: its decision recorded, then the work run. The
  # duration is the work's alone.
  defp admitted(opts, args, run) do
    decide(Keyword.fetch!(opts, :audit), :admitted, action_of(args), nil)
    started = System.monotonic_time()
    {result, meta} = run.()
    elapsed = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
    {:admitted, result, meta, elapsed}
  end

  # The call refused before any work ran: its decision recorded, the
  # refusal answered.
  defp refused(opts, args, %Prima.Refusal{} = refusal) do
    audit = opts |> Keyword.fetch!(:audit) |> undeclared_withheld()
    decide(audit, :refused, action_of(args), refusal)
    {:refused, {:error, refusal}}
  end

  # A refused call's row holds no argument its own declaration refuses:
  # each top-level argument the operation declares whose value, as the
  # caller sent it, fails that declaration, as the cast checks it
  # (`Prima.Arg.cast/2`), is the sanitizer's placeholder, so a malformed
  # value — whatever it carries — never reaches the log; one that passes
  # is logged as the row's projection holds it, bulk content as its size
  # and digest. An argument the operation does not declare, and a tool the
  # catalog does not hold, are left to the row's sanitizer
  # (`Sanctum.CallLog`), as every input is.
  defp undeclared_withheld(%{projection: %{input: input} = projection, raw_input: raw} = audit)
       when is_map(input) and is_map(raw) do
    case declared_args(audit.name, raw) do
      declared when map_size(declared) == 0 ->
        audit

      declared ->
        input =
          Map.new(input, fn {key, logged} ->
            {key, withheld(declared, key, Map.get(raw, key), logged)}
          end)

        %{audit | projection: %{projection | input: input}}
    end
  end

  defp undeclared_withheld(audit), do: audit

  defp declared_args(name, input) do
    action = input["action"] || input[:action]

    with {:ok, {_module, %{operations: operations}}} <- Catalog.lookup(name),
         %Operation{args: args} <- Enum.find(operations, &(&1.action == action)) do
      Map.new(args, &{&1.name, &1})
    else
      _ -> %{}
    end
  end

  defp withheld(declared, key, sent, logged) do
    with %Prima.Arg{} = arg <- Map.get(declared, key),
         {:error, _message} <- Prima.Arg.cast([arg], %{key => sent}) do
      Prima.Sanitizer.placeholder()
    else
      _ -> logged
    end
  end

  # An admitted call `Sanctum.Catalog.recorded?/2` leaves out (discovery,
  # the audit's own reads, the shell's reads of the caller's own state) is
  # neither appended nor emitted. A refusal of any call is both: it is what
  # an audit exists to see.
  defp decide(%{recorded?: false}, :admitted, _action, _refusal), do: :ok

  defp decide(audit, admission, action, refusal) do
    ctx = audit.ctx

    decision = %Prima.Decision{
      call_id: audit.call_id,
      parent_call_id: audit.parent_call_id,
      request_id: ctx.request_id,
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      plane: audit.plane,
      tool: audit.tool,
      action: action,
      inserted_at: audit.inserted_at,
      admission: admission,
      refusal_class: refusal && refusal.class,
      reason: refusal && Refusals.render(refusal)
    }

    Sanctum.Decisions.open(ctx, decision, audit.projection)
  end

  # The admitted work's completion, recorded by the process that ran it
  # once it returned; the answer is the work's either way.
  defp settle(_audit, {:refused, result}), do: result
  defp settle(%{recorded?: false}, {:admitted, result, _meta, _elapsed}), do: result

  defp settle(audit, {:admitted, result, meta, elapsed}) do
    Sanctum.Decisions.close(audit.ctx, audit.call_id, %{
      result: result,
      duration_ms: elapsed,
      routed_to: Map.get(meta, :routed_to)
    })

    result
  end

  # A chain's call: the calling execution's standing, the in-chain plane,
  # the caller's own authorization, the cast, and then the authority's
  # step on the target the cast arguments name — in that order, so a
  # refusal of any earlier conjunct takes no budget.
  defp route(name, ctx, args, opts, :chain) do
    authority = Keyword.fetch!(opts, :authority)

    with :ok <- chain_standing(ctx, Keyword.fetch!(opts, :lineage)),
         :ok <- Catalog.in_chain_reachability(name, args),
         :ok <- authorize_declared_action(name, ctx, args, true),
         {:ok, cast} <- validate_chain_arguments(name, args),
         {:ok, target, server} <- in_chain_target(ctx, name, cast),
         {:ok, _resource} <-
           authority_step(ctx.instance, authority, target, hold(ctx, authority, opts)) do
      # The server row the transition was judged on is the one dispatch
      # speaks to — one revision per call, never a second read that a
      # change in between could answer.
      charged(name, ctx, cast, authority, Keyword.put(opts, :server, server))
    else
      # Recorded with the arguments as the caller sent them.
      {:error, reason} -> refused(opts, args, Refusals.admission(reason))
    end
  end

  # A turn's call: the turn's standing at its fence, the in-chain plane,
  # the person's own authorization and the cast, in that order, and then
  # one of the turn's places, so a refusal of any of them takes none. The
  # server row the call was judged on is the one dispatch speaks to.
  defp route(name, ctx, args, opts, :turn) do
    with :ok <- turn_standing(ctx, Keyword.fetch!(opts, :lineage)),
         :ok <- Catalog.in_chain_reachability(name, args),
         :ok <- authorize_declared_action(name, ctx, args, true),
         {:ok, cast} <- validate_chain_arguments(name, args),
         {:ok, _target, server} <- in_chain_target(ctx, name, cast) do
      placed(name, ctx, cast, Keyword.put(opts, :server, server))
    else
      # Recorded with the arguments as the caller sent them.
      {:error, reason} -> refused(opts, args, Refusals.admission(reason))
    end
  end

  defp route(name, ctx, args, opts, :external) do
    case Catalog.lookup(name) do
      {:ok, {_module, meta}} ->
        with :ok <- authorize_declared_action(name, ctx, args, false),
             {:ok, cast} <- Operation.cast(meta, args) do
          name
          |> dispatch(ctx, cast, opts)
          |> discovered(name, cast, ctx, nil)
        else
          # Recorded with the arguments as the caller sent them.
          {:error, reason} -> refused(opts, args, Refusals.admission(reason))
        end

      # A name the table does not hold: a proxied `server:tool` is admitted
      # by the same check a chain's call passes.
      :miss ->
        case authorize_declared_action(name, ctx, args, false) do
          :ok -> dispatch(name, ctx, args, opts)
          {:error, reason} -> refused(opts, args, Refusals.admission(reason))
        end
    end
  end

  defp authority_step(instance, authority, target, hold) do
    # Taken guarded: the slot's holder, this process, is watched from the
    # instant it holds it, so a stop inside the charge leaves no slot.
    case Sanctum.Authority.step(instance, authority, :call, target, hold) do
      {:allow_tool, resource} ->
        {:ok, resource}

      # Rostered reasons (`Prima.Refusal`), which the table renders in the
      # authority vocabulary's own sentence and classes `forbidden`.
      {:deny, reason} ->
        {:error, {:invoke_denied, reason}}

      {:invalid, {:malformed_target, _fun, _tag} = malformed} ->
        {:error, {:invoke_invalid, malformed}}
    end
  end

  # How a slot is guarded: a call that waits names its charge's row, which
  # its holder's death gives back with the slot, since it has no effect
  # left to finish and no window to pass (`Sanctum.Authority.BudgetGuard`).
  # Any other call's row stands until its window passes.
  defp hold(%Context{athanor_id: athanor_id} = ctx, authority, opts)
       when is_binary(athanor_id) do
    slot = Keyword.fetch!(opts, :slot)

    case {Keyword.get(opts, :waits, false), Keyword.get(opts, :charge)} do
      {true, %{id: id}} -> {:guarded, slot, {Context.actor(ctx), authority.budget.id, id}}
      _ -> {:guarded, slot}
    end
  end

  defp hold(_ctx, _authority, opts), do: {:guarded, Keyword.fetch!(opts, :slot)}

  # The transition charged the invoke budget; this process
  # holds the slot, guarded from the instant it took it
  # (`authority_step/4`), and a kill would skip the `after` — the guard
  # releases on :DOWN. With a charge identity the hold is a row too,
  # reclaimable past the dispatcher's own timeout; a waiting call's row
  # has none, and is given back at its end, at its holder's death
  # (`hold/3`), or at its attempt's end.
  defp charged(name, ctx, args, authority, opts) do
    # The window starts before the charge is taken, so the row's deadline,
    # set inside the charge's transaction, is after the handler's.
    started = System.monotonic_time(:millisecond)
    window_ms = window(opts)

    case Sanctum.Authority.take_charge(
           Context.actor(ctx),
           authority,
           Keyword.get(opts, :charge),
           Keyword.fetch!(opts, :slot),
           window_ms
         ) do
      :ok ->
        dispatch_opts =
          opts
          |> Keyword.put(:hold, hold_of(authority, Keyword.get(opts, :charge)))
          |> held_until(window_ms && started + window_ms - @give_back_margin_ms)
          |> Keyword.drop([:charge, :slot, :authority, :holder_window_ms])

        try do
          name
          |> dispatch(ctx, args, dispatch_opts)
          |> discovered(name, args, ctx, authority)
        after
          Sanctum.Authority.release_invoke(
            ctx.instance,
            authority.budget.id,
            Keyword.fetch!(opts, :slot)
          )

          release_row(ctx, authority, opts)
        end

      {:error, reason} ->
        # The row refused the call, and gave back the slot the transition
        # charged, with its guard.
        refused(opts, args, Refusals.admission(reason))
    end
  end

  # A turn's admitted call, holding one of its turn's places under a key
  # of its own while it runs: given back when the dispatch returns, and at
  # this process's death by the place's guard.
  defp placed(name, ctx, args, opts) do
    %{turn_id: turn_id, fence: fence} = Keyword.fetch!(opts, :lineage)
    key = Prima.UUID7.generate_id("slot")

    case Sanctum.Authority.take_turn_place(ctx.instance, turn_id, fence, key) do
      :ok ->
        try do
          name
          |> dispatch(ctx, args, opts)
          |> discovered(name, args, ctx, :turn)
        after
          Sanctum.Authority.give_back_turn_place(ctx.instance, turn_id, fence, key)
        end

      {:error, reason} ->
        refused(opts, args, Refusals.admission({:invoke_denied, reason}))
    end
  end

  # A call's window: none for a call that waits (`Sanctum.Catalog.waits?/2`),
  # else the one given or the default timeout.
  defp window(opts) do
    if Keyword.get(opts, :waits, false),
      do: nil,
      else: Keyword.get(opts, :holder_window_ms, @tool_timeout_ms)
  end

  # A chain's call runs until its charge's window's deadline, on this
  # member's monotonic clock; one that waits has none.
  defp held_until(opts, nil), do: opts
  defp held_until(opts, deadline), do: Keyword.put(opts, :deadline, deadline)

  # The admitted call, run: a catalogued tool's handler, or — on a miss —
  # the proxy port for a `server:tool` name, once it has resolved the name
  # and the call is admitted.
  defp dispatch(name, ctx, args, opts) do
    in_chain? = Keyword.fetch!(opts, :in_chain)
    args = if in_chain?, do: put_lineage(args, Keyword.get(opts, :lineage)), else: args

    case Catalog.lookup(name) do
      {:ok, {module, _meta}} ->
        admitted(opts, args, fn ->
          result =
            execute_tool_call(name, ctx, opts, fn ->
              module.handle(name, handler_input(module, ctx), args)
            end)

          # The row names the service that answered, as `system.status`
          # names it.
          {result, %{routed_to: Sanctum.Services.service_name(module)}}
        end)

      :miss ->
        proxied(name, ctx, args, opts, in_chain?)
    end
  end

  # A namespaced name (e.g. "notion:create_page") is asked of the proxy
  # port: resolved first — the server, the tool, the plane — as part of
  # the admission, then run.
  # The caller was authorized for an outside tool before this
  # (`authorize_declared_action/4`). The caller's plane rides along:
  # proxied tools are in-chain by declaration, and an external-plane call
  # reaches one only when the server row opts in — enforced where the row
  # is in hand, not left to the wiring. A bare unknown name resolves to
  # nothing and is refused as an unknown tool.
  defp proxied(name, ctx, args, opts, in_chain?) do
    plane = if in_chain?, do: :in_chain, else: :external
    proxy = Sanctum.Proxy.impl!()

    # A turn's call stands on the server revision it was offered under: the
    # condition its entry carries, which the server's owner checks.
    condition = for {:server_digest, digest} <- opts, do: {:digest, digest}

    case proxy.resolve(name, ctx, plane, [server: Keyword.get(opts, :server)] ++ condition) do
      {:ok, target} ->
        admitted(opts, args, fn ->
          result =
            execute_tool_call(name, ctx, opts, fn ->
              proxy.dispatch(target, ctx, args, plane,
                execution_id: Keyword.get(opts, :execution_id),
                hold: Keyword.get(opts, :hold)
              )
            end)

          {result, %{routed_to: "external:#{name}"}}
        end)

      {:error, :not_external} ->
        refused(opts, args, Refusals.admission({:unknown_tool, name}))

      {:error, reason} ->
        refused(opts, args, Refusals.admission(reason))
    end
  end

  # The one projection: after the gate has decided with the full context,
  # an `:actor` provider is handed the actor alone — no credential, no
  # permission set, no session reaches a handler that declared it needs
  # none.
  defp handler_input(module, ctx) do
    case Prima.Provider.context_kind(module) do
      :actor -> Context.actor(ctx)
      :context -> ctx
    end
  end

  # ============================================================================
  # Internal
  # ============================================================================

  # The adapter's runner. Inline is the in-process call: the handler on the
  # caller's own process, with a raised authorization refusal answered as
  # the refusal it is and any other crash contained to this call.
  # Supervised runs the handler under `async_nolink`, never `Task.async`:
  # the caller is the request process, which does not trap exits, so a
  # linked handler that raised would kill the request with a link exit
  # signal, which no try/rescue catches, and answer a bare 500 instead of a
  # JSON-RPC error. A raise is caught inside the task, where the handler
  # is called (`call_handler/1`), and comes back as its answer; without a
  # link, an exit arrives as `{:exit, reason}` from `yield/2`.
  # A handler that does not answer is answered by `unanswered/3`, on
  # either plane and under either runner.
  defp execute_tool_call(name, ctx, opts, execute_fn) do
    action = Keyword.get(opts, :action)
    timeout_ms = handler_timeout(opts)

    cond do
      is_integer(timeout_ms) and timeout_ms <= 0 ->
        {:error, {:timeout, "Tool #{name} ran out of its time before it started"}}

      Keyword.get(opts, :runner, :inline) == :inline ->
        run_inline({name, action}, execute_fn)

      true ->
        run_supervised({name, action}, ctx, opts, timeout_ms, execute_fn)
    end
  end

  # What is left of a charged call's window (`held_until/3`), else the
  # default timeout; none for a call that waits.
  defp handler_timeout(opts) do
    case {Keyword.get(opts, :deadline), Keyword.get(opts, :waits, false)} do
      {nil, true} -> :infinity
      {nil, false} -> @tool_timeout_ms
      {deadline, _waits} -> deadline - System.monotonic_time(:millisecond)
    end
  end

  defp run_inline(op, execute_fn) do
    answer(op, call_handler(execute_fn))
  catch
    :exit, reason -> exited(op, reason)
  end

  # The handler called where it runs, on either runner: a raise is learnt
  # here, as a raise, so neither runner tells a crash from an exit by the
  # shape of an exit's payload. A raised authorization refusal
  # (`Context.athanor!/1`, `require_tenant!/1`) is the refusal it is: no
  # error log, and the reason travels, not the sentence, so the wire
  # boundary renders it as it renders the returned form. An exit is not
  # caught here: it ends the handler's process, or the inline runner's
  # call, and is answered as an exit.
  defp call_handler(execute_fn) do
    {:answered, execute_fn.()}
  rescue
    refusal in Sanctum.UnauthorizedError -> {:answered, {:error, refusal.reason}}
    exception -> {:raised, exception, __STACKTRACE__}
  end

  defp answer(_op, {:answered, result}), do: result

  defp answer({name, _action} = op, {:raised, exception, stacktrace}) do
    Logger.error(
      "[Sanctum.Dispatch] Tool #{name} crashed: " <>
        Prima.LogFilter.format_exception(:error, exception, stacktrace)
    )

    # The tuple carries only the tool's name — the exception's own message
    # can hold a query, a path, or the offending bytes, and this tuple
    # renders verbatim on the wire (`Prima.Refusal.message/1`).
    unanswered(op, :crashed, {:crashed, "Tool #{name} crashed"})
  end

  defp exited({name, _action} = op, reason) do
    Logger.error(
      "[Sanctum.Dispatch] Tool #{name} exited: #{Prima.LogFilter.inspect_reason(reason)}"
    )

    unanswered(op, :exited, {:exit, "Tool #{name} exited unexpectedly"})
  end

  defp run_supervised({name, _action} = op, ctx, opts, timeout_ms, execute_fn) do
    waits? = Keyword.get(opts, :waits, false)

    case Keyword.get(opts, :cancel_handle) do
      nil ->
        supervise(op, ctx, nil, {timeout_ms, waits?}, execute_fn)

      handle ->
        # Claimed before the task exists, so a cancel that lands first is
        # seen when the task registers, and the handler never runs.
        case Sanctum.RunningTasks.claim(ctx.instance, handle) do
          :ok -> supervise(op, ctx, handle, {timeout_ms, waits?}, execute_fn)
          :cancelled -> {:error, {:cancelled, "Tool #{name} was cancelled"}}
        end
    end
  end

  defp supervise({name, _action} = op, ctx, handle, {timeout_ms, waits?}, execute_fn) do
    # Registered under the request id `do_call/4` guarantees, which is
    # also the request's progress topic (`Cyfr.Bus.progress/2`) — one
    # identity per request across both subsystems. The transport cancels
    # through this when its caller hangs up.
    #
    # The claim is taken before the task exists and the task registers
    # against it from inside itself before the handler runs, so a cancel
    # that lands in between is seen at the registration and the handler
    # never runs.
    request_id = ctx.request_id
    claim = Sanctum.RunningTasks.claim_request(ctx.instance, request_id)

    logger_metadata = Prima.LoggerContext.capture()
    claimer = self()

    task_fn = fn ->
      Prima.LoggerContext.restore(logger_metadata)
      if waits?, do: Sanctum.RunningTasks.wakeable(claimer)

      # A refused registration exits with a reason of its own: the
      # handler never ran, so the call is cancelled whatever its action.
      case register_task(ctx.instance, request_id, claim, handle) do
        :ok -> call_handler(execute_fn)
        _refused -> exit(@not_started)
      end
    end

    awaited =
      if waits? do
        run_waiting(task_fn)
      else
        task = Task.Supervisor.async_nolink(Sanctum.Gate.TaskSupervisor, task_fn)
        Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill)
      end

    result =
      case awaited do
        :woken ->
          {:ok, Prima.Operation.woken_answer()}

        {:ok, outcome} ->
          answer(op, outcome)

        {:exit, @not_started} ->
          {:error, {:cancelled, "Tool #{name} was cancelled"}}

        {:exit, :cancelled} ->
          unanswered(op, :cancelled, {:cancelled, "Tool #{name} was cancelled"})

        {:exit, reason} ->
          exited(op, reason)

        nil ->
          Logger.error("[Sanctum.Dispatch] Tool #{name} timed out after #{timeout_ms}ms")

          unanswered(
            op,
            :timed_out,
            {:timeout, "Tool #{name} timed out after #{timeout_ms}ms"}
          )
      end

    Sanctum.RunningTasks.unregister(ctx.instance, request_id, claim)
    if handle, do: Sanctum.RunningTasks.release_handle(ctx.instance, handle)
    result
  end

  # A call that waits runs in a task whose monitor this process holds, so
  # its answer, its exit, a wake and its handler's word are read in one
  # receive. The task starts its work only once the monitor is taken, so
  # its exit is never read as `:noproc`, and it ends with no work done if
  # this process dies first.
  defp run_waiting(task_fn) do
    claimer = self()
    tag = make_ref()

    started =
      Task.Supervisor.start_child(Sanctum.Gate.TaskSupervisor, fn ->
        watch = Process.monitor(claimer)

        receive do
          {^tag, :go} -> send(claimer, {tag, task_fn.()})
          {:DOWN, ^watch, :process, _pid, _reason} -> :ok
        end
      end)

    case started do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        send(pid, {tag, :go})
        await_waiting({pid, monitor, tag}, false, false)

      {:error, reason} ->
        {:exit, reason}
    end
  end

  # A call that waits, awaited as long as it takes, and answered early
  # once both a wake (`Sanctum.RunningTasks.wake/1`) and its handler's word
  # that it waits (`Sanctum.RunningTasks.waiting/0`) have come, in either
  # order: a handler refused by a check of its own answers its refusal
  # whatever woke it. A handler that answered or exited meanwhile keeps
  # that: its answer comes before its end, so it is read once the end is.
  defp await_waiting({pid, monitor, tag}, true = _woken?, true = _waiting?) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, _pid, reason} ->
        receive do
          {^tag, outcome} -> {:ok, outcome}
        after
          0 -> if reason == :killed, do: :woken, else: {:exit, reason}
        end
    end
  end

  defp await_waiting({pid, monitor, tag} = running, woken?, waiting?) do
    receive do
      {^tag, outcome} ->
        Process.demonitor(monitor, [:flush])
        {:ok, outcome}

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:exit, reason}

      {Sanctum.RunningTasks, :wake} ->
        await_waiting(running, true, waiting?)

      {Sanctum.RunningTasks, :waiting, ^pid} ->
        await_waiting(running, woken?, true)
    end
  end

  # A handler that ended without answering once it may have run. An effect
  # it made before it stopped is not undone by its stopping: unless its
  # action is reviewed as replay-safe (the operation's declaration, read
  # here and nowhere else), its caller learns the outcome is unknown, not
  # that it failed; a replay-safe read answers the ordinary typed error.
  defp unanswered({name, action}, how, ordinary) do
    if replay_safe?(name, action),
      do: {:error, ordinary},
      else: {:error, {:uncertain, uncertain_message(name, how)}}
  end

  @stopped %{
    crashed: "crashed",
    exited: "exited",
    cancelled: "was cancelled",
    timed_out: "timed out"
  }

  @doc """
  The sentence a call answers `{:error, {:uncertain, sentence}}` with when
  tool `name`'s handler stopped once it may have acted, by how it stopped:
  `"Tool <name> crashed; its outcome is unknown"`, and likewise for
  `:exited`, `:cancelled` and `:timed_out`. Its one definition: the gate
  answers with it and the reagent guide quotes it.
  """
  @spec uncertain_message(String.t(), :crashed | :exited | :cancelled | :timed_out) ::
          String.t()
  def uncertain_message(name, how) when is_map_key(@stopped, how),
    do: "Tool #{name} #{Map.fetch!(@stopped, how)}; its outcome is unknown"

  # Run from inside the task. `:cancelled` or `:released` from either
  # registration means the handler must not run.
  defp register_task(instance, request_id, claim, handle) do
    with :ok <- Sanctum.RunningTasks.register(instance, request_id, claim, self()) do
      if handle, do: Sanctum.RunningTasks.register_handle(instance, handle, self()), else: :ok
    end
  end

  defp replay_safe?(name, action) when is_binary(action) do
    case Catalog.get_tool(name) do
      {:ok, tool_def} -> Sanctum.Annotations.recovery(tool_def, action) == :replay_safe
      _ -> false
    end
  end

  defp replay_safe?(_name, _action), do: false
end
