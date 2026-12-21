# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.OperationTest do
  use ExUnit.Case, async: true
  alias Prima.{Arg, Operation}

  # What a success of an action declared here answers: no handler runs, so
  # any JSON value, and no output schema.
  @answers [Arg.new("answer", :json)]

  defp tool do
    Operation.tool(
      [
        Operation.new(
          "sample",
          "create",
          "Create a sample",
          [Arg.new("name", :string, required: true)],
          kind: :write,
          planes: [:external],
          permission: :execute,
          answers: @answers
        ),
        Operation.new("sample", "list", "List samples", [Arg.new("limit", :integer, min: 0)],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe,
          answers: @answers
        )
      ],
      description: "Manage samples",
      title: "Samples"
    )
  end

  test "each action has its own required fields and closed argument set" do
    definition = tool()
    assert {:ok, %{"action" => "list"}} = Operation.cast(definition, %{"action" => "list"})

    assert {:ok, %{"action" => "list", "limit" => 0}} =
             Operation.cast(definition, %{"action" => "list", "limit" => 0})

    assert {:error, {:invalid_argument, _}} = Operation.cast(definition, %{"action" => "create"})

    assert {:error, {:invalid_argument, _}} =
             Operation.cast(definition, %{"action" => "list", "name" => "extra"})

    assert {:error, :action_missing} = Operation.cast(definition, %{})
    assert {:error, {:invalid_argument, _}} = Operation.cast(definition, %{"action" => nil})

    assert {:error, {:unknown_action, "sample.unknown"}} =
             Operation.cast(definition, %{"action" => "unknown"})

    # An action sent that no operation holds is labelled as sent.
    assert {:error, {:unknown_action, "sample.Not-One"}} =
             Operation.cast(definition, %{"action" => "Not-One"})
  end

  test "a tool or an action outside an operation name's parts fails its declaration" do
    for {tool, action} <- [
          {"sam-ple", "list"},
          {"sample", "li.st"},
          {"srv:sample", "list"},
          {"sample", "List"},
          {"sample", "list_"},
          {"sam__ple", "list"},
          {"sample", String.duplicate("a", 64)}
        ] do
      assert_raise ArgumentError, ~r/a name's part/, fn ->
        Operation.new(tool, action, "d", [], kind: :read, planes: [:external], answers: @answers)
      end
    end
  end

  test "discovery and authorization annotations derive from the same operations" do
    definition = tool()
    assert definition.name == "sample"
    assert definition.title == "Samples"
    schema = definition.input_schema
    assert schema["properties"]["action"]["enum"] == ["create", "list"]

    # One flat object: a model API refuses oneOf/anyOf/allOf at the top
    # level of a tool schema. `name` is required by `create` alone, so the
    # shared schema requires only the discriminator and says who uses it.
    refute Map.has_key?(schema, "oneOf")
    assert schema["additionalProperties"] == false
    assert Map.has_key?(schema["properties"], "name")
    assert Map.has_key?(schema["properties"], "limit")
    assert schema["required"] == ["action"]
    assert schema["properties"]["name"]["description"] =~ "Actions: create."
    assert schema["properties"]["limit"]["minimum"] == 0
    assert definition.annotations.actions["create"].permission == :execute
    assert definition.annotations.actions["list"].recovery == :replay_safe
    assert definition.annotations.readOnlyHint == false

    restricted = Operation.restrict(definition, ["list"]).input_schema
    assert restricted["properties"]["action"]["enum"] == ["list"]
    refute Map.has_key?(restricted["properties"], "name")
    assert Map.has_key?(restricted["properties"], "limit")
  end

  test "a shared argument merges to its loosest declaration and refuses a shape conflict" do
    approve =
      Operation.new(
        "card",
        "approve",
        "Approve",
        [
          Arg.new("scope", :string,
            enum: ["once", "thread"],
            required: true,
            min: 1,
            max: 8,
            pattern: "^[a-z]+$",
            description: "How far the decision reaches"
          )
        ],
        kind: :write,
        planes: [:external],
        answers: @answers
      )

    decline =
      Operation.new(
        "card",
        "decline",
        "Decline",
        [Arg.new("scope", :string, enum: ["never"], nullable: true, min: 2, max: 9)],
        kind: :write,
        planes: [:external],
        answers: @answers
      )

    schema = Operation.schema([approve, decline])
    scope = schema["properties"]["scope"]
    assert scope["type"] == ["string", "null"]
    assert scope["enum"] == ["once", "thread", "never", nil]
    assert {scope["minLength"], scope["maxLength"]} == {1, 9}
    refute Map.has_key?(scope, "pattern")
    assert scope["description"] == "How far the decision reaches"
    assert schema["required"] == ["action"]

    conflict =
      Operation.new("card", "count", "Count", [Arg.new("scope", :integer)],
        kind: :read,
        planes: [:external],
        answers: @answers
      )

    assert_raise ArgumentError, ~r/different types/, fn ->
      Operation.schema([approve, conflict])
    end
  end

  test "duplicates, an action argument and undeclared policy fields refuse at declaration time" do
    op =
      Operation.new("sample", "list", "List", [],
        kind: :read,
        planes: [:external],
        answers: @answers
      )

    assert_raise ArgumentError, fn -> Operation.tool([op, op]) end

    assert_raise ArgumentError, fn ->
      Operation.new("sample", "bad", "Bad", [Arg.new("action", :string)],
        kind: :read,
        planes: [:external],
        answers: @answers
      )
    end

    assert_raise ArgumentError, fn ->
      Operation.new("sample", "bad", "Bad", [],
        kind: :read,
        planes: [:unknown],
        answers: @answers
      )
    end

    assert_raise ArgumentError, fn ->
      Operation.new("sample", "bad", "Bad", [],
        kind: :write,
        planes: [:external],
        recovery: :replay_safe,
        answers: @answers
      )
    end
  end

  # Nothing intercepts a catalog call on the host's behalf: an action
  # declares no host, and its annotations carry none.
  test "an operation declares no host interception" do
    assert_raise ArgumentError, "unknown operation annotations", fn ->
      Operation.new("execution", "run", "Run", [],
        kind: :execute,
        planes: [:external],
        host: :intercepted,
        answers: @answers
      )
    end

    op =
      Operation.new("execution", "run", "Run", [],
        kind: :execute,
        planes: [:external],
        answers: @answers
      )

    refute Map.has_key?(op, :host)
    refute Map.has_key?(Operation.tool([op]).annotations.actions["run"], :host)
  end

  test "words are a title, a sentence or none, and labels by detail name, absent from the views" do
    words = %{
      title: "Make the API key",
      sentence: "It runs what its scope allows.",
      labels: [{"tools", "Reagents it may run"}, {"scope", "What it may do"}]
    }

    op =
      Operation.new("key", "create", "Create key", [],
        kind: :write,
        planes: [:external],
        answers: @answers
      )

    worded =
      Operation.new("key", "create", "Create key", [],
        kind: :write,
        planes: [:external],
        words: words,
        answers: @answers
      )

    assert op.words == nil
    assert worded.words == words

    assert %{} = Operation.tool([%{op | words: %{words | sentence: nil}}])

    by_kind = %{words | sentence: {"kind", %{"device" => "It stays out."}}}
    assert %{} = Operation.tool([%{op | words: by_kind}])
    assert Operation.sentence(by_kind, %{"kind" => "device"}) == "It stays out."
    assert Operation.sentence(by_kind, %{"kind" => "another"}) == nil
    assert Operation.sentence(by_kind, %{}) == nil
    assert Operation.sentence(words, %{}) == words.sentence

    assert Operation.title(words, "ci") == "Make the API key ci"
    inside = %{words | title: "Empty {name}'s folder"}
    assert Operation.title(inside, "{name}") == "Empty {name}'s folder"
    assert Operation.title(inside, "codex") == "Empty codex's folder"
    assert Operation.title(inside, nil) == "Empty folder"

    assert Operation.title(%{words | title: "Remove {name} from this chat"}, nil) ==
             "Remove from this chat"

    assert Operation.tool([worded]).annotations == Operation.tool([op]).annotations
    assert Operation.tool([worded]).input_schema == Operation.tool([op]).input_schema

    for bad <- [
          %{title: "Make the API key"},
          %{words | title: ""},
          %{words | sentence: ""},
          %{words | sentence: {"kind", %{}}},
          %{words | sentence: {"kind", %{"device" => ""}}},
          %{words | labels: [{"scope", ""}]},
          %{words | labels: %{"scope" => "What it may do"}},
          %{words | labels: [{"scope", "What it may do"}, {"scope", "Its scope"}]},
          Map.put(words, :question, "Make it?"),
          "Make the API key"
        ] do
      assert_raise ArgumentError, ~r/words are/, fn -> Operation.tool([%{op | words: bad}]) end
    end
  end

  test "a detail reads by its label, in the words' order, and by its own name where they give none" do
    words = %{
      title: "Make the API key",
      sentence: "It runs what its scope allows.",
      labels: [{"tools", "Reagents it may run"}, {"scope", "What it may do"}]
    }

    assert Operation.label(words, "scope") == "What it may do"
    assert Operation.label(words, "expiry") == "expiry"
    assert Operation.label(nil, "scope") == "scope"

    assert Operation.labelled(words, ["until", "scope", "expiry", "tools"]) == [
             {"tools", "Reagents it may run"},
             {"scope", "What it may do"},
             {"expiry", "expiry"},
             {"until", "until"}
           ]

    assert Operation.labelled(words, ["scope"]) == [{"scope", "What it may do"}]
    assert Operation.labelled(Map.delete(words, :labels), ["scope"]) == [{"scope", "scope"}]
    assert Operation.labelled(nil, ["b", "a"]) == [{"a", "a"}, {"b", "b"}]
  end

  test "describe is {module, function}, declared with words, and absent from the views" do
    words = %{title: "Accept the files", sentence: "A copy lands in the folder."}
    args = [Prima.Arg.new("offer_id", :string, required: true)]

    op =
      Operation.new("file", "accept", "Accept", args,
        kind: :write,
        planes: [:external],
        answers: @answers
      )

    described =
      Operation.new("file", "accept", "Accept", args,
        kind: :write,
        planes: [:external],
        words: words,
        describe: {__MODULE__, :described},
        answers: @answers
      )

    assert described.describe == {__MODULE__, :described}
    assert Operation.tool([described]).annotations == Operation.tool([op]).annotations
    assert Operation.tool([described]).input_schema == Operation.tool([op]).input_schema

    assert_raise ArgumentError, ~r/declares its words/, fn ->
      Operation.tool([%{described | words: nil}])
    end

    for bad <- [__MODULE__, {__MODULE__, "described"}, {"Mod", :described}] do
      assert_raise ArgumentError, ~r/describe must be/, fn ->
        Operation.tool([%{described | describe: bad}])
      end
    end
  end

  test "destroys names a required string argument, declared with words, absent from the views" do
    words = %{title: "Delete the entry", sentence: "The entry and its value are gone."}

    args = [
      Prima.Arg.new("name", :string, required: true),
      Prima.Arg.new("note", :string),
      Prima.Arg.new("count", :integer, required: true)
    ]

    op =
      Operation.new("vault", "delete", "Delete", args,
        kind: :destructive,
        planes: [:external],
        answers: @answers
      )

    destroying = %{op | words: words, destroys: "name"}

    assert Operation.validate!(destroying) == :ok
    assert Operation.tool([destroying]).annotations == Operation.tool([op]).annotations

    assert_raise ArgumentError, ~r/declares its words/, fn ->
      Operation.tool([%{destroying | words: nil}])
    end

    for {bad, why} <- [
          {"note", ~r/must be a required string/},
          {"count", ~r/must be a required string/},
          {"absent", ~r/lacks: absent/},
          {:name, ~r/names one of the action's arguments/}
        ] do
      assert_raise ArgumentError, why, fn -> Operation.tool([%{destroying | destroys: bad}]) end
    end
  end

  test "materialization validates modified declarations before publishing their views" do
    op =
      Operation.new("sample", "list", "List", [],
        kind: :read,
        planes: [:external],
        answers: @answers
      )

    assert_raise ArgumentError, fn -> Operation.tool([%{op | kind: :unknown}]) end

    assert_raise ArgumentError, fn ->
      Operation.tool([%{op | scope: :platform, planes: [:in_chain]}])
    end

    assert_raise ArgumentError, fn -> Operation.tool([%{op | description: ""}]) end
  end

  defp resource_read(opts \\ []) do
    Operation.new(
      "sample",
      "read_resource",
      "Read a sample:// resource",
      Keyword.get(opts, :args, [Arg.new("uri", :string, required: true)]),
      Keyword.merge(
        [
          kind: :read,
          planes: [:external],
          permission: :storage_read,
          recovery: :replay_safe,
          resource_schemes: ["sample"],
          answers: @answers
        ],
        Keyword.delete(opts, :args)
      )
    )
  end

  describe "resource_schemes" do
    test "default to none, and stay out of the annotation and discovery views" do
      plain =
        Operation.new("sample", "list", "List", [],
          kind: :read,
          planes: [:external],
          answers: @answers
        )

      assert plain.resource_schemes == []

      op = resource_read()
      assert op.resource_schemes == ["sample"]

      definition = Operation.tool([op])
      refute Map.has_key?(definition.annotations.actions["read_resource"], :resource_schemes)
      refute Map.has_key?(Operation.annotations(op), :resource_schemes)
      refute inspect(definition.input_schema) =~ "resource_schemes"
      assert definition.input_schema["required"] == ["action", "uri"]
    end

    test "a scheme is a unique lowercase URI scheme" do
      assert resource_read(resource_schemes: ["sample", "sample+v2", "a.b-c"]).resource_schemes ==
               ["sample", "sample+v2", "a.b-c"]

      for bad <- [["Sample"], ["sample", "sample"], ["1sample"], [""], ["sam ple"], [:sample]] do
        assert_raise ArgumentError, fn -> resource_read(resource_schemes: bad) end
      end

      op = resource_read()
      assert_raise ArgumentError, fn -> Operation.validate!(%{op | resource_schemes: nil}) end
    end

    test "only the browser tool's in-chain actions follow the person's setting, and none unless it says so" do
      refute Operation.new("probe", "peek", "Peek", [],
               kind: :read,
               planes: [:external],
               answers: @answers
             ).follows_setting

      assert %Operation{follows_setting: true} =
               Operation.new("browser", "open", "Open", [],
                 kind: :external,
                 planes: [:in_chain],
                 follows_setting: true,
                 answers: @answers
               )

      for {tool, planes} <- [
            {"http", [:in_chain]},
            {"browser", [:external]},
            {"browser", [:external, :in_chain]}
          ] do
        assert_raise ArgumentError,
                     "only the browser tool's in-chain actions follow the setting",
                     fn ->
                       Operation.new(tool, "open", "Open", [],
                         kind: :external,
                         planes: planes,
                         follows_setting: true,
                         answers: @answers
                       )
                     end
      end

      assert_raise ArgumentError, "invalid operation annotation", fn ->
        Operation.new("browser", "open", "Open", [],
          kind: :external,
          planes: [:in_chain],
          follows_setting: nil,
          answers: @answers
        )
      end
    end

    test "only a read may go unrecorded, and every action is recorded unless it says otherwise" do
      read =
        Operation.new("probe", "peek", "Peek", [],
          kind: :read,
          planes: [:external],
          answers: @answers
        )

      assert read.recorded

      assert %Operation{recorded: false} =
               Operation.new("probe", "peek", "Peek", [],
                 kind: :read,
                 recorded: false,
                 planes: [:external],
                 answers: @answers
               )

      for kind <- [:write, :execute, :destructive, :external] do
        assert_raise ArgumentError, "only a read may go unrecorded", fn ->
          Operation.new("probe", "act", "Act", [],
            kind: kind,
            recorded: false,
            planes: [:external],
            answers: @answers
          )
        end
      end

      assert_raise ArgumentError, "invalid operation annotation", fn ->
        Operation.new("probe", "peek", "Peek", [],
          kind: :read,
          recorded: nil,
          planes: [:external],
          answers: @answers
        )
      end
    end

    test "only a replay-safe read may wait, and no action waits unless it says so" do
      read =
        Operation.new("probe", "peek", "Peek", [],
          kind: :read,
          planes: [:in_chain],
          answers: @answers
        )

      refute read.waits

      assert %Operation{waits: true} =
               Operation.new("probe", "hold", "Hold", [],
                 kind: :read,
                 planes: [:in_chain],
                 recovery: :replay_safe,
                 waits: true,
                 answers: @answers
               )

      for opts <- [[kind: :read], [kind: :write], [kind: :execute]] do
        assert_raise ArgumentError, "only a replay-safe read may wait", fn ->
          Operation.new(
            "probe",
            "act",
            "Act",
            [],
            opts ++ [planes: [:in_chain], waits: true, answers: @answers]
          )
        end
      end

      assert_raise ArgumentError, "invalid operation annotation", fn ->
        Operation.new("probe", "hold", "Hold", [],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe,
          waits: nil,
          answers: @answers
        )
      end

      # Metadata for the gate and the loop: no annotation or discovery
      # view carries it.
      tool =
        Operation.tool([
          Operation.new("probe", "hold", "Hold", [],
            kind: :read,
            planes: [:in_chain],
            recovery: :replay_safe,
            waits: true,
            answers: @answers
          )
        ])

      refute Map.has_key?(tool.annotations.actions["hold"], :waits)
      refute inspect(tool.input_schema) =~ "waits"
    end

    test "a resource read is an external, consent-free, replay-safe read of one required uri" do
      for opts <- [
            [kind: :write, recovery: nil],
            [planes: [:external, :in_chain]],
            [consent: :interactive],
            [recovery: nil],
            [args: []],
            [args: [Arg.new("uri", :string)]],
            [args: [Arg.new("uri", :string, required: true, nullable: true)]],
            [args: [Arg.new("uri", :integer, required: true)]],
            [args: [Arg.new("path", :string, required: true)]],
            [args: [Arg.new("uri", :string, required: true), Arg.new("extra", :string)]]
          ] do
        assert_raise ArgumentError, fn -> resource_read(opts) end
      end
    end

    test "an unknown option still refuses" do
      assert_raise ArgumentError, ~r/unknown operation annotations/, fn ->
        Operation.new("sample", "list", "List", [],
          kind: :read,
          planes: [:external],
          resource_scheme: ["sample"],
          answers: @answers
        )
      end
    end
  end

  defp write_file(opts) do
    Operation.new(
      "file",
      "write",
      "Write a file",
      Keyword.get(opts, :args, [
        Arg.new("path", :string, required: true),
        Arg.new("content", :string, required: true),
        Arg.new("overwrite", :boolean)
      ]),
      Keyword.merge(
        [kind: :write, planes: [:external, :in_chain], answers: @answers],
        Keyword.delete(opts, :args)
      )
    )
  end

  describe "resource" do
    test "defaults to none: an action that declares none names no resource" do
      assert write_file([]).resource == nil
      assert Operation.resource_kinds() == [:storage_path, :egress_domain, :program_row]
    end

    test "names one of the action's string arguments and its kind" do
      assert write_file(resource: {"path", :storage_path}).resource == {"path", :storage_path}

      fetch =
        Operation.new("http", "get", "Fetch a URL", [Arg.new("domain", :string)],
          kind: :external,
          planes: [:external],
          resource: {"domain", :egress_domain},
          answers: @answers
        )

      assert fetch.resource == {"domain", :egress_domain}
    end

    test "an account a call names is no resource kind" do
      assert_raise ArgumentError, ~r/a resource is/, fn ->
        Operation.new("execution", "run", "Run a reagent", [Arg.new("connection", :string)],
          kind: :execute,
          planes: [:external, :in_chain],
          resource: {"connection", :vault_entry},
          answers: @answers
        )
      end
    end

    test "naming an argument the action lacks is refused at declaration" do
      assert_raise ArgumentError, ~r/lacks: target/, fn ->
        write_file(resource: {"target", :storage_path})
      end

      assert_raise ArgumentError, ~r/lacks: path/, fn ->
        write_file(args: [], resource: {"path", :storage_path})
      end
    end

    test "a non-string argument, an unknown kind or another shape is refused at declaration" do
      assert_raise ArgumentError, ~r/must be a string/, fn ->
        write_file(resource: {"overwrite", :storage_path})
      end

      for bad <- [
            {"path", :vault_entries},
            {:path, :storage_path},
            "path",
            {"path"},
            [{"path", :storage_path}]
          ] do
        assert_raise ArgumentError, fn -> write_file(resource: bad) end
      end

      op = write_file(resource: {"path", :storage_path})

      assert_raise ArgumentError, fn ->
        Operation.validate!(%{op | resource: {"missing", :storage_path}})
      end

      assert_raise ArgumentError, fn -> Operation.tool([%{op | resource: {"path", :unknown}}]) end
    end

    test "stays out of the annotation and discovery views" do
      op = write_file(resource: {"path", :storage_path})
      definition = Operation.tool([op])
      refute Map.has_key?(Operation.annotations(op), :resource)
      refute Map.has_key?(definition.annotations.actions["write"], :resource)
      refute inspect(definition.input_schema) =~ "storage_path"
      assert definition.input_schema == Operation.tool([write_file([])]).input_schema
    end
  end

  describe "read_threads" do
    defp read_with(threads),
      do:
        Operation.new("sample", "list", "List samples", [],
          kind: :read,
          planes: [:in_chain],
          threads: threads,
          answers: @answers
        )

    def threads_answer(_actor, %{threads: ids}), do: ids
    def threads_answer(_actor, _answer), do: :unreadable

    defp actor do
      instance = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      %Prima.Actor{instance: instance, athanor_id: "ath_1"}
    end

    test "a success is what the declaration reads from the answer; nothing declared carries none" do
      actor = actor()
      reader = read_with({__MODULE__, :threads_answer})

      assert Operation.read_threads(reader, actor, {:ok, %{threads: ["thr_b", "thr_a", "thr_b"]}}) ==
               ["thr_a", "thr_b"]

      assert Operation.read_threads(reader, actor, {:ok, %{threads: []}}) == []
      assert Operation.read_threads(reader, actor, {:ok, %{threads: ["thr_a", ""]}}) == []
      assert Operation.read_threads(reader, actor, {:ok, %{threads: ["thr_a", :thr_b]}}) == []
      assert Operation.read_threads(reader, actor, {:ok, :malformed}) == []
      assert Operation.read_threads(read_with(nil), actor, {:ok, %{threads: ["thr_a"]}}) == []
      assert Operation.read_threads(nil, actor, {:ok, %{threads: ["thr_a"]}}) == []
    end

    test "a refusal or any other failure carries none, whatever the action declares" do
      actor = actor()

      admission = %Prima.Refusal{
        class: :forbidden,
        reason: :denied,
        message: "no",
        stage: :admission
      }

      reader = read_with({__MODULE__, :threads_answer})

      for op <- [nil, read_with(nil), reader],
          result <- [
            {:error, admission},
            {:error, %{admission | stage: :execution}},
            {:error, :not_found},
            {:error, "body"},
            :no_result
          ],
          do: assert(Operation.read_threads(op, actor, result) == [])
    end

    test "a declaration other than {module, function} is refused at declaration" do
      for threads <- [[], ["thr_a"], {:answer, {__MODULE__, :threads_answer}}, {__MODULE__, "f"}],
          do: assert_raise(ArgumentError, fn -> read_with(threads) end)
    end
  end

  test "a restriction rebuilds the views of the actions kept, and keeps a whole tool as it is" do
    definition = tool()
    [list] = Enum.filter(definition.operations, &(&1.action == "list"))

    restricted = Operation.restrict(definition, ["list", "unknown"])
    assert restricted.operations == [list]
    assert restricted.annotations.readOnlyHint
    assert Map.keys(restricted.annotations.actions) == ["list"]
    assert restricted.description == definition.description

    assert Operation.restrict(definition, ["create", "list"]) == definition
    assert Operation.restrict(definition, ["unknown"]) == nil
    assert Operation.valid_planes() == [:external, :in_chain]
  end

  describe "answers" do
    # Every operation declares what it answers: a provider whose tools
    # build one without it raises, and the catalog refuses the boot.
    test "an operation without answers, or with none, is not built" do
      assert_raise ArgumentError, ~r/answers/, fn ->
        Operation.new("t", "a", "d", [], kind: :read, planes: [:external])
      end

      assert_raise ArgumentError, ~r/answers are a non-empty list/, fn ->
        Operation.new("t", "a", "d", [], kind: :read, planes: [:external], answers: [])
      end
    end

    # The key itself is required, before any value is judged: a literal
    # without it does not compile, and a build without it names it ahead
    # of an identity it would also refuse.
    test "a declaration without the answers key is refused for the key" do
      assert_raise ArgumentError, ~r/answers/, fn ->
        Code.compile_string(
          ~S|%Prima.Operation{tool: "t", action: "a", description: "d", args: [], kind: :read, planes: [:external]}|
        )
      end

      assert_raise ArgumentError, ~r/answers/, fn ->
        Operation.new("t", "a", "", [], kind: :read, planes: [:external])
      end
    end

    defp record(name, fields), do: Arg.new(name, {:record, fields})
    defp text(name, opts \\ []), do: Arg.new(name, :string, [required: true] ++ opts)

    defp answering(action, answers, opts \\ []) do
      Operation.new(
        "answering",
        action,
        "Answer #{action}",
        [],
        Keyword.merge([kind: :read, planes: [:external, :in_chain], answers: answers], opts)
      )
    end

    test "an action declares named entries of any type; a wait gets the woken string from here" do
      op = answering("one", [record("one", [text("id")])])
      assert [%Arg{name: "one"}] = op.answers

      waits =
        answering("wait", [record("done", [text("id")])], recovery: :replay_safe, waits: true)

      assert [%Arg{name: "done"}] = waits.answers

      assert [%Arg{name: "done"}, %Arg{name: "woken", type: :string} = woken] =
               Operation.entries(waits)

      assert Arg.check(woken, Operation.woken_answer()) == nil
      assert answering("json", [Arg.new("own", :json)]).answers |> hd() |> Map.get(:type) == :json

      for bad <- [[], [record("x", [])] ++ [record("x", [])], [:not_an_arg]] do
        assert_raise ArgumentError, fn -> answering("bad", bad) end
      end

      assert_raise ArgumentError, ~r/woken/, fn -> answering("bad", [text("woken")]) end

      assert_raise ArgumentError, ~r/different types/, fn ->
        answering("bad", [record("a", [text("id")]), record("b", [Arg.new("id", :integer)])])
      end
    end

    test "a tool's output schema is the answers of the actions a view keeps, only when all are objects" do
      read = answering("read", [record("item", [text("id")])])
      list = answering("list", [record("page", [text("next")])])
      write = answering("write", [record("receipt", [text("gone")])], kind: :write)

      whole = Operation.tool([read, list, write])

      assert %{"type" => "object", "anyOf" => schemas} = whole.output_schema
      assert Enum.map(schemas, &Map.keys(&1["properties"])) == [["id"], ["next"], ["gone"]]

      reads = Operation.restrict(whole, ["read", "list"])

      assert Enum.map(reads.output_schema["anyOf"], &Map.keys(&1["properties"])) == [
               ["id"],
               ["next"]
             ]

      assert Operation.restrict(whole, ["read"]).output_schema ==
               Arg.value_schema(hd(read.answers))

      waits =
        answering("wait", [record("done", [text("id")])], recovery: :replay_safe, waits: true)

      own = answering("own", [Arg.new("own", :json)])

      undeclared =
        Operation.new("answering", "plain", "Plain", [],
          kind: :read,
          planes: [:external],
          answers: [Arg.new("text", :string)]
        )

      for other <- [waits, own, undeclared] do
        tool = Operation.tool([read, other])
        refute Map.has_key?(tool, :output_schema), other.action
        assert Operation.restrict(tool, ["read"]).output_schema["properties"]["id"]
      end

      assert_raise ArgumentError, ~r/unknown tool metadata/, fn ->
        Operation.tool([read], output_schema: %{"type" => "object"})
      end
    end

    test "answer_error/3 holds the answer as the wire carries it to the one entry named" do
      op =
        answering("refresh", [
          record("one", [text("refreshed")]),
          record("all", [
            text("refreshed"),
            Arg.new("failed", {:array, Arg.new(nil, :string)}, required: true)
          ])
        ])

      assert Operation.answer_error(op, "one", %{refreshed: "r"}) == nil
      assert Operation.answer_error(op, "all", %{refreshed: "r", failed: []}) == nil
      assert Operation.answer_error(op, "all", %{refreshed: "r"}) =~ "failed"
      assert Operation.answer_error(op, "one", %{refreshed: "r", failed: []}) =~ "failed"
      assert Operation.answer_error(op, "some", %{}) =~ "no answer named some"
      assert Operation.answer_error(op, "one", %{refreshed: self()}) =~ "not JSON"
    end

    test "example_answer/3 builds every entry as its handler answers it, full and least" do
      op =
        answering("get", [
          record("item", [
            text("id"),
            text("state", enum: ["on", "off"]),
            Arg.new("note", :string),
            Arg.new("next", :integer, required: true, nullable: true),
            Arg.new("tags", {:array, Arg.new(nil, :string)}, required: true),
            Arg.new("own", :json, required: true),
            Arg.new("by", {:map, Arg.new(nil, :boolean)}, required: true)
          ])
        ])

      assert Operation.example_answer(op, "item", :full) == %{
               id: "x",
               state: "on",
               note: "x",
               next: 1,
               tags: ["x"],
               own: %{"n" => 9_007_199_254_740_993, "f" => 1.0},
               by: %{"k" => true}
             }

      assert Operation.example_answer(op, "item", :least) ==
               %{id: "x", state: "on", next: nil, tags: [], own: nil, by: %{}}

      for size <- [:full, :least] do
        assert Operation.answer_error(op, "item", Operation.example_answer(op, "item", size)) ==
                 nil
      end
    end

    test "a wait declares its own answers, and woken is on every wait however it was built" do
      wait = &answering("wait", &1, recovery: :replay_safe, waits: true)
      assert_raise ArgumentError, fn -> wait.([]) end

      read = answering("read", [record("done", [text("id")])], recovery: :replay_safe)
      rebuilt = %{read | waits: true}
      assert [%Arg{name: "done"}, %Arg{name: "woken"}] = Operation.entries(rebuilt)
      refute Map.has_key?(Operation.tool([rebuilt]), :output_schema)
    end

    test "an answer's enum lists strings alone, and no constraint is declared that an example cannot meet" do
      for field <- [
            Arg.new("code", :integer, enum: [1, 2], required: true),
            Arg.new("status", :string, nullable: true, enum: ["active", nil], required: true),
            Arg.new("digits", :string, required: true, pattern: "^[0-9]+$"),
            Arg.new("one", {:record, [Arg.new("optional", :string)]}, required: true, min: 1)
          ] do
        assert_raise ArgumentError, ~r/answer/, fn -> answering("bad", [record("r", [field])]) end
      end

      reply = answering("reply", [Arg.new("reply", :string, nullable: true)])
      assert Operation.example_answer(reply, "reply", :least) == nil

      for {name, type, opts} <- [
            {"empty", :string, [max: 0]},
            {"empty_list", {:array, Arg.new(nil, :integer)}, [max: 0]},
            {"empty_map", {:map, Arg.new(nil, :string)}, [max: 0]},
            {"bound", :integer, [min: 1.5]}
          ],
          op = answering(name, [Arg.new(name, type, opts)]),
          size <- [:full, :least] do
        assert Operation.answer_error(op, name, Operation.example_answer(op, name, size)) == nil,
               "#{name} #{size}"
      end
    end

    # Jason raises, rather than answering an error, for a map key that is
    # no string and for an improper list: such an answer is the check's
    # sentence like any other it cannot encode.
    test "answer_error/3 answers its sentence for an answer whose encoding raises" do
      op = answering("write", [Arg.new("own", :json)], kind: :write)

      for answer <- [%{entry: %{{:key, 1} => 12}}, %{items: [1 | 2]}] do
        assert Operation.answer_error(op, "own", answer) =~ "not JSON", inspect(answer)
      end
    end

    test "a wait's woken entry is checked and built as a declared one is" do
      wait =
        answering("wait", [record("done", [text("id")])], recovery: :replay_safe, waits: true)

      woken = Operation.woken_answer()
      assert Operation.answer_error(wait, "woken", woken) == nil
      assert Operation.answer_error(wait, "woken", "slept") =~ "answer"
      assert Operation.example_answer(wait, "woken", :full) == woken
      assert Operation.example_answer(wait, "woken", :least) == woken
    end

    # A declaration is validated where it is built; narrowing a listing
    # rebuilds the views of operations already validated, so it runs no
    # example and no check. The kept operation here was changed after it
    # was built into one validate!/1 refuses: restrict/2 serves it as it is.
    test "restrict/2 validates nothing again" do
      read = answering("read", [record("item", [text("id")])])
      list = answering("list", [record("page", [text("next")])])
      tool = Operation.tool([read, list])

      refused = %{read | answers: [record("item", [text("id", pattern: "^[0-9]+$")])]}
      assert_raise ArgumentError, fn -> Operation.validate!(refused) end

      narrowed = Operation.restrict(%{tool | operations: [refused, list]}, ["read"])
      assert narrowed.output_schema["properties"]["id"]["pattern"] == "^[0-9]+$"
    end

    # The generator makes no string a pattern accepts: such a field carries
    # its own example, held to the field's declaration like every other.
    test "a constrained field carries its own example, which its declaration must accept" do
      hex = "^[a-f0-9]{64}$"
      digest = String.duplicate("a", 64)

      op =
        answering("get", [
          record("soul", [text("content_digest", pattern: hex, example: digest)])
        ])

      for size <- [:full, :least] do
        assert Operation.example_answer(op, "soul", size) == %{content_digest: digest}

        assert Operation.answer_error(op, "soul", Operation.example_answer(op, "soul", size)) ==
                 nil
      end

      assert_raise ArgumentError, ~r/example/, fn ->
        answering("get", [record("soul", [text("content_digest", pattern: hex, example: "x")])])
      end
    end
  end
end
