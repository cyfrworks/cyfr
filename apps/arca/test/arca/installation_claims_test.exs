# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.InstallationClaimsTest do
  @moduledoc """
  Who may mint the installation's first person, and what the setup token
  admits, decided inside every person mint by its admission. Only setup
  makes the first person; every other admission onto an empty file is
  refused. A setup token admits when its digest is the file's current one
  and not spent, read and spent in the admitting transaction: a new person
  (`Arca.Users.mint/3`) or a person the file holds
  (`Arca.Users.set_platform_admin/4`), each marked the platform
  administrator, once, whether people exist or not.
  """

  # Takes the lease row; each case restores it.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ControlPlane, InstallationClaims, Users}
  alias Arca.Schemas.{Lease, ServerMeta, User}

  @digest Prima.Digest.sha256_hex(String.duplicate("5e", 32))
  @other Prima.Digest.sha256_hex(String.duplicate("6f", 32))

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    slot = hold_slot!()

    # The node is empty inside this test's transaction, whatever another
    # suite committed: the guard's question is about this node's people.
    Arca.Repo.delete_all(User)
    Arca.Repo.delete_all(from(m in ServerMeta, where: m.key in ["setup_current", "setup_spent"]))
    :ok = InstallationClaims.put_current(server(), @digest)
    {:ok, slot: slot}
  end

  # The writes under test are fenced by the member's slot: a claimant runs
  # and this member holds its slot. The process-wide standing and the claim
  # switch are restored after each case.
  defp hold_slot! do
    cached = Arca.ControlPlane.cached_state(Arca.Test.SuiteBoot.instance())
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      :ok = Arca.ControlPlane.restore_cached_state(Arca.Test.SuiteBoot.instance(), cached)

      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-#{System.unique_integer([:positive])}"
    {:ok, slot} = ControlPlane.take(Arca.Test.SuiteBoot.instance(), node, 60_000)
    slot
  end

  defp server, do: Arca.Test.Actor.platform()

  defp person_attrs do
    n = System.unique_integer([:positive])
    now = DateTime.utc_now()

    %{
      id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
      email: "first#{n}@example.com",
      email_verified: true,
      first_seen_at: now,
      last_seen_at: now,
      created_at: now,
      updated_at: now
    }
  end

  # A setup mint with the current token, or the digest `opts[:setup]` names.
  defp mint(opts \\ []) do
    Users.mint(
      server(),
      person_attrs(),
      Keyword.merge([admission: "setup", setup: @digest], opts)
    )
  end

  # A mint under `admission`.
  defp admitted(admission, opts \\ []) do
    Users.mint(server(), person_attrs(), [admission: admission] ++ opts)
  end

  # The person `user_id` marked under the setup token `digest`.
  defp promoted(user_id, digest, opts \\ []),
    do: Users.set_platform_admin(server(), user_id, true, [by: {:setup, digest}] ++ opts)

  defp administrator?(user_id),
    do:
      Arca.Repo.exists?(
        from(u in User, where: u.id == ^user_id and not is_nil(u.platform_admin_at))
      )

  defp administrators,
    do: Arca.Repo.aggregate(from(u in User, where: not is_nil(u.platform_admin_at)), :count)

  defp people, do: Arca.Repo.aggregate(User, :count)
  defp state, do: InstallationClaims.state(server())
  defp admits(digest \\ @digest), do: InstallationClaims.admits(server(), digest)

  # The setup rows as the file holds them: digests alone.
  defp setup_rows,
    do:
      Map.new(
        Arca.Repo.all(
          from(m in ServerMeta,
            where: m.key in ["setup_current", "setup_spent"],
            select: {m.key, m.value}
          )
        )
      )

  describe "the first person" do
    test "is made by setup, and holds the administrator's mark from the mint's transaction" do
      me = self()

      assert {:ok, %{id: id, admission: "setup"}} =
               mint(
                 also: fn person ->
                   send(me, {:marked, administrator?(person.id)})
                   :ok
                 end
               )

      # The closure runs after the row is written with its mark, inside
      # the transaction.
      assert_received {:marked, true}
      assert people() == 1
      assert administrator?(id)
      assert administrators() == 1
    end

    test "is refused to every other admission, and nothing is written" do
      for admission <- ~w(open remote invitation) do
        assert {:error, :not_set_up} = admitted(admission)
      end

      assert people() == 0
      assert administrators() == 0
      assert {:ok, :open} = state()
    end

    test "is the only one marked of those setup did not admit" do
      assert {:ok, %{id: first}} = mint()
      assert {:ok, %{id: second, admission: "open"}} = admitted("open")
      assert {:ok, %{id: third}} = admitted("remote")

      assert administrator?(first)
      refute administrator?(second)
      refute administrator?(third)
      assert administrators() == 1
    end

    test "once its mint commits, the log says so, after the boot's not-set-up line's marker" do
      marker = InstallationClaims.set_up_marker()
      assert marker == "[Cyfr] Set up:"

      # A refused mint and a closure's refusal make no first person, and
      # say nothing.
      refused =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :not_set_up} = admitted("open")
          assert {:error, :keys_unavailable} = mint(also: fn _ -> {:error, :keys_unavailable} end)
        end)

      refute refused =~ marker

      made = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _first} = mint() end)
      assert [_one] = String.split(made, marker) |> tl()

      # A later person, setup's included, is not the first.
      :ok = InstallationClaims.put_current(server(), @other)

      later =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} = admitted("open")
          assert {:ok, _} = mint(setup: @other)
        end)

      refute later =~ marker
    end

    test "a refusal of the mint's closure takes the mark back with the person, the token unspent" do
      assert {:error, :keys_unavailable} =
               mint(also: fn _person -> {:error, :keys_unavailable} end)

      assert people() == 0
      assert administrators() == 0
      assert {:ok, true} = admits()
    end
  end

  describe "the setup token" do
    test "admits once: a second setup with it is closed and runs no closure" do
      me = self()
      {:ok, %{id: first}} = mint()

      assert {:error, :setup_closed} =
               mint(
                 also: fn _person ->
                   send(me, :also)
                   :ok
                 end
               )

      refute_received :also
      assert people() == 1
      assert administrators() == 1
      assert administrator?(first)
      assert setup_rows() == %{"setup_current" => @digest, "setup_spent" => @digest}
    end

    test "a new token makes a new person the administrator of a file that has people, once" do
      {:ok, _first} = mint()
      {:ok, _other} = admitted("open")
      :ok = InstallationClaims.put_current(server(), @other)

      assert {:ok, %{id: id, admission: "setup"}} = mint(setup: @other)
      assert administrator?(id)
      assert administrators() == 2
      assert {:error, :setup_closed} = mint(setup: @other)
      assert people() == 3
    end

    test "a new token makes a person the file holds the administrator, once" do
      {:ok, _first} = mint()
      {:ok, %{id: held}} = admitted("open")
      :ok = InstallationClaims.put_current(server(), @other)

      assert {:ok, %{id: ^held}} = promoted(held, @other)
      assert administrator?(held)
      assert {:error, :setup_closed} = promoted(held, @other)
      assert {:ok, :spent} = state()
    end

    test "a token replaced is refused in its old form and admits in its new" do
      :ok = InstallationClaims.put_current(server(), @other)

      assert {:error, :setup_closed} = mint()
      assert {:ok, false} = admits(@digest)
      assert {:ok, %{id: id}} = mint(setup: @other)
      assert administrator?(id)
    end

    test "a token that is not the current one, none current, or none given, opens nothing" do
      assert {:error, :setup_closed} = mint(setup: @other)
      assert {:error, :setup_closed} = mint(setup: nil)
      assert {:error, :setup_closed} = mint(setup: String.upcase(@digest))

      :ok = InstallationClaims.put_current(server(), nil)
      assert {:ok, :none} = state()
      assert {:error, :setup_closed} = mint()
      assert people() == 0
    end

    test "a spent token written current again stays spent" do
      {:ok, _first} = mint()
      :ok = InstallationClaims.put_current(server(), @other)
      :ok = InstallationClaims.put_current(server(), @digest)

      assert {:ok, :spent} = state()
      assert {:error, :setup_closed} = mint()
    end

    test "an administrator's opening spends it: the mark stays and the token admits no one after" do
      {:ok, %{id: first}} = mint()
      :ok = InstallationClaims.put_current(server(), @other)

      assert {:ok, %{id: ^first}} = promoted(first, @other)
      assert administrator?(first)
      assert {:error, :setup_closed} = mint(setup: @other)
    end

    test "marks only an active person, and a refusal leaves the token unspent" do
      {:ok, %{id: first}} = mint()
      {:ok, %{id: held}} = admitted("open")
      :ok = InstallationClaims.put_current(server(), @other)

      {1, _} =
        Arca.Repo.update_all(from(u in User, where: u.id == ^held), set: [status: "denied"])

      assert {:error, :not_active} = promoted(held, @other)

      assert {:error, :keys_unavailable} =
               promoted(first, @other, also: fn _ -> {:error, :keys_unavailable} end)

      assert {:ok, true} = admits(@other)
      refute administrator?(held)
    end

    test "clears no mark" do
      {:ok, %{id: first}} = mint()

      assert {:error, :not_admin} =
               Users.set_platform_admin(server(), first, false, by: {:setup, @digest})

      assert administrator?(first)
    end
  end

  describe "admits/2 and state/1, the token's answers read without its locks" do
    test "answers what an admission would: open, then closed once spent" do
      assert {:ok, true} = admits()
      assert {:ok, :open} = state()
      {:ok, _first} = mint()
      assert {:ok, false} = admits()
      assert {:ok, :spent} = state()
      assert {:error, :setup_closed} = mint()
    end

    test "is refused to any actor but the platform's" do
      actor = %Prima.Actor{instance: Arca.Test.Actor.instance(), user_id: "per_x"}
      assert {:error, :cross_tenant} = InstallationClaims.admits(actor, @digest)
      assert {:error, :cross_tenant} = InstallationClaims.state(actor)
      assert {:error, :cross_tenant} = InstallationClaims.put_current(actor, @other)
    end

    test "reads and writes nothing it holds: no row is added" do
      before = {people(), setup_rows()}
      assert {:ok, true} = admits()
      assert {:ok, false} = admits(@other)
      assert {people(), setup_rows()} == before
    end
  end

  describe "the order row" do
    test "a database without the fingerprint row raises rather than deciding unordered" do
      key = Arca.SchemaFingerprint.key()
      {1, _} = Arca.Repo.delete_all(from(m in ServerMeta, where: m.key == ^key))

      assert_raise RuntimeError, ~r/no schema fingerprint row/, fn -> mint() end
      assert people() == 0
    end
  end

  describe "the member fence" do
    test "a stale owner mints no first person, marks no one and spends nothing", %{slot: slot} do
      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [owner: "someone-else", generation: slot.generation + 1]
        )

      assert {:error, :not_owner} = mint()
      assert {:error, :not_owner} = InstallationClaims.put_current(server(), @other)
      assert people() == 0
      assert administrators() == 0
      assert setup_rows() == %{"setup_current" => @digest}
    end
  end
