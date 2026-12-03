# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Instance.WireTest do
  @moduledoc """
  The ids sent to Locus name their CYFR (`Prima.Instance.Wire`), held to
  the vectors every side reads (`tests/fixtures/instance_wire.json`): each
  encoding is the one written there and decodes back to its CYFR and local
  id; the same local id of two CYFRs encodes to two ids; every refusal is
  refused; an assignment's ids naming two CYFRs decode to none.
  """

  use ExUnit.Case, async: true

  alias Prima.Instance.Wire

  @vectors Path.expand("../../../../tests/fixtures/instance_wire.json", __DIR__)

  defp vectors, do: @vectors |> File.read!() |> Jason.decode!()

  defp instance(id), do: %Prima.Instance{id: id, activation: Prima.Instance.new_activation()}

  test "every vector instance is a CYFR's id" do
    assert [_a, _b] = ids = vectors()["instances"]
    assert Enum.all?(ids, &Prima.Instance.valid_id?/1)
  end

  test "an athanor, execution or attempt id encodes as its vector and decodes back" do
    for %{"name" => name, "instance" => id, "local" => local, "wire" => wire} <-
          vectors()["encode"] do
      assert Wire.encode(id, local) == wire, name
      assert Wire.encode(instance(id), local) == wire, name
      assert Wire.decode(wire) == {:ok, {id, local}}, name
      assert byte_size(wire) <= 256, name
    end
  end

  test "a local id of the longest the producers take encodes to the wire's longest" do
    longest = Enum.find(vectors()["encode"], &(byte_size(&1["local"]) == Wire.max_local_bytes()))
    assert byte_size(longest["wire"]) == 256
  end

  test "a kept folder encodes as its vector and decodes back" do
    for %{"name" => name, "instance" => id, "local" => local, "wire" => wire} <-
          vectors()["encode_home"] do
      assert Wire.encode_home(id, local) == wire, name
      assert Wire.encode_home(instance(id), local) == wire, name
      assert Wire.decode_home(wire) == {:ok, {id, local}}, name
    end
  end

  test "the same local id of two CYFRs is two ids on the wire" do
    [a, b] = vectors()["instances"]

    for {form, rows} <- [encode: vectors()["encode"], encode_home: vectors()["encode_home"]],
        %{"instance" => ^a, "local" => local} <- rows,
        Enum.any?(rows, &(&1["instance"] == b and &1["local"] == local)) do
      assert apply(Wire, form, [a, local]) != apply(Wire, form, [b, local])
    end
  end

  test "every refused id decodes to nothing" do
    for %{"name" => name, "wire" => wire} <- vectors()["decode_refused"],
        do: assert(Wire.decode(wire) == :error, name)

    for %{"name" => name, "wire" => wire} <- vectors()["decode_home_refused"],
        do: assert(Wire.decode_home(wire) == :error, name)
  end

  test "an id past the wire's bound is refused by both decodings" do
    for %{"name" => name, "wire" => wire} <- vectors()["over_bound"] do
      assert byte_size(wire) == 257, name
      assert Wire.decode(wire) == :error, name
    end

    for %{"name" => name, "wire" => wire} <- vectors()["home_over_bound"],
        do: assert(Wire.decode_home(wire) == :error, name)
  end

  test "an assignment's ids decode to their one CYFR, and to none when they name two" do
    %{"one_cyfr" => one, "two_cyfrs" => two} = vectors()["assignments"]
    fields = ~w(athanor_id execution_id attempt parent_execution_id root_execution_id)

    assert Wire.decode_all(Enum.map(fields, &one["ids"][&1])) ==
             {:ok, {one["instance"], Enum.map(fields, &one["locals"][&1])}}

    assert Wire.decode_all(Enum.map(fields, &two["ids"][&1])) == :error
  end

  test "a producer takes a local id of 1 to 239 printable bytes and refuses any other" do
    longest = String.duplicate("x", Wire.max_local_bytes())

    for id <- ["a", longest, "exec_01a09fee-0a11-7c3e-9d0f-6b2d1e8a4c55"] do
      assert Wire.local?(id)
      assert Wire.local!(id, :execution_id) == id
    end

    for id <- [longest <> "x", "", "a b", "a\n", nil, 1] do
      refute Wire.local?(id)

      assert_raise ArgumentError,
                   "attempt is no id the worker wire carries: 1 to 239 printable bytes",
                   fn ->
                     Wire.local!(id, :attempt)
                   end
    end
  end

  test "what is not text decodes to nothing" do
    for term <- [nil, 1, :atom, ["abcdefghijklmnop/a"]] do
      assert Wire.decode(term) == :error
      assert Wire.decode_home(term) == :error
    end

    assert Wire.decode_all([]) == :error
  end
end
