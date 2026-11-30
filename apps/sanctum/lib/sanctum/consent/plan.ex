# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Consent.Plan do
  @moduledoc """
  The plan verb: everything the operator must see before deciding, plus
  the plan token that pins what they were shown.

  The token binds the **shape digest** — the pre-decision facts — and the
  expected consent revision, and is consumed only at commit. Preview stays
  re-runnable while the operator changes decisions; if the world moves
  between plan and commit (a new release, a concurrent revision), the
  bindings no longer match and the commit surfaces `consent_conflict`
  instead of granting against stale facts.

  Needs vocabulary: a manifest's declared needs are its slots, and a
  manifest that declares no needs exposes the single ingress slot,
  spelled `"@ingress"` in decisions — the edge the bound credential
  rides. The blob edge-key grammar reserves `@`-prefixed names, so a
  declared need can never collide with it.

  A dependency edge of the closure whose target declares a credential
  need is a `dependency_needs` row: who lends, what it needs, and which
  of its own owner profiles bind an entry — the candidates a `selections`
  decision picks from, so that edge runs the dependency with the key
  bound on that profile rather than a copy of its own.

  The ask is answered as `rows`, the typed rows of `Prima.ConsentPreview`
  in their JSON form, one per resource each node of the closure asks for,
  its limits, and a tincture's frame, streams and system actions:
  what a narrowing is chosen from, none of it narrowed yet.

  `asks` are the actions the closure's reagents declare they ask their
  person about before doing them (`Prima.Manifest.Asks`), each `%{node,
  name, title}`: the source's own first, in its manifest's order, then
  each dependency's by node. They are the developer's claim, which
  nothing checks, and they grant nothing, so they are no row of the ask
  and no part of its digest. A closure that cannot be resolved has none.

  A plan for a profile with a head says what the head holds:
  `head_bindings`, each binding the head
  holds as `%{binding_key, lifetime: %{kind, until}, consumed}`, the
  field map its blob holds at that key (`fields`, absent for a lent
  binding and for one the blob does not hold), what it binds (`entry_id`,
  `share_id` or a lending profile's `label`) from its
  `consent_vault_refs` row (`consumed` when a root has used a `once`
  binding), placed as the commit reads it (`source`, `node`,
  `edge`, `dep`, `connection` and the `need` it was bound for,
  `Sanctum.Consent.Commit.head_place/2`), so a re-grant reopens on what
  the head holds,
  never wider, and a surface can offer to grant a consumed `once` binding
  again; `head_narrowing`, per consent-graph node the narrowing the head
  holds against the ask as it stands, in the decisions' `subset` shape
  (`head_narrowing/4`, the one definition `Sanctum.Consent.Commit.grant/2`
  re-issues too), so a re-grant opens as narrow as its head, and a method
  newly asked for, or a dependency a release added, opens off; and, when
  the component's shape moved since the head, `shape_diff`, the head as
  the person narrowed it against the live ask, every node of the closure,
  each entry naming its node and whether the head never held it or the
  ask no longer names it (`Sanctum.Consent.ShapeDiff`, read against the
  ask the narrowing is); and `head_decisions`, what the head decided that
  no choice of a walk restates, in the decisions' wire shape: its
  `invoke_mode` and, for a component, whose tool servers are the caller's
  choice, its `tool_servers` by name and patterns, which a re-grant sends
  with its own choices so it renews them as they were, never as the
  defaults; and `head_tool_servers_gone`, by name, each of those servers
  the athanor can no longer grant (gone from it, or its configuration no
  longer digests), which `head_decisions` leaves out, so a re-grant
  renews without it and a surface says so. With no head,
  `head_bindings`, `head_narrowing`, `head_decisions`,
  `head_tool_servers_gone` and `shape_diff` are empty. A plan
  reads the head once, so all it says of the head and the revision it
  expects are of one read. A head row that does not decode, or whose
  policy fails its digest or does not parse, refuses the plan
  `{:corrupt, {:profile, profile_id}}`: its narrowing is unknown.

  `candidates` are the athanor's active entries. An OAuth entry's token is
  dispensed for every scope the entry holds, never fewer, so a need is met
  only by an OAuth candidate holding exactly its scopes.

  ## Each need's choice

  Every row of `needs`, and every need of a `dependency_needs` row,
  answers what can meet it and what the plan suggests (`need_choice/2`):

    * `candidates` — the athanor's active entries and the shares offered
      to the person (`Sanctum.Shares.offered/1`) of the need's kind whose
      destination covers the hosts and paths the need declares
      (`entry_fit/2`), whatever their label, each `%{source: "own" |
      "share", entry_id | share_id, name, kind, provider, destination,
      disclosed, fit, label_match, field_names, fields}`, a share's also
      naming its `owner` (the owner's display name), its `name` "Shared
      by" the owner; an OAuth one holding exactly the need's scopes, as
      above, and one holding at least one field when the need reads one.
      `provider` is the entry's label, `""` for none; `fit` is `"exact"`
      when every need host is one of the entry's hosts as written and
      `"wildcard"` when one is matched only by a `*.` pattern, nil for the
      `@ingress` slot; `label_match` whether the label is the need's
      qualifier. `field_names` are the entry's, sorted, and `fields` the
      automatic map from each field the need reads to the entry field
      that answers it (`field_map/2`), nil when the person must choose
      it. A share has no component policy and is a candidate wherever it
      fits. A need the component reads itself — a disclose-only need,
      which declares no `attach`, the `@ingress` slot of a manifest
      declaring no needs, and a `disclose: true` need — is met by a
      disclosed entry of the athanor alone, never by a share. Candidates
      are ranked: a label equal to the need's qualifier first, then an
      exact fit before a wildcard one, then the athanor's own entry before
      a share, then by name and id.
    * `suggested` — `%{entry_id: id}` or `%{share_id: id}`: the
      athanor's default of the need's qualifier (`Arca.VaultDefaults`)
      when it is a candidate, else the only candidate, else nil. A share
      is never a default. A default suggests; it never binds.
    * `choice_required` — true only when several candidates match and
      none is suggested.
    * `attach_only_held` — for a need the component reads itself, true
      when it has no candidate and an attach-only entry of the athanor
      fits it, which is why nothing can meet it; false otherwise.
    * `source` — `"provided"` for a dependency's need the node's
      `provides` covers, which shows that configuration's `destination`
      and takes no candidate; otherwise the suggested candidate's source,
      or nil.
    * `newer_shipped` — for a disclose-only need, the newer version the
      install media ships of the component (`Components.newer_shipped/2`),
      or nil.

  Each declared need, the app's own and a dependency's, also names what a
  surface prefills a new entry for it from: its `kind` and `provider` (the
  type's qualifier), `disclose_only` (it declares no attach rule),
  `disclose` (true only where it declares `disclose: true`), and the
  `hosts` and `paths` it declares, nil where it declares none. A
  dependency row's lenders (`candidates`) each name the field map
  (`fields`, `%{}` for none) and the OAuth `scopes` (`[]` for none) the
  lending profile's binding projects.

  `warnings` names, for each required need nothing can meet, the need
  and the hosts it calls, and for a disclose-only need that the component reads
  the value itself, with the newer shipped version when there is one; and
  each `provides` entry that provides nothing (a need its dependency does
  not declare, or declares with no attach rule) and each dependency the
  configuration would fill twice, since its edge holds one credential.

  A closure that cannot be resolved is `unresolved`: `%{reason, missing}`,
  the reason's tag (`"unresolvable_dependency"`, `"missing_release_digest"`
  or the resolution's own) and the name-level ref of what is missing,
  `nil` when the resolution names none. Its `rows` are empty, since the
  source's rows alone are not the ask, and it offers no selection; the
  preview and the commit refuse it. A resolved closure is `unresolved:
  nil`.
  """

  alias Prima.Authority.RootSelect
  alias Sanctum.Consent.Components

  require Components

  alias Sanctum.Consent.Authz
  alias Sanctum.Consent.BlobBuilder
  alias Sanctum.Consent.Proof
  alias Sanctum.Consent.ShapeDerivation
  alias Sanctum.Consent.ShapeDigest
  alias Sanctum.Context

  # Ten minutes: an operator reads candidates and decides. The commit
  # proof (120s) is the short-lived one; the plan token only pins facts.
  @plan_ttl_ms 600_000

  # The needs a binding meets, an entry's; the others name a component.
  @credential_kinds Prima.Manifest.Needs.binding_kinds()

  @type t :: %{
          plan_token: String.t(),
          shape_digest: String.t(),
          expected_consent_revision: non_neg_integer(),
          profile_id: String.t() | nil,
          source_ref: String.t(),
          needs: [map()],
          dependency_needs: [map()],
          caps: map(),
          limits: map(),
          rows: [BlobBuilder.row()],
          asks: [%{node: String.t(), name: String.t(), title: String.t()}],
          unresolved: %{reason: String.t(), missing: String.t() | nil} | nil,
          head_bindings: [head_binding()],
          head_narrowing: map(),
          head_tool_servers: [%{name: String.t(), digest: String.t(), record: map()}],
          head_decisions: map(),
          head_tool_servers_gone: [String.t()],
          shape_diff: [Sanctum.Consent.ShapeDiff.entry()],
          candidates: [map()],
          tool_server_candidates: [Sanctum.Proxy.tool_server_candidate()],
          warnings: [String.t()],
          defaults: map()
        }

  @typedoc """
  One binding of the profile's head, as its `consent_vault_refs` row holds
  it, and, where its key and binding can be read, placed as the commit
  reads it (`Sanctum.Consent.Commit.head_place/2`): `source`, which of
  `entry_id`, `share_id` and `label` it binds; the
  `node` and `edge` its key names, the dependency the edge reaches
  (`dep`) and its account's name (`connection`); and the `need` it was
  bound for, absent when that cannot be told.
  """
  @type head_binding :: %{
          required(:binding_key) => String.t(),
          required(:lifetime) => %{kind: String.t(), until: String.t() | nil},
          required(:consumed) => boolean(),
          optional(:fields) => %{optional(String.t()) => String.t()},
          optional(:entry_id) => String.t(),
          optional(:share_id) => String.t(),
          optional(:label) => String.t(),
          optional(:source) => String.t(),
          optional(:node) => String.t(),
          optional(:edge) => String.t(),
          optional(:dep) => String.t(),
          optional(:connection) => String.t(),
          optional(:need) => String.t()
        }

  @doc """
  Stage a consent: facts, candidates, and the plan token.

  `ref` names the source, its profiles keyed by its name-level ref. A
  name-level ref plans the newest installed version; a ref pinned to an
  installed version plans that version, so the head a commit of it writes
  records that version's shape. The preview and the commit read the
  decisions' `ref` the same way.

  A dependency's lenders are read as the loader reads a selection's
  (`Sanctum.Consent.Loader`), keeping a store that cannot answer, a
  damaged row and an absent one apart, never a plan with that lender
  missing:

    * a profile list, a lender's head, or the entry a lender's head binds,
      that could not be read refuses the plan `{:lender_unavailable, dep}`
      (for the entry, any refusal of `Sanctum.VaultReader.usable/3` or
      `Sanctum.Shares.binding/2` that is not one of the answers below);
    * a profile row, a lender's head, or a head's policy that does not
      decode, or whose bytes fail their digest, refuses it
      `{:lender_corrupt, dep, profile_id}`.

  A dependency with no profile lends nothing, and so does a profile whose
  head is absent, binds no entry on the dependency's ingress, or binds an
  entry its reader answers is missing (`:not_found`), not usable
  (`{:entry_unavailable, …}`, `{:binding_mismatch, …}`), rebound, not
  offered to this person or not theirs to use (`:not_offered`,
  `:denied`, `:anonymous_denied`, `:no_person`, and for a share
  `:owner_not_standing`).

  The plan's own reads refuse on their terms, as `Prima.Refusal` rows
  them, so an outage never reads as an absence: an entry the athanor
  no longer holds is `{:not_found, {:component, source_ref}}`; a store
  that could not answer is that store unavailable, `{:unavailable,
  "The Compendium"}` for the entry's rows and its closure, `{:unavailable,
  "Consent profiles"}` for its profiles and head, `{:unavailable,
  "Vault"}` for the entries and defaults a need is met from,
  `{:unavailable, "Tool servers"}` for the tool servers its head grants,
  and `{:unavailable, "Shares"}` for the shares offered to the person;
  a source whose stored manifest does not decode is `{:corrupt,
  {:manifest, source_ref}}`; and a profile's head row that does not
  decode is `{:corrupt, {:profile, profile_id}}`, as a head whose policy
  fails its digest or does not parse is. A dependency whose stored
  manifest does not decode leaves the closure unresolved, `%{reason:
  "corrupt_manifest", missing: dep_ref}` (`closure_rows/3`), never a plan
  with that dependency's needs missing; one not installed leaves it
  unresolved as missing.
  """
  @spec plan(Context.t(), map()) :: {:ok, t()} | {:error, term()}
  def plan(%Context{} = ctx, %{ref: ref} = params) when is_binary(ref) do
    label = Map.get(params, :label, "default")
    kind = Map.get(params, :kind, :owner)

    with :ok <- Authz.authorize_staging(ctx),
         :ok <- RootSelect.check_label(label),
         {:ok, source_ref, version} <- planned_source(ref),
         {:ok, component} <- source_component(ctx, source_ref, version),
         {:ok, shape_input} <-
           ctx
           |> ShapeDerivation.shape_input(source_ref, version || :latest)
           |> read({:components, source_ref}),
         {:ok, shape_digest} <- ShapeDigest.compute(shape_input),
         {:ok, profile_id, expected_revision, head} <-
           ctx |> locate_head(source_ref, label, kind) |> read(:profiles),
         stored = if(head, do: {:ok, head, profile_id}, else: :none),
         {:ok, manifest} <- manifest(component, source_ref),
         {:ok, resources, limits} <-
           Sanctum.Consent.BlobBuilder.node_grant(source_ref, manifest),
         {:ok, {closure, closure_rows}} <- closure(ctx, component),
         {:ok, rows} <- ask_rows(closure, closure_rows),
         {:ok, asks} <- declared_asks(closure, component, closure_rows),
         {:ok, sources} <- ctx |> choice_sources() |> read(:vault),
         candidates = sources.own,
         needs = need_rows(ctx, sources, {component, manifest}),
         {:ok, {dependency_needs, provided_notes}} <-
           dependency_needs(ctx, sources, closure, closure_rows),
         {:ok, asked} <- held_ask(ctx, stored, source_ref, {closure, closure_rows}),
         {:ok, head_narrowing} <- held_narrowing(stored, source_ref, asked),
         {:ok, shape_diff} <- held_shape_diff(ctx, stored, shape_digest, source_ref, asked),
         servers = head_servers(stored, source_ref),
         {:ok, chosen} <- chosen_servers(ctx, servers, {source_ref, manifest}),
         {:ok, plan_token} <-
           mint_token(ctx, shape_digest, profile_id, expected_revision) do
      # A head binding is read as the commit reads it (`Commit.head_place/2`),
      # over this plan's own closure and choice sources.
      reads =
        {ctx, sources,
         %{
           source_ref: source_ref,
           declared: Prima.Manifest.Needs.from_manifest(manifest),
           rows: closure_rows
         }}

      head = head_facts(stored, reads)

      {:ok,
       %{
         plan_token: plan_token,
         shape_digest: shape_digest,
         expected_consent_revision: expected_revision,
         profile_id: profile_id,
         source_ref: source_ref,
         needs: needs,
         dependency_needs: dependency_needs,
         caps: resources,
         limits: limits,
         rows: rows,
         asks: asks,
         unresolved: unresolved(closure),
         head_bindings: head.bindings,
         head_narrowing: head_narrowing,
         head_tool_servers: head_tool_servers(servers),
         head_decisions: head_decisions(stored, chosen),
         head_tool_servers_gone: head_tool_servers_gone(chosen),
         shape_diff: shape_diff,
         candidates: candidates,
         tool_server_candidates: tool_server_candidates(ctx, source_ref, manifest),
         warnings: need_warnings(needs, provided_notes),
         defaults: %{scope: :versionless, kind: kind, label: label, invoke_mode: :open_inert}
       }}
    end
  end

  def plan(_ctx, _params), do: {:error, {:invalid_plan, :ref_required}}

  @doc false
  # Shared with the commit path: the tool servers an agent source's own
  # tools name, each `server:tool` (`Compendium.AgentSource`), each server
  # with exactly the tools named as its patterns. They are its grant's
  # tool-server decisions, shown and chosen by no caller. Nil for a
  # component, whose grant's servers are the caller's choice among the
  # athanor's.
  @spec declared_tool_servers(String.t(), map()) ::
          [%{server_name: String.t(), tool_patterns: [String.t()]}] | nil
  def declared_tool_servers(source_ref, manifest) do
    case Prima.ComponentRef.parse(source_ref) do
      {:ok, %Prima.ComponentRef{kind: "agent"}} -> servers_of(declared_tools(manifest))
      _component -> nil
    end
  end

  defp servers_of(tools) do
    pairs =
      for key when is_binary(key) <- tools,
          [server, tool] <- [String.split(key, ":", parts: 2)],
          do: {server, tool}

    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {server, tools} ->
      %{server_name: server, tool_patterns: tools |> Enum.uniq() |> Enum.sort()}
    end)
    |> Enum.sort_by(& &1.server_name)
  end

  defp declared_tools(%{"caps" => %{"tools" => tools}}) when is_list(tools), do: tools
  defp declared_tools(_manifest), do: []

  # What a plan offers a grant's tool servers from: an agent source's own,
  # or, for a component, every server of the athanor.
  defp tool_server_candidates(ctx, source_ref, manifest) do
    case declared_tool_servers(source_ref, manifest) do
      nil ->
        Sanctum.Proxy.impl!().consent_candidates(ctx)

      declared ->
        for %{server_name: name} <- declared,
            {:ok, candidate} <- [Sanctum.Proxy.impl!().consent_candidate(ctx, name)],
            do: candidate
    end
  end

  @doc false
  # Shared with the commit path: which profile (if any) this grant would
  # revise, and the revision the caller must expect. A needs_consent
  # profile is a first-class target — re-consent is how it unblocks.
  def locate_profile(ctx, source_ref, label, kind) do
    with {:ok, profile_id, revision, _head} <- locate_head(ctx, source_ref, label, kind),
         do: {:ok, profile_id, revision}
  end

  # `locate_profile/4` with the head it read, nil for no profile or no
  # head: a plan reads the profile's head this once, so what it says of
  # the head and the revision it expects are of the same read.
  defp locate_head(ctx, source_ref, label, kind) do
    with {:ok, profiles} <- Arca.ConsentStorage.profiles(Context.actor(ctx), source_ref) do
      case Enum.find(profiles, fn p -> p.label == label and p.kind == kind end) do
        nil ->
          {:ok, nil, 0, nil}

        profile ->
          case read_head(ctx, profile.id) do
            {:ok, consent} -> {:ok, profile.id, consent.revision, consent}
            {:error, :no_head} -> {:ok, profile.id, 0, nil}
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  @doc false
  # A profile's head as the plan, the preview, the commit and the grant
  # read it: a row whose stored columns do not decode is the damaged
  # profile, never an outcome that could not be confirmed.
  def read_head(ctx, profile_id) do
    case Arca.ConsentStorage.head_consent(Context.actor(ctx), profile_id) do
      {:error, {:invalid_stored_value, _}} -> {:error, {:corrupt, {:profile, profile_id}}}
      answer -> answer
    end
  end

  @doc false
  # The source a plan, a preview and a commit grant: the name-level ref
  # its profiles are keyed by, and the version planned, nil for the
  # newest. A ref pinned to a version (`Prima.ComponentRef`'s grammar)
  # plans that installed version: its row, its closure and its shape, so
  # the head records what that version reads.
  def planned_source(ref) do
    case Prima.ComponentRef.parse(ref) do
      {:ok, parsed} -> {:ok, Prima.ComponentRef.to_name_ref(parsed), parsed.version}
      {:error, reason} -> {:error, {:invalid_ref, reason}}
    end
  end

  @doc false
  def name_ref(ref) do
    case Prima.ComponentRef.to_name_ref(ref) do
      {:ok, name_ref} -> {:ok, name_ref}
      {:error, reason} -> {:error, {:invalid_ref, reason}}
    end
  end

  # The non-component stores' declared outage terms; component reads use
  # the component-facts port's classification.
  @outages [:database_error, :unavailable]

  @doc false
  # The source's newest row, or the row of `version`, as the plan, the
  # preview, the commit and the grant read it: a store that could not
  # answer is the components unavailable, never a component that is not
  # there; any other refusal, one the athanor does not hold among them, is
  # `{:component_not_found, reason}`.
  def fetch_component(ctx, source_ref, version \\ nil) do
    with {:ok, parsed} <- Prima.ComponentRef.parse(source_ref),
         {:ok, component} <- row(ctx, parsed, version) do
      {:ok, component}
    else
      {:error, outage} when Components.is_outage(outage) ->
        {:error, {:unavailable, "The Compendium"}}

      {:error, reason} ->
        {:error, {:component_not_found, reason}}
    end
  end

  defp asked_ref(source_ref, nil), do: source_ref

  defp asked_ref(source_ref, version) do
    {:ok, parsed} = Prima.ComponentRef.parse(source_ref)
    Prima.ComponentRef.to_string(%{parsed | version: version})
  end

  defp row(ctx, parsed, nil),
    do: Components.get_latest(ctx, parsed.name, parsed.namespace, parsed.kind)

  defp row(ctx, parsed, version),
    do: Components.get_component(ctx, parsed.name, version, parsed.namespace, parsed.kind)

  # The source's row as a plan reads it: a component the athanor does not
  # hold, or a version of it the athanor does not hold, is not found under
  # the reference the person asked for (`Prima.Refusal`'s row), and the
  # rest as `fetch_component/3` answers it.
  defp source_component(ctx, source_ref, version) do
    case fetch_component(ctx, source_ref, version) do
      {:error, {:component_not_found, :not_found}} ->
        {:error, {:not_found, {:component, asked_ref(source_ref, version)}}}

      answer ->
        answer
    end
  end

  # A read the plan makes, refused on its terms (`Prima.Refusal`'s rows):
  # a store that could not answer is that store unavailable, so an outage
  # never reads as an absence or a sentence; a component the athanor no
  # longer holds is not found; every other refusal, a damaged manifest's
  # `{:corrupt, {:manifest, ref}}` among them, is the read's own.

  defp read({:error, :not_found}, {:components, source_ref}),
    do: {:error, {:not_found, {:component, source_ref}}}

  defp read({:error, outage}, {:components, _source_ref}) when Components.is_outage(outage),
    do: {:error, {:unavailable, "The Compendium"}}

  defp read({:error, outage}, :profiles) when outage in @outages,
    do: {:error, {:unavailable, "Consent profiles"}}

  defp read({:error, outage}, :vault) when outage in @outages,
    do: {:error, {:unavailable, "Vault"}}

  defp read(answer, _store), do: answer

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # A manifest that does not decode is a damaged row, refused by the ref it
  # was read under and never by its bytes: read as declaring nothing, its
  # needs would drop out of the grant and the plan.
  defp manifest(row, ref) do
    case Prima.Manifest.decode_strict(Map.get(row, :manifest)) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, :malformed_manifest} -> {:error, {:corrupt, {:manifest, ref}}}
    end
  end

  # Declared needs become the sheet's rows — the operator sees each
  # need's reason, never the developer's key names — each with what can
  # meet it and what the plan suggests (`need_choice/2`). A manifest with
  # no needs block keeps the single ingress slot, which the component
  # reads itself.
  defp need_rows(ctx, sources, {component, manifest}) do
    newer = fn -> newer_shipped(ctx, component) end

    case Prima.Manifest.Needs.from_manifest(manifest) do
      nil ->
        [
          %{
            need: Prima.Authority.Blob.ingress_key(),
            reason: "credentials this component may use when invoked",
            required: false,
            hosts: nil,
            paths: nil,
            disclose: false
          }
          |> Map.merge(choice_row(sources, nil))
          |> Map.put(:newer_shipped, newer.())
        ]

      declared ->
        Enum.map(declared, fn need ->
          %{
            need: need.name,
            type: "#{need.kind}:#{need.qualifier}",
            reason: need.reason,
            fields: need.fields,
            scopes: need.scopes,
            required: need.required
          }
          |> Map.merge(prefill(need))
          |> Map.merge(choice_row(sources, need))
          |> put_newer_shipped(need, newer)
        end)
    end
  end

  defp credential?(%{kind: kind}), do: kind in @credential_kinds

  # What a declared need says of the entry that can meet it, which a
  # surface prefills a new entry from: its kind and provider, whether the
  # component reads the value itself, and the destination it declares.
  defp prefill(need) do
    %{
      kind: need.kind,
      provider: need.qualifier,
      disclose_only: credential?(need) and Prima.Manifest.Needs.disclose_only?(need),
      disclose: Map.get(need, :disclose) == true,
      hosts: declared_list(Map.get(need, :hosts)),
      paths: declared_list(Map.get(need, :paths))
    }
  end

  defp declared_list([_ | _] = list), do: list
  defp declared_list(_none), do: nil

  # A disclose-only credential need names the newer shipped version, which
  # may attach rather than disclose; every other need names none.
  defp put_newer_shipped(row, need, newer) do
    if credential?(need) and Prima.Manifest.Needs.disclose_only?(need),
      do: Map.put(row, :newer_shipped, newer.()),
      else: Map.put(row, :newer_shipped, nil)
  end

  defp newer_shipped(ctx, component) do
    case Components.newer_shipped(ctx, component) do
      {:ok, version} -> version
      {:error, _unreadable} -> nil
    end
  end

  defp choice_row(_sources, %{kind: kind}) when kind not in @credential_kinds,
    do: %{
      candidates: [],
      suggested: nil,
      choice_required: false,
      attach_only_held: false,
      source: nil
    }

  defp choice_row(sources, need) do
    choice = need_choice(sources, need)

    Map.merge(choice, %{
      source: suggested_source(choice),
      attach_only_held: attach_only_held?(sources, need, choice.candidates)
    })
  end

  # Why a need the component reads itself has no candidate: an entry of
  # the athanor fits it and is attach-only.
  defp attach_only_held?(_sources, nil, _candidates), do: false

  defp attach_only_held?(sources, need, []) do
    reads_itself?(need) and
      Enum.any?(sources.own, &(&1.attach_only and entry_fit(need, &1) != :none))
  end

  defp attach_only_held?(_sources, _need, _candidates), do: false

  defp suggested_source(%{suggested: %{entry_id: _}}), do: "own"
  defp suggested_source(%{suggested: %{share_id: _}}), do: "share"
  defp suggested_source(_choice), do: nil

  # A required credential need nothing can meet is satisfiable only after
  # the person creates an entry — say so up front, naming the need and
  # the hosts it calls; a need the component reads itself says so, and names
  # the newer version the media ships when there is one. Then what the
  # closure's `provides` blocks cannot provide.
  defp need_warnings(needs, provided_notes) do
    for(
      %{required: true, kind: kind, candidates: []} = need <- needs,
      kind in @credential_kinds,
      do: need_warning(need)
    ) ++ provided_notes
  end

  defp need_warning(%{disclose_only: true} = need) do
    "The #{need.need} credential needs a disclosed #{kind_words(need)}: the component reads " <>
      "the value itself, and the vault has no disclosed one yet" <> newer_words(need) <> "."
  end

  defp need_warning(need) do
    "The #{need.need} credential needs #{article(kind_words(need))}, and the vault has none yet."
  end

  defp kind_words(%{kind: "oauth"} = need) do
    "OAuth sign-in to #{Enum.join(need.hosts, ", ")} granting " <>
      Enum.join(scope_set(need.scopes), ", ")
  end

  defp kind_words(%{kind: "api_key"} = need),
    do: "API key for #{Enum.join(need.hosts || [], ", ")}"

  defp kind_words(need), do: "#{need.kind} entry for #{Enum.join(need.hosts || [], ", ")}"

  defp article(<<first, _::binary>> = words) when first in ~c"AEIOU", do: "an " <> words
  defp article(words), do: "a " <> words

  defp newer_words(%{newer_shipped: version}) when is_binary(version),
    do: ", or update to version #{version}, which the release ships"

  defp newer_words(_need), do: ""

  defp scope_set(scopes) when is_list(scopes), do: scopes |> Enum.uniq() |> Enum.sort()
  defp scope_set(_scopes), do: []

  # ---------------------------------------------------------------------------
  # A need's choice
  # ---------------------------------------------------------------------------

  @typedoc """
  What a need's choice reads: the athanor's active entries, the shares
  offered to the person, the defaults.
  """
  @type choice_sources :: %{
          own: [map()],
          shares: [Sanctum.Shares.binding_view()],
          defaults: map()
        }

  @doc false
  # Read once per plan or preview: the athanor's active entries, the
  # shares offered to the context's person (none for a context with no
  # person) and the
  # athanor's default per provider. A store that could not answer what is
  # offered is `{:unavailable, "Shares"}`: read as none offered, the walk
  # would offer to connect a key over keys that exist.
  @spec choice_sources(Context.t()) :: {:ok, choice_sources()} | {:error, term()}
  def choice_sources(ctx) do
    with {:ok, entries} <- Sanctum.Vault.list(ctx),
         {:ok, defaults} <- Sanctum.Vault.defaults(ctx),
         {:ok, shares} <- shares(ctx) do
      {:ok,
       %{
         own: Enum.filter(entries, &bindable?/1),
         shares: shares,
         defaults: defaults
       }}
    end
  end

  # An entry the plan offers: an active one.
  @doc false
  @spec bindable?(map()) :: boolean()
  def bindable?(%{status: "active"}), do: true
  def bindable?(_entry), do: false

  # A person who does not stand, or no person, is offered no share.
  defp shares(ctx) do
    case Sanctum.Shares.offered(ctx) do
      {:ok, shares} -> {:ok, shares}
      {:error, outage} when outage in @outages -> {:error, {:unavailable, "Shares"}}
      {:error, _no_person} -> {:ok, []}
    end
  end

  @doc false
  # What a person reads a key shared with them as: whose it is, never the
  # owner's name for the entry.
  @spec shared_name(String.t()) :: String.t()
  def shared_name(owner), do: "Shared by " <> owner

  @doc false
  # One need's choice (see the moduledoc): its candidates, the one the
  # plan suggests and whether the person must choose. `need` is a
  # declared credential need (`Prima.Manifest.Needs.from_manifest/1`'s) or
  # nil for the `@ingress` slot of a manifest declaring none. The commit's
  # preview rows read the same rule.
  @spec need_choice(choice_sources(), map() | nil) :: %{
          candidates: [map()],
          suggested: map() | nil,
          choice_required: boolean()
        }
  def need_choice(sources, need) do
    candidates =
      need
      |> offered(sources)
      |> Enum.sort_by(&rank/1)

    suggested = suggestion(candidates, sources, need)

    %{
      candidates: candidates,
      suggested: suggested,
      choice_required: length(candidates) > 1 and suggested == nil
    }
  end

  # A need is met by an entry or a share.
  defp offered(need, sources),
    do:
      Enum.flat_map(sources.own, &own_candidate(&1, need)) ++
        Enum.flat_map(sources.shares, &share_candidate(&1, need))

  # A need the component reads itself is met by a disclosed entry alone.
  defp reads_itself?(nil), do: true

  defp reads_itself?(need),
    do: Prima.Manifest.Needs.disclose_only?(need) or Map.get(need, :disclose) == true

  defp own_candidate(entry, need) do
    candidate =
      %{
        source: "own",
        entry_id: entry.id,
        name: entry.name,
        kind: entry.kind,
        provider: entry.provider_hint,
        destination: canonical_destination(entry.destination),
        disclosed: not entry.attach_only
      }
      |> with_fields(entry.field_names, need)
      |> with_fit(entry, need)

    if meets?(candidate, entry.oauth_scopes, need) and mappable?(candidate, need) and
         (candidate.disclosed or not reads_itself?(need)),
       do: [candidate],
       else: []
  end

  # A share has no component policy: it meets any need it fits, on any
  # node, and never one the component reads itself, since it is attach-only.
  defp share_candidate(_share, nil), do: []

  defp share_candidate(share, need) do
    candidate =
      %{
        source: "share",
        share_id: share.id,
        name: shared_name(share.owner),
        owner: share.owner,
        kind: share.kind,
        provider: share.provider_hint,
        destination: canonical_destination(share.destination),
        disclosed: false
      }
      |> with_fields(share.field_names, need)
      |> with_fit(share, need)

    if not reads_itself?(need) and meets?(candidate, [], need) and mappable?(candidate, need),
      do: [candidate],
      else: []
  end

  # The `@ingress` slot of a manifest declaring no needs names no kind or
  # destination: any disclosed entry may meet it.
  defp meets?(_candidate, _scopes, nil), do: true

  defp meets?(candidate, scopes, need),
    do: candidate.fit != nil and scopes_met?(candidate, scopes, need)

  defp with_fit(candidate, _entry, nil), do: Map.merge(candidate, %{fit: nil, label_match: false})

  defp with_fit(candidate, entry, need) do
    fit =
      case entry_fit(need, entry) do
        :exact -> "exact"
        :wildcard -> "wildcard"
        :none -> nil
      end

    label_match = entry.provider_hint != "" and entry.provider_hint == need.qualifier
    Map.merge(candidate, %{fit: fit, label_match: label_match})
  end

  # The offer's order: the need's own label first, an exact fit before a
  # wildcard one, the athanor's entry before a share, then name and id, so
  # the order is total.
  defp rank(candidate) do
    {not candidate.label_match, candidate.fit == "wildcard", source_rank(candidate.source),
     candidate.name, candidate_id(candidate)}
  end

  defp source_rank("own"), do: 0
  defp source_rank("share"), do: 1

  defp candidate_id(candidate), do: Map.get(candidate, :entry_id) || Map.get(candidate, :share_id)

  @doc """
  How `entry` can serve the declared credential `need` by where it may
  go: `Prima.Manifest.Needs.fit/2` of its destination, `:exact`,
  `:wildcard` or `:none`. An entry of another kind, or whose destination
  does not parse, is `:none`. `entry` names its `kind` and its
  `destination`, a `Prima.Destination` or the map `Prima.Destination.to_map/1`
  writes. The plan's candidates, the commit's bindings and selections
  and the provisioning walk all decide by it.
  """
  @spec entry_fit(map(), map()) :: :exact | :wildcard | :none
  def entry_fit(%{kind: kind} = need, %{kind: kind, destination: destination}) do
    case destination do
      %Prima.Destination{} ->
        Prima.Manifest.Needs.fit(need, destination)

      %{} = map ->
        case Prima.Destination.from_map(map) do
          {:ok, parsed} -> Prima.Manifest.Needs.fit(need, parsed)
          {:error, _} -> :none
        end

      _absent ->
        :none
    end
  end

  def entry_fit(_need, _entry), do: :none

  defp with_fields(candidate, field_names, need) do
    names = field_names |> Enum.uniq() |> Enum.sort()
    Map.merge(candidate, %{field_names: names, fields: field_map(need, names)})
  end

  # No map is total over an entry with no fields, so an entry holding none
  # meets no need that reads a field.
  defp mappable?(%{field_names: []}, %{fields: [_ | _]}), do: false
  defp mappable?(_candidate, _need), do: true

  @doc """
  The automatic field map of `need` over an entry holding `field_names`:
  each field the need reads to itself when the entry holds every one, or
  the need's one field to the entry's one field, else nil, and the
  person chooses the map. The `@ingress` slot of a manifest declaring no
  needs (`need` nil) reads the entry's own fields, each as itself; an
  OAuth need declaring no fields maps none.
  """
  @spec field_map(map() | nil, [String.t()]) :: %{optional(String.t()) => String.t()} | nil
  def field_map(nil, field_names), do: Map.new(field_names, &{&1, &1})

  def field_map(%{fields: need_fields}, field_names) do
    cond do
      Enum.all?(need_fields, &(&1 in field_names)) -> Map.new(need_fields, &{&1, &1})
      match?({[_], [_]}, {need_fields, field_names}) -> %{hd(need_fields) => hd(field_names)}
      true -> nil
    end
  end

  # An OAuth candidate holds exactly the need's scopes: its token is
  # dispensed for every scope the entry holds, never fewer.
  defp scopes_met?(%{kind: "oauth"}, scopes, need),
    do: scope_set(scopes) == scope_set(need.scopes)

  defp scopes_met?(_candidate, _scopes, _need), do: true

  defp canonical_destination(%{} = map) do
    case Prima.Destination.from_map(map) do
      {:ok, destination} -> Prima.Destination.to_map(destination)
      {:error, _} -> nil
    end
  end

  defp canonical_destination(_absent), do: nil

  # The default of the need's qualifier when it is a candidate (the two
  # are separate reads, so a default naming none suggests nothing here),
  # else the only candidate.
  defp suggestion(candidates, sources, need),
    do: default_candidate(candidates, sources, need) || only(candidates)

  defp default_candidate(_candidates, _sources, nil), do: nil

  defp default_candidate(candidates, sources, need) do
    case Map.get(sources.defaults, need.qualifier) do
      %{vault_entry_id: id} ->
        if Enum.any?(candidates, &(Map.get(&1, :entry_id) == id)), do: %{entry_id: id}

      nil ->
        nil
    end
  end

  defp only([candidate]), do: identity(candidate)
  defp only(_none_or_several), do: nil

  defp identity(%{source: "own", entry_id: id}), do: %{entry_id: id}
  defp identity(%{source: "share", share_id: id}), do: %{share_id: id}

  # What the profile's head binds. A first grant, or a profile with no
  # head, binds none.
  defp head_facts(:none, _reads), do: %{bindings: []}

  defp head_facts({:ok, head, _profile_id}, reads) do
    held = held_field_maps(head)
    %{bindings: Enum.map(head.vault_refs, &head_binding(&1, held, reads))}
  end

  # The field map each bound entry of the head's blob holds, by its
  # binding key. A damaged head holds none here; the plan refuses it
  # through its narrowing (`held_narrowing/3`).
  defp held_field_maps(head) do
    case Sanctum.Consent.Loader.head_blob(head) do
      {:ok, blob} ->
        for {_node, %{edges: edges}} <- blob.nodes,
            {_key, %{vault: vault}} <- edges,
            bound <- bound_with_named(vault),
            into: %{},
            do: {bound.binding_key, bound.projection.fields}

      {:error, _damaged} ->
        %{}
    end
  end

  defp bound_with_named(%{entry_id: _} = vault),
    do: [vault | vault |> Map.get(:named, %{}) |> Map.values()]

  defp bound_with_named(_selected_provided_or_none), do: []

  # What changed against the head when the shape moved
  # (`Sanctum.Consent.ShapeDiff`): nothing for a first grant or an
  # unmoved shape; a side stored damaged refuses the plan as that damage,
  # and a diff that cannot otherwise be shown is none, as the loader reads
  # it.
  defp held_shape_diff(_ctx, :none, _shape_digest, _source_ref, _asked), do: {:ok, []}

  defp held_shape_diff(_ctx, {:ok, %{shape_digest: digest}, _id}, digest, _source_ref, _asked),
    do: {:ok, []}

  defp held_shape_diff(ctx, {:ok, head, _profile_id}, _shape_digest, source_ref, asked) do
    case Sanctum.Consent.ShapeDiff.compute(ctx, source_ref, head.resolved_policy, asked) do
      {:ok, diff} -> {:ok, diff}
      {:error, {:corrupt, _what}} = damage -> damage
      {:error, _unshown} -> {:ok, []}
    end
  end

  @doc """
  The narrowing a stored head holds against the ask as it stands, in the
  decisions' `subset` shape: per consent-graph node the ask names, every
  field of a narrowable kind whose grant on the head differs from the
  ask, named as the head grants it within the ask — the egress domains,
  methods, schemes and private ranges, the storage paths and actions, the
  tools, and each limit (a rate limit by the fields that differ). A head
  no narrowing touched answers `%{}`.

  A narrowing grants part of the ask, so it is the head's grant
  intersected with what the ask still names, each value read as the
  commit reads a narrowing (`BlobBuilder.narrow/5`, domains and paths
  included): what the head granted that the ask no longer names opens as
  nothing, and a field that, so kept, equals the ask names nothing. Each
  limit is the narrower of the head's and the ask's: the ask's where it
  is lower, and for a rate limit, which bounds a burst and a rate at
  once, the overlap, the smaller count over the longer window. Where the
  ask has not moved since the head, everything the head grants lies
  inside it, so the head's grant is named whole.

  A node the head never held, a dependency a release added, grants none
  of what it asks: each narrowable field the ask names is named empty, so
  it is granted only as the person grants it. Its limits, credentials,
  tool servers and declarations are granted whole, as for any node.

  `head` is the stored head revision, read as every head's bytes are
  read (`Sanctum.Consent.Loader.head_blob/1`: its policy hashes to its
  stored digest and parses as a blob), and `asked_blob` the ask's blob,
  built as a commit builds it (`BlobBuilder.build/5` and
  `BlobBuilder.encode/1`), as JSON. A head that fails that read leaves its
  narrowing unknown, so nothing may be re-issued over it:
  `{:error, {:corrupt, {:profile, profile_id}}}`.

  The one definition of what a re-grant keeps: a plan answers it as
  `head_narrowing`, which the grant sheet opens on, and
  `Sanctum.Consent.Commit.grant/2` re-issues it.
  """
  @spec head_narrowing(String.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, {:corrupt, {:profile, String.t()}}}
  def head_narrowing(profile_id, head, source_ref, asked_blob) do
    with {:ok, _blob} <- Sanctum.Consent.Loader.head_blob(head),
         {:ok, head_nodes} <- decoded_nodes(head.resolved_policy),
         {:ok, asked_nodes} <- decoded_nodes(asked_blob) do
      held =
        for {node_key, head_node} <- head_nodes,
            Map.has_key?(asked_nodes, node_key),
            record =
              node_narrowing(
                node_key,
                {BlobBuilder.node_resources(head_nodes, source_ref, node_key),
                 head_node["limits"]},
                {BlobBuilder.node_resources(asked_nodes, source_ref, node_key),
                 asked_nodes[node_key]["limits"]}
              ),
            record != %{},
            into: %{},
            do: {node_key, record}

      unheld =
        for {node_key, _asked_node} <- asked_nodes,
            not Map.has_key?(head_nodes, node_key),
            record = granting_none(BlobBuilder.node_resources(asked_nodes, source_ref, node_key)),
            record != %{},
            into: %{},
            do: {node_key, record}

      {:ok, Map.merge(held, unheld)}
    else
      _unreadable -> {:error, {:corrupt, {:profile, profile_id}}}
    end
  end

  defp decoded_nodes(json) do
    case Jason.decode(json) do
      {:ok, %{"nodes" => nodes}} when is_map(nodes) -> {:ok, nodes}
      _ -> :error
    end
  end

  # A node the head never held, one a release added to the closure: it
  # opens granting none of what it asks, each narrowable field the ask
  # names set to the empty set, which a narrowing reads as granting none,
  # so it is granted only as the person ticks it. Its limits bound it as
  # asked: they grant nothing.
  defp granting_none(asked) do
    sets =
      for {kind, fields} <- [
            {"egress", ~w(domains methods schemes private_ips)},
            {"storage", ~w(paths actions)}
          ],
          asked_kind = (asked && asked[kind]) || %{},
          record =
            for(
              field <- fields,
              Map.get(asked_kind, field, []) != [],
              into: %{},
              do: {field, []}
            ),
          record != %{},
          into: %{},
          do: {kind, record}

    if ((asked && asked["tools"]) || []) != [],
      do: Map.put(sets, "tools", []),
      else: sets
  end

  # The head's grant of one node within the ask, kind by kind: a narrowing
  # grants part of the ask, so what the head grants and the ask no longer
  # names opens as nothing, and a field that, kept, equals the ask narrows
  # nothing. Whether a value lies inside the ask is the narrowing's own
  # reading (`asked?/3`). Where the ask has not moved, everything the head
  # grants lies inside it, and the head's grant is named whole.
  defp node_narrowing(node_key, {head, head_limits}, {asked, asked_limits}) do
    %{}
    |> put_differing(
      "egress",
      fields_differing(node_key, head, asked, "egress", ~w(domains methods schemes private_ips))
    )
    |> put_differing(
      "storage",
      fields_differing(node_key, head, asked, "storage", ~w(paths actions))
    )
    |> put_differing("tools", tools_differing(node_key, head, asked))
    |> put_differing(
      "limits",
      limits_differing(node_key, head_limits || %{}, asked_limits || %{})
    )
  end

  defp fields_differing(node_key, head, asked, kind, fields) do
    head_kind = (head && head[kind]) || %{}
    asked_kind = (asked && asked[kind]) || %{}

    for field <- fields,
        kept =
          Enum.filter(
            Map.get(head_kind, field, []),
            &asked?(node_key, {asked, nil}, %{kind => %{field => [&1]}})
          ),
        kept != Map.get(asked_kind, field, []),
        into: %{},
        do: {field, kept}
  end

  defp tools_differing(node_key, head, asked) do
    kept =
      Enum.filter(
        (head && head["tools"]) || [],
        &asked?(node_key, {asked, nil}, %{"tools" => [&1]})
      )

    if kept != ((asked && asked["tools"]) || []), do: kept
  end

  # The head's limits that differ from the ask, each the narrower of the
  # head's and the ask's, taken together as the commit took them when they
  # all lie inside the ask. A limit is checked field by field
  # (`Prima.Limits.new/1` holds no field to another), so one the ask does
  # not hold is above it: the ask's is the narrower, and it names nothing.
  # A rate limit bounds two things at once, so its narrower is the overlap
  # (`rate_overlap/2`), never the ask's, which may be faster or allow a
  # larger burst.
  defp limits_differing(node_key, head_limits, asked_limits) do
    differing =
      for {field, value} <- head_limits,
          value != asked_limits[field],
          into: %{},
          do: {field, value}

    within =
      if asked?(node_key, {nil, asked_limits}, %{"limits" => differing}),
        do: differing,
        else:
          for(
            {field, value} <- differing,
            narrower = narrower_limit(node_key, asked_limits, field, value),
            narrower != asked_limits[field],
            into: %{},
            do: {field, narrower}
          )

    for {field, value} <- within, into: %{} do
      case {value, asked_limits[field]} do
        {%{} = rate, %{} = asked_rate} ->
          {field, for({k, v} <- rate, v != asked_rate[k], into: %{}, do: {k, v})}

        _differs ->
          {field, value}
      end
    end
  end

  # The narrower of the head's limit and the ask's: the head's when it lies
  # inside the ask, else the ask's, or, for a rate limit, the overlap.
  defp narrower_limit(node_key, asked_limits, field, value) do
    cond do
      asked?(node_key, {nil, asked_limits}, %{"limits" => %{field => value}}) -> value
      field == "rate_limit" -> rate_overlap(value, asked_limits[field])
      true -> asked_limits[field]
    end
  end

  # A rate limit no wider than either: the smaller burst over the longer
  # window, which allows no larger a burst and no faster a rate than the
  # head or the ask. Unreadable, the ask's stands, as it would at a run.
  defp rate_overlap(%{} = head, %{} = asked) do
    head = Map.merge(asked, head)

    with requests when is_integer(requests) <- min_integer(head["requests"], asked["requests"]),
         {:ok, head_ms} <- Prima.Limits.parse_duration(head["window"]),
         {:ok, asked_ms} <- Prima.Limits.parse_duration(asked["window"]) do
      window = if head_ms >= asked_ms, do: head["window"], else: asked["window"]
      %{"requests" => requests, "window" => window}
    else
      _unreadable -> asked
    end
  end

  defp rate_overlap(_head, asked), do: asked

  defp min_integer(a, b) when is_integer(a) and is_integer(b), do: min(a, b)
  defp min_integer(_a, _b), do: nil

  # Whether a narrowing lies inside the ask, as the commit holds it
  # (`BlobBuilder.narrow/5`), against the ask alone: an empty ceiling map
  # bounds nothing, so a ceiling lowered since the head was granted never
  # drops what the head holds.
  defp asked?(node_key, {asked, asked_limits}, subset),
    do: match?({:ok, _, _, _}, BlobBuilder.narrow(node_key, asked, asked_limits, subset, %{}))

  defp put_differing(record, _kind, nil), do: record
  defp put_differing(record, _kind, empty) when empty == %{}, do: record
  defp put_differing(record, kind, value), do: Map.put(record, kind, value)

  # The ask a head is held against, built once for what a plan says of the
  # head: none for a first grant, which holds nothing against it.
  defp held_ask(_ctx, :none, _source_ref, _closure), do: {:ok, nil}
  defp held_ask(ctx, {:ok, _head, _id}, source_ref, closure), do: ask(ctx, source_ref, closure)

  @doc false
  # The ask of `source_ref`'s closure as it resolves now, built as a commit
  # builds it with nothing narrowed (`BlobBuilder.build/5`,
  # `BlobBuilder.encode/1`), as JSON: what a head's narrowing and the shape
  # diff (`Sanctum.Consent.ShapeDiff`) are read against. `{:ok, nil}` for a
  # closure that does not resolve, which has no ask to hold a head against;
  # a closure node whose stored manifest does not decode is that damage,
  # `{:error, {:corrupt, {:manifest, node_key}}}`, never an ask of none.
  @spec asked_blob(Context.t(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def asked_blob(%Context{} = ctx, source_ref) do
    with {:ok, component} <- fetch_component(ctx, source_ref) do
      case resolve_closure(ctx, component) do
        {:ok, {graph, rows}} ->
          ask(ctx, source_ref, {{:ok, graph}, rows})

        {:error, {:corrupt, {:manifest, _node_key}} = damage} ->
          {:error, damage}

        {:error, outage} when Components.is_outage(outage) ->
          {:error, {:unavailable, "The Compendium"}}

        {:error, _unresolved} ->
          {:ok, nil}
      end
    end
  end

  defp ask(_ctx, _source_ref, {{:unresolved, _}, _rows}), do: {:ok, nil}

  defp ask(ctx, source_ref, {{:ok, graph}, rows}) do
    with {:ok, nodes} <-
           BlobBuilder.build(ctx, graph, source_ref, fn _, _, _ -> nil end, rows: rows),
         do: BlobBuilder.encode(nodes)
  end

  # What the head's grant narrows of the ask as it stands
  # (`head_narrowing/4`): the narrowing a re-grant opens on. A first
  # grant keeps none, nor does a closure that does not resolve, which has
  # no ask to hold the head against and offers nothing to commit.
  defp held_narrowing(:none, _source_ref, _asked), do: {:ok, %{}}

  # With no ask to hold it against, the head is still read as every head's
  # bytes are: one that fails its digest or does not parse is the damaged
  # profile it is, whatever the closure.
  defp held_narrowing({:ok, head, profile_id}, _source_ref, nil) do
    case Sanctum.Consent.Loader.head_blob(head) do
      {:ok, _blob} -> {:ok, %{}}
      {:error, _damaged} -> {:error, {:corrupt, {:profile, profile_id}}}
    end
  end

  defp held_narrowing({:ok, head, profile_id}, source_ref, asked),
    do: head_narrowing(profile_id, head, source_ref, asked)

  # Each tool server the head grants, as its grant recorded it: what a
  # card compares the server asked for again with. A head that does not
  # read was refused by `held_narrowing/3`.
  defp head_tool_servers(servers) do
    for server <- servers,
        do: %{name: server.server_name, digest: server.server_digest, record: server.record}
  end

  # The head's invoke mode, and a component's tool servers as the caller
  # chose them, each the athanor can still grant: an agent source's are
  # its tools' own (`declared_tool_servers/2`), derived again by every
  # walk.
  defp head_decisions(:none, _chosen), do: %{}

  defp head_decisions({:ok, head, _profile_id}, chosen) do
    held = %{"invoke_mode" => Atom.to_string(head.invoke_mode)}

    case chosen do
      nil ->
        held

      {kept, _gone} ->
        servers =
          for server <- kept,
              do: %{"server_name" => server.server_name, "tool_patterns" => server.tool_patterns}

        Map.put(held, "tool_servers", servers)
    end
  end

  defp head_tool_servers_gone({_kept, gone}), do: Enum.map(gone, & &1.server_name)
  defp head_tool_servers_gone(nil), do: []

  # A component's head servers, split into those the athanor can still
  # grant and those it cannot, by the read a commit verifies a server by
  # (`held_server_digest/2`): gone when the athanor holds no such row or
  # its configuration no longer digests; a read that failed refuses the
  # plan, never reads as gone. Nil for an agent source, whose servers no
  # caller chooses.
  defp chosen_servers(ctx, servers, {source_ref, manifest}) do
    case declared_tool_servers(source_ref, manifest) do
      nil -> split_servers(ctx, servers, {[], []})
      _declared -> {:ok, nil}
    end
  end

  defp split_servers(_ctx, [], {kept, gone}), do: {:ok, {Enum.reverse(kept), Enum.reverse(gone)}}

  defp split_servers(ctx, [server | rest], {kept, gone}) do
    case held_server_digest(ctx, server.server_name) do
      {:ok, _digest} ->
        split_servers(ctx, rest, {[server | kept], gone})

      {:error, absent} when absent in [:not_found, :undigestable] ->
        split_servers(ctx, rest, {kept, [server | gone]})

      {:error, outage} when outage in @outages ->
        {:error, {:unavailable, "Tool servers"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # The digest of the tool server `name` as the athanor holds it now,
  # read by the actor's own row read: what a plan holds a head's server
  # against and a commit verifies the server it pins by
  # (`Sanctum.Consent.Commit`). `{:error, :not_found}` when the athanor
  # holds no such row, `{:error, :undigestable}` when its configuration
  # does not digest, and a read that failed is its own error.
  @spec held_server_digest(Context.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def held_server_digest(ctx, name) do
    with {:ok, row} <- Arca.McpServerStorage.get(Context.actor(ctx), name) do
      case Sanctum.ToolServerDigest.from_server(row) do
        {:ok, digest} -> {:ok, digest}
        {:error, _invalid} -> {:error, :undigestable}
      end
    end
  end

  defp head_servers(:none, _source_ref), do: []

  defp head_servers({:ok, head, _profile_id}, source_ref) do
    with {:ok, blob} <- Sanctum.Consent.Loader.head_blob(head),
         {:ok, %{tool_servers: servers}} <- Prima.Authority.Blob.ingress(blob, source_ref) do
      servers
    else
      _none -> []
    end
  end

  # A head row as a re-grant reopens it: its key, what it binds (the
  # athanor's entry, the share or the lending profile's label, never
  # material), its lifetime and whether a root
  # consumed it, and, as the commit reads the row (`Commit.head_place/2`),
  # which of these it binds (`source`), where it sits and the need it was
  # bound for. A row whose key or binding cannot be read is placed nowhere.
  defp head_binding(ref, held, reads) do
    %{
      binding_key: ref.binding_key,
      lifetime: %{kind: ref.lifetime_kind, until: until_of(ref.expires_at)},
      consumed: is_binary(ref.consumed_by_root)
    }
    |> Prima.MapUtil.put_present(:fields, if(is_nil(ref.via_label), do: held[ref.binding_key]))
    |> Prima.MapUtil.put_present(:entry_id, ref.vault_entry_id)
    |> Prima.MapUtil.put_present(:share_id, ref.share_id)
    |> Prima.MapUtil.put_present(:label, ref.via_label)
    |> Map.merge(placed(reads, ref))
  end

  defp placed(reads, ref) do
    case Sanctum.Consent.Commit.head_place(reads, ref) do
      {:ok, %{identity: {source, _id}} = place} ->
        %{source: Atom.to_string(source), node: place.node, edge: place.edge}
        |> Prima.MapUtil.put_present(:dep, place.dep)
        |> Prima.MapUtil.put_present(:connection, place.name)
        |> Prima.MapUtil.put_present(:need, place.need)

      {:error, _unrepresentable} ->
        %{}
    end
  end

  # The instant as it was decided: a whole second is spelled without the
  # store's microseconds, so it reads as the RFC 3339 the decision sent.
  defp until_of(%DateTime{microsecond: {0, _precision}} = at),
    do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp until_of(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp until_of(_none), do: nil

  # The activation closure's graph and the rows it resolved, or what keeps
  # it from resolving: the reason's tag and the ref the resolution names
  # as missing, if any. A store that could not answer while the closure
  # is walked refuses as the components unavailable: read as unresolved,
  # the walk would say to install components that exist.
  defp closure(ctx, component) do
    case resolve_closure(ctx, component) do
      {:ok, {graph, rows}} ->
        {:ok, {{:ok, graph}, rows}}

      {:error, outage} when Components.is_outage(outage) ->
        {:error, {:unavailable, "The Compendium"}}

      {:error, reason} ->
        {:ok, {{:unresolved, unresolved_reason(reason)}, %{}}}
    end
  end

  defp resolve_closure(ctx, component) do
    with {:ok, %{graph: graph}} <- Components.resolve(ctx, component),
         {:ok, rows} <- closure_rows(ctx, component, graph),
         do: {:ok, {graph, rows}}
  end

  @doc false
  # The rows the closure resolved, by node key: the walk
  # `Compendium.Activation` makes from the source (a dependency its
  # dependent's manifest pins at that version, any other at its latest),
  # each held to the release digest the closure's graph records, so a
  # consent reads every dependency's manifest at the release that runs. A
  # row the graph does not record at that digest is
  # `{:error, {:activation_moved, node_key}}`: the closure moved under the
  # read, and the plan or the commit is asked again. A dependency whose
  # stored manifest does not decode, the source's among them, is
  # `{:error, {:corrupt, {:manifest, node_key}}}`: read as declaring
  # nothing, its needs would drop out of the grant and the plan, and a
  # grant would be made without its key.
  @spec closure_rows(Context.t(), map(), %{String.t() => String.t()}) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def closure_rows(%Context{} = ctx, source_row, graph) when is_map(graph),
    do: walk_rows(ctx, source_row, graph, %{})

  defp walk_rows(ctx, row, graph, rows) do
    key = Prima.ComponentRow.node_key(row)

    cond do
      Map.has_key?(rows, key) ->
        {:ok, rows}

      Map.get(graph, key) != Map.get(row, :release_digest) ->
        {:error, {:activation_moved, key}}

      true ->
        with {:ok, manifest} <- manifest(row, key),
             do: walk_dependencies(ctx, row, key, manifest, graph, rows)
    end
  end

  defp walk_dependencies(ctx, row, key, manifest, graph, rows) do
    manifest
    |> Prima.Manifest.Dependencies.from_manifest()
    |> case do
      {:ok, deps} -> deps
      {:error, _} -> []
    end
    |> Enum.reduce_while({:ok, Map.put(rows, key, row)}, fn dep, {:ok, rows} ->
      # As the activation walks: an optional dependency whose release is
      # not installed is skipped, whether or not another path reaches
      # its node at another release; any other that does not read
      # leaves the closure incomplete.
      with {:ok, dep_row} <- dependency_row(ctx, dep) do
        case walk_rows(ctx, dep_row, graph, rows) do
          {:ok, rows} -> {:cont, {:ok, rows}}
          {:error, _} = refused -> {:halt, refused}
        end
      else
        {:error, :not_found} when dep.optional == true ->
          {:cont, {:ok, rows}}

        {:error, :not_found} ->
          dep_key = Prima.ComponentRef.build(dep.dep_type, dep.dep_namespace, dep.dep_name)
          {:halt, {:error, {:incomplete, {:unresolvable_dependency, dep_key}}}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
  end

  defp dependency_row(ctx, %{dep_version: version} = dep) when is_binary(version),
    do: Components.get_component(ctx, dep.dep_name, version, dep.dep_namespace, dep.dep_type)

  defp dependency_row(ctx, dep),
    do: Components.get_latest(ctx, dep.dep_name, dep.dep_namespace, dep.dep_type)

  defp unresolved_reason({:activation_moved, key}),
    do: %{reason: "activation_moved", missing: key}

  defp unresolved_reason({:corrupt, {:manifest, key}}) when is_binary(key),
    do: %{reason: "corrupt_manifest", missing: key}

  defp unresolved_reason({:incomplete, {tag, missing}}) when is_atom(tag) and is_binary(missing),
    do: %{reason: Atom.to_string(tag), missing: missing}

  defp unresolved_reason({:incomplete, tag}) when is_atom(tag),
    do: %{reason: Atom.to_string(tag), missing: nil}

  defp unresolved_reason({tag, _detail}) when is_atom(tag),
    do: %{reason: Atom.to_string(tag), missing: nil}

  defp unresolved_reason(tag) when is_atom(tag), do: %{reason: Atom.to_string(tag), missing: nil}
  defp unresolved_reason(_reason), do: %{reason: "unresolvable", missing: nil}

  defp unresolved({:ok, _graph}), do: nil
  defp unresolved({:unresolved, unresolved}), do: unresolved

  # The ask of every node of the closure, each row held to its shape, each
  # once. A closure that cannot be resolved has no ask to show: the
  # source's own rows would read as the whole of it.
  defp ask_rows({:unresolved, _unresolved}, _closure_rows), do: {:ok, []}

  defp ask_rows({:ok, _graph}, closure_rows) do
    with {:ok, rows} <- BlobBuilder.ask_rows(closure_rows) do
      rows = BlobBuilder.order_rows(rows)

      case BlobBuilder.check_rows(rows) do
        {:ok, _checked} -> {:ok, rows}
        {:error, reason} -> {:error, {:preview_unrepresentable, reason}}
      end
    end
  end

  # What each reagent of the closure says it asks before doing, the
  # source's own first, then each dependency's by node.
  defp declared_asks({:unresolved, _unresolved}, _source, _closure_rows), do: {:ok, []}

  defp declared_asks({:ok, _graph}, source, closure_rows) do
    source_key = Prima.ComponentRow.node_key(source)
    keys = [source_key | closure_rows |> Map.keys() |> List.delete(source_key) |> Enum.sort()]

    # Each node's list is collected, newest first, and joined once.
    keys
    |> Enum.reduce_while({:ok, []}, fn key, {:ok, acc} ->
      case node_manifest(closure_rows, key) do
        {:ok, manifest} ->
          asks = Enum.map(Prima.Manifest.Asks.from_manifest(manifest), &Map.put(&1, :node, key))
          {:cont, {:ok, [asks | acc]}}

        {:error, :not_in_closure} ->
          {:cont, {:ok, acc}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
    |> case do
      {:ok, lists} -> {:ok, lists |> Enum.reverse() |> Enum.concat()}
      refused -> refused
    end
  end

  # The closure's dependency edges whose target declares a credential
  # need, each with the owner profiles of that target that bind one —
  # what a selection may name — and each need with its own choice, or
  # the configuration the calling node provides for it. Beside them, what
  # each node's `provides` cannot provide. A closure that cannot be
  # resolved offers none; the commit refuses a selection it cannot place
  # anyway. A lender that cannot be read refuses the whole (`plan/2`).
  defp dependency_needs(_ctx, _sources, {:unresolved, _unresolved}, _rows), do: {:ok, {[], []}}

  defp dependency_needs(ctx, sources, {:ok, graph}, rows) do
    with {:ok, edges} <- dependency_edges(graph, rows) do
      Enum.reduce_while(edges, {:ok, {[], []}}, fn {from, manifest, dep}, {:ok, {all, notes}} ->
        case dependency_rows(ctx, sources, {from, manifest, rows}, dep) do
          {:ok, {dep_rows, dep_notes}} -> {:cont, {:ok, {all ++ dep_rows, notes ++ dep_notes}}}
          {:error, _} = refused -> {:halt, refused}
        end
      end)
    end
  end

  # Each closure node's edges to its dependencies, with the node's
  # manifest; a node outside the rows has none, and one whose manifest
  # does not decode refuses.
  defp dependency_edges(graph, rows) do
    graph
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn from, {:ok, acc} ->
      case node_manifest(rows, from) do
        {:ok, manifest} ->
          edges = manifest |> BlobBuilder.dep_edges(graph, from) |> Enum.sort()
          {:cont, {:ok, acc ++ Enum.map(edges, &{from, manifest, &1})}}

        {:error, :not_in_closure} ->
          {:cont, {:ok, acc}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
  end

  # What a `provides` entry cannot provide, and a dependency it would fill
  # twice, said once each.
  defp provided_notes(from, dep, %{covered: covered, unprovidable: unprovidable}) do
    twice =
      case covered do
        [_, _ | _] ->
          [
            "#{from} provides #{Enum.map_join(covered, " and ", &elem(&1, 0))} for #{dep}, " <>
              "which takes one credential on its edge; it cannot be granted until one is dropped"
          ]

        _one_or_none ->
          []
      end

    twice ++
      Enum.map(unprovidable, fn
        {need, :undeclared} ->
          "#{from} provides #{need} for #{dep}, which declares no such need; it provides nothing"

        {need, :no_attach} ->
          "#{from} provides #{need} for #{dep}, whose need declares no attach rule; it " <>
            "provides nothing, and the need takes an entry"
      end)
  end

  # A closure node's manifest at the release the closure resolved.
  defp node_manifest(rows, node_key) do
    case Map.fetch(rows, node_key) do
      {:ok, row} -> manifest(row, node_key)
      :error -> {:error, :not_in_closure}
    end
  end

  defp dependency_rows(ctx, sources, {from, from_manifest, rows}, dep) do
    with {:ok, row} <- Map.fetch(rows, dep),
         {:ok, dep_manifest} <- manifest(row, dep),
         {:ok, _caps} <- ShapeDerivation.declared_caps(dep_manifest, dep),
         needs = Prima.Manifest.Needs.from_manifest(dep_manifest) do
      provided = BlobBuilder.provided(from_manifest, dep, dep_manifest)
      notes = provided_notes(from, dep, provided)
      covered = Map.new(provided.covered)
      newer = fn -> newer_shipped(ctx, row) end

      case Enum.filter(needs || [], &credential?/1) do
        [] ->
          {:ok, {[], notes}}

        credential_needs ->
          with {:ok, lenders} <- lender_candidates(ctx, dep) do
            {:ok,
             {[
                %{
                  from: from,
                  dep: dep,
                  needs:
                    Enum.map(credential_needs, fn need ->
                      %{
                        need: need.name,
                        type: "#{need.kind}:#{need.qualifier}",
                        reason: need.reason,
                        required: need.required,
                        fields: need.fields
                      }
                      |> Map.merge(prefill(need))
                      |> Map.merge(dependency_choice(sources, need, covered))
                      |> put_newer_shipped(need, newer)
                    end),
                  candidates: lenders
                }
              ], notes}}
          end
      end
    else
      {:error, {:corrupt, _damage}} = refused -> refused
      _ -> {:ok, {[], []}}
    end
  end

  # A need the calling node provides configuration for shows where it
  # goes and asks for nothing; any other takes its choice.
  defp dependency_choice(sources, need, covered) do
    case Map.fetch(covered, need.name) do
      {:ok, %{"provided" => provided}} ->
        %{
          candidates: [],
          suggested: nil,
          choice_required: false,
          source: "provided",
          destination: provided["destination"]
        }

      :error ->
        choice_row(sources, need)
    end
  end

  # The dependency's active owner profiles whose head binds a usable entry
  # on its ingress; provided configuration is no entry to lend.
  defp lender_candidates(ctx, dep) do
    actor = Context.actor(ctx)

    with {:ok, entries} <- lender_profiles(actor, dep),
         do: lenders(ctx, actor, dep, entries)
  end

  @doc false
  # The profiles of a dependency `dep` that may lend it a key, as the plan
  # and the commit read them (`Sanctum.Consent.Commit`), and as the loader
  # reads a selection's lender: a row whose kind or status does not decode
  # may be an active owner profile, so it refuses `{:lender_corrupt, dep,
  # id}` rather than being skipped, and a store that cannot answer is
  # `{:lender_unavailable, dep}`, never a dependency with no lender. Either
  # would offer or grant over profiles that exist as if none lent a key.
  @spec lender_profiles(Prima.Actor.t(), String.t()) ::
          {:ok, [Prima.Authority.RootSelect.profile_summary()]}
          | {:error,
             {:lender_corrupt, String.t(), String.t()} | {:lender_unavailable, String.t()}}
  def lender_profiles(%Prima.Actor{} = actor, dep) when is_binary(dep) do
    case Arca.ConsentStorage.profile_entries(actor, dep) do
      {:ok, entries} ->
        case Enum.find(entries, &(&1.status == :corrupt)) do
          %{id: id} -> {:error, {:lender_corrupt, dep, id}}
          nil -> {:ok, entries}
        end

      {:error, _unanswered} ->
        {:error, {:lender_unavailable, dep}}
    end
  end

  # Each active owner profile's lending, in profile order, or the first
  # lender that cannot be read or is damaged.
  defp lenders(ctx, actor, dep, entries) do
    entries
    |> Enum.filter(&match?(%{kind: :owner, status: :active}, &1))
    |> Enum.reduce_while({:ok, []}, fn profile, {:ok, lent} ->
      with {:ok, head} <- lender_head(actor, dep, profile),
           {:ok, lends} <- lending(ctx, dep, profile, head) do
        {:cont, {:ok, lent ++ lends}}
      else
        :absent -> {:cont, {:ok, lent}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
  end

  # A lender's head as the loader reads it (`fetch_head/2`): absent lends
  # nothing, one stored outside the closed vocabulary is damaged, and any
  # other refusal is a store that could not answer.
  defp lender_head(actor, dep, profile) do
    case Arca.ConsentStorage.head_consent(actor, profile.id) do
      {:ok, head} -> {:ok, head}
      {:error, absent} when absent in [:not_found, :no_head] -> :absent
      {:error, {:invalid_stored_value, _}} -> {:error, {:lender_corrupt, dep, profile.id}}
      {:error, _unanswered} -> {:error, {:lender_unavailable, dep}}
    end
  end

  # What a lender's head lends on the dependency's ingress: the entry its
  # binding names, when this person may use it, or nothing. A head whose
  # policy fails its digest or does not parse is damaged, read as a
  # selection reads its lender (`Sanctum.Consent.Loader.head_blob/1`), and
  # a lent entry its reader could not read is a lender that cannot be
  # read: either refuses the plan, which would otherwise offer no lender,
  # or a damaged one, over one that exists. Nothing is lent only by a head
  # that binds no entry on the ingress, or whose entry its reader answers
  # is missing, not usable or not this person's.
  defp lending(ctx, dep, profile, head) do
    case Sanctum.Consent.Loader.head_blob(head) do
      {:ok, blob} -> ingress_lending(ctx, dep, profile, blob)
      {:error, _damaged} -> {:error, {:lender_corrupt, dep, profile.id}}
    end
  end

  defp ingress_lending(ctx, dep, profile, blob) do
    with {:ok, %{vault: %{entry_id: _} = vault}} <- Prima.Authority.Blob.ingress(blob, dep) do
      case lent_entry(ctx, vault) do
        {:ok, lent} ->
          {:ok,
           [
             %{
               profile_id: profile.id,
               label: profile.label,
               source: lent.source,
               entry_id: lent.id,
               entry_name: lent.name,
               fields: vault.projection.fields,
               scopes: vault.projection.scopes
             }
           ]}

        :absent ->
          {:ok, []}

        :unread ->
          {:error, {:lender_unavailable, dep}}
      end
    else
      _no_entry_on_ingress -> {:ok, []}
    end
  end

  # The entry a lender's binding names, usable by this person at the
  # digest the lender bound: the athanor's own, or a share as the person
  # is offered it (`Sanctum.Shares.binding/2`), its source at the digest
  # the lender bound. `:absent` is the reader's own answer about the entry
  # (a moved binding among them), `:unread` any other refusal.
  defp lent_entry(ctx, %{scope: "share", entry_id: id, binding_digest: digest}) do
    case Sanctum.Shares.binding(ctx, id) do
      {:ok, %{binding_digest: ^digest} = view} ->
        {:ok, %{source: "share", id: view.id, name: shared_name(view.owner)}}

      {:ok, _moved} ->
        :absent

      {:error, reason} ->
        if share_answer?(reason), do: :absent, else: :unread
    end
  end

  defp lent_entry(ctx, %{entry_id: id, binding_digest: digest}) do
    case Sanctum.VaultReader.usable(ctx.athanor_id, id, digest) do
      {:ok, entry} -> {:ok, %{source: "own", id: entry.id, name: entry.name}}
      {:error, reason} -> if own_entry_answer?(reason), do: :absent, else: :unread
    end
  end

  # `Sanctum.VaultReader.usable/3`'s answers about the entry itself: not
  # held, not active, or no longer at the digest bound.
  defp own_entry_answer?(:not_found), do: true
  defp own_entry_answer?({:entry_unavailable, _name, _status}), do: true
  defp own_entry_answer?({:binding_mismatch, _name}), do: true
  defp own_entry_answer?(_unread), do: false

  # `Sanctum.Shares.binding/2`'s answers about the share, its owner, its
  # source and the person; a damaged source and a store that could not
  # answer are reads that failed.
  defp share_answer?(reason)
       when reason in [:not_offered, :owner_not_standing, :denied, :anonymous_denied],
       do: true

  defp share_answer?({:entry_unavailable, _status}), do: true
  defp share_answer?(_unread), do: false

  defp mint_token(ctx, shape_digest, profile_id, expected_revision) do
    bindings =
      %{
        kind: :plan,
        commit_digest: shape_digest,
        actor: ctx.user_id,
        athanor_id: ctx.athanor_id,
        expected_revision: expected_revision
      }
      |> Prima.MapUtil.put_present(:profile_id, profile_id)

    Proof.mint(bindings, ttl_ms: @plan_ttl_ms)
  end
end
