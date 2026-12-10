# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellThreadCanvasTest do
  @moduledoc """
  The threads a person's shell moves between, and the canvas each runs
  (`PrismWeb.ShellLive`).

  The shell lists the daily thread and every workspace thread of the
  person's athanor not archived, none left out past the store's 200, in
  the store's order after each announcement of a thread, and shows a
  workspace thread, named by its id or reached by a swipe, only when the
  lookup finds it a workspace thread of that athanor in the shell's own
  CYFR, not archived; one archived and named is shown and held beside the
  list, which the keys walk without it. A shared thread the person sits
  in, picked, draws the daily thread's canvas, and leaves the screen when
  their seat ends or the thread closes. Each
  thread shown opens one frame of its own canvas, whose credential's row
  names the thread, and the thread left is frozen. The daily thread runs
  the layout's `daily`, a workspace thread the canvas its row names, else
  the layout's `workspace`, and a change of the layout or of a thread's
  row replaces the frames of the threads it names and no other, at once
  for the thread shown when it is named again. A thread's apps are its
  own, kept across a reload and on a second shell, a write of them given
  up lets go of that thread's alone, and its frames end with it at its
  archive. A canvas shows only its own
  thread's files. A frame that dies and a canvas not installed each stay
  on their thread. A canvas somebody else published draws a thread as the
  person's own does: its versions, its trials, its grant and its
  fallback are its own, and nothing it may do depends on its publisher.
  The chooser of canvases takes no event.

  Opens a second CYFR beside the suite's for the module
  (`Cyfr.Test.Instances`), seeded with the suite's local ids.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias Cyfr.Test.Instances
  alias Prism.Frames
  alias Sanctum.TinctureAuth

  # The shipped canvas's versions, as the seed holds them.
  @seed_canvas Path.expand("../../../../../seed/entries/local/t/canvas", __DIR__)

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base =
      Path.join(System.tmp_dir!(), "shell_thread_canvas_#{System.unique_integer([:positive])}")

    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    person = person(user, athanor)

    {:ok,
     conn: conn,
     user: user,
     athanor: athanor,
     ctx: ctx,
     person: person,
     actor: Sanctum.Context.actor(person)}
  end

  # ---- what the athanor holds -----------------------------------------------

  # A tincture version laid in the athanor's tree with its entry row and
  # granted, unless `granted: false` leaves the grant as it was:
  # `tincture` its manifest's block, `files` its files, under `publisher`
  # (`local` unless named).
  defp lay!(ctx, name, version, tincture, files, opts \\ []) do
    publisher = Keyword.get(opts, :publisher, "local")

    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => publisher,
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
      manifest: manifest,
      files: files
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name <> version), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: publisher,
        publisher_id: "local|#{publisher}|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    acknowledged!(ctx)

    if Keyword.get(opts, :granted, true), do: granted!(ctx, "t:#{publisher}.#{name}")

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    :ok
  end

  # The person's grant of `ref`, as `Sanctum.Test.ConsentFixtures.grant_tincture!/2`
  # seeds one, under ids that carry the publisher, so two publishers'
  # tinctures of one name hold two grants.
  defp granted!(ctx, ref) do
    {:ok, %{namespace: publisher, name: name}} = Prima.EntryRef.parse(ref)
    id = String.replace("#{publisher}_#{name}", ["-", "."], "_")

    :ok =
      Sanctum.Test.ConsentFixtures.seed_head!(
        ctx,
        %{id: "prof_" <> id, kind: :owner, source_ref: ref, label: "default", status: :active},
        %{
          id: "cons_" <> id,
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: :live,
          commit_digest: "sha256:commit",
          resolved_policy: Sanctum.Test.ConsentFixtures.empty_policy(ref),
          activation: %{ref => "sha256:act"}
        }
      )
  end

  # The rows these fixtures write are the registry's, as a commit would
  # have written them: the root's projection is told it holds them, so a
  # read derives nothing over them from the units the fixtures commit.
  defp acknowledged!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  # A canvas installed as `lay!/6` lays it: `:version` (1.0.0 unless
  # named), whose canvas block reads `:data` (runs.changes unless named)
  # with `:block` merged in. Its versions document makes `:working` its
  # working version, the version installed unless named, so it opens live
  # with no trial; `working: nil` leaves the document as it was.
  defp canvas!(ctx, name, opts \\ []) do
    publisher = Keyword.get(opts, :publisher, "local")
    version = Keyword.get(opts, :version, "1.0.0")

    block =
      Map.merge(%{"data" => Keyword.get(opts, :data, ["runs.changes"])}, opts[:block] || %{})

    lay!(
      ctx,
      name,
      version,
      %{"entry" => "index.html", "canvas" => block},
      [{"index.html", "<html><head></head><body>#{name}</body></html>"}],
      opts
    )

    case Keyword.get(opts, :working, version) do
      nil -> :ok
      working -> versions!(ctx, publisher, name, %{working: working})
    end
  end

  # The versions document of `publisher`'s canvas `name`, as a trial
  # leaves it.
  defp versions!(ctx, publisher, name, fields) do
    actor = Sanctum.Context.actor(ctx)
    key = Prima.EntryRef.canvas_key(publisher, name)

    revision =
      case Arca.CanvasVersions.get(actor, key) do
        {:ok, %{revision: revision}} -> revision
        {:error, :not_found} -> 0
      end

    {:ok, _} =
      Arca.CanvasVersions.publish(
        actor,
        key,
        Map.merge(Arca.CanvasVersions.empty(), fields),
        revision
      )

    :ok
  end

  defp versions(ctx, publisher, name) do
    case Arca.CanvasVersions.get(
           Sanctum.Context.actor(ctx),
           Prima.EntryRef.canvas_key(publisher, name)
         ) do
      {:ok, %{document: document}} -> document
      {:error, :not_found} -> Arca.CanvasVersions.empty()
    end
  end

  # A canvas version installed as a pull installs it, through the
  # registry's archive path, which commits the unit: `block` its canvas
  # block. The projection of the athanor's entries then reflects it and
  # announces the athanor's tinctures changed, as the reconciler, which
  # the suite runs on demand, does after a commit. Nothing else is told
  # of it.
  defp pulled!(ctx, publisher, name, version, block) do
    manifest = %{
      "publisher" => publisher,
      "name" => name,
      "version" => version,
      "tincture" => %{"entry" => "index.html", "canvas" => block}
    }

    tar = Path.join(System.tmp_dir!(), "pulled_#{System.unique_integer([:positive])}.tar")
    on_exit(fn -> File.rm(tar) end)
    :ok = :erl_tar.create(String.to_charlist(tar), [{~c"index.html", "<html></html>"}])

    assert {:ok, _} =
             Compendium.Registry.publish_tincture_archive(
               ctx,
               :zlib.gzip(File.read!(tar)),
               %{
                 publisher: publisher,
                 name: name,
                 version: version,
                 manifest: Jason.encode!(manifest)
               }
             )

    :ok = Compendium.ProjectionReconciler.await(ctx, "entries")
  end

  # An app: a tincture that is no canvas, installed and granted.
  defp app!(ctx, name) do
    lay!(ctx, name, "1.0.0", %{"entry" => "index.html", "frame" => %{}}, [
      {"index.html", "<html><head></head><body>#{name}</body></html>"}
    ])
  end

  # The shipped canvas: the newest version the seed holds.
  defp seed,
    do: Path.join(@seed_canvas, Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version)

  defp seed_manifest,
    do: seed() |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()

  # The install media ships the canvas, a seed tree of the test's own
  # restored when it ends, and the athanor holds it as the seed does: a
  # fallback has the shipped canvas to open.
  defp seeded!(ctx) do
    tree =
      Path.join(
        System.tmp_dir!(),
        "shell_thread_canvas_seed_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(tree) end)
    File.mkdir_p!(Path.join(tree, "entries/local/t/canvas"))
    File.cp_r!(seed(), Path.join(tree, "entries/local/t/canvas/#{Path.basename(seed())}"))
    Prima.Test.Env.put_app_env(:arca, :seed_path, tree)

    manifest = seed_manifest()

    files =
      for path <- Path.wildcard(Path.join(seed(), "**/*")),
          File.regular?(path),
          relative = Path.relative_to(path, seed()),
          relative != "cyfr-manifest.json",
          do: {relative, File.read!(path)}

    lay!(ctx, "canvas", manifest["version"], manifest["tincture"], files)
  end

  # The person's own context, as another of their sessions holds it.
  defp person(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  # The person's layout with `keys` in place of its own, edited through
  # the layout tool from another session of theirs, which announces it to
  # each shell they have open.
  defp edit!(person, keys) do
    {:ok, %{document: document, revision: revision}} = Compendium.Providers.Layout.read(person)

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", person, %{
        "action" => "edit",
        "document" => Map.merge(Prima.Layout.to_json(document), keys),
        "revision" => revision
      })
  end

  # Workspace thread `thread`'s apps, each of `names` a window on the
  # desk, written through the layout tool as the person.
  defp arranged!(person, thread, names) do
    tinctures =
      for {name, order} <- Enum.with_index(names) do
        %{
          "tincture" => "t:local.#{name}",
          "placement" => "window",
          "order" => order,
          "minimised" => false,
          "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}
        }
      end

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", person, %{
        "action" => "arrange",
        "thread" => thread,
        "arrangement" => %{"postures" => %{"desk" => %{"tinctures" => tinctures}}},
        "revision" => 0
      })
  end

  # A workspace thread's row as the store writes it, of athanor
  # `athanor_id`, its last activity `at`: `:id` its id (a new one unless
  # named), `:canvas` the canvas it names (none unless named), archived
  # when `:archived`.
  defp thread_row(athanor_id, title, at, opts) do
    %{
      id: Keyword.get_lazy(opts, :id, fn -> Prima.UUID7.generate_id("thread") end),
      athanor_id: athanor_id,
      kind: "workspace",
      workspace_state: "done",
      title: title,
      canvas: Keyword.get(opts, :canvas),
      created_by: Prima.Author.system(),
      last_message_at: at,
      archived_at: if(Keyword.get(opts, :archived, false), do: DateTime.utc_now()),
      inserted_at: at,
      updated_at: at
    }
  end

  defp insert!(instance, rows) do
    {_count, _} =
      Arca.Instance.bind(instance, fn -> Arca.Repo.insert_all(Arca.Schemas.Thread, rows) end)

    rows
  end

  # Workspace threads of athanor `athanor_id` in the suite's CYFR, the
  # first `minutes_back` minutes before now and each next one a minute
  # older, so the list reads them in this order: each a title, or
  # `{title, canvas}` with the canvas its row names. Archived when
  # `archived: true`.
  defp workspaces!(athanor_id, threads, minutes_back, opts \\ []) do
    now = DateTime.utc_now()

    rows =
      for {thread, i} <- Enum.with_index(threads) do
        {title, canvas} =
          case thread do
            {title, canvas} -> {title, canvas}
            title -> {title, nil}
          end

        at = DateTime.add(now, -(minutes_back + i) * 60, :second)
        thread_row(athanor_id, title, at, Keyword.put(opts, :canvas, canvas))
      end

    insert!(Instances.a(), rows)
  end

  # Aqua names `canvas` for workspace thread `thread_id` from its turn in
  # the daily thread, as `workspace.canvas` writes it; once it commits,
  # the person's list announces the thread.
  defp named!(actor, user, thread_id, canvas) do
    {:ok, daily} = Arca.ThreadStorage.daily(actor, Date.utc_today())

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: user.user_id, sent_by: "person", content: "draw it as a tracker"},
        turn: %{agent: "aqua", requested_by: user.user_id, origin: :interactive}
      })

    {:ok, _} =
      Arca.ThreadStorage.name_workspace(actor, turn.id, thread_id, %{
        fence: turn.fence,
        canvas: canvas
      })
  end

  # A workspace thread Aqua opened for the person's ask.
  defp asked!(actor, title) do
    {:ok, daily} = Arca.ThreadStorage.daily(actor, Date.utc_today())

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: title,
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          content: title,
          payload: %{"ask" => title}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: title, payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    workspace
  end

  # A card Aqua writes in `thread`, under a turn that then ends, and a
  # post of Aqua's naming it with `files`, each `{name, type}` stored as
  # `s-<name>`. Answers the post's id.
  defp filed!(actor, thread, files) do
    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "file it"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, [%{id: card}]} =
      Arca.Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Files"}]})

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    attachments =
      for {name, type} <- files do
        %{"filename" => name, "stored_name" => "s-" <> name, "media_type" => type, "size" => 1}
      end

    {:ok, %{message: post}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          content: "the files",
          card_id: card,
          payload: %{"attachments" => attachments}
        }
      })

    post.id
  end

  # ---- the shell --------------------------------------------------------------

  # The person's shell, once it has read the layout and its threads and
  # decided the daily thread's canvas, which has loaded.
  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)

    settle!(view, fn ->
      %{arrangement: arrangement, showing: showing} = assigns(view)
      arrangement != nil and showing != :pending
    end)

    ready!(view)
  end

  # What the shell does follows messages it handles in turn: render until
  # `check` holds, for a bounded time.
  defp settle!(view, check),
    do: wait_until(fn -> render(view) && check.() end, 5_000, "the shell to settle")

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns
  defp frames(view), do: assigns(view).frames
  defp flash(view), do: Phoenix.Flash.get(assigns(view).flash, :error)
  defp shown(view), do: Frames.visible_canvas(frames(view))
  defp canvas(view, subject), do: Frames.get(frames(view), {:canvas, subject})
  defp app(view, subject, name), do: Frames.get(frames(view), {:app, subject, "t:local.#{name}"})
  defp fallback(view, subject), do: get_in(assigns(view).fallbacks, [subject, :fallback])

  # The threads the shell holds, in its order, by subject.
  defp subjects(view), do: Enum.map(assigns(view).arrangement, & &1.id)

  # The workspace threads of the list the keys and the swipe walk.
  defp listed(view), do: Enum.map(assigns(view).threads, & &1.id)

  # The thread the person picked, which the shell holds apart from the
  # canvas it draws (`shown/1`).
  defp picked(view), do: assigns(view).shown

  # The canvas each thread's frame runs, by subject.
  defp running(view) do
    for %{key: {:canvas, subject}, reference: %{name: name}} <- Frames.list(frames(view)),
        into: %{},
        do: {subject, name}
  end

  # What a frame stands as: the same frame and credential, in the same
  # state and place.
  defp standing(nil), do: nil

  defp standing(frame),
    do: Map.take(frame, [:id, :credential_id, :reference, :state, :visible, :placement])

  # The threads the shell holds, in its order, each by subject and title.
  defp titled(view), do: Enum.map(assigns(view).arrangement, &{&1.id, &1.title})

  # The canvas shown reports `ready`, as its page does once it loads, so
  # no ready deadline falls it back while the test runs.
  defp ready!(view) do
    case canvas(view, shown(view)) do
      %{state: :live, id: id} -> canvas_verb!(view, id, :ready)
      _none -> :ok
    end

    view
  end

  # Thread `subject` named, as the switcher names it, and its canvas loaded.
  defp show!(view, subject) do
    render_hook(view, "switch_canvas", %{"canvas" => subject})
    ready!(view)
  end

  defp canvas_verb!(view, frame_id, verb, args \\ %{}),
    do:
      render_hook(view, "frame_verb", %{
        "frame" => frame_id,
        "message" => Prima.TinctureWire.shell_message(verb, frame_id, with_call(verb, args))
      })

  # An open carries the call number its answer comes back under.
  defp with_call(:open, args),
    do: Map.put_new(args, "call", System.unique_integer([:positive, :monotonic]))

  defp with_call(_verb, args), do: args

  # The thread a canvas frame's handshake hands it.
  defp handshake!(view, frame) do
    render_hook(view, "frame_handshake", %{"frame" => frame.id})
    assert_reply(view, %{"canvas" => %{"thread" => thread}})
    thread
  end

  # The frame's binding as its credential's row answers it, under the
  # shell's own context.
  defp binding(view, %{credential_id: id}),
    do: TinctureAuth.frame_binding(assigns(view).context, id)

  defp credential(%{id: frame_id}),
    do: Arca.Repo.one(from(f in Arca.Schemas.FrameCredential, where: f.frame_id == ^frame_id))

  # Every frame credential whose row names thread `thread`.
  defp credentials_of(thread),
    do: Arca.Repo.all(from(f in Arca.Schemas.FrameCredential, where: f.thread == ^thread))

  # Where workspace thread `thread`'s arrangement, as stored, places
  # `name` on the desk, read through the layout tool as the person.
  defp stored_geometry(person, thread, name) do
    {:ok, %{arrangement: placed}} =
      Compendium.Providers.Layout.handle("layout", person, %{
        "action" => "get",
        "thread" => thread,
        "posture" => "desk"
      })

    placed |> Enum.find(&(&1["tincture"] == "t:local.#{name}")) |> Map.fetch!("geometry")
  end

  # Another screen of the person writes workspace thread `thread`'s
  # arrangement again, as it stands, each time the shell is admitted to
  # write an arrangement and before its write reaches the store: every
  # write of `thread` the shell makes meets a newer revision.
  defp rearranging!(view, person, thread) do
    pid = view.pid
    handler = "shell-thread-canvas-rearranging-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _event, _measurements, meta, _config ->
          if self() == pid and meta[:tool] == "layout" and meta[:action] == "arrange" do
            # The view's process is not bound to a CYFR outside its calls.
            Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
              {:ok, %{document: document, revision: revision}} =
                Compendium.Providers.Layout.handle("layout", person, %{
                  "action" => "get",
                  "thread" => thread
                })

              {:ok, _} =
                Compendium.Providers.Layout.handle("layout", person, %{
                  "action" => "arrange",
                  "thread" => thread,
                  "arrangement" => document,
                  "revision" => revision
                })
            end)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # ===========================================================================

  # A card titled `title` Aqua writes in thread `thread_id`, under a turn
  # of its own that then ends.
  defp card!(actor, thread_id, title) do
    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread_id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "note it"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, [_card]} =
      Arca.Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => title}]})

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    :ok
  end

  defp trial(view, subject), do: Frames.get(frames(view), {:validation, subject})

  # The canvas frame's handshake answer, its bearer and its block.
  defp handshake_reply!(view, frame) do
    render_hook(view, "frame_handshake", %{"frame" => frame.id})
    assert_reply(view, %{"credential" => _bearer, "canvas" => _block} = reply)
    reply
  end

  # What subscription `sub` on `socket` is told until a card titled
  # `title` is among it, each message as its JSON text.
  defp told_until!(socket, sub, title, told \\ []) do
    assert_receive {:socket, ^socket, %{"sub" => ^sub} = message}, 10_000
    told = [Jason.encode!(message) | told]

    if Enum.any?(told, &(&1 =~ ~s("title":"#{title}"))),
      do: told,
      else: told_until!(socket, sub, title, told)
  end

  # The canvas's grant prompts, each by the pinned reference it asks for.
  defp asked(view),
    do:
      for(
        {id, {{:activation, subject}, pinned}} <- assigns(view).grant_prompts,
        do: {id, subject, pinned}
      )

  defp confirm!(view) do
    view
    |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
    |> render_click()

    wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")
  end

  defp dismiss!(view) do
    view
    |> element(~s(#system-layer-desktop-dialog button[phx-click="dismiss"]))
    |> render_click()
  end

  defp notice(view, offer),
    do: element(view, ~s(#system-layer-desktop-notice button[phx-value-offer="#{offer}"]))

  # The person holds a grant of `ref`.
  defp granted?(actor, ref), do: match?({:ok, [_ | _]}, Arca.ConsentStorage.profiles(actor, ref))

  describe "the threads a person moves between" do
    test "are the daily thread and every workspace thread not archived, none left out past the store's 200: the swipe reaches the oldest, and the oldest is shown when named",
         %{conn: conn, athanor: athanor, person: person} do
      # Canvases nobody installed: a thread shown opens no frame.
      edit!(person, %{"daily" => "t:local.no-daily", "workspace" => "t:local.no-canvas"})
      listed = workspaces!(athanor.id, Enum.map(1..201, &"Work #{&1}"), 1)
      _shelved = workspaces!(athanor.id, ["Shelved"], 300, archived: true)
      _theirs = workspaces!(Sanctum.TestContext.athanor!().id, ["Theirs"], 0)
      oldest = List.last(listed)

      view = shell!(conn)
      expected = ["daily" | Enum.map(listed, & &1.id)]

      assert length(expected) == 202
      assert subjects(view) == expected
      assert shown(view) == "daily"

      for _thread <- listed, do: render_hook(view, "switch_canvas", %{"direction" => "next"})

      assert shown(view) == oldest.id

      # Nothing wraps, at either end.
      render_hook(view, "switch_canvas", %{"direction" => "next"})
      assert shown(view) == oldest.id
      show!(view, "daily")
      render_hook(view, "switch_canvas", %{"direction" => "previous"})
      assert shown(view) == "daily"

      show!(view, oldest.id)
      assert shown(view) == oldest.id
    end

    test "a named thread of another athanor's or no thread is not shown; an archived one of the person's own, or one archived since the list was read, is shown beside the list",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [open, later] = workspaces!(athanor.id, ["Open", "Archived later"], 1)
      [shelved] = workspaces!(athanor.id, ["Shelved"], 10, archived: true)
      [theirs] = workspaces!(Sanctum.TestContext.athanor!().id, ["Theirs"], 0)

      view = shell!(conn)
      show!(view, open.id)
      assert shown(view) == open.id

      for id <- [theirs.id, "thread_none"] do
        show!(view, id)

        assert shown(view) == open.id
        refute id in subjects(view)
        refute Enum.any?(Frames.list(frames(view)), &(Frames.canvas_of(&1.key) == id))
      end

      show!(view, shelved.id)
      assert shown(view) == shelved.id
      refute shelved.id in listed(view)

      # Archived with no announcement reaching the shell, which still
      # lists it: named, it is looked up, leaves the list and is shown.
      assert later.id in listed(view)

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^later.id),
          set: [archived_at: DateTime.utc_now()]
        )

      show!(view, later.id)

      assert shown(view) == later.id
      refute later.id in listed(view)
    end

    test "a thread a swipe reaches is looked up as a named one is: one archived since the list was read is not shown and has no frame",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [open, later] = workspaces!(athanor.id, ["Open", "Archived later"], 1)

      view = shell!(conn)
      show!(view, open.id)
      assert subjects(view) == ["daily", open.id, later.id]

      # Archived with no announcement reaching the shell, which still
      # lists it next.
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^later.id),
          set: [archived_at: DateTime.utc_now()]
        )

      render_hook(view, "switch_canvas", %{"direction" => "next"})

      assert shown(view) == open.id
      refute later.id in subjects(view)
      assert canvas(view, later.id) == nil
      assert credentials_of(later.id) == []
    end

    test "are in the store's order after a thread's activity is announced, as a shell opened then draws them",
         %{conn: conn, athanor: athanor, person: person, user: user, actor: actor} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [first, second] = workspaces!(athanor.id, ["First", "Second"], 1)

      view = shell!(conn)
      assert subjects(view) == ["daily", first.id, second.id]

      second_id = second.id
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.threads(actor, user.user_id))

      # A message lands in the second thread, and the thread is announced
      # to the person's list as it reads now.
      {:ok, _} =
        Arca.TurnStorage.accept_message(actor, second.id, %{
          message: %{author: "aqua", sent_by: "aqua", content: "done"}
        })

      :ok = Cyfr.Providers.Threads.changed(actor, second.id)

      assert_receive %Cyfr.Bus.ThreadListed{kind: :workspace, id: ^second_id}, 5_000
      settle!(view, fn -> subjects(view) == ["daily", second.id, first.id] end)

      render_hook(view, "switch_canvas", %{"direction" => "next"})
      assert shown(view) == second.id

      assert subjects(shell!(conn)) == subjects(view)
    end
  end

  describe "an archived thread picked" do
    test "is shown and stays shown through a read of the list, and the keys walk the list without it",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [first, last] = workspaces!(athanor.id, ["First", "Last"], 1)
      [shelved] = workspaces!(athanor.id, ["Shelved"], 10, archived: true)

      view = shell!(conn)
      show!(view, shelved.id)
      assert shown(view) == shelved.id
      assert listed(view) == [first.id, last.id]

      # The list read again, on an announcement: the thread stays shown.
      send(view.pid, %Cyfr.Bus.ThreadListed{athanor_id: athanor.id, kind: :workspace})
      settle!(view, fn -> listed(view) == [first.id, last.id] end)
      assert shown(view) == shelved.id

      # No direction moves from it, and from the daily thread the keys walk
      # the list, past its end to nothing.
      render_hook(view, "switch_canvas", %{"direction" => "previous"})
      assert shown(view) == shelved.id
      show!(view, "daily")

      for expected <- [first.id, last.id, last.id] do
        render_hook(view, "switch_canvas", %{"direction" => "next"})
        assert shown(view) == expected
      end
    end
  end

  describe "a shared thread picked" do
    # A shared thread `owner` made, which the person sits in too.
    defp seated!(owner, person, title) do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, thread} = Sanctum.SharedThreads.create(instance, owner.user_id, title)

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, owner.user_id, thread.id, user_id: person.user_id)

      thread
    end

    test "draws the daily thread's canvas, and no direction moves from it",
         %{conn: conn, ctx: ctx, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      team = seated!(test_user(), person, "Team")

      view = shell!(conn)
      daily = canvas(view, "daily").id
      show!(view, team.id)

      assert picked(view) == team.id
      assert shown(view) == "daily"
      assert %{id: ^daily, state: :live, visible: true} = canvas(view, "daily")
      refute team.id in subjects(view)
      refute canvas(view, team.id)

      for direction <- ["next", "previous"] do
        render_hook(view, "switch_canvas", %{"direction" => direction})
        assert picked(view) == team.id
      end
    end

    test "removed from it with the panel closed: the screen shows the thread before, previous " <>
           "no longer names it and the address follows; with no thread before standing, Daily",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [open] = workspaces!(athanor.id, ["Open"], 1)
      owner = test_user()
      instance = Arca.Test.SuiteBoot.instance()
      [team, gone] = for title <- ["Team", "Gone"], do: seated!(owner, person, title)
      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      here = PrismWeb.DesktopLive.thread_path(route, open.id)
      today = PrismWeb.DesktopLive.thread_path(route, "daily")

      view = shell!(conn)
      show!(view, open.id)
      show!(view, team.id)
      assert assigns(view).previous == open.id

      :ok =
        Sanctum.SharedThreads.remove(instance, owner.user_id, team.id, user_id: person.user_id)

      settle!(view, fn -> picked(view) == open.id end)
      assert assigns(view).previous == nil
      assert shown(view) == open.id
      assert_push_event(view, "navigate", %{to: ^here, replace: true}, 5_000)

      # The thread before is one whose seat went with no word reaching the
      # shell: it does not stand, so the daily thread is shown.
      left = seated!(owner, person, "Left")
      show!(view, left.id)
      show!(view, gone.id)
      assert assigns(view).previous == left.id

      {:ok, _left} =
        Arca.SharedThreadMembers.leave(Prima.Actor.system(instance), left.id, person.user_id)

      :ok =
        Sanctum.SharedThreads.remove(instance, owner.user_id, gone.id, user_id: person.user_id)

      settle!(view, fn -> picked(view) == "daily" end)
      assert assigns(view).previous == nil
      assert_push_event(view, "navigate", %{to: ^today, replace: true}, 5_000)
    end

    test "closed while picked, with the panel told: the screen shows the thread before and the " <>
           "panel turns to it; a shared previous closed is forgotten",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [open] = workspaces!(athanor.id, ["Open"], 1)
      instance = Arca.Test.SuiteBoot.instance()
      [team, other] = for title <- ["Team", "Other"], do: seated!(test_user(), person, title)

      view = shell!(conn)
      render(find_live_child(view, "aqua-panel"))
      # This test's process stands in for Aqua's panel.
      send(view.pid, {:aqua_panel, self()})
      show!(view, open.id)
      show!(view, team.id)
      assert_receive {:shown, id} when id == team.id

      {:ok, _closed} = Sanctum.SharedThreads.archive(instance, person.user_id, team.id)

      settle!(view, fn -> picked(view) == open.id end)
      assert assigns(view).previous == nil
      open_id = open.id
      assert_receive {:shown, ^open_id}, 5_000

      # A shared thread left behind as `previous`, closed: forgotten, the
      # screen where it is.
      show!(view, other.id)
      show!(view, "daily")
      assert assigns(view).previous == other.id
      {:ok, _closed} = Sanctum.SharedThreads.archive(instance, person.user_id, other.id)
      settle!(view, fn -> assigns(view).previous == nil end)
      assert picked(view) == "daily"
    end
  end

  describe "a thread's frame" do
    test "showing a workspace thread opens one frame whose credential's row names it and freezes the one left; the daily thread's row names daily",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)

      view = shell!(conn)

      assert %{state: :live, visible: true} = daily = canvas(view, "daily")
      assert {:ok, %{thread: "daily", reference: %{name: "board"}}} = binding(view, daily)
      assert handshake!(view, daily) == %{"kind" => "daily", "id" => "daily", "title" => "Today"}

      show!(view, moon.id)

      assert %{state: :live, visible: true} = frame = canvas(view, moon.id)
      assert [%{frame_id: frame_id, state: "active"}] = credentials_of(moon.id)
      assert frame_id == frame.id
      assert {:ok, %{thread: thread, reference: %{name: "board"}}} = binding(view, frame)
      assert thread == moon.id

      assert handshake!(view, frame) == %{
               "kind" => "workspace",
               "id" => moon.id,
               "title" => "Moon report"
             }

      # The daily thread's frame stands, frozen: its credential suspended,
      # still naming the daily thread.
      assert %{id: daily_id, state: :frozen, visible: false} = canvas(view, "daily")
      assert daily_id == daily.id
      assert %{state: "suspended", thread: "daily"} = credential(daily)

      show!(view, "daily")

      assert %{id: ^daily_id, state: :live, visible: true} = canvas(view, "daily")
      assert %{id: ^frame_id, state: :frozen} = canvas(view, moon.id)
      assert [%{state: "suspended"}] = credentials_of(moon.id)
    end

    test "each thread runs its own canvas, the daily thread the layout's daily and a workspace thread its row's, else the layout's workspace; a change of either replaces only the frames of the threads it names",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      for name <- ~w(sun moon board tracker dawn dusk), do: canvas!(ctx, name)
      edit!(person, %{"daily" => "t:local.sun", "workspace" => "t:local.moon"})

      [boarded, tracked, plain] =
        workspaces!(
          athanor.id,
          [{"Board", "t:local.board"}, {"Tracker", "t:local.tracker"}, "Plain"],
          1
        )

      view = shell!(conn)
      for thread <- [boarded, tracked, plain], do: show!(view, thread.id)
      show!(view, "daily")

      assert running(view) == %{
               "daily" => "sun",
               boarded.id => "board",
               tracked.id => "tracker",
               plain.id => "moon"
             }

      held = Map.new([boarded, tracked, plain], &{&1.id, standing(canvas(view, &1.id))})
      sun = canvas(view, "daily")

      # Another canvas for the daily thread, while it is shown: its frame
      # is replaced, and every workspace thread's stands.
      edit!(person, %{"daily" => "t:local.dawn"})
      settle!(view, fn -> match?(%{reference: %{name: "dawn"}}, canvas(view, "daily")) end)
      ready!(view)

      assert %{state: :live, visible: true} = dawn = canvas(view, "daily")
      assert {:ok, %{thread: "daily"}} = binding(view, dawn)
      assert credential(sun).state == "revoked"

      for {subject, frame} <- held, do: assert(standing(canvas(view, subject)) == frame)

      # Another default for workspace threads, while the thread that names
      # none is shown: its frame is replaced; the threads that name their
      # own, and the daily thread, keep theirs.
      show!(view, plain.id)
      dawn = standing(canvas(view, "daily"))
      edit!(person, %{"workspace" => "t:local.dusk"})
      settle!(view, fn -> match?(%{reference: %{name: "dusk"}}, canvas(view, plain.id)) end)
      ready!(view)

      assert running(view) == %{
               "daily" => "dawn",
               boarded.id => "board",
               tracked.id => "tracker",
               plain.id => "dusk"
             }

      assert %{state: :live, visible: true} = dusk = canvas(view, plain.id)
      assert {:ok, %{thread: thread}} = binding(view, dusk)
      assert thread == plain.id
      assert credential(held[plain.id]).state == "revoked"
      assert standing(canvas(view, "daily")) == dawn

      for thread <- [boarded, tracked],
          do: assert(standing(canvas(view, thread.id)) == held[thread.id])
    end

    test "a canvas named for a workspace thread reaches the screen: its frame is let go and its fallback ended, the canvas named opens bound to that thread, its apps stay where they were and every other thread's frame stands",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor, person: person, actor: actor} do
      seeded!(ctx)
      canvas!(ctx, "board")
      canvas!(ctx, "tracker")
      app!(ctx, "notes")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon, sun] = workspaces!(athanor.id, ["Moon report", "Sun report"], 1)
      arranged!(person, moon.id, ["notes"])

      view = shell!(conn)
      show!(view, sun.id)
      show!(view, moon.id)
      assert %{state: :live, visible: true} = notes = app(view, moon.id, "notes")

      # The thread's canvas died: the shipped canvas stands on that thread.
      render_hook(view, "frame_gone", %{"frame" => canvas(view, moon.id).id})
      assert %{reason: :gone} = fallback(view, moon.id)
      assert %{reference: %{name: "canvas"}} = shipped = canvas(view, moon.id)
      others = Map.new(["daily", sun.id], &{&1, standing(canvas(view, &1))})

      named!(actor, user, moon.id, "t:local.tracker")

      settle!(view, fn -> match?(%{reference: %{name: "tracker"}}, canvas(view, moon.id)) end)
      ready!(view)

      assert fallback(view, moon.id) == nil
      assert credential(shipped).state == "revoked"
      assert %{state: :live, visible: true} = tracker = canvas(view, moon.id)
      assert {:ok, %{thread: thread, reference: %{name: "tracker"}}} = binding(view, tracker)
      assert thread == moon.id
      assert standing(app(view, moon.id, "notes")) == standing(notes)
      for {subject, frame} <- others, do: assert(standing(canvas(view, subject)) == frame)
      refute has_element?(view, "#system-layer-desktop-notice")
    end

    test "a press on the thread shown whose canvas changed since it was drawn shows the new canvas at once, bound to that thread",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      canvas!(ctx, "tracker")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)

      view = shell!(conn)
      show!(view, moon.id)
      assert %{state: :live, reference: %{name: "board"}} = board = canvas(view, moon.id)

      # Its row names another canvas, with no announcement reaching the
      # shell.
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^moon.id),
          set: [canvas: "t:local.tracker"]
        )

      render_hook(view, "switch_canvas", %{"canvas" => moon.id})

      assert credential(board).state == "revoked"

      assert %{state: :live, visible: true, reference: %{name: "tracker"}} =
               tracker = canvas(view, moon.id)

      assert {:ok, %{thread: thread, reference: %{name: "tracker"}}} = binding(view, tracker)
      assert thread == moon.id
    end
  end

  describe "a thread's apps" do
    test "a tile placed on a thread's canvas is there after a reload and on a second shell of the person, and absent on another thread; archiving the thread ends its frames",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person, actor: actor} do
      canvas!(ctx, "board")
      app!(ctx, "notes")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon, sun] = workspaces!(athanor.id, ["Moon report", "Sun report"], 1)

      first = shell!(conn)
      second = shell!(conn)
      show!(second, moon.id)
      show!(first, moon.id)

      canvas_verb!(first, canvas(first, moon.id).id, :open, %{"ref" => "t:local.notes"})
      opened = app(first, moon.id, "notes")

      render_hook(first, "frame_tile", %{"frame" => opened.id, "side" => "right", "share" => 2500})

      wait_until(
        fn ->
          match?(
            {:ok,
             %{
               arrangement: %{
                 postures: %{
                   "desk" => %{
                     apps: [%{tincture: "t:local.notes", placement: :tile, side: :right}]
                   }
                 }
               }
             }},
            Arca.ThreadArrangements.get(actor, moon.id)
          )
        end,
        5_000,
        "the thread's arrangement to be written"
      )

      # The second shell, showing the thread, reads its arrangement again.
      settle!(second, fn ->
        match?(%{placement: {:tile, :right, 2500}}, app(second, moon.id, "notes"))
      end)

      assert %{state: :live, visible: true} = app(second, moon.id, "notes")

      # A reload opens it where it was placed.
      GenServer.stop(first.pid, :normal)
      again = shell!(conn)
      show!(again, moon.id)

      assert %{state: :live, visible: true, placement: {:tile, :right, 2500}} =
               app(again, moon.id, "notes")

      # Another thread places nothing.
      show!(again, sun.id)
      sun_id = sun.id
      refute Enum.any?(Frames.list(frames(again)), &match?(%{key: {:app, ^sun_id, _}}, &1))
      assert %{visible: false} = app(again, moon.id, "notes")

      held =
        for view <- [second, again],
            frame <- Frames.list(frames(view)),
            Frames.canvas_of(frame.key) == moon.id,
            do: frame

      assert length(held) == 4

      {:ok, _} = Arca.ThreadStorage.archive(actor, moon.id)

      for view <- [second, again] do
        settle!(view, fn ->
          not Enum.any?(Frames.list(frames(view)), &(Frames.canvas_of(&1.key) == moon.id))
        end)

        refute moon.id in subjects(view)
      end

      assert shown(second) == "daily"
      assert shown(again) == sun.id
      for frame <- held, do: assert(credential(frame).state == "revoked")
    end

    test "a write given up lets go of its own thread's gestures alone: another thread's gesture waiting behind it is written",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      app!(ctx, "notes")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [busy, calm] = workspaces!(athanor.id, ["Busy", "Calm"], 1)
      arranged!(person, busy.id, ["notes"])
      arranged!(person, calm.id, ["notes"])
      saved = stored_geometry(person, busy.id, "notes")
      moved = %{"x" => 500, "y" => 600, "w" => 4000, "h" => 5000}

      view = shell!(conn)

      # The other screen is at work before the first gesture, so a write
      # the shell's timer starts at any moment meets it and the case ends
      # the same: when the timer fires between the two gestures, busy's
      # gesture is given up alone and calm's is written by the write sent
      # below, which proves nothing of a gesture waiting behind it; only a
      # write with both waiting proves that.
      rearranging!(view, person, busy.id)

      for thread <- [busy, calm] do
        show!(view, thread.id)
        frame = app(view, thread.id, "notes")
        render_hook(view, "frame_move", %{"frame" => frame.id, "geometry" => moved})
      end

      send(view.pid, :write_layout)

      assert render(view) =~ "Your arrangement could not be saved"
      assert assigns(view).pending == []
      assert stored_geometry(person, calm.id, "notes") == moved
      assert stored_geometry(person, busy.id, "notes") == saved

      assert %{postures: %{"desk" => %{apps: [%{geometry: %{x: 1000, y: 1000}}]}}} =
               assigns(view).arrangements[busy.id].arrangement
    end
  end

  describe "a workspace thread's address" do
    test "is its canvas: the page mounts with nothing over the canvas, and the thread the page's hook hands the shell from it is shown, bound to that thread; one of no thread of the person's is not",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)
      [theirs] = workspaces!(Sanctum.TestContext.athanor!().id, ["Theirs"], 0)
      route = Sanctum.Tenancy.Athanors.route_slug(athanor)

      for id <- [moon.id, theirs.id] do
        {:ok, page, html} = live(conn, PrismWeb.DesktopLive.thread_path(route, id))
        assert page.module == PrismWeb.DesktopLive
        refute html =~ ~s(id="settings-overlay")
      end

      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => moon.id})
      ready!(view)

      assert shown(view) == moon.id

      assert %{state: :live, visible: true, reference: %{name: "board"}} =
               frame = canvas(view, moon.id)

      assert %{"kind" => "workspace", "id" => id} = handshake!(view, frame)
      assert id == moon.id

      render_hook(view, "switch_canvas", %{"canvas" => theirs.id})
      assert shown(view) == moon.id
      refute theirs.id in subjects(view)
    end

    test "naming one the lookup refuses (no thread, deleted, another athanor's) moves nothing: the person is told so, and the address follows the thread shown",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [open, gone] = workspaces!(athanor.id, ["Open", "Gone"], 1)
      [theirs] = workspaces!(Sanctum.TestContext.athanor!().id, ["Theirs"], 0)
      {:ok, _} = Aqua.Tape.delete_thread(person, gone.id)
      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      today = PrismWeb.DesktopLive.thread_path(route, "daily")
      here = PrismWeb.DesktopLive.thread_path(route, open.id)

      # A cold open of the address: today's canvas is shown, under its own
      # address.
      view = shell!(conn)
      show!(view, "thread_none")
      assert shown(view) == "daily"
      assert flash(view) == "This workspace thread is not here."
      assert_push_event(view, "navigate", %{to: ^today, replace: true})

      # With a workspace thread shown, it stays, under its address.
      show!(view, open.id)

      for id <- [theirs.id, gone.id, "thread_none"] do
        render_hook(view, "lv:clear-flash", %{"key" => "error"})
        show!(view, id)

        assert shown(view) == open.id
        assert flash(view) == "This workspace thread is not here."
        assert_push_event(view, "navigate", %{to: ^here, replace: true})
      end

      refute render(view) =~ "Theirs"
    end

    test "the one shown, deleted, leaves the shell: today's canvas is shown and the address follows it",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [open] = workspaces!(athanor.id, ["Open"], 1)

      today =
        PrismWeb.DesktopLive.thread_path(Sanctum.Tenancy.Athanors.route_slug(athanor), "daily")

      view = shell!(conn)
      show!(view, open.id)
      assert shown(view) == open.id

      {:ok, _} = Aqua.Tape.delete_thread(person, open.id)

      assert_push_event(view, "navigate", %{to: ^today, replace: true}, 5_000)
      assert shown(view) == "daily"
      refute open.id in subjects(view)
    end

    test "an archived thread shown, which the shell holds beside its list, deleted, leaves the " <>
           "shell: today's canvas is shown and the address follows it",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [shelved] = workspaces!(athanor.id, ["Shelved"], 1, archived: true)

      today =
        PrismWeb.DesktopLive.thread_path(Sanctum.Tenancy.Athanors.route_slug(athanor), "daily")

      view = shell!(conn)
      show!(view, shelved.id)
      assert shown(view) == shelved.id
      refute shelved.id in listed(view)

      {:ok, _} = Aqua.Tape.delete_thread(person, shelved.id)

      assert_push_event(view, "navigate", %{to: ^today, replace: true}, 5_000)
      assert shown(view) == "daily"
      refute shelved.id in subjects(view)
    end
  end

  describe "a thread Aqua's turn shows" do
    # Aqua's panel on the screen `view`, ready, and the pane it holds.
    defp panel(view) do
      wait_until(
        fn ->
          case find_live_child(view, "aqua-panel") do
            nil -> false
            panel -> :sys.get_state(panel.pid).socket.assigns.phase == :ready
          end
        end,
        5_000,
        "Aqua's panel to be ready"
      )

      find_live_child(view, "aqua-panel")
    end

    defp pane(view), do: find_live_child(panel(view), "aqua-panel-pane")

    defp pane_thread(view),
      do: pane(view) && :sys.get_state(pane(view).pid).socket.assigns.thread

    # The panel opened on the screen, as a canvas's `aqua` setting with no
    # ref opens it.
    defp aqua!(view) do
      send(panel(view).pid, {:open, :aqua, nil})
      followed!(view)
    end

    # The panel follows the screen: its pane is on the thread shown, a
    # daily thread on the daily thread's canvas.
    defp followed!(view) do
      wait_until(
        fn ->
          render(view)
          render(panel(view))

          case {shown(view), pane_thread(view)} do
            {_shown, nil} -> false
            {"daily", %{kind: kind}} -> kind == "daily"
            {shown, %{id: id}} -> id == shown
          end
        end,
        5_000,
        "the panel to follow the screen"
      )

      view
    end

    # Aqua's turn on the thread the pane of `view` shows names `subject`,
    # announced there for the person as the loop announces it.
    defp aqua_asks!(view, person, subject) do
      Aqua.Tape.announce(person, pane_thread(view).id, :intents, %{
        intents: [%{kind: "thread_show", thread: subject}],
        user_id: person.user_id
      })
    end

    # What was announced, handled down the chain: the pane, the panel, the
    # screen, and the panel again.
    defp heard!(view) do
      render(pane(view))
      render(panel(view))
      render(view)
      followed!(view)
    end

    test "a workspace thread the lookup admits is shown, the oldest of 201 among them, and an " <>
           "archived one of the person's own; another athanor's and an id that names none " <>
           "leave the screen as it is",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      listed = workspaces!(athanor.id, Enum.map(1..201, &"Work #{&1}"), 1)
      [shelved] = workspaces!(athanor.id, ["Shelved"], 300, archived: true)
      [theirs] = workspaces!(Sanctum.TestContext.athanor!().id, ["Theirs"], 0)
      oldest = List.last(listed)

      view = conn |> shell!() |> aqua!()
      assert shown(view) == "daily"

      aqua_asks!(view, person, oldest.id)
      heard!(view)
      assert shown(view) == oldest.id

      to =
        PrismWeb.DesktopLive.thread_path(Sanctum.Tenancy.Athanors.route_slug(athanor), oldest.id)

      assert_push_event(view, "navigate", %{to: ^to, replace: true})

      for id <- [theirs.id, Prima.UUID7.generate_id("thread")] do
        aqua_asks!(view, person, id)
        heard!(view)
        assert shown(view) == oldest.id
      end

      aqua_asks!(view, person, shelved.id)
      heard!(view)
      assert shown(view) == shelved.id
    end

    # The form Aqua filled for a reagent's schedule (`Aqua.Loop`), which
    # the loop marks `open`; a page Aqua merely points at stays a link.
    test "a page the turn marks open opens over the canvas, its link kept; one it points at " <>
           "stays a link",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      view = conn |> shell!() |> aqua!()
      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      form = "/schedules?new=&name=supplier-check&reference=r%3Alocal.http"
      to = PrismWeb.Nav.href(form, route)

      for intent <- [
            %{kind: "navigate", to: "/schedules"},
            %{kind: "navigate", to: form, open: true}
          ] do
        Aqua.Tape.announce(person, pane_thread(view).id, :intents, %{
          intents: [intent],
          user_id: person.user_id
        })

        heard!(view)
      end

      assert_push_event(view, "navigate", %{to: ^to})
      plain = PrismWeb.Nav.href("/schedules", route)
      refute_push_event(view, "navigate", %{to: ^plain})

      links = :sys.get_state(pane(view).pid).socket.assigns.links
      assert links == [to, plain]
    end

    test "is kept nowhere: one asked with no screen open is not shown by a screen opened " <>
           "later, a screen opened after one moved shows the daily thread, and the layout is " <>
           "as it was",
         %{conn: conn, athanor: athanor, person: person, actor: actor} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)
      {:ok, before} = Compendium.Providers.Layout.read(person)
      {:ok, today} = Arca.ThreadStorage.daily(actor, Aqua.today(person))

      Aqua.Tape.announce(person, today.id, :intents, %{
        intents: [%{kind: "thread_show", thread: moon.id}],
        user_id: person.user_id
      })

      view = conn |> shell!() |> aqua!()
      assert shown(view) == "daily"

      aqua_asks!(view, person, moon.id)
      heard!(view)
      assert shown(view) == moon.id

      reloaded = shell!(conn)
      assert shown(reloaded) == "daily"

      assert {:ok, %{document: document, revision: revision}} =
               Compendium.Providers.Layout.read(person)

      assert {document, revision} == {before.document, before.revision}
    end

    test "previous: a screen opened at a workspace thread's address came from no other thread, " <>
           "and stays",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)

      # The page's hook hands the shell the address it opened at.
      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => moon.id, "first" => true})
      aqua!(view)
      assert shown(view) == moon.id

      aqua_asks!(view, person, "previous")
      heard!(view)
      assert shown(view) == moon.id
    end

    test "previous: a navigation from the daily thread to a workspace thread's address, its " <>
           "move and its page's join each naming it, goes back to the daily thread",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)

      view = conn |> shell!() |> aqua!()
      render_hook(view, "switch_canvas", %{"canvas" => moon.id})
      render_hook(view, "switch_canvas", %{"canvas" => moon.id})
      followed!(view)
      assert shown(view) == moon.id

      aqua_asks!(view, person, "previous")
      heard!(view)
      assert shown(view) == "daily"
    end

    test "previous: a shell that joins again at a workspace thread's address came from no " <>
           "other thread, whichever of its beginning and its page's join it hears first",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)
      begun = %{"canvas" => moon.id, "first" => true}
      joined = %{"canvas" => moon.id}

      for heard <- [[begun, joined], [joined, begun]] do
        view = shell!(conn)
        for params <- heard, do: render_hook(view, "switch_canvas", params)
        aqua!(view)
        assert shown(view) == moon.id

        aqua_asks!(view, person, "previous")
        heard!(view)
        assert shown(view) == moon.id
      end
    end

    test "previous is each screen's own: two screens that came to one thread from different " <>
           "threads go back each to its own; one that showed no other stays; one archived " <>
           "since is shown",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [a, b] = workspaces!(athanor.id, ["A", "B"], 1)

      # A screen that showed no other thread stays.
      fresh = conn |> shell!() |> aqua!()
      aqua_asks!(fresh, person, "previous")
      heard!(fresh)
      assert shown(fresh) == "daily"

      first = conn |> shell!() |> aqua!()
      show!(first, a.id)
      followed!(first)

      second = conn |> shell!() |> aqua!()
      show!(second, b.id)
      show!(second, a.id)
      followed!(second)

      # One ask on thread A reaches both screens' panes.
      aqua_asks!(first, person, "previous")
      heard!(first)
      heard!(second)
      assert shown(first) == "daily"
      assert shown(second) == b.id

      # The second's previous is A now; archived since, it is shown all
      # the same, held beside the list.
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^a.id),
          set: [archived_at: DateTime.utc_now()]
        )

      aqua_asks!(second, person, "previous")
      heard!(second)
      assert shown(second) == a.id
      refute a.id in listed(second)
    end
  end

  describe "Aqua's browser view" do
    test "opens in a window on a workspace thread's canvas alone, keeps the place the person moves it to, and mints no frame credential",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [moon] = workspaces!(athanor.id, ["Moon report"], 1)
      window = ~s([data-canvas-frame="browser"][data-canvas-place="window"])

      view = shell!(conn)
      refute has_element?(view, window)
      refute find_live_child(view, "shell-browser-" <> moon.id)
      held_before = for frame <- Frames.list(frames(view)), do: frame.id

      show!(view, moon.id)
      assert has_element?(view, window)
      assert find_live_child(view, "shell-browser-" <> moon.id)

      # Each credential on the thread is a frame's the move added to
      # this shell: the browser view is no frame.
      held = for frame <- Frames.list(frames(view)), do: frame.id
      refute Enum.any?(Frames.list(frames(view)), &match?({:app, _, "browser"}, &1.key))
      minted = for row <- credentials_of(moon.id), do: row.frame_id

      assert Enum.sort(minted) == Enum.sort(held -- held_before)

      moved = %{"x" => 700, "y" => 800, "w" => 3000, "h" => 4000}
      render_hook(view, "frame_move", %{"frame" => "browser", "geometry" => moved})
      send(view.pid, :write_layout)
      assert has_element?(view, ~s(#{window}[data-canvas-geometry="700 800 3000 4000"]))

      # The daily thread's canvas carries none.
      show!(view, "daily")
      refute has_element?(view, window)
      refute find_live_child(view, "shell-browser-" <> moon.id)

      again = shell!(conn)
      show!(again, moon.id)
      assert has_element?(again, ~s(#{window}[data-canvas-geometry="700 800 3000 4000"]))
    end
  end

  describe "a thread's files" do
    test "show from a thread's canvas opens a picture of that thread's card in the large view, and is refused for a file of another thread",
         %{conn: conn, ctx: ctx, person: person, actor: actor} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      moon = asked!(actor, "Moon report")
      sun = asked!(actor, "Sun report")
      moon_post = filed!(actor, moon, [{"moon.png", "image/png"}])
      sun_post = filed!(actor, sun, [{"sun.png", "image/png"}])

      view = shell!(conn)
      show!(view, moon.id)
      frame = canvas(view, moon.id)

      canvas_verb!(view, frame.id, :show, %{"file" => "#{moon_post}/s-moon.png"})
      assert has_element?(view, ~s(#shell-large-view img[alt="moon.png"]))

      view |> element("#shell-large-view button", "Close") |> render_click()
      refute has_element?(view, "#shell-large-view")

      dropped = Frames.dropped(frames(view))
      canvas_verb!(view, frame.id, :show, %{"file" => "#{sun_post}/s-sun.png"})

      refute has_element?(view, "#shell-large-view")
      refute_push_event(view, "download", _)
      assert Frames.dropped(frames(view)) == dropped + 1
    end
  end

  describe "a canvas not shown to the person" do
    test "a hidden canvas's open, prefs, ask, settings and show each run nothing, and under one of CYFR's pages its show opens nothing; shown, they run",
         %{conn: conn, ctx: ctx, person: person, actor: actor} do
      canvas!(ctx, "board")
      app!(ctx, "notes")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      moon = asked!(actor, "Moon report")
      moon_post = filed!(actor, moon, [{"moon.png", "image/png"}])
      file = %{"file" => "#{moon_post}/s-moon.png"}

      view = shell!(conn)
      :ok = Cyfr.Bus.subscribe_page(assigns(view).aqua_ask)
      show!(view, moon.id)
      frame = canvas(view, moon.id)

      # Under a page: its show opens nothing.
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      canvas_verb!(view, frame.id, :show, file)
      refute has_element?(view, "#shell-large-view")
      render_hook(view, "page_shown", %{"path" => "/a/@me"})

      # Hidden behind the daily thread, each on its own runs nothing.
      show!(view, "daily")
      assert %{state: :frozen} = canvas(view, moon.id)
      dropped = Frames.dropped(frames(view))
      canvas_verb!(view, frame.id, :open, %{"ref" => "t:local.notes"})
      canvas_verb!(view, frame.id, :prefs, %{"document" => %{}, "call" => 1})
      canvas_verb!(view, frame.id, :ask, %{"widget" => "runs"})
      canvas_verb!(view, frame.id, :settings, %{"page" => "schedules"})
      canvas_verb!(view, frame.id, :show, file)

      assert Frames.dropped(frames(view)) == dropped + 5
      assert app(view, moon.id, "notes") == nil
      refute_push_event(view, "navigate", _)

      refute_push_event(view, "canvas_answer", %{
        frame: _,
        verb: "prefs",
        args: %{"outcome" => "saved"}
      })

      refute_received %Cyfr.Bus.AquaAsk{}
      refute has_element?(view, "#shell-large-view")

      # Shown again, the same frame's settings and show run.
      show!(view, moon.id)
      assert %{id: id, state: :live} = canvas(view, moon.id)
      canvas_verb!(view, id, :settings, %{"page" => "schedules"})
      assert_push_event(view, "navigate", %{to: _})
      canvas_verb!(view, id, :show, file)
      assert has_element?(view, ~s(#shell-large-view img[alt="moon.png"]))
    end

    test "a frame's arrow moves nothing while one of CYFR's pages covers the canvas; the person's own arrow does",
         %{conn: conn, athanor: athanor, person: person} do
      edit!(person, %{"daily" => "t:local.no-canvas", "workspace" => "t:local.no-canvas"})
      [first] = workspaces!(athanor.id, ["First"], 1)

      view = shell!(conn)
      show!(view, first.id)
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})

      render_hook(view, "switch_canvas", %{"direction" => "previous", "from" => "frame"})
      assert shown(view) == first.id

      render_hook(view, "switch_canvas", %{"direction" => "previous"})
      assert shown(view) == "daily"
    end
  end

  describe "a failure" do
    test "stays on its thread: a workspace thread's frame that dies falls back there, bound to it with its apps kept, and every other thread keeps its canvas; one not installed shows none, its apps and chat working",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      seeded!(ctx)
      canvas!(ctx, "board")
      app!(ctx, "notes")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})

      [moon, sun, bare] =
        workspaces!(athanor.id, ["Moon report", "Sun report", {"Bare", "t:local.absent"}], 1)

      arranged!(person, moon.id, ["notes"])
      arranged!(person, bare.id, ["notes"])

      view = shell!(conn)
      show!(view, sun.id)
      show!(view, moon.id)
      notes = standing(app(view, moon.id, "notes"))
      others = Map.new(["daily", sun.id], &{&1, standing(canvas(view, &1))})
      dead = canvas(view, moon.id)

      render_hook(view, "frame_gone", %{"frame" => dead.id})

      assert Map.keys(assigns(view).fallbacks) == [moon.id]
      assert %{reason: :gone} = fallback(view, moon.id)
      assert credential(dead).state == "revoked"

      assert %{reference: %{name: "canvas"}, state: :live, visible: true} =
               shipped = canvas(view, moon.id)

      assert {:ok, %{thread: thread}} = binding(view, shipped)
      assert thread == moon.id
      assert standing(app(view, moon.id, "notes")) == notes
      for {subject, frame} <- others, do: assert(standing(canvas(view, subject)) == frame)
      assert has_element?(view, "#system-layer-desktop-notice")

      # Each other thread shows the canvas it held, with no line.
      for subject <- ["daily", sun.id] do
        show!(view, subject)

        assert %{id: id, reference: %{name: "board"}, state: :live} = canvas(view, subject)
        assert id == others[subject].id
        refute has_element?(view, "#system-layer-desktop-notice")
      end

      assert Map.keys(assigns(view).fallbacks) == [moon.id]

      # A thread whose canvas is not installed shows none, and nothing is
      # trialled: the picker is drawn, and its apps open.
      show!(view, bare.id)

      assert canvas(view, bare.id) == nil
      assert Frames.get(frames(view), {:validation, bare.id}) == nil
      assert has_element?(view, "#shell-picker")
      assert %{state: :live, visible: true} = app(view, bare.id, "notes")

      # Its chat opens: Aqua's panel, asked for the thread, shows the
      # thread here, and the page's address names it.
      show!(view, "daily")
      panel = find_live_child(view, "aqua-panel")
      render(panel)
      _ = render(view)
      render_hook(view, "shell_key", %{"key" => "threads", "ref" => bare.id})

      to =
        PrismWeb.DesktopLive.thread_path(Sanctum.Tenancy.Athanors.route_slug(athanor), bare.id)

      assert_push_event(view, "navigate", %{to: ^to, replace: true}, 2_000)
      assert shown(view) == bare.id
    end
  end

  describe "a canvas somebody else published" do
    test "draws a thread: trialled, opened bound to it with its credential's row naming it, and handed its cards",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person, actor: actor} do
      canvas!(ctx, "board")
      canvas!(ctx, "garden", publisher: "alice", working: nil, data: ["cards.changes"])
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [garden, other] = workspaces!(athanor.id, [{"Garden", "t:alice.garden"}, "Other"], 1)
      card!(actor, garden.id, "In the garden")
      card!(actor, other.id, "Elsewhere")

      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden.id})

      assert %{state: :live, reference: %{publisher: "alice", name: "garden", version: "1.0.0"}} =
               trialled = trial(view, garden.id)

      assert %{purpose: "validation", publisher: "alice", name: "garden"} = credential(trialled)
      canvas_verb!(view, trialled.id, :ready)

      assert %{working: "1.0.0", failed: nil} = versions(ctx, "alice", "garden")
      assert assigns(view).fallbacks == %{}

      assert %{state: :live, visible: true, reference: %{publisher: "alice", name: "garden"}} =
               live = canvas(view, garden.id)

      assert %{purpose: "live", publisher: "alice", name: "garden", thread: thread} =
               credential(live)

      assert thread == garden.id

      %{"credential" => bearer} = handshake_reply!(view, live)
      socket = Cyfr.Test.FrameSocket.connect({:canvas, live.id})
      Cyfr.Test.FrameSocket.subscribe(socket, 1, bearer, "cards.changes")
      told = told_until!(socket, 1, "In the garden")
      refute Enum.any?(told, &(&1 =~ "Elsewhere"))
    end

    test "two publishers, one name: each its own working version, failed trial and preferences",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      prefs = %{"prefs" => %{"canvas" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}}}
      canvas!(ctx, "garden", block: prefs)
      canvas!(ctx, "garden", version: "1.1.0", working: nil, block: prefs)
      canvas!(ctx, "garden", publisher: "alice", version: "2.0.0", block: prefs)
      edit!(person, %{"daily" => "t:local.garden", "workspace" => "t:local.garden"})
      [garden] = workspaces!(athanor.id, [{"Garden", "t:alice.garden"}], 1)

      # The person's own 1.1.0 is trialled on the daily thread, and fails.
      {view, _html} = mount_desktop(conn)
      settle!(view, fn -> match?(%{state: :live}, trial(view, "daily")) end)
      canvas_verb!(view, trial(view, "daily").id, :failed, %{"stage" => "load"})
      settle!(view, fn -> match?(%{state: :live}, canvas(view, "daily")) end)

      assert %{reference: %{publisher: "local", version: "1.0.0"}} = own = canvas(view, "daily")
      assert %{working: "1.0.0", failed: %{version: "1.1.0"}} = versions(ctx, "local", "garden")
      assert %{working: "2.0.0", failed: nil, kept: nil} = versions(ctx, "alice", "garden")

      show!(view, garden.id)

      assert %{state: :live, reference: %{publisher: "alice", version: "2.0.0"}} =
               shared = canvas(view, garden.id)

      assert trial(view, garden.id) == nil

      # One canvas's preferences written are never the other's.
      %{"canvas" => %{"prefs" => %{"revision" => 0}}} = handshake_reply!(view, shared)

      canvas_verb!(view, shared.id, :prefs, %{
        "document" => %{"widgets" => %{}, "canvas" => %{"compact" => true}},
        "call" => 1
      })

      show!(view, "daily")

      assert %{"canvas" => %{"prefs" => %{"document" => %{"canvas" => own_prefs}}}} =
               handshake_reply!(view, own)

      assert own_prefs == %{}

      {:ok, %{document: %{"canvas" => %{"compact" => true}}}} =
        Compendium.desktop_prefs(
          person,
          Prima.EntryRef.canvas_key("alice", "garden"),
          shared.desktop
        )
    end

    test "a pending grant is the pinned reference's: another publisher's or a newer version replaces its sheet",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person, actor: actor, user: user} do
      canvas!(ctx, "board")
      canvas!(ctx, "garden", publisher: "alice", working: nil, granted: false)
      canvas!(ctx, "garden", publisher: "bob", working: nil, granted: false)
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [garden] = workspaces!(athanor.id, [{"Garden", "t:alice.garden"}], 1)
      subject = garden.id

      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => subject})
      settle!(view, fn -> asked(view) != [] end)
      assert [{alice, ^subject, "t:alice.garden:1.0.0"}] = asked(view)

      named!(actor, user, subject, "t:bob.garden")
      settle!(view, fn -> match?([{_, _, "t:bob.garden:1.0.0"}], asked(view)) end)

      [{bob, ^subject, _pinned}] = asked(view)
      html = render(view)
      refute html =~ ~s(data-prompt-id="#{alice}")
      assert html =~ ~s(data-prompt-id="#{bob}")
      assert html =~ "t:bob.garden:1.0.0"
      refute html =~ "t:alice.garden"

      confirm!(view)
      assert granted?(actor, "t:bob.garden")
      refute granted?(actor, "t:alice.garden")

      # A newer version installed while the sheet for the one before is
      # open, and nothing else: the shell hears the install, decides
      # again and asks for the newer one's grant.
      canvas!(ctx, "plot", publisher: "carol", working: nil, granted: false)
      edit!(person, %{"daily" => "t:carol.plot", "workspace" => "t:local.board"})
      show!(view, "daily")
      settle!(view, fn -> match?([{_, "daily", "t:carol.plot:1.0.0"}], asked(view)) end)
      [{older, "daily", _pinned}] = asked(view)

      pulled!(ctx, "carol", "plot", "1.0.1", %{"data" => ["runs.changes", "schedules.changes"]})
      settle!(view, fn -> match?([{_, "daily", "t:carol.plot:1.0.1"}], asked(view)) end)

      [{newer, "daily", _pinned}] = asked(view)
      refute newer == older
      refute render(view) =~ ~s(data-prompt-id="#{older}")

      confirm!(view)
      assert {:ok, _revision} = Compendium.tincture_grant_revision(person, "t:carol.plot:1.0.1")
    end

    test "a namesake left installed does not keep a removed canvas: its frame goes with it",
         %{conn: conn, ctx: ctx, person: person, actor: actor} do
      canvas!(ctx, "garden")
      canvas!(ctx, "garden", publisher: "alice")
      edit!(person, %{"daily" => "t:alice.garden", "workspace" => "t:local.garden"})
      view = shell!(conn)
      assert %{state: :live, reference: %{publisher: "alice"}} = canvas(view, "daily")

      {:ok, :deleted} =
        Arca.Overlay.drop_unit(actor, ["entries", "alice", "t", "garden", "1.0.0"])

      :ok = Arca.EntryStorage.delete_entry(actor, "garden", "1.0.0", "alice", "t")
      reload_registry(ctx.athanor_id)
      send(view.pid, :tinctures_refreshed)

      settle!(view, fn ->
        Enum.map(assigns(view).canvases, &{&1.publisher, &1.name}) == [{"local", "garden"}]
      end)

      assert canvas(view, "daily") == nil
    end

    test "an app and a thread's canvas waiting for one grant draw one sheet",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      app!(ctx, "notes")
      canvas!(ctx, "garden", publisher: "alice", granted: false, working: nil)
      [garden] = workspaces!(athanor.id, [{"Garden", "t:alice.garden"}], 1)
      arranged!(person, garden.id, ["notes"])

      view = shell!(conn)
      show!(view, garden.id)
      settle!(view, fn -> match?([{_, _, "t:alice.garden:1.0.0"}], asked(view)) end)
      assert %{state: :live, visible: true} = notes = app(view, garden.id, "notes")

      canvas_verb!(view, notes.id, :request, %{
        "operation" => "grant",
        "args" => %{"ref" => "t:alice.garden"},
        "call" => 42
      })

      assert [{_prompt, _subject, "t:alice.garden:1.0.0"}] = asked(view)
      assert map_size(assigns(view).grant_prompts) == 1
    end

    test "an app's grant request put away decides nothing: the frame is told nothing and the " <>
           "sheet still waits",
         %{conn: conn, ctx: ctx, athanor: athanor, person: person} do
      app!(ctx, "notes")
      canvas!(ctx, "board")
      canvas!(ctx, "garden", publisher: "alice", granted: false, working: nil)
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [thread] = workspaces!(athanor.id, ["Garden"], 1)
      arranged!(person, thread.id, ["notes"])

      view = shell!(conn)
      show!(view, thread.id)
      notes = app(view, thread.id, "notes")

      canvas_verb!(view, notes.id, :request, %{
        "operation" => "grant",
        "args" => %{"ref" => "t:alice.garden"},
        "call" => 43
      })

      settle!(view, fn -> map_size(assigns(view).grant_prompts) == 1 end)
      assert has_element?(view, "#system-layer-desktop-dialog [data-kind=grant]")

      view
      |> element(~s(#system-layer-desktop-dialog [data-test="prompt-close"]))
      |> render_click()

      _ = render(view)
      refute has_element?(view, "#system-layer-desktop-dialog [data-kind=grant]")
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert map_size(assigns(view).grant_prompts) == 1
      assert map_size(assigns(view).requests) == 1
    end

    for answer <- [:confirm, :dismiss] do
      @tag answer: answer
      test "an app's sheet that asked first is the one sheet for a canvas then named waiting on the same grant: #{answer}",
           %{
             conn: conn,
             ctx: ctx,
             athanor: athanor,
             person: person,
             actor: actor,
             user: user,
             answer: answer
           } do
        app!(ctx, "notes")
        canvas!(ctx, "board")
        canvas!(ctx, "garden", publisher: "alice", granted: false, working: nil)
        edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
        [thread] = workspaces!(athanor.id, ["Garden"], 1)
        arranged!(person, thread.id, ["notes"])

        view = shell!(conn)
        show!(view, thread.id)
        notes = app(view, thread.id, "notes")

        canvas_verb!(view, notes.id, :request, %{
          "operation" => "grant",
          "args" => %{"ref" => "t:alice.garden"},
          "call" => 42
        })

        settle!(view, fn -> map_size(assigns(view).grant_prompts) == 1 end)

        named!(actor, user, thread.id, "t:alice.garden")
        settle!(view, fn -> match?(%{state: :refused}, canvas(view, thread.id)) end)

        assert [{_prompt, {{:entry, "t:alice.garden"}, nil}}] =
                 Map.to_list(assigns(view).grant_prompts)

        assert %{refusal: :ungranted} = canvas(view, thread.id)

        case answer do
          :confirm ->
            confirm!(view)
            settle!(view, fn -> match?(%{state: :live}, trial(view, thread.id)) end)

            assert {:ok, _revision} =
                     Compendium.tincture_grant_revision(person, "t:alice.garden:1.0.0")

            assert canvas(view, thread.id) == nil
            assert asked(view) == []

          :dismiss ->
            dismiss!(view)
            _ = render(view)
            assert %{state: :refused, refusal: :ungranted} = canvas(view, thread.id)
            assert trial(view, thread.id) == nil
            assert assigns(view).grant_prompts == %{}
        end
      end
    end
  end

  describe "a shared canvas not granted or not started" do
    setup %{ctx: ctx, athanor: athanor, person: person} do
      canvas!(ctx, "board")
      edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
      [garden] = workspaces!(athanor.id, [{"Garden", "t:alice.garden"}], 1)
      {:ok, garden: garden.id}
    end

    test "a first version not granted draws no canvas under its sheet; dismissed, its refusal stands, asking nothing until shown again",
         %{conn: conn, ctx: ctx, garden: garden} do
      canvas!(ctx, "garden", publisher: "alice", working: nil, granted: false)
      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      settle!(view, fn -> asked(view) != [] end)

      assert [{_prompt, ^garden, "t:alice.garden:1.0.0"}] = asked(view)
      assert canvas(view, garden) == nil
      assert trial(view, garden) == nil
      assert assigns(view).fallbacks == %{}
      assert versions(ctx, "alice", "garden") == Arca.CanvasVersions.empty()

      dismiss!(view)

      assert %{state: :refused, refusal: :ungranted} = canvas(view, garden)
      _ = render(view)
      assert asked(view) == []
      assert assigns(view).fallbacks == %{}

      show!(view, "daily")
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      settle!(view, fn -> asked(view) != [] end)
      assert [{_again, ^garden, "t:alice.garden:1.0.0"}] = asked(view)
    end

    test "a dismissed sheet stands through another tincture's install, update and removal, and is asked again for a newer version of its own canvas",
         %{conn: conn, ctx: ctx, garden: garden} do
      canvas!(ctx, "garden", publisher: "alice", working: nil, granted: false)
      view = shell!(conn)
      show!(view, garden)
      settle!(view, fn -> asked(view) != [] end)
      dismiss!(view)
      assert %{state: :refused, refusal: :ungranted} = refused = canvas(view, garden)

      listed = fn version ->
        settle!(view, fn ->
          Enum.any?(assigns(view).canvases, &(&1.name == "unrelated" and &1.version == version))
        end)
      end

      pulled!(ctx, "bob", "unrelated", "1.0.0", %{})
      listed.("1.0.0")
      assert {asked(view), canvas(view, garden)} == {[], refused}

      pulled!(ctx, "bob", "unrelated", "1.1.0", %{})
      listed.("1.1.0")
      assert {asked(view), canvas(view, garden)} == {[], refused}

      assert {:ok, %{status: "deleted"}} =
               Compendium.Providers.Entry.handle(ctx, %{
                 "action" => "delete",
                 "reference" => "t:bob.unrelated:1.1.0"
               })

      :ok = Compendium.ProjectionReconciler.await(ctx, "entries")
      listed.("1.0.0")
      assert {asked(view), canvas(view, garden)} == {[], refused}

      pulled!(ctx, "alice", "garden", "1.0.1", %{"data" => ["runs.changes"]})
      settle!(view, fn -> match?([{_, ^garden, "t:alice.garden:1.0.1"}], asked(view)) end)
    end

    test "a trial past its deadline before the handshake records nothing; with a working version it is trialled again when shown",
         %{conn: conn, ctx: ctx, garden: garden} do
      canvas!(ctx, "garden", publisher: "alice")
      canvas!(ctx, "garden", publisher: "alice", version: "1.0.1", working: nil)
      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      assert %{reference: %{version: "1.0.1"}} = first = trial(view, garden)

      send(view.pid, {:validation_deadline, first.id})
      settle!(view, fn -> match?(%{state: :live}, canvas(view, garden)) end)

      assert %{reference: %{publisher: "alice", version: "1.0.0"}} = canvas(view, garden)
      assert %{working: "1.0.0", failed: nil} = versions(ctx, "alice", "garden")

      show!(view, "daily")
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      assert %{reference: %{version: "1.0.1"}} = again = trial(view, garden)
      refute again.id == first.id
    end

    test "a trial past its deadline before the handshake, with no working version, keeps the fallback until Try again",
         %{conn: conn, ctx: ctx, garden: garden} do
      seeded!(ctx)
      canvas!(ctx, "garden", publisher: "alice", working: nil)
      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      first = trial(view, garden)

      send(view.pid, {:validation_deadline, first.id})
      settle!(view, fn -> fallback(view, garden) != nil end)

      assert %{reference: %{publisher: "local", name: "canvas"}} = canvas(view, garden)
      assert versions(ctx, "alice", "garden") == Arca.CanvasVersions.empty()

      show!(view, "daily")
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      assert fallback(view, garden) != nil
      assert trial(view, garden) == nil

      view |> notice("retry") |> render_click()
      assert assigns(view).fallbacks == %{}
      assert %{reference: %{publisher: "alice", version: "1.0.0"}} = trial(view, garden)
    end

    test "a trial that started and died is recorded and not trialled again: the working version shows, or the fallback",
         %{conn: conn, ctx: ctx, athanor: athanor, garden: garden} do
      seeded!(ctx)
      canvas!(ctx, "garden", publisher: "alice")
      canvas!(ctx, "garden", publisher: "alice", version: "1.0.1", working: nil)
      canvas!(ctx, "plot", publisher: "alice", working: nil)
      [plot] = workspaces!(athanor.id, [{"Plot", "t:alice.plot"}], 30)

      view = shell!(conn)

      for {subject, name, shows} <- [{garden, "garden", "garden"}, {plot.id, "plot", "canvas"}] do
        render_hook(view, "switch_canvas", %{"canvas" => subject})
        assert %{state: :live} = started = trial(view, subject)
        canvas_verb!(view, started.id, :failed, %{"stage" => "load"})
        settle!(view, fn -> match?(%{state: :live}, canvas(view, subject)) end)

        assert %{reference: %{name: ^shows}} = canvas(view, subject)
        assert %{failed: %{version: failed}} = versions(ctx, "alice", name)
        assert failed == started.reference.version

        show!(view, "daily")
        render_hook(view, "switch_canvas", %{"canvas" => subject})
        assert trial(view, subject) == nil
        assert %{reference: %{name: ^shows}} = canvas(view, subject)
      end
    end

    test "a failed update of the same shape is trialled with no sheet and leaves the working version open",
         %{conn: conn, ctx: ctx, garden: garden} do
      canvas!(ctx, "garden", publisher: "alice")
      canvas!(ctx, "garden", publisher: "alice", version: "1.0.1", working: nil)
      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden})

      assert %{state: :live} = started = trial(view, garden)
      assert asked(view) == []
      canvas_verb!(view, started.id, :failed, %{"stage" => "load"})
      settle!(view, fn -> match?(%{state: :live}, canvas(view, garden)) end)

      assert %{reference: %{publisher: "alice", version: "1.0.0"}} = canvas(view, garden)
      assert %{working: "1.0.0", failed: %{version: "1.0.1"}} = versions(ctx, "alice", "garden")
      assert asked(view) == []
    end

    for answer <- [:confirm, :dismiss] do
      @tag answer: answer
      test "a failed update of a changed shape leaves the working version refused with its own sheet: #{answer}",
           %{conn: conn, ctx: ctx, garden: garden, answer: answer} do
        canvas!(ctx, "garden", publisher: "alice")

        canvas!(ctx, "garden",
          publisher: "alice",
          version: "1.0.1",
          working: nil,
          granted: false,
          data: ["runs.changes", "schedules.changes"]
        )

        view = shell!(conn)
        render_hook(view, "switch_canvas", %{"canvas" => garden})
        settle!(view, fn -> asked(view) != [] end)
        assert [{_prompt, ^garden, "t:alice.garden:1.0.1"}] = asked(view)

        confirm!(view)
        settle!(view, fn -> match?(%{state: :live}, trial(view, garden)) end)
        canvas_verb!(view, trial(view, garden).id, :failed, %{"stage" => "load"})
        settle!(view, fn -> asked(view) != [] end)

        assert [{_prompt, ^garden, "t:alice.garden:1.0.0"}] = asked(view)
        assert %{state: :refused, refusal: :ungranted} = canvas(view, garden)
        assert %{working: "1.0.0", failed: %{version: "1.0.1"}} = versions(ctx, "alice", "garden")

        case answer do
          :confirm ->
            confirm!(view)
            settle!(view, fn -> match?(%{state: :live}, canvas(view, garden)) end)
            assert %{reference: %{publisher: "alice", version: "1.0.0"}} = canvas(view, garden)

          :dismiss ->
            dismiss!(view)
            assert %{state: :refused, refusal: :ungranted} = canvas(view, garden)
            assert asked(view) == []
        end

        assert assigns(view).fallbacks == %{}
      end
    end

    for answer <- [:confirm, :dismiss] do
      @tag answer: answer
      test "a layout publication that changes nothing keeps the working version's standing sheet, and its press acts: #{answer}",
           %{conn: conn, ctx: ctx, person: person, garden: garden, answer: answer} do
        canvas!(ctx, "garden", publisher: "alice")

        canvas!(ctx, "garden",
          publisher: "alice",
          version: "1.0.1",
          working: nil,
          granted: false,
          data: ["runs.changes", "schedules.changes"]
        )

        view = shell!(conn)
        render_hook(view, "switch_canvas", %{"canvas" => garden})
        settle!(view, fn -> asked(view) != [] end)
        confirm!(view)
        settle!(view, fn -> match?(%{state: :live}, trial(view, garden)) end)
        canvas_verb!(view, trial(view, garden).id, :failed, %{"stage" => "load"})
        settle!(view, fn -> asked(view) != [] end)
        assert [{standing, ^garden, "t:alice.garden:1.0.0"}] = asked(view)

        # The same settings published again: the thread is decided again
        # and asks for the same version's grant, so the sheet stands.
        decisions = Map.fetch!(assigns(view).decisions, garden)
        edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
        settle!(view, fn -> Map.fetch!(assigns(view).decisions, garden) > decisions end)

        assert [{^standing, ^garden, "t:alice.garden:1.0.0"}] = asked(view)
        assert render(view) =~ ~s(data-prompt-id="#{standing}")

        case answer do
          :confirm ->
            confirm!(view)
            settle!(view, fn -> match?(%{state: :live}, canvas(view, garden)) end)
            assert %{reference: %{publisher: "alice", version: "1.0.0"}} = canvas(view, garden)

          :dismiss ->
            dismiss!(view)
            assert %{state: :refused, refusal: :ungranted} = canvas(view, garden)
            assert asked(view) == []
        end
      end
    end

    test "a newer version of a changed shape whose sheet is dismissed leaves the working version open",
         %{conn: conn, ctx: ctx, garden: garden} do
      canvas!(ctx, "garden", publisher: "alice")

      canvas!(ctx, "garden",
        publisher: "alice",
        version: "1.0.1",
        working: nil,
        granted: false,
        data: ["runs.changes", "schedules.changes"]
      )

      view = shell!(conn)
      render_hook(view, "switch_canvas", %{"canvas" => garden})
      settle!(view, fn -> asked(view) != [] end)
      assert [{_prompt, ^garden, "t:alice.garden:1.0.1"}] = asked(view)

      dismiss!(view)
      settle!(view, fn -> match?(%{state: :live}, canvas(view, garden)) end)

      assert %{reference: %{publisher: "alice", version: "1.0.0"}} = canvas(view, garden)
      assert trial(view, garden) == nil
      assert asked(view) == []
      assert %{working: "1.0.0"} = versions(ctx, "alice", "garden")
    end

    test "a live frame that dies falls back on its thread alone, and its kept version, restored, opens",
         %{conn: conn, ctx: ctx, garden: garden} do
      seeded!(ctx)
      canvas!(ctx, "garden", publisher: "alice", working: nil)
      canvas!(ctx, "garden", publisher: "alice", version: "1.0.1", working: nil)
      versions!(ctx, "alice", "garden", %{working: "1.0.1", kept: "1.0.0"})

      view = shell!(conn)
      show!(view, garden)
      daily = standing(canvas(view, "daily"))
      assert %{reference: %{publisher: "alice", version: "1.0.1"}} = dead = canvas(view, garden)

      render_hook(view, "frame_gone", %{"frame" => dead.id})

      assert Map.keys(assigns(view).fallbacks) == [garden]
      assert %{reason: :gone} = fallback(view, garden)
      assert %{reference: %{publisher: "local", name: "canvas"}} = canvas(view, garden)
      assert standing(canvas(view, "daily")) == daily
      assert has_element?(view, ~s(#system-layer-desktop-notice button[phx-value-offer="kept"]))

      view |> notice("kept") |> render_click()
      settle!(view, fn -> match?(%{reference: %{name: "garden"}}, canvas(view, garden)) end)

      assert %{working: "1.0.0", kept: "1.0.1"} = versions(ctx, "alice", "garden")

      assert %{state: :live, reference: %{publisher: "alice", version: "1.0.0"}} =
               canvas(view, garden)

      assert assigns(view).fallbacks == %{}
    end
  end

  test "the chooser's events and the shell key canvases are no events: each reaches the clause of an event no handler takes and changes nothing, and neither the chooser nor its button is drawn",
       %{conn: conn, ctx: ctx, person: person} do
    canvas!(ctx, "board")
    edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
    view = shell!(conn)
    held = Map.take(assigns(view), [:frames, :arrangement, :document, :fallbacks, :pending])

    for {event, params} <- [
          {"choose_desktop", %{"tincture" => "t:local.canvas"}},
          {"close_chooser", %{}},
          {"shell_key", %{"key" => "canvases"}}
        ] do
      log = capture_log(fn -> render_hook(view, event, params) end)

      assert log =~ "PrismWeb.ShellLive: unhandled event #{inspect(event)}"
      assert Map.take(assigns(view), Map.keys(held)) == held
    end

    html = render(view)

    for drawn <- [
          ~s(id="desktop-chooser"),
          ~s(id="shelf-desktops"),
          "choose_desktop",
          "close_chooser"
        ],
        do: refute(html =~ drawn)
  end

  test "two CYFRs: a shell shows a thread id both hold with its own CYFR's title and canvas, refuses an id only the other holds as it refuses one naming no thread, and lists none of the other's",
       %{conn: conn, ctx: ctx, athanor: athanor, person: person} = tags do
    _b = Arca.Test.Sandbox.owner!(Instances.b(), tags)
    canvas!(ctx, "board")
    canvas!(ctx, "tracker")
    edit!(person, %{"daily" => "t:local.board", "workspace" => "t:local.board"})
    now = DateTime.utc_now()
    id = Prima.UUID7.generate_id("thread")
    only_b = Prima.UUID7.generate_id("thread")

    insert!(Instances.a(), [
      thread_row(athanor.id, "A's work", now, id: id, canvas: "t:local.tracker")
    ])

    insert!(Instances.b(), [
      thread_row(athanor.id, "B's work", now, id: id, canvas: "t:local.board"),
      thread_row(athanor.id, "B's alone", now, id: only_b)
    ])

    # B's file holds both rows, under the same athanor: a shell that read
    # B's file would find them.
    b_actor = Prima.Actor.in_athanor(Instances.b(), athanor.id)

    for {thread, title} <- [{id, "B's work"}, {only_b, "B's alone"}] do
      assert {:ok, %{title: ^title}} =
               Arca.Instance.bind(Instances.b(), fn -> Arca.ThreadStorage.get(b_actor, thread) end)
    end

    view = shell!(conn)

    assert titled(view) == [{"daily", "Today"}, {id, "A's work"}]

    show!(view, id)

    assert %{reference: %{name: "tracker"}, state: :live} = frame = canvas(view, id)
    assert handshake!(view, frame) == %{"kind" => "workspace", "id" => id, "title" => "A's work"}

    for named <- [only_b, "thread_none"] do
      show!(view, named)

      assert shown(view) == id
      assert canvas(view, named) == nil
    end

    assert subjects(view) == ["daily", id]
  end
end
