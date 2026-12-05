# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.Cards do
  @moduledoc """
  The stream `cards.changes` (`Prima.Manifest.Tincture.cards_stream/0`):
  the cards of the thread a canvas's frame is bound to, each with its
  `params` whole, its jobs and its files, and each change as it commits.
  It declares no tool.

  ## Bound to one thread

  The stream is bound to the thread of the caller's frame opening
  (`bind: :thread`): the gate supplies it and refuses any other, and a
  frame bound to no thread is refused the stream
  (`Sanctum.Streams`). The subject is a workspace thread's id or `daily`.
  A workspace thread's binding reads that thread's cards, its jobs and
  their files; the daily binding reads the cards of every daily thread,
  the jobs handed from a daily thread, their files, and a summary of each
  workspace thread not archived, and never a card of a workspace thread.
  Each binding rides its own tenant topic (`Cyfr.Bus.cards/2`), so what
  one thread publishes reaches no frame of another thread, athanor or
  CYFR.

  ## Items

  Every item carries `id`, `kind`, `revision` and `at`, and exactly the
  fields of its kind:

  | `kind` | `id` | fields |
  |---|---|---|
  | `card` | its first row's id | `card_key`, `title`, `text`, `params` (whole), `card_kind`, `mark`, `stands`, `waits`, `asks`, `choices`, `question`, `press`, `answer`, `inside`, `after`, `order`, `done`, `of`, `jobs_more`, `files_more`, `made_at`, `closed_at` |
  | `job` | the request's id | `card`, `member`, `title`, `status`, `asked_at`, `delivered_at`, `ended_at` |
  | `file` | `<post id>/<stored name>` | `card`, `post`, `stored_name`, `name`, `media_type`, `size` |
  | `thread` | the thread's id, or the binding's subject for its own | `title`, `status`, `done`, `of`, `at_work`; the binding's own item also `open_more`, `closed_more`, `jobs_more`, `threads_more` |
  | `removed` | the item's id | none |
  | `reset` | the binding's subject | none |

  A card's `order` is its rank by its first row (made, then its `seq`)
  over every card the binding reaches, sent or not: a card's own, it
  stays when another card changes. `press` holds one value a choice for
  a card that asks `one`, and `answer` the labels picked, the words and
  when. A card's `done` and `of` count the tasks inside it at every level
  (`Prima.Card.fold_set/1`), nil for a card that counts none; a thread's
  count the tasks the binding reaches that are visible.

  ## Windows

  | what | the window | its rest, counted on |
  |---|---|---|
  | open cards that are visible | 200: those that wait first, then the most recently changed | the own item's `open_more` |
  | closed cards that are visible | the 50 closed most recently; on the daily binding, of those closed today in the person's zone | `closed_more` |
  | a card's jobs, a card's files | its 20 newest | the card's `jobs_more`, `files_more` |
  | jobs that name no card | the 50 newest | the own item's `jobs_more` |
  | on the daily binding, workspace threads not archived | 50: those that need the person first, then the newest activity | `threads_more` |

  The own item is always sent, and a hidden or dismissed card never is.

  ## Changes

  Each write that moves a card, a job, a post's files, a thread's
  summary or a thread's being is announced once after its commit
  (`[:cyfr, :arca, :card, :changed]`, which names them by id), and the
  bridge (`Cyfr.TelemetryBridge`) hands it to `changes/2`, which reads
  each binding the write touches as it now stands and answers what to
  send there: each item named that is in its window, `removed` for each
  that is not, and the cards inside a card dismissed or moved, which it
  may have hidden; every card a named card sits inside, whose counts may
  have moved; and, where a named item is in a window that holds more than
  it shows, `removed` for the item just outside, which it displaced, or,
  where a named card left such a window, the item now last inside it,
  which took its place, with the item that carries the count. The
  thread's summary goes where the announcement says it moved, as the
  bound thread's own item on its binding and as its summary on the daily
  binding under one revision. A daily thread's deletion sends `reset` on
  the daily binding, and a workspace thread's `removed` for its summary.
  A change's items are stamped with the time it is read and revisions
  that rise in the order they are sent; a picture's items carry their
  own times, each its revision.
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

  @daily "daily"
  @kinds Enum.map(Cyfr.Bus.Cards.kinds(), &Atom.to_string/1)
  # The payload's fields (`Cyfr.Bus.Cards`), every kind's among them.
  @fields ["kind" | Enum.map(Cyfr.Bus.Cards.fields(), &Atom.to_string/1)]

  @typedoc "One item of the stream, atom-keyed, with exactly its kind's fields."
  @type item :: %{
          required(:id) => String.t(),
          required(:kind) => atom(),
          optional(atom()) => term()
        }

  @typedoc "What one announcement names (`[:cyfr, :arca, :card, :changed]`'s metadata)."
  @type announced :: %{
          required(:thread_id) => String.t(),
          optional(:cards) => [String.t()],
          optional(:jobs) => [String.t()],
          optional(:posts) => [String.t()],
          optional(:summary) => boolean(),
          optional(:deleted) => String.t() | nil,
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
        removal: "removed",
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

    with {:ok, view} <- view(actor, subject, today(actor, DateTime.utc_now())) do
      {:ok, Enum.map(sent(view), &Prima.Provider.Stream.stamped(&1, DateTime.utc_now()))}
    end
  end

  def picture(%Context{}, _subject), do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------
  # Changes
  # ---------------------------------------------------------------------------

  @doc """
  What one announcement sends, binding by binding: `[{subject, items}]`
  in the order to send them, the items stamped with the time it is read
  and revisions rising in that order, one item sent on two bindings under
  one revision. Read in `actor`'s athanor, whose person's zone says which
  day is today.
  """
  @spec changes(Prima.Actor.t(), announced()) ::
          {:ok, [{String.t(), [item()]}]} | {:error, term()}
  def changes(%Prima.Actor{} = actor, %{thread_id: thread_id} = announced)
      when is_binary(thread_id) do
    now = DateTime.utc_now()

    with {:ok, sends} <- sends(actor, announced, now) do
      {:ok, stamp(sends, now)}
    end
  end

  defp sends(_actor, %{deleted: "daily"}, _now), do: {:ok, [{@daily, [gone(:reset, @daily)]}]}

  defp sends(actor, %{deleted: "workspace", thread_id: thread_id}, now) do
    with {:ok, daily} <- view(actor, @daily, today(actor, now)) do
      {:ok, [{@daily, summary_moves(daily, thread_id)}]}
    end
  end

  defp sends(actor, %{thread_id: thread_id} = announced, now) do
    with {:ok, thread} <- Threads.get(actor, thread_id) do
      sends_for(actor, thread, announced, now)
    else
      {:error, :not_found} -> {:ok, []}
      {:error, _} = unread -> unread
    end
  end

  defp sends_for(actor, %{kind: "daily"}, announced, now) do
    with {:ok, daily} <- view(actor, @daily, today(actor, now)) do
      {:ok, [{@daily, moves(daily, announced)}]}
    end
  end

  defp sends_for(actor, %{kind: "workspace", id: id}, announced, now) do
    with {:ok, own} <- view(actor, id, today(actor, now)),
         {:ok, daily} <- summary_view(actor, announced, now) do
      own_items = moves(own, announced)
      daily_items = if daily, do: summary_moves(daily, id), else: []
      {:ok, [{id, own_items}, {@daily, daily_items}]}
    end
  end

  defp sends_for(_actor, _thread, _announced, _now), do: {:ok, []}

  # The daily binding hears a workspace thread only through its summary.
  defp summary_view(actor, announced, now) do
    if Map.get(announced, :summary) == true,
      do: view(actor, @daily, today(actor, now)),
      else: {:ok, nil}
  end

  # What a binding is sent for one announcement, in order: the files, the
  # jobs, the cards, each window's displaced and entering items, then
  # the own item when its summary or a count moved.
  defp moves(view, announced) do
    cards = Map.get(announced, :cards, [])
    jobs = Map.get(announced, :jobs, [])
    posts = Map.get(announced, :posts, [])

    {file_items, file_cards} = file_moves(view, posts)
    {job_items, job_cards, jobs_count?} = job_moves(view, jobs)
    {card_items, window_count?} = card_moves(view, cards, file_cards ++ job_cards)

    own? =
      Map.get(announced, :summary) == true or window_count? or jobs_count?

    items = file_items ++ job_items ++ card_items
    if own?, do: items ++ [view.own], else: items
  end

  defp file_moves(view, posts) do
    posts = MapSet.new(posts)

    Enum.reduce(view.files, {[], []}, fn {card, %{shown: shown, rest: rest}}, {items, cards} ->
      case Enum.filter(shown, &MapSet.member?(posts, &1.post)) do
        [] ->
          {items, cards}

        new ->
          displaced = rest |> Enum.take(length(new)) |> Enum.map(&gone(:removed, &1.id))
          {items ++ new ++ displaced, if(rest == [], do: cards, else: [card | cards])}
      end
    end)
  end

  defp job_moves(view, ids) do
    Enum.reduce(ids, {[], [], false}, fn id, {items, cards, count?} ->
      case job_place(view, id) do
        {:card, card, job, rest} ->
          displaced = if rest == [], do: [], else: [gone(:removed, hd(rest).id)]
          {items ++ [job | displaced], if(rest == [], do: cards, else: [card | cards]), count?}

        {:thread, job, rest} ->
          displaced = if rest == [], do: [], else: [gone(:removed, hd(rest).id)]
          {items ++ [job | displaced], cards, count? or rest != []}

        :none ->
          {items ++ [gone(:removed, id)], cards, count?}
      end
    end)
  end

  defp job_place(view, id) do
    on_card =
      Enum.find_value(view.card_jobs, fn {card, %{shown: shown, rest: rest}} ->
        case Enum.find(shown, &(&1.id == id)) do
          nil -> nil
          job -> {:card, card, job, rest}
        end
      end)

    cond do
      on_card -> on_card
      job = Enum.find(view.jobs.shown, &(&1.id == id)) -> {:thread, job, view.jobs.rest}
      true -> :none
    end
  end

  # The cards named, the cards a dismissal or a move may have hidden or
  # shown (every card inside them), every card a named card sits inside,
  # and the cards whose window counts moved; then each window's boundary.
  defp card_moves(view, named, counted) do
    deep = Enum.flat_map(named, &inside_of(view, &1))
    touched = Enum.uniq(named ++ deep)
    above = touched |> Enum.flat_map(&above(view, &1)) |> Enum.uniq()
    wanted = Enum.uniq(touched ++ above ++ counted)

    items = Enum.map(wanted, &Map.get_lazy(view.sent_cards, &1, fn -> gone(:removed, &1) end))

    {bounds, count?} = boundaries(view, touched)
    {items ++ bounds, count?}
  end

  # Where a named card is inside a window that holds more than it shows,
  # it may have displaced the first card outside it; where a named card
  # is outside a full window, the window's last card may have taken its
  # place, the rest outside it now empty or not.
  defp boundaries(view, touched) do
    Enum.reduce([open: @open_window, closed: @closed_window], {[], false}, fn {window, size},
                                                                              {items, count?} ->
      %{shown: shown, rest: rest} = Map.fetch!(view.windows, window)
      shown_ids = Enum.map(shown, & &1.id)
      entered = if rest == [], do: 0, else: Enum.count(touched, &(&1 in shown_ids))

      left =
        if length(shown) < size,
          do: 0,
          else: Enum.count(touched, &(&1 not in shown_ids and Map.has_key?(view.cards, &1)))

      displaced = rest |> Enum.take(entered) |> Enum.map(&gone(:removed, &1.id))

      taken =
        shown
        |> Enum.take(-left)
        |> Enum.reject(&(&1.id in touched))
        |> Enum.map(&Map.fetch!(view.sent_cards, &1.id))

      {items ++ displaced ++ taken, count? or entered + left > 0}
    end)
  end

  # Every card inside `id` at every level, by `inside`.
  defp inside_of(view, id) do
    children = Map.get(view.children, id, [])
    children ++ Enum.flat_map(children, &inside_of(view, &1))
  end

  # Every card `id` sits inside, nearest first.
  defp above(view, id) do
    case view.cards |> Map.get(id) |> parent() do
      nil -> []
      parent -> [parent | above(view, parent)]
    end
  end

  defp parent(nil), do: nil
  defp parent(card), do: card.fields["inside"]

  # The daily binding's summary of a workspace thread: the summary while
  # it is in the window, `removed` otherwise, and the window's boundary.
  defp summary_moves(daily, thread_id) do
    %{shown: shown, rest: rest} = daily.threads

    case Enum.find(shown, &(&1.id == thread_id)) do
      nil ->
        taken = if rest == [], do: [], else: Enum.take(shown, -1)
        [gone(:removed, thread_id) | taken] ++ if(rest == [], do: [], else: [daily.own])

      summary ->
        displaced = if rest == [], do: [], else: [gone(:removed, hd(rest).id), daily.own]
        [summary | displaced]
    end
  end

  # Revisions rise in the order the items are sent, across the bindings;
  # an item sent on two bindings (a workspace thread's own item and its
  # summary) keeps one.
  defp stamp(sends, now) do
    base = Prima.Provider.Stream.revision(now)

    {stamped, _revisions} =
      Enum.map_reduce(sends, %{}, fn {subject, items}, revisions ->
        {items, revisions} =
          Enum.map_reduce(items, revisions, fn item, revisions ->
            key = {item.kind, item.id}

            revision =
              Map.get_lazy(revisions, key, fn -> base + map_size(revisions) end)

            {Map.merge(item, %{at: now, revision: revision}), Map.put(revisions, key, revision)}
          end)

        {{subject, items}, revisions}
      end)

    stamped
  end

  # Which day is today for the athanor's person, as `Aqua.Day.today/1`
  # reads it: the date now in their stored zone, or in UTC for none or
  # one the zone database does not know; with the zone, in which a card's
  # closing is dated.
  defp today(actor, now) do
    zone =
      with {:ok, person} <- Cyfr.Providers.Threads.person(actor),
           {:ok, user} <- Sanctum.Tenancy.Users.get(actor.instance, person),
           zone when is_binary(zone) <- Sanctum.Tenancy.Users.prefs(user)["time_zone"],
           {:ok, _local} <- DateTime.shift_zone(now, zone, Tz.TimeZoneDatabase) do
        zone
      else
        _none -> "Etc/UTC"
      end

    %{date: local_date(now, zone), zone: zone}
  end

  defp local_date(at, zone) do
    case DateTime.shift_zone(at, zone, Tz.TimeZoneDatabase) do
      {:ok, local} -> DateTime.to_date(local)
      {:error, _unknown} -> DateTime.to_date(at)
    end
  end

  # ---------------------------------------------------------------------------
  # A binding as it stands
  # ---------------------------------------------------------------------------

  # Everything a binding reads, once: its cards and their windows, the
  # jobs and files of each card sent, the jobs naming no card, the own
  # item, and on the daily binding the summaries.
  defp view(actor, @daily, today) do
    with {:ok, daily} <- newest_daily(actor) do
      case daily do
        nil -> empty_daily(actor, today)
        thread -> read_view(actor, thread, @daily, today)
      end
    end
  end

  defp view(actor, subject, today) do
    case Threads.get(actor, subject) do
      {:ok, %{kind: "workspace"} = thread} -> read_view(actor, thread, subject, today)
      {:ok, _other} -> {:error, :not_found}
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

  defp empty_daily(actor, today) do
    with {:ok, threads} <- summaries(actor) do
      own =
        own_item(@daily, Date.to_iso8601(today.date), nil, {0, 0}, [], %{
          open_more: 0,
          closed_more: 0,
          jobs_more: 0,
          threads_more: length(threads.rest)
        })
        |> Map.put(:at, DateTime.utc_now())

      {:ok, empty_view(own, threads)}
    end
  end

  defp empty_view(own, threads) do
    %{
      own: own,
      cards: %{},
      children: %{},
      sent_cards: %{},
      windows: %{open: %{shown: [], rest: []}, closed: %{shown: [], rest: []}},
      card_jobs: %{},
      files: %{},
      jobs: %{shown: [], rest: []},
      threads: threads
    }
  end

  defp read_view(actor, thread, subject, today) do
    daily? = subject == @daily

    with {:ok, read} <-
           Arca.Cards.read(actor, thread.id, per_card: @per_card + 1, jobs: @jobs_window + 1),
         {:ok, threads} <- if(daily?, do: summaries(actor), else: {:ok, nil}) do
      entries = Map.new(read.cards, &{&1.card.id, &1})
      cards = Map.new(entries, fn {id, entry} -> {id, entry.card} end)
      visible = for {id, card} <- cards, visible?(card), into: %{}, do: {id, card}

      open =
        visible
        |> Map.values()
        |> Enum.filter(&(&1.stands == "open"))
        |> Enum.sort_by(&{not &1.waits, -micro(&1.changed_at), &1.id})

      closed =
        visible
        |> Map.values()
        |> Enum.filter(&(&1.stands in ["done", "dropped"]))
        |> Enum.filter(&(not daily? or closed_on?(&1, today)))
        |> Enum.sort_by(&{-micro(&1.closed_at), &1.id})

      windows = %{open: window(open, @open_window), closed: window(closed, @closed_window)}
      orders = orders(cards)
      sent_ids = Enum.map(windows.open.shown ++ windows.closed.shown, & &1.id)

      card_jobs =
        Map.new(sent_ids, fn id ->
          {id, entries[id].jobs |> Enum.map(&job_item(&1, id)) |> window(@per_card)}
        end)

      card_files =
        Map.new(sent_ids, fn id ->
          {id, entries[id].files |> Enum.map(&file_item(&1, id)) |> window(@per_card)}
        end)

      sent_cards =
        Map.new(sent_ids, fn id ->
          entry = entries[id]

          {id,
           card_item(entry, orders[id], %{
             jobs_more: length(card_jobs[id].rest) + entry.jobs_more,
             files_more: length(card_files[id].rest) + entry.files_more
           })}
        end)

      jobs = read.jobs |> Enum.map(&job_item(&1, nil)) |> window(@jobs_window)
      jobs_more = length(jobs.rest) + read.jobs_more

      at_work =
        (Enum.flat_map(read.cards, & &1.jobs) ++ read.jobs)
        |> at_work()

      own =
        own_item(
          subject,
          if(daily?, do: Date.to_iso8601(today.date), else: thread.title),
          if(daily?, do: nil, else: thread.workspace_state),
          tasks(if(daily?, do: open ++ closed, else: Map.values(visible))),
          at_work,
          %{
            open_more: length(windows.open.rest),
            closed_more: length(windows.closed.rest),
            jobs_more: jobs_more,
            threads_more: if(daily?, do: length(threads.rest))
          }
        )
        |> Map.put(:at, thread.last_message_at || thread.inserted_at)

      {:ok,
       %{
         own: own,
         cards: cards,
         children: children(cards),
         sent_cards: sent_cards,
         windows: windows,
         card_jobs: card_jobs,
         files: card_files,
         jobs: jobs,
         threads: threads
       }}
    end
  end

  # Every item the picture sends: the own item, the cards in their
  # windows, their jobs and files, the jobs naming no card and, on the
  # daily binding, the summaries.
  defp sent(view) do
    cards =
      Enum.map(view.windows.open.shown ++ view.windows.closed.shown, &view.sent_cards[&1.id])

    ids = Enum.map(cards, & &1.id)
    jobs = Enum.flat_map(ids, &view.card_jobs[&1].shown) ++ view.jobs.shown
    files = Enum.flat_map(ids, &view.files[&1].shown)
    summaries = if view.threads, do: view.threads.shown, else: []
    [view.own | cards] ++ jobs ++ files ++ summaries
  end

  defp window(items, size) do
    {shown, rest} = Enum.split(items, size)
    %{shown: shown, rest: rest}
  end

  defp visible?(card), do: not card.hidden and card.stands != "dismissed"

  defp closed_on?(%{closed_at: %DateTime{} = at}, today),
    do: local_date(at, today.zone) == today.date

  defp closed_on?(_card, _today), do: false

  # A card's order: its rank by its first row, over every card reached.
  defp orders(cards) do
    cards
    |> Map.values()
    |> Enum.sort_by(&{micro(&1.made_at), &1.seq || 0, &1.id})
    |> Enum.with_index()
    |> Map.new(fn {card, index} -> {card.id, index} end)
  end

  defp children(cards) do
    cards
    |> Map.values()
    |> Enum.filter(&is_binary(&1.fields["inside"]))
    |> Enum.group_by(& &1.fields["inside"], & &1.id)
  end

  defp micro(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  # The tasks a thread counts, of the cards it shows: all but the
  # dropped, and those marked done.
  defp tasks(cards) do
    tasks = Enum.filter(cards, &(&1.fields["kind"] == "task" and &1.stands != "dropped"))
    {Enum.count(tasks, &(&1.stands == "done")), length(tasks)}
  end

  defp at_work(jobs) do
    jobs
    |> Enum.filter(&(&1.state == "at work"))
    |> Enum.map(& &1.member)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The workspace threads not archived, those that need the person first,
  # then the newest activity, each as its summary.
  defp summaries(actor) do
    case Threads.list(actor, kind: "workspace", archived: false, limit: 100_000) do
      rows when is_list(rows) ->
        rows
        |> Enum.sort_by(
          &{&1.workspace_state != "needs_you", -micro(&1.last_message_at || &1.inserted_at),
           &1.id}
        )
        |> window(@threads_window)
        |> then(fn %{shown: shown, rest: rest} ->
          with {:ok, shown} <- summarized(actor, shown) do
            {:ok, %{shown: shown, rest: Enum.map(rest, &%{id: &1.id})}}
          end
        end)

      {:error, _} = unread ->
        unread
    end
  end

  defp summarized(actor, threads) do
    Enum.reduce_while(threads, {:ok, []}, fn thread, {:ok, acc} ->
      case Arca.Cards.read(actor, thread.id) do
        {:ok, read} ->
          cards = for %{card: card} <- read.cards, visible?(card), do: card
          jobs = Enum.flat_map(read.cards, & &1.jobs) ++ read.jobs

          summary =
            thread.id
            |> own_item(thread.title, thread.workspace_state, tasks(cards), at_work(jobs), %{})
            |> Map.put(:at, thread.last_message_at || thread.inserted_at)

          {:cont, {:ok, [summary | acc]}}

        {:error, _} = unread ->
          {:halt, unread}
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

  defp own_item(id, title, state, {done, of}, at_work, own) do
    Map.merge(
      %{kind: :thread, id: id, title: title, status: state, done: done, of: of, at_work: at_work},
      own
    )
  end

  defp card_item(%{card: card, key: key}, order, counts) do
    fields = card.fields
    asks = fields["asks"]

    %{
      kind: :card,
      id: card.id,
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
      press: press(card, asks),
      answer: answer(card.answer),
      inside: fields["inside"],
      after: fields["after"] || [],
      order: order,
      done: if(card.of > 0, do: card.done),
      of: if(card.of > 0, do: card.of),
      jobs_more: counts.jobs_more,
      files_more: counts.files_more,
      made_at: card.made_at,
      closed_at: card.closed_at
    }
  end

  defp press(card, "one") do
    question = Prima.Card.question(card)

    card.fields
    |> Map.get("choices", [])
    |> Enum.with_index()
    |> Enum.map(fn {_label, index} -> Prima.Card.press(card.id, question, index) end)
  end

  defp press(_card, _asks), do: []

  defp answer(nil), do: nil
  defp answer(answer), do: %{picked: answer.labels, words: answer[:words], at: answer.at}

  defp job_item(job, card) do
    %{
      kind: :job,
      id: job.id,
      at:
        Enum.max(
          [job.asked_at, job.delivered_at, job.ended_at] |> Enum.reject(&is_nil/1),
          DateTime
        ),
      card: card,
      member: job.member,
      title: job.title || job.text,
      status: job.state,
      asked_at: job.asked_at,
      delivered_at: job.delivered_at,
      ended_at: job.ended_at
    }
  end

  defp file_item(file, card) do
    %{
      kind: :file,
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

  defp gone(kind, id), do: %{kind: kind, id: id}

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
        "press" => ids,
        "answer" => %{
          "type" => "object",
          "nullable" => true,
          "fields" => %{
            "picked" => %{"type" => "list", "of" => %{"type" => "string"}},
            "words" => text,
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
