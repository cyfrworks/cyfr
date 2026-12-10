# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Attach do
  @moduledoc """
  Decide the value CYFR attaches to one request a reagent makes under a
  credential need, and hand it to the control plane's transport
  (`Opus.Host.AttachedFetch`), which alone holds it.

  ## The chosen entry

  A credential line's entry is the one the person's answer chose: an
  own entry or a share (`t:choice/0`). `check/4` holds it to this use
  (the order of a guarded call's step 3) and `attach/5` decides the value,
  checking it again, nothing touched before a check that refuses:

    1. the need is attached (a disclose-only need, one with no attach
       rule, is `:connection_not_granted`) and names one value
       (`{:ambiguous, [need]}` otherwise): an OAuth need, which names its
       `scopes`, the token dispensed for them; any other, the one field it
       reads;
    2. the entry: an athanor's own entry, active and fitting the need
       (`Sanctum.VaultReader.chosen/3`), then its destination against the
       request; or a share offered to the run's recipient (`recipient`,
       the person the run's questions ask: a webhook's run uses its
       creator's offer), active, its owner standing and its source fitting
       the need, held to the source's destination and caps before it
       unseals (`Sanctum.Shares.attach_value/5`). A share offers no token,
       so an OAuth need of one attaches nothing (`:no_oauth_material`);
    3. the material: an own entry unsealed (`Sanctum.VaultReader.open/2`)
       and its field read, or its token dispensed by
       `Sanctum.Vault.OAuth.dispense/5` for the need's scopes.

  An entry deleted, revoked or no longer fitting since the answer is
  refused (`:not_found`, `{:entry_unavailable, status}`, `:entry_unfit`),
  and the line asks again. The answer's `masking` lists the value's raw
  form, which the caller joins to the attempt's masking set. The value is
  never logged and no refusal names it.

  ## The consent edge

  `resolve/5` decides the value of an edge's bound vault resource, held
  to the binding's lifetime (`lifetime/3`), as a consent bound it.
  """

  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Sanctum.Context
  alias Sanctum.VaultReader

  @typedoc """
  What the attempt knows of its own run: its root execution, and the
  profile and consent it is pinned to.
  """
  @type facts :: %{
          required(:root_execution_id) => String.t(),
          required(:profile_id) => String.t() | nil,
          required(:consent_id) => String.t() | nil
        }

  @typedoc "The request a value is attached to: its URI and method."
  @type request :: %{uri: URI.t(), method: String.t()}

  @typedoc """
  The value to attach, the rule it is attached by, and the raw forms the
  caller masks every answer and event against.
  """
  @type answer :: %{
          value: String.t(),
          attach: Prima.Manifest.Needs.attach(),
          masking: [String.t()]
        }

  @typedoc """
  The entry a person's answer to a credential line chose: an own entry of
  the run's athanor by id, or a share by id.
  """
  @type choice :: {:entry, String.t()} | {:share, String.t()}

  @typedoc """
  What `check/4` answers of the chosen entry: where it may be sent, and
  whether it is the athanor's own or a share.
  """
  @type checked :: %{destination: Prima.Destination.t(), source: :own | :share}

  @doc """
  Hold the chosen entry to this use, without using it: an own entry
  active and fitting `need` (`Sanctum.VaultReader.chosen/3`), or a share
  offered to `recipient` now, its owner standing and its source active
  and fitting `need` (`Sanctum.Shares.usable/3`). Answers the entry's
  destination, which bounds every request it is attached to. Nothing is
  unsealed and no use is counted. A refusal asks the line again.
  """
  @spec check(Context.t(), String.t(), Edge.need(), choice()) ::
          {:ok, checked()} | {:error, term()}
  def check(%Context{} = ctx, _recipient, need, {:entry, entry_id})
      when is_map(need) and is_binary(entry_id) do
    with {:ok, entry} <- VaultReader.chosen(ctx, entry_id, need),
         {:ok, destination} <- destination(entry) do
      {:ok, %{destination: destination, source: :own}}
    end
  end

  def check(%Context{} = ctx, recipient, need, {:share, share_id})
      when is_binary(recipient) and is_map(need) and is_binary(share_id) do
    with {:ok, view} <- Sanctum.Shares.usable(ctx, share_id, recipient),
         :ok <- fits(view, need),
         {:ok, destination} <- destination(view) do
      {:ok, %{destination: destination, source: :share}}
    end
  end

  @doc """
  The value the chosen entry attaches to `request` for the need `name`,
  declared as `need`, as the module doc orders it, or why not. `recipient`
  is the person the run's questions ask, whose offer a share is read
  under.
  """
  @spec attach(Context.t(), String.t(), {String.t(), Edge.need()}, choice(), request()) ::
          {:ok, answer()} | {:error, term()}
  def attach(%Context{} = ctx, recipient, {name, need}, choice, %{uri: %URI{}} = request)
      when is_binary(recipient) and is_binary(name) and is_map(need) do
    with {:ok, rule} <- attach_rule(need),
         {:ok, take} <- take(name, need) do
      case {choice, take} do
        {{:entry, entry_id}, take} when is_binary(entry_id) ->
          own(ctx, entry_id, need, take, request, rule)

        {{:share, _share_id}, :token} ->
          {:error, :no_oauth_material}

        {{:share, share_id}, {:field, need_field}} when is_binary(share_id) ->
          with {:ok, value} <-
                 Sanctum.Shares.attach_value(
                   ctx,
                   share_id,
                   recipient,
                   request,
                   {need_field, need}
                 ) do
            {:ok, %{value: value, attach: rule, masking: [value]}}
          end
      end
    end
  end

  # A disclose-only need is read by its reagent, never attached.
  defp attach_rule(%{attach: %{} = rule}), do: {:ok, rule}
  defp attach_rule(_need), do: {:error, :connection_not_granted}

  # What fills the rule's `{value}`, decided on the need alone.
  defp take(_name, %{scopes: [_ | _]}), do: {:ok, :token}
  defp take(_name, %{fields: [field]}), do: {:ok, {:field, field}}
  defp take(name, _need), do: {:error, {:ambiguous, [name]}}

  defp own(ctx, entry_id, need, take, request, rule) do
    with {:ok, entry} <- VaultReader.chosen(ctx, entry_id, need),
         :ok <- inside(entry, request),
         {:ok, payload} <- VaultReader.open(ctx, entry),
         {:ok, value} <- own_value(ctx, entry, payload, take, need) do
      {:ok, %{value: value, attach: rule, masking: [value]}}
    end
  end

  defp own_value(_ctx, entry, payload, {:field, need_field}, need) do
    entry_field = Map.fetch!(VaultReader.field_map(entry, need), need_field)
    field_value(payload, {:field, need_field, entry_field})
  end

  # An OAuth entry serves the provider it names, which its fit held to
  # the need's.
  defp own_value(ctx, entry, %{"oauth" => %{} = oauth}, :token, need),
    do: Sanctum.Vault.OAuth.dispense(Context.actor(ctx), entry, oauth, need.provider, need.scopes)

  defp own_value(_ctx, _entry, _payload, :token, _need), do: {:error, :no_oauth_material}

  defp fits(view, need),
    do: if(VaultReader.fits?(view, need), do: :ok, else: {:error, :entry_unfit})

  # The destination an entry's stored text or a share view's map reads
  # back as, through the grammar.
  defp destination(%{destination: text}) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      {:ok, destination}
    else
      _unreadable -> {:error, :destination_mismatch}
    end
  end

  defp destination(%{destination: %{} = map}) do
    case Prima.Destination.from_map(map) do
      {:ok, destination} -> {:ok, destination}
      {:error, _unreadable} -> {:error, :destination_mismatch}
    end
  end

  defp destination(_entry), do: {:error, :destination_mismatch}

  @doc """
  The value the vault resource `vault` attaches to `request` for the need
  `need`, as a consent bound it, or why not.
  """
  @spec resolve(Context.t(), Edge.vault() | nil, String.t(), request(), facts()) ::
          {:ok, answer()} | {:error, term()}
  def resolve(%Context{} = ctx, vault, need, %{uri: %URI{}, method: method} = request, facts)
      when is_binary(need) and is_binary(method) and is_map(facts) do
    case vault do
      %{entry_id: _, attach: %{}} -> bound(ctx, vault, request, facts)
      _unbound_or_disclose_only -> {:error, :connection_not_granted}
    end
  end

  # ---------------------------------------------------------------------------
  # A bound entry
  # ---------------------------------------------------------------------------

  defp bound(ctx, vault, request, facts) do
    with {:ok, take} <- one_take(vault),
         :ok <- lifetime(ctx, vault, facts) do
      case vault do
        %{scope: "share"} -> share(ctx, vault, take, request)
        %{scope: "athanor"} -> athanor(ctx, vault, take, request)
        _other_scope -> {:error, :connection_not_granted}
      end
    end
  end

  # What fills the rule's `{value}`, decided on the projection alone.
  defp one_take(%{projection: %{scopes: [_ | _]}}), do: {:ok, :token}

  defp one_take(%{projection: %{fields: fields}}) when map_size(fields) == 1 do
    [{need_field, entry_field}] = Map.to_list(fields)
    {:ok, {:field, need_field, entry_field}}
  end

  defp one_take(vault), do: {:error, {:ambiguous, [Map.get(vault, :binding_key)]}}

  defp athanor(ctx, vault, take, request) do
    with {:ok, entry, payload} <- VaultReader.load_and_unseal(ctx, vault),
         :ok <- inside(entry, request),
         {:ok, value} <- athanor_value(ctx, entry, payload, take, vault) do
      {:ok, %{value: value, attach: vault.attach, masking: [value]}}
    end
  end

  defp athanor_value(_ctx, _entry, payload, {:field, _need_field, _entry_field} = take, _vault),
    do: field_value(payload, take)

  # An OAuth entry serves the provider it names and none other; one naming
  # none serves nothing.
  defp athanor_value(ctx, entry, %{"oauth" => %{} = oauth}, :token, vault) do
    case entry.provider_hint do
      hint when is_binary(hint) and hint != "" ->
        Sanctum.Vault.OAuth.dispense(
          Context.actor(ctx),
          entry,
          oauth,
          hint,
          vault.projection.scopes
        )

      _none ->
        {:error, {:provider_mismatch, ""}}
    end
  end

  defp athanor_value(_ctx, _entry, _payload, :token, _vault), do: {:error, :no_oauth_material}

  # A share is its owner's entry, reached through the share the consent
  # names: the digest the consent approved travels into the resolution,
  # which answers the one field the projection reads and nothing else of
  # the material. A share offers no token.
  defp share(_ctx, _vault, :token, _request), do: {:error, :no_oauth_material}

  defp share(ctx, %{entry_id: share_id, binding_digest: approved} = vault, take, request)
       when is_binary(approved) do
    with {:ok, value} <- Sanctum.Shares.resolve(ctx, share_id, approved, request, take) do
      {:ok, %{value: value, attach: vault.attach, masking: [value]}}
    end
  end

  defp share(_ctx, _vault, _take, _request), do: {:error, :binding_went_stale}

  # The entry field the map names, refused by the reagent's own name.
  defp field_value(%{"fields" => fields}, {:field, need_field, entry_field}) do
    case Map.fetch(fields, entry_field) do
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _absent -> {:error, {:missing_field, need_field}}
    end
  end

  # The request inside the destination a resource or an entry names: the
  # entry's stored text read back through the grammar, so a row whose
  # destination does not read admits nothing.
  defp inside(%Prima.Destination{} = destination, %{uri: uri, method: method}) do
    if Prima.Destination.matches?(destination, uri, method),
      do: :ok,
      else: {:error, :destination_mismatch}
  end

  defp inside(%{destination: text}, request) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      inside(destination, request)
    else
      _unreadable -> {:error, :destination_mismatch}
    end
  end

  defp inside(_entry, _request), do: {:error, :destination_mismatch}

  # ---------------------------------------------------------------------------
  # Lifetimes
  # ---------------------------------------------------------------------------

  @doc false
  # Whether the binding `resource` carries is live for `use`, shared with
  # `Sanctum.VaultReader`'s disclosed dispense. A resource with no
  # `binding_key` (an MCP stdio environment's) carries no lifetime. Any
  # other: the run's pins name the profiles' heads
  # (`Sanctum.Consent.Loader.pinned_intact?/2`, which also refuses a
  # blocked profile), the head is the pinned consent, and its row at the
  # binding's key admits the use; a borrowed binding answers to the
  # lender's profile, consent and row as well. A `once` row is consumed by
  # the root through `Arca.ConsentStorage.consume_once/5`, under the
  # profile's lock and against the pinned consent. A missing consent or
  # row is `:grant_expired`, never a standing binding. The lifetime is
  # read at each use, whatever the run's origin: a scheduled or webhook run
  # uses an `until` binding while it is live and is refused once it has
  # passed.
  @spec lifetime(Context.t(), map(), map()) :: :ok | {:error, :grant_expired | :unavailable}
  def lifetime(%Context{} = ctx, %{binding_key: key} = resource, %{} = use) when is_binary(key) do
    # The pins a run under `use` carries for this binding: the root's, and
    # the lender's a borrowed binding names. Nothing else of an authority
    # is read.
    pins = %{
      Authority.zero()
      | profile_id: Map.get(use, :profile_id),
        consent_id: Map.get(use, :consent_id),
        resources: %Edge{vault: resource}
    }

    if Sanctum.Consent.Loader.pinned_intact?(ctx, pins) do
      root = Map.get(use, :root_execution_id)

      with :ok <- row_admits(ctx, pins.profile_id, pins.consent_id, key, root) do
        lender(ctx, resource, root)
      end
    else
      {:error, :grant_expired}
    end
  end

  def lifetime(%Context{}, _resource, %{}), do: :ok

  @doc false
  # Whether the binding `resource` carries is live for `use` now, as
  # `lifetime/3` answers it at a use, without using it: the same pins and
  # the same row, a `once` row live while no run has consumed it and never
  # consumed here. Read outside Sanctum through
  # `Sanctum.Consent.binding_live/4`, never for an attach.
  #
  # A `use` naming its `root_execution_id` reads as that root would use the
  # binding: a `once` row it has already consumed stays live for it, as
  # `lifetime/3` admits that root again, and no other root's.
  @spec live(Context.t(), map(), map()) :: :ok | {:error, :grant_expired | :unavailable}
  def live(%Context{} = ctx, %{binding_key: key} = resource, %{} = use) when is_binary(key) do
    read =
      case Map.get(use, :root_execution_id) do
        root when is_binary(root) and root != "" -> {:read, root}
        _no_root -> :read
      end

    pins = %{
      Authority.zero()
      | profile_id: Map.get(use, :profile_id),
        consent_id: Map.get(use, :consent_id),
        resources: %Edge{vault: resource}
    }

    if Sanctum.Consent.Loader.pinned_intact?(ctx, pins) do
      with :ok <- row_admits(ctx, pins.profile_id, pins.consent_id, key, read) do
        lender(ctx, resource, read)
      end
    else
      {:error, :grant_expired}
    end
  end

  def live(%Context{}, _resource, %{}), do: :ok

  defp lender(
         ctx,
         %{lender: %{profile_id: profile, consent_id: consent, binding_key: key}},
         root
       ),
       do: row_admits(ctx, profile, consent, key, root)

  defp lender(_ctx, _resource, _root), do: :ok

  defp row_admits(ctx, profile_id, consent_id, key, root) do
    actor = Context.actor(ctx)

    case Arca.ConsentStorage.get_head(actor, profile_id) do
      {:ok, %{id: ^consent_id}, refs} ->
        refs
        |> Enum.find(&(&1.binding_key == key))
        |> admits(actor, profile_id, consent_id, root)

      {:ok, _another_head, _refs} ->
        {:error, :grant_expired}

      {:error, reason} when reason in [:database_error, :unavailable] ->
        {:error, :unavailable}

      {:error, _no_head} ->
        {:error, :grant_expired}
    end
  end

  defp admits(nil, _actor, _profile_id, _consent_id, _root), do: {:error, :grant_expired}
  defp admits(%{lifetime_kind: "standing"}, _actor, _profile, _consent, _root), do: :ok

  defp admits(%{lifetime_kind: "until", expires_at: %DateTime{} = at}, _a, _p, _c, _root) do
    if DateTime.compare(DateTime.utc_now(), at) == :lt,
      do: :ok,
      else: {:error, :grant_expired}
  end

  defp admits(%{lifetime_kind: "once", binding_key: key}, actor, profile_id, consent_id, root)
       when is_binary(root) and root != "" do
    case Arca.ConsentStorage.consume_once(actor, profile_id, consent_id, key, root) do
      :ok -> :ok
      {:error, reason} when reason in [:database_error, :unavailable] -> {:error, :unavailable}
      {:error, _superseded_consumed_or_gone} -> {:error, :grant_expired}
    end
  end

  # Read, not used: a `once` row is live until a run consumes it, and for
  # the root that consumed it.
  defp admits(%{lifetime_kind: "once", consumed_by_root: nil}, _a, _p, _c, :read), do: :ok

  defp admits(%{lifetime_kind: "once", consumed_by_root: by}, _a, _p, _c, {:read, root})
       when by in [nil, root],
       do: :ok

  defp admits(_row, _actor, _profile_id, _consent_id, _root), do: {:error, :grant_expired}
end
