# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.LimitsTest do
  use ExUnit.Case, async: true

  alias Prima.Limits
  alias Prima.Limits.Ceiling

  doctest Prima.Limits

  @valid %{
    timeout: "30s",
    max_memory_bytes: 67_108_864,
    max_request_size: 1_048_576,
    max_response_size: 5_242_880,
    rate_limit: %{requests: 100, window: "1m"},
    max_concurrent_tasks: 1
  }

  # ============================================================================
  # Field lock — Limits and Ceiling cannot drift
  # ============================================================================

  describe "field lock" do
    test "the six limits, and no batch_timeout" do
      assert Limits.fields() ==
               [
                 :max_concurrent_tasks,
                 :max_memory_bytes,
                 :max_request_size,
                 :max_response_size,
                 :rate_limit,
                 :timeout
               ]
    end

    test "fields/0 equals Ceiling.clamped_fields/0" do
      assert Enum.sort(Limits.fields()) == Enum.sort(Ceiling.clamped_fields())
    end

    test "struct keys equal Ceiling.clamped_fields/0" do
      struct_keys = Map.keys(%Limits{}) -- [:__struct__]
      assert Enum.sort(struct_keys) == Enum.sort(Ceiling.clamped_fields())
    end
  end

  # ============================================================================
  # new/1
  # ============================================================================

  describe "new/1" do
    test "accepts a complete atom-keyed map" do
      assert {:ok, %Limits{} = limits} = Limits.new(@valid)
      assert limits.timeout == "30s"
      assert limits.max_memory_bytes == 67_108_864
      assert limits.rate_limit == %{requests: 100, window: "1m"}
    end

    test "requires every one of the six fields" do
      for field <- Limits.fields() do
        assert {:error, {:invalid_limit, ^field, "is required"}} =
                 @valid |> Map.delete(field) |> Limits.new(),
               "expected missing #{field} to be rejected"
      end
    end

    test "rejects negative durations" do
      # parse_duration accepts a leading minus, so "does it parse" alone let
      # "-1s" through — a deadline that already fired.
      for value <- ["-1s", "-500ms"] do
        assert {:error, {:invalid_limit, :timeout, msg}} =
                 @valid |> Map.put(:timeout, value) |> Limits.new()

        assert msg =~ "non-negative"
      end
    end

    test "rejects unknown keys" do
      assert {:error, {:invalid_limit, :unknown_field, _}} =
               @valid |> Map.put(:allowed_domains, ["x.com"]) |> Limits.new()

      assert {:error, {:invalid_limit, :unknown_field, _}} =
               @valid |> Map.put("is_public", true) |> Limits.new()
    end

    test "refuses limits that still name batch_timeout, in either spelling" do
      for key <- [:batch_timeout, "batch_timeout"] do
        assert Limits.new(Map.put(@valid, key, "5m")) ==
                 {:error, {:invalid_limit, :unknown_field, inspect(key)}}
      end
    end

    test "rejects the same field spelled twice" do
      assert {:error, {:invalid_limit, :timeout, "duplicate key"}} =
               @valid |> Map.put("timeout", "1m") |> Limits.new()
    end

    test "rejects floats and negative integers on numeric fields" do
      assert {:error, {:invalid_limit, :max_memory_bytes, _}} =
               @valid |> Map.put(:max_memory_bytes, 1.5) |> Limits.new()

      assert {:error, {:invalid_limit, :max_concurrent_tasks, _}} =
               @valid |> Map.put(:max_concurrent_tasks, -1) |> Limits.new()

      assert {:error, {:invalid_limit, :max_request_size, _}} =
               @valid |> Map.put(:max_request_size, "big") |> Limits.new()
    end

    test "rejects unparseable durations" do
      assert {:error, {:invalid_limit, :timeout, _}} =
               @valid |> Map.put(:timeout, "soon") |> Limits.new()

      assert {:error, {:invalid_limit, :timeout, _}} =
               @valid |> Map.put(:timeout, 30) |> Limits.new()
    end

    test "validates rate_limit shape" do
      assert {:error, {:invalid_limit, :rate_limit, _}} =
               @valid |> Map.put(:rate_limit, nil) |> Limits.new()

      assert {:error, {:invalid_limit, :rate_limit, _}} =
               @valid |> Map.put(:rate_limit, %{requests: 100}) |> Limits.new()

      assert {:error, {:invalid_limit, :rate_limit, _}} =
               @valid
               |> Map.put(:rate_limit, %{requests: 100, window: "1m", burst: 5})
               |> Limits.new()

      assert {:error, {:invalid_limit, :rate_limit, _}} =
               @valid |> Map.put(:rate_limit, %{requests: -1, window: "1m"}) |> Limits.new()

      assert {:error, {:invalid_limit, :rate_limit, _}} =
               @valid |> Map.put(:rate_limit, %{requests: 100, window: "never"}) |> Limits.new()
    end

    test "a rate-limit window must be positive" do
      # `parse_duration` accepts a leading minus, and the limiter computes its
      # window as `now - window_ms`: at zero nothing is ever in the window, and
      # negative moves the window into the future, so either spelling counts
      # nothing and the limit never fires. The duration fields already refuse
      # a negative for the same reason; this one did not.
      for window <- ["0s", "0ms", "-1s", "-1m"] do
        assert {:error, {:invalid_limit, :rate_limit, _}} =
                 @valid
                 |> Map.put(:rate_limit, %{requests: 100, window: window})
                 |> Limits.new(),
               "#{window} was accepted as a rate-limit window"
      end

      assert {:ok, _} =
               @valid |> Map.put(:rate_limit, %{requests: 100, window: "1ms"}) |> Limits.new()
    end

    test "normalizes string-keyed rate_limit to atom keys" do
      {:ok, limits} =
        @valid
        |> Map.put(:rate_limit, %{"requests" => 7, "window" => "10s"})
        |> Limits.new()

      assert limits.rate_limit == %{requests: 7, window: "10s"}
    end

    test "rejects non-map input" do
      assert {:error, {:invalid_limit, :input, _}} = Limits.new("30s")
      assert {:error, {:invalid_limit, :input, _}} = Limits.new(nil)
    end
  end

  # ============================================================================
  # Duration accessors
  # ============================================================================

  describe "duration accessors" do
    test "timeout_ms/1 parses to milliseconds" do
      {:ok, limits} = Limits.new(%{@valid | timeout: "15m"})
      assert Limits.timeout_ms(limits) == {:ok, 900_000}
    end
  end

  # ============================================================================
  # Clamp — delegated to the one Ceiling implementation
  # ============================================================================

  describe "clamp/2" do
    @ceiling %{
      timeout: "10s",
      max_memory_bytes: 1_000_000,
      max_request_size: 500_000,
      max_response_size: 2_000_000,
      rate_limit_requests: 50,
      max_concurrent_tasks: 3
    }

    test "clamps every field that exceeds the ceiling" do
      {:ok, limits} = Limits.new(@valid)
      clamped = Limits.clamp(limits, @ceiling)

      assert clamped.timeout == "10s"
      assert clamped.max_memory_bytes == 1_000_000
      assert clamped.max_request_size == 500_000
      assert clamped.max_response_size == 2_000_000
      assert clamped.rate_limit == %{requests: 50, window: "1m"}
      assert clamped.max_concurrent_tasks == 1
    end

    test "leaves fields at or under the ceiling untouched" do
      {:ok, limits} = Limits.new(@valid)
      assert Limits.clamp(limits, %{}) == limits

      roomy = Map.put(@ceiling, :max_concurrent_tasks, 10)
      assert Limits.clamp(limits, roomy).max_concurrent_tasks == 1
    end
  end

  # ============================================================================
  # parse_duration/1: one number, one unit
  # ============================================================================

  describe "parse_duration/1's grammar" do
    test "a duration carries exactly one unit suffix" do
      for loose <- ~w(5mm 30ss 500msms 1hh 5ms5ms) do
        assert {:error, _} = Limits.parse_duration(loose), loose
      end

      assert Limits.parse_duration("5m") == {:ok, 300_000}
      assert Limits.parse_duration("500ms") == {:ok, 500}
    end

    test "inner garbage is still rejected" do
      assert {:error, _} = Limits.parse_duration("5m30s")
      assert {:error, _} = Limits.parse_duration("1.5m")
      assert {:error, _} = Limits.parse_duration("30 s")
    end
  end

  # ============================================================================
  # The default
  # ============================================================================

  describe "defaults/0" do
    # These literals are the only source of the default; the pin is what
    # keeps a refactor from silently loosening what an empty ask grants.
    test "one default for every node, its timeout 3 minutes" do
      assert Limits.defaults() == %Limits{
               timeout: "3m",
               max_memory_bytes: 64 * 1024 * 1024,
               max_request_size: 1_048_576,
               max_response_size: 5_242_880,
               rate_limit: %{requests: 100, window: "1m"},
               max_concurrent_tasks: 10
             }
    end

    test "the default is a complete, valid Limits" do
      limits = Limits.defaults()
      assert {:ok, ^limits} = limits |> Limits.to_map() |> Limits.new()
    end
  end
end
