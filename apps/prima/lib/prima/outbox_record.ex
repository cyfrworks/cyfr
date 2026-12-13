# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.OutboxRecord do
  @moduledoc """
  One fact a source transaction recorded for the reactions that must
  survive a crash (`Arca.Outbox`): the source it came from, the source's
  revision, the athanor it belongs to, its kind, and an immutable
  snapshot of what the fact was when it was recorded. It names no
  consumer: each consumer keeps its own receipt of what it did with it
  (`Arca.ConsumerReceipts`) and reads nothing but the snapshot.

  The kinds are closed. `schedule_outcome` is a schedule's completed
  occurrence (`schedule_outcome/1`): its source is the occurrence, its
  revision the schedule's `updated_at` at the finish, read in the
  finish's own transaction, and its snapshot holds:

    * `output` — the run's output as the run stored it, already masked by
      the close that answered it, JSON-encoded when it is not a string
      and cut to `max_output_bytes/0` on a character boundary with
      `truncated` set; nil when the schedule did not ask to keep it;
    * `keep_outcome` and `note_name` — the schedule's choice at the
      finish, the pair its stored metadata states (`keep_pair/1`);
    * `schedule_revision` — the schedule's revision, the same instant as
      the record's `source_revision`;
    * `schedule_id` — the schedule the run fired under;
    * `occurrence_id`, `execution_id` and `scheduled_for` — which run it
      was, and the time it was due for, the order its outcomes land in;
    * `note_revision_read` — the revision of the schedule's note as the
      run read it (0 for no note), or `"absent"` for a run that read none.

  `crew_request` is a hand-off to a crew member (`crew_request/1`): its
  source is the request row (`message`), its revision the row's
  insertion instant, and its snapshot holds `room_thread_id` (the thread
  that asks), `request_id` (the request row), `member` (the crew member
  asked), `task`, `options` (the brain options set for the job, an
  object), `person_id` and `origin` (whose request it is
  and how it started, `Prima.Origin`'s spelling).

  `crew_reply` is the answer of a crew member's turn (`crew_reply/1`):
  its source is the child turn (`turn`), its revision the turn's
  terminal instant, and its snapshot holds `asking_thread_id`,
  `request_ids` (the opening request and every request steered into the
  turn), `member`, `outcome` (one of `reply_outcomes/0`), `text` (the
  final text, cut to `max_reply_bytes/0` on a character boundary with
  `truncated` set; the rest stays on the turn), `person_id` and `origin`.

  `workspace_open` is a workspace thread opened, or opened again, with an
  opening message (`workspace_open/1`): its source is the workspace
  thread (`thread`), its revision the opening row's insertion instant,
  and its snapshot holds `workspace_id`, `opening_id` (the opening row
  whose turn the delivery starts), `person_id` and `origin`.

  `workspace_report` is a report of a workspace thread's work: Aqua's
  `done`, or the server's `error` (`workspace_report/1`):
  its source is the workspace thread, its revision the move's instant,
  and its snapshot holds `workspace_id`, `title`, `turn_id` (the turn that
  reported, or the turn whose end the host reported; none for an
  opening refused before any turn started), `outcome` (one of
  `report_outcomes/0`), `summary`
  (cut to `max_reply_bytes/0` on a character boundary with `truncated`
  set), `attachments` (the files of the workspace thread's posts the
  report carries, each `{"message_id", "stored_name"}`, copied at
  delivery), `read_threads` (the ids of the threads whose posts the turn
  read, at the move), `person_id` and `origin`.

  `card_send` is a thread's batch of a canvas's acts waiting to be told
  to Aqua (`card_send/1`): its source is the daily or workspace thread
  (`thread`), its revision the instant of the send that found none of
  its thread waiting, or of the landing that left rows of the batch
  untold, and its snapshot holds `thread_id`, `person_id` and `origin`
  (whose session sent, as a crew request's record holds them), and
  `at_once`, true on the rest of a batch whose message was told at once
  (`Aqua.Crew.at_once?/1`), which is told at once too. It names
  no row: the batch is read from the thread's rows when it is delivered
  (`Arca.Cards.batch/2`).

  `canvas_send` is a put marked a send in a person's own thread or on
  their shelf, waiting to be told to their Aqua (`canvas_send/1`): its
  source is `<scope>:<person>` (`thread`), the scope being the workspace
  thread's id or the shelf's `daily:<athanor_id>`, so one waits at a time
  for a person's scope, its revision the scope's head revision the first
  send read, and its snapshot holds `scope`, `revision`, `person_id` and
  `origin`. It names no key or value: Aqua reads the state when it is
  told.

  `brain_forget` is one owed removal of a program's native session from
  its row's kept folder (`brain_forget/1`): a thread's `brain_session`
  cleared or its row deleted while a program held it. Its source is the
  thread (`thread`), its revision the session generation the thread held
  the session under, so a thread owes at most one removal per
  generation, and its snapshot holds `thread_id` (the holder's key),
  `row_id` (the program row whose folder holds the transcript), `session`
  (the native session) and `generation`. It outlives the thread: nothing of it is read again from
  the thread's rows.

  A record's snapshot is canonical JSON text (`Prima.JCS`): the record
  as stored is the record as recorded, byte for byte. A field with no
  value is left out of the text and reads back as nil.
  """

  @kinds ~w(schedule_outcome crew_request crew_reply workspace_open workspace_report card_send canvas_send brain_forget)
  @source_kinds ~w(schedule_occurrence message turn thread)
  @max_output_bytes 64 * 1024
  # A reply is delivered as a message to the asking thread, so it is cut
  # to the one bound every message passes (`Aqua.Runner.Admission`).
  @max_reply_bytes 32 * 1024
  @reply_outcomes ~w(done failed cancelled uncertain)
  # Aqua reports `done`; `error` is the server's, when Aqua could not run.
  @report_outcomes ~w(done error)
  # The files one report carries, as a message carries at most.
  @max_report_files 10
  @origins Prima.Origin.values()

  @enforce_keys [:source_kind, :source_id, :source_revision, :athanor_id, :kind, :snapshot]
  defstruct [:source_kind, :source_id, :source_revision, :athanor_id, :kind, :snapshot]

  @type t :: %__MODULE__{
          source_kind: String.t(),
          source_id: String.t(),
          source_revision: String.t(),
          athanor_id: String.t(),
          kind: String.t(),
          snapshot: %{String.t() => term()}
        }

  @typedoc "Which source, at which revision, a record or a receipt is about."
  @type source :: %{
          source_kind: String.t(),
          source_id: String.t(),
          source_revision: String.t()
        }

  @doc "The record kinds, a closed roster."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The source kinds a record may name, a closed roster."
  @spec source_kinds() :: [String.t()]
  def source_kinds, do: @source_kinds

  @doc "The cap on a `schedule_outcome` snapshot's `output`, in bytes."
  @spec max_output_bytes() :: pos_integer()
  def max_output_bytes, do: @max_output_bytes

  @doc "The cap on a `crew_reply` snapshot's `text`, in bytes."
  @spec max_reply_bytes() :: pos_integer()
  def max_reply_bytes, do: @max_reply_bytes

  @doc "The outcomes a `crew_reply` may carry, a closed roster."
  @spec reply_outcomes() :: [String.t()]
  def reply_outcomes, do: @reply_outcomes

  @doc "The outcomes a `workspace_report` may carry, a closed roster."
  @spec report_outcomes() :: [String.t()]
  def report_outcomes, do: @report_outcomes

  @doc "The most files a `workspace_report` carries."
  @spec max_report_files() :: pos_integer()
  def max_report_files, do: @max_report_files

  @doc """
  The record of a completed schedule occurrence, from what the finish
  read in its transaction: `occurrence` (`id`, `athanor_id`,
  `scheduled_for`, `execution_id`, `note_revision_read`), `schedule`
  (`id`, `updated_at`), the parsed `keep` pair `{keep_outcome,
  note_name}` and the run's raw `output`, kept only when the schedule
  asked to keep it.
  """
  @spec schedule_outcome(map()) :: t()
  def schedule_outcome(%{
        occurrence: %{id: occurrence_id, athanor_id: athanor_id} = occurrence,
        schedule: %{id: schedule_id, updated_at: %DateTime{} = updated},
        keep: {keep?, note_name},
        output: output
      })
      when is_binary(occurrence_id) and is_binary(athanor_id) and athanor_id != "" and
             is_binary(schedule_id) and is_boolean(keep?) do
    revision = instant(updated)
    {output, truncated?} = if keep?, do: output(output), else: {nil, false}

    %__MODULE__{
      source_kind: "schedule_occurrence",
      source_id: occurrence_id,
      source_revision: revision,
      athanor_id: athanor_id,
      kind: "schedule_outcome",
      snapshot: %{
        "output" => output,
        "truncated" => truncated?,
        "keep_outcome" => keep?,
        "note_name" => if(keep?, do: note_name(note_name)),
        "schedule_revision" => revision,
        "schedule_id" => schedule_id,
        "occurrence_id" => occurrence_id,
        "execution_id" => Map.get(occurrence, :execution_id),
        "scheduled_for" => instant(Map.fetch!(occurrence, :scheduled_for)),
        "note_revision_read" => revision_read(Map.get(occurrence, :note_revision_read))
      }
    }
  end

  @doc """
  The record of a hand-off to a crew member, from what the request's
  transaction wrote: `athanor_id`, the request row's `request_id` and
  `inserted_at`, `room_thread_id`, `member`, `task`, `options`,
  `person_id` and `origin`.
  """
  @spec crew_request(map()) :: t()
  def crew_request(%{
        athanor_id: athanor_id,
        request_id: request_id,
        inserted_at: %DateTime{} = inserted_at,
        room_thread_id: room_thread_id,
        member: member,
        task: task,
        options: options,
        person_id: person_id,
        origin: origin
      })
      when is_binary(athanor_id) and athanor_id != "" and is_binary(request_id) and
             request_id != "" and is_binary(room_thread_id) and room_thread_id != "" and
             is_binary(member) and member != "" and is_binary(task) and task != "" and
             is_map(options) and is_binary(person_id) and person_id != "" and
             origin in @origins do
    %__MODULE__{
      source_kind: "message",
      source_id: request_id,
      source_revision: instant(inserted_at),
      athanor_id: athanor_id,
      kind: "crew_request",
      snapshot: %{
        "room_thread_id" => room_thread_id,
        "request_id" => request_id,
        "member" => member,
        "task" => task,
        "options" => options,
        "person_id" => person_id,
        "origin" => Prima.Origin.to_wire(origin)
      }
    }
  end

  @doc """
  The record of a crew member's turn ending, from what its terminal
  transaction read: `athanor_id`, the turn's `turn_id` and `ended_at`,
  its reply address (`asking_thread_id`, `request_ids`), `member`,
  `outcome` (one of `reply_outcomes/0`), the final `text`, `person_id`
  and `origin`.
  """
  @spec crew_reply(map()) :: t()
  def crew_reply(%{
        athanor_id: athanor_id,
        turn_id: turn_id,
        ended_at: %DateTime{} = ended_at,
        asking_thread_id: asking_thread_id,
        request_ids: [_ | _] = request_ids,
        member: member,
        outcome: outcome,
        text: text,
        person_id: person_id,
        origin: origin
      })
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and turn_id != "" and
             is_binary(asking_thread_id) and asking_thread_id != "" and is_binary(member) and
             member != "" and outcome in @reply_outcomes and is_binary(text) and
             is_binary(person_id) and person_id != "" and origin in @origins do
    names!(request_ids, "request_ids")
    {text, truncated?} = cap(text, @max_reply_bytes)

    %__MODULE__{
      source_kind: "turn",
      source_id: turn_id,
      source_revision: instant(ended_at),
      athanor_id: athanor_id,
      kind: "crew_reply",
      snapshot: %{
        "asking_thread_id" => asking_thread_id,
        "request_ids" => request_ids,
        "member" => member,
        "outcome" => outcome,
        "text" => text,
        "truncated" => truncated?,
        "person_id" => person_id,
        "origin" => Prima.Origin.to_wire(origin)
      }
    }
  end

  @doc """
  The record of a workspace thread opened with an opening message, from
  what the opening's transaction wrote: `athanor_id`, `workspace_id`,
  the opening row's `opening_id` and `inserted_at`, `person_id` and
  `origin`.
  """
  @spec workspace_open(map()) :: t()
  def workspace_open(%{
        athanor_id: athanor_id,
        workspace_id: workspace_id,
        opening_id: opening_id,
        inserted_at: %DateTime{} = inserted_at,
        person_id: person_id,
        origin: origin
      })
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             workspace_id != "" and is_binary(opening_id) and opening_id != "" and
             is_binary(person_id) and person_id != "" and origin in @origins do
    %__MODULE__{
      source_kind: "thread",
      source_id: workspace_id,
      source_revision: instant(inserted_at),
      athanor_id: athanor_id,
      kind: "workspace_open",
      snapshot: %{
        "workspace_id" => workspace_id,
        "opening_id" => opening_id,
        "person_id" => person_id,
        "origin" => Prima.Origin.to_wire(origin)
      }
    }
  end

  @doc """
  The record of a thread's batch of a canvas's acts, from what the
  writing transaction read: `athanor_id`, `thread_id`, `sent_at` (the
  send's instant, or the landing's), `person_id` and `origin`, and
  `at_once`, true when it is the rest of a batch told at once.
  """
  @spec card_send(map()) :: t()
  def card_send(
        %{
          athanor_id: athanor_id,
          thread_id: thread_id,
          sent_at: %DateTime{} = sent_at,
          person_id: person_id,
          origin: origin
        } = attrs
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             thread_id != "" and is_binary(person_id) and person_id != "" and origin in @origins do
    at_once = if Map.get(attrs, :at_once) == true, do: %{"at_once" => true}, else: %{}

    %__MODULE__{
      source_kind: "thread",
      source_id: thread_id,
      source_revision: instant(sent_at),
      athanor_id: athanor_id,
      kind: "card_send",
      snapshot:
        Map.merge(at_once, %{
          "thread_id" => thread_id,
          "person_id" => person_id,
          "origin" => Prima.Origin.to_wire(origin)
        })
    }
  end

  @doc """
  The record of a put marked a send in an own thread or on the shelf,
  from what the put's transaction read: `athanor_id`, `scope`,
  `person_id`, `origin` and `revision`, the scope's head revision read
  before the put's write.
  """
  @spec canvas_send(map()) :: t()
  def canvas_send(%{
        athanor_id: athanor_id,
        scope: scope,
        person_id: person_id,
        origin: origin,
        revision: revision
      })
      when is_binary(athanor_id) and athanor_id != "" and is_binary(scope) and scope != "" and
             is_binary(person_id) and person_id != "" and origin in @origins and
             is_integer(revision) and revision >= 0 do
    %__MODULE__{
      source_kind: "thread",
      source_id: scope <> ":" <> person_id,
      source_revision: Integer.to_string(revision),
      athanor_id: athanor_id,
      kind: "canvas_send",
      snapshot: %{
        "scope" => scope,
        "revision" => revision,
        "person_id" => person_id,
        "origin" => Prima.Origin.to_wire(origin)
      }
    }
  end

  @doc """
  The record of a workspace thread's state moved to an outcome, from what
  the moving transaction read: `athanor_id`, `workspace_id`, `title`,
  `turn_id` (the reporting turn; nil only for the server's `error`
  report of an opening refused before any turn started, which then names
  that opening, `opening_id`), `moved_at`,
  `outcome` (one of `report_outcomes/0`), `summary`, `attachments`
  (`[%{"message_id", "stored_name"}]`, at most `max_report_files/0`),
  `read_threads` (thread ids), `person_id` and `origin`.
  """
  @spec workspace_report(map()) :: t()
  def workspace_report(
        %{
          athanor_id: athanor_id,
          workspace_id: workspace_id,
          title: title,
          turn_id: turn_id,
          moved_at: %DateTime{} = moved_at,
          outcome: outcome,
          summary: summary,
          attachments: attachments,
          read_threads: read_threads,
          person_id: person_id,
          origin: origin
        } = report
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             workspace_id != "" and is_binary(title) and
             ((is_binary(turn_id) and turn_id != "") or
                (is_nil(turn_id) and outcome == "error" and
                   is_binary(:erlang.map_get(:opening_id, report)))) and
             outcome in @report_outcomes and is_binary(summary) and is_list(attachments) and
             length(attachments) <= @max_report_files and is_list(read_threads) and
             is_binary(person_id) and person_id != "" and origin in @origins do
    files!(attachments)
    {summary, truncated?} = cap(summary, @max_reply_bytes)

    %__MODULE__{
      source_kind: "thread",
      source_id: workspace_id,
      source_revision: instant(moved_at),
      athanor_id: athanor_id,
      kind: "workspace_report",
      snapshot: %{
        "workspace_id" => workspace_id,
        "title" => title,
        "turn_id" => turn_id,
        "opening_id" => Map.get(report, :opening_id),
        "outcome" => outcome,
        "summary" => summary,
        "truncated" => truncated?,
        "attachments" => attachments,
        "read_threads" => thread_ids!(read_threads),
        "person_id" => person_id,
        "origin" => Prima.Origin.to_wire(origin)
      }
    }
  end

  @doc """
  The record of a program's native session owed removal from its row's
  folder, from what the clearing transaction read of the thread before
  it cleared or deleted it: `athanor_id`, `thread_id`, `row_id`,
  `session` and `generation` (the thread's `brain_generation` the session
  was held under).
  """
  @spec brain_forget(map()) :: t()
  def brain_forget(%{
        athanor_id: athanor_id,
        thread_id: thread_id,
        row_id: row_id,
        session: session,
        generation: generation
      })
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             thread_id != "" and is_binary(row_id) and row_id != "" and is_binary(session) and
             session != "" and is_integer(generation) and generation >= 0 do
    %__MODULE__{
      source_kind: "thread",
      source_id: thread_id,
      source_revision: Integer.to_string(generation),
      athanor_id: athanor_id,
      kind: "brain_forget",
      snapshot: %{
        "thread_id" => thread_id,
        "row_id" => row_id,
        "session" => session,
        "generation" => generation
      }
    }
  end

  @doc """
  The ids of the threads a `workspace_report` snapshot records the
  reporting turn read, sorted; none for a snapshot that records none.
  """
  @spec report_threads(t()) :: [String.t()]
  def report_threads(%__MODULE__{kind: "workspace_report", snapshot: %{"read_threads" => ids}})
      when is_list(ids),
      do: ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq() |> Enum.sort()

  def report_threads(%__MODULE__{}), do: []

  # A file a report carries names a post of the workspace thread and the
  # blob stored under it, and nothing else.
  defp files!(attachments) do
    unless Enum.all?(attachments, &file?/1),
      do: raise(ArgumentError, "a report's attachments are {message_id, stored_name} pairs")

    :ok
  end

  defp file?(%{"message_id" => id, "stored_name" => name} = file)
       when map_size(file) == 2 and is_binary(id) and id != "" and is_binary(name) and name != "",
       do: true

  defp file?(_file), do: false

  defp names!(names, member) do
    unless Enum.all?(names, &(is_binary(&1) and &1 != "")),
      do: raise(ArgumentError, "a crew record's #{member} are non-empty strings")

    :ok
  end

  @doc """
  The pair a schedule's stored metadata states, `{keep_outcome,
  note_name}`: whether its outcome is kept and under which note name
  (nil for the schedule's id), the pair a `schedule_outcome` snapshot
  copies. Absent, empty or not a JSON object is `{false, nil}`, and so is
  any `keep_outcome` but `true`; JSON that does not decode is
  `{:error, :invalid_json}`.
  """
  @spec keep_pair(term()) :: {:ok, {boolean(), String.t() | nil}} | {:error, :invalid_json}
  def keep_pair(metadata) do
    with {:ok, stored} <- stored_metadata(metadata) do
      case stored do
        %{"keep_outcome" => true} = wants -> {:ok, {true, note_name(wants["note_name"])}}
        _ -> {:ok, {false, nil}}
      end
    end
  end

  defp stored_metadata(%{} = decoded), do: {:ok, decoded}
  defp stored_metadata(nil), do: {:ok, %{}}
  defp stored_metadata(""), do: {:ok, %{}}

  defp stored_metadata(json) when is_binary(json) do
    case Prima.Json.decode(json) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      {:ok, _other} -> {:ok, %{}}
      {:error, :invalid_json} -> {:error, :invalid_json}
    end
  end

  defp stored_metadata(_other), do: {:ok, %{}}

  @doc "Which source, at which revision, `record` is about."
  @spec source(t()) :: source()
  def source(%__MODULE__{} = record),
    do: Map.take(record, [:source_kind, :source_id, :source_revision])

  @doc """
  The revision a `schedule_outcome` snapshot says its run read the note
  at, or `:absent` for a run that read none.
  """
  @spec note_revision_read(t()) :: non_neg_integer() | :absent
  def note_revision_read(%__MODULE__{snapshot: %{"note_revision_read" => read}})
      when is_integer(read) and read >= 0,
      do: read

  def note_revision_read(%__MODULE__{}), do: :absent

  @doc "The snapshot as the canonical JSON text it is stored as."
  @spec encode_snapshot(t()) :: {:ok, String.t()} | {:error, :unencodable}
  def encode_snapshot(%__MODULE__{snapshot: snapshot}) when is_map(snapshot) do
    # JCS has no null: a field with no value is left out, and reads back
    # as nil.
    case snapshot |> Map.reject(fn {_key, value} -> is_nil(value) end) |> Prima.JCS.encode() do
      {:ok, text} -> {:ok, text}
      {:error, _reason} -> {:error, :unencodable}
    end
  end

  @doc """
  The record a stored row holds: its key columns and its snapshot text.
  A row whose kind is not one of `kinds/0` or whose snapshot is not a
  JSON object is `{:error, :unreadable}`.
  """
  @spec from_stored(map()) :: {:ok, t()} | {:error, :unreadable}
  def from_stored(%{
        source_kind: source_kind,
        source_id: source_id,
        source_revision: source_revision,
        athanor_id: athanor_id,
        kind: kind,
        snapshot: text
      })
      when kind in @kinds and source_kind in @source_kinds and is_binary(text) do
    case Prima.Json.decode(text) do
      {:ok, %{} = snapshot} ->
        {:ok,
         %__MODULE__{
           source_kind: source_kind,
           source_id: source_id,
           source_revision: source_revision,
           athanor_id: athanor_id,
           kind: kind,
           snapshot: snapshot
         }}

      _ ->
        {:error, :unreadable}
    end
  end

  def from_stored(_row), do: {:error, :unreadable}

  defp revision_read(read) when is_integer(read) and read >= 0, do: read
  defp revision_read(nil), do: "absent"

  defp thread_ids!(ids) do
    unless Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: raise(ArgumentError, "a report's read threads are thread ids")

    ids |> Enum.uniq() |> Enum.sort()
  end

  defp note_name(name) when is_binary(name) and name != "", do: name
  defp note_name(_), do: nil

  defp instant(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp output(nil), do: {nil, false}
  defp output(text) when is_binary(text), do: cap(text, @max_output_bytes)
  defp output(value), do: value |> Prima.Json.safe_encode() |> cap(@max_output_bytes)

  defp cap(text, max) when byte_size(text) <= max, do: {text, false}
  defp cap(text, max), do: {whole(binary_part(text, 0, max)), true}

  defp whole(bin) do
    if String.valid?(bin), do: bin, else: whole(binary_part(bin, 0, byte_size(bin) - 1))
  end
end
