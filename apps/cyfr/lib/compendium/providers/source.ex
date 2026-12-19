# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Source do
  @moduledoc """
  The `source` tool: an agent's hands on the source of a `local` entry.

  Paths are `entries/local/{kind}/{name}/{version}/…`. The tool reads,
  searches and edits the files inside a version directory, through
  `Arca.Files` under the caller's actor, so the tier rules, the storage
  cap and the entry's re-registration are the ones the Files page
  applies. It refuses:

    * another publisher's entry — a pulled entry is forked, not
      rewritten;
    * writing, editing or deleting the version directory itself — an
      entry's version is made and removed whole by the entry verbs
      (`tree` lists it);
    * writing, editing or deleting the manifest at any spelling but
      `cyfr-manifest.json` — `Arca.Files` validates a manifest written
      at its own name, and another spelling would reach it unvalidated
      on a case-insensitive filesystem;
    * what a build writes: a reagent's compiled `reagent.wasm` and the
      `wit/` folder beside it, which registration compares with it (the
      crate's own WIT is under `src/wit/`), and a tincture's `dist/`.

  `scoped/2` is the one decision. It admits the path (`admit/1`): it
  validates the segments with `Prima.PathSafety`, reads the entry they
  name with the layout's one parser (`Compendium.EntryPath.parse/1`)
  and holds it to the `local` publisher; then it compares names below
  the version directory after Unicode compatibility normalisation and case
  folding, so no spelling a case-insensitive filesystem resolves to a
  refused file reaches `Arca.Files`.

  The tool is in-chain only; a person edits through Files. Its actions are
  their own policy keys, so a grant for `files.write` on `data/` never
  covers an entry's code.
  """

  @behaviour Prima.Provider

  alias Arca.Files
  alias Sanctum.Context

  @max_grep_matches 200
  @max_tree_entries 500
  @mutations ~w(write edit delete)
  @manifest Compendium.EntryPath.manifest_name()
  @dist "dist"
  @wit Compendium.EntryPath.wit_name()
  # The one spelling of what `scoped/2` accepts, as the tool's description,
  # its argument and its refusal say it.
  @grammar "entries/local/{kind}/{name}/{version}/"

  @impl true
  def service, do: "compendium"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}

    # Every action names its file or folder by the one argument, in the
    # grammar `scoped/2` reads, and declares it as its resource, so a
    # request's preview names the path it touches.
    path =
      Arg.new("path", :string,
        required: true,
        description: "#{@grammar}… — a file, or a folder for tree"
      )

    Operation.tool(
      [
        Operation.new(
          "source",
          "tree",
          "Tree source",
          [
            path
          ],
          kind: :read,
          planes: [:in_chain],
          permission: :storage_read,
          recovery: :replay_safe,
          resource: {"path", :storage_path},
          answers: [listing_answer()]
        ),
        Operation.new(
          "source",
          "read",
          "Read source",
          [
            path
          ],
          kind: :read,
          planes: [:in_chain],
          permission: :storage_read,
          recovery: :replay_safe,
          resource: {"path", :storage_path},
          answers: [file_answer()]
        ),
        Operation.new(
          "source",
          "grep",
          "Grep source",
          [
            path,
            Arg.new("pattern", :string,
              required: true,
              description: "grep: a regular expression"
            ),
            Arg.new("include", :string,
              description: "grep: only files whose name ends with this, e.g. .rs"
            )
          ],
          kind: :read,
          planes: [:in_chain],
          permission: :storage_read,
          recovery: :replay_safe,
          resource: {"path", :storage_path},
          answers: [matches_answer()]
        ),
        Operation.new(
          "source",
          "write",
          "Write source",
          [
            path,
            Arg.new("content", :string,
              required: true,
              bulk: true,
              description: "write: the file's new content"
            )
          ],
          kind: :write,
          planes: [:in_chain],
          permission: :storage_write,
          resource: {"path", :storage_path},
          answers: [written_answer()]
        ),
        Operation.new(
          "source",
          "edit",
          "Edit source",
          [
            path,
            Arg.new(
              "edits",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("action", :string,
                      required: true,
                      enum: ["replace", "insert", "delete"]
                    ),
                    Arg.new("start", :integer, required: true),
                    Arg.new("end", :integer),
                    Arg.new("content", :string, bulk: true)
                  ]}
               )},
              required: true,
              description:
                "edit: line operations applied together, highest line first; each is {action: replace|insert|delete, start, end, content}",
              min: 1
            )
          ],
          kind: :write,
          planes: [:in_chain],
          permission: :storage_write,
          resource: {"path", :storage_path},
          answers: [edited_answer()]
        ),
        Operation.new(
          "source",
          "delete",
          "Delete source",
          [
            path
          ],
          kind: :destructive,
          planes: [:in_chain],
          permission: :storage_write,
          resource: {"path", :storage_path},
          answers: [deleted_answer()]
        )
      ],
      description:
        "The source of an entry you are authoring, under #{@grammar}, its kind r for a reagent or t for a tincture. Read, search and edit it; what a build writes (a reagent's reagent.wasm and wit/, a tincture's dist/) is not written here.",
      title: "Entry source"
    )
  end

  # What source's actions answer, as `dispatch/4` and `Arca.Files` build
  # each success. No word of an entry names an action: a view of the tool
  # shows these to a caller shown only some of its actions.
  defp listing_answer do
    answer("listing", "The files under the folder, by their paths below it", [
      Prima.Arg.new("path", :string, required: true),
      Prima.Arg.new("files", {:array, Prima.Arg.new(nil, :string)},
        required: true,
        max: @max_tree_entries,
        description: "At most #{@max_tree_entries}, sorted"
      ),
      Prima.Arg.new("truncated", :boolean,
        required: true,
        description: "True when more files are there than are listed"
      )
    ])
  end

  defp file_answer do
    answer("file", "The file's bytes", [
      Prima.Arg.new("path", :string, required: true),
      Prima.Arg.new("size", :integer, required: true, min: 0, description: "In bytes"),
      Prima.Arg.new("content", :string,
        required: true,
        description: "The text, or the bytes in base64 when they are no UTF-8 text"
      ),
      Prima.Arg.new("encoding", :string, required: true, enum: ["utf8", "base64"])
    ])
  end

  defp matches_answer do
    match =
      Prima.Arg.new(
        nil,
        {:record,
         [
           Prima.Arg.new("file", :string,
             required: true,
             description: "Its path below the folder"
           ),
           Prima.Arg.new("line", :integer, required: true, min: 1, description: "From 1"),
           Prima.Arg.new("text", :string, required: true)
         ]}
      )

    answer("matches", "The lines that match, in the folder's text files", [
      Prima.Arg.new("path", :string, required: true),
      Prima.Arg.new("matches", {:array, match},
        required: true,
        max: @max_grep_matches,
        description: "At most #{@max_grep_matches}"
      ),
      Prima.Arg.new("count", :integer, required: true, min: 0, max: @max_grep_matches)
    ])
  end

  defp written_answer do
    answer("written", "The file as it was put", [
      Prima.Arg.new("written", :string, required: true, description: "The file's path"),
      Prima.Arg.new("size", :integer, required: true, min: 0, description: "In bytes")
    ])
  end

  defp edited_answer do
    answer("edited", "The file changed", [
      Prima.Arg.new("written", :string, required: true, description: "The file's path")
    ])
  end

  defp deleted_answer do
    answer("deleted", "The file or folder removed", [
      Prima.Arg.new("deleted", :string, required: true, description: "Its path")
    ])
  end

  defp answer(name, description, fields),
    do: Prima.Arg.new(name, {:record, fields}, description: description)

  @impl true
  def handle("source", %Context{} = ctx, %{"action" => action} = args) do
    with {:ok, path} <- scoped(Map.get(args, "path"), action),
         {:error, reason} <- dispatch(action, Context.actor(ctx), path, args) do
      # A registry's own error leaves as its refusal, never the struct.
      {:error, Compendium.Providers.Shared.refusal(reason)}
    end
  end

  def handle(_name, _ctx, _args), do: {:error, :unknown_tool}

  # ---------------------------------------------------------------------------
  # Scope
  # ---------------------------------------------------------------------------

  @doc """
  The entry a path names, admitted as this tool admits every path it
  acts on: segments `Prima.PathSafety` holds safe, read by the layout's
  one parser (`Compendium.EntryPath.parse/1`), of the `local`
  publisher. Whatever is then read under it is read under the caller's
  actor, so no path reaches another athanor's tree (`Arca.Files`).
  Answers the path's segments and what the parser read of them, or the
  refusal in this tool's words. Aqua's browser admits the tincture
  version it shows by it (`Compendium.Tincture.files/3`).
  """
  @spec admit(String.t()) ::
          {:ok, [String.t()], map()} | {:error, {:invalid_argument, String.t()}}
  def admit(path) when is_binary(path), do: admit(path, nil)

  defp admit(path, action) do
    segments = String.split(path, "/", trim: true)

    with :ok <- safe(segments),
         {:ok, parts} <- entry(segments, action, path),
         :ok <- local_publisher(parts.publisher) do
      {:ok, segments, parts}
    end
  end

  # Refusals are worded, so an agent is told what it may edit rather than
  # being handed a storage error.
  defp scoped(path, action) when is_binary(path) do
    with {:ok, segments, parts} <- admit(path, action),
         :ok <- source_file(parts.kind, parts.rest, action) do
      {:ok, Enum.join(segments, "/")}
    end
  end

  defp scoped(_path, _action),
    do: {:error, {:invalid_argument, "source needs a path"}}

  # The entry a path names, read by the one parser of the layout
  # (`Compendium.EntryPath.parse/1`), so this tool reaches exactly the
  # version directories registration and the overlay recognise. `tree` also
  # lists an entry's name directory, the parent of its versions: the
  # path the parser reads as the parent of a version it would accept.
  defp entry(segments, action, path) do
    case Compendium.EntryPath.parse(segments) do
      {:ok, parts} ->
        {:ok, parts}

      :error when action == "tree" and length(segments) == 4 ->
        case Compendium.EntryPath.parse(segments ++ ["0.0.0"]) do
          {:ok, parts} -> {:ok, parts}
          :error -> outside(path)
        end

      :error ->
        outside(path)
    end
  end

  defp outside(path) do
    {:error,
     {:invalid_argument,
      "source works inside #{@grammar} — '#{path}' is not an entry version's own source"}}
  end

  # `.`, `..`, empty and encoded segments never reach a name comparison.
  defp safe(segments) do
    case Prima.PathSafety.validate_segments(segments) do
      :ok -> :ok
      {:error, {_refusal, message}} -> {:error, {:invalid_argument, message}}
    end
  end

  # The spelling a comparison sees: `CYFR-Manifest.JSON` and its fullwidth
  # forms are the manifest to a case-insensitive filesystem.
  defp fold(name) do
    case :unicode.characters_to_nfkc_binary(name) do
      normalized when is_binary(normalized) -> String.downcase(normalized)
      _invalid -> name
    end
  end

  defp local_publisher(publisher) do
    if Compendium.EntryPath.local_publisher?(publisher),
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "'#{publisher}' is another publisher's entry — its source is not yours to edit"}}
  end

  # Every name below compares folded (`fold/1`); the manifest's own
  # spelling is told from its other spellings by `named`, as given.
  defp source_file(_kind, [], action) when action in @mutations,
    do:
      {:error,
       {:invalid_argument,
        "an entry's version is created and deleted whole, not through its source — " <>
          "name a file inside it"}}

  defp source_file(kind, named, action) do
    artifact = Compendium.EntryPath.wasm_name()
    rest = Enum.map(named, &fold/1)

    cond do
      kind == "r" and rest == [artifact] ->
        {:error,
         {:invalid_argument,
          "#{artifact} is written by a build, not by hand — edit the source and compile"}}

      kind == "r" and match?([@wit | _], rest) and action in @mutations ->
        {:error,
         {:invalid_argument,
          "#{@wit}/ holds the WIT a build compiled against — edit src/#{@wit}/ and compile"}}

      match?([@dist | _], rest) ->
        {:error,
         {:invalid_argument, "dist/ holds a build's output — edit the source it is built from"}}

      rest == [@manifest] and named != [@manifest] and action in @mutations ->
        {:error,
         {:invalid_argument,
          "'#{Enum.join(named, "/")}' is the entry's manifest by another spelling — " <>
            "write it as #{@manifest}"}}

      true ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Actions
  # ---------------------------------------------------------------------------

  defp dispatch("read", actor, path, _args), do: Files.read(actor, path)

  defp dispatch("write", actor, path, args) do
    case Map.get(args, "content") do
      content when is_binary(content) -> Files.write(actor, path, content)
      _ -> {:error, {:invalid_argument, "write needs content"}}
    end
  end

  defp dispatch("delete", actor, path, _args), do: Files.delete(actor, path)

  defp dispatch("tree", actor, path, _args) do
    case walk(actor, path, "", @max_tree_entries) do
      {:ok, files} ->
        {shown, rest} = Enum.split(Enum.sort(files), @max_tree_entries)
        {:ok, %{path: path, files: shown, truncated: rest != []}}

      error ->
        error
    end
  end

  defp dispatch("grep", actor, path, args) do
    with {:ok, pattern} <- compile_pattern(Map.get(args, "pattern")),
         {:ok, %{files: files}} <- dispatch("tree", actor, path, args) do
      include = Map.get(args, "include")

      matches =
        files
        |> Enum.filter(&included?(&1, include))
        |> Enum.flat_map(&grep_file(actor, path, &1, pattern))
        |> Enum.take(@max_grep_matches)

      {:ok, %{path: path, matches: matches, count: length(matches)}}
    end
  end

  defp dispatch("edit", actor, path, args) do
    with {:ok, edits} <- edit_list(Map.get(args, "edits")) do
      Files.update(actor, path, fn content ->
        with {:ok, edited} <- apply_edits(String.split(content, "\n"), edits) do
          {:ok, Enum.join(edited, "\n")}
        end
      end)
    end
  end

  defp dispatch(action, _actor, _path, _args),
    do: {:error, {:invalid_argument, "unknown source action: #{action}"}}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Recursion through the domain's own listing, so a folder this tool may
  # not see stays unseen here too.
  defp walk(_actor, _base, _prefix, budget) when budget <= 0, do: {:ok, []}

  defp walk(actor, base, prefix, budget) do
    path = if prefix == "", do: base, else: base <> "/" <> prefix

    case Files.list(actor, path) do
      {:ok, %{entries: entries}} ->
        Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
          rel = if prefix == "", do: entry.name, else: prefix <> "/" <> entry.name

          case entry.kind do
            :dir ->
              case walk(actor, base, rel, budget - length(acc)) do
                {:ok, nested} -> {:cont, {:ok, acc ++ nested}}
                error -> {:halt, error}
              end

            _ ->
              {:cont, {:ok, acc ++ [rel]}}
          end
        end)

      error ->
        error
    end
  end

  defp compile_pattern(pattern) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, regex} -> {:ok, regex}
      {:error, _} -> {:error, {:invalid_argument, "'#{pattern}' is not a regular expression"}}
    end
  end

  defp compile_pattern(_), do: {:error, {:invalid_argument, "grep needs a pattern"}}

  defp included?(_file, nil), do: true
  defp included?(file, suffix) when is_binary(suffix), do: String.ends_with?(file, suffix)

  defp grep_file(actor, base, relative, pattern) do
    case Files.read(actor, base <> "/" <> relative) do
      {:ok, %{content: content, encoding: "utf8"}} ->
        content
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _n} -> Regex.match?(pattern, line) end)
        |> Enum.map(fn {line, n} -> %{file: relative, line: n, text: line} end)

      _ ->
        []
    end
  end

  defp edit_list(edits) when is_list(edits) and edits != [], do: {:ok, edits}
  defp edit_list(_), do: {:error, {:invalid_argument, "edit needs a non-empty edits list"}}

  # Applied highest line first, so an earlier edit cannot move the lines a
  # later one names.
  defp apply_edits(lines, edits) do
    edits
    |> Enum.with_index(1)
    |> Enum.sort_by(fn {edit, _position} -> -start_of(edit) end)
    |> Enum.reduce_while({:ok, lines}, fn {edit, position}, {:ok, acc} ->
      case apply_edit(acc, edit) do
        {:ok, next} -> {:cont, {:ok, next}}
        :malformed -> {:halt, malformed(edit, position)}
        error -> {:halt, error}
      end
    end)
  end

  # An edit off its shape is named by its position in the list and its
  # kind, never by its content, which a refusal's sentence would carry into
  # the call log's error (of the argument itself the log keeps the length
  # alone).
  defp malformed(edit, position) do
    kind =
      case edit do
        %{"action" => action} when action in ["replace", "insert", "delete"] -> action
        _ -> "an unknown kind"
      end

    {:error,
     {:invalid_argument,
      "edit #{position} (#{kind}) is not {action: replace|insert|delete, start, end, " <>
        "content}: replace takes start, end and content, delete takes start and end, " <>
        "insert takes start and content"}}
  end

  defp start_of(%{"start" => start}) when is_integer(start), do: start
  defp start_of(_), do: 0

  # A replace and an insert name the content they write: an absent one is
  # refused as off its shape, never read as an empty line.
  defp apply_edit(lines, %{"action" => "insert", "start" => start, "content" => content})
       when is_integer(start) and is_binary(content) do
    {before, rest} = Enum.split(lines, max(start - 1, 0))
    {:ok, before ++ String.split(content, "\n") ++ rest}
  end

  defp apply_edit(lines, %{"action" => action, "start" => start, "end" => stop} = edit)
       when action in ["replace", "delete"] and is_integer(start) and is_integer(stop) and
              start >= 1 and stop >= start and
              (action == "delete" or is_binary(:erlang.map_get("content", edit))) do
    if stop > length(lines) do
      {:error,
       {:invalid_argument, "line #{stop} is past the end of the file (#{length(lines)} lines)"}}
    else
      {before, rest} = Enum.split(lines, start - 1)
      kept = Enum.drop(rest, stop - start + 1)

      replacement =
        if action == "replace", do: String.split(edit["content"], "\n"), else: []

      {:ok, before ++ replacement ++ kept}
    end
  end

  defp apply_edit(_lines, _edit), do: :malformed
end
