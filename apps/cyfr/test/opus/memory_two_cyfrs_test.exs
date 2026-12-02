# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.MemoryTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), whose files
  hold the same athanor id, one report of the machine's use is kept per
  CYFR: each file stores the counters whose athanor names its CYFR
  (`Prima.Instance.Wire`) and none of the other's, and each file's cursor
  moves past the whole report.
  """

  use ExUnit.Case, async: false

  alias Arca.JobClaims
  alias Cyfr.Test.Instances
  alias Prima.Instance.Wire

  @athanor "ath_test"
  @endpoint "wrk_two_cyfrs"

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    _owners = Instances.checkout!()
    {:ok, a: Instances.a(), b: b}
  end

  test "each CYFR's file keeps its own counters of one report", %{a: a, b: b} do
    report = %{
      boot: String.duplicate("c", 32),
      budget: 8_000_000,
      work: 6_000_000,
      floor: 40,
      used: 2_000,
      wall: :given,
      counters: [counter(1, a, 40), counter(2, b, 900)],
      next: nil
    }

    endpoint = %{name: @endpoint, service: :runtime, ask: fn _after -> {:ok, report} end}

    for instance <- [a, b] do
      {:ok, claim} =
        JobClaims.claim(instance, "memory", JobClaims.instance_key(), "boot_test", 60_000)

      assert %{@endpoint => {:ok, 2}} = Opus.Memory.poll(instance, [endpoint], claim, :none)
    end

    assert [%{athanor_id: @athanor, bytes: 40}] = stored(a)
    assert [%{athanor_id: @athanor, bytes: 900}] = stored(b)
  end

  # A counter of `instance`'s athanor as the keeper reports it.
  defp counter(rev, instance, bytes) do
    %{
      rev: rev,
      day: Date.utc_today(),
      athanor: Wire.encode(instance, @athanor),
      kind: "run",
      subject: nil,
      bytes: bytes,
      mib_ms: 0,
      measured_ms: 0,
      peak_bytes: 0,
      cap: 0,
      machine: 0,
      either: 0
    }
  end

  defp stored(instance) do
    {:ok, counters} = Arca.MemoryRecord.counters(Prima.Actor.system(instance))
    Enum.filter(counters, &(&1.endpoint == @endpoint))
  end
end
