# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Catalogue do
  @moduledoc """
  The read-side shaping of catalogue rows for display surfaces: group the
  flat version rows the registry and the merged search return into one
  item per entry, newest first, with remote-only versions folded
  in. This is catalogue domain logic — semver ordering, remote merging,
  status defaulting — and it lives here so the console renders what the
  registry means rather than re-deriving it.

  Rows are the atom-keyed rows of a tool result: the local registry's and
  cyfr.run's (`Compendium.Registry.Client`), which name the publisher
  `publisher` alike.
  """

  # An entry's reference from its parts:
  # `("r", "alice", "api", "1.0.0")` → `"r:alice.api:1.0.0"`,
  # through the one constructor (`Prima.EntryRef.build/4`). An absent
  # publisher normalizes to `local`, since the parser refuses a ref with
  # no namespace.
  defp build_ref(kind, publisher, name, version) do
    Prima.EntryRef.build(
      kind,
      Compendium.EntryPath.normalize_publisher(presence(publisher)),
      name,
      version
    )
  end

  defp presence(""), do: nil
  defp presence(value), do: value

  @doc """
  Group merged-search rows by `{name, publisher, kind}`: one item per
  entry, all versions under it. The search response carries only the
  latest row per entry plus its `remote_versions` list, so versions
  not held locally are folded in as `%{remote_only: true}` stubs.
  """
  def group_search_results(rows) do
    rows
    |> Enum.group_by(fn row ->
      {row[:name], row[:publisher], row[:kind]}
    end)
    |> Enum.map(fn {{name, publisher, kind}, local_versions} ->
      sorted = Compendium.Semver.sort_desc_by(local_versions, &(&1[:version] || "0.0.0"))
      latest = hd(sorted)

      remote_vs = latest[:remote_versions] || []
      local_vs = MapSet.new(sorted, & &1[:version])

      # A versionless registry row names no version of its own to offer.
      remote_only =
        remote_vs
        |> Enum.reject(&(is_nil(&1) or MapSet.member?(local_vs, &1)))
        |> Enum.map(fn v ->
          %{version: v, entry_ref: build_ref(kind, publisher, name, v), remote_only: true}
        end)

      all_versions =
        Compendium.Semver.sort_desc_by(sorted ++ remote_only, &(&1[:version] || "0.0.0"))

      %{
        name: name,
        publisher: Compendium.EntryPath.normalize_publisher(publisher),
        kind: kind,
        description: latest[:description],
        latest: latest,
        versions: all_versions,
        version_count: length(all_versions),
        # The versions of its rows the search says the person holds, and
        # whether the registry has a newer one than the newest held: the
        # search's own answer, the same on every row of one entry.
        held_versions: Enum.flat_map(sorted, &(&1[:held_versions] || [])) |> Enum.uniq(),
        update_available: latest[:update_available] == true,
        # Latest version's status (active|deprecated|yanked|taken_down):
        # cyfr.run's, or "active" for a local row, which carries none.
        # Callers render a status badge when != "active".
        status: latest[:status] || "active",
        status_reason: latest[:status_reason]
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Group locally installed rows by their name ref (the versionless
  spelling): one item per entry, versions newest first.
  """
  def group_by_entry(rows) do
    rows
    |> Enum.group_by(fn row ->
      ref = row[:entry_ref] || row[:id] || "-"

      case Prima.EntryRef.to_name_ref(ref) do
        {:ok, nr} -> nr
        _ -> ref
      end
    end)
    |> Enum.map(fn {name_ref, versions} ->
      sorted = Compendium.Semver.sort_desc_by(versions, &(&1[:version] || "0.0.0"))
      latest = hd(sorted)

      %{
        name_ref: name_ref,
        latest: latest,
        versions: sorted,
        version_count: length(sorted),
        kind: latest[:kind],
        description: latest[:description]
      }
    end)
    |> Enum.sort_by(& &1.name_ref)
  end
end
