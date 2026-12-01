# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.InstanceTest do
  use ExUnit.Case, async: true

  alias Prima.Instance

  describe "the id" do
    test "is 16 characters of lowercase base32, minted fresh each time" do
      ids = for _ <- 1..64, do: Instance.new_id()

      for id <- ids do
        assert id =~ ~r/\A[a-z2-7]{16}\z/
        assert Instance.valid_id?(id)
        assert {:ok, <<_::80>>} = Base.decode32(id, case: :lower, padding: false)
      end

      assert length(Enum.uniq(ids)) == length(ids)
    end

    test "is refused in any other spelling" do
      for other <- [
            nil,
            "",
            String.duplicate("a", 15),
            String.duplicate("a", 17),
            String.duplicate("A", 16),
            String.duplicate("a", 15) <> "1",
            String.duplicate("a", 15) <> "8",
            String.duplicate("a", 15) <> "=",
            String.duplicate("a", 16) <> "\n",
            Instance.new_activation(),
            :aaaaaaaaaaaaaaaa
          ] do
        refute Instance.valid_id?(other), "accepted #{inspect(other)}"
      end
    end
  end

  describe "the activation" do
    test "is 26 characters of lowercase base32 of 16 random bytes, never repeated" do
      activations = for _ <- 1..64, do: Instance.new_activation()

      for activation <- activations do
        assert activation =~ ~r/\A[a-z2-7]{26}\z/
        assert Instance.valid_activation?(activation)
        assert {:ok, <<_::128>>} = Base.decode32(activation, case: :lower, padding: false)
      end

      assert length(Enum.uniq(activations)) == length(activations)
    end

    test "is refused in any other spelling" do
      for other <- [
            nil,
            "",
            Instance.new_id(),
            String.duplicate("A", 26),
            String.duplicate("a", 27)
          ] do
        refute Instance.valid_activation?(other), "accepted #{inspect(other)}"
      end
    end
  end

  test "both keys are enforced" do
    assert_raise ArgumentError, fn -> struct!(Instance, id: Instance.new_id()) end
    assert_raise ArgumentError, fn -> struct!(Instance, activation: Instance.new_activation()) end
  end

  describe "comparing" do
    setup do
      id = Instance.new_id()
      %{one: %Instance{id: id, activation: Instance.new_activation()}, id: id}
    end

    test "the same opening is the same and the same CYFR", %{one: one} do
      copy = %Instance{id: one.id, activation: one.activation}
      assert Instance.same?(one, copy)
      assert Instance.same_cyfr?(one, copy)
    end

    test "another opening of the same CYFR is the same CYFR and not the same opening",
         %{one: one, id: id} do
      next = %Instance{id: id, activation: Instance.new_activation()}
      refute Instance.same?(one, next)
      assert Instance.same_cyfr?(one, next)
    end

    test "another CYFR under the same activation is neither", %{one: one} do
      other = %Instance{id: Instance.new_id(), activation: one.activation}
      refute Instance.same?(one, other)
      refute Instance.same_cyfr?(one, other)
    end
  end
end
