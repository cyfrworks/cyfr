# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LinkScreensTest do
  @moduledoc """
  The screens of the link's device list. Settings' invitation form and a
  shared thread's invite form make an invitation for the @name typed or
  for anyone, and show it once as this server's link with its QR code,
  Copy link, Save QR code and a Copy QR code the page's script shows, and
  until when and for whom it works; Settings lists it by whom it is for.
  Each form draws back what is typed, a refused name too, and a thread
  where no invitation is made shows no link. The Devices panel allows an installation: a pasted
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

  describe "an invitation" do
    test "Settings' form makes one for the @name typed, shown once as this CYFR's link with " <>
           "its QR code and its controls, and lists it by whom it is for",
         %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      refute has_element?(view, ~s(#invitation-form input[name="request"]))

      assert view |> element("#invitation-form") |> render() |> words() =~
               "With an @name, only that person can use the link. Leave it empty and the first " <>
                 "person to open it gets in."

      view |> form("#invitation-form", %{"name" => "@ada"}) |> render_submit()

      assert view |> element(~s([data-test="invitation-for"])) |> render() |> words() ==
               "Send this to @ada"

      terms = view |> element(~s([data-test="invitation-terms"])) |> render() |> words()
      assert terms =~ ~r/^It works once, until .+, and only for @ada\.$/

      assert view |> element(~s([data-test="invitation-how"])) |> render() |> words() ==
               "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link."

      # With no browser address there is one way, and no choice.
      refute has_element?(view, ~s([data-test="invitation-ways"]))

      link = view |> element(~s([data-test="invitation-link"])) |> render() |> text()
      assert String.starts_with?(link, @link <> "/invite#")
      assert has_element?(view, ~s([data-test="invitation-qr"] svg))
      # Marked as what the script answers on: copied, or could not copy.
      copy = ~s(button[data-copy][data-test="invitation-copy"])
      assert has_element?(view, copy <> " [data-copy-label]", "Copy link")
      assert has_element?(view, copy <> ~s( [data-copy-said][role="status"]))
      save = ~s(button[data-copy][data-test="invitation-save-qr"])
      assert has_element?(view, save <> " [data-copy-label]", "Save QR code")
      assert has_element?(view, save <> ~s( [data-copy-said][role="status"]))

      # Copy QR code is the page's script's to show, where the browser can.
      assert has_element?(
               view,
               ~s(button[data-copy][data-test="invitation-copy-qr"].hidden [data-copy-label]),
               "Copy QR code"
             )

      refute has_element?(view, ~s([data-test="invitation-local"]))

      [copy] =
        view
        |> element(~s([data-test="invitation-copy"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      assert copy =~ "phx:clipboard" and copy =~ link

      assert view |> element(~s(#invited [data-test="invitation-name"])) |> render() |> words() ==
               "@ada"

      code = link |> String.split("#") |> List.last()
      assert %{tunnel_key: nil, thread_id: nil, name: "ada"} = invitation_of(code)
    end

    test "with a browser address beside the link, the box offers a browser's and the CYFR " <>
           "app's, the browser's first and chosen, each its own link, code and buttons, one code",
         %{conn: conn} do
      link!(@link)
      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://cyfr.tail1234.ts.net"})
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      view |> form("#invitation-form", %{"name" => ""}) |> render_submit()

      assert [{"browser", "true", "For a browser or phone"}, {"app", "false", "For the CYFR app"}] =
               view
               |> element(~s([data-test="invitation-ways"][role="radiogroup"]))
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([role="radio"]))
               |> Enum.map(fn radio ->
                 {hd(LazyHTML.attribute(radio, "data-way")),
                  hd(LazyHTML.attribute(radio, "aria-checked")), words(LazyHTML.text(radio))}
               end)

      app = view |> element(~s([data-test="invitation-link"])) |> render() |> text()
      browser = view |> element(~s([data-test="invitation-browser-link"])) |> render() |> text()
      assert String.starts_with?(app, @link <> "/invite#")
      assert String.starts_with?(browser, "https://cyfr.tail1234.ts.net/invite#")
      assert List.last(String.split(app, "#")) == List.last(String.split(browser, "#"))

      # The browser's panel shows, with its own code, sentence and buttons;
      # the app's is hidden until chosen.
      refute has_element?(view, ~s([data-qr-panel][data-way="browser"].hidden))
      assert has_element?(view, ~s([data-qr-panel][data-way="app"].hidden))
      assert has_element?(view, ~s([data-test="invitation-browser-qr"] svg))

      assert view |> element(~s([data-test="invitation-browser-how"])) |> render() |> words() ==
               "It opens in a browser: scan this code with a phone's camera, or send the link."

      [copy] =
        view
        |> element(~s([data-test="invitation-browser-copy"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      assert copy =~ browser
      assert has_element?(view, ~s([data-test="invitation-browser-save-qr"]), "Save QR code")

      # Choosing shows that one's panel and checks its radio, the other's hidden.
      [choose] =
        view
        |> element(~s([data-test="invitation-way"][data-way="app"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("phx-click")

      [show] = Regex.run(~r/\["show",\{[^}]*\}/, choose)
      assert show =~ ~r/"to":"#invitation-new-[^"]+-app"/
      # Its panel keeps its layout, the code beside its text: a flex row.
      assert show =~ ~s("display":"flex")
      assert choose =~ ~r/\["hide",\{"to":"#invitation-new-[^"]+-browser"/
    end

    test "Settings tells the inviter when nobody has the @name yet", %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      Sanctum.Test.RegistryStub.handles!(%{})

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      view |> form("#invitation-form", %{"name" => "nobody-yet"}) |> render_submit()

      assert view |> element(~s([data-test="invitation-unheld"])) |> render() |> words() ==
               "Nobody has @nobody-yet yet. Ask them to get that @name first, then use the link."
    end

    test "a shared thread's invite form makes one naming the thread, shown as the link with " <>
           "its QR code",
         %{conn: conn} do
      link!(@link)
      alice = test_user()

      {:ok, thread} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          alice.user_id,
          "Link #{alice.namespace}"
        )

      {:ok, pane, _html} =
        conn
        |> log_in_user(alice)
        |> live_isolated(PrismWeb.SharedThreadLive,
          session: view_session(%{"thread_id" => thread.id})
        )

      pane |> element("#shared-invite") |> render_click()
      refute has_element?(pane, ~s(#shared-invite-form input[name="request"]))
      pane |> form("#shared-invite-form", %{"name" => ""}) |> render_submit()

      assert has_element?(
               pane,
               ~s(#shared-invite-link [data-test="invitation-link"]),
               @link <> "/invite#"
             )

      assert has_element?(pane, ~s(#shared-invite-link [data-test="invitation-qr"] svg))

      assert pane
             |> element(~s(#shared-invite-link [data-test="invitation-for"]))
             |> render()
             |> words() ==
               "Send this to the person you invite"

      assert pane
             |> element(~s(#shared-invite-link [data-test="invitation-terms"]))
             |> render()
             |> words() =~
               ", for the first person to open it."

      assert [%{tunnel_key: nil, name: nil}] =
               Arca.Repo.all(from(i in Invitation, where: i.thread_id == ^thread.id))

      Cyfr.Test.Sandbox.end_views()
    end

    # LiveView puts an input it locked for a change back as the page drew
    # it once the input has lost focus, so each form draws back what is
    # typed into it: text typed just before focus leaves stays whole, and
    # a refused name stays in its field beside the refusal.
    test "the invitation forms draw back what is typed, and a refused name stays in its field",
         %{conn: conn} do
      link!(@link)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

      for typed <- ["n", "no", "nor", "nora"] do
        view |> form("#invitation-form", %{"name" => typed}) |> render_change()
        assert field(view, "#invitation-form", "name") == typed
      end

      view |> form("#invitation-form", %{"name" => "Not A Name"}) |> render_submit()

      # The refusal stands under the field it is about, and nowhere else;
      # it goes as the field is changed.
      assert has_element?(
               view,
               "#invitation-form #invitation-name-0-refusal[role=alert]",
               "Could not create the link"
             )

      refute has_element?(view, "#flash-error")
      assert field(view, "#invitation-form", "name") == "Not A Name"
      view |> form("#invitation-form", %{"name" => "nora"}) |> render_change()
      refute has_element?(view, "#invitation-form [data-refusal]")
      view |> form("#invitation-form", %{"name" => "Not A Name"}) |> render_change()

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

      for typed <- ["n", "no", "nora"] do
        pane |> form("#shared-invite-form", %{"name" => typed}) |> render_change()
        assert field(pane, "#shared-invite-form", "name") == typed
      end

      pane |> form("#shared-invite-form", %{"name" => "Not A Name"}) |> render_submit()

      assert has_element?(pane, "#shared-flash-error", "No link was made")
      assert field(pane, "#shared-invite-form", "name") == "Not A Name"
      Cyfr.Test.Sandbox.end_views()
    end

    # A pair, where no invitation is made, offers no invite, even to the
    # event.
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

      {view, _html} = mount_athanor(conn, "/settings/devices")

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

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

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

      {other, _html} = build_conn() |> log_in_user(ada) |> mount_athanor("/settings/people")
      refute has_element?(other, ~s([data-test="installs"]))
      refute render(other) =~ Link.code(peer).code
      Cyfr.Test.Sandbox.end_views()
    end

    # The list is of the people who are in: someone removed leaves it at
    # once, on the page that removed them and on every administrator's.
    test "a person removed leaves the administrator's list of installations at once",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      Sanctum.Test.People.admit!(ops.user_id)
      ada = test_user()
      :ok = record_namespace!(ada)
      Sanctum.Test.People.admit!(ada.user_id)
      ada_athanor = Sanctum.Test.People.athanor!(ada.user_id)
      {_row, peer} = install!(ada.user_id, ada_athanor.id)
      link!(@link)
      :ok = Link.reconcile(Arca.Test.SuiteBoot.instance(), %{peer => "relay"})

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

      wait_until(
        fn -> has_element?(view, ~s([data-test="install-person"]), "@" <> ada.namespace) end,
        2_000,
        "ada's installation"
      )

      row = ~s([data-test="person"][data-id="#{ada.user_id}"])
      view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
      view |> element(row <> ~s( [data-test="person-remove"])) |> render_click()
      answer_ask(view)

      refute has_element?(view, ~s([data-test="install-person"]), "@" <> ada.namespace)
      refute render(view) =~ Link.code(peer).code
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the Devices panel" do
    setup %{conn: conn} do
      Sanctum.Test.Newcomers.directory!()
      user = test_user()
      # Admitted by the door, as every person an admission makes is: an
      # installation stands only while the door admits its person.
      Sanctum.Test.People.admit!(user.user_id)
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      authenticator = Sanctum.TestContext.passkey!(user.user_id)

      {view, _html} = mount_athanor(conn, "/settings/devices")

      wait_until(
        fn ->
          has_element?(view, ~s([data-test="pairing-install"]))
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
      refute help =~ "invitation link"

      admin = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(admin.user_id)
      conn = log_in_user(conn, admin)

      {admin_view, _html} = mount_athanor(conn, "/settings/devices")

      wait_until(
        fn -> has_element?(admin_view, ~s([data-test="pairing-install-help"])) end,
        2_000,
        "the administrator's Devices panel"
      )

      help = admin_view |> element(~s([data-test="pairing-install-help"])) |> render()
      assert help =~ "This is for your own devices."

      assert String.replace(text(help), ~r{\s+}, " ") =~
               "To let another person in, make an invitation link for them on the People page."

      assert help =~ ~r{href="[^"]*/settings/people"}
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
        fn -> has_element?(view, ~s([data-test="device-name"]), "CYFR app " <> code) end,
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
               ~s([data-details-of="#{row.id}"] [data-test="pairing-reach"]),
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
