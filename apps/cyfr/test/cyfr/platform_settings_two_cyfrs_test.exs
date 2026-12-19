# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.PlatformSettingsTwoCyfrsTest do
  @moduledoc """
  Settings per CYFR. B is opened beside A and seeded with A's local ids
  (`Cyfr.Test.Instances`): the same administrator, athanor and setting
  keys, and both stores begin each case at one revision, so a change of
  A's that reached B would read as a change of B's own. An administrator's
  change at A is written, listed and announced at A alone; B's store, its
  listing and its Settings page do not move with it, and each CYFR's own
  change still reaches its own page. B, whose description names no
  private address, as a hosting machine's CYFRs, can have no link: its
  invitations are its browser address's links, where A's are its own link.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import CyfrWeb.ConnCase, only: [at: 2]

  alias Arca.PlatformSettings, as: Store
  alias Cyfr.Bus.SettingsChanged
  alias Cyfr.Test.Instances

  @endpoint CyfrWeb.Endpoint

  @session_key CyfrWeb.ContextGuard.session_key()

  # A rostered setting no environment of the suite pins, shown on the page.
  @key "frame_invocation_max"

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup tags do
    Instances.checkout!(tags)
    Instances.route_hosts!()
    a = Instances.a()
    b = Instances.b()
    level!(a, b)
    %{a: a, b: b}
  end

  test "A's change is written, listed and announced at A alone: B's store, listing and topic do not move",
       %{a: a, b: b} do
    {:ok, %{revision: revision} = listed_b} = Cyfr.Platform.Settings.list(b)
    assert {:ok, %{revision: ^revision}} = Cyfr.Platform.Settings.list(a)

    :ok = Cyfr.Bus.subscribe_global(b, Cyfr.Bus.settings_changed())

    # Through the tool, as the console and the CLI change a setting.
    assert {:ok, %{key: @key, value: 77, revision: written}} =
             call(context(a), %{
               "action" => "set",
               "key" => @key,
               "value" => "77",
               "revision" => revision
             })

    assert written == revision + 1

    assert {:ok, %{revision: ^written, settings: settings_a}} =
             call(context(a), %{"action" => "list"})

    assert %{value: 77, source: "administrator"} = setting(settings_a)

    # B: no row, the same listing at the same revision, and nothing heard.
    assert Store.get(b, @key) == {:error, :not_found}
    assert {:ok, ^listed_b} = Cyfr.Platform.Settings.list(b)
    assert {:ok, %{revision: ^revision}} = call(context(b), %{"action" => "list"})
    refute_received %SettingsChanged{}

    # The control: B's own change is heard on B's topic, naming B.
    assert {:ok, %{revision: ^written}} =
             call(context(b), %{
               "action" => "set",
               "key" => @key,
               "value" => "55",
               "revision" => revision
             })

    assert_received %SettingsChanged{instance: ^b, setting: @key, revision: ^written}
    assert {:ok, %{value: 77}} = Store.get(a, @key)
  end

  test "B's Settings page hears nothing of A's change, and is told of its own CYFR's",
       %{a: a, b: b} do
    view_a = settings_page!(:a, a, "platform")
    view_b = settings_page!(:b, b, "platform")
    {:ok, %{revision: revision}} = Store.all(b)
    assert revision!(view_b) == revision

    # A write to B's store that nothing announces: a page of B that read
    # its listing again would show it.
    {:ok, quiet} = Store.put(b, "device_label", "quiet", revision, "test")

    {:ok, _} = Cyfr.Platform.Settings.set(context(a), @key, "77")

    # The broadcast is sent before `set/4` answers, so a message to either
    # page is in its mailbox; `render/1` is served after it. A's page is
    # told of the change at A; its form stays as it was read, and reads
    # again when asked to. B's page hears nothing.
    at_a = revision!(view_a)
    assert has_element?(view_a, ~s([data-test="settings-elsewhere"]))
    refute has_element?(view_a, "input#setting-#{@key}[value='77']")
    view_a |> element(~s([data-test="settings-read"])) |> render_click()
    assert revision!(view_a) == at_a + 1
    assert has_element?(view_a, "input#setting-#{@key}[value='77']")
    assert revision!(view_b) == revision
    refute has_element?(view_b, ~s([data-test="settings-elsewhere"]))
    refute has_element?(view_b, "input#setting-#{@key}[value='77']")

    {:ok, _} = Cyfr.Platform.Settings.set(context(b), @key, "55", revision: quiet)

    assert has_element?(view_b, ~s([data-test="settings-elsewhere"]))
    assert revision!(view_b) == revision
    view_b |> element(~s([data-test="settings-read"])) |> render_click()
    assert revision!(view_b) == quiet + 1
    assert has_element?(view_b, "input#setting-#{@key}[value='55']")
    refute has_element?(view_a, ~s([data-test="settings-elsewhere"]))
  end

  test "B, which can have no link, makes its invitation as its browser address's link and says " <>
         "people come in from a browser; A makes its own as its link",
       %{a: a, b: b} do
    :ok = Sanctum.Link.channel_open(a, "cyfr://link/1/4000/two-cyfrs-a")

    view_b = settings_page!(:b, b, "people")
    view_b |> form("#invitation-form", %{"name" => ""}) |> render_submit()
    link_b = view_b |> element(~s([data-test="invitation-link"])) |> render() |> link_text()
    assert String.starts_with?(link_b, Sanctum.browser_address(b) <> "/invite#")

    assert view_b |> element(~s([data-test="invitation-how"])) |> render() =~
             "It opens in a browser"

    setup_b = settings_page!(:b, b, "setup")

    assert has_element?(
             setup_b,
             ~s([data-test="setup-reach-how"]),
             "People open it in a browser at its address."
           )

    refute has_element?(setup_b, ~s([data-test="setup-reach-how"]), "CYFR app")
    refute has_element?(setup_b, ~s([data-test="setup-reach-how"]), "not connected")

    # A thread's invitation at B is its browser address's too.
    {:ok, thread} = Sanctum.SharedThreads.create(b, Arca.Test.Actor.owner_id(), "Plans")
    pane = thread_pane!(:b, b, thread.id)
    render_click(pane, "toggle_invite", %{})
    pane |> form("#shared-invite-form", %{"name" => ""}) |> render_submit()

    assert pane
           |> element(~s(#shared-invite-link [data-test="invitation-link"]))
           |> render()
           |> link_text()
           |> String.starts_with?(Sanctum.browser_address(b) <> "/invite#")

    # The control: A's is A's own link, never B's.
    view_a = settings_page!(:a, a, "people")
    view_a |> form("#invitation-form", %{"name" => ""}) |> render_submit()
    link_a = view_a |> element(~s([data-test="invitation-link"])) |> render() |> link_text()
    assert String.starts_with?(link_a, "cyfr://link/1/4000/two-cyfrs-a/invite#")
    assert :a |> settings_page!(a, "setup") |> has_element?(~s([data-test="setup-reach-how"]))
  end

  defp link_text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  # Both stores at one revision, the higher, by writes to the lower that
  # change no setting: B is seeded beside a suite's file that has
  # already been written.
  defp level!(a, b) do
    {:ok, %{revision: at_a}} = Store.all(a)
    {:ok, %{revision: at_b}} = Store.all(b)

    {lower, from, to} = if at_a < at_b, do: {a, at_a, at_b}, else: {b, at_b, at_a}

    for revision <- from..(to - 1)//1 do
      {:ok, _} = Store.delete(lower, @key, revision)
    end

    :ok
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("settings", ctx, args)

  defp setting(settings), do: Enum.find(settings, &(&1.key == @key))

  # An administrator of `instance`, under the same user id at A and B.
  defp context(instance) do
    Sanctum.Context.build(
      instance: instance,
      user_id: Arca.Test.Actor.owner_id(),
      athanor_id: Sanctum.TestContext.athanor_id(),
      provider: "local",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      platform_admin: true,
      via: :screen
    )
  end

  # The seeded athanor's owner, an administrator of `instance` signed in
  # at its host, on the page `page` of that athanor's Settings.
  defp settings_page!(side, instance, page) do
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(instance, Sanctum.TestContext.athanor_id())
    path = PrismWeb.Focus.path(Sanctum.Tenancy.Athanors.route_slug(athanor), "/settings/" <> page)
    {:ok, view, _html} = side |> signed_in!(instance) |> live(path)

    # The page paints, then loads: the listing is read once `:load` is served.
    PrismWeb.ConnCase.settled_render(view)
    view
  end

  # The owner's pane of the shared thread `id` at `instance`, as Chat
  # holds it: mounted on its own, past the ingress that admits the CYFR.
  defp thread_pane!(side, instance, id) do
    {:ok, pane, _html} =
      side
      |> signed_in!(instance)
      |> CyfrWeb.Ingress.put_instance(instance)
      |> live_isolated(PrismWeb.SharedThreadLive,
        session: Map.put(CyfrWeb.ContextGuard.view_session(instance), "thread_id", id)
      )

    pane
  end

  # A conn at `side`'s host holding the seeded athanor's owner's session,
  # an administrator of `instance`.
  defp signed_in!(side, instance) do
    id = Arca.Test.Actor.owner_id()
    person!(instance, id)

    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: id,
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, address(side, instance))

    side
    |> conn()
    |> Plug.Test.init_test_session(%{@session_key => token, instance: instance.id})
  end

  # A is the suite's CYFR, which answers on the loopback listener at its
  # private address; B answers at its host on the proxy listener.
  defp conn(:a), do: Sanctum.ClientIp.put_ingress(build_conn(), :loopback)
  defp conn(:b), do: at(build_conn(), :b)

  defp address(:a, a), do: Sanctum.private_address(a)
  defp address(:b, _b), do: Instances.origin(:b)

  # The store revision the page read its form at and writes against, which
  # it holds: `render/1` first, so what it was sent has been served.
  defp revision!(view) do
    render(view)
    :sys.get_state(view.pid).socket.assigns.settings_revision
  end

  # The person `id` in `instance`'s file with their account's identity
  # row and the administrator's mark.
  defp person!(instance, id) do
    now = DateTime.utc_now()

    Arca.Instance.bind(instance, fn ->
      case Sanctum.Tenancy.Users.get(instance, id) do
        {:ok, _person} ->
          :ok

        {:error, :not_found} ->
          {:ok, _person} =
            Arca.Test.People.mint(Prima.Actor.system(instance), %{
              id: id,
              namespace: Sanctum.TestContext.local().namespace,
              prefs: "{}",
              first_seen_at: now,
              last_seen_at: now,
              created_at: now,
              updated_at: now
            })
      end

      _account = Sanctum.TestContext.account!(id, instance: instance)

      Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^id),
        set: [platform_admin_at: now]
      )
    end)

    :ok
  end
end
