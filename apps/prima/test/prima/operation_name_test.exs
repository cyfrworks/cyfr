# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.OperationNameTest do
  @moduledoc """
  An operation's one name (`Prima.OperationName`): its grammar, its one
  reader and writer, and the dotted door's conversion with its two
  sentences. Every operation the catalog declares, as the operation
  contract's vector lists them, round-trips.
  """
  use ExUnit.Case, async: true

  alias Prima.OperationName

  @vector Path.expand("../../../../tests/fixtures/operation_contract.json", __DIR__)
  @second_action "An operation's arguments name no action: its name does."

  test "a name of one dot between two parts is read as its tool and action" do
    assert OperationName.parse("vault.create") == {:ok, {"vault", "create"}}
    assert OperationName.parse("door.mark_admin") == {:ok, {"door", "mark_admin"}}
    assert OperationName.parse("a1.b2_c3") == {:ok, {"a1", "b2_c3"}}
  end

  test "anything else is not a name" do
    for name <-
          ~w(a.b.c srv:x.y Vault.create a-b.c vault. .x a__b.c a_.c _a.b 1a.b vault vault/create) ++
            ["", "vault .create", String.duplicate("a", 64) <> ".b", nil, 1, {"a", "b"}] do
      assert OperationName.parse(name) == :error, "#{inspect(name)} was read"
    end
  end

  test "a part is at most 63 characters" do
    assert OperationName.part?(String.duplicate("a", 63))
    refute OperationName.part?(String.duplicate("a", 64))
    refute OperationName.part?("a.b")
    refute OperationName.part?(:a)
  end

  test "every operation the catalog declares round-trips through its writer and reader" do
    operations = @vector |> File.read!() |> Jason.decode!() |> Map.fetch!("operations")
    assert length(operations) > 200

    for %{"tool" => tool, "action" => action} <- operations do
      name = OperationName.name(tool, action)
      assert name == tool <> "." <> action
      assert OperationName.parse(name) == {:ok, {tool, action}}
    end
  end

  test "the writer refuses a part outside the grammar" do
    for {tool, action} <- [{"a.b", "c"}, {"srv:x", "y"}, {"a", "B"}, {"a", ""}, {nil, "b"}] do
      assert_raise ArgumentError, fn -> OperationName.name(tool, action) end
    end
  end

  describe "call/2" do
    test "a name and its arguments reach the gate's form, the action among the arguments" do
      assert OperationName.call("vault.create", %{"name" => "x"}) ==
               {:ok, {"vault", %{"name" => "x", "action" => "create"}}}

      assert OperationName.call({"vault", "create"}, %{}) ==
               {:ok, {"vault", %{"action" => "create"}}}
    end

    test "arguments naming the same action are refused" do
      assert OperationName.call("vault.create", %{"name" => "x", "action" => "create"}) ==
               {:error, {:invalid_argument, @second_action}}
    end

    test "arguments naming another action are refused" do
      assert OperationName.call("vault.create", %{"action" => "list"}) ==
               {:error, {:invalid_argument, @second_action}}
    end

    test "arguments naming a null action are refused" do
      assert OperationName.call("vault.create", %{"action" => nil}) ==
               {:error, {:invalid_argument, @second_action}}

      assert OperationName.call({"vault", "create"}, %{"action" => nil}) ==
               {:error, {:invalid_argument, @second_action}}
    end

    test "what is not a name is refused, never raised" do
      for {sent, shown} <- [
            {"vault/create", "vault/create"},
            {"srv:x", "srv:x"},
            {"a.b.c", "a.b.c"},
            {{"a.b", "c"}, "a.b.c"},
            {{"a", 1}, "What was sent"},
            {nil, "What was sent"}
          ] do
        assert OperationName.call(sent, %{}) ==
                 {:error,
                  {:invalid_argument, "#{shown} is not an operation's name, tool.action."}}
      end
    end
  end
end
