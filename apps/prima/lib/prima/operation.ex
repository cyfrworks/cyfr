# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Operation do
  @moduledoc """
  One tool action's identity, description, arguments and access/effect
  declaration. Discovery schemas and annotation views derive from these
  values. Contextual authorization belongs to the calling catalog gate.

  `resource_schemes` names the MCP resource URI schemes this operation
  reads (`compendium`, `arca`, …): an MCP `resources/read` of such a URI
  is admitted as a call of this operation, through the same gate. It is
  metadata for the resource adapter, not an access annotation, so it is
  absent from the annotation view and from discovery. A resource read is
  an external, consent-free, replay-safe read taking exactly one required
  string argument, `uri`.

  `resource` names the argument that names the resource an action touches
  and that resource's kind, `{"path", :storage_path}`,
  `{"domain", :egress_domain}` or `{"program", :program_row}`, a program
  row's id (`resource_kinds/0`). It is validated at
  declaration: the argument must be one of the action's own string
  arguments. A request's preview names the resource it touches by it
  (`Sanctum.Catalog.action_declaration/1`). Like `resource_schemes`, it
  is metadata for the gate, absent from the annotation view and from
  discovery.

  `reduces_authority` marks an action that only takes authority away:
  signing out, revoking, withdrawing consent, leaving, removing a member,
  denying someone at a door, unlinking a door, archiving. While the home's
  storage reserve is depleted (`Cyfr.StorageReserve`) the gate admits
  these, reads and the confirmations they need, and nothing else. It is
  metadata for the gate too, absent from the annotation view and from
  discovery.

  `threads` is `{module, function}` for an action whose answer may carry
  a thread's posts: `function` reads, from the actor and the answer, the
  ids of the threads whose posts it carries, so that deleting one of
  them finds the run that read it. An action that declares none carries
  no thread's posts. `read_threads/3` is the one rule every caller that
  joins a catalog call's read threads reads. Like `resource`, it is
  metadata for the gate, absent from the annotation view and from
  discovery.

  `follows_setting: true` marks an action that follows the person's own
  browser setting: with the setting off the action is refused, and with
  it on it is decided as any offered call
  (`Aqua.BrowserSetting`). It is admitted for the browser tool's in-chain
  actions alone (`validate!/1`). It is metadata for the gate, absent from
  the annotation view and from discovery.

  `recorded: false` marks a read whose admitted call the gate's decision
  audit leaves out (`Sanctum.Catalog.recorded?/2`): discovery, the audit's
  own reads, and the reads the shell makes of the caller's own state on
  its own initiative. Only a read may be unrecorded; a refusal of any
  action is recorded whatever it declares. It is metadata for the gate,
  absent from the annotation view and from discovery.

  `waits: true` marks a call that waits on something outside itself, a
  run's end or a time, as long as that takes. The gate gives it no
  handler timeout and no holder window, so its charge has no
  `holder_deadline` and its attempt's end reclaims it
  (`Sanctum.Dispatch`), and a turn's loop wakes it when a post arrives
  (`Aqua.Loop`), which the gate answers early once its handler waits. Everything else that bounds a call bounds it
  too: authorization, the grant, the charge and the attempt's end. Only a
  replay-safe read may wait, since the early answer cancels it and a
  restart dispatches it again. It is metadata for the gate and the loop,
  absent from the annotation view and from discovery. A wait is asked for
  at most `longest_wait_ms/0`, the largest time a timer holds; a longer
  one is refused at its arguments in `wait_too_long/1`'s sentence.

  A wake answers such a call early with `woken_answer/0`, the gate's
  doing once the call's handler says it waits
  (`Sanctum.RunningTasks.wake/1`, `Sanctum.RunningTasks.waiting/0`).

  `words` is what a person reads of a change of this action that waits
  for their confirmation (`Sanctum.Consent.Authz`): a `title` naming the
  act as a question's start ("Add the program"), which a surface follows
  with the preview's resource when it has one and a question mark; a
  `sentence` of what the person would not expect of it, or nil when the
  title and the details say it all (`sentence/2`); and `labels`, the one place
  that says what a person reads for each detail the preview carries
  (`Prima.Confirmation.Preview`) and in what order: a list of
  `{name, label}`, absent when it carries none, read through `label/2`
  and `labelled/2`. The confirmation's site writes the labels into the
  preview it stores (`Sanctum.Consent.Authz`), where the card, the
  device's window and the account pages read them; the title and the
  sentence travel beside it (`Sanctum.Providers.Confirmation`), and the
  attention label reads the title (`Cyfr.Providers.Attention`).

  A label names a public fact. Every detail it names is drawn on every
  one of those surfaces and stored in clear, so none is declared for a
  value that could be secret: a credential is named by its entry, its
  fields by their names. A name `Prima.Sanitizer` treats as sensitive is
  refused where the preview is built, and a secret put under any other
  name is not, which is the deciding site's to keep.

  Every action that can open a confirmation declares its words, and so does every
  action that declares `describe` or `destroys`. It is metadata for the
  surfaces, absent from the annotation view and from discovery.

  `describe` is `{module, function}` for an action whose owner says what
  a call of it takes before a person approves it on CYFR's card, and
  what it took after (`Sanctum.Catalog.describe/3`, `receipt/4`). Both
  are called with what the provider's handler is handed (its
  `context_kind`). `function/2`, with the call's arguments, answers
  `{:ok, %{details: details, takes: takes}}` or a refusal: `details` are
  facts shown beside the call's own arguments, each under a name no
  argument has (`Sanctum.Catalog`'s `detail`), and `takes` are values
  of the action's own arguments that replace the caller's, so the change
  takes what the person was shown. Beside them the owner may answer
  `sentence`, this call's own in place of the declared one, or nil for
  none: what goes, by its count. The page that asks and the card of a
  tincture's request both say it. A refusal stops the request before
  the person is asked. `function/3`, with the arguments and the call's
  success, answers `{:ok, %{details: details, kept: kept}}`, what the
  card shows the person of what was done and what the card keeps to
  read it again: the function is handed `kept` in place of the success
  on each later read. The card's details are read by the
  `labels` of `words`. It is metadata for the surfaces, absent from the
  annotation view and from discovery.

  `answers` is what a success of the action answers: a non-empty list of
  value declarations (`Prima.Arg`), each one shape a success may take,
  its `name` the variant's, unique within the action, its `description`
  saying which arguments pick it. Any type may stand at the top; a
  record is closed. An action that waits gets one more entry from here,
  never written by its owner: `"woken"`, the string `woken_answer/0`
  (`entries/1`, which every reader of the entries reads). A
  tool's output schema derives from it (`output_schema/1`), narrowed as
  its input schema is, and `answer_error/3` and `example_answer/3` hold
  an answer to it and build one from it; nothing at the gate checks an
  answer. Every action declares it: an operation without `answers` is
  not built.

  `destroys` names the argument whose value names what a call of the
  action destroys, one of its own required string arguments. The command
  line reads it from the generated catalog and, at a terminal, asks the
  action's `words`, title and sentence, and that argument's value typed
  before it calls; with no terminal it calls unasked and prints what the
  owner answers. It is metadata for the command line, absent from the
  annotation view and from discovery.
  """

  alias Prima.Arg

  @enforce_keys [:tool, :action, :description, :args, :kind, :planes, :answers]
  defstruct [
    :tool,
    :action,
    :description,
    :args,
    :kind,
    :planes,
    :permission,
    :consent,
    :scope,
    :recovery,
    :resource,
    :threads,
    :words,
    :describe,
    :destroys,
    :answers,
    auth: :required,
    resource_schemes: [],
    reduces_authority: false,
    follows_setting: false,
    recorded: true,
    waits: false
  ]

  @type t :: %__MODULE__{
          tool: String.t(),
          action: String.t(),
          description: String.t(),
          args: [Arg.t()],
          kind: :read | :write | :execute | :destructive | :external,
          planes: [:external | :in_chain],
          auth: :anonymous | :signed_in | :required,
          permission: atom() | nil,
          consent: :interactive | :staging | nil,
          scope: :platform | nil,
          recovery: :replay_safe | nil,
          resource: {String.t(), resource_kind()} | nil,
          resource_schemes: [String.t()],
          reduces_authority: boolean(),
          follows_setting: boolean(),
          recorded: boolean(),
          waits: boolean(),
          threads: {module(), atom()} | nil,
          words: words() | nil,
          describe: {module(), atom()} | nil,
          destroys: String.t() | nil,
          answers: [Arg.t(), ...]
        }

  @typedoc """
  A change's one sentence, or nil for none. Where it turns on a public
  fact the change's preview carries, the detail's name and the sentence
  for each of its values.
  """
  @type sentence :: String.t() | nil | {String.t(), %{String.t() => String.t()}}

  @typedoc "What a person reads of a change waiting for their confirmation."
  @type words :: %{
          required(:title) => String.t(),
          required(:sentence) => sentence(),
          optional(:labels) => [{String.t(), String.t()}]
        }

  @typedoc "The kinds of resource an action's argument may name."
  @type resource_kind :: :storage_path | :egress_domain | :program_row

  @valid_planes [:external, :in_chain]
  @resource_kinds [:storage_path, :egress_domain, :program_row]

  @words_shape "words are a title, a sentence or nil, and one label by detail name, in order"

  # The largest time an Erlang timer holds, in milliseconds.
  @longest_wait_ms 4_294_967_295

  # The arguments a running chain's host stamps on its call.
  @host_stamped ~w(parent_execution_id root_execution_id thread_id called_by_page attempt
                   call_id parent_call_id turn_id fence step_id)

  @doc """
  The argument names a running chain's host owns on an in-chain call: the
  gate drops a caller's own value of each before the cast and stamps the
  host's lineage in their place (`Sanctum.Gate.call_in_chain/5`).
  """
  @spec host_stamped() :: [String.t()]
  def host_stamped, do: @host_stamped

  @doc "The longest a call that waits may be asked to wait, in milliseconds."
  @spec longest_wait_ms() :: pos_integer()
  def longest_wait_ms, do: @longest_wait_ms

  @doc """
  The sentence a wait longer than `longest_wait_ms/0` is refused with,
  naming the argument `field` that asked for it.
  """
  @spec wait_too_long(String.t()) :: String.t()
  def wait_too_long(field) when is_binary(field),
    do:
      "#{field} is further off than a wait holds, #{@longest_wait_ms} ms (about 49 days); " <>
        "make a schedule to be woken later instead"

  @woken_answer "A message arrived, so this wait ended early. What it waited for goes on: " <>
                  "answer the message, and wait again if you still need to."

  @doc """
  What a call that waits answers when a wake ended it early: its one
  definition, which the gate answers with (`Sanctum.Dispatch`).
  """
  @spec woken_answer() :: String.t()
  def woken_answer, do: @woken_answer

  @doc "The kinds of resource a `resource:` declaration may name."
  @spec resource_kinds() :: [resource_kind()]
  def resource_kinds, do: @resource_kinds

  @doc "The supported authorization planes."
  @spec valid_planes() :: [atom()]
  def valid_planes, do: @valid_planes

  @annotation_fields [
    :kind,
    :planes,
    :auth,
    :permission,
    :consent,
    :scope,
    :recovery
  ]

  @doc "Declare an action, refusing invalid or contradictory declarations."
  @spec new(String.t(), String.t(), String.t(), [Arg.t()], keyword()) :: t()
  def new(tool, action, description, args, opts) do
    unknown =
      Keyword.keys(opts) --
        [
          :resource,
          :resource_schemes,
          :reduces_authority,
          :follows_setting,
          :recorded,
          :waits,
          :threads,
          :words,
          :describe,
          :destroys,
          :answers | @annotation_fields
        ]

    if unknown != [], do: raise(ArgumentError, "unknown operation annotations")

    op =
      struct!(
        __MODULE__,
        Keyword.merge(opts, tool: tool, action: action, description: description, args: args)
      )

    validate!(op)
    op
  end

  @doc """
  Every entry a success of `op` may take: its declared `answers`, and on
  an action that waits the `"woken"` string after them, however the
  operation was built.
  """
  @spec entries(t()) :: [Arg.t(), ...]
  def entries(%__MODULE__{waits: true, answers: answers}), do: answers ++ [woken()]
  def entries(%__MODULE__{answers: answers}), do: answers

  defp woken,
    do:
      Arg.new("woken", :string,
        description: "What the wait answers when a message ended it early",
        enum: [@woken_answer]
      )

  @doc "Validate a declaration, including structs updated after construction."
  @spec validate!(t()) :: :ok
  def validate!(%__MODULE__{} = op) do
    unless Enum.all?([op.tool, op.action, op.description], &(is_binary(&1) and &1 != "")),
      do: raise(ArgumentError, "operation identity and description must be non-empty strings")

    unless Prima.OperationName.part?(op.tool) and Prima.OperationName.part?(op.action),
      do: raise(ArgumentError, "an operation's tool and action are each a name's part")

    unless op.kind in [:read, :write, :execute, :destructive, :external] and
             is_list(op.planes) and op.planes != [] and
             Enum.all?(op.planes, &(&1 in @valid_planes)) and
             op.auth in [:anonymous, :signed_in, :required] and
             op.consent in [nil, :interactive, :staging] and
             op.scope in [nil, :platform] and op.recovery in [nil, :replay_safe] and
             is_boolean(op.reduces_authority) and is_boolean(op.follows_setting) and
             is_boolean(op.recorded) and is_boolean(op.waits) and
             (is_nil(op.permission) or is_atom(op.permission)),
           do: raise(ArgumentError, "invalid operation annotation")

    if op.recovery == :replay_safe and op.kind != :read,
      do: raise(ArgumentError, "only explicitly reviewed reads can be replay-safe")

    if op.reduces_authority and op.kind == :read,
      do: raise(ArgumentError, "a read takes no authority away")

    if not op.recorded and op.kind != :read,
      do: raise(ArgumentError, "only a read may go unrecorded")

    if op.waits and op.recovery != :replay_safe,
      do: raise(ArgumentError, "only a replay-safe read may wait")

    if op.follows_setting and (op.tool != "browser" or op.planes != [:in_chain]),
      do: raise(ArgumentError, "only the browser tool's in-chain actions follow the setting")

    if Enum.any?(op.args, &(&1.name == "action")),
      do: raise(ArgumentError, "action is the operation discriminator")

    _ = Arg.schema(op.args)

    if op.scope == :platform and op.planes != [:external],
      do: raise(ArgumentError, "platform actions must be external")

    validate_resource_schemes!(op)
    validate_resource!(op)
    validate_threads!(op)
    validate_words!(op)
    validate_describe!(op)
    validate_destroys!(op)
    validate_answers!(op)
  end

  defp validate_answers!(%__MODULE__{answers: [_ | _] = answers} = op) do
    unless Enum.all?(answers, &is_struct(&1, Arg)),
      do: raise(ArgumentError, "answers are a non-empty list of value declarations")

    if Enum.any?(answers, &(&1.name == "woken")),
      do: raise(ArgumentError, "woken is the answer Prima.Operation adds to a wait")

    # The record check: unique non-empty names, each a valid declaration.
    _ = Arg.schema(answers)

    Enum.each(answers, &validate_answer_enums!/1)

    # Every example is one its entry's check accepts, or the declaration
    # holds a constraint no example can be made for.
    for %Arg{name: name} <- answers, size <- [:full, :least] do
      if answer_error(op, name, example_answer(op, name, size)),
        do:
          raise(
            ArgumentError,
            "answer #{name} declares a constraint no #{size} example meets: " <>
              "give a field the generator cannot make one for an example its declaration " <>
              "accepts; bounds a record's fields cannot reach are not supported"
          )
    end

    for {name, [_, _ | _] = types} <-
          answers
          |> Enum.flat_map(fn
            %Arg{type: {:record, fields}} -> Enum.map(fields, &{&1.name, field_type(&1)})
            %Arg{} -> []
          end)
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)),
        length(Enum.uniq(types)) > 1 do
      raise ArgumentError, "answer field #{name} declares different types across answers"
    end

    :ok
  end

  defp validate_answers!(%__MODULE__{}),
    do: raise(ArgumentError, "answers are a non-empty list of value declarations")

  # The command line reads an answer's enum as a string type that lists
  # its values, so an answer's enum lists strings alone.
  defp validate_answer_enums!(%Arg{enum: enum, type: type} = arg) do
    unless is_nil(enum) or (type == :string and Enum.all?(enum, &is_binary/1)),
      do:
        raise(
          ArgumentError,
          "answer field #{arg.name || "item"} declares an enum of other than strings, " <>
            "which an answer does not support"
        )

    case type do
      {:record, fields} -> Enum.each(fields, &validate_answer_enums!/1)
      {kind, item} when kind in [:array, :map] -> validate_answer_enums!(item)
      _scalar -> :ok
    end
  end

  # What one field is across a tool's answers: its type and constraints,
  # not its presence or its words.
  defp field_type(%Arg{} = arg),
    do: Map.take(arg, [:type, :nullable, :enum, :min, :max, :pattern])

  defp validate_describe!(%__MODULE__{describe: nil}), do: :ok

  defp validate_describe!(%__MODULE__{describe: {module, function}, words: words})
       when is_atom(module) and is_atom(function) do
    if is_nil(words),
      do: raise(ArgumentError, "an action that declares describe declares its words"),
      else: :ok
  end

  defp validate_describe!(%__MODULE__{}),
    do: raise(ArgumentError, "describe must be {module, function}")

  defp validate_destroys!(%__MODULE__{destroys: nil}), do: :ok

  defp validate_destroys!(%__MODULE__{destroys: name, args: args, words: words})
       when is_binary(name) do
    case Enum.find(args, &(&1.name == name)) do
      %Arg{type: :string, required: true} when not is_nil(words) ->
        :ok

      %Arg{type: :string, required: true} ->
        raise ArgumentError, "an action that declares destroys declares its words"

      %Arg{} ->
        raise ArgumentError, "the destroyed argument #{name} must be a required string"

      nil ->
        raise ArgumentError, "destroys names an argument the action lacks: #{name}"
    end
  end

  defp validate_destroys!(%__MODULE__{}),
    do: raise(ArgumentError, "destroys names one of the action's arguments")

  defp validate_words!(%__MODULE__{words: nil}), do: :ok

  defp validate_words!(%__MODULE__{words: %{title: title, sentence: sentence} = words}) do
    unless Map.keys(words) -- [:title, :sentence, :labels] == [] and text?(title) and
             sentence?(sentence) and labels?(Map.get(words, :labels, [])),
           do: raise(ArgumentError, @words_shape)

    :ok
  end

  defp validate_words!(%__MODULE__{}),
    do: raise(ArgumentError, @words_shape)

  defp sentence?(nil), do: true

  defp sentence?({detail, %{} = by_value}) when map_size(by_value) > 0,
    do: text?(detail) and Enum.all?(by_value, &labelled?/1)

  defp sentence?(sentence), do: text?(sentence)

  # One label a detail, each a name and what a person reads for it.
  defp labels?(labels) when is_list(labels) do
    Enum.all?(labels, &labelled?/1) and Enum.uniq_by(labels, &elem(&1, 0)) == labels
  end

  defp labels?(_labels), do: false

  defp labelled?({name, label}), do: text?(name) and text?(label)
  defp labelled?(_label), do: false

  defp text?(text), do: is_binary(text) and text != ""

  @doc """
  The question's start `words` give an act on what `named` names: the
  name where the title holds `{name}` ("Remove {name} from this chat"),
  else after it; with no name, the title without it.
  """
  @spec title(words(), String.t() | nil) :: String.t()
  def title(%{title: title}, nil), do: Regex.replace(~r/\{name\}('s)? /, title, "")

  def title(%{title: title}, named) when is_binary(named) do
    case String.split(title, "{name}", parts: 2) do
      [before, rest] -> before <> named <> rest
      [title] -> title <> " " <> named
    end
  end

  @doc """
  The one sentence `words` give a change whose preview carries `details`,
  or nil for none: a sentence that turns on a detail is the one for its
  value, and none where the details do not carry it.
  """
  @spec sentence(words() | nil, map()) :: String.t() | nil
  def sentence(%{sentence: {detail, by_value}}, details), do: by_value[details[detail]]
  def sentence(%{sentence: sentence}, _details), do: sentence
  def sentence(nil, _details), do: nil

  @doc """
  What a person reads for the detail `name` of a change whose operation
  declares `words`: its label, or its own name where they give it none.
  """
  @spec label(words() | nil, String.t()) :: String.t()
  def label(words, name) when is_binary(name) do
    case List.keyfind(declared_labels(words), name, 0) do
      {^name, label} -> label
      nil -> name
    end
  end

  @doc """
  The details `names` with what a person reads for each (`label/2`), in
  the order a person reads them: the labels' own, then the names they give
  no label, by name. Every name is answered, so no detail goes unsaid.
  """
  @spec labelled(words() | nil, [String.t()]) :: [{String.t(), String.t()}]
  def labelled(words, names) when is_list(names) do
    declared =
      for {name, _label} = labelled <- declared_labels(words), name in names, do: labelled

    undeclared = Enum.sort(names -- Enum.map(declared, &elem(&1, 0)))
    declared ++ Enum.map(undeclared, &{&1, &1})
  end

  defp declared_labels(%{labels: labels}), do: labels
  defp declared_labels(_words), do: []

  @doc """
  The ids of the threads whose posts a call of `op` carries into its
  caller, sorted and without duplicates: for a success of an action that
  declares `threads`, what its function reads from `actor` and the
  answer, when that is a list of thread ids; for anything else, none.
  """
  @spec read_threads(t() | nil, Prima.Actor.t() | nil, term()) :: [String.t()]
  def read_threads(%__MODULE__{threads: {module, function}}, actor, {:ok, answer}) do
    case apply(module, function, [actor, answer]) do
      ids when is_list(ids) ->
        if Enum.all?(ids, &(is_binary(&1) and &1 != "")),
          do: ids |> Enum.uniq() |> Enum.sort(),
          else: []

      _unreadable ->
        []
    end
  end

  def read_threads(_op, _actor, _result), do: []

  defp validate_threads!(%__MODULE__{threads: nil}), do: :ok

  defp validate_threads!(%__MODULE__{threads: {module, function}})
       when is_atom(module) and is_atom(function),
       do: :ok

  defp validate_threads!(%__MODULE__{}),
    do: raise(ArgumentError, "threads must be {module, function}")

  defp validate_resource!(%__MODULE__{resource: nil}), do: :ok

  defp validate_resource!(%__MODULE__{resource: {name, kind}, args: args})
       when is_binary(name) and kind in @resource_kinds do
    case Enum.find(args, &(&1.name == name)) do
      %Arg{type: :string} -> :ok
      %Arg{} -> raise ArgumentError, "the resource argument #{name} must be a string"
      nil -> raise ArgumentError, "the resource names an argument the action lacks: #{name}"
    end
  end

  defp validate_resource!(%__MODULE__{}),
    do:
      raise(
        ArgumentError,
        "a resource is {argument, :storage_path | :egress_domain | :program_row}"
      )

  # A URI scheme as RFC 3986 spells it, lowercase only, so one scheme has
  # one spelling in the index the resource adapter derives.
  @scheme ~r/\A[a-z][a-z0-9+.\-]*\z/

  defp validate_resource_schemes!(%__MODULE__{resource_schemes: []}), do: :ok

  defp validate_resource_schemes!(%__MODULE__{resource_schemes: [_ | _] = schemes} = op) do
    unless Enum.all?(schemes, &(is_binary(&1) and Regex.match?(@scheme, &1))) and
             length(Enum.uniq(schemes)) == length(schemes),
           do: raise(ArgumentError, "resource schemes must be unique lowercase URI schemes")

    unless op.kind == :read and op.planes == [:external] and is_nil(op.consent) and
             op.recovery == :replay_safe and uri_argument?(op.args),
           do:
             raise(
               ArgumentError,
               "a resource read is an external, consent-free, replay-safe read of one required uri"
             )

    :ok
  end

  defp validate_resource_schemes!(%__MODULE__{}),
    do: raise(ArgumentError, "resource schemes must be a list")

  defp uri_argument?([%Arg{name: "uri", type: :string, required: true, nullable: false}]),
    do: true

  defp uri_argument?(_args), do: false

  @doc "Materialize a tool's discovery and annotation views from its operations."
  @spec tool([t()], keyword()) :: map()
  def tool([%__MODULE__{} = first | _] = operations, opts \\ []) do
    Enum.each(operations, &validate!/1)

    unless Enum.all?(operations, &(&1.tool == first.tool)) and
             length(operations) == length(Enum.uniq_by(operations, & &1.action)),
           do: raise(ArgumentError, "a tool must have unique actions sharing its identity")

    unknown = Keyword.keys(opts) -- [:description, :title, :icons]
    if unknown != [], do: raise(ArgumentError, "unknown tool metadata")

    views(operations, opts)
  end

  # The views of operations already validated, which `tool/2` built and
  # `restrict/2` narrows: a narrowed listing validates nothing again.
  defp views([first | _] = operations, opts) do
    %{
      name: first.tool,
      description: Keyword.get(opts, :description, first.description),
      operations: operations,
      input_schema: schema(operations),
      annotations: %{
        readOnlyHint: Enum.all?(operations, &(&1.kind == :read)),
        destructiveHint: Enum.any?(operations, &(&1.kind == :destructive)),
        actions: Map.new(operations, &{&1.action, annotations(&1)})
      }
    }
    |> Map.merge(Map.new(Keyword.take(opts, [:title, :icons])))
    |> Prima.MapUtil.put_present(:output_schema, output_schema(operations))
  end

  @doc """
  The output schema of `operations`, the actions a caller is shown of one
  tool: nil unless every entry of every one,
  a wait's woken one included, is an object (a record or a map, not
  nullable); one entry in all, its schema; more, an object whose `anyOf`
  lists each distinct entry's schema. `tool/2` derives it, so every
  narrowing (`restrict/2`) serves the answers of exactly the actions it
  keeps.
  """
  @spec output_schema([t()]) :: map() | nil
  def output_schema(operations) when is_list(operations) do
    entries = Enum.flat_map(operations, &entries/1)

    if entries != [] and Enum.all?(entries, &object_entry?/1) do
      case entries |> Enum.map(&Arg.value_schema/1) |> Enum.uniq() do
        [schema] -> schema
        schemas -> %{"type" => "object", "anyOf" => schemas}
      end
    end
  end

  defp object_entry?(%Arg{type: {kind, _}, nullable: false}) when kind in [:record, :map],
    do: true

  defp object_entry?(_entry), do: false

  @doc """
  Why `answer`, a success of `op`, is not the entry named `entry`, or
  nil when it is: the answer as the wire carries it (encoded to JSON and
  read back), held to that one entry by `Prima.Arg.check/2`. An answer
  JSON cannot hold is its own sentence. It runs in tests and the
  generator, never at the gate.
  """
  @spec answer_error(t(), String.t(), term()) :: String.t() | nil
  def answer_error(%__MODULE__{} = op, entry, answer) when is_binary(entry) do
    case Enum.find(entries(op), &(&1.name == entry)) do
      nil ->
        "#{op.tool}.#{op.action} declares no answer named #{entry}"

      declared ->
        case Prima.Json.encode(answer) do
          {:ok, json} -> Arg.check(declared, Jason.decode!(json))
          {:error, :unencodable} -> "The answer is not JSON: #{inspect(answer, limit: 5)}"
        end
    end
  end

  # What a JSON value stands for in an example: a number past a double's
  # exact integers and a float that is whole, which a reader must keep.
  @example_json %{"n" => 9_007_199_254_740_993, "f" => 1.0}

  @doc """
  The entry named `entry` of `op`'s answers as its handler answers it, a
  native term, a record's fields under atom keys. `:full` has every
  field, optional ones present, nullable ones not null, a list of one
  item, a map of one key `"k"`, a JSON value `#{inspect(@example_json)}`;
  `:least` has the required fields alone, nullable ones nil, lists and
  maps as short as their bounds allow, a JSON value nil. It is the
  examples' one definition: the vector carries it, encoded.
  """
  @spec example_answer(t(), String.t(), :full | :least) :: term()
  def example_answer(%__MODULE__{} = op, entry, size) when size in [:full, :least] do
    case Enum.find(entries(op), &(&1.name == entry)) do
      nil -> raise ArgumentError, "#{op.tool}.#{op.action} declares no answer named #{entry}"
      declared when size == :full -> example(%{declared | nullable: false}, size)
      declared -> example(declared, size)
    end
  end

  defp example(%Arg{nullable: true}, :least), do: nil
  defp example(%Arg{example: given}, _size) when not is_nil(given), do: given
  defp example(%Arg{enum: [first | _]}, _size), do: first
  defp example(%Arg{type: :json}, :least), do: nil
  defp example(%Arg{type: :json}, :full), do: @example_json

  defp example(%Arg{type: :string} = arg, _size),
    do: String.duplicate("x", within(max(arg.min || 1, 1), arg.max))

  defp example(%Arg{type: :integer, min: nil} = arg, _size), do: within(1, arg.max)
  defp example(%Arg{type: :integer, min: low}, _size), do: ceil(low)
  defp example(%Arg{type: :number} = arg, _size), do: arg.min || within(1.5, arg.max)
  defp example(%Arg{type: :boolean}, :least), do: false
  defp example(%Arg{type: :boolean}, :full), do: true

  defp example(%Arg{type: {:array, item}} = arg, size),
    do: List.duplicate(example(item, size), items(arg, size))

  defp example(%Arg{type: {:map, value}} = arg, size) do
    case items(arg, size) do
      1 when size == :full -> %{"k" => example(value, size)}
      count -> Map.new(1..count//1, &{"k#{&1}", example(value, size)})
    end
  end

  # A field's atom key is its declared name: a finite set written in
  # source, read here by tests and the generator alone, never from a
  # caller's input. A handler not yet loaded has not made the atom, so
  # String.to_existing_atom/1 would refuse a declared field.
  defp example(%Arg{type: {:record, fields}}, size) do
    for field <- fields,
        size == :full or field.required,
        into: %{},
        # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
        do: {String.to_atom(field.name), example(field, size)}
  end

  defp items(%Arg{min: min}, :least), do: min || 0
  defp items(%Arg{min: min, max: max}, :full), do: within(max(min || 1, 1), max)

  defp within(value, nil), do: value
  defp within(value, high), do: min(value, high)

  @doc "An action's access/effect annotations, with absent optional fields omitted."
  @spec annotations(t()) :: map()
  def annotations(%__MODULE__{} = op),
    do: op |> Map.take(@annotation_fields) |> Map.reject(fn {_key, value} -> is_nil(value) end)

  # Per-declaration constraints that a merged property may loosen or drop.
  # Everything else in a value schema is its shape, which every action
  # declaring the name must share.
  @bounds [
    {"minimum", "maximum"},
    {"minLength", "maxLength"},
    {"minItems", "maxItems"},
    {"minProperties", "maxProperties"}
  ]
  @agreed ["pattern", "default"]
  @loose ["description", "enum" | @agreed] ++ Enum.flat_map(@bounds, &Tuple.to_list/1)

  @doc """
  One flat object schema for a tool: the action discriminator plus one
  property per argument name, merged across the actions that declare it.

  Model APIs refuse `oneOf`, `anyOf` and `allOf` at the top level of a tool
  schema, so discovery is a single object and `cast/2` remains the place
  where each call meets its own action's declaration. A merged property is
  the loosest of its declarations: nullable when any action accepts null,
  the union of their enums, the widest of their bounds, and a pattern or
  default only when every declaration agrees. An argument declared by a
  subset of the actions names them in its description. `required` lists
  the arguments every action requires. One name declared with different
  shapes across a tool's actions is a declaration error. The operations
  are the ones `tool/2` validated: building the schema validates nothing
  again, so a narrowed listing runs no declaration check.
  """
  @spec schema([t()]) :: map()
  def schema(operations) do
    actions = Enum.map(operations, & &1.action)

    declared =
      operations
      |> Enum.flat_map(fn op -> Enum.map(op.args, &{&1.name, {op.action, &1}}) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    properties =
      Map.new(declared, fn {name, entries} -> {name, merge_property(name, entries, actions)} end)

    required =
      for {name, entries} <- declared,
          length(entries) == length(actions),
          Enum.all?(entries, fn {_action, arg} -> arg.required end),
          do: name

    %{
      "type" => "object",
      "properties" => Map.put(properties, "action", %{"type" => "string", "enum" => actions}),
      "required" => ["action" | Enum.sort(required)],
      "additionalProperties" => false
    }
  end

  defp merge_property(name, entries, actions) do
    schemas = Enum.map(entries, fn {_action, arg} -> Arg.value_schema(arg) end)

    case schemas |> Enum.map(&shape/1) |> Enum.uniq() do
      [shape] ->
        shape
        |> merge_nullable(schemas)
        |> merge_enum(schemas)
        |> merge_bounds(schemas)
        |> merge_agreed(schemas)
        |> merge_description(schemas, Enum.map(entries, &elem(&1, 0)), actions)

      _ ->
        raise ArgumentError, "argument #{name} declares different types across actions"
    end
  end

  defp shape(schema) do
    case Map.drop(schema, @loose) do
      %{"type" => [type, "null"]} = shape -> Map.put(shape, "type", type)
      shape -> shape
    end
  end

  defp merge_nullable(shape, schemas) do
    if Enum.any?(schemas, &match?(%{"type" => [_, "null"]}, &1)),
      do: Map.update!(shape, "type", &[&1, "null"]),
      else: shape
  end

  defp merge_enum(shape, schemas) do
    if Enum.all?(schemas, &Map.has_key?(&1, "enum")),
      do: Map.put(shape, "enum", schemas |> Enum.flat_map(& &1["enum"]) |> Enum.uniq()),
      else: shape
  end

  defp merge_bounds(shape, schemas) do
    Enum.reduce(@bounds, shape, fn {low, high}, shape ->
      shape
      |> merge_bound(schemas, low, &Enum.min/1)
      |> merge_bound(schemas, high, &Enum.max/1)
    end)
  end

  defp merge_bound(shape, schemas, key, pick) do
    if Enum.all?(schemas, &Map.has_key?(&1, key)),
      do: Map.put(shape, key, pick.(Enum.map(schemas, & &1[key]))),
      else: shape
  end

  defp merge_agreed(shape, schemas) do
    Enum.reduce(@agreed, shape, fn key, shape ->
      case schemas |> Enum.map(&Map.fetch(&1, key)) |> Enum.uniq() do
        [{:ok, value}] -> Map.put(shape, key, value)
        _ -> shape
      end
    end)
  end

  defp merge_description(shape, schemas, declared_by, actions) do
    description = Enum.find_value(schemas, & &1["description"])

    scope =
      if length(declared_by) < length(actions),
        do: "Actions: #{Enum.join(declared_by, ", ")}.",
        else: nil

    case Enum.reject([description, scope], &is_nil/1) do
      [] -> shape
      parts -> Map.put(shape, "description", Enum.join(parts, " "))
    end
  end

  @doc """
  Keep only selected actions of a tool `tool/2` built, rebuilding every
  derived view together: the schema, its `required`, each property's
  description and bounds, and the hints are those of the actions kept.
  Each kept operation stays as declared. Nil when none is kept; the
  definition itself when all are.
  """
  @spec restrict(map(), [String.t()]) :: map() | nil
  def restrict(%{operations: operations} = definition, actions) do
    case Enum.filter(operations, &(&1.action in actions)) do
      [] ->
        nil

      ^operations ->
        definition

      selected ->
        views(selected, Map.to_list(Map.take(definition, [:description, :title, :icons])))
    end
  end

  @doc "Validate action arguments, using Arg integer normalization without inserting defaults."
  @spec cast(map(), term()) :: {:ok, map()} | {:error, term()}
  def cast(%{name: name, operations: operations}, input) when is_map(input) do
    case Map.fetch(input, "action") do
      :error ->
        {:error, :action_missing}

      {:ok, action} when is_binary(action) ->
        case Enum.find(operations, &(&1.action == action)) do
          nil ->
            {:error, {:unknown_action, name <> "." <> action}}

          operation ->
            case Arg.cast(operation.args, Map.delete(input, "action")) do
              {:ok, args} -> {:ok, Map.put(args, "action", action)}
              {:error, message} -> {:error, {:invalid_argument, message}}
            end
        end

      {:ok, _} ->
        {:error, {:invalid_argument, "Field 'action' must be a string"}}
    end
  end

  def cast(_definition, _input), do: {:error, {:invalid_argument, "Arguments must be an object"}}

  @doc """
  A call's arguments as a log records them (`Prima.Arg.logged/2`) under
  the declaration of the action it names: bulk content measured, never
  kept. What no declaration names is measured too
  (`Prima.Arg.undeclared/1`): an argument the action does not declare, and
  the whole of a call naming no declared action. `cast/2` refuses both, so
  a call that runs is recorded by its declarations alone.
  """
  @spec logged(map(), term()) :: term()
  def logged(%{operations: operations}, %{} = input) when not is_struct(input) do
    case Enum.find(operations, &(&1.action == Map.get(input, "action"))) do
      nil ->
        Arg.undeclared(input)

      operation ->
        names = ["action" | Enum.map(operation.args, & &1.name)]
        {declared, undeclared} = Map.split(input, names)

        operation.args
        |> Arg.logged(declared)
        |> Map.merge(Map.new(undeclared, fn {key, value} -> {key, Arg.undeclared(value)} end))
    end
  end

  def logged(_definition, input), do: Arg.undeclared(input)

  @doc """
  What a success of `action` answered as a log records it: each field an
  answer of the action declares as bulk content measured, as an argument
  is (`logged/2`). An action whose answers declare none, or that the tool
  does not hold, is answered as it came.
  """
  @spec logged_answer(map(), term(), term()) :: term()
  def logged_answer(%{operations: operations}, action, answer) when is_map(answer) do
    fields =
      for operation <- operations,
          operation.action == action,
          %Arg{type: {:record, fields}} <- operation.answers,
          field <- fields,
          Arg.bulk?(field),
          uniq: true,
          do: field

    # A handler's answer names its fields by atoms; a declaration, and the
    # log's JSON, by text.
    if fields == [],
      do: answer,
      else: Arg.logged(fields, answer |> Prima.Json.safe_encode() |> Jason.decode!())
  end

  def logged_answer(_definition, _action, answer), do: answer
end
