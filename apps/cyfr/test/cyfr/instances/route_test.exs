# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.RouteTest do
  use ExUnit.Case, async: true

  alias Cyfr.Instances.Route

  test "the routing key is the host name alone, lowercased, with no port and no trailing dot" do
    for {given, key} <- [
          {"cyfr.example.com", "cyfr.example.com"},
          {"CYFR.Example.COM", "cyfr.example.com"},
          {"cyfr.example.com.", "cyfr.example.com"},
          {"cyfr.example.com:8443", "cyfr.example.com"},
          {"Cyfr.Example.com.:443", "cyfr.example.com"},
          {"localhost", "localhost"},
          {"127.0.0.1:4000", "127.0.0.1"},
          {"[::1]", "[::1]"},
          {"[::1]:4000", "[::1]"},
          {"::1", "::1"}
        ] do
      assert Route.routing_host(given) == key, "#{given} keyed as #{Route.routing_host(given)}"
    end
  end

  test "two origins that differ only by port share one key" do
    assert Route.routing_host("a.example:1") == Route.routing_host("a.example:2")
  end

  test "a route is built with its host keyed, for each entry" do
    for entry <- Route.entries() do
      assert %Route{entry: ^entry, host: "a.example", peer: nil} =
               Route.new(entry, "A.example.:80")
    end

    assert %Route{entry: :tunnel, peer: "peer-key"} = Route.new(:tunnel, "h", "peer-key")
    assert_raise FunctionClauseError, fn -> apply(Route, :new, [:elsewhere, "a.example"]) end
  end
end
