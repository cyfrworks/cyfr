# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Provenance do
  @moduledoc """
  Where an entry's bytes come from, as one derived classification:

  - `:bundled` — the athanor's copy of a unit the server ships.
  - `:bundled_modified` — a shipped copy whose bytes differ from what
    ships. Only a surface that compares bytes answers it (`status/2`);
    a reset restores what the release ships.
  - `:user` — the athanor's own: scaffolded, built, or forked here.
  - `:remote` — pulled from a registry (`source` `"oci"`).

  Provenance is DERIVED, never stored: the registry row's `source` column
  answers only the ingress channel, and whether the seed ships a unit is
  the tree's answer (`Arca.Overlay.unit_status/2`). A row can cache the
  answer for display, but the tree wins.

  `offers/1` is what the seed ships that the athanor could take, a new
  version of an entry it holds and a name it lacks alike;
  `shipped_versions/3` lists bundled versions for a kind and name, and
  `shipped_canvases/1` the canvases the seed ships at their newest;
  `status/2` compares the tenant copy with its shipped counterpart. The
  seed tree mirrors the entry tree under `seed/`
  (`seed/entries/local/{kind}/{name}/{version}/`).
  """

  alias Compendium.EntryPath
  alias Sanctum.Context

  @type t :: :bundled | :bundled_modified | :user | :remote

  @typedoc """
  One shipped entry the athanor is offered (`offers/1`): its newest
  shipped version by its pinned reference, what its manifest says of it,
  and `held`, the newest version the athanor holds of the same name, nil
  when it holds none.
  """
  @type offer :: %{
          entry_ref: String.t(),
          kind: String.t(),
          publisher: String.t(),
          name: String.t(),
          version: String.t(),
          held: String.t() | nil,
          description: String.t(),
          tags: [term()],
          category: String.t() | nil,
          license: String.t() | nil,
          manifest: map()
        }

  @doc """
  Classify one registry row (an `Arca.EntryStorage` entry map).
  A storage outage answers `{:error, term}` — provenance derived from a
  tree that cannot be read is not provenance.
  """
  @spec of(Context.t(), map()) :: {:ok, t()} | {:error, term()}
  def of(%Context{} = ctx, entry) do
    if Compendium.Source.remote?(Map.get(entry, :source)) do
      {:ok, :remote}
    else
      with {:ok, status} <-
             Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), version_dir(entry)) do
        {:ok, of_status(status)}
      end
    end
  end

  # The one translation from an overlay unit state to provenance, which
  # `of/2` and `annotate/2` share.
  @spec of_status(Arca.Overlay.unit_status()) :: :bundled | :user
  defp of_status(status) when status in [:available, :shipped], do: :bundled
  defp of_status(status) when status in [:own, :absent], do: :user

  @doc """
  The wire spelling of a provenance — the MCP boundary stringifies
  through this closed function, so a typo'd atom raises instead of
  minting a new label.
  """
  @spec label(t()) :: String.t()
  def label(provenance) when provenance in [:bundled, :bundled_modified, :user, :remote],
    do: Atom.to_string(provenance)

  @doc """
  What the server ships and the athanor could take: of each shipped name,
  its newest shipped version where the athanor's tree holds nothing of
  that version nor of a newer one. A name it lacks and a newer version of
  a name it holds are the same offer, told apart by `held`, whatever the
  held copy's own provenance; `entry.pull` of its reference takes it, and
  nothing here is taken by itself. Read from the athanor's tree and the
  seed alone, by reference. A tree or a shipped manifest that cannot be
  read answers `{:error, term}`, never a shorter list.
  """
  @spec offers(Context.t()) :: {:ok, [offer()]} | {:error, term()}
  def offers(%Context{} = ctx) do
    with {:ok, statuses} <- statuses(ctx), do: offers(ctx, statuses)
  end

  defp offers(ctx, statuses) do
    system = Prima.Actor.system(ctx.instance)

    statuses
    |> local_lines()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {{kind, name}, versions}, {:ok, offers} ->
      with %{} = offer <- waiting(kind, name, versions),
           {:ok, manifest} <- Arca.get_json(system, seed_path(manifest_path(offer))) do
        {:cont, {:ok, [Map.merge(offer, said(manifest)) | offers]}}
      else
        nil -> {:cont, {:ok, offers}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, offers} -> {:ok, Enum.reverse(offers)}
      {:error, _} = error -> error
    end
  end

  # The local entries of the tree and the seed, each name's versions with
  # what the overlay says of them.
  defp local_lines(statuses) do
    local = EntryPath.default_publisher()

    for {path, status} <- statuses,
        {:ok, %{publisher: ^local, kind: kind, name: name, version: version}} <-
          [EntryPath.parse(path)],
        reduce: %{} do
      lines -> Map.update(lines, {kind, name}, [{version, status}], &[{version, status} | &1])
    end
  end

  # The newest shipped version of a name, where the athanor holds neither
  # it nor a newer one, else nil.
  defp waiting(kind, name, versions) do
    newest = fn states ->
      versions
      |> Enum.filter(fn {_version, status} -> status in states end)
      |> Enum.map(&elem(&1, 0))
      |> sort_versions_desc()
      |> List.first()
    end

    shipped = newest.([:available, :shipped])
    held = newest.([:shipped, :own])

    if shipped != nil and (held == nil or Compendium.Semver.strictly_newer?(shipped, held)) do
      publisher = EntryPath.default_publisher()

      %{
        entry_ref: Prima.EntryRef.build(kind, publisher, name, shipped),
        kind: kind,
        publisher: publisher,
        name: name,
        version: shipped,
        held: held
      }
    end
  end

  # What a shipped manifest says of its entry, as registering it reads it.
  defp said(manifest) do
    manifest
    |> Compendium.Registry.manifest_metadata()
    |> Map.put(:manifest, manifest)
  end

  defp manifest_path(%{kind: kind, publisher: publisher, name: name, version: version}),
    do: EntryPath.manifest_path(kind, publisher, name, version)

  defp statuses(ctx),
    do: Arca.Overlay.unit_statuses(Sanctum.Context.actor(ctx), EntryPath.root())

  @doc """
  One entry's whole answer: its provenance, and its drift from the
  shipped bytes — `:pristine` for an unedited copy, `{:modified, diff}`
  for an edited one (whose provenance then reads `:bundled_modified`),
  `nil` where nothing shipped backs it.
  """
  @spec status(Context.t(), map()) ::
          {:ok, %{provenance: t(), drift: :pristine | {:modified, map()} | nil}}
          | {:error, term()}
  def status(%Context{} = ctx, entry) do
    if Compendium.Source.remote?(Map.get(entry, :source)) do
      {:ok, %{provenance: :remote, drift: nil}}
    else
      unit_dir = version_dir(entry)

      case Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), unit_dir) do
        {:ok, :shipped} ->
          with {:ok, diff} <- Arca.Overlay.diff_unit(Sanctum.Context.actor(ctx), unit_dir) do
            case diff do
              %{added: [], removed: [], changed: []} ->
                {:ok, %{provenance: :bundled, drift: :pristine}}

              diff ->
                {:ok, %{provenance: :bundled_modified, drift: {:modified, diff}}}
            end
          end

        {:ok, :available} ->
          {:ok, %{provenance: :bundled, drift: :pristine}}

        {:ok, _own_or_absent} ->
          {:ok, %{provenance: :user, drift: nil}}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  The manifest CYFR ships for the release `entry` (a registry row) names,
  read from the seed itself, while the athanor's copy of that release is
  byte for byte what ships: `{:ok, manifest}`. A copy that differs from
  what ships by a byte, a release of the athanor's own, one pulled from a
  registry and one the seed does not hold are each `:not_shipped`: what
  such a release declares is its writer's word, not CYFR's. A tree that
  cannot be read is `{:error, term}`.
  """
  @spec shipped_manifest(Context.t(), map()) :: {:ok, map()} | :not_shipped | {:error, term()}
  def shipped_manifest(%Context{} = ctx, entry) do
    with {:ok, %{provenance: :bundled, drift: :pristine}} <- status(ctx, entry),
         {:ok, manifest} when is_map(manifest) <-
           Arca.get_json(
             Prima.Actor.system(ctx.instance),
             seed_path(
               EntryPath.manifest_path(
                 Map.fetch!(entry, :kind),
                 Map.get(entry, :publisher) || EntryPath.default_publisher(),
                 entry.name,
                 entry.version
               )
             )
           ) do
      {:ok, manifest}
    else
      {:ok, _changed_or_own} -> :not_shipped
      {:error, :not_found} -> :not_shipped
      {:error, _unread} = error -> error
    end
  end

  @doc """
  Registry rows and what is offered beside them, in one pass: each row
  with its `provenance` and its fork lineage — `forked_from` (read from
  the row's manifest, where the fork stamped it) with
  `upstream_superseded` (a newer version of the fork's upstream line is
  known locally) — and `offered`, the whole athanor's (`offers/1`),
  whichever rows were given. One overlay walk, one targeted row query per
  forked row (forks are rare).
  """
  @spec annotate(Context.t(), [map()]) ::
          {:ok,
           %{
             rows: [
               %{
                 entry: map(),
                 provenance: t(),
                 forked_from: String.t() | nil,
                 upstream_superseded: boolean()
               }
             ],
             offered: [offer()]
           }}
          | {:error, term()}
  def annotate(%Context{} = ctx, rows) when is_list(rows) do
    with {:ok, statuses} <- statuses(ctx),
         {:ok, offered} <- offers(ctx, statuses) do
      annotated =
        Enum.map(rows, fn row ->
          provenance =
            if remote_row?(row),
              do: :remote,
              else: statuses |> Map.get(version_dir(row), :absent) |> of_status()

          lineage =
            case upstream_status(ctx, row) do
              nil ->
                %{forked_from: nil, upstream_superseded: false}

              %{forked_from: forked, upstream_superseded: superseded} ->
                %{forked_from: forked, upstream_superseded: superseded}
            end

          Map.merge(%{entry: row, provenance: provenance}, lineage)
        end)

      {:ok, %{rows: annotated, offered: offered}}
    end
  end

  @doc """
  A fork's upstream line, as this install knows it: the `forked_from` ref
  the fork stamped into its manifest, the upstream versions present
  locally, and whether a strictly newer one supersedes the version the
  fork was cut from. `nil` for a row with no (parsable) lineage. Local
  knowledge only, deliberately — the same "what this install knows"
  philosophy as `shipped_versions/3`; registry search stays the discovery
  path.
  """
  @spec upstream_status(Context.t(), map()) ::
          %{
            forked_from: String.t(),
            upstream_versions: [String.t()],
            upstream_superseded: boolean()
          }
          | nil
  def upstream_status(%Context{} = ctx, entry) do
    with forked when is_binary(forked) <- forked_from(entry),
         {:ok, %Prima.EntryRef{} = cref} <- Prima.EntryRef.parse(forked),
         {:ok, rows} <-
           Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx),
             name: cref.name,
             publisher: cref.namespace,
             kind: cref.kind,
             limit: :none
           ) do
      versions = rows |> Enum.map(& &1.version) |> sort_versions_desc()

      %{
        forked_from: forked,
        upstream_versions: versions,
        upstream_superseded: is_binary(cref.version) and newer_among?(versions, cref.version)
      }
    else
      _no_or_malformed_lineage -> nil
    end
  end

  @doc """
  Every registry row annotated (`annotate/2`), with what is offered: the
  whole athanor in one answer.
  """
  @spec overview(Context.t()) :: {:ok, %{rows: [map()], offered: [offer()]}} | {:error, term()}
  def overview(%Context{} = ctx) do
    with {:ok, rows} <-
           Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), limit: :none) do
      annotate(ctx, rows)
    end
  end

  # Whether the newest of `versions` is strictly newer than `version`; a
  # version that does not parse is newer than nothing
  # (`Compendium.Semver.strictly_newer?/2`).
  defp newer_among?([], _version), do: false
  defp newer_among?([newest | _], version), do: Compendium.Semver.strictly_newer?(newest, version)

  defp remote_row?(row), do: Compendium.Source.remote?(Map.get(row, :source))

  # The seed tree's copy of a logical path of the entry tree.
  defp seed_path([root | rest]), do: Arca.Storage.seed_prefix(root) ++ rest

  # The fork's stamp. Lineage lives IN the manifest, deliberately: it
  # travels with the content on push and pull, and provenance stays
  # derived, never stored. A stored manifest that does not decode is
  # damage and claims no lineage.
  defp forked_from(row) do
    case Prima.Manifest.decode_strict(Map.get(row, :manifest)) do
      {:ok, %{"forked_from" => forked}} when is_binary(forked) -> forked
      {:ok, _unforked} -> nil
      {:error, :malformed_manifest} -> nil
    end
  end

  @doc """
  The versions this install's seed bundle ships for a local name of a
  kind (its letter) — the release catalog, read straight from the seed
  tree, newest first (semver-descending; unparsable directory names sort
  last, by string).

  A seed tree that cannot be listed answers `{:error, term}`, never an
  empty catalog — "ships nothing" during an outage would misroute
  scaffold's shipped-name refusal. A kind that is not an entry kind's letter is refused
  `{:error, {:invalid_kind, sentence}}`: it names no seed directory, and an
  empty catalog would read as "ships nothing".
  """
  @spec shipped_versions(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def shipped_versions(%Prima.Instance{} = instance, kind, name)
      when is_binary(kind) and is_binary(name) do
    prefix = seed_path(EntryPath.name_dir(kind, EntryPath.default_publisher(), name))

    with :ok <- valid_kind(kind),
         {:ok, entries} <- Arca.list_typed(Prima.Actor.system(instance), prefix) do
      {:ok, sort_versions_desc(for {version, :dir} <- entries, do: version)}
    end
  end

  @doc """
  The canvases this install's seed bundle ships: each local tincture name
  whose newest shipped version declares the canvas block
  (`Prima.Manifest.Tincture.canvas?/1`), with that version, by name —
  the release catalog of canvases, read from the seed tree as
  `shipped_versions/3` reads one name's. A seed tree or a manifest that
  cannot be read answers `{:error, term}`, never a shorter list.
  """
  @spec shipped_canvases(Prima.Instance.t()) ::
          {:ok, [%{name: String.t(), version: String.t()}]} | {:error, term()}
  def shipped_canvases(%Prima.Instance{} = instance) do
    system = Prima.Actor.system(instance)
    publisher = EntryPath.default_publisher()

    with {:ok, entries} <- Arca.list_typed(system, seed_path(EntryPath.kind_dir("t", publisher))) do
      names = Enum.sort(for {name, :dir} <- entries, do: name)

      Enum.reduce_while(names, {:ok, []}, fn name, {:ok, canvases} ->
        with {:ok, [newest | _]} <- shipped_versions(instance, "t", name),
             {:ok, manifest} <-
               Arca.get_json(
                 system,
                 seed_path(EntryPath.manifest_path("t", publisher, name, newest))
               ) do
          {:cont, {:ok, canvases ++ canvas(manifest, name, newest)}}
        else
          {:ok, []} -> {:cont, {:ok, canvases}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp canvas(manifest, name, version) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} ->
        if Prima.Manifest.Tincture.canvas?(declaration),
          do: [%{name: name, version: version}],
          else: []

      {:error, _no_canvas} ->
        []
    end
  end

  defp sort_versions_desc(versions), do: Compendium.Semver.sort_desc(versions)

  defp valid_kind(kind) do
    case Prima.EntryRef.validate_kind(kind) do
      :ok -> :ok
      {:error, sentence} -> {:error, {:invalid_kind, sentence}}
    end
  end

  @doc false
  @spec version_dir(map()) :: [String.t()]
  def version_dir(entry) do
    EntryPath.version_dir(
      Map.fetch!(entry, :kind),
      Map.get(entry, :publisher),
      entry.name,
      entry.version
    )
  end
end
