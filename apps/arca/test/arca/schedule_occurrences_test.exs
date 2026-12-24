# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ScheduleOccurrencesTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{CronSchedule, ScheduleOccurrences}
  alias Arca.Schemas.CronSchedule, as: ScheduleRow

  # Taking the lease row for a stand-in opening writes the suite's CYFR's
  # cached standing, which every gate in the suite reads: each case puts
  # back what it found rather than deciding another file's run.
  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    cached = Arca.ControlPlane.cached_state(inst())
    on_exit(fn -> :ok = Arca.ControlPlane.restore_cached_state(inst(), cached) end)

    {:ok, actor: Arca.Test.Actor.local()}
  end

  defp inst, do: Arca.Test.SuiteBoot.instance()

  defp due!(actor, attrs \\ %{}) do
    {:ok, schedule} =
      CronSchedule.create(
        actor,
        Map.merge(
          %{
            user_id: actor.user_id,
            set_by: "person",
            athanor_id: actor.athanor_id,
            name: "occ-#{System.unique_integer([:positive])}",
            cron_expression: "0 * * * *",
            reference: "r:local.test:1.0.0",
            resolved_reference: "r:local.test:1.0.0",
            cap: 1_000
          },
          attrs
        )
      )

    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: past]
      )

    %{schedule | next_run_at: past}
  end

  # The cursor of an existing schedule, moved back so its next occurrence is due.
  defp due_again!(%{id: _} = schedule) do
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: past]
      )

    %{schedule | next_run_at: past}
  end

  defp next_occurrence, do: DateTime.add(DateTime.utc_now(), 300, :second)

  # What the scheduler hands a claim: the expression's next time after an
  # instant (here one fixed time ahead), and a missed bound under which a
  # cursor these cases put a minute back is an ordinary due time.
  defp cadence(next \\ next_occurrence()),
    do: %{next_after: fn _instant -> {:ok, next} end, missed_bound_ms: :timer.hours(1)}

  defp now, do: Arca.ServerMetaStorage.now!()

  # The row put past its lease on the database's clock: the one condition
  # that ends its holder's liveness, made rather than waited for.
  defp expire(member) do
    past = DateTime.add(now(), -1_000, :millisecond)

    {1, _} =
      Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^member),
        set: [lease_until: past]
      )

    :ok
  end

  # The occurrence's claim older than any cutoff the cases read with.
  defp age_claim!(id) do
    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^id),
        set: [claimed_at: DateTime.add(now(), -120, :second)]
      )

    :ok
  end

  defp cursor!(id) do
    {:ok, row} = CronSchedule.get_for_daemon(inst(), id)
    row.next_run_at
  end

  # A feed bound under the member's slot, its first occurrence due.
  defp due_feed!(actor) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => "feed-#{System.unique_integer([:positive])}",
        "label" => "A feed",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    {:ok, feed} =
      CronSchedule.create_feed(actor, %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        cap: 10
      })

    due_again!(feed)
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot, whatever the build's own configuration says; the switch is put
  # back when the case ends, as the standing record is by `setup`.
  defp claimant! do
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-occ-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(inst(), node, 60_000)
    # The opening's checks have passed: it is the owner claims are made for.
    :ok = Arca.ControlPlane.declare_open(inst())
    slot
  end

  # A successor takes the slot over in the database; this member's cached
  # standing is left as it was.
  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node),
        set: [owner: node <> "#boot_b", generation: generation + 1]
      )

    :ok
  end

  test "one claimant wins the occurrence and the cursor moves with it", %{actor: actor} do
    schedule = due!(actor)
    advanced_to = next_occurrence()

    results =
      for node <- ["node-a", "node-b", "node-c"] do
        ScheduleOccurrences.claim(inst(), schedule, node, cadence(advanced_to))
      end

    assert [{:ok, %{state: "claimed", claimed_by: winner}}] =
             Enum.filter(results, &match?({:ok, _}, &1))

    assert Enum.count(results, &(&1 == :held)) == 2
    assert winner in ["node-a", "node-b", "node-c"]
    assert DateTime.compare(cursor!(schedule.id), advanced_to) == :eq

    # The row the winner holds names the time it was due for; a stale
    # copy of the schedule (its cursor already moved) claims nothing.
    assert {:ok, [%{scheduled_for: due_for}]} =
             ScheduleOccurrences.list(actor, schedule.id)

    assert DateTime.compare(due_for, schedule.next_run_at) == :eq
    assert :held = ScheduleOccurrences.claim(inst(), schedule, "node-d", cadence())
  end

  test "an occurrence not yet due, or a schedule without a cursor, is not claimed", %{
    actor: actor
  } do
    schedule = due!(actor)
    future = DateTime.add(DateTime.utc_now(), 600, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: future]
      )

    assert :held =
             ScheduleOccurrences.claim(
               inst(),
               %{schedule | next_run_at: future},
               "node-a",
               cadence()
             )

    assert :held =
             ScheduleOccurrences.claim(
               inst(),
               %{schedule | next_run_at: nil},
               "node-a",
               cadence()
             )

    assert {:ok, []} = ScheduleOccurrences.list(actor, schedule.id)
  end

  test "forbid holds a due occurrence while another is open; allow claims it", %{actor: actor} do
    forbid = due!(actor, %{concurrency: "forbid"})
    allow = due!(actor, %{concurrency: "allow"})

    # Each schedule has an occurrence open, and its next one already due.
    for schedule <- [forbid, allow] do
      {:ok, occurrence} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())

      assert 1 =
               ScheduleOccurrences.start!(
                 actor,
                 occurrence.id,
                 "node-a",
                 "exec_#{occurrence.id}"
               )
    end

    forbid = due_again!(forbid)
    allow = due_again!(allow)

    assert :overlapping = ScheduleOccurrences.claim(inst(), forbid, "node-a", cadence())
    assert DateTime.compare(cursor!(forbid.id), forbid.next_run_at) == :eq

    assert {:ok, [%{state: "started"}]} =
             ScheduleOccurrences.list(actor, forbid.id)

    assert {:ok, %{state: "claimed"}} =
             ScheduleOccurrences.claim(inst(), allow, "node-a", cadence())

    assert {:ok, [_, _]} = ScheduleOccurrences.list(actor, allow.id)

    # Once the open one ends, forbid claims the waiting occurrence.
    {:ok, [open]} = ScheduleOccurrences.list(actor, forbid.id)

    assert {:ok, 1} =
             ScheduleOccurrences.finish(actor, open.id, "node-a", open.execution_id, "completed")

    assert {:ok, %{state: "claimed"}} =
             ScheduleOccurrences.claim(inst(), forbid, "node-a", cadence())
  end

  test "the claim decides on the row's concurrency, never on the caller's copy", %{actor: actor} do
    forbid = due!(actor, %{concurrency: "forbid"})
    {:ok, open} = ScheduleOccurrences.claim(inst(), forbid, "node-a", cadence())
    assert 1 = ScheduleOccurrences.start!(actor, open.id, "node-a", "exec_#{open.id}")

    # A stale or forged copy that says `allow` is read for its id, its
    # athanor and the cursor it saw; the row still forbids an overlap.
    forged = %{due_again!(forbid) | concurrency: "allow"}
    assert :overlapping = ScheduleOccurrences.claim(inst(), forged, "node-a", cadence())
    assert {:ok, [_only]} = ScheduleOccurrences.list(actor, forbid.id)
  end

  test "start moves a claimed occurrence once; finish and settle_dead end it as the row says", %{
    actor: actor
  } do
    schedule = due!(actor)
    {:ok, occurrence} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())

    assert 1 = ScheduleOccurrences.start!(actor, occurrence.id, "node-a", "exec_1")
    assert 0 = ScheduleOccurrences.start!(actor, occurrence.id, "node-a", "exec_2")

    assert {:ok, %{state: "started", execution_id: "exec_1", attempts: 1}} =
             ScheduleOccurrences.get(actor, occurrence.id)

    # A started occurrence is its claimant's under its execution: another
    # claimant, another execution or none moves nothing.
    for {claimed_by, execution_id} <- [
          {"node-b", "exec_1"},
          {"node-a", "exec_2"},
          {"node-a", nil}
        ] do
      assert {:error, :stale} =
               ScheduleOccurrences.settle_dead(actor, occurrence.id, claimed_by, execution_id)

      assert {:error, :stale} =
               ScheduleOccurrences.finish(
                 actor,
                 occurrence.id,
                 claimed_by,
                 execution_id,
                 "completed"
               )
    end

    assert {:ok, %{state: "started"}} = ScheduleOccurrences.get(actor, occurrence.id)

    assert {:ok, "uncertain"} =
             ScheduleOccurrences.settle_dead(actor, occurrence.id, "node-a", "exec_1")

    # Ended, it is nobody's to end again.
    assert {:error, :stale} =
             ScheduleOccurrences.settle_dead(actor, occurrence.id, "node-a", "exec_1")

    assert {:error, :stale} =
             ScheduleOccurrences.finish(actor, occurrence.id, "node-a", "exec_1", "completed")

    assert {:ok, %{state: "uncertain"}} = ScheduleOccurrences.get(actor, occurrence.id)

    # A claimed one nothing invoked fails when its runner dies, whether the
    # runner names the execution it would have started or none; only its
    # own claimant ends it.
    later = due!(actor)
    {:ok, claimed} = ScheduleOccurrences.claim(inst(), later, "node-a", cadence())

    assert {:error, :stale} =
             ScheduleOccurrences.settle_dead(actor, claimed.id, "node-b", "exec_3")

    assert {:ok, "failed"} =
             ScheduleOccurrences.settle_dead(actor, claimed.id, "node-a", "exec_3")

    # And a finish naming no execution ends only one never started.
    last = due!(actor)
    {:ok, unstarted} = ScheduleOccurrences.claim(inst(), last, "node-a", cadence())

    assert {:ok, 1} =
             ScheduleOccurrences.finish(actor, unstarted.id, "node-a", nil, "failed")

    assert {:ok, %{state: "failed", execution_id: nil}} =
             ScheduleOccurrences.get(actor, unstarted.id)

    # Another athanor reads none of it.
    assert {:error, :not_found} =
             ScheduleOccurrences.get(
               %{actor | athanor_id: "ath_elsewhere"},
               occurrence.id
             )
  end

  test "what was answered for the next run is the next claimed occurrence's alone, until it ends",
       %{actor: actor} do
    schedule = due!(actor)
    next = Prima.Question.Caller.one_run("schedule:" <> schedule.id)

    answer = fn line ->
      {:ok, _} =
        Arca.Questions.put_standing(
          actor,
          %{
            publisher: "local",
            kind: "r",
            name: "test",
            line: line,
            declaration_digest: String.duplicate("a", 64),
            caller: next,
            effect: "allow",
            until: nil
          },
          verify: fn -> :ok end
        )
    end

    stand = fn ->
      {:ok, rows} = Arca.Questions.standing(actor, actor.user_id, "local", "r", "test")
      Enum.map(rows, &{&1.line, &1.caller})
    end

    answer.("ask first")
    # Another schedule's claim takes nothing of it.
    {:ok, _} = ScheduleOccurrences.claim(inst(), due!(actor), "node-a", cadence())
    assert stand.() == [{"ask first", next}]

    {:ok, first} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())
    given = Prima.Question.Caller.one_run("schedule:" <> schedule.id, first.id)
    assert stand.() == [{"ask first", given}]

    # One given while it runs is for the run after it.
    answer.("ask second")
    ScheduleOccurrences.start!(actor, first.id, "node-a", "exec_1")
    assert {:ok, first.id} == ScheduleOccurrences.of_execution(actor, "exec_1")
    assert :none == ScheduleOccurrences.of_execution(actor, "exec_2")
    {:ok, 1} = ScheduleOccurrences.finish(actor, first.id, "node-a", "exec_1", "completed")
    assert stand.() == [{"ask second", next}]
  end

  test "start! moves only the claimant's own occurrence: another claimant moves nothing", %{
    actor: actor
  } do
    schedule = due!(actor)
    {:ok, occurrence} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())

    assert 0 = ScheduleOccurrences.start!(actor, occurrence.id, "node-b", "exec_other")

    assert {:ok, %{state: "claimed", claimed_by: "node-a", execution_id: nil, attempts: 0}} =
             ScheduleOccurrences.get(actor, occurrence.id)

    assert 1 = ScheduleOccurrences.start!(actor, occurrence.id, "node-a", "exec_own")

    assert {:ok, %{state: "started", execution_id: "exec_own", attempts: 1}} =
             ScheduleOccurrences.get(actor, occurrence.id)
  end

  test "a finish naming no claimant ends only an occurrence that names none", %{actor: actor} do
    schedule = due!(actor)
    {:ok, claimed} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())

    # A row with a claimant is not one that names none: nothing moves.
    assert {:error, :stale} = ScheduleOccurrences.finish(actor, claimed.id, nil, nil, "failed")

    assert {:ok, %{state: "claimed", claimed_by: "node-a", ended_at: nil}} =
             ScheduleOccurrences.get(actor, claimed.id)

    # A row that names none, as `recoverable/1` reads one, is ended by it.
    unclaimed =
      Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
        id: Prima.UUID7.generate_id("occ"),
        athanor_id: actor.athanor_id,
        schedule_id: schedule.id,
        scheduled_for: DateTime.add(DateTime.utc_now(), -3_600, :second),
        state: "claimed",
        claimed_by: nil,
        claimed_at: now()
      })

    assert {:ok, 1} = ScheduleOccurrences.finish(actor, unclaimed.id, nil, nil, "failed")

    assert {:ok, %{state: "failed", claimed_by: nil}} =
             ScheduleOccurrences.get(actor, unclaimed.id)

    assert {:ok, %{state: "claimed"}} = ScheduleOccurrences.get(actor, claimed.id)
  end

  test "recovery names what a dead scheduler left: claimed never invoked, started with its execution gone",
       %{actor: actor} do
    schedule = due!(actor)
    {:ok, claimed} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())

    # Admission starts only the admitting boot's claim.
    running = due!(actor)

    {:ok, started} =
      ScheduleOccurrences.claim(inst(), running, Arca.Test.SuiteBoot.activation(), cadence())

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        inst(),
        %{
          id: "exec_live",
          reference: "r:local.test:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          schedule_id: running.id,
          origin: :schedule
        },
        occurrence_id: started.id,
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    # Still running: not recoverable.
    assert {:ok, %{never_invoked: [%{id: claimed_id}], lapsed: []}} =
             ScheduleOccurrences.recoverable(inst(), now())

    assert claimed_id == claimed.id

    {:ok, _} =
      Arca.Execution.record_end(
        actor,
        "exec_live",
        "failed",
        %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "swept"},
        attempt.attempt,
        Arca.Test.Actor.stored()
      )

    assert {:ok, %{lapsed: [%{id: started_id}]}} = ScheduleOccurrences.recoverable(inst(), now())
    assert started_id == started.id
  end

  test "a started occurrence whose execution ended is answered by whose it is, whatever its member's clock wrote",
       %{actor: actor} do
    # This boot holds a live slot, so what it claims is a live member's.
    member = "node-ending-#{System.unique_integer([:positive])}"
    assert {:ok, _} = Arca.ControlPlane.take(inst(), member, 60_000)

    schedule = due!(actor)

    {:ok, started} =
      ScheduleOccurrences.claim(inst(), schedule, Arca.Test.SuiteBoot.activation(), cadence())

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        inst(),
        %{
          id: "exec_ending",
          reference: "r:local.test:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          schedule_id: schedule.id,
          origin: :schedule
        },
        occurrence_id: started.id,
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    # The run has gone on past the cutoff, so its claim is abandoned by age.
    age_claim!(started.id)
    cutoff = DateTime.add(now(), -60_000, :millisecond)

    answered = fn ->
      {:ok, %{lapsed: lapsed, lapsed_live: live}} =
        ScheduleOccurrences.recoverable(inst(), cutoff)

      {started.id in Enum.map(lapsed, & &1.id), started.id in Enum.map(live, & &1.id)}
    end

    # Running: neither.
    assert answered.() == {false, false}

    # Ended, its member's wall clock a minute behind the database's: a live
    # member's, for the caller to grace, never ended at once.
    {:ok, _} =
      Arca.Execution.record_end(
        actor,
        "exec_ending",
        "completed",
        %{completed_at: DateTime.add(DateTime.utc_now(), -61, :second), duration_ms: 1},
        attempt.attempt,
        Arca.Test.Actor.stored()
      )

    assert answered.() == {false, true}

    # Its member's clock an hour ahead, or no end time recorded: the same.
    for written <- [DateTime.add(DateTime.utc_now(), 3_600, :second), nil] do
      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.Execution, where: e.id == "exec_ending"),
          set: [completed_at: written]
        )

      assert answered.() == {false, true}
    end

    # Its claimant no live member: lapsed, to be ended now.
    expire(member)
    assert answered.() == {true, false}
  end

  test "a started occurrence whose execution row is gone is answered by whose it is", %{
    actor: actor
  } do
    member = "node-orphan-#{System.unique_integer([:positive])}"
    assert {:ok, _} = Arca.ControlPlane.take(inst(), member, 60_000)
    schedule = due!(actor)

    {:ok, orphan} =
      ScheduleOccurrences.claim(inst(), schedule, Arca.Test.SuiteBoot.activation(), cadence())

    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^orphan.id),
        set: [state: "started", execution_id: "exec_gone"]
      )

    age_claim!(orphan.id)
    cutoff = DateTime.add(now(), -60_000, :millisecond)

    {:ok, %{lapsed: lapsed, lapsed_live: live}} = ScheduleOccurrences.recoverable(inst(), cutoff)
    refute orphan.id in Enum.map(lapsed, & &1.id)
    assert orphan.id in Enum.map(live, & &1.id)

    expire(member)
    {:ok, %{lapsed: lapsed, lapsed_live: live}} = ScheduleOccurrences.recoverable(inst(), cutoff)
    assert orphan.id in Enum.map(lapsed, & &1.id)
    refute orphan.id in Enum.map(live, & &1.id)
  end

  test "a live member's freshly claimed occurrence is nobody else's to recover", %{actor: actor} do
    member = "node-live-#{System.unique_integer([:positive])}"
    boot = Arca.Test.SuiteBoot.activation()
    assert {:ok, _} = Arca.ControlPlane.take(inst(), member, 60_000)

    schedule = due!(actor)
    {:ok, fresh} = ScheduleOccurrences.claim(inst(), schedule, boot, cadence())

    # The cutoff is behind the claim, and the claimant is on the roster:
    # the occurrence is that member's work in hand.
    cutoff = DateTime.add(now(), -60_000, :millisecond)

    assert {:ok, %{never_invoked: never_invoked}} =
             ScheduleOccurrences.recoverable(inst(), cutoff)

    refute fresh.id in Enum.map(never_invoked, & &1.id)

    # The member's opening ends, and the same row is recoverable
    # without the cutoff moving at all.
    expire(member)

    assert {:ok, %{never_invoked: never_invoked}} =
             ScheduleOccurrences.recoverable(inst(), cutoff)

    assert fresh.id in Enum.map(never_invoked, & &1.id)
  end

  test "an occurrence the opening holding the row claimed is not recovered; one an ended " <>
         "opening of the same CYFR claimed is, while the next opening holds the row",
       %{actor: actor} do
    member = "node-next-#{System.unique_integer([:positive])}"
    ended = Prima.Instance.new_activation()
    current = Arca.Test.SuiteBoot.activation()

    assert {:ok, _} = Arca.ControlPlane.take(inst(), member, 60_000)
    {:ok, left} = ScheduleOccurrences.claim(inst(), due!(actor), current, cadence())
    {:ok, held} = ScheduleOccurrences.claim(inst(), due!(actor), current, cadence())

    # One left as an ended opening of the same CYFR left it: only the open
    # opening writes a claim, so its claimant is put in place by hand.
    {1, _} =
      Arca.Repo.update_all(
        from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^left.id),
        set: [claimed_by: ended]
      )

    # The cutoff is behind both claims: only the claimant decides.
    cutoff = DateTime.add(now(), -60_000, :millisecond)

    assert {:ok, %{never_invoked: never_invoked}} =
             ScheduleOccurrences.recoverable(inst(), cutoff)

    ids = Enum.map(never_invoked, & &1.id)

    assert left.id in ids
    refute held.id in ids
  end

  test "a claimant still on the roster but past the cutoff is recoverable", %{actor: actor} do
    member = "node-stuck-#{System.unique_integer([:positive])}"
    boot = Arca.Test.SuiteBoot.activation()
    assert {:ok, _} = Arca.ControlPlane.take(inst(), member, 60_000)

    schedule = due!(actor)
    {:ok, stuck} = ScheduleOccurrences.claim(inst(), schedule, boot, cadence())

    assert {:ok, %{never_invoked: never_invoked}} =
             ScheduleOccurrences.recoverable(inst(), DateTime.add(now(), 1_000, :millisecond))

    assert stuck.id in Enum.map(never_invoked, & &1.id)
  end

  test "of two recoverers of one abandoned occurrence, exactly one re-runs it", %{actor: actor} do
    schedule = due!(actor)
    {:ok, abandoned} = ScheduleOccurrences.claim(inst(), schedule, "boot-gone", cadence())

    # Both read the same row and both take it from the same claimant; the
    # statement names the claimant it was read under, so the second
    # matches nothing.
    assert :ok = ScheduleOccurrences.recover(actor, abandoned.id, "boot-gone", "boot-a")
    assert :held = ScheduleOccurrences.recover(actor, abandoned.id, "boot-gone", "boot-b")

    assert {:ok, %{claimed_by: "boot-a", state: "claimed"} = row} =
             ScheduleOccurrences.get(actor, abandoned.id)

    # And the winner's own claim is fresh, so the next pass does not take
    # it away again.
    assert DateTime.compare(row.claimed_at, abandoned.claimed_at) != :lt

    # A started occurrence is not re-run by this door at all.
    assert 1 = ScheduleOccurrences.start!(actor, abandoned.id, "boot-a", "exec_started")
    assert :held = ScheduleOccurrences.recover(actor, abandoned.id, "boot-a", "boot-c")

    # Nor is another athanor's.
    assert :held =
             ScheduleOccurrences.recover(
               %{actor | athanor_id: "ath_elsewhere"},
               abandoned.id,
               "boot-a",
               "boot-c"
             )
  end

  describe "an end for whoever set the schedule" do
    @input ~s({"function":"api#run","args":{"n":1}})

    # A run of the schedule as it stands, or of `made`, whose end came to
    # `answer` (its bytes) or to `{:failed, sentence}`; the occurrence's id.
    # One that stopped at a question has it in the state `asked`.
    defp ended!(actor, schedule, answer, made \\ nil, asked \\ nil) do
      {:ok, now} = CronSchedule.get(actor, schedule.id)
      ran = made || now
      run = Prima.UUID7.generate_id("exec")

      Arca.Repo.insert!(%Arca.Schemas.Execution{
        id: run,
        root_execution_id: run,
        reference: ran.resolved_reference,
        function: "api#run",
        input_hash: ran.input |> Jason.decode!() |> Arca.Execution.hash_input(),
        user_id: actor.user_id,
        athanor_id: actor.athanor_id,
        started_at: DateTime.utc_now(),
        status: if(asked, do: "failed", else: "completed"),
        error_class: if(asked, do: "confirmation_required")
      })

      if asked, do: asked!(actor, run, asked)

      came_to =
        if is_binary(answer) do
          {:ok, _held} = Arca.ExecutionPayloads.put(actor, run, "result", answer, "schedule")
          :answer
        else
          answer
        end

      n = System.unique_integer([:positive, :monotonic])

      occurrence =
        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: "occ_#{n}",
          athanor_id: actor.athanor_id,
          schedule_id: schedule.id,
          scheduled_for: DateTime.add(~U[2026-01-01 00:00:00.000000Z], n, :second),
          state: if(is_binary(answer), do: "completed", else: "failed"),
          execution_id: run,
          claimed_at: DateTime.utc_now(),
          ended_at: DateTime.utc_now()
        })

      {:ok, :ok} =
        Arca.Repo.transaction(fn ->
          ScheduleOccurrences.awaits!(actor, occurrence, came_to)
        end)

      occurrence.id
    end

    defp asked!(actor, run, state) do
      Arca.Repo.insert!(%Arca.Schemas.Question{
        ref: "q_#{System.unique_integer([:positive])}",
        athanor_id: actor.athanor_id,
        user_id: actor.user_id,
        execution_id: run,
        attempt_id: "att_#{run}",
        root_execution_id: run,
        ask_no: 1,
        request_digest: String.duplicate("a", 64),
        reagent_ref: "r:local.test:1.0.0",
        release_digest: Prima.Digest.sha256("release"),
        line: "ask delete_table",
        title: "delete a table",
        summary: "Drop the table users",
        operation: "DROP TABLE users;",
        masked: false,
        caller: "person",
        opened_at: DateTime.utc_now(),
        deadline: DateTime.utc_now(),
        state: state,
        decided_by: if(state == "allowed", do: actor.user_id),
        decided_at: if(state != "left", do: DateTime.utc_now())
      })
    end

    defp person_waits(actor, schedule) do
      {:ok, rows} =
        ScheduleOccurrences.waiting_for_person(actor, actor.user_id, schedule_id: schedule.id)

      Enum.map(rows, & &1.id)
    end

    defp agent_waits(schedule) do
      {:ok, rows} = ScheduleOccurrences.waiting_for_agents(inst())
      for %{schedule_id: id} = row <- rows, id == schedule.id, do: row.id
    end

    defp handed(actor, id),
      do: Arca.Repo.transaction(fn -> ScheduleOccurrences.handed!(actor, id) end)

    test "waits for them and no other", %{actor: actor} do
      for {attrs, person?, agent?} <- [
            {%{set_by: "person"}, true, false},
            {%{set_by: "agent:aqua", by_person: true}, false, true},
            {%{set_by: "tincture:local.x"}, false, false},
            {%{set_by: "key:key_1"}, false, false},
            {%{set_by: "person", quiet: true}, false, false},
            {%{set_by: "agent:aqua", by_person: true, quiet: true}, false, false},
            {%{set_by: "person", by_person: true, reference: CronSchedule.aqua_line()}, false,
             false}
          ] do
        schedule = due!(actor, Map.put(attrs, :input, @input))
        ended!(actor, schedule, ~s("red"))
        assert {attrs, person_waits(actor, schedule) != []} == {attrs, person?}
        assert {attrs, agent_waits(schedule) != []} == {attrs, agent?}
      end
    end

    test "of a run that stopped at a question left on the person's screens waits for them only " <>
           "where its schedule was for one time",
         %{actor: actor} do
      for {attrs, state, person?, agent?} <- [
            {%{set_by: "person"}, "left", false, false},
            {%{set_by: "person"}, "allowed", false, false},
            # Its question is gone with the run, so nothing else says it.
            {%{set_by: "person"}, "ended", true, false},
            {%{set_by: "person", once: true}, "left", true, false},
            {%{set_by: "agent:aqua", by_person: true}, "left", false, true}
          ] do
        schedule = due!(actor, Map.put(attrs, :input, @input))
        ended!(actor, schedule, {:failed, "It stopped at a question."}, nil, state)
        assert {attrs, state, person_waits(actor, schedule) != []} == {attrs, state, person?}
        assert {attrs, state, agent_waits(schedule) != []} == {attrs, state, agent?}
      end
    end

    test "is the newest, and never what was last handed over of the same call",
         %{actor: actor} do
      schedule = due!(actor, %{input: @input})
      green = ended!(actor, schedule, ~s("green"))
      assert person_waits(actor, schedule) == [green]
      assert {:ok, schedule.id} == ScheduleOccurrences.take(actor, actor.user_id, green)
      ended!(actor, schedule, ~s("green"))
      assert person_waits(actor, schedule) == []

      # One that waits stays while the same is found again, and goes when
      # what was last handed is.
      red = ended!(actor, schedule, ~s("red"))
      ended!(actor, schedule, ~s("red"))
      assert person_waits(actor, schedule) == [red]
      amber = ended!(actor, schedule, ~s("amber"))
      assert person_waits(actor, schedule) == [amber]
      ended!(actor, schedule, ~s("green"))
      assert person_waits(actor, schedule) == []

      # A run that gave no answer is told alike, once while it says the same.
      down = ended!(actor, schedule, {:failed, "It timed out."})

      assert {:ok, [%{id: ^down, said: "It timed out."}]} =
               ScheduleOccurrences.waiting_for_person(actor, actor.user_id)

      assert {:ok, _} = ScheduleOccurrences.take(actor, actor.user_id, down)
      ended!(actor, schedule, {:failed, "It timed out."})
      assert person_waits(actor, schedule) == []
    end

    test "stays known once handed over when its schedule is made quiet and back", %{actor: actor} do
      for {attrs, waits} <- [
            {%{set_by: "person"}, &person_waits(actor, &1)},
            {%{set_by: "agent:aqua", by_person: true}, &agent_waits/1}
          ] do
        schedule = due!(actor, Map.put(attrs, :input, @input))
        green = ended!(actor, schedule, ~s("green"))
        assert waits.(schedule) == [green]
        assert {:ok, _} = handed(actor, green)

        for quiet <- [true, false] do
          {:ok, _} = CronSchedule.update(actor, schedule.id, %{quiet: quiet}, by_person: true)
        end

        ended!(actor, schedule, ~s("green"))
        assert {attrs, waits.(schedule)} == {attrs, []}
        red = ended!(actor, schedule, ~s("red"))
        assert waits.(schedule) == [red]
      end
    end

    test "is an app's to read from then on: the last new one of each schedule it asked for, " <>
           "until what it runs, its answers or itself go",
         %{actor: actor} do
      app = "tincture:local.app-#{System.unique_integer([:positive])}"

      read = fn app ->
        {:ok, rows} = ScheduleOccurrences.of_app(actor, app)
        Enum.map(rows, &{&1.id, &1.said})
      end

      schedule = due!(actor, %{input: @input, set_by: app})
      green = ended!(actor, schedule, ~s("green"))
      ended!(actor, schedule, ~s("green"))
      assert read.(app) == [{green, nil}]

      # A run that gave no answer is one too, of each schedule its own.
      down = ended!(actor, schedule, {:failed, "It timed out."})
      other = due!(actor, %{input: @input, set_by: app})
      red = ended!(actor, other, ~s("red"))
      assert read.(app) == [{down, "It timed out."}, {red, nil}]

      # Another app's, of the same name from another publisher among them,
      # and the same app's in another athanor are none of it.
      "tincture:local." <> name = app
      assert read.("tincture:acme." <> name) == []
      assert read.(app <> "-b") == []

      assert {:ok, []} =
               ScheduleOccurrences.of_app(%{actor | athanor_id: "ath_other"}, app)

      {:ok, _} = CronSchedule.update(actor, other.id, %{quiet: true})
      ended!(actor, other, ~s("amber"))
      assert read.(app) == [{down, "It timed out."}]
      {:ok, _} = CronSchedule.soft_delete(actor, schedule.id)
      assert read.(app) == []
    end

    test "is taken once, by whom it is for alone", %{actor: actor} do
      schedule = due!(actor, %{input: @input})
      id = ended!(actor, schedule, ~s("red"))

      assert {:error, :not_found} = ScheduleOccurrences.take(actor, "somebody_else", id)
      assert {:ok, []} = ScheduleOccurrences.waiting_for_person(actor, "somebody_else")
      elsewhere = %{actor | athanor_id: "ath_other"}
      assert {:error, :not_found} = ScheduleOccurrences.take(elsewhere, actor.user_id, id)
      assert {:error, :end_moved} = handed(elsewhere, id)

      assert {:ok, _} = ScheduleOccurrences.take(actor, actor.user_id, id)
      assert {:error, :not_found} = ScheduleOccurrences.take(actor, actor.user_id, id)
      assert {:error, :end_moved} = handed(actor, id)

      # An agent's is never the person's to close.
      agents = due!(actor, %{input: @input, set_by: "agent:aqua", by_person: true})
      id = ended!(actor, agents, ~s("red"))
      assert {:error, :not_found} = ScheduleOccurrences.take(actor, actor.user_id, id)
      assert {:ok, :ok} = handed(actor, id)
    end

    test "is dropped with what the schedule runs, its answers or itself, and comes anew after",
         %{actor: actor} do
      for {change, again?} <- [
            {&CronSchedule.update(actor, &1, %{quiet: true}), false},
            {&CronSchedule.update(actor, &1, %{input: ~s({"function":"api#run","args":{}})}),
             true},
            # The same name, resolved to another version.
            {&CronSchedule.update(actor, &1, %{resolved_reference: "r:local.test:2.0.0"}), true},
            {&CronSchedule.soft_delete(actor, &1), false}
          ] do
        schedule = due!(actor, %{input: @input})
        {:ok, made} = CronSchedule.get(actor, schedule.id)
        green = ended!(actor, schedule, ~s("green"))
        {:ok, _} = ScheduleOccurrences.take(actor, actor.user_id, green)
        red = ended!(actor, schedule, ~s("red"))

        # Another name or time, or another way to write what it runs, says
        # nothing of what was answered.
        for same <- [
              %{name: schedule.name <> "-b"},
              %{cron_expression: "*/10 * * * *"},
              %{reference: "r:local.test"},
              %{input: ~s({ "function": "api#run", "args": {"n": 1}})}
            ],
            do: {:ok, _} = CronSchedule.update(actor, schedule.id, same)

        assert person_waits(actor, schedule) == [red]
        {:ok, _} = change.(schedule.id)
        assert person_waits(actor, schedule) == []
        assert {:error, :end_moved} = handed(actor, red)

        if again? do
          # A run of the call it no longer makes leaves nothing; the same
          # answer to its new call is another one.
          ended!(actor, schedule, ~s("red"), made)
          assert person_waits(actor, schedule) == []
          green = ended!(actor, schedule, ~s("green"))
          assert person_waits(actor, schedule) == [green]
        end
      end
    end

    test "refused for good says so on its schedule until another is handed or it is dropped",
         %{actor: actor} do
      agents = %{input: @input, set_by: "agent:aqua", by_person: true}
      schedule = due!(actor, agents)
      said = %{schedule.id => "Archived."}
      refusals = fn -> ScheduleOccurrences.refusals(actor, [schedule.id]) end

      failing = fn ->
        {:ok, rows} = ScheduleOccurrences.failing(actor, actor.user_id, schedule_id: schedule.id)
        Enum.map(rows, & &1.id)
      end

      red = ended!(actor, schedule, ~s("red"))
      assert :ok = ScheduleOccurrences.refused(actor, red, "Archived.")
      assert {:error, :end_moved} = ScheduleOccurrences.refused(actor, red, "Archived.")
      assert agent_waits(schedule) == []
      assert {refusals.(), failing.()} == {{:ok, said}, [schedule.id]}

      # The next run that ends alike has it to hand over again.
      red = ended!(actor, schedule, ~s("red"))
      assert agent_waits(schedule) == [red]
      assert {refusals.(), failing.()} == {{:ok, said}, [schedule.id]}
      assert {:ok, :ok} = handed(actor, red)
      assert {refusals.(), failing.()} == {{:ok, %{}}, []}

      amber = ended!(actor, schedule, ~s("amber"))
      :ok = ScheduleOccurrences.refused(actor, amber, "Archived.")
      {:ok, _} = CronSchedule.update(actor, schedule.id, %{quiet: true}, by_person: true)
      assert {refusals.(), failing.()} == {{:ok, %{}}, []}
    end

    test "that failed is failing only where no card says it", %{actor: actor} do
      for {attrs, failing?} <- [
            {%{set_by: "person"}, false},
            {%{set_by: "tincture:local.x"}, true},
            {%{set_by: "person", quiet: true}, true},
            {%{set_by: "agent:aqua", by_person: true}, true},
            {%{set_by: "key:key_1"}, true},
            {%{set_by: "person", by_person: true, reference: CronSchedule.aqua_line()}, true}
          ] do
        schedule = due!(actor, Map.put(attrs, :input, @input))
        ended!(actor, schedule, {:failed, "It timed out."})

        {:ok, rows} = ScheduleOccurrences.failing(actor, actor.user_id, schedule_id: schedule.id)
        assert {attrs, rows != []} == {attrs, failing?}
      end
    end
  end

  describe "recent/2" do
    # An occurrence row as a claim and its end leave one, due at `at`.
    defp occurrence!(athanor_id, schedule_id, at, state \\ "completed") do
      %Arca.Schemas.ScheduleOccurrence{}
      |> Arca.Schemas.ScheduleOccurrence.changeset(%{
        id: "occ_" <> String.pad_leading("#{System.unique_integer([:positive])}", 12, "0"),
        athanor_id: athanor_id,
        schedule_id: schedule_id,
        scheduled_for: at,
        state: state,
        claimed_at: at
      })
      |> Arca.Repo.insert!()
    end

    defp minutes_ago(n), do: DateTime.add(~U[2026-10-27 12:00:00.000000Z], -n * 60, :second)

    test "answers the athanor's newest occurrences of schedules, a feed's and another athanor's never",
         %{actor: actor} do
      a = due!(actor)
      b = due!(actor)
      feed = due_feed!(actor)

      older = for n <- 1..24, do: occurrence!(actor.athanor_id, a.id, minutes_ago(n + 1))
      # Two schedules due at one instant: the greater id comes first.
      tied = for row <- [a, b], do: occurrence!(actor.athanor_id, row.id, minutes_ago(1))
      # Newer than every schedule's, so a filter applied after the limit
      # would let them in.
      for n <- 1..3,
          do: occurrence!(actor.athanor_id, feed.id, DateTime.add(minutes_ago(0), n, :second))

      other = Arca.Test.Actor.in_athanor("ath_recent_other")
      Arca.Test.Actor.athanor!(other.athanor_id)
      theirs = due!(%{other | user_id: actor.user_id})
      occurrence!(other.athanor_id, theirs.id, minutes_ago(0))

      expected =
        (Enum.sort_by(tied, & &1.id, :desc) ++ Enum.take(older, 18)) |> Enum.map(& &1.id)

      assert {:ok, recent} = ScheduleOccurrences.recent(actor, limit: 20)
      assert Enum.map(recent, & &1.id) == expected
      assert {:ok, [_]} = ScheduleOccurrences.recent(actor, limit: 1)
    end

    test "an actor that names no athanor is refused before any read" do
      for athanor_id <- [nil, ""] do
        assert {:error, :no_athanor} =
                 ScheduleOccurrences.recent(
                   %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: athanor_id},
                   limit: 20
                 )
      end
    end

    test "a member whose slot was taken over reads nothing: :not_owner, not an empty answer",
         %{actor: actor} do
      slot = claimant!()
      schedule = due!(actor)
      occurrence!(actor.athanor_id, schedule.id, minutes_ago(1))
      assert {:ok, [_]} = ScheduleOccurrences.recent(actor, limit: 20)

      take_over!(slot)
      assert Arca.ControlPlane.held?(inst())
      assert {:error, :not_owner} = ScheduleOccurrences.recent(actor, limit: 20)
    end
  end

  describe "the claim's slot fence" do
    test "a schedule's and a feed's claim are refused :not_owner after a takeover, nothing moved",
         %{actor: actor} do
      slot = claimant!()
      feed = due_feed!(actor)
      schedule = due!(actor)
      before = for row <- [feed, schedule], do: CronSchedule.get_for_daemon(inst(), row.id)

      # A successor takes the slot over; this member's cached standing
      # still says it holds it, so only the claim's own check stands
      # between it and the row, whatever the row's kind.
      take_over!(slot)
      assert Arca.ControlPlane.held?(inst())

      for row <- [feed, schedule] do
        assert {:error, :not_owner} =
                 ScheduleOccurrences.claim(inst(), row, "boot-stale", cadence())

        assert {:ok, []} = ScheduleOccurrences.list(actor, row.id)
      end

      assert before ==
               for(row <- [feed, schedule], do: CronSchedule.get_for_daemon(inst(), row.id))
    end

    test "a schedule and a feed are claimed while the member holds its slot", %{actor: actor} do
      %{owner: owner} = claimant!()

      for row <- [due_feed!(actor), due!(actor)] do
        advanced_to = next_occurrence()

        assert {:ok, %{state: "claimed", claimed_by: ^owner}} =
                 ScheduleOccurrences.claim(inst(), row, owner, cadence(advanced_to))

        assert DateTime.compare(cursor!(row.id), advanced_to) == :eq
        assert :held = ScheduleOccurrences.claim(inst(), row, owner, cadence())
      end
    end

    test "a recoverer of an ended opening takes nothing over", %{actor: actor} do
      %{owner: owner} = claimant!()
      ended = Prima.Instance.new_activation()
      {:ok, occurrence} = ScheduleOccurrences.claim(inst(), due!(actor), owner, cadence())

      assert {:error, :not_owner} =
               ScheduleOccurrences.recover(actor, occurrence.id, owner, ended)

      assert {:ok, %{claimed_by: ^owner}} = ScheduleOccurrences.get(actor, occurrence.id)
    end

    test "a claimant of an ended opening is refused in the claim's transaction, nothing moved",
         %{actor: actor} do
      claimant!()
      ended = Prima.Instance.new_activation()

      for row <- [due_feed!(actor), due!(actor)] do
        before = CronSchedule.get_for_daemon(inst(), row.id)

        assert {:error, :not_owner} = ScheduleOccurrences.claim(inst(), row, ended, cadence())
        assert {:ok, []} = ScheduleOccurrences.list(actor, row.id)
        assert CronSchedule.get_for_daemon(inst(), row.id) == before
      end
    end
  end

  describe "missed runs" do
    # An hourly expression whose times sit half an hour off the database's
    # clock: the last missed time is half an hour ago and the next one
    # half an hour ahead, whenever the case runs.
    defp hourly do
      anchor = DateTime.add(now(), 1_800, :second)

      fn instant ->
        steps = Integer.floor_div(DateTime.diff(instant, anchor, :microsecond), 3_600_000_000) + 1
        {:ok, DateTime.add(anchor, steps * 3_600, :second)}
      end
    end

    defp policy(next_after), do: %{next_after: next_after, missed_bound_ms: 35_000}

    # A schedule of `attrs` whose cursor is `hours_back` of `next_after`'s
    # times behind the database's clock.
    defp missed!(actor, next_after, hours_back, attrs) do
      {:ok, last} = next_after.(DateTime.add(now(), -3_600, :second))
      cursor = DateTime.add(last, -(hours_back - 1) * 3_600, :second)
      schedule = due!(actor, attrs)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: cursor]
        )

      %{schedule | next_run_at: cursor}
    end

    # A statement the adapter refuses with the limit's CHECK, in its own
    # savepoint so the case's transaction goes on: each adapter raises its
    # own error, naming the constraint.
    defp refused_by_check!(statement) do
      answer =
        Arca.Repo.transaction(fn ->
          try do
            statement.()
          rescue
            e -> Arca.Repo.rollback(Exception.message(e))
          end
        end)

      assert {:error, message} = answer, "the statement was not refused"
      assert message =~ "cron_schedules_catch_up_limit_declared"
    end

    defp row!(id) do
      {:ok, row} = CronSchedule.get_for_daemon(inst(), id)
      row
    end

    defp fired(actor, schedule) do
      {:ok, rows} = ScheduleOccurrences.list(actor, schedule.id)
      rows |> Enum.map(& &1.scheduled_for) |> Enum.sort(DateTime)
    end

    test "under skip a missed time fires nothing, and the cursor moves to the first time not missed",
         %{actor: actor} do
      next_after = hourly()
      schedule = missed!(actor, next_after, 10, %{})
      assert row!(schedule.id).missed_runs == "skip"

      assert :skipped = ScheduleOccurrences.claim(inst(), schedule, "node-a", policy(next_after))
      assert fired(actor, schedule) == []

      row = row!(schedule.id)
      assert {row.catch_up_until, row.catch_up_left} == {nil, 0}
      assert DateTime.compare(row.next_run_at, now()) == :gt
      assert DateTime.diff(row.next_run_at, now(), :second) in 1_700..1_800
    end

    test "under catch_up the episode fires the limit's oldest missed times, one per claim, and closes",
         %{actor: actor} do
      next_after = hourly()
      # `allow`, so the claims these cases leave open hold nothing back.
      schedule =
        missed!(actor, next_after, 10, %{
          concurrency: "allow",
          missed_runs: "catch_up",
          catch_up_limit: 3
        })

      first = schedule.next_run_at

      for n <- 1..3 do
        row = row!(schedule.id)

        assert {:ok, %{scheduled_for: due_for}} =
                 ScheduleOccurrences.claim(inst(), row, "node-a", policy(next_after))

        assert DateTime.compare(due_for, DateTime.add(first, (n - 1) * 3_600, :second)) == :eq

        # The episode is on the row, so whoever claims next resumes it.
        after_claim = row!(schedule.id)

        if n < 3 do
          assert after_claim.catch_up_left == 3 - n
          assert %DateTime{} = after_claim.catch_up_until

          assert DateTime.compare(after_claim.next_run_at, DateTime.add(due_for, 3_600, :second)) ==
                   :eq
        else
          assert {after_claim.catch_up_until, after_claim.catch_up_left} == {nil, 0}
          assert DateTime.compare(after_claim.next_run_at, now()) == :gt
        end
      end

      # Ticks after the episode find nothing due.
      for _ <- 1..3,
          do:
            assert(
              :held =
                ScheduleOccurrences.claim(inst(), row!(schedule.id), "node-a", policy(next_after))
            )

      assert length(fired(actor, schedule)) == 3
    end

    test "a due time within the bound is an ordinary occurrence under either policy, and the cursor moves to the time after it",
         %{actor: actor} do
      next_after = hourly()

      for attrs <- [%{}, %{missed_runs: "catch_up", catch_up_limit: 2}], late <- [0, 20, 34] do
        schedule = due!(actor, attrs)
        due_for = DateTime.add(now(), -late, :second)

        {1, _} =
          Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
            set: [next_run_at: due_for]
          )

        assert {:ok, %{scheduled_for: ^due_for}} =
                 ScheduleOccurrences.claim(
                   inst(),
                   %{schedule | next_run_at: due_for},
                   "node-a",
                   policy(next_after)
                 )

        row = row!(schedule.id)
        assert {:ok, row.next_run_at} == next_after.(due_for)
        assert {row.catch_up_until, row.catch_up_left} == {nil, 0}
      end
    end

    test "a forbid schedule held back by an open occurrence keeps its episode where it was",
         %{actor: actor} do
      next_after = hourly()
      schedule = missed!(actor, next_after, 5, %{missed_runs: "catch_up", catch_up_limit: 4})
      {:ok, _first} = ScheduleOccurrences.claim(inst(), schedule, "node-a", policy(next_after))
      before = row!(schedule.id)

      assert :overlapping =
               ScheduleOccurrences.claim(inst(), before, "node-a", policy(next_after))

      assert Map.take(row!(schedule.id), [:next_run_at, :catch_up_until, :catch_up_left]) ==
               Map.take(before, [:next_run_at, :catch_up_until, :catch_up_left])
    end

    test "a cursor set back to a time that already fired moves past it and fires nothing again",
         %{actor: actor} do
      next_after = hourly()
      schedule = due!(actor)
      due_for = DateTime.add(now(), -1, :second)

      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: due_for]
        )

      {:ok, %{scheduled_for: fired_at}} =
        ScheduleOccurrences.claim(inst(), row!(schedule.id), "node-a", policy(next_after))

      # What a write computed on a clock set back leaves: the cursor names
      # the time just fired.
      {1, _} =
        Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
          set: [next_run_at: fired_at]
        )

      assert :held =
               ScheduleOccurrences.claim(inst(), row!(schedule.id), "node-b", policy(next_after))

      assert fired(actor, schedule) == [fired_at]
      assert DateTime.compare(row!(schedule.id).next_run_at, fired_at) == :gt
    end

    test "the table refuses a catch_up without a limit of 1 to 24, and a skip with one, on this adapter",
         %{actor: actor} do
      schedule = due!(actor)

      for {policy, limit} <- [{"catch_up", nil}, {"catch_up", 0}, {"catch_up", 25}, {"skip", 3}] do
        refused_by_check!(fn ->
          Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
            set: [missed_runs: policy, catch_up_limit: limit]
          )
        end)
      end

      for {policy, limit} <- [{"catch_up", nil}, {"catch_up", 0}] do
        row = %{
          id: "sched_check_#{System.unique_integer([:positive])}",
          kind: "schedule",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          name: "check-#{System.unique_integer([:positive])}",
          cron_expression: "0 * * * *",
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          status: "active",
          concurrency: "forbid",
          missed_runs: policy,
          catch_up_limit: limit,
          catch_up_left: 0,
          run_count: 0,
          error_count: 0,
          feed_fire_seq: 0,
          feed_result_seq: 0,
          created_at: now(),
          updated_at: now()
        }

        refused_by_check!(fn -> Arca.Repo.insert_all(ScheduleRow, [row]) end)
      end

      # The changeset reads the refusal back as a field error.
      assert {:error, {:validation, %{catch_up_limit: [_ | _]}}} =
               CronSchedule.update(actor, schedule.id, %{
                 missed_runs: "catch_up",
                 catch_up_limit: 0
               })

      assert {:error, {:validation, %{catch_up_limit: [_ | _]}}} =
               CronSchedule.update(actor, schedule.id, %{
                 missed_runs: "catch_up",
                 catch_up_limit: 25
               })
    end
  end

  describe "a pause or a delete around admission" do
    # The admission a scheduled root's start takes, for the occurrence
    # this boot claimed.
    defp admit(actor, schedule, occurrence, id) do
      Arca.Execution.admit(
        inst(),
        %{
          id: id,
          reference: "r:local.test:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          schedule_id: schedule.id,
          origin: :schedule
        },
        occurrence_id: occurrence.id,
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )
    end

    defp claimed!(actor, attrs \\ %{}) do
      schedule = due!(actor, attrs)

      {:ok, occurrence} =
        ScheduleOccurrences.claim(inst(), schedule, Arca.Test.SuiteBoot.activation(), cadence())

      {schedule, occurrence}
    end

    defp pause(actor, schedule), do: CronSchedule.update(actor, schedule.id, %{status: "paused"})
    defp resume(actor, schedule), do: CronSchedule.update(actor, schedule.id, %{status: "active"})

    @doc false
    # Runs `act` once, in the admitting process, right after admission's
    # one write that starts the occurrence and before admission commits.
    def after_start(_event, _measurements, metadata, %{test: test, act: act}) do
      with true <- self() == test,
           :armed <- Process.get(:t6_admission),
           "schedule_occurrences" <- metadata[:source],
           true <- String.starts_with?(metadata[:query] || "", "UPDATE") do
        Process.put(:t6_admission, :fired)
        act.()
      end

      :ok
    end

    defp after_start!(act) do
      handler = "t6-admission-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.after_start/4, %{
          test: self(),
          act: act
        })

      on_exit(fn -> :telemetry.detach(handler) end)
      Process.put(:t6_admission, :armed)
    end

    for {stop, said} <- [pause: "paused", delete: "deleted"] do
      test "a #{stop} committed before admission ends the claim, saying why, and admission starts nothing",
           %{actor: actor} do
        {schedule, occurrence} = claimed!(actor)

        {:ok, _} =
          case unquote(stop) do
            :pause -> pause(actor, schedule)
            :delete -> CronSchedule.soft_delete(actor, schedule.id)
          end

        assert {:ok, %{state: "failed", execution_id: nil, ended_at: %DateTime{}}} =
                 ScheduleOccurrences.get(actor, occurrence.id)

        assert {:ok, %{last_error: "Last run did not start: the schedule is #{unquote(said)}"}} =
                 CronSchedule.get(actor, schedule.id)

        assert {:error, :occurrence_not_claimed} = admit(actor, schedule, occurrence, "exec_late")
        assert Arca.Repo.get(Arca.Schemas.Execution, "exec_late") == nil
      end

      test "a #{stop} committed once admission started the occurrence leaves it to its run",
           %{actor: actor} do
        {schedule, occurrence} = claimed!(actor)

        stop = fn ->
          {:ok, _} =
            case unquote(stop) do
              :pause -> pause(actor, schedule)
              :delete -> CronSchedule.soft_delete(actor, schedule.id)
            end
        end

        after_start!(stop)

        assert {:ok, %{execution: %{id: "exec_won"}}} =
                 admit(actor, schedule, occurrence, "exec_won")

        assert Process.get(:t6_admission) == :fired

        assert {:ok, %{state: "started", execution_id: "exec_won"}} =
                 ScheduleOccurrences.get(actor, occurrence.id)

        assert {:ok, %{status: unquote(said), last_error: nil}} =
                 CronSchedule.get(actor, schedule.id)

        # And after admission committed, the same.
        {other, started} = claimed!(actor)
        assert {:ok, _} = admit(actor, other, started, "exec_after")
        {:ok, _} = pause(actor, other)

        assert {:ok, %{state: "started", execution_id: "exec_after"}} =
                 ScheduleOccurrences.get(actor, started.id)
      end
    end

    test "a pause then a resume before admission revives nothing: the old fire never starts",
         %{actor: actor} do
      {schedule, occurrence} = claimed!(actor)
      {:ok, _} = pause(actor, schedule)
      {:ok, _} = resume(actor, schedule)

      assert {:error, :occurrence_not_claimed} = admit(actor, schedule, occurrence, "exec_old")
      assert Arca.Repo.get(Arca.Schemas.Execution, "exec_old") == nil
      assert {:ok, %{state: "failed"}} = ScheduleOccurrences.get(actor, occurrence.id)
    end

    test "a once schedule's fire a pause ended gets its time back as the cursor; a recurring one's cursor stays",
         %{actor: actor} do
      {once, fired} = claimed!(actor, %{once: true})
      assert {:ok, %{next_run_at: nil}} = CronSchedule.get(actor, once.id)
      assert {:ok, %{next_run_at: back}} = pause(actor, once)
      assert back == fired.scheduled_for

      {recurring, _fired} = claimed!(actor)
      {:ok, %{next_run_at: cursor}} = CronSchedule.get(actor, recurring.id)
      assert {:ok, %{next_run_at: ^cursor}} = pause(actor, recurring)
    end

    test "the start's write and the stop's end each move only a claimed occurrence: exactly one does",
         %{actor: actor} do
      {schedule, occurrence} = claimed!(actor)
      assert [_due] = ScheduleOccurrences.end_unstarted!(actor, schedule.id)

      assert 0 =
               ScheduleOccurrences.start!(
                 actor,
                 occurrence.id,
                 Arca.Test.SuiteBoot.activation(),
                 "exec_x"
               )

      {schedule, occurrence} = claimed!(actor)

      assert 1 =
               ScheduleOccurrences.start!(
                 actor,
                 occurrence.id,
                 Arca.Test.SuiteBoot.activation(),
                 "exec_y"
               )

      assert [] = ScheduleOccurrences.end_unstarted!(actor, schedule.id)
      assert {:ok, %{state: "started"}} = ScheduleOccurrences.get(actor, occurrence.id)
    end
  end

  test "an execution admitted for an occurrence nobody claimed is refused", %{actor: actor} do
    schedule = due!(actor)
    {:ok, occurrence} = ScheduleOccurrences.claim(inst(), schedule, "node-a", cadence())
    assert 1 = ScheduleOccurrences.start!(actor, occurrence.id, "node-a", "exec_first")

    assert {:error, :occurrence_not_claimed} =
             Arca.Execution.admit(
               inst(),
               %{
                 id: "exec_second",
                 reference: "r:local.test:1.0.0",
                 user_id: actor.user_id,
                 athanor_id: actor.athanor_id,
                 function: "api#run",
                 schedule_id: schedule.id,
                 origin: :schedule
               },
               occurrence_id: occurrence.id,
               grant: Arca.Test.Actor.grant(actor.athanor_id),
               verify: &Arca.Test.Actor.admits/1
             )

    assert Arca.Repo.get(Arca.Schemas.Execution, "exec_second") == nil
  end
