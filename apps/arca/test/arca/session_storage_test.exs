# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SessionStorageTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.SessionStorage

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp make_token_hash(suffix) do
    :crypto.hash(:sha256, "test_token_#{suffix}_#{:rand.uniform(100_000)}")
  end

  @address "http://h-xeypbemm44chehc5.localhost:4002"

  defp session_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        user_id: "user_1",
        address: @address,
        email: "user@example.com",
        provider: "github",
        permissions: "[\"execute\",\"entry:read\"]",
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        token_prefix: "cyfr_"
      },
      overrides
    )
  end

  describe "create_session/2 and get_session/1" do
    test "stores and retrieves a session" do
      hash = make_token_hash("create")
      attrs = session_attrs()

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 attrs,
                 Arca.Test.Actor.issuance()
               )

      assert {:ok, session} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
      assert session.user_id == "user_1"
      assert session.email == "user@example.com"
      assert session.provider == "github"
    end

    test "returns not_found for missing session" do
      hash = make_token_hash("missing")

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end

    test "returns not_found for expired session" do
      hash = make_token_hash("expired")
      attrs = session_attrs(%{expires_at: DateTime.add(DateTime.utc_now(), -1, :second)})

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          attrs,
          Arca.Test.Actor.issuance()
        )

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end
  end

  describe "athanor persistence" do
    test "persists and returns the session's athanor" do
      hash = make_token_hash("athanor")
      attrs = session_attrs(%{athanor_id: "ath_home"})

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 attrs,
                 Arca.Test.Actor.issuance()
               )

      assert {:ok, session} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
      assert session.athanor_id == "ath_home"
    end

    test "delete_by_user/1 drops every session and answers the hashes it deleted" do
      hash = make_token_hash("repoint")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          session_attrs(%{athanor_id: "ath_a"}),
          Arca.Test.Actor.issuance()
        )

      other = make_token_hash("another person")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          other,
          session_attrs(%{athanor_id: "ath_a", user_id: "user_2"}),
          Arca.Test.Actor.issuance()
        )

      assert {:ok, %{athanor_id: "ath_a"} = session} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      # The person's own rows alone: another person's session is neither
      # deleted nor named.
      assert SessionStorage.delete_by_user(Arca.Test.SuiteBoot.instance(), session.user_id) ==
               {:ok, %{hashes: [hash], live: 1}}

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      assert {:ok, %{user_id: "user_2"}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), other)

      # Nothing left: a second delete removes and names nothing.
      assert SessionStorage.delete_by_user(Arca.Test.SuiteBoot.instance(), session.user_id) ==
               {:ok, %{hashes: [], live: 0}}
    end

    test "delete_by_user/1 removes an expired session too and counts it as no live one" do
      expired = make_token_hash("expired")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          expired,
          session_attrs(%{expires_at: DateTime.add(DateTime.utc_now(), -60, :second)}),
          Arca.Test.Actor.issuance()
        )

      assert SessionStorage.delete_by_user(Arca.Test.SuiteBoot.instance(), "user_1") ==
               {:ok, %{hashes: [expired], live: 0}}
    end
  end

  describe "refresh_session/2" do
    test "updates session expiration" do
      hash = make_token_hash("refresh")
      attrs = session_attrs()

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          attrs,
          Arca.Test.Actor.issuance()
        )

      new_expires = DateTime.add(DateTime.utc_now(), 7200, :second)

      assert :ok =
               SessionStorage.refresh_session(Arca.Test.SuiteBoot.instance(), hash, new_expires)

      # Verify the session still exists after refresh
      assert {:ok, _session} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end

    test "returns not_found for missing session" do
      hash = make_token_hash("refresh_missing")

      assert {:error, :not_found} =
               SessionStorage.refresh_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 DateTime.utc_now()
               )
    end
  end

  describe "a protected device's session" do
    defp reserve!(client_id, id \\ Prima.UUID7.generate_id("ses")) do
      :ok =
        SessionStorage.reserve_client_session(Arca.Test.SuiteBoot.instance(), id, %{
          client_id: client_id,
          user_id: "user_1",
          address: "http://h-xeypbemm44chehc5.localhost:4002",
          expires_at: DateTime.add(DateTime.utc_now(), 60, :second)
        })

      id
    end

    defp activate(client_id, id, expires_in_ms) do
      hash = make_token_hash("client")

      result =
        SessionStorage.activate_client_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          %{
            id: id,
            client_id: client_id,
            user_id: "user_1",
            token_prefix: "cyfr_",
            expires_at: DateTime.add(DateTime.utc_now(), expires_in_ms, :millisecond)
          },
          Arca.Test.Actor.issuance("user_1")
        )

      {result, hash}
    end

    defp client_session!(client_id, expires_in_ms) do
      id = reserve!(client_id)

      {:ok, hash} = activate(client_id, id, expires_in_ms)

      {hash, id}
    end

    test "is reserved as a row no token loads, which its activation gives a token once" do
      id = reserve!("pcl_one")
      row = Arca.Repo.get!(Arca.Schemas.Session, id)
      assert row.provider == "unlock_reserved" and row.client_id == "pcl_one"

      assert {:error, :not_found} =
               SessionStorage.get_session(
                 Arca.Test.SuiteBoot.instance(),
                 make_token_hash("guess")
               )

      {:ok, hash} = activate("pcl_one", id, 60_000)

      assert {:ok, %{id: ^id, client_id: "pcl_one", provider: "unlock"}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      assert {{:error, :reservation_retired}, _} = activate("pcl_one", id, 60_000)
    end

    test "a reservation is carried to its ticket's deadline only while it stands" do
      id = reserve!("pcl_hold")
      until = DateTime.add(DateTime.utc_now(), 120, :second)

      assert :ok =
               SessionStorage.hold_client_reservation(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_hold",
                 id,
                 until
               )

      %{expires_at: held} = Arca.Repo.get!(Arca.Schemas.Session, id)
      assert DateTime.compare(held, DateTime.truncate(until, :microsecond)) == :eq

      assert {:error, :reservation_retired} =
               SessionStorage.hold_client_reservation(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_other",
                 id,
                 until
               )

      {:ok, [_unloadable]} =
        SessionStorage.delete_client_sessions(Arca.Test.SuiteBoot.instance(), "pcl_hold", [id])

      assert {:error, :reservation_retired} =
               SessionStorage.hold_client_reservation(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_hold",
                 id,
                 until
               )
    end

    test "a lock, another client or an expired reservation leaves nothing to activate" do
      locked = reserve!("pcl_two")

      assert {:ok, [_unloadable]} =
               SessionStorage.delete_client_sessions(Arca.Test.SuiteBoot.instance(), "pcl_two", [
                 locked
               ])

      assert {{:error, :reservation_retired}, _} = activate("pcl_two", locked, 60_000)

      other = reserve!("pcl_two")
      assert {{:error, :reservation_retired}, _} = activate("pcl_three", other, 60_000)

      expired = reserve!("pcl_two")
      past = DateTime.add(DateTime.utc_now(), -1, :second)

      Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.id == ^expired),
        set: [expires_at: past]
      )

      assert {{:error, :reservation_retired}, _} = activate("pcl_two", expired, 60_000)
    end

    test "a browser's refresh never moves it" do
      {hash, _id} = client_session!("pcl_four", 60_000)

      {:ok, %{expires_at: before}} =
        SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      later = DateTime.add(DateTime.utc_now(), 3600, :second)

      assert {:error, :not_found} =
               SessionStorage.refresh_session(Arca.Test.SuiteBoot.instance(), hash, later)

      assert {:ok, %{expires_at: ^before}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end

    test "its channel slides an active one, never past the cap, never another client's, never an expired one or a reservation" do
      {hash, id} = client_session!("pcl_five", 1_000)
      {expired_hash, expired} = client_session!("pcl_five", -1_000)
      {_other_hash, other} = client_session!("pcl_six", 1_000)
      reserved = reserve!("pcl_five")
      %{expires_at: reserved_until} = Arca.Repo.get!(Arca.Schemas.Session, reserved)
      cap = DateTime.add(DateTime.utc_now(), 30, :second)

      assert {:ok, standing} =
               SessionStorage.slide_client_sessions(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_five",
                 [id, expired, other, reserved],
                 60_000,
                 cap
               )

      assert standing == Enum.sort([id, reserved])

      assert {:ok, %{expires_at: slid}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      assert DateTime.compare(slid, DateTime.truncate(cap, :microsecond)) == :eq

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), expired_hash)

      assert %{expires_at: ^reserved_until} = Arca.Repo.get!(Arca.Schemas.Session, reserved)

      far = DateTime.add(DateTime.utc_now(), 3600, :second)

      assert {:ok, [^id]} =
               SessionStorage.slide_client_sessions(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_five",
                 [id],
                 60_000,
                 far
               )

      assert {:ok, %{expires_at: bounded}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      assert DateTime.diff(bounded, DateTime.utc_now(), :second) <= 60
    end

    test "a lock deletes exactly the sessions it names of its own client" do
      {hash, id} = client_session!("pcl_seven", 60_000)
      {kept_hash, kept} = client_session!("pcl_seven", 60_000)
      {other_hash, _other} = client_session!("pcl_eight", 60_000)

      assert {:ok, [^hash]} =
               SessionStorage.delete_client_sessions(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_seven",
                 [id]
               )

      assert {:ok, []} =
               SessionStorage.delete_client_sessions(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_seven",
                 [id]
               )

      assert {:ok, []} =
               SessionStorage.delete_client_sessions(
                 Arca.Test.SuiteBoot.instance(),
                 "pcl_eight",
                 [kept]
               )

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)

      assert {:ok, %{id: ^kept}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), kept_hash)

      assert {:ok, _} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), other_hash)
    end
  end

  describe "delete_session/2" do
    test "deletes a session" do
      hash = make_token_hash("delete")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          session_attrs(),
          Arca.Test.Actor.issuance()
        )

      assert {:ok, :removed} =
               SessionStorage.delete_session(Arca.Test.SuiteBoot.instance(), hash, @address)

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end

    test "says a session already deleted, or never made, was absent" do
      hash = make_token_hash("delete_twice")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          session_attrs(),
          Arca.Test.Actor.issuance()
        )

      assert {:ok, :removed} =
               SessionStorage.delete_session(Arca.Test.SuiteBoot.instance(), hash, @address)

      assert {:ok, :absent} =
               SessionStorage.delete_session(Arca.Test.SuiteBoot.instance(), hash, @address)

      assert {:ok, :absent} =
               SessionStorage.delete_session(
                 Arca.Test.SuiteBoot.instance(),
                 make_token_hash("delete_missing"),
                 @address
               )
    end

    test "leaves a session made at another address standing" do
      hash = make_token_hash("delete_elsewhere")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          session_attrs(),
          Arca.Test.Actor.issuance()
        )

      assert {:ok, :absent} =
               SessionStorage.delete_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 "https://cyfr.example"
               )

      assert {:ok, %{address: @address}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end
  end

  describe "delete_elsewhere/1" do
    test "deletes every session made at an address not among those given, and answers its hash" do
      here = make_token_hash("here")
      there = make_token_hash("there")

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          here,
          session_attrs(),
          Arca.Test.Actor.issuance()
        )

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          there,
          session_attrs(%{address: "https://cyfr.example"}),
          Arca.Test.Actor.issuance()
        )

      assert {:ok, []} =
               SessionStorage.delete_elsewhere(Arca.Test.SuiteBoot.instance(), [
                 "http://h-xeypbemm44chehc5.localhost:4002",
                 "https://cyfr.example"
               ])

      assert {:ok, [^there]} =
               SessionStorage.delete_elsewhere(Arca.Test.SuiteBoot.instance(), [
                 "http://h-xeypbemm44chehc5.localhost:4002"
               ])

      assert {:ok, %{address: "http://h-xeypbemm44chehc5.localhost:4002"}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), here)

      assert {:error, :not_found} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), there)
    end
  end

  describe "cleanup_expired_sessions/0" do
    test "deletes expired sessions globally and returns count" do
      hash = make_token_hash("cleanup")
      attrs = session_attrs(%{expires_at: DateTime.add(DateTime.utc_now(), -60, :second)})

      :ok =
        SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          attrs,
          Arca.Test.Actor.issuance()
        )

      {:ok, count} = SessionStorage.cleanup_expired_sessions(Arca.Test.SuiteBoot.instance())
      assert count >= 1
    end
  end

  describe "tenant column" do
    test "stores and retrieves athanor_id" do
      hash = make_token_hash("tenant")
      attrs = session_attrs(%{athanor_id: "ath_alpha"})

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 attrs,
                 Arca.Test.Actor.issuance()
               )

      assert {:ok, session} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
      assert session.athanor_id == "ath_alpha"
    end

    test "a session may exist before its athanor is resolved (nil, never a default)" do
      hash = make_token_hash("tenant_default")
      attrs = session_attrs()

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 attrs,
                 Arca.Test.Actor.issuance()
               )

      assert {:ok, session} = SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
      assert session.athanor_id == nil
    end
  end

  describe "a key's binding" do
    # Writing a person's identity row is fenced by the member's slot: a
    # claimant runs and this member holds its slot, restored after the case.
    setup do
      cached = Arca.ControlPlane.cached_state(Arca.Test.SuiteBoot.instance())
      claim = Application.get_env(:arca, :control_plane_claim_enabled)

      on_exit(fn ->
        :ok = Arca.ControlPlane.restore_cached_state(Arca.Test.SuiteBoot.instance(), cached)

        if is_nil(claim),
          do: Application.delete_env(:arca, :control_plane_claim_enabled),
          else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
      end)

      Application.put_env(:arca, :control_plane_claim_enabled, true)
      node = "node-ses-#{System.unique_integer([:positive])}"
      {:ok, _slot} = Arca.ControlPlane.take(Arca.Test.SuiteBoot.instance(), node, 60_000)
      :ok
    end

    # A person with an account, and this home's cached head of it: the
    # head a session a key of theirs signed for may name.
    defp account_person! do
      now = DateTime.utc_now()

      {:ok, person} =
        Arca.Test.People.mint(
          Arca.Test.Actor.platform(),
          %{
            id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
            first_seen_at: now,
            last_seen_at: now,
            created_at: now,
            updated_at: now
          }
        )

      Map.merge(person, Arca.Test.People.account!(person.id))
    end

    test "a session a key signed for records the key and the cached head it was verified under" do
      person = account_person!()
      kid = Prima.Digest.sha256("kid-#{System.unique_integer()}")
      hash = make_token_hash("bound")
      issuance = Arca.Test.Actor.issuance(person.id)

      # A head other than the cached head of the person's account is stale.
      assert {:error, :stale_head} =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 session_attrs(%{
                   user_id: person.id,
                   kid: kid,
                   head: Prima.Digest.sha256("gone")
                 }),
                 issuance
               )

      # A key and a head are named together.
      assert {:error, {:invalid, %{kid: _}}} =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 session_attrs(%{user_id: person.id, kid: kid}),
                 issuance
               )

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 session_attrs(%{user_id: person.id, kid: kid, head: person.head}),
                 issuance
               )

      head = person.head

      assert {:ok, %{kid: ^kid, head: ^head}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end

    test "a session no key signed names neither, and a person with no account has no head to name" do
      hash = make_token_hash("unbound")
      kid = Prima.Digest.sha256("kid")

      assert {:error, :stale_head} =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 session_attrs(%{kid: kid, head: Prima.Digest.sha256("head")}),
                 Arca.Test.Actor.issuance()
               )

      assert :ok =
               SessionStorage.create_session(
                 Arca.Test.SuiteBoot.instance(),
                 hash,
                 session_attrs(),
                 Arca.Test.Actor.issuance()
               )

      assert {:ok, %{kid: nil, head: nil}} =
               SessionStorage.get_session(Arca.Test.SuiteBoot.instance(), hash)
    end
  end
end
