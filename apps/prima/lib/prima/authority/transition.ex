# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.Transition do
  @moduledoc """
  The total transition relation over the eight guest-facing invoke
  functions.

  `step/3` maps `(authority, guest function, target)` to exactly one
  outcome of a closed set. The relation itself is literal data: `@relation`
  enumerates every `(cursor, function, target-tag)` combination — all
  #{2 * 8 * 6} of them — and `step/3` looks the handler up with
  `Map.fetch!/2`. There is no catch-all clause anywhere in the dispatch: a
  combination missing from the map is a crash caught by the totality test,
  never a silently-matching wildcard. Protocol nonsense (awaiting an
  invoke, emitting a task id) is a *defined* `{:invalid, _}` outcome, not a
  default.

  Returns the authority verdict. In-chain dispatch also requires identity
  permission from the request context; both checks must allow the operation.

  ## Resolver-supplied inputs

  The `:invoke` target carries `activation_digest` (the target's resolved
  release digest) and `declared_needs` (the named needs declared by the
  **current node's** manifest — the caller's, since needs name the caller's
  dependency roles), and the `:external_tool` target carries
  `server_digest`. These are **resolver-supplied**: the host resolves them
  from the registry and the consent, never from the guest request. Plumbing
  them from guest input would hand the guest control of the need-rejection
  and self-invocation gates.

  ## Named accounts

  An `:invoke` target may carry `connection`, the account name the call
  asks its edge for (`Prima.Authority.Blob.vault_for/2`): the child holds
  that named binding, or the edge's default when the call names none. A
  name the edge does not bind is `{:deny, :connection_not_granted}`, and
  so is any name where no edge is crossed: a self-invocation, an
  edge-less child and an unbound cursor reach no binding to pick.

  ## Root budget

  `step/3` is the decision alone and charges nothing. Where work is
  dispatched, every outcome that starts work — a bound child, a zero
  child, or an allowed tool dispatch, called or spawned — also takes one
  slot of the root-keyed invoke budget until it settles, and exhaustion
  turns the outcome into `{:deny, :invoke_budget_exhausted}`
  (`Sanctum.Authority.step/4`). A denied or malformed step consumes
  nothing. A budget of 0 starts no work; the depth cap bounds a chain
  apart from it.

  ## Event attribution

  `emit` returns `{:attributed, node}` or `:untrusted`. The host enforces
  size caps, rate limits and the envelope's origin marker.
  """

  alias Prima.Authority
  alias Prima.Authority.Blob

  @guest_functions [:call, :spawn, :await, :await_all, :await_any, :poll, :cancel, :emit]
  @target_tags [:invoke, :tool, :external_tool, :task, :tasks, :event]
  @cursor_tags [:bound, :unbound]

  @type guest_fn :: :call | :spawn | :await | :await_all | :await_any | :poll | :cancel | :emit

  @type invoke_target :: %{
          required(:reference) => String.t(),
          required(:need) => String.t() | nil,
          required(:activation_digest) => String.t() | nil,
          required(:declared_needs) => [String.t()],
          optional(:connection) => String.t() | nil
        }

  @type target ::
          {:invoke, invoke_target()}
          | {:tool, %{required(:tool) => String.t(), required(:action) => String.t()}}
          | {:external_tool,
             %{required(:server_digest) => String.t(), required(:tool) => String.t()}}
          | {:task, String.t()}
          | {:tasks, [String.t()]}
          | {:event, map()}

  @type deny_reason ::
          :depth_cap
          | :invoke_budget_exhausted
          | :edge_only
          | {:need, :required | :undeclared}
          | :tool_not_granted
          | :tool_server_not_granted
          | :unbound_control_plane
          | :connection_not_granted

  @type outcome ::
          {:child, Authority.t()}
          | {:child_zero, Authority.t()}
          | {:deny, deny_reason()}
          | {:allow_tool, {:tools, String.t()} | {:tool_server, String.t()}}
          | {:allow_async, :await | :await_all | :await_any | :poll | :cancel}
          | {:allow_emit, {:attributed, String.t()} | :untrusted}
          | {:invalid, {:malformed_target, guest_fn(), atom()}}

  @typedoc """
  A chain-authority refusal as a caller holds it: a deny reason the
  invoke budget added (`:stale_attempt`, `:reservation_released`), a
  delegation refused in its own sentence, a malformed target, or a need
  the chain's request could not name.
  """
  @type refusal ::
          deny_reason()
          | :stale_attempt
          | :reservation_released
          | {:delegation_refused, String.t()}
          | {:invoke_invalid, {:malformed_target, guest_fn(), atom()}}
          | {:invalid_need, term()}

  @doc """
  Render a chain-authority refusal as the sentence the refused guest
  reads — the one spelling of this closed vocabulary, so a dispatcher
  never `inspect`s internal terms onto its wire.
  """
  @spec deny_message(refusal()) :: String.t()
  def deny_message(:depth_cap), do: "invocation depth cap reached"
  def deny_message(:invoke_budget_exhausted), do: "invoke budget exhausted"
  def deny_message(:edge_only), do: "this need is edge-only and cannot be invoked"
  def deny_message({:need, :required}), do: "a declared need is required for this invocation"
  def deny_message({:need, :undeclared}), do: "the named need is not declared by this node"
  def deny_message(:tool_not_granted), do: "tool not granted on this node's consent"

  def deny_message(:tool_server_not_granted),
    do: "tool server not granted on this node's consent"

  def deny_message(:unbound_control_plane),
    do: "an unbound context cannot reach the control plane"

  def deny_message(:connection_not_granted),
    do: "the named account is not bound on this edge"

  def deny_message(:stale_attempt), do: "the invoking attempt no longer holds its execution"

  def deny_message(:reservation_released),
    do: "the invocation's budget reservation was already released"

  def deny_message({:delegation_refused, sentence}) when is_binary(sentence), do: sentence

  def deny_message({:invoke_invalid, {:malformed_target, _fun, _tag}}),
    do: "The chain named a target that does not exist."

  def deny_message({:invalid_need, _need}),
    do: "The chain asked for a need its authority does not grant."

  @doc "Whether `deny_message/1` renders `refusal`."
  @spec refusal?(term()) :: boolean()
  def refusal?(reason)
      when reason in [
             :depth_cap,
             :invoke_budget_exhausted,
             :edge_only,
             :tool_not_granted,
             :tool_server_not_granted,
             :unbound_control_plane,
             :connection_not_granted,
             :stale_attempt,
             :reservation_released
           ],
      do: true

  def refusal?({:need, why}) when why in [:required, :undeclared], do: true
  def refusal?({:delegation_refused, sentence}) when is_binary(sentence), do: true
  def refusal?({:invoke_invalid, {:malformed_target, _fun, _tag}}), do: true
  def refusal?({:invalid_need, _need}), do: true
  def refusal?(_reason), do: false

  @outcome_tags [:child, :child_zero, :deny, :allow_tool, :allow_async, :allow_emit, :invalid]

  # ============================================================================
  # The relation — every combination, written out
  # ============================================================================

  # Literal on purpose: a generated map would let a newly added target tag
  # be absorbed by whatever rule generated it. Here, growing any dimension
  # without deciding every new combination fails the totality test.
  @relation %{
    # --- call ---------------------------------------------------------------
    {:bound, :call, :invoke} => :invoke_bound,
    {:bound, :call, :tool} => :tool_bound,
    {:bound, :call, :external_tool} => :external_bound,
    {:bound, :call, :task} => :reject_malformed,
    {:bound, :call, :tasks} => :reject_malformed,
    {:bound, :call, :event} => :reject_malformed,
    {:unbound, :call, :invoke} => :invoke_unbound,
    {:unbound, :call, :tool} => :control_plane_unbound,
    {:unbound, :call, :external_tool} => :control_plane_unbound,
    {:unbound, :call, :task} => :reject_malformed,
    {:unbound, :call, :tasks} => :reject_malformed,
    {:unbound, :call, :event} => :reject_malformed,
    # --- spawn --------------------------------------------------------------
    {:bound, :spawn, :invoke} => :invoke_bound,
    {:bound, :spawn, :tool} => :tool_bound,
    {:bound, :spawn, :external_tool} => :external_bound,
    {:bound, :spawn, :task} => :reject_malformed,
    {:bound, :spawn, :tasks} => :reject_malformed,
    {:bound, :spawn, :event} => :reject_malformed,
    {:unbound, :spawn, :invoke} => :invoke_unbound,
    {:unbound, :spawn, :tool} => :control_plane_unbound,
    {:unbound, :spawn, :external_tool} => :control_plane_unbound,
    {:unbound, :spawn, :task} => :reject_malformed,
    {:unbound, :spawn, :tasks} => :reject_malformed,
    {:unbound, :spawn, :event} => :reject_malformed,
    # --- await --------------------------------------------------------------
    {:bound, :await, :invoke} => :reject_malformed,
    {:bound, :await, :tool} => :reject_malformed,
    {:bound, :await, :external_tool} => :reject_malformed,
    {:bound, :await, :task} => :async_ok,
    {:bound, :await, :tasks} => :reject_malformed,
    {:bound, :await, :event} => :reject_malformed,
    {:unbound, :await, :invoke} => :reject_malformed,
    {:unbound, :await, :tool} => :reject_malformed,
    {:unbound, :await, :external_tool} => :reject_malformed,
    {:unbound, :await, :task} => :async_ok,
    {:unbound, :await, :tasks} => :reject_malformed,
    {:unbound, :await, :event} => :reject_malformed,
    # --- await_all ----------------------------------------------------------
    {:bound, :await_all, :invoke} => :reject_malformed,
    {:bound, :await_all, :tool} => :reject_malformed,
    {:bound, :await_all, :external_tool} => :reject_malformed,
    {:bound, :await_all, :task} => :reject_malformed,
    {:bound, :await_all, :tasks} => :async_ok,
    {:bound, :await_all, :event} => :reject_malformed,
    {:unbound, :await_all, :invoke} => :reject_malformed,
    {:unbound, :await_all, :tool} => :reject_malformed,
    {:unbound, :await_all, :external_tool} => :reject_malformed,
    {:unbound, :await_all, :task} => :reject_malformed,
    {:unbound, :await_all, :tasks} => :async_ok,
    {:unbound, :await_all, :event} => :reject_malformed,
    # --- await_any ----------------------------------------------------------
    {:bound, :await_any, :invoke} => :reject_malformed,
    {:bound, :await_any, :tool} => :reject_malformed,
    {:bound, :await_any, :external_tool} => :reject_malformed,
    {:bound, :await_any, :task} => :reject_malformed,
    {:bound, :await_any, :tasks} => :async_ok,
    {:bound, :await_any, :event} => :reject_malformed,
    {:unbound, :await_any, :invoke} => :reject_malformed,
    {:unbound, :await_any, :tool} => :reject_malformed,
    {:unbound, :await_any, :external_tool} => :reject_malformed,
    {:unbound, :await_any, :task} => :reject_malformed,
    {:unbound, :await_any, :tasks} => :async_ok,
    {:unbound, :await_any, :event} => :reject_malformed,
    # --- poll ---------------------------------------------------------------
    {:bound, :poll, :invoke} => :reject_malformed,
    {:bound, :poll, :tool} => :reject_malformed,
    {:bound, :poll, :external_tool} => :reject_malformed,
    {:bound, :poll, :task} => :async_ok,
    {:bound, :poll, :tasks} => :reject_malformed,
    {:bound, :poll, :event} => :reject_malformed,
    {:unbound, :poll, :invoke} => :reject_malformed,
    {:unbound, :poll, :tool} => :reject_malformed,
    {:unbound, :poll, :external_tool} => :reject_malformed,
    {:unbound, :poll, :task} => :async_ok,
    {:unbound, :poll, :tasks} => :reject_malformed,
    {:unbound, :poll, :event} => :reject_malformed,
    # --- cancel -------------------------------------------------------------
    {:bound, :cancel, :invoke} => :reject_malformed,
    {:bound, :cancel, :tool} => :reject_malformed,
    {:bound, :cancel, :external_tool} => :reject_malformed,
    {:bound, :cancel, :task} => :async_ok,
    {:bound, :cancel, :tasks} => :reject_malformed,
    {:bound, :cancel, :event} => :reject_malformed,
    {:unbound, :cancel, :invoke} => :reject_malformed,
    {:unbound, :cancel, :tool} => :reject_malformed,
    {:unbound, :cancel, :external_tool} => :reject_malformed,
    {:unbound, :cancel, :task} => :async_ok,
    {:unbound, :cancel, :tasks} => :reject_malformed,
    {:unbound, :cancel, :event} => :reject_malformed,
    # --- emit ---------------------------------------------------------------
    {:bound, :emit, :invoke} => :reject_malformed,
    {:bound, :emit, :tool} => :reject_malformed,
    {:bound, :emit, :external_tool} => :reject_malformed,
    {:bound, :emit, :task} => :reject_malformed,
    {:bound, :emit, :tasks} => :reject_malformed,
    {:bound, :emit, :event} => :emit_bound,
    {:unbound, :emit, :invoke} => :reject_malformed,
    {:unbound, :emit, :tool} => :reject_malformed,
    {:unbound, :emit, :external_tool} => :reject_malformed,
    {:unbound, :emit, :task} => :reject_malformed,
    {:unbound, :emit, :tasks} => :reject_malformed,
    {:unbound, :emit, :event} => :emit_unbound
  }

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Apply one guest function to a target under an Authority.

  Total over the closed vocabulary: any `(authority, guest_fn, target)`
  where `guest_fn` is one of the eight and `target` one of the six shapes
  has a defined outcome. A term outside the vocabulary is a caller bug and
  raises `ArgumentError`.
  """
  @spec step(Authority.t(), guest_fn(), target()) :: outcome()
  def step(%Authority{} = auth, guest_fn, target) when guest_fn in @guest_functions do
    key = {cursor_tag(auth), guest_fn, target_tag(target)}

    @relation
    |> Map.fetch!(key)
    |> apply_handler(auth, guest_fn, target)
  end

  @doc "The eight guest function names."
  @spec guest_functions() :: [guest_fn()]
  def guest_functions, do: @guest_functions

  @doc "The six target tags."
  @spec target_tags() :: [atom()]
  def target_tags, do: @target_tags

  @doc "The two cursor tags."
  @spec cursor_tags() :: [atom()]
  def cursor_tags, do: @cursor_tags

  @doc "The closed outcome tag set."
  @spec outcome_tags() :: [atom()]
  def outcome_tags, do: @outcome_tags

  @doc "The full relation, for the totality gate."
  @spec relation() :: %{optional({atom(), guest_fn(), atom()}) => atom()}
  def relation, do: @relation

  # ============================================================================
  # Handlers — one per relation value, no catch-alls
  # ============================================================================

  defp apply_handler(:invoke_bound, auth, _fun, {:invoke, inv}), do: invoke_bound(auth, inv)
  defp apply_handler(:invoke_unbound, auth, _fun, {:invoke, inv}), do: invoke_unbound(auth, inv)
  defp apply_handler(:tool_bound, auth, _fun, {:tool, t}), do: tool_bound(auth, t)

  defp apply_handler(:external_bound, auth, _fun, {:external_tool, t}),
    do: external_bound(auth, t)

  defp apply_handler(:control_plane_unbound, _auth, _fun, _target),
    do: {:deny, :unbound_control_plane}

  defp apply_handler(:async_ok, _auth, fun, _target), do: {:allow_async, fun}

  defp apply_handler(:emit_bound, auth, _fun, {:event, _payload}) do
    {:ok, node} = Authority.current_node(auth)
    {:allow_emit, {:attributed, node}}
  end

  defp apply_handler(:emit_unbound, _auth, _fun, {:event, _payload}),
    do: {:allow_emit, :untrusted}

  defp apply_handler(:reject_malformed, _auth, fun, target),
    do: {:invalid, {:malformed_target, fun, target_tag(target)}}

  # Bound invocation checks depth, self-invocation, needs, then the consent edge.

  defp invoke_bound(auth, inv) do
    {:ok, node} = Authority.current_node(auth)

    case check_depth(auth) do
      {:deny, _} = deny ->
        deny

      :ok ->
        # Self-invocation bypasses need and edge selection, so it picks
        # no account.
        if self_invocation?(auth, node, inv) do
          if connection(inv),
            do: {:deny, :connection_not_granted},
            else: {:child, Authority.self_child(auth, inv.reference)}
        else
          case check_need(inv) do
            {:error, reason} -> {:deny, {:need, reason}}
            :ok -> dispatch_edge(auth, node, inv)
          end
        end
    end
  end

  defp dispatch_edge(auth, node, inv) do
    case Blob.lookup_edge(auth.policy, node, inv.reference, inv.need || "") do
      {:ok, edge} ->
        case Blob.vault_for(edge, connection(inv)) do
          {:ok, vault} -> {:child, Authority.bound_child(auth, inv.reference, edge, vault)}
          {:error, :connection_not_granted} -> {:deny, :connection_not_granted}
        end

      {:error, :no_edge} ->
        cond do
          # No edge binds an account to pick.
          connection(inv) ->
            {:deny, :connection_not_granted}

          # Dynamic dispatch is normal; it just carries nothing.
          auth.invoke_mode == :open_inert ->
            {:child_zero, Authority.unbound_child(auth, inv.reference)}

          # Containment: a public profile cannot even trampoline inertly.
          auth.invoke_mode == :edge_only ->
            {:deny, :edge_only}
        end
    end
  end

  defp connection(inv), do: Map.get(inv, :connection)

  # Unbound invoke consults no blob node — the Authority has none to
  # consult (policy is :none, structurally). Only the universal bounds
  # apply; the outcome is a zero child, and a named account, which no
  # binding of an unbound cursor holds, is refused.
  defp invoke_unbound(auth, inv) do
    with :ok <- check_depth(auth) do
      if connection(inv),
        do: {:deny, :connection_not_granted},
        else: {:child_zero, Authority.unbound_child(auth, inv.reference)}
    end
  end

  defp check_depth(%Authority{depth: depth}) do
    if depth + 1 > Authority.depth_cap() do
      {:deny, :depth_cap}
    else
      :ok
    end
  end

  # Self-invocation matches activation digests, not reference strings.
  # Different references with identical artifact and capability digests
  # inherit the same authority.
  defp self_invocation?(auth, node, %{activation_digest: digest}) do
    is_binary(digest) and Map.get(auth.activation, node) == digest
  end

  # Omitting a need is valid only when none are declared; reject undeclared names.
  defp check_need(%{need: need, declared_needs: declared}) do
    cond do
      declared != [] and need in [nil, ""] -> {:error, :required}
      need not in [nil, ""] and need not in declared -> {:error, :undeclared}
      true -> :ok
    end
  end

  # ============================================================================
  # Tool plane — current node's own edge resources only
  # ============================================================================

  @doc """
  Is this internal tool action among the authority's edge tool grants?

  The membership half of the tool-plane verdict, public so the in-chain
  discovery view and the per-call step read the same grant. `:none`
  resources grant nothing.
  """
  @spec tool_granted?(Authority.t(), String.t(), String.t()) :: boolean()
  def tool_granted?(%Authority{resources: %{tools: tools}}, tool, action) when is_list(tools),
    do: (tool <> "." <> action) in tools

  def tool_granted?(%Authority{}, _tool, _action), do: false

  @doc """
  Does the authority's edge grant this remote tool on this server digest?

  The membership half of the external-tool verdict, public for the same
  reason as `tool_granted?/3`. Patterns match the remote tool name — the
  edge names the server by digest, never by prefix.
  """
  @spec external_tool_granted?(Authority.t(), String.t() | nil, String.t()) :: boolean()
  def external_tool_granted?(%Authority{resources: %{tool_servers: servers}}, digest, tool)
      when is_list(servers) do
    case Enum.find(servers, &(&1.server_digest == digest)) do
      %{tool_patterns: patterns} -> Enum.any?(patterns, &Prima.ToolPattern.matches?(&1, tool))
      nil -> false
    end
  end

  def external_tool_granted?(%Authority{}, _digest, _tool), do: false

  defp tool_bound(auth, %{tool: tool, action: action}) do
    if tool_granted?(auth, tool, action) do
      {:allow_tool, {:tools, tool <> "." <> action}}
    else
      {:deny, :tool_not_granted}
    end
  end

  defp external_bound(auth, %{server_digest: digest, tool: tool}) do
    if external_tool_granted?(auth, digest, tool) do
      {:allow_tool, {:tool_server, digest}}
    else
      {:deny, :tool_server_not_granted}
    end
  end

  # ============================================================================
  # Tags
  # ============================================================================

  defp cursor_tag(%Authority{cursor: {:bound, _}}), do: :bound
  defp cursor_tag(%Authority{cursor: :unbound}), do: :unbound

  defp target_tag(
         {:invoke,
          %{reference: ref, need: need, activation_digest: digest, declared_needs: declared} =
            invoke}
       )
       when is_binary(ref) and (is_nil(need) or is_binary(need)) and
              (is_nil(digest) or is_binary(digest)) and is_list(declared) and
              (not is_map_key(invoke, :connection) or is_nil(invoke.connection) or
                 is_binary(invoke.connection)),
       do: :invoke

  defp target_tag({:tool, %{tool: tool, action: action}})
       when is_binary(tool) and is_binary(action),
       do: :tool

  defp target_tag({:external_tool, %{server_digest: digest, tool: tool}})
       when is_binary(digest) and is_binary(tool),
       do: :external_tool

  defp target_tag({:task, id}) when is_binary(id), do: :task

  defp target_tag({:tasks, ids}) when is_list(ids), do: :tasks

  defp target_tag({:event, %{} = payload}) when not is_struct(payload), do: :event

  defp target_tag(other) do
    raise ArgumentError, "not a transition target: #{Prima.LoggerContext.shape(other)}"
  end
end
