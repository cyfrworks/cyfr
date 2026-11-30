# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentPath do
  @moduledoc """
  The entry tree's path segments, as the Compendium names them.

  Produces tenant-relative Arca path segments (a list of strings):

      entries/{publisher}/{kind}/{name}/{version}/

  The kind is its letter (`Prima.ComponentRef.kinds/0`): `r` a reagent,
  `t` a tincture, so a reagent and a tincture of one name are two
  directories. A reagent's version directory holds its component,
  `reagent.wasm` (`wasm_name/0`), and the WIT folder it is described by,
  `wit/` (`wit_dir/3`); a tincture's is its page's tree.

  These are logical segments — `Arca.Storage.physical_segments/2` maps them
  under the *context's* athanor (`athanors/{athanor_id}/entries/...`), so
  the paths carry no tenant: which athanor's tree they land in is decided by
  the context handed to `Arca`, exactly like the data tree, and naming
  another athanor's entries is structurally impossible. The `publisher`
  segment is normalized through `normalize_publisher/1` (`nil`/`""` collapse
  to the `local` namespace), so this module is the single chokepoint for
  entry-path shape *and* publisher defaulting — there is exactly one
  layout, and the segment can never diverge from the id minted by
  `Compendium.ComponentId`.

  The seed bundle every athanor is provisioned from lives under the
  reserved `seed/entries/local/{kind}/...` prefix
  (`Arca.Storage.seed_prefix("entries")`) in the seed tree
  (`:seed_path`), outside the storage root; it is bytes only and never a
  tenant.

  Vocabulary note: paths and the entries table say `publisher`;
  references and identity (`Prima.ComponentRef`) say `namespace` — the
  SAME value under two names, one per vocabulary. This module's
  `normalize_publisher/1` / `default_publisher/0` are the bridge.
  """

  @behaviour Arca.Storage.UnitLocator

  @manifest_name "cyfr-manifest.json"

  # A reagent's component and its WIT folder, the one spelling of each.
  @wasm_name "reagent.wasm"
  @wit_name "wit"

  # The layout both sides agree on — the root, the segment order and the
  # publisher default — is `Prima.ComponentPath`, read here so the parser
  # below and the consent that names a version directory cannot spell it
  # differently.
  @entries_root hd(Prima.ComponentPath.base_prefix())

  # entries/{publisher}/{kind}/{name}/{version} — the shadow unit is the
  # version directory, `version_dir/4`'s exact shape.
  @unit_depth 5

  @doc "Root prefix segments: `[\"entries\"]` — the context's athanor's tree."
  @spec base_prefix() :: [String.t()]
  defdelegate base_prefix(), to: Prima.ComponentPath

  @doc """
  The root a projection, an overlay's unit grammar and a reconciliation
  name the entry tree by: `"entries"`, `base_prefix/0`'s one segment.

      iex> Compendium.ComponentPath.root()
      "entries"
  """
  @spec root() :: String.t()
  def root, do: @entries_root

  @doc """
  Parse tenant-relative entry segments against the one layout — the
  inverse of `version_dir/4`. `{:ok, parts}` for a path at or below a
  version directory under an entry kind's letter (`rest` is what follows
  the version — `[]` for the version directory itself, `[filename]` for a
  file in it); `:error` for anything else. The registration, scan and
  tincture-index guards all speak through this one parser, so the
  five-segment shape is never re-stated as a pattern elsewhere.

      iex> Compendium.ComponentPath.parse(["entries", "local", "r", "files", "1.0.0"])
      {:ok, %{kind: "r", publisher: "local", name: "files", version: "1.0.0", rest: []}}

      iex> Compendium.ComponentPath.parse(["entries", "local", "reagents", "x", "1.0.0"])
      :error
  """
  @spec parse([String.t()]) ::
          {:ok,
           %{
             kind: String.t(),
             publisher: String.t(),
             name: String.t(),
             version: String.t(),
             rest: [String.t()]
           }}
          | :error
  def parse([@entries_root, publisher, kind, name, version | rest]) do
    with :ok <- Prima.ComponentRef.validate_kind(kind),
         :ok <- Prima.ComponentRef.validate_namespace(publisher),
         :ok <- Prima.ComponentRef.validate_name(name),
         :ok <- Prima.ComponentRef.validate_version(version) do
      {:ok, %{kind: kind, publisher: publisher, name: name, version: version, rest: rest}}
    else
      {:error, _} -> :error
    end
  end

  def parse(_segments), do: :error

  @doc """
  Filter walked leaves down to manifest files — the discovery filter the
  entry scanners share (`Compendium.AutoIndexer`,
  `Prism.TinctureRegistry`).
  """
  @spec manifest_leaves([[String.t()]]) :: [[String.t()]]
  def manifest_leaves(leaves), do: Enum.filter(leaves, &(List.last(&1) == @manifest_name))

  @doc """
  Returns the manifest filename used as the version directory’s overlay sentinel.

      iex> Compendium.ComponentPath.manifest_name()
      "cyfr-manifest.json"
  """
  @spec manifest_name() :: String.t()
  def manifest_name, do: @manifest_name

  @doc """
  The overlay's unit grammar for `entries/`
  (`Arca.Storage.UnitLocator`): every path at or below a version
  directory that `parse/1` accepts belongs to that directory-shaped
  unit, sentinel'd by the manifest; anything else is above the units.
  A unit is a claim the storage layer acts on — the shipped copy, the
  lock, status — so only the grammar mints one: a junk five-segment
  shape stays plain storage, never a phantom unit.

      iex> Compendium.ComponentPath.locate(["entries", "local", "r", "files", "1.0.0", "src", "lib.rs"])
      {:dir, ["entries", "local", "r", "files", "1.0.0"], "cyfr-manifest.json"}

      iex> Compendium.ComponentPath.locate(["entries", "local"])
      :above_unit

      iex> Compendium.ComponentPath.locate(["entries", "local", "junk", "a", "not-semver"])
      :above_unit
  """
  @impl Arca.Storage.UnitLocator
  def locate(path) do
    case parse(path) do
      {:ok, _parts} -> {:dir, Enum.take(path, @unit_depth), @manifest_name}
      :error -> :above_unit
    end
  end

  @impl Arca.Storage.UnitLocator
  def creates_by_write?(_unit), do: false

  @doc "Path segments to an entry version's manifest."
  @spec manifest_path(String.t(), String.t() | nil, String.t(), String.t()) :: [String.t()]
  def manifest_path(kind, publisher, name, version) do
    version_dir(kind, publisher, name, version) ++ [@manifest_name]
  end

  @doc """
  Path segments to an entry's stored artifact — the version directory
  for a tincture (its artifact is the directory-shaped bundle), the
  component for a reagent. The one home for that kind-shaped distinction.

      iex> Compendium.ComponentPath.artifact_path("t", "local", "widget", "1.0.0")
      ["entries", "local", "t", "widget", "1.0.0"]

      iex> Compendium.ComponentPath.artifact_path("r", "local", "files", "1.0.0")
      ["entries", "local", "r", "files", "1.0.0", "reagent.wasm"]
  """
  @spec artifact_path(String.t(), String.t() | nil, String.t(), String.t()) :: [String.t()]
  def artifact_path("t", publisher, name, version), do: version_dir("t", publisher, name, version)
  def artifact_path("r", publisher, name, version), do: wasm_path(publisher, name, version)

  @doc """
  The default publisher segment — the `local` namespace every locally-built
  and bundled entry ships under. The one spelling; callers that need
  the literal read it here.

      iex> Compendium.ComponentPath.default_publisher()
      "local"
  """
  @spec default_publisher() :: String.t()
  defdelegate default_publisher(), to: Prima.ComponentPath

  @doc """
  Canonical publisher segment default. `nil`/`""` collapse to the seeded
  `local` namespace — the same default `Compendium.ComponentId` applies, so
  an entry's path and its id never disagree about an absent publisher.
  """
  @spec normalize_publisher(String.t() | nil) :: String.t()
  defdelegate normalize_publisher(publisher), to: Prima.ComponentPath

  @doc """
  Whether a publisher segment names the local namespace.

  The single source of truth for a distinction several gates depend on:
  `local` is the highest-trust namespace — the tree the scanner indexes,
  where the seed bundle shows through the overlay — so only locally-built
  and bundled entries may enter it. Remote ingress (OCI pull) must
  refuse it, and directory registration accepts only it.

      iex> Compendium.ComponentPath.local_publisher?("local")
      true

      iex> Compendium.ComponentPath.local_publisher?("moonmoon69")
      false

      iex> Compendium.ComponentPath.local_publisher?(nil)
      true
  """
  @spec local_publisher?(String.t() | nil) :: boolean()
  defdelegate local_publisher?(publisher), to: Prima.ComponentPath

  @doc "Path segments to an entry version directory."
  @spec version_dir(String.t(), String.t() | nil, String.t(), String.t()) :: [String.t()]
  defdelegate version_dir(kind, publisher, name, version), to: Prima.ComponentPath

  @doc """
  The filename of a reagent's component in its version directory.

      iex> Compendium.ComponentPath.wasm_name()
      "reagent.wasm"
  """
  @spec wasm_name() :: String.t()
  def wasm_name, do: @wasm_name

  @doc """
  The name of a reagent's WIT folder in its version directory.

      iex> Compendium.ComponentPath.wit_name()
      "wit"
  """
  @spec wit_name() :: String.t()
  def wit_name, do: @wit_name

  @doc "Path segments to a reagent's component."
  @spec wasm_path(String.t() | nil, String.t(), String.t()) :: [String.t()]
  def wasm_path(publisher, name, version) do
    version_dir("r", publisher, name, version) ++ [@wasm_name]
  end

  @doc "Path segments to a reagent's WIT folder."
  @spec wit_dir(String.t() | nil, String.t(), String.t()) :: [String.t()]
  def wit_dir(publisher, name, version) do
    version_dir("r", publisher, name, version) ++ [@wit_name]
  end

  @doc "Path segments to an arbitrary file in an entry version directory."
  @spec file_path(String.t(), String.t() | nil, String.t(), String.t(), String.t()) ::
          [String.t()]
  def file_path(kind, publisher, name, version, filename) do
    version_dir(kind, publisher, name, version) ++ [filename]
  end

  @doc "Path segments to an entry's name directory (parent of version dirs)."
  @spec name_dir(String.t(), String.t() | nil, String.t()) :: [String.t()]
  def name_dir(kind, publisher, name), do: kind_dir(kind, publisher) ++ [name]

  @doc "Path segments to one kind's directory under a publisher."
  @spec kind_dir(String.t(), String.t() | nil) :: [String.t()]
  def kind_dir(kind, publisher), do: publisher_dir(publisher) ++ [kind]

  @doc "Path segments to a publisher directory."
  @spec publisher_dir(String.t() | nil) :: [String.t()]
  def publisher_dir(publisher), do: base_prefix() ++ [normalize_publisher(publisher)]
end
