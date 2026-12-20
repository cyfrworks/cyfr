# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SharedThreadLiveTest do
  # A shared thread's pane, as the panel's chat tab opens it: what its
  # people said, the composer, and the header's controls, each through the
  # gate's `shared_thread` tool under the person's own seat, its asks on
  # the panel's layer; and the panel moving on once the thread is no longer
  # the person's.
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Cyfr.Bus.SharedThreadChanged
  alias Sanctum.SharedThreads
  alias Sanctum.Test.RegistryStub

  setup do
    base =
      Path.join(System.tmp_dir!(), "shared_thread_live_#{System.unique_integer([:positive])}")

    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})
    on_exit(fn -> File.rm_rf(base) end)

    alice = test_user()
    bob = test_user()

    {:ok, thread} =
      SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {:ok, :added} =
      SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, thread.id,
        user_id: bob.user_id
      )

    {:ok, alice: alice, bob: bob, thread: thread}
  end

  # The thread's pane, mounted on its own.
  defp open!(conn, user, thread_id) do
    conn = log_in_user(conn, user)

    {:ok, pane, _html} =
      live_isolated(conn, PrismWeb.SharedThreadLive,
        session: view_session(%{"thread_id" => thread_id})
      )

    pane
  end

  # The thread's row of the strip, and the chat its press mounts in the
  # panel.
  defp row(thread_id), do: "#aqua-strip-thread-#{thread_id}"
  defp chat_id(thread_id), do: "chat-thread-" <> thread_id

  # The person's desktop, the strip at its chats and the thread pressed:
  # answers the panel, whose layer the chat asks on, and the chat.
  defp panel!(conn, user, thread_id) do
    {desktop, _html} = mount_desktop(log_in_user(conn, user))
    panel = child!(desktop, "aqua-panel")
    panel |> element("#aqua-strip-chats") |> render_click()
    panel |> element(row(thread_id) <> " button") |> render_click()
    {panel, child!(panel, chat_id(thread_id))}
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

  # What a person is told of their threads, heard by the test as the
  # panel and the pane hear it.
  defp listen!(user),
    do:
      :ok =
        Cyfr.Bus.subscribe_global(
          Arca.Test.SuiteBoot.instance(),
          Cyfr.Bus.shared_threads(user.user_id)
        )

  test "a copy of Aqua's line pasted into the thread is drawn as shared from Aqua by its poster, as Aqua's pane draws it; a post of their own is theirs alone",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()

    # As `Aqua.Aloud` posts a copy of the assistant's line.
    {:ok, copy} =
      SharedThreads.post(instance, alice.user_id, thread.id, "Ship on Friday.", [], %{
        "aloud_from" => %{"thread_id" => "thr_source", "message_id" => "msg_source"},
        "shared_agent" => true
      })

    {:ok, own} = SharedThreads.post(instance, alice.user_id, thread.id, "And bring the deck.")

    alice_name = Sanctum.Tenancy.Users.public_name(instance, alice.user_id)
    bob_pane = open!(build_conn(), bob, thread.id)
    alice_pane = open!(conn, alice, thread.id)

    writer = fn pane, msg ->
      pane |> element(~s(#shared-m-#{msg.id} [data-test="line-author"])) |> render()
    end

    assert writer.(bob_pane, copy) =~ "shared from Aqua by #{alice_name}"
    assert writer.(alice_pane, copy) =~ "shared from Aqua by You"
    refute writer.(bob_pane, own) =~ "shared from Aqua"
    assert writer.(bob_pane, own) =~ alice_name

    # The reader's own words stand in the bubble a thread gives them; another
    # person's, and their own assistant's, are the page's text.
    bubble = &"#shared-m-#{&1.id} .items-end > p.rounded-2xl.bg-surface-overlay"
    assert has_element?(alice_pane, bubble.(own), "And bring the deck.")

    for {pane, msg} <- [{alice_pane, copy}, {bob_pane, own}, {bob_pane, copy}],
        do: refute(has_element?(pane, bubble.(msg)))

    Cyfr.Test.Sandbox.end_views()
  end

  test "the pane shows what was said, by whom, with its files, and a post reaches another person's open pane",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    # Bob is named by his recorded name before either pane reads it.
    record_namespace!(bob)

    {:ok, said} =
      SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        thread.id,
        "hello from bob",
        [
          %{filename: "a.txt", media_type: "text/plain", bytes: "abc"}
        ]
      )

    alice_pane = open!(conn, alice, thread.id)
    bob_pane = open!(build_conn(), bob, thread.id)

    html = render(alice_pane)
    assert html =~ "hello from bob"
    assert html =~ Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), bob.user_id)

    assert has_element?(
             alice_pane,
             ~s(a[href="/shared/#{thread.id}/attachments/#{said.id}/0-a.txt"]),
             "a.txt"
           )

    # Its time is an instant the pane's LocalTimes hook shows in the
    # reader's own zone, as every time is.
    {:ok, [%{inserted_at: at}]} =
      SharedThreads.messages(Arca.Test.SuiteBoot.instance(), alice.user_id, thread.id)

    assert has_element?(alice_pane, ~s(#shared-thread[phx-hook="LocalTimes"]))

    assert has_element?(
             alice_pane,
             ~s(#shared-m-#{said.id} time[data-local][datetime="#{DateTime.to_iso8601(at)}"])
           )

    # While a post is on its way, Send turns its spinner.
    assert has_element?(alice_pane, ~s(#shared-composer .btn[type="submit"] > .btn-spinner))

    listen!(bob)
    bob_id = bob.user_id
    thread_id = thread.id
    html = alice_pane |> form("#shared-composer", %{"content" => "hi bob"}) |> render_submit()
    assert html =~ "hi bob"

    assert_receive %SharedThreadChanged{kind: :posted, user_id: ^bob_id, thread_id: ^thread_id},
                   5_000

    wait_until(fn -> render(bob_pane) =~ "hi bob" end, 5_000, "the post in bob's pane")

    {:ok, messages} =
      SharedThreads.messages(Arca.Test.SuiteBoot.instance(), bob.user_id, thread.id)

    assert %{author: author, content: "hi bob"} = List.last(messages)
    assert author == alice.user_id

    Cyfr.Test.Sandbox.end_views()
  end

  test "files attached in the composer are posted with the words, as bytes in the thread",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    pane = open!(conn, alice, thread.id)

    pane
    |> file_input("#shared-composer", :files, [
      %{name: "notes.txt", content: "file bytes", type: "text/plain"}
    ])
    |> render_upload("notes.txt")

    pane |> form("#shared-composer", %{"content" => "see attached"}) |> render_submit()

    {:ok, [message]} =
      SharedThreads.messages(Arca.Test.SuiteBoot.instance(), bob.user_id, thread.id)

    assert message.content == "see attached"
    assert [%{"filename" => "notes.txt", "stored_name" => stored}] = message.attachments

    assert {:ok, %{bytes: "file bytes"}} =
             SharedThreads.attachment(
               Arca.Test.SuiteBoot.instance(),
               bob.user_id,
               thread.id,
               message.id,
               stored
             )

    assert has_element?(pane, "a", "notes.txt")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a file the composer refuses says why beside it", %{
    conn: conn,
    alice: alice,
    thread: thread
  } do
    pane = open!(conn, alice, thread.id)

    files = [
      %{
        name: "big.bin",
        content: :binary.copy("x", Sanctum.SharedThreads.limits().max_file_bytes + 1),
        type: "application/octet-stream"
      }
    ]

    pane |> file_input("#shared-composer", :files, files) |> preflight_upload()

    assert has_element?(pane, ~s([data-test="upload-refusal"]), "too large, remove it")

    Cyfr.Test.Sandbox.end_views()
  end

  test "more files than a post takes are said in the composer", %{
    conn: conn,
    alice: alice,
    thread: thread
  } do
    pane = open!(conn, alice, thread.id)
    files = for n <- 0..10, do: %{name: "f#{n}.txt", content: "x", type: "text/plain"}

    pane |> file_input("#shared-composer", :files, files) |> preflight_upload()

    assert has_element?(pane, ~s([data-test="upload-refusal"]), "too many files, remove some")

    Cyfr.Test.Sandbox.end_views()
  end

  # A name is asked of the registry, which holds it here until the test
  # releases it, past the browser's 30 s wait on the event (stood in for
  # by one second), then answers that no one holds it: the chat's
  # invitation for the name is made, whose own question about the name
  # the registry answers at once.
  test "adding someone by a name the registry holds answers at once, says so, adds once, and " <>
         "shows the link for a name nobody has",
       %{conn: conn, alice: alice, thread: thread} do
    test = self()
    first = start_supervised!({Agent, fn -> true end})

    RegistryStub.start!(fn %{method: "GET", path: "/v1/handles/" <> _} ->
      if Agent.get_and_update(first, &{&1, false}) do
        send(test, {:held, self()})

        receive do
          :release -> :ok
        end
      end

      RegistryStub.refusal(:handle_not_found)
    end)

    pane = open!(conn, alice, thread.id)

    add = fn ->
      task =
        Task.async(fn ->
          # The add itself, once its ask is answered (mounted alone, the
          # pane has no panel to ask on).
          render_click(pane, "add_confirmed", %{"person" => "@slow-name"})
        end)

      case Task.yield(task, 1_000) do
        {:ok, html} -> html
        nil -> :unanswered
      end
    end

    html = add.()
    assert_receive {:held, held}, 5_000

    try do
      assert is_binary(html), "the pane did not answer while the registry held the name"
      assert html =~ "Adding…"
      assert is_binary(add.())
      # sleep-ok: two seconds held, past the browser's wait twice, in which the pane must not
      # leave "Adding…"
      Process.sleep(2_000)
      assert render(pane) =~ "Adding…"
    after
      send(held, :release)
    end

    html = render_async(pane, 5_000)
    refute html =~ "Adding…"

    # Drawn in the pane itself: the chat around it draws no flash of its own.
    assert has_element?(
             pane,
             "#shared-flash-info",
             "@slow-name is not on this CYFR yet: send them this link."
           )

    assert has_element?(pane, ~s(#shared-invite-link [data-test="invitation-unheld"]))
    refute_receive {:held, _second}, 500

    Cyfr.Test.Sandbox.end_views()
  end

  # The add runs to its end past its pane, as work of the CYFR's opening:
  # while the CYFR closes it runs nothing, and the pane says why.
  test "adding someone while the CYFR closes asks nothing and says the CYFR is resting",
       %{conn: conn, alice: alice, thread: thread} do
    test = self()

    RegistryStub.start!(fn %{method: "GET", path: "/v1/handles/" <> _} ->
      send(test, :asked)
      RegistryStub.refusal(:handle_not_found)
    end)

    pane = open!(conn, alice, thread.id)
    instance = Arca.Test.SuiteBoot.instance()

    # The gate is the suite's opening's: it admits again after the test.
    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, _out} = Cyfr.Instances.Gate.begin_close(instance)

    render_click(pane, "add_confirmed", %{"person" => "@resting-name"})
    render_async(pane, 5_000)

    assert has_element?(
             pane,
             "#shared-flash-error",
             "This CYFR is resting. Try again in a moment."
           )

    refute_received :asked
    Cyfr.Test.Sandbox.end_views()
  end

  # A name that depends on others is read again when any of them
  # changes: another thread renamed to this one's title, and the pane's
  # title and composer tell it apart as the panel's list does.
  test "another thread renamed to this one's title: the pane's title and composer read its name again",
       %{conn: conn, alice: alice, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, other} = SharedThreads.create(instance, alice.user_id, "Other")
    {_panel, pane} = panel!(conn, alice, thread.id)
    assert has_element?(pane, "#shared-title", thread.title)

    {:ok, _} = SharedThreads.rename(instance, alice.user_id, other.id, thread.title)
    {:ok, %{name: name}} = SharedThreads.get(instance, alice.user_id, thread.id)
    refute name == thread.title

    wait_until(
      fn -> has_element?(pane, "#shared-title", name) end,
      5_000,
      "the pane's title read again"
    )

    assert has_element?(pane, ~s(#shared-input[aria-label="Write to #{name}"]))
  end

  test "the header lists the people, and any of them adds by name, removes, renames and makes an invitation link",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    carol = test_user()

    %{account: %{identifier: carol_identifier}, dir: dir} =
      Sanctum.Test.DirectoryServer.member!(carol.user_id)

    record_namespace!(carol)
    RegistryStub.handles!(%{carol.namespace => carol_identifier}, dir.url)

    {panel, pane} = panel!(conn, alice, thread.id)
    bob_name = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), bob.user_id)

    assert has_element?(pane, "#shared-people", bob_name)

    # An add asks first, saying what it gives: the tinctures shared with
    # this chat are the added person's to open, and they may remove anyone.
    pane |> form("#shared-add", %{"person" => "@#{carol.namespace}"}) |> render_submit()
    render(panel)

    assert ask_card(panel, "system-layer-panel") == %{
             title: "Add @#{carol.namespace} to this chat?",
             sentence:
               "Someone you add reads the whole chat, its earlier messages too, and can open " <>
                 "the tinctures shared with it. Everyone in a chat is equal: each may add and " <>
                 "remove people, the one who made it too.",
             label: "Add to chat"
           }

    assert seated(alice, thread) == Enum.sort([alice.user_id, bob.user_id])
    answer_ask(panel, "system-layer-panel")
    render_async(pane, 5_000)
    assert seated(alice, thread) == Enum.sort([alice.user_id, bob.user_id, carol.user_id])

    pane
    |> element(
      ~s(#shared-people button[phx-click=ask_remove][phx-value-user-id="#{bob.user_id}"])
    )
    |> render_click()

    # The chat's ask reaches the panel's layer a round trip after the press.
    render(panel)

    # The owner's words (`shared_thread.remove`'s), naming the person.
    assert ask_card(panel, "system-layer-panel") == %{
             title: "Remove the seat of #{bob_name}?",
             sentence:
               "They no longer read this thread or post in it, and the windows of it they " <>
                 "have open close; what they said stays.",
             label: "Remove from thread"
           }

    assert seated(alice, thread) == Enum.sort([alice.user_id, bob.user_id, carol.user_id])
    answer_ask(panel, "system-layer-panel")
    render(pane)

    assert seated(alice, thread) == Enum.sort([alice.user_id, carol.user_id])
    assert has_element?(pane, "#shared-flash-info", "#{bob_name} was removed.")

    pane |> element("#shared-leave") |> render_click()
    render(panel)

    assert ask_card(panel, "system-layer-panel") == %{
             title: "Leave this thread?",
             sentence: "Your messages stay in it for the people who remain.",
             label: "Leave thread"
           }

    # Its Cancel closes it, and alice stays.
    panel |> element("#system-layer-panel [data-test=prompt-dismiss]") |> render_click()
    assert ask_card(panel, "system-layer-panel") == nil
    assert seated(alice, thread) == Enum.sort([alice.user_id, carol.user_id])

    pane |> element("#shared-rename") |> render_click()
    pane |> form("#shared-rename-form", %{"title" => "Renamed"}) |> render_submit()
    assert has_element?(pane, "#shared-title", "Renamed")

    assert {:ok, %{title: "Renamed"}} =
             SharedThreads.get(Arca.Test.SuiteBoot.instance(), carol.user_id, thread.id)

    wait_until(
      fn -> has_element?(panel, row(thread.id), "Renamed") end,
      5_000,
      "the renamed thread in the panel's list"
    )

    pane |> element("#shared-invite") |> render_click()
    pane |> form("#shared-invite-form", %{"name" => "uj-wren"}) |> render_submit()
    assert render(pane) =~ "/invite#"
    # A link for a browser says nothing of the CYFR app's Connect.
    refute has_element?(pane, "#shared-invite-link", "Connect")

    # A test CYFR's address is this computer's loopback: the link says so.
    assert has_element?(
             pane,
             ~s(#shared-invite-link [data-test="invitation-local"]),
             "opens only on the computer that runs CYFR"
           )

    {:ok, %{invitations: invitations}} =
      PrismWeb.Ops.call_tool(alice_ctx(alice), "invitation.list", %{})

    assert Enum.any?(invitations, &(&1[:thread_id] == thread.id and &1[:name] == "uj-wren"))

    Cyfr.Test.Sandbox.end_views()
  end

  # A link made into the chat: it says what its newcomer reads, in the
  # add's own sentence; it is put away at a press; the chat's header holds
  # it within half the chat, so the lines and the box to write in stay in
  # reach; and it goes once its invitation is cancelled or used.
  test "a link made into the chat says what its newcomer reads, is put away by Close, keeps " <>
         "the box to write in, and goes as its invitation does",
       %{conn: conn, alice: alice, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    pane = open!(conn, alice, thread.id)

    make = fn ->
      render_click(pane, "toggle_invite", %{})
      pane |> form("#shared-invite-form", %{"name" => ""}) |> render_submit()
      assert has_element?(pane, "#shared-invite-link")

      {:ok, %{invitations: [%{id: id} | _]}} =
        PrismWeb.Ops.call_tool(alice_ctx(alice), "invitation.list", %{})

      id
    end

    _first = make.()

    assert pane |> element(~s(#shared-invite-link [data-test="invitation-reads"])) |> render() =~
             "Someone you add reads the whole chat, its earlier messages too"

    header = pane |> element("#shared-header") |> render()
    assert header =~ "max-h-[50%]" and header =~ "overflow-y-auto"
    assert has_element?(pane, "#shared-composer")

    pane |> element(~s(#shared-invite-link [data-test="invitation-close"])) |> render_click()
    refute has_element?(pane, "#shared-invite-link")

    # Cancelled elsewhere: the box goes.
    cancelled = make.()
    {:ok, _} = Sanctum.Invitations.revoke(alice_ctx(alice), cancelled)

    wait_until(
      fn -> not has_element?(pane, "#shared-invite-link") end,
      2_000,
      "the box of the link cancelled"
    )

    # Used by somebody here: the box goes.
    used = make.()
    carol = test_user()
    Sanctum.Test.People.admit!(carol.user_id)
    %{code_hash: hash} = Arca.Repo.get!(Arca.Schemas.Invitation, used)
    {:ok, _} = Sanctum.Invitations.redeem_for(instance, hash, carol.user_id)

    wait_until(
      fn -> not has_element?(pane, "#shared-invite-link") end,
      2_000,
      "the box of the link used"
    )
  end

  # A name typed for someone the registry knows and this CYFR does not:
  # the chat makes its invitation for that name and shows the link to send,
  # and seats nobody until the link is used.
  test "adding someone who is not on this CYFR shows the chat's link for that name, and " <>
         "seats no one yet",
       %{conn: conn, alice: alice, thread: thread} do
    stranger = test_user()

    %{dir: dir} = Sanctum.Test.DirectoryServer.member!(stranger.user_id)
    %{identifier: elsewhere} = Sanctum.Test.DirectoryServer.account!(dir.dir, dir.url)
    name = "wren-#{System.unique_integer([:positive])}"
    RegistryStub.handles!(%{name => elsewhere}, dir.url)

    {panel, pane} = panel!(conn, alice, thread.id)
    pane |> form("#shared-add", %{"person" => "@" <> name}) |> render_submit()
    render(panel)
    answer_ask(panel, "system-layer-panel")
    render_async(pane, 5_000)

    assert has_element?(
             pane,
             "#shared-flash-info",
             "@#{name} is not on this CYFR yet: send them this link."
           )

    assert has_element?(
             pane,
             ~s(#shared-invite-link [data-test="invitation-for"]),
             "Send this to @#{name}"
           )

    refute has_element?(pane, "#shared-people", name)
    refute has_element?(pane, "#shared-people", elsewhere)

    {:ok, %{invitations: invitations}} =
      PrismWeb.Ops.call_tool(alice_ctx(alice), "invitation.list", %{})

    assert [%{state: "pending"}] =
             Enum.filter(invitations, &(&1[:thread_id] == thread.id and &1[:name] == name))

    Cyfr.Test.Sandbox.end_views()
  end

  test "files are attached from the keyboard: the composer's file field can take the focus and is named",
       %{conn: conn, alice: alice, thread: thread} do
    pane = open!(conn, alice, thread.id)

    assert has_element?(
             pane,
             ~s(#shared-composer label input[type="file"][aria-label="Attach files"].sr-only)
           )

    refute has_element?(pane, ~s(#shared-composer input[type="file"].hidden))
    Cyfr.Test.Sandbox.end_views()
  end

  # One name, one place: the pane's title and its composer read the
  # thread's one name, so two chats of one title read apart there as in
  # the list.
  test "the pane's title and composer read the thread's one name, two chats of one title apart",
       %{conn: conn, alice: alice, bob: bob} do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, one} = SharedThreads.create(instance, alice.user_id, "Studio")
    {:ok, :added} = SharedThreads.add(instance, alice.user_id, one.id, user_id: bob.user_id)
    {:ok, _two} = SharedThreads.create(instance, alice.user_id, "Studio")
    {:ok, %{name: name}} = SharedThreads.get(instance, alice.user_id, one.id)
    assert name =~ "Studio, with "

    {_panel, pane} = panel!(conn, alice, one.id)
    assert has_element?(pane, "#shared-title", name)
    assert has_element?(pane, ~s(#shared-input[aria-label="Write to #{name}"]))

    Cyfr.Test.Sandbox.end_views()
  end

  test "a pair offers Archive and no Leave, and archiving it leaves it to the other",
       %{conn: conn, alice: alice, bob: bob} do
    instance = Arca.Test.SuiteBoot.instance()
    for person <- [alice.user_id, bob.user_id], do: Sanctum.Test.People.admit!(person, instance)
    {:ok, pair} = SharedThreads.pair(instance, alice.user_id, bob.user_id)
    {panel, pane} = panel!(conn, alice, pair.id)

    assert has_element?(
             pane,
             "#shared-title",
             Sanctum.Tenancy.Users.public_name(instance, bob.user_id)
           )

    for control <- ~w(#shared-rename #shared-invite #shared-leave #shared-add),
        do: refute(has_element?(pane, control), "a pair shows #{control}")

    # What a pair is reads without a hover, where it is opened.
    assert has_element?(pane, "#shared-pair-note", PrismWeb.SharedThreadLive.dm_note())
    # A keyboard reaches it: the box it sits over names it as its description.
    assert has_element?(pane, ~s(#shared-input[aria-describedby="shared-pair-note"]))

    refute has_element?(pane, "#shared-people button")

    listen!(alice)
    alice_id = alice.user_id
    pair_id = pair.id
    pane |> element("#shared-archive") |> render_click()
    render(panel)
    assert %{title: "Archive this thread for you?"} = ask_card(panel, "system-layer-panel")
    answer_ask(panel, "system-layer-panel")

    assert_receive %SharedThreadChanged{kind: :changed, user_id: ^alice_id, thread_id: ^pair_id},
                   5_000

    wait_until(
      fn -> not has_element?(panel, row(pair.id)) end,
      5_000,
      "the pair leaving alice's list"
    )

    assert {:ok, %{status: "active", archived_by_you: true}} =
             SharedThreads.get(instance, alice.user_id, pair.id)

    assert {:ok, %{status: "active", archived_by_you: false}} =
             SharedThreads.get(instance, bob.user_id, pair.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "a pair names its other person one way in its title, its people and their lines, never by their email",
       %{conn: conn, alice: alice, bob: bob} do
    instance = Arca.Test.SuiteBoot.instance()
    record_namespace!(bob)
    for person <- [alice.user_id, bob.user_id], do: Sanctum.Test.People.admit!(person, instance)
    {:ok, pair} = SharedThreads.pair(instance, alice.user_id, bob.user_id)
    {:ok, _said} = SharedThreads.post(instance, bob.user_id, pair.id, "hello")
    {_panel, pane} = panel!(conn, alice, pair.id)

    name = "@" <> bob.namespace
    assert has_element?(pane, "#shared-title", name)
    assert has_element?(pane, "#shared-people", name)
    assert has_element?(pane, "#shared-messages", name)
    refute render(pane) =~ bob.email

    Cyfr.Test.Sandbox.end_views()
  end

  test "Leave says what it takes as the owner reads it: the last person is told it closes " <>
         "the thread, a leave told otherwise is refused, and the leave says what it did",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    {panel, pane} = panel!(conn, alice, thread.id)

    pane |> element("#shared-leave") |> render_click()
    render(panel)

    assert %{sentence: "Your messages stay in it for the people who remain."} =
             ask_card(panel, "system-layer-panel")

    # Bob leaves while alice's card, drawn for a thread that goes on, is open.
    {:ok, %{ended: false}} = SharedThreads.leave(instance, bob.user_id, thread.id, false)
    answer_ask(panel, "system-layer-panel")
    render(pane)

    assert :sys.get_state(pane.pid).socket.assigns.flash["error"] =~
             "You are the last person in this thread now, so leaving closes it."

    assert {:ok, %{status: "active"}} = SharedThreads.get(instance, alice.user_id, thread.id)

    pane |> element("#shared-leave") |> render_click()
    render(panel)

    assert %{
             sentence:
               "You are the last person in it: leaving closes it. Your messages stay in it."
           } = ask_card(panel, "system-layer-panel")

    answer_ask(panel, "system-layer-panel")
    render(pane)

    assert {:error, _} = SharedThreads.get(instance, alice.user_id, thread.id)
    assert status_of(thread.id) == "archived"

    # The leave's own sentence is what the person reads, in the panel that
    # held the chat, never the line a lost seat reads: it names the chat
    # left, and it is no error.
    html = render(panel)

    assert has_element?(
             panel,
             ~s(#aqua-panel-notice[role="status"]),
             "You left Plans #{alice.namespace}, and it closed."
           )

    refute has_element?(panel, ~s(#aqua-panel-notice[role="alert"]))
    refute has_element?(panel, ~s(#aqua-panel-notice[class*="red"]))
    refute html =~ "You are no longer in that thread."

    Cyfr.Test.Sandbox.end_views()
  end

  test "archiving a thread is for you alone: it leaves your list, goes on for the others, " <>
         "and Bring back returns it",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    {alice_panel, alice_pane} = panel!(conn, alice, thread.id)
    {bob_panel, bob_pane} = panel!(build_conn(), bob, thread.id)
    listen!(alice)
    listen!(bob)
    alice_id = alice.user_id
    bob_id = bob.user_id
    thread_id = thread.id

    alice_pane |> element("#shared-archive") |> render_click()
    render(alice_panel)

    assert ask_card(alice_panel, "system-layer-panel") == %{
             title: "Archive this thread for you?",
             sentence:
               "It leaves your list and goes on for the others, who are not told. " <>
                 "Bring it back from Archived chats, where it is marked Archived.",
             label: "Archive thread"
           }

    answer_ask(alice_panel, "system-layer-panel")

    # The yes runs once the card has closed; alice's own list hears it, and
    # no one else.
    assert_receive %SharedThreadChanged{
                     kind: :changed,
                     user_id: ^alice_id,
                     thread_id: ^thread_id
                   },
                   5_000

    refute_receive %SharedThreadChanged{user_id: ^bob_id, thread_id: ^thread_id}, 200

    wait_until(
      fn -> not has_element?(alice_panel, row(thread.id)) end,
      5_000,
      "the thread leaving alice's list"
    )

    wait_until(
      fn -> has_element?(alice_pane, "#shared-unarchive", "Bring back") end,
      5_000,
      "Bring back in place of Archive"
    )

    refute has_element?(alice_pane, "#shared-archive")

    # It goes on for bob, whose screen still posts and still lists it.
    assert {:ok, %{status: "active", archived_by_you: false}} =
             SharedThreads.get(instance, bob.user_id, thread.id)

    html = bob_pane |> form("#shared-composer", %{"content" => "still here"}) |> render_submit()
    assert html =~ "still here"
    assert has_element?(bob_panel, row(thread.id))
    refute render(bob_panel) =~ "That thread has been archived."

    alice_pane |> element("#shared-unarchive") |> render_click()

    wait_until(
      fn -> has_element?(alice_panel, row(thread.id)) end,
      5_000,
      "the thread back in alice's list"
    )

    assert has_element?(alice_pane, "#shared-archive")

    assert {:ok, %{archived_by_you: false}} =
             SharedThreads.get(instance, alice.user_id, thread.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "one switch, Tell my Aqua when a card or the canvas changes, sets the person's own, off at first",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    bob_id = bob.user_id
    alice_id = alice.user_id
    pane = open!(conn, bob, thread.id)

    assert has_element?(
             pane,
             ~s(#shared-tell-aqua[role="switch"][aria-checked="false"]),
             "Tell my Aqua when a card or the canvas changes"
           )

    state = ~s(#shared-tell-aqua [data-test="tell-aqua-state"])
    assert has_element?(pane, state, "Off")

    assert length(Regex.scan(~r/role="switch"/, render(pane))) == 1
    refute render(pane) =~ "Other people's"

    # Its words say what it does; its described-by text, drawn in no
    # height, that what reaches Aqua is CYFR's note, not someone's words.
    assert has_element?(
             pane,
             ~s(#shared-tell-aqua[aria-describedby="shared-tell-aqua-note"])
           )

    assert has_element?(
             pane,
             "#shared-tell-aqua-note.sr-only",
             "Aqua gets CYFR's note that it changed, never anyone's words."
           )

    pane |> element("#shared-tell-aqua") |> render_click()
    assert has_element?(pane, ~s(#shared-tell-aqua[aria-checked="true"]))
    assert has_element?(pane, state, "On")

    # Turning it on says what it costs, for everyone to read.
    cost =
      "Changes here now wake your Aqua; moving a card does not. Each time is a turn on your model."

    assert has_element?(pane, "#shared-flash-info", cost)

    {:ok, people} = SharedThreads.people(instance, bob_id, thread.id)
    assert [%{tell_aqua: true}] = for(%{user_id: ^bob_id} = p <- people, do: p)

    # Another member's stays as it was.
    {:ok, people} = SharedThreads.people(instance, alice_id, thread.id)
    assert [%{tell_aqua: false}] = for(%{user_id: ^alice_id} = p <- people, do: p)

    pane |> element("#shared-tell-aqua") |> render_click()
    assert has_element?(pane, ~s(#shared-tell-aqua[aria-checked="false"]))
    refute has_element?(pane, "#shared-flash-info")

    Cyfr.Test.Sandbox.end_views()
  end

  test "the switch turned on one of a person's screens reads the same on their others at once, " <>
         "and no one else is told",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    here = open!(conn, bob, thread.id)
    there = open!(build_conn(), bob, thread.id)
    listen!(alice)
    alice_id = alice.user_id

    for {screen, other, on, word} <- [{here, there, "true", "On"}, {there, here, "false", "Off"}] do
      screen |> element("#shared-tell-aqua") |> render_click()
      switch = ~s(#shared-tell-aqua[aria-checked="#{on}"])
      wait_until(fn -> has_element?(other, switch, word) end, 5_000, "the other screen's switch")
    end

    refute_receive %SharedThreadChanged{user_id: ^alice_id}, 200
    Cyfr.Test.Sandbox.end_views()
  end

  # The chat's people and every control stand in its menu, which the panel's
  # head opens, so nothing of the chat stands over its messages. What an act
  # answers stays outside it.
  test "its people and controls are a menu, shut until it is asked for, whose acts close it, " <>
         "and the switch's words are never cut",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    pane = open!(conn, alice, thread.id)
    folded = "#shared-more.aqua-panel-menu[hidden]"
    refute has_element?(pane, "#shared-header")

    for control <- ~w(#shared-title #shared-rename #shared-invite #shared-archive #shared-leave
                      #shared-tell-aqua #shared-people #shared-add) do
      assert has_element?(pane, folded <> " > div " <> control), control
    end

    # Each that ends what the person came to the menu for; Rename and
    # Invitation link open their forms in it.
    for act <- ~w(#shared-archive #shared-leave #shared-tell-aqua) ++ ["#shared-people button"],
        do: assert(has_element?(pane, act <> "[data-menu-act]"), act)

    for form <- ~w(#shared-rename #shared-invite),
        do: refute(has_element?(pane, form <> "[data-menu-act]"), form)

    refute has_element?(pane, "#shared-tell-aqua.truncate")
    refute has_element?(pane, "#shared-tell-aqua.whitespace-nowrap")

    # Each Remove names whom it removes, for one who hears it alone.
    name = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), bob.user_id)
    assert has_element?(pane, ~s(#shared-people button[aria-label="Remove #{name}"]), "Remove")

    render_click(pane, "tell_aqua", %{})
    assert has_element?(pane, "#shared-flash-info")
    refute has_element?(pane, "#shared-more #shared-flash-info")

    Cyfr.Test.Sandbox.end_views()
  end

  # The box to write in is the one a thread with Aqua has: its line holds
  # attach, the words and Send, and nothing that takes the words' width.
  test "a chat's box has the line of the box of a thread with Aqua, Insert standing over it",
       %{conn: conn, alice: alice, thread: thread} do
    {panel, chat} = panel!(conn, alice, thread.id)
    aqua = child!(panel, "aqua-panel-pane")

    line = fn view, box ->
      page = view |> render() |> LazyHTML.from_fragment()
      row = "div:has(> #{box})"

      {page |> LazyHTML.query(row) |> attribute("class"),
       page |> LazyHTML.query(row <> " > *") |> LazyHTML.tag()}
    end

    assert {_class, ["label", "textarea", "button"]} =
             aquas = line.(aqua, "#aqua-panel-pane-textarea")

    assert {_class, ["label", "textarea", "button"]} = chats = line.(chat, "#shared-input")
    words = fn {class, _children} -> class |> String.split() |> Enum.sort() end
    assert words.(chats) -- words.(aquas) == ["shrink-0"]
    assert words.(aquas) -- words.(chats) == []

    assert has_element?(chat, "#shared-composer #shared-insert")
    Cyfr.Test.Sandbox.end_views()
  end

  test "nothing runs in a shared thread: no agent, approval, grant or follow among its controls",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    {:ok, _} = SharedThreads.post(Arca.Test.SuiteBoot.instance(), bob.user_id, thread.id, "hello")

    pane = open!(conn, alice, thread.id)
    pane |> element("#shared-rename") |> render_click()
    html = render(pane)

    events =
      ~r/phx-(?:click|submit|change)="([^"]+)"/
      |> Regex.scan(html, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()

    allowed =
      MapSet.new(~w(toggle_rename toggle_invite invite_link ask_archive unarchive ask_leave
                    ask_remove cancel_upload post validate update_input add
                    rename tell_aqua toggle_insert))

    assert MapSet.subset?(events, allowed),
           "unexpected controls: #{inspect(MapSet.difference(events, allowed) |> MapSet.to_list())}"

    # What the page says, not the names of its styles.
    said = String.replace(html, ~r/ class="[^"]*"/, "")
    refute said =~ ~r/approv|@aqua|follow/i
    refute said =~ ~r/\b(workspace|group|room)s?\b/i

    Cyfr.Test.Sandbox.end_views()
  end

  test "the box is labelled with its words, Write to the thread, and a chat with no host asks nothing",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    pane = open!(conn, alice, thread.id)
    words = "Write to " <> thread.title
    # Its placeholder is one word, whole in the box beside the docked panel
    # at 1024 as at a phone's width: the chat's name stands in its header
    # and in the box's label.
    assert has_element?(
             pane,
             ~s(#shared-input[aria-label="#{words}"][placeholder="Message"])
           )

    # Its keys are said on the send control.
    hint = "Send (Enter). Shift+Enter makes a new line."

    assert has_element?(
             pane,
             ~s(#shared-composer button[type="submit"][title="#{hint}"][aria-label="#{hint}"])
           )

    # The composer's hook, as Aqua's box has it: Enter sends, Shift+Enter
    # breaks the line, and the draft is kept as this person's, for this
    # thread.
    assert has_element?(
             pane,
             ~s(#shared-composer[phx-submit="post"] #shared-input[phx-hook="AquaChat"][data-author="#{alice.user_id}"][data-thread="#{thread.id}"])
           )

    # Mounted on its own there is no panel to ask on: a press asks nothing
    # and changes nothing.
    pane |> element("#shared-archive") |> render_click()
    refute has_element?(pane, "[data-kind=ask]")

    pane
    |> element(
      ~s(#shared-people button[phx-click=ask_remove][phx-value-user-id="#{bob.user_id}"])
    )
    |> render_click()

    refute has_element?(pane, "[data-kind=ask]")

    assert {:ok, %{status: "active"}} =
             SharedThreads.get(Arca.Test.SuiteBoot.instance(), bob.user_id, thread.id)

    Cyfr.Test.Sandbox.end_views()
  end

  # The refusal of a post too long says how long it was and the way that
  # works, a file.
  test "a post over 32 KiB is refused with its size and the way to send it",
       %{conn: conn, alice: alice, thread: thread} do
    pane = open!(conn, alice, thread.id)
    long = String.duplicate("a", 32 * 1024 + 1)

    kept = %{name: "keep.txt", content: "for later", type: "text/plain"}
    pane |> file_input("#shared-composer", :files, [kept]) |> render_upload("keep.txt")

    pane |> form("#shared-composer", %{"content" => long}) |> render_submit()

    assert has_element?(
             pane,
             "#shared-flash-error",
             "This message is 33 KiB, and a message's words are at most 32 KiB. " <>
               "Send the text as a file instead."
           )

    # The file stays with the words, and goes with a post that is taken.
    assert has_element?(pane, "#shared-composer-above", "keep.txt")
    pane |> form("#shared-composer", %{"content" => "shorter"}) |> render_submit()
    refute has_element?(pane, "#shared-composer-above", "keep.txt")
    assert has_element?(pane, "#shared-messages", "keep.txt")

    Cyfr.Test.Sandbox.end_views()
  end

  # A refusal is of the post it follows: the next post that goes through
  # takes it away.
  test "a post that goes through clears the refusal of the one before it",
       %{conn: conn, alice: alice, thread: thread} do
    pane = open!(conn, alice, thread.id)
    long = String.duplicate("a", 32 * 1024 + 1)

    pane |> form("#shared-composer", %{"content" => long}) |> render_submit()
    assert has_element?(pane, "#shared-flash-error")

    html = pane |> form("#shared-composer", %{"content" => "a shorter one"}) |> render_submit()
    assert html =~ "a shorter one"
    refute has_element?(pane, "#shared-flash-error")

    Cyfr.Test.Sandbox.end_views()
  end

  # A post that goes through takes away a refusal of a post and nothing
  # else: an invitation refused stands beside the name it refused.
  test "a post that goes through leaves the refusal of another act standing",
       %{conn: conn, alice: alice, thread: thread} do
    pane = open!(conn, alice, thread.id)
    pane |> element("#shared-invite") |> render_click()
    pane |> form("#shared-invite-form", %{"name" => "bad name!"}) |> render_submit()
    assert has_element?(pane, "#shared-flash-error", "No link was made")

    pane |> form("#shared-composer", %{"content" => "hello again"}) |> render_submit()
    assert has_element?(pane, "#shared-messages", "hello again")
    assert has_element?(pane, ~s(#shared-invite-form input[name="name"][value="bad name!"]))
    assert has_element?(pane, "#shared-flash-error", "No link was made")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a person taken out of the thread while its pane is open is told so, and reads nothing more",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    pane = open!(build_conn() |> Map.merge(conn), bob, thread.id)
    listen!(bob)
    bob_id = bob.user_id
    thread_id = thread.id

    :ok =
      SharedThreads.remove(Arca.Test.SuiteBoot.instance(), alice.user_id, thread.id,
        user_id: bob.user_id
      )

    assert_receive %SharedThreadChanged{kind: :changed, user_id: ^bob_id, thread_id: ^thread_id},
                   5_000

    {:ok, _} =
      SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        thread.id,
        "after you left"
      )

    wait_until(
      fn -> render(pane) =~ "You are no longer in this thread." end,
      5_000,
      "the pane saying bob is out"
    )

    html = render(pane)
    refute html =~ "after you left"
    refute has_element?(pane, "#shared-composer")
  end

  # A line's links, drawn whoever wrote them: a visit of this CYFR in its
  # exact form as a live navigation to it, a web address in a new tab with
  # no opener and no referrer, and every other word as the escaped text it
  # was; the line reads as written.
  test "a visit address of this CYFR and a web address in a line are links; every other " <>
         "word stays escaped text",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    instance = Arca.Test.SuiteBoot.instance()
    share = Prima.UUID7.generate_id("shr")
    visit = Sanctum.Shares.link(instance, share)
    other = "https://other.example/visit/" <> share

    linked =
      "Try #{visit} or is it #{visit}? See (https://example.com/page) and #{other}."

    words =
      Enum.join(
        [
          visit <> "?q=1",
          visit <> "#top",
          visit <> "/",
          String.replace(visit, "/visit/", "/vault/"),
          "javascript:alert(1)",
          "data:text/html,hi",
          "https://",
          "https:///visit/" <> share,
          "hxxps://example.com",
          "example.com/visit/" <> share,
          "<script>alert(1)</script>"
        ],
        " "
      )

    {:ok, with_links} = SharedThreads.post(instance, bob.user_id, thread.id, linked)
    {:ok, no_links} = SharedThreads.post(instance, bob.user_id, thread.id, words)
    pane = open!(conn, alice, thread.id)

    words_of = fn msg ->
      pane
      |> element("#shared-m-#{msg.id} p.whitespace-pre-wrap")
      |> render()
      |> LazyHTML.from_fragment()
    end

    links = fn msg ->
      for a <- LazyHTML.query(words_of.(msg), "a") do
        {attribute(a, "href"), attribute(a, "data-phx-link"), attribute(a, "target"),
         attribute(a, "rel"), LazyHTML.text(a)}
      end
    end

    assert links.(with_links) == [
             {"/visit/" <> share, "redirect", nil, nil, visit},
             {"/visit/" <> share, "redirect", nil, nil, visit},
             {"https://example.com/page", nil, "_blank", "noopener noreferrer",
              "https://example.com/page"},
             {other, nil, "_blank", "noopener noreferrer", other}
           ]

    assert links.(no_links) == []

    for {msg, text} <- [{with_links, linked}, {no_links, words}],
        do: assert(LazyHTML.text(words_of.(msg)) == text)

    html = pane |> element("#shared-m-#{no_links.id}") |> render()
    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ ~s(href="javascript)
    refute html =~ ~s(href="data)
  end

  # A link is drawn where the grammar found it: an earlier word that
  # holds the same address inside it stays text.
  test "a line links the address where it stands, not an earlier word that holds its text" do
    address = "https://example.org"
    before = "label=#{address} then "

    html =
      render_component(&PrismWeb.SharedThreadLive.line/1,
        name: "Ana",
        thread_id: "sth_line",
        addresses: ["https://home.example"],
        msg: %{
          content: before <> address,
          attachments: [],
          shared_agent: false,
          inserted_at: ~U[2026-01-01 00:00:00Z]
        }
      )

    [{"p", _attributes, children}] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("p.whitespace-pre-wrap")
      |> LazyHTML.to_tree()

    drawn =
      Enum.map(children, fn
        {"a", _attributes, text} -> {:link, Enum.join(text)}
        text when is_binary(text) -> {:text, text}
      end)

    assert drawn == [{:text, before}, {:link, address}]
  end

  # The insert beside attach lists the person's own tinctures, never a
  # canvas; choosing one opens the sharing sheet on the panel's layer,
  # preset with it and this thread, writes nothing into the box and shares
  # nothing. A reference not among the person's own opens nothing. Nothing
  # is dropped on the chat: it carries no drop's hook.
  test "the insert lists the person's own tinctures and no canvas, and choosing one opens " <>
         "the sheet preset with it and the thread, sharing nothing",
       %{conn: conn, alice: alice, bob: bob, thread: thread} do
    own_tincture!(alice_ctx(alice), "atlas")
    own_tincture!(alice_ctx(alice), "board", %{"entry" => "index.html", "canvas" => %{}})
    {panel, chat} = panel!(conn, alice, thread.id)
    sheet = ~s(#system-layer-panel-dialog [data-kind="share"] form#system-layer-panel-share)
    choice = ~s(#shared-insert-list button[phx-click="insert"])

    assert has_element?(chat, ~s(#shared-composer #shared-insert[type="button"]))
    refute has_element?(chat, "#shared-insert-list")
    refute has_element?(chat, ~s([phx-hook="ShareDrop"]))

    for reference <- ["t:local.nothing", "r:local.atlas", "t:local.atlas:1.0.0", "atlas", 7] do
      render_hook(chat, "insert", %{"tincture" => reference})
      refute has_element?(panel, sheet), inspect(reference)
    end

    chat |> element("#shared-insert") |> render_click()
    assert has_element?(chat, choice <> ~s([phx-value-tincture="t:local.atlas"]), "atlas")
    refute has_element?(chat, choice <> ~s([phx-value-tincture="t:local.board"]))

    chat |> element(choice <> ~s([phx-value-tincture="t:local.atlas"])) |> render_click()

    wait_until(
      fn ->
        has_element?(
          panel,
          sheet <> ~s( input[name="audience"][value="shared_thread:#{thread.id}"][checked])
        )
      end,
      2_000,
      "the sheet preset with the thread"
    )

    assert has_element?(panel, "#system-layer-panel-title", "Share atlas")
    refute has_element?(chat, "#shared-insert-list")
    assert chat |> element("#shared-input") |> render() =~ ~r{></textarea>}
    assert {:ok, []} = Sanctum.Shares.list(alice_ctx(alice))

    # Bob has no tincture of his own: his insert says so.
    {_panel, bobs} = panel!(conn, bob, thread.id)
    bobs |> element("#shared-insert") |> render_click()
    refute has_element?(bobs, choice)
    assert has_element?(bobs, "#shared-insert-list", "No tinctures of yours to share.")
    Cyfr.Test.Sandbox.end_views()
  end

  defp attribute(node, name) do
    case LazyHTML.attribute(node, name) do
      [value] -> value
      [] -> nil
    end
  end

  # A tincture of `ctx`'s athanor, `t:local.<name>`, as the registry holds
  # one installed, `tincture` its manifest's block.
  defp own_tincture!(ctx, name, tincture \\ %{"entry" => "index.html"}) do
    actor = Sanctum.Context.actor(ctx)
    now = DateTime.utc_now()

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<html><body>#{name}</body></html>"}]
    )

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
        publisher_id: "local|local|chat",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    :ok
  end

  defp seated(user, thread) do
    {:ok, people} = SharedThreads.people(Arca.Test.SuiteBoot.instance(), user.user_id, thread.id)

    people
    |> Enum.flat_map(fn p -> if p.status == "active", do: [p.user_id], else: [] end)
    |> Enum.sort()
  end

  defp alice_ctx(alice) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: alice.user_id,
      athanor_id: Sanctum.Test.People.athanor!(alice.user_id).id,
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # The thread's own status, read from its row.
  defp status_of(thread_id) do
    {:ok, %{archived_at: at}} =
      Arca.SharedThreads.get(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), thread_id)

    if at, do: "archived", else: "active"
  end
end
