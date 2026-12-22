# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Brain.Wire do
  @moduledoc """
  The brain wire, version 17, the holder's side (`Opus.Brain`): one JSON
  object per line over a brain driver's `run` session, commands from the
  holder and events from the driver. `tests/fixtures/brain_wire.json` binds
  this module and every driver's side (`apps/locus/keeper/internal/brainwire`,
  which `cmd/cyfr-claude-code`, `cmd/cyfr-codex` and `cmd/cyfr-acp` share)
  to the same lines; its `comment` is the protocol's statement.

  A line is read strictly: one object, at most `max_line_bytes/0` bytes,
  its `t` a message of its direction, its members exactly that message's,
  each of its type, every id non-empty and at most `max_id_bytes/0`
  bytes, every list at most `max_list/0` entries. Every line from the box
  is the program's word, since the harness runs under the driver's uid
  and can write as it does: a line that does not read is refused, and
  the holder ends the session on it. A command is held to the same reading
  before it is written, so the holder writes nothing a driver would not
  read.
  """

  @version 17
  @max_line_bytes 1_048_576
  @max_id_bytes 256
  @max_list 1_000
  # What an own tool's `detail` holds at most: what its run does or did.
  @max_detail_bytes 2_048
  # What a program's question's words hold at most, its options' and its
  # fields' too; and how many options and fields one holds.
  @max_question_bytes 8_192
  @max_options 16
  # A program's version and its bound (the vector's `program_version`):
  # three dotted numbers, then only ASCII letters, digits, `.`, `+` and
  # `-`, so no address or credential rides in one.
  @program_version ~r/^([0-9]+)\.([0-9]+)\.([0-9]+)[A-Za-z0-9.+-]*\z/
  @max_version_bytes 64
  # A driver's bounds on its program's version read and on its updater
  # (the vector's `version_wait_ms` and `update_wait_ms`).
  @version_wait_ms 60_000
  @update_wait_ms 600_000
  # A driver's bounds on a check's one message and on a whole status (the
  # vector's `check_wait_ms` and `status_wait_ms`).
  @check_wait_ms 50_000
  @status_wait_ms 50_000
  @tool_name_bytes 1..128
  # A start's tools as the line writes them, at most three quarters of it:
  # the rest is for what a line carries beside them, a start's instructions
  # first.
  @max_tools_bytes 786_432

  @config %{
    "model" => :string,
    "effort" => :string,
    "access" => :string
  }
  @counts ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens)
  @accountings ~w(complete partial unavailable)
  @stops ~w(end_turn limit cancelled error)
  @phases ~w(start end)
  # What a run of the program's own tool does, as its driver reads the
  # tool: `other` for one it does not know.
  @kinds ~w(read edit run search fetch other)
  # What a `status` says: how the program stands, of its account, and what
  # the driver does with it by a documented way; and what an `updated` did.
  @programs ~w(missing blocked outdated available unknown)
  @accounts ~w(signed_in key signed_out not_needed unknown)
  @offers ~w(install update check)
  @changes ~w(installed changed unchanged unknown)
  @error_types ~w(invalid_request authentication rate_limited usage_limited overloaded timed_out
                  provider_error unknown_model)
  # What a refusal that is no plain one says (`refusals/0`).
  @refusals ~w(unsupported uncertain skipped)
  @media_types %{
    "image" => ~w(image/jpeg image/png image/gif image/webp),
    "document" => ~w(application/pdf)
  }
  @native ~w(text said own ask question unasked usage idle error)
  # What a program's question is, what each of its options is, the types of
  # a form's fields, and what a reply does.
  @question_kinds ~w(permission choice form)
  @option_kinds ~w(allow_once allow_always reject_once reject_always other)
  @field_types ~w(string number integer boolean enum enums)
  @formats ~w(email uri date date-time)
  @outcomes ~w(chosen submitted declined)
  # What a driver's `ending` may say of its end, its own finding and never
  # the program's words (`endings/0`).
  @endings ~w(unanswered uncertain asked servers_unlisted refused outdated unsupported ended
              unrunnable unreadable unfit too_many_tools broken)

  @commands %{
    "start" =>
      {~w(t gen config), ~w(session system pending tools),
       %{
         "gen" => :count,
         "config" => :config,
         "session" => :id,
         "system" => :string,
         "pending" => :ids,
         "tools" => :tools
       }},
    "work" => {~w(t id work), [], %{"id" => :id, "work" => :id}},
    "post" =>
      {~w(t id work content), ~w(context),
       %{"id" => :id, "work" => :id, "content" => :content, "context" => :content}},
    "answer" =>
      {~w(t id ask content is_error), [],
       %{"id" => :id, "ask" => :id, "content" => :string, "is_error" => :boolean}},
    "models" => {~w(t id), [], %{"id" => :id}},
    "forget" => {~w(t id session), [], %{"id" => :id, "session" => :id}},
    "update" => {~w(t id), [], %{"id" => :id}},
    "check" => {~w(t id), ~w(model), %{"id" => :id, "model" => :id}},
    "status" => {~w(t id), [], %{"id" => :id}},
    "reply" =>
      {~w(t id question outcome), ~w(choice form),
       %{
         "id" => :id,
         "question" => :id,
         "outcome" => :outcome,
         "choice" => :id,
         "form" => :object
       }}
  }

  @events %{
    "hello" => {~w(t v driver boot), [], %{"v" => :count, "driver" => :id, "boot" => :id}},
    "started" =>
      {~w(t session fresh held), ~w(account version),
       %{
         "session" => :id,
         "fresh" => :boolean,
         "held" => :ids,
         "account" => :signed_out,
         "version" => :id
       }},
    "gone" => {~w(t), [], %{}},
    "accepted" => {~w(t id), [], %{"id" => :id}},
    "later" => {~w(t id), [], %{"id" => :id}},
    "refused" =>
      {~w(t id reason), ~w(why account program version),
       %{
         "id" => :id,
         "reason" => :string,
         "why" => :refusal,
         "account" => :signed_out,
         "program" => :program,
         "version" => :id
       }},
    "text" =>
      {~w(t gen message delta), ~w(work),
       %{"gen" => :count, "work" => :id, "message" => :id, "delta" => :string}},
    "said" =>
      {~w(t gen message text), ~w(work),
       %{"gen" => :count, "work" => :id, "message" => :id, "text" => :string}},
    "own" =>
      {~w(t gen call name kind phase), ~w(work detail),
       %{
         "gen" => :count,
         "work" => :id,
         "call" => :id,
         "name" => :string,
         "kind" => :kind,
         "phase" => :phase,
         "detail" => :detail
       }},
    "ask" =>
      {~w(t gen ask name arguments), ~w(work),
       %{"gen" => :count, "work" => :id, "ask" => :id, "name" => :string, "arguments" => :object}},
    "question" =>
      {~w(t gen question kind decline), ~w(work text options form about),
       %{
         "gen" => :count,
         "work" => :id,
         "question" => :id,
         "kind" => :question_kind,
         "text" => :text,
         "decline" => :boolean,
         "options" => :options,
         "form" => :form,
         "about" => :about
       }},
    "unasked" =>
      {~w(t gen question), ~w(work), %{"gen" => :count, "work" => :id, "question" => :id}},
    "usage" =>
      {~w(t gen accounting), ~w(work result total models),
       %{
         "gen" => :count,
         "work" => :id,
         "result" => :id,
         "total" => :id,
         "accounting" => :accounting,
         "models" => :model_counts
       }},
    "idle" =>
      {~w(t gen answered stop), ~w(work),
       %{"gen" => :count, "work" => :id, "answered" => :ids, "stop" => :stop}},
    "error" =>
      {~w(t gen type message), ~w(work),
       %{"gen" => :count, "work" => :id, "type" => :error_type, "message" => :string}},
    "models" =>
      {~w(t id models access), ~w(default),
       %{"id" => :id, "models" => :models, "access" => :choices, "default" => :id}},
    "status" =>
      {~w(t id program offers), ~w(version account plan connections),
       %{
         "id" => :id,
         "program" => :program,
         "offers" => :offers,
         "version" => :id,
         "account" => :account,
         "plan" => :plan,
         "connections" => :ids
       }},
    "forgot" => {~w(t id session), [], %{"id" => :id, "session" => :id}},
    "updated" =>
      {~w(t id change), ~w(before after),
       %{"id" => :id, "change" => :change, "before" => :id, "after" => :id}},
    "ready" => {~w(t id), [], %{"id" => :id}},
    "ending" => {~w(t why), [], %{"why" => :why}}
  }

  @typedoc "A command or an event as it reads: its JSON object, string keys."
  @type message :: %{required(String.t()) => term()}

  @typedoc "Why a line does not read: it is no message of its direction, or past a bound."
  @type refusal :: :unreadable | :unknown | :too_large

  @doc "The wire's version, the one a driver's `hello` names."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The most bytes one line may hold, either way."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @doc "The most bytes one id may hold."
  @spec max_id_bytes() :: pos_integer()
  def max_id_bytes, do: @max_id_bytes

  @doc "The most entries one list may hold."
  @spec max_list() :: pos_integer()
  def max_list, do: @max_list

  @doc "The most bytes an own tool's `detail` may hold."
  @spec max_detail_bytes() :: pos_integer()
  def max_detail_bytes, do: @max_detail_bytes

  @doc """
  `word` as a program's version, as a `started`'s `version` and an
  `updated`'s `before` and `after` carry it: the word itself when it
  matches `version_pattern/0` whole and is at most `max_version_bytes/0`
  bytes, nil, no version, for anything else.
  """
  @spec program_version(term()) :: String.t() | nil
  def program_version(word) when is_binary(word) and byte_size(word) <= @max_version_bytes,
    do: if(Regex.match?(@program_version, word), do: word)

  def program_version(_word), do: nil

  @doc "The grammar of a program's version (`program_version/1`), as its pattern's source."
  @spec version_pattern() :: String.t()
  def version_pattern, do: Regex.source(@program_version)

  @doc "The most bytes a program's version may hold."
  @spec max_version_bytes() :: pos_integer()
  def max_version_bytes, do: @max_version_bytes

  @doc "How long a driver gives its program to name its version, in milliseconds."
  @spec version_wait_ms() :: pos_integer()
  def version_wait_ms, do: @version_wait_ms

  @doc "How long a driver gives its program's updater to end, in milliseconds."
  @spec update_wait_ms() :: pos_integer()
  def update_wait_ms, do: @update_wait_ms

  @doc "How long a driver gives its program to answer a check's message, in milliseconds."
  @spec check_wait_ms() :: pos_integer()
  def check_wait_ms, do: @check_wait_ms

  @doc "How long a driver gives a whole status, in milliseconds."
  @spec status_wait_ms() :: pos_integer()
  def status_wait_ms, do: @status_wait_ms

  @doc """
  The messages of one direction, `:commands` or `:events`, each as its
  `{fields, optional, types}`.
  """
  @spec messages(:commands | :events) :: %{String.t() => {[String.t()], [String.t()], map()}}
  def messages(:commands), do: @commands
  def messages(:events), do: @events

  @doc "The members a `start`'s `config` may hold, each with its type."
  @spec config() :: %{String.t() => atom()}
  def config, do: @config

  @doc "The four counts a `usage` carries for each model."
  @spec counts() :: [String.t()]
  def counts, do: @counts

  @doc """
  What a `usage` says of its counts: `complete`, `partial` (some did not
  read), or `unavailable` (the harness gave none, and the event names no
  models).
  """
  @spec accountings() :: [String.t()]
  def accountings, do: @accountings

  @doc "Why a native turn ended, as an `idle` names it."
  @spec stops() :: [String.t()]
  def stops, do: @stops

  @doc "The phases an `own` event names."
  @spec phases() :: [String.t()]
  def phases, do: @phases

  @doc """
  What an `own` event says a run of the program's own tool does, as its
  driver reads the tool: `other` for one it does not know.
  """
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "What a program's question is: a permission, a choice or a form."
  @spec question_kinds() :: [String.t()]
  def question_kinds, do: @question_kinds

  @doc "What an option of a question is, as the program says it."
  @spec option_kinds() :: [String.t()]
  def option_kinds, do: @option_kinds

  @doc "The types of a form's field: `enum` takes one of its options, `enums` several."
  @spec field_types() :: [String.t()]
  def field_types, do: @field_types

  @doc "The formats a string field of a form may name, as the programs document them."
  @spec formats() :: [String.t()]
  def formats, do: @formats

  @doc """
  Whether `value` is a string of the form field's `format`: an `email` one
  `@` with a dot after it and no space, a `uri` with a scheme, a `date` as
  `2026-12-22`, a `date-time` as RFC 3339 with its offset; any string with
  no format.
  """
  @spec format?(String.t() | nil, String.t()) :: boolean()
  def format?(nil, value) when is_binary(value), do: true

  def format?("email", value) when is_binary(value),
    do: value =~ ~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/u

  def format?("uri", value) when is_binary(value) do
    not (value =~ ~r/\s/u) and
      match?({:ok, %URI{scheme: scheme}} when scheme not in [nil, ""], URI.new(value))
  end

  def format?("date", value) when is_binary(value),
    do: value =~ ~r/\A\d{4}-\d{2}-\d{2}\z/ and match?({:ok, _date}, Date.from_iso8601(value))

  def format?("date-time", value) when is_binary(value),
    do: match?({:ok, _at, _offset}, DateTime.from_iso8601(value))

  def format?(_format, _value), do: false

  @doc "What a reply does: chooses an option, submits a form or declines."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "What a question's words, its options' and its fields' hold at most, in bytes."
  @spec max_question_bytes() :: pos_integer()
  def max_question_bytes, do: @max_question_bytes

  @doc "How many options a question holds, and fields a form, at most."
  @spec max_options() :: pos_integer()
  def max_options, do: @max_options

  @doc """
  What a `status` says of the program's account, as the program's own
  account answer does: `signed_in`, an account; `key`, a key or another
  provider's credential set up in it; `signed_out`; `not_needed`, it asks
  for none; and `unknown`, it has no documented way to say. None says that a
  provider still takes the credential.
  """
  @spec accounts() :: [String.t()]
  def accounts, do: @accounts

  @doc """
  How the row's program stands, as a `status` and a `refused` name it:
  `missing`, no such file; `blocked`, one that cannot be run; `outdated`,
  below its driver's floor; `available`; and `unknown`, it names no version
  its driver reads.
  """
  @spec programs() :: [String.t()]
  def programs, do: @programs

  @doc "What a driver does with its program by a documented way, as a `status` offers it."
  @spec offers() :: [String.t()]
  def offers, do: @offers

  @doc "What an update did, as an `updated` names it."
  @spec changes() :: [String.t()]
  def changes, do: @changes

  @doc "The types an `error` event names, `Prima.Model`'s refusals a harness can type."
  @spec error_types() :: [String.t()]
  def error_types, do: @error_types

  @doc """
  What a `refused` that is no plain refusal says in its `why`:
  `unsupported`, the program has no documented way to do it at the version
  installed; `uncertain`, it may have been done, so nobody asks it again;
  and `skipped`, its documented removal passed over the session, as it will
  again. One with none did nothing.
  """
  @spec refusals() :: [String.t()]
  def refusals, do: @refusals

  @doc "The media types a content block of each kind may carry."
  @spec media_types() :: %{String.t() => [String.t()]}
  def media_types, do: @media_types

  @doc """
  The events that are the program's own lines (a driver writes one only
  when its harness wrote a line), as against the driver's own: what the
  silence of a program is measured by.
  """
  @spec native() :: [String.t()]
  def native, do: @native

  @doc """
  What a driver's `ending`, the last line of a driver that ends of
  itself, may name in `why`: its own finding, never the program's words,
  which `Opus.Brain` hands its attendant as the end's reason.
  """
  @spec endings() :: [String.t()]
  def endings, do: @endings

  @doc "Whether `name` is as long as a tool's name may be: 1 to 128 bytes."
  @spec tool_name?(term()) :: boolean()
  def tool_name?(name), do: is_binary(name) and byte_size(name) in @tool_name_bytes

  @doc "The most bytes a start's tools take of their line (`tools_bytes/1`)."
  @spec max_tools_bytes() :: pos_integer()
  def max_tools_bytes, do: @max_tools_bytes

  @doc """
  The bytes `tools` take of a line, in the list a start carries them in, as
  a driver's JSON writes them too (Go's `brainwire.Marshal`).
  """
  @spec tools_bytes([map()]) :: non_neg_integer()
  def tools_bytes(tools) when is_list(tools),
    do: tools |> Jason.encode_to_iodata!(escape: :javascript_safe) |> IO.iodata_length()

  @doc "Whether `event` is one of the program's own lines (`native/0`)."
  @spec native?(message()) :: boolean()
  def native?(%{"t" => t}), do: t in @native

  @doc """
  The line `command` is written as, once it reads as a command
  (`read_command/1`): `{:error, refusal}` for one that does not, which
  is not written.
  """
  @spec encode(message()) :: {:ok, String.t()} | {:error, refusal()}
  def encode(%{} = command) do
    case Jason.encode(command) do
      {:ok, line} -> with {:ok, _read} <- read(line, @commands), do: {:ok, line}
      {:error, _not_json} -> {:error, :unreadable}
    end
  end

  @doc "A line from the holder, read as `encode/1` holds a command to."
  @spec read_command(String.t()) :: {:ok, message()} | {:error, refusal()}
  def read_command(line) when is_binary(line), do: read(line, @commands)

  @doc "A line from the driver, as the holder reads it."
  @spec decode(String.t()) :: {:ok, message()} | {:error, refusal()}
  def decode(line) when is_binary(line), do: read(line, @events)

  defp read(line, _messages) when byte_size(line) > @max_line_bytes, do: {:error, :too_large}

  defp read(line, messages) do
    with true <- String.valid?(line),
         {:ok, %{"t" => t} = message} when is_binary(t) <- Jason.decode(line) do
      case messages do
        %{^t => spec} ->
          if message?(message, spec), do: {:ok, message}, else: {:error, :unreadable}

        _not_this_direction ->
          {:error, :unknown}
      end
    else
      _not_one_object -> {:error, :unreadable}
    end
  end

  defp message?(message, {fields, optional, types}) do
    Enum.all?(fields, &Map.has_key?(message, &1)) and
      Enum.all?(Map.keys(message), &(&1 in fields or &1 in optional)) and
      Enum.all?(message, fn
        {"t", _t} -> true
        {key, value} -> of_type?(Map.fetch!(types, key), value)
      end) and one_measure?(message)
  end

  # A usage names a native result or a cumulative total, exactly one, and
  # names its models exactly when its accounting is not unavailable.
  defp one_measure?(%{"t" => "usage"} = usage),
    do:
      Map.has_key?(usage, "result") != Map.has_key?(usage, "total") and
        Map.has_key?(usage, "models") != (usage["accounting"] == "unavailable")

  # A status and a refusal name a version exactly beside a program that named
  # one. A status names an account beside an available one alone, a plan beside an account and
  # connections beside a key.
  defp one_measure?(%{"t" => "status", "program" => program} = status),
    do:
      named?(status) and
        (not Map.has_key?(status, "account") or program == "available") and
        (not Map.has_key?(status, "plan") or status["account"] == "signed_in") and
        (not Map.has_key?(status, "connections") or status["account"] == "key")

  # Why it is no plain refusal stands beside no account and no program.
  defp one_measure?(%{"t" => "refused"} = refused),
    do:
      named?(refused) and
        not (Map.has_key?(refused, "why") and
               (Map.has_key?(refused, "account") or Map.has_key?(refused, "program")))

  # An update's versions are the ones its change says.
  defp one_measure?(%{"t" => "updated", "change" => change} = updated) do
    case {change, updated["before"], updated["after"]} do
      {"installed", nil, later} when later != nil -> true
      {"unchanged", same, same} when same != nil -> true
      {"changed", before, later} when before != nil and later != nil -> before != later
      {"unknown", _before, nil} -> true
      _another -> false
    end
  end

  # A question carries words and options beside a permission or a choice,
  # a form beside a form alone, with words only where the program gives
  # some beyond its fields, and what it is about beside a permission alone.
  defp one_measure?(%{"t" => "question", "kind" => kind} = question) do
    case kind do
      "permission" ->
        has_all?(question, ~w(text options)) and not is_map_key(question, "form")

      "choice" ->
        has_all?(question, ~w(text options)) and not has_any?(question, ~w(form about))

      "form" ->
        is_map_key(question, "form") and not has_any?(question, ~w(options about))
    end
  end

  # A reply chooses with a choice, submits a form, or declines with neither.
  defp one_measure?(%{"t" => "reply", "outcome" => outcome} = reply) do
    case outcome do
      "chosen" -> is_map_key(reply, "choice") and not is_map_key(reply, "form")
      "submitted" -> is_map_key(reply, "form") and not is_map_key(reply, "choice")
      "declined" -> not has_any?(reply, ~w(choice form))
    end
  end

  defp one_measure?(_message), do: true

  defp has_any?(message, keys), do: Enum.any?(keys, &Map.has_key?(message, &1))
  defp has_all?(message, keys), do: Enum.all?(keys, &Map.has_key?(message, &1))

  defp named?(event),
    do: Map.has_key?(event, "version") == event["program"] in ~w(outdated available)

  defp of_type?(:id, value), do: id?(value)
  defp of_type?(:string, value), do: is_binary(value)
  defp of_type?(:detail, value), do: is_binary(value) and byte_size(value) <= @max_detail_bytes
  defp of_type?(:count, value), do: is_integer(value) and value >= 0
  defp of_type?(:boolean, value), do: is_boolean(value)
  defp of_type?(:object, value), do: is_map(value)
  defp of_type?(:ids, value), do: list?(value, &id?/1)
  defp of_type?(:strings, value), do: list?(value, &is_binary/1)
  defp of_type?(:content, value), do: list?(value, &block?/1)

  defp of_type?(:tools, value), do: list?(value, &tool?/1)

  defp of_type?(:models, value), do: list?(value, &model?/1)
  defp of_type?(:choices, value), do: list?(value, &choice?/1)
  defp of_type?(:model_counts, value), do: list?(value, &model_counts?/1)
  defp of_type?(:phase, value), do: value in @phases
  defp of_type?(:kind, value), do: value in @kinds
  defp of_type?(:error_type, value), do: value in @error_types
  defp of_type?(:accounting, value), do: value in @accountings
  defp of_type?(:stop, value), do: value in @stops
  defp of_type?(:account, value), do: value in @accounts
  defp of_type?(:program, value), do: value in @programs
  defp of_type?(:change, value), do: value in @changes
  defp of_type?(:offers, value), do: list?(value, &(&1 in @offers)) and Enum.uniq(value) == value
  defp of_type?(:signed_out, value), do: value == "signed_out"
  defp of_type?(:why, value), do: value in @endings
  defp of_type?(:refusal, value), do: value in @refusals

  # A program's words for its person, bounded as a question's are.
  defp of_type?(:text, value), do: is_binary(value) and byte_size(value) <= @max_question_bytes
  defp of_type?(:question_kind, value), do: value in @question_kinds
  defp of_type?(:outcome, value), do: value in @outcomes
  defp of_type?(:options, value), do: bounded?(value, "id", &option?/1)
  defp of_type?(:about, value), do: about?(value)

  defp of_type?(:form, %{"fields" => fields} = form) when map_size(form) == 1,
    do: bounded?(fields, "name", &field?/1)

  # A plan word, which an email or an address never is.
  defp of_type?(:plan, value),
    do: is_binary(value) and String.match?(value, ~r/\A[A-Za-z0-9 _-]{1,32}\z/)

  defp of_type?(:config, value) when is_map(value),
    do:
      Enum.all?(value, fn {key, v} -> is_map_key(@config, key) and of_type?(@config[key], v) end)

  defp of_type?(:counts, value) when is_map(value),
    do:
      Enum.sort(Map.keys(value)) == Enum.sort(@counts) and
        Enum.all?(Map.values(value), &of_type?(:count, &1))

  defp of_type?(_type, _value), do: false

  defp id?(value), do: is_binary(value) and value != "" and byte_size(value) <= @max_id_bytes

  defp list?(value, entry?),
    do: is_list(value) and length(value) <= @max_list and Enum.all?(value, entry?)

  defp block?(%{"type" => "text", "text" => text} = block) when map_size(block) == 2,
    do: is_binary(text)

  defp block?(%{"type" => kind, "media_type" => media_type, "data" => data} = block)
       when map_size(block) == 3 and is_map_key(@media_types, kind),
       do: media_type in @media_types[kind] and is_binary(data)

  defp block?(_block), do: false

  defp tool?(%{"name" => name, "description" => description, "parameters" => parameters} = tool)
       when map_size(tool) == 3,
       do: tool_name?(name) and is_binary(description) and is_map(parameters)

  defp tool?(_tool), do: false

  # A model: its id, the name a person reads and the efforts it takes.
  defp model?(%{"id" => id, "name" => name, "efforts" => efforts} = model)
       when map_size(model) == 3,
       do: id?(id) and is_binary(name) and of_type?(:strings, efforts)

  defp model?(_model), do: false

  # An access choice: its id and the name a person reads.
  defp choice?(%{"id" => id, "name" => name} = choice) when map_size(choice) == 2,
    do: id?(id) and is_binary(name)

  defp choice?(_choice), do: false

  defp model_counts?(%{"model" => model, "counts" => counts} = entry) when map_size(entry) == 2,
    do: id?(model) and of_type?(:counts, counts)

  defp model_counts?(_entry), do: false

  # 1 to `@max_options` entries, each `entry?`, each naming its `key` once.
  defp bounded?(entries, key, entry?) do
    is_list(entries) and entries != [] and length(entries) <= @max_options and
      Enum.all?(entries, &(is_map(&1) and entry?.(&1))) and
      length(Enum.uniq_by(entries, & &1[key])) == length(entries)
  end

  # An option of a question: the program's id and words for it, and what it is.
  defp option?(%{"id" => id, "label" => label, "is" => is} = option) when map_size(option) == 3,
    do: id?(id) and of_type?(:text, label) and is in @option_kinds

  defp option?(_option), do: false

  # The program's own tool a permission is for, as `own` names one.
  defp about?(%{"name" => name, "kind" => kind} = about) do
    Enum.all?(Map.keys(about), &(&1 in ~w(name kind detail))) and is_binary(name) and
      kind in @kinds and (not is_map_key(about, "detail") or of_type?(:detail, about["detail"]))
  end

  defp about?(_about), do: false

  @field_members %{
    "name" => :id,
    "title" => :text,
    "type" => :string,
    "description" => :text,
    "required" => :boolean,
    "secret" => :boolean,
    "other" => :boolean,
    "min_length" => :count,
    "max_length" => :count,
    "min_items" => :count,
    "max_items" => :count
  }

  # Each limit stands beside its type alone.
  @limits_beside %{
    "minimum" => ~w(number integer),
    "maximum" => ~w(number integer),
    "min_length" => ~w(string),
    "max_length" => ~w(string),
    "format" => ~w(string),
    "min_items" => ~w(enums),
    "max_items" => ~w(enums)
  }

  # A form's field: its name, its words, its type, and what may stand beside
  # that type: options exactly beside a pick, a secret beside a string,
  # words of the person's own beside a pick, and the limits its program
  # documents beside the type each is for, each least at most its most.
  defp field?(%{"name" => _, "title" => _, "type" => type} = field) do
    pick? = type in ~w(enum enums)

    type in @field_types and
      Enum.all?(field, fn
        {"options", _options} ->
          true

        {key, value} when key in ~w(minimum maximum) ->
          type in @limits_beside[key] and is_number(value)

        {"format", value} ->
          type == "string" and value in @formats

        {key, value} ->
          is_map_key(@field_members, key) and of_type?(@field_members[key], value)
      end) and
      Enum.all?(~w(min_length max_length min_items max_items), fn key ->
        not is_map_key(field, key) or type in @limits_beside[key]
      end) and
      Enum.all?(
        [{"minimum", "maximum"}, {"min_length", "max_length"}, {"min_items", "max_items"}],
        fn
          {least, most} ->
            not (is_map_key(field, least) and is_map_key(field, most)) or
              field[least] <= field[most]
        end
      ) and
      is_map_key(field, "options") == pick? and
      (not is_map_key(field, "secret") or type == "string") and
      (not is_map_key(field, "other") or pick?) and
      (not pick? or bounded?(field["options"], "value", &field_option?/1))
  end

  defp field?(_field), do: false

  defp field_option?(%{"value" => value, "label" => label} = option) when map_size(option) == 2,
    do: of_type?(:text, value) and of_type?(:text, label)

  defp field_option?(_option), do: false
end
