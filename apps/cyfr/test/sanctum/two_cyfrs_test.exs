# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.TwoCyfrsTest do
  @moduledoc """
  What Sanctum reaches of a second CYFR open in the same BEAM: B is seeded
  with A's local ids (`Cyfr.Test.Instances`), so a case that opens one
  CYFR's sealed material, or finds its pending grant, from the other's
  side has crossed a CYFR, not an id.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{
    Athanor,
    DeviceCertificate,
    DirectoryHead,
    FrameCredential,
    PairedClient,
    PersonIdentity,
    ServerAllowlistEntry,
    Session,
    User
  }

  alias Cyfr.Test.{Instances, ProtectedDevice}
  alias Sanctum.{DeviceUnlock, SignIn}
  alias Sanctum.Test.DirectoryServer
  alias Sanctum.Cipher
  alias Sanctum.Link
  alias Sanctum.TinctureAuth
  alias Sanctum.Vault.OAuthGrant

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    # Registered before the owners, so it runs once `checkout!/1`'s stop of
    # the test's work has run: no fill is left.
    if tags[:fills_checked] do
      on_exit(fn -> assert Task.Supervisor.children(Compendium.ProvisioningSupervisor) == [] end)
    end

    Instances.checkout!(tags)
    :ok
  end

  # The fill A's first need starts in the test athanor is held in its own
  # process as its attempt ends, and never let go: it is still running as
  # the case ends.
  @tag capture_log: true
  @tag :fills_checked
  test "a fill still running as its case ends is stopped before the CYFRs' owners go" do
    a = Instances.a()
    a_id = a.id
    athanor_id = Sanctum.TestContext.athanor_id()
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :provisioning, :failed],
        fn
          _event, _measurements, %{instance: %{id: ^a_id}, athanor_id: ^athanor_id}, _config ->
            send(test, {:held, self()})
            receive do: (:never -> :ok)

          _event, _measurements, _metadata, _config ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = Sanctum.Provisioning.start_provisioning(%{Sanctum.TestContext.local() | instance: a})

    assert_receive {:held, fill}, 10_000
    assert fill in Task.Supervisor.children(Compendium.ProvisioningSupervisor)
  end

  test "material sealed for an athanor of A opens at A and not at B's athanor of the same id" do
    athanor_id = "ath_twin_seal"
    aad = Sanctum.CipherAAD.vault_entry(athanor_id, "vlt_twin", "twin")
    at_a = Prima.Actor.in_athanor(Instances.a(), athanor_id)
    at_b = Prima.Actor.in_athanor(Instances.b(), athanor_id)

    {:ok, sealed} = Cipher.encrypt(at_a, "a's token", aad)

    assert {:error, _} = Cipher.decrypt(at_b, sealed, aad)
    assert {:ok, "a's token"} = Cipher.decrypt(at_a, sealed, aad)
  end

  test "an OAuth return at B refuses A's state and leaves A's grant pending" do
    a = Instances.a()
    state = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    ctx = Sanctum.Context.internal(a, athanor_id: "ath_twin_grant", scope: :athanor, via: :system)
    redirect_uri = OAuthGrant.redirect_uri(a)

    pending = %{
      target: %{kind: :new, entry_id: nil, name: "Twin", provider: "twin", scopes: []},
      redirect_uri: redirect_uri,
      code_verifier: "verifier-twin",
      context: ctx,
      actor: Sanctum.Context.actor(ctx)
    }

    :ok = Sanctum.CyfrCache.put(a, {:vault_oauth_pending, state}, pending, 120_000)

    assert {:error, :unknown_state} =
             OAuthGrant.complete(Instances.b(), state, "code", redirect_uri)

    # Still A's: found at A, where a wrong return is its own refusal.
    assert {:error, "redirect_uri mismatch"} =
             OAuthGrant.complete(a, state, "code", "https://evil.example/callback")
  end

  test "a control channel is its CYFR's: a change of every standing at B drops none of A's peers, and B shows none of A's link" do
    a = Instances.a()
    b = Instances.b()

    # An installation standing at A, made inside A's binding.
    key = :crypto.strong_rand_bytes(32)

    {:ok, _row} =
      Arca.Instance.bind(a, fn ->
        user_id = linked!("link-a")
        athanor_id = Sanctum.Test.People.athanor!(user_id).id

        Arca.PairedClients.record_install(Prima.Actor.in_athanor(a, athanor_id), %{
          user_id: user_id,
          tunnel_key: key
        })
      end)

    peer = Base.encode16(key, case: :lower)
    :ok = Link.changed_all(a)
    assert {:standing, _install} = Link.reach(a, peer)

    # A person at B, so B is set up and refuses a key it does not hold.
    _b_user = Arca.Instance.bind(b, fn -> linked!("link-b") end)
    assert Link.reach(b, peer) == :refused

    # This process is A's control channel, reporting A's peer.
    :ok = Link.channel_open(a, "cyfr://link/1/4000/two-cyfrs")
    :ok = Link.reconcile(a, %{peer => "relay"})
    refute_received {:link_drop, _any}

    :ok = Link.changed_all(b)
    refute_received {:link_drop, ^peer}

    # B's Settings and device list read B's channels alone.
    assert Link.link(a) == "cyfr://link/1/4000/two-cyfrs"
    assert Link.path(a, peer) == "relay"
    assert Link.link(b) == nil
    assert Link.path(b, peer) == nil
  end

  describe "the setup token" do
    @setup_token String.duplicate("5e", 32)
    @b_token String.duplicate("6f", 32)

    # A setup mint of the person `id` at `instance` under `digest`.
    defp setup_mint(instance, id, digest) do
      now = DateTime.utc_now()

      Arca.Users.mint(
        Prima.Actor.system(instance),
        %{id: id, first_seen_at: now, last_seen_at: now, created_at: now, updated_at: now},
        admission: "setup",
        setup: digest
      )
    end

    test "A's token admits nothing at B, and one token in both files is spent in each alone" do
      a = Instances.a()
      b = Instances.b()
      {:ok, digest} = Sanctum.Newcomer.setup_digest(@setup_token)
      id = Prima.UUID7.generate_id(Prima.PersonId.prefix())

      :ok = Cyfr.Test.SanctumValues.setup_token!(a, @setup_token)
      :ok = Cyfr.Test.SanctumValues.setup_token!(b, @b_token)
      assert {:error, :setup_closed} = Sanctum.Newcomer.setup_open(b, @setup_token)
      assert {:error, :setup_closed} = setup_mint(b, id, digest)
      assert {:ok, :open} = Sanctum.Newcomer.setup_state(b)
      assert :ok = Sanctum.Newcomer.setup_open(a, @setup_token)

      # The same token in B's file: A's admission spends A's alone.
      :ok = Cyfr.Test.SanctumValues.setup_token!(b, @setup_token)
      assert {:ok, %{id: ^id}} = setup_mint(a, id, digest)
      assert {:ok, :spent} = Sanctum.Newcomer.setup_state(a)
      assert {:ok, :open} = Sanctum.Newcomer.setup_state(b)
      assert {:ok, %{id: ^id}} = setup_mint(b, id, digest)
      assert {:ok, :spent} = Sanctum.Newcomer.setup_state(b)
    end
  end

  describe "a frame's and an asset's credential" do
    @digest "sha256:" <> String.duplicate("c", 64)
    @tincture %{publisher: "acme", name: "dash", version: "1.0.0"}
    @at [client_ip: "127.0.0.1", entry: :loopback]

    # A person of A with a session, and B holding every row their
    # standing reads under the same ids and the same session hash, at the
    # same address: what tells A's credential from B's is the CYFR alone.
    setup do
      a = Instances.a()
      b = Instances.b()
      :ok = Cyfr.Test.SanctumValues.private!(b, Sanctum.private_address(a))

      {user, athanor_id, session} =
        Arca.Instance.bind(a, fn ->
          user = Sanctum.Test.People.linked(%{id: "frame-twin", provider: "github"}) |> elem(1)
          athanor_id = Sanctum.Test.People.athanor!(user).id

          {:ok, session} =
            Sanctum.Context.build(
              instance: a,
              user_id: user.id,
              provider: "github",
              athanor_id: athanor_id,
              permissions: [:*],
              scope: :athanor,
              auth_method: :session,
              authenticated: true,
              via: :screen
            )
            |> Sanctum.TestContext.create_session()

          {user, athanor_id, session}
        end)

      mirror!(from(u in User, where: u.id == ^user.id))
      mirror!(from(t in Athanor, where: t.id == ^athanor_id))
      mirror!(from(i in PersonIdentity, where: i.user_id == ^user.id))

      identifiers =
        Arca.Instance.bind(a, fn ->
          Arca.Repo.all(
            from(i in PersonIdentity, where: i.user_id == ^user.id, select: i.identifier)
          )
        end)

      mirror!(from(h in DirectoryHead, where: h.identifier in ^identifiers))
      # The allow their admission wrote, which the door reads of them.
      mirror!(from(e in Arca.Schemas.ServerAllowlistEntry, where: e.value in ^identifiers))
      mirror!(from(s in Session, where: s.user_id == ^user.id))

      {:ok, ctx_a} = established(a, session.token, athanor_id)
      {:ok, ctx_b} = established(b, session.token, athanor_id)
      %{a: a, b: b, ctx_a: ctx_a, ctx_b: ctx_b}
    end

    test "A's asset credential is refused at B before any row is read, though B mints its own for the same rows",
         %{a: a, b: b, ctx_a: ctx_a, ctx_b: ctx_b} do
      {:ok, %{credential: at_a}} = TinctureAuth.mint_asset_credential(ctx_a, @digest)
      {:ok, %{credential: at_b}} = TinctureAuth.mint_asset_credential(ctx_b, @digest)

      user_id = ctx_a.user_id
      assert opened(:user_id, TinctureAuth.verify_asset_credential(b, at_b, @at)) == user_id

      assert shape(TinctureAuth.verify_asset_credential(b, at_a, @at)) ==
               {:error, :invalid_credential}

      assert shape(TinctureAuth.verify_asset_credential(a, at_b, @at)) ==
               {:error, :invalid_credential}

      assert opened(:user_id, TinctureAuth.verify_asset_credential(a, at_a, @at)) == user_id
    end

    test "A's frame credential is refused at B before any row is read, though B holds its row",
         %{a: a, b: b, ctx_a: ctx_a} do
      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(ctx_a, @tincture, @digest, "frm_twin")

      mirror!(from(f in FrameCredential, where: f.id == ^id))
      at_b = Prima.Actor.in_athanor(b, ctx_a.athanor_id)
      assert {:ok, %{state: "active"}} = Arca.FrameCredentials.get(at_b, id)

      assert shape(TinctureAuth.verify_frame_credential(b, bearer, @at)) ==
               {:error, :invalid_credential}

      assert shape(TinctureAuth.verify_frame_credential(b, bearer, [held: true] ++ @at)) ==
               {:error, :invalid_credential}

      assert opened(:id, TinctureAuth.verify_frame_credential(a, bearer, @at)) == id
    end
  end

  describe "an expired credential" do
    # A credential of A minted at A, signed again by the machine's secret
    # with its own signed limit a minute past: what A minted and let
    # expire, and what B is then handed.
    @asset_salt "tincture_asset_credential_v1"
    @frame_salt "tincture_frame_credential_v1"
    @garbage "SFMyNTY.e30.AAAA"

    setup do
      a = Instances.a()
      :ok = Cyfr.Test.SanctumValues.private!(Instances.b(), Sanctum.private_address(a))
      %{ctx_a: person_at_a!()}
    end

    test "of A's asset is answered at B as garbage is, and at A as expired", %{ctx_a: ctx_a} do
      {:ok, %{credential: live}} = TinctureAuth.mint_asset_credential(ctx_a, @digest)
      expired = expired!(@asset_salt, live, System.os_time(:second) - 60)

      at_b = TinctureAuth.verify_asset_credential(Instances.b(), expired, @at)

      assert shape(at_b) ==
               shape(TinctureAuth.verify_asset_credential(Instances.b(), @garbage, @at))

      assert shape(at_b) == {:error, :invalid_credential}

      assert shape(TinctureAuth.verify_asset_credential(Instances.a(), expired, @at)) ==
               {:error, :expired_credential}
    end

    test "of A's frame is answered at B as garbage is, and at A as expired", %{ctx_a: ctx_a} do
      {:ok, %{credential: live}} =
        TinctureAuth.mint_frame_credential(ctx_a, @tincture, @digest, "frm_twin_expired")

      expired = expired!(@frame_salt, live, System.os_time(:microsecond) - 60_000_000)

      at_b = TinctureAuth.verify_frame_credential(Instances.b(), expired, @at)

      assert shape(at_b) ==
               shape(TinctureAuth.verify_frame_credential(Instances.b(), @garbage, @at))

      assert shape(at_b) == {:error, :invalid_credential}

      assert shape(TinctureAuth.verify_frame_credential(Instances.a(), expired, @at)) ==
               {:error, :expired_credential}
    end
  end

  describe "a device's ticket and a sign-in request" do
    @token String.duplicate("62", 32)
    @browser {:browser, "csrf-of-this-browser"}

    # A's first person, an account at a scripted directory with a passkey
    # and a protected device; B at A's address holding every row of theirs
    # under the same ids: the person, their athanor, identity and head, the
    # device's client and certificate, and their sessions.
    setup do
      a = Instances.a()
      b = Instances.b()
      :ok = Cyfr.Test.SanctumValues.private!(b, Sanctum.private_address(a))
      :ok = Cyfr.Test.SanctumValues.setup_token!(a, @token)
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)

      device =
        Arca.Instance.bind(a, fn ->
          Arca.Repo.delete_all(User)
          ProtectedDevice.enrolled!(@token)
        end)

      account = DirectoryServer.add_passkey!(device.dir.dir, device.account)
      %{a: a, b: b, device: device, account: account}
    end

    test "A's ticket redeems nothing at B, and then redeems at A", %{a: a, b: b, device: device} do
      ctx = Arca.Instance.bind(a, fn -> ProtectedDevice.connected!(device) end)
      answer = ProtectedDevice.unlocked!(ctx, device.key)
      mirror_person!(device.user.id)

      assert shape(DeviceUnlock.redeem(b, answer.ticket, :loopback, nil)) ==
               {:error, :invalid_ticket}

      assert shape(DeviceUnlock.redeem(a, answer.ticket, :loopback, nil)) == :ok
    end

    test "A's sign-in request is found and taken by nothing at B, and then signs in at A", %{
      a: a,
      b: b,
      device: device,
      account: account
    } do
      {:ok, %{request: request}} = SignIn.request(a, :sign_in, @browser, entry: :loopback)
      signed = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))
      mirror_person!(device.user.id)

      assert shape(SignIn.answer(b, signed, @browser, entry: :loopback)) ==
               {:error, :answer_refused}

      signed_in = SignIn.answer(a, signed, @browser, entry: :loopback)
      assert shape(signed_in) == :ok
      assert signed_in_user(signed_in) == device.user.id
    end
  end

  # A person of A with a session focused on their own athanor, established.
  defp person_at_a! do
    a = Instances.a()

    session =
      Arca.Instance.bind(a, fn ->
        {:ok, user} = Sanctum.Test.People.linked(%{id: "expired-twin", provider: "github"})

        {:ok, session} =
          Sanctum.Context.build(
            instance: a,
            user_id: user.id,
            provider: "github",
            athanor_id: Sanctum.Test.People.athanor!(user).id,
            permissions: [:*],
            scope: :athanor,
            auth_method: :session,
            authenticated: true,
            via: :screen
          )
          |> Sanctum.TestContext.create_session()

        session
      end)

    {:ok, ctx} =
      established(a, session.token, Arca.Instance.bind(a, fn -> athanor_of(session) end))

    ctx
  end

  defp athanor_of(%{user_id: user_id}), do: Sanctum.Test.People.athanor!(user_id).id

  # `credential`'s own payload, signed again with its last element, its
  # signed limit, at `limit` and an age a minute past.
  defp expired!(salt, credential, limit) do
    secret = Application.fetch_env!(:sanctum, :secret_key_base)
    {:ok, payload} = Plug.Crypto.verify(secret, salt, credential, max_age: :infinity)
    now = System.os_time(:second)

    Plug.Crypto.sign(secret, salt, List.replace_at(payload, -1, limit),
      signed_at: now - 120,
      max_age: 60
    )
  end

  # Every row of the person `user_id` a sign-in or a device's redemption
  # reads, copied from A's file into B's: the door's allow of their
  # account among them.
  defp mirror_person!(user_id) do
    identifiers =
      Arca.Instance.bind(Instances.a(), fn ->
        Arca.Repo.all(
          from(i in PersonIdentity, where: i.user_id == ^user_id, select: i.identifier)
        )
      end)

    mirror!(from(u in User, where: u.id == ^user_id))
    mirror!(from(t in Athanor, where: t.owner_user_id == ^user_id))
    mirror!(from(i in PersonIdentity, where: i.user_id == ^user_id))
    mirror!(from(h in DirectoryHead, where: h.identifier in ^identifiers))

    mirror!(
      from(d in ServerAllowlistEntry, where: d.kind == "identifier" and d.value in ^identifiers)
    )

    mirror!(from(c in PairedClient, where: c.user_id == ^user_id))
    mirror!(from(c in DeviceCertificate, where: c.user_id == ^user_id))
    mirror!(from(s in Session, where: s.user_id == ^user_id))
  end

  # What a failed assertion may print of an answer: its tag, never a
  # session token, a ticket or a source's hash it carries. Each case
  # compares a projection with `==`: ExUnit prints a call's arguments
  # and a match's whole right side.
  defp shape({:ok, _answer}), do: :ok
  defp shape(other), do: other

  # The one field of an answer a case compares: the opened authority's
  # `field`, or the signed-in person's id; anything else as `shape/1`.
  defp opened(field, {:ok, %{} = authority}), do: Map.get(authority, field)
  defp opened(_field, other), do: shape(other)

  defp signed_in_user({:ok, %{user: %{id: id}}}), do: id
  defp signed_in_user(other), do: shape(other)

  # The rows `query` reads in A's file, written as they are into B's.
  defp mirror!(%Ecto.Query{from: %{source: {_table, schema}}} = query) do
    fields = schema.__schema__(:fields)
    rows = Arca.Instance.bind(Instances.a(), fn -> Arca.Repo.all(query) end)
    entries = Enum.map(rows, &Map.take(&1, fields))

    {count, _} =
      Arca.Instance.bind(Instances.b(), fn -> Arca.Repo.insert_all(schema, entries) end)

    ^count = length(rows)
    :ok
  end

  defp established(instance, token, athanor_id) do
    with {:ok, ctx} <-
           Sanctum.Caller.establish(instance, token,
             focus: athanor_id,
             entry: :loopback,
             via: :screen
           ),
         do: {:ok, %{ctx | client_ip: "127.0.0.1"}}
  end

  defp linked!(label) do
    {:ok, %{id: user_id}} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{label}-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    user_id
  end
end
