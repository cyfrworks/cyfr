# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("../integration/runtime/support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.Test.SandboxTest.WorkingView do
  @moduledoc false
  # A view that, once connected, starts work beside itself, unlinked, on a
  # task supervisor, and hands the test the work's pid. The work outlives
  # the view: it ends `work_ms` (100 unless the session names it) after the
  # view has gone. Told `{:busy, ms}`, the view is busy that long before it
  # reads its next message, a stop included; told `:stick`, it waits in its
  # `handle_info` until it is told `:release`. Either way it tells the test
  # first.
  use Phoenix.LiveView

  @impl true
  def mount(_params, %{"test" => test} = session, socket) do
    if connected?(socket) do
      view = self()
      work_ms = Map.get(session, "work_ms", 100)

      {:ok, work} =
        Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
          ref = Process.monitor(view)

          receive do
            # sleep-ok: the work the view leaves behind, work_ms after it has gone (100, or 700
            # against end_views' 1 s deadline, which the view's 700 ms busy stop shares)
            {:DOWN, ^ref, :process, ^view, _reason} -> Process.sleep(work_ms)
          end
        end)

      send(test, {:work, work})
    end

    {:ok, assign(socket, :test, test)}
  end

  @impl true
  def handle_info({:busy, ms}, socket) do
    send(socket.assigns.test, {:busy, self()})
    # sleep-ok: the view busy for the ms it is told before its stop: 700 beside 700 ms of
    # work, each inside end_views' 1 s deadline alone and past it together
    Process.sleep(ms)
    {:noreply, socket}
  end

  def handle_info(:stick, socket) do
    send(socket.assigns.test, {:stuck, self()})

    receive do
      :release -> {:noreply, socket}
    end
  end

  @impl true
  def render(assigns), do: ~H"<p>working</p>"
end

defmodule Cyfr.Test.SandboxTest.OwnershipTap do
  @moduledoc false
  # A `:logger` handler that reports each event at error level or above
  # naming `DBConnection.OwnershipError` to the collector its config names,
  # as the suite's ownership gate counts them.

  def log(%{msg: msg}, %{config: %{to: collector}}) do
    text =
      case msg do
        {:string, chardata} -> IO.chardata_to_string(chardata)
        {:report, report} -> inspect(report)
        {format, args} -> format |> :io_lib.format(args) |> IO.chardata_to_string()
      end

    if text =~ "OwnershipError", do: send(collector, {:report, make_ref(), text})
  end
end

