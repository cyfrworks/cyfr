# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: every File call operates on the
# tar-extract scratch dir the OCI publish flow hands it; no Arca-tracked
# content lives on the local filesystem.
defmodule Compendium.TinctureValidator do
  @moduledoc """
  Validate tincture bundles and compute content digests.

  Unlike `Prima.Wasm` (which validates WASM binaries),
  this validates HTML/JS/CSS tincture packages.

  ## Two entry points

      * `validate/1` — validates a local filesystem directory.

    * `validate_from_pairs/1` — operates on a list of
      `{relative_segments, content}` pairs (the shape returned by
      `Arca.read_subtree/2`). Adapter-agnostic — same validator runs
      whether content was read from Local or S3.
  """

  @doc """
  Validate a tincture directory.

  Checks:
  1. cyfr-manifest.json exists and declares a tincture: its blocks'
     kind is `t` (`Prima.Manifest.kind/1`)
  2. Entry file exists (manifest tincture.entry or default index.html)
  3. The publish check (`Compendium.Tincture.check_version/2`): the
     declaration, the served types and the decompressed size; then a
     desktop's chrome (`Compendium.Tincture.check_chrome/2`)
  4. A `package.json` ships with its lockfile
  5. Computes digest from all shipped files (sorted, deterministic).

  Returns `{:ok, %{digest: sha256_hex, size: total_bytes, exports: []}}`.
  """
  @spec validate(String.t()) :: {:ok, map()} | {:error, String.t()}
  def validate(directory_path) do
    manifest_path = Path.join(directory_path, Compendium.ComponentPath.manifest_name())

    with {:ok, raw} <- read_file(manifest_path),
         {:ok, manifest} <- decode_json(raw),
         :ok <- check_kind(manifest),
         :ok <- check_entry(directory_path, manifest),
         :ok <- check_reserved_dirs(directory_path),
         :ok <- check_no_symlinks(directory_path, directory_path),
         :ok <- check_version(manifest, file_sizes(directory_path)),
         :ok <- Compendium.Tincture.check_chrome(manifest, &read_version_file(directory_path, &1)) do
      {digest, size} = compute_digest(directory_path)
      # exports always [] — tinctures have no WASM exports; the answer has
      # Prima.Wasm's shape, so Registry reads either validator's alike
      {:ok, %{digest: digest, size: size, exports: []}}
    end
  end

  @doc """
  Validate a tincture from `{relative_segments, content}` pairs.

  Same checks as `validate/1` but operates entirely in memory — used by
  the Arca-based indexer where content was fetched via `Arca.read_subtree/2`.
  """
  @spec validate_from_pairs([{[String.t()], binary()}]) ::
          {:ok, map()} | {:error, String.t()}
  def validate_from_pairs(pairs) when is_list(pairs) do
    files =
      Map.new(pairs, fn {segs, content} -> {Enum.join(segs, "/"), content} end)

    with {:ok, raw} <- fetch_pair(files, Compendium.ComponentPath.manifest_name()),
         {:ok, manifest} <- decode_json(raw),
         :ok <- check_kind(manifest),
         :ok <- check_entry_in_pairs(files, manifest),
         :ok <- check_reserved_dirs_in_pairs(files),
         :ok <- check_version(manifest, Enum.map(files, fn {k, v} -> {k, byte_size(v)} end)),
         :ok <- Compendium.Tincture.check_chrome(manifest, &Map.fetch(files, &1)) do
      {digest, size} = Prima.Digest.file_set(files)
      {:ok, %{digest: digest, size: size, exports: []}}
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # The publish check the domain owns (`Compendium.Tincture.check_version/2`),
  # then the lockfile rule: a version that ships an npm package manifest
  # ships the lockfile its build installs from
  # (`Compendium.Tincture.Rules.lockfile/0`), never a registry's answer on
  # the day.
  @package_manifest "package.json"

  defp check_version(manifest, sizes) do
    with {:ok, _size} <- Compendium.Tincture.check_version(manifest, sizes),
         do: check_lockfile(Enum.map(sizes, &elem(&1, 0)))
  end

  @doc """
  Whether a tincture's files (relative paths) that ship an npm package
  manifest ship its lockfile beside it: the rule publish and a build
  (`Compendium.Builds`) both hold a version to.
  """
  @spec check_lockfile([String.t()]) :: :ok | {:error, String.t()}
  def check_lockfile(paths) when is_list(paths) do
    lockfile = Compendium.Tincture.Rules.lockfile()

    if @package_manifest in paths and lockfile not in paths,
      do:
        {:error,
         "#{@package_manifest} ships without #{lockfile}: a tincture builds only from its lockfile"},
      else: :ok
  end

  # arca:bypass-ok=D — tar-extract tmp dir walk; see module note. Sizes
  # come from stat, so the ceiling refuses a version before its bytes are
  # read for the digest.
  defp file_sizes(directory_path) do
    directory_path
    |> list_files_recursive()
    |> Enum.map(&{Path.relative_to(&1, directory_path), File.stat!(&1).size})
  end

  # arca:bypass-ok=D — a file of the tar-extract tmp dir the chrome
  # declaration names; the path is the chrome grammar's, plain segments
  # under the version, and the directory holds no symlink by then.
  defp read_version_file(directory_path, relative) do
    case File.read(Path.join(directory_path, relative)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> :error
    end
  end

  # arca:bypass-ok=D — operates on the tar-extract tmp dir set up by
  # `Compendium.Registry.extract_and_store_tincture/6`. Validation completes
  # before content is written back through Arca. The pair-based variant
  # (`validate_from_pairs/1`) is the adapter-agnostic path used by indexers.
  defp read_file(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, :enoent} -> {:error, "#{Compendium.ComponentPath.manifest_name()} not found"}
      {:error, reason} -> {:error, "cannot read manifest: #{:file.format_error(reason)}"}
    end
  end

  # Kept on Jason directly (not Prima.Json.decode/1): the validator's
  # message carries the parser's own detail, which the strict helper
  # deliberately flattens.
  defp decode_json(raw) do
    case Jason.decode(raw) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, err} -> {:error, "invalid manifest JSON: #{Exception.message(err)}"}
    end
  end

  defp check_kind(manifest) do
    case Prima.Manifest.kind(manifest) do
      {:ok, "t"} -> :ok
      _other -> {:error, "a tincture's manifest declares its tincture block, and no agent block"}
    end
  end

  # arca:bypass-ok=D — operates on the tar-extract tmp dir (Group D); see
  # the module-level note above. The Arca-routed validator (used by the
  # indexer) is `validate_from_pairs/1`.
  defp check_entry(dir, manifest) do
    with {:ok, entry} <- Compendium.Tincture.entry_of(manifest) do
      path = Path.join(dir, entry)
      resolved = Path.expand(path)
      base = Path.expand(dir)

      cond do
        not String.starts_with?(resolved, base <> "/") ->
          {:error, "entry escapes tincture directory"}

        not File.regular?(resolved) ->
          {:error, "entry file '#{entry}' not found"}

        true ->
          :ok
      end
    end
  end

  # Traversal rules come from Prima.PathSafety (the repo-wide SSOT); the
  # sentences below are this validator's own.
  # The served-file prefix (`Prima.TinctureUrl.asset_prefix/0`) is never a
  # directory of a version, so no path inside one reads as that prefix.
  @reserved_dirs [Prima.TinctureUrl.asset_prefix()]

  # arca:bypass-ok=D — tar-extract tmp dir scan; see module note.
  defp check_reserved_dirs(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        conflict =
          Enum.find(entries, fn e -> e in @reserved_dirs and File.dir?(Path.join(dir, e)) end)

        if conflict, do: {:error, "'#{conflict}' is a reserved directory name"}, else: :ok

      {:error, _} ->
        :ok
    end
  end

  # arca:bypass-ok=D — tar-extract tmp dir; see module note.
  defp compute_digest(directory_path) do
    directory_path
    |> list_files_recursive()
    |> Enum.map(&{Path.relative_to(&1, directory_path), File.read!(&1)})
    |> Prima.Digest.file_set()
  end

  # Symlinks are refused before any walk: the digest and store walkers use
  # File.dir?/File.read, which FOLLOW links — a self-referential link would
  # recurse forever and an absolute-target link would pull host files into
  # the archive's content. lstat looks at the entry itself, so this check
  # never follows what it rejects.
  defp check_no_symlinks(base_dir, dir) do
    dir
    |> File.ls!()
    |> Enum.reduce_while(:ok, fn entry, :ok ->
      path = Path.join(dir, entry)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :symlink}} ->
          {:halt, {:error, "tincture contains a symlink: #{Path.relative_to(path, base_dir)}"}}

        {:ok, %File.Stat{type: :directory}} ->
          case check_no_symlinks(base_dir, path) do
            :ok -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  # arca:bypass-ok=D — tar-extract tmp dir walk; see module note.
  defp list_files_recursive(dir) do
    dir
    |> File.ls!()
    |> Enum.flat_map(fn entry ->
      path = Path.join(dir, entry)

      if File.dir?(path) do
        list_files_recursive(path)
      else
        [path]
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Pair-based variants (used by `validate_from_pairs/1`)
  # ---------------------------------------------------------------------------

  defp fetch_pair(files, key) do
    case Map.fetch(files, key) do
      {:ok, content} -> {:ok, content}
      :error -> {:error, "#{Compendium.ComponentPath.manifest_name()} not found"}
    end
  end

  defp check_entry_in_pairs(files, manifest) do
    with {:ok, entry} <- Compendium.Tincture.entry_of(manifest) do
      if Map.has_key?(files, entry) do
        :ok
      else
        {:error, "entry file '#{entry}' not found"}
      end
    end
  end

  defp check_reserved_dirs_in_pairs(files) do
    conflict =
      files
      |> Map.keys()
      |> Enum.find(fn k ->
        case String.split(k, "/", parts: 2) do
          [head | _] -> head in @reserved_dirs
          _ -> false
        end
      end)

    case conflict do
      nil -> :ok
      key -> {:error, "'#{String.split(key, "/") |> List.first()}' is a reserved directory name"}
    end
  end
end
