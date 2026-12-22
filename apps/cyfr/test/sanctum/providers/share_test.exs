# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.ShareTest do
  @moduledoc """
  The `share` tool through the gate: what each action declares, on which
  plane each is reached, what the owner's verbs answer, and what the
  people a share is offered to read. Terry shares one of his own
  attach-only entries; Alice sits with him in the shared thread Traders.
  """

  use ExUnit.Case, async: false

  alias Prima.Test.AuthorityFixtures
  alias Sanctum.TestContext

  @reads ~w(list usage offered)
  @writes ~w(create set_audience set_caps revoke)

  @destination %{
    "hosts" => ["api.example.com"],
    "methods" => ["GET"],
    "paths" => ["/v1/"],
    "scheme" => "https"
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    terry = person!("Terry")
    alice = person!("Alice")
    traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id, alice.user.id], "Traders")

    entry =
      Arca.Test.Shares.entry!(Sanctum.Context.actor(terry.ctx), %{
        field_names: Jason.encode!(["API_KEY"])
      })

    {:ok, terry: terry, alice: alice, traders: traders, entry: entry}
  end

  # A person signed in at this CYFR with their own athanor, and their
  # session's context there.
  defp person!(name) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "local|local|share-#{String.downcase(name)}-#{n}",
        provider: "local",
        name: name
      })

    own = Sanctum.Test.People.athanor!(user)

    %{
      user: user,
      athanor: own,
      ctx: %{TestContext.local(:prism) | user_id: user.id, athanor_id: own.id}
    }
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("share", ctx, args)

  defp operation(action) do
    {:ok, {_module, tool}} = Sanctum.Catalog.lookup("share")
    Enum.find(tool.operations, &(&1.action == action)) || flunk("share.#{action}")
  end

  # The repeat after the proof is the same request.
  defp share!(owner, entry, over \\ %{}) do
    args =
      Map.merge(%{"action" => "create", "entry_id" => entry.id, "audience" => "everyone"}, over)

    assert {:ok, %{share: share}} = TestContext.confirming(owner.ctx, &call(&1, args))
    share
  end

  # A tincture of the owner's athanor, registered as the Compendium
  # registers one; answers its reference.
  defp tincture!(owner) do
    name = "dash-#{System.unique_integer([:positive])}"
    manifest = %{"version" => "1.0.0", "tincture" => %{"entry" => "index.html"}}
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now()

    {:ok, _row} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(owner.ctx), %{
        id: "cmp_#{name}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|share",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    "t:local." <> name
  end

  defp stored(owner) do
    {:ok, shares} = Arca.Shares.list(Sanctum.Context.actor(owner.ctx))
    shares
  end

  # A chain authority whose ingress edge grants exactly `tools`.
  defp granting(tools) do
    source = AuthorityFixtures.caller_ref()

    {:ok, blob} =
      AuthorityFixtures.graph_map()
      |> put_in(["nodes", source, "edges", "@ingress", "tools"], Enum.sort(tools))
      |> Prima.Authority.Blob.parse()

    {:ok, authority} =
      Prima.Authority.root(AuthorityFixtures.spec(), blob, ceiling: AuthorityFixtures.ceiling())

    authority
  end

  defp in_chain(ctx, args, authority) do
    lineage =
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: authority})
      |> Map.take([:parent_execution_id, :attempt])

    Sanctum.Gate.call_in_chain("share", Sanctum.Context.enter_guest(ctx), args, authority,
      lineage: lineage
    )
  end

  describe "the declaration" do
    test "list, usage and offered are reads on both planes; every write is the owner's, " <>
           "interactive and external alone" do
      for action <- @reads do
        op = operation(action)

        assert {op.kind, op.planes, op.consent, op.scope} ==
                 {:read, [:external, :in_chain], nil, nil}

        assert Sanctum.Catalog.chain_reachable?("share", action), action
      end

      for action <- @writes do
        op = operation(action)
        assert {op.planes, op.consent, op.scope} == {[:external], :interactive, nil}, action
        refute Sanctum.Catalog.chain_reachable?("share", action), action
      end

      assert operation("list").args == [] and operation("offered").args == []
      assert operation("revoke").kind == :destructive

      # Revoking takes authority away and gives none; nothing else here does.
      assert for(a <- @reads ++ @writes, Sanctum.Catalog.reduces_authority?("share.#{a}"), do: a) ==
               ["revoke"]

      assert Enum.sort(Enum.map(operation("create").args, & &1.name)) ==
               Enum.sort(~w(entry_id tincture audience thread_id person_daily total_daily))

      # A creation's caps are a default; set_caps names both, null for no limit.
      for {action, required} <- [{"create", false}, {"set_caps", true}],
          name <- ~w(person_daily total_daily) do
        cap = Enum.find(operation(action).args, &(&1.name == name))

        assert {cap.required, cap.nullable, cap.min, cap.max} ==
                 {required, true, 0, Arca.Shares.max_cap()},
               "#{action}.#{name}"
      end

      audience = Enum.find(operation("create").args, &(&1.name == "audience"))
      assert {audience.required, audience.enum} == {true, ~w(everyone thread)}

      args = Map.new(operation("set_audience").args, &{&1.name, &1})
      assert Enum.sort(Map.keys(args)) == ~w(audience expected share_id thread_id)
      assert {:record, fields} = args["expected"].type
      assert args["expected"].required
      assert Enum.sort(Enum.map(fields, & &1.name)) == ~w(audience thread_id)

      days = Enum.find(operation("usage").args, &(&1.name == "days"))
      assert {days.required, days.min, days.max} == {true, 1, Arca.ShareUsage.kept_days()}
    end

    test "an audience or a cap the declaration refuses is refused before a handler, and " <>
           "nothing is written",
         %{terry: terry, entry: entry} do
      for over <- [
            %{"audience" => "anyone"},
            %{"audience" => nil},
            %{"person_daily" => -1},
            %{"total_daily" => "5"},
            %{"person_daily" => 1.5}
          ] do
        args =
          Map.merge(
            %{"action" => "create", "entry_id" => entry.id, "audience" => "everyone"},
            over
          )

        assert {:error, %Prima.Refusal{stage: :admission, class: :invalid_argument}} =
                 call(terry.ctx, args),
               inspect(over)
      end

      assert stored(terry) == []
    end
  end

  describe "the owner" do
    test "creates, lists, caps, moves and revokes a share through the gate, and no answer " <>
           "carries a value",
         %{terry: terry, traders: traders, entry: entry} do
      create = %{
        "action" => "create",
        "entry_id" => entry.id,
        "audience" => "thread",
        "thread_id" => traders.id,
        "person_daily" => 5
      }

      # Sharing a key offers it to more people: the person confirms it.
      assert {:error, {:confirmation_required, %{operation: "share.create"}}} =
               call(terry.ctx, create)

      assert stored(terry) == []

      assert {:ok, %{share: share} = answer} =
               TestContext.confirming(terry.ctx, &call(&1, create))

      assert "shr_" <> _ = share.id

      assert Map.take(share, [
               :entry_id,
               :audience,
               :thread_id,
               :person_daily,
               :total_daily,
               :status
             ]) ==
               %{
                 entry_id: entry.id,
                 audience: "thread",
                 thread_id: traders.id,
                 person_daily: 5,
                 total_daily: nil,
                 status: "active"
               }

      assert {:ok, %{shares: [listed]} = listing} = call(terry.ctx, %{"action" => "list"})
      assert {listed.id, listed.used_today} == {share.id, 0}

      # A call that names one cap is refused, and the other cap stands.
      for {one, missing} <- [
            {%{"total_daily" => 10}, "person_daily"},
            {%{"person_daily" => 1}, "total_daily"}
          ] do
        set_one = Map.merge(%{"action" => "set_caps", "share_id" => share.id}, one)

        assert {:error, %Prima.Refusal{stage: :admission, message: message}} =
                 call(terry.ctx, set_one)

        assert message == "Missing required field: " <> missing
      end

      assert [%{person_daily: 5, total_daily: nil}] = stored(terry)

      # Both caps are written: null is no limit.
      caps = %{
        "action" => "set_caps",
        "share_id" => share.id,
        "person_daily" => nil,
        "total_daily" => 10
      }

      assert {:ok, %{status: "updated", changed: true}} = call(terry.ctx, caps)
      assert [%{person_daily: nil, total_daily: 10}] = stored(terry)
      assert {:ok, %{changed: false}} = call(terry.ctx, caps)

      # Widening to everyone asks the confirmation; narrowing back does not.
      widen = %{
        "action" => "set_audience",
        "share_id" => share.id,
        "audience" => "everyone",
        "expected" => %{"audience" => "thread", "thread_id" => traders.id}
      }

      assert {:error, {:confirmation_required, %{operation: "share.set_audience"}}} =
               call(terry.ctx, widen)

      assert {:ok, %{direction: "wider", to: "everyone on this CYFR"}} =
               TestContext.confirming(terry.ctx, &call(&1, widen))

      assert [%{audience: "everyone", thread_id: nil}] = stored(terry)

      narrow = %{
        "action" => "set_audience",
        "share_id" => share.id,
        "audience" => "thread",
        "thread_id" => traders.id,
        "expected" => %{"audience" => "everyone"}
      }

      assert {:ok, %{direction: "narrower", from: "everyone on this CYFR", visits: []}} =
               call(terry.ctx, narrow)

      # Decided against an audience that moved since: a conflict, and the
      # stored audience stands.
      assert {:error,
              {:conflict, "The audience changed since it was shown, so nothing was saved."}} =
               call(terry.ctx, narrow)

      assert [%{audience: "thread"}] = stored(terry)

      # A revoke names the audience it was shown: none is refused, and one
      # that moved since is a conflict, the share still active.
      revoke = %{"action" => "revoke", "share_id" => share.id}

      assert {:error,
              %Prima.Refusal{stage: :admission, message: "Missing required field: expected"}} =
               call(terry.ctx, revoke)

      assert {:error,
              {:conflict, "The share changed since it was shown, so nothing was revoked."}} =
               call(terry.ctx, Map.put(revoke, "expected", %{"audience" => "everyone"}))

      assert [%{audience: "thread", status: "active"}] = stored(terry)

      assert {:ok, %{status: "revoked", share_id: id} = revoked} =
               call(
                 terry.ctx,
                 Map.put(revoke, "expected", %{"audience" => "thread", "thread_id" => traders.id})
               )

      assert id == share.id

      assert Map.keys(revoked) |> Enum.sort() == [
               :offered_to,
               :share_id,
               :shared,
               :status,
               :visits
             ]

      assert {revoked.shared, revoked.visits} == {entry.name, []}
      assert [%{status: "revoked"}] = stored(terry)

      refute inspect([answer, listing, revoked]) =~ "sealed-bytes"
    end

    test "a key is shared, and its shares read, from the person's own athanor alone",
         %{terry: terry, alice: alice, entry: entry} do
      # Terry's context in another person's athanor: not his own.
      elsewhere = %{terry.ctx | athanor_id: alice.athanor.id}

      for args <- [
            %{"action" => "create", "entry_id" => entry.id, "audience" => "everyone"},
            %{"action" => "list"}
          ] do
        assert {:error, {:invalid_argument, "not_own_athanor: " <> _}} = call(elsewhere, args),
               args["action"]
      end

      # Alice's own athanor holds no entry of Terry's.
      assert {:error, :not_found} =
               call(alice.ctx, %{
                 "action" => "create",
                 "entry_id" => entry.id,
                 "audience" => "everyone"
               })

      assert stored(terry) == []
    end
  end

  describe "a tincture's share" do
    test "share.create takes exactly one of entry_id and tincture, confirms credential_sharing " <>
           "and refuses a second active share of one tincture and audience; share.list " <>
           "answers its link",
         %{terry: terry, entry: entry} do
      reference = tincture!(terry)

      for args <- [
            %{"entry_id" => entry.id, "tincture" => reference},
            %{}
          ] do
        assert {:error, {:invalid_argument, "source_required: " <> _}} =
                 call(
                   terry.ctx,
                   Map.merge(%{"action" => "create", "audience" => "everyone"}, args)
                 )
      end

      create = %{"action" => "create", "tincture" => reference, "audience" => "everyone"}

      assert {:error, {:confirmation_required, %{operation: "share.create"} = asked}} =
               call(terry.ctx, create)

      assert {:ok, %{action: "credential_sharing"}} =
               Arca.PendingConfirmations.get(
                 Sanctum.Context.actor(terry.ctx),
                 Prima.Confirmation.ref(asked.id)
               )

      assert stored(terry) == []

      assert {:ok, %{share: share}} = TestContext.confirming(terry.ctx, &call(&1, create))
      assert {share.tincture, share.entry_id} == {reference, nil}

      assert {:error, {:conflict, "It is already shared with everyone on this CYFR."}} =
               TestContext.confirming(terry.ctx, &call(&1, create))

      assert [_one] = stored(terry)

      link = Sanctum.Shares.link(terry.ctx.instance, share.id)
      assert {:ok, %{shares: [listed]}} = call(terry.ctx, %{"action" => "list"})
      assert {listed.id, listed.tincture, listed.link} == {share.id, reference, link}
    end
  end

  describe "a share its audience already has" do
    test "a second share with a thread, or one moved to it, is refused in a sentence",
         %{terry: terry, traders: traders, entry: entry} do
      share!(terry, entry, %{"audience" => "thread", "thread_id" => traders.id})
      everyone = share!(terry, entry, %{"audience" => "everyone"})
      said = {:error, {:conflict, "It is already shared with that thread."}}
      to = %{"audience" => "thread", "thread_id" => traders.id}

      again = Map.merge(to, %{"action" => "create", "entry_id" => entry.id})
      assert call(terry.ctx, again) == said

      moved =
        Map.merge(to, %{
          "action" => "set_audience",
          "share_id" => everyone.id,
          "expected" => %{"audience" => "everyone"}
        })

      assert TestContext.confirming(terry.ctx, &call(&1, moved)) == said
    end
  end

  describe "the people a share is offered to" do
    test "Alice, in the thread Terry shared with, sees his share with its owner, and after " <>
           "she leaves the thread the same read omits it",
         %{terry: terry, alice: alice, traders: traders, entry: entry} do
      share =
        share!(terry, entry, %{
          "audience" => "thread",
          "thread_id" => traders.id,
          "person_daily" => 40
        })

      assert {:ok, %{shares: [offer]}} = call(alice.ctx, %{"action" => "offered"})

      assert Map.take(offer, [
               :id,
               :owner,
               :provider_hint,
               :field_names,
               :destination,
               :used_today,
               :person_daily
             ]) ==
               %{
                 id: share.id,
                 owner: "Terry",
                 provider_hint: "example.com",
                 field_names: ["API_KEY"],
                 destination: @destination,
                 used_today: 0,
                 person_daily: 40
               }

      refute inspect(offer) =~ "sealed-bytes"
      refute Map.has_key?(offer, :name)

      # A share is never offered to its own owner.
      assert {:ok, %{shares: []}} = call(terry.ctx, %{"action" => "offered"})

      :ok = Cyfr.Test.ShareFixtures.leave!(traders, alice)
      assert {:ok, %{shares: []}} = call(alice.ctx, %{"action" => "offered"})
    end

    test "Terry's usage names Alice and her count, and Alice reads her own count alone",
         %{terry: terry, alice: alice, entry: entry} do
      share = share!(terry, entry)
      owner = Sanctum.Context.actor(terry.ctx)

      for _ <- 1..2,
          do:
            assert(
              {:ok, _} =
                Arca.ShareUsage.claim(owner, share.id, alice.user.id, %{
                  audience: "everyone",
                  thread_id: nil
                })
            )

      today = DateTime.to_date(Arca.ServerMetaStorage.now!())

      assert {:ok, %{share_id: id, people: people, totals: totals}} =
               call(terry.ctx, %{"action" => "usage", "share_id" => share.id, "days" => 1})

      assert id == share.id

      assert people == [
               %{user_id: alice.user.id, display_name: "Alice", day: today, count: 2}
             ]

      assert totals == [%{day: today, count: 2}]

      assert {:ok, %{shares: [%{id: ^id, used_today: 2}]}} =
               call(alice.ctx, %{"action" => "offered"})

      # Another person's share is not Alice's to read the use of.
      assert {:error, :not_found} =
               call(alice.ctx, %{"action" => "usage", "share_id" => share.id, "days" => 1})
    end

    test "the assistant reads share.offered in a chain and cannot create a share there",
         %{terry: terry, alice: alice, entry: entry} do
      share = share!(terry, entry)
      authority = granting(["share.offered", "share.create"])

      assert {:ok, %{shares: [%{id: id, owner: "Terry"}]}} =
               in_chain(alice.ctx, %{"action" => "offered"}, authority)

      assert id == share.id

      alice_entry = Arca.Test.Shares.entry!(Sanctum.Context.actor(alice.ctx))

      assert {:error, %Prima.Refusal{stage: :admission, message: message}} =
               in_chain(
                 alice.ctx,
                 %{"action" => "create", "entry_id" => alice_entry.id, "audience" => "everyone"},
                 authority
               )

      assert message =~ "not reachable from a running chain"
      assert stored(alice) == []
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action of share answers" do
    # A caller shown one action learns of no other from the words of its
    # answers (an argument's words are main's, written for every action
    # that shares the argument).
    test "a view of one action names no other action in an answer's description" do
      tool = declared_tool()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry",
         %{terry: terry, alice: alice, traders: traders, entry: entry} do
      held = fn action, entry, result ->
        Prima.Test.Answers.assert_answer(Sanctum.Provider, "share", action, entry, result)
      end

      create = %{
        "action" => "create",
        "entry_id" => entry.id,
        "audience" => "thread",
        "thread_id" => traders.id
      }

      %{share: share} =
        held.("create", "made", TestContext.confirming(terry.ctx, &call(&1, create)))

      held.("list", "shares", call(terry.ctx, %{"action" => "list"}))

      caps = %{
        "action" => "set_caps",
        "share_id" => share.id,
        "person_daily" => nil,
        "total_daily" => 10
      }

      held.("set_caps", "capped", call(terry.ctx, caps))

      assert %{shares: [_]} =
               held.("offered", "offers", call(alice.ctx, %{"action" => "offered"}))

      {:ok, _} =
        Arca.ShareUsage.claim(Sanctum.Context.actor(terry.ctx), share.id, alice.user.id, %{
          audience: "thread",
          thread_id: traders.id
        })

      usage = %{"action" => "usage", "share_id" => share.id, "days" => 1}
      assert %{people: [_], totals: [_]} = held.("usage", "use", call(terry.ctx, usage))

      widen = %{
        "action" => "set_audience",
        "share_id" => share.id,
        "audience" => "everyone",
        "expected" => %{"audience" => "thread", "thread_id" => traders.id}
      }

      held.("set_audience", "moved", TestContext.confirming(terry.ctx, &call(&1, widen)))

      revoke = %{
        "action" => "revoke",
        "share_id" => share.id,
        "expected" => %{"audience" => "everyone"}
      }

      held.("revoke", "ended", call(terry.ctx, revoke))
    end

    # A receipt reads only what its entry requires: handed the least
    # answer, each still says what the change took.
    test "the receipts of an audience changed and a share revoked read their least answers",
         %{terry: terry} do
      for {action, entry, receipt} <- [
            {"set_audience", "moved", &Sanctum.Providers.Share.described_audience/3},
            {"revoke", "ended", &Sanctum.Providers.Share.described_revoke/3}
          ] do
        least = Prima.Operation.example_answer(operation(action), entry, :least)
        assert {:ok, %{details: %{} = details}} = receipt.(terry.ctx, %{}, least), action
        assert details != %{}, action
      end
    end
  end

  defp declared_tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "share"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  test "a share just made is active and has had no use", %{terry: terry, entry: entry} do
    args = %{"action" => "create", "entry_id" => entry.id, "audience" => "everyone"}
    {:ok, made} = TestContext.confirming(terry.ctx, &call(&1, args))
    operation = operation("create")
    assert Prima.Operation.answer_error(operation, "made", made) == nil

    for share <- [%{made.share | status: "revoked"}, %{made.share | used_today: 1}] do
      assert Prima.Operation.answer_error(operation, "made", %{made | share: share})
    end
  end
end
