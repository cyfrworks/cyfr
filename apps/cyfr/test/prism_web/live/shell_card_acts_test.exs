# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellCardActsTest do
  @moduledoc """
  The dispatcher of a canvas's send of acts on cards (`card`): taken only
  from the canvas shown live, with no input of the person's asked, and
  held to the frame's thread, the acts the canvas declares, the cards
  its thread's stream publishes and each act's fields before it runs as
  `card.act`. A send that passes every check is written and answered
  accepted; one refused writes nothing.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Prism.Frames

  @all_acts ~w(answer.words dismiss change.words change.params)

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

  defp lay!(ctx, name, tincture, publisher \\ "local") do
    version = "1.0.0"

    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => publisher,
      "tincture" => Map.put(tincture, "entry", "index.html")
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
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
        publisher: publisher,
        publisher_id: "local|#{publisher}|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:#{publisher}.#{name}")
    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
  end

  # A canvas of `opts[:publisher]` (`local` unless named) installed as the
  # daily thread's, or the layout `opts[:layout]` names
  # (`{daily, workspace}`), working unless `trial: true` leaves it to be
  # trialled first. Its block is installed as written: no publish reads it
  # against the catalogue.
  defp canvas!(ctx, user, athanor, name, block, opts \\ []) do
    publisher = Keyword.get(opts, :publisher, "local")
    lay!(ctx, name, %{"canvas" => block}, publisher)

    unless opts[:trial] do
      {:ok, _} =
        Arca.CanvasVersions.publish(
          Sanctum.Context.actor(ctx),
          Prima.EntryRef.canvas_key(publisher, name),
          Map.merge(Arca.CanvasVersions.empty(), %{working: "1.0.0"}),
          0
        )
    end

    ref = "t:#{publisher}.#{name}"
    layout!(user, athanor, Keyword.get(opts, :layout, {ref, ref}))
  end

  # The shape a grant of a canvas declaring `block` recorded before
  # answer.words, when the parser read the act answer: the shape a twin
  # declaring answer.words derives, its declaration's acts read as
  # `block`'s.
  defp old_shape!(ctx, %{"acts" => acts} = block) do
    twin =
      Map.put(block, "acts", Enum.map(acts, &if(&1 == "answer", do: "answer.words", else: &1)))

    lay!(ctx, "oldtwin", %{"canvas" => twin})
    {:ok, input} = Sanctum.Consent.ShapeDerivation.shape_input(ctx, "t:local.oldtwin")

    {:ok, declaration} =
      Prima.Manifest.Tincture.from_manifest(%{
        "tincture" => %{"canvas" => twin, "entry" => "index.html"}
      })

    assert input.tincture_digest == Prima.Manifest.Tincture.digest(declaration)
    old = %{declaration | desktop: %{declaration.desktop | acts: acts}}

    {:ok, shape} =
      Sanctum.Consent.ShapeDigest.compute(%{
        input
        | source_ref: "t:local.oldboard",
          tincture_digest: Prima.Manifest.Tincture.digest(old)
      })

    shape
  end

  # The person's layout: the daily thread's canvas and a workspace thread's,
  # with no app placed.
  defp layout!(user, athanor, {daily, workspace}) do
    ctx = person(user, athanor)
    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(ctx)

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => %{
          "version" => 4,
          "daily" => daily,
          "workspace" => workspace,
          "postures" => %{}
        },
        "revision" => revision
      })
  end

  # A workspace thread of the person's, which runs the layout's `workspace`
  # canvas.
  defp workspace!(user, athanor) do
    actor = Sanctum.Context.actor(person(user, athanor))
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Work",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          content: "Work",
          payload: %{"ask" => "Work"}
        },
        pointer: %{author: actor.user_id, sent_by: "person", content: "Work", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    workspace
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

  # Questions Aqua put in the person's daily thread under a turn of its
  # own, which then ends: one a title of `titles`.
  defp cards!(user, athanor, titles \\ ["Ship it?", "Tag it?"]) do
    actor = Sanctum.Context.actor(person(user, athanor))
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    question = %{"asks" => "one", "choices" => ["Yes", "No"]}

    {:ok, made} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: Enum.map(titles, &Map.put(question, "title", &1))
      })

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    %{actor: actor, thread: daily, ids: Enum.map(made, & &1.id)}
  end

  # The card `id` as its thread reads it, whole: a send refused writes
  # nothing, so it reads the same after.
  defp card(%{actor: actor, thread: thread}, id) do
    {:ok, %{cards: cards}} = Arca.Cards.read(actor, thread.id)
    Enum.find_value(cards, fn %{card: card} = whole -> card.id == id && whole end)
  end

  defp cards(made), do: Enum.map(made.ids, &card(made, &1))

  # An answer that picks the card's first choice, under its question as
  # its stream publishes it.
  defp answer(made, id) do
    %{card: card} = card(made, id)
    %{"card" => id, "act" => "answer", "question" => Prima.Card.question(card), "picked" => [0]}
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

  defp handshake!(view, frame_id) do
    render_hook(view, "frame_handshake", %{"frame" => frame_id})
    assert_reply(view, %{"credential" => _} = reply)
    reply
  end

  # The thread the frame `frame` is bound to, written on its credential's
  # row as a mint for that thread writes it.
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
    test "from an app's frame, a validation trial's, and its thread's canvas hidden or frozen it is not run; nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      [first, _second] = made.ids
      acts = [answer(made, first)]
      lay!(ctx, "planner", %{})
      canvas!(ctx, user, athanor, "other", %{"data" => []})

      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts},
        layout: {"t:local.board", "t:local.other"}
      )

      work = workspace!(user, athanor)
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)

      # An app's frame, opened from the canvas.
      verb!(view, main.id, :open, %{"ref" => "t:local.planner", "call" => 1}, 1)
      app = Frames.get(frames(view), {:app, "daily", "t:local.planner"})
      assert send!(view, app.id, acts) == %{"outcome" => "cancelled"}

      # The canvas hidden behind another thread's, frozen there.
      render_hook(view, "switch_canvas", %{"canvas" => work.id})
      assert %{state: :frozen} = Frames.get(frames(view), {:canvas, "daily"})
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
      assert %{state: :live} = trial = Frames.get(frames(view), {:validation, "daily"})
      bind!(trial, "daily")

      assert send!(view, trial.id, [answer(made, hd(made.ids))]) == %{"outcome" => "cancelled"}
      assert cards(made) == before
    end

    test "asks no input: one with no ordinal is written and accepted, and so is the next; a press with none is still dropped",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      [first, second] = made.ids
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)

      assert send!(view, main.id, [answer(made, first)]) == %{"outcome" => "accepted"}
      assert send!(view, main.id, [answer(made, second)]) == %{"outcome" => "accepted"}

      assert [%{card: %{answer: %{picked: [0]}}}, %{card: %{answer: %{picked: [0]}}}] =
               cards(made)

      before = cards(made)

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
        {%{"data" => ["cards.changes"], "acts" => ["answer.words"]},
         [[answer(made, first), dismiss], 1]},
        {%{"data" => ["cards.changes"], "acts" => ["dismiss", "change.words"]},
         [[dismiss, answer(made, first)], 1]},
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

    test "declared acts with valid fields, on cards the stream publishes, are written and accepted",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      [first, second] = made.ids
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)

      for acts <- [
            [answer(made, first)],
            [
              %{
                "card" => second,
                "act" => "change",
                "set" => %{"title" => "Tag it now?", "params" => %{"lane" => "done"}}
              }
            ],
            [%{"card" => first, "act" => "dismiss"}]
          ],
          do: assert(send!(view, main.id, acts) == %{"outcome" => "accepted"})

      assert [
               %{card: %{stands: "dismissed", answer: %{picked: [0]}}},
               %{card: %{fields: %{"title" => "Tag it now?", "params" => %{"lane" => "done"}}}}
             ] = cards(made)
    end

    test "an act's fields the card grammar refuses, on a card the stream publishes, are refused invalid_argument, and nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      [first, _second] = made.ids
      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      # `{"x":"…"}` is eight bytes besides its string: 4,097 in all.
      past = %{"x" => String.duplicate("a", 4_089)}
      assert byte_size(Jason.encode!(past)) == 4_097

      # Fields the wire takes (`Prima.TinctureWire`) that the card grammar
      # refuses.
      for set <- [
            %{"title" => "Ship\nit?"},
            %{"text" => String.duplicate("é", 4_097)},
            %{"params" => past}
          ] do
        assert send!(view, main.id, [%{"card" => first, "act" => "change", "set" => set}]) ==
                 refused(0),
               inspect(Map.keys(set))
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

      test "is answered #{reason} at the first entry, across a #{change} change, before its cards' stream is read, and nothing more is written",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
        made = cards!(user, athanor)
        acts = [answer(made, hd(made.ids))]
        canvas!(ctx, user, athanor, @name, %{"data" => ["cards.changes"], "acts" => @all_acts})
        view = shell!(conn)
        main = canvas(view)
        handshake!(view, main.id)

        # Standing, the send is written.
        assert send!(view, main.id, acts) == %{"outcome" => "accepted"}
        before = cards(made)

        change!(person(user, athanor), @name, @change)
        assert %{state: :live} = canvas(view)

        assert send!(view, main.id, acts) ==
                 %{"outcome" => "refused", "reason" => @reason, "at" => 0}

        assert cards(made) == before
      end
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
      verb!(view, main.id, :open, %{"ref" => "t:local.planner", "call" => 1}, 1)
      app = Frames.get(frames(view), {:app, "daily", "t:local.planner"})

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

  describe "the one call, end to end" do
    # Aqua's cards in `thread` under a turn of its own, which then ends.
    defp aqua!(actor, thread, entries) do
      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      {:ok, results} = Arca.Cards.put(actor, turn.id, %{fence: turn.fence, cards: entries})

      {:ok, _} =
        Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      results
    end

    defp rows(actor, thread), do: Arca.ThreadStorage.messages(actor, thread.id)

    # A send naming a card the stream does not publish is refused whole at
    # that entry; a stale question and a closed card's change as the
    # operation refuses them.
    test "five acts in one send are written, accepted and told by the stream, and reach Aqua as one message but the change of params alone; a send it cannot hold is refused whole",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      # The turn the canvas's message opens stops before the test's paths go.
      Cyfr.Test.Sandbox.stop_work_on_exit()
      actor = Sanctum.Context.actor(person(user, athanor))
      {:ok, daily} = Arca.Test.Days.thread(actor)
      question = %{"asks" => "one", "choices" => ["Yes", "No"]}

      [ask, gone, words, cleared, held, other, stale, closed, group, inside] =
        aqua!(actor, daily, [
          Map.put(question, "title", "Ship it?"),
          %{"title" => "Old note"},
          %{"title" => "Words"},
          %{"title" => "Cleared", "text" => "something"},
          %{"title" => "Held"},
          Map.put(question, "title", "Tag it?"),
          Map.put(question, "title", "Stale?"),
          %{"title" => "Closed", "kind" => "task", "mark" => "done"},
          %{"as" => "g", "title" => "Errands", "kind" => "group"},
          %{"title" => "Hidden", "inside" => "g"}
        ])

      {:ok, _} =
        Arca.Cards.send(actor, daily.id, %{
          frame: daily.id,
          canvas: "t:alice.board:1.0.0",
          acts: [%{"card" => group.id, "act" => "dismiss"}],
          person_id: actor.user_id,
          origin: :interactive
        })

      # A card the stream publishes for another thread alone.
      {:ok, %{workspace: there}} =
        Arca.TurnStorage.open_workspace(actor, %{
          daily_id: daily.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Elsewhere",
          opened_from: "msg_ask",
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: actor.user_id,
            content: "Elsewhere",
            payload: %{"ask" => "Elsewhere"}
          },
          pointer: %{author: "aqua", sent_by: "aqua", content: "Elsewhere", payload: %{}},
          files: fn _thread, _message -> {:ok, []} end,
          person_id: actor.user_id,
          origin: :interactive
        })

      [%{id: elsewhere}] = aqua!(actor, there, [%{"title" => "There"}])

      made = %{actor: actor, thread: daily, ids: []}
      question_of = fn id -> Prima.Card.question(card(made, id).card) end
      stale_question = question_of.(stale.id)
      aqua!(actor, daily, [%{"card" => stale.key, "choices" => ["Now", "Later"]}])

      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.cards(actor, "daily"))
      # A send on the daily binding lands on today's daily thread, whichever
      # day's card it names.
      {:ok, today} = Aqua.Day.current(person(user, athanor))
      before = rows(actor, today)

      fine = %{
        "card" => ask.id,
        "act" => "answer",
        "question" => question_of.(ask.id),
        "picked" => [0]
      }

      answer = fn id, question ->
        %{"card" => id, "act" => "answer", "question" => question, "picked" => [0]}
      end

      for {bad, at} <- [
            {%{"card" => elsewhere, "act" => "dismiss"}, 1},
            {%{"card" => inside.id, "act" => "dismiss"}, 1}
          ] do
        assert send!(view, main.id, [%{"card" => held.id, "act" => "dismiss"}, bad]) ==
                 refused(at),
               inspect(bad)
      end

      # An answer naming another card's question, or the question as it
      # read before it changed, is the operation's conflict.
      for bad <- [answer.(ask.id, question_of.(other.id)), answer.(stale.id, stale_question)] do
        assert send!(view, main.id, [%{"card" => held.id, "act" => "dismiss"}, bad]) ==
                 %{"outcome" => "refused", "reason" => "conflict", "at" => 1},
               inspect(bad)
      end

      assert %{"outcome" => "refused", "at" => 0} =
               send!(view, main.id, [
                 %{"card" => closed.id, "act" => "change", "set" => %{"title" => "Open?"}}
               ])

      assert rows(actor, today) == before

      params = %{"x" => String.duplicate("a", 4_088)}
      assert byte_size(Jason.encode!(params)) == 4_096

      acts = [
        fine,
        %{"card" => gone.id, "act" => "dismiss"},
        %{"card" => words.id, "act" => "change", "set" => %{"text" => "one\ntwo\nthree"}},
        %{"card" => cleared.id, "act" => "change", "set" => %{"text" => ""}},
        %{"card" => held.id, "act" => "change", "set" => %{"params" => params}}
      ]

      assert send!(view, main.id, acts) == %{"outcome" => "accepted"}

      assert_receive %Cyfr.Bus.Cards{kind: :reset, id: "daily"}
      {:ok, items} = Cyfr.Providers.Cards.picture(person(user, athanor), "daily")
      pictured = Map.new(items, &{&1.id, &1})

      assert %{answer: %{"picked" => ["Yes"]}, waits: false} = pictured[ask.id]
      refute Map.has_key?(pictured, gone.id)
      assert %{text: "one\ntwo\nthree"} = pictured[words.id]
      assert %{params: ^params} = pictured[held.id]
      assert %{text: ""} = pictured[cleared.id]

      # Once its rows are five seconds old, the thread takes one message
      # from the canvas listing the five acts.
      at = DateTime.add(DateTime.utc_now(), -5, :second)

      Arca.Repo.update_all(
        from(m in Arca.Schemas.Message,
          where: m.thread_id == ^today.id and m.kind == "card",
          where: m.sent_by == ^Prima.Author.system()
        ),
        set: [inserted_at: at]
      )

      # Two records: the opening of "Elsewhere" and the canvas's send.
      assert {:ok, %{"applied" => 2}} =
               Aqua.Crew.drain(Arca.Test.SuiteBoot.instance(), athanor.id)

      assert [message] =
               Enum.filter(
                 rows(actor, today),
                 &is_map(Arca.ThreadStorage.payload(&1)["card_send"])
               )

      # The change of params alone is told to no one: Aqua reads it with
      # the card.
      told = Arca.ThreadStorage.payload(message)["card_send"]["acts"]
      assert Enum.map(told, & &1["card"]) == Enum.map(acts, & &1["card"]) -- [held.id]

      # What Aqua's turn reads of it: a line an act, under the canvas's
      # heading, as the crew's case reads two in the model's request.
      assert message.content == Aqua.Reader.canvas_sent(told)

      for title <- ["Ship it?", "Old note", "Words", "Cleared"],
          do: assert(message.content =~ "«#{title}»")

      refute message.content =~ "«Held»"

      assert {:ok, %{agent: "aqua", thread_id: thread_id}} =
               Aqua.Tape.turn(person(user, athanor), message.turn_id)

      assert thread_id == today.id
    end

    test "a canvas answers a card that asks many with two picks and words in one act, and the " <>
           "delivery tells Aqua one message holding both labels and the words, with no quiet wait",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      Cyfr.Test.Sandbox.stop_work_on_exit()
      actor = Sanctum.Context.actor(person(user, athanor))
      {:ok, daily} = Arca.Test.Days.thread(actor)

      [many] =
        aqua!(actor, daily, [
          %{
            "title" => "What comes over?",
            "asks" => "many",
            "choices" => ["Pages", "Feeds", "Comments"]
          }
        ])

      canvas!(ctx, user, athanor, "board", %{"data" => ["cards.changes"], "acts" => @all_acts})
      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      {:ok, today} = Aqua.Day.current(person(user, athanor))
      %{card: card} = card(%{actor: actor, thread: today}, many.id)

      answer = %{
        "card" => many.id,
        "act" => "answer",
        "question" => Prima.Card.question(card),
        "picked" => [0, 2],
        "words" => "and the drafts"
      }

      assert send!(view, main.id, [answer]) == %{"outcome" => "accepted"}

      assert %{card: %{answer: %{labels: ["Pages", "Comments"], words: "and the drafts"}}} =
               card(%{actor: actor, thread: today}, many.id)

      # Drained by hand at once: an answer waits on no quiet.
      assert {:ok, %{"applied" => 1}} =
               Aqua.Crew.drain(Arca.Test.SuiteBoot.instance(), athanor.id)

      assert [message] =
               Enum.filter(
                 rows(actor, today),
                 &is_map(Arca.ThreadStorage.payload(&1)["card_send"])
               )

      for said <- ["«Pages»", "«Comments»", "and the drafts"],
          do: assert(message.content =~ said, said)
    end
  end

  describe "a canvas whose version declares answer, the act answer.words replaced" do
    test "reads as no canvas: the shell opens no frame of it and draws the picker, and the " <>
           "grant the person made for it before answer.words confers nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      made = cards!(user, athanor)
      before = cards(made)
      block = %{"data" => ["cards.changes"], "acts" => ["answer", "dismiss"]}
      shape = old_shape!(ctx, block)
      canvas!(ctx, user, athanor, "oldboard", block)

      # The person's grant as it was made before answer.words: its head's
      # shape the old declaration's own, the act answer in it.
      ref = "t:local.oldboard"

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{
            id: "prof_oldboard",
            kind: :owner,
            source_ref: ref,
            label: "default",
            status: :active
          },
          %{
            id: "cons_oldboard",
            revision: 2,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: shape,
            commit_digest: "sha256:commit",
            resolved_policy: Sanctum.Test.ConsentFixtures.empty_policy(ref),
            activation: %{ref => "sha256:act"}
          }
        )

      assert {:ok, %{shape_digest: ^shape, revision: 2}} =
               Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), "prof_oldboard")

      assert {:error, _confers_nothing} =
               Sanctum.Consent.TinctureGrant.fetch(person(user, athanor), "#{ref}:1.0.0")

      assert {:error, %Prima.Refusal{}} =
               Emissary.Web.FrameAdmission.declaration(%{
                 "name" => "oldboard",
                 "version" => "1.0.0",
                 "publisher" => "local",
                 "tincture" => %{"canvas" => block, "entry" => "index.html"}
               })

      view = shell!(conn)

      assert canvas(view) == nil
      assert render(view) =~ ~s(id="shell-picker")
      assert cards(made) == before
    end
  end

  describe "no rule by publisher" do
    # Each canvas in turn, installed, granted and drawing the daily thread
    # alone: two publishers' grants of one name are never held at once.
    test "another publisher's canvas sends acts with no input as the person's own does, and Aqua is told the same but for the canvas",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      # The turns the canvases' messages open stop before the test's paths go.
      Cyfr.Test.Sandbox.stop_work_on_exit()
      block = %{"data" => ["cards.changes"], "acts" => @all_acts}

      told =
        for publisher <- ["local", "alice"] do
          made = cards!(user, athanor, ["Ship it?", "Tag it?", "Note it?"])
          [first, second, third] = made.ids
          canvas!(ctx, user, athanor, "garden", block, publisher: publisher)
          view = shell!(conn)
          assert %{state: :live, reference: %{publisher: ^publisher}} = main = canvas(view)
          handshake!(view, main.id)

          acts = [
            answer(made, first),
            %{"card" => second, "act" => "dismiss"},
            %{"card" => third, "act" => "change", "set" => %{"title" => "Noted?"}}
          ]

          assert send!(view, main.id, acts) == %{"outcome" => "accepted"}
          assert assigns(view).grant_prompts == %{}
          assert assigns(view).requests == %{}
          refute has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="request"]))
          assert %{card: %{answer: %{picked: [0]}}} = card(made, first)
          canvas_ref = "t:#{publisher}.garden:1.0.0"
          assert %{card: %{dismissal: %{canvas: ^canvas_ref}}} = card(made, second)
          assert %{card: %{fields: %{"title" => "Noted?"}}} = card(made, third)

          # Once its rows are five seconds old, today's daily thread takes
          # the canvas's message.
          {:ok, today} = Aqua.Day.current(person(user, athanor))

          Arca.Repo.update_all(
            from(m in Arca.Schemas.Message,
              where: m.thread_id == ^today.id and m.kind == "card",
              where: m.sent_by == ^Prima.Author.system()
            ),
            set: [inserted_at: DateTime.add(DateTime.utc_now(), -5, :second)]
          )

          assert {:ok, %{"applied" => 1}} =
                   Aqua.Crew.drain(Arca.Test.SuiteBoot.instance(), athanor.id)

          [message] =
            made.actor
            |> rows(today)
            |> Enum.filter(&is_map(Arca.ThreadStorage.payload(&1)["card_send"]))
            |> Enum.take(-1)

          # Each turn of the loop puts its cards on another test day.
          message.content
          |> String.replace(canvas_ref, "CANVAS")
          |> String.replace(~r/Card \d{4}-\d{2}-\d{2}\//, "Card DAY/")
        end

      assert [own, theirs] = told
      assert own =~ "CANVAS"
      assert theirs == own
    end
  end

  describe "an act from no frame" do
    test "the person's own session is refused, and the card stands as it was",
         %{user: user, athanor: athanor} do
      made = cards!(user, athanor)
      [first, _second] = made.ids
      own = person(user, athanor)
      before = card(made, first)

      assert {:error, :card_not_by_canvas} =
               PrismWeb.Ops.call_tool(own, "card/act", %{"acts" => [answer(made, first)]})

      assert card(made, first) == before
      assert %{card: %{answer: nil, waits: true}} = before
    end
  end
end
