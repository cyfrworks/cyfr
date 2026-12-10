# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SharesTest do
  @moduledoc """
  Sharing a key (`Sanctum.Shares`): the owner's verbs from their own
  athanor and the confirmations they ask, the caps and the usage the
  owner reads, discovery of a share by an audience read at use and by the
  standing of the person and of the owner, and the one resolution of an
  attached request, which refuses in its order and counts a use and
  unseals the owner's entry, under the owner's athanor, only once every
  check before it passed. Every write announces itself once; a refused or
  unchanged write announces nothing.
  """

  # The cases attach to the shares' own announcements.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Context
  alias Sanctum.SharedThreads
  alias Sanctum.Shares
  alias Sanctum.Tenancy.{Athanors, Users}
  alias Sanctum.TestContext

  @secret "sk-market-material"
  @destination %{"hosts" => ["api.example.com"], "methods" => ["GET"], "paths" => ["/v1/"]}
  @inside "https://api.example.com/v1/quotes"
  @everyone %{audience: "everyone", thread_id: nil}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    test = self()
    handler = "shares-test-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach_many(
        handler,
        for(kind <- Prima.ShareKinds.all(), do: [:cyfr, :sanctum, :share, kind]),
        fn [:cyfr, :sanctum, :share, kind], _measurements, metadata, _config ->
          send(test, {:share, kind, metadata})
        end,
        nil
      )

    {:ok, terry: person!("Terry"), alice: person!("Alice")}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp uniq, do: System.unique_integer([:positive])

  # A person signed in under the display name `name`, in their own
  # athanor: the context a session of theirs carries there.
  defp person!(name) do
    n = uniq()

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "local|local|shares-#{n}", provider: "local", name: name})

    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.id,
      provider: "local",
      namespace: "shares#{n}",
      athanor_id: Sanctum.Test.People.athanor!(user).id,
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  # A shared thread `creator` made, with `members` seated in it by them.
  defp thread!(creator, members \\ []) do
    {:ok, thread} = SharedThreads.create(creator.instance, creator.user_id, "Traders #{uniq()}")

    for member <- members do
      {:ok, :added} =
        SharedThreads.add(creator.instance, creator.user_id, thread.id, user_id: member.user_id)
    end

    thread
  end

  # An attach-only key of the owner's own athanor whose destination names
  # its methods and paths, made through the vault; answers its row.
  defp key!(owner, over \\ %{}) do
    {:ok, view} =
      TestContext.create_vault(
        owner,
        Map.merge(
          %{
            name: "market-#{uniq()}",
            kind: "api_key",
            provider_hint: "example.com",
            fields: %{"KEY" => @secret},
            destination: @destination
          },
          over
        )
      )

    {:ok, entry} = Arca.VaultStorage.get(Context.actor(owner), view.id)
    entry
  end

  # The owner shares `entry` with the audience `over` names, everyone
  # unless it says otherwise, under the proof the creation asks. The one
  # announcement the creation makes is taken here.
  defp share!(owner, entry, over \\ %{}) do
    params = Map.merge(%{entry_id: entry.id, audience: "everyone"}, over)
    {:ok, share} = TestContext.confirming(owner, &Shares.create(&1, params))
    id = share.id
    assert_received {:share, :created, %{share_id: ^id}}
    share
  end

  defp revoke!(owner, share) do
    :ok = Shares.revoke(owner, share.id)
    id = share.id
    assert_received {:share, :revoked, %{share_id: ^id}}
    :ok
  end

  defp digest!(entry) do
    {:ok, digest} = Sanctum.VaultReader.binding_digest(entry)
    digest
  end

  defp request(url \\ @inside, method \\ "GET"), do: %{uri: URI.parse(url), method: method}

  # The need a reagent reads a shared key by, under the name `field`.
  defp need(field), do: %{provider: "example.com", fields: [field], scopes: [], attach: nil}

  # One attached request through `share`, chosen by the context's person,
  # its need reading the key under `field`.
  defp resolve(ctx, share, request \\ request(), field \\ "MARKET_KEY"),
    do: Shares.attach_value(ctx, share.id, ctx.user_id, request, {field, need(field)})

  # The share's day rows as its owner's athanor holds them, over today and
  # yesterday, so a case that crosses midnight still reads its own.
  defp usage!(owner, share) do
    {:ok, usage} = Arca.ShareUsage.usage(Context.actor(owner), share.id, 2)
    usage
  end

  # Each person's count of the share, and its total, over the same days.
  defp counts(owner, share) do
    %{people: people, totals: totals} = usage!(owner, share)

    by_person =
      Enum.reduce(people, %{}, fn row, acc ->
        Map.update(acc, row.user_id, row.count, &(&1 + row.count))
      end)

    %{people: by_person, total: totals |> Enum.map(& &1.count) |> Enum.sum()}
  end

  defp last_used(owner, entry) do
    {:ok, row} = Arca.VaultStorage.get(Context.actor(owner), entry.id)
    row.last_used_at
  end

  # The entry's last use cleared, so the next unseal shows.
  defp forget_use!(entry) do
    {1, _} =
      Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
        set: [last_used_at: nil]
      )

    :ok
  end

  # What a refusal leaves: no day row of the share, and the source never
  # unsealed, so its last use is still unset.
  defp untouched!(owner, share, entry) do
    assert usage!(owner, share) == %{people: [], totals: []}
    assert last_used(owner, entry) == nil
  end

  defp stored_share(owner, share) do
    {:ok, row} = Arca.Shares.get(Context.actor(owner), share.id)
    row
  end

  defp caps(owner, share) do
    row = stored_share(owner, share)
    {row.person_daily, row.total_daily}
  end

  # The person denied through the transition the door's deny runs.
  defp deny!(ctx) do
    {:ok, user} = Users.get(ctx.instance, ctx.user_id)
    {:ok, _denied} = Users.deny(ctx.instance, user)
    :ok
  end

  # A store that cannot answer the entry: its table renamed inside the
  # test's own sandbox transaction, so it rolls back with the test. A
  # rename, unlike a drop, is let past the shares' foreign key.
  @hide_vault_entries "ALTER TABLE vault_entries RENAME TO vault_entries_hidden"

  # What every preview of `ctx`'s change names besides its resource and
  # details: this home, the athanor by name and the operation.
  defp preview_frame(ctx, operation) do
    {:ok, home} = Prima.Identity.Encoding.canonical_home(Sanctum.private_address(ctx.instance))
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    %{"home" => home, "athanor" => athanor.name, "operation" => operation}
  end

  defp confirmation!(ctx, id) do
    {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(id))
    row
  end

  # ---------------------------------------------------------------------------
  # attach_value/5
  # ---------------------------------------------------------------------------

  describe "attach_value/5" do
    test "answers the one field the need reads, counts one use for the person and the " <>
           "total, and marks the entry used",
         %{terry: terry, alice: alice} do
      entry = key!(terry, %{fields: %{"KEY" => @secret, "ORG" => "org-1"}})
      share = share!(terry, entry)
      assert last_used(terry, entry) == nil

      assert {:ok, @secret} = resolve(alice, share, request(), "KEY")

      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert %DateTime{} = last_used(terry, entry)

      # Another need reads another field, and one reading a field the
      # entry does not hold does not fit it.
      assert {:ok, "org-1"} = resolve(alice, share, request(), "ORG")
      assert {:error, :entry_unfit} = resolve(alice, share, request(), "SECRET")
    end

    # The material is the owner's sealed document, cut short: it opens and
    # does not decode. The refusal is this module's own and carries none
    # of what opened, the field the projection maps or any other.
    test "material that opens and does not decode is refused unseal_failed, carrying none of " <>
           "it, and the use stands counted for the person",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      plaintext = ~s({"v":3,"fields":{"KEY":"#{@secret}","OTHER":"sk-unmapped-canary")
      aad = Sanctum.CipherAAD.vault_entry(terry.athanor_id, entry.id, entry.provider_hint)
      {:ok, sealed} = Sanctum.Cipher.encrypt(terry.instance, plaintext, aad)

      {1, _} =
        Arca.Repo.update_all(
          from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [sealed_payload: sealed]
        )

      assert {:error, :unseal_failed} = refusal = resolve(alice, share)
      refute inspect(refusal) =~ "sk-"
      refute inspect(refusal) =~ plaintext
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert last_used(terry, entry) == nil
    end

    test "a person who does not stand is refused, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)

      assert {:error, :anonymous_denied} =
               resolve(%{alice | authenticated: false}, share)

      :ok = deny!(alice)

      assert {:error, :denied} = resolve(alice, share)
      untouched!(terry, share, entry)
    end

    test "a share revoked, absent, to a thread the person is not in, or their own is not " <>
           "offered, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      traders = thread!(terry)
      threaded = key!(terry)
      to_traders = share!(terry, threaded, %{audience: "thread", thread_id: traders.id})
      revoked_entry = key!(terry)
      revoked = share!(terry, revoked_entry)
      :ok = revoke!(terry, revoked)
      own_entry = key!(terry)
      own = share!(terry, own_entry)

      for {ctx, share, entry} <- [
            {alice, revoked, revoked_entry},
            {alice, to_traders, threaded},
            {terry, own, own_entry}
          ] do
        assert {:error, :not_offered} = resolve(ctx, share), share.id
        untouched!(terry, share, entry)
      end

      absent = %{id: Prima.UUID7.generate_id("shr")}
      assert {:error, :not_offered} = resolve(alice, absent)
      assert last_used(terry, threaded) == nil
    end

    test "a source no longer active is refused with its status, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      {:ok, _} = Arca.VaultStorage.set_status(Context.actor(terry), entry.id, "needs_reauth")

      assert {:error, {:entry_unavailable, "needs_reauth"}} =
               resolve(alice, share)

      untouched!(terry, share, entry)
    end

    test "a request off the destination is refused by scheme, host, port, method or path, " <>
           "with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)

      for {url, method} <- [
            {"http://api.example.com/v1/quotes", "GET"},
            {"https://other.example.com/v1/quotes", "GET"},
            {"https://api.example.com:8443/v1/quotes", "GET"},
            {"https://api.example.com/v1/quotes", "POST"},
            {"https://api.example.com/v2/quotes", "GET"}
          ] do
        assert {:error, :destination_mismatch} =
                 resolve(alice, share, request(url, method)),
               "#{method} #{url}"
      end

      untouched!(terry, share, entry)
    end

    test "a cap that is reached refuses with the next midnight, with nothing more counted or " <>
           "unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 1})

      assert {:ok, @secret} = resolve(alice, share)
      :ok = forget_use!(entry)

      assert {:error, {:connection_cap, %DateTime{} = reset_at}} =
               resolve(alice, share)

      assert reset_at.time_zone == "Etc/UTC"
      assert DateTime.to_time(reset_at) == ~T[00:00:00.000000]
      assert DateTime.compare(reset_at, DateTime.utc_now()) == :gt
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert last_used(terry, entry) == nil
    end

    test "the first check that refuses answers, whatever a later one would",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 0})
      off = request("https://other.example.com/v1/quotes")

      assert {:error, {:connection_cap, _}} = resolve(alice, share)
      assert {:error, :destination_mismatch} = resolve(alice, share, off)

      {:ok, _} = Arca.VaultStorage.set_status(Context.actor(terry), entry.id, "needs_reauth")

      assert {:error, {:entry_unavailable, "needs_reauth"}} = resolve(alice, share, off)

      assert {:error, :not_offered} = resolve(terry, share, off)
      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The caps
  # ---------------------------------------------------------------------------

  describe "the caps" do
    test "absent caps are no limit: every use is admitted, and each is counted",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry)
      assert caps(terry, share) == {nil, nil}

      for _ <- 1..5, do: assert({:ok, @secret} = resolve(alice, share))
      for _ <- 1..3, do: assert({:ok, @secret} = resolve(bob, share))

      assert counts(terry, share) == %{
               people: %{alice.user_id => 5, bob.user_id => 3},
               total: 8
             }
    end

    test "a cap of 0, per person or in total, admits no use and counts nothing",
         %{terry: terry, alice: alice} do
      for cap <- [%{person_daily: 0}, %{total_daily: 0}] do
        entry = key!(terry)
        share = share!(terry, entry, cap)

        assert {:error, {:connection_cap, %DateTime{}}} = resolve(alice, share),
               inspect(cap)

        untouched!(terry, share, entry)
      end
    end

    test "a cap per person of N admits N uses a day for each person, one apart from another",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 2})

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(alice, share))
      assert {:error, {:connection_cap, _}} = resolve(alice, share)

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(bob, share))
      assert {:error, {:connection_cap, _}} = resolve(bob, share)

      assert counts(terry, share) == %{
               people: %{alice.user_id => 2, bob.user_id => 2},
               total: 4
             }
    end

    test "a total cap of N admits N uses a day between everyone, and holds beside a person's",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 2, total_daily: 3})

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(alice, share))

      # Alice's own cap refuses her; the total still admits Bob, once.
      assert {:error, {:connection_cap, _}} = resolve(alice, share)
      assert {:ok, @secret} = resolve(bob, share)
      assert {:error, {:connection_cap, _}} = resolve(bob, share)

      assert counts(terry, share) == %{
               people: %{alice.user_id => 2, bob.user_id => 1},
               total: 3
             }
    end
  end

  # ---------------------------------------------------------------------------
  # Standing
  # ---------------------------------------------------------------------------

  describe "the owner's standing" do
    test "a denied owner's shares are revoked with them, so none is offered any more",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      :ok = deny!(terry)

      assert stored_share(terry, share).status == "revoked"
      assert {:error, :not_offered} = Shares.binding(alice, share.id)
      assert {:error, :not_offered} = resolve(alice, share)
      assert {:ok, []} = Shares.offered(alice)
      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # Discovery
  # ---------------------------------------------------------------------------

  describe "discovery" do
    test "a person seated in the thread is offered the share by its owner's name; leaving " <>
           "ends it and joining begins it, with nothing written to the share",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      entry = key!(terry)
      share = share!(terry, entry, %{audience: "thread", thread_id: traders.id})
      id = share.id

      assert {:ok, %{id: ^id, owner: "Terry"} = view} = Shares.binding(alice, share.id)
      assert {:ok, [^view]} = Shares.offered(alice)
      assert {:error, :not_offered} = Shares.binding(bob, share.id)
      assert {:ok, []} = Shares.offered(bob)
      before = stored_share(terry, share)

      :ok =
        SharedThreads.remove(terry.instance, terry.user_id, traders.id, user_id: alice.user_id)

      assert {:error, :not_offered} = Shares.binding(alice, share.id)
      assert {:ok, []} = Shares.offered(alice)
      assert {:error, :not_offered} = resolve(alice, share)
      untouched!(terry, share, entry)

      {:ok, :added} =
        SharedThreads.add(terry.instance, terry.user_id, traders.id, user_id: bob.user_id)

      assert {:ok, [%{id: ^id, owner: "Terry"}]} = Shares.offered(bob)
      assert stored_share(terry, share) == before
    end

    test "a share to everyone is offered to every active person and never to its owner",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      share = share!(terry, key!(terry))
      id = share.id

      for ctx <- [alice, bob] do
        assert {:ok, [%{id: ^id, owner: "Terry"}]} = Shares.offered(ctx)
        assert {:ok, %{id: ^id}} = Shares.binding(ctx, share.id)
      end

      assert {:ok, []} = Shares.offered(terry)
      assert {:error, :not_offered} = Shares.binding(terry, share.id)

      :ok = deny!(bob)
      assert {:error, :denied} = Shares.offered(bob)
      assert {:error, :denied} = Shares.binding(bob, share.id)
    end

    test "binding/2 answers the source's facts and the digest derived from them, never a name " <>
           "or material",
         %{terry: terry, alice: alice} do
      entry = key!(terry, %{fields: %{"KEY" => @secret, "ORG" => "org-1"}})
      share = share!(terry, entry)
      derived = digest!(entry)

      # The stored digest is a cache: a column that drifted is not what a
      # use is held to.
      {1, _} =
        Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [binding_digest: "sha256:drifted-cache"]
        )

      assert {:ok, view} = Shares.binding(alice, share.id)

      assert view == %{
               id: share.id,
               owner: "Terry",
               audience: "everyone",
               thread_id: nil,
               kind: "api_key",
               provider_hint: "example.com",
               field_names: ["KEY", "ORG"],
               destination: Jason.decode!(entry.destination),
               binding_digest: derived,
               status: "active",
               attach_only: true
             }

      refute inspect(view) =~ entry.name
      refute inspect(view) =~ @secret
      assert {:ok, [^view]} = Shares.offered(alice)
      assert last_used(terry, entry) == nil
    end

    test "offered_with_use answers each share with the person's own count today, and no one " <>
           "else's, and whether a use now is within its caps, the share's total among them",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 25})

      for _ <- 1..2, do: {:ok, @secret} = resolve(alice, share)
      {:ok, @secret} = resolve(bob, share)

      # Each person's own count, and the most a person may use it in a day.
      {:ok, view} = Shares.binding(alice, share.id)

      assert {:ok, [Map.merge(view, %{used_today: 2, person_daily: 25, within_caps: true})]} ==
               Shares.offered_with_use(alice)

      assert {:ok, [Map.merge(view, %{used_today: 1, person_daily: 25, within_caps: true})]} ==
               Shares.offered_with_use(bob)

      # The share's total reaches its cap with the three uses: no use by
      # either is within it now, as a claim would be refused.
      assert {:ok, :changed} =
               Shares.set_caps(terry, %{share_id: share.id, person_daily: 25, total_daily: 3})

      assert {:ok, [%{used_today: 2, within_caps: false}]} = Shares.offered_with_use(alice)
      assert {:ok, [%{used_today: 1, within_caps: false}]} = Shares.offered_with_use(bob)
    end

    test "an unauthenticated caller, and one no person row names, is offered nothing and binds and " <>
           "resolves nothing",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      unauthenticated = %{alice | authenticated: false}
      stranger = %{alice | user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix())}

      for {ctx, refusal} <- [{unauthenticated, :anonymous_denied}, {stranger, :denied}] do
        assert {:error, ^refusal} = Shares.offered(ctx)
        assert {:error, ^refusal} = Shares.offered_with_use(ctx)
        assert {:error, ^refusal} = Shares.binding(ctx, share.id)
        assert {:error, ^refusal} = resolve(ctx, share)
      end

      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The unseal
  # ---------------------------------------------------------------------------

  describe "the unseal" do
    test "runs under the owner's athanor: the recipient's own context never reads the source",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      digest = digest!(entry)

      for entry_id <- [entry.id, share.id] do
        assert {:error, :not_found} =
                 Sanctum.VaultReader.load_and_unseal(alice, %{
                   entry_id: entry_id,
                   binding_digest: digest
                 })
      end

      assert last_used(terry, entry) == nil
      assert {:ok, @secret} = resolve(alice, share)
    end
  end

  # ---------------------------------------------------------------------------
  # A damaged source
  # ---------------------------------------------------------------------------

  describe "a damaged source" do
    # No write makes one: a share is made only of an attach-only entry of a
    # shareable kind, and a shared entry is never rebound disclosed. So the
    # row is damaged in the store itself.
    test "of a kind no share offers, or disclosed, is offered to no one and refused where it " <>
           "would be bound or resolved, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      for damage <- [[kind: "oauth"], [attach_only: false]] do
        entry = key!(terry)
        share = share!(terry, entry)

        {1, _} =
          Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
            set: damage
          )

        assert {:ok, []} = Shares.offered(alice), inspect(damage)
        assert {:error, :corrupt} = Shares.binding(alice, share.id)
        assert {:error, :corrupt} = resolve(alice, share)
        untouched!(terry, share, entry)
      end
    end

    @tag :capture_log
    test "a field-name column that does not decode reads as none, and serves no need",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      approved = digest!(entry)
      assert {:ok, %{field_names: ["KEY"]}} = Shares.binding(alice, share.id)

      for damaged <- ["not json", ~s({"KEY":true}), ~s("KEY")] do
        {1, _} =
          Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
            set: [field_names: damaged]
          )

        assert {:ok, %{field_names: [], binding_digest: moved}} = Shares.binding(alice, share.id),
               damaged

        refute moved == approved
        assert {:ok, [%{field_names: []}]} = Shares.offered(alice)
        assert {:error, :entry_unfit} = resolve(alice, share)
      end

      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The owner's verbs
  # ---------------------------------------------------------------------------

  describe "the owner's verbs" do
    test "are made from the owner's own athanor alone, with nothing written",
         %{terry: terry} do
      # A context of Terry's naming an athanor not their own.
      {:ok, traders} =
        Athanors.create(terry.instance, %{
          name: "Traders",
          slug: "traders-#{uniq()}",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: "system"
        })

      entry = key!(terry)
      share = share!(terry, entry)
      elsewhere = %{terry | athanor_id: traders.id}
      ids = %{share_id: share.id}

      for answer <- [
            Shares.create(elsewhere, %{entry_id: entry.id, audience: "everyone"}),
            Shares.list(elsewhere),
            Shares.usage(elsewhere, share.id, 1),
            Shares.set_audience(
              elsewhere,
              Map.merge(ids, %{audience: "everyone", expected: @everyone})
            ),
            Shares.set_caps(elsewhere, Map.put(ids, :person_daily, 1)),
            Shares.revoke(elsewhere, share.id)
          ] do
        assert answer == {:error, :not_own_athanor}
      end

      assert {:ok, [%{id: id, status: "active", person_daily: nil}]} = Shares.list(terry)
      assert id == share.id
      refute_received {:share, _, _}
    end

    test "a creation asks the credential_sharing confirmation, writes nothing without its " <>
           "proof, and the share exists with it",
         %{terry: terry} do
      entry = key!(terry)
      params = %{entry_id: entry.id, audience: "everyone", person_daily: 5}

      assert {:error, {:confirmation_required, %{id: id, operation: "share.create"}}} =
               Shares.create(terry, params)

      record = confirmation!(terry, id)
      assert {record.operation, record.action} == {"share.create", "credential_sharing"}
      assert {:ok, []} = Shares.list(terry)
      refute_received {:share, _, _}

      assert {:ok, share} = TestContext.confirming(terry, &Shares.create(&1, params))
      assert {:ok, [listed]} = Shares.list(terry)

      assert listed == %{
               id: share.id,
               entry_id: entry.id,
               audience: "everyone",
               thread_id: nil,
               person_daily: 5,
               total_daily: nil,
               status: "active",
               used_today: 0,
               created_at: listed.created_at
             }

      assert %DateTime{} = listed.created_at
    end

    test "an entry no share may offer, and a second share to one audience, are refused before " <>
           "any confirmation is asked, with nothing written",
         %{terry: terry, alice: alice} do
      disclosed = key!(terry, %{disclose: true})

      oauth =
        key!(terry, %{
          kind: "oauth",
          provider_hint: "google",
          fields: %{},
          oauth: %{"access_token" => "ya29.share"},
          oauth_scopes: ["scope.a"]
        })

      incomplete =
        key!(terry, %{destination: %{"hosts" => ["api.example.com"], "methods" => ["GET"]}})

      shared = key!(terry)
      first = share!(terry, shared)

      for {entry, refusal} <- [
            {disclosed, :disclosed_not_shareable},
            {oauth, :kind_not_shareable},
            {incomplete, :destination_incomplete},
            {shared, :already_shared}
          ] do
        assert {:error, ^refusal} =
                 Shares.create(terry, %{entry_id: entry.id, audience: "everyone"}),
               inspect(refusal)
      end

      # An entry the owner's athanor does not hold is not found, as early.
      for entry_id <- [key!(alice).id, Prima.UUID7.generate_id("vlt")] do
        assert {:error, :not_found} =
                 Shares.create(terry, %{entry_id: entry_id, audience: "everyone"})
      end

      assert {:ok, [%{id: id}]} = Shares.list(terry)
      assert id == first.id
      refute_received {:share, _, _}
    end

    test "set_audience compares the audience its caller saw, and a widening alone asks the " <>
           "confirmation",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      desk = thread!(terry, [bob])
      share = share!(terry, key!(terry), %{audience: "thread", thread_id: traders.id})
      id = share.id
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_desk = %{audience: "thread", thread_id: desk.id}

      move = fn ctx, to, expected ->
        Shares.set_audience(ctx, Map.merge(%{share_id: id, expected: expected}, to))
      end

      # The caller saw another audience: a conflict, nothing asked or written.
      assert {:error, {:conflict, _sentence}} = move.(terry, @everyone, @everyone)
      assert {:ok, :unchanged} = move.(terry, to_traders, to_traders)
      refute_received {:share, _, _}

      # Thread to everyone, and thread to another thread, widen: each asks.
      for to <- [@everyone, to_desk] do
        assert {:error, {:confirmation_required, %{id: secret, operation: "share.set_audience"}}} =
                 move.(terry, to, to_traders)

        assert confirmation!(terry, secret).action == "credential_sharing"
      end

      assert %{audience: "thread", thread_id: thread_id} = stored_share(terry, share)
      assert thread_id == traders.id
      refute_received {:share, _, _}

      assert {:ok, :changed} = TestContext.confirming(terry, &move.(&1, to_desk, to_traders))
      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, [%{id: ^id}]} = Shares.offered(bob)
      assert {:ok, []} = Shares.offered(alice)

      assert {:ok, :changed} = TestContext.confirming(terry, &move.(&1, @everyone, to_desk))
      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, [%{id: ^id}]} = Shares.offered(alice)

      # Everyone to a thread narrows: the session alone.
      assert {:ok, :changed} = move.(terry, to_traders, @everyone)
      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, []} = Shares.offered(bob)
      assert {:ok, [%{id: ^id}]} = Shares.offered(alice)
    end

    # What a person reads before proving a sharing is the sharing itself,
    # never a value: the entry it offers or the share it moves, the
    # audience it becomes and the caps it sets.
    test "a credential_sharing confirmation's preview names the sharing it confirms, never a " <>
           "value or a person",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      entry = key!(terry)
      to_traders = %{audience: "thread", thread_id: traders.id}

      assert {:error, {:confirmation_required, %{id: created}}} =
               Shares.create(terry, Map.merge(%{entry_id: entry.id, person_daily: 5}, to_traders))

      shared = key!(terry)
      share = share!(terry, shared, to_traders)

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      for {secret, operation, resource, details} <- [
            {created, "share.create", entry.name,
             %{
               "audience" => "thread",
               "person_daily" => "5",
               "total_daily" => "no limit",
               "warnings" => [
                 "You are responsible for following the provider's terms when sharing this entry.",
                 "What recipients send reaches the provider as you.",
                 "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
               ]
             }},
            # A widening names the shared entry as its person sees it.
            {widened, "share.set_audience", shared.name, %{"audience" => "everyone"}}
          ] do
        record = confirmation!(terry, secret)
        assert record.action == "credential_sharing"

        assert Jason.decode!(record.preview) ==
                 Map.merge(preview_frame(terry, operation), %{
                   "resource" => resource,
                   "details" => details
                 })

        refute record.preview =~ @secret
        refute record.preview =~ alice.user_id
      end

      refute_received {:share, _, _}
    end

    test "a widening whose entry cannot be read names nothing, never the share's id",
         %{terry: terry, alice: alice} do
      to_traders = %{audience: "thread", thread_id: thread!(terry, [alice]).id}
      share = share!(terry, key!(terry), to_traders)
      Arca.Repo.query!(@hide_vault_entries)

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      assert Jason.decode!(confirmation!(terry, widened).preview) ==
               Map.put(preview_frame(terry, "share.set_audience"), "details", %{
                 "audience" => "everyone"
               })
    end

    test "a widening whose entry's name the preview cannot hold names nothing, and is asked",
         %{terry: terry, alice: alice} do
      to_traders = %{audience: "thread", thread_id: thread!(terry, [alice]).id}
      entry = key!(terry)
      share = share!(terry, entry, to_traders)

      {1, _} =
        Arca.Repo.update_all(
          from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [name: "Work\nkey"]
        )

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      assert Jason.decode!(confirmation!(terry, widened).preview) ==
               Map.put(preview_frame(terry, "share.set_audience"), "details", %{
                 "audience" => "everyone"
               })
    end

    test "a widening proven over one audience is a conflict at its repeat once the audience " <>
           "moved, with nothing more written and the proof not spent",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      desk = thread!(terry)
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_desk = %{audience: "thread", thread_id: desk.id}
      share = share!(terry, key!(terry), to_traders)
      widening = %{share_id: share.id, audience: "everyone", thread_id: nil, expected: to_traders}

      # Before the proof's repeat, another of the owner's sessions moves the
      # share to another thread. The repeat is the proven request itself,
      # the audience it was decided against included.
      answer =
        TestContext.confirming(terry, fn ctx ->
          if ctx.confirmation_id do
            send(self(), {:proof, ctx.confirmation_id})

            {:ok, _moved} =
              Arca.Shares.set_audience(Context.actor(terry), share.id, to_traders, to_desk)
          end

          Shares.set_audience(ctx, widening)
        end)

      assert {:error, {:conflict, _sentence}} = answer
      assert %{audience: "thread", thread_id: thread_id} = stored_share(terry, share)
      assert thread_id == desk.id
      refute_received {:share, :audience, _}

      # The conflict came before the proof was asked for: it is not spent on
      # a change that was not made.
      assert_received {:proof, secret}
      assert confirmation!(terry, secret).state == "confirmed"
    end

    test "set_audience without the audience its caller saw, or with one that does not read, " <>
           "is refused before the share is read, with nothing written",
         %{terry: terry} do
      share = share!(terry, key!(terry))
      absent = Prima.UUID7.generate_id("shr")

      for id <- [share.id, absent],
          expected <- [
            :absent,
            nil,
            "everyone",
            [audience: "everyone", thread_id: nil],
            %{},
            %{audience: "anyone", thread_id: nil},
            %{audience: "thread", thread_id: nil},
            %{audience: "everyone", thread_id: "sth_other"}
          ] do
        params = %{share_id: id, audience: "everyone", thread_id: nil}
        params = if expected == :absent, do: params, else: Map.put(params, :expected, expected)

        assert {:error, :invalid_expected} = Shares.set_audience(terry, params),
               inspect({id, expected})
      end

      assert %{audience: "everyone", thread_id: nil} = stored_share(terry, share)
      refute_received {:share, _, _}
    end

    test "set_caps writes both caps together, each absent for no limit",
         %{terry: terry} do
      share = share!(terry, key!(terry))
      id = share.id

      assert {:ok, :changed} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 2, total_daily: 5})

      assert caps(terry, share) == {2, 5}

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id, person_daily: 3})
      assert caps(terry, share) == {3, nil}

      assert {:ok, :unchanged} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 3, total_daily: nil})

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id})
      assert caps(terry, share) == {nil, nil}

      for bad <- [-1, "1", 1.0, Arca.Schemas.Share.max_cap() + 1] do
        assert {:error, :invalid_caps} = Shares.set_caps(terry, %{share_id: id, total_daily: bad})
      end

      assert {:ok, [%{person_daily: nil, total_daily: nil}]} = Shares.list(terry)

      for _ <- 1..3, do: assert_received({:share, :caps, %{share_id: ^id}})
      refute_received {:share, _, _}
    end

    test "a revoke refuses the next use through the share", %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      assert {:ok, @secret} = resolve(alice, share)

      assert :ok = Shares.revoke(terry, share.id)

      assert {:error, :not_offered} = resolve(alice, share)
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert {:ok, [%{id: id, status: "revoked"}]} = Shares.list(terry)
      assert id == share.id
    end

    test "list shows each share with today's total, and usage names each person who used it " <>
           "with their count",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry)
      other = share!(terry, key!(terry))

      for _ <- 1..2, do: {:ok, @secret} = resolve(alice, share)
      {:ok, @secret} = resolve(bob, share)

      assert {:ok, listed} = Shares.list(terry)
      assert Enum.map(listed, &{&1.id, &1.used_today}) == [{share.id, 3}, {other.id, 0}]

      assert {:ok, %{people: people, totals: [%{day: day, count: 3}]}} =
               Shares.usage(terry, share.id, 1)

      assert Enum.sort_by(people, & &1.user_id) ==
               Enum.sort_by(
                 [
                   %{user_id: alice.user_id, display_name: "Alice", day: day, count: 2},
                   %{user_id: bob.user_id, display_name: "Bob", day: day, count: 1}
                 ],
                 & &1.user_id
               )

      assert {:ok, %{people: [], totals: []}} = Shares.usage(terry, other.id, 1)
    end

    test "usage refuses days outside the kept window, and a share of another athanor",
         %{terry: terry, alice: alice} do
      share = share!(terry, key!(terry))

      for days <- [0, -1, Arca.ShareUsage.kept_days() + 1, "1", nil] do
        assert {:error, :invalid_days} = Shares.usage(terry, share.id, days), inspect(days)
      end

      assert {:ok, %{people: [], totals: []}} =
               Shares.usage(terry, share.id, Arca.ShareUsage.kept_days())

      assert {:error, :not_found} = Shares.usage(alice, share.id, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # Announcements
  # ---------------------------------------------------------------------------

  describe "announcements" do
    test "each write announces once its share, its kind and who acted; a refused or " <>
           "unchanged write announces nothing",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      entry = key!(terry)
      params = %{entry_id: entry.id, audience: "everyone"}
      {:ok, share} = TestContext.confirming(terry, &Shares.create(&1, params))
      id = share.id

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id, person_daily: 1})

      assert {:ok, :changed} =
               Shares.set_audience(terry, %{
                 share_id: id,
                 audience: "thread",
                 thread_id: traders.id,
                 expected: @everyone
               })

      assert :ok = Shares.revoke(terry, id)

      for kind <- [:created, :caps, :audience, :revoked] do
        assert_received {:share, ^kind, metadata}

        assert metadata == %{
                 instance: terry.instance,
                 share_id: id,
                 kind: kind,
                 user_id: terry.user_id
               }
      end

      refute_received {:share, _, _}

      # A refused or an unchanged write says nothing.
      live_entry = key!(terry)
      live = share!(terry, live_entry)
      seen = %{share_id: live.id, audience: "everyone", thread_id: nil, expected: @everyone}
      to_traders = %{audience: "thread", thread_id: traders.id}

      assert {:error, :already_shared} =
               TestContext.confirming(
                 terry,
                 &Shares.create(&1, %{params | entry_id: live_entry.id})
               )

      assert {:error, {:confirmation_required, _}} =
               Shares.create(terry, %{params | entry_id: key!(terry).id})

      assert {:ok, :unchanged} = Shares.set_caps(terry, %{share_id: live.id})
      assert {:ok, :unchanged} = Shares.set_audience(terry, seen)
      assert {:error, {:conflict, _}} = Shares.set_audience(terry, %{seen | expected: to_traders})

      assert {:error, {:share_unavailable, "revoked"}} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 2})

      refute_received {:share, _, _}
    end
  end
end
