# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.EntryPath do
  @moduledoc """
  The entry tree's layout, as every side that names a version
  directory agrees on it:

      entries/{publisher}/{kind}/{name}/{version}/

  The segments are tenant-relative — which athanor's tree they land in is
  decided by the actor handed to `Arca`, never by the path — so the shape
  is data two sides share and nothing more. The Compendium spells it
  `Compendium.EntryPath`, which adds the parsing, the artifact names
  and the unit locator and delegates the shape here; the identity domain
  reads it here to say which directory a consent or a tincture grant
  covers, and the storage layer to read the publisher of a unit the
  grammar located. Which paths a storage grant admits is read here too
  (`path_granted?/2`), by the boundary that enforces it and by every
  reader of a grant.

  Vocabulary note: paths and the entries table say `publisher`;
  references and identity (`Prima.EntryRef`) say `namespace` — the
  SAME value under two names, one per vocabulary. `normalize_publisher/1`
  and `default_publisher/0` are the bridge.
  """

  @default_publisher "local"
  @entries_root "entries"

  @doc ~s|Root prefix segments: `["entries"]` — the context's athanor's tree.|
  @spec base_prefix() :: [String.t()]
  def base_prefix, do: [@entries_root]

  @doc """
  The default publisher segment — the `local` namespace every
  locally-built and bundled entry ships under. The one spelling;
  callers that need the literal read it here.

  ## Examples

      iex> Prima.EntryPath.default_publisher()
      "local"

  """
  @spec default_publisher() :: String.t()
  def default_publisher, do: @default_publisher

  @doc """
  Canonical publisher segment default. `nil`/`""` collapse to the seeded
  `local` namespace, so an entry's path and its id never disagree
  about an absent publisher.

  ## Examples

      iex> Prima.EntryPath.normalize_publisher(nil)
      "local"

      iex> Prima.EntryPath.normalize_publisher("moonmoon69")
      "moonmoon69"

  """
  @spec normalize_publisher(String.t() | nil) :: String.t()
  def normalize_publisher(publisher) when is_binary(publisher) and publisher != "", do: publisher
  def normalize_publisher(_), do: @default_publisher

  @doc """
  Whether a publisher segment names the local namespace — the
  highest-trust namespace, which only locally-built and bundled
  entries may enter.

  ## Examples

      iex> Prima.EntryPath.local_publisher?("local")
      true

      iex> Prima.EntryPath.local_publisher?("moonmoon69")
      false

      iex> Prima.EntryPath.local_publisher?(nil)
      true

  """
  @spec local_publisher?(String.t() | nil) :: boolean()
  def local_publisher?(publisher), do: normalize_publisher(publisher) == @default_publisher

  @doc """
  Path segments to an entry's version directory, publisher first, then
  the kind's letter (`Prima.EntryRef.kinds/0`): the unit an overlay
  classifies and a consent covers.

      iex> Prima.EntryPath.version_dir("t", nil, "widget", "1.0.0")
      ["entries", "local", "t", "widget", "1.0.0"]
  """
  @spec version_dir(String.t(), String.t() | nil, String.t(), String.t()) :: [String.t()]
  def version_dir(kind, publisher, name, version) do
    base_prefix() ++ [normalize_publisher(publisher), kind, name, version]
  end

  @doc """
  The publisher segment of a path in the entry tree, at or below a
  publisher directory: the segment `version_dir/4` lays out after the
  root. `:error` for a path outside the tree or above that depth.

  This reads the layout's positions and nothing more. Whether the kind,
  publisher, name and version are ones the layout accepts is the
  Compendium's grammar (`Compendium.EntryPath.parse/1`); a
  layer below it reads the publisher of a unit that grammar located
  (`Arca.Storage.locate/1`), as both storage doors' fork-to-modify rule
  (`Prima.EntryNamespace`) does.

  ## Examples

      iex> Prima.EntryPath.publisher(["entries", "acme", "r", "tool", "1.0.0"])
      {:ok, "acme"}

      iex> Prima.EntryPath.publisher(["entries"])
      :error

      iex> Prima.EntryPath.publisher(["aqua", "skills", "tidy"])
      :error

  """
  @spec publisher([String.t()]) :: {:ok, String.t()} | :error
  def publisher([@entries_root, publisher | _rest]), do: {:ok, publisher}
  def publisher(_segments), do: :error

  @doc """
  Whether a storage grant's `paths` (`Prima.Authority.Blob.Edge.paths/1`)
  admit `path`: the one reading of a storage grant, which the storage
  boundary enforces (`Opus.GuestStorage`) and every reader of a grant
  shares, so no reader shows a grant wider or narrower than it is.

  `"*"` admits every path. A grant ending in `/` is a prefix: it admits
  every path it prefixes, and the bare directory it names, since a listing
  names the directory without its slash. Any other grant admits exactly
  the path it spells. An empty list admits nothing.

  Both sides compare as spelled, byte for byte: nothing here trims an
  empty segment or resolves a `..`. Whether `path` is a safe guest path
  is the caller's check, made before this one (`Prima.PathSafety`).

  ## Examples

      iex> Prima.EntryPath.path_granted?("data/notes/today.md", ["data/notes/"])
      true

      iex> Prima.EntryPath.path_granted?("data/notes", ["data/notes/"])
      true

      iex> Prima.EntryPath.path_granted?("data/notesheet.md", ["data/notes/"])
      false

      iex> Prima.EntryPath.path_granted?("data/report.md", ["data/report.md"])
      true

      iex> Prima.EntryPath.path_granted?("entries/local/r/x/1.0.0/a", ["*"])
      true

      iex> Prima.EntryPath.path_granted?("data/report.md", [])
      false

  """
  @spec path_granted?(String.t(), [String.t()]) :: boolean()
  def path_granted?(path, grants) when is_binary(path) and is_list(grants) do
    with_slash = if String.ends_with?(path, "/"), do: path, else: path <> "/"
    Enum.any?(grants, &grant_admits?(&1, path, with_slash))
  end

  def path_granted?(_path, _grants), do: false

  @doc """
  The declared storage entry `path` falls under, of the `paths` a
  manifest declares (`Prima.Authority.Blob.Edge.paths/1`), read as
  `path_granted?/2` reads them: the entry that spells `path` exactly,
  else the longest folder (an entry ending in `/`) that admits it, else
  `"*"`. `:none` when no entry admits it. A storage line names this
  entry (`Prima.Question.Line`), so one answer stands for every path
  under it.

  ## Examples

      iex> Prima.EntryPath.covering_grant("data/notes/today.md", ["*", "data/", "data/notes/"])
      {:ok, "data/notes/"}

      iex> Prima.EntryPath.covering_grant("data/notes", ["data/notes", "data/notes/"])
      {:ok, "data/notes"}

      iex> Prima.EntryPath.covering_grant("data/notes", ["*", "data/notes/"])
      {:ok, "data/notes/"}

      iex> Prima.EntryPath.covering_grant("logs/today.txt", ["*", "data/"])
      {:ok, "*"}

      iex> Prima.EntryPath.covering_grant("logs/today.txt", ["data/"])
      :none

  """
  @spec covering_grant(String.t(), [String.t()]) :: {:ok, String.t()} | :none
  def covering_grant(path, grants) when is_binary(path) and is_list(grants) do
    with_slash = if String.ends_with?(path, "/"), do: path, else: path <> "/"
    admitting = Enum.filter(grants, &grant_admits?(&1, path, with_slash))
    folders = Enum.filter(admitting, &String.ends_with?(&1, "/"))

    cond do
      path in admitting -> {:ok, path}
      folders != [] -> {:ok, Enum.max_by(folders, &byte_size/1)}
      "*" in admitting -> {:ok, "*"}
      true -> :none
    end
  end

  def covering_grant(_path, _grants), do: :none

  @doc """
  A path as the storage door spells one: its segments with the empty ones
  trimmed, joined by `/`, a folder keeping its trailing `/`. `nil` for a
  path that names no segment, an absolute one, or one the door's path
  check refuses (`Prima.PathSafety.validate_relative_path/1`).

  The one spelling a person is offered a path in, and a grant pattern is
  read through: the door reaches the physical path with its empty
  segments trimmed, so a path picked or a call's argument offered in this
  spelling is the one a later call is matched against.

  ## Examples

      iex> Prima.EntryPath.door_path("data//notes/")
      "data/notes/"

      iex> Prima.EntryPath.door_path("data/notes/today.md")
      "data/notes/today.md"

      iex> Prima.EntryPath.door_path("/etc/passwd")
      nil

      iex> Prima.EntryPath.door_path("data/../secrets")
      nil

  """
  @spec door_path(term()) :: String.t() | nil
  def door_path("/" <> _absolute), do: nil

  def door_path(path) when is_binary(path) do
    case String.split(path, "/", trim: true) do
      [] ->
        nil

      segments ->
        if Prima.PathSafety.validate_relative_path(path) == :ok do
          joined = Enum.join(segments, "/")
          if String.ends_with?(path, "/"), do: joined <> "/", else: joined
        end
    end
  end

  def door_path(_path), do: nil

  defp grant_admits?("*", _path, _with_slash), do: true

  defp grant_admits?(grant, path, with_slash) when is_binary(grant) do
    if String.ends_with?(grant, "/"),
      do: String.starts_with?(path, grant) or String.starts_with?(with_slash, grant),
      else: path == grant
  end

  defp grant_admits?(_grant, _path, _with_slash), do: false
end
