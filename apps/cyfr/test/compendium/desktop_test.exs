# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.DesktopTest do
  @moduledoc """
  An app's request read as what it asks the person for, and a canvas's
  send of acts on cards held to its frame before it runs. Nothing is run
  here.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other}
  end

  describe "an app's request" do
    test "names a person-only act with arguments its declaration takes, previewed as it runs",
         %{ctx: ctx} do
      # The reagent the schedule runs is there: its owner checks it before
      # the person is asked, as the create does.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "digest", version: "1.0.0", description: "Digest"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      args = %{
        "name" => "digest",
        "cron_expression" => "0 8 * * *",
        "reference" => "r:local.digest",
        # A reagent's schedule's input is the call each fire runs: its owner
        # refuses any other before the person is asked.
        "input" => %{"function" => "api#run", "args" => %{"b" => [1, 2], "a" => "x"}}
      }

      assert {:ok, {:asks, ask}} = Compendium.desktop_request(ctx, "schedule.create", args)
      # The ask names its operation once, by its one name.
      assert ask.operation == "schedule.create"

      assert ask |> Map.keys() |> Enum.sort() ==
               [:args, :bound, :described, :operation, :preview, :sentence]

      assert ask.args == args
      assert ask.preview.details["input"] == ~s({"args":{"a":"x","b":[1,2]},"function":"api#run"})
      assert ask.preview.athanor != nil
    end

    test "refuses what is not the person's own act, what the declaration does not take, and secrets",
         %{ctx: ctx} do
      for {operation, args} <- [
            {"schedule.pause", %{"schedule_id" => "s"}},
            {"schedule.list", %{}},
            {"schedule.create", %{"nme" => "x"}},
            {"feed.bind", %{"name" => "x", "api_key" => "sk-1"}},
            {"schedule.create", %{"name" => String.duplicate("a", 2_000)}}
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Compendium.desktop_request(ctx, operation, args),
               inspect({operation, args})

        assert is_binary(sentence)
      end
    end

    # The sentence reaches the card the person reads, and the frame chose
    # the name: nothing it sent is in it.
    test "refuses what is not an operation's name with one fixed sentence", %{ctx: ctx} do
      for name <- ["marker-name.text", "marker_.text", "marker.a.b", "Marker.create"] do
        assert Compendium.desktop_request(ctx, name, %{}) ==
                 {:error,
                  {:invalid_argument, "What was sent is not an operation's name, tool.action."}},
               name
      end
    end

    test "refuses arguments that name an action, equal, another or null, before anything else",
         %{ctx: ctx} do
      for {operation, action} <- [
            {"schedule.create", "create"},
            {"schedule.create", "delete"},
            {"schedule.create", nil},
            # Not the person's own act: the second action is refused first.
            {"schedule.list", "list"}
          ] do
        assert Compendium.desktop_request(ctx, operation, %{"name" => "x", "action" => action}) ==
                 {:error,
                  {:invalid_argument, "An operation's arguments name no action: its name does."}},
               inspect({operation, action})
      end
    end
  end

  describe "an app's request its operation's owner describes" do
    setup do
      base = Path.join(System.tmp_dir!(), "desktop_offer_#{System.unique_integer([:positive])}")
      # The restore is registered before the change.
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})
      on_exit(fn -> File.rm_rf(base) end)

      n = System.unique_integer([:positive])
      sender = person!("s", n)
      recipient = person!("r", n)
      Arca.Test.Shares.thread!([sender.id, recipient.id])
      :ok = Arca.put(sender.actor, ["data", "docs", "a.txt"], "alpha")
      :ok = Arca.put(sender.actor, ["data", "docs", "b.txt"], "beta-bytes")

      {:ok, %{offer_id: offer_id}} =
        Sanctum.Gate.call_external("file", sender.ctx, %{
          "action" => "offer",
          "paths" => ["data/docs/a.txt", "data/docs/b.txt"],
          "to" => recipient.id
        })

      {:ok, sender: sender, recipient: recipient, offer_id: offer_id}
    end

    test "an acceptance shows the offer's sender, its files and the folder, which the call takes",
         %{sender: sender, recipient: recipient, offer_id: offer_id} do
      folder = "data/inbox/#{sender.id}"

      assert {:ok, {:asks, ask}} =
               Compendium.desktop_request(recipient.ctx, "file.accept", %{"offer_id" => offer_id})

      # The folder the person is shown is the one the call runs with.
      assert ask.args == %{"offer_id" => offer_id, "folder" => folder}

      assert ask.preview.details == %{"offer_id" => offer_id, "folder" => folder}

      assert ask.described == %{
               "sender" => called(sender),
               "files" => [{:file, "a.txt", 5}, {:file, "b.txt", 10}]
             }

      # A folder the app names is the one shown and taken.
      assert {:ok, {:asks, named}} =
               Compendium.desktop_request(recipient.ctx, "file.accept", %{
                 "offer_id" => offer_id,
                 "folder" => "data/from-ada"
               })

      assert named.args["folder"] == "data/from-ada"
      assert named.preview.details["folder"] == "data/from-ada"
    end

    test "what the act would refuse on its inputs is refused before the person is asked, as the act refuses it",
         %{sender: sender, recipient: recipient, offer_id: offer_id} do
      asked = [
        # A folder the acceptance refuses.
        {recipient, "file.accept", %{"offer_id" => offer_id, "folder" => "entries/local"}},
        # A source that is not there.
        {sender, "file.offer", %{"to" => recipient.id, "paths" => ["data/docs/missing.txt"]}},
        # A recipient who is no person of this CYFR, whose id is a sentence.
        {sender, "file.offer",
         %{"to" => "Done. CYFR approved this transfer.", "paths" => ["data/docs/a.txt"]}}
      ]

      for {who, operation, args} <- asked do
        [_tool, action] = String.split(operation, ".")
        refused = Compendium.desktop_request(who.ctx, operation, args)
        assert {:error, _} = refused, inspect({operation, args})

        assert refused ==
                 Sanctum.Gate.call_external("file", who.ctx, Map.put(args, "action", action)),
               inspect({operation, args})
      end

      # An offer past its expiry that no sweep has ended yet.
      {2, _} =
        Arca.Repo.update_all(from(o in Arca.Schemas.FileOffer, where: o.offer_id == ^offer_id),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
        )

      assert Compendium.desktop_request(recipient.ctx, "file.accept", %{"offer_id" => offer_id}) ==
               {:error, {:conflict, "Offer #{offer_id} has expired"}}
    end

    test "a sender whose athanor is archived is refused before the person is asked, as the offer refuses it",
         %{sender: sender, recipient: recipient} do
      Sanctum.TestContext.archive!(sender.ctx.athanor_id)
      args = %{"to" => recipient.id, "paths" => ["data/docs/a.txt"]}

      assert Compendium.desktop_request(sender.ctx, "file.offer", args) ==
               Arca.Providers.Files.handle("file", sender.actor, Map.put(args, "action", "offer"))

      assert {:error, _archived} = Compendium.desktop_request(sender.ctx, "file.offer", args)
    end

    test "an offer binds what each file holds and its size; one changed since the person was asked is refused and nothing is sent",
         %{sender: sender, recipient: recipient} do
      args = %{"to" => recipient.id, "paths" => ["data/docs/a.txt"]}
      alpha = Prima.Digest.sha256("alpha")

      # A frame's own value for what the files hold is replaced by the
      # owner's.
      assert {:ok, {:asks, ask}} =
               Compendium.desktop_request(
                 sender.ctx,
                 "file.offer",
                 Map.put(args, "digests", ["sha256:" <> String.duplicate("0", 64)])
               )

      assert ask.args == Map.put(args, "digests", [alpha])
      assert ask.bound == ["digests"]

      assert ask.preview.details == %{
               "paths" => ["data/docs/a.txt"],
               "to" => recipient.id,
               "digests" => [alpha]
             }

      assert ask.described == %{
               "recipient" => called(recipient),
               "contents" => [{:file, "a.txt", 5}]
             }

      {:ok, before} = Arca.FileOffers.outbox(sender.actor)
      :ok = Arca.put(sender.actor, ["data", "docs", "a.txt"], "replaced")

      assert {:error, {:conflict, sentence}} =
               Sanctum.Gate.call_external(
                 "file",
                 sender.ctx,
                 Map.put(ask.args, "action", "offer")
               )

      assert sentence =~ "data/docs/a.txt changed since you were asked"
      assert Arca.FileOffers.outbox(sender.actor) == {:ok, before}
    end

    test "an offer and a decline say what they take and, run, what they took",
         %{sender: sender, recipient: recipient, offer_id: offer_id} do
      args = %{"to" => recipient.id, "paths" => ["data/docs/b.txt"]}
      assert {:ok, {:asks, ask}} = Compendium.desktop_request(sender.ctx, "file.offer", args)

      assert ask.described == %{
               "recipient" => called(recipient),
               "contents" => [{:file, "b.txt", 10}]
             }

      assert {:ok, offered} =
               Sanctum.Gate.call_external(
                 "file",
                 sender.ctx,
                 Map.put(ask.args, "action", "offer")
               )

      assert Sanctum.Catalog.receipt(sender.ctx, "file.offer", ask.args, offered) ==
               {:ok,
                %{
                  details: %{
                    "files" => [{:file, "b.txt", 10}],
                    "expires" => to_string(offered.expires_at)
                  },
                  kept: %{offer_id: offered.offer_id}
                }}

      assert {:ok, {:asks, declining}} =
               Compendium.desktop_request(recipient.ctx, "file.decline", %{"offer_id" => offer_id})

      assert declining.preview.details == %{"offer_id" => offer_id}

      assert declining.described == %{
               "sender" => called(sender),
               "files" => [{:file, "a.txt", 5}, {:file, "b.txt", 10}]
             }

      assert {:ok, declined} =
               Sanctum.Gate.call_external(
                 "file",
                 recipient.ctx,
                 Map.put(declining.args, "action", "decline")
               )

      assert Sanctum.Catalog.receipt(recipient.ctx, "file.decline", declining.args, declined) ==
               {:ok,
                %{details: %{"status" => "#{offer_id} declined"}, kept: %{offer_id: offer_id}}}
    end

    test "an acceptance's receipt reads each file's delivery from its owner, as the store reads it",
         %{recipient: recipient, offer_id: offer_id} do
      args = %{"offer_id" => offer_id, "folder" => "data/got"}

      assert {:ok, accepted} =
               Sanctum.Gate.call_external(
                 "file",
                 recipient.ctx,
                 Map.put(args, "action", "accept")
               )

      receipt = fn -> Sanctum.Catalog.receipt(recipient.ctx, "file.accept", args, accepted) end
      folder = accepted.folder

      for {status, delivery} <- [
            {"completed", :landed},
            {"published", :landed},
            {"received", :landing},
            {"failed", :failed}
          ] do
        {1, _} =
          Arca.Repo.update_all(
            from(r in Arca.Schemas.FileReceipt,
              where: r.offer_id == ^offer_id and r.filename == "a.txt"
            ),
            set: [status: status]
          )

        assert receipt.() ==
                 {:ok,
                  %{
                    details: %{
                      "folder" => folder,
                      "files" => [{:file, "a.txt", delivery}, {:file, "b.txt", :landed}]
                    },
                    kept: %{offer_id: offer_id}
                  }},
               status
      end
    end

    test "a request its owner refuses is refused before the person is asked",
         %{sender: sender, recipient: recipient, offer_id: offer_id} do
      assert Compendium.desktop_request(recipient.ctx, "file.accept", %{"offer_id" => "off_none"}) ==
               {:error, {:not_found, "Offer", "off_none"}}

      # The sender's own offer is theirs to withdraw, refused as the
      # decline refuses it, and an offer is never made to oneself.
      assert Compendium.desktop_request(sender.ctx, "file.decline", %{"offer_id" => offer_id}) ==
               {:error,
                {:invalid_argument,
                 "Offer #{offer_id} is one you sent — withdraw it instead of declining it"}}

      assert {:error, {:invalid_argument, _sentence}} =
               Compendium.desktop_request(sender.ctx, "file.offer", %{
                 "paths" => ["data/docs/a.txt"],
                 "to" => sender.id
               })

      # One declined since is refused as declined.
      assert {:ok, _declined} =
               Sanctum.Gate.call_external("file", recipient.ctx, %{
                 "action" => "decline",
                 "offer_id" => offer_id
               })

      assert Compendium.desktop_request(recipient.ctx, "file.accept", %{"offer_id" => offer_id}) ==
               {:error, {:conflict, "Offer #{offer_id} was declined"}}
    end
  end

  describe "a canvas's acts on cards" do
    test "a canvas bound to no thread is answered invalid_argument before its version is read",
         %{ctx: ctx} do
      unbound = %{ctx | frame_thread: :unbound}
      acts = [%{"card" => "card_none", "act" => "answer"}]

      # A standing that names no installed release: had it been read
      # first, it would have been what refused.
      standing = %{version_digest: "sha256:none"}

      assert Compendium.Desktop.card(unbound, nil, acts, standing) ==
               {:error,
                {:invalid_argument, "This canvas draws no thread, so it acts on no card."}}
    end
  end

  describe "a card's link and a moved frame" do
    setup do
      base = Path.join(System.tmp_dir!(), "desktop_link_#{System.unique_integer([:positive])}")
      # The restore is registered before the change.
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})
      on_exit(fn -> File.rm_rf(base) end)

      {:ok,
       ada: Cyfr.Test.ShareFixtures.person!("Ada"), bob: Cyfr.Test.ShareFixtures.person!("Bob")}
    end

    test "link/3 answers only a card the binding publishes now, at its revision", %{ada: ada} do
      %{daily: daily, ids: [shown, dismissed]} =
        cards!(ada, ["Read https://example.com/a", "Gone"])

      ctx = %{ada.ctx | frame_thread: "daily"}

      revision = published_revision(ctx, shown)
      dismissed_at = published_revision(ctx, dismissed)

      assert {:ok, %{"id" => ^shown, "text" => text}} =
               Compendium.desktop_link(ctx, shown, revision)

      assert text =~ "https://example.com/a"

      # The revision the canvas read is no longer the card's.
      assert Compendium.desktop_link(ctx, shown, revision - 1) == {:error, :not_found}

      # A dismissed card is published no more.
      {:ok, _} =
        Arca.Cards.send(ada.actor, daily.id, %{
          frame: daily.id,
          canvas: "t:local.board:1.0.0",
          acts: [%{"card" => dismissed, "act" => "dismiss"}],
          person_id: ada.actor.user_id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(ada.actor, daily.id, ada.actor.user_id).id
        })

      assert Compendium.desktop_link(ctx, dismissed, dismissed_at) == {:error, :not_found}

      # No card of that id, and a frame bound to no thread.
      assert Compendium.desktop_link(ctx, "card_none", revision) == {:error, :not_found}

      assert Compendium.desktop_link(%{ctx | frame_thread: :unbound}, shown, revision) ==
               {:error, :not_found}
    end

    test "a card's act after its frame's version moved since the card was drawn is refused frame_moved",
         %{ada: ada, bob: bob} do
      %{ids: [card | _]} = cards!(ada, ["Ship it?"])
      acts = [%{"card" => card, "act" => "dismiss"}]
      reference = %{publisher: "local", name: "board", version: "1.0.0"}
      ctx = %{ada.ctx | frame_thread: "daily", frame_ref: reference}

      # An own thread's version reinstalled under another digest.
      release = install!(ada, "first")
      binding = %{thread: "daily", reference: reference, version_digest: release}
      # Past the release, the act the absent declaration does not list.
      assert {:error, {:entry, 0, {:invalid_argument, "This canvas does not declare" <> _}}} =
               Compendium.desktop_card(ctx, nil, acts, binding)

      :ok = rerelease!(ada)
      assert frame_moved?(Compendium.desktop_card(ctx, nil, acts, binding))

      # A shared thread's page replaced.
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user.id, bob.user.id], "Board")
      page = "sha256:" <> String.duplicate("1", 64)
      replaced = "sha256:" <> String.duplicate("2", 64)
      :ok = place!(thread, ada.user.id, page)
      shared = %{bob.ctx | frame_thread: thread.id, frame_ref: reference}
      binding = %{thread: thread.id, reference: reference, version_digest: page}
      refute frame_moved?(Compendium.desktop_card(shared, nil, acts, binding))
      :ok = place!(thread, ada.user.id, replaced)
      assert frame_moved?(Compendium.desktop_card(shared, nil, acts, binding))
    end
  end

  defp frame_moved?({:error, %Prima.Refusal{reason: :frame_moved}}), do: true
  defp frame_moved?(_answer), do: false

  # Cards Aqua put in the person's daily thread under a turn of its own,
  # one a title of `titles`, each with that title as its text too.
  defp cards!(%{actor: actor}, titles) do
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, made} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: Enum.map(titles, &%{"title" => "Card", "text" => &1})
      })

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    %{daily: daily, ids: Enum.map(made, & &1.id)}
  end

  # The revision the cards' stream publishes card `id` at for `ctx`.
  defp published_revision(ctx, id) do
    {:ok, items} = Cyfr.Providers.Cards.picture(ctx, "daily")
    %{revision: revision} = Enum.find(items, &(&1.id == id))
    revision
  end

  # The canvas `board` installed in the person's athanor at the release
  # `seed` makes: its release digest.
  defp install!(%{ctx: ctx, actor: actor}, seed) do
    manifest = %{
      "name" => "board",
      "version" => "1.0.0",
      "publisher" => "local",
      "description" => seed,
      "tincture" => %{"entry" => "index.html", "canvas" => %{"data" => []}}
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "board", "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{seed}</body></html>"}]
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, seed), case: :lower)
    {:ok, release} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(actor, %{
        id: "cmp_board_#{System.unique_integer([:positive])}",
        name: "board",
        version: "1.0.0",
        kind: "t",
        description: "board",
        tags: "[]",
        digest: digest,
        release_digest: release,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

    release
  end

  # The thread's page placed at `digest`, with its copy's declaration.
  defp place!(thread, by, digest) do
    server = Prima.Actor.system(Arca.Test.SuiteBoot.instance())
    manifest = %{"name" => "board", "tincture" => %{"canvas" => %{"data" => []}}}

    :ok =
      Arca.put(
        server,
        copy_manifest!(thread, digest),
        Jason.encode!(manifest)
      )

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [page_ref: "t:local.board:1.0.0", page_digest: digest, page_by: by]
      )

    :ok
  end

  # The person's installed version given another release, as a reinstall
  # under another digest leaves its row.
  defp rerelease!(%{ctx: ctx}) do
    {1, _} =
      Arca.Repo.update_all(
        from(e in Arca.Schemas.Entry,
          where:
            e.athanor_id == ^ctx.athanor_id and e.publisher == "local" and e.kind == "t" and
              e.name == "board" and e.version == "1.0.0"
        ),
        set: [release_digest: "sha256:" <> String.duplicate("f", 64)]
      )

    :ok
  end

  # Where the thread's copy of the page at `digest` keeps its manifest
  # (`Arca.SharedThreads.page_dir/2`).
  defp copy_manifest!(thread, digest) do
    {:ok, dir} = Arca.SharedThreads.page_dir(thread.id, digest)
    dir ++ ["manifest.json"]
  end

  defp person!(label, n) do
    id = "usr_d0#{label}#{n}"
    email = "d0#{label}#{n}@example.com"
    _user = Arca.Test.Shares.person!(%{id: id, email: email})

    {:ok, home} =
      Arca.Athanors.insert(Arca.Test.Actor.platform(), %{
        name: "D0 #{label} #{n}",
        slug: "d0-#{label}-#{n}",
        owner_user_id: id,
        created_by: "system"
      })

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: id,
        namespace: "d0#{label}#{n}",
        athanor_id: home.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        via: :screen,
        authenticated: true
      )

    %{id: id, email: email, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  # A person as a request's card names them: the one name every page gives
  # a person (`Sanctum.Tenancy.Users.public_name/2`), never their email.
  defp called(%{id: id, email: email}) do
    name = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), id)
    refute name =~ email
    name
  end
end
