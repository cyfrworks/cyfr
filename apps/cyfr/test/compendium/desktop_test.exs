# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.DesktopTest do
  @moduledoc """
  An app's request about a schedule read as what it asks the person for,
  and a canvas's send of acts on cards held to its frame before it runs.
  Nothing is run here.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  @call %{"function" => "api#run", "args" => %{"b" => [1, 2], "a" => "x"}}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other}
  end

  describe "an app's request" do
    # The frame of an app whose manifest names the reagent `digest`, which
    # the athanor holds beside `other`, one the manifest does not name.
    setup %{ctx: ctx} do
      for name <- ~w(digest other) do
        {:ok, _} =
          Compendium.Registry.publish_bytes(
            ctx,
            Cyfr.Test.Guests.wasm(:reagent),
            %{name: name, version: "1.0.0", description: name},
            unit_files: Cyfr.Test.Guests.unit_files(:reagent)
          )
      end

      release =
        install!(%{ctx: ctx, actor: Sanctum.Context.actor(ctx)}, "planner", %{
          "tincture" => %{"entry" => "index.html"},
          "dependencies" => %{"static" => ["r:local.digest"]}
        })

      reference = %{publisher: "local", name: "planner", version: "1.0.0"}

      {:ok,
       app: %{ctx | frame_thread: :unbound, frame_ref: reference},
       binding: %{thread: nil, reference: reference, version_digest: release}}
    end

    defp scheduled!(ctx, name) do
      {:ok, %{schedule_id: id}} =
        Sanctum.Gate.call_external("schedule", ctx, %{
          "action" => "create",
          "name" => name,
          "cron_expression" => "0 8 * * *",
          "reference" => "r:local.digest",
          "input" => @call
        })

      id
    end

    test "names a schedule of a reagent its manifest names, previewed as it runs",
         %{app: app, binding: binding} do
      args = %{
        "name" => "digest",
        "cron_expression" => "0 8 * * *",
        "reference" => "r:local.digest",
        # A reagent's schedule's input is the call each fire runs: its owner
        # refuses any other before the person is asked.
        "input" => @call
      }

      assert {:ok, {:asks, ask}} =
               Compendium.desktop_request(app, "schedule.create", args, binding)

      # The ask names its operation once, by its one name.
      assert ask.operation == "schedule.create"

      assert ask |> Map.keys() |> Enum.sort() ==
               [:args, :bound, :described, :operation, :preview, :sentence]

      assert ask.args == args
      assert ask.preview.details["input"] == ~s({"args":{"a":"x","b":[1,2]},"function":"api#run"})
      assert ask.preview.athanor != nil
    end

    test "about a reagent the manifest does not name is refused as undeclared, to set or to change",
         %{app: app, binding: binding} do
      id = scheduled!(app, "digest")

      for {operation, args} <- [
            {"schedule.create",
             %{"name" => "more", "cron_expression" => "0 8 * * *", "input" => @call}},
            {"schedule.update", %{"schedule_id" => id}}
          ] do
        assert {:error, %Prima.Refusal{reason: :undeclared_reagent}} =
                 Compendium.desktop_request(
                   app,
                   operation,
                   Map.put(args, "reference", "r:local.other"),
                   binding
                 ),
               operation
      end
    end

    test "changes, pauses, resumes and ends a schedule the app set, by name or id, bound to its id",
         %{app: app, binding: binding} do
      id = scheduled!(app, "mine")

      for operation <- ~w(schedule.update schedule.pause schedule.resume schedule.delete),
          named <- ["mine", id] do
        args = %{"schedule_id" => named}

        args =
          if operation == "schedule.update",
            do: Map.put(args, "cron_expression", "0 9 * * *"),
            else: args

        assert {:ok, {:asks, ask}} = Compendium.desktop_request(app, operation, args, binding)
        assert ask.args["schedule_id"] == id, operation
        assert ask.described == %{"schedule" => "mine"}, operation
      end
    end

    # One another set is refused in the very words of one that is not there.
    test "about a schedule the app did not set is answered as one that is not there",
         %{ctx: ctx, app: app, binding: binding} do
      gardener = %{app | frame_ref: %{app.frame_ref | name: "gardener"}}
      others = [scheduled!(ctx, "persons"), scheduled!(gardener, "anothers")]

      for operation <- ~w(schedule.update schedule.pause schedule.resume schedule.delete),
          named <- ["persons", "anothers", "nobodys" | others] do
        args = %{"schedule_id" => named}

        assert Compendium.desktop_request(app, operation, args, binding) ==
                 {:error, {:not_found, "Schedule", named}},
               inspect({operation, named})
      end
    end

    test "for anything but a schedule's setting, change or end is refused in one sentence",
         %{app: app, binding: binding} do
      for operation <-
            ~w(schedule.list schedule.get schedule.re_resolve vault.create feed.bind file.accept
               share.create layout.edit thread.send execution.run) do
        assert {:error, {:invalid_argument, sentence}} =
                 Compendium.desktop_request(app, operation, %{}, binding),
               operation

        assert sentence =~ "a request for #{operation}: a tincture asks only about schedules"
      end
    end

    test "refuses what the declaration does not take, and secrets", %{app: app, binding: binding} do
      for args <- [
            %{"nme" => "x"},
            %{"name" => "x", "api_key" => "sk-1"},
            %{"name" => String.duplicate("a", 2_000)}
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Compendium.desktop_request(app, "schedule.create", args, binding),
               inspect(args)

        assert is_binary(sentence)
      end
    end

    # A whole number written 3.0 is 3, as the gate reads the same call.
    test "is held to what the gate makes of the same arguments", %{app: app, binding: binding} do
      args = %{
        "name" => "digest",
        "cron_expression" => "0 8 * * *",
        "reference" => "r:local.digest",
        "input" => @call,
        "missed_runs" => "catch_up",
        "catch_up_limit" => 3.0
      }

      assert {:ok, {:asks, _ask}} =
               Compendium.desktop_request(app, "schedule.create", args, binding)
    end

    test "of a version that moved since the frame opened is refused", %{
      app: app,
      binding: binding
    } do
      moved = %{binding | version_digest: "sha256:" <> String.duplicate("0", 64)}

      assert frame_moved?(
               Compendium.desktop_request(app, "schedule.pause", %{"schedule_id" => "x"}, moved)
             )
    end

    # The sentence reaches the card the person reads, and the frame chose
    # the name: nothing it sent is in it.
    test "refuses what is not an operation's name with one fixed sentence",
         %{app: app, binding: binding} do
      for name <- ["marker-name.text", "marker_.text", "marker.a.b", "Marker.create"] do
        assert Compendium.desktop_request(app, name, %{}, binding) ==
                 {:error,
                  {:invalid_argument, "What was sent is not an operation's name, tool.action."}},
               name
      end
    end

    test "refuses arguments that name an action, equal, another or null, before anything else",
         %{app: app, binding: binding} do
      for {operation, action} <- [
            {"schedule.create", "create"},
            {"schedule.create", "delete"},
            {"schedule.create", nil},
            # No request of an app's: the second action is refused first.
            {"schedule.list", "list"}
          ] do
        args = %{"name" => "x", "action" => action}

        assert Compendium.desktop_request(app, operation, args, binding) ==
                 {:error,
                  {:invalid_argument, "An operation's arguments name no action: its name does."}},
               inspect({operation, action})
      end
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
      release =
        install!(ada, "board", %{
          "tincture" => %{"entry" => "index.html", "canvas" => %{"data" => []}}
        })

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

  # The tincture `name` installed in the person's athanor with `declared`
  # in its manifest: its release digest.
  defp install!(%{ctx: ctx, actor: actor}, name, declared) do
    manifest =
      Map.merge(declared, %{"name" => name, "version" => "1.0.0", "publisher" => "local"})

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(actor, %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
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
end
