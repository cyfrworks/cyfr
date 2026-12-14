# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.CatalogChargeRowTest do
  @moduledoc """
  An in-chain call under its chain's attempt holds a reservation row for
  the call, under a charge Sanctum mints: charged before the handler runs, released
  after it returns, and refused (with the slot given back) when the
  reservation is full or released, each as itself, or as a lost slot when
  the charge's transaction finds this member's slot taken.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.Context

  @node "r:local.charge-row"
  @athanor "ath_test"
  @user "charge_row_user"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        @node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
            "max_concurrent_tasks" => 10
          },
          "edges" => %{"@ingress" => %{"tools" => ["webhook.list"]}}
        }
      }
    }

    {:ok, blob} = Blob.parse(graph)

    {:ok, auth} =
      Authority.root(
        %{
          source_ref: @node,
          activation: %{@node => "sha256:charge-row"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    {:ok, %{execution: root, attempt: root_attempt}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        %{
          id: "exec_charge_row_#{System.unique_integer([:positive])}",
          reference: "#{@node}:1.0.0",
          user_id: @user,
          athanor_id: @athanor,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: auth.budget.id, cap: 1},
        grant: Cyfr.Test.AttemptFixtures.grant(@athanor),
        verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
      )

    ctx =
      Context.enter_guest(%Context{
        instance: Arca.Test.SuiteBoot.instance(),
        via: :screen,
        user_id: @user,
        athanor_id: @athanor,
        scope: :athanor,
        permissions: MapSet.new([:*]),
        authenticated: true,
        request_id: "req_charge_row"
      })

    # A charge for rows a test takes directly, in the store or through
    # Sanctum.Authority: a gate call is charged under one Sanctum mints.
    seed = %{
      id: "chg_seed",
      attempt: root_attempt.attempt,
      holder_execution_id: nil
    }

    # The chain the calls come from: the root's execution and the attempt
    # that owns it, as the host stamps them.
    lineage = %{parent_execution_id: root.id, attempt: root_attempt.attempt}

    {:ok, auth: auth, ctx: ctx, seed: seed, lineage: lineage}
  end

  defp call(ctx, auth, lineage, opts \\ []) do
    Sanctum.Gate.call_in_chain(
      "webhook",
      ctx,
      %{"action" => "list"},
      auth,
      [lineage: lineage] ++ opts
    )
  end

  # The window is one deadline, measured from before the charge: a call
  # held up past it before its handler starts is refused there, its charge
  # given back, so the row the cell reclaims at its own deadline is never
  # one whose handler can still run. A short window stands in for the five
  # minutes (`:holder_window_ms`).
  test "a call whose window ran out before its handler started is refused, its charge given back",
       %{auth: auth, ctx: ctx, lineage: lineage} do
    test = self()
    id = {__MODULE__, :held_before_handler, make_ref()}
    on_exit(fn -> :telemetry.detach(id) end)

    :ok =
      :telemetry.attach(
        id,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _event, _measurements, metadata, test ->
          if metadata.tool == "webhook" do
            send(test, {:before_handler, self()})

            receive do
              :continue -> :ok
            after
              10_000 -> :ok
            end
          end
        end,
        test
      )

    task = Task.async(fn -> call(ctx, auth, lineage, holder_window_ms: 2_000) end)
    assert_receive {:before_handler, holder}, 10_000
    actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor)

    assert {:ok, [%{holder_deadline: due}]} =
             Arca.BudgetReservations.charges(actor, auth.budget.id)

    # Past the cell's deadline the row is reclaimed, and the dispatcher,
    # still held, can no longer start its handler.
    Prima.Test.Wait.wait_until(
      fn -> DateTime.compare(Arca.ServerMetaStorage.now!(), due) == :gt end,
      5_000
    )

    assert {:ok, 1} = Arca.BudgetReservations.sweep(actor)
    send(holder, :continue)

    assert {:error, refusal} = Task.await(task, 10_000)
    assert inspect(refusal) =~ "ran out of its time before it started"
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
    assert %{charged: 0} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
  end

  test "a call with its window left runs its handler", %{
    auth: auth,
    ctx: ctx,
    lineage: lineage
  } do
    case call(ctx, auth, lineage, holder_window_ms: 30_000) do
      {:ok, _} -> :ok
      {:error, msg} when is_binary(msg) -> refute msg =~ "ran out of its time"
    end
  end

  test "the row is charged for the call and released after it", %{
    auth: auth,
    ctx: ctx,
    lineage: lineage
  } do
    case call(ctx, auth, lineage) do
      {:ok, _} -> :ok
      {:error, msg} when is_binary(msg) -> refute msg =~ "Denied by chain authority"
    end

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert %{charged: 0} =
             Arca.BudgetReservations.lookup(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )
  end

  # The authority is conjoined at the gate, inside the control-plane
  # fence: a member that lost its slot refuses the call before the step,
  # so no invoke slot and no reservation row is taken for it.
  test "a member that lost its slot takes no budget for the call", %{
    auth: auth,
    ctx: ctx,
    lineage: lineage
  } do
    Cyfr.Test.Lease.keep!()
    before = Sanctum.TestContext.invoke_budget(auth)
    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

    # A stale owner admits no work: the gate's own refusal, before any handler.
    assert {:error,
            %Prima.Refusal{stage: :admission, class: :not_owner, reason: :control_plane_lost}} =
             call(ctx, auth, lineage)

    Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
    assert Sanctum.TestContext.invoke_budget(auth) == before

    assert %{charged: 0} =
             Arca.BudgetReservations.lookup(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )
  end

  # This member still believes it holds its slot (its cached standing)
  # after a successor took it over, so the gate admits the call: the
  # charge's own transaction finds the slot lost, and the call is refused
  # as the gate refuses a member that knew it, its invoke slot given back.
  test "a charge under a slot a successor took is refused as a lost slot, not as a budget", %{
    auth: auth,
    ctx: ctx,
    lineage: lineage
  } do
    slot = Arca.Test.Lease.hold!()
    :ok = Arca.Test.Lease.take_over!(slot)

    assert {:error,
            %Prima.Refusal{stage: :admission, class: :not_owner, reason: :control_plane_lost}} =
             call(ctx, auth, lineage)

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert %{charged: 0} =
             Arca.BudgetReservations.lookup(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )
  end

  # One decision, one row: a chain's call the gate refuses writes the one
  # log row of that call, filed under the chain's request.
  test "a refused call writes its one row", %{
    auth: auth,
    ctx: ctx,
    seed: seed,
    lineage: lineage
  } do
    :ok =
      Arca.BudgetReservations.charge(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
        auth.budget.id,
        %{seed | id: "other"},
        1
      )

    assert {:error, %Prima.Refusal{stage: :admission}} = call(ctx, auth, lineage)

    {:ok, rows} =
      Arca.CallLog.list(Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
        request_id: ctx.request_id,
        limit: 100
      )

    assert [%{tool: "webhook", status: status}] = rows
    refute status == "success"
  end

  test "a full reservation refuses the call and gives the slot back", %{
    auth: auth,
    ctx: ctx,
    seed: seed,
    lineage: lineage
  } do
    :ok =
      Arca.BudgetReservations.charge(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
        auth.budget.id,
        %{seed | id: "other"},
        1
      )

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              class: :forbidden,
              reason: {:invoke_denied, :invoke_budget_exhausted},
              message: msg
            }} = call(ctx, auth, lineage)

    assert msg =~ "Denied by chain authority"
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert {:ok, [%{id: "other"}]} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )
  end

  # The root's reservation closed while its chain still calls: the row
  # refuses the call as the closed reservation it is, never as a spent
  # budget, and the slot the transition took goes back.
  test "a call against a released reservation is refused as released, its slot given back", %{
    auth: auth,
    ctx: ctx,
    lineage: lineage
  } do
    actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor)

    {:ok, _given} =
      Arca.Repo.transaction(fn ->
        Arca.BudgetReservations.settle!(actor, [], [lineage.parent_execution_id])
      end)

    assert %{released_at: %DateTime{}} = Arca.BudgetReservations.lookup(actor, auth.budget.id)

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              class: :forbidden,
              reason: {:invoke_denied, :reservation_released},
              message: msg
            }} = call(ctx, auth, lineage)

    assert msg =~ "Denied by chain authority"
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
  end

  test "a call under the chain's attempt with no identity of its own holds a row of its own", %{
    auth: auth,
    ctx: ctx,
    seed: seed,
    lineage: lineage
  } do
    result =
      Sanctum.Gate.call_in_chain(
        "webhook",
        ctx,
        %{"action" => "list"},
        auth,
        lineage: lineage
      )

    case result do
      {:ok, _} -> :ok
      {:error, msg} when is_binary(msg) -> refute msg =~ "Denied by chain authority"
    end

    # Charged for the call, released after it.
    assert %{charged: 0} =
             Arca.BudgetReservations.lookup(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
               auth.budget.id
             )

    # The row is the authority: a full reservation refuses the call.
    :ok =
      Arca.BudgetReservations.charge(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), @athanor),
        auth.budget.id,
        %{seed | id: "other"},
        1
      )

    assert {:error, %Prima.Refusal{stage: :admission, message: msg}} =
             Sanctum.Gate.call_in_chain(
               "webhook",
               ctx,
               %{"action" => "list"},
               auth,
               lineage: lineage
             )

    assert msg =~ "Denied by chain authority"
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
  end

  # Another root of the same athanor, with a reservation of its own: its
  # chain charges its own reservation, and is refused another's, as a call
  # outside its own chain's authority, in a sentence that names no root.
  test "a second root cannot use the first root's budget for a gate call",
       %{auth: auth, ctx: ctx, lineage: first} do
    second_auth = %{auth | budget: Prima.Authority.Budget.new(1)}

    {:ok, %{execution: root, attempt: root_attempt}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        %{
          id: "exec_charge_row_#{System.unique_integer([:positive])}",
          reference: "#{@node}:1.0.0",
          user_id: @user,
          athanor_id: @athanor,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: second_auth.budget.id, cap: 1},
        grant: Cyfr.Test.AttemptFixtures.grant(@athanor),
        verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
      )

    second = %{parent_execution_id: root.id, attempt: root_attempt.attempt}
    refute first.parent_execution_id == second.parent_execution_id
    actor = Context.actor(ctx)

    assert Arca.BudgetReservations.lookup(actor, auth.budget.id).root_execution_id ==
             first.parent_execution_id

    assert {:ok, _} = call(ctx, second_auth, second)

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              class: :forbidden,
              reason: {:invoke_denied, :foreign_reservation},
              message: msg
            }} = call(ctx, auth, second)

    assert msg ==
             "Denied by chain authority: the invocation's budget reservation belongs to " <>
               "another chain"

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)
    assert %{charged: 0} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
  end

  # A run's root is the store's to derive: a root admitted naming another
  # root as its own is its own root, and a child naming one is its
  # parent's tree's, so neither's chain is let charge the other root's
  # reservation, which is left as it was.
  test "a root admitted naming another root as its own is refused that root's reservation",
       %{auth: auth, ctx: ctx, lineage: first} do
    actor = Context.actor(ctx)
    named = other_root!(%{root_execution_id: first.parent_execution_id})
    stored = Arca.Repo.get!(Arca.Schemas.Execution, named.parent_execution_id).root_execution_id
    answer = call(ctx, auth, named)

    assert {true, {:error, %Prima.Refusal{reason: {:invoke_denied, :foreign_reservation}}},
            {0, 0}} = {stored == named.parent_execution_id, answer, held(actor, auth)}
  end

  test "a child admitted naming another root as its own is refused that root's reservation",
       %{auth: auth, ctx: ctx, lineage: first} do
    actor = Context.actor(ctx)
    second = other_root!(%{})

    {:ok, %{execution: child, attempt: child_attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: Prima.UUID7.execution_id(),
          reference: "#{@node}:1.0.0",
          user_id: @user,
          athanor_id: @athanor,
          function: "api#run",
          parent_execution_id: second.parent_execution_id,
          root_execution_id: first.parent_execution_id
        },
        grant: Cyfr.Test.AttemptFixtures.grant(@athanor),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    answer = call(ctx, auth, %{parent_execution_id: child.id, attempt: child_attempt.attempt})

    assert {true, {:error, %Prima.Refusal{reason: {:invoke_denied, :foreign_reservation}}},
            {0, 0}} =
             {child.root_execution_id == second.parent_execution_id, answer, held(actor, auth)}
  end

  # Another root of the athanor, admitted with `attrs` and a reservation of
  # its own, answered as the lineage its chain's calls carry.
  defp other_root!(attrs) do
    {:ok, %{execution: root, attempt: root_attempt}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        Map.merge(
          %{
            id: "exec_charge_row_#{System.unique_integer([:positive])}",
            reference: "#{@node}:1.0.0",
            user_id: @user,
            athanor_id: @athanor,
            function: "api#run",
            origin: :programmatic
          },
          attrs
        ),
        reservation: %{budget_id: Prima.Authority.Budget.new(1).id, cap: 1},
        grant: Cyfr.Test.AttemptFixtures.grant(@athanor),
        verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
      )

    %{parent_execution_id: root.id, attempt: root_attempt.attempt}
  end

  # What `auth`'s reservation holds: its charged count and its slots in flight.
  defp held(actor, auth),
    do:
      {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
       Sanctum.TestContext.invoke_budget(auth).in_flight}

  # No caller names the charge a call is held under: Sanctum mints one per
  # dispatch and discards any the caller passes, so a second dispatch can
  # neither take another's charge nor, at its end, give it back.
  test "a call that names another's charge id is charged under one of Sanctum's own, the other's left standing",
       %{auth: auth, ctx: ctx, seed: seed, lineage: lineage} do
    actor = Context.actor(ctx)
    live = %{seed | holder_execution_id: Prima.UUID7.execution_id()}
    :ok = Sanctum.Authority.guarded_acquire_invoke(actor.instance, auth, live.id)

    try do
      assert :ok = Sanctum.Authority.take_charge(actor, auth, live, live.id, nil)

      # The reservation's one place is the live charge's: the call, charged
      # under an id of its own, is refused, and gives back nothing of it.
      answer = Task.await(Task.async(fn -> call(ctx, auth, lineage, charge: live) end), 10_000)

      assert {:error, %Prima.Refusal{reason: {:invoke_denied, :invoke_budget_exhausted}}} =
               answer

      assert %{charged: 1} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
      assert {:ok, [%{id: "chg_seed"}]} = Arca.BudgetReservations.charges(actor, auth.budget.id)
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1
    after
      Sanctum.Authority.release_invoke(actor.instance, auth.budget.id, live.id)
      Sanctum.Authority.give_back_charge(actor, auth.budget.id, live.id)
    end
  end

  # A store that cannot take the charge answers the service's sentence,
  # whoever is charged: a tool through the gate, and a child admitted for
  # a reagent's guest, which the bare word of the host call
  # (`t:Prima.HostAPI.refusal/0`) would leave with "The call failed".
  test "the guest is told the store failed at the charge for a child as it is for a tool",
       %{ctx: ctx, auth: auth, lineage: lineage} do
    Cyfr.Test.Sandbox.stop_work_on_exit()
    child_auth = Prima.Test.AuthorityFixtures.root!()

    fixture =
      Cyfr.Test.AttemptFixtures.attached!(
        ctx: Sanctum.TestContext.local(:api),
        authority: child_auth,
        entry_ref: Prima.Test.AuthorityFixtures.caller_ref() <> ":1.0.0",
        reservation: true
      )

    Cyfr.Test.StoreRefusal.refuse_insert!("budget_charges", [{"athanor_id", ctx.athanor_id}])
    assert fixture.ctx.athanor_id == ctx.athanor_id
    sentence = Prima.Refusal.message(:unavailable)

    assert {:error, %Prima.Refusal{class: :unavailable, message: ^sentence}} =
             call(ctx, auth, lineage)

    result =
      Cyfr.Test.AttemptFixtures.call(fixture, "admit_child", %{
        "reference" => "r:local.ta:1.0.0",
        "function" => "api#run",
        "args" => %{},
        "child_key" => "ck_review"
      })

    assert Sanctum.TestContext.invoke_budget(child_auth).in_flight == 0
    assert %{"error" => "guest_error", "message" => ^sentence} = result
  end

  # A dead waiting holder's row is given back by a task of the guard's:
  # one that dies before its write leaves the row to the sweep, and its
  # slot comes back all the same.
  test "a dead waiting holder's slot is reclaimed if its give-back task dies",
       %{ctx: ctx, auth: auth, seed: charge} do
    actor = Context.actor(ctx)
    test = self()
    id = charge.id
    budget = auth.budget.id
    hold = {actor, budget, id}
    on_exit(fn -> Sanctum.Authority.release_invoke(actor.instance, budget, id) end)

    holder =
      Task.async(fn ->
        :ok = Sanctum.Authority.guarded_acquire_invoke(actor.instance, auth, id, hold)
        :ok = Sanctum.Authority.take_charge(actor, auth, charge, id, nil)
        send(test, {:charged, self()})

        receive do
          :stop -> :ok
        after
          10_000 -> :ok
        end
      end)

    pid = holder.pid
    assert_receive {:charged, ^pid}, 5_000
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

    # The test holds the store, so the give-back's write waits on it while
    # its task is killed.
    Arca.Repo.checkout(fn ->
      tasks = fn ->
        for {:budget_give_back, p} <- Sanctum.Outstanding.outstanding(actor.instance), do: p
      end

      assert tasks.() == []
      Task.shutdown(holder, :brutal_kill)
      Prima.Test.Wait.wait_until(fn -> tasks.() != [] end, 5_000)
      [cleanup] = tasks.()
      ref = Process.monitor(cleanup)
      Process.exit(cleanup, :kill)
      assert_receive {:DOWN, ^ref, :process, ^cleanup, :killed}, 5_000
      Prima.Test.Wait.wait_until(fn -> tasks.() == [] end, 5_000)
    end)

    assert :ok =
             Arca.ExecutionAttempts.close(
               actor,
               charge.attempt,
               "completed",
               "ok",
               Cyfr.Test.AttemptFixtures.stored()
             )

    assert {:ok, 1} = Sanctum.Authority.sweep_charges(actor)
    assert {:ok, []} = Arca.BudgetReservations.charges(actor, budget)

    Prima.Test.Wait.wait_until(
      fn -> Sanctum.TestContext.invoke_budget(auth).in_flight == 0 end,
      2_000,
      "the slot of a holder whose give-back task died to come back"
    )
  end

  defmodule AnsweringServer do
    use GenServer

    # Unlinked, as the supervisor's own servers are, so it is stopped when
    # the test ends, passing or not: its registration never outlives the
    # test that made it.
    def start(ctx, server, answer) do
      config = Opus.ToolServers.Servers.server_config(server, ctx)
      registration = Opus.ToolServers.ServerSupervisor.registration(config)

      with {:ok, pid} <-
             GenServer.start(
               __MODULE__,
               {Opus.ToolServers.Server.key(ctx.instance, server.name, ctx.athanor_id),
                registration, answer}
             ) do
        ExUnit.Callbacks.on_exit(fn ->
          ref = Process.monitor(pid)
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          end
        end)

        {:ok, pid}
      end
    end

    @impl true
    def init({key, registration, answer}) do
      {:ok, _} = Registry.register(Opus.ToolServers.ServerRegistry, key, registration)

      {:ok, answer}
    end

    @impl true
    def handle_call({:call, {:tool, _tool, _args}}, _from, {:refuse, reply} = answer),
      do: {:reply, {:error, reply}, answer}

    def handle_call({:call, {:tool, _tool, _args}}, _from, answer),
      do: {:reply, {:ok, answer}, answer}
  end

  # Another root of the athanor, with a reservation of its own, and a
  # child of it.
  defp other_with_child!(ctx) do
    auth = Prima.Test.AuthorityFixtures.root!()
    other = Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth})

    {:ok, %{execution: child, attempt: child_attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: Prima.UUID7.execution_id(),
          reference: "#{@node}:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          parent_execution_id: other.parent_execution_id
        },
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    {other, child, child_attempt}
  end

  # A hold is admitted only for the row it was taken for: the barrier in
  # the store matches its holder and the parent attempt it verified, so a
  # proxied call handed another chain's hold is refused it, and the hold
  # stays pending.
  test "another root's proxy admission cannot stamp a live pending charge", %{
    seed: seed,
    auth: auth
  } do
    ctx = Sanctum.TestContext.local(:api)
    actor = Context.actor(ctx)
    {other, _, _} = other_with_child!(ctx)

    {:ok, server} =
      Arca.ConnectionStorage.insert(actor, %{cap: 0, name: "kept", url: "https://localhost:9/mcp"})

    {:ok, _pid} =
      AnsweringServer.start(ctx, server, %{"content" => [%{"type" => "text", "text" => "hi"}]})

    args = %{
      "parent_execution_id" => other.parent_execution_id,
      "root_execution_id" => other.root_execution_id,
      "attempt" => other.attempt
    }

    {:ok, target} = Opus.ToolServers.Proxy.resolve("kept:probe", ctx, :in_chain)
    live = %{seed | holder_execution_id: Prima.UUID7.execution_id()}
    id = Prima.UUID7.execution_id()
    on_exit(fn -> Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, live.id) end)
    :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, live.id)
    :ok = Sanctum.Authority.take_charge(actor, auth, live, live.id, nil)
    assert {:ok, [%{admitted_at: nil}]} = Arca.BudgetReservations.charges(actor, auth.budget.id)

    answer =
      Opus.ToolServers.Proxy.dispatch(target, ctx, args, :in_chain,
        execution_id: id,
        hold: %{reservation_id: auth.budget.id, id: live.id}
      )

    {:ok, [pending]} = Arca.BudgetReservations.charges(actor, auth.budget.id)
    assert {nil, {:error, _}} = {pending.admitted_at, answer}
  end

  # A catalog call's charge has no holder: an execution id its caller
  # passes is not its charge's, so another root's end, which settles that
  # execution's charges, leaves the call's standing.
  test "an ordinary in-chain call stays charged through another root's settlement",
       %{ctx: ctx, auth: auth, lineage: lineage} do
    actor = Context.actor(ctx)
    {other, sibling, _} = other_with_child!(Sanctum.TestContext.local(:api))
    id = {__MODULE__, :hold_normal, make_ref()}
    on_exit(fn -> :telemetry.detach(id) end)

    :ok =
      :telemetry.attach(
        id,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _, _, m, test ->
          if m.tool == "webhook" do
            send(test, {:waiting_for_settlement, self()})

            receive do
              :continue -> :ok
            after
              10_000 -> :ok
            end
          end
        end,
        self()
      )

    task = Task.async(fn -> call(ctx, auth, lineage, execution_id: sibling.id) end)
    assert_receive {:waiting_for_settlement, holder}, 5_000
    assert {:ok, [charge]} = Arca.BudgetReservations.charges(actor, auth.budget.id)
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

    {:ok, [settled]} =
      Arca.Repo.transaction(fn ->
        Arca.Execution.settle_descendants!(actor, other.root_execution_id)
      end)

    assert settled.id == sibling.id
    :ok = Opus.descendants_settled(ctx.instance, [settled])

    counts =
      {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
       Sanctum.TestContext.invoke_budget(auth).in_flight,
       charge.holder_execution_id == sibling.id}

    send(holder, :continue)
    assert {:ok, _} = Task.await(task, 5_000)
    assert {1, 1, false} = counts
  end

  # A settlement gives back the slots of the charges it deleted, and only
  # those: a settled descendant handed over with a list naming a live
  # holder's charge, whose row the store still holds, gives back neither
  # that charge's slot nor its row.
  test "a settled descendant whose list names a live holder's charge gives back nothing", %{
    ctx: ctx,
    auth: auth,
    seed: seed
  } do
    actor = Context.actor(ctx)
    {other, _sibling, _} = other_with_child!(Sanctum.TestContext.local(:api))
    live = %{seed | holder_execution_id: Prima.UUID7.execution_id()}
    on_exit(fn -> Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, live.id) end)
    :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, live.id)
    :ok = Sanctum.Authority.take_charge(actor, auth, live, live.id, nil)

    {:ok, [settled]} =
      Arca.Repo.transaction(fn ->
        Arca.Execution.settle_descendants!(actor, other.root_execution_id)
      end)

    forged = %{settled | charges: [%{reservation_id: auth.budget.id, id: live.id}]}
    :ok = Opus.descendants_settled(ctx.instance, [forged])

    assert {1, 1} =
             {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
              Sanctum.TestContext.invoke_budget(auth).in_flight}
  end

  # A settlement gives back only a slot whose charge row was written. A
  # slot taken a moment before its row, its key read from the counter and
  # named in another root's settlement while the row is not yet there,
  # stays held, so the call goes on with its charge and its slot.
  test "a slot whose charge row is not yet written is kept through another root's settlement",
       %{ctx: ctx, auth: auth, lineage: lineage} do
    actor = Context.actor(ctx)
    {other, _sibling, _} = other_with_child!(Sanctum.TestContext.local(:api))

    {:ok, [settled]} =
      Arca.Repo.transaction(fn ->
        Arca.Execution.settle_descendants!(actor, other.root_execution_id)
      end)

    test = self()

    taker =
      Task.async(fn ->
        charge = Keyword.fetch!(Sanctum.Authority.charge_identity([], lineage.attempt), :charge)
        target = {:tool, %{tool: "webhook", action: "list"}}

        {:allow_tool, _} =
          Sanctum.Authority.step(ctx.instance, auth, :call, target, {:guarded, charge.id})

        send(test, :stepped)

        receive do
          :take -> :ok
        end

        try do
          :ok = Sanctum.Authority.take_charge(actor, auth, charge, charge.id, 10_000)

          {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
           Sanctum.TestContext.invoke_budget(auth).in_flight}
        after
          Sanctum.Authority.give_back_charge(actor, auth.budget.id, charge.id)
          Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, charge.id)
        end
      end)

    assert_receive :stepped, 5_000

    [key] =
      for {instance_id, budget_id, key, holder, _charge, _ref} <-
            Sanctum.Authority.BudgetCounter.held(),
          instance_id == ctx.instance.id and budget_id == auth.budget.id and holder == taker.pid,
          do: key

    forged = %{settled | charges: [%{reservation_id: auth.budget.id, id: key}]}
    :ok = Opus.descendants_settled(ctx.instance, [forged])
    send(taker.pid, :take)
    assert {1, 1} = Task.await(taker, 5_000)
  end
end
