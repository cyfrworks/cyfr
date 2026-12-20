# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Card do
  @moduledoc """
  The card grammar: a card's fields and their bounds, the fold of its rows,
  how it stands, the counts of a set of cards and a card's key.

  ## Rows

  A card is a run of thread rows, each a plain map with atom keys (a stored
  message row passes as it is once its `payload` is decoded):

    * `:id`, `:kind`, `:card_id`, `:card_rev`, `:inserted_at`, and
      `:payload`, a decoded JSON object with string keys;
    * the first row also gives `:seq` and `:thread_id`, when it has them.

  Three kinds of row make a card:

    * **Aqua's row:** kind `card` and a `payload["set"]` of the fields it
      sets. The first row is one of these with `card_rev` 1,
      no `card_id` and a `title`; every later row names the first row's id
      in `card_id`.
    * **The person's act:** kind `text` and a `payload["card"]` holding
      `act` (`answer`, `dismiss` or `change`) and that act's own fields:
      for an answer `question`, `picked`, `labels` and optionally `words`;
      for a change `set`, the person's fields; for a
      dismissal nothing.
    * **A canvas's act:** kind `card` and the same `payload["card"]`, with
      `canvas`, the pinned tincture reference of the canvas that sent it.
      It folds exactly as the person's act does.

  In a shared thread each row names its member, a person's id: an act's
  `payload["card"]["by"]`, the member whose screen sent it, and an Aqua's
  row's `payload["by"]`, the member whose Aqua wrote it. A row of a
  person's own thread names none.

  Rows of one card are ordered by `card_rev` alone: two ids minted in one
  millisecond sort at random.

  ## Fields

  Aqua writes every field; the person and a canvas change
  `title`, `text` and `params` only. Each field's bound is `check_set/2`'s.
  A row that sets a field replaces it whole, `params` included. No field
  is ever null: a field is cleared by a value of its own, `none` for
  `asks`, `""` for `text` and `inside`, `[]` for `after` and the empty
  object for `params`, and reads as absent once cleared; `title`, `kind`
  and `mark` are never cleared. `choices` have no clear of their own: a
  row that sets `asks` to anything but `one` or `many` clears them. A
  card's `choices` are read only while its `asks` is `one` or `many`.

  ## The question's identity

  The four rows that supply the card's `title`, `text`, `asks` and
  `choices` as it reads now, digested short (`question/1`). It moves
  whenever another row supplies one of the four: a change of Aqua's or of
  the person's, or a deletion that takes the supplying row away. Choices
  the card does not read, while it asks in words or not at all, are
  supplied by no row. `params` is no part of it. An answer answers the card only while it names the
  identity the card has now, so one answer answers one question.

  ## Standing

  A card is `open`, `done` or `dropped` as Aqua's newest `mark` says, or
  `dismissed` once dismissed, keeping its own mark beneath. It **waits**
  while it is open, asks, and has no answer. In a set (`fold_set/1`) a
  card is **hidden** while any card it sits inside, through relations that
  stand, is dismissed. `visible_and_waiting?/1` is the one predicate that
  makes a thread wait on its person.

  A card closed by its mark was closed by the row that moved the mark from
  `open`; a later row that marks it closed again leaves that row and its
  time. A dismissed card was closed by its dismissal.

  Nothing here reads a clock or a process: every time is a row's own.
  """

  @kinds ~w(task question note group)
  @fields ~w(title text kind mark asks choices inside after params)
  @person_fields ~w(title text params)
  @marks ~w(open done dropped)
  @asks ~w(one many words none)
  @act_types %{"answer" => :answer, "dismiss" => :dismiss, "change" => :change}
  @acts Map.keys(@act_types)

  @title_max 120
  # The most a canvas string holds (`Prima.Canvas.Shape`).
  @text_max 4096
  @kind_max 32
  @choices_max 8
  @label_max 100
  @after_max 16
  # Bytes of `params` as JSON written without whitespace.
  @params_max 4096
  @question_length 16
  # An answer's words, in code points: the one bound the store, the cards
  # stream, the wire's two decoders and a canvas's form all keep.
  @words_max 4096

  # Characters that end a line; a title holds none.
  @line_breaks ["\n", "\r", "\v", "\f", "\u0085", "\u2028", "\u2029"]

  @type field :: String.t()
  @type reason ::
          :required
          | :unknown
          | :nothing_set
          | :invalid
          | :empty
          | :too_long
          | :not_one_line
          | :too_many
          | :duplicate
          | :disagrees_with_asks
  @type refusal :: {field() | nil, reason()}

  @type answer :: %{
          row: String.t(),
          question: String.t(),
          picked: [non_neg_integer()],
          labels: [String.t()],
          words: String.t() | nil,
          at: DateTime.t(),
          canvas: String.t() | nil
        }
  @type dismissal :: %{row: String.t(), at: DateTime.t(), canvas: String.t() | nil}
  @type params_by :: %{canvas: String.t() | nil, at: DateTime.t()}
  @typedoc "Who set a field: the row's member (nil in an own thread) and whether an act or an Aqua."
  @type field_by :: %{by: String.t() | nil, kind: :person | :aqua}
  @type stands :: String.t()

  @type t :: %__MODULE__{
          id: String.t(),
          thread_id: String.t() | nil,
          seq: pos_integer() | nil,
          revision: pos_integer(),
          fields: %{optional(field()) => term()},
          set_by: %{optional(field()) => String.t()},
          field_by: %{optional(field()) => field_by()},
          question: String.t(),
          answer: answer() | nil,
          dismissal: dismissal() | nil,
          params_by: params_by() | nil,
          stands: stands(),
          waits: boolean(),
          hidden: boolean(),
          done: non_neg_integer(),
          of: non_neg_integer(),
          made_at: DateTime.t(),
          changed_at: DateTime.t(),
          closed_by: String.t() | nil,
          closed_at: DateTime.t() | nil
        }

  @enforce_keys [:id, :revision, :question, :made_at, :changed_at]
  defstruct [
    :id,
    :thread_id,
    :seq,
    :revision,
    :question,
    :answer,
    :dismissal,
    :params_by,
    :made_at,
    :changed_at,
    :closed_by,
    :closed_at,
    fields: %{},
    set_by: %{},
    field_by: %{},
    stands: "open",
    waits: false,
    hidden: false,
    done: 0,
    of: 0
  ]

  @doc """
  The characters that end a line: a card's title holds none, and neither
  does a stream's line of what it reads (`Prima.Provider.Stream`).
  """
  @spec line_breaks() :: [String.t()]
  def line_breaks, do: @line_breaks

  @doc "The kinds the shipped card pieces draw; any other kind is drawn plain."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "What a card may ask: `none` asks nothing."
  @spec asks() :: [String.t()]
  def asks, do: @asks

  @doc "The acts a person or a canvas takes on a card."
  @spec acts() :: [String.t()]
  def acts, do: @acts

  @doc "The most choices a card holds."
  @spec choices_max() :: pos_integer()
  def choices_max, do: @choices_max

  @doc """
  The most an answer's words hold, in code points: a canvas's form counts
  them so, and the cards stream reads `answer.words` under this bound.
  """
  @spec words_max() :: pos_integer()
  def words_max, do: @words_max

  @doc "Whether `words`, an answer's words, are within `words_max/0` code points."
  @spec words_fit?(String.t()) :: boolean()
  def words_fit?(words) when is_binary(words),
    do: words |> String.codepoints() |> length() <= @words_max

  @doc "The most code points a choice holds."
  @spec label_max() :: pos_integer()
  def label_max, do: @label_max

  # ---------------------------------------------------------------------------
  # Bounds
  # ---------------------------------------------------------------------------

  @doc """
  Holds one row's `set` to the grammar: Aqua's fields (`:aqua`) or the
  person's (`:person`), at least one, each within its bound, a clearing
  value only where that field clears. Refusals name the field and the
  reason, an unknown field first, then the fields in a fixed order.
  Whether `choices` agree with the card's `asks` is `check_put/2`'s.
  """
  @spec check_set(term(), :aqua | :person) :: {:ok, map()} | {:error, refusal()}
  def check_set(set, who) when who in [:aqua, :person] do
    allowed = if who == :aqua, do: @fields, else: @person_fields

    cond do
      not is_map(set) ->
        {:error, {nil, :invalid}}

      map_size(set) == 0 ->
        {:error, {nil, :nothing_set}}

      unknown = set |> Map.keys() |> Enum.sort() |> Enum.find(&(&1 not in allowed)) ->
        {:error, {if(is_binary(unknown), do: unknown, else: inspect(unknown)), :unknown}}

      true ->
        with :ok <- check_fields(set, allowed), :ok <- check_choices_clear(set), do: {:ok, set}
    end
  end

  defp check_fields(set, allowed) do
    Enum.reduce_while(allowed, :ok, fn field, :ok ->
      case Map.fetch(set, field) do
        :error ->
          {:cont, :ok}

        {:ok, value} ->
          case check_field(field, value) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, {field, reason}}}
          end
      end
    end)
  end

  # `choices` set beside an `asks` that takes none are refused in the row
  # itself.
  defp check_choices_clear(%{"choices" => _choices, "asks" => asks})
       when asks in ["words", "none"],
       do: {:error, {"choices", :disagrees_with_asks}}

  defp check_choices_clear(_set), do: :ok

  defp check_field("title", title) when is_binary(title) do
    cond do
      title == "" -> {:error, :empty}
      not String.valid?(title) -> {:error, :invalid}
      code_points(title) > @title_max -> {:error, :too_long}
      String.contains?(title, @line_breaks) -> {:error, :not_one_line}
      true -> :ok
    end
  end

  defp check_field("text", text) when is_binary(text) do
    cond do
      not String.valid?(text) -> {:error, :invalid}
      code_points(text) > @text_max -> {:error, :too_long}
      true -> :ok
    end
  end

  defp check_field("kind", kind) when is_binary(kind) do
    cond do
      kind == "" -> {:error, :empty}
      byte_size(kind) > @kind_max -> {:error, :too_long}
      kind =~ ~r/\A[a-z0-9-]+\z/ -> :ok
      true -> {:error, :invalid}
    end
  end

  defp check_field("mark", mark) when mark in @marks, do: :ok
  defp check_field("asks", asks) when asks in @asks, do: :ok
  defp check_field("choices", choices) when is_list(choices), do: check_choices(choices)
  defp check_field("inside", id) when is_binary(id), do: :ok
  defp check_field("after", ids) when is_list(ids), do: check_after(ids)
  defp check_field(_field, nil), do: {:error, :invalid}
  defp check_field("params", params), do: check_params(params)

  defp check_field(_field, _value), do: {:error, :invalid}

  defp check_choices(choices) do
    cond do
      choices == [] -> {:error, :empty}
      length(choices) > @choices_max -> {:error, :too_many}
      not Enum.all?(choices, &is_binary/1) -> {:error, :invalid}
      Enum.any?(choices, &(&1 == "")) -> {:error, :empty}
      not Enum.all?(choices, &String.valid?/1) -> {:error, :invalid}
      Enum.any?(choices, &(code_points(&1) > @label_max)) -> {:error, :too_long}
      length(Enum.uniq(choices)) != length(choices) -> {:error, :duplicate}
      true -> :ok
    end
  end

  defp check_after(ids) do
    cond do
      length(ids) > @after_max -> {:error, :too_many}
      not Enum.all?(ids, &(is_binary(&1) and &1 != "")) -> {:error, :invalid}
      true -> :ok
    end
  end

  # `params` is any JSON value: not read through `Prima.JCS`, whose domain
  # leaves out fractions and nulls.
  defp check_params(params) do
    if json?(params) do
      if byte_size(Jason.encode!(params)) <= @params_max, do: :ok, else: {:error, :too_long}
    else
      {:error, :invalid}
    end
  end

  # Bounds count code points, not graphemes: a string's size on the wire.
  defp code_points(string), do: string |> String.to_charlist() |> length()

  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp json?(value) when is_list(value), do: Enum.all?(value, &json?/1)

  defp json?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {k, v} -> is_binary(k) and String.valid?(k) and json?(v) end)

  defp json?(_value), do: false

  @doc """
  Holds Aqua's `set` for a card, `nil` for a new one, to the grammar and to
  the card it makes: a new card has a `title`, and the card's `choices`
  agree with its `asks` once the set is applied (required with `one` and
  `many`, refused with `words` and without `asks`).
  """
  @spec check_put(term(), t() | nil) :: {:ok, map()} | {:error, refusal()}
  def check_put(set, card) do
    with {:ok, set} <- check_set(set, :aqua),
         :ok <- check_title(set, card),
         :ok <- check_agreement(set, card) do
      {:ok, set}
    end
  end

  defp check_title(set, nil) when not is_map_key(set, "title"), do: {:error, {"title", :required}}
  defp check_title(_set, _card), do: :ok

  defp check_agreement(set, card) do
    current = if card, do: card.fields, else: %{}
    asks = Map.get(set, "asks", current["asks"])

    choices =
      cond do
        Map.has_key?(set, "asks") and set["asks"] not in ["one", "many"] -> nil
        Map.has_key?(set, "choices") -> set["choices"]
        true -> current["choices"]
      end

    cond do
      asks in ["one", "many"] and is_nil(choices) ->
        {:error, {"choices", :required}}

      asks not in ["one", "many"] and not is_nil(choices) ->
        {:error, {"choices", :disagrees_with_asks}}

      true ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The fold
  # ---------------------------------------------------------------------------

  @doc """
  Folds one card's rows, in any order, by revision: each field's newest
  value, the row that supplied it (`set_by`) and that row's member and
  kind, `:person` for an act and `:aqua` for an Aqua's row (`field_by`),
  the question's identity, the answer
  that stands, the dismissal, who last set `params` (`params_by`: the
  canvas, nil for the person's own act, and the time of the act that set
  them; nil when Aqua's row did), how the card stands, whether it waits, the
  row that closed it, and its times. Relations are answered as written; `fold_set/1` reads them
  against the other cards.

  Refuses `{:invalid_row, id, reason}` for a row that is no valid card row
  (an unknown act, a field of Aqua's in a person's change, a field past its
  bound, a canvas's act that names no canvas, a member that is no string), and `{:no_first_row, nil,
  reason}` when the rows hold no first row or more than one.
  """
  @spec fold([map()]) :: {:ok, t()} | {:error, {atom(), term(), term()}}
  def fold(rows) when is_list(rows) do
    with {:ok, roles} <- roles(rows),
         {:ok, first, rest} <- first_row(roles),
         :ok <- same_card(first, rest) do
      {:ok, build(first, Enum.sort_by(rest, & &1.row.card_rev))}
    end
  end

  defp roles(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case role(row) do
        {:ok, role} -> {:cont, {:ok, [role | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_row, row_id(row), reason}}}
      end
    end)
    |> case do
      {:ok, roles} -> {:ok, Enum.reverse(roles)}
      error -> error
    end
  end

  defp row_id(%{id: id}), do: id
  defp row_id(_row), do: nil

  defp role(%{id: id, kind: kind, card_rev: rev, payload: payload} = row)
       when is_binary(id) and is_integer(rev) and rev >= 1 and is_map(payload) do
    case {kind, payload} do
      {_kind, %{"card" => act}} when kind in ["text", "card"] -> act_role(row, kind, act)
      {"card", %{"set" => set}} -> with_by(set_role(row, set), payload)
      _other -> {:error, :not_a_card_row}
    end
  end

  defp role(_row), do: {:error, :not_a_card_row}

  defp set_role(row, set) do
    first? = row.card_rev == 1 and is_nil(Map.get(row, :card_id))

    with {:ok, set} <- check_set(set, :aqua),
         :ok <- if(first?, do: check_title(set, nil), else: :ok) do
      {:ok, %{row: row, type: if(first?, do: :first, else: :set), set: set}}
    else
      {:error, refusal} -> {:error, refusal}
    end
  end

  defp act_role(row, kind, %{"act" => act} = body) when act in @acts do
    with {:ok, canvas} <- act_canvas(kind, body),
         {:ok, fields} <- act_fields(act, Map.drop(body, ["act", "canvas", "by"])) do
      %{row: row, type: Map.fetch!(@act_types, act), canvas: canvas, fields: fields}
      |> then(&with_by({:ok, &1}, body))
    end
  end

  defp act_role(_row, _kind, _body), do: {:error, :unknown_act}

  # The member a row names, a person's id, or none.
  defp with_by({:ok, role}, %{"by" => by}) when is_binary(by) and by != "",
    do: {:ok, Map.put(role, :by, by)}

  defp with_by({:ok, _role}, %{"by" => _other}), do: {:error, {"by", :invalid}}
  defp with_by({:ok, role}, _payload), do: {:ok, Map.put(role, :by, nil)}
  defp with_by(error, _payload), do: error

  # The person's act is a `text` row and names no canvas; a canvas's is a
  # `card` row and names the pinned tincture that sent it.
  defp act_canvas("text", body) when not is_map_key(body, "canvas"), do: {:ok, nil}

  defp act_canvas("card", %{"canvas" => ref}) when is_binary(ref) do
    with :ok <- Prima.EntryRef.validate(ref),
         {:ok, %Prima.EntryRef{kind: "t"}} <- Prima.EntryRef.parse(ref) do
      {:ok, ref}
    else
      _other -> {:error, {"canvas", :invalid}}
    end
  end

  defp act_canvas(_kind, _body), do: {:error, {"canvas", :invalid}}

  defp act_fields("dismiss", fields) when map_size(fields) == 0, do: {:ok, %{}}

  defp act_fields("change", %{"set" => set} = fields) when map_size(fields) == 1 do
    with {:ok, set} <- check_set(set, :person), do: {:ok, %{set: set}}
  end

  defp act_fields(
         "answer",
         %{"question" => question, "picked" => picked, "labels" => labels} = fields
       )
       when is_binary(question) and is_list(picked) and is_list(labels) do
    words = Map.get(fields, "words")

    cond do
      map_size(Map.drop(fields, ~w(question picked labels words))) > 0 -> {:error, :invalid_act}
      not Enum.all?(picked, &(is_integer(&1) and &1 >= 0)) -> {:error, {"picked", :invalid}}
      not Enum.all?(labels, &is_binary/1) -> {:error, {"labels", :invalid}}
      length(labels) != length(picked) -> {:error, {"labels", :invalid}}
      not (is_nil(words) or is_binary(words)) -> {:error, {"words", :invalid}}
      true -> {:ok, %{question: question, picked: picked, labels: labels, words: words}}
    end
  end

  defp act_fields(_act, _fields), do: {:error, :invalid_act}

  defp first_row(roles) do
    case Enum.split_with(roles, &(&1.type == :first)) do
      {[first], rest} -> {:ok, first, rest}
      {[], _rest} -> {:error, {:no_first_row, nil, :missing}}
      {[_, _ | _], _rest} -> {:error, {:no_first_row, nil, :more_than_one}}
    end
  end

  defp same_card(first, rest) do
    revs = Enum.map(rest, & &1.row.card_rev)

    cond do
      bad = Enum.find(rest, &(Map.get(&1.row, :card_id) != first.row.id or &1.row.card_rev == 1)) ->
        {:error, {:invalid_row, bad.row.id, :other_card}}

      length(Enum.uniq(revs)) != length(revs) ->
        dup = Enum.find(rest, &(Enum.count(revs, fn rev -> rev == &1.row.card_rev end) > 1))
        {:error, {:invalid_row, dup.row.id, :revision_repeated}}

      true ->
        :ok
    end
  end

  defp build(first, rest) do
    acc = %{
      fields: %{},
      set_by: %{},
      field_by: %{},
      answers: [],
      dismissal: nil,
      closed: nil,
      params_by: nil
    }

    acc = Enum.reduce([first | rest], acc, &apply_role/2)
    last = List.last([first | rest]).row

    fields = read_fields(acc.fields)
    # Choices the card does not read are supplied by no row.
    {set_by, field_by} =
      if Map.has_key?(fields, "choices"),
        do: {acc.set_by, acc.field_by},
        else: {Map.delete(acc.set_by, "choices"), Map.delete(acc.field_by, "choices")}

    question = digest(set_by)
    answer = Enum.find(Enum.reverse(acc.answers), &(&1.question == question))
    mark = Map.get(fields, "mark", "open")
    stands = if acc.dismissal, do: "dismissed", else: mark

    %__MODULE__{
      id: first.row.id,
      thread_id: Map.get(first.row, :thread_id),
      seq: Map.get(first.row, :seq),
      revision: last.card_rev,
      fields: fields,
      set_by: set_by,
      field_by: field_by,
      question: question,
      answer: answer,
      dismissal: acc.dismissal,
      params_by: acc.params_by,
      stands: stands,
      waits: stands == "open" and Map.has_key?(fields, "asks") and is_nil(answer),
      made_at: first.row.inserted_at,
      changed_at: last.inserted_at,
      closed_by: closing(stands, acc)[:row],
      closed_at: closing(stands, acc)[:at]
    }
  end

  defp apply_role(%{type: type, set: set, row: row, by: by}, acc) when type in [:first, :set],
    do: acc |> params_by(set, nil) |> apply_set(set, row, %{by: by, kind: :aqua})

  defp apply_role(%{type: :change, fields: %{set: set}, row: row, canvas: canvas, by: by}, acc),
    do:
      acc
      |> params_by(set, %{canvas: canvas, at: row.inserted_at})
      |> apply_set(set, row, %{by: by, kind: :person})

  defp apply_role(%{type: :answer, fields: fields, row: row, canvas: canvas}, acc) do
    answer = Map.merge(fields, %{row: row.id, at: row.inserted_at, canvas: canvas})
    %{acc | answers: [answer | acc.answers]}
  end

  defp apply_role(%{type: :dismiss, row: row, canvas: canvas}, %{dismissal: nil} = acc),
    do: %{acc | dismissal: %{row: row.id, at: row.inserted_at, canvas: canvas}}

  defp apply_role(%{type: :dismiss}, acc), do: acc

  # Who last set `params`: nil for Aqua's row, else the act's canvas, nil
  # for the person's own, and its time.
  defp params_by(acc, %{"params" => _}, by), do: %{acc | params_by: by}
  defp params_by(acc, _set, _by), do: acc

  defp apply_set(acc, set, row, who) do
    # An `asks` that takes no pick clears `choices`, as the row's own.
    acc =
      if Map.has_key?(set, "asks") and set["asks"] not in ["one", "many"],
        do: %{
          acc
          | fields: Map.delete(acc.fields, "choices"),
            set_by: Map.delete(acc.set_by, "choices"),
            field_by: Map.delete(acc.field_by, "choices")
        },
        else: acc

    acc = close(acc, set, row)

    Enum.reduce(set, acc, fn {field, value}, acc ->
      %{
        acc
        | fields: Map.put(acc.fields, field, value),
          set_by: Map.put(acc.set_by, field, row.id),
          field_by: Map.put(acc.field_by, field, who)
      }
    end)
  end

  # The card is closed by the row that moved its mark from open, and a
  # later row that marks it closed again, or closed otherwise, keeps that
  # row; a row that opens it again forgets it.
  defp close(acc, %{"mark" => "open"}, _row), do: %{acc | closed: nil}

  defp close(%{closed: nil} = acc, %{"mark" => mark}, row) when mark in ["done", "dropped"],
    do: %{acc | closed: %{row: row.id, at: row.inserted_at}}

  defp close(acc, _set, _row), do: acc

  # A cleared field reads as absent, by its own clearing value, and
  # `choices` are read only while the card asks for a pick: a deletion can
  # leave older choices beside an `asks` that takes none.
  defp read_fields(fields) do
    fields = fields |> Enum.reject(fn {field, value} -> cleared?(field, value) end) |> Map.new()
    if fields["asks"] in ["one", "many"], do: fields, else: Map.delete(fields, "choices")
  end

  @doc """
  Whether `value` is the value that clears `field`: `none` for `asks`,
  `""` for `text` and `inside`, `[]` for `after` and the empty object for
  `params`. A field cleared reads as absent.
  """
  @spec cleared?(field(), term()) :: boolean()
  def cleared?("asks", "none"), do: true
  def cleared?(field, "") when field in ["text", "inside"], do: true
  def cleared?("after", []), do: true
  def cleared?("params", params) when params == %{}, do: true
  def cleared?(_field, _value), do: false

  defp closing("dismissed", acc), do: acc.dismissal
  defp closing("open", _acc), do: %{}
  defp closing(_mark, acc), do: acc.closed

  @doc """
  The question's identity of a folded card: a short digest of the ids of
  the rows that supply its `title`, `text`, `asks` and `choices`.
  """
  @spec question(t()) :: String.t()
  def question(%__MODULE__{set_by: set_by}), do: digest(set_by)

  defp digest(set_by) do
    ~w(title text asks choices)
    |> Enum.map_join("\n", &Map.get(set_by, &1, ""))
    |> Prima.Digest.sha256_hex()
    |> binary_part(0, @question_length)
  end

  @doc """
  Whether a card makes its thread wait on its person: it waits and no
  dismissed card it sits inside hides it. "Needs you", the reminder and the
  idle archive read this and nothing else.
  """
  @spec visible_and_waiting?(t()) :: boolean()
  def visible_and_waiting?(%__MODULE__{waits: waits, hidden: hidden}), do: waits and not hidden

  @doc """
  Whether a folded card is a task still to do, as a thread's canvas counts
  its tasks: a task that stands open, not hidden inside a dismissed card.
  A workspace thread reads done only while none of its cards is one.
  """
  @spec open_task?(t()) :: boolean()
  def open_task?(%__MODULE__{fields: fields, stands: stands, hidden: hidden}),
    do: fields["kind"] == "task" and stands == "open" and not hidden

  # ---------------------------------------------------------------------------
  # A set of cards
  # ---------------------------------------------------------------------------

  @doc """
  Folds the rows of the cards of one thread, or of the daily threads, into
  the cards by their first rows' ids, with their relations read against
  each other: a relation to a card not in the set reads as absent, and so
  does every relation that lies on a loop of `inside` or of `after`. Each
  card answers whether it is hidden, and counts the cards of kind `task`
  inside it at every level: `of`, all but the dropped, the dismissed and
  the hidden, and `done`, those of them marked done.

  Refuses as `fold/1` does, naming the first card whose rows fail.
  """
  @spec fold_set([map()]) ::
          {:ok, %{optional(String.t()) => t()}} | {:error, {atom(), term(), term()}}
  def fold_set(rows) when is_list(rows) do
    rows
    |> Enum.group_by(&(Map.get(&1, :card_id) || Map.get(&1, :id)))
    |> Enum.sort_by(fn {id, _rows} -> id end)
    |> Enum.reduce_while({:ok, %{}}, fn {id, card_rows}, {:ok, cards} ->
      case fold(card_rows) do
        {:ok, card} -> {:cont, {:ok, Map.put(cards, id, card)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, cards} -> {:ok, cards |> stand_relations() |> hide() |> count()}
      error -> error
    end
  end

  defp stand_relations(cards) do
    inside =
      Map.new(cards, fn {id, card} ->
        {id, Enum.filter(List.wrap(card.fields["inside"]), &Map.has_key?(cards, &1))}
      end)

    after_ =
      Map.new(cards, fn {id, card} ->
        {id, Enum.filter(Map.get(card.fields, "after", []), &Map.has_key?(cards, &1))}
      end)

    inside = drop_loops(inside)
    after_ = drop_loops(after_)

    Map.new(cards, fn {id, card} ->
      fields =
        card.fields
        |> put_or_drop("inside", List.first(inside[id]))
        |> put_or_drop("after", after_[id])

      {id, %{card | fields: fields}}
    end)
  end

  defp put_or_drop(fields, field, value) when value in [nil, []], do: Map.delete(fields, field)
  defp put_or_drop(fields, field, value), do: Map.put(fields, field, value)

  # An edge lies on a loop when both its ends are in one strongly
  # connected component (a card naming itself included).
  defp drop_loops(graph) do
    component = components(graph)

    Map.new(graph, fn {id, targets} ->
      {id, Enum.reject(targets, &(component[&1] == component[id]))}
    end)
  end

  # Tarjan's strongly connected components over a map of id => targets,
  # answering id => component number. Kept here, not in `:digraph`, whose
  # tables are processes' state.
  defp components(graph) do
    state = %{
      next: 0,
      index: %{},
      low: %{},
      stack: [],
      on: MapSet.new(),
      component: %{},
      count: 0
    }

    graph
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(state, fn id, state ->
      if Map.has_key?(state.index, id), do: state, else: connect(id, graph, state)
    end)
    |> Map.fetch!(:component)
  end

  defp connect(id, graph, state) do
    state = %{
      state
      | index: Map.put(state.index, id, state.next),
        low: Map.put(state.low, id, state.next),
        next: state.next + 1,
        stack: [id | state.stack],
        on: MapSet.put(state.on, id)
    }

    state =
      Enum.reduce(Map.get(graph, id, []), state, fn target, state ->
        cond do
          not Map.has_key?(state.index, target) ->
            state = connect(target, graph, state)
            %{state | low: Map.update!(state.low, id, &min(&1, state.low[target]))}

          MapSet.member?(state.on, target) ->
            %{state | low: Map.update!(state.low, id, &min(&1, state.index[target]))}

          true ->
            state
        end
      end)

    if state.low[id] == state.index[id], do: pop_component(id, state), else: state
  end

  defp pop_component(root, %{stack: [top | stack]} = state) do
    state = %{
      state
      | stack: stack,
        on: MapSet.delete(state.on, top),
        component: Map.put(state.component, top, state.count)
    }

    if top == root, do: %{state | count: state.count + 1}, else: pop_component(root, state)
  end

  defp hide(cards) do
    Map.new(cards, fn {id, card} -> {id, %{card | hidden: hidden?(card, cards)}} end)
  end

  defp hidden?(card, cards) do
    case card.fields["inside"] do
      nil -> false
      parent_id -> cards[parent_id].stands == "dismissed" or hidden?(cards[parent_id], cards)
    end
  end

  defp count(cards) do
    children = Enum.group_by(Map.values(cards), & &1.fields["inside"], & &1.id)

    Map.new(cards, fn {id, card} ->
      {done, of} = tally(id, children, cards)
      {id, %{card | done: done, of: of}}
    end)
  end

  defp tally(id, children, cards) do
    children
    |> Map.get(id, [])
    |> Enum.reduce({0, 0}, fn child_id, {done, of} ->
      child = cards[child_id]
      {child_done, child_of} = tally(child_id, children, cards)

      counted? =
        child.fields["kind"] == "task" and child.stands not in ["dropped", "dismissed"] and
          not child.hidden

      {done + child_done + if(counted? and child.stands == "done", do: 1, else: 0),
       of + child_of + if(counted?, do: 1, else: 0)}
    end)
  end

  # ---------------------------------------------------------------------------
  # A key
  # ---------------------------------------------------------------------------

  @doc """
  A card's key, `C` and its first row's `seq`; with a day, the key a daily
  thread's card carries when named from another day's thread.
  """
  @spec key(pos_integer()) :: String.t()
  def key(seq) when is_integer(seq) and seq > 0, do: "C#{seq}"

  @spec key(pos_integer(), Date.t()) :: String.t()
  def key(seq, %Date{} = day), do: "#{Date.to_iso8601(day)}/#{key(seq)}"

  @doc "Reads a key into its day, or nil, and its `seq`."
  @spec parse_key(term()) :: {:ok, {Date.t() | nil, pos_integer()}} | :error
  def parse_key(value) when is_binary(value) do
    case String.split(value, "/") do
      [key] ->
        with {:ok, seq} <- parse_seq(key), do: {:ok, {nil, seq}}

      [day, key] ->
        with {:ok, day} <- Date.from_iso8601(day),
             {:ok, seq} <- parse_seq(key) do
          {:ok, {day, seq}}
        else
          _other -> :error
        end

      _other ->
        :error
    end
  end

  def parse_key(_value), do: :error

  # A plain key alone as a word, or a title already named in guillemets,
  # whose words are text whatever they hold. A key with a day
  # (`2026-12-18/C17`) is no plain key.
  @key_in_text ~r/«[^»]*»|(?<![\w\/])C([1-9][0-9]*)(?![\w])/

  @doc "The `seq` of each plain key `text` names outside a title named in it."
  @spec keys_in(String.t()) :: [pos_integer()]
  def keys_in(text) when is_binary(text),
    do: for([_key, seq] <- Regex.scan(@key_in_text, text), do: String.to_integer(seq))

  @doc """
  `text` with each plain key in it as the title `titles` holds for its
  `seq`, in guillemets; a key of none, and anything inside a title already
  named, stays as written. A plain key names a card within one thread, so
  `titles` are those of the thread `text` was written in.
  """
  @spec titled(String.t(), %{pos_integer() => String.t()}) :: String.t()
  def titled(text, titles) when is_binary(text) and is_map(titles) do
    Regex.replace(@key_in_text, text, fn
      named, "" ->
        named

      key, seq ->
        case titles[String.to_integer(seq)] do
          nil -> key
          title -> "«" <> title <> "»"
        end
    end)
  end

  defp parse_seq("C" <> digits) do
    if digits =~ ~r/\A[1-9][0-9]*\z/, do: {:ok, String.to_integer(digits)}, else: :error
  end

  defp parse_seq(_key), do: :error
end
