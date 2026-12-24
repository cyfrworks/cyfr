# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.WakerTest do
  @moduledoc """
  The waker (`Enterprise.Hosting.Waker`): a closed hosted CYFR opens at its
  due time with no request; a row an operator or a failure holds is never
  opened; an opening that keeps ending is opened again by the waker alone,
  each time later, and takes no neighbour down; the tree's stop ends every
  opening of the waker still in flight; a refused opening is logged as
  its refusal, never as a crash of its task.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Cyfr.Bus.InstanceEvent
  alias Enterprise.Hosting.{Idle, Index, Layout, Resolver, Row, Waker}
  alias Enterprise.Test.{Hosted, Hosting}
  alias Prima.Test.Wait

  @moduletag :capture_log

  setup do
    Hosting.start!()
    :ok = Index.subscribe()
    :ok
  end

  test "a closed CYFR with a schedule due opens at its due time with no request, and runs " <>
         "it once" do
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)
    # The scheduler reads every open CYFR's schedules, the suite's own,
    # whose pool lends connections to the test's owner alone, among them.
    _owner = Arca.Test.Sandbox.start_owner!()
    scheduler = start_supervised!(Opus.Schedules.Scheduler)

    a = Hosted.opened!("alpha")
    id = a.id
    person = person!(a)
    schedule = "sched_waker_#{System.unique_integer([:positive])}"
    due = DateTime.utc_now() |> DateTime.add(6, :second) |> DateTime.truncate(:second)
    schedule!(person, schedule, due)

    assert {:ok, wake_at} = Cyfr.Instances.close(id, :operator, Idle.persist(id))
    assert DateTime.compare(wake_at, due) == :eq

    assert_receive {Index, :changed,
                    %Row{id: ^id, state: :closed, wake_at: %DateTime{} = stored}},
                   10_000

    assert DateTime.compare(stored, due) == :eq
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    # No request: the waker alone opens it, at its due time.
    assert_receive %InstanceEvent{kind: :opened, instance: %Prima.Instance{id: ^id} = next},
                   30_000

    assert DateTime.compare(DateTime.utc_now(), due) != :lt
    refute next.activation == a.activation

    Wait.wait_until(fn -> occurrences(person, next, schedule) != [] end, 15_000, "it fired")
    send(scheduler, :standing_pass)
    _ = :sys.get_state(scheduler)
    assert [fired] = occurrences(person, next, schedule)
    assert DateTime.compare(fired, due) == :eq

    Wait.wait_until(
      fn -> :sys.get_state(scheduler).tasks == %{} end,
      15_000,
      "the occurrence's run ended"
    )
  end

  test "a due time does not open a removing or a failed row" do
    removing = Hosted.closed!("alpha")
    failed = Hosted.closed!("beta")
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {:ok, _row} =
      Index.transition(removing.id, :removing,
        operation: Hosted.removal(removing.id),
        wake_at: past
      )

    {:ok, _row} = Index.transition(failed.id, :failed, wake_at: past)

    send(Waker, :wake)
    assert :sys.get_state(Waker).opening == %{}
    assert Cyfr.Instances.fetch(removing.id) == :error
    assert Cyfr.Instances.fetch(failed.id) == :error
  end

  test "A's opening ended four times in a row leaves B's opening the same activation and " <>
         "serving, A's row closed with a wake of now, and A opened again by the waker" do
    b = Hosted.opened!("beta")
    a = Hosted.opened!("alpha")
    id = a.id
    owners = Process.whereis(Cyfr.Instances.Supervisor)

    for round <- 1..4 do
      # Each round's opening: the first the test's, each later one a
      # request's, or the waker's it joins.
      if round > 1,
        do: assert({:ok, %Prima.Instance{id: ^id}} = Resolver.acquire(Hosting.route("alpha")))

      assert_receive {Index, :changed, %Row{id: ^id, state: :open}}, 30_000
      kill_opening!(id)

      assert_receive {Index, :changed,
                      %Row{id: ^id, state: :closed, wake_at: %DateTime{} = wake}},
                     10_000

      assert DateTime.compare(wake, DateTime.utc_now()) != :gt
    end

    # No request after the fourth: the waker opens A again.
    assert_receive {Index, :changed, %Row{id: ^id, state: :open}}, 60_000
    assert {:ok, %Prima.Instance{id: ^id}} = Cyfr.Instances.fetch(id)

    assert Process.whereis(Cyfr.Instances.Supervisor) == owners
    assert Cyfr.Instances.fetch(b.id) == {:ok, b}
    :ok = Hosted.put_meta!(b, "waker_probe", "of beta")
    assert Hosted.meta(b, "waker_probe") == "of beta"
    assert {:ok, ^b} = Resolver.acquire(Hosting.route("beta"))
  end

  test "an opening the waker made that ends within 60 s is asked again 5 s later, then 10 s" do
    row = Hosted.closed!("alpha")
    id = row.id
    {:ok, _row} = Index.transition(id, :failed)
    {:ok, _row} = Index.transition(id, :closed, wake_at: DateTime.utc_now())
    assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: %DateTime{}}}

    for delay <- [5_000, 10_000] do
      assert_receive {Index, :changed, %Row{id: ^id, state: :open}}, 30_000
      killed_at = System.monotonic_time(:millisecond)
      kill_opening!(id)

      assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: %DateTime{}}},
                     10_000

      assert {^delay, not_before} = :sys.get_state(Waker).retry[id]
      assert not_before >= killed_at + delay
    end
  end

  test "a due opening that is refused logs no crash of its task, and is asked again 5 s later" do
    row = Hosted.closed!("alpha")
    id = row.id
    # An unreadable keyring: its description cannot be built, so the
    # opening is refused.
    File.write!(Path.join(Layout.places(id).secrets, "keyring.json"), "not a keyring")

    log =
      capture_log(fn ->
        {:ok, _row} = Index.transition(id, :failed)
        {:ok, _row} = Index.transition(id, :closed, wake_at: DateTime.utc_now())

        Wait.wait_until(
          fn -> is_map_key(:sys.get_state(Waker).retry, id) end,
          10_000,
          "the refusal heard"
        )
      end)

    assert {5_000, _not_before} = :sys.get_state(Waker).retry[id]
    assert log =~ "could not be opened"
    refute log =~ "terminating"
  end

  test "the tree's stop ends every opening of the waker still in flight" do
    row = Hosted.closed!("alpha")
    id = row.id
    opener = Process.whereis(Cyfr.Instances.Opener)
    # Registered before the suspend, and run before the test's exit reads
    # the core's opener.
    on_exit(fn -> :sys.resume(opener) end)
    :ok = :sys.suspend(opener)

    {:ok, _row} = Index.transition(id, :failed)
    {:ok, _row} = Index.transition(id, :closed, wake_at: DateTime.utc_now())

    # The waker's opening has its claim and waits inside its ask of the
    # core's opener.
    Wait.wait_until(fn -> asking() != [] end, 10_000, "the waker's opening asked the core")
    asking = asking()

    :ok = stop_supervised!(Enterprise.Hosting.Supervisor)

    assert Enum.reject(asking, &Process.alive?/1) == asking
    assert asking() == []
  end

  # The processes inside `Enterprise.Hosting.Opener`, by their stacks.
  defp asking do
    for pid <- Process.list(),
        {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(stack, &(elem(&1, 0) == Enterprise.Hosting.Opener)),
        do: pid
  end

  # The opening of the CYFR `id` ended, as a piece of it gone ends it: its
  # owner hears it, says so and exits. Answers once everything the owner
  # started has let go of the CYFR's files.
  defp kill_opening!(id) do
    {:ok, owner, _footprint} = Cyfr.Instances.Registry.lookup({:owner, id})
    %{opening: opening} = :sys.get_state(owner)
    :ok = Hosting.stop_opening!(owner, fn -> Process.exit(opening, :kill) end)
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
          name: "waker-" <> id,
          cron_expression: Cyfr.Test.Cron.hourly_away(),
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
          next_run_at: due,
          cap: 1_000
        })
    end)
  end

  # The times `id`'s occurrences in `instance`'s file were claimed for.
  defp occurrences(person, instance, id) do
    {:ok, rows} =
      Arca.ScheduleOccurrences.list(Sanctum.Context.actor(%{person | instance: instance}), id,
        limit: 100
      )

    Enum.map(rows, & &1.scheduled_for)
  end
end
