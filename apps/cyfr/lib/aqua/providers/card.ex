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
  `called_by_page` mark), a reagent's call (one whose parent is not its
  root), a crew member's turn and a call of no open turn are refused
  `:cards_not_a_turn`, with nothing written; a holder a takeover
  replaced is refused as superseded. Neither declares a consent, so a
  turn a schedule started writes and reads cards too.

  `put` writes one card row an entry, in the list's order, under the
  turn's fence, every row or none (`Aqua.Tape.put_cards/3`), and answers each
  entry's card: its key, how it stands and its revision. A refused entry
  is `{:entry, index, reason}`, its place counted from 0.

  `read` with `card`, a key, answers that card whole: its fields,
  `params` among them, `inside` and `after` by key, how it stands,
  whether it is hidden, its answer or when it was dismissed, and the jobs
  and the files on it, the 50 newest of each with a count of the rest.
  With none it lists the thread's visible open cards, in a daily thread
  those of every day, the waiting ones first and then the oldest, each by
  its key, kind, mark, title, `params`, whether it waits and the members
  whose jobs on it are asked or at work, never its text; with `closed` it
  lists the closed and the hidden ones, the newest first. A page holds at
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

  ## The acts: `act`

  `act` is external and interactive: a signed-in person or a paired
  device, and no standing key. Its source is the call's context, never an
  argument (`Sanctum.Context`'s `frame_thread` and `frame_ref`, which only
  CYFR's own code sets):

    * **From no frame, the person's own.** Each entry is their post, a
      `text` row accepted as a person's message is, through the thread's
      runner (`Aqua.Runner.send_message/4`'s `:card`), in an acceptance
      of its own, so it opens or steers Aqua's turn at once. The entries
      run in order and the list stops at the first refused,
      `{:entry, index, reason}`, the entries before it standing. An entry
      sent again under the `client_id` it was accepted under answers that
      first receipt (`card`, `message`, `turn`, `replayed: true`) and
      writes nothing, wherever it landed: that is asked first
      (`Arca.Cards.retried/3`), before today's daily thread is made and
      before the runner admits any work. An act on a
      daily thread's card lands in today's daily thread, one on a
      workspace thread's card in that thread. Its row keeps the card's
      key, as named from where it lands, and its title, as read before
      the act (`payload["card_as_read"]`), which Aqua reads with the act
      (`Aqua.Reader.act/1`).
    * **From a frame bound to a thread, that thread's canvas's send.**
      The whole list is written together or not at all, as card rows in
      the server's voice naming the canvas, with the one record that has
      Aqua told (`Aqua.Tape.send_cards/3`); it opens and steers no turn.
    * **From a frame bound to no thread,** refused
      `:card_by_unbound_frame`, with nothing written.
  """

  @behaviour Prima.Provider

  alias Aqua.{Reader, Runner, Tape}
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
               "the card's text: what it is, why, how to tell it is done, the command to run; \"\" clears it"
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
           )
         ]}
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
           Arg.new("client_id", :string,
             description:
               "the person's own id for this act, so a retry answers the first and writes nothing"
           ),
           Arg.new("press", :string,
             description: "answer: the value of the choice pressed, as the card gives it"
           ),
           Arg.new("question", :string,
             description: "answer: the identity of the question answered, as the card gives it"
           ),
           Arg.new("picked", {:array, Arg.new(nil, :integer, min: 0)},
             description: "answer: the places of the choices picked, counted from 0"
           ),
           Arg.new("words", :string, description: "answer: the person's own words"),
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
            Arg.new("cards", {:array, entry},
              required: true,
              min: 1,
              max: 20,
              description:
                "put: one entry a card, written in order and all together: a key changes that card, none makes one"
            )
          ],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new(
          "card",
          "read",
          "Read cards",
          [
            Arg.new("thread", :string,
              description:
                "read: a workspace thread's id, to read its cards from a daily thread's turn; none reads this thread's"
            ),
            Arg.new("card", :string, description: "read: one card's key, for that card whole"),
            Arg.new("closed", :boolean,
              description: "read: list the closed and the hidden cards in place of the open ones"
            ),
            Arg.new("cursor", :string, description: "read: the next a previous list answered")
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
          kind: :write,
          planes: [:external],
          consent: :interactive
        )
      ],
      description:
        "A thread's cards: put writes and changes cards, a group and the cards inside it among them; read lists the open cards, the waiting ones first, or answers one card whole; act is the person's answer, dismissal or change of a card, or a canvas's, which Aqua is told.",
      title: "Cards"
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
    with {:ok, turn} <- own_turn(ctx, args) do
      case Tape.put_cards(ctx, turn, %{
             fence: turn.fence,
             cards: args["cards"],
             execution_id: turn.root_execution_id
           }) do
        {:ok, results} ->
          {:ok, %{cards: Enum.map(results, &Map.take(&1, [:key, :stands, :revision]))}}

        {:error, {:entry, index, reason}} ->
          {:error, {:entry, index, refusal(reason, entry_card(args["cards"], index))}}

        {:error, reason} ->
          {:error, turn_refusal(reason)}
      end
    end
  end

  defp read(ctx, args) do
    with {:ok, turn} <- own_turn(ctx, args),
         {:ok, thread_id} <- target(ctx, turn, args["thread"]) do
      if thread_id == turn.thread_id,
        do: of_thread(ctx, thread_id, args),
        else: named(ctx, turn, thread_id, args)
    end
  end

  # The thread a read is of: the turn's own, unless `thread` names
  # another, which only a daily thread's turn may, and only a workspace
  # thread of the actor's athanor, archived or not. Anything else is not
  # found, so a read tells nothing of a thread it may not reach.
  defp target(_ctx, turn, nil), do: {:ok, turn.thread_id}
  defp target(_ctx, %{thread_id: own}, own), do: {:ok, own}

  defp target(ctx, turn, id) when is_binary(id) do
    actor = Context.actor(ctx)

    case Arca.ThreadStorage.get(actor, turn.thread_id) do
      {:ok, %{kind: "daily"}} ->
        case Arca.ThreadStorage.get(actor, id) do
          {:ok, %{kind: "workspace"}} -> {:ok, id}
          {:ok, _other_kind} -> {:error, {:not_found, "thread", id}}
          {:error, :not_found} -> {:error, {:not_found, "thread", id}}
          {:error, reason} -> {:error, turn_refusal(reason)}
        end

      {:ok, _not_daily} ->
        {:error,
         {:invalid_argument,
          "card.read names another thread only from a daily thread, and only a workspace thread"}}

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
      {:ok, page(entries, closed?, cursor, canvas)}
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
  The open turn a chain's call is the soul's own call of, for every call
  that writes or reads a thread's cards (`card.put`, `card.read`, and a
  post that names a card). The gate's marks come first: a page's call
  through the turn and a reagent's call are never the turn's
  (`Arca.TurnStorage.own_turn/3` reads them so). Then the holder that made
  the call must hold the turn, so a writer a takeover replaced writes
  nothing, and the turn must be the soul's.
  """
  @spec own_turn(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def own_turn(%Context{}, %{"called_by_page" => true}), do: {:error, :cards_not_a_turn}

  def own_turn(
        %Context{} = ctx,
        %{"root_execution_id" => root, "parent_execution_id" => root} = args
      )
      when is_binary(root) do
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
  defp page(entries, closed?, cursor, canvas) do
    entries
    |> Enum.filter(&listed?(&1.card, closed?))
    |> Enum.sort_by(&order(&1.card, closed?), if(closed?, do: :desc, else: :asc))
    |> Enum.drop_while(&(cursor != nil and not past?(order(&1.card, closed?), cursor, closed?)))
    |> fill(closed?, canvas, [])
  end

  defp fill([], _closed?, canvas, taken), do: answered(taken, nil, canvas)

  defp fill(_left, closed?, canvas, [{last, _item} | _] = taken)
       when length(taken) == @page_max,
       do: answered(taken, next(last, closed?), canvas)

  defp fill([entry | rest], closed?, canvas, taken) do
    with_it = [{entry, item(entry, closed?)} | taken]
    measured = answered(with_it, if(rest != [], do: next(entry, closed?)), canvas)

    case taken do
      [{last, _item} | _] ->
        if rendered(measured) > @page_bytes,
          do: answered(taken, next(last, closed?), canvas),
          else: fill(rest, closed?, canvas, with_it)

      [] ->
        fill(rest, closed?, canvas, with_it)
    end
  end

  # A page, the thread's canvas and the threads of the cards on it.
  defp answered(taken, next, canvas) do
    entries = Enum.reverse(taken)

    %{
      cards: Enum.map(entries, &elem(&1, 1)),
      next: next,
      canvas: canvas,
      read_threads: entries |> Enum.flat_map(&elem(&1, 0).threads) |> Enum.uniq() |> Enum.sort()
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

  defp act(%Context{frame_thread: nil} = ctx, acts) when is_list(acts) do
    acts
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, done} ->
      case person_act(ctx, entry) do
        {:ok, receipt} -> {:cont, {:ok, [receipt | done]}}
        {:error, reason} -> {:halt, {:error, {:entry, index, reason}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, %{acts: Enum.reverse(done)}}
      refused -> refused
    end
  end

  defp act(%Context{frame_thread: frame, frame_ref: %{} = ref} = ctx, acts)
       when is_binary(frame) and is_list(acts) do
    canvas = Prima.EntryRef.build("t", ref.publisher, ref.name, ref.version)

    with {:ok, thread_id} <- frame_lands(ctx, frame) do
      case Tape.send_cards(ctx, thread_id, %{
             frame: frame,
             canvas: canvas,
             acts: acts,
             person_id: ctx.user_id,
             origin: ctx.origin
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

  defp act(%Context{}, _acts), do: {:error, :card_by_unbound_frame}

  # Where a canvas's send lands: today's daily thread for the daily
  # binding, the bound workspace thread for its own.
  defp frame_lands(ctx, "daily") do
    case Aqua.Day.current(ctx) do
      {:ok, today} -> {:ok, today.id}
      {:error, reason} -> {:error, turn_refusal(reason)}
    end
  end

  defp frame_lands(_ctx, thread_id), do: {:ok, thread_id}

  # One act of the person's: their post where the act lands, handed to
  # that thread's runner as a person's message, worded as Aqua reads it.
  # Each carries its `client_id`, which names it when it is sent again:
  # a retry is answered before anything else is asked or made.
  defp person_act(ctx, %{"card" => card_id} = entry) do
    with {:ok, client_id} <- client_id(entry) do
      case Arca.Cards.retried(Context.actor(ctx), client_id, entry) do
        {:ok, nil} -> new_act(ctx, card_id, client_id, entry)
        {:ok, first_thread} -> first_receipt(ctx, card_id, first_thread, client_id)
        {:error, :client_id_reused} -> {:error, :client_id_reused}
        {:error, reason} -> {:error, turn_refusal(reason)}
      end
    end
  end

  # The `client_id` an act's row keeps, by which its retry finds it: a
  # message keeps none of whitespace alone (its cast reads one as empty),
  # so such an id is no act's.
  defp client_id(%{"client_id" => id}) when is_binary(id) do
    if String.trim(id) == "", do: no_client_id(), else: {:ok, id}
  end

  defp client_id(_entry), do: no_client_id()

  defp no_client_id,
    do:
      {:error,
       {:invalid_argument, "An act of yours carries its client_id, sent again with a retry"}}

  defp new_act(ctx, card_id, client_id, entry) do
    with {:ok, %{thread_id: thread_id, key: key, card: card}} <- person_card(ctx, card_id) do
      as_read = %{"key" => key, "title" => card.fields["title"]}
      text = Reader.act(Map.merge(said(entry, card), as_read))
      opts = [card: entry, payload: %{"card_as_read" => as_read}, client_id: client_id]

      case Runner.send_message(ctx, thread_id, text, opts) do
        {:ok, accepted} ->
          {:ok,
           %{
             card: card_id,
             message: accepted.message_id,
             turn: accepted.turn_id,
             replayed: accepted.replayed
           }}

        {:error, reason} ->
          {:error, refusal(reason, card_id)}
      end
    end
  end

  # The receipt of the act's first acceptance, wherever it landed.
  defp first_receipt(ctx, card_id, thread_id, client_id) do
    case Tape.accepted(ctx, thread_id, client_id) do
      {:ok, %{message: message, turn: turn}} ->
        {:ok, %{card: card_id, message: message.id, turn: turn && turn.id, replayed: true}}

      {:error, reason} ->
        {:error, turn_refusal(reason)}
    end
  end

  # The card an act names by its first row, the thread the act lands in,
  # and the card as named and read from there.
  defp person_card(ctx, card_id) do
    with {:ok, %{kind: "card", card_id: nil} = first} <- Tape.message(ctx, card_id),
         {:ok, %{kind: kind} = made_in} when kind in ["daily", "workspace"] <-
           Tape.thread(ctx, first.thread_id),
         {:ok, thread_id} <- act_lands(ctx, made_in),
         key = named(first, made_in, thread_id),
         {:ok, %{cards: [%{card: card}]}} <-
           Arca.Cards.read(Context.actor(ctx), thread_id, card: key, per_card: 0) do
      {:ok, %{thread_id: thread_id, key: key, card: card}}
    else
      {:error, reason} when reason in [:database_error, :instance_closed, :unavailable] ->
        {:error, turn_refusal(reason)}

      _no_card ->
        {:error, {:not_found, "card", card_id}}
    end
  end

  defp act_lands(ctx, %{kind: "daily"}) do
    with {:ok, today} <- Aqua.Day.current(ctx), do: {:ok, today.id}
  end

  defp act_lands(_ctx, %{id: id}), do: {:ok, id}

  # A card's key as named from the thread an act lands in: another day's
  # carries its day.
  defp named(first, %{id: id}, id), do: Prima.Card.key(first.seq)
  defp named(first, %{day: %Date{} = day}, _thread_id), do: Prima.Card.key(first.seq, day)

  # What the act says, as the line of the person's post: an answer's picks
  # in the card's words as it reads now. The row keeps the act as the
  # store judged it (`payload["card"]`), which is what Aqua reads.
  defp said(%{"act" => "answer"} = entry, card) do
    choices = List.wrap(card.fields["choices"])

    picked =
      case Prima.Card.parse_press(entry["press"]) do
        {:ok, {_card, _question, index}} -> [index]
        :error -> List.wrap(entry["picked"])
      end

    %{
      "act" => "answer",
      "labels" => for(index <- picked, label = Enum.at(choices, index), do: label),
      "words" => entry["words"]
    }
  end

  defp said(entry, _card), do: Map.take(entry, ["act", "set"])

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
  defp send_refusal(:unbound, _frame), do: :card_by_unbound_frame

  defp send_refusal(reason, frame)
       when reason in [:frame_mismatch, :not_a_room, :thread_not_found],
       do: {:not_found, "thread", frame}

  defp send_refusal(reason, _frame), do: turn_refusal(reason)

  # An entry's refusal, Arca's or the runner's, in the refusal table's
  # rows (`Prima.Refusal`); a reason the table holds passes as it is.
  defp refusal({:card, reason}, card), do: refusal(reason, card)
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

  defp refusal(:invalid_press, _card),
    do: {:invalid_argument, "That press is no choice the card gives"}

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
