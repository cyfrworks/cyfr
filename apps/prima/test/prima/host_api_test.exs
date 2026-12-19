# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.HostAPITest do
  @moduledoc """
  A field name a `secret_get` asks for is the guest's, so the contract
  bounds it: 1 to 256 bytes of UTF-8 without a control character, which
  the runner sends and CYFR records, and nothing else.

  Every host call of `tests/fixtures/host_api.json` reproduces from its
  fields and the vector keys: its sealed body, its header over the sealed
  bytes and its sealed answer, and it verifies at the vector standing; a
  call that may be refused `lost` may be refused `ended`, sealed for
  `complete` and `fail` as their answers are. Each
  header a listener refuses before the body is refused with its error, in
  `Prima.WorkerAuth`'s order; the report verifies under its service's
  dispatch key and names its member, and carries the memory limit its
  runner was ended at as one of three words, any other refused; a report
  of events verifies the same way, names no member and reads whole, a
  record off the runner's roster refusing the batch; a retried call is the same body under
  a fresh header; a child is admitted with the call document of its
  `function` and `args`, whose bytes its assignment's `input_digest` signs;
  a child's `connection` is an optional member of its
  `admit_child` args naming a vault entry, a name that is none of the
  person's own entries is refused `connection_not_granted` and one of
  them admitted, a revoked one's included, and a key repeated naming another connection is refused
  `invalid_request`; every `egress_pin` case's args and answer read through
  `Prima.PinnedTarget`, each naming its number; and a guarded call names
  one number on every decision, its retry and repeat and the keeper's
  recheck, and is refused by it as `asked`, `line_denied`, `spent` or
  `call_mismatch`, an attached fetch's repeat keeping its number under a
  fresh `call_id`.

  Every `egress_policy` case reproduces and reads the same way, and its
  answer is the policy's: pinned only for a host its `domains` match
  (`Prima.Network.domain_allowed?/2`) and, for a redirect, a URL with the
  origin of the pin it follows (`Prima.Network.same_origin?/2`).

  The `attached_fetch` call reads as a `Prima.AttachedRequest`, carries no
  single answer and is refused only by sealed guest errors and refusals by
  its number naming its call id; every frame case reads frame by frame to its expected frames
  and refusal; and an `egress_pin` naming the purpose CYFR alone takes is
  refused `malformed`.
  """

  use ExUnit.Case, async: true

  alias Prima.{
    AttachedRequest,
    HostAPI,
    Network,
    PinnedTarget,
    Refusal,
    RunnerRelay,
    WorkerAuth,
    WorkerWire
  }

  @vectors Path.expand("../../../../tests/fixtures/host_api.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @call_fields ~w(athanor_id execution_id attempt fence generation service boot runner member ts nonce)a
  @dispatch_fields ~w(service boot ts nonce)a

  # The refusals of an attached request beside the credential ones
  # (`t:Prima.HostAPI.attached_refusal/0`): a request that does not read,
  # an egress refusal a guest's own fetch would get, its rate and its size.
  @attached_guest_types ~w(invalid_request method_blocked scheme_blocked domain_blocked
                           private_ip_blocked dns_error rate_limited request_too_large)

  defp unhex(text), do: Base.decode16!(text, case: :lower)

  defp root, do: Base.decode16!(@vectors["keys"]["root_hex"], case: :lower)
  defp atoms(wire, names), do: Map.new(names, &{&1, Map.fetch!(wire, Atom.to_string(&1))})
  defp standing(wire), do: %{generation: wire["generation"], member: wire["member"]}

  defp keys!(fields) do
    {:ok, keys} = WorkerAuth.attempt_keys(root(), fields)
    keys
  end

  defp dispatch_key do
    {:ok, worker_key} = WorkerAuth.worker_key(root(), @vectors["report"]["fields"]["service"])
    WorkerAuth.dispatch_key(worker_key)
  end

  # A call reproduces from its fields and verifies at the vector standing,
  # header first and then over its body; its answer, where it has one,
  # opens as its own.
  defp reproduces(call) do
    fields = atoms(call["fields"], @call_fields)
    keys = keys!(fields)
    body_iv = Base.decode16!(call["body_iv_hex"], case: :lower)

    assert {:ok, call["body_sealed"]} ==
             WorkerAuth.seal_call(keys.seal, :body, fields, call["body"], body_iv)

    assert {:ok, call["header"]} ==
             WorkerAuth.host_call_header(keys.call, fields, call["body_sealed"])

    standing = standing(@vectors["standing"])

    assert {:ok, ^fields, hash} =
             WorkerAuth.verify_host_call_header(root(), call["header"], fields.ts, standing)

    assert :ok = WorkerAuth.verify_body(hash, call["body_sealed"])
    assert {:ok, body} = WorkerAuth.open_call(keys.seal, :body, fields, call["body_sealed"])
    assert body == call["body"]

    {:ok, callback, args} = WorkerWire.read_request_body(HostAPI, Jason.decode!(body))
    assert Atom.to_string(callback) == call["callback"]
    {fields, args, answer_of_call(call, keys, fields)}
  end

  defp answer_of_call(%{"answer" => _} = call, keys, fields),
    do: sealed_answer(call, keys, fields) |> Jason.decode!() |> WorkerWire.read_answer()

  defp answer_of_call(_call, _keys, _fields), do: nil

  # An answer reproduces from its iv, opens as its call's answer and as
  # nothing else.
  defp sealed_answer(answer, keys, fields) do
    iv = Base.decode16!(answer["answer_iv_hex"], case: :lower)

    assert {:ok, answer["answer_sealed"]} ==
             WorkerAuth.seal_call(keys.seal, :answer, fields, answer["answer"], iv)

    assert {:ok, opened} =
             WorkerAuth.open_call(keys.seal, :answer, fields, answer["answer_sealed"])

    assert opened == answer["answer"]

    assert {:error, :unsealable} =
             WorkerAuth.open_call(keys.seal, :body, fields, answer["answer_sealed"])

    opened
  end

  describe "the host API vectors" do
    test "name every callback's route, retry class and timeout, the bounds and the window" do
      names = Enum.map(HostAPI.callbacks(), &Atom.to_string/1)

      assert Enum.sort(Map.keys(@vectors["routes"])) == Enum.sort(names)

      for callback <- HostAPI.callbacks(), name = Atom.to_string(callback) do
        assert @vectors["routes"][name] == WorkerWire.host_route(callback)
        assert @vectors["retries"][name] == Atom.to_string(HostAPI.retry(callback))
        assert @vectors["timeouts_ms"][name] == HostAPI.request_timeout_ms(callback)
      end

      assert @vectors["max_body_bytes"] == HostAPI.max_body_bytes()
      assert @vectors["max_answer_bytes"] == HostAPI.max_answer_bytes()
      assert @vectors["max_report_events"] == HostAPI.max_report_events()
      assert @vectors["window_ms"] == WorkerAuth.window_ms()
    end

    test "a close's uncertain posts name the vector's operations, and read whole or not at all" do
      assert @vectors["uncertain_ops"] == HostAPI.uncertain_ops()

      for %{"callback" => op, "body" => body} <- @vectors["calls"], op in ["complete", "fail"] do
        %{"args" => %{"outcome" => %{"uncertain" => posts}}} = Jason.decode!(body)

        assert HostAPI.read_uncertain(posts) ==
                 {:ok, Enum.map(posts, &%{op: &1["op"], key: &1["key"]})},
               op
      end

      post = %{"op" => "storage", "key" => "n_storage"}

      for refused <- [
            %{"posts" => [post]},
            [Map.put(post, "op", "complete")],
            [Map.put(post, "op", "take_rate")],
            [Map.put(post, "op", "attached_fetch")],
            [Map.put(post, "op", "report_events")],
            [Map.put(post, "key", "")],
            [Map.put(post, "key", String.duplicate("k", 129))],
            [Map.put(post, "key", "n=storage")],
            [Map.put(post, "at", 1)],
            [Map.delete(post, "key")],
            [post, "storage"]
          ] do
        assert HostAPI.read_uncertain(refused) == :error, inspect(refused)
      end
    end

    test "an outcome is read whole, each status with its own members, or refused" do
      ends =
        for %{"callback" => op, "outcome" => wire, "why" => why} = case <-
              @vectors["outcome_cases"] do
          read = HostAPI.read_outcome(String.to_existing_atom(op), wire)

          if end_ = case["end"] do
            assert {:ok, outcome} = read, why

            assert {outcome.status, outcome.abandoned} ==
                     %{
                       "completed" => {:completed, false},
                       "failed" => {:failed, false},
                       "refused" => {:refused, false},
                       "abandoned" => {:failed, true}
                     }[end_]

            assert {outcome.output, outcome.error, outcome.uncertain} ==
                     {wire["output"], wire["error"], []}

            assert {outcome.execution_id, outcome.attempt, outcome.fence} ==
                     {wire["execution_id"], wire["attempt"], wire["fence"]}

            end_
          else
            assert read == :error, why
            nil
          end
        end

      assert Enum.reject(ends, &is_nil/1) == ["completed", "failed", "refused", "abandoned"]
    end

    test "hold one call of every runner callback, each reproducing and verifying" do
      callbacks = Enum.map(@vectors["calls"], & &1["callback"])

      assert callbacks ==
               (HostAPI.callbacks() -- [:runner_exited, :report_events])
               |> Enum.map(&Atom.to_string/1)

      for call <- @vectors["calls"] do
        assert {_fields, _args, answer} = reproduces(call)

        # An attached request's success is its frames, not one answer.
        if call["callback"] == "attached_fetch",
          do: assert(answer == nil),
          else: assert(match?({:ok, _value}, answer), call["callback"])

        assert call["refusals"] != [], call["callback"]

        for %{"answer" => refused, "why" => why} <- call["refusals"] do
          assert {:error, name, _fields} = WorkerWire.read_answer(Jason.decode!(refused))
          assert is_binary(why) and why != ""

          assert name in ["lost", "ended", "unavailable"] or refusal_of?(call["callback"], name),
                 why
        end
      end
    end

    test "refuse a call on an attempt another write already ended as ended, " <>
           "complete's and fail's sealed as their answers are" do
      for call <- @vectors["calls"] do
        names = Enum.map(call["refusals"], &(&1["answer"] |> Jason.decode!() |> Map.get("error")))
        assert "ended" in names == "lost" in names, call["callback"]
      end

      for callback <- ~w(complete fail) do
        [call] = Enum.filter(@vectors["calls"], &(&1["callback"] == callback))
        assert [ended] = Enum.filter(call["refusals"], &Map.has_key?(&1, "answer_sealed"))

        {fields, _args, _answer} = reproduces(call)
        opened = sealed_answer(ended, keys!(fields), fields)

        assert opened == Jason.encode!(WorkerWire.error(:ended))
        assert {:error, "ended", %{}} = opened |> Jason.decode!() |> WorkerWire.read_answer()
      end
    end

    test "refuse each pre-body header with its error, in the documented order" do
      names = Enum.map(@vectors["pre_body_refusals"], & &1["error"])

      assert names == ~w(unknown_version malformed outside_window bad_mac generation_mismatch
                         member_mismatch replayed)

      [storage] = Enum.filter(@vectors["calls"], &(&1["callback"] == "storage"))

      for %{"name" => name, "header" => header, "now" => now, "standing" => standing} = vector <-
            @vectors["pre_body_refusals"] do
        assert vector["status"] == 401, name

        case vector["error"] do
          "replayed" ->
            # The header verifies: the refusal is the listener's, for a nonce
            # a call that is never retried already presented for its attempt.
            assert {:ok, fields, _hash} =
                     WorkerAuth.verify_host_call_header(root(), header, now, standing(standing))

            assert fields.nonce == storage["fields"]["nonce"]
            assert fields.attempt == storage["fields"]["attempt"]
            assert HostAPI.retry(:storage) == :never

          error ->
            expected = String.to_existing_atom(error)

            assert {:error, ^expected} =
                     WorkerAuth.verify_host_call_header(root(), header, now, standing(standing)),
                   name
        end
      end
    end

    test "a report verifies under its service's dispatch key and names its member" do
      report = @vectors["report"]
      fields = atoms(report["fields"], @dispatch_fields)

      assert {:ok, report["header"]} ==
               WorkerAuth.report_header(dispatch_key(), fields, report["body"])

      assert {:ok, ^fields} =
               WorkerAuth.verify_report(root(), report["header"], report["body"], fields.ts)

      assert {:ok, :runner_exited, %{"member" => member}} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(report["body"]))

      assert member == @vectors["standing"]["member"]
      assert {:ok, true} = WorkerWire.read_answer(Jason.decode!(report["answer"]))

      cross = report["cross_member"]
      cross_fields = atoms(cross["fields"], @dispatch_fields)

      assert {:ok, cross["header"]} ==
               WorkerAuth.report_header(dispatch_key(), cross_fields, cross["body"])

      assert {:ok, _} =
               WorkerAuth.verify_report(root(), cross["header"], cross["body"], cross_fields.ts)

      assert {:ok, :runner_exited, %{"member" => other}} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(cross["body"]))

      assert other != member
      assert cross["error"] == "lost"
    end

    test "a report of events verifies under its service's dispatch key and reads whole, " <>
           "each record by the runner's roster, and one record off it refuses the batch" do
      report = @vectors["events_report"]
      fields = atoms(report["fields"], @dispatch_fields)

      assert {:ok, report["header"]} ==
               WorkerAuth.report_header(dispatch_key(), fields, report["body"])

      assert {:ok, ^fields} =
               WorkerAuth.verify_report(root(), report["header"], report["body"], fields.ts)

      assert {:ok, :report_events, args} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(report["body"]))

      refute Map.has_key?(args, "member")
      assert {:ok, events} = HostAPI.read_events(args)
      assert length(events) == length(report["emitted"])

      # The service writes the same body from the events it read.
      assert Jason.encode!(
               WorkerWire.request_body(:report_events, HostAPI.report_events_args(events))
             ) ==
               report["body"]

      assert Enum.map(events, & &1.name) ==
               Enum.map(report["emitted"], fn %{"event" => ["cyfr", "locus", "runtime" | name]} ->
                 Enum.join(name, ".")
               end)

      assert Enum.sort(Enum.map(events, & &1.name)) ==
               Enum.sort(Enum.map(Prima.RunnerControl.event_roster(), & &1.name))

      assert {:ok, true} = WorkerWire.read_answer(Jason.decode!(report["answer"]))

      off = report["off_roster"]
      off_fields = atoms(off["fields"], @dispatch_fields)

      assert {:ok, off["header"]} ==
               WorkerAuth.report_header(dispatch_key(), off_fields, off["body"])

      assert {:ok, :report_events, off_args} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(off["body"]))

      assert :error = HostAPI.read_events(off_args)
      assert HostAPI.retry(:report_events) == :never
    end

    test "a report of events carries one to the batch bound, and nothing beside them" do
      %{"events" => [record | _]} =
        Jason.decode!(@vectors["events_report"]["body"])["args"]

      bound = HostAPI.max_report_events()

      assert {:ok, events} = HostAPI.read_events(%{"events" => List.duplicate(record, bound)})
      assert length(events) == bound
      assert :error = HostAPI.read_events(%{"events" => List.duplicate(record, bound + 1)})
      assert :error = HostAPI.read_events(%{"events" => []})
      assert :error = HostAPI.read_events(%{"events" => [record], "member" => "m"})
      assert :error = HostAPI.read_events(%{"events" => record})
    end

    test "a report carries the memory limit its runner was ended at, and none other" do
      %{"memory" => memory, "memory_refusals" => refusals} = @vectors["report"]

      # The report and each it refuses verify as the report does: what makes
      # one lost is its memory member alone.
      for vector <- [memory | refusals] do
        fields = atoms(vector["fields"], @dispatch_fields)

        assert {:ok, vector["header"]} ==
                 WorkerAuth.report_header(dispatch_key(), fields, vector["body"])

        assert {:ok, ^fields} =
                 WorkerAuth.verify_report(root(), vector["header"], vector["body"], fields.ts)
      end

      assert {:ok, :runner_exited, args} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(memory["body"]))

      assert {:ok, :cap} = HostAPI.read_memory_end(args)
      assert HostAPI.put_memory_end(Map.delete(args, "memory"), :cap) == args
      assert {:ok, nil} = HostAPI.read_memory_end(Map.delete(args, "memory"))
      assert {:ok, true} = WorkerWire.read_answer(Jason.decode!(memory["answer"]))

      assert ~w(another_value not_a_string) == Enum.map(refusals, & &1["name"])

      for refusal <- refusals do
        assert {:ok, :runner_exited, args} =
                 WorkerWire.read_request_body(HostAPI, Jason.decode!(refusal["body"]))

        assert :error = HostAPI.read_memory_end(args), refusal["name"]
        assert refusal["error"] == "lost"
      end

      assert :error = HostAPI.read_memory_end(%{"memory" => nil})
      assert Enum.sort(HostAPI.memory_ends()) == ~w(cap either machine)
    end

    test "a retried call is the same body under a fresh header" do
      %{"first" => first, "second" => second} = @vectors["retry_identity"]

      assert first["body"] == second["body"]
      assert first["header"] != second["header"]
      assert first["fields"]["nonce"] != second["fields"]["nonce"]

      for try <- [first, second] do
        fields = atoms(try["fields"], @call_fields)
        keys = keys!(fields)
        iv = Base.decode16!(try["body_iv_hex"], case: :lower)

        assert {:ok, try["body_sealed"]} ==
                 WorkerAuth.seal_call(keys.seal, :body, fields, try["body"], iv)

        assert {:ok, try["header"]} ==
                 WorkerAuth.host_call_header(keys.call, fields, try["body_sealed"])
      end

      assert {:ok, :admit_child, %{"child_key" => key}} =
               WorkerWire.read_request_body(HostAPI, Jason.decode!(first["body"]))

      assert HostAPI.valid_child_key?(key)
      assert HostAPI.retry(:admit_child) == :keyed
    end

    test "a child's connection crosses as an optional member naming a vault entry, and a key " <>
           "names the connection its child was admitted with" do
      cases = @vectors["connection_cases"]
      assert Enum.map(cases, & &1["name"]) == ~w(omitted named entry reused)

      played =
        Map.new(cases, fn call ->
          assert call["callback"] == "admit_child"
          {_fields, args, answer} = reproduces(call)
          assert HostAPI.valid_child_key?(args["child_key"]), call["name"]
          {call["name"], %{args: args, answer: answer}}
        end)

      %{"omitted" => omitted, "named" => named, "entry" => entry, "reused" => reused} = played

      refute Map.has_key?(omitted.args, "connection")
      assert {:ok, %{"assignment" => token, "input" => input}} = omitted.answer

      # The child is one call: the call document of its function and args,
      # the bytes its assignment signs.
      assert Prima.Call.decode(input) ==
               Prima.Call.new(omitted.args["function"], omitted.args["args"])

      assert {:ok, %{input_digest: digest}} = Prima.Assignment.read(token)
      assert digest == Prima.Digest.sha256(input)

      assert named.args["connection"] == "Work"
      assert named.args["child_key"] != omitted.args["child_key"]

      # An account the edge lacks is a grant to make: setup required, in
      # the refusal's own sentence.
      assert named.answer ==
               {:error, "guest_error",
                %{
                  "type" => "connection_not_granted",
                  "message" => Refusal.message(:connection_not_granted)
                }}

      assert Refusal.classify({:guest_error, "connection_not_granted", "x"}).class ==
               :setup_required

      # One of the person's own entries is admitted, under a key of its own.
      assert entry.args["connection"] == "Personal"

      assert Map.drop(entry.args, ["connection", "child_key"]) ==
               Map.delete(omitted.args, "child_key")

      refute entry.args["child_key"] in [omitted.args["child_key"], named.args["child_key"]]
      assert {:ok, %{"assignment" => _, "input" => ^input}} = entry.answer

      # The repeat is omitted's call under its key, naming an entry.
      assert Map.delete(reused.args, "connection") == omitted.args
      assert reused.args["connection"] == "Work"
      assert {:error, "guest_error", %{"type" => "invalid_request"}} = reused.answer
      assert HostAPI.retry(:admit_child) == :keyed
    end

    test "an ask's cases cross in the order one attempt asks, each answered a success of its " <>
           "shape but an unwatched run's, refused asked" do
      %{"cases" => cases, "request_digests" => digests} = @vectors["question_cases"]

      assert Enum.map(cases, & &1["name"]) ==
               ~w(opened keyed_replay changed paced paced_admitted unwatched invalid
                  wait_timed_out allowed denied unavailable)

      played =
        Map.new(cases, fn call ->
          {fields, args, answer} = reproduces(call)
          assert call["why"] != "", call["name"]
          assert HostAPI.valid_ask_no?(args["ask_no"]), call["name"]

          ask_no = args["ask_no"]

          answer =
            case answer do
              {:ok, wire} ->
                answered(wire)

              {:error, "asked", %{"ask_no" => ^ask_no} = named} when map_size(named) == 1 ->
                :asked
            end

          case call["callback"] do
            "question_ask" ->
              assert Enum.sort(Map.keys(args)) == ~w(action ask_no operation summary)
              assert Enum.all?(~w(action operation summary), &is_binary(args[&1]))

            "question_wait" ->
              assert Enum.sort(Map.keys(args)) == ~w(ask_no max_wait_ms)
              assert args["max_wait_ms"] in 0..HostAPI.max_question_wait_ms()
          end

          {call["name"], %{fields: fields, args: args, answer: answer, body: call["body"]}}
        end)

      # A lost answer's repeat is the same body under a fresh header.
      assert played["keyed_replay"].body == played["opened"].body
      refute played["keyed_replay"].fields.nonce == played["opened"].fields.nonce
      assert played["keyed_replay"].answer == played["opened"].answer
      assert HostAPI.retry(:question_ask) == :keyed
      assert HostAPI.retry(:question_wait) == :idempotent

      # One number with another request is invalid.
      assert played["changed"].args["ask_no"] == played["opened"].args["ask_no"]
      refute played["changed"].args == played["opened"].args
      assert played["changed"].answer == {:answer, {:none, :invalid}}

      # A paced ask is sent again as it was, and admitted.
      assert {:retry_after_ms, ms} = played["paced"].answer
      assert is_integer(ms) and ms > 0
      assert played["paced_admitted"].body == played["paced"].body

      answers = for {_name, %{answer: {:answer, answer}}} <- played, uniq: true, do: answer

      assert Enum.sort(answers) ==
               Enum.sort([:allowed, :denied, {:none, :invalid}, {:none, :unavailable}])

      # An unwatched run's ask no standing answer covers is refused asked,
      # as a guarded call's line is: none(unattended) is no answer.
      assert played["unwatched"].answer == :asked
      assert HostAPI.answer_from_wire(%{"none" => "unattended"}) == :error

      assert played["opened"].answer == :pending
      assert played["wait_timed_out"].answer == :pending

      for %{"action" => _, "summary" => _, "operation" => _, "digest" => digest} <- digests,
          do: assert(digest =~ ~r/\A[0-9a-f]{64}\z/)
    end

    test "every egress_pin case reads through Prima.PinnedTarget, pinned or refused by name" do
      cases = Map.new(@vectors["egress_pin_cases"], &{&1["name"], &1})

      assert Enum.sort(Map.keys(cases)) ==
               Enum.sort(
                 ~w(fetch stream redirect denied metadata resolution redirect_credentials)
               )

      for {name, call} <- cases do
        {fields, args, answer} = reproduces(call)
        assert call["callback"] == "egress_pin"
        assert {:ok, request} = PinnedTarget.read_request(args), name
        refute request.recheck

        assert {:ok, ^args} =
                 PinnedTarget.request_args(request.url, request.purpose, request.ask_no,
                   from: request.from
                 )

        case answer do
          {:ok, wire} ->
            assert {:ok, pin} = PinnedTarget.read(wire), name
            assert PinnedTarget.to_wire(pin) == wire
            assert pin.expires_at == fields.ts + WorkerAuth.window_ms()
            assert pin.ask_no == request.ask_no, name
            uri = URI.parse(request.url)
            assert pin.scheme == uri.scheme and pin.port == uri.port, name
            assert String.trim(pin.host, "[") |> String.trim("]") == uri.host, name

          {:error, error, fields} ->
            assert fields == %{}
            assert error == name
            assert String.to_existing_atom(error) in PinnedTarget.refusals()
        end
      end

      assert cases["stream"] |> answer_of() |> Map.fetch!("family") == 6
      assert cases["fetch"] |> answer_of() |> Map.fetch!("family") == 4

      for hop <- ["redirect", "redirect_credentials"] do
        {:ok, request} = cases[hop] |> args_of() |> PinnedTarget.read_request()
        assert request.purpose == :redirect
        assert request.from == answer_of(cases["fetch"])["id"]
      end
    end

    test "a guarded call names one number on every decision, and is refused by it by name" do
      seqs = @vectors["guarded_cases"]
      assert Enum.sort(Map.keys(seqs)) == ~w(attached pin pin_denied secret storage)

      played =
        Map.new(seqs, fn {seq, calls} ->
          # Each sequence is one attempt's calls, in order.
          assert calls |> Enum.map(& &1["fields"]["attempt"]) |> Enum.uniq() |> length() == 1,
                 seq

          {seq,
           Map.new(calls, fn call ->
             {fields, args, answer} = reproduces(call)
             assert call["why"] != "", call["name"]
             assert HostAPI.valid_ask_no?(args["ask_no"]), call["name"]

             # A refusal by the number names the call's own number.
             with {:error, refusal, named}
                  when refusal in ~w(asked line_denied spent call_mismatch) <-
                    answer,
                  do: assert(named["ask_no"] == args["ask_no"], call["name"])

             {call["name"], %{fields: fields, args: args, answer: answer, body: call["body"]}}
           end)}
        end)

      attempts = for {_seq, [call | _]} <- seqs, uniq: true, do: call["fields"]["attempt"]
      assert length(attempts) == map_size(seqs)

      asked = {:error, "asked", %{"ask_no" => 3}}
      pin = played["pin"]

      assert Enum.map(seqs["pin"], & &1["name"]) ==
               ~w(first retried waited allowed allowed_retried mismatched recheck recheck_spent)

      assert {:ok, %{ask_no: 3, recheck: false}} = PinnedTarget.read_request(pin["first"].args)
      assert pin["first"].answer == asked

      # A retry after a lost reply is the same body under a fresh header.
      assert pin["retried"].body == pin["first"].body
      refute pin["retried"].fields.nonce == pin["first"].fields.nonce
      assert pin["retried"].answer == asked
      assert pin["waited"].args == %{"ask_no" => 3, "max_wait_ms" => 20_000}
      assert pin["waited"].answer == {:ok, %{"answer" => "allowed"}}

      # The repeat after the allow is the pin, carrying the number; its retry
      # the same pin while the number is unspent.
      assert pin["allowed"].body == pin["first"].body
      assert {:ok, wire} = pin["allowed"].answer
      assert {:ok, %PinnedTarget{ask_no: 3}} = PinnedTarget.read(wire)
      assert pin["allowed_retried"].body == pin["first"].body
      assert pin["allowed_retried"].answer == pin["allowed"].answer

      # The number is bound to its request: another URL is call_mismatch.
      assert {:ok, %{ask_no: 3, url: other}} = PinnedTarget.read_request(pin["mismatched"].args)
      refute other == pin["first"].args["url"]
      assert pin["mismatched"].answer == {:error, "call_mismatch", %{"ask_no" => 3}}

      # The keeper's recheck is the request with recheck true, and spends it.
      assert Map.delete(pin["recheck"].args, "recheck") == pin["first"].args
      assert {:ok, %{ask_no: 3, recheck: true}} = PinnedTarget.read_request(pin["recheck"].args)
      assert {:ok, rechecked} = pin["recheck"].answer
      assert {:ok, %PinnedTarget{ask_no: 3}} = PinnedTarget.read(rechecked)
      assert pin["recheck_spent"].body == pin["recheck"].body
      assert pin["recheck_spent"].answer == {:error, "spent", %{"ask_no" => 3}}
      assert HostAPI.retry(:egress_pin) == :idempotent

      denied = played["pin_denied"]
      assert Enum.map(seqs["pin_denied"], & &1["name"]) == ~w(first waited denied)
      assert denied["first"].answer == asked
      assert denied["waited"].answer == {:ok, %{"answer" => "denied"}}
      assert denied["denied"].body == denied["first"].body
      assert denied["denied"].answer == {:error, "line_denied", %{"ask_no" => 3}}

      storage = played["storage"]
      assert Enum.map(seqs["storage"], & &1["name"]) == ~w(asked waited admitted spent)

      assert %{"action" => "write", "ask_no" => 6, "path" => "data/notes/a.md", "content" => _} =
               storage["asked"].args

      assert storage["asked"].answer == {:error, "asked", %{"ask_no" => 6}}
      assert storage["waited"].answer == {:ok, %{"answer" => "allowed"}}
      assert storage["admitted"].body == storage["asked"].body
      assert {:ok, %{"written" => true}} = storage["admitted"].answer
      assert storage["spent"].body == storage["asked"].body
      assert storage["spent"].answer == {:error, "spent", %{"ask_no" => 6}}

      # An attached fetch's repeat keeps its number and stable members under
      # a fresh call_id, and is admitted: the digest leaves call_id out.
      attached = played["attached"]
      assert Enum.map(seqs["attached"], & &1["name"]) == ~w(asked waited admitted)
      assert {:ok, first} = AttachedRequest.read(attached["asked"].args)
      assert {:ok, repeat} = AttachedRequest.read(attached["admitted"].args)

      assert attached["asked"].answer ==
               {:error, "asked", %{"ask_no" => first.ask_no, "call_id" => first.call_id}}

      assert repeat.ask_no == first.ask_no
      refute repeat.call_id == first.call_id
      assert %{repeat | call_id: first.call_id} == first
      assert attached["admitted"].answer == nil

      secret = played["secret"]

      assert Enum.map(seqs["secret"], & &1["name"]) ==
               ~w(disclosed undeclared attach_only asked_again)

      assert Enum.all?(seqs["secret"], &(&1["callback"] == "secret_get"))

      for {_name, %{args: args}} <- secret,
          do: assert(Enum.sort(Map.keys(args)) == ~w(ask_no field))

      assert secret["disclosed"].answer == {:ok, "s3cr3t"}

      assert secret["undeclared"].answer ==
               {:error, "guest_error", %{"type" => "secret_denied", "message" => "other"}}

      assert secret["attach_only"].answer ==
               {:error, "guest_error", %{"type" => "disclosure_refused", "message" => "bearer"}}

      # "This time only" covers the one number it answered: the next get asks.
      assert secret["asked_again"].args["field"] == secret["disclosed"].args["field"]
      refute secret["asked_again"].args["ask_no"] == secret["disclosed"].args["ask_no"]
      assert secret["asked_again"].answer == {:error, "asked", %{"ask_no" => 7}}
    end

    test "secret_get is a runner's call, never retried, and uncertain when its answer is lost" do
      assert :secret_get in HostAPI.callbacks()
      assert HostAPI.retry(:secret_get) == :never
      assert :secret_get in RunnerRelay.ops()
      assert "secret_get" in HostAPI.uncertain_ops()
      assert WorkerWire.host_route(:secret_get) == "/host/v1/secret_get"
    end
  end

  # A case of the service side's vectors with exactly `members`, each
  # present and none more, and none null but those `nullable` names: a
  # case that drifts fails here instead of being skipped.
  defp strict!(c, members, nullable \\ []) do
    assert is_map(c) and Enum.sort(Map.keys(c)) === Enum.sort(members), inspect(c)
    for m <- members -- nullable, do: refute(is_nil(c[m]), "#{m} is null: #{inspect(c)}")
    c
  end

  defp cases!(cases, least) do
    assert is_list(cases) and length(cases) >= least, inspect(cases, limit: 2)
    cases
  end

  describe "the service side's vectors" do
    test "every stream of answer frames splits, unopened, as its vector says" do
      for c <- cases!(@vectors["frame_splits"], 10) do
        expected =
          if Map.has_key?(c, "error") do
            strict!(c, ~w(why stream_hex error))
            {:error, String.to_existing_atom(c["error"])}
          else
            strict!(c, ~w(why stream_hex frames_hex rest_hex))
            {:ok, Enum.map(c["frames_hex"], &unhex/1), unhex(c["rest_hex"])}
          end

        assert WorkerAuth.split_frames(unhex(c["stream_hex"])) === expected, c["why"]
      end
    end

    test "every frame's body bytes are counted from its sealed length alone" do
      for c <- cases!(@vectors["frame_body_bytes"], 10) do
        strict!(c, ~w(why frame_hex bytes))
        assert WorkerAuth.frame_body_bytes(unhex(c["frame_hex"])) === c["bytes"], c["why"]
      end
    end

    test "an answer carries frames by its content type" do
      for c <- cases!(@vectors["frames_content_types"], 12) do
        %{"content_types" => types, "frames" => frames} = strict!(c, ~w(content_types frames))
        assert WorkerWire.frames_content_type?(types) === frames, inspect(types)
      end
    end

    test "every host matches the egress domains as its vector says" do
      for c <- cases!(@vectors["domain_cases"], 20) do
        strict!(c, ~w(why host patterns allowed))
        assert Prima.Network.domain_allowed?(c["host"], c["patterns"]) === c["allowed"], c["why"]
      end
    end

    test "every host of bytes that are no UTF-8 matches as its vector says, each byte kept" do
      for c <- cases!(@vectors["domain_bytes"], 100) do
        # A case marked go is Go's own refusal of bytes that are no UTF-8,
        # which Prima matches: Prima's answer is the case's allowed.
        if Map.has_key?(c, "go") do
          strict!(c, ~w(host_hex patterns_hex allowed go))
          inputs = [c["host_hex"] | c["patterns_hex"]] |> Enum.map(&unhex/1)
          assert c["go"] === %{"allowed" => false} and c["allowed"] === true, inspect(c)
          refute Enum.all?(inputs, &String.valid?/1), inspect(c)
        else
          strict!(c, ~w(host_hex patterns_hex allowed))
        end

        patterns = Enum.map(c["patterns_hex"], &unhex/1)

        assert Prima.Network.domain_allowed?(unhex(c["host_hex"]), patterns) === c["allowed"],
               inspect(c)
      end
    end

    test "every URL reads whole as its vector says, the scheme's default port where it names none" do
      for c <- cases!(@vectors["urls"], 30) do
        %{"text" => text, "url" => url} = strict!(c, ~w(text url), ~w(url))

        read =
          case Prima.Network.parse_url(text) do
            {:ok, uri} ->
              %{
                "scheme" => uri.scheme,
                "userinfo" => uri.userinfo,
                "host" => uri.host,
                "port" => uri.port,
                "path" => uri.path,
                "query" => uri.query,
                "fragment" => uri.fragment
              }

            {:error, _type, _message} ->
              nil
          end

        assert read === url, text
      end
    end

    test "every special character upcases as its vector says" do
      for c <- cases!(@vectors["upcase_special"], 100) do
        strict!(c, ~w(char_hex upcase_hex))
        assert String.upcase(unhex(c["char_hex"])) === unhex(c["upcase_hex"]), c["char_hex"]
      end
    end

    test "every header name is ruled as its vector says" do
      for c <- cases!(@vectors["header_rules"], 25) do
        strict!(c, ~w(name framing_or_override credential))

        assert Prima.Network.framing_or_override_header?(c["name"]) === c["framing_or_override"],
               c["name"]

        assert Prima.Network.credential_header?(c["name"]) === c["credential"], c["name"]
      end
    end

    test "every Host header is written as its vector says" do
      for c <- cases!(@vectors["host_headers"], 10) do
        %{"scheme" => scheme, "host" => host, "port" => port, "header" => header} =
          strict!(c, ~w(scheme host port header), ~w(port))

        assert Prima.Network.host_header(%URI{scheme: scheme, host: host, port: port}) === header
      end
    end

    test "every attached request is posted with its vector's args, which read back to it" do
      for c <- cases!(@vectors["attached_requests"], 3) do
        %{"request" => r, "args" => args} = strict!(c, ~w(why request args))
        strict!(r, ~w(call_id ask_no connection method url headers body_b64 purpose))

        request = %Prima.AttachedRequest{
          call_id: r["call_id"],
          ask_no: r["ask_no"],
          connection: r["connection"],
          method: r["method"],
          url: r["url"],
          headers: Enum.map(r["headers"], &List.to_tuple/1),
          body: Base.decode64!(r["body_b64"]),
          purpose: String.to_existing_atom(r["purpose"])
        }

        assert Jason.encode!(Prima.AttachedRequest.to_args(request)) === args, c["why"]
        assert {:ok, ^request} = Prima.AttachedRequest.read(Jason.decode!(args))
      end
    end

    test "a pin expires past its expiry, and every pin request reads as its vector says" do
      pin = %Prima.PinnedTarget{
        id: "p",
        ip: "203.0.113.10",
        family: 4,
        scheme: "https",
        port: 443,
        host: "h",
        expires_at: 0,
        ask_no: 1
      }

      for c <- cases!(@vectors["pin_expiry"], 6) do
        %{"expires_at" => at, "now" => now, "expired" => expired} =
          strict!(c, ~w(expires_at now expired))

        assert Prima.PinnedTarget.expired?(%{pin | expires_at: at}, now) === expired
      end

      for c <- cases!(@vectors["pin_requests"], 26) do
        strict!(c, ~w(why args read))
        read = Prima.PinnedTarget.read_request(c["args"])
        assert match?({:ok, _}, read) === c["read"], c["why"]

        with {:ok, request} <- read do
          assert {:ok, c["args"]} ===
                   Prima.PinnedTarget.request_args(request.url, request.purpose, request.ask_no,
                     from: request.from,
                     recheck: request.recheck
                   ),
                 c["why"]
        end
      end
    end

    test "a pin's purposes and refusals are the vector's" do
      assert Enum.map(Prima.PinnedTarget.purposes(), &Atom.to_string/1) ===
               @vectors["pin_purposes"]

      assert Enum.map(Prima.PinnedTarget.refusals(), &Atom.to_string/1) ===
               @vectors["pin_refusal_names"]
    end
  end

  describe "the largest reagent a runner can fetch" do
    # The `fetch_artifact` answer as CYFR writes it (`Opus.Host.Storage`):
    # the bytes in base64 as the answer's `ok`, sealed for the call.
    defp sealed_artifact_answer(bytes) do
      call = Enum.find(@vectors["calls"], &(&1["callback"] == "fetch_artifact"))
      fields = atoms(call["fields"], @call_fields)
      json = Jason.encode!(WorkerWire.ok(Base.encode64(bytes)))
      {:ok, sealed} = WorkerAuth.seal_call(keys!(fields).seal, :answer, fields, json)
      sealed
    end

    test "is the largest whose answer fits every bound on its way, CYFR's answer and the relay's frame" do
      max = HostAPI.max_artifact_bytes()
      fits = byte_size(sealed_artifact_answer(:binary.copy(<<0>>, max)))
      over = byte_size(sealed_artifact_answer(:binary.copy(<<0>>, max + 1)))

      assert fits <= HostAPI.max_answer_bytes()
      assert fits <= RunnerRelay.max_answer_body_bytes()
      assert over > min(HostAPI.max_answer_bytes(), RunnerRelay.max_answer_body_bytes())
    end

    test "an answer's text bound is the longest whose seal fits every bound on its way" do
      text = HostAPI.max_answer_text_bytes()
      bound = min(HostAPI.max_answer_bytes(), RunnerRelay.max_answer_body_bytes())

      assert WorkerAuth.sealed_bytes(text) <= bound
      assert WorkerAuth.sealed_bytes(text + 1) > bound
    end
  end

  describe "the egress policy vectors" do
    test "pin only a host in domains and a hop on its pin's origin, refused by name otherwise" do
      cases = @vectors["egress_policy_cases"]

      assert Enum.map(cases, & &1["name"]) ==
               ~w(fetch outside_domains redirect_other_port redirect_default_port
                  redirect_other_host fetch_ipv6 redirect_ipv6_spelling)

      # The URL each pin was answered for, by its id, for the hops naming it.
      pinned_urls =
        for call <- cases,
            {:ok, %{"id" => id}} <- [answer_result(call)],
            into: %{},
            do: {id, args_of(call)["url"]}

      for call <- cases, name = call["name"] do
        {fields, args, answer} = reproduces(call)
        assert call["callback"] == "egress_pin"
        assert call["refusals"] == []
        assert {:ok, request} = PinnedTarget.read_request(args), name
        uri = URI.parse(request.url)
        expect = call["expect"]

        assert Network.domain_allowed?(uri.host, call["domains"]) == expect["domain_allowed"],
               name

        same_origin = same_origin(request, uri, expect, pinned_urls, name)

        case answer do
          {:ok, wire} ->
            assert expect["domain_allowed"] and same_origin, name
            assert {:ok, pin} = PinnedTarget.read(wire), name
            assert pin.expires_at == fields.ts + WorkerAuth.window_ms()
            assert pin.scheme == uri.scheme and pin.port == uri.port, name
            assert Network.same_origin?(uri, "#{pin.scheme}://#{pin.host}:#{pin.port}"), name

          {:error, error, %{}} ->
            refute expect["domain_allowed"] and same_origin, name
            expected = if expect["domain_allowed"], do: "redirect_credentials", else: "domain"
            assert error == expected, name
        end
      end
    end
  end

  # A redirect's hop names a pin of an earlier case and is on its origin or
  # not, as the case expects; a first request is on no pin's origin to check.
  defp same_origin(%{purpose: :redirect, from: from}, uri, expect, pinned_urls, name) do
    assert Map.has_key?(pinned_urls, from), name
    assert Network.same_origin?(pinned_urls[from], uri) == expect["same_origin"], name
    expect["same_origin"]
  end

  defp same_origin(_first, _uri, expect, _pinned_urls, name) do
    refute Map.has_key?(expect, "same_origin"), name
    true
  end

  defp answer_result(call), do: call["answer"] |> Jason.decode!() |> WorkerWire.read_answer()

  # A sealed guest error refusing an attached request before admission,
  # naming its call id, by its type.
  defp attached_guest_error(answer, refusal, args) do
    assert {:error, "guest_error", %{"type" => type, "message" => message, "call_id" => id}} =
             answer

    assert id == args["call_id"] and refusal["call_id"] == id

    credential = Enum.find(Refusal.credential_reasons(), &(Atom.to_string(&1) == type))

    # A credential refusal reads as its fixed sentence; an egress,
    # rate or size refusal as the sentence a guest's own fetch is
    # refused with, naming the host and never the URL.
    if credential do
      assert message == Refusal.message(credential)
    else
      assert type in @attached_guest_types
      refute message =~ args["url"]
      assert Refusal.classify({:guest_error, type, message}).class != :internal
    end

    type
  end

  defp args_of(call), do: Jason.decode!(call["body"])["args"]
  defp answer_of(call), do: Jason.decode!(call["answer"])["ok"]

  # The refusals a callback answers beyond the ones every call may.
  defp refusal_of?("attach", name),
    do: name in ~w(replayed claim_expired bad_mac unknown_version malformed)

  defp refusal_of?("complete", name), do: name == "failed"
  defp refusal_of?("fetch_artifact", name), do: name == "not_found"

  defp refusal_of?("egress_pin", name),
    do: name in Enum.map(PinnedTarget.refusals(), &Atom.to_string/1)

  # A guarded call's line: its question waits, or the person said no.
  defp refusal_of?(callback, name)
       when callback in ~w(oauth_token storage attached_fetch secret_get),
       do: name in ~w(guest_error asked line_denied)

  defp refusal_of?(callback, name)
       when callback in ~w(take_rate admit_child tool_call),
       do: name == "guest_error"

  defp refusal_of?(_callback, _name), do: false

  # An ask's answer as the wire carries it (`Prima.HostAPI.answer_from_wire/1`).
  defp answered(%{"pending" => true} = wire) when map_size(wire) == 1, do: :pending

  defp answered(%{"retry_after_ms" => ms} = wire) when map_size(wire) == 1,
    do: {:retry_after_ms, ms}

  defp answered(%{"answer" => answer} = wire) when map_size(wire) == 1 do
    {:ok, read} = HostAPI.answer_from_wire(answer)
    assert HostAPI.answer_to_wire(read) == answer
    {:answer, read}
  end

  test "a field name is 1 to 256 bytes of UTF-8 without a control character" do
    for name <- ["K", "PROBE_KEY", "api key", "clé-ünïcode", String.duplicate("N", 256)] do
      assert HostAPI.valid_field_name?(name), inspect(name)
    end

    for name <-
          [
            "",
            String.duplicate("N", 257),
            "PROBE\nKEY",
            "tab\tbed",
            "nul\0byte",
            "del\x7Fbyte",
            "esc\e[31m",
            <<0xFF, 0xFE>>,
            :PROBE_KEY,
            nil,
            42
          ] do
      refute HostAPI.valid_field_name?(name), inspect(name)
    end
  end

  test "a multi-byte name is bounded by its bytes, not its characters" do
    assert HostAPI.valid_field_name?(String.duplicate("é", 128))
    refute HostAPI.valid_field_name?(String.duplicate("é", 129))
  end

  test "a denial reported to CYFR is never retried: its effect may have happened" do
    assert HostAPI.retry(:record_denial) == :never
  end

  describe "an attached request" do
    setup do
      [call] = Enum.filter(@vectors["calls"], &(&1["callback"] == "attached_fetch"))
      %{call: call}
    end

    test "is never retried, at its own route, within the window", %{call: call} do
      assert HostAPI.retry(:attached_fetch) == :never
      assert WorkerWire.host_route(:attached_fetch) == "/host/v1/attached_fetch"
      assert HostAPI.request_timeout_ms(:attached_fetch) == WorkerAuth.window_ms()
      assert :attached_fetch in HostAPI.callbacks()
      assert WorkerWire.attached_frames_content_type() == "application/vnd.cyfr.frames"
      refute Map.has_key?(call, "answer")
    end

    test "its args read as the attached request, and back", %{call: call} do
      {_fields, args, nil} = reproduces(call)
      assert {:ok, %AttachedRequest{} = request} = AttachedRequest.read(args)
      assert AttachedRequest.to_args(request) == args
      assert request.purpose == :stream and request.body == ~s({"q":1})
    end

    test "is refused only by sealed guest errors and refusals by its number, naming its call id",
         %{call: call} do
      {fields, args, nil} = reproduces(call)
      keys = keys!(fields)

      types =
        for refusal <- call["refusals"] do
          opened = sealed_answer(refusal, keys, fields)

          case opened |> Jason.decode!() |> WorkerWire.read_answer() do
            {:error, line, %{"ask_no" => ask_no, "call_id" => id} = named}
            when line in ~w(asked line_denied) and map_size(named) == 2 ->
              assert ask_no == args["ask_no"] and id == args["call_id"]
              assert refusal["call_id"] == id
              line

            answer ->
              attached_guest_error(answer, refusal, args)
          end
        end

      assert types ==
               ~w(credential_header_refused asked line_denied destination_mismatch
                  connection_cap domain_blocked owner_not_standing)

      refute Enum.any?(call["refusals"], &(&1["answer"] =~ "attach_unavailable"))

      assert [egress] = Enum.filter(call["refusals"], &(&1["answer"] =~ "domain_blocked"))

      assert Jason.decode!(egress["answer"]) == %{
               "v" => 4,
               "error" => "guest_error",
               "type" => "domain_blocked",
               "message" => "HTTP egress refused: api.example.com is not in the egress domains",
               "call_id" => args["call_id"]
             }
    end

    test "every frame case reads, frame by frame, to its frames and refusal" do
      cases = @vectors["frame_cases"]
      seal = keys!(atoms(hd(@vectors["calls"])["fields"], @call_fields)).seal
      assert cases["max_frame_bytes"] == WorkerAuth.max_frame_bytes()
      assert cases["max_chunk_bytes"] == WorkerAuth.max_chunk_bytes()

      assert Enum.map(cases["cases"], & &1["name"]) ==
               ~w(head_chunk_end head_end error_after_head error_first out_of_sequence
                  chunk_first after_end another_call bad_tag kind_byte_changed unknown_kind
                  oversize)

      for kase <- cases["cases"] do
        stream = Enum.map_join(kase["frames"], &Base.decode16!(&1["frame_hex"], case: :lower))

        for %{"sealed_for" => sealed_for, "frame_hex" => frame_hex} <- kase["frames"] do
          kind = String.to_existing_atom(sealed_for["kind"])
          iv = Base.decode16!(sealed_for["iv_hex"], case: :lower)
          plaintext = Base.decode64!(sealed_for["plaintext_b64"])

          assert {:ok, Base.decode16!(frame_hex, case: :lower)} ==
                   WorkerAuth.seal_frame(
                     seal,
                     :answer,
                     sealed_for["call_id"],
                     sealed_for["seq"],
                     kind,
                     plaintext,
                     iv
                   ),
                 kase["name"]
        end

        assert frames_read(seal, cases["call_id"], stream) ==
                 {kase["expect"]["read"], kase["expect"]["error"]},
               kase["name"]
      end
    end
  end

  # The frames a runner reads from `stream`, one at a time, and the refusal
  # that ended it, both as the vectors write them.
  defp frames_read(seal, call_id, stream) do
    reader = WorkerAuth.frame_reader(seal, call_id)

    case WorkerAuth.split_frames(stream) do
      {:error, reason} ->
        {[], Atom.to_string(reason)}

      {:ok, frames, ""} ->
        Enum.reduce_while(frames, {reader, []}, fn frame, {reader, read} ->
          case WorkerAuth.read_frame(reader, frame) do
            {:ok, one, reader} -> {:cont, {reader, read ++ [wire(one)]}}
            {:error, reason} -> {:halt, {:refused, read, Atom.to_string(reason)}}
          end
        end)
        |> case do
          {:refused, read, reason} -> {read, reason}
          {_reader, read} -> {read, nil}
        end
    end
  end

  defp wire(%{kind: :head, status: status, headers: headers}),
    do: %{"kind" => "head", "status" => status, "headers" => Enum.map(headers, &Tuple.to_list/1)}

  defp wire(%{kind: :chunk, body: body}),
    do: %{"kind" => "chunk", "body_b64" => Base.encode64(body)}

  defp wire(%{kind: :end}), do: %{"kind" => "end"}

  defp wire(%{kind: :error, type: type, message: message}),
    do: %{"kind" => "error", "type" => type, "message" => message}

  test "an egress_pin naming the purpose CYFR alone takes is refused malformed" do
    assert [%{"name" => "attached"} = call] = @vectors["egress_pin_internal_purposes"]
    {_fields, args, answer} = reproduces(call)
    assert args["purpose"] == "attached"
    assert answer == {:error, "malformed", %{}}
    assert PinnedTarget.read_request(args) == {:error, :malformed}
    assert PinnedTarget.request_args(args["url"], :attached, args["ask_no"]) == :error
    refute :attached in PinnedTarget.purposes()
  end

  test "a record_denial is never retried" do
    assert HostAPI.retry(:record_denial) == :never
  end

  test "a pin is asked again freely, within the window" do
    assert HostAPI.retry(:egress_pin) == :idempotent
    assert HostAPI.request_timeout_ms(:egress_pin) == WorkerAuth.window_ms()
    assert WorkerWire.host_route(:egress_pin) == "/host/v1/egress_pin"
  end
end
