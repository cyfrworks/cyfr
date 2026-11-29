# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.DeviceCertificates do
  @moduledoc """
  The device certificates this home issued (`Arca.Schemas.DeviceCertificate`),
  one row per certificate, scoped by athanor and tied to the paired client
  it was issued to.

  A certificate is `active`, `revoked` or `expired`: `revoked` is stored
  and terminal, and `expired` is read from the database's clock against
  the certificate's own expiry, never extended by any later read. Every
  row is answered with its `status`, one of the three, as of that read.

  Recording a certificate widens what a device may do, so `record/2`
  proves first that this member still owns its slot (`:not_owner`), and
  records only for a paired client that stands in the actor's athanor, for
  the same person, whose recorded `device_public_key` is the certificate's:
  a client paired without a device key (a `session` or `api_key` source)
  is never certified. A certificate names the person's account, the
  device key's `kid` (its device key's, `Prima.Identity.Key.kid/1`) and
  the account head it was issued under, which must be the cached head of
  the person's account when it is recorded (`Arca.DirectoryHeads.fence!/2`,
  under the person's lock), so a walk that removes the key either revokes
  it or refuses it. A revocation only narrows and is never refused for
  ownership; revoking a revoked certificate answers it as it is. A
  standing transition revokes the certificates it retires in its own
  transaction (`Arca.SecurityTransitions`), and the cached head's walk
  those bound to a key it removes, or every one of the account on a
  recovery (`revoke_bound!/2`).

  Every function takes the actor first, and the athanor comes from it.
  Rows are plain maps (`Arca.Data`).
  """

  import Ecto.Query

  alias Arca.QueryHelpers
  alias Arca.Schemas.{DeviceCertificate, PairedClient}

  # Recording a certificate widens what a device may do, so its transaction
  # first proves this member still owns its slot on the database's clock
  # (`Arca.Repo.owned/2`): a stale owner records nothing.

  @typedoc "A certificate row, as a plain map with its `status`."
  @type row :: map()

  @typedoc """
  What `list/2` narrows by: `paired_client_id`, `user_id`, and `status`
  (`:active`, the default, `:revoked`, `:expired` or `:all`).
  """
  @type filters :: [
          paired_client_id: String.t(),
          user_id: String.t(),
          status: :active | :revoked | :expired | :all
        ]

  @doc """
  Record a certificate issued to a paired client of the actor's athanor.
  `attrs`: `:paired_client_id`, `:user_id`, the `:identifier` of the
  person's account, the device key's `:kid` and the `:head` it was issued
  under, `:device_public_key`, `:issuing_home`, `:audience_home`,
  `:not_before`, `:expires_at`, the signed `:certificate` bytes and their
  `:digest`, and `:via`, the install row it was issued through, or none.
  Refusals: `:client_not_active` (no standing client of that person, or
  the install row `via` no longer stands), `:no_device_key` (the client was paired without one),
  `:device_key_mismatch` (the client's device key is another),
  `:stale_head` (the head is not the cached head of the person's
  account, or the identifier is not their account's),
  `:conflict` (the digest is already recorded),
  `:not_owner`, `:no_athanor`, `{:invalid, errors}`, `:database_error`.
  """
  @spec record(Prima.Actor.t(), map()) :: {:ok, row()} | {:error, term()}
  def record(%Prima.Actor{athanor_id: athanor_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    with {:ok, row} <- build(QueryHelpers.stamp_tenant!(actor, Map.new(attrs))) do
      Arca.Repo.owned("Arca.DeviceCertificates.record", fn -> record_in(athanor_id, row) end)
    end
  end

  def record(%Prima.Actor{}, _attrs), do: {:error, :no_athanor}

  @doc "The certificate `id` in the actor's athanor, with its status."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.with_db_rescue("Arca.DeviceCertificates.get", fn ->
      now = Arca.ServerMetaStorage.now!()

      DeviceCertificate
      |> QueryHelpers.where_tenant(actor)
      |> where([c], c.id == ^id)
      |> Arca.Repo.one()
      |> case do
        nil -> {:error, :not_found}
        certificate -> {:ok, with_status(certificate, now)}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc "The certificates of the actor's athanor, newest first, narrowed by `filters`."
  @spec list(Prima.Actor.t(), filters()) ::
          {:ok, [row()]} | {:error, :no_athanor | :database_error}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor, filters)
      when is_binary(athanor_id) and athanor_id != "" and is_list(filters) do
    Arca.Repo.Errors.with_db_rescue("Arca.DeviceCertificates.list", fn ->
      now = Arca.ServerMetaStorage.now!()

      rows =
        DeviceCertificate
        |> QueryHelpers.where_tenant(actor)
        |> by(:paired_client_id, Keyword.get(filters, :paired_client_id))
        |> by(:user_id, Keyword.get(filters, :user_id))
        |> by_status(Keyword.get(filters, :status, :active), now)
        |> order_by([c], desc: c.inserted_at, desc: c.id)
        |> Arca.Repo.all()

      {:ok, Enum.map(rows, &with_status(&1, now))}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _filters), do: {:error, :no_athanor}

  @doc """
  The paired client's newest certificate that is active now, or
  `{:error, :not_found}`.
  """
  @spec current(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error}
  def current(%Prima.Actor{athanor_id: athanor_id} = actor, paired_client_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(paired_client_id) do
    case list(actor, paired_client_id: paired_client_id, status: :active) do
      {:ok, [newest | _]} -> {:ok, newest}
      {:ok, []} -> {:error, :not_found}
      {:error, _reason} = refusal -> refusal
    end
  end

  def current(%Prima.Actor{}, _paired_client_id), do: {:error, :no_athanor}

  @doc """
  Revoke the certificate `id` in the actor's athanor, with the sessions of
  its device it ends (`revoke_all/1`), whose token hashes the row answers
  as `revoked_session_hashes` for the caller to drop from every memo; a
  revoked one answers as it is, with none.
  """
  @spec revoke(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error}
  def revoke(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.with_db_rescue("Arca.DeviceCertificates.revoke", fn ->
      Arca.Repo.locking_transaction(fn ->
        mine = DeviceCertificate |> QueryHelpers.where_tenant(actor) |> where([c], c.id == ^id)

        case Arca.Repo.exists?(mine) do
          true ->
            %{session_hashes: hashes} = revoke_all(mine)

            mine
            |> Arca.Repo.one!()
            |> with_status(Arca.ServerMetaStorage.now!())
            |> Map.put(:revoked_session_hashes, hashes)

          false ->
            Arca.Repo.rollback(:not_found)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def revoke(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc false
  # Revoke every active certificate `query` names, in the caller's
  # transaction or its own statement, answering the ids it revoked, sorted,
  # and the token hashes of the sessions it deleted, which the caller hands
  # its transition's `revoked_session_hashes` so every memo of them drops.
  # The one revocation statement: the standing transitions run it inside
  # theirs (`Arca.SecurityTransitions`), and the cached head's walk through
  # `revoke_bound!/2`. A protected device's sessions stand on
  # its certificate: the revocation of one still unexpired deletes every
  # session of its client in the same statements
  # (`Arca.SessionStorage.delete_clients!/1`), so a renewal, which revokes
  # nothing, keeps them and nothing revives them. One already expired ends
  # none: no session outlives the certificate it was slid under.
  @spec revoke_all(Ecto.Queryable.t()) :: %{
          certificate_ids: [String.t()],
          session_hashes: [binary()]
        }
  # arca:unscoped-ok the caller's query carries its own scope: an athanor, a person or an account's key.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def revoke_all(query) do
    now = Arca.ServerMetaStorage.now!()

    {_count, revoked} =
      Arca.Repo.update_all(
        from(c in query,
          where: c.state != "revoked",
          select: {c.id, c.paired_client_id, c.expires_at}
        ),
        set: [state: "revoked", revoked_at: now, updated_at: now]
      )

    revoked = revoked || []

    session_hashes =
      revoked
      |> Enum.filter(fn {_id, _client, expires_at} ->
        DateTime.compare(expires_at, now) == :gt
      end)
      |> Enum.map(fn {_id, client_id, _expires_at} -> client_id end)
      |> Enum.uniq()
      |> Arca.SessionStorage.delete_clients!()

    %{
      certificate_ids: revoked |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
      session_hashes: session_hashes
    }
  end

  @doc false
  # The certificates issued or renewed through the install row `via`,
  # revoked when the installation is removed, in the caller's
  # transaction, answering each one's id, paired client, person and
  # athanor. Unlike `revoke_all/1` it deletes no session of the clients:
  # a device that came in through another installation too keeps the
  # sessions made there, and the caller deletes those made through this
  # one (`Arca.SessionStorage.delete_via!/1`).
  @spec revoke_via!(String.t()) :: [
          %{
            id: String.t(),
            paired_client_id: String.t(),
            user_id: String.t(),
            athanor_id: String.t()
          }
        ]
  # arca:unscoped-ok the certificates addressed by the install row the caller removes, in whichever athanor they were issued.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def revoke_via!(via) when is_binary(via) do
    now = Arca.ServerMetaStorage.now!()

    {_count, revoked} =
      Arca.Repo.update_all(
        from(c in DeviceCertificate,
          where: c.via == ^via and c.state != "revoked",
          select: %{
            id: c.id,
            paired_client_id: c.paired_client_id,
            user_id: c.user_id,
            athanor_id: c.athanor_id
          }
        ),
        set: [state: "revoked", revoked_at: now, updated_at: now]
      )

    Enum.sort_by(revoked || [], & &1.id)
  end

  @doc false
  @spec standing_count!(Prima.Actor.t(), String.t()) :: non_neg_integer()
  # How many certificates of the paired client `client_id` in the actor's
  # athanor still stand (not revoked, not expired), read in the caller's
  # transaction.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def standing_count!(%Prima.Actor{athanor_id: athanor_id} = actor, client_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(client_id) do
    now = Arca.ServerMetaStorage.now!()

    Arca.Repo.aggregate(
      from(c in DeviceCertificate,
        where: c.paired_client_id == ^client_id and c.state != "revoked" and c.expires_at > ^now
      )
      |> QueryHelpers.where_tenant(actor),
      :count
    )
  end

  @doc false
  # The certificates of `identifier`'s account bound to the key `kid`, or
  # with `:all` every one of them, revoked when the cached head's walk
  # removes the key or reads a recovery (`Arca.DirectoryHeads.advance/5`).
  @spec revoke_bound!(String.t(), String.t() | :all) :: %{
          certificate_ids: [String.t()],
          session_hashes: [binary()]
        }
  # arca:db-raise-ok a transaction step: its callers rescue around the transaction.
  def revoke_bound!(identifier, :all) when is_binary(identifier),
    do: revoke_all(from(c in DeviceCertificate, where: c.identifier == ^identifier))

  def revoke_bound!(identifier, kid) when is_binary(identifier) and is_binary(kid) do
    revoke_all(from(c in DeviceCertificate, where: c.identifier == ^identifier and c.kid == ^kid))
  end

  @doc """
  Revoke every certificate issued for an audience that is not one of
  `homes`, the canonical spellings of the addresses the server has now
  (`Prima.Identity.Encoding.canonical_home/1`), in one transaction: a
  boot after the browser address was added, changed or removed retires
  only the certificates issued at an address it no longer has, with the
  sessions that stand on them. Answers the ids revoked and the token
  hashes of the sessions deleted, or `{:error, :database_error}`.
  """
  @spec revoke_elsewhere([String.t(), ...]) ::
          {:ok, %{certificate_ids: [String.t()], session_hashes: [binary()]}}
          | {:error, :database_error}
  # arca:unscoped-ok the server's own addresses are the scope: a
  # certificate for an audience the server no longer is, is no one's to keep.
  def revoke_elsewhere([_ | _] = homes) do
    Arca.Repo.Errors.with_db_rescue("Arca.DeviceCertificates.revoke_elsewhere", fn ->
      Arca.Repo.transaction(fn ->
        revoke_all(from(c in DeviceCertificate, where: c.audience_home not in ^homes))
      end)
    end)
  end

  # ---- internals -------------------------------------------------------------

  # The person first, then the cached head, then the client: the standing
  # order, and the order `Arca.DirectoryHeads.advance/5` takes.
  defp record_in(athanor_id, row) do
    case Arca.DirectoryHeads.fence!(row.user_id, row.head) do
      {:ok, identifier} when identifier == row.identifier ->
        record_for_client(athanor_id, row)

      _stale ->
        {:error, :stale_head}
    end
  end

  defp record_for_client(athanor_id, row) do
    with :ok <- install_stands(row), do: record_standing(athanor_id, row)
  end

  # A certificate issued through an installation is recorded only while
  # its install row stands, locked before the client's row, in the order
  # an installation's removal takes them (`Arca.PairedClients.remove/2`):
  # a removal that commits first refuses it, and one that starts later
  # waits and revokes it.
  # arca:unscoped-ok the install row the issuing entry named, by its id alone: reach is decided before any athanor.
  defp install_stands(%{via: via}) when is_binary(via) do
    from(p in PairedClient,
      where: p.id == ^via and p.source_kind == "install" and p.standing == "active",
      select: p.id
    )
    |> QueryHelpers.for_update()
    |> Arca.Repo.one()
    |> case do
      nil -> {:error, :client_not_active}
      _id -> :ok
    end
  end

  defp install_stands(_row), do: :ok

  defp record_standing(athanor_id, row) do
    standing =
      from(p in PairedClient,
        where:
          p.athanor_id == ^athanor_id and p.id == ^row.paired_client_id and
            p.user_id == ^row.user_id and p.standing == "active"
      )
      |> QueryHelpers.for_update()
      |> Arca.Repo.one()

    cond do
      is_nil(standing) ->
        {:error, :client_not_active}

      is_nil(standing.device_public_key) ->
        {:error, :no_device_key}

      standing.device_public_key != row.device_public_key ->
        {:error, :device_key_mismatch}

      true ->
        case Arca.Repo.insert_all(DeviceCertificate, [row], on_conflict: :nothing) do
          {1, _} ->
            {:ok,
             with_status(Arca.Repo.get!(DeviceCertificate, row.id), Arca.ServerMetaStorage.now!())}

          {0, _} ->
            {:error, :conflict}
        end
    end
  end

  defp with_status(%DeviceCertificate{} = certificate, now) do
    status =
      cond do
        certificate.state == "revoked" -> "revoked"
        DateTime.compare(certificate.expires_at, now) != :gt -> "expired"
        true -> "active"
      end

    certificate |> Arca.Data.project() |> Map.put(:status, status)
  end

  defp by(query, _field, nil), do: query
  defp by(query, field, value), do: where(query, [c], field(c, ^field) == ^value)

  defp by_status(query, :all, _now), do: query

  defp by_status(query, :active, now),
    do: where(query, [c], c.state == "active" and c.expires_at > ^now)

  defp by_status(query, :revoked, _now), do: where(query, [c], c.state == "revoked")

  defp by_status(query, :expired, now),
    do: where(query, [c], c.state == "active" and c.expires_at <= ^now)

  defp build(attrs) do
    device_key = attrs[:device_public_key]

    checks = [
      {:paired_client_id, is_binary(attrs[:paired_client_id]) and attrs[:paired_client_id] != ""},
      {:user_id, is_binary(attrs[:user_id]) and attrs[:user_id] != ""},
      {:identifier, Prima.Identity.Encoding.identifier?(attrs[:identifier])},
      {:kid,
       Prima.Identity.Encoding.key?(device_key) and
         attrs[:kid] == Prima.Identity.Key.kid(device_key)},
      {:head, Prima.Identity.Encoding.digest?(attrs[:head])},
      {:device_public_key, Prima.Identity.Encoding.key?(device_key)},
      {:issuing_home, Prima.Identity.Encoding.home?(attrs[:issuing_home])},
      {:audience_home, Prima.Identity.Encoding.home?(attrs[:audience_home])},
      {:not_before, match?(%DateTime{}, attrs[:not_before])},
      {:expires_at, match?(%DateTime{}, attrs[:expires_at])},
      {:certificate, is_binary(attrs[:certificate]) and attrs[:certificate] != ""},
      {:digest, Prima.Identity.Encoding.digest?(attrs[:digest])},
      {:via, is_nil(attrs[:via]) or (is_binary(attrs[:via]) and attrs[:via] != "")}
    ]

    errors =
      checks
      |> Enum.reject(&elem(&1, 1))
      |> Map.new(fn {field, _ok} -> {field, ["is required or malformed"]} end)

    errors =
      if errors == %{} and DateTime.compare(attrs.expires_at, attrs.not_before) != :gt,
        do: Map.put(errors, :expires_at, ["is after not_before"]),
        else: errors

    if errors == %{} do
      now = DateTime.utc_now()

      {:ok,
       attrs
       |> Map.take([
         :athanor_id,
         :paired_client_id,
         :user_id,
         :identifier,
         :kid,
         :head,
         :device_public_key,
         :issuing_home,
         :audience_home,
         :not_before,
         :expires_at,
         :certificate,
         :digest,
         :via
       ])
       |> Map.merge(%{
         not_before: usec(attrs.not_before),
         expires_at: usec(attrs.expires_at),
         id: Prima.UUID7.generate_id("dct"),
         state: "active",
         revoked_at: nil,
         inserted_at: now,
         updated_at: now
       })}
    else
      {:error, {:invalid, errors}}
    end
  end

  # A caller's instant stored at the column's microsecond precision,
  # whatever precision it arrived with.
  defp usec(%DateTime{microsecond: {us, _precision}} = at), do: %{at | microsecond: {us, 6}}
end