defmodule Cyfr.Test.SandboxTest do
  @moduledoc """
  A sync test's background work is stopped before its sandbox owner is:
  every dynamic supervisor this repository's applications start is swept,
  and each child's last database work lands while the owner still holds
  the connection, but a fill's and Aqua's: a fill's attempt, keeper and
  pulls, and a thread's runner with its loop and the loop's workers, are
  killed in the same instant as the test's descendants, however each was
  started, and no runner is started again. The runtime's runners are swept through the
  runtime role's test control instead: a runner the test left busy is
  ended and its exit reported, and the fresh runners stay pooled for the
  next test.

  `end_views/0` finds each view a test mounted as the test supervisor's
  LiveView child and the views' work by the test among its callers, and
  awaits both within a deadline past which it names what still runs.
  """

  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Cyfr.Test.{Sandbox, TwoServices}
  alias Cyfr.Test.SandboxTest.WorkingView
  alias Cyfr.Test.NestedExecution, as: Probe

  @endpoint CyfrWeb.Endpoint

  @apps_root Path.expand("../../..", __DIR__) <> "/"

  test "every dynamic supervisor the repository's running applications start is swept" do
    running = repository_dynamic_supervisors()
    assert running != []
    assert Enum.sort(running) == Enum.sort(Enum.filter(Sandbox.supervisors(), &Sandbox.whereis/1))
  end

  @tag ownership_timeout: 1_000
  test "the ownership timeout tag reaches this test's checkout", tags do
    ExUnit.CaptureLog.capture_log(fn ->
      owner = Sandbox.setup!(tags)
      assert Ecto.Adapters.SQL.Sandbox.allow(Arca.Repo, owner, self()) != :not_found

      # Observe the checkout's expiry without issuing a query after it has
      # been reclaimed, which would itself log an ownership error.
      Prima.Test.Wait.wait_until(
        fn -> Ecto.Adapters.SQL.Sandbox.allow(Arca.Repo, owner, self()) == :not_found end,
        5_000,
        "the checkout's tagged ownership timeout"
      )
    end)
  end

  describe "a sync test's work" do
    setup do
      collector = spawn(fn -> collect(%{}) end)

      # Registered before the sandbox, so it runs after the owner is gone.
      on_exit(fn ->
        send(collector, {:reports, self()})
        assert_receive {:reports, reports}, 5_000

        for name <- swept_by_stopping() do
          assert match?({:ok, _}, Map.get(reports, name)),
                 "#{inspect(name)}'s child did not finish its database work before the owner " <>
                   "stopped: #{inspect(Map.get(reports, name, :never_stopped))}"
        end
      end)

      Sandbox.setup!()
      {:ok, collector: collector}
    end

    test "is stopped under every dynamic supervisor while the owner still holds the connection",
         %{collector: collector} do
      last_query_children!(collector)
    end

    test "finishes its database work though a process the test left was in the middle of its own",
         %{collector: collector} do
      last_query_children!(collector)
      test = self()
      spawn(fn -> using_the_connection(test) end)
      assert_receive :using, 5_000
    end

    # As a request from outside the test's processes starts one: it leads
    # back to its supervisor alone, whose turn comes before the attempts'.
    test "finishes its database work though a task nobody asks to finish was in the middle of its own",
         %{collector: collector} do
      last_query_children!(collector)
      test = self()

      {:ok, _task} =
        Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
          Process.delete(:"$callers")
          using_the_connection(test)
        end)

      assert_receive :using, 5_000
    end
  end

  describe "a waiting call's slot its holder still held at the test's end" do
    setup do
      instance = Arca.Test.SuiteBoot.instance()
      budget = %Prima.Authority.Budget{id: "bgt_#{System.unique_integer([:positive])}", cap: 1}
      test = self()

      # Started before the sandbox, so the sweep spares it. Told to, it
      # holds the shared connection in a transaction from inside the test,
      # so the give-back the sweep's kill of the holder starts waits for the
      # connection; it lets go once that give-back has ended, or 2 s after it
      # started waiting, whichever comes first.
      blocker =
        spawn(fn ->
          receive do
            {:hold, holder} ->
              on_suite(fn ->
                Arca.Repo.transaction(fn ->
                  send(test, :holding)
                  await_give_back(holder)
                end)
              end)
          end
        end)

      # Registered before the sandbox, so it runs after the sweep.
      on_exit(fn ->
        assert Sanctum.Authority.BudgetCounter.watched(instance.id, budget.id, "held") == nil
      end)

      Sandbox.setup!()
      {:ok, instance: instance, budget: budget, blocker: blocker}
    end

    test "is given back before the sweep stops the give-back, so no slot outlives the test",
         %{instance: instance, budget: budget, blocker: blocker} do
      test = self()
      actor = %{Prima.Actor.system(instance) | athanor_id: "ath_sweep"}

      holder =
        spawn(fn ->
          charge = {actor, budget.id, "chg_sweep"}

          acquired =
            Sanctum.Authority.BudgetGuard.acquire(instance, budget, "held", self(), charge)

          send(test, {:acquired, acquired})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:acquired, :ok}
      send(blocker, {:hold, holder})
      assert_receive :holding
    end
  end

  describe "a slot still held by a dead holder when the sweep's bound passes" do
    test "fails the sweep, named, once the sweep has stopped everything it stops" do
      instance = Arca.Test.SuiteBoot.instance()
      budget = %Prima.Authority.Budget{id: "bgt_#{System.unique_integer([:positive])}", cap: 1}

      # Taken for a holder that then dies while the guard is suspended, so
      # no guard gives its slot back before the sweep's bound passes. The
      # guard is resumed when the test ends, and gives it back then.
      test = self()

      holder =
        spawn(fn ->
          send(
            test,
            {:taken, Sanctum.Authority.BudgetGuard.acquire(instance, budget, "orphan", self())}
          )

          receive do
            :die -> :ok
          end
        end)

      assert_receive {:taken, :ok}
      guard = Process.whereis(Sanctum.Authority.BudgetGuard)
      on_exit(fn -> :sys.resume(guard) end)
      :ok = :sys.suspend(guard)
      gone = Process.monitor(holder)
      send(holder, :die)
      assert_receive {:DOWN, ^gone, :process, ^holder, _reason}

      # Work on a supervisor the sweep stops after the give-backs'.
      {:ok, later} =
        Task.Supervisor.start_child(Opus.TaskSupervisor, fn ->
          receive do
            :never -> :ok
          end
        end)

      watch = Process.monitor(later)
      swept = spawn(fn -> :ok end)

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.sweep!(swept, [], 100) end
      assert error.message =~ budget.id
      assert_received {:DOWN, ^watch, :process, ^later, _reason}
    end
  end

  # Once `holder` is gone, the guard's give-back of its slot: awaited to its
  # end, or 2 s, while the caller holds the connection it waits for.
  defp await_give_back(holder) do
    ref = Process.monitor(holder)
    assert_receive {:DOWN, ^ref, :process, ^holder, _reason}, 30_000
    guard = Process.whereis(Sanctum.Authority.BudgetGuard)

    Prima.Test.Wait.wait_until(
      fn -> give_back(guard) != nil end,
      10_000,
      "the guard's give-back to start"
    )

    give_back = give_back(guard)
    watch = Process.monitor(give_back)

    receive do
      {:DOWN, ^watch, :process, _pid, _reason} -> :ok
    after
      2_000 -> :ok
    end
  end

  # The give-back waits for the connection the caller holds, so it is
  # still running once found.
  defp give_back(guard) do
    Sanctum.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.find(fn task ->
      case Process.info(task, :dictionary) do
        {:dictionary, dictionary} -> Keyword.get(dictionary, :"$callers") == [guard]
        nil -> false
      end
    end)
  end

  describe "a sync test's descendants" do
    setup do
      collector = spawn(fn -> collect(%{}) end)

      # Registered before the sandbox, so it runs after the sweep: the one
      # scheduler is given back, and nothing the test left may have run
      # once its sibling was killed.
      schedulers = :erlang.system_info(:schedulers_online)

      on_exit(fn ->
        :erlang.system_flag(:schedulers_online, schedulers)
        send(collector, {:reports, self()})
        assert_receive {:reports, reports}, 5_000

        assert reports == %{},
               "a descendant ran after the sweep killed its sibling: #{inspect(reports)}"
      end)

      Sandbox.setup!()
      {:ok, collector: collector}
    end

    # Each sibling watches the other and, told of its end, writes — the
    # shape of a provisioning keeper releasing the claim of the attempt it
    # watches (`Sanctum.Provisioning.keep/2`). One holds the shared
    # connection as a query in flight does, so whichever is killed first,
    # the kill either cuts the connection under the other's write or leaves
    # one alive to make it. On one scheduler, with the siblings above the
    # test's priority, a sibling free to run when the other ends always
    # runs before a next kill the sweep waited to send: the sweep must send
    # every kill before it lets any of them run.
    test "are all killed before any of them runs again, so none writes after a kill",
         %{collector: collector} do
      test = self()
      holding = sibling(test, collector, :holding, true)
      watching = sibling(test, collector, :watching, false)
      send(holding, {:watch, watching})
      send(watching, {:watch, holding})
      assert_receive {:watching, ^holding}, 5_000
      assert_receive {:watching, ^watching}, 5_000
      :erlang.system_flag(:schedulers_online, 1)
    end
  end

  describe "a fill started outside the test's processes" do
    setup do
      collector = spawn(fn -> collect(%{}) end)
      tap = :cyfr_sandbox_fill_tap

      :ok =
        :logger.add_handler(tap, Cyfr.Test.SandboxTest.OwnershipTap, %{
          level: :error,
          config: %{to: collector}
        })

      # Registered before the sandbox, so it runs after the owner is gone:
      # nothing of the fill may have queried after the sweep's first kill.
      schedulers = :erlang.system_info(:schedulers_online)

      on_exit(fn ->
        :erlang.system_flag(:schedulers_online, schedulers)
        :logger.remove_handler(tap)
        send(collector, {:reports, self()})
        assert_receive {:reports, reports}, 5_000

        assert reports == %{},
               "the fill ran on after the sweep cut the connection: #{inspect(Map.values(reports))}"
      end)

      # A seed of one reagent, put back after the owner has gone like the
      # collector above.
      dir = Path.join(System.tmp_dir!(), "sandbox_fill_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      unit =
        Path.join([
          dir,
          "seed" | Compendium.EntryPath.version_dir("r", "local", "foo", "1.0.0")
        ])

      File.mkdir_p!(unit)
      File.write!(Path.join(unit, "reagent.wasm"), Cyfr.Test.Guests.wasm(:reagent))

      for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
        path = Path.join([unit | segments])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, bytes)
      end

      File.write!(
        Path.join(unit, "cyfr-manifest.json"),
        Jason.encode!(%{
          "name" => "foo",
          "version" => "1.0.0",
          "caps" => %{"egress" => %{"domains" => []}}
        })
      )

      File.cp_r!(Path.expand("../../../../seed/aqua", __DIR__), Path.join([dir, "seed", "aqua"]))
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(dir, "base")})
      Prima.Test.Env.put_app_env(:arca, :seed_path, Path.join(dir, "seed"))

      Sandbox.setup!()
      {:ok, collector: collector}
    end

    # A host call over the worker wire asks for a fill from a process that
    # leads back to no descendant of the test, as the timer's process does
    # here. The fill is parked at its first commit, between two of its
    # queries, until a descendant that holds the shared connection, as a
    # query in flight does, has ended. The sweep's kill of that descendant
    # cuts the connection; a fill left to run would make its next query
    # into no owner, and its attempt would record that it ended abnormally
    # at error level. On one scheduler, with the fill above the test's
    # priority, a fill free to run runs before the sweep reaches its
    # supervisor: the sweep must end it in the same instant as the
    # descendant.
    test "is ended with the test's descendants, so it never queries after a kill" do
      test = self()
      n = System.unique_integer([:positive])
      user_id = "github|https://github.com|sandbox-fill-#{n}"
      {:ok, slugs} = Sanctum.Tenancy.Athanors.person_slugs(nil, "Sandbox fill #{n}")

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.create_personal(
          Arca.Test.SuiteBoot.instance(),
          %{name: "Sandbox fill #{n}", owner_user_id: user_id, created_by: user_id},
          slugs
        )

      athanor_id = athanor.id
      once = :atomics.new(1, [])
      handler = {__MODULE__, make_ref()}
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          Arca.StorageProjectionChanges.event(),
          fn _event, _measurements, metadata, _config ->
            if metadata.athanor_id == athanor_id and
                 metadata.root == Compendium.EntryPath.root() and
                 :atomics.compare_exchange(once, 1, 0, 1) == :ok do
              Process.flag(:priority, :high)
              send(test, {:parked, self()})

              receive do
                {:watch, holder} ->
                  ref = Process.monitor(holder)

                  receive do
                    {:DOWN, ^ref, :process, ^holder, _reason} -> :ok
                  end
              end
            end
          end,
          nil
        )

      ctx = %{Sanctum.TestContext.local() | user_id: user_id, athanor_id: athanor_id}
      {:ok, _timer} = :timer.apply_after(0, Sanctum.Provisioning, :start_provisioning, [ctx])
      assert_receive {:parked, fill}, 30_000
      refute test in callers(fill)

      holder =
        spawn(fn ->
          on_suite(fn ->
            Arca.Repo.checkout(fn ->
              send(test, :holding)

              receive do
                :never -> :ok
              end
            end)
          end)
        end)

      assert_receive :holding, 5_000
      send(fill, {:watch, holder})
      :erlang.system_flag(:schedulers_online, 1)
    end
  end

  describe "a runner and its loop left at work" do
    setup do
      collector = spawn(fn -> collect(%{}) end)
      supervisor = Process.whereis(Aqua.RunnerSupervisor)

      # Registered before the sandbox, so it runs after the sweep: neither
      # may have run once the holder was killed, and the runner may have
      # been started once only.
      schedulers = :erlang.system_info(:schedulers_online)

      on_exit(fn ->
        :erlang.system_flag(:schedulers_online, schedulers)
        send(collector, {:reports, self()})
        assert_receive {:reports, reports}, 5_000

        assert [{{:started, _runner}, :runner}] = Map.to_list(reports),
               "a runner or its loop ran after the sweep killed the holder, or the runner " <>
                 "was started again: #{inspect(reports)}"

        assert_runners_given_back(supervisor)
      end)

      Sandbox.setup!()
      {:ok, collector: collector}
    end

    # A loop that has committed its turn goes on to announce it, and its
    # runner, told of a loop's death, reads the turn to settle it
    # (`Aqua.Runner`'s `crashed/2`): each answers another process's end
    # with a query. Neither leads back to the test: the runner is its
    # supervisor's child and the loop a task of Aqua's task supervisor, as
    # here. The holder has the shared connection as a query in flight
    # does, so the sweep's kill of it cuts the connection. On one
    # scheduler, with both above the test's priority, either one free to
    # run runs before the sweep reaches its supervisor: the sweep must end
    # them in the same instant as the holder. The runner is a transient
    # child, as `Aqua.Runner` is, so its supervisor would start it again
    # once it was killed: the sweep must hold the supervisor meanwhile.
    test "are ended with the test's descendants, and the runner is not started again",
         %{collector: collector} do
      test = self()

      {:ok, runner} =
        DynamicSupervisor.start_child(Aqua.RunnerSupervisor, %{
          id: :runner,
          restart: :transient,
          start:
            {Task, :start_link,
             [
               fn ->
                 Process.flag(:trap_exit, true)
                 Process.flag(:priority, :high)
                 Process.delete(:"$callers")
                 send(collector, {:report, {:started, self()}, :runner})
                 watch(test, collector, :runner)
               end
             ]}
        })

      {:ok, loop} =
        Task.Supervisor.start_child(Aqua.TaskSupervisor, fn ->
          Process.flag(:priority, :high)
          Process.delete(:"$callers")
          watch(test, collector, :loop)
        end)

      holder =
        spawn(fn ->
          on_suite(fn ->
            Arca.Repo.checkout(fn ->
              send(test, :holding)
              receive do: (:never -> :ok)
            end)
          end)
        end)

      assert_receive :holding, 5_000
      send(runner, {:watch, loop})
      send(loop, {:watch, holder})
      assert_receive {:watching, ^runner}, 5_000
      assert_receive {:watching, ^loop}, 5_000
      refute Enum.any?([runner, loop], &(&1 in Sandbox.descendants(test)))
      :erlang.system_flag(:schedulers_online, 1)
    end
  end

  describe "a thread's runner" do
    setup do
      # Counts the processes the runners' supervisor starts from here on.
      supervisor = Process.whereis(Aqua.RunnerSupervisor)
      starts = spawn(fn -> count_starts(supervisor, []) end)
      on_exit(fn -> Process.exit(starts, :kill) end)

      # Registered before the sandbox, so it runs after the sweep.
      {:ok, seen} = Agent.start(fn -> nil end)

      on_exit(fn ->
        {thread_id, runner} = Agent.get(seen, & &1)
        Agent.stop(seen)
        send(starts, {:starts, self()})
        assert_receive {:starts, started}, 5_000

        refute Process.alive?(runner), "the runner outlived the sweep"
        assert started == [runner], "the sweep's kill had the runner started again"
        assert Aqua.Runner.whereis(Arca.Test.SuiteBoot.instance(), thread_id) == nil
        assert_runners_given_back(supervisor)
      end)

      Sandbox.setup!()
      {:ok, seen: seen, starts: starts, supervisor: supervisor}
    end

    test "is killed by the sweep and not started again",
         %{seen: seen, starts: starts, supervisor: supervisor} do
      {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      athanor_id = Sanctum.Test.People.athanor!(user).id

      {:ok, thread} =
        Arca.Test.Days.thread(Sanctum.Context.actor(%{ctx | athanor_id: athanor_id}))

      1 = :erlang.trace(supervisor, true, [:procs, {:tracer, starts}])
      assert {:ok, runner} = Aqua.Runner.ensure(ctx.instance, thread.id, athanor_id)
      spec = Aqua.Runner.child_spec({ctx.instance, thread.id, athanor_id})
      assert {Aqua.Runner, :start_link, _} = spec.start
      assert spec.restart == :transient
      Agent.update(seen, fn _ -> {thread.id, runner} end)
    end
  end

  describe "holding_runners/2" do
    setup do
      Sandbox.setup!()
      {:ok, supervisor: Process.whereis(Aqua.RunnerSupervisor)}
    end

    test "with no runner at all gives the same supervisor back", %{supervisor: supervisor} do
      assert Sandbox.holding_runners(fn -> :swept end) == :swept
      assert_runners_given_back(supervisor)
    end

    test "gives the supervisor back with its living children when the kills fail",
         %{supervisor: supervisor} do
      [killed, kept] =
        for name <- [:killed, :kept] do
          {:ok, pid} =
            DynamicSupervisor.start_child(Aqua.RunnerSupervisor, %{
              id: name,
              restart: :transient,
              start: {Agent, :start_link, [fn -> name end]}
            })

          pid
        end

      error =
        assert_raise ExUnit.AssertionError, fn ->
          Sandbox.holding_runners(fn ->
            ref = Process.monitor(killed)
            Process.exit(killed, :kill)
            assert_receive {:DOWN, ^ref, :process, ^killed, :killed}
            flunk("the kills failed")
          end)
        end

      assert error.message == "the kills failed"
      assert Process.whereis(Aqua.RunnerSupervisor) == supervisor

      assert [{:undefined, ^kept, :worker, [Agent]}] =
               DynamicSupervisor.which_children(supervisor)

      assert Agent.get(kept, & &1) == :kept
    end

    test "with no supervisor running runs the kills alone" do
      # Put back before the sandbox's sweep, which runs after this.
      on_exit(fn ->
        if Process.whereis(Aqua.RunnerSupervisor) == nil,
          do: {:ok, _pid} = Supervisor.restart_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
      end)

      :ok = Supervisor.terminate_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
      assert Sandbox.holding_runners(fn -> :swept end) == :swept
      {:ok, fresh} = Supervisor.restart_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
      assert_runners_given_back(fresh)
    end

    test "a supervisor that goes down while it is held is left to its tree",
         %{supervisor: supervisor} do
      assert Sandbox.holding_runners(fn ->
               :ok = Supervisor.terminate_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
               {:ok, fresh} = Supervisor.restart_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
               fresh
             end) == Process.whereis(Aqua.RunnerSupervisor)

      refute Process.alive?(supervisor)
      assert_runners_given_back(Process.whereis(Aqua.RunnerSupervisor))
    end

    # The supervisor's state is its own. With the field this reads gone, as
    # another Elixir could have it, the forgetting fails inside the
    # supervisor, which stays suspended until it is replaced.
    test "a supervisor whose state cannot be read is replaced, and the test fails",
         %{supervisor: supervisor} do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          Sandbox.holding_runners(fn ->
            :sys.replace_state(supervisor, &Map.delete(&1, :children))
          end)
        end

      assert error.message =~ "could not be given back after the sweep's kills"
      assert error.message =~ "it was replaced"
      refute Process.alive?(supervisor)
      assert_runners_given_back(Process.whereis(Aqua.RunnerSupervisor))
    end

    # ExUnit ends an `on_exit` callback that outlives its deadline with a
    # kill, which runs nothing of the callback's own.
    test "a supervisor whose holder is killed at its deadline is replaced",
         %{supervisor: supervisor} do
      test = self()
      root = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(root, :kill) end)
      ExUnit.OnExitHandler.register(root)

      :ok =
        ExUnit.OnExitHandler.add(root, make_ref(), fn ->
          Sandbox.holding_runners(fn ->
            send(test, :held)
            Process.sleep(:infinity)
          end)
        end)

      assert {:error, %ExUnit.TimeoutError{}, _stack} = ExUnit.OnExitHandler.run(root, 50)
      assert_received :held

      Prima.Test.Wait.wait_until(
        fn -> Process.whereis(Aqua.RunnerSupervisor) not in [nil, supervisor] end,
        5_000,
        "a fresh supervisor in place of the one its holder died holding"
      )

      refute Process.alive?(supervisor)
      assert_runners_given_back(Process.whereis(Aqua.RunnerSupervisor))
    end

    # The supervisor is inside a child's start, as it is while a runner
    # reads its thread, and answers nothing until the start returns.
    test "a supervisor that does not stop for the hold is replaced, and the test fails",
         %{supervisor: supervisor} do
      test = self()

      starter =
        spawn(fn ->
          DynamicSupervisor.start_child(Aqua.RunnerSupervisor, %{
            id: :stuck,
            restart: :temporary,
            start:
              {Agent, :start_link,
               [
                 fn ->
                   send(test, :starting)
                   receive do: (:never -> :ok)
                 end
               ]}
          })
        end)

      assert_receive :starting, 5_000
      starter_ref = Process.monitor(starter)

      error =
        assert_raise ExUnit.AssertionError, fn ->
          Sandbox.holding_runners(fn -> send(test, :swept) end, 100)
        end

      assert error.message =~ "did not stop for the sweep within 100 ms"
      assert error.message =~ "it was replaced"
      assert_received :swept
      refute Process.alive?(supervisor)
      # The start ends on the supervisor's death once its caller is
      # scheduled to read it, which a busy machine can put after this line.
      assert_receive {:DOWN, ^starter_ref, :process, ^starter,
                      {:killed, {GenServer, :call, [Aqua.RunnerSupervisor, _start, :infinity]}}},
                     5_000,
                     "the stuck starter #{inspect(starter)} did not end with its call to the killed supervisor"

      assert_runners_given_back(Process.whereis(Aqua.RunnerSupervisor))
    end
  end

  describe "a descendant that starts children until it is swept" do
    setup do
      collector = spawn(fn -> collect(%{}) end)

      # Registered before the sandbox, so it runs after the sweep.
      on_exit(fn ->
        send(collector, {:reports, self()})
        assert_receive {:reports, started}, 5_000
        left = for {pid, :started} <- started, Process.alive?(pid), do: pid
        Enum.each(left, &Process.exit(&1, :kill))

        assert left == [],
               "#{length(left)} of the #{map_size(started)} processes the test's descendant " <>
                 "started outlived the sweep"
      end)

      Sandbox.setup!()
      {:ok, collector: collector}
    end

    # The parent never stops starting children, so some start after the
    # sweep has read which processes there are. Each child names only its
    # parent, and its parent is dead once it is killed: the sweep must find
    # the child all the same.
    test "are ended with it, however late each started", %{collector: collector} do
      test = self()

      spawn(fn ->
        send(collector, {:report, self(), :started})
        send(test, :breeding)
        breed(collector)
      end)

      assert_receive :breeding, 5_000
    end
  end

  # The sweep knows a process for a descendant by what it names as where it
  # came from. This one names a process the sweep kills only once that
  # process has ended, so no read before the kills knew it: only the read
  # after them finds it, through the killed pid it names. It then starts
  # three more, a millisecond apart, each born while the sweep reads for
  # the one before: the sweep must read until it finds none.
  test "what names a killed process only after the kills is ended too, with all it starts, " <>
         "and the sweep fails" do
    test = self()

    # Stands for a test: its one child is all the sweep knows of.
    root =
      spawn(fn ->
        send(test, {:known, spawn(fn -> Process.sleep(:infinity) end)})
        Process.sleep(:infinity)
      end)

    assert_receive {:known, known}
    on_exit(fn -> Enum.each([root, known], &Process.exit(&1, :kill)) end)
    spawn(fn -> names_late(test, known) end)
    assert_receive {:started, _late}

    error = assert_raise ExUnit.AssertionError, fn -> Sandbox.stop_descendants(root, []) end
    assert error.message =~ ~r/found \d+ more that it had not known/
    refute error.message =~ "may be left"

    left = Enum.filter([known | started()], &Process.alive?/1)
    assert left == [], "#{length(left)} processes outlived a sweep that failed"
  end

  describe "a start a killed process had asked a supervisor for" do
    setup do
      # Started before the sandbox, so the sweep spares it: it lets the
      # supervisor go on once the process that asked has been killed.
      release =
        spawn(fn ->
          Process.flag(:priority, :high)

          receive do
            {:release, supervisor, once} ->
              ref = Process.monitor(once)
              receive do: ({:DOWN, ^ref, :process, ^once, _reason} -> :sys.resume(supervisor))
          end
        end)

      collector = spawn(fn -> collect(%{}) end)

      # Registered before the sandbox, so it runs after the sweep.
      on_exit(fn ->
        send(collector, {:reports, self()})
        assert_receive {:reports, reports}, 5_000
        assert %{started: started, left: left} = reports
        refute Process.alive?(started), "what the supervisor started outlived the sweep"
        outlived? = Process.alive?(left)
        Process.exit(left, :kill)
        refute outlived?, "what the supervisor's child left behind outlived the sweep"
      end)

      Sandbox.setup!()
      {:ok, collector: collector, release: release}
    end

    # As a fill killed while it asks for its keeper: the supervisor answers
    # the request it finds, and the child names the process that asked. The
    # sweep waits for the end of everything it killed before it reads again,
    # and a process with a large table is long in ending, so the child runs
    # by then. It waits for the connection, which the sweep holds, and once
    # it has it leaves a process that nothing but the child leads back to.
    test "is stopped in its supervisor's turn with what it leaves, and is nothing the test left unknown",
         %{collector: collector, release: release} do
      supervisor = Process.whereis(Sanctum.ProvisioningSupervisor)
      :ok = :sys.suspend(supervisor)

      asking =
        spawn(fn ->
          Task.Supervisor.start_child(supervisor, fn ->
            Process.flag(:trap_exit, true)
            send(collector, {:report, :started, self()})
            {:ok, _answer} = last_query()
            left = spawn(fn -> Process.sleep(:infinity) end)
            send(collector, {:report, :left, left})
            receive do: ({:EXIT, _supervisor, _reason} -> :ok)
          end)
        end)

      send(release, {:release, supervisor, asking})

      Prima.Test.Wait.wait_until(
        fn -> Process.info(supervisor, :message_queue_len) == {:message_queue_len, 1} end,
        5_000,
        "the start to be asked for"
      )

      test = self()

      spawn(fn ->
        table = :ets.new(:large, [])
        :ets.insert(table, for(n <- 1..500_000, do: {n}))
        send(test, :filled)
        Process.sleep(:infinity)
      end)

      assert_receive :filled, 10_000
    end
  end

  test "a kill pass gives the caller back the priority it had" do
    for priority <- [:low, :normal, :high, :max] do
      was = Process.flag(:priority, priority)
      pids = for _ <- 1..2, do: spawn(fn -> Process.sleep(:infinity) end)
      :ok = Sandbox.kill(pids)
      assert Process.info(self(), :priority) == {:priority, priority}
      Process.flag(:priority, was)
    end
  end

  # The sweeps of async tests run side by side, each blocking the other
  # schedulers for its kills. Every one must end, and the last to lift its
  # block must leave the schedulers running. Each sweeper stays alive until
  # the test has looked, since the VM lifts the block of one that ends.
  test "kills made side by side all land, and leave every scheduler running" do
    assert :erlang.system_info(:multi_scheduling) == :enabled
    test = self()

    sweepers =
      for _ <- 1..8 do
        spawn_link(fn ->
          for _ <- 1..500 do
            watched = for _ <- 1..3, do: spawn_monitor(fn -> Process.sleep(:infinity) end)
            :ok = Sandbox.kill(for {pid, _ref} <- watched, do: pid)
            for {pid, ref} <- watched, do: assert_receive({:DOWN, ^ref, :process, ^pid, :killed})
          end

          send(test, {:swept, self()})
          receive do: (:looked -> :ok)
        end)
      end

    for sweeper <- sweepers, do: assert_receive({:swept, ^sweeper}, 30_000)

    assert :erlang.system_info(:multi_scheduling) == :enabled
    assert :erlang.system_info(:normal_multi_scheduling_blockers) == []

    for sweeper <- sweepers, do: send(sweeper, :looked)
  end

  describe "a sync test's runners" do
    setup tags do
      # Unlinked, so it outlives the test process for the check below.
      {:ok, seen} = Agent.start(fn -> %{} end)

      # Registered before the sandbox, so it runs after the sweep.
      on_exit(fn ->
        %{busy: busy, fresh: fresh} = Agent.get(seen, & &1)
        Agent.stop(seen)

        pooled = Map.new(Cyfr.Test.RuntimeService.runners(), &{&1.id, &1.state})

        refute Map.has_key?(pooled, busy), "the busy runner outlived the sweep"

        for id <- fresh,
            do: assert(Map.has_key?(pooled, id), "a fresh runner was swept: #{id}")
      end)

      Sandbox.setup!(tags)
      TwoServices.watch!()

      test_path =
        Path.join(System.tmp_dir!(), "sandbox_runners_#{System.unique_integer([:positive])}")

      keys = [:test_storage]
      previous = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
      Application.put_env(:arca, :test_storage, {:local, test_path})

      ctx = Sanctum.TestContext.local(:api)

      on_exit(fn ->
        # The sweep's kill of the busy run is noted against the athanor
        # every test shares; registered before the sweep, this runs after it.
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
        )

        File.rm_rf!(test_path)

        for {key, value} <- previous do
          if value,
            do: Application.put_env(:arca, key, value),
            else: Application.delete_env(:arca, key)
        end
      end)

      Sandbox.stop_work_on_exit()

      Sanctum.TestContext.ready!(ctx.athanor_id)
      :ok = Probe.publish_probe!(ctx)
      {:ok, ctx: ctx, seen: seen}
    end

    test "a runner left busy is ended and the fresh ones stay pooled", %{ctx: ctx, seen: seen} do
      root_id = Prima.UUID7.execution_id()
      TwoServices.hold!(:tool_call, root_id, once: true)

      # The run waits in a task of the execution domain's supervisor, not in
      # a process of this test's, so the sweep stops it and then its attempt
      # in their supervisors' order. The attempt traps exits so that a stop
      # runs `terminate/2` after its reaction to its waiter; killed with the
      # test's other descendants it could be cut off mid-write, taking the
      # shared connection down under the report of the runner the sweep
      # then ends.
      {:ok, _waiter} =
        Task.Supervisor.start_child(Opus.TaskSupervisor, fn ->
          Process.delete(:"$callers")

          Opus.run_root(ctx, Probe.probe_ref(), Probe.held_input(), execution_id: root_id)
        end)

      assert_receive {:held, ^root_id, _call}, 30_000

      runners = Cyfr.Test.RuntimeService.runners()
      assert [%{id: busy}] = for(%{state: :busy} = runner <- runners, do: runner)
      fresh = for %{state: :fresh, id: id} <- runners, do: id
      Agent.update(seen, fn _ -> %{busy: busy, fresh: fresh} end)

      # Stopped, the runner cannot end at its kill: the role ends it only at
      # the release's grace, so the sweep's check holds only if the sweep
      # waits for it (`Cyfr.Test.RuntimeService.retire_busy/0`'s wait).
      Cyfr.Test.RuntimeService.signal_runner!(busy, "STOP")
    end
  end

  describe "end_views/0" do
    setup tags do
      Sandbox.setup!(tags)
      {:ok, conn: Phoenix.ConnTest.build_conn()}
    end

    test "ends each view the test mounted and awaits the work the view started beside itself",
         %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, WorkingView, session: %{"test" => self()})
      assert_receive {:work, work}, 5_000

      # The view is the test supervisor's child under LiveView's own spec,
      # and its work names the test among its callers, not its ancestors.
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()
      pid = view.pid

      assert Enum.any?(
               Supervisor.which_children(supervisor),
               &match?({_id, ^pid, :worker, [Phoenix.LiveView.Channel]}, &1)
             )

      {:dictionary, dictionary} = Process.info(work, :dictionary)
      assert self() in Keyword.fetch!(dictionary, :"$callers")
      refute supervisor in Keyword.get(dictionary, :"$ancestors", [])

      assert :ok = Sandbox.end_views()
      refute Process.alive?(pid)
      refute Process.alive?(work), "end_views/0 returned before the view's work ended"
    end

    test "fails at its deadline naming each process still running" do
      assert Sandbox.end_views_deadline_ms() < ExUnit.configuration()[:timeout]

      # Work the test started that never ends on its own.
      {:ok, work} =
        Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
          receive do: (:finish -> :ok)
        end)

      ref = Process.monitor(work)

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.end_views(200) end
      assert error.message =~ "200 ms deadline"
      assert error.message =~ inspect(work)

      send(work, :finish)
      assert_receive {:DOWN, ^ref, :process, ^work, :normal}, 5_000
    end

    test "a view stuck in its handle_info fails it at the deadline, named", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, WorkingView, session: %{"test" => self()})
      assert_receive {:work, _work}, 5_000
      send(view.pid, :stick)
      assert_receive {:stuck, pid}, 5_000

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.end_views(300) end
      assert error.message =~ "300 ms deadline"
      assert error.message =~ inspect(pid)

      # Released, it reads the stop it was sent.
      ref = Process.monitor(pid)
      send(pid, :release)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    test "every process still running at the deadline is named, not only the first" do
      works =
        for _ <- 1..2 do
          {:ok, work} =
            Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
              receive do: (:finish -> :ok)
            end)

          {work, Process.monitor(work)}
        end

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.end_views(200) end

      for {work, ref} <- works do
        assert error.message =~ inspect(work)
        send(work, :finish)
        assert_receive {:DOWN, ^ref, :process, ^work, :normal}, 5_000
      end
    end

    test "work a process hands on as it ends, between a look's list and its reading, is awaited" do
      test = self()

      {:ok, parent} =
        Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
          receive do: (:hand_on -> :ok)

          {:ok, _child} =
            Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
              send(test, {:child, self()})
              ends_once_watched(test)
            end)
        end)

      parent_ref = Process.monitor(parent)

      # The first look's list holds the parent; before the look reads it,
      # the parent hands its work on to a child the list does not hold, and
      # ends.
      list = fn ->
        listed = Process.list()

        if Process.delete(:hand_on) do
          send(parent, :hand_on)
          assert_receive {:child, child}, 5_000
          assert_receive {:DOWN, ^parent_ref, :process, ^parent, :normal}, 5_000
          refute child in listed
          Process.put(:child, child)
        end

        listed
      end

      Process.put(:hand_on, true)
      assert :ok = Sandbox.end_views(5_000, list: list)
      refute Process.alive?(Process.get(:child)), "end_views/0 returned with the child at work"
    end

    test "an idle test beside others' processes starting and ending as it looks returns at once" do
      # Work that names no test starts workers that end at once, so every
      # look lists processes that are gone when it reads them.
      test = self()
      churn = spawn(fn -> churning(test) end)
      on_exit(fn -> Process.exit(churn, :kill) end)
      assert_receive :churning, 5_000

      assert :ok = Sandbox.end_views(1_000)
      Process.exit(churn, :kill)
    end

    @tag timeout: 20_000
    test "work that keeps handing itself on past the deadline fails it there, though each is gone when waited for" do
      stop = :atomics.new(1, [])
      handing_on(stop, self())
      started = System.monotonic_time(:millisecond)

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.end_views(300) end
      assert error.message =~ "300 ms deadline"
      # One deadline for the whole call, not for each wait: it ends near it,
      # far inside the test's own timeout.
      assert System.monotonic_time(:millisecond) - started < 5_000
      :atomics.put(stop, 1, 1)
    end

    test "a view's stop and its work's end share one deadline", %{conn: conn} do
      # Each fits the deadline on its own; together they outlast it.
      {:ok, view, _html} =
        live_isolated(conn, WorkingView, session: %{"test" => self(), "work_ms" => 700})

      assert_receive {:work, work}, 5_000
      send(view.pid, {:busy, 700})
      assert_receive {:busy, _pid}, 5_000

      error = assert_raise ExUnit.AssertionError, fn -> Sandbox.end_views(1_000) end
      assert error.message =~ "1000 ms deadline"
      # The work, unless a loaded host kept the view's stop past it too.
      assert error.message =~ inspect(work) or error.message =~ inspect(view.pid)
    end
  end

  # Work that ends once the test watches it, so a look that finds it
  # awaits it, and one that does not leaves it at work.
  defp ends_once_watched(test) do
    Prima.Test.Wait.wait_until(
      fn -> test in elem(Process.info(self(), :monitored_by), 1) end,
      30_000,
      "the test watching this work"
    )
  end

  # Starts workers that end at once, without end, telling `test` once it
  # has started the first.
  defp churning(test) do
    spawn(fn -> :ok end)
    send(test, :churning)
    churning()
  end

  defp churning do
    spawn(fn -> :ok end)
    churning()
  end

  # Work that, once the test watches it, starts the next generation and
  # ends at once, until `stop` is set: each generation is found by a look
  # and is gone as soon as it is waited for. One that started the next and
  # ended between a look's list and its reading, every generation, is the
  # window `end_views/0` leaves open.
  defp handing_on(stop, test) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
        Prima.Test.Wait.wait_until(
          fn ->
            :atomics.get(stop, 1) == 1 or
              test in elem(Process.info(self(), :monitored_by), 1)
          end,
          30_000,
          "the test watching this work"
        )

        if :atomics.get(stop, 1) == 0, do: handing_on(stop, test)
      end)
  end

  # The dynamic supervisors a sweep stops the children of. The children of
  # `Sandbox.killed_supervisors/0` are swept by the kills.
  defp swept_by_stopping,
    do: repository_dynamic_supervisors() -- Sandbox.killed_supervisors()

  # The runners' supervisor after a sweep: this process, running and not
  # suspended, with no child, and able to start one.
  defp assert_runners_given_back(supervisor) do
    assert Process.whereis(Aqua.RunnerSupervisor) == supervisor

    assert {:status, ^supervisor, _module, [_dictionary, :running | _]} =
             :sys.get_status(supervisor)

    assert %{active: 0, specs: 0} = DynamicSupervisor.count_children(supervisor)

    assert {:ok, child} =
             DynamicSupervisor.start_child(supervisor, {Agent, fn -> :started end})

    assert :ok = DynamicSupervisor.terminate_child(supervisor, child)
  end

  # The pids `supervisor` has started since it was traced, oldest first.
  defp count_starts(supervisor, started) do
    receive do
      {:trace, ^supervisor, :spawn, pid, _mfa} -> count_starts(supervisor, [pid | started])
      {:trace, _pid, _event, _to} -> count_starts(supervisor, started)
      {:trace, _pid, _event, _to, _more} -> count_starts(supervisor, started)
      {:starts, from} -> send(from, {:starts, Enum.reverse(started)})
    end
  end

  # Uses the test's one connection without end, holding it all but the
  # moment between two uses, and tells `test` once it holds it.
  defp using_the_connection(test) do
    on_suite(fn ->
      Arca.Repo.checkout(fn ->
        send(test, :using)
        # sleep-ok: a query in flight for 20 ms, over and over
        Process.sleep(20)
      end)
    end)

    using_the_connection(test)
  end

  # A last query left to make under every supervisor swept by stopping.
  defp last_query_children!(collector) do
    for name <- swept_by_stopping() do
      assert {:ok, _child} =
               DynamicSupervisor.start_child(
                 Sandbox.whereis(name),
                 last_query_child(name, collector)
               )
    end
  end

  # A child that, told to stop, runs one query and reports how it went.
  defp last_query_child(name, collector) do
    %{
      id: name,
      restart: :temporary,
      start:
        {Task, :start_link,
         [
           fn ->
             Process.flag(:trap_exit, true)

             receive do
               {:EXIT, _supervisor, _reason} -> send(collector, {:report, name, last_query()})
             end
           end
         ]}
    }
  end

  # Names `origin` as where it came from once `origin` has ended, and then
  # starts a chain of three. Every one of them ends with the test.
  defp names_late(test, origin) do
    Process.flag(:priority, :high)
    up = Process.monitor(test)
    ref = Process.monitor(origin)
    send(test, {:started, self()})

    receive do
      {:DOWN, ^ref, :process, ^origin, _reason} ->
        Process.put(:"$callers", [origin])
        chain(test, up, 3)

      {:DOWN, ^up, :process, ^test, _reason} ->
        :ok
    end
  end

  # Starts the next link a millisecond from now, if any is left, and waits
  # for the test's end.
  defp chain(test, up, links) do
    if links > 0 do
      # sleep-ok: each link of the chain starts a millisecond after the one before, as the comment
      # above says
      Process.sleep(1)

      spawn(fn ->
        send(test, {:started, self()})
        chain(test, Process.monitor(test), links - 1)
      end)
    end

    receive do
      {:DOWN, ^up, :process, ^test, _reason} -> :ok
    end
  end

  # Every process that has told the test it started, a chain still growing
  # included.
  defp started(pids \\ []) do
    receive do
      {:started, pid} -> started([pid | pids])
    after
      50 -> pids
    end
  end

  # Starts a child that never ends and reports it, again and again.
  defp breed(collector) do
    send(collector, {:report, spawn(fn -> Process.sleep(:infinity) end), :started})
    for _ <- 1..500, do: :erlang.unique_integer()
    breed(collector)
  end

  # A task of the test's, as the attempt and its keeper are: it watches the
  # sibling it is told of and, once that one has ended, reports and makes
  # one write, holding the connection meanwhile when `hold?`.
  defp sibling(test, collector, name, hold?) do
    {:ok, pid} =
      Task.Supervisor.start_child(Sanctum.ProvisioningSupervisor, fn ->
        Process.flag(:priority, :high)

        if hold?,
          do: on_suite(fn -> Arca.Repo.checkout(fn -> watch(test, collector, name) end) end),
          else: watch(test, collector, name)
      end)

    pid
  end

  defp watch(test, collector, name) do
    receive do
      {:watch, other} ->
        ref = Process.monitor(other)
        send(test, {:watching, self()})

        receive do
          {:DOWN, ^ref, :process, ^other, _reason} ->
            send(collector, {:report, name, :ran_after_its_sibling})
            send(collector, {:report, {name, :write}, last_query()})
        end
    end
  end

  defp last_query do
    on_suite(fn -> Arca.Repo.query("SELECT 1", []) end)
  rescue
    error -> {:error, error}
  end

  # `fun` bound to the suite's CYFR, as the work of an actor of it is: a
  # process the test spawns outside its own reaches no file otherwise.
  defp on_suite(fun), do: Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fun)

  defp callers(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    Keyword.get(dictionary, :"$callers", [])
  end

  defp collect(reports) do
    receive do
      {:report, name, result} -> collect(Map.put(reports, name, result))
      {:reports, from} -> send(from, {:reports, reports})
    end
  end

  # The name of every dynamic supervisor in the trees of the started
  # applications whose callback module is this repository's source.
  defp repository_modules?(modules) when is_list(modules) and modules != [] do
    Enum.all?(modules, fn module ->
      source = Code.ensure_loaded?(module) && Keyword.get(module.module_info(:compile), :source)
      is_list(source) and String.starts_with?(List.to_string(source), @apps_root)
    end)
  end

  defp repository_modules?(_modules), do: false

  defp repository_dynamic_supervisors do
    for {app, _description, _vsn} <- Application.started_applications(),
        {module, _args} <- [Application.spec(app, :mod)],
        source = Keyword.get(module.module_info(:compile), :source),
        source && String.starts_with?(List.to_string(source), @apps_root),
        {:ok, top} <- [:application.get_supervisor(app)],
        pid <- dynamic_supervisors(top) do
      case {Process.info(pid, :registered_name), Registry.keys(Arca.Instance.Registry, pid)} do
        {{:registered_name, name}, _} when is_atom(name) and name != [] -> name
        # A supervisor the opening registers under it (`Arca.Instance.via/2`).
        {_unregistered, [{_id, name}]} when is_atom(name) -> {:opening, name}
        _ -> flunk("an unnamed dynamic supervisor cannot be swept: #{inspect(pid)}")
      end
    end
  end

  # The tree the repository builds is walked: its `Supervisor.start_link/2`
  # groups, and a supervisor a module of the repository starts from a
  # function of its own. A library's own supervisor
  # is not descended into, and a dynamic supervisor's children are the work
  # a sweep stops, but for the openings' supervisor, whose children are
  # owners: the walk goes through it to the suite's opening's file
  # supervisor (`Arca.Instance`, registered under the opening) and its own
  # dynamic supervisors.
  defp dynamic_supervisors(supervisor) do
    Enum.flat_map(Supervisor.which_children(supervisor), fn
      {_id, pid, :supervisor, modules} when is_pid(pid) ->
        cond do
          openings?(pid) -> opening_dynamic_supervisors()
          dynamic?(pid) -> [pid]
          modules == [Supervisor] or repository_modules?(modules) -> dynamic_supervisors(pid)
          true -> []
        end

      _worker ->
        []
    end)
  end

  defp openings?(pid),
    do: Enum.any?(Sandbox.openings_supervisors(), &(Process.whereis(&1) == pid))

  defp opening_dynamic_supervisors do
    case Arca.Instance.whereis(Arca.Test.SuiteBoot.instance(), Arca.Instance) do
      nil -> []
      instance -> dynamic_supervisors(instance)
    end
  end

  # A `Task.Supervisor` is a `DynamicSupervisor` too.
  defp dynamic?(pid), do: match?(%DynamicSupervisor{}, :sys.get_state(pid))
end
