# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Hands do
  @moduledoc """
  Aqua's hands — `files`, `storage`, `http`: the model-visible
  operations that run a local reagent on its own manifest. Their table is
  `Sanctum.VirtualTools`; this module reads it, and knows the files and
  http reagents' functions as their caller (`local:files@1.0.0`'s and
  `local:http@2.0.0`'s `api` interface, each in its entry's WIT).

  Every question about a hand is answered from those rows:

    * **kind** — what `Aqua.Kinds.kind_for/2` and the Aqua page classify
      a `tool.action` as, and which reads are reviewed as safe to
      re-dispatch after an uncertain recovery (`recovery: :replay_safe`);
    * **child call** — the reagent and the call document a `tool.action`
      becomes (`child_call/3`), which `Aqua.Loop.Binding` dispatches;
    * **canonical operation** — what an `execution.run` of one of those
      reagents' functions, or a `files` call whose path lands in the
      storage boundary, IS (`canonical/3`, `canonical_files/2`): wrappers
      are aliases of canonical operations, and every policy decision is
      made on the canonical one;
    * **answer** — what the model reads of a hand's result (`answer/3`):
      an http body, which the reagent carries as base64, as its text.

  The resource boundary is `data/storage/`: a file operation inside it is
  the storage operation of the same effect, whichever tool spelled it.

  `data/playground/` is a thread's own: Aqua names its thread's
  playground page `data/playground/index.html`, and every `files` call
  under that folder is made in the calling turn's thread's folder there
  (`child_call/4`, `playground_folder/1`), the page the shell frames for
  that thread (`Prima.TinctureUrl.playground_file/1`).

  Beside the hands, it supplies what the model is told of the entries a
  launch may name (`launch_accounts/1`), read once when a turn starts.
  """

  alias Sanctum.VirtualTools

  # The table is `Sanctum.VirtualTools`'s; the reagents are read from it at
  # compile time so the patterns below match what it declares.
  @files_reagent VirtualTools.reagent_for("files")
  @http_reagent VirtualTools.reagent_for("http")
  @storage_prefix "data/storage/"
  @storage_root "data/storage"
  # A thread's playground folder's parent: what is under it is a thread's.
  @playground_root ["data", "playground"]
  # Where the athanor keeps its entries' sources (`Prima.EntryPath`).
  @source_root Enum.join(Prima.EntryPath.base_prefix(), "/")
  @source_prefix @source_root <> "/"

  @doc "The reagent a virtual tool family runs on (`Sanctum.VirtualTools.reagent_for/1`)."
  @spec reagent_for(String.t()) :: String.t() | nil
  defdelegate reagent_for(tool), to: VirtualTools

  @http_page_ops ~w(read links metadata head)
  @http_methods ~w(get options post put patch delete)

  @type canonical :: %{tool: String.t(), action: String.t(), args: map()}

  @doc "The whole virtual-tool table (`Sanctum.VirtualTools.table/0`)."
  @spec catalog() :: %{String.t() => VirtualTools.family()}
  defdelegate catalog, to: VirtualTools, as: :table

  @doc """
  Return `[{tool, [{action, kind}]}]` shaped like the MCP path's enumeration,
  so the Aqua harness can merge MCP + virtual + external surfaces into one
  uniform list (`Sanctum.VirtualTools.action_kinds/0`).
  """
  @spec list_for_panel() :: [{String.t(), [{String.t(), atom()}]}]
  defdelegate list_for_panel, to: VirtualTools, as: :action_kinds

  @doc "Whether `tool` is a virtual tool managed by Aqua."
  @spec hand?(term()) :: boolean()
  defdelegate hand?(tool), to: VirtualTools, as: :tool?

  # ---------------------------------------------------------------------------
  # References
  # ---------------------------------------------------------------------------

  @doc """
  An entry's reference at name level, as `Prima.EntryRef` parses it
  (`kind:publisher.name`, the version dropped), or nil for a string that
  is not a reference. A hand is decided by its reference at any version:
  `r:local.files:1.0.0` and `r:local.files` are the same reagent here as
  they are for the chain's admission.
  """
  @spec name_level(String.t()) :: String.t() | nil
  def name_level(reference) when is_binary(reference) do
    case Prima.EntryRef.to_name_ref(reference) do
      {:ok, name_ref} -> name_ref
      {:error, _not_a_reference} -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # The accounts a launch may name
  # ---------------------------------------------------------------------------

  @typedoc """
  The reagents and tinctures a turn's launches may name an entry for:
  each one's reference with the names of the person's own entries their
  standing answers let it use when Aqua calls it, ordered by reference.
  """
  @type launch_accounts :: %{apps: [{String.t(), [String.t()]}]}

  @doc """
  The entries a launch may name (`connection`), read once when a turn
  starts: for each reagent a standing answer names an entry for with the
  person's Aqua as caller (`Sanctum.Vault.list/1`'s uses), the names of
  the person's own live entries their answers allow it
  (`Sanctum.Questions.allowed_entries/3`), ordered by reference. One with
  none is not listed; a share is never named by a launch, since a
  `connection` names an own entry. A store that cannot answer is nil,
  never an empty list: the model then reads the declared description.
  Names only: never an entry's id or a value. What the model reads of it
  is bounded where it is rendered (`Aqua.Loop.Request.tool_definitions/2`).
  """
  @spec launch_accounts(Sanctum.Context.t()) :: launch_accounts() | nil
  def launch_accounts(%Sanctum.Context{} = ctx) do
    caller = Prima.Question.Caller.encode({:agent, Prima.AgentRef.soul_name()})

    with {:ok, entries} <- Sanctum.Vault.list(ctx),
         false <- Enum.any?(entries, &is_nil(&1.used_by)),
         {:ok, apps} <- allowed(ctx, askers(entries, caller), caller) do
      %{apps: apps}
    else
      _unread -> nil
    end
  end

  # The reagents a standing answer for Aqua as caller names an entry for.
  defp askers(entries, caller) do
    for %{used_by: [_ | _] = uses} <- entries,
        %{asker: asker, caller: ^caller} <- uses,
        uniq: true,
        do: asker
  end

  defp allowed(ctx, askers, caller) do
    askers
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn asker, {:ok, apps} ->
      case Sanctum.Questions.allowed_entries(ctx, asker, caller) do
        {:ok, by_line} ->
          names =
            for {_line, entries} <- by_line,
                %{vault_entry_id: _, name: name} <- entries,
                uniq: true,
                do: name

          {:cont, {:ok, if(names == [], do: apps, else: [{asker, Enum.sort(names)} | apps])}}

        {:error, _unread} = unread ->
          {:halt, unread}
      end
    end)
    |> case do
      {:ok, apps} -> {:ok, Enum.reverse(apps)}
      unread -> unread
    end
  end

  @doc "Whether a reference names a reagent a hand runs on, at any version."
  @spec hand_reagent?(String.t()) :: boolean()
  def hand_reagent?(reference) when is_binary(reference) do
    name_level(reference) in VirtualTools.reagents()
  end

  def hand_reagent?(_), do: false

  # ---------------------------------------------------------------------------
  # Child call — the reagent's call one virtual call becomes
  # ---------------------------------------------------------------------------

  @doc """
  The reagent and the call document (`Prima.Call`) one virtual
  `tool.action` becomes, so a call the host decides runs the very same
  request. A member the model leaves out stays out, and the reagent's own
  default stands for it.

  A `files` call whose path is under `data/playground/` is made in
  `folder`, the calling turn's thread's folder there
  (`playground_folder/1`): the path is read as storage reads it, empty
  segments dropped, so `/data/playground/…` and `data//playground/…` are
  under it too, and what follows `data/playground/` is placed in
  `folder`, unless it already begins with `folder`. A path naming another
  thread's folder therefore names a folder inside this thread's, and a
  `..` stays where it was, for storage to refuse. With no folder such a
  call is refused.
  """
  @spec child_call(String.t(), String.t(), map(), String.t() | nil) ::
          {:ok, %{reagent: String.t(), call: Prima.Call.t()}} | {:error, String.t()}
  def child_call(tool, action, args, folder \\ nil)

  def child_call("files", action, args, folder) when is_map(args) do
    with {:ok, args} <- in_playground(action, args, folder),
         {:ok, function, call_args} <- files_call(action, args),
         do: called(@files_reagent, function, call_args)
  end

  def child_call("storage", action, args, _folder) when is_map(args) do
    with {:ok, function, call_args} <- storage_call(action, args),
         do: called(@files_reagent, function, call_args)
  end

  def child_call("http", action, args, _folder) when is_map(args) do
    with {:ok, function, call_args} <- http_call(action, args),
         do: called(@http_reagent, function, call_args)
  end

  def child_call(tool, _action, _args, _folder), do: {:error, "#{tool} is not a virtual tool"}

  @doc """
  The folder under `data/playground/` a turn of `thread` writes its page
  in: `daily` on the daily thread, whichever day's, so it keeps one page
  across days, and the thread's own id on any other; nil for a thread of
  neither shape (`Prima.TinctureUrl.playground_thread?/1`).
  """
  @spec playground_folder(term()) :: String.t() | nil
  def playground_folder(%{kind: "daily"}), do: "daily"

  def playground_folder(%{id: id}),
    do: if(Prima.TinctureUrl.playground_thread?(id) and id != "daily", do: id)

  def playground_folder(_thread), do: nil

  defp in_playground(action, args, folder) do
    key = if action == "search", do: "base_path", else: "path"

    with path when is_binary(path) <- Map.get(args, key),
         [_, _ | rest] = segments <- String.split(path, "/", trim: true),
         true <- Enum.take(segments, 2) == @playground_root do
      if is_binary(folder) do
        rest = if List.first(rest) == folder, do: tl(rest), else: rest
        {:ok, Map.put(args, key, Enum.join(@playground_root ++ [folder | rest], "/"))}
      else
        {:error, "data/playground/ is a thread's own, and this call is made in no thread"}
      end
    else
      _not_under_it -> {:ok, args}
    end
  end

  defp called(reagent, function, args) do
    case Prima.Call.new(function, args) do
      {:ok, call} -> {:ok, %{reagent: reagent, call: call}}
      {:error, _not_a_call} -> {:error, "#{function} is not a call a hand makes"}
    end
  end

  defp files_call("read", args),
    do:
      {:ok, "api#read-lines",
       %{"path" => str(args, "path")}
       |> copy_arg(args, "start_line", "start-line")
       |> copy_arg(args, "end_line", "end-line")}

  defp files_call("write", args),
    do: {:ok, "api#write-text", %{"path" => str(args, "path"), "content" => str(args, "content")}}

  defp files_call("edit", args),
    do:
      {:ok, "api#edit",
       %{"path" => str(args, "path"), "edits" => line_edits(Map.get(args, "edits", []))}}

  defp files_call("search", args),
    do:
      {:ok, "api#search",
       %{"base-path" => str(args, "base_path", "."), "pattern" => str(args, "pattern", "*")}}

  defp files_call("grep", args) do
    call = %{"path" => str(args, "path", "."), "pattern" => str(args, "pattern")}

    call =
      case Map.get(args, "include") do
        include when is_binary(include) -> Map.put(call, "include", include)
        _ -> call
      end

    {:ok, "api#grep", call}
  end

  defp files_call("tree", args),
    do: {:ok, "api#tree", copy_arg(%{"path" => str(args, "path", ".")}, args, "depth", "depth")}

  defp files_call("list", args), do: {:ok, "api#list", %{"path" => str(args, "path", ".")}}
  defp files_call("delete", args), do: {:ok, "api#delete", %{"path" => str(args, "path")}}
  defp files_call(other, _args), do: {:error, "Unknown files action: #{other}"}

  # Each edit as the reagent's `line-edit` names its members; anything else
  # the model wrote beside them is not sent.
  defp line_edits(edits) when is_list(edits) do
    for edit <- edits do
      if is_map(edit), do: Map.take(edit, ~w(action start end content)), else: edit
    end
  end

  defp line_edits(edits), do: edits

  defp storage_call(action, args) do
    key = str(args, "key")
    path = @storage_prefix <> key <> ".json"

    case action do
      "write" ->
        content = Jason.encode!(Map.get(args, "value"), pretty: true)
        {:ok, "api#write-text", %{"path" => path, "content" => content}}

      "read" ->
        {:ok, "api#read-lines", %{"path" => path}}

      "list" ->
        list_path = if key == "", do: @storage_root, else: @storage_prefix <> key
        {:ok, "api#tree", %{"path" => list_path, "depth" => 2}}

      "delete" ->
        {:ok, "api#delete", %{"path" => path}}

      other ->
        {:error, "Unknown storage action: #{other}"}
    end
  end

  # The model's `action` is the wrapper's, not the reagent's: a page
  # operation is its function, a method is `fetch` with that method. The
  # model writes headers as an object and a body as text; the reagent
  # takes headers as pairs and a body as padded base64.
  defp http_call(action, args) when action in @http_page_ops do
    call =
      %{"url" => str(args, "url")}
      |> put_headers(args)
      |> then(&if(action == "links", do: copy_arg(&1, args, "max", "max"), else: &1))

    {:ok, "api#" <> action, call}
  end

  defp http_call(action, args) when action in @http_methods do
    call =
      %{"url" => str(args, "url"), "method" => action}
      |> put_headers(args)
      |> then(fn call ->
        case Map.get(args, "body") do
          body when is_binary(body) -> Map.put(call, "body", Base.encode64(body))
          _none -> call
        end
      end)

    {:ok, "api#fetch", call}
  end

  defp http_call(other, _args), do: {:error, "Unknown http action: #{other}"}

  defp put_headers(call, %{"headers" => headers})
       when is_map(headers) and map_size(headers) > 0 do
    Map.put(
      call,
      "headers",
      headers |> Enum.sort() |> Enum.map(fn {name, value} -> [name, header_value(value)] end)
    )
  end

  defp put_headers(call, %{"headers" => headers}) when is_list(headers) and headers != [],
    do: Map.put(call, "headers", headers)

  defp put_headers(call, _args), do: call

  defp header_value(value) when is_binary(value), do: value
  defp header_value(value), do: Jason.encode!(value)

  defp str(args, key, default \\ "") do
    case Map.get(args, key) do
      value when is_binary(value) -> value
      _ -> default
    end
  end

  defp copy_arg(call, args, from, to) do
    case Map.fetch(args, from) do
      {:ok, value} when not is_nil(value) -> Map.put(call, to, value)
      _absent -> call
    end
  end

  # ---------------------------------------------------------------------------
  # Answers — what the model reads of a hand's result
  # ---------------------------------------------------------------------------

  @doc """
  What the model reads of a hand's result, a value of its function's
  result in the JSON form: as it is, but for an http method's response,
  whose body the reagent carries as padded base64: the model reads it
  as its text when its bytes are UTF-8, and otherwise as the base64 the
  reagent gave, with `"body-encoding": "base64"` beside it.
  """
  @spec answer(String.t(), String.t(), term()) :: term()
  def answer("http", action, %{"ok" => %{"body" => body} = response})
      when action in @http_methods and is_binary(body) do
    case Base.decode64(body) do
      {:ok, bytes} ->
        if String.valid?(bytes),
          do: %{"ok" => %{response | "body" => bytes}},
          else: %{"ok" => Map.put(response, "body-encoding", "base64")}

      :error ->
        %{"ok" => Map.put(response, "body-encoding", "base64")}
    end
  end

  def answer(_tool, _action, result), do: result

  # ---------------------------------------------------------------------------
  # Canonical operations — what a request IS, whichever tool spelled it
  # ---------------------------------------------------------------------------

  @doc """
  The canonical virtual operations an `execution.run` of `reference`'s
  `function` with `args` denotes: `{:ok, candidates}` with the canonical
  one first, `{:error, :not_virtual}` for a reference that is not one of
  the wrapped reagents, and `{:error, :unknown_operation}` for a call no
  virtual action builds. Each candidate carries the virtual tool's own
  `args`, so the call is decided on the virtual action and `child_call/3`
  runs it.
  """
  @spec canonical(String.t(), term(), map()) ::
          {:ok, [canonical()]} | {:error, :not_virtual | :unknown_operation}
  def canonical(reference, function, args) when is_binary(reference) and is_map(args) do
    case name_level(reference) do
      @files_reagent -> files_canonical(function, args)
      @http_reagent -> http_canonical(function, args)
      _ -> {:error, :not_virtual}
    end
  end

  def canonical(_reference, _function, _args), do: {:error, :not_virtual}

  @doc """
  The canonical operation of a direct `files` call: the storage operation
  of the same effect when its path lands in `data/storage/`, itself
  otherwise. A files action with no storage equivalent (edit, search,
  grep) inside the boundary is `{:error, :not_a_storage_operation}`.
  """
  @spec canonical_files(String.t(), map()) ::
          {:ok, canonical()} | {:error, :not_a_storage_operation | :unknown_operation}
  def canonical_files(action, args) when is_binary(action) and is_map(args) do
    path = str(args, if(action == "search", do: "base_path", else: "path"))

    cond do
      is_nil(VirtualTools.action("files", action)) ->
        {:error, :unknown_operation}

      source_path?(path) ->
        # An entry's source is not the files reagent's to write: its
        # manifest reaches `data/`. The host-side `source` tool owns this, with its
        # own offered keys, so a member offered `files.write` for `data/`
        # is not offered a rewrite of an entry's code.
        {:ok, %{tool: "source", action: action, args: args}}

      not storage_path?(path) ->
        {:ok, %{tool: "files", action: action, args: args}}

      action in ["read", "write", "delete", "tree", "list"] ->
        {:ok, storage_op(files_to_storage(action), path, args)}

      true ->
        {:error, :not_a_storage_operation}
    end
  end

  defp files_to_storage("read"), do: "read"
  defp files_to_storage("write"), do: "write"
  defp files_to_storage("delete"), do: "delete"
  defp files_to_storage(_tree_or_list), do: "list"

  # The files reagent's function a hand calls, and the hand action it is.
  @files_actions %{
    "api#read-lines" => "read",
    "api#write-text" => "write",
    "api#edit" => "edit",
    "api#search" => "search",
    "api#grep" => "grep",
    "api#tree" => "tree",
    "api#list" => "list",
    "api#delete" => "delete"
  }

  defp files_canonical(function, args) when is_map_key(@files_actions, function) do
    action = @files_actions[function]
    path = str(args, if(action == "search", do: "base-path", else: "path"))

    if storage_path?(path),
      do: storage_canonical(action, path, args),
      else: {:ok, [%{tool: "files", action: action, args: files_args(action, args)}]}
  end

  defp files_canonical(_function, _args), do: {:error, :unknown_operation}

  # A files call's arguments in the hand's own spelling.
  defp files_args("read", args),
    do:
      args
      |> take(["path"])
      |> copy_arg(args, "start-line", "start_line")
      |> copy_arg(args, "end-line", "end_line")

  defp files_args("search", args),
    do: args |> take(["pattern"]) |> copy_arg(args, "base-path", "base_path")

  defp files_args("write", args), do: take(args, ["path", "content"])
  defp files_args("edit", args), do: take(args, ["path", "edits"])
  defp files_args("grep", args), do: take(args, ["path", "pattern", "include"])
  defp files_args("tree", args), do: take(args, ["path", "depth"])
  defp files_args(_list_or_delete, args), do: take(args, ["path"])

  defp storage_canonical("read", path, _args), do: {:ok, [storage_op("read", path, %{})]}

  defp storage_canonical("write", path, args) do
    value =
      case Jason.decode(str(args, "content")) do
        {:ok, decoded} -> decoded
        _ -> str(args, "content")
      end

    {:ok, [storage_op("write", path, %{"value" => value})]}
  end

  defp storage_canonical(list, path, _args) when list in ["tree", "list"],
    do: {:ok, [storage_op("list", path, %{})]}

  defp storage_canonical("delete", path, _args), do: {:ok, [storage_op("delete", path, %{})]}
  defp storage_canonical(_other, _path, _args), do: {:error, :unknown_operation}

  defp storage_op(action, path, extra) do
    %{tool: "storage", action: action, args: Map.put(extra, "key", storage_key(path))}
  end

  defp storage_key(path) do
    path
    |> String.replace_prefix(@storage_root, "")
    |> String.trim_leading("/")
    |> String.replace_suffix(".json", "")
  end

  defp source_path?(path) when is_binary(path),
    do: path == @source_root or String.starts_with?(path, @source_prefix)

  defp storage_path?(path) when is_binary(path),
    do: path == @storage_root or String.starts_with?(path, @storage_prefix)

  defp http_canonical("api#" <> op, args) when op in @http_page_ops do
    {:ok, [%{tool: "http", action: op, args: http_args(op, args)}]}
  end

  # A body a hand sends is text: one whose base64 is not UTF-8 text is no
  # call the hands build.
  defp http_canonical("api#fetch", args) do
    method = args |> Map.get("method", "get") |> to_string()

    with true <- method in @http_methods,
         {:ok, body} <- text_body(args) do
      {:ok, [%{tool: "http", action: method, args: put_body(http_args(method, args), body)}]}
    else
      _ -> {:error, :unknown_operation}
    end
  end

  defp http_canonical(_function, _args), do: {:error, :unknown_operation}

  defp http_args(op, args) do
    args
    |> take(if(op == "links", do: ["url", "max"], else: ["url"]))
    |> then(fn hand ->
      case Map.get(args, "headers") do
        pairs when is_list(pairs) and pairs != [] -> Map.put(hand, "headers", headers(pairs))
        _none -> hand
      end
    end)
  end

  # Pairs as the model's object, a repeated name's last value kept.
  defp headers(pairs) do
    for pair <- pairs,
        match?([name, value] when is_binary(name) and is_binary(value), pair),
        into: %{},
        do: List.to_tuple(pair)
  end

  defp text_body(%{"body" => body}) when is_binary(body) do
    with {:ok, bytes} <- Base.decode64(body),
         true <- String.valid?(bytes) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  defp text_body(%{"body" => nil}), do: {:ok, nil}
  defp text_body(%{"body" => _other}), do: :error
  defp text_body(_args), do: {:ok, nil}

  defp put_body(args, nil), do: args
  defp put_body(args, body), do: Map.put(args, "body", body)

  defp take(input, keys) do
    Map.new(
      Enum.flat_map(keys, fn key ->
        if(Map.has_key?(input, key), do: [{key, input[key]}], else: [])
      end)
    )
  end
end
