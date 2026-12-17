# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.People do
  @moduledoc """
  A test's person rows, written straight into the sandbox: the `users`
  row (admission `open` unless the attributes name another). No
  installation guard runs, so a test's first person is no administrator
  and needs no setup before it. A test of the mint itself
  (`Arca.Users.mint/3`), and of the installation guard, calls the mint.
  """

  import Ecto.Query, only: [where: 2]
  require Ecto.Query

  alias Arca.Schemas.User

  @doc """
  Write the person `user_attrs`, as `Arca.Users.mint/3` writes them, and
  run `opts[:also]` after them in the same transaction, handed the person,
  as the mint's `also:` runs. Answers `{:ok, person}`, the person as a
  plain map, or the refusal of a row that does not validate or of the
  closure.
  """
  @spec mint(Prima.Actor.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def mint(%Prima.Actor{scope: :platform}, user_attrs, opts \\ []) do
    user_attrs =
      user_attrs |> Map.new() |> Map.delete(:provider) |> Map.put_new(:admission, "open")

    also = Keyword.get(opts, :also, fn _person -> :ok end)

    Arca.Repo.transaction(fn ->
      with {:ok, user} <- %User{} |> User.changeset(user_attrs) |> Arca.Repo.insert(),
           :ok <- also.(Arca.Data.project(user)) do
        user
      else
        {:error, %Ecto.Changeset{} = changeset} ->
          Arca.Repo.rollback(Arca.Data.invalid(changeset))

        {:error, reason} ->
          Arca.Repo.rollback(reason)
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Give the person `user_id` an account at `https://dir.example`: its
  identity row and this home's cached head of it, at `opts[:head]` (a
  fresh digest by default), as a first read of its log leaves them.
  Answers `%{identifier: identifier, head: head}`.
  """
  @spec account!(String.t(), keyword()) :: %{identifier: String.t(), head: String.t()}
  def account!(user_id, opts \\ []) when is_binary(user_id) do
    n = System.unique_integer([:positive])
    identifier = Keyword.get(opts, :identifier, "per_" <> Prima.Digest.sha256_hex("account-#{n}"))
    head = Keyword.get(opts, :head, Prima.Digest.sha256("head-#{n}"))
    system = Arca.Test.Actor.platform()

    {:ok, _row} =
      Arca.PersonIdentities.create(system, %{
        user_id: user_id,
        identifier: identifier,
        directory_url: "https://dir.example",
        head_hash: head
      })

    {:ok, _head} =
      Arca.DirectoryHeads.put(system, %{
        identifier: identifier,
        genesis: "genesis-bytes",
        directory_url: "https://dir.example",
        head_hash: head,
        state: "{}",
        keys_added: "{}"
      })

    %{identifier: identifier, head: head}
  end

  @doc """
  Take away what `admit!/1` wrote of the people `user_ids`: the allows of
  their accounts, their identity rows and the heads cached of those
  accounts. For a case that wrote outside its sandbox and removes what it
  wrote.
  """
  @spec forget!([String.t()]) :: :ok
  def forget!(user_ids) when is_list(user_ids) do
    held =
      Arca.Repo.all(
        Ecto.Query.from(p in Arca.Schemas.PersonIdentity,
          where: p.user_id in ^user_ids,
          select: p.identifier
        )
      )

    Arca.Repo.delete_all(
      Ecto.Query.from(e in Arca.Schemas.ServerAllowlistEntry, where: e.value in ^held)
    )

    Arca.Repo.delete_all(
      Ecto.Query.from(p in Arca.Schemas.PersonIdentity, where: p.user_id in ^user_ids)
    )

    Arca.Repo.delete_all(
      Ecto.Query.from(h in Arca.Schemas.DirectoryHead, where: h.identifier in ^held)
    )

    :ok
  end

  @doc """
  Admit the person `user_id` at the door as a sign-in leaves them: an
  account (`account!/2`) and an allow of its identifier in force, what
  the door's one rule reads (`Arca.Doors.admitted_people/0`). Answers
  `user_id`, so a person is made and admitted in one pipe; a person
  already admitted stays as they are. An id no row names yet, a test's
  bare person id, is written its row first (`mint/3`).
  """
  @spec admit!(String.t()) :: String.t()
  def admit!(user_id) when is_binary(user_id) do
    system = Arca.Test.Actor.platform()

    unless Arca.Repo.exists?(where(User, id: ^user_id)) do
      now = DateTime.utc_now()

      {:ok, _person} =
        mint(system, %{
          id: user_id,
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        })
    end

    identifier =
      case Arca.PersonIdentities.get(system, user_id) do
        {:ok, %{identifier: identifier}} -> identifier
        {:error, :not_found} -> account!(user_id).identifier
      end

    case Arca.Doors.insert(system, %{
           kind: "identifier",
           value: identifier,
           effect: "allow",
           status: "allowed",
           added_by: "suite"
         }) do
      {:ok, _allow} -> :ok
      {:error, :already_exists} -> :ok
    end

    user_id
  end
end
