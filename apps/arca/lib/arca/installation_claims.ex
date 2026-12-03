# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstallationClaims do
  @moduledoc """
  Who may mint this installation's first person, and what the CYFR's
  setup token admits.

  ## The setup token

  A CYFR has one current setup token. Its file keeps the token's digest
  alone (`Prima.Digest.sha256_hex/1`, computed by the caller at its first
  boundary): `server_meta`'s `setup_current`, written by the opening from
  its description and by a replacement while it is open (`put_current/2`),
  and `setup_spent`, the digest of the token last spent. A token admits
  when its digest is `setup_current` and not `setup_spent`, read inside
  the admission's own transaction, which writes `setup_spent` with the
  administrator's mark (`spend!/1`). The file's one writer orders that
  transaction against a replacement's and against another admission's, so
  a token admits once, a sign-in that read a token before its replacement
  and reaches its transaction after it is refused, and of two holders at
  once one is admitted. A declared restore spends the current token
  (`spend_current!/0`).

  ## The guard

  `guard!/2` is the check every person mint runs inside its own
  transaction (`Arca.Users.mint/3`), naming the mint's admission. A
  `setup` mint spends the token it is handed and is answered `:first` on a
  file with no person, the installation's first person, or `:admin` on one
  that holds people; both are born the platform administrator. A token
  that does not admit is `:setup_closed`. Every other admission needs an
  existing person's act, so on a file with no person it is refused
  `:not_set_up`.

  ## One order

  Every person mint runs in a locking transaction, whose write lock is
  the order. The mint first reads the schema fingerprint's row in
  `server_meta`, which every database this release accepts holds
  (`Arca.SchemaFingerprint`); a database without the row raises rather
  than deciding unordered.
  """

  import Ecto.Query

  require Logger

  alias Arca.Schemas.{ServerMeta, User}

  @current "setup_current"
  @spent "setup_spent"

  @typedoc """
  What the guard admits: `:first`, the installation's first person, and
  `:admin`, a person a setup token admits once people exist, each the
  platform administrator; or `:ok`, another person.
  """
  @type admitted :: :first | :admin | :ok

  @typedoc "A setup token's digest: 64 lowercase hexadecimal digits."
  @type digest :: String.t()

  @doc false
  @spec guard!(String.t(), digest() | nil) ::
          admitted() | {:error, :not_set_up | :setup_closed}
  # The first-person guard, inside the caller's locking transaction
  # (`Arca.Users.mint/3`): the mint's admission and, for `setup`, the
  # token's digest. Answers what it admits or the refusal the caller rolls
  # back with.
  # arca:db-raise-ok a transaction step: the mint that runs it rescues around its transaction.
  def guard!(admission, digest) when is_binary(admission) do
    lock_order!()

    cond do
      admission == "setup" ->
        with :ok <- spend!(digest), do: if(empty?(), do: :first, else: :admin)

      empty?() ->
        {:error, :not_set_up}

      true ->
        :ok
    end
  end

  @doc false
  @spec spend!(digest() | nil) :: :ok | {:error, :setup_closed}
  # Inside the caller's locking transaction: whether `digest` admits (it is
  # `setup_current` and not `setup_spent`, compared in constant time), and
  # if it does `setup_spent` written with it. Rolled back with the
  # caller's transaction, so a refused admission spends nothing.
  # arca:db-raise-ok a transaction step: its caller rescues around its transaction.
  def spend!(digest) do
    Arca.Repo.Errors.bound!()

    if admits?(digest, meta(@current), meta(@spent)) do
      put!(@spent, digest)
      :ok
    else
      {:error, :setup_closed}
    end
  end

  @doc false
  @spec spend_current!() :: :ok
  # Inside the declared restore's transaction (`Arca.SecurityTransitions`):
  # the current token, if any, is spent, so a token spent after the
  # snapshot was taken admits nothing after its restore.
  # arca:db-raise-ok a transaction step: the restore rescues around its transaction.
  def spend_current! do
    case meta(@current) do
      nil -> :ok
      current -> put!(@spent, current)
    end
  end

  @doc false
  @spec spent_current?() :: boolean()
  # Whether the current token, if any, is spent: the declared restore's
  # postcondition, read in its transaction.
  # arca:db-raise-ok a transaction step: the restore rescues around its transaction.
  def spent_current? do
    case meta(@current) do
      nil -> true
      current -> meta(@spent) == current
    end
  end

  @doc """
  Make `digest` the current setup token's digest, or, with `nil`, leave
  the CYFR none, in one transaction only the file's holder runs
  (`Arca.Repo.owned/3`). The token last spent stays spent, so writing a
  spent digest again opens nothing. Writes nothing when the file already
  reads so.
  """
  @spec put_current(Prima.Actor.t(), digest() | nil) ::
          :ok | {:error, :cross_tenant | :not_owner | :database_error | :instance_closed}
  def put_current(%Prima.Actor{scope: :platform} = actor, digest)
      when is_nil(digest) or is_binary(digest) do
    if current(actor) == {:ok, digest} do
      :ok
    else
      Arca.Repo.owned(actor.instance, "Arca.InstallationClaims.put_current", fn ->
        case digest do
          nil -> Arca.Repo.delete_all(from(m in ServerMeta, where: m.key == ^@current))
          digest -> put!(@current, digest)
        end

        {:ok, :written}
      end)
      |> case do
        {:ok, :written} -> :ok
        {:error, _unwritten} = refusal -> refusal
      end
    end
  end

  def put_current(%Prima.Actor{}, _digest), do: {:error, :cross_tenant}

  defp current(actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.InstallationClaims.put_current", fn ->
      {:ok, meta(@current)}
    end)
  end

  @doc """
  Whether a setup with `digest` would be admitted now: `true` when it is
  the current token's digest and not the one spent. Read outside any
  transaction and without its locks, for a surface that says setup is
  closed before it starts; the admission decides again in its
  transaction, so this answer is advice and never authority.
  """
  @spec admits(Prima.Actor.t(), digest()) ::
          {:ok, boolean()} | {:error, :cross_tenant | :database_error | :instance_closed}
  def admits(%Prima.Actor{scope: :platform} = actor, digest) when is_binary(digest) do
    Arca.Repo.Errors.on_file(actor, "Arca.InstallationClaims.admits", fn ->
      {:ok, admits?(digest, meta(@current), meta(@spent))}
    end)
  end

  def admits(%Prima.Actor{}, _digest), do: {:error, :cross_tenant}

  @doc """
  The CYFR's own setup token as its file holds it: `:open` while its
  current token is unspent, `:spent` once it is spent, `:none` with no
  current token. Read outside any transaction and without its locks.
  """
  @spec state(Prima.Actor.t()) ::
          {:ok, :open | :spent | :none}
          | {:error, :cross_tenant | :database_error | :instance_closed}
  def state(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.InstallationClaims.state", fn ->
      case {meta(@current), meta(@spent)} do
        {nil, _spent} -> {:ok, :none}
        {current, current} -> {:ok, :spent}
        _unspent -> {:ok, :open}
      end
    end)
  end

  def state(%Prima.Actor{}), do: {:error, :cross_tenant}

  # A presented digest admits when it is the current one, compared in
  # constant time since its holder chose it, and not the one last spent.
  defp admits?(digest, current, spent)
       when is_binary(digest) and is_binary(current) and byte_size(digest) == byte_size(current),
       do: Plug.Crypto.secure_compare(digest, current) and current != spent

  defp admits?(_digest, _current, _spent), do: false

  defp meta(key) do
    from(m in ServerMeta, where: m.key == ^key, select: m.value) |> Arca.Repo.one()
  end

  defp put!(key, value) do
    Arca.Repo.insert_all(
      ServerMeta,
      [%{key: key, value: value, updated_at: DateTime.utc_now()}],
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: :key
    )

    :ok
  end

  @doc """
  What the line logged once the installation gains its first person
  begins with, after the mint that made them committed
  (`first_person_made/0`): `cyfr` reads it from the cyfr service's log
  after the boot's `Cyfr.Application.not_set_up_marker/0`, which then no
  longer stands.
  """
  @spec set_up_marker() :: String.t()
  def set_up_marker, do: "[Cyfr] Set up:"

  @doc false
  @spec first_person_made() :: :ok
  # Said by `Arca.Users.mint/3` once the mint of the first person, by
  # setup, committed. Logged at the boot's notice level, so a log that
  # holds the one holds the other.
  def first_person_made do
    Logger.warning(set_up_marker() <> " this CYFR has its first person.")
  end

  # ---- internals -------------------------------------------------------------

  defp empty?, do: not Arca.Repo.exists?(from(u in User))

  # The row every first-person decision reads first (the module doc).
  # Every database this release accepts holds it; one without it has lost
  # the order, and deciding without the order is never safe.
  defp lock_order! do
    from(m in ServerMeta, where: m.key == ^Arca.SchemaFingerprint.key(), select: m.key)
    |> Arca.Repo.one()
    |> case do
      nil ->
        raise "Arca.InstallationClaims found no schema fingerprint row to order " <>
                "first-person decisions on; recreate the database (Arca.SchemaFingerprint)."

      _key ->
        :ok
    end
  end
end
