# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WebhookStorage do
  @moduledoc """
  Storage operations for inbound webhooks.

  Webhooks are receiver records bound to a target reagent's function. Each
  row stores an HMAC secret encrypted at rest (`secret_encrypted` via
  `Sanctum.Cipher`) because verification requires the raw secret — secrets
  here are *not* hashed.

  Webhooks have two unique indexes:
    * `slug` — globally unique URL routing key (`/hooks/:slug` → row).
    * `(athanor_id, name)` — stable handle for management operations
      (mirrors the api_keys uniqueness model).

  `slug` lookups are tenant-agnostic by design: the public `/hooks/:slug`
  endpoint cannot know an athanor from a path alone. The owning athanor is
  carried on the row and surfaced into the execution context at invoke time.

  Soft-disable via `enabled: false` (revoke). Audit trail is preserved.

  A declared restore suspends every webhook (`suspended`): a suspended
  webhook is invisible to the ingress lookup (`get_by_slug/1`), so its
  deliveries are refused as an unknown slug's are and its secret is never
  opened, until `reenable/4` writes it back. A disabled webhook is never
  re-enabled.
  """

  require Logger
  require Arca.Repo.Errors
  import Ecto.Query
  # Every function that names an athanor takes the `Prima.Actor` first and
  # matches it in the head, refusing an actor whose athanor is nil or the
  # empty string with `{:error, :no_athanor}` before any query.
  # `get_by_slug/1` is the ingress lookup by the slug a caller presented
  # and says why it is unscoped where it stands.

  import Arca.QueryHelpers, only: [where_athanor: 2]

  alias Arca.Schemas.Webhook

  # The columns a re-enable reads and answers: never the sealed secrets.
  @public_fields [
    :id,
    :name,
    :slug,
    :target_ref,
    :function,
    :description,
    :enabled,
    :suspended,
    :created_by,
    :rotated_at,
    :athanor_id,
    :inserted_at,
    :updated_at
  ]

  @doc """
  Insert a new webhook row.

  Required attrs: `name`, `slug`, `target_ref`, `function`,
  `secret_encrypted`, `signature_header`, `athanor_id`. Optional:
  `args_template`, `description`, `rate_limit`, `created_by`.

  `opts` may name the issuance the secret is written under (`lock:` and
  `verify:`, `Arca.SecurityTransitions.Issuance.held/3`): the row is then
  inserted in that transaction, once the caller's standing rows are
  locked and its policy agrees, and a refusal writes nothing. Either way
  it is written only by a server that still owns its slot, and a stale
  server writes nothing (`{:error, :not_owner}`).
  """
  @spec create_webhook(Prima.Instance.t(), map(), keyword()) :: :ok | {:error, term()}
  def create_webhook(%Prima.Instance{} = instance, attrs, opts \\ []) when is_list(opts) do
    insert = fn -> insert_webhook(attrs) end

    case Arca.SecurityTransitions.Issuance.held(instance, opts, insert) do
      {:ok, :inserted} -> :ok
      {:error, _reason} = refusal -> refusal
    end
  rescue
    e in Arca.Repo.Errors.db_errors() ->
      if Arca.Repo.Errors.unique_constraint_violation?(e) do
        {:error, :already_exists}
      else
        Logger.error("[WebhookStorage] Database error in create_webhook: #{Exception.message(e)}")
        {:error, :database_error}
      end
  end

  defp insert_webhook(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    row = %{
      # "whk", not "wh": webhook SLUGS are minted as "wh_<random>"
      # (Sanctum.Webhook), and the row id must never read as one.
      id: Prima.UUID7.generate_id("whk"),
      name: attrs.name,
      slug: attrs.slug,
      target_ref: attrs.target_ref,
      function: attrs.function,
      secret_encrypted: attrs.secret_encrypted,
      signature_header: attrs[:signature_header] || Prima.Webhook.default_signature_header(),
      timestamp_header: attrs[:timestamp_header],
      idempotency_key_header: attrs[:idempotency_key_header],
      args_template: attrs[:args_template] || "{}",
      description: attrs[:description],
      enabled: true,
      rate_limit: attrs[:rate_limit],
      created_by: attrs[:created_by],
      rotated_at: nil,
      athanor_id: attrs.athanor_id,
      inserted_at: now,
      updated_at: now
    }

    Arca.Repo.insert_all(Webhook, [row])
    {:ok, :inserted}
  end

  @doc """
  Look up a webhook by slug. Tenant-agnostic by design — the public
  `/hooks/:slug` route has no tenant context. Returns the row including
  `enabled`; callers MUST gate on `enabled == true`. A suspended webhook
  is `{:error, :not_found}`.

  > #### Caution {: .warning}
  >
  > The returned row includes the encrypted HMAC secret
  > (`secret_encrypted`). Callers MUST NOT log or serialize the whole row;
  > decrypt only what is needed for signature verification.
  """
  @spec get_by_slug(Prima.Instance.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok the slug IS the public address a sender posts to; the
  # athanor is read off the row and every later step is scoped by it.
  def get_by_slug(%Prima.Instance{} = instance, slug) when is_binary(slug) do
    Arca.Repo.Errors.on_file(instance, "WebhookStorage.get_by_slug", fn ->
      query = from(w in Webhook, where: w.slug == ^slug and w.suspended == false, limit: 1)

      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Look up a webhook by name within an athanor. Excludes disabled rows.
  """
  @spec get_by_name(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_by_name(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.get_by_name", fn ->
      query =
        from(w in Webhook, where: w.name == ^name and w.enabled == ^true, limit: 1)
        |> where_athanor(athanor_id)

      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get_by_name(%Prima.Actor{}, _name), do: {:error, :no_athanor}

  @doc """
  Whether a new webhook may take `name` in the actor's athanor: `:ok`,
  `{:error, :already_exists}` while a webhook of that name stands, or
  `{:error, :name_revoked}` when one was revoked, since the `(athanor_id,
  name)` index keeps a revoked webhook's name for good.
  """
  @spec name_free(Prima.Actor.t(), String.t()) ::
          :ok
          | {:error,
             :already_exists | :name_revoked | :no_athanor | :database_error | :instance_closed}
  def name_free(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.name_free", fn ->
      query =
        from(w in Webhook, where: w.name == ^name, select: w.enabled, limit: 1)
        |> where_athanor(athanor_id)

      case Arca.Repo.one(query) do
        nil -> :ok
        true -> {:error, :already_exists}
        false -> {:error, :name_revoked}
      end
    end)
  end

  def name_free(%Prima.Actor{}, _name), do: {:error, :no_athanor}

  @doc """
  List an athanor's enabled webhooks, ordered by inserted_at, a suspended
  one among them with its flag.

  Returns the public-view columns only — the encrypted secret columns are
  deliberately not loaded here (the only caller redacts them anyway; the verify
  path uses `get_by_slug`/`get_by_name`, which do load the secret).
  """
  @spec list_webhooks(Prima.Actor.t()) :: {:ok, [map()]} | {:error, term()}
  def list_webhooks(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.list_webhooks", fn ->
      query =
        from(w in Webhook,
          where: w.enabled == ^true,
          order_by: [asc: w.inserted_at],
          select: [
            :id,
            :name,
            :slug,
            :target_ref,
            :function,
            :signature_header,
            :timestamp_header,
            :idempotency_key_header,
            :args_template,
            :description,
            :enabled,
            :suspended,
            :rate_limit,
            :rotated_at,
            :inserted_at,
            :updated_at
          ]
        )
        |> where_athanor(athanor_id)

      {:ok, Arca.Repo.all(query)}
    end)
    |> Arca.Data.project()
  end

  def list_webhooks(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc """
  Update mutable fields on an existing webhook (target_ref, function,
  signature_header, args_template, description, rate_limit). Does NOT change
  the secret or slug.
  Refuses `{:error, :no_fields}` when `fields` names none of them.
  """
  @spec update_webhook(Prima.Actor.t(), String.t(), map()) ::
          :ok
          | {:error, :no_athanor | :no_fields | :not_found | :database_error | :instance_closed}
  def update_webhook(%Prima.Actor{athanor_id: athanor_id} = actor, name, fields)
      when is_binary(athanor_id) and athanor_id != "" and is_map(fields) do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.update_webhook", fn ->
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      allowed =
        fields
        |> Map.take([
          :target_ref,
          :function,
          :signature_header,
          :timestamp_header,
          :idempotency_key_header,
          :args_template,
          :description,
          :rate_limit
        ])
        |> Map.to_list()

      if allowed == [] do
        {:error, :no_fields}
      else
        query =
          from(w in Webhook, where: w.name == ^name and w.enabled == ^true)
          |> where_athanor(athanor_id)

        case Arca.Repo.update_all(query, set: allowed ++ [updated_at: now]) do
          {0, _} -> {:error, :not_found}
          {_, _} -> :ok
        end
      end
    end)
    |> Arca.Data.project()
  end

  def update_webhook(%Prima.Actor{}, _name, _fields), do: {:error, :no_athanor}

  @doc """
  Soft-disable a webhook. Returns `{:error, :not_found}` if no enabled row matches.
  """
  @spec set_disabled(Prima.Actor.t(), String.t()) ::
          :ok | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def set_disabled(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.set_disabled", fn ->
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      query =
        from(w in Webhook, where: w.name == ^name and w.enabled == ^true)
        |> where_athanor(athanor_id)

      case Arca.Repo.update_all(query, set: [enabled: false, updated_at: now]) do
        {0, _} -> {:error, :not_found}
        {_, _} -> :ok
      end
    end)
    |> Arca.Data.project()
  end

  def set_disabled(%Prima.Actor{}, _name), do: {:error, :no_athanor}

  @doc """
  Soft-disable the enabled webhooks among `ids` in the actor's athanor, in
  one transaction: every one of them is disabled, or — when the store
  fails — none is. Answers the ids it disabled; an id already disabled, or
  not the athanor's, is skipped.

  `verify:`, a function of each row (its id, name and target) as the
  transaction reads it, holds the disable to the rows it answers `:ok`
  for: one it refuses stays enabled (a webhook re-pointed at another
  component since its caller listed it).
  """
  @spec disable_all(Prima.Actor.t(), [String.t()], [
          {:verify, (map() -> :ok | {:error, term()})}
        ]) ::
          {:ok, [String.t()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def disable_all(actor, ids, opts \\ [])

  def disable_all(%Prima.Actor{athanor_id: athanor_id} = actor, ids, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    verify = Keyword.get(opts, :verify, fn _row -> :ok end)

    Arca.Repo.Errors.on_file(actor, "WebhookStorage.disable_all", fn ->
      Arca.Repo.transaction(fn ->
        now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

        enabled =
          from(w in Webhook, where: w.id in ^ids and w.enabled == ^true, order_by: w.id)
          |> where_athanor(athanor_id)

        disabled =
          from(w in enabled, select: %{id: w.id, name: w.name, target_ref: w.target_ref})
          |> Arca.Repo.all()
          |> Enum.filter(&(verify.(&1) == :ok))
          |> Enum.map(& &1.id)

        from(w in Webhook, where: w.id in ^disabled)
        |> where_athanor(athanor_id)
        |> Arca.Repo.update_all(set: [enabled: false, updated_at: now])

        disabled
      end)
    end)
    |> Arca.Data.project()
  end

  def disable_all(%Prima.Actor{}, _ids, _opts), do: {:error, :no_athanor}

  @doc """
  Replace the encrypted secret for an existing webhook.

  The outgoing secret is retained as `previous_secret_encrypted` until
  `previous_expires_at`, so in-flight requests signed with it keep verifying
  during the grace window (see `Sanctum.Webhook.verify_with_grace/4`).

  Compare-and-swap on the secret being replaced: a concurrent rotation
  answers `{:error, :conflict}` rather than overwriting the grace secret
  the other one just installed.

  `opts` may name the issuance the new secret is written under, as at
  `create_webhook/3`.
  """
  @spec rotate_secret(Prima.Actor.t(), String.t(), binary(), DateTime.t(), keyword()) ::
          :ok | {:error, term()}
  def rotate_secret(actor, name, new_secret_encrypted, previous_expires_at, opts \\ [])

  def rotate_secret(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        name,
        new_secret_encrypted,
        previous_expires_at,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.rotate_secret", fn ->
      rotate = fn ->
        rotate_row(athanor_id, name, new_secret_encrypted, previous_expires_at)
      end

      case Arca.SecurityTransitions.Issuance.held(actor.instance, opts, rotate) do
        {:ok, :rotated} -> :ok
        {:error, _reason} = refusal -> refusal
      end
    end)
    |> Arca.Data.project()
  end

  def rotate_secret(%Prima.Actor{}, _name, _new_secret_encrypted, _previous_expires_at, opts)
      when is_list(opts),
      do: {:error, :no_athanor}

  defp rotate_row(athanor_id, name, new_secret_encrypted, previous_expires_at) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    query =
      from(w in Webhook, where: w.name == ^name and w.enabled == ^true)
      |> where_athanor(athanor_id)

    # Capture the outgoing secret so it stays valid through the grace window.
    case Arca.Repo.one(from(w in query, select: w.secret_encrypted, limit: 1)) do
      nil ->
        {:error, :not_found}

      current_secret ->
        # Compare against the secret read by this call. A concurrent rotation
        # returns :conflict without overwriting the other rotation's grace secret.
        result =
          from(w in query, where: w.secret_encrypted == ^current_secret)
          |> Arca.Repo.update_all(
            set: [
              secret_encrypted: new_secret_encrypted,
              previous_secret_encrypted: current_secret,
              previous_secret_expires_at: DateTime.truncate(previous_expires_at, :microsecond),
              rotated_at: now,
              updated_at: now
            ]
          )

        case result do
          {0, _} -> {:error, :conflict}
          {_, _} -> {:ok, :rotated}
        end
    end
  end

  @doc """
  The webhook `id` that the person `user_id` created in the actor's
  athanor, whatever its state, disabled and suspended alike, without its
  secrets: the row a change to one of the person's own webhooks names
  before it is asked.
  """
  @spec get_created_webhook(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_created_webhook(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "WebhookStorage.get_created_webhook", fn ->
      query =
        from(w in Webhook,
          where: w.id == ^id and w.created_by == ^user_id,
          select: map(w, ^@public_fields)
        )
        |> where_athanor(athanor_id)

      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get_created_webhook(%Prima.Actor{}, _user_id, _id), do: {:error, :no_athanor}

  @doc """
  Re-enable the webhook `webhook_id` that a declared restore suspended, of
  the person `user_id` who created it, in the actor's athanor, in one
  locking transaction: the webhook's row is read, then `verify:` is
  asked with a plain map of it (never its secrets), and only on `:ok` is
  the row written back unsuspended. `verify:` takes whatever the proof
  reads after the webhook: the person's restore row, the kit's grant. Any
  other answer rolls the transaction back and is the refusal.

  A webhook that is not this person's in this athanor is `:not_found`; a
  disabled one is `:revoked` and is never revived; one that is not
  suspended is `:not_suspended`. Answers the re-enabled row.
  """
  @spec reenable(Prima.Actor.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()}
          | {:error,
             :no_athanor | :not_found | :revoked | :not_suspended | :database_error | term()}
  def reenable(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, webhook_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and
             is_binary(webhook_id) and is_list(opts) do
    verify = Keyword.fetch!(opts, :verify)

    # Under the live ownership fence, as every write of this server is
    # (`Arca.Repo.owned/3`): a server whose slot was taken over writes
    # nothing and answers `:not_owner`. The person first, then the row,
    # the order every re-enabling write takes.
    Arca.Repo.owned(actor.instance, "Arca.WebhookStorage.reenable", fn ->
      _locked = Arca.DirectoryHeads.lock_person!(user_id)
      reenable_row(athanor_id, user_id, webhook_id, verify)
    end)
  end

  def reenable(%Prima.Actor{}, _user_id, _webhook_id, _opts), do: {:error, :no_athanor}

  defp reenable_row(athanor_id, user_id, webhook_id, verify) do
    locked =
      from(w in Webhook, where: w.id == ^webhook_id and w.created_by == ^user_id)
      |> where_athanor(athanor_id)
      |> Arca.Repo.one()

    case locked do
      nil ->
        {:error, :not_found}

      %Webhook{enabled: false} ->
        {:error, :revoked}

      %Webhook{suspended: false} ->
        {:error, :not_suspended}

      %Webhook{} = row ->
        case verify.(Map.take(row, @public_fields)) do
          :ok -> {:ok, unsuspend(row, athanor_id)}
          {:error, reason} -> {:error, reason}
          refusal -> {:error, refusal}
        end
    end
  end

  defp unsuspend(%Webhook{} = row, athanor_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {1, _} =
      from(w in Webhook,
        where: w.id == ^row.id and w.athanor_id == ^athanor_id and w.suspended == true
      )
      |> Arca.Repo.update_all(set: [suspended: false, updated_at: now])

    row |> Map.merge(%{suspended: false, updated_at: now}) |> Map.take(@public_fields)
  end
end
