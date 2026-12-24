# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaPanelLiveTest do
  # The strip, the two doors' lists and the one panel on the desktop:
  # Aqua's door lists today and the person's work, Chats' their chats and
  # People, whether the panel is open or not, and a pick from either opens
  # the panel on it; the panel opens on today's daily thread, and the doors
  # count today's unread posts and the chats' unread lines apart. A chat
  # picked is the chat; "Ask Aqua about this chat" shows today's daily
  # thread, whose send carries the chat as the one its turn reads, and
  # whose answer pastes onto the chat it was asked about, attributed.
  # Chat's own cases live here: the pair and the thread with
  # people made, the refusals said, and a seat's end.
  # The panel itself: what the assistant points at stays in the panel, a
  # halt reaches its own turn, Escape and Ctrl+J close it, it is docked on
  # the desk and stays open across a reload (the hand's sheet and
  # how long a floating line stays are the hooks', tested in
  # assets/test/aqua_panel/), closed its thread's new lines float and stay
  # unread, a canvas's `aqua` setting opens it
  # at any thread of the person's, and it tries a failed fill again. Its pane
  # is a window onto the runner: two desktops of the person see one thread,
  # a send is held while the athanor is being prepared, and a file is
  # stored for any device. Driven against the real loop and a scripted
  # model.
  use PrismWeb.ConnCase, async: false

  require Ecto.Query

  import Prima.Test.Wait

  alias Arca.ThreadStorage, as: Threads
  alias Aqua.Runner
  alias Sanctum.Tenancy.Athanors

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "aqua_panel_#{System.unique_integer([:positive])}")
    original_base_path = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      # A turn the test left finishing may still write under the path; the
      # runners are stopped after this callback, so the removal tolerates it.
      File.rm_rf(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :test_storage, original_base_path),
        else: Application.delete_env(:arca, :test_storage)
    end)

    n = System.unique_integer([:positive])
    user = test_user()
    # Named, so a pair with them reads as their name (a person with none
    # reads as "someone").
    other = test_user(%{name: "Pell #{n}"})
    # Both admitted, as their sign-ins leave them: the door's allows.
    for person <- [user, other], do: Sanctum.Test.People.admit!(person.user_id)

    mine = Sanctum.Test.People.athanor!(user.user_id)

    # The athanor is set up: a turn pins the baseline consent, and the
    # composer is held on an athanor that is still being prepared.
    {:ok, mine} = Sanctum.TestContext.mark_provisioned(mine)

    conn = log_in_user(conn, user)

    me = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}

    # The athanor filled, its soul's consent minted; the model is scripted.
    ready_athanor!(mine.id, user.user_id)
    script_model!()

    # A shared thread the two talk in, which the panel reads beside it.
    {:ok, team} =
      Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), user.user_id, "Plans #{n}")

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), user.user_id, team.id,
        user_id: other.user_id
      )

    {:ok, _} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        other.user_id,
        team.id,
        "ship friday"
      )

    {:ok, conn: conn, user: user, other: other, mine: mine, me: me, team: team}
  end

  defp route(athanor), do: Athanors.route_slug(athanor)

  # The head's buttons in the order a key and a reader meet them, which is
  # the order drawn: the menu's after the hand's switch, and on the desk,
  # which has no switch, before its pin and its ×.
  @head_order ~w(to-strip messages canvas aqua-panel-more aqua-panel-pin aqua-panel-close)
  defp head_order(panel) do
    panel
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#aqua-panel-sheet > .aqua-panel-head button")
    |> LazyHTML.attributes()
    |> Enum.map(fn attributes ->
      named = Map.new(attributes)
      named["id"] || named["phx-value-side"] || named["data-test"]
    end)
  end

  # What the hand's head holds, as it is read: its name and its buttons.
  defp head(panel) do
    html = panel |> render() |> LazyHTML.from_fragment()

    # A chat's name with the line that tells it from another of its title.
    name =
      html
      |> LazyHTML.query(
        "#aqua-panel-sheet > .aqua-panel-head .aqua-head-name, #aqua-panel-external-tells"
      )
      |> LazyHTML.text()
      |> String.trim()

    {name, head_order(panel) -- ["aqua-panel-today"]}
  end

  # Whether the panel is open: its messages before the person. In the hand
  # its head stands over the canvas too.
  defp open?(panel), do: has_element?(panel, "#aqua-panel-root[data-open]")

  # The hand back at its strip.
  defp to_strip!(panel) do
    panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()
    panel
  end

  # The thread or chat the panel says it shows, at whose change its hook
  # closes the open menu, whose acts are drawn for the one that came.
  defp subject(panel) do
    panel
    |> element("#aqua-panel-sheet")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-subject")
    |> List.first()
  end

  # The unread number each tab wears, Aqua's and then Chats', 0 where none
  # is drawn. Its words say the same while a post is unread; with all read
  # and a question waiting they say that alone.
  defp counts(panel) do
    html = panel |> render() |> LazyHTML.from_fragment()

    for id <- ["aqua-panel-button", "aqua-strip-chats"] do
      [says] = html |> LazyHTML.query("#" <> id) |> LazyHTML.attribute("aria-label")

      n =
        case html
             |> LazyHTML.query("##{id} [data-unread]")
             |> LazyHTML.attribute("data-unread") do
          [] -> 0
          [n] -> String.to_integer(n)
        end

      case Regex.run(~r/(\d+) unread/, says) do
        [_, k] -> assert String.to_integer(k) == n, says
        nil -> assert n == 0 or String.ends_with?(says, "Needs you"), says
      end

      n
    end
    |> List.to_tuple()
  end

  # The thread a pane is turned to, from its own state.
  defp thread_of(pane), do: :sys.get_state(pane.pid).socket.assigns.thread

  # A pane turns to a thread by message; look again until it has.
  defp on_thread!(pane, id, tries \\ 50) do
    case thread_of(pane) do
      %{id: ^id} ->
        pane

      _ when tries > 0 ->
        # sleep-ok: poll interval of on_thread!'s bounded wait (50 tries) for the pane to turn
        Process.sleep(20)
        on_thread!(pane, id, tries - 1)

      other ->
        flunk("the pane is on #{inspect(other && other.id)}, not #{id}")
    end
  end

  # A nested view mounts after its host renders; look again until it has.
  defp child!(parent, id, tries \\ 50) do
    render(parent)

    case find_live_child(parent, id) do
      nil when tries > 0 ->
        # sleep-ok: poll interval of child!'s bounded wait (50 tries) for the nested view to mount
        Process.sleep(20)
        child!(parent, id, tries - 1)

      nil ->
        flunk("no child #{id} under #{parent.id}")

      child ->
        child
    end
  end

  # The person's desktop, under the session `conn` carries: a reload is a
  # second mount of it.
  defp desktop!(conn, posture \\ "desk") do
    {view, _html} = mount_desktop(conn, posture)
    view
  end

  # What the page is to the person, as the panel's hook tells it.
  defp screen!(panel, posture, shown \\ true),
    do: render_hook(panel, "screen", %{"posture" => posture, "shown" => shown})

  # The panel opened on the thread on screen, as Ctrl+J opens it.
  defp open_panel(view) do
    panel = child!(view, "aqua-panel")
    html = render_hook(panel, "toggle", %{})
    {panel, html}
  end

  # The tab chosen, whose threads the strip lists.
  defp tab(panel) do
    chosen =
      panel
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(#aqua-strip-doors [aria-selected="true"]))
      |> LazyHTML.attribute("phx-value-door")

    assert [tab] = chosen
    tab
  end

  defp aqua!(panel), do: press!(panel, "#aqua-panel-button")
  defp chats!(panel), do: press!(panel, "#aqua-strip-chats")

  # New's card, of the people on this CYFR and a group of them.
  defp people!(panel), do: panel |> chats!() |> press!("#aqua-strip-start")

  defp press!(panel, control) do
    panel |> element(control) |> render_click()
    panel
  end

  # A chat's row of the strip pressed.
  defp pick_chat!(panel, thread),
    do: panel |> chats!() |> press!("#aqua-strip-thread-#{thread.id} button")

  # A row of Aqua's pressed: today's, or a workspace thread's.
  defp pick_own!(panel, :today), do: pick_own!(panel, %{id: "daily"})

  defp pick_own!(panel, thread),
    do: panel |> aqua!() |> press!("#aqua-strip-thread-#{thread.id} button")

  # The earlier days and archived threads of the tab chosen, unfolded at
  # the list's foot.
  defp earlier!(panel), do: press!(panel, "#aqua-strip-earlier")

  # The panel open on the chat `thread`, picked from the strip, with
  # Aqua asked about it.
  defp beside!(view, thread) do
    {panel, _html} = open_panel(view)
    pick_chat!(panel, thread)
    external!(panel, thread)
    panel |> element("#aqua-panel-ask-aqua") |> render_click()
    panel
  end

  # The chat the pane was told Aqua is asked about, nil for none.
  defp room_of(panel),
    do: :sys.get_state(child!(panel, "aqua-panel-pane").pid).socket.assigns.room

  # The panel turned to the External thread `thread` once the shell shows
  # it: its chat tab is mounted.
  defp external!(panel, thread) do
    wait_until(
      fn -> render(panel) && find_live_child(panel, "chat-thread-" <> thread.id) != nil end,
      5_000,
      "the panel on #{thread.id}"
    )

    panel
  end

  # The panel's pane, turned to thread `id` as a canvas's `aqua` setting
  # turns it: the desktop opens the panel there.
  defp show!(panel, id) do
    send(panel.pid, {:open, :aqua, id})
    render(panel)
    on_thread!(child!(panel, "aqua-panel-pane"), id)
  end

  # Today's daily thread, which the panel makes and opens on.
  defp today!(me) do
    {:ok, today} = Aqua.Day.current(me)
    today
  end

  # Today's daily thread, once a send's turn in it has ended.
  defp settled_today!(me) do
    today = today!(me)

    wait_until(
      fn ->
        Threads.latest_messages(Sanctum.Context.actor(me), today.id, 1) != [] and
          match?({:ok, []}, Aqua.Tape.open_turns(me, today.id))
      end,
      60_000
    )

    today
  end

  # The panel's header names today's thread Aqua and an earlier day's by its
  # day in words, its one name, as its row's title holds it, and nowhere by
  # its ISO date.
  defp named!(panel, thread, name \\ "Aqua") do
    assert thread.title == Calendar.strftime(thread.day, "%a %-d %b %Y")
    assert has_element?(panel, "#aqua-panel-day-name", ~r/^\s*#{name}\s*$/)

    refute panel |> element("#aqua-panel-sheet > header") |> render() =~
             Date.to_iso8601(thread.day)
  end

  test "Aqua asked about a chat is today's daily thread, the pane told the chat only then; a send carries the chat, the turn is told so and reads nothing of it unasked, and its read of the person's DM is refused by the chat's name",
       %{conn: conn, me: me, team: team, user: user, other: other} do
    {:ok, dm} = Sanctum.SharedThreads.pair(instance(), user.user_id, other.user_id)

    {:ok, _} =
      Sanctum.SharedThreads.post(instance(), other.user_id, dm.id, "keep the budget to yourself")

    view = desktop!(conn)
    {panel, _html} = open_panel(view)
    pick_chat!(panel, team)
    external!(panel, team)

    # The chat itself shows: Aqua is asked about no chat.
    assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
    assert room_of(panel) == nil
    refute has_element?(child!(panel, "aqua-panel-pane"), ~s(p[id$="-read-room"]))

    panel |> element("#aqua-panel-ask-aqua") |> render_click()

    assert has_element?(
             panel,
             ~s(#aqua-panel-sheet[aria-label="Your Aqua"][data-to="aqua"] header),
             "Aqua"
           )

    assert has_element?(panel, "#aqua-panel-about", "About #{team.title}")
    assert %{"shared_thread_id" => team_id} = room_of(panel)
    assert team_id == team.id

    pane = child!(panel, "aqua-panel-pane")
    today = today!(me)
    assert thread_of(pane).id == today.id
    refute has_element?(pane, ~s(input[type="checkbox"]))

    assert has_element?(
             pane,
             ~s(p[id$="-read-room"]),
             "Aqua reads that chat when your question needs it."
           )

    Cyfr.Test.ScriptedWorker.script([
      model_call("c1", "threads", %{"action" => "read", "thread" => dm.id}),
      model_reply("I read only this chat.")
    ])

    pane |> form("form", %{"message" => "what did they last say?"}) |> render_submit()

    # In today's thread, and only there. The turn is told the chat it was
    # asked beside, and nothing of the chat is read into its request.
    you_thread = settled_today!(me)
    [asked, after_read] = model_requests()
    text = request_text(asked)

    assert text =~ "this question was asked beside the shared thread #{team.id};"

    assert text =~ "what did they last say?"
    refute text =~ "ship friday"
    refute text =~ "Read from a shared thread"

    # The DM is refused by the chat's id, and nothing of it reached the model.
    read = request_text(after_read)

    assert read =~
             "This question was asked beside the shared thread #{team.id}; Aqua reads only that chat for it."

    refute read =~ "keep the budget to yourself"

    assert Enum.any?(
             Threads.latest_messages(Sanctum.Context.actor(me), you_thread.id, 10),
             &(&1.content == "what did they last say?")
           )

    {:ok, said} = Sanctum.SharedThreads.messages(instance(), user.user_id, team.id)
    refute Enum.any?(said, &(&1.content == "what did they last say?"))

    # The pane stays on today's thread.
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a page opened in the middle of an answer draws all of it that is written, and is sent the rest",
       %{conn: conn, me: me} do
    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")

    Cyfr.Test.ScriptedWorker.script([
      {:emit, for(text <- ["Half ", "a "], do: %{"type" => "text.delta", "text" => text})},
      {:probe, self()},
      {:emit, [%{"type" => "text.delta", "text" => "thought"}]},
      {:probe, self()},
      model_reply("Half a thought")
    ])

    pane |> form("form", %{"message" => "think"}) |> render_submit()
    assert_receive {:scripted_probe, worker, _}, 30_000

    half = ~s([id*="-streaming-"][data-raw-content="Half a "][data-size="7"])

    # The runner has heard what the pane that was open has, or hears it soon.
    wait_until(fn ->
      state = Aqua.thread_state(instance(), today!(me).id, me.athanor_id)
      match?([%{text: "Half a "}], Aqua.stream_texts(state.partials))
    end)

    # The person's panel is open wherever they open the page again.
    joined = desktop!(conn) |> child!("aqua-panel") |> child!("aqua-panel-pane")
    assert has_element?(joined, half)

    send(worker, :continue)
    assert_receive {:scripted_probe, worker, _}, 30_000
    assert_push_event(joined, "aqua:written", %{at: 7, size: 14, text: "thought"}, 5_000)
    assert has_element?(joined, half)

    send(worker, :continue)
    settled_today!(me)
    wait_until(fn -> has_element?(joined, ~s([data-raw-content="Half a thought"])) end)
    refute has_element?(joined, ~s([id*="-streaming-"]))

    Cyfr.Test.Sandbox.end_views()
  end

  test "asked what is unread in a shared thread, a turn reads it with threads and answers, and the person's read mark stays",
       %{conn: conn, me: me, team: team, user: user, other: other} do
    {:ok, _} =
      Sanctum.SharedThreads.post(Arca.Test.SuiteBoot.instance(), user.user_id, team.id, "noted")

    {:ok, _} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        other.user_id,
        team.id,
        "and bring the deck"
      )

    them = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), other.user_id)
    mine = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), user.user_id)

    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")

    Cyfr.Test.ScriptedWorker.script([
      model_call("c1", "threads", %{"action" => "list"}),
      model_call("c2", "threads", %{"action" => "read", "thread" => team.id}),
      model_reply("#{them} asks you to ship Friday and bring the deck.")
    ])

    pane |> form("form", %{"message" => "what is unread in #{team.title}?"}) |> render_submit()
    you_thread = settled_today!(me)

    # The list names the thread with its two unread messages; the read
    # marks those two lines and not the person's own.
    [_asked, listed, read] = model_requests()
    assert request_text(listed) =~ team.id
    assert request_text(listed) =~ ~s("unread": 2)

    read = request_text(read)
    assert read =~ "(unread) #{them}: ship friday"
    assert read =~ "#{mine}: noted"
    refute read =~ "(unread) #{mine}: noted"
    assert read =~ "(unread) #{them}: and bring the deck"

    assert Enum.any?(
             Threads.latest_messages(Sanctum.Context.actor(me), you_thread.id, 10),
             &(&1.content == "#{them} asks you to ship Friday and bring the deck.")
           )

    # Reading for the person is not the person reading: both stay unread.
    {:ok, listed} = Sanctum.SharedThreads.listed(Arca.Test.SuiteBoot.instance(), user.user_id)
    assert %{unread: 2} = Enum.find(listed, &(&1.id == team.id))

    # What the read answered is kept as every tool result is: a row of the
    # person's own thread, read under their athanor's actor. Under the other
    # person's own athanor it is missing.
    kept =
      Enum.find(
        Threads.latest_messages(Sanctum.Context.actor(me), you_thread.id, 20),
        &(&1.kind == "tool_result" and &1.content =~ "and bring the deck")
      )

    assert kept, "the read's result is a row of the person's thread"
    assert {:ok, %{id: kept_id}} = Threads.get_message(Sanctum.Context.actor(me), kept.id)
    assert kept_id == kept.id

    their_athanor = Sanctum.Test.People.athanor!(other.user_id)

    them_ctx = %{
      Sanctum.TestContext.local()
      | user_id: other.user_id,
        athanor_id: their_athanor.id
    }

    assert {:error, :not_found} = Threads.get_message(Sanctum.Context.actor(them_ctx), kept.id)

    # A later turn in another thread of the person's reads none of it.
    {:ok, elsewhere} = Arca.Test.Days.thread(Sanctum.Context.actor(me))
    Cyfr.Test.ScriptedWorker.script([model_reply("Nothing here yet.")])
    prism = %{Sanctum.TestContext.local(:prism) | user_id: me.user_id, athanor_id: me.athanor_id}

    assert {:ok, _sent} =
             Aqua.Runner.send_message(prism, elsewhere.id, "@aqua what did I ask?", :no_chat, [])

    wait_until(
      fn ->
        length(model_requests()) == 4 and
          match?({:ok, []}, Aqua.Tape.open_turns(me, elsewhere.id))
      end,
      60_000,
      "the turn in the other thread"
    )

    later = request_text(List.last(model_requests()))
    assert later =~ "what did I ask?"
    refute later =~ "bring the deck"
    refute later =~ "ship friday"

    Cyfr.Test.Sandbox.end_views()
  end

  test "taken out of the chat Aqua is asked about, the next send is asked beside no chat",
       %{conn: conn, me: me, team: team, user: user, other: other} do
    view = desktop!(conn)
    panel = beside!(view, team)
    pane = child!(panel, "aqua-panel-pane")
    assert has_element?(pane, ~s(p[id$="-read-room"]))

    :ok =
      Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

    wait_until(
      fn -> render(panel) =~ "You are no longer in that thread." end,
      5_000,
      "the thread the person was taken out of said"
    )

    wait_until(
      fn -> not has_element?(pane, ~s(p[id$="-read-room"])) end,
      5_000,
      "the pane beside no chat"
    )

    Cyfr.Test.ScriptedWorker.script([model_reply("Hello.")])
    pane |> form("form", %{"message" => "hello"}) |> render_submit()

    settled_today!(me)
    [request] = model_requests()
    text = request_text(request)
    assert text =~ "hello"
    refute text =~ "ship friday"
    refute text =~ "asked beside"

    Cyfr.Test.Sandbox.end_views()
  end

  test "each chat Aqua is asked about is the chat the next send is asked beside, and none once Today is picked",
       %{conn: conn, me: me, team: team, user: user} do
    {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Second thread")

    {:ok, _} =
      Sanctum.SharedThreads.post(instance(), user.user_id, second.id, "the second thread's words")

    view = desktop!(conn)
    panel = beside!(view, team)
    pane = child!(panel, "aqua-panel-pane")

    pick_chat!(panel, second)
    external!(panel, second)
    panel |> element("#aqua-panel-ask-aqua") |> render_click()

    Cyfr.Test.ScriptedWorker.script([model_reply("Hello.")])
    pane |> form("form", %{"message" => "hello"}) |> render_submit()
    settled_today!(me)

    [request] = model_requests()
    text = request_text(request)
    assert text =~ "asked beside the shared thread #{second.id};"
    refute text =~ team.id
    refute text =~ "the second thread's words"

    pick_own!(panel, :today)
    wait_until(fn -> not has_element?(pane, ~s(p[id$="-read-room"])) end, 5_000, "no chat beside")
    refute find_live_child(panel, "chat-thread-" <> second.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a press of Paste on an answer shows all its words and the chat and posts nothing; the yes pastes it onto the External thread, attributed, and its chat shows it",
       %{conn: conn, user: user, me: me, team: team} do
    view = desktop!(conn)
    panel = beside!(view, team)
    pane = child!(panel, "aqua-panel-pane")
    answered = String.duplicate("They mean Friday. ", 20) <> "That is the last word."
    Cyfr.Test.ScriptedWorker.script([model_reply(answered)])
    pane |> form("form", %{"message" => "what do they mean?"}) |> render_submit()

    you_thread = settled_today!(me)

    answer =
      Enum.find(
        Threads.latest_messages(Sanctum.Context.actor(me), you_thread.id, 10),
        &(&1.content == answered)
      )

    assert answer.author == Arca.Schemas.Message.agent_author()

    on_thread!(pane, you_thread.id)
    assert render(pane) =~ "They mean Friday."

    said = fn ->
      {:ok, said} =
        Sanctum.SharedThreads.messages(Arca.Test.SuiteBoot.instance(), user.user_id, team.id)

      Enum.find(said, &(&1.content == answered))
    end

    pane
    |> element(~s(button[phx-click="ask_paste"][phx-value-id="#{answer.id}"]))
    |> render_click()

    render(panel)

    assert %{title: title, sentence: nil, label: "Paste"} =
             ask_card(panel, "system-layer-panel")

    assert lines_of(panel, "#system-layer-panel-lines") == ["Aqua", answered]

    assert title =~ team.title
    assert said.() == nil

    answer_ask(panel, "system-layer-panel")
    assert render(pane) =~ "Pasted onto #{team.title}"
    copy = said.()
    assert copy.author == user.user_id

    {:ok, stored} =
      Arca.SharedMessages.get(
        Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
        team.id,
        user.user_id,
        copy.id
      )

    assert stored.payload["shared_agent"] == true

    # The chat, kept under Aqua, heard of it.
    shared_pane = child!(panel, "chat-thread-" <> team.id)

    wait_until(
      fn -> render(shared_pane) =~ "They mean Friday." end,
      5_000,
      "the pasted answer in the chat's pane"
    )

    Cyfr.Test.Sandbox.end_views()
  end

  test "the paste's card names a line's file by its name and size, apart from words that name one",
       %{conn: conn, user: user, me: me, team: team} do
    today = today!(me)
    name = Sanctum.Tenancy.Users.public_name(instance(), user.user_id)
    with_file = Prima.UUID7.generate_id("msg")

    {:ok, refs} =
      Aqua.Attachments.store(me, today.id, with_file, [
        %{"filename" => "agenda.txt", "media_type" => "text/plain", "bytes" => "hello"}
      ])

    mine = %{author: user.user_id, sent_by: "person", kind: "text"}
    actor = Sanctum.Context.actor(me)

    {:ok, worded} =
      Threads.append(actor, today.id, Map.put(mine, :content, "see agenda.txt"))

    {:ok, _} =
      Threads.append(
        actor,
        today.id,
        Map.merge(mine, %{id: with_file, content: "see", payload: %{"attachments" => refs}})
      )

    panel = beside!(desktop!(conn), team)
    pane = child!(panel, "aqua-panel-pane")
    on_thread!(pane, today.id)

    asked = fn id ->
      pane
      |> element(~s(button[phx-click*="ask_paste"][phx-value-id="#{id}"]))
      |> render_click()

      render(panel)
      lines = lines_of(panel, "#system-layer-panel-lines")
      panel |> element(~s(#system-layer-panel [data-test="prompt-dismiss"])) |> render_click()
      lines
    end

    assert asked.(worded.id) == [name, "see agenda.txt"]
    assert asked.(with_file) == [name, "see", "agenda.txt (5 B)"]

    Cyfr.Test.Sandbox.end_views()
  end

  test "with no shared thread open beside it the panel reads nothing and sends plainly",
       %{conn: conn, mine: mine, me: me} do
    {panel, _html} = open_panel(desktop!(conn))
    assert has_element?(panel, ~s(#aqua-panel-sheet[aria-label="Your Aqua"] header), "Aqua")

    pane = child!(panel, "aqua-panel-pane")
    refute render(pane) =~ "with each message"
    Cyfr.Test.ScriptedWorker.script([model_reply("hello you")])
    pane |> form("form", %{"message" => "hello me"}) |> render_submit()

    you_thread = settled_today!(me)
    assert you_thread.athanor_id == mine.id
    [request] = model_requests()
    refute request_text(request) =~ "Read from a shared thread"

    Cyfr.Test.Sandbox.end_views()
  end

  # Today pressed over a job's open menu redrew its Archive for today's.
  test "the panel names the thread its menu is for, and another at every turn to another: a job, today, a chat and Aqua asked about it",
       %{conn: conn, me: me, team: team} do
    today = today!(me)
    work = workspace!(me, "Moon chart")
    {panel, _html} = open_panel(desktop!(conn))
    pane = show!(panel, work.id)
    archive = &~s(#aqua-panel-pane-archive[phx-value-thread="#{&1}"])
    assert has_element?(pane, archive.(work.id))
    assert subject(panel) == work.id

    panel |> element("#aqua-panel-today") |> render_click()
    on_thread!(pane, today.id)
    assert has_element?(pane, archive.(today.id))
    assert subject(panel) == today.id

    pick_chat!(panel, team)
    external!(panel, team)
    assert subject(panel) == team.id
    panel |> element("#aqua-panel-ask-aqua") |> render_click()
    assert subject(panel) == today.id

    Cyfr.Test.Sandbox.end_views()
  end

  test "a strip on screen says a turn a restart left is at work again as it is taken over, with nothing else told",
       %{conn: conn, me: me} do
    work = workspace!(me, "Travel")
    turn = at_work!(me, work)

    # Started by an opening that is gone.
    Arca.Schemas.Turn
    |> Arca.Repo.get!(turn.id)
    |> Ecto.Changeset.change(runner_id: Prima.UUID7.generate_id("act"))
    |> Arca.Repo.update!()

    panel = child!(settled_desktop!(conn), "aqua-panel")
    assert says(panel, work.id) == "Travel"

    actor = Sanctum.Context.actor(me)
    {:ok, turn} = Arca.TurnStorage.get(actor, turn.id)
    assert {:ok, _taken} = Aqua.Tape.bump_recovery(%{me | origin: :interactive}, turn)
    wait_until(fn -> says(panel, work.id) == "Travel, 1 working" end)

    Cyfr.Test.Sandbox.end_views()
  end

  test "the thread's menu carries the model override, the soul or crew member and the counts, and a model chosen there is the one the next send asks",
       %{conn: conn, mine: mine, me: me} do
    :ok =
      PrismWeb.ModelCatalog.remember(Cyfr.Test.Instances.a(), mine.id, %{
        "models" => %{"kept" => ["kept-model-1"]}
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(Cyfr.Test.Instances.a(), mine.id) end)

    {panel, _html} = open_panel(desktop!(conn))
    # The header's toggle opens the pane's menu, an element of the panel
    # that the hook shows; it is drawn hidden.
    assert has_element?(
             panel,
             ~s(#aqua-panel-more[data-aqua-menu-toggle][aria-controls="aqua-panel-pane-menu"][aria-expanded="false"])
           )

    assert has_element?(
             panel,
             ~s(#aqua-panel-more[aria-label="This thread's menu"][title="This thread's menu"])
           )

    pane = child!(panel, "aqua-panel-pane")
    menu = ~s(#aqua-panel-pane-menu[hidden])

    wait_until(
      fn ->
        has_element?(
          pane,
          ~s(#{menu} select[name="model"][data-menu-choice] option[value="kept-model-1"])
        )
      end,
      5_000,
      "the catalogue in the panel's menu"
    )

    # Whose a thread is, a crew member's own alone says.
    refute has_element?(pane, menu, "Aqua or crew member")
    assert has_element?(pane, menu, "0 in · 0 out")

    pane
    |> form(~s(#{menu} form[phx-change="select_model"]), %{"model" => "kept-model-1"})
    |> render_change()

    assert has_element?(pane, ~s(#{menu} option[value="kept-model-1"][selected]))

    Cyfr.Test.ScriptedWorker.script([model_reply("hello you")])
    pane |> form("#aqua-panel-pane-composer", %{"message" => "hello me"}) |> render_submit()

    _you_thread = settled_today!(me)
    [request] = model_requests()
    assert request["model"] == "kept-model-1"

    Cyfr.Test.Sandbox.end_views()
  end

  # The panel's pane on today's thread, with the turn a send started
  # under way.
  defp panel_thread(panel, me, text) do
    pane = child!(panel, "aqua-panel-pane")
    pane |> form("form", %{"message" => text}) |> render_submit()
    today = today!(me)
    {on_thread!(child!(panel, "aqua-panel-pane"), today.id), today}
  end

  defp intents(pane, thread, user, intents) do
    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :intents,
      data: %{intents: intents, user_id: user.user_id}
    })

    render(pane)
  end

  test "a navigate from the panel never moves the page: it is a link, nothing is pushed, and the panel keeps its thread",
       %{conn: conn, user: user, mine: mine, me: me, team: team} do
    view = desktop!(conn)
    panel = beside!(view, team)
    Cyfr.Test.ScriptedWorker.script([model_reply("ok")])
    {pane, you_thread} = panel_thread(panel, me, "where are my activities?")

    html = intents(pane, you_thread, user, [%{kind: "navigate", to: "/activities?id=req_abc"}])
    refute_push_event(pane, "aqua:intents", %{intents: _})
    # A page by its own name (E8), its link to the address asked.
    assert has_element?(pane, ~s([data-opens="Activities"]), "Open Activities")
    assert html =~ PrismWeb.Focus.path(route(mine), "/activities?id=req_abc")

    # The panel is on the thread it was on, Aqua asked about the chat, and
    # its chat is where it was.
    on_thread!(child!(panel, "aqua-panel-pane"), you_thread.id)
    assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
    assert find_live_child(panel, "chat-thread-" <> team.id)

    # Dismissed, it is gone, its address with it.
    pane |> element(~s(button[phx-click="dismiss_link"])) |> render_click()
    refute has_element?(pane, "[data-opens]")

    refute has_element?(
             pane,
             ~s(a[href="#{PrismWeb.Focus.path(route(mine), "/activities?id=req_abc")}"])
           )

    # E8: a page Settings names is offered by its name, with the name of
    # what a new form there is filled with, never as its address.
    form = "/schedules?new=&name=nine+o%27clock+check&cron_expression=0+1+*+*+*"
    html = intents(pane, you_thread, user, [%{kind: "navigate", to: form}])
    refute html =~ "Aqua points to"

    assert has_element?(
             pane,
             "[data-opens]",
             "Open Schedules with “nine o'clock check” filled in"
           )

    # A filling is said only where the page does it, as the page reads the
    # address: never on a page that fills nothing, nor for a name its form
    # reads as absent.
    for to <- ["/settings?new=&name=Example", "/schedules?new=&name=Example&name%5Bx%5D=Other"] do
      intents(pane, you_thread, user, [%{kind: "navigate", to: to}])
    end

    assert has_element?(pane, ~s([data-opens="Settings"]))
    assert has_element?(pane, ~s([data-opens="Schedules"]))
    refute render(pane) =~ "“Example” filled in"

    # The turn the send started has ended, so no model call of it is
    # still being dispatched when the test does.
    settled_today!(me)
    Cyfr.Test.Sandbox.end_views()
  end

  # A workspace thread the person opened from a post of today's thread;
  # the crew's delivery consumer is off in the suite, so it starts no turn.
  defp workspace!(me, title) do
    me = %{me | origin: :interactive}
    today = today!(me)

    {:ok, %{message: asked}} =
      Arca.TurnStorage.accept_message(Sanctum.Context.actor(me), today.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "please #{title}"}
      })

    {:ok, %{workspace: id}} =
      Aqua.Providers.Workspace.handle("workspace", me, %{
        "action" => "open",
        "thread" => today.id,
        "refs" => [asked.id],
        "title" => title,
        "ask" => title
      })

    {:ok, workspace} = Threads.get(Sanctum.Context.actor(me), id)
    workspace
  end

  # Its work done: its report, the job's closing word, then a post of
  # Aqua's after it, neither seen by the person, and the turn ended. A
  # finished job unread holds those two new rows.
  defp finished!(me, workspace) do
    me = %{me | origin: :interactive}
    actor = Sanctum.Context.actor(me)

    [opening | _] =
      Enum.filter(Threads.messages(actor, workspace.id), &(&1.kind == "opening"))

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: me.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    # Running, as the loop runs a turn that reports.
    {:ok, turn} =
      Aqua.Tape.start_turn(me, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(me.athanor_id),
        recovery_limit: 3
      })

    {:ok, _} = Aqua.Tape.report_workspace(me, turn, "done", %{summary: "Done."})

    {:ok, post} =
      Aqua.Tape.post(me, turn, %{
        id: Prima.UUID7.generate_id("msg"),
        content: "Done here",
        payload: %{"post" => true}
      })

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
    post
  end

  # A state the store's rule wrote, as S5's writers do.
  # The workspace thread's opening turn asks the person with a card, and
  # ends: the thread waits on them.
  defp asks!(me, workspace) do
    me = %{me | origin: :interactive}
    actor = Sanctum.Context.actor(me)

    [opening | _] =
      Enum.filter(Threads.messages(actor, workspace.id), &(&1.kind == "opening"))

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: me.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    {:ok, [_]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [%{"title" => "Which account?", "asks" => "words"}]
      })

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
  end

  # The desktop once it has read the person's threads, so a thread named
  # to it is looked up.
  defp settled_desktop!(conn, posture \\ "desk") do
    desktop = desktop!(conn, posture)

    wait_until(
      fn -> render(desktop) && :sys.get_state(desktop.pid).socket.assigns.arrangement != nil end,
      5_000,
      "the desktop to read the person's threads"
    )

    desktop
  end

  # The turn a workspace thread's opening opens, accepted and never run
  # here.
  defp work_turn!(me, workspace) do
    actor = Sanctum.Context.actor(me)

    [opening | _] =
      Enum.filter(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: me.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    turn
  end

  # That turn running, as its loop starts it.
  defp at_work!(me, workspace), do: started!(me, work_turn!(me, workspace))

  defp started!(me, turn) do
    {:ok, turn} =
      Aqua.Tape.start_turn(%{me | origin: :interactive}, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(me.athanor_id),
        recovery_limit: 3
      })

    turn
  end

  # Steps of `turn` as its loop leaves them, done; their ids in order.
  defp steps!(me, turn, specs) do
    rows =
      for {spec, seq} <- Enum.with_index(specs, 1) do
        Map.merge(
          %{
            id: Prima.UUID7.generate_id("stp"),
            athanor_id: me.athanor_id,
            turn_id: turn.id,
            seq: seq,
            kind: "tool",
            purpose: "chat",
            dispatch_state: "dispatched",
            generation: 0,
            started_at: DateTime.utc_now(),
            tool: nil,
            action: nil,
            outcome: "ok"
          },
          spec
        )
      end

    {_, _} = Arca.Repo.insert_all(Arca.Schemas.TurnStep, rows)
    Enum.map(rows, & &1.id)
  end

  # A workspace thread's address, which names its canvas.
  defp address(mine, workspace),
    do: PrismWeb.DesktopLive.thread_path(route(mine), workspace.id)

  # The thread the desktop shows.
  defp screen(desktop),
    do: Prism.Frames.visible_canvas(:sys.get_state(desktop.pid).socket.assigns.frames)

  # What a screen reader hears of a row of the strip.
  defp says(panel, id) do
    [words] =
      panel
      |> element("#aqua-strip-thread-#{id} button")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("aria-label")

    words
  end

  # And of today's row, before its numbers: its date, whatever its thread
  # holds.
  defp today(me), do: "Today, " <> Threads.day_title(Aqua.today(me))

  # A thread's last activity `minutes` before now, as a post then would
  # have left it.
  defp active_at!(thread, minutes) do
    at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [last_message_at: at]
      )
  end

  # The ids of the rows `selector` matches in `view`, in the order drawn.
  defp drawn(view, selector, prefix) do
    view
    |> element(selector)
    |> render()
    |> then(&Regex.scan(~r/id="#{prefix}([^"]+)"/, &1, capture: :all_but_first))
    |> List.flatten()
  end

  # The threads the strip lists, in the order drawn, and the workspace ones
  # among Aqua's.
  defp strip(panel),
    do: drawn(panel, "#aqua-strip-threads", "aqua-strip-thread-")

  defp works(panel), do: strip(panel) -- ["daily"]

  # The rows marked as the thread on screen.
  defp marked(panel) do
    for id <- strip(panel),
        has_element?(panel, "#aqua-strip-thread-#{id} button[aria-current=true]"),
        do: id
  end

  test "a workspace thread not archived stays listed however many newer threads of another kind there are",
       %{conn: conn, me: me} do
    finished = workspace!(me, "Older work")
    _post = finished!(me, finished)
    active_at!(finished, 10_000)

    # 200 daily threads, each newer than the workspace thread.
    now = DateTime.utc_now()

    days =
      for n <- 1..200 do
        at = DateTime.add(now, -n * 60, :second)

        %{
          id: Prima.UUID7.generate_id("thread"),
          athanor_id: me.athanor_id,
          kind: "daily",
          day: Date.add(Date.utc_today(), -n),
          title: Calendar.strftime(Date.add(Date.utc_today(), -n), "%a %-d %b %Y"),
          created_by: me.user_id,
          last_message_at: at,
          inserted_at: at,
          updated_at: at
        }
      end

    {200, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, days)

    # The list is drawn with the panel closed.
    panel = child!(desktop!(conn), "aqua-panel")
    refute has_element?(panel, "#aqua-panel-sheet")

    assert works(panel) == [finished.id]
    Cyfr.Test.Sandbox.end_views()
  end

  test "the strip lists every workspace thread not archived, the latest activity first, whatever its state or what is read, each with its two numbers; a press shows its canvas with the panel on it",
       %{conn: conn, mine: mine, me: me} do
    going = workspace!(me, "Going")
    _turn = at_work!(me, going)
    # Open, with nothing running in it: Aqua has only not closed the job.
    idle = workspace!(me, "Idle")
    waiting = workspace!(me, "Waiting")
    asks!(me, waiting)
    unread = workspace!(me, "Finished unread")
    _post = finished!(me, unread)
    read = workspace!(me, "Finished read")
    seen = finished!(me, read)
    :ok = Aqua.mark_read(me, read.id, seen.seq)
    shelved = workspace!(me, "Shelved")
    _post = finished!(me, shelved)
    {:ok, _} = Threads.archive(Sanctum.Context.actor(me), shelved.id)

    for {thread, minutes} <- [
          {read, 1},
          {going, 2},
          {waiting, 3},
          {unread, 4},
          {idle, 5},
          {shelved, 0}
        ],
        do: active_at!(thread, minutes)

    desktop = desktop!(conn)
    {panel, _html} = open_panel(desktop)

    assert works(panel) ==
             Enum.map([read, going, waiting, unread, idle], & &1.id)

    # A row's numbers, what is at work before what is unread, and no word
    # of its state but that it waits on the person.
    assert says(panel, going.id) == "Going, 1 working"
    assert says(panel, idle.id) == "Idle"
    assert says(panel, waiting.id) == "Waiting, Needs you"
    # A finished job unread holds its report and the post after it.
    assert says(panel, unread.id) == "Finished unread, 2 unread"
    assert says(panel, read.id) == "Finished read"
    refute has_element?(panel, "#aqua-strip-thread-#{shelved.id}")

    # The waiting-on-crew list is gone.
    refute has_element?(panel, "#aqua-panel-pending")

    # Read on another device, the finished one stays, nothing new in it.
    [last | _] = Enum.reverse(Threads.messages(Sanctum.Context.actor(me), unread.id))
    :ok = Aqua.mark_read(me, unread.id, last.seq)

    wait_until(fn -> says(panel, unread.id) == "Finished unread" end)

    # A press shows its canvas, the page's address naming it, and the
    # panel turns to it.
    pick_own!(panel, waiting)
    assert_push_event(desktop, "navigate", %{to: to, replace: true})
    assert to == address(mine, waiting)
    assert screen(desktop) == waiting.id
    on_thread!(child!(panel, "aqua-panel-pane"), waiting.id)
    assert has_element?(panel, "#aqua-panel-sheet")

    Cyfr.Test.Sandbox.end_views()
  end

  # A card of Aqua's on today's daily thread that waits on the person, put
  # by a turn that then ends: its id.
  defp daily_asks!(me, title), do: asks!(me, today!(me), title)

  # A card of `thread` that waits on the person, put by a turn since ended.
  defp asks!(me, thread, title) do
    actor = Sanctum.Context.actor(me)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    {:ok, [%{id: id}]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [%{"title" => title, "asks" => "words"}]
      })

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
    id
  end

  # The daily thread's canvas, or `thread`'s own, dismisses the card `id`.
  defp canvas_dismiss!(me, id), do: canvas_dismiss!(me, today!(me).id, "daily", id)

  defp canvas_dismiss!(me, thread_id, frame, id) do
    {:ok, _} =
      Arca.Cards.send(Sanctum.Context.actor(me), thread_id, %{
        frame: frame,
        canvas: "t:local.canvas:0.11.0",
        acts: [%{"card" => id, "act" => "dismiss"}],
        person_id: me.user_id,
        origin: :interactive,
        frame_credential: Arca.Test.Cards.frame!(Sanctum.Context.actor(me), frame, me.user_id).id
      })
  end

  test "a daily card that waits reads Needs you in the band under the head, and on the strip's Today alone while " <>
         "another thread is shown; read as the panel opens, set and cleared as cards move",
       %{conn: conn, me: me} do
    first = daily_asks!(me, "Call Ana?")
    work = workspace!(me, "Trip")
    {panel, _html} = open_panel(settled_desktop!(conn))

    # The band is there for a reader to hear before it says anything, first
    # after the head, which holds its controls alone.
    band = ~s(#aqua-panel-sheet > .aqua-panel-head + #aqua-panel-band[role="status"])
    assert has_element?(panel, band <> " > #aqua-panel-waits:only-child", "Needs you")
    assert head_order(panel) == @head_order

    canvas_dismiss!(me, first)
    wait_until(fn -> not has_element?(panel, "#aqua-panel-waits") end)
    assert has_element?(panel, band)
    refute has_element?(panel, band <> " > *")

    second = daily_asks!(me, "Book the hotel?")
    wait_until(fn -> has_element?(panel, "#aqua-panel-waits", "Needs you") end)

    # On a workspace thread it is the strip's Today that says so, and the
    # head's button to it is its name alone.
    pick_own!(panel, work)
    on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    refute has_element?(panel, "#aqua-panel-waits")
    assert says(panel, "daily") =~ "Needs you"
    assert has_element?(panel, "#aqua-panel-today", ~r/^\s*Today\s*$/)

    canvas_dismiss!(me, second)
    wait_until(fn -> not (says(panel, "daily") =~ "Needs you") end)
    assert has_element?(panel, "#aqua-panel-today", ~r/^\s*Today\s*$/)
    Cyfr.Test.Sandbox.end_views()
  end

  test "a crew member's program asking its person in today's room reads Needs you at once, " <>
         "with no post of the room's, and stops as the question ends",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    today = today!(me)
    {panel, _html} = open_panel(settled_desktop!(conn))
    refute has_element?(panel, "#aqua-panel-waits")

    member = Cyfr.Test.SeedBundle.seat_member()
    {_request, turn} = Arca.Test.Room.ask!(actor, today, member)
    turn = Arca.Test.Room.start!(actor, turn)
    scope = %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}}

    position =
      {:session,
       %{
         generation: 0,
         row_id: "prg_q",
         epoch: 1,
         boot: "boot-1",
         seq: 1,
         hello: true,
         silence_ms: 60_000
       }}

    asked = %{
      question: "q1",
      kind: "choice",
      text: "Which one?",
      decline: false,
      options: [%{"id" => "a", "label" => "A", "is" => "other"}],
      gen: 0,
      boot: "boot-1",
      work: turn.id,
      program: "Claude Code",
      wait_ms: 60_000
    }

    {:ok, _} =
      Aqua.Tape.commit_events(me, scope, %{events: [{:question, asked}], position: position})

    wait_until(fn -> has_element?(panel, "#aqua-panel-waits", "Needs you") end)
    assert says(panel, "daily") =~ "Needs you"

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
    wait_until(fn -> not has_element?(panel, "#aqua-panel-waits") end)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a permission card of a job, its own or a crew member's, reads Needs you on the job's row " <>
         "at once, and one of today's on Today's; each stops as it is answered",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    work = workspace!(me, "Trip")
    today = today!(me)
    member = Cyfr.Test.SeedBundle.seat_member()
    {panel, _html} = open_panel(settled_desktop!(conn))
    pick_own!(panel, work)
    on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    # Begun once the thread is open: its runner, starting, ends a turn no
    # loop runs.
    own = at_work!(me, work)
    [crews, todays] = for room <- [work, today], do: crew_turn!(actor, room, member)

    for {turn, row} <- [{own, work.id}, {crews, work.id}, {todays, "daily"}],
        card <- [&Arca.Test.Room.card_of_step!/2, &Arca.Test.Room.card_of_run!/2] do
      refute says(panel, row) =~ "Needs you"
      asked = card.(actor, turn)
      wait_until(fn -> says(panel, row) =~ "Needs you" end)
      assert has_element?(panel, "#aqua-panel-waits") == (row == work.id)

      Arca.Test.Room.allowed!(actor, asked)
      wait_until(fn -> not (says(panel, row) =~ "Needs you") end)
      refute has_element?(panel, "#aqua-panel-waits")
    end

    Cyfr.Test.Sandbox.end_views()
  end

  test "a permission card an earlier day still waits on reads Needs you on that day's row and " <>
         "its chip, and never on today's",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    today = today!(me)
    {:ok, old} = Threads.daily(actor, Date.add(today.day, -1))
    {panel, _html} = open_panel(settled_desktop!(conn))
    show!(panel, old.id)
    on_thread!(child!(panel, "aqua-panel-pane"), old.id)
    turn = Arca.Test.Room.start!(actor, Arca.Test.Room.person_turn!(actor, old))

    card = Arca.Test.Room.card_of_step!(actor, turn)
    wait_until(fn -> has_element?(panel, "#aqua-panel-waits", "Needs you") end)
    assert says(panel, old.id) =~ "Needs you"
    refute says(panel, "daily") =~ "Needs you"

    # Today's own thread before them, whose chip borrows nothing.
    pick_own!(panel, :today)
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)
    refute has_element?(panel, "#aqua-panel-waits")

    show!(panel, old.id)
    wait_until(fn -> has_element?(panel, "#aqua-panel-waits", "Needs you") end)
    Arca.Test.Room.allowed!(actor, card)
    wait_until(fn -> not has_element?(panel, "#aqua-panel-waits") end)
    refute says(panel, old.id) =~ "Needs you"
    Cyfr.Test.Sandbox.end_views()
  end

  test "a permission card stops reading Needs you on an open page as its turn is paused, a " <>
         "job's and today's, whether or not its deadline has come",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    work = workspace!(me, "Trip")
    panel = child!(settled_desktop!(conn), "aqua-panel")

    for {thread, row} <- [{work, work.id}, {today!(me), "daily"}] do
      turn = Arca.Test.Room.start!(actor, Arca.Test.Room.person_turn!(actor, thread))
      Arca.Test.Room.card_of_step!(actor, turn)
      late = Arca.Test.Room.card_of_step!(actor, turn, %{step_id: "stp_2"})
      wait_until(fn -> says(panel, row) =~ "Needs you" end)

      Arca.Test.Room.run_out!(actor, late)
      Arca.Test.Room.pause!(actor, turn)
      wait_until(fn -> not (says(panel, row) =~ "Needs you") end)
    end

    Cyfr.Test.Sandbox.end_views()
  end

  defp crew_turn!(actor, room, member) do
    {_request, turn} = Arca.Test.Room.ask!(actor, room, member)
    Arca.Test.Room.start!(actor, turn)
  end

  test "in the hand Needs you stands under the head on both sides; pressed over the messages it turns to the canvas, where the card is and it leads nowhere",
       %{conn: conn, me: me} do
    _card = daily_asks!(me, "Call Ana?")
    panel = child!(settled_desktop!(conn, "hand"), "aqua-panel")
    pick_own!(panel, :today)
    assert open?(panel)
    waits = "#aqua-panel-band > #aqua-panel-waits"
    assert {"Aqua", @head_order} = head(panel)

    panel
    |> element(waits <> "[title][phx-click]:not([aria-disabled])", "Needs you")
    |> render_click()

    refute open?(panel)
    assert has_element?(panel, ~s(#aqua-panel-root[data-showing="thread"]))
    assert has_element?(panel, waits <> ~s{[aria-disabled="true"]:not([phx-click])}, "Needs you")
    assert {"Aqua", @head_order} = head(panel)
    Cyfr.Test.Sandbox.end_views()
  end

  for seat <- ["desk", "hand"] do
    test "a job whose card waits reads Needs you under its own head (#{seat}), not under Today's; " <>
           "pressed it shows the job's canvas, and it goes as the card is dismissed",
         %{conn: conn, me: me} do
      work = workspace!(me, "Trip")
      card = asks!(me, work, "Which hotel?")
      desktop = settled_desktop!(conn, unquote(seat))
      panel = child!(desktop, "aqua-panel")
      waits = "#aqua-panel-band > #aqua-panel-waits"

      pick_own!(panel, work)
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      wait_until(fn -> has_element?(panel, waits, "Needs you") end)

      panel |> element(waits) |> render_click()
      wait_until(fn -> screen(desktop) == work.id end)
      assert open?(panel) == (unquote(seat) == "desk")
      assert has_element?(panel, waits, "Needs you")

      if unquote(seat) == "hand", do: to_strip!(panel)
      pick_own!(panel, :today)
      wait_until(fn -> screen(desktop) == "daily" and not has_element?(panel, waits) end)

      if unquote(seat) == "hand", do: to_strip!(panel)
      pick_own!(panel, work)
      wait_until(fn -> has_element?(panel, waits, "Needs you") end)
      canvas_dismiss!(me, work.id, work.id, card)
      wait_until(fn -> not has_element?(panel, waits) end)
      Cyfr.Test.Sandbox.end_views()
    end
  end

  test "an offer under a job lasts in the hand while the person visits its question on the canvas and comes back",
       %{conn: conn, me: me, user: user} do
    work = workspace!(me, "Trip")
    target = workspace!(me, "Budget")
    asks!(me, work)
    desktop = settled_desktop!(conn, "hand")
    panel = child!(desktop, "aqua-panel")
    pick_own!(panel, work)
    pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    wait_until(fn -> screen(desktop) == work.id end)
    intents(pane, work, user, [%{kind: "navigate", to: "/?shell=threads&ref=" <> target.id}])
    assert has_element?(pane, "#aqua-panel-pane-links", "Open Budget")
    press!(panel, "#aqua-panel-waits")
    refute open?(panel)
    press!(panel, "#aqua-panel-sheet [phx-value-side=messages]")
    again = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    assert has_element?(again, "#aqua-panel-pane-links", "Open Budget")
    Cyfr.Test.Sandbox.end_views()
  end

  test "an archived job whose card still waits reads Needs you under its head", %{
    conn: conn,
    me: me
  } do
    work = workspace!(me, "Trip")
    asks!(me, work)
    actor = Sanctum.Context.actor(me)
    {:ok, _} = Threads.archive(actor, work.id)
    desktop = settled_desktop!(conn, "hand")
    panel = child!(desktop, "aqua-panel")
    earlier!(panel)
    assert says(panel, work.id) =~ "Needs you"
    press!(panel, "#aqua-strip-thread-#{work.id} button")
    on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    wait_until(fn -> screen(desktop) == work.id end)
    showed = has_element?(panel, "#aqua-panel-waits", "Needs you")
    answer!(me, work)
    assert showed, "no Needs you on a card that waits in an archived job"
    Cyfr.Test.Sandbox.end_views()
  end

  test "an offer under one thread stays when its destination is opened from the strip", %{
    conn: conn,
    me: me,
    user: user
  } do
    a = workspace!(me, "Trip")
    b = workspace!(me, "Budget")
    target = workspace!(me, "Shed")
    desktop = settled_desktop!(conn)
    panel = child!(desktop, "aqua-panel")

    for work <- [a, b] do
      pick_own!(panel, work)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      intents(pane, work, user, [%{kind: "navigate", to: "/?shell=threads&ref=" <> target.id}])
      assert has_element?(pane, "#aqua-panel-pane-links", "Open Shed")
    end

    pick_own!(panel, target)
    on_thread!(child!(panel, "aqua-panel-pane"), target.id)
    pick_own!(panel, a)
    pane = on_thread!(child!(panel, "aqua-panel-pane"), a.id)
    assert has_element?(pane, "#aqua-panel-pane-links", "Open Shed")
    Cyfr.Test.Sandbox.end_views()
  end

  test "a job's card title Aqua names on Today in guillemets is drawn as written, a key inside " <>
         "it included",
       %{conn: conn, me: me} do
    today = today!(me)
    _ = daily_asks!(me, "Call Ana?")
    [{seq, "Call Ana?"}] = Map.to_list(Aqua.Providers.Card.titles(me, today.id))
    report = "Finished «Inspect seat C#{seq}»."

    {:ok, row} =
      Aqua.Tape.append(me, today.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: report
      })

    {panel, _} = open_panel(settled_desktop!(conn))
    pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)

    drawn =
      pane
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([id$="-m-#{row.id}"] [data-raw-content]))
      |> LazyHTML.attribute("data-raw-content")

    assert drawn == [report]
    Cyfr.Test.Sandbox.end_views()
  end

  defp answer!(me, work) do
    actor = Sanctum.Context.actor(me)

    {:ok, %{cards: [%{card: %{id: id, question: q, waits: true}}]}} =
      Arca.Cards.read(actor, work.id)

    assert {:ok, _} =
             Arca.Cards.send(actor, work.id, %{
               frame: work.id,
               canvas: "t:local.canvas:0.15.6",
               acts: [%{"card" => id, "act" => "answer", "question" => q, "words" => "Yes"}],
               person_id: me.user_id,
               origin: :interactive,
               frame_credential: Arca.Test.Cards.frame!(actor, work.id, me.user_id).id
             })

    assert %{waiting: 0} = Aqua.cards_counts(me, work.id)
  end

  test "Needs you, pressed while a page covers the daily thread's canvas, " <>
         "closes the page onto that canvas at its address",
       %{conn: conn, mine: mine, me: me} do
    _card = daily_asks!(me, "Call Ana?")
    desktop = settled_desktop!(conn)
    {panel, _html} = open_panel(desktop)
    assert has_element?(panel, "#aqua-panel-waits", "Needs you")
    assert screen(desktop) == "daily"

    render_hook(desktop, "page_shown", %{"path" => "/a/@me/settings"})
    panel |> element("#aqua-panel-waits") |> render_click()
    assert_push_event(desktop, "navigate", move)

    assert Map.delete(move, :move) == %{
             to: PrismWeb.DesktopLive.thread_path(route(mine), "daily")
           }

    assert screen(desktop) == "daily"
    on_thread!(child!(panel, "aqua-panel-pane"), today!(me).id)
    Cyfr.Test.Sandbox.end_views()
  end

  test "an earlier day's waiting card, with no daily thread of today, reads Needs you on the strip's Today " <>
         "as the panel opens on a workspace thread, and under the head once Today is pressed",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    {:ok, earlier} = Threads.daily(actor, Date.add(Aqua.today(me), -1))

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, earlier.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    {:ok, [_card]} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: [%{"title" => "Call Ana?", "asks" => "words"}]
      })

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})

    {:ok, %{message: asked}} =
      Arca.TurnStorage.accept_message(actor, earlier.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "please Trip"}
      })

    {:ok, %{workspace: work_id}} =
      Aqua.Providers.Workspace.handle("workspace", %{me | origin: :interactive}, %{
        "action" => "open",
        "thread" => earlier.id,
        "refs" => [asked.id],
        "title" => "Trip",
        "ask" => "Trip"
      })

    assert {:error, :not_found} = Threads.day(actor, Aqua.today(me))

    desktop = settled_desktop!(conn)
    Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => work_id})
    {panel, _html} = open_panel(desktop)
    on_thread!(child!(panel, "aqua-panel-pane"), work_id)
    assert says(panel, "daily") =~ "Needs you"

    # Today pressed: today's daily thread is made and shown.
    panel |> element("#aqua-panel-today") |> render_click()
    {:ok, today} = Threads.day(actor, Aqua.today(me))
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)
    assert has_element?(panel, "#aqua-panel-waits", "Needs you")
    Cyfr.Test.Sandbox.end_views()
  end

  test "the strip holds every workspace thread not archived, the oldest of 201 among them",
       %{conn: conn, me: me} do
    now = DateTime.utc_now()

    rows =
      for n <- 0..201 do
        at = DateTime.add(now, -(n + 1) * 60, :second)

        %{
          id: Prima.UUID7.generate_id("thread"),
          athanor_id: me.athanor_id,
          kind: "workspace",
          workspace_state: "done",
          title: "Work #{n}",
          created_by: me.user_id,
          last_message_at: at,
          archived_at: if(n == 201, do: now),
          inserted_at: at,
          updated_at: at
        }
      end

    {202, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, rows)
    {listed, [shelved]} = Enum.split(rows, 201)

    panel = child!(desktop!(conn), "aqua-panel")
    refute has_element?(panel, "#aqua-panel-sheet")
    drawn = works(panel)

    assert drawn == Enum.map(listed, & &1.id)
    assert List.last(drawn) == List.last(listed).id
    refute shelved.id in drawn
    Cyfr.Test.Sandbox.end_views()
  end

  test "a file waiting in the box is the thread's it was attached in",
       %{conn: conn, me: me} do
    work = workspace!(me, "Moon report")
    {panel, _html} = open_panel(settled_desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")
    file = %{name: "daily-only.txt", content: "draft", type: "text/plain"}
    form = "#aqua-panel-pane-composer"
    pane |> file_input(form, :attachments, [file]) |> render_upload("daily-only.txt")
    assert has_element?(pane, form, "daily-only.txt")

    pick_own!(panel, work)
    pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    refute has_element?(pane, form, "daily-only.txt")
    Cyfr.Test.Sandbox.end_views()
  end

  test "on a workspace thread's canvas the panel shows that thread and a send lands there; Today shows today's thread and its canvas",
       %{conn: conn, me: me} do
    work = workspace!(me, "Moon report")
    desktop = settled_desktop!(conn)
    Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => work.id})
    assert screen(desktop) == work.id

    {panel, _html} = open_panel(desktop)
    pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)

    Cyfr.Test.ScriptedWorker.script([model_reply("on it")])
    pane |> form("form", %{"message" => "the moon tonight"}) |> render_submit()

    wait_until(
      fn ->
        Enum.any?(
          Threads.messages(Sanctum.Context.actor(me), work.id),
          &(&1.content == "the moon tonight" and &1.author == me.user_id)
        )
      end,
      5_000,
      "the send in the workspace thread"
    )

    panel |> element("#aqua-panel-today") |> render_click()
    {:ok, today} = Aqua.Day.current(me)
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)
    assert screen(desktop) == "daily"

    refute Enum.any?(
             Threads.messages(Sanctum.Context.actor(me), today.id),
             &(&1.content == "the moon tonight")
           )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a press on a workspace thread in the list shows it on this screen and on no other",
       %{conn: conn, me: me} do
    work = workspace!(me, "Moon report")
    here = settled_desktop!(conn)
    there = settled_desktop!(conn)

    {panel, _html} = open_panel(here)
    pick_own!(panel, work)

    assert screen(here) == work.id
    on_thread!(child!(panel, "aqua-panel-pane"), work.id)
    _ = render(there)
    assert screen(there) == "daily"

    Cyfr.Test.Sandbox.end_views()
  end

  test "the steps tab lists the workspace thread's steps in Aqua's words; the daily thread has none",
       %{conn: conn, me: me} do
    work = workspace!(me, "Moon chart")
    turn = work_turn!(me, work)

    [wrote, read] =
      steps!(me, turn, [%{tool: "files", action: "write"}, %{tool: "http", action: "read"}])

    {panel, _html} = open_panel(desktop!(conn))
    refute has_element?(panel, "#aqua-panel-tab-steps")

    show!(panel, work.id)
    refute has_element?(panel, "#aqua-panel-steps")
    panel |> element("#aqua-panel-tab-steps") |> render_click()

    assert has_element?(panel, "#aqua-panel-step-#{wrote}", "Wrote a file")
    assert has_element?(panel, "#aqua-panel-step-#{read}", "Read a page on the web")

    # A step done is its words and a check, with no flask.
    for step <- [wrote, read] do
      assert has_element?(panel, "#aqua-panel-step-#{step} [data-test=done]")
      refute has_element?(panel, "#aqua-panel-step-#{step} .brew")
    end

    # The menu is the thread's, which stands unseen under its steps.
    unseen = ".grid > .aqua-panel-unseen #aqua-panel-pane"
    assert has_element?(panel, ~s(#aqua-panel-more[aria-controls="aqua-panel-pane-menu"]))
    assert has_element?(panel, unseen)

    assert has_element?(
             child!(panel, "aqua-panel-pane"),
             ~s(#aqua-panel-pane-menu [phx-click="archive"][phx-value-thread="#{work.id}"])
           )

    panel |> element("#aqua-panel-tab-thread") |> render_click()
    refute has_element?(panel, "#aqua-panel-steps")
    refute has_element?(panel, unseen)
    assert has_element?(panel, "#aqua-panel-more")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a closed panel reads no steps, and opened again it reads them fresh on the steps tab",
       %{conn: conn, me: me} do
    work = workspace!(me, "Moon chart")
    turn = work_turn!(me, work)
    [wrote] = steps!(me, turn, [%{tool: "files", action: "write"}])

    {panel, _html} = open_panel(desktop!(conn))
    show!(panel, work.id)
    panel |> element("#aqua-panel-tab-steps") |> render_click()
    assert has_element?(panel, "#aqua-panel-step-#{wrote}")
    panel |> element("#aqua-panel-close") |> render_click()
    shown = :sys.get_state(panel.pid).socket.assigns.steps

    # A step written and told while the panel is closed is not read: the
    # broadcast reaches the panel before the render that follows it.
    [edited] = steps!(me, turn, [%{tool: "files", action: "edit", seq: 2}])
    actor = Sanctum.Context.actor(me)

    :ok =
      Cyfr.Bus.broadcast(actor, Cyfr.Bus.thread(actor, work.id), %Cyfr.Bus.ThreadEvent{
        kind: :tool_activity,
        athanor_id: me.athanor_id,
        thread_id: work.id
      })

    _ = render(panel)
    assert :sys.get_state(panel.pid).socket.assigns.steps == shown

    render_hook(panel, "toggle", %{})
    refute has_element?(panel, "#aqua-panel-steps")
    panel |> element("#aqua-panel-tab-steps") |> render_click()
    assert has_element?(panel, "#aqua-panel-step-#{wrote}")
    assert has_element?(panel, "#aqua-panel-step-#{edited}")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a row whose card waits on the person says so and counts it, read or not; one that failed says so until it is read, and one stopped never",
       %{conn: conn, me: me} do
    me = %{me | origin: :interactive}
    actor = Sanctum.Context.actor(me)
    waiting = workspace!(me, "Account")
    stopped = workspace!(me, "Halted")
    broken = workspace!(me, "Broken")

    # Each one's turn posts a result, then: Aqua asks the person with a
    # card; the person stops it; it fails with no report.
    turns =
      for workspace <- [waiting, stopped, broken], into: %{} do
        [opening | _] =
          Enum.filter(Threads.messages(actor, workspace.id), &(&1.kind == "opening"))

        {:ok, %{turn: turn}} =
          Arca.TurnStorage.accept_message(actor, workspace.id, %{
            message: %{author: me.user_id, sent_by: "person", content: opening.content},
            opening_id: opening.id,
            turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
          })

        {:ok, _} =
          Aqua.Tape.post(me, turn, %{
            id: Prima.UUID7.generate_id("msg"),
            content: "A result",
            payload: %{"post" => true}
          })

        {workspace.id, turn}
      end

    asks = turns[waiting.id]

    {:ok, [_]} =
      Arca.Cards.put(actor, asks.id, %{
        fence: asks.fence,
        cards: [%{"title" => "Which account?", "asks" => "words"}]
      })

    {:ok, current} = Aqua.Tape.turn(me, asks.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
    {:ok, _} = Aqua.Tape.stop_work(me, stopped.id)
    {:ok, current} = Aqua.Tape.turn(me, turns[broken.id].id)
    {:ok, _} = Aqua.Tape.finish(me, current, "failed", %{error: "the build broke"})

    {panel, _html} = open_panel(desktop!(conn))

    # A run that failed is said and counted; one the person stopped is not
    # said: they know.
    assert [_, n] = Regex.run(~r/^Account, (\d) unread, Needs you$/, says(panel, waiting.id))
    # The number is the unread, its question among them and never counted
    # again: the words' number.
    assert has_element?(panel, "#aqua-strip-thread-#{waiting.id} .aqua-strip-unread", n)
    assert says(panel, stopped.id) =~ ~r/^Halted, \d unread$/
    assert says(panel, broken.id) =~ ~r/^Broken, \d unread, Failed$/

    # Read, all three stay, nothing new in any.
    for workspace <- [waiting, stopped, broken] do
      [last | _] = Enum.reverse(Threads.messages(actor, workspace.id))
      :ok = Aqua.mark_read(me, workspace.id, last.seq)
    end

    # A question waits until it is answered, read or not, and counts, said
    # as what it is: nothing is unread there.
    wait_until(fn -> says(panel, broken.id) == "Broken" end)
    wait_until(fn -> says(panel, stopped.id) == "Halted" end)
    wait_until(fn -> says(panel, waiting.id) == "Account, Needs you" end)
    assert has_element?(panel, "#aqua-strip-thread-#{waiting.id} .aqua-strip-unread", "1")

    Cyfr.Test.Sandbox.end_views()
  end

  test "every button and link of the strip, its card, the panel and the door has a name a screen reader hears",
       %{conn: conn, me: me, team: team} do
    _waits = workspace!(me, "Going")
    desktop = desktop!(conn)
    {panel, _html} = open_panel(desktop)

    unnamed = fn ->
      for control <-
            desktop
            |> render()
            |> LazyHTML.from_document()
            |> LazyHTML.query("#aqua-panel-root :is(button, a), #shell-door :is(button, a)"),
          heard_name(LazyHTML.to_tree(control)) == "",
          do: LazyHTML.to_html(control)
    end

    shown = fn id -> has_element?(panel, id) end

    for id <- ["#shell-door-button", "#open-settings", "#aqua-strip-start"],
        do: assert(shown.(id), id)

    assert unnamed.() == []

    for door <- [&aqua!/1, &chats!/1] do
      door.(panel)
      assert unnamed.() == []
      earlier!(panel)
      assert unnamed.() == []
    end

    # New's card, its group and the chat.
    people!(panel)
    assert unnamed.() == []
    panel |> element("#new-group-toggle") |> render_click()
    assert unnamed.() == []
    pick_chat!(panel, team)
    external!(panel, team)
    assert unnamed.() == []
    Cyfr.Test.Sandbox.end_views()
  end

  # What a control is called, as a screen reader takes it: its label, else
  # its words, what is hidden from a screen reader left out, else its tip.
  defp heard_name(tree) when is_list(tree),
    do: Enum.map_join(tree, " ", &heard_name/1) |> String.trim()

  defp heard_name(text) when is_binary(text), do: String.trim(text)
  defp heard_name({:comment, _}), do: ""

  defp heard_name({_tag, attributes, children}) do
    attributes = Map.new(attributes)

    cond do
      attributes["aria-hidden"] == "true" -> ""
      label = attributes["aria-label"] -> String.trim(label)
      (words = heard_name(children)) != "" -> words
      true -> attributes["title"] || attributes["alt"] || ""
    end
  end

  test "a crew member's turn ending under a workspace thread moves its row in the panel",
       %{conn: conn, me: me} do
    me = %{me | origin: :interactive}
    actor = Sanctum.Context.actor(me)
    workspace = workspace!(me, "Crew work")
    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: planner}} =
      Arca.TurnStorage.accept_message(actor, crew.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "plan it"},
        turn: %{agent: "planner", requested_by: me.user_id, origin: :interactive}
      })

    planner = started!(me, planner)

    # Aqua's own turn reports its work done while the planner's runs.
    _post = finished!(me, workspace)

    {panel, _html} = open_panel(desktop!(conn))
    assert says(panel, workspace.id) =~ "1 working"

    {:ok, current} = Aqua.Tape.turn(me, planner.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})

    wait_until(fn -> not (says(panel, workspace.id) =~ "working") end)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a workspace thread at work offers Stop while only a crew member works there, and not once it ends",
       %{conn: conn, me: me} do
    me = %{me | origin: :interactive}
    actor = Sanctum.Context.actor(me)
    workspace = workspace!(me, "Crew work")
    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: planner}} =
      Arca.TurnStorage.accept_message(actor, crew.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "plan it"},
        turn: %{agent: "planner", requested_by: me.user_id, origin: :interactive}
      })

    planner = started!(me, planner)

    # Aqua's own turn ends with its work reported while the planner's runs.
    _post = finished!(me, workspace)

    {panel, _html} = open_panel(desktop!(conn))
    assert says(panel, workspace.id) =~ "1 working"

    pane = show!(panel, workspace.id)
    assert has_element?(pane, ~s(button[phx-click="stop"]), "Stop")

    {:ok, current} = Aqua.Tape.turn(me, planner.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})

    wait_until(fn -> not (says(panel, workspace.id) =~ "working") end)
    wait_until(fn -> not has_element?(pane, ~s(button[phx-click="stop"])) end)

    Cyfr.Test.Sandbox.end_views()
  end

  test "reading a workspace thread takes its lines from Aqua's door and leaves today's",
       %{conn: conn, me: me} do
    workspace = workspace!(me, "Elsewhere")
    seen = finished!(me, workspace)
    view = desktop!(conn)
    panel = child!(view, "aqua-panel")
    fire!(me, today!(me), "Morning brief")
    # Today's one post and the workspace thread's two (its report and the
    # post after it), behind Aqua's door, and the setup's External thread
    # with an unread line.
    wait_until(fn -> counts(panel) == {3, 1} end)

    :ok = Aqua.mark_read(me, workspace.id, seen.seq)

    # The workspace thread's announcement is heard, and today's line stands.
    wait_until(fn -> render(panel) && counts(panel) == {1, 1} end)
    assert says(panel, "daily") == today(me) <> ", 1 unread"

    Cyfr.Test.Sandbox.end_views()
  end

  test "⌘. in the panel halts the panel's turn",
       %{conn: conn, mine: mine, me: me} do
    view = desktop!(conn)
    mine_id = mine.id

    # The model is held mid-answer until the turn is stopped, so the turn
    # runs for as long as the case takes.
    Cyfr.Test.ScriptedWorker.script([:hang])

    {panel, _html} = open_panel(view)
    {pane, you_thread} = panel_thread(panel, me, "and you?")

    wait_until(
      fn -> length(model_requests()) == 1 end,
      30_000,
      "the panel's model to be called"
    )

    assert Runner.turn_running?(%{me | athanor_id: mine_id}, you_thread.id)

    # What the hook pushes for ⌘. — to its own pane.
    render_hook(pane, "stop", %{})

    # The halt cancels the turn's run through its worker service and ends
    # the turn on the tape before the runner stops holding it: bounded as
    # the wait on the model is.
    wait_until(
      fn -> not Runner.turn_running?(%{me | athanor_id: mine_id}, you_thread.id) end,
      30_000,
      "the panel's turn to be halted"
    )

    assert {:ok, []} = Aqua.Tape.open_turns(me, you_thread.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "the sheet is a dialog over a page that stays live, and its close button closes it",
       %{conn: conn} do
    view = desktop!(conn)
    panel = child!(view, "aqua-panel")
    refute has_element?(panel, "#aqua-panel-root[data-open]")

    {panel, html} = open_panel(view)
    assert has_element?(panel, ~s(#aqua-panel-sheet[role="dialog"][aria-label="Your Aqua"]))
    # Not modal: the shared thread under it is what the panel reads and
    # pastes into, so nothing claims a focus trap the page does not have —
    # and a click on the page (to scroll it, to select a line) does not
    # close the panel.
    # The panel's own system layer is a dialog of its own, not the sheet,
    # and with no prompt it is closed.
    refute has_element?(panel, "#aqua-panel-sheet[aria-modal]")
    assert html =~ ~s(id="system-layer-panel")
    assert has_element?(panel, ~s(#system-layer-panel[data-open="false"]))
    refute has_element?(panel, "#aqua-panel-sheet[phx-click-away]")
    # Escape is the sheet's own, not the window's: a dialog on the page
    # underneath keeps its Escape. The sheet's hook hears it from inside,
    # the thread's own view included, and sends `close`
    # (assets/test/aqua_panel/hook.test.mjs).
    refute has_element?(panel, "#aqua-panel-sheet[phx-window-keydown]")
    assert has_element?(panel, ~s(#aqua-panel-sheet[phx-hook="AquaPanel"]))
    assert has_element?(panel, ~s(#aqua-panel-root[data-open="true"]))

    panel |> element("#aqua-panel-close") |> render_click()
    refute has_element?(panel, "#aqua-panel-sheet")
    refute has_element?(panel, "#aqua-panel-root[data-open]")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a reload finds the panel open on today's thread, whatever day it showed, and closed stays closed",
       %{conn: conn, me: me} do
    today = today!(me)
    {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -2))

    {panel, _html} = open_panel(desktop!(conn))
    show!(panel, earlier.id)

    # A reload mounts the desktop and its panel afresh; the same session
    # finds the panel open, on today's thread.
    panel = child!(desktop!(conn), "aqua-panel")
    assert has_element?(panel, "#aqua-panel-sheet")
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)

    render_click(panel, "close", %{})
    panel = child!(desktop!(conn), "aqua-panel")
    refute has_element?(panel, "#aqua-panel-sheet")

    Cyfr.Test.Sandbox.end_views()
  end

  # The panel's own attribute, from its rendered markup.
  defp sheet_attr(panel, name) do
    panel
    |> element("#aqua-panel-sheet")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  test "on the desk the panel is docked, with nothing that moves or sizes it, and Ctrl+J's toggle opens and closes it",
       %{conn: conn} do
    panel = child!(desktop!(conn), "aqua-panel")
    # The keys are heard on the root, which is drawn open or closed.
    assert has_element?(panel, ~s(#aqua-panel-root[phx-hook="AquaPanelKeys"]))
    assert has_element?(panel, ~s(#aqua-panel-button[aria-keyshortcuts="Control+J"]))

    render_hook(panel, "toggle", %{})
    assert has_element?(panel, ~s(#aqua-panel-sheet.aqua-panel[phx-hook="AquaPanel"]))
    # The stylesheet docks it, on the desk and in the hand: no placement,
    # no edge, no grip, no handle, no shield.
    for side <- ~w(data-x data-y data-w data-h), do: assert(sheet_attr(panel, side) == nil)
    refute has_element?(panel, "#aqua-panel-sheet [data-aqua-edge]")
    refute has_element?(panel, "#aqua-panel-sheet [data-aqua-grip]")
    refute has_element?(panel, "#aqua-panel-sheet [data-aqua-handle]")
    refute has_element?(panel, "#aqua-panel-sheet .aqua-panel-shield")

    # The header's controls.
    assert has_element?(panel, "#aqua-panel-sheet header [data-test=to-strip]")
    assert has_element?(panel, "#aqua-panel-sheet header #aqua-panel-day-name")
    assert has_element?(panel, ~s(#aqua-panel-close[aria-label="Close"]))

    render_hook(panel, "toggle", %{})
    refute has_element?(panel, "#aqua-panel-sheet")

    # Closed, its floating lines carry no placement either.
    for side <- ~w(data-x data-y data-w data-h),
        do: refute(has_element?(panel, "#aqua-panel-afloat[#{side}]"))

    Cyfr.Test.Sandbox.end_views()
  end

  test "the session keeps whether the panel is open and nothing of where it stands: a placement sent is no event of the panel's",
       %{conn: conn} do
    {_panel, _html} = open_panel(desktop!(conn))

    # Open across a reload, docked as before.
    panel = child!(desktop!(conn), "aqua-panel")
    assert has_element?(panel, "#aqua-panel-sheet")
    for side <- ~w(data-x data-y data-w data-h), do: assert(sheet_attr(panel, side) == nil)

    # The panel takes no `place`: sent, it is an event no clause of the
    # panel's handles, and nothing is kept of it across the next reload.
    place = %{"x" => 120, "y" => 90, "w" => 420, "h" => 480, "vw" => 1440, "vh" => 900}

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        render_hook(panel, "place", place)
      end)

    assert log =~ ~s(PrismWeb.AquaPanelLive: unhandled event "place")

    panel = child!(desktop!(conn), "aqua-panel")
    assert has_element?(panel, "#aqua-panel-sheet")
    for side <- ~w(data-x data-y data-w data-h), do: assert(sheet_attr(panel, side) == nil)

    Cyfr.Test.Sandbox.end_views()
  end

  test "the desktop's first paint carries the strip's box and Settings, with no door, no icon, no row and no sheet; a session that no longer establishes is sent to sign in",
       %{conn: conn, mine: mine} do
    html = conn |> get(athanor_path("", mine)) |> html_response(200)
    refute html =~ "aqua-panel-sheet"

    # The strip's box stands from the first paint, so the column it takes
    # is there before the panel connects, and Settings in it; its doors and
    # its icons come once connected, as the list's rows do.
    assert html =~ ~s(id="aqua-strip")
    assert html =~ ~s(id="open-settings")
    refute html =~ "aqua-panel-button"
    refute html =~ "aqua-strip-chats"
    refute html =~ "aqua-strip-threads"
    refute html =~ "aqua-panel-search"
    refute html =~ "aqua-panel-daily-row"

    # Admitted for the suite's CYFR, as a request reaching it is.
    stale =
      build_conn()
      |> CyfrWeb.ConnCase.admitted()
      |> Plug.Test.init_test_session(%{
        to_string(CyfrWeb.SignInResponse.session_key()) => "not-a-session",
        "instance" => Arca.Test.SuiteBoot.instance_id()
      })

    assert {:error, {:redirect, %{to: "/login"}}} =
             live_isolated(stale, PrismWeb.AquaPanelLive, session: view_session(%{}))
  end

  # The pane's empty state as a person reads it, its whitespace folded.
  defp empty_state(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([id$="-thread"] > div.justify-center))
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp member_ctx(person, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: person.user_id,
      athanor_id: athanor.id,
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # A person of their own whose athanor was minted and never filled, signed
  # in on it. Answers the person, the athanor, the conn and their context.
  defp unfilled! do
    person = test_user()
    own = Sanctum.Test.People.athanor!(person.user_id)
    conn = log_in_user(build_conn(), person, athanor_id: own.id)
    ctx = %{Sanctum.TestContext.local() | user_id: person.user_id, athanor_id: own.id}
    {person, own, conn, ctx}
  end

  # The fill's claim held elsewhere, so the athanor stays unfilled and a
  # mount's attempt returns at once instead of running a fill this test
  # never awaits.
  defp hold_fill!(own) do
    {:ok, _held} =
      Arca.ProvisioningClaims.claim(
        %Prima.Actor{instance: Arca.Test.SuiteBoot.instance(), athanor_id: own.id},
        "boot_elsewhere/own_held",
        "first_need",
        60_000,
        :none
      )
  end

  test "a reply reaches every desktop of the person on that thread: the runner writes it, not the sender's socket",
       %{conn: conn, user: user, me: me} do
    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")

    # The athanor's fill bound a key behind its soul's model, so the empty
    # thread asks for a message and offers no model to connect.
    assert empty_state(render(pane)) == Threads.day_title(today!(me).day) <> " Ask Aqua anything."
    refute render(pane) =~ "A.Q.U.A."

    Cyfr.Test.ScriptedWorker.script([model_reply("Hi there")])
    pane |> form("form", %{"message" => "@aqua hello from me"}) |> render_submit()
    you_thread = settled_today!(me)

    # The person's other desktop, under a session of its own, opens on the
    # same thread and reads the reply the runner wrote.
    {other, _html} = open_panel(desktop!(log_in_user(build_conn(), user)))
    other_pane = on_thread!(child!(other, "aqua-panel-pane"), you_thread.id)
    assert render(other_pane) =~ "hello from me"
    assert render(other_pane) =~ "Hi there"
    refute render(other_pane) =~ "asking…"

    sender = on_thread!(child!(panel, "aqua-panel-pane"), you_thread.id)
    wait_until(fn -> render(sender) =~ "Hi there" end, 5_000, "the reply in the sender's pane")

    agent = Arca.Schemas.Message.agent_author()

    assert [%{author: author}, %{kind: "text", author: ^agent}] =
             Threads.messages(Sanctum.Context.actor(me), you_thread.id)
             |> Enum.filter(&(&1.kind == "text"))

    assert author == user.user_id

    Cyfr.Test.Sandbox.end_views()
  end

  test "an attachment is stored as a blob the person can fetch on any device, and never from outside",
       %{conn: conn, user: user, mine: mine, me: me} do
    Cyfr.Test.ScriptedWorker.script([model_reply("Read them.")])
    again_conn = log_in_user(build_conn(), user)
    carol_conn = log_in_user(build_conn(), test_user())

    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")

    for {name, content, type} <- [
          {"note.txt", "hi there", "text/plain"},
          {"plan.md", "second", "text/markdown"}
        ] do
      pane
      |> file_input("form[phx-submit=submit]", :attachments, [
        %{name: name, content: content, type: type}
      ])
      |> render_upload(name)
    end

    pane |> form("form[phx-submit=submit]", %{"message" => "@aqua read these"}) |> render_submit()
    thread = settled_today!(me)

    # The files rode the model request on the task: text files the brain
    # does not take inline (it takes PNG and PDF) as text blocks under
    # their names, each block in model:chat's JSON form, keyed by its case.
    [request] = model_requests()
    blocks = Enum.flat_map(request["messages"], & &1["content"])

    assert %{"text" => "The attached file note.txt:\n\nhi there"} in blocks
    assert %{"text" => "The attached file plan.md:\n\nsecond"} in blocks
    refute Enum.any?(blocks, &Map.has_key?(&1, "document"))

    [msg | _] = Threads.messages(Sanctum.Context.actor(me), thread.id)
    refs = msg |> Aqua.attachment_refs() |> Enum.sort_by(& &1["filename"])
    assert Enum.map(refs, & &1["filename"]) == ["note.txt", "plan.md"]
    assert Enum.map(refs, & &1["size"]) == [8, 6]

    # The bytes are the record: one blob per ref, under the message, the
    # location rebuilt from row identity and never kept in the ref.
    for ref <- refs do
      refute Map.has_key?(ref, "path")

      assert {:ok, ["threads", thread_id, msg_id, _name] = blob} =
               Aqua.attachment_blob_path(thread.id, msg.id, ref)

      assert thread_id == thread.id and msg_id == msg.id
      assert Arca.exists?(Sanctum.Context.actor(me), blob)
    end

    note = Enum.find(refs, &(&1["filename"] == "note.txt"))
    plan = Enum.find(refs, &(&1["filename"] == "plan.md"))

    # The person reads the bytes back on any device, addressed by the
    # stored name so same-named uploads stay distinct; the download still
    # carries the display filename, and the type is served safe.
    path = athanor_path("/attachments/#{msg.id}/#{note["stored_name"]}", mine)
    resp = get(again_conn, path)
    assert resp.status == 200
    assert resp.resp_body == "hi there"
    assert get_resp_header(resp, "content-disposition") == [~s(attachment; filename="note.txt")]
    assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

    # An undeclared type is served as opaque bytes, never as what the uploader said.
    md = get(again_conn, athanor_path("/attachments/#{msg.id}/#{plan["stored_name"]}", mine))
    assert md.status == 200
    assert get_resp_header(md, "content-type") == ["application/octet-stream"]

    # A person outside the athanor gets nothing; so does an anonymous request.
    assert get(carol_conn, path).status == 404
    assert redirected_to(get(build_conn(), path)) == "/login"
    assert get(again_conn, athanor_path("/attachments/#{msg.id}/nope.txt", mine)).status == 404

    Cyfr.Test.Sandbox.end_views()
  end

  test "a draft offered back after a reload deletes no attachment its pane did not store, a sent one of another desktop's included",
       %{conn: conn, user: user, me: me} do
    Cyfr.Test.ScriptedWorker.script([model_reply("Kept.")])
    again_conn = log_in_user(build_conn(), user)

    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")

    pane
    |> file_input("form[phx-submit=submit]", :attachments, [
      %{name: "note.txt", content: "alice's bytes", type: "text/plain"}
    ])
    |> render_upload("note.txt")

    pane |> form("form[phx-submit=submit]", %{"message" => "@aqua keep this"}) |> render_submit()

    thread = settled_today!(me)
    [msg | _] = Threads.messages(Sanctum.Context.actor(me), thread.id)
    [ref] = Aqua.attachment_refs(msg)
    {:ok, blob} = Aqua.attachment_blob_path(thread.id, msg.id, ref)
    assert {:ok, "alice's bytes"} = Arca.get(Sanctum.Context.actor(me), blob)

    # The pane stored the file through the gate: one admitted decision of
    # the person's for `thread.attach`.
    user_id = user.user_id

    assert [%{admission: "admitted"}] =
             Arca.Repo.all(
               Ecto.Query.from(d in Arca.Schemas.DecisionLog,
                 where: d.tool == "thread" and d.action == "attach" and d.user_id == ^user_id
               )
             )

    # The person's other desktop offers back a "held send" naming the
    # message the first sent and its file, with a text the send refuses: the
    # refusal discards nothing this pane did not store itself.
    {other, _html} = open_panel(desktop!(again_conn))
    other_pane = on_thread!(child!(other, "aqua-panel-pane"), thread.id)

    render_hook(other_pane, "restore_draft", %{
      "thread_id" => thread.id,
      "client_id" => Prima.UUID7.generate_id("snd"),
      "message_id" => msg.id,
      "text" => String.duplicate("x", 40_000),
      "attachments" => [ref]
    })

    _ = render(other_pane)
    assert {:ok, "alice's bytes"} = Arca.get(Sanctum.Context.actor(me), blob)

    Cyfr.Test.Sandbox.end_views()
  end

  test "an athanor still being set up says so in the panel, which tries the fill again, and its pane holds the composer until the fill completes" do
    # No bundle to fill it from: the fill fails, and says so.
    Prima.Test.Env.put_app_env(
      :arca,
      :seed_path,
      Path.join(System.tmp_dir!(), "no_seed_#{System.unique_integer([:positive])}")
    )

    {_person, own, conn, _ctx} = unfilled!()

    {panel, html} = open_panel(desktop!(conn))
    assert html =~ "still being set up"

    panel |> element("#aqua-panel-provisioning button[phx-click=provision]") |> render_click()

    rendered = render(panel)
    assert rendered =~ "Still not set up"
    assert rendered =~ "last attempt failed at"
    {:ok, row} = Athanors.get(Arca.Test.SuiteBoot.instance(), own.id)
    assert %{step: _} = Athanors.provisioning_failure(row)

    # The pane holds its composer while the athanor is being prepared, and
    # says why instead of blaming a missing model.
    pane = child!(panel, "aqua-panel-pane")
    pane_html = render(pane)
    assert pane_html =~ "still being prepared"
    assert pane_html =~ "Still being prepared"
    refute pane_html =~ "has no model yet"

    # The fill completing reaches the pane without a reload: provisioning
    # broadcasts on the athanor's own topic.
    {:ok, filled} = Sanctum.TestContext.mark_provisioned(row)

    Sanctum.Notify.broadcast(Arca.Test.SuiteBoot.instance(), own.id, :athanor_changed, %{
      name: filled.name
    })

    refute render(pane) =~ "Still being prepared"

    # And the panel's own line goes with it.
    wait_until(
      fn -> not has_element?(panel, "#aqua-panel-provisioning") end,
      5_000,
      "the panel's line that the athanor is being set up"
    )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a message sent while the athanor is prepared is held, offered back after a reload, and accepted once" do
    {person, own, conn, ctx} = unfilled!()

    # Aqua not yet seeded holds none of its tree: a fill copies no Aqua.
    # The sign-in laid the shipped tree in, and a unit that ships counts
    # as the seed made (`Aqua.Files.Seed.ensure/1`), so it goes.
    assert :ok =
             Arca.Overlay.with_internal_writes(fn ->
               Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
             end)

    hold_fill!(own)

    {panel, _html} = open_panel(desktop!(conn))
    pane = child!(panel, "aqua-panel-pane")
    pane |> form("form", %{"message" => "@aqua hold this"}) |> render_submit()

    # Held, not refused: the pane says so, the browser is given the whole
    # send to keep, naming no thread since it joins today's, and nothing
    # was written.
    assert_push_event(pane, "aqua:held_send", %{
      envelope:
        %{"client_id" => client_id, "message_id" => message_id, "thread_id" => nil} = envelope
    })

    thread_id = today!(ctx).id
    on_thread!(pane, thread_id)
    assert render(pane) =~ "Retry"
    assert [] == Threads.latest_messages(Sanctum.Context.actor(ctx), thread_id, 10)

    # A reload: the panel opens on today's thread again, the hook offers the
    # held send back, and it is held again under the same identity.
    render(panel)

    reloaded =
      on_thread!(child!(child!(desktop!(conn), "aqua-panel"), "aqua-panel-pane"), thread_id)

    # It keeps the zone it was written in.
    held = Map.put(envelope, "time_zone", "Pacific/Auckland")
    render_hook(reloaded, "restore_draft", held)
    assert render(reloaded) =~ "Retry"

    assert_push_event(reloaded, "aqua:held_send", %{
      envelope: %{"message_id" => ^message_id, "time_zone" => "Pacific/Auckland"}
    })

    assert [] == Threads.latest_messages(Sanctum.Context.actor(ctx), thread_id, 10)

    # The fill completes: every pane holding the send retries on its own,
    # the athanor accepts the message once, and the turn runs.
    Cyfr.Test.ScriptedWorker.script([model_reply("Held, then heard")])
    ready_athanor!(own.id, person.user_id)
    {:ok, row} = Athanors.get(Arca.Test.SuiteBoot.instance(), own.id)
    {:ok, filled} = Sanctum.TestContext.mark_provisioned(row)

    Sanctum.Notify.broadcast(Arca.Test.SuiteBoot.instance(), own.id, :athanor_changed, %{
      name: filled.name
    })

    wait_until(
      fn ->
        Enum.any?(
          Threads.latest_messages(Sanctum.Context.actor(ctx), thread_id, 10),
          &(&1.id == message_id)
        ) and match?({:ok, []}, Aqua.Tape.open_turns(ctx, thread_id))
      end,
      60_000
    )

    assert_push_event(reloaded, "aqua:held_send", %{envelope: nil}, 5_000)
    assert_push_event(pane, "aqua:held_send", %{envelope: nil}, 5_000)
    refute render(reloaded) =~ "Retry"

    rows = Threads.latest_messages(Sanctum.Context.actor(ctx), thread_id, 50)
    assert [%{id: ^message_id}] = Enum.filter(rows, &(&1.author == person.user_id))
    assert Enum.any?(rows, &(&1.content == "Held, then heard"))
    wait_until(fn -> render(reloaded) =~ "Held, then heard" end)

    # The harness offering the same send names the same identity: the
    # console and the wire agree on what was accepted.
    assert {:ok, %{replayed: true, message_id: ^message_id}} =
             Aqua.Providers.Thread.handle("thread", member_ctx(person, own), %{
               "action" => "send",
               "thread" => thread_id,
               "message" => "@aqua hold this",
               "client_id" => client_id
             })

    assert [%{id: ^message_id}] =
             Enum.filter(
               Threads.latest_messages(Sanctum.Context.actor(ctx), thread_id, 50),
               &(&1.author == person.user_id)
             )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a desktop on an athanor still being filled does not wait for the fill" do
    # The fill is a task nothing awaits, so a mount cannot be held open by it.
    {_person, own, conn, _ctx} = unfilled!()
    hold_fill!(own)

    started = System.monotonic_time(:millisecond)
    {panel, html} = open_panel(desktop!(conn))
    _ = render(child!(panel, "aqua-panel-pane"))
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert html =~ "still being set up"

    Cyfr.Test.Sandbox.end_views()
  end

  test "the panel offers no new thread and no delete; a crew member's thread is reached from its room, and Today returns",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    today = today!(me)
    # A member the crew holds: the room lists its standing members' threads.
    member = Cyfr.Test.SeedBundle.seat_member()
    {:ok, child} = Threads.crew_thread(actor, today.id, member)

    {panel, html} = open_panel(desktop!(conn))
    refute has_element?(panel, "#aqua-panel-sheet select")
    refute has_element?(panel, "#aqua-panel-delete")
    refute has_element?(panel, ~s(#aqua-panel-sheet [phx-click="delete_thread"]))
    # Its one making is a group of people.
    refute html =~ "New thread"
    # Today is where the panel is: no Today to return to.
    refute has_element?(panel, "#aqua-panel-today")

    pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)
    pane |> element(~s([id$="-crew-#{child.id}"])) |> render_click()
    on_thread!(pane, child.id)
    assert has_element?(panel, "#aqua-panel-day-name", member <> "'s thread")

    panel |> element("#aqua-panel-today") |> render_click()
    on_thread!(pane, today.id)
    named!(panel, today)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a send from an earlier day joins today's thread, which the panel then shows",
       %{conn: conn, me: me} do
    today = today!(me)
    {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -2))

    {panel, _html} = open_panel(desktop!(conn))
    pane = show!(panel, earlier.id)
    named!(panel, earlier, earlier.title)

    Cyfr.Test.ScriptedWorker.script([model_reply("Noted today.")])
    pane |> form("form", %{"message" => "from an earlier day"}) |> render_submit()

    on_thread!(pane, today.id)
    named!(panel, today)
    settled_today!(me)

    assert Enum.any?(
             Threads.latest_messages(Sanctum.Context.actor(me), today.id, 10),
             &(&1.content == "from an earlier day")
           )

    assert [] == Threads.latest_messages(Sanctum.Context.actor(me), earlier.id, 10)

    Cyfr.Test.Sandbox.end_views()
  end

  # A post on `thread` the person did not write: a schedule's fire, in the
  # server's voice, as the person's list hears of it.
  defp fire!(me, thread, name) do
    {:ok, %{message: row}} =
      Aqua.Tape.accept(me, thread.id, %{
        message: %{
          author: Prima.Author.system(),
          sent_by: "person",
          content: "summarise what is unread",
          payload: %{"schedule" => %{"id" => "sch_#{name}", "name" => name}}
        }
      })

    row
  end

  test "the tabs count Aqua's new posts and the chats' new lines apart: a post raises Aqua's, and showing today's thread takes today's away",
       %{conn: conn, me: me, user: user, other: other, team: team} do
    view = desktop!(conn)
    panel = child!(view, "aqua-panel")
    today = today!(me)
    # The setup's External thread holds a line the person has not read:
    # the chats' count, and nothing of Aqua's.
    assert has_element?(panel, ~s(#aqua-strip-chats[aria-label="Chats, 1 unread"]), "1")
    assert has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua"]))
    assert counts(panel) == {0, 1}
    # With nothing held, a tab's tip says what it opens.
    assert has_element?(
             panel,
             "#aqua-panel-button .aqua-strip-tip",
             "today's thread and your work"
           )

    # A post on an earlier day's thread is Aqua's too, and not today's.
    {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -1))
    fire!(me, earlier, "Weekly")
    fire!(me, today, "Morning brief")
    post = fire!(me, today, "Evening brief")

    wait_until(
      fn -> has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua, 3 unread"])) end,
      5_000,
      "today's two posts and the earlier day's counted on the button"
    )

    assert says(panel, "daily") == today(me) <> ", 2 unread"

    # The number stands on the tab, and its words say of what, under the
    # pointer as to a screen reader.
    assert has_element?(panel, "#aqua-panel-button .aqua-strip-unread", "3")
    refute has_element?(panel, "#aqua-panel-button .aqua-strip-working")
    assert has_element?(panel, "#aqua-panel-button .aqua-strip-tip", "3 unread")

    assert has_element?(panel, ~s(#aqua-strip-chats[aria-label="Chats, 1 unread"]))

    {panel, _html} = open_panel(view)
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)

    wait_until(
      fn -> says(panel, "daily") == today(me) end,
      5_000,
      "today's count cleared once today's thread is shown"
    )

    assert has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua, 1 unread"]))
    assert has_element?(panel, ~s(#aqua-strip-chats[aria-label="Chats, 1 unread"]))

    assert {:ok, %{read_seq: seq}} = Threads.get(Sanctum.Context.actor(me), today.id)
    assert seq == post.seq

    # The chats' count counts lines, not chats: a second line in the one
    # chat makes it two.
    {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "one more")
    wait_until(fn -> render(panel) && counts(panel) == {1, 2} end, 5_000, "two lines in one chat")
    assert has_element?(panel, ~s(#aqua-strip-chats[aria-label="Chats, 2 unread"]))
    :ok = Sanctum.SharedThreads.mark_read(instance(), user.user_id, team.id)
    wait_until(fn -> render(panel) && counts(panel) == {1, 0} end, 5_000, "the chat read")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a desktop loaded with the panel closed leaves the threads as they were, and opening the panel makes today's",
       %{conn: conn, me: me} do
    actor = Sanctum.Context.actor(me)
    day = Aqua.today(me)
    {:ok, earlier} = Threads.daily(actor, Date.add(day, -1))
    before = Threads.list(actor)

    view = desktop!(conn)
    panel = child!(view, "aqua-panel")
    _ = render(panel)
    refute has_element?(panel, "#aqua-panel-sheet")
    # The setup's External thread's unread line alone.
    assert counts(panel) == {0, 1}
    assert Threads.list(actor) == before

    {panel, _html} = open_panel(view)
    assert {:ok, today} = Threads.day(actor, day)
    on_thread!(child!(panel, "aqua-panel-pane"), today.id)
    named!(panel, today)
    assert Enum.sort(Enum.map(Threads.list(actor), & &1.id)) == Enum.sort([earlier.id, today.id])

    Cyfr.Test.Sandbox.end_views()
  end

  describe "the closed panel's floating lines" do
    # A row's line in the floating layer.
    defp afloat(row), do: "#aqua-panel-afloat-line-" <> row.id

    test "a crew member's line floats under its face", %{conn: conn, me: me} do
      today = today!(me)
      view = desktop!(conn)
      panel = child!(view, "aqua-panel")

      {:ok, %{message: request}} =
        Aqua.Tape.accept(me, today.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "scout",
            status: "pending",
            content: "look around"
          }
        })

      wait_until(fn -> has_element?(panel, afloat(request)) end, 5_000, "the request floating")
      assert has_element?(panel, afloat(request) <> ~s( [data-face="scout"]))
      face = Aqua.faces(me, 28, ["scout"])["scout"]
      assert panel |> element("#aqua-panel-afloat > style") |> render() =~ face
    end

    test "a line arriving while the panel is closed floats, drawn by the pane's own rule in a layer that takes no press; it stays unread, and opening the thread reads it",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      today = today!(me)
      view = desktop!(conn)
      panel = child!(view, "aqua-panel")
      # The setup's External thread's unread line alone, and nothing floats.
      assert counts(panel) == {0, 1}
      assert has_element?(panel, ~s(#aqua-panel-afloat[inert][phx-hook="AquaFloat"]))
      refute has_element?(panel, "#aqua-panel-afloat [data-afloat-line]")

      post = fire!(me, today, "Morning brief")

      wait_until(
        fn ->
          has_element?(panel, afloat(post) <> "[data-afloat-line]", "summarise what is unread")
        end,
        5_000,
        "the post floating"
      )

      # Drawn as the pane draws it: the schedule's line under its name.
      assert has_element?(panel, afloat(post), "Schedule · Morning brief")

      # Floated, not read: the button counts it and the read mark stands.
      wait_until(
        fn -> counts(panel) == {1, 1} end,
        5_000,
        "the floated post counted"
      )

      assert {:ok, %{read_seq: mark}} = Threads.get(actor, today.id)
      assert is_nil(mark) or mark < post.seq

      # Opened: the thread is read as it always is, and nothing floats.
      {panel, _html} = open_panel(view)
      on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      refute has_element?(panel, "#aqua-panel-afloat")

      wait_until(
        fn -> counts(panel) == {0, 1} end,
        5_000,
        "today's count read once today's thread is shown"
      )

      assert {:ok, %{read_seq: seq}} = Threads.get(actor, today.id)
      assert seq == post.seq

      # Closed again, what floated before is gone and only what arrives
      # from then on floats.
      panel |> element("#aqua-panel-close") |> render_click()
      refute has_element?(panel, afloat(post))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a floating line of Aqua's names a card by its title where Aqua wrote the card's key",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      today = today!(me)

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, today.id, %{
          message: %{author: me.user_id, sent_by: "person", content: "note it"},
          turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
        })

      {:ok, [%{key: key}]} =
        Arca.Cards.put(actor, turn.id, %{fence: turn.fence, cards: [%{"title" => "Buy coffee"}]})

      {:ok, current} = Aqua.Tape.turn(me, turn.id)
      {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})

      view = desktop!(conn)
      panel = child!(view, "aqua-panel")

      {:ok, said} =
        Aqua.Tape.append(me, today.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "#{key} is done."
        })

      wait_until(
        fn ->
          has_element?(panel, afloat(said) <> ~s( [data-raw-content="«Buy coffee» is done."]))
        end,
        5_000,
        "the line floating with the card's title"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    test "lines of another thread do not float: an earlier day's and an External thread's",
         %{conn: conn, me: me, other: other, team: team} do
      today = today!(me)
      {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -1))
      panel = child!(desktop!(conn), "aqua-panel")
      _ = render(panel)

      elsewhere = fire!(me, earlier, "Weekly")

      {:ok, _said} =
        Sanctum.SharedThreads.post(
          Arca.Test.SuiteBoot.instance(),
          other.user_id,
          team.id,
          "and saturday"
        )

      # The panel hears today's post after the two, so it has taken them.
      post = fire!(me, today, "Morning brief")
      wait_until(fn -> has_element?(panel, afloat(post)) end, 5_000, "today's post floating")

      refute has_element?(panel, afloat(elsewhere))
      refute has_element?(panel, "#aqua-panel-afloat", "and saturday")

      Cyfr.Test.Sandbox.end_views()
    end

    test "the turn's text still being written floats until the row its step writes lands, which floats in its place",
         %{conn: conn, me: me, mine: mine} do
      today = today!(me)
      panel = child!(desktop!(conn), "aqua-panel")
      _ = render(panel)

      told = fn kind, data ->
        send(panel.pid, %Cyfr.Bus.ThreadEvent{
          athanor_id: mine.id,
          thread_id: today.id,
          kind: kind,
          data: data
        })
      end

      turn = %{turn_id: "turn_afloat", fence: 1}
      delta = Map.merge(turn, %{source: "aqua", step_id: "step_afloat", ordinal: 0})
      told.(:turn_fence, turn)
      told.(:delta, Map.merge(delta, %{seq: 1, text: "Half a "}))

      # Drawn as it began, and sent what it grew by alone, as the thread's
      # pane is.
      id = "aqua-panel-afloat-streaming-step_afloat"
      writing = "#aqua-panel-afloat-writing #" <> id
      began = writing <> ~s([data-raw-content="Half a "][data-size="7"])
      wait_until(fn -> has_element?(panel, began) end, 5_000, "the text being written")

      sent =
        updates_sent(panel, fn ->
          told.(:delta, Map.merge(delta, %{seq: 2, text: "thought"}))
        end)

      assert sent == [%{e: [["aqua:written", %{id: id, at: 7, size: 14, text: "thought"}]]}]

      render_hook(panel, "draw_answers", %{})
      whole = %{id: id, at: 0, size: 14, text: "Half a thought"}
      assert_push_event(panel, "aqua:written", ^whole)

      {:ok, row} =
        Aqua.Tape.append(me, today.id, %{
          kind: "text",
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "Half a thought, whole.",
          payload: %{"step_id" => "step_afloat"}
        })

      wait_until(fn -> has_element?(panel, afloat(row)) end, 5_000, "the step's row floating")
      refute has_element?(panel, writing)

      Cyfr.Test.Sandbox.end_views()
    end

    for {how, turned} <- [
          {"the screen turns to another thread", :shown},
          {"the day turns and has no thread yet", :day}
        ] do
      test "the text still being written goes as #{how}", %{conn: conn, me: me, mine: mine} do
        zone = fn name ->
          :ok =
            Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => name})
        end

        zone.("Etc/GMT+12")
        work = workspace!(me, "Trip")
        today = today!(me)
        panel = child!(desktop!(conn), "aqua-panel")
        _ = render(panel)
        turn = %{turn_id: "turn_left", fence: 1}
        delta = %{source: "aqua", step_id: "step_left", ordinal: 0, seq: 1, text: "Half a "}

        for {kind, data} <- [turn_fence: turn, delta: Map.merge(turn, delta)] do
          send(panel.pid, %Cyfr.Bus.ThreadEvent{
            athanor_id: mine.id,
            thread_id: today.id,
            kind: kind,
            data: data
          })
        end

        writing = "#aqua-panel-afloat-writing [data-raw-content]"
        assert has_element?(panel, writing)

        case unquote(turned) do
          :shown -> send(panel.pid, {:shown, work.id})
          :day -> zone.("Pacific/Kiritimati")
        end

        wait_until(fn -> not has_element?(panel, writing) end, 5_000, "the text left going")
        Cyfr.Test.Sandbox.end_views()
      end
    end

    test "the line that makes today's thread floats, though the list announces the thread before the line lands",
         %{conn: conn, me: me} do
      # A zone where the suite's day has no thread yet.
      :ok =
        Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{
          "time_zone" => "Etc/GMT+12"
        })

      panel = child!(desktop!(conn), "aqua-panel")
      _ = render(panel)
      today = today!(me)
      first = fire!(me, today, "Morning brief")
      wait_until(fn -> counts(panel) == {1, 1} end, 5_000, "counted")
      second = fire!(me, today, "Evening brief")
      wait_until(fn -> has_element?(panel, afloat(second)) end, 5_000, "the second floating")
      assert has_element?(panel, afloat(first)), "the first line of the day did not float"

      Cyfr.Test.Sandbox.end_views()
    end

    test "after the day turns, a closed panel that showed the day before floats the new day's lines, as its next open shows that day",
         %{conn: conn, me: me} do
      :ok =
        Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{
          "time_zone" => "Etc/GMT+12"
        })

      west = today!(me)
      view = desktop!(conn)
      {panel, _html} = open_panel(view)
      on_thread!(child!(panel, "aqua-panel-pane"), west.id)
      panel |> element("#aqua-panel-close") |> render_click()

      # The person's day turns: a zone a day or two ahead.
      :ok =
        Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{
          "time_zone" => "Pacific/Kiritimati"
        })

      next = today!(me)
      assert Date.after?(next.day, west.day)
      first = fire!(me, next, "Morning brief")
      wait_until(fn -> counts(panel) == {1, 1} end, 5_000, "counted")
      second = fire!(me, next, "Evening brief")
      wait_until(fn -> counts(panel) == {2, 1} end, 5_000, "counted twice")

      wait_until(
        fn -> has_element?(panel, afloat(second)) end,
        5_000,
        "the new day's second line floating"
      )

      assert has_element?(panel, afloat(first))

      Cyfr.Test.Sandbox.end_views()
    end

    # A chat's line in the floating layer.
    defp chat_afloat(line), do: "#aqua-panel-afloat-line-chat-" <> line.id

    # A chat's floating line marked with its chat, by which its layer takes
    # it down.
    defp marked?(panel, line, thread),
      do: has_element?(panel, chat_afloat(line) <> ~s([data-afloat-chat="#{thread.id}"]))

    # The chats the closed panel tells its floating layer may float
    # (`aqua:afloat_chats`), the first time it tells a list `held?` holds
    # for: the layer takes down at once every line of any other chat.
    defp told!(panel, held?) do
      assert_push_event(panel, "aqua:afloat_chats", %{chats: chats}, 5_000)
      if held?.(chats), do: chats, else: told!(panel, held?)
    end

    # How many chat lines the floating layer holds as the server drew it.
    defp chat_lines(panel) do
      panel
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#aqua-panel-afloat [data-afloat-chat]")
      |> Enum.count()
    end

    # The panel closed with the chat `thread` on screen: picked from the
    # list, read there, and the panel closed over it.
    defp closed_on!(view, user, thread) do
      {panel, _html} = open_panel(view)
      pick_chat!(panel, thread)
      external!(panel, thread)
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, thread)) end, 5_000, "the chat read")
      panel |> element("#aqua-panel-close") |> render_click()
      refute has_element?(panel, "#aqua-panel-afloat [data-afloat-line]")
      panel
    end

    test "a chat's line arriving while the panel is closed on that chat floats as the chat draws it, beside today's lines; it stays unread, and opening the chat reads it",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      view = desktop!(conn)
      panel = closed_on!(view, user, team)

      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")

      wait_until(
        fn -> has_element?(panel, chat_afloat(said) <> "[data-afloat-line]", "on my way") end,
        5_000,
        "the chat's line floating"
      )

      # Drawn as the chat draws it: under its writer's name, at a time the
      # floating layer's hook writes in the reader's zone, the line having
      # no hook of its own; and marked with its chat.
      assert has_element?(panel, chat_afloat(said), named(other))
      assert has_element?(panel, chat_afloat(said) <> " time[data-local]")
      refute has_element?(panel, chat_afloat(said) <> "[phx-hook]")
      refute has_element?(panel, chat_afloat(said) <> " [phx-hook]")
      assert marked?(panel, said, team)

      # Today's lines go on floating beside it.
      post = fire!(me, today!(me), "Morning brief")
      wait_until(fn -> has_element?(panel, afloat(post)) end, 5_000, "today's post floating")
      assert has_element?(panel, chat_afloat(said))

      # Floated, not read: the chat's row counts it and so does Chats' door,
      # and Aqua's door counts today's post.
      assert %{unread: 1} = listed_row(user, team)
      assert has_element?(panel, ~s(#aqua-strip-thread-#{team.id} [data-unread="1"]))

      wait_until(
        fn -> render(panel) && counts(panel) == {1, 1} end,
        5_000,
        "the chat's line and today's post counted, each on its door"
      )

      # Opened: the panel shows the chat and reads it, as it always has.
      render_hook(panel, "toggle", %{})
      external!(panel, team)
      refute has_element?(panel, "#aqua-panel-afloat")
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a line of another shared thread does not float, nor one of a thread the person holds no seat in",
         %{conn: conn, user: user, other: other, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Second thread")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance(), user.user_id, second.id, user_id: other.user_id)

      stranger = test_user()
      {:ok, theirs} = Sanctum.SharedThreads.create(instance(), stranger.user_id, "Theirs")
      {:ok, _} = Sanctum.SharedThreads.post(instance(), stranger.user_id, theirs.id, "private")

      panel = closed_on!(desktop!(conn), user, team)

      {:ok, elsewhere} =
        Sanctum.SharedThreads.post(instance(), other.user_id, second.id, "over here")

      # The panel hears the chat's line after the other, so it has taken it.
      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")
      wait_until(fn -> has_element?(panel, chat_afloat(said)) end, 5_000, "the chat's line")
      refute has_element?(panel, chat_afloat(elsewhere))
      refute has_element?(panel, "#aqua-panel-afloat", "over here")

      # A thread the person has no seat in, though the screen named it and
      # a line of it were announced: it answers as one that does not exist.
      send(panel.pid, {:shown, theirs.id})
      send(panel.pid, Cyfr.Bus.SharedThreadChanged.new(:posted, user.user_id, theirs.id))
      render(panel)
      refute has_element?(panel, "#aqua-panel-afloat", "private")

      Cyfr.Test.Sandbox.end_views()
    end

    test "when the person's seat in the chat ends while the panel is closed on it, its floating line is taken down and the next does not float",
         %{conn: conn, user: user, other: other, team: team} do
      panel = closed_on!(desktop!(conn), user, team)
      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")
      wait_until(fn -> has_element?(panel, chat_afloat(said)) end, 5_000, "the chat's line")
      assert marked?(panel, said, team)

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

      # The layer is told the chats that may float, this one no longer
      # among them: it takes the line down.
      told!(panel, &(team.id not in &1))

      # A line after the seat's end, though the screen still named the
      # chat and its line were announced, does not float.
      {:ok, later} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "gone?")
      send(panel.pid, {:shown, team.id})
      send(panel.pid, Cyfr.Bus.SharedThreadChanged.new(:posted, user.user_id, team.id))
      render(panel)
      refute has_element?(panel, chat_afloat(later))
      refute has_element?(panel, "#aqua-panel-afloat", "gone?")

      Cyfr.Test.Sandbox.end_views()
    end

    test "when the chat is archived while the panel is closed on it, its floating lines are taken down and the next does not float",
         %{conn: conn, user: user, other: other, team: team} do
      # The page loaded on the chat's address, the panel closed: the
      # panel holds no pick of it, only the screen.
      view = desktop!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id, "first" => true})
      panel = child!(view, "aqua-panel")
      wait_until(fn -> :sys.get_state(panel.pid).socket.assigns.screen == team.id end)
      assert is_nil(:sys.get_state(panel.pid).socket.assigns.external)
      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")
      wait_until(fn -> has_element?(panel, chat_afloat(said)) end, 5_000, "the chat's line")
      {:ok, last} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "last word")
      wait_until(fn -> has_element?(panel, chat_afloat(last)) end, 5_000, "the second line")

      assert marked?(panel, said, team) and marked?(panel, last, team)

      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      told!(panel, &(team.id not in &1))

      # Announced again with the screen on it: archived, it answers as a
      # thread that does not exist, and nothing more of it is drawn.
      send(panel.pid, {:shown, team.id})
      send(panel.pid, Cyfr.Bus.SharedThreadChanged.new(:posted, user.user_id, team.id))
      assert chat_lines(panel) == 2

      Cyfr.Test.Sandbox.end_views()
    end

    test "archiving a chat takes down every line of it still floating, more than one read's worth",
         %{conn: conn, user: user, other: other, team: team} do
      panel = closed_on!(desktop!(conn), user, team)

      lines =
        for n <- 1..21 do
          {:ok, line} =
            Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "line #{n}")

          wait_until(fn -> has_element?(panel, chat_afloat(line)) end, 5_000, "line #{n}")
          line
        end

      assert Enum.all?(lines, &marked?(panel, &1, team))
      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      told!(panel, &(team.id not in &1))

      Cyfr.Test.Sandbox.end_views()
    end

    test "the first chat's seat ending takes down its line while a second chat's floats, whatever the screen has shown since",
         %{conn: conn, user: user, other: other, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Second chat")
      view = desktop!(conn)
      panel = closed_on!(view, user, team)
      {:ok, a} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "from the first")
      wait_until(fn -> has_element?(panel, chat_afloat(a)) end, 5_000, "the first chat's line")

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => second.id})
      wait_until(fn -> :sys.get_state(panel.pid).socket.assigns.screen == second.id end)

      {:ok, b} =
        Sanctum.SharedThreads.post(instance(), user.user_id, second.id, "from the second")

      wait_until(fn -> has_element?(panel, chat_afloat(b)) end, 5_000, "the second chat's line")
      assert marked?(panel, a, team) and marked?(panel, b, second)

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

      told!(panel, &(team.id not in &1 and second.id in &1))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a reading of the External rows that fails tells the floating layer no chat may float",
         %{conn: conn, other: other, team: team} do
      view = desktop!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id, "first" => true})
      panel = child!(view, "aqua-panel")
      wait_until(fn -> :sys.get_state(panel.pid).socket.assigns.screen == team.id end)
      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")
      wait_until(fn -> marked?(panel, said, team) end, 5_000, "the chat's line")
      told!(panel, &(team.id in &1))

      # A change of the chat announced while its people cannot be read: the
      # reading fails, and no chat may float.
      Arca.Repo.query!("ALTER TABLE thread_members RENAME TO thread_members_gone")

      try do
        send(panel.pid, Cyfr.Bus.SharedThreadChanged.new(:changed, other.user_id, team.id))
        told!(panel, &(&1 == []))
        assert has_element?(panel, "#aqua-panel-error", "Your threads could not be read")
      after
        Arca.Repo.query!("ALTER TABLE thread_members_gone RENAME TO thread_members")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a chat's line taken down does not come back: not at a later reading, not as the layer is drawn again, not after a reload",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      panel = closed_on!(desktop!(conn), user, team)
      {:ok, said} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "on my way")
      wait_until(fn -> has_element?(panel, chat_afloat(said)) end, 5_000, "the chat's line")

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

      told!(panel, &(team.id not in &1))

      # A later reading says it again, and a line announced for the chat
      # with the screen on it puts nothing of it in the layer.
      send(panel.pid, {:shown, team.id})
      send(panel.pid, Cyfr.Bus.SharedThreadChanged.new(:posted, user.user_id, team.id))
      told!(panel, &(team.id not in &1))
      assert chat_lines(panel) == 1

      # The layer drawn again, a line of today's put in it: no chat line is
      # sent again.
      post = fire!(me, today!(me), "Morning brief")
      wait_until(fn -> has_element?(panel, afloat(post)) end, 5_000, "today's post floating")
      assert chat_lines(panel) == 1

      # A reload, which is how a reconnect mounts the panel again, floats
      # nothing of it.
      reloaded = child!(desktop!(conn), "aqua-panel")
      assert chat_lines(reloaded) == 0

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # At any instant these two zones are on different dates, the eastern
  # one a day or two ahead: a change between them moves the person's day
  # as midnight would, with no clock to wind.
  @west "Etc/GMT+12"
  @east "Pacific/Kiritimati"

  test "the button follows the person's day forwards: a thread made after the load is counted, and after midnight the new day's",
       %{conn: conn, me: me} do
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @west})
    panel = child!(desktop!(conn), "aqua-panel")
    _ = render(panel)

    # Made since the desktop loaded, as a send or a fire makes it.
    today = today!(me)
    fire!(me, today, "Morning brief")

    # Each count with the setup's External thread's unread line.
    wait_until(
      fn -> counts(panel) == {1, 1} end,
      5_000,
      "the post on today's thread counted"
    )

    # Midnight, as the person's day reads it: the next day's thread is
    # today's, and the day before's is counted at the list's foot.
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @east})
    next = today!(me)
    assert Date.after?(next.day, today.day)
    fire!(me, next, "Morning brief")
    fire!(me, next, "Evening brief")

    wait_until(
      fn -> says(panel, "daily") == today(me) <> ", 2 unread" end,
      5_000,
      "the next day's posts counted"
    )

    assert counts(panel) == {3, 1}

    assert has_element?(
             panel,
             ~s(#aqua-strip-earlier[aria-label="Earlier and archived, 1 unread"])
           )

    Cyfr.Test.Sandbox.end_views()
  end

  # The day the strip's first icon says is today.
  defp says_today?(panel, day),
    do: has_element?(panel, "#aqua-strip-thread-daily .aqua-strip-icon", to_string(day.day))

  test "the strip and the panel turn to the new day with nothing announced, the thread read staying",
       %{conn: conn, me: me} do
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @west})
    {panel, _html} = open_panel(desktop!(conn))
    before = Aqua.today(me)
    read = today!(me)
    assert says_today?(panel, before)
    refute has_element?(panel, "#aqua-panel-today")

    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @east})
    send(panel.pid, :day)

    assert says_today?(panel, Aqua.today(me))
    refute says_today?(panel, before)
    assert thread_of(child!(panel, "aqua-panel-pane")).id == read.id
    assert has_element?(panel, "#aqua-panel-today", "Today")

    Cyfr.Test.Sandbox.end_views()
  end

  # The third press's C5: one person's two screens in two zones, each with
  # Today's canvas. Midnight writes nothing, so the canvas of a screen that
  # stood open through it held its picture of the day before: the first
  # screen to see the date move tells every other.
  test "a day that turns with nothing written is told to every screen of the person's, in whatever zone each is",
       %{conn: conn, me: me} do
    instance = Arca.Test.SuiteBoot.instance()
    actor = Sanctum.Context.actor(me)

    # The app in the east, then the browser in the west: the person's day
    # is the last opened screen's, and both say it.
    app = child!(desktop!(put_connect_params(conn, %{"time_zone" => @east})), "aqua-panel")
    browser = child!(desktop!(put_connect_params(conn, %{"time_zone" => @west})), "aqua-panel")
    before = Aqua.today(me)
    {:ok, %{"time_zone" => @west}} = person_prefs(instance, me.user_id)
    wait_until(fn -> says_today?(app, before) end, 2_000, "the app's day, the browser's")
    assert says_today?(browser, before)

    # Midnight, as the person's day reads it: the date moves with nothing
    # written and nothing told.
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.cards(actor, "daily"))
    {:ok, user} = Sanctum.Tenancy.Users.get(instance, me.user_id)
    {:ok, _user} = Sanctum.Tenancy.Users.put_prefs(instance, user, %{"time_zone" => @east})
    after_midnight = Aqua.today(me)
    assert Date.after?(after_midnight, before)
    refute_received %Cyfr.Bus.Cards{kind: :reset}

    # The app looks at its clock and tells; the browser, which has not
    # looked, turns with it, and so does every canvas on the daily cards.
    send(app.pid, :day)
    assert_receive %Cyfr.Bus.Cards{kind: :reset, id: "daily"}, 2_000
    wait_until(fn -> says_today?(browser, after_midnight) end, 2_000, "the browser's new day")
    assert says_today?(app, after_midnight)
    refute says_today?(browser, before)

    {:ok, picture} = Cyfr.Providers.Cards.picture(me, "daily")
    assert %{title: title} = Enum.find(picture, &(&1.id == "daily" and &1.kind == "thread"))
    assert title == Date.to_iso8601(after_midnight)

    # A look that finds the day it holds tells nothing.
    send(browser.pid, :day)
    _ = render(browser)
    refute_receive %Cyfr.Bus.Cards{kind: :reset}, 200

    Cyfr.Test.Sandbox.end_views()
  end

  # Midnight as the person's day reads it, written and told to nobody.
  defp midnight!(me) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, user} = Sanctum.Tenancy.Users.get(instance, me.user_id)
    {:ok, _user} = Sanctum.Tenancy.Users.put_prefs(instance, user, %{"time_zone" => @east})
    Aqua.today(me)
  end

  # `panel` past midnight: today's row says the new day and nothing of the
  # wait the day before still holds.
  defp new_day_waits_on_nobody!(panel, day) do
    wait_until(fn -> says_today?(panel, day) end, 2_000, "the new day")
    # Its own look, which finds the day already turned, answered too.
    send(panel.pid, :day)
    _ = render(panel)
    refute says(panel, "daily") =~ "Needs you"
  end

  for {how, screens, turned} <- [
        {"as another screen's look at the clock tells it", 2, :told},
        {"as another thread is announced before its own look", 1, :announced},
        {"by its own look", 1, :looked}
      ] do
    test "a screen whose day turns #{how} leaves the wait of the day before with that day",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      conn = put_connect_params(conn, %{"time_zone" => @west})
      panels = for _ <- 1..unquote(screens), do: child!(settled_desktop!(conn), "aqua-panel")
      work = workspace!(me, "Trip")
      turn = Arca.Test.Room.start!(actor, Arca.Test.Room.person_turn!(actor, today!(me)))
      _card = Arca.Test.Room.card_of_step!(actor, turn)
      for panel <- panels, do: wait_until(fn -> says(panel, "daily") =~ "Needs you" end)

      day = midnight!(me)

      case unquote(turned) do
        :announced -> Aqua.ThreadList.changed(me, work.id)
        _look -> send(hd(panels).pid, :day)
      end

      for panel <- panels, do: new_day_waits_on_nobody!(panel, day)
      Cyfr.Test.Sandbox.end_views()
    end
  end

  defp person_prefs(instance, user_id) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(instance, user_id),
         do: {:ok, Sanctum.Tenancy.Users.prefs(user)}
  end

  # Place 39 (walk 22's presses): another screen of the person's moving
  # their zone moves this one's strip at once, as the canvas's heading
  # moves, never at the next half-minute's look at the clock.
  test "the strip turns to the new day as the person's zone moves, with no wait",
       %{conn: conn, me: me} do
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @west})
    {panel, _html} = open_panel(desktop!(conn))
    before = Aqua.today(me)
    assert says_today?(panel, before)

    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @east})
    after_move = Aqua.today(me)

    wait_until(fn -> says_today?(panel, after_move) end, 2_000, "the strip's new day")
    refute says_today?(panel, before)
    Cyfr.Test.Sandbox.end_views()
  end

  test "the button follows the person's day backwards: after a change of zone to an earlier date it counts that day's thread",
       %{conn: conn, me: me} do
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @east})
    view = desktop!(conn)
    panel = child!(view, "aqua-panel")
    _ = render(panel)

    # Two posts left unread on the eastern day.
    east = today!(me)
    fire!(me, east, "Morning brief")
    fire!(me, east, "Evening brief")

    # Each count with the setup's External thread's unread line.
    wait_until(
      fn -> counts(panel) == {2, 1} end,
      5_000,
      "the eastern day's two posts counted"
    )

    # The zone moves west, to an earlier date, and one post is delivered
    # to the day that is now current.
    :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @west})
    west = today!(me)
    assert Date.before?(west.day, east.day)
    fire!(me, west, "Weekly")

    wait_until(
      fn -> says(panel, "daily") == today(me) <> ", 1 unread" end,
      5_000,
      "the western day's one post counted, not the eastern day's two"
    )

    assert counts(panel) == {3, 1}

    assert has_element?(
             panel,
             ~s(#aqua-strip-earlier[aria-label="Earlier and archived, 2 unread"])
           )

    # Opened, the panel shows the day that is current now.
    {panel, _html} = open_panel(view)
    on_thread!(child!(panel, "aqua-panel-pane"), west.id)
    named!(panel, west)

    Cyfr.Test.Sandbox.end_views()
  end

  test "the panel's header follows a thread Aqua renames while it is shown", %{conn: conn, me: me} do
    workspace = workspace!(me, "Moon report")
    panel = child!(desktop!(conn), "aqua-panel")
    show!(panel, workspace.id)
    assert has_element?(panel, "#aqua-panel-day-name", "Moon report")

    {:ok, _} =
      Threads.update(Sanctum.Context.actor(me), workspace.id, %{title: "Moon landing sites"})

    Aqua.ThreadList.changed(me, workspace.id)

    wait_until(
      fn -> has_element?(panel, "#aqua-panel-day-name", "Moon landing sites") end,
      5_000,
      "the header to take the new title"
    )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a canvas's aqua setting opens the thread its ref names: an earlier day's or a crew member's, and a workspace thread's with its canvas shown",
       %{conn: conn, mine: mine, me: me} do
    actor = Sanctum.Context.actor(me)
    day = Aqua.today(me)
    {:ok, earlier} = Threads.daily(actor, Date.add(day, -5))
    {:ok, crew} = Threads.crew_thread(actor, earlier.id, "builder")

    desktop = desktop!(conn)
    panel = child!(desktop, "aqua-panel")
    refute has_element?(panel, "#aqua-panel-sheet")

    show!(panel, earlier.id)
    assert has_element?(panel, "#aqua-panel-sheet")
    named!(panel, earlier, earlier.title)

    show!(panel, crew.id)
    assert has_element?(panel, "#aqua-panel-day-name", "builder's thread")

    # Opened at a thread it names, the panel made no thread of today.
    assert {:error, :not_found} = Threads.day(actor, day)

    # A workspace thread is shown here and its canvas on the desktop; a
    # crew member's thread under one shows that canvas too.
    workspace = workspace!(me, "Moon report")
    {:ok, under} = Threads.crew_thread(actor, workspace.id, "builder")

    show!(panel, workspace.id)
    assert_push_event(desktop, "navigate", %{to: to, replace: true})
    assert to == address(mine, workspace)
    assert screen(desktop) == workspace.id
    assert has_element?(panel, "#aqua-panel-sheet")

    Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => "daily"})
    assert screen(desktop) == "daily"
    send(panel.pid, {:open, :aqua, under.id})
    render(panel)
    on_thread!(child!(panel, "aqua-panel-pane"), under.id)
    assert screen(desktop) == workspace.id
    assert has_element?(panel, "#aqua-panel-day-name", "builder's thread")

    # An id of no thread of the person's opens the thread shown, here the
    # workspace thread, the screen staying on it.
    other = test_user()
    theirs = Sanctum.Test.People.athanor!(other.user_id)

    {:ok, foreign} =
      Arca.Test.Days.thread(Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), theirs.id))

    send(panel.pid, {:open, :aqua, foreign.id})
    on_thread!(child!(panel, "aqua-panel-pane"), workspace.id)
    assert screen(desktop) == workspace.id

    Cyfr.Test.Sandbox.end_views()
  end

  describe "deleting a thread from its menu" do
    @delete ~s([id$="-menu"] button[phx-click="ask_delete"])

    test "work running in it ends with the delete, the thread goes, and the panel and another " <>
           "screen on it land on the blank slate today's thread is made from, with no error",
         %{conn: conn, mine: mine, me: me} do
      # The model is held mid-answer, so the turn runs until it is stopped.
      Cyfr.Test.ScriptedWorker.script([:hang])
      {panel, _html} = open_panel(desktop!(conn))
      {pane, today} = panel_thread(panel, me, "and you?")

      wait_until(
        fn -> length(model_requests()) == 1 end,
        30_000,
        "the panel's model to be called"
      )

      assert Runner.turn_running?(%{me | athanor_id: mine.id}, today.id)

      # Another screen of the person's, its panel on the same thread: kept
      # open from the first, or opened.
      other = child!(desktop!(conn), "aqua-panel")

      if is_nil(find_live_child(other, "aqua-panel-pane")),
        do: render_hook(other, "toggle", %{})

      other_pane = on_thread!(child!(other, "aqua-panel-pane"), today.id)
      render(pane)

      # Asked in the panel's own layer first, in the owner's words, saying
      # the work stops; the yes deletes it.
      pane |> element(@delete) |> render_click()
      render(panel)

      assert ask_card(panel, "system-layer-panel") == %{
               title: "Delete this thread?",
               sentence: "Work running in it stops, and it cannot be brought back.",
               label: "Delete"
             }

      assert {:ok, _} = Threads.get(Sanctum.Context.actor(me), today.id)
      answer_ask(panel, "system-layer-panel")
      render(pane)

      assert {:error, :not_found} = Threads.get(Sanctum.Context.actor(me), today.id)
      assert {:ok, []} = Aqua.Tape.open_turns(me, today.id)
      wait_until(fn -> not Runner.turn_running?(%{me | athanor_id: mine.id}, today.id) end)

      for {panel, pane} <- [{panel, pane}, {other, other_pane}] do
        wait_until(fn -> is_nil(thread_of(pane)) end)
        # The menu the delete was pressed in, or open on another screen,
        # closes where the panel lands: it shows another thread.
        refute subject(panel) == today.id
        assert has_element?(panel, "#aqua-panel-today", "Today")
        assert has_element?(panel, "#aqua-panel-day-name", "Aqua")
        assert :sys.get_state(pane.pid).socket.assigns.flash == %{}
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a crew member's thread goes alone and the panel lands on its room",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      today = today!(me)
      {:ok, explorer} = Threads.crew_thread(actor, today.id, "explorer")
      {:ok, room} = Threads.get(actor, today.id)
      {panel, _html} = open_panel(desktop!(conn))
      pane = show!(panel, explorer.id)

      pane |> element(@delete) |> render_click()
      render(panel)

      assert %{title: "Delete this thread?", label: "Delete"} =
               ask_card(panel, "system-layer-panel")

      assert {:ok, _} = Threads.get(actor, explorer.id)
      answer_ask(panel, "system-layer-panel")
      render(pane)

      assert {:error, :not_found} = Threads.get(actor, explorer.id)
      on_thread!(pane, today.id)
      assert subject(panel) == today.id
      assert {:ok, ^room} = Threads.get(actor, today.id)
      assert has_element?(panel, "#aqua-panel-day-name")

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the list and an External thread" do
    defp instance, do: Arca.Test.SuiteBoot.instance()

    defp named(person), do: Sanctum.Tenancy.Users.public_name(instance(), person.user_id)

    # The person's row of a shared thread, as their list reads it.
    defp listed_row(person, thread) do
      {:ok, rows} = Sanctum.SharedThreads.listed(instance(), person.user_id)
      Enum.find(rows, &(&1.id == thread.id))
    end

    defp read_seq(me, thread) do
      {:ok, %{read_seq: seq}} = Threads.get(Sanctum.Context.actor(me), thread.id)
      seq
    end

    defp cancel_ask(panel) do
      panel
      |> element(~s(#system-layer-panel button[phx-click="dismiss"]), "Cancel")
      |> render_click()

      render(panel)
    end

    test "under Aqua the strip lists Today and each workspace thread not archived, under Chats each chat, a pair by the other's name, each with its count; a press of each turns the panel and the screen",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      today = today!(me)
      going = workspace!(me, "Going")
      _post = finished!(me, going)
      shelved = workspace!(me, "Shelved")
      _post = finished!(me, shelved)
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), shelved.id)
      {:ok, pair} = Sanctum.SharedThreads.pair(instance(), user.user_id, other.user_id)
      fire!(me, today, "Morning brief")

      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")

      # Drawn with the panel closed.
      assert strip(panel) == ["daily", going.id]
      assert says(panel, "daily") == today(me) <> ", 1 unread"
      # A finished job unread holds its report and the post after it.
      assert says(panel, going.id) == "Going, 2 unread"

      chats!(panel)
      assert strip(panel) == [pair.id, team.id]
      assert says(panel, pair.id) == named(other)
      assert says(panel, team.id) == team.title <> ", 1 unread"
      refute has_element?(panel, "#aqua-panel-sheet")

      # Each press opens the panel on its thread, turns the screen, and the
      # strip marks it.
      pick_own!(panel, going)
      assert screen(desktop) == going.id
      on_thread!(child!(panel, "aqua-panel-pane"), going.id)
      assert marked(panel) == [going.id]

      pick_chat!(panel, team)
      external!(panel, team)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      assert marked(panel) == [team.id]

      pick_chat!(panel, pair)
      external!(panel, pair)
      assert has_element?(panel, "#aqua-panel-external-name", named(other))

      aqua!(panel)
      assert marked(panel) == []
      pick_own!(panel, :today)
      assert screen(desktop) == "daily"
      on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      assert marked(panel) == ["daily"]
      refute find_live_child(panel, "chat-thread-" <> pair.id)

      Cyfr.Test.Sandbox.end_views()
    end

    test "with the panel closed, a pick of an External row opens the panel on that thread's chat, which is read; closed again with it picked, its row opens it again",
         %{conn: conn, user: user, team: team} do
      panel = child!(desktop!(conn), "aqua-panel")
      refute has_element?(panel, "#aqua-panel-sheet")
      assert %{unread: 1} = listed_row(user, team)

      pick_chat!(panel, team)
      external!(panel, team)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      assert has_element?(panel, "#aqua-panel-ask-aqua", "Ask Aqua about this chat")
      menu = ~s(#aqua-panel-more[data-aqua-menu-toggle][aria-controls="shared-more"])

      assert has_element?(
               panel,
               menu <> ~s([aria-label="People and options for this chat"][aria-expanded="false"])
             )

      assert subject(panel) == team.id
      assert head_order(panel) == @head_order
      assert has_element?(panel, ~s(#aqua-strip-thread-#{team.id} button[aria-current="true"]))
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")

      panel |> element("#aqua-panel-close") |> render_click()
      refute has_element?(panel, "#aqua-panel-sheet")
      pick_chat!(panel, team)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      external!(panel, team)

      Cyfr.Test.Sandbox.end_views()
    end

    test "the row at the strip's foot unfolds what the list leaves out, earlier days and archived threads under Aqua and archived chats under Chats, and folds it again; a press on one opens it",
         %{conn: conn, me: me, user: user, team: team} do
      actor = Sanctum.Context.actor(me)
      today = today!(me)
      {:ok, earlier} = Threads.daily(actor, Date.add(today.day, -3))
      going = workspace!(me, "Going")
      shelved = workspace!(me, "Shelved")
      _post = finished!(me, shelved)
      {:ok, _} = Threads.archive(actor, shelved.id)

      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")
      foot = ~s(#aqua-strip-threads > li > #aqua-strip-earlier)

      assert has_element?(panel, foot <> "[aria-expanded=false]", "Earlier and archived")
      assert strip(panel) == ["daily", going.id]

      earlier!(panel)
      assert has_element?(panel, foot <> "[aria-expanded=true]")
      assert ["daily", listed | more] = strip(panel)
      assert listed == going.id
      assert Enum.sort(more) == Enum.sort([earlier.id, shelved.id])
      assert says(panel, earlier.id) == earlier.title
      assert says(panel, shelved.id) == "Shelved, 2 unread, Archived"

      panel |> press!("#aqua-strip-thread-#{shelved.id} button")
      on_thread!(child!(panel, "aqua-panel-pane"), shelved.id)
      assert screen(desktop) == shelved.id
      assert has_element?(panel, "#aqua-panel-day-name", "Shelved")
      assert marked(panel) == [shelved.id]

      # An earlier day stands on the daily canvas, under its own row.
      panel |> press!("#aqua-strip-thread-#{earlier.id} button")
      on_thread!(child!(panel, "aqua-panel-pane"), earlier.id)
      assert screen(desktop) == "daily"
      assert marked(panel) == [earlier.id]
      pick_own!(panel, :today)
      on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      assert marked(panel) == ["daily"]

      # Folded by the other tab too, whose own it then shows.
      chats!(panel)
      assert has_element?(panel, foot <> "[aria-expanded=false]", "Archived chats")
      earlier!(panel)
      assert strip(panel) == [team.id]
      assert has_element?(panel, "#aqua-strip-threads", "No archived chats.")
      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)

      wait_until(fn ->
        render(panel) && says(panel, team.id) == team.title <> ", 1 unread, Archived"
      end)

      earlier!(panel)
      assert strip(panel) == []

      Cyfr.Test.Sandbox.end_views()
    end

    # The unread numbers the strip's rows wear, summed, and the chosen
    # tab's.
    defp summed(panel) do
      html = panel |> render() |> LazyHTML.from_fragment()

      unread = fn at ->
        html
        |> LazyHTML.query(at <> " [data-unread]")
        |> LazyHTML.attribute("data-unread")
        |> Enum.sum_by(&String.to_integer/1)
      end

      {unread.("#aqua-strip-threads"), unread.("#aqua-strip-doors [aria-selected=true]")}
    end

    test "a tab's number is its rows' summed, those at its foot among them and counted once, on the foot's row folded and on their own unfolded, in every window; an earlier day read in one is read in both",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      today = today!(me)
      {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -2))
      fire!(me, earlier, "Weekly")
      fire!(me, today, "Morning brief")
      shelved = workspace!(me, "Shelved")
      _post = finished!(me, shelved)
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), shelved.id)
      says_foot = fn panel -> panel |> element("#aqua-strip-earlier") |> render() end

      [a, b] = panels = for _ <- 1..2, do: child!(settled_desktop!(conn), "aqua-panel")

      for panel <- panels do
        # The archived job's report and its post, beside the earlier day's.
        assert says_foot.(panel) =~ ~s(aria-label="Earlier and archived, 3 unread")
        assert summed(panel) == {4, 4}
        earlier!(panel)
        assert says_foot.(panel) =~ ~s(aria-label="Earlier and archived")
        refute says_foot.(panel) =~ "data-unread"
        assert summed(panel) == {4, 4}
      end

      press!(a, "#aqua-strip-thread-#{earlier.id} button")
      on_thread!(child!(a, "aqua-panel-pane"), earlier.id)

      for panel <- panels do
        wait_until(fn -> says(panel, earlier.id) == earlier.title end, 5_000, "the day read")
        assert summed(panel) == {3, 3}
      end

      # A post there counts again where it is not open, on its row and the
      # tab at once.
      render_click(a, "close", %{})
      fire!(me, earlier, "Weekly")
      wait_until(fn -> summed(b) == {4, 4} end, 5_000, "the post counted")

      # Folded, the row has the numbers of its rows, and what comes there
      # and is read elsewhere moves them; chats the same. The archived job
      # holds two of them, its report and the post after it.
      press!(b, "#aqua-strip-earlier")
      assert says_foot.(b) =~ "3 unread"
      assert summed(b) == {4, 4}
      fire!(me, earlier, "Weekly")
      wait_until(fn -> says_foot.(b) =~ "4 unread" end, 5_000, "the folded day's post counted")
      assert summed(b) == {5, 5}
      press!(a, "#aqua-strip-thread-#{earlier.id} button")
      wait_until(fn -> says_foot.(b) =~ "2 unread" end, 5_000, "the day read in the other window")
      assert summed(b) == {3, 3}

      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      wait_until(fn -> counts(b) == {3, 1} end, 5_000, "the archived chat on its tab")
      chats!(b)
      assert says_foot.(b) =~ ~s(aria-label="Archived chats, 1 unread")
      assert summed(b) == {1, 1}
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "two")
      wait_until(fn -> summed(b) == {2, 2} end, 5_000, "the archived chat's line counted")
      earlier!(b)
      assert summed(b) == {2, 2}

      Cyfr.Test.Sandbox.end_views()
    end

    test "Show older reaches every earlier day and archived thread, the latest first, counts those still out of sight, and gives the keyboard to the first it reveals",
         %{conn: conn, me: me, user: user} do
      today = today!(me)
      now = DateTime.utc_now()

      # 55 archived and 55 earlier days in one order of activity, each kind
      # past one page and both on each of the three, and the oldest of
      # either holds a post unread. That the list reaches past the store's
      # own window is `Aqua.ThreadListTest`'s.
      thread = fn n, fields ->
        at = DateTime.add(now, -n * 60, :second)

        Map.merge(
          %{
            id: Prima.UUID7.generate_id("thread"),
            athanor_id: me.athanor_id,
            kind: "workspace",
            workspace_state: nil,
            day: nil,
            title: "T",
            created_by: me.user_id,
            last_message_at: at,
            archived_at: nil,
            inserted_at: at,
            updated_at: at
          },
          fields
        )
      end

      work = for n <- 1..2, do: thread.(n, %{title: "Work #{n}", workspace_state: "done"})

      shelved =
        for n <- 1..55,
            do:
              thread.(2 * n + 1000, %{
                title: "Archived #{n}",
                workspace_state: "done",
                archived_at: now
              })

      days =
        for n <- 1..55 do
          day = Date.add(today.day, -n)
          thread.(2 * n + 1001, %{kind: "daily", day: day, title: Threads.day_title(day)})
        end

      for rows <- Enum.chunk_every(work ++ shelved ++ days, 100),
          do: Arca.Repo.insert_all(Arca.Schemas.Thread, rows)

      earlier = (shelved ++ days) |> Enum.sort_by(& &1.last_message_at, {:desc, DateTime})
      ids = Enum.map(earlier, & &1.id)

      for %{id: id} <- [List.last(shelved), List.last(days)] do
        Arca.Repo.insert_all(Arca.Schemas.Message, [
          %{
            id: Prima.UUID7.generate_id("msg"),
            thread_id: id,
            athanor_id: me.athanor_id,
            seq: 1,
            kind: "text",
            author: "aqua",
            sent_by: "agent",
            content: "Done.",
            inserted_at: now
          }
        ])
      end

      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")
      assert length(works(panel)) == 2

      assert has_element?(
               panel,
               ~s(#aqua-strip-earlier[aria-label="Earlier and archived, 2 unread"])
             )

      older = "#aqua-strip-older"
      listed = fn -> works(panel) -- Enum.map(work, & &1.id) end

      earlier!(panel)
      assert listed.() == Enum.take(ids, 50)

      pages =
        Enum.reduce_while(Stream.iterate(1, &(&1 + 1)), 1, fn _n, pages ->
          if has_element?(panel, older, "Show older") do
            assert has_element?(panel, ~s(#{older}[aria-label="Show older, 2 unread"]))
            assert summed(panel) == {2, 2}
            press!(panel, older)
            row = "aqua-strip-thread-#{Enum.at(ids, pages * 50)}"
            assert has_element?(panel, "##{row} button")
            assert_push_event(panel, "aqua:row", %{row: ^row})
            {:cont, pages + 1}
          else
            {:halt, pages}
          end
        end)

      assert pages == 3
      assert listed.() == ids
      assert summed(panel) == {2, 2}

      # The oldest of each opens.
      for %{id: id} <- [List.last(shelved), List.last(days)] do
        press!(panel, "#aqua-strip-thread-#{id} button")
        on_thread!(child!(panel, "aqua-panel-pane"), id)
        assert marked(panel) == [id]
      end

      # Chats page the same.
      chats =
        for n <- 1..51 do
          {:ok, chat} = Sanctum.SharedThreads.create(instance(), user.user_id, "Chat #{n}")
          {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, chat.id)
          chat.id
        end

      chats!(panel)
      kept = strip(panel)
      earlier!(panel)
      assert length(strip(panel) -- kept) == 50
      press!(panel, older)
      assert Enum.sort(strip(panel) -- kept) == Enum.sort(chats)
      refute has_element?(panel, older)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a chat the person archived is unfolded at the foot, said Archived, its new lines counted as they arrive, and brought back from its chat",
         %{conn: conn, user: user, other: other, team: team} do
      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "one")
      unread = listed_row(user, team).unread
      assert unread > 0
      {panel, _html} = open_panel(settled_desktop!(conn))
      chats!(panel)
      assert strip(panel) == []

      earlier!(panel)
      assert says(panel, team.id) == "#{team.title}, #{unread} unread, Archived"

      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "two")
      assert listed_row(user, team).unread == unread + 1

      wait_until(
        fn -> says(panel, team.id) =~ "#{unread + 1} unread" end,
        5_000,
        "the second line counted on the archived chat"
      )

      panel |> press!("#aqua-strip-thread-#{team.id} button")
      external!(panel, team)
      chat = child!(panel, "chat-thread-" <> team.id)
      chat |> element("#shared-unarchive", "Bring back") |> render_click()

      wait_until(
        fn -> says(panel, team.id) == team.title end,
        5_000,
        "brought back"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    test "with the panel closed, a workspace thread made and a daily card raised on another screen reach the list",
         %{conn: conn, me: me} do
      panel = child!(settled_desktop!(conn), "aqua-panel")
      refute has_element?(panel, "#aqua-panel-sheet")

      work = workspace!(me, "Made elsewhere")

      wait_until(
        fn -> has_element?(panel, "#aqua-strip-thread-#{work.id}", "Made elsewhere") end,
        5_000,
        "the workspace thread in the closed panel's list"
      )

      _card = daily_asks!(me, "Call Ana?")

      wait_until(
        fn -> says(panel, "daily") == today(me) <> ", Needs you" end,
        5_000,
        "Needs you on today's row of the strip"
      )

      refute has_element?(panel, "#aqua-panel-sheet")
      Cyfr.Test.Sandbox.end_views()
    end

    test "an earlier day a canvas shows is marked on its own row, and today's again on Today", %{
      conn: conn,
      me: me
    } do
      today = today!(me)
      {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -2))
      {panel, _html} = open_panel(desktop!(conn))
      assert marked(panel) == ["daily"]

      earlier!(panel)
      show!(panel, earlier.id)
      assert marked(panel) == [earlier.id]

      panel |> element("#aqua-panel-today") |> render_click()
      on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      assert marked(panel) == ["daily"]

      Cyfr.Test.Sandbox.end_views()
    end

    test "Ask Aqua about this chat shows today's thread with the chat named, told to the pane only then, the chat kept with its draft; Back to the chat returns, and Aqua is asked about none",
         %{conn: conn, me: me, team: team} do
      view = desktop!(conn)
      {panel, _html} = open_panel(view)
      pick_chat!(panel, team)
      external!(panel, team)

      # A pick shows the chat; the pane, on today's daily thread, stays
      # mounted under it, hidden, and is told of no chat.
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      assert tab(panel) == "chats"
      assert has_element?(panel, "#aqua-panel-ask-aqua", "Ask Aqua about this chat")
      refute has_element?(panel, "#aqua-panel-about")
      refute has_element?(panel, "#aqua-panel-to")
      assert has_element?(panel, ~s(div.hidden #aqua-panel-pane))
      refute has_element?(panel, ~s(#aqua-panel-chat.hidden))
      chat = child!(panel, "chat-thread-" <> team.id)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today!(me).id)
      assert room_of(panel) == nil
      refute has_element?(pane, ~s(p[id$="-read-room"]))

      chat |> element("#shared-input") |> render_change(%{"content" => "to the people"})
      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      assert_push_event(panel, "aqua:compose", %{})
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
      assert tab(panel) == "aqua"
      assert has_element?(panel, "#aqua-panel-about", "About #{team.title}")
      assert has_element?(panel, "#aqua-panel-about #aqua-panel-to-chat", "Back to the chat")
      refute has_element?(panel, "#aqua-panel-ask-aqua")
      assert has_element?(panel, ~s(#aqua-panel-chat.hidden))
      refute has_element?(panel, ~s(div.hidden #aqua-panel-pane))
      assert room_of(panel) == %{"shared_thread_id" => team.id, "title" => team.title}
      assert has_element?(pane, ~s(p[id$="-read-room"]))

      pane |> element("textarea[name=message]") |> render_change(%{"message" => "to Aqua"})
      panel |> element("#aqua-panel-to-chat") |> render_click()

      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      assert tab(panel) == "chats"
      refute has_element?(panel, "#aqua-panel-about")
      assert room_of(panel) == nil
      refute has_element?(pane, ~s(p[id$="-read-room"]))
      assert :sys.get_state(chat.pid).socket.assigns.input == "to the people"
      assert :sys.get_state(pane.pid).socket.assigns.input == "to Aqua"
      assert find_live_child(panel, "chat-thread-" <> team.id).pid == chat.pid

      # Asked of no chat, each press does nothing.
      pick_own!(panel, :today)
      render_click(panel, "ask_aqua", %{})
      render_click(panel, "to_chat", %{})
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
      refute has_element?(panel, "#aqua-panel-about")
      assert room_of(panel) == nil

      Cyfr.Test.Sandbox.end_views()
    end

    test "Ask Aqua about this chat, pressed after the person's day has turned under the open chat, shows the new day's thread",
         %{conn: conn, me: me, team: team} do
      :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @west})
      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      opened_on = today!(me)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), opened_on.id)

      # Midnight, as the person's day reads it, with the chat still open.
      :ok = Aqua.put_reading(Arca.Test.SuiteBoot.instance(), me.user_id, %{"time_zone" => @east})
      now = today!(me)
      assert Date.after?(now.day, opened_on.day)

      panel |> element("#aqua-panel-ask-aqua") |> render_click()

      on_thread!(pane, now.id)
      assert :sys.get_state(panel.pid).socket.assigns.thread.id == now.id
      assert has_element?(panel, "#aqua-panel-about", "About #{team.title}")
      assert room_of(panel) == %{"shared_thread_id" => team.id, "title" => team.title}
      # The thread shown is today's: nothing offers the way back to today.
      refute has_element?(panel, "#aqua-panel-today")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a pick the shell refuses leaves nothing waiting: the thread shown later opens no closed panel",
         %{conn: conn, user: user, other: other, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), other.user_id, "Second thread")

      {:ok, _added} =
        Sanctum.SharedThreads.add(instance(), other.user_id, second.id, user_id: user.user_id)

      view = desktop!(conn)
      panel = child!(view, "aqua-panel")

      # The team's chat on screen, the panel closed over it.
      pick_chat!(panel, team)
      external!(panel, team)
      panel |> element("#aqua-panel-close") |> render_click()
      refute has_element?(panel, "#aqua-panel-sheet")

      # The second picked; the person is taken out of it before the shell
      # reads the pick, which it refuses.
      chats!(panel)
      :ok = :sys.suspend(view.pid)
      panel |> element("#aqua-strip-thread-#{second.id} button") |> render_click()

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, second.id, user_id: user.user_id)

      :ok = :sys.resume(view.pid)
      render(view)
      render(panel)

      # Seated again, the screen comes to show it another way: the closed
      # panel stays closed.
      {:ok, _added} =
        Sanctum.SharedThreads.add(instance(), other.user_id, second.id, user_id: user.user_id)

      send(view.pid, {:show_thread, second.id})

      wait_until(
        fn ->
          render(panel) &&
            has_element?(panel, ~s(#aqua-strip-thread-#{second.id} button[aria-current="true"]))
        end,
        5_000,
        "the second shown"
      )

      refute has_element?(panel, "#aqua-panel-sheet")
      Cyfr.Test.Sandbox.end_views()
    end

    test "closed while its pick waits on the shell, the panel stays closed when the shell shows it",
         %{conn: conn, team: team} do
      view = desktop!(conn)
      {panel, _html} = open_panel(view)
      chats!(panel)

      :ok = :sys.suspend(view.pid)
      panel |> element("#aqua-strip-thread-#{team.id} button") |> render_click()
      panel |> element("#aqua-panel-close") |> render_click()
      :ok = :sys.resume(view.pid)

      wait_until(
        fn ->
          render(panel) &&
            has_element?(panel, ~s(#aqua-strip-thread-#{team.id} button[aria-current="true"]))
        end,
        5_000,
        "the pick shown"
      )

      refute has_element?(panel, "#aqua-panel-sheet")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a second chat picked as the pane mounts, and Aqua asked about it, is the chat the next send is asked beside",
         %{conn: conn, me: me, team: team, user: user} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Second thread")
      {:ok, _} = Sanctum.SharedThreads.post(instance(), user.user_id, second.id, "second words")

      view = desktop!(conn)
      panel = child!(view, "aqua-panel")

      # Picked with the panel closed, the panel opens on it and its pane
      # mounts on that room; the second pick follows at once.
      pick_chat!(panel, team)

      wait_until(
        fn -> render(panel) && has_element?(panel, "#aqua-panel-sheet") end,
        5_000,
        "the panel open on the pick"
      )

      pick_chat!(panel, second)
      external!(panel, second)
      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      pane = child!(panel, "aqua-panel-pane")

      Cyfr.Test.ScriptedWorker.script([model_reply("Noted.")])
      pane |> form("form", %{"message" => "what is there?"}) |> render_submit()
      settled_today!(me)

      [request] = model_requests()
      text = request_text(request)
      assert text =~ "asked beside the shared thread #{second.id};"
      refute text =~ team.id
      refute text =~ "second words"

      Cyfr.Test.Sandbox.end_views()
    end

    test "each view's read mark moves only while it is in sight: not the daily thread under the chat, not the chat under Aqua, neither under the hand's strip",
         %{conn: conn, me: me, team: team, user: user, other: other} do
      view = desktop!(conn)
      {panel, _html} = open_panel(view)
      today = today!(me)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      assert %{unread: 1} = listed_row(user, team)

      # The chat in sight: everything in it is read.
      pick_chat!(panel, team)
      external!(panel, team)
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")

      # A daily line lands while the chat shows: today stays unread.
      post = fire!(me, today, "Morning brief")
      wait_until(fn -> render(pane) =~ "Morning brief" end, 5_000, "the line in the pane")
      refute read_seq(me, today) == post.seq

      # Aqua asked about the chat brings it into sight; a chat line landing
      # there stays unread.
      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      wait_until(fn -> read_seq(me, today) == post.seq end, 5_000, "today read in sight")
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "are you there?")
      chat = child!(panel, "chat-thread-" <> team.id)
      wait_until(fn -> render(chat) =~ "are you there?" end, 5_000, "the line in the chat")
      render(panel)
      assert %{unread: 1} = listed_row(user, team)

      # In the hand the strip hides both: neither moves.
      screen!(panel, "hand")
      panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()
      assert has_element?(panel, ~s(#aqua-panel-root[data-showing="list"]))
      later = fire!(me, today, "Evening brief")
      wait_until(fn -> render(pane) =~ "Evening brief" end, 5_000, "the second line in the pane")
      render(panel)
      assert read_seq(me, today) == post.seq
      assert %{unread: 1} = listed_row(user, team)

      # Picked again, the chat comes into sight and is read.
      pick_chat!(panel, team)
      assert has_element?(panel, ~s(#aqua-panel-root[data-showing="thread"]))
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")
      refute read_seq(me, today) == later.seq

      Cyfr.Test.Sandbox.end_views()
    end

    # The walkthrough's hook turns the panel by the panel's own events
    # (`assets/js/system_layer/walkthrough.js`): `today`, which its Today
    # sends, for the message box, and the hand's `strip` and `side`.
    test "the walkthrough's way to the message box does what the person's press of Today does and nothing beside it, and its other ways read nothing",
         %{conn: conn, me: me, user: user} do
      actor = Sanctum.Context.actor(me)
      prefs = fn -> elem(Sanctum.Tenancy.Users.get(instance(), user.user_id), 1).prefs end
      panel = child!(settled_desktop!(conn, "hand"), "aqua-panel")
      before = prefs.()
      assert {:error, :not_found} = Threads.day(actor, Aqua.today(me))

      to_today = fn ->
        render_hook(panel, "today", %{})

        wait_until(
          fn -> render(panel) && has_element?(panel, "#aqua-panel-sheet[data-today]") end,
          5_000,
          "today's messages before the person"
        )
      end

      # The day's thread, with nothing in it, and nothing else kept.
      to_today.()
      {:ok, today} = Threads.day(actor, Aqua.today(me))
      assert Threads.messages(actor, today.id) == []
      assert [%{id: only}] = Threads.list(actor)
      assert only == today.id
      assert prefs.() == before

      # Another thread in the same panel is not today's, and its Today is
      # the same press.
      work = workspace!(me, "Travel notes")
      pick_own!(panel, work)
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      assert has_element?(panel, ~s(#aqua-panel-today[phx-click="today"]))
      assert has_element?(panel, "#aqua-panel-sheet")
      refute has_element?(panel, "#aqua-panel-sheet[data-today]")

      [%{target: box}] =
        for %{place: :messages} = step <- PrismWeb.SystemLayer.Walkthrough.steps("first"),
            do: step

      boxes = fn ->
        panel |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(box) |> Enum.count()
      end

      assert boxes.() == 0
      to_today.()
      assert boxes.() == 1

      # At the strip and at the canvas a post stays unread; before the
      # person it is read.
      render_hook(panel, "strip", %{})
      post = fire!(me, today, "Morning brief")
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      wait_until(fn -> render(pane) =~ "Morning brief" end, 5_000, "the line in the pane")
      render_hook(panel, "side", %{"side" => "canvas"})
      render_hook(panel, "strip", %{})
      render(panel)
      refute read_seq(me, today) == post.seq

      render_hook(panel, "today", %{})
      wait_until(fn -> read_seq(me, today) == post.seq end, 5_000, "today read in sight")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a page loaded in the hand at its strip marks nothing read, the panel open when it was left: today's post is read as its messages are turned to",
         %{conn: conn, me: me} do
      today = today!(me)
      work = workspace!(me, "Travel notes")
      post = fire!(me, today, "Morning brief")
      unread = read_seq(me, today)

      # Another thread opened, then back at the strip, with the panel open.
      panel = child!(settled_desktop!(conn, "hand"), "aqua-panel")
      pick_own!(panel, work)
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()

      # `/` loaded: the panel is open again before the page has said what
      # screen it is, and after.
      desktop = settled_desktop!(conn, nil)
      panel = child!(desktop, "aqua-panel")
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      render(pane)
      assert read_seq(me, today) == unread
      screen!(panel, "hand")
      render(pane)
      assert read_seq(me, today) == unread
      assert says(panel, "daily") =~ "1 unread"

      # Canvas is not Messages either.
      pick_own!(panel, work)
      panel |> element("#aqua-panel-sheet [phx-value-side=canvas]") |> render_click()
      assert read_seq(me, today) == unread

      panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()
      pick_own!(panel, :today)
      wait_until(fn -> read_seq(me, today) == post.seq end, 5_000, "today read in sight")
      Cyfr.Test.Sandbox.end_views()
    end

    test "nothing is read in a panel under a page of Prism's, or in a page the browser does not show, and all of it once it is before the person",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      today = today!(me)
      view = desktop!(conn)
      {panel, _html} = open_panel(view)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)

      settings = &render_hook(view, "page_shown", %{"path" => &1})

      away = [
        {fn -> settings.("/a/@me/settings") end, fn -> settings.("/a/@me") end},
        {fn -> screen!(panel, "desk", false) end, fn -> screen!(panel, "desk") end}
      ]

      for {leave, back} <- away do
        before = read_seq(me, today)
        leave.()
        render(panel)
        post = fire!(me, today, "Brief")
        wait_until(fn -> render(pane) =~ "m-#{post.id}" end, 5_000, "the line in the pane")
        assert read_seq(me, today) == before
        back.()
        wait_until(fn -> read_seq(me, today) == post.seq end, 5_000, "read once back")
      end

      # And a chat the same.
      pick_chat!(panel, team)
      external!(panel, team)
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")

      for {leave, back} <- away do
        leave.()
        render(panel)
        {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "hello?")
        chat = child!(panel, "chat-thread-" <> team.id)
        wait_until(fn -> render(chat) =~ "hello?" end, 5_000, "the line in the chat")
        render(panel)
        assert %{unread: 1} = listed_row(user, team)
        back.()

        wait_until(
          fn -> match?(%{unread: 0}, listed_row(user, team)) end,
          5_000,
          "read once back"
        )
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a chat opened from a workspace thread leaves today's posts unread, though the pane under it turns to today's",
         %{conn: conn, me: me, team: team} do
      today = today!(me)
      work = workspace!(me, "Travel notes")
      fire!(me, today, "Morning brief")
      unread = read_seq(me, today)

      panel = child!(settled_desktop!(conn), "aqua-panel")
      pick_own!(panel, work)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      pick_chat!(panel, team)
      external!(panel, team)
      on_thread!(pane, today.id)
      render(pane)
      assert read_seq(me, today) == unread
      Cyfr.Test.Sandbox.end_views()
    end

    test "a line posted while the chat is in sight is read as it lands and Chats' door counts none; with the panel closed a line counts again",
         %{conn: conn, user: user, other: other, team: team} do
      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")
      wait_until(fn -> render(panel) && counts(panel) == {0, 0} end)

      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "are you there?")
      chat = child!(panel, "chat-thread-" <> team.id)
      wait_until(fn -> render(chat) =~ "are you there?" end, 5_000, "the line in the chat")

      wait_until(
        fn -> match?(%{unread: 0}, listed_row(user, team)) end,
        5_000,
        "the line read as it landed"
      )

      render(panel)
      assert counts(panel) == {0, 0}
      assert has_element?(panel, "#aqua-strip-thread-#{team.id}")
      refute has_element?(panel, ~s(#aqua-strip-thread-#{team.id} [data-unread]))

      panel |> element("#aqua-panel-close") |> render_click()
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "still there?")

      wait_until(
        fn -> render(panel) && counts(panel) == {0, 1} end,
        5_000,
        "the closed panel's count"
      )

      assert %{unread: 1} = listed_row(user, team)
      Cyfr.Test.Sandbox.end_views()
    end

    test "Paste on an Aqua answer asked beside no chat, in a workspace thread and in an earlier day, names none whichever chat was picked last, offers every one, and lands in the one chosen with its credit",
         %{conn: conn, me: me, team: team, user: user} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Second thread")
      work = workspace!(me, "Moon report")
      post = finished!(me, work)

      view = desktop!(conn)
      panel = beside!(view, team)
      pick_chat!(panel, second)
      external!(panel, second)

      pick_own!(panel, work)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      line = ~s([id$="-m-#{post.id}"])

      refute has_element?(pane, ~s(#{line} div.justify-end > button[phx-click="ask_paste"]))
      assert has_element?(pane, ~s(#{line} details summary), "Paste to…")

      assert has_element?(
               pane,
               ~s(#{line} details button[phx-value-to="#{second.id}"]),
               "Second thread"
             )

      assert has_element?(pane, ~s(#{line} details button[phx-value-to="#{team.id}"]), team.title)

      pane |> element(~s(#{line} details button[phx-value-to="#{team.id}"])) |> render_click()
      render(panel)
      answer_ask(panel, "system-layer-panel")
      render(pane)
      {:ok, said} = Sanctum.SharedThreads.messages(instance(), user.user_id, team.id)
      copy = Enum.find(said, &(&1.content == "Done here"))
      assert copy.author == user.user_id

      {:ok, stored} =
        Arca.SharedMessages.get(Prima.Actor.system(instance()), team.id, user.user_id, copy.id)

      assert stored.payload["shared_agent"] == true
      {:ok, second_said} = Sanctum.SharedThreads.messages(instance(), user.user_id, second.id)
      refute Enum.any?(second_said, &(&1.content == "Done here"))

      # An earlier day's answer asked beside none names none either.
      actor = Sanctum.Context.actor(me)
      {:ok, earlier} = Threads.daily(actor, Date.add(today!(me).day, -1))
      said = said!(me, earlier, "An earlier answer")
      panel |> aqua!() |> earlier!() |> press!("#aqua-strip-thread-#{earlier.id} button")
      on_thread!(pane, earlier.id)
      earlier_line = ~s([id$="-m-#{said.id}"])

      refute has_element?(
               pane,
               ~s(#{earlier_line} div.justify-end > button[phx-click="ask_paste"])
             )

      assert has_element?(
               pane,
               ~s(#{earlier_line} details button[phx-value-to="#{second.id}"]),
               "Paste to Second thread"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    test "Delete in the pane and Leave in the chat each ask on the panel's layer, from the chat and from Aqua asked about it; Cancel changes nothing and the yes does the act",
         %{conn: conn, me: me, team: team, user: user} do
      actor = Sanctum.Context.actor(me)
      view = desktop!(conn)
      panel = beside!(view, team)
      today = today!(me)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), today.id)
      chat = child!(panel, "chat-thread-" <> team.id)
      delete = ~s([id$="-menu"] button[phx-click="ask_delete"])

      # Leave, from the chat.
      panel |> element("#aqua-panel-to-chat") |> render_click()
      chat |> element(~s([phx-click="ask_leave"])) |> render_click()
      render(panel)
      assert %{label: _leave} = ask_card(panel, "system-layer-panel")
      cancel_ask(panel)
      render(chat)
      assert ask_card(panel, "system-layer-panel") == nil
      assert {:ok, _} = Sanctum.SharedThreads.get(instance(), user.user_id, team.id)

      # Delete, from Aqua asked about the chat.
      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      pane |> element(delete) |> render_click()
      render(panel)
      assert %{title: "Delete this thread?"} = ask_card(panel, "system-layer-panel")
      cancel_ask(panel)
      render(pane)
      assert {:ok, _} = Threads.get(actor, today.id)

      pane |> element(delete) |> render_click()
      render(panel)
      answer_ask(panel, "system-layer-panel")
      render(pane)
      assert {:error, :not_found} = Threads.get(actor, today.id)

      panel |> element("#aqua-panel-to-chat") |> render_click()
      chat |> element(~s([phx-click="ask_leave"])) |> render_click()
      render(panel)
      answer_ask(panel, "system-layer-panel")

      # The yes goes on to the chat, whose leave takes the chat off the
      # panel: the test waits on the leave and the list, never on the chat
      # view, which may already be gone.
      wait_until(
        fn ->
          match?({:error, _}, Sanctum.SharedThreads.get(instance(), user.user_id, team.id))
        end,
        5_000,
        "the person left the thread"
      )

      wait_until(fn -> not has_element?(panel, "#aqua-strip-thread-#{team.id}") end)
      Cyfr.Test.Sandbox.end_views()
    end

    test "the chat's ask still open when the chat goes, its person taken out of the thread, goes with it",
         %{conn: conn, user: user, other: other, team: team} do
      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      chat = child!(panel, "chat-thread-" <> team.id)

      chat |> element(~s([phx-click="ask_leave"])) |> render_click()
      render(panel)
      assert %{label: _leave} = ask_card(panel, "system-layer-panel")

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

      wait_until(
        fn -> render(panel) =~ "You are no longer in that thread." end,
        5_000,
        "the thread the person was taken out of said"
      )

      wait_until(
        fn -> render(panel) && ask_card(panel, "system-layer-panel") == nil end,
        5_000,
        "the chat's ask gone with the chat"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # The hand shows the list or a thread, never both, so a refusal drawn in
    # the list is seen there only with the list showing.
    test "a chat gone meanwhile is refused beside the strip and opens nothing, and one that stands opens alone, both from a closed panel",
         %{conn: conn, team: team, user: user, other: other} do
      panel = child!(desktop!(conn), "aqua-panel")
      refute has_element?(panel, "#aqua-panel-sheet")
      send(panel.pid, {:open, :list, team.id})
      external!(panel, team)

      assert has_element?(
               panel,
               ~s(#aqua-panel-root[data-showing="thread"] #aqua-panel-sheet[data-to="chat"])
             )

      gone = child!(desktop!(conn), "aqua-panel")

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, team.id, user_id: user.user_id)

      send(gone.pid, {:open, :list, team.id})
      render(gone)
      assert has_element?(gone, "#aqua-panel-error", "That thread cannot be opened")
      refute find_live_child(gone, "chat-thread-" <> team.id)

      Cyfr.Test.Sandbox.end_views()
    end

    test "the shell opens the panel on one thread alone, on a chat and on Aqua asked about it, and with none named turns to the strip",
         %{conn: conn, me: me, team: team} do
      plans = workspace!(me, "Plans")
      panel = child!(desktop!(conn), "aqua-panel")

      # With no thread named, the strip, which the browser moves to.
      send(panel.pid, {:open, :list, nil})
      render(panel)
      assert_push_event(panel, "aqua:strip", %{})
      refute has_element?(panel, "#aqua-panel-sheet")

      # With a thread named, as Search names the one picked, that thread
      # alone: an External one here, one of the person's own at the end.
      send(panel.pid, {:open, :list, team.id})
      external!(panel, team)
      wait_until(fn -> has_element?(panel, ~s(#aqua-panel-root[data-showing="thread"])) end)

      send(panel.pid, {:open, :chat, team.id})
      external!(panel, team)
      wait_until(fn -> has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"])) end)

      send(panel.pid, {:open, :aqua, team.id})

      wait_until(fn ->
        render(panel) && has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
      end)

      # No ref: the External thread picked, on the tab asked.
      send(panel.pid, {:open, :chat, nil})

      wait_until(fn ->
        render(panel) && has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))
      end)

      send(panel.pid, {:open, :list, plans.id})

      wait_until(fn ->
        has_element?(panel, ~s(#aqua-panel-root[data-showing="thread"])) and
          has_element?(panel, "#aqua-panel-sheet", "Plans")
      end)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the strip of threads" do
    defp icon(panel, id, what \\ "button"),
      do: element(panel, ~s(#aqua-strip-thread-#{id} #{what}))

    defp letters(panel, id) do
      [text] =
        Regex.run(~r/class="aqua-strip-icon[^>]*>\s*(.*?)\s*</s, render(icon(panel, id)),
          capture: :all_but_first
        )

      text
    end

    test "today first, then threads by their latest message, and chats by theirs, which a message said moves up, the person's own too; each icon its letters, shape and tint",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      today = today!(me)
      report = workspace!(me, "Moon report")
      waiting = workspace!(me, "Penang")
      asks!(me, waiting)
      shelved = workspace!(me, "Shelved")
      _post = finished!(me, shelved)
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), shelved.id)
      {:ok, pair} = Sanctum.SharedThreads.pair(instance(), user.user_id, other.user_id)
      active_at!(report, 30)
      active_at!(waiting, 20)

      panel = child!(settled_desktop!(conn), "aqua-panel")
      tint = "." <> String.replace(PrismWeb.CoreComponents.tint(report.id), " ", ".")

      assert strip(panel) == ["daily", waiting.id, report.id]
      assert letters(panel, "daily") == to_string(today.day.day)
      assert letters(panel, report.id) == "MR"
      assert letters(panel, waiting.id) == "P"
      for id <- strip(panel), do: refute(has_element?(icon(panel, id, "[data-shape=people]")))
      assert has_element?(icon(panel, report.id, tint))

      # A post in the oldest moves its row up, counted.
      _post = finished!(me, report)
      wait_until(fn -> strip(panel) == ["daily", report.id, waiting.id] end)
      assert says(panel, report.id) == "Moon report, 2 unread"
      assert has_element?(icon(panel, report.id, tint))

      # The pair, with nothing said yet, stands by its making, after the
      # line the chat of the team holds.
      chats!(panel)
      assert strip(panel) == [pair.id, team.id]
      assert letters(panel, team.id) =~ ~r/^P\d$/
      for id <- strip(panel), do: assert(has_element?(icon(panel, id, "[data-shape=people]")))

      # The person's own line moves a chat up, and is new to no one here.
      {:ok, _} = Sanctum.SharedThreads.post(instance(), user.user_id, team.id, "there?")
      wait_until(fn -> strip(panel) == [team.id, pair.id] end)
      {:ok, _} = Sanctum.SharedThreads.post(instance(), user.user_id, pair.id, "there?")
      wait_until(fn -> strip(panel) == [pair.id, team.id] end)
      assert says(panel, pair.id) == named(other)

      Cyfr.Test.Sandbox.end_views()
    end

    test "both of a person's desktops follow a thread made, posted to, read, renamed, archived and left, and neither shows another person's",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      theirs = Sanctum.Test.People.athanor!(other.user_id)
      invisible = workspace!(%{me | athanor_id: theirs.id, user_id: other.user_id}, "Invisible")
      {:ok, group} = Sanctum.SharedThreads.create(instance(), other.user_id, "Team green")
      a = child!(settled_desktop!(conn), "aqua-panel")
      {b, _html} = open_panel(settled_desktop!(conn))
      panels = [a, b]
      both = fn check -> for p <- panels, do: wait_until(fn -> check.(p) end) end
      counted? = fn p, id, n -> has_element?(icon(p, id, "[data-unread='#{n}']")) end

      work = workspace!(me, "Mine")
      both.(&(work.id in strip(&1)))

      # New on both, and read on one it is read on the other.
      # A finished job: its report and the post after it.
      _post = finished!(me, work)
      both.(&counted?.(&1, work.id, 2))
      render_click(icon(b, work.id))
      both.(&(not counted?.(&1, work.id, 2)))
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), work.id)
      both.(&(strip(&1) == ["daily"]))
      for p <- panels, do: refute(invisible.id in strip(earlier!(p)))

      for p <- panels, do: chats!(p)
      for p <- panels, do: refute(group.id in strip(p))

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance(), other.user_id, group.id, user_id: user.user_id)

      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, group.id, "Morning")
      both.(&(strip(&1) == [group.id, team.id] and counted?.(&1, group.id, 1)))
      {:ok, _} = Sanctum.SharedThreads.rename(instance(), other.user_id, group.id, "Older team")
      both.(&(letters(&1, group.id) == "OT"))

      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, group.id, user_id: user.user_id)

      both.(&(strip(&1) == []))
      Cyfr.Test.Sandbox.end_views()
    end

    # The thread shown when it is deleted elsewhere, with the panel closed
    # and with it open.
    test "a thread deleted leaves the strip, the one picked too, and an archived one the rows unfolded at its foot",
         %{conn: conn, me: me} do
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")

      for open? <- [false, true] do
        work = workspace!(me, "Gone tomorrow")
        wait_until(fn -> work.id in strip(panel) end)
        pick_own!(panel, work)
        wait_until(fn -> screen(desktop) == work.id end)
        unless open?, do: panel |> element("#aqua-panel-close") |> render_click()

        assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(me, work.id)
        wait_until(fn -> screen(desktop) == "daily" end)
        wait_until(fn -> work.id not in strip(panel) end)
      end

      shelved = workspace!(me, "Shelved")
      _post = finished!(me, shelved)
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), shelved.id)
      earlier!(panel)
      wait_until(fn -> shelved.id in strip(panel) end)
      assert {:ok, _} = Cyfr.Test.Deletion.delete_thread(me, shelved.id)
      wait_until(fn -> shelved.id not in strip(panel) end)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a row pressed opens its thread and is the one marked; a waiting daily card counts on today's and is said",
         %{conn: conn, me: me, team: team} do
      today = today!(me)
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")
      open? = fn -> has_element?(panel, "#aqua-panel-sheet") end

      close = fn ->
        panel |> element("#aqua-panel-close") |> render_click()
        refute open?.()
      end

      assert marked(panel) == ["daily"]
      refute open?.()

      # Each from a closed panel, and the session keeps it open.
      pick_own!(panel, work)
      assert screen(desktop) == work.id
      assert marked(panel) == [work.id]
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      assert has_element?(child!(desktop!(conn), "aqua-panel"), "#aqua-panel-sheet")
      close.()

      pick_chat!(panel, team)
      external!(panel, team)
      assert marked(panel) == [team.id]
      close.()

      pick_own!(panel, :today)
      assert screen(desktop) == "daily"
      assert marked(panel) == ["daily"]
      on_thread!(child!(panel, "aqua-panel-pane"), today.id)

      assert says(panel, "daily") == today(me)
      daily_asks!(me, "Call Ana?")
      wait_until(fn -> says(panel, "daily") == today(me) <> ", Needs you" end)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a tab chooses what the strip lists and does nothing else, every thread of its kind and none of the other's; the one pressed last is the person's on every screen",
         %{conn: conn, me: me, team: team} do
      works = for n <- 1..30, do: workspace!(me, "Work #{n}").id
      panel = child!(settled_desktop!(conn), "aqua-panel")

      # Nothing of the panel's comes or goes with a tab, so the page's
      # patch moves no chat out of its place.
      parts = fn ->
        for part <-
              panel
              |> render()
              |> LazyHTML.from_fragment()
              |> LazyHTML.query("#aqua-panel-root > *"),
            do: LazyHTML.attribute(part, "id")
      end

      stood = parts.()
      assert tab(panel) == "aqua"
      assert Enum.sort(works(panel)) == Enum.sort(works)

      for _twice <- 1..2 do
        chats!(panel)
        assert tab(panel) == "chats"
        assert strip(panel) == [team.id]
        assert parts.() == stood
      end

      # Another screen of the person's begins at the tab they pressed last.
      again = child!(settled_desktop!(conn), "aqua-panel")
      assert tab(again) == "chats"
      assert strip(again) == [team.id]

      aqua!(panel)
      assert tab(panel) == "aqua"
      assert length(strip(panel)) == 31
      assert parts.() == stood
      assert tab(child!(settled_desktop!(conn), "aqua-panel")) == "aqua"

      Cyfr.Test.Sandbox.end_views()
    end

    test "a thread shown from elsewhere chooses its own tab, which is not kept as the person's",
         %{conn: conn, me: me, team: team} do
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")

      send(desktop.pid, {:show_thread, team.id})
      wait_until(fn -> render(panel) && tab(panel) == "chats" end)
      assert marked(panel) == [team.id]
      refute has_element?(panel, "#aqua-panel-sheet")
      assert tab(child!(settled_desktop!(conn), "aqua-panel")) == "aqua"

      # A press on the tab a thread chose is the person's own, and is kept.
      chats!(panel)
      assert tab(child!(settled_desktop!(conn), "aqua-panel")) == "chats"

      send(desktop.pid, {:show_thread, work.id})
      wait_until(fn -> render(panel) && tab(panel) == "aqua" end)
      assert marked(panel) == [work.id]

      Cyfr.Test.Sandbox.end_views()
    end

    test "the tab the person pressed holds across a reload with the panel open on today's thread, in both layouts; an address that names a thread chooses its own",
         %{conn: conn, me: me, team: team} do
      work = workspace!(me, "Moon report")

      for posture <- ["desk", "hand"] do
        panel = child!(settled_desktop!(conn, posture), "aqua-panel")
        pick_own!(panel, :today)
        assert has_element?(panel, "#aqua-panel-sheet")

        if posture == "hand",
          do: panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()

        chats!(panel)

        # `/` again.
        panel = child!(settled_desktop!(conn, posture), "aqua-panel")
        assert tab(panel) == "chats"
        assert strip(panel) == [team.id]

        for {thread, tab} <- [{work, "aqua"}, {team, "chats"}] do
          desktop = settled_desktop!(conn, nil)
          Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => thread.id})
          panel = child!(desktop, "aqua-panel")
          screen!(panel, posture)
          wait_until(fn -> render(panel) && marked(panel) == [thread.id] end)
          assert tab(panel) == tab
        end

        panel |> aqua!() |> chats!()
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "an address that names an archived thread or chat unfolds the strip's foot as far as its row, and one that names an active thread unfolds nothing",
         %{conn: conn, me: me, user: user, team: team} do
      now = DateTime.utc_now()

      shelved =
        for n <- 1..120 do
          at = DateTime.add(now, -n * 60, :second)

          %{
            id: Prima.UUID7.generate_id("thread"),
            athanor_id: me.athanor_id,
            kind: "workspace",
            workspace_state: "done",
            title: "Archived #{n}",
            created_by: me.user_id,
            last_message_at: at,
            archived_at: now,
            inserted_at: at,
            updated_at: at
          }
        end

      Arca.Repo.insert_all(Arca.Schemas.Thread, shelved)
      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      work = workspace!(me, "Moon report")

      for {id, open?} <- [
            {List.last(shelved).id, true},
            {team.id, true},
            {work.id, false}
          ] do
        desktop = settled_desktop!(conn)
        Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => id})
        panel = child!(desktop, "aqua-panel")
        wait_until(fn -> render(panel) && marked(panel) == [id] end, 5_000, "the row of #{id}")
        assert has_element?(panel, "#aqua-strip-earlier[aria-expanded=#{open?}]")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a row's number and a tab's stand side by side, what is at work first, each up to nine and then 9+, and none at none",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      for n <- 1..2, do: at_work!(me, workspace!(me, "Work #{n}"))
      fire!(me, today!(me), "Morning brief")
      panel = child!(settled_desktop!(conn), "aqua-panel")

      numbers = fn at ->
        panel
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(at <> " .aqua-strip-counts > span")
        |> Enum.map(&{LazyHTML.attribute(&1, "class"), LazyHTML.text(&1)})
      end

      working = &{["aqua-strip-working"], &1}
      unread = &{["aqua-strip-unread"], &1}

      # A tab sums its rows: two threads at work, and today's post.
      assert numbers.("#aqua-panel-button") == [working.("2"), unread.("1")]
      assert has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua, 2 working, 1 unread"]))
      assert numbers.("#aqua-strip-thread-daily") == [unread.("1")]
      [first | _] = works(panel)
      assert numbers.("#aqua-strip-thread-#{first}") == [working.("1")]

      # The team's chat holds one line already.
      for n <- 2..9, do: Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "#{n}")
      chats!(panel)
      wait_until(fn -> numbers.("#aqua-strip-thread-#{team.id}") == [unread.("9")] end)
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "ten")
      wait_until(fn -> numbers.("#aqua-strip-thread-#{team.id}") == [unread.("9+")] end)
      assert numbers.("#aqua-strip-chats") == [unread.("9+")]
      assert says(panel, team.id) == team.title <> ", 10 unread"

      :ok = Sanctum.SharedThreads.mark_read(instance(), user.user_id, team.id)
      wait_until(fn -> numbers.("#aqua-strip-chats") == [] end)

      Cyfr.Test.Sandbox.end_views()
    end

    # Tags as the person gives them to a workspace thread (`thread.tags`).
    defp tag!(me, thread, tags) do
      assert {:ok, _tagged} =
               Sanctum.Gate.call_external("thread", %{me | origin: :interactive}, %{
                 "action" => "tags",
                 "thread" => thread.id,
                 "tags" => tags
               })
    end

    # The list as it is drawn: each row's id with no tag, and each heading's
    # name with whether it is open and the ids under it.
    defp listed(panel) do
      items =
        panel
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#aqua-strip-threads > li:not(:has(#aqua-strip-earlier))")

      for item <- items do
        case LazyHTML.query(item, "button[phx-value-tag][phx-click=fold]") do
          heading ->
            if Enum.empty?(heading) do
              [id] = LazyHTML.attribute(LazyHTML.query(item, "button"), "phx-value-id")
              id
            else
              [tag] = LazyHTML.attribute(heading, "phx-value-tag")
              [open] = LazyHTML.attribute(heading, "aria-expanded")

              {tag, open == "true",
               LazyHTML.attribute(LazyHTML.query(item, "ul button"), "phx-value-id")}
            end
        end
      end
    end

    defp heading(tag, what \\ "fold"),
      do: ~s(#aqua-strip-threads button[phx-click="#{what}"][phx-value-tag="#{tag}"])

    defp heading_says(panel, tag, what \\ "fold") do
      [words] =
        panel
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(heading(tag, what))
        |> LazyHTML.attribute("aria-label")

      words
    end

    test "a tag given anywhere is a heading with its thread under it on the open page, in alphabetical order after the threads with none, and the last thread losing it takes it away",
         %{conn: conn, me: me} do
      [boxes, kyoto, notes] = for title <- ["Boxes", "Kyoto", "Notes"], do: workspace!(me, title)
      for {thread, ago} <- [{boxes, 3}, {kyoto, 2}, {notes, 1}], do: active_at!(thread, ago)
      panel = child!(settled_desktop!(conn), "aqua-panel")
      assert listed(panel) == ["daily", notes.id, kyoto.id, boxes.id]

      tag!(me, boxes, ["travel", "Énergie", "Home"])
      tag!(me, kyoto, ["travel"])

      wait_until(fn ->
        listed(panel) == [
          "daily",
          notes.id,
          {"énergie", true, [boxes.id]},
          {"home", true, [boxes.id]},
          {"travel", true, [kyoto.id, boxes.id]}
        ]
      end)

      # Aqua's own word for it, as a turn of hers gives it.
      {:ok, _} =
        Arca.ThreadStorage.change_workspace(Sanctum.Context.actor(me), boxes.id, %{tags: ["home"]})

      wait_until(fn -> {"travel", true, [kyoto.id]} in listed(panel) end)
      tag!(me, kyoto, [])

      wait_until(fn ->
        listed(panel) == ["daily", notes.id, kyoto.id, {"home", true, [boxes.id]}]
      end)

      # Archived, it is at the list's foot and under no heading.
      _post = finished!(me, boxes)
      {:ok, _} = Threads.archive(Sanctum.Context.actor(me), boxes.id)
      wait_until(fn -> listed(panel) == ["daily", notes.id, kyoto.id] end)
      panel |> element("#aqua-strip-earlier") |> render_click()
      assert has_element?(panel, "#aqua-strip-thread-#{boxes.id}", "Boxes")
      refute has_element?(panel, ".aqua-strip-heading")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a thread stands at each of its tags with its numbers, counted once on the tab, summed on a folded heading, and read it is read at every one",
         %{conn: conn, me: me} do
      boxes = workspace!(me, "Boxes")
      post = finished!(me, boxes)
      kyoto = workspace!(me, "Kyoto")
      _turn = at_work!(me, kyoto)
      tag!(me, boxes, ["travel", "home"])
      tag!(me, kyoto, ["travel"])
      panel = child!(settled_desktop!(conn), "aqua-panel")

      rows = fn ->
        panel
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-strip-threads button[phx-value-id="#{boxes.id}"]))
        |> LazyHTML.attribute("aria-label")
      end

      # A finished job unread holds its report and the post after it.
      assert rows.() == ["Boxes, 2 unread", "Boxes, 2 unread"]
      tab = ~s(#aqua-panel-button[aria-label="Aqua, 1 working, 2 unread"])
      assert has_element?(panel, tab)

      # Open, a heading says its name alone, its rows having the numbers.
      assert heading_says(panel, "travel") == "travel"
      refute has_element?(panel, heading("travel") <> " .aqua-strip-counts")
      panel |> element(heading("travel")) |> render_click()
      assert heading_says(panel, "travel") == "travel, 1 working, 2 unread"
      assert {"travel", false, []} in listed(panel)
      assert has_element?(panel, heading("travel") <> ~s( [data-working="1"][data-unread="2"]))
      assert rows.() == ["Boxes, 2 unread"]
      assert has_element?(panel, tab)

      :ok = Aqua.mark_read(me, boxes.id, post.seq)
      wait_until(fn -> rows.() == ["Boxes"] end)
      assert heading_says(panel, "travel") == "travel, 1 working"
      assert has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua, 1 working"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a heading lists seven, then the rest as asked, their numbers on the row that asks, and what is folded or asked for is the person's own",
         %{conn: conn, me: me, user: user} do
      works = for n <- 1..9, do: workspace!(me, "Trip #{n}")
      for {work, n} <- Enum.with_index(works, 1), do: active_at!(work, n)
      for work <- Enum.drop(works, 7), do: at_work!(me, work)
      for {work, n} <- Enum.with_index(works, 1), do: active_at!(work, n)
      for work <- works, do: tag!(me, work, ["travel"])
      alone = workspace!(me, "Alone")
      tag!(me, alone, ["home"])
      ids = Enum.map(works, & &1.id)
      panel = child!(settled_desktop!(conn), "aqua-panel")

      under = fn panel, tag -> for {^tag, true, ids} <- listed(panel), do: ids end
      assert under.(panel, "travel") == [Enum.take(ids, 7)]
      assert has_element?(panel, heading("travel", "more"), "Show more")
      assert heading_says(panel, "travel", "more") == "Show more in travel, 2 working"
      refute has_element?(panel, heading("home", "more"))

      panel |> element(heading("travel", "more")) |> render_click()
      assert under.(panel, "travel") == [ids]
      assert heading_says(panel, "travel", "more") == "Show fewer in travel"
      panel |> element(heading("home")) |> render_click()
      assert {"home", false, []} in listed(panel)

      # A page opened now, or opened again, finds both as they were left.
      again = child!(settled_desktop!(conn), "aqua-panel")
      assert listed(again) == listed(panel)

      # What is chosen no more is kept no more.
      again |> element(heading("home")) |> render_click()
      again |> element(heading("travel", "more")) |> render_click()
      assert chosen(user) == []

      Cyfr.Test.Sandbox.end_views()
    end

    # What the person's preferences keep of the headings.
    defp chosen(user) do
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), user.user_id)

      row
      |> Sanctum.Tenancy.Users.prefs()
      |> Enum.filter(fn {key, _value} -> key =~ ~r/^panel_(folded|more)/ end)
      |> Enum.sort()
    end

    test "Show more gives the keyboard to the first thread it reveals, and Show fewer to the last that stays",
         %{conn: conn, me: me} do
      works = for n <- 1..9, do: workspace!(me, "Trip #{n}")
      for {work, n} <- Enum.with_index(works, 1), do: active_at!(work, n)
      for work <- works, do: tag!(me, work, ["travel"])
      panel = child!(settled_desktop!(conn), "aqua-panel")

      for at <- [7, 6] do
        row =
          "aqua-strip-tag-#{Base.encode16("travel", case: :lower)}-thread-#{Enum.at(works, at).id}"

        panel |> element(heading("travel", "more")) |> render_click()
        assert has_element?(panel, "##{row} button")
        assert_push_event(panel, "aqua:row", %{row: ^row})
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a choice about a tag ends with the tag, on every page that is open and in what is kept, and one that comes back begins open",
         %{conn: conn, me: me, user: user} do
      works = for n <- 1..8, do: workspace!(me, "Trip #{n}")
      for {work, n} <- Enum.with_index(works, 1), do: active_at!(work, n)
      ids = Enum.map(works, & &1.id)
      tag_all! = fn tags -> for work <- works, do: tag!(me, work, tags) end
      tag_all!.(["travel"])

      # Both are open before anything is chosen, so the second holds no
      # choice of the first's.
      [panel, other] = for _ <- 1..2, do: child!(settled_desktop!(conn), "aqua-panel")
      begun = ["daily", {"travel", true, Enum.take(ids, 7)}]

      # Listed whole, then folded too; the tag goes, and comes back.
      for what <- ["more", "fold"] do
        panel |> element(heading("travel", what)) |> render_click()
        assert [_ | _] = chosen(user)
        tag_all!.([])

        for page <- [panel, other],
            do: wait_until(fn -> not has_element?(page, ".aqua-strip-heading") end)

        assert chosen(user) == []
        tag_all!.(["travel"])
        fresh = child!(settled_desktop!(conn), "aqua-panel")
        for page <- [panel, other, fresh], do: wait_until(fn -> listed(page) == begun end)
      end

      # Chosen in a page that is gone, and the tag gone from the one that
      # stays and never knew of it.
      panel |> element(heading("travel")) |> render_click()
      GenServer.stop(panel.pid)
      tag_all!.([])
      wait_until(fn -> render(other) && chosen(user) == [] end)

      Cyfr.Test.Sandbox.end_views()
    end

    test "two windows that fold two headings at the same moment both keep their own",
         %{conn: conn, me: me} do
      pairs = for n <- 1..10, do: {"left#{n}", "right#{n}"}
      for {left, right} <- pairs, do: tag!(me, workspace!(me, "Of #{left}"), [left, right])
      [one, two] = for _ <- 1..2, do: child!(settled_desktop!(conn), "aqua-panel")

      for {left, right} <- pairs do
        [{one, left}, {two, right}]
        |> Enum.map(fn {page, tag} ->
          Task.async(fn -> page |> element(heading(tag)) |> render_click() end)
        end)
        |> Task.await_many()
      end

      fresh = child!(settled_desktop!(conn), "aqua-panel")
      assert ["daily" | headings] = listed(fresh)
      assert length(headings) == 20
      assert for({tag, true, _rows} <- headings, do: tag) == []

      Cyfr.Test.Sandbox.end_views()
    end

    test "a heading folded or listed whole is so on the person's other screen as it is done, whose tab stays",
         %{conn: conn, me: me} do
      works = for n <- 1..9, do: workspace!(me, "Trip #{n}")
      for work <- works, do: tag!(me, work, ["travel"])
      [one, two] = for _ <- 1..2, do: child!(settled_desktop!(conn), "aqua-panel")

      one |> element(heading("travel", "more")) |> render_click()
      wait_until(fn -> heading_says(two, "travel", "more") == "Show fewer in travel" end)
      one |> element(heading("travel")) |> render_click()
      wait_until(fn -> {"travel", false, []} in listed(two) end)

      chats!(one)
      two |> element(heading("travel")) |> render_click()
      wait_until(fn -> render(one) && :sys.get_state(one.pid).socket.assigns.folded == [] end)
      assert has_element?(one, ~s(#aqua-strip-chats[aria-selected="true"]))
      assert has_element?(two, ~s(#aqua-panel-button[aria-selected="true"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a day of another month wears its month, and one of this month its number alone",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      today = today!(me).day
      first = Date.beginning_of_month(today)
      {:ok, before} = Threads.daily(actor, Date.add(first, -1))
      {:ok, last_year} = Threads.daily(actor, Date.shift(first, year: -1))
      same = if today == first, do: [], else: [elem(Threads.daily(actor, first), 1)]
      panel = child!(settled_desktop!(conn), "aqua-panel")
      earlier!(panel)

      month = fn day ->
        panel
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#aqua-strip-thread-#{day.id} .aqua-strip-icon > span")
        |> Enum.map(&LazyHTML.text/1)
      end

      assert month.(before) == [Calendar.strftime(before.day, "%b")]
      assert month.(last_year) == [Calendar.strftime(last_year.day, "%b")]
      for day <- same, do: assert(month.(day) == [])
      assert month.(%{id: "daily"}) == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "headings stand as a person reads them, accents and all", %{conn: conn, me: me} do
      tag!(me, workspace!(me, "One"), ["fjord", "europe", "école", "ecole", "zebra", "élan"])
      panel = child!(settled_desktop!(conn), "aqua-panel")
      assert ["daily" | headings] = listed(panel)
      assert Enum.map(headings, &elem(&1, 0)) == ~w(ecole école élan europe fjord zebra)
      Cyfr.Test.Sandbox.end_views()
    end

    test "the heading over the thread on screen wears its mark only while no row of it is drawn",
         %{conn: conn, me: me} do
      boxes = workspace!(me, "Boxes")
      tag!(me, boxes, ["travel", "home"])
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")
      send(desktop.pid, {:show_thread, boxes.id})
      marks = fn tag -> has_element?(panel, heading(tag) <> ~s([aria-current="true"])) end
      at = ~s(#aqua-strip-threads[data-shown="#{boxes.id}"])
      wait_until(fn -> render(panel) && has_element?(panel, at) end)
      refute marks.("home") or marks.("travel")

      panel |> element(heading("home")) |> render_click()
      refute marks.("home") or marks.("travel")
      panel |> element(heading("travel")) |> render_click()
      assert marks.("home") and marks.("travel")
      panel |> element(heading("home")) |> render_click()
      refute marks.("home") or marks.("travel")

      Cyfr.Test.Sandbox.end_views()
    end

    test "today's row counts a turn at work in it while it runs", %{conn: conn, me: me} do
      # The turn's model is held before it answers, so the turn is at work
      # for as long as the case looks at it, and then ends by itself.
      Cyfr.Test.ScriptedWorker.script([{:hold, self()}, model_reply("A walk.")])
      {panel, _html} = open_panel(settled_desktop!(conn))
      assert says(panel, "daily") == today(me)

      panel_thread(panel, me, "what is on?")
      assert_receive {:scripted_probe, player, _execution}, 30_000
      wait_until(fn -> says(panel, "daily") == today(me) <> ", 1 working" end, 30_000)
      assert has_element?(panel, ~s(#aqua-panel-button[aria-label="Aqua, 1 working"]))

      send(player, :continue)
      wait_until(fn -> says(panel, "daily") == today(me) end, 30_000)
      settled_today!(me)

      Cyfr.Test.Sandbox.end_views()
    end

    test "in the hand the strip is the first screen, a row opens its messages, the switch turns to the canvas and back, and either head's way back is to the strip",
         %{conn: conn, me: me} do
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")

      shows = fn ->
        {has_element?(panel, ~s(#aqua-panel-root[data-showing="list"])), open?(panel)}
      end

      screen!(panel, "hand")
      assert shows.() == {true, false}

      pick_own!(panel, work)
      assert shows.() == {false, true}
      assert has_element?(panel, "#aqua-panel-sheet [aria-pressed=true]", "Messages")
      assert head_order(panel) -- ["aqua-panel-today"] == @head_order

      panel |> element("#aqua-panel-sheet [phx-value-side=canvas]") |> render_click()
      assert shows.() == {false, false}
      assert has_element?(panel, "#aqua-panel-sheet", "Moon report")
      assert has_element?(panel, "#aqua-panel-sheet [aria-pressed=true]", "Canvas")

      panel |> element("#aqua-panel-sheet [phx-value-side=messages]") |> render_click()
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      assert shows.() == {false, true}

      for side <- ["messages", "canvas"] do
        if side == "canvas" do
          pick_own!(panel, work)
          panel |> element("#aqua-panel-sheet [phx-value-side=canvas]") |> render_click()
        end

        panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()
        assert_push_event(panel, "aqua:strip", %{})
        assert has_element?(panel, ~s(#aqua-panel-root[data-showing="list"]))
      end

      # A thread shown from elsewhere comes before the person, on its
      # messages; a tincture opened, the canvas it stands on.
      send(desktop.pid, {:show_thread, "daily"})
      wait_until(fn -> render(panel) && shows.() == {false, true} end)
      send(panel.pid, :canvas)
      render(panel)
      assert shows.() == {false, false}

      Cyfr.Test.Sandbox.end_views()
    end

    test "in the hand the head is the same over Messages and over Canvas, an earlier day's under that day and one of two chats of a title told apart",
         %{conn: conn, me: me, user: user, team: team} do
      today = today!(me)
      {:ok, earlier} = Threads.daily(Sanctum.Context.actor(me), Date.add(today.day, -2))
      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)
      panel = child!(settled_desktop!(conn, "hand"), "aqua-panel")

      work = workspace!(me, "Moon report")
      {:ok, crew} = Threads.crew_thread(Sanctum.Context.actor(me), work.id, "explorer")

      canvas = fn ->
        {name, buttons} = over = head(panel)
        assert buttons == @head_order
        panel |> element("#aqua-panel-sheet [phx-value-side=canvas]") |> render_click()
        refute open?(panel)
        refute find_live_child(panel, "aqua-panel-pane")
        assert head(panel) == over
        name
      end

      messages = fn ->
        panel |> element("#aqua-panel-sheet [phx-value-side=messages]") |> render_click()
      end

      strip = fn ->
        panel |> element("#aqua-panel-sheet [data-test=to-strip]") |> render_click()
      end

      pick_own!(panel, work)
      assert canvas.() == "Moon report"
      messages.()
      show!(panel, crew.id)
      assert canvas.() == "explorer's thread"
      messages.()
      on_thread!(child!(panel, "aqua-panel-pane"), crew.id)
      strip.()

      earlier!(panel)
      press!(panel, "#aqua-strip-thread-#{earlier.id} button")
      on_thread!(child!(panel, "aqua-panel-pane"), earlier.id)
      # The day its menu's acts are for.
      assert canvas.() == earlier.title
      render_hook(panel, "menu", %{})
      assert elem(head(panel), 0) == earlier.title
      pane = on_thread!(child!(panel, "aqua-panel-pane"), earlier.id)
      assert has_element?(pane, ~s([phx-click="archive"][phx-value-thread="#{earlier.id}"]))
      messages.()
      on_thread!(child!(panel, "aqua-panel-pane"), earlier.id)
      strip.()
      assert marked(panel) == [earlier.id]

      chats!(panel)
      earlier!(panel)
      press!(panel, "#aqua-strip-thread-#{team.id} button")
      external!(panel, team)
      assert canvas.() == team.title
      messages.()

      # With another chat of its title, what tells the two apart stays too.
      {:ok, twin} = Sanctum.SharedThreads.create(instance(), user.user_id, team.title)
      {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance(), user.user_id, twin.id)
      assert name != team.title
      wait_until(fn -> render(panel) && has_element?(panel, "#aqua-strip-thread-#{twin.id}") end)
      strip.()
      pick_chat!(panel, twin)
      wait_until(fn -> render(panel) && subject(panel) == twin.id end)
      assert canvas.() == name
      messages.()
      strip.()
      earlier!(panel)
      press!(panel, "#aqua-strip-thread-#{team.id} button")
      external!(panel, team)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="chat"]))

      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      assert canvas.() == "Aqua"
      messages.()
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
      assert has_element?(panel, "#aqua-panel-about", team.title)

      Cyfr.Test.Sandbox.end_views()
    end

    test "the menu's button over the hand's canvas brings the thread's own menu there, a chat's as a chat's, with the panel still closed and nothing read, and the strip puts it away",
         %{conn: conn, me: me, user: user, other: other, team: team} do
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn, "hand")
      panel = child!(desktop, "aqua-panel")
      side = &(panel |> element("#aqua-panel-sheet [phx-value-side=#{&1}]") |> render_click())

      pick_own!(panel, work)
      side.("canvas")
      refute find_live_child(panel, "aqua-panel-pane")
      render_hook(panel, "menu", %{})
      pane = on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      act = ~s(#aqua-panel-pane-menu [phx-click="archive"][phx-value-thread="#{work.id}"])
      assert has_element?(pane, act <> "[data-menu-act]")
      refute open?(panel)
      assert subject(panel) == work.id
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-side="canvas"]))

      # What lands stays unread, as on any canvas.
      post = finished!(me, work)
      wait_until(fn -> render(pane) =~ post.content end, 5_000, "the post in the pane")
      refute read_seq(me, work) == post.seq

      # Its act is done from here, and what comes to the screen has its menu.
      pane |> element(act) |> render_click()

      assert %{archived_at: %DateTime{}} =
               elem(Threads.get(Sanctum.Context.actor(me), work.id), 1)

      today = today!(me)
      send(desktop.pid, {:show_thread, "daily"})
      wait_until(fn -> render(panel) && subject(panel) == today.id end)
      on_thread!(pane, today.id)
      refute open?(panel)

      # The same views, seen: Messages.
      side.("messages")
      assert open?(panel)
      assert child!(panel, "aqua-panel-pane").pid == pane.pid

      # A chat's, unread while its menu is open.
      pick_chat!(panel |> to_strip!(), team)
      external!(panel, team)
      wait_until(fn -> match?(%{unread: 0}, listed_row(user, team)) end, 5_000, "the chat read")
      side.("canvas")
      render_hook(panel, "menu", %{})
      chat = child!(panel, "chat-thread-" <> team.id)
      assert has_element?(chat, "#shared-more #shared-archive[data-menu-act]")
      assert has_element?(panel, ~s(#aqua-panel-more[aria-controls="shared-more"]))
      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "there?")
      wait_until(fn -> render(chat) =~ "there?" end, 5_000, "the line in the chat")
      assert %{unread: 1} = listed_row(user, team)

      to_strip!(panel)
      refute find_live_child(panel, "aqua-panel-pane")
      refute has_element?(panel, "#aqua-panel-sheet")

      # What is shown next comes before the person, on its messages.
      other_work = workspace!(me, "Sun report")
      send(desktop.pid, {:show_thread, other_work.id})
      wait_until(fn -> render(panel) && open?(panel) end)
      on_thread!(child!(panel, "aqua-panel-pane"), other_work.id)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a canvas the hand came to without its messages is under that thread's name, and its menu is that thread's",
         %{conn: conn, me: me, team: team} do
      desktop = settled_desktop!(conn, "hand")
      panel = child!(desktop, "aqua-panel")
      # A tincture opened from the strip, then the canvas's own keys.
      send(panel.pid, :canvas)
      render(panel)
      assert {"Aqua", @head_order} = head(panel)
      assert {:error, :not_found} = Threads.day(Sanctum.Context.actor(me), Aqua.today(me))
      work = workspace!(me, "Moon report")

      for {id, name, controls, shows} <- [
            {work.id, "Moon report", "aqua-panel-pane-menu", work.id},
            {team.id, team.title, "shared-more", team.id}
          ] do
        send(desktop.pid, {:show_thread, id})
        wait_until(fn -> render(panel) && elem(head(panel), 0) == name end)
        assert has_element?(panel, ~s(#aqua-panel-more[aria-controls="#{controls}"]))
        refute open?(panel)
        # A chat is read for its head, which names it as its messages' does.
        assert subject(panel) == if(id == team.id, do: id)
        render_hook(panel, "menu", %{})
        assert subject(panel) == shows
        assert {^name, @head_order} = head(panel)
        panel |> element("#aqua-panel-sheet [phx-value-side=canvas]") |> render_click()
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "the browser's Back to the strip stays there though it moves the address to another thread's, and the next one shown comes before the person",
         %{conn: conn, me: me} do
      [first, second] = for title <- ["First", "Second"], do: workspace!(me, title)
      desktop = settled_desktop!(conn, "hand")
      panel = child!(desktop, "aqua-panel")
      list? = fn -> has_element?(panel, ~s(#aqua-panel-root[data-showing="list"])) end

      pick_own!(panel, second)
      refute list?.()
      render_hook(panel, "strip", %{"at" => first.id})
      send(desktop.pid, {:show_thread, first.id})
      wait_until(fn -> render(panel) && marked(panel) == [first.id] end)
      assert list?.()

      send(desktop.pid, {:show_thread, second.id})
      wait_until(fn -> render(panel) && not list?.() end)
      assert has_element?(panel, "#aqua-panel-sheet")

      Cyfr.Test.Sandbox.end_views()
    end

    # Settings at its list moves on to its first page where the two stand
    # side by side, and a press on its close made meanwhile was lost.
    test "Settings opens at its first page from the desk's strip, and at its list in the hand",
         %{conn: conn, mine: mine} do
      for {posture, path} <- [{"desk", "/aqua"}, {"hand", "/settings"}] do
        panel = child!(settled_desktop!(conn, posture), "aqua-panel")
        href = PrismWeb.Focus.path(route(mine), path)
        assert has_element?(panel, ~s(#open-settings[href="#{href}"])), posture
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a thread opened again after Back left its address takes it again, and one at its address moves nothing",
         %{conn: conn, me: me, mine: mine} do
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn, "hand")
      panel = child!(desktop, "aqua-panel")
      to = address(mine, work)

      pick_own!(panel, work)
      assert_push_event(desktop, "navigate", %{to: ^to, replace: true})
      render_hook(desktop, "page_shown", %{"path" => to})
      pick_own!(panel, work)
      render(desktop)
      refute_push_event(desktop, "navigate", %{}, 50)

      # Back: the page is at the desktop's own address, the thread still the
      # one on screen.
      render_hook(desktop, "page_shown", %{"path" => "/"})
      render_hook(panel, "strip", %{})
      assert marked(panel) == [work.id]
      pick_own!(panel, work)
      render(desktop)
      assert_push_event(desktop, "navigate", %{to: ^to, replace: true})

      Cyfr.Test.Sandbox.end_views()
    end

    test "in the hand a workspace thread's own address opens its messages, and a desk made narrow keeps what it showed",
         %{conn: conn, me: me} do
      work = workspace!(me, "Moon report")
      desktop = settled_desktop!(conn, nil)
      Cyfr.Test.ShellAddress.address(desktop, %{"canvas" => work.id})
      panel = child!(desktop, "aqua-panel")
      wait_until(fn -> render(panel) && marked(panel) == [work.id] end)

      refute has_element?(panel, "#aqua-panel-sheet")

      # The first word of the screen, as a phone's page load gives it.
      screen!(panel, "hand")
      on_thread!(child!(panel, "aqua-panel-pane"), work.id)
      assert has_element?(panel, ~s(#aqua-panel-root[data-showing="thread"] #aqua-panel-sheet))

      # Made wide and narrow again with the panel closed, the strip.
      screen!(panel, "desk")
      assert has_element?(panel, "#aqua-panel-sheet")
      panel |> element("#aqua-panel-close") |> render_click()
      screen!(panel, "hand")
      assert has_element?(panel, ~s(#aqua-panel-root[data-showing="list"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "New under Chats opens a card of people beside the strip and nothing else, put away by its close, Escape or a press outside, and by turning elsewhere",
         %{conn: conn, me: me, team: team} do
      work = workspace!(me, "Moon report")
      panel = child!(settled_desktop!(conn), "aqua-panel")
      card? = fn -> has_element?(panel, "#aqua-strip-people") end
      start = ~s(#aqua-strip-start[aria-label="New chat"])

      chats!(panel)
      assert has_element?(panel, start <> "[aria-expanded=false]", "New")
      refute card?.()

      people!(panel)
      assert_push_event(panel, "aqua:people", %{})
      assert has_element?(panel, start <> "[aria-expanded=true]")
      assert has_element?(panel, "#aqua-strip-people #aqua-panel-people #new-group-toggle")
      assert has_element?(panel, ~s(#aqua-strip-people[phx-click-away="close_people"]))
      refute has_element?(panel, "#aqua-strip-people [id^=aqua-strip-thread-]")
      refute has_element?(panel, "#aqua-panel-sheet")
      assert strip(panel) == [team.id]

      panel |> element("#aqua-strip-people-close") |> render_click()
      refute card?.()
      assert_push_event(panel, "aqua:left", %{})

      # New, pressed again, puts it away.
      people!(panel)
      panel |> element("#aqua-strip-start") |> render_click()
      refute card?.()
      assert_push_event(panel, "aqua:left", %{})

      # Escape and a press outside, as the browser sends them; a second
      # says nothing more.
      people!(panel)
      render_hook(panel, "close_people", %{})
      refute card?.()
      assert_push_event(panel, "aqua:left", %{})
      render_hook(panel, "close_people", %{})
      refute_push_event(panel, "aqua:left", %{}, 50)

      people!(panel)
      aqua!(panel)
      refute card?.()
      people!(panel)
      pick_own!(panel, work)
      refute card?.()

      Cyfr.Test.Sandbox.end_views()
    end

    test "New under Aqua is new work: nothing is made until the person sends, and the send " <>
           "opens a workspace thread of its own, their words its opening, where they stand",
         %{conn: conn, me: me, team: team} do
      actor = Sanctum.Context.actor(me)
      day = Aqua.today(me)
      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")
      refute has_element?(panel, "#aqua-panel-sheet")
      assert {:error, :not_found} = Threads.day(actor, day)
      # Today's row wears the day, and its name, before its thread is made.
      assert letters(panel, "daily") == to_string(day.day)
      assert says(panel, "daily") == today(me)

      new = ~s(#aqua-strip-start[aria-label="New workspace thread"])
      assert has_element?(panel, new, "a thread for one piece of work")
      panel |> element(new, "New") |> render_click()
      assert_push_event(panel, "aqua:compose", %{})
      pane = child!(panel, "aqua-panel-pane")
      wait_until(fn -> :sys.get_state(pane.pid).socket.assigns.drafting end)

      # The panel on no thread: headed New work, New's row marked and no
      # thread's, nothing in a menu, the box asking what is to be done and
      # taking words alone.
      assert has_element?(panel, "#aqua-panel-day-name", "New work")
      assert has_element?(panel, ~s(#aqua-strip-start[aria-current="true"]))
      assert marked(panel) == []
      refute has_element?(panel, "#aqua-panel-more")
      refute has_element?(panel, ~s(#aqua-panel-sheet [data-test="sides"]))
      assert has_element?(pane, "#aqua-panel-pane-thread", "It gets a thread of its own.")
      assert has_element?(pane, "#aqua-panel-pane-thread", "Files can be added once it is sent.")
      assert has_element?(pane, ~s(textarea[placeholder="What do you want done?"]))
      refute has_element?(pane, ~s(#aqua-panel-pane-composer input[type="file"]))

      # The press made nothing, and leaving leaves nothing.
      assert {:error, :not_found} = Threads.day(actor, day)
      # The panel stays open for the next page, which opens it on the
      # thread on screen.
      assert has_element?(child!(desktop!(conn), "aqua-panel"), "#aqua-panel-sheet")
      pick_chat!(panel, team)
      external!(panel, team)
      assert marked(panel) == [team.id]
      assert Threads.list(actor, kind: "workspace") == []
      assert unwritten_today?(actor, day)

      # From a chat, Aqua's New leaves it for new work.
      panel |> aqua!() |> element(new) |> render_click()
      wait_until(fn -> :sys.get_state(pane.pid).socket.assigns.drafting end)
      assert has_element?(panel, ~s(#aqua-panel-sheet[data-to="aqua"]))
      refute has_element?(panel, "#aqua-panel-about")
      refute find_live_child(panel, "chat-thread-" <> team.id)

      words = "\n\nPlan the garden\nwith raised beds by the fence"
      pane |> form("#aqua-panel-pane-composer", %{"message" => words}) |> render_submit()
      # The words kept for New's return go with the send that opened.
      assert_push_event(pane, "aqua:sent", %{thread: "new"})

      assert [work] = Threads.list(actor, kind: "workspace")
      assert %{title: "Plan the garden", tags: tags} = work
      assert tags in [nil, []]
      on_thread!(pane, work.id)
      refute :sys.get_state(pane.pid).socket.assigns.drafting
      wait_until(fn -> has_element?(panel, "#aqua-panel-day-name", "Plan the garden") end)
      assert has_element?(panel, "#aqua-panel-more")
      assert has_element?(panel, "#aqua-panel-tabs")
      assert marked(panel) == [work.id]

      me_id = me.user_id
      trimmed = String.trim(words)

      assert [%{kind: "opening", author: ^me_id, content: ^trimmed}] =
               Threads.messages(actor, work.id)

      # Its envelope names no daily thread, and today's thread is still
      # unmade, or made by the chat's pick with nothing in it: the words
      # went to the new thread, and nothing of it to a daily thread.
      assert Threads.payload(hd(Threads.messages(actor, work.id)))["from"] == %{}
      assert unwritten_today?(actor, day)

      Cyfr.Test.Sandbox.end_views()
    end

    # Today's thread holds nothing: unmade, or made by a chat's pick with
    # no line in it.
    defp unwritten_today?(actor, day) do
      case Threads.day(actor, day) do
        {:error, :not_found} -> true
        {:ok, today} -> Threads.messages(actor, today.id) == []
      end
    end

    # New's box keeps its words under a key of its own (`AquaChat`, whose
    # keeping is assets/test/aqua_chat/draft.test.mjs's), so whichever way
    # the person leaves, by Today, a chat or Escape, New again names the
    # same draft; Today's box names its own.
    test "New's box names its own draft wherever the person leaves it for and comes back from",
         %{conn: conn, team: team} do
      panel = child!(settled_desktop!(conn), "aqua-panel")
      new_box = ~s(#aqua-panel-pane-textarea[data-thread="new"])

      new! = fn ->
        panel |> aqua!() |> element("#aqua-strip-start") |> render_click()
        pane = child!(panel, "aqua-panel-pane")
        wait_until(fn -> has_element?(pane, new_box) end)
        pane
      end

      pane = new!.()

      pane
      |> element("#aqua-panel-pane-textarea")
      |> render_change(%{"message" => "half a thought"})

      panel |> element("#aqua-strip-thread-daily button") |> render_click()
      wait_until(fn -> not has_element?(pane, new_box) end)
      assert has_element?(pane, ~s(#aqua-panel-pane-textarea[data-thread^="thread_"]))
      new!.()

      pick_chat!(panel, team)
      external!(panel, team)
      new!.()

      render_click(panel, "close", %{})
      refute has_element?(panel, "#aqua-panel-sheet")
      new!.()

      Cyfr.Test.Sandbox.end_views()
    end

    test "new work refused keeps its words in the box and says why, and opens nothing",
         %{conn: conn, me: me} do
      actor = Sanctum.Context.actor(me)
      panel = child!(settled_desktop!(conn), "aqua-panel")
      panel |> element("#aqua-strip-start") |> render_click()
      pane = child!(panel, "aqua-panel-pane")
      wait_until(fn -> :sys.get_state(pane.pid).socket.assigns.drafting end)

      # More than an opening holds.
      words = String.duplicate("a", 32 * 1024 + 1)
      pane |> element("#aqua-panel-pane-textarea") |> render_change(%{"message" => words})
      html = pane |> form("#aqua-panel-pane-composer", %{"message" => words}) |> render_submit()

      assert html =~ "That is too long for new work: up to 32 KiB of text."
      assert :sys.get_state(pane.pid).socket.assigns.drafting
      assert :sys.get_state(pane.pid).socket.assigns.input == words
      assert Threads.list(actor, kind: "workspace") == []

      # Letters of two bytes each: within the gate's count of characters,
      # past the provider's of bytes, and the same sentence.
      words = String.duplicate("é", 16 * 1024 + 1)
      html = pane |> form("#aqua-panel-pane-composer", %{"message" => words}) |> render_submit()
      assert html =~ "That is too long for new work: up to 32 KiB of text."
      refute html =~ "per line"
      assert :sys.get_state(pane.pid).socket.assigns.drafting
      assert Threads.list(actor, kind: "workspace") == []

      Cyfr.Test.Sandbox.end_views()
    end

    test "the pin lays the panel over the canvas or keeps it beside: written to the person's preferences, which a new panel reads",
         %{conn: conn, user: user} do
      prefs = fn ->
        {:ok, row} = Sanctum.Tenancy.Users.get(instance(), user.user_id)
        Sanctum.Tenancy.Users.prefs(row)
      end

      {panel, _html} = open_panel(desktop!(conn))
      # Beside the canvas until the person says otherwise, nothing written.
      assert has_element?(panel, ~s(#aqua-panel-root[data-pinned="true"]))
      assert has_element?(panel, ~s(#aqua-panel-sheet #aqua-panel-pin[aria-pressed="true"]))
      refute Map.has_key?(prefs.(), "panel_overlay")

      panel |> element("#aqua-panel-pin") |> render_click()
      refute has_element?(panel, "#aqua-panel-root[data-pinned]")
      assert has_element?(panel, ~s(#aqua-panel-pin[aria-pressed="false"]))
      assert prefs.()["panel_overlay"] == true

      again = child!(desktop!(conn), "aqua-panel")
      refute has_element?(again, "#aqua-panel-root[data-pinned]")
      again |> element("#aqua-panel-pin") |> render_click()
      assert has_element?(again, ~s(#aqua-panel-root[data-pinned="true"]))
      refute Map.has_key?(prefs.(), "panel_overlay")

      assert has_element?(
               child!(desktop!(conn), "aqua-panel"),
               ~s(#aqua-panel-root[data-pinned="true"])
             )

      Cyfr.Test.Sandbox.end_views()
    end

    test "the strip reads its two tabs first, then the threads, New, and Tinctures and Settings at its foot, and names no one",
         %{conn: conn, me: me} do
      panel = child!(settled_desktop!(conn), "aqua-panel")
      strip = panel |> element("#aqua-strip") |> render() |> LazyHTML.from_fragment()

      ids = fn selector ->
        strip |> LazyHTML.query(selector) |> Enum.flat_map(&LazyHTML.attribute(&1, "id"))
      end

      assert ids.("#aqua-strip > *") ==
               ~w(aqua-strip-doors aqua-strip-threads aqua-strip-start aqua-strip-foot)

      assert ids.("#aqua-strip-doors > *") == ~w(aqua-panel-button aqua-strip-chats)
      assert ids.("#aqua-strip-foot > *") == ~w(shell-door-button open-settings)

      # The @name is Account's to say.
      assert is_binary(me.namespace)
      refute LazyHTML.text(strip) =~ "@" <> me.namespace

      Cyfr.Test.Sandbox.end_views()
    end

    # No session establishes without an athanor, so the panel's own answer
    # for a person it finds none of their own for (`phase: :none`) is drawn
    # here from its render.
    test "a person with no athanor of their own has the strip's foot alone, Settings and what is shared with them: no door, no row, no list and no panel",
         %{me: me, mine: mine} do
      strip =
        %{phase: :none, context: me, __changed__: nil}
        |> PrismWeb.AquaPanelLive.render()
        |> Phoenix.LiveViewTest.rendered_to_string()
        |> LazyHTML.from_fragment()

      ids = fn selector ->
        strip |> LazyHTML.query(selector) |> Enum.flat_map(&LazyHTML.attribute(&1, "id"))
      end

      assert ids.("#aqua-panel-root > *") == ["aqua-strip"]
      assert ids.("#aqua-strip > *") == ["aqua-strip-foot"]
      assert ids.("#aqua-strip-foot > *") == ["shell-door-button", "open-settings"]

      settings = LazyHTML.query(strip, "#open-settings")
      assert LazyHTML.attribute(settings, "href") == ["/a/#{route(mine)}/settings"]
      assert LazyHTML.text(settings) =~ "Settings"

      # The door's button, theirs only while something is shared with them:
      # the mark the stylesheet hides it by until the door says so.
      door = LazyHTML.query(strip, "#shell-door-button[data-shared-only]")
      assert LazyHTML.attribute(door, "popovertarget") == ["shell-door"]
      assert LazyHTML.text(door) =~ "Tinctures"
    end
  end

  describe "New's card, and the chats" do
    test "a click on a person finds or makes the pair and picks it", %{
      conn: conn,
      user: user,
      other: other
    } do
      {panel, _html} = open_panel(desktop!(conn))
      name = Sanctum.Tenancy.Users.public_name(instance(), other.user_id)

      panel
      |> people!()
      |> element(~s(#aqua-panel-people button[title="Message #{name}"]))
      |> render_click()

      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      assert [pair] = for(%{kind: "pair"} = thread <- threads, do: thread)
      external!(panel, pair)
      assert has_element?(panel, "#aqua-strip-thread-" <> pair.id)
      assert has_element?(panel, ~s(#aqua-strip-thread-#{pair.id} button[aria-current="true"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # Who sees whom on a CYFR: a person in a session sees everyone
    # admitted to it under People, by name alone, and messages any of
    # them, sharing a thread with them or not. Names only: no person's id
    # reaches the page; a press names its person by a ref the page's own
    # process drew, which no other page and no later read resolves.
    test "People lists everyone admitted to this CYFR by name, and Message opens a pair with one who shares no thread yet",
         %{conn: conn, user: user} do
      newcomer = test_user(%{name: "Wren #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(newcomer.user_id)
      name = Sanctum.Tenancy.Users.public_name(instance(), newcomer.user_id)
      button = ~s(#aqua-panel-people button[title="Message #{name}"])
      {panel, _html} = open_panel(desktop!(conn))
      html = panel |> people!() |> render()

      assert has_element?(panel, button, name)
      refute html =~ newcomer.user_id
      refute render(panel) =~ newcomer.user_id
      refute render(panel) =~ "phx-value-user-id"
      # Everyone is listed: no field to find one.
      refute has_element?(panel, "#aqua-panel-people-find")

      # A ref the page did not draw names no one.
      render_click(panel, "open_dm", %{"ref" => "drawn-elsewhere"})
      assert has_element?(panel, "#aqua-panel-error", "That person is no longer listed here.")
      {:ok, none} = Sanctum.SharedThreads.list(instance(), user.user_id)
      refute Enum.any?(none, &(&1.kind == "pair"))

      panel |> element(button) |> render_click()

      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      assert [pair] = for(%{kind: "pair"} = thread <- threads, do: thread)
      assert pair.with.user_id == newcomer.user_id
      external!(panel, pair)
      assert has_element?(panel, "#aqua-panel-external-name", name)
      # One word, which a narrow header never parts.
      assert has_element?(panel, "#aqua-panel-external-name > .aqua-head-name[data-pair]")
      assert says(panel, pair.id) == name

      assert has_element?(
               panel,
               ~s(#aqua-panel-sheet [title="Direct message. Whoever runs the machine this CYFR runs on can read it."]),
               "DM"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # The list is read when it is shown: a person admitted after the
    # panel mounted shows at its next opening, without a reload, and a
    # read that fails says so and keeps no earlier list as if it were true.
    test "People is read at each opening and at a sign-in: a person admitted since shows, and " <>
           "a failed read says so and shows no list",
         %{conn: conn} do
      # The page's session read the door within its bound and is trusted
      # for it, so the outage below fails the list's own read, not the
      # session's, which asks the same door.
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
      panel = child!(desktop!(conn), "aqua-panel")
      who = test_user(%{name: "Rory #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(who.user_id)
      name = Sanctum.Tenancy.Users.public_name(instance(), who.user_id)
      row = ~s(#aqua-panel-people button[title="Message #{name}"])

      # The card opened, put away and opened again.
      refute has_element?(panel, row)
      people!(panel)
      assert has_element?(panel, row, name)
      panel |> element("#aqua-strip-people-close") |> render_click()
      refute has_element?(panel, row)
      later = test_user(%{name: "Later #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(later.user_id)
      people!(panel)
      assert has_element?(panel, row, name)
      later_name = Sanctum.Tenancy.Users.public_name(instance(), later.user_id)
      assert has_element?(panel, "#aqua-panel-people button", later_name)

      Arca.Repo.query!("ALTER TABLE server_allowlist RENAME TO server_allowlist_gone")

      try do
        # Someone signs in elsewhere: the open list is read again.
        {:ok, _session} =
          Sanctum.TestContext.create_session(
            Sanctum.Context.build(
              instance: instance(),
              user_id: who.user_id,
              provider: "local",
              permissions: Sanctum.Context.person_permissions(),
              auth_method: :session,
              via: :screen
            )
          )

        wait_until(
          fn -> has_element?(panel, "#aqua-panel-people-unread", "could not be read") end,
          5_000,
          "the list's failed read said"
        )

        refute has_element?(panel, row)
      after
        Arca.Repo.query!("ALTER TABLE server_allowlist_gone RENAME TO server_allowlist")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The list on an open tab follows the sign-ins and the denials the
    # CYFR announces, with nothing pressed.
    test "an open tab's People gains a person as they sign in and loses one as they are denied",
         %{conn: conn} do
      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      who = test_user(%{name: "Nell #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(who.user_id)
      name = Sanctum.Tenancy.Users.public_name(instance(), who.user_id)
      row = ~s(#aqua-panel-people button[title="Message #{name}"])
      refute has_element?(panel, row)
      refs = fn -> Regex.scan(~r/phx-value-ref="([^"]+)"/, render(panel)) end
      assert [[_, _] = other_row] = refs.()

      Sanctum.TestContext.session!(who.user_id)
      wait_until(fn -> has_element?(panel, row) end, 5_000, "the person who signed in")
      # Who stays keeps their ref: a press on its way to them still lands.
      assert other_row in refs.()

      {:ok, person} = Sanctum.Tenancy.Users.get(instance(), who.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), person)
      wait_until(fn -> not has_element?(panel, row) end, 5_000, "the person denied gone")

      Cyfr.Test.Sandbox.end_views()
    end

    # A cut list is no wall: where People is cut, a name typed finds
    # anyone the door admits past the cut, pressed like any other row.
    @tag timeout: 300_000
    test "People cut past a page offers a field that finds a person past the cut by name, and Message opens their pair",
         %{conn: conn, user: user} do
      n = System.unique_integer([:positive])

      for k <- 1..Arca.Users.max_page() do
        {:ok, row} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|cut-#{n}-#{k}",
            provider: "github",
            email: "cut-#{n}-#{k}@example.com",
            verified: true,
            name: "Cut #{n} #{k}"
          })

        Sanctum.Test.People.admit!(row)
      end

      far = test_user(%{name: "Faraway #{n}"})
      Sanctum.Test.People.admit!(far.user_id)
      button = ~s(#aqua-panel-people button[title="Message Faraway #{n}"])

      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      refute has_element?(panel, button)
      assert has_element?(panel, "#aqua-panel-people-more", "type a name to find one")
      refute render(panel) =~ "add them by name"

      find = fn text ->
        panel |> form("#aqua-panel-people-find", %{"name" => text}) |> render_change()
      end

      find.("FARAWAY #{n}")
      assert has_element?(panel, button)
      refute has_element?(panel, "#aqua-panel-people-more")

      find.("nobody-#{n}")
      assert has_element?(panel, "#aqua-panel-people-none", "No one here by that name.")
      assert has_element?(panel, "#aqua-panel-people-find")

      # A tick survives a search: whoever it names stands above what is
      # found, and can be unticked there.
      tick = &element(panel, ~s(#aqua-panel-people button[role="checkbox"]), &1)

      ticked? =
        &has_element?(panel, ~s(#aqua-panel-people [role="checkbox"][aria-checked="true"]), &1)

      panel |> element("#new-group-toggle") |> render_click()
      find.("faraway #{n}")
      tick.("Faraway #{n}") |> render_click()
      find.("Cut #{n} 12")
      tick.(~r/Cut #{n} 12\s*$/) |> render_click()
      find.("")
      assert ticked?.("Faraway #{n}")
      assert ticked?.(~r/Cut #{n} 12\s*$/)
      tick.("Faraway #{n}") |> render_click()
      refute ticked?.("Faraway #{n}")
      refute render(panel) =~ far.user_id
      panel |> element("#new-group-toggle") |> render_click()

      find.("faraway #{n}")
      panel |> element(button) |> render_click()
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      assert [%{with: %{user_id: far_id}}] = for(%{kind: "pair"} = thread <- threads, do: thread)
      assert far_id == far.user_id

      Cyfr.Test.Sandbox.end_views()
    end

    # A name that depends on others is read again when any of them
    # changes: another chat renamed to the open one's title, and the
    # header and Paste tell them apart as the list does.
    test "another chat renamed to the open one's title: the header reads the open one's name again",
         %{conn: conn, user: user, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Other")
      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      assert has_element?(panel, "#aqua-panel-external-name", team.title)

      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, team.title)
      {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance(), user.user_id, team.id)
      refute name == team.title

      wait_until(fn ->
        render(panel) && has_element?(panel, "#aqua-strip-thread-#{team.id}", name)
      end)

      assert has_element?(panel, "#aqua-panel-external-name", name)
      assert :sys.get_state(panel.pid).socket.assigns.external.label == name

      Cyfr.Test.Sandbox.end_views()
    end

    # The header holds its name in two lines at 320 by 480: the title cut
    # on its own line and what tells it from another chat of that title
    # (its people and day) on the next, so a long title never cuts the
    # part that tells the two apart. The whole name stays its text.
    test "two chats of one title: the header gives what tells the open one apart a line of its own",
         %{conn: conn, user: user, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Other")
      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, team.title)
      {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance(), user.user_id, team.id)
      tells = String.replace_prefix(name, team.title <> ",", "")
      refute tells == name

      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)

      assert has_element?(panel, "#aqua-panel-external-name", name)
      assert has_element?(panel, "#aqua-panel-external-name > span.truncate", team.title)
      assert has_element?(panel, "#aqua-panel-external-tells.line-clamp-2", String.trim(tells))
      refute has_element?(panel, "#aqua-panel-external-tells", team.title)

      # A chat its title alone names has no second line.
      pick_chat!(panel, second)
      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, "Lone")

      wait_until(fn ->
        render(panel) && has_element?(panel, "#aqua-panel-external-name", "Lone")
      end)

      refute has_element?(panel, "#aqua-panel-external-tells")

      Cyfr.Test.Sandbox.end_views()
    end

    # A chat archived while open stays on screen and leaves the list: its
    # header still follows its one name, which another chat's title moves.
    test "an open chat archived keeps its header on its name: the other chat of its title " <>
           "renamed, it drops the people and day",
         %{conn: conn, user: user, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Other")
      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, team.title)

      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      assert has_element?(panel, "#aqua-panel-external-tells")
      assert has_element?(panel, "#aqua-strip-thread-#{team.id}")

      {:ok, _} = Sanctum.SharedThreads.archive(instance(), user.user_id, team.id)

      wait_until(fn ->
        render(panel) && not has_element?(panel, "#aqua-strip-thread-#{team.id}")
      end)

      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, "Mint")

      wait_until(fn ->
        render(panel) && has_element?(panel, "#aqua-strip-thread-#{second.id}", "Mint")
      end)

      assert {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance(), user.user_id, team.id)
      assert name == team.title
      assert has_element?(panel, ~s(#aqua-panel-external-name[title="#{name}"]))
      refute has_element?(panel, "#aqua-panel-external-tells")

      Cyfr.Test.Sandbox.end_views()
    end

    # The header's first line holds the title cut beside the controls;
    # what tells the chat apart takes the header's whole width on the
    # next, so at 320 by 480 the controls never narrow it past its people
    # and day. Aqua asked about the chat names it whole, on a line of its
    # own under the header.
    test "two chats of one title: what tells the open one apart is a line of the header's " <>
           "whole width, and Aqua asked about it names it whole",
         %{conn: conn, user: user, team: team} do
      {:ok, second} = Sanctum.SharedThreads.create(instance(), user.user_id, "Other")
      {:ok, _} = Sanctum.SharedThreads.rename(instance(), user.user_id, second.id, team.title)
      {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance(), user.user_id, team.id)
      refute name == team.title

      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)

      # The header wraps (`.aqua-panel-head`, aqua_panel.css), its name's
      # parts being its own items.
      assert has_element?(panel, "header.aqua-panel-head > #aqua-panel-external-name.contents")

      assert has_element?(
               panel,
               "#aqua-panel-external-name > span.truncate.flex-1",
               team.title
             )

      assert has_element?(panel, "#aqua-panel-external-tells.basis-full.order-last")

      panel |> element("#aqua-panel-ask-aqua") |> render_click()
      refute has_element?(panel, "#aqua-panel-external-name")
      assert has_element?(panel, "#aqua-panel-sheet > #aqua-panel-about", "About #{name}")
      assert has_element?(panel, ~s(#aqua-panel-about [title="#{name}"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # A row drawn before its person's admission ended: the press says they
    # are no longer listed, opens nothing, and the list is read again.
    test "Message on a person whose admission ended since the list was drawn says so and the row leaves",
         %{conn: conn, user: user} do
      who = test_user(%{name: "Lee #{System.unique_integer([:positive])}"})
      entry = Sanctum.Test.People.admit!(who.user_id)
      name = Sanctum.Tenancy.Users.public_name(instance(), who.user_id)
      button = ~s(#aqua-panel-people button[title="Message #{name}"])
      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      assert has_element?(panel, button, name)

      # No session of theirs ends with it, so nothing tells the list.
      {:ok, _removed} = Sanctum.Door.Store.remove(instance(), entry.id, "allow")

      panel |> element(button) |> render_click()
      assert has_element?(panel, "#aqua-panel-error", "That person is no longer listed here.")
      refute has_element?(panel, button)
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      refute Enum.any?(threads, &(&1.kind == "pair"))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a refused pair, a thread the person does not sit in and a name that is no name each say so",
         %{conn: conn, user: user} do
      stranger = test_user()

      {:ok, theirs} =
        Sanctum.SharedThreads.create(instance(), stranger.user_id, "Theirs #{stranger.namespace}")

      denied = test_user(%{name: "Denied #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(denied.user_id)
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), denied.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), row)

      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      refute has_element?(panel, "#aqua-strip-thread-" <> theirs.id)
      assert has_element?(panel, "#aqua-panel-people")
      refute has_element?(panel, "#aqua-panel-people", row.display_name)

      # A press the page can no longer resolve says so and opens nothing.
      render_click(panel, "open_dm", %{"ref" => "no-longer-drawn"})
      assert has_element?(panel, "#aqua-panel-error", "That person is no longer listed here.")

      render_click(panel, "open_shared", %{"id" => theirs.id})
      assert has_element?(panel, "#aqua-panel-error", "That thread cannot be opened")
      refute render(panel) =~ "Theirs #{stranger.namespace}"
      refute find_live_child(panel, "chat-thread-" <> theirs.id)

      panel |> element("#aqua-panel-error") |> render_click()
      refute has_element?(panel, "#aqua-panel-error")

      # The screen named as showing it: the panel reads it again under the
      # person's seat when the shell shows it, and turns to nothing of it.
      send(panel.pid, {:shown, theirs.id})
      assert has_element?(panel, "#aqua-panel-error", "That thread cannot be opened")
      refute render(panel) =~ "Theirs #{stranger.namespace}"
      refute find_live_child(panel, "chat-thread-" <> theirs.id)

      panel |> element(~s(#aqua-panel-error button[aria-label="Dismiss"])) |> render_click()
      refute has_element?(panel, "#aqua-panel-error")

      # A thread reached after a refusal ends it.
      render_click(panel, "open_shared", %{"id" => theirs.id})
      assert has_element?(panel, "#aqua-panel-error", "That thread cannot be opened")
      render_click(panel, "today", %{})
      refute has_element?(panel, "#aqua-panel-error")

      panel |> people!() |> element("#new-group-toggle") |> render_click()

      panel
      |> form("#new-group", %{"title" => "Nope", "handle" => "Not A Name"})
      |> render_submit()

      render_async(panel, 5_000)
      assert has_element?(panel, "#aqua-panel-error", "That is not an @name")
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      refute Enum.any?(threads, &(&1.title == "Nope"))

      Cyfr.Test.Sandbox.end_views()
    end

    test "New group starts a thread with the people ticked, by id, picks it and shows the " <>
           "link it made for the handle of someone not here",
         %{conn: conn, user: user, other: other} do
      n = System.unique_integer([:positive])
      wren = test_user(%{name: "Wren #{n}"})
      # Wren's account and, at the same directory, one no person here holds.
      %{dir: dir} = Sanctum.Test.DirectoryServer.member!(wren.user_id)
      Sanctum.Test.People.admit!(wren.user_id)
      %{identifier: identifier} = Sanctum.Test.DirectoryServer.account!(dir.dir, dir.url)
      Sanctum.Test.RegistryStub.handles!(%{"newcomer" => identifier}, dir.url)

      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      panel |> element("#new-group-toggle") |> render_click()

      for person <- [other, wren] do
        name = Sanctum.Tenancy.Users.public_name(instance(), person.user_id)
        box = element(panel, ~s(#aqua-panel-people button[role="checkbox"]), name)
        assert render(box) =~ ~s(aria-checked="false")
        render_click(box)
        assert render(box) =~ ~s(aria-checked="true")
      end

      # A tick opens no chat of two, and shows no one's id.
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      refute Enum.any?(threads, &(&1.kind == "pair"))
      for person <- [other, wren], do: refute(render(panel) =~ person.user_id)

      panel
      |> form("#new-group", %{"title" => "Garden", "handle" => "@newcomer"})
      |> render_submit()

      render_async(panel, 5_000)
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      garden = Enum.find(threads, &(&1.title == "Garden"))
      external!(panel, garden)
      refute has_element?(panel, "#aqua-panel-error")

      {:ok, people} = Sanctum.SharedThreads.people(instance(), user.user_id, garden.id)

      assert Enum.sort(for %{status: "active", user_id: id} <- people, do: id) ==
               Enum.sort([user.user_id, other.user_id, wren.user_id])

      # @newcomer is not on this CYFR: the add made the group's invitation,
      # its link shown in the group's chat as the chat's own add shows it.
      chat = child!(panel, "chat-thread-" <> garden.id)
      linked!(chat, "newcomer")
      invited!(user, garden, "newcomer")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a well-spelled handle nobody holds yet is invited as a chat's add invites it: the " <>
           "group is made, and its link says nobody has the @name yet",
         %{conn: conn, user: user, other: other} do
      Sanctum.Test.RegistryStub.handles!(%{})
      name = Sanctum.Tenancy.Users.public_name(instance(), other.user_id)

      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      panel |> element(~s(#aqua-panel-people [role="checkbox"]), name) |> render_click()

      panel
      |> form("#new-group", %{"title" => "Garden", "handle" => "nobody-here"})
      |> render_submit()

      render_async(panel, 5_000)
      garden = started(user, "Garden")
      external!(panel, garden)
      chat = child!(panel, "chat-thread-" <> garden.id)
      linked!(chat, "nobody-here")

      assert has_element?(
               chat,
               ~s(#shared-invite-link [data-test="invitation-unheld"]),
               "Nobody has @nobody-here yet."
             )

      invited!(user, garden, "nobody-here")
      refute has_element?(panel, "#aqua-panel-error")

      Cyfr.Test.Sandbox.end_views()
    end

    test "an @ alone, or spaces and one, is no handle and makes no group", %{
      conn: conn,
      user: user
    } do
      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()

      for typed <- ["@", "  @ "] do
        panel
        |> form("#new-group", %{"title" => "Garden", "handle" => typed})
        |> render_submit()

        render_async(panel, 5_000)
        assert has_element?(panel, "#aqua-panel-error", "That is not an @name")
        {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
        refute Enum.any?(threads, &(&1.title == "Garden"))
        panel |> element(~s(#aqua-panel-error button[aria-label="Dismiss"])) |> render_click()
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The registry holds the handle's answer until the test releases it, so
    # the person goes on while their group starts.
    test "while a group starts there is no Cancel, and a handle the registry refuses after its check is said, the group made",
         %{conn: conn, user: user} do
      %{panel: panel, held: held} = starting!(conn)

      try do
        refute has_element?(panel, "#new-group-toggle")
        render_click(panel, "toggle_group", %{})
        assert has_element?(panel, "#new-group button[disabled]", "Starting…")
      after
        send(held, :release)
      end

      render_async(panel, 5_000)
      garden = started(user, "Garden")
      external!(panel, garden)
      {:ok, people} = Sanctum.SharedThreads.people(instance(), user.user_id, garden.id)
      assert [_maker] = people
      # A handle no account holds by the add's own read is invited all the
      # same: nobody named is dropped without a word.
      linked!(child!(panel, "chat-thread-" <> garden.id), "slow-name")
      invited!(user, garden, "slow-name")
      refute has_element?(panel, "#aqua-panel-error")
      refute has_element?(panel, "#aqua-strip-people")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a group made after the person picked another thread only joins the list, and the " <>
           "link it made is said and shown when the group is opened",
         %{conn: conn, user: user, team: team} do
      %{desktop: desktop, panel: panel, held: held} = starting!(conn)

      try do
        pick_chat!(panel, team)
        external!(panel, team)
      after
        send(held, :release)
      end

      render_async(panel, 5_000)
      render(desktop)
      garden = started(user, "Garden")
      assert has_element?(panel, "#aqua-strip-thread-#{garden.id}", "Garden")
      assert has_element?(panel, ~s(#aqua-strip-thread-#{team.id} button[aria-current="true"]))
      assert has_element?(panel, "#aqua-panel-external-name", team.title)

      assert has_element?(
               panel,
               "#aqua-panel-error",
               "In Garden: @slow-name is not on this CYFR yet: open the group to send them its link."
             )

      # The group opened later shows the link it made.
      pick_chat!(panel, garden)
      external!(panel, garden)
      linked!(child!(panel, "chat-thread-" <> garden.id), "slow-name")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a group started before its card was put away and opened again only joins the list",
         %{conn: conn, user: user} do
      %{desktop: desktop, panel: panel, held: held} = starting!(conn)

      try do
        panel |> element("#aqua-strip-people-close") |> render_click()
        people!(panel)
        assert has_element?(panel, "#aqua-strip-people")
      after
        send(held, :release)
      end

      render_async(panel, 5_000)
      render(desktop)
      garden = started(user, "Garden")
      chats!(panel)
      assert has_element?(panel, "#aqua-strip-thread-#{garden.id}", "Garden")
      refute has_element?(panel, ~s(#aqua-strip-thread-#{garden.id} button[aria-current="true"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a refusal that came after the person left stays said, whatever they open, until they dismiss it",
         %{conn: conn, team: team} do
      %{desktop: desktop, panel: panel, held: held} = starting!(conn)

      try do
        pick_chat!(panel, team)
        external!(panel, team)
        panel |> element("#aqua-panel-close") |> render_click()
      after
        send(held, :release)
      end

      render_async(panel, 5_000)
      render(desktop)

      said? = fn ->
        has_element?(panel, "#aqua-panel-error", "In Garden: @slow-name is not on this CYFR yet")
      end

      assert said?.()

      render_hook(panel, "toggle", %{})
      external!(panel, team)
      assert said?.()
      render_click(panel, "today", %{})
      assert said?.()

      panel |> element(~s(#aqua-panel-error button[aria-label="Dismiss"])) |> render_click()
      refute has_element?(panel, "#aqua-panel-error")

      Cyfr.Test.Sandbox.end_views()
    end

    # The chat's own box with the link made for `name`, and its words.
    defp linked!(chat, name) do
      wait_until(
        fn -> has_element?(chat, ~s(#shared-invite-link [data-test="invitation-for"])) end,
        5_000,
        "the link for @#{name}"
      )

      assert has_element?(
               chat,
               ~s(#shared-invite-link [data-test="invitation-for"]),
               "Send this to @#{name}"
             )

      assert has_element?(chat, ~s(#shared-invite-link [data-test="invitation-qr"] svg))
      assert has_element?(chat, "#shared-flash-info", "@#{name} is not on this CYFR yet")
    end

    # The group's one invitation, for `name`, still to use.
    defp invited!(user, group, name) do
      ctx =
        Sanctum.Context.build(
          instance: instance(),
          user_id: user.user_id,
          athanor_id: Sanctum.Test.People.athanor!(user.user_id).id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, %{invitations: invitations}} =
        PrismWeb.Ops.call_tool(ctx, "invitation.list", %{})

      assert [%{state: "pending"}] =
               Enum.filter(invitations, &(&1[:thread_id] == group.id and &1[:name] == name))
    end

    defp started(user, title) do
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      assert [thread] = Enum.filter(threads, &(&1.title == title))
      thread
    end

    # Start pressed on "Garden" with the handle of an account no person here
    # holds, whose first answer the registry holds (`held`) and every later
    # one refuses.
    defp starting!(conn, from \\ :panel) do
      alias Sanctum.Test.RegistryStub

      %{dir: dir} = Sanctum.Test.DirectoryServer.member!(test_user().user_id)
      %{identifier: identifier} = Sanctum.Test.DirectoryServer.account!(dir.dir, dir.url)
      test = self()
      asked = :atomics.new(1, [])

      RegistryStub.start!(fn %{method: "GET", path: "/v1/handles/slow-name"} ->
        if :atomics.add_get(asked, 1, 1) == 1 do
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end

          {200,
           RegistryStub.answer(%{
             "protocol" => Prima.HandleAnswer.protocol(),
             "registry" => RegistryStub.host(),
             "handle" => "slow-name",
             "identifier" => identifier,
             "directory" => dir.url
           })}
        else
          RegistryStub.refusal(:handle_not_found)
        end
      end)

      desktop = settled_desktop!(conn)
      panel = child!(desktop, "aqua-panel")

      # From the panel open on today's thread, or closed on the workspace
      # thread `id`.
      case from do
        :panel ->
          open_panel(desktop)

        {:closed_on, id} ->
          pick_own!(panel, %{id: id})
          wait_until(fn -> screen(desktop) == id end)
          panel |> element("#aqua-panel-close") |> render_click()
      end

      people!(panel)
      panel |> element("#new-group-toggle") |> render_click()

      panel
      |> form("#new-group", %{"title" => "Garden", "handle" => "@slow-name"})
      |> render_submit()

      assert_receive {:held, held}, 5_000
      %{desktop: desktop, panel: panel, held: held}
    end

    test "a group made after the person put the card away or chose another thread joins the strip and takes no screen",
         %{conn: conn, user: user, me: me} do
      for {leave, shown} <- [
            {&press!(&1, "#aqua-strip-people-close"), :stays},
            {&pick_own!(&1, :today), "daily"}
          ] do
        work = workspace!(me, "Deep space")

        %{desktop: desktop, panel: panel, held: held} = starting!(conn, {:closed_on, work.id})
        shown = if shown == :stays, do: work.id, else: shown

        try do
          leave.(panel)
          wait_until(fn -> screen(desktop) == shown end)
        after
          send(held, :release)
        end

        render_async(panel, 5_000)
        garden = started(user, "Garden")
        render(desktop)
        assert garden.id in strip(chats!(panel))
        assert screen(desktop) == shown
        # The card put away leaves no panel; today's row opened the panel
        # on today's thread, where it stays.
        assert has_element?(panel, "#aqua-panel-sheet") == (shown == "daily")
        refute find_live_child(panel, "chat-thread-" <> garden.id)
        {:ok, _} = Sanctum.SharedThreads.leave(instance(), user.user_id, garden.id, true)
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a person ticked whose admission ended is said by name, never by id, and the group is made",
         %{conn: conn, user: user} do
      who = test_user(%{name: "Lee #{System.unique_integer([:positive])}"})
      Sanctum.Test.People.admit!(who.user_id)
      name = Sanctum.Tenancy.Users.public_name(instance(), who.user_id)

      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      panel |> element(~s(#aqua-panel-people [role="checkbox"]), name) |> render_click()
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), who.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), row)

      panel |> form("#new-group", %{"title" => "Garden"}) |> render_submit()
      render_async(panel, 5_000)
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      external!(panel, Enum.find(threads, &(&1.title == "Garden")))

      assert has_element?(
               panel,
               "#aqua-panel-error",
               "Not added: #{name} (no longer on this CYFR)"
             )

      refute render(panel) =~ who.user_id

      Cyfr.Test.Sandbox.end_views()
    end

    test "People stands for a person alone here and says who will appear", %{
      conn: conn,
      other: other
    } do
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), other.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), row)

      {panel, _html} = open_panel(desktop!(conn))
      people!(panel)
      assert has_element?(panel, "#aqua-panel-people-heading", "People")

      assert has_element?(
               panel,
               "#aqua-panel-people-alone",
               "People who join this CYFR appear here."
             )

      assert has_element?(panel, "#new-group-toggle", "New group")

      Cyfr.Test.Sandbox.end_views()
    end

    # Anything the list hears draws it again; the boxes keep what the
    # person typed, and are empty again once the thread is made.
    test "what is typed into New group stays in its boxes as the list is drawn again",
         %{conn: conn, other: other, team: team} do
      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      typed = %{"title" => "Garden", "handle" => "wren"}
      panel |> form("#new-group", typed) |> render_change()

      {:ok, _} = Sanctum.SharedThreads.post(instance(), other.user_id, team.id, "a line")

      wait_until(
        fn -> has_element?(panel, "#aqua-strip-thread-#{team.id} [data-unread='2']") end,
        5_000,
        "the line counted"
      )

      assert has_element?(panel, ~s(#new-group input[name="title"][value="Garden"]))
      assert has_element?(panel, ~s(#new-group input[name="handle"][value="wren"]))

      panel
      |> form("#new-group", %{"title" => "Garden", "handle" => ""})
      |> render_submit()

      render_async(panel, 5_000)
      refute has_element?(panel, "#new-group")
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      refute has_element?(panel, ~s(#new-group input[value="Garden"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # A name is asked of the registry, which holds it here until the test
    # releases it, past the browser's 30 s wait on the event (stood in for
    # by one second), then answers that no one holds it.
    test "New group, a handle held at the registry, answers at once, says so and starts no second one",
         %{conn: conn, user: user} do
      test = self()
      asked = :atomics.new(1, [])

      # The first answer is held until the test releases it; nobody holds
      # the name, so the group is made and invites it.
      Sanctum.Test.RegistryStub.start!(fn %{method: "GET", path: "/v1/handles/" <> _} ->
        if :atomics.add_get(asked, 1, 1) == 1 do
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end
        end

        Sanctum.Test.RegistryStub.refusal(:handle_not_found)
      end)

      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      form = %{"title" => "Slow", "handle" => "slow-name"}

      start = fn ->
        pushed(fn -> panel |> form("#new-group", form) |> render_submit() end)
      end

      html = start.()
      assert_receive {:held, held}, 5_000

      try do
        assert is_binary(html), "the panel did not answer while the registry held the name"
        assert html =~ "Starting…"
        assert is_binary(start.())
        # sleep-ok: two seconds held, past the browser's wait twice, in which the panel must not
        # leave "Starting…"
        Process.sleep(2_000)
        assert render(panel) =~ "Starting…"
      after
        send(held, :release)
      end

      render_async(panel, 5_000)
      refute_receive {:held, _second}, 500

      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      assert [slow] = Enum.filter(threads, &(&1.title == "Slow"))
      external!(panel, slow)
      linked!(child!(panel, "chat-thread-" <> slow.id), "slow-name")
      refute render(panel) =~ "Starting…"

      Cyfr.Test.Sandbox.end_views()
    end

    test "a person added in the new group's chat takes back the refusal of their handle, and the others stay said until the person leaves it",
         %{conn: conn, user: user, other: other, me: me} do
      work = workspace!(me, "Moon report")
      dave = test_user()

      %{account: %{identifier: identifier}, dir: dir} =
        Sanctum.Test.DirectoryServer.member!(dave.user_id)

      record_namespace!(dave)
      Sanctum.Test.RegistryStub.handles!(%{dave.namespace => identifier}, dir.url)
      name = Sanctum.Tenancy.Users.public_name(instance(), other.user_id)
      # No one fits beside the maker.
      Sanctum.Test.Settings.put("max_people_per_thread", 1)

      {panel, _html} = open_panel(desktop!(conn))
      panel |> people!() |> element("#new-group-toggle") |> render_click()
      panel |> element(~s(#aqua-panel-people [role="checkbox"]), name) |> render_click()

      panel
      |> form("#new-group", %{"title" => "Garden", "handle" => dave.namespace})
      |> render_submit()

      render_async(panel, 5_000)
      {:ok, threads} = Sanctum.SharedThreads.list(instance(), user.user_id)
      garden = Enum.find(threads, &(&1.title == "Garden"))
      external!(panel, garden)
      assert has_element?(panel, "#aqua-panel-error", "Not added: #{name} (")
      assert has_element?(panel, "#aqua-panel-error", "#{dave.namespace} (")

      # Room is made, and the person is added from the chat.
      Sanctum.Test.Settings.put("max_people_per_thread", 2)
      chat = child!(panel, "chat-thread-" <> garden.id)
      # The add is its ask's, answered on the panel's layer.
      chat |> form("#shared-add", %{"person" => "@#{dave.namespace}"}) |> render_submit()
      render(panel)
      answer_ask(panel, "system-layer-panel")
      render_async(chat, 5_000)
      assert has_element?(chat, "#shared-flash-info", "Added.")

      wait_until(
        fn -> not has_element?(panel, "#aqua-panel-error", dave.namespace) end,
        5_000,
        "the refusal of the handle added taken back"
      )

      assert has_element?(panel, "#aqua-panel-error", "Not added: #{name} (")

      chat |> element(~s([phx-click="ask_leave"])) |> render_click()
      render(panel)
      answer_ask(panel, "system-layer-panel")

      wait_until(
        fn -> has_element?(panel, "#aqua-panel-notice", "You left") end,
        5_000,
        "the chat left"
      )

      refute has_element?(panel, "#aqua-panel-error")

      # Another line dismissed leaves it; another thread shown, here by a
      # canvas, ends it.
      send(panel.pid, {:open, :list, garden.id})
      panel |> element("#aqua-panel-error") |> render_click()
      refute has_element?(panel, "#aqua-panel-error")
      assert has_element?(panel, "#aqua-panel-notice", "You left")
      show!(panel, work.id)
      refute has_element?(panel, "#aqua-panel-notice")

      Cyfr.Test.Sandbox.end_views()
    end

    # A list never read is no empty list: the panel says it could not be
    # read, and never that the person shares no thread. The failed reads log.
    @tag :capture_log
    test "a list of shared threads that cannot be read is said, and not as no thread shared; one that reads empty says so",
         %{conn: conn} do
      Arca.Repo.query!("ALTER TABLE thread_members RENAME TO thread_members_gone")

      try do
        panel = child!(desktop!(conn), "aqua-panel")

        chats!(panel)
        assert has_element?(panel, "#aqua-panel-error", "Your threads could not be read")
        # Nothing read is not nothing there.
        refute render(panel) =~ "Start a chat"
      after
        Arca.Repo.query!("ALTER TABLE thread_members_gone RENAME TO thread_members")
      end

      loner = test_user()
      own = Sanctum.Test.People.athanor!(loner.user_id)
      hold_fill!(own)
      panel = child!(desktop!(log_in_user(build_conn(), loner, athanor_id: own.id)), "aqua-panel")
      chats!(panel)
      assert strip(panel) == []
      assert has_element?(panel, "#aqua-strip-start", "Start a chat")
      aqua!(panel)
      refute has_element?(panel, "#aqua-strip-start", "Start a chat")

      Cyfr.Test.Sandbox.end_views()
    end

    test "the list reads the threads again on each change, and a thread the person was taken out of says so and leaves the list",
         %{conn: conn, user: user, other: other} do
      {panel, _html} = open_panel(desktop!(conn))
      chats!(panel)
      user_id = user.user_id
      :ok = Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.shared_threads(user.user_id))

      {:ok, late} =
        Sanctum.SharedThreads.create(instance(), other.user_id, "Late #{other.namespace}")

      late_id = late.id
      refute has_element?(panel, "#aqua-strip-thread-" <> late.id)

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance(), other.user_id, late.id, user_id: user.user_id)

      assert_receive %Cyfr.Bus.SharedThreadChanged{user_id: ^user_id, thread_id: ^late_id}, 5_000

      wait_until(
        fn -> has_element?(panel, "#aqua-strip-thread-#{late.id}", "Late #{other.namespace}") end,
        5_000,
        "the added thread in the list"
      )

      {:ok, _} =
        Sanctum.SharedThreads.rename(
          instance(),
          other.user_id,
          late.id,
          "Later #{other.namespace}"
        )

      wait_until(
        fn ->
          has_element?(panel, "#aqua-strip-thread-#{late.id}", "Later #{other.namespace}")
        end,
        5_000,
        "the renamed thread in the list"
      )

      pick_chat!(panel, late)
      external!(panel, late)

      :ok =
        Sanctum.SharedThreads.remove(instance(), other.user_id, late.id, user_id: user.user_id)

      wait_until(
        fn -> render(panel) =~ "You are no longer in that thread." end,
        5_000,
        "the thread the person left said"
      )

      refute has_element?(panel, "#aqua-strip-thread-" <> late.id)
      refute find_live_child(panel, "chat-thread-" <> late.id)

      Cyfr.Test.Sandbox.end_views()
    end

    test "the chat is CYFR's own: no frame, and every sharing act in its own thread view",
         %{conn: conn, team: team} do
      {panel, _html} = open_panel(desktop!(conn))
      pick_chat!(panel, team)
      external!(panel, team)
      chat = child!(panel, "chat-thread-" <> team.id)
      html = render(panel) <> render(chat)

      refute html =~ "<iframe"
      refute html =~ "phx-hook=\"IframeBridge\""
      assert html =~ "ship friday"

      for click <- ~w(toggle_invite ask_archive ask_leave),
          do: assert(has_element?(chat, ~s([phx-click="#{click}"])), click)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # An event as the browser pushes it: waited on no longer than the
  # browser waits, stood in for by one second.
  defp pushed(fun) do
    task = Task.async(fun)

    case Task.yield(task, 1_000) do
      {:ok, html} -> html
      nil -> :unanswered
    end
  end

  # A line of Aqua's on `thread`, put by a turn that then ends.
  defp said!(me, thread, content) do
    actor = Sanctum.Context.actor(me)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "say something"},
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    {:ok, post} =
      Aqua.Tape.post(me, turn, %{
        id: Prima.UUID7.generate_id("msg"),
        content: content,
        payload: %{"post" => true}
      })

    {:ok, current} = Aqua.Tape.turn(me, turn.id)
    {:ok, _} = Aqua.Tape.finish(me, current, "cancelled", %{error: "stopped"})
    post
  end
end
