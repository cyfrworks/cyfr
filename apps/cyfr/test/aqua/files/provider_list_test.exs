# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule Aqua.Files.ProviderListTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# A store that refuses the Aqua crew listing with a typed refusal.
defmodule Aqua.Files.ProviderListTest.TypedRefusalCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :database_error}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# A store that holds the soul's file but cannot give it.
defmodule Aqua.Files.ProviderListTest.UnreadableSoul do
  @moduledoc false
  use Arca.Storage.TestDouble

  # The soul's one object, read under its revision's prefix as the unit's
  # own name.
  @soul List.last(Aqua.Files.Path.soul_file())

  def get(actor, path) do
    if List.last(path) == @soul,
      do: {:error, :eacces},
      else: Arca.Adapters.Local.get(actor, path)
  end
end

# A store that cannot give one crew member's file, the explorer the test
# makes.
defmodule Aqua.Files.ProviderListTest.UnreadableRole do
  @moduledoc false
  use Arca.Storage.TestDouble

  @explorer List.last(Aqua.Files.Path.agent_file("explorer"))

  def get(actor, path) do
    if List.last(path) == @explorer,
      do: {:error, :eacces},
      else: Arca.Adapters.Local.get(actor, path)
  end
end

# A store that answers, and holds no soul and no crew member.
defmodule Aqua.Files.ProviderListTest do
  @moduledoc """
  The `aqua` tool's list answers the agents it read or refuses: a crew
  listing the store refuses, or a soul it holds but cannot give, is refused
  (a raw storage answer as `{:unavailable, "Storage"}`, as the tool's other
  reads refuse it), never the guides alone, which would read as an athanor
  with no assistant. A crew member that cannot be read stays out of the
  crew, and an athanor that holds no agents answers its guides.
  """

  use ExUnit.Case, async: false

  alias Aqua.Files.ProviderListTest.{
    TypedRefusalCrew,
    UnreadableRole,
    UnreadableCrew,
    UnreadableSoul
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "aqua_list_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf(test_path)
    end)

    n = System.unique_integer([:positive])
    user = "local|idp|aqua-list-#{n}"

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create_personal(
        Arca.Test.SuiteBoot.instance(),
        %{name: "Aqua list #{n}", owner_user_id: user, created_by: user},
        ["aqua-list-#{n}"]
      )

    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    :ok = Sanctum.TestContext.shipped!(athanor.id)
    {:ok, ctx: %{Sanctum.TestContext.local() | user_id: user, athanor_id: athanor.id}}
  end

  # The storage adapter for the rest of the test.
  defp storage!(adapter) do
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, adapter)
  end

  defp list(ctx), do: Aqua.Ops.call_tool("aqua", ctx, %{"action" => "list", "detail" => true})

  defp names(%{guides: guides}), do: Enum.map(guides, & &1.name)

  # A crew member the athanor made: the seed ships none.
  defp explorer!(ctx) do
    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        Aqua.Files.Path.crew_file("explorer"),
        "---\ntitle: Explorer\nbrain_ref: r:local.openrouter\nmodel: google/gemini-2.5-pro\n---\n"
      )
  end

  @guides ["reagent-guide", "tincture-guide", "integration-guide"]

  test "the list answers the soul, the crew and the guides", %{ctx: ctx} do
    explorer!(ctx)
    assert {:ok, listed} = list(ctx)
    assert ["aqua" | _] = names(listed)
    assert "explorer" in names(listed)
    assert Enum.take(names(listed), -3) == @guides
  end

  @tag :capture_log
  test "a crew listing the store refuses is refused as storage unavailable, never the guides alone",
       %{ctx: ctx} do
    storage!(UnreadableCrew)
    assert {:error, {:unavailable, "Storage"}} = list(ctx)
  end

  test "a typed refusal from the store passes as it came", %{ctx: ctx} do
    storage!(TypedRefusalCrew)
    assert {:error, :database_error} = list(ctx)
  end

  @tag :capture_log
  test "a soul the store holds but cannot give is refused as storage unavailable", %{ctx: ctx} do
    storage!(UnreadableSoul)
    assert {:error, {:unavailable, "Storage"}} = list(ctx)
  end

  @tag :capture_log
  test "a role that cannot be read stays out, and the list answers the rest", %{ctx: ctx} do
    # The role is listed while its file reads.
    explorer!(ctx)
    assert {:ok, listed} = list(ctx)
    assert "explorer" in names(listed)
    readable = names(listed) -- ["explorer"]

    storage!(UnreadableRole)
    assert {:ok, listed} = list(ctx)
    assert ["aqua" | _] = names(listed)
    refute "explorer" in names(listed)
    assert names(listed) == readable
  end

  test "an athanor that holds no agents answers its guides", %{ctx: ctx} do
    # Every agent the fill shipped goes, unit by unit, as a reset of the
    # whole root would take them.
    assert :ok =
             Arca.Overlay.with_internal_writes(fn ->
               Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
             end)

    # Another attempt holds the athanor's claim, so a read of its agents
    # seeds no Aqua again (`Aqua.Files.Seed`): the store answers as the
    # delete left it.
    {:ok, _held} =
      Arca.ProvisioningClaims.claim(
        Sanctum.Context.actor(ctx),
        "boot_elsewhere/seed_held",
        "first_need",
        60_000,
        :none
      )

    assert {:ok, listed} = list(ctx)
    assert names(listed) == @guides
  end
end
