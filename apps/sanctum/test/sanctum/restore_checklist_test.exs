# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.RestoreChecklistTest do
  @moduledoc """
  The restore checklist (`Sanctum.Pairing.restore_checklist/1`) of a
  person a declared restore found with an API key and a shared entry. A
  restore revokes every share and its owner shares the entry again from
  the Vault page once they have rotated it, so a share is no item of the
  checklist. The checklist stands while a key or webhook of theirs is
  suspended or a vault entry of theirs waits to be rotated, which only a
  declared restore does: a person who has re-enabled the one and rotated
  the other reads none, whatever else the restore revoked of theirs.
  """

  use ExUnit.Case, async: false

  alias Arca.SecurityTransitions
  alias Sanctum.{Pairing, TestContext}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp key!(athanor_id, user_id) do
    now = DateTime.utc_now()
    id = Prima.UUID7.generate_id("key")

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.ApiKey, [
        %{
          id: id,
          name: "key-#{System.unique_integer([:positive])}",
          key_hash: :crypto.strong_rand_bytes(32),
          key_prefix: "cyfr_sk_rs",
          scope: "[]",
          revoked: false,
          suspended: false,
          created_by: user_id,
          athanor_id: athanor_id,
          inserted_at: now,
          updated_at: now
        }
      ])

    id
  end

  test "lists the suspended key and the entry to rotate, never the share, and stands until " <>
         "the key is re-enabled and the entry rotated" do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "local|local|checklist-#{n}", provider: "local"})

    own = Sanctum.Test.People.athanor!(user)
    ctx = %{TestContext.local(:prism) | user_id: user.id, athanor_id: own.id}
    actor = Sanctum.Context.actor(ctx)

    key_id = key!(own.id, user.id)
    entry = Arca.Test.Shares.entry!(actor)
    share = Arca.Test.Shares.share!(actor, entry.id)

    assert {:ok, nil} = Pairing.restore_checklist(ctx)

    {:ok, restore_id} = SecurityTransitions.mark_restore(Prima.Actor.system(ctx.instance), :none)

    assert {:ok, %{restore_id: ^restore_id, revoked_share_ids: revoked}} =
             SecurityTransitions.restore(ctx.instance, slot: :none)

    assert revoked == [share.id]

    assert {:ok, list} = Pairing.restore_checklist(ctx)
    assert [%{id: ^key_id, athanor_id: athanor_id}] = list.api_keys
    assert athanor_id == own.id
    assert list.webhooks == []
    assert Enum.map(list.vault_entries, & &1.id) == [entry.id]
    refute inspect(list) =~ share.id

    # The key re-enabled, the entry still waits to be rotated: the
    # checklist stands with it alone.
    assert {:ok, _key} =
             Arca.ApiKeyStorage.reenable(actor, user.id, key_id, verify: fn _row -> :ok end)

    assert {:ok, list} = Pairing.restore_checklist(ctx)
    assert list.api_keys == []
    assert Enum.map(list.vault_entries, & &1.id) == [entry.id]

    # The entry rotated, nothing a restore alone marks is left: the
    # checklist stands no longer, though the share stays revoked until it
    # is shared again.
    plan = %{
      expected_rev: 0,
      field_names: entry.field_names,
      sealed_payload: "sealed-rotated",
      status: "active",
      rebind: nil
    }

    assert {:ok, _rev} = Arca.VaultStorage.commit_payload(actor, entry.id, plan)

    assert {:ok, nil} = Pairing.restore_checklist(ctx)
    assert Arca.Test.Shares.share_status(actor, share.id) == "revoked"
  end

  # A person with no API key or webhook still has entries to rotate after
  # a restore, and is shown them.
  test "stands for a person whose restore marked only a vault entry to rotate" do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "local|local|entry-only-#{n}", provider: "local"})

    own = Sanctum.Test.People.athanor!(user)
    ctx = %{TestContext.local(:prism) | user_id: user.id, athanor_id: own.id}
    entry = Arca.Test.Shares.entry!(Sanctum.Context.actor(ctx))

    {:ok, _restore_id} =
      SecurityTransitions.mark_restore(Prima.Actor.system(ctx.instance), :none)

    assert {:ok, _} = SecurityTransitions.restore(ctx.instance, slot: :none)

    assert {:ok, list} = Pairing.restore_checklist(ctx)
    assert list.api_keys == [] and list.webhooks == []
    assert Enum.map(list.vault_entries, & &1.id) == [entry.id]
  end

  test "a context naming no person reads none" do
    assert {:error, :unauthenticated} =
             Pairing.restore_checklist(%{TestContext.local(:prism) | user_id: nil})
  end
end
