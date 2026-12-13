# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.DeviceUnlockReview398Test do
  use PrismWeb.ConnCase, async: false
  import Cyfr.Test.ProtectedDevice
  import Ecto.Query
  alias Sanctum.DeviceUnlock
  alias Prima.DeviceCert.Challenge

  @token String.duplicate("61", 32)

  setup do
    Arca.Cache.init()
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    Cyfr.Test.SanctumValues.setup_token!(@token)
    Sanctum.Test.Newcomers.directory!()
    Arca.Repo.delete_all(Arca.Schemas.User)
    device = enrolled!(@token)
    %{device: device, ctx: connected!(device)}
  end

  @tag :review398_finding
  test "review398 a lock after the challenge cannot be undone by ticket issuance", %{
    device: device,
    ctx: ctx
  } do
    {:ok, %{challenge: unlock}} = DeviceUnlock.unlock(ctx, %{})

    {:ok, lock} =
      Challenge.new(
        purpose: :lock,
        home: unlock.home,
        athanor: unlock.athanor,
        client_id: unlock.client_id,
        device_key: unlock.device_key,
        session_id: unlock.session_id
      )

    pending_unlock = signed(unlock, elem(device.key, 1))

    assert {:ok, %{locked: true}} =
             DeviceUnlock.lock(ctx, %{"proof" => signed(lock, elem(device.key, 1))})

    issuance = DeviceUnlock.unlock(ctx, %{"proof" => pending_unlock})

    redemption =
      case issuance do
        {:ok, ticket} -> DeviceUnlock.redeem(instance(), ticket.ticket, :loopback, nil)
        error -> error
      end

    assert match?({:error, _}, redemption),
           "a completed lock of #{unlock.session_id} was undone: issuance=#{inspect(issuance)} redemption=#{inspect(redemption)}"

    assert Arca.Repo.get(Arca.Schemas.Session, unlock.session_id) == nil
  end

  test "review398 a reservation gives no usable token and is not slid past its ticket", %{
    device: device,
    ctx: ctx
  } do
    answer = unlocked!(ctx, device.key)
    row = Arca.Repo.get!(Arca.Schemas.Session, answer.session_id)
    assert row.provider == "unlock_reserved"

    assert {:error, :invalid_session} =
             Sanctum.Session.load(instance(), b64(row.token_hash), :screen)

    assert {:error, :invalid_session} = Sanctum.Session.load(instance(), answer.ticket, :screen)
    assert {:ok, [id]} = DeviceUnlock.slide(ctx, [answer.session_id])
    assert id == answer.session_id
    assert Arca.Repo.get!(Arca.Schemas.Session, id).expires_at == row.expires_at

    Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.id == ^id),
      set: [expires_at: DateTime.add(Arca.ServerMetaStorage.now!(), -1, :second)]
    )

    assert {:error, :invalid_ticket} =
             DeviceUnlock.redeem(instance(), answer.ticket, :loopback, nil)

    assert {:ok, []} = DeviceUnlock.slide(ctx, [id])
  end

  @tag :review398_finding
  test "review398 client revocation retains the hashes needed to invalidate its sessions", %{
    device: device,
    ctx: ctx
  } do
    answer = unlocked!(ctx, device.key)
    {:ok, %{token: token}} = DeviceUnlock.redeem(instance(), answer.ticket, :loopback, nil)
    {:ok, row} = Arca.PairedClients.revoke(Sanctum.Context.actor(ctx), ctx.client_id)
    assert Arca.Repo.get(Arca.Schemas.Session, answer.session_id) == nil

    assert Sanctum.Session.token_hash(token) in row.revoked_session_hashes,
           "revocation deleted the device session but returned #{inspect(row.revoked_session_hashes)} for memo invalidation"
  end

  test "review398 certificate revocation keeps another client's session and respects the actor",
       %{device: device, ctx: ctx} do
    first = unlocked!(ctx, device.key)
    {:ok, %{token: first_token}} = DeviceUnlock.redeem(instance(), first.ticket, :loopback, nil)
    actor = Sanctum.Context.actor(ctx)
    account = Sanctum.Test.DirectoryServer.add_device!(device.dir.dir, device.account)
    paired = Sanctum.Test.Devices.admitted!(account, List.last(account.devices))
    other = connected!(paired)
    second = unlocked!(other, paired.key)
    {:ok, %{token: second_token}} = DeviceUnlock.redeem(instance(), second.ticket, :loopback, nil)
    {:ok, mine} = Arca.DeviceCertificates.current(actor, ctx.client_id)

    assert {:error, :not_found} =
             Arca.DeviceCertificates.revoke(Arca.Test.Actor.in_athanor("ath_other"), mine.id)

    assert {:ok, _} = Sanctum.Session.load(instance(), first_token, :screen)
    assert {:ok, _} = Arca.DeviceCertificates.revoke(actor, mine.id)
    assert {:error, :invalid_session} = Sanctum.Session.load(instance(), first_token, :screen)
    assert {:ok, _} = Sanctum.Session.load(instance(), second_token, :screen)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
end
