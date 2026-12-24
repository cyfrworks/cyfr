# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.CrashTest do
  @moduledoc """
  The hosting server stopped dead at each step of a create, an opening, a
  close and a removal, and its next start: the operation, every opening
  under the data root and the index killed at once, as the BEAM's death
  ends them, and the tree's own restart of the index running recovery
  (`Enterprise.Hosting.Supervisor`, `rest_for_one`).

  Each case holds that recovery at its first row and shows that no CYFR
  is served before it, then compares the whole state after it with what
  the step must leave: every row but its last write time, every file
  under the data root but SQLite's side files (an offline close can
  leave them for a moment), and, for a removal, every ledger. B stands
  beside A in each, closed: its row, its files' digests and its ledger
  come through unchanged, and it serves on request.

  The cases of one step's recovery called by hand are the operator's and
  the removal's own tests; these add the start that runs it, the
  openings ended with it, and the hold before anything serves.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.HostState
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Enterprise.Hosting.{Index, Layout, Operator, Resolver, Step, Waker}
  alias Enterprise.Test.Hosting

  @moduletag :capture_log

  @root :crypto.strong_rand_bytes(32)

  setup do
    hosting = Hosting.start!()
    {:ok, %{id: b}} = Operator.create(%{address: "https://b.hosting.test"}, open: false)
    Map.put(hosting, :b, b)
  end

  # ── the crash ────────────────────────────────────────────────────────

  # Every step's hook blocks where it is reached, so the test ends the
  # operation there, together with everything else the BEAM's death ends.
  defp hold_at!(steps) do
    test = self()

    for step <- steps,
        do: Hosting.step!(step, fn step -> hold(test, {:reached, step}) end)

    :ok
  end

  # Until `:go`, which only recovery's hold is sent: the others are
  # killed where they wait.
  defp hold(test, message) do
    send(test, {message, self()})
    receive do: (:go -> :ok)
  end

  # The index held as it receives A's `kind` event, before it applies it.
  defp hold_index_at!(id, kind) do
    test = self()

    :ok =
      :sys.install(Index, {
        fn
          held, {:in, %InstanceEvent{kind: ^kind, instance: %Prima.Instance{id: ^id}}}, _name ->
            hold(test, {:heard, kind})
            held

          held, _event, _name ->
            held
        end,
        nil
      })
  end

  # The server dead: `processes` (the operation's, held at its step) and
  # every opening under the data root killed, gone from the openings'
  # registry, then the index killed, which the tree starts again with
  # recovery after it. Recovery is held at its first row; answers it.
  defp crash!(%{data_root: data_root}, processes, opts \\ []) do
    for pid <- processes, do: kill!(pid)
    # The next start's recovery runs the same steps again, unheld.
    for step <- Step.steps(), do: Hosting.step!(step, fn _step -> :ok end)

    if Keyword.get(opts, :openings, true) do
      for owner <- owners(data_root), do: Hosting.stop_opening!(owner, fn -> kill!(owner) end)
      wait_until(fn -> owners(data_root) == [] end, 10_000, "the openings gone")
    end

    test = self()
    Hosting.step!(:recover_row, fn _step -> hold(test, :recovering) end)
    kill!(Process.whereis(Index))
    assert_receive {:recovering, recovery}, 10_000
    recovery
  end

  defp kill!(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000
  end

  defp owners(data_root) do
    root = Path.split(Path.expand(data_root))

    for {_id, owner, %{places: places}} <- Cyfr.Instances.Registry.live(:owner),
        {:local, segments} = Keyword.fetch!(places, :database),
        List.starts_with?(segments, root),
        do: owner
  end

  # Held at its first row, recovery has marked none: no CYFR is served,
  # a live one neither. Then let go, and every row recovered.
  defp recover!(recovery, labels) do
    assert Index.ready?()

    for label <- labels,
        do: assert(Resolver.acquire(Hosting.route(label)) == {:error, :unavailable})

    Hosting.step!(:recover_row, fn _step -> :ok end)
    send(recovery, :go)

    wait_until(
      fn -> Enum.all?(Index.rows(), &Index.recovered?(&1.id)) end,
      30_000,
      "every row recovered"
    )
  end

  # ── the whole state ──────────────────────────────────────────────────

  defp rows do
    Index.rows()
    |> Enum.map(&(&1 |> Map.from_struct() |> Map.drop([:__meta__, :updated_at])))
    |> Enum.sort_by(& &1.id)
  end

  defp row(id), do: Enum.find(rows(), &(&1.id == id))

  # Every file and folder under the data root, relative, with each file's
  # digest: a failure prints no key. A closed file's rows may lie in its
  # write-ahead log, which is compared with it; an empty log is no rows,
  # and a read-only check makes one where none was, so it counts as none.
  # The shared-memory index and a rollback journal hold no rows.
  defp files(%{data_root: data_root}) do
    data_root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&(String.ends_with?(&1, ["-shm", "-journal"]) or empty_log?(&1)))
    |> Map.new(fn path ->
      content = if File.dir?(path), do: :folder, else: Prima.Digest.sha256_hex(File.read!(path))
      {Path.relative_to(path, data_root), content}
    end)
  end

  # The entries under the CYFR `id`'s folder, and those outside it.
  defp of(files, id), do: Map.filter(files, &under?(&1, id))
  defp without(files, id), do: Map.reject(files, &under?(&1, id))

  defp under?({path, _content}, id) do
    folder =
      Path.relative_to(Layout.places(id).folder, Application.fetch_env!(:enterprise, :data_root))

    path == folder or String.starts_with?(path, folder <> "/")
  end

  defp empty_log?(path), do: String.ends_with?(path, "-wal") and File.stat!(path).size == 0

  # The names of the entries under the CYFR `id`'s folder, whether its rows
  # lie in a write-ahead log or in the file alone.
  defp names(files, id) do
    files
    |> of(id)
    |> Map.keys()
    |> Enum.reject(&String.ends_with?(&1, "-wal"))
    |> Enum.sort()
  end

  # The file names of a finished create of `to`, as `from`'s are.
  defp names_like(files, from, to),
    do: files |> names(from) |> Enum.map(&String.replace(&1, from, to))

  defp serves!(label) do
    assert {:ok, instance} = Resolver.acquire(Hosting.route(label))
    assert {:ok, _state} = Sanctum.Newcomer.setup_state(instance)
    instance
  end

  # ── create ───────────────────────────────────────────────────────────

  describe "a create stopped dead" do
    for step <- [:create_row, :create_secrets] do
      test "at #{step} leaves, at the next start, no A and B as it was", %{b: b} = ctx do
        before = %{rows: rows(), files: files(ctx)}
        hold_at!([unquote(step)])
        spawn(fn -> Operator.create(%{address: "https://a.hosting.test"}) end)
        assert_receive {{:reached, unquote(step)}, operation}, 30_000
        assert [%{state: :creating}] = Enum.reject(rows(), &(&1.id == b))

        recovery = crash!(ctx, [operation])
        recover!(recovery, ["a", "b"])

        assert %{rows: rows(), files: files(ctx)} == before
        assert Resolver.acquire(Hosting.route("a")) == {:error, :unknown}
        serves!("b")
      end
    end

    test "at create_file leaves, at the next start, A closed and whole, and B as it was",
         %{b: b} = ctx do
      before = %{b: row(b), files: files(ctx)}
      hold_at!([:create_file])
      spawn(fn -> Operator.create(%{address: "https://a.hosting.test"}) end)
      assert_receive {{:reached, :create_file}, operation}, 30_000
      assert [%{id: a, state: :creating}] = Enum.reject(rows(), &(&1.id == b))

      recovery = crash!(ctx, [operation])
      recover!(recovery, ["a", "b"])

      assert %{state: :closed, operation: nil, wake_at: nil} = row(a)
      assert row(b) == before.b
      after_files = files(ctx)
      assert without(after_files, a) == before.files
      assert names(after_files, a) == names_like(after_files, b, a)
      assert %Prima.Instance{id: ^a} = serves!("a")
      serves!("b")
    end
  end

  # ── opening ──────────────────────────────────────────────────────────

  describe "an opening stopped dead after A's file opened and before the index heard it" do
    setup do
      {:ok, %{id: a}} = Operator.create(%{address: "https://a.hosting.test"}, open: false)
      %{a: a}
    end

    test "leaves, at the next start, A closed as it was, opened again by its next request",
         %{a: a} = ctx do
      # A's file is written by its opening: its names are compared, B's
      # contents too.
      before = %{rows: rows(), files: files(ctx)}
      hold_index_at!(a, :opened)
      opener = spawn(fn -> Resolver.acquire(Hosting.route("a")) end)
      assert_receive {{:heard, :opened}, _index}, 30_000
      assert {:ok, %Prima.Instance{activation: activation}} = Cyfr.Instances.fetch(a)

      recovery = crash!(ctx, [opener])
      recover!(recovery, ["a", "b"])

      assert rows() == before.rows
      after_files = files(ctx)
      assert without(after_files, a) == without(before.files, a)
      assert names(after_files, a) == names(before.files, a)
      assert %Prima.Instance{activation: next} = serves!("a")
      refute next == activation
      assert %{state: :open} = row(a)
      serves!("b")
    end

    test "with only the index dead, leaves A open, the same opening serving", %{a: a} = ctx do
      hold_index_at!(a, :opened)
      opener = spawn(fn -> Resolver.acquire(Hosting.route("a")) end)
      assert_receive {{:heard, :opened}, _index}, 30_000
      assert {:ok, instance} = Cyfr.Instances.fetch(a)

      recovery = crash!(ctx, [opener], openings: false)
      recover!(recovery, ["a", "b"])

      assert %{state: :open, operation: nil, wake_at: nil} = row(a)
      assert serves!("a") == instance
      serves!("b")
    end
  end

  describe "a server stopped dead while A was open" do
    setup do
      {:ok, %{id: a}} = Operator.create(%{address: "https://a.hosting.test"}, open: true)
      %{a: a}
    end

    # The next start finds A's row open and no opening: closed and due
    # now. The waker asks for it at once, before recovery has reached it,
    # and is refused; once recovered, it opens A with no request.
    test "leaves, at the next start, A due now and opened by the waker only after recovery",
         %{a: a} = ctx do
      wait_until(fn -> match?(%{state: :open}, row(a)) end, 10_000, "A's row open")
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

      recovery = crash!(ctx, [])

      assert %{state: :closed, wake_at: %DateTime{} = due} = row(a)
      assert DateTime.compare(due, DateTime.utc_now()) != :gt

      # Recovery is a task the tree starts before the Waker, so recovery
      # can be held before the new Waker is registered.
      wait_until(
        fn ->
          waker = Process.whereis(Waker)
          is_pid(waker) and Map.has_key?(:sys.get_state(waker).retry, a)
        end,
        10_000,
        "the waker's opening of A refused"
      )

      assert Cyfr.Instances.fetch(a) == :error
      recover!(recovery, ["a", "b"])

      assert_receive %InstanceEvent{kind: :opened, instance: %Prima.Instance{id: ^a}}, 30_000
      assert %Prima.Instance{id: ^a} = serves!("a")
      serves!("b")
    end
  end

  # ── close ────────────────────────────────────────────────────────────

  describe "a close stopped dead, A's schedule due in a few seconds" do
    # The scheduler runs each open CYFR's due schedules; the suite's own
    # CYFR, whose pool lends connections to the test's owner alone, is
    # among them.
    setup tags do
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
      _owner = Arca.Test.Sandbox.start_owner!(tags)
      _scheduler = start_supervised!(Opus.Schedules.Scheduler)

      {:ok, %{id: a}} = Operator.create(%{address: "https://a.hosting.test"}, open: true)
      {:ok, instance} = Cyfr.Instances.fetch(a)
      :ok = Arca.Test.SuiteBoot.seed!(instance)
      person = person!(instance)
      schedule = "sched_crash_#{System.unique_integer([:positive])}"
      due = DateTime.utc_now() |> DateTime.add(8, :second) |> DateTime.truncate(:second)
      schedule!(person, schedule, due)
      :ok = Index.subscribe()
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      %{a: a, person: person, schedule: schedule, due: due}
    end

    # A killed owner holds its lease for up to 15 s, and the waker asks
    # again 5 s, then 10 s, after a refused opening.
    @tag timeout: 120_000
    test "after its wake was stored: at the next start A is closed with that wake, opened " <>
           "by it with no request, and the schedule fires once",
         ctx do
      hold_at!([:close_persisted])
      closer = spawn(fn -> Operator.close(ctx.a) end)
      assert_receive {{:reached, :close_persisted}, owner}, 30_000

      recovery = crash!(ctx, [closer, owner])
      woken!(ctx, recovery)
    end

    @tag timeout: 120_000
    test "after A's file closed and before the index heard it: the same", ctx do
      hold_index_at!(ctx.a, :closed)
      closer = spawn(fn -> Operator.close(ctx.a) end)
      assert_receive {{:heard, :closed}, _index}, 30_000

      recovery = crash!(ctx, [closer])
      woken!(ctx, recovery)
    end

    defp woken!(%{a: a, b: b, due: due} = ctx, recovery) do
      b_row = row(b)
      recover!(recovery, ["a", "b"])

      assert %{state: :closed, operation: nil, wake_at: stored} = row(a)
      assert DateTime.compare(stored, due) == :eq
      assert row(b) == b_row

      assert_receive %InstanceEvent{kind: :opened, instance: %Prima.Instance{id: ^a} = next},
                     90_000

      assert DateTime.compare(DateTime.utc_now(), due) != :lt
      wait_until(fn -> fired(ctx, next) != [] end, 15_000, "the schedule fired")
      assert [fired] = fired(ctx, next)
      assert DateTime.compare(fired, due) == :eq
      serves!("b")
    end

    defp fired(%{person: person, schedule: schedule}, instance) do
      {:ok, rows} =
        Arca.ScheduleOccurrences.list(
          Sanctum.Context.actor(%{person | instance: instance}),
          schedule,
          limit: 100
        )

      Enum.map(rows, & &1.scheduled_for)
    end
  end

  # ── removal ──────────────────────────────────────────────────────────

  describe "a removal stopped dead" do
    setup %{host_state: host_state, b: b} do
      fake = Scripted.start(self(), @root)

      _controller =
        Scripted.supervise_controller(
          url: fake.url,
          root: @root,
          tick_ms: 3_600_000,
          host_state: host_state
        )

      assert_receive {:control, "hello", _hello, %{boot: "-"}}, 2_000
      assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000

      {:ok, %{id: a}} = Operator.create(%{address: "https://a.hosting.test"}, open: true)

      for id <- [a, b],
          local <- ~w(ath_kept ath_person_gone),
          do: :ok = HostState.record_athanor(host_state, Prima.Instance.Wire.encode(id, local))

      %{a: a}
    end

    defp ledger(%{host_state: host_state}, id) do
      {:ok, athanors} = HostState.athanors(host_state, id)
      Enum.sort(athanors)
    end

    for step <- [:remove_row, :close_persisted, :remove_closed, :remove_disks, :remove_places] do
      test "at #{step} is finished by the next start: no A, and B as it was",
           %{a: a, b: b} = ctx do
        before = %{b: row(b), files: without(files(ctx), a), ledger: ledger(ctx, b)}
        assert length(ledger(ctx, a)) == 2
        hold_at!([unquote(step)])
        remover = spawn(fn -> Operator.remove(a) end)
        assert_receive {{:reached, unquote(step)}, held}, 30_000
        assert %{state: :removing} = row(a)

        recovery = crash!(ctx, Enum.uniq([remover, held]))
        recover!(recovery, ["a", "b"])

        assert rows() == [before.b]
        assert files(ctx) == before.files
        refute File.exists?(Layout.places(a).folder)
        assert ledger(ctx, a) == []
        assert ledger(ctx, b) == before.ledger
        assert Resolver.acquire(Hosting.route("a")) == {:error, :unknown}
        serves!("b")
      end
    end
  end

  # The suite's person in `instance`'s file.
  defp person!(instance) do
    Arca.Instance.bind(instance, fn ->
      {ctx, _person} =
        Sanctum.TestContext.person!(
          Sanctum.Context.build(
            instance: instance,
            user_id: "local|local|testns",
            provider: "local",
            namespace: "testns",
            athanor_id: Sanctum.TestContext.athanor_id(),
            permissions: Sanctum.Context.person_permissions(),
            scope: :athanor,
            auth_method: :session,
            authenticated: true,
            via: :screen
          )
        )

      ctx
    end)
  end

  # A recurring schedule of `person`'s, its cursor at `due`.
  defp schedule!(person, id, due) do
    Arca.Instance.bind(person.instance, fn ->
      {:ok, _row} =
        Arca.CronSchedule.create(Sanctum.Context.actor(person), %{
          id: id,
          user_id: person.user_id,
          set_by: "person",
          athanor_id: person.athanor_id,
          name: "crash-" <> id,
          cron_expression: Cyfr.Test.Cron.hourly_away(),
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
          next_run_at: due,
          cap: 1_000
        })
    end)
  end
end
