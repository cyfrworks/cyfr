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
end
