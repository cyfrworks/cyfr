# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.JsonFormTest do
  @moduledoc """
  The JSON form of a reagent's typed functions, held to the shared vectors
  (`tests/fixtures/json_form.json`): each type's schema is the one derived
  from its notation, each functions document is `functions/2`'s answer
  from its WIT folder's and binary's `wasm-tools` outputs, each folder
  that differs from its binary is refused naming the first difference,
  and each function's schemas are `schema/1`'s. The values the runner
  accepts and refuses are the other sides' to check; this test holds that
  every case says why it is there, every refusal names its fault, and the
  file's numbers read exactly.
  """

  use ExUnit.Case, async: true

  alias Prima.JsonForm

  # Read as this module compiles, so a checkout without the file fails
  # here, naming it, rather than running without the vectors. Jason keeps
  # an integer of any size exact and -0.0's sign.
  @vectors Path.expand("../../../../tests/fixtures/json_form.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @sections ~w(types functions mismatches schemas)

  describe "the vectors" do
    test "carry exactly the sections this test reads, none empty" do
      assert @vectors |> Map.keys() |> Enum.sort() == Enum.sort(["comment" | @sections])

      for section <- @sections do
        assert @vectors[section] not in [nil, []], "#{section} is empty"
      end
    end

    test "say why each case is there, and name each refusal's fault by a JSON Pointer" do
      for section <- @sections, %{} = vector <- @vectors[section] do
        assert is_binary(vector["why"]) and vector["why"] != "", "#{section}: #{inspect(vector)}"

        for %{"json" => json} = refused <- Map.get(vector, "refuse", []) do
          path = refused["path"]

          assert is_binary(path) and (path == "" or String.starts_with?(path, "/")),
                 "#{vector["why"]}: #{inspect(json)} names no fault"
        end
      end
    end

    test "read the numbers only their text holds exactly" do
      accepted = fn wit ->
        %{"accept" => accept} = Enum.find(@vectors["types"], &(&1["wit"] == wit))
        Enum.map(accept, & &1["json"])
      end

      assert 18_446_744_073_709_551_615 in accepted.("u64")
      assert 9_007_199_254_740_993 in accepted.("s64")

      assert Enum.any?(accepted.("f64"), &(is_float(&1) and <<&1::float>> == <<-0.0::float>>)),
             "-0.0 lost its sign"

      assert Enum.any?(accepted.("f64"), &(&1 === 0)), "-0 is not read as the integer 0"
    end
  end

  test "each type's schema is the one derived from its notation" do
    for %{"why" => why, "type" => type, "schema" => schema} <- @vectors["types"] do
      expected = if schema, do: {:ok, schema}, else: {:error, :no_json_form}
      assert JsonForm.type_schema(type) == expected, why
    end
  end

  test "each functions document is functions/2's answer for its folder and binary" do
    for %{"why" => why} = vector <- @vectors["functions"] do
      assert JsonForm.functions(vector["folder_json"], vector["binary_json"]) ==
               {:ok, vector["functions"]},
             why
    end
  end

  test "a folder that differs from its binary is refused, naming the first difference" do
    for %{"why" => why, "detail" => detail} = vector <- @vectors["mismatches"] do
      assert JsonForm.functions(vector["folder_json"], vector["binary_json"]) ==
               {:error, {:wit_mismatch, detail}},
             why
    end
  end

  test "each function's schemas are schema/1's" do
    listed = for %{"functions" => functions} <- @vectors["functions"], f <- functions, do: f

    for %{"why" => why, "function" => name, "schema" => schema} <- @vectors["schemas"] do
      function = Enum.find(listed, &(&1["name"] == name))
      assert function, "#{name} is in no functions document"
      expected = if schema, do: {:ok, schema}, else: {:error, :no_json_form}
      assert JsonForm.schema(function) == expected, why
    end
  end
end