end

defmodule Arca.ScheduleOccurrencesTakeoverTest do
  @moduledoc """
  A stale member's writes to an occurrence, in the sequence that makes one
  stale with no clock drift and no edit to the lease row: the member's
  cached standing passes, its write waits, its lease runs out on the
  database's clock, a successor takes the slot through
  `Arca.ControlPlane.take_row/3`, and only then does the write go on.

  The writes run on connections of their own, outside the sandbox. The
  takeover commits first and the write runs while this member's cached
  standing still says it holds the slot: the divergence between the cache
  and the row. The member's cached standing is held throughout, so what
  refuses the write is the database. Each case works in an athanor of its
  own, whose rows it deletes when it ends.
  """

  # Writes the process-wide standing record and the claimant switch; each
  # case restores both.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ControlPlane, CronSchedule, ScheduleOccurrences}
  alias Arca.Schemas.{Lease, ScheduleOccurrence}
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Ecto.Adapters.SQL.Sandbox

  # Short enough to run out while the case waits; the setup is done under
  # a long lease, which the member then renews to this.
  @lease_ms 300

  setup do
    cached = ControlPlane.cached_state(inst())
    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    athanor = "ath_occ_fence_#{System.unique_integer([:positive])}"
    node = "node-occ-fence-#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(s in ScheduleRow, where: s.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor))
        Arca.Repo.delete_all(from(l in Lease, where: l.node == ^node))
      end)

      :ok = ControlPlane.restore_cached_state(inst(), cached)

      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    # A claimant runs, as a deployment's does, and this member holds its
    # slot under a lease long enough for the case's own setup.
    Application.put_env(:arca, :control_plane_claim_enabled, true)

    {:ok, slot} =
      unboxed(fn -> ControlPlane.take(inst(), node, 60_000) end)

    # The opening's checks have passed: it is the owner claims are made for.
    :ok = ControlPlane.declare_open(inst())

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor), slot: slot}
  end

  test "an ordinary schedule's claim after a takeover is refused :not_owner, with nothing moved",
       %{actor: actor, slot: slot} do
    schedule = unboxed(fn -> due!(actor) end)
    before = unboxed(fn -> CronSchedule.get_for_daemon(inst(), schedule.id) end)

    answer =
      stale_write(slot, fn ->
        ScheduleOccurrences.claim(inst(), schedule, slot.owner, cadence())
      end)

    assert answer == {:error, :not_owner}
    assert unboxed(fn -> CronSchedule.get_for_daemon(inst(), schedule.id) end) == before
    assert {:ok, []} = unboxed(fn -> ScheduleOccurrences.list(actor, schedule.id) end)
  end

  for writer <- [:finish, :settle_dead] do
    test "an old member's late #{writer}, after a successor took its slot and recovered and started the occurrence, is :not_owner",
         %{actor: actor, slot: slot} do
      schedule = unboxed(fn -> due!(actor) end)

      {:ok, occurrence} =
        unboxed(fn -> ScheduleOccurrences.claim(inst(), schedule, slot.owner, cadence()) end)

      successor = slot.node <> "#boot_b"

      # What the successor does once it holds the slot: it takes the
      # abandoned claim, and its execution's admission starts it. The
      # successor is another BEAM, whose slot this one does not hold, so
      # its take is put on the row as its own `recover/4` leaves it.
      recovered_and_started = fn ->
        {1, _} =
          Arca.Repo.update_all(from(o in ScheduleOccurrence, where: o.id == ^occurrence.id),
            set: [claimed_by: successor]
          )

        1 = ScheduleOccurrences.start!(actor, occurrence.id, successor, "exec_successor")
      end

      # The old member's late callback names its own claim and the
      # execution it minted for the run.
      answer =
        stale_write(
          slot,
          fn -> late(unquote(writer), actor, occurrence.id, slot.owner, "exec_old") end,
          recovered_and_started
        )

      # The slot is checked before the claimant and the execution are
      # compared: a member whose slot was taken over is refused for the
      # slot, whoever holds the occurrence now.
      assert answer == {:error, :not_owner}

      assert {:ok, %{state: "started", claimed_by: ^successor, execution_id: "exec_successor"}} =
               unboxed(fn -> ScheduleOccurrences.get(actor, occurrence.id) end)
    end
  end

  defp late(:finish, actor, id, claimed_by, execution_id),
    do: ScheduleOccurrences.finish(actor, id, claimed_by, execution_id, "failed")

  defp late(:settle_dead, actor, id, claimed_by, execution_id),
    do: ScheduleOccurrences.settle_dead(actor, id, claimed_by, execution_id)

  defp due!(actor) do
    {:ok, schedule} =
      CronSchedule.create(actor, %{
        user_id: actor.user_id,
        set_by: "person",
        athanor_id: actor.athanor_id,
        name: "occ-fence-#{System.unique_integer([:positive])}",
        cron_expression: "0 * * * *",
        reference: "r:local.test:1.0.0",
        resolved_reference: "r:local.test:1.0.0",
        cap: 1_000
      })

    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^schedule.id),
        set: [next_run_at: past]
      )

    %{schedule | next_run_at: past}
  end

  defp next_occurrence, do: DateTime.add(DateTime.utc_now(), 300, :second)

  # What the scheduler hands a claim: the expression's next time after an
  # instant (here one fixed time ahead), and a missed bound under which a
  # cursor these cases put a minute back is an ordinary due time.
  defp cadence(next \\ next_occurrence()),
    do: %{next_after: fn _instant -> {:ok, next} end, missed_bound_ms: :timer.hours(1)}

  # ---- the stale write ---------------------------------------------------------

  # The member's cached standing passes, `write` waits, the lease runs out
  # and a successor takes the slot, then `write` goes on: the takeover and
  # `then` commit first. Answers what `write` answered.
  defp stale_write(slot, write, then \\ fn -> :ok end) do
    slot = expiring!(slot)
    assert ControlPlane.held?(inst())
    taken_over!(slot)
    unboxed(then)
    unboxed(write)
  end

  # The member renews to a short lease, a write of its own, and its
  # cached standing is held whatever the lease then does.
  defp expiring!(slot) do
    {:ok, renewed} = unboxed(fn -> ControlPlane.renew(inst(), @lease_ms) end)
    assert renewed.generation == slot.generation
    hold_cached(renewed)
    renewed
  end

  defp hold_cached(slot) do
    ControlPlane.record_slot(inst(), slot)
    ControlPlane.record_generation(inst(), slot.generation)
    ControlPlane.record(inst(), {:held, 60_000})
  end

  # The lease runs out on the database's clock with no edit to its row, and a
  # successor, another activation, takes the slot over through the row's
  # own take (`take_row/3`, the transition `take/4` makes, recording nothing
  # in this opening's standing); this member's own standing is put back.
  defp taken_over!(slot) do
    await_expiry(slot.node)

    assert {:ok, %{generation: generation}} =
             unboxed(fn -> ControlPlane.take_row(slot.node, slot.node <> "#boot_b", 60_000) end)

    assert generation == slot.generation + 1
    hold_cached(slot)
  end

  defp await_expiry(node, tries \\ 500)
  defp await_expiry(_node, 0), do: flunk("the member's lease never ran out")

  defp await_expiry(node, tries) do
    expired? =
      unboxed(fn ->
        {:ok, %{lease_until: lease_until}} = ControlPlane.slot(inst())
        DateTime.compare(lease_until, Arca.ServerMetaStorage.now!()) != :gt
      end)

    unless expired? do
      # sleep-ok: poll interval of await_expiry's bounded wait (500 tries) for the member's lease
      # to run out
      Process.sleep(20)
      await_expiry(node, tries - 1)
    end
  end

  defp inst, do: Arca.Test.SuiteBoot.instance()

  # Outside the sandbox's owner: the run is on the suite's pool, bound to
  # the suite's CYFR in whichever process runs it.
  defp unboxed(fun) do
    {:ok, pool} = Arca.Instance.pool(inst())
    Sandbox.unboxed_run(pool, fn -> Arca.Instance.bind(inst(), fun) end)
  end
end
