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
  A reagent's question as the page's layer draws it: on every open
  screen of the person's, one card per question however the read and the
  fact race; CYFR's frame around the reagent's words, which stay inside
  their block; each choice sending the answer it names, and a closed card
  "Don't allow", once; the card leaving when its question stops waiting;
  and "Always allow" for any caller through its fresh confirmation, drawn
  inside the card on the screen that asked and in front of the card on
  the others, the answer repeated exactly once.

  Questions are opened with no runner (`Cyfr.Test.QuestionFixtures`).
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.QuestionFixtures, as: Q
  alias PrismWeb.SystemLayer.Prompt
  alias PrismWeb.SystemLayerQuestionTest.{GuestHost, Host}
  alias Sanctum.Context
  alias Sanctum.TestContext.Authenticator

  @answered [:cyfr, :sanctum, :question, :answered]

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
        authenticated: true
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

  # A passkey's proof given from `view`: the layer opens the account pages
  # with the record's request, and the person's passkey answers it there.
  defp prove_here!(view, ref, authenticator) do
    view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()
    assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, request} = fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()
    ctx = view_context(view)
    account = Sanctum.TestContext.account!(ctx.user_id)
    answer = Authenticator.answer(authenticator, request, account.identifier)

    assert {:ok, %{purpose: :confirm, ref: ^ref}} =
             Sanctum.SignIn.answer(
               Arca.Test.SuiteBoot.instance(),
               answer,
               {:session, ctx.session_token_hash},
               entry: :loopback
             )
  end

  # The open card's heading as a person reads it.
  defp heading(view) do
    [title] = find(render(view), "#system-layer-title")
    title |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  # The ref of the confirmation the screen's card waits on.
  defp waited_ref(view) do
    [ref] = Map.keys(layer_assigns(view).panels)
    ref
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
        assert length(find(render(view), ~s([data-test="question-choice"]))) == 5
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

    test "asks Allow this? over two named groups, draws every answer alike, the caller's " <>
           "four on one line wide and two by two narrow, and wraps its line at a word",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      html = render(view)

      assert has_element?(view, ~s([data-test="question-choices"] > p), "Allow this?")

      # Each group named by its heading, and its buttons in the person's words.
      label = fn el -> el |> LazyHTML.text() |> String.split() |> Enum.join(" ") end

      for {group, name, labels} <- [
            {"question-caller-row", "For you", ["Never", "Just once", "For an hour", "Always"]},
            {"question-any-caller", "For everyone", ["Always"]}
          ] do
        [fieldset] = find(html, ~s(fieldset[data-test="#{group}"]))
        assert fieldset |> find("legend") |> hd() |> label.() == name
        assert fieldset |> find("button") |> Enum.map(label) == labels
      end

      # Its passkey said beside the button for everyone, and read with it.
      [everyone] = find(html, ~s([data-test="question-any-caller"] button))
      [said] = LazyHTML.attribute(everyone, "aria-describedby")
      assert has_element?(view, "##{said}", "asks for your passkey")

      # No answer is the filled one: the most lasting is no default.
      buttons = find(html, ~s([data-test="question-choice"]))
      classes = Enum.map(buttons, &hd(LazyHTML.attribute(&1, "class")))
      assert length(classes) == 5
      refute Enum.any?(classes, &(&1 =~ "bg-blue-600"))
      row_classes = Enum.take(classes, 4)
      assert row_classes |> Enum.uniq() |> length() == 1
      assert hd(row_classes) =~ "min-h-11"

      [row] = find(html, ~s([data-test="question-caller-row"] > div))
      row = row |> LazyHTML.attribute("class") |> hd() |> String.split()
      assert "grid-cols-2" in row
      assert "sm:flex-nowrap" in row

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

    test "takes focus on its sentence, then Tab to the cross, Details, its operation and the groups",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))

      # In document order, which is the order Tab takes: the sentence the
      # browser half focuses first, then each stop.
      stops =
        render(view)
        |> find("#system-layer-dialog :is(button, summary, [tabindex])")
        |> Enum.map(&(List.first(LazyHTML.attribute(&1, "data-test")) || hd(LazyHTML.tag(&1))))

      assert ["h2", "prompt-close", "summary", "question-block", "question-choice" | rest] =
               stops

      assert {choices, ["prompt-dismiss"]} = Enum.split_while(rest, &(&1 == "question-choice"))
      assert Enum.uniq(choices) == ["question-choice"]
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
           "and offers one unknown no answer that lasts for it",
         setup do
      view = screen!(setup)

      known =
        ~w(deny_always_this_caller allow_once allow_hour_this_caller allow_always_this_caller)

      # Each caller: its full words (Details), its name in the sentence and
      # in its group (italic), the sentence, and its row.
      for {caller, words, name, group_word, headline, row} <- [
            {"person", "you", nil, nil, "You are trying to use tables to delete a table", known},
            {"agent:aqua", "the assistant aqua", "aqua", "aqua",
             "aqua is trying to use tables to delete a table", known},
            {"tincture:local.board", "the tincture local.board", "board", "board",
             "board is trying to use tables to delete a table", known},
            # A publisher may hold dots; the app's own name never does.
            {"tincture:stripe.com.q-asker", "the tincture stripe.com.q-asker", "q-asker",
             "q-asker", "q-asker is trying to use tables to delete a table", known},
            {"device:pcl_0123456789abcdef", "a paired device (…abcdef)",
             "A paired device (…abcdef)", "a paired device (…abcdef)",
             "A paired device (…abcdef) is trying to use tables to delete a table", known},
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
        assert offered(view) == row ++ ["allow_always_any_caller"]

        assert has_element?(
                 view,
                 ~s([data-test="question-any-caller"] [data-choice="allow_always_any_caller"])
               )

        if caller == "unknown",
          do:
            assert(has_element?(view, ~s([data-test="question-caller-row"] button), "Just once"))

        Q.end!(setup.ctx, run, :withdrawn)
        wait_until(fn -> open_prompt(view) == nil end, 2_000, "the card gone")
      end

      end_views()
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
               PrismWeb.Ops.call_tool(other, "vault/create", %{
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
            workspace_outcome: "done",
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
          entry: :loopback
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
      assert hd(LazyHTML.attribute(summary, "class")) =~ "text-amber-100"
      [h2] = find(html, "#system-layer-title")
      assert "font-normal" in String.split(hd(LazyHTML.attribute(h2, "class")))
      refute hd(LazyHTML.attribute(h2, "class")) =~ "text-amber-100"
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
      assert length(find(html, ~s([data-test="question-choice"]))) == 5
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
    # The caller's row: each answer lands without a fresh confirmation, and
    # the three that last cover this caller alone. The answer for any
    # caller, which needs one, is under "always allow for any caller".
    test "in the caller's row sends the answer it names with no confirmation, and the card leaves",
         setup do
      view = screen!(setup)

      cases = [
        {"deny_always_this_caller", "denied", {"deny", nil, "agent:aqua"}},
        {"allow_once", "allowed", nil},
        {"allow_hour_this_caller", "allowed", {"allow", :hour, "agent:aqua"}},
        {"allow_always_this_caller", "allowed", {"allow", nil, "agent:aqua"}}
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

          {effect, lasts, caller} ->
            assert [answer] = Enum.filter(Q.standing(setup.ctx), &(&1.question_ref == ref))
            assert %{effect: ^effect, caller: ^caller, action: "delete_table"} = answer

            case lasts do
              nil ->
                assert answer.until == nil

              :hour ->
                left = DateTime.diff(answer.until, DateTime.utc_now(), :second)
                assert left in 3500..3600
            end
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

      choose(view, "allow_hour_this_caller")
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

        :ok =
          Arca.EntryStorage.delete_entry(
            Context.actor(setup.ctx),
            "tables",
            "1.0.0",
            "local",
            "r"
          )

        choose(view, "allow_hour_this_caller")
        assert open_prompt(view) == id

        assert has_element?(
                 view,
                 ~s([role="alert"]),
                 "No installed version asks for this permission in these words, so this answer " <>
                   "cannot be kept: you can still allow it just once, or not allow it."
               )

        refute render(view) =~ "no longer installed"
        assert has_element?(view, ~s([data-test="question-choices"]))
        assert Q.standing(setup.ctx) == []
        refute_received {:answered, ^ref}

        # Only the answers given once are offered from then on.
        assert offered(view) == ["allow_once"]
        refute has_element?(view, ~s([data-test="question-any-caller"]))
        assert has_element?(view, ~s([data-test="question-caller-row"] button), "Just once")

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
            ~w(allow_hour_this_caller allow_always_this_caller deny_always_this_caller deny_once) do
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
        Q.open!(setup.ctx, setup.reagent, request: %{action: "delete_rows"})

      unconfirmable_id = Prompt.question_id(unconfirmable)

      {:ok, %{questions: [entry]}} =
        PrismWeb.Ops.call_tool(setup.ctx, "question/pending", %{"ref" => unconfirmable})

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

      :ok =
        Arca.EntryStorage.delete_entry(
          Context.actor(setup.ctx),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      choose(view, "allow_hour_this_caller")
      assert offered(view) == ["allow_once"]
      close.(once_only)

      refute_receive {:answered, _again}, 200
      end_views()
    end

    # The × in the card's header puts it away as Escape does: what the
    # reagent asks still waits, answered nowhere, and the top bar's press
    # draws the card again. Its footer's "Don't allow" is that answer, once.
    test "× puts the card away answering nothing; Don't allow answers once", setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      assert has_element?(
               view,
               ~s([data-test="prompt-close"][aria-label="Put away, and decide later"])
             )

      view |> element(~s([data-test="prompt-close"])) |> render_click()
      refute_receive {:answered, ^ref}, 200
      assert Q.row(setup.ctx, ref).state == "open"
      assert open_prompt(view) == nil
      refute_received {:host, {:system_layer, ^id, _outcome}}

      view |> with_target("#system-layer") |> render_click("bring_back", %{})
      assert open_prompt(view) == id

      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert_receive {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "denied"
      assert Q.standing(setup.ctx) == []
      assert_receive {:host, {:system_layer, ^id, :dismissed}}
      assert open_prompt(view) == nil
      end_views()
    end
  end

  # ---------------------------------------------------------------------------
  # Leaving
  # ---------------------------------------------------------------------------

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
      once = PrismWeb.SystemLayer.Question.answer("allow_once")

      answer_elsewhere = fn ref ->
        assert {:ok, _answered} =
                 PrismWeb.Ops.call_tool(setup.ctx, "question/answer", %{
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
      # as no longer waiting, and the card goes.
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
  # Always allow, for any caller
  # ---------------------------------------------------------------------------

  describe "always allow for any caller" do
    test "is confirmed inside the card that asked, and the answer is repeated once", setup do
      authenticator = Sanctum.TestContext.passkey!(setup.user.user_id)
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      assert has_element?(
               view,
               ~s([data-test="question-any-caller"] [data-choice="allow_always_any_caller"]),
               "Always"
             )

      assert has_element?(view, ~s([data-test="question-any-caller"]), "asks for your passkey")

      choose(view, "allow_always_any_caller")
      assert_received :answer_dispatched

      # The confirmation is drawn in the card, whose choices step aside.
      assert open_prompt(view) == id
      assert has_element?(view, ~s([data-test="question"]))
      assert has_element?(view, ~s([data-test="confirmation"][data-own="true"]))
      refute has_element?(view, ~s([data-test="question-choices"]))
      assert Q.row(setup.ctx, ref).state == "open"
      assert Q.standing(setup.ctx) == []

      prove_here!(view, waited_ref(view), authenticator)

      assert_receive {:answered, ^ref}, 2_000
      wait_until(fn -> open_prompt(view) == nil end, 2_000, "the card gone")
      assert Q.row(setup.ctx, ref).state == "allowed"
      assert [%{effect: "allow", caller: "any", until: nil}] = Q.standing(setup.ctx)
      refute_receive {:answered, ^ref}, 300

      # The answer was sent twice in all: asked, then repeated once.
      assert_received :answer_dispatched
      refute_received :answer_dispatched
      end_views()
    end

    test "the left button while its confirmation waits cancels that confirmation alone: the " <>
           "choices return and nothing is answered",
         setup do
      Sanctum.TestContext.passkey!(setup.user.user_id)
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(view, id)

      choose(view, "allow_always_any_caller")
      record = waited_ref(view)
      refute has_element?(view, ~s([data-test="question-choices"]))
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Cancel")
      refute has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")

      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()

      assert open_prompt(view) == id
      assert has_element?(view, ~s([data-test="question-choices"]))
      assert has_element?(view, ~s([data-test="prompt-dismiss"]), "Don't allow")
      assert has_element?(view, ~s([data-test="question-said"]), "still unanswered")
      refute_received {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "open"

      assert {:ok, %{state: "cancelled"}} =
               Arca.PendingConfirmations.get(Context.actor(setup.ctx), record)

      end_views()
    end

    test "a proof given while another question's confirmation stands in front of the card is repeated",
         setup do
      authenticator = Sanctum.TestContext.passkey!(setup.user.user_id)
      asking = screen!(setup)
      proving = screen!(setup)
      {_run, first} = Q.open!(setup.ctx, setup.reagent)
      shows!(asking, Prompt.question_id(first))
      choose(asking, "allow_always_any_caller")
      original = waited_ref(asking)
      shows!(proving, Prompt.confirmation_id(original), "the first confirmation")

      # A second question, answered "Always allow" from the other screen:
      # its confirmation steps in front of the first card on the asking
      # screen, whose own confirmation still waits.
      {_run, second} =
        Q.open!(setup.ctx, setup.reagent, request: %{action: "delete_rows"})

      assert {:error, {:confirmation_required, %{id: second_id}}} =
               PrismWeb.Ops.call_tool(view_context(proving), "question/answer", %{
                 "ref" => second,
                 "answer" => %{"effect" => "allow", "lasts" => "always", "covers" => "any_caller"}
               })

      shows!(asking, Prompt.confirmation_id(Prima.Confirmation.ref(second_id)), "in front")
      assert Enum.any?(layer_assigns(asking).queue, &(&1.id == Prompt.question_id(first)))

      prove_here!(proving, original, authenticator)

      assert_receive {:answered, ^first}, 2_000
      assert Q.row(setup.ctx, first).state == "allowed"
      assert [%{action: "delete_table", caller: "any", until: nil}] = Q.standing(setup.ctx)
      assert Q.row(setup.ctx, second).state == "open"
      end_views()
    end

    test "an answer refused while another's confirmation stands in front keeps its words and " <>
           "the answers given once on its card",
         setup do
      authenticator = Sanctum.TestContext.passkey!(setup.user.user_id)
      asking = screen!(setup)
      proving = screen!(setup)
      {_run, first} = Q.open!(setup.ctx, setup.reagent)
      first_card = Prompt.question_id(first)
      shows!(asking, first_card)
      choose(asking, "allow_always_any_caller")
      original = waited_ref(asking)
      shows!(proving, Prompt.confirmation_id(original), "the first confirmation")

      {_run, second} =
        Q.open!(setup.ctx, setup.reagent, request: %{action: "delete_rows"})

      assert {:error, {:confirmation_required, %{id: second_id}}} =
               PrismWeb.Ops.call_tool(view_context(proving), "question/answer", %{
                 "ref" => second,
                 "answer" => %{"effect" => "allow", "lasts" => "always", "covers" => "any_caller"}
               })

      in_front = Prompt.confirmation_id(Prima.Confirmation.ref(second_id))
      shows!(asking, in_front, "in front")

      # The release that declares the action leaves while the first card
      # waits behind: its answer, repeated once proved, is refused there.
      :ok =
        Arca.EntryStorage.delete_entry(
          Context.actor(setup.ctx),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      prove_here!(proving, original, authenticator)

      wait_until(
        fn ->
          Enum.any?(layer_assigns(asking).queue, &(&1.id == first_card and &1[:said] != nil))
        end,
        2_000,
        "the refusal kept on the waiting card"
      )

      asking
      |> with_target("#system-layer")
      |> render_click("put_away", %{"id" => in_front})

      shows!(asking, first_card, "the first card again")

      assert has_element?(
               asking,
               ~s([data-test="question-said"]),
               "No installed version asks for this permission in these words"
             )

      assert offered(asking) == ["allow_once"]
      refute has_element?(asking, ~s([data-test="question-any-caller"]))
      assert Q.row(setup.ctx, first).state == "open"
      assert Q.standing(setup.ctx) == []
      end_views()
    end

    for {fact, words} <- [
          voided: "The confirmation was withdrawn.",
          cancelled: "The confirmation was cancelled.",
          expired: "The confirmation expired."
        ] do
      test "a card's confirmation #{fact} while another's stands in front says so on that card alone",
           setup do
        asking = screen!(setup)
        proving = screen!(setup)
        {_run, first} = Q.open!(setup.ctx, setup.reagent)
        first_card = Prompt.question_id(first)
        shows!(asking, first_card)
        choose(asking, "allow_always_any_caller")
        original = waited_ref(asking)

        # A second question's confirmation, asked from the other screen,
        # steps in front of the first card on the asking screen.
        {_run, second} =
          Q.open!(setup.ctx, setup.reagent, request: %{action: "delete_rows"})

        assert {:error, {:confirmation_required, %{id: second_id}}} =
                 PrismWeb.Ops.call_tool(view_context(proving), "question/answer", %{
                   "ref" => second,
                   "answer" => %{
                     "effect" => "allow",
                     "lasts" => "always",
                     "covers" => "any_caller"
                   }
                 })

        in_front = Prompt.confirmation_id(Prima.Confirmation.ref(second_id))
        shows!(asking, in_front, "in front")

        ctx = view_context(asking)
        actor = Context.actor(ctx)

        :ok =
          Cyfr.Bus.broadcast(
            actor,
            Cyfr.Bus.prompts(actor, ctx.user_id),
            Cyfr.Bus.Prompt.new(actor, :confirmation, unquote(fact), ref: original)
          )

        wait_until(
          fn -> not Map.has_key?(layer_assigns(asking).held, original) end,
          2_000,
          "the first confirmation's end"
        )

        # The confirmation in front, whose own record still waits, says
        # nothing of the first card's.
        assert open_prompt(asking) == in_front
        refute has_element?(asking, ~s([role="alert"]), unquote(words))

        # The first card, back once the one in front is closed, says it.
        asking |> with_target("#system-layer") |> render_click("put_away", %{"id" => in_front})
        assert open_prompt(asking) == first_card
        assert has_element?(asking, ~s([data-test="question-said"]), unquote(words))
        assert has_element?(asking, ~s([data-test="question-choices"]))
        assert Q.row(setup.ctx, first).state == "open"
        end_views()
      end
    end

    test "withdrawn, the confirmation leaves the card and its choices come back unanswered",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      choose(view, "allow_always_any_caller")
      confirmation = waited_ref(view)
      ctx = view_context(view)
      actor = Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.prompts(actor, ctx.user_id),
          Cyfr.Bus.Prompt.new(actor, :confirmation, :voided, ref: confirmation)
        )

      wait_until(
        fn -> has_element?(view, ~s([data-test="question-choices"])) end,
        2_000,
        "the choices back"
      )

      assert has_element?(view, ~s([role="alert"]), "The confirmation was withdrawn.")
      assert layer_assigns(view).held == %{}
      assert Q.row(setup.ctx, ref).state == "open"
      refute_received {:answered, ^ref}
      end_views()
    end

    test "a run that ends while the confirmation waits clears both screens and leaves nothing standing",
         setup do
      asking = screen!(setup)
      other = screen!(setup)
      {run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(asking, Prompt.question_id(ref))
      choose(asking, "allow_always_any_caller")
      confirmation = waited_ref(asking)
      shows!(other, Prompt.confirmation_id(confirmation), "the confirmation in front")

      Q.end!(setup.ctx, run, :withdrawn)

      wait_until(
        fn -> is_nil(open_prompt(asking)) and is_nil(open_prompt(other)) end,
        2_000,
        "both screens clear"
      )

      assert Q.standing(setup.ctx) == []

      assert {:ok, %{state: "cancelled"}} =
               Arca.PendingConfirmations.get(Context.actor(setup.ctx), confirmation)

      end_views()
    end

    test "is confirmed on a second screen, where it goes in front of the card; the asking card repeats once",
         setup do
      authenticator = Sanctum.TestContext.passkey!(setup.user.user_id)
      asking = screen!(setup)
      other = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(asking, id)
      shows!(other, id)

      choose(asking, "allow_always_any_caller")
      confirmation = waited_ref(asking)
      shows!(other, Prompt.confirmation_id(confirmation), "the confirmation in front")
      assert [%{id: ^id}] = layer_assigns(other).queue

      # Titled by what it allows, not by the operation that carries it.
      assert has_element?(
               other,
               "#system-layer-title",
               "Always allow tables to delete a table, for everyone"
             )

      prove_here!(other, confirmation, authenticator)

      assert_receive {:answered, ^ref}, 2_000
      wait_until(fn -> open_prompt(asking) == nil end, 2_000, "the asking card gone")
      wait_until(fn -> open_prompt(other) == nil end, 2_000, "the other screen's card gone")
      assert [%{effect: "allow", caller: "any", until: nil}] = Q.standing(setup.ctx)
      refute_receive {:answered, ^ref}, 300
      end_views()
    end

    test "putting the confirmation away on the second screen answers nothing, and the card comes back",
         setup do
      asking = screen!(setup)
      other = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(asking, id)
      shows!(other, id)

      choose(asking, "allow_always_any_caller")
      confirmation = waited_ref(asking)
      shows!(other, Prompt.confirmation_id(confirmation), "the confirmation in front")

      other
      |> with_target("#system-layer")
      |> render_click("put_away", %{"id" => Prompt.confirmation_id(confirmation)})

      assert open_prompt(other) == id
      assert has_element?(other, ~s([data-test="question-choices"]))
      refute_received {:answered, ^ref}
      assert Q.row(setup.ctx, ref).state == "open"

      # The asking screen still waits on the confirmation, untouched.
      assert has_element?(asking, ~s([data-test="confirmation"][data-ref="#{confirmation}"]))

      assert {:ok, %{state: "pending"}} =
               Arca.PendingConfirmations.get(Context.actor(setup.ctx), confirmation)

      end_views()
    end

    test "cancelled, the confirmation leaves the card and its choices come back unanswered, on both screens",
         setup do
      asking = screen!(setup)
      other = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      id = Prompt.question_id(ref)
      shows!(asking, id)
      shows!(other, id)

      choose(asking, "allow_always_any_caller")
      confirmation = waited_ref(asking)
      shows!(other, Prompt.confirmation_id(confirmation), "the confirmation in front")

      # Its footer's Cancel on the second screen, where it waits in front.
      other |> element(~s([data-test="prompt-dismiss"]), "Cancel") |> render_click()

      wait_until(
        fn -> has_element?(asking, ~s([data-test="question-choices"])) end,
        2_000,
        "the asking card's choices back"
      )

      refute has_element?(asking, ~s([data-test="confirmation"]))
      assert has_element?(asking, ~s([role="alert"]), "still unanswered")
      shows!(other, id, "the other screen's card back")
      assert Q.row(setup.ctx, ref).state == "open"
      refute_received {:answered, ^ref}

      # Asked again, it asks for a new confirmation and repeats only that.
      choose(asking, "allow_always_any_caller")
      refute waited_ref(asking) == confirmation
      end_views()
    end

    test "expired, the confirmation leaves the card and its choices come back unanswered",
         setup do
      view = screen!(setup)
      {_run, ref} = Q.open!(setup.ctx, setup.reagent)
      shows!(view, Prompt.question_id(ref))
      choose(view, "allow_always_any_caller")
      confirmation = waited_ref(view)

      ctx = view_context(view)
      actor = Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.prompts(actor, ctx.user_id),
          Cyfr.Bus.Prompt.new(actor, :confirmation, :expired, ref: confirmation)
        )

      wait_until(
        fn -> has_element?(view, ~s([data-test="question-choices"])) end,
        2_000,
        "the choices back"
      )

      assert layer_assigns(view).held == %{}
      assert Q.row(setup.ctx, ref).state == "open"
      refute_received {:answered, ^ref}
      end_views()
    end
  end
end
