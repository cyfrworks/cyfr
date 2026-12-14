# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.JsonTest do
  use ExUnit.Case, async: true

  describe "decode_strict!/1" do
    test "answers what decode/1 answers for a text without a repeated member" do
      text = ~s({"a":[1,{"b":null,"c":"d"}],"e":9007199254740993,"f":-0.0,"~/":true})

      assert Prima.Json.decode_strict!(text) == elem(Prima.Json.decode(text), 1)
      assert Prima.Json.decode_strict!(text)["e"] == 9_007_199_254_740_993
      assert Prima.Json.decode_strict!(~s([{"a":1},{"a":1}])) == [%{"a" => 1}, %{"a" => 1}]
    end

    test "refuses a repeated member at any depth, naming its JSON Pointer" do
      for {text, pointer} <- [
            {~s({"a":1,"a":1}), "/a"},
            {~s({"a":1,"b":2,"a":3}), "/a"},
            {~s({"x":[0,{"y":{"a":1,"a":2}}]}), "/x/1/y/a"},
            {~s([{"k/~":1,"k/~":1}]), "/0/k~1~0"}
          ] do
        assert_raise ArgumentError, "repeated member at " <> pointer, fn ->
          Prima.Json.decode_strict!(text)
        end
      end
    end

    test "refuses a text that is not JSON" do
      assert_raise Jason.DecodeError, fn -> Prima.Json.decode_strict!(~s({"a":1)) end
    end
  end

  # Jason raises, rather than answering an error, for a map key that is no
  # string and for an improper list: encoding that raises is encoding that
  # failed, said so and never raised.
  describe "encode/1 and safe_encode/1" do
    test "say so for a value whose encoding raises" do
      for value <- [%{entry: %{{:key, 1} => 12}}, %{items: [1 | 2]}, self()] do
        assert Prima.Json.encode(value) == {:error, :unencodable}, inspect(value)
        assert Prima.Json.safe_encode(value) == ~s({"_encoding_error":"value not encodable"})
      end

      assert Prima.Json.encode(%{"n" => 1}) == {:ok, ~s({"n":1})}
    end
  end
end
