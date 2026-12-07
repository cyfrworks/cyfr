# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Consent do
  @moduledoc """
  Consent: the act by which an operator grants a source the authority it
  runs under, and the vocabulary that act is expressed in.

  This module holds the **contract** — the protocol shape, the error
  payloads, and the types every participant agrees on. The verbs live
  beside it, `plan` in `Sanctum.Consent.Plan` and `preview`, `commit` and
  `grant` in `Sanctum.Consent.Commit`, and rest on these:

  | Module | Role |
  |---|---|
  | `Sanctum.Consent.ShapeDigest` | what the operator was shown, before any choice |
  | `Sanctum.Consent.CommitDigest` | the shape plus every decision made on it |
  | `Sanctum.Consent.Proof` | single-use authorization bound to one commit |
  | `Sanctum.Consent.Authz` | who may consent at all, and whether a sensitive change is confirmed |

  ## Reading consent from above

  Consent rows are security rows, read only inside Sanctum: Arca's
  consent stores are Sanctum's alone. A domain or a surface reads consent
  state through Sanctum's exported entries, among them `profiles/2`,
  `head_consent/2` and `row_binding/3` here, `Sanctum.Consent.Accounts`
  and `Sanctum.Consent.Loader`, each scoped by the tenant of the caller's
  context.

  ## The protocol

  Three steps, because the authorization must bind the *exact* thing the
  operator saw — not a plan that could still change underneath it:

      plan     {ref, label?, kind?}
               → plan token, shape digest, expected revision, candidates,
                 defaults, the ask as preview rows

      preview  {decisions}
               → the structured preview (rows, the head's bindings it
                 removes, commit digest) and the proof

      commit   {decisions, plan_token, proof, commit_digest,
                expected_consent_revision}
               → authorize the caller, recompute the live shape, check
                 the expected revision, consume the plan token, check the
                 presented commit digest against the recomputed one,
                 consume the proof bound to it, then in one transaction
                 insert the revision, write its rows, re-verify vault binding liveness and compare-and-set
                 the head

  Beside the three steps, `grant` (`profile.grant`) writes a revision of
  an existing owner profile whose shape has not moved, binding an entry
  to a need, with no plan, preview or proof: it re-issues the head's
  scope, invoke mode and narrowing under the same revision
  compare-and-set (`Sanctum.Consent.Commit.grant/2`).

  `preview` exists so a proof can bind the exact commit digest that was
  rendered. Without it, a choice made after approval — a different vault
  entry, a widened projection — would be covered by an authorization the
  operator never gave.

  Decisions may narrow the ask (`subset`, per consent-graph node and
  resource kind); the commit digest binds the narrowing
  (`Sanctum.Consent.Commit`).

  A grant says what a source may reach and use, never who may start
  it: every run of the person's, from a screen, a key, a schedule or a
  webhook, stands on the person's grant, and records how it started
  (`Prima.Origin`) for the record alone.

  ## Errors

  These cross the MCP boundary, the console, the PWA and the CLI, and the
  first three the WIT boundary too, so their payloads are normative rather
  than incidental.

      setup_required         {profile_id, node_ref, need, reason}
      consent_required       {cause, ref}
      consent_conflict       {expected_revision, actual_revision, cause}
      confirmation_required  {id, operation, expires_at}

  `consent_required`'s `cause` says why the run has no grant to stand on,
  and `ref` names the source: `no_grant` when nobody granted it,
  `revoked` when its grant was revoked, and `shape_moved` when the release
  asks for something the head did not grant. Only `shape_moved` carries
  the head's `profile_id` and `current_revision`, and `shape_diff`, what
  changed since the head, one entry per capability of each node of the
  closure, each naming its `node` and whether the head never held it
  (`new`) or the ask no longer names it (`dropped`)
  (`Sanctum.Consent.ShapeDiff`).

  `consent_conflict`'s cause distinguishes a stale plan from a digest that
  changed under the operator from a genuine race — different remedies:
  re-plan, re-preview, or retry. `confirmation_required` is no denial: the
  change stands and waits for a fresh confirmation of the pending
  confirmation `id` names.
  """

  @type scope :: :versionless | :pinned
  @type invoke_mode :: :open_inert | :edge_only
  @type profile_kind :: :owner | :public

  @typedoc """
  How a consent revision was granted. `:bootstrap` marks machine-minted
  revisions — connections bind through the walk, so these carry no entry
  of the athanor's, and the one binding one may carry is the platform
  administrator's share to everyone that a newly provisioned athanor's
  person binds at first sign-in (`Sanctum.Consent.Bootstrap`); no human
  granted them. Recording them as
  `:interactive` would render a false audit line ("you, interactive")
  into every enforcement display forever.
  """
  @type granted_via :: :interactive | :scoped_key | :bootstrap

  @type conflict_cause :: :stale_plan | :digest_changed | :race

  @type setup_required :: %{
          profile_id: String.t(),
          node_ref: String.t(),
          need: String.t(),
          reason: atom()
        }

  @type consent_required :: %{
          optional(:profile_id) => String.t(),
          optional(:current_revision) => non_neg_integer(),
          optional(:shape_diff) => [Sanctum.Consent.ShapeDiff.entry()],
          cause: :no_grant | :revoked | :shape_moved,
          ref: String.t()
        }

  @type consent_conflict :: %{
          expected_revision: non_neg_integer(),
          actual_revision: non_neg_integer(),
          cause: conflict_cause()
        }

  @type confirmation_required :: %{
          id: String.t(),
          operation: String.t(),
          expires_at: DateTime.t()
        }

  @typedoc """
  What `preview` answers: a `Prima.ConsentPreview` document, its fields
  beside the envelope a commit presents.

    * `v`, `rows`, `commit_digest`, `removed` — the document: its
      version, its typed rows each in the row's JSON form
      (`Prima.ConsentPreview.Row`), the commit digest binding them, and the
      bindings of the profile's head the revision would remove, each in
      its JSON form (`Prima.ConsentPreview`'s "Removed bindings"), empty
      when it removes none. `Prima.ConsentPreview.decode/1` reads these
      four back.
    * `proof` and `expected_consent_revision` — what the commit presents
      with the digest.
  """
  @type preview :: %{
          v: pos_integer(),
          rows: [%{required(String.t()) => term()}],
          commit_digest: String.t(),
          removed: [Prima.ConsentPreview.removed()],
          proof: String.t(),
          expected_consent_revision: non_neg_integer()
        }

  @type error ::
          {:setup_required, setup_required()}
          | {:consent_required, consent_required()}
          | {:consent_conflict, consent_conflict()}
          | {:confirmation_required, confirmation_required()}

  @typedoc """
  One candidate profile of a source: decoded, or — when its stored kind or
  status is outside the closed vocabulary — only its id and `:corrupt`.
  """
  @type profile_entry ::
          Prima.Authority.RootSelect.profile_summary()
          | %{required(:id) => String.t(), required(:status) => :corrupt}

  @doc """
  The non-revoked profiles of a name-level `source_ref` in the caller's
  athanor. A row that cannot be decoded is present as
  `%{id: id, status: :corrupt}`, never dropped: a caller that needs the
  decoded profile treats it as unavailable for that profile.

  `{:error, :unavailable}` is a store that could not answer, never an
  empty list; `{:error, :no_athanor}` is a context with no tenant.
  """
  @spec profiles(Sanctum.Context.t(), String.t()) ::
          {:ok, [profile_entry()]} | {:error, :unavailable | :no_athanor}
  def profiles(%Sanctum.Context{} = ctx, source_ref) when is_binary(source_ref) do
    case Arca.ConsentStorage.profile_entries(Sanctum.Context.actor(ctx), source_ref) do
      {:ok, entries} -> {:ok, entries}
      {:error, :no_athanor} -> {:error, :no_athanor}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  @doc """
  Whether `consent`, the head of `profile`, stands for the installed
  release a run would start, decided as a run's load decides it
  (`Sanctum.Consent.Loader.evaluate_head/4`, whose options it takes):
  `:ok`, or the refusal the run would meet. A reader that answers whether
  an entry is ready asks this, so it never says ready where a run is
  refused.
  """
  @spec head_stands(Sanctum.Context.t(), map(), map(), keyword()) ::
          :ok | {:error, Sanctum.Consent.Loader.load_error()}
  def head_stands(%Sanctum.Context{} = ctx, profile, consent, opts)
      when is_map(profile) and is_map(consent),
      do: Sanctum.Consent.Loader.evaluate_head(ctx, profile, consent, opts)

  @doc """
  Why the name-level `source_ref` has no profile a run could stand on,
  once `profiles/2` lists none, as a person is told it: `:revoked` when no
  grant of it stands and the grant of it that ended last was revoked by
  its person (`Arca.ConsentStorage.absence_cause/2`); `:no_grant` when one
  stands (several owner profiles are an ambiguity, never told as
  revoked), when the last to end was taken by a removal, or when nobody
  ever granted it. It tells the present absence alone: whether CYFR may
  grant a default again, which an old revocation of its person's refuses
  whatever followed, is the walk's (`Sanctum.Consent.Bootstrap`, over
  `Arca.ConsentStorage.revoked_by_person?/2`). Narrowed to
  `{:profile, id}`, a grant a run pinned, it is that profile's cause
  alone: `:revoked` only when its person revoked that very profile,
  `:no_grant` when a removal took it or it stands. A store that could not
  answer is `{:error, :unavailable}`, never a cause.
  """
  @spec ungranted(Sanctum.Context.t(), String.t() | {:profile, String.t()}) ::
          {:ok, :no_grant | :revoked} | {:error, :unavailable | :no_athanor}
  def ungranted(%Sanctum.Context{} = ctx, source_ref) when is_binary(source_ref) do
    case Arca.ConsentStorage.absence_cause(Sanctum.Context.actor(ctx), source_ref) do
      {:ok, :person} -> {:ok, :revoked}
      {:ok, _standing_removed_or_never} -> {:ok, :no_grant}
      {:error, :no_athanor} -> {:error, :no_athanor}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  def ungranted(%Sanctum.Context{} = ctx, {:profile, profile_id}) when is_binary(profile_id) do
    case Arca.ProfileStorage.get(Sanctum.Context.actor(ctx), profile_id) do
      {:ok, %{status: "revoked", revoked_by: "person"}} -> {:ok, :revoked}
      {:ok, _standing_or_removed} -> {:ok, :no_grant}
      {:error, :not_found} -> {:ok, :no_grant}
      {:error, :no_athanor} -> {:error, :no_athanor}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  The head consent revision of a profile in the caller's athanor, decoded
  with its vault references (`t:Arca.ConsentStorage.consent/0`).

  A profile with no head, or no such profile, is `:not_found`; a stored
  value outside the closed vocabulary is `:corrupt`; a store that could
  not answer is `:unavailable`.
  """
  @spec head_consent(Sanctum.Context.t(), String.t()) ::
          {:ok, Arca.ConsentStorage.consent()}
          | {:error, :not_found | :unavailable | :corrupt | :no_athanor}
  def head_consent(%Sanctum.Context{} = ctx, profile_id) when is_binary(profile_id) do
    case Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id) do
      {:ok, consent} -> {:ok, consent}
      {:error, :no_athanor} -> {:error, :no_athanor}
      {:error, absent} when absent in [:not_found, :no_head] -> {:error, :not_found}
      {:error, {:invalid_stored_value, _field}} -> {:error, :corrupt}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  @doc """
  The grant the installed tincture version `reference` (pinned to its
  version) opens under: its one active owner profile's head, held to that
  version by the decision a run is held to, so a version that reads more
  than the consent's shape asks again (`Sanctum.Consent.TinctureGrant`).
  `{:error, :ungranted}` while the person has to consent, a tincture with
  no grant at all among them; `{:error, :unavailable}` when it could not
  be read; `{:error, {:refused, reason}}` for damage no consent repairs.
  """
  @spec tincture_grant(Sanctum.Context.t(), String.t()) ::
          {:ok, Sanctum.Consent.TinctureGrant.t()}
          | {:error, Sanctum.Consent.TinctureGrant.refusal()}
  defdelegate tincture_grant(ctx, reference), to: Sanctum.Consent.TinctureGrant, as: :fetch

  @doc """
  Whether vault row `ref` of profile `profile_id`'s head revision `consent`
  (from `head_consent/2`) is live now, as a run's attach reads its
  lifetime (`Sanctum.Attach.lifetime/3`), without using it. The row is
  resolved as a run resolves it (`row_binding/3`), so a borrowed key is
  read with its lender's profile, head and row as well as the borrower's:
  an `until` binding past its time, or a `once` binding a run has used, on
  either side, is `:grant_expired`, and a selection that resolves to no
  lender is too. For a reader that asks whether a grant still stands,
  never for an attach.
  """
  @spec binding_live(Sanctum.Context.t(), String.t(), map(), map()) ::
          :ok | {:error, :grant_expired | :unavailable}
  def binding_live(%Sanctum.Context{} = ctx, profile_id, consent, %{binding_key: key} = ref)
      when is_binary(profile_id) and is_map(consent) and is_binary(key) do
    use = %{profile_id: profile_id, consent_id: consent.id}

    case row_binding(ctx, consent, ref) do
      {:selection, _label, {:ok, %{} = resource}} -> Sanctum.Attach.live(ctx, resource, use)
      {:selection, _label, {:error, _unresolved}} -> {:error, :grant_expired}
      _own_row -> Sanctum.Attach.live(ctx, %{binding_key: key}, use)
    end
  end

  @doc """
  What one vault row of the head revision `consent` (from
  `head_consent/2`) binds now, read by its tag: the athanor's own entry, a
  selection of another profile's key resolved as a run resolves it, a
  share read live as the context's person
  is offered it and held to the row's digest, or a row naming none
  (`Sanctum.Consent.Loader.row_binding/3`). Nothing is raised.
  """
  @spec row_binding(Sanctum.Context.t(), map(), map()) ::
          {:entry, String.t(), String.t()}
          | {:selection, String.t(), {:ok, map()} | {:error, term()}}
          | {:share, String.t(), {:ok, map()} | {:error, term()}}
          | :malformed
  def row_binding(%Sanctum.Context{} = ctx, consent, ref) when is_map(consent) and is_map(ref),
    do: Sanctum.Consent.Loader.row_binding(ctx, consent, ref)

  @doc """
  The preview the person approves a frame's request on: the call
  `operation` with `args` as it runs, touching `resource` by name or
  nothing named, in the shape a confirmation's record holds
  (`Sanctum.Consent.Authz.request_preview/4`).
  """
  @spec request_preview(Sanctum.Context.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Prima.Confirmation.Preview.t()} | {:error, term()}
  defdelegate request_preview(ctx, operation, args, resource), to: Sanctum.Consent.Authz

  @doc """
  Whether `ctx` is a person at a screen: the gate's own reading of an
  action declared `consent: :interactive` (`Sanctum.Consent.Authz`), an
  authenticated signed-in session (`:session`) or a paired device outside the guest
  plane, and never a key.
  """
  @spec authorize_interactive(Sanctum.Context.t()) ::
          {:ok, :interactive} | {:error, Sanctum.Consent.Authz.refusal()}
  defdelegate authorize_interactive(ctx), to: Sanctum.Consent.Authz

  @doc """
  Whether `ctx`, a call inside a running chain, is a person's own: the
  gate's reading of an action declared `consent: :interactive` on the
  in-chain plane (`Sanctum.Consent.Authz`), an authenticated `:session`
  chain, and never a key's.
  """
  @spec authorize_interactive_in_chain(Sanctum.Context.t()) ::
          {:ok, :interactive} | {:error, Sanctum.Consent.Authz.refusal()}
  defdelegate authorize_interactive_in_chain(ctx), to: Sanctum.Consent.Authz

  @doc """
  Withdraw the request whose secret `ctx.confirmation_id` holds, by the
  credential that opened it (`Sanctum.Consent.Authz.withdraw/1`): always
  an error, `{:conflict, _}` (the cancelled answer) when it was cancelled
  now and `{:not_found, "confirmation", ref}` when nothing of this pair's
  was waiting.
  """
  @spec withdraw(Sanctum.Context.t()) :: {:error, term()}
  defdelegate withdraw(ctx), to: Sanctum.Consent.Authz

  @doc """
  Decide `change`, a change to a program row's definition
  (`program_definition`, `Sanctum.Pairing`): its operation, its exact
  arguments and its preview (`Sanctum.Consent.Authz.confirm/3`). Every
  other confirmed change is decided inside the Sanctum module that owns
  its data; a program row is written by `Emissary.External.Provider`
  through Arca, so it asks for and consumes this one action here, for
  the program operations alone (`mcp_servers.create`, `update` and
  `delete`); any other operation is `{:error, :invalid_request}`.
  """
  @spec confirm_program_definition(Sanctum.Context.t(), Sanctum.Consent.Authz.change()) ::
          :ok | {:error, term()}
  def confirm_program_definition(%Sanctum.Context{} = ctx, %{operation: operation} = change)
      when operation in ["mcp_servers.create", "mcp_servers.update", "mcp_servers.delete"],
      do: Sanctum.Consent.Authz.confirm(ctx, :program_definition, change)

  def confirm_program_definition(%Sanctum.Context{}, _change), do: {:error, :invalid_request}

  @doc """
  Decide `change`, a platform administrator's removal of an archived
  person's disk (`disk_removal`, `Sanctum.Pairing`): its operation, its
  exact arguments, the person by id, and its preview, the person by name
  (`Sanctum.Consent.Authz.confirm/3`). The removal is decided by
  `Opus.Programs.remove_disk/2`, which no Sanctum module may name, so it
  asks for and consumes this one action here, for
  `mcp_servers.remove_disk` alone; any other operation is
  `{:error, :invalid_request}`.
  """
  @spec confirm_disk_removal(Sanctum.Context.t(), Sanctum.Consent.Authz.change()) ::
          :ok | {:error, term()}
  def confirm_disk_removal(
        %Sanctum.Context{} = ctx,
        %{operation: "mcp_servers.remove_disk"} = change
      ),
      do: Sanctum.Consent.Authz.confirm(ctx, :disk_removal, change)

  def confirm_disk_removal(%Sanctum.Context{}, _change), do: {:error, :invalid_request}

  @doc """
  The context's own person's confirmations of sensitive changes still
  open in its athanor, oldest first, each as its public `ref`
  (`Prima.Confirmation.ref/1`), the operation it confirms and when it
  opened (`opened_at`), and nothing of the change: no secret, argument,
  preview or asker, which a client of theirs reads through
  `confirmation.pending` under its own session.

  `{:error, :unavailable}` is a store that could not answer;
  `{:error, :no_athanor}` is a context with no tenant or no person.
  """
  @spec waiting_confirmations(Sanctum.Context.t()) ::
          {:ok, [%{ref: String.t(), operation: String.t(), opened_at: DateTime.t()}]}
          | {:error, :unavailable | :no_athanor}
  def waiting_confirmations(%Sanctum.Context{user_id: user_id} = ctx)
      when is_binary(user_id) and user_id != "" do
    case Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), user_id) do
      {:ok, rows} -> {:ok, Enum.map(rows, &Map.take(&1, [:ref, :operation, :opened_at]))}
      {:error, :no_athanor} -> {:error, :no_athanor}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  def waiting_confirmations(%Sanctum.Context{}), do: {:error, :no_athanor}

  @doc """
  Revoke every profile of a name-level `source_ref` in the caller's
  athanor, in one transaction — what removing the last version of an
  entry does to the grants made for it, recorded as that removal's
  (`Arca.ProfileStorage.revoke_for_source/2`); a grant its person had
  revoked keeps their mark. Consent history and vault entries remain.
  Answers the ids revoked.
  """
  @spec revoke_source(Sanctum.Context.t(), String.t()) ::
          {:ok, %{revoked: [String.t()]}} | {:error, :unavailable | :no_athanor}
  def revoke_source(%Sanctum.Context{} = ctx, source_ref) when is_binary(source_ref) do
    case Arca.ProfileStorage.revoke_for_source(Sanctum.Context.actor(ctx), source_ref) do
      {:ok, []} ->
        {:ok, %{revoked: []}}

      {:ok, ids} ->
        Sanctum.Telemetry.consent_changed(ctx.instance, ctx.athanor_id, source_ref)
        {:ok, %{revoked: ids}}

      {:error, :no_athanor} ->
        {:error, :no_athanor}

      {:error, _unreadable} ->
        {:error, :unavailable}
    end
  end
end
