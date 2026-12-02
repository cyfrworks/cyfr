# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.OverlayTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), holding the
  same local ids, a unit's in-server lock is its CYFR's: A's writer held
  inside its publication of a unit keeps that unit against A's takers and
  none of B's, whose commit of the same athanor's same unit lands.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    _owners = Instances.checkout!()
    name = "two-cyfrs-#{System.unique_integer([:positive])}"
    {:ok, a: Instances.a(), b: b, unit: ["entries", "local", "r", name, "1.0.0"]}
  end

  defp commit(actor, unit, revision) do
    files = [{["cyfr-manifest.json"], ~s({"revision":"#{revision}"})}]
    Arca.Overlay.commit_unit(actor, unit, {:files, files}, cap: :exempt)
  end

  test "A's writer held inside its publication refuses A's taker and not B's",
       %{a: a, b: b, unit: unit} do
    by_a = Arca.Test.Actor.local(instance: a)
    by_b = Arca.Test.Actor.local(instance: b)
    {root, _key} = Arca.Storage.UnitLocator.unit_key(unit)
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)
    test_pid = self()

    # A's writer is parked at its commit's announcement, inside its
    # publication, holding the unit's lock; it alone carries the mark.
    :ok =
      :telemetry.attach(
        handler,
        Arca.StorageProjectionChanges.event(),
        fn _event, _measurements, metadata, _config ->
          if Process.get({__MODULE__, :park}) and metadata.root == root and not metadata.ready do
            send(test_pid, {:parked, self()})
            receive do: (:proceed -> :ok)
          end
        end,
        nil
      )

    writer =
      Task.async(fn ->
        Process.put({__MODULE__, :park}, true)
        commit(by_a, unit, "a")
      end)

    assert_receive {:parked, parked}, 30_000
    assert parked == writer.pid

    # A's taker is refused at once; B's, the same athanor and unit, lands.
    taken_by_a = commit(by_a, unit, "a2")
    taken_by_b = commit(by_b, unit, "b")
    assert {taken_by_a, match?({:ok, _written}, taken_by_b)} == {{:error, :stale_writer}, true}

    send(parked, :proceed)
    assert {:ok, _written} = Task.await(writer, 30_000)

    assert {Arca.get(by_a, unit ++ ["cyfr-manifest.json"]),
            Arca.get(by_b, unit ++ ["cyfr-manifest.json"])} ==
             {{:ok, ~s({"revision":"a"})}, {:ok, ~s({"revision":"b"})}}
  end
end
