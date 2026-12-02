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

  alias Cyfr.Test.Instances
  alias Sanctum.Cipher
  alias Sanctum.Link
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

  defp linked!(label) do
    {:ok, %{id: user_id}} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{label}-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    user_id
  end
end
