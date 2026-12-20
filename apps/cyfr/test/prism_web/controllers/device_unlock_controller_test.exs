# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.DeviceUnlockControllerTest do
  @moduledoc """
  A protected device's unlock, its browser's last hop: the GET page
  creates nothing, keeps nothing and passes on no referrer; the POST
  spends the ticket once and sets the session's HttpOnly cookie, for a
  session the device's channel alone slides; a ticket spent, unknown or
  locked first answers a page and sets nothing. No browser binding: a
  ticket redeems in whichever browser posts it first.
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.ProtectedDevice

  @token String.duplicate("3b", 32)

  setup do
    Arca.Cache.init()
    Prima.Test.RateLimiter.reset!()

    on_exit(fn ->
      Prima.Test.RateLimiter.reset!()
    end)

    Cyfr.Test.SanctumValues.setup_token!(@token)
    Sanctum.Test.Newcomers.directory!()
    Arca.Repo.delete_all(Arca.Schemas.User)
    device = enrolled!(@token)
    %{device: device, ctx: connected!(device)}
  end

  defp cookie_session(conn) do
    conn.resp_cookies
    |> Map.values()
    |> Enum.find(&String.contains?(&1[:value] || "", "."))
  end

  test "the page posts the fragment's ticket and creates nothing", %{conn: conn} do
    before = Arca.Repo.aggregate(Arca.Schemas.Session, :count)
    conn = get(conn, "/auth/device/complete")

    assert html = html_response(conn, 200)
    assert html =~ ~s(data-device-unlock)
    assert html =~ ~s(name="ticket")
    assert html =~ ~s(name="_csrf_token")
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    assert Arca.Repo.aggregate(Arca.Schemas.Session, :count) == before
    assert get_session(conn, "sanctum_session_token") == nil
  end

  test "a ticket spent once sets the session's cookie, and a second time nothing", %{
    conn: conn,
    device: device,
    ctx: ctx
  } do
    answer = unlocked!(ctx, device.key)
    redeemed = post(conn, "/auth/device/complete", %{"ticket" => answer.ticket})

    assert redirected_to(redeemed, 302)
    assert token = get_session(redeemed, "sanctum_session_token")
    assert %{http_only: true} = cookie_session(redeemed)

    assert {:ok, %{client_id: nil}} =
             Sanctum.Session.load(Arca.Test.SuiteBoot.instance(), token, :screen)

    assert %{client_id: client_id} = Arca.Repo.get!(Arca.Schemas.Session, answer.session_id)
    assert client_id == ctx.client_id

    again = post(build_conn(), "/auth/device/complete", %{"ticket" => answer.ticket})
    assert again.status == 403
    assert get_session(again, "sanctum_session_token") == nil
  end

  test "a ticket locked before it was spent sets nothing", %{conn: conn, device: device, ctx: ctx} do
    answer = unlocked!(ctx, device.key)
    certificate = device.certificate

    {:ok, lock} =
      Prima.DeviceCert.Challenge.new(
        purpose: :lock,
        home: certificate.audience,
        athanor: certificate.athanor,
        client_id: certificate.client_id,
        device_key: elem(device.key, 0),
        session_id: answer.session_id
      )

    {:ok, %{locked: true}} =
      Sanctum.DeviceUnlock.lock(ctx, %{"proof" => signed(lock, elem(device.key, 1))})

    conn = post(conn, "/auth/device/complete", %{"ticket" => answer.ticket})
    assert conn.status == 403
    assert get_session(conn, "sanctum_session_token") == nil
    assert Arca.Repo.get(Arca.Schemas.Session, answer.session_id) == nil
  end

  test "an older app is one whose release cannot show this CYFR's confirmations " <>
         "and is before this CYFR's own" do
    older? = &PrismWeb.DeviceUnlockController.older_app?("Mozilla/5.0 #{&1} Chrome/156.0.0.0")

    for product <- ["CYFR/0.6.0-alpha.9", "CYFR/0.5.0"],
        do: assert(older?.(product), product)

    for product <- [
          "CYFR/#{Prima.Confirmation.first_app()}",
          # The app built from this CYFR's own tree, before the release
          # that raised first_app/0 too.
          "CYFR/#{Prima.Version.current()}",
          "CYFR/0.6.0-alpha.100",
          "CYFR/0.6.0",
          # A package of no release: CI's, a rehearsal's, the source's own.
          "CYFR/0.0.0-ci",
          "CYFR/0.0.1-ci",
          "CYFR/0.0.0",
          "CYFR/unreadable",
          "CYFR-App/1",
          "NotCYFR/0.6.0-alpha.22",
          ""
        ],
        do: refute(older?.(product), product)

    refute PrismWeb.DeviceUnlockController.older_app?(nil)
  end

  # The box's shell is the fixture's exchange.shell on the Go side too
  # (apps/codex/internal/shell/server_test.go): its origin, the Lock it
  # takes, and the two pages Prism opens with a public ref alone.
  test "the shell's entries are the fixture's exchange.shell" do
    shell =
      "../../../../../tests/fixtures/device_unlock.json"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("exchange")
      |> Map.fetch!("shell")

    origin = shell["origin"]
    assert PrismWeb.DeviceUnlockController.lock_url() == origin <> shell["lock"]["path"]

    for {entry, url} <- [
          {"confirm", &PrismWeb.DeviceUnlockController.confirm_url/1},
          {"passkey", &PrismWeb.DeviceUnlockController.passkey_url/1}
        ] do
      assert %{"method" => "GET", "query" => ["ref"], "target" => "_blank", "path" => path} =
               shell[entry]

      assert url.("a ref&more") == origin <> path <> "?ref=a+ref%26more", entry
    end

    # A confirmation's one step names itself by the fixture's query.
    %{"query" => one, "value" => value} = shell["confirm"]["one_step"]

    assert PrismWeb.DeviceUnlockController.confirm_url("cnr_a", one_step: true) ==
             origin <> shell["confirm"]["path"] <> "?ref=cnr_a&#{one}=#{value}"

    assert shell["session_provider"] == "unlock"

    assert PrismWeb.DeviceUnlockController.shell?(
             Sanctum.Context.build(
               instance: Arca.Test.SuiteBoot.instance(),
               user_id: "usr_1",
               authenticated: true,
               provider: "unlock",
               via: :screen
             )
           )
  end
end
