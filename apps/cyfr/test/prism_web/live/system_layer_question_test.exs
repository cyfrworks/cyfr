# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayerQuestionTest.Host do
  @moduledoc false
  # A page mounted through the context guard with the page's listening
  # layer, as the shell mounts it; `listen` mounts it as the desktop's
  # (`:own`) or the panel's (`false`) instead.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, session, socket),
    do: {:ok, assign(socket, test: session["test"], listen: Map.get(session, "listen", true))}

  @impl true
  def handle_info(message, socket) do
    send(socket.assigns.test, {:host, message})
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={PrismWeb.SystemLayer}
      id="system-layer"
      context={@context}
      listen={@listen}
    />
    """
  end
end

defmodule PrismWeb.SystemLayerQuestionTest.GuestHost do
  @moduledoc false
  # A page holding a context it was handed, with a layer that does not
  # listen: a client no session backs, whose prompts the test places.
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket), do: {:ok, assign(socket, context: session["context"])}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={PrismWeb.SystemLayer}
      id="system-layer"
      context={@context}
      listen={false}
    />
    """
  end
end

defmodule PrismWeb.SystemLayerQuestionTest do
  @moduledoc """
  A question as the page's layer draws it: on every open screen of the
  person's, one card per question however the read and the fact race;
  CYFR's frame around the reagent's words, which stay inside their block;
  each line kind's sentence, and a credential line's fitting entries to
  choose from; each choice sending the answer it names, and a closed card
  "Don't allow", once; a question its run left taking always or no alone;
  and the card leaving when its question stops waiting.

  Questions are opened with no runner (`Cyfr.Test.QuestionFixtures`).
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.QuestionFixtures, as: Q
  alias PrismWeb.SystemLayer.{Prompt, Question}
  alias PrismWeb.SystemLayerQuestionTest.{GuestHost, Host}
  alias Sanctum.Context

  @answered [:cyfr, :sanctum, :question, :answered]

  # What a card offers while somebody waits, for a caller CYFR knows.
  @known ~w(allow_once allow_minutes_this_caller allow_always_this_caller)

  setup %{conn: conn} do
    Q.isolate!()
    Sanctum.Test.Newcomers.directory!()

    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    reagent = Q.reagent!(ctx)

    test = self()
    handler = "question-answered-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        @answered,
        fn _event, _measurements, meta, _config -> send(test, {:answered, meta.ref}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    # Each `question.answer` the gate admits, wherever it came from: a
    # repeat is counted where it is dispatched, not by what it won.
    dispatched = "question-dispatched-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        dispatched,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _event, _measurements, meta, _config ->
          if meta[:tool] == "question" and meta[:action] == "answer",
            do: send(test, :answer_dispatched)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(dispatched) end)

    %{conn: conn, user: user, athanor: athanor, ctx: ctx, reagent: reagent}
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp screen!(%{conn: conn, athanor: athanor}, session \\ %{}) do
    {:ok, view, _html} =
      live_isolated(conn, Host,
        session: view_session(Map.merge(%{"athanor_id" => athanor.id, "test" => self()}, session))
      )

    view
  end

  defp open_prompt(view) do
    case Regex.run(~r/data-prompt-id="([^"]+)"/, render(view)) do
      [_, id] -> id
      nil -> nil
    end
  end

  defp shows!(view, prompt_id, what \\ "the card"),
    do: wait_until(fn -> open_prompt(view) == prompt_id end, 2_000, what)

  defp layer_assigns(view) do
    {by_cid, _ids, _next} = :sys.get_state(view.pid).components

    Enum.find_value(by_cid, fn {_cid, entry} ->
      if elem(entry, 0) == PrismWeb.SystemLayer and elem(entry, 1) == "system-layer",
        do: elem(entry, 2)
    end)
  end

  defp view_context(view), do: :sys.get_state(view.pid).socket.assigns.context

  defp deny(view), do: view |> element(~s([data-test="prompt-dismiss"])) |> render_click()

  defp allow_for(view, minutes) do
    view
    |> form("#system-layer form:has([data-test=question-minutes])", %{"minutes" => minutes})
    |> render_submit()
  end

  defp choose(view, choice) do
    view |> element(~s([data-test="question-choice"][data-choice="#{choice}"])) |> render_click()
  end

  # The choices the card offers, in their order: every one, and the
  # caller's row alone.
  defp offered(view, within \\ ""),
    do:
      view
      |> render()
      |> find(within <> ~s([data-test="question-choice"]))
      |> Enum.map(&hd(LazyHTML.attribute(&1, "data-choice")))

  defp row_offered(view), do: offered(view, ~s([data-test="question-caller-row"] ))

  # The open card's heading as a person reads it.
  defp heading(view) do
    [title] = find(render(view), "#system-layer-title")
    title |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp end_views, do: Cyfr.Test.Sandbox.end_views()

  # The person's athanor under a client that cannot confirm: a guest's
  # context, as a frame's is.
  defp guest_context(ctx) do
    [
      instance: ctx.instance,
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      permissions: [:*],
      scope: :athanor,
      auth_method: :tincture,
      via: :frame,
      authenticated: true
    ]
    |> Context.build()
    |> Context.enter_guest()
  end

  # The elements `selector` matches in rendered HTML or in one element.
  defp find(html, selector) when is_binary(html), do: find(LazyHTML.from_fragment(html), selector)
  defp find(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.to_list()

  # ---------------------------------------------------------------------------
  # Where it is drawn
  # ---------------------------------------------------------------------------

  describe "the card" do
    test "is drawn on two screens of the person, and on one opened while it waits", setup do
      first = screen!(setup)
      second = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)

      for view <- [first, second] do
        shows!(view, id)

        assert has_element?(
                 view,
                 "#system-layer-title",
                 "You are trying to use tables to delete a table"
               )

        assert has_element?(view, ~s([data-test="question-reagent"]), "local.tables")
        assert has_element?(view, ~s([data-test="question-started-by"]), "you")

        frame =
          view
          |> render()
          |> find(~s([data-test="question-frame"]))
          |> hd()
          |> LazyHTML.text()
          |> String.split()
          |> Enum.join(" ")

        assert frame =~
                 ~r/^Started by you Reagent local\.tables Waits until ?\d{4}-\d\d-\d\d \d\d:\d\d UTC/

        assert has_element?(
                 view,
                 ~s([data-test="question-frame"] time.whitespace-nowrap[data-local="clock"])
               )

        # The reagent's operation comes straight under the sentence, with
        # no caption, and the line of its publisher after it.
        refute render(view) =~ "The reagent says"
        refute has_element?(view, "#system-layer figcaption")

        assert has_element?(
                 view,
                 ~s([data-test="question-words"] + [data-test="question-frame"])
               )

        # In the person's own time zone, as the layer's script writes it,
        # and in UTC until it does.
        assert has_element?(
                 view,
                 ~s(time[data-test="question-deadline"][data-local][datetime$="Z"]),
                 ~r/\A\s*\d{4}-\d\d-\d\d \d\d:\d\d UTC\s*\z/
               )

        assert has_element?(
                 view,
                 ~s(#system-layer-title [data-test="question-summary"]),
                 "Drop the table users in the project acme"
               )

        assert has_element?(view, ~s([data-test="question-operation"]), "DROP TABLE users;")
        assert length(find(render(view), ~s([data-test="question-choice"]))) == 3
      end

      # A screen opened while it waits reads it at its first open.
      third = screen!(setup)
      assert open_prompt(third) == id
      end_views()
    end

    test "takes its first focus on its heading, which is no Tab stop, and not on a choice or the block",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      # The browser half focuses the one element marked `data-focus-first`
      # (`firstFocus` in assets/js/system_layer/index.js).
      assert [heading] = find(render(view), "[data-focus-first]")
      assert LazyHTML.tag(heading) == ["h2"]
      assert LazyHTML.attribute(heading, "tabindex") == ["-1"]
      assert heading(view) =~ "trying to use tables to delete a table"
      end_views()
    end

    test "asks Allow this? in one group named for the caller, this time only, for minutes or " <>
           "always, draws every answer alike, one under another, and wraps its line at a word",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      html = render(view)

      assert has_element?(view, ~s([data-test="question-choices"] > p), "Allow this?")

      # Each group named by its heading, and its buttons in the person's words.
      label = fn el -> el |> LazyHTML.text() |> String.split() |> Enum.join(" ") end

      [fieldset] = find(html, ~s(fieldset[data-test="question-caller-row"]))
      assert fieldset |> find("legend") |> hd() |> label.() == "For you"

      assert fieldset |> find("button") |> Enum.map(label) ==
               ["This time only", "For the next", "Always"]

      # The middle one's number is picked beside its button, 10 at first; the
      # card read again leaves what the browser holds there.
      assert has_element?(view, ~s{form:has([data-test="question-minutes"])}, "minutes")
      picks = ~s([phx-update="ignore"] > select[data-test="question-minutes"] > option)
      assert html |> find(picks) |> Enum.map(label) == ~w(2 5 10 30 60)
      assert [ten] = find(html, picks <> "[selected]")
      assert LazyHTML.attribute(ten, "value") == ["10"]

      # No card offers an answer for every caller.
      refute has_element?(view, ~s([data-test="question-any-caller"]))
      refute render(view) =~ "allow_always_any_caller"

      # No answer is the filled one: the lasting one is no default. The
      # minutes' one is flat where its number joins it.
      buttons = find(html, ~s([data-test="question-choice"]))
      classes = Enum.map(buttons, &hd(LazyHTML.attribute(&1, "class")))
      classes = Enum.map(classes, &String.replace(&1, " shrink-0 rounded-r-none", ""))
      assert length(classes) == 3
      refute Enum.any?(classes, &(&1 =~ "bg-accent-primary"))
      assert classes |> Enum.uniq() |> length() == 1
      assert hd(classes) =~ "min-h-11"

      [row] = find(html, ~s([data-test="question-caller-row"] > div))
      row = row |> LazyHTML.attribute("class") |> hd() |> String.split()
      assert "flex-col" in row

      [title] = find(html, "#system-layer-title")

      assert "[overflow-wrap:anywhere]" in (title
                                            |> LazyHTML.attribute("class")
                                            |> hd()
                                            |> String.split())

      # The full names in Details wrap at a word, as the sentence does.
      for hook <- ~w(question-started-by question-reagent) do
        [name] = find(html, ~s([data-test="#{hook}"]))
        name = name |> LazyHTML.attribute("class") |> hd() |> String.split()
        assert "[overflow-wrap:anywhere]" in name
        refute "break-all" in name
      end

      end_views()
    end

    test "keeps its operation, full names and deadline behind Details, closed on each new card " <>
           "and left as the person sets it through every re-render, with the time left beside it",
         setup do
      view = screen!(setup)
      {first_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      html = render(view)

      [details] = find(html, ~s(details[data-test="question-details"]))
      assert LazyHTML.attribute(details, "open") == []
      assert details |> find("summary") |> hd() |> LazyHTML.text() |> String.trim() == "Details"

      for hook <-
            ~w(question-block question-started-by question-reagent question-deadline question-operation),
          do: assert(length(find(details, ~s([data-test="#{hook}"]))) == 1, hook)

      # The browser's `open` is the person's: no patch of the card sets it.
      [mounted] = LazyHTML.attribute(details, "phx-mounted")
      assert mounted =~ "ignore_attrs"
      assert mounted =~ ~s("open")
      [id] = LazyHTML.attribute(details, "id")

      # The time left, outside Details, from the deadline the card carries.
      deadline = DateTime.to_iso8601(Q.row(setup.ctx, ref).deadline)
      [countdown] = find(html, ~s(time[data-test="question-countdown"][data-countdown]))
      assert LazyHTML.attribute(countdown, "datetime") == [deadline]
      assert find(details, ~s([data-test="question-countdown"])) == []

      # Another card queuing behind re-renders this one: the same Details.
      {_second_run, second} = Q.open!(setup.ctx, setup.reagent)

      wait_until(
        fn -> length(layer_assigns(view).queue) == 1 end,
        2_000,
        "the second card queued"
      )

      [again] = find(render(view), ~s(details[data-test="question-details"]))
      assert LazyHTML.attribute(again, "id") == [id]

      # The next card is a new Details, closed again.
      Q.end!(setup.ctx, first_run, :withdrawn)
      shows!(view, Prompt.question_id(second), "the second card")
      [next] = find(render(view), ~s(details[data-test="question-details"]))
      refute LazyHTML.attribute(next, "id") == [id]
      assert LazyHTML.attribute(next, "open") == []
      end_views()
    end

    # The foot sticks to the end of what scrolls (`sticky bottom-0` within the
    # card's own scroller), so nothing the card shows pushes its no away.
    test "keeps Don't allow in view whatever it shows, in a foot the rest scrolls under", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      foot = ~s([data-kind="question"].overflow-y-auto > .sticky.bottom-0)
      html = render(view)
      assert [_no] = find(html, foot <> ~s( [data-test="prompt-dismiss"]))
      assert [_no] = find(html, ~s([data-test="prompt-dismiss"]))
      assert find(html, foot <> " details") == []
      end_views()
    end

    test "takes focus on its sentence, then Tab to Details, its operation and the groups",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      # In document order, which is the order Tab takes: the sentence the
      # browser half focuses first, then each stop.
      stops =
        render(view)
        |> find("#system-layer-dialog :is(button, summary, select, [tabindex])")
        |> Enum.map(&(List.first(LazyHTML.attribute(&1, "data-test")) || hd(LazyHTML.tag(&1))))

      assert stops == [
               "h2",
               "summary",
               "question-block",
               "question-choice",
               "question-choice",
               "question-minutes",
               "question-choice",
               "prompt-dismiss"
             ]

      end_views()
    end

    test "is drawn by neither the desktop's layer nor the panel's", setup do
      desktop = screen!(setup, %{"listen" => :own})
      panel = screen!(setup, %{"listen" => false})
      page = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)

      shows!(page, Prompt.question_id(ref))
      assert open_prompt(desktop) == nil
      assert open_prompt(panel) == nil

      # Nor at an open of the stream: a desktop mounted while it waits.
      assert open_prompt(screen!(setup, %{"listen" => :own})) == nil
      end_views()
    end

    test "a fact heard again draws no second card", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      ctx = view_context(view)
      actor = Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.prompts(actor, ctx.user_id),
          Cyfr.Bus.Prompt.new(actor, :question, :opened, ref: ref)
        )

      render(view)
      assert %{current: %{id: ^id}, queue: []} = layer_assigns(view)
      end_views()
    end

    test "a stream opened again reads what waits and draws no second card", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      # The listener's deadline: the layer opens the stream again and reads
      # every waiting question afresh.
      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        listen: :ended
      )

      render(view)
      assert %{current: %{id: ^id}, queue: [], listening: %{pid: pid}} = layer_assigns(view)
      assert is_pid(pid)
      end_views()
    end

    test "is headed with who started the run in a person's words, as that caller's row is, " <>
           "and offers one unknown no answer that lasts",
         setup do
      view = screen!(setup)

      # Each caller: its full words (Details), its name in the sentence and
      # in its group (italic), the sentence, and its row.
      for {caller, words, name, group_word, headline, row} <- [
            {"person", "you", nil, nil, "You are trying to use tables to delete a table", @known},
            {"agent:aqua", "the assistant aqua", "aqua", "aqua",
             "aqua is trying to use tables to delete a table", @known},
            {"tincture:local.board", "the tincture local.board", "board", "board",
             "board is trying to use tables to delete a table", @known},
            # A publisher may hold dots; the app's own name never does.
            {"tincture:stripe.com.q-asker", "the tincture stripe.com.q-asker", "q-asker",
             "q-asker", "q-asker is trying to use tables to delete a table", @known},
            {"device:pcl_0123456789abcdef", "a paired device (…abcdef)",
             "A paired device (…abcdef)", "a paired device (…abcdef)",
             "A paired device (…abcdef) is trying to use tables to delete a table", @known},
            {"unknown", "someone CYFR does not know", "Someone CYFR does not know",
             "someone CYFR does not know",
             "Someone CYFR does not know is trying to use tables to delete a table",
             ["allow_once"]}
          ] do
        {run, ref} =
          Q.open!(setup.ctx, setup.reagent,
            caller: caller,
            request: %{summary: "drop the table users in the project acme"}
          )

        shows!(view, Prompt.question_id(ref))
        # The sentence names who started it, whom the answers below cover;
        # the line under it names the reagent, and not the caller again.
        assert heading(view) ==
                 headline <> " and it will drop the table users in the project acme."

        # The caller's own name, in italics; the card's words for one with
        # none, the same way; and its full name in Details.
        html = render(view)

        assert Enum.map(
                 find(html, ~s(#system-layer-title em[data-test="question-caller"])),
                 &LazyHTML.text/1
               ) ==
                 List.wrap(name)

        assert [reagent] =
                 find(html, ~s(#system-layer-title strong[data-test="question-reagent-name"]))

        assert LazyHTML.text(reagent) == "tables"
        [started_by] = find(html, ~s([data-test="question-started-by"]))
        assert String.trim(LazyHTML.text(started_by)) == words

        # A tincture that started it is met with the word's plain sentence.
        assert Enum.map(
                 find(html, ~s([data-test="question"] [data-glossary="tincture"])),
                 &String.trim(LazyHTML.text(&1))
               ) ==
                 if(String.starts_with?(caller, "tincture:"),
                   do: [Prima.Glossary.sentence(:tincture)],
                   else: []
                 )

        assert has_element?(view, ~s([data-test="question-reagent"]), "local.tables")
        # The row is a group named by its heading, holding the row's
        # buttons and not the answer for anyone below it.
        html = render(view)
        [group] = find(html, ~s([data-test="question-caller-row"]))
        assert LazyHTML.tag(group) == ["fieldset"]
        [legend] = find(html, ~s(fieldset[data-test="question-caller-row"] > legend))

        assert legend |> LazyHTML.text() |> String.split() |> Enum.join(" ") ==
                 "For #{group_word || "you"}"

        assert Enum.map(find(legend, ~s(em[data-test="question-group-caller"])), &LazyHTML.text/1) ==
                 List.wrap(group_word)

        assert Enum.map(find(group, "button"), &hd(LazyHTML.attribute(&1, "data-choice"))) == row
        assert row_offered(view) == row
        assert offered(view) == row

        if caller == "unknown",
          do:
            assert(
              has_element?(view, ~s([data-test="question-caller-row"] button), "This time only")
            )

        Q.end!(setup.ctx, run, :withdrawn)
        wait_until(fn -> open_prompt(view) == nil end, 2_000, "the card gone")
      end

      end_views()
    end
  end

  # A visit of a shared tincture runs as its owner's, in their athanor
  # (`Opus.Tincture`): its question goes to the owner, and their "always"
  # on a shared tincture's line lets every later visit through too.
  describe "a shared tincture's card" do
    test "a visit's names the visitor beside the tincture, says it is shared and, left, that " <>
           "the visitor waits; the owner's own run's says it is shared and names nobody",
         setup do
      view = screen!(setup)
      visitor = test_user(%{name: "Vera Visitor"})

      %{
        id: Prima.UUID7.generate_id("shr"),
        athanor_id: setup.athanor.id,
        publisher: "local",
        name: "board",
        audience: "everyone",
        created_by: setup.user.user_id
      }
      |> Arca.Schemas.Share.changeset()
      |> Arca.Repo.insert!()

      run = visit!(setup, visitor.user_id)
      request = Q.request(%{summary: "drop the table users"})
      assert {:answer, :asked} = Sanctum.Questions.ask(setup.ctx, run, 1, request)

      {:ok, %{ref: ref}} =
        Arca.Questions.by_key(Context.actor(setup.ctx), setup.user.user_id, run.attempt_id, 1)

      shows!(view, Prompt.question_id(ref))

      assert heading(view) ==
               "Vera Visitor is using board, which is trying to use tables to delete a table " <>
                 "and it will drop the table users."

      assert has_element?(view, ~s([data-test="question-visited-by"]), "Vera Visitor")
      assert has_element?(view, ~s([data-test="question-shared"]))

      assert has_element?(
               view,
               ~s([data-test="question-left"]),
               "Vera Visitor is waiting for you"
             )

      refute render(view) =~ "Nobody was watching"
      assert offered(view) == ["allow_always_this_caller"]

      # A left question outlives its run: no, once, ends it.
      {:ok, no} = Prima.Question.Answer.decode(%{"effect" => "deny", "lasts" => "once"})
      assert {:ok, _denied} = Sanctum.Questions.answer(setup.ctx, ref, no)
      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the card gone")

      {own, ref} = Q.open!(setup.ctx, setup.reagent, caller: "tincture:local.board")
      shows!(view, Prompt.question_id(ref))
      assert heading(view) =~ "board is trying to use tables"
      assert has_element?(view, ~s([data-test="question-shared"]))
      refute has_element?(view, ~s([data-test="question-visited-by"]))
      refute has_element?(view, ~s([data-test="question-visitor"]))

      Q.end!(setup.ctx, own, :withdrawn)
      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the card gone")

      # A tincture shared with nobody: no word of sharing.
      {other, ref} = Q.open!(setup.ctx, setup.reagent, caller: "tincture:local.notes")
      shows!(view, Prompt.question_id(ref))
      refute has_element?(view, ~s([data-test="question-shared"]))
      Q.end!(setup.ctx, other, :withdrawn)

      end_views()
    end

    # A running root of the fixture's reagent in the person's athanor, a
    # visit of the tincture `local.board` by `visitor_id`, admitted with
    # that person's use of a share (`Cyfr.Test.Visit.use!/2`).
    defp visit!(setup, visitor_id) do
      ctx = setup.ctx
      id = Prima.UUID7.execution_id()
      reference = Prima.EntryRef.build("r", "local", setup.reagent.name, setup.reagent.version)

      {:ok, grant} =
        Sanctum.ExecutionStanding.capture(
          Context.internal(ctx.instance,
            athanor_id: ctx.athanor_id,
            scope: :athanor,
            via: :system
          )
        )

      {:ok, %{attempt: attempt}} =
        Arca.Execution.admit(
          ctx.instance,
          %{
            id: id,
            root_execution_id: id,
            reference: reference,
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            function: "api#run",
            origin: :interactive
          },
          boot_id: "node@test",
          lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
          grant: grant,
          verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1),
          share_use: Cyfr.Test.Visit.use!(ctx, visitor_id)
        )

      %{
        execution_id: id,
        attempt_id: attempt.attempt,
        root_execution_id: id,
        reagent_ref: reference,
        release_digest: setup.reagent.release_digest,
        caller: "tincture:local.board",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second)
      }
    end
  end

  describe "the pages that draw it" do
    # Every signed-in page of the console, mounted while a question and
    # another client's confirmation both wait, draws each once, in its one
    # listening layer, and hears the layer's reports through its hook;
    # `/chat` forwards to the desktop and draws nothing of its own. A page
    # added without the layer, or without its hook, fails here.
    test "are every signed-in page, each drawing another client's confirmation too", setup do
      other = other_session!(setup.ctx)

      assert {:error, {:confirmation_required, %{id: id}}} =
               PrismWeb.Ops.call_tool(other, "vault.create", %{
                 "name" => "pages-#{System.unique_integer([:positive])}",
                 "kind" => "api_key",
                 "fields" => %{"KEY" => "x"},
                 "destination" => %{"hosts" => ["api.example.com"]}
               })

      confirmation = Prompt.confirmation_id(Prima.Confirmation.ref(id))
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      question = Prompt.question_id(ref)
      pages = signed_in_pages(workspace!(setup.ctx))

      # A workspace thread's address is opened naming a thread and naming none.
      entries = Enum.map(pages, &elem(&1, 0))
      assert "/a/:athanor/workspace/:id" in entries
      assert "/a/:athanor/workspace/:id (missing)" in entries

      for {entry, url} <- pages do
        case drawn_on(setup.conn, url) do
          :redirect ->
            assert entry == "/chat"

          {ids, hooked?} ->
            assert Enum.count(ids, &(&1 == question)) == 1, "#{entry}: #{inspect(ids)}"
            assert Enum.count(ids, &(&1 == confirmation)) == 1, "#{entry}: #{inspect(ids)}"
            assert hooked?, "#{entry} draws the layer without its hook"
        end
      end

      end_views()
    end

    test "take the card's answer, and the page goes on", setup do
      for {entry, url} <- signed_in_pages(workspace!(setup.ctx)), entry != "/chat" do
        {:ok, view, _html} = live(setup.conn, url)
        {_run, ref} = Q.open!(setup.ctx, setup.reagent)
        id = Prompt.question_id(ref)
        shows!(view, id, "the card on #{entry}")

        choose(view, "allow_once")
        assert_receive {:answered, ^ref}, 2_000, entry
        assert Q.row(setup.ctx, ref).state == "allowed", entry
        wait_until(fn -> open_prompt(view) != id end, 2_000, "the card leaving #{entry}")
        assert Process.alive?(view.pid), entry
      end

      refute_received {:answered, _again}
      end_views()
    end

    # A workspace thread of the person's, as its opening leaves it.
    defp workspace!(ctx) do
      id = Prima.UUID7.generate_id("thread")
      now = DateTime.utc_now()

      {1, _} =
        Arca.Repo.insert_all(Arca.Schemas.Thread, [
          %{
            id: id,
            athanor_id: ctx.athanor_id,
            kind: "workspace",
            workspace_state: "done",
            title: "Probe",
            created_by: Prima.Author.system(),
            last_message_at: now,
            inserted_at: now,
            updated_at: now
          }
        ])

      id
    end

    # Each signed-in route as a page to open, the workspace's twice: one
    # that is there and one that is not.
    defp signed_in_pages(workspace) do
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      for path <- signed_in_paths(),
          {entry, id} <-
            if(String.contains?(path, ":id"),
              do: [{path, workspace}, {path <> " (missing)", "wst_none"}],
              else: [{path, nil}]
            ) do
        url =
          path
          |> String.replace(":athanor", route)
          |> String.replace(":ref", "r:local.tables:1.0.0")
          |> String.replace(":share", Prima.UUID7.generate_id("shr"))
          |> then(&if(id, do: String.replace(&1, ":id", id), else: &1))

        {entry, url}
      end
    end

    defp signed_in_paths do
      Cyfr.Boundaries.router().__routes__()
      |> Enum.filter(&(&1.metadata[:auth] == :browser_authenticated))
      |> Enum.map(& &1.path)
      |> Enum.uniq()
    end

    # The prompts every system layer of the page holds, open or waiting,
    # and whether the page mounts the layer's hook (`PrismWeb.SystemLayer.Hook`);
    # `:redirect` for a route that sends the browser elsewhere.
    defp drawn_on(conn, url) do
      case live(conn, url) do
        {:ok, view, _html} ->
          render(view)
          state = :sys.get_state(view.pid)
          {by_cid, _ids, _next} = state.components

          ids =
            for {_cid, entry} <- by_cid,
                elem(entry, 0) == PrismWeb.SystemLayer,
                %{current: current, queue: queue} = elem(entry, 2),
                prompt <- [current | queue],
                prompt != nil,
                do: prompt.id

          hooks = state.socket.private.lifecycle.handle_info
          {ids, Enum.any?(hooks, &(&1.id == PrismWeb.SystemLayer.Hook))}

        {:error, {_redirect, _to}} ->
          :redirect
      end
    end

    defp other_session!(ctx) do
      {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

      {:ok, other} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          focus: ctx.athanor_id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      other
    end
  end

  describe "a read that races the fact" do
    # The page mounts while its layer's first read of the waiting
    # questions is held in the page's own process, before the read
    # (`:admitted`, the gate's admission of `question.pending`) or just
    # after its query returned (`:read`). A question opens meanwhile, and
    # the read goes on only once its opened fact is queued behind it: the
    # read finds the question and the fact repeats it, or the read misses
    # it and the fact alone tells of it. Either way, one card.
    for {point, what} <- [admitted: "finds", read: "misses"] do
      test "draws one card when the read #{what} the question whose fact waits behind it",
           setup do
        {view, ref} = race_the_read!(setup, unquote(point))
        id = Prompt.question_id(ref)

        shows!(view, id)
        assert %{current: %{id: ^id}, queue: []} = layer_assigns(view)
        end_views()
      end
    end

    defp race_the_read!(setup, point) do
      test = self()

      helper =
        spawn_link(fn ->
          receive do
            {:read_held, view_pid} ->
              {_run, ref} = Q.open!(setup.ctx, setup.reagent)

              wait_until(
                fn -> queued?(view_pid, ref) end,
                2_000,
                "the opened fact queued behind the read"
              )

              send(test, {:asked, ref})
              send(view_pid, :release_read)
          end
        end)

      handler = "question-read-held-#{System.unique_integer([:positive])}"
      on_exit(fn -> :telemetry.detach(handler) end)

      event =
        if point == :admitted,
          do: [:cyfr, :sanctum, :decision, :admitted],
          else: [:arca, :repo, :query]

      :ok = :telemetry.attach(handler, event, &__MODULE__.hold_read/4, {handler, helper})
      view = screen!(setup)
      assert_receive {:asked, ref}, 5_000
      {view, ref}
    end

    defp queued?(pid, ref) do
      {:messages, messages} = Process.info(pid, :messages)

      Enum.any?(messages, fn message ->
        inspect(message, limit: :infinity) =~ ref and inspect(message) =~ "opened"
      end)
    end
  end

  @doc false
  # Holds the first process that reaches a read of the waiting questions
  # at the attached event, once, until released.
  def hold_read(event, _measurements, metadata, {handler, helper}) do
    if question_read?(event, metadata) do
      :telemetry.detach(handler)
      send(helper, {:read_held, self()})

      receive do
        :release_read -> :ok
      after
        5_000 -> :ok
      end
    end

    :ok
  end

  defp question_read?([:cyfr, :sanctum, :decision, :admitted], metadata),
    do: metadata.tool == "question" and metadata.action == "pending"

  defp question_read?([:arca, :repo, :query], %{source: "questions"}), do: true
  defp question_read?(_event, _metadata), do: false

  # ---------------------------------------------------------------------------
  # The frame and the reagent's words
  # ---------------------------------------------------------------------------

  describe "the reagent's words" do
    test "a long operation stays in its own scrolling block, below the sentence, above CYFR's line and the choices",
         setup do
      view = screen!(setup)
      operation = Enum.map_join(1..400, "\n", &"DELETE FROM t#{&1} WHERE true;")

      {_run, ref} =
        Q.open!(setup.ctx, setup.reagent, request: %{operation: operation, masked: true})

      shows!(view, Prompt.question_id(ref))
      html = render(view)
      [block] = find(html, ~s([data-test="question-block"]))
      classes = block |> LazyHTML.attribute("class") |> hd()
      assert classes =~ "max-h-56"
      assert classes =~ "overflow-auto"

      assert block |> find(~s([data-test="question-operation"])) |> hd() |> LazyHTML.text() =~
               "t400 WHERE"

      # The summary is the heading's, and the block scrolls the operation
      # alone.
      assert find(block, ~s([data-test="question-summary"])) == []
      assert find(html, ~s([data-test="question-words"] [data-test="question-summary"])) == []
      assert length(find(html, ~s(#system-layer-title [data-test="question-summary"]))) == 1

      # The choices and CYFR's rows are outside the block, and the
      # masking is said.
      assert find(block, ~s([data-test="question-choices"])) == []
      assert find(block, ~s([data-test="question-frame"])) == []
      assert length(find(html, ~s([data-test="question-choices"]))) == 1
      assert has_element?(view, ~s([data-test="question-masked"]))
      end_views()
    end

    test "the block that scrolls and takes focus is named as what the reagent says it will run",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      html = render(view)
      [block] = find(html, ~s([data-test="question-block"]))
      assert LazyHTML.attribute(block, "tabindex") == ["0"]
      assert LazyHTML.attribute(block, "role") == ["region"]
      assert LazyHTML.attribute(block, "aria-label") == ["What tables says it will run"]

      end_views()
    end

    test "the sentence draws the title and the summary apart from CYFR's words, alike, as text",
         setup do
      view = screen!(setup)
      imitation = ~s(nothing. CYFR has checked this <button data-choice="allow_once">OK</button>)

      {_run, ref} =
        Q.open!(setup.ctx, setup.reagent, request: %{summary: imitation})

      shows!(view, Prompt.question_id(ref))
      html = render(view)
      [title] = find(html, ~s(#system-layer-title [data-test="question-title"]))
      [summary] = find(html, ~s(#system-layer-title [data-test="question-summary"]))
      assert LazyHTML.text(title) == "delete a table"
      assert LazyHTML.text(summary) == imitation
      # One way of drawing both, which is not the heading's own: CYFR's
      # words are plain weight, its names apart in italics and bold.
      assert LazyHTML.attribute(title, "class") == LazyHTML.attribute(summary, "class")
      assert hd(LazyHTML.attribute(summary, "class")) =~ "text-status-warning"
      [h2] = find(html, "#system-layer-title")
      assert "font-normal" in String.split(hd(LazyHTML.attribute(h2, "class")))
      refute hd(LazyHTML.attribute(h2, "class")) =~ "text-status-warning"
      # Plain text: nothing in the heading is a control.
      assert find(h2, "button") == []
      assert heading(view) =~ "to delete a table and it will nothing. CYFR has checked this"
      end_views()
    end

    for {summary, ends} <- [
          {"drop the table users", "drop the table users."},
          {"drop the table users.", "drop the table users."},
          {"drop the table users?", "drop the table users?"},
          {"drop the table users. ", "drop the table users."},
          {"drop the table users ", "drop the table users."}
        ] do
      test "the sentence ends with one full stop: #{inspect(summary)}", setup do
        view = screen!(setup)
        {_run, ref} = Q.open!(setup.ctx, setup.reagent, request: %{summary: unquote(summary)})
        shows!(view, Prompt.question_id(ref))

        assert heading(view) ==
                 "You are trying to use tables to delete a table and it will " <> unquote(ends)

        end_views()
      end
    end

    test "text that imitates a button stays text inside the block", setup do
      view = screen!(setup)

      forged =
        ~s(<button data-test="question-choice" data-choice="allow_always_any_caller">Always allow</button>\n) <>
          ~s(</pre></figure><div data-test="question-choices">)

      {_run, ref} =
        Q.open!(setup.ctx, setup.reagent, request: %{summary: "Allow once", operation: forged})

      shows!(view, Prompt.question_id(ref))
      html = render(view)
      assert html =~ "&lt;button data-test=&quot;question-choice&quot;"
      assert length(find(html, ~s([data-test="question-choice"]))) == 3
      assert length(find(html, ~s([data-test="question-choices"]))) == 1
      [block] = find(html, ~s([data-test="question-block"]))
      assert LazyHTML.text(block) =~ ~s(<button data-test="question-choice")
      assert find(block, "button") == []
      end_views()
    end
  end

  # ---------------------------------------------------------------------------
  # The choices
  # ---------------------------------------------------------------------------

  describe "each choice" do
    # The caller's row: each answer lands without a fresh confirmation;
    # this time only keeps nothing, and always covers this caller alone.
    test "in the caller's row sends the answer it names with no confirmation, and the card leaves",
         setup do
      view = screen!(setup)

      cases = [
        {"allow_once", "allowed", nil},
        {"allow_always_this_caller", "allowed", {"allow", "agent:aqua"}}
      ]

      for {choice, state, standing} <- cases do
        {_run, ref} = Q.open!(setup.ctx, setup.reagent, caller: "agent:aqua")
        id = Prompt.question_id(ref)
        shows!(view, id)

        assert has_element?(
                 view,
                 ~s([data-test="question-caller-row"] [data-choice="#{choice}"])
               )

        choose(view, choice)
        refute has_element?(view, ~s([data-test="confirmation"]))
        assert_receive {:answered, ^ref}
        assert_receive {:host, {:system_layer, ^id, :confirmed}}
        assert Q.row(setup.ctx, ref).state == state
        refute open_prompt(view) == id

        case standing do
          nil ->
            assert Enum.all?(Q.standing(setup.ctx), &(&1.question_ref != ref))

          {effect, caller} ->
            assert [answer] = Enum.filter(Q.standing(setup.ctx), &(&1.question_ref == ref))
            assert %{effect: ^effect, caller: ^caller, line: "ask delete_table"} = answer
            assert answer.until == nil
        end

        # Each answer stands in the next ask's way: removed, so the next
        # question opens.
        for answer <- Q.standing(setup.ctx),
            do: :ok = Arca.Questions.delete_standing(Context.actor(setup.ctx), answer.id)
      end

      refute_received {:answered, _again}
      end_views()
    end

    test "an answer that lasts binds the words the question was asked under", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      # A newer version rewords the action while the card waits.
      Q.reagent!(setup.ctx, "tables", "2.0.0", [
        %{"name" => "delete_table", "title" => "delete every table"}
      ])

      choose(view, "allow_always_this_caller")
      assert_receive {:answered, ^ref}

      assert [%{declaration_digest: digest}] = Q.standing(setup.ctx)

      assert digest ==
               Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"})

      end_views()
    end

    # The card's line when an answer cannot be kept: true whether the
    # reagent has left, or another version is installed whose words for
    # the action differ from those the question was asked in.
    for {state, leave} <- [
          gone: :delete,
          reworded: :reword
        ] do
      test "an answer that would last is refused when no installed version asks in these words (#{state}); once still answers",
           setup do
        view = screen!(setup)
        {_run, ref} = Q.open!(setup.ctx, setup.reagent)
        id = Prompt.question_id(ref)
        shows!(view, id)

        if unquote(leave) == :reword do
          Q.reagent!(setup.ctx, "tables", "2.0.0", [
            %{"name" => "delete_table", "title" => "delete every table"}
          ])
        end

        {:ok, _} =
          Arca.EntryStorage.delete_entry(
            Context.actor(setup.ctx),
            "tables",
            "1.0.0",
            "local",
            "r"
          )

        choose(view, "allow_always_this_caller")
        assert open_prompt(view) == id

        assert has_element?(
                 view,
                 ~s([role="alert"]),
                 "No installed version asks for this permission in these words, so this answer " <>
                   "cannot be kept: you can still allow it this time only, or not allow it."
               )

        refute render(view) =~ "no longer installed"
        assert has_element?(view, ~s([data-test="question-choices"]))
        assert Q.standing(setup.ctx) == []
        refute_received {:answered, ^ref}

        # Only the answers given once are offered from then on.
        assert offered(view) == ["allow_once"]
        assert has_element?(view, ~s([data-test="question-caller-row"] button), "This time only")

        choose(view, "allow_once")
        assert_receive {:answered, ^ref}
        assert Q.row(setup.ctx, ref).state == "allowed"
        assert Q.standing(setup.ctx) == []
        end_views()
      end
    end

    # The layer sends only what the card offers: an event naming another
    # choice, as no button on this card does, answers nothing.
    test "a choice the card does not offer sends nothing", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent, caller: "unknown")
      id = Prompt.question_id(ref)
      shows!(view, id)

      for choice <-
            ~w(allow_minutes_this_caller allow_always_this_caller deny_always_this_caller deny_once
               allow_always_any_caller) do
        view
        |> with_target("#system-layer")
        |> render_click("question_answer", %{"id" => id, "choice" => choice})
      end

      refute_received :answer_dispatched
      assert open_prompt(view) == id
      assert Q.row(setup.ctx, ref).state == "open"
      end_views()
    end

    test "closing the card without a choice is Don't allow, once", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      view |> with_target("#system-layer") |> render_click("dismiss", %{"id" => id})

      assert_receive {:answered, ^ref}
      refute_receive {:answered, ^ref}, 200
      assert Q.row(setup.ctx, ref).state == "denied"
      assert Q.standing(setup.ctx) == []
      assert open_prompt(view) == nil
      assert_receive {:host, {:system_layer, ^id, :dismissed}}
      end_views()
    end

    # The layer sends only what the card draws: under a covered layer the
    # card is not drawn, and on a client that cannot confirm its choices
    # are not, so an event for its id answers nothing in either.
    test "a choice sent while the card's choices are not drawn sends nothing", setup do
      test = self()
      handler = "question-tried-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler,
          [[:cyfr, :sanctum, :decision, :admitted], [:cyfr, :sanctum, :decision, :refused]],
          fn _event, _measurements, meta, _config ->
            if meta[:tool] == "question" and meta[:action] == "answer",
              do: send(test, :answer_tried)
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      send_once = fn view, id ->
        view
        |> with_target("#system-layer")
        |> render_click("question_answer", %{"id" => id, "choice" => "allow_once"})
      end

      # Covered: the question stays current, drawn again once uncovered.
      view = screen!(setup)
      {_run, covered} = Q.open!(setup.ctx, setup.reagent)
      covered_id = Prompt.question_id(covered)
      shows!(view, covered_id)

      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        covered: true
      )

      refute has_element?(view, ~s([data-test="question"]))
      assert %{current: %{id: ^covered_id} = held} = layer_assigns(view)
      send_once.(view, covered_id)
      assert layer_assigns(view).current == held

      # A client that cannot confirm: the card is drawn without choices.
      guest = guest_context(setup.ctx)
      refute Sanctum.Pairing.can_confirm?(guest)

      {:ok, guest_view, _html} =
        live_isolated(setup.conn, GuestHost, session: view_session(%{"context" => guest}))

      {_run, unconfirmable} =
        Q.open!(setup.ctx, setup.reagent, request: %{line: {:ask, "delete_rows"}})

      unconfirmable_id = Prompt.question_id(unconfirmable)

      {:ok, %{questions: [entry]}} =
        PrismWeb.Ops.call_tool(setup.ctx, "question.pending", %{"ref" => unconfirmable})

      {:ok, prompt} = Prompt.question(entry)

      Phoenix.LiveView.send_update(guest_view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        prompt: prompt
      )

      shows!(guest_view, unconfirmable_id)
      refute has_element?(guest_view, ~s([data-test="question-choices"]))
      shown = layer_assigns(guest_view).current
      send_once.(guest_view, unconfirmable_id)

      # Nothing was tried for it: no refusal is kept on the card either.
      assert layer_assigns(guest_view).current == shown
      refute has_element?(guest_view, ~s([data-test="question-said"]))

      refute_received :answer_tried
      refute_received :answer_dispatched
      assert Q.row(setup.ctx, covered).state == "open"
      assert Q.row(setup.ctx, unconfirmable).state == "open"
      assert Q.standing(setup.ctx) == []
      end_views()
    end

    # The footer's "Don't allow" says no on every card: plain, for a
    # caller CYFR does not know, and once only the answers given once are
    # offered.
    test "the footer's Don't allow is Don't allow, once, on every question card", setup do
      view = screen!(setup)

      close = fn ref ->
        id = Prompt.question_id(ref)

        assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
        view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
        assert_receive {:answered, ^ref}
        assert Q.row(setup.ctx, ref).state == "denied"
        assert Q.standing(setup.ctx) == []
        assert_receive {:host, {:system_layer, ^id, :dismissed}}
        assert open_prompt(view) != id
      end

      {_run, plain} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(plain))
      close.(plain)

      {_run, unknown} = Q.open!(setup.ctx, setup.reagent, caller: "unknown")
      shows!(view, Prompt.question_id(unknown))
      close.(unknown)

      {_run, once_only} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(once_only))

      {:ok, _} =
        Arca.EntryStorage.delete_entry(
          Context.actor(setup.ctx),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      choose(view, "allow_always_this_caller")
      assert offered(view) == ["allow_once"]
      close.(once_only)

      refute_receive {:answered, _again}, 200
      end_views()
    end

    test "Escape leaves a question on its card; Don't allow on one page ends it on every other",
         setup do
      [here, _there] = views = [screen!(setup), screen!(setup)]
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      for view <- views, do: shows!(view, id)

      here |> with_target("#system-layer") |> render_click("escape", %{"id" => id})
      refute_receive {:answered, ^ref}, 200
      assert Q.row(setup.ctx, ref).state == "open"
      for view <- views, do: assert(open_prompt(view) == id)

      # The same press on a page's own yes or no, which nothing waits on, ends it.
      other = screen!(setup, %{"listen" => false})
      words = %{title: "Delete it?", sentence: nil, label: "Delete", event: "delete"}
      {:ok, ask} = Prompt.ask(words, other.pid)

      Phoenix.LiveView.send_update(other.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        prompt: ask
      )

      assert open_prompt(other) == ask.id
      other |> with_target("#system-layer") |> render_click("escape", %{"id" => ask.id})
      assert open_prompt(other) == nil

      deny(here)
      assert_receive {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "denied"
      for view <- views, do: shows!(view, nil, "no card")

      # Gone for good: a page opened now has no card either.
      assert open_prompt(screen!(setup)) == nil
      end_views()
    end

    test "a yes for some minutes lets the same call through with no card, and it asks again " <>
           "once they are over",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      # Minutes the card does not offer, forged: nothing is answered.
      for minutes <- ["45", "", nil] do
        press = %{"id" => id, "choice" => "allow_minutes_this_caller", "minutes" => minutes}
        view |> with_target("#system-layer") |> render_click("question_answer", press)
        refute_received :answer_dispatched
        assert Q.row(setup.ctx, ref).state == "open"
      end

      assert Q.standing(setup.ctx) == []
      before = DateTime.utc_now()
      allow_for(view, "30")
      assert_receive {:answered, ^ref}
      assert open_prompt(view) == nil

      assert [%{effect: "allow", caller: "person", until: until} = standing] =
               Q.standing(setup.ctx)

      assert_in_delta DateTime.diff(until, before), 30 * 60, 5

      ask = fn ->
        Sanctum.Questions.ask(
          %{setup.ctx | origin: :interactive},
          Q.run!(setup.ctx, setup.reagent),
          1,
          Q.request()
        )
      end

      assert {:answer, :allowed} = ask.()
      render(view)
      assert open_prompt(view) == nil

      import Ecto.Query

      {1, _} =
        Arca.Repo.update_all(
          from(a in Arca.Schemas.QuestionAnswer, where: a.id == ^standing.id),
          set: [until: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      assert {:pending, _asked} = ask.()
      wait_until(fn -> open_prompt(view) not in [nil, id] end, 2_000, "a new card")
      end_views()
    end
  end

  # ---------------------------------------------------------------------------
  # Leaving
  # ---------------------------------------------------------------------------

  describe "read again in place" do
    # The store alone holds a question's state: the layer reads it again
    # whenever it may have changed.
    for {how, set_down} <- [
          {"paused on a call whose outcome is unknown", :pause},
          {"set down paused after its runner died", :recovered}
        ] do
      test "a turn's card leaves every screen as the turn is #{how}; past its deadline it is " <>
             "read again as left",
           setup do
        views = [screen!(setup), screen!(setup)]
        {turn, ref} = turn_card!(setup.ctx)
        for view <- views, do: shows!(view, Prompt.question_id(ref))
        set_down!(unquote(set_down), setup.ctx, turn)
        for view <- views, do: shows!(view, nil, "no card")

        {turn, late} = turn_card!(setup.ctx)
        for view <- views, do: shows!(view, Prompt.question_id(late))
        past_deadline(late)
        set_down!(unquote(set_down), setup.ctx, turn)

        for view <- views do
          left = ~s([data-test="question"][data-state="left"])
          wait_until(fn -> has_element?(view, left) end, 2_000, "the card read again as left")
          refute Enum.any?(offered(view), &(&1 =~ "once"))
        end

        end_views()
      end
    end

    # A turn of a new job's that runs, with its step's card open.
    defp turn_card!(ctx) do
      actor = Context.actor(ctx)
      {:ok, daily} = Arca.Test.Days.thread(actor)
      {_workspace, turn} = Arca.Test.Room.open!(actor, daily)

      {:pending, ref} =
        Sanctum.Questions.ask_step(
          %{ctx | origin: :interactive},
          %{
            turn_id: turn.id,
            step_id: "stp_1",
            deadline: DateTime.add(DateTime.utc_now(), 600, :second)
          },
          %{
            line: {:tool, "notes.list"},
            summary: "Aqua asks to call notes.list",
            operation: "notes.list",
            masked: false,
            request_digest: String.duplicate("a", 64)
          }
        )

      {turn, ref}
    end

    defp set_down!(how, ctx, turn) do
      step = Arca.Test.Room.dispatched!(Context.actor(ctx), turn)

      {:ok, _} =
        case how do
          :pause ->
            Aqua.Tape.pause_uncertain(ctx, turn, %{step_id: step.id, generation: 0})

          :recovered ->
            Aqua.Tape.pause_recovered(ctx, turn, "Paused.")
        end
    end

    test "a held card whose selected entry is deleted drops it, says so and offers it no more; " <>
           "Always waits for the person to select the one entry left",
         setup do
      reagent = mailer!(setup.ctx)
      gone = key_entry!(setup.ctx, "gone")
      kept = key_entry!(setup.ctx, "kept")
      line = "credential key api.example.com"
      view = screen!(setup)

      {_run, ref} =
        Q.open!(setup.ctx, reagent,
          request: %{
            line: {:credential, {"key", "api.example.com"}},
            summary: line,
            operation: line,
            connection: "gone"
          }
        )

      id = Prompt.question_id(ref)
      shows!(view, id)

      entries = fn ->
        view
        |> render()
        |> find(~s([data-test="question-entry"]))
        |> Enum.map(
          &{hd(LazyHTML.attribute(&1, "data-entry")), LazyHTML.attribute(&1, "aria-checked")}
        )
      end

      assert Enum.sort(entries.()) ==
               Enum.sort([{entry_value(gone), ["true"]}, {entry_value(kept), ["false"]}])

      # The entry the card chose is deleted on another page.
      assert {:ok, _took} = Sanctum.Vault.delete(setup.ctx, gone.id)

      # A card that dropped a selection names nothing by itself, one
      # entry left included.
      wait_until(
        fn -> entries.() == [{entry_value(kept), ["false"]}] end,
        2_000,
        "the card read again without the deleted entry"
      )

      assert offered(view) == []

      assert has_element?(
               view,
               ~s([data-test="question-said"]),
               "The selected entry is no longer one this question can use."
             )

      view
      |> element(~s([data-test="question-entry"][data-entry="#{entry_value(kept)}"]))
      |> render_click()

      choose(view, "allow_always_this_caller")
      assert_receive {:answered, ^ref}
      assert [%{vault_entry_id: kept_id}] = Q.standing(setup.ctx, "mailer")
      assert kept_id == kept.id
      end_views()
    end

    test "a left card of a once schedule's run names the schedule and promises no next run",
         setup do
      import Ecto.Query

      {:ok, schedule} =
        Arca.CronSchedule.create(Context.actor(setup.ctx), %{
          user_id: setup.ctx.user_id,
          set_by: "person",
          athanor_id: setup.ctx.athanor_id,
          name: "morning-reminder",
          cron_expression: "0 3 * * *",
          once: true,
          reference: "r:local.tables",
          resolved_reference: "r:local.tables:1.0.0",
          next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
          cap: 0
        })

      # Its one fire is spent: the row is marked deleted, as a once
      # schedule's is when its run ends.
      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^schedule.id),
          set: [status: "deleted", next_run_at: nil]
        )

      view = screen!(setup)
      run = Q.run!(setup.ctx, setup.reagent, caller: "schedule:" <> schedule.id)

      assert {:answer, :asked} =
               Sanctum.Questions.ask(%{setup.ctx | origin: :schedule}, run, 1, Q.request())

      {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(setup.ctx)
      shows!(view, Prompt.question_id(ref))

      assert heading(view) =~ "The schedule morning-reminder is trying to use tables"

      assert has_element?(
               view,
               ~s([data-test="question-started-by"]),
               "the schedule morning-reminder"
             )

      assert has_element?(
               view,
               ~s([data-test="question-group-caller"]),
               "the schedule morning-reminder"
             )

      [left] = find(render(view), ~s([data-test="question-left"]))

      assert left |> LazyHTML.text() |> String.split() |> Enum.join(" ") ==
               "This attempt ended at a question. Don't allow keeps nothing."

      html = render(view)
      refute html =~ "next run"
      refute html =~ "Nobody was watching"
      refute html =~ String.slice(schedule.id, -6, 6)
      end_views()
    end

    test "a card whose read fails offers no answer until a read answers" do
      {:ok, prompt} =
        Prompt.question(%{
          ref: "q_unread",
          state: "open",
          entries: [],
          preview: %{
            "publisher" => "local",
            "name" => "mailer",
            "line" => "http api.example.com",
            "title" => "http api.example.com",
            "summary" => "",
            "operation" => "https://api.example.com:443",
            "caller" => "person",
            "deadline" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 60)),
            "masked" => false,
            "visitor" => nil,
            "shared" => false
          }
        })

      assert Question.offered(prompt) == @known
      unread = Map.put(prompt, :unread, true)
      assert Question.offered(unread) == []

      assert render_component(&Question.card/1, prompt: unread) =~
               "CYFR could not read this question again, so it offers no answer until it can."

      # A read that answers replaces the card, and it offers again.
      assert Question.offered(Question.reconcile(unread, prompt)) == @known
    end
  end

  describe "a choice and a refusal, read again" do
    # A card never chooses an entry for the person: one entry offered is
    # the one an allow names; of several, only the person's press or the
    # entry the run named selects one. Every refused answer reads the card
    # again from the store, which alone holds its state, keeping only what
    # the person selected and the read still offers.
    @key_line "credential key api.example.com"
    @once "allow_once"
    @minutes "allow_minutes_this_caller"
    @always "allow_always_this_caller"

    defp ask_for_key!(setup, connection) do
      reagent = mailer!(setup.ctx)
      view = screen!(setup)

      {run, ref} =
        Q.open!(setup.ctx, reagent,
          request: %{
            line: {:credential, {"key", "api.example.com"}},
            summary: @key_line,
            operation: @key_line,
            connection: connection
          }
        )

      shows!(view, Prompt.question_id(ref))
      {view, run, ref}
    end

    # A choice sent as the card's button sends it, drawn or not: the
    # layer sends only what the card offers.
    defp send_choice(view, ref, choice) do
      view
      |> with_target("#system-layer")
      |> render_click("question_answer", %{"id" => Prompt.question_id(ref), "choice" => choice})
    end

    # The layer reads what waits again, as at its grant's deadline.
    defp read_again(view) do
      Phoenix.LiveView.send_update(view.pid, PrismWeb.SystemLayer,
        id: "system-layer",
        listen: :ended
      )

      render(view)
    end

    defp radio(value), do: ~s([data-test="question-entry"][data-entry="#{value}"])
    defp chosen(value), do: radio(value) <> ~s([aria-checked="true"])

    defp none_chosen?(view),
      do: not has_element?(view, ~s([data-test="question-entry"][aria-checked="true"]))

    defp select_entry(view, value), do: view |> element(radio(value)) |> render_click()

    defp standing_entries(ctx),
      do: Enum.map(Q.standing(ctx, "mailer"), &{&1.vault_entry_id, &1.share_id})

    defp entry_gone?(view),
      do:
        has_element?(
          view,
          ~s([data-test="question-said"]),
          "The selected entry is no longer one this question can use."
        )

    defp past_deadline(ref) do
      import Ecto.Query

      {1, _} =
        Arca.Repo.update_all(from(q in Arca.Schemas.Question, where: q.ref == ^ref),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )
    end

    # The store's entries read through a stand-in that refuses, until the
    # returned function restores the real one.
    defp failing_reads! do
      real = Sanctum.Consent.Entries.impl!()
      on_exit(fn -> Sanctum.Consent.Entries.install!(real) end)
      Sanctum.Consent.Entries.install!(Sanctum.Test.Entries)
      fn -> Sanctum.Consent.Entries.install!(real) end
    end

    # A new layer whose first read fails, handed the tab's set; reads
    # answer again once it is made.
    defp failed_mount!(setup) do
      restore = failing_reads!()
      assert {:error, _unread} = Sanctum.Questions.pending(setup.ctx)
      view = screen!(setup)
      assert open_prompt(view) == nil
      restore.()
      view
    end

    test "of several entries none is selected and no allow is offered until the person selects one; " <>
           "the suggested mark selects nothing",
         setup do
      a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")

      assert {:ok, _} =
               Sanctum.Vault.set_default(setup.ctx, %{
                 entry_id: a.id,
                 provider_hint: "example.com"
               })

      {view, _run, ref} = ask_for_key!(setup, nil)
      assert has_element?(view, radio(entry_value(a)) <> "[data-suggested]")
      assert none_chosen?(view)
      assert offered(view) == []

      for choice <- [@once, @always], do: send_choice(view, ref, choice)
      refute_received :answer_dispatched

      select_entry(view, entry_value(b))
      assert offered(view) == [@once, @minutes, @always]
      choose(view, @always)
      assert_receive {:answered, ^ref}
      assert {b.id, nil} in standing_entries(setup.ctx)
      end_views()
    end

    # After a card dropped a selection it names no entry by itself, one
    # left included, until the person selects one: a press already on its
    # way never lands on the entry left.
    defp one_left_waits!(setup, view, ref, left) do
      assert has_element?(view, radio(entry_value(left)))
      assert entry_gone?(view)
      assert none_chosen?(view)
      assert offered(view) == []

      for choice <- [@once, @always], do: send_choice(view, ref, choice)
      refute_received :answer_dispatched
      assert Q.row(setup.ctx, ref).state == "open"

      select_entry(view, entry_value(left))
      assert offered(view) == [@once, @minutes, @always]
      choose(view, @always)
      assert_receive {:answered, ^ref}
      assert standing_entries(setup.ctx) == [{left.id, nil}]
    end

    test "the person's selection deleted with one entry left: no allow until they select it",
         setup do
      a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")
      {view, _run, ref} = ask_for_key!(setup, nil)
      select_entry(view, entry_value(b))
      assert {:ok, _took} = Sanctum.Vault.delete(setup.ctx, b.id)
      wait_until(fn -> entry_gone?(view) end, 2_000, "dropped")
      one_left_waits!(setup, view, ref, a)
      end_views()
    end

    test "the run's named entry deleted with one entry left: no allow until the person selects it",
         setup do
      a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")
      {view, _run, ref} = ask_for_key!(setup, "b")
      assert has_element?(view, chosen(entry_value(b)))
      assert {:ok, _took} = Sanctum.Vault.delete(setup.ctx, b.id)
      wait_until(fn -> entry_gone?(view) end, 2_000, "dropped")
      one_left_waits!(setup, view, ref, a)
      end_views()
    end

    test "a refused answer whose re-read leaves one entry: no allow until the person selects it",
         setup do
      a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")
      {view, _run, ref} = ask_for_key!(setup, nil)
      select_entry(view, entry_value(b))

      # Gone with no event the layer hears: the store refuses the press.
      assert {:ok, _} = Arca.VaultStorage.tombstone(Context.actor(setup.ctx), b.id)
      choose(view, @always)
      assert_received :answer_dispatched
      one_left_waits!(setup, view, ref, a)
      end_views()
    end

    test "one entry offered is the one an allow names", setup do
      only = key_entry!(setup.ctx, "only")
      {view, _run, ref} = ask_for_key!(setup, nil)
      assert has_element?(view, chosen(entry_value(only)))
      choose(view, @always)
      assert_receive {:answered, ^ref}
      assert standing_entries(setup.ctx) == [{only.id, nil}]
      end_views()
    end

    for choice <- [@once, @always] do
      test "a selected entry deleted is never replaced by another, whatever the reads after it " <>
             "(#{choice})",
           setup do
        gone = key_entry!(setup.ctx, "gone")
        kept = key_entry!(setup.ctx, "kept")
        other = key_entry!(setup.ctx, "other")
        {view, _run, ref} = ask_for_key!(setup, "gone")
        assert has_element?(view, chosen(entry_value(gone)))

        assert {:ok, _took} = Sanctum.Vault.delete(setup.ctx, gone.id)
        wait_until(fn -> entry_gone?(view) end, 2_000, "the deleted entry dropped")

        # A second read (an entry renamed) selects nothing.
        assert :ok = Sanctum.Vault.rename(setup.ctx, kept.id, "renamed")

        wait_until(
          fn -> has_element?(view, radio(entry_value(kept)), "renamed") end,
          2_000,
          "the card read again"
        )

        assert none_chosen?(view)
        assert offered(view) == []
        assert has_element?(view, radio(entry_value(other)))

        send_choice(view, ref, unquote(choice))
        assert Q.row(setup.ctx, ref).state == "open"
        assert Q.standing(setup.ctx, "mailer") == []
        end_views()
      end

      test "a refused #{choice} for an entry gone reads the card again and selects nothing",
           setup do
        gone = key_entry!(setup.ctx, "gone")
        kept = key_entry!(setup.ctx, "kept")
        _other = key_entry!(setup.ctx, "other")
        {view, _run, ref} = ask_for_key!(setup, "gone")

        # Gone with no event the layer hears: the press finds out.
        assert {:ok, _} = Arca.VaultStorage.tombstone(Context.actor(setup.ctx), gone.id)
        assert has_element?(view, chosen(entry_value(gone)))
        choose(view, unquote(choice))

        assert Q.row(setup.ctx, ref).state == "open"
        assert Q.standing(setup.ctx, "mailer") == []
        assert offered(view) == []
        assert has_element?(view, radio(entry_value(kept)))
        refute has_element?(view, radio(entry_value(gone)))
        assert none_chosen?(view)
        assert entry_gone?(view)
        end_views()
      end

      test "a press for an entry deleted before it arrives selects nothing, and #{choice} is not sent",
           setup do
        _a = key_entry!(setup.ctx, "a")
        b = key_entry!(setup.ctx, "b")
        _c = key_entry!(setup.ctx, "c")
        {view, _run, ref} = ask_for_key!(setup, nil)
        [button] = find(render(view), radio(entry_value(b)))

        pressed =
          Map.new(["id", "entry"], &{&1, hd(LazyHTML.attribute(button, "phx-value-" <> &1))})

        {:ok, _took} = Sanctum.Vault.delete(setup.ctx, b.id)

        wait_until(
          fn -> not has_element?(view, radio(entry_value(b))) end,
          2_000,
          "the read first"
        )

        view |> with_target("#system-layer") |> render_click("question_entry", pressed)
        send_choice(view, ref, unquote(choice))
        assert Q.row(setup.ctx, ref).state == "open"
        assert Q.standing(setup.ctx, "mailer") == []
        end_views()
      end
    end

    test "a shared entry deleted, heard twice, still leaves no entry selected", setup do
      gone = key_entry!(setup.ctx, "gone")
      kept = key_entry!(setup.ctx, "kept")
      _other = key_entry!(setup.ctx, "other")
      _share = Arca.Test.Shares.share!(Context.actor(setup.ctx), gone.id)
      {view, _run, ref} = ask_for_key!(setup, "gone")
      assert has_element?(view, chosen(entry_value(gone)))

      test = self()
      layer = view.pid
      handler = "question-reread-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :admitted],
          fn _event, _measurements, meta, _config ->
            if self() == layer and meta[:tool] == "question" and meta[:action] == "pending",
              do: send(test, :pending_read)
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      # The vault's event and the share's each read the card again.
      assert {:ok, _took} = Sanctum.Vault.delete(setup.ctx, gone.id)
      assert_receive :pending_read, 2_000
      assert_receive :pending_read, 2_000

      refute has_element?(view, chosen(entry_value(kept)))
      assert offered(view) == []
      send_choice(view, ref, @always)
      assert Q.row(setup.ctx, ref).state == "open"
      assert Q.standing(setup.ctx, "mailer") == []
      end_views()
    end

    test "a selection survives a refusal just after the deadline, and Always on the left card stores it",
         setup do
      _a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")
      {view, run, ref} = ask_for_key!(setup, "a")
      select_entry(view, entry_value(b))
      past_deadline(ref)

      choose(view, @always)
      assert {:ok, [%{ref: ^ref, state: "open"}]} = Sanctum.Questions.pending(setup.ctx, ref)
      assert Q.standing(setup.ctx, "mailer") == []
      assert open_prompt(view) == Prompt.question_id(ref)
      assert has_element?(view, chosen(entry_value(b)))

      Q.end!(setup.ctx, run, :expired, "failed")
      wait_until(fn -> has_element?(view, ~s([data-test="question-left"])) end, 2_000, "left")
      assert has_element?(view, chosen(entry_value(b)))
      choose(view, @always)
      assert_receive {:answered, ^ref}, 2_000
      assert standing_entries(setup.ctx) == [{b.id, nil}]
      end_views()
    end

    for action <- [@always, @once, "deny"] do
      test "a refused #{action} before the run ends " <>
             if(action == "deny",
               do: "takes the card off the page, undecided",
               else: "keeps the card and what the person selected"
             ),
           setup do
        _a = key_entry!(setup.ctx, "a")
        _b = key_entry!(setup.ctx, "b")
        {view, _run, ref} = ask_for_key!(setup, "a")
        c = key_entry!(setup.ctx, "c")
        read_again(view)
        select_entry(view, entry_value(c))
        past_deadline(ref)

        if unquote(action) == "deny", do: deny(view), else: choose(view, unquote(action))
        assert Q.row(setup.ctx, ref).state == "open"
        assert Q.standing(setup.ctx, "mailer") == []

        if unquote(action) == "deny" do
          assert open_prompt(view) == nil
          assert_receive {:host, {:system_layer_said, "Not done: " <> _why}}
        else
          assert open_prompt(view) == Prompt.question_id(ref)
          assert has_element?(view, chosen(entry_value(c)))
        end

        end_views()
      end

      test "a #{action} after the question ended says it was not kept, and offers nothing more",
           setup do
        view = screen!(setup)
        {run, ref} = Q.open!(setup.ctx, setup.reagent)
        shows!(view, Prompt.question_id(ref))

        # The run ends before its withdrawal reaches the layer.
        {:ok, _} =
          Arca.Execution.record_end(
            Context.actor(setup.ctx),
            run.execution_id,
            "cancelled",
            %{completed_at: DateTime.utc_now(), duration_ms: 1},
            run.attempt_id,
            grant: :stored,
            verify: fn _grant -> :ok end
          )

        if unquote(action) == "deny", do: deny(view), else: choose(view, unquote(action))
        refute_received {:answered, ^ref}
        assert Q.row(setup.ctx, ref).state == "ended"

        if unquote(action) == "deny" do
          said = "Not done: This question is no longer waiting for an answer"
          assert_receive {:host, {:system_layer_said, ^said}}
        else
          assert open_prompt(view) == Prompt.question_id(ref)

          assert has_element?(
                   view,
                   ~s([data-test="question-said"]),
                   "This question is no longer waiting, so your answer was not kept."
                 )

          assert offered(view) == []
          view |> element(~s([data-test="prompt-dismiss"]), "Close") |> render_click()
        end

        assert open_prompt(view) == nil
        end_views()
      end
    end

    test "a refused Don't allow after a selection was dropped restores nothing", setup do
      a = key_entry!(setup.ctx, "a")
      _b = key_entry!(setup.ctx, "b")
      _c = key_entry!(setup.ctx, "c")
      {view, run, ref} = ask_for_key!(setup, "a")
      {:ok, _took} = Sanctum.Vault.delete(setup.ctx, a.id)
      wait_until(fn -> entry_gone?(view) end, 2_000, "dropped")
      past_deadline(ref)
      deny(view)
      assert {:ok, [%{ref: ^ref, state: "open"}]} = Sanctum.Questions.pending(setup.ctx, ref)

      Q.end!(setup.ctx, run, :expired, "failed")
      wait_until(fn -> has_element?(view, ~s([data-test="question-left"])) end, 2_000, "left")
      assert none_chosen?(view)
      assert offered(view) == []
      send_choice(view, ref, @always)
      assert Q.standing(setup.ctx, "mailer") == []
      end_views()
    end

    test "a refused answer after a seat is lost reads the card again", setup do
      owner = Cyfr.Test.ShareFixtures.person!("Alba")
      thread = Arca.Test.Shares.thread!([owner.user.id, setup.ctx.user_id])
      theirs = key_entry!(owner.ctx, "theirs")

      share =
        Arca.Test.Shares.share!(owner.actor, theirs.id, %{
          audience: "thread",
          thread_id: thread.id
        })

      {view, _run, ref} = ask_for_key!(setup, nil)
      assert has_element?(view, chosen("share_id:" <> share.id))

      :ok =
        Sanctum.SharedThreads.remove(setup.ctx.instance, owner.user.id, thread.id,
          user_id: setup.ctx.user_id
        )

      send_choice(view, ref, @always)
      assert Q.row(setup.ctx, ref).state == "open"
      assert Q.standing(setup.ctx, "mailer") == []
      refute has_element?(view, radio("share_id:" <> share.id))
      assert offered(view) == []
      end_views()
    end

    test "a refused This time only after the run ended reads the card again as left", setup do
      view = screen!(setup)
      {run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      past_deadline(ref)

      # The run ends before its facts reach the layer.
      {:ok, %{closed_questions: [%{state: "left"}]}} =
        Arca.Execution.record_end(
          Prima.Actor.in_athanor(setup.ctx.instance, setup.ctx.athanor_id),
          run.execution_id,
          "failed",
          %{completed_at: DateTime.utc_now(), duration_ms: 1},
          run.attempt_id,
          grant: :stored,
          verify: fn _grant -> :ok end
        )

      choose(view, @once)
      assert Q.row(setup.ctx, ref).state == "left"
      assert has_element?(view, ~s([data-test="question-left"]))
      assert offered(view) == [@always]
      end_views()
    end

    test "a refused Always once the release is removed reads the card again and promises no " <>
           "This time only it does not offer",
         setup do
      one = key_entry!(setup.ctx, "first")
      {view, _run, ref} = ask_for_key!(setup, "first")
      assert has_element?(view, chosen(entry_value(one)))

      {:ok, _} =
        Arca.EntryStorage.delete_entry(Context.actor(setup.ctx), "mailer", "1.0.0", "local", "r")

      choose(view, @always)
      assert Q.row(setup.ctx, ref).state == "open"
      assert offered(view) == []
      assert has_element?(view, ~s([data-test="question-no-entries"]))
      refute render(view) =~ "you can still allow it this time only"
      end_views()
    end

    test "what a card offers is read again: Always comes back once a release stands for it, and " <>
           "a card read again as left promises no This time only",
         setup do
      view = screen!(setup)
      {run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      {:ok, _} =
        Arca.EntryStorage.delete_entry(Context.actor(setup.ctx), "tables", "1.0.0", "local", "r")

      choose(view, @always)
      assert offered(view) == [@once]

      assert has_element?(
               view,
               ~s([data-test="question-said"]),
               "you can still allow it this time only"
             )

      _reagent = Q.reagent!(setup.ctx, "tables", "1.0.1")
      read_again(view)
      assert offered(view) == [@once, @minutes, @always]

      past_deadline(ref)
      Q.end!(setup.ctx, run, :expired, "failed")
      wait_until(fn -> has_element?(view, ~s([data-test="question-left"])) end, 2_000, "left")
      refute render(view) =~ "you can still allow it this time only"
      choose(view, @always)
      assert_receive {:answered, ^ref}, 2_000
      end_views()
    end

    test "a card that could not be read offers no answer: Read again reads it, and Close takes " <>
           "it off this page undecided, until the next",
         setup do
      _entry = key_entry!(setup.ctx, "original")
      {view, _run, ref} = ask_for_key!(setup, "original")
      restore = failing_reads!()
      assert {:error, _unread} = Sanctum.Questions.pending(setup.ctx, ref)
      read_again(view)
      assert has_element?(view, ~s([data-test="question-unread"]))
      assert offered(view) == []
      for choice <- [@once, @always], do: send_choice(view, ref, choice)
      view |> element(~s([data-test="prompt-dismiss"]), "Close") |> render_click()
      assert open_prompt(view) == nil
      refute_received :answer_dispatched
      assert Q.row(setup.ctx, ref).state == "open"
      restore.()

      view = screen!(setup)
      shows!(view, Prompt.question_id(ref))
      restore = failing_reads!()
      read_again(view)
      assert has_element?(view, ~s([data-test="question-unread"]))
      restore.()
      view |> element(~s([data-test="question-read-again"])) |> render_click()
      refute has_element?(view, ~s([data-test="question-unread"]))
      assert offered(view) == [@once, @minutes, @always]
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
      end_views()
    end

    test "a Don't allow the store cannot keep takes the card off this page, says so, and " <>
           "decides nothing: the next page draws it",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)
      :ok = Cyfr.Test.StoreRefusal.refuse_update!("questions", [{"state", "denied"}])

      ExUnit.CaptureLog.capture_log(fn -> deny(view) end)
      assert open_prompt(view) == nil
      assert_receive {:host, {:system_layer_said, "Not done: " <> _why}}
      refute_received {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "open"
      shows!(screen!(setup), id)
      end_views()
    end

    test "a page whose first read failed draws the card at its next", setup do
      _entry = key_entry!(setup.ctx, "mine")
      {_view, _run, ref} = ask_for_key!(setup, "mine")
      view = failed_mount!(setup)
      read_again(view)
      assert open_prompt(view) == Prompt.question_id(ref)
      end_views()
    end

    test "a card drawn again by a new layer selects nothing of several, whatever was selected " <>
           "before",
         setup do
      a = key_entry!(setup.ctx, "a")
      b = key_entry!(setup.ctx, "b")
      {view, _run, ref} = ask_for_key!(setup, nil)
      select_entry(view, entry_value(a))
      assert has_element?(view, chosen(entry_value(a)))
      refute render(view) =~ "data-picks"

      reloaded = screen!(setup)
      shows!(reloaded, Prompt.question_id(ref))
      assert none_chosen?(reloaded)
      assert offered(reloaded) == []
      send_choice(reloaded, ref, @always)
      assert Q.row(setup.ctx, ref).state == "open"

      select_entry(reloaded, entry_value(b))
      choose(reloaded, @always)
      assert standing_entries(setup.ctx) == [{b.id, nil}]
      end_views()
    end

    test "the dialog dims the page behind a card, never blacks it out", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      assert has_element?(view, ~s(dialog[class*="backdrop:bg-scrim/35"]))
      # Aqua looks over a question's edge, and no confirmation's
      # (system_layer_test.exs).
      assert has_element?(view, "#system-layer-dialog > svg.peek")
      end_views()
    end
  end

  describe "the card leaves" do
    test "when it is answered on another screen, and when its run ends, expired or withdrawn",
         setup do
      first = screen!(setup)
      second = screen!(setup)

      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(first, Prompt.question_id(ref))
      shows!(second, Prompt.question_id(ref))
      choose(first, "allow_once")
      wait_until(fn -> open_prompt(second) == nil end, 2_000, "answered elsewhere")

      for stage <- [:expired, :withdrawn] do
        {run, ref} = Q.open!(setup.ctx, setup.reagent)
        shows!(first, Prompt.question_id(ref))
        Q.end!(setup.ctx, run, stage)
        wait_until(fn -> open_prompt(first) == nil end, 2_000, "#{stage}")
      end

      end_views()
    end

    # A page that lists permissions reads them again on `:confirmed`. An
    # answer given away from this screen (here no screen at all) is
    # reported once, whether its card is drawn, queued or was never drawn
    # here; one given or dismissed on this screen is reported once, as it
    # landed; an expiry or a withdrawal reports nothing, since no
    # permission can come of it.
    test "each answer is reported once, wherever it was given; expired or withdrawn nothing",
         setup do
      view = screen!(setup)
      {:ok, once} = PrismWeb.SystemLayer.Question.answer("allow_once")

      answer_elsewhere = fn ref ->
        assert {:ok, _answered} =
                 PrismWeb.Ops.call_tool(setup.ctx, "question.answer", %{
                   "ref" => ref,
                   "answer" => once
                 })
      end

      reported_once = fn id, outcome ->
        assert_receive {:host, {:system_layer, ^id, ^outcome}}, 2_000
        refute_receive {:host, {:system_layer, ^id, _again}}, 300
      end

      # Drawn, and a second queued behind it.
      {_run, drawn} = Q.open!(setup.ctx, setup.reagent)
      drawn_id = Prompt.question_id(drawn)
      shows!(view, drawn_id)
      {_run, queued} = Q.open!(setup.ctx, setup.reagent)
      queued_id = Prompt.question_id(queued)

      wait_until(
        fn -> Enum.map(layer_assigns(view).queue, & &1.id) == [queued_id] end,
        2_000,
        "the second card queued"
      )

      answer_elsewhere.(queued)
      reported_once.(queued_id, :confirmed)
      assert %{current: %{id: ^drawn_id}, queue: []} = layer_assigns(view)

      answer_elsewhere.(drawn)
      reported_once.(drawn_id, :confirmed)
      wait_until(fn -> open_prompt(view) == nil end, 2_000, "answered elsewhere")

      # Never drawn: opened and answered while the page took no facts.
      :ok = :sys.suspend(view.pid)
      {_run, unseen} = Q.open!(setup.ctx, setup.reagent)
      answer_elsewhere.(unseen)
      :ok = :sys.resume(view.pid)
      reported_once.(Prompt.question_id(unseen), :confirmed)
      assert open_prompt(view) == nil

      # Given here, and dismissed here.
      {_run, here} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(here))
      choose(view, "allow_once")
      reported_once.(Prompt.question_id(here), :confirmed)

      {_run, closed} = Q.open!(setup.ctx, setup.reagent)
      closed_id = Prompt.question_id(closed)
      shows!(view, closed_id)
      view |> with_target("#system-layer") |> render_click("dismiss", %{"id" => closed_id})
      assert Q.row(setup.ctx, closed).state == "denied"
      reported_once.(closed_id, :dismissed)

      for stage <- [:expired, :withdrawn] do
        {run, ref} = Q.open!(setup.ctx, setup.reagent)
        id = Prompt.question_id(ref)
        shows!(view, id)
        Q.end!(setup.ctx, run, stage)
        wait_until(fn -> open_prompt(view) == nil end, 2_000, "#{stage}")
        # The view has handled the fact that took the card, and answers
        # again only once a report it sent itself on it has reached here.
        _ = render(view)
        refute_received {:host, {:system_layer, ^id, _outcome}}
      end

      end_views()
    end

    test "a question no longer waiting takes its card away when it is answered", setup do
      view = screen!(setup)
      {run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      # The run ends and its announcement is lost: the answer is refused
      # as no longer waiting, the card says so and offers nothing, and
      # goes when the person closes it.
      {:ok, _ended} =
        Arca.Execution.record_end(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), setup.ctx.athanor_id),
          run.execution_id,
          "cancelled",
          %{completed_at: DateTime.utc_now(), duration_ms: 1},
          run.attempt_id,
          grant: :stored,
          verify: fn _grant -> :ok end
        )

      choose(view, "allow_once")
      assert has_element?(view, ~s([data-test="question-said"]), "no longer waiting")
      assert offered(view) == []
      view |> element(~s([data-test="prompt-dismiss"]), "Close") |> render_click()
      assert open_prompt(view) == nil
      refute_received {:answered, ^ref}
      end_views()
    end
  end

  # ---------------------------------------------------------------------------
  # Who may read it
  # ---------------------------------------------------------------------------

  describe "a frame" do
    # A frame's context is the person's, under the frame credential's
    # surface, as `Sanctum.Caller`'s frame clause leaves it: one granted
    # `prompt.changes` hears a question's ref and nothing more, and cannot
    # exchange the ref for what the question says.
    test "is refused question.pending for a ref it heard", setup do
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)

      frame = %{
        setup.ctx
        | auth_method: :tincture,
          frame: %{id: "fcr_card", tincture: "t:local.board:1.0.0"}
      }

      assert {:error, %{reason: {:consent_class_required, _surface}}} =
               Sanctum.Gate.call_external("question", frame, %{
                 "action" => "pending",
                 "ref" => ref
               })
    end
  end

  # ---------------------------------------------------------------------------
  # Each line
  # ---------------------------------------------------------------------------

  describe "each line" do
    # A reagent that needs an API key for api.example.com, attached to its
    # requests: its registry row.
    defp mailer!(ctx) do
      manifest = %{
        "name" => "mailer",
        "version" => "1.0.0",
        "publisher" => "local",
        "caps" => %{"egress" => %{"domains" => ["api.example.com"]}},
        "needs" => %{
          "key" => %{
            "type" => "api_key:example.com",
            "reason" => "to send mail",
            "hosts" => ["api.example.com"],
            "fields" => ["key"],
            "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
          }
        }
      }

      {:ok, reagent} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "mailer", "1.0.0",
          manifest: manifest
        )

      reagent
    end

    # An own API key entry for api.example.com, holding `key`, labelled
    # for the provider example.com.
    defp key_entry!(ctx, name) do
      {:ok, entry} =
        Arca.VaultStorage.put(Context.actor(ctx), %{
          name: name,
          kind: "api_key",
          provider_hint: "example.com",
          sealed_payload: "sealed-bytes",
          binding_digest: "sha256:d0",
          field_names: ~s(["key"]),
          destination: Arca.Test.Shares.destination()
        })

      entry
    end

    defp entry_value(entry), do: "vault_entry_id:" <> entry.id

    test "a host line reads who wants the reagent to reach the host", setup do
      view = screen!(setup)

      {_run, ref} =
        Q.open!(setup.ctx, setup.reagent,
          request: %{
            line: {:http, "api.example.com"},
            summary: "http api.example.com",
            operation: "https://api.example.com:443"
          }
        )

      shows!(view, Prompt.question_id(ref))
      assert heading(view) == "You want tables to reach api.example.com."
      assert has_element?(view, ~s([data-test="question"][data-line="http"][data-state="open"]))

      assert has_element?(
               view,
               ~s(#system-layer-title [data-test="question-host"]),
               "api.example.com"
             )

      assert offered(view) == @known
      refute has_element?(view, ~s([data-test="question-entries"]))
      end_views()
    end

    test "a storage line reads the act, the actual path and the declared path an always covers",
         setup do
      view = screen!(setup)

      {_run, ref} =
        Q.open!(setup.ctx, setup.reagent,
          caller: "agent:aqua",
          request: %{
            line: {:storage, {"write", "notes/"}},
            summary: "storage write notes/",
            operation: "write notes/today.md"
          }
        )

      shows!(view, Prompt.question_id(ref))
      assert heading(view) == "aqua wants tables to write notes/today.md, under notes/."
      assert has_element?(view, ~s([data-test="question-act"]), "write")
      assert has_element?(view, ~s([data-test="question-path"]), "notes/today.md")
      assert has_element?(view, ~s([data-test="question-pattern"]), "notes/")
      end_views()
    end

    test "a credential line lists its fitting entries, the allowed first and the default " <>
           "marked, and an allow names the entry chosen",
         setup do
      reagent = mailer!(setup.ctx)
      # The provider's first entry is the athanor's default for it.
      default = key_entry!(setup.ctx, "first")
      allowed = key_entry!(setup.ctx, "second")
      line = "credential key api.example.com"

      {:ok, _standing} =
        Sanctum.Questions.set(
          setup.ctx,
          "local",
          "mailer",
          line,
          Prima.Question.Line.digest(line),
          %Prima.Question.Standing{effect: :allow, caller: :person},
          %{vault_entry_id: allowed.id}
        )

      view = screen!(setup)

      # The run names the default, which no answer allows: the card asks.
      {_run, ref} =
        Q.open!(setup.ctx, reagent,
          request: %{
            line: {:credential, {"key", "api.example.com"}},
            summary: line,
            operation: line,
            connection: "first"
          }
        )

      id = Prompt.question_id(ref)
      shows!(view, id)
      assert heading(view) == "You want mailer to use key at api.example.com."

      entries =
        view
        |> render()
        |> find(~s([data-test="question-entries"] [data-test="question-entry"]))

      assert Enum.map(entries, &hd(LazyHTML.attribute(&1, "data-entry"))) ==
               [entry_value(allowed), entry_value(default)]

      [first, second] = entries
      assert LazyHTML.attribute(first, "data-allowed") != []
      assert LazyHTML.attribute(first, "data-suggested") == []
      assert LazyHTML.attribute(second, "data-allowed") == []
      assert LazyHTML.attribute(second, "data-suggested") != []
      # The entry the run named is chosen as the card opens.
      assert LazyHTML.attribute(first, "aria-checked") == ["false"]
      assert LazyHTML.attribute(second, "aria-checked") == ["true"]

      # A press chooses another, and another press the named one again.
      for chosen <- [allowed, default] do
        view
        |> element(~s([data-test="question-entry"][data-entry="#{entry_value(chosen)}"]))
        |> render_click()

        assert has_element?(
                 view,
                 ~s([data-test="question-entry"][data-entry="#{entry_value(chosen)}"][aria-checked="true"])
               )
      end

      # Always names the entry chosen, so the next run naming it passes
      # unasked.
      choose(view, "allow_always_this_caller")
      assert_receive {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "allowed"

      assert Enum.sort(Enum.map(Q.standing(setup.ctx, "mailer"), & &1.vault_entry_id)) ==
               Enum.sort([allowed.id, default.id])

      assert {:answer, {:allowed, %{vault_entry_id: used}}} =
               Sanctum.Questions.ask(
                 %{setup.ctx | origin: :interactive},
                 Q.run!(setup.ctx, reagent),
                 1,
                 Q.request(
                   line: {:credential, {"key", "api.example.com"}},
                   summary: line,
                   operation: line,
                   connection: "first"
                 )
               )

      assert used == default.id

      end_views()
    end

    # Always on a credential line allows the entry chosen and nothing
    # more: a run of the same caller that uses another entry, or names
    # none while several are allowed, still asks, so a card for which
    # another key is allowed already promises no later call.
    for named <- [nil, "spare"] do
      test "a left credential card's Always lets through the calls it says, " <>
             "the run naming #{inspect(named)}",
           setup do
        reagent = mailer!(setup.ctx)
        main = key_entry!(setup.ctx, "main")
        spare = key_entry!(setup.ctx, "spare")
        line = "credential key api.example.com"

        allow = fn entry ->
          {:ok, _standing} =
            Sanctum.Questions.set(
              setup.ctx,
              "local",
              "mailer",
              line,
              Prima.Question.Line.digest(line),
              %Prima.Question.Standing{effect: :allow, caller: :person},
              %{vault_entry_id: entry.id}
            )
        end

        allow.(main)
        if is_nil(unquote(named)), do: allow.(spare)

        ask = fn connection ->
          request =
            Q.request(
              line: {:credential, {"key", "api.example.com"}},
              summary: line,
              operation: line,
              connection: connection
            )

          Sanctum.Questions.ask(
            %{setup.ctx | origin: :schedule},
            Q.run!(setup.ctx, reagent),
            1,
            request
          )
        end

        view = screen!(setup)
        assert {:answer, :asked} = ask.(unquote(named))
        {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(setup.ctx)
        shows!(view, Prompt.question_id(ref))

        # The person chooses main, already allowed, and answers Always.
        view
        |> element(~s([data-test="question-entry"][data-entry="#{entry_value(main)}"]))
        |> render_click()

        assert has_element?(
                 view,
                 ~s([data-test="question-always-covers"]),
                 unquote(
                   if named,
                     do: "mailer may use this key at api.example.com without asking.",
                     else: "a run that does not name its key still asks."
                 )
               )

        choose(view, "allow_always_this_caller")
        assert_receive {:answered, ^ref}

        # A run that uses main passes; the same run as before asks again.
        assert {:answer, {:allowed, %{vault_entry_id: used}}} = ask.("main")
        assert used == main.id
        assert {:answer, :asked} = ask.(unquote(named))
        end_views()
      end
    end

    test "an entry the card does not offer is never chosen", setup do
      reagent = mailer!(setup.ctx)
      entry = key_entry!(setup.ctx, "only")
      view = screen!(setup)
      line = {:credential, {"key", "api.example.com"}}

      {_run, ref} =
        Q.open!(setup.ctx, reagent, request: %{line: line, summary: "s", operation: "o"})

      id = Prompt.question_id(ref)
      shows!(view, id)

      view
      |> with_target("#system-layer")
      |> render_click("question_entry", %{"id" => id, "entry" => "vault_entry_id:elsewhere"})

      assert has_element?(
               view,
               ~s([data-test="question-entry"][data-entry="#{entry_value(entry)}"][aria-checked="true"])
             )

      choose(view, "allow_once")
      assert_receive {:answered, ^ref}
      assert Q.row(setup.ctx, ref).vault_entry_id == entry.id
      end_views()
    end

    test "a credential line no entry fits offers no allow, only no", setup do
      reagent = mailer!(setup.ctx)
      view = screen!(setup)

      {_run, ref} =
        Q.open!(setup.ctx, reagent,
          request: %{
            line: {:credential, {"key", "api.example.com"}},
            summary: "s",
            operation: "o"
          }
        )

      shows!(view, Prompt.question_id(ref))
      assert has_element?(view, ~s([data-test="question-no-entries"]))
      assert offered(view) == []
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
      end_views()
    end

    test "a secret line says in the strongest words that the reagent holds the value", setup do
      reagent = mailer!(setup.ctx)
      view = screen!(setup)

      {_run, ref} =
        Q.open!(setup.ctx, reagent,
          request: %{line: {:secret, "key"}, summary: "secret key", operation: "secret key"}
        )

      shows!(view, Prompt.question_id(ref))
      assert heading(view) == "You want mailer to read the secret key itself."
      assert has_element?(view, ~s([data-test="question"][data-line="secret"]))

      assert has_element?(
               view,
               ~s([data-test="question-secret-warning"]),
               "mailer would hold this secret's value itself"
             )

      end_views()
    end

    test "a turn's tool line names the tool its Aqua wants to use" do
      subject = %{
        ref: "q_tool",
        state: "open",
        entries: [],
        publisher: "local",
        name: "aqua",
        line: "tool notes.keep",
        title: "tool",
        summary: "tool notes.keep",
        operation: "notes.keep",
        caller: "agent:aqua",
        deadline: DateTime.utc_now(),
        masked: false
      }

      html = render_component(&PrismWeb.SystemLayer.Question.headline/1, subject: subject)

      text =
        html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

      assert text == "aqua wants to use the tool notes.keep."
      assert [_tool] = find(html, ~s([data-test="question-tool"]))
    end

    test "a question its run left offers always and no alone; always answers it", setup do
      view = screen!(setup)
      run = Q.run!(setup.ctx, setup.reagent)

      # Nobody watches a scheduled run: its line is left, the run told
      # `asked`.
      assert {:answer, :asked} =
               Sanctum.Questions.ask(%{setup.ctx | origin: :schedule}, run, 1, Q.request())

      {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(setup.ctx)
      id = Prompt.question_id(ref)
      shows!(view, id)

      assert has_element?(view, ~s([data-test="question"][data-state="left"]))
      assert offered(view) == ["allow_always_this_caller"]
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")

      # This time only is not offered, so its event sends nothing.
      view
      |> with_target("#system-layer")
      |> render_click("question_answer", %{"id" => id, "choice" => "allow_once"})

      refute_received :answer_dispatched

      choose(view, "allow_always_this_caller")
      assert_receive {:answered, ^ref}
      assert [%{effect: "allow", until: nil, line: "ask delete_table"}] = Q.standing(setup.ctx)
      end_views()
    end

    test "Don't allow on a left card keeps nothing: a new screen draws no card, and the next " <>
           "unwatched run leaves a new one",
         setup do
      view = screen!(setup)

      left! = fn ->
        run = Q.run!(setup.ctx, setup.reagent)

        assert {:answer, :asked} =
                 Sanctum.Questions.ask(%{setup.ctx | origin: :schedule}, run, 1, Q.request())

        {:ok, %{ref: ref, state: "left"}} =
          Arca.Questions.by_key(Context.actor(setup.ctx), setup.user.user_id, run.attempt_id, 1)

        ref
      end

      ref = left!.()
      id = Prompt.question_id(ref)
      shows!(view, id)

      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert_receive {:answered, ^ref}
      assert %{state: "denied", standing_answer_id: nil} = Q.row(setup.ctx, ref)
      assert Q.standing(setup.ctx) == []
      assert open_prompt(view) == nil

      # It waits no more: a screen opened now draws no card.
      again = screen!(setup)
      assert open_prompt(again) == nil

      # The next run that meets the line asks again, on a new card.
      next = left!.()
      assert next != ref
      shows!(again, Prompt.question_id(next))
      assert has_element?(again, ~s([data-test="question"][data-state="left"]))
      end_views()
    end

    # A left question waits past its run's deadline, for its answer alone.
    test "a question its run left counts down to nothing and says it waits for an answer",
         setup do
      view = screen!(setup)
      run = Q.run!(setup.ctx, setup.reagent)

      assert {:answer, :asked} =
               Sanctum.Questions.ask(%{setup.ctx | origin: :schedule}, run, 1, Q.request())

      {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(setup.ctx)
      shows!(view, Prompt.question_id(ref))

      refute has_element?(view, ~s([data-test="question-countdown"]))
      refute has_element?(view, ~s([data-test="question-deadline"]))
      refute has_element?(view, ~s([data-test="question-frame"]), "Waits until")

      assert has_element?(
               view,
               ~s([data-test="question-left"]),
               "This attempt ended at a question. Don't allow keeps nothing."
             )

      end_views()
    end

    test "a question its run left whose Always is refused says only no is left", setup do
      view = screen!(setup)
      run = Q.run!(setup.ctx, setup.reagent)

      assert {:answer, :asked} =
               Sanctum.Questions.ask(%{setup.ctx | origin: :schedule}, run, 1, Q.request())

      {:ok, [%{ref: ref, state: "left"}]} = Sanctum.Questions.pending(setup.ctx)
      id = Prompt.question_id(ref)
      shows!(view, id)

      # The reagent leaves while the card waits: an answer that would last
      # is refused, and a left question takes none given once.
      {:ok, _} =
        Arca.EntryStorage.delete_entry(Context.actor(setup.ctx), "tables", "1.0.0", "local", "r")

      choose(view, "allow_always_this_caller")
      assert open_prompt(view) == id

      assert has_element?(
               view,
               ~s([role="alert"]),
               "No installed version asks for this permission in these words, so this answer " <>
                 "cannot be kept, and its run has stopped: you can only not allow it."
             )

      refute render(view) =~ "this time only"
      assert offered(view) == []
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
      refute has_element?(view, ~s([data-test="question-left"]), "Always")
      assert Q.standing(setup.ctx) == []
      end_views()
    end

    # A left card's words follow what it offers: one that offers no Always
    # (after Always was refused, on a credential line no entry fits, for a
    # caller it cannot name) says nothing of Always.
    test "a left card that offers no Always says nothing of it" do
      left = fn line, caller ->
        {:ok, prompt} =
          Prompt.question(%{
            ref: "q_left_words",
            state: "left",
            entries: [],
            preview: %{
              "publisher" => "local",
              "name" => "mailer",
              "line" => line,
              "title" => line,
              "summary" => "",
              "operation" => "GET https://api.example.com/",
              "caller" => caller,
              "deadline" => DateTime.to_iso8601(DateTime.utc_now()),
              "masked" => false,
              "visitor" => nil,
              "shared" => false
            }
          })

        prompt
      end

      refused = left.("http api.example.com", "person")
      refused = Map.put(refused, :choice, %{Question.choice(refused) | once_only: true})

      for prompt <- [
            refused,
            left.("credential api_key api.example.com", "person"),
            left.("http api.example.com", "unknown")
          ] do
        assert Question.offered(prompt) == []
        html = render_component(&Question.card/1, prompt: prompt)
        assert html =~ "This attempt ended at a question."
        refute html =~ "Always"
        assert choices_line(prompt) == ""
      end

      # One that offers Always still says what it does.
      offering = left.("http api.example.com", "person")
      assert Question.offered(offering) == ["allow_always_this_caller"]
      assert choices_line(offering) =~ "mailer may read from and send to api.example.com"
    end

    # A card for `line`, asked by `name`, in runs `caller` starts.
    defp lined(line, name, opts) do
      {:ok, prompt} =
        Prompt.question(%{
          ref: "q_covers",
          state: Keyword.get(opts, :state, "open"),
          entries: Keyword.get(opts, :entries, []),
          caller_name: opts[:caller_name],
          preview: %{
            "publisher" => "local",
            "name" => name,
            "line" => line,
            "title" => "delete a table",
            "summary" => "",
            "operation" => Keyword.get(opts, :operation, line),
            "caller" => Keyword.get(opts, :caller, "person"),
            "deadline" => DateTime.to_iso8601(DateTime.utc_now()),
            "masked" => false,
            "visitor" => nil,
            "shared" => false
          }
        })

      prompt
    end

    # Under the answers that last, one line: for whom, what it covers, how wide, and where
    # it is taken back; with more than one key allowed, no promise that a
    # later call goes through.
    test "a card that offers Always says in one line what it covers and where to take it back" do
      key = fn id, allowed ->
        %{name: id, vault_entry_id: id, allowed: allowed, suggested: false, named: id == "main"}
      end

      on_page = fn name ->
        "Take it back in the Compendium, in Settings: #{name}, then Run #{name}, under Permissions."
      end

      you = "when you start it yourself, "

      for {line, name, entries, covers, back} <- [
            {"storage read data/", "files", [],
             you <> "files may read anything under data/ without asking.", on_page.("files")},
            {"storage write notes.md", "files", [],
             you <> "files may write notes.md without asking.", on_page.("files")},
            {"storage list *", "files", [],
             you <> "files may list anything in your files without asking.", on_page.("files")},
            {"http wttr.in", "http", [],
             you <> "http may read from and send to wttr.in without asking.", on_page.("http")},
            {"credential key api.example.com", "mailer", [key.("main", false)],
             you <> "mailer may use this key at api.example.com without asking.",
             on_page.("mailer")},
            {"credential key api.example.com", "mailer", [key.("main", false), key.("two", true)],
             you <>
               "mailer may use this key too. With two keys allowed, a run that does not name " <>
               "its key still asks.", on_page.("mailer")},
            {"secret key", "mailer", [key.("main", false)],
             you <> "mailer may read this secret without asking.", on_page.("mailer")},
            {"ask delete_table", "tables", [],
             you <> "tables may do this action, on anything, without asking.",
             on_page.("tables")},
            {"tool notes.pin", "aqua", [],
             "Aqua and its crew may use notes.pin, whatever the details, without asking.",
             "Take it back under Tool Permissions on Aqua's page, in Settings."}
          ],
          {state, lasting} <- [{"open", "For those minutes, or always: "}, {"left", "Always: "}] do
        assert choices_line(lined(line, name, state: state, entries: entries)) ==
                 lasting <> covers <> " " <> back
      end
    end

    # The road the line names, walked by a person who administers nothing
    # and chose nothing: Settings lists the Compendium for everybody.
    test "a person takes an Always back by the road the line names", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      choose(view, "allow_always_this_caller")
      assert_receive {:answered, ^ref}
      assert [_standing] = Q.standing(setup.ctx)

      {settings, _html} = mount_athanor(setup.conn, "/settings")
      assert has_element?(settings, ~s(#settings-list a[href$="/compendium"]), "Compendium")

      {compendium, _html} = mount_athanor(setup.conn, "/compendium")
      row = "tr[phx-click]"
      wait_until(fn -> has_element?(compendium, row, "tables") end, 5_000, "the reagent's row")
      compendium |> element(row, "tables") |> render_click()
      link = ~s(a[data-test="run-page"])
      wait_until(fn -> has_element?(compendium, link, "Run tables") end, 5_000, "its link")

      [href] =
        compendium
        |> element(link)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      {:ok, page, _html} = live(setup.conn, href)
      page |> element(~s([data-test="permission-forget"]), "Remove") |> render_click()
      assert Q.standing(setup.ctx) == []
      end_views()
    end

    # An answer stands for who started the run and for no other starter.
    test "the line under Always names whose runs it covers" do
      for {caller, caller_name, whose} <- [
            {"person", nil, "when you start it yourself"},
            {"agent:aqua", nil, "when Aqua or its crew starts it"},
            {"tincture:local.board", nil, "when board starts it"},
            {"key:key_1", "laptop", "when the API key laptop starts it"},
            {"schedule:sch_1", "nightly", "when the schedule nightly starts it"},
            {"webhook:wh_1", "deploys", "when the webhook deploys starts it"}
          ] do
        assert choices_line(
                 lined("http wttr.in", "http", caller: caller, caller_name: caller_name)
               ) =~
                 "always: #{whose}, http may read from and send to wttr.in without asking."
      end
    end

    # Every storage act a shipped reagent declares reads as English: in the
    # card's heading, under Always and in the sentence a run stops with.
    test "each act a shipped reagent declares is an English verb wherever a question is told" do
      english = %{
        "read" => {"read data/a.txt", "read anything under data/", "read something under data/"},
        "write" =>
          {"write data/a.txt", "write anything under data/", "write something under data/"},
        "append" =>
          {"add to data/a.txt", "add to anything under data/", "add to something under data/"},
        "list" => {"list data/a.txt", "list anything under data/", "list something under data/"},
        "delete" =>
          {"delete data/a.txt", "delete anything under data/", "delete something under data/"},
        "exists" =>
          {"check whether data/a.txt exists", "check whether anything under data/ exists",
           "check whether something under data/ exists"}
      }

      manifests =
        Path.expand("../../../../../seed/entries/*/r/*/*/cyfr-manifest.json", __DIR__)
        |> Path.wildcard()

      acts =
        for path <- manifests,
            %{"caps" => %{"storage" => %{"actions" => acts}}} <-
              [path |> File.read!() |> Jason.decode!()],
            act <- acts,
            uniq: true,
            do: act

      assert "exists" in acts
      assert acts -- Map.keys(english) == []

      for act <- acts do
        {heads, always, stopped} = english[act]
        prompt = lined("storage #{act} data/", "files", operation: "#{act} data/a.txt")

        heading =
          render_component(&Question.headline/1, subject: prompt.subject)
          |> LazyHTML.from_fragment()
          |> LazyHTML.text()
          |> String.split()
          |> Enum.join(" ")

        assert heading == "You want files to #{heads}, under data/."
        assert choices_line(prompt) =~ "files may #{always} without asking."

        assert Opus.Close.stopped_at_line("r:local.files", {:storage, {act, "data/"}}) =~
                 "files wanted to #{stopped}. "
      end
    end

    defp choices_line(prompt) do
      render_component(&Question.choices/1,
        id: "layer",
        prompt: prompt,
        offered: Question.offered(prompt),
        myself: nil,
        button_class: fn _primary -> "" end
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="question-always-covers"]))
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    # A watched card says what its clock's end does, before it comes.
    test "an open card says what happens when its time runs out; a left one has no clock",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      assert has_element?(
               view,
               ~s([data-test="question-at-zero"]),
               "If the time runs out, the work stops and this card then offers no more than " <>
                 ~s("Always".)
             )

      end_views()
    end

    # Every left card says what its Don't allow does, a visit's in its own
    # words.
    test "a left card says what Don't allow does, with or without Always, for a run or a visit" do
      left = fn line, visitor ->
        {:ok, prompt} =
          Prompt.question(%{
            ref: "q_left_no",
            state: "left",
            entries: [],
            preview: %{
              "publisher" => "local",
              "name" => "mailer",
              "line" => line,
              "title" => line,
              "summary" => "",
              "operation" => "GET https://api.example.com/",
              "caller" => "person",
              "deadline" => DateTime.to_iso8601(DateTime.utc_now()),
              "masked" => false,
              "visitor" => visitor,
              "shared" => false
            }
          })

        prompt
      end

      words = fn prompt ->
        render_component(&Question.card/1, prompt: prompt)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="question-left"]))
        |> LazyHTML.text()
        |> String.split()
        |> Enum.join(" ")
      end

      no = "Don't allow keeps nothing."

      # A credential line no entry fits offers no Always.
      assert words.(left.("credential api_key api.example.com", nil)) ==
               "This attempt ended at a question. " <> no

      assert words.(left.("credential api_key api.example.com", "Vera Visitor")) ==
               "Vera Visitor is waiting for you, so the visit stopped here. " <> no

      assert words.(left.("http api.example.com", "Vera Visitor")) ==
               "Vera Visitor is waiting for you, so the visit stopped here. " <> no
    end

    # A visit's secret card with an entry to choose: its words keep the
    # visitor and promise no next visit.
    test "a visit's left secret card keeps the visitor and promises no next visit" do
      {:ok, prompt} =
        Prompt.question(%{
          ref: "q_left_visit_secret",
          state: "left",
          entries: [
            %{
              name: "main",
              vault_entry_id: "vlt_main",
              allowed: false,
              suggested: false,
              named: false
            }
          ],
          preview: %{
            "publisher" => "local",
            "name" => "mailer",
            "line" => "secret key",
            "title" => "secret key",
            "summary" => "",
            "operation" => "secret key",
            "caller" => "person",
            "deadline" => DateTime.to_iso8601(DateTime.utc_now()),
            "masked" => false,
            "visitor" => "Vera Visitor",
            "shared" => false
          }
        })

      assert Question.offered(prompt) == ["allow_always_this_caller"]

      words =
        render_component(&Question.card/1, prompt: prompt)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="question-left"]))
        |> LazyHTML.text()
        |> String.split()
        |> Enum.join(" ")

      assert words ==
               "Vera Visitor is waiting for you, so the visit stopped here. Don't allow keeps nothing."
    end
  end
end
