# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Reader do
  @moduledoc """
  The one reader of a thread's rows for a model: what an API request, a
  program's post and context, and a turn's reread of a thread say of each.

  `read/2` words one row and loads nothing: an opening expands only the
  `refs` it is handed. So a caller joins before it reads (`join/5`): the
  one rule (`Aqua.Tape.join_read/5`) says which rows are handed over and
  which posts those cite, as both now read, and records what they depend
  on.

  Only an API request has roles and calls to show what is the reading
  agent's own (`me`), so only there is a row its own or none. A program's
  context, a reread and a citation have neither (`me: :nobody`): each row
  there is said by who said it.

  A person's post of a turn that is over reads as not taken when no step
  carried it, or when the program it was handed to refused it
  (`Aqua.Tape.refused_posts/2`). A delivery that is uncertain is no
  refusal, since it may have been read.

  ## The zone a line was written in

  A person's line keeps the time zone of the screen it was written on
  (`payload["time_zone"]`, `Aqua.Runner.send_message/5`), and reads with
  it wherever it is not the one the reader's turn was told (`zone`): the
  times a line names are that line's zone's, whichever screen was opened
  last and whatever a turn under way was told as it began. A workspace
  thread's opening the person wrote keeps its zone the same way.

  ## Frames

  What the athanor hands a model as its procedure, a scroll, and what an
  outside source returned each read inside a frame of the engine's: an
  opening line, `⟦<mark> scroll "<name>"⟧` (`scroll/2`) or `⟦<mark>
  outside <name>⟧` (`outside/3`), the text, then `⟦<mark> end⟧`. The mark
  is the thread's own (`mark/2`), derived from the server's secret, so it
  needs no stored state. Until a model is handed them, the frames and the
  rule that names them (`Aqua.Prompt`) are written with a stand-in no
  stored or outside text holds (`token/1`), and `deliver/3`, where what a
  model reads is assembled, is the one removal: every text in it is read
  without the thread's mark, then the stand-in becomes the mark. So only a
  frame or the rule the engine wrote holds the mark, whatever any input
  says. A reading that hands nothing to a model (`frames` nil, a reread
  that a tool's answer or a page holds) draws no frame at all. A changed
  server secret changes every mark.

  A job's card and scrolls are kept as they were read in the row that
  hands it, a request's or an opening's `card_as_read` and `scrolls`, and
  read after the job's words (`carried/2`): the card's key, title and
  text, then each scroll in its frame. So a member works on the words it
  was handed, whatever the card says later.

  A person's act on a card, their post, reads as the act in the one
  wording of an act (`act/1`), which a canvas's message is rendered
  with too: the card's key and title as the act's row kept them, then
  what was done. A card's own rows read as none: a model learns of cards
  from its own calls and from posts. A call's result row keeps its answer as it came and,
  for a scroll, an outside answer or a thread's posts with what a
  schedule's run came to among them (`schedule_of/1`), the frame it reads in
  (`payload["frame"]`, `result/2`), so a shortened result keeps both of
  its frame's lines.
  """

  alias Aqua.{Attachments, Tape}
  alias Sanctum.Context

  @typedoc """
  Who reads (`me`: an agent by name, `:nobody` where nothing shows a
  reader's own, nil for a summary, to which every agent's words are the
  assistant's), the stand-in its frames are written with (`frames`:
  `token/1` where a model is handed what it reads, nil where nothing is),
  the turns still open (`open`), the posts whose delivery was refused, whether a person's
  name goes before their text, the zone the reading turn's facts name (nil
  where they name none, or for a reread), the cited posts handed over, the
  files deleted by row id, and how a person is named.
  """
  @type reading :: %{
          me: String.t() | :nobody | nil,
          frames: String.t() | nil,
          open: [String.t()],
          refused: [String.t()],
          named?: boolean(),
          zone: String.t() | nil,
          refs: %{String.t() => Tape.row()},
          removed: %{String.t() => [map()]},
          display: (String.t() -> String.t())
        }

  @doc """
  Join what `turn` is about to read of `rows`, then answer the rows it
  may read, as they now read, and their reading, which holds the posts
  they cite: the turn's agent's for `:history`, its own thread's, and
  `:nobody`'s for a reread of the threads `read` names, both named.
  `most` bounds the rows answered.
  """
  @spec join(Context.t(), Tape.turn(), [Tape.row()], :history | [String.t()], pos_integer() | nil) ::
          {:ok, %{rows: [Tape.row()], reading: reading(), read_threads: [String.t()]}}
          | {:error, term()}
  def join(%Context{} = guest, turn, rows, read \\ :history, most \\ nil) when is_list(rows) do
    with {:ok, joined} <- Tape.join_read(guest, turn, read, rows, most),
         {:ok, refused} <- Tape.refused_posts(guest, joined.rows ++ joined.cited) do
      reading = %{
        me: if(read == :history, do: turn.agent, else: :nobody),
        frames: if(read == :history, do: token(guest.instance)),
        open: [turn.id | joined.open],
        refused: refused,
        named?: true,
        zone: nil,
        refs: Map.new(joined.cited, &{&1.id, &1}),
        removed: %{},
        display: &Sanctum.Tenancy.Users.public_name(guest.instance, &1)
      }

      {:ok, %{rows: joined.rows, reading: reading, read_threads: joined.read_threads}}
    end
  end

  @mark_key "cyfr-thread-mark|"
  @token_key "cyfr-frame-token|"

  @doc """
  The mark of `instance`'s thread, `cyfr-` and 16 base32 characters:
  HMAC-SHA256 of the CYFR's id and the thread's under a key derived from
  the server's secret under a label of its own. The same thread has the
  same mark for as long as the secret stands, with nothing stored, and
  another CYFR's thread of the same id has another.
  """
  @spec mark(Prima.Instance.t(), String.t()) :: String.t()
  def mark(%Prima.Instance{id: cyfr}, thread_id) when is_binary(thread_id) do
    key = :crypto.hash(:sha256, @mark_key <> key_base())
    tag = :crypto.mac(:hmac, :sha256, key, named(cyfr, thread_id)) |> binary_part(0, 10)
    "cyfr-" <> Base.encode32(tag, padding: false)
  end

  @doc """
  The stand-in the engine writes `instance`'s CYFR's frames and the rule
  with until `deliver/3` makes each the mark: derived from the server's
  secret, this node's own start and the CYFR's id, so it differs at every
  boot and from every other CYFR's, and no stored or outside text can
  hold it. Nothing that holds it is stored or handed on but through
  `deliver/3`.
  """
  @spec token(Prima.Instance.t()) :: String.t()
  def token(%Prima.Instance{id: cyfr}) do
    key = :crypto.hash(:sha256, @token_key <> key_base())
    tag = :crypto.mac(:hmac, :sha256, key, named(boot(), cyfr)) |> binary_part(0, 15)
    "cyfr-frame-" <> Base.encode32(tag, padding: false)
  end

  # This node's own start: the same for as long as it runs.
  defp boot, do: "#{node()}|#{System.pid()}|#{:erlang.system_info(:start_time)}"

  # Two texts joined so that no other two join to the same bytes: the
  # first one's length leads.
  defp named(first, second), do: <<byte_size(first)::32, first::binary, second::binary>>

  defp key_base, do: Application.fetch_env!(:sanctum, :secret_key_base)

  @doc """
  What a model is handed of `term`, the thread's mark being `mark`: every
  text in it, a map's keys among them, read without the mark, removed
  until none is left, then the stand-in the engine's frames and rule are
  written with (`token/1`) made the mark. The one removal: where the
  engine assembles what a model reads, a request or a program's line, it
  hands `deliver/3`'s answer and writes nothing after it.
  """
  @spec deliver(Prima.Instance.t(), term(), String.t()) :: term()
  def deliver(%Prima.Instance{} = instance, term, mark) when is_binary(mark) and mark != "",
    do: delivered(term, mark, token(instance))

  defp delivered(text, mark, token) when is_binary(text),
    do: text |> unmarked(mark) |> String.replace(token, mark)

  defp delivered(values, mark, token) when is_list(values),
    do: Enum.map(values, &delivered(&1, mark, token))

  defp delivered(%{} = values, mark, token) when not is_struct(values),
    do:
      Map.new(values, fn {key, value} ->
        {delivered(key, mark, token), delivered(value, mark, token)}
      end)

  defp delivered(value, _mark, _token), do: value

  @doc """
  `text` without `mark`, removed until none is left, so no removal joins
  the text around it into the mark again.
  """
  @spec unmarked(String.t() | nil, String.t()) :: String.t()
  def unmarked(nil, _mark), do: ""

  def unmarked(text, mark) when is_binary(text) and is_binary(mark) and mark != "" do
    if String.contains?(text, mark),
      do: unmarked(String.replace(text, mark, ""), mark),
      else: text
  end

  @doc """
  A scroll as `frames` reads it: in its frame, written with the stand-in
  (`token/1`), its body as written and then its other files' names; or,
  where nothing is handed to a model (nil), the same words under a plain
  heading and no frame. A scroll a job carries and a scroll a turn reads
  (`aqua.skill_get`) read alike, the one a turn read with the revision a
  change of it names.
  """
  @spec scroll(String.t() | nil, %{
          required(:name) => String.t(),
          required(:body) => String.t(),
          required(:files) => [String.t()],
          optional(:revision) => String.t() | nil
        }) :: String.t()
  def scroll(frames, %{name: name, body: body, files: files} = scroll) do
    files =
      case files do
        [] -> ""
        names -> "\n\n[The scroll's files: " <> Enum.join(names, ", ") <> "]"
      end

    # A scroll read by `aqua.skill_get` carries the revision a change of it
    # names (`expected_digest`): without it no turn could change it.
    files =
      case scroll[:revision] do
        revision when is_binary(revision) ->
          files <>
            "\n\n[To change this scroll, aqua.skill_update names expected_digest " <>
            "\"#{revision}\"]"

        _none ->
          files
      end

    case frames do
      nil -> "[The scroll \"#{name}\"]\n" <> body <> files
      token -> "⟦#{token} scroll \"#{name}\"⟧\n" <> body <> files <> "\n⟦#{token} end⟧"
    end
  end

  @doc """
  What an outside source returned to the call named `name`, as `frames`
  reads it: in its frame, or, where nothing is handed to a model (nil),
  as it came.
  """
  @spec outside(String.t() | nil, String.t(), String.t()) :: String.t()
  def outside(nil, _name, text), do: text
  def outside(token, name, text), do: "⟦#{token} outside #{name}⟧\n" <> text <> "\n⟦#{token} end⟧"

  @doc """
  A call's result row as `frames` reads it: its answer as it came, in the
  frame its row keeps for a scroll or an outside answer
  (`payload["frame"]`), else as it is.
  """
  @spec result(Tape.row(), String.t() | nil) :: String.t()
  def result(row, frames) do
    text = row.content || ""

    case Tape.payload(row)["frame"] do
      %{"kind" => "scroll", "name" => name} = frame ->
        scroll(frames, %{
          name: name,
          body: text,
          files: List.wrap(frame["files"]),
          revision: frame["content_digest"]
        })

      %{"kind" => "outside", "name" => name} ->
        outside(frames, name, text)

      _unframed ->
        text
    end
  end

  @doc """
  By row id, the refs of each row's files the person deleted from Files
  (`Aqua.Attachments.as_kept/2`): one listing per row that holds files.
  """
  @spec removed(Context.t(), [Tape.row()]) :: %{String.t() => [map()]}
  def removed(%Context{} = ctx, rows) when is_list(rows) do
    for row <- rows,
        Attachments.refs_of(row) != [],
        removed = Enum.filter(Attachments.as_kept(ctx, row), &(&1["removed"] == true)),
        removed != [],
        into: %{},
        do: {row.id, removed}
  end

  @doc "The line that names deleted files, by their refs."
  @spec removed_note([map()]) :: String.t()
  def removed_note(refs) when is_list(refs) do
    "[The person deleted these files of posts in this thread; they can no longer " <>
      "be read: #{Enum.map_join(refs, ", ", & &1["filename"])}]"
  end

  @doc "A request still waiting on its reply, once a compaction summarized its call away."
  @spec waiting(Tape.row()) :: String.t()
  def waiting(row),
    do: "[Request #{row.id} to #{row.addressee}, still waiting on its reply]\n#{row.content}"

  @doc """
  A compaction's summary, standing in for the rows before its boundary:
  in a request, and before the rows the next summary folds.
  """
  @spec summary(String.t() | nil) :: String.t()
  def summary(text), do: "[Summary of the thread so far]\n" <> (text || "")

  @doc "A workspace thread's first ask, as the prompt quotes it."
  @spec asked(String.t()) :: String.t()
  def asked(ask) do
    quoted = ask |> String.trim() |> String.split("\n") |> Enum.map_join("\n", &("> " <> &1))
    "They asked:\n\n" <> quoted
  end

  @doc "A request still waiting on its reply, as the prompt lists it at `now`."
  @spec open_request(Tape.row(), DateTime.t()) :: String.t()
  def open_request(row, now) do
    asker = if row.sent_by == "person", do: "the person", else: row.sent_by

    waits =
      if Map.get(row, :asks_person?),
        do: " (#{row.addressee} is waiting for its person)",
        else: ""

    "#{row.id} to #{row.addressee}, asked by #{asker} #{age(row.inserted_at, now)} ago#{waits}: " <>
      first_line(row.content)
  end

  @doc """
  A call's result whose answer comes too late to be one, as a message of
  its own, its answer as `frames` reads it (`result/2`).
  """
  @spec late_answer(Tape.row(), String.t() | nil) :: String.t()
  def late_answer(row, frames) do
    payload = Tape.payload(row)

    "Your work was interrupted before your call #{payload["name"]} " <>
      "(#{payload["tool_call_id"]}) was answered, so its answer comes as this message " <>
      "instead. It answered" <>
      if(payload["is_error"], do: " with an error: ", else: ": ") <> result(row, frames)
  end

  @doc """
  Whether a row is the server's line of how what a program left running
  ended (`Arca.TurnStorage.keep_behind/4`): of no turn, and by the agent whose
  program it was.
  """
  @spec left_line?(Tape.row()) :: boolean()
  def left_line?(%{kind: "system", turn_id: nil, sent_by: by}), do: by != Prima.Author.system()
  def left_line?(_row), do: false

  @doc """
  One row as `reading` reads it. Where the caller has roles and calls to
  show them, the reader's speech is its own, and its request and its post
  are none, as their calls show them, as is every row that is no model's
  to read. Read as `:nobody`, none of these is its own: each post is said
  by who said it, the server's notes among them, and a call's result as
  its answer.
  """
  @spec read(Tape.row(), reading()) :: {:own, String.t()} | {:said, String.t()} | :none
  # A call's result, in the frame its row keeps.
  def read(%{kind: "tool_result"} = row, %{me: :nobody} = reading),
    do:
      {:said, "Your call #{Tape.payload(row)["name"]} answered: " <> result(row, frames(reading))}

  # Any other row's words, then the scrolls the job it hands carries, each
  # in its frame.
  def read(row, reading) do
    case words(row, reading) do
      {:said, text} -> {:said, text <> attached(row, frames(reading))}
      own_or_none -> own_or_none
    end
  end

  defp frames(reading), do: Map.get(reading, :frames)

  defp words(%{kind: "opening"} = row, reading), do: {:said, opening_text(row, reading)}
  defp words(%{kind: "pointer"} = row, _reading), do: {:said, pointer_text(row)}
  defp words(%{kind: "report", workspace_id: nil} = row, _reading), do: {:said, ended_text(row)}
  defp words(%{kind: "report"} = row, _reading), do: {:said, report_text(row)}
  defp words(%{kind: "nudge"} = row, _reading), do: {:said, server_text(row)}

  # A stop, a take-over, a restart and an unknown outcome each leave one;
  # what is true of them all is said, then the row's own words of its cause.
  defp words(%{kind: "turn_aborted"} = row, _reading) do
    {:said,
     "[The assistant's work here was interrupted before it finished; tools may have partially " <>
       "executed. " <> (row.content || "") <> "]"}
  end

  defp words(%{kind: "system"} = row, _reading),
    do: if(left_line?(row), do: {:said, server_text(row)}, else: :none)

  defp words(%{kind: "text"} = row, %{me: me} = reading) do
    cond do
      # The reader's own post is its call's to show (`thread.post`).
      posted?(row) and own?(row, me) -> :none
      is_binary(Map.get(row, :reply_to)) -> {:said, reply_text(row)}
      Tape.request?(row) and own?(row, me) -> :none
      Tape.request?(row) -> {:said, request_text(row, reading)}
      # Before the reader's own speech: a line in the server's voice, a
      # schedule's or a canvas's message, which a reading that names no
      # reader reads as its own.
      server?(row) -> {:said, server_text(row, frames(reading))}
      own?(row, me) -> {:own, row.content || ""}
      agent?(row) -> {:said, agent_text(row)}
      untaken?(row, reading) -> {:said, untaken_text(row, reading)}
      true -> {:said, person_text(row, reading)}
    end
  end

  defp words(%{kind: kind} = row, %{me: :nobody}) when kind in ~w(error system),
    do: {:said, server_text(row)}

  defp words(%{}, _reading), do: :none

  # What a job carries, kept in the row that hands it: an opening, a
  # request, and the request's copy delivered into its member's thread.
  # Its asker never reads its own request (`words/2` answers none).
  defp attached(row, frames), do: carried(Tape.payload(row), frames)

  @doc """
  What a job carries after its own words, as the row that hands it keeps
  it in its payload: the card it is on as it read when the job was
  handed (`"card_as_read"`, its `"key"`, `"title"` and `"text"`), then
  its scrolls (`scrolls/2`), each after a blank line. What a job's bound
  is measured on (`Aqua.Crew.within_bound/4`).
  """
  @spec carried(map() | nil, String.t() | nil) :: String.t()
  def carried(payload, frames) do
    payload = payload || %{}
    job_card(payload["card_as_read"]) <> scrolls(List.wrap(payload["scrolls"]), frames)
  end

  # Only a job's row keeps its card's text; a person's act keeps the key
  # and the title its act is read with.
  defp job_card(%{"key" => key, "title" => title, "text" => text}) do
    "\n\n[The card this job is on: #{key} «#{title}»]" <>
      if(is_binary(text) and text != "", do: "\n" <> text, else: "")
  end

  defp job_card(_none), do: ""

  @doc """
  One act on a card in the one wording Aqua reads it in, a person's post
  on a card and each line of a canvas's message alike: the card's key
  and title, then what was done. An answer says the choices picked, in
  the card's words as it read them, and the words written; a dismissal
  that it was dismissed; a change each field it set and what that field
  now holds, a `params` as its value written as JSON, or that it was
  cleared. `told`: `"key"`, `"title"`, `"act"` and that act's own,
  `"labels"` and `"words"` for an answer, `"set"` for a change.
  """
  @spec act(map()) :: String.t()
  def act(%{"key" => key, "title" => title, "act" => act} = told),
    do: "Card #{key} «#{title}»: " <> done(act, told)

  defp done("answer", told) do
    picked =
      case List.wrap(told["labels"]) do
        [] -> []
        labels -> ["chose " <> Enum.map_join(labels, ", ", &"«#{&1}»")]
      end

    wrote =
      case told["words"] do
        words when is_binary(words) and words != "" -> ["wrote «#{words}»"]
        _none -> []
      end

    case picked ++ wrote do
      [] -> "answered"
      said -> Enum.join(said, " and ")
    end
  end

  defp done("dismiss", _told), do: "dismissed it"

  defp done("change", told) do
    set = told["set"] || %{}

    changed =
      for field <- ~w(title text params), Map.has_key?(set, field) do
        value = set[field]

        cond do
          field == "params" and Prima.Card.cleared?(field, value) -> "cleared its params"
          field == "params" -> "set its params to #{Jason.encode!(value)}"
          true -> "set its #{field} to «#{value}»"
        end
      end

    "changed it: " <> Enum.join(changed, "; ")
  end

  @doc """
  A job's scrolls, each `%{"name", "body", "files"}` as the row that hands
  it keeps them, as `frames` reads them after the job's words: each after
  a blank line, in its frame (`scroll/2`), after its card's words
  (`carried/2`).
  """
  @spec scrolls([map()], String.t() | nil) :: String.t()
  def scrolls(scrolls, frames) when is_list(scrolls) do
    for %{"name" => name, "body" => body} = scroll <- scrolls, into: "" do
      "\n\n" <> scroll(frames, %{name: name, body: body, files: List.wrap(scroll["files"])})
    end
  end

  # The reading agent's own speech: a row it sent. A row written before
  # rows named their sender is read by its author.
  defp own?(_row, :nobody), do: false
  defp own?(%{sent_by: sent_by}, me) when is_binary(sent_by) and is_binary(me), do: sent_by == me
  defp own?(row, _me), do: row.author in Prima.Author.reserved()

  defp agent?(%{sent_by: sent_by}), do: is_binary(sent_by) and sent_by != "person"
  defp agent?(_row), do: false

  # A line in the server's voice: written by the server, never by the
  # person or an agent.
  defp server?(%{author: author}), do: author == Prima.Author.system()
  defp server?(_row), do: false

  defp posted?(row), do: Tape.payload(row)["post"] == true

  defp untaken?(%{turn_id: turn_id} = row, reading) when is_binary(turn_id) do
    turn_id not in reading.open and
      (is_nil(Map.get(row, :carried_by)) or row.id in reading.refused)
  end

  defp untaken?(_row, _reading), do: false

  @doc """
  The name of the schedule whose run's end `row` tells
  (`Aqua.ScheduleTurns`), nil for any other row. Its words are what a
  reagent brought from outside, wherever they are read again: never its
  sender's, whom the turn it opened works for.
  """
  @spec schedule_of(Tape.row()) :: String.t() | nil
  def schedule_of(row) do
    case Tape.payload(row) do
      %{"schedule" => %{"name" => name, "ended" => _how}} -> name
      _none -> nil
    end
  end

  @doc """
  Whether `row`, as `reading` reads it (`read/2`), holds words that came
  from outside: what a schedule's run came to, its own or in a post it quotes.
  """
  @spec outside?(Tape.row(), reading()) :: boolean()
  def outside?(row, reading),
    do: Enum.any?([row | Enum.map(quotes(row, reading), &elem(&1, 0))], &(schedule_of(&1) != nil))

  # A schedule's line, which its fire wrote for the person, names the
  # schedule (`Aqua.ScheduleTurns`), and so does what a run of it
  # came to, which its reagent brought from outside (`schedule_of/1`); a canvas's message
  # names the canvas (`Aqua.Crew`); any other line of the server's is its
  # own (`Aqua.Nudge`).
  defp server_text(row, frames \\ nil) do
    case Tape.payload(row) do
      %{"schedule" => %{"id" => id, "name" => name, "ended" => how} = set} ->
        "[The schedule \"#{name}\" (#{id}) #{came_to(how)}. Once it has what it was set for, " <>
          "delete it with `schedule.delete`]\n" <>
          Opus.schedule_fire_text(set["maker"], outside(frames, "answer", row.content || ""))

      %{"schedule" => %{"id" => id, "name" => name}} when is_binary(id) and is_binary(name) ->
        "[The schedule \"#{name}\" (#{id}) fired with its line]\n#{row.content}"

      %{"card_send" => %{"acts" => [_ | _] = acts}} ->
        canvas_sent(acts)

      # A nudge's title is a member's words, never the server's.
      %{"nudge" => %{"title" => title}} when is_binary(title) ->
        "[A line from the server, not the person]\n" <>
          (row.content || "") <>
          "\nThe thread's title, as a member set it:\n" <> outside(frames, "thread title", title)

      _own ->
        "[A line from the server, not the person]\n" <> (row.content || "")
    end
  end

  @doc """
  A nudge as its row's text holds it, in the server's voice
  (`Aqua.Crew`): a change to a thread's canvas, the thread named by the
  id `card.read` and `threads.state` take, with the marks it opened at,
  a shared thread's row and state revision, an own thread's or the
  shelf's state revision. It names no card, key, person or value, and
  the thread's title is no part of it.
  """
  @spec nudged(map()) :: String.t()
  def nudged(%{"thread" => thread_id, "seq" => seq, "revision" => revision}),
    do:
      "The canvas of shared thread #{thread_id} changed after row #{seq} and state revision " <>
        "#{revision}; card.read and threads.state show what changed."

  def nudged(%{"scope" => "daily:" <> _athanor, "revision" => revision}),
    do:
      "The Daily shelf's canvas changed after state revision #{revision}; " <>
        "threads.state shows what changed."

  def nudged(%{"scope" => thread_id, "revision" => revision}),
    do:
      "The canvas of thread #{thread_id} changed after state revision #{revision}; " <>
        "threads.state shows what changed."

  @doc """
  A canvas's message as Aqua reads it and as its row's text holds it:
  an opening line that names each canvas that sent and says its words
  may be the person's typing or the canvas's own, then one line an act in the order sent, in the one
  wording of an act (`act/1`). `acts`: the message's
  `payload["card_send"]["acts"]`, each with `"canvas"`, the pinned
  reference of the canvas that sent it.
  """
  @spec canvas_sent([map()]) :: String.t()
  def canvas_sent([_ | _] = acts) do
    canvases = acts |> Enum.map(& &1["canvas"]) |> Enum.uniq()
    which = if match?([_], canvases), do: "canvas", else: "canvases"

    "[What the #{which} #{Enum.join(canvases, ", ")} sent from the person's screen; " <>
      "its words may be the person's typing or the canvas's own]\n" <>
      Enum.map_join(acts, "\n", &act/1)
  end

  # A workspace thread's opening: the ask, attributed to the person who
  # asked, then each daily-thread post it refers to as that post reads
  # now, then the files it carries, which ride as blocks on the turn it
  # opened.
  defp opening_text(row, reading) do
    payload = Tape.payload(row)
    title = payload["title"] || ""
    asker = reading.display.(payload["asked_by"] || row.author)

    refs =
      for {cited, text} <- quotes(row, reading) do
        "\n\n[Post #{cited.id} of the daily thread, by #{sender(cited, reading)}]\n#{text}"
      end

    gone = for ref <- Map.get(reading.removed, row.id, []), do: ref["stored_name"]

    files =
      case Enum.reject(Attachments.refs_of(row), &(&1["stored_name"] in gone)) do
        [] -> ""
        refs -> "\n\n[Files carried in: #{Enum.map_join(refs, ", ", & &1["filename"])}]"
      end

    "[#{asker} asked, in this workspace thread \"#{title}\" (#{row.thread_id})]\n" <>
      line(row, reading) <> Enum.join(refs) <> files
  end

  # The posts a workspace thread's opening quotes, each with its words; any
  # other row quotes none.
  defp quotes(%{kind: "opening"} = row, reading) do
    for id <- List.wrap(Tape.payload(row)["refs"]),
        %{} = cited <- [reading.refs[id]],
        {:said, text} <- [quoted(cited, reading)],
        do: {cited, text}
  end

  defp quotes(_row, _reading), do: []

  # A cited post in the words it reads in by itself, which keep a warning
  # it has. The line above it names who sent it, so an agent's words do
  # not name them again.
  defp quoted(cited, reading) do
    named_by_agent = agent_text(cited)

    case words(cited, %{reading | me: :nobody, named?: false, refs: %{}}) do
      {:said, ^named_by_agent} -> {:said, cited.content}
      said_or_none -> said_or_none
    end
  end

  # A pointer: one line naming the workspace thread and its title.
  defp pointer_text(row) do
    payload = Tape.payload(row)

    "[The workspace thread \"#{payload["title"] || ""}\" (#{row.workspace_id}) was opened or asked again from here]"
  end

  # A report: one block naming the workspace thread, its outcome and
  # its summary.
  defp report_text(row) do
    payload = Tape.payload(row)

    "[Report from the workspace thread \"#{payload["title"] || ""}\" (#{row.workspace_id}): " <>
      "#{reported(payload)}]\n" <> (row.content || "")
  end

  defp came_to("answer"), do: "answered"
  defp came_to("error"), do: "answered an error"
  defp came_to("failed"), do: "ran and gave no answer"

  # A workspace thread's own report, its closing word: how its work ended,
  # then the summary or the server's reason.
  defp ended_text(row) do
    case Tape.payload(row) do
      %{"outcome" => "error"} -> "[Aqua could not run this workspace thread]\n"
      _done -> "[This workspace thread's work was reported done]\n"
    end <> (row.content || "")
  end

  # The outcome as the reading model is told it: Aqua's `done` or the
  # server's `error`.
  defp reported(%{"outcome" => "error"}), do: "error, Aqua could not run it"
  defp reported(_payload), do: "done"

  defp sender(row, reading) do
    cond do
      schedule = schedule_of(row) -> "the schedule \"#{schedule}\""
      # A line in the server's voice, whoever's turn wrote it.
      server?(row) -> "the server"
      agent?(row) -> row.sent_by
      true -> reading.display.(row.author)
    end
  end

  defp request_text(row, reading) do
    asker = if row.sent_by == "person", do: reading.display.(row.author), else: row.sent_by

    "[#{asker} asked #{row.addressee} (request #{row.id}, #{row.status})]\n#{row.content}"
  end

  defp agent_text(row), do: "[#{row.sent_by}]\n#{row.content}"

  defp reply_text(row),
    do: "[#{row.sent_by} replied to request #{row.reply_to}: #{row.outcome}]\n#{row.content}"

  defp untaken_text(row, reading) do
    "[#{reading.display.(row.author)} posted this and it was not taken: its turn ended " <>
      "before any model read it. Act on it only if they ask again]\n" <> spoken(row, reading)
  end

  defp person_text(row, reading) do
    cond do
      acted = card_act(row) -> acted_text(acted, row, reading)
      reading.named? == true -> "#{reading.display.(row.author)}: #{line(row, reading)}"
      true -> line(row, reading)
    end
  end

  # A person's words, and the zone they were written in where it is not
  # the one the reader was told.
  defp line(row, reading) do
    told = Map.get(reading, :zone)

    case Tape.payload(row) do
      %{"time_zone" => zone} when is_binary(zone) and zone != told ->
        "#{row.content}\n\n[Written in the time zone #{zone}: the times in it are that zone's.]"

      _same_or_none ->
        row.content || ""
    end
  end

  defp spoken(row, reading) do
    case card_act(row) do
      nil -> line(row, reading)
      acted -> acted_text(acted, row, reading)
    end
  end

  # A person's act on a card stored as their post, a row a thread may hold
  # and no writer makes: the act as the store judged it, with the card as
  # it was read before the act.
  defp card_act(row) do
    case Tape.payload(row) do
      %{"card" => %{"act" => _} = act, "card_as_read" => %{"key" => _, "title" => _} = card} ->
        Map.merge(act, Map.take(card, ["key", "title"]))

      _no_act ->
        nil
    end
  end

  defp acted_text(acted, row, reading) do
    who = if reading.named? == true, do: reading.display.(row.author), else: "The person"
    whose = if Prima.AgentRef.soul?(reading.me), do: "your", else: "Aqua's"

    "[#{who} acted on #{whose} card] " <> act(acted)
  end

  defp age(%DateTime{} = at, now) do
    seconds = max(DateTime.diff(now, at, :second), 0)

    cond do
      seconds < 120 -> "#{seconds}s"
      seconds < 7_200 -> "#{div(seconds, 60)}m"
      seconds < 172_800 -> "#{div(seconds, 3_600)}h"
      true -> "#{div(seconds, 86_400)}d"
    end
  end

  defp age(_at, _now), do: "a while"

  defp first_line(content) do
    line = (content || "") |> String.trim() |> String.split("\n", parts: 2) |> hd()
    if String.length(line) > 160, do: String.slice(line, 0, 160) <> "…", else: line
  end
end
