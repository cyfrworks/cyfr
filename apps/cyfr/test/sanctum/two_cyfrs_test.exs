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

  alias Arca.Schemas.{Athanor, DirectoryHead, FrameCredential, PersonIdentity, Session, User}
  alias Cyfr.Test.Instances
  alias Sanctum.Cipher
  alias Sanctum.Link
  alias Sanctum.TinctureAuth
  alias Sanctum.Vault.OAuthGrant

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    :ok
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
    ctx = Sanctum.Context.internal(a, athanor_id: "ath_twin_grant", scope: :athanor)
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
              authenticated: true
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
      mirror!(from(s in Session, where: s.user_id == ^user.id))

      {:ok, ctx_a} = established(a, session.token, athanor_id)
      {:ok, ctx_b} = established(b, session.token, athanor_id)
      %{a: a, b: b, ctx_a: ctx_a, ctx_b: ctx_b}
    end

    test "A's asset credential is refused at B before any row is read, though B mints its own for the same rows",
         %{a: a, b: b, ctx_a: ctx_a, ctx_b: ctx_b} do
      {:ok, %{credential: at_a}} = TinctureAuth.mint_asset_credential(ctx_a, @digest)
      {:ok, %{credential: at_b}} = TinctureAuth.mint_asset_credential(ctx_b, @digest)

      assert {:ok, %{user_id: user_id}} = TinctureAuth.verify_asset_credential(b, at_b, @at)
      assert user_id == ctx_a.user_id

      assert {:error, :invalid_credential} = TinctureAuth.verify_asset_credential(b, at_a, @at)
      assert {:error, :invalid_credential} = TinctureAuth.verify_asset_credential(a, at_b, @at)
      assert {:ok, %{user_id: ^user_id}} = TinctureAuth.verify_asset_credential(a, at_a, @at)
    end

    test "A's frame credential is refused at B before any row is read, though B holds its row",
         %{a: a, b: b, ctx_a: ctx_a} do
      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(ctx_a, @tincture, @digest, 1, "frm_twin")

      mirror!(from(f in FrameCredential, where: f.id == ^id))
      at_b = Prima.Actor.in_athanor(b, ctx_a.athanor_id)
      assert {:ok, %{state: "active"}} = Arca.FrameCredentials.get(at_b, id)

      assert {:error, :invalid_credential} = TinctureAuth.verify_frame_credential(b, bearer, @at)

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_frame_credential(b, bearer, [held: true] ++ @at)

      assert {:ok, %{id: ^id}} = TinctureAuth.verify_frame_credential(a, bearer, @at)
    end
  end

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
           Sanctum.Caller.establish(instance, token, focus: athanor_id, entry: :loopback),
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
