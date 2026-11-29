# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LinkScreensTest.Host do
  @moduledoc false
  # A page mounted through the context guard, holding the layer as the
  # shell does, and showing the prompts it is sent.
  use Phoenix.LiveView

  on_mount {CyfrWeb.ContextGuard, :protected}

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def handle_info({:prompt, prompt}, socket) do
    PrismWeb.SystemLayer.show("system-layer", prompt)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component module={PrismWeb.SystemLayer} id="system-layer" context={@context} listen />
    """
  end
end

defmodule PrismWeb.LinkScreensTest do
  @moduledoc """
  The screens of the link's device list. Settings' invitation form and a
  shared thread's invite form show this server's link, and with an
  installation's request make a private invitation, showing the link it
  was answered as, and a thread where no invitation is made shows no
  link. The Devices panel allows an installation: a pasted
  request goes through its confirmation and is listed as **CYFR app**
  with its code; a typed code shows the check of the request it names and
  **Allow this installation**, which allows that request.
  """

  # The link's memo and its pending requests are process-wide.
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.Schemas.{Invitation, PairedClient}
  alias PrismWeb.LinkScreensTest.Host
  alias Sanctum.Link
  alias Sanctum.TestContext.Authenticator

  @link "cyfr://link/1/4000/link-screens-test"

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  # The link the link service sent when its channel opened, held by this
  # test as the open channel. No call forgets a link once received (only
  # a restart does), so the one held before is put back in its memo.
  defp link!(text) do
    held = Link.link()

    on_exit(fn ->
      if held,
        do: :ets.insert(Sanctum.Link.Memo, {:link, held}),
        else: :ets.delete(Sanctum.Link.Memo, :link)
    end)

    :ok = Link.channel_open(text)
  end

  defp invitation_of(code) do
    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    Arca.Repo.get_by!(Invitation, code_hash: hash)
  end

  describe "a private invitation" do
    test "Settings shows the link, and the administrator's form with a request makes one " <>
           "for that installation, shown as the link",
         %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      key = key()

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings")
      assert has_element?(view, ~s([data-test="invitation-server-link"]), @link)
      refute has_element?(view, ~s([data-test="invitation-server-link-none"]))

      view
      |> form("#invitation-form", %{"request" => Link.request(hex(key))})
      |> render_submit()

      link = view |> element(~s([data-test="invitation-link"])) |> render() |> text()
      assert String.starts_with?(link, @link <> "/invite#")
      refute has_element?(view, ~s([data-test="invitation-local"]))

      code = link |> String.split("#") |> List.last()
      assert %{tunnel_key: ^key, thread_id: nil} = invitation_of(code)
      assert Link.reach(hex(key)) == {:standing, nil}
    end

    test "a shared thread's invite form shows the link, and with a request makes one " <>
           "for that installation, shown as the link",
         %{conn: conn} do
      link!(@link)
      alice = test_user()
      {:ok, thread} = Sanctum.SharedThreads.create(alice.user_id, "Link #{alice.namespace}")
      key = key()

      {:ok, pane, _html} =
        conn
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive, session: %{"thread_id" => thread.id})

      pane |> element("#shared-invite") |> render_click()
      assert has_element?(pane, "#shared-invite-server-link", @link)

      pane
      |> form("#shared-invite-form", %{"request" => Link.request(hex(key))})
      |> render_submit()

      assert has_element?(pane, "#shared-invite-link", @link <> "/invite#")
      refute has_element?(pane, "#shared-invite-local")

      assert [%{tunnel_key: ^key}] =
               Arca.Repo.all(from(i in Invitation, where: i.thread_id == ^thread.id))

      assert Link.reach(hex(key)) == {:standing, nil}
      Cyfr.Test.Sandbox.end_views()
    end

    # The link carries its pre-shared key: a pair, where no invitation is
    # made and the page offers no invite, shows none, even to the event.
    test "a pair, where no invitation is made, shows no link", %{conn: conn} do
      link!(@link)
      alice = test_user()
      bob = test_user()
      {:ok, plans} = Sanctum.SharedThreads.create(alice.user_id, "Link #{alice.namespace}")
      {:ok, :added} = Sanctum.SharedThreads.add(alice.user_id, plans.id, user_id: bob.user_id)
      {:ok, pair} = Sanctum.SharedThreads.pair(alice.user_id, bob.user_id)

      {:ok, pane, _html} =
        conn
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive, session: %{"thread_id" => pair.id})

      refute has_element?(pane, "#shared-invite")

      render_click(pane, "toggle_invite", %{})

      refute has_element?(pane, "#shared-invite-server-link")
      refute has_element?(pane, "#shared-invite-private")
      refute render(pane) =~ @link
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the Devices panel" do
    setup %{conn: conn} do
      Sanctum.Test.Newcomers.directory!()
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      authenticator = Sanctum.TestContext.passkey!(user.user_id)

      {:ok, view, _html} = live_isolated(conn, Host, session: %{"athanor_id" => athanor.id})

      send(
        view.pid,
        {:prompt, %{id: "pairing-1", kind: :pairing, action: :pairing_revocation, subject: %{}}}
      )

      wait_until(
        fn ->
          has_element?(view, ~s([data-test="pairing-install"])) and
            not has_element?(view, ~s([data-test="pairing-reading"]))
        end,
        2_000,
        "the Devices list"
      )

      %{view: view, user: user, athanor: athanor, authenticator: authenticator}
    end

    # A passkey's proof given from this client, as the account pages
    # return it to this browser's session.
    defp prove_here!(view, ref, authenticator) do
      view |> element(~s([data-test="confirm-passkey"][phx-value-ref="#{ref}"])) |> render_click()
      assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
      [_page, fragment] = String.split(url, "#", parts: 2)

      {:ok, request} =
        fragment |> Prima.SignIn.parse_fragment() |> elem(1) |> Prima.SignIn.decode()

      ctx = :sys.get_state(view.pid).socket.assigns.context
      account = Sanctum.TestContext.account!(ctx.user_id)
      answer = Authenticator.answer(authenticator, request, account.identifier)

      assert {:ok, %{purpose: :confirm, ref: ^ref}} =
               Sanctum.SignIn.answer(answer, {:session, ctx.session_token_hash}, entry: :loopback)
    end

    defp approvals(user_id) do
      Arca.Repo.all(
        from(c in "pending_confirmations",
          where:
            c.user_id == ^user_id and c.operation == "pairing.approve" and c.state == "pending",
          select: %{ref: c.ref, action: c.action}
        )
      )
    end

    defp installs(user_id) do
      Arca.Repo.all(
        from(p in PairedClient, where: p.user_id == ^user_id and p.source_kind == "install")
      )
    end

    defp listed!(view, code) do
      wait_until(
        fn -> has_element?(view, ~s([data-test="pairing-client-name"]), "CYFR app " <> code) end,
        2_000,
        "the installation listed by its code"
      )
    end

    defp entered(view, entry) do
      view
      |> form(~s([data-test="pairing-install"]), %{"entry" => entry})
      |> render_submit()
    end

    test "a pasted request is allowed once a passkey confirms it, and listed as CYFR app " <>
           "with its code",
         %{view: view, user: user, athanor: athanor, authenticator: authenticator} do
      key = key()
      peer = hex(key)

      entered(view, Link.request(peer))

      assert [%{ref: ref, action: "pairing_approval"}] = approvals(user.user_id)
      # Nothing is listed before the person's key confirms it.
      assert installs(user.user_id) == []
      prove_here!(view, ref, authenticator)

      listed!(view, Link.code(peer).code)
      athanor_id = athanor.id

      assert [%PairedClient{athanor_id: ^athanor_id, tunnel_key: ^key, standing: "active"} = row] =
               installs(user.user_id)

      assert has_element?(
               view,
               ~s([data-client="#{row.id}"] [data-test="pairing-scope"]),
               "through its link"
             )

      assert Link.reach(peer) == {:standing, row.id}
      Cyfr.Test.Sandbox.end_views()
    end

    test "a typed code shows the check of the request it names, and Allow this installation " <>
           "allows that request",
         %{view: view, user: user, authenticator: authenticator} do
      key = key()
      peer = hex(key)
      refute Link.admit(peer)
      :sys.get_state(Link)
      %{code: code, check: check} = Link.code(peer)

      entered(view, String.upcase(code))

      assert view |> element(~s([data-test="pairing-install-check-value"])) |> render() |> text() ==
               check

      approve =
        ~s([data-test="pairing-install-approve"][phx-value-request="#{Link.request(peer)}"])

      assert has_element?(view, approve, "Allow this installation")
      assert approvals(user.user_id) == []

      view |> element(approve) |> render_click()
      assert [%{ref: ref, action: "pairing_approval"}] = approvals(user.user_id)
      prove_here!(view, ref, authenticator)

      listed!(view, code)
      assert [%PairedClient{tunnel_key: ^key, standing: "active"}] = installs(user.user_id)
      Cyfr.Test.Sandbox.end_views()
    end
  end
end
