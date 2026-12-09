# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ChatOverlayLiveTest do
  @moduledoc """
  The chat as CYFR's own overlay on the desktop (`PrismWeb.ChatOverlayLive`):
  its control on the shelf with the count of threads holding unread
  messages, the person's pairs and shared threads opened in place under
  their seat, the sharing acts in CYFR's own code, the read mark moved while
  a thread is shown, the thread in view told to Aqua's panel, and no frame.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  setup %{conn: conn} do
    alice = test_user()
    {:ok, conn: log_in_user(conn, alice), alice: alice}
  end

  defp mount_chat(
         conn,
         feed \\ PrismWeb.RoomFeed.topic("desk-#{System.unique_integer([:positive])}")
       ) do
    {:ok, view, _html} =
      live_isolated(conn, PrismWeb.ChatOverlayLive, session: view_session(%{"room_feed" => feed}))

    {view, feed}
  end

  defp open!(view) do
    view |> element("#chat-button") |> render_click()
    assert has_element?(view, "#chat-sheet")
  end

  test "the overlay lists your pairs by the other's name and your shared threads by title, and opens one in place under your seat",
       %{conn: conn, alice: alice} do
    bob = test_user()
    carol = test_user()

    {:ok, plans} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, plans.id,
        user_id: bob.user_id
      )

    {:ok, pair} =
      Sanctum.SharedThreads.pair(Arca.Test.SuiteBoot.instance(), alice.user_id, bob.user_id)

    {:ok, old} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Old #{alice.namespace}"
      )

    {:ok, _} =
      Sanctum.SharedThreads.archive(Arca.Test.SuiteBoot.instance(), alice.user_id, old.id)

    {:ok, theirs} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        carol.user_id,
        "Theirs #{carol.namespace}"
      )

    {view, _feed} = mount_chat(conn)
    # Closed, the overlay is its control alone.
    assert has_element?(view, ~s(#chat-button[aria-expanded="false"]), "Chat")
    refute has_element?(view, "#chat-sheet")

    open!(view)
    assert has_element?(view, "#shared-thread-#{plans.id}", "Plans #{alice.namespace}")

    assert has_element?(
             view,
             "#shared-thread-#{pair.id}",
             Sanctum.Tenancy.Users.display_name(Arca.Test.SuiteBoot.instance(), bob.user_id)
           )

    refute has_element?(view, "#shared-thread-" <> old.id)
    refute has_element?(view, "#shared-thread-" <> theirs.id)
    refute render(view) =~ "Theirs #{carol.namespace}"

    view |> element("#shared-thread-#{plans.id} button") |> render_click()
    shared = find_live_child(view, "chat-thread-" <> plans.id)
    assert render(shared) =~ "Plans #{alice.namespace}"

    # A thread Alice does not sit in opens nothing, as a missing one.
    html = render_click(view, "open_shared", %{"id" => theirs.id})
    assert html =~ "That thread cannot be opened"
    refute html =~ "Theirs #{carol.namespace}"
    refute find_live_child(view, "chat-thread-" <> theirs.id)

    Cyfr.Test.Sandbox.end_views()
  end

  # A name is asked of the registry, which holds it here until the test
  # releases it, past the browser's 30 s wait on the event (stood in for
  # by one second), then answers that no one holds it.
  test "New thread with people, a name held at the registry, answers at once, says so, starts no second thread, and shows who could not be added",
       %{conn: conn, alice: alice} do
    test = self()

    Sanctum.Test.RegistryStub.start!(fn %{method: "GET", path: "/v1/handles/" <> _} ->
      send(test, {:held, self()})

      receive do
        :release -> :ok
      end

      Sanctum.Test.RegistryStub.refusal(:handle_not_found)
    end)

    {view, _feed} = mount_chat(conn)
    open!(view)
    view |> element("#new-with-people") |> render_click()
    form = %{"title" => "Slow", "people" => "slow-name"}

    start = fn ->
      pushed(fn -> view |> form("#new-shared-thread", form) |> render_submit() end)
    end

    html = start.()
    assert_receive {:held, held}, 5_000

    try do
      assert is_binary(html), "the overlay did not answer while the registry held the name"
      assert html =~ "Starting the thread…"
      assert is_binary(start.())
      # sleep-ok: two seconds held, past the browser's wait twice, in which the overlay must not
      # leave "Starting the thread…"
      Process.sleep(2_000)
      assert render(view) =~ "Starting the thread…"
    after
      send(held, :release)
    end

    render_async(view, 5_000)
    refute_receive {:held, _second}, 500

    assert {:ok, [slow]} =
             Sanctum.SharedThreads.list(Arca.Test.SuiteBoot.instance(), alice.user_id)

    assert slow.title == "Slow"
    assert render(view) =~ "Not added: slow-name"
    refute render(view) =~ "Starting the thread…"

    Cyfr.Test.Sandbox.end_views()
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

  test "New thread with people makes a thread with its title and the people named, and says who could not be added",
       %{conn: conn, alice: alice} do
    carol = test_user()

    %{account: %{identifier: identifier}, dir: dir} =
      Sanctum.Test.DirectoryServer.member!(carol.user_id)

    record_namespace!(carol)
    Sanctum.Test.RegistryStub.handles!(%{carol.namespace => identifier}, dir.url)

    {view, _feed} = mount_chat(conn)
    open!(view)
    view |> element("#new-with-people") |> render_click()

    # A name that is no name makes nothing.
    html =
      view
      |> form("#new-shared-thread", %{"title" => "Nope", "people" => "Not A Name"})
      |> render_submit()

    assert html =~ "is not a name"
    assert {:ok, []} = Sanctum.SharedThreads.list(Arca.Test.SuiteBoot.instance(), alice.user_id)

    view
    |> form("#new-shared-thread", %{
      "title" => "Garden",
      "people" => "@#{carol.namespace}, nobody-here"
    })
    |> render_submit()

    render_async(view, 5_000)
    {:ok, [garden]} = Sanctum.SharedThreads.list(Arca.Test.SuiteBoot.instance(), alice.user_id)
    assert garden.title == "Garden"
    assert find_live_child(view, "chat-thread-" <> garden.id)
    assert render(view) =~ "Not added: nobody-here"

    {:ok, people} =
      Sanctum.SharedThreads.people(Arca.Test.SuiteBoot.instance(), alice.user_id, garden.id)

    assert Enum.sort(for %{status: "active", user_id: id} <- people, do: id) ==
             Enum.sort([alice.user_id, carol.user_id])

    Cyfr.Test.Sandbox.end_views()
  end

  test "a person added in the new thread's pane takes back the refusal of their name there, and the others stay said",
       %{conn: conn, alice: alice} do
    dave = test_user()

    %{account: %{identifier: identifier}, dir: dir} =
      Sanctum.Test.DirectoryServer.member!(dave.user_id)

    record_namespace!(dave)
    # No account holds the name yet.
    Sanctum.Test.RegistryStub.handles!(%{}, dir.url)

    {view, _feed} = mount_chat(conn)
    open!(view)
    view |> element("#new-with-people") |> render_click()

    view
    |> form("#new-shared-thread", %{
      "title" => "Garden",
      "people" => "#{dave.namespace}, nobody-here"
    })
    |> render_submit()

    render_async(view, 5_000)
    {:ok, [garden]} = Sanctum.SharedThreads.list(Arca.Test.SuiteBoot.instance(), alice.user_id)
    assert has_element?(view, "#chat-error", "Not added: #{dave.namespace} (")
    assert has_element?(view, "#chat-error", "nobody-here (")

    # The name's account appears, and the person is added from the pane.
    Sanctum.Test.RegistryStub.handles!(%{dave.namespace => identifier}, dir.url)
    pane = find_live_child(view, "chat-thread-" <> garden.id)
    pane |> form("#shared-add", %{"person" => "@#{dave.namespace}"}) |> render_submit()
    render_async(pane, 5_000)
    assert has_element?(pane, "#shared-flash-info", "Added.")

    wait_until(
      fn -> not has_element?(view, "#chat-error", dave.namespace) end,
      5_000,
      "the refusal of the name added taken back"
    )

    assert has_element?(view, "#chat-error", "Not added: nobody-here (")

    Cyfr.Test.Sandbox.end_views()
  end

  # A list never read is no empty list: the panel says it could not be
  # read, and never that the person shares no thread. The failed reads log.
  @tag :capture_log
  test "a list of threads that cannot be read is said, and not as no thread shared",
       %{conn: conn} do
    Arca.Repo.query!("ALTER TABLE shared_thread_members RENAME TO shared_thread_members_gone")

    try do
      {view, _feed} = mount_chat(conn)
      open!(view)

      assert has_element?(view, "#chat-error", "Your shared threads could not be read")
      refute render(view) =~ "You share no thread with anyone yet."
    after
      Arca.Repo.query!("ALTER TABLE shared_thread_members_gone RENAME TO shared_thread_members")
    end
  end

  test "a pair opens in place with someone you share a thread with", %{conn: conn, alice: alice} do
    bob = test_user()

    {:ok, plans} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, plans.id,
        user_id: bob.user_id
      )

    {view, _feed} = mount_chat(conn)
    open!(view)

    view
    |> element(~s(#chat-people button[phx-value-user-id="#{bob.user_id}"]))
    |> render_click()

    {:ok, threads} = Sanctum.SharedThreads.list(Arca.Test.SuiteBoot.instance(), alice.user_id)
    assert [pair] = for(%{kind: "pair"} = thread <- threads, do: thread)
    assert find_live_child(view, "chat-thread-" <> pair.id)
    assert has_element?(view, "#shared-thread-" <> pair.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "the overlay reads the threads again on each change, and a thread you were taken out of closes",
       %{conn: conn, alice: alice} do
    bob = test_user()
    {view, _feed} = mount_chat(conn)
    open!(view)

    :ok =
      Cyfr.Bus.subscribe_global(
        Arca.Test.SuiteBoot.instance(),
        Cyfr.Bus.shared_threads(alice.user_id)
      )

    alice_id = alice.user_id

    {:ok, late} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        "Late #{bob.namespace}"
      )

    late_id = late.id
    refute has_element?(view, "#shared-thread-" <> late.id)

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), bob.user_id, late.id,
        user_id: alice.user_id
      )

    assert_receive %Cyfr.Bus.SharedThreadChanged{user_id: ^alice_id, thread_id: ^late_id}, 5_000

    wait_until(
      fn -> has_element?(view, "#shared-thread-#{late.id}", "Late #{bob.namespace}") end,
      5_000,
      "the added thread in the list"
    )

    {:ok, _} =
      Sanctum.SharedThreads.rename(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        late.id,
        "Later #{bob.namespace}"
      )

    wait_until(
      fn -> has_element?(view, "#shared-thread-#{late.id}", "Later #{bob.namespace}") end,
      5_000,
      "the renamed thread in the list"
    )

    view |> element("#shared-thread-#{late.id} button") |> render_click()
    assert find_live_child(view, "chat-thread-" <> late.id)

    :ok =
      Sanctum.SharedThreads.remove(Arca.Test.SuiteBoot.instance(), bob.user_id, late.id,
        user_id: alice.user_id
      )

    wait_until(
      fn -> render(view) =~ "You are no longer in that thread." end,
      5_000,
      "the thread Alice left closed"
    )

    refute has_element?(view, "#shared-thread-" <> late.id)
    refute find_live_child(view, "chat-thread-" <> late.id)

    Cyfr.Test.Sandbox.end_views()
  end

  test "another person's message counts on the shelf until the overlay shows its thread, which moves the read mark",
       %{conn: conn, alice: alice} do
    bob = test_user()

    {:ok, plans} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, plans.id,
        user_id: bob.user_id
      )

    {view, _feed} = mount_chat(conn)
    refute has_element?(view, "#chat-unread")

    {:ok, _said} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        plans.id,
        "Hello Alice"
      )

    wait_until(
      fn -> has_element?(view, "#chat-unread", "1") end,
      5_000,
      "the shelf's count of threads with unread messages"
    )

    # Alice's own post is never unread to her.
    {:ok, _said} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        plans.id,
        "Hi Bob"
      )

    assert {:ok, [%{id: id, unread: 1}]} = listed(alice)
    assert id == plans.id

    open!(view)
    assert has_element?(view, ~s(#shared-thread-#{plans.id} [data-unread="1"]))
    view |> element("#shared-thread-#{plans.id} button") |> render_click()

    wait_until(fn -> not has_element?(view, "#chat-unread") end, 5_000, "the count fallen")
    assert {:ok, [%{unread: 0}]} = listed(alice)
    refute has_element?(view, ~s(#shared-thread-#{plans.id} [data-unread]))

    # A message posted while the thread is shown is read as it lands.
    {:ok, _said} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        plans.id,
        "Still here"
      )

    wait_until(
      fn -> render(find_live_child(view, "chat-thread-" <> plans.id)) =~ "Still here" end,
      5_000,
      "the new message in the open thread"
    )

    wait_until(fn -> match?({:ok, [%{unread: 0}]}, listed(alice)) end, 5_000, "read as it landed")
    refute has_element?(view, "#chat-unread")

    # Closed, the overlay shows nothing, and a new message counts again.
    view |> element("#chat-close") |> render_click()

    {:ok, _said} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        plans.id,
        "Are you there?"
      )

    wait_until(fn -> has_element?(view, "#chat-unread", "1") end, 5_000, "counted again")

    Cyfr.Test.Sandbox.end_views()
  end

  test "the thread the overlay shows is told to Aqua by its id and title, and nothing once it closes",
       %{conn: conn, alice: alice} do
    {:ok, plans} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {view, feed} = mount_chat(conn)
    :ok = PrismWeb.RoomFeed.subscribe(feed)

    open!(view)
    assert_receive %Cyfr.Bus.RoomInView{room: nil}, 5_000
    view |> element("#shared-thread-#{plans.id} button") |> render_click()
    title = "Plans #{alice.namespace}"

    assert_receive %Cyfr.Bus.RoomInView{
                     room: %{"shared_thread_id" => id, "title" => ^title} = room
                   },
                   5_000

    assert id == plans.id
    assert Map.keys(room) |> Enum.sort() == ["shared_thread_id", "title"]

    view |> element("#chat-close") |> render_click()
    assert_receive %Cyfr.Bus.RoomInView{room: nil}, 5_000

    Cyfr.Test.Sandbox.end_views()
  end

  test "the overlay is CYFR's own: no frame, and every sharing act in its own thread view",
       %{conn: conn, alice: alice} do
    bob = test_user()

    {:ok, plans} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        alice.user_id,
        "Plans #{alice.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, plans.id,
        user_id: bob.user_id
      )

    {:ok, _said} =
      Sanctum.SharedThreads.post(
        Arca.Test.SuiteBoot.instance(),
        bob.user_id,
        plans.id,
        "A body of words"
      )

    {view, _feed} = mount_chat(conn)
    open!(view)
    view |> element("#shared-thread-#{plans.id} button") |> render_click()
    shared = find_live_child(view, "chat-thread-" <> plans.id)
    html = render(view) <> render(shared)

    refute html =~ "<iframe"
    refute html =~ "phx-hook=\"IframeBridge\""
    assert html =~ "A body of words"

    for click <- ~w(toggle_invite ask_archive ask_leave),
        do: assert(has_element?(shared, ~s([phx-click="#{click}"])), click)

    # The invitation is made by the form its button opens.
    shared |> element(~s([phx-click="toggle_invite"])) |> render_click()
    assert has_element?(shared, ~s(form[phx-submit="invite_link"]))

    Cyfr.Test.Sandbox.end_views()
  end

  defp listed(person),
    do: Sanctum.SharedThreads.listed(Arca.Test.SuiteBoot.instance(), person.user_id)
end
