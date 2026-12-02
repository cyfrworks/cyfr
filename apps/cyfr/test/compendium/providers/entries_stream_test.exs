# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.EntriesStreamTest do
  @moduledoc """
  `entries.changes`, the registry as a canvas reads it, riding the
  athanor's registry topic: every installed version first, as the `list`
  action reads it, and then each version the registry installs, removes
  or pushes, by its versionless ref, whose letter is its kind, its name
  and its version.
  Every refresh item and live payload is read as a canvas reads it:
  projected, passed through JSON and held to the declared shape.
  """
  use ExUnit.Case, async: false

  alias Compendium.Providers.Entry
  alias Cyfr.Bus.Entries
  alias Prima.Canvas.Shape
  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_entries_stream_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    ctx = Sanctum.TestContext.local()
    actor = Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
    {:ok, ctx: ctx}
  end

  defp publish!(ctx, name, version) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: version
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  test "is declared by the Compendium on the registry's topic, shaped and refreshed" do
    assert {:ok, {Compendium.Provider, stream}} =
             Sanctum.Catalog.lookup_stream("entries.changes")

    assert {stream.topic, stream.subject, stream.bind, stream.filter, stream.refresh} ==
             {:entries, nil, nil, nil, {Entry, :installed}}

    assert stream.projection ==
             ~w(kind ref name icon version update_available grant_current revision at)

    # The kind of an entry is its reference's letter: no field repeats it.
    refute Map.has_key?(stream.shape["fields"], "type")

    assert {stream.key, stream.removal, stream.reread, stream.stale_after} ==
             {"ref", "removed", ~w(installed pushed changed), 900}

    assert stream.shape["fields"]["kind"]["values"] ==
             Enum.map(Entries.kinds(), &Atom.to_string/1)

    assert "stream:entries.changes" in Enum.find(Cyfr.Bus.topics(), &(&1.key == :entries)).consumers

    {:ok, %{streams: listed}} = Compendium.Canvas.catalog(Sanctum.TestContext.local())
    assert %{shape: shape, refresh: true} = Enum.find(listed, &(&1.name == "entries.changes"))
    assert shape == stream.shape
  end

  test "the refresh is every installed version as the listing reads it", %{ctx: ctx} do
    publish!(ctx, "fetch", "1.0.0")

    began = DateTime.utc_now()
    assert {:ok, items} = Entry.installed(ctx, nil)
    read = Enum.map(items, &read_as/1)

    # Each stamped with the time the read began, no later.
    for %{"revision" => revision, "at" => at} <- read do
      {:ok, at, 0} = DateTime.from_iso8601(at)
      assert revision == DateTime.to_unix(at, :microsecond)

      assert DateTime.compare(at, began) != :lt and
               DateTime.compare(at, DateTime.utc_now()) != :gt
    end

    read = Enum.map(read, &Map.drop(&1, ~w(revision at)))

    assert %{
             "kind" => "installed",
             "ref" => "r:local.fetch",
             "name" => "fetch",
             "version" => "1.0.0",
             "icon" => nil,
             "update_available" => false,
             "grant_current" => nil
           } in read

    assert {:error, :no_athanor} = Entry.installed(%{ctx | athanor_id: nil}, nil)
  end

  test "a registry install and removal reach the stream by the version they name", %{ctx: ctx} do
    for action <- [:install, :remove] do
      :telemetry.execute([:cyfr, :compendium, :entry, action], %{count: 1}, %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        user_id: ctx.user_id,
        name: "later",
        version: "2.0.0",
        publisher: "local",
        kind: "r",
        digest: "sha256:" <> String.duplicate("0", 64)
      })
    end

    for kind <- ["installed", "removed"] do
      assert_receive %Entries{} = payload

      assert %{
               "kind" => ^kind,
               "ref" => "r:local.later",
               "name" => "later",
               "version" => "2.0.0"
             } = read_as(payload)
    end
  end

  # The registry's own events, not a stand-in's: the telemetry bridge
  # routes an event by the CYFR its metadata names and drops one naming
  # none, so a version the registry installs or deletes reaches the
  # stream only when the registry names its instance.
  test "a version the registry registers and deletes reaches the stream", %{ctx: ctx} do
    Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "fetch", "1.0.0",
      manifest: %{"version" => "1.0.0", "description" => "fetch"},
      wasm: Cyfr.Test.Guests.wasm(:reagent)
    )

    assert {:ok, %{registered: 1}} = Compendium.AutoIndexer.scan(ctx: ctx)

    assert_receive %Entries{} = installed
    assert %{"kind" => "installed", "ref" => "r:local.fetch"} = read_as(installed)

    assert {:ok, _} = Compendium.Registry.delete(ctx, "fetch", "1.0.0", "local", "r")

    assert_receive %Entries{} = removed
    assert %{"kind" => "removed", "ref" => "r:local.fetch"} = read_as(removed)
  end

  test "grant revocation updates the entry stream" do
    ctx = Sanctum.TestContext.local(:prism)
    ref = "t:local.board"
    profile_id = Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, ref)
    refute_received %Entries{}

    assert {:ok, %{status: "revoked"}} =
             Sanctum.Provider.handle("profile", ctx, %{
               "action" => "revoke",
               "profile_id" => profile_id
             })

    assert_receive %Entries{kind: :changed} = payload

    assert %{"kind" => "changed", "ref" => ^ref, "name" => "board"} =
             read_as(payload)

    # Revoking what a removal takes with it moves the stream the same way.
    _ = Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:local.other")
    assert {:ok, %{revoked: [_]}} = Sanctum.Consent.revoke_source(ctx, "t:local.other")
    assert_receive %Entries{kind: :changed, ref: "t:local.other"}
  end

  test "a bare change asks the reader to read again, and still fits the shape" do
    actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), "ath_entries_stream")
    data = read_as(Entries.new(actor, :changed))
    assert data["kind"] == "changed"
    assert is_integer(data["revision"]) and is_binary(data["at"])

    assert Enum.all?(Map.drop(data, ~w(kind revision at)), fn {_field, value} -> is_nil(value) end)
  end

  # A refresh item or a live payload as a canvas reads it.
  defp read_as(payload) do
    {:ok, {_provider, stream}} = Sanctum.Catalog.lookup_stream("entries.changes")

    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: nil,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_entries"
    }

    payload = if is_struct(payload), do: Map.from_struct(payload), else: payload
    data = grant |> Prima.StreamGrant.project(payload) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Shape.check(stream.shape, data), inspect(data)
    assert Enum.sort(Map.keys(data)) == Enum.sort(stream.projection)
    data
  end
end
