# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Mix.Tasks.Ops.Gen.Cli do
  @shortdoc "Render typed operation arguments for the CLI"

  @moduledoc """
  Renders external operation names and typed arguments from the catalog's
  declarations into `apps/codex/internal/ops/catalog_gen.go`. Optional fields
  preserve omission separately from an explicit zero, false, empty or null.
  Each argument struct serializes its declared action discriminator.

  The file also carries the rosters the CLI validates and classifies by,
  read from their owners: the need kinds a vault entry answers
  (`Prima.Manifest.Needs.binding_kinds/0`) and the permissions a key
  made without any holds (`Sanctum.ApiKey.presets/0`'s first); each
  permission an API key may hold with what it lets the key do
  (`Sanctum.ApiKey.permissions/0`); the plain sentence for each of
  CYFR's words its help shows (`Prima.Glossary.sentence/1`); and each
  operation that declares what it destroys, with the argument that names
  it, its words sentence (`Prima.Operation`'s `destroys`), which every
  command asks for at a terminal before it calls, and whether only a
  person makes it: the consent the gate reads from the same declaration
  (`Prima.Operation.annotations/1`'s `consent: :interactive`).

  Each external operation, by what it declares it answers
  (`Prima.Operation`'s `answers`), gets `<Tool><Action>Answer`, the type
  the command line reads its answer into (`ops.ReadAnswer`), and
  `AnswerFor` names it: a record a struct whose fields are required only
  when every record entry requires them, an optional field a `Field`, a
  nullable one a pointer, an integer an `Int` (a number with no fraction,
  as the cast reads one), a JSON value a `json.RawMessage` kept whole, a
  string enum a string type that reads only its values; an answer with
  any entry not a record is a `json.RawMessage`.

  It also writes the operation contract's vector,
  `tests/fixtures/operation_contract.json`, that every caller of the gate
  is held to (`vector/1`).

      mix ops.gen.cli
      mix ops.gen.cli --check
  """

  use Boundary, classify_to: Cyfr.Mix

  use Mix.Task

  @target "apps/codex/internal/ops/catalog_gen.go"
  @vector "tests/fixtures/operation_contract.json"

  @impl Mix.Task
  def run(args) do
    if args not in [[], ["--check"]], do: Mix.raise("usage: mix ops.gen.cli [--check]")

    Mix.Task.run("app.config")
    path = Path.join(root(), @target)
    rendered = render()
    vector_path = Path.join(root(), @vector)
    vector = vector()

    case args do
      ["--check"] ->
        # arca:bypass-ok=E — the render's home is a tracked source file.
        if current?(File.read(path), rendered) do
          Mix.shell().info("#{@target} is current")
        else
          Mix.raise("#{@target} is stale — run `mix ops.gen.cli`")
        end

        # arca:bypass-ok=E — the vector's home is a tracked fixture.
        if File.read(vector_path) == {:ok, vector} do
          Mix.shell().info("#{@vector} is current")
        else
          Mix.raise("#{@vector} is stale — run `mix ops.gen.cli`")
        end

      [] ->
        # arca:bypass-ok=E
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, rendered)
        Cyfr.Mix.gofmt(path)
        Mix.shell().info("wrote #{@target}")
        # arca:bypass-ok=E
        File.write!(vector_path, vector)
        Mix.shell().info("wrote #{@vector}")
    end
  end

  @doc """
  Whether a checked-in file carries the render, ignoring whitespace
  that `gofmt` changes around declarations and fields.
  """
  @spec current?({:ok, String.t()} | {:error, term()}, String.t()) :: boolean()
  def current?({:ok, file}, rendered), do: tokens(file) == tokens(rendered)
  def current?(_missing, _rendered), do: false

  defp tokens(text) do
    Regex.scan(
      ~r/`[^`]*`|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\/\/[^\r\n]*|\/\*[\s\S]*?\*\/|[\p{L}\p{N}_]+|<<=|>>=|&\^=|:=|==|!=|<=|>=|&&|\|\||<<|>>|&\^|\+\+|--|\.\.\.|<-|[+*\/=%&|^!-]=|\S/u,
      text
    )
  end

  @doc "The file's text, from the loaded catalog."
  @spec render() :: String.t()
  def render, do: render(operations())

  @doc "The loaded catalog's external operations."
  @spec operations() :: [Prima.Operation.t()]
  def operations do
    for provider <- Sanctum.Catalog.configured_providers(),
        tool <- provider.tools(),
        operation <- tool.operations,
        :external in operation.planes,
        do: operation
  end

  @doc "Every operation the loaded catalog declares, on either plane."
  @spec all_operations() :: [Prima.Operation.t()]
  def all_operations do
    for provider <- Sanctum.Catalog.configured_providers(),
        tool <- provider.tools(),
        operation <- tool.operations,
        do: operation
  end

  @typedoc "A roster the file carries: its Go name, its comment and its values."
  @type roster :: {String.t(), String.t(), [String.t()]}

  @doc "The rosters the file carries, read from their owners."
  @spec rosters() :: [roster()]
  def rosters do
    [
      {"BindingKinds", "every need kind a vault entry answers: the credential kinds",
       Prima.Manifest.Needs.binding_kinds()},
      {"KeyDefaultPermissions", "the permissions an API key made without any holds",
       Sanctum.ApiKey.presets() |> hd() |> elem(1)}
    ]
  end

  # The words the CLI's help says, each with its sentence beside it.
  @glossary_words [:compendium, :entry, :reagent, :tincture, :reference]

  @doc "The sentences the file carries, by word, from `Prima.Glossary`."
  @spec glossary() :: [{String.t(), String.t()}]
  def glossary do
    Enum.map(@glossary_words, &{Atom.to_string(&1), Prima.Glossary.sentence(&1)})
  end

  @doc "Render declarations, rosters, permissions and sentences, without the catalog."
  @spec render(
          [Prima.Operation.t()],
          [roster()],
          [{String.t(), String.t()}],
          [{String.t(), String.t()}]
        ) :: String.t()
  def render(
        operations,
        rosters \\ rosters(),
        glossary \\ glossary(),
        permissions \\ Sanctum.ApiKey.permissions()
      ) do
    operations = Enum.sort_by(operations, &{&1.tool, &1.action})

    by_tool =
      operations
      |> Enum.group_by(& &1.tool, & &1.action)
      |> Enum.sort()

    tools =
      Enum.map_join(by_tool, "\n", fn {tool, _} ->
        ~s(\t#{ident(tool)} = "#{tool}")
      end)

    actions =
      Enum.map_join(by_tool, "\n", fn {tool, actions} ->
        Enum.map_join(actions, "\n", fn action ->
          ~s(\t#{ident(tool)}#{ident(action)} = "#{action}")
        end)
      end)

    table =
      Enum.map_join(by_tool, "\n", fn {tool, actions} ->
        list = Enum.map_join(actions, ", ", &~s("#{&1}"))
        ~s(\t"#{tool}": {#{list}},)
      end)

    rosters =
      Enum.map_join(rosters, "\n", fn {name, comment, values} ->
        list = Enum.map_join(values, ", ", &~s("#{&1}"))
        "// #{name} lists #{comment}.\nvar #{name} = []string{#{list}}\n"
      end)

    sentences =
      Enum.map_join(glossary, "\n", fn {word, sentence} ->
        ~s(\t#{Jason.encode!(word)}: #{Jason.encode!(sentence)},)
      end)

    destroys =
      for %Prima.Operation{destroys: arg, words: %{sentence: sentence} = words} = operation <-
            operations,
          is_binary(arg) do
        name = Jason.encode!(name(operation))

        labels =
          words
          |> Map.get(:labels, [])
          |> Enum.sort()
          |> Enum.map_join(", ", fn {field, label} ->
            "#{Jason.encode!(field)}: #{Jason.encode!(label)}"
          end)

        # The gate's own source: an act whose annotation the gate sends to
        # the interactive check admits a signed-in person alone.
        person = Prima.Operation.annotations(operation)[:consent] == :interactive

        ~s(\t#{name}: {Arg: #{Jason.encode!(arg)}, Person: #{person}, ) <>
          ~s(Title: #{Jason.encode!(words.title)}, ) <>
          ~s(Sentence: #{Jason.encode!(sentence || "")}, ) <>
          ~s(Labels: map[string]string{#{labels}}},)
      end
      |> Enum.join("\n")

    key_permissions =
      Enum.map_join(permissions, "\n", fn {name, label} ->
        ~s(\t{#{Jason.encode!(name)}, #{Jason.encode!(label)}},)
      end)

    """
    // SPDX-License-Identifier: Apache-2.0
    // Copyright 2026 CYFR Works Inc.

    // Code generated by `mix ops.gen.cli`. DO NOT EDIT.

    // Package ops names the operations the server's catalog serves. A
    // built-in command names its operation through these constants; an
    // operation the catalog no longer serves fails the build here.
    package ops

    import "encoding/json"

    // Tools.
    const (
    #{tools}
    )

    // Actions, as tool then action.
    const (
    #{actions}
    )

    // Actions lists every action the catalog serves, per tool.
    var Actions = map[string][]string{
    #{table}
    }

    #{rosters}

    // KeyPermissions lists each permission an API key may hold, its name
    // then what it lets the key do, in reading order (Sanctum.ApiKey).
    var KeyPermissions = [][2]string{
    #{key_permissions}
    }

    // Glossary holds the plain sentence for each of CYFR's words the help
    // shows, by word (Prima.Glossary).
    var Glossary = map[string]string{
    #{sentences}
    }

    // Destroy is what an operation declares it destroys (Prima.Operation's
    // destroys): the argument whose value names it; Person, true when the
    // gate admits only a signed-in person to it (its consent: :interactive),
    // which an API key never is; the operation's words, what a person is
    // asked before they type that value: the title, a question's start that
    // holds {name} where the name stands inside it, and the sentence, empty
    // for none; and its words labels, the
    // fields of its answer said after it ran, by label.
    type Destroy struct {
      Arg      string
      Person   bool
      Title    string
      Sentence string
      Labels   map[string]string
    }

    // Destroys holds each operation that declares what it destroys, by
    // tool.action.
    var Destroys = map[string]Destroy{
    #{destroys}
    }

    // Name is the name of tool's action, tool.action (Prima.OperationName):
    // what the catalog's tables are keyed by.
    func Name(tool, action string) string {
      return tool + "." + action
    }

    // ArgsFor answers a new value of the argument type of tool's action, nil
    // for an action the catalog does not serve.
    func ArgsFor(tool, action string) any {
      switch Name(tool, action) {
    #{Enum.map_join(operations, "\n", &args_for/1)}
      }
      return nil
    }

    // AnswerFor answers a new value of the answer type of tool's action, nil
    // for an action the catalog does not serve.
    func AnswerFor(tool, action string) any {
      switch Name(tool, action) {
    #{Enum.map_join(operations, "\n", &answer_for/1)}
      }
      return nil
    }

    #{Enum.map_join(operations, "\n", &operation_struct/1)}
    #{Enum.map_join(operations, "\n", &answer_type/1)}
    """
  end

  @doc """
  The operation contract's vector, as the file holds it: for every
  operation the catalog declares, on either plane, a base call of its
  required arguments, then one example per argument, each the base call
  changed in that argument alone: a required one absent; `null`; each of
  `""`, `0`, `false`, `[]` and `{}` its type takes; and, for the argument
  the declaration names as its `resource`, another value. An example the
  base call or an earlier one already is, is left out.

  Each example's `outcome` is the cast's own verdict
  (`Prima.Operation.cast/2`): `passed` with exactly the arguments the
  owner receives, or `refused` with the refusal's class and sentence. The
  file holds no opinion of its own, and the differences a plane states are
  data beside the verdict: `logged`, the arguments as the call log
  records an admitted call when that differs, each bulk argument measured
  (`Prima.Arg.logged/2`) and every sensitive value redacted
  (`Prima.Sanitizer`);
  `in_chain`, the verdict on the in-chain plane when the example carries
  an argument the chain's host stamps (`stamped`,
  `Prima.Operation.host_stamped/0`), which the gate drops before the cast;
  `canonical` when the canonical form refuses a value (`Prima.JCS`): the
  class and sentence a turn refuses it with before the gate, the call
  named as the catalog names it; and `type_holds`,
  when the cast refuses only for a value constraint a generated argument
  type carries no check for (an `enum`, `min`, `max` or `pattern` at any
  depth), why the command line's type holds a value the cast refuses,
  naming the constraints the value breaks. Last, `second action`, the
  base call with the operation's own action among its arguments too,
  marked `named`: a door that takes the operation's name apart from its
  arguments refuses it before the gate (`Prima.OperationName.call/2`),
  and the verdict beside it is the cast's of the same arguments in MCP's
  form. A `describe` is no call and is not in the vector.

  Every operation carries `answers`: for each entry by name, its `full`
  and `least` examples (`Prima.Operation.example_answer/3`), as the wire
  carries them, and
  `whole`, the full one with every integer written with a zero fraction;
  and `answer_schemas`, each entry's value schema (`Prima.Arg.value_schema/1`)
  without its descriptions: the declaration's own account of which fields
  are required, which nullable and which enums, which a reader's test
  holds a generated reader to.
  """
  @spec vector([Prima.Operation.t()]) :: String.t()
  def vector(operations \\ all_operations()) do
    operations =
      operations
      |> Enum.sort_by(&{&1.tool, &1.action})
      |> Enum.map_join(",\n", &vector_operation/1)

    """
    {
    "comment": #{Jason.encode!("Generated by `mix ops.gen.cli` from the operation catalog. DO NOT EDIT.")},
    "stamped": #{json(Prima.Operation.host_stamped())},
    "operations": [
    #{operations}
    ]
    }
    """
  end

  defp vector_operation(%Prima.Operation{} = operation) do
    base =
      for %Prima.Arg{required: true} = arg <- operation.args,
          into: %{},
          do: {arg.name, placeholder(arg)}

    examples =
      operation.args
      |> Enum.flat_map(&changes(operation, &1, base))
      |> Enum.reduce([{"base", base}], fn {name, args}, examples ->
        if Enum.any?(examples, fn {_name, seen} -> seen === args end),
          do: examples,
          else: [{name, args} | examples]
      end)
      |> Enum.reverse()
      |> Enum.map(fn {name, args} -> example(operation, name, args) end)
      |> Kernel.++([second_action(operation, base)])
      |> Enum.map_join(",\n", &json/1)

    head =
      %{"tool" => operation.tool, "action" => operation.action, "planes" => operation.planes}
      |> Map.put("answers", answers(operation))
      |> Map.put("answer_schemas", answer_schemas(operation))
      |> json()

    String.trim_trailing(head, "}") <> ~s(,"examples":[\n) <> examples <> "\n]}"
  end

  defp answers(operation) do
    Map.new(Prima.Operation.entries(operation), fn %Prima.Arg{name: entry} = declared ->
      full = Prima.Operation.example_answer(operation, entry, :full)

      {entry,
       %{
         "full" => full,
         "least" => Prima.Operation.example_answer(operation, entry, :least),
         "whole" => whole(declared, full)
       }}
    end)
  end

  defp answer_schemas(operation) do
    Map.new(Prima.Operation.entries(operation), fn %Prima.Arg{name: entry} = declared ->
      {entry, declared |> Prima.Arg.value_schema() |> undescribed()}
    end)
  end

  # A value schema without its words: only a schema's own description goes,
  # never a property that is named description.
  defp undescribed(schema) when is_map(schema) do
    schema
    |> Map.delete("description")
    |> Map.new(fn
      {"properties", properties} ->
        {"properties", Map.new(properties, fn {name, value} -> {name, undescribed(value)} end)}

      {key, value} when key in ["items", "additionalProperties"] and is_map(value) ->
        {key, undescribed(value)}

      pair ->
        pair
    end)
  end

  # The full example with every integer written as a number with a zero
  # fraction (1.0), which every reader reads as that integer, as the
  # cast does: every integer a float holds exactly, those within 2^53.
  # Past that the integer is written as it is, since its float is another
  # number.
  @exact_float 9_007_199_254_740_992

  defp whole(%Prima.Arg{type: :integer}, value)
       when is_integer(value) and abs(value) <= @exact_float,
       do: value * 1.0

  defp whole(%Prima.Arg{type: {:record, fields}}, %{} = record) do
    Map.new(record, fn {key, value} ->
      {key, whole(Enum.find(fields, &(&1.name == to_string(key))), value)}
    end)
  end

  defp whole(%Prima.Arg{type: {:array, item}}, list) when is_list(list),
    do: Enum.map(list, &whole(item, &1))

  defp whole(%Prima.Arg{type: {:map, item}}, %{} = map),
    do: Map.new(map, fn {key, value} -> {key, whole(item, value)} end)

  defp whole(_declared, value), do: value

  defp changes(operation, %Prima.Arg{name: name} = arg, base) do
    absent = if arg.required, do: [{"#{name} absent", Map.delete(base, name)}], else: []

    values =
      for value <- [nil | zeros(arg.type)],
          do: {"#{name} #{Jason.encode!(value)}", Map.put(base, name, value)}

    # The resource is a string argument (`Prima.Operation.validate!/1`).
    changed =
      case operation.resource do
        {^name, _kind} ->
          [{"#{name} changed", Map.put(base, name, String.duplicate("y", max(arg.min || 1, 1)))}]

        _other ->
          []
      end

    absent ++ values ++ changed
  end

  defp zeros(:string), do: [""]
  defp zeros(type) when type in [:integer, :number], do: [0]
  defp zeros(:boolean), do: [false]
  defp zeros(:json), do: ["", 0, false, [], %{}]
  defp zeros({:array, _item}), do: [[]]
  defp zeros({kind, _fields}) when kind in [:record, :map], do: [%{}]

  # The base call with its own action among its arguments as well: named
  # twice, which a door that takes the name apart from the arguments
  # refuses before the gate (`Prima.OperationName.call/2`).
  defp second_action(operation, base) do
    operation
    |> example("second action", Map.put(base, "action", operation.action))
    |> Map.put("named", true)
  end

  defp example(operation, name, args) do
    outcome = outcome(operation, args)
    stamped = Map.take(args, Prima.Operation.host_stamped())
    logged = Prima.Sanitizer.sanitize(Prima.Arg.logged(operation.args, args))

    %{"name" => name, "args" => args, "outcome" => outcome}
    |> put_if(logged !== args, "logged", logged)
    |> put_if(:in_chain in operation.planes and stamped != %{}, "in_chain", fn ->
      outcome(operation, Map.drop(args, Map.keys(stamped)))
    end)
    |> put_if(match?({:error, _}, Prima.JCS.encode(args)), "canonical", fn ->
      turn_refusal(operation, args)
    end)
    |> put_if(
      Map.has_key?(outcome, "refused") and
        Map.has_key?(outcome(constrained(operation, []), args), "passed"),
      "type_holds",
      fn -> type_holds(operation, args) end
    )
  end

  # The value constraints a generated argument type does not check.
  @unchecked [:enum, :min, :max, :pattern]

  defp type_holds(operation, args) do
    broken =
      for constraint <- @unchecked,
          Map.has_key?(outcome(constrained(operation, [constraint]), args), "refused"),
          do: Atom.to_string(constraint)

    "the generated type carries no #{Enum.join(broken, " or ")} check; the cast refuses it"
  end

  # The declaration with only the value constraints in `kept`, at every depth.
  defp constrained(%Prima.Operation{} = operation, kept),
    do: %{operation | args: Enum.map(operation.args, &constrained(&1, kept))}

  defp constrained(%Prima.Arg{} = arg, kept) do
    arg = Enum.reduce(@unchecked -- kept, arg, &Map.put(&2, &1, nil))
    %{arg | type: constrained_type(arg.type, kept)}
  end

  defp constrained_type({:record, fields}, kept),
    do: {:record, Enum.map(fields, &constrained(&1, kept))}

  defp constrained_type({kind, item}, kept) when kind in [:array, :map],
    do: {kind, constrained(item, kept)}

  defp constrained_type(type, _kept), do: type

  # How a turn refuses a call whose arguments the canonical form refuses,
  # before the gate (`Prima.JCS.call_refusal/2`), the call named as the
  # catalog names it.
  defp turn_refusal(operation, args) do
    {:error, refusal} = Prima.JCS.encode(args)
    {class, message} = Prima.JCS.call_refusal(name(operation), refusal)
    %{"class" => Atom.to_string(class), "message" => message}
  end

  defp outcome(operation, args) do
    definition = %{name: operation.tool, operations: [operation]}

    case Prima.Operation.cast(definition, Map.put(args, "action", operation.action)) do
      {:ok, cast} ->
        %{"passed" => Map.delete(cast, "action")}

      {:error, reason} ->
        refusal = Prima.Refusal.classify(reason)
        %{"refused" => %{"class" => Atom.to_string(refusal.class), "message" => refusal.message}}
    end
  end

  defp name(%Prima.Operation{tool: tool, action: action}),
    do: Prima.OperationName.name(tool, action)

  defp put_if(map, false, _key, _value), do: map
  defp put_if(map, true, key, value) when is_function(value, 0), do: Map.put(map, key, value.())
  defp put_if(map, true, key, value), do: Map.put(map, key, value)

  # A type-valid value for a required argument, as a caller who gives
  # only what is required gives it.
  defp placeholder(%Prima.Arg{enum: [first | _]}), do: first

  defp placeholder(%Prima.Arg{type: :string} = arg),
    do: String.duplicate("x", max(arg.min || 1, 1))

  defp placeholder(%Prima.Arg{type: type} = arg) when type in [:integer, :number],
    do: arg.min || 1

  defp placeholder(%Prima.Arg{type: :boolean}), do: false
  defp placeholder(%Prima.Arg{type: :json}), do: %{}

  defp placeholder(%Prima.Arg{type: {:array, item}} = arg),
    do: List.duplicate(placeholder(item), arg.min || 0)

  defp placeholder(%Prima.Arg{type: {:record, fields}}) do
    for %Prima.Arg{required: true} = field <- fields,
        into: %{},
        do: {field.name, placeholder(field)}
  end

  defp placeholder(%Prima.Arg{type: {:map, _value}}), do: %{}

  # Compact JSON with every object's keys in order, so the file is the
  # same text for the same catalog.
  defp json(term), do: Jason.encode!(ordered(term))

  defp ordered(map) when is_map(map) and not is_struct(map),
    do:
      map
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {to_string(k), ordered(v)} end)
      |> Jason.OrderedObject.new()

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)

  defp ordered(atom) when is_atom(atom) and atom not in [nil, true, false],
    do: Atom.to_string(atom)

  defp ordered(value), do: value

  defp args_for(operation) do
    name = ident(operation.tool) <> ident(operation.action) <> "Args"
    ~s(\tcase "#{name(operation)}":\n\t\treturn &#{name}{})
  end

  defp operation_struct(operation) do
    name = ident(operation.tool) <> ident(operation.action) <> "Args"
    {definition, nested} = record_struct(name, operation.args)

    """
    // #{name} carries arguments for #{name(operation)}.
    #{definition}
    // MarshalJSON supplies the operation's fixed action discriminator.
    func (args #{name}) MarshalJSON() ([]byte, error) {
      type fields #{name}
      return json.Marshal(struct {
        Action string `json:"action"`
        fields
      }{Action: #{ident(operation.tool)}#{ident(operation.action)}, fields: fields(args)})
    }

    // UnmarshalJSON refuses unknown fields and preserves required presence.
    func (args *#{name}) UnmarshalJSON(data []byte) error {
      type fields #{name}
      var value fields
      if err := decodeRecord(data, &value); err != nil { return err }
      *args = #{name}(value)
      return nil
    }
    #{nested}
    """
  end

  defp answer_for(operation) do
    name = ident(operation.tool) <> ident(operation.action) <> "Answer"
    ~s(\tcase "#{name(operation)}":\n\t\treturn &#{name}{})
  end

  defp answer_type(%Prima.Operation{} = operation) do
    answers = Prima.Operation.entries(operation)
    name = ident(operation.tool) <> ident(operation.action) <> "Answer"
    what = name(operation)

    if Enum.all?(answers, &match?(%Prima.Arg{type: {:record, _}, nullable: false}, &1)) do
      fields = merged_fields(answers)
      {definition, nested} = answer_record(name, fields)
      "// #{name} is what #{what} answers.\n" <> definition <> nested
    else
      "// #{name} is what #{what} answers, a JSON value kept whole.\n" <>
        "type #{name} = json.RawMessage\n"
    end
  end

  # One struct for every record entry: each field once, in the order the
  # entries first name it, required only when every entry requires it.
  # A field of one name has one type across entries
  # (`Prima.Operation.validate!/1`).
  defp merged_fields(answers) do
    records = Enum.map(answers, fn %Prima.Arg{type: {:record, fields}} -> fields end)

    records
    |> List.flatten()
    |> Enum.uniq_by(& &1.name)
    |> Enum.map(fn field ->
      required =
        Enum.all?(records, fn fields ->
          Enum.any?(fields, &(&1.name == field.name and &1.required))
        end)

      %{field | required: required}
    end)
  end

  defp answer_record(name, fields) do
    fields =
      Enum.map(fields, fn arg ->
        {type, nested} = answer_go_type(arg, name <> ident(arg.name))

        type = if arg.nullable and arg.type != :json, do: "*" <> type, else: type

        type = if arg.required, do: type, else: "Field[#{type}]"
        tag = arg.name <> if(arg.required, do: "", else: ",omitzero")

        {"#{comment(arg.description)}  #{ident(arg.name)} #{type} `json:#{Jason.encode!(tag)}`",
         nested}
      end)

    definition = """
    type #{name} struct {
    #{Enum.map_join(fields, "\n", &elem(&1, 0))}
    }

    // UnmarshalJSON reads a required field's presence and ignores a field it does not name.
    func (answer *#{name}) UnmarshalJSON(data []byte) error {
      type fields #{name}
      var value fields
      if err := decodeAnswer(data, &value); err != nil { return err }
      *answer = #{name}(value)
      return nil
    }
    """

    {definition, Enum.map_join(fields, "\n", &elem(&1, 1))}
  end

  # The Go type an answer's value reads into, and the types it names.
  defp answer_go_type(%Prima.Arg{type: :string, enum: [_ | _] = values}, name) do
    allowed = Enum.map_join(values, ", ", &Jason.encode!/1)

    {name,
     """
     // #{name} is one of #{allowed}.
     type #{name} string

     // UnmarshalJSON reads only the values the declaration lists.
     func (value *#{name}) UnmarshalJSON(data []byte) error {
       return decodeEnum(data, (*string)(value), #{allowed})
     }
     """}
  end

  defp answer_go_type(%Prima.Arg{type: :json}, _name), do: {"json.RawMessage", ""}
  defp answer_go_type(%Prima.Arg{type: :integer}, _name), do: {"Int", ""}

  defp answer_go_type(%Prima.Arg{type: {:record, fields}}, name) do
    {definition, nested} = answer_record(name, fields)
    {name, definition <> nested}
  end

  defp answer_go_type(%Prima.Arg{type: {kind, item}}, name) when kind in [:array, :map] do
    {type, nested} = answer_go_type(item, name <> "Item")
    type = if item.nullable and item.type != :json, do: "*" <> type, else: type
    prefix = if kind == :array, do: "[]", else: "map[string]"
    {prefix <> type, nested}
  end

  defp answer_go_type(%Prima.Arg{type: type}, name), do: go_type(type, name)

  defp record_struct(name, args) do
    fields =
      Enum.map(args, fn arg ->
        {type, nested} = go_type(arg.type, name <> ident(arg.name))
        type = if arg.nullable, do: "*" <> type, else: type
        type = if arg.required, do: type, else: "Field[#{type}]"
        tag = arg.name <> if(arg.required, do: "", else: ",omitzero")
        comment = comment(arg.description)
        {"#{comment}  #{ident(arg.name)} #{type} `json:#{Jason.encode!(tag)}`", nested}
      end)

    definition = "type #{name} struct {\n#{Enum.map_join(fields, "\n", &elem(&1, 0))}\n}\n"
    {definition, Enum.map_join(fields, "\n", &elem(&1, 1))}
  end

  defp comment(nil), do: ""

  defp comment(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.map_join("", &("  // " <> &1 <> "\n"))
  end

  defp go_type(:string, _name), do: {"string", ""}
  defp go_type(:integer, _name), do: {"int", ""}
  defp go_type(:number, _name), do: {"float64", ""}
  defp go_type(:boolean, _name), do: {"bool", ""}
  defp go_type(:json, _name), do: {"any", ""}

  defp go_type({:record, args}, name) do
    {definition, nested} = record_struct(name, args)

    decoder = """
    // UnmarshalJSON refuses unknown fields and preserves required presence.
    func (args *#{name}) UnmarshalJSON(data []byte) error {
      type fields #{name}
      var value fields
      if err := decodeRecord(data, &value); err != nil { return err }
      *args = #{name}(value)
      return nil
    }
    """

    {name, definition <> decoder <> nested}
  end

  defp go_type({kind, item}, name) when kind in [:array, :map] do
    {type, nested} = go_type(item.type, name <> "Item")
    type = if item.nullable, do: "*" <> type, else: type
    prefix = if kind == :array, do: "[]", else: "map[string]"
    {prefix <> type, nested}
  end

  # `call_log` → `CallLog`, `skill_create` → `SkillCreate`.
  defp ident(name) do
    name
    |> String.split(~r/[^A-Za-z0-9]+/)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map_join(&String.capitalize/1)
  end

  defp root do
    Path.expand("../../../../..", __DIR__)
  end
end
