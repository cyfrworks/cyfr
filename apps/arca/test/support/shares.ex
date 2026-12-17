# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Shares do
  @moduledoc """
  The rows a share test acts on, written through the storage facades as
  the layer above writes them: people, their own athanors, shared threads
  and their people, vault entries and shares.
  """

  @destination ~s({"hosts":["api.example.com"],"methods":["GET"],"paths":["/v1/"],"scheme":"https"})

  @doc "A destination naming methods and paths, as a shared entry's must."
  @spec destination() :: String.t()
  def destination, do: @destination

  defp server, do: Arca.Test.Actor.platform()
  defp uniq, do: System.unique_integer([:positive])

  @doc "A person row."
  @spec person!(map()) :: map()
  def person!(overrides \\ %{}) do
    n = uniq()
    now = DateTime.utc_now()

    {:ok, user} =
      Arca.Test.People.mint(
        server(),
        Map.merge(
          %{
            id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
            provider: "github",
            email: "sh#{n}@example.com",
            email_verified: true,
            first_seen_at: now,
            last_seen_at: now,
            created_at: now,
            updated_at: now
          },
          overrides
        )
      )

    user
  end

  @doc """
  A person with their own athanor: `%{user: _, athanor: _,
  actor: _}`, the actor the owner's own, naming them.
  """
  @spec owner!() :: %{user: map(), athanor: map(), actor: Prima.Actor.t()}
  def owner! do
    user = person!()
    n = uniq()

    {:ok, athanor} =
      Arca.Athanors.insert(server(), %{
        name: "Own #{n}",
        slug: "sh-own-#{n}",
        owner_user_id: user.id,
        created_by: user.id
      })

    %{
      user: user,
      athanor: athanor,
      actor: %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        athanor_id: athanor.id,
        user_id: user.id,
        scope: :athanor
      }
    }
  end

  @doc """
  A shared thread its first member (a person id) made, with the others
  seated in it by them, each admitted at the door first
  (`Arca.Test.People.admit!/1`), as a seat takes only a person in this
  CYFR.
  """
  @spec thread!([String.t(), ...]) :: map()
  def thread!([first | others]) do
    {:ok, thread} =
      Arca.SharedThreads.create(server(), %{title: "T#{uniq()}", created_by: first})

    for user_id <- others do
      {:ok, _seat} =
        Arca.SharedThreadMembers.seat(
          server(),
          thread.id,
          Arca.Test.People.admit!(user_id),
          first
        )
    end

    thread
  end

  @doc "A vault entry of the actor's athanor, attach-only, of kind `api_key` and shareable."
  @spec entry!(Prima.Actor.t(), map()) :: map()
  def entry!(actor, over \\ %{}) do
    {:ok, entry} =
      Arca.VaultStorage.put(
        actor,
        Map.merge(
          %{
            name: "key-#{uniq()}",
            kind: "api_key",
            provider_hint: "example.com",
            sealed_payload: "sealed-bytes",
            binding_digest: "sha256:d0",
            destination: @destination
          },
          over
        )
      )

    entry
  end

  @doc """
  `Arca.Shares.create/3` under a caller's check that admits, unless `opts`
  names one: a storage test is about the write, not the confirmation the
  identity domain spends there (`Sanctum.Shares`).
  """
  @spec create(Prima.Actor.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create(actor, attrs, opts \\ []),
    do: Arca.Shares.create(actor, attrs, Keyword.put_new(opts, :verify, fn -> :ok end))

  @doc "A share of `entry_id` to `everyone`, or to the audience `attrs` names."
  @spec share!(Prima.Actor.t(), String.t(), map()) :: map()
  def share!(actor, entry_id, attrs \\ %{}) do
    {:ok, share} = create(actor, Map.merge(%{entry_id: entry_id, audience: "everyone"}, attrs))
    share
  end

  @doc """
  The live frame credential of a visit through `share` by `visitor` (an
  `owner!/0`'s), in the visitor's own athanor.
  """
  @spec visit_frame!(map(), map()) :: map()
  def visit_frame!(visitor, share) do
    {:ok, frame} =
      Arca.FrameCredentials.mint(visitor.actor, %{
        user_id: visitor.user.id,
        publisher: "local",
        name: "board",
        version: "1.0.0",
        version_digest: "sha256:" <> String.duplicate("b", 64),
        frame_id: "frm_#{uniq()}",
        source_kind: "session",
        source_id: "c2Vzc2lvbg",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second),
        share_id: share.id
      })

    frame
  end

  @doc """
  A use of a share of the owner's athanor (`owner`, its actor) by the
  person `visitor_id`, from a live frame credential in the visitor's own
  athanor (`visitor`, its actor): what a visit's root is admitted with
  (`Arca.Execution.admit/3`'s `:share_use`), whose visitor its row names.
  The share, of a tincture with everyone, is written through its schema's
  changeset, so the owner's athanor need not be its actor's person's own,
  as `create/3` requires: what a use is checked against at admission is
  the share's row and the frame's.
  """
  @spec use!(Prima.Actor.t(), Prima.Actor.t(), String.t()) :: map()
  def use!(%Prima.Actor{athanor_id: athanor_id} = owner, %Prima.Actor{} = visitor, visitor_id)
      when is_binary(visitor_id) do
    {:ok, share} =
      Arca.Repo.Errors.on_file(owner, "Arca.Test.Shares.use!", fn ->
        %{
          id: Prima.UUID7.generate_id("shr"),
          athanor_id: athanor_id,
          publisher: "local",
          name: "visited-#{uniq()}",
          audience: "everyone",
          created_by: owner.user_id || "usr_owner"
        }
        |> Arca.Schemas.Share.changeset()
        |> Arca.Repo.insert()
      end)

    frame = visit_frame!(%{actor: visitor, user: %{id: visitor_id}}, share)

    %{
      share_id: share.id,
      user_id: visitor_id,
      admitted: %{audience: share.audience, thread_id: share.thread_id},
      credential_id: frame.id
    }
  end

  @doc "The status of the share `share_id` of the actor's athanor."
  @spec share_status(Prima.Actor.t(), String.t()) :: String.t()
  def share_status(actor, share_id) do
    {:ok, share} = Arca.Shares.get(actor, share_id)
    share.status
  end
end
