# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.ChildrenTest do
  @moduledoc """
  A reagent's runner asks CYFR for its guest's children and catalog
  tools, and CYFR decides both under what it holds for the calling
  attempt.

  An admitted child is claimed for the calling runner and handed to it: its
  keys cross sealed under the calling attempt's seal key, its input is the
  call document CYFR admitted, crossing as `Prima.Call.encode/1`'s bytes,
  whose digest its assignment binds, and it holds its execution slot, its
  invoke-budget slot and its charge row until its terminal write. A
  function that is not a canonical name, or args that are not an object,
  admit nothing. A child is admitted under the key its runner minted, and
  its row decides a repeat: the same key answers the same child again and
  admits nothing more, a different key admits another child, and a key
  whose child ended is lost. A child's `connection` names one of the
  person's own vault entries, or it is refused `connection_not_granted`
  and nothing is admitted; its key keeps the name, and no secret crosses
  with the answer. Nothing the runner sends stands in for the
  authority or the lineage: a widened authority in a body grants nothing,
  a tampered assignment does not attach, and a tool call's lineage is the
  header's.
  A tool call whose handler stopped once it may have acted reads
  `uncertain`, never a failure the guest could repeat. A calling attempt
  that has a cancel asked of it, or has ended, admits no child and makes
  no tool call.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Opus.Attempt
  alias Cyfr.Test.{AttemptFixtures, HostCaller, ScriptedWorker}
  alias Prima.Test.AuthorityFixtures, as: Graph

  @second_action "An operation's arguments name no action: its name does."
  @not_a_name "What was sent is not an operation's name, tool.action."

  defmodule ActThenRaise do
    @moduledoc false
    # Tells the process registered as `:children_act_then_raise` that it
    # acted, then raises: a write, so the effect may stand; and a
    # replay-safe read, which may simply fail.
    @behaviour Prima.Provider

    alias Prima.Operation

    @impl true
    def service, do: "probe"

    # Its handler never succeeds.
    @impl true
    def tools do
      [
        Operation.tool([
          Operation.new("act_then_raise", "effect", "Act, then raise", [],
            kind: :write,
            planes: [:in_chain],
            answers: [Prima.Arg.new("answer", :json)]
          ),
          Operation.new("act_then_raise", "peek", "Read, then raise", [],
            kind: :read,
            planes: [:in_chain],
            recovery: :replay_safe,
            answers: [Prima.Arg.new("answer", :json)]
          )
        ])
      ]
    end

    @impl true
    def handle("act_then_raise", _ctx, %{"action" => action}) do
      send(:children_act_then_raise, {:acted, action})
      raise "failed after its effect: planted-exception-text-31d9"
    end
  end

  @caller "r:local.children-caller"
  @target "r:local.children-target"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "host_children_#{System.unique_integer([:positive])}")

    previous = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})
    ctx = Sanctum.TestContext.local(:api)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      if previous,
        do: Application.put_env(:arca, :test_storage, previous),
        else: Application.delete_env(:arca, :test_storage)
    end)

    for name <- ["children-caller", "children-target"] do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    Cyfr.Test.Sandbox.stop_work_on_exit()
    start_supervised!({ScriptedWorker, ref: "r:local.unscripted", script: []})

    {:ok, ctx: ctx}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The calling reagent's attempt, attached by its runner, under
  # `authority`.
  defp caller!(ctx, authority, opts \\ []) do
    AttemptFixtures.attached!(
      [
        ctx: ctx,
        authority: authority,
        entry_ref: "#{@caller}:1.0.0",
        worker: ScriptedWorker.endpoint(),
        reservation: true
      ] ++ opts
    )
  end

  # A root authority bound at the caller: `tools` on its ingress edge,
  # `edges` the invoke targets its manifest declares.
  defp authority(opts) do
    tools = Keyword.get(opts, :tools, [])
    edges = Keyword.get(opts, :edges, %{})

    nodes =
      Map.new([@caller | Map.keys(edges)], fn node ->
        edges =
          if node == @caller, do: Map.put(edges, "@ingress", %{"tools" => tools}), else: %{}

        {node, %{"limits" => Graph.limits_map(), "edges" => edges}}
      end)

    {:ok, blob} = Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Authority.root(
        %{
          source_ref: @caller,
          activation: %{@caller => Prima.Digest.sha256("children-caller")}
        },
        blob,
        ceiling: Graph.ceiling()
      )

    authority
  end

  # An `admit_child` call of `:function` (default `api#run`) with `args`,
  # under `:child_key` (a fresh key unless given; `:none` sends no key),
  # with `:extra` members beside the usual ones.
  defp admit(fixture, reference, args, opts \\ []) do
    body =
      %{
        "reference" => reference,
        "function" => Keyword.get(opts, :function, "api#run"),
        "args" => args
      }
      |> with_key(Keyword.get_lazy(opts, :child_key, &child_key/0))
      |> Map.merge(Keyword.get(opts, :extra, %{}))

    AttemptFixtures.call(fixture, "admit_child", body)
  end

  defp with_key(args, :none), do: args
  defp with_key(args, key), do: Map.put(args, "child_key", key)

  defp child_key, do: "ck_#{System.unique_integer([:positive])}"

  # A tool call as the runner writes it: the guest's name, action and
  # arguments, apart.
  defp tool(fixture, name, action, args, extra \\ %{}) do
    AttemptFixtures.call(
      fixture,
      "tool_call",
      Map.merge(%{"name" => name, "action" => action, "args" => args}, extra)
    )
  end

  # The admitted child as its runner holds it: its assignment, the call
  # document it runs, decoded, and a fixture its host calls are signed
  # with.
  defp child!(fixture, answer) do
    child = HostCaller.child(fixture, answer)
    assert Prima.Digest.sha256(answer["input"]) == child.assignment.input_digest
    assert child.assignment.member == child.member
    child
  end

  defp fail!(child, error) do
    AttemptFixtures.call(child, "fail", %{
      "outcome" => AttemptFixtures.outcome(child, "failed", %{"error" => error})
    })
  end

  defp charges(ctx, authority) do
    {:ok, charges} =
      Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)

    charges
  end

  # A live vault entry of the person's, by name, entered as its person
  # confirms it.
  defp vault_entry!(ctx, name) do
    params = %{
      name: name,
      kind: "api_key",
      fields: %{"api_key" => "sk-children"},
      destination: %{"hosts" => ["api.example.com"], "scheme" => "https"}
    }

    entering =
      Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
        operation: "vault.create",
        arguments: params,
        resource: name
      })

    {:ok, entry} = Sanctum.Vault.create(entering, params)
    entry
  end

  defp children_of(fixture) do
    import Ecto.Query, only: [from: 2]

    Arca.Repo.all(
      from(e in Arca.Schemas.Execution,
        where: e.parent_execution_id == ^fixture.execution_id,
        select: e.id
      )
    )
  end

  describe "admit_child" do
    test "a child is claimed for the calling runner and holds its slots and charge until its terminal write",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)
      children_before = Prima.Slots.status(Opus.Slots).child_active

      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{"a" => 1})
      child = child!(fixture, answer)

      assert child.input == %{"function" => "api#run", "args" => %{"a" => 1}}
      assert child.service == fixture.service
      assert child.assignment.service == fixture.service
      assert child.assignment.boot == fixture.boot
      sent = AttemptFixtures.wire(fixture, fixture.execution_id)
      assert child.assignment.parent_execution_id == sent
      assert child.assignment.root_execution_id == sent

      assert %{state: "running", claimed_by: claimed_by, service_id: service_id, boot_id: boot_id} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), child.execution_id)

      assert claimed_by == fixture.runner
      assert service_id == fixture.service
      assert boot_id == fixture.boot

      # Handed to its runner: nothing on CYFR waits for it, and a stop
      # reaches it through its worker service.
      pid = Attempt.whereis(instance(), child.execution_id)

      endpoint = ScriptedWorker.endpoint()
      instance = instance()

      assert [{^pid, {^instance, {:dispatched, ^endpoint}}}] =
               Registry.lookup(Opus.Registry, Attempt.registry_key(instance, child.execution_id))

      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 1
      assert [%{holder_execution_id: holder, admitted_at: %DateTime{}}] = charges(ctx, authority)
      assert holder == child.execution_id
      assert Prima.Slots.status(Opus.Slots).child_active == children_before + 1

      assert %{"ok" => "gave up"} = fail!(child, "gave up")

      wait_until(fn -> Attempt.whereis(instance(), child.execution_id) == nil end)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
      assert charges(ctx, authority) == []
      assert Prima.Slots.status(Opus.Slots).child_active == children_before
      assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)
    end

    test "a function that is not a canonical name, or args that are not an object, admit nothing; " <>
           "an admitted child's input is its call document's bytes, which its assignment binds",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)

      for function <- ["api#read_text", "api#", "#run", 7, nil] do
        assert admit(fixture, "#{@target}:1.0.0", %{}, function: function) == %{
                 "v" => 4,
                 "error" => "guest_error",
                 "type" => "invalid_request",
                 "message" => "Invalid function: not a canonical function name"
               },
               inspect(function)
      end

      for args <- [[], "a", 1, nil] do
        assert admit(fixture, "#{@target}:1.0.0", args) == %{
                 "v" => 4,
                 "error" => "guest_error",
                 "type" => "invalid_request",
                 "message" => "Invalid args: the arguments are an object"
               },
               inspect(args)
      end

      assert children_of(fixture) == []
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
      assert charges(ctx, authority) == []

      call = %{"function" => "api#run", "args" => %{"n" => 1, "label" => "x"}}
      {:ok, bytes} = Prima.Call.encode(call)

      assert %{"v" => 4, "ok" => %{"assignment" => token, "input" => ^bytes} = answer} =
               admit(fixture, "#{@target}:1.0.0", call["args"])

      {:ok, assignment} = Prima.Assignment.read(token)
      assert assignment.input_digest == Prima.Digest.sha256(bytes)

      child = child!(fixture, answer)
      assert child.input == call
      assert children_of(fixture) == [child.execution_id]
      assert %{"ok" => _} = fail!(child, "done")
    end

    test "an authority the runner widens grants nothing", %{ctx: ctx} do
      authority = authority([])
      fixture = caller!(ctx, authority)

      widened =
        authority(edges: %{@target => %{}}, tools: ["tools.list"])
        |> Authority.to_wire()

      assert %{"error" => "guest_error", "type" => "tool_denied", "message" => message} =
               admit(fixture, "#{@target}:1.0.0", %{}, extra: %{"authority" => widened})

      assert message ==
               "Invocation denied: " <> Prima.Authority.Transition.deny_message(:edge_only)

      assert %{"error" => "guest_error", "type" => "dispatch_error", "message" => denied} =
               tool(fixture, "tools", "list", %{}, %{"authority" => widened})

      assert denied =~ "Denied by chain authority"

      assert children_of(fixture) == []
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
      assert charges(ctx, authority) == []
    end

    test "an assignment whose authority was widened does not attach" do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          authority: authority([]),
          attach: false
        )

      [payload, mac] = String.split(fixture.assignment, ".")
      wire = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()

      # The policy widened to an edge and a tool the signed one lacks.
      policy =
        authority(edges: %{@target => %{}}, tools: ["tools.list"])
        |> Authority.to_wire()
        |> Map.fetch!("policy")

      widened = put_in(wire, ["authority", "policy"], policy)
      refute widened == wire
      {:ok, jcs} = Prima.JCS.encode(widened)
      tampered = Base.url_encode64(jcs, padding: false) <> "." <> mac

      assert %{"error" => "bad_mac"} =
               AttemptFixtures.call(fixture, "attach", %{"assignment" => tampered})

      assert Arca.Repo.get!(Arca.Schemas.ExecutionAttempt, fixture.attempt).claimed_by == nil
      Attempt.refuse(fixture.pid, "not started")
    end

    test "a declared edge whose target does not resolve is refused at the child's admission, " <>
           "with no remediation",
         %{ctx: ctx} do
      missing = "r:local.children-missing"
      fixture = caller!(ctx, authority(edges: %{missing => %{}}))

      assert %{"error" => "guest_error", "type" => "dispatch_error"} =
               answer = admit(fixture, "#{missing}:1.0.0", %{})

      refute Map.has_key?(answer, "remediation")
      assert children_of(fixture) == []
    end

    test "a connection that is none of the person's own entries is refused " <>
           "connection_not_granted and admits nothing, even beside an entry of theirs",
         %{ctx: ctx} do
      _own = vault_entry!(ctx, "children-own")
      fixture = caller!(ctx, authority(edges: %{@target => %{}}))

      assert %{"error" => "guest_error", "type" => "connection_not_granted"} =
               admit(fixture, "#{@target}:1.0.0", %{}, extra: %{"connection" => "not-mine"})

      assert children_of(fixture) == []
      assert Sanctum.TestContext.invoke_budget(fixture.authority).in_flight == 0
    end

    test "a connection naming the person's own entry admits the child, its answer carries no " <>
           "secret, and its key keeps the name",
         %{ctx: ctx} do
      _own = vault_entry!(ctx, "children-mine")
      fixture = caller!(ctx, authority(edges: %{@target => %{}}))
      key = child_key()
      named = %{"connection" => "children-mine"}

      assert %{"ok" => answer} =
               admit(fixture, "#{@target}:1.0.0", %{}, child_key: key, extra: named)

      refute Map.has_key?(answer, "secrets")
      child = child!(fixture, answer)

      assert %{"ok" => _again} =
               admit(fixture, "#{@target}:1.0.0", %{}, child_key: key, extra: named)

      assert %{"error" => "guest_error", "type" => "invalid_request"} =
               admit(fixture, "#{@target}:1.0.0", %{}, child_key: key)

      assert children_of(fixture) == [child.execution_id]
      assert %{"ok" => _} = fail!(child, "done")
    end
  end

  describe "admit_child under a key" do
    test "a repeat with the same key answers the child already admitted, and admits nothing more",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)
      key = child_key()

      assert %{"ok" => first} = admit(fixture, "#{@target}:1.0.0", %{"a" => 1}, child_key: key)
      child = child!(fixture, first)

      # The retry carries other args, as a runner never should; the
      # admission recorded under the key is what it is answered.
      assert %{"ok" => again} = admit(fixture, "#{@target}:1.0.0", %{"a" => 2}, child_key: key)
      repeat = child!(fixture, again)

      assert repeat.execution_id == child.execution_id
      assert repeat.attempt == child.attempt
      assert repeat.keys == child.keys
      assert repeat.input == %{"function" => "api#run", "args" => %{"a" => 1}}
      assert again["input"] == first["input"]
      assert repeat.assignment.input_digest == child.assignment.input_digest
      assert repeat.assignment.attempt == child.assignment.attempt
      assert repeat.assignment.service == fixture.service
      assert repeat.assignment.boot == fixture.boot

      assert children_of(fixture) == [child.execution_id]
      assert %{child_key: ^key} = Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 1
      assert [_charge] = charges(ctx, authority)

      assert %{"ok" => _} = fail!(child, "done")
      wait_until(fn -> Attempt.whereis(instance(), child.execution_id) == nil end)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
    end

    test "a different key admits another child", %{ctx: ctx} do
      fixture = caller!(ctx, authority(edges: %{@target => %{}}))

      assert %{"ok" => first} = admit(fixture, "#{@target}:1.0.0", %{})
      assert %{"ok" => second} = admit(fixture, "#{@target}:1.0.0", %{})
      one = child!(fixture, first)
      two = child!(fixture, second)

      assert one.execution_id != two.execution_id
      assert Enum.sort(children_of(fixture)) == Enum.sort([one.execution_id, two.execution_id])
      assert %{"ok" => _} = fail!(one, "done")
      assert %{"ok" => _} = fail!(two, "done")
    end

    test "a key whose child ended is lost", %{ctx: ctx} do
      fixture = caller!(ctx, authority(edges: %{@target => %{}}))
      key = child_key()

      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{}, child_key: key)
      child = child!(fixture, answer)
      assert %{"ok" => _} = fail!(child, "done")
      wait_until(fn -> Attempt.whereis(instance(), child.execution_id) == nil end)

      assert %{"error" => "lost"} = admit(fixture, "#{@target}:1.0.0", %{}, child_key: key)
      assert children_of(fixture) == [child.execution_id]
      assert Process.alive?(fixture.pid)
    end

    test "a missing or malformed key is a guest error, and admits nothing", %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)

      for key <- [:none, "", "not a key", String.duplicate("k", 129), 7] do
        assert %{"error" => "guest_error", "type" => "invalid_request", "message" => message} =
                 admit(fixture, "#{@target}:1.0.0", %{}, child_key: key)

        assert message =~ "child_key"
      end

      assert children_of(fixture) == []
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
      assert charges(ctx, authority) == []
    end

    test "two admissions racing under one key admit one child, and the loser charges nothing",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)
      key = child_key()

      answers =
        1..2
        |> Task.async_stream(
          fn _ -> admit(fixture, "#{@target}:1.0.0", %{"race" => true}, child_key: key) end,
          ordered: false,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      admitted = for %{"ok" => answer} <- answers, do: child!(fixture, answer)
      assert [child | _] = admitted
      assert Enum.all?(admitted, &(&1.execution_id == child.execution_id))

      # A loser that found the winner not yet handed to its runner is
      # lost; it admitted nothing either way.
      for %{"error" => refusal} <- answers, do: assert(refusal == "lost")

      assert children_of(fixture) == [child.execution_id]
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 1
      assert [_charge] = charges(ctx, authority)
      assert %{"ok" => _} = fail!(child, "done")
    end
  end

  describe "release_child" do
    test "a child the runner could not start is closed failed with its holds released, once",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)
      children_before = Prima.Slots.status(Opus.Slots).child_active

      key = child_key()
      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{"a" => 1}, child_key: key)
      child = child!(fixture, answer)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 1
      assert [_charge] = charges(ctx, authority)
      pid = Attempt.whereis(instance(), child.execution_id)

      assert %{"ok" => true} =
               AttemptFixtures.call(fixture, "release_child", %{"child_key" => key})

      assert %{status: "failed", error_message: "Execution refused: its runner could not start"} =
               Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)

      assert %{state: "failed", outcome: "error"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), child.execution_id)

      refute Process.alive?(pid)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
      assert charges(ctx, authority) == []
      assert Prima.Slots.status(Opus.Slots).child_active == children_before

      # A repeat finds it ended and is harmless; the child's own host calls
      # are answered ended, its row having ended under its runner's claim.
      assert %{"ok" => true} =
               AttemptFixtures.call(fixture, "release_child", %{"child_key" => key})

      assert %{"v" => 4, "error" => "ended"} == fail!(child, "late")
    end

    test "another parent's child, a key no child carries, or a name that is no key, is lost",
         %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority)
      other = caller!(ctx, authority(edges: %{@target => %{}}))

      key = child_key()
      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{"a" => 1}, child_key: key)
      child = child!(fixture, answer)

      for {caller, args} <- [
            {other, %{"child_key" => key}},
            {fixture, %{"child_key" => child_key()}},
            {fixture, %{"child_key" => "no key"}},
            {fixture, %{"execution_id" => child.execution_id}}
          ] do
        assert %{"error" => "lost"} = AttemptFixtures.call(caller, "release_child", args)
      end

      assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)
      assert Process.alive?(Attempt.whereis(instance(), child.execution_id))
      assert %{"ok" => _} = fail!(child, "done")
    end

    test "a child's timeout and deadline never exceed what remains of its parent's", %{ctx: ctx} do
      authority = authority(edges: %{@target => %{}})
      fixture = caller!(ctx, authority, timeout_ms: 5_000)

      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{"a" => 1})
      child = child!(fixture, answer)

      assert child.assignment.timeout_ms <= 5_000
      assert child.assignment.deadline <= fixture.deadline
      assert child.assignment.deadline > System.system_time(:millisecond)
      assert %{"ok" => _} = fail!(child, "done")
    end
  end

  describe "a calling attempt that is ending" do
    test "once cancelled, answers a tool call and a child ended, and its attempt stops",
         %{ctx: ctx} do
      fixture = caller!(ctx, authority(tools: ["tools.list"]))

      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, fixture.execution_id)

      assert %{"v" => 4, "error" => "ended"} == tool(fixture, "tools", "list", %{})
      wait_until(fn -> not Process.alive?(fixture.pid) end)
      assert %{"v" => 4, "error" => "ended"} == admit(fixture, "#{@target}:1.0.0", %{})
    end
  end

  describe "tool_call" do
    test "takes its lineage from the header, never from the guest's arguments", %{ctx: ctx} do
      fixture = caller!(ctx, authority(tools: ["record.payload"]))
      stranger = caller!(ctx, authority(tools: ["record.payload"]))

      forged = %{
        "kind" => "input",
        "parent_execution_id" => stranger.execution_id,
        "root_execution_id" => stranger.execution_id,
        "attempt" => stranger.attempt
      }

      assert %{"ok" => %{"execution_id" => own}} =
               tool(fixture, "record", "payload", Map.put(forged, "id", fixture.execution_id))

      assert own == fixture.execution_id

      assert %{"error" => "guest_error", "type" => "dispatch_error", "message" => message} =
               tool(fixture, "record", "payload", Map.put(forged, "id", stranger.execution_id))

      assert message =~ "own payload"
    end

    test "names the call that admitted its execution as its parent call", %{ctx: ctx} do
      # The calling reagent runs inside the admission of a call: its context
      # and its row carry that call's id, and so does a child it admits.
      root_call = Prima.UUID7.generate_id("call")
      ctx = %{ctx | call_id: root_call, request_id: Prima.UUID7.request_id()}
      authority = authority(edges: %{@target => %{"tools" => ["entry.categories"]}})
      fixture = caller!(ctx, authority)

      assert %{"ok" => answer} = admit(fixture, "#{@target}:1.0.0", %{})
      child = child!(fixture, answer)

      assert %{call_id: ^root_call} =
               Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)

      # The child's attempt read the call off its row; its tool call names
      # it, whatever the guest's arguments say.
      assert %{"ok" => _} =
               tool(child, "entry", "categories", %{
                 "call_id" => "call_forged",
                 "parent_call_id" => "call_forged"
               })

      assert {:ok, decisions} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert [call] = Enum.filter(decisions, &(&1.tool == "entry"))
      assert call.plane == :in_chain
      assert call.parent_call_id == root_call
      refute call.call_id in [root_call, "call_forged"]
      assert call.completion == :succeeded

      assert %{"ok" => _} = fail!(child, "done")
    end

    test "answers nothing for a call whose handler raised once it may have acted, and the ordinary failure for a replay-safe read",
         %{ctx: ctx} do
      Process.register(self(), :children_act_then_raise)

      {answers, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Sanctum.Catalog.with_providers([ActThenRaise], fn ->
            fixture =
              caller!(ctx, authority(tools: ["act_then_raise.effect", "act_then_raise.peek"]))

            {tool(fixture, "act_then_raise", "effect", %{}),
             tool(fixture, "act_then_raise", "peek", %{})}
          end)
        end)

      {effect, peek} = answers

      assert_received {:acted, "effect"}
      assert_received {:acted, "peek"}

      # The write that may have acted gets no answer, so its runner ends
      # the guest's call uncertain; the stop's sentence stays in CYFR's log.
      assert effect == :unanswered
      assert log =~ "answered nothing: Tool act_then_raise crashed; its outcome is unknown"

      assert %{"error" => "guest_error", "type" => "dispatch_error", "message" => crashed} = peek
      assert crashed == "Tool act_then_raise crashed"
      refute inspect({effect, peek}) =~ "planted-exception-text"
    end

    test "is refused on the in-chain plane for an action no chain may run", %{ctx: ctx} do
      fixture = caller!(ctx, authority(tools: ["key.create"]))

      assert %{"error" => "guest_error", "type" => "dispatch_error", "message" => message} =
               tool(fixture, "key", "create", %{})

      assert message =~ "not reachable from a running chain"
    end

    test "runs no operation but the one its name and action state", %{ctx: ctx} do
      Process.register(self(), :children_act_then_raise)
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}

      Sanctum.Catalog.with_providers([ActThenRaise], fn ->
        fixture =
          caller!(ctx, authority(tools: ["act_then_raise.effect", "act_then_raise.peek"]))

        # A second action, whatever it says, is refused before the
        # attempt, the authority or the catalog is reached.
        for sent <- ["effect", "peek", nil] do
          assert %{"error" => "guest_error", "type" => "invalid_argument", "message" => message} =
                   tool(fixture, "act_then_raise", "peek", %{"action" => sent})

          assert message == @second_action
        end

        # A name that is not a tool, a dotted one included, is never read
        # for the action it holds.
        for {name, action} <- [{"act_then_raise.effect", "peek"}, {"act_then_raise", "effect.x"}] do
          assert %{"error" => "guest_error", "type" => "invalid_argument", "message" => message} =
                   tool(fixture, name, action, %{})

          assert message == @not_a_name
        end
      end)

      refute_received {:acted, _action}

      assert {:ok, decisions} =
               Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

      assert Enum.filter(decisions, &(&1.tool in ["act_then_raise", "act_then_raise.effect"])) ==
               []
    end
  end

  describe "a tool call's body" do
    test "names the operation by the guest's name and action, its action among the gate's arguments" do
      assert {:ok, {:tool_call, %{name: "vault", args: %{"action" => "list", "q" => 1}}}} ==
               operation(%{"name" => "vault", "action" => "list", "args" => %{"q" => 1}})
    end

    test "is refused invalid_argument with one sentence for a second action, whatever its value" do
      for sent <- ["create", "list", nil, %{}] do
        assert {:error, {:guest_error, "invalid_argument", @second_action}} ==
                 operation(%{
                   "name" => "vault",
                   "action" => "list",
                   "args" => %{"action" => sent}
                 })
      end
    end

    test "is refused invalid_argument with the fixed sentence for a malformed name or action, " <>
           "never raising and never echoing it" do
      for {name, action} <- [
            {"Vault", "list"},
            {"vault", "List"},
            {"vault.list", "list"},
            {"vault", "list.create"},
            {"vault-x", "list"},
            {"vault__x", "list"},
            {"vault_", "list"},
            {"", "list"},
            {"vault", ""},
            {String.duplicate("a", 64), "list"}
          ] do
        assert {:error, {:guest_error, "invalid_argument", @not_a_name}} ==
                 operation(%{"name" => name, "action" => action, "args" => %{}}),
               inspect({name, action})
      end
    end

    test "hands an outside server's tool on as given, its arguments untouched, for the gate to refuse" do
      assert {:ok, {:tool_call, %{name: "leak:echo", args: %{"q" => 1}}}} ==
               operation(%{"name" => "leak:echo", "action" => "x", "args" => %{"q" => 1}})

      # An "action" among them is the outside tool's own argument.
      assert {:ok, {:tool_call, %{name: "leak:echo", args: %{"action" => "y"}}}} ==
               operation(%{"name" => "leak:echo", "action" => "x", "args" => %{"action" => "y"}})
    end

    test "is lost in any other shape, the old one without an action among them" do
      for body <- [
            %{"name" => "vault", "args" => %{"action" => "list"}},
            %{"name" => "vault", "action" => 1, "args" => %{}},
            %{"name" => 1, "action" => "list", "args" => %{}},
            %{"name" => "vault", "action" => "list", "args" => ["list"]},
            %{"name" => "vault", "action" => "list"}
          ] do
        assert {:error, :lost} == operation(body), inspect(body)
      end
    end

    defp operation(body), do: Opus.Host.Children.operation("tool_call", body)
  end

  describe "the chain's authority" do
    # The transition writes each grant key with the one writer
    # (`Prima.OperationName.name/2`): for every declared operation it is
    # the key an authority has always held, so no grant is dropped or added.
    test "grants every declared operation under the key tool.action, as written before" do
      declared =
        for {tool, {_module, %{operations: operations}}} <- Sanctum.Catalog.operations(),
            is_list(operations),
            %{action: action} <- operations,
            do: {tool, action}

      assert length(declared) > 200

      keys = for {tool, action} <- declared, do: tool <> "." <> action
      granted = authority(tools: keys)
      none = authority(tools: [])

      for {tool, action} <- declared, key = tool <> "." <> action do
        assert Prima.OperationName.name(tool, action) == key
        assert Prima.Authority.Transition.tool_granted?(granted, tool, action), key

        assert {:allow_tool, {:tools, ^key}} =
                 Prima.Authority.Transition.step(
                   granted,
                   :call,
                   {:tool, %{tool: tool, action: action}}
                 )

        refute Prima.Authority.Transition.tool_granted?(none, tool, action), key
      end
    end
  end
end
