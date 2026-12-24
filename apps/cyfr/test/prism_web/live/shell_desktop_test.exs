# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellDesktopTest do
  @moduledoc """
  What the shell does for a desktop beyond showing it: its handshake hands
  it the person's preferences, the screen's appearance and the person's
  name; no verb waits on an input of the person's; a canvas runs no
  operation and asks the person for none; an app's request asks the
  person above every frame on CYFR's preview and runs only once they
  approve it; a write of its preferences goes over the revision the
  frame holds, a stale one answered with the current document; the
  visible desktop's chrome is worn and taken off; `settings` opens one
  of Prism's pages; and `open` carries a subject the app declares.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait
  require Ecto.Query

  alias Prism.Frames

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_desktop_#{System.unique_integer([:positive])}")
    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf(base)
      Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)
    end)

    {:ok, conn: conn, user: user, athanor: athanor, ctx: ctx}
  end

  # ---- what the athanor holds -----------------------------------------------

  # A tincture version laid in the athanor with its entry row. Answers its
  # release digest.
  defp lay!(ctx, name, version, tincture, files) do
    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => "local",
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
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
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    release_digest
  end

  defp desktop!(ctx, name, desktop, files \\ []) do
    lay!(
      ctx,
      name,
      "1.0.0",
      %{"entry" => "index.html", "canvas" => desktop},
      [{"index.html", "<html><head></head><body>#{name}</body></html>"} | files]
    )

    versions!(ctx, name, %{working: "1.0.0"})
  end

  defp app!(ctx, name, tincture \\ %{}) do
    lay!(
      ctx,
      name,
      "1.0.0",
      Map.merge(%{"entry" => "index.html"}, tincture),
      [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )
  end

  defp versions!(ctx, name, fields) do
    actor = Sanctum.Context.actor(ctx)

    revision =
      case Arca.CanvasVersions.get(actor, Prima.EntryRef.canvas_key("local", name)) do
        {:ok, %{revision: revision}} -> revision
        {:error, :not_found} -> 0
      end

    {:ok, _} =
      Arca.CanvasVersions.publish(
        actor,
        Prima.EntryRef.canvas_key("local", name),
        Map.merge(Arca.CanvasVersions.empty(), fields),
        revision
      )
  end

  # The person's layout: `daily` the daily thread's canvas and `workspace`
  # a workspace thread's, with no app placed.
  defp layout!(user, athanor, daily, workspace \\ nil) do
    ctx = person(user, athanor)
    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(ctx)

    document = %{
      "version" => 4,
      "daily" => daily,
      "workspace" => workspace || daily,
      "postures" => %{}
    }

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => document,
        "revision" => revision
      })
  end

  # A card Aqua put in `thread` under a turn of its own, which then
  # ended: its id and key as `Arca.Cards.put/3` answers them.
  defp workspace_card!(ctx, user, thread, title) do
    actor = Sanctum.Context.actor(ctx)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: user.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: user.user_id, origin: :interactive}
      })

    {:ok, results} =
      Arca.Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => title}]})

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    results
  end

  # A workspace thread of the person's titled `title`, which runs the
  # layout's `workspace` canvas.
  defp workspace!(ctx, user, title) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: title,
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: user.user_id,
          sent_by: "person",
          content: title,
          payload: %{"ask" => title}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: user.user_id,
        origin: :interactive
      })

    workspace
  end

  defp person(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  defp schedule!(ctx, user, name) do
    {:ok, schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: user.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: name,
        cron_expression: "0 3 * * *",
        reference: "r:local.#{name}",
        resolved_reference: "r:local.#{name}:1.0.0",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    schedule
  end

  # ---- the shell ------------------------------------------------------------

  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)

    wait_until(
      fn ->
        render(view)
        assigns = assigns(view)
        assigns.showing != :pending or assigns.fallbacks != %{}
      end,
      2_000,
      "the shell to settle"
    )

    view
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # The panel picks the thread a ref names (`{:show_thread, ref}`), which
  # the shell then holds.
  defp picked!(view, id) do
    wait_until(fn -> render(view) && assigns(view).shown == id end, 5_000, "the pick of #{id}")
  end

  defp frames(view), do: assigns(view).frames
  defp canvas(view, subject \\ "daily"), do: Frames.get(frames(view), {:canvas, subject})
  defp dropped(view), do: Frames.dropped(frames(view))

  defp handshake!(view, frame_id) do
    render_hook(view, "frame_handshake", %{"frame" => frame_id})
    assert_reply(view, %{"credential" => _} = reply)
    reply
  end

  # A verb of a frame's as its bridge forwards it.
  defp verb!(view, frame_id, verb, args) do
    args = with_call(verb, args)

    render_hook(view, "frame_verb", %{
      "frame" => frame_id,
      "message" => Prima.TinctureWire.shell_message(verb, frame_id, args)
    })
  end

  # An open, a write and a request carry the call number their answer
  # carries back, as the SDK sends them.
  defp with_call(:open, args), do: Map.put_new(args, "call", next_call())
  defp with_call(:prefs, args), do: Map.put_new(args, "call", next_call())
  defp with_call(:request, args), do: Map.put_new(args, "call", next_call())
  defp with_call(_verb, args), do: args

  defp next_call, do: System.unique_integer([:positive, :monotonic])

  # The answer follows work the shell does after the event returns (an
  # approved call runs first), so a loaded host needs more than ExUnit's
  # 100 ms to deliver it.
  defp answer!(view, frame_id, verb) do
    assert_push_event(view, "canvas_answer", %{frame: ^frame_id, verb: ^verb, args: args}, 5_000)
    args
  end

  # The person's preferences for the canvas `name`, as stored under its key.
  defp stored(ctx, user, name) do
    case Arca.CanvasPrefs.get(Sanctum.Context.actor(ctx), user.user_id, canvas_key(name)) do
      {:ok, %{document: document, revision: revision}} -> {document, revision}
      {:error, :not_found} -> {:none, 0}
    end
  end

  defp canvas_key(name), do: Prima.EntryRef.canvas_key("local", name)

  @prefs %{
    "widgets" => %{"runs" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}, "apps" => %{}}
  }

  # ---- the handshake ----------------------------------------------------------

  describe "the handshake" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "hands the desktop its preferences as the version's schema reads them, the appearance and the person's name alone",
         %{conn: conn, ctx: ctx, user: user} do
      actor = Sanctum.Context.actor(ctx)

      schema = %{
        widgets: %{"runs" => %{"compact" => %{"type" => "boolean"}}, "apps" => %{}},
        desktop: %{}
      }

      {:ok, %{revision: 1}} =
        Arca.CanvasPrefs.write(
          actor,
          user.user_id,
          canvas_key("markets"),
          %{"widgets" => %{"runs" => %{"on" => false, "compact" => true}}},
          schema,
          0
        )

      view = shell!(conn)
      %{"canvas" => block} = handshake!(view, canvas(view).id)

      assert block["prefs"] == %{
               "document" => %{
                 "widgets" => %{"runs" => %{"on" => false, "compact" => true}},
                 "canvas" => %{}
               },
               "revision" => 1
             }

      assert block["appearance"] == Prism.Appearance.block(%{}, "dark")
      assert Map.keys(block["person"]) == ["name"]

      # Never the person's email or id.
      encoded = Jason.encode!(block)
      refute encoded =~ user.user_id
      if is_binary(user.email), do: refute(encoded =~ user.email)
    end
  end

  # ---- no input of the person's ---------------------------------------------------

  describe "no input of the person's" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "is asked of a canvas's verb: each write runs, one straight after another",
         %{conn: conn, ctx: ctx, user: user} do
      view = shell!(conn)
      main = canvas(view).id
      handshake!(view, main)
      write = %{"document" => %{"widgets" => %{"apps" => %{"on" => false}}}}

      verb!(view, main, :prefs, write)
      assert %{"outcome" => "saved", "revision" => 1} = answer!(view, main, "prefs")
      verb!(view, main, :prefs, write)
      assert %{"outcome" => "saved", "revision" => 2} = answer!(view, main, "prefs")
      verb!(view, main, :prefs, write)
      assert %{"outcome" => "saved", "revision" => 3} = answer!(view, main, "prefs")

      assert dropped(view) == 0
      assert {_document, 3} = stored(ctx, user, "markets")
    end

    test "is asked of ready and failed either", %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :ready, %{})
      assert MapSet.member?(assigns(view).canvas_ready, main)
      assert dropped(view) == 0
    end
  end

  # ---- preferences --------------------------------------------------------------

  describe "the preferences" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "a write goes over the revision the frame holds; a stale one is answered with the current document and merges nothing",
         %{conn: conn, ctx: ctx, user: user} do
      view = shell!(conn)
      main = canvas(view).id
      %{"canvas" => %{"prefs" => %{"revision" => 0}}} = handshake!(view, main)

      verb!(view, main, :prefs, %{"document" => %{"widgets" => %{"runs" => %{"on" => false}}}})

      assert %{"outcome" => "saved", "revision" => 1, "document" => saved} =
               answer!(view, main, "prefs")

      assert saved["widgets"] == %{"runs" => %{"on" => false}}

      # Another screen of the person's writes meanwhile.
      schema = %{
        widgets: %{"runs" => %{"compact" => %{"type" => "boolean"}}, "apps" => %{}},
        desktop: %{}
      }

      {:ok, %{revision: 2}} =
        Arca.CanvasPrefs.write(
          Sanctum.Context.actor(ctx),
          user.user_id,
          canvas_key("markets"),
          %{"widgets" => %{"apps" => %{"on" => false}}},
          schema,
          1
        )

      verb!(view, main, :prefs, %{"document" => %{"widgets" => %{"runs" => %{"on" => true}}}})

      assert %{"outcome" => "stale", "revision" => 2, "document" => current} =
               answer!(view, main, "prefs")

      assert current["widgets"] == %{"runs" => %{"on" => false}, "apps" => %{"on" => false}}
      assert {^current, 2} = stored(ctx, user, "markets")

      # Written again over the current one, it lands, the other widget kept.
      verb!(view, main, :prefs, %{"document" => %{"widgets" => %{"runs" => %{"on" => true}}}})

      assert %{"outcome" => "saved", "revision" => 3, "document" => document} =
               answer!(view, main, "prefs")

      assert document["widgets"] == %{"runs" => %{"on" => true}, "apps" => %{"on" => false}}
    end

    test "a document the schema refuses is refused and leaves the stored one untouched",
         %{conn: conn, ctx: ctx, user: user} do
      view = shell!(conn)
      main = canvas(view).id
      handshake!(view, main)

      for document <- [
            %{"widgets" => %{"weather" => %{"on" => true}}},
            %{"widgets" => %{"runs" => %{"compact" => "yes"}}},
            %{"widgets" => %{"runs" => %{"rect" => %{"x" => 0, "y" => 0, "w" => 0, "h" => 10}}}},
            %{"theme" => "dark"}
          ] do
        verb!(view, main, :prefs, %{"document" => document})

        assert %{"outcome" => "refused", "reason" => "invalid_argument", "revision" => 0} =
                 answer!(view, main, "prefs")
      end

      assert {:none, 0} = stored(ctx, user, "markets")
    end

    test "survives the shell's end: the next view hands the frame what was written",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      handshake!(view, main)
      verb!(view, main, :prefs, %{"document" => %{"widgets" => %{"apps" => %{"on" => false}}}})
      assert %{"outcome" => "saved"} = answer!(view, main, "prefs")

      GenServer.stop(view.pid)
      view = shell!(conn)

      assert %{"canvas" => %{"prefs" => %{"revision" => 1, "document" => document}}} =
               handshake!(view, canvas(view).id)

      assert document["widgets"] == %{"apps" => %{"on" => false}}
    end
  end

  # ---- an app's request ----------------------------------------------------------

  # One of the person's own acts, which an app may request: approved, it
  # tells the case the thread and the tincture its call's context carries
  # and the caller a run started under that context records
  # (`Opus.Record`).
  defmodule Framed do
    @moduledoc false
    @behaviour Prima.Provider

    alias Prima.{Arg, Operation}

    @impl true
    def service, do: "probe"

    @impl true
    def tools do
      [
        Operation.tool([
          Operation.new(
            "frame_probe",
            "approve",
            "Tell the case the approved request's frame",
            [
              Arg.new("note", :string)
            ],
            kind: :write,
            planes: [:external],
            consent: :interactive,
            answers: [Arg.new("empty", {:record, []})]
          )
        ])
      ]
    end

    @impl true
    def handle("frame_probe", ctx, %{"action" => "approve"} = args) do
      send(:shell_frame_probe, {:framed, ctx.frame_thread, ctx.frame_ref, args["note"]})
      run = Opus.Record.new(ctx, "r:local.probe:1.0.0", %{})
      send(:shell_frame_probe, {:run_caller, args["note"], run.admitted.caller})
      {:ok, %{}}
    end
  end

  describe "a request" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["schedules.changes"]})
      app!(ctx, "planner")
      layout!(user, athanor, "t:local.markets")
      {:ok, digest: schedule!(ctx, user, "digest")}
    end

    # The app the person opens from the canvas, over it: a frame they see.
    # Answers its frame's id.
    defp planner!(view) do
      verb!(view, canvas(view).id, :open, %{"ref" => "t:local.planner"})

      assert %{id: id, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.planner"})

      id
    end

    defp rename(schedule, name, call),
      do: %{
        "operation" => "schedule.update",
        "args" => %{
          "schedule_id" => schedule.id,
          "definition" => Arca.CronSchedule.definition(schedule),
          "name" => name
        },
        "call" => call
      }

    defp name_of(ctx, id) do
      {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)
      row.name
    end

    defp prompt, do: ~s(#system-layer-desktop-dialog [data-kind="request"])

    defp click!(view, test),
      do:
        view
        |> element(~s(#system-layer-desktop-dialog button[data-test="#{test}"]))
        |> render_click()

    defp waiting(ctx, user),
      do: Cyfr.Requests.waiting(Arca.Test.SuiteBoot.instance(), ctx.athanor_id, user.user_id)

    test "a tincture's approved removal of a sign-in app keeps the receipt of what went",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = Sanctum.TestContext.via(person(user, athanor), :prism)
      :ok = Sanctum.TestContext.put_provider_credentials(ctx, "google", "demo-id", "demo")
      {:ok, [client]} = Sanctum.ProviderCredentials.list(ctx)
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "oauth.delete_client",
        "args" => %{"provider" => "google", "id" => client.id},
        "call" => 11
      })

      assert %{"call" => 11, "request" => _} = answer!(view, app, "requested")
      assert has_element?(view, ~s([data-test="request-preview"]), "google")
      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 11, "outcome" => "approved"}
      assert {:ok, []} == Sanctum.ProviderCredentials.list(ctx)
      assert has_element?(view, ~s([data-test="request-receipt"]), "google")
    end

    test "asks the person above every frame on CYFR's preview, naming the frame, and runs only once approved",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "renamed", 11))
      assert %{"call" => 11, "request" => id} = answer!(view, app, "requested")
      assert Prima.TinctureWire.request_id?(id)

      assert has_element?(view, prompt())
      assert has_element?(view, ~s([data-test="request-preview"]), "schedule.update")
      assert has_element?(view, ~s([data-test="request-preview"]), "renamed")
      assert has_element?(view, ~s([data-test="request-asker"]), "planner")
      assert name_of(ctx, digest.id) == "digest"

      # The person's attention holds it while it waits.
      assert [%{kind: :grant_request, id: ^id, label: "schedule.update"}] = waiting(ctx, user)

      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 11, "outcome" => "approved"}
      assert name_of(ctx, digest.id) == "renamed"
      refute has_element?(view, prompt())
      assert waiting(ctx, user) == []
    end

    # The sentence under the open request's title, or nil when the card
    # draws none, the request then refused so another may be asked.
    defp said_of(view, app, operation, args, call) do
      verb!(view, app, :request, %{"operation" => operation, "args" => args, "call" => call})
      assert %{"call" => ^call, "request" => _} = answer!(view, app, "requested")
      assert has_element?(view, prompt())
      under = "#system-layer-desktop-description"

      said =
        if has_element?(view, under),
          do:
            view
            |> element(under)
            |> render()
            |> LazyHTML.from_fragment()
            |> LazyHTML.text()
            |> String.trim()

      click!(view, "request-refuse")
      assert %{"call" => ^call} = answer!(view, app, "decided")
      said
    end

    # The card of a tincture's request says what the owner answers for the
    # call it asks, as the page does, and nothing where the owner has
    # nothing to say.
    test "a request to end a key says what still uses it, and nothing of one nothing uses",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = Sanctum.TestContext.via(person(user, athanor), :prism)

      [used, idle] =
        for name <- ["bridge-token", "idle-token"] do
          {:ok, %{entry: entry}} =
            Sanctum.TestContext.confirming(
              ctx,
              &Sanctum.Gate.call_external("vault", &1, %{
                "action" => "create",
                "name" => name,
                "kind" => "api_key",
                "fields" => %{"KEY" => "a-value"},
                "destination" => %{"hosts" => ["example.com"]}
              })
            )

          entry
        end

      {:ok, _} =
        Sanctum.Gate.call_external("connections", ctx, %{
          "action" => "create",
          "name" => "bridge",
          "config" => %{
            "url" => "https://example.com/mcp",
            "headers" => %{"Authorization" => "vault:bridge-token"}
          }
        })

      view = shell!(conn)
      app = planner!(view)

      assert said_of(view, app, "vault.revoke", %{"id" => used.id}, 21) ==
               "The connection bridge still uses it."

      assert said_of(view, app, "vault.revoke", %{"id" => idle.id}, 22) == nil
    end

    test "a request to archive a crew member's thread says its next job starts a new one, and " <>
           "a day's says nothing",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, room} = Arca.Test.Days.thread(actor)
      {:ok, crew} = Arca.ThreadStorage.crew_thread(actor, room.id, "explorer")
      view = shell!(conn)
      app = planner!(view)

      assert said_of(view, app, "thread.archive", %{"thread" => crew.id}, 21) ==
               "explorer's next job starts a new one."

      assert said_of(view, app, "thread.archive", %{"thread" => room.id}, 22) == nil
    end

    test "a request to reset Aqua says what this reset loses, by its count, or nothing",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = Sanctum.TestContext.via(person(user, athanor), :prism)

      # The owner's answer for the very call, whatever this athanor holds.
      owner = fn args ->
        {:ok, %{sentence: sentence}} = Sanctum.Catalog.describe(ctx, "aqua.reset", args)
        sentence
      end

      view = shell!(conn)
      app = planner!(view)
      shipped = %{"all" => false, "shown" => "x"}
      assert owner.(shipped) == nil
      assert said_of(view, app, "aqua.reset", shipped, 21) == nil

      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "scout"})
      everything = %{"all" => true, "shown" => "x"}
      assert owner.(everything) =~ ~r/\A1 crew member .*lost for good/
      assert said_of(view, app, "aqua.reset", everything, 22) == owner.(everything)
    end

    # An offer of `file` from a new person to `user`, in a thread they
    # share. Answers the offer's id and the sender's context.
    defp offered!(user, file \\ "a.txt", content \\ "alpha") do
      sender = test_user()
      {:ok, home} = Arca.Athanors.get_by_owner(Arca.Test.Actor.platform(), sender.user_id)
      sender_ctx = person(sender, home)
      Arca.Test.Shares.thread!([sender.user_id, user.user_id])
      :ok = Arca.put(Sanctum.Context.actor(sender_ctx), ["data", "docs", file], content)

      {:ok, %{offer_id: offer_id}} =
        Sanctum.Gate.call_external("file", sender_ctx, %{
          "action" => "offer",
          "paths" => ["data/docs/" <> file],
          "to" => user.user_id
        })

      {offer_id, sender_ctx}
    end

    test "every value an acceptance binds is open on its card, the folder first",
         %{conn: conn, user: user} do
      {offer_id, _sender} = offered!(user)

      for {args, call, folder} <- [
            {%{"offer_id" => offer_id}, 53, "data/inbox/"},
            {%{"offer_id" => offer_id, "folder" => "data/from-ada"}, 54, "data/from-ada"}
          ] do
        view = shell!(conn)
        app = planner!(view)

        verb!(view, app, :request, %{"operation" => "file.accept", "args" => args, "call" => call})

        assert %{"call" => ^call} = answer!(view, app, "requested")

        [first | _] =
          view
          |> element(~s([data-test="confirmation-facts"]))
          |> render()
          |> then(&Regex.scan(~r/<dt[^>]*>([^<]*)<\/dt>/, &1, capture: :all_but_first))
          |> List.flatten()
          |> Enum.drop_while(&(&1 in ["Concerning", "In"]))

        assert first == "Folder"
        assert has_element?(view, ~s([data-test="confirmation-facts"] bdi), folder)
        refute has_element?(view, ~s([data-test="prompt-details"] bdi), folder)
      end
    end

    test "a request for an act that declares no words shows its values open under one plain line",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      app = planner!(view)
      verb!(view, app, :request, rename(digest, "renamed-open", 55))
      assert %{"call" => 55} = answer!(view, app, "requested")

      assert has_element?(view, ~s([data-test="request-unworded"]), "schedule.update")
      assert has_element?(view, ~s([data-test="request-unworded"]), "with these values")
      assert has_element?(view, ~s([data-test="confirmation-facts"] bdi), "renamed-open")
      refute has_element?(view, ~s([data-test="prompt-details"] bdi), "renamed-open")
    end

    test "a name that carries direction marks stands isolated, never reordering CYFR's words",
         %{conn: conn, user: user} do
      name = "\u202Etxt.exe"
      {offer_id, _sender} = offered!(user, name)
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.accept",
        "args" => %{"offer_id" => offer_id, "folder" => "data/from-ada"},
        "call" => 56
      })

      assert %{"call" => 56} = answer!(view, app, "requested")

      # The folder is a value of its own; the file's name is isolated
      # alone, its size after it in the card's words.
      assert has_element?(view, ~s([data-test="confirmation-facts"] bdi), "data/from-ada")
      drawn = drawn(view, "confirmation-facts")
      assert name in drawn.isolated
      assert "#{name} (5 B)" in drawn.lines
    end

    # The person approves one name and that name runs (`PrismWeb.Ops`):
    # a request that names its operation any other way, or whose arguments
    # name an action, is never put to the person, so nothing can be
    # approved as one operation and run as another.
    test "a request names its operation once: any other spelling asks nothing and runs nothing",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      app = planner!(view)
      named = rename(digest, "renamed", 0)

      for operation <- ["schedule/update", "srv:update", "schedule.update.x", "schedule"] do
        verb!(view, app, :request, %{named | "operation" => operation, "call" => next_call()})
        refute has_element?(view, prompt()), operation
      end

      for action <- ["update", "delete", nil] do
        call = next_call()
        verb!(view, app, :request, %{put_in(named, ["args", "action"], action) | "call" => call})

        assert answer!(view, app, "decided") ==
                 %{"call" => call, "outcome" => "refused", "reason" => "invalid_argument"}

        refute has_element?(view, prompt())
      end

      assert waiting(ctx, user) == []
      assert name_of(ctx, digest.id) == "digest"
    end

    test "a request refused before the person is asked tells the frame one class, whatever the cause",
         %{conn: conn, user: user, athanor: athanor} do
      {declined, _sender} = offered!(user)

      {:ok, _} =
        Sanctum.Gate.call_external("file", person(user, athanor), %{
          "action" => "decline",
          "offer_id" => declined
        })

      view = shell!(conn)
      app = planner!(view)

      reasons =
        for {args, call} <- [
              {%{"offer_id" => "ofr_none"}, 51},
              {%{"offer_id" => declined}, 52}
            ] do
          verb!(view, app, :request, %{
            "operation" => "file.accept",
            "args" => args,
            "call" => call
          })

          answer!(view, app, "decided")
        end

      assert reasons == [
               %{"call" => 51, "outcome" => "refused", "reason" => "invalid_argument"},
               %{"call" => 52, "outcome" => "refused", "reason" => "invalid_argument"}
             ]

      refute has_element?(view, prompt())
    end

    test "an approved acceptance says on its card what landed and where, the frame told only approved",
         %{conn: conn, user: user} do
      sender = test_user()

      {:ok, sender_home} = Arca.Athanors.get_by_owner(Arca.Test.Actor.platform(), sender.user_id)

      sender_ctx = person(sender, sender_home)
      Arca.Test.Shares.thread!([sender.user_id, user.user_id])
      :ok = Arca.put(Sanctum.Context.actor(sender_ctx), ["data", "docs", "a.txt"], "alpha")

      {:ok, %{offer_id: offer_id}} =
        Sanctum.Gate.call_external("file", sender_ctx, %{
          "action" => "offer",
          "paths" => ["data/docs/a.txt"],
          "to" => user.user_id
        })

      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.accept",
        "args" => %{"offer_id" => offer_id},
        "call" => 30
      })

      assert %{"call" => 30} = answer!(view, app, "requested")

      # Before the approval, the files the person accepts, open on the card.
      assert has_element?(view, ~s([data-test="confirmation-facts"]), "a.txt (5 B)")

      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 30, "outcome" => "approved"}

      # After it, what landed and where, until the person closes the card.
      assert has_element?(view, ~s([data-test="request-receipt"]), "a.txt: landed")
      assert has_element?(view, ~s([data-test="request-receipt"]), "data/inbox/")
      refute has_element?(view, ~s(button[data-test="request-approve"]))

      click!(view, "prompt-dismiss")
      refute has_element?(view, prompt())
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
    end

    # One function names a person (`Sanctum.Tenancy.Users.public_name/2`):
    # a recipient with no display name is never shown by their email.
    test "an offer's card names its recipient as the Files page does and each file with its size, before the press",
         %{conn: conn, user: user, athanor: athanor} do
      recipient = test_user()
      Arca.Test.Shares.thread!([user.user_id, recipient.user_id])
      own = person(user, athanor)
      :ok = Arca.put(Sanctum.Context.actor(own), ["data", "docs", "a.txt"], "alpha")
      name = Sanctum.Tenancy.Users.public_name(own.instance, recipient.user_id)
      refute name == recipient.user_id
      refute name == recipient.email

      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.offer",
        "args" => %{"to" => recipient.user_id, "paths" => ["data/docs/a.txt"]},
        "call" => 57
      })

      assert %{"call" => 57} = answer!(view, app, "requested")
      assert has_element?(view, ~s([data-test="confirmation-facts"] bdi), name)
      refute render(view) =~ recipient.email

      assert "a.txt (5 B)" in drawn(view, "confirmation-facts").lines
    end

    test "an acceptance's card reads its delivery again from its owner when the owner says it moved",
         %{conn: conn, user: user} do
      {offer_id, sender} = offered!(user)
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.accept",
        "args" => %{"offer_id" => offer_id},
        "call" => 58
      })

      assert %{"call" => 58} = answer!(view, app, "requested")
      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 58, "outcome" => "approved"}
      assert has_element?(view, ~s([data-test="request-receipt"]), "a.txt: landed")

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.where(Arca.Schemas.FileReceipt, offer_id: ^offer_id),
          set: [status: "failed"]
        )

      :ok =
        Cyfr.Bus.broadcast_global(
          Arca.Test.SuiteBoot.instance(),
          Cyfr.Bus.file_offers(user.user_id),
          %Cyfr.Bus.FileOffer{
            kind: :failed,
            offer_id: offer_id,
            from_user_id: sender.user_id,
            filename: "a.txt"
          }
        )

      wait_until(fn ->
        has_element?(
          view,
          ~s([data-test="request-receipt"]),
          "a.txt: could not be delivered"
        )
      end)
    end

    # The desktop layer's listener process, read from the layer's state.
    defp listener_pid(view) do
      {components, _, _} = :sys.get_state(view.pid, 4_000).components

      Enum.find_value(components, fn {_cid, entry} ->
        if elem(entry, 0) == PrismWeb.SystemLayer and elem(entry, 1) == "system-layer-desktop",
          do: elem(entry, 2).listening.pid
      end)
    end

    test "an acceptance's card reads its delivery again whenever its listener is renewed",
         %{conn: conn, user: user} do
      {offer_id, _sender} = offered!(user)
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.accept",
        "args" => %{"offer_id" => offer_id},
        "call" => 59
      })

      assert %{"call" => 59} = answer!(view, app, "requested")
      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 59, "outcome" => "approved"}
      assert has_element?(view, ~s([data-test="request-receipt"]), "landed")

      # The listener reaches its deadline while the view is held, and the
      # delivery moves with no word on the bus: only the renewed listener's
      # own read can show it.
      listener = listener_pid(view)
      monitor = Process.monitor(listener)
      :ok = :sys.suspend(view.pid, 3_000)

      try do
        send(listener, {PrismWeb.SystemLayer.Listener, :deadline})
        assert_receive {:DOWN, ^monitor, :process, ^listener, _reason}, 3_000

        {1, _} =
          Arca.Repo.update_all(
            Ecto.Query.where(Arca.Schemas.FileReceipt, offer_id: ^offer_id),
            set: [status: "failed"]
          )
      after
        :ok = :sys.resume(view.pid, 3_000)
      end

      wait_until(
        fn -> ((pid = listener_pid(view)) && is_pid(pid)) and pid != listener end,
        3_000,
        "the renewed listener"
      )

      wait_until(
        fn -> has_element?(view, ~s([data-test="request-receipt"]), "could not be delivered") end,
        3_000,
        "the delivery read at renewal"
      )
    end

    # An offer of `file` accepted from the card into `folder`: the view, its
    # frame and the offer's id, the card on its approval.
    defp accepting!(conn, user, file, folder, call) do
      {offer_id, _sender} = offered!(user, file)
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "file.accept",
        "args" => %{"offer_id" => offer_id, "folder" => folder},
        "call" => call
      })

      assert %{"call" => ^call} = answer!(view, app, "requested")
      {view, app, offer_id}
    end

    test "a card draws a value as it is, its white space kept, before the press and after it",
         %{conn: conn, user: user, athanor: athanor} do
      folder = "data/notes  July"
      {view, app, offer_id} = accepting!(conn, user, "a.txt", folder, 60)

      assert folder in drawn(view, "confirmation-facts").kept

      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 60, "outcome" => "approved"}

      assert "#{folder}/#{offer_id}/" in drawn(view, "request-receipt").kept

      assert {:ok, "alpha"} =
               Arca.get(Sanctum.Context.actor(person(user, athanor)), [
                 "data",
                 "notes  July",
                 offer_id,
                 "a.txt"
               ])
    end

    test "a card isolates a file's name alone and writes its size and its delivery in its own words",
         %{conn: conn, user: user} do
      file = "הערות  יום.txt"
      {view, app, _offer_id} = accepting!(conn, user, file, "data/got", 61)

      drawn = drawn(view, "confirmation-facts")
      assert file in drawn.isolated
      assert "#{file} (5 B)" in drawn.lines

      click!(view, "request-approve")
      assert answer!(view, app, "decided") == %{"call" => 61, "outcome" => "approved"}

      drawn = drawn(view, "request-receipt")
      assert file in drawn.isolated
      assert "#{file}: landed" in drawn.lines
    end

    # What a card's list `test` draws: the text of each element that keeps
    # its white space (`whitespace-pre-wrap`), of each isolated element
    # (`bdi`), and of each line of a value as the person reads it.
    defp drawn(view, test) do
      html = view |> element(~s([data-test="#{test}"])) |> render() |> LazyHTML.from_fragment()
      text = &(&1 |> LazyHTML.text() |> String.trim())

      %{
        kept: html |> LazyHTML.query("bdi.whitespace-pre-wrap") |> Enum.map(text),
        isolated: html |> LazyHTML.query("bdi") |> Enum.map(text),
        lines: html |> LazyHTML.query("dd > .block") |> Enum.map(text)
      }
    end

    test "refused by the person, it runs nothing and says how it ended; put away, it decides " <>
           "nothing and still waits",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "refused", 12))
      assert %{"call" => 12} = answer!(view, app, "requested")
      click!(view, "request-refuse")

      assert answer!(view, app, "decided") ==
               %{"call" => 12, "outcome" => "refused", "reason" => "declined"}

      verb!(view, app, :request, rename(digest, "put-away", 13))
      assert %{"call" => 13, "request" => id} = answer!(view, app, "requested")
      click!(view, "prompt-close")

      _ = render(view)
      refute has_element?(view, prompt())
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{id: ^id}] = waiting(ctx, user)
      assert name_of(ctx, digest.id) == "digest"
    end

    test "a second request of the frame while one waits is cancelled busy and asks nothing",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "first", 14))
      assert %{"call" => 14} = answer!(view, app, "requested")

      verb!(view, app, :request, rename(digest, "second", 15))

      assert answer!(view, app, "decided") ==
               %{"call" => 15, "outcome" => "cancelled", "reason" => "busy"}

      assert map_size(assigns(view).requests) == 1
    end

    test "left undecided, it expires cancelled and its prompt is withdrawn",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "late", 16))
      assert %{"request" => id} = answer!(view, app, "requested")

      send(view.pid, {:request_expired, id})

      assert answer!(view, app, "decided") ==
               %{"call" => 16, "outcome" => "cancelled", "reason" => "expired"}

      _ = render(view)
      refute has_element?(view, prompt())
      assert waiting(ctx, user) == []
      assert name_of(ctx, digest.id) == "digest"
    end

    test "one the request rule refuses is refused with its class, the person never asked",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, %{
        "operation" => "schedule.pause",
        "args" => %{"schedule_id" => digest.id},
        "call" => 17
      })

      assert answer!(view, app, "decided") ==
               %{"call" => 17, "outcome" => "refused", "reason" => "invalid_argument"}

      refute has_element?(view, prompt())
      assert assigns(view).requests == %{}
    end

    test "sent with no input of the person's it is asked",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "scripted", 18))
      assert %{"call" => 18} = answer!(view, app, "requested")
      assert has_element?(view, prompt())
    end

    test "the gate's refusal of the approved call decides it, and nothing is left to approve again",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      taken = schedule!(ctx, user, "taken")
      view = shell!(conn)
      app = planner!(view)

      # A name another schedule holds: the schedule tool refuses the call.
      verb!(view, app, :request, rename(digest, "taken", 19))
      assert %{"call" => 19} = answer!(view, app, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      click!(view, "request-approve")

      assert %{"call" => 19, "outcome" => "refused", "reason" => reason} =
               answer!(view, app, "decided")

      assert reason in Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
      assert name_of(ctx, digest.id) == "digest"

      # The prompt says why and offers nothing more to run. The name is
      # freed, so a run now would succeed: an approval sent all the same
      # runs nothing.
      assert has_element?(view, prompt())
      refute has_element?(view, ~s(button[data-test="request-approve"]))
      {:ok, _} = Arca.CronSchedule.update(Sanctum.Context.actor(ctx), taken.id, %{name: "free"})

      view
      |> with_target("#system-layer-desktop")
      |> render_hook("request_approve", %{"id" => prompt_id})

      assert name_of(ctx, digest.id) == "digest"
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
    end

    # Messages the view takes in this order, queued while it is held so
    # none is handled before the last is in: the person's events reach the
    # system layer as its own hook events, as the browser sends them.
    defp queued!(view, messages) do
      :ok = :sys.suspend(view.pid)

      try do
        Enum.each(messages, &send(view.pid, &1))
      after
        :ok = :sys.resume(view.pid)
      end
    end

    defp layer_event(view, event, prompt_id) do
      [tag] = Regex.run(~r/<[^>]*\bid="system-layer-desktop"[^>]*>/, render(view))
      [_, cid] = Regex.run(~r/\bdata-phx-component="(\d+)"/, tag)

      %Phoenix.Socket.Message{
        topic: :sys.get_state(view.pid).topic,
        event: "event",
        ref: nil,
        payload: %{
          "type" => "hook",
          "event" => event,
          "value" => %{"id" => prompt_id},
          "cid" => String.to_integer(cid)
        }
      }
    end

    test "an approval queued behind expiry performs nothing", %{
      conn: conn,
      ctx: ctx,
      digest: digest
    } do
      view = shell!(conn)
      app = planner!(view)
      verb!(view, app, :request, rename(digest, "must-not-run-after-expiry", 66))
      assert %{"request" => id} = answer!(view, app, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [{:request_expired, id}, layer_event(view, "request_approve", prompt_id)])

      assert answer!(view, app, "decided") ==
               %{"call" => 66, "outcome" => "cancelled", "reason" => "expired"}

      _ = render(view)
      assert name_of(ctx, digest.id) == "digest"
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      refute has_element?(view, prompt())
    end

    test "an approval queued behind a refusal performs nothing", %{
      conn: conn,
      ctx: ctx,
      digest: digest
    } do
      view = shell!(conn)
      app = planner!(view)
      verb!(view, app, :request, rename(digest, "must-not-run-after-refusal", 67))
      assert %{"call" => 67} = answer!(view, app, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [
        layer_event(view, "request_refuse", prompt_id),
        layer_event(view, "request_approve", prompt_id)
      ])

      assert answer!(view, app, "decided") ==
               %{"call" => 67, "outcome" => "refused", "reason" => "declined"}

      _ = render(view)
      assert name_of(ctx, digest.id) == "digest"
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
    end

    test "two approvals of one request run it once, and expiry behind them acts on nothing", %{
      conn: conn,
      ctx: ctx,
      digest: digest
    } do
      view = shell!(conn)
      app = planner!(view)
      verb!(view, app, :request, rename(digest, "approved-once", 68))
      assert %{"request" => id} = answer!(view, app, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [
        layer_event(view, "request_approve", prompt_id),
        layer_event(view, "request_approve", prompt_id),
        {:request_expired, id}
      ])

      assert answer!(view, app, "decided") == %{"call" => 68, "outcome" => "approved"}
      _ = render(view)
      assert name_of(ctx, digest.id) == "approved-once"
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
    end

    # A request whose approved call needs the person's fresh confirmation:
    # an entry rebound to disclose its value. Approved, it waits for the
    # proof, still listed in the person's attention and told nothing yet.
    defp confirming!(conn, ctx, user, call) do
      Sanctum.TestContext.passkey!(user.user_id)
      person = %{ctx | user_id: user.user_id}

      params = %{
        name: "rebound-#{call}",
        kind: "api_key",
        fields: %{"API_KEY" => "not-a-real-secret"},
        destination: %{hosts: ["api.example.com"]},
        disclose: false
      }

      entering =
        Sanctum.TestContext.confirmed_change(person, "vault.create", params, params.name)

      {:ok, entry} = Sanctum.Vault.create(entering, params)
      view = shell!(conn)
      app = planner!(view)

      rebind = %{
        "operation" => "vault.rebind",
        "args" => %{"id" => entry.id, "disclose" => true},
        "call" => call
      }

      verb!(view, app, :request, rebind)
      assert %{"call" => ^call, "request" => id} = answer!(view, app, "requested")
      click!(view, "request-approve")

      assert {:ok, [%{ref: ref}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

      wait_until(fn -> render(view) =~ ~s(data-ref="#{ref}") end, 2_000, "the waiting record")
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{id: ^id}] = waiting(ctx, user)
      %{view: view, app: app, id: id, ref: ref, person: person, entry: entry}
    end

    defp attach_only?(person, entry_id) do
      {:ok, entries} = Sanctum.Vault.list(person)
      Enum.find(entries, &(&1.id == entry_id)).attach_only
    end

    defp request_ended!(view) do
      wait_until(
        fn ->
          _ = render(view)
          assigns(view).requests == %{}
        end,
        2_000,
        "the request to end"
      )
    end

    test "a cancelled fresh confirmation also ends the frame request",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, app: app, id: id, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 69)

      assert {:ok, _cancelled} =
               PrismWeb.Ops.call_tool(assigns(view).context, "confirmation.cancel", %{
                 "ref" => ref
               })

      request_ended!(view)
      assert answer!(view, app, "decided") == %{"call" => 69, "outcome" => "cancelled"}
      assert waiting(ctx, user) == []

      send(view.pid, {:request_expired, id})
      _ = render(view)
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert attach_only?(person, entry.id)
    end

    test "approved, put away while its proof waits, then proven elsewhere: it runs",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, app: app, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 77)

      click!(view, "prompt-close")
      _ = render(view)
      refute has_element?(view, prompt())
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{}] = waiting(ctx, user)

      Sanctum.TestContext.prove!(person, ref)
      request_ended!(view)
      assert answer!(view, app, "decided") == %{"call" => 77, "outcome" => "approved"}
      assert waiting(ctx, user) == []
      refute attach_only?(person, entry.id)
    end

    test "a fresh confirmation proven after the request's own expiry runs it, approved once",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, app: app, id: id, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 70)

      send(view.pid, {:request_expired, id})
      _ = render(view)
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{id: ^id}] = waiting(ctx, user)

      Sanctum.TestContext.prove!(person, ref)
      request_ended!(view)
      assert answer!(view, app, "decided") == %{"call" => 70, "outcome" => "approved"}
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert waiting(ctx, user) == []
      refute attach_only?(person, entry.id)
    end

    test "a fresh confirmation that expires cancels the request expired",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, app: app, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 71)

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer-desktop",
        expire: ref
      )

      request_ended!(view)

      assert answer!(view, app, "decided") ==
               %{"call" => 71, "outcome" => "cancelled", "reason" => "expired"}

      assert waiting(ctx, user) == []
      assert attach_only?(person, entry.id)
    end

    # The panel's expiry is sent once: it ends the panel and the request's
    # entry whether or not the context could be checked again then. (The
    # view itself takes no message while its check cannot answer, so the
    # frame is told nothing until it can.)
    test "a fresh confirmation that expires while the context cannot be checked still ends it",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, ref: ref, person: person, entry: entry} = confirming!(conn, ctx, user, 72)

      # The context is stale and the store cannot answer: `check/1` is
      # `{:error, :unavailable}`, and a guarded callback runs nothing.
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 0)
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")
      assert {:error, :unavailable} = CyfrWeb.ContextGuard.check(assigns(view).context)

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer-desktop",
        expire: ref
      )

      assert has_element?(
               view,
               ~s([data-test="confirmation"][data-ref="#{ref}"] [data-status="expired"])
             )

      assert waiting(ctx, user) == []
      assert attach_only?(person, entry.id)
    end

    # A message from the frame naming `verb`, a verb of the wire's or not,
    # as its bridge forwards it.
    defp message!(view, frame_id, verb, args) do
      message = %{Prima.TinctureWire.shell_message(:ready, frame_id) | "verb" => verb}

      render_hook(view, "frame_verb", %{
        "frame" => frame_id,
        "message" => Map.put(message, "args", args)
      })
    end

    test "a canvas's request, for an operation or a grant, runs nothing, raises no card and is " <>
           "answered nothing, and its press and grant are no verbs; an app's operation is asked, " <>
           "and its grant, no request, is dropped with nothing asked",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      app!(ctx, "atlas")
      grant = &%{"operation" => "grant", "args" => %{"ref" => "t:local.atlas"}, "call" => &1}
      view = shell!(conn)
      main = canvas(view).id
      handshake!(view, main)

      # From the canvas shown live.
      verb!(view, main, :request, rename(digest, "from-the-canvas", 26))
      verb!(view, main, :request, grant.(27))
      message!(view, main, "press", %{"control" => "rename", "call" => 28})

      message!(view, main, "press", %{
        "binding" => "feed_01a09fee-2e4f-7a5b-9c6d-7e8f9a0b1c2d",
        "action" => "refresh"
      })

      message!(view, main, "grant", %{"ref" => "t:local.atlas"})

      _ = render(view)
      assert dropped(view) == 5
      refute_push_event(view, "canvas_answer", %{frame: ^main})
      refute has_element?(view, prompt())
      assert assigns(view).requests == %{}
      assert waiting(ctx, user) == []
      assert name_of(ctx, digest.id) == "digest"
      assert %{state: :live} = canvas(view)

      # The same two from an app the person sees: the operation is asked;
      # the grant, which the wire names no request, is dropped and asks
      # nothing.
      app = planner!(view)
      verb!(view, app, :request, rename(digest, "from-the-app", 29))
      assert %{"call" => 29} = answer!(view, app, "requested")
      assert has_element?(view, ~s([data-test="request-asker"]), "planner")
      click!(view, "request-refuse")
      assert %{"call" => 29, "outcome" => "refused"} = answer!(view, app, "decided")

      verb!(view, app, :request, grant.(30))
      _ = render(view)
      assert dropped(view) == 6
      refute_push_event(view, "canvas_answer", %{frame: ^app})

      refute has_element?(view, prompt())
      assert waiting(ctx, user) == []
    end

    test "approved, runs under the asking app's thread and tincture, so the run it starts is the app's",
         %{conn: conn} do
      Process.register(self(), :shell_frame_probe)

      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        app = planner!(view)

        verb!(view, app, :request, %{
          "operation" => "frame_probe.approve",
          "args" => %{"note" => "planner"},
          "call" => 25
        })

        assert %{"call" => 25} = answer!(view, app, "requested")
        click!(view, "request-approve")
        assert answer!(view, app, "decided") == %{"call" => 25, "outcome" => "approved"}

        # An app's row is bound to no thread.
        assert_receive {:framed, :unbound, %{publisher: "local", name: "planner"}, "planner"}
        assert_receive {:run_caller, "planner", {:tincture, "local.planner"}}
      end)
    end

    test "a request whose frame leaves is withdrawn, told nowhere",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      app = planner!(view)

      verb!(view, app, :request, rename(digest, "orphan", 23))
      assert %{"call" => 23} = answer!(view, app, "requested")

      render_hook(view, "frame_close", %{"frame" => app})
      _ = render(view)

      refute has_element?(view, prompt())
      assert assigns(view).requests == %{}
      assert waiting(ctx, user) == []
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
    end
  end

  # ---- the chrome -----------------------------------------------------------------

  describe "the chrome" do
    @chrome """
    :root {
      --chrome-ground: #f4f1ea;
      --chrome-surface: #ffffff;
      --chrome-ink: #1d1b16;
      --chrome-accent: #8a3b12;
      --chrome-radius: 4px;
      --chrome-controls: left;
    }
    """

    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "styled", %{"chrome" => "chrome.css"}, [{"chrome.css", @chrome}])
      desktop!(ctx, "plain", %{"data" => ["runs.changes"]})

      layout!(user, athanor, "t:local.styled", "t:local.plain")
      :ok
    end

    test "the visible desktop's tokens are worn while it is shown, and Prism's default otherwise",
         %{conn: conn, ctx: ctx, user: user} do
      work = workspace!(ctx, user, "Work")
      view = shell!(conn)

      assert_push_event(view, "chrome", %{chrome: chrome})

      assert chrome == %{
               "colours" => %{
                 "ground" => "#f4f1ea",
                 "surface" => "#ffffff",
                 "ink" => "#1d1b16",
                 "accent" => "#8a3b12"
               },
               "lengths" => %{"radius" => 4},
               "keywords" => %{"controls" => "left"}
             }

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work.id})
      assert_push_event(view, "chrome", %{chrome: nil})

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      assert_push_event(view, "chrome", %{chrome: ^chrome})
    end

    test "a full app over the desktop, the picker's launch among them, takes the chrome off until it closes",
         %{conn: conn, ctx: ctx} do
      app!(ctx, "notes")
      view = shell!(conn)
      assert_push_event(view, "chrome", %{chrome: %{}})

      verb!(view, canvas(view).id, :open, %{"ref" => "t:local.notes"})
      app = Frames.get(frames(view), {:app, "daily", "t:local.notes"})
      render_hook(view, "frame_full", %{"frame" => app.id})
      assert_push_event(view, "chrome", %{chrome: nil})

      render_hook(view, "frame_close", %{"frame" => app.id})
      assert_push_event(view, "chrome", %{chrome: %{"lengths" => %{"radius" => 4}}})
    end

    test "a desktop that falls back wears Prism's default", %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      assert_push_event(view, "chrome", %{chrome: %{}})

      verb!(view, main, :failed, %{"stage" => "load"})
      assert_push_event(view, "chrome", %{chrome: nil})
      assert Map.has_key?(assigns(view).fallbacks, "daily")
    end
  end

  # ---- settings, open --------------------------------------------------------------

  describe "settings and open" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      app!(ctx, "run-view", %{"subjects" => ["run"]})
      app!(ctx, "plain-view")
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "under one of CYFR's pages the canvas is not shown: its settings and open move nothing, the open told cancelled, naming no reason; on the desktop's own address each runs",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      verb!(view, main, :settings, %{"page" => "schedules"})
      verb!(view, main, :open, %{"ref" => "t:local.plain-view", "call" => 1})

      assert answer!(view, main, "opened") == %{"call" => 1, "outcome" => "cancelled"}
      refute_push_event(view, "navigate", _)
      assert Frames.get(frames(view), {:app, "daily", "t:local.plain-view"}) == nil
      assert dropped(view) == 2

      render_hook(view, "page_shown", %{"path" => "/a/@me"})
      verb!(view, main, :settings, %{"page" => "schedules"})
      verb!(view, main, :open, %{"ref" => "t:local.plain-view", "call" => 2})

      assert answer!(view, main, "opened") == %{"call" => 2, "outcome" => "opened"}
      assert_push_event(view, "navigate", %{to: _})
      assert dropped(view) == 2
    end

    test "settings opens a page from Prism's own list over the desktop, the canvas still held, and nothing else",
         %{conn: conn, athanor: athanor} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :settings, %{"page" => "no_such_page"})
      assert dropped(view) == 1
      refute_push_event(view, "navigate", _)

      verb!(view, main, :settings, %{"page" => "schedules"})
      to = "/a/#{Sanctum.Tenancy.Athanors.route_slug(athanor)}/schedules"
      assert_push_event(view, "navigate", %{to: ^to})

      # A part of a page has a key too, one every link to it goes by: a
      # button made while it was a page of its own opens it still.
      verb!(view, main, :settings, %{"page" => "aqua_tools"})
      to = "/a/#{Sanctum.Tenancy.Athanors.route_slug(athanor)}/aqua#aqua-permissions"
      assert_push_event(view, "navigate", %{to: ^to})
      assert dropped(view) == 1

      # The page moves under the desktop's own hook; the desktop stays, its
      # canvas held and live.
      assert Process.alive?(view.pid)
      assert %{id: ^main, state: :live} = canvas(view)
    end

    test "settings of executions with a run opens the page at that run; another page opens at its top",
         %{conn: conn, athanor: athanor} do
      view = shell!(conn)
      main = canvas(view).id
      slug = Sanctum.Tenancy.Athanors.route_slug(athanor)

      verb!(view, main, :settings, %{"page" => "executions", "ref" => "exec_0190f3a2"})
      to = "/a/#{slug}/executions?id=exec_0190f3a2"
      assert_push_event(view, "navigate", %{to: ^to})

      verb!(view, main, :settings, %{"page" => "schedules", "ref" => "sched_1"})
      to = "/a/#{slug}/schedules"
      assert_push_event(view, "navigate", %{to: ^to})
    end

    test "settings of aqua, an approval's destination, opens Aqua's panel in place",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      panel = find_live_child(view, "aqua-panel")
      render(panel)
      _ = render(view)
      refute has_element?(panel, "#aqua-panel-sheet")

      verb!(view, main, :settings, %{"page" => "aqua"})
      _ = render(view)

      assert has_element?(panel, "#aqua-panel-sheet")
      refute_push_event(view, "navigate", _)
      assert %{id: ^main, state: :live} = canvas(view)
    end

    test "settings of chat turns the strip to the person's chats while no External thread is " <>
           "picked, and opens no panel",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      panel = find_live_child(view, "aqua-panel")
      # The panel has reported in once it rendered connected.
      render(panel)
      _ = render(view)
      refute find_live_child(view, "chat-overlay")
      refute has_element?(panel, "#aqua-panel-sheet")

      verb!(view, main, :settings, %{"page" => "chat"})
      _ = render(view)

      wait_until(
        fn -> has_element?(panel, ~s(#aqua-strip-chats[aria-selected="true"])) end,
        5_000,
        "the strip at the chats"
      )

      assert_push_event(panel, "aqua:strip", %{})
      refute has_element?(panel, "#aqua-panel-sheet")
      refute_push_event(view, "navigate", _)
      assert %{id: ^main, state: :live} = canvas(view)
    end

    test "settings of aqua or chat with a ref picks that thread: the panel opens on the tab asked, " <>
           "an own thread and a shared one alike",
         %{conn: conn, ctx: ctx, user: user} do
      {:ok, plans} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

      {:ok, theirs} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          user.user_id,
          "Shared, not Aqua's"
        )

      view = shell!(conn)
      main = canvas(view).id
      panel = find_live_child(view, "aqua-panel")
      render(panel)
      _ = render(view)

      # A daily thread of the person's is picked as the daily thread's
      # canvas, the panel on that day.
      verb!(view, main, :settings, %{"page" => "aqua", "ref" => plans.id})
      picked!(view, "daily")
      assert %{id: id} = :sys.get_state(panel.pid).socket.assigns.thread
      assert id == plans.id
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))

      # A shared thread is picked on its Aqua tab where the panel once fell
      # back to today's.
      verb!(view, main, :settings, %{"page" => "aqua", "ref" => theirs.id})
      picked!(view, theirs.id)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))

      # A shared pick draws the thread's own canvas and hides the daily
      # thread's, whose verbs then move nothing: the daily thread is shown
      # again (`{:show_thread, subject}`, the panel's ask) before its canvas
      # asks for the chat.
      send(view.pid, {:show_thread, "daily"})
      picked!(view, "daily")

      verb!(view, main, :settings, %{"page" => "chat", "ref" => theirs.id})
      _ = render(view)

      wait_until(
        fn -> has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"])) end,
        5_000,
        "the panel's chat tab"
      )

      assert assigns(view).shown == theirs.id
    end

    test "settings sends the panel the tab and the thread it names, and the threads key its list",
         %{conn: conn, user: user} do
      {:ok, team} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), user.user_id, "Team")

      view = shell!(conn)
      main = canvas(view).id
      render(find_live_child(view, "aqua-panel"))
      # This test's process stands in for the panel.
      send(view.pid, {:aqua_panel, self()})
      _ = render(view)

      for {page, ref, tab} <- [
            {"aqua", nil, :aqua},
            {"chat", nil, :chat},
            {"aqua", team.id, :aqua},
            {"chat", team.id, :chat},
            {"threads", team.id, :list}
          ] do
        verb!(
          view,
          main,
          :settings,
          if(ref, do: %{"page" => page, "ref" => ref}, else: %{"page" => page})
        )

        assert_receive {:open, ^tab, ^ref}
      end
    end

    test "settings of aqua at a workspace thread shows its canvas, the address names it, and the panel opens on it; a card's id names no thread",
         %{conn: conn, ctx: ctx, user: user} do
      workspace = workspace!(ctx, user, "Moon report")
      [%{id: card}] = workspace_card!(ctx, user, workspace, "Ship it?")
      view = shell!(conn)
      main = canvas(view).id
      panel = find_live_child(view, "aqua-panel")
      render(panel)
      _ = render(view)

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      to =
        PrismWeb.DesktopLive.thread_path(
          Sanctum.Tenancy.Athanors.route_slug(athanor),
          workspace.id
        )

      verb!(view, main, :settings, %{"page" => "aqua", "ref" => workspace.id})
      _ = render(view)

      assert_push_event(view, "navigate", %{to: ^to, replace: true})
      assert Frames.visible_canvas(frames(view)) == workspace.id
      assert has_element?(panel, "#aqua-panel-sheet")
      assert %{id: id} = :sys.get_state(panel.pid).socket.assigns.thread
      assert id == workspace.id

      # A card's id, from the daily thread's canvas, is no thread: the
      # screen stays.
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      main = canvas(view).id
      verb!(view, main, :settings, %{"page" => "aqua", "ref" => card})
      _ = render(view)
      assert Frames.visible_canvas(frames(view)) == "daily"
    end

    test "a press on the thread shown, from a page over its canvas, moves the page to its " <>
           "address, and with no page over it moves nothing",
         %{conn: conn, ctx: ctx, user: user} do
      workspace = workspace!(ctx, user, "Moon report")
      view = shell!(conn)
      panel = find_live_child(view, "aqua-panel")
      render(panel)

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      to =
        PrismWeb.DesktopLive.thread_path(
          Sanctum.Tenancy.Athanors.route_slug(athanor),
          workspace.id
        )

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => workspace.id})
      assert Frames.visible_canvas(frames(view)) == workspace.id

      # No page over the canvas: the thread shown asked again moves nothing.
      send(view.pid, {:show_thread, workspace.id})
      _ = render(view)
      refute_push_event(view, "navigate", %{to: _})

      # Settings over the canvas: the same press closes it on the canvas,
      # a new entry in the history, so Back opens Settings again.
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      send(view.pid, {:show_thread, workspace.id})
      _ = render(view)
      assert_push_event(view, "navigate", move)
      assert Map.delete(move, :move) == %{to: to}
      assert Frames.visible_canvas(frames(view)) == workspace.id
    end

    test "a page's close or the brand, over a workspace thread's canvas, moves the page to " <>
           "that thread's address, the daily thread's to its own, and with no page moves nothing",
         %{conn: conn, ctx: ctx, user: user} do
      workspace = workspace!(ctx, user, "Moon report")
      view = shell!(conn)

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      here = PrismWeb.DesktopLive.thread_path(route, workspace.id)
      today = PrismWeb.DesktopLive.thread_path(route, "daily")

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => workspace.id})
      assert Frames.visible_canvas(frames(view)) == workspace.id

      # No page over the canvas: the brand moves nothing.
      render_hook(view, "show_canvas", %{})
      refute_push_event(view, "navigate", %{to: _})

      # Settings over the workspace thread's canvas: its close lands on that
      # thread's address, so a reload shows it, as a new entry in the
      # history, so Back opens Settings again.
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      render_hook(view, "show_canvas", %{})
      assert_push_event(view, "navigate", move)
      assert Map.delete(move, :move) == %{to: here}
      assert Frames.visible_canvas(frames(view)) == workspace.id

      # An app named by the desktop's address over the workspace thread's
      # canvas: the address put in the named one's place is that thread's.
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "nobody"})
      assert_reply(view, %{desktop: ^here})

      # Over the daily thread's canvas, the daily thread's.
      render_hook(view, "page_shown", %{"path" => "/a/@me"})
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      render_hook(view, "show_canvas", %{})
      assert_push_event(view, "navigate", move)
      assert Map.delete(move, :move) == %{to: today}
      assert Frames.visible_canvas(frames(view)) == "daily"
    end

    # The page's history entry keeps the workspace thread shown, as this
    # view tells its hook (`thread_shown`), and the hook hands it back,
    # `held`, when the shell begins under a page, at a reload or a rejoin.
    test "a shell begun under a page shows the thread the page's entry held, tells its hook " <>
           "each thread shown, and the page's close leaves that thread's address",
         %{conn: conn, ctx: ctx, user: user} do
      workspace = workspace!(ctx, user, "Moon report")
      id = workspace.id

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      settings = PrismWeb.Focus.path(route, "/settings")
      here = PrismWeb.DesktopLive.thread_path(route, id)

      view = shell!(put_connect_params(conn, %{"_path" => settings}))
      assert Frames.visible_canvas(frames(view)) == "daily"
      assert_push_event(view, "thread_shown", %{canvas: nil})

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => id, "first" => true, "held" => true})
      assert Frames.visible_canvas(frames(view)) == id
      assert_push_event(view, "thread_shown", %{canvas: ^id})
      refute_push_event(view, "navigate", %{to: _})

      render_hook(view, "show_canvas", %{})
      assert_push_event(view, "navigate", move)
      assert Map.delete(move, :move) == %{to: here}
    end

    test "a held thread is taken under a page alone, and one refused there changes nothing " <>
           "and says nothing",
         %{conn: conn, ctx: ctx, user: user} do
      workspace = workspace!(ctx, user, "Moon report")

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

      route = Sanctum.Tenancy.Athanors.route_slug(athanor)

      # On the desktop's own address, which names its own thread: nothing.
      view = shell!(put_connect_params(conn, %{"_path" => PrismWeb.DesktopLive.path(route)}))
      held = %{"canvas" => workspace.id, "first" => true, "held" => true}
      Cyfr.Test.ShellAddress.address(view, held)
      assert Frames.visible_canvas(frames(view)) == "daily"

      # Under a page, a thread the lookup refuses (none of the person's):
      # the page stays over the daily canvas, with no word and no move.
      view = shell!(put_connect_params(conn, %{"_path" => PrismWeb.Focus.path(route, "/files")}))
      missing = Prima.UUID7.generate_id("thread")
      html = Cyfr.Test.ShellAddress.address(view, %{held | "canvas" => missing})
      assert Frames.visible_canvas(frames(view)) == "daily"
      refute html =~ "This workspace thread is not here."
      refute_push_event(view, "navigate", %{to: _})
    end

    test "the desktop keeps the zone the browser reports as the person's, and one that is no zone leaves it",
         %{conn: conn, user: user} do
      zone = fn ->
        {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)
        Sanctum.Tenancy.Users.prefs(row)["time_zone"]
      end

      assert zone.() == nil
      shell!(put_connect_params(conn, %{"time_zone" => "Asia/Singapore"}))
      assert zone.() == "Asia/Singapore"

      shell!(put_connect_params(conn, %{"time_zone" => "Not/A_Zone"}))
      assert zone.() == "Asia/Singapore"

      shell!(conn)
      assert zone.() == "Asia/Singapore"
    end

    # C5: a canvas's times are on the clock of the screen it stands on, as
    # the messages beside it are: another screen's zone reaches neither the
    # canvases open here nor one opened after. The one day is the thread's.
    test "another screen's zone leaves this one's canvases on this one's clock",
         %{conn: conn} do
      laptop = shell!(put_connect_params(conn, %{"time_zone" => "Europe/Berlin"}))
      phone = shell!(put_connect_params(conn, %{"time_zone" => "Pacific/Auckland"}))

      refute_push_event(laptop, "canvas_appearance", _, 100)
      zone = fn view -> handshake!(view, canvas(view).id)["canvas"]["appearance"]["time_zone"] end
      assert zone.(laptop) == "Europe/Berlin"
      assert zone.(phone) == "Pacific/Auckland"
    end

    # Light or dark, as a canvas is told it: the person's own choice where
    # they made one, else what their browser says the system shows; and a
    # change of either reaches the canvases that are open, with the chosen
    # one on the desktop's own element for the stylesheet to read.
    test "a canvas is told light or dark: the person's choice, else the system's, and each change of it",
         %{conn: conn, ctx: ctx, user: user} do
      mode = fn view -> handshake!(view, canvas(view).id)["canvas"]["appearance"]["mode"] end

      choose = fn choice ->
        {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

        {:ok, _} =
          Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{
            "appearance" => choice
          })

        actor = Sanctum.Context.actor(ctx)
        payload = Cyfr.Bus.LayoutPublished.new(actor, user.user_id, :prefs)
        :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.layouts(actor, user.user_id), payload)
      end

      # Left to the system: what the browser reports, dark where it says nothing.
      assert mode.(shell!(conn)) == "dark"
      view = shell!(put_connect_params(conn, %{"scheme" => "light"}))
      assert mode.(view) == "light"
      refute has_element?(view, "#shell[data-theme]")

      # The system moves while the page is open.
      render_hook(view, "scheme", %{"scheme" => "dark"})

      assert_push_event(
        view,
        "canvas_appearance",
        %{appearance: %{"mode" => "dark", "accent" => "#187d75"}},
        2_000
      )

      # The person chooses Light on any of their screens: it wins over the system.
      choose.("light")

      assert_push_event(
        view,
        "canvas_appearance",
        %{appearance: %{"mode" => "light", "accent" => "#0b655f"}},
        2_000
      )

      assert has_element?(view, ~s(#shell[data-theme="light"]))
      render_hook(view, "scheme", %{"scheme" => "dark"})
      refute_push_event(view, "canvas_appearance", _, 100)
      # And on a screen opened since, whatever its system shows.
      assert mode.(shell!(put_connect_params(conn, %{"scheme" => "dark"}))) == "light"

      # Back to the system's.
      choose.(nil)
      assert_push_event(view, "canvas_appearance", %{appearance: %{"mode" => "dark"}}, 2_000)
      refute has_element?(view, "#shell[data-theme]")
    end

    test "the desktop keeps the language the browser reports as the person's, and one that is no tag leaves it",
         %{conn: conn, user: user} do
      locale = fn ->
        {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)
        Sanctum.Tenancy.Users.prefs(row)["locale"]
      end

      assert locale.() == nil
      shell!(put_connect_params(conn, %{"locale" => "de-DE", "time_zone" => "Asia/Kolkata"}))
      assert locale.() == "de-DE"

      shell!(put_connect_params(conn, %{"locale" => "de_DE"}))
      assert locale.() == "de-DE"

      shell!(conn)
      assert locale.() == "de-DE"
    end

    test "settings of chat with a ref opens the panel's chat tab at that shared thread, read under the person's seat",
         %{conn: conn, user: user} do
      {:ok, plans} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          user.user_id,
          "Plans together"
        )

      stranger = test_user()

      {:ok, theirs} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          stranger.user_id,
          "Not yours"
        )

      view = shell!(conn)
      main = canvas(view).id
      panel = find_live_child(view, "aqua-panel")
      render(panel)
      _ = render(view)

      verb!(view, main, :settings, %{"page" => "chat", "ref" => plans.id})
      picked!(view, plans.id)

      wait_until(
        fn -> has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"])) end,
        5_000,
        "the panel's chat tab"
      )

      # One the person holds no seat in is no pick of theirs: the screen
      # stays on the thread picked, and nothing of it is drawn.
      verb!(view, main, :settings, %{"page" => "chat", "ref" => theirs.id})
      _ = render(panel)
      _ = render(view)
      assert assigns(view).shown == plans.id
      refute render(panel) =~ "Not yours"
    end

    test "open carries a subject of a kind the app declares to its handshake, and refuses any other, saying why only to a frame told the tincture",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      subject = %{"kind" => "run", "id" => "exec_0190f3a2"}

      # The canvas is told `installed` with its open, so it lists the app.
      handshake!(view, main)

      verb!(view, main, :open, %{
        "ref" => "t:local.plain-view",
        "subject" => subject,
        "call" => 7
      })

      assert dropped(view) == 1
      refute Frames.get(frames(view), {:app, "daily", "t:local.plain-view"})

      assert answer!(view, main, "opened") ==
               %{"call" => 7, "outcome" => "refused", "reason" => "invalid_argument"}

      verb!(view, main, :open, %{"ref" => "t:local.run-view", "subject" => subject})
      app = Frames.get(frames(view), {:app, "daily", "t:local.run-view"})
      assert app.subject == subject
      assert handshake!(view, app.id)["subject"] == subject

      # An app's own open is answered too, under its call. An app is told
      # no list of tinctures, so a subject it names that the tincture does
      # not take is refused as a tincture not listed is: the refusal tells
      # it nothing about what is installed.
      app_id = app.id

      verb!(view, app_id, :open, %{
        "ref" => "t:local.plain-view",
        "subject" => subject,
        "call" => 8
      })

      assert answer!(view, app_id, "opened") ==
               %{"call" => 8, "outcome" => "refused", "reason" => "not_found"}

      verb!(view, app_id, :open, %{"ref" => "t:local.nobody", "call" => 9})

      assert answer!(view, app_id, "opened") ==
               %{"call" => 9, "outcome" => "refused", "reason" => "not_found"}

      verb!(view, app_id, :open, %{"ref" => "t:local.plain-view", "call" => 10})
      assert answer!(view, app_id, "opened") == %{"call" => 10, "outcome" => "opened"}
    end

    test "opening an existing app on another subject delivers the new subject", %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      first = %{"kind" => "run", "id" => "exec_first"}
      second = %{"kind" => "run", "id" => "exec_second"}

      verb!(view, main, :open, %{"ref" => "t:local.run-view", "subject" => first})
      opened = Frames.get(frames(view), {:app, "daily", "t:local.run-view"})
      assert handshake!(view, opened.id)["subject"] == first

      verb!(view, main, :open, %{"ref" => "t:local.run-view", "subject" => second})
      current = Frames.get(frames(view), {:app, "daily", "t:local.run-view"})

      # The same frame, told the new subject through its bridge.
      assert current.id == opened.id
      assert current.subject == second
      opened_id = opened.id
      assert_push_event(view, "frame_subject", %{frame: ^opened_id, subject: ^second})
    end
  end

  # The person's preferences are written by the shell's `prefs` verb
  # alone: the store's one writer is the Compendium domain's, whose one
  # caller is the shell.
  test "the preferences are written only through the shell's prefs verb" do
    root = Path.expand("../../../../..", __DIR__)

    callers = fn pattern ->
      for path <- Path.wildcard(Path.join(root, "apps/*/lib/**/*.ex")),
          File.read!(path) =~ pattern,
          do: Path.relative_to(path, root)
    end

    assert callers.(~r/CanvasPrefs\.write\b/) == ["apps/cyfr/lib/compendium/desktop.ex"]

    assert callers.(~r/\bput_desktop_prefs\b/) |> Enum.sort() ==
             ["apps/cyfr/lib/compendium.ex", "apps/cyfr/lib/prism_web/live/shell_live.ex"]

    # The positive control: the scan reads the tree.
    assert "apps/cyfr/lib/prism_web/live/shell_live.ex" in callers.(
             ~r/defmodule PrismWeb\.ShellLive/
           )
  end
end