end

defmodule Arca.InstallationClaimsRaceTest do
  @moduledoc """
  Two writers of the setup token at once, on two real connections outside
  the sandbox. Each decides inside its own locking transaction, so the one
  that waits reads what the other committed: of two holders of one token
  one is admitted, and a replacement waits behind an admission in flight,
  which commits under the token it read. The waiter blocks at the lock its
  transaction takes at entry.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.{ControlPlane, InstallationClaims, Users}
  alias Arca.Schemas.{Lease, ServerMeta, User}
  alias Ecto.Adapters.SQL.Sandbox

  @digest Prima.Digest.sha256_hex(String.duplicate("5e", 32))
  @other Prima.Digest.sha256_hex(String.duplicate("6f", 32))
  @setup_keys ["setup_current", "setup_spent"]

  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  defp server, do: Arca.Test.Actor.platform()

  setup do
    hold_slot!()
    door_id = Prima.UUID7.generate_id(Prima.PersonId.prefix())
    second_id = Prima.UUID7.generate_id(Prima.PersonId.prefix())

    # The setup rows the suite's file held, put back after the case.
    found =
      unboxed(fn -> Arca.Repo.all(from(m in ServerMeta, where: m.key in @setup_keys)) end)

    on_exit(fn ->
      unboxed(fn ->
        for id <- [door_id, second_id] do
          Arca.Repo.delete_all(where(User, id: ^id))
        end

        Arca.Repo.delete_all(from(m in ServerMeta, where: m.key in @setup_keys))

        Arca.Repo.insert_all(
          ServerMeta,
          Enum.map(found, &Map.take(&1, [:key, :value, :updated_at]))
        )
      end)
    end)

    # The race is over an empty node: nothing committed may hold a person
    # when it starts.
    assert 0 == unboxed(fn -> Arca.Repo.aggregate(User, :count) end)
    :ok = unboxed(fn -> InstallationClaims.put_current(server(), @digest) end)

    {:ok, door_id: door_id, second_id: second_id}
  end

  # This member's slot, taken on a real connection so every connection
  # reads the lease; the lease row, the process-wide standing and the
  # claim switch are given back after the case.
  defp hold_slot! do
    cached = Arca.ControlPlane.cached_state(Arca.Test.SuiteBoot.instance())
    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    node = "node-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn -> Arca.Repo.delete_all(from(l in Lease, where: l.node == ^node)) end)

      :ok = Arca.ControlPlane.restore_cached_state(Arca.Test.SuiteBoot.instance(), cached)

      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)

    {:ok, slot} =
      unboxed(fn -> ControlPlane.take(Arca.Test.SuiteBoot.instance(), node, 60_000) end)

    slot
  end

  # The waiter blocks where the order row is locked.
  defp assert_waits_on_order!(task) do
    refute Task.yield(task, 300), "the waiter decided while the other side held the order row"
  end

  defp pause(test, tag) do
    fn _row ->
      send(test, {tag, :holds})

      receive do
        :go -> :ok
      end
    end
  end

  # Setup's mint of the first person `id`.
  defp door(id, opts) do
    n = System.unique_integer([:positive])
    now = DateTime.utc_now()

    Users.mint(
      server(),
      %{
        id: id,
        email: "door#{n}@example.com",
        email_verified: true,
        first_seen_at: now,
        last_seen_at: now,
        created_at: now,
        updated_at: now
      },
      Keyword.merge([admission: "setup", setup: @digest], opts)
    )
  end

  defp setup_rows,
    do:
      unboxed(fn ->
        Map.new(
          Arca.Repo.all(
            from(m in ServerMeta, where: m.key in @setup_keys, select: {m.key, m.value})
          )
        )
      end)

  test "a second setup waits behind the first and is closed", %{
    door_id: id,
    second_id: second_id
  } do
    test = self()

    first = Task.async(fn -> unboxed(fn -> door(id, also: pause(test, :door)) end) end)
    assert_receive {:door, :holds}, 5_000

    second =
      Task.async(fn ->
        unboxed(fn ->
          send(test, :second)

          door(second_id, [])
        end)
      end)

    assert_receive :second, 5_000
    assert_waits_on_order!(second)

    send(first.pid, :go)
    assert {:ok, %{id: ^id}} = Task.await(first, 25_000)
    assert {:error, :setup_closed} = Task.await(second, 25_000)

    assert {1, 1} ==
             unboxed(fn ->
               {Arca.Repo.aggregate(User, :count),
                Arca.Repo.aggregate(
                  from(u in User, where: u.id == ^id and not is_nil(u.platform_admin_at)),
                  :count
                )}
             end)
  end

  test "a replacement waits behind an admission in flight, which commits under the token it read",
       %{door_id: id, second_id: second_id} do
    test = self()

    first = Task.async(fn -> unboxed(fn -> door(id, also: pause(test, :door)) end) end)
    assert_receive {:door, :holds}, 5_000

    replacement =
      Task.async(fn ->
        unboxed(fn ->
          send(test, :replacing)
          InstallationClaims.put_current(server(), @other)
        end)
      end)

    assert_receive :replacing, 5_000
    assert_waits_on_order!(replacement)

    send(first.pid, :go)
    assert {:ok, %{id: ^id}} = Task.await(first, 25_000)
    assert :ok = Task.await(replacement, 25_000)
    assert setup_rows() == %{"setup_current" => @other, "setup_spent" => @digest}

    # The new token admits, once; the old one admits no one.
    assert {:error, :setup_closed} = unboxed(fn -> door(second_id, []) end)
    assert {:ok, %{id: ^second_id}} = unboxed(fn -> door(second_id, setup: @other) end)
  end
end
