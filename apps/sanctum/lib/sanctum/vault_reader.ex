# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.VaultReader do
  @moduledoc """
  Read a vault entry's credential material for a run, and nothing else.

  ## The chosen entry

  A run's credential line uses the entry its person's answer chose
  (`Prima.Question.Line`), checked for this use, every check failing
  closed before anything is unsealed:

  1. the entry exists in the tenant of the context's actor and is
     `active` (`chosen/3`): one deleted or revoked since the answer asks
     its line again;
  2. it fits the need (`fits?/2`): its provider hint is the need's
     provider, it holds the fields the need reads (`field_map/2`), and an
     OAuth entry holds exactly the need's scopes;
  3. for a secret (`secret/3`) or a token (`token/3`) handed to the run,
     the entry is disclosed (an attach-only entry's material is never
     handed to a reagent, `:disclosure_refused`), its provider hint is
     the one the need names, and its scopes are the need's;
  4. the payload unseals under the entry's AEAD (a tampered pointer fails
     decrypt), and every mapped field is present in it: the whole read is
     refused, never a partial projection.

  An attached request's value is decided by `Sanctum.Attach`, which reads
  an own entry through `chosen/3` and `open/2`, and a share through
  `Sanctum.Shares`, which unseals its source at the digest it read
  (`load_and_unseal/2`).

  ## By name

  An external MCP server's credentials are named by its definition. An
  http server's header entry is read with `unseal_for/4`, held to the
  entry's destination, and a stdio backend's env entry with
  `unseal_disclosed/3`, held to its disclosure; each refuses before
  anything is unsealed.

  Both read only the athanor's own entries by name
  (`Arca.VaultStorage.get_by_name/2`): a name resolves an entry of the
  athanor the definition is in, and no other. A share's source is never
  named by a definition: it is another athanor's entry, reached only
  through the share a person's answer chose, so a name only another
  athanor's entry carries is not found, and that entry is neither
  unsealed nor used.

  ## The payload

  The sealed payload (`Sanctum.Vault.Payload`) carries the material
  itself: secret fields resolve from the sealed `fields` map, OAuth tokens
  dispense through `Sanctum.Vault.OAuth` with refresh single-flighted per
  entry. An OAuth `projection.scopes` is enforced at dispense: the
  requested scopes must be exactly the ones the entry was authorized for,
  and a projection naming fewer is refused, never answered the entry's
  broader token (`Sanctum.Vault.OAuth.dispense/5`).
  """

  require Logger

  alias Sanctum.CipherAAD
  alias Sanctum.Context
  alias Prima.JCS

  @typedoc """
  What `revisions/3` answers for an active entry: the payload revision a
  rotation moves, and the binding digest a rebind moves.
  """
  @type revision :: {non_neg_integer(), String.t() | nil}

  @type error ::
          :anonymous_denied
          | :not_found
          | {:entry_unavailable, String.t()}
          | :binding_mismatch
          | :destination_mismatch
          | :disclosure_refused
          | :connection_not_granted
          | :unseal_failed
          | {:invalid_payload, atom() | tuple()}
          | {:provider_mismatch, String.t()}
          | {:scope_projection_unsatisfiable, [String.t()]}
          | :scope_not_attenuable
          | :no_oauth_material
          | :corrupt
          | {:missing_field, String.t()}
          | term()

  # ---------------------------------------------------------------------------
  # The chosen entry
  # ---------------------------------------------------------------------------

  @typedoc """
  A credential need as a run's edge declares it, unbound
  (`Prima.Authority.Blob.Edge.need/0`): the provider its type names, the
  fields the reagent reads it by, the OAuth scopes and its attach rule.
  """
  @type need :: Prima.Authority.Blob.Edge.need()

  @typedoc """
  What a fit reads of a need (`fit/3`): its provider, the fields the
  reagent reads it by and its OAuth scopes. A declared need is one; so is
  the card's view of a manifest's need (`Sanctum.Questions`).
  """
  @type fit_need :: %{
          required(:provider) => String.t(),
          required(:fields) => [String.t()],
          required(:scopes) => [String.t()],
          optional(atom()) => term()
        }

  @doc """
  Whether the vault entry `entry` serves the credential need `need` on a
  line of `kind` (`:credential`, the default, or `:secret`): `:ok` when it
  holds the fields the need reads (`field_map/2` names a map) and, for an
  OAuth need, one naming scopes, exactly its scopes, since a token is
  dispensed for every scope the entry holds and never fewer
  (`Sanctum.Vault.OAuth.dispense/5`); else `{:error, :entry_unfit}`. Its
  provider hint is held to the need's provider only where material is
  dispensed for a provider, an OAuth need and a secret line (`{:error,
  {:provider_mismatch, provider}}`); elsewhere the hint only ranks the
  entries a card offers (`Sanctum.Questions`), and the entry's kind and
  destination are decided against the need its release declares. `entry`
  is an athanor's own entry as the store holds it, its lists stored as
  JSON text, or a share's view (`Sanctum.Shares`), its lists decoded. The
  one reading of a fit: a credential line's entries, its answer's entry
  and the attach all decide by it.
  """
  @spec fit(map(), fit_need(), :credential | :secret) ::
          :ok | {:error, :entry_unfit | {:provider_mismatch, String.t()}}
  def fit(entry, %{provider: provider, scopes: scopes} = need, kind \\ :credential)
      when kind in [:credential, :secret] do
    cond do
      field_map(entry, need) == nil ->
        {:error, :entry_unfit}

      scopes != [] and Enum.sort(Enum.uniq(scopes)) != stored_list(entry, :oauth_scopes) ->
        {:error, :entry_unfit}

      (kind == :secret or scopes != []) and not labelled?(entry, provider) ->
        {:error, {:provider_mismatch, provider}}

      true ->
        :ok
    end
  end

  @doc "Whether `fit/3` answers `:ok`."
  @spec fits?(map(), fit_need(), :credential | :secret) :: boolean()
  def fits?(entry, need, kind \\ :credential), do: fit(entry, need, kind) == :ok

  defp labelled?(entry, provider) do
    hint = Map.get(entry, :provider_hint)
    is_binary(hint) and hint != "" and hint == provider
  end

  @doc """
  The field map of `need` over the fields `entry` holds: each field the
  need reads to itself when the entry holds every one, or the need's one
  field to the entry's one field, else nil. A need reading no field (an
  OAuth need's) maps none.
  """
  @spec field_map(map(), fit_need()) :: %{optional(String.t()) => String.t()} | nil
  def field_map(entry, %{fields: need_fields}) do
    held = stored_list(entry, :field_names)

    cond do
      Enum.all?(need_fields, &(&1 in held)) -> Map.new(need_fields, &{&1, &1})
      match?({[_], [_]}, {need_fields, held}) -> %{hd(need_fields) => hd(held)}
      true -> nil
    end
  end

  @doc """
  The athanor's own entry `entry_id` a person's answer chose for `need`,
  read for a run's credential line: the context actor's, active and
  fitting the need on a line of `kind` (`fit/3`), its material read only
  by the module that asks. Nothing is unsealed. An entry the store does
  not hold is `{:error, :not_found}`, one not active `{:error,
  {:entry_unavailable, status}}`, and one that does not fit `fit/3`'s
  refusal: each asks its line again. A store that could not answer is
  `{:error, :unavailable}`.
  """
  @spec chosen(Context.t(), String.t(), need(), :credential | :secret) ::
          {:ok, map()} | {:error, error()}
  def chosen(%Context{} = ctx, entry_id, need, kind \\ :credential)
      when is_binary(entry_id) and is_map(need) do
    case Arca.VaultStorage.get(Context.actor(ctx), entry_id) do
      {:ok, entry} ->
        with :ok <- check_status(entry),
             :ok <- fit(entry, need, kind),
             do: {:ok, entry}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  @doc """
  The secret fields of the athanor's own entry `entry_id`, chosen for
  `need`, keyed by the fields the reagent reads: the entry as `chosen/3`
  reads it for a secret line, so its provider hint is the need's,
  disclosed (an attach-only entry is `{:error,
  :disclosure_refused}`), then unsealed and
  projected through `field_map/2`. A mapped field the material lacks is
  `{:error, {:missing_field, name}}`, never a partial projection. A share
  is never read here: its material never crosses as bytes.
  """
  @spec secret(Context.t(), String.t(), need()) ::
          {:ok, %{String.t() => String.t()}} | {:error, error()}
  def secret(%Context{} = ctx, entry_id, need) when is_binary(entry_id) and is_map(need) do
    with {:ok, entry} <- chosen(ctx, entry_id, need, :secret),
         :ok <- check_disclosed(entry),
         {:ok, payload} <- open(ctx, entry) do
      resolve_secrets(ctx, entry, payload, field_map(entry, need))
    end
  end

  @doc """
  An OAuth access token from the athanor's own entry `entry_id`, chosen
  for `need`, an OAuth need naming its scopes (`{:error,
  :no_oauth_material}` for one naming none): the entry as `chosen/4` reads
  it, so its provider hint is the need's provider and its scopes the
  need's, disclosed and its scopes projected (`check_disclosed`,
  `check_scope_projection`), each decided before anything is unsealed;
  then the token `Sanctum.Vault.OAuth.dispense/5` answers for those scopes.
  """
  @spec token(Context.t(), String.t(), need()) :: {:ok, String.t()} | {:error, error()}
  def token(%Context{} = ctx, entry_id, %{scopes: [_ | _]} = need) when is_binary(entry_id) do
    with {:ok, entry} <- chosen(ctx, entry_id, need),
         :ok <- check_disclosed(entry),
         :ok <- check_scope_projection(entry, %{projection: %{scopes: need.scopes}}),
         {:ok, payload} <- open(ctx, entry) do
      resolve_oauth(ctx, entry, payload, %{projection: %{scopes: need.scopes}}, need.provider)
    end
  end

  def token(%Context{}, _entry_id, _need), do: {:error, :no_oauth_material}

  @doc false
  # The chosen entry's material, unsealed under the context actor's AEAD,
  # its use recorded once it opened; shared with `Sanctum.Attach`, which
  # decides first whether it may leave.
  @spec open(Context.t(), map()) :: {:ok, map()} | {:error, error()}
  def open(%Context{} = ctx, entry) do
    actor = Context.actor(ctx)

    with {:ok, payload} <- unseal_material(actor, entry) do
      Arca.VaultStorage.touch_last_used(actor, entry.id)
      {:ok, payload}
    end
  end

  # A stored list as a sorted list: an own entry's JSON text, or a share
  # view's decoded list.
  defp stored_list(entry, key) do
    case Map.get(entry, key) do
      list when is_list(list) -> list |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()
      text -> text |> decode_list(Atom.to_string(key)) |> Enum.uniq()
    end
  end

  @doc """
  Unseal by name the entry an http server's header sends to `url`,
  returning `%{field => value}`.

  For the external MCP servers' credentials: a `vault:<name>` template in
  an http server's headers maps to a single-field entry, and the binding
  is the server definition itself, which only an interactive session
  writes (`mcp_servers.create` and `update` declare `consent:
  :interactive`). No binding-digest check and no projection; the caller
  enforces its own single-value policy. This is host code, not guest code.

  Fails closed on a missing, non-`active` or unreadable entry, and
  answers `{:error, :destination_mismatch}` before anything is unsealed
  when the entry's destination does not admit a `POST` to `url`
  (`destination_admits?/2`), so a definition edited to point elsewhere
  carries nothing there.
  """
  @spec unseal_for(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, error()}
  def unseal_for(instance, athanor_id, name, url)
      when is_binary(athanor_id) and is_binary(name) and is_binary(url) do
    actor = tenant_actor(instance, athanor_id)

    with {:ok, entry} <- Arca.VaultStorage.get_by_name(actor, name),
         :ok <- check_status(entry),
         :ok <- check_destination(entry, url) do
      unseal_fields(actor, entry)
    end
  end

  @doc """
  Unseal by name the entry a stdio backend's environment reads, returning
  `%{field => value}`.

  The same host-side read as `unseal_for/4`, for a `vault:<name>` template
  in a stdio backend's env: an environment hands the value to the process
  it starts, so only a disclosed entry is read, and an attach-only one
  answers `{:error, :disclosure_refused}` before anything is unsealed.
  Fails closed on a missing, non-`active` or unreadable entry.
  """
  @spec unseal_disclosed(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, error()}
  def unseal_disclosed(instance, athanor_id, name)
      when is_binary(athanor_id) and is_binary(name) do
    actor = tenant_actor(instance, athanor_id)

    with {:ok, entry} <- Arca.VaultStorage.get_by_name(actor, name),
         :ok <- check_status(entry),
         :ok <- check_disclosed(entry) do
      unseal_fields(actor, entry)
    end
  end

  @doc false
  # Whether `entry`'s stored destination admits a `POST` to `url`, the one
  # method Streamable HTTP sends. The stored text is read back through the
  # grammar, so a row whose destination does not read admits nothing.
  # `Sanctum.Vault.destination_matches?/3` asks the same question of a
  # definition before it is stored.
  @spec destination_admits?(map(), String.t()) :: boolean()
  def destination_admits?(entry, url) when is_binary(url) do
    with text when is_binary(text) <- Map.get(entry, :destination),
         {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      Prima.Destination.matches?(destination, URI.parse(url), "POST")
    else
      _ -> false
    end
  end

  defp check_destination(entry, url) do
    if destination_admits?(entry, url), do: :ok, else: {:error, :destination_mismatch}
  end

  # A by-name read records its use only once the material opened.
  defp unseal_fields(actor, entry) do
    case unseal_material(actor, entry) do
      {:ok, %{"fields" => fields}} ->
        Arca.VaultStorage.touch_last_used(actor, entry.id)
        {:ok, fields}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The revision token of each named entry of `athanor_id`, metadata only:
  nothing is unsealed and no use is recorded.

  An active entry answers `{payload_rev, binding_digest}` — its payload
  revision, which a rotation moves, paired with the binding digest derived
  from its binding fields, which a rebind moves — so the token changes on
  either. One that is missing, tombstoned or otherwise not `active`
  answers `:inactive`. A holder of material resolved by name
  (`unseal_for/4`, `unseal_disclosed/3`) compares these with the tokens it
  resolved under, so a rotation, rebind or revocation whose announcement
  never reached it is still found. A store that cannot answer refuses whole, so an outage
  never reads as a changed credential.
  """
  @spec revisions(Prima.Instance.t(), String.t(), [String.t()]) ::
          {:ok, %{String.t() => revision() | :inactive}} | {:error, term()}
  def revisions(instance, athanor_id, names) when is_binary(athanor_id) and is_list(names) do
    actor = tenant_actor(instance, athanor_id)

    names
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn name, {:ok, acc} ->
      case Arca.VaultStorage.get_by_name(actor, name) do
        {:ok, %{status: "active"} = entry} ->
          {:cont, {:ok, Map.put(acc, name, revision(entry))}}

        {:ok, _not_active} ->
          {:cont, {:ok, Map.put(acc, name, :inactive)}}

        {:error, :not_found} ->
          {:cont, {:ok, Map.put(acc, name, :inactive)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # A binding whose fields cannot be read derives no digest; the token
  # still moves with the payload, and a later readable binding moves it.
  defp revision(entry) do
    case binding_digest(entry) do
      {:ok, digest} -> {entry.payload_rev, digest}
      {:error, _} -> {entry.payload_rev, nil}
    end
  end

  @doc """
  Derive an entry's binding digest from its binding fields.

  `JCS` over the provider hint, sorted field names, endpoints, scopes, the
  destination (`Prima.Destination`'s canonical map) and whether the entry
  is attach-only — the identity of *what this credential talks to and how
  it leaves*, excluding the material (a rotation moves no digest) and
  including everything a rebind edit would change. An entry whose
  destination is absent or outside the grammar, or whose disclosure is not
  a boolean, derives no digest (`{:error, :invalid_binding}`): there is no
  reading of one without them.
  """
  @spec binding_digest(Arca.VaultStorage.entry() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def binding_digest(entry) do
    with {:ok, destination} <- binding_destination(Map.get(entry, :destination)),
         attach_only when is_boolean(attach_only) <- Map.get(entry, :attach_only) do
      input = %{
        "provider_hint" => entry.provider_hint || "",
        "field_names" => decode_list(entry.field_names, "field_names"),
        "oauth_endpoints" => decode_map(entry.oauth_endpoints, "oauth_endpoints"),
        "oauth_scopes" => decode_list(entry.oauth_scopes, "oauth_scopes"),
        "destination" => destination,
        "attach_only" => attach_only
      }

      JCS.hash(input)
    else
      _ -> {:error, :invalid_binding}
    end
  end

  # The destination a digest covers: the stored canonical text read back
  # through the grammar, so a hand-edited row cannot hash as another.
  defp binding_destination(text) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      {:ok, Prima.Destination.to_map(destination)}
    else
      _ -> {:error, :invalid_binding}
    end
  end

  defp binding_destination(_absent), do: {:error, :invalid_binding}

  @doc false
  # The read of a share's source, for `Sanctum.Shares`: the entry
  # `entry_id` under the context's actor (the share's owner's), active, at
  # `binding_digest`, the digest the share's checks just read, unsealed
  # under its AEAD and its use recorded. Whether its material may leave,
  # and to whom, is the caller's to decide first.
  @spec load_and_unseal(Context.t(), %{entry_id: String.t(), binding_digest: String.t()}) ::
          {:ok, Arca.VaultStorage.entry(), map()} | {:error, error()}
  def load_and_unseal(%Context{} = ctx, %{entry_id: entry_id} = resource) do
    actor = Context.actor(ctx)

    with {:ok, entry} <- Arca.VaultStorage.get(actor, entry_id),
         :ok <- check_status(entry),
         :ok <- check_binding(entry, resource),
         {:ok, payload} <- unseal_material(actor, entry) do
      Arca.VaultStorage.touch_last_used(actor, entry.id)
      {:ok, entry, payload}
    end
  end

  # A secret or token handed to a reagent and a by-name env read handed to
  # a backend's process: an attach-only entry's material never leaves
  # either way, so it is refused before it is unsealed.
  defp check_disclosed(%{attach_only: false}), do: :ok
  defp check_disclosed(_entry), do: {:error, :disclosure_refused}

  defp check_status(%{status: "active"}), do: :ok
  defp check_status(%{status: status}), do: {:error, {:entry_unavailable, status}}

  defp check_binding(entry, %{binding_digest: expected}) when is_binary(expected) do
    case binding_digest(entry) do
      {:ok, derived} ->
        if Plug.Crypto.secure_compare(derived, expected) do
          :ok
        else
          Logger.warning(
            "[Sanctum.VaultReader] binding digest mismatch for entry #{entry.id} — " <>
              "the entry was rebound since its digest was read"
          )

          {:error, :binding_mismatch}
        end

      {:error, _} ->
        {:error, :binding_mismatch}
    end
  end

  defp check_binding(_entry, _resource), do: {:error, :binding_mismatch}

  # The AAD's athanor is the context actor's, taken from the actor that
  # read the row and never from the row itself: the caller's own, or the
  # owner's for a share, whose context `Sanctum.Shares` derives from the
  # share the caller's answer chose. The facade has already refused any
  # row outside that athanor, and binding the ciphertext to the reader's
  # tenant means a row that reached a foreign context by any path fails to
  # unseal instead of decrypting under the tenant it brought with it.
  defp unseal_material(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %{sealed_payload: sealed} = entry
       )
       when is_binary(sealed) do
    aad = CipherAAD.vault_entry(athanor_id, entry.id, entry.provider_hint)

    case Sanctum.Cipher.decrypt(actor, sealed, aad) do
      {:ok, plaintext} -> Sanctum.Vault.Payload.decode(plaintext)
      {:error, _} -> {:error, :unseal_failed}
    end
  end

  defp unseal_material(%Prima.Actor{}, _entry), do: {:error, :unseal_failed}

  # The one place a bare athanor becomes an actor, and it is inside the
  # layer that owns tenancy. `unseal_for/4`, `unseal_disclosed/3` and
  # `revisions/3` are reached by host-side callers that hold a resolved
  # tenant and no context — an external MCP server resolving a
  # `vault:<name>` template — so what they get is the narrowest actor
  # there is: this athanor, no person, athanor scope, no system authority.
  # Nothing here widens a caller; it names the tenant it was already given.
  defp tenant_actor(%Prima.Instance{} = instance, athanor_id)
       when is_binary(athanor_id) and athanor_id != "" do
    %Prima.Actor{instance: instance, athanor_id: athanor_id}
  end

  # ---------------------------------------------------------------------------
  # Secret material
  # ---------------------------------------------------------------------------

  # Every mapped entry field must be in the material: a partial projection
  # would hand the guest less than its need reads without saying so, so
  # the first absent one (by the reagent's field, in sorted order) refuses
  # the whole read.
  defp resolve_secrets(_ctx, _entry, %{"fields" => material}, fields) do
    fields
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {name, entry_field}, {:ok, acc} ->
      case Map.fetch(material, entry_field) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, name, value)}}
        :error -> {:halt, {:error, {:missing_field, name}}}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # OAuth
  # ---------------------------------------------------------------------------

  # A projection asking for scopes the entry was never authorized for is
  # unsatisfiable and refused, never silently served with a broader token.
  # One asking for fewer than the entry holds is the dispense's to refuse
  # (`Sanctum.Vault.OAuth.dispense/5`).
  defp check_scope_projection(entry, %{projection: %{scopes: scopes}}) do
    case scopes -- decode_list(entry.oauth_scopes, "oauth_scopes") do
      [] -> :ok
      missing -> {:error, {:scope_projection_unsatisfiable, Enum.sort(missing)}}
    end
  end

  defp resolve_oauth(%Context{} = ctx, entry, payload, resource, provider) do
    case payload["oauth"] do
      %{} = oauth ->
        Sanctum.Vault.OAuth.dispense(
          Context.actor(ctx),
          entry,
          oauth,
          provider,
          resource.projection.scopes
        )

      _ ->
        {:error, :no_oauth_material}
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp decode_list(nil, _field), do: []

  defp decode_list(json, field) when is_binary(json) do
    case decode_stored(json, [], field) do
      list when is_list(list) -> Enum.sort(Enum.filter(list, &is_binary/1))
      _ -> []
    end
  end

  defp decode_map(nil, _field), do: %{}

  defp decode_map(json, field) when is_binary(json) do
    case decode_stored(json, %{}, field) do
      %{} = map -> map
      _ -> %{}
    end
  end

  # A stored JSON column that does not decode reads as its default. The
  # line names the column and its size, never its bytes. `decode_list/2`
  # and `decode_map/2` answer nil themselves.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Sanctum.VaultReader] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end
end
