# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.CallTest do
  use ExUnit.Case, async: true

  alias Prima.Call

  test "a call is a function's canonical name and its args, and its bytes read back" do
    args = %{"city" => "Lisbon", "days" => 2.5, "units" => nil, "deep" => %{"a" => [1, -0.0]}}

    for function <- ["api#forecast", "model:chat/chat@1.0.0#chat", "ema"] do
      assert {:ok, call} = Call.new(function, args)
      assert call == %{"function" => function, "args" => args}
      assert {:ok, bytes} = Call.encode(call)
      assert {:ok, ^call} = Call.decode(bytes)
    end
  end

  test "a function that is not a canonical name, or args that are not an object, make no call" do
    assert {:error, :function} = Call.new("api#read_text", %{})
    assert {:error, :function} = Call.new(nil, %{})
    assert {:error, :args} = Call.new("api#x", [1])
    assert {:error, :args} = Call.new("api#x", nil)
  end

  test "bytes that are not exactly a call document are refused, naming why" do
    for {bytes, why} <- [
          {"not json", :not_json},
          {~s({"function":"api#x","args":{},"function":"api#y"}), :repeated_member},
          {~s({"function":"api#x","args":{"a":1,"a":2}}), :repeated_member},
          {~s(["api#x", {}]), :not_an_object},
          {~s({"function":"api#x"}), :unknown_member},
          {~s({"function":"api#x","params":{}}), :unknown_member},
          {~s({"function":"api#x","args":{},"type":"catalyst"}), :unknown_member},
          {~s({"operation":"run","params":{}}), :unknown_member},
          {~s({"function":"run!","args":{}}), :function},
          {~s({"function":"api#x","args":"{}"}), :args}
        ] do
      assert {:error, ^why} = Call.decode(bytes), bytes
    end
  end
end
