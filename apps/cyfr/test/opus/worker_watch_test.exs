# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.WorkerWatchTest do
  @moduledoc """
  The worker watch hears from each configured worker service every poll
  interval and lapses what a boot the CYFR stopped hearing from, or saw
  replaced, was running: three misses in a row lapse the recorded boot's
  running attempts once, publishing `execution.lapsed`, and lapse nothing
  more until a status names a boot again; a status naming a new boot
  lapses the old boot's attempts once; a status heard between misses
  lapses nothing; a status of another service, of another shape or none
  at all is a miss; and a BEAM that holds no slot polls
  nothing.

  Writing is claimed and reading is free. A miss records its count under
  the claim's fence and renews nothing, so a BEAM that stops hearing a
  service loses the watch within one lease and what it wrote is inherited
  at the next fence. A service no BEAM has ever heard opens no claim at
  all.

  Two terminal writers for one attempt leave one terminal row and give
  its capacity back once. The bounds are validated when the watch starts,
  and dispatch addresses a start to the boot the watch heard within one
  poll interval, reading `:unknown` from a watch that exits as it reads.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Opus.{Attempt, Dispatch, Lapse, WorkerWatch}
  alias Prima.Slots
  alias Cyfr.Test.{AttemptFixtures, AttemptWaiter, ScriptedWorkerListener}

  @moduletag :capture_log

  @service "wrk_watch"
  @slots Opus.Slots
  @lapsed "Execution terminated: runner stopped without cleanup"
  @poll_ms 40
  @lease_ms 10_000
  # How long a poll, its answer and the write that records it may take on
  # a loaded host. Every wait below ends on what the watch recorded; this
  # only bounds one that never ends.
  @heard_ms 10_000
  @watch :worker_watch_under_test
  @not_a_status %{"no" => "status"}

  # A worker service whose status answers from a script the test sets: a
  # list consumed in order whose last item answers every later request.
  # Each request is reported to the test with what it answered. An item
  # `{:hold, answer}` holds its request until the test sends the handler
  # `:answer`, telling the test `{:status_held, handler}` first.
  defmodule Worker do
    @moduledoc false
    @behaviour Prima.WorkerAPI

    def script!(test, items) when is_pid(test) and is_list(items) and items != [],
      do: Agent.update(__MODULE__, fn _state -> %{test: test, script: items} end)

    @impl true
    def start(_token, _input, _sealed_keys), do: {:error, :malformed}

    @impl true
    def kill(_execution_id), do: {:error, :not_found}

    @impl true
    def status do
      {test, item} =
        Agent.get_and_update(__MODULE__, fn
          %{script: [answer]} = state -> {{state.test, answer}, state}
          %{script: [answer | rest]} = state -> {{state.test, answer}, %{state | script: rest}}
        end)

      answer =
        case item do
          {:hold, answer} ->
            send(test, {:status_held, self()})

            receive do
              :answer -> answer
            after
              30_000 -> answer
            end

          answer ->
            answer
        end

      send(test, {:status_asked, answer})
      {:ok, answer}
    end
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  # Serve `Worker` with `script` on a loopback port; answers its endpoint.
  defp serve!(script), do: serve!(Worker, script)

  defp serve!(worker, script) do
    test = self()

    start_supervised!(%{
      id: worker,
      start: {Agent, :start_link, [fn -> %{test: test, script: script} end, [name: worker]]}
    })

    listener = start_supervised!({ScriptedWorkerListener, worker: worker, service: @service})
    ScriptedWorkerListener.endpoint(listener, @service)
  end

  # Start a watch over `endpoint` with a fast poll; answers its name. The
  # lease is fixed long unless a case fixes its own: the one the watch
  # derives, two polls, is shorter than a claim and its renewal take on a
  # loaded host, and a watch that loses its claim between them records
  # nothing. A case about a lease running out fixes a short one.
  defp watch!(endpoint, opts \\ []) do
    poll_ms = Keyword.get(opts, :poll_ms, @poll_ms)

    opts =
      Keyword.merge(
        [
          workers: [endpoint],
          poll_ms: poll_ms,
          lease_ms: max(@lease_ms, 2 * poll_ms),
          misses: 3,
          name: @watch
        ],
        opts
      )

    name = Keyword.fetch!(opts, :name)
    start_supervised!(Supervisor.child_spec({WorkerWatch, opts}, id: name))
    name
  end

  # The `job_claims` row the watch of `@service` is held by, or nil.
  defp claim_row do
    case Arca.JobClaims.read(instance(), "worker_watch", @service) do
      {:ok, row} -> row
      {:error, :not_found} -> nil
    end
  end

  defp claim_detail(%{detail: detail}), do: Jason.decode!(detail)

  # A status as the worker service sends it, its attempts (the suite's
  # CYFR's local ids) named as the worker was sent them.
  defp status(boot, attempts \\ [], overrides \\ %{}) do
    Map.merge(
      %{
        service: @service,
        boot: boot,
        runners: %{fresh: 0, idle: 0, busy: length(attempts), tainted: 0},
        attempts: Enum.map(attempts, &Prima.Instance.Wire.encode(instance(), &1)),
        memory_bytes: nil,
        refusal: nil
      },
      overrides
    )
  end

  defp attached!(ctx, boot, opts \\ []),
    do: AttemptFixtures.attached!([ctx: ctx, service_id: @service, boot_id: boot] ++ opts)

  # A running child of `parent`'s run, admitted under the parent's stamp.
  defp child!(parent) do
    {:ok, %{execution: child}} =
      Arca.Execution.admit(
        instance(),
        %{
          id: Prima.UUID7.execution_id(),
          reference: "r:local.watch-child:0.1.0",
          user_id: parent.ctx.user_id,
          athanor_id: parent.athanor_id,
          function: "api#run",
          parent_execution_id: parent.execution_id,
          root_execution_id: parent.execution_id
        },
        grant: parent.grant,
        verify: &Sanctum.ExecutionStanding.verify(instance(), &1)
      )

    child
  end

  defp restart_event_buffers do
    case Supervisor.restart_child(Opus.Tree, Opus.Events.Supervisor) do
      {:ok, _pid} -> :ok
      {:error, :running} -> :ok
    end
  end

  defp restart_sequence do
    case Supervisor.restart_child(Opus.Tree, Opus.Events.Sequence) do
      {:ok, _pid} -> :ok
      {:error, :running} -> :ok
    end
  end

  defp row(fixture), do: Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

  defp attempt_row(fixture),
    do:
      Arca.ExecutionAttempts.get(
        Prima.Actor.in_athanor(instance(), fixture.athanor_id),
        fixture.attempt
      )

  # What the watch knows of `id` in the suite's CYFR, or nil before an
  # answer has landed there.
  defp seen(watch, id \\ @service),
    do: get_in(:sys.get_state(watch), [:cyfrs, instance().id, :seen, id])

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # The runner's complete of `fixture`'s attempt with `outcome` and the
  # lapse of its boot, in `order`: each once the other has answered, or
  # raced. Answers what the complete was answered and what the lapse
  # lapsed.
  defp terminal_writers(:lapse_first, fixture, outcome) do
    assert {:ok, lapsed} = Lapse.boot(instance(), @service, "boot_1", [fixture.attempt])
    {complete(fixture, outcome), lapsed}
  end

  defp terminal_writers(:complete_first, fixture, outcome) do
    answered = complete(fixture, outcome)
    assert {:ok, lapsed} = Lapse.boot(instance(), @service, "boot_1", [fixture.attempt])
    {answered, lapsed}
  end

  defp terminal_writers(:race, fixture, outcome) do
    complete = Task.async(fn -> complete(fixture, outcome) end)
    lapse = Task.async(fn -> Lapse.boot(instance(), @service, "boot_1", [fixture.attempt]) end)
    answered = Task.await(complete, 10_000)
    assert {:ok, lapsed} = Task.await(lapse, 10_000)
    {answered, lapsed}
  end

  defp complete(fixture, outcome),
    do: AttemptFixtures.call(fixture, "complete", %{"outcome" => outcome})

  # One round of the two terminal writers of a new attempt that holds a
  # slot: the runner's complete with `round` as its output and the lapse
  # of its boot, in `order` (`terminal_writers/3`).
  defp terminal_round!(ctx, order, round) do
    fixture = attached!(ctx, "boot_1")
    before = Slots.status(@slots).active
    :ok = Attempt.take_slot(fixture.pid, :root, 1_000)
    assert Slots.status(@slots).active == before + 1

    outcome = AttemptFixtures.outcome(fixture, "completed", %{"output" => %{"round" => round}})
    {answered, lapsed} = terminal_writers(order, fixture, outcome)
    completed = %{"v" => 4, "ok" => %{"round" => round}}
    ended = %{"v" => 4, "error" => "ended"}
    closed = %{"v" => 4, "error" => "failed", "message" => "Execution failed"}

    # Exactly one writer's row stands. A complete that found the row
    # lapsed already is answered ended by an attempt that stops; one held
    # when it was checked, whose write the lapse beat, is answered the
    # lapsed row (`Opus.Close.complete/3` answers a row closed before its
    # result), a failure, never its output.
    case lapsed do
      [] ->
        assert order in [:complete_first, :race]
        assert answered == completed
        assert %{status: "completed"} = row(fixture)
        assert %{state: "completed", outcome: "ok"} = attempt_row(fixture)

      [%{attempt: attempt}] ->
        assert order in [:lapse_first, :race]
        assert attempt == fixture.attempt
        assert answered == ended or (order == :race and answered == closed)
        assert %{status: "failed", error_message: @lapsed} = row(fixture)
        assert %{state: "lapsed", outcome: "uncertain"} = attempt_row(fixture)
    end

    # The attempt stops either way and its slot goes back once; a
    # repeated lapse finds nothing, and takes nothing back.
    wait_until(fn -> not Process.alive?(fixture.pid) end, @heard_ms)
    wait_until(fn -> Slots.status(@slots).active == before end, @heard_ms, "the slot given back")
    assert {:ok, []} = Lapse.boot(instance(), @service, "boot_1", [fixture.attempt])

    assert :ok =
             Attempt.stop_unclosed(instance(), fixture.attempt, %{
               service_id: @service,
               boot_id: "boot_1",
               runner: nil
             })

    assert Slots.status(@slots).active == before
  end

  # Wait for `count` more misses than the watch has now.
  defp misses!(watch, count) do
    misses = seen(watch).misses
    wait_until(fn -> seen(watch).misses >= misses + count end, @heard_ms, "#{count} more misses")
  end

  describe "misses" do
    test "three in a row lapse the last heard boot's running attempts once, publishing execution.lapsed",
         %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      :ok = Opus.Events.subscribe(fixture.execution_id, ctx)
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint)

      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)
      assert %{boot: "boot_1", attempts: [_], misses: 0, lapsed: false} = seen(watch)

      Worker.script!(self(), [@not_a_status])

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
      assert %{status: "failed", error_message: @lapsed} = row(fixture)
      assert %{state: "lapsed", outcome: "uncertain", boot_id: "boot_1"} = attempt_row(fixture)
      execution_id = fixture.execution_id

      assert_receive %Cyfr.Bus.ExecutionEvent{
        type: "execution.lapsed",
        execution_id: ^execution_id
      }

      assert %{boot: "boot_1", misses: misses, lapsed: true} = seen(watch)
      assert misses >= 3

      # Further misses lapse nothing more: an attempt of the boot opened
      # since stays running until a status names the boot again.
      later = attached!(ctx, "boot_1")
      misses!(watch, 3)
      assert %{status: "running"} = row(later)
      assert Process.alive?(later.pid)
      refute_received %Cyfr.Bus.ExecutionEvent{type: "execution.lapsed"}

      Worker.script!(self(), [status("boot_1", [later.attempt]), @not_a_status])
      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(later.pid, later.close)
      assert %{status: "failed", error_message: @lapsed} = row(later)
    end

    test "two and then a status lapse nothing", %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      heard = status("boot_1", [fixture.attempt])
      endpoint = serve!([heard, @not_a_status, @not_a_status, heard])
      watch = watch!(endpoint)

      assert_receive {:status_asked, ^heard}, @heard_ms
      assert_receive {:status_asked, @not_a_status}, @heard_ms
      assert_receive {:status_asked, @not_a_status}, @heard_ms
      assert_receive {:status_asked, ^heard}, @heard_ms

      wait_until(
        fn -> match?(%{boot: "boot_1", misses: 0, lapsed: false}, seen(watch)) end,
        @heard_ms
      )

      # Polls go on, every one heard.
      for _poll <- 1..3, do: assert_receive({:status_asked, ^heard}, @heard_ms)
      assert %{status: "running"} = row(fixture)
      assert Process.alive?(fixture.pid)
    end

    test "a status of another service, or of another shape, is a miss", %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint)
      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)

      elsewhere = status("boot_1", [fixture.attempt], %{service: "wrk_elsewhere"})
      malformed = status("boot_1", [fixture.attempt], %{runners: %{fresh: -1}})
      Worker.script!(self(), [elsewhere, malformed, elsewhere])

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
      assert %{status: "failed", error_message: @lapsed} = row(fixture)
      assert %{lapsed: true} = seen(watch)
    end

    test "a worker service that cannot be reached is a miss, and one never heard from takes no watch" do
      id = "wrk_unreached_#{System.unique_integer([:positive])}"
      endpoint = %{id: id, url: "http://127.0.0.1:19", reagents: nil}
      watch = watch!(endpoint, misses: 2)

      # This BEAM's own unheard answers rise; the store's count does not,
      # because a miss never takes a watch. There is no boot to lapse and
      # no BEAM that ever heard one, so no row is opened at all — the
      # key is this test's own, so what is measured is this test's run.
      wait_until(
        fn -> match?(%{unheard: unheard} when unheard >= 4, seen(watch, id)) end,
        @heard_ms
      )

      assert %{boot: nil, attempts: [], misses: 0, lapsed: false, claimed: false} =
               seen(watch, id)

      assert Arca.JobClaims.read(instance(), "worker_watch", id) == {:error, :not_found}
    end

    # The lapse's event retires the stream's delta counters after the row
    # committed; with their table absent there are none to retire, and the
    # children and the attempt are still settled.
    test "a lapse while the counter table is absent still fails the run's children and stops its attempt",
         %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      child = child!(fixture)
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint)
      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)

      on_exit(&restart_sequence/0)
      :ok = Supervisor.terminate_child(Opus.Tree, Opus.Events.Sequence)
      Worker.script!(self(), [@not_a_status])

      message = "Parent execution ended"

      wait_until(
        fn ->
          match?(
            %{status: "failed", error_message: ^message},
            Arca.Repo.get!(Arca.Schemas.Execution, child.id)
          )
        end,
        @heard_ms,
        "the child failed"
      )

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
      assert %{status: "failed", error_message: @lapsed} = row(fixture)
      restart_sequence()
    end

    # The row is failed before the lapse publishes it: a publication that
    # exits leaves the lapse done, every child failed (one child's event
    # that cannot be made never leaves a sibling running) and its attempt
    # stopped, never reported as not lapsed.
    @tag :capture_log
    test "a lapse whose publications exit after its rows are failed still stands done",
         %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      children = [child!(fixture), child!(fixture)]
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint)
      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)

      on_exit(&restart_event_buffers/0)
      :ok = Supervisor.terminate_child(Opus.Tree, Opus.Events.Supervisor)
      Worker.script!(self(), [@not_a_status])

      message = "Parent execution ended"

      wait_until(
        fn ->
          Enum.all?(children, fn child ->
            match?(
              %{status: "failed", error_message: ^message},
              Arca.Repo.get!(Arca.Schemas.Execution, child.id)
            )
          end)
        end,
        @heard_ms,
        "every child failed"
      )

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
      assert %{status: "failed", error_message: @lapsed} = row(fixture)
      restart_event_buffers()
    end
  end

  describe "the claimed watch" do
    test "a miss records its count without renewing, and a takeover reads the same count", %{
      ctx: ctx
    } do
      fixture = attached!(ctx, "boot_1")
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint, owner: "member_a")

      wait_until(
        fn -> match?(%{boot: "boot_1", misses: 0, claimed: true}, seen(watch)) end,
        @heard_ms
      )

      # From here this BEAM hears nothing from the service. The first
      # unheard request is held: the watch polls one request at a time, so
      # every status it heard is written, renewal and all, and nothing of
      # the miss is, while the request waits.
      Worker.script!(self(), [{:hold, @not_a_status}, @not_a_status])
      assert_receive {:status_held, handler}, 10_000
      held = claim_row()
      assert held.owner == "member_a"
      assert claim_detail(held)["boot"] == "boot_1"
      assert claim_detail(held)["misses"] == 0

      send(handler, :answer)
      wait_until(fn -> seen(watch).misses >= 1 end, @heard_ms, "a miss to be counted")

      missed = claim_row()
      assert missed.owner == "member_a"
      assert missed.fence > held.fence, "the miss is written under a fence of its own"
      assert claim_detail(missed)["misses"] >= 1
      assert claim_detail(missed)["boot"] == "boot_1"

      # The whole mechanism: the write landed and the lease did not move,
      # so the watch runs out under a BEAM that cannot hear the service.
      assert DateTime.compare(missed.lease_until, held.lease_until) == :eq

      # A clean stop gives the row up with its evidence intact, and the
      # next BEAM takes it over at the next fence reading the same
      # count — the inheritance a partitioned successor depends on.
      :ok = stop_supervised(watch)
      released = claim_row()
      assert released.owner == "member_a"
      refute Arca.JobClaims.live?(instance(), released)

      assert {:ok, taken} =
               Arca.JobClaims.claim(instance(), "worker_watch", @service, "member_b", 10_000)

      assert taken.owner == "member_b"
      assert taken.fence > released.fence
      assert claim_detail(taken) == claim_detail(released)
    end
  end

  describe "a reopening" do
    # The watch lives across openings and names its claims for the one
    # that acts at each landing; a reopening is that name changing under
    # it. The row the ended opening left is a predecessor's: its count and
    # its grace stand.
    test "a worker that stays down across it is lapsed when it would have been", %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      endpoint = serve!([status("boot_1", [fixture.attempt])])
      watch = watch!(endpoint, owner: "opening_a", lease_ms: 300)

      wait_until(
        fn -> match?(%{boot: "boot_1", misses: 0, claimed: true}, seen(watch)) end,
        @heard_ms
      )

      :sys.replace_state(watch, &%{&1 | fixed_owner: "opening_b"})
      Worker.script!(self(), [@not_a_status])

      # Past the ended opening's lease and its grace, the next opening
      # takes the row over and goes on counting from what it inherits.
      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
      assert %{state: "lapsed", outcome: "uncertain", boot_id: "boot_1"} = attempt_row(fixture)

      row = claim_row()
      assert row.owner == "opening_b"
      assert %{"boot" => "boot_1", "lapsed" => true, "misses" => misses} = claim_detail(row)
      assert misses >= 3
      assert %{boot: "boot_1", lapsed: true, claimed: true} = seen(watch)
    end
  end

  describe "a boot change" do
    test "lapses the old boot's attempts once, and the same status again lapses nothing more",
         %{ctx: ctx} do
      old = attached!(ctx, "boot_1")
      :ok = Opus.Events.subscribe(old.execution_id, ctx)
      endpoint = serve!([status("boot_1", [old.attempt])])
      watch = watch!(endpoint)
      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)

      Worker.script!(self(), [status("boot_2")])

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(old.pid, old.close)
      assert %{status: "failed", error_message: @lapsed} = row(old)
      assert %{state: "lapsed", outcome: "uncertain", boot_id: "boot_1"} = attempt_row(old)
      old_id = old.execution_id
      assert_receive %Cyfr.Bus.ExecutionEvent{type: "execution.lapsed", execution_id: ^old_id}
      wait_until(fn -> match?(%{boot: "boot_2", misses: 0}, seen(watch)) end, @heard_ms)
      assert %{boot: "boot_2", attempts: [], misses: 0, lapsed: false} = seen(watch)

      # The new boot's attempts are its own, through as many identical
      # statuses as come.
      new = attached!(ctx, "boot_2")
      heard = status("boot_2")
      for _poll <- 1..4, do: assert_receive({:status_asked, ^heard}, @heard_ms)
      assert %{status: "running"} = row(new)
      assert Process.alive?(new.pid)
      assert %{boot: "boot_2", misses: 0, lapsed: false} = seen(watch)
      refute_received %Cyfr.Bus.ExecutionEvent{type: "execution.lapsed"}
    end
  end

  describe "ownership" do
    test "a boot that does not own the control plane polls nothing and lapses nothing", %{
      ctx: ctx
    } do
      fixture = attached!(ctx, "boot_1")
      endpoint = serve!([@not_a_status])
      :ok = Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)
      watch = watch!(endpoint)

      refute_receive {:status_asked, _answer}, 6 * @poll_ms
      refute Map.has_key?(:sys.get_state(watch).cyfrs, instance().id)
      assert %{status: "running"} = row(fixture)

      # Ownership regained, the next tick polls.
      Arca.ControlPlane.record(instance(), :unclaimed)
      assert_receive {:status_asked, _answer}, @heard_ms
    end
  end

  describe "two terminal writers for one attempt" do
    # Each order once on its own, so the answer of a complete the lapse
    # beat is checked on every run, not only when a race falls that way.
    test "in either order leave the first one's row, and a complete after the lapse is ended",
         %{ctx: ctx} do
      terminal_round!(ctx, :lapse_first, 1)
      terminal_round!(ctx, :complete_first, 2)
    end

    test "leave one terminal row, and give its capacity back once", %{ctx: ctx} do
      for round <- 1..3, do: terminal_round!(ctx, :race, round)
    end
  end

  describe "settings" do
    test "the bounds and the worker list are validated when the watch starts" do
      assert {:error, message} = WorkerWatch.start_link(workers: [], poll_ms: 0, name: :bad_watch)
      assert message =~ "poll_ms"

      assert {:error, message} = WorkerWatch.start_link(workers: [], misses: -1, name: :bad_watch)
      assert message =~ "misses"

      assert {:error, message} =
               WorkerWatch.start_link(workers: [%{id: "wrk_x"}], name: :bad_watch)

      assert message =~ "endpoint"

      twice = [
        %{id: "wrk_x", url: "http://127.0.0.1:19"},
        %{id: "wrk_x", url: "http://127.0.0.1:20"}
      ]

      assert {:error, message} = WorkerWatch.start_link(workers: twice, name: :bad_watch)
      assert message =~ "wrk_x"

      assert {:error, message} = WorkerWatch.start_link(workers: [], name: "watch")
      assert message =~ "name"

      # A bound the caller fixes must be a positive integer.
      assert {:error, message} =
               WorkerWatch.start_link(workers: [], poll_ms: "5000", name: :bad_watch)

      assert message =~ "poll_ms"

      # Unfixed, each bound is the operator's, read once as the watch
      # starts from where the boot writes the machine's environment
      # (`CYFR_LOCUS_RUNTIME_WATCH_POLL_MS`, `CYFR_LOCUS_RUNTIME_WATCH_MISSES`),
      # the default where it sets none; a row stored under an old setting's
      # name is no bound.
      {:ok, %{revision: revision}} = Arca.PlatformSettings.all(instance())

      {1, _} =
        Arca.Repo.insert_all(Arca.PlatformSettings.Row, [
          %{
            key: "locus_runtime_watch_poll_ms",
            value: "1000",
            revision: revision,
            set_at: DateTime.utc_now()
          }
        ])

      Cyfr.Test.Settings.machine(:locus_runtime_watch_misses, 2)
      {:ok, pid} = WorkerWatch.start_link(workers: [], name: :configured_watch)
      assert %{poll_ms: 5_000, misses: 2, lease_ms: 10_000} = :sys.get_state(pid)
      GenServer.stop(pid)

      Cyfr.Test.Settings.machine(:locus_runtime_watch_poll_ms, 2_000)
      {:ok, pid} = WorkerWatch.start_link(workers: [], name: :configured_watch)
      assert %{poll_ms: 2_000, misses: 2, lease_ms: 4_000} = :sys.get_state(pid)

      # Read once: a value written after the start is not the watch's.
      Cyfr.Test.Settings.machine(:locus_runtime_watch_poll_ms, 3_000)
      send(pid, :poll)
      assert %{poll_ms: 2_000, lease_ms: 4_000} = :sys.get_state(pid)
      GenServer.stop(pid)
    end

    test "the application's watch is a child beside the sweeper, gated off in this environment" do
      children = Supervisor.which_children(Opus.Supervisor)

      assert {WorkerWatch, :undefined, :worker, [WorkerWatch]} =
               List.keyfind(children, WorkerWatch, 0)

      assert :ignore = WorkerWatch.start_link([])
    end
  end

  describe "dispatch" do
    setup do
      configured = Application.get_env(:cyfr, :locus_runtime_workers)
      on_exit(fn -> Application.put_env(:cyfr, :locus_runtime_workers, configured) end)
      :ok
    end

    test "asks the worker service for its status at every selection, whatever the watch heard" do
      endpoint = serve!([status("boot_1")])
      Application.put_env(:cyfr, :locus_runtime_workers, [endpoint])
      watch = watch!(endpoint, poll_ms: 60_000)
      assert_receive {:status_asked, _answer}, @heard_ms
      wait_until(fn -> match?(%{boot: "boot_1", misses: 0}, seen(watch)) end, @heard_ms)

      assert {:ok, %{service: @service, boot: "boot_1", endpoint: ^endpoint}} = Dispatch.worker()
      assert_receive {:status_asked, _answer}, @heard_ms
      assert {:ok, %{boot: "boot_1"}} = Dispatch.worker("r:local.any")
      assert_receive {:status_asked, _answer}, @heard_ms
    end
  end
end
