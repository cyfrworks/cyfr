# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellDesktopTest do
  @moduledoc """
  What the shell does for a desktop beyond showing it: its handshake hands
  it the person's preferences, the screen's appearance and the person's
  name; one input of the person's carries one verb; a declared control
  runs through the gate as the person, its pick checked against the
  stream's current state, and its outcome is told to the desktop, or asks
  the person first; a frame's request asks the person above every frame
  on CYFR's preview and runs only once they approve it; a write
  of its preferences goes over the revision the frame holds, a stale one
  answered with the current document; the visible desktop's chrome is
  worn and taken off; `ask` opens Aqua's panel with Prism's sentence;
  `settings` opens one of Prism's pages; and `open` carries a subject the
  app declares.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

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

    Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:local.#{name}")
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
    lay!(ctx, name, "1.0.0", Map.merge(%{"entry" => "index.html"}, tincture), [
      {"index.html", "<html><head></head><body>#{name}</body></html>"}
    ])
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
          content: title,
          payload: %{"ask" => title}
        },
        pointer: %{author: user.user_id, sent_by: "person", content: title, payload: %{}},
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
      authenticated: true
    )
  end

  defp schedule!(ctx, user, name) do
    {:ok, schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: user.user_id,
        athanor_id: ctx.athanor_id,
        name: name,
        cron_expression: "0 3 * * *",
        reference: "r:local.#{name}",
        resolved_reference: "r:local.#{name}:1.0.0",
        profile_id: "prof-#{name}",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    schedule
  end

  defp status(ctx, id) do
    {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)
    row.status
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
  defp frames(view), do: assigns(view).frames
  defp canvas(view, subject \\ "daily"), do: Frames.get(frames(view), {:canvas, subject})
  defp dropped(view), do: Frames.dropped(frames(view))

  defp handshake!(view, frame_id) do
    render_hook(view, "frame_handshake", %{"frame" => frame_id})
    assert_reply(view, %{"credential" => _} = reply)
    reply
  end

  # A verb of the canvas's as its bridge forwards it: a person's verb with
  # the ordinal of a fresh input, unless `input` names one.
  defp verb!(view, frame_id, verb, args, input \\ :fresh) do
    input = if input == :fresh, do: System.unique_integer([:positive, :monotonic]), else: input
    args = with_call(verb, args)

    payload =
      %{"frame" => frame_id, "message" => Prima.TinctureWire.shell_message(verb, frame_id, args)}

    render_hook(
      view,
      "frame_verb",
      if(input, do: Map.put(payload, "input", input), else: payload)
    )
  end

  # A press of a control and a write carry the call number their answer
  # carries back, as the SDK sends them.
  defp with_call(:open, args), do: Map.put_new(args, "call", next_call())
  defp with_call(:press, %{"control" => _} = args), do: Map.put_new(args, "call", next_call())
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

      assert block["appearance"] == Prism.Appearance.block(%{})
      assert Map.keys(block["person"]) == ["name"]

      # Never the person's email or id.
      encoded = Jason.encode!(block)
      refute encoded =~ user.user_id
      if is_binary(user.email), do: refute(encoded =~ user.email)
    end
  end

  # ---- one input, one verb -------------------------------------------------------

  describe "one input of the person's" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "carries one verb: a second with the same input, or one with none, is dropped and told it did not run",
         %{conn: conn, ctx: ctx, user: user} do
      view = shell!(conn)
      main = canvas(view).id
      handshake!(view, main)
      write = %{"document" => %{"widgets" => %{"apps" => %{"on" => false}}}}

      verb!(view, main, :prefs, write, 41)
      assert %{"outcome" => "saved", "revision" => 1} = answer!(view, main, "prefs")

      # The same input again, and an earlier one.
      verb!(view, main, :prefs, write, 41)
      assert %{"outcome" => "cancelled", "revision" => 1} = answer!(view, main, "prefs")
      verb!(view, main, :prefs, write, 40)
      assert %{"outcome" => "cancelled"} = answer!(view, main, "prefs")

      # No input at all.
      verb!(view, main, :prefs, write, nil)
      assert %{"outcome" => "cancelled"} = answer!(view, main, "prefs")

      assert dropped(view) == 3
      assert {_document, 1} = stored(ctx, user, "markets")

      # A new input carries the next.
      verb!(view, main, :prefs, write, 42)
      assert %{"outcome" => "saved", "revision" => 2} = answer!(view, main, "prefs")
    end

    test "ready and failed need none", %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :ready, %{}, nil)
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

  # ---- controls ----------------------------------------------------------------

  describe "a declared control" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      pick = %{"stream" => "schedules.changes", "field" => "/schedule_id", "arg" => "schedule_id"}

      desktop!(ctx, "markets", %{
        "data" => ["schedules.changes"],
        "controls" => [
          %{
            "id" => "pause-schedule",
            "label" => "Pause",
            "operation" => "schedule.pause",
            "pick" => pick
          },
          %{
            "id" => "pause-missing",
            "label" => "Pause",
            "operation" => "schedule.pause",
            "args" => %{"schedule_id" => "sch_nowhere"}
          },
          # An act the person approves first, whose call the schedule
          # tool's declaration does not take: refused before anyone is
          # asked.
          %{
            "id" => "make-schedule",
            "label" => "Make",
            "operation" => "schedule.create",
            "args" => %{"name" => "x"}
          }
        ]
      })

      layout!(user, athanor, "t:local.markets")
      {:ok, digest: schedule!(ctx, user, "digest"), other: schedule!(ctx, user, "other")}
    end

    test "runs through the gate as the person with a value the stream publishes now",
         %{conn: conn, ctx: ctx, digest: digest, other: other} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :press, %{
        "control" => "pause-schedule",
        "value" => digest.id,
        "call" => 7
      })

      assert answer!(view, main, "pressed") == %{
               "control" => "pause-schedule",
               "call" => 7,
               "outcome" => "accepted"
             }

      assert status(ctx, digest.id) == "paused"
      assert status(ctx, other.id) == "active"
    end

    test "refuses a value the stream does not publish, a pick without one, an undeclared or indirect control, and says why",
         %{conn: conn, ctx: ctx, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      for args <- [
            %{"control" => "pause-schedule", "value" => "sch_not_this_athanors"},
            %{"control" => "pause-schedule"},
            %{"control" => "unknown-control"},
            %{"control" => "make-schedule"},
            %{"control" => "pause-missing", "value" => digest.id}
          ] do
        verb!(view, main, :press, args)

        assert %{"outcome" => "refused", "reason" => "invalid_argument"} =
                 answer!(view, main, "pressed"),
               inspect(args)
      end

      assert status(ctx, digest.id) == "active"
      # Nothing was made either.
      assert {:ok, [_, _]} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx), kind: "schedule")
    end

    test "the gate decides what it reaches: a fixed argument naming nothing of the athanor's is refused by the gate",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :press, %{"control" => "pause-missing"})

      # The schedule tool's own refusal, classified as the gate classifies it.
      {:error, refused} =
        PrismWeb.Ops.call_tool(assigns(view).context, "schedule/pause", %{
          "schedule_id" => "sch_nowhere"
        })

      reason = Atom.to_string(Prima.Refusal.classify(refused).class)
      assert %{"outcome" => "refused", "reason" => ^reason} = answer!(view, main, "pressed")
    end

    test "pressed with no input of the person's it does not run, and is told so",
         %{conn: conn, ctx: ctx, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :press, %{"control" => "pause-schedule", "value" => digest.id}, nil)
      assert %{"outcome" => "cancelled"} = answer!(view, main, "pressed")
      assert status(ctx, digest.id) == "active"
    end
  end

  # ---- the frame a control's call comes from -------------------------------------

  # A write a canvas's control runs directly, which tells the case the
  # thread and the tincture its call's context carries and the caller a
  # run started under that context records (`Opus.Record`), and a stream
  # bound to the frame's thread whose picture names the thread it was read
  # for.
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
            "touch",
            "Tell the case the call's frame",
            [
              Arg.new("note", :string)
            ],
            kind: :write,
            planes: [:external]
          ),
          Operation.new(
            "frame_probe",
            "ask",
            "Tell the case the approved call's frame",
            [
              Arg.new("note", :string)
            ],
            kind: :execute,
            planes: [:external]
          ),
          # One of the person's own acts, which a frame may request.
          Operation.new(
            "frame_probe",
            "approve",
            "Tell the case the approved request's frame",
            [
              Arg.new("note", :string)
            ],
            kind: :write,
            planes: [:external],
            consent: :interactive
          )
        ])
      ]
    end

    @impl true
    def handle("frame_probe", ctx, %{"action" => action} = args)
        when action in ["touch", "ask", "approve"] do
      send(:shell_frame_probe, {:framed, ctx.frame_thread, ctx.frame_ref, args["note"]})
      run = Opus.Record.new(ctx, "r:local.probe:1.0.0", %{})
      send(:shell_frame_probe, {:run_caller, args["note"], run.admitted.caller})
      {:ok, %{}}
    end

    @impl true
    def streams do
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => %{"item" => %{"type" => "string"}},
          "required" => ["item"]
        })

      [
        %Prima.Provider.Stream{
          name: "framed.items",
          topic: :thread,
          projection: ["item", "revision", "at"],
          subject: ~S"\A[A-Za-z0-9_-]{1,64}\z",
          bind: :thread,
          deadline_bound: 600,
          shape: Prima.Provider.Stream.delivered(shape),
          reads: "reads the items of the thread its frame draws",
          refresh: {__MODULE__, :refresh},
          key: "item",
          stale_after: 60
        },
        %Prima.Provider.Stream{
          name: "framed.spaces",
          topic: :thread,
          projection: ["item", "revision", "at"],
          subject: ~S"\Aws_[0-9a-f]{8,64}\z",
          bind: :thread,
          deadline_bound: 600,
          shape: Prima.Provider.Stream.delivered(shape),
          reads: "reads the items of the workspace thread its frame draws",
          refresh: {__MODULE__, :refresh_space},
          key: "item",
          stale_after: 60
        }
      ]
    end

    def refresh_space(ctx, thread) do
      send(:shell_frame_probe, {:refreshed, thread})
      refresh(ctx, thread)
    end

    def refresh(_ctx, thread) do
      at = DateTime.utc_now()
      {:ok, [%{item: "seen-" <> thread, revision: DateTime.to_unix(at, :microsecond), at: at}]}
    end
  end

  describe "a control's call" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      Process.register(self(), :shell_frame_probe)

      desktop!(ctx, "framed", %{
        "data" => ["framed.items", "framed.spaces"],
        "controls" => [
          %{
            "id" => "touch",
            "label" => "Touch",
            "operation" => "frame_probe.touch",
            "args" => %{"note" => "fixed"}
          },
          %{
            "id" => "ask",
            "label" => "Ask",
            "operation" => "frame_probe.ask",
            "args" => %{"note" => "approved"}
          },
          %{
            "id" => "pick",
            "label" => "Pick",
            "operation" => "frame_probe.touch",
            "pick" => %{"stream" => "framed.items", "field" => "/item", "arg" => "note"}
          },
          %{
            "id" => "pick_space",
            "label" => "Pick a space",
            "operation" => "frame_probe.touch",
            "pick" => %{"stream" => "framed.spaces", "field" => "/item", "arg" => "note"}
          }
        ]
      })

      layout!(user, athanor, "t:local.framed")
      :ok
    end

    # The thread the shell's canvas frame is bound to, written on its
    # credential's row as a mint for that thread writes it.
    defp bind_thread!(view, thread), do: set_row!(view, thread: thread)

    defp set_row!(view, fields) do
      {1, _} =
        Arca.Repo.update_all(
          from(f in Arca.Schemas.FrameCredential, where: f.id == ^canvas(view).credential_id),
          set: fields
        )
    end

    defp pressed!(view, args) do
      main = canvas(view).id
      verb!(view, main, :press, args)
      answer!(view, main, "pressed")
    end

    test "from a frame bound to a thread carries that thread and the frame's tincture, whatever its fixed arguments say; from the daily thread's canvas, daily; from no frame, neither",
         %{conn: conn} do
      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        handshake!(view, canvas(view).id)
        reference = %{publisher: "local", name: "framed", version: "1.0.0"}

        # The daily thread's canvas is bound to it from its open.
        assert %{"outcome" => "accepted"} = pressed!(view, %{"control" => "touch"})
        assert_receive {:framed, "daily", ^reference, "fixed"}

        bind_thread!(view, "thread_x")
        assert %{"outcome" => "accepted"} = pressed!(view, %{"control" => "touch"})
        assert_receive {:framed, "thread_x", ^reference, "fixed"}

        # The person's own call, from no frame, carries neither.
        assert {:ok, _} =
                 PrismWeb.Ops.call_tool(assigns(view).context, "frame_probe/touch", %{
                   "note" => "own"
                 })

        assert_receive {:framed, nil, nil, "own"}

        # A row that no longer opens anything makes no call.
        set_row!(view, state: "revoked")
        assert %{"outcome" => "refused"} = pressed!(view, %{"control" => "touch"})
        refute_received {:framed, _thread, _reference, _note}
      end)
    end

    test "starts a run that is the frame's, while the person's own call starts the person's",
         %{conn: conn} do
      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        handshake!(view, canvas(view).id)

        assert %{"outcome" => "accepted"} = pressed!(view, %{"control" => "touch"})
        assert_receive {:run_caller, "fixed", {:tincture, "local.framed"}}

        assert {:ok, _} =
                 PrismWeb.Ops.call_tool(assigns(view).context, "frame_probe/touch", %{
                   "note" => "own"
                 })

        assert_receive {:run_caller, "own", :person}
      end)
    end

    test "that asks first, once the person approves it, carries the thread and the tincture read at the press",
         %{conn: conn} do
      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        handshake!(view, canvas(view).id)
        main = canvas(view).id
        reference = %{publisher: "local", name: "framed", version: "1.0.0"}
        bind_thread!(view, "thread_x")

        verb!(view, main, :press, %{"control" => "ask", "call" => 31})
        assert %{"call" => 31, "request" => _} = answer!(view, main, "requested")
        refute_received {:framed, _thread, _reference, _note}

        click!(view, "request-approve")
        assert answer!(view, main, "decided") == %{"call" => 31, "outcome" => "approved"}
        assert_receive {:framed, "thread_x", ^reference, "approved"}
      end)
    end

    test "with a pick reads the stream as the frame's binding sees it: another thread's value is refused",
         %{conn: conn} do
      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        handshake!(view, canvas(view).id)

        # Bound to the daily thread, the stream publishes the daily thread's.
        assert %{"outcome" => "refused", "reason" => "invalid_argument"} =
                 pressed!(view, %{"control" => "pick", "value" => "seen-thread_x"})

        bind_thread!(view, "thread_x")

        assert %{"outcome" => "refused", "reason" => "invalid_argument"} =
                 pressed!(view, %{"control" => "pick", "value" => "seen-thread_y"})

        assert %{"outcome" => "accepted"} =
                 pressed!(view, %{"control" => "pick", "value" => "seen-thread_x"})

        assert_receive {:framed, "thread_x", _reference, "seen-thread_x"}
        refute_received {:framed, _thread, _reference, _note}
      end)
    end

    test "with a pick on a stream whose subjects the frame's thread is not among is refused before the stream is read",
         %{conn: conn} do
      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        handshake!(view, canvas(view).id)
        bind_thread!(view, "daily")

        assert %{"outcome" => "refused", "reason" => "invalid_argument"} =
                 pressed!(view, %{"control" => "pick_space", "value" => "seen-daily"})

        refute_received {:refreshed, _subject}
        refute_received {:framed, _thread, _reference, _note}
      end)
    end
  end

  # ---- a frame's request --------------------------------------------------------

  describe "a request" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      pick = %{"stream" => "schedules.changes", "field" => "/schedule_id", "arg" => "schedule_id"}

      desktop!(ctx, "markets", %{
        "data" => ["schedules.changes"],
        "controls" => [
          %{
            "id" => "rename",
            "label" => "Rename",
            "operation" => "schedule.update",
            "args" => %{"name" => "renamed-by-control"},
            "pick" => pick
          }
        ]
      })

      app!(ctx, "planner")
      layout!(user, athanor, "t:local.markets")
      {:ok, digest: schedule!(ctx, user, "digest")}
    end

    defp rename(schedule, name, call),
      do: %{
        "operation" => "schedule.update",
        "args" => %{"schedule_id" => schedule.id, "name" => name},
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

    test "asks the person above every frame on CYFR's preview, naming the frame, and runs only once approved",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :request, rename(digest, "renamed", 11))
      assert %{"call" => 11, "request" => id} = answer!(view, main, "requested")
      assert Prima.TinctureWire.request_id?(id)

      assert has_element?(view, prompt())
      assert has_element?(view, ~s([data-test="request-preview"]), "schedule.update")
      assert has_element?(view, ~s([data-test="request-preview"]), "renamed")
      assert has_element?(view, ~s([data-test="request-asker"]), "markets")
      assert name_of(ctx, digest.id) == "digest"

      # The person's attention holds it while it waits.
      assert [%{kind: :grant_request, id: ^id, label: "schedule.update"}] = waiting(ctx, user)

      click!(view, "request-approve")
      assert answer!(view, main, "decided") == %{"call" => 11, "outcome" => "approved"}
      assert name_of(ctx, digest.id) == "renamed"
      refute has_element?(view, prompt())
      assert waiting(ctx, user) == []
    end

    test "refused by the person, it runs nothing and says how it ended; put away, it decides " <>
           "nothing and still waits",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :request, rename(digest, "refused", 12))
      assert %{"call" => 12} = answer!(view, main, "requested")
      click!(view, "request-refuse")

      assert answer!(view, main, "decided") ==
               %{"call" => 12, "outcome" => "refused", "reason" => "declined"}

      verb!(view, main, :request, rename(digest, "put-away", 13))
      assert %{"call" => 13, "request" => id} = answer!(view, main, "requested")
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
      main = canvas(view).id

      verb!(view, main, :request, rename(digest, "first", 14))
      assert %{"call" => 14} = answer!(view, main, "requested")

      verb!(view, main, :request, rename(digest, "second", 15))

      assert answer!(view, main, "decided") ==
               %{"call" => 15, "outcome" => "cancelled", "reason" => "busy"}

      assert map_size(assigns(view).requests) == 1
    end

    test "left undecided, it expires cancelled and its prompt is withdrawn",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :request, rename(digest, "late", 16))
      assert %{"request" => id} = answer!(view, main, "requested")

      send(view.pid, {:request_expired, id})

      assert answer!(view, main, "decided") ==
               %{"call" => 16, "outcome" => "cancelled", "reason" => "expired"}

      _ = render(view)
      refute has_element?(view, prompt())
      assert waiting(ctx, user) == []
      assert name_of(ctx, digest.id) == "digest"
    end

    test "one the request rule refuses is refused with its class, the person never asked",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :request, %{
        "operation" => "schedule.pause",
        "args" => %{"schedule_id" => digest.id},
        "call" => 17
      })

      assert answer!(view, main, "decided") ==
               %{"call" => 17, "outcome" => "refused", "reason" => "invalid_argument"}

      refute has_element?(view, prompt())
      assert assigns(view).requests == %{}
    end

    test "sent with no input of the person's it asks nothing, and is told so",
         %{conn: conn, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :request, rename(digest, "scripted", 18), nil)
      assert answer!(view, main, "decided") == %{"call" => 18, "outcome" => "cancelled"}
      refute has_element?(view, prompt())
    end

    test "the gate's refusal of the approved call decides it, and nothing is left to approve again",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      taken = schedule!(ctx, user, "taken")
      view = shell!(conn)
      main = canvas(view).id

      # A name another schedule holds: the schedule tool refuses the call.
      verb!(view, main, :request, rename(digest, "taken", 19))
      assert %{"call" => 19} = answer!(view, main, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      click!(view, "request-approve")

      assert %{"call" => 19, "outcome" => "refused", "reason" => reason} =
               answer!(view, main, "decided")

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
      main = canvas(view).id
      verb!(view, main, :request, rename(digest, "must-not-run-after-expiry", 66))
      assert %{"request" => id} = answer!(view, main, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [{:request_expired, id}, layer_event(view, "request_approve", prompt_id)])

      assert answer!(view, main, "decided") ==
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
      main = canvas(view).id
      verb!(view, main, :request, rename(digest, "must-not-run-after-refusal", 67))
      assert %{"call" => 67} = answer!(view, main, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [
        layer_event(view, "request_refuse", prompt_id),
        layer_event(view, "request_approve", prompt_id)
      ])

      assert answer!(view, main, "decided") ==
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
      main = canvas(view).id
      verb!(view, main, :request, rename(digest, "approved-once", 68))
      assert %{"request" => id} = answer!(view, main, "requested")
      [%{prompt: prompt_id}] = Map.values(assigns(view).requests)

      queued!(view, [
        layer_event(view, "request_approve", prompt_id),
        layer_event(view, "request_approve", prompt_id),
        {:request_expired, id}
      ])

      assert answer!(view, main, "decided") == %{"call" => 68, "outcome" => "approved"}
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
        Sanctum.TestContext.confirmed(person, :credential_entry, %{
          operation: "vault.create",
          arguments: params,
          resource: params.name
        })

      {:ok, entry} = Sanctum.Vault.create(entering, params)
      view = shell!(conn)
      main = canvas(view).id

      rebind = %{
        "operation" => "vault.rebind",
        "args" => %{"id" => entry.id, "disclose" => true},
        "call" => call
      }

      verb!(view, main, :request, rebind)
      assert %{"call" => ^call, "request" => id} = answer!(view, main, "requested")
      click!(view, "request-approve")

      assert {:ok, [%{ref: ref}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), user.user_id)

      wait_until(fn -> render(view) =~ ~s(data-ref="#{ref}") end, 2_000, "the waiting record")
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{id: ^id}] = waiting(ctx, user)
      %{view: view, main: main, id: id, ref: ref, person: person, entry: entry}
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
      %{view: view, main: main, id: id, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 69)

      assert {:ok, _cancelled} =
               PrismWeb.Ops.call_tool(assigns(view).context, "confirmation/cancel", %{
                 "ref" => ref
               })

      request_ended!(view)
      assert answer!(view, main, "decided") == %{"call" => 69, "outcome" => "cancelled"}
      assert waiting(ctx, user) == []

      send(view.pid, {:request_expired, id})
      _ = render(view)
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert attach_only?(person, entry.id)
    end

    test "approved, put away while its proof waits, then proven elsewhere: it runs",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, main: main, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 77)

      click!(view, "prompt-close")
      _ = render(view)
      refute has_element?(view, prompt())
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{}] = waiting(ctx, user)

      Sanctum.TestContext.prove!(person, ref)
      request_ended!(view)
      assert answer!(view, main, "decided") == %{"call" => 77, "outcome" => "approved"}
      assert waiting(ctx, user) == []
      refute attach_only?(person, entry.id)
    end

    test "a fresh confirmation proven after the request's own expiry runs it, approved once",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, main: main, id: id, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 70)

      send(view.pid, {:request_expired, id})
      _ = render(view)
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert [%{id: ^id}] = waiting(ctx, user)

      Sanctum.TestContext.prove!(person, ref)
      request_ended!(view)
      assert answer!(view, main, "decided") == %{"call" => 70, "outcome" => "approved"}
      refute_push_event(view, "canvas_answer", %{verb: "decided"})
      assert waiting(ctx, user) == []
      refute attach_only?(person, entry.id)
    end

    test "a fresh confirmation that expires cancels the request expired",
         %{conn: conn, ctx: ctx, user: user} do
      %{view: view, main: main, ref: ref, person: person, entry: entry} =
        confirming!(conn, ctx, user, 71)

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer-desktop",
        expire: ref
      )

      request_ended!(view)

      assert answer!(view, main, "decided") ==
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

    test "a control that asks is a request under its press's call", %{
      conn: conn,
      ctx: ctx,
      digest: digest
    } do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :press, %{"control" => "rename", "value" => digest.id, "call" => 20})
      assert %{"call" => 20, "request" => _} = answer!(view, main, "requested")
      assert has_element?(view, ~s([data-test="request-preview"]), "renamed-by-control")
      assert name_of(ctx, digest.id) == "digest"

      click!(view, "request-approve")
      assert answer!(view, main, "decided") == %{"call" => 20, "outcome" => "approved"}
      assert name_of(ctx, digest.id) == "renamed-by-control"
    end

    test "an app's request is the person's too, from a frame they see",
         %{conn: conn, ctx: ctx, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id
      verb!(view, main, :open, %{"ref" => "t:local.planner"})
      app = Frames.get(frames(view), {:app, "daily", "t:local.planner"})

      verb!(view, app.id, :request, rename(digest, "from-the-app", 21))
      assert %{"call" => 21} = answer!(view, app.id, "requested")
      assert has_element?(view, ~s([data-test="request-asker"]), "planner")

      click!(view, "request-approve")
      assert answer!(view, app.id, "decided") == %{"call" => 21, "outcome" => "approved"}
      assert name_of(ctx, digest.id) == "from-the-app"

      # Without an input of the person's, it asks nothing.
      verb!(view, app.id, :request, rename(digest, "scripted", 22), nil)
      assert answer!(view, app.id, "decided") == %{"call" => 22, "outcome" => "cancelled"}
    end

    test "approved, runs under the asking frame's thread and tincture, so the run it starts is that frame's, a canvas's and an app's alike",
         %{conn: conn} do
      Process.register(self(), :shell_frame_probe)

      Sanctum.Catalog.with_providers([Framed], fn ->
        view = shell!(conn)
        main = canvas(view).id
        verb!(view, main, :open, %{"ref" => "t:local.planner"})
        app = Frames.get(frames(view), {:app, "daily", "t:local.planner"})

        threads =
          for {frame, name, call} <- [{main, "markets", 24}, {app.id, "planner", 25}] do
            verb!(view, frame, :request, %{
              "operation" => "frame_probe.approve",
              "args" => %{"note" => name},
              "call" => call
            })

            assert %{"call" => ^call} = answer!(view, frame, "requested")
            click!(view, "request-approve")
            assert answer!(view, frame, "decided") == %{"call" => call, "outcome" => "approved"}

            assert_receive {:framed, thread, %{publisher: "local", name: ^name}, ^name}
            caller = {:tincture, "local." <> name}
            assert_receive {:run_caller, ^name, ^caller}
            thread
          end

        # The canvas's row is bound to the daily thread it draws; an app's
        # to none.
        assert threads == ["daily", :unbound]
      end)
    end

    test "a request whose frame leaves is withdrawn, told nowhere",
         %{conn: conn, ctx: ctx, user: user, digest: digest} do
      view = shell!(conn)
      main = canvas(view).id
      verb!(view, main, :open, %{"ref" => "t:local.planner"})
      app = Frames.get(frames(view), {:app, "daily", "t:local.planner"})

      verb!(view, app.id, :request, rename(digest, "orphan", 23))
      assert %{"call" => 23} = answer!(view, app.id, "requested")

      render_hook(view, "frame_close", %{"frame" => app.id})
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

      render_hook(view, "switch_canvas", %{"canvas" => work.id})
      assert_push_event(view, "chrome", %{chrome: nil})

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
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

      verb!(view, main, :failed, %{"stage" => "load"}, nil)
      assert_push_event(view, "chrome", %{chrome: nil})
      assert Map.has_key?(assigns(view).fallbacks, "daily")
    end
  end

  # ---- ask, settings, open ---------------------------------------------------------

  describe "ask, settings and open" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      desktop!(ctx, "markets", %{"data" => ["runs.changes"], "prefs" => @prefs})
      app!(ctx, "run-view", %{"subjects" => ["run"]})
      app!(ctx, "plain-view")
      layout!(user, athanor, "t:local.markets")
      :ok
    end

    test "ask opens Aqua with Prism's sentence naming a declared widget and the desktop, and nothing else",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      :ok = Cyfr.Bus.subscribe_page(assigns(view).aqua_ask)

      verb!(view, main, :ask, %{"widget" => "runs"})

      assert_receive %Cyfr.Bus.AquaAsk{sentence: sentence}
      assert sentence == "About the runs widget on my markets canvas: "

      # A widget the desktop does not declare asks nothing.
      verb!(view, main, :ask, %{"widget" => "weather"})
      refute_received %Cyfr.Bus.AquaAsk{}
      assert dropped(view) == 1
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

    test "settings of aqua_setup opens the Aqua page at its programs over the desktop, the " <>
           "canvas still held",
         %{conn: conn, athanor: athanor} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :settings, %{"page" => "aqua_setup"})
      to = "/a/#{Sanctum.Tenancy.Athanors.route_slug(athanor)}/aqua#aqua-programs"
      assert_push_event(view, "navigate", %{to: ^to})
      assert %{id: ^main, state: :live} = canvas(view)
      assert dropped(view) == 0
    end

    test "settings of canvases opens Aqua's page at the two canvas settings, the canvas still held",
         %{conn: conn, athanor: athanor} do
      view = shell!(conn)
      main = canvas(view).id

      verb!(view, main, :settings, %{"page" => "canvases"})
      to = "/a/#{Sanctum.Tenancy.Athanors.route_slug(athanor)}/aqua?canvases=1"
      assert_push_event(view, "navigate", %{to: ^to})
      assert %{id: ^main, state: :live} = canvas(view)
      assert dropped(view) == 0
    end

    test "the Devices control says what it opens", %{conn: conn} do
      view = shell!(conn)
      assert has_element?(view, ~s(#shell-devices[title="Your devices"]))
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

    test "settings of chat opens the chat overlay in place",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id
      chat = find_live_child(view, "chat-overlay")
      # The overlay has reported in once it rendered connected.
      render(chat)
      _ = render(view)
      refute has_element?(chat, "#chat-sheet")

      verb!(view, main, :settings, %{"page" => "chat"})
      _ = render(view)

      assert has_element?(chat, "#chat-sheet")
      assert has_element?(chat, ~s(#chat-button[aria-expanded="true"]))
      refute_push_event(view, "navigate", _)
      assert %{id: ^main, state: :live} = canvas(view)
    end

    test "settings of aqua with a ref opens Aqua's panel at that thread of the person's own, and at today's otherwise",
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

      verb!(view, main, :settings, %{"page" => "aqua", "ref" => plans.id})
      _ = render(view)
      assert has_element?(panel, "#aqua-panel-sheet")
      assert %{id: id} = :sys.get_state(panel.pid).socket.assigns.thread
      assert id == plans.id

      # A shared thread is not one of the person's own with Aqua: the
      # panel turns to today's.
      verb!(view, main, :settings, %{"page" => "aqua", "ref" => theirs.id})
      _ = render(view)
      {:ok, today} = Aqua.Day.current(%{ctx | user_id: user.user_id})
      assert %{id: today_id} = :sys.get_state(panel.pid).socket.assigns.thread
      assert today_id == today.id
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
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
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

      render_hook(view, "switch_canvas", %{"canvas" => workspace.id})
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
      assert move == %{to: to}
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

      render_hook(view, "switch_canvas", %{"canvas" => workspace.id})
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
      assert move == %{to: here}
      assert Frames.visible_canvas(frames(view)) == workspace.id

      # An app named by the desktop's address over the workspace thread's
      # canvas: the address put in the named one's place is that thread's.
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "nobody"})
      assert_reply(view, %{desktop: ^here})

      # Over the daily thread's canvas, the daily thread's.
      render_hook(view, "page_shown", %{"path" => "/a/@me"})
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      render_hook(view, "show_canvas", %{})
      assert_push_event(view, "navigate", move)
      assert move == %{to: today}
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

      render_hook(view, "switch_canvas", %{"canvas" => id, "first" => true, "held" => true})
      assert Frames.visible_canvas(frames(view)) == id
      assert_push_event(view, "thread_shown", %{canvas: ^id})
      refute_push_event(view, "navigate", %{to: _})

      render_hook(view, "show_canvas", %{})
      assert_push_event(view, "navigate", move)
      assert move == %{to: here}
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
      render_hook(view, "switch_canvas", held)
      assert Frames.visible_canvas(frames(view)) == "daily"

      # Under a page, a thread the lookup refuses (none of the person's):
      # the page stays over the daily canvas, with no word and no move.
      view = shell!(put_connect_params(conn, %{"_path" => PrismWeb.Focus.path(route, "/files")}))
      missing = Prima.UUID7.generate_id("thread")
      html = render_hook(view, "switch_canvas", %{held | "canvas" => missing})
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

    test "settings of chat with a ref opens the chat at that shared thread, read under the person's seat",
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
      chat = find_live_child(view, "chat-overlay")
      render(chat)
      _ = render(view)

      verb!(view, main, :settings, %{"page" => "chat", "ref" => plans.id})
      _ = render(view)
      assert has_element?(chat, "#chat-sheet")
      assert find_live_child(chat, "chat-thread-" <> plans.id)

      verb!(view, main, :settings, %{"page" => "chat", "ref" => theirs.id})
      assert render(chat) =~ "That thread cannot be opened"
      refute find_live_child(chat, "chat-thread-" <> theirs.id)
      refute render(chat) =~ "Not yours"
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

      verb!(
        view,
        app_id,
        :open,
        %{"ref" => "t:local.plain-view", "subject" => subject, "call" => 8},
        nil
      )

      assert answer!(view, app_id, "opened") ==
               %{"call" => 8, "outcome" => "refused", "reason" => "not_found"}

      verb!(view, app_id, :open, %{"ref" => "t:local.nobody", "call" => 9}, nil)

      assert answer!(view, app_id, "opened") ==
               %{"call" => 9, "outcome" => "refused", "reason" => "not_found"}

      verb!(view, app_id, :open, %{"ref" => "t:local.plain-view", "call" => 10}, nil)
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
