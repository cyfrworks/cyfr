# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WorkerAuthTest do
  @moduledoc """
  The worker key schedule and headers. Every key, canonical string, header,
  sealed value and assignment token reproduces the shared vectors
  (`tests/fixtures/worker_auth.json`). Every derived key is distinct per
  label, per worker service and per attempt field. A host call verifies
  against the root at the verifying member's standing and is refused, in
  order, when its timestamp is outside the 30-second window, when its MAC
  is forged or made with any key but its attempt's call key, when its
  generation is not that member's current one, and when it names another
  member — the call belongs to the member that issued its attempt, and a
  peer answers none of it, not even a renewal it could write from the
  rows. A worker service's keys are its own: its reports verify only
  as its own, and attempt keys sealed for it open only under its seal key,
  as the attempt they name. A sealed host call body or answer opens only as
  the direction and the call it was sealed for.
  """
  use ExUnit.Case, async: true

  alias Prima.{Assignment, MacEnvelope, WorkerAuth}

  @vectors Path.expand("../../../../tests/fixtures/worker_auth.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @root :binary.list_to_bin(Enum.to_list(0..31))
  @now 1_789_305_249_602
  @body ~s({"attempts":["att_1"]})
  @service "wrk_4f3c2a1e9d8b7c6a"
  @boot "boot_01a09fee-2e4f-7a5b-9c6d-7e8f9a0b1c2d"
  @member "cyfr@10.0.0.1#boot_01a09fee-5d7e-7f80-91a2-b3c4d5e6f708"
  @peer "cyfr@10.0.0.2#boot_01a09fee-6e8f-7091-a2b3-c4d5e6f70819"

  @attempt %{
    athanor_id: "ath_01a09fee-045b-770b-b745-a62792bb8798",
    execution_id: "exec_01a09fee-07cc-791f-a598-e7f90608c9e2",
    attempt: "att_01a09fee-0a31-7a2b-8f0c-3d1e5b7c9a42",
    fence: 2,
    generation: 7,
    service: @service
  }

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
  defp unhex(text), do: Base.decode16!(text, case: :lower)

  defp call(overrides \\ %{}) do
    @attempt
    |> Map.merge(%{
      boot: @boot,
      runner: "run_4f3c2a1e",
      member: @member,
      ts: @now,
      nonce: "n_7d3e9a"
    })
    |> Map.merge(overrides)
  end

  defp keys!(attempt) do
    {:ok, keys} = WorkerAuth.attempt_keys(@root, attempt)
    keys
  end

  defp worker_key!(worker \\ @service) do
    {:ok, key} = WorkerAuth.worker_key(@root, worker)
    key
  end

  defp call_header!(call, key \\ nil, body \\ @body) do
    {:ok, header} = WorkerAuth.host_call_header(key || keys!(call).call, call, body)
    header
  end

  @iv :binary.copy(<<9>>, 12)

  defp sealed!(attempt \\ @attempt, iv \\ @iv) do
    seal_key = WorkerAuth.dispatch_seal_key(worker_key!(attempt.service))
    {:ok, sealed} = WorkerAuth.seal_attempt_keys(seal_key, keys!(attempt), iv)
    sealed
  end

  defp verify(header, opts \\ []) do
    WorkerAuth.verify_host_call(
      @root,
      header,
      Keyword.get(opts, :body, @body),
      Keyword.get(opts, :now, @now),
      standing(opts)
    )
  end

  defp standing(opts \\ []) do
    %{
      generation: Keyword.get(opts, :generation, 7),
      member: Keyword.get(opts, :member, @member)
    }
  end

  # The vector file's attempt members, by the atom each is keyed by here: a
  # name outside this map fails the setup rather than minting an atom.
  @vector_attempt_names %{
    "athanor_id" => :athanor_id,
    "execution_id" => :execution_id,
    "attempt" => :attempt,
    "fence" => :fence,
    "generation" => :generation,
    "service" => :service
  }

  describe "the shared vectors" do
    setup do
      v = @vectors

      attempt =
        Map.new(v["attempt"], fn {name, value} ->
          {Map.fetch!(@vector_attempt_names, name), value}
        end)

      {:ok, v: v, root: unhex(v["root_hex"]), attempt: attempt}
    end

    test "every key derives as the vectors say", %{v: v, root: root, attempt: attempt} do
      keys = v["keys"]
      {:ok, worker_key} = WorkerAuth.worker_key(root, v["service"])

      assert hex(WorkerAuth.assign_key(root)) == keys["assign_hex"]
      assert hex(worker_key) == keys["worker_hex"]
      assert hex(WorkerAuth.dispatch_key(worker_key)) == keys["dispatch_hex"]
      assert hex(WorkerAuth.dispatch_seal_key(worker_key)) == keys["dispatch_seal_hex"]

      assert {:ok, %{call: call_key, seal: seal_key, attempt: ^attempt}} =
               WorkerAuth.attempt_keys(root, attempt)

      assert {:ok, ^call_key} = WorkerAuth.attempt_call_key(root, attempt)
      assert {:ok, ^seal_key} = WorkerAuth.attempt_seal_key(root, attempt)
      assert hex(call_key) == keys["attempt_call_hex"]
      assert hex(seal_key) == keys["attempt_seal_hex"]
    end

    test "a host call's canonical string, header and MAC match", %{v: v, attempt: attempt} do
      c = v["call"]

      call =
        Map.merge(attempt, %{
          boot: v["boot"],
          runner: c["runner"],
          member: v["member"],
          ts: c["ts"],
          nonce: c["nonce"]
        })

      call_key = unhex(v["keys"]["attempt_call_hex"])

      assert {:ok, c["header"]} == WorkerAuth.host_call_header(call_key, call, c["body"])
      assert_mac(call_key, c["canonical"], c["header"])
      assert c["canonical"] =~ Prima.Digest.sha256_hex(c["body"])

      root = unhex(v["root_hex"])
      standing = %{generation: attempt.generation, member: v["member"]}

      assert {:ok, ^call} =
               WorkerAuth.verify_host_call(root, c["header"], c["body"], c["ts"], standing)

      assert {:error, :member_mismatch} =
               WorkerAuth.verify_host_call(root, c["header"], c["body"], c["ts"], %{
                 standing
                 | member: @peer
               })
    end

    test "a report's and a request's canonical strings, headers and MACs match",
         %{v: v, root: root} do
      dispatch_key = unhex(v["keys"]["dispatch_hex"])

      for {kind, header_fun} <- [
            {"report", &WorkerAuth.report_header/3},
            {"request", &WorkerAuth.request_header/3}
          ] do
        d = v[kind]
        fields = %{service: v["service"], boot: v["boot"], ts: d["ts"], nonce: d["nonce"]}

        assert {:ok, d["header"]} == header_fun.(dispatch_key, fields, d["body"])
        assert_mac(dispatch_key, d["canonical"], d["header"])
      end

      r = v["report"]
      assert {:ok, _} = WorkerAuth.verify_report(root, r["header"], r["body"], r["ts"])
      q = v["request"]
      assert {:ok, _} = WorkerAuth.verify_request(dispatch_key, q["header"], q["body"], q["ts"])
    end

    test "sealed attempt keys and sealed host calls reproduce and open",
         %{v: v, attempt: attempt} do
      keys = %{
        attempt: attempt,
        call: unhex(v["keys"]["attempt_call_hex"]),
        seal: unhex(v["keys"]["attempt_seal_hex"])
      }

      dseal = unhex(v["keys"]["dispatch_seal_hex"])
      s = v["sealed_attempt_keys"]

      assert {:ok, s["sealed"]} == WorkerAuth.seal_attempt_keys(dseal, keys, unhex(s["iv_hex"]))
      assert {:ok, ^keys} = WorkerAuth.open_attempt_keys(dseal, s["sealed"])

      c = v["call"]

      call =
        Map.merge(attempt, %{
          boot: v["boot"],
          runner: c["runner"],
          member: v["member"],
          ts: c["ts"],
          nonce: c["nonce"]
        })

      sc = v["sealed_call"]

      assert {:ok, sc["body_sealed"]} ==
               WorkerAuth.seal_call(keys.seal, :body, call, c["body"], unhex(sc["body_iv_hex"]))

      assert {:ok, sc["answer_sealed"]} ==
               WorkerAuth.seal_call(
                 keys.seal,
                 :answer,
                 call,
                 sc["answer"],
                 unhex(sc["answer_iv_hex"])
               )

      assert {:ok, c["body"]} == WorkerAuth.open_call(keys.seal, :body, call, sc["body_sealed"])

      assert {:ok, sc["answer"]} ==
               WorkerAuth.open_call(keys.seal, :answer, call, sc["answer_sealed"])
    end

    test "the assignment token is its payload MAC'd with the assign key", %{v: v, root: root} do
      a = v["assignment"]
      assign_key = WorkerAuth.assign_key(root)
      member = v["member"]
      host_url = v["host_url"]

      assert Base.url_encode64(:crypto.mac(:hmac, :sha256, assign_key, a["payload"]),
               padding: false
             ) == a["mac"]

      assert a["token"] == Base.url_encode64(a["payload"], padding: false) <> "." <> a["mac"]
      assert {:ok, assignment} = Assignment.verify(a["token"], assign_key, a["now"])
      assert {:ok, a["token"]} == Assignment.sign(assignment, assign_key)

      # The member a host call names is the member its assignment was
      # issued by, and the address is inside the same MAC.
      assert %Assignment{member: ^member, host_url: ^host_url} = assignment
      assert {:ok, a["payload"]} == Prima.JCS.encode(Jason.decode!(a["payload"]))
    end

    test "every assignment read reads as its payload, and every refused one with its reason",
         %{v: v} do
      %{"valid" => valid, "invalid" => invalid} = v["assignment_reads"]

      assert length(valid) >= 6 and length(invalid) >= 50

      for c <- valid do
        assert %{"why" => why, "token" => token, "payload" => payload} = c
        assert map_size(c) == 3, why
        assert {:ok, %Assignment{} = read} = Assignment.read(token), why
        assert read_wire(read) === payload, why
      end

      for c <- invalid do
        assert %{"why" => why, "token" => token, "reason" => reason} = c
        assert map_size(c) == 3, why
        assert Assignment.read(token) === {:error, String.to_existing_atom(reason)}, why
      end
    end

    test "every valid root text decodes to the root, and every invalid one is refused",
         %{v: v, root: root} do
      for text <- v["root_text"]["valid"],
          do: assert({:ok, ^root} = MacEnvelope.decode_root(text))

      for text <- v["root_text"]["invalid"],
          do: assert(:error = MacEnvelope.decode_root(text), inspect(text))

      assert :error = MacEnvelope.decode_root(nil)
    end
  end

  # A verified header's fields as the vector spells them, string-keyed.
  defp verified({:ok, fields, hash}),
    do: %{
      "fields" => Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end),
      "body_hash" => hash
    }

  defp verified({:error, reason}), do: %{"error" => Atom.to_string(reason)}

  defp verify_kind("call", v, header, now),
    do:
      WorkerAuth.verify_host_call_header_under(
        unhex(v["keys"]["attempt_call_hex"]),
        header,
        now
      )

  defp verify_kind("request", v, header, now),
    do: WorkerAuth.verify_request_header(unhex(v["keys"]["dispatch_hex"]), header, now)

  defp verify_kind("report", v, header, now),
    do: WorkerAuth.verify_report_header(unhex(v["root_hex"]), header, now)

  describe "the header, verification and seal vectors" do
    test "every header of every kind reads by its grammar, or is refused as the vector says" do
      v = @vectors
      %{"accepted" => accepted, "refused" => refused} = v["headers"]
      assert length(accepted) >= 15 and length(refused) >= 90

      for c <- accepted ++ refused ++ v["verify"] do
        expected = Map.take(c, ~w(fields body_hash error))

        assert verified(verify_kind(c["kind"], v, c["header"], c["now"])) === expected,
               "#{c["kind"]}: #{c["why"]}"
      end

      for %{"error" => error} <- refused, do: assert(error in ~w(malformed unknown_version))
    end

    test "the window is inclusive: a header a window from the clock verifies, one past it is refused" do
      kinds = @vectors["verify"] |> Enum.map(& &1["kind"]) |> Enum.uniq() |> Enum.sort()
      assert kinds === ~w(call report request)

      for kind <- kinds do
        cases = Enum.filter(@vectors["verify"], &(&1["kind"] == kind))
        assert Enum.count(cases, &(&1["why"] =~ "a window" and &1["error"] == nil)) == 2

        assert Enum.count(
                 cases,
                 &(&1["why"] =~ "past a window" and &1["error"] == "outside_window")
               ) == 2
      end
    end

    test "a body is held to the hash its verified header named" do
      assert length(@vectors["body_checks"]) >= 3

      for c <- @vectors["body_checks"] do
        expected = if c["error"], do: {:error, String.to_existing_atom(c["error"])}, else: :ok

        assert WorkerAuth.verify_body(c["body_hash"], Base.decode64!(c["body_b64"])) === expected,
               c["why"]
      end
    end

    test "the tokens a worker service reads apart from the crate are read and refused as Prima reads them" do
      %{"refused" => refused, "read" => read, "carried" => carried} =
        @vectors["assignment_service_reads"]

      assert length(refused) >= 15 and length(carried) >= 8 and length(read) >= 4

      # Each case is its why and token; the one marker, go, is on a read
      # case alone, and names the Go reader's refusal.
      for c <- refused ++ carried do
        assert %{"token" => token, "why" => why} = c
        assert map_size(c) == 2, why
        assert {:error, :malformed} = Assignment.read(token), why
      end

      for c <- read do
        assert %{"token" => token, "why" => why} = c

        case Map.keys(c) |> Enum.sort() do
          ~w(token why) -> :ok
          ~w(go token why) -> assert c["go"] === %{"error" => "malformed"}, why
        end

        assert {:ok, %Assignment{}} = Assignment.read(token), why
      end

      assert Enum.count(read, &Map.has_key?(&1, "go")) == 1
    end

    test "every sealed attempt keys open as the attempt they name, or are refused" do
      dseal = unhex(@vectors["keys"]["dispatch_seal_hex"])
      assert length(@vectors["open_attempt_keys"]) >= 25

      for c <- @vectors["open_attempt_keys"] do
        answer =
          case WorkerAuth.open_attempt_keys(dseal, c["sealed"]) do
            {:ok, %{attempt: attempt, call: call, seal: seal}} ->
              %{
                "attempt" => Map.new(attempt, fn {k, v} -> {Atom.to_string(k), v} end),
                "call_hex" => hex(call),
                "seal_hex" => hex(seal)
              }

            {:error, reason} ->
              %{"error" => Atom.to_string(reason)}
          end

        assert answer === Map.take(c, ~w(attempt call_hex seal_hex error)), c["why"]
      end
    end

    test "every sealed host call opens as the direction and call it was sealed for, or is refused" do
      seal = unhex(@vectors["keys"]["attempt_seal_hex"])
      assert length(@vectors["open_call"]) >= 12

      for c <- @vectors["open_call"] do
        call = Map.new(c["call"], fn {k, v} -> {String.to_existing_atom(k), v} end)
        direction = String.to_existing_atom(c["direction"])

        answer =
          case WorkerAuth.open_call(seal, direction, call, c["sealed"]) do
            {:ok, plain} -> %{"plaintext_b64" => Base.encode64(plain)}
            {:error, reason} -> %{"error" => Atom.to_string(reason)}
          end

        assert answer === Map.take(c, ~w(plaintext_b64 error)), c["why"]
      end
    end
  end

  # A read assignment as its payload spells it: every member it carries,
  # none for an absent optional one.
  defp read_wire(%Assignment{} = read) do
    reagent =
      %{
        "ref" => read.reagent.ref,
        "digest" => read.reagent.digest,
        "declared_needs" => read.reagent.declared_needs,
        "activation_digest" => read.reagent.activation_digest,
        # None is no member.
        "libraries" => Map.get(read.reagent, :libraries)
      }

    step = read.step && %{"id" => read.step.id, "generation" => read.step.generation}

    read
    |> Map.from_struct()
    |> Map.merge(%{
      actor: Prima.Actor.to_wire(read.actor),
      reagent: reagent,
      step: step
    })
    |> Map.new(fn {name, value} -> {Atom.to_string(name), without_nil(value)} end)
    |> Map.reject(fn {_name, value} -> value == nil end)
  end

  defp without_nil(%{} = map), do: map |> Map.reject(fn {_k, v} -> v == nil end)
  defp without_nil(value), do: value

  defp assert_mac(key, canonical, header) do
    [_signed, mac] = String.split(header, " mac=")
    assert Base.url_encode64(:crypto.mac(:hmac, :sha256, key, canonical), padding: false) == mac
  end

  describe "key schedule" do
    test "every key is 32 bytes, stable, and distinct per label" do
      keys = keys!(@attempt)
      worker_key = worker_key!()

      all = [
        WorkerAuth.assign_key(@root),
        worker_key,
        WorkerAuth.dispatch_key(worker_key),
        WorkerAuth.dispatch_seal_key(worker_key),
        keys.call,
        keys.seal
      ]

      assert Enum.all?(all, &(byte_size(&1) == 32))
      assert Enum.uniq(all) == all
      refute @root in all
      assert WorkerAuth.assign_key(@root) == WorkerAuth.assign_key(@root)

      other_root = :binary.list_to_bin(Enum.to_list(1..32))
      refute WorkerAuth.assign_key(other_root) == WorkerAuth.assign_key(@root)
    end

    test "a worker service's keys are distinct per worker service" do
      [mine, theirs] = for worker <- [@service, "wrk_other"], do: worker_key!(worker)

      refute mine == theirs
      refute WorkerAuth.dispatch_key(mine) == WorkerAuth.dispatch_key(theirs)
      refute WorkerAuth.dispatch_seal_key(mine) == WorkerAuth.dispatch_seal_key(theirs)
    end

    test "an attempt's keys are distinct per attempt field and ignore the rest" do
      base = keys!(@attempt)

      variants = [
        athanor_id: "ath_other",
        execution_id: "exec_other",
        attempt: "att_other",
        fence: 3,
        generation: 8,
        service: "wrk_other"
      ]

      others = for {field, value} <- variants, do: keys!(Map.put(@attempt, field, value))
      calls = Enum.map([base | others], & &1.call)
      seals = Enum.map([base | others], & &1.seal)

      assert Enum.uniq(calls) == calls
      assert Enum.uniq(seals) == seals
      assert %{call: call, seal: seal} = keys!(call(%{runner: "run_other", ts: 1, nonce: "n_o"}))
      assert {call, seal} == {base.call, base.seal}
    end

    test "an attempt's keys and a worker key refuse an invalid field" do
      assert {:error, {:invalid_field, :fence}} =
               WorkerAuth.attempt_keys(@root, %{@attempt | fence: -1})

      assert {:error, {:invalid_field, :athanor_id}} =
               WorkerAuth.attempt_call_key(@root, %{@attempt | athanor_id: "ath 1"})

      assert {:error, {:invalid_field, :service}} =
               WorkerAuth.attempt_seal_key(@root, Map.delete(@attempt, :service))

      assert {:error, {:invalid_field, :service}} = WorkerAuth.worker_key(@root, "wrk 1")
    end
  end

  describe "host call" do
    test "verifies against the root, answering its fields" do
      call = call()
      header = call_header!(call)

      assert header =~
               ~r/\Av1 kind=call athanor_id=ath_\S+ execution_id=\S+ attempt=\S+ fence=2 generation=7 service=wrk_4f3c2a1e9d8b7c6a boot=boot_01a09fee-2e4f-7a5b-9c6d-7e8f9a0b1c2d runner=run_4f3c2a1e member=\S+ ts=1789305249602 nonce=n_7d3e9a body=[0-9a-f]{64} mac=\S+\z/

      assert {:ok, ^call} = verify(header)
    end

    test "is refused when its timestamp is outside the window, on either side" do
      header = call_header!(call())

      assert {:ok, _} = verify(header, now: @now + 30_000)
      assert {:ok, _} = verify(header, now: @now - 30_000)
      assert {:error, :outside_window} = verify(header, now: @now + 30_001)
      assert {:error, :outside_window} = verify(header, now: @now - 30_001)
    end

    test "is refused when its MAC is forged" do
      call = call()
      header = call_header!(call)
      forged_mac = Base.url_encode64(:binary.copy(<<0>>, 32), padding: false)
      [signed, _mac] = String.split(header, "mac=")

      assert {:error, :bad_mac} = verify(signed <> "mac=" <> forged_mac)
      assert {:error, :bad_mac} = verify(header, body: ~s({"attempts":["att_2"]}))
      assert {:error, :bad_mac} = verify(String.replace(header, "fence=2", "fence=3"))

      assert {:error, :bad_mac} =
               verify(String.replace(header, "runner=run_4f3c2a1e", "runner=run_x"))

      assert {:error, :bad_mac} =
               verify(String.replace(header, "service=#{@service}", "service=wrk_other"))

      assert {:error, :bad_mac} = verify(String.replace(header, "nonce=n_7d3e9a", "nonce=n_x"))
      assert {:error, :bad_mac} = verify(String.replace(header, @member, @peer))

      assert {:error, :bad_mac} =
               verify(String.replace(header, "ts=1789305249602", "ts=1789305249603"))
    end

    test "is refused when signed with another attempt's or another worker service's call key" do
      for other <- [
            %{@attempt | attempt: "att_other"},
            %{@attempt | fence: 3},
            %{@attempt | service: "wrk_other"}
          ] do
        assert {:error, :bad_mac} = verify(call_header!(call(), keys!(other).call))
      end
    end

    test "is refused when signed with its own seal key, or a worker, dispatch or assign key" do
      worker_key = worker_key!()

      for key <- [
            keys!(@attempt).seal,
            worker_key,
            WorkerAuth.dispatch_key(worker_key),
            WorkerAuth.dispatch_seal_key(worker_key),
            WorkerAuth.assign_key(@root),
            @root
          ] do
        assert {:error, :bad_mac} = verify(call_header!(call(), key))
      end
    end

    test "is refused at another generation, even with its own generation's key" do
      previous = call(%{generation: 6})

      assert {:error, :generation_mismatch} = verify(call_header!(previous))
      assert {:error, :generation_mismatch} = verify(call_header!(call()), generation: 8)
    end

    test "is refused by a member it does not name, whatever it asks for" do
      # The same signed call, verified by two members. A peer at the same
      # generation — which every member of a freshly formed cell is —
      # refuses it, so a renewal it could have written from the rows is
      # refused with everything else.
      header = call_header!(call())

      assert {:ok, _} = verify(header)
      assert {:error, :member_mismatch} = verify(header, member: @peer)

      # And a call addressed to the peer is not answered here either.
      assert {:error, :member_mismatch} = verify(call_header!(call(%{member: @peer})))
    end

    test "checks the window before the MAC, the MAC before the generation, and the generation before the member" do
      forged = call_header!(call(%{generation: 6}), WorkerAuth.assign_key(@root))

      assert {:error, :outside_window} = verify(forged, now: @now + 60_000)
      assert {:error, :bad_mac} = verify(forged)

      # A stale generation of this member reads as the stale call it is,
      # not as a misrouted one.
      assert {:error, :generation_mismatch} =
               verify(call_header!(call(%{generation: 6, member: @peer})), generation: 6 + 1)
    end

    test "is refused when the header is not one well-formed host-call header" do
      header = call_header!(call())

      assert {:error, :malformed} = verify(nil)
      assert {:error, :malformed} = verify("")
      assert {:error, :malformed} = verify(String.replace(header, "kind=call", "kind=request"))
      assert {:error, :malformed} = verify(String.replace(header, "fence=2", "fence=02"))
      assert {:error, :malformed} = verify(String.replace(header, " runner=run_4f3c2a1e", ""))
      assert {:error, :malformed} = verify(String.replace(header, " service=#{@service}", ""))
      assert {:error, :malformed} = verify(String.replace(header, " member=#{@member}", ""))
      assert {:error, :malformed} = verify(header <> " nonce=n_again")
    end
  end

  describe "sealed attempt keys" do
    test "open under the dispatch seal key of the worker service they name, as their attempt" do
      seal_key = WorkerAuth.dispatch_seal_key(worker_key!())
      keys = keys!(@attempt)

      assert {:ok, ^keys} = WorkerAuth.open_attempt_keys(seal_key, sealed!())

      assert sealed!() == sealed!()
      refute sealed!() == sealed!(@attempt, :binary.copy(<<1>>, 12))

      for key <- [keys.call, keys.seal],
          do: refute(sealed!() =~ Base.url_encode64(key, padding: false))
    end

    test "do not open under another worker service's seal key, or any other key" do
      other_root = :binary.list_to_bin(Enum.to_list(1..32))
      mine = worker_key!()
      theirs = worker_key!("wrk_other")
      {:ok, elsewhere} = WorkerAuth.worker_key(other_root, @service)

      for key <- [
            WorkerAuth.dispatch_seal_key(theirs),
            WorkerAuth.dispatch_key(mine),
            mine,
            WorkerAuth.assign_key(@root),
            keys!(@attempt).seal,
            WorkerAuth.dispatch_seal_key(elsewhere)
          ] do
        assert {:error, :unsealable} = WorkerAuth.open_attempt_keys(key, sealed!())
      end
    end

    test "do not open as another attempt or worker service, or once their seal was changed" do
      seal_key = WorkerAuth.dispatch_seal_key(worker_key!())
      [named, box] = String.split(sealed!(), ".")

      renamed = fn field, value ->
        @attempt
        |> Map.new(fn {name, v} -> {Atom.to_string(name), v} end)
        |> Map.put(field, value)
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)
      end

      <<first, rest::binary>> = Base.url_decode64!(box, padding: false)
      flipped = Base.url_encode64(<<Bitwise.bxor(first, 1), rest::binary>>, padding: false)

      for sealed <- [
            renamed.("fence", 3) <> "." <> box,
            renamed.("service", "wrk_other") <> "." <> box,
            named <> "." <> flipped,
            named <> "." <> box <> "." <> box,
            box,
            "!!!." <> box,
            "",
            nil
          ] do
        assert {:error, :unsealable} = WorkerAuth.open_attempt_keys(seal_key, sealed),
               inspect(sealed)
      end
    end

    test "refuse an attempt with an invalid field" do
      seal_key = WorkerAuth.dispatch_seal_key(worker_key!())
      keys = keys!(@attempt)

      assert {:error, {:invalid_field, :attempt}} =
               WorkerAuth.seal_attempt_keys(seal_key, %{
                 keys
                 | attempt: %{@attempt | attempt: "att 1"}
               })
    end
  end

  describe "sealed host calls" do
    test "open only as the direction and the call they were sealed for" do
      %{seal: seal, call: call_key} = keys!(@attempt)
      call = call()
      {:ok, body} = WorkerAuth.seal_call(seal, :body, call, @body)
      {:ok, answer} = WorkerAuth.seal_call(seal, :answer, call, ~s({"ok":true}))

      assert {:ok, @body} = WorkerAuth.open_call(seal, :body, call, body)
      assert {:ok, ~s({"ok":true})} = WorkerAuth.open_call(seal, :answer, call, answer)
      refute body =~ "attempts"

      assert {:error, :unsealable} = WorkerAuth.open_call(seal, :answer, call, body)
      assert {:error, :unsealable} = WorkerAuth.open_call(seal, :body, call, answer)
      assert {:error, :unsealable} = WorkerAuth.open_call(call_key, :body, call, body)

      for other <- [
            call(%{nonce: "n_other"}),
            call(%{ts: @now + 1}),
            call(%{runner: "run_x"}),
            call(%{member: @peer})
          ] do
        assert {:error, :unsealable} = WorkerAuth.open_call(seal, :body, other, body)
      end

      assert {:error, :unsealable} = WorkerAuth.open_call(seal, :body, call, nil)
    end
  end

  describe "sealed answer frames" do
    @call_id "AAECAwQFBgcICQoLDA0ODw"
    @other_call_id "ICEiIyQlJicoKSorLC0uLw"

    defp frame!(seal, seq, kind, plaintext, call_id \\ @call_id) do
      iv = :binary.copy(<<seq>>, 12)
      {:ok, frame} = WorkerAuth.seal_frame(seal, :answer, call_id, seq, kind, plaintext, iv)
      frame
    end

    defp body(<<_length::32, frame::binary>>), do: frame

    test "the vectors' frames reproduce, each a length, a kind byte and a sealed value" do
      %{"call_id" => call_id, "label" => label, "frames" => frames} = @vectors["sealed_frames"]
      seal = unhex(@vectors["keys"]["attempt_seal_hex"])
      assert label == "cyfr-locus/v1/runtime/frame-answer"

      reader =
        Enum.reduce(frames, WorkerAuth.frame_reader(seal, call_id), fn frame, reader ->
          kind = String.to_existing_atom(frame["kind"])
          plaintext = Base.decode64!(frame["plaintext_b64"])
          bytes = unhex(frame["frame_hex"])

          assert {:ok, ^bytes} =
                   WorkerAuth.seal_frame(
                     seal,
                     :answer,
                     call_id,
                     frame["seq"],
                     kind,
                     plaintext,
                     unhex(frame["iv_hex"])
                   )

          <<length::32, byte, sealed::binary>> = bytes
          assert length == byte_size(bytes) - 4 and sealed == frame["sealed"]
          assert byte == %{head: ?h, chunk: ?c, end: ?e, error: ?x}[kind]

          assert {:ok, ^plaintext} =
                   WorkerAuth.open_frame(seal, :answer, call_id, frame["seq"], kind, sealed)

          assert {:ok, _read, reader} = WorkerAuth.read_frame(reader, body(bytes))
          reader
        end)

      assert reader.state == :done
    end

    test "open only as the call, place and kind they were sealed for" do
      %{seal: seal, call: call_key} = keys!(@attempt)
      <<_length::32, ?h, sealed::binary>> = frame!(seal, 0, :head, "{}")

      assert {:ok, "{}"} = WorkerAuth.open_frame(seal, :answer, @call_id, 0, :head, sealed)

      for {call_id, seq, kind, key} <- [
            {@other_call_id, 0, :head, seal},
            {@call_id, 1, :head, seal},
            {@call_id, 0, :error, seal},
            {@call_id, 0, :head, call_key}
          ] do
        assert {:error, :unsealable} =
                 WorkerAuth.open_frame(key, :answer, call_id, seq, kind, sealed)
      end

      # A frame is not a sealed host call answer, nor one a frame.
      {:ok, answer} = WorkerAuth.seal_call(seal, :answer, call(), "{}")

      assert {:error, :unsealable} =
               WorkerAuth.open_frame(seal, :answer, @call_id, 0, :head, answer)

      assert {:error, :unsealable} = WorkerAuth.open_call(seal, :answer, call(), sealed)
    end

    test "read in order: a head or an error first, chunks, then one end or error, then nothing" do
      %{seal: seal} = keys!(@attempt)
      head = WorkerAuth.head_plaintext(200, [{"content-type", "text/plain"}])
      reader = WorkerAuth.frame_reader(seal, @call_id)

      stream =
        frame!(seal, 0, :head, head) <>
          frame!(seal, 1, :chunk, "hello ") <>
          frame!(seal, 2, :chunk, "world") <> frame!(seal, 3, :end, "")

      assert {:ok, frames, "", %{state: :done}} = WorkerAuth.read_frames(reader, stream)

      assert frames == [
               %{kind: :head, status: 200, headers: [{"content-type", "text/plain"}]},
               %{kind: :chunk, body: "hello "},
               %{kind: :chunk, body: "world"},
               %{kind: :end}
             ]

      # A stream split anywhere waits for the rest of its frame.
      <<first::binary-size(9), rest::binary>> = stream
      assert {:ok, [], ^first, ^reader} = WorkerAuth.read_frames(reader, first)
      assert {:ok, ^frames, "", _reader} = WorkerAuth.read_frames(reader, first <> rest)

      error = WorkerAuth.error_plaintext("timeout", "The upstream did not answer in time.")

      for {name, frames, refusal} <- [
            {"chunk first", [frame!(seal, 0, :chunk, "x")], :out_of_sequence},
            {"end first", [frame!(seal, 0, :end, "")], :out_of_sequence},
            {"two heads", [frame!(seal, 0, :head, head), frame!(seal, 1, :head, head)],
             :out_of_sequence},
            {"after an error", [frame!(seal, 0, :error, error), frame!(seal, 1, :head, head)],
             :out_of_sequence},
            {"a skipped seq", [frame!(seal, 0, :head, head), frame!(seal, 2, :chunk, "x")],
             :unsealable},
            {"another call", [frame!(seal, 0, :head, head, @other_call_id)], :unsealable},
            {"a head that is no head", [frame!(seal, 0, :head, ~s({"status":200}))], :malformed},
            {"a status out of range", [frame!(seal, 0, :head, ~s({"status":99,"headers":[]}))],
             :malformed},
            {"an end with a body", [frame!(seal, 0, :head, head), frame!(seal, 1, :end, "x")],
             :malformed},
            {"an error that is no error", [frame!(seal, 0, :error, "boom")], :malformed}
          ] do
        assert {:error, ^refusal} = WorkerAuth.read_frames(reader, Enum.join(frames)), name
      end
    end

    test "are bounded: a chunk's body, a frame and an error's sentence" do
      %{seal: seal} = keys!(@attempt)
      max_chunk = WorkerAuth.max_chunk_bytes()
      assert WorkerAuth.max_frame_bytes() == 65_536 and max_chunk == 32_768

      chunk = String.duplicate("a", max_chunk)
      framed = frame!(seal, 1, :chunk, chunk)
      assert byte_size(framed) - 4 <= WorkerAuth.max_frame_bytes()

      assert {:error, :frame_too_large} =
               WorkerAuth.seal_frame(
                 seal,
                 :answer,
                 @call_id,
                 1,
                 :chunk,
                 chunk <> "a",
                 :binary.copy(<<1>>, 12)
               )

      # A frame whose length is past the bound is refused as soon as the length is in.
      assert {:error, :frame_too_large} =
               WorkerAuth.read_frames(WorkerAuth.frame_reader(seal, @call_id), <<65_537::32>>)

      assert {:error, :frame_too_large} = WorkerAuth.split_frames(<<65_537::32, "h">>)
      assert {:error, :malformed} = WorkerAuth.split_frames(<<1::32, "h">>)

      assert_raise FunctionClauseError, fn ->
        WorkerAuth.error_plaintext("timeout", String.duplicate("e", 513))
      end

      assert WorkerAuth.frame_kinds() == [:head, :chunk, :end, :error]
    end

    test "a chunk's body bytes read from its sealed value's length, unopened; no other kind carries any" do
      %{seal: seal} = keys!(@attempt)

      for size <-
            Enum.uniq([0, 1, 2, 3, 4, 5, 31, 32, 33, 1000] ++ Enum.to_list(32_760..32_768)) do
        chunk = :crypto.strong_rand_bytes(size)

        assert WorkerAuth.frame_body_bytes(body(frame!(seal, 1, :chunk, chunk))) == size,
               "a chunk of #{size} bytes"
      end

      max = WorkerAuth.max_chunk_bytes()
      full = body(frame!(seal, 1, :chunk, String.duplicate("a", max)))
      assert WorkerAuth.frame_body_bytes(full) == max

      head = WorkerAuth.head_plaintext(200, [{"content-type", "text/plain"}])
      error = WorkerAuth.error_plaintext("timeout", "The upstream did not answer in time.")

      for {kind, plaintext} <- [{:head, head}, {:end, ""}, {:error, error}] do
        assert WorkerAuth.frame_body_bytes(body(frame!(seal, 0, kind, plaintext))) == 0,
               "a #{kind} frame"
      end

      # A value no seal produces carries nothing: one past a whole base64
      # quantum, or shorter than an IV and a tag.
      <<?c, sealed::binary>> = body(frame!(seal, 1, :chunk, "abc"))
      assert rem(byte_size(sealed <> "AAA"), 4) == 1
      assert WorkerAuth.frame_body_bytes(<<?c, sealed::binary, "AAA">>) == 0
      assert WorkerAuth.frame_body_bytes(<<?c, binary_part(sealed, 0, 36)::binary>>) == 0
      assert WorkerAuth.frame_body_bytes("c") == 0
    end

    test "a kind byte is bound and known" do
      %{seal: seal} = keys!(@attempt)
      <<length::32, ?h, sealed::binary>> = frame!(seal, 0, :head, "{}")
      reader = WorkerAuth.frame_reader(seal, @call_id)

      assert {:error, :unsealable} = WorkerAuth.read_frame(reader, <<?x, sealed::binary>>)
      assert {:error, :unknown_kind} = WorkerAuth.read_frame(reader, <<?z, sealed::binary>>)
      assert {:error, :malformed} = WorkerAuth.read_frame(reader, "h")
      assert length == 1 + byte_size(sealed)
    end
  end

  describe "WorkerAPI requests and reports" do
    @dispatch %{service: @service, boot: @boot, ts: @now, nonce: "n_1"}

    test "verify under the worker service's dispatch key as their own kind only" do
      key = WorkerAuth.dispatch_key(worker_key!())
      {:ok, request} = WorkerAuth.request_header(key, @dispatch, @body)
      {:ok, report} = WorkerAuth.report_header(key, @dispatch, @body)

      assert {:ok, @dispatch} = WorkerAuth.verify_request(key, request, @body, @now)
      assert {:ok, @dispatch} = WorkerAuth.verify_report(@root, report, @body, @now)
      assert {:error, :malformed} = WorkerAuth.verify_report(@root, request, @body, @now)
      assert {:error, :malformed} = WorkerAuth.verify_request(key, report, @body, @now)

      forged = String.replace(report, "kind=report", "kind=request")
      assert {:error, :bad_mac} = WorkerAuth.verify_request(key, forged, @body, @now)
    end

    test "a report signed by one worker service never verifies as another's" do
      theirs = WorkerAuth.dispatch_key(worker_key!("wrk_other"))

      {:ok, as_mine} = WorkerAuth.report_header(theirs, @dispatch, @body)
      assert {:error, :bad_mac} = WorkerAuth.verify_report(@root, as_mine, @body, @now)

      {:ok, own} = WorkerAuth.report_header(theirs, %{@dispatch | service: "wrk_other"}, @body)
      readdressed = String.replace(own, "service=wrk_other", "service=#{@service}")
      assert {:error, :bad_mac} = WorkerAuth.verify_report(@root, readdressed, @body, @now)
      assert {:ok, %{service: "wrk_other"}} = WorkerAuth.verify_report(@root, own, @body, @now)
    end

    test "are refused outside the window, over another body or under another key" do
      worker_key = worker_key!()
      key = WorkerAuth.dispatch_key(worker_key)
      {:ok, request} = WorkerAuth.request_header(key, @dispatch, @body)

      assert {:error, :outside_window} =
               WorkerAuth.verify_request(key, request, @body, @now + 30_001)

      assert {:error, :outside_window} =
               WorkerAuth.verify_request(key, request, @body, @now - 30_001)

      assert {:error, :bad_mac} = WorkerAuth.verify_request(key, request, "{}", @now)

      for other <- [
            WorkerAuth.assign_key(@root),
            WorkerAuth.dispatch_seal_key(worker_key),
            worker_key
          ] do
        assert {:error, :bad_mac} = WorkerAuth.verify_request(other, request, @body, @now)
      end

      {:ok, by_attempt} = WorkerAuth.request_header(keys!(@attempt).call, @dispatch, @body)
      assert {:error, :bad_mac} = WorkerAuth.verify_request(key, by_attempt, @body, @now)

      readdressed = String.replace(request, "service=#{@service}", "service=wrk_2")
      assert {:error, :bad_mac} = WorkerAuth.verify_request(key, readdressed, @body, @now)
    end
  end

  describe "header-first verification" do
    test "a host call's header names its body and verifies before the body is read" do
      call = call()
      header = call_header!(call)
      hash = Prima.Digest.sha256_hex(@body)

      assert header =~ " body=#{hash} mac="

      assert {:ok, ^call, ^hash} =
               WorkerAuth.verify_host_call_header(@root, header, @now, standing())

      assert :ok = WorkerAuth.verify_body(hash, @body)
      assert {:error, :bad_mac} = WorkerAuth.verify_body(hash, "{}")
      assert {:ok, ^call} = verify(header)
      assert {:error, :bad_mac} = verify(header, body: "{}")
    end

    test "refuses what the one-step verifier refuses, in the same order" do
      call = call()
      header = call_header!(call)

      assert {:error, :malformed} =
               WorkerAuth.verify_host_call_header(@root, "v1", @now, standing())

      assert {:error, :outside_window} =
               WorkerAuth.verify_host_call_header(@root, header, @now + 30_001, standing())

      forged = String.replace(header, "runner=run_4f3c2a1e", "runner=run_other")

      assert {:error, :bad_mac} =
               WorkerAuth.verify_host_call_header(@root, forged, @now, standing())

      other_body =
        String.replace(header, Prima.Digest.sha256_hex(@body), String.duplicate("0", 64))

      assert {:error, :bad_mac} =
               WorkerAuth.verify_host_call_header(@root, other_body, @now, standing())

      assert {:error, :generation_mismatch} =
               WorkerAuth.verify_host_call_header(@root, header, @now, standing(generation: 8))

      assert {:error, :member_mismatch} =
               WorkerAuth.verify_host_call_header(@root, header, @now, standing(member: @peer))
    end

    test "a host call's header verifies under the call key its holder has" do
      call = call()
      header = call_header!(call)
      hash = Prima.Digest.sha256_hex(@body)
      key = keys!(call).call

      assert {:ok, ^call, ^hash} = WorkerAuth.verify_host_call_header_under(key, header, @now)

      # The standing is CYFR's: a worker service holding the key verifies a
      # header at any generation and naming any member.
      other = call(%{generation: 8, member: @peer})
      other_key = keys!(other).call
      other_header = call_header!(other)

      assert {:ok, ^other, ^hash} =
               WorkerAuth.verify_host_call_header_under(other_key, other_header, @now)

      assert {:error, :bad_mac} =
               WorkerAuth.verify_host_call_header_under(other_key, header, @now)

      assert {:error, :bad_mac} =
               WorkerAuth.verify_host_call_header_under(keys!(call).seal, header, @now)

      forged = String.replace(header, "runner=run_4f3c2a1e", "runner=run_other")
      assert {:error, :bad_mac} = WorkerAuth.verify_host_call_header_under(key, forged, @now)

      assert {:error, :outside_window} =
               WorkerAuth.verify_host_call_header_under(key, header, @now - 30_001)

      assert {:error, :unknown_version} =
               WorkerAuth.verify_host_call_header_under(
                 key,
                 String.replace_prefix(header, "v1 ", "v2 "),
                 @now
               )

      assert {:error, :malformed} = WorkerAuth.verify_host_call_header_under(key, "v1", @now)
      assert {:error, :malformed} = WorkerAuth.verify_host_call_header_under(key, nil, @now)
    end

    test "a host call's header is never longer than its bound" do
      longest =
        call(%{
          athanor_id: String.duplicate("a", 256),
          execution_id: String.duplicate("e", 256),
          attempt: String.duplicate("t", 256),
          fence: 9_007_199_254_740_991,
          generation: 9_007_199_254_740_991,
          service: String.duplicate("s", 256),
          boot: String.duplicate("b", 256),
          runner: String.duplicate("r", 256),
          member: String.duplicate("m", 256),
          ts: 9_007_199_254_740_991,
          nonce: String.duplicate("n", 256)
        })

      header = call_header!(longest, :binary.copy(<<1>>, 32))
      assert byte_size(header) == WorkerAuth.max_host_call_header_bytes()
      assert byte_size(call_header!(call())) < WorkerAuth.max_host_call_header_bytes()
    end

    test "a request and a report verify header-first under their own keys" do
      dispatch = %{service: @service, boot: @boot, ts: @now, nonce: "n_1"}
      key = WorkerAuth.dispatch_key(worker_key!())
      hash = Prima.Digest.sha256_hex(@body)
      {:ok, request} = WorkerAuth.request_header(key, dispatch, @body)
      {:ok, report} = WorkerAuth.report_header(key, dispatch, @body)

      assert {:ok, ^dispatch, ^hash} = WorkerAuth.verify_request_header(key, request, @now)
      assert {:ok, ^dispatch, ^hash} = WorkerAuth.verify_report_header(@root, report, @now)
      assert {:error, :malformed} = WorkerAuth.verify_request_header(key, report, @now)
      assert {:error, :malformed} = WorkerAuth.verify_report_header(@root, request, @now)

      theirs = WorkerAuth.dispatch_key(worker_key!("wrk_other"))
      {:ok, as_mine} = WorkerAuth.report_header(theirs, dispatch, @body)
      assert {:error, :bad_mac} = WorkerAuth.verify_report_header(@root, as_mine, @now)
      assert {:error, :bad_mac} = WorkerAuth.verify_request_header(theirs, request, @now)

      assert {:error, :outside_window} =
               WorkerAuth.verify_request_header(key, request, @now - 30_001)
    end
  end

  test "the vector file holds the primitives the host API's vectors derive with" do
    keys =
      Path.expand("../../../../tests/fixtures/host_api.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("keys")

    assert Map.delete(keys, "root_hex") == @vectors["keys"]
    assert keys["root_hex"] == @vectors["root_hex"]
  end

  test "a header at another version is refused as such before anything else" do
    header = call_header!(call())

    for token <- ["v2", "v0", "v10"] do
      other = String.replace_prefix(header, "v1 ", token <> " ")
      assert {:error, :unknown_version} = verify(other)
      assert {:error, :unknown_version} = verify(other, now: @now + 60_000)

      assert {:error, :unknown_version} =
               WorkerAuth.verify_host_call_header(@root, other, @now, standing())
    end

    for no_version <- ["", " " <> header, String.replace_prefix(header, "v1 ", "V1 "), "Bearer x"] do
      assert {:error, :malformed} = verify(no_version)
    end
  end

  test "the root text is the one MacEnvelope decodes" do
    assert {:ok, @root} = MacEnvelope.decode_root(hex(@root))
  end
end
