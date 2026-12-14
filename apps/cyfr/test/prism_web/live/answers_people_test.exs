# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersPeopleTest do
  @moduledoc """
  The pages that read a completed write of the people's tools
  (`invitation`, `door`, `shared_thread`, `confirmation`) read it by what
  its entry requires: handed the least answer each declaration allows
  (`Cyfr.Test.LeastAnswers`), each still shows the act done.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.LeastAnswers
  alias Sanctum.SharedThreads

  # Sanctum's tools as they are, but an administrator's mark first
  # suspends the page it was asked from (`:sys.resume/1` lets it go):
  # what the mark sends that page, the stream's fact and the page's own
  # ask, waits behind the suspension.
  defmodule HoldsThePage do
    @behaviour Prima.Provider
    @page {__MODULE__, :page}

    def around(page, fun) do
      Prima.Test.Env.with_persistent_term(@page, page, fn ->
        Sanctum.Catalog.with_providers([__MODULE__], [replacing: [Sanctum.Provider]], fun)
      end)
    end

    @impl true
    def service, do: Sanctum.Provider.service()
    @impl true
    def tools, do: Sanctum.Provider.tools()
    @impl true
    def context_kind, do: Prima.Provider.context_kind(Sanctum.Provider)
    @impl true
    def streams, do: Sanctum.Provider.streams()
    @impl true
    def resources, do: Sanctum.Provider.resources()
    @impl true
    def resource_templates, do: Sanctum.Provider.resource_templates()

    # The suspension is sent as `:sys.suspend/1` sends it, without waiting
    # for its reply: the page is the process running this call.
    @impl true
    def handle("door", ctx, %{"action" => "mark_admin"} = args) do
      sink = spawn(fn -> receive do: (_reply -> :ok) end)
      send(:persistent_term.get(@page), {:system, {sink, make_ref()}, :suspend})
      Sanctum.Provider.handle("door", ctx, args)
    end

    def handle(tool, ctx, args), do: Sanctum.Provider.handle(tool, ctx, args)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The least answer `tool.action` declares under `entry`.
  defp least(tool, action, entry) do
    tool = Enum.find(Sanctum.Provider.tools(), &(&1.name == tool))
    operation = Enum.find(tool.operations, &(&1.action == action))
    Prima.Operation.example_answer(operation, entry, :least)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # A flash's sentence, without its close button's ×.
  defp flash(view, selector),
    do: view |> text(selector) |> String.replace("×", "") |> String.trim()

  # The text the page shows in the one element `selector` names.
  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  describe "the settings page" do
    setup %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings")
      {:ok, view: view, ops: ops}
    end

    test "an invitation made answered its least shows its link", %{view: view} do
      %{invitation_url: link} = least("invitation", "create", "issued")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(view, "invitation_create", %{"name" => "", "request" => ""})
      end)

      assert text(view, ~s([data-test="invitation-link"])) == link
    end

    test "an invitation revoked answered its least says what went", %{view: view} do
      %{message: message} = least("invitation", "revoke", "revoked")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(view, "invitation_revoke", %{"id" => "inv_least"})
      end)

      assert flash(view, "#flash-info") == message
    end

    test "a change of the door answered its least says what it did, or that it was resolved",
         %{view: view} do
      for {event, params, entry, action} <- [
            {"door_change",
             %{"effect" => "allow", "door" => "*", "note" => nil, "resolved" => "*"}, "entry",
             "allow"},
            {"door_change",
             %{
               "effect" => "deny",
               "door" => "usr_least",
               "note" => nil,
               "resolved" => "usr_least"
             }, "entry", "deny"},
            {"door_remove", %{"id" => "door_least", "effect" => "allow"}, "gone", "remove"}
          ] do
        %{message: message} = least("door", action, entry)

        LeastAnswers.serve(Sanctum.Provider, fn -> render_click(view, event, params) end)

        assert flash(view, "#flash-info") == message, action
      end

      # A resolve answers no sentence of its own, under either decision.
      for {decision, entry} <- [{"allow", "entry"}, {"reject", "rejected"}] do
        LeastAnswers.serve(Sanctum.Provider, %{"door.resolve" => entry}, fn ->
          render_click(view, "door_resolve", %{"id" => "door_least", "decision" => decision})
        end)

        assert flash(view, "#flash-info") == "Request resolved.", decision
      end
    end

    # The mark asks its fresh confirmation; the person proves it, and the
    # page's repeat is answered the least mark.
    test "an administrator's mark answered its least says what it did", %{view: view, ops: ops} do
      mira = test_user()
      %{message: message} = least("door", "mark_admin", "mark")

      view |> form("#admin-form", %{"person" => mira.user_id}) |> render_submit()
      person = Sanctum.TestContext.session!(ops.user_id)

      {:ok, [%{ref: ref, operation: "door.mark_admin"}]} =
        Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), ops.user_id)

      LeastAnswers.serve(Sanctum.Provider, fn ->
        Sanctum.TestContext.prove!(person, ref)

        wait_until(
          fn -> render(view) && has_element?(view, "#flash-info") end,
          5_000,
          "the mark's sentence"
        )
      end)

      assert flash(view, "#flash-info") == message
    end

    # The layer opens the account pages with a proof's request when its
    # answer names a page; the least answer names none (a device's), and
    # the press opens nothing and leaves the prompt standing.
    #
    # The layer draws the card after the submit's reply, from its own read
    # of the record (`confirmation.pending`). The page is held until the
    # test has read the ref, the latest it can take its ask: the press is
    # awaited before the least answers serve, since a read they answer
    # finds no record and draws a card with no press.
    test "a proof asked for answered its least opens no page and keeps the prompt",
         %{view: view, ops: ops} do
      HoldsThePage.around(view.pid, fn ->
        view |> form("#admin-form", %{"person" => test_user().user_id}) |> render_submit()
      end)

      person = Sanctum.TestContext.session!(ops.user_id)

      {:ok, [%{ref: ref}]} =
        Arca.PendingConfirmations.list_open(Sanctum.Context.actor(person), ops.user_id)

      press = ~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])
      :ok = :sys.resume(view.pid)
      wait_until(fn -> render(view) && has_element?(view, press) end, 5_000, "the press")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        view |> element(press) |> render_click()
      end)

      refute_push_event(view, "system_layer:hop", %{})
      assert has_element?(view, press)
    end
  end

  describe "a shared thread's pane" do
    setup %{conn: conn} do
      alice = test_user()
      bob = test_user()
      {:ok, thread} = SharedThreads.create(instance(), alice.user_id, "Least #{alice.namespace}")

      {:ok, :added} =
        SharedThreads.add(instance(), alice.user_id, thread.id, user_id: bob.user_id)

      {:ok, pane, _html} =
        live_isolated(log_in_user(conn, alice), PrismWeb.SharedThreadLive,
          session: view_session(%{"thread_id" => thread.id})
        )

      {:ok, pane: pane, bob: bob}
    end

    test "a seat removed answered its least names whom it removed", %{pane: pane, bob: bob} do
      %{person: person} = least("shared_thread", "remove", "removed")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(pane, "remove", %{"user-id" => bob.user_id})
      end)

      assert flash(pane, "#shared-flash-info") == "#{person} was removed."
    end

    test "an archive and its undoing answered their least show the thread as answered",
         %{pane: pane} do
      for action <- ["archive", "unarchive"] do
        answered = least("shared_thread", action, "thread")
        LeastAnswers.serve(Sanctum.Provider, fn -> render_click(pane, action, %{}) end)
        assert assigns(pane).thread == answered, action
        # No name answered: the header calls it Thread, and offers what
        # the answered archived_by_you allows.
        assert text(pane, "#shared-title") == "Thread", action
        assert has_element?(pane, "#shared-archive"), action
      end
    end

    # The archive's answer names no thread name; another thread's change,
    # which reads this one's name again, puts the name it reads.
    test "after an archive answered its least, another thread's change names the thread",
         %{pane: pane} do
      %{name: name} = least("shared_thread", "get", "named")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(pane, "archive", %{})
        changed = %Cyfr.Bus.SharedThreadChanged{kind: :changed, user_id: "x", thread_id: "sth_x"}
        send(pane.pid, changed)
        render(pane)
      end)

      assert text(pane, "#shared-title") == name
    end

    test "a leave answered its least says the seat went", %{pane: pane} do
      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(pane, "leave", %{"last" => false})
      end)

      assert flash(pane, "#shared-flash-info") =~ ~r/^You left .+\.$/
    end

    test "an invitation made answered its least shows its link", %{pane: pane} do
      %{invitation_url: link} = least("invitation", "create", "issued")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        render_click(pane, "invite_link", %{"name" => "", "request" => ""})
      end)

      assert text(pane, "#shared-invite-link span.select-all") == link
    end
  end

  # The panel acts on a made thread's or a pair's id: it asks the desktop
  # to show that thread, which the desktop receives. (An id no seat holds,
  # as a least answer's, the desktop then answers unshown.)
  describe "the panel" do
    test "a thread made with people answered its least is asked for by its id", %{conn: conn} do
      {desktop, panel} = panel!(conn, test_user())
      %{id: id} = least("shared_thread", "create", "thread")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        panel |> element("#new-with-people") |> render_click()

        panel
        |> form("#new-shared-thread", %{"title" => "Garden", "people" => ""})
        |> render_submit()

        render_async(panel, 5_000)
      end)

      assert_receive {:trace, _desktop, :receive, {:show_thread, ^id}}, 5_000
      untrace(desktop)
    end

    test "a pair answered its least is asked for by its id", %{conn: conn} do
      other = test_user()
      Sanctum.Test.People.admit!(other.user_id)
      {desktop, panel} = panel!(conn, test_user())
      name = Sanctum.Tenancy.Users.public_name(instance(), other.user_id)
      %{id: id} = least("shared_thread", "pair", "thread")

      LeastAnswers.serve(Sanctum.Provider, fn ->
        panel
        |> element(~s(#aqua-panel-people button[title="Message #{name}"]))
        |> render_click()
      end)

      assert_receive {:trace, _desktop, :receive, {:show_thread, ^id}}, 5_000
      untrace(desktop)
    end
  end

  # The person's desktop, traced for what it receives, and its panel open.
  defp panel!(conn, user) do
    {desktop, _html} = mount_desktop(log_in_user(conn, user))

    wait_until(
      fn -> render(desktop) && find_live_child(desktop, "aqua-panel") != nil end,
      5_000,
      "the panel"
    )

    panel = find_live_child(desktop, "aqua-panel")
    panel |> element("#aqua-panel-button") |> render_click()
    :erlang.trace(desktop.pid, true, [:receive])
    {desktop, panel}
  end

  defp untrace(desktop) do
    :erlang.trace(desktop.pid, false, [:receive])
    Cyfr.Test.Sandbox.end_views()
  end
end
