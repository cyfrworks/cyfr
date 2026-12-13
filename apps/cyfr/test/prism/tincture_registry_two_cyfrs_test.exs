# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.TinctureRegistryTwoCyfrsTest do
  @moduledoc """
  The console's tincture registry (`Prism.TinctureRegistry`) with two
  CYFRs open in one BEAM (`Cyfr.Test.Instances`), each holding an athanor
  of one id in its own file and its own storage, with tinctures of its
  own: one table serves both, and what one CYFR scans, reloads or closes
  is its own alone.

  The athanor is minted for each test under a fresh id, so the units its
  tests lay in the suite's storage root are read by no other test.
  """

  use ExUnit.Case, async: false

  alias Arca.Test.UnitFixtures
  alias Cyfr.Test.Instances
  alias Prism.TinctureRegistry

  @moduletag :capture_log

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup %{b: b} = tags do
    Instances.checkout!(tags)
    a = Instances.a()
    athanor_id = Prima.UUID7.generate_id("ath")
    owner = Prima.UUID7.generate_id(Prima.PersonId.prefix())

    for instance <- [a, b] do
      {:ok, _athanor} =
        Sanctum.Tenancy.Athanors.create(instance, %{
          id: athanor_id,
          owner_user_id: owner,
          name: "Shared id",
          slug: "shared-" <> String.slice(athanor_id, -8, 8),
          created_by: "test"
        })
    end

    lay!(a, athanor_id, "a-dash")
    lay!(b, athanor_id, "b-dash")

    name = :tincture_registry_two_cyfrs
    {:ok, pid} = TinctureRegistry.start_link(name: name)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    %{a: a, b: b, athanor_id: athanor_id, name: name}
  end

  # A tincture unit committed in `instance`'s athanor tree through the
  # facade, the one way a unit lands.
  defp lay!(instance, athanor_id, name) do
    UnitFixtures.tenant_entry!(fixture_ctx(instance, athanor_id), "t", "local", name, "0.1.0",
      manifest: %{
        "name" => name,
        "version" => "0.1.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<html></html>"}]
    )
  end

  defp fixture_ctx(instance, athanor_id),
    do:
      Sanctum.Context.build(
        instance: instance,
        user_id: "fixture",
        athanor_id: athanor_id,
        authenticated: true,
        via: :screen
      )

  defp reader(instance, athanor_id),
    do:
      Sanctum.Context.internal(instance,
        user_id: "_test",
        athanor_id: athanor_id,
        scope: :athanor,
        via: :system
      )

  defp listed(name, instance, athanor_id) do
    name
    |> TinctureRegistry.list_tinctures(reader(instance, athanor_id))
    |> Enum.map(& &1.name)
    |> Enum.sort()
  end

  # The rows and the marker the table holds for `instance`'s athanor.
  defp held(name, %Prima.Instance{id: id}, athanor_id) do
    %{
      rows: name |> :ets.match_object({{id, athanor_id, :_, :_}, :_}) |> Enum.sort(),
      marker: :ets.lookup(name, {:scanned, id, athanor_id})
    }
  end

  test "each CYFR lists its own athanor's tinctures under the same athanor id", %{
    a: a,
    b: b,
    athanor_id: athanor_id,
    name: name
  } do
    assert listed(name, a, athanor_id) == ["a-dash"]
    assert listed(name, b, athanor_id) == ["b-dash"]
    assert listed(name, a, athanor_id) == ["a-dash"]
  end

  test "reloading A's tinctures leaves B's rows and scan marker", %{
    a: a,
    b: b,
    athanor_id: athanor_id,
    name: name
  } do
    assert listed(name, a, athanor_id) == ["a-dash"]
    assert listed(name, b, athanor_id) == ["b-dash"]
    b_before = held(name, b, athanor_id)
    assert [_marker] = b_before.marker

    lay!(a, athanor_id, "a-more")
    :ok = TinctureRegistry.reload_athanor(name, a, athanor_id)

    assert held(name, b, athanor_id) == b_before
    assert listed(name, a, athanor_id) == ["a-dash", "a-more"]
    assert listed(name, b, athanor_id) == ["b-dash"]
  end

  # A page that outlives its opening still holds that opening's instance
  # (`PrismWeb.ShellLive`'s refresh task reloads under it): its call can
  # read nothing, and the later opening's rows and marker stay as they are.
  describe "a call under an ended opening of A" do
    setup %{a: a, athanor_id: athanor_id, name: name} do
      assert listed(name, a, athanor_id) == ["a-dash"]
      before = held(name, a, athanor_id)
      assert [_marker] = before.marker
      %{before: before, earlier: %{a | activation: Prima.Instance.new_activation()}}
    end

    test "a reload leaves the later opening's rows and marker", %{
      a: a,
      athanor_id: athanor_id,
      name: name,
      before: before,
      earlier: earlier
    } do
      :ok = TinctureRegistry.reload_athanor(name, earlier, athanor_id)

      assert held(name, a, athanor_id) == before
      assert listed(name, a, athanor_id) == ["a-dash"]
    end

    test "a list leaves the later opening's rows and marker", %{
      a: a,
      athanor_id: athanor_id,
      name: name,
      before: before,
      earlier: earlier
    } do
      _ = listed(name, earlier, athanor_id)

      assert held(name, a, athanor_id) == before
      assert listed(name, a, athanor_id) == ["a-dash"]
    end
  end

  test "closing A's opening drops what it scanned, and B's stays; an earlier opening's close drops nothing",
       %{a: a, b: b, athanor_id: athanor_id, name: name} do
    assert listed(name, a, athanor_id) == ["a-dash"]
    assert listed(name, b, athanor_id) == ["b-dash"]
    a_before = held(name, a, athanor_id)
    b_before = held(name, b, athanor_id)

    earlier = %Prima.Instance{a | activation: Prima.Instance.new_activation()}
    :ok = TinctureRegistry.close(name, earlier)
    assert held(name, a, athanor_id) == a_before

    :ok = TinctureRegistry.close(name, a)
    assert held(name, a, athanor_id) == %{rows: [], marker: []}
    assert held(name, b, athanor_id) == b_before
  end
end
