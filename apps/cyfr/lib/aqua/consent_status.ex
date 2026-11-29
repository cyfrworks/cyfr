# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ConsentStatus do
  @moduledoc """
  Whether the consent this athanor signed still covers what the source
  asks for — for the Aqua soul and its crew, which are agent sources, and
  for the athanor's own components that declare dependencies or tools,
  whatever their kind, which a person may bring.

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
  names that gap so a page can say what is left out (`stale_refs/1`).

  The sources are the component domain's facts
  (`Compendium.agent_source_refs/1`, `Compendium.local_source_refs/1`),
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
  actions, and `native_search`, the provider's own search); `parts`, each
  node of its closure other than the source, a component it runs on
  (Aqua's `files` and `http` catalysts), whose grant leaves out something
  it asks for, by ref, sorted; and `hands`, each entry of the source's
  list whose actions run on one of those `parts` (`Aqua.Hands`: Files and
  Storage on `files`, the web on `http`), with that part's ref.
  """
  @type gaps :: %{
          actions: [String.t()],
          parts: [String.t()],
          hands: %{String.t() => String.t()}
        }

  @typedoc """
  A source `stale_refs/1` names: its `ref`, its `state`, what its grant
  leaves out (`gaps`: for a stale grant, what the ask moved past it), and
  the grant compared (`profile_id`, nil when a refusal names none), so a
  page opens that grant again and no other.
  """
  @type row :: %{
          ref: String.t(),
          state: :stale | :narrowed,
          gaps: gaps(),
          profile_id: String.t() | nil
        }

  @none %{actions: [], parts: [], hands: %{}}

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
      {:ok, {:granted, @none, _profile_id}} -> {:ok, :current}
      {:ok, {:granted, gaps, _profile_id}} -> {:ok, {:narrowed, gaps}}
      {:ok, {:stale, _gaps, _profile_id}} -> {:ok, :stale}
      {:ok, :absent} -> {:ok, :absent}
      {:error, _} = refused -> refused
    end
  end

  # The authority a turn would pin and what its grant leaves out: a
  # standing grant's head held against the ask as it stands; a stale
  # one's as its refusal carries it. The source's declared blocks are read
  # first, so a stored manifest that does not decode is damage, never a
  # source that asks for nothing, and its list is what `hands` names.
  defp read(ctx, ref) do
    with {:ok, _needs, caps} <- ShapeDerivation.manifest_blocks(ctx, ref) do
      tools = (caps && caps.tools) || []

      case Opus.authority_for(ctx, :default, ref) do
        {:ok, %{profile_id: profile_id}} ->
          with {:ok, diff} <- held_diff(ctx, ref, profile_id),
               do: {:ok, {:granted, gaps(ref, diff, tools), profile_id}}

        {:error, {:consent_required, %{shape_diff: diff} = required}} when is_list(diff) ->
          {:ok, {:stale, gaps(ref, diff, tools), Map.get(required, :profile_id)}}

        {:error, reason} ->
          refused(reason)
      end
    else
      {:error, reason} -> refused(reason)
    end
  end

  defp refused(reason) do
    case classify_refusal(reason) do
      {:ok, :stale} -> {:ok, {:stale, @none, refused_profile(reason)}}
      {:ok, :absent} -> {:ok, :absent}
      {:error, _} = refused -> refused
    end
  end

  defp refused_profile({:consent_required, %{profile_id: id}}) when is_binary(id), do: id
  defp refused_profile(_reason), do: nil

  defp held_diff(ctx, ref, profile_id) do
    case Opus.held_diff(ctx, profile_id, ref) do
      {:ok, diff} -> {:ok, diff}
      {:error, {:head, reason}} -> held_refusal(reason)
      {:error, reason} -> held_refusal(reason)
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

  defp gaps(ref, diff, tools) do
    actions =
      for %{node: ^ref, capability: capability, added: added} <- diff,
          capability in @actions,
          action <- added,
          do: action

    parts =
      for %{node: node, capability: capability, added: [_ | _]} <- diff,
          node != ref,
          not String.starts_with?(capability, "provided."),
          uniq: true,
          do: node

    hands = for key <- tools, hand = hand_of(key), hand in parts, into: %{}, do: {key, hand}

    %{actions: actions, parts: Enum.sort(parts), hands: hands}
  end

  # The catalyst an entry of a source's list runs on, or nil.
  defp hand_of(key) do
    case String.split(key, ".", parts: 2) do
      [family, _action] -> Aqua.Hands.catalyst_for(family)
      _undotted -> nil
    end
  end

  @doc """
  Every local component that declares dependencies or tools, whatever
  its kind (`Compendium.local_source_refs/1`), and every agent, whose
  consent no longer answers, or leaves out part of what it asks for
  (`t:row/0`), the components first: the one read a page makes of them,
  which its banner and Aqua's switches both show.

  Installing a component widens the closure a consent was minted against,
  and it widens it for every source that names it. Recovery is per
  source, so the caller is told which, not just that something changed.
  A source that cannot be read fails alone: the answer is then
  `{:error, refusal, rows}`, the first refusal met beside the rows of
  every source that could be read, so an outage is never read as
  "nothing is stale" and what is known of the others, Aqua's own grant
  among them, is kept. A list of the sources that cannot be read is
  `{:error, refusal}`.
  """
  @spec stale_refs(Context.t()) ::
          {:ok, [row()]} | {:error, refusal(), [row()]} | {:error, refusal()}
  def stale_refs(%Context{} = ctx) do
    with {:ok, components} <- Compendium.local_source_refs(ctx),
         {:ok, agents} <- Compendium.agent_source_refs(ctx) do
      (components ++ Enum.map(agents, & &1.ref))
      |> Enum.reduce({[], nil}, fn ref, {rows, refused} ->
        case read(ctx, ref) do
          {:ok, {:stale, gaps, id}} -> {[row(ref, :stale, gaps, id) | rows], refused}
          {:ok, {:granted, @none, _id}} -> {rows, refused}
          {:ok, {:granted, gaps, id}} -> {[row(ref, :narrowed, gaps, id) | rows], refused}
          {:ok, :absent} -> {rows, refused}
          {:error, reason} -> {rows, refused || reason}
        end
      end)
      |> case do
        {rows, nil} -> {:ok, Enum.reverse(rows)}
        {rows, reason} -> {:error, reason, Enum.reverse(rows)}
      end
    end
  end

  defp row(ref, state, gaps, profile_id),
    do: %{ref: ref, state: state, gaps: gaps, profile_id: profile_id}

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
