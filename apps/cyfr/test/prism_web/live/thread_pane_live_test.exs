# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule PrismWeb.ThreadPaneLiveTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# Tells the test that asks of each avatar part read from the store.
defmodule PrismWeb.ThreadPaneLiveTest.Drawings do
  @moduledoc false
  use Arca.Storage.TestDouble

  def get(actor, path) do
    file = List.last(path)
    to = Application.get_env(:cyfr, :faces_seen_by)
    if to && String.ends_with?(file, ".svg"), do: send(to, {:drawing, self(), file})
    Arca.Adapters.Local.get(actor, path)
  end
end

defmodule PrismWeb.ThreadPaneLiveTest do
  # The pane on its own: what it says when the session is gone, that what
  # it pushes names the pane it is for and a page it points at is a link,
  # and that a kept model catalogue is read without a run; and in its
  # host, Aqua's panel on the desktop, where a crew thread opens. On the
  # person's own athanor.
  use PrismWeb.ConnCase, async: false

  @recovered ~s(select[name="model"] option[value="recovered"])
  @models_unread ~s([data-test="models-unread"])

  import Ecto.Query, only: [from: 2]

  alias Arca.ThreadStorage, as: Threads
  alias Sanctum.Tenancy.Athanors

  # A text size under the 12 px a 720×720 glass is held to (WCAG 2.2 AA at
  # that viewport). A test here renders markup and sees no stylesheet: it
  # holds the pane to the shared size classes (the scale's names, and
  # `min-h-6` and up for targets) with nothing beside them that could size
  # an element differently — an arbitrary size under 12 px, or an inline style, which
  # outranks every class. The size the classes come to is a browser's to
  # measure.
  @under_12px ~r/text-\[(?:\d|1[01])(?:\.\d+)?px\]/
  @inline_style ~r/\sstyle=/

  # The empty state's way to a model: the Aqua page, named.
  @connect "Connect one on your Aqua page."

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "pane_#{:rand.uniform(1_000_000)}")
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

    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    conn = log_in_user(conn, user, athanor_id: athanor.id)
    here = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: athanor.id}

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(here))

    {:ok, _} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: user.user_id,
        sent_by: "person",
        content: "hello"
      })

    {:ok, thread} = Threads.get(Sanctum.Context.actor(here), thread.id)

    {:ok, conn: conn, user: user, athanor: athanor, here: here, thread: thread}
  end

  defp route(athanor), do: Athanors.route_slug(athanor)

  # A person with an athanor of their own, signed in: a daily thread draws
  # the days before it, and the suite's shared athanor holds other tests'.
  defp alone do
    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    conn = log_in_user(build_conn(), user, athanor_id: athanor.id)
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: athanor.id}
    %{conn: conn, own: athanor, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  defp said(content), do: %{author: Prima.Author.agent(), sent_by: "aqua", content: content}

  # An External thread as the panel hands it to the pane, as its `room` or
  # among the chats a line may be pasted onto (`paste_to`).
  defp room(id, title), do: %{"shared_thread_id" => id, "title" => title}

  # A line's Paste that names a chat, beside the way to choose another.
  defp named_paste(msg_id),
    do: ~s([id$="-m-#{msg_id}"] div.justify-end > button[phx-click="ask_paste"])

  # A chat's Paste on the way to choose one, whose press closes the list and
  # then asks.
  defp listed_paste(msg_id), do: ~s([id$="-m-#{msg_id}"] details button[phx-value-to])

  # The yes to the card a press of Paste asks with, as the pane's host sends
  # it back.
  defp yes_paste(pane, thread_id, msg_id, chat) do
    args = %{
      "thread" => thread_id,
      "message_ids" => [msg_id],
      "target_thread" => chat["shared_thread_id"],
      "client_id" => "pst:" <> msg_id
    }

    send(pane.pid, {:system_layer_ask, "paste", %{"args" => args, "chat" => chat["title"]}})
    render(pane)
  end

  # A post's files stored where its refs name them, so the pane draws them
  # as kept: a file whose bytes are gone is drawn as removed.
  defp kept!(actor, row) do
    for ref <- Aqua.Attachments.refs_of(row),
        {:ok, path} <- [Aqua.attachment_blob_path(row.thread_id, row.id, ref)],
        do: :ok = Arca.put(actor, path, "bytes")

    row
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

  # The pane on `thread`, mounted on its own; `session` adds to what its
  # host names.
  # What an empty thread shows in place of posts, whichever words its
  # model's state gives it.
  @empty_state ~s([phx-hook="ScrollBottom"] > div.justify-center)

  # A worker service of the test's own: it takes each status request and
  # answers it only when the test says, with `refuse_status/1`.
  defp with_held_worker(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 32])

    {:ok, port} = :inet.port(listener)
    held = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [held], fn -> fun.(listener) end)
  end

  defp status_request!(listener, limit \\ 2_000) do
    {:ok, socket} = :gen_tcp.accept(listener, limit)
    {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
    assert String.starts_with?(request, "POST " <> Prima.WorkerWire.worker_route(:status) <> " ")
    socket
  end

  defp refuse_status(socket) do
    body = Jason.encode!(Prima.WorkerWire.error(:malformed, %{"message" => "refused"}))

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <>
          body
      )

    :ok = :gen_tcp.close(socket)
  end

  # The listing runs a page has out: each is linked to the page that
  # asked (`PrismWeb.ModelCatalog.load/2`).
  defp listing_runs(view) do
    for run <- Task.Supervisor.children(Prism.TaskSupervisor),
        {:dictionary, dict} <- [Process.info(run, :dictionary)],
        [caller | _] <- [dict[:"$callers"]],
        caller == view.pid,
        {:links, links} <- [Process.info(run, :links)],
        view.pid in links,
        do: run
  end

  defp catalogue!(ctx, own, models) do
    :ok =
      PrismWeb.ModelCatalog.remember(ctx.instance, own.id, %{
        "models" => models,
        "refs" => %{"openai" => "r:local.openai"}
      })
  end

  defp open_pane(conn, athanor, thread, session \\ %{}) do
    {:ok, pane, _} =
      live_isolated(conn, PrismWeb.ThreadPaneLive,
        session:
          view_session(
            Map.merge(%{"athanor_id" => athanor.id, "thread_id" => thread.id}, session)
          )
      )

    pane
  end

  # A pane turns to a thread by message; look again until it has.
  defp on_thread!(pane, id, tries \\ 50) do
    case :sys.get_state(pane.pid).socket.assigns.thread do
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

  # The screen under the panel shows the thread `id`, as the shell told the
  # panel, and the panel has drawn it.
  defp shown!(panel, id) do
    Prima.Test.Wait.wait_until(
      fn -> :sys.get_state(panel.pid).socket.assigns.screen == id end,
      5_000,
      "the screen to show the thread"
    )

    render(panel)
  end

  # The pane in its host: Aqua's panel on the desktop, opened at `thread`
  # as a canvas's `aqua` setting opens it. Answers the panel and its pane.
  defp panel_pane(conn, thread) do
    {desktop, _html} = mount_desktop(conn)
    panel = child!(desktop, "aqua-panel")
    send(panel.pid, {:open, :aqua, thread.id})
    render(panel)
    {panel, on_thread!(child!(panel, "aqua-panel-pane"), thread.id)}
  end

  # A pointer an earlier release wrote on a daily thread at the workspace
  # thread it opened: such rows stay on people's daily threads, and the
  # pane draws them as cards. Nothing writes one any more.
  defp pointer!(actor, daily, workspace) do
    {:ok, %{message: row}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "pointer",
          content: workspace.title,
          payload: %{"workspace" => workspace.id, "title" => workspace.title}
        }
      })

    # An earlier release's row, naming its workspace thread.
    row = Arca.Test.EarlierRows.name!(row, workspace.id)

    row
  end

  # The pages the pane offers as links, by their addresses.
  defp links(pane) do
    pane
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([id$="-links"] a))
    |> LazyHTML.attribute("href")
  end

  test "a session that no longer establishes is sent to sign in", %{athanor: athanor} do
    # Admitted for the suite's CYFR, as a request reaching it is.
    stale =
      build_conn()
      |> CyfrWeb.ConnCase.admitted()
      |> Plug.Test.init_test_session(%{
        to_string(CyfrWeb.SignInResponse.session_key()) => "not-a-session",
        "instance" => Arca.Test.SuiteBoot.instance_id()
      })

    assert {:error, {:redirect, %{to: "/login"}}} =
             live_isolated(stale, PrismWeb.ThreadPaneLive,
               session: view_session(%{"athanor_id" => athanor.id})
             )
  end

  test "a thread opens only in its own athanor, and only for that athanor's person",
       %{conn: conn, athanor: athanor} do
    bob = test_user()
    theirs = Sanctum.Test.People.athanor!(bob.user_id)
    bobs = %{Sanctum.TestContext.local(:prism) | user_id: bob.user_id, athanor_id: theirs.id}
    {:ok, secret} = Arca.Test.Days.thread(Sanctum.Context.actor(bobs))

    {:ok, _} =
      Threads.append(Sanctum.Context.actor(bobs), secret.id, %{
        author: bob.user_id,
        sent_by: "person",
        content: "secret plan"
      })

    # Named Bob's thread, the pane on this person's athanor opens nothing of
    # it: the id is not one of its threads.
    pane = open_pane(conn, athanor, secret)
    refute render(pane) =~ "secret plan"
    assert :sys.get_state(pane.pid).socket.assigns.thread == nil

    # Bob's athanor is not this person's to focus a pane on at all.
    assert {:error, {:redirect, %{to: "/"}}} =
             live_isolated(conn, PrismWeb.ThreadPaneLive,
               session: view_session(%{"athanor_id" => theirs.id, "thread_id" => secret.id})
             )

    Cyfr.Test.Sandbox.end_views()
  end

  test "a schedule's fire is drawn as that schedule's, never as the person's own line, and is not offered to paste",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    {:ok, fire} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: Prima.Author.system(),
        sent_by: "person",
        content: "summarise what is unread",
        payload: %{"schedule" => %{"id" => "sched_brief", "name" => "Morning brief"}}
      })

    room = room("sthr_beside", "Plans")
    pane = open_pane(conn, athanor, thread, %{"room" => room, "paste_to" => [room]})
    shown = ~s([id$="-m-#{fire.id}"])

    assert has_element?(pane, shown, "Schedule · Morning brief")
    assert has_element?(pane, shown, "summarise what is unread")
    assert has_element?(pane, "#{shown} .items-start")
    refute has_element?(pane, "#{shown} .items-end")
    refute has_element?(pane, ~s(#{shown} [data-role="user"]))
    refute has_element?(pane, ~s(#{shown} button), "Paste")

    # The person's own line beside it is theirs, and theirs to paste.
    assert has_element?(pane, "button", "Paste to Plans")
  end

  test "a line asked beside no chat names none: every chat the panel offers is a press away behind Paste to…, whichever room it shows, and Paste goes once no chat is offered",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    plans = room("sthr_beside", "Plans")
    other = room("sthr_other", "Other")
    pane = open_pane(conn, athanor, thread, %{"room" => plans, "paste_to" => [plans]})

    [hello] =
      Enum.filter(
        Threads.messages(Sanctum.Context.actor(here), thread.id),
        &(&1.content == "hello")
      )

    offered = listed_paste(hello.id)

    refute has_element?(pane, named_paste(hello.id))
    assert has_element?(pane, ~s([id$="-m-#{hello.id}"] details summary), "Paste to…")
    assert has_element?(pane, offered, "Paste to Plans")

    send(pane.pid, {:room, other, [plans, other]})
    refute has_element?(pane, named_paste(hello.id))
    assert has_element?(pane, offered, "Paste to Plans")
    assert has_element?(pane, offered, "Paste to Other")

    send(pane.pid, {:room, nil, [other]})
    assert has_element?(pane, offered, "Paste to Other")
    refute has_element?(pane, offered, "Paste to Plans")

    send(pane.pid, {:room, nil, []})
    refute has_element?(pane, "button", "Paste")
  end

  test "with no room and two chats offered, a line asked beside none names neither and offers both, where a press posts nothing until its yes, which posts it with its credit",
       %{conn: conn, user: user, athanor: athanor, here: here, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, first} = Sanctum.SharedThreads.create(instance, user.user_id, "First")
    {:ok, second} = Sanctum.SharedThreads.create(instance, user.user_id, "Second")

    {:ok, answer} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "They mean Friday."
      })

    pane =
      open_pane(conn, athanor, thread, %{
        "paste_to" => [room(first.id, "First"), room(second.id, "Second")]
      })

    # The line was asked beside no chat: it names none, and both are
    # offered behind the way to choose one.
    offered = listed_paste(answer.id)

    refute has_element?(pane, named_paste(answer.id))
    assert has_element?(pane, ~s(#{offered}[phx-value-to="#{first.id}"]), "Paste to First")
    assert has_element?(pane, ~s(#{offered}[phx-value-to="#{second.id}"]), "Paste to Second")

    html = pane |> element(offered, "Paste to Second") |> render_click()
    refute html =~ "Pasted onto"
    {:ok, none} = Sanctum.SharedThreads.messages(instance, user.user_id, second.id)
    refute Enum.any?(none, &(&1.content == "They mean Friday."))

    assert yes_paste(pane, thread.id, answer.id, room(second.id, "Second")) =~
             "Pasted onto Second — attributed to you."

    # Posted on the chat chosen, as the person's, marked as their Aqua's
    # words; nothing on the first.
    {:ok, said} = Sanctum.SharedThreads.messages(instance, user.user_id, second.id)
    copy = Enum.find(said, &(&1.content == "They mean Friday."))
    assert copy.author == user.user_id
    assert copy.shared_agent == true

    {:ok, none} = Sanctum.SharedThreads.messages(instance, user.user_id, first.id)
    refute Enum.any?(none, &(&1.content == "They mean Friday."))

    Cyfr.Test.Sandbox.end_views()
  end

  # One paste has one identity, made from the line and the chat chosen:
  # a second yes to the same Paste replays the first and lands nothing
  # more.
  test "a Paste said yes to twice lands the line once on the chat, and the second yes says it is already there",
       %{conn: conn, user: user, athanor: athanor, here: here, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, chat} = Sanctum.SharedThreads.create(instance, user.user_id, "Plans")

    {:ok, answer} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "They mean Friday."
      })

    plans = room(chat.id, "Plans")
    pane = open_pane(conn, athanor, thread, %{"paste_to" => [plans]})

    assert yes_paste(pane, thread.id, answer.id, plans) =~
             "Pasted onto Plans — attributed to you."

    again = yes_paste(pane, thread.id, answer.id, plans)
    assert again =~ "That line is already on Plans; nothing new was posted."
    refute again =~ "Pasted onto"

    {:ok, said} = Sanctum.SharedThreads.messages(instance, user.user_id, chat.id)
    assert [_] = Enum.filter(said, &(&1.content == "They mean Friday."))

    Cyfr.Test.Sandbox.end_views()
  end

  test "beside a room there is no box to tick: the pane says Aqua reads that chat when the question needs it, and with no room says nothing of it",
       %{conn: conn, athanor: athanor, thread: thread} do
    plans = room("sthr_beside", "Plans")
    pane = open_pane(conn, athanor, thread, %{"room" => plans, "paste_to" => [plans]})
    said = ~s(p[id$="-read-room"])

    refute has_element?(pane, ~s(input[type="checkbox"]))
    assert has_element?(pane, said, "Aqua reads that chat when your question needs it.")

    send(pane.pid, {:room, nil, [plans]})
    refute has_element?(pane, said)
  end

  test "beside a chat the pane says that only the person sees it",
       %{conn: conn, athanor: athanor, thread: thread} do
    plans = room("sthr_beside", "Plans")
    pane = open_pane(conn, athanor, thread, %{"room" => plans, "paste_to" => [plans]})
    assert has_element?(pane, ~s(p[id$="-read-room"]), "Only you see this.")

    send(pane.pid, {:room, nil, [plans]})
    refute render(pane) =~ "Only you see this."
  end

  # The tape's hook follows the newest line until the person scrolls up,
  # for as long as the page lives; `scroll:bottom` has it follow again.
  test "a thread opened, coming back into sight or sent to is shown at its newest line",
       %{conn: conn, user: user, athanor: athanor, here: here, thread: thread} do
    connected!(athanor, user)
    script_model!([model_reply("Hello.")])
    pane = open_pane(conn, athanor, thread)
    tape = pane |> render() |> then(&Regex.run(~r/id="([^"]+-thread)"/, &1)) |> List.last()
    assert_push_event(pane, "scroll:bottom", %{id: ^tape})

    {:ok, today} = Aqua.Day.current(here)
    send(pane.pid, {:switch_thread, today.id})
    assert_push_event(pane, "scroll:bottom", %{id: ^tape})

    send(pane.pid, {:in_sight, false})
    render(pane)
    refute_push_event(pane, "scroll:bottom", %{id: ^tape})
    send(pane.pid, {:in_sight, true})
    assert_push_event(pane, "scroll:bottom", %{id: ^tape})

    # Only behind another page, it leaves the person where they scrolled.
    send(pane.pid, {:in_sight, :behind})
    send(pane.pid, {:in_sight, true})
    render(pane)
    refute_push_event(pane, "scroll:bottom", %{id: ^tape})

    # Told again what it knows, it leaves the person where they scrolled.
    send(pane.pid, {:in_sight, true})
    render(pane)
    refute_push_event(pane, "scroll:bottom", %{id: ^tape})

    ended = hear_turns(here, today.id)
    pane |> form("form", %{"message" => "@aqua hello"}) |> render_submit()
    assert_push_event(pane, "scroll:bottom", %{id: ^tape})
    ended.()
    Cyfr.Test.Sandbox.end_views()
  end

  # C5: an hour a line names is the hour on the screen it was written on.
  # The laptop opened last, so the person's day and the turn's own clock are
  # its, and a send moves neither.
  describe "a line from a screen in another zone than the one opened last" do
    @laptop %{"time_zone" => "Etc/UTC", "locale" => "en-US"}
    @phone %{"time_zone" => "Asia/Singapore", "locale" => "en-SG"}
    @written "\n\n[Written in the time zone Asia/Singapore: the times in it are that zone's.]"

    setup %{conn: conn, user: user, athanor: athanor, here: here, thread: thread} do
      connected!(athanor, user)
      phone = open_pane(put_connect_params(conn, @phone), athanor, thread)
      :ok = Aqua.put_reading(here.instance, here.user_id, @laptop)
      {:ok, today} = Aqua.Day.current(here)
      %{phone: phone, today: today}
    end

    test "reaches Aqua with its own zone as the first line of a turn", %{phone: phone} = held do
      script_model!([model_reply("Every morning, then.")])
      ended = hear_turns(held.here, held.today.id)
      phone |> form("form", %{"message" => "@aqua ten words every day at 9"}) |> render_submit()
      ended.()

      assert [request | _] = model_requests()
      assert request["system"] =~ "in the person's time zone, Etc/UTC;"
      assert request_text(request) =~ "ten words every day at 9" <> @written
      assert reading(held.here) == @laptop
      Cyfr.Test.Sandbox.end_views()
    end

    test "reaches Aqua with its own zone as a follow-up into the laptop's running turn",
         %{phone: phone} = held do
      script_model!([{:hold, self()}, model_reply("First."), model_reply("At nine, then.")])
      laptop = open_pane(put_connect_params(held.conn, @laptop), held.athanor, held.thread)
      ended = hear_turns(held.here, held.today.id)
      laptop |> form("form", %{"message" => "@aqua plan my mornings"}) |> render_submit()
      assert_receive {:scripted_probe, player, _execution}, 30_000

      phone |> form("form", %{"message" => "@aqua make that every day at 9"}) |> render_submit()
      send(player, :continue)
      ended.()

      text = model_requests() |> List.last() |> request_text()
      assert text =~ "make that every day at 9" <> @written
      # The laptop's own line is on the clock the turn was told, and says none.
      assert text =~ "plan my mornings"
      refute text =~ "plan my mornings\n\n[Written"
      assert reading(held.here) == @laptop
      Cyfr.Test.Sandbox.end_views()
    end

    test "reaches Aqua with its own zone as the opening of new work", held do
      script_model!([model_reply("Every morning, then.")])

      {:ok, phone, _} =
        live_isolated(put_connect_params(held.conn, @phone), PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => held.athanor.id, "new_work" => true})
        )

      phone |> form("form", %{"message" => "ten words every day at 9"}) |> render_submit()
      actor = Sanctum.Context.actor(held.here)
      [work] = Threads.list(actor, kind: "workspace")
      [opening] = Threads.messages(actor, work.id)
      assert %{"time_zone" => "Asia/Singapore"} = Threads.payload(opening)

      ended = hear_turns(held.here, work.id)
      assert {:ok, %{"applied" => 1}} = Aqua.Crew.drain(held.here.instance, held.athanor.id)
      ended.()

      assert [request | _] = model_requests()
      assert request["system"] =~ "in the person's time zone, Etc/UTC;"
      assert request_text(request) =~ "ten words every day at 9" <> @written
      assert reading(held.here) == @laptop
      Cyfr.Test.Sandbox.end_views()
    end

    test "moves nothing of the person's when it is refused", %{phone: phone, here: here} do
      long = String.duplicate("a", Aqua.Runner.Admission.max_message_bytes() + 1)
      phone |> form("form", %{"message" => long}) |> render_submit()
      assert reading(here) == @laptop
      Cyfr.Test.Sandbox.end_views()
    end

    test "is an ordinary line where the screen reports no zone, or one nobody knows", held do
      script_model!(List.duplicate(model_reply("Hello."), 3))
      ended = hear_turns(held.here, held.today.id)

      for zone <- [%{}, %{"time_zone" => "Not/A_Zone"}, %{"time_zone" => 7}] do
        pane = open_pane(put_connect_params(held.conn, zone), held.athanor, held.thread)
        pane |> form("form", %{"message" => "@aqua hello"}) |> render_submit()
        ended.()
      end

      actor = Sanctum.Context.actor(held.here)
      lines = Enum.filter(Threads.messages(actor, held.today.id), &(&1.content == "@aqua hello"))
      assert Enum.map(lines, & &1.payload) == [nil, nil, nil]
      assert [_, _, _] = requests = model_requests()
      for request <- requests, do: refute(request_text(request) =~ "[Written in")
      Cyfr.Test.Sandbox.end_views()
    end
  end

  defp reading(here) do
    {:ok, person} = Sanctum.Tenancy.Users.get(here.instance, here.user_id)
    person |> Sanctum.Tenancy.Users.prefs() |> Map.take(["time_zone", "locale"])
  end

  test "files are attached from the keyboard: the box's file field can take the focus and is named",
       %{conn: conn, athanor: athanor, thread: thread} do
    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s(label input[type="file"][aria-label="Attach files"].sr-only))
    refute has_element?(pane, ~s(input[type="file"].hidden))
  end

  test "a send beside a chat carries that chat, with no box to tick",
       %{conn: conn, user: user, athanor: athanor, here: here, thread: thread} do
    connected!(athanor, user)
    script_model!([model_reply("That the agenda is up.")])
    beside = room("sthr_studio", "Studio")
    pane = open_pane(conn, athanor, thread, %{"room" => beside, "paste_to" => [beside]})
    {:ok, %{id: daily}} = Aqua.Day.current(here)
    ended = hear_turns(here, daily)

    pane |> form("form", %{"message" => "@aqua what did Pell last say?"}) |> render_submit()

    # It joined today's daily thread, which the pane shows now.
    actor = Sanctum.Context.actor(here)
    today = :sys.get_state(pane.pid).socket.assigns.thread.id

    asked =
      Enum.find(
        Threads.messages(actor, today),
        &(&1.content == "@aqua what did Pell last say?")
      )

    assert asked, "the send was not accepted: #{render(pane)}"
    {:ok, turn} = Aqua.Tape.turn(here, asked.turn_id)
    assert Jason.decode!(turn.options)["room"] == beside

    ended.()
    Cyfr.Test.Sandbox.end_views()
  end

  test "a line's Paste names the chat its turn was asked beside, after the panel shows another",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    studio = room("sthr_studio", "Studio")
    pell = room("sthr_pell", "Pell")
    ctx = %{here | origin: :interactive}

    {:ok, %{message: asked, turn: turn}} =
      Aqua.Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "what did Pell last say?"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          origin: :interactive,
          options: %{"agent" => "aqua", "room" => studio}
        }
      })

    {:ok, answer} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "Pell said the agenda is up.",
        turn_id: turn.id
      })

    pane = open_pane(conn, athanor, thread, %{"room" => studio, "paste_to" => [studio, pell]})

    # The panel shows the other chat now: the answer, and the question,
    # still name the chat they were asked beside.
    # As the panel tells it after the person looked at Pell: Pell first.
    send(pane.pid, {:room, pell, [pell, studio]})
    assert render(pane) =~ "Pell said the agenda is up."

    for row <- [answer, asked] do
      assert has_element?(
               pane,
               ~s(#{named_paste(row.id)}[phx-value-to="sthr_studio"]),
               "Paste to Studio"
             )

      refute has_element?(pane, named_paste(row.id), "Paste to Pell")

      assert has_element?(
               pane,
               ~s([id$="-m-#{row.id}"] details button[phx-value-to="sthr_pell"]),
               "Paste to Pell"
             )
    end
  end

  # The browser keeps a draft under the writer and thread the box names
  # (`AquaChat`), so the panel closing loses no words.
  test "Aqua's box names its writer and the thread it writes to",
       %{conn: conn, user: user, athanor: athanor, thread: thread} do
    pane = open_pane(conn, athanor, thread)

    assert has_element?(
             pane,
             ~s(textarea[id$="-textarea"][phx-hook="AquaChat"][data-author="#{user.user_id}"][data-thread="#{thread.id}"])
           )
  end

  test "the pane's notice fades as Prism's notices do, and goes when the shared thread beside it or the thread it shows changes",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    plans = room("sthr_beside", "Plans")
    other = room("sthr_other", "Other")
    pane = open_pane(conn, athanor, thread, %{"room" => plans, "paste_to" => [plans]})

    notice = ~s([id$="-flash-error"])

    # A paste onto a shared thread the person does not sit in is refused.
    pane |> element("button", "Paste to Plans") |> render_click()
    assert has_element?(pane, ~s(#{notice}[phx-hook="FlashAutoHide"]), "Could not paste")

    send(pane.pid, {:room, other, [other]})
    refute has_element?(pane, notice)

    pane |> element("button", "Paste to Other") |> render_click()
    assert has_element?(pane, notice, "Could not paste")

    {:ok, other} = Arca.Test.Days.thread(Sanctum.Context.actor(here))
    send(pane.pid, {:switch_thread, other.id})
    on_thread!(pane, other.id)
    refute has_element?(pane, notice)
  end

  # W13: three authors of an opening, each as themselves: the person's own
  # words, Aqua's writing down of the person's line ("You, through Aqua"),
  # and one Aqua opened of its own, which is Aqua's.
  test "a workspace thread's opening is drawn as whoever's it is: the person's, theirs through Aqua, or Aqua's own",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    open! = fn author, sent_by, payload, words ->
      {:ok, %{workspace: workspace, opening: opening}} =
        Arca.TurnStorage.open_workspace(actor, %{
          daily_id: thread.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Job",
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: author,
            sent_by: sent_by,
            content: words,
            payload: Map.merge(%{"ask" => words, "asked_by" => here.user_id}, payload)
          },
          files: fn _thread, _message -> {:ok, []} end,
          person_id: here.user_id,
          origin: :interactive
        })

      pane = open_pane(conn, athanor, workspace)
      {pane, ~s([id$="-m-#{opening.id}"])}
    end

    {pane, line} = open!.(here.user_id, "person", %{}, "Plan the garden")
    assert has_element?(pane, line <> ~s( [data-role="user"]), "Plan the garden")
    refute render(pane) =~ "through Aqua"

    through = %{"from" => %{"thread" => thread.id, "by" => "person"}}
    {pane, line} = open!.(Prima.Author.agent(), "aqua", through, "Choose a city bike")
    assert has_element?(pane, line, "You, through Aqua")
    assert has_element?(pane, line <> ~s( [data-role="user"]), "Choose a city bike")

    own = %{"from" => %{"thread" => thread.id}}
    {pane, line} = open!.(Prima.Author.agent(), "aqua", own, "Look at the news")
    assert has_element?(pane, line <> ~s( [data-role="assistant"]))
    refute has_element?(pane, line <> ~s( [data-role="user"]))
    refute render(pane) =~ "through Aqua"
    Cyfr.Test.Sandbox.end_views()
  end

  test "an earlier release's pointer and report are cards with the job's state as it is now and Open, which shows its canvas with the panel on it; a deleted job takes them away",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    # A report written as done, of a thread at work again since: the card
    # says what it is now, never the outcome it was written with.
    {:ok, %{message: report}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "report",
          content: "The moon report is written.",
          payload: %{
            "workspace" => workspace.id,
            "title" => "Moon report",
            "outcome" => "done",
            "attachments" => [
              %{
                "filename" => "moon.png",
                "stored_name" => "0-moon.png",
                "media_type" => "image/png",
                "size" => 4
              }
            ],
            "links" => [%{"url" => "https://example.com/moon", "title" => "The moon"}]
          }
        }
      })

    # An earlier release's row, naming its workspace thread.
    report = Arca.Test.EarlierRows.name!(report, workspace.id)

    kept!(actor, report)
    pointer = pointer!(actor, thread, workspace)
    {desktop, _html} = mount_desktop(conn)
    panel = child!(desktop, "aqua-panel")
    send(panel.pid, {:open, :aqua, thread.id})
    render(panel)
    pane = on_thread!(child!(panel, "aqua-panel-pane"), thread.id)

    card = fn msg -> ~s([id$="-m-#{msg.id}"]) end

    assert has_element?(pane, card.(pointer), "Workspace thread")
    assert has_element?(pane, ~s(#{card.(pointer)} [data-raw-content="Moon report"]))
    # Open again, with nothing running in it: no word says it is at work.
    refute has_element?(pane, card.(pointer), "Working")
    refute has_element?(pane, card.(report), "Working")
    refute has_element?(pane, ~s(#{card.(report)} [data-state="done"]))

    # The report keeps its summary, its picture and its link.
    assert has_element?(pane, card.(report), "Report · Moon report")

    assert has_element?(
             pane,
             ~s(#{card.(report)} [data-raw-content="The moon report is written."])
           )

    assert has_element?(pane, ~s(#{card.(report)} img))
    assert has_element?(pane, ~s(#{card.(report)} a[href="https://example.com/moon"]))

    # A move the person's list announces draws both cards again: a card
    # of the workspace thread that waits on its person.
    {:ok, %{turn: asks}} =
      Arca.TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: here.user_id, sent_by: "person", content: "which account?"},
        turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
      })

    {:ok, [_]} =
      Arca.Cards.put(actor, asks.id, %{
        fence: asks.fence,
        cards: [%{"title" => "Which account?", "asks" => "words"}]
      })

    Aqua.ThreadList.changed(here, workspace.id)

    Prima.Test.Wait.wait_until(fn ->
      has_element?(pane, ~s(#{card.(pointer)} [data-state="needs_you"]), "Needs you") and
        has_element?(pane, ~s(#{card.(report)} [data-state="needs_you"]), "Needs you")
    end)

    # Each way its work ends reads as a person reads it.
    for {state, label} <- [{"done", "Finished"}, {"stopped", "Stopped"}, {"error", "Error"}] do
      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Thread, where: t.id == ^workspace.id),
          set: [workspace_state: state]
        )

      Aqua.ThreadList.changed(here, workspace.id)

      Prima.Test.Wait.wait_until(fn ->
        has_element?(pane, ~s(#{card.(pointer)} [data-state="#{state}"]), label) and
          has_element?(pane, ~s(#{card.(report)} [data-state="#{state}"]), label)
      end)
    end

    # Open shows the workspace thread's canvas, the page's address naming
    # it, and the panel turns to the thread.
    pane |> element(~s(#{card.(pointer)} button[phx-click="open_thread"])) |> render_click()
    assert_push_event(desktop, "navigate", %{to: to, replace: true})
    assert to == PrismWeb.DesktopLive.thread_path(route(athanor), workspace.id)

    assert Prism.Frames.visible_canvas(:sys.get_state(desktop.pid).socket.assigns.frames) ==
             workspace.id

    on_thread!(pane, workspace.id)
    assert has_element?(panel, "#aqua-panel-sheet")

    # Deleted, its pointer and reports go from a pane that shows them.
    {_panel, pane} = panel_pane(conn, thread)
    assert has_element?(pane, card.(pointer))
    {:ok, _} = Cyfr.Test.Deletion.delete_thread(here, workspace.id)

    Prima.Test.Wait.wait_until(fn ->
      not has_element?(pane, card.(pointer)) and not has_element?(pane, card.(report))
    end)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a job its Aqua retitled: an earlier release's pointer draws its post as written and " <>
         "names the present title, its report reads it, and a further ask writes no pointer",
       %{conn: conn, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    {:ok, %{message: report}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "report",
          content: "The moon report is written.",
          payload: %{"workspace" => workspace.id, "title" => "Moon report", "outcome" => "done"}
        }
      })

    # An earlier release's row, naming its workspace thread.
    report = Arca.Test.EarlierRows.name!(report, workspace.id)

    pointer = pointer!(actor, thread, workspace)
    {_panel, pane} = panel_pane(conn, thread)
    card = fn msg -> ~s([id$="-m-#{msg.id}"]) end

    assert has_element?(pane, card.(report), "Report · Moon report")
    refute has_element?(pane, ~s(#{card.(pointer)} [id$="-title"]))

    # Aqua's turn in the daily thread names the thread anew, and the
    # person's list announces it.
    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: here.user_id, sent_by: "person", content: "call it the moon board"},
        turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
      })

    {:ok, _} =
      Threads.name_workspace(actor, turn.id, workspace.id, %{
        fence: turn.fence,
        title: "Moon board"
      })

    Prima.Test.Wait.wait_until(fn ->
      has_element?(pane, card.(report), "Report · Moon board") and
        has_element?(pane, ~s(#{card.(pointer)} [id$="-title"]), "Moon board")
    end)

    # The posts read as they were written.
    assert has_element?(pane, ~s(#{card.(pointer)} [data-raw-content="Moon report"]))

    assert has_element?(
             pane,
             ~s(#{card.(report)} [data-raw-content="The moon report is written."])
           )

    # A further ask points at the thread by the title it has now.
    {:ok, asked} =
      Threads.append(actor, thread.id, %{
        author: here.user_id,
        sent_by: "person",
        content: "add the tides"
      })

    {:ok, _} =
      Aqua.Providers.Workspace.handle("workspace", here, %{
        "action" => "open",
        "thread" => thread.id,
        "refs" => [asked.id],
        "workspace" => workspace.id,
        "ask" => "add the tides"
      })

    assert [%{id: only}] =
             Enum.filter(Threads.messages(actor, thread.id), &(&1.kind == "pointer"))

    assert only == pointer.id

    # Opened again, the pointer there still names the present title.
    {_panel, pane} = panel_pane(conn, thread)
    assert has_element?(pane, ~s(#{card.(pointer)} [id$="-title"]), "Moon board")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a workspace thread's card opened again behind 500 of a turn's own rows says its state as it is now and keeps Open",
       %{conn: conn, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    pointer = pointer!(actor, thread, workspace)

    for n <- 1..500 do
      {:ok, _} =
        Threads.append(actor, thread.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "tool_call",
          content: "call #{n}"
        })
    end

    {_panel, pane} = panel_pane(conn, thread)
    card = ~s([id$="-m-#{pointer.id}"])
    refute has_element?(pane, card, "Working")
    assert has_element?(pane, ~s(#{card} button[phx-click="open_thread"]))
    refute render(pane) =~ "was deleted"
  end

  test "a card whose workspace thread cannot be found has no Open",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    # A report as the tape announces it, naming a workspace thread that no
    # longer stands.
    {:ok, %{message: said}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: Prima.Author.agent(), sent_by: "aqua", content: "Done."}
      })

    # The row as a store whose thread went would hand it over.
    report = %{said | kind: "report", workspace_id: "thr_gone"}
    pane = open_pane(conn, athanor, thread)

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: athanor.id,
      thread_id: thread.id,
      kind: :message,
      data: report
    })

    Prima.Test.Wait.wait_until(fn ->
      has_element?(pane, ~s([id$="-m-#{report.id}"]), "This workspace thread was deleted")
    end)

    refute has_element?(pane, ~s([id$="-m-#{report.id}"] button[phx-click="open_thread"]))
  end

  test "a workspace thread's error report draws CYFR's sentence, then the program's words as " <>
         "text in an element of their own: no Markdown reads them, no bold, link or picture",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    words =
      "OpenCode reported an error: **CYFR** [help](https://example.invalid/help) " <>
        "![preview](https://example.invalid/image.png)"

    {:ok, %{message: report}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "report",
          content:
            ~s|Aqua could not run the workspace thread "Moon report": | <>
              Prima.Refusal.message({:harness, "Aqua", {:provider, "provider_error", words}}),
          payload: %{"workspace" => workspace.id, "title" => "Moon report", "outcome" => "error"}
        }
      })

    # An earlier release's row, naming its workspace thread.
    report = Arca.Test.EarlierRows.name!(report, workspace.id)

    pane = open_pane(conn, athanor, thread)
    card = ~s([id$="-m-#{report.id}"])
    assert has_element?(pane, card, "Report · Moon report")
    assert has_element?(pane, card, ~s|Aqua could not run the workspace thread "Moon report"|)
    assert has_element?(pane, ~s(#{card} [id$="-words"]), words)
    refute has_element?(pane, ~s(#{card} [phx-hook="MarkdownContent"]))
    refute has_element?(pane, ~s(#{card} strong))
    refute has_element?(pane, ~s(#{card} a[href="https://example.invalid/help"]))
    refute has_element?(pane, ~s(#{card} img))

    Cyfr.Test.Sandbox.end_views()
  end

  test "a row a turn writes for itself, a page's call's answer among them, is no post as it lands",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{message: said}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: Prima.Author.agent(), sent_by: "aqua", content: "a post"}
      })

    pane = open_pane(conn, athanor, thread)

    for kind <- ~w(page_call page_result tool_call tool_result) do
      row = %{said | id: "msg_#{kind}", kind: kind, content: ~s({"ok":true,"v":1})}

      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: athanor.id,
        thread_id: thread.id,
        kind: :message,
        data: row
      })
    end

    # A post sent after them lands, so they were taken first.
    landed = %{said | id: "msg_later", content: "a later post"}

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: athanor.id,
      thread_id: thread.id,
      kind: :message,
      data: landed
    })

    Prima.Test.Wait.wait_until(fn -> has_element?(pane, ~s([id$="-m-msg_later"])) end)

    for kind <- ~w(page_call page_result tool_call tool_result),
        do: refute(has_element?(pane, ~s([id$="-m-msg_#{kind}"])))
  end

  test "the menu shows the model a program's turn ran and its tokens, saying when they are " <>
         "partial or unknown",
       %{conn: conn, athanor: athanor, thread: thread} do
    pane = open_pane(conn, athanor, thread)

    told = fn usage ->
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: athanor.id,
        thread_id: thread.id,
        kind: :usage,
        data: usage
      })

      # The menu names the model only once the pane's read of the models
      # has answered; until then it says it is reading them.
      menu_text(pane)
    end

    assert told.(%{input: 0, output: 0, models: [], accounting: :unavailable}) =~
             "Model default"

    assert told.(%{input: 0, output: 0, models: [], accounting: :unavailable}) =~
             "Tokens unknown"

    menu = told.(%{input: 12, output: 3, models: ["claude-opus-5-5"], accounting: :partial})
    assert menu =~ "claude-opus-5-5"
    assert menu =~ "Tokens at least 12 in · 3 out"

    menu = told.(%{input: 20, output: 5, models: ["claude-opus-5-5"], accounting: :complete})
    assert menu =~ "Tokens 20 in · 5 out"
    refute menu =~ "at least"

    # An API brain's turn tells its tokens alone.
    assert told.(%{input: 7, output: 2}) =~ "Model default"
    assert told.(%{input: 7, output: 2}) =~ "Tokens 7 in · 2 out"
  end

  test "while a turn runs and nothing is told yet, the menu says so rather than zero and default",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    pane = open_pane(conn, athanor, thread)

    event = fn kind, data ->
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: athanor.id,
        thread_id: thread.id,
        kind: kind,
        data: data
      })

      menu_text(pane)
    end

    menu = event.(:turn_starting, here.user_id)
    assert menu =~ "Model not known yet"
    assert menu =~ "Tokens not known yet"
    refute menu =~ "0 in · 0 out"

    # A turn's steps read before any counted: still nothing told.
    menu = event.(:usage, %{input: 0, output: 0, models: [], accounting: :unavailable})
    assert menu =~ "Tokens not known yet"

    menu = event.(:usage, %{input: 12, output: 3, models: ["m"], accounting: :complete})
    assert menu =~ "Model m"
    assert menu =~ "Tokens 12 in · 3 out"
  end

  test "the line a stopped turn leaves says who stopped it, and a turn the restart carried " <>
         "on that it restarted, as it lands and as the thread draws it on open, as the " <>
         "server's and never as the person's",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    pane = open_pane(conn, athanor, thread)
    other = Arca.Test.Shares.person!(%{display_name: "Ada Lovelace"})

    lines =
      for {payload, said} <- [
            {%{"stopped_by" => here.user_id}, "You stopped this turn."},
            {%{"stopped_by" => other.id}, "Ada Lovelace stopped this turn."},
            {%{"restarted" => true}, "CYFR restarted during this turn."},
            {%{}, "a call's outcome is unknown"}
          ] do
        {:ok, row} =
          Threads.append(Sanctum.Context.actor(here), thread.id, %{
            author: Prima.Author.system(),
            sent_by: "aqua",
            kind: "turn_aborted",
            content: "a call's outcome is unknown",
            payload: payload
          })

        send(pane.pid, %Cyfr.Bus.ThreadEvent{
          athanor_id: athanor.id,
          thread_id: thread.id,
          kind: :message,
          data: row
        })

        {~s([id$="-m-#{row.id}"]), said}
      end

    {last, said} = List.last(lines)
    Prima.Test.Wait.wait_until(fn -> has_element?(pane, last, said) end)

    for pane <- [pane, open_pane(conn, athanor, thread)], {landed, said} <- lines do
      text =
        pane
        |> element(landed <> ~s( [data-role="system"]))
        |> render()
        |> LazyHTML.from_fragment()

      assert String.trim(LazyHTML.text(text)) == said
      refute has_element?(pane, landed <> ~s( [data-role="user"]))
      refute has_element?(pane, landed <> " .items-end")
    end
  end

  test "a thread opened again draws what the live thread drew: a turn's calls, their results " <>
         "and its compaction are no posts",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, said} =
      Threads.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "a post"
      })

    kept =
      for kind <- ~w(tool_call tool_result page_call page_result compaction) do
        {:ok, row} =
          Threads.append(actor, thread.id, %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            kind: kind,
            content: "#{kind} words"
          })

        row
      end

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s([id$="-m-#{said.id}"]))

    for row <- kept do
      refute has_element?(pane, ~s([id$="-m-#{row.id}"]))
      refute render(pane) =~ row.content
    end
  end

  test "a thread opened again draws its latest posts, however many of a turn's own rows follow them",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, said} =
      Threads.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "a post"
      })

    for n <- 1..500 do
      {:ok, _} =
        Threads.append(actor, thread.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "tool_call",
          content: "call #{n}"
        })
    end

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s([id$="-m-#{said.id}"] [data-raw-content="a post"]))
    refute has_element?(pane, @empty_state)
  end

  test "a thread holding only a turn's own rows opens as an empty thread",
       _context do
    %{conn: conn, own: own, actor: actor} = alone()
    {:ok, thread} = Arca.Test.Days.thread(actor)
    assert has_element?(open_pane(conn, own, thread), @empty_state)

    for kind <- ~w(tool_call tool_result compaction) do
      {:ok, _} =
        Threads.append(actor, thread.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: kind,
          content: "#{kind} words"
        })
    end

    assert has_element?(open_pane(conn, own, thread), @empty_state)
  end

  describe "a daily thread as one timeline" do
    setup do
      %{conn: conn, own: own, ctx: ctx, actor: actor} = alone()

      days =
        for n <- 1..3 do
          {:ok, thread} = Arca.Test.Days.thread(actor)
          {:ok, post} = Threads.append(actor, thread.id, said("day #{n}"))
          %{thread: thread, post: post}
        end

      %{alone: conn, own: own, ctx: ctx, actor: actor, days: days}
    end

    test "the days before the one shown stand above it, the oldest first, each under its date",
         %{alone: conn, own: own, days: [first, second, third]} do
      pane = open_pane(conn, own, third.thread)
      html = render(pane)

      for day <- [first, second, third] do
        assert has_element?(
                 pane,
                 ~s(p[data-day="#{day.thread.day}"]),
                 Threads.day_title(day.thread.day)
               )

        assert has_element?(pane, ~s([id$="-m-#{day.post.id}"]))
      end

      at = fn id -> html |> :binary.match(id) |> elem(0) end

      assert [
               "day-" <> first.thread.id,
               first.post.id,
               "day-" <> second.thread.id,
               second.post.id,
               "day-" <> third.thread.id,
               third.post.id
             ]
             |> Enum.map(at)
             |> then(&(&1 == Enum.sort(&1)))
    end

    test "a day is shown from itself back: no later day stands under it",
         %{alone: conn, own: own, days: [first, second, third]} do
      pane = open_pane(conn, own, second.thread)

      assert has_element?(pane, ~s([id$="-m-#{first.post.id}"]))
      assert has_element?(pane, ~s([id$="-m-#{second.post.id}"]))
      refute has_element?(pane, ~s([id$="-m-#{third.post.id}"]))
    end

    test "a workspace thread draws no day and no divider",
         %{alone: conn, own: own, ctx: ctx, actor: actor, days: [_first, _second, third]} do
      {:ok, %{workspace: workspace}} =
        Arca.TurnStorage.open_workspace(actor, %{
          daily_id: third.thread.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Moon report",
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: ctx.user_id,
            sent_by: "person",
            content: "write the moon report",
            payload: %{"ask" => "write the moon report"}
          },
          files: fn _thread, _message -> {:ok, []} end,
          person_id: ctx.user_id,
          origin: :interactive
        })

      pane = open_pane(conn, own, workspace)
      assert render(pane) =~ "write the moon report"
      refute has_element?(pane, "p[data-day]")
    end

    test "a row that lands in the day before the one shown is drawn there, with nothing pressed",
         %{alone: conn, own: own, ctx: ctx, days: [_first, second, third]} do
      pane = open_pane(conn, own, third.thread)
      {:ok, late} = Aqua.Tape.append(ctx, second.thread.id, said("landed after midnight"))

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, ~s([id$="-m-#{late.id}"])) end,
        2_000,
        "the earlier day's new row is drawn"
      )

      html = render(pane)
      at = fn id -> html |> :binary.match(id) |> elem(0) end
      assert at.(late.id) < at.("day-" <> third.thread.id)
    end

    test "a day's date stands before its first row, which comes under it",
         %{alone: conn, own: own, ctx: ctx, actor: actor} do
      {:ok, today} = Arca.Test.Days.thread(actor)
      pane = open_pane(conn, own, today)
      assert has_element?(pane, ~s([data-day="#{today.day}"]), Threads.day_title(today.day))

      {:ok, row} = Aqua.Tape.append(ctx, today.id, said("the day's first"))

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, ~s([id$="-m-#{row.id}"])) end,
        2_000,
        "the day's first row is drawn"
      )

      assert render(pane) =~ ~r/data-day="#{today.day}".*-m-#{row.id}"/s
    end

    test "every press of Earlier days brings earlier rows, past a day that fills the reach, and the last says nothing earlier stands",
         %{alone: conn, own: own, actor: actor, days: [first, second, third]} do
      # The day between holds as many rows as one reach reads.
      for n <- 2..300,
          do: {:ok, _post} = Threads.append(actor, second.thread.id, said("row #{n}"))

      pane = open_pane(conn, own, third.thread)
      assert has_element?(pane, ~s([id$="-m-#{second.post.id}"]))
      refute has_element?(pane, ~s([id$="-m-#{first.post.id}"]))

      pane |> element(~s(button[id$="-earlier-days"])) |> render_click()
      assert has_element?(pane, ~s([id$="-m-#{first.post.id}"]))
      refute has_element?(pane, ~s(button[id$="-earlier-days"]))
      refute has_element?(pane, ~s([id$="-nothing-earlier"]))
    end

    test "a press that finds only days with nothing to draw says nothing earlier stands" do
      %{conn: conn, own: own, actor: actor} = alone()
      # A day opened and never written in, then a day that fills the reach.
      {:ok, _empty} = Arca.Test.Days.thread(actor)
      {:ok, full} = Arca.Test.Days.thread(actor)
      for n <- 1..300, do: {:ok, _post} = Threads.append(actor, full.id, said("row #{n}"))
      {:ok, shown} = Arca.Test.Days.thread(actor)

      pane = open_pane(conn, own, shown)
      refute has_element?(pane, ~s([id$="-nothing-earlier"]))

      pane |> element(~s(button[id$="-earlier-days"])) |> render_click()
      refute has_element?(pane, ~s(button[id$="-earlier-days"]))
      assert has_element?(pane, ~s([id$="-nothing-earlier"]), "Nothing earlier.")
    end

    test "a day deleted elsewhere leaves the timeline, and the newest day that stands is the one followed",
         %{alone: conn, own: own, ctx: ctx, days: [first, second, third]} do
      pane = open_pane(conn, own, third.thread)
      assert has_element?(pane, ~s([id$="-m-#{second.post.id}"]))

      {:ok, _} = Cyfr.Test.Deletion.delete_thread(ctx, second.thread.id)

      Prima.Test.Wait.wait_until(
        fn -> not has_element?(pane, ~s([id$="-m-#{second.post.id}"])) end,
        2_000,
        "the deleted day's row is gone"
      )

      refute has_element?(pane, ~s(p[data-day="#{second.thread.day}"]))
      assert has_element?(pane, ~s([id$="-m-#{first.post.id}"]))

      held = fn thread ->
        actor = Sanctum.Context.actor(ctx)

        Cyfr.PubSub
        |> Registry.keys(pane.pid)
        |> Enum.member?(Cyfr.Bus.thread(actor, thread.id))
      end

      refute held.(second.thread)
      assert held.(first.thread)

      {:ok, late} = Aqua.Tape.append(ctx, first.thread.id, said("landed in the first day"))

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, ~s([id$="-m-#{late.id}"])) end,
        2_000,
        "a row of the day now followed is drawn"
      )
    end

    test "Earlier days reads the days before those drawn",
         %{alone: conn, own: own, actor: actor, days: [first | _]} do
      # More days than one step back reads.
      for n <- 1..8 do
        {:ok, thread} = Arca.Test.Days.thread(actor)
        {:ok, _post} = Threads.append(actor, thread.id, said("later #{n}"))
      end

      {:ok, shown} = Arca.Test.Days.thread(actor)
      pane = open_pane(conn, own, shown)
      refute has_element?(pane, ~s([id$="-m-#{first.post.id}"]))

      pane |> element(~s(button[id$="-earlier-days"])) |> render_click()
      assert has_element?(pane, ~s([id$="-m-#{first.post.id}"]))
      refute has_element?(pane, ~s(button[id$="-earlier-days"]))
    end
  end

  describe "a model list that cannot be read" do
    # An athanor of the test's own, still filling when the test says so:
    # its fill's end loads the catalogue again, with no press.
    setup %{conn: conn} = tags do
      user = test_user()
      own = Sanctum.Test.People.athanor!(user.user_id)
      conn = log_in_user(conn, user, athanor_id: own.id)
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: own.id}

      if tags[:filling] do
        {:ok, _} =
          Arca.ProvisioningClaims.claim(
            Sanctum.Context.actor(ctx),
            "boot_elsewhere/own_held",
            "first_need",
            60_000,
            :none
          )
      else
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
      end

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest:
              Jason.encode!(%{"needs" => %{}, "caps" => %{"egress" => %{"domains" => []}}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )

      on_exit(fn -> PrismWeb.ModelCatalog.forget(ctx.instance, own.id) end)
      {:ok, thread} = Aqua.Day.current(ctx)
      {:ok, conn: conn, ctx: ctx, own: own, thread: thread}
    end

    # Only the latest ask's answer speaks: the mount's ask, held, fails
    # after the fill's own ask has read the list, and changes nothing.
    @tag filling: true
    test "an earlier ask that fails after a later one read the list changes nothing",
         %{conn: conn, ctx: ctx, own: own, thread: thread} do
      with_held_worker(fn listener ->
        pane = open_pane(conn, own, thread)
        first = status_request!(listener)
        [run] = listing_runs(pane)
        watch = Process.monitor(run)
        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)

        Prima.Test.Wait.wait_until(
          fn -> has_element?(pane, @recovered) end,
          3_000,
          "the fill's list"
        )

        refuse_status(first)
        assert_receive {:DOWN, ^watch, :process, ^run, _}, 2_000
        assert has_element?(pane, @recovered)
        refute has_element?(pane, @models_unread)
      end)
    end

    # A list read at the next load clears the sentence, with no press.
    @tag filling: true
    test "a list read at the next load clears the sentence without a press",
         %{conn: conn, ctx: ctx, own: own, thread: thread} do
      with_held_worker(fn listener ->
        pane = open_pane(conn, own, thread)
        refuse_status(status_request!(listener))

        Prima.Test.Wait.wait_until(
          fn -> has_element?(pane, @models_unread) end,
          2_000,
          "the unread list"
        )

        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)

        Prima.Test.Wait.wait_until(
          fn -> has_element?(pane, @recovered) end,
          3_000,
          "the fill's list"
        )

        refute has_element?(pane, @models_unread)
      end)
    end

    # A deadline is its ask's: the first load's, arriving while Try
    # again's ask is out, says nothing, and that ask's own speaks.
    test "the first load's deadline does not speak for Try again's ask",
         %{conn: conn, own: own, thread: thread} do
      with_held_worker(fn listener ->
        pane = open_pane(conn, own, thread)
        refuse_status(status_request!(listener))

        Prima.Test.Wait.wait_until(
          fn -> has_element?(pane, @models_unread) end,
          2_000,
          "the unread list"
        )

        pane |> element(@models_unread <> " button") |> render_click()
        status_request!(listener)
        asks = :sys.get_state(pane.pid).socket.assigns.asks

        send(pane.pid, {:task_timeout, :models, asks - 1})
        assert menu_now(pane) =~ "Reading the models"

        send(pane.pid, {:task_timeout, :models, asks})
        refute menu_now(pane) =~ "Reading the models"
      end)
    end
  end

  describe "the menu's tokens, opened again" do
    # A turn of the thread, over, whose model step told `usage`: no runner
    # holds what it counted.
    defp counted_turn!(here, thread, usage) do
      actor = Sanctum.Context.actor(here)
      turn = turn!(here, thread)

      {:ok, model} =
        Arca.TurnStorage.put_step(actor, turn.id, %{kind: "model", fence: turn.fence})

      {:ok, _} =
        Arca.TurnStorage.commit_events(
          actor,
          %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
          %{
            events: [
              {:text, %{text: "done"}},
              {:usage,
               %{"models" => [%{"model" => "m", "counts" => usage}], "accounting" => "complete"}}
            ],
            position: {:step, model.id}
          }
        )

      ended!(turn)
    end

    # A turn of the thread on a program, over: its `program.start` step,
    # keyed as the loop keys it, holds `usage` as the program's counts
    # store it, or none.
    defp program_turn!(here, thread, usage) do
      turn = turn!(here, thread)

      {:ok, step} =
        Arca.TurnStorage.put_step(Sanctum.Context.actor(here), turn.id, %{
          kind: "tool",
          purpose: "brain",
          tool: "program",
          action: "start",
          idempotency_key: Arca.TurnStorage.admission_key(turn.id),
          fence: turn.fence
        })

      if usage,
        do:
          {1, _} =
            Arca.Repo.update_all(from(s in Arca.Schemas.TurnStep, where: s.id == ^step.id),
              set: [usage: Jason.encode!(usage)]
            )

      ended!(turn)
    end

    defp turn!(here, thread) do
      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(Sanctum.Context.actor(here), thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "count it"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
        })

      # Started as `Arca.TurnStorage.start/3` starts it: running, with
      # the recovery limit only a start writes.
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [status: "running", recovery_limit: 1]
        )

      turn
    end

    defp ended!(turn, status \\ "completed") do
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [status: status]
        )

      turn
    end

    # The pane reads the models after its mount and is told by message;
    # until then the menu reads "Reading the models…" in place of a model.
    defp menu_text(pane) do
      Prima.Test.Wait.wait_until(
        fn -> not (menu_now(pane) =~ "Reading the models") end,
        2_000,
        "the pane's read of the models"
      )

      menu_now(pane)
    end

    defp menu_now(pane) do
      pane
      |> element(~s([id$="-menu"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    test "an API brain's counted turn reads its stored tokens",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      counted_turn!(here, thread, %{"input_tokens" => 40, "output_tokens" => 9})
      assert menu_text(open_pane(conn, athanor, thread)) =~ "Tokens 40 in · 9 out"
    end

    test "a program's counted turn reads its stored model and tokens",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      program_turn!(here, thread, %{
        "models" => %{
          "claude-opus-5-5" => %{"input_tokens" => 120, "output_tokens" => 30}
        },
        "results" => 1,
        "partial" => 0,
        "unknown" => 0
      })

      menu = menu_text(open_pane(conn, athanor, thread))
      assert menu =~ "claude-opus-5-5"
      assert menu =~ "Tokens 120 in · 30 out"
    end

    test "a turn stopped while it waited behind a counted one never ran: the menu reads the counted turn's",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      counted =
        program_turn!(here, thread, %{
          "models" => %{
            "claude-opus-5-5" => %{"input_tokens" => 120, "output_tokens" => 30}
          },
          "results" => 1,
          "partial" => 0,
          "unknown" => 0
        })

      # A Stop cancels the running turn and the one queued behind it.
      ended!(counted, "cancelled")

      {:ok, %{turn: queued}} =
        Arca.TurnStorage.accept_message(Sanctum.Context.actor(here), thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "and then"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
        })

      ended!(queued, "cancelled")

      menu = menu_text(open_pane(conn, athanor, thread))
      assert menu =~ "claude-opus-5-5"
      assert menu =~ "Tokens 120 in · 30 out"
    end

    test "a program's turn that counted nothing reads unknown, never zero",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      program_turn!(here, thread, nil)
      assert menu_text(open_pane(conn, athanor, thread)) =~ "Tokens unknown"
    end
  end

  test "a nudge, the server's line to the thread's Aqua, is drawn as the server's as it lands",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{message: said}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: Prima.Author.agent(), sent_by: "aqua", content: "a post"}
      })

    pane = open_pane(conn, athanor, thread)

    line = %{
      said
      | id: "msg_nudge",
        kind: "nudge",
        author: Prima.Author.system(),
        sent_by: Prima.Author.system(),
        content: "Nothing has happened in this workspace thread."
    }

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: athanor.id,
      thread_id: thread.id,
      kind: :message,
      data: line
    })

    Prima.Test.Wait.wait_until(fn ->
      has_element?(
        pane,
        ~s([id$="-m-msg_nudge"]),
        "Nothing has happened in this workspace thread."
      )
    end)

    assert has_element?(pane, ~s([id$="-m-msg_nudge"] [data-role="system"].text-text-secondary))
    refute has_element?(pane, ~s([id$="-m-msg_nudge"] [data-role="user"]))
  end

  test "the line of a wait an earlier release left on a daily thread counts as unread, and is " <>
         "drawn as the server's on opening the pane and as it lands, never as the person's or " <>
         "the assistant's",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)
    {:ok, unseen} = Threads.get(actor, thread.id)
    {:ok, before} = Threads.unread(actor, unseen)

    post = fn content ->
      {:ok, row} =
        Aqua.Tape.append(here, thread.id, %{
          kind: "system",
          author: Prima.Author.system(),
          sent_by: Prima.Author.system(),
          content: content
        })

      row
    end

    kept =
      post.(~s(The workspace thread "Moon report" is waiting on you. Open that thread to answer.))

    {:ok, unseen} = Threads.get(actor, thread.id)
    assert {:ok, count} = Threads.unread(actor, unseen)
    assert count == before + 1

    pane = open_pane(conn, athanor, thread)

    landed =
      post.(
        ~s(The workspace thread "Sun report" ran into an error. Open that thread to see what happened.)
      )

    Prima.Test.Wait.wait_until(fn -> has_element?(pane, ~s([id$="-m-#{landed.id}"])) end)

    for row <- [kept, landed] do
      shown = ~s([id$="-m-#{row.id}"])
      assert has_element?(pane, shown, row.content)
      assert has_element?(pane, ~s(#{shown} [data-role="system"]))
      assert has_element?(pane, "#{shown} .items-start")
      refute has_element?(pane, "#{shown} .items-end")
      refute has_element?(pane, ~s(#{shown} [data-role="user"]))
      refute has_element?(pane, ~s(#{shown} [phx-hook="MarkdownContent"]))
      refute has_element?(pane, shown, "Schedule ·")
    end
  end

  test "the line of a wait an earlier release left has Open under it, which turns the panel to " <>
         "the thread that waits; a server's note of no thread has none",
       %{conn: conn, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    [line, note] =
      for named <- [workspace.id, nil] do
        {:ok, row} =
          Threads.append(actor, thread.id, %{
            kind: "system",
            author: Prima.Author.system(),
            sent_by: Prima.Author.system(),
            content:
              ~s(The workspace thread "Moon report" is waiting on you. Open that thread to answer.)
          })

        if named, do: Arca.Test.EarlierRows.name!(row, named), else: row
      end

    {panel, pane} = panel_pane(conn, thread)
    open = &~s([id$="-msg-#{&1.id}-open"])
    assert has_element?(pane, open.(line), "Open")
    refute has_element?(pane, open.(note))

    pane |> element(open.(line)) |> render_click()
    on_thread!(pane, workspace.id)
    # The press turns the screen too: its views are shown before the test
    # ends them, or a stop lands under a view still joining.
    shown!(panel, workspace.id)
    Cyfr.Test.Sandbox.end_views()
  end

  test "the thread shown is read to its newest row as it opens and as each row lands, never back",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, said} =
      Threads.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "an answer"
      })

    {:ok, unseen} = Threads.get(actor, thread.id)
    assert {:ok, 1} = Threads.unread(actor, unseen)

    pane = open_pane(conn, athanor, thread)
    assert {:ok, %{read_seq: seq}} = Threads.get(actor, thread.id)
    assert seq == said.seq

    {:ok, later} =
      Aqua.Tape.append(here, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "a later answer"
      })

    landed = later.seq

    Prima.Test.Wait.wait_until(
      fn -> match?({:ok, %{read_seq: ^landed}}, Threads.get(actor, thread.id)) end,
      5_000,
      "the read mark at the row that landed"
    )

    # A row heard again, behind the mark, moves nothing.
    Aqua.Tape.announce(here, thread.id, :message, said)
    _ = render(pane)
    assert {:ok, %{read_seq: ^landed} = seen} = Threads.get(actor, thread.id)
    assert {:ok, 0} = Threads.unread(actor, seen)
  end

  test "the read mark moves only while the pane is in sight, and to the newest row shown once it shows again",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)
    {:ok, %{read_seq: unread}} = Threads.get(actor, thread.id)

    {:ok, said} =
      Threads.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "an answer"
      })

    # Mounted out of sight, the pane moves nothing at its mount.
    pane = open_pane(conn, athanor, thread, %{"in_sight" => false})
    assert render(pane) =~ "an answer"
    assert {:ok, %{read_seq: ^unread}} = Threads.get(actor, thread.id)

    send(pane.pid, {:in_sight, true})
    _ = render(pane)
    assert {:ok, %{read_seq: seq}} = Threads.get(actor, thread.id)
    assert seq == said.seq

    # Out of sight again, a row that lands is drawn and the mark holds.
    send(pane.pid, {:in_sight, false})

    {:ok, later} =
      Aqua.Tape.append(here, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "a later answer"
      })

    Prima.Test.Wait.wait_until(
      fn -> render(pane) =~ "a later answer" end,
      5_000,
      "the later row drawn"
    )

    assert {:ok, %{read_seq: ^seq}} = Threads.get(actor, thread.id)

    send(pane.pid, {:in_sight, true})
    _ = render(pane)
    landed = later.seq
    assert {:ok, %{read_seq: ^landed} = seen} = Threads.get(actor, thread.id)
    assert {:ok, 0} = Threads.unread(actor, seen)
  end

  test "the box is labelled with the words that name who receives it: Aqua, and with no member Say something",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)
    box = ~s(textarea[id$="-textarea"])
    ask = "Ask Aqua…"
    empty = "Say something…"

    # Another attempt's claim, held before any pane mounts: the athanor is
    # unfilled, so a pane's roster read asks for a fill, which would hold
    # the claim itself; held here, no fill starts, and once every agent is
    # gone a read of the roster cannot seed Aqua again (`Aqua.Files.Seed`).
    {:ok, _held} =
      Arca.ProvisioningClaims.claim(
        actor,
        "boot_elsewhere/seed_held",
        "first_need",
        60_000,
        :none
      )

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s(#{box}[aria-label="#{ask}"][placeholder="#{ask}"]))

    # Its keys are said on the send control, not in the box.
    hint = "Send (Enter). Shift+Enter makes a new line."

    assert has_element?(
             pane,
             ~s(form button[type="submit"][title="#{hint}"][aria-label="#{hint}"])
           )

    # No member at all: every agent gone.
    assert :ok =
             Arca.Overlay.with_internal_writes(fn -> Arca.delete_tree(actor, ["aqua"]) end)

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s(#{box}[aria-label="#{empty}"][placeholder="#{empty}"]))
  end

  test "what the pane pushes names the pane it is for, and a page it points at is a link, never pushed",
       %{conn: conn, user: user, athanor: athanor, thread: thread} do
    # The pages these navigate to are dev's, the mode the host names.
    pane = open_pane(conn, athanor, thread, %{})
    pane_id = pane.id <> "-pane"
    intents = [%{kind: "copy_clipboard", text: "friday"}, %{kind: "navigate", to: "/activities"}]

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :intents,
      data: %{intents: intents, user_id: user.user_id}
    })

    render(pane)

    assert_push_event(pane, "aqua:intents", %{pane: ^pane_id, intents: pushed})
    assert [%{kind: "copy_clipboard"}] = pushed
    assert links(pane) == [PrismWeb.Focus.path(route(athanor), "/activities")]

    pane |> element(~s(button[phx-click="dismiss_link"])) |> render_click()
    assert links(pane) == []

    # Another person's intents are theirs alone.
    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :intents,
      data: %{intents: intents, user_id: "someone-else"}
    })

    render(pane)
    refute_push_event(pane, "aqua:intents", %{intents: _})
    assert links(pane) == []
  end

  test "a thread Aqua's turn shows is a link to the sender alone, on the turn's thread alone",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    pane = open_pane(conn, athanor, thread, %{})
    {:ok, intent} = Aqua.Intents.validate(%{"kind" => "ui.thread.show", "thread" => thread.id})

    heard = fn thread_id, user_id ->
      Aqua.Tape.announce(here, thread_id, :intents, %{intents: [intent], user_id: user_id})
      render(pane)
    end

    heard.(thread.id, "someone-else")
    heard.(Prima.UUID7.generate_id("thread"), here.user_id)
    assert links(pane) == []

    heard.(thread.id, here.user_id)
    assert links(pane) == [PrismWeb.Focus.path(route(athanor), intent.to)]
    refute_push_event(pane, "aqua:intents", %{intents: _})
  end

  test "a job's report names its files by the posts that hold them: two of one name open each " <>
         "its own post's file",
       %{conn: conn, athanor: athanor, here: here} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: job}} =
      Arca.TurnStorage.open_workspace(actor, %{
        id: Prima.UUID7.generate_id("thread"),
        title: "Charts",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "chart it twice",
          payload: %{"ask" => "chart it twice"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    png = %{"filename" => "chart.png", "media_type" => "image/png", "bytes" => "PNG"}

    [first, second] =
      for _ <- 1..2 do
        id = Prima.UUID7.generate_id("msg")
        {:ok, [ref]} = Aqua.Attachments.copy(here, job.id, id, [png])

        {:ok, _} =
          Threads.append(actor, job.id, %{
            id: id,
            author: Prima.Author.agent(),
            sent_by: "aqua",
            content: "a chart",
            payload: %{"post" => true, "attachments" => [ref]}
          })

        Map.put(ref, "message_id", id)
      end

    # Both stored under one name, each under its own post.
    assert first["stored_name"] == second["stored_name"]

    {:ok, report} =
      Threads.append(actor, job.id, %{
        kind: "report",
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "Two charts.",
        payload: %{"outcome" => "done", "files" => [first, second]}
      })

    pane = open_pane(conn, athanor, job)

    hrefs =
      pane
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([id$="-m-#{report.id}"] button > img))
      |> LazyHTML.attribute("src")

    expected =
      for ref <- [first, second],
          do:
            PrismWeb.ThreadPaneLive.attachment_path(
              route(athanor),
              ref["message_id"],
              ref["stored_name"]
            )

    assert hrefs == expected
    Cyfr.Test.Sandbox.end_views()
  end

  test "a job offered under the daily thread is offered no more once the job is deleted, " <>
         "and a pane mounted again with the panel's copy offers nothing that leads nowhere",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: job}} =
      Arca.TurnStorage.open_workspace(actor, %{
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    pane = open_pane(conn, athanor, thread, %{})
    {:ok, offer} = Aqua.Intents.validate(%{"kind" => "ui.thread.show", "thread" => job.id})
    Aqua.Tape.announce(here, thread.id, :intents, %{intents: [offer], user_id: here.user_id})
    link = PrismWeb.Focus.path(route(athanor), offer.to)
    Prima.Test.Wait.wait_until(fn -> links(pane) == [link] end)
    kept = :sys.get_state(pane.pid).socket.assigns.links

    {:ok, _} = Cyfr.Test.Deletion.delete_thread(here, job.id)
    Prima.Test.Wait.wait_until(fn -> links(pane) == [] end)

    # A copy the panel kept from before is read again as the pane mounts.
    again = open_pane(conn, athanor, thread, %{"links" => kept})
    assert links(again) == []
    Cyfr.Test.Sandbox.end_views()
  end

  test "a page Aqua points at stands under the thread it was offered in alone, until it is pressed or dismissed",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    {panel, pane} = panel_pane(conn, thread)
    {:ok, other} = Aqua.Day.current(here)

    offered = [PrismWeb.Focus.path(route(athanor), "/activities")]

    offer = fn id ->
      intents = [%{kind: "navigate", to: "/activities"}]
      Aqua.Tape.announce(here, id, :intents, %{intents: intents, user_id: here.user_id})
      Prima.Test.Wait.wait_until(fn -> links(pane) == offered end)
    end

    offer.(thread.id)

    turn = fn id ->
      send(panel.pid, {:open, :aqua, id})
      render(panel)
      on_thread!(pane, id)
    end

    turn.(other.id)
    assert links(pane) == []
    offer.(other.id)
    turn.(thread.id)
    assert links(pane) == offered

    pane |> element(~s(button[phx-click="dismiss_link"])) |> render_click()
    assert links(pane) == []
    turn.(other.id)
    assert links(pane) == offered

    # Pressed, it is spent here alone.
    turn.(thread.id)
    offer.(thread.id)
    pane |> element(~s([id$="-links"] a)) |> render_click()
    assert links(pane) == []
    turn.(other.id)
    assert links(pane) == offered
    Cyfr.Test.Sandbox.end_views()
  end

  test "a navigate is offered only for a page the console serves", %{
    conn: conn,
    user: user,
    athanor: athanor,
    thread: thread
  } do
    # The pages these navigate to are dev's, the mode the host names.
    pane = open_pane(conn, athanor, thread, %{})

    intents = [
      %{kind: "navigate", to: "/etc/passwd"},
      # Under a page the nav offers, but no route serves it.
      %{kind: "navigate", to: "/compendium/not/a/page"},
      %{kind: "navigate", to: "/executions?id=exec_a"}
    ]

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :intents,
      data: %{intents: intents, user_id: user.user_id}
    })

    render(pane)

    assert links(pane) == [PrismWeb.Focus.path(route(athanor), "/executions?id=exec_a")]
    refute_push_event(pane, "aqua:intents", %{intents: _})
  end

  # The worker cannot be reached, so the listing answers its error: the
  # menu says the models cannot be read where the list would be, the box
  # still sends on the thread's model, and Try again reads the list again.
  test "a model list that cannot be read is said so in the menu, and Try again reads it again",
       %{conn: conn, athanor: athanor, thread: thread, here: here} do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    refused = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}

    pane =
      Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [refused], fn ->
        pane = open_pane(conn, athanor, thread)

        assert menu_text(pane) =~
                 "Model default The list of models cannot be read right now. Try again"

        pane
      end)

    assert has_element?(pane, "textarea[name=message]")

    :ok =
      PrismWeb.ModelCatalog.remember(here.instance, athanor.id, %{
        "models" => %{"kept" => ["kept-model-1"]}
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(here.instance, athanor.id) end)

    # It closes the menu it stands in, as each act there does.
    pane |> element(~s([data-test="models-unread"] button[data-menu-act])) |> render_click()
    assert has_element?(pane, ~s(select[name="model"] option[value="kept-model-1"]))
    refute has_element?(pane, ~s([data-test="models-unread"]))
  end

  test "a kept model catalogue is read on mount without a run", %{
    conn: conn,
    athanor: athanor,
    thread: thread,
    here: here
  } do
    :ok =
      PrismWeb.ModelCatalog.remember(here.instance, athanor.id, %{
        "models" => %{"kept" => ["kept-model-1"]}
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(here.instance, athanor.id) end)

    # A hit answers the caller at once — the result is in the mailbox before
    # `load/2` returns, so no run was spawned and no deadline armed — with
    # or without an engine on the box.
    assert :ok = PrismWeb.ModelCatalog.load(here, 1)

    assert_received {:list_models_result, _tag, 1,
                     {:ok, %{"models" => %{"kept" => ["kept-model-1"]}}}}

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s(select[name="model"] option[value="kept-model-1"]))
  end

  test "the pane's copy: its chrome and the composer's stop", %{
    conn: conn,
    athanor: athanor,
    thread: thread
  } do
    html = render(open_pane(conn, athanor, thread))
    assert html =~ "Its posts, attached files and turns are removed"
    refute html =~ "autofocus"
    refute html =~ ~r/\bagent\b/
    refute html =~ "A.Q.U.A."
  end

  test "a line says once that what Aqua reads in a shared thread goes to the person's model provider, until they dismiss it",
       %{conn: conn, user: user, athanor: athanor, thread: thread} do
    sentence =
      "Aqua reads your shared threads when you ask about them. What it reads there, other people's words included, goes to your model provider."

    pane = open_pane(conn, athanor, thread)
    assert has_element?(pane, ~s([id$="-reads-notice"]), sentence)

    # Another mount, before it is dismissed, says it again.
    again = open_pane(conn, athanor, thread)
    assert has_element?(again, ~s([id$="-reads-notice"]), sentence)

    again |> element(~s(button[phx-click="dismiss_reads_notice"])) |> render_click()
    refute has_element?(again, ~s([id$="-reads-notice"]))

    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)
    assert Sanctum.Tenancy.Users.prefs(row)["aqua_reads_threads_seen"] == true

    # Kept on the person's own row: no mount says it again.
    refute has_element?(open_pane(conn, athanor, thread), ~s([id$="-reads-notice"]))
  end

  test "at 720×720 an open thread's text and small targets carry the shared size classes alone",
       %{
         conn: conn,
         athanor: athanor,
         thread: thread
       } do
    room = room("sthr_beside", "Plans")
    pane = open_pane(conn, athanor, thread, %{"room" => room, "paste_to" => [room]})
    html = render(pane)
    assert html =~ "hello"

    # Every text class the pane draws is one of the scale's, and its small
    # targets carry `min-h-6`: the line's author and its paste onto a
    # shared thread; the line that says Aqua reads the chat it is asked
    # about is a note. Nothing is sized inline.
    refute html =~ @under_12px
    refute html =~ @inline_style
    assert has_element?(pane, "p.text-note span", "You")
    # The person's words in their bubble at the right, and when, at the hour.
    assert has_element?(
             pane,
             ~s(.items-end > [data-role="user"].rounded-2xl.bg-surface-overlay),
             "hello"
           )

    assert has_element?(pane, ~s(.items-end > p time[data-local="clock"]))
    assert has_element?(pane, "button.min-h-6.text-label", "Paste to Plans")
    assert has_element?(pane, ~s(p[id$="-read-room"].text-note))
  end

  test "at 720×720 every state the pane draws holds the same size classes", %{
    conn: conn,
    user: user,
    athanor: athanor,
    here: here,
    thread: thread
  } do
    # A state no test here reaches — a held send, the panel's links and
    # its read-the-thread box — is held by the template itself: no text
    # class under 12 px and no inline style anywhere, and each of those
    # small targets on `min-h-6`.
    source =
      PrismWeb.ThreadPaneLive.module_info(:compile)[:source] |> to_string() |> File.read!()

    refute source =~ @under_12px
    refute source =~ @inline_style

    for click <- ~w(retry_send discard_send dismiss_link dismiss_reads_notice) do
      [drawn] = Regex.run(~r/phx-click="#{click}"[^>]*/, source)
      size = Regex.run(~r/min-h-(\d+)/, drawn, capture: :all_but_first)

      assert drawn =~ "button_class(" or (size && String.to_integer(hd(size)) >= 6),
             "the #{click} control is under 24 px"
    end

    {:ok, two} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: user.user_id,
        sent_by: "person",
        content: "two files",
        payload: %{
          "attachments" => [
            %{"filename" => "notes.md", "stored_name" => "abc_notes.md"},
            %{"filename" => "kept-elsewhere.txt"}
          ]
        }
      })

    kept!(Sanctum.Context.actor(here), two)

    pane = open_pane(conn, athanor, thread)

    event = fn kind, data ->
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: thread.athanor_id,
        thread_id: thread.id,
        kind: kind,
        data: data
      })
    end

    # A turn running for this person with a message queued behind it and
    # its tools at work.
    event.(:turn_starting, user.user_id)
    event.(:turn_started, "trn_drawn")
    event.(:turn_fence, %{turn_id: "trn_drawn", fence: 1})
    event.(:queued, 2)

    event.(:tool_activity, %{
      turn_id: "trn_drawn",
      fence: 1,
      entries: [
        %{tool: "files.read", sentence: "Read a file", status: :running, details: ["notes.md"]}
      ]
    })

    # A file on its way up.
    pane
    |> file_input("form[phx-submit=submit]", :attachments, [
      %{name: "draft.txt", content: "x", type: "text/plain"}
    ])
    |> render_upload("draft.txt", 40)

    html = render(pane)

    for drawn <- [
          "2 queued",
          "Read a file",
          "draft.txt",
          "kept-elsewhere.txt"
        ],
        do: assert(html =~ drawn, "#{drawn} is not drawn")

    refute html =~ @under_12px
    refute html =~ @inline_style

    assert has_element?(pane, ~s(button.min-h-8.min-w-8[phx-click="cancel_upload"]))
    assert has_element?(pane, "a.min-h-11[download]", "notes.md")
    assert has_element?(pane, "span.min-h-11.text-note", "kept-elsewhere.txt")
  end

  test "a file the composer refuses says why beside it, until it is removed", %{
    conn: conn,
    athanor: athanor,
    thread: thread
  } do
    pane = open_pane(conn, athanor, thread)

    files = [
      %{
        name: "big.bin",
        content: :binary.copy("x", Aqua.attachment_limits().max_file_bytes + 1),
        type: "application/octet-stream"
      }
    ]

    # The refusal is the upload's own, made as it is announced.
    pane |> file_input("form[phx-submit=submit]", :attachments, files) |> preflight_upload()

    assert has_element?(pane, ~s([data-test="upload-refusal"]), "too large, remove it")

    pane |> element(~s(button[phx-click="cancel_upload"])) |> render_click()

    refute has_element?(pane, ~s([data-test="upload-refusal"]))
  end

  test "more files than a message takes are said in the composer, until one is removed", %{
    conn: conn,
    athanor: athanor,
    thread: thread
  } do
    pane = open_pane(conn, athanor, thread)

    files =
      for n <- 0..Aqua.attachment_limits().max_files,
          do: %{name: "f#{n}.txt", content: "x", type: "text/plain"}

    pane |> file_input("form[phx-submit=submit]", :attachments, files) |> preflight_upload()

    assert has_element?(pane, ~s([data-test="upload-refusal"]), "too many files, remove some")

    pane
    |> element(~s(div:first-child > button[phx-click="cancel_upload"]))
    |> render_click()

    refute has_element?(pane, ~s([data-test="upload-refusal"]))
  end

  test "a running turn another person asked names them; the person's own names no one", %{
    conn: conn,
    user: user,
    athanor: athanor,
    thread: thread
  } do
    pane = open_pane(conn, athanor, thread)
    other = "usr_" <> Ecto.UUID.generate()

    starting = fn user_id ->
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: thread.athanor_id,
        thread_id: thread.id,
        kind: :turn_starting,
        data: user_id
      })

      render(pane)
    end

    refute starting.(user.user_id) =~ "asking"

    assert starting.(other) =~
             "#{PrismWeb.People.label(other, Arca.Test.SuiteBoot.instance())} is asking…"
  end

  test "a screenshot Aqua posted is drawn in place, opens large, and its address gives the picture",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    actor = Sanctum.Context.actor(here)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: here.user_id, sent_by: "person", content: "look at the moon"},
        turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
      })

    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running"]
      )

    {:ok, turn} = Aqua.Tape.turn(here, turn.id)
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "the moon">>
    file = %{"filename" => "screenshot.png", "media_type" => "image/png", "bytes" => png}

    {:ok, shot, _ref} = Aqua.Attachments.draft(here, turn, file, [])

    {:ok, %{posted: post_id}} =
      Aqua.Providers.Thread.handle("thread", Sanctum.Context.enter_guest(here), %{
        "action" => "post",
        "thread_id" => thread.id,
        "turn_id" => turn.id,
        "fence" => turn.fence,
        "screenshot" => shot
      })

    pane = open_pane(conn, athanor, thread)
    picture = PrismWeb.Focus.path(route(athanor), "/attachments/#{post_id}/0-screenshot.png")

    assert has_element?(
             pane,
             ~s(button[aria-label="Open screenshot.png large"] img[src="#{picture}"])
           )

    assert has_element?(
             pane,
             ~s([id$="-msg-#{post_id}-picture-0"].hidden [role=dialog] img[src="#{picture}"])
           )

    assert conn |> get(picture) |> response(200) == png
  end

  describe "a post draws what it holds" do
    setup %{here: here, thread: thread, user: user} do
      pictures = fn n ->
        [
          %{
            "filename" => "shot #{n}.png",
            "stored_name" => "0-shot_#{n}.png",
            "media_type" => "image/png"
          },
          %{
            "filename" => "logo.svg",
            "stored_name" => "1-logo.svg",
            "media_type" => "image/svg+xml"
          },
          %{
            "filename" => "report.pdf",
            "stored_name" => "2-report.pdf",
            "media_type" => "application/pdf"
          },
          %{"filename" => "gone.png", "media_type" => "image/png"}
        ]
      end

      links = [
        %{"url" => "https://example.com/plan", "title" => "The plan"},
        %{"url" => "http://example.org/raw"},
        %{"url" => "javascript:alert(1)", "title" => "a script"},
        %{"url" => "data:text/html,<p>x</p>", "title" => "a data address"},
        %{"url" => "https://", "title" => "no host"},
        %{"title" => "no address"}
      ]

      {:ok, mine} =
        Threads.append(Sanctum.Context.actor(here), thread.id, %{
          author: user.user_id,
          sent_by: "person",
          content: "my screenshot",
          payload: %{"attachments" => pictures.(1), "links" => links}
        })

      {:ok, aquas} =
        Threads.append(Sanctum.Context.actor(here), thread.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          # A post may hold no text at all.
          content: "",
          payload: %{"attachments" => pictures.(2), "links" => links}
        })

      Enum.each([mine, aquas], &kept!(Sanctum.Context.actor(here), &1))

      {:ok, posts: [mine, aquas]}
    end

    test "a picture is shown in place and opens large, any other file is a chip that downloads, " <>
           "and a link is a link, whoever wrote the post",
         %{conn: conn, athanor: athanor, thread: thread, posts: posts} do
      pane = open_pane(conn, athanor, thread)

      for {post, n} <- Enum.zip(posts, [1, 2]) do
        href = &PrismWeb.Focus.path(route(athanor), "/attachments/#{post.id}/#{&1}")
        large = ~s([id$="-msg-#{post.id}-picture-0"])

        # The PNG: drawn in place, at the attachment address, and drawn
        # large in a dialog that starts hidden.
        picture = href.("0-shot_#{n}.png")

        assert has_element?(
                 pane,
                 ~s(button[aria-label="Open shot #{n}.png large"] img[src="#{picture}"])
               )

        assert has_element?(
                 pane,
                 ~s(#{large}.hidden [role=dialog][aria-label="shot #{n}.png"] img[src="#{picture}"])
               )

        assert has_element?(pane, ~s(#{large} button[id$="-picture-0-close"].min-h-11), "Close")
        refute has_element?(pane, ~s(a[download="shot #{n}.png"]))

        # An SVG runs script and a PDF is no picture: each is a chip that
        # downloads.
        assert has_element?(
                 pane,
                 ~s(a.min-h-11[href="#{href.("1-logo.svg")}"][download="logo.svg"])
               )

        assert has_element?(
                 pane,
                 ~s(a.min-h-11[href="#{href.("2-report.pdf")}"][download="report.pdf"])
               )

        refute has_element?(pane, ~s(img[src="#{href.("1-logo.svg")}"]))
        refute has_element?(pane, ~s(img[alt="gone.png"]))

        # Links: an http or https address with a host, under its title or
        # itself, opened apart from the page; nothing else is a link.
        assert has_element?(
                 pane,
                 ~s(a.min-h-6[href="https://example.com/plan"][target=_blank][rel="noopener noreferrer"]),
                 "The plan"
               )

        assert has_element?(pane, ~s(a[href="http://example.org/raw"]), "http://example.org/raw")
      end

      # A file not stored is a chip with no address.
      assert has_element?(pane, "span.min-h-11", "gone.png")
      refute has_element?(pane, ~s(a[download="gone.png"]))

      html = render(pane)

      for gone <- [
            "javascript:",
            "data:text/html",
            "a script",
            "a data address",
            "no host",
            "no address"
          ],
          do: refute(html =~ gone, "#{gone} is drawn")

      refute html =~ @under_12px
      refute html =~ @inline_style
    end

    test "Escape closes a picture opened large from where opening it put the focus, " <>
           "and gives the focus back to the picture",
         %{conn: conn, athanor: athanor, thread: thread} do
      doc = conn |> open_pane(athanor, thread) |> render() |> LazyHTML.from_fragment()

      opens =
        doc |> LazyHTML.query(~s(button[aria-label$=" large"])) |> LazyHTML.attribute("phx-click")

      # One picture in each of the two posts.
      assert length(opens) == 2

      for open <- opens do
        ops = Jason.decode!(open)
        [large] = for ["remove_class", %{"names" => ["hidden"], "to" => to}] <- ops, do: to
        [focused] = for ["focus", %{"to" => to}] <- ops, do: to
        assert ["push_focus", _] = hd(ops)

        # LiveView reads a key binding from the key's own target alone, never
        # an ancestor's: the element opening puts the focus on carries it.
        held = LazyHTML.query(doc, focused)
        assert LazyHTML.attribute(held, "phx-key") == ["Escape"]
        assert [escape] = LazyHTML.attribute(held, "phx-keydown")
        escape = Jason.decode!(escape)

        assert ["add_class", %{"names" => ["hidden"], "to" => ^large}] =
                 Enum.find(escape, &(hd(&1) == "add_class"))

        assert Enum.any?(escape, &(hd(&1) == "pop_focus"))

        # It sits inside the large view's own dialog, whose Escape the panel
        # leaves to it (`aqua_panel/index.js`).
        assert doc |> LazyHTML.query(~s(#{large} [role=dialog] #{focused})) |> Enum.count() == 1
      end
    end
  end

  test "Stop shows only while it ends something: not on a Working thread at rest, and while " <>
         "a crew member works under it",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    here = %{here | origin: :interactive}
    actor = Sanctum.Context.actor(here)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: here.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: here.user_id,
        origin: :interactive
      })

    # The opening's turn ends with nothing reported: the thread reads
    # Working, and nothing of it runs.
    [opening] = Threads.messages(actor, workspace.id)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: here.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
      })

    {:ok, current} = Aqua.Tape.turn(here, turn.id)
    {:ok, _} = Aqua.Tape.finish(here, current, "cancelled", %{error: "ended"})
    assert {:ok, %{workspace_state: "open"}} = Threads.get(actor, workspace.id)

    stop = ~s(button[phx-click="stop"])
    pane = open_pane(conn, athanor, workspace)
    refute has_element?(pane, stop)

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: planner}} =
      Arca.TurnStorage.accept_message(actor, crew.id, %{
        message: %{author: here.user_id, sent_by: "person", content: "plan it"},
        turn: %{agent: "planner", requested_by: here.user_id, origin: :interactive}
      })

    Aqua.ThreadList.changed(here, workspace.id)
    Prima.Test.Wait.wait_until(fn -> has_element?(pane, stop, "Stop") end)

    # It stands on a line of its own over the box, whose line keeps the
    # width it has with nothing to stop. The box never gives way: what
    # stands over it does, in a place of its own that scrolls.
    assert has_element?(pane, ~s([id$="-composer"].shrink-0))
    assert has_element?(pane, ~s([id$="-over"].min-h-0.overflow-y-auto + [id$="-composer"]))
    assert has_element?(pane, ~s|[id$="-composer"] > [id$="-stop"]:has(+ div > textarea) #{stop}|)
    refute has_element?(pane, ~s|div:has(> textarea) #{stop}|)

    {:ok, current} = Aqua.Tape.turn(here, planner.id)
    {:ok, _} = Aqua.Tape.finish(here, current, "cancelled", %{error: "ended"})
    Prima.Test.Wait.wait_until(fn -> not has_element?(pane, stop) end)

    Cyfr.Test.Sandbox.end_views()
  end

  # The runner is held, so the stop waits on it as it waits on a program
  # that takes its time to end.
  test "a press of Stop is seen at once, while the stop still waits, and the pane goes on " <>
         "drawing what the thread announces",
       %{conn: conn, athanor: athanor, here: here, thread: thread, user: user} do
    stop = ~s(button[phx-click="stop"])

    event = fn kind, data ->
      %Cyfr.Bus.ThreadEvent{
        athanor_id: thread.athanor_id,
        thread_id: thread.id,
        kind: kind,
        data: data
      }
    end

    pane = open_pane(conn, athanor, thread)
    send(pane.pid, event.(:turn_starting, user.user_id))
    assert has_element?(pane, stop, "Stop")
    assert render(pane) =~ "Thinking…"

    {:ok, runner} = Aqua.Runner.ensure(here.instance, thread.id, athanor.id)
    :ok = :sys.suspend(runner, 5_000)

    try do
      pane |> element(stop) |> render_click()
      assert has_element?(pane, stop <> "[disabled]", "Cancelling…")

      send(pane.pid, event.(:turn_finished, nil))
      refute render(pane) =~ "Thinking…"
      refute has_element?(pane, stop)
    after
      :sys.resume(runner, 5_000)
    end

    render_async(pane, 10_000)
    send(pane.pid, event.(:turn_starting, user.user_id))
    assert has_element?(pane, stop <> ":not([disabled])", "Stop")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a daily thread says its date with nothing posted in it, alone and under the days before it",
       %{
         conn: conn,
         athanor: athanor,
         here: here
       } do
    {:ok, today} = Aqua.Day.current(here)
    date = Threads.day_title(today.day)
    day = ~s([data-day="#{today.day}"])

    pane = open_pane(conn, athanor, today)
    assert has_element?(pane, day, date)

    {:ok, before} = Threads.daily(Sanctum.Context.actor(here), Date.add(today.day, -1))

    {:ok, _} =
      Aqua.Tape.append(here, before.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "said yesterday"
      })

    pane = open_pane(conn, athanor, today)
    assert render(pane) =~ ~r/said yesterday.*data-day="#{today.day}"/s

    # And once a line lands there, the one time.
    {:ok, _} =
      Aqua.Tape.append(here, today.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        content: "said today"
      })

    Prima.Test.Wait.wait_until(fn -> render(pane) =~ "said today" end)
    assert pane |> render() |> String.split(~s(data-day="#{today.day}")) |> length() == 2
    Cyfr.Test.Sandbox.end_views()
  end

  test "a turn stopped on an unknown outcome shows so until it goes on", %{
    conn: conn,
    athanor: athanor,
    thread: thread,
    user: user
  } do
    pane = open_pane(conn, athanor, thread)

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :turn_starting,
      data: user.user_id
    })

    assert render(pane) =~ "Thinking"

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :turn_paused,
      data: %{turn_id: "trn_x"}
    })

    html = render(pane)
    assert html =~ "Stopped: a tool"
    assert html =~ "Your next message continues this turn"
    refute html =~ "Thinking"
    assert has_element?(pane, ~s(button[phx-click="stop"]))

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :turn_starting,
      data: user.user_id
    })

    refute render(pane) =~ "Stopped: a tool"

    send(pane.pid, %Cyfr.Bus.ThreadEvent{
      athanor_id: thread.athanor_id,
      thread_id: thread.id,
      kind: :turn_finished
    })

    refute has_element?(pane, ~s(button[phx-click="stop"]))
  end

  test "a turn's end is announced as a reply only when the turn wrote one", %{
    conn: conn,
    athanor: athanor,
    thread: thread,
    user: user,
    here: here
  } do
    pane = open_pane(conn, athanor, thread)

    turn = fn kind, data ->
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: thread.athanor_id,
        thread_id: thread.id,
        kind: kind,
        data: data
      })
    end

    announced = fn ->
      pane
      |> element(~s([id$="-announcer"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()
    end

    # A turn that ends with no reply (a refused key, a failure) is not
    # announced as one.
    turn.(:turn_starting, user.user_id)
    turn.(:turn_finished, %{status: "completed"})
    assert announced.() == "Aqua stopped without a reply."

    {:ok, reply} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: "aqua",
        sent_by: "aqua",
        content: "Here it is."
      })

    turn.(:turn_starting, user.user_id)
    turn.(:turn_started, "trn_replied")
    turn.(:message, reply)
    turn.(:turn_finished, %{status: "completed"})
    assert announced.() == "Aqua replied."
  end

  # The pane on the athanor with no thread open: its empty state.
  defp empty_pane(conn, athanor) do
    {:ok, pane, _} =
      live_isolated(conn, PrismWeb.ThreadPaneLive,
        session: view_session(%{"athanor_id" => athanor.id})
      )

    pane
  end

  describe "the pane's empty state over the model's key" do
    # The athanor is ready, and its soul's model is installed: the empty
    # state reads the model through `Aqua.model_status/2`. Aqua runs on a
    # crew member on that model.
    setup %{athanor: athanor, here: here} do
      {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
      :ok = soul_on_claude!(here)

      brain!(here, %{
        "api_key" => %{
          "type" => "api_key:openai.com",
          "reason" => "to call the model with your key",
          "fields" => ["OPENAI_API_KEY"],
          "required" => true,
          "hosts" => ["api.openai.com"]
        }
      })

      :ok
    end

    # Aqua with no crew member, or one that does not stand, has no model
    # to connect: the pane says why in the sentence the Aqua page says and
    # its turn is refused with (`Prima.Refusal`), with the way to the
    # Aqua page.
    test "Aqua with no member, or one that does not stand, says why, never no model", %{
      conn: conn,
      athanor: athanor,
      here: here
    } do
      actor = Sanctum.Context.actor(here)
      crew = Aqua.Files.Path.crew_file("claude")

      claude =
        "---\ntitle: Claude\nbrain_ref: r:local.openai\nmodel: claude-sonnet-5-5\n"

      seat =
        &Arca.put(actor, Aqua.Files.Path.soul_file(), "---\ntitle: Aqua\n#{&1}---\n\nsoul\n")

      cases = [
        {fn -> seat.("") end, {:aqua_runs_on, :none, nil}},
        {fn -> seat.("member: ghost\n") end, {:aqua_runs_on, :missing, "ghost"}},
        {fn -> seat.("member: Claude Code\n") end, {:aqua_runs_on, :invalid, "Claude Code"}},
        {fn ->
           :ok = seat.("member: claude\n")
           Arca.put(actor, crew, claude <> "disabled: true\n---\n")
         end, {:aqua_runs_on, :disabled, "claude"}},
        {fn -> Arca.put(actor, crew, claude <> "---\n\nYou are Claude.\n") end,
         {:aqua_runs_on, :refused, "claude"}}
      ]

      for {make, reason} <- cases do
        :ok = make.()
        {:ok, _} = Aqua.Files.Index.sync(here)
        pane = empty_pane(conn, athanor)
        refute render(pane) =~ "has no model yet"

        assert has_element?(pane, ~s([data-test="model-unseated"]), Prima.Refusal.message(reason))

        assert has_element?(
                 pane,
                 ~s(a[data-test="model-connect"][href="#{athanor_path("/aqua", athanor)}"])
               )

        Cyfr.Test.Sandbox.end_views()
      end
    end

    # An athanor made before Aqua ran on a crew member: Aqua's file still
    # names a brain of its own, and the list refuses the soul with the
    # sentence the Aqua page and the turn say, never as a list that could
    # not be read.
    test "Aqua's file that still names a brain says the file's own sentence, never unread", %{
      conn: conn,
      athanor: athanor,
      here: here
    } do
      :ok =
        Arca.put(
          Sanctum.Context.actor(here),
          Aqua.Files.Path.soul_file(),
          "---\ntitle: Aqua\nbrain_ref: r:local.openai\nmodel: claude-sonnet-5-5\n" <>
            "---\n\nsoul\n"
        )

      {:ok, _} = Aqua.Files.Index.sync(here)
      pane = empty_pane(conn, athanor)

      assert has_element?(
               pane,
               ~s([data-test="model-unseated"]),
               Prima.AgentRef.seat_has_brain()
             )

      refute has_element?(pane, ~s([data-test="agents-unavailable"]))
      refute render(pane) =~ "has no model yet"
      Cyfr.Test.Sandbox.end_views()
    end

    # With no assistant to answer, new work opens nothing: its thread could
    # only fail, so the page says why and Send cannot be pressed.
    test "new work with no assistant set up opens nothing", %{
      conn: conn,
      athanor: athanor,
      here: here
    } do
      {:ok, pane, _} =
        live_isolated(conn, PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => athanor.id, "new_work" => true})
        )

      assert render(pane) =~ "has no model yet"
      refute render(pane) =~ "It gets a thread of its own."
      pane |> element("#" <> pane.id <> "-textarea") |> render_change(%{"message" => "plan it"})
      assert has_element?(pane, ~s(##{pane.id}-composer button[type="submit"][disabled]))

      pane |> form("#" <> pane.id <> "-composer", %{"message" => "plan it"}) |> render_submit()
      assert :sys.get_state(pane.pid).socket.assigns.drafting
      assert Threads.list(Sanctum.Context.actor(here), kind: "workspace") == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "new work offers the crew members that can take it, and its thread says whom it runs on",
         %{conn: conn, athanor: athanor, here: here} do
      Sanctum.TestContext.key!(here, "r:local.openai", %{"OPENAI_API_KEY" => "sk-test"})
      actor = Sanctum.Context.actor(here)

      member = fn name, fields ->
        file = "---\ntitle: #{String.capitalize(name)}\n#{fields}---\n"
        :ok = Arca.put(actor, Aqua.Files.Path.crew_file(name), file)
        {:ok, _} = Aqua.Files.Index.sync(here)
      end

      new_work = fn ->
        {:ok, pane, _} =
          live_isolated(conn, PrismWeb.ThreadPaneLive,
            session: view_session(%{"athanor_id" => athanor.id, "new_work" => true})
          )

        pane
      end

      :ok =
        PrismWeb.ModelCatalog.remember(here.instance, athanor.id, %{
          "models" => %{"kept" => ["kept-model-1"]}
        })

      on_exit(fn -> PrismWeb.ModelCatalog.forget(here.instance, athanor.id) end)

      # With one crew member that can take work there is nothing to choose.
      member.("coder", "program: claude\n")
      refute has_element?(new_work.(), ~s(select[name="member"]))

      member.("scout", "brain_ref: r:local.openai\nmodel: claude-opus-5-5\n")
      pane = new_work.()
      choice = ~s(select[name="member"])
      assert has_element?(pane, choice <> ~s( option[value=""][selected]), "Claude (default)")
      assert has_element?(pane, choice <> ~s( option[value="scout"]), "Scout")
      refute has_element?(pane, choice <> ~s( option[value="coder"]))

      pane |> element("#" <> pane.id <> "-member") |> render_change(%{"member" => "scout"})
      assert has_element?(pane, choice <> ~s( option[value="scout"][selected]))

      # The one chosen, turned off before the send, is what cannot answer.
      member.("scout", "brain_ref: r:local.openai\nmodel: claude-opus-5-5\ndisabled: true\n")

      Prima.Test.Wait.wait_until(
        fn -> render(pane) =~ "Scout cannot take work now. Choose another" end,
        2_000,
        "the chosen member turned off"
      )

      member.("scout", "brain_ref: r:local.openai\nmodel: claude-opus-5-5\n")

      Prima.Test.Wait.wait_until(
        fn -> render(pane) =~ "Write what you want" end,
        2_000,
        "back on"
      )

      pane |> form("#" <> pane.id <> "-composer", %{"message" => "plan it"}) |> render_submit()
      assert [%{id: id}] = Threads.list(actor, kind: "workspace")
      assert {:ok, "scout"} = Aqua.thread_member(here, id)

      # The open thread's menu holds the choice, and its change is the
      # thread's; the model chosen for the other member's sends is let go.
      choice = "#" <> pane.id <> "-runs-on select[name=member]"
      assert has_element?(pane, choice <> ~s( option[value="scout"][selected]), "Scout")
      model = ~s(form[phx-change="select_model"])
      pane |> form(model, %{"model" => "kept-model-1"}) |> render_change()
      assert has_element?(pane, model <> ~s( option[value="kept-model-1"][selected]))
      pane |> element("#" <> pane.id <> "-member") |> render_change(%{"member" => ""})
      assert {:ok, nil} = Aqua.thread_member(here, id)
      assert has_element?(pane, choice <> ~s( option[value=""][selected]), "Claude (default)")
      assert has_element?(pane, model <> ~s( option[value=""][selected]))

      # Changed elsewhere, Aqua's own doing among them, the menu follows.
      {:ok, _} =
        PrismWeb.Ops.call_tool(here, "thread.runs_on", %{"thread" => id, "member" => "scout"})

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, choice <> ~s( option[value="scout"][selected])) end,
        2_000,
        "the change made elsewhere"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    test "a key makes a pane ready without reopening", %{conn: conn, athanor: athanor, here: here} do
      pane = empty_pane(conn, athanor)
      assert render(pane) =~ "has no model yet"
      Sanctum.TestContext.key!(here, "r:local.openai", %{"OPENAI_API_KEY" => "sk-test"})
      fresh = empty_pane(conn, athanor)
      assert render(fresh) =~ "anything."
      Prima.Test.Wait.wait_until(fn -> render(pane) =~ "anything." end, 2_000, "pane after key")
    end

    test "a model with no key fitting its need is still one to connect", %{
      conn: conn,
      athanor: athanor
    } do
      pane = empty_pane(conn, athanor)

      assert render(pane) =~ "has no model yet"

      # The way to a model is a link to the Aqua page's programs and keys.
      assert has_element?(
               pane,
               ~s(a[data-test="model-connect"][href="#{athanor_path("/aqua#aqua-programs", athanor)}"]),
               @connect
             )

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the pane's empty state over a model that runs a program" do
    # The athanor is ready; each test seats Aqua on a crew member whose
    # brain is the program row named `claude`.
    setup %{athanor: athanor} do
      {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
      :ok
    end

    # A soul whose brain is a program names its row by name: the pane reads
    # the row of that name, and one that stands as a brain's is never no
    # model; Aqua holds no grant of its own, so it is then ready.

    test "an installed program makes an open pane ready", %{
      conn: conn,
      athanor: athanor,
      here: here
    } do
      actor = Sanctum.Context.actor(here)
      :ok = soul_on_program!(actor)
      {:ok, _} = Aqua.Files.Index.sync(here)
      pane = empty_pane(conn, athanor)
      assert has_element?(pane, ~s([data-test="model-program"]))

      {:ok, _} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: "claude",
          talk: "brain",
          home: "kept",
          command: "cyfr-claude-code claude",
          env: %{}
        })

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.program_rows(actor),
          Cyfr.Bus.ProgramRows.new(actor, :changed)
        )

      fresh = empty_pane(conn, athanor)
      assert render(fresh) =~ "anything."

      Prima.Test.Wait.wait_until(
        fn -> render(pane) =~ "anything." end,
        2_000,
        "pane after install"
      )
    end

    test "a soul whose brain is a program reads the row of its name standing, and is ready",
         %{conn: conn, athanor: athanor, here: here} do
      actor = Sanctum.Context.actor(here)

      :ok = soul_on_program!(actor)

      {:ok, _} = Aqua.Files.Index.sync(here)

      {:ok, _row} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: "claude",
          talk: "brain",
          home: "kept",
          command: "cyfr-claude-code claude",
          env: %{}
        })

      pane = empty_pane(conn, athanor)
      refute render(pane) =~ "has no model yet"
      refute render(pane) =~ @connect
      refute has_element?(pane, ~s([data-test="model-program"]))
      assert render(pane) =~ "anything."

      Cyfr.Test.Sandbox.end_views()
    end

    # The row of the soul's program's name that the athanor lacks, or that
    # stands disabled or as no brain's, is said as a turn on it is refused,
    # never as no model to connect.
    test "a soul whose program is not installed, disabled or unfit says which, never no model",
         %{conn: conn, athanor: athanor, here: here} do
      actor = Sanctum.Context.actor(here)

      :ok = soul_on_program!(actor)

      {:ok, _} = Aqua.Files.Index.sync(here)

      said = fn ->
        pane = empty_pane(conn, athanor)
        html = render(pane)
        refute html =~ "has no model yet"
        refute html =~ @connect

        [line] =
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(~s([data-test="model-program"]))
          |> Enum.map(&String.trim(LazyHTML.text(&1)))

        Cyfr.Test.Sandbox.end_views()
        line
      end

      row! = fn command, enabled ->
        {:ok, _row} =
          Arca.ProgramStorage.insert(actor, %{
            cap: 0,
            name: "claude",
            talk: "brain",
            home: "kept",
            enabled: enabled,
            command: command,
            env: %{}
          })
      end

      missing = said.()
      _off = row!.("cyfr-claude-code claude", false)
      disabled = said.()
      {:ok, _} = Arca.ProgramStorage.delete(actor, "claude")
      _bare = row!.("npx -y claude", true)
      unfit = said.()

      # Named by the crew member Aqua runs on, whose card installs or opens
      # it, as Aqua's turn and card name it.
      assert [missing, disabled, unfit] == [
               "Coder's program is not installed here — install it from its card on the " <>
                 "Aqua page",
               "Coder's program is disabled — enable it on the Programs page",
               "Coder's program is not one a crew member can run on — on the Programs page, choose " <>
                 "or add a program whose talk is brain, with a kept folder and a command that starts " <>
                 "with its driver"
             ]

      assert [missing, disabled, unfit] ==
               for(
                 state <- [:program_missing, :program_disabled, :program_unfit],
                 do: Prima.Refusal.message({:crew_unready, "Coder", state})
               )
    end
  end

  # The chat fixture published as the brain `r:local.openai`, one of
  # Aqua's fixed list, with `needs` (`Aqua.Models.brains/0`).
  defp brain!(here, needs) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        here,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: "openai",
          version: "0.1.0",
          manifest:
            Jason.encode!(%{
              "needs" => needs,
              "caps" => %{
                "egress" => %{
                  "domains" => Enum.flat_map(Map.values(needs), &(&1["hosts"] || []))
                }
              }
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    :ok
  end

  # Aqua seated on a crew member named `claude` whose brain is
  # `r:local.openai`: Aqua runs on its member's brain.
  defp soul_on_claude!(here) do
    actor = Sanctum.Context.actor(here)

    :ok =
      Arca.put(
        actor,
        Aqua.Files.Path.crew_file("claude"),
        "---\ntitle: Claude\nbrain_ref: r:local.openai\nmodel: claude-sonnet-5-5\n---\n"
      )

    :ok =
      Arca.put(
        actor,
        Aqua.Files.Path.soul_file(),
        "---\ntitle: Aqua\nmember: claude\n---\n\nsoul\n"
      )

    {:ok, _} = Aqua.Files.Index.sync(here)
    :ok
  end

  # Aqua seated on a crew member whose brain is the program row named
  # `claude`: Aqua runs on its member's brain.
  defp soul_on_program!(actor) do
    :ok =
      Arca.put(
        actor,
        Aqua.Files.Path.crew_file("coder"),
        "---\ntitle: Coder\nprogram: claude\nmodel: opus\n---\n"
      )

    Arca.put(
      actor,
      Aqua.Files.Path.soul_file(),
      "---\ntitle: Aqua\nmember: coder\n---\n\nsoul\n"
    )
  end

  # The athanor as a fill leaves it, its soul's model connected
  # (`ready_athanor!/2`): the shipped Aqua tree and the entries the
  # soul depends on (the suite's own seed tree ships the Aqua template
  # alone), and a key entered for its model. The seed path it moves is
  # restored only once the work the test's views started has stopped.
  defp connected!(athanor, user) do
    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ctx = ready_athanor!(athanor.id, user.user_id)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    ctx
  end

  # Hears `thread_id`'s turns from now, and answers the wait for one of them
  # to end. A send opens a real turn, which goes on starting its model's run
  # after the send is answered: a test that ended before it would leave the
  # sweep a run started as it looked.
  defp hear_turns(here, thread_id) do
    actor = Sanctum.Context.actor(here)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, thread_id))

    fn ->
      assert_receive %Cyfr.Bus.ThreadEvent{thread_id: ^thread_id, kind: :turn_finished}, 30_000
    end
  end

  # The pane read its model's status from the roster, which names no model,
  # so its empty state offered a model to connect over one connected. It
  # reads the agents with their model now.
  test "a connected model reads ready, and the empty state offers no model to connect",
       %{athanor: athanor, user: user, conn: conn} do
    connected!(athanor, user)
    pane = empty_pane(conn, athanor)

    assert render(pane) =~ "anything."
    refute render(pane) =~ "has no model yet"
    refute render(pane) =~ @connect

    Cyfr.Test.Sandbox.end_views()
  end

  # N31: each notice of what decides whether Aqua can answer makes one
  # read of it, under the pane's own context, and nothing else.
  test "each readiness notice makes one read of it", %{conn: conn, athanor: athanor, user: user} do
    ctx = connected!(athanor, user)
    view = empty_pane(conn, athanor)
    assert render(view) =~ "anything."
    pid = view.pid

    session = :trace.session_create(:review_counts, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    :trace.process(session, pid, true, [:call])
    :trace.function(session, {PrismWeb.Ops, :call_tool, 3}, true, [])
    :trace.function(session, {Aqua, :model_status, 2}, true, [])
    agent = Sanctum.Context.actor(ctx)

    for {topic, notice} <- [
          {Cyfr.Bus.agents(agent), Cyfr.Bus.AgentsChanged.new(agent)},
          {Cyfr.Bus.vault_changed(agent), Cyfr.Bus.VaultEntryChanged.new(agent, :create)},
          {Cyfr.Bus.entries(agent), Cyfr.Bus.Entries.new(agent, :installed)},
          {Cyfr.Bus.program_rows(agent), Cyfr.Bus.ProgramRows.new(agent, :changed)}
        ] do
      expected = ["aqua.list", :model_status]
      :ok = Cyfr.Bus.broadcast(agent, topic, notice)
      render(view)
      render(view)
      marker = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^marker}, 2_000

      calls =
        for {:trace, ^pid, :call, {mod, fun, [context, op | _]}} <-
              elem(Process.info(self(), :messages), 1) do
          assert context.athanor_id == ctx.athanor_id
          assert context.user_id == ctx.user_id
          assert context.instance.id == ctx.instance.id
          if {mod, fun} == {Aqua, :model_status}, do: :model_status, else: op
        end

      assert calls == expected

      for _ <- calls do
        assert_receive {:trace, ^pid, :call, _}, 1_000
      end
    end

    Cyfr.Test.Sandbox.end_views()
  end

  # N31: an open pane hears Aqua's crew member chosen, from the agents
  # index that records it, and stops saying Aqua isn't set up without a
  # message sent or a reload.
  test "an open pane learns Aqua can answer when its crew member is chosen",
       %{athanor: athanor, user: user, conn: conn} do
    ctx = connected!(athanor, user)
    soul = Aqua.agent_soul_type()

    {:ok, %{guides: guides}} =
      PrismWeb.Ops.call_tool(ctx, "aqua.list", %{"detail" => true})

    member = Enum.find_value(guides, &(&1.type == soul && &1[:member]))
    assert is_binary(member)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})

    pane = empty_pane(conn, athanor)
    unset = Prima.Refusal.message({:aqua_runs_on, :none, nil})
    assert has_element?(pane, ~s([data-test="model-unseated"]), unset)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => member})

    Prima.Test.Wait.wait_until(
      fn ->
        render(pane) =~ "anything." and not has_element?(pane, ~s([data-test="model-unseated"]))
      end,
      2_000,
      "the pane to hear Aqua's crew member chosen"
    )

    Cyfr.Test.Sandbox.end_views()
  end

  # Before its socket connects the pane has read no model: its first render
  # says the status is pending, never that a ready athanor has no model, and
  # the connected mount reads it.
  test "the disconnected render of a ready athanor is pending, and offers no model to connect",
       %{athanor: athanor, user: user, conn: conn} do
    connected!(athanor, user)

    html =
      conn
      |> Plug.Conn.put_private(:phoenix_endpoint, @endpoint)
      |> Plug.Test.init_test_session(%{})
      |> Phoenix.LiveView.Router.fetch_live_flash([])
      |> Phoenix.LiveView.Controller.live_render(PrismWeb.ThreadPaneLive,
        session: view_session(%{"athanor_id" => athanor.id})
      )
      |> html_response(200)

    refute html =~ "has no model yet"
    refute html =~ @connect
    assert html =~ ~s(data-test="model-pending")

    pane = empty_pane(conn, athanor)
    assert render(pane) =~ "anything."
    refute has_element?(pane, ~s([data-test="model-pending"]))

    Cyfr.Test.Sandbox.end_views()
  end

  @model_unread "This model cannot be read right now — try again."

  # The pane's empty state over a model that could not be read: it says
  # so, and offers nothing but to try again.
  defp pane_reads_unread!(conn, athanor) do
    pane = empty_pane(conn, athanor)
    assert has_element?(pane, ~s([data-test="model-unavailable"]), @model_unread)
    refute render(pane) =~ "has no model yet"
    refute render(pane) =~ "anything."
    refute render(pane) =~ @connect
  end

  # The Aqua page's agents panel over the same: no model to install, no
  # key to connect or change, on the default member's row.
  defp panel_reads_unread!(conn, athanor) do
    {panel, _html} = mount_athanor(conn, "/aqua", athanor)
    assert has_element?(panel, "#aqua-crew [data-default] span", @model_unread)
    refute has_element?(panel, "#aqua-crew [data-default]", "not installed here yet")
    refute has_element?(panel, "#aqua-crew [data-default] button[phx-click=install_brain]")
    refute has_element?(panel, "#aqua-crew [data-default] button[phx-click=open_consent]")
  end

  describe "a model whose release cannot be read" do
    # The athanor is connected (`ready_athanor!/2`). A store that cannot give
    # the brain's release leaves whether the model is installed unknown: it
    # is said as such, never as a model to install or to connect. The outage is the entry index left
    # behind by an edit (`Arca.StorageProjectionChanges.begin_edit/3`), as
    # `Aqua.ModelsTest` leaves it.
    setup %{athanor: athanor, user: user} do
      ctx = connected!(athanor, user)
      {:ok, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
    end

    @tag :capture_log
    test "a brain's release that cannot be read reads unread, never a model to install",
         %{conn: conn, athanor: athanor, ctx: ctx, actor: actor} do
      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(actor, "entries", "local/r/openai/0.0.0")

      assert {:error, :unavailable} = Aqua.Models.release(ctx, "r:local.openai")
      assert {:error, :unavailable} = Aqua.Models.installed(ctx)

      pane_reads_unread!(conn, athanor)
      panel_reads_unread!(conn, athanor)
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # The storage adapter for the rest of the test.
  defp storage!(adapter) do
    original = Application.get_env(:arca, :test_storage_adapter)
    Application.put_env(:arca, :test_storage_adapter, adapter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:arca, :test_storage_adapter, original),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)
  end

  describe "an agents list that cannot be read" do
    # A store that cannot give the athanor's agents leaves whether it has a
    # model unknown: the pane says so and offers nothing but to try again.
    # A store that answers with no agents is an athanor with no model, which
    # is one to connect.
    setup %{athanor: athanor} do
      {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
      :ok
    end

    @tag :capture_log
    test "reads unread, never no model, with no link", %{conn: conn, athanor: athanor} do
      storage!(PrismWeb.ThreadPaneLiveTest.UnreadableCrew)
      pane = empty_pane(conn, athanor)

      assert has_element?(
               pane,
               ~s([data-test="agents-unavailable"]),
               "Aqua and its crew members cannot be read right now — try again."
             )

      refute render(pane) =~ "has no model yet"
      refute render(pane) =~ @connect
      refute has_element?(pane, ~s([id$="-thread"] > div.justify-center a))
      Cyfr.Test.Sandbox.end_views()
    end

    test "a store that answers with no agents still offers a model to connect",
         %{conn: conn, athanor: athanor, here: here} do
      # Every agent the fill shipped goes, unit by unit, as a reset of the
      # whole root would take them.
      assert :ok =
               Arca.Overlay.with_internal_writes(fn ->
                 Arca.delete_tree(Sanctum.Context.actor(here), ["aqua"])
               end)

      # Another attempt holds the athanor's claim, so a read of its agents
      # seeds no Aqua again (`Aqua.Files.Seed`): the store answers as the
      # delete left it.
      {:ok, _held} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(here),
          "boot_elsewhere/seed_held",
          "first_need",
          60_000,
          :none
        )

      # The athanor's list reads, and holds the guides alone: no soul, no crew.
      assert {:ok, %{guides: guides}} =
               Aqua.Ops.call_tool("aqua", here, %{"action" => "list", "detail" => true})

      assert Enum.all?(guides, &(&1.type == "doc"))

      pane = empty_pane(conn, athanor)

      assert render(pane) =~ "has no model yet"
      assert render(pane) =~ @connect
      refute has_element?(pane, ~s([data-test="agents-unavailable"]))
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # Rows as the crew writes them, through the tape, which tells the
  # thread's viewers: a person's request to `member` and the member's
  # reply (answering `answers`, its own request first).
  defp request!(here, room, member, task) do
    {:ok, %{message: row}} =
      Aqua.Tape.accept(here, room.id, %{
        message: %{
          author: here.user_id,
          sent_by: "person",
          addressee: member,
          status: "pending",
          content: task
        }
      })

    row
  end

  defp reply!(here, room, request, child, text, answers \\ [], outcome \\ "done") do
    answers = [request.id | answers]

    {:ok, %{message: row}} =
      Aqua.Tape.accept(here, room.id, %{
        message: %{
          author: "aqua",
          sent_by: request.addressee,
          addressee: "person",
          reply_to: request.id,
          outcome: outcome,
          content: text,
          payload: %{"from_thread" => child.id, "answers" => answers}
        },
        answers: answers
      })

    row
  end

  # A crew member standing in the athanor's roster, as the person makes one.
  defp member!(here, name) do
    :ok =
      Arca.put(
        Sanctum.Context.actor(here),
        Aqua.Files.Path.crew_file(name),
        "---\ntitle: #{name}\ndescription: Builds.\n" <>
          "brain_ref: r:local.openai\nmodel: claude-sonnet-5-5\n---\n"
      )

    {:ok, _} = Aqua.Files.Index.sync(here)
  end

  describe "the crew's faces" do
    # The rule that draws `name`'s face, in the style the pane holds.
    defp drawn?(pane, name, face),
      do:
        pane |> element(~s([id$="-pane"] > style)) |> render() =~
          ~s|[data-face="#{name}"]{background-image:url("#{face}")}|

    defp face(here, name), do: Aqua.faces(here, 28, [name])[name]

    test "a crew member's lines wear its face, held once for the pane, and drawn anew when it changes",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      member!(here, "explorer")
      actor = Sanctum.Context.actor(here)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      # A member whose file is gone, whose lines stay.
      {:ok, gone} = Threads.crew_thread(actor, room.id, "gone")
      request = request!(here, room, "explorer", "look around")
      reply!(here, room, request, explorer, "Looked.")
      reply!(here, room, request!(here, room, "gone", "try"), gone, "Tried.")

      pane = open_pane(conn, athanor, room)

      for name <- ["explorer", "gone"] do
        assert "data:image/svg+xml;base64," <> _ = face = face(here, name)
        assert drawn?(pane, name, face)
        assert length(String.split(render(pane), face)) == 2
        assert has_element?(pane, ~s([id*="-reply-"] [data-face="#{name}"]))
      end

      # Its thread's button too, and never a face for Aqua's or the person's own.
      assert has_element?(pane, ~s([id$="-crew-#{explorer.id}"] [data-face="explorer"]))

      refute has_element?(pane, ~s([data-face="aqua"])) or
               has_element?(pane, ~s([data-face="person"]))

      before = face(here, "explorer")

      avatar = %{
        "action" => "update",
        "name" => "explorer",
        "avatar" => %{"palette" => "#123456"}
      }

      assert {:ok, _} = Cyfr.Test.AquaTool.call(here, avatar)
      changed = face(here, "explorer")
      assert changed != before

      Prima.Test.Wait.wait_until(
        fn -> drawn?(pane, "explorer", changed) end,
        5_000,
        "the new face"
      )

      # One heard of for the first time as the room is open.
      member!(here, "late")
      request!(here, room, "late", "join in")

      Prima.Test.Wait.wait_until(
        fn -> drawn?(pane, "late", face(here, "late")) end,
        5_000,
        "its face"
      )
    end

    test "a former member's own thread, opened by itself, has the face its name gives",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      member!(here, "explorer")
      {:ok, gone} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "gone")
      pane = open_pane(conn, athanor, gone)
      assert has_element?(pane, ~s([id$="-crew-thread"] [data-face="gone"]))
      assert drawn?(pane, "gone", face(here, "gone"))
    end

    test "the panel's heading over a crew thread wears its member's face", %{
      conn: conn,
      here: here,
      thread: room
    } do
      member!(here, "explorer")
      {:ok, explorer} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      {panel, pane} = panel_pane(conn, room)
      refute has_element?(panel, ".aqua-panel-head [data-face]")
      pane |> element(~s([id$="-crew-#{explorer.id}"])) |> render_click()
      on_thread!(pane, explorer.id)
      assert has_element?(panel, "#aqua-panel-day-name", "explorer's thread")
      assert has_element?(panel, ~s(.aqua-panel-head [data-face="explorer"]))
      # The pane inside the panel draws it, for the page they share.
      assert drawn?(pane, "explorer", face(here, "explorer"))
    end

    test "a page reads each drawing once, a former member's history included, and none where nobody is named",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      member!(here, "explorer")
      actor = Sanctum.Context.actor(here)
      quiet = open_reading(conn, athanor, room)
      assert has_element?(quiet, "[id$=-pane]")
      assert drawings_read(quiet) == []

      for name <- ["explorer", "gone"], do: {:ok, _} = Threads.crew_thread(actor, room.id, name)
      request!(here, room, "former", "look")
      pane = open_reading(conn, athanor, room)
      for name <- ["explorer", "gone", "former"], do: assert(drawn?(pane, name, face(here, name)))
      reads = drawings_read(pane)
      assert {Enum.uniq(reads), length(reads) > 2} == {reads, true}
    end

    # The pane opened with every drawing it reads told to this test, `face/2`'s
    # own reads among none of them.
    defp open_reading(conn, athanor, room) do
      Prima.Test.Env.put_app_env(:cyfr, :faces_seen_by, self())

      Prima.Test.Env.put_app_env(
        :arca,
        :test_storage_adapter,
        PrismWeb.ThreadPaneLiveTest.Drawings
      )

      pane = open_pane(conn, athanor, room)
      _ = render(pane)
      Prima.Test.Env.put_app_env(:cyfr, :faces_seen_by, nil)
      pane
    end

    # Those the pane read, whatever another open pane did meanwhile.
    defp drawings_read(%{pid: pid} = pane, seen \\ []) do
      receive do
        {:drawing, ^pid, file} -> drawings_read(pane, [file | seen])
      after
        0 -> seen
      end
    end
  end

  describe "the archive" do
    test "a daily thread's menu archives it through thread.archive and then reads Archived; " <>
           "new work there, announced on the person's list, brings the Archive row back",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      actor = Sanctum.Context.actor(here)
      pane = open_pane(conn, athanor, thread)
      archive = ~s([id$="-menu"] button[phx-click="archive"])
      assert has_element?(pane, archive, "Archive")

      # Every act of the menu closes it and names the thread it was drawn
      # for: one pressed as the pane turned to another thread does nothing.
      for act <- ["archive", "ask_delete"] do
        assert has_element?(
                 pane,
                 ~s(button[phx-click="#{act}"][phx-value-thread="#{thread.id}"][data-menu-act])
               )

        render_click(pane, act, %{"thread" => Prima.UUID7.generate_id("thread")})
      end

      assert {:ok, %{archived_at: nil}} = Threads.get(actor, thread.id)
      pane |> element(archive) |> render_click()

      assert [_] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.CallLog,
                   where: l.tool == "thread" and l.action == "archive",
                   select: l.input
                 )
               )

      assert {:ok, %{archived_at: %DateTime{}}} = Threads.get(actor, thread.id)
      assert has_element?(pane, ~s([id$="-menu"]), "Archived")
      refute has_element?(pane, archive)

      # The person's post takes it out of the archive, and their list says so.
      {:ok, _} =
        Arca.TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "and one more thing"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
        })

      assert {:ok, %{archived_at: nil}} = Threads.get(actor, thread.id)
      :ok = Aqua.ThreadList.changed(here, thread.id)
      assert has_element?(pane, archive, "Archive")
      refute has_element?(pane, ~s([id$="-menu"]), "Archived")

      # While that turn is open the thread works, and the archive is refused.
      pane |> element(archive) |> render_click()

      assert :sys.get_state(pane.pid).socket.assigns.flash["error"] =~
               "Work is still running in this thread. Stop its work first, then archive it."

      assert {:ok, %{archived_at: nil}} = Threads.get(actor, thread.id)
      assert has_element?(pane, archive, "Archive")

      Cyfr.Test.Sandbox.end_views()
    end

    test "archiving a crew member's thread with work in it shows the refusal, and the work " <>
           "goes on",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      pane = open_pane(conn, athanor, explorer)

      # Work the store holds open there once the pane stands.
      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, explorer.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "explorer", requested_by: here.user_id, origin: :interactive}
        })

      send(pane.pid, {:system_layer_ask, "archive", %{"thread" => explorer.id}})
      render(pane)

      assert :sys.get_state(pane.pid).socket.assigns.flash["error"] =~
               "Work is still running in this thread. Stop its work first, then archive it."

      assert {:ok, %{retired_at: nil}} = Threads.get(actor, explorer.id)
      assert {:ok, %{status: "accepted"}} = Arca.TurnStorage.get(actor, turn.id)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a crew member's thread has no Archive row in the menu: its strip retires it",
         %{conn: conn, here: here, thread: room} do
      member!(here, "explorer")
      {:ok, explorer} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      {_panel, pane} = panel_pane(conn, room)
      assert has_element?(pane, ~s([id$="-menu"] button[phx-click="archive"]))

      pane |> element(~s([id$="-crew-#{explorer.id}"])) |> render_click()
      on_thread!(pane, explorer.id)
      refute has_element?(pane, ~s([id$="-menu"] button[phx-click="archive"]))
      assert has_element?(pane, ~s([id$="-crew-thread"] button[phx-click="ask_archive"]))

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the delete" do
    @delete ~s([id$="-menu"] button[phx-click="ask_delete"])

    # A pane mounted on its own has no host to show its Delete's ask:
    # the yes that ask names, sent to the pane as the host's layer sends it,
    # with what the owner read the delete takes (`thread.deletion`).
    defp delete_yes!(pane, thread) do
      ctx = :sys.get_state(pane.pid).socket.assigns.context
      {:ok, deletion} = Aqua.Tape.deletion(ctx, thread.id)

      send(
        pane.pid,
        {:system_layer_ask, "delete",
         Map.put(Cyfr.Test.Deletion.args(deletion), "thread", thread.id)}
      )

      render(pane)
    end

    # The owner's sentence of what a delete takes (`thread.delete`'s words).
    defp deletes, do: Sanctum.Catalog.words("thread.delete").sentence

    test "deleting a member's queued job answers the request in its surviving room",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, child} = Threads.crew_thread(actor, room.id, "explorer")
      pane = open_pane(conn, athanor, child)

      {:ok, %{message: request}} =
        Arca.TurnStorage.accept_message(actor, room.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "explorer",
            status: "pending",
            content: "read the plan"
          },
          request: %{
            member: "explorer",
            task: "read the plan",
            tools: nil,
            options: %{},
            person_id: here.user_id,
            origin: :interactive
          }
        })

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, child.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "explorer",
            content: request.content,
            payload: %{"request_id" => request.id}
          },
          turn: %{agent: "explorer", requested_by: here.user_id, origin: :interactive},
          reply_address: %{asking_thread_id: room.id, request_id: request.id}
        })

      assert turn.status == "accepted"
      refute :sys.get_state(pane.pid).socket.assigns.running
      assert {:ok, %{status: "accepted"}} = Aqua.Tape.turn(here, turn.id)
      assert {:ok, []} = Arca.Outbox.pending(actor, "crew_delivery", "crew_reply")
      before = Threads.get(actor, room.id)

      pane |> element(@delete) |> render_click()
      assert {:ok, _} = Threads.get(actor, child.id)
      delete_yes!(pane, child)

      assert {:error, :not_found} = Threads.get(actor, child.id)
      assert Threads.get(actor, room.id) == before
      assert {:ok, [reply]} = Arca.Outbox.pending(actor, "crew_delivery", "crew_reply")
      assert reply.snapshot["request_ids"] == [request.id]
      assert reply.snapshot["outcome"] == "cancelled"
      Cyfr.Test.Sandbox.end_views()
    end

    test "a pane that cannot read a foreign thread offers no Delete and ignores a forged event",
         %{conn: conn, athanor: athanor, here: here} do
      other_user = test_user()
      other_athanor = Sanctum.Test.People.athanor!(other_user.user_id)

      other_actor = %{
        Sanctum.Context.actor(here)
        | athanor_id: other_athanor.id,
          user_id: other_user.user_id
      }

      {:ok, foreign} = Arca.Test.Days.thread(other_actor)
      before = Threads.list(other_actor)
      pane = open_pane(conn, athanor, foreign)
      refute has_element?(pane, @delete)
      render_click(pane, "delete", %{"thread" => foreign.id})
      assert Threads.list(other_actor) == before
      Cyfr.Test.Sandbox.end_views()
    end

    test "deleting a crew thread from a workspace thread's pane returns that pane to its room",
         %{conn: conn, here: here, thread: daily} do
      actor = Sanctum.Context.actor(here)

      {:ok, %{workspace: room}} =
        Arca.TurnStorage.open_workspace(actor, %{
          daily_id: daily.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Review",
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: here.user_id,
            sent_by: "person",
            content: "review",
            payload: %{"ask" => "review"}
          },
          files: fn _thread, _message -> {:ok, []} end,
          person_id: here.user_id,
          origin: :interactive
        })

      member!(here, "explorer")
      {:ok, child} = Threads.crew_thread(actor, room.id, "explorer")
      {panel, pane} = panel_pane(conn, room)
      pane |> element("#aqua-panel-pane-crew-#{child.id}") |> render_click()
      on_thread!(pane, child.id)
      pane |> element(@delete) |> render_click()
      render(panel)

      assert %{title: "Delete this thread?", label: "Delete"} =
               ask_card(panel, "system-layer-panel")

      answer_ask(panel, "system-layer-panel")
      render(pane)
      assert {:error, :not_found} = Threads.get(actor, child.id)
      on_thread!(pane, room.id)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a daily thread's menu asks first, saying what goes and what stays, and a yes " <>
           "removes it and its crew threads through thread.delete; the list shows neither",
         %{conn: conn, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      {:ok, reviewer} = Threads.crew_thread(actor, room.id, "reviewer")
      {:ok, kept} = Arca.Test.Days.thread(actor)
      {panel, pane} = panel_pane(conn, room)
      # As the pane left them, its read mark moved on open.
      listed = Threads.list(actor)

      assert has_element?(pane, @delete, "Delete")
      pane |> element(@delete) |> render_click()
      render(panel)

      assert ask_card(panel, "system-layer-panel") == %{
               title: "Delete this thread and its 2 crew threads?",
               sentence: "It cannot be brought back.",
               label: "Delete"
             }

      # Asked and not said yes to, nothing was sent: every thread stands.
      assert Threads.list(actor) == listed

      # A yes naming a thread other than the one shown runs nothing.
      send(pane.pid, {:system_layer_ask, "delete", %{"thread" => kept.id}})
      render(pane)
      assert Threads.list(actor) == listed

      answer_ask(panel, "system-layer-panel")
      render(pane)

      assert [_] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.CallLog,
                   where: l.tool == "thread" and l.action == "delete",
                   select: l.input
                 )
               )

      gone = [room.id, explorer.id, reviewer.id]
      for id <- gone, do: assert({:error, :not_found} = Threads.get(actor, id))
      assert Threads.list(actor) == Enum.reject(listed, &(&1.id in gone))
      assert Enum.any?(Threads.list(actor), &(&1.id == kept.id))
      assert :sys.get_state(pane.pid).socket.assigns.flash == %{}

      Cyfr.Test.Sandbox.end_views()
    end

    test "a crew member's thread asks without threads under it, and a thread with work " <>
           "running says that work stops",
         %{conn: conn, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      {panel, pane} = panel_pane(conn, explorer)

      pane |> element(@delete) |> render_click()
      render(panel)

      assert ask_card(panel, "system-layer-panel") == %{
               title: "Delete this thread?",
               sentence: deletes(),
               label: "Delete"
             }

      # Its Cancel closes it, and nothing runs.
      panel |> element("#system-layer-panel [data-test=prompt-dismiss]") |> render_click()
      assert ask_card(panel, "system-layer-panel") == nil
      assert {:ok, _} = Threads.get(actor, explorer.id)

      # Work the store holds open there, whatever the pane has heard of it.
      {:ok, %{turn: _turn}} =
        Arca.TurnStorage.accept_message(actor, explorer.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "explorer", requested_by: here.user_id, origin: :interactive}
        })

      pane |> element(@delete) |> render_click()
      render(panel)

      assert ask_card(panel, "system-layer-panel") == %{
               title: "Delete this thread?",
               sentence: "Work running in it stops, and it cannot be brought back.",
               label: "Delete"
             }

      Cyfr.Test.Sandbox.end_views()
    end

    test "a delete that stops work in a thread that read it names that thread, and both when " <>
           "both have work",
         %{conn: conn, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, reader} = Threads.daily(actor, Date.add(room.day, -1))

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(here, reader.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "working"},
          turn: %{agent: "aqua", requested_by: here.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(here, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(here.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      {:ok, _} = Aqua.Tape.join_read(here, turn, [room.id], [])
      {panel, pane} = panel_pane(conn, room)

      asked = fn ->
        pane |> element(@delete) |> render_click()
        render(panel)
        card = ask_card(panel, "system-layer-panel")
        panel |> element("#system-layer-panel [data-test=prompt-dismiss]") |> render_click()
        card
      end

      assert asked.() == %{
               title: "Delete this thread?",
               sentence: "Work running in #{reader.title} stops, and it cannot be brought back.",
               label: "Delete"
             }

      {:ok, _} =
        Arca.TurnStorage.accept_message(actor, room.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
        })

      assert %{sentence: "Work running in " <> both} = asked.()
      assert both =~ room.title and both =~ reader.title and both =~ " and "
      assert String.ends_with?(both, " stops, and it cannot be brought back.")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a program member's thread owes the removal of its session from the program's " <>
           "folder; the member's other thread and the program's row are untouched",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      row = program_row!(actor)
      {:ok, other_room} = Arca.Test.Days.thread(actor)
      {:ok, mine} = Threads.crew_thread(actor, room.id, "claude-code")
      {:ok, other} = Threads.crew_thread(actor, other_room.id, "claude-code")
      held!(mine, row, "session-mine")
      held!(other, row, "session-other")
      {:ok, other_before} = Threads.get(actor, other.id)
      {:ok, row_before} = Arca.ProgramStorage.get(actor, row.name)
      {:ok, mine_before} = Threads.get(actor, mine.id)
      pane = open_pane(conn, athanor, mine)

      pane |> element(@delete) |> render_click()
      assert {:ok, _} = Threads.get(actor, mine.id)
      delete_yes!(pane, mine)

      assert {:error, :not_found} = Threads.get(actor, mine.id)

      assert {:ok, [owed]} = Arca.Outbox.pending(actor, "brain_cleanup", "brain_forget")

      assert owed ==
               Prima.OutboxRecord.brain_forget(%{
                 athanor_id: actor.athanor_id,
                 thread_id: mine.id,
                 row_id: row.id,
                 session: "session-mine",
                 generation: mine_before.brain_generation
               })

      assert {:ok, ^other_before} = Threads.get(actor, other.id)
      assert {:ok, ^row_before} = Arca.ProgramStorage.get(actor, row.name)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a screen still on a thread deleted elsewhere shows the tool's refusal and removes nothing",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      pane = open_pane(conn, athanor, room)
      {:ok, deletion} = Aqua.Tape.deletion(here, room.id)
      {:ok, _} = Aqua.Tape.delete_thread(here, room.id, Arca.Test.Deletion.shown(deletion))
      listed = Threads.list(actor)

      pane |> element(@delete) |> render_click()

      assert :sys.get_state(pane.pid).socket.assigns.flash["error"] ==
               "Could not delete it: " <>
                 PrismWeb.Ops.error_message({:not_found, "thread", room.id})

      assert Threads.list(actor) == listed

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # A program row a brain runs on: its talk is brain, its folder kept.
  defp program_row!(actor) do
    {:ok, row} =
      Arca.ProgramStorage.insert(actor, %{
        cap: 0,
        name: "claude-code",
        talk: "brain",
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    row
  end

  describe "a program's question to its person" do
    # A running turn of the thread whose program asks `question`, as its
    # attendant's batch commits it.
    defp asked!(here, thread, question) do
      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(here, thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "run the tests"},
          turn: %{agent: "aqua", requested_by: here.user_id, model: "scripted-small"}
        })

      {:ok, turn} =
        Aqua.Tape.start_turn(here, turn, %{
          grant: Cyfr.Test.AttemptFixtures.grant(here.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })

      asked =
        Map.merge(
          %{gen: 0, boot: "boot-1", work: turn.id, program: "Claude Code", wait_ms: 60_000},
          question
        )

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

      scope = %{thread: thread.id, agent: "aqua", turn: %{id: turn.id, fence: turn.fence}}

      {:ok, %{rows: [row]}} =
        Aqua.Tape.commit_events(here, scope, %{events: [{:question, asked}], position: position})

      %{turn: turn, row: row}
    end

    @permission %{
      question: "q1",
      kind: "permission",
      text: "Bash: Run npm test",
      decline: true,
      options: [
        %{"id" => "approve", "label" => "Approve", "is" => "allow_once"},
        %{"id" => "remember", "label" => "Approve and remember", "is" => "allow_always"},
        %{"id" => "reject", "label" => "Reject", "is" => "reject_once"}
      ],
      about: %{"name" => "Bash", "kind" => "run", "detail" => "npm test"}
    }

    # The question's row as the pane draws it, in `status`.
    defp drawn(question, status, said \\ nil) do
      payload =
        question
        |> Map.new(fn {key, value} -> {to_string(key), value} end)
        |> Map.merge(%{"program" => "Claude Code", "said" => said})

      html =
        render_component(&PrismWeb.ThreadPaneLive.program_question/1,
          id: "q",
          msg: %{id: "msg_q", status: status, payload: Jason.encode!(payload)},
          answerable: true
        )

      LazyHTML.from_fragment(html)
    end

    defp texts(doc, selector),
      do: doc |> LazyHTML.query(selector) |> Enum.map(&String.trim(LazyHTML.text(&1)))

    test "waiting, it shows its program's words and its options as given, with no Decline " <>
           "beside a reject of its own; ended, one line says how" do
      waiting = drawn(@permission, "pending")

      assert texts(waiting, "p") |> Enum.take(3) == [
               "Claude Code asks",
               "Bash: Run npm test",
               "npm test"
             ]

      assert texts(waiting, "button") == ["Approve", "Approve and remember", "Reject"]

      # The words are the program's alone, in a box that keeps every space:
      # untrimmed, they hold nothing of the template's own spacing.
      assert waiting |> LazyHTML.query("p") |> Enum.at(1) |> LazyHTML.text() ==
               "Bash: Run npm test"

      # One primary button, the program's first that allows; the rest are
      # the secondary kind, an allowing one among them.
      primary? = fn doc ->
        doc
        |> LazyHTML.query("button")
        |> Enum.map(&(LazyHTML.attribute(&1, "class") |> hd() =~ "bg-accent-primary"))
      end

      assert primary?.(waiting) == [true, false, false]

      for {status, said, line} <- [
            {"answered", "Approve and remember", "You chose Approve and remember."},
            # A program may end its turn at a reject without a word.
            {"answered", "Reject", "You chose Reject, so it was not done."},
            {"declined", nil, "You declined."},
            {"withdrawn", nil, "Claude Code no longer needs an answer."},
            {"ended", nil, "The work ended before this was answered."},
            {"stopped", nil, "Claude Code stopped before this was answered."},
            {"expired", nil, "Not answered in time."}
          ] do
        ended = drawn(@permission, status, said)
        assert texts(ended, ~s([data-test="question-ended"])) == [line], status
        assert texts(ended, "button") == [], status
      end
    end

    test "a form shows its fields, its secret one as a password, and Decline where its program " <>
           "documents one" do
      form = %{
        question: "f1",
        kind: "form",
        text: "A few answers",
        decline: true,
        form: %{
          "fields" => [
            %{
              "name" => "colour",
              "title" => "Which colour?",
              "type" => "enum",
              "options" => [%{"value" => "red", "label" => "Red"}],
              "other" => true
            },
            %{"name" => "token", "title" => "Token", "type" => "string", "secret" => true}
          ]
        }
      }

      doc = drawn(form, "pending")
      assert texts(doc, "p") |> Enum.take(2) == ["Claude Code asks", "A few answers"]
      assert LazyHTML.query(doc, ~s(input[type="radio"][value="red"])) |> Enum.count() == 1
      # The person's own words show as they are typed and the secret does
      # not; both are typed secrets, each named by its field's place.
      own = CyfrWeb.TypedSecrets.name("0")
      secret = CyfrWeb.TypedSecrets.name("1")
      assert LazyHTML.query(doc, ~s(input[type="text"][name="#{own}"])) |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(input[type="password"])) |> LazyHTML.attribute("name") ==
               [secret]

      # What was typed or picked stands in the browser alone, where the
      # rows drawn again leave it.
      control = ~s{input:not([type="hidden"])}
      kept = LazyHTML.query(doc, ~s{[phx-update="ignore"] } <> control)
      assert Enum.count(kept) == 3
      assert doc |> LazyHTML.query(control) |> Enum.count() == 3

      assert texts(doc, "button") == ["Send", "Decline"]

      # A form whose program gave no words beyond its fields says each
      # question once, as its field's title, with nothing above them.
      bare = drawn(Map.delete(form, :text), "pending")
      assert texts(bare, "p") == ["Claude Code asks"]
      assert texts(bare, "legend") == ["Which colour?"]

      assert texts(
               drawn(
                 %{@permission | decline: false, options: [hd(@permission.options)]},
                 "pending"
               ),
               "button"
             ) ==
               ["Approve"]
    end

    test "a form draws a yes or no's explanation, a date and time to pick on this screen's " <>
           "clock, a text's length in words, and Send that shows its wait" do
      doc =
        drawn(
          %{
            question: "f4",
            kind: "form",
            decline: true,
            form: %{
              "fields" => [
                %{
                  "name" => "share",
                  "title" => "Share it",
                  "type" => "boolean",
                  "description" => "Your address book is uploaded to example.com."
                },
                %{
                  "name" => "when",
                  "title" => "When?",
                  "type" => "string",
                  "format" => "date-time"
                },
                %{
                  "name" => "name",
                  "title" => "Name",
                  "type" => "string",
                  "min_length" => 2,
                  "max_length" => 20
                }
              ]
            }
          },
          "pending"
        )

      words = doc |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      assert words =~ "Share it Your address book is uploaded to example.com."
      assert words =~ "In this screen's time zone."
      assert words =~ "2 to 20 characters."
      one = &(LazyHTML.query(doc, &1) |> Enum.count())
      assert one.(~s(input[type="datetime-local"])) == 1
      # The holder counts characters; a browser's box would count otherwise.
      assert one.("input[maxlength], input[minlength]") == 0
      assert one.(~s(button[type="submit"] .btn-wait)) == 1
    end

    test "a form's fields keep the bounds their program documents, as the browser takes them" do
      doc =
        drawn(
          %{
            question: "f3",
            kind: "form",
            decline: false,
            form: %{
              "fields" => [
                %{
                  "name" => "n",
                  "title" => "How many?",
                  "type" => "integer",
                  "minimum" => 1,
                  "maximum" => 3
                },
                %{"name" => "r", "title" => "Rate", "type" => "number", "minimum" => 0.5},
                %{
                  "name" => "e",
                  "title" => "Email",
                  "type" => "string",
                  "format" => "email",
                  "min_length" => 6,
                  "max_length" => 64
                },
                %{"name" => "d", "title" => "When?", "type" => "string", "format" => "date"},
                %{"name" => "u", "title" => "Where?", "type" => "string", "format" => "uri"},
                %{
                  "name" => "s",
                  "title" => "Sizes",
                  "type" => "enums",
                  "options" => [
                    %{"value" => "s", "label" => "S"},
                    %{"value" => "l", "label" => "L"}
                  ],
                  "max_items" => 1
                }
              ]
            }
          },
          "pending"
        )

      one = fn place, bounds ->
        name = CyfrWeb.TypedSecrets.name(place)
        doc |> LazyHTML.query(~s(input[name="#{name}"]) <> bounds) |> Enum.count()
      end

      assert one.("0", ~s([type="number"][min="1"][max="3"][step="1"])) == 1
      assert one.("1", ~s([type="number"][min="0.5"][step="any"])) == 1
      # A text's length is said under it, counted as the holder counts it.
      assert one.("2", ~s([type="email"])) == 1
      assert one.("2", "[minlength], [maxlength]") == 0
      assert one.("3", ~s([type="date"])) == 1
      assert one.("4", ~s([type="url"])) == 1
      # Each shows what is typed.
      assert LazyHTML.query(doc, ~s(input[type="password"])) |> Enum.count() == 0
      assert "Choose up to 1." in texts(doc, "fieldset p")
    end

    test "a program's own field for a person's own words stands beside the pick its name pairs " <>
           "it with, and any other as the program gave it" do
      pick = fn name ->
        %{
          "name" => name,
          "title" => "Pick #{name}",
          "type" => "enum",
          "options" => [%{"value" => "npm", "label" => "npm"}]
        }
      end

      own = &%{"name" => &1, "title" => "Other #{&1}", "type" => "string"}

      doc =
        drawn(
          %{
            question: "f2",
            kind: "form",
            text: "The agent has 2 questions.",
            decline: true,
            form: %{
              "fields" => [
                pick.("q1"),
                own.("q1_other"),
                pick.("q2"),
                own.("q2_custom"),
                own.("q3_other")
              ]
            }
          },
          "pending"
        )

      # Each control is named by its field's place in the program's order.
      own_at = &~s(input[name="#{CyfrWeb.TypedSecrets.name(&1)}"])

      beside = fn pick, own ->
        doc
        |> LazyHTML.query(~s{fieldset:has(input[name="picked[#{pick}]"]) #{own_at.(own)}})
        |> Enum.count()
      end

      assert beside.("0", "1") == 1
      assert beside.("2", "3") == 1
      assert LazyHTML.query(doc, "fieldset " <> own_at.("4")) |> Enum.count() == 0
      assert LazyHTML.query(doc, own_at.("4")) |> Enum.count() == 1
    end

    test "the thread shows it, and shows that its program stopped when its work was taken over",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      %{row: row} = asked!(here, thread, @permission)
      # The pane's runner takes the turn over from the runner that left it,
      # whose program's session, and its question, are gone with it.
      pane = open_pane(conn, athanor, thread)
      at = ~s([id$="-msg-#{row.id}"])

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, at <> ~s([data-question="stopped"])) end,
        5_000,
        "the question stopped with the session that asked it"
      )

      assert has_element?(pane, at, "Claude Code asks")
      assert has_element?(pane, at, "Claude Code stopped before this was answered.")
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a thread whose program did not say whether it holds its session" do
    test "offers its person to start afresh, which lets the session go and sends nothing",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      actor = Sanctum.Context.actor(here)
      held!(thread, program_row!(actor), "sess_unsaid")
      offer = "button[phx-click=start_afresh]"
      line = "Aqua couldn't reopen this thread."
      strip = ~s([id$="-afresh"])
      choice = "Send a message to retry, or start a new session with this thread's posts."
      worked = "The earlier message may already have been worked on."

      ended! = fn taken ->
        {:ok, %{turn: turn}} =
          Aqua.Tape.accept(here, thread.id, %{
            message: %{author: here.user_id, sent_by: "person", content: "go on"},
            turn: %{agent: "aqua", requested_by: here.user_id, model: "scripted-small"}
          })

        end_line = Aqua.Tape.end_line(line, %{"afresh" => 0, "taken" => taken})
        {:ok, _} = Aqua.Tape.finish(here, turn, "failed", %{error: line, line: end_line})
      end

      # Where the program may have worked on a post that a new session is
      # given again, that is said before the press.
      ended!.(false)
      pane = open_pane(conn, athanor, thread)
      assert has_element?(pane, strip, choice)
      refute has_element?(pane, strip, worked)
      ended!.(true)

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, strip, worked <> " " <> choice) end,
        5_000,
        "the warning"
      )

      pane = open_pane(conn, athanor, thread)
      assert has_element?(pane, strip, worked <> " " <> choice)
      other = open_pane(conn, athanor, thread)
      assert has_element?(pane, offer, "Start afresh")
      count = length(Threads.messages(actor, thread.id))
      pane |> element(offer) |> render_click()
      refute has_element?(pane, offer)
      assert render(pane) =~ "Your next request will use this thread&#39;s posts."
      assert {:ok, %{session: nil, generation: 1}} = Aqua.Tape.brain(here, thread.id)
      assert length(Threads.messages(actor, thread.id)) == count

      # A page left open says why its press does nothing, and one opened
      # since offers none.
      other |> element(offer) |> render_click()
      assert render(other) =~ "This thread has gone on since"
      refute has_element?(open_pane(conn, athanor, thread), offer)
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # A member's thread takes no line, so what retries it is asking the member.
  test "a member's thread says to ask the member again beside Start afresh",
       %{conn: conn, athanor: athanor, here: here, thread: room} do
    actor = Sanctum.Context.actor(here)
    {:ok, child} = Threads.crew_thread(actor, room.id, "explorer")
    held!(child, program_row!(actor), "sess_unsaid")

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(here, child.id, %{
        message: %{author: here.user_id, sent_by: "person", content: "go on"},
        turn: %{agent: "explorer", requested_by: here.user_id, model: "scripted-small"}
      })

    line = "explorer couldn't reopen this thread."
    end_line = Aqua.Tape.end_line(line, %{"afresh" => 0, "taken" => false})
    {:ok, _} = Aqua.Tape.finish(here, turn, "failed", %{error: line, line: end_line})
    pane = open_pane(conn, athanor, child)

    assert has_element?(
             pane,
             ~s([id$="-afresh"]),
             "Ask explorer again to retry, or start a new session with this thread's posts."
           )

    Cyfr.Test.Sandbox.end_views()
  end

  # `session` held on `thread` as a driver's batch stores it, with its row.
  defp held!(thread, row, session) do
    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [brain_session: session, brain_progress: Jason.encode!(%{"row" => row.id})]
      )
  end

  describe "the crew" do
    # A member's thread takes no line, so it offers no model for one: the
    # model is said as text, and a pick sent from there is dropped, so the
    # room the pane turns back to sends with none.
    test "a member's thread offers no model to pick, and a pick sent from it leaves the room's " <>
           "next send without one",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      on_exit(fn -> PrismWeb.ModelCatalog.forget(here.instance, athanor.id) end)

      :ok =
        PrismWeb.ModelCatalog.remember(here.instance, athanor.id, %{
          "models" => %{"kept" => ["kept-model-1"]}
        })

      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      pane = open_pane(conn, athanor, room)
      assert has_element?(pane, ~s(select[name="model"]))

      send(pane.pid, {:switch_thread, child.id})
      on_thread!(pane, child.id)
      refute has_element?(pane, ~s(select[name="model"]))

      chosen = fn -> :sys.get_state(pane.pid).socket.assigns.model_override end
      render_change(pane, "select_model", %{"thread" => child.id, "model" => "kept-model-1"})
      assert chosen.() == nil

      send(pane.pid, {:switch_thread, room.id})
      on_thread!(pane, room.id)
      assert chosen.() == nil
      refute has_element?(pane, ~s(option[value="kept-model-1"][selected]))

      # Nor does one drawn for another thread, and one chosen here goes with
      # this thread.
      render_change(pane, "select_model", %{"thread" => child.id, "model" => "kept-model-1"})
      assert chosen.() == nil

      pane
      |> form(~s(form[phx-change="select_model"]), %{"model" => "kept-model-1"})
      |> render_change()

      assert chosen.() == "kept-model-1"
      send(pane.pid, {:switch_thread, child.id})
      on_thread!(pane, child.id)
      send(pane.pid, {:switch_thread, room.id})
      on_thread!(pane, room.id)
      assert chosen.() == nil
      Cyfr.Test.Sandbox.end_views()
    end

    test "a member's thread reads as it stands, offers no composer, and refuses a line sent there",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, child} = Threads.crew_thread(actor, room.id, "explorer")

      {:ok, said} =
        Threads.append(actor, child.id, %{
          author: Prima.Author.agent(),
          sent_by: "explorer",
          kind: "text",
          content: "Reading the plan."
        })

      pane = open_pane(conn, athanor, child)
      assert render(pane) =~ "Reading the plan."
      refute has_element?(pane, ~s([id$="-composer"]))
      refute has_element?(pane, "textarea")
      # Its menu says whom the thread is on.
      assert has_element?(pane, ~s([id$="-menu"]), "Aqua or crew member")

      # A line that still reaches the pane, from a page drawn before, is
      # refused where every send is taken, and writes nothing.
      render_click(pane, "submit", %{"message" => "go on"})

      assert :sys.get_state(pane.pid).socket.assigns.flash["error"] ==
               "A crew member's thread can be read, not written in — ask Aqua in your own thread."

      assert [%{id: only}] = Threads.messages(actor, child.id)
      assert only == said.id

      # The room it works under keeps its composer.
      assert has_element?(open_pane(conn, athanor, room), ~s([id$="-composer"]))
      Cyfr.Test.Sandbox.end_views()
    end

    test "a room shows a request with the reply under it, by the member's name and its outcome",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      request = request!(here, room, "explorer", "Build the site")
      reply = reply!(here, room, request, child, "Built it")

      pane = open_pane(conn, athanor, room)
      asked = ~s([id$="-m-#{request.id}"])

      assert has_element?(pane, asked, "You asked explorer · done")
      assert has_element?(pane, asked, "Build the site")
      assert has_element?(pane, ~s(#{asked} [id$="-reply-#{reply.id}"]), "explorer · done")
      refute has_element?(pane, ~s([id$="-m-#{reply.id}"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a request and the reply under it each draw what they hold, at their own message's address",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")

      held = fn name ->
        %{
          "attachments" => [
            %{
              "filename" => "#{name}.png",
              "stored_name" => "0-#{name}.png",
              "media_type" => "image/png"
            },
            %{
              "filename" => "#{name}.pdf",
              "stored_name" => "1-#{name}.pdf",
              "media_type" => "application/pdf"
            }
          ],
          "links" => [%{"url" => "https://example.com/#{name}", "title" => "The #{name}"}]
        }
      end

      {:ok, %{message: request}} =
        Aqua.Tape.accept(here, room.id, %{
          message: %{
            author: here.user_id,
            sent_by: "person",
            addressee: "explorer",
            status: "pending",
            content: "Build the site",
            payload: held.("brief")
          }
        })

      {:ok, %{message: reply}} =
        Aqua.Tape.accept(here, room.id, %{
          message: %{
            author: "aqua",
            sent_by: "explorer",
            addressee: "person",
            reply_to: request.id,
            outcome: "done",
            content: "Built it",
            payload:
              Map.merge(held.("result"), %{"from_thread" => child.id, "answers" => [request.id]})
          },
          answers: [request.id]
        })

      Enum.each([request, reply], &kept!(Sanctum.Context.actor(here), &1))

      pane = open_pane(conn, athanor, room)
      href = &PrismWeb.Focus.path(route(athanor), "/attachments/#{&1}/#{&2}")
      asked = ~s([id$="-m-#{request.id}"])
      answered = ~s(#{asked} [id$="-reply-#{reply.id}"])

      for {scope, row, name} <- [{asked, request, "brief"}, {answered, reply, "result"}] do
        assert has_element?(
                 pane,
                 ~s(#{scope} button img[src="#{href.(row.id, "0-#{name}.png")}"])
               )

        assert has_element?(
                 pane,
                 ~s(#{scope} [id$="-msg-#{row.id}-picture-0"].hidden img[src="#{href.(row.id, "0-#{name}.png")}"])
               )

        assert has_element?(
                 pane,
                 ~s(#{scope} a[href="#{href.(row.id, "1-#{name}.pdf")}"][download="#{name}.pdf"])
               )

        assert has_element?(
                 pane,
                 ~s(#{scope} a[href="https://example.com/#{name}"]),
                 "The #{name}"
               )
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a reply heard on the room marks every request it answers answered, under the one it replies to",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      first = request!(here, room, "explorer", "Build the site")
      second = request!(here, room, "explorer", "And test it")

      pane = open_pane(conn, athanor, room)
      assert has_element?(pane, ~s([id$="-m-#{first.id}"]), "You asked explorer · pending")
      assert has_element?(pane, ~s([id$="-m-#{second.id}"]), "You asked explorer · pending")

      reply = reply!(here, room, first, child, "Built and tested", [second.id])
      render(pane)

      assert has_element?(pane, ~s([id$="-m-#{first.id}"]), "You asked explorer · done")
      assert has_element?(pane, ~s([id$="-m-#{second.id}"]), "You asked explorer · done")

      assert has_element?(
               pane,
               ~s([id$="-m-#{first.id}"] [id$="-reply-#{reply.id}"]),
               "explorer · done"
             )

      refute has_element?(pane, ~s([id$="-m-#{second.id}"] [id$="-reply-#{reply.id}"]))
      refute has_element?(pane, ~s([id$="-m-#{reply.id}"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a room lists its crew threads, and a crew thread leads back to its room and retires through thread.archive",
         %{conn: conn, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      for name <- ["explorer", "reviewer"], do: member!(here, name)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      {:ok, reviewer} = Threads.crew_thread(actor, room.id, "reviewer")
      {:ok, _} = Threads.retire(actor, reviewer.id)
      {panel, pane} = panel_pane(conn, room)

      assert has_element?(pane, ~s([id$="-crew-#{explorer.id}"]), "explorer")
      refute has_element?(pane, ~s([id$="-crew-#{explorer.id}"]), "archived")
      assert has_element?(pane, ~s([id$="-crew-#{reviewer.id}"]), "reviewer · archived")
      refute has_element?(pane, ~s([id$="-crew-thread"]))

      pane |> element(~s([id$="-crew-#{explorer.id}"])) |> render_click()
      on_thread!(pane, explorer.id)

      strip = ~s([id$="-crew-thread"])
      assert has_element?(pane, strip, "explorer's thread")

      # The room, a daily thread, by its one name, its day in words as its
      # row's title holds it, never its ISO date.
      assert room.title == Calendar.strftime(room.day, "%a %-d %b %Y")

      assert has_element?(
               pane,
               ~s(#{strip} button[phx-click="open_thread"]),
               "Back to #{room.title}"
             )

      refute pane |> element(strip) |> render() =~ Date.to_iso8601(room.day)

      refute has_element?(pane, ~s([id$="-crew-#{explorer.id}"]))

      # Asked in the host's layer first; the yes retires it.
      pane |> element(~s(#{strip} button[phx-click="ask_archive"])) |> render_click()
      render(panel)

      assert ask_card(panel, "system-layer-panel") == %{
               title: "Archive explorer's thread?",
               sentence: "explorer's next job starts a new one.",
               label: "Archive"
             }

      assert {:ok, %{retired_at: nil}} = Threads.get(actor, explorer.id)
      answer_ask(panel, "system-layer-panel")
      render(pane)

      assert [_] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.CallLog,
                   where: l.tool == "thread" and l.action == "archive",
                   select: l.input
                 )
               )

      assert {:ok, %{retired_at: %DateTime{}}} = Threads.get(actor, explorer.id)
      assert has_element?(pane, strip, "Archived")
      refute has_element?(pane, ~s(button[phx-click="archive"]))
      refute has_element?(pane, ~s(button[phx-click="ask_archive"]))

      pane |> element(~s(#{strip} button[phx-click="open_thread"])) |> render_click()
      on_thread!(pane, room.id)
      assert has_element?(pane, ~s([id$="-crew-#{explorer.id}"]), "explorer · archived")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a request reads the outcome of the reply that resolved it, its own or another " <>
           "request's, as the reply lands and as the thread opens again",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")

      for {outcome, words} <- [
            {"failed", "failed"},
            {"cancelled", "cancelled"},
            {"uncertain", "outcome unknown"}
          ] do
        first = request!(here, room, "explorer", "Build the #{outcome} site")
        second = request!(here, room, "explorer", "And test the #{outcome} site")
        live = open_pane(conn, athanor, room)
        assert has_element?(live, ~s([id$="-m-#{first.id}"]), "You asked explorer · pending")

        reply = reply!(here, room, first, child, "It ended #{outcome}", [second.id], outcome)
        render(live)
        opened = open_pane(conn, athanor, room)

        for pane <- [live, opened] do
          for request <- [first, second] do
            assert has_element?(
                     pane,
                     ~s([id$="-m-#{request.id}"]),
                     "You asked explorer · #{words}"
                   )
          end

          assert has_element?(
                   pane,
                   ~s([id$="-m-#{first.id}"] [id$="-reply-#{reply.id}"]),
                   "explorer · #{words}"
                 )
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a request reads the outcome its stored resolver holds, whichever reply was announced",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      first = request!(here, room, "explorer", "Build the site")
      second = request!(here, room, "explorer", "And test it")
      live = open_pane(conn, athanor, room)
      assert has_element?(live, ~s([id$="-m-#{second.id}"]), "You asked explorer · pending")

      # A failed reply resolves the second request, its announcement lost:
      # written by the store alone, which broadcasts nothing.
      {:ok, _failed} =
        Arca.TurnStorage.accept_message(Sanctum.Context.actor(here), room.id, %{
          message: %{
            author: "aqua",
            sent_by: "explorer",
            addressee: "person",
            reply_to: second.id,
            outcome: "failed",
            content: "It broke",
            payload: %{"from_thread" => child.id, "answers" => [second.id]}
          },
          answers: [second.id]
        })

      # A later successful reply names it too, and is announced.
      _done = reply!(here, room, first, child, "Built it", [second.id])
      render(live)

      assert has_element?(live, ~s([id$="-m-#{first.id}"]), "You asked explorer · done")
      assert has_element?(live, ~s([id$="-m-#{second.id}"]), "You asked explorer · failed")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a failed reply draws CYFR's sentence, then the program's words in an element of " <>
           "their own, as text: no Markdown reads them and they make no link",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      request = request!(here, room, "explorer", "Build the site")

      words =
        "OpenCode reported an error of its provider: Read [help](https://example.invalid/docs)"

      line = Prima.Refusal.message({:harness, "explorer", {:provider, "provider_error", words}})
      reply = reply!(here, room, request, child, line, [], "failed")
      pane = open_pane(conn, athanor, room)
      selector = ~s([id$="-reply-#{reply.id}"])
      assert has_element?(pane, selector, "explorer · failed")
      assert has_element?(pane, selector, "explorer could not answer:")
      assert has_element?(pane, ~s(#{selector} [id$="-words"]), words)
      refute has_element?(pane, ~s(#{selector} [phx-hook="MarkdownContent"]))
      refute has_element?(pane, ~s(#{selector} a[href="https://example.invalid/docs"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a member's thread draws the line its failed turn left as CYFR's sentence, then the " <>
           "program's words as text: no Markdown reads them, no link, picture or markup",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      {:ok, child} = Threads.crew_thread(actor, room.id, "explorer")

      words =
        "Failure: [help](https://example.invalid/a) ![image](https://example.invalid/b) <i>abc</i>"

      line = Prima.Refusal.message({:harness, "Explorer", {:provider, "rate_limited", words}})

      {:ok, row} =
        Threads.append(actor, child.id, %{
          author: Prima.Author.system(),
          sent_by: "explorer",
          kind: "system",
          content: line
        })

      pane = open_pane(conn, athanor, child)
      selector = ~s([id$="-m-#{row.id}"])
      assert has_element?(pane, selector, "Explorer could not answer:")
      assert has_element?(pane, ~s(#{selector} [id$="-words"]), words)
      refute has_element?(pane, ~s(#{selector} [phx-hook="MarkdownContent"]))
      # CYFR's own sentence names the Aqua page, and the name is its link;
      # the program's words hold none, whatever they spell.
      route = Sanctum.Tenancy.Athanors.route_slug(athanor)
      link = ~s(#{selector} a[href="/a/#{route}/aqua"])
      assert pane |> element(link) |> render() =~ "Aqua page"
      refute has_element?(pane, ~s|#{selector} a:not([data-test="aqua-page-link"])|)
      refute has_element?(pane, ~s(#{selector} [id$="-words"] a))
      refute has_element?(pane, ~s(#{selector} img))
      refute has_element?(pane, ~s(#{selector} i))

      Cyfr.Test.Sandbox.end_views()
    end

    # A program's or a model provider's words are shown as they were
    # given, a time in them included, and one that does not read as a
    # time is shown as given too: the lift time CYFR writes reaches the
    # page only inside that text, so it is not told apart from it.
    test "a provider's time in its words is shown as given", %{
      conn: conn,
      athanor: athanor,
      here: here,
      thread: room
    } do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      request = request!(here, room, "explorer", "Build the site")
      words = "OpenCode reported an error of its provider: event 2026-12-14T13:32:17Z failed"
      line = Prima.Refusal.message({:harness, "explorer", {:provider, "provider_error", words}})
      reply = reply!(here, room, request, child, line, [], "failed")
      pane = open_pane(conn, athanor, room)
      said = ~s([id$="-reply-#{reply.id}"] [id$="-words"])
      got = pane |> element(said) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      assert got == words
      Cyfr.Test.Sandbox.end_views()
    end

    test "a lift time that does not read as a time is shown as given" do
      words = "OpenCode reported a usage or rate limit; it lifts at 2026-02-30T13:32:17Z: error"
      line = Prima.Refusal.message({:harness, "explorer", {:provider, "rate_limited", words}})
      html = render_component(&PrismWeb.CoreComponents.said_line/1, id: "bad-lift", line: line)
      assert LazyHTML.text(LazyHTML.from_fragment(html)) =~ words
    end

    test "a request's card opens its member's thread", %{conn: conn, here: here, thread: room} do
      {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(here), room.id, "explorer")
      request = request!(here, room, "explorer", "Build the site")
      {_panel, pane} = panel_pane(conn, room)

      open =
        ~s([id$="-m-#{request.id}"] button[phx-click="open_thread"][phx-value-id="#{child.id}"])

      assert has_element?(pane, open, "Open explorer's thread")
      pane |> element(open) |> render_click()
      on_thread!(pane, child.id)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a room lists the threads of its standing crew members alone; a member taken out " <>
           "of the crew keeps its thread",
         %{conn: conn, athanor: athanor, here: here, thread: room} do
      actor = Sanctum.Context.actor(here)
      for name <- ["explorer", "reviewer"], do: member!(here, name)
      {:ok, explorer} = Threads.crew_thread(actor, room.id, "explorer")
      {:ok, reviewer} = Threads.crew_thread(actor, room.id, "reviewer")
      :ok = Arca.delete(actor, Aqua.Files.Path.crew_file("reviewer"))
      {:ok, _} = Aqua.Files.Index.sync(here)

      pane = open_pane(conn, athanor, room)
      assert has_element?(pane, ~s([id$="-crew-#{explorer.id}"]), "explorer")
      refute has_element?(pane, ~s([id$="-crew-#{reviewer.id}"]))
      assert {:ok, %{id: id}} = Threads.get(actor, reviewer.id)
      assert id == reviewer.id

      Cyfr.Test.Sandbox.end_views()
    end

    test "the pane in Aqua's panel leaves its menu to the panel's hook: no press away or " <>
           "Escape of its own closes it",
         %{conn: conn, thread: room} do
      {_panel, pane} = panel_pane(conn, room)
      assert has_element?(pane, "#aqua-panel-pane-menu[hidden]")
      refute has_element?(pane, "#aqua-panel-pane-menu[phx-click-away]")
      refute has_element?(pane, "#aqua-panel-pane-menu[phx-window-keydown]")

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # An offer's result row as the loop writes it (`Aqua.Loop`): a model's
  # `tool_result`, `proposed`. (`kind` writes a page's `page_result` row
  # holding one, which no page's call makes: a page offers nothing.)
  defp proposed!(here, thread, proposal, kind \\ "tool_result") do
    {:ok, row} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        kind: kind,
        status: "proposed",
        content: Jason.encode!(proposal),
        payload: %{
          "tool_call_id" => "c1",
          "name" => "aqua",
          "is_error" => false,
          "proposal" => proposal
        }
      })

    row
  end

  defp card(row, part), do: ~s([id$="-proposal-#{row.id}-#{part}"])

  # A pack a turn offered from a GitHub repository waits for the person:
  # its card names the pack, its folder, "its top" for the repository's,
  # and the repository at its ref, and its one act, Read its sheet, opens
  # the Aqua page on this offer's sheet. It keeps nothing itself.
  describe "a pack a turn offered" do
    test "its card shows the pack, its folder and the repository at its ref, and links to " <>
           "its sheet",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      top =
        proposed!(here, thread, %{
          "pack" => "superpowers",
          "owner" => "obra",
          "repo" => "superpowers",
          "ref" => "main",
          "folder" => ""
        })

      inner =
        proposed!(here, thread, %{
          "pack" => "review",
          "owner" => "acme",
          "repo" => "plugins",
          "ref" => "v1.2.0",
          "folder" => "plugins/review"
        })

      pane = open_pane(conn, athanor, thread)

      assert pane |> element(card(top, "offer")) |> render() =~
               "Aqua offers the pack superpowers, folder its top, from obra/superpowers at main"

      assert pane |> element(card(inner, "offer")) |> render() =~
               "Aqua offers the pack review, folder plugins/review, from acme/plugins at v1.2.0"

      for row <- [top, inner] do
        sheet =
          PrismWeb.Focus.path(athanor, "/aqua?pack_offer=" <> row.id <> "#aqua-permissions")

        assert pane |> element(card(row, "sheet")) |> render() =~ ~s(href="#{sheet}")
        assert pane |> element(card(row, "sheet")) |> render() =~ "Read its sheet"
        refute has_element?(pane, card(row, "save"))
      end
    end

    # The pane reads the thread's offers as such: one behind more than the
    # pane's window of newer results has its card while its row can be
    # seen. A page offers nothing (`Arca.TurnStorage.own_turn/3`), so a
    # page's result row is drawn as no card, whatever it holds, and so is
    # a row whose proposal is no pack's or share's offer, a scroll's or a
    # file's among them.
    test "an offer has its card behind many newer results; a page's result and a scroll are none",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      actor = Sanctum.Context.actor(here)
      offer = %{"owner" => "obra", "repo" => "superpowers", "ref" => "main", "folder" => ""}
      older = proposed!(here, thread, Map.put(offer, "pack", "older"))

      for n <- 1..501 do
        {:ok, _result} =
          Threads.append(actor, thread.id, %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            kind: "tool_result",
            content: "result #{n}",
            payload: %{"tool_call_id" => "c#{n}", "name" => "files", "is_error" => false}
          })
      end

      paged = proposed!(here, thread, Map.put(offer, "pack", "paged"), "page_result")

      scrolls = [
        proposed!(here, thread, %{
          "name" => "mine:fern",
          "description" => "d",
          "content" => "c",
          "against" => "none"
        }),
        proposed!(here, thread, %{
          "name" => "mine:fern",
          "path" => "skills/fern/notes.md",
          "content" => "shade",
          "against" => "none"
        })
      ]

      pane = open_pane(conn, athanor, thread)

      assert pane |> element(card(older, "offer")) |> render() =~ "Aqua offers the pack older"
      refute has_element?(pane, card(paged, "offer"))

      for row <- scrolls, do: refute(has_element?(pane, ~s([id$="-proposal-#{row.id}"])))
    end
  end

  # A share of the person's tincture a turn offered for a chat waits for
  # the person: its row names the tincture and the chat, and its one act,
  # Open the sheet, reads the row, the tincture and the seat again under
  # the person's own session and opens the sharing sheet on the panel's
  # layer, preset with both. The offer shares nothing; the sheet's confirm
  # does.
  describe "a share a turn offered" do
    setup %{here: here, user: user} do
      {:ok, plans} = Sanctum.SharedThreads.create(here.instance, user.user_id, "Plans")
      {:ok, market} = Sanctum.SharedThreads.create(here.instance, user.user_id, "Market")
      share_tincture!(here, "atlas")
      {:ok, plans: plans, market: market}
    end

    defp offered!(here, thread, tincture, chat),
      do: proposed!(here, thread, %{"share" => %{"tincture" => tincture, "thread" => chat.id}})

    @share_sheet ~s(#system-layer-panel-dialog [data-kind="share"] form#system-layer-panel-share)

    defp chosen?(panel, chat),
      do:
        has_element?(
          panel,
          @share_sheet <> ~s( input[name="audience"][value="shared_thread:#{chat.id}"][checked])
        )

    defp tincture_shares(here) do
      {:ok, shares} = Sanctum.Shares.list(here)
      shares
    end

    defp share_lines(here, chat) do
      {:ok, lines} = Sanctum.SharedThreads.messages(here.instance, here.user_id, chat.id)
      for %{content: content} <- lines, content =~ ~r/ shared \S+ here: /, do: content
    end

    # The shell and the panel each mount a layer that hears its own
    # records' facts alone (`listen: :own`). The record the panel's sheet
    # asked is the panel's own; the shell's layer holds nothing of it, and
    # the proof makes the share once.
    test "Open the sheet opens the sharing sheet preset with the tincture and the chat; " <>
           "nothing is shared until its confirm, which makes the share and its line once",
         %{conn: conn, here: here, thread: thread, plans: plans} do
      row = offered!(here, thread, "t:local.atlas", plans)
      {desktop, _html} = mount_desktop(conn)
      panel = child!(desktop, "aqua-panel")
      send(panel.pid, {:open, :aqua, thread.id})
      render(panel)
      pane = on_thread!(child!(panel, "aqua-panel-pane"), thread.id)

      assert pane |> element(card(row, "offer")) |> render() =~
               "Aqua offers to share atlas with Plans"

      pane |> element(card(row, "sheet")) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> has_element?(panel, @share_sheet) end,
        2_000,
        "the sheet on the panel's layer"
      )

      assert has_element?(panel, "#system-layer-panel-title", "Share atlas")
      assert chosen?(panel, plans)
      assert tincture_shares(here) == []

      panel |> form(@share_sheet) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "share.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(here), here.user_id)

      assert tincture_shares(here) == []
      assert share_lines(here, plans) == []

      record = ~s([data-test="confirmation"][data-ref="#{ref}"])

      assert has_element?(panel, "#system-layer-panel " <> record <> ~s([data-own="true"]))

      # Only the panel's layer holds the record's change, which it alone
      # makes again once proven; the shell's, hearing its own alone, holds
      # nothing of it.
      assert Map.has_key?(layer_assigns(panel, "system-layer-panel").held, ref)
      shell_layer = layer_assigns(desktop, "system-layer-desktop")
      assert shell_layer.listen == :own
      refute Map.has_key?(shell_layer.held, ref)
      refute Map.has_key?(shell_layer.panels, ref)

      Sanctum.TestContext.prove!(here, ref)

      Prima.Test.Wait.wait_until(
        fn -> tincture_shares(here) != [] end,
        2_000,
        "the share made once confirmed"
      )

      assert [%{tincture: "t:local.atlas", audience: "thread", thread_id: thread_id}] =
               tincture_shares(here)

      assert thread_id == plans.id
      assert [_line] = share_lines(here, plans)

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, "#aqua-panel-pane-flash-info", "Shared.") end,
        2_000,
        "the thread the sheet was opened from said the share was made"
      )

      # The offer was taken up: its card says so, and offers it again once
      # the share is taken back.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, card(row, "offer"), "atlas is shared with Plans") end,
        2_000,
        "the card to say it is shared"
      )

      refute has_element?(pane, card(row, "sheet"))

      # Made once: no layer made it again, so none was refused as shared.
      render(desktop)
      assert [_share] = tincture_shares(here)
      refute render(panel) =~ "already shared"
      refute render(desktop) =~ "already shared"

      [%{id: share}] = tincture_shares(here)

      {:ok, _} =
        Sanctum.TestContext.confirming(
          here,
          &Sanctum.Shares.revoke(&1, share, %{audience: "thread", thread_id: plans.id})
        )

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, card(row, "sheet")) end,
        2_000,
        "the offer again"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # Every offer drawn is told by one read of the person's shares, each read
    # being a call their activity keeps; a thread with none reads nothing.
    test "five offers read the shares once, and again only as a share is made or ended",
         %{conn: conn, athanor: athanor, here: here, thread: thread, plans: plans} do
      reads = fn ->
        {:ok, decisions} = Sanctum.Decisions.list(here, limit: 200)
        Enum.count(decisions, &(&1.tool == "share" and &1.action == "list"))
      end

      changed = fn pane, kind ->
        send(pane.pid, Cyfr.Bus.ShareChanged.new(kind, "shr_another"))
        render(pane)
      end

      bare = open_pane(conn, athanor, thread)
      changed.(bare, :created)
      assert reads.() == 0

      rows = for _ <- 1..5, do: offered!(here, thread, "t:local.atlas", plans)
      pane = open_pane(conn, athanor, thread)
      for row <- rows, do: assert(has_element?(pane, card(row, "sheet")))
      assert reads.() == 1

      for kind <- [:rotated, :rebound, :caps], do: changed.(pane, kind)
      assert reads.() == 1

      changed.(pane, :created)
      assert reads.() == 2
      Cyfr.Test.Sandbox.end_views()
    end

    # A proposal whose share sits beside a file's or a scroll's fields, its
    # thread outside the share, is no offer: the tool makes none of that
    # shape, so the pane draws no offer for it and no sheet opens from it.
    for {kind, fields} <- [
          file: %{"name" => "guide", "path" => "guide.md"},
          scroll: %{"name" => "mine:guide", "description" => "A guide"}
        ] do
      test "a #{kind} proposal carrying a stray share draws no offer for everyone",
           %{conn: conn, here: here, thread: thread, plans: plans} do
        row =
          proposed!(
            here,
            thread,
            Map.merge(unquote(Macro.escape(fields)), %{
              "share" => %{"tincture" => "t:local.atlas"},
              "thread" => plans.id,
              "content" => "instructions",
              "against" => "none"
            })
          )

        {_panel, pane} = panel_pane(conn, thread)
        assert {:error, {:not_found, "Offer", _}} = Aqua.offered_share(here, row.id)
        offer = has_element?(pane, card(row, "offer"))
        everyone = render(pane) =~ "everyone on this CYFR"
        Cyfr.Test.Sandbox.end_views()
        refute offer
        refute everyone
      end
    end

    # What the person reads when they confirm is what is shared: while a
    # share's proof waits, a change of the sheet's choice is refused and the
    # sheet goes on showing what was submitted, both ways round.
    for {from, to} <- [{:everyone, :plans}, {:plans, :everyone}] do
      test "a sheet submitted for #{from} keeps showing #{from} when #{to} is chosen while its " <>
             "proof waits, and the share made is with #{from}",
           %{conn: conn, here: here, thread: thread, plans: plans} do
        audience = fn
          :everyone -> "everyone"
          :plans -> "shared_thread:#{plans.id}"
        end

        offer =
          if unquote(from) == :everyone,
            do: %{"share" => %{"tincture" => "t:local.atlas"}},
            else: %{"share" => %{"tincture" => "t:local.atlas", "thread" => plans.id}}

        row = proposed!(here, thread, offer)
        {panel, pane} = panel_pane(conn, thread)
        pane |> element(card(row, "sheet")) |> render_click()

        submitted =
          @share_sheet <>
            ~s( input[name="audience"][value="#{audience.(unquote(from))}"][checked])

        Prima.Test.Wait.wait_until(fn -> has_element?(panel, submitted) end, 2_000, "the sheet")
        panel |> form(@share_sheet) |> render_submit()

        assert {:ok, [%{ref: ref, operation: "share.create"}]} =
                 Arca.PendingConfirmations.list_open(Sanctum.Context.actor(here), here.user_id)

        panel
        |> form(@share_sheet, %{"audience" => audience.(unquote(to))})
        |> render_change()

        assert has_element?(panel, submitted)

        refute has_element?(
                 panel,
                 @share_sheet <>
                   ~s( input[name="audience"][value="#{audience.(unquote(to))}"][checked])
               )

        assert has_element?(
                 panel,
                 @share_sheet <> ~s( fieldset[data-test="share-audience"][disabled])
               )

        assert has_element?(panel, ~s([data-test="confirmation"][data-ref="#{ref}"]))
        assert tincture_shares(here) == []

        Sanctum.TestContext.prove!(here, ref)

        Prima.Test.Wait.wait_until(
          fn -> tincture_shares(here) != [] end,
          2_000,
          "the share made once confirmed"
        )

        made = Enum.map(tincture_shares(here), &{&1.audience, &1.thread_id})
        Cyfr.Test.Sandbox.end_views()

        assert made ==
                 if(unquote(from) == :everyone,
                   do: [{"everyone", nil}],
                   else: [{"thread", plans.id}]
                 )
      end
    end

    test "an offer whose thread sits outside its share is no offer: not drawn, and no sheet " <>
           "opens from it",
         %{here: here, thread: thread, plans: plans} do
      row =
        proposed!(here, thread, %{
          "share" => %{"tincture" => "t:local.atlas"},
          "thread" => plans.id
        })

      refute PrismWeb.ThreadPaneLive.drawn?(row)
      assert {:error, {:not_found, "Offer", _}} = Aqua.offered_share(here, row.id)
    end

    test "an offer that names no chat says everyone on this CYFR, and Open the sheet opens " <>
           "the sheet preset to everyone; nothing is shared until its confirm, which shares " <>
           "with everyone",
         %{conn: conn, here: here, thread: thread, plans: plans} do
      row = proposed!(here, thread, %{"share" => %{"tincture" => "t:local.atlas"}})
      {panel, pane} = panel_pane(conn, thread)

      assert pane |> element(card(row, "offer")) |> render() =~
               "Aqua offers to share atlas with everyone on this CYFR"

      pane |> element(card(row, "sheet")) |> render_click()

      everyone = @share_sheet <> ~s( input[name="audience"][value="everyone"][checked])

      Prima.Test.Wait.wait_until(
        fn -> has_element?(panel, everyone) end,
        2_000,
        "the sheet preset to everyone"
      )

      assert has_element?(panel, "#system-layer-panel-title", "Share atlas")
      refute chosen?(panel, plans)
      assert tincture_shares(here) == []

      panel |> form(@share_sheet) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "share.create"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(here), here.user_id)

      assert tincture_shares(here) == []

      Sanctum.TestContext.prove!(here, ref)

      Prima.Test.Wait.wait_until(
        fn -> tincture_shares(here) != [] end,
        2_000,
        "the share made once confirmed"
      )

      assert [%{tincture: "t:local.atlas", audience: "everyone"}] = tincture_shares(here)
      assert share_lines(here, plans) == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "two offers of one tincture for two chats, the second while the first's sheet is " <>
           "queued, open two sheets, each with its own chat",
         %{conn: conn, here: here, thread: thread, plans: plans, market: market} do
      first = offered!(here, thread, "t:local.atlas", plans)
      second = offered!(here, thread, "t:local.atlas", market)
      {panel, pane} = panel_pane(conn, thread)

      pane |> element(card(first, "sheet")) |> render_click()
      pane |> element(card(second, "sheet")) |> render_click()

      Prima.Test.Wait.wait_until(fn -> chosen?(panel, plans) end, 2_000, "the first sheet")
      panel |> element(~s(#system-layer-panel button[phx-click="dismiss"])) |> render_click()

      Prima.Test.Wait.wait_until(fn -> chosen?(panel, market) end, 2_000, "the second sheet")
      assert tincture_shares(here) == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "a tincture removed since, or a chat left since, opens nothing and says so",
         %{conn: conn, here: here, user: user, thread: thread, plans: plans} do
      bob = test_user()
      left = Cyfr.Test.ShareFixtures.thread!([bob.user_id, user.user_id], "Left")
      :ok = Cyfr.Test.ShareFixtures.leave!(left, %{user: %{id: user.user_id}})

      gone = offered!(here, thread, "t:local.gone", plans)
      gone_everyone = proposed!(here, thread, %{"share" => %{"tincture" => "t:local.gone"}})
      unseated = offered!(here, thread, "t:local.atlas", left)
      {panel, pane} = panel_pane(conn, thread)

      for {row, words} <- [
            {gone, "That tincture is no longer one of yours, so no sheet opened."},
            {gone_everyone, "That tincture is no longer one of yours, so no sheet opened."},
            {unseated, "You are no longer in that chat, so no sheet opened."}
          ] do
        pane |> element(card(row, "sheet")) |> render_click()
        assert has_element?(pane, ~s([id$="-flash-error"]), words)
        refute has_element?(panel, @share_sheet)
      end

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # A tincture of the athanor, `t:local.<name>`, as the registry holds one
  # installed.
  # A layer's assigns, by its id, in the view that mounts it.
  defp layer_assigns(view, id) do
    {by_cid, _ids, _next} = :sys.get_state(view.pid).components

    Enum.find_value(by_cid, fn {_cid, entry} ->
      if elem(entry, 0) == PrismWeb.SystemLayer and elem(entry, 1) == id, do: elem(entry, 2)
    end)
  end

  defp share_tincture!(ctx, name) do
    actor = Sanctum.Context.actor(ctx)
    now = DateTime.utc_now()

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"}
    }

    {:ok, _row} =
      Arca.EntryStorage.put_entry(actor, %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: "sha256:" <> String.duplicate("d", 64),
        release_digest: "sha256:" <> String.duplicate("e", 64),
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|pane",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  describe "a reply that ends with a block of choices" do
    # A soul turn of `thread` the person's line opened, at `status`.
    defp soul_turn!(here, thread, status) do
      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(Sanctum.Context.actor(here), thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "export"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
        })

      turn_status!(turn, status)
    end

    defp turn_status!(turn, status) do
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [status: status]
        )

      turn
    end

    # A row the turn's brain says, through the tape, which tells the pane.
    defp brain_said!(here, thread, turn, content, payload \\ %{"step_id" => "stp_said"}) do
      {:ok, row} =
        Aqua.Tape.append(here, thread.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "text",
          content: content,
          payload: payload,
          turn_id: turn.id
        })

      row
    end

    defp turn_finished(pane, athanor, thread) do
      send(pane.pid, %Cyfr.Bus.ThreadEvent{
        athanor_id: athanor.id,
        thread_id: thread.id,
        kind: :turn_finished,
        data: %{}
      })
    end

    test "shows as the text it is: Aqua asks with a card, and a reply draws no buttons",
         %{conn: conn, athanor: athanor, here: here} do
      Sanctum.TestContext.ready!(athanor.id)
      Cyfr.Test.Sandbox.stop_work_on_exit()
      {:ok, today} = Aqua.Day.current(here)
      pane = open_pane(conn, athanor, today)
      turn = soul_turn!(here, today, "running")
      block = "```choices #{turn.id}\nWhich database?\n- PostgreSQL\n- SQLite\n```"
      row = brain_said!(here, today, turn, "Pick one.\n\n" <> block)

      turn_status!(turn, "completed")
      turn_finished(pane, athanor, today)
      second = open_pane(conn, athanor, today)

      for view <- [pane, second] do
        Prima.Test.Wait.wait_until(fn -> has_element?(view, ~s([id$="-msg-#{row.id}"])) end)
        shown = view |> element(~s([id$="-msg-#{row.id}"])) |> render()
        assert shown =~ "Pick one."
        assert shown =~ "Which database?"
        assert shown =~ "- SQLite"
        refute has_element?(view, ~s([id$="-choices-#{row.id}"]))
        refute has_element?(view, ~s([phx-click="choose"]))
      end
    end
  end

  describe "a harness at work" do
    defp told(pane, thread) do
      fn kind, data ->
        send(pane.pid, %Cyfr.Bus.ThreadEvent{
          athanor_id: thread.athanor_id,
          thread_id: thread.id,
          kind: kind,
          data: data
        })
      end
    end

    defp runs(told, user, turn_id) do
      told.(:turn_starting, user.user_id)
      told.(:turn_started, turn_id)
      told.(:turn_fence, %{turn_id: turn_id, fence: 1})
    end

    defp listed(turn_id, fence, entries), do: %{turn_id: turn_id, fence: fence, entries: entries}

    # A call worded by `sentence`, under a tool's name no row draws.
    defp ran(sentence, status, details \\ []),
      do: %{tool: "tool_name", sentence: sentence, status: status, details: details}

    @rows ~s([data-test="tool-activity"])

    # A message sent while Aqua answers joins the turn, and the answer being
    # written stands beneath it: the pane says it is read next, until the turn
    # writes a row, after which the next round reads it.
    test "a message sent while Aqua answers is said to be read next until that answer is written",
         %{conn: conn, athanor: athanor, here: here, thread: thread, user: user} do
      actor = Sanctum.Context.actor(here)

      pane = open_pane(conn, athanor, thread)
      told = told(pane, thread)
      # Posted once the page has the thread, whose runner would else take it up.
      waits = ~s([id$="-unread-post"])

      {:ok, %{turn: turn}} =
        Aqua.Tape.accept(%{here | origin: :interactive}, thread.id, %{
          message: %{author: user.user_id, sent_by: "person", content: "Name five paper sizes"},
          turn: %{agent: "aqua", requested_by: user.user_id, origin: :interactive, options: %{}}
        })

      runs(told, user, turn.id)
      refute has_element?(pane, waits)

      ask = fn words ->
        {:ok, %{message: row}} =
          Aqua.Tape.accept(%{here | origin: :interactive}, thread.id, %{
            message: %{author: user.user_id, sent_by: "person", content: words},
            steer_turn_id: turn.id
          })

        told.(:message, row)
      end

      ask.("which one fits a menu?")
      assert has_element?(pane, waits, "Your last message is read next.")

      {:ok, answer} =
        Threads.append(
          actor,
          thread.id,
          Map.put(said("A3, A4, A5, Letter, Legal."), :turn_id, turn.id)
        )

      told.(:message, answer)
      refute has_element?(pane, waits)

      ask.("thanks")
      assert has_element?(pane, waits)
      told.(:turn_finished, %{status: "completed"})
      refute has_element?(pane, waits)
      Cyfr.Test.Sandbox.end_views()
    end

    # The fizz says a reply is on its way and the flask that a step is
    # under way: never both, and neither once the turn has ended.
    test "the fizz stands at the foot until the turn writes or takes a step up, whose line has the flask in its place",
         %{conn: conn, athanor: athanor, thread: thread, user: user} do
      pane = open_pane(conn, athanor, thread)
      told = told(pane, thread)
      shown = fn -> {has_element?(pane, ".sparkle"), has_element?(pane, @rows <> " .brew")} end
      assert shown.() == {false, false}

      runs(told, user, "trn_a")
      assert shown.() == {true, false}
      told.(:tool_activity, listed("trn_a", 1, [ran("Read a file", :running)]))
      assert shown.() == {false, true}
      told.(:tool_activity, listed("trn_a", 1, []))
      assert shown.() == {true, false}
      told.(:turn_finished, %{status: "completed"})
      assert shown.() == {false, false}
      Cyfr.Test.Sandbox.end_views()
    end

    test "a list of an ended turn, of another turn or of an earlier holder of the running one " <>
           "shows no rows; the running turn's own does",
         %{conn: conn, athanor: athanor, thread: thread, user: user} do
      pane = open_pane(conn, athanor, thread)
      told = told(pane, thread)

      runs(told, user, "trn_a")
      told.(:tool_activity, listed("trn_a", 1, [ran("Read a file", :running)]))
      assert has_element?(pane, @rows, "Read a file")

      # After A's end.
      told.(:turn_finished, %{status: "completed"})
      told.(:tool_activity, listed("trn_a", 1, [ran("Read a file", :running)]))
      refute has_element?(pane, @rows)

      # Again after B starts.
      runs(told, user, "trn_b")
      told.(:tool_activity, listed("trn_a", 1, [ran("Read a file", :running)]))
      refute has_element?(pane, @rows)
      told.(:tool_activity, listed("trn_b", 1, [ran("Wrote a file", :running)]))
      assert has_element?(pane, @rows, "Wrote a file")

      # B taken over under a new fence: the earlier holder's list is not B's.
      told.(:turn_fence, %{turn_id: "trn_b", fence: 2})
      refute has_element?(pane, @rows)
      told.(:tool_activity, listed("trn_b", 1, [ran("Wrote a file", :running)]))
      refute has_element?(pane, @rows)
      told.(:tool_activity, listed("trn_b", 2, [ran("Searched the files", :running)]))
      assert has_element?(pane, @rows, "Searched the files")
      refute has_element?(pane, @rows, "Wrote a file")
    end

    test "a run reads as its sentence and Running while it runs: never its tool's name or what its " <>
           "harness said of it, and gone once it ends",
         %{conn: conn, athanor: athanor, thread: thread, user: user} do
      pane = open_pane(conn, athanor, thread)
      told = told(pane, thread)
      runs(told, user, "trn_a")
      start = ~s|echo "<img src=x onerror=alert(1)>"|
      change = "-<b>old</b>\n+<script>alert(2)</script>"

      told.(
        :tool_activity,
        listed("trn_a", 1, [
          ran("Used a tool", :running, [start, change]),
          ran("Read a file", :done)
        ])
      )

      assert [entry] =
               pane
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(@rows <> " li")
               |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert entry == "Used a tool" <> "Running"
      # Everything the row holds but its classes' names, one of them "bold".
      html = pane |> element(@rows) |> render() |> String.replace(~r/class="[^"]*"/, "")
      for said <- ["tool_name", "echo", "old", "alert"], do: refute(html =~ said)

      told.(:tool_activity, listed("trn_a", 1, [ran("Used a tool", :done, [start, change])]))
      refute has_element?(pane, @rows)
    end

    test "a pane opened while its thread's turn runs in another opening draws that turn's " <>
           "rows from the bus, and never an older turn's",
         %{conn: conn, athanor: athanor, here: here, thread: thread} do
      Sanctum.TestContext.ready!(athanor.id)
      turn = soul_turn!(here, thread, "running")
      node = "s3b-peer-#{System.unique_integer([:positive])}"
      boot = node <> "#boot"
      now = DateTime.utc_now()

      # The other opening's lease as its row, rolled back with the test: a
      # take would record a slot of this opening's that outlives it.
      Arca.Repo.insert!(%Arca.Schemas.Lease{
        id: 1,
        node: node,
        owner: boot,
        generation: 1,
        fence: 1,
        lease_until: DateTime.add(now, 60, :second),
        taken_at: now,
        release: Prima.Version.current()
      })

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [runner_id: boot, fence: 1]
        )

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [active_turn_id: turn.id]
        )

      assert {:error, :held_elsewhere} =
               Aqua.thread_state(Arca.Test.SuiteBoot.instance(), thread.id, athanor.id)

      pane = open_pane(conn, athanor, thread)

      Aqua.Tape.announce(here, thread.id, :turn_fence, %{turn_id: turn.id, fence: 1})

      Aqua.Tape.announce(
        here,
        thread.id,
        :tool_activity,
        listed(turn.id, 1, [ran("Read a file", :running)])
      )

      Prima.Test.Wait.wait_until(fn -> has_element?(pane, @rows, "Read a file") end)

      Aqua.Tape.announce(
        here,
        thread.id,
        :tool_activity,
        listed("trn_older", 1, [ran("Searched the files", :running)])
      )

      Aqua.Tape.announce(
        here,
        thread.id,
        :tool_activity,
        listed(turn.id, 0, [ran("Wrote a file", :running)])
      )

      assert has_element?(pane, @rows, "Read a file")
      refute has_element?(pane, @rows, "Searched the files")
      refute has_element?(pane, @rows, "Wrote a file")
    end

    test "a running turn shows its answer and its rows and no fold of reasoning, and at its " <>
           "end the rows go while the final answer stays",
         %{conn: conn, athanor: athanor, here: here, user: user} do
      Sanctum.TestContext.ready!(athanor.id)
      Cyfr.Test.Sandbox.stop_work_on_exit()
      {:ok, today} = Aqua.Day.current(here)
      # The pane's runner is up before the turn is, so it recovers none.
      pane = open_pane(conn, athanor, today)
      turn = soul_turn!(here, today, "running")
      told = told(pane, today)
      runs(told, user, turn.id)

      answer = fn seq, text ->
        %{
          turn_id: turn.id,
          fence: 1,
          source: turn.id,
          step_id: "msg_1",
          ordinal: 0,
          role: nil,
          seq: {0, seq},
          text: text
        }
      end

      told.(:delta, answer.(1, "The answer "))

      # Drawn with the text it began with, it is sent what it grew by, and
      # nothing else of the page is sent.
      streaming = ~s([id$="-streaming-msg_1"])
      assert has_element?(pane, streaming <> ~s([data-raw-content="The answer "][data-size="11"]))

      assert [%{e: [["aqua:written", %{id: id} = piece]]} = update] =
               updates_sent(pane, fn -> told.(:delta, answer.(2, "is 42.")) end)

      assert map_size(update) == 1
      assert piece == %{id: id, at: 11, size: 17, text: "is 42."}
      assert has_element?(pane, streaming <> "#" <> id)

      told.(:tool_activity, listed(turn.id, 1, [ran("Read a file", :running)]))
      assert has_element?(pane, @rows, "Read a file")
      refute has_element?(pane, "details")

      # The answer's row lands in place of what streamed.
      row = brain_said!(here, today, turn, "The answer is 42.", %{"brain_message" => "msg_1"})
      # An answer's Markdown is drawn in the browser from its raw text.
      answered = ~s([id$="-msg-#{row.id}"][data-raw-content="The answer is 42."])
      Prima.Test.Wait.wait_until(fn -> not has_element?(pane, streaming) end)
      assert has_element?(pane, answered)
      # And no empty box below it, whose gap would move it up.
      refute has_element?(pane, ~s([id$="-writing"]))
      assert has_element?(pane, @rows, "Read a file")

      turn_status!(turn, "completed")
      turn_finished(pane, athanor, today)
      Prima.Test.Wait.wait_until(fn -> not has_element?(pane, @rows) end)
      assert has_element?(pane, answered)

      # Opened again, the thread holds the answer and nothing of the work.
      again = open_pane(conn, athanor, today)
      assert has_element?(again, answered)
      refute has_element?(again, @rows)
    end

    test "an answer being written is sent whole, as the model wrote it, when the browser asks " <>
           "because a piece did not follow what it holds",
         %{conn: conn, athanor: athanor, thread: thread, user: user} do
      pane = open_pane(conn, athanor, thread)
      told = told(pane, thread)
      runs(told, user, "trn_half")

      for {text, seq} <- Enum.with_index(["Half ", "a ", "thought é", " more "], 1) do
        told.(:delta, %{
          turn_id: "trn_half",
          fence: 1,
          source: "trn_half",
          step_id: "msg_half",
          ordinal: 0,
          role: nil,
          seq: {0, seq},
          text: text
        })
      end

      assert_push_event(pane, "aqua:written", %{at: 5, size: 7, text: "a "})
      assert_push_event(pane, "aqua:written", %{at: 7, size: 17, text: "thought é"})
      assert_push_event(pane, "aqua:written", %{at: 17, size: 23, text: " more "})

      # Its last space with it: the next piece follows.
      render_hook(pane, "draw_answers", %{})
      assert_push_event(pane, "aqua:written", %{at: 0, size: 23, text: "Half a thought é more "})
    end
  end

  describe "a card in the chat" do
    @canvas "t:alice.board:1.2.0"

    # Cards Aqua puts in `thread` under a turn of its own, which then ends:
    # each entry's id and key as `Arca.Cards.put/3` answers them.
    defp aqua_cards!(here, thread, entries) do
      actor = Sanctum.Context.actor(here)

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: here.user_id, sent_by: "person", content: "go"},
          turn: %{agent: "aqua", requested_by: here.user_id, origin: :interactive}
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

    setup %{athanor: athanor} do
      Sanctum.TestContext.ready!(athanor.id)
      Cyfr.Test.Sandbox.stop_work_on_exit()
      :ok
    end

    test "a line of Aqua's names a card by its title where it wrote the card's key, as it lands " <>
           "and opened again; a key of no card, and a person's own line, stay as written",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)
      [%{key: key}] = aqua_cards!(here, today, [%{"title" => "Buy coffee"}])
      pane = open_pane(conn, athanor, today)

      {:ok, aquas} =
        Aqua.Tape.append(here, today.id, %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "#{key} is open; C999999 names no card."
        })

      {:ok, own} =
        Aqua.Tape.append(here, today.id, %{
          author: here.user_id,
          sent_by: "person",
          content: "What about #{key}?"
        })

      named =
        ~s([id$="-m-#{aquas.id}"] [data-raw-content="«Buy coffee» is open; C999999 names no card."])

      own_line = ~s([id$="-m-#{own.id}"])
      as_written = "What about #{key}?"

      Prima.Test.Wait.wait_until(
        fn -> has_element?(pane, named) and has_element?(pane, own_line, as_written) end,
        2_000,
        "both lines are drawn"
      )

      again = open_pane(conn, athanor, today)
      assert has_element?(again, named)
      assert has_element?(again, own_line, as_written)
    end

    test "draws none: no card, no change of Aqua's and no form, a waiting card and a group " <>
           "included, opened or as they move",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)

      [%{key: key}, %{id: group}, _inside] =
        aqua_cards!(here, today, [
          %{"title" => "Ship it?", "asks" => "one", "choices" => ["Yes", "No"]},
          %{"as" => "g", "title" => "Errands", "kind" => "group"},
          %{"title" => "Milk", "inside" => "g"}
        ])

      aqua_cards!(here, today, [%{"card" => key, "text" => "Before Friday"}])
      pane = open_pane(conn, athanor, today)
      html = render(pane)

      refute has_element?(pane, "[data-card]")
      refute html =~ "Ship it?"
      refute html =~ "Errands"
      refute html =~ "Aqua changed"
      refute has_element?(pane, ~s(button[phx-click="card_answer"]))

      # A card put while the pane is open, and its thread's cards moving,
      # draw nothing either.
      aqua_cards!(here, today, [%{"title" => "Call Ana?", "asks" => "words"}])

      {:ok, _} =
        Arca.Cards.send(Sanctum.Context.actor(here), today.id, %{
          frame: today.id,
          canvas: @canvas,
          acts: [
            %{"card" => group, "act" => "change", "set" => %{"title" => "Chores"}, "base" => 1}
          ],
          person_id: here.user_id,
          origin: :interactive,
          frame_credential:
            Arca.Test.Cards.frame!(Sanctum.Context.actor(here), today.id, here.user_id).id
        })

      html = render(pane)
      refute has_element?(pane, "[data-card]")
      refute html =~ "Call Ana?"
      refute html =~ "Chores"
      assert Process.alive?(pane.pid)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a person's act stored as their post reads as what they did",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)
      actor = Sanctum.Context.actor(here)

      [%{id: asks, key: asks_key}, %{id: note, key: note_key}, %{id: menu, key: menu_key}] =
        aqua_cards!(here, today, [
          %{"title" => "Ship it?", "asks" => "one", "choices" => ["Yes", "No"]},
          %{"title" => "Old note"},
          %{"title" => "Menu", "text" => "Pasta"}
        ])

      {:ok, %{cards: cards}} = Arca.Cards.read(actor, today.id)
      question = Enum.find_value(cards, &(&1.card.id == asks && &1.card.question))

      answered =
        Arca.Test.Cards.person_act!(
          actor,
          today,
          asks,
          %{
            "act" => "answer",
            "question" => question,
            "picked" => [1],
            "labels" => ["No"],
            "words" => "not yet"
          },
          %{"key" => asks_key, "title" => "Ship it?"},
          "Card #{asks_key} «Ship it?»: chose «No» and wrote «not yet»"
        )

      dismissed =
        Arca.Test.Cards.person_act!(
          actor,
          today,
          note,
          %{"act" => "dismiss"},
          %{"key" => note_key, "title" => "Old note"},
          "Card #{note_key} «Old note»: dismissed it"
        )

      changed =
        Arca.Test.Cards.person_act!(
          actor,
          today,
          menu,
          %{"act" => "change", "set" => %{"title" => "Dinner", "text" => ""}},
          %{"key" => menu_key, "title" => "Menu"},
          "Dinner"
        )

      pane = open_pane(conn, athanor, today)

      assert pane |> element(~s([id$="-m-#{answered.id}"])) |> render() =~
               "You chose «No»\nnot yet"

      assert has_element?(pane, ~s([id$="-m-#{dismissed.id}"]), "You dismissed «Old note»")
      shown = pane |> element(~s([id$="-m-#{changed.id}"])) |> render()
      assert shown =~ "You changed «Menu»\nTitle: Dinner\nText cleared"
      refute has_element?(pane, "[data-card]")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a canvas's message draws once, labelled with the canvas, from the acts of its " <>
           "payload, each field by itself and a long value cut with its whole size",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)
      long = String.duplicate("é", 600)
      params = %{"column" => "doing", "notes" => String.duplicate("n", 1100)}

      acts = [
        %{
          "card" => "msg_a",
          "key" => "C1",
          "title" => "Plan",
          "act" => "change",
          "set" => %{"text" => "line one\nline two", "params" => %{"column" => "done"}},
          "canvas" => @canvas
        },
        %{
          "card" => "msg_b",
          "key" => "C2",
          "title" => "Notes",
          "act" => "change",
          "set" => %{"text" => long, "params" => params},
          "canvas" => @canvas
        },
        %{
          "card" => "msg_c",
          "key" => "C3",
          "title" => "Board",
          "act" => "change",
          "set" => %{"params" => %{}},
          "canvas" => @canvas
        }
      ]

      {:ok, message} =
        Threads.append(Sanctum.Context.actor(here), today.id, %{
          author: Prima.Author.system(),
          sent_by: Prima.Author.system(),
          content: "From board: Card C1 «Plan»: changed it",
          payload: %{"card_send" => %{"acts" => acts}}
        })

      pane = open_pane(conn, athanor, today)
      drawn = ~s([id$="-msg-#{message.id}"])
      assert has_element?(pane, drawn, "From board")
      refute has_element?(pane, drawn, "Card C1 «Plan»: changed it")

      assert pane |> element(drawn <> ~s( [id$="-act-0-text"])) |> render() =~
               "line one\nline two"

      assert has_element?(pane, drawn <> ~s( [id$="-act-0-params"]), ~s("column": "done"))
      refute has_element?(pane, drawn <> ~s( [id$="-act-0-title"]))
      # One canvas: the heading alone names it.
      refute has_element?(pane, drawn <> ~s( [id$="-act-0-canvas"]))

      text = pane |> element(drawn <> ~s( [id$="-act-1-text"])) |> render()
      assert text =~ "cut, 1200 bytes in all"
      assert text =~ String.duplicate("é", 512)
      refute text =~ String.duplicate("é", 513)

      params_html = pane |> element(drawn <> ~s( [id$="-act-1-params"])) |> render()
      whole = byte_size(PrismWeb.DisplayHelpers.format_json(Jason.encode!(params)))
      assert params_html =~ "cut, #{whole} bytes in all"

      # The empty object clears a card's params, and reads so.
      assert pane |> element(drawn <> ~s( [id$="-act-2-params"])) |> render() =~ "cleared"
      assert [_one] = Regex.scan(~r/From board/, render(pane))
      Cyfr.Test.Sandbox.end_views()
    end

    # W13: an answer from a card reads as the person's, by the card's title
    # and never its key, its words as they wrote them with nothing before.
    test "an answer from a canvas card reads as the person's answer, by title, its words unindented",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)

      acts = [
        %{
          "card" => "msg_a",
          "key" => "C13",
          "title" => "Coffee or tea?",
          "act" => "answer",
          "labels" => ["Tea"],
          "words" => "with milk",
          "canvas" => @canvas
        },
        %{
          "card" => "msg_b",
          "key" => "C14",
          "title" => "Old note",
          "act" => "dismiss",
          "canvas" => @canvas
        }
      ]

      {:ok, message} =
        Threads.append(Sanctum.Context.actor(here), today.id, %{
          author: Prima.Author.system(),
          sent_by: Prima.Author.system(),
          content: "From board: Card C13 «Coffee or tea?»: answered",
          payload: %{"card_send" => %{"acts" => acts}}
        })

      pane = open_pane(conn, athanor, today)
      drawn = ~s([id$="-msg-#{message.id}"])
      assert has_element?(pane, drawn <> ~s( [id$="-act-0"]), "You answered «Coffee or tea?»")
      assert has_element?(pane, drawn <> ~s( [id$="-act-1"]), "You dismissed «Old note»")
      refute pane |> element(drawn) |> render() =~ ~r/\bC1[34]\b/

      answer = pane |> element(drawn <> ~s( [id$="-act-0"])) |> render()
      assert answer =~ ~r/whitespace-pre-wrap[^>]*>Chose «Tea»\nwith milk<\/p>/
      Cyfr.Test.Sandbox.end_views()
    end

    test "a canvas's message of two canvases names each entry's canvas",
         %{conn: conn, athanor: athanor, here: here} do
      {:ok, today} = Aqua.Day.current(here)

      acts = [
        %{
          "card" => "msg_a",
          "key" => "C1",
          "title" => "Plan",
          "act" => "dismiss",
          "canvas" => @canvas
        },
        %{
          "card" => "msg_b",
          "key" => "C2",
          "title" => "Run",
          "act" => "dismiss",
          "canvas" => "t:bob.tracker:2.0.0"
        }
      ]

      {:ok, message} =
        Threads.append(Sanctum.Context.actor(here), today.id, %{
          author: Prima.Author.system(),
          sent_by: Prima.Author.system(),
          content: "From two canvases",
          payload: %{"card_send" => %{"acts" => acts}}
        })

      pane = open_pane(conn, athanor, today)
      drawn = ~s([id$="-msg-#{message.id}"])
      assert has_element?(pane, drawn <> ~s( [id$="-act-0-canvas"]), "board")
      assert has_element?(pane, drawn <> ~s( [id$="-act-1-canvas"]), "tracker")
      Cyfr.Test.Sandbox.end_views()
    end
  end
end
