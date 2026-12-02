# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.TelemetryCatalogTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Pins the telemetry roster to `Cyfr.Telemetry.Catalog` in both directions.

  Every emitted event must have a catalog classification, and every
  catalog entry must have a producer.
  """

  alias Cyfr.Telemetry.Catalog
  alias Cyfr.Test.TelemetryInstance

  # apps/cyfr/test/cyfr -> umbrella root
  @umbrella_root Path.expand("../../../..", __DIR__)

  # An event literal: [:cyfr, :a, :b, ...] with at least two segments.
  @event_re ~r/\[:cyfr(?:,\s*:[a-z_0-9]+)+\]/

  defp source_events do
    source_files()
    |> Enum.flat_map(fn path ->
      code = Prima.Test.SourceTree.read(path)
      # Collapse formatting so a list wrapped across lines still matches.
      source = String.replace(code, ~r/\n\s*/, " ")

      Regex.scan(@event_re, source)
      |> Enum.map(fn [match] ->
        match
        |> String.trim_leading("[")
        |> String.trim_trailing("]")
        |> String.split(~r/,\s*/)
        |> Enum.map(&String.trim_leading(&1, ":"))
      end)
      |> Kernel.++(family_events(path))
    end)
    |> MapSet.new()
  end

  # A family's events where its producer passes `[prefix..., kind]` to
  # `:telemetry.execute` in the canonical form the one rule states
  # (`Cyfr.Test.TelemetryFamilies.scan/2`), as segment strings.
  defp family_events(path) do
    families(path).events
    |> Enum.map(fn event -> Enum.map(event, &Atom.to_string/1) end)
  end

  defp families(path),
    do:
      Cyfr.Test.TelemetryFamilies.scan(
        Prima.Test.SourceTree.quoted(path),
        Path.relative_to(path, @umbrella_root)
      )

  # Every family producer outside the canonical form, by file and line.
  defp unbounded_producers do
    for path <- source_files(), message <- families(path).unbounded, do: message
  end

  defp source_files do
    Prima.Test.SourceTree.files!(Path.join(@umbrella_root, "apps/*/lib/**/*.ex"))
    |> Enum.reject(&String.ends_with?(&1, "lib/cyfr/telemetry/catalog.ex"))
  end

  # Compared as segment strings, so a source event the catalog lacks is
  # never made an atom.
  test "every event named in source is catalogued, and none is stale" do
    assert unbounded_producers() == [], "a family producer outside the canonical form"
    found = source_events()
    catalogued = MapSet.new(Catalog.events(), fn event -> Enum.map(event, &Atom.to_string/1) end)

    uncatalogued = MapSet.difference(found, catalogued)
    stale = MapSet.difference(catalogued, found)

    assert MapSet.size(uncatalogued) == 0,
           "events in source but not in the catalog: #{inspect(MapSet.to_list(uncatalogued))}"

    assert MapSet.size(stale) == 0,
           "catalog entries with no source site: #{inspect(MapSet.to_list(stale))}"
  end

  # Every message a CYFR's consumers hear is that CYFR's: the bridge and
  # the projection reconciler drop an event that names none, so its
  # emitter must name it (`Cyfr.Test.TelemetryInstance`).
  test "every event the bridge or the projection reconciler consumes names its CYFR" do
    events = Catalog.consumed_by(:bridge) ++ Catalog.consumed_by(:projection)

    unnamed =
      for path <- source_files(),
          site <-
            TelemetryInstance.violations(
              Prima.Test.SourceTree.quoted(path),
              Path.relative_to(path, @umbrella_root),
              events
            ),
          do: site

    assert unnamed == [],
           "consumed events emitted without :instance in their metadata:\n" <>
             Enum.join(unnamed, "\n")
  end

  test "the CYFR rule refuses a planted emission that names none, and follows its metadata" do
    events = [[:cyfr, :planted, :changed]]

    planted = fn code ->
      TelemetryInstance.violations(Code.string_to_quoted!(code), "p", events)
    end

    named = """
    defmodule P do
      @event [:cyfr, :planted, :changed]
      def a(i), do: :telemetry.execute(@event, %{}, %{instance: i})
      def b(i), do: emit(%{instance: i, at: 1})
      def c(id), do: :telemetry.execute([:cyfr, :other], %{}, %{id: id})
      defp emit(meta), do: :telemetry.execute(@event, %{}, Map.put(meta, :b, 2))
    end
    """

    assert planted.(named) == []

    assert planted.(String.replace(named, "%{instance: i}", "%{id: i}")) == ["p:3"]
    assert planted.(String.replace(named, "%{instance: i, at: 1}", "%{at: 1}")) == ["p:6"]
  end

  test "every :operator disposition says why" do
    for event <- Catalog.consumed_by(:operator) do
      note = Catalog.note(event)

      assert is_binary(note) and note != "",
             "#{inspect(event)} is left to the operator without a reason"
    end
  end

  test "every catalogued event names at least one consumer" do
    for {event, %{consumers: consumers}} <- Catalog.all() do
      assert consumers != [], "#{inspect(event)} is a silent orphan"
    end
  end

  test "the audit handler attaches exactly the catalog's :audit roster" do
    for event <- Catalog.consumed_by(:audit) do
      ids = event |> :telemetry.list_handlers() |> Enum.map(& &1.id)

      assert Enum.any?(ids, &(is_binary(&1) and String.starts_with?(&1, "audit-"))),
             "no audit handler attached for #{inspect(event)}"
    end
  end

  # A share's durable changes are audited, and the bridge carries each to
  # the recipients in other athanors: one event per kind, the kinds the
  # emitter's own list, which the bus payload reads too.
  test "every share change is audited and bridged, one event per kind" do
    kinds = Prima.ShareKinds.all()

    assert Enum.sort(kinds) == Enum.sort(~w(created audience caps rebound rotated revoked)a)
    assert Cyfr.Bus.ShareChanged.kinds() == kinds

    events = for kind <- kinds, do: [:cyfr, :sanctum, :share, kind]

    assert Enum.filter(Catalog.events(), &match?([:cyfr, :sanctum, :share | _], &1)) ==
             Enum.sort(events)

    for event <- events do
      assert Catalog.all()[event] == %{consumers: [:audit, :bridge]}, inspect(event)
      assert event in Catalog.consumed_by(:audit)
      assert event in Catalog.consumed_by(:bridge)
    end
  end

  # Sending a copy is audited at each durable transition, a receipt that
  # lands or that the sweep fails among them, and the bridge carries each
  # to the people it concerns on their own topics.
  test "every file offer transition, landed receipt and failed receipt is audited and bridged" do
    events =
      for kind <- ~w(offered accepted declined withdrawn expired failed landed)a,
          do: [:cyfr, :arca, :file_offer, kind]

    assert Enum.filter(Catalog.events(), &match?([:cyfr, :arca, :file_offer | _], &1)) ==
             Enum.sort(events)

    for event <- events do
      assert Catalog.all()[event].consumers == [:audit, :bridge], inspect(event)
      assert event in Catalog.consumed_by(:audit)
      assert event in Catalog.consumed_by(:bridge)
    end
  end

  test "the telemetry bridge attaches exactly the catalog's :bridge roster" do
    assert Cyfr.TelemetryBridge.events() == Catalog.consumed_by(:bridge)

    attached =
      for %{id: {Cyfr.TelemetryBridge, event}, event_name: event} <- :telemetry.list_handlers([]),
          do: event

    assert Enum.sort(attached) == Catalog.consumed_by(:bridge)
  end

  test "the metric definitions cover exactly the catalog's :metrics roster" do
    metric_events =
      CyfrWeb.Telemetry.metrics()
      |> Enum.map(& &1.event_name)
      |> Enum.filter(&match?([:cyfr | _], &1))
      |> Enum.uniq()
      |> Enum.sort()

    assert metric_events == Catalog.consumed_by(:metrics)
  end

  # A completed schedule's note is kept from the committed bus message
  # (`Cyfr.Bus.ScheduleCompleted`), never from the telemetry event too: the
  # old `:notes` consumer is gone, and the bridge, which tells a schedule's
  # person its failing is settled, keeps no note.
  test "a completed schedule's telemetry has no consumer that keeps a note" do
    assert Catalog.consumed_by(:notes) == []
    assert Catalog.all()[[:cyfr, :schedules, :completed]].consumers == [:operator, :bridge]

    ids =
      [:cyfr, :schedules, :completed] |> :telemetry.list_handlers() |> Enum.map(& &1.id)

    refute Enum.any?(ids, &(is_binary(&1) and String.starts_with?(&1, "notes-")))
  end

  # What a started reconciler attaches is this roster exactly, and nothing
  # once it stops (`Compendium.ProjectionReconcilerTest`, "the process").
  test "the projection roster is the storage change notification alone" do
    assert Catalog.consumed_by(:projection) == [Arca.StorageProjectionChanges.event()]
  end

  test "the dedicated log attaches cover the catalog's :log roster" do
    for event <- Catalog.consumed_by(:log) do
      ids = event |> :telemetry.list_handlers() |> Enum.map(& &1.id)

      assert Enum.any?(ids, &(is_binary(&1) and String.contains?(&1, "-log"))),
             "no logger attach for #{inspect(event)}"
    end
  end
end
