# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ProgramStorageTest do
  # Takes a member slot through `Arca.ControlPlane`, which writes the
  # suite's CYFR's cached standing; each case saves and restores it.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ConnectionStorage
  alias Arca.ControlPlane
  alias Arca.ProgramStorage
  alias Arca.Schemas.Lease

  @claude "cyfr-claude-code claude"

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    cached = ControlPlane.cached_state(instance())
    on_exit(fn -> ControlPlane.restore_cached_state(instance(), cached) end)

    # The epoch's raise is published under this member's slot.
    node = "node-program-#{System.unique_integer([:positive])}"
    {:ok, slot} = ControlPlane.take(instance(), node, 60_000)
    {:ok, actor: Arca.Test.Actor.local(), slot: slot}
  end

  defp program(actor, name, attrs \\ %{}) do
    {:ok, row} =
      ProgramStorage.insert(
        actor,
        Map.merge(%{cap: 0, name: name, talk: "mcp", command: "npx server"}, attrs)
      )

    row
  end

  describe "insert/2" do
    test "creates a program with how CYFR talks to it", %{actor: actor} do
      assert {:ok, row} =
               ProgramStorage.insert(actor, %{
                 cap: 0,
                 name: "filesystem",
                 talk: "mcp",
                 command: "npx -y @modelcontextprotocol/server-filesystem"
               })

      assert %{
               name: "filesystem",
               talk: "mcp",
               command: "npx -y @modelcontextprotocol/server-filesystem",
               enabled: true,
               console: false,
               epoch: 1,
               revision: 0
             } = row

      assert {:ok, ^row} = ProgramStorage.get(actor, "filesystem")
    end

    test "records the actor's user as the row's creator, whatever the attrs say",
         %{actor: actor} do
      assert {:ok, %{created_by: creator}} =
               ProgramStorage.insert(actor, %{
                 cap: 0,
                 name: "created",
                 talk: "terminal",
                 created_by: "usr_someone_else"
               })

      assert creator == actor.user_id

      {:ok, updated} = ProgramStorage.update(actor, "created", %{enabled: false})

      assert updated.created_by == actor.user_id
    end

    test "stores the env, the timeout, the tool patterns and the console as given",
         %{actor: actor} do
      program(actor, "github", %{
        env: %{"GITHUB_TOKEN" => "vault:GH_TOKEN"},
        timeout_ms: 15_000,
        tool_patterns: ["issues_*"],
        console: true
      })

      assert {:ok,
              %{
                env: %{"GITHUB_TOKEN" => "vault:GH_TOKEN"},
                timeout_ms: 15_000,
                tool_patterns: ["issues_*"],
                console: true
              }} = ProgramStorage.get(actor, "github")

      # Absent, each keeps its meaning: no env, the default timeout, every
      # tool, no console.
      assert %{env: nil, timeout_ms: nil, tool_patterns: nil, console: false} =
               program(actor, "plain")
    end

    test "a name the athanor already uses is refused, and the stored row is kept",
         %{actor: actor} do
      %{id: id} = program(actor, "test-server", %{command: "old"})

      assert {:error, :exists} =
               ProgramStorage.insert(actor, %{
                 cap: 0,
                 name: "test-server",
                 talk: "mcp",
                 command: "new"
               })

      assert {:ok, [%{id: ^id, command: "old"}]} = ProgramStorage.list(actor)
    end

    # One name space across both tables of an athanor: the name a program
    # holds is not a connection's to take, nor the other way round.
    test "a name a connection holds is refused a program, and a program's a connection",
         %{actor: actor} do
      {:ok, %{id: connection}} =
        ConnectionStorage.insert(actor, %{cap: 0, name: "notion", url: "https://n.com/mcp"})

      assert {:error, :exists} =
               ProgramStorage.insert(actor, %{
                 cap: 0,
                 name: "notion",
                 talk: "mcp",
                 command: "npx n"
               })

      %{id: program} = program(actor, "github")

      assert {:error, :exists} =
               ConnectionStorage.insert(actor, %{
                 cap: 0,
                 name: "github",
                 url: "https://g.com/mcp"
               })

      assert {:ok, [%{id: ^program}]} = ProgramStorage.list(actor)
      assert {:ok, [%{id: ^connection}]} = ConnectionStorage.list(actor)

      # Another athanor's names are its own.
      other = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")

      assert {:ok, _} =
               ConnectionStorage.insert(other, %{cap: 0, name: "github", url: "https://g"})

      assert %{talk: "mcp"} = program(other, "notion")
    end

    test "a missing or malformed cap is refused as a validation error, and nothing is written",
         %{actor: actor} do
      attrs = %{name: "uncapped", talk: "mcp", command: "npx server"}

      for cap <- [:missing, nil, -1, "5", 1.5] do
        attrs = if cap == :missing, do: attrs, else: Map.put(attrs, :cap, cap)

        assert {:error, {:validation, %{cap: ["must be a non-negative integer"]}}} =
                 ProgramStorage.insert(actor, attrs)
      end

      assert {:ok, []} = ProgramStorage.list(actor)
    end

    test "a row is a program with a scratch home and no program settings", %{actor: actor} do
      row = program(actor, "plain")

      assert %{home: "scratch", home_max_bytes: nil, hosts: nil} = row

      refute Map.has_key?(row, :memory_bytes)
      refute Map.has_key?(row, :login_entry_id)
      refute Map.has_key?(row, :login_command)
      refute Map.has_key?(row, :url)

      assert {:ok, ^row} = ProgramStorage.get(actor, "plain")
    end

    test "a brain and a kept home are stored with their settings, and update writes them",
         %{actor: actor} do
      piped =
        program(actor, "claude", %{
          talk: "brain",
          command: @claude,
          home: "kept",
          home_max_bytes: 2_147_483_648
        })

      assert %{talk: "brain", home: "kept", epoch: 1} = piped
      assert {:ok, ^piped} = ProgramStorage.get(actor, "claude")

      %{id: gh, epoch: 1} = program(actor, "gh", %{home: "kept"})

      assert {:ok, bounded} =
               ProgramStorage.update(
                 actor,
                 "gh",
                 %{home: "kept", home_max_bytes: 1_073_741_824},
                 %{id: gh, epoch: 1}
               )

      assert %{epoch: 2, home: "kept", home_max_bytes: 1_073_741_824} = bounded
      assert {:ok, ^bounded} = ProgramStorage.get(actor, "gh")

      # A setting named nil is cleared.
      assert {:ok, updated} =
               ProgramStorage.update(
                 actor,
                 "gh",
                 %{home: "scratch", home_max_bytes: nil},
                 %{id: gh, epoch: 2}
               )

      assert %{epoch: 3, home: "scratch", home_max_bytes: nil} = updated

      # A store-level constraint still holds: a program is talked to in one
      # of four ways, and named one.
      for talk <- ["driven", nil] do
        assert {:error, _} =
                 ProgramStorage.insert(actor, %{cap: 0, name: "bad", talk: talk, command: "x"})
      end

      assert {:error, :not_found} = ProgramStorage.get(actor, "bad")
    end

    test "the athanor's programs stop at the caller's cap, counting no other athanor's",
         %{actor: actor} do
      other = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")

      for name <- ~w(o1 o2 o3), do: program(other, name)

      for name <- ~w(s1 s2) do
        assert {:ok, row} =
                 ProgramStorage.insert(actor, %{cap: 2, name: name, talk: "mcp", command: "x"})

        refute Map.has_key?(row, :cap)
      end

      assert {:error, :server_cap} =
               ProgramStorage.insert(actor, %{cap: 2, name: "s3", talk: "mcp", command: "x"})

      assert {:ok, [%{name: "s1"}, %{name: "s2"}]} = ProgramStorage.list(actor)

      # A deleted program frees its place: every row the athanor holds counts.
      assert {:ok, _} = ProgramStorage.delete(actor, "s1")

      assert {:ok, _} =
               ProgramStorage.insert(actor, %{cap: 2, name: "s3", talk: "mcp", command: "x"})

      assert {:error, :server_cap} =
               ProgramStorage.insert(actor, %{cap: 2, name: "s4", talk: "mcp", command: "x"})

      # 0 is no ceiling: it admits where 2 refused.
      assert {:ok, _} =
               ProgramStorage.insert(actor, %{cap: 0, name: "s4", talk: "mcp", command: "x"})

      assert {:ok, rows} = ProgramStorage.list(actor)
      assert Enum.map(rows, & &1.name) == ~w(s2 s3 s4)
    end

    # One cap across both tables of an athanor: a program and a connection
    # fill a cap of 2, and a third row of either kind is refused.
    test "a program and a connection fill a cap of two, for a third of either kind",
         %{actor: actor} do
      assert {:ok, _} =
               ProgramStorage.insert(actor, %{cap: 2, name: "p1", talk: "mcp", command: "x"})

      assert {:ok, _} =
               ConnectionStorage.insert(actor, %{cap: 2, name: "c1", url: "https://c.com/mcp"})

      assert {:error, :server_cap} =
               ProgramStorage.insert(actor, %{cap: 2, name: "p2", talk: "mcp", command: "x"})

      assert {:error, :server_cap} =
               ConnectionStorage.insert(actor, %{cap: 2, name: "c2", url: "https://c.com/mcp"})

      assert {:ok, [%{name: "p1"}]} = ProgramStorage.list(actor)
      assert {:ok, [%{name: "c1"}]} = ConnectionStorage.list(actor)

      # A connection removed frees a program's place.
      assert {:ok, _} = ConnectionStorage.delete(actor, "c1")

      assert {:ok, _} =
               ProgramStorage.insert(actor, %{cap: 2, name: "p2", talk: "mcp", command: "x"})
    end

    test "an athanor with no row is refused :not_found, and nothing is written" do
      rowless =
        Arca.Test.Actor.local(
          athanor_id: "ath_program_rowless_#{System.unique_integer([:positive])}"
        )

      assert {:error, :not_found} =
               ProgramStorage.insert(rowless, %{
                 cap: 0,
                 name: "orphan",
                 talk: "mcp",
                 command: "x"
               })

      assert {:ok, []} = ProgramStorage.list(rowless)
    end
  end

  describe "get/2" do
    test "returns a program by name", %{actor: actor} do
      program(actor, "myprogram")
      assert {:ok, %{name: "myprogram"}} = ProgramStorage.get(actor, "myprogram")
    end

    test "returns not_found for a missing program", %{actor: actor} do
      assert {:error, :not_found} = ProgramStorage.get(actor, "nonexistent")
    end

    test "a connection is no program", %{actor: actor} do
      {:ok, %{id: id}} =
        ConnectionStorage.insert(actor, %{cap: 0, name: "remote", url: "https://r.com/mcp"})

      assert {:error, :not_found} = ProgramStorage.get(actor, "remote")
      assert {:error, :not_found} = ProgramStorage.get_by_id(actor, id)
    end
  end

  describe "list/1" do
    test "returns every program of the athanor, and no connection", %{actor: actor} do
      program(actor, "s1")
      program(actor, "s2")
      {:ok, _} = ConnectionStorage.insert(actor, %{cap: 0, name: "c1", url: "https://c.com"})

      assert {:ok, rows} = ProgramStorage.list(actor)
      assert Enum.map(rows, & &1.name) == ~w(s1 s2)
    end

    test "returns an empty list when the athanor has none", %{actor: actor} do
      assert {:ok, []} = ProgramStorage.list(actor)
    end
  end

  describe "set_enabled/3" do
    test "a program already in the state asked for is written nothing, its epoch kept; " <>
           "one that moves raises its epoch once",
         %{actor: actor} do
      %{epoch: epoch} = program(actor, "gh")

      assert {:ok, {%{enabled: true, epoch: ^epoch}, false}} =
               ProgramStorage.set_enabled(actor, "gh", true)

      moved = epoch + 1

      assert {:ok, {%{enabled: false, epoch: ^moved}, true}} =
               ProgramStorage.set_enabled(actor, "gh", false)

      assert {:ok, {%{epoch: ^moved}, false}} = ProgramStorage.set_enabled(actor, "gh", false)
      assert {:ok, %{enabled: false, epoch: ^moved}} = ProgramStorage.get(actor, "gh")
      assert {:error, :not_found} = ProgramStorage.set_enabled(actor, "nobody", true)
    end
  end

  describe "delete/3" do
    test "removes a program and answers the row it removed", %{actor: actor} do
      %{id: id} = program(actor, "deleteme")

      assert {:ok, %{id: ^id, name: "deleteme"}} = ProgramStorage.delete(actor, "deleteme")
      assert {:error, :not_found} = ProgramStorage.get(actor, "deleteme")
    end

    test "a program that does not exist is not found", %{actor: actor} do
      assert {:error, :not_found} = ProgramStorage.delete(actor, "nonexistent")
    end

    # The row a person confirmed removing, by its id and epoch: another row
    # made under its name, or the row written since, is not deleted.
    test "a delete that expects a row deletes only that row at that epoch", %{actor: actor} do
      first = program(actor, "claude")
      {:ok, _} = ProgramStorage.delete(actor, "claude")
      replacement = program(actor, "claude")

      assert {:error, :stale_epoch} =
               ProgramStorage.delete(actor, "claude", %{id: first.id, epoch: 1})

      assert {:error, :stale_epoch} =
               ProgramStorage.delete(actor, "claude", %{id: replacement.id, epoch: 2})

      assert {:ok, %{id: standing}} = ProgramStorage.get(actor, "claude")
      assert standing == replacement.id

      assert {:ok, %{id: id}} =
               ProgramStorage.delete(actor, "claude", %{id: replacement.id, epoch: 1})

      assert id == replacement.id
    end
  end

  describe "update/4" do
    test "updates the named fields", %{actor: actor} do
      program(actor, "updatable", %{command: "old"})

      assert {:ok, row} = ProgramStorage.update(actor, "updatable", %{enabled: false})

      assert row.enabled == false
      assert row.command == "old"

      assert {:ok, %{command: "new", env: %{"A" => "1"}, tool_patterns: ["a_*"], console: true}} =
               ProgramStorage.update(actor, "updatable", %{
                 command: "new",
                 env: %{"A" => "1"},
                 tool_patterns: ["a_*"],
                 console: true
               })
    end

    test "returns not_found for a missing program", %{actor: actor} do
      assert {:error, :not_found} = ProgramStorage.update(actor, "nope", %{enabled: false})
    end

    # How CYFR talks to a program is recorded at create, and no update
    # writes it.
    test "an update naming talk leaves the row's talk as created", %{actor: actor} do
      %{id: id} = program(actor, "terminal", %{talk: "terminal"})

      assert {:ok, %{talk: "terminal", epoch: 2, enabled: false}} =
               ProgramStorage.update(actor, "terminal", %{talk: "mcp", enabled: false}, %{
                 id: id,
                 epoch: 1
               })

      assert {:ok, %{talk: "terminal"}} = ProgramStorage.get(actor, "terminal")
    end

    test "a kept row keeps the driver its command names: another or none is refused with " <>
           "nothing written",
         %{actor: actor} do
      kept = program(actor, "kept", %{talk: "brain", home: "kept", command: @claude})

      for {why, updates} <- [
            {"another driver", %{command: "cyfr-codex codex"}},
            {"no driver", %{command: "npx -y @anthropic-ai/claude-code@2.1.323"}},
            {"no command", %{command: nil}}
          ] do
        assert ProgramStorage.update(actor, "kept", updates) == {:error, :driver_fixed}, why
        assert ProgramStorage.get(actor, "kept") == {:ok, kept}, why
      end

      assert ProgramStorage.update(actor, "kept", %{home: "scratch"}) == {:error, :folder_kept}
      assert ProgramStorage.get(actor, "kept") == {:ok, kept}

      # What follows the driver's word, and what is beside the command.
      later = "cyfr-claude-code npx -y @anthropic-ai/claude-code@2.1.330"

      assert {:ok, %{epoch: 2, command: ^later}} =
               ProgramStorage.update(actor, "kept", %{command: later})

      assert {:ok, %{epoch: 3, enabled: false}} =
               ProgramStorage.update(actor, "kept", %{enabled: false})

      # A scratch folder keeps no records, so its driver may change.
      program(actor, "scratch", %{talk: "brain", command: @claude})

      assert {:ok, %{epoch: 2}} =
               ProgramStorage.update(actor, "scratch", %{command: "cyfr-codex codex"})
    end

    # A kept folder's driver decides which program reads that disk: two
    # brains' drivers are not one, though both are talked to as a brain.
    test "a kept brain's command from one driver to another is refused, though both talk brain",
         %{actor: actor} do
      kept = program(actor, "coder", %{talk: "brain", home: "kept", command: @claude})

      assert ProgramStorage.update(actor, "coder", %{command: "cyfr-codex codex"}) ==
               {:error, :driver_fixed}

      assert ProgramStorage.get(actor, "coder") == {:ok, kept}
    end

    test "a kept program whose command names no driver takes a driver's command",
         %{actor: actor} do
      program(actor, "bare", %{
        talk: "brain",
        home: "kept",
        command: "npx -y @anthropic-ai/claude-code@2.1.323"
      })

      assert {:ok, %{epoch: 2, command: @claude}} =
               ProgramStorage.update(actor, "bare", %{command: @claude})
    end
  end

  describe "epochs" do
    test "a row is inserted at epoch 1 and every write raises it in the same statement",
         %{actor: actor} do
      %{id: id, epoch: 1, revision: 0} = program(actor, "epochal")

      assert {:ok, %{epoch: 2, revision: 1}} =
               ProgramStorage.update(actor, "epochal", %{enabled: false})

      assert {:ok, %{epoch: 3, revision: 2}} = ProgramStorage.bump_epoch(actor, id)
      assert {:ok, %{epoch: 3, revision: 2}} = ProgramStorage.get_by_id(actor, id)
      assert {:ok, %{epoch: 4, revision: 3}} = ProgramStorage.bump_epoch(actor, id, 3)
    end

    test "a raise under a slot taken over after the member read it publishes nothing",
         %{actor: actor, slot: slot} do
      %{id: id} = program(actor, "held")

      # The member still believes it holds the slot; the row says otherwise.
      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1, fence: 9]
        )

      assert ControlPlane.held?(instance())
      assert {:error, :not_owner} = ProgramStorage.bump_epoch(actor, id)
      assert {:error, :not_owner} = ProgramStorage.bump_epoch(actor, id, 1)
      assert {:ok, %{epoch: 1, revision: 0}} = ProgramStorage.get_by_id(actor, id)
    end

    test "a raise under a slot that ran out with no successor publishes nothing",
         %{actor: actor, slot: slot} do
      %{id: id} = program(actor, "lapsed")
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [lease_until: past]
        )

      assert {:error, :not_owner} = ProgramStorage.bump_epoch(actor, id)
      assert {:ok, %{epoch: 1}} = ProgramStorage.get_by_id(actor, id)
    end

    test "a member that holds no slot where a claimant runs raises nothing", %{actor: actor} do
      %{id: id} = program(actor, "slotless")
      previous = Application.get_env(:arca, :control_plane_claim_enabled)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:arca, :control_plane_claim_enabled),
          else: Application.put_env(:arca, :control_plane_claim_enabled, previous)
      end)

      Application.put_env(:arca, :control_plane_claim_enabled, true)
      ControlPlane.forget(instance())
      ControlPlane.forget_generation(instance())
      ControlPlane.record(instance(), :unclaimed)

      assert {:error, :not_owner} = ProgramStorage.bump_epoch(actor, id)
      assert {:ok, %{epoch: 1}} = ProgramStorage.get_by_id(actor, id)
    end

    test "another athanor's row is not found, and is not raised", %{actor: actor} do
      theirs = Arca.Test.Actor.local(athanor_id: "ath_program_theirs", user_id: "user_theirs")
      Arca.Test.Actor.ensure_athanor_row(theirs.athanor_id)
      %{id: id} = program(theirs, "theirs")

      assert {:error, :not_found} = ProgramStorage.bump_epoch(actor, id)
      assert {:ok, %{epoch: 1}} = ProgramStorage.get_by_id(theirs, id)
    end

    test "a write naming the epoch it read is refused once the row has moved on",
         %{actor: actor} do
      %{id: id} = program(actor, "casrow", %{command: "x"})

      assert {:ok, %{epoch: 2}} =
               ProgramStorage.update(actor, "casrow", %{command: "y"}, %{id: id, epoch: 1})

      assert {:error, :stale_epoch} =
               ProgramStorage.update(actor, "casrow", %{command: "z"}, %{id: id, epoch: 1})

      assert {:error, :stale_epoch} = ProgramStorage.bump_epoch(actor, id, 1)
      assert {:ok, %{command: "y", epoch: 2}} = ProgramStorage.get(actor, "casrow")

      assert {:error, :not_found} =
               ProgramStorage.update(actor, "absent", %{enabled: true}, %{id: id, epoch: 2})
    end

    # The row a write expects is the row it read, by its id: another row
    # made under the name at the same epoch is not written.
    test "a write naming the row it read is refused on another row under the name",
         %{actor: actor} do
      %{id: first} = program(actor, "reborn", %{command: "x"})
      assert {:ok, _} = ProgramStorage.delete(actor, "reborn")
      %{id: second, epoch: 1} = program(actor, "reborn", %{command: "y"})

      assert {:error, :stale_epoch} =
               ProgramStorage.update(actor, "reborn", %{command: "z"}, %{id: first, epoch: 1})

      assert {:ok, %{id: ^second, command: "y", epoch: 1}} = ProgramStorage.get(actor, "reborn")
    end

    test "the fence reads each named row with its athanor's status, in its own athanor only" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")
      a = program(actor_a, "fenced")
      b = program(actor_b, "fenced")

      assert {:ok, rows} =
               ProgramStorage.fenced(instance(), [
                 {actor_a.athanor_id, a.id},
                 {actor_a.athanor_id, b.id},
                 {actor_b.athanor_id, b.id}
               ])

      assert %{row: %{id: a_id}} = rows[{actor_a.athanor_id, a.id}]
      assert a_id == a.id
      assert %{row: %{id: b_id}} = rows[{actor_b.athanor_id, b.id}]
      assert b_id == b.id
      refute Map.has_key?(rows, {actor_a.athanor_id, b.id})
    end
  end

  describe "standing/2" do
    test "names the ids that keep a home, across athanors, an archived one's alike" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")

      kept = program(actor_a, "kept", %{talk: "brain", home: "kept"})
      scratch = program(actor_a, "scratch", %{talk: "brain"})

      {:ok, connection} =
        ConnectionStorage.insert(actor_a, %{cap: 0, name: "web", url: "https://a.com/mcp"})

      archived = program(actor_b, "kept", %{talk: "terminal", home: "kept"})
      Arca.Test.Actor.archive!("ath_b")

      ids = [kept.id, scratch.id, connection.id, archived.id, "prg_no-such-row"]
      assert {:ok, standing} = ProgramStorage.standing(instance(), ids)
      assert Enum.sort(standing) == Enum.sort([kept.id, archived.id])

      assert {:ok, []} = ProgramStorage.standing(instance(), [])
    end
  end

  describe "tenant isolation" do
    test "different athanors hold different programs under one name" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")
      program(actor_a, "shared-name", %{command: "a"})
      program(actor_b, "shared-name", %{command: "b"})

      assert {:ok, %{command: "a"}} = ProgramStorage.get(actor_a, "shared-name")
      assert {:ok, %{command: "b"}} = ProgramStorage.get(actor_b, "shared-name")
    end

    test "a program of one athanor is neither read nor written from another" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")
      theirs = program(actor_b, "isolated", %{command: "b"})

      assert {:ok, []} = ProgramStorage.list(actor_a)
      assert {:error, :not_found} = ProgramStorage.get(actor_a, "isolated")
      assert {:error, :not_found} = ProgramStorage.get_by_id(actor_a, theirs.id)
      assert {:error, :not_found} = ProgramStorage.update(actor_a, "isolated", %{command: "a"})
      assert {:error, :not_found} = ProgramStorage.delete(actor_a, "isolated")
      assert {:ok, ^theirs} = ProgramStorage.get(actor_b, "isolated")
    end

    test "delete only affects its own athanor" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")
      program(actor_a, "isolated")
      program(actor_b, "isolated")

      assert {:ok, _} = ProgramStorage.delete(actor_a, "isolated")
      assert {:error, :not_found} = ProgramStorage.get(actor_a, "isolated")
      assert {:ok, _} = ProgramStorage.get(actor_b, "isolated")
    end
  end

  describe "driver/1" do
    # The one answer to which driver a program row runs: by the driver's
    # name or by the path the box installs it at, and nothing else.
    test "a command's first word names a driver by its name or its installed path" do
      for {command, driver} <- [
            {"cyfr-codex npx -y @openai/codex@0.167.0", "cyfr-codex"},
            {"/opt/cyfr/bin/cyfr-codex npx -y @openai/codex@0.167.0", "cyfr-codex"},
            {"cyfr-claude-code npx -y @anthropic-ai/claude-code", "cyfr-claude-code"},
            {"/opt/cyfr/bin/cyfr-claude-code npx -y @anthropic-ai/claude-code",
             "cyfr-claude-code"},
            {"npx -y @openai/codex@0.167.0", nil},
            {"/opt/cyfr-codex npx -y @openai/codex@0.167.0", nil},
            {"./cyfr-codex npx", nil},
            {"/opt/cyfr/bin/cyfr-codexx npx", nil},
            {"", nil},
            {nil, nil}
          ] do
        assert ProgramStorage.driver(%{command: command}) == driver, inspect(command)
      end

      assert ProgramStorage.driver(%{}) == nil
    end
  end
