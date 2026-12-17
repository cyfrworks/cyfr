# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PairedClients do
  @moduledoc """
  The paired clients' rows (`Arca.Schemas.PairedClient`): one row per
  client a person holds in an athanor, carrying the credential it stands
  on (`source_kind`, `source_id`), a paired device's public key
  (`device_public_key`, for a `device_cert` client) and its `standing`,
  which alone decides what the client may do. A protected device also
  carries what it reports holds its key (`holder_kind`, `chip` or
  `software`) and the name it shows (`display_name`): information a person
  reads in their devices, never an input to a decision. A passkey of the
  person's account that signed in here is a client too (`source_kind`
  `passkey`), known by its key alone (`record_passkey/2`): it holds no
  device key and reports nothing. An installation of the CYFR application
  admitted to the link is a client too (`source_kind` `install`), known by
  its tunnel public key (`tunnel_key`, 32 bytes, its hex the `source_id`),
  which it holds from birth and never changes (`record_install/2`): it
  stands on no credential and is no key of the account. One active or
  removed install row holds a tunnel key on this server, and the device
  list's roster is the keys of the active ones (`standing_install/2`).
  Sanctum is the one caller above this layer (`Sanctum.Pairing`,
  `Sanctum.SignIn`); the rows are security rows no
  domain or surface names.

  ## The account key

  A client that is a key of the person's account names it (`kid`) and the
  account head it was admitted under (`head`), both or neither; a device
  client's `kid` is its device key's (`Prima.Identity.Key.kid/1`). The
  head must be the cached head of the person's account when the row is
  written (`Arca.DirectoryHeads.fence!/2`, under the person's lock), and
  the cached head's walk revokes the clients a removed key is, or on a
  recovery every client that is a key (`revoke_bound!/2`). A passkey's
  client always names both.

  ## Standing

  `active`, `suspended`, `revoked` or `removed`, and nothing leaves
  `revoked`. `revoke/2` ends one row; `remove/2` ends an active device's
  row as `removed`, which keeps the device out here: its person's next
  hello by that key is refused (`enroll/3`) until `allow_again/4` makes
  the row `revoked`. A
  standing transition revokes a person's rows, and every row of an
  athanor it archives, in its own transaction
  (`Arca.SecurityTransitions`), and leaves every `removed` row as it is,
  as the walk of a retired account key does (`revoke_bound!/2`). Each
  revocation and removal raises `updated_at`, which is when the row was
  retired, and revokes the client's device certificates
  (`Arca.DeviceCertificates`), voids the pending confirmations it
  confirmed (`Arca.PendingConfirmations`) and deletes the sessions its
  unlock created (`Arca.SessionStorage`) in the same transaction.

  A declared restore suspends every active row (`Arca.SecurityTransitions`):
  a suspended client stands for nothing, is listed only when its standing
  is asked for (`:suspended` or `:all`), and stays suspended; its device
  comes back by a fresh hello, as a new client. A suspended row may still
  be revoked. A suspended install row is the one way back of its key alone
  (`suspended_install/2`): its own person's next hello through it makes
  that row active again (`return_install/3`), and a removal of the person
  revokes it (`Arca.SecurityTransitions`).

  ## Ownership

  Recording a client widens what may be confirmed, so `record/2` runs in
  a locking transaction that checks the server still owns its slot
  (`Arca.ControlPlane.verify_held/1`) before it writes: a stale owner
  writes nothing. A revocation or a removal only narrows, and is never
  refused for ownership; allowing a removed row again records no client,
  since the device's next hello enrolls its new row (`enroll/3`).

  Every function takes the actor first. An athanor actor reads and writes
  its own athanor's rows; `list/2` also takes the platform system actor,
  for one person's rows in every athanor. Rows are answered as plain
  maps (`Arca.Data`).
  """

  import Ecto.Query

  alias Arca.{DeviceCertificates, PendingConfirmations, QueryHelpers}
  alias Arca.Schemas.{DeviceCertificate, PairedClient}

  @required ~w(user_id source_kind source_id)a
  @optional ~w(device_public_key tunnel_key holder_kind display_name kid head)a

  @typedoc "A paired client row, as a plain map."
  @type row :: %{
          id: String.t(),
          athanor_id: String.t(),
          user_id: String.t(),
          source_kind: String.t(),
          source_id: String.t(),
          device_public_key: binary() | nil,
          tunnel_key: binary() | nil,
          standing: String.t(),
          holder_kind: String.t() | nil,
          display_name: String.t() | nil,
          kid: String.t() | nil,
          head: String.t() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @typedoc """
  A row `revoke/2` and `remove/2` answer: the row, and the token hashes of
  the sessions its retirement ended.
  """
  @type revoked :: %{
          required(:revoked_session_hashes) => [binary()],
          optional(atom()) => term()
        }

  @typedoc "A standing `list/2` narrows by."
  @type standing :: :active | :suspended | :revoked | :removed

  @typedoc """
  What `list/2` narrows by: `user_id` (one person's clients) and
  `standing` (a `t:standing/0`, `:active` the default, a list of them, or
  `:all`).
  """
  @type filters :: [user_id: String.t(), standing: standing() | [standing()] | :all]

  @doc """
  The paired clients of the actor's athanor, oldest first, narrowed by
  `filters` (`t:filters/0`). The platform system actor reads one person's
  clients in every athanor, and must name the person (`user_id`).
  """
  @spec list(Prima.Actor.t(), filters()) ::
          {:ok, [row()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor, filters)
      when is_binary(athanor_id) and athanor_id != "" and is_list(filters) do
    listed(actor, QueryHelpers.where_tenant(PairedClient, actor), filters)
  end

  def list(%Prima.Actor{scope: :platform, system: true} = actor, filters) when is_list(filters) do
    case Keyword.get(filters, :user_id) do
      user_id when is_binary(user_id) and user_id != "" -> person_listed(actor, filters)
      _no_person -> {:error, :no_athanor}
    end
  end

  def list(%Prima.Actor{}, filters) when is_list(filters), do: {:error, :no_athanor}

  @doc """
  Record a client of the person `attrs.user_id` in the actor's athanor:
  the credential it stands on (`source_kind`, `"session"`, `"api_key"` or
  `"device_cert"`, and `source_id`), each required, and for a
  `device_cert` client the device's 32-byte `device_public_key`
  (required) and, optionally, the `id` its hello reserved for it, the
  `holder_kind` a protected device reports and the `display_name` it
  shows, and for a client that is an account
  key its `kid` and the `head` it was admitted under (the module doc).
  The row starts `active`.

  Refused with `:no_athanor` for an actor that names none, `{:invalid,
  errors}` for a missing or malformed field, `:stale_head` for a head that
  is not the cached head of the person's account, `:conflict` for a
  credential (or a reserved id) the athanor already records a client for,
  `:not_owner` on a server that no longer owns its slot, and
  `:database_error` when the store cannot answer.
  """
  @spec record(Prima.Actor.t(), map()) ::
          {:ok, row()}
          | {:error,
             :no_athanor
             | :conflict
             | :not_owner
             | :database_error
             | :instance_closed
             | {:invalid, map()}}
  # arca:db-raise-ok the insert runs inside `owned/3`, which rescues around its transaction.
  def record(%Prima.Actor{athanor_id: athanor_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    changeset =
      changeset(
        Map.get(attrs, :id),
        QueryHelpers.stamp_tenant!(actor, Map.take(attrs, @required ++ @optional))
      )

    if changeset.valid? do
      Arca.Repo.owned(actor.instance, "Arca.PairedClients.record", fn ->
        with :ok <- fenced(changeset), do: inserted(changeset)
      end)
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  def record(%Prima.Actor{}, _attrs), do: {:error, :no_athanor}

  @doc """
  Enroll a protected device's client in the actor's athanor, deciding
  under the person's lock, the first of the standing order
  (`Arca.DirectoryHeads.lock_person!/1`), from the person's rows of that
  device key there: refused `:removed` while one is `removed`; the row
  that is `active` when there is one; else `record/2`'s row, its `attrs`
  the same. A person holds at most one row of a device key that is
  active or removed in an athanor, which the store also refuses twice
  (`:conflict`). `also:` runs after, handed the row, and answers `{:ok,
  _}` or `{:error, reason}`, which rolls the enrollment back: the
  certificate is issued and recorded in the same transaction. Refused as
  `record/2` is otherwise.
  """
  @spec enroll(Prima.Actor.t(), map(), keyword()) ::
          {:ok, row()}
          | {:error,
             :no_athanor
             | :removed
             | :conflict
             | :not_owner
             | :database_error
             | :instance_closed
             | {:invalid, map()}
             | term()}
  # arca:db-raise-ok the insert runs inside `owned/3`, which rescues around its transaction.
  def enroll(%Prima.Actor{athanor_id: athanor_id} = actor, %{user_id: user_id} = attrs, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_list(opts) do
    also = Keyword.fetch!(opts, :also)

    changeset =
      changeset(
        Map.get(attrs, :id),
        QueryHelpers.stamp_tenant!(actor, Map.take(attrs, @required ++ @optional))
      )

    if changeset.valid? do
      Arca.Repo.owned(actor.instance, "Arca.PairedClients.enroll", fn ->
        _locked = Arca.DirectoryHeads.lock_person!(user_id)

        with :ok <- fenced(changeset),
             {:ok, row} <- enrolled(actor, changeset),
             {:ok, _also} <- also.(Arca.Data.project(row)) do
          {:ok, row}
        end
      end)
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  def enroll(%Prima.Actor{}, _attrs, _opts), do: {:error, :no_athanor}

  @doc """
  The client of the passkey `attrs.kid` of the person `attrs.user_id` in
  the actor's athanor, as a sign-in by it records it: the one that stands
  when there is one, else a new row (`source_kind` `passkey`, its own id
  as `source_id`, no device key), active and naming the key and the head
  `attrs.head` the sign-in was verified under. Either way the head is
  fenced first, under the person's lock (`Arca.DirectoryHeads.fence!/2`),
  so of two sign-ins by one passkey one writes the row and the other
  finds it, and a head the cached head moved past records nothing.
  Answers the row; refused with `:no_athanor`, `{:invalid, errors}`,
  `:stale_head`, `:not_owner` or `:database_error`.
  """
  @spec record_passkey(Prima.Actor.t(), map()) ::
          {:ok, row()}
          | {:error,
             :no_athanor
             | :stale_head
             | :not_owner
             | :database_error
             | :instance_closed
             | {:invalid, map()}}
  # arca:db-raise-ok the read and the insert run inside `owned/3`, which rescues around its transaction.
  def record_passkey(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %{user_id: user_id, kid: kid, head: head}
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) do
    id = Prima.UUID7.generate_id("pcl")

    changeset =
      changeset(
        id,
        QueryHelpers.stamp_tenant!(actor, %{
          user_id: user_id,
          source_kind: "passkey",
          source_id: id,
          kid: kid,
          head: head
        })
      )

    if changeset.valid? do
      Arca.Repo.owned(actor.instance, "Arca.PairedClients.record_passkey", fn ->
        with :ok <- fenced(changeset) do
          case standing_passkey(actor, user_id, kid) do
            nil -> inserted(changeset)
            row -> {:ok, row}
          end
        end
      end)
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  def record_passkey(%Prima.Actor{}, _attrs), do: {:error, :no_athanor}

  @doc """
  The install row of the person `attrs.user_id` in the actor's athanor
  for the tunnel key `attrs.tunnel_key` (32 bytes): active, standing on no
  credential, its `source_id` the key's hex. It widens who reaches this
  server, so it runs under the live ownership fence (`Arca.Repo.owned/3`),
  the person's lock first; `also:` (optional) runs after, handed the row,
  and answers `{:ok, _}` or `{:error, reason}`, which writes nothing: the
  caller consumes the confirmation that approved it there. Refused
  `:removed` while a removed install row holds the key, until it is
  allowed again; `:conflict` while an active one does, whoever's;
  `:no_athanor`, `{:invalid, errors}`, `:not_owner` or `:database_error`
  otherwise.
  """
  @spec record_install(Prima.Actor.t(), map(), keyword()) ::
          {:ok, row()}
          | {:error,
             :no_athanor
             | :removed
             | :conflict
             | :not_owner
             | :database_error
             | :instance_closed
             | {:invalid, map()}
             | term()}
  # arca:db-raise-ok the read and the insert run inside `owned/3`, which rescues around its transaction.
  def record_install(actor, attrs, opts \\ [])

  def record_install(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %{user_id: user_id, tunnel_key: <<_::256>> = key},
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_list(opts) do
    also = Keyword.get(opts, :also, fn _row -> {:ok, :none} end)

    changeset =
      changeset(
        nil,
        QueryHelpers.stamp_tenant!(actor, %{
          user_id: user_id,
          source_kind: "install",
          source_id: Base.encode16(key, case: :lower),
          tunnel_key: key
        })
      )

    if changeset.valid? do
      Arca.Repo.owned(actor.instance, "Arca.PairedClients.record_install", fn ->
        _locked = Arca.DirectoryHeads.lock_person!(user_id)

        with :ok <- install_free(key),
             {:ok, row} <- inserted(changeset),
             {:ok, _also} <- also.(Arca.Data.project(row)) do
          {:ok, row}
        end
      end)
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  def record_install(%Prima.Actor{athanor_id: athanor_id}, _attrs, _opts)
      when is_binary(athanor_id) and athanor_id != "",
      do: {:error, {:invalid, %{tunnel_key: ["is a 32-byte key"]}}}

  def record_install(%Prima.Actor{}, _attrs, _opts), do: {:error, :no_athanor}

  @doc """
  The active install row that holds the tunnel key `key` on this server,
  whoever's and in whichever athanor, while the door admits its person
  (`Arca.Doors.admitted_people/0`): `{:ok, row}`, `{:ok, nil}` for none,
  or `{:error, :database_error}`. An installation stands only while its
  person is let in, so a person removed or blocked takes their apps' reach
  with them. Only the platform system actor reads it: a tunnel peer's
  reach is decided before any person is known (`Sanctum.Link`).
  """
  @spec standing_install(Prima.Actor.t(), binary()) ::
          {:ok, row() | nil} | {:error, :not_platform | :database_error | :instance_closed}
  # arca:unscoped-ok the device list's roster is server-wide: a tunnel peer's reach is decided before any person or athanor is known.
  def standing_install(%Prima.Actor{scope: :platform, system: true} = actor, <<_::256>> = key) do
    Arca.Repo.Errors.on_file(actor, "Arca.PairedClients.standing_install", fn ->
      # The door's rule asked of the one install's person, not of everyone.
      admitted =
        from([person: u] in Arca.Doors.admitted_people(),
          where: u.id == parent_as(:install).user_id,
          select: 1
        )

      from(p in PairedClient, as: :install)
      |> where(
        [p],
        p.source_kind == "install" and p.tunnel_key == ^key and p.standing == "active" and
          exists(admitted)
      )
      |> limit(1)
      |> Arca.Repo.one()
      |> then(&{:ok, &1})
    end)
    |> Arca.Data.project()
  end

  def standing_install(%Prima.Actor{}, _key), do: {:error, :not_platform}

  @doc """
  The active install row the 32-byte link key `key` names, whoever's,
  whether or not the door admits its person: `{:ok, row}`, `{:ok, nil}`
  for none, or `{:error, :database_error}`. Read only to say why a peer
  that does not stand (`standing_install/2`) is refused (`Sanctum.Link`),
  by the platform system actor alone.
  """
  @spec install(Prima.Actor.t(), binary()) ::
          {:ok, row() | nil} | {:error, :not_platform | :database_error | :instance_closed}
  # arca:unscoped-ok the device list's roster is server-wide: a tunnel peer's refusal is said before any person or athanor is known.
  def install(%Prima.Actor{scope: :platform, system: true} = actor, <<_::256>> = key) do
    Arca.Repo.Errors.on_file(actor, "Arca.PairedClients.install", fn ->
      PairedClient
      |> where(
        [p],
        p.source_kind == "install" and p.tunnel_key == ^key and p.standing == "active"
      )
      |> limit(1)
      |> Arca.Repo.one()
      |> then(&{:ok, &1})
    end)
    |> Arca.Data.project()
  end

  def install(%Prima.Actor{}, _key), do: {:error, :not_platform}

  @doc """
  The newest install row a declared restore suspended for the 32-byte
  link key `key`, whose person the door admits, while no active or removed
  install row holds that key: `{:ok, row}`, `{:ok, nil}` for none, or
  `{:error, :database_error}`. That key alone reaches the joining surface
  by it (`Sanctum.Link`), and only that row's person comes back by it
  (`return_install/3`). Read by the platform system actor alone.
  """
  @spec suspended_install(Prima.Actor.t(), binary()) ::
          {:ok, row() | nil} | {:error, :not_platform | :database_error | :instance_closed}
  # arca:unscoped-ok the device list's roster is server-wide: a tunnel peer's reach is decided before any person or athanor is known.
  def suspended_install(%Prima.Actor{scope: :platform, system: true} = actor, <<_::256>> = key) do
    Arca.Repo.Errors.on_file(actor, "Arca.PairedClients.suspended_install", fn ->
      admitted =
        from([person: u] in Arca.Doors.admitted_people(),
          where: u.id == parent_as(:install).user_id,
          select: 1
        )

      held =
        from(h in PairedClient,
          where:
            h.source_kind == "install" and h.tunnel_key == ^key and
              h.standing in ["active", "removed"],
          select: 1
        )

      from(p in PairedClient, as: :install)
      |> where(
        [p],
        p.source_kind == "install" and p.tunnel_key == ^key and p.standing == "suspended" and
          exists(admitted) and not exists(held)
      )
      |> order_by([p], desc: p.inserted_at, desc: p.id)
      |> limit(1)
      |> Arca.Repo.one()
      |> then(&{:ok, &1})
    end)
    |> Arca.Data.project()
  end

  def suspended_install(%Prima.Actor{}, _key), do: {:error, :not_platform}

  @doc false
  @spec return_install(Prima.Actor.t(), String.t(), binary()) ::
          {:ok, :returned | :standing | :none}
  # The person `user_id`'s way back after a declared restore, in the
  # caller's transaction under their lock (`Sanctum.DeviceUnlock.pair/5`
  # inside `enroll/3`): where an active install row of theirs holds the
  # 32-byte key `key` already, `:standing` (a second hello, or one an
  # admission listed); where another's active row or a removed one holds
  # it, `:none`, nothing changed, the sign-in's own way decided before;
  # else their newest suspended install row of that key in the actor's
  # athanor made active again, `:returned`; with none, `:none`.
  # arca:db-raise-ok a transaction step: `enroll/3` runs it inside `owned/3`, which rescues around its transaction.
  # arca:unscoped-ok the active and removed rows of one tunnel key are server-wide, as its unique index is.
  def return_install(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, <<_::256>> = key)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) do
    held =
      PairedClient
      |> where(
        [p],
        p.source_kind == "install" and p.tunnel_key == ^key and
          p.standing in ["active", "removed"]
      )
      |> select([p], {p.user_id, p.standing})
      |> Arca.Repo.all()

    cond do
      {user_id, "active"} in held -> {:ok, :standing}
      held != [] -> {:ok, :none}
      true -> returned(actor, user_id, key)
    end
  end

  defp returned(actor, user_id, key) do
    PairedClient
    |> QueryHelpers.where_tenant(actor)
    |> where(
      [p],
      p.user_id == ^user_id and p.source_kind == "install" and p.tunnel_key == ^key and
        p.standing == "suspended"
    )
    |> order_by([p], desc: p.inserted_at, desc: p.id)
    |> limit(1)
    |> Arca.Repo.one()
    |> case do
      nil ->
        {:ok, :none}

      row ->
        {:ok, _active} =
          row
          |> Ecto.Changeset.change(standing: "active", updated_at: Arca.ServerMetaStorage.now!())
          |> Arca.Repo.update()

        {:ok, :returned}
    end
  end

  @doc """
  Every active install row on this server, whoever's and in whichever
  athanor, oldest first: the device list's installations as the platform
  administrator reads them (`Sanctum.Pairing.installs/1`). Only the
  platform system actor reads them; any other is `:not_platform`.
  """
  @spec installs(Prima.Actor.t()) ::
          {:ok, [row()]} | {:error, :not_platform | :database_error | :instance_closed}
  # arca:unscoped-ok the device list's roster is server-wide: the platform administrator reads every installation on it.
  def installs(%Prima.Actor{scope: :platform, system: true} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.PairedClients.installs", fn ->
      PairedClient
      |> where([p], p.source_kind == "install" and p.standing == "active")
      |> order_by([p], asc: p.inserted_at, asc: p.id)
      |> Arca.Repo.all()
      |> then(&{:ok, &1})
    end)
    |> Arca.Data.project()
  end

  def installs(%Prima.Actor{}), do: {:error, :not_platform}

  @doc false
  @spec install_stands(term()) :: :ok | {:error, :client_not_active}
  # What comes through an installation stands on its install row `via`,
  # read and locked in the caller's transaction before the client's row,
  # in the order an installation's removal takes them (`remove/2`): a
  # removal that committed first leaves nothing to make, and one that
  # starts later waits and takes it. What came through no install row
  # (`via` no id) stands on none.
  # arca:unscoped-ok the install row the caller's tunnel entry named, by its id alone: reach is decided before any athanor.
  # arca:db-raise-ok a transaction step: its callers rescue around the transaction.
  def install_stands(via) when is_binary(via) do
    Arca.Repo.Errors.bound!()

    from(p in PairedClient,
      where: p.id == ^via and p.source_kind == "install" and p.standing == "active",
      select: p.id
    )
    |> Arca.Repo.one()
    |> case do
      nil -> {:error, :client_not_active}
      _id -> :ok
    end
  end

  def install_stands(_no_install), do: :ok

  @doc """
  Revoke the row `id` in the actor's athanor, with its device
  certificates, the confirmations it confirmed and the sessions its unlock
  or its sign-ins created, whose token hashes the row answers as
  `revoked_session_hashes` for the caller to drop from every memo;
  revoking a revoked or removed row answers it as it is, with none.
  """
  @spec revoke(Prima.Actor.t(), String.t()) ::
          {:ok, revoked()}
          | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def revoke(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    locked(actor, id, "Arca.PairedClients.revoke", fn
      %PairedClient{standing: standing} = row when standing in ["revoked", "removed"] ->
        {:ok, Map.put(row, :revoked_session_hashes, [])}

      row ->
        retire(row, "revoked")
    end)
  end

  def revoke(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Remove the active device or install row `id` from the actor's athanor:
  the row becomes `removed`, with what `revoke/2` retires. A device's
  removal takes every certificate, confirmation and session that stands
  on another row of the same person's device key there with it. An
  installation's takes, in the same transaction, every session made
  through it and every certificate issued or renewed through it, in any
  athanor, and each device row of the same person that then holds no
  standing certificate from another installation or entry becomes
  `removed` too, with what its retirement takes; the hashes are answered
  the same way. Any other row, one that is not active among them, is
  `:not_found`.
  """
  @spec remove(Prima.Actor.t(), String.t()) ::
          {:ok, revoked()}
          | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def remove(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    locked(actor, id, "Arca.PairedClients.remove", fn
      %PairedClient{source_kind: "device_cert", standing: "active"} = row ->
        removed(actor, row)

      %PairedClient{source_kind: "install", standing: "active"} = row ->
        removed_install(actor, row)

      _not_an_active_device ->
        {:error, :not_found}
    end)
  end

  def remove(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Allow the removed row `id` of the person `user_id` in the actor's
  athanor again: it becomes `revoked`, so its device's next hello pairs it
  anew. Its retirement took everything that stood on it, and this
  restores none of it. It widens what may be admitted, so it runs under
  the live ownership fence (`Arca.Repo.owned/3`), the person's lock first,
  then the row's; `verify:` runs there, handed the row, and answers `:ok`
  or `{:error, reason}`, which writes nothing: the caller consumes its
  confirmation there, so the two commit or roll back together. A row
  that is not the person's or not `removed` is `:not_found`; a server
  that lost its slot is `:not_owner`, with nothing written.
  """
  @spec allow_again(Prima.Actor.t(), String.t(), String.t(), keyword()) ::
          {:ok, row()}
          | {:error,
             :not_found | :no_athanor | :not_owner | :database_error | :instance_closed | term()}
  def allow_again(%Prima.Actor{athanor_id: athanor_id} = actor, user_id, id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_binary(id) and
             is_list(opts) do
    verify = Keyword.fetch!(opts, :verify)

    Arca.Repo.owned(actor.instance, "Arca.PairedClients.allow_again", fn ->
      _locked = Arca.DirectoryHeads.lock_person!(user_id)

      PairedClient
      |> QueryHelpers.where_tenant(actor)
      |> where([p], p.id == ^id and p.user_id == ^user_id)
      |> Arca.Repo.one()
      |> case do
        %PairedClient{standing: "removed"} = row ->
          case verify.(Arca.Data.project(row)) do
            :ok -> readmitted(row)
            {:error, reason} -> {:error, reason}
          end

        _not_removed ->
          {:error, :not_found}
      end
    end)
  end

  def allow_again(%Prima.Actor{}, _user_id, _id, _opts), do: {:error, :no_athanor}

  @doc false
  @spec revoke_all(Ecto.Queryable.t()) :: [String.t()]
  # Revoke every row `query` names that is neither revoked nor removed, in
  # the caller's transaction or its own statement, answering the ids it
  # revoked, sorted. The one revocation statement:
  # `Arca.SecurityTransitions` runs it inside a standing transition's
  # transaction, and retires the certificates and confirmations of the
  # ids it answers there. A removed row keeps its standing through every
  # one, so a device its person removed stays out after their denial, an
  # archive or a retired key.
  # arca:unscoped-ok the caller's query carries its own scope: an athanor or a person.
  # arca:db-raise-ok a transaction step: its callers rescue around it, so a raise rolls a transition back.
  def revoke_all(query) do
    Arca.Repo.Errors.bound!()

    now = Arca.ServerMetaStorage.now!()

    {_count, ids} =
      Arca.Repo.update_all(
        from(p in query, where: p.standing not in ["revoked", "removed"], select: p.id),
        set: [standing: "revoked", updated_at: now]
      )

    Enum.sort(ids || [])
  end

  @doc false
  @spec retire_dependents!([String.t()]) :: %{
          certificate_ids: [String.t()],
          confirmation_ids: [String.t()],
          session_hashes: [binary()]
        }
  # What a client's revocation takes with it, in the caller's transaction:
  # the certificates issued to the revoked clients, the confirmations they
  # confirmed and the sessions their unlock created,
  # whose token hashes the caller drops from every memo once it commits.
  def retire_dependents!([]), do: %{certificate_ids: [], confirmation_ids: [], session_hashes: []}

  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def retire_dependents!(client_ids) do
    certificates =
      DeviceCertificates.revoke_all(
        from(c in DeviceCertificate, where: c.paired_client_id in ^client_ids)
      )

    %{
      certificate_ids: certificates.certificate_ids,
      confirmation_ids: PendingConfirmations.void_confirmed_by!(:paired_client, client_ids),
      # The certificates' revocation deleted the sessions of a client still
      # certified; the rest go here. Both hand their hashes on.
      session_hashes:
        Enum.uniq(certificates.session_hashes ++ Arca.SessionStorage.delete_clients!(client_ids))
    }
  end

  @doc false
  @spec revoke_bound!([String.t()], String.t() | :all) :: %{
          client_ids: [String.t()],
          certificate_ids: [String.t()],
          confirmation_ids: [String.t()],
          session_hashes: [binary()]
        }
  # Revoke the clients of `user_ids` that are the account key `kid`, or
  # with `:all` every client that is an account key, with what stands on
  # them (`retire_dependents!/1`), in the caller's transaction
  # (`Arca.DirectoryHeads.advance/5`).
  def revoke_bound!([], _kid),
    do: %{client_ids: [], certificate_ids: [], confirmation_ids: [], session_hashes: []}

  # arca:db-raise-ok a transaction step: its callers rescue around the transaction.
  def revoke_bound!(user_ids, kid) when is_list(user_ids) do
    query =
      case kid do
        :all ->
          from(p in PairedClient, where: p.user_id in ^user_ids and not is_nil(p.kid))

        kid when is_binary(kid) ->
          from(p in PairedClient, where: p.user_id in ^user_ids and p.kid == ^kid)
      end

    ids = revoke_all(query)
    ids |> retire_dependents!() |> Map.put(:client_ids, ids)
  end

  # ---- internals -------------------------------------------------------------

  # arca:unscoped-ok the caller's query carries its scope: the actor's athanor, or one person (`list/2`).
  defp listed(actor, query, filters) do
    Arca.Repo.Errors.on_file(actor, "Arca.PairedClients.list", fn ->
      rows =
        query
        |> by_user(Keyword.get(filters, :user_id))
        |> by_standing(Keyword.get(filters, :standing, :active))
        |> order_by([p], asc: p.inserted_at, asc: p.id)
        |> Arca.Repo.all()

      {:ok, rows}
    end)
    |> Arca.Data.project()
  end

  # One person's clients in every athanor, for the platform's own actor:
  # `by_user/2` narrows the query to the person `list/2` required.
  defp person_listed(actor, filters), do: listed(actor, PairedClient, filters)

  # The person's active client in the actor's athanor that is the passkey
  # `kid`, read under the person's lock its caller holds.
  defp standing_passkey(actor, user_id, kid) do
    PairedClient
    |> QueryHelpers.where_tenant(actor)
    |> where(
      [p],
      p.user_id == ^user_id and p.source_kind == "passkey" and p.kid == ^kid and
        p.standing == "active"
    )
    |> order_by([p], asc: p.inserted_at, asc: p.id)
    |> limit(1)
    |> Arca.Repo.one()
  end

  # A client that is an account key names the head it was admitted under,
  # read under the person's lock, the first of the standing order; a
  # client that is no key binds none.
  defp fenced(changeset) do
    case Ecto.Changeset.get_field(changeset, :head) do
      nil ->
        :ok

      head ->
        user_id = Ecto.Changeset.get_field(changeset, :user_id)
        with {:ok, _identifier} <- Arca.DirectoryHeads.fence!(user_id, head), do: :ok
    end
  end

  defp inserted(changeset) do
    case Arca.Repo.insert(changeset) do
      {:ok, row} ->
        {:ok, row}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        conflict_or_invalid(errors, changeset)
    end
  end

  defp changeset(id, attrs) do
    id = if is_binary(id) and String.starts_with?(id, "pcl_"), do: id, else: nil

    %PairedClient{id: id || Prima.UUID7.generate_id("pcl")}
    |> Ecto.Changeset.cast(attrs, [:athanor_id | @required ++ @optional])
    |> Ecto.Changeset.validate_required([:athanor_id | @required])
    |> Ecto.Changeset.validate_inclusion(:source_kind, PairedClient.source_kinds())
    |> validate_device_key()
    |> validate_tunnel_key()
    |> validate_holder()
    |> validate_key_binding()
    |> Ecto.Changeset.unique_constraint([:athanor_id, :source_kind, :source_id])
    |> Ecto.Changeset.unique_constraint(:id, name: :paired_clients_id_index)
    |> Ecto.Changeset.unique_constraint([:athanor_id, :user_id, :device_public_key])
    |> Ecto.Changeset.unique_constraint(:tunnel_key)
  end

  # An install row is its tunnel key, from birth, its hex the source id,
  # and no key of the account; no other client holds a tunnel key.
  defp validate_tunnel_key(changeset) do
    key = Ecto.Changeset.get_field(changeset, :tunnel_key)

    case Ecto.Changeset.get_field(changeset, :source_kind) do
      "install" ->
        cond do
          not (is_binary(key) and byte_size(key) == 32) ->
            Ecto.Changeset.add_error(changeset, :tunnel_key, "is a 32-byte key")

          Ecto.Changeset.get_field(changeset, :source_id) != Base.encode16(key, case: :lower) ->
            Ecto.Changeset.add_error(changeset, :source_id, "is the tunnel key's hex")

          Enum.any?([:kid, :head], &Ecto.Changeset.get_field(changeset, &1)) ->
            Ecto.Changeset.add_error(changeset, :kid, "is no install's")

          true ->
            changeset
        end

      _other ->
        if is_nil(key),
          do: changeset,
          else: Ecto.Changeset.add_error(changeset, :tunnel_key, "is an install's")
    end
  end

  # A device client carries the key it proved possession of; no other
  # client carries one.
  defp validate_device_key(changeset) do
    key = Ecto.Changeset.get_field(changeset, :device_public_key)

    case Ecto.Changeset.get_field(changeset, :source_kind) do
      "device_cert" ->
        if is_binary(key) and byte_size(key) == 32,
          do: changeset,
          else: Ecto.Changeset.add_error(changeset, :device_public_key, "is a 32-byte key")

      _other ->
        if is_nil(key),
          do: changeset,
          else: Ecto.Changeset.add_error(changeset, :device_public_key, "is a device client's")
    end
  end

  # An account key's client names its kid and the head it was admitted
  # under, both or neither, a passkey's always, and a device client's kid
  # is its device key's.
  defp validate_key_binding(changeset) do
    kid = Ecto.Changeset.get_field(changeset, :kid)
    head = Ecto.Changeset.get_field(changeset, :head)
    device_key = Ecto.Changeset.get_field(changeset, :device_public_key)
    source_kind = Ecto.Changeset.get_field(changeset, :source_kind)

    cond do
      is_nil(kid) and is_nil(head) and source_kind == "passkey" ->
        Ecto.Changeset.add_error(changeset, :kid, "names the passkey's key and head")

      is_nil(kid) and is_nil(head) ->
        changeset

      not (Prima.Identity.Encoding.digest?(kid) and Prima.Identity.Encoding.digest?(head)) ->
        Ecto.Changeset.add_error(changeset, :kid, "names the key and the head, both or neither")

      is_binary(device_key) and kid != Prima.Identity.Key.kid(device_key) ->
        Ecto.Changeset.add_error(changeset, :kid, "is the device key's")

      true ->
        changeset
    end
  end

  # What holds a protected device's key, and the name it shows, are a
  # device client's alone, and only as its hello reported them
  # (`Prima.Device`); a passkey's row reports neither.
  defp validate_holder(changeset) do
    changeset =
      changeset
      |> Ecto.Changeset.validate_inclusion(:holder_kind, Prima.Device.holder_kinds())
      |> Ecto.Changeset.validate_change(:display_name, fn :display_name, name ->
        if Prima.Device.display_name?(name),
          do: [],
          else: [display_name: "is non-empty text of at most 64 bytes"]
      end)

    reported? = Enum.any?([:holder_kind, :display_name], &Ecto.Changeset.get_field(changeset, &1))

    if reported? and Ecto.Changeset.get_field(changeset, :source_kind) != "device_cert",
      do: Ecto.Changeset.add_error(changeset, :holder_kind, "is a device client's"),
      else: changeset
  end

  defp conflict_or_invalid(errors, changeset) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end),
      do: {:error, :conflict},
      else: {:error, Arca.Data.invalid(changeset)}
  end

  defp by_user(query, nil), do: query

  defp by_user(query, user_id) when is_binary(user_id),
    do: where(query, [p], p.user_id == ^user_id)

  defp by_standing(query, :all), do: query

  defp by_standing(query, standings) when is_list(standings) do
    names = Enum.map(standings, &standing_name/1)
    where(query, [p], p.standing in ^names)
  end

  defp by_standing(query, standing), do: by_standing(query, [standing])

  defp standing_name(standing) when standing in [:active, :suspended, :revoked, :removed],
    do: Atom.to_string(standing)

  # The row `id` of the actor's athanor, read and locked in a locking
  # transaction, handed to `change`, which answers `{:ok, row}` or
  # `{:error, reason}`; a row the athanor does not hold is `:not_found`.
  defp locked(actor, id, label, change) do
    Arca.Repo.Errors.on_file(actor, label, fn ->
      Arca.Repo.locking_transaction(fn ->
        PairedClient
        |> QueryHelpers.where_tenant(actor)
        |> where([p], p.id == ^id)
        |> Arca.Repo.one()
        |> case do
          nil -> {:error, :not_found}
          row -> change.(row)
        end
      end)
      |> case do
        {:ok, {:ok, row}} -> {:ok, row}
        {:ok, {:error, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> Arca.Data.project()
  end

  # The person's rows of the device key `changeset` enrolls, in the
  # actor's athanor, read under the person's lock its caller holds: a
  # removed one refuses, the active one is the client, and with neither a
  # new row is written.
  defp enrolled(actor, changeset) do
    case Ecto.Changeset.get_field(changeset, :source_kind) do
      "device_cert" ->
        standings =
          actor
          |> of_device_key(
            Ecto.Changeset.get_field(changeset, :user_id),
            Ecto.Changeset.get_field(changeset, :device_public_key)
          )
          |> Arca.Repo.all()

        cond do
          Enum.any?(standings, &(&1.standing == "removed")) -> {:error, :removed}
          active = Enum.find(standings, &(&1.standing == "active")) -> {:ok, active}
          true -> inserted(changeset)
        end

      _not_a_device ->
        inserted(changeset)
    end
  end

  # The device rows of the person `user_id` in the actor's athanor that
  # hold the device key `key`, oldest first.
  defp of_device_key(actor, user_id, key) do
    PairedClient
    |> QueryHelpers.where_tenant(actor)
    |> where(
      [p],
      p.user_id == ^user_id and p.source_kind == "device_cert" and p.device_public_key == ^key
    )
    |> order_by([p], asc: p.inserted_at, asc: p.id)
  end

  # A device's removal ends what stands on every row of its key there, so
  # no certificate of that key outlives it, whatever rows the key has.
  # arca:unscoped-ok the rows are the actor's athanor's, scoped by `of_device_key/3`.
  defp removed(actor, %PairedClient{} = row) do
    with {:ok, retired} <- retire(row, "removed") do
      others =
        actor
        |> of_device_key(row.user_id, row.device_public_key)
        |> where([p], p.id != ^row.id)
        |> select([p], p.id)
        |> Arca.Repo.all()

      %{session_hashes: hashes} = retire_dependents!(others)
      {:ok, Map.update!(retired, :revoked_session_hashes, &Enum.uniq(&1 ++ hashes))}
    end
  end

  # An installation's removal (`remove/2`): its row, the sessions made
  # through it, the certificates issued through it, and each of its
  # person's devices that no other installation or entry still certifies.
  # arca:unscoped-ok the sessions and certificates are addressed by the install row the caller locked; a device row by the athanor its certificate names.
  defp removed_install(actor, %PairedClient{} = row) do
    with {:ok, retired} <- retire(row, "removed") do
      sessions = Arca.SessionStorage.delete_via!(row.id)
      certificates = DeviceCertificates.revoke_via!(row.id)

      devices =
        certificates
        |> Enum.filter(&(&1.user_id == row.user_id))
        |> Enum.map(&{&1.athanor_id, &1.paired_client_id})
        |> Enum.uniq()
        |> Enum.filter(fn {athanor_id, client_id} ->
          there = Prima.Actor.in_athanor(actor.instance, athanor_id)
          DeviceCertificates.standing_count!(there, client_id) == 0
        end)
        |> Enum.flat_map(fn {athanor_id, client_id} ->
          PairedClient
          |> where(
            [p],
            p.id == ^client_id and p.athanor_id == ^athanor_id and
              p.source_kind == "device_cert" and p.standing == "active"
          )
          |> Arca.Repo.all()
        end)

      hashes =
        Enum.flat_map(devices, fn device ->
          {:ok, gone} = retire(device, "removed")
          gone.revoked_session_hashes
        end)

      {:ok, Map.update!(retired, :revoked_session_hashes, &Enum.uniq(&1 ++ sessions ++ hashes))}
    end
  end

  # An install row may hold its key only while no other active or removed
  # one does, read in the caller's transaction: a removed one keeps the
  # installation out until it is allowed again.
  # arca:unscoped-ok the device list's roster is server-wide: one row holds a tunnel key whoever's it is.
  defp install_free(key) do
    PairedClient
    |> where(
      [p],
      p.source_kind == "install" and p.tunnel_key == ^key and p.standing in ["active", "removed"]
    )
    |> select([p], p.standing)
    |> Arca.Repo.all()
    |> case do
      [] -> :ok
      standings -> if "removed" in standings, do: {:error, :removed}, else: {:error, :conflict}
    end
  end

  # arca:unscoped-ok the row was read and locked under the actor's athanor (`allow_again/4`).
  defp readmitted(%PairedClient{} = row) do
    row
    |> Ecto.Changeset.change(standing: "revoked", updated_at: Arca.ServerMetaStorage.now!())
    |> Arca.Repo.update()
  end

  # arca:unscoped-ok the row was read and locked under the actor's athanor (`locked/4`).
  defp retire(%PairedClient{} = row, standing) do
    with {:ok, retired} <-
           row
           |> Ecto.Changeset.change(
             standing: standing,
             updated_at: Arca.ServerMetaStorage.now!()
           )
           |> Arca.Repo.update() do
      dependents = retire_dependents!([retired.id])
      {:ok, Map.put(retired, :revoked_session_hashes, dependents.session_hashes)}
    end
  end
end
