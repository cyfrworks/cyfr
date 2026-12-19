# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Files do
  @moduledoc """
  The athanor's files as a person sees them: one tree whose folders are
  the console tier of the storage layout (`Arca.Storage.console_folders/0`),
  spoken in the console's names — `data/`, `entries/`, `aqua/`,
  `threads/`, `notes/`. The server's own storage has no name here
  and is never listed; another athanor's tree is unreachable because the
  athanor is the actor's, never the path's. Every operation takes the
  `Prima.Actor` first and refuses one with no athanor as
  `{:error, :missing_tenant}` before it reads or writes anything.

  What a folder allows is its tier:

    * `:open` (`data/`) — list, read, write and delete anything.
    * `:shaped` (`entries/`, `aqua/`) — files are read and edited in
      place, but only inside a unit the root's grammar recognises: an
      entry's version directory of the `local` publisher, the soul, the
      rules file, a crew member or a pack of scrolls. Units are made and removed by their
      own verbs (scaffold, pull, fork, the Aqua page); a unit the server
      ships is restored, never deleted. A pack, `aqua/scrolls/<pack>/`, is
      one door for every change to it: a write, a replace or a delete
      inside a pack of the person's own is a new revision of the whole
      pack, a write under a new folder makes one, a delete of the folder
      removes it, and a write or delete inside a brought pack or `cyfr`,
      or of a pack's record, is refused with the pack's own sentence
      (`Aqua.Files.Packs.admit_edit/4`). The storage layer stamps a write here with
      a pending projection generation (`Arca.StorageProjectionChanges`),
      so the entry and agent indexes' next read reflects it or
      answers unavailable.
    * `:removable` (`threads/`) — listed, read, downloaded and deleted:
      a file, a message's folder or a thread's folder goes, never the
      folder itself. Written only by the threads its files belong to, and
      nothing is moved into it.
    * `:read` (`notes/`) — listed, read and downloaded; written only by
      its own surface.

  `notes/` is served from fenced documents (`Arca.FencedPublication`),
  not from a storage root: a note is the document whose key is its path
  here (`notes/<name>.md`), and its bytes are the staged ones the
  document names (`document_roots/0`). Listed, read and downloaded the
  same as any `:read` folder.

  A write into an entry's manifest must decode and pass the one
  manifest validator (`Prima.Manifest.validate/2`, with this layer's
  guest-path predicate), and a write under another publisher's entry
  is refused by the shared namespace rule (`Prima.EntryNamespace`).

  Every operation answers the typed refusals `Prima.Refusal` names,
  so the `file` tool, the Files page and the download route speak one
  vocabulary.
  """

  require Logger

  @max_inline_read 2_000_000
  @max_write 20_000_000
  @max_entries 1_000

  @type tier :: :open | :shaped | :removable | :read

  # Folders whose files are fenced documents keyed by their path here.
  @document_roots ["notes"]

  # The entry tree's root, as the contracts lay it out.
  @entries_root hd(Prima.EntryPath.base_prefix())

  @type entry :: %{
          name: String.t(),
          kind: :dir | :file,
          size: non_neg_integer() | nil,
          delete_refused: String.t() | nil
        }
  @type folder :: %{name: String.t(), tier: tier()}

  @doc "The bytes a `read/2` answers inline; a larger file is downloaded."
  @spec max_inline_read() :: pos_integer()
  def max_inline_read, do: @max_inline_read

  @doc "The bytes one `write/4` accepts."
  @spec max_write() :: pos_integer()
  def max_write, do: @max_write

  @doc """
  The folders whose files are fenced documents keyed by their console
  path (`Arca.FencedPublication`), rather than objects under a storage
  root.
  """
  @spec document_roots() :: [String.t()]
  def document_roots, do: @document_roots

  @doc "The folders of the tree, in tier order."
  @spec folders() :: [folder()]
  def folders do
    for %{name: name, tier: tier} <- Arca.Storage.console_folders(), do: %{name: name, tier: tier}
  end

  @doc """
  The entries under a folder path — directories first, then files, each
  by name; files carry their size, and `delete_refused` is the refusal
  `delete/2` answers for the entry, in the sentence `Prima.Refusal` gives
  it, or `nil` where it deletes (`deletion/2`, the delete's own check).
  The empty path lists
  the folders themselves. `truncated` says the listing was cut at its
  ceiling. A store that cannot answer whether an entry deletes refuses
  the listing with its error.
  """
  @spec list(Prima.Actor.t(), String.t()) ::
          {:ok, %{path: String.t(), tier: tier() | nil, entries: [entry()], truncated: boolean()}}
          | {:error, term()}
  def list(%Prima.Actor{} = actor, path) when is_binary(path) do
    with :ok <- tenant(actor) do
      case split(path) do
        [] ->
          with {:ok, entries} <-
                 entries(
                   for(%{name: name} <- folders(), do: {name, :dir, fn -> nil end}),
                   fn name ->
                     deletion(actor, name)
                   end
                 ) do
            {:ok, %{path: "", tier: nil, entries: entries, truncated: false}}
          end

        segments ->
          list_folder(actor, path, segments)
      end
    end
  end

  defp list_folder(actor, path, segments) do
    with {:ok, physical, tier} <- resolve(segments),
         {:ok, listed} <- listing(actor, physical, path) do
      {shown, truncated} = Enum.split(listed, @max_entries)

      with {:ok, entries} <-
             entries(shown, fn name ->
               deletion(
                 actor,
                 tier,
                 physical ++ [name],
                 segments ++ [name],
                 join(segments ++ [name])
               )
             end) do
        {:ok,
         %{
           path: join(segments),
           tier: tier,
           entries: Enum.sort_by(entries, &{&1.kind != :dir, &1.name}),
           truncated: truncated != []
         }}
      end
    end
  end

  # Each listed entry with its size and the delete's own answer for it: a
  # refusal of the request, in the sentence every surface renders it with
  # (`Prima.Refusal`); any other answer is the store's failure, which
  # refuses the listing.
  defp entries(listed, deletion) do
    Enum.reduce_while(listed, {:ok, []}, fn {name, kind, size}, {:ok, acc} ->
      case deletion.(name) do
        :ok ->
          {:cont, {:ok, [entry(name, kind, size, nil) | acc]}}

        {:error, reason} = error ->
          case Prima.Refusal.reason?(reason) and Prima.Refusal.classify(reason) do
            %{class: :invalid_argument, message: why} ->
              {:cont, {:ok, [entry(name, kind, size, why) | acc]}}

            _failure ->
              {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp entry(name, kind, size, refused),
    do: %{name: name, kind: kind, size: size.(), delete_refused: refused}

  @doc """
  One file's bytes: as `utf8` text when they are, else `base64`. A file
  past `max_inline_read/0` is refused in words — the download route
  serves it whole. A file under `data/` is a guest object, and its answer
  carries `read_threads`, the ids of the threads whose posts its settled
  generation was written with (`Arca.ObjectRevisions`), read in the same
  observation as its bytes; a file anywhere else records none.
  """
  @spec read(Prima.Actor.t(), String.t()) ::
          {:ok,
           %{
             required(:path) => String.t(),
             required(:size) => non_neg_integer(),
             required(:content) => String.t(),
             required(:encoding) => String.t(),
             optional(:read_threads) => [String.t()]
           }}
          | {:error, term()}
  def read(%Prima.Actor{} = actor, path) when is_binary(path) do
    with :ok <- tenant(actor),
         {:ok, segments, physical, _tier} <- resolve_file(path),
         {:ok, bytes, threads} <- read_object(actor, physical, path) do
      bytes
      |> answer(segments)
      |> with_threads(threads)
    end
  end

  defp answer(bytes, segments) do
    cond do
      byte_size(bytes) > @max_inline_read ->
        {:error,
         {:invalid_argument,
          "'#{join(segments)}' is #{byte_size(bytes)} bytes — larger than a read answers " <>
            "inline (#{@max_inline_read}); download it instead"}}

      text?(bytes) ->
        {:ok, %{path: join(segments), size: byte_size(bytes), content: bytes, encoding: "utf8"}}

      true ->
        {:ok,
         %{
           path: join(segments),
           size: byte_size(bytes),
           content: Base.encode64(bytes),
           encoding: "base64"
         }}
    end
  end

  defp with_threads({:ok, answer}, threads) when is_list(threads),
    do: {:ok, Map.put(answer, :read_threads, threads)}

  defp with_threads(answer, _none), do: answer

  # A guest object's bytes and read threads in one observation; any other
  # file has bytes alone.
  defp read_object(actor, ["data" | _] = physical, path) do
    case Arca.ObjectRevisions.read(actor, physical) do
      {:ok, bytes, threads} -> {:ok, bytes, threads}
      {:error, :not_found} -> {:error, {:not_found, "File", path}}
      {:error, reason} -> storage_error("read", path, reason)
    end
  end

  defp read_object(actor, physical, path) do
    with {:ok, bytes} <- get(actor, physical, path), do: {:ok, bytes, nil}
  end

  @doc """
  The physical segments the download route streams for a console path,
  with the folder's tier — a file in any shown folder.
  """
  @spec locate(Prima.Actor.t(), String.t()) ::
          {:ok, Arca.Storage.path(), tier()} | {:error, term()}
  def locate(%Prima.Actor{} = actor, path) when is_binary(path) do
    with :ok <- tenant(actor),
         {:ok, _segments, physical, tier} <- resolve_file(path),
         {:ok, stored} <- stored_at(actor, physical, path),
         do: {:ok, stored, tier}
  end

  @doc """
  Put `content` at `path` — `utf8` text, or bytes as `base64`. The tier
  decides whether the write may land and the storage cap whether it fits;
  a read of the registry or the agent index after it observes it. An
  entry's manifest must decode and validate as one. The server's
  store of unit revisions, a shaped folder's `.staging/`, refuses as
  `{:reserved_path, path}` (`Arca.Overlay.reserved/1`).
  """
  @spec write(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{written: String.t(), size: non_neg_integer()}} | {:error, term()}
  def write(%Prima.Actor{} = actor, path, content, encoding \\ "utf8")
      when is_binary(path) and is_binary(content) do
    with :ok <- tenant(actor),
         {:ok, bytes} <- decode(content, encoding),
         {:ok, segments, physical, tier} <- resolve_file(path),
         :ok <- accepted(tier, physical, segments, bytes),
         :ok <- put(actor, physical, path, bytes) do
      {:ok, %{written: join(segments), size: byte_size(bytes)}}
    end
  end

  @doc """
  Rewrite a text file inside a unit as one serialized read-modify-write.
  `fun` receives the file's current text and answers `{:ok, text}` to
  write it, or `{:error, reason}` to leave the file as it is and answer
  that. The write is made only while the file still holds the bytes `fun`
  was given, so a writer that landed in between — another edit, a
  publish, a pull, a reset — is read again rather than overwritten, and
  neither edit is lost. A file still moving after the last attempt is a
  conflict the caller may retry. The tier, size and content checks are
  `write/4`'s.
  """
  @spec update(
          Prima.Actor.t(),
          String.t(),
          (String.t() -> {:ok, String.t()} | {:error, term()})
        ) ::
          {:ok, %{written: String.t()}} | {:error, term()}
  def update(%Prima.Actor{} = actor, path, fun) when is_binary(path) and is_function(fun, 1) do
    with :ok <- tenant(actor),
         {:ok, segments, physical, tier} <- resolve_file(path),
         :ok <- writable(tier, physical, segments),
         :ok <- serialized_update(actor, physical, path, fun) do
      {:ok, %{written: join(segments)}}
    end
  end

  @doc """
  Remove a file, or a folder with everything in it. A unit the server
  ships refuses; a shaped folder above its units refuses too — units go
  one at a time, by their own verbs. The server's store of unit
  revisions, a shaped folder's `.staging/`, refuses as
  `{:reserved_path, path}` (`Arca.Overlay.reserved/1`). A unit's removal
  by a server whose slot is not live removes nothing and refuses as
  `:not_owner`.
  """
  @spec delete(Prima.Actor.t(), String.t()) :: {:ok, %{deleted: String.t()}} | {:error, term()}
  def delete(%Prima.Actor{} = actor, path) when is_binary(path) do
    with :ok <- tenant(actor),
         {:ok, segments, physical, tier} <- resolve_file(path),
         :ok <- deletion(actor, tier, physical, segments, path),
         :ok <- remove(actor, physical, path) do
      {:ok, %{deleted: join(segments)}}
    end
  end

  @doc """
  Whether `path` may be deleted, by the one check `delete/2` makes before
  it removes anything: `:ok`, `{:error, {:invalid_argument, why}}` with
  the refusal the delete answers, or the error of a store that cannot
  answer. The folder's tier decides first, then the store
  (`Arca.Overlay.deletion/2`). A listing carries the answer on each
  entry, so a surface offers no delete the store refuses.
  """
  @spec deletion(Prima.Actor.t(), String.t()) :: :ok | {:error, term()}
  def deletion(%Prima.Actor{} = actor, path) when is_binary(path) do
    with :ok <- tenant(actor),
         {:ok, segments, physical, tier} <- resolve_file(path),
         do: deletion(actor, tier, physical, segments, path)
  end

  defp deletion(actor, tier, physical, segments, path) do
    with :ok <- deletable(tier, physical, segments) do
      case Arca.Overlay.deletion(actor, physical) do
        :ok -> :ok
        {:error, reason} -> delete_refusal(path, reason)
      end
    end
  end

  @doc """
  Move a file, or a folder with everything in it, to `to`, a path no file
  or folder holds yet, both under `data/`; a rename is a move within one
  folder. Every file landing at `to` must be one `write/4` would accept,
  by the one check a write meets. A file keeps the read threads its
  settled generation carries.

  The move is one publication (`Arca.move/4`): a reader sees the files at
  `path` or at `to`, never both and never neither. A source that changed
  while it was read refuses as a conflict, as does anything that lands at
  `to` first, and neither loses a byte.
  """
  @spec move(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, %{moved: String.t(), to: String.t()}} | {:error, term()}
  def move(%Prima.Actor{} = actor, path, to) when is_binary(path) and is_binary(to) do
    with :ok <- tenant(actor),
         {:ok, segments, physical, tier} <- resolve_file(path),
         {:ok, to_segments, to_physical, to_tier} <- resolve_file(to),
         :ok <- movable(tier, segments),
         :ok <- movable(to_tier, to_segments),
         :ok <- elsewhere(segments, to_segments),
         :ok <- vacant(actor, to_physical, to),
         :ok <- moved(actor, {physical, path}, {to_physical, to_segments, to_tier}) do
      {:ok, %{moved: join(segments), to: join(to_segments)}}
    end
  end

  # Only `data/` keeps each file by generation, which is what lets a move
  # publish the destination and retire the source at once.
  defp movable(:open, _segments), do: :ok

  defp movable(_tier, segments),
    do:
      {:error,
       {:invalid_argument,
        "'#{join(segments)}' is outside data/ — files and folders move and rename only " <>
          "within data/"}}

  defp elsewhere(same, same),
    do: {:error, {:invalid_argument, "'#{join(same)}' is already there"}}

  defp elsewhere(segments, to_segments) do
    if List.starts_with?(to_segments, segments),
      do: {:error, {:invalid_argument, "'#{join(segments)}' cannot move inside itself"}},
      else: :ok
  end

  # Nothing at `to`, neither a file nor a folder holding one.
  defp vacant(actor, to_physical, to) do
    case Arca.list_typed(actor, to_physical) do
      {:ok, []} -> :ok
      {:ok, [_ | _]} -> {:error, {:conflict, taken(to)}}
      {:error, :enotdir} -> {:error, {:conflict, taken(to)}}
      {:error, :not_found} -> :ok
      {:error, reason} -> storage_error("move", to, reason)
    end
  end

  defp moved(actor, {physical, path}, {to_physical, to_segments, to_tier}) do
    # Each landing file in the console's words, for the write's own check.
    admit = fn dest, bytes ->
      accepted(to_tier, dest, to_segments ++ Enum.drop(dest, length(to_physical)), bytes)
    end

    case Arca.move(actor, physical, to_physical, admit: admit) do
      :ok ->
        :ok

      {:error, :not_found} ->
        {:error, {:not_found, "File", path}}

      {:error, :changed} ->
        {:error,
         {:conflict,
          "'#{String.trim(path, "/")}' changed while it was moving — nothing moved; try again"}}

      {:error, :exists} ->
        {:error, {:conflict, taken(join(to_segments))}}

      {:error, reason} when reason in [:enotdir, :eisdir] ->
        {:error, clash(join(to_segments))}

      {:error, {:invalid_argument, _}} = refused ->
        refused

      {:error, reason} ->
        write_error(join(to_segments), reason)
    end
  end

  defp taken(to), do: "'#{String.trim(to, "/")}' already exists — choose another name"

  # The tree is the actor's athanor's; with none resolved there is no tree
  # to name, and nothing is read or written.
  defp tenant(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: :ok
  defp tenant(%Prima.Actor{}), do: {:error, :missing_tenant}

  # ---- paths -----------------------------------------------------------------

  defp split(path), do: path |> String.split("/") |> Enum.reject(&(&1 == ""))

  defp join(segments), do: Enum.join(segments, "/")

  # A console path to the physical segments and the folder's tier: the
  # first segment must name a shown folder, and every segment must be a
  # safe name.
  defp resolve([folder | rest] = segments) do
    with :ok <- safe(segments) do
      case Map.fetch(Arca.Storage.console_scopes(), folder) do
        {:ok, root} -> {:ok, [root | rest], Arca.Storage.tier(root)}
        :error -> {:error, {:not_found, "Folder", folder}}
      end
    end
  end

  defp resolve_file(path) do
    case split(path) do
      [] ->
        {:error, {:invalid_argument, "A path inside a folder is required, like data/notes.txt"}}

      [folder] ->
        with {:ok, _physical, _tier} <- resolve([folder]) do
          {:error, {:invalid_argument, "'#{folder}/' is a folder — name a file inside it"}}
        end

      segments ->
        with {:ok, physical, tier} <- resolve(segments), do: {:ok, segments, physical, tier}
    end
  end

  defp safe(segments) do
    case Prima.PathSafety.validate_segments(segments) do
      :ok -> :ok
      {:error, {_refusal, message}} -> {:error, {:invalid_argument, message}}
    end
  end

  # ---- tiers -----------------------------------------------------------------

  # Whether `bytes` may land at a file: the one rule every write of a whole
  # file meets, a move's landing files among them.
  defp accepted(tier, physical, segments, bytes) do
    with :ok <- writable(tier, physical, segments),
         :ok <- check_write_size(bytes),
         do: valid_content(physical, bytes)
  end

  defp writable(:open, _physical, _segments), do: :ok

  defp writable(:shaped, physical, segments) do
    with :ok <- Arca.Overlay.reserved(physical), do: shaped_writable(physical, segments)
  end

  defp writable(tier, _physical, segments) when tier in [:removable, :read],
    do: {:error, {:invalid_argument, read_only_message(tier, segments)}}

  defp shaped_writable(physical, segments) do
    case Arca.Storage.locate(physical) do
      :above_unit ->
        {:error, {:invalid_argument, above_unit_message(physical, segments)}}

      {:file, unit} when unit != physical ->
        {:error, {:invalid_argument, inside_file_message(segments)}}

      {:dir, unit, _sentinel} ->
        local_unit(unit, segments)

      {:file, _unit} ->
        :ok
    end
  end

  defp deletable(tier, _physical, _segments) when tier in [:open, :removable], do: :ok

  # Above the units the storage layer decides: an empty stray folder goes,
  # one holding units refuses. The revision store refuses before anything
  # is listed.
  defp deletable(:shaped, physical, segments) do
    with :ok <- Arca.Overlay.reserved(physical) do
      case Arca.Storage.locate(physical) do
        {:dir, unit, _sentinel} -> local_unit(unit, segments)
        _above_inside_or_file -> :ok
      end
    end
  end

  defp deletable(:read, _physical, segments),
    do: {:error, {:invalid_argument, read_only_message(:read, segments)}}

  # A pulled entry is fork-to-modify, never rewritten in place — the
  # same rule the guest boundary applies, reading the unit's publisher the
  # way it does. A unit outside the entry tree, an aqua unit, has no
  # publisher.
  defp local_unit(unit, segments) do
    case Prima.EntryPath.publisher(unit) do
      {:ok, publisher} -> local_publisher(publisher, segments)
      :error -> :ok
    end
  end

  defp local_publisher(publisher, segments) do
    case Prima.EntryNamespace.require_local_guest_write(publisher) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         {:invalid_argument,
          "'#{join(segments)}': #{Prima.EntryNamespace.message(reason, publisher)}"}}
    end
  end

  defp above_unit_message([@entries_root | _], segments) do
    "'#{join(segments)}' is outside any reagent or tincture: its files live inside its " <>
      "version's folder (#{@entries_root}/local/{kind}/{name}/{version}/…, the kind r for a " <>
      "reagent or t for a tincture) — make or pull one in the Compendium, under Settings"
  end

  defp above_unit_message(["aqua" | _], segments) do
    "'#{join(segments)}' is none of Aqua's files: Aqua's instructions are aqua/aqua.md, the " <>
      "rules file is aqua/rules.md, a crew member is aqua/crew/{name}.md, a scroll is " <>
      "aqua/scrolls/{pack}/skills/{name}/SKILL.md in a pack named with letters, digits, '_' " <>
      "and '-' — create one from the Aqua page"
  end

  defp inside_file_message(segments),
    do: "'#{join(segments)}' is below a file — a crew member is one file, not a folder"

  defp read_only_message(:removable, [folder | _]),
    do: "'#{folder}/' is written by the threads its files belong to — read or delete them here"

  defp read_only_message(:read, [folder | _]),
    do: "'#{folder}/' is read here and written on its own page"

  # ---- storage ---------------------------------------------------------------

  # A folder's entries as `{name, kind, size}`, the size read only for an
  # entry the listing shows.
  defp listing(actor, [root | _] = physical, path) when root in @document_roots do
    key = Enum.join(physical, "/")

    case Arca.FencedPublication.list(actor, key) do
      {:ok, docs} ->
        if Enum.any?(docs, &(&1.key == key)),
          do: {:error, {:invalid_argument, "'#{path}' is a file — read it"}},
          else: {:ok, document_entries(actor, docs, key <> "/")}

      {:error, reason} ->
        storage_error("list", path, reason)
    end
  end

  defp listing(actor, physical, path) do
    with {:ok, entries} <- list_typed(actor, physical, path) do
      record = record_name(physical)

      {:ok,
       for(
         {name, kind} <- entries,
         not (kind == :file and name == record),
         do: {name, kind, fn -> size(actor, physical, name, kind) end}
       )}
    end
  end

  # A unit its grammar commits whole (a pack of `aqua/scrolls/`) keeps its
  # domain's record at its sentinel, which no ordinary write reaches: it is
  # no file of the person's, so the folder's listing leaves it out.
  defp record_name(physical) do
    case Arca.Storage.locate(physical) do
      {:dir, ^physical, sentinel} ->
        if Arca.Storage.UnitLocator.commits_whole?(physical), do: sentinel

      _other ->
        nil
    end
  end

  # One entry per document directly under the folder, and one directory
  # per first segment of those deeper down.
  defp document_entries(actor, docs, prefix) do
    docs
    |> Enum.flat_map(fn
      %{key: ^prefix <> below} = doc ->
        case String.split(below, "/", parts: 2) do
          [name] -> [{name, :file, fn -> stored_size(actor, doc) end}]
          [dir, _deeper] -> [{dir, :dir, fn -> nil end}]
        end

      # A key that only begins with the folder's name (`notes-old/…`).
      _elsewhere ->
        []
    end)
    |> Enum.uniq_by(fn {name, kind, _size} -> {name, kind} end)
  end

  defp stored_size(actor, %{blob_key: blob_key}) do
    case Arca.usage(actor, String.split(blob_key, "/")) do
      {:ok, %{bytes: bytes}} -> bytes
      {:error, _} -> nil
    end
  end

  # Where a file's bytes are kept: its own path, or for a document the
  # staged key its reference names.
  defp stored_at(actor, [root | _] = physical, path) when root in @document_roots do
    case Arca.FencedPublication.document(actor, Enum.join(physical, "/")) do
      %{blob_key: blob_key} -> {:ok, String.split(blob_key, "/")}
      :not_found -> {:error, {:not_found, "File", path}}
      {:error, reason} -> storage_error("read", path, reason)
    end
  end

  defp stored_at(_actor, physical, _path), do: {:ok, physical}

  defp list_typed(actor, physical, path) do
    case Arca.list_typed(actor, physical) do
      {:ok, entries} -> {:ok, entries}
      {:error, :enotdir} -> {:error, {:invalid_argument, "'#{path}' is a file — read it"}}
      {:error, :not_found} -> {:ok, []}
      {:error, reason} -> storage_error("list", path, reason)
    end
  end

  defp size(_actor, _physical, _name, :dir), do: nil

  defp size(actor, physical, name, :file) do
    case Arca.usage(actor, physical ++ [name]) do
      {:ok, %{bytes: bytes}} -> bytes
      {:error, _} -> nil
    end
  end

  defp get(actor, physical, path) do
    with {:ok, stored} <- stored_at(actor, physical, path) do
      case Arca.get(actor, stored) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, :not_found} -> {:error, {:not_found, "File", path}}
        {:error, reason} -> storage_error("read", path, reason)
      end
    end
  end

  defp put(actor, physical, path, bytes) do
    case Arca.put(actor, physical, bytes) do
      :ok -> :ok
      {:error, reason} -> write_error(path, reason)
    end
  end

  defp serialized_update(actor, physical, path, fun) do
    rewrite = fn current ->
      with :ok <- text(current, path),
           {:ok, next} <- fun.(current),
           :ok <- check_write_size(next),
           :ok <- valid_content(physical, next) do
        {:ok, next}
      end
    end

    case Arca.Overlay.update(actor, physical, rewrite) do
      :ok ->
        :ok

      {:error, :not_found} ->
        {:error, {:not_found, "File", path}}

      {:error, :not_overlaid} ->
        {:error, {:invalid_argument, "'#{path}' is not inside a unit"}}

      # Nothing was written and asking again is safe.
      {:error, :conflict} ->
        {:error, {:conflict, "'#{path}' is being written — try the edit again"}}

      {:error, {:invalid_argument, _} = refusal} ->
        {:error, refusal}

      {:error, reason} ->
        write_error(path, reason)
    end
  end

  defp write_error(path, reason) do
    case reason do
      :invalid_path ->
        {:error, {:invalid_argument, "'#{path}' is not a place a file can go"}}

      :reserved_name ->
        {:error, {:invalid_argument, "'#{path}' uses a name the server reserves"}}

      {:limit_reached, :athanor_storage_bytes, _cap} = reason ->
        {:error, {:invalid_argument, Prima.Refusal.message(reason)}}

      :storage_unverifiable ->
        {:error, {:unavailable, "Storage usage"}}

      # Nothing lands inside a unit before the unit exists: the refusal
      # says how a unit is made, and is the vocabulary's own.
      :no_unit ->
        {:error, :no_unit}

      # A unit's own rule refused it, in its own words (a pack's).
      {:invalid_argument, _} = refusal ->
        {:error, refusal}

      {:reserved_path, _} ->
        reserved(path)

      reason when reason in [:eisdir, :enotdir] ->
        {:error, clash(path)}

      reason ->
        storage_error("write", path, reason)
    end
  end

  # A folder goes whole; a file goes alone; a missing path is not found.
  defp remove(actor, physical, path) do
    case Arca.list_typed(actor, physical) do
      {:ok, [_ | _]} ->
        delete_tree(actor, physical, path)

      {:ok, []} ->
        if Arca.exists?(actor, physical),
          do: delete_tree(actor, physical, path),
          else: {:error, {:not_found, "File", path}}

      {:error, :enotdir} ->
        delete_file(actor, physical, path)

      {:error, reason} ->
        storage_error("delete", path, reason)
    end
  end

  defp delete_file(actor, physical, path) do
    case Arca.delete(actor, physical) do
      :ok ->
        :ok

      {:error, :not_found} ->
        {:error, {:not_found, "File", path}}

      {:error, reason} ->
        delete_refusal(path, reason)
    end
  end

  defp delete_tree(actor, physical, path) do
    case Arca.delete_tree(actor, physical) do
      :ok -> :ok
      {:error, reason} -> delete_refusal(path, reason)
    end
  end

  # The store's refusal of a delete, in the words a person reads; any
  # other answer is the store's failure.
  defp delete_refusal(path, :bundled),
    do: {:error, {:invalid_argument, "'#{path}' comes with CYFR and cannot be deleted"}}

  defp delete_refusal(path, :above_unit),
    do: {:error, {:invalid_argument, "'#{path}' holds #{held(path)} — remove them one at a time"}}

  defp delete_refusal(path, {:reserved_path, _}), do: reserved(path)

  defp delete_refusal(_path, {:invalid_argument, _} = refusal), do: {:error, refusal}
  defp delete_refusal(path, reason), do: storage_error("delete", path, reason)

  # A record CYFR keeps for itself (a pack's own, say) is no file of a
  # person's to write or delete: one sentence for both refusals.
  defp reserved(path), do: {:error, {:invalid_argument, "'#{path}' is written by CYFR alone"}}

  # What a folder above the things a person removes holds, by its path.
  defp held("aqua/crew" <> _), do: "crew members"
  defp held("aqua/scrolls"), do: "packs of scrolls"
  defp held("aqua/scrolls/" <> _), do: "scrolls"
  defp held("aqua" <> _), do: "Aqua's files"
  defp held(_entries), do: "reagents and tinctures"

  @doc """
  The refusal of a file and a folder that would share a name at `path`,
  as a write or a move into a place one of them holds is refused.
  """
  @spec clash(String.t()) :: {:conflict, String.t()}
  def clash(path) when is_binary(path),
    do: {:conflict, "'#{path}' cannot go there: a file and a folder would share a name"}

  # A write or removal refused for this server's slot (a unit's commit or
  # retirement) changed nothing, and reads as the ownership refusal itself.
  defp storage_error(_verb, _path, :not_owner), do: {:error, :not_owner}

  defp storage_error(verb, path, reason) do
    Logger.error("[Arca.Files] #{verb} #{path} failed: #{inspect(reason)}")
    {:error, {:unavailable, "Storage"}}
  end

  # ---- content ---------------------------------------------------------------

  defp decode(content, "utf8"), do: {:ok, content}
  defp decode(content, nil), do: {:ok, content}

  defp decode(content, "base64") do
    case Base.decode64(content) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:invalid_argument, "content is not valid base64"}}
    end
  end

  defp decode(_content, _other),
    do: {:error, {:invalid_argument, "encoding must be utf8 or base64"}}

  defp check_write_size(bytes) when byte_size(bytes) > @max_write,
    do: {:error, {:invalid_argument, "A write is at most #{@max_write} bytes"}}

  defp check_write_size(_bytes), do: :ok

  defp text(bytes, path) do
    if text?(bytes),
      do: :ok,
      else: {:error, {:invalid_argument, "'#{path}' is not text — write it whole instead"}}
  end

  # An entry's manifest is what registers it, so what lands there must
  # be one.
  defp valid_content(physical, bytes) do
    case Arca.Storage.locate(physical) do
      {:dir, [@entries_root | _] = unit, sentinel} ->
        if physical == unit ++ [sentinel], do: valid_manifest(bytes, sentinel), else: :ok

      _not_an_entry ->
        :ok
    end
  end

  defp valid_manifest(bytes, name) do
    with {:ok, manifest} <- Prima.Manifest.parse(bytes),
         :ok <- Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1) do
      :ok
    else
      {:error, {:invalid_manifest, sentence}} when is_binary(sentence) ->
        {:error, {:invalid_argument, "#{name}: #{sentence}"}}

      {:error, {:invalid_manifest, [failure | _]}} ->
        {:error, {:invalid_argument, "#{name}: #{Prima.Manifest.words(failure)}"}}
    end
  end

  defp text?(bytes), do: String.valid?(bytes) and not String.contains?(bytes, <<0>>)
end
