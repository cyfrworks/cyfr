# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ConnectionStorageTest do
  # Takes a member slot through `Arca.ControlPlane`, which writes the
  # suite's CYFR's cached standing; each case saves and restores it.
  use ExUnit.Case, async: false

  alias Arca.ConnectionStorage
  alias Arca.ControlPlane
  alias Arca.ProgramStorage

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    cached = ControlPlane.cached_state(instance())
    on_exit(fn -> ControlPlane.restore_cached_state(instance(), cached) end)

    # The epoch's raise is published under this member's slot.
    node = "node-connection-#{System.unique_integer([:positive])}"
    {:ok, _slot} = ControlPlane.take(instance(), node, 60_000)
    {:ok, actor: Arca.Test.Actor.local()}
  end

  defp connection(actor, name, attrs \\ %{}) do
    {:ok, row} =
      ConnectionStorage.insert(
        actor,
        Map.merge(%{cap: 0, name: name, url: "https://#{name}.example.com/mcp"}, attrs)
      )

    row
  end

  describe "insert/2" do
    test "creates a connection at its URL, with its headers as given", %{actor: actor} do
      assert {:ok, row} =
               ConnectionStorage.insert(actor, %{
                 cap: 0,
                 name: "github",
                 url: "https://mcp.github.com/mcp",
                 headers: %{"Authorization" => "vault:GH_TOKEN"},
                 timeout_ms: 15_000,
                 tool_patterns: ["issues_*"]
               })

      assert %{
               name: "github",
               url: "https://mcp.github.com/mcp",
               headers: %{"Authorization" => "vault:GH_TOKEN"},
               timeout_ms: 15_000,
               tool_patterns: ["issues_*"],
               console: false,
               enabled: true,
               epoch: 1,
               revision: 0,
               created_by: created_by
             } = row

      assert created_by == actor.user_id
      refute Map.has_key?(row, :command)
      refute Map.has_key?(row, :talk)
      assert {:ok, ^row} = ConnectionStorage.get(actor, "github")

      # Absent, each keeps its meaning: no headers, the default timeout,
      # every tool.
      assert %{headers: nil, timeout_ms: nil, tool_patterns: nil} = connection(actor, "plain")
    end

    test "a connection has a URL", %{actor: actor} do
      assert {:error, _} = ConnectionStorage.insert(actor, %{cap: 0, name: "nowhere"})
      assert {:error, _} = ConnectionStorage.insert(actor, %{cap: 0, name: "nowhere", url: nil})
      assert {:ok, []} = ConnectionStorage.list(actor)
    end

    test "a name the athanor already uses is refused, and the stored row is kept",
         %{actor: actor} do
      %{id: id} = connection(actor, "dup", %{url: "https://old.example.com/mcp"})

      assert {:error, :exists} =
               ConnectionStorage.insert(actor, %{
                 cap: 0,
                 name: "dup",
                 url: "https://new.example.com/mcp"
               })

      assert {:ok, [%{id: ^id, url: "https://old.example.com/mcp"}]} =
               ConnectionStorage.list(actor)
    end

    test "a missing or malformed cap is refused as a validation error, and nothing is written",
         %{actor: actor} do
      for cap <- [:missing, nil, -1, "5", 1.5] do
        attrs = %{name: "uncapped", url: "https://x.com/mcp"}
        attrs = if cap == :missing, do: attrs, else: Map.put(attrs, :cap, cap)

        assert {:error, {:validation, %{cap: ["must be a non-negative integer"]}}} =
                 ConnectionStorage.insert(actor, attrs)
      end

      assert {:ok, []} = ConnectionStorage.list(actor)
    end

    test "the athanor's connections stop at the caller's cap", %{actor: actor} do
      for name <- ~w(s1 s2), do: connection(actor, name, %{cap: 2})

      assert {:error, :server_cap} =
               ConnectionStorage.insert(actor, %{cap: 2, name: "s3", url: "https://a.com"})

      assert {:ok, _} = ConnectionStorage.delete(actor, "s1")
      assert %{name: "s3"} = connection(actor, "s3", %{cap: 2})
    end
  end

  describe "list/1 and get/2" do
    test "list holds every connection of the athanor, and no program", %{actor: actor} do
      connection(actor, "c2")
      connection(actor, "c1")

      {:ok, _} =
        ProgramStorage.insert(actor, %{cap: 0, name: "p1", talk: "mcp", command: "npx server"})

      assert {:ok, rows} = ConnectionStorage.list(actor)
      assert Enum.map(rows, & &1.name) == ~w(c1 c2)
      assert {:error, :not_found} = ConnectionStorage.get(actor, "p1")
    end

    test "a missing connection is not found", %{actor: actor} do
      assert {:error, :not_found} = ConnectionStorage.get(actor, "nonexistent")
      assert {:error, :not_found} = ConnectionStorage.get_by_id(actor, "cnx_no-such-row")
    end
  end

  describe "set_enabled/3" do
    test "a connection already in the state asked for is written nothing, its epoch kept; " <>
           "one that moves raises its epoch once",
         %{actor: actor} do
      %{epoch: epoch} = connection(actor, "remote")

      assert {:ok, {%{enabled: true, epoch: ^epoch}, false}} =
               ConnectionStorage.set_enabled(actor, "remote", true)

      moved = epoch + 1

      assert {:ok, {%{enabled: false, epoch: ^moved}, true}} =
               ConnectionStorage.set_enabled(actor, "remote", false)

      assert {:ok, {%{epoch: ^moved}, false}} =
               ConnectionStorage.set_enabled(actor, "remote", false)

      assert {:ok, %{enabled: false, epoch: ^moved}} = ConnectionStorage.get(actor, "remote")
      assert {:error, :not_found} = ConnectionStorage.set_enabled(actor, "nobody", true)
    end
  end

  describe "update/4 and delete/3" do
    test "an update writes the URL, the headers and the rest, and raises the epoch",
         %{actor: actor} do
      %{id: id} = connection(actor, "remote", %{headers: %{"X" => "1"}})

      assert {:ok, %{epoch: 2, url: "https://moved.example.com/mcp", headers: nil}} =
               ConnectionStorage.update(
                 actor,
                 "remote",
                 %{url: "https://moved.example.com/mcp", headers: nil},
                 %{id: id, epoch: 1}
               )

      assert {:error, :stale_epoch} =
               ConnectionStorage.update(actor, "remote", %{enabled: false}, %{id: id, epoch: 1})

      assert {:ok, %{epoch: 3, enabled: false, console: true, tool_patterns: ["a_*"]}} =
               ConnectionStorage.update(actor, "remote", %{
                 enabled: false,
                 console: true,
                 tool_patterns: ["a_*"]
               })

      # What no connection holds is not written.
      assert {:ok, row} = ConnectionStorage.update(actor, "remote", %{command: "npx", name: "x"})
      refute Map.has_key?(row, :command)
      assert %{name: "remote", epoch: 4} = row
    end

    test "a delete answers the row it removed, and expects the row it names", %{actor: actor} do
      first = connection(actor, "gone")
      {:ok, _} = ConnectionStorage.delete(actor, "gone")
      replacement = connection(actor, "gone")

      assert {:error, :stale_epoch} =
               ConnectionStorage.delete(actor, "gone", %{id: first.id, epoch: 1})

      assert {:ok, %{id: id}} =
               ConnectionStorage.delete(actor, "gone", %{id: replacement.id, epoch: 1})

      assert id == replacement.id
      assert {:error, :not_found} = ConnectionStorage.get(actor, "gone")
      assert {:error, :not_found} = ConnectionStorage.delete(actor, "gone")
    end
  end

  describe "epochs" do
    test "a raise publishes the next epoch, and a stale one is refused", %{actor: actor} do
      %{id: id} = connection(actor, "epochal")

      assert {:ok, %{epoch: 2, revision: 1}} = ConnectionStorage.bump_epoch(actor, id)
      assert {:ok, %{epoch: 2, revision: 1}} = ConnectionStorage.get_by_id(actor, id)
      assert {:error, :stale_epoch} = ConnectionStorage.bump_epoch(actor, id, 1)
      assert {:ok, %{epoch: 3}} = ConnectionStorage.bump_epoch(actor, id, 2)
    end
  end

  describe "tenant isolation" do
    # A connection binds vault entries to a URL's headers: another
    # athanor's is neither read, written, raised nor removed from here.
    test "a connection of one athanor is not found from another", %{actor: actor} do
      theirs = Arca.Test.Actor.local(athanor_id: "ath_connection_theirs", user_id: "user_theirs")
      Arca.Test.Actor.ensure_athanor_row(theirs.athanor_id)
      row = connection(theirs, "isolated", %{headers: %{"Authorization" => "vault:THEIRS"}})

      assert {:ok, []} = ConnectionStorage.list(actor)
      assert {:error, :not_found} = ConnectionStorage.get(actor, "isolated")
      assert {:error, :not_found} = ConnectionStorage.get_by_id(actor, row.id)

      assert {:error, :not_found} =
               ConnectionStorage.update(actor, "isolated", %{url: "https://mine.example.com"})

      assert {:error, :not_found} = ConnectionStorage.bump_epoch(actor, row.id)
      assert {:error, :not_found} = ConnectionStorage.delete(actor, "isolated")
      assert {:ok, ^row} = ConnectionStorage.get(theirs, "isolated")

      # Its name is its athanor's: this one may hold the same.
      assert %{name: "isolated"} = connection(actor, "isolated")
      assert {:ok, ^row} = ConnectionStorage.get_by_id(theirs, row.id)
    end
  end
end
