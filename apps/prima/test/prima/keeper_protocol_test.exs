# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.KeeperProtocolTest do
  @moduledoc """
  What the control plane holds a program's definition to is the keeper's
  own: the reserved names and request ceilings this side spells are the
  shared vectors' (`tests/fixtures/keeper_protocol.json`, which the
  keeper's Go suite, `internal/protocol`, reads whole), and the athanor
  id's grammar there is `Prima.RunnerControl`'s.
  """

  use ExUnit.Case, async: true

  alias Prima.{KeeperProtocol, RunnerControl}

  # Read as this module compiles, so a checkout without the file fails
  # here, naming it, rather than running without the vectors.
  @vectors Path.expand("../../../../tests/fixtures/keeper_protocol.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  test "the reserved names and the request ceilings are the vectors'" do
    assert @vectors["reserved_env"] == KeeperProtocol.reserved_env_names()
    assert @vectors["reserved_env_prefixes"] == KeeperProtocol.reserved_env_prefixes()

    assert @vectors["request_bounds"] ==
             Map.new(KeeperProtocol.request_bounds(), fn {k, v} -> {to_string(k), v} end)

    assert KeeperProtocol.max_pty_size() == @vectors["request_bounds"]["max_pty_size"]
  end

  test "a spawn's hosts are distinct exact hostnames, at most the ceiling's" do
    max = @vectors["request_bounds"]["max_hosts"]
    hosts = for n <- 1..max, do: "h#{n}.example"

    assert KeeperProtocol.valid_hosts?(hosts)
    refute KeeperProtocol.valid_hosts?(["h0.example" | hosts])
    refute KeeperProtocol.valid_hosts?([])
    refute KeeperProtocol.valid_hosts?(["a.example", "a.example"])
    refute KeeperProtocol.valid_hosts?(["*.example"])
  end

  test "the athanor id's grammar is Prima.RunnerControl's, which the keeper and the cyfr command hold too" do
    ids = @vectors["athanor_ids"]

    for {list, want} <- [{ids["valid"], true}, {ids["invalid"], false}], id <- list do
      raw = Base.decode16!(id["hex"], case: :lower)

      assert Regex.match?(RunnerControl.athanor_id_pattern(), raw) == want,
             "athanor_id_pattern/0 on #{id["why"]} (#{inspect(raw)}): want #{want}"
    end
  end
end
