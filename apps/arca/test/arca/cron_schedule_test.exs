# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CronScheduleTest do
  # Every case switches the claimant on and takes a slot through
  # `Arca.ControlPlane`, which writes the process-wide standing record and
  # the application environment; each case restores both.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ControlPlane
  alias Arca.CronSchedule

  @athanor Arca.Test.Actor.athanor_id()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    instance = Arca.Test.SuiteBoot.instance()
    cached = ControlPlane.cached_state(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      :ok = ControlPlane.restore_cached_state(instance, cached)

      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    # A claimant runs, as a deployment's does, and this member holds its
    # slot, whatever the build's own configuration says: every feed write
    # checks the slot live, and a case that loses it does so on purpose.
    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-feeds-#{System.unique_integer([:positive])}"
    {:ok, slot} = ControlPlane.take(instance, node, 60_000)

    actor = %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: @athanor,
      user_id: "test_user",
      authenticated: true,
      scope: :athanor,
      system: false
    }

    {:ok, actor: actor, slot: slot}
  end

  defp inst, do: Arca.Test.SuiteBoot.instance()

  defp valid_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        user_id: "test_user",
        athanor_id: @athanor,
        name: "test-schedule-#{:rand.uniform(100_000)}",
        cron_expression: "*/5 * * * *",
        reference: "r:local.test:1.0.0",
        resolved_reference: "r:local.test:1.0.0",
        cap: 1_000
      },
      overrides
    )
  end

  describe "create/2" do
    test "creates a schedule with valid attrs", %{actor: actor} do
      assert {:ok, schedule} = CronSchedule.create(actor, valid_attrs())
      assert schedule.user_id == "test_user"
      assert schedule.status == "active"
      assert schedule.run_count == 0
      assert schedule.error_count == 0
      assert String.starts_with?(schedule.id, "sched_")
    end

    test "a schedule holding a line for Aqua made by its person names no maker and no thread",
         %{actor: actor} do
      aqua = CronSchedule.aqua_line()

      assert {:ok, created} =
               CronSchedule.create(
                 actor,
                 valid_attrs(%{
                   reference: aqua,
                   resolved_reference: aqua,
                   input: Jason.encode!(%{"line" => "summarise"}),
                   by_person: true
                 })
               )

      assert {:ok, read} = CronSchedule.get(actor, created.id)

      for row <- [created, read] do
        assert %{reference: ^aqua, maker: nil, thread_id: nil, once: false} = row
      end
    end

    test "requires name", %{actor: actor} do
      assert {:error, _} = CronSchedule.create(actor, valid_attrs(%{name: nil}))
    end

    test "requires cron_expression", %{actor: actor} do
      assert {:error, _} = CronSchedule.create(actor, valid_attrs(%{cron_expression: nil}))
    end

    test "requires reference", %{actor: actor} do
      assert {:error, _} = CronSchedule.create(actor, valid_attrs(%{reference: nil}))
    end

    test "requires the resolved reference a fire runs, at create and at update", %{actor: actor} do
      assert {:error, {:validation, %{resolved_reference: _}}} =
               CronSchedule.create(actor, Map.delete(valid_attrs(), :resolved_reference))

      {:ok, schedule} = CronSchedule.create(actor, valid_attrs())

      assert {:error, {:validation, %{resolved_reference: _}}} =
               CronSchedule.update(actor, schedule.id, %{resolved_reference: nil})

      assert {:ok, %{resolved_reference: "r:local.test:1.0.0"}} =
               CronSchedule.get(actor, schedule.id)
    end

    test "refuses at the cap it is given, counting non-deleted schedules and no feed", %{
      actor: actor
    } do
      for i <- 1..3, do: {:ok, _} = feed!(actor, "f#{i}")
      {:ok, a} = CronSchedule.create(actor, valid_attrs(%{name: "a", cap: 2}))
      {:ok, b} = CronSchedule.create(actor, valid_attrs(%{name: "b", cap: 2}))

      # A paused schedule holds its place.
      {:ok, _} = CronSchedule.update(actor, b.id, %{status: "paused"})

      assert {:error, :schedule_cap} =
               CronSchedule.create(actor, valid_attrs(%{name: "c", cap: 2}))

      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 2}

      # A deleted one holds none.
      {:ok, _} = CronSchedule.soft_delete(actor, a.id)
      assert {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "c", cap: 2}))

      # A cap of 0 is no ceiling, as the operator's setting reads.
      assert {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "d", cap: 0}))
      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 3}
    end

    test "refuses a missing or malformed cap, writing nothing", %{actor: actor} do
      for attrs <- [
            Map.delete(valid_attrs(), :cap),
            valid_attrs(%{cap: -1}),
            valid_attrs(%{cap: "5"}),
            valid_attrs(%{cap: nil})
          ] do
        assert {:error, {:validation, %{cap: [_]}}} = CronSchedule.create(actor, attrs),
               inspect(Map.get(attrs, :cap))
      end

      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 0}
    end

    test "writes into the actor's athanor, whatever the attributes name", %{actor: actor} do
      assert {:ok, row} = CronSchedule.create(actor, valid_attrs(%{athanor_id: "ath_other"}))
      assert row.athanor_id == @athanor
    end

    test "refuses an actor with no athanor, and an athanor with no row", %{actor: actor} do
      assert {:error, :no_athanor} =
               CronSchedule.create(%{actor | athanor_id: nil}, valid_attrs())

      homeless = %{actor | athanor_id: "ath_cron_rowless_#{System.unique_integer([:positive])}"}
      assert {:error, :not_found} = CronSchedule.create(homeless, valid_attrs())
      assert Arca.Test.CronSlots.occupied(homeless, "schedule") == {:ok, 0}
    end
  end

  describe "get_by_id_or_name/2" do
    test "finds by name", %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "find-me"}))
      {:ok, found} = CronSchedule.get_by_id_or_name(actor, "find-me")
      assert found.id == schedule.id
    end

    test "finds by id", %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs())
      {:ok, found} = CronSchedule.get_by_id_or_name(actor, schedule.id)
      assert found.id == schedule.id
    end

    test "does not find deleted schedules", %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "deleted-one"}))
      CronSchedule.soft_delete(actor, schedule.id)

      assert CronSchedule.get_by_id_or_name(actor, "deleted-one") ==
               {:error, :not_found}
    end

    test "finds a fellow member's schedule in the same athanor (interchangeable)", %{actor: actor} do
      {:ok, created} =
        CronSchedule.create(actor, valid_attrs(%{name: "private", user_id: "other_user"}))

      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        athanor_id: @athanor,
        user_id: "test_user",
        authenticated: true,
        scope: :athanor,
        system: false
      }

      # Same athanor, different creator — visible.
      {:ok, found} = CronSchedule.get_by_id_or_name(actor, "private")
      assert found != nil
      assert found.id == created.id
    end
  end

  describe "a name that begins as an id does" do
    test "is refused at create and at rename, in words, so an id never names a second row",
         %{actor: actor} do
      said = ["may not begin with sched_ or feed_, as only an id does"]

      for name <- ["sched_" <> Prima.UUID7.generate(), "feed_rates"] do
        assert {:error, {:validation, %{name: ^said}}} =
                 CronSchedule.create(actor, valid_attrs(%{name: name}))
      end

      {:ok, gone} = CronSchedule.create(actor, valid_attrs())
      {:ok, _} = CronSchedule.soft_delete(actor, gone.id)

      # The deleted row's id cannot become another row's name.
      assert {:error, {:validation, %{name: ^said}}} =
               CronSchedule.create(actor, valid_attrs(%{name: gone.id}))

      {:ok, kept} = CronSchedule.create(actor, valid_attrs())

      assert {:error, {:validation, %{name: ^said}}} =
               CronSchedule.update(actor, kept.id, %{name: gone.id})

      assert {:error, :not_found} = CronSchedule.get_by_id_or_name(actor, gone.id)
      assert {:ok, %{name: name}} = CronSchedule.get(actor, kept.id)
      assert name == kept.name
    end
  end

  describe "a schedule whose reagent's news wakes its thread" do
    defp wakes(overrides \\ %{}),
      do: valid_attrs(Map.merge(%{wake: true, by_person: true, input: ~s({"n":1})}, overrides))

    # A run of the schedule as it now stands, or of `made`, that found `news`.
    defp found(actor, id, news, made \\ nil) do
      {:ok, now} = CronSchedule.get(actor, id)
      {:ok, call} = Jason.decode((made || now).input)
      run = Prima.UUID7.generate_id("exec")

      Arca.Repo.insert!(%Arca.Schemas.Execution{
        id: run,
        root_execution_id: run,
        reference: (made || now).resolved_reference,
        function: "api#run",
        input_hash: Arca.Execution.hash_input(call),
        user_id: actor.user_id,
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "completed"
      })

      {:ok, row} = CronSchedule.record_run(actor, id, run, news)
      {row.news, row.last_news}
    end

    # `text` told by a message whose acceptance `told!/2` is part of.
    defp tell(actor, id, text) do
      with {:ok, :ok} <-
             Arca.Repo.transaction(fn ->
               CronSchedule.told!(actor, %{schedule_id: id, text: text})
             end),
           do: :told
    end

    defp waiting(actor, id) do
      {:ok, rows} = CronSchedule.waiting_news(actor.instance)
      for %{id: ^id, news: news} <- rows, do: news
    end

    test "is made, and what wakes it changed, by its person alone", %{actor: actor} do
      assert {:error, :schedule_turns_by_person} =
               CronSchedule.create(actor, Map.delete(wakes(), :by_person))

      {:ok, plain} = CronSchedule.create(actor, valid_attrs())
      assert plain.wake == false

      assert {:error, :schedule_turns_by_person} =
               CronSchedule.update(actor, plain.id, %{wake: true})

      {:ok, row} = CronSchedule.create(actor, wakes())

      for change <- [
            %{wake: false},
            %{input: ~s({"n":2})},
            %{reference: "r:local.other:1.0.0"},
            %{cron_expression: "*/10 * * * *"},
            %{once: true}
          ] do
        assert {:error, :schedule_turns_by_person} ==
                 CronSchedule.update(actor, row.id, change),
               inspect(change)
      end

      # Its name and its pause start no turn.
      assert {:ok, _} = CronSchedule.update(actor, row.id, %{name: row.name <> "-b"})
      assert {:ok, _} = CronSchedule.update(actor, row.id, %{status: "paused"})

      assert {:ok, %{wake: false}} =
               CronSchedule.update(actor, row.id, %{wake: false}, by_person: true)
    end

    test "has the newest news waiting until it is told, and never the text last told",
         %{actor: actor} do
      {:ok, %{id: id}} = CronSchedule.create(actor, wakes())
      assert waiting(actor, id) == []

      assert found(actor, id, "green") == {"green", nil}
      assert tell(actor, id, "green") == :told
      assert found(actor, id, "green") == {nil, "green"}

      # Red was told nobody, and green is what its person was last told.
      assert found(actor, id, "red") == {"red", "green"}
      assert found(actor, id, nil) == {"red", "green"}
      assert waiting(actor, id) == ["red"]
      assert found(actor, id, "green") == {nil, "green"}
      assert waiting(actor, id) == []

      # A text replaced, or told already, is told by nobody.
      assert found(actor, id, "red") == {"red", "green"}
      assert found(actor, id, "amber") == {"amber", "green"}
      assert tell(actor, id, "red") == {:error, :news_moved}
      assert tell(%{actor | athanor_id: "ath_other"}, id, "amber") == {:error, :news_moved}
      assert tell(actor, id, "amber") == :told
      assert tell(actor, id, "amber") == {:error, :news_moved}
    end

    test "drops what waits with its wake, its call or itself, and finds it anew after",
         %{actor: actor} do
      by = [by_person: true]
      other = %{reference: "r:local.other:1.0.0", resolved_reference: "r:local.other:1.0.0"}

      for {change, last} <- [
            {&CronSchedule.update(actor, &1, %{wake: false}, by), "green"},
            {&CronSchedule.update(actor, &1, %{input: ~s({"n":2})}, by), nil},
            {&CronSchedule.update(actor, &1, other, by), nil},
            # The same name, resolved to another version.
            {&CronSchedule.update(actor, &1, %{resolved_reference: "r:local.test:2.0.0"}, by),
             nil},
            {&CronSchedule.soft_delete(actor, &1), "green"}
          ] do
        {:ok, %{id: id} = made} = CronSchedule.create(actor, wakes())
        found(actor, id, "green")
        tell(actor, id, "green")
        found(actor, id, "red")

        # Another name or time says nothing of what was found, nor does
        # another way to write the version and the input it runs.
        {:ok, _} = CronSchedule.update(actor, id, %{name: made.name <> "-b"})
        {:ok, _} = CronSchedule.update(actor, id, %{cron_expression: "*/10 * * * *"}, by)
        {:ok, _} = CronSchedule.update(actor, id, %{reference: "r:local.test"}, by)
        {:ok, _} = CronSchedule.update(actor, id, %{input: ~s({ "n": 1 })}, by)
        assert waiting(actor, id) == ["red"]
        assert {:ok, %{last_news: "green"}} = CronSchedule.get(actor, id)

        {:ok, _} = change.(id)

        assert {:ok, %{news: nil, last_news: ^last, status: status}} =
                 CronSchedule.get(actor, id)

        assert tell(actor, id, "red") == {:error, :news_moved}

        if status != "deleted" do
          {:ok, _} = CronSchedule.update(actor, id, %{wake: true}, by)
          assert {"red", ^last} = found(actor, id, "red")
        end
      end
    end

    test "is left nothing by a run of a call it no longer makes", %{actor: actor} do
      {:ok, made} = CronSchedule.create(actor, wakes())
      {:ok, _} = CronSchedule.update(actor, made.id, %{input: ~s({"n":2})}, by_person: true)
      assert found(actor, made.id, "red", made) == {nil, nil}
      assert found(actor, made.id, "red") == {"red", nil}
    end

    test "whose news was refused says so in one write, until it tells or stops waking",
         %{actor: actor} do
      {:ok, %{id: id}} = CronSchedule.create(actor, wakes())
      found(actor, id, "green")
      tell(actor, id, "green")
      found(actor, id, "red")
      assert {:error, :news_moved} = CronSchedule.news_refused(actor, id, "amber", "Archived.")

      assert {:ok, %{news: nil, last_news: "green", error_count: 1} = refused} =
               CronSchedule.news_refused(actor, id, "red", "Archived.")

      # No run failed, so none said anything.
      assert %{untold: "Archived.", last_error: nil} = refused

      # Refused by another sender too, it counts once.
      assert {:error, :news_moved} = CronSchedule.news_refused(actor, id, "red", "Archived.")

      # A run that finds nothing new leaves the reason said; one that finds
      # it again has it to tell, which ends the reason.
      found(actor, id, nil)

      assert {:ok, %{error_count: 1, untold: "Archived.", last_error: nil}} =
               CronSchedule.get(actor, id)

      # What a later run said stands beside it.
      {:ok, _} = CronSchedule.record_error(actor, id, "Offline.", nil)

      assert {:ok, %{untold: "Archived.", last_error: "Offline."}} =
               CronSchedule.get(actor, id)

      assert found(actor, id, "red") == {"red", "green"}
      assert tell(actor, id, "red") == :told
      assert {:ok, %{untold: nil}} = CronSchedule.get(actor, id)

      found(actor, id, "amber")
      {:ok, _} = CronSchedule.news_refused(actor, id, "amber", "Archived.")
      {:ok, off} = CronSchedule.update(actor, id, %{wake: false}, by_person: true)
      assert %{untold: nil, status: "active"} = off
    end
  end

  test "another time leaves every answer given for the schedule", %{actor: actor} do
    {:ok, %{id: id}} = CronSchedule.create(actor, valid_attrs())
    caller = "schedule:" <> id
    hour = DateTime.add(DateTime.utc_now(), 3600)

    for {line, caller, effect, until} <- [
          {"ask always", caller, "allow", nil},
          {"ask hour", caller, "deny", hour},
          {"ask next", Prima.Question.Caller.one_run(caller), "allow", nil}
        ] do
      {:ok, _} =
        Arca.Questions.put_standing(
          actor,
          %{
            publisher: "local",
            kind: "r",
            name: "test",
            line: line,
            declaration_digest: String.duplicate("a", 64),
            caller: caller,
            effect: effect,
            until: until
          },
          verify: fn -> :ok end
        )
    end

    {:ok, _} = CronSchedule.update(actor, id, %{cron_expression: "*/10 * * * *"})
    {:ok, rows} = Arca.Questions.standing(actor, actor.user_id, "local", "r", "test")
    assert Enum.map(rows, & &1.line) == ["ask always", "ask hour", "ask next"]
  end

  describe "update/4 against a definition" do
    test "writes while the row has the definition read, and refuses it once the definition moved",
         %{actor: actor} do
      {:ok, row} = CronSchedule.create(actor, valid_attrs())
      read = CronSchedule.definition(row)

      assert {:ok, renamed} =
               CronSchedule.update(actor, row.id, %{name: row.name <> "-a"}, definition: read)

      assert {:error, :schedule_changed} =
               CronSchedule.update(actor, row.id, %{name: row.name <> "-b"}, definition: read)

      assert {:ok, ^renamed} = CronSchedule.get(actor, row.id)

      for change <- [
            %{cron_expression: "*/10 * * * *"},
            %{reference: "r:local.other:1.0.0"},
            %{input: ~s({"n":2})},
            %{missed_runs: "catch_up", catch_up_limit: 2},
            %{wake: true}
          ] do
        {:ok, before} = CronSchedule.get(actor, row.id)
        {:ok, _} = CronSchedule.update(actor, row.id, change, by_person: true)
        {:ok, moved} = CronSchedule.get(actor, row.id)
        refute CronSchedule.definition(moved) == CronSchedule.definition(before), inspect(change)
      end
    end

    test "a fire, a recorded failure, the next run time, a pause and a resume leave it as read",
         %{actor: actor} do
      {:ok, row} = CronSchedule.create(actor, valid_attrs())
      read = CronSchedule.definition(row)

      {:ok, _} = CronSchedule.record_run(actor, row.id, "exec_1")
      {:ok, _} = CronSchedule.record_error(actor, row.id, "boom", nil)

      {:ok, _} =
        CronSchedule.update(actor, row.id, %{next_run_at: DateTime.add(DateTime.utc_now(), 60)})

      {:ok, _} = CronSchedule.update(actor, row.id, %{status: "paused"})
      {:ok, _} = CronSchedule.update(actor, row.id, %{status: "active"})

      {:ok, now} = CronSchedule.get(actor, row.id)
      assert CronSchedule.definition(now) == read

      assert {:ok, %{name: "still-mine"}} =
               CronSchedule.update(actor, row.id, %{name: "still-mine"}, definition: read)
    end

    test "a write that names no definition it read is refused and writes nothing",
         %{actor: actor} do
      {:ok, row} = CronSchedule.create(actor, valid_attrs())

      assert {:error, {:invalid_argument, said}} = CronSchedule.as_read(row, nil)
      assert said =~ "definition"

      assert {:error, {:invalid_argument, ^said}} =
               CronSchedule.update(actor, row.id, %{name: "unread"}, definition: nil)

      assert {:ok, %{name: name}} = CronSchedule.get(actor, row.id)
      assert name == row.name
    end
  end

  describe "list/2" do
    test "lists all non-deleted schedules in the athanor regardless of creator", %{actor: actor} do
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "s1"}))
      {:ok, s2} = CronSchedule.create(actor, valid_attrs(%{name: "s2"}))
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "other", user_id: "other_user"}))
      CronSchedule.soft_delete(actor, s2.id)

      {:ok, schedules} = CronSchedule.list(actor)
      names = Enum.map(schedules, & &1.name)

      assert length(schedules) == 2
      assert "s1" in names
      assert "other" in names
      refute "s2" in names
    end

    test "order: :next_run lists the active rows that will run, soonest first, before the limit",
         %{actor: actor} do
      at = fn seconds -> DateTime.add(DateTime.utc_now(), seconds, :second) end

      {:ok, soonest} =
        CronSchedule.create(actor, valid_attrs(%{name: "soonest", next_run_at: at.(60)}))

      {:ok, later} =
        CronSchedule.create(actor, valid_attrs(%{name: "later", next_run_at: at.(3_600)}))

      {:ok, paused} =
        CronSchedule.create(actor, valid_attrs(%{name: "paused", next_run_at: at.(30)}))

      {:ok, _} = CronSchedule.update(actor, paused.id, %{status: "paused"})

      {:ok, _} =
        CronSchedule.create(actor, valid_attrs(%{name: "newest", next_run_at: at.(7_200)}))

      assert {:ok, [first]} = CronSchedule.list(actor, order: :next_run, limit: 1)
      assert first.id == soonest.id

      assert {:ok, [_, second | _] = all} = CronSchedule.list(actor, order: :next_run)
      assert second.id == later.id
      refute Enum.any?(all, &(&1.id == paused.id))
    end
  end

  describe "active_schedules/0" do
    test "returns only active schedules", %{actor: actor} do
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "active1"}))
      {:ok, paused} = CronSchedule.create(actor, valid_attrs(%{name: "paused1"}))
      CronSchedule.update(actor, paused.id, %{status: "paused"})

      {:ok, active} = CronSchedule.active_schedules(inst())
      names = Enum.map(active, & &1.name)
      assert "active1" in names
      refute "paused1" in names
    end
  end

  describe "record_run/5" do
    test "increments run_count and sets last_run_at", %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs())

      assert {:ok, updated} =
               CronSchedule.record_run(actor, schedule.id, "exec_123")

      assert updated.run_count == 1
      assert updated.last_execution_id == "exec_123"
      assert updated.last_run_at != nil
    end
  end

  describe "record_error/4" do
    test "a failure keeps what it says and the run its occurrence records, and the next good run clears it",
         %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs())
      {:ok, ran} = CronSchedule.record_run(actor, schedule.id, "exec_ok")
      bad = occurrence!(actor, schedule, "exec_bad")
      said = "Last run failed: The upstream closed."

      assert {:ok, failed} = CronSchedule.record_error(actor, schedule.id, said, bad)

      assert %{failed | updated_at: ran.updated_at} ==
               %{ran | error_count: 1, last_error: said, last_execution_id: "exec_bad"}

      # A fire that failed before any run started names no run, never the
      # earlier one: an occurrence that records none, or no occurrence.
      for occurrence <- [occurrence!(actor, schedule, nil), nil] do
        assert {:ok,
                %{
                  last_error: "Last run did not start: Invalid JSON input",
                  last_execution_id: nil
                }} =
                 CronSchedule.record_error(
                   actor,
                   schedule.id,
                   "Last run did not start: Invalid JSON input",
                   occurrence
                 )
      end

      # The run is read under this schedule and athanor only: another
      # schedule's occurrence names none.
      {:ok, other} = CronSchedule.create(actor, valid_attrs(%{name: "other"}))
      foreign = occurrence!(actor, other, "exec_other")

      assert {:ok, %{error_count: 4, last_execution_id: nil}} =
               CronSchedule.record_error(actor, schedule.id, said, foreign)

      assert {:ok, %{run_count: 2, error_count: 4, last_error: nil, last_execution_id: "exec_2"}} =
               CronSchedule.record_run(actor, schedule.id, "exec_2")
    end
  end

  # An ended occurrence of `schedule` recording `execution_id` as its run,
  # each due at a time of its own (one occurrence per schedule and time).
  defp occurrence!(actor, schedule, execution_id) do
    n = System.unique_integer([:positive, :monotonic])
    id = "occ_" <> Integer.to_string(n)

    Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
      id: id,
      athanor_id: actor.athanor_id,
      schedule_id: schedule.id,
      scheduled_for: DateTime.add(DateTime.utc_now(), -n, :second),
      state: "failed",
      execution_id: execution_id,
      claimed_at: DateTime.utc_now()
    })

    id
  end

  describe "count_active/2" do
    test "counts non-deleted schedules", %{actor: actor} do
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "c1"}))
      {:ok, s2} = CronSchedule.create(actor, valid_attrs(%{name: "c2"}))
      CronSchedule.soft_delete(actor, s2.id)

      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 1}
    end

    test "counts one kind: a feed is not a schedule", %{actor: actor} do
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "c1"}))
      {:ok, _} = feed!(actor, "c1")
      {:ok, removed} = feed!(actor, "c2")
      {:ok, _} = CronSchedule.remove_feed(actor, removed.id)

      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 1}
      assert Arca.Test.CronSlots.occupied(actor, "feed") == {:ok, 1}
    end
  end

  describe "kinds" do
    test "create/2 always writes a schedule, whatever the attributes name", %{actor: actor} do
      {:ok, row} =
        CronSchedule.create(
          actor,
          valid_attrs(%{name: "not-a-feed", kind: "feed", feed_spec: "{}", feed_fire_seq: 9})
        )

      assert %{kind: "schedule", feed_spec: nil, feed_fire_seq: 0} = row
      assert {:error, :not_found} = CronSchedule.get_feed(actor, row.id)
    end

    test "a feed may share a schedule's name, and a kind-scoped read tells them apart", %{
      actor: actor
    } do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "btc"}))
      assert {:ok, feed} = feed!(actor, "btc")

      assert {:ok, %{id: id}} = CronSchedule.get_by_id_or_name(actor, "btc", kind: "schedule")
      assert id == schedule.id
      assert {:ok, %{id: id}} = CronSchedule.get_by_id_or_name(actor, "btc", kind: "feed")
      assert id == feed.id

      # A name both kinds hold names neither when no kind is asked; an id
      # names its row whatever its kind.
      assert {:error, :not_found} = CronSchedule.get_by_id_or_name(actor, "btc")
      assert {:ok, %{kind: "feed"}} = CronSchedule.get_by_id_or_name(actor, feed.id)

      assert {:error, :not_found} =
               CronSchedule.get_by_id_or_name(actor, feed.id, kind: "schedule")

      {:ok, schedules} = CronSchedule.list(actor, kind: "schedule")
      assert Enum.map(schedules, & &1.id) == [schedule.id]
      {:ok, both} = CronSchedule.list(actor)
      assert Enum.sort(Enum.map(both, & &1.id)) == Enum.sort([schedule.id, feed.id])

      # The scheduler fires both kinds.
      {:ok, active} = CronSchedule.active_schedules(inst())
      assert feed.id in Enum.map(active, & &1.id)
      assert schedule.id in Enum.map(active, & &1.id)
    end
  end

  describe "create_feed/2" do
    test "writes the binding's row, due at once", %{actor: actor} do
      before = Arca.ServerMetaStorage.now!()
      binding = feed_binding("btc")

      assert {:ok, row} = feed!(actor, binding)

      assert Prima.Feed.binding_id?(row.id)

      assert %{
               kind: "feed",
               status: "active",
               user_id: "test_user",
               athanor_id: @athanor,
               name: "btc",
               cron_expression: "*/5 * * * *",
               reference: "r:local.markets",
               resolved_reference: "r:local.markets:1.0.0",
               concurrency: "forbid",
               feed_fire_seq: 0,
               feed_result_seq: 0,
               feed_result: nil,
               feed_result_at: nil
             } = row

      assert {:ok, Prima.Feed.input(binding)} == Prima.Json.decode(row.input)
      assert {:ok, Prima.Feed.Binding.to_json(binding)} == Prima.Json.decode(row.feed_spec)
      refute DateTime.compare(row.next_run_at, before) == :lt
      refute DateTime.compare(row.next_run_at, Arca.ServerMetaStorage.now!()) == :gt
    end

    test "refuses a live feed's name, and a removed one's name binds again as a new id", %{
      actor: actor
    } do
      {:ok, first} = feed!(actor, "btc")
      assert {:error, :conflict} = feed!(actor, "btc")

      {:ok, _} = CronSchedule.remove_feed(actor, first.id)
      assert {:ok, again} = feed!(actor, "btc")
      refute again.id == first.id
    end

    test "refuses at the cap it is given, counting live feeds and no schedule", %{actor: actor} do
      for i <- 1..3, do: {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "s#{i}"}))
      {:ok, a} = feed!(actor, "a", 2)
      {:ok, _} = feed!(actor, "b", 2)

      assert {:error, :feed_cap} = feed!(actor, "c", 2)
      assert Arca.Test.CronSlots.occupied(actor, "feed") == {:ok, 2}

      {:ok, _} = CronSchedule.remove_feed(actor, a.id)
      assert {:ok, _} = feed!(actor, "c", 2)
      # A cap of 0 is no ceiling, as the operator's setting reads.
      assert {:ok, _} = feed!(actor, "d", 0)
    end

    test "refuses what it cannot write as a feed, before any row", %{actor: actor} do
      binding = feed_binding("btc")

      base = %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        cap: 10
      }

      assert {:error, {:validation, %{resolved_reference: _}}} =
               CronSchedule.create_feed(actor, %{base | resolved_reference: nil})

      assert {:error, {:validation, %{binding: _}}} =
               CronSchedule.create_feed(actor, %{
                 base
                 | binding: Prima.Feed.Binding.to_json(binding)
               })

      # A hand-built struct its grammar refuses is refused too, one that
      # cannot even be written back among them.
      assert {:error, {:validation, %{binding: _}}} =
               CronSchedule.create_feed(actor, %{base | binding: %{binding | interval_minutes: 7}})

      assert {:error, {:validation, %{binding: _}}} =
               CronSchedule.create_feed(actor, %{base | binding: %{binding | actions: :none}})

      assert {:error, {:validation, %{cap: _}}} =
               CronSchedule.create_feed(actor, %{base | cap: -1})

      assert {:error, {:validation, _}} = CronSchedule.create_feed(actor, %{binding: binding})
      assert Arca.Test.CronSlots.occupied(actor, "feed") == {:ok, 0}
    end

    test "refuses an actor with no athanor, and an athanor with no row", %{actor: actor} do
      assert {:error, :no_athanor} = feed!(%{actor | athanor_id: nil}, "btc")

      homeless = %{actor | athanor_id: "ath_feed_rowless_#{System.unique_integer([:positive])}"}
      assert {:error, :not_found} = feed!(homeless, "btc")
      assert CronSchedule.list_feeds(homeless) == {:ok, []}
    end
  end

  describe "a feed's seq and result" do
    test "a result is accepted only for a claimed seq above the accepted one", %{
      actor: actor,
      slot: slot
    } do
      {:ok, feed} = feed!(actor, "btc")

      assert {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)

      # The later-claimed result lands first; the earlier one is stale.
      assert {:ok, %{feed_result_seq: 2, feed_result: ~s({"price":2})} = row} =
               CronSchedule.accept_feed_result(actor, feed.id, 2, ~s({"price":2}), slot)

      assert %DateTime{} = row.feed_result_at
      assert {:error, :stale} = accept(actor, feed.id, 1, ~s({"price":1}), slot)
      assert {:error, :stale} = accept(actor, feed.id, 2, ~s({"price":3}), slot)

      # A seq nobody claimed writes nothing, so it can never make the next
      # claimed result stale.
      assert {:error, :unclaimed} = accept(actor, feed.id, 9, ~s({"price":9}), slot)
      assert {:ok, %{feed_result_seq: 2, feed_result: ~s({"price":2})}} = get_feed(actor, feed.id)

      assert {:ok, 3} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:ok, %{feed_result_seq: 3}} = accept(actor, feed.id, 3, ~s({"price":3}), slot)
      assert {:ok, %{feed_fire_seq: 3}} = get_feed(actor, feed.id)
    end

    test "a schedule's id, a removed feed and an absent id are not feeds", %{
      actor: actor,
      slot: slot
    } do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "btc"}))
      {:ok, removed} = feed!(actor, "gone")
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, removed.id)
      {:ok, _} = CronSchedule.remove_feed(actor, removed.id)

      for id <- [schedule.id, removed.id, Prima.UUID7.generate_id("feed")] do
        assert {:error, :not_found} = CronSchedule.get_feed(actor, id)
        assert {:error, :not_found} = CronSchedule.claim_feed_seq(actor, id)
        assert {:error, :not_found} = accept(actor, id, 1, "{}", slot)
        assert {:error, :not_found} = CronSchedule.remove_feed(actor, id)
      end

      assert {:ok, %{kind: "schedule", status: "active"}} = CronSchedule.get(actor, schedule.id)
      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "list_feeds/1 answers the live feeds by name, undecoded", %{actor: actor} do
      {:ok, _} = CronSchedule.create(actor, valid_attrs(%{name: "a-schedule"}))
      {:ok, _} = feed!(actor, "zeta")
      {:ok, _} = feed!(actor, "alpha")
      {:ok, removed} = feed!(actor, "mid")
      {:ok, _} = CronSchedule.remove_feed(actor, removed.id)

      assert {:ok, [%{name: "alpha", feed_spec: spec}, %{name: "zeta"}]} =
               CronSchedule.list_feeds(actor)

      assert is_binary(spec)
    end
  end

  describe "a deleted row" do
    test "is not updated or deleted again: each answers :not_found and writes nothing",
         %{actor: actor} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "gone"}))
      # The delete answers the row as it found it, live.
      assert {:ok, %{status: "active"}} = CronSchedule.soft_delete(actor, schedule.id)
      before = CronSchedule.get_for_daemon(inst(), schedule.id)
      assert {:ok, %{status: "deleted"}} = before

      assert {:error, :not_found} = CronSchedule.soft_delete(actor, schedule.id)

      for attrs <- [%{status: "paused"}, %{status: "active"}, %{name: "back"}] do
        assert {:error, :not_found} = CronSchedule.update(actor, schedule.id, attrs)
      end

      assert CronSchedule.get_for_daemon(inst(), schedule.id) == before
    end
  end

  describe "another athanor's actor" do
    test "naming a feed id reads, claims, accepts and removes nothing", %{
      actor: actor,
      slot: slot
    } do
      {:ok, feed} = feed!(actor, "btc")
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)
      foreign = %{actor | athanor_id: "ath_other", user_id: "other_user"}

      assert {:ok, []} = CronSchedule.list_feeds(foreign)
      assert {:error, :not_found} = CronSchedule.get_feed(foreign, feed.id)
      assert {:error, :not_found} = CronSchedule.claim_feed_seq(foreign, feed.id)
      assert {:error, :not_found} = accept(foreign, feed.id, 1, ~s({"price":1}), slot)
      assert {:error, :not_found} = CronSchedule.remove_feed(foreign, feed.id)

      assert {:ok, %{status: "active", feed_fire_seq: 1, feed_result_seq: 0, feed_result: nil}} =
               get_feed(actor, feed.id)
    end
  end

  describe "a member that lost its slot" do
    test "creates, claims, accepts and removes nothing", %{actor: actor, slot: slot} do
      {:ok, feed} = feed!(actor, "btc")
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)

      # A successor takes the slot over after this member read it; only
      # each write's own live check stands between the member and the row.
      take_over!(slot)
      assert Arca.ControlPlane.held?(inst())

      assert {:error, :not_owner} = feed!(actor, "eth")
      assert {:error, :not_owner} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert {:error, :not_owner} = accept(actor, feed.id, 1, ~s({"price":1}), slot)
      assert {:error, :not_owner} = CronSchedule.remove_feed(actor, feed.id)

      assert {:ok, [%{id: id, status: "active", feed_fire_seq: 1, feed_result: nil}]} =
               CronSchedule.list_feeds(actor)

      assert id == feed.id
    end

    test "reads no row through get_held/2, while a member holding its slot does",
         %{actor: actor, slot: slot} do
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "held"}))
      assert {:ok, %{id: id}} = CronSchedule.get_held(actor, schedule.id)
      assert id == schedule.id

      take_over!(slot)
      assert Arca.ControlPlane.held?(inst())
      assert {:error, :not_owner} = CronSchedule.get_held(actor, schedule.id)
    end

    test "creates no schedule", %{actor: actor, slot: slot} do
      take_over!(slot)

      assert {:error, :not_owner} = CronSchedule.create(actor, valid_attrs(%{name: "late"}))
      assert Arca.Test.CronSlots.occupied(actor, "schedule") == {:ok, 0}
    end

    # Every generic writer, one case each: a person's through a surface, an
    # uninstall's included, and the scheduler's run writers. Every row is
    # fenced, whatever its kind.
    for writer <- [:update, :soft_delete, :record_run, :record_error] do
      test "#{writer} writes no feed's row and no schedule's", %{actor: actor, slot: slot} do
        {:ok, feed} = feed!(actor, "btc")
        {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "btc"}))
        take_over!(slot)

        for id <- [feed.id, schedule.id] do
          before = CronSchedule.get_for_daemon(inst(), id)
          assert {:error, :not_owner} = write(unquote(writer), actor, id)
          assert CronSchedule.get_for_daemon(inst(), id) == before
        end
      end
    end

    test "every row is written by the generic writers while the slot holds", %{actor: actor} do
      {:ok, feed} = feed!(actor, "btc")
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "btc"}))

      for id <- [feed.id, schedule.id] do
        assert {:ok, %{run_count: 1, last_execution_id: "exec_1"}} =
                 CronSchedule.record_run(actor, id, "exec_1")

        assert {:ok, %{error_count: 1}} = CronSchedule.record_error(actor, id, "boom", nil)
        assert {:ok, %{status: "paused"}} = CronSchedule.update(actor, id, %{status: "paused"})
        assert {:ok, %{status: "paused"}} = CronSchedule.soft_delete(actor, id)
        assert {:ok, %{status: "deleted"}} = CronSchedule.get_for_daemon(inst(), id)
      end
    end
  end

  describe "check_feed_acceptance/4" do
    test "answers what an acceptance would for the slot and the seq, and writes nothing", %{
      actor: actor,
      slot: slot
    } do
      {:ok, feed} = feed!(actor, "btc")
      {:ok, schedule} = CronSchedule.create(actor, valid_attrs(%{name: "btc"}))
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, feed.id)
      {:ok, 2} = CronSchedule.claim_feed_seq(actor, feed.id)
      {:ok, _} = accept(actor, feed.id, 2, ~s({"price":2}), slot)
      before = CronSchedule.get_for_daemon(inst(), feed.id)

      assert {:error, :stale} = CronSchedule.check_feed_acceptance(actor, feed.id, 1, slot)
      assert {:error, :stale} = CronSchedule.check_feed_acceptance(actor, feed.id, 2, slot)
      assert {:error, :unclaimed} = CronSchedule.check_feed_acceptance(actor, feed.id, 3, slot)

      for id <- [schedule.id, Prima.UUID7.generate_id("feed")] do
        assert {:error, :not_found} = CronSchedule.check_feed_acceptance(actor, id, 1, slot)
      end

      foreign = %{actor | athanor_id: "ath_other"}
      assert {:error, :not_found} = CronSchedule.check_feed_acceptance(foreign, feed.id, 3, slot)

      assert {:error, :no_athanor} =
               CronSchedule.check_feed_acceptance(%{actor | athanor_id: nil}, feed.id, 3, slot)

      {:ok, 3} = CronSchedule.claim_feed_seq(actor, feed.id)
      assert :ok = CronSchedule.check_feed_acceptance(actor, feed.id, 3, slot)

      # The slot comes before the seq: a stale owner is answered as one,
      # whatever its seq.
      take_over!(slot)

      for seq <- [1, 3, 9] do
        assert {:error, :not_owner} =
                 CronSchedule.check_feed_acceptance(actor, feed.id, seq, slot)
      end

      # Nothing was written by any check.
      {:ok, unchanged} = CronSchedule.get_for_daemon(inst(), feed.id)
      assert {:ok, %{unchanged | feed_fire_seq: 2}} == before
    end
  end

  # ---- feed helpers ------------------------------------------------------------

  # One write of each generic writer.
  defp write(:update, actor, id), do: CronSchedule.update(actor, id, %{status: "paused"})
  defp write(:record_run, actor, id), do: CronSchedule.record_run(actor, id, "exec_1")
  defp write(:record_error, actor, id), do: CronSchedule.record_error(actor, id, "boom", nil)
  defp write(:soft_delete, actor, id), do: CronSchedule.soft_delete(actor, id)

  defp feed_binding(name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{"symbol" => "BTC"},
        "interval_minutes" => 5,
        "result_shape" => %{
          "type" => "object",
          "fields" => %{"price" => %{"type" => "number"}},
          "required" => ["price"]
        },
        "actions" => [%{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"}]
      })

    binding
  end

  defp feed!(actor, name_or_binding, cap \\ 10)

  defp feed!(actor, name, cap) when is_binary(name), do: feed!(actor, feed_binding(name), cap)

  defp feed!(actor, %Prima.Feed.Binding{} = binding, cap) do
    CronSchedule.create_feed(actor, %{
      binding: binding,
      resolved_reference: "r:local.markets:1.0.0",
      cap: cap
    })
  end

  # The slot is the one the case holds, read as a claimant reads it.
  defp accept(actor, id, seq, json, slot),
    do: CronSchedule.accept_feed_result(actor, id, seq, json, slot)

  defp get_feed(actor, id), do: CronSchedule.get_feed(actor, id)

  # A successor takes the case's slot over after this member read it.
  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(
        from(l in Arca.Schemas.Lease, where: l.node == ^node),
        set: [owner: node <> "#boot_b", generation: generation + 1]
      )

    :ok
  end
end

defmodule Arca.CronScheduleTakeoverTest do
  @moduledoc """
  A stale member's run writes to an ordinary schedule's row, in the
  sequence that makes one stale with no clock drift and no edit to the
  lease row: the member's cached standing passes, its lease runs out on
  the database's clock, a successor takes the slot through
  `Arca.ControlPlane.take_row/3`, and only then does the write go on.
  `record_run/3` and `record_error/4` check the member's slot in their own
  transaction, under the write lock, so the row's counters, `last_run_at`
  and `last_execution_id` do not move.

  The write runs on a connection of its own, outside the sandbox, while
  this member's cached standing still says it holds the slot: the
  divergence between the cache and the row. The case works in an athanor
  of its own, whose rows it deletes when it ends.
  """

  # Writes the process-wide standing record and the claimant switch; the
  # case restores both.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ControlPlane, CronSchedule}
  alias Arca.Schemas.Lease
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Ecto.Adapters.SQL.Sandbox

  # Short enough to run out while the case waits; the setup is done under
  # a long lease, which the member then renews to this.
  @lease_ms 300

  setup do
    cached = ControlPlane.cached_state(inst())
    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    athanor = "ath_cron_fence_#{System.unique_integer([:positive])}"
    node = "node-cron-fence-#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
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

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor), slot: slot}
  end

  for writer <- [:record_run, :record_error, :update, :soft_delete] do
    test "#{writer} on an ordinary schedule's row after ownership loss is refused :not_owner, the row unmoved",
         %{actor: actor, slot: slot} do
      schedule = unboxed(fn -> schedule!(actor) end)
      before = unboxed(fn -> CronSchedule.get_for_daemon(inst(), schedule.id) end)

      answer =
        stale_write(slot, fn ->
          write(unquote(writer), actor, schedule.id)
        end)

      assert answer == {:error, :not_owner}

      assert {:ok,
              %{
                run_count: 1,
                error_count: 1,
                last_error: "before",
                last_execution_id: nil
              } = row} = before

      assert {:ok, after_write} =
               unboxed(fn -> CronSchedule.get_for_daemon(inst(), schedule.id) end)

      assert after_write == row
    end
  end

  defp write(:record_run, actor, id), do: CronSchedule.record_run(actor, id, "exec_stale")

  defp write(:record_error, actor, id), do: CronSchedule.record_error(actor, id, "stale", nil)

  defp write(:update, actor, id), do: CronSchedule.update(actor, id, %{status: "paused"})
  defp write(:soft_delete, actor, id), do: CronSchedule.soft_delete(actor, id)

  # An ordinary schedule with one run and one error on record, so a stale
  # write would move every column it writes.
  defp schedule!(actor) do
    {:ok, schedule} =
      CronSchedule.create(actor, %{
        user_id: actor.user_id,
        athanor_id: actor.athanor_id,
        name: "cron-fence-#{System.unique_integer([:positive])}",
        cron_expression: "*/5 * * * *",
        reference: "r:local.test:1.0.0",
        resolved_reference: "r:local.test:1.0.0",
        cap: 1_000
      })

    {:ok, _} = CronSchedule.record_run(actor, schedule.id, "exec_before")
    {:ok, _} = CronSchedule.record_error(actor, schedule.id, "before", nil)
    schedule
  end

  # ---- the stale write ---------------------------------------------------------

  # The member's cached standing passes, the lease runs out and a
  # successor takes the slot, then `write` goes on. Answers what `write`
  # answered.
  defp stale_write(slot, write) do
    slot = expiring!(slot)
    assert ControlPlane.held?(inst())
    taken_over!(slot)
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

