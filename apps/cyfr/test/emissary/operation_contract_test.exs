# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.OperationContractTest do
  @moduledoc """
  One contract per operation, whoever calls it (ARCHITECTURE.md §1.2):
  every example of the operation contract's vector
  (`tests/fixtures/operation_contract.json`, which `mix ops.gen.cli` writes
  from the catalog) goes through every caller of the gate to the owner,
  here the mirror (`Cyfr.Test.OperationContractMirror`), which declares
  every operation's arguments, planes and answers under its own tool
  names. Each arrives with exactly the arguments the cast passed, or is
  refused with the cast's class and sentence, and the gate's decision and
  call rows record it alike, under the caller's door. Each answer an
  operation declares, every entry's `full`, `least` and `whole` example
  of the vector, reaches the caller exactly as the owner gave it, and
  `/mcp` lists each tool's output schema as its declaration derives it.

  A caller is every production module that calls
  `Sanctum.Gate.call_external/4` or `call_in_chain/5`, read from the
  compiled modules, never from a list: one with no driver here fails the
  check the day it is written. The differences a plane states are the
  vector's data: a chain's host stamps its own lineage over the keys it
  owns, and a turn refuses a value the canonical form has none for before
  the gate.
  """

  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  require PrismWeb.ConnCase

  alias Cyfr.Test.FrameSocket, as: Socket
  alias Cyfr.Test.OperationContractMirror, as: Mirror
  alias Emissary.Web.DeviceChannel
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.TinctureWire
  alias Sanctum.Context

  @vector "tests/fixtures/operation_contract.json"
  @second_action "An operation's arguments name no action: its name does."

  # Each caller of the gate, by module, with the drivers that send an
  # example through it: `{door, plane, driver}`.
  @drivers %{
    PrismWeb.Ops => [{:screen, :external, :screen}, {:screen, :external, :request}],
    Aqua.Ops => [{:assistant, :external, :assistant}, {:turn, :in_chain, :turn}],
    Opus.Host.Children => [{:run, :in_chain, :chain}],
    Emissary.MCP.Router => [{:mcp, :external, :wire}],
    Emissary.Web.DeviceChannel => [{:device, :external, :device}],
    Emissary.Web.TinctureDataController => [{:frame, :external, :frame_action}],
    Emissary.Web.FrameSocket => [{:frame, :external, :frame_state}]
  }

  # A frame's stream connection calls one operation, `state.put`, of its
  # real owner: its driver reaches that operation and no other.
  @frame_state {"state", "put"}
  @tincture_version "1.0.0"
  @desk_app "operation-contract-app"

  @gate [
    {Sanctum.Gate, :call_external},
    {Sanctum.Gate, :call_in_chain},
    {Sanctum.Gate, :call_in_turn}
  ]
  @root Path.expand("../..", File.cwd!())

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)

    # A device's connect is admitted for the suite's CYFR, whose rows the
    # channel reads.
    CyfrWeb.ServedInstance.serve(
      acquire: fn _route, _served -> {:ok, Arca.Test.SuiteBoot.instance()} end
    )

    # A frame's caller stands for the whole check, never established again.
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)

    # What the frame state's owner is handed, traced where a frame's
    # connection calls it (`traced/0`).
    owner = {Cyfr.Providers.FrameState, :handle, 3}
    on_exit(fn -> :erlang.trace_pattern(owner, false, [:global]) end)
    1 = :erlang.trace_pattern(owner, [{:_, [], [{:return_trace}]}], [:global])
    :ok
  end

  test "every caller of the gate has a driver, and every driver a caller" do
    assert callers() == @drivers |> Map.keys() |> Enum.sort()
  end

  # A module is planted by each road to the gate a caller may take, under
  # an application's lib/ (lib/test/ among them) and under test/.
  test "a caller is seen by every road to the gate, and only under lib/" do
    lib = Path.join(@root, "apps/cyfr/lib/operation_contract_roads.ex")
    lib_test = Path.join(@root, "apps/cyfr/lib/test/operation_contract_road.ex")
    test = Path.join(@root, "apps/cyfr/test/operation_contract_road.ex")
    road = "Emissary.OperationContractTest.Road"

    planted =
      plant(lib, """
      defmodule #{road}.Direct do
        def call(t, c, a), do: Sanctum.Gate.call_external(t, c, a, [])
      end
      defmodule #{road}.Alias do
        alias Sanctum.Gate, as: Check
        def call(t, c, a), do: Check.call_in_chain(t, c, a, nil, [])
      end
      defmodule #{road}.FixedApply do
        def call(t, c, a), do: apply(Sanctum.Gate, :call_external, [t, c, a, []])
      end
      defmodule #{road}.VariableApply do
        def call(arguments), do: apply(Sanctum.Gate, :call_external, arguments)
      end
      defmodule #{road}.Capture do
        def call, do: &Sanctum.Gate.call_external/4
      end
      defmodule #{road}.Macro do
        defmacro target(t, c, a) do
          quote do: Sanctum.Gate.call_external(unquote(t), unquote(c), unquote(a), [])
        end
      end
      defmodule #{road}.Expanded do
        require #{road}.Macro
        def call(t, c, a), do: #{road}.Macro.target(t, c, a)
      end
      defmodule #{road}.Elsewhere do
        def call(t, c, a), do: Sanctum.Gate.open_stream(t, c, a)
      end
      """) ++
        plant(lib_test, """
        defmodule #{road}.UnderLibTest do
          def call(t, c, a), do: Sanctum.Gate.call_external(t, c, a, [])
        end
        """) ++
        plant(test, """
        defmodule #{road}.UnderTest do
          def call(t, c, a), do: Sanctum.Gate.call_external(t, c, a, [])
        end
        """)

    seen =
      for {module, beam} <- planted, caller?(beam), do: module |> Module.split() |> List.last()

    assert Enum.sort(seen) ==
             ~w(Alias Capture Direct Expanded FixedApply UnderLibTest VariableApply)
  end

  # One test for each driver, so each is held to the suite's timeout on
  # its own.
  for {module, drivers} <- @drivers, {door, plane, driver} <- drivers do
    @tag driver: driver
    test "every example reaches the owner through #{inspect(module)} (#{driver}) as the cast decided" do
      check_driver!({unquote(door), unquote(plane), unquote(driver)})
    end
  end

  test "a driver that adds a default fails the check" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      operation =
        Enum.find(vector["operations"], &(&1["tool"] == "entry" and &1["action"] == "search"))

      example = hd(operation["examples"])

      planted = fn tool, action, args ->
        drive(fixture, :screen, tool, action, Map.put(args, "limit", 20))
      end

      assert check(fixture, {:screen, :external, {:screen, planted}}, operation, example) =~
               "limit"
    end)
  end

  # Every example the driver's plane reaches, through the driver.
  defp check_driver!({_door, plane, driver} = through) do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      failures =
        for operation <- vector["operations"],
            # A driver sends what its plane reaches, as the catalog declares
            # it and the mirror keeps it.
            Atom.to_string(plane) in operation["planes"],
            reaches?(driver, operation),
            example <- operation["examples"],
            names?(driver, example),
            failure = check(fixture, through, operation, example),
            do: failure

      assert failures == [],
             "#{length(failures)} failed\n  " <> Enum.join(Enum.take(failures, 5), "\n  ")
    end)
  end

  # A number is compared as written: 0 is not 0.0, and an integer past
  # 2^53 is compared digit for digit.
  test "a driver that changes a number's kind or digits fails the check" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      operation =
        Enum.find(vector["operations"], &(&1["tool"] == "layout" and &1["action"] == "edit"))

      example = Enum.find(operation["examples"], &(&1["name"] == "document 0"))

      for {changed, given} <- [{0.0, example}, {9_007_199_254_740_992, wide(example)}] do
        planted = fn tool, action, args ->
          drive(fixture, :assistant, tool, action, Map.put(args, "document", changed))
        end

        assert (check(fixture, {:assistant, :external, {:assistant, planted}}, operation, given) ||
                  "") =~ "the owner received"
      end
    end)
  end

  # The example with `document` an integer past 2^53, as the cast passes it.
  defp wide(example) do
    wide = 9_007_199_254_740_993

    example
    |> put_in(["args", "document"], wide)
    |> put_in(["outcome", "passed", "document"], wide)
  end

  # ---------------------------------------------------------------------------
  # The answers
  # ---------------------------------------------------------------------------

  # Every declared answer through each driver its operation's planes
  # reach, but two: a request's frame is told nothing of an answer, and a
  # frame's put reaches the real owner, `state.put`, so no answer can be
  # queued for it: each put the arguments' check makes holds what that
  # owner answered to its declaration (`check`).
  for {module, drivers} <- @drivers,
      {door, plane, driver} <- drivers,
      driver not in [:request, :frame_state] do
    @tag driver: driver
    test "every declared answer reaches the caller through #{inspect(module)} (#{driver}) as the owner gave it" do
      check_answers!({unquote(door), unquote(plane), unquote(driver)})
    end
  end

  # Every operation in the vector declares what it answers: one without
  # fails the check that meets it, never passes it unchecked.
  defp declared!(%{"answers" => answers}) when is_map(answers) and map_size(answers) > 0,
    do: true

  defp declared!(operation),
    do: flunk("#{operation["tool"]}.#{operation["action"]} declares no answer")

  # Each entry's full, least and whole example, queued in turn for an
  # example the cast passes on the driver's plane.
  defp check_answers!({_door, plane, driver} = through) do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      sent =
        for operation <- vector["operations"],
            declared!(operation),
            Atom.to_string(plane) in operation["planes"],
            example = answered_example!(operation, plane, driver),
            {entry, sizes} <- Enum.sort(operation["answers"]),
            size <- ~w(full least whole),
            do: {operation, example, "#{entry} #{size}", Map.fetch!(sizes, size)}

      failures =
        for {operation, example, which, answer} <- sent,
            failure = check(fixture, through, operation, example, answer),
            do: "#{failure} (#{which})"

      assert sent != [], "no declared answer reaches #{driver}"

      assert failures == [],
             "#{length(failures)} failed\n  " <> Enum.join(Enum.take(failures, 5), "\n  ")
    end)
  end

  # The first example of `operation` the cast passes on `plane` and the
  # driver carries to the gate.
  defp answered_example!(operation, plane, driver) do
    Enum.find(operation["examples"], fn example ->
      outcome = (plane == :in_chain && example["in_chain"]) || example["outcome"]
      outcome["passed"] != nil and not (driver == :turn and example["canonical"] != nil)
    end) ||
      flunk("no example of #{operation["tool"]}.#{operation["action"]} passes on #{plane}")
  end

  # A field dropped from the text block or from structuredContent alone.
  test "a door that drops a field of an answer fails the check" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      operation =
        Enum.find(vector["operations"], &(&1["tool"] == "schedule" and &1["action"] == "list"))

      example = answered_example!(operation, :external, :wire)
      answer = operation["answers"]["page"]["least"]

      dropped = %{
        "text" => fn result ->
          update_in(result, ["content", Access.at(0), "text"], fn text ->
            text |> Jason.decode!() |> Map.delete("next_offset") |> Jason.encode!()
          end)
        end,
        "structuredContent" =>
          &update_in(&1, ["structuredContent"], fn s -> Map.delete(s, "next_offset") end)
      }

      for {where, drop} <- dropped do
        planted = fn tool, action, args ->
          {:ok, response} = drive(fixture, :wire, tool, action, args)
          {:ok, update_in(response, ["result"], drop)}
        end

        assert (check(fixture, {:mcp, :external, {:wire, planted}}, operation, example, answer) ||
                  "") =~ "answered {:ok",
               "a door dropping next_offset from #{where} passed"
      end
    end)
  end

  # The check reads what the owner answered from the mirror's record, and
  # holds it to the answer queued.
  test "an owner that answers other than the queued answer fails the check" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      operation =
        Enum.find(vector["operations"], &(&1["tool"] == "schedule" and &1["action"] == "list"))

      example = answered_example!(operation, :external, :screen)
      %{"full" => full, "least" => least} = operation["answers"]["page"]

      planted = fn tool, action, args ->
        Mirror.queue_answer(tool, action, least)
        drive(fixture, :screen, tool, action, args)
      end

      assert (check(fixture, {:screen, :external, {:screen, planted}}, operation, example, full) ||
                "") =~ "not the queued"
    end)
  end

  # An unqueued call answers the least answer of the first entry its
  # action declares, whatever it is: null and false are answers, not the
  # absence of one.
  test "an unqueued call answers its first declared entry's least answer, null and false included" do
    output = fn type -> [answers: [Prima.Arg.new("output", type)]] end
    declared = &Prima.Operation.new("t", "a", "d", [], [kind: :read, planes: [:external]] ++ &1)

    assert Mirror.unqueued(declared.(output.(:json))) == nil
    assert Mirror.unqueued(declared.(output.(:boolean))) == false

    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      declared =
        for operation <- vector["operations"],
            declared!(operation),
            "external" in operation["planes"],
            do: operation

      assert declared != []

      for operation <- declared do
        example = answered_example!(operation, :external, :screen)
        tool = Mirror.tool(operation["tool"])
        {:ok, answer} = drive(fixture, :screen, tool, operation["action"], example["args"])
        least = for {_entry, %{"least" => least}} <- operation["answers"], do: least
        assert [{^tool, _args, ^answer}] = Mirror.received()
        assert answer in least, "#{tool}.#{operation["action"]} answered #{inspect(answer)}"
        receipt(tool)
      end
    end)
  end

  # Each action is driven through exactly the doors its own planes name:
  # through every other a call of it is refused and reaches no owner.
  for {module, drivers} <- @drivers,
      {door, plane, driver} <- drivers,
      driver in [:screen, :assistant, :wire, :device, :chain, :turn] do
    @tag driver: driver
    test "every action whose planes leave out #{plane} is refused through #{inspect(module)} (#{driver})" do
      check_planes!({unquote(door), unquote(plane), unquote(driver)})
    end
  end

  defp check_planes!({_door, plane, driver}) do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()
      outside = Enum.reject(vector["operations"], &(Atom.to_string(plane) in &1["planes"]))

      failures =
        for operation <- outside,
            failure = outside_planes(fixture, driver, operation),
            do: failure

      assert outside != [], "every action reaches #{plane}"

      assert failures == [],
             "#{length(failures)} failed\n  " <> Enum.join(Enum.take(failures, 5), "\n  ")
    end)
  end

  # nil when the call was refused before any owner, or the failure.
  defp outside_planes(fixture, driver, operation) do
    tool = Mirror.tool(operation["tool"])
    action = operation["action"]
    answer = drive(fixture, driver, tool, action, hd(operation["examples"])["args"])
    received = Mirror.received()
    receipt(tool)

    cond do
      received != [] ->
        "#{inspect(driver)} #{tool}.#{action}: reached the owner outside its planes"

      refusal(answer) == nil ->
        "#{inspect(driver)} #{tool}.#{action}: answered #{inspect(answer)} outside its planes"

      true ->
        nil
    end
  end

  # `/mcp`'s listing serves each mirrored tool's output schema as
  # `Prima.Operation.output_schema/1` derives it from the actions the
  # caller is shown, and none where it derives none.
  # Each mirrored tool shows the actions the catalog declares on the
  # external plane, no more: the mirror keeps each operation's own planes.
  test "the wire lists each tool's output schema as its shown actions' answers derive it" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()
      listed = fixture |> list_tools() |> Map.new(&{&1["name"], &1})

      external_actions =
        vector["operations"]
        |> Enum.filter(&("external" in &1["planes"]))
        |> Enum.group_by(&Mirror.tool(&1["tool"]), & &1["action"])

      external =
        for tool <- Mirror.tools(),
            Enum.any?(tool.operations, &(:external in &1.planes)),
            do: tool

      assert external != []

      for tool <- external do
        shown = Map.fetch!(listed, tool.name)
        actions = shown["inputSchema"]["properties"]["action"]["enum"]
        assert Enum.sort(actions) == Enum.sort(Map.fetch!(external_actions, tool.name))

        schema =
          tool.operations
          |> Enum.filter(&(&1.action in actions))
          |> Prima.Operation.output_schema()

        want = schema && schema |> Jason.encode!() |> Jason.decode!()

        # No schema is no key at all, never an explicit null.
        assert Map.fetch(shown, "outputSchema") == if(want, do: {:ok, want}, else: :error),
               "#{tool.name} lists #{inspect(Map.fetch(shown, "outputSchema"))}"
      end

      assert listed[Mirror.tool("schedule")]["outputSchema"] != nil
    end)
  end

  # Every tool `/mcp` lists to the fixture's person's API key, page by page.
  defp list_tools(fixture, cursor \\ nil) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/list",
      "params" => if(cursor, do: %{"cursor" => cursor}, else: %{})
    }

    %{"result" => result} =
      build_conn()
      |> Map.put(:remote_ip, client_address())
      |> put_req_header("authorization", "Bearer " <> fixture.key)
      |> mcp_post(body)
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()

    case result["nextCursor"] do
      nil -> result["tools"]
      next -> result["tools"] ++ list_tools(fixture, next)
    end
  end

  # ---------------------------------------------------------------------------
  # One example through one driver
  # ---------------------------------------------------------------------------

  defp reaches?(:frame_state, operation),
    do: {operation["tool"], operation["action"]} == @frame_state

  defp reaches?(_driver, _operation), do: true

  # The second action, the operation's own action among its arguments as
  # well, is sent where a door takes the name apart from the arguments.
  # MCP's form names the action among its arguments, so it holds no
  # second one (the wire, the assistant), and a frame's put names no
  # operation.
  defp names?(driver, %{"named" => true}) when driver in [:wire, :assistant, :frame_state],
    do: false

  # The screen and a turn do not refuse it yet.
  defp names?(driver, %{"named" => true}) when driver in [:screen, :turn], do: false
  defp names?(_driver, _example), do: true

  # nil when the example arrived as the vector says, or the failure. A
  # planted driver is `{driver, fun}`: sent by `fun`, read as `driver`'s
  # caller reads. With `queued`, the mirror is queued that answer and the
  # caller must receive exactly it.
  defp check(fixture, {door, plane, through}, operation, example, queued \\ :none) do
    {driver, send} =
      case through do
        {driver, fun} when is_function(fun, 3) -> {driver, fun}
        driver -> {driver, &drive(fixture, driver, &1, &2, &3)}
      end

    # The frame's stream connection reaches the real owner; every other
    # driver the mirror's tool.
    tool =
      case driver do
        :frame_state -> operation["tool"]
        :request -> Mirror.Asked.tool(operation["tool"])
        _driver -> Mirror.tool(operation["tool"])
      end

    action = operation["action"]
    args = example["args"]
    if queued != :none, do: Mirror.queue_answer(tool, action, queued)
    answer = send.(tool, action, args)
    mirrored = Mirror.received()
    {calls, answers} = traced()

    got = %{
      answer: answer,
      received: Enum.map(mirrored, fn {tool, args, _answered} -> {tool, args} end) ++ calls,
      # What the owner answered: the mirror what it recorded answering,
      # the frame state's owner what it returned.
      answered: Enum.map(mirrored, &elem(&1, 2)) ++ answers,
      queued: queued,
      receipt: receipt(tool)
    }

    # The frame's put reaches the real owner, so no answer is queued for
    # it: what the owner gave is held to `state.put`'s declared entry.
    with :frame_state <- driver, [{:ok, _saved} = saved] <- answers do
      Prima.Test.Answers.assert_answer(Cyfr.Providers.FrameState, "state", "put", "saved", saved)
    end

    want =
      expected(
        fixture,
        {door, plane, driver},
        action,
        Map.put(example, "tool", operation["tool"])
      )

    case compare(want, got) do
      :ok ->
        nil

      {:error, why} ->
        "#{inspect(driver)} #{operation["tool"]}.#{action} #{example["name"]}: #{why}"
    end
  end

  # What the example must do through this driver: the vector's verdict,
  # and where the plane states one, its difference.
  #
  # A frame's put is read by the frame's own protocol first
  # (`Prima.TinctureWire.decode_message/1`): a message it cannot read
  # closes the connection before the gate. What it reads reaches the gate
  # with the value the frame sent as its compact JSON text, which the
  # operation declares; the cast's verdict on what reached it decides.
  defp expected(_fixture, {door, plane, :frame_state}, action, example) do
    case TinctureWire.decode_message(frame_put(example["args"])) do
      # The close carries its reason's word, as the protocol defines it.
      {:error, _sentence} ->
        {:before_gate, {:close, TinctureWire.close_code(:unreadable)}, "unreadable", []}

      {:ok, {:put, fields}} ->
        reached = %{
          "key" => fields.key,
          "value" => Jason.encode!(fields.value),
          "base" => fields.base,
          "send" => fields.send
        }

        [%{operations: [operation]} = definition] = Cyfr.Providers.FrameState.tools()

        case Prima.Operation.cast(definition, Map.put(reached, "action", action)) do
          {:ok, cast} ->
            logged = Prima.Sanitizer.sanitize(Prima.Arg.logged(operation.args, reached))
            {:passed, cast, Map.put(logged, "action", action), door, plane, :frame_state}

          {:error, reason} ->
            refusal = Prima.Refusal.classify(reason)
            {:refused, :gate, Atom.to_string(refusal.class), refusal.message, door, plane}
        end
    end
  end

  defp expected(fixture, {door, plane, driver}, action, example) do
    outcome = (plane == :in_chain && example["in_chain"]) || example["outcome"]

    preview =
      (driver == :request and outcome["passed"]) && unpreviewable(fixture, action, example)

    cond do
      # A door that takes the name apart from the arguments refuses a
      # second action before anything else (`Prima.OperationName.call/2`):
      # a request's frame learns the class alone, and a device records it
      # as it records every refusal it makes before the gate.
      example["named"] == true and driver == :request ->
        {:refused, :before_gate, {:unasked, "invalid_argument"}, nil, door, plane}

      example["named"] == true ->
        recorded =
          if driver == :device, do: [{"refused", "invalid_argument", "external", "device"}]

        {:before_gate, named_class(driver), @second_action, List.wrap(recorded)}

      # The turn names the call as the model called it, the mirror's tool.
      driver == :turn and example["canonical"] != nil ->
        %{"class" => class, "message" => message} = example["canonical"]
        named = example["tool"] <> "." <> action

        {:before_gate, class,
         Mirror.tool(example["tool"]) <> "." <> action <> String.trim_leading(message, named), []}

      # A request refused before the person is asked answers its frame
      # one class whatever the cause, and no sentence (`PrismWeb.ShellLive`):
      # why is the person's, never a fact the frame learns.
      driver == :request and (outcome["refused"] || preview) ->
        {:refused, :before_gate, {:unasked, "invalid_argument"}, nil, door, plane}

      refused = outcome["refused"] ->
        {:refused, :gate, refused["class"], refused["message"], door, plane}

      true ->
        # The gate stamps the chain's lineage before the call is logged.
        stamps = Map.get(fixture.stamps, driver, %{})

        given = example["logged"] || example["args"]

        given =
          if plane == :in_chain, do: Map.drop(given, Prima.Operation.host_stamped()), else: given

        logged = Map.merge(Map.put(given, "action", action), stamps)

        arrived = Map.merge(Map.put(outcome["passed"], "action", action), stamps)
        {:passed, arrived, logged, door, plane, driver}
    end
  end

  # The host answers a guest error whose type is the refusal's class.
  defp named_class(:chain), do: {:host, "invalid_argument"}
  defp named_class(_driver), do: "invalid_argument"

  # `recorded` is what the door itself records of a refusal it makes
  # before the gate, never an admission.
  defp compare({:before_gate, class, message, recorded}, %{
         answer: answer,
         received: received,
         receipt: receipt
       }) do
    cond do
      refusal(answer) == nil -> {:error, "was answered #{inspect(answer)}, not refused"}
      refusal(answer) !== {class, message} -> {:error, "was refused #{inspect(refusal(answer))}"}
      received != [] -> {:error, "reached the owner: #{inspect(received)}"}
      receipt != recorded -> {:error, "the gate recorded #{inspect(receipt)}"}
      true -> :ok
    end
  end

  defp compare({:refused, stage, class, message, door, plane}, got) do
    cond do
      # The wire carries an admission's class as its JSON-RPC code, a
      # frame's put as its word alone.
      refusal(got.answer) not in [
        {class, message},
        {{:code, code(class)}, message},
        {{:word, class}, nil},
        {{:host, "dispatch_error"}, message}
      ] ->
        {:error, "was answered #{inspect(got.answer)}, not refused #{inspect({class, message})}"}

      got.received != [] ->
        {:error, "reached the owner: #{inspect(got.received)}"}

      stage == :before_gate and got.receipt != [] ->
        {:error, "the gate recorded #{inspect(got.receipt)}"}

      stage == :gate and got.receipt != [{"refused", class, plane_name(plane), door_name(door)}] ->
        {:error, "the gate recorded #{inspect(got.receipt)}"}

      true ->
        :ok
    end
  end

  # Compared exactly (`!==`): a number keeps its kind and digits.
  # Once the owner received what the cast passed, its answer is its own:
  # a real owner's refusal (a stale revision, its key's grammar) is no
  # adapter's.
  defp compare({:passed, arrived, logged, door, plane, driver}, got) do
    cond do
      got.received == [] and refusal(got.answer) != nil ->
        {:error, "was refused #{inspect(got.answer)}"}

      got.received !== [{elem(hd(got.received ++ [{nil, nil}]), 0), arrived}] ->
        {:error, "the owner received #{inspect(got.received)}, not #{inspect(arrived)}"}

      got.queued != :none and got.answered !== [got.queued] ->
        {:error,
         "the owner answered #{inspect(got.answered)}, not the queued #{inspect(got.queued)}"}

      # What the owner answered reaches the caller, in the caller's form.
      delivered(driver, got.answer) !== owned(driver, hd(got.answered)) ->
        {:error,
         "answered #{inspect(got.answer)}, not #{inspect(owned(driver, hd(got.answered)))}"}

      got.receipt !== [{"admitted", nil, plane_name(plane), door_name(door), logged}] ->
        {:error, "the gate recorded #{inspect(got.receipt)}, not #{inspect(logged)}"}

      true ->
        :ok
    end
  end

  # The owner's answer as the driver's caller receives it: the result
  # itself, the wire's as its text content and its structuredContent
  # (absent for an answer that is no object), a frame's put as the
  # revision saved or the word it was refused with, and a request only as
  # approved: its frame is told nothing more.
  defp delivered(driver, {:ok, result})
       when driver in [:screen, :assistant, :frame_action, :chain, :turn, :device],
       do: result

  defp delivered(
         :wire,
         {:ok,
          %{
            "result" =>
              %{"isError" => false, "content" => [%{"type" => "text", "text" => text}]} = result
          }}
       ),
       do: {Jason.decode!(text), Map.get(result, "structuredContent", :absent)}

  defp delivered(:request, {:answer, {"decided", %{"outcome" => "approved"} = decided}}),
    do: {:approved, Map.keys(decided)}

  defp delivered(:frame_state, {:ok, %{"type" => "saved", "revision" => revision}}),
    do: {:saved, revision}

  defp delivered(:frame_state, {:refused, {:word, word}, nil}), do: {:refused, word}
  defp delivered(_driver, answer), do: {:undelivered, answer}

  # The owner's answer in the driver's form.
  defp owned(:request, _answer), do: {:approved, ["call", "outcome"]}
  defp owned(:wire, answer) when is_map(answer), do: {answer, answer}
  defp owned(:wire, answer), do: {answer, :absent}
  defp owned(:frame_state, {:ok, %{revision: revision}}), do: {:saved, revision}
  # A frame's put is refused by a word, its class's (`Prima.TinctureWire`):
  # its protocol carries no sentence.
  defp owned(:frame_state, {:error, reason}),
    do: {:refused, Atom.to_string(Prima.Refusal.classify(reason).class)}

  defp owned(_driver, answer), do: answer

  # A request's preview is the confirmation's owner's
  # (`Sanctum.Consent.request_preview/4`): what it cannot show the person
  # is refused before the person is asked, whatever the cast passed.
  defp unpreviewable(fixture, action, example) do
    operation = Mirror.Asked.tool(example["tool"]) <> "." <> action

    case Sanctum.Consent.request_preview(
           fixture.ctx,
           operation,
           example["outcome"]["passed"],
           nil
         ) do
      {:ok, _preview} -> nil
      {:error, reason} -> refusal({:error, reason})
    end
  end

  # The class and sentence of a refusal, nil for an answer.
  defp refusal({:answer, {"decided", %{"outcome" => "approved"}}}), do: nil

  defp refusal({:answer, {"decided", %{"outcome" => "refused", "reason" => word}}}),
    do: {{:unasked, word}, nil}

  defp refusal({:answer, other}), do: {:answer, other}
  defp refusal({:ok, _}), do: nil
  defp refusal({:closed, code, reason}), do: {{:close, code}, reason}
  defp refusal({:refused, {:code, code}, message}), do: {{:code, code}, message}
  defp refusal({:refused, {:word, word}, nil}), do: {{:word, word}, nil}
  defp refusal({:refused, {:host, type}, message}), do: {{:host, type}, message}
  defp refusal({:refused, class, message}), do: {class, message}

  defp refusal({:error, reason}) do
    refusal = Sanctum.Refusals.classify(reason)
    {Atom.to_string(refusal.class), refusal.message}
  end

  # The JSON-RPC code the wire answers a refusal of `class` with.
  defp code({:unasked, _word}), do: nil

  defp code(class),
    do:
      class
      |> String.to_existing_atom()
      |> Prima.MCP.Message.class_code(:tools_call)
      |> Prima.MCP.Message.error_code()

  defp plane_name(:in_chain), do: "in_chain"
  defp plane_name(:external), do: "external"
  defp door_name(door), do: Atom.to_string(door)

  # What the gate recorded of the calls to `tool` since the last read, as
  # `{admission, class, plane, door}` for a refusal and with the logged
  # arguments for an admission; the rows are taken away.
  defp receipt(tool) do
    decisions = Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))
    calls = Arca.Repo.all(from(c in Arca.Schemas.CallLog, where: c.tool == ^tool))
    Arca.Repo.delete_all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))
    Arca.Repo.delete_all(from(c in Arca.Schemas.CallLog, where: c.tool == ^tool))
    vias = Map.new(calls, &{&1.request_id, &1})

    for decision <- decisions do
      call = Map.get(vias, decision.request_id, %{via: nil, input: nil})

      case decision.admission do
        "admitted" ->
          {"admitted", nil, decision.plane, call.via, call.input && Jason.decode!(call.input)}

        admission ->
          {admission, decision.refusal_class, decision.plane, call.via}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The drivers
  # ---------------------------------------------------------------------------

  # Each driver is handed the operation's tool and action apart from its
  # arguments. The drivers of MCP's form put the action among the
  # arguments themselves; the dotted ones send `tool.action` and the
  # arguments untouched.

  # The console's call (`PrismWeb.Ops.call_tool/4`).
  defp drive(fixture, :screen, tool, action, args),
    do: PrismWeb.Ops.call_tool(fixture.ctx, tool, Map.put(args, "action", action))

  # A tincture's request as the person meets it: the canvas frame's
  # `request` verb on the person's desktop (`PrismWeb.ShellLive`), which
  # CYFR reads (`Compendium.desktop_request/3`) and shows as a card, then
  # the card's approve, which calls the act the request named as the
  # person approved it (`PrismWeb.SystemLayer`). The asked act is the asked
  # mirror's, declared confirmed: confirmation is the mirror's to simplify.
  defp drive(fixture, :request, "mirror_ask_" <> catalog_tool, action, args) do
    %{view: view, frame: frame} = fixture.desk
    call = System.unique_integer([:positive, :monotonic])

    render_hook(view, "frame_verb", %{
      "frame" => frame,
      "message" =>
        TinctureWire.shell_message(:request, frame, %{
          "operation" => Mirror.Asked.tool(catalog_tool) <> "." <> action,
          "args" => args,
          "call" => call
        })
    })

    case desk_answer(view, frame) do
      {"requested", %{"request" => _request}} ->
        view
        |> element(~s(#system-layer-desktop-dialog button[data-test="request-approve"]))
        |> render_click()

        answer = desk_answer(view, frame)

        # A refusal stays on the card, said, until the person closes it.
        close = ~s(#system-layer-desktop-dialog button[data-test="prompt-close"])
        if has_element?(view, close), do: view |> element(close) |> render_click()
        {:answer, answer}

      other ->
        {:answer, other}
    end
  end

  # Aqua's own call (`Aqua.Ops.call_tool/3`).
  defp drive(fixture, :assistant, tool, action, args),
    do: Aqua.Ops.call_tool(tool, fixture.ctx, Map.put(args, "action", action))

  # A turn's model call: read as the loop reads one (`Aqua.Loop.Binding`),
  # then dispatched through the gate's turn entry under the turn's lineage.
  defp drive(fixture, :turn, tool, action, args) do
    with {:ok, call} <- Aqua.Loop.Binding.resolve(tool <> "." <> action, args) do
      Aqua.Loop.Binding.dispatch(call, %{
        ctx: fixture.guest,
        turn: fixture.turn,
        step: %{id: "step_contract", generation: 0}
      })
    end
  end

  # A running chain's call: a `tool_call` to the host from a running
  # attempt (`Opus.Host.call/2`), which the host's children make in-chain
  # (`Opus.Host.Children`) under the chain's authority and the lineage it
  # reads off the calling execution. This driver is the one place the
  # check drives `Sanctum.Gate.call_in_chain/5`, through the host.
  defp drive(fixture, :chain, tool, action, args) do
    case Cyfr.Test.AttemptFixtures.call(fixture.chain, "tool_call", %{
           "name" => tool,
           "action" => action,
           "args" => args
         }) do
      %{"ok" => result} ->
        {:ok, result}

      # The host answers every refusal a guest error of one type, with the
      # refusal's sentence: its class is the receipt's.
      %{"error" => "guest_error", "type" => type, "message" => message} ->
        {:refused, {:host, type}, message}
    end
  end

  # The wire: a `tools/call` to `/mcp`, from an address of its own so the
  # transport's rate limit counts no other call.
  defp drive(fixture, :wire, tool, action, args) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => tool, "arguments" => Map.put(args, "action", action)}
    }

    response =
      build_conn()
      |> Map.put(:remote_ip, client_address())
      |> put_req_header("authorization", "Bearer " <> fixture.key)
      |> mcp_post(body)
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()

    case response do
      %{"result" => %{"isError" => true, "content" => [%{"text" => text}], "_meta" => meta}} ->
        {:refused, meta[Prima.MCP.Protocol.meta_refusal_class_key()], text}

      %{"result" => _result} ->
        {:ok, response}

      %{"error" => %{"message" => message} = error} ->
        # An admission refusal is answered as a JSON-RPC error by its class.
        {:refused, {:code, error["code"]}, message}
    end
  end

  # A device's intent on a channel whose proof verified
  # (`Emissary.Web.DeviceChannel`), as `apps/cyfr/test/cyfr/admission_entries_seam_test.exs`
  # drives the channel: the answer it frames by the intent's id.
  defp drive(fixture, :device, tool, action, args) do
    intent =
      Prima.Device.encode(
        {:intent, %{id: "int_contract", operation: tool <> "." <> action, args: args}}
      )

    case DeviceChannel.handle_in({Jason.encode!(intent), [opcode: :text]}, fixture.device) do
      {:reply, :ok, {:text, json}, _state} ->
        case json |> Jason.decode!() |> Prima.Device.decode(:home) do
          {:ok, {:answer, %{result: result}}} ->
            {:ok, result}

          {:ok, {:answer, %{error: %{"class" => class, "message" => message}}}} ->
            {:refused, class, message}
        end

      {:stop, _reason, {code, reason}, _state} ->
        {:closed, code, reason}
    end
  end

  # A frame's action (`POST /_f/v1/action`) under the credential of the
  # tincture that declares it.
  defp drive(fixture, :frame_action, tool, action, args) do
    operation = tool <> "." <> action
    # A frame's calls are charged to it: the check's thousands are counted
    # one at a time.
    Prima.Test.RateLimiter.reset!()

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "null")
      |> put_req_header(
        "authorization",
        TinctureWire.bearer(Map.fetch!(fixture.frames, operation))
      )
      |> post(
        TinctureWire.route(:action),
        Jason.encode!(TinctureWire.request(:action, %{operation: operation, args: args}))
      )

    case TinctureWire.decode_answer(:action, Jason.decode!(conn.resp_body)) do
      {:ok, result} -> {:ok, result}
      {:refused, %{class: class, message: message}} -> {:refused, class, message}
    end
  end

  # A frame's put on its stream connection (`Emissary.Web.FrameSocket`),
  # subscribed to `frame.state` as the put requires, a connection of its
  # own each time since a message the frame's protocol cannot read closes
  # it. What the owner receives is traced on the connection's process,
  # where the gate runs the handler.
  defp drive(fixture, :frame_state, "state", "put", args) do
    Prima.Test.RateLimiter.reset!()
    socket = Socket.connect({:canvas, fixture.state_frame.frame_id})
    Socket.subscribe(socket, 1, fixture.state_frame.bearer, "frame.state")
    subscribed!(socket)
    1 = :erlang.trace(socket, true, [:call, {:tracer, self()}])
    Socket.send_text(socket, frame_put(args))

    answer =
      receive do
        {:socket, ^socket, %{"call" => 1, "type" => "saved"} = saved} ->
          {:ok, saved}

        {:socket, ^socket, %{"call" => 1, "type" => "refused", "reason" => word}} ->
          {:refused, {:word, word}, nil}

        {:socket_closed, ^socket, code, reason} ->
          {:closed, code, reason}
      after
        10_000 -> flunk("the frame's put was not answered")
      end

    Socket.stop(socket)
    answer
  end

  # The frame's protocol message of a put carrying `args` as its fields,
  # absent where they are.
  defp frame_put(args) do
    TinctureWire.put(1, "", nil, 0, false)
    |> Map.drop(~w(key value base send))
    |> Map.merge(args)
  end

  # A subscription answered `subscribed`, read past its picture.
  defp subscribed!(socket) do
    receive do
      {:socket, ^socket, %{"sub" => 1, "type" => "subscribed"}} -> :ok
    after
      10_000 -> flunk("frame.state was not subscribed")
    end

    picture!(socket)
  end

  defp picture!(socket) do
    receive do
      {:socket, ^socket, %{"sub" => 1, "type" => "snapshot"}} -> :ok
      {:socket, ^socket, %{"sub" => 1, "type" => "event"}} -> picture!(socket)
    after
      10_000 -> flunk("frame.state's picture did not end")
    end
  end

  # What the frame state's owner was handed since the last read, as
  # `{tool, args}`, and what it returned, from the calls traced on a
  # frame's connection.
  defp traced(calls \\ [], answers \\ []) do
    receive do
      {:trace, _pid, :call, {Cyfr.Providers.FrameState, :handle, [tool, _ctx, args]}} ->
        traced([{tool, args} | calls], answers)

      {:trace, _pid, :return_from, {Cyfr.Providers.FrameState, :handle, 3}, answer} ->
        traced(calls, [answer | answers])
    after
      0 -> {Enum.reverse(calls), Enum.reverse(answers)}
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp vector! do
    [File.cwd!(), "..", "..", @vector] |> Path.join() |> File.read!() |> Jason.decode!()
  end

  # The person who owns the test athanor, signed in: their context as the
  # console holds it, their API key the wire carries, and a running turn of
  # their Aqua and a running chain, each under an authority that grants
  # every mirrored action.
  defp fixture! do
    person = Sanctum.TestContext.owner!()
    instance = Arca.Test.SuiteBoot.instance()

    {:ok, %{token: token}} =
      Sanctum.TestContext.create_session(
        Context.build(
          instance: instance,
          user_id: person.id,
          provider: "local",
          athanor_id: Sanctum.TestContext.athanor_id(),
          permissions: Context.person_permissions(),
          auth_method: :session,
          via: :screen
        )
      )

    {:ok, ctx} = Sanctum.Caller.establish(instance, token, entry: :loopback, via: :screen)
    ctx = %{ctx | origin: :interactive}
    scope = Enum.map(Sanctum.ApiKey.permissions(), &elem(&1, 0))
    {:ok, %{api_key: key}} = Sanctum.TestContext.create_key(ctx, %{name: "wire", scope: scope})
    guest = Context.enter_guest(ctx)
    authority = granting()

    chain =
      Cyfr.Test.AttemptFixtures.attached!(
        ctx: ctx,
        authority: authority,
        entry_ref: "r:local.operation-contract:1.0.0",
        reservation: true
      )

    turn = turn!(ctx)

    %{
      desk: desk!(),
      device: device!(person),
      frames: frames!(ctx),
      state_frame: state_frame!(ctx),
      ctx: ctx,
      guest: guest,
      key: key,
      authority: authority,
      turn: turn,
      chain: chain,
      stamps: %{
        chain: %{
          "parent_execution_id" => chain.execution_id,
          "root_execution_id" => chain.record.root_execution_id,
          "attempt" => chain.attempt
        },
        turn: %{
          "turn_id" => turn.id,
          "fence" => turn.fence,
          "step_id" => "step_contract",
          "thread_id" => turn.thread_id
        }
      }
    }
  end

  # A person signed in on the console, their desktop mounted and its
  # daily canvas, a tincture of their athanor, the frame that asks.
  defp desk! do
    user = PrismWeb.ConnCase.test_user()
    conn = PrismWeb.ConnCase.log_in_user(build_conn(), user)
    athanor = PrismWeb.ConnCase.seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}
    name = "operation-contract-desk"
    block = %{"canvas" => %{"data" => []}}

    # The canvas's files, laid where the suite's storage reads them; the
    # restore is registered before the change.
    base =
      Path.join(System.tmp_dir!(), "operation_contract_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(base) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    laid!(ctx, name, block)
    laid!(ctx, @desk_app, %{})
    actor = Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)
    key = Prima.EntryRef.canvas_key("local", name)

    {:ok, _} =
      Arca.CanvasVersions.publish(
        actor,
        key,
        Map.merge(Arca.CanvasVersions.empty(), %{working: @tincture_version}),
        0
      )

    person = %{
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )
      | origin: :interactive
    }

    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(person)
    daily = "t:local." <> name

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", person, %{
        "action" => "edit",
        "document" => %{"version" => 4, "daily" => daily, "workspace" => daily, "postures" => %{}},
        "revision" => revision
      })

    {view, _html} = PrismWeb.ConnCase.mount_desktop(conn)

    Prima.Test.Wait.wait_until(
      fn ->
        render(view)
        desk_assigns(view).frames |> Prism.Frames.get({:canvas, "daily"}) != nil
      end,
      2_000,
      "the daily canvas: " <> inspect(Map.take(desk_assigns(view), [:showing, :fallbacks]))
    )

    # An app opened from the canvas, over it: a frame the person sees,
    # which may ask.
    canvas = view |> desk_assigns() |> Map.fetch!(:frames) |> Prism.Frames.get({:canvas, "daily"})

    render_hook(view, "frame_verb", %{
      "frame" => canvas.id,
      "message" =>
        TinctureWire.shell_message(:open, canvas.id, %{
          "ref" => "t:local." <> @desk_app,
          "call" => 1
        })
    })

    %{id: app, visible: true} =
      view
      |> desk_assigns()
      |> Map.fetch!(:frames)
      |> Prism.Frames.get({:app, "daily", "t:local." <> @desk_app})

    %{view: view, frame: app}
  end

  # A tincture version of the person's athanor declaring `block`, its
  # files where the suite's storage reads them and its entry row.
  defp laid!(ctx, name, block) do
    tincture = Map.merge(%{"entry" => "index.html"}, block)

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, @tincture_version,
      manifest: %{
        "name" => name,
        "version" => @tincture_version,
        "publisher" => "local",
        "tincture" => tincture
      },
      files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )

    tincture!(ctx, name, block)
  end

  defp desk_assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # The next answer the desktop sends `frame`, as `{verb, args}`.
  defp desk_answer(view, frame) do
    assert_push_event(view, "canvas_answer", %{frame: ^frame, verb: verb, args: args}, 5_000)
    {verb, args}
  end

  # A running turn of the person's Aqua in a thread of their own.
  defp turn!(ctx) do
    {:ok, own} = Arca.Test.Days.thread(Context.actor(ctx))

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, own.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua the contract"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          origin: :interactive,
          options: %{"agent" => "aqua"}
        }
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    turn
  end

  # A device of the person, paired, its channel past the proof.
  defp device!(person) do
    paired = Sanctum.Test.Devices.paired!(person.id, "198.51.100.77")
    {_pub, private} = paired.key

    {:ok, state} =
      DeviceChannel.connect(%{
        endpoint: CyfrWeb.Endpoint,
        transport: :websocket,
        options: [],
        params: %{},
        connect_info: %{
          peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
          x_headers: [{"x-cyfr-ingress", "loopback"}],
          uri: URI.parse("http://localhost/device/websocket")
        }
      })

    {:ok, state} = DeviceChannel.init(state)

    connect =
      Prima.Device.encode(
        {:connect, %{client_id: paired.client_id, certificate: paired.certificate}}
      )

    {:reply, :ok, {:text, json}, state} =
      DeviceChannel.handle_in({Jason.encode!(connect), [opcode: :text]}, state)

    {:ok, {:challenge, %{challenge: challenge}}} =
      json |> Jason.decode!() |> Prima.Device.decode(:home)

    proof =
      Prima.Device.encode({:proof, %{proof: Prima.DeviceCert.Proof.sign(challenge, private)}})

    {:push, [_standing], state} =
      DeviceChannel.handle_in({Jason.encode!(proof), [opcode: :text]}, state)

    state
  end

  # The frames of tinctures in the person's athanor that between them
  # declare every mirrored action a frame reaches, as many to a tincture as
  # a declaration names (`Prima.Manifest.Tincture`): each action's frame
  # credential, by operation.
  defp frames!(ctx) do
    for tool <- Mirror.tools(),
        op <- tool.operations,
        :external in op.planes do
      "#{op.tool}.#{op.action}"
    end
    |> Enum.chunk_every(64)
    |> Enum.with_index()
    |> Enum.flat_map(fn {actions, n} ->
      name = "operation-contract-#{n}"
      bearer = frame_credential!(ctx, name, %{"actions" => actions})
      Enum.map(actions, &{&1, bearer})
    end)
    |> Map.new()
  end

  # A canvas reading `frame.state`, its frame bound to the person's day.
  defp state_frame!(ctx) do
    name = "operation-contract-state"
    digest = tincture!(ctx, name, %{"canvas" => %{"data" => ["frame.state"]}})
    reference = %{publisher: "local", name: name, version: @tincture_version}
    frame_id = "frm_contract_#{System.unique_integer([:positive])}"

    {:ok, %{credential: bearer}} =
      Sanctum.TinctureAuth.mint_frame_credential(ctx, reference, digest, frame_id, "daily")

    %{bearer: bearer, frame_id: frame_id}
  end

  defp frame_credential!(ctx, name, block) do
    digest = tincture!(ctx, name, block)
    reference = %{publisher: "local", name: name, version: @tincture_version}

    {:ok, %{credential: bearer}} =
      Sanctum.TinctureAuth.mint_frame_credential(
        ctx,
        reference,
        digest,
        "frm_contract_#{System.unique_integer([:positive])}"
      )

    bearer
  end

  # A tincture version in the person's athanor declaring `block`, as an
  # installed one's row stands; answers its release digest.
  defp tincture!(ctx, name, block) do
    manifest = %{
      "name" => name,
      "version" => @tincture_version,
      "publisher" => "local",
      "tincture" => Map.merge(%{"entry" => "index.html"}, block)
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: @tincture_version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    release_digest
  end

  # A root authority whose ingress edge grants every mirrored action.
  defp granting do
    node = "r:local.operation-contract"
    tools = for tool <- Mirror.tools(), op <- tool.operations, do: "#{op.tool}.#{op.action}"

    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 1_000_000, "window" => "1m"},
              "max_concurrent_tasks" => 10
            },
            "edges" => %{"@ingress" => %{"tools" => tools}}
          }
        }
      })

    {:ok, authority} =
      Authority.root(
        %{source_ref: node, activation: %{node => "sha256:operation-contract"}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  # ---------------------------------------------------------------------------
  # The callers
  # ---------------------------------------------------------------------------

  # Every production module of the umbrella whose compiled code reaches an
  # admission entry.
  defp callers do
    callers =
      for path <-
            Path.wildcard(Path.join([Application.app_dir(:cyfr), "..", "*", "ebin", "*.beam"])),
          beam = String.to_charlist(path),
          caller?(beam),
          do: production(beam)

    Enum.sort(callers)
  end

  # Whether `beam` reaches the gate's entry by any road: a call or a
  # capture of it, or a dynamic call (an `apply`, a call on a module or
  # function held in a variable) in a module that names the gate and an
  # entry as values, whatever the call's arguments. A module naming them
  # as data and calling nothing dynamically (a roster) is no caller, nor
  # the gate, which defines them.
  defp caller?(beam) do
    module = production(beam)
    names = names(beam)

    module not in [nil, Sanctum.Gate] and
      (Enum.any?(Prima.Test.Beams.reaches(beam), fn {m, f, _a} -> {m, f} in @gate end) or
         (Sanctum.Gate in names and Enum.any?(@gate, fn {_gate, entry} -> entry in names end) and
            dynamic?(beam)))
  end

  defp dynamic?(beam) do
    {:beam_file, _module, _exports, _attributes, _info, code} = :beam_disasm.file(beam)

    Enum.any?(code, fn {:function, _name, _arity, _entry, instructions} ->
      Enum.any?(instructions, fn
        {:apply, _arity} ->
          true

        {:apply_last, _arity, _frame} ->
          true

        {call, _arity, {:extfunc, :erlang, :apply, _}} when call in [:call_ext, :call_ext_only] ->
          true

        {:call_ext_last, _arity, {:extfunc, :erlang, :apply, _}, _frame} ->
          true

        _other ->
          false
      end)
    end)
  end

  # Every atom `beam` names, in its code and in its literals.
  defp names(beam) do
    {:ok, {_module, [atoms: atoms]}} = :beam_lib.chunks(beam, [:atoms])

    literals =
      case :beam_lib.chunks(beam, [~c"LitT"]) do
        {:ok, {_module, [{~c"LitT", <<size::32, data::binary>>}]}} ->
          <<count::32, terms::binary>> = if size == 0, do: data, else: :zlib.uncompress(data)
          terms |> literal_terms(count) |> Enum.flat_map(&atoms_in/1)

        _none ->
          []
      end

    MapSet.new(Enum.map(atoms, &elem(&1, 1)) ++ literals)
  end

  defp literal_terms(_binary, 0), do: []

  defp literal_terms(<<size::32, term::binary-size(size), rest::binary>>, count),
    do: [:erlang.binary_to_term(term) | literal_terms(rest, count - 1)]

  defp atoms_in(term) when is_atom(term), do: [term]

  defp atoms_in(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.flat_map(&atoms_in/1)

  defp atoms_in([head | tail]), do: atoms_in(head) ++ atoms_in(tail)
  defp atoms_in(%{} = term), do: term |> Map.to_list() |> Enum.flat_map(&atoms_in/1)
  defp atoms_in(_term), do: []

  defp plant(file, text) do
    Code.compiler_options(ignore_module_conflict: true)
    Code.compile_string(text, file)
  end

  # The module a beam holds when it was compiled from a file under an
  # application's lib/ (lib/test/ among them), else nil.
  defp production(beam) do
    with {:ok, {module, [compile_info: info]}} <- :beam_lib.chunks(beam, [:compile_info]),
         source = info |> Keyword.get(:source, ~c"") |> to_string(),
         ["apps", _app, "lib" | _] <- source |> Path.relative_to(@root) |> Path.split() do
      module
    else
      _ -> nil
    end
  end
end
