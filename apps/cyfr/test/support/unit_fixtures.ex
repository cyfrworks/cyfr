# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.UnitFixtures do
  @moduledoc """
  Lay entry units for tests WITHOUT spelling the physical layout: the
  version-dir shape is `Compendium.ComponentPath`'s, and where a unit's
  bytes are kept is `Arca.Overlay`'s — a committed revision's prefix,
  resolved through the unit's row. Tests that hand-build `["entries",
  ...]` trees, or read a unit's files off the disk, re-spell what those
  modules exist to own, and every layout change breaks each spelling.

  A unit is named by its kind's letter (`"r"` a reagent, `"t"` a
  tincture), its publisher, name and version. A reagent's unit holds the
  suite's reagent guest (`Cyfr.Test.Guests`) and its WIT folder unless the
  test gives its own, since registration refuses a reagent without one.

  A tenant unit lands through the facade, the one way a unit lands
  (`Arca.Overlay.commit_unit/4`): its row committed, its revision in its
  prefix, no cap consulted — the starting state a test that then
  exercises the real ingress wants. Its files are read back through the
  facade too (`unit_file!/3`, `unit_exists?/3`), and edited through it
  (`unit_write!/4`). A seed unit is install media and lands on the disk
  the overlay reads it from (`seed_component!/5`).
  """

  alias Compendium.ComponentPath
  alias Cyfr.Test.Guests

  @doc """
  Lay a complete entry unit under the context's athanor: one commit of
  the manifest, the artifact and the extra files. `kind` is the entry's
  letter. Returns the unit's path segments.

  Options:
    * `manifest:` — the manifest map (default: a minimal valid one, a
      tincture's with an empty `tincture` block), or the manifest's bytes
      as given, for a manifest that is not JSON
    * `wasm:` — a reagent's artifact bytes (default: the suite's reagent
      guest), or `false` to omit the artifact
    * `unit_files:` — a reagent's WIT folder as `{["wit" | segments],
      bytes}` pairs (default: the reagent guest's, `Guests.unit_files/1`)
    * `wit:` — `false` to lay a reagent without a WIT folder
    * `files:` — extra `{relative_path, content}` entries, the path a
      string with `/` between its segments
  """
  def tenant_component!(ctx, kind, publisher, name, version, opts \\ []) do
    unit = ComponentPath.version_dir(kind, publisher, name, version)

    {:ok, _written} =
      Arca.Overlay.commit_unit(
        Sanctum.Context.actor(ctx),
        unit,
        {:files, unit_files(kind, publisher, name, version, opts)},
        cap: :exempt
      )

    unit
  end

  @doc """
  Lay one unit at `unit` (its path segments) from `files` — `{relative,
  bytes}` pairs, the path a string with `/` between its segments, the
  unit's completion object among them — as one commit through the
  facade. The shape-agnostic form of `tenant_component!/6`, for a test
  that spells the files itself. Returns the unit's segments.
  """
  def lay_unit!(ctx, unit, files) when is_list(unit) and is_list(files) do
    source = {:files, for({rel, bytes} <- files, do: {segments(rel), bytes})}

    {:ok, _written} =
      Arca.Overlay.commit_unit(Sanctum.Context.actor(ctx), unit, source, cap: :exempt)

    unit
  end

  @doc "One file of a unit, read through the facade; raises when it is not there."
  def unit_file!(ctx, unit, relative) when is_list(unit) and is_binary(relative) do
    case unit_file(ctx, unit, relative) do
      {:ok, bytes} -> bytes
      {:error, reason} -> raise "#{Enum.join(unit, "/")}/#{relative}: #{inspect(reason)}"
    end
  end

  @doc "One file of a unit, read through the facade."
  def unit_file(ctx, unit, relative) when is_list(unit) and is_binary(relative),
    do: Arca.get(Sanctum.Context.actor(ctx), unit ++ segments(relative))

  @doc "Whether a unit holds the file, asked through the facade."
  def unit_exists?(ctx, unit, relative) when is_list(unit) and is_binary(relative),
    do: Arca.exists?(Sanctum.Context.actor(ctx), unit ++ segments(relative))

  @doc "An edit of one file inside a committed unit, through the facade."
  def unit_write!(ctx, unit, relative, bytes)
      when is_list(unit) and is_binary(relative) and is_binary(bytes) do
    :ok = Arca.put(Sanctum.Context.actor(ctx), unit ++ segments(relative), bytes)
  end

  @doc """
  Lay an entry unit in the SEED tree (`:seed_path`) — install media the
  overlay reads through. Same options as `tenant_component!/6`. Returns
  the unit's absolute directory in the seed tree.
  """
  def seed_component!(kind, publisher, name, version, opts \\ []) do
    seed = Application.fetch_env!(:arca, :seed_path)
    dir = Path.join([seed | ComponentPath.version_dir(kind, publisher, name, version)])
    File.mkdir_p!(dir)

    for {rel, content} <- unit_files(kind, publisher, name, version, opts) do
      path = Path.join([dir | rel])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    dir
  end

  @doc """
  Lay a unit in the seed tree, copy it into the athanor, and register it.
  `:seed_path` must be a writable tree, not the tracked repo seed.
  """
  def ship_and_register!(ctx, kind, publisher, name, version, opts \\ []) do
    seed_component!(kind, publisher, name, version, opts)
    unit = ComponentPath.version_dir(kind, publisher, name, version)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)
    Compendium.Registry.register_from_arca(ctx, unit)
  end

  @ship_bytes_keys ~w(name version publisher description manifest unit_files)a

  @doc """
  Plant a reagent's `wasm` in a writable seed tree and register it, so
  bootstrap can mint it. `:seed_path` must already be a private tree.
  `metadata` names the reagent (`name`, `version`, `publisher`, default
  local), its `description`, a `manifest` (a map or its JSON text) the
  names are merged into, and its WIT folder as `unit_files` (default: the
  reagent guest's); any other key raises.
  """
  def ship_bytes!(ctx, wasm, metadata) when is_binary(wasm) and is_map(metadata) do
    metadata = Map.new(metadata, fn {key, value} -> {ship_bytes_key!(key), value} end)
    name = metadata[:name]
    version = metadata[:version]
    publisher = metadata[:publisher] || "local"

    manifest =
      case metadata[:manifest] do
        json when is_binary(json) -> Jason.decode!(json)
        map when is_map(map) -> map
        nil -> %{}
      end
      |> Map.merge(%{"name" => name, "version" => version, "publisher" => publisher})
      |> then(fn manifest ->
        case metadata[:description] do
          nil -> manifest
          description -> Map.put(manifest, "description", description)
        end
      end)

    opts =
      [manifest: manifest, wasm: wasm] ++
        if(metadata[:unit_files], do: [unit_files: metadata[:unit_files]], else: [])

    ship_and_register!(ctx, "r", publisher, name, version, opts)
  end

  defp ship_bytes_key!(key) when is_binary(key), do: ship_bytes_key!(String.to_atom(key))
  defp ship_bytes_key!(key) when key in @ship_bytes_keys, do: key

  defp ship_bytes_key!(key),
    do: raise(ArgumentError, "ship_bytes! takes no #{inspect(key)}: #{inspect(@ship_bytes_keys)}")

  # The unit's files as `{segments, bytes}`: the manifest, a reagent's
  # artifact and WIT folder (a tincture's artifact is its directory
  # itself, `artifact_path/4` — its files arrive via `files:`) and the
  # extras.
  defp unit_files(kind, publisher, name, version, opts) when kind in ["r", "t"] do
    manifest =
      case Keyword.get(opts, :manifest) do
        nil ->
          Jason.encode!(
            Map.merge(
              %{
                "name" => name,
                "version" => version,
                "publisher" => publisher,
                "description" => "Test #{name}"
              },
              if(kind == "t", do: %{"tincture" => %{}}, else: %{})
            )
          )

        map when is_map(map) ->
          Jason.encode!(map)

        bytes when is_binary(bytes) ->
          bytes
      end

    artifact =
      case {kind, Keyword.get(opts, :wasm, Guests.wasm(:reagent))} do
        {"t", _} -> []
        {"r", false} -> []
        {"r", bytes} -> [{[List.last(ComponentPath.wasm_path(publisher, name, version))], bytes}]
      end

    wit =
      cond do
        kind == "t" -> []
        Keyword.get(opts, :wit) == false -> []
        true -> Keyword.get(opts, :unit_files, Guests.unit_files(:reagent))
      end

    extras = for {rel, content} <- Keyword.get(opts, :files, []), do: {segments(rel), content}
    [{[ComponentPath.manifest_name()], manifest}] ++ artifact ++ wit ++ extras
  end

  defp segments(relative), do: relative |> String.split("/") |> Enum.reject(&(&1 == ""))
end
