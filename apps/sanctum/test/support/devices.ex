# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Test.Devices do
  @moduledoc """
  A device of an account admitted here by its hello, through
  `Sanctum.DeviceUnlock`'s public entries, against the scripted directory
  (`Sanctum.Test.DirectoryServer`), whose seam the calling test set; and
  its channel's context, as a connect proof establishes it
  (`Sanctum.DeviceCerts.verify_connect/4`).
  """

  alias Prima.DeviceCert.{Challenge, Proof}
  alias Prima.Identity.Key
  alias Prima.SignIn.DeviceAnswer

  @holder %{holder_kind: "software", display_name: "Test device"}

  @doc "What holds a test device's key and the name it shows, as its hello reports them."
  def holder, do: @holder

  @doc """
  The hello of `device` (a key pair of `account`'s) under `admission`
  (`{:setup, token}` or nil), reporting `holder`
  (`holder/0` by default).
  """
  def hello(account, {pub, _priv}, admission \\ nil, holder \\ @holder) do
    Map.merge(holder, %{kid: Key.kid(pub), identifier: account.identifier, admission: admission})
  end

  @doc """
  The request the hello of `device` (a key pair of `account`'s) is
  answered, on a channel that reserved a new client id and came in by
  `entry` (the loopback listener by default): `{client_id, request}`.
  `admission` and `holder` are `hello/4`'s.
  """
  def hello!(account, device, admission \\ nil, holder \\ @holder, entry \\ :loopback) do
    client_id = Prima.UUID7.generate_id("pcl")

    {:ok, request} =
      Sanctum.DeviceUnlock.hello(
        Arca.Test.SuiteBoot.instance(),
        client_id,
        hello(account, device, admission, holder),
        entry
      )

    {client_id, request}
  end

  @doc "`device`'s answer to `request`, signed after its unlock."
  def answer(request, {pub, priv}), do: DeviceAnswer.sign(request, Key.kid(pub), priv)

  @doc """
  `device` of `account` admitted by its hello under `admission`, on a
  channel that came in by `entry` (the loopback listener by default),
  through the tunnel peer `peer` on the tunnel entry: what
  `Sanctum.DeviceUnlock.admit/5` answers, with the key and the person.
  """
  def admitted!(
        account,
        device,
        admission \\ nil,
        holder \\ @holder,
        entry \\ :loopback,
        peer \\ nil
      ) do
    {client_id, request} = hello!(account, device, admission, holder, entry)

    {:ok, admitted} =
      Sanctum.DeviceUnlock.admit(
        Arca.Test.SuiteBoot.instance(),
        client_id,
        answer(request, device),
        entry,
        peer
      )

    {:ok, user} =
      Sanctum.Tenancy.Users.get_by_identifier(Arca.Test.SuiteBoot.instance(), account.identifier)

    Map.merge(admitted, %{key: device, user: user})
  end

  @doc "The `connect` (or `renew`) challenge a channel issues for `admitted`."
  def challenge(%{certificate: certificate, key: {pub, _priv}}, purpose \\ :connect) do
    {:ok, challenge} =
      Challenge.new(
        purpose: purpose,
        home: certificate.audience,
        athanor: certificate.athanor,
        client_id: certificate.client_id,
        device_key: pub,
        nonce: :crypto.strong_rand_bytes(32),
        now: System.system_time(:millisecond)
      )

    challenge
  end

  @doc """
  The device's channel context, as a connect proof from `source`, on a
  channel that came in by `entry` (the loopback listener by default),
  establishes it.
  """
  def connected!(
        %{certificate: certificate, key: {_pub, priv}} = admitted,
        source \\ "198.51.100.40",
        entry \\ :loopback
      ) do
    challenge = challenge(admitted)

    {:ok, ctx} =
      Sanctum.DeviceCerts.verify_connect(
        Arca.Test.SuiteBoot.instance(),
        %{
          client_id: certificate.client_id,
          certificate: certificate,
          source: source,
          entry: entry
        },
        Proof.sign(challenge, priv),
        challenge
      )

    ctx
  end

  @doc """
  A new device of the person `user_id` paired here, as a hello pairs a key
  of their account this CYFR admitted them by: their account
  (`Sanctum.TestContext.account!/1`), the device's client in their own
  athanor, reporting `holder` (`holder/0` by default), with its first
  certificate under the head cached here (`Sanctum.DeviceUnlock.pair/5`),
  and its channel's context from `source`. Answers `%{client_id,
  certificate, key, ctx}`, `key` the device's key pair.
  """
  def paired!(user_id, source \\ "198.51.100.40", holder \\ @holder)
      when is_binary(user_id) do
    account = Sanctum.TestContext.account!(user_id)
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {:ok, key} = Key.new(alg: :ed25519, kind: :device, pub: pub)
    client_id = Prima.UUID7.generate_id("pcl")
    device = Map.merge(holder, %{client_id: client_id, entry: :loopback, peer: nil})

    :ok =
      Sanctum.DeviceUnlock.pair(
        Arca.Test.SuiteBoot.instance(),
        %{id: user_id},
        device,
        key,
        account.head
      )

    {:ok, %{id: athanor_id}} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), user_id)

    {:ok, %{certificate: bytes}} =
      Arca.DeviceCertificates.current(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
        client_id
      )

    {:ok, certificate} = bytes |> Jason.decode!() |> Prima.DeviceCert.decode()
    paired = %{client_id: client_id, certificate: certificate, key: {pub, priv}}
    Map.put(paired, :ctx, connected!(paired, source))
  end
end
