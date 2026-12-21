# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsStandingTest do
  @moduledoc """
  What Settings shows follows who the person is now: an administrator whose
  mark is taken away while a page is open loses what was the
  administrators', nobody reads another person's invitation on Account, and
  the CYFR app's own session is signed out in the app.
  """

  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    admin = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(admin.user_id)
    mira = test_user()
    {:ok, row} = Sanctum.Tenancy.Users.get(instance, mira.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, row, admin.user_id)
    {:ok, thread} = Sanctum.SharedThreads.create(instance, admin.user_id, "Another thread")
    ctx = Sanctum.TestContext.session!(admin.user_id)
    {:ok, %{invitation: invitation}} = Sanctum.Invitations.create(ctx, thread.id, "uj-oren")

    %{
      conn: log_in_user(conn, mira),
      mira: mira,
      invite: invitation,
      demote: fn ->
        {:ok, _} = Sanctum.Tenancy.Users.clear_platform_admin(instance, row, admin.user_id)
        Sanctum.Notify.people_changed(instance)
      end
    }
  end

  defp recheck(view) do
    send(view.pid, CyfrWeb.ContextGuard.recheck_message())
    render(view)
    refute :sys.get_state(view.pid).socket.assigns.context.platform_admin
  end

  test "Account shows only the person's invitations after a role change", %{
    conn: conn,
    invite: invite,
    demote: demote
  } do
    {view, _} = mount_athanor(conn, "/settings/account")
    refute has_element?(view, "#invite-cyfr")
    demote.()
    recheck(view)
    refute has_element?(view, ~s(#invite-cyfr [phx-value-id="#{invite.id}"]))
  end

  test "Account shows an administrator the links they made and nobody else's", %{
    conn: conn,
    mira: mira,
    invite: invite
  } do
    ctx = Sanctum.TestContext.session!(mira.user_id)
    {:ok, %{invitation: own}} = Sanctum.Invitations.create(ctx, nil, "uj-ines")
    {view, _} = mount_athanor(conn, "/settings/account")
    assert has_element?(view, ~s(#invite-cyfr [phx-value-id="#{own.id}"]))
    refute has_element?(view, ~s(#invite-cyfr [phx-value-id="#{invite.id}"]))
  end

  test "Setup closes on losing the mark", %{conn: conn, demote: demote} do
    {view, _} = mount_athanor(conn, "/settings/setup")
    assert has_element?(view, "#setup")
    demote.()
    recheck(view)
    refute has_element?(view, "#setup")
  end

  test "The administrator notice goes on losing the mark", %{conn: conn, demote: demote} do
    {view, _} = mount_athanor(conn, "/settings/people")
    assert has_element?(view, "#administers", "You administer this CYFR.")
    demote.()
    recheck(view)
    refute has_element?(view, "#administers")
  end

  for {page, selector} <- [
        {"people", "#people-here"},
        {"memory", "#memory-use"},
        {"platform", "#host-decisions"}
      ] do
    test "#{page} closes on losing the mark", %{conn: conn, demote: demote} do
      {view, _} = mount_athanor(conn, "/settings/" <> unquote(page))
      assert has_element?(view, unquote(selector))
      demote.()
      recheck(view)
      refute has_element?(view, unquote(selector))
    end
  end

  test "System renders without template syntax", %{conn: conn} do
    {_view, html} = mount_athanor(conn, "/settings/system")
    text = html |> LazyHTML.from_fragment() |> LazyHTML.text()
    refute String.contains?(text, ~S(~H"""))
  end

  test "Letting people in sends nobody but an administrator to People" do
    conn = log_in_user(build_conn(), test_user())
    {tips, _} = mount_athanor(conn, "/tips")
    refute :sys.get_state(tips.pid).socket.assigns.context.platform_admin
    assert has_element?(tips, "#tip-people", "Anyone brings people into a thread")
    refute has_element?(tips, "#tip-people", "Server allowlist")
    refute has_element?(tips, "#tip-people-show")
  end

  test "The confirmation for signing a passkey out does not promise a lasting removal" do
    Sanctum.Test.Newcomers.directory!()
    user = test_user()
    conn = log_in_user(build_conn(), user)
    ctx = Sanctum.TestContext.session!(user.user_id, "local", seated_athanor().id)
    account = Sanctum.TestContext.account!(user.user_id)

    {:ok, key} =
      Arca.PairedClients.record_passkey(Sanctum.Context.actor(ctx), %{
        user_id: user.user_id,
        kid: Prima.Identity.Key.kid(account.authenticator.public_key),
        head: account.head
      })

    {view, _} = mount_athanor(conn, "/settings/devices")
    button = ~s([data-client="#{key.id}"] [data-test="pairing-remove"])
    assert view |> element(button) |> render() =~ ~r/>\s*Sign out this passkey here\s*</
    view |> element(button) |> render_click()
    assert has_element?(view, ~s([data-test="confirm-passkey"]))
    refute has_element?(view, "#system-layer", "until you allow it again")
    assert has_element?(view, "#system-layer-description", "It can sign in again at once.")
  end

  test "Allow again for an installation still requires a fresh request" do
    Sanctum.Test.Newcomers.directory!()
    user = test_user()
    conn = log_in_user(build_conn(), user)
    ctx = Sanctum.TestContext.session!(user.user_id, "local", seated_athanor().id)
    Sanctum.TestContext.passkey!(user.user_id)
    actor = Sanctum.Context.actor(ctx)

    {:ok, install} =
      Arca.PairedClients.record_install(actor, %{
        user_id: user.user_id,
        tunnel_key: :crypto.strong_rand_bytes(32)
      })

    {:ok, _} = Arca.PairedClients.remove(actor, install.id)
    {view, _} = mount_athanor(conn, "/settings/devices")
    view |> element(~s([data-client="#{install.id}"] button), "Allow again") |> render_click()
    assert has_element?(view, ~s([data-test="confirm-passkey"]))
    refute has_element?(view, "#system-layer", "It reaches this CYFR again.")
  end

  test "The shell keeps control of its own sign-out" do
    person = test_user()
    %{account: account, dir: dir} = Sanctum.Test.DirectoryServer.member!(person.user_id)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
    _browser = log_in_user(build_conn(), person)

    {:ok, _} =
      Sanctum.Door.Store.allow(
        Arca.Test.SuiteBoot.instance(),
        "identifier",
        account.identifier,
        nil
      )

    device = Sanctum.Test.Devices.admitted!(account, hd(account.devices))
    ctx = Cyfr.Test.ProtectedDevice.connected!(device)
    answer = Cyfr.Test.ProtectedDevice.unlocked!(ctx, device.key)
    conn = post(build_conn(), "/auth/device/complete", %{"ticket" => answer.ticket})
    assert redirected_to(conn, 302)
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    {view, _} = mount_athanor(conn, "/settings/devices", athanor)
    assert PrismWeb.DeviceUnlockController.shell?(:sys.get_state(view.pid).socket.assigns.context)
    row = ~s([data-test="session"][data-id="#{answer.session_id}"])
    # The app's own session says it is the app, never a browser.
    assert has_element?(view, row, "The CYFR app")
    assert has_element?(view, row <> ~s( [data-test="session-here"]), "this app")
    refute has_element?(view, row, "this browser")
    refute has_element?(view, row <> " button", "Sign out")

    # Account, on the same screen, offers no Sign out of the page's own.
    {account_page, _} = mount_athanor(conn, "/settings/account", athanor)
    refute has_element?(account_page, "#settings-sign-out")
    refute has_element?(account_page, "#account-sign-out")
  end
end
