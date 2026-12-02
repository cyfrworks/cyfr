# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.RouteTest do
  use ExUnit.Case, async: true

  alias Cyfr.Instances.Route

  test "the routing key is the host name alone, lowercased, with no port and one trailing dot " <>
         "dropped" do
    for {given, key} <- [
          {"cyfr.example.com", "cyfr.example.com"},
          {"CYFR.Example.COM", "cyfr.example.com"},
          {"cyfr.example.com.", "cyfr.example.com"},
          {"cyfr.example.com:8443", "cyfr.example.com"},
          {"Cyfr.Example.com.:443", "cyfr.example.com"},
          {"localhost", "localhost"},
          {"127.0.0.1:4000", "127.0.0.1"}
        ] do
      assert Route.routing_host(given) == key, "#{given} keyed as #{Route.routing_host(given)}"
    end
  end

  test "an IPv6 literal has one key, bracketed, as a request's host and as an origin's host" do
    # `conn.host` keeps the brackets; `URI` drops them from an origin's host.
    assert URI.parse("http://[::1]:4000").host == "::1"

    for given <- ["[::1]", "[::1]:4000", "::1", " [::1]:443 "] do
      assert Route.routing_host(given) == "[::1]",
             "#{given} keyed as #{Route.routing_host(given)}"
    end

    assert Route.routing_host("[FD00::AB]:8443") == "[fd00::ab]"
    assert Route.routing_host("FD00::AB") == "[fd00::ab]"
  end

  test "a host with an empty label has no routing key, so it routes nowhere" do
    for given <- [
          "cyfr..example.com",
          ".cyfr.example.com",
          "cyfr.example.com..",
          "cyfr.example.com..:443",
          ".",
          "",
          ":443"
        ] do
      assert Route.routing_host(given) == "", "#{given} keyed as #{Route.routing_host(given)}"
    end
  end

  test "only a well-formed authority has a routing key: a port of digits, nothing after the bracket" do
    keyed =
      Map.new(
        [
          "cyfr.example.com:abc",
          "cyfr.example.com:",
          "cyfr.example.com:443x",
          "cyfr.example.com:-1",
          "cyfr.example.com:443:1",
          "[::1]junk",
          "[::1]:",
          "[::1]:x",
          "[::1]cyfr.example.com",
          "[cyfr.example.com]",
          "[::1",
          "cyfr example.com",
          "cyfr.example.com/path",
          "cyfr@example.com",
          "1:2:3"
        ],
        &{&1, Route.routing_host(&1)}
      )

    assert keyed == Map.new(keyed, fn {given, _key} -> {given, ""} end)

    for {given, key} <- [
          {"cyfr.example.com:443", "cyfr.example.com"},
          {"[::1]:4000", "[::1]"},
          {"[::1]", "[::1]"},
          {"::1", "[::1]"},
          {"cyfr_box-1.example.com", "cyfr_box-1.example.com"},
          {"127.0.0.1:4000", "127.0.0.1"}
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
