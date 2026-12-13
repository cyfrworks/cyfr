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
  was answered as; both forms show the request's code and check as it is
  typed, Settings' the installation the link admits beside it and in its
  list of invitations, and a thread where no invitation is made shows no
  link. The Devices panel allows an installation: a pasted
  request goes through its confirmation and is listed as **CYFR app**
  with its code; a typed code shows the check of the request it names and
  **Allow this installation**, which allows that request. Each of a
  person's installations on Devices, and every one's in the
  administrator's Settings, says how it is connected through the link now.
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
  defp words(html), do: html |> text() |> String.replace(~r/\s+/, " ")

  # The link the link service sent when its channel opened, held by this
  # test's process as the open channel, so it ends with the test.
  defp link!(text), do: :ok = Link.channel_open(Arca.Test.SuiteBoot.instance(), text)

  # The value a form's input carries as the page draws it.
  defp field(view, form, name) do
    [value] =
      view
      |> element(form)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(input[name="#{name}"]))
      |> LazyHTML.attribute("value")

    value
  end

  defp invitation_of(code) do
    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    Arca.Repo.get_by!(Invitation, code_hash: hash)
  end

  describe "a private invitation" do
    test "Settings shows the link, and the administrator's form with a request shows its check " <>
           "and makes one for that installation, shown as the link and marked in the list",
         %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      key = key()
      %{code: code, check: check} = Link.code(hex(key))

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings")
      assert has_element?(view, ~s([data-test="invitation-server-link"]), @link)
      refute has_element?(view, ~s([data-test="invitation-server-link-none"]))

      # Text that is no request shows no check.
      view |> form("#invitation-form", %{"request" => "cyfr-join/1/nope"}) |> render_change()
      refute has_element?(view, ~s([data-test="invitation-check"]))

      # The request pasted shows the check its CYFR app shows beside it,
      # before any invitation is made.
      view |> form("#invitation-form", %{"request" => Link.request(hex(key))}) |> render_change()

      assert view |> element(~s([data-test="invitation-check"])) |> render() |> words() ==
               "That request is CYFR app #{code}. Its check is #{check}. Make the link only if " <>
                 "their CYFR app shows this same check."

      assert Arca.Repo.all(from(i in Invitation, where: i.tunnel_key == ^key)) == []

      view
      |> form("#invitation-form", %{"request" => Link.request(hex(key))})
      |> render_submit()

      refute has_element?(view, ~s([data-test="invitation-check"]))

      assert view |> element(~s([data-test="invitation-app"])) |> render() |> words() ==
               "It admits their CYFR app #{code} alone, whose check is #{check}: " <>
                 "they paste it into their app's Connect."

      link = view |> element(~s([data-test="invitation-link"])) |> render() |> text()
      assert String.starts_with?(link, @link <> "/invite#")
      refute has_element?(view, ~s([data-test="invitation-local"]))

      # Its row in the list says the one installation it admits.
      assert view
             |> element(~s(td [data-test="invitation-bound"]))
             |> render()
             |> words() ==
               "For CYFR app #{code} alone"

      code = link |> String.split("#") |> List.last()
      assert %{tunnel_key: ^key, thread_id: nil} = invitation_of(code)
      assert Link.reach(Arca.Test.SuiteBoot.instance(), hex(key)) == {:standing, nil}
    end

    test "a shared thread's invite form shows the link, and with a request shows its check " <>
           "and makes one for that installation, shown as the link",
         %{conn: conn} do
      link!(@link)
      alice = test_user()

      {:ok, thread} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          alice.user_id,
          "Link #{alice.namespace}"
        )

      key = key()
      %{code: code, check: check} = Link.code(hex(key))

      {:ok, pane, _html} =
        conn
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive,
          session: view_session(%{"thread_id" => thread.id})
        )

      pane |> element("#shared-invite") |> render_click()
      assert has_element?(pane, "#shared-invite-server-link", @link)

      # The request pasted shows the check its CYFR app shows beside it,
      # in Settings' own words, before any invitation is made; text that is
      # no request shows none.
      pane |> form("#shared-invite-form", %{"request" => "cyfr-join/1/nope"}) |> render_change()
      refute has_element?(pane, "#shared-invite-check")

      pane
      |> form("#shared-invite-form", %{"request" => Link.request(hex(key))})
      |> render_change()

      assert pane |> element("#shared-invite-check") |> render() |> words() ==
               "That request is CYFR app #{code}. Its check is #{check}. Make the link only if " <>
                 "their CYFR app shows this same check."

      assert Arca.Repo.all(from(i in Invitation, where: i.thread_id == ^thread.id)) == []

      # Closed and opened again, the form is empty, and so is its check.
      pane |> element("#shared-invite") |> render_click()
      pane |> element("#shared-invite") |> render_click()
      refute has_element?(pane, "#shared-invite-check")

      pane
      |> form("#shared-invite-form", %{"request" => Link.request(hex(key))})
      |> render_submit()

      refute has_element?(pane, "#shared-invite-check")

      assert has_element?(pane, "#shared-invite-link", @link <> "/invite#")
      refute has_element?(pane, "#shared-invite-local")

      # It says where the link goes, in Settings' own words.
      assert pane |> element("#shared-invite-link") |> render() |> words() =~
               ~r/\/invite#\S+\. They paste it into their app's Connect\.$/

      assert [%{tunnel_key: ^key}] =
               Arca.Repo.all(from(i in Invitation, where: i.thread_id == ^thread.id))

      assert Link.reach(Arca.Test.SuiteBoot.instance(), hex(key)) == {:standing, nil}
      Cyfr.Test.Sandbox.end_views()
    end

    # LiveView puts an input it locked for a change back as the page drew
    # it once the input has lost focus, so each form draws back what is
    # typed into it: text typed just before focus leaves stays whole, and
    # a refused request stays in its field beside the refusal.
    test "the invitation forms draw back what is typed, and a refused request stays in its field",
         %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      request = Link.request(hex(key()))

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings")

      for typed <- ["cyfr-jo", "cyfr-joi", "cyfr-join", request] do
        view
        |> form("#invitation-form", %{"name" => "nora", "request" => typed})
        |> render_change()

        assert field(view, "#invitation-form", "request") == typed
        assert field(view, "#invitation-form", "name") == "nora"
      end

      view
      |> form("#invitation-form", %{"name" => "nora", "request" => "cyfr-join/1/nope"})
      |> render_submit()

      assert render(view) =~ "Could not create the link"
      assert field(view, "#invitation-form", "request") == "cyfr-join/1/nope"
      assert field(view, "#invitation-form", "name") == "nora"

      # This CYFR's link has the same Copy as the invitation link.
      [copy] =
        view
        |> element(~s([data-test="invitation-server-link-copy"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      assert copy =~ "phx:clipboard"
      assert copy =~ @link

      alice = test_user()

      {:ok, thread} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          alice.user_id,
          "Link #{alice.namespace}"
        )

      {:ok, pane, _html} =
        build_conn()
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive,
          session: view_session(%{"thread_id" => thread.id})
        )

      pane |> element("#shared-invite") |> render_click()

      for typed <- ["cyfr-jo", "cyfr-joi", request] do
        pane
        |> form("#shared-invite-form", %{"name" => "nora", "request" => typed})
        |> render_change()

        assert field(pane, "#shared-invite-form", "request") == typed
        assert field(pane, "#shared-invite-form", "name") == "nora"
      end

      pane
      |> form("#shared-invite-form", %{"name" => "nora", "request" => "cyfr-join/1/nope"})
      |> render_submit()

      assert has_element?(pane, "#shared-flash-error", "No link was made")
      assert field(pane, "#shared-invite-form", "request") == "cyfr-join/1/nope"
      assert field(pane, "#shared-invite-form", "name") == "nora"
      Cyfr.Test.Sandbox.end_views()
    end

    # The link carries its pre-shared key: a pair, where no invitation is
    # made and the page offers no invite, shows none, even to the event.
    test "a pair, where no invitation is made, shows no link", %{conn: conn} do
      link!(@link)
      alice = test_user()
      bob = test_user()

      {:ok, plans} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          alice.user_id,
          "Link #{alice.namespace}"
        )

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), alice.user_id, plans.id,
          user_id: bob.user_id
        )

      for person <- [alice.user_id, bob.user_id],
          do: Sanctum.Test.People.admit!(person, Arca.Test.SuiteBoot.instance())

      {:ok, pair} =
        Sanctum.SharedThreads.pair(Arca.Test.SuiteBoot.instance(), alice.user_id, bob.user_id)

      {:ok, pane, _html} =
        conn
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive,
          session: view_session(%{"thread_id" => pair.id})
        )

      refute has_element?(pane, "#shared-invite")

      render_click(pane, "toggle_invite", %{})

      refute has_element?(pane, "#shared-invite-server-link")
      refute has_element?(pane, "#shared-invite-private")
      refute render(pane) =~ @link
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "how each installation is connected" do
    # The person's installation, recorded as an approval writes it.
    defp install!(user_id, athanor_id) do
      key = key()

      {:ok, row} =
        Arca.PairedClients.record_install(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
          %{
            user_id: user_id,
            tunnel_key: key
          }
        )

      {row, hex(key)}
    end

    defp path_of(view, scope, id),
      do: view |> element(~s([#{scope}="#{id}"] [data-test$="-path"])) |> render() |> text()

    test "Devices says each of the person's installations' path as the link service last " <>
           "reported it",
         %{conn: conn} do
      Sanctum.Test.Newcomers.directory!()
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      {direct, direct_peer} = install!(user.user_id, athanor.id)
      {relayed, relayed_peer} = install!(user.user_id, athanor.id)
      {unreported, _peer} = install!(user.user_id, athanor.id)
      link!(@link)

      :ok =
        Link.reconcile(Arca.Test.SuiteBoot.instance(), %{
          direct_peer => "direct",
          relayed_peer => "relay"
        })

      {:ok, view, _html} =
        live_isolated(conn, Host, session: view_session(%{"athanor_id" => athanor.id}))

      send(
        view.pid,
        {:prompt, %{id: "pairing-1", kind: :pairing, action: :pairing_revocation, subject: %{}}}
      )

      wait_until(
        fn ->
          has_element?(view, ~s([data-client="#{unreported.id}"] [data-test="pairing-path"]))
        end,
        2_000,
        "the installations listed"
      )

      assert path_of(view, "data-client", direct.id) == "Connected directly through the link."
      assert path_of(view, "data-client", relayed.id) == "Connected through the link's relay."
      assert path_of(view, "data-client", unreported.id) == "Not connected through the link now."
      Cyfr.Test.Sandbox.end_views()
    end

    test "the administrator's Settings lists every person's installation with its path, " <>
           "and no one else's Settings lists any",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      ada = test_user()
      :ok = record_namespace!(ada)
      ada_athanor = Sanctum.Test.People.athanor!(ada.user_id)
      {row, peer} = install!(ada.user_id, ada_athanor.id)
      link!(@link)
      :ok = Link.reconcile(Arca.Test.SuiteBoot.instance(), %{peer => "relay"})

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings")

      wait_until(
        fn -> has_element?(view, ~s([data-test="install-path"])) end,
        2_000,
        "the installations"
      )

      assert has_element?(view, ~s([data-test="install-person"]), "@" <> ada.namespace)

      assert has_element?(
               view,
               ~s([data-test="install-code"]),
               "CYFR app " <> Link.code(peer).code
             )

      assert view
             |> element(~s([data-test="install-path"][data-path="relay"]))
             |> render()
             |> text() ==
               "Connected through the link's relay."

      assert [_one] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([data-test="install-path"]))
               |> Enum.to_list()

      assert row.user_id == ada.user_id
      Cyfr.Test.Sandbox.end_views()

      {other, _html} = build_conn() |> log_in_user(ada) |> mount_athanor("/settings")
      refute has_element?(other, ~s([data-test="installs"]))
      refute render(other) =~ Link.code(peer).code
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

      {:ok, view, _html} =
        live_isolated(conn, Host, session: view_session(%{"athanor_id" => athanor.id}))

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

    # An app's request allowed here becomes the allower's own device, so the
    # panel says it is for one's own devices; the administrator, who alone
    # makes invitation links in Settings, also reads where another person's
    # way in is made.
    test "says it lets in your own devices, and tells the administrator where invitation links are made",
         %{conn: conn, view: view} do
      help = view |> element(~s([data-test="pairing-install-help"])) |> render()
      assert help =~ "This is for your own devices."
      refute help =~ "Invitation links"

      admin = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(admin.user_id)
      conn = log_in_user(conn, admin)

      {:ok, admin_view, _html} =
        live_isolated(conn, Host, session: view_session(%{"athanor_id" => seated_athanor().id}))

      send(
        admin_view.pid,
        {:prompt, %{id: "pairing-1", kind: :pairing, action: :pairing_revocation, subject: %{}}}
      )

      wait_until(
        fn -> has_element?(admin_view, ~s([data-test="pairing-install-help"])) end,
        2_000,
        "the administrator's Devices panel"
      )

      help = admin_view |> element(~s([data-test="pairing-install-help"])) |> render()
      assert help =~ "This is for your own devices."

      assert help =~
               ~r/To let another person in, make an invitation link for them in Settings, under\s+Invitation links\./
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
               Sanctum.SignIn.answer(
                 Arca.Test.SuiteBoot.instance(),
                 answer,
                 {:session, ctx.session_token_hash},
                 entry: :loopback
               )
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

      assert Link.reach(Arca.Test.SuiteBoot.instance(), peer) == {:standing, row.id}
      Cyfr.Test.Sandbox.end_views()
    end

    test "a typed code shows the check of the request it names, and Allow this installation " <>
           "allows that request",
         %{view: view, user: user, authenticator: authenticator} do
      key = key()
      peer = hex(key)
      refute Link.admit(Arca.Test.SuiteBoot.instance(), peer)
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
