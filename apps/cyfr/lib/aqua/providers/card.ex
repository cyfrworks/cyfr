# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Card do
  @moduledoc """
  A thread's cards on the wire: the `card` tool, whose rows are
  `Arca.Cards`' and whose grammar is `Prima.Card`'s.

  ## Aqua's own: `put` and `read`

  Both are a chain's alone. The caller is the open turn the gate's
  lineage names, held by the holder that made the call
  (`Aqua.Tape.held_turn/2`), whose agent is the soul, in a daily or a
  workspace thread. A page's call through the turn (the gate's
  `called_by_page` mark), a reagent's call (one whose lineage names no
  turn), a crew member's turn and a call of no open turn are refused
  `:cards_not_a_turn`, with nothing written; a holder a takeover
  replaced is refused as superseded. Neither declares a consent, so a
  turn a schedule started writes and reads cards too.

  `put` writes one card row an entry, in the list's order, under the
  turn's fence, every row or none (`Aqua.Tape.put_cards/3`), and answers each
  entry's card: its key, how it stands and its revision. A refused entry
  is `{:entry, index, reason}`, its place counted from 0.

  `read` with `card`, a key, answers that card whole: its fields,
  `params` among them with `params_by`, who last set them (the canvas,
  nil for the person's own act, and when; nil when Aqua did, as
  `Prima.Card` folds it), `inside` and `after` by key, how it stands,
  whether it is hidden, its answer or when it was dismissed, and the jobs
  and the files on it, the 50 newest of each with a count of the rest.
  With none it lists the thread's visible open cards, in a daily thread
  those of every day, the waiting ones first and then the oldest, each by
  its key, kind, mark, title, `params` and `params_by`, whether it waits
  and the members whose jobs on it are asked or at work, never its text;
  with `closed` it lists the closed and the hidden ones, the newest first.
  A page holds at
  most 50, and ends before the card that would take the answer past
  200,000 bytes as the loop renders a result (`Aqua.Loop.Binding`),
  always holding one; `next` is the `cursor` that reads on from there.
  Every list also names the thread's `canvas` (`Aqua.ThreadList.canvas/2`)
  pinned to the version a screen opens, its versions document's working
  one (`Compendium.canvas_versions/2`, of that canvas's own reference,
  whatever its publisher), so the manifest Aqua reads for the cards'
  `params` is that version's; while none works yet it is pinned to its
  newest installed version, the one a first trial runs. A canvas not
  installed is named with no version.

  Every answer of `read` names `read_threads`, which its declaration
  hands the loop (`read_threads/2`): every thread that holds a row of a
  card in the answer, its jobs' and its posts' among them.

  `read` is of the turn's own thread, unless `thread` names another: a
  daily thread's turn reads a workspace thread's cards so, never writing
  them (`put` keeps its own thread). Another thread from a workspace
  thread's turn is refused `:invalid_argument`; a daily thread, a crew
  thread, another athanor's or a missing one is not found, an archived
  workspace thread is read. A named thread is joined to the turn's read
  threads under its fence before the answer is handed over
  (`Aqua.Tape.join_read/5`), with every thread the answer names, even
  for an empty page, and on every page. A read is of the thread named in
  `thread`, else of the turn's own. A list's `next` continues that list
  alone: passed as `cursor` with the same `thread` and the same `closed`,
  it reads the page after, a named thread checked and joined again;
  passed with any other, it is refused `:invalid_argument` or reads
  another thread. Deleted after the read's snapshot, the named thread
  answers not found; another thread the answer names, deleted so, has
  the answer withheld with a word to read again; a holder a takeover
  replaced joins nothing and is refused as superseded.

  ## A canvas's acts: `act`

  `act` is external and interactive: a signed-in person or a paired
  device, and no standing key, sending from a thread's canvas. Its source
  is the call's context, never an argument (`Sanctum.Context`'s
  `frame_thread` and `frame_ref`, which only CYFR's own code sets). From
  a frame bound to a thread it is that thread's canvas's send: the whole
  list is written together or not at all, as card rows in the server's
  voice naming the canvas, with the one record that has Aqua told, which
  a send of params changes alone writes none of
  (`Aqua.Tape.send_cards/3`); it opens and steers no turn. From no frame,
  or from a frame bound to no thread, it is refused `:card_not_by_canvas`,
  with nothing written: a thread's canvas is the one place a card is
  acted on.
  """

  @behaviour Prima.Provider

  alias Aqua.Tape
  alias Sanctum.Context

  # A list's page: at most this many cards, and no card past the bytes the
  # answer may take as the loop renders it, which cuts a result at 256,000.
  @page_max 50
  @page_bytes 200_000

  @impl true
  def service, do: "aqua"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}

    entry =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("card", :string,
             description:
               "the key of the card this entry changes, like C17, or 2026-11-29/C17 for another day's; none makes a card"
           ),
           Arg.new("as", :string,
             description:
               "a name for the card this entry makes, for this call alone, by which a later entry's inside or after names it: 1 to 32 lowercase letters, digits and hyphens, a letter first"
           ),
           Arg.new("title", :string, description: "the card's title, one line"),
           Arg.new("text", :string,
             description:
               "the card's text, in plain words with no Markdown and a link as its bare address: what it is, why, how to tell it is done, the command to run; \"\" clears it"
           ),
           Arg.new("kind", :string,
             description:
               "how the card is drawn: task, question, note or group; any other word is drawn plain"
           ),
           Arg.new("mark", :string,
             enum: ~w(open done dropped),
             description: "how its work stands"
           ),
           Arg.new("asks", :string,
             enum: Prima.Card.asks(),
             description:
               "what the card asks the person: one choice, many choices or their words; none asks nothing; words or none clears the choices"
           ),
           Arg.new("choices", {:array, Arg.new(nil, :string)},
             description:
               "the choices of a card that asks one or many: at most #{Prima.Card.choices_max()}, each at most #{Prima.Card.label_max()} characters"
           ),
           Arg.new("inside", :string,
             description: "the key or as name of the card this one sits in; \"\" takes it out"
           ),
           Arg.new("after", {:array, Arg.new(nil, :string)},
             description: "the keys or as names of the cards this one comes after; [] clears it"
           ),
           Arg.new("params", :json,
             description:
               "what the thread's canvas reads of the card beyond its fields, laid out as that canvas's manifest says; set whole, {} clears it"
           ),
           Arg.new("base", :integer,
             min: 0,
             description:
               "an edit of a card in a shared thread: the card's revision as card.read answered it"
           )
         ]}
      )

    thread =
      Arg.new("thread", :string,
        description:
          "the id of a shared thread the person sits in, as threads.list names it, for its cards; read also takes a workspace thread's id from a daily thread's turn; none is this thread's, and put refuses any other thread named, this one among them, as not found"
      )

    act =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("card", :string,
             required: true,
             description: "the card's id: its first row's"
           ),
           Arg.new("act", :string, required: true, enum: Prima.Card.acts()),
           Arg.new("question", :string,
             description: "answer: the identity of the question answered, as the card gives it"
           ),
           Arg.new("picked", {:array, Arg.new(nil, :integer, min: 0)},
             description: "answer: the places of the choices picked, counted from 0"
           ),
           Arg.new("words", :string,
             description: "answer: the answer's words, at most 4,096 code points"
           ),
           Arg.new("base", :integer,
             min: 0,
             description: "change: the card's revision the page read when the edit began"
           ),
           Arg.new(
             "set",
             {:record,
              [
                Arg.new("title", :string),
                Arg.new("text", :string),
                Arg.new("params", :json)
              ]},
             description:
               "change: the card's new title, text or params, each whole; {} clears the params"
           )
         ]}
      )

    Operation.tool(
      [
        Operation.new(
          "card",
          "put",
          "Put cards",
          [
            thread,
            Arg.new("cards", {:array, entry},
              required: true,
              min: 1,
              max: 20,
              description:
                "put: one entry a card, written in order and all together: a key changes that card, none makes one"
            )
          ],
          answers: [put_cards_answer()],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new(
          "card",
          "read",
          "Read cards",
          [
            thread,
            Arg.new("card", :string, description: "read: one card's key, for that card whole"),
            Arg.new("closed", :boolean,
              description: "read: list the closed and the hidden cards in place of the open ones"
            ),
            Arg.new("cursor", :string, description: "read: the next a previous list answered")
          ],
          answers: [
            card_answer(),
            page_answer("page", "A page of the thread's cards", []),
            page_answer(
              "shared_page",
              "A page of a shared thread's cards, with what its page reads of a card",
              [json("params")]
            )
          ],
          kind: :read,
          threads: {__MODULE__, :read_threads},
          planes: [:in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "card",
          "act",
          "Act on cards",
          [
            Arg.new("acts", {:array, act},
              required: true,
              min: 1,
              description: "act: each an answer, a dismissal or a change of one card, in order"
            )
          ],
          answers: [acts_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        )
      ],
      description:
        "A thread's cards: put writes and changes cards, a group and the cards inside it among them; read lists the open cards, the waiting ones first, or answers one card whole. With thread, put and read reach a shared thread's cards, each field named with the member who set it, by their page or by their Aqua; a card there asks nobody, and an edit there names its base. Put cards in a shared thread only when the person asks. act is a thread's canvas's answer, dismissal or change of a card. In the person's own thread Aqua is told of each, but of a change of params alone, which Aqua reads with the card; in a shared thread Aqua is told of a canvas's change, whoever made it, only while the person's \"Tell my Aqua when a card or the canvas changes\" is on, off until the person turns it on.",
      title: "Cards"
    )
  end

  # What card's actions answer, as their handlers build it below. A card
  # of the person's own thread and one of a shared thread answer one
  # record each, read by the same field names: a field one of them
  # answers alone is optional. No word of an entry names an action.
  defp text(name, opts \\ []), do: Prima.Arg.new(name, :string, [required: true] ++ opts)
  defp maybe(name), do: Prima.Arg.new(name, :string, required: true, nullable: true)
  defp count(name), do: Prima.Arg.new(name, :integer, required: true)
  defp json(name), do: Prima.Arg.new(name, :json, required: true, nullable: true)
  defp record(name, fields, opts \\ []), do: Prima.Arg.new(name, {:record, fields}, opts)
  defp array(name, item, opts), do: Prima.Arg.new(name, {:array, item}, opts)
  defp strings(name, opts), do: array(name, Prima.Arg.new(nil, :string), opts)

  defp read_threads_field,
    do:
      strings("read_threads",
        required: true,
        description: "Every thread that holds a row of a card answered"
      )

  # Who set each field, by field name (`field_by/1`): a shared thread's.
  defp by_field do
    Prima.Arg.new(
      "by",
      {:map,
       Prima.Arg.new(
         nil,
         {:record, [maybe("by"), text("via")]}
       )},
      description: "A shared thread's: the member who set each field, and how"
    )
  end

  defp params_by_field do
    record("params_by", [maybe("canvas"), text("at", description: "ISO 8601")],
      nullable: true,
      description: "The person's own thread's: who last set the params"
    )
  end

  # A card whole, as `whole/2` and `shared_whole/2` answer it.
  defp card_record do
    job =
      record(nil, [
        text("request"),
        text("member"),
        text("state"),
        text("asked_at", description: "ISO 8601"),
        maybe("delivered_at"),
        maybe("ended_at")
      ])

    file =
      record(nil, [
        text("post"),
        maybe("name"),
        maybe("media_type"),
        Prima.Arg.new("size", :integer, required: true, nullable: true),
        text("at", description: "ISO 8601")
      ])

    record(
      "card",
      [
        text("key"),
        maybe("kind"),
        maybe("mark"),
        text("stands"),
        text("title"),
        maybe("text"),
        maybe("inside"),
        strings("after", required: true),
        json("params"),
        Prima.Arg.new("hidden", :boolean, required: true),
        count("revision"),
        text("made_at", description: "ISO 8601"),
        text("changed_at", description: "ISO 8601"),
        maybe("dismissed_at"),
        record("tasks", [count("done"), count("of")],
          description: "A group's: how many of the cards inside it are done"
        ),
        Prima.Arg.new("asks", :string, nullable: true, enum: Prima.Card.asks()),
        strings("choices", nullable: true),
        params_by_field(),
        Prima.Arg.new("waits", :boolean),
        record(
          "answer",
          [
            array("picked", Prima.Arg.new(nil, :integer), required: true),
            strings("labels", required: true),
            maybe("words"),
            text("at", description: "ISO 8601")
          ],
          nullable: true
        ),
        array("jobs", job, description: "The newest jobs on it"),
        Prima.Arg.new("jobs_more", :integer),
        array("files", file, description: "The newest files on it"),
        Prima.Arg.new("files_more", :integer),
        by_field()
      ],
      required: true
    )
  end

  defp card_answer do
    record("card", [card_record(), read_threads_field()],
      description: "One card whole, given its key"
    )
  end

  # A listed card, as `item/2` and `shared_item/2` answer it; a closed
  # list's carries how it stands and whether it is hidden.
  defp page_answer(name, description, more) do
    item =
      record(nil, [
        text("key"),
        maybe("kind"),
        maybe("mark"),
        text("title"),
        json("params"),
        params_by_field(),
        Prima.Arg.new("waits", :boolean),
        strings("on", description: "The members whose jobs on it are asked or at work"),
        by_field(),
        Prima.Arg.new("revision", :integer),
        Prima.Arg.new("stands", :string),
        Prima.Arg.new("hidden", :boolean)
      ])

    record(
      name,
      [
        array("cards", item, required: true),
        maybe("next"),
        maybe("canvas"),
        read_threads_field()
      ] ++ more,
      description: description
    )
  end

  defp put_cards_answer do
    record(
      "cards",
      [
        array("cards", record(nil, [text("key"), text("stands"), count("revision")]),
          required: true,
          min: 1,
          description: "Each entry's card, in order"
        )
      ],
      description: "The cards written"
    )
  end

  defp acts_answer do
    record(
      "acts",
      [
        array("acts", record(nil, [text("card"), text("message")]),
          required: true,
          min: 1,
          description: "Each act's card and the row that records it"
        )
      ],
      description: "The acts taken"
    )
  end

  @impl true
  def handle("card", %Context{} = ctx, %{"action" => "put"} = args), do: put(ctx, args)
  def handle("card", %Context{} = ctx, %{"action" => "read"} = args), do: read(ctx, args)
  def handle("card", %Context{} = ctx, %{"action" => "act", "acts" => acts}), do: act(ctx, acts)

  def handle("card", _ctx, _args),
    do: {:error, {:invalid_argument, "card takes the action put, read or act"}}

  @doc """
  The threads whose rows a `read` answer carries (its `threads:`
  declaration, `Prima.Operation.read_threads/3`): those it names.
  """
  @spec read_threads(Prima.Actor.t() | nil, term()) :: [String.t()]
  def read_threads(_actor, %{read_threads: threads}) when is_list(threads), do: threads
  def read_threads(_actor, _answer), do: []

  # ---------------------------------------------------------------------------
  # Aqua's turn
  # ---------------------------------------------------------------------------

  defp put(ctx, args) do
    with {:ok, turn} <- own_turn(ctx, args),
         {:ok, target} <- put_target(ctx, turn, args["thread"]) do
      put_into(ctx, turn, target, args)
    end
  end

  defp put_into(ctx, turn, :own, args) do
    ctx
    |> Tape.put_cards(turn, %{fence: turn.fence, cards: args["cards"]})
    |> put_answer(args["cards"], &turn_refusal/1)
  end

  defp put_into(ctx, turn, {:shared, thread_id}, args) do
    with :ok <- asks_nobody(args["cards"]) do
      ctx
      |> shared_put(turn, thread_id, args["cards"])
      |> put_answer(args["cards"], &shared_refusal(&1, thread_id))
    end
  end

  defp put_answer({:ok, results}, _entries, _refused),
    do: {:ok, %{cards: Enum.map(results, &Map.take(&1, [:key, :stands, :revision]))}}

  defp put_answer({:error, {:entry, index, reason}}, entries, _refused),
    do: {:error, {:entry, index, refusal(reason, entry_card(entries, index))}}

  defp put_answer({:error, reason}, _entries, refused), do: {:error, refused.(reason)}

  # Where a put writes: the turn's own thread without `thread`, else the
  # shared thread it names, under `Aqua.Providers.Thread.seated/3`'s one
  # rule; any other thread named, the turn's own among them, is not found.
  defp put_target(_ctx, _turn, nil), do: {:ok, :own}

  defp put_target(ctx, turn, id) when is_binary(id), do: shared_target(ctx, turn, id)

  # A card in a shared thread asks nobody (decisions.md §19): a card waits
  # on one person, so a question for the person goes to their own thread,
  # and a poll is drawn from a card's `params`.
  defp asks_nobody(entries) do
    entries
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn
      {%{"asks" => asks}, index} when asks != "none" ->
        {:error,
         {:entry, index,
          {:invalid_argument,
           "A card in a shared thread asks nobody: ask the person in their own thread, or draw a poll from the card's params"}}}

      _asks_nothing ->
        nil
    end)
  end

  defp read(ctx, args) do
    with {:ok, turn} <- own_turn(ctx, args),
         {:ok, target} <- target(ctx, turn, args["thread"]) do
      case target do
        {:shared, thread_id} -> of_shared(ctx, turn, thread_id, args)
        thread_id when thread_id == turn.thread_id -> of_thread(ctx, thread_id, args)
        thread_id -> named(ctx, turn, thread_id, args)
      end
    end
  end

  # The thread a read is of: the turn's own, unless `thread` names
  # another. A thread of the actor's athanor is read so only from a daily
  # thread's turn, and only a workspace thread, archived or not; anything
  # else of the athanor is not found. A thread the athanor does not hold
  # is read as a shared thread, under the person's seat, from any of the
  # person's own threads.
  defp target(_ctx, turn, nil), do: {:ok, turn.thread_id}
  defp target(_ctx, %{thread_id: own}, own), do: {:ok, own}

  defp target(ctx, turn, id) when is_binary(id) do
    actor = Context.actor(ctx)

    case Arca.ThreadStorage.get(actor, id) do
      {:error, :not_found} -> shared_target(ctx, turn, id)
      {:ok, named} -> own_target(actor, turn, named, id)
      {:error, reason} -> {:error, turn_refusal(reason)}
    end
  end

  # The shared thread a read or a put names, under
  # `Aqua.Providers.Thread.seated/3`'s one rule: in a turn asked beside a
  # chat, that chat alone; one without the person's seat is not found.
  defp shared_target(ctx, turn, id) do
    case Aqua.Providers.Thread.seated(ctx, turn, id) do
      :ok -> {:ok, {:shared, id}}
      {:error, {:not_found, _what, _id}} -> {:error, {:not_found, "thread", id}}
      {:error, reason} -> {:error, turn_refusal(reason)}
    end
  end

  defp own_target(actor, turn, named, id) do
    case Arca.ThreadStorage.get(actor, turn.thread_id) do
      {:ok, %{kind: "daily"}} ->
        if named.kind == "workspace", do: {:ok, id}, else: {:error, {:not_found, "thread", id}}

      {:ok, _not_daily} ->
        {:error,
         {:invalid_argument,
          "card.read names another thread of yours only from a daily thread, and only a workspace thread"}}

      {:error, :not_found} ->
        {:error, turn_refusal(:thread_not_found)}

      {:error, reason} ->
        {:error, turn_refusal(reason)}
    end
  end

  # A read of another thread, joined to the turn's read threads under its
  # fence before it is answered (`Aqua.Tape.join_read/5`), the thread read
  # among them even when the page is empty. A thread the answer names that
  # was deleted after the read took its snapshot is not joined: the read
  # thread itself answers not found, any other withholds the answer.
  defp named(ctx, turn, thread_id, args) do
    with {:ok, answer} <- of_named(ctx, thread_id, args) do
      read = Enum.uniq([thread_id | answer.read_threads])

      case Tape.join_read(ctx, turn, read, []) do
        {:ok, %{threads: standing, read_threads: joined}} ->
          cond do
            thread_id not in standing ->
              {:error, {:not_found, "thread", thread_id}}

            not Enum.all?(read, &(&1 in standing)) ->
              {:error,
               {:conflict,
                "A thread these cards name was deleted while they were read. Read them again."}}

            true ->
              {:ok, %{answer | read_threads: joined}}
          end

        {:error, reason} ->
          {:error, turn_refusal(reason)}
      end
    end
  end

  # A named thread that is gone, or no thread a list reads, is not found
  # by its id, whichever read found it so.
  defp of_named(ctx, thread_id, args) do
    case of_thread(ctx, thread_id, args) do
      {:error, reason} when reason in [:not_found, :cards_not_a_turn] ->
        {:error, {:not_found, "thread", thread_id}}

      answered ->
        answered
    end
  end

  # ---------------------------------------------------------------------------
  # A shared thread
  # ---------------------------------------------------------------------------

  # A shared thread's cards, read through `Arca.Cards`' seat side under
  # the person's seat, read again at each call, so a removal or a close
  # between two reads leaves the second with nothing. It joins no read
  # thread: a shared thread is no thread of the turn's athanor
  # (`Arca.TurnStorage.join_read/3`). Each field names the member who set
  # it, by their page or by their Aqua, and no turn or execution.
  defp of_shared(ctx, turn, thread_id, %{"card" => key}) when is_binary(key) do
    with {:ok, _page} <- shared_page(ctx, turn, thread_id),
         {:ok, %{cards: [entry]}} <- shared_cards(ctx, turn, thread_id, card: key),
         {:ok, keys} <- shared_related(ctx, turn, thread_id, entry.card) do
      {:ok, %{card: shared_whole(entry, keys), read_threads: []}}
    end
  end

  defp of_shared(ctx, turn, thread_id, args) do
    closed? = args["closed"] == true

    with {:ok, cursor} <- cursor(args["cursor"], closed?),
         {:ok, %{cards: entries}} <- shared_cards(ctx, turn, thread_id, []),
         {:ok, {canvas, params}} <- shared_page(ctx, turn, thread_id) do
      answer = page(entries, closed?, cursor, canvas, &shared_item/2)
      {:ok, Map.merge(answer, %{read_threads: [], params: params})}
    end
  end

  # The thread's page, from its copy (`Sanctum.SharedThreads.page/3`): its
  # reference and what it reads of a card's `params`, as the copy's
  # manifest lays them out, which a member who never installed the page
  # has nowhere else (their own registry may lack the version, or hold
  # another copy under its reference); none for a thread whose page was
  # never copied.
  defp shared_page(ctx, turn, thread_id) do
    case Sanctum.SharedThreads.page(ctx.instance, turn.requested_by, thread_id) do
      {:ok, %{reference: %{publisher: publisher, name: name, version: version}} = page} ->
        {:ok,
         {Prima.EntryRef.build("t", publisher, name, version),
          get_in(page.manifest, ["tincture", "canvas", "params"])}}

      {:error, {:not_found, "Page", _thread_id}} ->
        {:ok, {nil, nil}}

      {:error, {:not_found, _what, _id}} ->
        {:error, {:not_found, "thread", thread_id}}

      {:error, _} = refused ->
        refused
    end
  end

  # A shared thread's cards as the person's seat reads them: the platform
  # actor naming its reader (`Arca.Cards.read/3`'s shared side), since no
  # athanor owns the thread.
  defp shared_cards(ctx, turn, thread_id, opts) do
    actor = Prima.Actor.system(ctx.instance)

    case Arca.Cards.read(actor, thread_id, Keyword.put(opts, :user, turn.requested_by)) do
      {:ok, read} ->
        {:ok, read}

      {:error, :not_found} ->
        case Keyword.get(opts, :card) do
          nil -> {:error, {:not_found, "thread", thread_id}}
          key -> {:error, {:not_found, "card", key}}
        end

      {:error, reason} ->
        {:error, shared_refusal(reason, thread_id)}
    end
  end

  defp shared_related(ctx, turn, thread_id, %Prima.Card{fields: fields}) do
    if is_nil(fields["inside"]) and List.wrap(fields["after"]) == [] do
      {:ok, %{}}
    else
      with {:ok, %{cards: entries}} <- shared_cards(ctx, turn, thread_id, per_card: 0),
           do: {:ok, Map.new(entries, &{&1.card.id, &1.key})}
    end
  end

  # Aqua's card rows in a shared thread, as the athanor's person's, under
  # the turn's fence, which the seat side checks at its commit with the
  # person's seat and the thread open, every row or none.
  defp shared_put(ctx, turn, thread_id, entries),
    do: Tape.put_cards(ctx, turn, %{thread: thread_id, fence: turn.fence, cards: entries})

  # A shared thread the person holds no seat in, or one closed, is not
  # found, as a thread they never sat in.
  defp shared_refusal(reason, thread_id)
       when reason in [:not_found, :thread_not_found, :archived],
       do: {:not_found, "thread", thread_id}

  defp shared_refusal(reason, _thread_id), do: turn_refusal(reason)

  defp shared_whole(%{card: card} = entry, keys) do
    fields = card.fields

    %{
      key: entry.key,
      kind: fields["kind"],
      mark: fields["mark"],
      stands: card.stands,
      title: fields["title"],
      text: fields["text"],
      inside: fields["inside"] && Map.get(keys, fields["inside"]),
      after: for(id <- List.wrap(fields["after"]), Map.has_key?(keys, id), do: keys[id]),
      params: fields["params"],
      by: field_by(card),
      hidden: card.hidden,
      revision: card.revision,
      made_at: card.made_at,
      changed_at: card.changed_at,
      dismissed_at: card.dismissal && card.dismissal.at
    }
    |> counted(card)
  end

  # A listed card names the member of the fields it shows alone.
  @shared_listed ~w(kind mark title params)

  defp shared_item(%{card: card, key: key}, closed?) do
    item = %{
      key: key,
      kind: card.fields["kind"],
      mark: card.fields["mark"],
      title: card.fields["title"],
      params: card.fields["params"],
      by: Map.take(field_by(card), @shared_listed),
      revision: card.revision
    }

    if closed?, do: Map.merge(item, %{stands: card.stands, hidden: card.hidden}), else: item
  end

  # Each field's member, and whether their page (an act) or their Aqua
  # set it (`Prima.Card`'s `field_by`).
  defp field_by(%Prima.Card{field_by: field_by}),
    do:
      Map.new(field_by, fn {field, %{by: by, kind: kind}} ->
        {field, %{by: by, via: if(kind == :aqua, do: "aqua", else: "page")}}
      end)

  defp of_thread(ctx, thread_id, %{"card" => key}) when is_binary(key) do
    actor = Context.actor(ctx)

    with {:ok, %{cards: [entry]}} <- cards(Arca.Cards.read(actor, thread_id, card: key), key),
         {:ok, keys} <- related(actor, thread_id, entry.card) do
      {:ok, %{card: whole(entry, keys), read_threads: entry.threads}}
    end
  end

  defp of_thread(ctx, thread_id, args) do
    closed? = args["closed"] == true

    with {:ok, cursor} <- cursor(args["cursor"], closed?),
         {:ok, %{cards: entries}} <- cards(Arca.Cards.read(Context.actor(ctx), thread_id), nil),
         {:ok, canvas} <- canvas(ctx, thread_id) do
      {:ok, page(entries, closed?, cursor, canvas, &item/2)}
    end
  end

  # The thread's canvas, pinned to the version a screen opens for it: its
  # working version, else the newest installed; a canvas not installed,
  # or whose working version's manifest is gone, stays versionless.
  defp canvas(ctx, thread_id) do
    with {:ok, ref} <- Aqua.ThreadList.canvas(ctx, thread_id),
         {:ok, %Prima.EntryRef{namespace: publisher, name: name}} <- Prima.EntryRef.parse(ref) do
      case working(ctx, ref) do
        {:ok, version} -> inspected(ctx, Prima.EntryRef.build("t", publisher, name, version), ref)
        :none -> newest(ctx, ref)
        {:error, _} = unread -> unread
      end
    else
      {:error, :not_found} -> {:error, turn_refusal(:thread_not_found)}
      {:error, _} = refused -> refused
    end
  end

  defp working(ctx, ref) do
    case Compendium.canvas_versions(ctx, ref) do
      {:ok, %{document: %{working: version}}} when is_binary(version) -> {:ok, version}
      {:ok, _none_works} -> :none
      {:error, {:not_found, _what, _ref}} -> :none
      {:error, _} = unread -> unread
    end
  end

  # A pin `entry.inspect` reads, else the reference with no version.
  defp inspected(ctx, pinned, ref) do
    case Compendium.inspect_entry(ctx, pinned) do
      {:ok, _entry} -> {:ok, pinned}
      {:error, {:not_found, _entry}} -> {:ok, ref}
      {:error, _} = unread -> unread
    end
  end

  defp newest(ctx, ref) do
    case Compendium.resolve(ctx, ref) do
      {:ok, pinned, _resolution} -> {:ok, pinned}
      {:error, {:not_found, _entry}} -> {:ok, ref}
      {:error, _} = unread -> unread
    end
  end

  defp cards({:ok, read}, _key), do: {:ok, read}

  defp cards({:error, :not_found}, key) when is_binary(key),
    do: {:error, {:not_found, "card", key}}

  defp cards({:error, reason}, _key), do: {:error, turn_refusal(reason)}

  # The keys of the cards a card names in `inside` and `after`, as named
  # from the thread read; nothing is read when it names none.
  defp related(actor, thread_id, %Prima.Card{fields: fields}) do
    if is_nil(fields["inside"]) and List.wrap(fields["after"]) == [] do
      {:ok, %{}}
    else
      with {:ok, %{cards: entries}} <-
             cards(Arca.Cards.read(actor, thread_id, per_card: 0), nil),
           do: {:ok, Map.new(entries, &{&1.card.id, &1.key})}
    end
  end

  @doc """
  How many cards a list of `thread_id`'s would show, in a daily thread
  those of every day, and how many of them wait on the person: what a
  turn's facts say of its thread's cards (`Aqua.Prompt`). nil when they
  cannot be read.
  """
  @spec counts(Context.t(), String.t()) :: Aqua.Prompt.cards() | nil
  def counts(%Context{} = ctx, thread_id) when is_binary(thread_id) do
    case Arca.Cards.read(Context.actor(ctx), thread_id, per_card: 0) do
      {:ok, %{cards: entries}} ->
        open = for %{card: card} <- entries, listed?(card, false), do: card
        %{open: length(open), waiting: Enum.count(open, & &1.waits)}

      {:error, _reason} ->
        nil
    end
  end

  @doc """
  The title of each card whose first row is in `thread_id`, by that row's
  `seq`, which the card's key names; a card with no title is left out. nil
  when the cards cannot be read.
  """
  @spec titles(Context.t(), String.t()) :: %{pos_integer() => String.t()} | nil
  def titles(%Context{} = ctx, thread_id) when is_binary(thread_id) do
    case Arca.Cards.read(Context.actor(ctx), thread_id, per_card: 0) do
      {:ok, %{cards: entries}} ->
        for %{card: %{thread_id: ^thread_id, seq: seq, fields: %{"title" => title}}} <- entries,
            is_binary(title) and title != "",
            into: %{},
            do: {seq, title}

      {:error, _reason} ->
        nil
    end
  end

  @doc """
  `text`, written in `thread_id`, as it reads in any other thread: each card
  it names by its key named by its title (`Prima.Card.titled/2`), since a
  key names another card there. Cards that cannot be read leave it as
  written.
  """
  @spec titled(Context.t(), String.t(), String.t()) :: String.t()
  def titled(%Context{} = ctx, thread_id, text) when is_binary(text) do
    if Prima.Card.keys_in(text) == [],
      do: text,
      else: Prima.Card.titled(text, titles(ctx, thread_id) || %{})
  end

  @doc """
  The open turn a chain's call is the soul's own call of, for every call
  that writes or reads a thread's cards (`card.put`, `card.read`, and a
  post that names a card). The gate's marks come first: a page's call
  through the turn and a reagent's call are never the turn's
  (`Arca.TurnStorage.own_turn/3` reads them so). Then the call's fence
  must be the turn's (`Aqua.Tape.held_turn/2`), so a writer a takeover
  replaced writes nothing, and the turn must be the soul's.
  """
  @spec own_turn(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def own_turn(%Context{}, %{"called_by_page" => true}), do: {:error, :cards_not_a_turn}

  def own_turn(%Context{} = ctx, %{"turn_id" => turn_id} = args) when is_binary(turn_id) do
    case Tape.held_turn(ctx, args) do
      {:ok, turn} ->
        if Prima.AgentRef.soul?(turn.agent), do: {:ok, turn}, else: {:error, :cards_not_a_turn}

      {:error, :not_addressable} ->
        {:error, :cards_not_a_turn}

      {:error, reason} ->
        {:error, turn_refusal(reason)}
    end
  end

  def own_turn(%Context{}, _args), do: {:error, :cards_not_a_turn}

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  # A card whole, as `read` with its key answers it.
  defp whole(%{card: card} = entry, keys) do
    fields = card.fields

    %{
      key: entry.key,
      kind: fields["kind"],
      mark: fields["mark"],
      stands: card.stands,
      title: fields["title"],
      text: fields["text"],
      asks: fields["asks"],
      choices: fields["choices"],
      inside: fields["inside"] && Map.get(keys, fields["inside"]),
      after: for(id <- List.wrap(fields["after"]), Map.has_key?(keys, id), do: keys[id]),
      params: fields["params"],
      params_by: card.params_by,
      hidden: card.hidden,
      waits: card.waits,
      revision: card.revision,
      made_at: card.made_at,
      changed_at: card.changed_at,
      answer: answer(card.answer),
      dismissed_at: card.dismissal && card.dismissal.at,
      jobs: Enum.map(entry.jobs, &job/1),
      jobs_more: entry.jobs_more,
      files: Enum.map(entry.files, &file/1),
      files_more: entry.files_more
    }
    |> counted(card)
  end

  defp answer(nil), do: nil

  defp answer(answer),
    do: %{picked: answer.picked, labels: answer.labels, words: answer.words, at: answer.at}

  defp job(job),
    do: %{
      request: job.id,
      member: job.member,
      state: job.state,
      asked_at: job.asked_at,
      delivered_at: job.delivered_at,
      ended_at: job.ended_at
    }

  defp file(file),
    do: %{
      post: file.post,
      name: file.name,
      media_type: file.media_type,
      size: file.size,
      at: file.at
    }

  # A card with cards inside it counts how many of them are done.
  defp counted(view, %Prima.Card{of: 0}), do: view

  defp counted(view, %Prima.Card{done: done, of: of}),
    do: Map.put(view, :tasks, %{done: done, of: of})

  # One page of a list, after the cursor's card: at most `@page_max`, and
  # never a card that would take the answer past `@page_bytes` as the loop
  # renders it, but always the first. Each candidate is measured as the
  # page would be answered with it, `next` included, so the page answered
  # is one that was measured.
  defp page(entries, closed?, cursor, canvas, item) do
    entries
    |> Enum.filter(&listed?(&1.card, closed?))
    |> Enum.sort_by(&order(&1.card, closed?), if(closed?, do: :desc, else: :asc))
    |> Enum.drop_while(&(cursor != nil and not past?(order(&1.card, closed?), cursor, closed?)))
    |> fill({closed?, item}, canvas, [])
  end

  defp fill([], _how, canvas, taken), do: answered(taken, nil, canvas)

  defp fill(_left, {closed?, _item}, canvas, [{last, _taken} | _] = taken)
       when length(taken) == @page_max,
       do: answered(taken, next(last, closed?), canvas)

  defp fill([entry | rest], {closed?, item} = how, canvas, taken) do
    with_it = [{entry, item.(entry, closed?)} | taken]
    measured = answered(with_it, if(rest != [], do: next(entry, closed?)), canvas)

    case taken do
      [{last, _item} | _] ->
        if rendered(measured) > @page_bytes,
          do: answered(taken, next(last, closed?), canvas),
          else: fill(rest, how, canvas, with_it)

      [] ->
        fill(rest, how, canvas, with_it)
    end
  end

  # A page, the thread's canvas and the threads of the cards on it.
  defp answered(taken, next, canvas) do
    entries = Enum.reverse(taken)

    %{
      cards: Enum.map(entries, &elem(&1, 1)),
      next: next,
      canvas: canvas,
      read_threads:
        entries
        |> Enum.flat_map(&Map.get(elem(&1, 0), :threads, []))
        |> Enum.uniq()
        |> Enum.sort()
    }
  end

  defp rendered(answer), do: byte_size(Jason.encode!(answer, pretty: true))

  defp listed?(%Prima.Card{} = card, false), do: card.stands == "open" and not card.hidden
  defp listed?(%Prima.Card{} = card, true), do: card.stands != "open" or card.hidden

  # The order a list reads in, which its cursor names: the waiting first,
  # then the oldest by when the card was made; with `closed`, the newest
  # by when the card last changed. The card's id breaks a tie.
  defp order(%Prima.Card{} = card, false),
    do: {if(card.waits, do: 0, else: 1), DateTime.to_unix(card.made_at, :microsecond), card.id}

  defp order(%Prima.Card{} = card, true),
    do: {DateTime.to_unix(card.changed_at, :microsecond), card.id}

  defp past?(order, cursor, false), do: order > cursor
  defp past?(order, cursor, true), do: order < cursor

  defp item(%{card: card, key: key} = entry, closed?) do
    item = %{
      key: key,
      kind: card.fields["kind"],
      mark: card.fields["mark"],
      title: card.fields["title"],
      params: card.fields["params"],
      params_by: card.params_by,
      waits: card.waits,
      on: for(job <- entry.jobs, job.state in ["asked", "at work"], uniq: true, do: job.member)
    }

    if closed?, do: Map.merge(item, %{stands: card.stands, hidden: card.hidden}), else: item
  end

  # A cursor names the list it reads on and the order of the last card a
  # page held, opaque to the caller.
  defp next(%{card: card}, closed?),
    do:
      Base.url_encode64(Jason.encode!([closed? | Tuple.to_list(order(card, closed?))]),
        padding: false
      )

  defp cursor(nil, _closed?), do: {:ok, nil}

  defp cursor(cursor, closed?) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [^closed? | order]} <- Jason.decode(json),
         {:ok, order} <- parsed_order(order, closed?) do
      {:ok, order}
    else
      _other ->
        {:error, {:invalid_argument, "read takes as its cursor a next its own list answered"}}
    end
  end

  defp parsed_order([waits, at, id], false)
       when waits in [0, 1] and is_integer(at) and is_binary(id),
       do: {:ok, {waits, at, id}}

  defp parsed_order([at, id], true) when is_integer(at) and is_binary(id), do: {:ok, {at, id}}
  defp parsed_order(_order, _closed?), do: :error

  # ---------------------------------------------------------------------------
  # The acts
  # ---------------------------------------------------------------------------

  defp act(%Context{frame_thread: frame, frame_ref: %{} = ref} = ctx, acts)
       when is_binary(frame) and is_list(acts) do
    canvas = Prima.EntryRef.build("t", ref.publisher, ref.name, ref.version)

    with {:ok, thread_id} <- frame_lands(ctx, frame) do
      case Tape.send_cards(ctx, thread_id, %{
             frame: frame,
             canvas: canvas,
             acts: acts,
             person_id: ctx.user_id,
             origin: ctx.origin,
             frame_credential: ctx.frame_credential
           }) do
        {:ok, %{rows: rows}} ->
          {:ok, %{acts: Enum.map(rows, &%{card: &1.card_id, message: &1.id})}}

        {:error, {:entry, index, reason}} ->
          {:error, {:entry, index, refusal(reason, entry_card(acts, index))}}

        {:error, reason} ->
          {:error, send_refusal(reason, frame)}
      end
    end
  end

  defp act(%Context{}, _acts), do: {:error, :card_not_by_canvas}

  # Where a canvas's send lands: today's daily thread for the daily
  # binding, the bound workspace thread for its own.
  defp frame_lands(ctx, "daily") do
    case Aqua.Day.current(ctx) do
      {:ok, today} -> {:ok, today.id}
      {:error, reason} -> {:error, turn_refusal(reason)}
    end
  end

  defp frame_lands(_ctx, thread_id), do: {:ok, thread_id}

  defp entry_card(entries, index) do
    case Enum.at(List.wrap(entries), index) do
      %{"card" => card} when is_binary(card) -> card
      _none -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Refusals
  # ---------------------------------------------------------------------------

  # A turn's or a read's refusal that is no entry's.
  defp turn_refusal(reason) when reason in [:not_a_room, :thread_not_found],
    do: :cards_not_a_turn

  defp turn_refusal(:superseded),
    do: {:conflict, "The turn's owner changed. Retry the operation."}

  defp turn_refusal(:not_open),
    do: {:conflict, "The turn changed while this request was running. Retry the operation."}

  defp turn_refusal(reason) when reason in [:database_error, :unavailable],
    do: {:unavailable, "Cards"}

  defp turn_refusal(reason), do: reason

  # A send's refusal that is no entry's: a frame whose thread holds no
  # cards is no thread a canvas's send reaches.
  defp send_refusal(:unbound, _frame), do: :card_not_by_canvas

  defp send_refusal(reason, frame)
       when reason in [:frame_mismatch, :not_a_room, :thread_not_found],
       do: {:not_found, "thread", frame}

  defp send_refusal(reason, _frame), do: turn_refusal(reason)

  # An entry's refusal, Arca's, in the refusal table's rows
  # (`Prima.Refusal`); a reason the table holds passes as it is.
  defp refusal(:not_found, card), do: {:not_found, "card", card || "named"}

  defp refusal(:dismissed, _card),
    do: {:conflict, "That card was dismissed: it takes no change, and no card goes inside it"}

  defp refusal(:hidden, _card), do: {:conflict, "That card is hidden inside a dismissed card"}
  defp refusal(:not_open, _card), do: {:conflict, "That card is closed"}

  defp refusal(:changed, _card),
    do: {:conflict, "That card's question changed since it was read; read the card again"}

  defp refusal(:answered, _card), do: {:conflict, "That card's question has its answer already"}
  defp refusal(:not_asked, _card), do: {:invalid_argument, "That card asks nothing"}
  defp refusal(:named_twice, _card), do: {:invalid_argument, "A send names each card once"}

  defp refusal(:invalid_act, _card),
    do:
      {:invalid_argument,
       "An act is an answer, a dismissal or a change, with that act's own fields and no other"}

  defp refusal(:invalid_pick, _card),
    do: {:invalid_argument, "A pick is the place of one of the card's choices, from 0, once"}

  defp refusal(:empty_answer, _card),
    do: {:invalid_argument, "An answer picks a choice or says something"}

  defp refusal(:picks_on_words, _card),
    do: {:invalid_argument, "That card asks for words, not a choice"}

  defp refusal(:too_many_picks, _card), do: {:invalid_argument, "That card takes one choice"}
  defp refusal(:invalid, _card), do: {:invalid_argument, "An entry is a card's fields"}

  defp refusal({"inside", :dismissed}, _card),
    do: {:conflict, "A card cannot go inside a dismissed card"}

  defp refusal({field, reason}, _card) when is_binary(field) or is_nil(field),
    do: {:invalid_argument, field_refusal(field, reason)}

  defp refusal(reason, _card), do: reason

  defp field_refusal(nil, :nothing_set), do: "An entry sets at least one of the card's fields"
  defp field_refusal(nil, _reason), do: "The card's fields are not valid"

  defp field_refusal("as", _reason),
    do: "An as name is 1 to 32 lowercase letters, digits and hyphens, a letter first, used once"

  defp field_refusal(field, :required), do: "A new card needs its #{field}"
  defp field_refusal(field, :unknown), do: "#{field} is no field this act sets"
  defp field_refusal(field, :empty), do: "The card's #{field} is empty"
  defp field_refusal("words", :too_long), do: "An answer's words are at most 4,096 code points"
  defp field_refusal(field, :too_long), do: "The card's #{field} is past its bound"
  defp field_refusal(field, :not_one_line), do: "The card's #{field} is one line"
  defp field_refusal(field, :too_many), do: "The card's #{field} holds too many"
  defp field_refusal(field, :duplicate), do: "The card's #{field} names one thing twice"

  defp field_refusal(field, :disagrees_with_asks),
    do: "The card's #{field} disagree with what it asks"

  defp field_refusal("params", :invalid),
    do: "The card's params is not valid; an empty object, {}, clears them"

  defp field_refusal(field, :not_found), do: "#{field} names no card of this thread"
  defp field_refusal(field, :loop), do: "#{field} would set a card inside or after itself"
  defp field_refusal(field, _invalid), do: "The card's #{field} is not valid"
end
