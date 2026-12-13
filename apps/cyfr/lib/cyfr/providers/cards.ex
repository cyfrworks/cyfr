# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.Cards do
  @moduledoc """
  The stream `cards.changes` (`Prima.Manifest.Tincture.cards_stream/0`):
  the cards of the thread a canvas's frame is bound to, each with its
  `params` whole, its jobs and its files, and a fresh picture after each
  change commits. It declares no tool.

  ## Bound to one thread

  The stream is bound to the thread of the caller's frame opening
  (`bind: :thread`): the gate supplies it and refuses any other, and a
  frame bound to no thread is refused the stream
  (`Sanctum.Streams`). The subject is a workspace thread's id, a shared
  thread's id or `daily`. A workspace thread's binding reads that
  thread's cards, its jobs and their files; a shared thread's reads its
  cards through the seat of the frame's person (`Arca.Cards.read/3`),
  whatever they installed, with no job and no file, its own item's
  `at_work` empty and its `title` the thread's one name as that person
  reads it (`Sanctum.SharedThreads.get/3`); the daily binding reads the cards of every daily thread,
  the jobs handed from a daily thread, their files, and a summary of each
  workspace thread not archived, and never a card of a workspace or a
  shared thread.
  Its plain keys are those of the person's present daily thread, the one
  their daily chat writes to today, or of the newest daily thread while
  today has none. Each own thread's binding rides its own tenant topic
  (`Cyfr.Bus.cards/2`) and a shared thread's its instance row
  (`Cyfr.Bus.shared_thread_cards/1`), so what one thread publishes
  reaches no frame of another thread, athanor or CYFR.

  ## Items

  Every item carries `id`, `kind`, `revision` and `at`, and exactly the
  fields of its kind, keyed and valued as the wire carries them. A card's
  `revision` is the card's stored one, the `base` a change of it names;
  any other item's is its time (`Prima.Provider.Stream.stamped/2`).

  | `kind` | `id` | fields |
  |---|---|---|
  | `card` | its first row's id | `card_key`, `title`, `text`, `params` (whole), `card_kind`, `mark`, `stands`, `waits`, `asks`, `choices`, `question`, `answer`, `inside`, `after`, `order`, `done`, `of`, `jobs_more`, `files_more`, `made_at`, `closed_at` |
  | `job` | the request's id | `card`, `member`, `title` (null for a request with none), `status`, `asked_at`, `delivered_at`, `ended_at` |
  | `file` | `<post id>/<stored name>` | `card`, `post`, `stored_name`, `name`, `media_type`, `size` |
  | `thread` | the thread's id, or the binding's subject for its own | `title`, `status`, `done`, `of`, `at_work`; the binding's own item also `open_more`, `closed_more`, `jobs_more`, `threads_more` |
  | `reset` | the binding's subject | none |

  A card's `order` is its rank by its first row (made, then its `seq`)
  over every card the binding reaches, sent or not: a card's own, it
  stays when another card changes. `question` is the identity of the
  question as the card reads now (`Prima.Card.question/1`), which an
  answer names, and `answer` the labels picked, the words and when. A card's `done` and `of` count the tasks inside it at every level
  (`Prima.Card.fold_set/1`), nil for a card that counts none; a thread's
  count the tasks the binding reaches that are visible. A workspace
  thread's own item and its summary on the daily binding are one
  function's answer (`summary/2`).

  ## Windows

  | what | the window | its rest, counted on |
  |---|---|---|
  | open cards that are visible | 200: those that wait first, then the most recently changed | the own item's `open_more` |
  | closed cards that are visible | the 50 closed most recently; on the daily binding, of those closed today in the person's zone | `closed_more` |
  | a card's jobs, a card's files | its 20 newest | the card's `jobs_more`, `files_more` |
  | jobs that name no card | the 50 newest | the own item's `jobs_more` |
  | on the daily binding, workspace threads not archived | 50: those that need the person first, then the newest activity | `threads_more` |

  The own item is always sent, and a hidden or dismissed card never is.
  A thread's `at_work` names the members at work among the 50 newest
  jobs of each card and the 50 newest that name none.

  ## Told as a reset

  Each write that moves what a thread's binding shows is announced after
  its commit (`[:cyfr, :arca, :card, :changed]`), and the bridge
  (`Cyfr.TelemetryBridge`) puts a `reset` on the thread's binding and on
  the daily binding, reading nothing. A frame answers a `reset` with a
  fresh picture (the delivery contract's reread), so what a canvas holds
  is always a picture as it was read: a window's edge, a count, a hidden
  card and a card's key are read, never worked out from a write.
  """

  @behaviour Prima.Provider

  alias Arca.ThreadStorage, as: Threads
  alias Prima.Canvas.Shape
  alias Sanctum.Context

  # A day: the longest a grant on the stream lives.
  @deadline_bound 86_400
  # Fifteen minutes: how long a picture stands before it is read again;
  # a card closed yesterday leaves the daily picture by then.
  @stale_after 900

  @open_window 200
  @closed_window 50
  @per_card 20
  @jobs_window 50
  @threads_window 50
  # What a thread's read holds of each list: a card's 50 newest jobs and
  # files and the 50 newest jobs that name none, which `at_work` reads and
  # the windows above are taken from.
  @read [per_card: 50, jobs: @jobs_window]

  @daily "daily"
  @kinds ~w(card job file thread reset)
  @fields ~w(kind id card_key title text params card_kind mark stands waits asks choices
             question answer inside after order done of jobs_more files_more made_at
             closed_at card member status asked_at delivered_at ended_at post stored_name name
             media_type size at_work open_more closed_more threads_more)

  @typedoc "One item of the stream, atom-keyed, with exactly its kind's fields."
  @type item :: %{
          required(:id) => String.t(),
          required(:kind) => String.t(),
          optional(atom()) => term()
        }

  @impl true
  def service, do: "cyfr"

  @impl true
  def tools, do: []

  @impl true
  def handle(tool, _ctx, _args), do: {:error, {:not_found, "Tool", tool}}

  @doc "The stream `cards.changes` (the moduledoc's)."
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: Prima.Manifest.Tincture.cards_stream(),
        topic: :cards,
        projection: @fields ++ Prima.Provider.Stream.delivery_fields(),
        subject: ~S"\A[A-Za-z0-9_-]{1,128}\z",
        bind: :thread,
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(shape()),
        reads:
          "reads the cards of the thread it draws, with their words, their jobs and their " <>
            "files; on the daily thread also each workspace thread's title and how it stands",
        refresh: {__MODULE__, :picture},
        key: "id",
        reread: ["reset"],
        stale_after: @stale_after
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # The picture
  # ---------------------------------------------------------------------------

  @doc """
  The refresh of `cards.changes`: the picture of the binding `subject`,
  which the gate supplied from the caller's frame, each item stamped
  with its own time. A thread the caller's athanor does not hold reads
  `{:error, :not_found}`.
  """
  @spec picture(Context.t(), String.t()) :: {:ok, [item()]} | {:error, term()}
  def picture(%Context{athanor_id: athanor_id} = ctx, subject)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(subject) do
    actor = Context.actor(ctx)
    now = DateTime.utc_now()

    with {:ok, items} <- items(actor, subject, today(actor, now)) do
      {:ok, Enum.map(items, &Prima.Provider.Stream.stamped(&1, now))}
    end
  end

  def picture(%Context{}, _subject), do: {:error, :no_athanor}

  # Which day is today for the athanor's person (`Cyfr.Day`), and whose
  # date a card's closing is read as.
  defp today(actor, now) do
    person =
      case Cyfr.Providers.Threads.person(actor) do
        {:ok, person} -> person
        _none -> nil
      end

    %{instance: actor.instance, person: person, date: Cyfr.Day.date(actor.instance, person, now)}
  end

  defp items(actor, @daily, today) do
    with {:ok, daily} <- present_daily(actor, today),
         {:ok, {summaries, threads_more}} <- summaries(actor) do
      own = %{threads_more: threads_more}

      case daily do
        nil ->
          {:ok, [empty_daily(today, own) | summaries]}

        thread ->
          with {:ok, items} <- thread_items(actor, thread, today, own),
               do: {:ok, items ++ summaries}
      end
    end
  end

  defp items(actor, subject, today) do
    case Threads.get(actor, subject) do
      {:ok, %{kind: "workspace"} = thread} -> thread_items(actor, thread, today, %{})
      {:ok, _other} -> {:error, :not_found}
      {:error, :not_found} -> shared_items(actor, subject, today)
      {:error, _} = unread -> unread
    end
  end

  # A shared thread's binding: its cards read on the platform's side
  # through the frame's person's seat, the thread beside them under its
  # one name as that person reads it; any other id is not found.
  defp shared_items(actor, subject, today) do
    platform = Prima.Actor.system(actor.instance)

    with {:ok, %{thread: thread} = read} <-
           Arca.Cards.read(platform, subject, [user: actor.user_id] ++ @read),
         {:ok, %{name: name}} <- Sanctum.SharedThreads.get(actor.instance, actor.user_id, subject),
         do: {:ok, built(%{thread | title: name}, read, today, %{})}
  end

  # The daily thread the person's daily chat writes to today, or the
  # newest daily thread while today has none.
  defp present_daily(actor, today) do
    case Threads.day(actor, today.date) do
      {:ok, thread} -> {:ok, thread}
      {:error, :not_found} -> newest_daily(actor)
      {:error, _} = unread -> unread
    end
  end

  defp newest_daily(actor) do
    case Threads.list(actor, kind: "daily", limit: 1) do
      [thread] -> {:ok, thread}
      [] -> {:ok, nil}
      {:error, _} = unread -> unread
    end
  end

  defp empty_daily(today, own) do
    @daily
    |> own_item(Date.to_iso8601(today.date), nil, %{done: 0, of: 0, at_work: []})
    |> Map.merge(%{open_more: 0, closed_more: 0, jobs_more: 0, at: DateTime.utc_now()})
    |> Map.merge(own)
  end

  # Every item a thread's binding sends: the own item, the cards in their
  # windows, their jobs and files, and the jobs naming no card. `extra`
  # holds the own item's counts the thread's read does not give.
  defp thread_items(actor, thread, today, extra) do
    with {:ok, read} <- Arca.Cards.read(actor, thread.id, @read),
         do: {:ok, built(thread, read, today, extra)}
  end

  defp built(thread, read, today, extra) do
    daily? = thread.kind == "daily"
    visible = for %{card: card} = entry <- read.cards, visible?(card), do: entry

    open =
      visible
      |> Enum.filter(&(&1.card.stands == "open"))
      |> Enum.sort_by(&{not &1.card.waits, -micro(&1.card.changed_at), &1.card.id})

    closed =
      visible
      |> Enum.filter(&(&1.card.stands in ["done", "dropped"]))
      |> Enum.filter(&(not daily? or closed_on?(&1.card, today)))
      |> Enum.sort_by(&{-micro(&1.card.closed_at), &1.card.id})

    {open_sent, open_rest} = Enum.split(open, @open_window)
    {closed_sent, closed_rest} = Enum.split(closed, @closed_window)
    sent = open_sent ++ closed_sent
    orders = orders(read.cards)

    own =
      if daily? do
        @daily
        |> own_item(Date.to_iso8601(today.date), nil, standing(open ++ closed, read))
        |> Map.put(:at, thread.last_message_at || thread.inserted_at)
      else
        summary(thread, read)
      end
      |> Map.merge(%{
        open_more: length(open_rest),
        closed_more: length(closed_rest),
        jobs_more: read.jobs_more,
        threads_more: nil
      })
      |> Map.merge(extra)

    cards = Enum.map(sent, &card_item(&1, orders[&1.card.id]))
    jobs = Enum.flat_map(sent, &per_card(&1, :jobs, fn job -> job_item(job, &1.card.id) end))

    files =
      Enum.flat_map(sent, &per_card(&1, :files, fn file -> file_item(file, &1.card.id) end))

    [own | cards] ++ jobs ++ Enum.map(read.jobs, &job_item(&1, nil)) ++ files
  end

  # A card's newest jobs or files, those its window sends.
  defp per_card(entry, list, item),
    do: entry |> Map.fetch!(list) |> Enum.take(@per_card) |> Enum.map(item)

  # The rest of a card's jobs or files: those its read held past the
  # window and those it did not read.
  defp more(entry, list, read_more),
    do: max(length(Map.fetch!(entry, list)) - @per_card, 0) + Map.fetch!(entry, read_more)

  # A workspace thread as it stands, read from its thread's read: its own
  # item's on its binding, its summary on the daily binding.
  defp summary(thread, read) do
    visible = for %{card: card} = entry <- read.cards, visible?(card), do: entry

    thread.id
    |> own_item(thread.title, thread.workspace_state, standing(visible, read))
    |> Map.put(:at, thread.last_message_at || thread.inserted_at)
  end

  # The tasks of `entries` all but the dropped, those marked done, and
  # the members at work on any job of the read.
  defp standing(entries, read) do
    tasks =
      for %{card: card} <- entries,
          card.fields["kind"] == "task",
          card.stands != "dropped",
          do: card

    at_work =
      (Enum.flat_map(read.cards, & &1.jobs) ++ read.jobs)
      |> Enum.filter(&(&1.state == "at work"))
      |> Enum.map(& &1.member)
      |> Enum.uniq()
      |> Enum.sort()

    %{done: Enum.count(tasks, &(&1.stands == "done")), of: length(tasks), at_work: at_work}
  end

  defp visible?(card), do: not card.hidden and card.stands != "dismissed"

  defp closed_on?(%{closed_at: %DateTime{} = at}, today),
    do: Cyfr.Day.date(today.instance, today.person, at) == today.date

  defp closed_on?(_card, _today), do: false

  # A card's order: its rank by its first row, over every card reached.
  defp orders(entries) do
    entries
    |> Enum.map(& &1.card)
    |> Enum.sort_by(&{micro(&1.made_at), &1.seq || 0, &1.id})
    |> Enum.with_index()
    |> Map.new(fn {card, index} -> {card.id, index} end)
  end

  defp micro(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  # The workspace threads not archived, those that need the person first,
  # then the newest activity: the window's summaries and how many more.
  defp summaries(actor) do
    case Threads.list(actor, kind: "workspace", archived: false, limit: :none) do
      rows when is_list(rows) ->
        {shown, rest} =
          rows
          |> Enum.sort_by(
            &{&1.workspace_state != "needs_you", -micro(&1.last_message_at || &1.inserted_at),
             &1.id}
          )
          |> Enum.split(@threads_window)

        with {:ok, summaries} <- summarized(actor, shown), do: {:ok, {summaries, length(rest)}}

      {:error, _} = unread ->
        unread
    end
  end

  defp summarized(actor, threads) do
    Enum.reduce_while(threads, {:ok, []}, fn thread, {:ok, acc} ->
      case Arca.Cards.read(actor, thread.id, @read) do
        {:ok, read} -> {:cont, {:ok, [summary(thread, read) | acc]}}
        {:error, _} = unread -> {:halt, unread}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      unread -> unread
    end
  end

  # ---------------------------------------------------------------------------
  # Items
  # ---------------------------------------------------------------------------

  defp own_item(id, title, state, standing) do
    Map.merge(%{kind: "thread", id: id, title: title, status: state}, standing)
  end

  defp card_item(%{card: card, key: key} = entry, order) do
    fields = card.fields
    asks = fields["asks"]

    %{
      kind: "card",
      id: card.id,
      # The stored revision a change names as its base, never the time
      # `Prima.Provider.Stream.stamped/2` puts where an item carries none.
      revision: card.revision,
      at: card.changed_at,
      card_key: key,
      title: fields["title"],
      text: fields["text"] || "",
      params: fields["params"],
      card_kind: fields["kind"],
      mark: fields["mark"] || "open",
      stands: card.stands,
      waits: card.waits,
      asks: asks,
      choices: if(asks in ["one", "many"], do: fields["choices"]),
      question: if(asks, do: Prima.Card.question(card)),
      answer: answer(card.answer),
      inside: fields["inside"],
      after: fields["after"] || [],
      order: order,
      done: if(card.of > 0, do: card.done),
      of: if(card.of > 0, do: card.of),
      jobs_more: more(entry, :jobs, :jobs_more),
      files_more: more(entry, :files, :files_more),
      made_at: card.made_at,
      closed_at: card.closed_at
    }
  end

  defp answer(nil), do: nil

  defp answer(answer),
    do: %{"picked" => answer.labels, "words" => answer[:words], "at" => answer.at}

  defp job_item(job, card) do
    %{
      kind: "job",
      id: job.id,
      at:
        Enum.max(
          [job.asked_at, job.delivered_at, job.ended_at] |> Enum.reject(&is_nil/1),
          DateTime
        ),
      card: card,
      member: job.member,
      title: job.title,
      status: job.state,
      asked_at: job.asked_at,
      delivered_at: job.delivered_at,
      ended_at: job.ended_at
    }
  end

  defp file_item(file, card) do
    %{
      kind: "file",
      id: file.post <> "/" <> file.stored_name,
      at: file.at,
      card: card,
      post: file.post,
      stored_name: file.stored_name,
      name: file.name,
      media_type: file.media_type,
      size: file.size
    }
  end

  # ---------------------------------------------------------------------------
  # The shape
  # ---------------------------------------------------------------------------

  defp shape do
    time = %{"type" => "time", "nullable" => true}
    whole = %{"type" => "integer", "nullable" => true}
    text = %{"type" => "string", "max" => 4096, "nullable" => true}
    line = %{"type" => "string", "nullable" => true}
    ids = %{"type" => "list", "of" => %{"type" => "string"}, "max" => 1000, "nullable" => true}

    normalized(%{
      "type" => "object",
      "fields" => %{
        "id" => %{"type" => "string"},
        "kind" => %{"type" => "enum", "values" => @kinds},
        "card_key" => line,
        "title" => text,
        "text" => text,
        "params" => %{"type" => "json", "nullable" => true},
        "card_kind" => line,
        "mark" => line,
        "stands" => line,
        "waits" => %{"type" => "boolean", "nullable" => true},
        "asks" => line,
        "choices" => ids,
        "question" => line,
        "answer" => %{
          "type" => "object",
          "nullable" => true,
          "fields" => %{
            "picked" => %{"type" => "list", "of" => %{"type" => "string"}},
            "words" => %{
              "type" => "string",
              "max" => Prima.Card.words_max(),
              "nullable" => true
            },
            "at" => %{"type" => "time"}
          },
          "required" => ["picked", "words", "at"]
        },
        "inside" => line,
        "after" => ids,
        "order" => whole,
        "done" => whole,
        "of" => whole,
        "jobs_more" => whole,
        "files_more" => whole,
        "made_at" => time,
        "closed_at" => time,
        "card" => line,
        "member" => line,
        "status" => line,
        "asked_at" => time,
        "delivered_at" => time,
        "ended_at" => time,
        "post" => line,
        "stored_name" => line,
        "name" => line,
        "media_type" => line,
        "size" => whole,
        "at_work" => ids,
        "open_more" => whole,
        "closed_more" => whole,
        "threads_more" => whole
      },
      "required" => ["id", "kind"]
    })
  end

  # Declared in the normalized form the stream table keeps
  # (`Prima.Provider.Stream.valid?/1`).
  defp normalized(shape) do
    {:ok, normalized} = Shape.validate(shape)
    normalized
  end
end
