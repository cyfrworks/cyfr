# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.Dependencies do
  @moduledoc """
  The manifest `dependencies.static` block: the entries an entry
  declares it reaches.

  Static dependencies are what an activation walks and what a consent's
  blob carries an edge for, so the Compendium writes them to rows
  and the identity domain reads them to name an edge — one parse, read by
  both. Dynamic dispatch is deliberately outside the block: a dynamically
  reached reagent holds no authority, so there is nothing to declare.

  The manifest is decoded JSON, string-keyed. An entry is a ref string,
  or an object carrying `ref` and optionally `optional` and `reason`. A
  `dependencies` that is not an object, a `static` that is not a list,
  an entry of neither shape and a ref that does not parse each fail the
  whole block: a dependency nobody can name is not a dependency that is
  simply skipped. Each failure is a sentence a person reads as the
  manifest's refusal (`Prima.Manifest.validate/2` runs this parse), naming
  an entry by its place and a ref as `Prima.Manifest.show/1` does.
  """

  @typedoc "One declared static dependency, as a row and an edge both read it."
  @type dependency :: %{
          dependency_ref: String.t(),
          dep_kind: String.t(),
          dep_namespace: String.t(),
          dep_name: String.t(),
          dep_version: String.t() | nil,
          optional: boolean(),
          reason: String.t() | nil
        }

  @doc """
  The declared static dependencies of a decoded manifest, in declaration
  order. A manifest with no block, or a block with no `static`, declares
  none.
  """
  @spec from_manifest(map() | nil) :: {:ok, [dependency()]} | {:error, String.t()}
  def from_manifest(nil), do: {:ok, []}

  def from_manifest(manifest) when is_map(manifest) do
    case Map.fetch(manifest, "dependencies") do
      :error -> {:ok, []}
      {:ok, %{} = block} -> static(Map.fetch(block, "static"))
      {:ok, _other} -> {:error, "dependencies must be an object"}
    end
  end

  defp static(:error), do: {:ok, []}
  defp static({:ok, entries}) when is_list(entries), do: parse_entries(entries)

  defp static({:ok, _other}),
    do: {:error, "dependencies.static must be a list"}

  defp parse_entries(static) do
    static
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {entry, place}, {:ok, acc} ->
      case dependency(entry, place) do
        {:ok, dep} -> {:cont, {:ok, [dep | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = error -> error
    end
  end

  defp dependency(ref, place) when is_binary(ref), do: dependency(ref, place, false, nil)

  defp dependency(%{"ref" => ref} = entry, place) when is_binary(ref),
    do: dependency(ref, place, entry["optional"] == true, entry["reason"])

  defp dependency(entry, place),
    do:
      {:error,
       "dependencies.static entry #{place} is #{Prima.Manifest.show(entry)}; each entry is " <>
         "a reference such as r:local.helper, or an object whose ref is one"}

  defp dependency(ref_str, place, optional, reason) do
    case Prima.EntryRef.parse(ref_str) do
      {:ok, parsed} ->
        {:ok,
         %{
           dependency_ref: ref_str,
           dep_kind: parsed.kind,
           dep_namespace: parsed.namespace,
           dep_name: parsed.name,
           dep_version: parsed.version,
           optional: optional,
           reason: reason
         }}

      {:error, _reason} ->
        {:error,
         "dependencies.static entry #{place} names #{Prima.Manifest.show(ref_str)}, which is " <>
           "no reference; a reference is a kind's letter, a publisher and a name, such as " <>
           "r:local.helper, and :1.0.0 after it pins a version"}
    end
  end
end
