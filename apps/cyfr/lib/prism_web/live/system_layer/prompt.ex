# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Prompt do
  @moduledoc """
  The shape of a system layer prompt, held before anything is drawn.

      %{id: binary, kind: kind, action: Sanctum.Pairing.action() | nil, subject: map}

  `action` names the action the prompt confirms, from Sanctum's action
  table (`Sanctum.Pairing.actions/0`): a credential entry names
  one; a confirmation whose record this
  client could not read carries `nil`. Whether the change needs a fresh
  confirmation is decided where the change is, never by the prompt.
  `subject` is what the prompt shows and what its confirmation
  dispatches:

    * `:credential_entry` — `name`, the vault entry to create, and
      optionally `field`, the name its one field is stored under
      (`PrismWeb.VaultKey.default_field/0` when absent), created through `vault.create` as an `api_key`
      entry with the destination and disclosure the person enters in the
      prompt's form. A frame's own ask names `asker`, that frame
      (`asker?/1`), which the prompt's title and sentence name;
    * `:share` — the sharing sheet (`PrismWeb.SystemLayer.Share`), under
      the action `:credential_sharing`: exactly one source, `entry_id`,
      the person's own vault entry it shares, or `tincture`, the
      reference (`t:<publisher>.<name>`, no version) of their tincture,
      with its `name`, and `threads`, the shared
      threads the person sits in, each `%{id, name}` with the name the
      person reads (a pair's is the other person's), which the sheet offers
      beside everyone as the share's audience, and optionally `preset`,
      one `Share.preset?/2` admits (the administrator's setup's, a
      thread's, or a tincture's everyone), which only starts the sheet's
      choice. It creates the share through
      `share.create`. While it is shown the layer keeps the
      sheet's choice on it as `choice` (`Share.choice/2`); an arriving
      prompt carrying one is refused, so a choice ends with its prompt;
    * `:request` — a frame's request of one of the person's own acts,
      under the action `:approval`: `operation`, its name (`tool.action`),
      and `args`, the call that runs once the person approves it,
      `preview`, the JSON map of the `Prima.Confirmation.Preview` CYFR
      built of exactly that call, which is what the prompt shows,
      `asker`, the frame that asked: exactly its `name`, as the person's
      listing names the tincture, and its `ref`, a tincture reference,
      `request`, the request's id, which the prompt decides
      (`Cyfr.Requests.decide/3`) before it runs anything, and
      `frame_thread` and `frame_ref`, the thread (`:unbound` for none)
      and tincture its frame's credential row named as it asked, which
      the call runs under (`Sanctum.Context`), `bound`, the names of
      the arguments the operation's owner bound, each one of `args`
      (`Sanctum.Catalog.describe/3`), which the prompt shows first,
      `described`, the details the owner describes of the call, which
      the prompt shows beside the preview's, and `sentence`, the one the
      owner says of the call under the title, nil for none;
    * `:confirmation` — one pending confirmation as `confirmation.pending`
      lists it: its public `ref`, the `operation` and `action` it confirms,
      the `preview` the CYFR stored, its `expires_at`, the
      `methods` this client proves it by, the `words` its operation
      declares for a person (`Prima.Operation`), the `asker`, the client
      that asked as the record names it (its `kind` and, where the record
      holds one, its `name`), and `own`, whether this client asked for it.
      A client that asked but cannot read the list carries
      the ref, operation and expiry alone, the rest `nil`. The secret the
      asking request was answered never enters a prompt;
    * `:question` — a question to its person, under the action
      `:approval`, as `question.pending` lists it: its `ref`, its `state`
      (`open`, or `left` by a run nobody watched), the `entries` its card
      offers (`Sanctum.Questions.pending/2`: for a `credential` or
      `secret` line each its `name`, `allowed`, `suggested` and `named`
      (the entry its run named), and its `vault_entry_id` or `share_id`;
      none for any other line), and its
      preview (`Prima.Question.Preview`) read under the reader's own
      session: the asker's `publisher` and `name`, the `line` it asks to
      cross (`Prima.Question.Line`'s text) and its `title`, the reagent's
      own `summary` and `operation`, the run's `caller` (a caller's text,
      `Prima.Question.Caller`), the `deadline` it waits until, and whether
      a credential was `masked`, the `visitor`'s name when the run is a
      visit of a shared tincture (else nil), whether the tincture is
      `shared`, and the title of the `thread` whose turn asks (nil for a
      run no turn started); and `caller_name`, the name the person reads for the
      schedule, webhook or API key that started the run (else nil).
      While it is held the layer keeps the
      card's choice on it as `choice` (`PrismWeb.SystemLayer.Question`),
      as `said` why its answer was refused or its choice cleared, and
      `unread` while its last read failed;
    * `:schedule_answer` — how a run ended of a schedule the person set
      (`schedule.answers`), under no action: its `ref`, the answer's id,
      its `schedule_id`, the schedule's `name`, how it `ended` (`answer`,
      `error`, `failed`, `gone` or `unread`), the moment the card says with
      that (`at`), and its `text`;
    * `:ask` — a page's own yes or no, with no record and no passkey
      (`ask/2`): the `title`, `sentence` (nil when the title says it all)
      and `label` the card says, the `lines` it lists where it has any, the
      last on its one act, and what that act sends back, held here and
      never drawn: the page's `event` with its `params`, to `to`, the
      view (its pid) or the component (`{pid, cid}`) that asked.

  A prompt the layer put away carries `away`, which the layer alone
  sets, while it waits to be brought back (`PrismWeb.SystemLayer`).

  Anything else is refused as `:invalid_prompt`: nothing is drawn.
  """

  @kinds [:credential_entry, :share, :request, :confirmation, :question, :schedule_answer, :ask]
  @keys [:id, :kind, :action, :subject]
  @max_id_bytes 128

  @field_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/

  @methods ~w(passkey device)

  # A question's preview as the card draws it (`Prima.Question.Preview`),
  # beside its ref.
  @question_fields [
    :publisher,
    :name,
    :line,
    :title,
    :summary,
    :operation,
    :caller,
    :deadline,
    :masked,
    :visitor,
    :thread,
    :shared
  ]
  @question_ref ~r/\A[A-Za-z0-9_-]{1,64}\z/

  @typedoc "What a prompt asks for."
  @type kind ::
          :credential_entry
          | :share
          | :request
          | :confirmation
          | :question
          | :schedule_answer
          | :ask

  @typedoc "A prompt."
  @type t :: %{
          optional(:choice) => map(),
          required(:id) => String.t(),
          required(:kind) => kind(),
          required(:action) => Sanctum.Pairing.action() | nil,
          required(:subject) => map()
        }

  @doc "The kinds of prompt the layer draws."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  `term` held to a prompt's shape: `{:ok, prompt}` with a credential
  entry's `field` filled in, or `{:error, :invalid_prompt}`.
  """
  @spec validate(term()) :: {:ok, t()} | {:error, :invalid_prompt}
  def validate(%{id: id, kind: kind, action: action, subject: %{} = subject} = prompt)
      when map_size(prompt) == length(@keys) and is_binary(id) and id != "" and
             byte_size(id) <= @max_id_bytes and kind in @kinds do
    with :ok <- action(kind, action),
         {:ok, subject} <- subject(kind, subject) do
      {:ok, %{id: id, kind: kind, action: action, subject: subject}}
    end
  end

  def validate(_other), do: {:error, :invalid_prompt}

  @doc "The id a refusal is reported under: the prompt's own when it has one."
  @spec id_of(term()) :: String.t() | nil
  def id_of(%{id: id}) when is_binary(id), do: id
  def id_of(_other), do: nil

  @doc "The id of the confirmation prompt for the record `ref` names: one per record."
  @spec confirmation_id(String.t()) :: String.t()
  def confirmation_id(ref) when is_binary(ref), do: "confirmation-" <> ref

  @doc """
  The `:confirmation` prompt for `entry`, one `confirmation.pending` entry
  (atom keys, as the operation answers it), or for a bare `%{ref:,
  operation:, expires_at:}` when the list could not be read; `own` says
  whether this client asked for it. `{:error, :invalid_prompt}` for
  anything else.
  """
  @spec confirmation(map(), boolean()) :: {:ok, t()} | {:error, :invalid_prompt}
  def confirmation(%{ref: ref} = entry, own) when is_binary(ref) and is_boolean(own) do
    subject =
      entry
      |> Map.take([
        :ref,
        :operation,
        :preview,
        :expires_at,
        :methods,
        :words,
        :asker
      ])
      |> Map.put(:action, Map.get(entry, :action))
      |> Map.put(:own, own)

    validate(%{
      id: confirmation_id(ref),
      kind: :confirmation,
      action: action_named(Map.get(entry, :action)),
      subject: subject
    })
  end

  def confirmation(_entry, _own), do: {:error, :invalid_prompt}

  @doc "The id of the question prompt for the question `ref` names: one per question."
  @spec question_id(String.t()) :: String.t()
  def question_id(ref) when is_binary(ref), do: "question-" <> ref

  @doc """
  The `:question` prompt for `entry`, one `question.pending` entry: its
  `ref` and its `preview`'s JSON map (`Prima.Question.Preview.to_json/1`).
  `{:error, :invalid_prompt}` for anything else.
  """
  @spec question(map()) :: {:ok, t()} | {:error, :invalid_prompt}
  def question(%{ref: ref, state: state, entries: entries, preview: %{} = preview} = entry)
      when is_binary(ref) do
    subject =
      @question_fields
      |> Map.new(&{&1, Map.get(preview, Atom.to_string(&1))})
      |> Map.merge(%{
        ref: ref,
        state: state,
        entries: entries,
        caller_name: Map.get(entry, :caller_name)
      })
      |> Map.update!(:deadline, &instant/1)

    validate(%{id: question_id(ref), kind: :question, action: :approval, subject: subject})
  end

  def question(_entry), do: {:error, :invalid_prompt}

  @doc "The id of the card for what a schedule's run answered: one per schedule."
  @spec schedule_answer_id(String.t()) :: String.t()
  def schedule_answer_id(schedule_id) when is_binary(schedule_id),
    do: "schedule-answer-" <> schedule_id

  @doc """
  The `:schedule_answer` prompt for `entry`, one `schedule.answers` entry.
  Its moment is when the run ended, or, for one that gave no answer, when
  it was due. `{:error, :invalid_prompt}` for anything else.
  """
  @spec schedule_answer(map()) :: {:ok, t()} | {:error, :invalid_prompt}
  def schedule_answer(%{answer_id: ref, schedule_id: id} = entry) when is_binary(id) do
    validate(%{
      id: schedule_answer_id(id),
      kind: :schedule_answer,
      action: nil,
      subject: %{
        ref: ref,
        schedule_id: id,
        name: entry.name,
        at: instant(if(entry.ended == "failed", do: entry.due_at, else: entry.ran_at)),
        ended: entry.ended,
        text: entry.text
      }
    })
  end

  def schedule_answer(_entry), do: {:error, :invalid_prompt}

  @doc """
  The `:ask` prompt for a page's yes or no: `ask`'s `title`, `sentence`
  (nil for none), `label` and `event`, and its `params` (none when absent), sent back to
  `to` on the card's act. A `made_at` instant names, in the title, when
  the thing asked about was made, for one that is otherwise like another;
  `lines` are what it lists (a `detail`'s, `Sanctum.Catalog`);
  `safe: true` marks an act that takes nothing away, whose button is not
  drawn as a danger; `keep: true` an act that cancels something, whose
  no then reads "Keep it", never a second Cancel. `{:error, :invalid_prompt}` for anything else.
  """
  @spec ask(map(), pid() | {pid(), struct()}) ::
          {:ok, t()} | {:error, :invalid_prompt}
  def ask(%{} = ask, to) do
    validate(%{
      id: "ask-#{System.unique_integer([:positive])}",
      kind: :ask,
      action: nil,
      subject:
        ask
        |> Map.take([:title, :sentence, :label, :event])
        |> Prima.MapUtil.put_present(:made_at, Map.get(ask, :made_at))
        |> Prima.MapUtil.put_present(:lines, Map.get(ask, :lines))
        |> Prima.MapUtil.put_present(:safe, if(Map.get(ask, :safe) == true, do: true))
        |> Prima.MapUtil.put_present(:keep, if(Map.get(ask, :keep) == true, do: true))
        |> Map.put(:params, Map.get(ask, :params, %{}))
        |> Map.put(:to, to)
    })
  end

  def ask(_ask, _to), do: {:error, :invalid_prompt}

  defp instant(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, 0} -> at
      _unread -> nil
    end
  end

  defp instant(_text), do: nil

  # The table's action an entry's `action` spells, or none.
  defp action_named(name) when is_binary(name),
    do: Enum.find(Sanctum.Pairing.actions(), &(Atom.to_string(&1) == name))

  defp action_named(_name), do: nil

  defp action(:confirmation, nil), do: :ok

  defp action(kind, action) when kind in [:credential_entry, :confirmation] do
    if action in Sanctum.Pairing.actions(), do: :ok, else: {:error, :invalid_prompt}
  end

  defp action(:share, :credential_sharing), do: :ok
  defp action(:request, :approval), do: :ok
  defp action(:question, :approval), do: :ok
  defp action(kind, nil) when kind in [:ask, :schedule_answer], do: :ok

  defp action(_kind, _action), do: {:error, :invalid_prompt}

  defp subject(
         :request,
         %{
           operation: operation,
           args: args,
           preview: preview,
           asker: asker,
           request: request,
           frame_thread: thread,
           frame_ref: ref,
           bound: bound,
           described: described,
           sentence: sentence
         } = subject
       )
       when map_size(subject) == 10 and is_map(args) and
              not is_struct(args) and is_list(bound) and is_map(described) and
              not is_struct(described) and (is_nil(sentence) or is_binary(sentence)) do
    if Prima.OperationName.parse(operation) != :error and
         Enum.all?(bound, &is_map_key(args, &1)) and
         Prima.TinctureWire.request_id?(request) and frame_thread?(thread) and frame_ref?(ref) and
         match?(
           {:ok, %Prima.Confirmation.Preview{operation: ^operation}},
           Prima.Confirmation.Preview.decode(preview)
         ) and asker?(asker),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(:credential_entry, %{name: name} = subject)
       when is_binary(name) and name != "" do
    field = Map.get(subject, :field, PrismWeb.VaultKey.default_field())
    asker = Map.get(subject, :asker)

    if map_size(Map.drop(subject, [:name, :field, :asker])) == 0 and
         is_binary(field) and Regex.match?(@field_name, field) and
         (is_nil(asker) or asker?(asker)),
       do: {:ok, Prima.MapUtil.put_present(%{name: name, field: field}, :asker, asker)},
       else: {:error, :invalid_prompt}
  end

  defp subject(:share, %{name: name, threads: threads} = subject)
       when is_binary(name) and name != "" and is_list(threads) do
    {source, rest} = Map.split(subject, [:entry_id, :tincture])
    preset = Map.drop(rest, [:name, :threads])

    if share_source?(source) and Enum.all?(threads, &thread?/1) and
         (preset == %{} or
            (map_size(preset) == 1 and
               PrismWeb.SystemLayer.Share.preset?(Map.get(preset, :preset), source))),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(
         :confirmation,
         %{ref: ref, operation: operation, expires_at: %DateTime{}, own: own} = subject
       )
       when is_boolean(own) do
    optional = Map.drop(subject, [:ref, :operation, :expires_at, :own])

    if Prima.Confirmation.ref?(ref) and Prima.OperationName.parse(operation) != :error and
         Enum.all?(optional, &optional_field?/1),
       do:
         {:ok,
          Map.merge(
            %{action: nil, preview: nil, methods: nil, words: nil, asker: nil},
            subject
          )},
       else: {:error, :invalid_prompt}
  end

  defp subject(
         :question,
         %{
           ref: ref,
           state: state,
           entries: entries,
           deadline: %DateTime{},
           masked: masked,
           visitor: visitor,
           thread: thread,
           shared: shared,
           caller_name: caller_name
         } = subject
       )
       when map_size(subject) == length(@question_fields) + 4 and is_binary(ref) and
              state in ["open", "left"] and is_list(entries) and is_boolean(masked) and
              (is_nil(visitor) or is_binary(visitor)) and is_boolean(shared) and
              (is_nil(thread) or is_binary(thread)) and
              (is_nil(caller_name) or is_binary(caller_name)) do
    named = Map.take(subject, [:publisher, :name, :title, :caller])

    if Regex.match?(@question_ref, ref) and Enum.all?(named, fn {_key, text} -> ref?(text) end) and
         text?(subject.summary) and text?(subject.operation) and
         match?({:ok, _line}, Prima.Question.Line.decode(subject.line)) and
         match?({:ok, _caller}, Prima.Question.Caller.decode(subject.caller)) and
         Enum.all?(entries, &offered_entry?/1),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(:schedule_answer, %{at: %DateTime{}, ended: ended} = subject)
       when map_size(subject) == 6 and ended in ["answer", "error", "failed", "gone", "unread"] do
    if ref?(subject.ref) and ref?(subject.schedule_id) and ref?(subject.name) and
         text?(subject.text),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(:ask, %{made_at: made_at} = subject) do
    with %DateTime{} <- made_at,
         {:ok, rest} <- subject(:ask, Map.delete(subject, :made_at)),
         do: {:ok, Map.put(rest, :made_at, made_at)},
         else: (_invalid -> {:error, :invalid_prompt})
  end

  defp subject(:ask, %{lines: [_ | _] = lines} = subject) do
    with {:ok, rest} <- subject(:ask, Map.delete(subject, :lines)),
         do: {:ok, Map.put(rest, :lines, lines)}
  end

  defp subject(:ask, %{safe: true} = subject) do
    with {:ok, rest} <- subject(:ask, Map.delete(subject, :safe)),
         do: {:ok, Map.put(rest, :safe, true)}
  end

  defp subject(:ask, %{keep: true} = subject) do
    with {:ok, rest} <- subject(:ask, Map.delete(subject, :keep)),
         do: {:ok, Map.put(rest, :keep, true)}
  end

  defp subject(
         :ask,
         %{title: title, sentence: sentence, label: label, event: event, params: params, to: to} =
           subject
       )
       when map_size(subject) == 6 and is_map(params) and not is_struct(params) do
    if Enum.all?([title, label, event], &ref?/1) and (is_nil(sentence) or ref?(sentence)) and
         Enum.all?(Map.keys(params), &is_binary/1) and reply_to?(to),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(_kind, _subject), do: {:error, :invalid_prompt}

  # A share's one source: a vault entry's id, or a tincture's reference
  # with no version (a share is of the tincture, every version).
  defp share_source?(%{entry_id: id} = source) when map_size(source) == 1, do: ref?(id)

  defp share_source?(%{tincture: reference} = source)
       when map_size(source) == 1 and is_binary(reference),
       do:
         match?({:ok, %Prima.EntryRef{kind: "t", version: nil}}, Prima.EntryRef.parse(reference))

  defp share_source?(_source), do: false

  defp reply_to?(pid) when is_pid(pid), do: true
  defp reply_to?({pid, %Phoenix.LiveComponent.CID{}}) when is_pid(pid), do: true
  defp reply_to?(_to), do: false

  # The thread and tincture of the frame whose call it is, read from its
  # credential's row as it asked: a thread, or `:unbound` for a frame no
  # thread runs, and the tincture's pinned reference.
  defp frame_thread?(:unbound), do: true
  defp frame_thread?(thread), do: is_binary(thread) and thread != ""

  defp frame_ref?(%{publisher: publisher, name: name, version: version} = ref),
    do: map_size(ref) == 3 and is_binary(publisher) and is_binary(name) and is_binary(version)

  defp frame_ref?(_ref), do: false

  # A text the card draws: a string, which a summary may leave empty.
  defp text?(text), do: is_binary(text) and String.valid?(text)

  # An entry a question's card offers: its name, whether an answer allows
  # it, whether it is the athanor's default and whether its run named it,
  # and one own entry's or share's id.
  defp offered_entry?(%{name: name, allowed: allowed, suggested: suggested, named: named} = entry)
       when is_boolean(allowed) and is_boolean(suggested) and is_boolean(named) do
    text?(name) and
      case entry do
        %{vault_entry_id: id} when not is_map_key(entry, :share_id) -> ref?(id)
        %{share_id: id} when not is_map_key(entry, :vault_entry_id) -> ref?(id)
        _neither -> false
      end
  end

  defp offered_entry?(_entry), do: false

  @doc """
  Whether `asker` names a frame that asked: exactly its `name`, 1 to 128
  characters, and its `ref`, a tincture reference.
  """
  @spec asker?(term()) :: boolean()
  def asker?(%{name: name, ref: ref} = asker) when map_size(asker) == 2 do
    is_binary(name) and name != "" and String.length(name) <= 128 and
      match?({:ok, %Prima.EntryRef{kind: "t"}}, Prima.EntryRef.parse(ref))
  end

  def asker?(_asker), do: false

  defp thread?(%{id: id, name: name} = thread),
    do: map_size(thread) == 2 and ref?(id) and is_binary(name) and name != ""

  defp thread?(_thread), do: false

  defp ref?(ref), do: is_binary(ref) and ref != ""

  # A confirmation's fields beyond its ref, operation and expiry: absent,
  # or the shape `confirmation.pending` answers.
  defp optional_field?({_key, nil}), do: true
  defp optional_field?({:action, action}), do: is_binary(action)
  defp optional_field?({:preview, %{"operation" => op}}), do: is_binary(op)

  defp optional_field?({:asker, %{"kind" => kind} = asker}),
    do: is_binary(kind) and (not is_map_key(asker, "name") or is_binary(asker["name"]))

  defp optional_field?({:methods, methods}),
    do: is_list(methods) and Enum.all?(methods, &(&1 in @methods))

  defp optional_field?({:words, %{title: title, sentence: sentence}}),
    do: is_binary(title) and is_binary(sentence)

  defp optional_field?(_field), do: false
end
