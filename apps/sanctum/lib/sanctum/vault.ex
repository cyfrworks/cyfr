# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Vault do
  @moduledoc """
  The operator's credential verbs: list, defaults, set_default, status,
  create, rename, rotate, rebind, revoke, delete.

  Two mutations are deliberately different classes:

    * **rotate** replaces the sealed *material* under a `payload_rev`
      compare-and-swap. Binding fields are untouched, so the derived
      binding digest is unchanged.
    * **rebind** changes what the credential *talks to* (its field
      schema, its destination, whether it is disclosed). The derived
      binding digest moves; the standing answers that name the entry
      stay, and each use checks the entry as it now is
      (`Sanctum.VaultReader`), so a call it no longer fits asks its line
      again. An OAuth entry's endpoints are
      not among them, being fixed when the entry is created, nor its
      scopes, which are the scopes its token was granted for and change
      only by re-authorization (`Sanctum.Vault.OAuthGrant`).

  Every entry names its **destination** (`Prima.Destination`): where its
  material may go, its hosts, scheme and port and, optionally, methods
  and paths. It is required when the entry is created and never
  defaulted. An entry is **attach-only** unless it is created or rebound
  with `disclose: true`: its material is never handed to a reagent, and
  only a disclosed entry's fields can be read by one
  (`Sanctum.VaultReader`). Both join the
  binding digest. An external MCP server definition is held to both
  before it is stored: a header names an entry whose destination covers
  the server's URL (`destination_matches?/3`), and a stdio backend's
  environment a disclosed entry (`disclosed?/2`).

  Every mutation requires the interactive consent class (`:session`
  surface, external plane) — no permission wildcard and no scoped key
  reaches these verbs. Entering and rotating material are sensitive
  changes (`credential_entry`), decided here by
  `Sanctum.Consent.Authz.confirm/3`; from a paired device, their write's
  own transaction holds the device's client and certificate
  (`Sanctum.Issuance.device_hold/1`), so a revocation that commits after
  the request was verified writes nothing and answers
  `{:error, :not_standing}`. Each announces the change by entry, verb and name
  (`Sanctum.Telemetry.vault_entry_changed/5`) so dependents (external MCP
  server processes holding resolved headers) reconcile immediately.

  An entry offered through shares tells their recipients, in other
  athanors, once the change committed (`Sanctum.Shares.announce_each/4`):
  a rebind announces `rebound` for each share it carried, a rotation
  `rotated` for each active share of the entry, and a revoke or a delete
  `revoked` for each share it revoked.

  What ships to callers is metadata only: names, kinds, field *names*,
  status. Material stays sealed; there is no read-back verb.

  The keyring, the AEAD and every plaintext stay here. Rows move through
  `Arca.VaultStorage`, which takes the caller's actor and answers plain
  maps of ciphertext and metadata — the tenant a read runs under is the
  actor's, and a row cannot name its own. Each verb decides everything a
  write will contain before asking for it, so the writes that must land
  together are one call and one transaction below, with nothing left for
  this module to abort.
  """

  alias Sanctum.CipherAAD
  alias Sanctum.Consent.Authz
  alias Sanctum.Context
  alias Sanctum.Vault.Payload
  alias Sanctum.VaultReader

  require Logger

  # The words a name the preview cannot hold is refused in.
  @name_rule "A name is text of at most #{Prima.Confirmation.Preview.max_text()} bytes " <>
               "with no line break, tab or other control character."

  @kinds Prima.CredentialKinds.all()
  @rebind_attempts 3

  @type entry_view :: %{
          id: String.t(),
          name: String.t(),
          kind: String.t(),
          provider_hint: String.t(),
          status: String.t(),
          field_names: [String.t()],
          oauth_scopes: [String.t()],
          destination: %{String.t() => term()} | nil,
          attach_only: boolean(),
          payload_rev: non_neg_integer(),
          last_used_at: DateTime.t() | nil,
          created_at: DateTime.t(),
          used_by: [use_view()] | nil
        }

  @typedoc """
  One use of an entry: a standing allow that names it, by the reagent
  that asked (`asker`, its name-level ref) and the caller it was given
  for (`Prima.Question.Caller`'s text, or `any`).
  """
  @type use_view :: %{asker: String.t(), caller: String.t()}

  # ---------------------------------------------------------------------------
  # Read
  # ---------------------------------------------------------------------------

  @doc """
  Living entries in the caller's athanor, metadata only, each with when
  it was made (`created_at`, as `status/1` answers it too). Each entry's
  `used_by` names what draws on it now: every standing allow, any
  person's, that names the entry (`Arca.Questions.entry_uses/2`), by
  asker and caller (`t:use_view/0`), `[]` when none does. When those
  answers cannot be read every entry's `used_by` is `nil`, never `[]`,
  and the entries are still answered.
  """
  @spec list(Context.t()) :: {:ok, [entry_view()]} | {:error, term()}
  def list(%Context{} = ctx) do
    actor = Context.actor(ctx)

    with {:ok, rows} <- Arca.VaultStorage.list(actor) do
      uses = entry_uses(actor)
      {:ok, Enum.map(rows, &view(&1, uses_of(uses, &1.id)))}
    end
  end

  defp entry_uses(actor) do
    case Arca.Questions.entry_uses(actor, DateTime.utc_now()) do
      {:ok, uses} ->
        uses
        |> Enum.group_by(& &1.vault_entry_id, &%{asker: asker(&1), caller: &1.caller})
        |> Map.new(fn {id, views} -> {id, Enum.uniq(views)} end)

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.Vault] the answers using the vault's entries could not be read: " <>
            Prima.LoggerContext.shape(reason)
        )

        :unread
    end
  end

  defp uses_of(:unread, _id), do: nil
  defp uses_of(uses, id), do: Map.get(uses, id, [])

  # The name-level ref of the reagent a standing answer was given to.
  defp asker(%{kind: kind, publisher: publisher, name: name}),
    do: "#{kind}:#{publisher}.#{name}"

  @typedoc """
  The caller's athanor's default entry per provider, keyed by provider
  hint: one of its own entries, named by id alone.
  """
  @type defaults_view :: %{String.t() => %{vault_entry_id: String.t()}}

  @doc """
  The caller's athanor's default entry per provider, as stored
  (`Arca.VaultDefaults`; `t:defaults_view/0`). A read, as `list/1` is,
  whose gate is its caller's (`vault.list`): an id per provider, never
  material or a field.
  """
  @spec defaults(Context.t()) :: {:ok, defaults_view()} | {:error, term()}
  def defaults(%Context{} = ctx) do
    with {:ok, rows} <- Arca.VaultDefaults.list(Context.actor(ctx)) do
      {:ok, Map.new(rows, &default_view/1)}
    end
  end

  @doc """
  Make an entry the caller's athanor's default for a provider
  (`params`: `:provider_hint` and `:entry_id`, an active entry of the
  athanor). The entry must be of that provider (`{:error,
  {:provider_mismatch, hint}}`); an empty provider, or no entry, is
  `{:error, {:invalid_argument, sentence}}`. One upsert
  (`Arca.VaultDefaults.set/3`): the provider's earlier default, if any,
  is replaced. A default only suggests: moving it moves no answer.
  Interactive consent class, the session alone. Answers
  `%{provider_hint: hint, vault_entry_id: id}`.
  """
  @spec set_default(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def set_default(%Context{} = ctx, params) when is_map(params) do
    hint = Map.get(params, :provider_hint)

    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         :ok <- default_provider(hint),
         {:ok, target} <- default_target(params),
         :ok <- default_of_provider(ctx, target, hint),
         {:ok, _default} <- Arca.VaultDefaults.set(Context.actor(ctx), hint, target) do
      {:ok, Map.put(target, :provider_hint, hint)}
    else
      {:error, :invalid_target} -> {:error, default_target_refusal()}
      {:error, _} = error -> error
    end
  end

  defp default_provider(hint) when is_binary(hint) and hint != "", do: :ok

  defp default_provider(_hint),
    do: {:error, {:invalid_argument, "A default names the provider it is the default of"}}

  defp default_target(params) do
    case Map.get(params, :entry_id) do
      id when is_binary(id) and id != "" -> {:ok, %{vault_entry_id: id}}
      _absent -> {:error, default_target_refusal()}
    end
  end

  defp default_target_refusal,
    do: {:invalid_argument, "A default names its entry (entry_id)"}

  # The entry is one of the caller's athanor's own, active, and of the
  # provider it is made the default of.
  defp default_of_provider(ctx, %{vault_entry_id: id}, hint) do
    case Arca.VaultStorage.get(Context.actor(ctx), id) do
      {:ok, %{status: "active", provider_hint: ^hint}} -> :ok
      {:ok, %{status: "active"}} -> {:error, {:provider_mismatch, hint}}
      {:ok, %{status: status}} -> {:error, {:entry_unavailable, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @typedoc """
  One living entry's standing: its id, name, kind and status, when it was
  created and last changed, and whether a standing allow names it
  (`bound`). Never material, and never a field's name or content.
  """
  @type status_view :: %{
          id: String.t(),
          name: String.t(),
          kind: String.t(),
          status: String.t(),
          created_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil,
          bound: boolean()
        }

  @doc """
  The standing of every living entry in the caller's athanor
  (`t:status_view/0`), by name. A read: it needs no consent class.
  """
  @spec status(Context.t()) :: {:ok, [status_view()]} | {:error, term()}
  def status(%Context{} = ctx) do
    actor = Context.actor(ctx)

    with {:ok, rows} <- Arca.VaultStorage.list(actor),
         {:ok, uses} <- Arca.Questions.entry_uses(actor, DateTime.utc_now()) do
      bound = MapSet.new(uses, & &1.vault_entry_id)

      {:ok,
       Enum.map(rows, fn row ->
         %{
           id: row.id,
           name: row.name,
           kind: row.kind,
           status: row.status,
           created_at: row.inserted_at,
           updated_at: row.updated_at,
           bound: MapSet.member?(bound, row.id)
         }
       end)}
    end
  end

  @doc """
  Whether an external MCP server definition at `url` may name the entry
  `name` in a header: true only when the caller's athanor holds an active
  entry of that name whose destination admits a `POST` to `url`
  (`Prima.Destination.matches?/3`), the one method Streamable HTTP sends.
  A missing, inactive or unreadable entry is false. Metadata only:
  nothing is unsealed and no use is recorded.
  """
  @spec destination_matches?(Context.t(), String.t(), String.t()) :: boolean()
  def destination_matches?(%Context{} = ctx, name, url) when is_binary(name) and is_binary(url) do
    case active_by_name(ctx, name) do
      {:ok, entry} -> VaultReader.destination_admits?(entry, url)
      :error -> false
    end
  end

  @doc """
  Whether an external MCP server definition may name the entry `name` in a
  stdio backend's environment: true only when the caller's athanor holds
  an active entry of that name that is disclosed. A missing, inactive or
  unreadable entry is false. Metadata only: nothing is unsealed and no use
  is recorded.
  """
  @spec disclosed?(Context.t(), String.t()) :: boolean()
  def disclosed?(%Context{} = ctx, name) when is_binary(name) do
    match?({:ok, %{attach_only: false}}, active_by_name(ctx, name))
  end

  defp active_by_name(ctx, name) do
    case Arca.VaultStorage.get_by_name(Context.actor(ctx), name) do
      {:ok, %{status: "active"} = entry} -> {:ok, entry}
      _missing_inactive_or_unreadable -> :error
    end
  end

  # ---------------------------------------------------------------------------
  # Create
  # ---------------------------------------------------------------------------

  @doc """
  Create an entry holding material (`Sanctum.Vault.Payload`). `params`:

    * `:name` (required) — athanor-unique label among living entries
    * `:kind` (required) — `"api_key" | "oauth" | "bundle"`
    * `:fields` — `%{name => value}` material map (default empty)
    * `:oauth` — token bundle map (see `Sanctum.Vault.Payload`)
    * `:provider_hint` — immutable; defaults `""`
    * `:oauth_endpoints` / `:oauth_scopes` — binding fields; another kind
      than `oauth` stores no endpoints
    * `:destination` (required) — where the material may go, a
      `Prima.Destination` map (string or atom keys); absent is
      `:destination_required` and one outside the grammar
      `{:invalid_destination, reason}`, both before anything is asked
    * `:disclose` — `true` to let a reagent read the fields; `false`
      when absent, so the entry is attach-only unless it says otherwise

  An `oauth` entry names its provider (`:provider_required`), and its
  endpoints are fixed here and never change: a provider hint with a preset
  (`Sanctum.Vault.OAuth.preset/1`) takes the preset's, and naming
  endpoints beside it is refused `:endpoints_preset_conflict`; a provider
  with no preset needs them named (`:endpoints_required`), held to
  `Sanctum.Vault.OAuth.validate_endpoints/1`.
  """
  @spec create(Context.t(), map()) :: {:ok, entry_view()} | {:error, term()}
  def create(%Context{} = ctx, params) when is_map(params) do
    fields = Map.get(params, :fields, %{})

    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         {:ok, name} <- required_name(params),
         {:ok, kind} <- required_kind(params),
         {:ok, endpoints} <- create_endpoints(kind, params),
         {:ok, destination} <- required_destination(params),
         {:ok, disclose} <- disclose_param(params),
         {:ok, hold} <- Sanctum.Issuance.device_hold(ctx),
         :ok <-
           Authz.confirm(
             ctx,
             :credential_entry,
             creation(params, name, destination, fields, disclose, endpoints)
           ),
         :ok <- check_name_free(ctx, name),
         {:ok, json} <- Payload.encode_material(fields, Map.get(params, :oauth)),
         id = Prima.UUID7.generate_id("vlt"),
         hint = Map.get(params, :provider_hint, ""),
         aad = CipherAAD.vault_entry(Context.athanor!(ctx), id, hint),
         {:ok, sealed} <- seal(ctx.instance, json, aad) do
      binding = %{
        provider_hint: hint,
        field_names: Jason.encode!(Enum.sort(Map.keys(fields))),
        oauth_endpoints: encode_optional_map(endpoints),
        oauth_scopes: encode_optional_list(Map.get(params, :oauth_scopes)),
        destination: destination,
        attach_only: not disclose
      }

      # The tenant is the caller's, never an attribute's: the facade stamps
      # the actor's athanor onto the row and refuses one supplied here.
      with {:ok, digest} <- VaultReader.binding_digest(binding),
           {:ok, entry} <-
             Arca.VaultStorage.put(
               Context.actor(ctx),
               Map.merge(binding, %{
                 id: id,
                 name: name,
                 kind: kind,
                 status: "active",
                 sealed_payload: sealed,
                 binding_digest: digest
               }),
               hold
             ) do
        broadcast(ctx, id, :create, %{name: entry.name})
        {:ok, view(entry, [])}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Rename
  # ---------------------------------------------------------------------------

  @doc """
  Rename the mutable label. Identity, bindings and answers are untouched.
  The name is held to the rule create's confirmation holds it to: a name
  a confirmation preview cannot hold (empty, longer than its text, or with
  a control character) is refused `{:invalid_argument, sentence}`, and
  nothing changes. The name it already holds is no change: `:ok`, with
  nothing written or announced.

  It is announced like every other mutation even so. Consents bind an entry
  *id*, but an external MCP server's headers and backend env bind a
  `vault:<name>` reference that `Sanctum.VaultReader.unseal_for/4` and
  `unseal_disclosed/2` resolve at connect time — so moving a name from one
  entry to another changes what a running server dispenses without any
  entry's material changing. That is a resolution change, and the
  reconciler is what acts on those.
  """
  @spec rename(Context.t(), String.t(), term()) :: :ok | {:error, term()}
  def rename(%Context{} = ctx, id, new_name) do
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         :ok <- previewable_name(new_name),
         {:ok, entry} <- get_living(ctx, id) do
      if entry.name == new_name, do: :ok, else: renamed(ctx, entry, new_name)
    end
  end

  defp renamed(ctx, %{id: id, name: old_name}, new_name) do
    with :ok <- check_name_free(ctx, new_name),
         :ok <- Arca.VaultStorage.update_meta(Context.actor(ctx), id, %{name: new_name}) do
      # The signal carries the name being VACATED: header templates
      # reference entries by name, so the servers a rename breaks are the
      # ones still spelling the old one — a post-hoc read of the row can
      # only ever see the new name.
      broadcast(ctx, id, :rename, %{name: new_name, old_name: old_name})
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Rotate — material only, never a binding change
  # ---------------------------------------------------------------------------

  @doc """
  Replace the secret material under CAS. The fields sent must be the
  entry's `field_names`, each under the name it holds: a rotation replaces
  values only, and accepting a different shape here would smuggle a
  binding change past rebind's checks. A rotation whose fields differ is
  refused `:field_names_changed` before the fresh confirmation is asked,
  since no proof would let it through, and the write refuses it again
  when a rebind moved the entry's fields after this read
  (`Arca.VaultStorage.commit_payload/4`'s `:field_names`). A repeat
  refused before its confirmation is decided ends the request it carried
  (`Sanctum.Consent.Authz.withdraw/1`), pending or confirmed, so no
  request is left open for a change that will not be made.
  """
  @spec rotate(Context.t(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def rotate(%Context{} = ctx, %{id: id, fields: fields, expected_payload_rev: expected} = params)
      when is_map(fields) and is_integer(expected) do
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         {:ok, entry, hold} <- rotatable(ctx, id, fields),
         :ok <-
           Authz.confirm(ctx, :credential_entry, %{
             operation: "vault.rotate",
             arguments: params,
             resource: entry.name
           }),
         {:ok, current} <- unseal(ctx, entry),
         {:ok, oauth} <- rotation_oauth(current, Map.get(params, :oauth)),
         {:ok, json} <- Payload.encode_material(fields, oauth),
         aad = CipherAAD.vault_entry(Context.athanor!(ctx), entry.id, entry.provider_hint),
         {:ok, sealed} <- seal(ctx.instance, json, aad) do
      # The material and the reactivation that belongs to it are one
      # transaction, the same one an OAuth grant commits through: a rotate
      # that fails part-way leaves the entry at the version it was already
      # readable at, never at a payload its status has not caught up to.
      plan = %{
        expected_rev: expected,
        field_names: entry.field_names,
        sealed_payload: sealed,
        status: if(entry.status == "needs_reauth", do: "active"),
        rebind: nil
      }

      case Arca.VaultStorage.commit_payload(Context.actor(ctx), id, plan, hold) do
        {:ok, %{payload_rev: rev}} ->
          broadcast(ctx, id, :rotate, %{name: entry.name})
          announce_rotated(ctx, id)
          {:ok, rev}

        {:error, _} = err ->
          err
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Rebind — a binding change
  # ---------------------------------------------------------------------------

  @doc """
  Change the binding fields: `:field_names`, the material's field schema;
  `:destination`, where the material may go (held to the grammar as at
  `create/2`); and `:disclose`, whether a reagent may read the fields.
  A field schema that names one field twice is refused
  `:field_named_twice` before the entry is read. `provider_hint` cannot change — it lives in the AAD — and neither can
  an entry's OAuth endpoints or scopes, each refused before the entry is
  read: a params map naming `:oauth_endpoints` is refused
  `:endpoints_immutable`, since a new endpoint is a new entry, and one
  naming `:oauth_scopes` `:scopes_need_reauthorization`, since an entry's
  scopes are the ones its token was granted for and change only with a
  newly granted token (`Sanctum.Vault.OAuthGrant`).

  A rebind that widens the binding is a sensitive change
  (`credential_entry`, `vault.rebind`): a destination not within the
  stored one (`Prima.Destination.within?/2`), disclosure turned on, or a
  disclosed field the entry did not disclose. It is asked at this site
  (`Sanctum.Consent.Authz.check/3`), and its confirmation binds the entry,
  the binding digest it was decided over and the one it moves to, and is
  spent in the binding move's own transaction
  (`Sanctum.Consent.Authz.consume/2`), so a proof is never spent on a
  binding its person was not shown. A rebind that narrows or keeps what
  the entry admits needs the session alone. A binding that moved before
  the write lands is read again and decided again: a proof given over the
  binding that moved asks again; one whose binding is as it was, after a
  write that lost its compare-and-set and rolled back, is spent once.

  Returns the new derived binding digest.
  """
  @spec rebind(Context.t(), map()) :: {:ok, %{binding_digest: String.t()}} | {:error, term()}
  def rebind(%Context{} = ctx, %{id: id} = params) do
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         :ok <- endpoints_unnamed(params),
         :ok <- scopes_unnamed(params),
         {:ok, changes} <- rebind_changes(params),
         {:ok, entry} <- get_living(ctx, id) do
      if changes == %{} do
        {:error, :no_binding_changes}
      else
        with {:ok, rebound} <- rebind_entry(ctx, entry, changes, @rebind_attempts) do
          broadcast(ctx, id, :rebind, %{name: entry.name})
          {:ok, rebound}
        end
      end
    end
  end

  # A rebind that lost the race recomputes against what landed.
  defp rebind_entry(ctx, entry, changes, attempts) do
    case move_binding(ctx, entry, changes) do
      {:error, :binding_moved} when attempts > 1 ->
        with {:ok, fresh} <- get_living(ctx, entry.id),
             do: rebind_entry(ctx, fresh, changes, attempts - 1)

      result ->
        result
    end
  end

  # The new digest is derived here, from the entry as it was read merged
  # with the edit: a decision, made before any transaction opens, and so
  # is whether it widens the binding and needs its person's confirmation.
  # What crosses into Arca is data — the digest the row must still read,
  # the columns to write — and the
  # confirmation's consumption, the transaction's first step. The binding
  # move and the shares it carries are one transaction there, so a lost
  # compare-and-set leaves none of them behind.
  defp move_binding(%Context{} = ctx, entry, changes) when is_map(changes) do
    rebound = Map.merge(entry, changes)

    with {:ok, digest} <- VaultReader.binding_digest(rebound),
         {:ok, confirmation} <-
           rebind_confirmation(ctx, "vault.rebind", entry, rebound, digest),
         {:ok, %{rebound_share_ids: share_ids}} <-
           Arca.VaultStorage.move_binding(
             Context.actor(ctx),
             entry.id,
             entry.binding_digest,
             Map.put(changes, :binding_digest, digest),
             confirmation
           ) do
      if confirmation != [], do: Authz.consumed(ctx)
      Sanctum.Shares.announce_each(ctx.instance, ctx, :rebound, share_ids)
      {:ok, %{binding_digest: digest}}
    end
  end

  # What a rebind's confirmation shows that the rebind cannot shorten: what
  # each part was, the names of fields sealed already, and, where it leaves
  # the destination as it is, where the credential may go. A narrower
  # binding asks nothing, so narrowing first always leaves room.
  @narrow "It holds what this credential allows today beside what you ask. First narrow it to less, " <>
            "which needs no confirmation, then make this change."
  @stored %{
    "hosts_before" => @narrow,
    "paths_before" => @narrow,
    "field_names_before" => @narrow,
    "field_names" =>
      "This credential holds more field names than can be shown. Add its fields again as two " <>
        "credentials or more, then delete this one."
  }

  defp stored(%{destination: same}, %{destination: same}),
    do: Map.merge(@stored, %{"hosts" => @narrow, "paths" => @narrow})

  defp stored(_entry, _rebound), do: @stored

  # The confirmation a rebind of `entry` to `rebound`, whose binding digest
  # is `digest`, needs, as the options of its binding move
  # (`Arca.VaultStorage.move_binding/5`): none when it narrows or keeps
  # what the entry admits (`rebind_widens?/2`); when it widens, the
  # `credential_entry` confirmation of `operation`, asked here
  # (`Authz.check/3`) and spent as the move's `verify:` step
  # (`Authz.consume/2`). The change binds the entry, the digest it was read
  # at and the one it moves to, and its preview shows the binding it moves
  # to and what each moved part was (`rebind_details/2`).
  @spec rebind_confirmation(Context.t(), String.t(), map(), map(), String.t()) ::
          {:ok, keyword()} | {:error, term()}
  defp rebind_confirmation(%Context{} = ctx, operation, entry, rebound, digest) do
    if rebind_widens?(entry, rebound) do
      change = %{
        operation: operation,
        arguments: %{"entry" => entry.id, "from" => entry.binding_digest, "to" => digest},
        resource: entry.name,
        details: rebind_details(entry, rebound),
        stored: stored(entry, rebound)
      }

      with :ok <- Authz.check(ctx, :credential_entry, change),
           do: {:ok, verify: fn -> Authz.consume(ctx, {:credential_entry, change}) end}
    else
      {:ok, []}
    end
  end

  # Whether moving a binding from `entry` to `rebound` lets its material go
  # where it could not, or lets a reagent read what it could not: a
  # destination not within the stored one (a stored one that does not read
  # admitted nothing), disclosure turned on, or a disclosed field the entry
  # did not disclose. Fields are compared as sets of names, so a name
  # repeated is no new field. An attach-only entry's fields are read by no
  # reagent, so its field schema widens nothing.
  defp rebind_widens?(entry, rebound) do
    not destination_within?(rebound.destination, entry.destination) or
      (rebound.attach_only == false and
         (entry.attach_only != false or
            not MapSet.subset?(field_set(rebound), field_set(entry))))
  end

  # A binding's field names as a set, sorted: what a rebind compares and
  # what its confirmation shows.
  defp field_names(binding),
    do: binding.field_names |> decode_list("field_names") |> Enum.uniq()

  defp field_set(binding), do: MapSet.new(field_names(binding))

  defp destination_within?(text, stored) do
    with {:ok, destination} <- read_destination(text),
         {:ok, held} <- read_destination(stored) do
      Prima.Destination.within?(destination, held)
    else
      :error -> false
    end
  end

  @doc false
  # What a rebind's confirmation shows (`Prima.Confirmation.Preview`'s
  # details), secret-free: every part of the binding a rebind can move as
  # it will be — the destination's admitted sets
  # (`Prima.Destination.admitted/1`), whether the fields are disclosed, and
  # the field names as a set — and, beside each part that moves, what it
  # was (`<part>_before`). The provider, the OAuth endpoints and the scopes
  # do not move here; the change's digests bind them.
  @spec rebind_details(map(), map()) :: %{String.t() => String.t() | [String.t()]}
  def rebind_details(entry, rebound) do
    before = binding_shown(entry)
    shown = binding_shown(rebound)

    Enum.reduce(before, shown, fn {part, was}, details ->
      if Map.get(shown, part) == was,
        do: details,
        else: Map.put(details, part <> "_before", was)
    end)
  end

  @doc """
  The change a create of `params` confirms (`Sanctum.Consent.Authz`'s
  `credential_entry`): the arguments its proof binds, the entry's name, and
  what its preview shows of the binding: the provider it names, where it
  may go (`create_details/3`) and what an account asks for
  (`Sanctum.Vault.OAuth.account_details/3`).
  Refused as `create/2` refuses a name, endpoints, a destination or a
  disclosure it cannot hold.
  """
  @spec create_change(map()) :: {:ok, map()} | {:error, term()}
  def create_change(params) when is_map(params) do
    with {:ok, name} <- required_name(params),
         {:ok, endpoints} <- create_endpoints(Map.get(params, :kind), params),
         {:ok, destination} <- required_destination(params),
         {:ok, disclose} <- disclose_param(params) do
      fields = Map.get(params, :fields, %{})
      {:ok, creation(params, name, destination, fields, disclose, endpoints)}
    end
  end

  defp creation(params, name, destination, fields, disclose, endpoints) do
    binding = create_details(destination, fields, disclose)
    provider = Map.get(params, :provider_hint)
    named = if provider in [nil, ""], do: %{}, else: %{"provider" => provider}
    account = if endpoints, do: account(params, endpoints), else: %{}

    %{
      operation: "vault.create",
      arguments: params,
      resource: name,
      details: named |> Map.merge(account) |> Map.merge(binding)
    }
  end

  # Only an account has endpoints (`create_endpoints/2`).
  defp account(params, endpoints) do
    scopes = Map.get(params, :oauth_scopes) || []
    Sanctum.Vault.OAuth.account_details(params.provider_hint, endpoints, scopes)
  end

  @doc false
  # What a create's confirmation shows (`Prima.Confirmation.Preview`'s
  # details), secret-free, of the binding the entry is made with: the hosts
  # its material may go to; the scheme, the port, the methods and the path
  # prefixes where they are not what a destination admits when it names
  # none (https, the scheme's own port, every method, every path); the
  # names of its fields, never a value; and whether a reagent may read
  # them. The parts are `binding_shown/1`'s, as a rebind's are.
  @spec create_details(String.t(), map(), boolean()) :: %{String.t() => String.t() | [String.t()]}
  def create_details(destination, fields, disclose) when is_binary(destination) do
    names = fields |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

    shown =
      binding_shown(%{
        destination: destination,
        attach_only: not disclose,
        field_names: Jason.encode!(names)
      })

    usual = %{
      "scheme" => "https",
      "port" => if(shown["scheme"] == "http", do: "80", else: "443"),
      "methods" => Prima.Destination.methods(),
      "paths" => ["/"],
      "field_names" => []
    }

    Map.reject(shown, fn {part, value} -> Map.fetch(usual, part) == {:ok, value} end)
  end

  defp binding_shown(binding) do
    destination =
      case read_destination(binding.destination) do
        {:ok, destination} ->
          admitted = Prima.Destination.admitted(destination)

          %{
            "scheme" => admitted.scheme,
            "port" => Integer.to_string(admitted.port),
            "hosts" => admitted.hosts,
            "methods" => admitted.methods,
            "paths" => admitted.paths
          }

        :error ->
          %{"destination" => "none"}
      end

    Map.merge(destination, %{
      "disclosed" => if(binding.attach_only == false, do: "yes", else: "no"),
      "field_names" => field_names(binding)
    })
  end

  # A stored destination's canonical text, read through the athanor-entry
  # grammar; one that does not read admits nothing.
  defp read_destination(text) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      {:ok, destination}
    else
      _unreadable -> :error
    end
  end

  defp read_destination(_absent), do: :error

  # ---------------------------------------------------------------------------
  # Revoke / delete
  # ---------------------------------------------------------------------------

  @typedoc """
  What a revoke or a delete of an entry takes, as `impact/3` reads it
  before and the act answers after: the entry's `name`; the `shares`
  that end, each by its id and who it was offered to
  (`Sanctum.Shares.audience_named/2`); and `affected`, the reagents
  whose standing answer names the entry, by name-level ref, sorted, which
  stay and no longer serve, so each asks its line again, or `:unread`
  when those answers could not be read.
  """
  @type impact :: %{
          name: String.t(),
          shares: [%{id: String.t(), audience: String.t()}],
          affected: [String.t()] | :unread
        }

  @typedoc """
  The programs and connections that draw on an entry by its name, by
  theirs, or `:unread` when either list could not be read.
  """
  @type readers :: %{programs: [String.t()], connections: [String.t()]} | :unread

  @doc """
  What revoking (`:revoke`, a living entry) or deleting (`:delete`, any
  entry) the entry `id` would take now (`t:impact/0`), read from the
  stores that own each part: the entry, its active shares
  (`Arca.Shares.of_entry/2`) and the standing answers that name it, with
  the entry's `status` and the `readers` that name it in a program's env
  or a connection's headers (`Prima.VaultRef`). A
  failed read of the shares refuses; a failed read of the answers is
  `affected: :unread`, and of the readers `readers: :unread`.
  """
  @spec impact(Context.t(), String.t(), :revoke | :delete) ::
          {:ok,
           %{
             name: String.t(),
             shares: [%{id: String.t(), audience: String.t()}],
             affected: [String.t()] | :unread,
             status: String.t(),
             readers: readers()
           }}
          | {:error, term()}
  def impact(%Context{} = ctx, id, act) when act in [:revoke, :delete] do
    with {:ok, entry} <- held(ctx, id, act),
         {:ok, shares} <- Arca.Shares.of_entry(Context.actor(ctx), id),
         {:ok, made} <- made(ctx, id) do
      {:ok,
       %{
         name: entry.name,
         shares: shared(ctx, shares, made),
         affected: affected(ctx, id),
         status: entry.status,
         readers: readers(ctx, entry.name)
       }}
    end
  end

  @doc """
  Stop the entry dispensing anything, effective at the next credential
  retrieval, and end its shares, in one transaction. Answers what it took
  (`t:impact/0`): the shares it ended and the reagents whose standing
  answers, which stay, no longer serve. The revocation is committed
  before the answers are read, so a read that fails then answers
  `affected: :unread` beside the committed change, never an error.
  """
  @spec revoke(Context.t(), String.t()) :: {:ok, impact()} | {:error, term()}
  def revoke(%Context{} = ctx, id) do
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         {:ok, _entry} <- get_living(ctx, id),
         {:ok, %{revoked_shares: ended, name: name}} <-
           Arca.VaultStorage.set_status(Context.actor(ctx), id, "revoked") do
      Sanctum.Shares.announce_each(ctx.instance, ctx, :revoked, Enum.map(ended, & &1.id))
      broadcast(ctx, id, :revoke, %{name: name})
      {:ok, took(ctx, id, name, ended)}
    end
  end

  @doc """
  Tombstone the entry, erase its sealed material and end its shares, in
  one transaction; the name frees up. Answers what it took, as `revoke/2`
  does.
  """
  @spec delete(Context.t(), String.t()) :: {:ok, impact()} | {:error, term()}
  def delete(%Context{} = ctx, id) do
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         {:ok, _entry} <- get_any(ctx, id),
         {:ok, %{revoked_shares: ended, name: name}} <-
           Arca.VaultStorage.tombstone(Context.actor(ctx), id) do
      broadcast(ctx, id, :delete, %{name: name})
      Sanctum.Shares.announce_each(ctx.instance, ctx, :revoked, Enum.map(ended, & &1.id))
      {:ok, took(ctx, id, name, ended)}
    end
  end

  defp held(ctx, id, :revoke), do: get_living(ctx, id)
  defp held(ctx, id, :delete), do: get_any(ctx, id)

  # What a committed revoke or delete took: the entry by the name its
  # transaction found, and the shares it ended, each named by the
  # audience its row held as that transaction revoked it.
  # The shares are ordered among the entry's every share as its card
  # ordered them; a read of them that fails after the commit orders them
  # among the ended ones alone, and never fails the act's answer.
  defp took(ctx, id, name, ended) do
    made =
      case made(ctx, id) do
        {:ok, made} -> made
        {:error, _unread} -> ended
      end

    %{
      name: name,
      shares: shared(ctx, ended, made),
      affected: affected(ctx, id)
    }
  end

  # An entry's shares, each by who it is offered to
  # (`Sanctum.Shares.audience_named/2`), in the order they were made; two
  # that read alike, chats the owner has left, are told apart by the day
  # each was made and then by their order (`Prima.ShareOrder`) among every
  # share of the entry ever made, `made`, revoked ones included, as the
  # Vault page orders them, from the share rows alone.
  defp shared(ctx, shares, made) do
    named =
      made
      |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
      |> Enum.map(&{&1, Sanctum.Shares.audience_named(ctx, &1)})

    for share <- Enum.sort_by(shares, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}) do
      words = Sanctum.Shares.audience_named(ctx, share)
      %{id: share.id, audience: apart(share, words, named)}
    end
  end

  # Every share of the entry `id`, revoked ones included, which an alike
  # share's order is counted among.
  defp made(ctx, id) do
    with {:ok, all} <- Arca.Shares.list(Context.actor(ctx)) do
      {:ok, for(%{vault_entry_id: ^id} = share <- all, do: share)}
    end
  end

  defp apart(share, words, named) do
    case for({other, ^words} <- named, do: other) do
      [_one] ->
        words

      alike ->
        made = Calendar.strftime(share.inserted_at, "%-d %B")
        same = Enum.filter(alike, &(Calendar.strftime(&1.inserted_at, "%-d %B") == made))
        told = "#{words}, shared on #{made}"

        case same do
          [_one] ->
            told

          _ ->
            "#{told} (#{Prima.ShareOrder.made(share.id, Enum.map(same, &%{id: &1.id, made_at: &1.inserted_at}))})"
        end
    end
  end

  defp readers(ctx, name) do
    actor = Context.actor(ctx)

    with {:ok, programs} <- Arca.ProgramStorage.list(actor),
         {:ok, connections} <- Arca.ConnectionStorage.list(actor) do
      reads? = &(name in Prima.VaultRef.names(&1 || %{}))

      %{
        programs: for(row <- programs, reads?.(row.env), do: row.name),
        connections: for(row <- connections, reads?.(row.headers), do: row.name)
      }
    else
      {:error, reason} ->
        Logger.warning(
          "[Sanctum.Vault] what reads an entry by its name could not be read: " <>
            Prima.LoggerContext.shape(reason)
        )

        :unread
    end
  end

  # The reagents whose standing answer names the entry, by name-level ref,
  # sorted, or `:unread` when the answers could not be read.
  defp affected(ctx, id) do
    case Arca.Questions.entry_uses(Context.actor(ctx), DateTime.utc_now()) do
      {:ok, uses} ->
        for(use <- uses, use.vault_entry_id == id, uniq: true, do: asker(use)) |> Enum.sort()

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.Vault] the answers naming an entry could not be read: " <>
            Prima.LoggerContext.shape(reason)
        )

        :unread
    end
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  defp view(entry, used_by) do
    %{
      id: entry.id,
      name: entry.name,
      kind: entry.kind,
      provider_hint: entry.provider_hint,
      status: entry.status,
      field_names: decode_list(entry.field_names, "field_names"),
      oauth_scopes: decode_list(entry.oauth_scopes, "oauth_scopes"),
      destination: decode_destination(entry.destination),
      attach_only: entry.attach_only,
      payload_rev: entry.payload_rev,
      last_used_at: entry.last_used_at,
      created_at: entry.inserted_at,
      used_by: used_by
    }
  end

  defp default_view(%{provider_hint: hint, vault_entry_id: id}) when is_binary(id),
    do: {hint, %{vault_entry_id: id}}

  @doc """
  Whether `name` keeps the vault's name rule: non-empty text of at most
  `Prima.Confirmation.Preview.max_text/0` bytes, the resource every
  confirmation about its entry previews. A run's, a launch's and a child
  invoke's `connection` names an entry by it, and is held to it before it
  is looked up.
  """
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name),
    do:
      is_binary(name) and name != "" and
        Prima.Identity.Encoding.text?(name, Prima.Confirmation.Preview.max_text())

  # A name is the resource every confirmation about its entry previews
  # (`Prima.Confirmation.Preview`): a new entry's and a rename's are held to
  # the preview's text rule before anything is asked, so no entry carries a name its later rotation, rebind or
  # grant could not ask about.
  @doc false
  @spec previewable_name(term()) :: :ok | {:error, {:invalid_argument, String.t()}}
  def previewable_name(name) do
    if valid_name?(name),
      do: :ok,
      else: {:error, {:invalid_argument, @name_rule}}
  end

  defp required_name(%{name: name}) when is_binary(name) and name != "",
    do: with(:ok <- previewable_name(name), do: {:ok, name})

  defp required_name(_), do: {:error, :name_required}

  defp required_kind(%{kind: kind}) when kind in @kinds, do: {:ok, kind}
  defp required_kind(_), do: {:error, {:invalid_kind, @kinds}}

  # Where an entry's material may go: named by the caller, never defaulted,
  # and stored as the destination's canonical text, the bytes its binding
  # digest covers.
  defp required_destination(params) do
    case Map.fetch(params, :destination) do
      {:ok, destination} when not is_nil(destination) -> destination_text(destination)
      _absent -> {:error, :destination_required}
    end
  end

  @doc false
  # A destination as a caller names it, string or atom keys, held to
  # `Prima.Destination`'s athanor-entry grammar and answered as its
  # canonical text. `Sanctum.Vault.OAuthGrant` holds a new entry's to the
  # same rule.
  @spec destination_text(term()) :: {:ok, String.t()} | {:error, term()}
  def destination_text(%{} = destination) when not is_struct(destination) do
    case Prima.Destination.from_map(string_keys(destination)) do
      {:ok, parsed} ->
        {:ok, Prima.Destination.canonical(parsed)}

      {:error, _reason} = refused ->
        refused
    end
  end

  def destination_text(_other), do: {:error, {:invalid_destination, :not_a_map}}

  defp string_keys(map),
    do:
      Map.new(map, fn {key, value} ->
        {if(is_atom(key), do: Atom.to_string(key), else: key), value}
      end)

  @doc false
  # Whether a create asks for disclosure: `false` when it says nothing, and
  # only a boolean otherwise.
  @spec disclose_param(map()) :: {:ok, boolean()} | {:error, :invalid_disclose}
  def disclose_param(params) do
    case Map.get(params, :disclose) do
      nil -> {:ok, false}
      disclose when is_boolean(disclose) -> {:ok, disclose}
      _other -> {:error, :invalid_disclose}
    end
  end

  # The binding columns a rebind names: the field schema, the destination
  # and the disclosure, each only when the caller named it.
  defp rebind_changes(params) do
    changes = put_change(%{}, :field_names, params, &encode_optional_list/1)

    with :ok <- each_field_once(params),
         {:ok, changes} <- put_destination(changes, params) do
      case Map.fetch(params, :disclose) do
        {:ok, disclose} when is_boolean(disclose) ->
          {:ok, Map.put(changes, :attach_only, not disclose)}

        {:ok, _other} ->
          {:error, :invalid_disclose}

        :error ->
          {:ok, changes}
      end
    end
  end

  # A field schema names each field once: a list that repeats one is
  # refused here, so no entry holds it and a rotation never meets one.
  defp each_field_once(%{field_names: names}) when is_list(names) do
    if Enum.uniq(names) == names, do: :ok, else: {:error, :field_named_twice}
  end

  defp each_field_once(_params), do: :ok

  # A rebind's destination names its methods and its paths, each a list
  # or null for any: one left out is refused, never read as any, since a
  # rebind replaces the destination whole and an omission would widen it.
  defp put_destination(changes, params) do
    case Map.fetch(params, :destination) do
      {:ok, destination} ->
        with {:ok, text} <- destination_text(destination),
             :ok <- bounds_named(destination),
             do: {:ok, Map.put(changes, :destination, text)}

      :error ->
        {:ok, changes}
    end
  end

  # Run after `destination_text/1`, which refuses anything but a map.
  defp bounds_named(destination) do
    keys = destination |> string_keys() |> Map.keys()

    case Enum.find(["methods", "paths"], &(&1 not in keys)) do
      nil -> :ok
      omitted -> {:error, {:invalid_destination, {:omitted, omitted}}}
    end
  end

  defp decode_destination(text) when is_binary(text) do
    case Prima.Json.decode(text) do
      {:ok, %{} = destination} -> destination
      _ -> nil
    end
  end

  defp decode_destination(_absent), do: nil

  # The endpoints an entry is created with. An `oauth` entry's come from its
  # provider's preset or are named for a provider with none, never both and
  # never neither; an empty map names none. Another kind talks to no token
  # endpoint, so it stores none, whatever it is given.
  defp create_endpoints("oauth", params) do
    hint = Map.get(params, :provider_hint, "")
    given = Map.get(params, :oauth_endpoints)
    named? = not (is_nil(given) or given == %{})

    # An OAuth entry names the provider it dispenses for: the dispense
    # serves that provider alone, so an entry naming none could serve none.
    if hint in [nil, ""] do
      {:error, :provider_required}
    else
      case Sanctum.Vault.OAuth.preset(hint) do
        %{endpoints: _} when named? -> {:error, :endpoints_preset_conflict}
        %{endpoints: endpoints} -> {:ok, endpoints}
        nil when named? -> Sanctum.Vault.OAuth.validate_endpoints(given)
        nil -> {:error, :endpoints_required}
      end
    end
  end

  defp create_endpoints(_kind, _params), do: {:ok, nil}

  # An entry's OAuth endpoints are fixed when it is created: a rebind naming
  # them is refused whatever it names, before anything of the entry is read.
  defp endpoints_unnamed(params) do
    if Map.has_key?(params, :oauth_endpoints),
      do: {:error, :endpoints_immutable},
      else: :ok
  end

  # An entry's scopes are the ones its token was granted for. Moving the
  # column alone would make the old token stand for a grant it was never
  # issued under (fewer scopes, and it would be served as their whole
  # grant), so they move only with a token granted for them, by
  # re-authorization; a rebind naming them is refused before any read.
  defp scopes_unnamed(params) do
    if Map.has_key?(params, :oauth_scopes),
      do: {:error, :scopes_need_reauthorization},
      else: :ok
  end

  defp check_name_free(ctx, name) do
    case Arca.VaultStorage.get_by_name(Context.actor(ctx), name) do
      {:error, :not_found} -> :ok
      {:ok, _} -> {:error, :name_taken}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_any(ctx, id), do: Arca.VaultStorage.get(Context.actor(ctx), id)

  defp get_living(ctx, id) do
    case get_any(ctx, id) do
      {:ok, %{status: "tombstoned"}} -> {:error, :not_found}
      other -> other
    end
  end

  defp get_rotatable(ctx, id) do
    case get_any(ctx, id) do
      {:ok, %{status: status} = entry} when status in ["active", "needs_reauth"] ->
        {:ok, entry}

      {:ok, %{status: status}} ->
        {:error, {:entry_unavailable, status}}

      other ->
        other
    end
  end

  # The entry a rotation writes, read before its confirmation is decided:
  # one refused here ends the request a repeat carried, since no proof
  # would let it through.
  defp rotatable(ctx, id, fields) do
    with {:ok, entry} <- get_rotatable(ctx, id),
         :ok <- check_field_names(entry, fields),
         {:ok, hold} <- Sanctum.Issuance.device_hold(ctx) do
      {:ok, entry, hold}
    else
      {:error, _} = refused ->
        end_carried(ctx)
        refused
    end
  end

  defp end_carried(%Context{confirmation_id: id} = ctx) when is_binary(id) and id != "" do
    _withdrawn = Authz.withdraw(ctx)
    :ok
  end

  defp end_carried(%Context{}), do: :ok

  defp check_field_names(entry, fields) do
    declared = decode_list(entry.field_names, "field_names")
    provided = Enum.sort(Map.keys(fields))

    if provided == declared do
      :ok
    else
      {:error, :field_names_changed}
    end
  end

  # `Sanctum.Cipher.encrypt/3` raises rather than returning errors — boot
  # validates the keyring, so a raise here is a mid-flight misconfiguration
  # (a rotated-away label, a truncated key). The request path answers with
  # a typed refusal instead of a bare MatchError taking the caller down.
  defp seal(instance, json, aad) do
    Sanctum.Cipher.encrypt(instance, json, aad)
  rescue
    e ->
      Logger.error("[Sanctum.Vault] sealing failed: #{Prima.LogFilter.exception_message(e)}")
      {:error, :seal_failed}
  end

  # The AAD's athanor is the CALLER's, not the row's. The facade has
  # already refused any row outside the caller's athanor, and binding the
  # ciphertext to the caller's tenant means a row that reached a foreign
  # context by any path fails to unseal rather than decrypting under the
  # tenant it brought with it.
  defp unseal(%Context{} = ctx, entry) do
    aad = CipherAAD.vault_entry(Context.athanor!(ctx), entry.id, entry.provider_hint)

    with sealed when is_binary(sealed) <- entry.sealed_payload,
         {:ok, plaintext} <- Sanctum.Cipher.decrypt(ctx.instance, sealed, aad) do
      Payload.decode(plaintext)
    else
      _ -> {:error, :unseal_failed}
    end
  end

  # What the rotated payload's oauth block becomes. A supplied bundle wins;
  # otherwise the current bundle is kept whole — rotating the secret fields
  # must not silently revoke a live grant.
  defp rotation_oauth(current, nil), do: {:ok, current["oauth"]}
  defp rotation_oauth(_current, oauth) when is_map(oauth), do: {:ok, oauth}

  # Total, like every validator here: a non-map :oauth is a typed refusal,
  # not a FunctionClauseError out of a public API.
  defp rotation_oauth(_current, _oauth),
    do: {:error, "oauth must be an object when supplied"}

  defp put_change(changes, key, params, encoder) do
    case Map.fetch(params, key) do
      {:ok, value} -> Map.put(changes, key, encoder.(value))
      :error -> changes
    end
  end

  defp encode_optional_map(nil), do: nil
  defp encode_optional_map(map) when is_map(map), do: Jason.encode!(map)

  defp encode_optional_list(nil), do: nil
  defp encode_optional_list(list) when is_list(list), do: Jason.encode!(list)

  defp decode_list(nil, _field), do: []

  defp decode_list(json, field) when is_binary(json) do
    case decode_stored(json, [], field) do
      list when is_list(list) -> Enum.sort(Enum.filter(list, &is_binary/1))
      _ -> []
    end
  end

  # A stored JSON column that does not decode reads as its default. The
  # line names the column and its size, never its bytes. `decode_list/2`
  # answers nil itself.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Sanctum.Vault] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end

  # A rotation moves no digest and blocks nothing, so no share is written:
  # the entry's active shares are read after the commit, under the owner's
  # own actor, and each announces it. A read that fails costs the
  # announcement, never the committed rotation.
  defp announce_rotated(ctx, entry_id) do
    case Arca.Shares.list(Context.actor(ctx)) do
      {:ok, shares} ->
        ids = for %{id: id, vault_entry_id: ^entry_id, status: "active"} <- shares, do: id
        Sanctum.Shares.announce_each(ctx.instance, ctx, :rotated, ids)

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.Vault] the shares of a rotated entry were not announced: " <>
            Prima.LoggerContext.shape(reason)
        )
    end
  end

  # One announcement, two topics: the athanor's own, and a deliberately
  # global one (the "sanctum:sessions" precedent) so singletons that
  # cannot know every tenant topic — the tool servers' reconciler — still
  # see every mutation. Both are the host bridge's to broadcast.
  defp broadcast(ctx, entry_id, verb, %{name: _} = meta) do
    meta = Map.merge(meta, standing(Context.actor(ctx), entry_id))

    Sanctum.Telemetry.vault_entry_changed(
      ctx.instance,
      Context.athanor!(ctx),
      entry_id,
      verb,
      meta
    )
  end

  @doc """
  What a canvas reads of an entry's standing (`vault.changes`), read after
  the write that moved it committed: `%{type, status}`, its credential
  kind and `"fine"` or `"needs_reauthorisation"`, or both nil for an entry
  that no longer stands (revoked, tombstoned, deleted or unread), which a
  reader drops. Never a value, a field, a destination or a last use.
  """
  @spec standing(Prima.Actor.t(), String.t()) :: %{
          type: String.t() | nil,
          status: String.t() | nil
        }
  def standing(%Prima.Actor{} = actor, entry_id) when is_binary(entry_id) do
    case Arca.VaultStorage.get(actor, entry_id) do
      {:ok, row} -> stream_view(row)
      _gone_or_unread -> %{type: nil, status: nil}
    end
  end

  @doc """
  The entries a canvas reads (`vault.changes`' current state): every
  standing entry of the caller's athanor by `name`, `type` and `status`
  (`standing/2`), and no other.
  """
  @spec standing_entries(Context.t()) ::
          {:ok, [%{name: String.t(), type: String.t(), status: String.t()}]} | {:error, term()}
  def standing_entries(%Context{} = ctx) do
    with {:ok, rows} <- Arca.VaultStorage.list(Context.actor(ctx)) do
      standing =
        for row <- rows,
            %{status: status} = view = stream_view(row),
            status != nil,
            do: Map.put(view, :name, row.name)

      {:ok, standing}
    end
  end

  # An active entry is fine; one that waits for its owner to authorize it
  # again or rotate it needs reauthorisation; any other stands no more.
  defp stream_view(%{kind: kind, status: "active"}), do: %{type: kind, status: "fine"}

  defp stream_view(%{kind: kind, status: "needs_reauth"}),
    do: %{type: kind, status: "needs_reauthorisation"}

  defp stream_view(_row), do: %{type: nil, status: nil}
end
