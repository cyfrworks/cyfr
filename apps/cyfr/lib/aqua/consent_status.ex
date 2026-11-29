# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ConsentStatus do
  @moduledoc """
  Whether the consent this athanor signed still covers what the source
  asks for — for the Aqua soul and its crew, which are agent sources, and
  for the athanor's own formulas, which a person may bring.

  The chain authority checks every in-chain call against the consent blob
  the athanor froze, not against the manifest on disk. A source whose ask
  moved since the consent (a seed upgrade, an edit of the source, a change
  of the tool catalog an ask expands against, an installed dependency)
  moved the shape the consent was minted against, and the consent no
  longer answers for it at all (`:stale`). A consent that still answers
  may grant less than the source asks for: a re-grant opens with what the
  grant before it held ticked and what it did not hold unticked
  (`Sanctum.Consent.Plan.head_narrowing/4`), so a box left unticked leaves
  that out, and a call that needs it is "Denied by chain authority". This
  names that gap so a page can say what is left out (`left_out/2`).

  The sources are the component domain's facts
  (`Compendium.agent_source_refs/1`, `Compendium.local_formula_refs/1`),
  what was consented is the authority a turn would pin
  (`Opus.authority_for/3`), and what a grant leaves out is consent's own
  comparison of the head with the ask as it stands
  (`Sanctum.Consent.ShapeDiff`): what the ask names that the head does not
  grant, the same values a re-grant's sheet opens unticked. A source
  that cannot be read is a typed refusal, never a silent absence: a page
  that cannot tell says so rather than showing a clean bill. The status
  grants nothing; it only reports.
  """

  alias Sanctum.Consent.ShapeDerivation
  alias Sanctum.Context

  @typedoc """
  What stands between a source and the authority a turn pins.

    * `:current` — the consent covers what the source asks for.
    * `{:narrowed, gaps}` — the consent answers for the source as it
      stands but leaves out part of what it asks for (`t:gaps/0`).
    * `:stale` — the consent no longer answers for the source or its
      closure at all, which is what a source asking for something else
      and installing a dependency do to it: a turn is refused
      `consent_required` until its person consents again.
    * `:absent` — there is no one consent to judge: no source row, no
      default profile, a profile that needs consent or is revoked, more
      than one candidate, or a closure whose dependencies are not all
      installed. An absent consent is the bootstrap's or the setup's to
      make, neither stale nor narrowed.
  """
  @type state :: :current | :absent | :stale | {:narrowed, gaps()}

  @typedoc """
  What a grant leaves out of what its source asks for: `actions`, the
  source's own actions it asks for and the grant does not hold (its tool
  actions and `native_search`), and `parts`, each node of its closure
  other than the source, a component it runs on (Aqua's `files` and
  `http` catalysts), whose grant leaves out something it asks for and
  could reach, by ref, sorted: an egress method, scheme or private range
  counts only on a component whose ask names a domain.
  """
  @type gaps :: %{actions: [String.t()], parts: [String.t()]}

  @none %{actions: [], parts: []}

  # The source's own capabilities that are actions: its tools and the
  # provider's search (`Sanctum.Consent.ShapeDiff`'s capabilities).
  @actions ["tools", "native_search"]

  @typedoc """
  Why a state could not be read: a store that did not answer
  (`:unavailable`), a stored profile, consent or row that is damaged
  (`:corrupt`), or a context that names no athanor (`:forbidden`).
  """
  @type refusal :: :unavailable | :corrupt | :forbidden

  # What the consent loader answers for a stored profile, consent or blob
  # it cannot trust, for an active profile with no head, and for a release
  # that does not re-derive from its row: damage, not an outage and not an
  # absence.
  @corrupt [
    :invalid_profile,
    :invalid_consent,
    :invalid_blob,
    :blob_digest_mismatch,
    :blob_refs_mismatch,
    :inconsistent_binding_digest,
    :integrity_alarm,
    :no_head_consent,
    :head_corrupt,
    :unknown_source_node,
    :missing_ingress
  ]

  # What the consent loader answers for a root's head, or a lender, the
  # store could not answer: an outage.
  @unanswered [:head_unavailable, :lender_unavailable]

  @doc """
  The state of the source `ref`'s consent (`t:state/0`), or why it could
  not be read (`t:refusal/0`).
  """
  @spec state(Context.t(), String.t()) :: {:ok, state()} | {:error, refusal()}
  def state(%Context{athanor_id: athanor_id}, ref)
      when athanor_id in [nil, ""] and is_binary(ref),
      do: {:error, :forbidden}

  def state(%Context{} = ctx, ref) when is_binary(ref) do
    case read(ctx, ref) do
      {:ok, {:granted, @none}} -> {:ok, :current}
      {:ok, {:granted, gaps}} -> {:ok, {:narrowed, gaps}}
      {:ok, {:stale, _gaps}} -> {:ok, :stale}
      {:ok, :absent} -> {:ok, :absent}
      {:error, _} = refused -> refused
    end
  end

  @doc """
  What the grant of the source `ref` leaves out of what it asks for now
  (`t:gaps/0`), whether the grant still answers for it or is stale: a
  stale grant's gaps are what the ask moved past it, read from the
  refusal a turn meets (its `shape_diff`). No grant leaves out nothing,
  since there is none to compare. A source that cannot be read is
  refused as `state/2` refuses it.
  """
  @spec left_out(Context.t(), String.t()) :: {:ok, gaps()} | {:error, refusal()}
  def left_out(%Context{athanor_id: athanor_id}, ref)
      when athanor_id in [nil, ""] and is_binary(ref),
      do: {:error, :forbidden}

  def left_out(%Context{} = ctx, ref) when is_binary(ref) do
    case read(ctx, ref) do
      {:ok, {_granted_or_stale, gaps}} -> {:ok, gaps}
      {:ok, :absent} -> {:ok, @none}
      {:error, _} = refused -> refused
    end
  end

  @doc """
  What Aqua's grant leaves out of its list `tools` (`left_out/2`), whether
  the grant still answers for the list or the list moved past it, each in
  the list's order: `actions`, the entries that are actions the grant does
  not hold; `hands`, each entry whose actions run on a catalyst
  (`Aqua.Hands.catalyst_for/1`, Files and Storage on `files`, the web on
  `http`) whose grant leaves out part of what it asks for, with that
  catalyst's ref, so a call of theirs may be refused there. None when
  there is no grant or it cannot be read, which the page's grant line
  says.
  """
  @spec soul_left_out(Context.t(), [String.t()]) :: %{
          actions: [String.t()],
          hands: %{String.t() => String.t()}
        }
  def soul_left_out(%Context{} = ctx, tools) when is_list(tools) do
    case left_out(ctx, Prima.AgentRef.soul_ref()) do
      {:ok, %{actions: actions, parts: parts}} ->
        %{
          actions: Enum.filter(tools, &(&1 in actions)),
          hands: for(key <- tools, hand = hand_of(key), hand in parts, into: %{}, do: {key, hand})
        }

      {:error, _unread} ->
        %{actions: [], hands: %{}}
    end
  end

  # The catalyst an entry of Aqua's list runs on, or nil.
  defp hand_of(key) do
    case String.split(key, ".", parts: 2) do
      [family, _action] -> Aqua.Hands.catalyst_for(family)
      _undotted -> nil
    end
  end

  # The authority a turn would pin and what its grant leaves out: a
  # standing grant's head held against the ask as it stands; a stale
  # one's as its refusal carries it.
  # The source's declared blocks are read first, so a stored manifest
  # that does not decode is damage, never a source that asks for nothing.
  defp read(ctx, ref) do
    with {:ok, _needs, _caps} <- ShapeDerivation.manifest_blocks(ctx, ref) do
      case Opus.authority_for(ctx, :default, ref) do
        {:ok, %{profile_id: profile_id}} ->
          with {:ok, diff} <- held_diff(ctx, ref, profile_id),
               do: {:ok, {:granted, gaps(ctx, ref, diff)}}

        {:error, {:consent_required, %{shape_diff: diff}}} when is_list(diff) ->
          {:ok, {:stale, gaps(ctx, ref, diff)}}

        {:error, reason} ->
          refused(reason)
      end
    else
      {:error, reason} -> refused(reason)
    end
  end

  defp refused(reason) do
    case classify_refusal(reason) do
      {:ok, :stale} -> {:ok, {:stale, @none}}
      {:ok, :absent} -> {:ok, :absent}
      {:error, _} = refused -> refused
    end
  end

  defp held_diff(ctx, ref, profile_id) do
    case Opus.held_diff(ctx, profile_id, ref) do
      {:ok, diff} ->
        {:ok, diff}

      {:error, {:head, reason}} ->
        held_refusal(reason)

      {:error, reason} ->
        held_refusal(reason)
    end
  end

  # The grant a turn would pin stood a moment ago: a head or a row gone
  # between the two reads is a store that moved under them.
  defp held_refusal(reason) do
    case classify_refusal(reason) do
      {:error, _} = refused -> refused
      {:ok, _absent_or_stale} -> {:error, :unavailable}
    end
  end

  defp gaps(ctx, ref, diff) do
    actions =
      for %{node: ^ref, capability: capability, added: added} <- diff,
          capability in @actions,
          action <- added,
          do: action

    parts =
      for %{node: node, capability: capability, added: [_ | _]} <- diff,
          node != ref,
          not String.starts_with?(capability, "provided."),
          reaches?(ctx, node, capability),
          uniq: true,
          do: node

    %{actions: actions, parts: Enum.sort(parts)}
  end

  # Egress reaches nothing but a domain: a method, scheme or private range
  # left out of a component whose ask names no domain leaves out nothing it
  # could reach, and the grant's sheet shows that component no egress to
  # tick. A component whose ask cannot be read is counted.
  defp reaches?(ctx, node, "egress." <> field) when field != "domains" do
    case ShapeDerivation.manifest_blocks(ctx, node) do
      {:ok, _needs, %{egress: %{domains: []}}} -> false
      {:ok, _needs, nil} -> false
      _asks_or_unread -> true
    end
  end

  defp reaches?(_ctx, _node, _capability), do: true

  @doc """
  Every local formula and agent whose consent no longer answers, or
  leaves out part of what it asks for, with what is wrong:
  `{:ok, [{ref, :stale | {:narrowed, gaps}}]}`, formulas first.

  Installing a component widens the closure a consent was minted against,
  and it widens it for every source that names it. Recovery is per
  source, so the caller is told which, not just that something changed.
  The whole answer fails on the first source that cannot be read, so an
  outage is never read as "nothing is stale".
  """
  @spec stale_refs(Context.t()) ::
          {:ok, [{String.t(), :stale | {:narrowed, gaps()}}]} | {:error, refusal()}
  def stale_refs(%Context{} = ctx) do
    with {:ok, formulas} <- Compendium.local_formula_refs(ctx),
         {:ok, agents} <- Compendium.agent_source_refs(ctx) do
      (formulas ++ Enum.map(agents, & &1.ref))
      |> Enum.reduce_while([], fn ref, stale ->
        case state(ctx, ref) do
          {:ok, :stale} -> {:cont, [{ref, :stale} | stale]}
          {:ok, {:narrowed, _} = narrowed} -> {:cont, [{ref, narrowed} | stale]}
          {:ok, _covered_or_absent} -> {:cont, stale}
          {:error, _} = refused -> {:halt, refused}
        end
      end)
      |> case do
        {:error, _} = refused -> refused
        stale -> {:ok, Enum.reverse(stale)}
      end
    end
  end

  @doc """
  How a refusal of a source's row, or of the authority a turn would pin
  (`Opus.authority_for/3`), reads: as a state of the consent
  (`:stale` when it no longer answers for the source, `:absent` when
  there is no one consent to judge), or as why it could not be read
  (`t:refusal/0`). Damage is `:corrupt`: a stored profile, consent or
  row that does not decode, a lender that does not, a stored grant that
  fails the loader's integrity checks, or an active profile with no head.
  Any answer not named here, an untyped one included, is a store that did
  not answer (`:unavailable`).
  """
  @spec classify_refusal(term()) :: {:ok, :stale | :absent} | {:error, refusal()}
  def classify_refusal({:consent_required, _}), do: {:ok, :stale}

  def classify_refusal(absent) when absent in [:not_found, :no_profile, :no_public_profile],
    do: {:ok, :absent}

  def classify_refusal({absent, _})
      when absent in [:not_found, :profile_unavailable, :ambiguous, :setup_required],
      do: {:ok, :absent}

  def classify_refusal(tenant) when tenant in [:no_athanor, :missing_tenant],
    do: {:error, :forbidden}

  def classify_refusal(:corrupt), do: {:error, :corrupt}
  # Admission's damaged profile row or stored manifest (`Prima.Refusal`'s
  # corrupt rows).
  def classify_refusal({:corrupt, _what}), do: {:error, :corrupt}
  def classify_refusal({damage, _}) when damage in @corrupt, do: {:error, :corrupt}
  # A lender whose profile row or head does not decode, or whose head's
  # bytes fail their digest or do not parse
  # (`{:lender_corrupt, target, profile_id}`).
  def classify_refusal({:lender_corrupt, _target, _profile_id}), do: {:error, :corrupt}
  def classify_refusal({outage, _}) when outage in @unanswered, do: {:error, :unavailable}
  def classify_refusal(_unreadable), do: {:error, :unavailable}
end
