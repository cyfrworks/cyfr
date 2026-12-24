# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Catalog do
  @moduledoc """
  The operation table: its load, its lookups and its boot audits.

  At boot, before any supervisor starts, `load!/0` reads every provider
  configured under `:sanctum, :tool_providers`, audits its declarations and
  writes the table into the gate's own `:persistent_term`: the table
  itself (`{Sanctum.Gate, :operations}`, tool name → `{provider, tool}`,
  each tool its native declaration, `Prima.Operation.tool/2`'s), the
  stream table (`{Sanctum.Gate, :streams}`, stream name → `{provider, stream}`,
  from each provider's `Prima.Provider.streams/1`) and, through
  `Sanctum.Resources`, the resource URI index (`{Sanctum.Gate, :resources}`). The term is this member's, written once;
  nothing refreshes, rebuilds or invalidates it, and a process that dies
  takes none of it along. Every lookup and every action enumeration reads
  it. The proxied `server:tool` tools are no provider's declarations and
  are not in it: they are the tenant's, cached per athanor by the proxy
  port (`Sanctum.Proxy`).

  Consent reads the table here: shape derivation asks which `tool.action`
  pairs it serves (`tool_actions/0`), and a request's preview names what
  one action touches (`action_declaration/1`). Before `load!/0` has written
  the table, every read of it here raises `Sanctum.Catalog.NotLoadedError`
  rather than answering a narrower roster: a shape derived from no table
  at all would grant nothing and read as an entry that asks for
  nothing.

  Callers outside the gate are admitted through `Sanctum.Gate`, whose
  dispatching entries `Sanctum.Dispatch` implements over this table, and
  read the table here. This module dispatches nothing.

  ## Usage

      Sanctum.Catalog.list_tools()
      Sanctum.Gate.call_external("retention", context, %{"action" => "get"})

  """

  require Logger

  alias Sanctum.Annotations
  alias Prima.Operation
  alias Sanctum.Context

  defmodule NotLoadedError do
    @moduledoc """
    Raised by every read of the operation table before `Sanctum.Catalog.load!/0`
    has written it. An unloaded table is not an empty one: nothing can say
    which actions exist, and nothing guesses.
    """

    defexception message:
                   "the operation table is not loaded: nothing called " <>
                     "Sanctum.Catalog.load!/0. Nothing can read the table until boot loads it."
  end

  @typedoc """
  What one `tool.action` is: its `kind` and its `resource`, the argument
  that names the resource the action touches with that resource's kind
  (`Prima.Operation`'s `resource:`), or nil when it declares none.
  """
  @type action_declaration :: %{
          kind: atom(),
          resource: {String.t(), Prima.Operation.resource_kind()} | nil
        }

  # The operation table's two terms. `Sanctum.Resources` holds the third.
  @operations {Sanctum.Gate, :operations}
  @streams {Sanctum.Gate, :streams}

  # What a stream open is judged by: the default an action declares
  # nothing beyond — a read, on the external plane, for a signed-in,
  # claimed caller, with no permission, consent class or scope.
  @stream_annotation %{kind: :read, planes: [:external]}

  # ============================================================================
  # The table
  # ============================================================================

  @doc """
  Build the operation table from the configured providers and write it,
  once, into this member's `:persistent_term`. Called by
  `Cyfr.Application.start/2` after the ports are installed and before any
  supervisor starts, so nothing that dispatches can run before the table
  exists.

  A provider that cannot load, or does not export `tools/0`, refuses the
  boot: every consent shape is digested against the table, and a partial
  table would read as the whole. A build for any environment but test
  compiles no `with_providers/2`. An action the
  gates cannot classify, a handler input the gate cannot honour, and a
  resource read the gate cannot name refuse the boot the same way.
  """
  @spec load!() :: :ok
  def load! do
    configured_providers()
    |> loadable_roster!()
    |> install!()
  end

  # The test seams: a planted provider and a read hook. Both are compiled
  # into the test build alone, so no setting of a release can narrow its
  # table or run anything on a read.
  if Mix.env() == :test do
    # The resource index's term, which `Sanctum.Resources` writes only
    # through a load: a block run on an unloaded table erases it by its key.
    @resources {Sanctum.Gate, :resources}

    # The read hook's slot in the process dictionary of the process holding it.
    @read_hook {__MODULE__, :read_hook}

    @doc false
    # The table for a block, then the table as it was. A test that plants a
    # probe provider runs it through here, synchronously (`async: false`):
    # the planted providers join the configured roster, pass the same audits
    # as a booted provider, and are gone when the block returns, however it
    # returns. `replacing:` names configured providers taken out for the
    # block, so a planted one may serve their tools under their own names.
    # A table nothing had loaded, as in the Sanctum island's suites, is
    # unloaded again.
    @spec with_providers([module()], [{:replacing, [module()]}], (-> result)) :: result
          when result: term()
    def with_providers(providers, opts \\ [], fun)
        when is_list(providers) and is_list(opts) and is_function(fun, 0) do
      for provider <- providers, not loadable?(provider) do
        raise ArgumentError,
              "#{inspect(provider)} is not a provider: it does not export tools/0"
      end

      if Keyword.keys(opts) -- [:replacing] != [],
        do: raise(ArgumentError, "with_providers takes replacing: alone")

      replaced = Keyword.get(opts, :replacing, [])
      configured = loadable_roster!(configured_providers())

      unless Enum.all?(replaced, &(&1 in configured)),
        do: raise(ArgumentError, "replacing: names a provider the catalog does not configure")

      saved = saved_table()

      try do
        configured
        |> Kernel.--(replaced)
        |> Enum.concat(providers)
        |> Enum.uniq()
        |> install!()

        fun.()
      after
        restore_table(saved)
      end
    end

    defp saved_table do
      case :persistent_term.get(@operations, nil) do
        nil ->
          :not_loaded

        operations ->
          {operations, table!(@streams), Sanctum.Resources.table()}
      end
    end

    defp restore_table(:not_loaded) do
      for key <- [@operations, @streams, @resources], do: :persistent_term.erase(key)
      :ok
    end

    defp restore_table({operations, streams, resources}) do
      :persistent_term.put(@operations, operations)
      :persistent_term.put(@streams, streams)
      Sanctum.Resources.put(resources)
    end

    @doc false
    # Runs `fun` with `hook` called just before each read of the action
    # roster (`tool_actions/0`) made by this process or by a process started
    # on its behalf (one whose `$callers` names it), then removes the hook
    # however `fun` returns. A test counts those reads with it and moves
    # state between two of them. The hook is held in the holding process's
    # own dictionary, so no other test's reads reach it; one that keeps
    # state keeps it where every reading process can reach it.
    @spec with_read_hook((-> term()), (-> result)) :: result when result: term()
    def with_read_hook(hook, fun) when is_function(hook, 0) and is_function(fun, 0) do
      previous = Process.put(@read_hook, hook)

      try do
        fun.()
      after
        if previous,
          do: Process.put(@read_hook, previous),
          else: Process.delete(@read_hook)
      end
    end

    defp read_hook do
      case Process.get(@read_hook) || Enum.find_value(callers(), &held_hook/1) do
        nil -> :ok
        hook -> hook.()
      end
    end

    defp callers, do: Process.get(:"$callers", [])

    defp held_hook(pid) when is_pid(pid) do
      with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
           {@read_hook, hook} <- List.keyfind(dictionary, @read_hook, 0) do
        hook
      else
        _none -> nil
      end
    end

    defp held_hook(_name), do: nil
  else
    defp read_hook, do: :ok
  end

  # The configured providers this boot can load. One that cannot refuses
  # the boot.
  defp loadable_roster!(configured) do
    case Enum.reject(configured, &loadable?/1) do
      [] -> configured
      missing -> refuse_unloadable!(missing)
    end
  end

  @spec refuse_unloadable!([module()]) :: no_return()
  defp refuse_unloadable!(missing) do
    raise "configured tool providers failed to load: #{inspect(missing)} — " <>
            "a catalog missing a provider leaves its operations unknown; refusing to boot"
  end

  defp install!(providers) do
    audit!(audit_action_kinds(providers), "tool annotations failed the catalog audit", fn f ->
      "#{f.tool}.#{f.action}: #{f.reason}"
    end)

    audit!(
      audit_context_kinds(providers),
      "provider handler inputs failed the catalog audit",
      &"#{inspect(&1.provider)}: #{&1.reason}"
    )

    audit!(
      audit_resource_schemes(providers),
      "resource declarations failed the catalog audit",
      &inspect/1
    )

    streams = stream_table!(providers)

    operations =
      for module <- providers, tool <- module.tools(), into: %{} do
        {tool.name, {module, canonical(tool)}}
      end

    :persistent_term.put(@operations, operations)
    :persistent_term.put(@streams, streams)
    Sanctum.Resources.put(Sanctum.Resources.build(providers))

    Logger.info(
      "[Sanctum.Catalog] loaded #{map_size(operations)} tools from #{length(providers)} providers"
    )

    :ok
  end

  # Every provider's declared streams, by name. A declaration
  # `Prima.Provider.streams/1` refuses, or one name two providers declare,
  # refuses the boot: an open names a stream, and a name that could mean
  # either would let one provider's grammar and bound admit the other's.
  defp stream_table!(providers) do
    declared =
      for module <- providers,
          stream <- declared_streams!(module),
          do: {stream.name, {module, stream}}

    audit!(
      case for {name, entries} <- Enum.group_by(declared, &elem(&1, 0), &elem(elem(&1, 1), 0)),
               length(entries) > 1,
               do: %{stream: name, providers: entries} do
        [] -> :ok
        findings -> {:error, findings}
      end,
      "stream declarations failed the catalog audit",
      &"#{&1.stream}: declared by #{inspect(&1.providers)}"
    )

    Map.new(declared)
  end

  defp declared_streams!(module) do
    Prima.Provider.streams(module)
  rescue
    exception in ArgumentError ->
      reraise "stream declarations failed the catalog audit; refusing to boot:\n  - " <>
                Exception.message(exception),
              __STACKTRACE__
  end

  defp audit!(:ok, _what, _line), do: :ok

  defp audit!({:error, findings}, what, line) do
    raise "#{what}; refusing to boot:\n" <>
            Enum.map_join(findings, "\n", &("  - " <> line.(&1)))
  end

  # A tool as the table holds it: rebuilt from its operations, so the
  # schema and annotations are the declarations' and nothing else.
  defp canonical(tool) do
    meta =
      Operation.tool(
        Map.fetch!(tool, :operations),
        Map.to_list(Map.take(tool, [:description, :title, :icons]))
      )

    if meta.name != tool.name,
      do: raise(ArgumentError, "registered tool identity does not match its operations")

    meta
  end

  # The one read of the table's terms. An unloaded table raises
  # `NotLoadedError`, never `:persistent_term`'s bare `ArgumentError`, and
  # never answers as an empty table.
  defp table!(key) do
    case :persistent_term.get(key, nil) do
      nil -> raise NotLoadedError
      term -> term
    end
  end

  @doc """
  The operation table: tool name → `{provider, tool}`. Raises
  `Sanctum.Catalog.NotLoadedError` before `load!/0` has written it, as every
  read of the table below does.
  """
  @spec operations() :: %{String.t() => {module(), map()}}
  def operations, do: table!(@operations)

  @doc """
  Every tool the table holds, its native declaration
  (`Prima.Operation.tool/2`), sorted by name. What a caller is shown is
  narrowed from these (`Sanctum.Visibility.filter_for_context/2`), and
  MCP's shape is projected from them only where MCP is served
  (`Prima.MCP.Message.tool/1`).
  """
  @spec list_tools() :: [map()]
  def list_tools do
    operations()
    |> Enum.map(fn {_name, {_module, tool}} -> tool end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Every stream the providers declare, as plain data sorted by name: what
  a tincture's declaration is checked against
  (`Compendium.Tincture.Rules.check_streams/2`) and what an open names.
  """
  @spec streams() :: [Prima.Provider.Stream.t()]
  def streams do
    table!(@streams)
    |> Enum.map(fn {_name, {_module, stream}} -> stream end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Every declared stream with the provider that declares it, sorted by
  name: what the host's boot check reads to name a stream's provider.
  """
  @spec stream_entries() :: [{module(), Prima.Provider.Stream.t()}]
  def stream_entries do
    table!(@streams)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_name, entry} -> entry end)
  end

  @doc "A stream's provider and its declaration, from the table."
  @spec lookup_stream(String.t()) :: {:ok, {module(), Prima.Provider.Stream.t()}} | :miss
  def lookup_stream(name) when is_binary(name) do
    case table!(@streams) do
      %{^name => entry} -> {:ok, entry}
      _ -> :miss
    end
  end

  @doc """
  The gate's authorization of a stream open, as an action with no
  declaration beyond the default is authorized (`@stream_annotation`):
  the same predicate (`Sanctum.Visibility.authorize/4`), on the external
  plane. `name` is the operation name the refusal carries.
  """
  @spec authorize_stream(String.t(), Context.t()) ::
          :ok | {:error, Sanctum.Unauthorized.reason()}
  def authorize_stream(name, %Context{} = ctx) when is_binary(name),
    do: Sanctum.Visibility.authorize(name, @stream_annotation, ctx, false)

  @doc """
  Narrow native declarations to the in-chain *plane*: each CYFR tool to
  its actions whose planes include `:in_chain` (`Prima.Operation.restrict/2`),
  and a tool with none dropped. A proxied `server:tool` is in-chain by
  wiring and passes through whole, mirroring `Sanctum.Gate.call_in_chain/5`.

  This is the authority-less plane view, for surfaces where no chain
  authority applies (the `tools.list entry_ref` preview). The in-chain
  catalogue a running chain sees is narrowed to its grant after the
  handler (`Sanctum.Dispatch`).
  """
  @spec in_chain_view([map()]) :: [map()]
  def in_chain_view(tools) when is_list(tools) do
    tools
    |> Enum.map(&prune_to_in_chain/1)
    |> Enum.reject(&is_nil/1)
  end

  defp prune_to_in_chain(%{operations: operations} = tool),
    do: Operation.restrict(tool, for(op <- operations, :in_chain in op.planes, do: op.action))

  defp prune_to_in_chain(%{name: name} = proxied) when is_binary(name) do
    if String.contains?(name, ":"), do: proxied
  end

  @doc "A tool's provider and its declarations, from the table."
  @spec lookup(String.t()) :: {:ok, {module(), map()}} | :miss
  def lookup(name) do
    case operations() do
      %{^name => entry} -> {:ok, entry}
      _ -> :miss
    end
  end

  @doc """
  One tool's native declaration (`Prima.Operation.tool/2`), or
  `{:error, :not_found}` for a name the table does not hold, a proxied
  `server:tool` among them.
  """
  @spec get_tool(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_tool(name) do
    case lookup(name) do
      {:ok, {_module, tool}} -> {:ok, tool}
      :miss -> {:error, :not_found}
    end
  end

  @doc """
  What `tool.action` is, for every caller that classifies an action: a
  virtual hand's kind from `Sanctum.VirtualTools`; `:external` for an
  upstream `server:tool`, which is namespaced and enumerates no verbs,
  whatever the action; otherwise the catalogued tool's declared kind. No
  default: an unknown tool or an undeclared action is nil, a visible gap.
  """
  @spec tool_kind(String.t(), String.t()) :: atom() | nil
  def tool_kind(tool, action) when is_binary(tool) and is_binary(action) do
    cond do
      kind = Sanctum.VirtualTools.kind_for(tool, action) ->
        kind

      String.contains?(tool, ":") ->
        :external

      true ->
        case get_tool(tool) do
          {:ok, declared} -> Annotations.kind(declared, action)
          {:error, :not_found} -> nil
        end
    end
  end

  def tool_kind(_tool, _action), do: nil

  @doc """
  The action verbs a tool has — a virtual hand's from `Sanctum.VirtualTools`,
  a catalogued tool's in declared order — and `[]` for a tool neither
  holds. What a `tool.*` glob stands for.
  """
  @spec tool_actions(String.t()) :: [String.t()]
  def tool_actions(tool) when is_binary(tool) do
    if Sanctum.VirtualTools.tool?(tool) do
      Sanctum.VirtualTools.actions_of(tool)
    else
      case lookup(tool) do
        {:ok, {_module, %{operations: operations}}} -> Enum.map(operations, & &1.action)
        :miss -> []
      end
    end
  end

  def tool_actions(_tool), do: []

  @doc """
  Whether a running chain can reach `tool.action` at all.

  An action reachable in-chain says so in its plane annotation; one without
  an annotation, or without `:in_chain`, fails closed. Proxied `server:tool`
  names are the `:external` bucket, in-chain by wiring.

  This is the same predicate `Sanctum.Gate.call_in_chain/5` enforces per
  call, exposed so the surface that *offers* actions — the agent capability
  matrix — offers only what the chain could actually run, instead of
  handing someone a button that fails. A chain runs a child only through
  the HostAPI's `invoke.run`, never through a tool, so the catalog is the
  only way a chain reaches an action.
  """
  @spec chain_reachable?(String.t(), String.t() | nil) :: boolean()
  def chain_reachable?(name, action) when is_binary(name) do
    match?(:ok, in_chain_reachability(name, %{"action" => action}))
  end

  @doc """
  `chain_reachable?/2` with its reason: `:ok`, or the refusal reason
  `Sanctum.Gate.call_in_chain/5` records for a name or action a running
  chain cannot reach. `args` are the call's arguments, whose `action`
  names the action.
  """
  @spec in_chain_reachability(String.t(), map()) :: :ok | {:error, term()}
  def in_chain_reachability(name, args) do
    if String.contains?(name, ":") do
      :ok
    else
      action = args["action"]

      case lookup(name) do
        {:ok, {_module, meta}} ->
          planes = Annotations.planes(meta, action)

          cond do
            is_nil(Annotations.annotation(meta, action)) ->
              with {:ok, _} <- Operation.cast(meta, args),
                   do: {:error, {:unknown_action, "#{name}.#{action}"}}

            :in_chain in planes ->
              :ok

            true ->
              {:error,
               "Tool action '#{Prima.OperationName.name(name, action)}' is not reachable from a running chain"}
          end

        :miss ->
          {:error, {:unknown_tool, name}}
      end
    end
  end

  @doc false
  # The dispatch gate: enforce the action's access annotation before the
  # handler runs — a declared action on the caller's plane, then auth,
  # scope, consent and permission through the predicate discovery asks
  # too (`Sanctum.Visibility.authorize/4`). Handlers keep only the
  # residual checks the annotation cannot express (tenant presence,
  # ownership, definition authority, the domain's finer consent arms).
  # Public solely so the discovery-parity test can ask the exact question
  # dispatch answers without executing any handler.
  @spec authorize_annotated_action(String.t(), map(), Context.t(), map(), boolean()) ::
          :ok
          | {:error,
             Sanctum.Unauthorized.reason()
             | :action_missing
             | {:unknown_action, String.t()}
             | Prima.Refusal.t()}
  def authorize_annotated_action(name, meta, ctx, args, in_chain? \\ false) do
    action = args["action"]
    annotation = Annotations.annotation(meta, action)

    cond do
      is_nil(action) ->
        {:error, :action_missing}

      is_nil(annotation) ->
        # Default-deny: an action without an access declaration is not
        # dispatchable, whatever the handler would have said.
        {:error, {:unknown_action, "#{name}.#{action}"}}

      not in_chain? and :external not in Annotations.planes(meta, action) ->
        # An action a running chain alone may call is not served outside one.
        {:error, {:unknown_action, Prima.OperationName.name(name, action)}}

      true ->
        with :ok <- Sanctum.Visibility.authorize(name, annotation, ctx, in_chain?),
             do: reserve_admits(name, meta, action, ctx, args)
    end
  end

  # Below the storage reserve's mark (`Arca.StorageReserve`) the gate
  # admits only what spends no reserve or takes authority away: a read, an
  # action declared `reduces_authority`, and, for such an action's request
  # alone, the confirmation that completes it. `confirmation.pending` is a
  # read and answers then only the caller's records of such actions
  # (`Sanctum.Providers.Confirmation`), so a client that reconnects finds
  # a revocation waiting on it; with a `request` it names one of those. A
  # request for a key's proof, a proof and a cancel are admitted only by a `ref`
  # naming one, so no other request's record is proven or spent. A
  # reference that names no record of the caller's, or a record of an
  # action not declared so, is refused alike.
  defp reserve_admits(name, meta, action, ctx, args) do
    if Arca.StorageReserve.depleted?(ctx.instance),
      do: depleted_admits(name, declared_operation(meta, action), ctx, args),
      else: :ok
  end

  defp depleted_admits("confirmation", _operation, ctx, args) do
    case {args["action"], args["request"]} do
      {"pending", nil} -> :ok
      {"pending", request} -> flagged_admits(ctx, request)
      {_proof_or_cancel, _request} -> flagged_admits(ctx, args["ref"])
    end
  end

  defp depleted_admits(_name, %Operation{reduces_authority: true}, _ctx, _args), do: :ok
  defp depleted_admits(_name, %Operation{kind: :read}, _ctx, _args), do: :ok
  defp depleted_admits(_name, _operation, _ctx, _args), do: {:error, reserve_refusal()}

  defp declared_operation(%{operations: operations}, action),
    do: Enum.find(operations, &(&1.action == action))

  defp declared_operation(_meta, _action), do: nil

  # The caller's own pending record under `reference`, in the athanor in
  # focus, asked by an action declared `reduces_authority`.
  defp flagged_request?(%Context{user_id: user_id, athanor_id: athanor_id} = ctx, reference)
       when is_binary(reference) and reference != "" and is_binary(user_id) and user_id != "" and
              is_binary(athanor_id) and athanor_id != "" do
    case Arca.PendingConfirmations.get(Context.actor(ctx), reference) do
      {:ok, %{user_id: ^user_id, operation: operation}} -> reduces_authority?(operation)
      _absent_another_or_unanswered -> false
    end
  end

  defp flagged_request?(_ctx, _reference), do: false

  defp flagged_admits(ctx, reference),
    do: if(flagged_request?(ctx, reference), do: :ok, else: {:error, reserve_refusal()})

  defp reserve_refusal, do: Prima.Refusal.classify(Arca.StorageReserve.refusal())

  # The access every outside server's tool is declared with, since the
  # table holds no operation for one: a call to it is a run like any
  # other, by a caller who signed in and holds the permission a run needs.
  @proxied_access %{auth: :required, permission: :execute}

  @doc """
  The gate's admission of an outside server's tool, `name` a
  `server:tool` the table declares no operation for: the access every
  such tool is declared with (signed in, holding `execute`, as a run),
  decided as a declared action's is (`Sanctum.Visibility.authorize/4`),
  then, for a root call of a `server:tool`, the caller's API key's: a key
  narrowed to named tools is admitted only to the outside tools it lists
  (`Sanctum.ApiKey.admit_tool/2`); in a chain the tool is a dependency of
  the root the key started, and its grant decides, as for a reagent's,
  then the storage reserve's: an outside call is not a read and takes no
  authority away, so while the reserve is depleted it is refused before
  anything is written.

  It is the one place a caller's standing to call an outside tool is
  decided, for a call on either plane (`Sanctum.Dispatch`) and for
  discovery (`Sanctum.Visibility.external_tools/1`); the server, the tool
  and the plane are the proxy port's to resolve after it.
  """
  @spec authorize_proxied(String.t(), Context.t(), boolean()) :: :ok | {:error, term()}
  def authorize_proxied(name, %Context{} = ctx, in_chain?) when is_binary(name) do
    with :ok <- Sanctum.Visibility.authorize(name, @proxied_access, ctx, in_chain?),
         :ok <- key_admits(name, ctx, in_chain?) do
      if Arca.StorageReserve.depleted?(ctx.instance), do: {:error, reserve_refusal()}, else: :ok
    end
  end

  # Discovery's own admission names no tool (`"tools/list"`), so only a
  # `server:tool` is asked of the key; its tools are then each asked. A
  # call in a chain is not asked: the key was asked of the chain's root.
  defp key_admits(name, ctx, in_chain?) do
    if String.contains?(name, ":") and not in_chain? do
      case Sanctum.ApiKey.admit_tool(ctx, {:outside, name}) do
        :ok -> :ok
        {:error, reason} -> {:error, Prima.Refusal.classify(reason)}
      end
    else
      :ok
    end
  end

  @doc """
  Whether the table declares the action `name` (`tool.action`)
  `reduces_authority` (`Prima.Operation`): one of the few the gate admits
  while the storage reserve is depleted. False for a name the table does
  not hold.
  """
  @spec reduces_authority?(String.t()) :: boolean()
  def reduces_authority?(name) when is_binary(name) do
    with {:ok, {tool, action}} <- Prima.OperationName.parse(name),
         {:ok, {_module, meta}} <- lookup(tool),
         %Operation{reduces_authority: true} <- declared_operation(meta, action) do
      true
    else
      _ -> false
    end
  end

  @doc """
  What a person reads of a change of the action `name` (`tool.action`)
  that waits for their confirmation: the `words` the table declares for
  it (`Prima.Operation`). Nil for an action that declares none and for a
  name the table does not hold.
  """
  @spec words(String.t()) :: Operation.words() | nil
  def words(name) when is_binary(name) do
    with {:ok, {tool, action}} <- Prima.OperationName.parse(name),
         {:ok, {_module, meta}} <- lookup(tool),
         %Operation{words: words} <- declared_operation(meta, action) do
      words
    else
      _ -> nil
    end
  end

  @typedoc """
  A fact an operation's owner describes of a call or of what it took:
  text, `{:person, id}`, a person of this CYFR, answered by the name
  people are shown each other by (`Sanctum.Tenancy.Users.public_name/2`,
  the one name every page gives a person, never their email), so no owner names a person and no caller's
  string is drawn as one; or a list of lines. A line is text, what
  someone said (`{:said, author, words}`), or a file,
  its name and its size in bytes (`{:file, name, size}`) or its name and
  its delivery (`{:file, name, delivery}`, as
  `Arca.FileOffers.delivery/1` reads it): each value apart, so the
  surface isolates the name alone and says the size or the delivery in
  its own words.
  """
  @type detail :: String.t() | {:person, String.t()} | [line()]
  @type line ::
          String.t()
          | {:said, String.t(), String.t()}
          | {:file, String.t(), non_neg_integer()}
          | {:file, String.t(), :landed | :landing | :failed}

  @doc """
  What a call of the action `name` (`tool.action`) with `args` takes,
  as its owner describes it (`Prima.Operation`'s `describe`) before a
  person approves it: `{:ok, %{details: details, takes: takes, sentence:
  sentence}}`, facts
  shown beside the call's own arguments (`t:detail/0`), values that
  replace the caller's for the action's own arguments, and the call's one
  sentence, nil for none: the owner's own where it answers one, else the
  declared (`Prima.Operation.sentence/2`), so every surface that asks
  says the same. The owner's
  function is called with what its handler is handed (the provider's
  `context_kind`), and its refusal is answered as it gave it. An action
  that declares no `describe` takes what it was given:
  no details and no values. An answer outside that shape, a
  detail named as an argument or a value for an argument the action
  lacks, and an owner that raises, exits or does not answer within
  three seconds, is `{:error, {:unavailable, what}}`: nothing is shown on it.
  """
  @spec describe(Context.t(), String.t(), map()) ::
          {:ok,
           %{
             required(:details) => %{optional(String.t()) => detail()},
             required(:takes) => map(),
             required(:sentence) => String.t() | nil
           }}
          | {:error, term()}
  def describe(%Context{} = ctx, name, args) when is_binary(name) and is_map(args) do
    case described(name) do
      {:ok, module, %Operation{describe: {owner, function}} = operation} ->
        names = Enum.map(operation.args, & &1.name)

        case owned(owner, function, [handler_subject(module, ctx), args]) do
          {:ok, %{details: details, takes: takes} = answered} when is_map(takes) ->
            if details?(details, names) and Enum.all?(Map.keys(takes), &(&1 in names)) and
                 sentence?(answered),
               do:
                 {:ok,
                  %{
                    details: named(ctx, details),
                    takes: takes,
                    sentence:
                      Map.get_lazy(answered, :sentence, fn ->
                        Operation.sentence(operation.words, details)
                      end)
                  }},
               else: undescribed(name)

          {:error, _refusal} = refused ->
            refused

          _malformed ->
            undescribed(name)
        end

      _undeclared ->
        {:ok, %{details: %{}, takes: %{}, sentence: Operation.sentence(words(name), %{})}}
    end
  end

  @doc """
  What a call of the action `name` with `args` took, as its owner reads
  it (`Prima.Operation`'s `describe`) from `ran`, the call's success
  result the first time and after that what this answered it keeps:
  `{:ok, %{details: details, kept: kept}}`, what a person is shown of
  it, each detail a `t:detail/0`, and what a surface keeps of the act
  to read it again, which identifies the act and holds none of its
  state. Each read is the owner's reading now, never a copy of an
  earlier one. `:none` for an action that declares no `describe`;
  `{:error, {:unavailable, what}}` for an answer outside that shape,
  a refusal among them.
  """
  @spec receipt(Context.t(), String.t(), map(), term()) ::
          {:ok, %{details: %{optional(String.t()) => detail()}, kept: term()}}
          | :none
          | {:error, term()}
  def receipt(%Context{} = ctx, name, args, ran) when is_binary(name) and is_map(args) do
    case described(name) do
      {:ok, module, %Operation{describe: {owner, function}}} ->
        case owned(owner, function, [handler_subject(module, ctx), args, ran]) do
          {:ok, %{details: details, kept: kept}} ->
            if details?(details, []),
              do: {:ok, %{details: named(ctx, details), kept: kept}},
              else: undescribed(name)

          _malformed ->
            undescribed(name)
        end

      _undeclared ->
        :none
    end
  end

  # How long an owner may take to describe a call or what it took.
  @describe_bound_ms 3_000

  # The owner's answer, run apart, unlinked and watched, and bounded: a
  # raise, a throw, an exit, a kill or no answer within the bound is
  # `:unanswered`, which the caller refuses with nothing shown, and none
  # of them ends the caller. The worker carries the caller in `$callers`,
  # as a task would, so the caller's database ownership reaches it. One
  # past the bound is killed and its end awaited, so no late answer is
  # left in the caller's mailbox.
  defp owned(owner, function, arguments) do
    caller = self()
    reply = make_ref()
    callers = [caller | Process.get(:"$callers", [])]

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)

        answer =
          try do
            {:answered, apply(owner, function, arguments)}
          catch
            _kind, _reason -> :unanswered
          end

        send(caller, {reply, answer})
      end)

    receive do
      {^reply, answer} ->
        Process.demonitor(monitor, [:flush])
        with {:answered, answered} <- answer, do: answered

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :unanswered
    after
      @describe_bound_ms ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

        receive do
          {^reply, _late} -> :ok
        after
          0 -> :ok
        end

        :unanswered
    end
  end

  defp described(name) do
    with {:ok, {tool, action}} <- Prima.OperationName.parse(name),
         {:ok, {module, meta}} <- lookup(tool),
         %Operation{describe: {_owner, _function}} = operation <-
           declared_operation(meta, action) do
      {:ok, module, operation}
    end
  end

  # What a provider's handler is handed, so its owner describes a call
  # with the same subject it runs it with (`Sanctum.Dispatch`).
  defp handler_subject(module, ctx) do
    case Prima.Provider.context_kind(module) do
      :actor -> Context.actor(ctx)
      :context -> ctx
    end
  end

  defp sentence?(%{sentence: sentence}),
    do: is_nil(sentence) or (is_binary(sentence) and sentence != "")

  defp sentence?(_none), do: true

  defp details?(%{} = details, names) when not is_struct(details),
    do:
      Enum.all?(details, fn {key, value} ->
        is_binary(key) and key not in names and detail_text?(value)
      end)

  defp details?(_details, _names), do: false

  defp detail_text?({:person, id}) when is_binary(id), do: true
  defp detail_text?(value) when is_binary(value), do: true
  defp detail_text?([_ | _] = lines), do: Enum.all?(lines, &line?/1)
  defp detail_text?(_value), do: false

  defp line?(line) when is_binary(line), do: true
  defp line?({:said, author, words}) when is_binary(author) and is_binary(words), do: true

  defp line?({:file, name, size}) when is_binary(name) and is_integer(size) and size >= 0,
    do: true

  defp line?({:file, name, delivery})
       when is_binary(name) and delivery in [:landed, :landing, :failed],
       do: true

  defp line?(_line), do: false

  defp named(%Context{instance: instance}, details),
    do:
      Map.new(details, fn
        {key, {:person, id}} -> {key, Sanctum.Tenancy.Users.public_name(instance, id)}
        detail -> detail
      end)

  defp undescribed(name),
    do: {:error, {:unavailable, "What #{name} takes"}}

  @doc """
  A call's arguments as the call log records them: every argument
  its action declares as bulk content replaced by its length alone
  (`Prima.Operation.logged/2`). Arguments nothing here declares, those
  of an undeclared action or of a tool the catalog does not hold among
  them, are measured whole (`Prima.Arg.undeclared/1`). An outside server's
  tool is one of these until the gate lets the call through to its server,
  which logs it as it was sent.
  """
  @spec logged_input(String.t(), term()) :: term()
  def logged_input(name, args) when is_binary(name) do
    case lookup(name) do
      {:ok, {_module, meta}} -> Operation.logged(meta, args)
      :miss -> Prima.Arg.undeclared(args)
    end
  end

  @doc """
  What a success of the tool's `action` answered as the call log records
  it: every field its answers declare as bulk content replaced by its
  length alone (`Prima.Operation.logged_answer/3`).
  """
  @spec logged_answer(String.t(), term(), term()) :: term()
  def logged_answer(name, action, answer) when is_binary(name) do
    case lookup(name) do
      {:ok, {_module, meta}} -> Operation.logged_answer(meta, action, answer)
      :miss -> answer
    end
  end

  @doc """
  Whether an admitted call of `tool.action` is recorded by the decision
  audit (`Sanctum.Decisions`): false for an action the table declares
  `recorded: false` (`Prima.Operation`), which only a read may be; true
  for every other, an action the table does not hold among them.
  """
  @spec recorded?(term(), term()) :: boolean()
  def recorded?(tool, action) when is_binary(tool) and is_binary(action) do
    with {:ok, {_module, meta}} <- lookup(tool),
         %Operation{recorded: false} <- declared_operation(meta, action) do
      false
    else
      _ -> true
    end
  end

  def recorded?(_tool, _action), do: true

  @doc """
  Whether a call of `tool.action` waits as long as it takes: true for an
  action the table declares `waits: true` (`Prima.Operation`), which only
  a replay-safe read may be; false for every other, an action the table
  does not hold and a proxied tool among them. The gate gives such a call
  no handler timeout and no holder window (`Sanctum.Dispatch`), and a
  turn's loop wakes it on a post, which the gate answers early once its
  handler waits (`Aqua.Loop`, `Sanctum.RunningTasks.wake/1`).
  """
  @spec waits?(term(), term()) :: boolean()
  def waits?(tool, action) when is_binary(tool) and is_binary(action) do
    with {:ok, {_module, meta}} <- lookup(tool),
         %Operation{waits: true} <- declared_operation(meta, action) do
      true
    else
      _ -> false
    end
  end

  def waits?(_tool, _action), do: false

  @doc "Validate a registered operation's arguments through its canonical declaration."
  @spec validate_arguments(String.t(), term()) :: {:ok, map()} | {:error, term()}
  def validate_arguments(name, args) do
    case lookup(name) do
      {:ok, {_module, meta}} -> Operation.cast(meta, args)
      :miss -> {:error, {:not_found, "tool", name}}
    end
  end

  @doc """
  Audit every internal provider's canonical operations and permissions.
  `Prima.Operation` validates the declaration structure; this catalog
  additionally requires each permission to be known by Sanctum.

  The taxonomy is only as good as its coverage: an unannotated action has
  no risk class and no reachability, so it cannot be reasoned about at
  either gate. The catalog runs this at boot and refuses to start on any
  finding.

  Proxied `server:tool` tools are not audited: they are no provider's
  declarations (the `connections` tool that manages the servers is, and
  is audited). They are classified as `:external` by
  `tool_kind/2` via namespacing, and get their plane from
  `Sanctum.Proxy`.

  Returns `:ok` when all tools are clean, or `{:error, [missing]}` where
  each entry is `%{provider: module, tool: name, action: verb, reason: r}`.
  """
  @spec audit_action_kinds([module()]) :: :ok | {:error, [map()]}
  def audit_action_kinds(providers \\ available_providers()) do
    missing =
      providers
      |> Enum.flat_map(fn module ->
        Enum.flat_map(module.tools(), fn tool ->
          audit_tool(module, tool)
        end)
      end)

    case missing do
      [] -> :ok
      _ -> {:error, missing}
    end
  end

  defp audit_tool(module, %{name: name, operations: operations})
       when is_list(operations) and operations != [] do
    Enum.flat_map(operations, fn operation ->
      result =
        try do
          Operation.validate!(operation)

          cond do
            operation.tool != name ->
              {:error, :invalid_operation}

            Enum.count(operations, &(is_map(&1) and Map.get(&1, :action) == operation.action)) !=
                1 ->
              {:error, :invalid_operation}

            not is_nil(operation.permission) and not known_permission?(operation.permission) ->
              {:error, :invalid_permission}

            true ->
              :ok
          end
        rescue
          ArgumentError -> {:error, :invalid_operation}
        end

      case result do
        :ok ->
          []

        {:error, reason} ->
          [
            %{
              provider: module,
              tool: name,
              action: if(is_map(operation), do: Map.get(operation, :action)),
              reason: reason
            }
          ]
      end
    end)
  end

  defp audit_tool(module, tool),
    do: [
      %{provider: module, tool: Map.get(tool, :name), action: nil, reason: :missing_operations}
    ]

  @doc """
  Audit every provider's declared handler input
  (`c:Prima.Provider.context_kind/0`). A value outside
  `:context | :actor`, or a declaration that cannot be read, is a finding:
  the gate cannot tell what such a handler may be given, so the catalog
  refuses to boot rather than hand it the full context by default.

  Returns `:ok`, or `{:error, [%{provider: module, reason: :invalid_context_kind}]}`.
  """
  @spec audit_context_kinds([module()]) :: :ok | {:error, [map()]}
  def audit_context_kinds(providers \\ available_providers()) do
    findings =
      for module <- providers,
          not context_kind_valid?(module),
          do: %{provider: module, reason: :invalid_context_kind}

    if findings == [], do: :ok, else: {:error, findings}
  end

  defp context_kind_valid?(module) do
    Prima.Provider.context_kind(module) in [:context, :actor]
  rescue
    _ -> false
  end

  @doc """
  Audit the MCP resource surface against the operation table, so what
  `resources/list` advertises and what `resources/read` can dispatch are
  one declaration.

  The findings:

    * `:unowned_scheme` — a provider advertises a resource URI or template
      whose scheme no operation of that provider declares in
      `resource_schemes`;
    * `:unadvertised_scheme` — an operation declares a scheme its provider
      advertises no resource or template for;
    * `:scheme_declared_twice` — two operations declare one scheme, so a
      read of it could not name one gate;
    * `:malformed_resource_uri` — an advertised URI or template names no
      scheme;
    * `:tool_registered_twice` — two providers (or one, twice) declare the
      same tool name, which the catalog would otherwise overwrite silently.

  Returns `:ok` or `{:error, findings}`; the catalog refuses to boot on
  any finding.
  """
  @spec audit_resource_schemes([module()]) :: :ok | {:error, [map()]}
  def audit_resource_schemes(providers \\ available_providers()) do
    tools = for module <- providers, tool <- module.tools(), do: {module, tool}

    declared =
      for {module, tool} <- tools,
          %Operation{} = operation <- Map.get(tool, :operations, []),
          scheme <- operation.resource_schemes,
          do: {scheme, module, Prima.OperationName.name(operation.tool, operation.action)}

    {advertised, malformed} = advertised_schemes(providers)
    owned = MapSet.new(declared, fn {scheme, module, _} -> {scheme, module} end)

    findings =
      malformed ++
        for(
          {scheme, module} <- advertised,
          not MapSet.member?(owned, {scheme, module}),
          do: %{provider: module, scheme: scheme, reason: :unowned_scheme}
        ) ++
        for(
          {scheme, module, operation} <- declared,
          {scheme, module} not in advertised,
          do: %{
            provider: module,
            scheme: scheme,
            operation: operation,
            reason: :unadvertised_scheme
          }
        ) ++
        for(
          {scheme, owners} <- Enum.group_by(declared, &elem(&1, 0), &elem(&1, 2)),
          length(owners) > 1,
          do: %{scheme: scheme, operations: Enum.sort(owners), reason: :scheme_declared_twice}
        ) ++
        for(
          {name, modules} <- Enum.group_by(tools, &elem(&1, 1).name, &elem(&1, 0)),
          length(modules) > 1,
          do: %{tool: name, providers: modules, reason: :tool_registered_twice}
        )

    if findings == [], do: :ok, else: {:error, findings}
  end

  # Every `{scheme, provider}` the providers advertise, and a finding for
  # each advertised URI that names no scheme.
  defp advertised_schemes(providers) do
    entries =
      for module <- providers,
          {fun, key} <- [resources: :uri, resource_templates: :uriTemplate],
          function_exported?(module, fun, 0),
          entry <- apply(module, fun, []),
          do: {module, Map.get(entry, key)}

    Enum.reduce(entries, {[], []}, fn {module, uri}, {advertised, malformed} ->
      case Prima.Provider.resource_scheme(uri) do
        {:ok, scheme} ->
          {Enum.uniq(advertised ++ [{scheme, module}]), malformed}

        :error ->
          {advertised,
           malformed ++ [%{provider: module, uri: uri, reason: :malformed_resource_uri}]}
      end
    end)
  end

  # The tools a derivation reads: the table's.
  defp declared_tools, do: for({_name, {_module, tool}} <- operations(), do: tool)

  # `Operation.validate!/1` has already established that a non-nil
  # permission is an atom by the time the audit reaches this check.
  defp known_permission?(permission),
    do: Atom.to_string(permission) in Sanctum.Atoms.known_permissions()

  @doc """
  Every provider named in config, loaded or not: the boot refuses one that
  cannot load, and `available_providers/0` is the set it loads, which the
  services and their status read.

  The single reader of `:sanctum, :tool_providers` — config always sets the
  key, so the default is an empty list, never a hidden second roster.
  Every module in an application's `lib/` that implements `Prima.Provider`
  is on it: the table is built from this roster alone, so a provider left
  off would declare operations no gate serves.
  """
  @spec configured_providers() :: [module()]
  def configured_providers, do: Application.get_env(:sanctum, :tool_providers, [])

  @doc """
  The configured tool providers this boot can load: every configured one,
  since a boot that cannot load one is refused.
  """
  @spec available_providers() :: [module()]
  def available_providers, do: Enum.filter(configured_providers(), &loadable?/1)

  @doc """
  Every `tool.action` the table holds, from its loaded providers: what a
  consent shape may name.
  """
  @spec tool_actions() :: [String.t()]
  def tool_actions do
    read_hook()

    for tool <- declared_tools(),
        {action, _annotation} <- Annotations.actions_of(tool),
        do: Prima.OperationName.name(tool.name, action)
  end

  @doc """
  Whether `tool.action` follows the person's own browser setting
  (`Prima.Operation`'s `follows_setting`): the browser tool's actions
  alone declare it, so with the setting off they are refused, and with it
  on they are decided as any offered call. No other action,
  external or not, follows the setting.
  """
  @spec follows_setting?(String.t(), String.t()) :: boolean()
  def follows_setting?(tool, action) when is_binary(tool) and is_binary(action) do
    with {:ok, {_module, %{operations: operations}}} <- lookup(tool),
         %Operation{follows_setting: true} <- Enum.find(operations, &(&1.action == action)) do
      true
    else
      _ -> false
    end
  end

  def follows_setting?(_tool, _action), do: false

  @doc """
  One operation by its name (`Prima.OperationName`), classified as
  `tool_kind/2` classifies it: a virtual hand from its table, a
  catalogued action from its operation. `{:error, :not_found}` for what
  is not an operation's name, without reading the table, and for a name
  nothing declares.
  """
  @spec action_declaration(String.t()) :: {:ok, action_declaration()} | {:error, :not_found}
  def action_declaration(name) when is_binary(name) do
    case Prima.OperationName.parse(name) do
      {:ok, {tool, action}} -> declaration(tool, action)
      :error -> {:error, :not_found}
    end
  end

  defp declaration(tool, action) do
    cond do
      Sanctum.VirtualTools.tool?(tool) ->
        case Sanctum.VirtualTools.action(tool, action) do
          %{kind: kind} = declared ->
            {:ok, %{kind: kind, resource: Map.get(declared, :resource)}}

          nil ->
            {:error, :not_found}
        end

      true ->
        with {:ok, {_module, %{operations: operations}}} <- lookup(tool),
             %Operation{} = operation <- Enum.find(operations, &(&1.action == action)) do
          {:ok, %{kind: operation.kind, resource: operation.resource}}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  defp loadable?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :tools, 0)
end
