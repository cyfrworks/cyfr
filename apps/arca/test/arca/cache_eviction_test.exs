# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CacheEvictionTest do
  # Eviction runs on Arca.Cache.Sweeper's timer, not the put/3 hot path.
  use ExUnit.Case, async: false

  test "the sweeper removes expired entries; fresh entries survive" do
    table = Arca.Cache.table_name()

    # The Sweeper's own timer, every minute, would remove the expired rows
    # before the case's probe; held until the case ends, the case's sweep
    # is the only one.
    on_exit(fn -> :sys.resume(Arca.Cache.Sweeper) end)
    :ok = :sys.suspend(Arca.Cache.Sweeper)

    for i <- 1..5, do: Arca.Cache.put({:eviction_test, i}, "value_#{i}", 1)
    Arca.Cache.put({:eviction_test, :fresh}, "keep", 60_000)
    # sleep-ok: the five entries' 1 ms lifespan runs out, so the sweep finds them expired
    Process.sleep(10)

    # Expired rows stay physically present until a sweep — get/1 would
    # lazy-delete them, so probe ETS directly to prove the sweeper did the work.
    assert :ets.lookup(table, {:eviction_test, 1}) != []

    removed = Arca.Cache.Sweeper.sweep()
    assert removed >= 5

    assert :ets.lookup(table, {:eviction_test, 1}) == []
    assert {:ok, "keep"} = Arca.Cache.get({:eviction_test, :fresh})

    Arca.Cache.invalidate({:eviction_test, :fresh})
  end

  test "binary values are bounded in bytes, oldest-expiring evicted first" do
    original = Application.get_env(:arca, :cache_max_binary_bytes)
    Application.put_env(:arca, :cache_max_binary_bytes, 1_000)

    on_exit(fn ->
      if original,
        do: Application.put_env(:arca, :cache_max_binary_bytes, original),
        else: Application.delete_env(:arca, :cache_max_binary_bytes)

      for tag <- [:old, :mid, :new], do: Arca.Cache.invalidate({:bytes_test, tag})
    end)

    # Clear the shared cache so unrelated entries cannot affect eviction order.
    table = Arca.Cache.table_name()

    for {key, value, _expires_at} <- :ets.tab2list(table), is_binary(value) do
      :ets.delete(table, key)
    end

    blob = String.duplicate("b", 600)
    # Distinct TTLs order eviction: the entry cap sorts by expiry, so under
    # a 1000-byte budget the two nearest-to-expiry blobs go first.
    Arca.Cache.put({:bytes_test, :old}, blob, 10_000)
    Arca.Cache.put({:bytes_test, :mid}, blob, 20_000)
    Arca.Cache.put({:bytes_test, :new}, blob, 30_000)

    Arca.Cache.Sweeper.sweep()

    assert Arca.Cache.get({:bytes_test, :old}) == :miss
    assert Arca.Cache.get({:bytes_test, :mid}) == :miss
    assert {:ok, _} = Arca.Cache.get({:bytes_test, :new})
  end

  # Over the entry cap, the sweeper evicts caches and spares sign-in state
  # and scan locks, of every CYFR: a key of one CYFR's thing is its id
  # around the key's own shape (`Arca.Cache.Keys`, and `Sanctum.CyfrCache`,
  # spelled here as it writes), and the kind spared is the inner key's.
  test "over the cap, A's and B's sign-in tickets and scan locks stay while caches are evicted" do
    a = Arca.Test.SuiteBoot.instance()
    b = %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}
    by_a = Prima.Actor.in_athanor(a, "ath_same")
    by_b = Prima.Actor.in_athanor(b, "ath_same")

    # The same local ids in each: a state, a ticket, a challenge.
    spared = fn instance, actor ->
      [
        {instance.id, {:vault_oauth_pending, "state_same"}},
        {instance.id, {:device_ticket, "digest_same"}},
        {instance.id, {:login_passkey_ticket, "ticket_same"}},
        Arca.Cache.Keys.established(instance, "hash_same", "focus_same"),
        Arca.Cache.Keys.tincture_scan_running(actor)
      ]
    end

    cached = fn actor -> [Arca.Cache.Keys.entry_meta(actor, "r:local.demo:0.1.0")] end

    protected = spared.(a, by_a) ++ spared.(b, by_b)
    evictable = cached.(by_a) ++ cached.(by_b)
    fillers = for i <- 1..Arca.Cache.max_entries(), do: {:eviction_filler, i}

    on_exit(fn ->
      for key <- protected ++ evictable ++ fillers, do: Arca.Cache.invalidate(key)
    end)

    # Nearest to expiry first: without the spare, the sign-in state would
    # be the first rows evicted, then the caches; the fillers live longest.
    for key <- protected, do: :ok = Arca.Cache.put(key, :held, 30_000)
    for key <- evictable, do: :ok = Arca.Cache.put(key, :cached, 40_000)
    for key <- fillers, do: :ok = Arca.Cache.put(key, :filler, 600_000)

    Arca.Cache.Sweeper.sweep()

    assert Enum.map(protected, &Arca.Cache.get/1) == List.duplicate({:ok, :held}, 10)
    assert Enum.map(evictable, &Arca.Cache.get/1) == [:miss, :miss]
  end

  # A sign-in request and its new-passkey wait are what the login, setup
  # and invitation pages hold for whoever asks, with no account: bounded
  # per address alone, so they stay evictable, and the cap bounds the
  # table however many addresses ask. Evicted, the person is asked again.
  test "a stranger's sign-in requests past the cap leave the table at its cap, and the protected kinds stay" do
    table = Arca.Cache.table_name()
    instance = Arca.Test.SuiteBoot.instance()
    max = Arca.Cache.max_entries()

    protected = [
      {instance.id, {:vault_oauth_pending, "state_held"}},
      {instance.id, {:device_ticket, "digest_held"}},
      {instance.id, {:login_passkey_ticket, "ticket_held"}},
      Arca.Cache.Keys.established(instance, "hash_held", "focus_held"),
      Arca.Cache.Keys.tincture_scan_running(Prima.Actor.in_athanor(instance, "ath_held"))
    ]

    asked =
      for i <- 1..(max + 500) do
        if rem(i, 2) == 0,
          do: {instance.id, {:sign_in_request, "challenge_#{i}"}},
          else: {instance.id, {:sign_in_new_passkey, "per_#{i}", "ref_#{i}"}}
      end

    on_exit(fn -> for key <- protected ++ asked, do: Arca.Cache.invalidate(key) end)

    # The protected rows nearest to expiry: without the spare they would go first.
    for key <- protected, do: :ok = Arca.Cache.put(key, :held, 30_000)
    for key <- asked, do: :ok = Arca.Cache.put(key, %{request: :held}, 300_000)

    Arca.Cache.Sweeper.sweep()

    assert {:ets.info(table, :size) <= max, Enum.map(protected, &Arca.Cache.get/1)} ==
             {true, List.duplicate({:ok, :held}, 5)}
  end

  # A registry request is held as two rows (`Sanctum.SignIn`): the request
  # under its challenge and the challenge under the registry request's
  # nonce, put together with one lifetime. Its answer takes the nonce's row,
  # then the request's: over the cap both go, never the request alone
  # under a nonce that is spared.
  test "over the cap a registry request's nonce row goes with its request row" do
    instance = Arca.Test.SuiteBoot.instance()
    request = {instance.id, {:sign_in_request, "challenge_reg"}}
    nonce = {instance.id, {:sign_in_registry_nonce, "nonce_reg"}}
    fillers = for i <- 1..Arca.Cache.max_entries(), do: {:eviction_filler, i}
    on_exit(fn -> for key <- [request, nonce | fillers], do: Arca.Cache.invalidate(key) end)

    :ok = Arca.Cache.put(request, %{request: :held}, 30_000)
    :ok = Arca.Cache.put(nonce, "challenge_reg", 30_000)
    for key <- fillers, do: :ok = Arca.Cache.put(key, :filler, 600_000)

    Arca.Cache.Sweeper.sweep()

    assert {Arca.Cache.get(nonce), Arca.Cache.get(request)} == {:miss, :miss}
  end
end
