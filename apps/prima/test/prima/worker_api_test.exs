# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WorkerAPITest do
  @moduledoc """
  Every WorkerAPI request of `tests/fixtures/worker_api.json` reproduces
  from its fields under the dispatch key the vector keys derive: its
  header over its plain body verifies under that key as a request, never
  as a report, and its body reads as its callback at this version. Its
  answer and every refusal read as the answer they are; a `503` refusal
  of a start is one only when it carries a refusal as a status does, its
  reason and its sentence. Each refusal of the keeper's is answered the
  `503` its vector names. A run refused for want of a runner says so in a
  person's words, with no count CYFR cannot know.
  """

  use ExUnit.Case, async: true

  alias Prima.{WorkerAPI, WorkerAuth, WorkerWire}

  @vectors Path.expand("../../../../tests/fixtures/worker_api.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()
  @keys Path.expand("../../../../tests/fixtures/worker_auth.json", __DIR__)
        |> File.read!()
        |> Jason.decode!()

  @fields ~w(service boot ts nonce)a

  defp dispatch_key do
    root = Base.decode16!(@keys["root_hex"], case: :lower)
    {:ok, worker_key} = WorkerAuth.worker_key(root, @keys["service"])
    key = WorkerAuth.dispatch_key(worker_key)
    assert Base.encode16(key, case: :lower) == @keys["keys"]["dispatch_hex"]
    key
  end

  test "the vectors name every callback's route, retry class and timeout" do
    names = Enum.map(WorkerAPI.callbacks(), &Atom.to_string/1)

    for section <- ~w(routes retries timeouts_ms),
        do: assert(Enum.sort(Map.keys(@vectors[section])) == Enum.sort(names))

    for callback <- WorkerAPI.callbacks(), name = Atom.to_string(callback) do
      assert @vectors["routes"][name] == WorkerWire.worker_route(callback)
      assert @vectors["retries"][name] == Atom.to_string(WorkerAPI.retry(callback))
      assert @vectors["timeouts_ms"][name] == WorkerAPI.request_timeout_ms(callback)
    end

    assert @vectors["version"] == WorkerWire.version()
  end

  test "every request reproduces, verifies as a request only and reads as its callback" do
    key = dispatch_key()
    root = Base.decode16!(@keys["root_hex"], case: :lower)

    assert Enum.sort(Enum.map(@vectors["requests"], & &1["callback"])) ==
             Enum.sort(Enum.map(WorkerAPI.callbacks(), &Atom.to_string/1))

    for %{"callback" => callback, "body" => body, "header" => header} = request <-
          @vectors["requests"] do
      fields = Map.new(@fields, &{&1, Map.fetch!(request["fields"], Atom.to_string(&1))})

      assert {:ok, header} == WorkerAuth.request_header(key, fields, body)
      assert {:ok, ^fields} = WorkerAuth.verify_request(key, header, body, fields.ts)
      assert {:ok, ^fields, hash} = WorkerAuth.verify_request_header(key, header, fields.ts)
      assert :ok = WorkerAuth.verify_body(hash, body)
      assert {:error, :malformed} = WorkerAuth.verify_report(root, header, body, fields.ts)

      assert {:error, :unknown_version} =
               WorkerAuth.verify_request(
                 key,
                 String.replace_prefix(header, "v1 ", "v2 "),
                 body,
                 fields.ts
               )

      assert {:ok, read, _args} = WorkerWire.read_request_body(WorkerAPI, Jason.decode!(body))
      assert Atom.to_string(read) == callback
    end
  end

  test "every answer and refusal reads as what it is" do
    for %{"callback" => callback, "answer" => answer, "refusals" => refusals} <-
          @vectors["requests"] do
      assert {:ok, value} = WorkerWire.read_answer(Jason.decode!(answer))

      case callback do
        "status" -> assert {:ok, _status} = WorkerAPI.read_status(value)
        _start_or_kill -> assert value == true
      end

      for %{"status" => status, "answer" => refused, "why" => why} <- refusals do
        assert {:error, name, fields} = WorkerWire.read_answer(Jason.decode!(refused)), why
        assert status in [200, 401, 503], why

        # A 503 is the worker service's refusal of a start only with a
        # sentence, or for room with what holds the memory; without either
        # it is a lost answer.
        if status == 503 do
          assert callback == "start" and name in ["unavailable", "no_memory"], why

          case name do
            # held and nothing beside it is a refusal for room; any other
            # member beside it makes the answer lost.
            "no_memory" ->
              assert {:ok, _held} = Prima.LocusPool.read_held(fields["held"]), why
              assert Map.keys(fields) == ["held"] or why =~ "lost", why

            # A refusal as a status carries it, its reason and its
            # sentence, and nothing beside them; anything else is lost.
            "unavailable" ->
              assert match?({:ok, _refusal}, WorkerAPI.read_refusal(fields)) ==
                       not (why =~ "lost"),
                     why
          end
        end
      end
    end
  end

  test "the vectors' body bound and window are the wire's" do
    assert @vectors["max_body_bytes"] === Prima.HostAPI.max_body_bytes()
    assert @vectors["window_ms"] === WorkerAuth.window_ms()
  end

  test "the keeper's refusal of a runner is held as the reason, sentence and held its vector names" do
    assert length(@vectors["keeper_refusals"]) >= 9

    for c <- @vectors["keeper_refusals"] do
      refused =
        case c["code"] do
          "memory_unavailable" -> :memory_unavailable
          "no_memory" -> {:no_memory, Map.fetch!(c, "held")}
          nil -> :timeout
          code -> code
        end

      expected =
        %{reason: c["reason"], message: c["message"]}
        |> then(&if Map.has_key?(c, "held"), do: Map.put(&1, :held, c["held"]), else: &1)

      assert WorkerAPI.keeper_refusal(refused) === expected, c["why"]
      assert WorkerAPI.valid_refusal_message?(c["message"]), c["why"]

      # The 503 a start refused for it is answered: held alone for room,
      # the refusal's reason and sentence for any other, read back as the
      # refusal it is.
      answer =
        case refused do
          {:no_memory, held} -> WorkerWire.error(:no_memory, %{"held" => held})
          _other -> WorkerWire.error(:unavailable, WorkerAPI.refusal_to_wire(expected))
        end

      assert Jason.encode!(answer) == c["answer"], c["why"]

      case WorkerWire.read_answer(Jason.decode!(c["answer"])) do
        {:error, "no_memory", %{"held" => held}} ->
          assert held == c["held"], c["why"]

        {:error, "unavailable", fields} ->
          assert {:ok, expected} == WorkerAPI.read_refusal(fields)
      end
    end
  end

  test "a report carries the refusal codes its vector names, and no other" do
    %{"carried" => carried, "not_carried" => not_carried} = @vectors["report_refusals"]
    assert carried != [] and not_carried != []
    for code <- carried, do: assert(is_binary(WorkerAPI.runner_refusal(code)), code)
    for code <- not_carried, do: assert(WorkerAPI.runner_refusal(code) === nil, code)
  end

  # How many runs a machine runs at once is that machine's own setting,
  # which CYFR does not know, so a refusal for want of a runner says it is
  # full and names no count; every refusal's words stand alone.
  test "a run refused for want of a runner says its machine is full, and names no count" do
    assert WorkerAPI.runner_refusal("capacity") ==
             "Nothing ran: the machine that would run it is already running as many runs " <>
               "at once as it can. Try again shortly."

    for code <- ~w(capacity memory_unavailable exec_failed guard_unavailable hosts_unresolved) do
      sentence = WorkerAPI.runner_refusal(code)
      assert sentence =~ ~r/\ANothing ran: .+\.\z/, code
      refute sentence =~ ~r/CYFR already/, code
      refute sentence =~ ~r/[0-9]/, code

      for word <- ~w(pool ledger place runner warm uid worker),
          do: refute(sentence =~ ~r/\b#{word}/i, word)
    end
  end
end
