# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.ContextGuardTest do
  @moduledoc """
  A console context is held to its standing on every action, not only at
  mount (`CyfrWeb.ContextGuard`).

  Most cases here revoke by writing the rows directly — no announcement,
  no memo drop — which is the delivery a peer can miss. With the freshness
  bound at zero every action revalidates, so what the case then attempts
  is refused on the store's word alone.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query

  alias CyfrWeb.ContextGuard
  alias Phoenix.LiveView.Socket
  alias Sanctum.{Caller, Context}

  @sanctum_keys [:caller_memo_ttl_ms]

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup do
    prev = Map.new(@sanctum_keys, &{&1, Application.get_env(:sanctum, &1)})

    on_exit(fn ->
      Arca.Cache.delete_match(Arca.Cache.Keys.match_established(instance(), :_))

      for {key, value} <- prev do
        if is_nil(value),
          do: Application.delete_env(:sanctum, key),
          else: Application.put_env(:sanctum, key, value)
      end
    end)

    :ok
  end

  # The caller bound: the establish memo's TTL and the freshness bound
  # alike. The suite runs at 0, where every action revalidates.
  defp bound!(ms), do: Application.put_env(:sanctum, :caller_memo_ttl_ms, ms)

  defp signed_in(conn, user, opts \\ []) do
    conn = log_in_user(conn, user, opts)
    token = Plug.Conn.get_session(conn, session_key())
    {conn, token, Sanctum.Session.token_hash(token)}
  end

  defp delete_session!(hash),
    do: Arca.Repo.delete_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))

  defp expire_session!(hash) do
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
      set: [expires_at: past]
    )
  end

  defp clear_admin_mark!(user_id) do
    Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^user_id),
      set: [platform_admin_at: nil]
    )
  end

  defp archive_row!(athanor_id),
    do:
      Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id),
        set: [status: "archived"]
      )

  # A person identifier the door would allow, so a refusal is the
  # revocation's and never the value's.
  defp identifier(label),
    do: "per_" <> Prima.Digest.sha256_hex("#{label}-#{System.unique_integer([:positive])}")

  defp door_has?(value),
    do: Enum.any?(elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1), &(&1.value == value))

  defp operator!(conn) do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {conn, token, hash} = signed_in(conn, ops)
    {ops, conn, token, hash}
  end

  describe "the operator's door, after a revocation nobody heard" do
    test "a captured context and a mounted /settings are both refused, and nothing is written",
         %{conn: conn} do
      {_ops, conn, token, hash} = operator!(conn)
      {:ok, captured} = Caller.establish(instance(), token, entry: :loopback, via: :screen)
      assert captured.platform_admin

      {view, html} = mount_athanor(conn, "/settings/people")
      assert html =~ "Server allowlist"

      # The mark and the session go with no announcement, and the memo's
      # bound has passed.
      clear_admin_mark!(captured.user_id)
      delete_session!(hash)
      bound!(0)

      identifier = identifier("never")

      assert {:error, _refused} =
               PrismWeb.Ops.call_tool(captured, "door.allow", %{"value" => identifier})

      assert {:error, {:redirect, %{to: "/login"}}} =
               render_click(view, "door_allow", %{"door" => identifier})

      refute door_has?(identifier)
    end

    test "the mark alone withdrawn: the refreshed context carries no capability to act on",
         %{conn: conn} do
      {_ops, conn, _token, _hash} = operator!(conn)
      {view, _html} = mount_athanor(conn, "/settings/people")
      ctx = :sys.get_state(view.pid).socket.assigns.context

      clear_admin_mark!(ctx.user_id)
      bound!(0)

      identifier = identifier("not-now")
      render_click(view, "door_allow", %{"door" => identifier})

      refute door_has?(identifier)
      refute :sys.get_state(view.pid).socket.assigns.context.platform_admin
      refute render(view) =~ "Server allowlist"
    end
  end

  describe "a connected mount" do
    test "subscribes before it revalidates: a revocation after authentication and before subscription is read",
         %{conn: conn} do
      # The establish memo holds this session: mount authentication will
      # be answered from it, as if the revocation came after it.
      bound!(60_000)
      {conn, token, hash} = signed_in(conn, test_user())
      {:ok, _} = Caller.establish(instance(), token, entry: :loopback, via: :screen)

      delete_session!(hash)

      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, athanor_path("/settings"))
    end

    # A test of the guard: a page whose session the notice does not name
    # is refused when it finds its session gone, and told only that its
    # sign-in ended.
    test "a page whose session the notice does not name reads only that its sign-in ended",
         %{conn: conn} do
      user = test_user()
      {_conn, _token, named} = signed_in(conn, user)
      {other_conn, _token, other} = signed_in(build_conn(), user)
      {view, _html} = mount_athanor(other_conn, "/settings")

      delete_session!(named)
      delete_session!(other)
      :ok = Sanctum.Session.announce_revoked(instance(), user.user_id, [named], :signed_out)

      assert assert_redirect(view, "/login", 2_000) ==
               %{"error" => "Your sign-in ended. Sign in again to go on."}
    end

    # A test of the guard: of two pages of one person whose sessions are
    # both gone, the one the notice names reads its reason, the other
    # only that its sign-in ended.
    test "a page the notice names reads its reason; one it does not reads only that it ended",
         %{conn: conn} do
      user = test_user()
      {gone_conn, _token, gone} = signed_in(conn, user)
      {denied_conn, _token, _denied} = signed_in(build_conn(), user)
      {gone_view, _html} = mount_athanor(gone_conn, "/settings")
      {denied_view, _html} = mount_athanor(denied_conn, "/settings")

      delete_session!(gone)
      assert {:ok, 1} = Sanctum.Session.revoke_all_for_user(instance(), user.user_id)

      assert assert_redirect(denied_view, "/login", 2_000) ==
               %{"error" => "Your access to this CYFR was removed, so you were signed out."}

      assert assert_redirect(gone_view, "/login", 2_000) ==
               %{"error" => "Your sign-in ended. Sign in again to go on."}
    end
  end

  # A person-wide revocation names exactly the sessions its delete
  # removed: the deleting statement answers their keys, and nothing reads
  # the person's sessions before it, so nothing can come between a read
  # and the delete. The revoking process's calls of the store's delete and
  # read are traced around the production revoke.
  describe "revoke_all_for_user/1" do
    test "announces exactly the keys its delete returned, reading none before it",
         %{conn: conn} do
      user = test_user()
      {a_conn, _token, a} = signed_in(conn, user)
      {b_conn, _token, b} = signed_in(build_conn(), user)
      {a_view, _html} = mount_athanor(a_conn, "/settings")
      {b_view, _html} = mount_athanor(b_conn, "/settings")
      Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.sessions())

      {result, calls} =
        storage_calls(fn -> Sanctum.Session.revoke_all_for_user(instance(), user.user_id) end)

      assert result == {:ok, 2}

      # The delete is the first of the two, and nothing read the person's
      # sessions before it.
      assert [{:call, :delete_by_user} | _] = calls
      refute {:call, :hashes_by_user} in calls

      [{:ok, %{hashes: deleted, live: 2}}] =
        for {:return, :delete_by_user, answer} <- calls, do: answer

      assert Enum.sort(deleted) == Enum.sort([a, b])

      assert_receive %Cyfr.Bus.Session{kind: :revoked, reason: :denied, session_keys: announced}
      assert announced == deleted

      for view <- [a_view, b_view] do
        assert assert_redirect(view, "/login", 2_000) ==
                 %{"error" => "Your access to this CYFR was removed, so you were signed out."}
      end
    end

    # This process's calls of the session store's delete and read while
    # `fun` runs, in order: `{:call, name}` and `{:return, name, answer}`,
    # collected by a tracer of their own.
    defp storage_calls(fun) do
      test = self()

      mfas = [
        {Arca.SessionStorage, :delete_by_user, 2},
        {Arca.SessionStorage, :hashes_by_user, 2}
      ]

      collector = spawn_link(fn -> collect(test, []) end)

      on_exit(fn -> for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:global]) end)

      # A pattern applies only to a loaded module, so it is loaded first,
      # and one that matched nothing fails here rather than tracing nothing.
      Code.ensure_loaded!(Arca.SessionStorage)

      for mfa <- mfas do
        assert :erlang.trace_pattern(mfa, [{:_, [], [{:return_trace}]}], [:global]) == 1
      end

      :erlang.trace(test, true, [:call, {:tracer, collector}])

      answer =
        try do
          fun.()
        after
          :erlang.trace(test, false, [:call])
        end

      delivered = :erlang.trace_delivered(test)
      assert_receive {:trace_delivered, ^test, ^delivered}, 5_000
      send(collector, {:done, delivered})
      assert_receive {:collected, ^delivered, calls}, 5_000
      {answer, calls}
    end

    defp collect(test, calls) do
      receive do
        {:trace, ^test, :call, {Arca.SessionStorage, name, _args}} ->
          collect(test, [{:call, name} | calls])

        {:trace, ^test, :return_from, {Arca.SessionStorage, name, _arity}, answer} ->
          collect(test, [{:return, name, answer} | calls])

        {:done, ref} ->
          send(test, {:collected, ref, Enum.reverse(calls)})
      end
    end
  end

  # A retirement's announcement says why; a page whose own session it
  # ended sends its person to sign in and says so there, and a page whose
  # session stands says nothing.
  describe "a page whose session a retirement ended" do
    for {why, sentence} <- [
          denied: "Your access to this CYFR was removed, so you were signed out.",
          device_removed: "This device was removed from your account, so its sign-in ended.",
          signed_out: "This sign-in was ended. Sign in again to go on."
        ] do
      test "is sent to sign in and told why: #{why}", %{conn: conn} do
        user = test_user()
        {conn, _token, hash} = signed_in(conn, user)
        {view, _html} = mount_athanor(conn, "/settings")

        delete_session!(hash)
        :ok = Sanctum.Session.announce_revoked(instance(), user.user_id, [hash], unquote(why))

        assert assert_redirect(view, "/login", 2_000) == %{"error" => unquote(sentence)}
      end
    end

    # The notice names the sessions it retired: a page whose session went
    # another way, here expired unannounced, does not take that reason.
    test "a page whose session expired unannounced, when another is removed, is told only that it ended",
         %{conn: conn} do
      user = test_user()
      {a_conn, _token, a} = signed_in(conn, user)
      {_b_conn, _token, b} = signed_in(build_conn(), user)
      {view, _html} = mount_athanor(a_conn, "/settings")

      expire_session!(a)
      delete_session!(b)
      :ok = Sanctum.Session.announce_revoked(instance(), user.user_id, [b], :device_removed)

      assert assert_redirect(view, "/login", 2_000) ==
               %{"error" => "Your sign-in ended. Sign in again to go on."}
    end

    # The page acts before any announcement reaches it, as a page whose
    # own action removed the device it signed in with does.
    test "a page that finds its session gone on its next action is told that it ended",
         %{conn: conn} do
      user = test_user()
      {conn, _token, hash} = signed_in(conn, user)
      {view, _html} = mount_athanor(conn, "/settings/memory")

      delete_session!(hash)
      bound!(0)

      assert {:error, {:redirect, %{to: "/login"}}} = render_click(view, "memory_more", %{})

      assert assert_redirected(view, "/login") ==
               %{"error" => "Your sign-in ended. Sign in again to go on."}
    end

    test "a page whose own session stands is told nothing", %{conn: conn} do
      user = test_user()
      {gone_conn, _token, gone} = signed_in(conn, user)
      {stays_conn, _token, _stays} = signed_in(build_conn(), user)
      {gone_view, _html} = mount_athanor(gone_conn, "/settings")
      {stays_view, _html} = mount_athanor(stays_conn, "/settings")

      delete_session!(gone)
      :ok = Sanctum.Session.announce_revoked(instance(), user.user_id, [gone], :device_removed)

      assert_redirect(gone_view, "/login", 2_000)
      assert render(stays_view) =~ "Settings"
      assert :sys.get_state(stays_view.pid).socket.assigns.flash == %{}
    end
  end

  describe "a mounted page" do
    test "a session that expired is refused on its next read", %{conn: conn} do
      {conn, _token, hash} = signed_in(conn, test_user())
      {view, _html} = mount_athanor(conn, "/settings")

      expire_session!(hash)
      bound!(0)

      send(view.pid, :load)
      assert_redirect(view, "/login", 2_000)
    end

    test "an archive nobody announced ends the focus", %{conn: conn} do
      user = test_user()
      {conn, _token, _hash} = signed_in(conn, user)
      own = Sanctum.Test.People.athanor!(user.user_id)

      {view, _html} = mount_athanor(conn, "/settings", own)
      archive_row!(own.id)
      bound!(0)

      send(view.pid, :load)
      assert_redirect(view, "/", 2_000)
    end

    test "a store that cannot answer halts the action with try again, and writes nothing",
         %{conn: conn} do
      user = test_user()
      {conn, _token, _hash} = signed_in(conn, user)
      {view, _html} = mount_athanor(conn, "/settings/preferences")
      bound!(0)

      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      html = view |> element("button[phx-click=set_mode][phx-value-mode=lite]") |> render_click()
      assert html =~ "Try again shortly"

      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), user.user_id)
      refute Sanctum.Tenancy.Users.prefs(row)["mode"] == "lite"
    end

    test "a component's action is refused, and the page lets go", %{conn: conn} do
      {conn, _token, hash} = signed_in(conn, test_user())
      {view, _html} = mount_athanor(conn, "/settings")

      delete_session!(hash)
      bound!(0)

      view |> with_target("#command-palette") |> render_click("toggle", %{})
      assert_redirect(view, "/login", 2_000)
    end

    test "a nested view's action is refused on its own", %{conn: conn} do
      user = test_user()
      {conn, _token, hash} = signed_in(conn, user)
      {view, _html} = mount_athanor(conn, "/settings")
      bar = find_live_child(view, "topbar")

      delete_session!(hash)
      bound!(0)

      assert {:error, {:redirect, %{to: "/login"}}} =
               render_click(bar, "toggle_popover", %{"name" => "health"})
    end

    test "within the bound a context is acted on; the bound runs from its validation, not its reuse",
         %{conn: conn} do
      # A bound no stretch of this case outlasts, however loaded the host.
      bound!(60_000)
      {conn, _token, hash} = signed_in(conn, test_user())
      {view, _html} = mount_athanor(conn, "/settings")
      validated_at = :sys.get_state(view.pid).socket.assigns.context.validated_at

      delete_session!(hash)

      # Busy inside the bound: every read goes on with the context as it was.
      for _ <- 1..3 do
        # sleep-ok: 150 ms of use inside the 60 s bound, so a reuse comes after the validation it
        # reads
        Process.sleep(150)
        send(view.pid, :load)
        assert render(view) =~ "Settings"
        assert :sys.get_state(view.pid).socket.assigns.context.validated_at == validated_at
      end

      # The bound drawn in to the context's age at its last use: past it from
      # the validation, however recently the context was used.
      bound!(DateTime.diff(DateTime.utc_now(), validated_at, :millisecond))
      send(view.pid, :load)
      assert_redirect(view, "/login", 2_000)
    end
  end

  # `user`, signed in, held to their account's head: the head this CYFR
  # caches for it (`Sanctum.TestContext.account!/1`) at the suite's
  # directory, which it cannot reach, on a public CYFR, which pauses a head
  # it cannot refresh past its bound.
  defp remote!(conn, user) do
    Cyfr.Test.SanctumValues.exposure!(instance(), :public)
    {conn, _token, hash} = signed_in(conn, user)
    {conn, Sanctum.TestContext.account!(user.user_id).identifier, hash}
  end

  defp stale!(identifier) do
    past = DateTime.add(DateTime.utc_now(), -400, :second)

    Arca.Repo.update_all(
      from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^identifier),
      set: [verified_at: past]
    )
  end

  defp session_stands?(hash),
    do: Arca.Repo.exists?(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))

  describe "a person whose account could not be confirmed fresh" do
    test "an action halts with the refusal's sentence, and the person stays on the page",
         %{conn: conn} do
      user = test_user()
      {conn, identifier, hash} = remote!(conn, user)
      {view, html} = mount_athanor(conn, "/settings/preferences")
      assert html =~ "Settings"

      stale!(identifier)
      bound!(0)

      {html, log} =
        ExUnit.CaptureLog.with_log(fn ->
          view |> element("button[phx-click=set_mode][phx-value-mode=lite]") |> render_click()
        end)

      assert log =~ "freshness bound"
      assert html =~ Prima.Refusal.message(:identity_stale)

      # Paused, not signed out: the view stands, the session too, and
      # nothing was written.
      assert Process.alive?(view.pid)
      assert session_stands?(hash)
      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), user.user_id)
      refute Sanctum.Tenancy.Users.prefs(row)["mode"] == "lite"
    end

    test "a mount has no page to stay on: it says why where it lands, and the session stands",
         %{conn: conn} do
      user = test_user()
      {conn, identifier, hash} = remote!(conn, user)
      stale!(identifier)
      bound!(0)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn -> live(conn, athanor_path("/settings")) end)

      assert {:error, {:redirect, %{to: "/login", flash: flash}}} = result
      assert flash["error"] == Prima.Refusal.message(:identity_stale)
      assert session_stands?(hash)
    end

    test "a bare context is refused as stale, never as signed out", %{conn: conn} do
      user = test_user()
      {conn, identifier, _hash} = remote!(conn, user)
      token = Plug.Conn.get_session(conn, session_key())

      {:ok, ctx} =
        Caller.establish(instance(), token, refresh: false, entry: :loopback, via: :screen)

      stale!(identifier)
      bound!(0)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :identity_stale} = ContextGuard.check(ctx)

        assert {:error, :identity_stale} =
                 conn
                 |> Sanctum.ClientIp.put_ingress(:loopback)
                 |> CyfrWeb.ConnCase.admitted()
                 |> ContextGuard.authenticate()
      end)

      assert PrismWeb.AuthHelpers.disposition(:identity_stale) == :unavailable
    end
  end

  describe "a nested view's entry" do
    # A child as `Phoenix.LiveView.Channel` joins one: its parent's entry
    # in its signed session, and, once connected, its own transport's
    # connect info, which carries that transport's listener tag and the
    # CYFR its connect was admitted for (`CyfrWeb.LiveSocket`).
    defp child(session, tag, connected?) do
      socket = %Socket{
        id: "phx-nested-entry",
        endpoint: CyfrWeb.Endpoint,
        parent_pid: self(),
        transport_pid: if(connected?, do: self()),
        assigns: %{__changed__: %{}, flash: %{}},
        private: %{
          connect_info: %{x_headers: [{"x-cyfr-ingress", tag}], instance: instance()},
          lifecycle: %Phoenix.LiveView.Lifecycle{},
          live_temp: %{}
        }
      }

      ContextGuard.on_mount(:protected, %{}, session, socket)
    end

    test "a connected child whose transport is at another entry than its parent's is refused",
         %{conn: conn} do
      {_conn, token, _hash} = signed_in(conn, test_user())

      session =
        Map.merge(
          %{
            to_string(session_key()) => token,
            "instance" => instance().id,
            "entry" => :loopback
          },
          CyfrWeb.ContextGuard.view_session(instance())
        )

      assert {:halt, %Socket{redirected: {:redirect, %{to: to}}}} =
               child(session, "proxy", true)

      assert to =~ "/login"

      # At its parent's entry it stands, connected or rendered with its
      # parent's request.
      assert {:cont, %Socket{assigns: %{request_entry: :loopback}}} =
               child(session, "loopback", true)

      assert {:cont, %Socket{assigns: %{request_entry: :loopback}}} =
               child(session, "proxy", false)
    end
  end

  test "no socket, nested or not, holds the raw session token", %{conn: conn} do
    user = test_user()
    {conn, token, _hash} = signed_in(conn, user)
    {view, _html} = mount_athanor(conn, "/settings")

    # The desktop beside the page, with the panel's chat tab showing a
    # thread: every view of the document, the desktop's nested ones
    # included.
    {:ok, thread} = Sanctum.SharedThreads.create(instance(), user.user_id, "Seam")
    {desktop, _html} = mount_desktop(conn)
    panel = find_live_child(desktop, "aqua-panel")
    render(panel)
    _ = render(desktop)
    send(panel.pid, {:open, :chat, thread.id})

    Prima.Test.Wait.wait_until(
      fn ->
        render(desktop)
        render(panel)
        Enum.any?(nested(panel), &(&1.module == PrismWeb.SharedThreadLive))
      end,
      5_000,
      "the panel's chat tab"
    )

    pids =
      [view.pid, find_live_child(view, "topbar").pid, desktop.pid] ++
        Enum.map([panel | nested(panel)], & &1.pid)

    for pid <- pids do
      state = :sys.get_state(pid)
      refute token in Map.values(state.socket.assigns)
      refute inspect(state, limit: :infinity, printable_limit: :infinity) =~ token
    end
  end

  # Every view nested under `view`, however deep.
  defp nested(view), do: Enum.flat_map(live_children(view), &[&1 | nested(&1)])

  describe "deferred results" do
    defp socket_with(ctx),
      do: %Socket{assigns: %{__changed__: %{}, context: ctx, flash: %{}}}

    test "a result captured under one focus is dropped under another" do
      ctx = Sanctum.TestContext.local()
      tag = ContextGuard.capture(ctx)

      here = socket_with(ctx)
      assert {:delivered, ^here} = ContextGuard.deliver(here, tag, &{:delivered, &1})

      moved = socket_with(%{ctx | athanor_id: "ath_elsewhere"})
      assert {:noreply, ^moved} = ContextGuard.deliver(moved, tag, &{:delivered, &1})
    end

    # A context still fresh when deliver/3 runs is not read again: the store
    # made unavailable shows it. The same answer to a context past its
    # freshness is read once more, and the read refused drops it.
    test "a fresh context is delivered without reading the store", %{conn: conn} do
      bound!(60_000)
      {_conn, token, _hash} = signed_in(conn, test_user())
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)
      assert Caller.fresh?(ctx)
      tag = ContextGuard.capture(ctx)
      socket = %{socket_with(ctx) | private: %{live_temp: %{}}}
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      try do
        assert {:delivered, ^socket} = ContextGuard.deliver(socket, tag, &{:delivered, &1})

        bound!(0)
        assert {:noreply, refused} = ContextGuard.deliver(socket, tag, &{:delivered, &1})

        assert refused.assigns.flash == %{
                 "error" => "Your session could not be checked just now. Try again shortly."
               }
      after
        Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
      end
    end

    test "a report's async answer to a revoked session changes nothing and rechecks the page", %{
      conn: conn
    } do
      bound!(0)
      user = test_user()
      {_conn, token, _hash} = signed_in(conn, user)
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)

      socket =
        Phoenix.Component.assign(socket_with(ctx), open: true, submitting: true, error: nil)

      tag = ContextGuard.capture(ctx)
      assert {:ok, count} = Sanctum.Session.revoke_all_for_user(instance(), user.user_id)
      assert count > 0
      assert {:error, :unauthenticated} = ContextGuard.check(ctx)

      assert {:noreply, answer} =
               PrismWeb.ReportComponent.handle_async(:report, {:ok, {tag, {:ok, %{}}}}, socket)

      assert answer.assigns.open
      # The component's answer sends to its own process, this one, as it runs.
      refute_received {:report_component, :submitted}
      assert_receive {CyfrWeb.ContextGuard, :recheck}
    end

    test "a brain-options async answer is held when its session store cannot answer", %{
      conn: conn
    } do
      bound!(0)
      {_conn, token, _hash} = signed_in(conn, test_user())
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)

      socket =
        Phoenix.Component.assign(%{socket_with(ctx) | private: %{live_temp: %{}}},
          brain_options: %{}
        )

      tag = ContextGuard.capture(ctx)
      options = %{"aqua" => [%{"name" => "budget", "kind" => "integer"}]}
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      try do
        assert {:error, :unavailable} = ContextGuard.check(ctx)

        assert {:noreply, answer} =
                 PrismWeb.AquaLive.AgentsComponent.handle_async(
                   :brain_options,
                   {:ok, {tag, options}},
                   socket
                 )

        assert answer.assigns.brain_options == %{}
      after
        Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
      end
    end

    # One rule for every delivery: a context the hook found fresh that has
    # gone stale before deliver/3 runs is read once more, and a standing
    # that cannot then be confirmed drops the result, as an event arriving
    # at that instant is refused. The session itself still stands.
    test "a delivery whose context went stale after the hook is dropped while the store cannot answer",
         %{conn: conn} do
      bound!(2_000)
      {conn, token, _hash} = signed_in(conn, test_user())
      {view, _html} = mount_athanor(conn, "/compendium")
      # The page's own read of its entries lands before the store goes.
      render_async(view, 30_000)
      observer = self()
      reference = "r:local.review-result:1.0.0"

      # Pause a real page after its standing hook, like a descheduled
      # process. The result and the session are otherwise unchanged.
      :sys.replace_state(view.pid, fn state ->
        socket =
          Phoenix.LiveView.attach_hook(state.socket, :review_pause, :handle_info, fn
            {:deliver, _tag, {:pull_complete, ^reference, _answer}}, current ->
              send(observer, {:after_hook, current.assigns.context})

              receive do
                :continue_review -> {:cont, current}
              after
                10_000 -> raise "the review did not release the delivery"
              end

            _message, current ->
              {:cont, current}
          end)

        %{state | socket: socket}
      end)

      tag = ContextGuard.capture(:sys.get_state(view.pid).socket)
      send(view.pid, {:deliver, tag, {:pull_complete, reference, {:error, :unavailable}}})
      assert_receive {:after_hook, checked}, 5_000
      assert Caller.fresh?(checked)
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      html =
        try do
          Prima.Test.Wait.wait_until(fn -> not Caller.fresh?(checked) end, 3_000)
          send(view.pid, :continue_review)
          render(view)
        after
          send(view.pid, :continue_review)
          Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
        end

      assert {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)
      assert {:ok, _still_stands} = Caller.revalidate_session(ctx)

      refute html =~ "Failed to pull review-result 1.0.0"
      assert html =~ "Your session could not be checked just now."
    end

    test "a page drops a task's answer computed for another focus", %{conn: conn} do
      {conn, _token, _hash} = signed_in(conn, test_user())
      {view, _html} = mount_athanor(conn, "/compendium")
      render_async(view, 30_000)

      pulled = fn -> :sys.get_state(view.pid).socket.assigns.pull_receipts end
      answer = fn ref -> {:ok, %{entry_ref: ref}} end

      elsewhere = {"ath_elsewhere", DateTime.utc_now()}

      send(
        view.pid,
        {:deliver, elsewhere, {:pull_complete, "r:local.a:1.0.0", answer.("r:local.a:1.0.0")}}
      )

      _ = render(view)
      assert pulled.() == []

      here = ContextGuard.capture(:sys.get_state(view.pid).socket)

      send(
        view.pid,
        {:deliver, here, {:pull_complete, "r:local.b:1.0.0", answer.("r:local.b:1.0.0")}}
      )

      _ = render(view)
      assert [%{receipt: %{entry: "r:local.b:1.0.0"}}] = pulled.()
      # The answer taken reads the page's entries again, to its end.
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a stream's watch" do
    test "leaves no recheck behind once it ends, whether it stood or was refused", %{conn: conn} do
      {_conn, token, hash} = signed_in(conn, test_user())
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)
      recheck = ContextGuard.recheck_message()

      # Standing: the recheck revalidates and arms the next one; the watch
      # the stream holds last is what it unwatches, and nothing follows.
      watch = ContextGuard.watch(ctx, every: 40)
      assert_receive ^recheck, 1_000
      assert {:ok, watch} = ContextGuard.standing(recheck, watch)
      :ok = ContextGuard.unwatch(watch)
      refute_receive ^recheck, 200

      # Refused at its recheck: no next recheck is armed, and the stream
      # unwatches the watch it held.
      watch = ContextGuard.watch(ctx, every: 40)
      assert_receive ^recheck, 1_000
      delete_session!(hash)
      assert {:refused, :unauthenticated} = ContextGuard.standing(recheck, watch)
      :ok = ContextGuard.unwatch(watch)
      refute_receive ^recheck, 200

      # Ended before its recheck: the armed one is cancelled.
      watch = ContextGuard.watch(ctx, every: 40)
      :ok = ContextGuard.unwatch(watch)
      refute_receive ^recheck, 200
    end

    test "ends on its own athanor's archive and stands through another's", %{conn: conn} do
      user = test_user()
      {_conn, token, _hash} = signed_in(conn, user)
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)
      own = Sanctum.Test.People.athanor!(user.user_id)
      watch = ContextGuard.watch(ctx, every: 60_000)

      assert {:ok, watch} =
               ContextGuard.standing(Cyfr.Bus.AthanorArchived.new("ath_elsewhere"), watch)

      archive_row!(own.id)

      assert {:refused, :not_member} =
               ContextGuard.standing(Cyfr.Bus.AthanorArchived.new(own.id), watch)

      :ok = ContextGuard.unwatch(watch)
    end
  end

  describe "a bare context (check/1)" do
    test "fresh is used as it is; stale is revalidated; retired is refused", %{conn: conn} do
      bound!(2_000)
      {_conn, token, hash} = signed_in(conn, test_user())
      {:ok, ctx} = Caller.establish(instance(), token, entry: :loopback, via: :screen)

      assert {:ok, ^ctx} = ContextGuard.check(ctx)

      bound!(0)
      assert {:ok, %Context{} = fresh} = ContextGuard.check(ctx)
      assert DateTime.compare(fresh.validated_at, ctx.validated_at) in [:gt, :eq]

      delete_session!(hash)
      assert {:error, :unauthenticated} = ContextGuard.check(ctx)
    end
  end
end
