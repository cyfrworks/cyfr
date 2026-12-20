# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ModelContractTest do
  @moduledoc """
  The model reagents' interface, `model:chat/chat@1.0.0`, at the platform:
  whatever a brain emits and answers within it, the runtime carries, Host
  masks and numbers, and Aqua turns into a correct turn.

  The brain is the chat fixture (`test_wasm/chat_fixture/`), laid as
  `r:local.openai`, which plays the script the person's message carries,
  run by the runtime over the wire as the soul's model. It reports what it
  was given as the last event on its run's stream, `fixture.report`
  (`Cyfr.Test.ChatFixture.report/2`). Every case is a turn a person
  sends (`Aqua.Runner.send_message/5`) on an athanor filled from a seed
  (`Sanctum.Provisioning.provision/2`), and is read where a person or
  another node could read it: the thread's topic, the executions topic and
  each execution's event stream (`Cyfr.Test.ChatFixture.observe!/2`), the
  rows, the retained payloads and the log. Nothing here attaches to the
  engine or reads a process of it.

  The fixture is laid in the mode a case names. Disclosed, the default
  here, binds the key as a disclosed entry the fixture reads, so a script
  can name it and the host's masking is what keeps it from a viewer.
  Attach (`@tag mode: :attach`) has the platform administrator share
  with everyone a key to a loopback upstream, which the person allows for
  the fixture's line: the fixture's step makes its request on the
  connection, CYFR attaches the key, and the key reaches the upstream and
  nothing else.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.ChatFixture
  import Prima.Test.Wait
  import ExUnit.CaptureLog

  alias Aqua.{Runner, Tape}
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.ChatFixture, as: Fixture
  alias Cyfr.Test.TwoServices

  @moduletag timeout: 180_000

  @canary "sk-canary-7f3a9c51e8b24d06"
  @redacted "[REDACTED]"
  @turn_ms 90_000
  @upstream_answer ~s({"id":"msg_upstream","content":"answered upstream"})
  @emit_budget 3000
  @settle_ms 10_000

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    mode = Map.get(tags, :mode, :disclosed)
    run_dir = Path.join(System.tmp_dir!(), "model_contract_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, arca: :seed_path, cyfr: :registry_url]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    seed =
      Fixture.lay_seed!(Path.join(run_dir, "seed"),
        mode: mode,
        limits: Map.get(tags, :limits, %{})
      )

    Application.put_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    Application.put_env(:arca, :seed_path, seed)
    # The seed names no published entry, and nothing may be dialled
    # but the attach-mode upstream.
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:19")

    on_exit(fn ->
      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    # The turns' work stops before the paths it runs under are restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    case mode do
      :disclosed ->
        ctx = Fixture.athanor!()

        on_exit(fn ->
          Prima.Test.Slots.clear_unreaped(
            Opus.Slots,
            Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
          )
        end)

        :ok = Fixture.bind_key!(ctx, @canary)
        {:ok, ctx: ctx}

      :attach ->
        # The key is shared with everyone and the person allows it for the
        # fixture's line; the wire is watched for what the runner sent.
        TwoServices.watch!()
        port = Fixture.upstream!(@upstream_answer)
        admin = Fixture.administrator!()
        share = Fixture.share_key!(admin, port, @canary, Map.get(tags, :caps, %{}))
        ctx = Fixture.athanor!()
        :ok = Fixture.allow_share!(ctx, share)

        on_exit(fn ->
          Prima.Test.Slots.clear_unreaped(
            Opus.Slots,
            Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
          )
        end)

        {:ok, ctx: ctx, port: port, admin: admin, share: share}
    end
  end

  test "the fixture's binary and sources are the ones its README records" do
    readme = File.read!(Fixture.readme_path())
    dir = Cyfr.Test.Guests.dir(:chat_fixture)

    for name <- ["src/lib.rs", "Cargo.lock", "chat_fixture.wasm"] do
      assert [_, recorded] =
               Regex.run(~r/^#{Regex.escape(name)}\s+(sha256:[0-9a-f]{64})$/m, readme)

      assert Prima.Digest.sha256(File.read!(Path.join(dir, name))) == recorded, name
    end
  end

  test "V1: a person's hello on a provisioned athanor completes, and the key shows nowhere",
       %{ctx: ctx} do
    played = play(ctx, "@aqua hello")

    assert %{status: "completed"} = played.turn
    assert [%{kind: "text", content: "The fixture answers."}] = agent_rows(played)

    assert [%{dispatch_state: "closed", outcome: "ok", child_execution_id: id}] =
             model_steps(played)

    assert {:ok, _row, request} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "input")

    assert request =~ "@aqua hello"

    assert {:ok, _row, result} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "result")

    assert result =~ "The fixture answers."

    # The scan finds what is there: the person's line in its row and in the
    # retained request.
    assert {:table, "messages", "content"} in Fixture.leaks("@aqua hello")
    assert {:term, :payloads} in Fixture.leaks("@aqua hello", payloads: payloads(ctx))
    assert [] = key_leaks(ctx, played)
  end

  test "text streamed in deltas reaches the thread in order, the held tail ahead of the row",
       %{ctx: ctx} do
    # The last delta ends in the first bytes of the bound key, which the
    # host holds back until the stream says no more is coming.
    deltas = ["Streaming ", "naïve ☕ text, ", "in order, ending ", key(0, 9)]
    whole = "Streaming naïve ☕ text, in order, ending " <> binary_part(@canary, 0, 9)

    played =
      play(ctx, [
        %{
          "emit" => Enum.map(deltas, &text/1) ++ [usage(tokens(7, 9)), stop("end_turn")],
          "answer" => answer([text_block(Enum.join(deltas))], "end_turn", tokens(7, 9))
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{kind: "text", content: ^whole} = row] = agent_rows(played)

    # The thread: every delta of the step in stream order, then the row.
    assert [%{child_execution_id: id, id: step_id}] = model_steps(played)
    {streamed, landed} = Enum.split_while(played.seen.thread, &(not match?({:message, ^row}, &1)))
    assert [{:message, ^row} | _] = landed
    thread_deltas = for {:delta, %{step_id: ^step_id} = delta} <- streamed, do: delta
    assert Enum.map_join(thread_deltas, & &1.text) == whole
    assert thread_deltas == Enum.sort_by(thread_deltas, & &1.seq)
    refute Enum.any?(landed, &match?({:delta, _}, &1))

    # The execution's stream: the text whole ahead of `stop`, numbered under
    # one durable event, and the terminal event after both.
    stream = Map.fetch!(played.seen.streams, id)
    emitted = emitted(stream)
    assert streamed_text(emitted) == whole
    # The tail the host held leaves ahead of `stop`; an event of another
    # kind, `usage` here, does not wait behind it.
    assert [%{"type" => "text.delta", "text" => "sk-canary"}, %{"type" => "stop"}] =
             Enum.take(emitted, -2)

    assert usage(tokens(7, 9)) in emitted

    # Every emit succeeded, and its success carries nothing: neither the
    # event's number nor whether the host held part of it back. The host
    # numbered each of the six events once.
    assert report(ctx, id)["emitted"] == List.duplicate("ok", 6)

    numbers =
      for %{type: "emit", sequence: sequence, data: data} <- stream,
          data["type"] != "fixture.report",
          do: sequence

    assert length(numbers) == 6 and numbers == Enum.uniq(numbers)
    # A subscriber hears the stream in the order it is numbered.
    assert stream == Enum.sort_by(stream, &{&1.durable, &1.delta || 0})
    assert for(%{type: "emit"} = e <- stream, do: e.origin) |> Enum.uniq() == ["guest"]
    assert %{type: "execution.completed"} = List.last(stream)

    # A viewer keeps the answer while it streams and the row once it lands.
    assert kept_text(streamed) == [whole]
    assert kept_text(played.seen.thread) == []
  end

  test "a brain that ends without stop still has its held tail flushed before the answer lands",
       %{ctx: ctx} do
    whole = "No stop follows " <> binary_part(@canary, 0, 12)

    played =
      play(ctx, [
        %{
          "emit" => [text("No stop follows "), text(key(0, 12))],
          "answer" =>
            answer([text_block("No stop follows " <> key(0, 12))], "end_turn", tokens(3, 4))
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{kind: "text", content: ^whole} = row] = agent_rows(played)
    assert [%{outcome: "ok", child_execution_id: id, id: step_id}] = model_steps(played)

    # Both emits succeeded, the held one too, and the close sent the tail.
    assert report(ctx, id)["emitted"] == ["ok", "ok"]

    stream = Map.fetch!(played.seen.streams, id)
    assert streamed_text(emitted(stream)) == whole
    refute Enum.any?(emitted(stream), &(&1["type"] == "stop"))
    assert %{type: "execution.completed"} = List.last(stream)

    {streamed, [{:message, ^row} | _]} =
      Enum.split_while(played.seen.thread, &(not match?({:message, ^row}, &1)))

    assert Enum.map_join(for({:delta, %{step_id: ^step_id} = d} <- streamed, do: d), & &1.text) ==
             whole
  end

  test "tool calls streamed in fragments become the proposed calls, run through the gate, and return to the next chat",
       %{ctx: ctx} do
    {:ok, _} = Aqua.Notes.keep(ctx, "brew", "naïve ☕ \"quoted\" back\\slash 😀 tab\there")

    # One call, then three beside each other; the arguments are JSON text cut
    # where a brain's provider may cut it: between the bytes of an escape,
    # between the halves of a surrogate pair, and around multi-byte
    # characters.
    search = %{"action" => "search", "query" => "naïve ☕ \"quoted\" back\\slash"}
    search_json = ~S({"action":"search","query":"naïve ☕ \"quoted\" back\\slash"})
    assert Jason.decode!(search_json) == search

    emoji = %{"action" => "search", "query" => "😀 tab\there"}
    # U+1F600 as JSON spells it outside the basic plane: a surrogate pair of
    # two escapes, cut between them below.
    high = "\\" <> "ud83d"
    low = "\\" <> "ude00"
    emoji_json = ~S({"action":"search","query":") <> high <> low <> ~S( tab\there"})
    assert Jason.decode!(emoji_json) == emoji

    list = %{"action" => "list", "limit" => 5}
    list_json = ~S({"action":"list","limit":5})
    status = %{"action" => "status"}
    status_json = ~S({"action":"status"})

    # After the brace; on either side of a two-byte and of a three-byte
    # character; inside `\"`; inside `\\`.
    one =
      fragments(search_json, [
        1,
        cut(search_json, "ïve", 0),
        cut(search_json, "ïve", 2),
        cut(search_json, "☕", 0),
        cut(search_json, "☕", 3),
        cut(search_json, ~S(\"q), 1),
        cut(search_json, ~S(\\s), 1)
      ])

    # Inside the first escape of the pair, and between the pair's escapes.
    [e1, e2, e3] = fragments(emoji_json, [cut(emoji_json, high, 3), cut(emoji_json, low, 0)])

    # An event is JSON text handed over as a WIT string, so a cut inside a
    # character's bytes is not something `emit` can be given.
    assert_raise ArgumentError, fn -> fragments(search_json, [cut(search_json, "☕", 1)]) end

    [l1, l2] = fragments(list_json, [cut(list_json, "limit", 2)])

    played =
      play(ctx, [
        %{
          "emit" =>
            [text("Looking."), call_start(0, "c1", "notes")] ++
              Enum.map(one, &call_delta(0, &1)) ++
              [call_end(0), usage(tokens(10, 5)), stop("tool_call")],
          "answer" =>
            answer(
              [text_block("Looking."), call_block("c1", "notes", search)],
              "tool_call",
              tokens(10, 5)
            )
        },
        %{
          "emit" => [
            call_start(0, "c2", "notes"),
            call_start(1, "c3", "notes"),
            call_delta(0, l1),
            call_delta(1, e1),
            call_start(2, "c4", "system"),
            call_delta(1, e2),
            call_delta(2, status_json),
            call_delta(0, l2),
            call_end(0),
            call_delta(1, e3),
            call_end(2),
            call_end(1),
            usage(tokens(20, 8)),
            stop("tool_call")
          ],
          "answer" =>
            answer(
              [
                call_block("c2", "notes", list),
                call_block("c3", "notes", emoji),
                call_block("c4", "system", status)
              ],
              "tool_call",
              tokens(20, 8)
            )
        },
        %{
          "emit" => [text("Done."), usage(tokens(30, 2)), stop("end_turn")],
          "answer" => answer([text_block("Done.")], "end_turn", tokens(30, 2))
        }
      ])

    assert %{status: "completed"} = played.turn

    assert [
             %{kind: "model", outcome: "ok"} = first,
             %{kind: "tool", tool: "notes", action: "search", outcome: "ok"} = c1,
             %{kind: "model", outcome: "ok"} = second,
             %{kind: "tool", tool: "notes", action: "list", outcome: "ok"} = c2,
             %{kind: "tool", tool: "notes", action: "search", outcome: "ok"} = c3,
             %{kind: "tool", tool: "system", action: "status", outcome: "ok"} = c4,
             %{kind: "model", outcome: "ok"} = third
           ] = played.steps

    # The proposed calls are the calls sent, argument for argument.
    for {step, id, name, arguments} <- [
          {c1, "c1", "notes", search},
          {c2, "c2", "notes", list},
          {c3, "c3", "notes", emoji},
          {c4, "c4", "system", status}
        ] do
      assert {:ok, %{kind: "tool_call"} = row} = Tape.message(ctx, step.message_id)

      assert %{"tool_call_id" => ^id, "name" => ^name, "arguments" => ^arguments} =
               Tape.payload(row)

      assert step.dispatch_state == "closed" and is_binary(step.result_message_id)
    end

    # The searches ran with those arguments: each found the note kept above.
    for step <- [c1, c3] do
      assert {:ok, %{kind: "tool_result", content: content}} =
               Tape.message(ctx, step.result_message_id)

      assert content =~ "brew"
    end

    # The stream carried each call's fragments in the guest's order, whole.
    first_stream = emitted(Map.fetch!(played.seen.streams, first.child_execution_id))
    assert streamed_text(first_stream) == "Looking."
    assert streamed_arguments(first_stream) == %{0 => search_json}

    assert Enum.find(first_stream, &(&1["type"] == "tool_call.start")) ==
             call_start(0, "c1", "notes")

    assert shape(first_stream) ==
             ~w(text.delta tool_call.start tool_call.delta tool_call.end usage stop)

    second_stream = emitted(Map.fetch!(played.seen.streams, second.child_execution_id))

    assert streamed_arguments(second_stream) == %{
             0 => list_json,
             1 => emoji_json,
             2 => status_json
           }

    assert for(%{"type" => "tool_call.start"} = e <- second_stream, do: {e["index"], e["id"]}) ==
             [{0, "c2"}, {1, "c3"}, {2, "c4"}]

    assert for(%{"type" => "tool_call.end"} = e <- second_stream, do: e["index"]) == [0, 2, 1]
    # Nothing a call streams reaches the thread as text.
    assert [] = for({:delta, %{step_id: id}} <- played.seen.thread, id == second.id, do: id)

    # The next chat was given the calls and their results, in the
    # interface's JSON form: a block is one case, a call's arguments are
    # their JSON text.
    assert %{"step" => 1, "received" => %{"messages" => messages}} =
             report(ctx, second.child_execution_id)

    assert [
             %{"role" => "user"},
             %{"role" => "assistant", "content" => said},
             %{"role" => "tool", "content" => [%{"tool-result" => result}]}
           ] =
             messages

    assert [
             %{"text" => "Looking."},
             %{"tool-call" => %{"id" => "c1", "name" => "notes", "arguments" => arguments}}
           ] =
             said

    assert Jason.decode!(arguments) == search

    {:ok, c1_result} = Tape.message(ctx, c1.result_message_id)

    assert %{"tool-call-id" => "c1", "name" => "notes", "is-error" => false} = result
    assert result["content"] == c1_result.content

    assert %{"step" => 2, "received" => %{"messages" => messages}} =
             report(ctx, third.child_execution_id)

    assert %{"role" => "tool", "content" => results} = List.last(messages)
    results = for %{"tool-result" => result} <- results, do: result
    # Reads run beside each other, so their results land as they finish.
    assert results |> Enum.map(& &1["tool-call-id"]) |> Enum.sort() == ["c2", "c3", "c4"]
    refute Enum.any?(results, & &1["is-error"])

    # Usage is counted once a step: the thread's totals are the answers'
    # sum. A step counts the four counts its answer carried.
    assert for(step <- [first, second, third], do: counted(step.usage)) ==
             [counts(10, 5), counts(20, 8), counts(30, 2)]

    assert [%{input: 10, output: 5}, %{input: 30, output: 13}, %{input: 60, output: 15}] =
             for({:usage, totals} <- played.seen.thread, do: totals)

    # A catalog call carries no charge: no reservation of the turn's runs
    # holds one.
    assert [] = turn_charges(ctx, played)

    # Each call passed the gate, which records it with a row of what it
    # was asked, completed when the call returns; `system.status` is
    # discovery, which is not recorded.
    gated = fn ->
      {:ok, rows} =
        Arca.CallLog.list(Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id), limit: 100)

      for %{tool: tool} = row <- rows, tool in ["notes", "system"], do: row
    end

    wait_until(
      fn -> Enum.count(gated.(), &(&1.status == "success")) == 3 end,
      @settle_ms,
      "the gate's rows of the three recorded calls to close"
    )

    assert gated.() |> Enum.map(&"#{&1.tool}.#{&1.action}") |> Enum.sort() ==
             ["notes.list", "notes.search", "notes.search"]

    assert Enum.all?(gated.(), &String.starts_with?(&1.id, "call_"))

    assert gated.()
           |> Enum.filter(&(&1.action == "search"))
           |> Enum.map(&Jason.decode!(&1.input)["query"])
           |> Enum.sort() == Enum.sort([search["query"], emoji["query"]])
  end

  test "the tools a brain is given are the gate's flat schemas", %{ctx: ctx} do
    played = play(ctx, "@aqua hello")
    assert [%{child_execution_id: id}] = model_steps(played)

    assert %{"received" => %{"model" => "chat-fixture", "tools" => tools, "system" => system}} =
             report(ctx, id)

    assert is_binary(system) and system != ""
    assert Enum.map(tools, & &1["name"]) == ["notes", "system", "ui"]

    # A tool's parameters cross as the JSON text of its schema.
    for %{"name" => name, "description" => description, "parameters" => parameters} = tool <-
          tools do
      assert map_size(tool) == 3
      assert is_binary(description) and description != ""
      schema = Jason.decode!(parameters)
      assert %{"type" => "object", "properties" => %{} = properties} = schema
      assert List.wrap(schema["required"]) -- Map.keys(properties) == []

      for combinator <- ~w(oneOf anyOf allOf not if then else $ref $defs),
          do:
            refute(Map.has_key?(schema, combinator), "#{name} carries a top-level #{combinator}")

      for {property, rendered} <- properties,
          do: assert(is_map_key(rendered, "type"), "#{name}.#{property} names no type")
    end

    # A catalog tool's schema is the one the gate derives for the actions the
    # soul is offered, and nothing it is not offered is named.
    for {name, actions} <- [{"notes", ~w(keep list read search)}, {"system", ~w(status)}] do
      {:ok, declared} = Sanctum.Catalog.get_tool(name)
      derived = Prima.Operation.restrict(declared, actions).input_schema
      given = Jason.decode!(Enum.find(tools, &(&1["name"] == name))["parameters"])

      assert given == Jason.decode!(Jason.encode!(derived))
      assert given["properties"]["action"]["enum"] == actions
      assert given["additionalProperties"] == false
    end
  end

  test "a write the soul is offered runs at once, and its result returns to the next chat",
       %{ctx: ctx} do
    keep = %{"action" => "keep", "name" => "kept", "content" => "from the fixture"}

    steps = [
      %{
        "emit" => [
          call_start(0, "k1", "notes"),
          call_delta(0, Jason.encode!(keep)),
          call_end(0),
          stop("tool_call")
        ],
        "answer" => answer([call_block("k1", "notes", keep)], "tool_call", tokens(4, 4))
      },
      %{
        "emit" => [text("Kept."), stop("end_turn")],
        "answer" => answer([text_block("Kept.")], "end_turn", tokens(6, 1))
      }
    ]

    played = play(ctx, steps)

    assert %{status: "completed"} = played.turn

    assert [
             %{kind: "model", outcome: "ok"},
             %{action: "keep", dispatch_state: "closed", outcome: "ok"},
             %{kind: "model", outcome: "ok"} = last
           ] = played.steps

    assert {:ok, %{content: "from the fixture"}} = Aqua.Notes.read(ctx, "kept")
    assert %{kind: "text", content: "Kept."} = List.last(agent_rows(played))

    assert %{"step" => 1, "received" => %{"messages" => messages}} =
             report(ctx, last.child_execution_id)

    assert %{
             "role" => "tool",
             "content" => [%{"tool-result" => %{"tool-call-id" => "k1", "is-error" => false}}]
           } = List.last(messages)
  end

  test "a bound key split across two text deltas and across two argument fragments shows nowhere",
       %{ctx: ctx} do
    query = %{"action" => "search", "query" => key()}
    masked_query = %{"action" => "search", "query" => @redacted}
    masked_json = ~s({"action":"search","query":"#{@redacted}"})

    steps = [
      %{
        "emit" => [
          text("The key is " <> key(0, 6)),
          # Another stream's events between the halves change nothing.
          call_start(0, "m1", "notes"),
          call_delta(0, ~s({"action":"search","query":") <> key(0, 11)),
          text(key(6) <> ", whole."),
          call_delta(0, key(11) <> ~s("})),
          call_end(0),
          usage(tokens(5, 5)),
          stop("tool_call")
        ],
        "answer" =>
          answer(
            [text_block("The key is " <> key() <> ", whole."), call_block("m1", "notes", query)],
            "tool_call",
            tokens(5, 5)
          )
      },
      %{
        # And across three, the middle one nothing but key.
        "emit" => [
          text("Said " <> key(0, 5)),
          text(key(5, 13)),
          text(key(13) <> "."),
          stop("end_turn")
        ],
        "answer" => answer([text_block("Said " <> key() <> ".")], "end_turn", tokens(8, 3))
      }
    ]

    played = play(ctx, steps)

    # The turn completes on the masked text and the masked call.
    assert %{status: "completed"} = played.turn

    assert [
             %{outcome: "ok"} = first,
             %{kind: "tool", outcome: "ok"} = call,
             %{outcome: "ok"} = second
           ] = played.steps

    assert {:ok, row} = Tape.message(ctx, call.message_id)
    assert %{"arguments" => ^masked_query} = Tape.payload(row)

    assert ["The key is #{@redacted}, whole.", "Said #{@redacted}."] ==
             for(%{kind: "text", content: content} <- agent_rows(played), do: content)

    first_stream = emitted(Map.fetch!(played.seen.streams, first.child_execution_id))
    assert streamed_text(first_stream) == "The key is #{@redacted}, whole."
    assert streamed_arguments(first_stream) == %{0 => masked_json}
    second_stream = emitted(Map.fetch!(played.seen.streams, second.child_execution_id))
    assert streamed_text(second_stream) == "Said #{@redacted}."

    # The next chat is given the masked text and the masked call, as the rows
    # hold them.
    assert %{"received" => %{"messages" => messages}} = report(ctx, second.child_execution_id)

    assert [_person, %{"role" => "assistant", "content" => [said, called]}, %{"role" => "tool"}] =
             messages

    assert said == text_block("The key is #{@redacted}, whole.")
    assert %{"tool-call" => %{"id" => "m1", "arguments" => arguments}} = called
    assert Jason.decode!(arguments) == masked_query

    assert [] = key_leaks(ctx, played)
  end

  test "every stop reason the interface names ends its step ok, and a turn with no calls ends",
       %{ctx: ctx} do
    for reason <- ~w(end_turn max_tokens content_filter other) do
      said = "Stopped by #{reason}."

      played =
        play(ctx, [
          %{
            "emit" => [text(said), usage(tokens(2, 3)), stop(reason)],
            "answer" => answer([text_block(said)], reason, tokens(2, 3))
          }
        ])

      assert %{status: "completed"} = played.turn, reason

      assert [%{dispatch_state: "closed", outcome: "ok", child_execution_id: id} = step] =
               played.steps

      assert [%{kind: "text", content: ^said}] = agent_rows(played)
      assert List.last(emitted(Map.fetch!(played.seen.streams, id))) == stop(reason)
      assert counted(step.usage) == counts(2, 3)
      assert {:turn_finished, %{status: "completed"}} in played.seen.thread
    end
  end

  test "a brain's decline, streamed and answered, fails the turn, withdraws what streamed, and leaves the thread usable",
       %{ctx: ctx} do
    said_no = declined("provider-error", "the provider said no")

    played =
      play(ctx, [
        %{
          "emit" => [text("Half an ans" <> key(0, 4)), said_no],
          "decline" => decline("provider-error", "the provider said no")
        }
      ])

    assert %{status: "failed", error: "Aqua could not answer: the provider said no"} =
             played.turn

    assert [
             %{
               dispatch_state: "closed",
               outcome: "error",
               error: "the provider said no",
               id: step_id,
               child_execution_id: id
             }
           ] = played.steps

    # The held tail goes out ahead of the decline, and the stream ends there.
    emitted = emitted(Map.fetch!(played.seen.streams, id))
    assert streamed_text(emitted) == "Half an ans" <> binary_part(@canary, 0, 4)
    assert List.last(emitted) == said_no

    # What streamed is withdrawn, and the person is told why.
    assert [%{step_id: ^step_id}] =
             for({:delta_abandoned, marker} <- played.seen.thread, do: marker)

    assert kept_text(played.seen.thread) == []
    assert [] = agent_rows(played)

    assert Enum.any?(
             played.rows,
             &(&1.content =~ "Aqua could not answer: the provider said no")
           )

    assert Enum.any?(played.seen.thread, &match?({:turn_finished, %{status: _}}, &1))

    # The thread takes the next turn, which a script of its own plays.
    again = play(ctx, back(), played.thread)
    assert %{status: "completed"} = again.turn
    assert %{kind: "text", content: "Back."} = List.last(agent_rows(again))
  end

  test "an answer that contradicts what streamed is the answer kept", %{ctx: ctx} do
    played =
      play(ctx, [
        %{
          "emit" => [
            text("A draft that streamed."),
            call_start(0, "x1", "notes"),
            call_delta(0, ~S({"action":"list"})),
            call_end(0),
            usage(tokens(100, 100)),
            stop("tool_call")
          ],
          "answer" => answer([text_block("The answer given.")], "end_turn", tokens(1, 2))
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{kind: "model", outcome: "ok"} = step] = played.steps
    assert [%{kind: "text", content: "The answer given."}] = agent_rows(played)
    assert counted(step.usage) == counts(1, 2)
    assert [%{input: 1, output: 2}] = for({:usage, totals} <- played.seen.thread, do: totals)

    # A viewer who kept the draft is left with the row alone.
    {streamed, [{:message, _row} | _]} =
      Enum.split_while(
        played.seen.thread,
        &(not match?({:message, %{content: "The answer given."}}, &1))
      )

    assert kept_text(streamed) == ["A draft that streamed."]
    assert kept_text(played.seen.thread) == []
  end

  test "a trap ends the step with the engine's error and fails the turn", %{ctx: ctx} do
    played =
      play(ctx, [%{"emit" => [text("About to tr" <> key(0, 5))], "then" => "trap"}])

    assert %{status: "failed"} = played.turn

    assert [
             %{
               dispatch_state: "closed",
               outcome: "error",
               error: error,
               id: step_id,
               child_execution_id: id
             }
           ] = played.steps

    # The error is the trap, never the reagent's interface, and nothing of
    # the call's arguments, the whole request: none of it is the run's
    # error, which the rows below, the thread and the log all carry.
    assert error =~ ~r/^Reagent call failed for .*wasm trap/
    refute error =~ "Ensure the component exports"
    assert %{status: "failed", error_message: ^error} = Arca.Repo.get!(Arca.Schemas.Execution, id)
    assert %{error: turn_error} = played.turn
    told = Enum.find(played.rows, &(&1.content =~ "The model could not be reached"))
    assert %{author: "system"} = told
    failed = Enum.find(Map.fetch!(played.seen.streams, id), &(&1.type == "execution.failed"))

    request = ["play the script", "chat-fixture", "You answer the person"]

    for said <- [error, turn_error, told.content, inspect(failed.data)],
        part <- request ++ ["GenServer", "#PID"],
        do: refute(said =~ part)

    # The log carries nothing of the request: the runner logs ids and
    # kinds, never a trap's words, which the step's error and the row
    # carry; the queries' own lines carry the person's line as the row it
    # is.
    said_of_it = logged(played.log, ["warning", "error"])
    for part <- request, do: refute(said_of_it =~ part)

    # The log was captured whole and carries the request where the
    # queries do, at debug, so its absence above is the levels', not a
    # capture's that saw nothing.
    for part <- request, do: assert(logged(played.log, ["debug"]) =~ part)

    # The close still sent the tail the guest left held.
    stream = Map.fetch!(played.seen.streams, id)
    assert streamed_text(emitted(stream)) == "About to tr" <> binary_part(@canary, 0, 5)
    assert %{type: "execution.failed"} = List.last(stream)

    assert [%{step_id: ^step_id}] =
             for({:delta_abandoned, marker} <- played.seen.thread, do: marker)

    assert Enum.any?(played.seen.thread, &match?({:turn_finished, %{status: _}}, &1))

    # The turn's runs ended with it: the call that trapped failed, and its
    # brain's describe, when one ran, completed.
    runs = turn_runs(ctx, played)
    assert %{status: "failed"} = Enum.find(runs, &(&1.id == id))
    assert Enum.all?(runs, &(&1.status in ["completed", "failed"]))

    assert [] = key_leaks(ctx, played)

    # The thread takes the next turn, which a script of its own plays.
    again = play(ctx, back(), played.thread)
    assert %{status: "completed"} = again.turn
    assert %{kind: "text", content: "Back."} = List.last(agent_rows(again))
  end

  @tag limits: %{"timeout" => "3s"}
  test "a brain that runs past its deadline is stopped, and the turn fails", %{ctx: ctx} do
    played =
      play(ctx, [
        %{
          "emit" => [text("Thinking")],
          "sleep_ms" => 8_000,
          "answer" => answer([], "end_turn", %{})
        }
      ])

    assert %{status: "failed"} = played.turn

    assert [%{dispatch_state: "closed", outcome: "error", error: error, child_execution_id: id}] =
             played.steps

    assert error =~ ~r/^Execution timeout after \d+ms$/
    # Killed at its budget, its native work possibly still running: what
    # the run did is not known.
    assert %{status: "failed", error_message: ^error, error_class: "uncertain"} =
             Arca.Repo.get!(Arca.Schemas.Execution, id)

    assert %{type: "execution.failed"} = List.last(Map.fetch!(played.seen.streams, id))
    assert [] = agent_rows(played)
    assert {:turn_finished, %{status: "failed"}} in played.seen.thread

    # The stopped guest's native work may still run: the run is noted
    # against the athanor's slot.
    assert Map.get(
             Prima.Slots.status(Opus.Slots).unreaped,
             Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
             0
           ) == 1
  end

  test "an event over the size bound is refused to the guest, and the run goes on", %{ctx: ctx} do
    played =
      play(ctx, [
        %{
          "emit" => [
            text("Before. "),
            text(fill("x", 1_100_000)),
            text("After."),
            stop("end_turn")
          ],
          "answer" => answer([text_block("Before. After.")], "end_turn", tokens(1, 1))
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{outcome: "ok", child_execution_id: id}] = played.steps

    # Past the node's max_request_size, the event is refused before it is
    # sent.
    assert [
             "ok",
             %{"err" => %{"refused" => %{"kind" => "request_too_large"}}},
             "ok",
             "ok"
           ] =
             report(ctx, id)["emitted"]

    assert streamed_text(emitted(Map.fetch!(played.seen.streams, id))) == "Before. After."
    assert [%{kind: "text", content: "Before. After."}] = agent_rows(played)
  end

  test "an emit past the execution's budget is refused to the guest, and the run goes on", %{
    ctx: ctx
  } do
    # The budget spent, the report cannot be emitted either: the step
    # answers it as its text.
    played =
      play(ctx, [
        %{
          "emit" => [repeat(@emit_budget + 1, text(".")), stop("end_turn")],
          "report" => "answer"
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{outcome: "ok", child_execution_id: id}] = played.steps
    report = report(ctx, id)

    assert [
             %{
               "repeat" => 3001,
               "accepted" => @emit_budget,
               "refused" => 1,
               "first_refusal" => refusal
             },
             %{"err" => %{"refused" => %{"kind" => "resource_limit"}}}
           ] = report["emitted"]

    assert %{"refused" => %{"kind" => "resource_limit", "message" => message}} = refusal
    assert message =~ "rate limit"

    emitted = emitted(Map.fetch!(played.seen.streams, id))
    assert length(emitted) == @emit_budget
    assert [%{kind: "text", content: said}] = agent_rows(played)
    assert Jason.decode!(said) == report
  end

  # ---------------------------------------------------------------------------
  # Attached
  # ---------------------------------------------------------------------------

  @tag mode: :attach
  test "the administrator's share drives a streamed model turn without exposing its value", %{
    ctx: ctx,
    port: port,
    admin: admin,
    share: share
  } do
    # The person's standing answer for the fixture's line names the
    # administrator's share.
    assert [%{share_id: allowed, vault_entry_id: nil}] = fixture_answers(ctx)
    assert allowed == share.id

    body = ~s({"model":"chat-fixture","messages":[{"role":"user","content":"hello"}]})
    deltas = ["Attached, ", "then ", "streamed."]
    whole = Enum.join(deltas)

    played =
      play(ctx, [
        %{
          "attached_request" => attached_request(port, "/v1/messages", body),
          "emit" => Enum.map(deltas, &text/1) ++ [usage(tokens(6, 3)), stop("end_turn")],
          "answer" => answer([text_block(whole)], "end_turn", tokens(6, 3))
        }
      ])

    assert %{status: "completed"} = played.turn
    assert [%{kind: "text", content: ^whole} = row] = agent_rows(played)
    assert [%{outcome: "ok", child_execution_id: id, id: step_id}] = model_steps(played)

    # The upstream received the request the fixture named, with the key
    # CYFR attached; one use is counted against the share.
    sent = Fixture.upstream_request!()
    assert %{method: "POST", path: "/v1/messages", body: ^body} = sent
    assert for({"x-api-key", value} <- sent.headers, do: value) == [@canary]
    assert used(admin, share) == 1

    # The request as the guest built it named the connection and carried no
    # credential, and the fixture was handed the upstream's answer.
    assert [%{args: %{"connection" => "api_key", "headers" => headers}}] =
             TwoServices.calls(:attached_fetch, id)

    refute Enum.any?(headers, fn [name, value] ->
             Prima.Network.credential_header?(name) or String.contains?(value, @canary)
           end)

    assert %{"attached" => %{"status" => 200, "body" => @upstream_answer}} = report(ctx, id)

    # The stream reached the thread and the execution's subscribers in
    # order, ahead of the row.
    {streamed, [{:message, ^row} | _]} =
      Enum.split_while(played.seen.thread, &(not match?({:message, ^row}, &1)))

    assert Enum.map_join(for({:delta, %{step_id: ^step_id} = d} <- streamed, do: d), & &1.text) ==
             whole

    assert streamed_text(emitted(Map.fetch!(played.seen.streams, id))) == whole

    # The value shows nowhere but at the upstream: no row, file, payload,
    # thing a viewer saw, log line or call across the runner's wire.
    assert [] = key_leaks(ctx, played) ++ Fixture.leaks(@canary, wire: TwoServices.calls())
    assert {:term, :upstream} in Fixture.leaks(@canary, upstream: sent)
  end

  @tag mode: :attach, caps: %{person_daily: 1}
  test "a share's cap and its revoke refuse the next model request", %{
    ctx: ctx,
    port: port,
    admin: admin,
    share: share
  } do
    assert %{status: "completed"} = play(ctx, attached_step(port, "Within the cap.")).turn
    assert Fixture.upstream_request!().path == "/v1/messages"
    assert used(admin, share) == 1

    # The person's day cap is spent: the next request is refused before the
    # upstream, and the step fails with the refusal.
    capped = Prima.Refusal.message(:connection_cap)
    played = play(ctx, attached_step(port, "Past the cap."))
    ended = "Aqua could not answer: " <> capped
    assert %{status: "failed", error: ^ended} = played.turn
    assert [%{outcome: "error", error: ^capped, child_execution_id: id}] = model_steps(played)
    assert [%{args: %{"connection" => "api_key"}}] = TwoServices.calls(:attached_fetch, id)
    refute_received {Fixture, :upstream, _request}
    assert used(admin, share) == 1

    # Raised, the cap admits the next request; revoked, the share admits
    # none, and the model is not reached.
    assert {:ok, :changed} =
             Sanctum.Shares.set_caps(admin, %{share_id: share.id, person_daily: 10})

    assert %{status: "completed"} = play(ctx, attached_step(port, "Raised.")).turn
    assert Fixture.upstream_request!().path == "/v1/messages"
    assert used(admin, share) == 2

    assert {:ok, _revoked} =
             Sanctum.Shares.revoke(admin, share.id, Map.take(share, [:audience, :thread_id]))

    played = play(ctx, attached_step(port, "Revoked."))
    # Revoked, the share fits the fixture's need no more, and the person
    # has no entry of their own that does: the turn says the brain has no
    # key before the model runs.
    no_key = Prima.Refusal.message({:crew_unready, "fixture", :no_key})
    assert %{status: "failed", error: ^no_key} = played.turn
    assert [] = agent_rows(played)
    refute_received {Fixture, :upstream, _request}
    assert used(admin, share) == 2
    assert [] = key_leaks(ctx, played) ++ Fixture.leaks(@canary, wire: TwoServices.calls())
  end

  # ---------------------------------------------------------------------------
  # Driving
  # ---------------------------------------------------------------------------

  # A person sends the script of `steps` (or the line `text`) on a thread of
  # its own, or on `thread`, and the turn is followed until it finishes.
  # Answers what is then true: the turn, its steps, the thread's rows, what
  # a viewer saw and the log.
  defp play(ctx, steps_or_text, thread \\ nil)

  defp play(ctx, steps, thread) when is_list(steps), do: play(ctx, message(steps), thread)

  defp play(ctx, text, thread) when is_binary(text) do
    thread = thread || elem({:ok, _} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx)), 1)

    # The thread's runner has let its last turn go, so this line opens a
    # turn of its own and steers none.
    wait_until(
      fn -> match?(%{running: false}, Runner.state(ctx.instance, thread.id, ctx.athanor_id)) end,
      @settle_ms,
      "the thread's runner to be idle"
    )

    observer = Fixture.observe!(ctx, thread.id)
    # One subscription, and nothing an earlier turn of the thread left.
    actor = Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id)
    :ok = Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.thread(actor, thread.id))
    drain_thread()
    :ok = Runner.subscribe(ctx.instance, thread.id, ctx.athanor_id)

    # The person sends from the console, whose context carries the origin
    # `interactive`, which the turn's row stores.
    sender = %{ctx | origin: :interactive}

    {turn_id, log} =
      with_every_log(fn ->
        assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
                 Runner.send_message(sender, thread.id, text, :no_chat, [])

        await_turn(turn_id)
        turn_id
      end)

    settled(ctx, %{thread: thread, observer: observer, turn_id: turn_id, log: log})
  end

  defp settled(ctx, %{thread: thread, observer: observer, turn_id: turn_id} = played) do
    TwoServices.settled!()
    {:ok, turn} = Tape.turn(ctx, turn_id)
    {:ok, steps} = Tape.steps(ctx, turn)

    Map.merge(played, %{
      turn: turn,
      steps: steps,
      rows: Threads.messages(Sanctum.Context.actor(ctx), thread.id),
      seen: await_seen(observer, steps)
    })
  end

  # The viewer hears the thread and the streams beside this process, not
  # through it: what it saw is read once it holds the turn's end and the
  # terminal event of every model step that closed.
  defp await_seen(observer, steps) do
    closed =
      for %{kind: "model", dispatch_state: "closed", child_execution_id: id} <- steps, do: id

    wait_until(
      fn ->
        seen = Fixture.seen(observer)

        Enum.any?(seen.thread, &match?({:turn_finished, %{status: _}}, &1)) and
          Enum.all?(closed, fn id ->
            seen.streams
            |> Map.get(id, [])
            |> Enum.any?(&(&1.type in Arca.ExecutionEvents.terminal_types()))
          end)
      end,
      @settle_ms,
      "the viewer to hear the turn's end"
    )

    Fixture.seen(observer)
  end

  # The log a turn writes at every level, debug included: the suite's level
  # is raised for the turn and put back, which a sync test may do.
  defp with_every_log(fun) do
    level = Logger.level()

    with_log(fn ->
      Logger.configure(level: :debug)

      try do
        fun.()
      after
        Logger.configure(level: level)
      end
    end)
  end

  # The entries of a captured log written at one of `levels`, whole: an
  # entry runs from its timestamp to the next entry's.
  defp logged(log, levels) do
    ~r/^(?=\d\d:\d\d:\d\d\.\d{3} )/m
    |> Regex.split(log)
    |> Enum.filter(fn entry -> Enum.any?(levels, &(entry =~ "[#{&1}]")) end)
    |> Enum.join()
  end

  # The turn's end is announced on the thread's topic, past every other
  # event of the turn.
  defp await_turn(turn_id) do
    receive do
      %ThreadEvent{kind: :turn_finished} -> :ok
      %ThreadEvent{} -> await_turn(turn_id)
    after
      @turn_ms -> flunk("the turn #{turn_id} did not finish")
    end
  end

  defp drain_thread do
    receive do
      %ThreadEvent{} -> drain_thread()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  defp model_steps(played), do: Enum.filter(played.steps, &(&1.kind == "model"))

  # A model step's usage is counted as a program's start step's is: one
  # result, by the model the brain says answered, all of it counted.
  defp counted(usage) when is_binary(usage), do: counted(Jason.decode!(usage))

  defp counted(usage) do
    assert %{"models" => models, "results" => 1, "partial" => 0, "unknown" => 0} = usage

    [{model, counts}] = Map.to_list(models)
    # The model the brain says answered.
    assert model == "chat-fixture"
    counts
  end

  # The four counts a step keeps of an answer that carried `input` and
  # `output` tokens and no cache counts, as Prima.Model's grammar spells
  # them.
  defp counts(input, output),
    do: %{
      "input_tokens" => input,
      "output_tokens" => output,
      "cache_read_tokens" => 0,
      "cache_write_tokens" => 0
    }

  defp agent_rows(played) do
    agent = Arca.Schemas.Message.agent_author()
    for %{author: ^agent, kind: kind} = row <- played.rows, kind in ["text", "tool_call"], do: row
  end

  # The turn's runs: each a root that names the turn (`executions.turn_id`).
  defp turn_runs(ctx, played) do
    import Ecto.Query, only: [from: 2]

    Arca.Repo.all(
      from(e in Arca.Schemas.Execution,
        where: e.athanor_id == ^ctx.athanor_id and e.turn_id == ^played.turn.id,
        order_by: [asc: e.started_at, asc: e.id]
      )
    )
  end

  # Every charge on a reservation of the turn's runs.
  defp turn_charges(ctx, played) do
    import Ecto.Query, only: [from: 2]

    runs = for run <- turn_runs(ctx, played), do: run.id

    Arca.Repo.all(
      from(c in Arca.Schemas.BudgetCharge,
        join: r in Arca.Schemas.BudgetReservation,
        on: r.id == c.reservation_id and r.athanor_id == c.athanor_id,
        where: c.athanor_id == ^ctx.athanor_id and r.root_execution_id in ^runs
      )
    )
  end

  defp streamed_text(emitted),
    do: Enum.map_join(for(%{"type" => "text.delta"} = e <- emitted, do: e), & &1["text"])

  defp streamed_arguments(emitted) do
    for(%{"type" => "tool_call.delta"} = e <- emitted, do: e)
    |> Enum.group_by(& &1["index"], & &1["arguments"])
    |> Map.new(fn {index, fragments} -> {index, Enum.join(fragments)} end)
  end

  # The event types of a stream, runs of one type as one.
  defp shape(emitted), do: emitted |> Enum.map(& &1["type"]) |> Enum.dedup()

  # What a viewer of the thread keeps of the streamed answers (`Aqua.Loop.Stream`).
  defp kept_text(events) do
    events
    |> Enum.reduce(Aqua.Loop.Stream.new(), fn
      {:turn_fence, %{fence: fence}}, kept -> Aqua.Loop.Stream.advance(kept, fence)
      {:delta, delta}, kept -> Aqua.Loop.Stream.add(kept, delta)
      {:delta_abandoned, marker}, kept -> Aqua.Loop.Stream.abandoned(kept, marker)
      {:message, row}, kept -> Aqua.Loop.Stream.landed(kept, row)
      _event, kept -> kept
    end)
    |> Aqua.Loop.Stream.texts()
    |> Enum.map(& &1.text)
  end

  # A one-step attach-mode script: the attached request to the upstream,
  # then `said` streamed and answered.
  defp attached_step(port, said) do
    [
      %{
        "attached_request" => attached_request(port, "/v1/messages", ~s({"said":"#{said}"})),
        "emit" => [text(said), stop("end_turn")],
        "answer" => answer([text_block(said)], "end_turn", tokens(1, 1))
      }
    ]
  end

  # The person's standing answers for the fixture's lines.
  defp fixture_answers(ctx) do
    {:ok, %{answers: answers}} = Sanctum.Questions.answers(ctx, "local", "openai")
    answers
  end

  # The uses counted against the administrator's share today, as its
  # owner reads them.
  defp used(admin, share) do
    {:ok, %{totals: totals}} =
      Arca.ShareUsage.usage(Sanctum.Context.actor(admin), share.id, 1)

    Enum.sum(Enum.map(totals, & &1.count))
  end

  # A one-step script that answers "Back.".
  defp back do
    [
      %{
        "emit" => [text("Back."), stop("end_turn")],
        "answer" => answer([text_block("Back.")], "end_turn", tokens(1, 1))
      }
    ]
  end

  # The byte offset `plus` bytes into the first `pattern` of `text`.
  defp cut(text, pattern, plus) do
    {at, _length} = :binary.match(text, pattern)
    at + plus
  end

  # Every retained payload of the athanor's executions, read as a person's
  # read of an execution reads them.
  defp payloads(ctx) do
    import Ecto.Query, only: [from: 2]

    ids =
      Arca.Repo.all(
        from(e in Arca.Schemas.Execution, where: e.athanor_id == ^ctx.athanor_id, select: e.id)
      )

    for id <- ids,
        kind <- ["input", "result"],
        {:ok, _row, bytes} <- [Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, kind)] do
      {id, kind, bytes}
    end
  end

  # Where the bound key shows: any column of any table, any file under the
  # base path, any retained payload, anything a viewer saw, the log.
  defp key_leaks(ctx, played) do
    Fixture.leaks(@canary, payloads: payloads(ctx), seen: played.seen, log: played.log)
  end
end