defmodule Arca.CronScheduleRaceTest do
  @moduledoc """
  Creates racing for an athanor's last schedule places, on connections of
  their own: inside the sandbox one shared connection would serialize
  them. The one write lock admits one transaction at a time, and they run
  as concurrent processes.
  The case works in an athanor of its own, whose rows it deletes when it
  ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CronSchedule
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Ecto.Adapters.SQL.Sandbox

  @cap 5
  @creates 12

  setup do
    athanor = "ath_cron_race_#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(s in ScheduleRow, where: s.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor))
      end)
    end)

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor)}
  end

  test "concurrent creates stop at the cap", %{actor: actor} do
    create = fn name ->
      Task.async(fn -> unboxed(fn -> create(actor, name, @cap) end) end)
    end

    answers =
      for(i <- 1..@creates, do: create.("race-#{i}")) |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == @cap
    assert Enum.count(answers, &(&1 == {:error, :schedule_cap})) == @creates - @cap

    assert @cap ==
             unboxed(fn ->
               Arca.Repo.aggregate(
                 from(s in ScheduleRow, where: s.athanor_id == ^actor.athanor_id),
                 :count
               )
             end)
  end

  defp create(actor, name, cap) do
    CronSchedule.create(actor, %{
      user_id: actor.user_id,
      name: name,
      cron_expression: "*/5 * * * *",
      reference: "r:local.test:1.0.0",
      resolved_reference: "r:local.test:1.0.0",
      cap: cap
    })
  end

  defp inst, do: Arca.Test.SuiteBoot.instance()

  # Outside the sandbox's owner: the run is on the suite's pool, bound to
  # the suite's CYFR in whichever process runs it.
  defp unboxed(fun) do
    {:ok, pool} = Arca.Instance.pool(inst())
    Sandbox.unboxed_run(pool, fn -> Arca.Instance.bind(inst(), fun) end)
  end
end
