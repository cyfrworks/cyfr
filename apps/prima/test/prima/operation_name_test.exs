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
  @not_a_name "What was sent is not an operation's name, tool.action."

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

    test "what is not a name is refused with one fixed sentence, never raised" do
      for sent <- ["vault/create", "srv:x", "a.b.c", {"a.b", "c"}, {"a", 1}, nil] do
        assert OperationName.call(sent, %{}) == {:error, {:invalid_argument, @not_a_name}}
      end
    end

    test "nothing a caller sent comes back in the sentence" do
      for sent <- ["marker-name.text", {"marker-name", "text"}, "marker_.text"] do
        assert {:error, {:invalid_argument, sentence}} = OperationName.call(sent, %{})
        refute sentence =~ "marker"
      end
    end
  end

  # Each Prima reader of a name reads the one grammar: a part with a
  # hyphen, a double underscore or a trailing underscore, which the
  # tincture grammar these readers used admitted, is refused at each, and
  # a name of the grammar passes.
  describe "the readers of a name" do
    @old_only ~w(a-b.c a__b.c a_.c)

    test "a tincture manifest's actions" do
      for name <- @old_only do
        assert {:error, {:invalid_tincture, _}} =
                 Prima.Manifest.Tincture.from_manifest(%{"tincture" => %{"actions" => [name]}}),
               name
      end

      assert {:ok, %{actions: ["vault.create"]}} =
               Prima.Manifest.Tincture.from_manifest(%{
                 "tincture" => %{"actions" => ["vault.create"]}
               })
    end

    test "a confirmation's record and its preview" do
      record = confirmation_record()
      assert {:ok, _} = Prima.Confirmation.decode(record)
      assert {:ok, _} = Prima.Confirmation.Preview.decode(record["preview"])

      # The record's own operation is read before its preview's is
      # compared with it, so each reader is held apart.
      for name <- @old_only do
        assert {:error, {:invalid_field, "operation"}} =
                 Prima.Confirmation.decode(Map.put(record, "operation", name)),
               name

        assert {:error, {:invalid_field, "operation"}} =
                 Prima.Confirmation.Preview.decode(Map.put(record["preview"], "operation", name)),
               name
      end
    end

    test "a device's intent" do
      intent = &Prima.Device.encode({:intent, %{id: "int_names", operation: &1, args: %{}}})
      assert {:ok, {:intent, _}} = Prima.Device.decode(intent.("vault.create"), :glass)

      for name <- @old_only do
        assert {:error, {:invalid_field, "operation"}} =
                 Prima.Device.decode(intent.(name), :glass),
               name
      end
    end

    test "a frame's request and its action" do
      action = &Prima.TinctureWire.request(:action, %{operation: &1, args: %{}})
      assert Prima.TinctureWire.request_operation?("vault.create")
      assert {:ok, _} = Prima.TinctureWire.decode_request(:action, action.("vault.create"))

      for name <- @old_only do
        refute Prima.TinctureWire.request_operation?(name), name
        assert {:error, _} = Prima.TinctureWire.decode_request(:action, action.(name)), name
      end
    end
  end

  defp confirmation_record do
    @vector
    |> Path.dirname()
    |> Path.join("confirmation.json")
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("record")
  end
end
