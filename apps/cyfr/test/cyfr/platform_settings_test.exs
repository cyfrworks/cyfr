# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.PlatformSettingsTest do
  @moduledoc """
  The platform settings as the host runs them (`Cyfr.Platform.Settings`):
  the opening's read, the compare-and-set writes and their refusals, the
  listing, and the environment's pins, which Arca's accessor answers over
  a stored row. What acts on the whole machine is no platform setting: a
  name of one is unknown, and a row of one left in a file is ignored.

  The pins and the installed declaration are process-wide, so this file
  runs alone and puts each back.
  """

  use ExUnit.Case, async: false

  alias Arca.PlatformSettings, as: Store
  alias Cyfr.Platform.Settings

  # The names that left the platform settings for the machine's
  # environment (`Cyfr.Platform.Settings.Roster.machine/0`).
  @machine ~w(log_level opus_max_concurrent opus_max_concurrent_per_tenant
              locus_runtime_watch_poll_ms locus_runtime_watch_misses
              locus_backends_lease_ms locus_backends_idle_ms athanor_program_memory_bytes
              mcp_rate_limit_max mcp_rate_limit_window_ms api_rate_limit_max
              api_rate_limit_window_ms webhook_per_ip_rate_limit_max)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # Registered first, so it runs last: after the pins are put back, the
    # declaration is installed with them again.
    on_exit(fn -> Cyfr.Test.Settings.install!() end)
    Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [])
    instance = Arca.Test.SuiteBoot.instance()
    Store.invalidate(instance, :all)

    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: "ops-#{System.unique_integer([:positive])}",
        provider: "github",
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        platform_admin: true,
        via: :screen
      )

    {:ok, ctx: ctx, instance: instance}
  end

  defp revision do
    {:ok, %{revision: revision}} = Store.all(Arca.Test.SuiteBoot.instance())
    revision
  end

  # A row written behind the settings' back, as an earlier release left
  # one: no validator and no roster in between.
  defp row!(key, value), do: text_row!(key, Jason.encode!(value))

  # A row holding `text` as written, JSON or not.
  defp text_row!(key, text) do
    now = DateTime.utc_now()

    {1, _} =
      Arca.Repo.insert_all(Store.Row, [
        %{key: key, value: text, revision: revision(), set_by: "ops", set_at: now}
      ])

    :ok
  end

  describe "set and reset" do
    test "set validates through the roster, records who, and raises the revision", %{
      ctx: ctx,
      instance: instance
    } do
      before = revision()

      assert {:ok, %{key: "health_ready_cache_ms", value: 240, revision: next}} =
               Settings.set(ctx, "health_ready_cache_ms", "240")

      assert next == before + 1

      assert {:ok, %{value: 240, set_by: set_by, revision: ^next}} =
               Store.get(instance, "health_ready_cache_ms")

      assert set_by == ctx.user_id
      assert Store.effective(instance, "health_ready_cache_ms") == {:ok, 240}
    end

    test "a value under a limit's floor is refused naming its range, and nothing is written",
         %{ctx: ctx, instance: instance} do
      before = revision()

      assert Settings.set(ctx, "decision_retention_days", "0") ==
               {:error,
                {:invalid, "decision_retention_days",
                 "must be a whole number of days from 1 to 36500"}}

      assert {:error, {:invalid, "frame_invocation_max", _form}} =
               Settings.set(ctx, "frame_invocation_max", "0")

      assert Store.get(instance, "decision_retention_days") == {:error, :not_found}
      assert revision() == before
    end

    test "a key the roster does not declare is refused", %{ctx: ctx} do
      assert Settings.set(ctx, "no_such_setting", "1") == {:error, :unknown_key}
      assert Settings.reset(ctx, "no_such_setting") == {:error, :unknown_key}
    end

    test "what acts on the whole machine is no setting: each name is unknown, and nothing is written",
         %{ctx: ctx, instance: instance} do
      level = Logger.level()
      before = revision()

      for key <- @machine do
        assert Settings.set(ctx, key, "1") == {:error, :unknown_key}
        assert Settings.reset(ctx, key) == {:error, :unknown_key}
        assert Store.get(instance, key) == {:error, :not_found}
      end

      assert Settings.set(ctx, "log_level", "debug") == {:error, :unknown_key}
      assert Logger.level() == level
      assert revision() == before
    end

    test "a key the environment pins is refused for set and reset", %{
      ctx: ctx,
      instance: instance
    } do
      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [{"max_athanors", 5}])

      assert Settings.set(ctx, "max_athanors", "9") == {:error, :pinned}
      assert Settings.reset(ctx, "max_athanors") == {:error, :pinned}
      assert Store.get(instance, "max_athanors") == {:error, :not_found}
    end

    test "two writers against one revision: the second is refused stale", %{
      ctx: ctx,
      instance: instance
    } do
      read = revision()

      assert {:ok, _} = Settings.set(ctx, "device_label", "first", revision: read)

      assert Settings.set(ctx, "device_label", "second", revision: read) ==
               {:error, :stale}

      assert {:ok, %{value: "first"}} = Store.get(instance, "device_label")
    end

    test "a set carrying the revision read before a reset is refused stale", %{
      ctx: ctx,
      instance: instance
    } do
      assert {:ok, %{revision: set_at}} = Settings.set(ctx, "session_ttl_hours", "24")

      assert {:ok, %{revision: reset_at}} =
               Settings.reset(ctx, "session_ttl_hours", revision: set_at)

      assert reset_at == set_at + 1

      assert Settings.set(ctx, "session_ttl_hours", "48", revision: set_at) == {:error, :stale}
      assert Store.get(instance, "session_ttl_hours") == {:error, :not_found}
      assert Store.effective(instance, "session_ttl_hours") == {:ok, 720}
    end

    test "a cap set refuses the next creation over it, with no restart", %{
      ctx: ctx,
      instance: instance
    } do
      {:ok, count} = Sanctum.Tenancy.Athanors.count(instance)

      mint = fn ->
        n = System.unique_integer([:positive])

        Sanctum.Tenancy.Athanors.create(instance, %{
          name: "Capped",
          slug: "capped-#{n}",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: ctx.user_id
        })
      end

      assert {:ok, _} = Settings.set(ctx, "max_athanors", count + 1)
      assert {:ok, _} = mint.()

      assert {:error, {:limit_reached, :max_athanors, cap}} = mint.()
      assert cap == count + 1

      # Reset reads the default again, which is no cap.
      assert {:ok, _} = Settings.reset(ctx, "max_athanors")
      assert {:ok, _} = mint.()
    end

    test "a store that cannot write refuses the set and leaves the running value", %{
      ctx: ctx,
      instance: instance
    } do
      assert {:ok, %{revision: at}} = Settings.set(ctx, "health_ready_cache_ms", "1000")
      assert Store.effective(instance, "health_ready_cache_ms") == {:ok, 1000}

      Arca.Repo.query!("DROP TABLE platform_settings")

      ExUnit.CaptureLog.capture_log(fn ->
        assert Settings.set(ctx, "health_ready_cache_ms", "2000", revision: at) ==
                 {:error, :unavailable}

        assert Settings.set(ctx, "health_ready_cache_ms", "2000") == {:error, :unavailable}
      end)

      assert Store.effective(instance, "health_ready_cache_ms") == {:ok, 1000}
    end
  end

  describe "list" do
    test "each setting's value and source, and the store revision", %{
      ctx: ctx,
      instance: instance
    } do
      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [{"max_athanors", 5}])
      assert {:ok, _} = Settings.set(ctx, "health_ready_cache_ms", "240")

      assert {:ok, listing} = Settings.list(instance)
      assert listing.revision == revision()
      assert length(listing.settings) == length(Cyfr.Platform.Settings.Roster.entries())

      by_key = Map.new(listing.settings, &{&1.key, &1})

      assert %{source: "environment", value: 5} = by_key["max_athanors"]

      assert %{source: "administrator", value: 240, set_by: set_by, revision: at} =
               by_key["health_ready_cache_ms"]

      assert set_by == ctx.user_id and at == listing.revision

      assert %{source: "default", value: 1000, default: 1000} =
               by_key["max_schedules_per_athanor"]

      for key <- @machine, do: refute(Map.has_key?(by_key, key))
    end

    test "each setting's name, sentence, part and its value as a person reads it, and the parts in order",
         %{ctx: ctx, instance: instance} do
      assert {:ok, _} = Settings.set(ctx, "program_silence_ms", "90500")
      assert {:ok, listing} = Settings.list(instance)

      assert [%{group: "people", title: "People and chats"} | _] = listing.groups
      assert List.last(listing.groups) == %{group: "advanced", title: "Advanced"}

      by_key = Map.new(listing.settings, &{&1.key, &1})

      assert %{
               label: "Signed out after idle",
               group: "sign_in",
               unit: "hours",
               value: 720,
               shown_value: 30,
               shown_unit: "days"
             } = by_key["session_ttl_hours"]

      assert by_key["session_ttl_hours"].help =~ "0 never signs anyone out"

      # No whole number of minutes: it reads in the unit it is stored in.
      assert %{value: 90_500, shown_value: 90_500, shown_unit: "milliseconds"} =
               by_key["program_silence_ms"]

      assert %{unit: nil, shown_value: 10_000, shown_unit: nil, empty: "10,000"} =
               by_key["max_athanors"]

      assert by_key["session_ttl_hours"].empty == "30"
      assert by_key["athanor_storage_bytes"].empty == "No limit"

      assert %{unit: "bytes", shown_value: nil, shown_unit: "gigabytes"} =
               by_key["athanor_storage_bytes"]

      groups = Enum.map(listing.groups, & &1.group)
      for setting <- listing.settings, do: assert(setting.group in groups)
    end

    test "a stored row of a name that left the settings is ignored: listed nowhere, read by nothing",
         %{instance: instance} do
      level = Logger.level()
      :ok = row!("log_level", "debug")
      :ok = row!("mcp_rate_limit_max", 1)

      assert Settings.check_store!(instance) == :ok
      assert {:ok, %{settings: settings}} = Settings.list(instance)
      refute Enum.any?(settings, &(&1.key in ["log_level", "mcp_rate_limit_max"]))
      assert Store.effective(instance, "log_level") == {:error, :unknown_key}
      assert Logger.level() == level
      assert Cyfr.RuntimeConfig.rate_limit(:mcp) == {120, 60_000}
    end

    test "a stored row of a name that left the settings is never decoded: text that is not JSON opens and lists",
         %{instance: instance} do
      :ok = text_row!("log_level", "debug, not JSON")

      assert Settings.check_store!(instance) == :ok
      assert {:ok, %{settings: [_ | _]}} = Settings.list(instance)
    end

    test "a store that cannot answer is unavailable", %{instance: instance} do
      Arca.Repo.query!("DROP TABLE platform_settings")

      ExUnit.CaptureLog.capture_log(fn ->
        assert Settings.list(instance) == {:error, :unavailable}
      end)
    end
  end

  describe "the environment's pins" do
    test "a pinned key reads its pin through the accessor, over a stored row; unpinned, the row again",
         %{ctx: ctx, instance: instance} do
      assert {:ok, _} = Settings.set(ctx, "max_schedules_per_athanor", "7")
      assert Store.effective(instance, "max_schedules_per_athanor") == {:ok, 7}

      pins = [{"max_schedules_per_athanor", 3}, {"max_feeds_per_athanor", 4}]
      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, pins)
      Settings.install!()

      assert Store.effective(instance, "max_schedules_per_athanor") == {:ok, 3}
      assert Store.effective(instance, "max_feeds_per_athanor") == {:ok, 4}

      # The pin removed and the declaration installed again: the value an
      # administrator stored before answers, and with none stored the default.
      Prima.Test.Env.put_app_env(:cyfr, :deployment_pinned, [])
      Settings.install!()

      assert Store.effective(instance, "max_schedules_per_athanor") == {:ok, 7}
      assert Store.effective(instance, "max_feeds_per_athanor") == {:ok, 1000}
    end
  end

  describe "the opening's read" do
    test "reads the store, and an unreadable store refuses the opening", %{instance: instance} do
      assert Settings.check_store!(instance) == :ok
      Arca.Repo.query!("DROP TABLE platform_settings")

      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise RuntimeError,
                     ~r/platform settings could not be read/,
                     fn -> Settings.check_store!(instance) end
      end)
    end

    test "a current setting's row that does not read refuses the opening", %{instance: instance} do
      :ok = text_row!("session_ttl_hours", "24, not JSON")

      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise RuntimeError,
                     ~r/platform settings could not be read/,
                     fn -> Settings.check_store!(instance) end
      end)
    end
  end

  describe "a value in the unit a person reads" do
    alias Cyfr.Platform.Settings.Roster

    test "is stored multiplied out, and read back divided, exactly", %{ctx: ctx} do
      for {key, typed, unit, stored} <- [
            {"session_ttl_hours", "7", "days", 168},
            {"program_silence_ms", "45", "minutes", 2_700_000},
            {"webhook_idempotency_ttl_seconds", "48", "hours", 172_800},
            {"health_ready_cache_ms", "0", "seconds", 0},
            {"athanor_storage_bytes", "2", "gigabytes", 2_000_000_000},
            {"clock_skew_seconds", "90", "seconds", 90}
          ] do
        assert {:ok, %{value: ^stored}} = Settings.set(ctx, key, typed, unit: unit), key
        assert Store.effective(ctx.instance, key) == {:ok, stored}

        {:ok, entry} = Roster.fetch(key)
        assert Settings.shown(entry, stored) == {String.to_integer(typed), entry.shown}
      end
    end

    # The owner words a range in the unit a value was written in by
    # reading the validator's own sentence: every setting read in another
    # unit than it stores has a validator whose refusal it can so word.
    test "a number past any setting's range, written in the unit a person reads, is refused in that unit",
         %{ctx: ctx} do
      for %{unit: unit, shown: shown} = entry <- Roster.entries(), unit != shown do
        assert {:error, {:invalid, key, form}} =
                 Settings.set(ctx, entry.key, "999999999999999999", unit: "#{shown}")

        assert key == entry.key
        assert form =~ ~r/\Amust be from [\d,]+ to [\d,]+ #{shown}\z/, "#{entry.key}: #{form}"
      end
    end

    # A write another came before is stale whatever it carries.
    test "a stale write is refused as stale before its value is read", %{ctx: ctx} do
      stale = revision()
      assert {:ok, _} = Settings.set(ctx, "frame_invocation_max", "240")

      for {raw, opts} <- [{"0.01", [unit: "days"]}, {"half", []}, {"2", [unit: "weeks"]}] do
        assert Settings.set(ctx, "session_ttl_hours", raw, [revision: stale] ++ opts) ==
                 {:error, :stale},
               raw
      end
    end

    test "written in the stored unit, or with no unit named, is the value itself", %{ctx: ctx} do
      assert {:ok, %{value: 90_500}} =
               Settings.set(ctx, "program_silence_ms", "90500", unit: "milliseconds")

      assert {:ok, %{value: 120_000}} = Settings.set(ctx, "program_silence_ms", "120000")
    end

    test "a decimal that comes to a whole stored number is taken, exactly", %{ctx: ctx} do
      for {key, typed, unit, stored} <- [
            {"session_ttl_hours", "0.5", "days", 12},
            {"session_ttl_hours", "1.25", "days", 30},
            {"program_silence_ms", "1.5", "minutes", 90_000},
            {"athanor_storage_bytes", "0.5", "gigabytes", 500_000_000},
            {"session_ttl_hours", " +4 ", "days", 96}
          ] do
        assert {:ok, %{value: ^stored}} = Settings.set(ctx, key, typed, unit: unit), typed
        assert Store.effective(ctx.instance, key) == {:ok, stored}
      end
    end

    # A gigabyte is 1,000,000,000 bytes, and a stored count that is no
    # whole number of them reads in bytes, with the default beside it in
    # the unit the value is read in.
    test "a stored value that is no whole number of the shown unit reads in its stored unit, its placeholder with it",
         %{ctx: ctx, instance: instance} do
      assert {:ok, _} = Settings.set(ctx, "athanor_storage_bytes", "1073741824")
      assert {:ok, _} = Settings.set(ctx, "session_ttl_hours", "49")
      assert {:ok, %{settings: settings}} = Settings.list(instance)
      by_key = Map.new(settings, &{&1.key, &1})

      assert %{shown_value: 1_073_741_824, shown_unit: "bytes"} = by_key["athanor_storage_bytes"]

      # 30 days is what an emptied field goes back to: 720 beside "hours".
      assert %{shown_value: 49, shown_unit: "hours", empty: "720"} = by_key["session_ttl_hours"]

      assert {:ok, _} = Settings.set(ctx, "session_ttl_hours", "48")
      assert {:ok, %{settings: settings}} = Settings.list(instance)

      assert %{shown_value: 2, shown_unit: "days", empty: "30"} =
               Enum.find(settings, &(&1.key == "session_ttl_hours"))
    end

    test "that does not convert exactly is refused, and nothing is written", %{ctx: ctx} do
      before = revision()

      for typed <- ["half", "-2", "", "1e3", "1.", ".5", "1.5.2"] do
        assert Settings.set(ctx, "session_ttl_hours", typed, unit: "days") ==
                 {:error, {:invalid, "session_ttl_hours", "must be a number of days"}},
               typed
      end

      for typed <- ["0.01", "1.3", "0.33"] do
        assert Settings.set(ctx, "session_ttl_hours", typed, unit: "days") ==
                 {:error, {:invalid, "session_ttl_hours", "must come to a whole number of hours"}},
               typed
      end

      assert Settings.set(ctx, "session_ttl_hours", "2", unit: "weeks") ==
               {:error, {:invalid, "session_ttl_hours", "is written in days or hours"}}

      # The range is the validator's still, on the converted value, and is
      # said in the unit the value was written in.
      assert Settings.set(ctx, "program_silence_ms", "0", unit: "minutes") ==
               {:error, {:invalid, "program_silence_ms", "must be from 1 to 1,440 minutes"}}

      assert Settings.set(ctx, "session_ttl_hours", "999999", unit: "days") ==
               {:error, {:invalid, "session_ttl_hours", "must be from 0 to 36,500 days"}}

      # Written in the stored unit, it is the validator's own sentence.
      assert {:error, {:invalid, "session_ttl_hours", "must be a whole number of hours" <> _}} =
               Settings.set(ctx, "session_ttl_hours", "999999999")

      assert revision() == before
    end
  end
end
