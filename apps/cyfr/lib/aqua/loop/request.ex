# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.Request do
  @moduledoc """
  The `model/chat@1` request a turn sends, built from what the tape
  holds and what the agent may call.

  The tool surface is the member's offered set (`Aqua.Offered`) over the
  tools that exist: a tool is offered when at least one of its actions
  is, and its `action` enum is those actions. A hand keeps the
  schema the guest offered; a catalog tool keeps its own, narrowed to
  those actions and their arguments alone, but for the
  account an `execution.run` names (`connection`), which lists the apps
  the person's answers let Aqua use named entries for and those names,
  never an entry's id or a value; an outside server's tool rides under
  the one name its key spells, as its server lists it, when every harness
  carries it (`tools/2`); the `ui` event is always offered.

  The messages are the projection shaped for the chat grammar (`Prima.Model`), each row in
  the words `Aqua.Reader` reads it in: what the reading agent said and the
  tool calls of one step are one `assistant` message with the stored
  typed blocks; what is said to it is a `user` message. A request the
  reading agent made itself is its tool call's to show, and is read as a
  row only once a compaction summarized that call away while the
  request still waits (`Aqua.Loop.Planner.pinned?/1`). Tool results ride
  a `tool` message with the call's name, a compaction stands in for the
  rows before its boundary, and a call that never got its result carries
  a synthetic one saying so. The turn's attachments are typed blocks on
  its initiating message, after the chat its question was asked beside
  (`beside_block/1`), and a later post's files are typed blocks on that
  post's own message, where it stands.
  """

  alias Aqua.{Reader, Tape}

  @default_max_tokens 16_384
  # The apps the `connection` argument lists, at most.
  @accounts_listed 50
  @ui_tool "ui"

  @hand_schemas %{
    "files" => %{
      "description" =>
        "File operations on the athanor's files. Use action=read to view files (returns line-numbered content), " <>
          "write to create or overwrite, edit to apply line edits, search for a glob, grep for text " <>
          "(its case ignored), list for the paths directly under a directory, tree to draw a " <>
          "directory as a tree, delete to remove.",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "File or directory path (read/write/edit/grep/tree/list/delete)"
        },
        "content" => %{"type" => "string", "description" => "File content (write)"},
        "start_line" => %{
          "type" => "integer",
          "description" => "1-based start line (read, optional)"
        },
        "end_line" => %{
          "type" => "integer",
          "description" => "Inclusive end line (read, optional)"
        },
        "edits" => %{
          "type" => "array",
          "description" => "Edits to apply (edit)",
          "items" => %{
            "type" => "object",
            "required" => ["action", "start", "end", "content"],
            "properties" => %{
              "action" => %{"type" => "string", "enum" => ["replace", "insert", "delete"]},
              "start" => %{"type" => "integer"},
              "end" => %{"type" => "integer"},
              "content" => %{"type" => "string"}
            }
          }
        },
        "base_path" => %{"type" => "string", "description" => "Directory to search in (search)"},
        "pattern" => %{
          "type" => "string",
          "description" => "Glob (search) or text to find, its case ignored (grep)"
        },
        "include" => %{
          "type" => "string",
          "description" => "File filter glob, e.g. '*.rs' (grep)"
        },
        "depth" => %{"type" => "integer", "description" => "Max depth (tree, default 3)"}
      },
      "required" => ["action"]
    },
    "storage" => %{
      "description" =>
        "Persistent key-value storage. Keys are slash-separated paths, values are JSON, kept under data/storage/.",
      "properties" => %{
        "key" => %{"type" => "string", "description" => "Storage key, e.g. 'research/notion'"},
        "value" => %{"description" => "JSON value to store (write)"}
      },
      "required" => ["action"]
    },
    "http" => %{
      "description" =>
        "Outbound HTTP. read fetches a page as markdown, links lists a page's links, metadata its title and " <>
          "description, head its status and headers; get/options/post/put/patch/delete are the raw " <>
          "methods, whose answer gives the status, the headers as name and value pairs and the body " <>
          "as text (as base64, with body-encoding, when it is not text).",
      "properties" => %{
        "url" => %{"type" => "string", "description" => "URL to fetch"},
        "headers" => %{
          "type" => "object",
          "description" => "Custom HTTP headers, each a name and its text value"
        },
        "body" => %{"type" => "string", "description" => "Request body as text (post/put/patch)"},
        "max" => %{
          "type" => "integer",
          "description" => "Most links to return (links, default 500)"
        }
      },
      "required" => ["action", "url"]
    }
  }

  @ui_schema %{
    "name" => @ui_tool,
    "description" =>
      "Reach the person's console: link a thread, a page or a record for them to press, " <>
        "or copy text. From today's thread, a thread they asked to go to (ui.thread.show) " <>
        "is opened for them as your turn ends if they are still there and have touched " <>
        "nothing since; otherwise, and from any other thread always, its link stands below " <>
        "your reply. You cannot tell which, so say what is true of both.",
    "parameters" => %{
      "type" => "object",
      "required" => ["kind"],
      "properties" => %{
        "kind" => %{
          "type" => "string",
          "enum" => [
            "ui.navigate",
            "ui.thread.show",
            "ui.copy_clipboard",
            "ui.activity.focus",
            "ui.execution.focus",
            "ui.schedule.focus",
            "ui.entry.focus",
            "ui.tincture.focus",
            "ui.mcp_server.focus"
          ]
        }
      },
      "additionalProperties" => true
    }
  }

  @type tool :: %{String.t() => term()}

  @typedoc """
  Why an outside entry of the offered set (`server:tool`) is not handed:
  its server does not list it now (`:unlisted`), its server answered with
  no revision for its call to stand on (`:ungranted`), its name
  spells no one key (`:name`, `Aqua.Loop.Binding.outside_name/1`), what the
  turn runs on would not carry its name or definition whole (`:uncarried`,
  `t:Prima.Drivers.tools/0`, or a property no proxied call carries to
  its server, `Sanctum.Proxy.host_stamped/0`), or the list was
  full before it (`:past_the_line`).
  """
  @type unhanded :: :unlisted | :ungranted | :name | :uncarried | :past_the_line

  @doc """
  The tools a turn offers, from the member's offered set
  (`t:Aqua.Offered.t/0`): `tools/2`'s list.
  """
  @spec tool_definitions(map(), keyword()) :: [tool()]
  def tool_definitions(offered, opts \\ []) when is_map(offered),
    do: offered |> tools(opts) |> elem(0)

  @doc """
  The tools a turn offers, from the member's offered set
  (`t:Aqua.Offered.t/0`), as the chat grammar's `tools` list, and each
  outside entry not handed with why (`t:unhanded/0`). `opts`:
  `:external` (the outside servers' tools the turn may hand, as `%{name,
  description, input_schema}`, `name` the entry's key), `:accounts` (the
  apps a launch may name an account of, `t:Aqua.Hands.launch_accounts/0`,
  which the `connection` argument's description lists; absent or nil, as
  when they could not be read, the declared description stands), `:mark`
  (the turn's thread's mark, `Aqua.Reader.mark/2`), `:token` (the frames'
  stand-in of the turn's CYFR, `Aqua.Reader.token/1`), `:limits` (what the
  turn's program takes of a turn's tools beyond a line's own bounds, declared
  of its driver, `t:Prima.Drivers.tools/0`; absent or nil for none, as a
  model's harness's).

  An outside tool is handed under the one name its key spells
  (`Aqua.Loop.Binding.outside_name/1`), never one that holds the thread's
  mark or the frames' stand-in (`Aqua.Reader.token/1`), which delivery
  would rename after the name is bound (`Aqua.Reader.deliver/3`), only
  when what the turn runs on carries it whole: in key order, while the
  list's tools fit their line (`Opus.Brain.max_tools/0`) and what that
  program takes of a list, and none after the first that does not.
  """
  @spec tools(map(), keyword()) :: {[tool()], %{String.t() => unhanded()}}
  def tools(offered, opts \\ []) when is_map(offered) do
    hands =
      for {tool, actions} <- offered_actions(offered), Aqua.Hands.hand?(tool) do
        hand_tool(tool, actions)
      end

    catalog = with_accounts(catalog_tools(offered), Keyword.get(opts, :accounts))
    last = [@ui_schema]

    {outside, unhanded} =
      outside(
        Keyword.get(opts, :external, []),
        hands ++ catalog ++ last,
        Enum.reject([Keyword.get(opts, :mark), Keyword.get(opts, :token)], &is_nil/1),
        Keyword.get(opts, :limits) || %{}
      )

    {hands ++ catalog ++ outside ++ last, unhanded}
  end

  # The outside tools handed beside `own`, CYFR's, in key order, and why
  # each other is not. A tool joins a list of `own` and those before it as
  # its share of the list, itself and a comma (`Opus.Brain.tools_bytes/1`).
  defp outside(entries, own, marks, limits) do
    max = Opus.Brain.max_tools()
    bytes = min(max.bytes, limits[:max_bytes] || max.bytes)
    room = {bytes - Opus.Brain.tools_bytes(own), max.count - length(own)}

    {handed, unhanded, _room} =
      entries
      |> Enum.sort_by(& &1.name)
      |> Enum.reduce({[], %{}, room}, fn entry, {handed, unhanded, room} ->
        case outside_tool(entry, room, marks, limits) do
          {:ok, tool, room} -> {[tool | handed], unhanded, room}
          {:error, reason, room} -> {handed, Map.put(unhanded, entry.name, reason), room}
        end
      end)

    {Enum.reverse(handed), unhanded}
  end

  defp outside_tool(entry, room, marks, limits) do
    with {:ok, name} <- outside_name(entry.name, marks),
         tool = %{
           "name" => name,
           "description" => entry.description || "",
           "parameters" => entry.input_schema || %{"type" => "object"}
         },
         :ok <- carried_whole(tool, limits) do
      fit(tool, room)
    else
      {:error, reason} -> {:error, reason, room}
    end
  end

  # A name delivery would leave as it is: none that holds the thread's mark
  # or the frames' stand-in.
  defp outside_name(key, marks) do
    case Aqua.Loop.Binding.outside_name(key) do
      {:ok, name} ->
        if marks != [] and String.contains?(name, marks),
          do: {:error, :name},
          else: {:ok, name}

      :error ->
        {:error, :name}
    end
  end

  # Carried whole by what the turn runs on, its name, its description and its
  # parameters, an object, and naming no argument a proxied call leaves
  # behind, declared or required (`named_properties/1`): one the model gives
  # that its server never sees.
  defp carried_whole(%{"name" => name, "parameters" => parameters} = tool, limits) do
    refused = limits[:refuses]

    cond do
      not is_map(parameters) ->
        {:error, :uncarried}

      Enum.any?(Sanctum.Proxy.host_stamped(), &(&1 in named_properties(parameters))) ->
        {:error, :uncarried}

      refused != nil and Regex.match?(Regex.compile!(refused), name) ->
        {:error, :uncarried}

      past?(tool["description"], limits[:max_description]) ->
        {:error, :uncarried}

      true ->
        :ok
    end
  end

  # Counted as the programs that keep a description's start alone count it,
  # in UTF-16 code units.
  defp past?(_description, nil), do: false

  defp past?(description, most) do
    case :unicode.characters_to_binary(description, :utf8, :utf16) do
      units when is_binary(units) -> div(byte_size(units), 2) > most
      _not_utf8 -> true
    end
  end

  # The argument names a tool's parameters name at their top: those its
  # `properties` declare, when an object, and those its `required` lists,
  # when a list, since a schema may require one it does not declare, there
  # or through what composes the top: each schema of `allOf`, `anyOf` and
  # `oneOf`, `then` and `else`, and a `$ref` into the same document (`#`
  # and a JSON pointer), each schema read once. A call carries each of these
  # as an argument of that name.
  defp named_properties(parameters) do
    {names, _seen} = named(parameters, parameters, MapSet.new())
    Enum.uniq(names)
  end

  @composing ~w(allOf anyOf oneOf)

  defp named(schema, root, seen) when is_map(schema) do
    if MapSet.member?(seen, schema) do
      {[], seen}
    else
      seen = MapSet.put(seen, schema)
      own = declared(schema) ++ required(schema)

      Enum.reduce(composed(schema, root), {own, seen}, fn part, {names, seen} ->
        {more, seen} = named(part, root, seen)
        {names ++ more, seen}
      end)
    end
  end

  defp named(_schema, _root, seen), do: {[], seen}

  defp declared(%{"properties" => %{} = properties}), do: Map.keys(properties)
  defp declared(_schema), do: []

  defp required(%{"required" => required}) when is_list(required),
    do: Enum.filter(required, &is_binary/1)

  defp required(_schema), do: []

  defp composed(schema, root) do
    listed =
      for key <- @composing,
          %{^key => parts} when is_list(parts) <- [schema],
          part <- parts,
          do: part

    branches = for key <- ~w(then else), %{^key => part} <- [schema], do: part

    referenced =
      case schema do
        %{"$ref" => "#" <> pointer} -> [pointed(root, pointer)]
        _ -> []
      end

    listed ++ branches ++ referenced
  end

  # The schema a same-document JSON pointer names (`#` the whole), nil
  # for one naming nothing.
  defp pointed(root, ""), do: root

  defp pointed(root, "/" <> pointer) do
    pointer
    |> String.split("/")
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> Enum.reduce_while(root, fn
      segment, %{} = node -> {:cont, Map.get(node, segment)}
      segment, node when is_list(node) -> {:cont, list_at(node, segment)}
      _segment, _leaf -> {:halt, nil}
    end)
  end

  defp pointed(_root, _pointer), do: nil

  defp list_at(list, segment) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 -> Enum.at(list, index)
      _ -> nil
    end
  end

  # A line once full stays full: no later tool is handed past the first
  # that did not fit.
  defp fit(_tool, :full), do: {:error, :past_the_line, :full}

  defp fit(tool, {bytes, count}) do
    share = Opus.Brain.tools_bytes([tool]) - 1

    if share <= bytes and count > 0,
      do: {:ok, tool, {bytes - share, count - 1}},
      else: {:error, :past_the_line, :full}
  end

  # The account a launch names, described by the apps the person's
  # answers let Aqua use named entries for: the names alone.
  defp with_accounts(tools, nil), do: tools

  defp with_accounts(tools, %{apps: apps}) do
    Enum.map(tools, fn
      %{"name" => "execution", "parameters" => %{"properties" => %{"connection" => _}}} = tool ->
        put_in(
          tool,
          ["parameters", "properties", "connection", "description"],
          connection_description(apps)
        )

      tool ->
        tool
    end)
  end

  # At most `@accounts_listed` apps, by reference. A list cut short says
  # how many more stand.
  defp connection_description(apps) do
    {shown, past} = Enum.split(apps, @accounts_listed)

    listed =
      Enum.map(shown, fn {ref, names} -> "#{ref} (#{Enum.map_join(names, ", ", &inspect/1)})" end)

    rest = if past == [], do: [], else: ["and #{length(past)} more"]

    head =
      "The name of one of the person's own vault entries the launched reagent's calls use; " <>
        "omit `connection` for the one its person's answer allows, or to be asked."

    case listed ++ rest do
      [] ->
        head <> " No reagent has an entry the person allowed for you."

      apps ->
        head <>
          " Entries the person allowed for you, by reagent: " <> Enum.join(apps, "; ") <> "."
    end
  end

  @doc """
  The catalog tools `offered` offers and nothing else: each tool with an
  offered action, narrowed to those actions (`Prima.Operation.restrict/2`),
  its parameters naming their arguments alone.
  """
  @spec catalog_tools(map()) :: [tool()]
  def catalog_tools(offered) when is_map(offered) do
    for {tool, actions} <- offered_actions(offered),
        not Aqua.Hands.hand?(tool),
        definition = catalog_tool(tool, actions),
        definition != nil,
        do: definition
  end

  @doc """
  `messages` with `text` as the person's last word: a text block on the
  final user message, or a user message of its own after any other.
  """
  @spec instruct([map()], String.t()) :: [map()]
  def instruct(messages, text) when is_list(messages) and is_binary(text) do
    block = %{"type" => "text", "text" => text}

    case List.last(messages) do
      %{"role" => "user", "content" => content} = last ->
        List.replace_at(messages, -1, %{last | "content" => List.wrap(content) ++ [block]})

      _ ->
        messages ++ [%{"role" => "user", "content" => [block]}]
    end
  end

  @doc """
  Whether a turn's request offers the provider's own search: the member
  is offered `native_search`, which the soul's list names
  (`Aqua.Offered`), and the model has the tool. What the request's
  `provider_tools` follow (`build/1`).
  """
  @spec offers_search?(map(), map() | nil) :: boolean()
  def offers_search?(offered, capabilities) when is_map(offered),
    do:
      Aqua.Offered.offered?(offered, "native_search") and
        "web_search" in (Map.get(capabilities || %{}, :provider_tools) || [])

  @doc """
  The request: `model`, `system`, `messages`, `tools`, `provider_tools`
  and `max_tokens`, and `options` when given. `opts`: `:model`,
  `:system`, `:tools`, `:messages`, `:capabilities` (for the output
  ceiling, the provider tools and the options the brain declares),
  `:offers_search?` (`offers_search?/3`), `:max_tokens` and `:options`
  (the brain options a crew request set). An option the brain
  does not declare, or a value not of its kind, is refused
  (`Prima.Model.check_chat_request/2`), never sent or dropped: the
  request raises, and the turn fails on it.
  """
  @spec build(keyword()) :: map()
  def build(opts) do
    opts =
      Keyword.validate!(opts, [
        :model,
        :system,
        :messages,
        :tools,
        :capabilities,
        :offers_search?,
        :max_tokens,
        :options
      ])

    caps = Keyword.get(opts, :capabilities, %{})
    max_tokens = max_tokens(caps, Keyword.get(opts, :max_tokens))

    provider_tools = if Keyword.get(opts, :offers_search?, false), do: ["web_search"], else: []

    request =
      %{
        "model" => Keyword.fetch!(opts, :model),
        "system" => Keyword.get(opts, :system, ""),
        "messages" => Keyword.fetch!(opts, :messages),
        "tools" => Keyword.get(opts, :tools, []),
        "provider_tools" => provider_tools,
        "max_tokens" => max_tokens
      }
      |> put_options(Keyword.get(opts, :options))

    case Prima.Model.check_chat_request(request, Map.get(caps, :options) || []) do
      :ok ->
        request

      {:error, {:invalid, member}} ->
        raise ArgumentError, "the brain does not take #{member} as it is set"
    end
  end

  defp put_options(request, options) when is_map(options) and map_size(options) > 0,
    do: Map.put(request, "options", options)

  defp put_options(request, _none), do: request

  @doc """
  The output ceiling a request asks for under `caps`: the caller's, else
  the brain's default, else the grammar's, never past the model's
  own ceiling.
  """
  @spec max_tokens(map(), pos_integer() | nil) :: pos_integer()
  def max_tokens(caps, requested \\ nil) do
    [requested, Map.get(caps, :default_max_tokens), @default_max_tokens]
    |> Enum.find(&(is_integer(&1) and &1 > 0))
    |> min(Map.get(caps, :max_output_tokens) || @default_max_tokens)
  end

  @doc """
  The projection shaped for the chat grammar, each row as `reading` reads it
  (`t:Aqua.Reader.reading/0`). Every row the request carries that holds a
  file the person deleted (the reading's `removed`) is named in one block
  beside the initiating message's own. `opts`: `:beside` (the sentence
  naming the chat the question was asked beside, `beside_block/1`, on the
  initiating message before its attachments), `:attachments` (typed
  blocks for the initiating message), `:task_message_id` (which message those blocks
  belong to; without it they land on the first user message, which is
  only the right one in a transcript of one), `:files` (typed blocks by
  row id, for the later posts written into the turn: each set on its own
  post's message, after its text, and nowhere when that post is not
  carried).
  """
  @spec messages([Aqua.Tape.row()], Reader.reading(), keyword()) :: [map()]
  def messages(rows, reading, opts \\ []) when is_list(rows) and is_map(reading) do
    items = apply_compaction(rows)

    blocks =
      beside(Keyword.get(opts, :beside)) ++
        List.wrap(Keyword.get(opts, :attachments)) ++ removed_note(items, reading.removed)

    files = Keyword.get(opts, :files, %{})

    items
    |> Enum.reduce([], fn row, acc -> row |> shape(acc, reading) |> with_files(row, files) end)
    |> Enum.reverse()
    |> Enum.map(&finish_message/1)
    |> answer_dangling_calls()
    |> merge_same_role()
    |> Enum.map(&joined_text/1)
    |> attach_blocks(blocks, Keyword.get(opts, :task_message_id))
  end

  defp beside(text) when is_binary(text), do: [beside_block(text)]
  defp beside(nil), do: []

  @doc """
  The rows a request made of `rows` carries to the model: those the
  latest compaction keeps, and the older ones it pins. What a round reads
  of storage for its request it reads for these alone.
  """
  @spec carried([Aqua.Tape.row()]) :: [Aqua.Tape.row()]
  def carried(rows) when is_list(rows) do
    for item <- apply_compaction(rows), row = carried_row(item), do: row
  end

  defp carried_row({:pinned, row}), do: row
  defp carried_row({:shaped, _summary}), do: nil
  defp carried_row(row), do: row

  # ---------------------------------------------------------------------------
  # Tools
  # ---------------------------------------------------------------------------

  # `tool => [actions]` for every offered key that is an operation's one
  # name (`Prima.OperationName.parse/1`): an outside server's key, which
  # holds a colon, is none.
  defp offered_actions(offered) do
    offered
    |> Enum.filter(fn {_key, state} -> state == "offered" end)
    |> Enum.reduce(%{}, fn {key, _state}, acc ->
      case Prima.OperationName.parse(key) do
        {:ok, {tool, action}} when tool != "native_search" ->
          Map.update(acc, tool, [action], &Enum.uniq([action | &1]))

        _ ->
          acc
      end
    end)
    |> Map.new(fn {tool, actions} -> {tool, Enum.sort(actions)} end)
  end

  defp hand_tool(tool, actions) do
    schema = Map.fetch!(@hand_schemas, tool)

    %{
      "name" => tool,
      "description" => schema["description"],
      "parameters" => %{
        "type" => "object",
        "required" => schema["required"],
        "properties" =>
          Map.put(schema["properties"], "action", %{"type" => "string", "enum" => actions})
      }
    }
  end

  # A member's listing is answered by Aqua from the tools the member is
  # handed (`Aqua.Loop`), never by the catalog's handler, so it is handed
  # as Aqua answers it, as a hand is: its action and no argument.
  defp catalog_tool("tools", actions) do
    %{
      "name" => "tools",
      "description" =>
        "List the tools you are offered, each with its description and arguments. " <>
          "It takes no argument.",
      "parameters" => %{
        "type" => "object",
        "required" => ["action"],
        "properties" => %{"action" => %{"type" => "string", "enum" => actions}}
      }
    }
  end

  # A catalogued tool narrowed to the actions offered of it
  # (`Prima.Operation.restrict/2`): only their arguments, as the model's
  # `parameters`.
  defp catalog_tool(tool, actions) do
    with {:ok, declared} <- Sanctum.Catalog.get_tool(tool),
         %{} = kept <- Prima.Operation.restrict(declared, actions) do
      %{"name" => tool, "description" => kept.description, "parameters" => kept.input_schema}
    else
      _unknown_or_none_kept -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Messages
  # ---------------------------------------------------------------------------

  # The latest compaction stands in for the rows before its boundary,
  # but for the requests there still waiting on a reply, which stay
  # pinned after it; every compaction row is dropped from the model's
  # reading.
  defp apply_compaction(rows) do
    case rows |> Enum.filter(&(&1.kind == "compaction")) |> List.last() do
      nil ->
        Enum.reject(rows, &(&1.kind == "compaction"))

      %{} = compaction ->
        %{"first_kept_seq" => first} = Tape.payload(compaction)

        pinned =
          for row <- rows, row.seq < first, Aqua.Loop.Planner.pinned?(row), do: {:pinned, row}

        kept = Enum.filter(rows, &(&1.kind != "compaction" and &1.seq >= first))

        summary = %{
          role: "user",
          blocks: [
            %{
              "type" => "text",
              "text" => Reader.summary(compaction.content)
            }
          ],
          step: nil
        }

        [{:shaped, summary} | pinned ++ kept]
    end
  end

  # The files the person deleted of every row the request carries, named in
  # one block, whatever the row is and however it is shown.
  defp removed_note(items, removed) do
    case for(item <- items, row = carried_row(item), ref <- Map.get(removed, row.id, []), do: ref) do
      [] ->
        []

      refs ->
        [%{"type" => "text", "text" => Reader.removed_note(refs)}]
    end
  end

  defp shape({:shaped, message}, acc, _reading), do: [message | acc]
  defp shape({:pinned, row}, acc, _reading), do: said(Reader.waiting(row), row, acc)

  defp shape(%{kind: "tool_call"} = row, acc, _reading) do
    payload = Tape.payload(row)
    step = payload["step_id"]

    block =
      %{
        "type" => "tool_call",
        "id" => payload["tool_call_id"],
        "name" => payload["name"],
        "arguments" => payload["arguments"] || %{},
        "provider_data" => payload["provider_data"]
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    case acc do
      [%{role: "assistant", step: ^step} = current | rest] when not is_nil(step) ->
        [%{current | blocks: current.blocks ++ [block]} | rest]

      _ ->
        [%{role: "assistant", blocks: [block], step: step} | acc]
    end
  end

  # A call's result, in the frame its row keeps (`Aqua.Reader.result/2`).
  defp shape(%{kind: "tool_result"} = row, acc, reading) do
    payload = Tape.payload(row)

    block = %{
      "type" => "tool_result",
      "tool_call_id" => payload["tool_call_id"],
      "name" => payload["name"],
      "content" => Reader.result(row, Map.get(reading, :frames)),
      "is_error" => payload["is_error"] == true
    }

    case acc do
      [%{role: "tool"} = current | rest] ->
        [%{current | blocks: current.blocks ++ [block]} | rest]

      _ ->
        [%{role: "tool", blocks: [block], step: nil} | acc]
    end
  end

  defp shape(row, acc, reading) do
    case Reader.read(row, reading) do
      {:own, text} -> spoken(text, row, acc)
      {:said, text} -> said(text, row, acc)
      :none -> acc
    end
  end

  # A later post's files on the message its row was shaped as, before any
  # merge joins that message to its neighbour's.
  defp with_files([%{role: "user", message_id: id} = said | rest], %{id: id}, files)
       when is_map_key(files, id),
       do: [%{said | blocks: said.blocks ++ Map.fetch!(files, id)} | rest]

  defp with_files(acc, _row, _files), do: acc

  defp spoken(text, row, acc) do
    step = step_of(row)
    block = %{"type" => "text", "text" => text}

    case acc do
      [%{role: "assistant", step: ^step} = current | rest] when not is_nil(step) ->
        [%{current | blocks: current.blocks ++ [block]} | rest]

      _ ->
        [%{role: "assistant", blocks: [block], step: step} | acc]
    end
  end

  defp said(text, row, acc) do
    [
      %{
        role: "user",
        blocks: [%{"type" => "text", "text" => text}],
        step: nil,
        message_id: row.id
      }
      | acc
    ]
  end

  defp finish_message(%{role: role, blocks: blocks} = message) do
    %{"role" => role, "content" => blocks}
    |> Map.put(:message_id, Map.get(message, :message_id))
  end

  # A call whose result never landed gets a synthetic one right after it,
  # so the provider sees every call answered and the model knows what
  # happened. A call's results are those up to the next assistant message,
  # its own group (the projection reads them right after it, every post
  # and restart's mark after them): a wire id a later round reuses answers
  # that round's call alone.
  defp answer_dangling_calls([%{"role" => "assistant", "content" => blocks} = message | rest]) do
    answered =
      for %{"role" => "tool", "content" => results} <-
            Enum.take_while(rest, &(&1["role"] != "assistant")),
          result <- results,
          do: result["tool_call_id"]

    case calls(blocks) -- answered do
      [] ->
        [message | answer_dangling_calls(rest)]

      missing ->
        synthetic =
          Enum.map(missing, fn id ->
            name = Enum.find_value(blocks, fn b -> b["id"] == id && b["name"] end)

            %{
              "type" => "tool_result",
              "tool_call_id" => id,
              "name" => name,
              "content" => "The call's outcome is unknown; the tool may have partially executed.",
              "is_error" => true
            }
          end)

        [message, %{"role" => "tool", "content" => synthetic, message_id: nil}] ++
          answer_dangling_calls(rest)
    end
  end

  defp answer_dangling_calls([message | rest]), do: [message | answer_dangling_calls(rest)]
  defp answer_dangling_calls([]), do: []

  defp calls(blocks), do: for(%{"type" => "tool_call"} = b <- blocks, do: b["id"])

  # An assistant message's texts as one block before its calls, in their
  # order: the one string the providers that join an assistant's texts
  # make of them, so what a model reads of them is what
  # `Aqua.Reader.deliver/3` read.
  defp joined_text(%{"role" => "assistant", "content" => blocks} = message) do
    case Enum.split_with(blocks, &match?(%{"type" => "text"}, &1)) do
      {[_one], _calls} ->
        message

      {[], _calls} ->
        message

      {texts, calls} ->
        text = %{"type" => "text", "text" => Enum.map_join(texts, & &1["text"])}
        %{message | "content" => [text | calls]}
    end
  end

  defp joined_text(message), do: message

  defp merge_same_role(messages) do
    Enum.reduce(messages, [], fn
      %{"role" => role, "content" => blocks}, [%{"role" => role} = prev | rest]
      when role != "tool" ->
        [%{prev | "content" => prev["content"] ++ blocks} | rest]

      m, acc ->
        [m | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  The sentence a turn is told of the chat its question was asked beside
  (`Aqua.Loop.Turn`'s `beside`), as a block of its own apart from what the
  person wrote: on the turn's opening message in an API request
  (`messages/3`), every round while that message is carried, and after
  the text of the opening post a program is written
  (`Aqua.Harness.Program`).
  """
  @spec beside_block(String.t()) :: map()
  def beside_block(text) when is_binary(text), do: %{"type" => "text", "text" => text}

  defp attach_blocks(messages, [], _task_message_id), do: strip_ids(messages)

  defp attach_blocks(messages, blocks, task_message_id) when is_list(blocks) do
    # Onto the message that carried them. Falling back to the first user
    # message is only right for a transcript of one: with history behind it,
    # an image sent now would be handed to the oldest thing anyone said.
    target =
      if task_message_id && Enum.any?(messages, &(&1[:message_id] == task_message_id)),
        do: &(&1[:message_id] == task_message_id),
        else: &(&1["role"] == "user")

    messages
    |> Enum.map_reduce(false, fn
      m, false ->
        if target.(m), do: {%{m | "content" => m["content"] ++ blocks}, true}, else: {m, false}

      m, true ->
        {m, true}
    end)
    |> elem(0)
    |> strip_ids()
  end

  defp strip_ids(messages), do: Enum.map(messages, &Map.delete(&1, :message_id))

  defp step_of(row) do
    case Tape.payload(row) do
      %{"step_id" => step} when is_binary(step) -> step
      _ -> nil
    end
  end
end
