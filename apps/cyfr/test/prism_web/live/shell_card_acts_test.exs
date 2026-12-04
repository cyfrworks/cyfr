# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellCardActsTest do
  @moduledoc """
  The dispatcher of a canvas's send of acts on cards (`card`): taken only
  from the canvas shown live, with no input of the person's asked, and
  held to the frame's thread, the acts the canvas declares, the cards
  its thread's stream publishes and each act's fields before it runs as
  `card.act`. Each case passes the shell's guard and meets a refusal, and
  nothing is written: no stream of a thread's cards is declared yet, so
  no send is accepted here.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Prism.Frames

  @all_acts ~w(answer dismiss change.words change.params)

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_card_acts_#{System.unique_integer([:positive])}")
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

  defp lay!(ctx, name, tincture) do
    version = "1.0.0"

    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => "local",
      "tincture" => Map.put(tincture, "entry", "index.html")
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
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
  end

  # A canvas installed as a canvas of the layout's id `id`, working
  # unless `trial: true` leaves it to be trialled first. Its block is
  # installed as written: no publish reads it against the catalogue.
  defp canvas!(ctx, user, athanor, name, block, opts \\ []) do
    lay!(ctx, name, %{"canvas" => block})

    unless opts[:trial] do
      {:ok, _} =
        Arca.CanvasVersions.publish(
          Sanctum.Context.actor(ctx),
          name,
          Map.merge(Arca.CanvasVersions.empty(), %{working: "1.0.0"}),
          0
        )
    end

    layout!(user, athanor, Keyword.get(opts, :layout, [entry("main", "t:local.#{name}")]))
  end

  defp entry(id, tincture), do: %{"id" => id, "tincture" => tincture, "postures" => %{}}

  defp layout!(user, athanor, canvases) do
    ctx = person(user, athanor)
    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(ctx)

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => %{"version" => 3, "canvases" => canvases},
        "revision" => revision
      })
  end

  # The person's session context as the console's guard leaves it, on the
  # interactive origin a turn it opens runs under.
  defp person(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      origin: :interactive,
      authenticated: true
    )
  end

  # ---- a thread's cards -------------------------------------------------------

  # Two questions Aqua put in the person's daily thread under a turn of
  # its own, which then ends.
  defp cards!(user, athanor) do
    actor = Sanctum.Context.actor(person(user, athanor))
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    question = %{"asks" => "one", "choices" => ["Yes", "No"]}

    {:ok, [%{id: first}, %{id: second}]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [Map.put(question, "title", "Ship it?"), Map.put(question, "title", "Tag it?")]
      })

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    %{actor: actor, thread: daily, ids: [first, second]}
  end

  # The card `id` as its thread reads it, whole: a send refused writes
  # nothing, so it reads the same after.
  defp card(%{actor: actor, thread: thread}, id) do
    {:ok, %{cards: cards}} = Arca.Cards.read(actor, thread.id)
    Enum.find_value(cards, fn %{card: card} = whole -> card.id == id && whole end)
  end

  defp cards(made), do: Enum.map(made.ids, &card(made, &1))

  # An answer that presses the card's first choice, as its stream would
  # publish it.
  defp answer(made, id) do
    %{card: card} = card(made, id)

    %{
      "card" => id,
      "act" => "answer",
      "press" => Prima.Card.press(id, Prima.Card.question(card), 0)
    }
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
  defp canvas(view, id \\ "main"), do: Frames.get(frames(view), {:canvas, id})

  defp handshake!(view, frame_id) do
    render_hook(view, "frame_handshake", %{"frame" => frame_id})
    assert_reply(view, %{"credential" => _} = reply)
    reply
  end

  # The thread the canvas frame `frame` is bound to, written on its
  # credential's row as a mint for that thread writes it.
  defp bind!(frame, thread) do
    {1, _} =
      Arca.Repo.update_all(
        from(f in Arca.Schemas.FrameCredential, where: f.id == ^frame.credential_id),
        set: [thread: thread]
      )
  end

  # A verb as the bridge forwards it, with the ordinal of the person's
  # input `input` (nil for none: a send of acts on cards carries none).
  defp verb!(view, frame_id, verb, args, input) do
    payload =
      %{"frame" => frame_id, "message" => Prima.TinctureWire.shell_message(verb, frame_id, args)}

    render_hook(
      view,
      "frame_verb",
      if(input, do: Map.put(payload, "input", input), else: payload)
    )
  end

  # A send of `acts` from frame `frame_id`, and the answer it is told.
  defp send!(view, frame_id, acts) do
    call = System.unique_integer([:positive, :monotonic])
    verb!(view, frame_id, :card, %{"acts" => acts, "call" => call}, nil)
    assert %{"call" => ^call} = answer = answer!(view, frame_id, "card")
    Map.delete(answer, "call")
  end

  defp answer!(view, frame_id, verb) do
    assert_push_event(view, "canvas_answer", %{frame: ^frame_id, verb: ^verb, args: args}, 5_000)
    args
  end

  defp refused(at), do: %{"outcome" => "refused", "reason" => "invalid_argument", "at" => at}

  # ---- the cases ------------------------------------------------------------

  describe "a canvas's send of acts on cards" do
    test "from a frame bound to no thread is refused; from an app's frame, a validation trial's, and its thread's canvas hidden or frozen it is not run; nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      [first, _second] = made.ids
      acts = [answer(made, first)]
      lay!(ctx, "planner", %{})
      canvas!(ctx, user, athanor, "other", %{"data" => []})

      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts},
        layout: [entry("main", "t:local.board"), entry("work", "t:local.other")]
      )

      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)

      # Bound to no thread: the binding is the dispatcher's first check.
      assert send!(view, main.id, acts) == refused(0)

      # An app's frame, opened from the canvas.
      bind!(main, "daily")
      verb!(view, main.id, :open, %{"ref" => "t:local.planner", "call" => 1}, 1)
      app = Frames.get(frames(view), {:app, "main", "t:local.planner"})
      assert send!(view, app.id, acts) == %{"outcome" => "cancelled"}

      # The canvas hidden behind another, frozen there.
      render_hook(view, "switch_canvas", %{"canvas" => "work"})
      assert %{state: :frozen} = Frames.get(frames(view), {:canvas, "main"})
      assert send!(view, main.id, acts) == %{"outcome" => "cancelled"}

      assert cards(made) == before
    end

    test "from a validation trial's frame is not run, and nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)

      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts},
        trial: true
      )

      view = shell!(conn)
      assert %{state: :live} = trial = Frames.get(frames(view), {:validation, "main"})
      bind!(trial, "daily")

      assert send!(view, trial.id, [answer(made, hd(made.ids))]) == %{"outcome" => "cancelled"}
      assert cards(made) == before
    end

    test "asks no input: one with no ordinal reaches the dispatcher, and so does the next; a press with none is still dropped",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      bind!(main, "daily")
      acts = [answer(made, hd(made.ids))]

      assert %{"outcome" => "refused", "at" => 0} = first = send!(view, main.id, acts)
      assert send!(view, main.id, acts) == first

      verb!(view, main.id, :press, %{"control" => "go", "call" => 7}, nil)
      assert %{"outcome" => "cancelled"} = answer!(view, main.id, "pressed")
      assert cards(made) == before
    end

    test "an act the declaration does not list refuses the whole send",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      [first, second] = made.ids
      dismiss = %{"card" => second, "act" => "dismiss"}

      cases = [
        {%{"data" => ["cards.changes"], "acts" => ["answer"]},
         [[answer(made, first), dismiss], 1]},
        {%{"data" => ["cards.changes"], "acts" => ["change.params"]},
         [[%{"card" => first, "act" => "change", "set" => %{"text" => "Now"}}], 0]},
        {%{"data" => ["cards.changes"], "acts" => ["change.words"]},
         [[%{"card" => first, "act" => "change", "set" => %{"params" => %{"x" => 1}}}], 0]},
        {%{"data" => []}, [[answer(made, first)], 0]},
        {%{"data" => []}, [[dismiss], 0]},
        {%{"data" => []},
         [[%{"card" => first, "act" => "change", "set" => %{"title" => "T"}}], 0]}
      ]

      for {{block, [acts, at]}, n} <- Enum.with_index(cases) do
        name = "board#{n}"
        canvas!(ctx, user, athanor, name, block)
        view = shell!(conn)
        main = canvas(view)
        handshake!(view, main.id)
        bind!(main, "daily")

        assert %{"at" => ^at, "outcome" => "refused", "reason" => "invalid_argument"} =
                 send!(view, main.id, acts),
               name

        ctx = assigns(view).context
        {:ok, binding} = Sanctum.TinctureAuth.frame_binding(ctx, main.credential_id)

        assert {:error,
                {:entry, ^at, {:invalid_argument, "This canvas does not declare the act " <> _}}} =
                 Compendium.desktop_card(
                   %{ctx | frame_thread: "daily", frame_ref: binding.reference},
                   main.desktop,
                   acts,
                   binding
                 ),
               name
      end

      assert cards(made) == before
    end

    test "a declared act with valid fields is refused while no stream of a thread's cards is declared, and nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      [first, second] = made.ids
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      bind!(main, "daily")

      for acts <- [
            [answer(made, first)],
            [%{"card" => first, "act" => "dismiss"}],
            [%{"card" => first, "act" => "change", "set" => %{"title" => "Ship it now?"}}],
            [
              %{"card" => first, "act" => "change", "set" => %{"params" => %{"lane" => "done"}}},
              %{"card" => second, "act" => "dismiss"}
            ]
          ] do
        # The stream is read for the first entry, and cannot be.
        assert send!(view, main.id, acts) ==
                 %{"outcome" => "refused", "reason" => "unavailable", "at" => 0}
      end

      assert cards(made) == before
    end
  end

  describe "a canvas kept live across a change of what its frame was opened on" do
    # A changed grant revision, a withdrawn grant, and another release of
    # the version the frame runs, each made after the frame opened, each
    # answered as the frame's admission answers it: a withdrawn grant asks
    # for consent, a moved frame is forbidden.
    @changes [
      {"rev-board", :revision, "forbidden"},
      {"gone-board", :withdrawn, "consent_required"},
      {"moved-board", :release, "forbidden"}
    ]

    defp change!(ctx, name, :revision),
      do: Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:local.#{name}", 2)

    defp change!(ctx, name, :withdrawn) do
      profile = "prof_" <> String.replace(name, "-", "_")

      assert {:ok, %{status: "revoked"}} =
               Sanctum.Providers.Profile.handle(ctx, %{
                 "action" => "revoke",
                 "profile_id" => profile
               })
    end

    # The one entry `lay!/3` installed, by its whole installed-version key.
    defp change!(ctx, name, :release) do
      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.Entry,
            where:
              e.athanor_id == ^ctx.athanor_id and e.publisher == "local" and e.kind == "t" and
                e.name == ^name and e.version == "1.0.0"
          ),
          set: [release_digest: "sha256:" <> String.duplicate("f", 64)]
        )
    end

    for {name, change, reason} <- @changes do
      @name name
      @change change
      @reason reason

      test "is answered #{reason} at the first entry, across a #{change} change, before its cards' stream is read, and nothing is written",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
        made = cards!(user, athanor)
        before = cards(made)
        acts = [answer(made, hd(made.ids))]
        canvas!(ctx, user, athanor, @name, %{"data" => ["cards.changes"], "acts" => @all_acts})
        view = shell!(conn)
        main = canvas(view)
        handshake!(view, main.id)
        bind!(main, "daily")

        # Standing, the send reaches the stream, which is not declared yet.
        assert send!(view, main.id, acts) ==
                 %{"outcome" => "refused", "reason" => "unavailable", "at" => 0}

        change!(person(user, athanor), @name, @change)
        assert %{state: :live} = canvas(view)

        assert send!(view, main.id, acts) ==
                 %{"outcome" => "refused", "reason" => @reason, "at" => 0}

        assert cards(made) == before
      end
    end

    test "is answered invalid_argument at the first entry while bound to no thread, before and after its grant is withdrawn: the binding is checked first",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      acts = [answer(made, hd(made.ids))]

      canvas!(ctx, user, athanor, "loose-board", %{
        "data" => ["cards.changes"],
        "acts" => @all_acts
      })

      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)

      assert send!(view, main.id, acts) ==
               %{"outcome" => "refused", "reason" => "invalid_argument", "at" => 0}

      change!(person(user, athanor), "loose-board", :withdrawn)
      assert %{state: :live} = canvas(view)

      assert send!(view, main.id, acts) ==
               %{"outcome" => "refused", "reason" => "invalid_argument", "at" => 0}

      assert cards(made) == before
    end
  end

  describe "a request for card.act" do
    test "from a canvas and from an app is refused, and no prompt is drawn",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      lay!(ctx, "planner", %{})
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      bind!(main, "daily")
      verb!(view, main.id, :open, %{"ref" => "t:local.planner", "call" => 1}, 1)
      app = Frames.get(frames(view), {:app, "main", "t:local.planner"})

      for {frame, input} <- [{main, 2}, {app, 3}] do
        request = %{
          "operation" => "card.act",
          "args" => %{"acts" => [answer(made, hd(made.ids))]},
          "call" => 40 + input
        }

        verb!(view, frame.id, :request, request, input)

        assert answer!(view, frame.id, "decided") ==
                 %{"call" => 40 + input, "outcome" => "refused", "reason" => "invalid_argument"}

        refute has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="request"]))
      end

      assert assigns(view).requests == %{}
      assert cards(made) == before
    end
  end

  describe "the person's own act" do
    test "from the chat pane, from no frame, runs as before", %{user: user, athanor: athanor} do
      made = cards!(user, athanor)
      [first, _second] = made.ids
      own = person(user, athanor)
      act = Map.put(answer(made, first), "client_id", "c-own")

      assert {:ok, _} = PrismWeb.Ops.call_tool(own, "card/act", %{"acts" => [act]})
      assert %{card: %{answer: %{}}} = card(made, first)
    end
  end
end
