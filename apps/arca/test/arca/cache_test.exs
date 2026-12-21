# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CacheTest do
  use ExUnit.Case, async: false

  alias Arca.Cache
  alias Arca.Cache.Keys

  setup do
    Cache.init()

    on_exit(fn ->
      # Clean up test keys
      Cache.invalidate({:test, "key1"})
      Cache.invalidate({:test, "key2"})
    end)

    :ok
  end

  describe "init/0" do
    test "creates ETS table" do
      assert :ets.whereis(:arca_cache) != :undefined
    end

    test "is idempotent" do
      assert :ok = Cache.init()
      assert :ok = Cache.init()
    end
  end

  describe "get/1 and put/2" do
    test "returns :miss for absent key" do
      assert :miss = Cache.get({:test, "nonexistent"})
    end

    test "stores and retrieves a value" do
      :ok = Cache.put({:test, "key1"}, %{data: "hello"})
      assert {:ok, %{data: "hello"}} = Cache.get({:test, "key1"})
    end

    test "returns :miss for expired key" do
      :ok = Cache.put({:test, "key1"}, "value", 1)
      # sleep-ok: the entry's 1 ms lifespan runs out before the get
      Process.sleep(5)
      assert :miss = Cache.get({:test, "key1"})
    end

    test "overwrites existing value" do
      :ok = Cache.put({:test, "key1"}, "first")
      :ok = Cache.put({:test, "key1"}, "second")
      assert {:ok, "second"} = Cache.get({:test, "key1"})
    end
  end

  describe "update/3" do
    test "gives what is kept, nil for none or an expired one, and keeps the answer" do
      key = {:test, "key1"}
      assert Cache.update(key, 60_000, &{:was, &1}) == :ok
      assert Cache.get(key) == {:ok, {:was, nil}}
      assert Cache.update(key, 60_000, &{:was, &1}) == :ok
      assert Cache.get(key) == {:ok, {:was, {:was, nil}}}
      :ok = Cache.put(key, "value", 0)
      assert Cache.update(key, 60_000, &{:was, &1}) == :ok
      assert Cache.get(key) == {:ok, {:was, nil}}
    end

    # A value written while another adds to it is given again, so neither's
    # part is lost.
    test "two that add to one value at an instant each keep their part" do
      key = {:test, "key1"}
      :ok = Cache.put(key, %{one: 0})
      test = self()

      first =
        Task.async(fn ->
          Cache.update(key, 60_000, fn kept ->
            send(test, {:read, kept})

            receive do
              :go -> Map.put(kept, :two, 2)
            after
              5_000 -> kept
            end
          end)
        end)

      assert_receive {:read, %{one: 0}}, 5_000
      :ok = Cache.update(key, 60_000, &Map.put(&1, :one, 1))
      send(first.pid, :go)
      assert_receive {:read, %{one: 1}}, 5_000
      send(first.pid, :go)
      assert Task.await(first) == :ok
      assert Cache.get(key) == {:ok, %{one: 1, two: 2}}
    end
  end

  describe "put/3 with custom TTL" do
    test "respects custom TTL" do
      :ok = Cache.put({:test, "key1"}, "value", 100_000)
      assert {:ok, "value"} = Cache.get({:test, "key1"})
    end
  end

  describe "match/1" do
    test "returns matching entries by key pattern" do
      :ok = Cache.put({:session, "user_1", "sess_a"}, %{name: "a"}, 60_000)
      :ok = Cache.put({:session, "user_1", "sess_b"}, %{name: "b"}, 60_000)
      :ok = Cache.put({:session, "user_2", "sess_c"}, %{name: "c"}, 60_000)

      results = Cache.match({:session, "user_1", :_})
      assert length(results) == 2

      names = Enum.map(results, fn {_key, val} -> val.name end) |> Enum.sort()
      assert names == ["a", "b"]
    end

    test "excludes expired entries" do
      :ok = Cache.put({:session, "user_3", "fresh"}, "yes", 60_000)
      :ok = Cache.put({:session, "user_3", "stale"}, "no", 1)
      # sleep-ok: the stale entry's 1 ms lifespan runs out before the match
      Process.sleep(5)

      results = Cache.match({:session, "user_3", :_})
      assert length(results) == 1
      assert [{_, "yes"}] = results
    end

    test "returns empty list when no matches" do
      assert Cache.match({:no_such_type, :_}) == []
    end
  end

  describe "delete_match/1" do
    test "deletes all entries matching pattern" do
      :ok = Cache.put({:session, "s1"}, "data1", 60_000)
      :ok = Cache.put({:session, "s2"}, "data2", 60_000)
      :ok = Cache.put({:other, "o1"}, "keep", 60_000)

      :ok = Cache.delete_match({:session, :_})

      assert :miss = Cache.get({:session, "s1"})
      assert :miss = Cache.get({:session, "s2"})
      assert {:ok, "keep"} = Cache.get({:other, "o1"})
    end

    test "succeeds when no entries match" do
      assert :ok = Cache.delete_match({:nonexistent, :_})
    end
  end

  describe "invalidate/1" do
    test "removes cached value" do
      :ok = Cache.put({:test, "key1"}, "value")
      assert {:ok, "value"} = Cache.get({:test, "key1"})

      :ok = Cache.invalidate({:test, "key1"})
      assert :miss = Cache.get({:test, "key1"})
    end

    test "succeeds for absent key" do
      assert :ok = Cache.invalidate({:test, "nonexistent"})
    end
  end

  describe "the unreachable-identity key (Arca.Cache.Keys)" do
    @identifier "per_" <> String.duplicate("a", 64)
    @other "per_" <> String.duplicate("b", 64)

    test "is one entry per identifier, matched by its family and CYFR" do
      key = Keys.identity_unreachable(instance(), @identifier)
      :ok = Cache.delete_match(Keys.match_identity_unreachable(instance()))
      on_exit(fn -> Cache.delete_match(Keys.match_identity_unreachable(instance())) end)

      assert key == Keys.identity_unreachable(instance(), @identifier)
      refute key == Keys.identity_unreachable(instance(), @other)

      :ok = Cache.put(key, :unreachable, 15_000)
      :ok = Cache.put(Keys.identity_unreachable(instance(), @other), :unreachable, 15_000)
      :ok = Cache.put({:test, "key1"}, "kept")

      assert {:ok, :unreachable} = Cache.get(key)

      assert Cache.match(Keys.match_identity_unreachable(instance()))
             |> Enum.map(&elem(&1, 0))
             |> Enum.sort() ==
               Enum.sort([key, Keys.identity_unreachable(instance(), @other)])

      :ok = Cache.delete_match(Keys.match_identity_unreachable(instance()))
      assert :miss = Cache.get(key)
      assert {:ok, "kept"} = Cache.get({:test, "key1"})
    end

    test "names the CYFR and the identifier, in a family of its own" do
      %Prima.Instance{id: id} = instance()

      assert Keys.identity_unreachable(instance(), @identifier) ==
               {:identity_unreachable, id, @identifier}

      assert Keys.match_identity_unreachable(instance()) == {:identity_unreachable, id, :_}
    end
  end

  describe "two CYFRs holding the same local ids" do
    # A and B: two CYFRs of this server, each with an athanor of the same
    # id; the keys are pure, so B needs no opening.
    setup do
      a = instance()

      b = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      {:ok, a: Prima.Actor.in_athanor(a, "ath_same"), b: Prima.Actor.in_athanor(b, "ath_same")}
    end

    # Every athanor-keyed shape, built for one actor.
    defp every_key(actor) do
      [
        Keys.activation(actor, "node", "sha256:r"),
        Keys.registry_epoch(actor),
        Keys.entry_meta(actor, "r:local.demo:0.1.0"),
        Keys.exec_events(actor, "exe_same"),
        Keys.external_tools(actor),
        Keys.external_tools_epoch(actor),
        Keys.athanor_usage(actor),
        Keys.scope_usage_bytes(actor, "public"),
        Keys.scope_usage_files(actor, "public"),
        Keys.tincture_scan_running(actor),
        Keys.brain_known(actor, "row_same", 1, :standing)
      ]
    end

    defp every_match(actor) do
      [
        Keys.match_activation(actor),
        Keys.match_entry_meta(actor),
        Keys.match_scope_usage(actor),
        Keys.match_brain_known(actor, "row_same")
      ]
    end

    test "an entry's cached facts put under A are not read under B", %{a: a, b: b} do
      on_exit(fn -> for key <- every_key(a) ++ every_key(b), do: Cache.invalidate(key) end)

      for key <- every_key(a), do: :ok = Cache.put(key, {:a, key})

      # B reads none of A's rows, under any shape, nor matches one.
      assert Enum.map(every_key(b), &Cache.get/1) == List.duplicate(:miss, 11)
      assert Enum.flat_map(every_match(b), &Cache.match/1) == []

      # B's clearing of its own athanor's rows leaves every row of A's.
      for pattern <- every_match(b), do: :ok = Cache.delete_match(pattern)
      assert Enum.map(every_key(a), &Cache.get/1) == Enum.map(every_key(a), &{:ok, {:a, &1}})

      # And A's rows are found by A's patterns.
      assert length(Enum.flat_map(every_match(a), &Cache.match/1)) == 5
    end

    test "each shape names its CYFR around the athanor's own key", %{a: a, b: b} do
      for {key_a, key_b} <- Enum.zip(every_key(a), every_key(b)) do
        assert {id_a, inner} = key_a
        assert {id_b, ^inner} = key_b
        assert {id_a, id_b} == {a.instance.id, b.instance.id}
      end
    end

    # Each kind's rows, put under its own key function, are what
    # match_every/1 of that kind finds: the patterns' arities agree with
    # the key functions for every kind.
    test "match_every/1 matches a kind's rows of every athanor and CYFR", %{a: a, b: b} do
      keys = every_key(a) ++ every_key(b)
      on_exit(fn -> for key <- keys, do: Cache.invalidate(key) end)

      for key <- keys, do: :ok = Cache.put(key, :row)
      by_kind = Enum.group_by(keys, fn {_id, inner} -> elem(inner, 0) end)

      # Each kind's pattern finds this test's rows of that kind, and only
      # rows of that kind (the suite's CYFR holds other tests' rows too).
      found = fn kind ->
        matched = for {key, _value} <- Cache.match(Keys.match_every(kind)), do: key

        {Enum.sort(Enum.filter(matched, &(&1 in keys))),
         Enum.all?(matched, &match?({_id, inner} when elem(inner, 0) == kind, &1))}
      end

      assert Map.new(by_kind, fn {kind, _keys} -> {kind, found.(kind)} end) ==
               Map.new(by_kind, fn {kind, keys} -> {kind, {Enum.sort(keys), true}} end)

      assert map_size(by_kind) == 10

      :ok = Cache.delete_match(Keys.match_every(:entry_meta))

      assert {Cache.get(Keys.entry_meta(a, "r:local.demo:0.1.0")),
              Cache.get(Keys.entry_meta(b, "r:local.demo:0.1.0"))} == {:miss, :miss}

      assert {:ok, :row} = Cache.get(Keys.athanor_usage(b))
    end
  end

  describe "an opening's end" do
    # C and D: two CYFRs of this server that are not open, each with an
    # athanor of the same id, so forgetting one touches no open CYFR's rows.
    setup do
      [c, d] =
        for _cyfr <- 1..2,
            do: %Prima.Instance{
              id: Prima.Instance.new_id(),
              activation: Prima.Instance.new_activation()
            }

      {:ok, c: Prima.Actor.in_athanor(c, "ath_same"), d: Prima.Actor.in_athanor(d, "ath_same")}
    end

    # Every row a CYFR's opening may leave: each athanor-keyed shape, a
    # key an owner spells around the CYFR's id, the established memo and
    # the unreachable-identity pause.
    defp every_row(actor) do
      every_key(actor) ++
        [
          {actor.instance.id, {:model_catalog, actor.athanor_id}},
          Keys.established(actor.instance, "hash_same", "focus_same"),
          Keys.identity_unreachable(actor.instance, "per_same")
        ]
    end

    test "forget/1 deletes every row of one CYFR, and none of another's or of verified content",
         %{c: c, d: d} do
      content = Keys.wasm_bytes("sha256:forget-#{System.unique_integer([:positive])}")
      rows = every_row(c) ++ every_row(d) ++ [content]
      on_exit(fn -> for key <- rows, do: Cache.invalidate(key) end)
      for key <- rows, do: :ok = Cache.put(key, {:row, key})

      assert :ok = Cache.forget(c.instance)

      assert Enum.map(every_row(c), &Cache.get/1) == List.duplicate(:miss, 14)

      assert Enum.map(every_row(d) ++ [content], &Cache.get/1) ==
               Enum.map(every_row(d) ++ [content], &{:ok, {:row, &1}})
    end

    test "close/1 forgets its CYFR's rows, unless another opening of the CYFR is open here",
         %{c: c} do
      # The suite's CYFR is open under its activation: a close of an
      # earlier one deletes nothing of the open one's.
      live = Prima.Actor.in_athanor(instance(), "ath_close_#{System.unique_integer([:positive])}")
      stale = %{instance() | activation: Prima.Instance.new_activation()}
      rows = [Keys.athanor_usage(live), Keys.athanor_usage(c)]
      on_exit(fn -> for key <- rows, do: Cache.invalidate(key) end)
      for key <- rows, do: :ok = Cache.put(key, :row)

      assert :ok = Cache.close(stale)
      assert {:ok, :row} = Cache.get(Keys.athanor_usage(live))

      # C has no opening open here: its close forgets its rows.
      assert :ok = Cache.close(c.instance)
      assert :miss = Cache.get(Keys.athanor_usage(c))
      assert {:ok, :row} = Cache.get(Keys.athanor_usage(live))
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
end
