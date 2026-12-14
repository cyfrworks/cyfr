# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ScriptedWorkerTest do
  @moduledoc """
  The scripted worker service runs a child's whole lifecycle for real but
  its reagent. CYFR steps the chain and charges the invoke budget, admits
  the run with its hold barrier and dispatches it over the wire, to the
  endpoint the worker service's listener answers on; the runner attaches
  with its signed assignment under the attempt's keys and claims the row;
  the attempt holds the slot, the charge and the masking set and closes
  the run. Only the answer is scripted. A waiter that dies kills its runner
  through the worker service, a cancel's kill is reported back under the
  worker service's own key, a start whose answer was lost after the runner
  attached is left to that runner, and the listener refuses what its
  service's key did not sign before it reads a body.

  The runners reach CYFR as the runtime's do, over HTTP through a real host
  listener (`Opus.HostListener`), sealed and signed with their
  attempt's keys, so every scripted run crosses that listener's checks.
  The listener refuses a header at another version before it reads the
  body, a body at another version once it is opened, and a call addressed
  to another member at the same generation; a runner exit report naming
  another member lapses nothing.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias Prima.Authority
  alias Opus.{Attempt, Dispatch, WorkerClient}
  alias Cyfr.Test.{AttemptFixtures, AttemptWaiter, ScriptedWorker, TwoServices}
  alias Prima.Test.AuthorityFixtures
  alias Prima.{WorkerAuth, WorkerWire}

  @scripted "r:local.ta"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    # An owner of its own, so what a run leaves behind is ended before the
    # connection goes (`Cyfr.Test.Sandbox`).
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "scripted_worker_#{System.unique_integer([:positive])}")

    keys = [arca: :test_storage, cyfr: :locus_runtime_workers]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      ScriptedWorker.workers(@scripted, previous[{:cyfr, :locus_runtime_workers}])
    )

    # An athanor of this test's own: the unreaped kills, rate windows and
    # slots its runs are counted under are keyed by athanor and node-global.
    ctx = ScriptedWorker.athanor!(Sanctum.TestContext.local(:api))

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      for {{app, key}, value} <- previous, do: Application.put_env(app, key, value)
    end)

    # The runs stop before the worker routing and the storage they read
    # are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "ta", version: "1.0.0"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    auth = AuthorityFixtures.root!()
    root_id = "exec_scripted_root_#{System.unique_integer([:positive])}"

    {:ok, %{attempt: root_attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: root_id,
          reference: "#{AuthorityFixtures.caller_ref()}:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          origin: :programmatic
        },
        reservation: %{budget_id: auth.budget.id, cap: 2},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    {:ok, ctx: ctx, auth: auth, root_id: root_id, attempt: root_attempt.attempt}
  end

  # A newer version of the reagent declaring a disclose-only key `key`, and
  # the authority its manifest grants (`Opus.Admission.root/3`).
  defp key_authority!(ctx) do
    reference = "#{@scripted}:1.0.1"

    manifest = %{
      "name" => "ta",
      "version" => "1.0.1",
      "publisher" => "local",
      "needs" => %{
        "key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to sign the upstream's requests",
          "fields" => ["KEY"],
          "hosts" => ["upstream.test"],
          "disclose" => true
        }
      },
      "caps" => %{"egress" => %{"domains" => ["upstream.test"]}}
    }

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "ta", version: "1.0.1", manifest: Jason.encode!(manifest)},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, reference)
    {reference, authority}
  end

  # The scripted child of the root, run in the calling process, its
  # waiter: what it answered and the id CYFR minted for it, told to
  # `opts[:notify]` at its admission (`TwoServices.with_child_id/2`). The
  # rest of `opts` are the caller's own options, after the root's.
  defp run(%{ctx: ctx, auth: auth, root_id: root_id, attempt: attempt}, opts \\ []) do
    {notify, opts} = Keyword.pop(opts, :notify)

    TwoServices.with_child_id(
      fn ->
        Opus.run_child(
          auth,
          "#{@scripted}:1.0.0",
          nil,
          @call,
          Keyword.merge(
            [
              ctx: ctx,
              parent_execution_id: root_id,
              attempt: attempt,
              declared_needs: []
            ],
            opts
          )
        )
      end,
      notify
    )
  end

  defp boot do
    {:ok, %{boot: boot}} = ScriptedWorker.status()
    boot
  end

  test "a scripted child's attempt holds the charge, the claimed row and a child slot for the run",
       fx do
    %{ctx: ctx, auth: auth} = fx
    athanor_id = ctx.athanor_id

    start_supervised!(
      {ScriptedWorker,
       ref: @scripted,
       script: [{:probe, self()}, %{"content" => [%{"type" => "text", "text" => "hi"}]}]}
    )

    task = Task.async(fn -> run(fx) end)
    assert_receive {:scripted_probe, runner, child_id}, 5_000
    refute runner == task.pid

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

    assert {:ok, [charge_row]} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               auth.budget.id
             )

    assert charge_row.admitted_at != nil
    assert charge_row.holder_execution_id == child_id

    # Claimed at attach by the runner, on the worker service and boot it was
    # sent to.
    assert %{
             state: "running",
             claimed_by: "runner" <> _,
             service_id: service_id,
             boot_id: boot_id
           } =
             Arca.ExecutionAttempts.current(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               child_id
             )

    assert service_id == ScriptedWorker.service()
    assert boot_id == boot()

    # The slot is held for the attempt by its slot holder, a process linked
    # to it.
    status = Prima.Slots.status(Opus.Slots)
    {:links, linked} = Process.info(Attempt.whereis(ctx.instance, child_id), :links)
    held_for = Enum.map(linked, &inspect/1)
    assert status.child_active == 1
    assert Enum.any?(status.holders, &(&1.pid in held_for and &1.class == :child))

    send(runner, :continue)

    assert {{:ok, %{status: :completed, output: output}}, ^child_id} = Task.await(task)
    assert output == %{"content" => [%{"type" => "text", "text" => "hi"}]}

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               auth.budget.id
             )

    assert %{state: "completed", outcome: "ok"} =
             Arca.ExecutionAttempts.current(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               child_id
             )

    assert %{status: "completed"} = Arca.Repo.get(Arca.Schemas.Execution, child_id)
    assert Prima.Slots.status(Opus.Slots).child_active == 0

    assert [%{execution_id: ^child_id, input: @call, authority: %Authority{}}] =
             ScriptedWorker.calls()
  end

  test "a waiter killed after attach kills its runner, and its attempt lapses with everything given back",
       fx do
    %{ctx: ctx, auth: auth} = fx
    athanor_id = ctx.athanor_id

    start_supervised!({ScriptedWorker, ref: @scripted, script: [{:crash, :before_response}]})

    test = self()
    {_pid, ref} = spawn_monitor(fn -> run(fx, notify: test) end)
    assert_receive {:child_admitted, child_id}, 5_000
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000

    wait_until(fn -> child_id in ScriptedWorker.kills() end)

    wait_until(fn ->
      match?(
        %{state: "lapsed"},
        Arca.ExecutionAttempts.current(Prima.Actor.in_athanor(ctx.instance, athanor_id), child_id)
      )
    end)

    assert %{status: "failed"} = Arca.Repo.get(Arca.Schemas.Execution, child_id)

    wait_until(fn -> Sanctum.TestContext.invoke_budget(auth).in_flight == 0 end)
    wait_until(fn -> Prima.Slots.status(Opus.Slots).child_active == 0 end)

    # The lapse gives the slot back one write before the charge row
    # (Opus.Attempt), so the charge is waited on too, not read the moment
    # the slot is free.
    wait_until(
      fn ->
        Arca.BudgetReservations.charges(
          Prima.Actor.in_athanor(ctx.instance, athanor_id),
          auth.budget.id
        ) ==
          {:ok, []}
      end,
      2_000,
      "the lapsed attempt's charge to be given back"
    )
  end

  test "an exhausted script fails the child and releases everything", fx do
    %{ctx: ctx, auth: auth} = fx
    athanor_id = ctx.athanor_id

    start_supervised!({ScriptedWorker, ref: @scripted, script: []})

    assert {{:error, "script exhausted"}, child_id} = run(fx)

    assert %{state: "failed", outcome: "error"} =
             Arca.ExecutionAttempts.current(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               child_id
             )

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

    assert {:ok, []} =
             Arca.BudgetReservations.charges(
               Prima.Actor.in_athanor(ctx.instance, athanor_id),
               auth.budget.id
             )
  end

  # A root holds no charge of its own budget and names no other
  # dispatch's: a hold passed to its public entry is refused before its
  # admission, whose barrier would otherwise stamp that hold admitted.
  test "a root started with another dispatch's charge id is refused, that dispatch's pending charge as it was",
       %{ctx: ctx, auth: auth, attempt: attempt} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})
    actor = Sanctum.Context.actor(ctx)

    pending = %{
      id: "chg_pending",
      attempt: attempt,
      holder_execution_id: Prima.UUID7.execution_id()
    }

    :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, pending.id)

    try do
      :ok = Sanctum.Authority.take_charge(actor, auth, pending, pending.id, nil)

      assert_raise ArgumentError, ~r/charge/, fn ->
        Opus.run_root(ctx, "#{@scripted}:1.0.0", @call,
          charge: %{reservation_id: auth.budget.id, id: pending.id}
        )
      end

      assert ScriptedWorker.calls() == []

      assert {:ok, [%{id: "chg_pending", admitted_at: nil}]} =
               Arca.BudgetReservations.charges(actor, auth.budget.id)

      assert %{charged: 1} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1
    after
      Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, pending.id)
      Sanctum.Authority.give_back_charge(actor, auth.budget.id, pending.id)
    end
  end

  # A root names no budget and no slot: a root whose caller names another
  # chain's budget and held slot is refused before anything is admitted,
  # and the other chain's reservation and slot are left as they were.
  test "a root that names another chain's budget and held slot is refused, that slot left held",
       %{ctx: ctx, auth: auth, root_id: root_id} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})
    test = self()

    holder =
      spawn(fn ->
        :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, "chg_held")
        send(test, :held)

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :held

    assert_raise ArgumentError, ~r/budget_id, :held_invoke|held_invoke, :budget_id/, fn ->
      Opus.run_root(ctx, "#{@scripted}:1.0.0", @call,
        budget_id: auth.budget.id,
        held_invoke: "chg_held"
      )
    end

    actor = Sanctum.Context.actor(ctx)
    assert %{root_execution_id: ^root_id} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1
    assert ScriptedWorker.calls() == []

    assert {^holder, nil, _ref} =
             Sanctum.Authority.BudgetCounter.lookup(ctx.instance, auth.budget.id, "chg_held")
  end

  # A child's execution id is CYFR's to mint, as its charge's is: a caller
  # naming one, here another chain's live execution, is refused before
  # anything is admitted, so that execution's charge is left as it was.
  test "a child whose caller names another chain's execution as its id is refused", fx do
    %{ctx: ctx, auth: auth, root_id: root_id} = fx
    {_other, named} = other_child!(ctx)
    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})

    assert_raise ArgumentError, ~r/execution_id/, fn -> run(fx, execution_id: named.id) end

    assert ScriptedWorker.calls() == []
    refute Arca.Repo.get_by(Arca.Schemas.Execution, parent_execution_id: root_id)
    assert reservation(Sanctum.Context.actor(ctx), auth) == {0, 0}
  end

  # A run's root is the store's to derive (`Arca.Execution.admit/3`): a
  # root is its own and a child's is its parent's. A root or a child whose
  # caller names another root's as its own is refused before anything is
  # admitted; one that names none stands in its own tree, so a charge
  # under its attempt against the other root's reservation is refused as
  # another chain's, leaving that reservation as it was.
  test "a root naming another root as its own is refused, and a root's attempt charges no other root's reservation",
       %{ctx: ctx, auth: auth, root_id: root_id} do
    start_supervised!(
      {ScriptedWorker,
       ref: @scripted, script: [{:hold, self()}, %{"content" => []}, %{"content" => []}]}
    )

    actor = Sanctum.Context.actor(ctx)
    task = Task.async(fn -> Opus.run_root(ctx, "#{@scripted}:1.0.0", @call, []) end)
    assert_receive {:scripted_probe, runner, execution_id}, 10_000
    stored = Arca.Repo.get!(Arca.Schemas.Execution, execution_id).root_execution_id
    %{attempt: attempt} = Arca.ExecutionAttempts.current(actor, execution_id)
    taken = take(ctx, auth, attempt, "chg_own_root")
    send(runner, :continue)
    assert {:ok, %{status: :completed}} = Task.await(task, 15_000)

    assert {^execution_id, {:error, {:invoke_denied, :foreign_reservation}}, {0, 0}} =
             {stored, taken, reservation(actor, auth)}

    assert_raise ArgumentError, ~r/root_execution_id/, fn ->
      Opus.run_root(ctx, "#{@scripted}:1.0.0", @call, root_execution_id: root_id)
    end

    assert [_one] = ScriptedWorker.calls()
    assert reservation(actor, auth) == {0, 0}
  end

  # A root's id is its caller's to mint (a step, a schedule, a feed, a
  # stream, a frame): one another run's row already has is refused by
  # name, as a barrier refuses, with nothing admitted, dispatched or raised.
  test "a root under an id another run's row has is refused by name, that row as it was",
       %{ctx: ctx, root_id: root_id} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})
    row = Arca.Repo.get!(Arca.Schemas.Execution, root_id)

    attempts = fn ->
      Enum.filter(Arca.Repo.all(Arca.Schemas.ExecutionAttempt), &(&1.execution_id == root_id))
    end

    before = attempts.()

    assert {:error, :execution_id_taken} =
             Opus.run_root(ctx, "#{@scripted}:1.0.0", @call, execution_id: root_id)

    assert {:error, :execution_id_taken} =
             Opus.start_root(ctx, "#{@scripted}:1.0.0", @call, execution_id: root_id)

    assert %Prima.Refusal{class: :conflict} = Sanctum.Refusals.classify(:execution_id_taken)
    assert ScriptedWorker.calls() == []
    assert Arca.Repo.get!(Arca.Schemas.Execution, root_id) == row
    assert attempts.() == before
  end

  # A root has no parent: a root entry whose caller names one, here a
  # running chain's execution and attempt, is refused before anything is
  # admitted, so no uncharged child runs under that chain.
  test "a root naming a parent is refused, admitting nothing under that parent",
       %{ctx: ctx, root_id: root_id, attempt: attempt} do
    start_supervised!(
      {ScriptedWorker, ref: @scripted, script: [%{"content" => []}, %{"content" => []}]}
    )

    named = [parent_execution_id: root_id, attempt: attempt]

    assert_raise ArgumentError, ~r/parent_execution_id/, fn ->
      Opus.run_root(ctx, "#{@scripted}:1.0.0", @call, named)
    end

    assert_raise ArgumentError, ~r/parent_execution_id/, fn ->
      Opus.start_root(ctx, "#{@scripted}:1.0.0", @call, named)
    end

    assert ScriptedWorker.calls() == []
    refute Arca.Repo.get_by(Arca.Schemas.Execution, parent_execution_id: root_id)
  end

  # Whom a visit's questions go to is the visitor its share use names,
  # which the store verifies (`Opus.Tincture`): no caller names that
  # person, so a root entry given one is refused before anything is
  # admitted.
  test "a root naming the person it runs for is refused, admitting nothing", %{ctx: ctx} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})
    named = [visitor_id: "usr_someone_else"]

    assert_raise ArgumentError, ~r/visitor_id/, fn ->
      Opus.run_root(ctx, "#{@scripted}:1.0.0", @call, named)
    end

    assert_raise ArgumentError, ~r/visitor_id/, fn ->
      Opus.start_root(ctx, "#{@scripted}:1.0.0", @call, named)
    end

    assert_raise ArgumentError, ~r/visitor_id/, fn ->
      Opus.run_root_edge(ctx, "t:local.frame", "#{@scripted}:1.0.0", @call, named)
    end

    assert ScriptedWorker.calls() == []
  end

  test "a child naming another root as its own is refused, and a child's attempt charges no other root's reservation",
       fx do
    %{ctx: ctx, root_id: root_id} = fx

    start_supervised!(
      {ScriptedWorker,
       ref: @scripted, script: [{:hold, self()}, %{"content" => []}, %{"content" => []}]}
    )

    actor = Sanctum.Context.actor(ctx)
    other_auth = AuthorityFixtures.root!()
    other = AttemptFixtures.lineage!(ctx, %{authority: other_auth})
    task = Task.async(fn -> run(fx) end)
    assert_receive {:scripted_probe, runner, child_id}, 10_000
    stored = Arca.Repo.get!(Arca.Schemas.Execution, child_id).root_execution_id
    %{attempt: attempt} = Arca.ExecutionAttempts.current(actor, child_id)
    taken = take(ctx, other_auth, attempt, "chg_child_root")
    send(runner, :continue)
    assert {{:ok, %{status: :completed}}, ^child_id} = Task.await(task, 15_000)

    assert {^root_id, {:error, {:invoke_denied, :foreign_reservation}}, {0, 0}} =
             {stored, taken, reservation(actor, other_auth)}

    assert_raise ArgumentError, ~r/root_execution_id/, fn ->
      run(fx, root_execution_id: other.root_execution_id)
    end

    assert [_one] = ScriptedWorker.calls()
    assert reservation(actor, other_auth) == {0, 0}
  end

  # A charge taken under `attempt` against `auth`'s reservation, as the
  # gate takes one for a call of that attempt's chain, given back at once
  # when it was taken.
  defp take(ctx, auth, attempt, key) do
    actor = Sanctum.Context.actor(ctx)
    :ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, auth, key)
    charge = %{id: key, attempt: attempt, holder_execution_id: nil}

    case Sanctum.Authority.take_charge(actor, auth, charge, key, 60_000) do
      :ok ->
        Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, key)
        Sanctum.Authority.give_back_charge(actor, auth.budget.id, key)
        :ok

      refused ->
        refused
    end
  end

  # What `auth`'s reservation holds: its charged count and its slots in flight.
  defp reservation(actor, auth),
    do:
      {Arca.BudgetReservations.lookup(actor, auth.budget.id).charged,
       Sanctum.TestContext.invoke_budget(auth).in_flight}

  # Every child names its parent's attempt: one that names none is refused
  # before anything is stepped, charged or admitted, so no child holds a
  # place without the charge row a settlement gives back.
  test "a child that names no parent's attempt is refused and holds nothing", fx do
    %{ctx: ctx, auth: auth, root_id: root_id} = fx

    assert_raise ArgumentError, ~r/names its parent and the parent's attempt/, fn ->
      run(fx, attempt: nil)
    end

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    import Ecto.Query, only: [from: 2]

    assert [] =
             Arca.Repo.all(
               from(e in Arca.Schemas.Execution,
                 where: e.parent_execution_id == ^root_id and e.athanor_id == ^ctx.athanor_id,
                 select: e.id
               )
             )
  end

  # Another root of the athanor, with a reservation of its own, and a live
  # child of it.
  defp other_child!(ctx) do
    other = AttemptFixtures.lineage!(ctx, %{authority: AuthorityFixtures.root!()})

    {:ok, %{execution: child}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: Prima.UUID7.execution_id(),
          reference: "#{@scripted}:1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          parent_execution_id: other.parent_execution_id
        },
        parent_attempt: other.attempt,
        grant: AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    {other, child}
  end

  test "an expired hold refuses admission before anything is dispatched", fx do
    %{auth: auth, root_id: root_id} = fx

    start_supervised!({ScriptedWorker, ref: @scripted, script: [%{"content" => []}]})
    Cyfr.Test.StoreRefusal.expire_holds!()

    # Nothing was admitted: no child's admission was announced, and no row
    # or attempt stands under the root.
    assert {{:error, :hold_expired}, nil} = run(fx)
    refute Arca.Repo.get_by(Arca.Schemas.Execution, parent_execution_id: root_id)

    assert [] =
             Arca.Repo.all(Arca.Schemas.ExecutionAttempt)
             |> Enum.reject(&(&1.execution_id == root_id))

    assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    assert ScriptedWorker.calls() == []
  end

  test "what the runner emits and answers is masked with the key its attempt handed it", %{
    ctx: ctx
  } do
    secret = "sk-scripted-secret"

    # The person signed in, whose line the key's is: the reagent declares
    # a disclose-only key, their entry fits it, and they allow its line
    # always with that entry.
    {ctx, _user} = Sanctum.TestContext.person!(ctx)
    {reference, authority} = key_authority!(ctx)

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "scripted key",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => secret},
        disclose: true,
        destination: %{"hosts" => ["upstream.test"], "scheme" => "https"}
      })

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "ta",
        "secret key",
        Sanctum.Questions.line_digest("secret key"),
        %Prima.Question.Standing{effect: :allow, caller: :person},
        %{vault_entry_id: entry.id}
      )

    start_supervised!(
      {ScriptedWorker,
       ref: @scripted,
       script: [
         {:hold, self()},
         {:emit, [%{"type" => "text.delta", "text" => "the key is #{secret}"}]},
         %{"echo" => secret}
       ]}
    )

    id = Prima.UUID7.execution_id()

    run =
      Task.async(fn ->
        Dispatch.run(ctx, reference, @call, authority: authority, execution_id: id)
      end)

    # Held once its runner attached: its attempt hands it the key, under a
    # call number of its own, as a guest's `secret_get` is handed it.
    assert_receive {:scripted_probe, player, ^id}, 10_000
    attempt = AttemptFixtures.current!(ctx.athanor_id, id)

    assert %{"ok" => ^secret} =
             AttemptFixtures.call(attempt, "secret_get", %{"ask_no" => 1, "field" => "KEY"})

    send(player, :continue)
    assert {:ok, %{output: %{"echo" => "[REDACTED]"}}} = Task.await(run, 10_000)

    emitted =
      for %{type: "emit", data: data} <-
            Opus.events_since(ctx.instance, id, {0, 0}, ctx.athanor_id),
          do: data

    assert [%{"type" => "text.delta", "text" => "the key is [REDACTED]"}] = emitted
  end

  test "a cancel kills the runner through the worker service, and its exit report stops the attempt",
       %{ctx: ctx} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [:hang]})
    id = Prima.UUID7.execution_id()

    task =
      Task.async(fn ->
        Dispatch.run(ctx, "#{@scripted}:1.0.0", @call,
          authority: Authority.zero(),
          execution_id: id
        )
      end)

    wait_until(fn -> match?([_], ScriptedWorker.calls()) end, 5_000)

    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, id)
    assert {:error, _cancelled} = Task.await(task)

    assert id in ScriptedWorker.kills()
    assert %{status: "cancelled"} = Arca.Repo.get(Arca.Schemas.Execution, id)

    # The waiter is answered once the kill is asked; the attempt stops at its
    # runner's exit report, which comes after (Opus.Attempt's "A row
    # another's write ended").
    wait_until(
      fn -> Attempt.whereis(ctx.instance, id) == nil end,
      5_000,
      "the attempt to stop at its runner's exit report"
    )

    assert {:ok, %{attempts: []}} = ScriptedWorker.status()
  end

  # A crash of a runner, or a memory kill the worker service made, ends the
  # run and is reported: the work the tenant would be charged an unreaped
  # kill for is over, and the worker service said so. The waiter's kill of
  # its lost run would find the runner ended and be answered `:ok`, as a
  # kill of a live runner is (`c:Prima.WorkerAPI.kill/1`), so a count taken
  # there is a refusal the tenant did not earn.
  test "a runner that ends on its own closes the run and costs the athanor no unreaped kill", %{
    ctx: ctx
  } do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [{:probe, self()}, :hang]})
    id = Prima.UUID7.execution_id()
    athanor_id = ctx.athanor_id
    watch_unreaped!()

    task =
      Task.async(fn ->
        Dispatch.run(ctx, "#{@scripted}:1.0.0", @call,
          authority: Authority.zero(),
          execution_id: id
        )
      end)

    assert_receive {:scripted_probe, runner, ^id}, 10_000

    # The runner ends while it holds the run, its attempt still open.
    Process.exit(runner, :kill)

    assert {:error, {:uncertain, "Execution terminated: runner stopped without cleanup"}} =
             Task.await(task)

    # `Dispatch.run/3` answers the caller before the attempt process is
    # done: the attempt closes the row, settles the accounting and then
    # stops. Every assertion below reads state that settles on that path,
    # so the attempt being gone is the barrier they all wait behind —
    # without it this reads the accounting mid-flight and fails wherever
    # the scheduler happened to be.
    wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end, 5_000, "the attempt to stop")
    assert %{status: "failed"} = Arca.Repo.get(Arca.Schemas.Execution, id)

    # The athanor carries no note for it, and nothing was killed, because
    # nothing was left to kill.
    refute_received {:unreaped_kill, ^id, _count}
    assert unreaped_count(athanor_id) == 0
    refute id in ScriptedWorker.kills()

    # And the worker service answers a kill of that run as the contract
    # says: `:ok` for a runner of this boot that already ended, and
    # `:not_found` only where no runner of this boot ever held it.
    assert :ok = WorkerClient.kill(ctx.instance, ScriptedWorker.endpoint(), id)

    assert {:error, :not_found} =
             WorkerClient.kill(ctx.instance, ScriptedWorker.endpoint(), "exec_never_ran")
  end

  # The other half of the same distinction: a cancel ends the row and kills
  # what ran it, so the kill the run's end is counted by is still made and
  # still noted, however the runner's exit is reported afterwards.
  test "a cancel of the same run is still counted against the athanor", %{ctx: ctx} do
    start_supervised!({ScriptedWorker, ref: @scripted, script: [{:probe, self()}, :hang]})
    id = Prima.UUID7.execution_id()
    athanor_id = ctx.athanor_id
    watch_unreaped!()

    task =
      Task.async(fn ->
        Dispatch.run(ctx, "#{@scripted}:1.0.0", @call,
          authority: Authority.zero(),
          execution_id: id
        )
      end)

    assert_receive {:scripted_probe, _runner, ^id}, 10_000

    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, id)
    assert {:error, _cancelled} = Task.await(task)

    assert id in ScriptedWorker.kills()
    # The athanor is this test's alone, so its count is this run's kill.
    assert_received {:unreaped_kill, ^id, 1}
    assert unreaped_count(athanor_id) == 1
  end

  # Every unreaped kill noted from here on, forwarded to this process.
  defp unreaped_count(athanor_id) do
    Prima.Slots.status(Opus.Slots).unreaped
    |> Map.get(Opus.Attempt.slot_key(Arca.Test.SuiteBoot.instance(), athanor_id), 0)
  end

  defp watch_unreaped! do
    handler = "scripted-unreaped-#{System.unique_integer([:positive])}"
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :opus, :execution, :unreaped_kill],
        &__MODULE__.forward_unreaped/4,
        test
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc false
  def forward_unreaped(_event, %{unreaped_count: count}, metadata, test),
    do: send(test, {:unreaped_kill, metadata.execution_id, count})

  test "a waiter is killed once the answer it waits for is written, before it returns it", %{
    ctx: ctx
  } do
    start_supervised!(
      {ScriptedWorker, ref: @scripted, script: [{:crash, :after_persist}, %{"done" => true}]}
    )

    id = Prima.UUID7.execution_id()
    test = self()

    {_pid, ref} =
      spawn_monitor(fn ->
        answer =
          Dispatch.run(ctx, "#{@scripted}:1.0.0", @call,
            authority: Authority.zero(),
            execution_id: id
          )

        send(test, {:returned, answer})
      end)

    assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000
    refute_received {:returned, _}
    assert %{status: "completed"} = Arca.Repo.get(Arca.Schemas.Execution, id)
  end

  test "dispatch reaches the worker service at the endpoint its listener answers on" do
    start_supervised!({ScriptedWorker, ref: @scripted, script: []})

    assert [%{id: "wrk_scripted", url: url, reagents: [@scripted]} | _rest] =
             Application.get_env(:cyfr, :locus_runtime_workers)

    assert url == ScriptedWorker.url()
    assert "http://127.0.0.1:" <> port = url
    assert String.to_integer(port) > 0

    assert {:ok, %{service: "wrk_scripted", boot: boot, endpoint: %{url: ^url}}} =
             Dispatch.worker("#{@scripted}:1.0.0")

    assert boot == boot()
    assert {:ok, %{boot: ^boot, attempts: []}} = WorkerClient.status(ScriptedWorker.endpoint())

    # A kill of a run no runner runs finds nothing, and is no failure.
    instance = Arca.Test.SuiteBoot.instance()

    assert {:error, :not_found} =
             WorkerClient.kill(instance, ScriptedWorker.endpoint(), "exec_none")

    assert :ok = Dispatch.stop(instance, "exec_none")
    assert ScriptedWorker.kills() == ["exec_none"]
  end

  test "a start whose answer was lost after the runner attached is left to that runner, never dispatched again",
       %{ctx: ctx} do
    start_supervised!(
      {ScriptedWorker, ref: @scripted, script: [%{"content" => "once"}], lose_start_answer: true}
    )

    id = Prima.UUID7.execution_id()

    assert {:ok, %{status: :completed, output: %{"content" => "once"}}} =
             Dispatch.run(ctx, "#{@scripted}:1.0.0", @call,
               authority: Authority.zero(),
               execution_id: id
             )

    assert [%{execution_id: ^id}] = ScriptedWorker.calls()

    assert %{state: "completed", outcome: "ok"} =
             Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

    # The run answers before its attempt has stopped.
    wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end, 5_000, "the attempt to stop")
  end

  defp post(route, headers, body) do
    {:ok, response} =
      Req.request(
        method: :post,
        url: ScriptedWorker.url() <> route,
        headers: headers,
        body: body,
        retry: false,
        decode_body: false
      )

    {response.status, Jason.decode!(response.body)}
  end

  defp signed(key, body, service \\ ScriptedWorker.service()) do
    request = %{
      service: service,
      boot: "boot_test",
      ts: System.system_time(:millisecond),
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    }

    {:ok, header} = WorkerAuth.request_header(key, request, body)
    [{WorkerWire.auth_header(), header}]
  end

  defp dispatch_key do
    {:ok, worker_key} = Opus.Keys.locus_runtime_key(ScriptedWorker.service())
    WorkerAuth.dispatch_key(worker_key)
  end

  describe "the listener" do
    setup do
      start_supervised!({ScriptedWorker, ref: @scripted, script: []})
      :ok
    end

    test "refuses a request its service's key did not sign before reading the body" do
      body = Jason.encode!(WorkerWire.request_body(:status, %{}))
      route = WorkerWire.worker_route(:status)

      assert {401, %{"error" => "malformed"}} = post(route, [], body)

      other = WorkerAuth.dispatch_key(:crypto.strong_rand_bytes(32))
      assert {401, %{"error" => "bad_mac"}} = post(route, signed(other, body), body)

      assert {200, %{"ok" => %{"service" => "wrk_scripted"}}} =
               post(route, signed(dispatch_key(), body), body)
    end

    test "refuses a header made for another service, and one presented again" do
      body = Jason.encode!(WorkerWire.request_body(:status, %{}))
      route = WorkerWire.worker_route(:status)

      assert {401, %{"error" => "malformed"}} =
               post(route, signed(dispatch_key(), body, "wrk_other"), body)

      once = signed(dispatch_key(), body)
      assert {200, %{"ok" => _status}} = post(route, once, body)
      assert {401, %{"error" => "replayed"}} = post(route, once, body)
    end

    # Each request is signed afresh, as a client signs one: a header the
    # listener has seen is refused `replayed` before its body is read.
    test "refuses a body that is not the one the header named, at another version, or not its route's" do
      body = Jason.encode!(WorkerWire.request_body(:status, %{}))

      assert {401, %{"error" => "bad_mac"}} =
               post(WorkerWire.worker_route(:status), signed(dispatch_key(), body), body <> " ")

      assert {400, %{"error" => "malformed"}} =
               post(WorkerWire.worker_route(:kill), signed(dispatch_key(), body), body)

      kill = Jason.encode!(WorkerWire.request_body(:kill, %{"runner" => "r1"}))

      assert {400, %{"error" => "malformed"}} =
               post(WorkerWire.worker_route(:kill), signed(dispatch_key(), kill), kill)

      # The body's version is read before its op.
      for unversioned <- [~s({"op":"status","args":{}}), ~s({"v":5,"op":"status","args":{}})] do
        assert {400, %{"v" => 4, "error" => "unknown_version"}} =
                 post(
                   WorkerWire.worker_route(:status),
                   signed(dispatch_key(), unversioned),
                   unversioned
                 )
      end

      assert {404, %{"error" => "not_found"}} =
               post("/worker/v1/other", signed(dispatch_key(), body), body)
    end

    test "refuses a body past the host API's bound without serving it" do
      body = String.duplicate("x", Prima.HostAPI.max_body_bytes() + 1)

      assert {413, %{"error" => "malformed"}} =
               post(WorkerWire.worker_route(:kill), signed(dispatch_key(), body), body)

      assert ScriptedWorker.kills() == []
    end
  end

  describe "the host listener its runners reach" do
    setup do
      start_supervised!({ScriptedWorker, ref: @scripted, script: []})

      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: ScriptedWorker.service()
        )

      {:ok, fixture: fixture, url: ScriptedWorker.host_url()}
    end

    test "is a real host listener, bound on a port of its own", %{url: url} do
      assert "http://127.0.0.1:" <> port = url
      refute url == Cyfr.Test.RuntimeService.host_url()
      assert String.to_integer(port) > 0
    end

    @tag :capture_log
    test "refuses a header at another version before it reads the body", %{url: url} do
      header =
        "v2 kind=call athanor_id=ath_x execution_id=exec_x attempt=att_x fence=1 generation=1 " <>
          "service=wrk_scripted boot=b runner=r member=m ts=1 nonce=n body=00 mac=AA"

      assert {401, %{"connection" => "close"}, %{"v" => 4, "error" => "unknown_version"}} =
               unread_post(url, WorkerWire.host_route(:renew), header)
    end

    @tag :capture_log
    test "refuses a body at another version once it is opened", %{fixture: fixture, url: url} do
      body = ~s({"v":5,"op":"renew","args":{"attempts":["#{fixture.attempt}"]}})

      assert {400, %{"v" => 4, "error" => "unknown_version"}} =
               host_call(url, fixture, :renew, body)

      assert %{state: "running", lease_until: lease} = attempt_row(fixture)

      # The same call at this version is answered.
      body =
        Jason.encode!(
          WorkerWire.request_body(:renew, %{
            "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
          })
        )

      assert {200, %{"v" => 4, "ok" => %{} = renewals}} = host_call(url, fixture, :renew, body)
      assert %{"lease_until" => _} = renewals[AttemptFixtures.wire(fixture, fixture.attempt)]
      assert DateTime.compare(attempt_row(fixture).lease_until, lease) in [:gt, :eq]
    end

    test "refuses a call addressed to another member at the same generation", %{
      fixture: fixture,
      url: url
    } do
      body =
        Jason.encode!(
          WorkerWire.request_body(:renew, %{
            "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
          })
        )

      other = "cyfr@elsewhere#boot_" <> Prima.UUID7.generate_id("peer")

      log =
        capture_log(fn ->
          assert {401, %{"v" => 4, "error" => "lost"}} =
                   host_call(url, fixture, :renew, body, member: other)
        end)

      assert log =~ "member_mismatch"
      refute log =~ "generation_mismatch"

      assert {200, %{"ok" => %{}}} = host_call(url, fixture, :renew, body)
    end

    @tag :capture_log
    test "lapses nothing on an exit report naming another member", %{fixture: fixture, url: url} do
      other = "cyfr@elsewhere#boot_" <> Prima.UUID7.generate_id("peer")

      assert {200, %{"v" => 4, "error" => "lost"}} = exit_report(url, fixture, other)
      assert %{state: "running"} = attempt_row(fixture)
      assert Process.alive?(fixture.pid)

      # The report naming this member lapses the attempt its runner held.
      assert {200, %{"v" => 4, "ok" => true}} = exit_report(url, fixture, fixture.member)

      assert {:error, {:uncertain, "Execution terminated: runner stopped without cleanup"}} =
               AttemptWaiter.await(fixture.pid, fixture.close)

      assert %{state: "lapsed"} = attempt_row(fixture)
    end
  end

  defp attempt_row(fixture),
    do:
      Arca.ExecutionAttempts.get(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), fixture.athanor_id),
        fixture.attempt
      )

  # One host call of `fixture`'s attempt with the JSON `body`, sealed and
  # signed as a runner makes it, the header naming `:member` when given.
  # Answers the status and the answer, opened when sealed.
  defp host_call(url, fixture, callback, body, opts \\ []) do
    fields =
      Map.merge(fixture.keys.attempt, %{
        boot: fixture.boot,
        runner: fixture.runner,
        member: Keyword.get(opts, :member, fixture.member),
        ts: System.system_time(:millisecond),
        nonce: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      })

    {:ok, sealed} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, body)
    {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, sealed)

    {:ok, response} =
      Req.request(
        method: :post,
        url: url <> WorkerWire.host_route(callback),
        headers: [{WorkerWire.auth_header(), header}],
        body: sealed,
        retry: false,
        decode_body: false
      )

    answer =
      case WorkerAuth.open_call(fixture.keys.seal, :answer, fields, response.body) do
        {:ok, json} -> json
        {:error, :unsealable} -> response.body
      end

    {response.status, Jason.decode!(answer)}
  end

  # A report of the exit of `fixture`'s runner, naming `member`, signed with
  # the scripted worker service's dispatch key as it reports one.
  defp exit_report(url, fixture, member) do
    body =
      :runner_exited
      |> WorkerWire.request_body(%{
        "member" => member,
        "runner" => fixture.runner,
        "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
      })
      |> Jason.encode!()

    fields = %{
      service: ScriptedWorker.service(),
      boot: fixture.boot,
      ts: System.system_time(:millisecond),
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    }

    {:ok, header} = WorkerAuth.report_header(dispatch_key(), fields, body)

    {:ok, response} =
      Req.request(
        method: :post,
        url: url <> WorkerWire.host_route(:runner_exited),
        headers: [{WorkerWire.auth_header(), header}],
        body: body,
        retry: false,
        decode_body: false
      )

    {response.status, Jason.decode!(response.body)}
  end

  # A request declaring a body it never sends: an answer that arrives was
  # given without reading it, and the listener closes the connection
  # rather than read the rest to reuse it.
  defp unread_post(url, path, header) do
    "http://127.0.0.1:" <> port = url

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "POST ",
        path,
        " HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: 1024\r\n",
        WorkerWire.auth_header(),
        ": ",
        header,
        "\r\n\r\n"
      ])

    {:ok, response} = read_until_closed(socket, "")
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> status_line | lines] = String.split(head, "\r\n")
    {status, _reason} = Integer.parse(status_line)

    headers =
      Map.new(lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    {status, headers, Jason.decode!(body)}
  end

  defp read_until_closed(socket, read) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, more} -> read_until_closed(socket, read <> more)
      {:error, :closed} -> {:ok, read}
      {:error, :timeout} -> {:still_open, read}
    end
  end
end
