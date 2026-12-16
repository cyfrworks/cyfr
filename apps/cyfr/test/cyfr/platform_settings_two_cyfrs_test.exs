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
  private address, as a hosting machine's CYFRs, can have no link, and its
  invitation forms say so where A's tell how to send its link.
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

  test "B's Settings page does not refresh on A's change, and refreshes on its own",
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
    # page is in its mailbox; `render/1` is served after it.
    assert revision!(view_a) == revision + 1
    assert view_a |> element("tbody tr", @key) |> render() =~ "77"
    assert revision!(view_b) == revision
    refute view_b |> element("tbody tr", @key) |> render() =~ "77"

    {:ok, _} = Cyfr.Platform.Settings.set(context(b), @key, "55", revision: quiet)

    assert revision!(view_b) == quiet + 1
    assert view_b |> element("tbody tr", @key) |> render() =~ "55"
    assert revision!(view_a) == revision + 1
  end

  test "B, which can have no link, says its invitation links open in a browser and people come in from one; A's read as today",
       %{a: a, b: b} do
    no_link = "An invitation link made here opens in a browser, at this CYFR's address."

    view_b = settings_page!(:b, b, "people")
    assert has_element?(view_b, ~s([data-test="invitation-no-link"]), no_link)
    refute has_element?(view_b, ~s([data-test="invitation-private"]))
    refute has_element?(view_b, ~s([data-test="invitation-server-link-none"]))

    setup_b = settings_page!(:b, b, "setup")

    assert has_element?(
             setup_b,
             ~s([data-test="setup-reach-how"]),
             "People come in from a browser at its browser address, where an invitation link opens."
           )

    refute has_element?(setup_b, ~s([data-test="setup-reach-how"]), "by this CYFR's link")
    refute has_element?(setup_b, ~s([data-test="setup-reach-how"]), "not connected")

    # A thread's invitation form at B says the same.
    {:ok, thread} = Sanctum.SharedThreads.create(b, Arca.Test.Actor.owner_id(), "Plans")
    pane = thread_pane!(:b, b, thread.id)
    render_click(pane, "toggle_invite", %{})
    assert has_element?(pane, "#shared-invite-no-link", no_link)
    refute has_element?(pane, "#shared-invite-private")

    # The control: A, which has a private address, tells how to send its
    # link, not yet connected here.
    view_a = settings_page!(:a, a, "people")
    assert has_element?(view_a, ~s([data-test="invitation-private"]), "send them this")

    assert has_element?(
             view_a,
             ~s([data-test="invitation-server-link-none"]),
             "This CYFR's link is not connected yet."
           )

    refute has_element?(view_a, ~s([data-test="invitation-no-link"]))
    assert has_element?(view_a, "#invite-cyfr")
    refute has_element?(view_a, "#invite-cyfr", no_link)
    assert :a |> settings_page!(a, "setup") |> has_element?(~s([data-test="setup-reach-how"]))
  end

  test "Settings' invitation form at B, which can have no link, asks for no CYFR app's request; A's does",
       %{a: a, b: b} do
    view_b = settings_page!(:b, b, "people")
    assert has_element?(view_b, ~s(#invitation-form input[name="name"]))
    refute has_element?(view_b, ~s(#invitation-form input[name="request"]))
    refute render(view_b) =~ "Their CYFR app&#39;s request"

    view_a = settings_page!(:a, a, "people")
    assert has_element?(view_a, ~s(#invitation-form input[name="request"]))
  end

  test "a thread's invitation form at B, which can have no link, asks for no CYFR app's request; A's does",
       %{a: a, b: b} do
    {:ok, at_b} = Sanctum.SharedThreads.create(b, Arca.Test.Actor.owner_id(), "Plans")
    pane_b = thread_pane!(:b, b, at_b.id)
    render_click(pane_b, "toggle_invite", %{})
    assert has_element?(pane_b, ~s(#shared-invite-form input[name="name"]))
    refute has_element?(pane_b, ~s(#shared-invite-form input[name="request"]))

    {:ok, at_a} = Sanctum.SharedThreads.create(a, Arca.Test.Actor.owner_id(), "Plans")
    pane_a = thread_pane!(:a, a, at_a.id)
    render_click(pane_a, "toggle_invite", %{})
    assert has_element?(pane_a, ~s(#shared-invite-form input[name="request"]))
  end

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

  defp revision!(view) do
    text = view |> element("#settings-revision") |> render()
    [_, revision] = Regex.run(~r/Store revision (\d+)/, text)
    String.to_integer(revision)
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
