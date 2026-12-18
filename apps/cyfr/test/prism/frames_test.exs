# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.FramesTest do
  @moduledoc """
  The frames' pure transitions, without a store: which frames the layout
  places over a canvas and for which tinctures, which canvas and frames
  are visible, which credential transitions visibility asks for (a hidden
  canvas frozen whatever it declares, a validation frame never), to which
  frame a message is attributed, the one-time handshake and a canvas's
  handshake reply, and the signals the view sends. Only the frames' own open path
  makes a canvas or validation frame. The effects, through
  `Sanctum.TinctureAuth`, are `PrismWeb.ShellFrameTest`'s,
  `PrismWeb.ShellCanvasTest`'s and `Prism.CanvasValidationTest`'s, but a
  thread's frame's, here against the store: its credential's row, its
  handshake's thread, its apps under its subject, freezing, discarding and
  the decision on a `show`.

  Runs alone: the store's cases write in a sandbox, and in a sandbox shared
  with an async neighbour a write would be answered busy.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Prism.Frames
  alias Sanctum.TinctureAuth

  # One app of a layout's arrangement (`Prima.Layout.app/0`).
  @g %{x: 0, y: 0, w: 3000, h: 5000}

  # A workspace thread's subject, beside the daily thread's `daily`.
  @work "thread_work"

  defp layout_app(tincture, placement, order, minimised \\ false) do
    %{
      tincture: tincture,
      placement: placement,
      order: order,
      geometry: if(placement == :window, do: %{x: 0, y: 0, w: 3000, h: 5000}),
      side: if(placement == :tile, do: :right),
      share: if(placement == :tile, do: 2500),
      minimised: minimised
    }
  end

  defp card(name, frame \\ %{}) do
    %{
      id: "t:local.#{name}",
      publisher: "local",
      name: name,
      version: "1.0.0",
      entry: "index.html",
      manifest: %{"tincture" => %{"entry" => "index.html", "frame" => frame}}
    }
  end

  defp frame(key, placement, fields) do
    id = Keyword.get(fields, :id, "frm_" <> Base.url_encode64(:crypto.strong_rand_bytes(9)))
    tincture_id = Keyword.get(fields, :tincture_id, "t:local." <> String.slice(id, 4, 8))

    Map.merge(
      %{
        key: key,
        id: id,
        tincture_id: tincture_id,
        reference: %{publisher: "local", name: tincture_id, version: "1.0.0"},
        src: "/t/home/local/x",
        sandbox: "allow-scripts",
        allow: "",
        state: :live,
        refusal: nil,
        credential_id: "fcr_" <> id,
        bearer: "bearer-" <> id,
        deadline: DateTime.add(DateTime.utc_now(), 3_600, :second),
        placement: placement,
        visible: true,
        background: false,
        actions: [],
        stack: 0,
        minimised: false,
        canvas: nil,
        desktop: nil,
        chrome: nil,
        asset: nil,
        subject: nil,
        thread: nil,
        share: nil
      },
      Map.new(fields)
    )
  end

  defp app(canvas, name, placement, fields \\ []),
    do:
      frame(
        {:app, canvas, "t:local.#{name}"},
        placement,
        [tincture_id: "t:local.#{name}"] ++ fields
      )

  defp launch(name, fields \\ []),
    do: frame({:full, "t:local.#{name}"}, :full, [tincture_id: "t:local.#{name}"] ++ fields)

  # A thread's canvas or validation frame, as only the frames' open path
  # makes one; built here as the value it would hold.
  defp canvas_frame(kind, subject, fields \\ []) do
    frame({kind, subject}, kind, [tincture_id: "t:local.canvas"] ++ fields)
  end

  # Hold the frames, canvas-placement ones as the open path holds them,
  # the thread `canvas` shown.
  defp held(frames, canvas \\ "daily"),
    do: Enum.reduce(frames, %Frames{canvas: canvas}, &hold(&2, &1))

  defp hold(t, %{key: key} = frame),
    do: %{t | frames: Map.put(t.frames, key, frame), order: t.order ++ [key]}

  # The held frame under `key` as an arrangement stands it, with `fields`.
  defp stand(t, key, fields),
    do: %{t | frames: Map.update!(t.frames, key, &Map.merge(&1, Map.new(fields)))}

  describe "placement" do
    test "every app of an installed tincture is placed as the layout stands it, in its order" do
      cards = Enum.map(~w(notes clock sheet radio), &card/1)

      canvas = %{
        id: "daily",
        apps: [
          layout_app("t:local.clock", :full, 1),
          layout_app("t:local.radio", :window, 2, true),
          layout_app("t:local.notes", :window, 3),
          layout_app("t:local.sheet", :tile, 5)
        ]
      }

      assert [
               {{:app, "daily", "t:local.clock"}, :full, 1, false, %{id: "t:local.clock"}},
               {{:app, "daily", "t:local.radio"}, {:window, @g}, 2, true, %{id: "t:local.radio"}},
               {{:app, "daily", "t:local.notes"}, {:window, @g}, 3, false,
                %{id: "t:local.notes"}},
               {{:app, "daily", "t:local.sheet"}, {:tile, :right, 2500}, 5, false,
                %{id: "t:local.sheet"}}
             ] = Frames.placements(canvas, cards, "desk")

      # In the hand every app is full, whatever the layout stores.
      assert Enum.map(Frames.placements(canvas, cards, "hand"), &elem(&1, 1)) ==
               [:full, :full, :full, :full]
    end

    test "an entry naming a tincture nobody installed places nothing" do
      canvas = %{
        id: "daily",
        apps: [layout_app("t:acme.gone", :window, 0)]
      }

      assert Frames.placements(canvas, [card("notes")], "desk") == []
    end

    test "canvas? reads the declaration, and a declaration off the rules is no canvas" do
      canvas = %{
        manifest: %{
          "tincture" => %{
            "canvas" => %{},
            "entry" => "index.html"
          }
        }
      }

      assert Frames.canvas?(canvas)
      refute Frames.canvas?(card("d", %{"placement" => "canvas"}))
      refute Frames.canvas?(card("d", %{}))
      refute Frames.canvas?(%{manifest: nil})
    end

    test "a layout reference resolves to the listed card by publisher and name" do
      cards = [card("notes"), %{card("notes") | publisher: "acme", id: "t:acme.notes"}]

      assert %{id: "t:local.notes"} = Frames.resolve("t:local.notes", cards)
      assert %{id: "t:acme.notes"} = Frames.resolve("t:acme.notes", cards)
      assert Frames.resolve("t:local.missing", cards) == nil
      assert Frames.resolve("not a ref", cards) == nil
      assert Frames.resolve(nil, cards) == nil
      assert Frames.ref_of(card("notes")) == "t:local.notes"
    end

    test "each key names the thread it belongs to, and a launch none" do
      assert Frames.canvas_of({:canvas, "daily"}) == "daily"
      assert Frames.canvas_of({:validation, "daily"}) == "daily"
      assert Frames.canvas_of({:app, @work, "t:local.x"}) == @work
      assert Frames.canvas_of({:full, "t:local.x"}) == nil

      assert Frames.canvas_key?({:canvas, "daily"})
      assert Frames.canvas_key?({:validation, "daily"})
      refute Frames.canvas_key?({:app, "daily", "t:local.x"})
      refute Frames.canvas_key?({:full, "t:local.x"})
    end
  end

  describe "visibility" do
    setup do
      frames = [
        canvas_frame(:canvas, "daily", id: "frm_daily_canvas"),
        canvas_frame(:validation, @work, id: "frm_work_trial"),
        canvas_frame(:canvas, @work, id: "frm_work_canvas"),
        app("daily", "notes", {:window, @g}, stack: 0),
        app("daily", "game", :full, stack: 1, minimised: true),
        app(@work, "sheet", {:window, @g}),
        app("daily", "clock", {:tile, :right, 2000}, stack: 2),
        app("daily", "hidden", {:window, @g}, stack: 3, minimised: true),
        launch("radio")
      ]

      {:ok, t: held(frames)}
    end

    defp shown(t),
      do:
        t
        |> Frames.visibility()
        |> Frames.list()
        |> Enum.filter(& &1.visible)
        |> Enum.map(& &1.key)

    test "with no frame active, the visible canvas and its windows and tiles not minimised are shown",
         %{t: t} do
      assert shown(t) == [
               {:canvas, "daily"},
               {:app, "daily", "t:local.notes"},
               {:app, "daily", "t:local.clock"}
             ]
    end

    test "another thread shown hides the first's canvas and every frame of it", %{t: t} do
      assert shown(%{t | canvas: @work}) == [
               {:canvas, @work},
               {:app, @work, "t:local.sheet"}
             ]
    end

    test "the topmost full app of the visible canvas not minimised, or a launch above it, alone is shown",
         %{t: t} do
      game = {:app, "daily", "t:local.game"}
      t = stand(t, game, minimised: false, stack: 4)
      assert shown(t) == [game]
      assert %{tincture_id: "t:local.game"} = Frames.active(t)

      assert shown(Frames.activate(t, {:full, "t:local.radio"})) == [{:full, "t:local.radio"}]
      assert shown(stand(t, game, minimised: true)) |> Enum.member?({:canvas, "daily"})
    end

    test "a window raised above the full app ends its cover; the full app waits hidden until raised",
         %{t: t} do
      game = {:app, "daily", "t:local.game"}
      notes = {:app, "daily", "t:local.notes"}
      t = stand(t, game, minimised: false, stack: 4)
      assert shown(t) == [game]

      raised = stand(t, notes, stack: 5)
      assert Frames.active(raised) == nil

      assert shown(raised) == [
               {:canvas, "daily"},
               notes,
               {:app, "daily", "t:local.clock"}
             ]

      assert %{placement: :full, minimised: false} = Frames.get(raised, game)
      assert shown(stand(raised, game, stack: 6)) == [game]
    end

    test "a full app is active only over its own canvas", %{t: t} do
      t = stand(t, {:app, "daily", "t:local.game"}, minimised: false, stack: 4)

      assert Frames.active(%{t | canvas: @work}) == nil

      assert shown(%{t | canvas: @work}) == [
               {:canvas, @work},
               {:app, @work, "t:local.sheet"}
             ]

      # Shown again over its canvas.
      assert %{key: {:app, "daily", _}} = Frames.active(t)
    end

    test "a validation frame is never shown", %{t: t} do
      for canvas <- ["daily", @work] do
        refute {:validation, @work} in shown(%{t | canvas: canvas})
      end
    end

    test "activating anything but a launch changes nothing", %{t: t} do
      assert Frames.activate(t, {:app, "daily", "t:local.notes"}) == t
      assert Frames.activate(t, {:canvas, "daily"}) == t
      assert Frames.activate(t, {:full, "t:local.nobody"}) == t
    end

    test "forgetting the active launch leaves the topmost full app of this canvas active",
         %{t: t} do
      t =
        t
        |> stand({:app, "daily", "t:local.game"}, minimised: false, stack: 4)
        |> Frames.activate({:full, "t:local.radio"})
        |> Frames.forget({:full, "t:local.radio"})

      assert %{key: {:app, "daily", "t:local.game"}} = Frames.active(t)

      t = Frames.forget(t, {:app, "daily", "t:local.game"})
      assert Frames.active(t) == nil
    end
  end

  describe "the visibility plan" do
    test "a hidden canvas is suspended whatever its declaration" do
      # Both canvases declare background, as no canvas can: the
      # hidden one is frozen all the same, and an app of it keeps its own.
      t =
        held(
          [
            canvas_frame(:canvas, "daily", background: true),
            canvas_frame(:canvas, @work, background: true),
            app(@work, "radio", {:window, @g}, background: true),
            app(@work, "notes", {:window, @g})
          ],
          "daily"
        )
        |> Frames.visibility()

      assert Frames.plan(t) == [
               {:freeze, {:canvas, @work}},
               {:freeze, {:app, @work, "t:local.notes"}}
             ]

      # Shown again, the frozen canvas is to thaw.
      thawing = %{Frames.freeze(t, {:canvas, @work}) | canvas: @work} |> Frames.visibility()
      assert {:thaw, {:canvas, @work}} in Frames.plan(thawing)
      assert {:freeze, {:canvas, "daily"}} in Frames.plan(thawing)
    end

    test "a validation frame is never frozen or thawed" do
      t =
        held([
          canvas_frame(:validation, "daily"),
          canvas_frame(:validation, @work, state: :frozen)
        ])
        |> Frames.visibility()

      assert Frames.plan(t) == []
    end

    test "a hidden live frame that does not declare background is to freeze; a refused one is left alone" do
      t =
        held([
          app("daily", "notes", {:window, @g}),
          launch("a"),
          launch("b", background: true),
          launch("c", state: :refused, refusal: :refused, bearer: nil)
        ])
        |> Frames.activate({:full, "t:local.a"})
        |> Frames.visibility()

      assert Frames.plan(t) == [{:freeze, {:app, "daily", "t:local.notes"}}]
    end
  end

  describe "attribution" do
    test "a message is attributed only to a live frame this value holds" do
      live = launch("a", id: "frm_live_frame_1")
      frozen = launch("b", id: "frm_frozen_frame", state: :frozen)
      refused = launch("c", id: "frm_refused_frm", state: :refused)
      t = held([live, frozen, refused])

      assert {:ok, %{key: {:full, "t:local.a"}}} = Frames.attribute(t, "frm_live_frame_1")
      assert Frames.attribute(t, "frm_frozen_frame") == :error
      assert Frames.attribute(t, "frm_refused_frm") == :error
      assert Frames.attribute(t, "frm_not_this_views") == :error
      assert Frames.attribute(t, nil) == :error
    end

    test "the bearer is handed over once" do
      t = held([launch("a", id: "frm_handshake_1", bearer: "secret")])

      assert {:ok, "secret", t} = Frames.hand_over(t, "frm_handshake_1")
      assert Frames.hand_over(t, "frm_handshake_1") == :error
      assert Frames.hand_over(t, "frm_other_frame") == :error
      assert Frames.hand_over(t, 42) == :error
    end

    test "a canvas or validation frame is handed the canvas handshake, once; any other frame its bearer" do
      streams = [%{"name" => "runs.changes", "subject" => nil}]

      block = fn id, mode ->
        %{"mode" => mode, "data_path" => Prima.TinctureWire.data_path(id), "streams" => streams}
      end

      t =
        held([
          canvas_frame(:canvas, "daily",
            id: "frm_canvas_hand",
            bearer: "canvas-bearer",
            canvas: block.("frm_canvas_hand", "live")
          ),
          canvas_frame(:validation, "daily",
            id: "frm_trial_hand",
            bearer: "trial-bearer",
            canvas: block.("frm_trial_hand", "validation")
          ),
          launch("a",
            id: "frm_launch_hand",
            bearer: "launch-bearer",
            canvas: block.("frm_launch_hand", "live")
          )
        ])

      desktop = %{
        "prefs" => %{"document" => Prima.CanvasPrefs.empty(), "revision" => 2},
        "appearance" => Prism.Appearance.block(%{}, "dark"),
        "person" => %{"name" => "Ada"}
      }

      assert {:ok, handed, %{key: {:canvas, "daily"}}, t} =
               Frames.handshake(t, "frm_canvas_hand", desktop)

      # Exactly the wire's canvas handshake: the credential and the block,
      # with the desktop's preferences, appearance and person beside it.
      assert handed == %{
               "credential" => "canvas-bearer",
               "canvas" => Map.merge(block.("frm_canvas_hand", "live"), desktop)
             }

      assert handed ==
               Prima.TinctureWire.canvas_handshake(
                 "frm_canvas_hand",
                 "canvas-bearer",
                 "live",
                 streams,
                 desktop
               )

      assert Frames.get(t, {:canvas, "daily"}).bearer == nil
      assert Frames.get(t, {:canvas, "daily"}).canvas == block.("frm_canvas_hand", "live")

      assert {:ok, %{"credential" => "trial-bearer", "canvas" => %{"mode" => "validation"}}, _, t} =
               Frames.handshake(t, "frm_trial_hand", desktop)

      # A canvas block is a canvas's alone: a frame under any other key is
      # handed its bearer and nothing else, whatever the shell read.
      assert {:ok, %{"credential" => "launch-bearer"} = reply, _, t} =
               Frames.handshake(t, "frm_launch_hand", desktop)

      assert Map.keys(reply) == ["credential"]

      for id <- ~w(frm_canvas_hand frm_trial_hand frm_launch_hand frm_unknown_one),
          do: assert(Frames.handshake(t, id, desktop) == :error)
    end

    test "an app opened on a subject is handed it beside its bearer, and one that runs holds the new one for the view to tell" do
      subject = %{"kind" => "run", "id" => "exec_0190f3a2"}

      t =
        held([
          launch("a", id: "frm_subject_one", bearer: "one-bearer"),
          launch("b", id: "frm_subject_two", bearer: "two-bearer")
        ])
        |> Frames.put_subject({:full, "t:local.a"}, subject)

      # Before its handshake the subject rides it, and nothing is due.
      refute Frames.subject_due?(Frames.get(t, {:full, "t:local.a"}))

      assert {:ok, %{"credential" => "one-bearer", "subject" => ^subject}, _, t} =
               Frames.handshake(t, "frm_subject_one", nil)

      # Once it runs, a new subject is held on the frame for the view to
      # tell its bridge.
      other = %{"kind" => "run", "id" => "exec_other"}
      t = Frames.put_subject(t, {:full, "t:local.a"}, other)
      assert Frames.get(t, {:full, "t:local.a"}).subject == other
      assert Frames.subject_due?(Frames.get(t, {:full, "t:local.a"}))

      assert {:ok, reply, _, _t} = Frames.handshake(t, "frm_subject_two", nil)
      assert reply == %{"credential" => "two-bearer"}
    end

    test "a dropped message is counted" do
      assert Frames.new() |> Frames.drop_message() |> Frames.drop_message() |> Frames.dropped() ==
               2
    end
  end

  describe "renewal" do
    test "a live frame holding a deadline is renewed, a shown canvas's included; a hidden canvas and a validation's never are" do
      assert Frames.renewable?(launch("a"))
      assert Frames.renewable?(app("daily", "b", {:window, @g}))
      assert Frames.renewable?(canvas_frame(:canvas, "daily"))
      refute Frames.renewable?(launch("c", state: :frozen))
      refute Frames.renewable?(launch("d", state: :refused))
      refute Frames.renewable?(launch("e", deadline: nil))
      refute Frames.renewable?(canvas_frame(:canvas, "daily", state: :frozen, visible: false))
      refute Frames.renewable?(canvas_frame(:validation, "daily"))
    end

    test "queued replacements are taken once, in order" do
      t = %{
        held([launch("a")])
        | replacements: [
            %{frame: "frm_first_one", credential: "one"},
            %{frame: "frm_second_one", credential: "two"}
          ]
      }

      assert {[%{credential: "one"}, %{credential: "two"}], t} = Frames.take_replacements(t)
      assert {[], _t} = Frames.take_replacements(t)
    end

    test "a bearer and a replacement are redacted wherever they are logged" do
      replacement = %{frame: "frm_redacted_1", credential: "the-bearer"}
      frame = launch("a", bearer: "the-bearer")

      refute inspect(Prima.Sanitizer.sanitize(replacement)) =~ "the-bearer"
      refute inspect(Prima.Sanitizer.sanitize(frame)) =~ "the-bearer"
    end
  end

  describe "signals" do
    test "a frame whose state moved between live and frozen is signalled, and nothing else" do
      a = launch("a", id: "frm_signal_aaaa")
      b = launch("b", id: "frm_signal_bbbb")
      c = launch("c", id: "frm_signal_cccc")
      before = held([a, b, c])

      later =
        before
        |> Frames.freeze(a.key)
        |> Frames.refuse(c.key, :unavailable)
        |> hold(launch("d", state: :frozen))

      assert Frames.signals(before, later) == [%{frame: "frm_signal_aaaa", state: "frozen"}]

      assert Frames.signals(later, Frames.thaw(later, a.key)) == [
               %{frame: "frm_signal_aaaa", state: "live"}
             ]
    end

    test "a frame reopened under the same key is not signalled as the old one" do
      old = launch("a", id: "frm_old_frame_1", state: :frozen)
      new = launch("a", id: "frm_new_frame_1")

      assert Frames.signals(held([old]), held([new])) == []
    end
  end

  describe "refusal classes" do
    test "each refusal reads as the class the frame shows" do
      assert Frames.refusal(:unavailable) == :unavailable
      assert Frames.refusal({:unavailable, "Canvas versions"}) == :unavailable
      assert Frames.refusal(:not_owner) == :unavailable
      assert Frames.refusal({:undeclared_capability, ["camera"]}) == :undeclared
      assert Frames.refusal({:invalid_tincture, "no"}) == :undeclared
      assert Frames.refusal({:canvas, true}) == :undeclared
      assert Frames.refusal(:unregistered) == :unregistered
      assert Frames.refusal(:revoked) == :refused
      assert Frames.refusal(:expired) == :refused
    end
  end

  describe "declared actions" do
    test "a frame declares only the actions its version listed" do
      keeper = launch("keeper", actions: ["vault.create", "vault.status"])
      assert Frames.declares?(keeper, "vault.create")
      refute Frames.declares?(launch("x", actions: []), "vault.create")
      refute Frames.declares?(%{}, "vault.create")
    end
  end

  describe "a thread's frame" do
    @board %{"data" => ["runs.changes"]}
    @daily %{kind: "daily", id: "daily", title: "Today"}

    # The store's cases: a person's session in an athanor of their own, a
    # canvas and two apps installed there, none granted, and two workspace
    # threads.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)

      source = person!(Sanctum.TestContext.local())

      cards = [
        installed!(source, "board", %{"entry" => "index.html", "canvas" => @board}),
        installed!(source, "notes", %{"entry" => "index.html"}),
        installed!(source, "clock", %{"entry" => "index.html"})
      ]

      actor = Sanctum.Context.actor(source)

      {:ok,
       source: source,
       actor: actor,
       cards: cards,
       board: hd(cards),
       moon: workspace!(actor, "Moon report"),
       sun: workspace!(actor, "Sun report")}
    end

    # D16: no grant is held for any of them, and each opens on its
    # release alone.
    test "a canvas and an app open with no grant: each frame is live under a credential minted for its release",
         %{source: source, cards: [board, notes | _], moon: moon} do
      canvas =
        source |> shown(Frames.new(), thread(moon), board) |> Frames.get({:canvas, moon.id})

      app = source |> Frames.launch(Frames.new(), notes) |> Frames.get({:full, notes.id})

      for {frame, name} <- [{canvas, "board"}, {app, "notes"}] do
        assert %{state: :live, refusal: nil, credential_id: id, bearer: bearer} = frame
        assert is_binary(bearer)

        assert {:ok, %{reference: %{name: ^name, version: "1.0.0"}}} =
                 TinctureAuth.frame_binding(source, id)
      end
    end

    test "a workspace thread's frame stands under its id, its row names the thread and its handshake carries it; the daily thread's names daily",
         %{source: source, board: board, moon: moon} do
      t = shown(source, Frames.new(), thread(moon), board)

      assert %{state: :live, credential_id: id} = frame = Frames.get(t, {:canvas, moon.id})
      assert {:ok, %{thread: thread_id}} = TinctureAuth.frame_binding(source, id)
      assert thread_id == moon.id

      assert {:ok, %{"canvas" => %{"thread" => handed}}, _frame, _t} =
               Frames.handshake(t, frame.id, desktop())

      assert handed == %{"kind" => "workspace", "id" => moon.id, "title" => "Moon report"}

      t = shown(source, t, @daily, board)
      assert %{state: :live, credential_id: daily_id} = daily = Frames.get(t, {:canvas, "daily"})
      assert {:ok, %{thread: "daily"}} = TinctureAuth.frame_binding(source, daily_id)

      assert {:ok, %{"canvas" => %{"thread" => daily_thread}}, _frame, _t} =
               Frames.handshake(t, daily.id, desktop())

      assert daily_thread == %{"kind" => "daily", "id" => "daily", "title" => "Today"}
    end

    test "a shared thread's frame opens from its page for a member with nothing installed, bound to the thread and its page",
         %{source: source, board: board} do
      viewer =
        person!(%{
          Sanctum.TestContext.local()
          | user_id: "frames-viewer-#{System.unique_integer([:positive])}"
        })

      {:ok, digest} = Frames.version_digest(source, board)
      thread_id = Prima.UUID7.generate_id("sth")

      {:ok, card} =
        Frames.page_card(%{
          reference: %{publisher: "local", name: "board", version: "1.0.0"},
          version_digest: digest,
          manifest: board.manifest
        })

      # Nothing of the viewer's registry is read: the page's digest is used.
      assert {:error, :unregistered} = Frames.version_digest(viewer, card)

      shared = %{kind: "shared", id: thread_id, title: "Board"}
      t = shown(viewer, Frames.new(), shared, card)

      assert %{state: :live, credential_id: id, src: src} =
               frame = Frames.get(t, {:canvas, thread_id})

      assert {:ok, %{thread: ^thread_id, version_digest: ^digest}} =
               TinctureAuth.frame_binding(viewer, id)

      # Its page is asked under an asset credential naming the thread.
      ["", "_c", "v1", asset, _frame_id] = String.split(src, "/")

      assert {:ok, %{thread: ^thread_id, version_digest: ^digest}} =
               TinctureAuth.verify_asset_credential(Arca.Test.SuiteBoot.instance(), asset,
                 entry: :loopback
               )

      assert {:ok, %{"canvas" => %{"thread" => handed}}, _frame, _t} =
               Frames.handshake(t, frame.id, Map.delete(desktop(), "prefs"))

      assert handed == %{"kind" => "shared", "id" => thread_id, "title" => "Board"}
    end

    test "a shared thread's canvas is named only the streams it is admitted there, and a thread of the person's own every one its version declares",
         %{source: source, moon: moon} do
      declared = ~w(cards.changes runs.changes system.changes frame.state)

      card =
        installed!(source, "shelf", %{
          "entry" => "index.html",
          "canvas" => %{"data" => declared}
        })

      handed = fn thread, card, desktop ->
        t = shown(source, Frames.new(), thread, card)
        %{id: frame} = Frames.get(t, {:canvas, thread.id})
        {:ok, %{"canvas" => canvas}, _frame, _t} = Frames.handshake(t, frame, desktop)
        Enum.map(canvas["streams"], & &1["name"])
      end

      assert Enum.sort(handed.(thread(moon), card, desktop())) == Enum.sort(declared)

      {:ok, digest} = Frames.version_digest(source, card)

      {:ok, page} =
        Frames.page_card(%{
          reference: %{publisher: "local", name: "shelf", version: "1.0.0"},
          version_digest: digest,
          manifest: card.manifest
        })

      shared = %{kind: "shared", id: Prima.UUID7.generate_id("sth"), title: "Board"}

      assert Enum.sort(handed.(shared, page, Map.delete(desktop(), "prefs"))) ==
               ~w(cards.changes frame.state)
    end

    test "it runs the canvas it is handed and reads no layout, so a layout naming another canvas changes nothing",
         %{source: source, actor: actor, board: board, moon: moon} do
      {:ok, _revision} =
        Arca.Layouts.publish(
          actor,
          actor.user_id,
          %{Prima.Layout.default() | daily: "t:local.notes", workspace: "t:local.notes"},
          0
        )

      t = shown(source, Frames.new(), thread(moon), board)

      assert %{state: :live, reference: %{name: "board"}, credential_id: id} =
               Frames.get(t, {:canvas, moon.id})

      assert {:ok, %{reference: %{name: "board", version: "1.0.0"}}} =
               TinctureAuth.frame_binding(source, id)
    end

    test "its apps are placed from the thread's arrangement under its subject, apart from another thread's; hidden it is frozen with them and shown thawed; discarded each credential is revoked",
         %{source: source, cards: cards, board: board, moon: moon, sun: sun} do
      t =
        Frames.new()
        |> then(&Frames.show_thread(source, &1, moon.id, arranged(["notes"]), cards, "desk"))
        |> then(&Frames.open_thread(source, &1, thread(moon), board))

      notes = {:app, moon.id, "t:local.notes"}
      assert %{state: :live, visible: true, placement: {:window, _}} = Frames.get(t, notes)
      assert %{state: :live, visible: true} = Frames.get(t, {:canvas, moon.id})

      t =
        t
        |> then(&Frames.show_thread(source, &1, sun.id, arranged(["clock"]), cards, "desk"))
        |> then(&Frames.open_thread(source, &1, thread(sun), board))

      clock = {:app, sun.id, "t:local.clock"}
      assert Frames.visible_canvas(t) == sun.id
      assert %{state: :live, visible: true} = Frames.get(t, clock)
      assert Frames.get(t, {:app, sun.id, "t:local.notes"}) == nil
      assert Frames.get(t, {:app, moon.id, "t:local.clock"}) == nil

      # The thread left, its canvas and its app, frozen: each credential
      # suspended.
      moon_keys = [{:canvas, moon.id}, notes]

      for key <- moon_keys do
        assert %{state: :frozen, credential_id: id} = Frames.get(t, key)
        assert TinctureAuth.frame_binding(source, id) == {:error, :suspended}
      end

      t = Frames.show_thread(source, t, moon.id, arranged(["notes"]), cards, "desk")

      for key <- moon_keys do
        assert %{state: :live, credential_id: id} = Frames.get(t, key)
        assert {:ok, %{thread: _}} = TinctureAuth.frame_binding(source, id)
      end

      assert %{state: :frozen} = Frames.get(t, {:canvas, sun.id})

      moon_ids = for key <- moon_keys, do: Frames.get(t, key).credential_id
      t = Frames.discard_thread(source, t, moon.id)

      for key <- moon_keys, do: assert(Frames.get(t, key) == nil)
      for id <- moon_ids, do: assert(TinctureAuth.frame_binding(source, id) == {:error, :revoked})

      # The other thread's frames stand as they were.
      assert %{state: :frozen, credential_id: sun_id} = Frames.get(t, {:canvas, sun.id})
      assert %{state: :frozen} = Frames.get(t, clock)
      assert TinctureAuth.frame_binding(source, sun_id) == {:error, :suspended}
    end

    test "a show opens a picture of a card of the bound thread large and downloads a document; another thread's file, or a frame of no thread, is refused",
         %{source: source, actor: actor, cards: cards, board: board, moon: moon, sun: sun} do
      moon_post =
        filed!(actor, moon, [{"moon.png", "image/png"}, {"moon.pdf", "application/pdf"}])

      sun_post = filed!(actor, sun, [{"sun.png", "image/png"}])
      {:ok, day} = Arca.ThreadStorage.daily(actor, Date.utc_today())
      day_post = filed!(actor, day, [{"day.png", "image/png"}])

      t = shown(source, Frames.new(), thread(moon), board)

      {:ok, frame} = Frames.attribute(t, Frames.get(t, {:canvas, moon.id}).id)

      assert {:ok, {:picture, %{post: ^moon_post, name: "moon.png", media_type: "image/png"}}} =
               Frames.show_file(source, frame, "#{moon_post}/s-moon.png")

      assert {:ok, {:download, %{post: ^moon_post, name: "moon.pdf"}}} =
               Frames.show_file(source, frame, "#{moon_post}/s-moon.pdf")

      for file <- [
            "#{sun_post}/s-sun.png",
            "#{day_post}/s-day.png",
            "#{moon_post}/s-none",
            "nothing"
          ],
          do: assert(Frames.show_file(source, frame, file) == {:error, :not_found})

      # The daily thread's canvas reaches a daily card, and no workspace
      # thread's.
      t = shown(source, t, @daily, board)
      daily = Frames.get(t, {:canvas, "daily"})

      assert {:ok, {:picture, %{post: ^day_post}}} =
               Frames.show_file(source, daily, "#{day_post}/s-day.png")

      assert Frames.show_file(source, daily, "#{moon_post}/s-moon.png") == {:error, :not_found}

      # An app over the thread's canvas, whose row is bound to no thread,
      # shows nothing.
      t = Frames.show_thread(source, t, moon.id, arranged(["notes"]), cards, "desk")
      assert %{state: :live} = notes = Frames.get(t, {:app, moon.id, "t:local.notes"})
      assert Frames.show_file(source, notes, "#{moon_post}/s-moon.png") == {:error, :unbound}
    end

    test "a show refuses a file of a post that names no card, and finds no file of another athanor's card, a daily one included",
         %{source: source, actor: actor, board: board, moon: moon} do
      loose = posted!(actor, moon, nil, [{"loose.png", "image/png"}])

      other =
        Sanctum.Context.actor(
          person!(%{
            Sanctum.TestContext.local()
            | user_id: "local|local|d1other",
              namespace: "d1other"
          })
        )

      theirs = filed!(other, workspace!(other, "Their report"), [{"theirs.png", "image/png"}])
      {:ok, their_day} = Arca.ThreadStorage.daily(other, Date.utc_today())
      their_daily = filed!(other, their_day, [{"their-day.png", "image/png"}])

      t = shown(source, Frames.new(), thread(moon), board)
      frame = Frames.get(t, {:canvas, moon.id})

      assert Frames.show_file(source, frame, "#{loose}/s-loose.png") == {:error, :not_found}
      assert Frames.show_file(source, frame, "#{theirs}/s-theirs.png") == {:error, :not_found}

      # The daily canvas reaches a card of any daily thread, of its own
      # athanor alone.
      t = shown(source, t, @daily, board)
      daily = Frames.get(t, {:canvas, "daily"})

      assert Frames.show_file(source, daily, "#{their_daily}/s-their-day.png") ==
               {:error, :not_found}
    end

    test "discarding a thread revokes its validation trial's credential with its canvas's and its apps'",
         %{source: source, actor: actor, cards: cards, board: board, moon: moon} do
      t =
        Frames.new()
        |> then(&Frames.show_thread(source, &1, moon.id, arranged(["notes"]), cards, "desk"))
        |> then(&Frames.open_thread(source, &1, thread(moon), board))
        |> then(
          &Frames.open_validation(
            source,
            &1,
            moon.id,
            board,
            fn ctx, ref, digest, frame_id ->
              TinctureAuth.mint_validation_credential(ctx, ref, digest, frame_id)
            end
          )
        )

      keys = [{:canvas, moon.id}, {:validation, moon.id}, {:app, moon.id, "t:local.notes"}]
      ids = for key <- keys, do: Frames.get(t, key).credential_id

      for id <- ids, do: assert({:ok, %{state: "active"}} = Arca.FrameCredentials.get(actor, id))

      t = Frames.discard_thread(source, t, moon.id)

      for key <- keys, do: assert(Frames.get(t, key) == nil)
      for id <- ids, do: assert({:ok, %{state: "revoked"}} = Arca.FrameCredentials.get(actor, id))
    end
  end

  describe "a visit's frame" do
    # The store's cases: the owner's session with an app installed and
    # shared with everyone, and a visitor, in an athanor of their own,
    # who installed nothing.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)

      owner = person!(Sanctum.TestContext.local())
      notes = installed!(owner, "notes", %{"entry" => "index.html"})

      {:ok, share} =
        Sanctum.TestContext.confirming(
          owner,
          &Sanctum.Shares.create(&1, %{tincture: "t:local.notes", audience: "everyone"})
        )

      visitor =
        person!(%{
          Sanctum.TestContext.local()
          | user_id: "frames-visitor-#{System.unique_integer([:positive])}"
        })

      {:ok, visit} = Sanctum.TinctureAccess.get_shared(visitor, share.id, :active)
      {:ok, owner: owner, visitor: visitor, notes: notes, share: share, visit: visit}
    end

    test "is the visitor's, in the visitor's athanor, naming the share, at the owner's release, " <>
           "its files under the share",
         %{owner: owner, visitor: visitor, notes: notes, share: share, visit: visit} do
      share_id = share.id
      t = Frames.visit(visitor, Frames.new(), share_id, visit)

      assert %{state: :live, share: ^share_id, credential_id: id, src: src, visible: true} =
               Frames.get(t, {:full, share_id})

      {:ok, digest} = Frames.version_digest(owner, notes)
      assert {:error, :unregistered} = Frames.version_digest(visitor, notes)

      assert %{athanor_id: athanor, user_id: user, share_id: ^share_id, thread: nil} =
               Arca.Repo.get!(Arca.Schemas.FrameCredential, id)

      assert {athanor, user} == {visitor.athanor_id, visitor.user_id}

      assert {:ok, %{share: ^share_id, thread: nil, version_digest: ^digest}} =
               TinctureAuth.frame_binding(visitor, id)

      # Its page is asked under an asset credential naming the share.
      {:ok, %{credential: asset, path: ["local", "notes", "1.0.0", "index.html"]}} =
        Prima.TinctureUrl.parse_asset_path(String.split(src, "/", trim: true))

      assert {:ok, %{share: ^share_id, thread: nil, version_digest: ^digest}} =
               TinctureAuth.verify_asset_credential(Arca.Test.SuiteBoot.instance(), asset,
                 entry: :loopback
               )

      # Nothing of it is the owner's: no row in the owner's athanor, and
      # the owner's context reads no binding of it.
      assert Arca.Repo.aggregate(
               from(f in Arca.Schemas.FrameCredential, where: f.athanor_id == ^owner.athanor_id),
               :count
             ) == 0

      assert {:error, :not_found} = TinctureAuth.frame_binding(owner, id)
    end

    test "a refresh of the visitor's own tinctures keeps the visit open",
         %{visitor: visitor, share: share, visit: visit} do
      own = installed!(visitor, "clock", %{"entry" => "index.html"})
      key = {:full, share.id}
      t = Frames.launch(visitor, Frames.new(), own)
      t = Frames.visit(visitor, t, share.id, visit)
      %{credential_id: id} = Frames.get(t, key)

      t = Frames.prune(visitor, t, [])

      assert Enum.map(Frames.list(t), & &1.key) == [key]
      assert %{state: :live, credential_id: ^id} = Frames.get(t, key)
      assert {:ok, %{state: "active"}} = state(visitor, id)
    end

    test "renews, suspends, resumes and closes under the visitor's own context",
         %{owner: owner, visitor: visitor, notes: notes, share: share, visit: visit} do
      own = installed!(visitor, "clock", %{"entry" => "index.html"})
      key = {:full, share.id}
      t = Frames.visit(visitor, Frames.new(), share.id, visit)
      %{id: frame_id, deadline: deadline, credential_id: id} = Frames.get(t, key)

      assert {:renewed, t} = Frames.renew(visitor, t, frame_id, deadline)

      # Another launch hides the visit, which is suspended; the visit
      # shown again is resumed.
      t = Frames.launch(visitor, t, own)
      assert %{state: :frozen} = Frames.get(t, key)
      assert {:ok, %{state: "suspended"}} = state(visitor, id)

      t = Frames.visit(visitor, t, share.id, visit)
      assert %{state: :live} = Frames.get(t, key)
      assert {:ok, %{state: "active"}} = state(visitor, id)

      # The owner's context reaches none of it.
      assert {:error, :not_found} = TinctureAuth.suspend_frame(owner, id)
      assert {:error, :not_found} = TinctureAuth.revoke_frame(owner, id)

      t = Frames.discard(visitor, t, key)
      assert Frames.get(t, key) == nil
      assert {:ok, %{state: "revoked"}} = state(visitor, id)
      assert notes.id == "t:local.notes"
    end

    test "a share withdrawn after its read opens no frame, and the window shown stays", %{
      owner: owner,
      visitor: visitor,
      share: share,
      visit: visit
    } do
      own = installed!(visitor, "clock", %{"entry" => "index.html"})
      t = Frames.launch(visitor, Frames.new(), own)

      {:ok, _} =
        Arca.Shares.revoke(
          Sanctum.Context.actor(owner),
          share.id,
          Map.take(share, [:audience, :thread_id])
        )

      t = Frames.visit(visitor, t, share.id, visit)

      assert Frames.get(t, {:full, share.id}) == nil
      assert Enum.map(Frames.list(t), & &1.key) == [{:full, own.id}]
      assert Frames.active(t).key == {:full, own.id}

      assert Arca.Repo.aggregate(
               from(f in Arca.Schemas.FrameCredential, where: f.share_id == ^share.id),
               :count
             ) == 0
    end

    test "a held visit withdrawn before it is shown again opens no frame, and the window " <>
           "shown stays live",
         %{owner: owner, visitor: visitor, share: share, visit: visit} do
      own = installed!(visitor, "clock", %{"entry" => "index.html"})
      key = {:full, share.id}
      t = Frames.visit(visitor, Frames.new(), share.id, visit)
      t = Frames.launch(visitor, t, own)
      %{state: :frozen, credential_id: id} = Frames.get(t, key)

      {:ok, _} =
        Arca.Shares.revoke(
          Sanctum.Context.actor(owner),
          share.id,
          Map.take(share, [:audience, :thread_id])
        )

      t = Frames.visit(visitor, t, share.id, visit)

      assert Frames.get(t, key) == nil
      assert Enum.map(Frames.list(t), &{&1.key, &1.state}) == [{{:full, own.id}, :live}]
      assert Frames.active(t).key == {:full, own.id}
      assert {:ok, %{state: "revoked"}} = state(visitor, id)
    end
  end

  defp state(ctx, id), do: Arca.FrameCredentials.get(Sanctum.Context.actor(ctx), id)

  # ---- the store's fixtures -----------------------------------------------------

  defp thread(%{id: id, title: title}), do: %{kind: "workspace", id: id, title: title}

  # `thread` shown with no app and its canvas opened, as the shell shows a
  # thread.
  defp shown(source, t, %{id: subject} = thread, canvas) do
    t
    |> then(&Frames.show_thread(source, &1, subject, arranged(), [canvas], "desk"))
    |> then(&Frames.open_thread(source, &1, thread, canvas))
  end

  # A thread's arrangement with `names` as windows on the desk.
  defp arranged(names \\ []) do
    tinctures =
      for {name, order} <- Enum.with_index(names) do
        %{
          "tincture" => "t:local.#{name}",
          "placement" => "window",
          "order" => order,
          "minimised" => false,
          "geometry" => %{"x" => 0, "y" => 0, "w" => 3000, "h" => 5000}
        }
      end

    {:ok, arrangement} =
      Prima.Layout.validate_thread_arrangement(%{
        "postures" => %{"desk" => %{"tinctures" => tinctures}}
      })

    arrangement
  end

  defp desktop,
    do: %{
      "prefs" => %{"document" => Prima.CanvasPrefs.empty(), "revision" => 0},
      "appearance" => Prism.Appearance.block(%{}, "dark"),
      "person" => %{"name" => nil}
    }

  # A tincture version of `name` installed, as the shell lists it. No
  # grant is held for it: a frame opens on its release alone.
  defp installed!(source, name, tincture) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => tincture
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(source), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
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
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    %{
      id: "t:local.#{name}",
      publisher: "local",
      name: name,
      version: "1.0.0",
      manifest: manifest,
      entry: "index.html"
    }
  end

  defp workspace!(actor, title) do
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
          sent_by: "person",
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

  # A person's session in an athanor of their own, established as the
  # shell's is.
  defp person!(ctx) do
    {person, user} = Sanctum.TestContext.person!(ctx)
    own = Sanctum.Test.People.athanor!(user)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
    {:ok, session} = Sanctum.TestContext.create_session(issuer)

    {:ok, source} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        entry: :loopback,
        via: :screen
      )

    source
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

    posted!(actor, thread, card, files)
  end

  # A post of Aqua's in `thread` naming the card `card` (none for nil) with
  # `files`, each `{name, type}` stored as `s-<name>`. Answers its id.
  defp posted!(actor, thread, card, files) do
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
end
