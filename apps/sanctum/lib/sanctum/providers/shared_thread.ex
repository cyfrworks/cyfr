# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.SharedThread do
  @moduledoc """
  The `shared_thread` tool: threads people talk in, which no athanor
  holds — see the people on this CYFR, make one or a pair, read and list them, rename one, archive
  one for yourself and bring it back, leave one, see, add, remove and
  withdraw its people, switch your Aqua's telling of its changes, and
  post, read and attach to what is said there. The rules are
  `Sanctum.SharedThreads`'; this module reads the call and answers.

  Every action is a person's: a shared thread is no athanor's, and an
  API key belongs to one athanor and is nobody's identity, so a key is
  refused. A pair is made by a person with a person, so `pair` is
  interactive on its annotation: no standing credential makes one. To
  anyone not seated in it a thread answers as a missing one does.

  Who is on this CYFR (`people_here`) answers names, only those holding
  the text in `name` when it is given, and how many more the door admits
  past the list, and nothing else: no id, address or handle. By the context that asks: a person signed in, in their session
  (`auth_method: :session`, on the external plane, no frame), reads it;
  a paired device (`:device`), an API key (`:api_key`), a schedule
  (`:scheduled`), a webhook (`:webhook`), a page's frame (`:tincture`, or
  any context carrying a frame or its credential), the server's own
  context (`:system`), a guest's plane, an in-chain caller and a
  signed-out caller (no method) are each refused.
  """

  alias Prima.{Arg, Operation}
  alias Sanctum.Context
  alias Sanctum.SharedThreads

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    Operation.tool(
      [
        op("create", "Create shared thread", [title(true)], :write,
          answers: [
            thread_answer(kind: ["shared"], status: ["active"], titled: true, with: :none)
          ]
        ),
        op(
          "pair",
          "Pair shared thread",
          [
            Arg.new("user", :string,
              required: true,
              description: "pair: the other person's user id — anyone on this CYFR"
            )
          ],
          :write,
          consent: :interactive,
          answers: [thread_answer(kind: ["pair"], with: :required)]
        ),
        op("get", "Get shared thread", [thread()], :read, answers: [named_answer()]),
        op("list", "List shared thread", [], :read,
          answers: [
            Arg.new(
              "threads",
              {:record,
               [
                 Arg.new("threads", {:array, Arg.new(nil, {:record, named_fields()})},
                   required: true,
                   description: "Latest activity first, closed and archived ones among them"
                 ),
                 Arg.new("count", :integer, required: true)
               ]},
              description: "Your shared threads"
            )
          ]
        ),
        op("rename", "Rename shared thread", [thread(), title(true)], :write,
          answers: [thread_answer(kind: ["shared"], titled: true, with: :none)]
        ),
        op("archive", "Archive shared thread", [thread()], :write, answers: [thread_answer()]),
        op("unarchive", "Bring back shared thread", [thread()], :write,
          answers: [thread_answer()]
        ),
        op(
          "leave",
          "Leave shared thread",
          [
            thread(),
            Arg.new("last", :boolean,
              required: true,
              description:
                "leave: true when you are the last person in it, as people shows, so leaving closes it for everyone; false when others remain. The leave is refused when that moved"
            )
          ],
          :write,
          reduces_authority: true,
          answers: [
            Arg.new(
              "left",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 state("left"),
                 Arg.new("ended", :boolean,
                   required: true,
                   description: "True when it closed for everyone"
                 ),
                 Arg.new("visits_revoked", :integer,
                   required: true,
                   min: 0,
                   description: "How many of your open windows of it closed"
                 )
               ]},
              description: "Your seat, gone"
            )
          ]
        ),
        op("people", "People of shared thread", [thread()], :read,
          answers: [
            Arg.new(
              "seats",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 Arg.new("people", {:array, Arg.new(nil, {:record, seat_fields()})},
                   required: true,
                   description: "Oldest first"
                 ),
                 Arg.new("count", :integer, required: true)
               ]},
              description: "Who sits in the thread and who is invited to it"
            )
          ]
        ),
        op(
          "people_here",
          "People on this CYFR",
          [
            Arg.new("name", :string,
              max: 200,
              description:
                "people_here: only the people whose name holds this text, letters in either case"
            )
          ],
          :read,
          answers: [
            Arg.new(
              "names",
              {:record,
               [
                 Arg.new("people", {:array, Arg.new(nil, :string)},
                   required: true,
                   description: "Names alone, in order"
                 ),
                 Arg.new("more", :integer,
                   required: true,
                   description: "How many more the door admits past these"
                 )
               ]},
              description: "Who is on this CYFR, by name"
            )
          ]
        ),
        op(
          "tell_aqua",
          "Tell my Aqua when a card or the canvas changes",
          [
            thread(),
            Arg.new("on", :boolean,
              required: true,
              description:
                "tell_aqua: true to tell your Aqua when anyone, you among them, changes this thread's state; false to stop"
            )
          ],
          :write,
          answers: [
            Arg.new("switch", {:record, [Arg.new("tell_aqua", :boolean, required: true)]},
              description: "Your Aqua's telling, as it now stands"
            )
          ]
        ),
        op(
          "add",
          "Add to shared thread",
          [
            thread(),
            Arg.new("user_id", :string,
              description: "The person's user id, when already on this CYFR (add)"
            ),
            Arg.new("identifier", :string,
              description: "The identifier (per_…) of a person here, in place of a user id (add)"
            ),
            Arg.new("handle", :string,
              description:
                "The person's handle at the registry (@name or name), in place of a user id or identifier: someone not on this CYFR is invited to this chat by a link to send them (add)"
            )
          ],
          :write,
          answers: [
            Arg.new(
              "added",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 Arg.new(
                   "person",
                   {:record,
                    [
                      Arg.new("user_id", :string),
                      Arg.new("identifier", :string),
                      Arg.new("handle", :string, description: "Without its @")
                    ]},
                   required: true,
                   min: 1,
                   max: 1,
                   example: %{user_id: "x"},
                   description: "The person as named: one of user_id, identifier or handle"
                 ),
                 Arg.new("state", :string,
                   required: true,
                   enum: ["added", "invited"],
                   description:
                     "added: a person here is seated; invited: someone not here gets this chat's invitation, issued"
                 ),
                 Arg.new("issued", {:record, Sanctum.Providers.Invitation.issued_fields()},
                   description:
                     "Present when invited: the invitation for their @name to this chat, with its link to send"
                 )
               ]},
              description: "The person seated, or invited by a link to send them"
            )
          ]
        ),
        op(
          "remove",
          "Remove from shared thread",
          [
            thread(),
            Arg.new("user_id", :string,
              required: true,
              description:
                "remove: the user id of the person to take out, someone else seated in it; an invitation goes by withdraw, and you go by leave"
            )
          ],
          :destructive,
          reduces_authority: true,
          destroys: "user_id",
          words: %{
            title: "Remove the seat of",
            sentence:
              "They no longer read this thread or post in it, and the windows of it they have open close; what they said stays.",
            labels: %{"user_id" => "Person id", "person" => "Removed"}
          },
          answers: [
            Arg.new(
              "removed",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 Arg.new("user_id", :string, required: true),
                 Arg.new("person", :string,
                   required: true,
                   description: "The name every page gives them"
                 ),
                 state("removed")
               ]},
              description: "The seat taken away"
            )
          ]
        ),
        op(
          "withdraw",
          "Withdraw invitation from shared thread",
          [
            thread(),
            Arg.new("identifier", :string,
              required: true,
              description: "withdraw: the identifier (per_…) whose invitation goes"
            )
          ],
          :write,
          reduces_authority: true,
          answers: [
            Arg.new(
              "withdrawn",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 Arg.new("identifier", :string, required: true, description: "As it was given"),
                 state("withdrawn")
               ]},
              description: "The invitation gone"
            )
          ]
        ),
        op(
          "post",
          "Post to shared thread",
          [thread(), Arg.new("content", :string, required: true, description: "post: the words")],
          :write,
          answers: [message_answer(said: true, files: false)]
        ),
        op(
          "messages",
          "Messages of shared thread",
          [
            thread(),
            Arg.new("after_seq", :integer,
              min: 0,
              description: "messages: only those after this seq (default 0)"
            ),
            Arg.new("limit", :integer,
              min: 1,
              max: Arca.SharedMessages.max_page(),
              description: "messages: page size (default and ceiling 500)"
            )
          ],
          :read,
          answers: [
            Arg.new(
              "lines",
              {:record,
               [
                 Arg.new("thread", :string, required: true),
                 Arg.new("messages", {:array, Arg.new(nil, {:record, message_fields()})},
                   required: true,
                   description: "Ascending by seq"
                 ),
                 Arg.new("count", :integer, required: true)
               ]},
              description: "What was said, after a seq"
            )
          ]
        ),
        op(
          "attach",
          "Attach to shared thread",
          [
            thread(),
            Arg.new("content", :string, description: "attach: words to go with the files"),
            Arg.new(
              "files",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("filename", :string, required: true),
                    Arg.new("media_type", :string, required: true),
                    Arg.new("data", :string, required: true, bulk: true)
                  ]}
               )},
              required: true,
              description:
                "attach: the files as {filename, media_type, data} with base64 data, posted as one message"
            )
          ],
          :write,
          answers: [message_answer()]
        )
      ],
      description:
        "Threads people talk in, which no athanor holds. Every person in one is equal: any of them may rename it, add someone by user id, identifier or handle, remove someone else by user id, or leave it, saying whether they are its last person (leaving then closes it). Archive takes a thread or a pair out of your own list alone: it goes on for the others, no one is told, and unarchive brings it back. A pair is a thread of two, made with anyone on this CYFR; it never gains or loses anyone, and has no leave.",
      title: "Shared threads"
    )
  end

  defp op(action, title, args, kind, opts),
    do:
      Operation.new(
        "shared_thread",
        action,
        title,
        args,
        [kind: kind, planes: [:external]] ++ opts
      )

  defp thread,
    do:
      Arg.new("thread", :string,
        required: true,
        description: "The shared thread's id (sth_…)"
      )

  defp title(required),
    do:
      Arg.new("title", :string,
        required: required,
        description: "The thread's title (create, rename)"
      )

  # What shared_thread's actions answer, as `Sanctum.SharedThreads` builds
  # it: a thread as its reader sees it (`view/3` there), with its `name`
  # where a read gives one; a seat or invitation; a line said. Times are
  # ISO 8601. No word of an entry names an action: a view of the tool
  # shows these to a caller shown only some of its actions.
  # Each write narrows what its handler guarantees: a thread made or
  # renamed is a titled shared one with no other person; a pair names its
  # other person.
  defp thread_answer(opts \\ []),
    do: Arg.new("thread", {:record, thread_fields(opts)}, description: "The thread as it stands")

  defp named_answer,
    do:
      Arg.new("named", {:record, named_fields()},
        description: "The thread as it stands, with the name it shows"
      )

  # A line posted carries words and no files; one with files may carry
  # either.
  defp message_answer(opts \\ []),
    do:
      Arg.new("message", {:record, message_fields(opts)}, description: "The line as it was said")

  defp state(value), do: Arg.new("state", :string, required: true, enum: [value])

  defp thread_fields(opts \\ []) do
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    title =
      if opts[:titled],
        do: text.("title", []),
        else: text.("title", nullable: true, description: "Null for a thread of two")

    [
      text.("id", []),
      text.("kind", enum: Keyword.get(opts, :kind, ["shared", "pair"])),
      title,
      text.("status",
        enum: Keyword.get(opts, :status, ["active", "archived"]),
        description: "archived when it closed for everyone"
      ),
      text.("created_by", description: "The user id of the person who made it"),
      text.("created_at", description: "ISO 8601"),
      text.("archived_at", nullable: true, description: "ISO 8601; null while it is open"),
      Arg.new("archived_by_you", :boolean,
        required: true,
        description: "Whether you put it away for yourself alone"
      ),
      text.("last_message_at", nullable: true, description: "ISO 8601; null before any line")
    ] ++ with_field(Keyword.get(opts, :with, :optional))
  end

  defp with_field(:none), do: []

  defp with_field(presence),
    do: [
      Arg.new(
        "with",
        {:record,
         [Arg.new("user_id", :string, required: true), Arg.new("name", :string, required: true)]},
        required: presence == :required,
        description: "The other person, present for a thread of two alone"
      )
    ]

  defp named_fields,
    do:
      thread_fields() ++
        [
          Arg.new("name", :string,
            required: true,
            description: "What it is called to you: its title, or the other person's name"
          )
        ]

  # A seat (status active) or an invitation (status invited): a seat
  # names its person, an invitation its identifier; the reader's own seat
  # alone carries tell_aqua.
  defp seat_fields do
    [
      Arg.new("user_id", :string, description: "A seat's person"),
      Arg.new("name", :string,
        description: "A seat's person's name, or the name an invitation was made by, when known"
      ),
      Arg.new("handle", :string,
        nullable: true,
        description: "A seat's person's handle, null when none is read"
      ),
      Arg.new("identifier", :string, description: "An invitation's identifier (per_…)"),
      # Its values are `Arca.Schemas.SharedThreadMember.statuses/0`, which
      # Arca's boundary does not export: a plain string, not a copy.
      Arg.new("status", :string, required: true, description: "active or invited"),
      Arg.new("since", :string, required: true, description: "ISO 8601"),
      Arg.new("tell_aqua", :boolean, description: "On your own seat alone")
    ]
  end

  defp message_fields(opts \\ []) do
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    content =
      if opts[:said],
        do: text.("content", min: 1),
        else: text.("content", description: "Empty when files went alone")

    [
      text.("id", []),
      Arg.new("seq", :integer, required: true, min: 1),
      text.("author", description: "The user id of who said it"),
      content,
      Arg.new(
        "attachments",
        {:array,
         Arg.new(
           nil,
           {:record,
            [
              text.("filename", []),
              text.("stored_name", []),
              text.("media_type", []),
              Arg.new("size", :integer, required: true)
            ]}
         )},
        required: true,
        max: if(opts[:files] == false, do: 0)
      ),
      Arg.new("shared_agent", :boolean,
        required: true,
        description: "True for a line an Aqua said aloud"
      ),
      text.("inserted_at", description: "ISO 8601")
    ]
  end

  def handle(%Context{auth_method: :api_key}, %{"action" => action}) when is_binary(action) do
    {:error,
     {:invalid_argument,
      "shared_thread.#{action} is a person's act — sign in; an API key cannot do it"}}
  end

  # The switch is the person's own act: a frame's context, which a
  # page's call carries, and an in-chain caller are refused.
  def handle(%Context{frame: frame, frame_credential: credential, plane: plane}, %{
        "action" => "tell_aqua"
      })
      when not is_nil(frame) or not is_nil(credential) or plane != :external,
      do: {:error, {:invalid_argument, "shared_thread.tell_aqua is a person's own act"}}

  # Who is on this CYFR is a signed-in person's own read, in their
  # session, and no one else's (the moduledoc says what each context
  # gets): a paired device, a key, a schedule, a webhook, a page's frame,
  # the server's own context, a guest and a signed-out caller are refused.
  def handle(
        %Context{auth_method: method, frame: frame, frame_credential: credential, plane: plane},
        %{"action" => "people_here"}
      )
      when method != :session or not is_nil(frame) or not is_nil(credential) or
             plane != :external,
      do:
        {:error,
         {:invalid_argument, "shared_thread.people_here is a signed-in person's own read"}}

  def handle(%Context{user_id: user_id} = ctx, args) when is_binary(user_id),
    do: act(ctx, args)

  def handle(_ctx, %{"action" => _action}),
    do: {:error, {:invalid_argument, "A shared thread is a person's: sign in"}}

  def handle(_ctx, _args), do: {:error, :action_missing}

  defp act(ctx, %{"action" => "create", "title" => title}),
    do: SharedThreads.create(ctx.instance, ctx.user_id, title)

  defp act(ctx, %{"action" => "pair", "user" => other}) when is_binary(other),
    do: SharedThreads.pair(ctx.instance, ctx.user_id, other)

  defp act(ctx, %{"action" => "get", "thread" => id}),
    do: SharedThreads.get(ctx.instance, ctx.user_id, id)

  defp act(ctx, %{"action" => "list"}) do
    with {:ok, threads} <- SharedThreads.list(ctx.instance, ctx.user_id),
         do: {:ok, %{threads: threads, count: length(threads)}}
  end

  defp act(ctx, %{"action" => "rename", "thread" => id, "title" => title}),
    do: SharedThreads.rename(ctx.instance, ctx.user_id, id, title)

  defp act(ctx, %{"action" => "archive", "thread" => id}),
    do: SharedThreads.archive(ctx.instance, ctx.user_id, id)

  defp act(ctx, %{"action" => "unarchive", "thread" => id}),
    do: SharedThreads.unarchive(ctx.instance, ctx.user_id, id)

  defp act(ctx, %{"action" => "leave", "thread" => id, "last" => last}) when is_boolean(last) do
    with {:ok, %{ended: ended, visits_revoked: revoked}} <-
           SharedThreads.leave(ctx.instance, ctx.user_id, id, last),
         do: {:ok, %{thread: id, state: "left", ended: ended, visits_revoked: revoked}}
  end

  defp act(ctx, %{"action" => "tell_aqua", "thread" => id, "on" => on}),
    do: SharedThreads.tell_aqua(ctx.instance, ctx.user_id, id, on)

  defp act(ctx, %{"action" => "people", "thread" => id}) do
    with {:ok, people} <- SharedThreads.people(ctx.instance, ctx.user_id, id),
         do: {:ok, %{thread: id, people: people, count: length(people)}}
  end

  # Names alone: the ids stay with the page that holds them.
  defp act(ctx, %{"action" => "people_here"} = args) do
    with {:ok, %{people: people, more: more}} <-
           SharedThreads.people_here(ctx.instance, ctx.user_id, args["name"]),
         do: {:ok, %{people: Enum.map(people, & &1.name), more: more}}
  end

  # Someone not on this CYFR is invited by their @name to this chat: the
  # invitation is made as `invitation.create` makes one, and its link
  # handed over; their seat is taken as the link is used.
  defp act(ctx, %{"action" => "add", "thread" => id} = args) do
    with {:ok, target} <- add_target(args) do
      case SharedThreads.add(ctx.instance, ctx.user_id, id, target) do
        {:ok, :added} ->
          {:ok, %{thread: id, person: Map.new(target), state: "added"}}

        {:ok, {:invite, handle}} ->
          with {:ok, issued} <- Sanctum.Invitations.create(ctx, id, handle),
               do:
                 {:ok,
                  %{
                    thread: id,
                    person: Map.new(target),
                    state: "invited",
                    issued: Sanctum.Providers.Invitation.issued(issued)
                  }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The person removed, answered by their one name, the name every page
  # gives them (`Sanctum.Tenancy.Users.public_name/2`).
  defp act(ctx, %{"action" => "remove", "thread" => id, "user_id" => member})
       when is_binary(member) do
    with :ok <- SharedThreads.remove(ctx.instance, ctx.user_id, id, user_id: member),
         do:
           {:ok,
            %{
              thread: id,
              user_id: member,
              person: Sanctum.Tenancy.Users.public_name(ctx.instance, member),
              state: "removed"
            }}
  end

  defp act(ctx, %{"action" => "withdraw", "thread" => id, "identifier" => identifier}) do
    with :ok <- SharedThreads.withdraw(ctx.instance, ctx.user_id, id, String.trim(identifier)),
         do: {:ok, %{thread: id, identifier: identifier, state: "withdrawn"}}
  end

  defp act(ctx, %{"action" => "post", "thread" => id, "content" => content}),
    do: SharedThreads.post(ctx.instance, ctx.user_id, id, content)

  defp act(ctx, %{"action" => "messages", "thread" => id} = args) do
    opts = [after_seq: Map.get(args, "after_seq", 0), limit: Map.get(args, "limit", 500)]

    with {:ok, messages} <- SharedThreads.messages(ctx.instance, ctx.user_id, id, opts),
         do: {:ok, %{thread: id, messages: messages, count: length(messages)}}
  end

  defp act(ctx, %{"action" => "attach", "thread" => id, "files" => files} = args) do
    with {:ok, files} <- decode_files(files),
         do: SharedThreads.post(ctx.instance, ctx.user_id, id, Map.get(args, "content"), files)
  end

  defp act(_ctx, %{"action" => action})
       when action in ~w(create pair get rename archive unarchive leave people tell_aqua add remove withdraw post messages attach),
       do: {:error, {:invalid_argument, "shared_thread.#{action} is missing a required argument"}}

  defp act(_ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "shared_thread.#{action}"}}

  defp act(_ctx, _args), do: {:error, :action_missing}

  # A handle names a person through the registry, and stands alone like an
  # identifier.
  defp add_target(%{"handle" => handle} = args) when is_binary(handle) and handle != "" do
    if Map.has_key?(args, "user_id") or Map.has_key?(args, "identifier"),
      do: {:error, {:invalid_argument, "Name one of user_id, identifier or handle, not two"}},
      else: {:ok, [handle: handle |> String.trim() |> String.trim_leading("@")]}
  end

  defp add_target(args), do: target(args, "user_id, identifier or handle")

  defp target(%{"identifier" => identifier} = args, _missing)
       when is_binary(identifier) and identifier != "" do
    if Map.has_key?(args, "user_id"),
      do: {:error, {:invalid_argument, "Name one of user_id or identifier, not both"}},
      else: {:ok, [identifier: String.trim(identifier)]}
  end

  defp target(%{"user_id" => user_id}, _missing) when is_binary(user_id) and user_id != "",
    do: {:ok, [user_id: user_id]}

  defp target(_args, missing),
    do: {:error, {:invalid_argument, "Missing required argument: " <> missing}}

  defp decode_files(files) do
    Enum.reduce_while(files, {:ok, []}, fn
      %{"filename" => name, "media_type" => media, "data" => data}, {:ok, acc}
      when is_binary(name) and is_binary(media) and is_binary(data) ->
        case Base.decode64(data) do
          {:ok, bytes} ->
            {:cont, {:ok, acc ++ [%{filename: name, media_type: media, bytes: bytes}]}}

          :error ->
            {:halt, {:error, {:invalid_argument, "attach: '#{name}' is not base64"}}}
        end

      _, _ ->
        {:halt,
         {:error, {:invalid_argument, "attach: each file needs filename, media_type and data"}}}
    end)
  end
end
