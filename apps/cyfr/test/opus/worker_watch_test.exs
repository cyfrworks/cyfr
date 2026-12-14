# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.WorkerWatchTest do
  @moduledoc """
  The worker watch hears from each configured worker service every poll
  interval, from its start and whether or not a CYFR's opening acts, and
  lapses what a boot it stopped hearing from, or saw replaced, was
  running: three misses in a row lapse the recorded boot's running
  attempts once, publishing `execution.lapsed`, and lapse nothing more
  until a status names a boot again; a status naming a new boot lapses
  the old boot's attempts once; a status heard between misses lapses
  nothing; a status of another service, of another shape or none at all
  is a miss; and a CYFR whose opening does not act has nothing lapsed.

  Its view is the worker service's, not a CYFR's: a worker that stays
  down across a reopening of its CYFR is lapsed at the miss it would have
  been. With two CYFRs open
  holding the same local ids, one that opened after the boot was heard
  has its own attempt lapsed in its own file, as the other has, and
  neither CYFR's row of the other's lapsed id is touched. It writes no
  job claim in any CYFR's file.

  Two terminal writers for one attempt leave one terminal row and give
  its capacity back once. The bounds are validated when the watch starts,
  and dispatch addresses a start to the boot the watch heard within one
  poll interval, reading `:unknown` from a watch that exits as it reads.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Opus.{Attempt, Dispatch, Lapse, WorkerWatch}
  alias Prima.Instance.Wire
  alias Prima.Slots
  alias Cyfr.Test.{AttemptFixtures, AttemptWaiter, ScriptedWorkerListener}

  @moduletag :capture_log

  @service "wrk_watch"
  @slots Opus.Slots
  @lapsed "Execution terminated: runner stopped without cleanup"
  @poll_ms 40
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

  # Start a watch over `endpoint` with a fast poll; answers its name.
  defp watch!(endpoint, opts \\ []) do
    opts = Keyword.merge([workers: [endpoint], poll_ms: @poll_ms, misses: 3, name: @watch], opts)
    name = Keyword.fetch!(opts, :name)
    start_supervised!(Supervisor.child_spec({WorkerWatch, opts}, id: name))
    name
  end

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
        parent_attempt: parent.attempt,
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

  # The watch's view of the worker service `id`.
  defp seen(watch, id \\ @service), do: get_in(:sys.get_state(watch), [:seen, id])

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

  # B, opened beside the suite's CYFR for the calling test alone
  # (`Cyfr.Test.Instances`), its file holding the same local ids.
  defp open_b! do
    b = Cyfr.Test.Instances.open_b!()
    _owner = Arca.Test.Sandbox.owner!(b, %{})
    b
  end

  # A running root in `instance`'s file under `ids`' execution and attempt
  # ids, dispatched to `@service` on "boot_1", with no attempt process.
  defp running!(ctx, instance, %{execution_id: execution_id, attempt: attempt}) do
    ctx = %{ctx | instance: instance}
    input = %{"function" => "api#run", "args" => %{}}

    record =
      Opus.Record.new(ctx, "r:local.watch-two:0.1.0", input,
        execution_id: execution_id,
        function: "api#run"
      )

    Opus.Record.write_started(ctx, %{record | attempt: attempt},
      service_id: @service,
      boot_id: "boot_1"
    )
  end

  # A process registered as `instance`'s attempt `attempt` is, until the
  # test ends, that tells the test when it is stopped.
  defp stopper!(instance, attempt) do
    test = self()
    execution = "exe_watch_two_#{System.unique_integer([:positive])}"

    stopper =
      spawn(fn ->
        {:ok, _owner} =
          Registry.register(
            Opus.Attempt.Registry,
            Opus.Attempt.registry_key(instance, execution),
            {instance, attempt}
          )

        send(test, {:registered, self()})

        receive do
          {:"$gen_call", from, {:stop_unclosed, ^attempt, _holder}} ->
            send(test, {:stopped, self()})
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive {:registered, ^stopper}, 5_000
    on_exit(fn -> Process.exit(stopper, :kill) end)
    stopper
  end

  defp row_in(instance, execution_id),
    do:
      Arca.Instance.bind(instance, fn -> Arca.Repo.get!(Arca.Schemas.Execution, execution_id) end)

  defp attempt_in(instance, attempt),
    do:
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.get!(Arca.Schemas.ExecutionAttempt, attempt)
      end)

  # Every `job_claims` row of `instance`'s file, of any kind.
  defp job_claims(instance),
    do:
      Arca.Instance.bind(instance, fn ->
        Arca.Schemas.JobClaim |> Arca.Repo.all() |> Enum.sort_by(& &1.id)
      end)

  # A's attempt `x` runs (open on this BEAM), and A's file holds a row of
  # a second id `y`. The watch hears the boot while A alone is open, the
  # status naming A's `x`; the request after is held. Then B opens, its
  # file holding the same `x` and `y`, B's `y` open on this BEAM and its
  # `x` a row alone, and the worker answers `next` from the held request
  # on.
  defp two_cyfrs!(ctx, next) do
    a = instance()
    x = attached!(ctx, "boot_1")
    y = %{execution_id: Prima.UUID7.execution_id(), attempt: Arca.ExecutionAttempts.generate_id()}
    {:ok, _} = running!(ctx, a, y)
    heard = status("boot_1", [x.attempt])
    endpoint = serve!([heard, heard, {:hold, next}, next])
    _watch = watch!(endpoint)

    # A poll is asked only once the one before it landed: the two heard
    # statuses have, and the boot is recorded before B opens.
    assert_receive {:status_held, handler}, @heard_ms

    b = open_b!()
    {:ok, _} = running!(ctx, b, x)
    {:ok, _} = running!(ctx, b, y)
    stopper = stopper!(b, y.attempt)
    send(handler, :answer)
    %{a: a, b: b, x: x, y: y, stopper: stopper}
  end

  # A's `x` lapses in A's file, by the id the status named for A; B's `y`
  # lapses in B's file, open for B on this BEAM; and B's `x` and A's `y`,
  # the same ids in the other file, run on.
  defp lapsed_apart!(%{a: a, b: b, x: x, y: y, stopper: stopper}) do
    assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(x.pid, x.close)
    assert %{status: "failed", error_message: @lapsed} = row_in(a, x.execution_id)
    assert %{state: "lapsed", boot_id: "boot_1"} = attempt_in(a, x.attempt)

    assert_receive {:stopped, ^stopper}, @heard_ms
    assert %{status: "failed", error_message: @lapsed} = row_in(b, y.execution_id)
    assert %{state: "lapsed", boot_id: "boot_1"} = attempt_in(b, y.attempt)

    assert %{status: "running"} = row_in(b, x.execution_id)
    assert %{state: "running"} = attempt_in(b, x.attempt)
    assert %{status: "running"} = row_in(a, y.execution_id)
    assert %{state: "running"} = attempt_in(a, y.attempt)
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

    test "a worker service that cannot be reached is a miss, and one never heard from has no boot to lapse" do
      id = "wrk_unreached_#{System.unique_integer([:positive])}"
      endpoint = %{id: id, url: "http://127.0.0.1:19", reagents: nil}
      watch = watch!(endpoint, misses: 2)

      # The misses pass the threshold twice over, and nothing is lapsed:
      # no status ever named a boot.
      wait_until(
        fn -> match?(%{misses: misses} when misses >= 4, seen(watch, id)) end,
        @heard_ms
      )

      assert %{boot: nil, attempts: [], lapsed: false} = seen(watch, id)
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

  describe "no CYFR acting" do
    test "the watch polls its workers from its start, and lapses nothing in a CYFR none acts for",
         %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      endpoint = serve!([status("boot_1", [fixture.attempt]), @not_a_status])
      :ok = Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)
      assert Enum.all?(Cyfr.Instances.open_instances(), &(Arca.ControlPlane.owner(&1) == :none))
      watch = watch!(endpoint)

      assert_receive {:status_asked, _answer}, @heard_ms

      # The status is heard and the misses after it pass the threshold:
      # the boot lapses, and a CYFR none acts for has nothing lapsed, its
      # rows being its holder's to settle.
      wait_until(
        fn -> match?(%{boot: "boot_1", lapsed: true}, seen(watch)) end,
        @heard_ms,
        "the boot lapsed"
      )

      assert %{status: "running"} = row(fixture)
      assert Process.alive?(fixture.pid)
    end
  end

  describe "a reopening" do
    # The CYFR's opening stops acting and acts again, as a reopening holds
    # the lease before its checks pass and then declares itself open. The
    # watch's view is none of it: the misses before, during and after it
    # are one run, and the worker is lapsed at the miss it would have been.
    test "a worker that stays down across it is lapsed when it would have been", %{ctx: ctx} do
      fixture = attached!(ctx, "boot_1")
      elsewhere = status("boot_1", [fixture.attempt], %{service: "wrk_elsewhere"})
      miss = {:hold, elsewhere}
      script = [status("boot_1", [fixture.attempt]), miss, miss, miss, miss, elsewhere]
      watch = watch!(serve!(script))

      # Each miss is a status the client takes, so one poll asks once, and
      # it is answered here; the next poll is asked once it has landed.
      assert_receive {:status_held, first}, @heard_ms
      assert %{boot: "boot_1", misses: 0} = seen(watch)
      send(first, :answer)

      assert_receive {:status_held, second}, @heard_ms
      Cyfr.Test.Lease.held_undeclared!()
      assert Arca.ControlPlane.owner(instance()) == :none
      send(second, :answer)

      assert_receive {:status_held, third}, @heard_ms
      assert :ok = Arca.ControlPlane.declare_open(instance())
      assert %{misses: 2, lapsed: false} = seen(watch)
      assert %{state: "running"} = attempt_row(fixture)
      send(third, :answer)

      assert_receive {:status_held, fourth}, @heard_ms
      assert %{boot: "boot_1", misses: 3, lapsed: true} = seen(watch)
      assert %{state: "lapsed", outcome: "uncertain", boot_id: "boot_1"} = attempt_row(fixture)
      send(fourth, :answer)
      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(fixture.pid, fixture.close)
    end
  end

  describe "two CYFRs open" do
    # A's attempt `x` runs on the boot the watch heard while A alone was
    # open; then B opens holding the same ids, its `y` open on this BEAM.
    test "a worker that misses past the threshold lapses each CYFR's own attempt in its own file",
         %{ctx: ctx} do
      ctx |> two_cyfrs!(@not_a_status) |> lapsed_apart!()
    end

    test "a status naming a new boot lapses each CYFR's own attempt in its own file",
         %{ctx: ctx} do
      ctx |> two_cyfrs!(status("boot_2")) |> lapsed_apart!()
    end

    test "the watch writes no job claim in either CYFR's file while it hears, misses and lapses",
         %{ctx: ctx} do
      a = instance()
      b = open_b!()
      x = attached!(ctx, "boot_1")
      {:ok, _} = running!(ctx, b, x)
      before = {job_claims(a), job_claims(b)}

      # The status names `x` of each CYFR, as the worker names them.
      heard =
        status("boot_1", [], %{
          attempts: [Wire.encode(a, x.attempt), Wire.encode(b, x.attempt)]
        })

      endpoint = serve!([heard, @not_a_status])
      _watch = watch!(endpoint)

      assert {:error, {:uncertain, @lapsed}} = AttemptWaiter.await(x.pid, x.close)

      wait_until(
        fn -> match?(%{status: "failed"}, row_in(b, x.execution_id)) end,
        @heard_ms,
        "B's attempt lapsed"
      )

      assert {job_claims(a), job_claims(b)} == before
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
      assert %{poll_ms: 5_000, misses: 2} = :sys.get_state(pid)
      GenServer.stop(pid)

      Cyfr.Test.Settings.machine(:locus_runtime_watch_poll_ms, 2_000)
      {:ok, pid} = WorkerWatch.start_link(workers: [], name: :configured_watch)
      assert %{poll_ms: 2_000, misses: 2} = :sys.get_state(pid)

      # Read once: a value written after the start is not the watch's.
      Cyfr.Test.Settings.machine(:locus_runtime_watch_poll_ms, 3_000)
      send(pid, :poll)
      assert %{poll_ms: 2_000} = :sys.get_state(pid)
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