end

defmodule Arca.ProgramStorageCapRaceTest do
  @moduledoc """
  Creates racing for an athanor's last places, and for one name, each on
  a connection of its own outside the sandbox: an insert of either table
  locks the athanor's row, counts both tables, checks the name in both
  and inserts in one transaction, so exactly `cap` of them land, or one
  of a name, and the rest are refused.

  The locking transaction's one write lock serializes them. Each case
  works in an athanor of its own, whose rows it deletes when it ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ConnectionStorage
  alias Arca.ProgramStorage
  alias Arca.Schemas.{Athanor, Connection, Program}
  alias Ecto.Adapters.SQL.Sandbox

  @cap 3
  @creates 8

  # A connection outside the sandbox, on the suite's pool, with the
  # calling process bound to the suite's CYFR for its length.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  setup do
    athanor = "ath_program_cap_race_#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(p in Program, where: p.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(c in Connection, where: c.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(a in Athanor, where: a.id == ^athanor))
      end)
    end)

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor, user_id: "user_cap_race")}
  end

  # Programs and connections in turn, each racing the others.
  defp create(actor, i, name, cap) do
    Task.async(fn ->
      unboxed(fn ->
        if rem(i, 2) == 0,
          do: ProgramStorage.insert(actor, %{cap: cap, name: name, talk: "mcp", command: "x"}),
          else: ConnectionStorage.insert(actor, %{cap: cap, name: name, url: "https://x.com"})
      end)
    end)
  end

  defp rows(actor) do
    unboxed(fn ->
      {:ok, programs} = ProgramStorage.list(actor)
      {:ok, connections} = ConnectionStorage.list(actor)
      programs ++ connections
    end)
  end

  test "concurrent creates of both kinds stop at the cap", %{actor: actor} do
    answers =
      for(i <- 1..@creates, do: create(actor, i, "race-#{i}", @cap))
      |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == @cap
    assert Enum.count(answers, &(&1 == {:error, :server_cap})) == @creates - @cap
    assert length(rows(actor)) == @cap
  end

  test "concurrent creates of one name across both kinds leave one row", %{actor: actor} do
    answers =
      for(i <- 1..@creates, do: create(actor, i, "one-name", 0))
      |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == 1
    assert Enum.count(answers, &(&1 == {:error, :exists})) == @creates - 1
    assert [%{name: "one-name"}] = rows(actor)
  end
end
