# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.ProviderTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Opus.Schedules.Provider
  alias Sanctum.Context

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  # The call a reagent's schedule runs: its input (`Prima.Call`).
  @call %{"function" => "api#run", "args" => %{}}

  # How a refused input is told (`Opus.Schedules.Provider`).
  @call_input "A reagent's schedule takes its call as its input: " <>
                "{\"function\": name, \"args\": {…}}, its function a canonical name"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_cron_mcp_test_#{:rand.uniform(100_000)}")
    File.mkdir_p!(test_dir)
    prev_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_dir})

    ctx = Sanctum.TestContext.local()

    # Register the test reagent so existence checks pass
    Compendium.Registry.publish_bytes(
      ctx,
      @valid_wasm,
      %{
        name: "test",
        version: "1.0.0",
        description: "Test reagent for cron tests"
      },
      unit_files: Cyfr.Test.Guests.unit_files(:reagent)
    )

    on_exit(fn ->
      if prev_storage,
        do: Application.put_env(:arca, :test_storage, prev_storage),
        else: Application.delete_env(:arca, :test_storage)

      File.rm_rf!(test_dir)
    end)

    {:ok, ctx: ctx}
  end

  describe "who may schedule" do
    # A plain API key of the athanor, with no tools named: the tool reads
    # the key a schedule is set by (`Sanctum.ApiKey.admit_tool/2`).
    defp key(ctx) do
      _owner = Sanctum.TestContext.owner!()
      issuer = Sanctum.TestContext.issuer!(%{ctx | user_id: Arca.Test.Actor.owner_id()})

      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(issuer, %{name: "plain", scope: ["execute"]})

      {:ok, key} =
        Sanctum.Caller.establish(ctx.instance, {:api_key, raw}, client_ip: "127.0.0.1", via: :mcp)

      key
    end

    test "a plain key creates, changes and removes a reagent's schedule, and is refused a line " <>
           "for Aqua",
         %{ctx: ctx} do
      key = key(ctx)

      assert {:ok, %{schedule_id: id}} =
               Provider.handle("schedule", key, %{
                 "action" => "create",
                 "name" => "by-key",
                 "cron_expression" => "*/5 * * * *",
                 "reference" => "r:local.test:1.0.0",
                 "input" => @call
               })

      assert {:ok, %{cron_expression: "*/10 * * * *"}} =
               Provider.handle("schedule", key, %{
                 "action" => "update",
                 "schedule_id" => id,
                 "cron_expression" => "*/10 * * * *",
                 "definition" => read!(ctx, id)
               })

      assert {:ok, _deleted} =
               Provider.handle("schedule", key, %{"action" => "delete", "schedule_id" => id})

      assert Provider.handle("schedule", key, %{
               "action" => "create",
               "name" => "aqua-by-key",
               "cron_expression" => "*/5 * * * *",
               "reference" => "agent:local.aqua",
               "input" => %{"line" => "summarise"}
             }) == {:error, :schedule_turns_by_person}
    end
  end

  describe "the answer" do
    test "names no profile for a reagent's schedule", %{ctx: ctx} do
      {:ok, %{schedule_id: id} = created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "answer-profile",
          "cron_expression" => "*/5 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, got} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      assert {:ok, %{schedules: [%{schedule_id: ^id} = listed]}} =
               Provider.handle("schedule", ctx, %{"action" => "list"})

      for answer <- [created, got, listed], do: refute(Map.has_key?(answer, :profile_id))
    end

    test "names the definition an update is made against, and an update against an old one is refused",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "answer-definition",
          "cron_expression" => "*/5 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)
      assert read == Arca.CronSchedule.definition(row)

      update = fn args ->
        Provider.handle(
          "schedule",
          ctx,
          Map.merge(%{"action" => "update", "schedule_id" => id}, args)
        )
      end

      assert {:ok, %{name: "first", definition: now}} =
               update.(%{"name" => "first", "definition" => read})

      refute now == read

      assert {:error, :schedule_changed} =
               update.(%{"cron_expression" => "*/10 * * * *", "definition" => read})

      assert {:ok, %{name: "first", cron_expression: "*/5 * * * *"}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      # A stale definition is the answer before anything said of the
      # schedule as it now is: a line for Aqua given to a reagent's
      # schedule, or a reference that resolves to nothing.
      for stale <- [
            %{"input" => %{"line" => "x"}, "reference" => "agent:local.aqua"},
            %{"reference" => "r:local.nothing:9.9.9"},
            %{"cron_expression" => "not a time"}
          ] do
        assert {:error, :schedule_changed} = update.(Map.put(stale, "definition", read)),
               inspect(stale)
      end

      # Without one, an update is refused: it carries what it read.
      assert {:error, {:invalid_argument, _}} = update.(%{"cron_expression" => "*/10 * * * *"})
    end
  end

  describe "whose schedule it is, and its answers" do
    @plain %{"reference" => "r:local.test:1.0.0", "input" => @call}

    defp create_as(ctx, args) do
      Provider.handle(
        "schedule",
        ctx,
        Map.merge(
          %{
            "action" => "create",
            "name" => "watch-#{System.unique_integer([:positive])}",
            "cron_expression" => "*/5 * * * *"
          },
          args
        )
      )
    end

    defp update_as(ctx, person, id, args) do
      Provider.handle(
        "schedule",
        ctx,
        Map.merge(
          %{"action" => "update", "schedule_id" => id, "definition" => read!(person, id)},
          args
        )
      )
    end

    # A run of the schedule `id` that ended with `answer`, or failed with a
    # sentence, left waiting; the occurrence's id.
    defp ended!(ctx, id, answer) do
      actor = Sanctum.Context.actor(ctx)
      {:ok, row} = Arca.CronSchedule.get(actor, id)
      now = DateTime.utc_now()
      run = Prima.UUID7.generate_id("exec")

      Arca.Repo.insert!(%Arca.Schemas.Execution{
        id: run,
        root_execution_id: run,
        reference: row.resolved_reference,
        function: "api#run",
        input_hash: row.input |> Jason.decode!() |> Arca.Execution.hash_input(),
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        started_at: now,
        status: "completed"
      })

      occurrence =
        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: Prima.UUID7.generate_id("occ"),
          athanor_id: ctx.athanor_id,
          schedule_id: id,
          scheduled_for: now,
          claimed_at: now,
          ended_at: now,
          execution_id: run,
          state: "completed"
        })

      came_to =
        case answer do
          {:failed, _said} ->
            answer

          answer ->
            bytes = Jason.encode!(answer)
            {:ok, _} = Arca.ExecutionPayloads.put(actor, run, "result", bytes, "schedule")
            :answer
        end

      {:ok, :ok} =
        Arca.Repo.transaction(fn ->
          Arca.ScheduleOccurrences.awaits!(actor, occurrence, came_to)
        end)

      occurrence.id
    end

    defp answers(ctx, args \\ %{}) do
      {:ok, %{answers: answers}} =
        Provider.handle("schedule", ctx, Map.put(args, "action", "answers"))

      answers
    end

    test "is whoever's call made it, never an argument's, and no later writer's", %{ctx: ctx} do
      key = key(ctx)
      app = %{publisher: "local", name: "x", version: "1.0.0"}
      forged = Map.merge(@plain, %{"set_by" => "agent:aqua", "maker" => "planner"})

      for {writer, set_by} <- [
            {ctx, "person"},
            {Sanctum.TestContext.via(ctx, :mcp), "person"},
            {%{ctx | auth_method: :device, client_id: "dev_1"}, "person"},
            # A request of an app's frame, which the person approved.
            {%{ctx | frame_ref: app}, "tincture:local.x"},
            {key, "key:" <> key.api_key_id}
          ] do
        assert {:ok, %{set_by: ^set_by, maker: nil, quiet: false, schedule_id: id}} =
                 create_as(writer, forged)

        assert {:ok, %{set_by: ^set_by}} = update_as(ctx, ctx, id, %{"name" => "again-" <> id})
      end
    end

    test "keeps its answers to itself once quiet, which a line for Aqua cannot be", %{ctx: ctx} do
      assert {:ok, %{quiet: true}} = create_as(ctx, Map.put(@plain, "quiet", true))
      {:ok, %{schedule_id: id}} = create_as(ctx, @plain)
      ended!(ctx, id, "red")
      assert [_waiting] = answers(ctx)
      assert {:ok, %{quiet: true}} = update_as(ctx, ctx, id, %{"quiet" => true})
      assert answers(ctx) == []
      assert {:ok, %{quiet: false}} = update_as(ctx, ctx, id, %{"quiet" => false})

      line = %{"reference" => "agent:local.aqua", "input" => %{"line" => "look"}}

      assert {:error, %Prima.Refusal{class: :invalid_argument, reason: {_, "quiet", _}}} =
               create_as(ctx, Map.put(line, "quiet", true))

      {:ok, %{schedule_id: id}} = create_as(ctx, line)

      assert {:error, %Prima.Refusal{reason: {_, "quiet", _}}} =
               update_as(ctx, ctx, id, %{"quiet" => true})
    end

    test "that an agent set is its person's alone to change in what it runs, when and whether it is quiet",
         %{ctx: ctx} do
      key = key(ctx)
      page = %{ctx | auth_method: :tincture, frame: %{ref: "tincture:local.x"}}
      mcp = Sanctum.TestContext.via(ctx, :mcp)
      refused = {:error, :schedule_turns_by_person}

      {:ok, %{schedule_id: mine}} = create_as(ctx, @plain)
      {:ok, %{schedule_id: id}} = create_as(ctx, @plain)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.where(Arca.Schemas.CronSchedule, id: ^id),
          set: [set_by: "agent:aqua"]
        )

      changes = [
        %{"quiet" => true},
        %{"input" => %{"function" => "api#run", "args" => %{"n" => 1}}},
        %{"cron_expression" => "* * * * *"}
      ]

      for caller <- [key, page, mcp], change <- changes do
        assert update_as(caller, ctx, id, change) == refused, inspect(change)
        assert {:ok, _} = update_as(caller, ctx, mine, change)
      end

      assert {:ok, _} = update_as(key, ctx, id, %{"name" => "renamed-by-key"})
      for change <- changes, do: assert({:ok, _} = update_as(ctx, ctx, id, change))
    end

    test "lists its person what their schedules answered, whole, and closes one for them alone",
         %{ctx: ctx} do
      {:ok, %{schedule_id: a}} = create_as(ctx, Map.put(@plain, "name", "a"))
      {:ok, %{schedule_id: b}} = create_as(ctx, Map.put(@plain, "name", "b"))
      long = String.duplicate("é", 5_000)

      for {answer, ended, text} <- [
            {long, "answer", long},
            {%{"ok" => %{"n" => 1}}, "answer", ~s({\n  "n": 1\n})},
            {%{"err" => %{"message" => "No such repository"}}, "error", "No such repository"},
            {{:failed, "It timed out."}, "failed", "It timed out."}
          ] do
        id = ended!(ctx, a, answer)

        assert [
                 %{
                   answer_id: ^id,
                   schedule_id: ^a,
                   name: "a",
                   ended: ^ended,
                   text: ^text
                 }
               ] = answers(ctx)
      end

      other = ended!(ctx, b, "red")
      assert [%{answer_id: ^other}] = answers(ctx, %{"schedule_id" => b})
      assert [%{answer_id: id}, _b] = answers(ctx)

      close = fn ctx, id ->
        Provider.handle("schedule", ctx, %{"action" => "close_answer", "answer_id" => id})
      end

      somebody = %{ctx | user_id: "usr_somebody"}
      assert answers(somebody) == []
      assert {:error, {:not_found, "Answer", ^id}} = close.(somebody, id)
      assert {:ok, %{answer_id: ^id}} = close.(ctx, id)
      assert {:error, {:not_found, "Answer", ^id}} = close.(ctx, id)
      assert [%{answer_id: ^other}] = answers(ctx)

      # Neither is a key's to call, for its person or itself.
      key = key(ctx)

      for {operation, args} <- [
            {"schedule.answers", %{}},
            {"schedule.close_answer", %{"answer_id" => other}}
          ] do
        assert {:error, _refused} = PrismWeb.Ops.call_tool(key, operation, args)
      end

      assert [%{answer_id: ^other}] = answers(ctx)
    end
  end

  describe "missed runs" do
    defp create!(ctx, extra) do
      Provider.handle(
        "schedule",
        ctx,
        Map.merge(
          %{
            "action" => "create",
            "name" => "missed-#{System.unique_integer([:positive])}",
            "cron_expression" => "*/5 * * * *",
            "reference" => "r:local.test:1.0.0",
            "input" => @call
          },
          extra
        )
      )
    end

    test "a schedule skips missed times unless it declares a catch-up, and the policy is projected",
         %{ctx: ctx} do
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} = create!(ctx, %{})

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 3} = made} =
               create!(ctx, %{"missed_runs" => "catch_up", "catch_up_limit" => 3})

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 3}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => made.schedule_id
               })
    end

    test "catch_up refuses a NULL, absent, 0 or over-ceiling limit, and skip refuses any limit",
         %{ctx: ctx} do
      for extra <- [
            %{"missed_runs" => "catch_up"},
            %{"missed_runs" => "catch_up", "catch_up_limit" => nil},
            %{"missed_runs" => "catch_up", "catch_up_limit" => 0},
            %{"missed_runs" => "catch_up", "catch_up_limit" => -1},
            %{
              "missed_runs" => "catch_up",
              "catch_up_limit" => Opus.Schedules.Scheduler.max_catch_up() + 1
            },
            %{"missed_runs" => "skip", "catch_up_limit" => 2},
            %{"catch_up_limit" => 2}
          ] do
        assert {:error, {:invalid_argument, _}} = heard(create!(ctx, extra)), inspect(extra)
      end

      # A policy outside the declared two never reaches the handler.
      assert {:error, {:invalid_argument, "Field 'missed_runs' is not an allowed value"}} =
               cast(%{
                 "action" => "create",
                 "name" => "sometimes",
                 "cron_expression" => "*/5 * * * *",
                 "reference" => "r:local.test:1.0.0",
                 "input" => @call,
                 "missed_runs" => "sometimes"
               })

      {:ok, %{schedules: listed}} = Provider.handle("schedule", ctx, %{"action" => "list"})
      assert listed == []
    end

    test "an update sets, keeps and drops the policy, and refuses a NULL or 0 limit with the schedule standing",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} = create!(ctx, %{})

      update =
        &Provider.handle(
          "schedule",
          ctx,
          Map.merge(
            %{"action" => "update", "schedule_id" => id, "definition" => read!(ctx, id)},
            &1
          )
        )

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 2}} =
               update.(%{"missed_runs" => "catch_up", "catch_up_limit" => 2})

      # An update naming neither keeps both.
      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 2}} =
               update.(%{"name" => "renamed"})

      assert {:ok, %{catch_up_limit: 5}} = update.(%{"catch_up_limit" => 5})

      for extra <- [%{"catch_up_limit" => 0}, %{"catch_up_limit" => nil}] do
        assert {:error, {:invalid_argument, _}} = heard(update.(extra))
      end

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 5}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      # Back to skip, the limit goes with it.
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} =
               update.(%{"missed_runs" => "skip"})
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of schedule learns of no other from its
    # answers' words: no entry's or field's description names another
    # action.
    test "a view of one action names no other action in its answers' words" do
      [tool] = Provider.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> Jason.encode!()
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{ctx: ctx} do
      call = fn action, args ->
        Provider.handle("schedule", ctx, Map.put(args, "action", action))
      end

      held = &Prima.Test.Answers.assert_answer(Provider, "schedule", &1, &2, &3)

      created =
        held.(
          "create",
          "schedule",
          call.("create", %{
            "name" => "answers",
            "cron_expression" => "*/5 * * * *",
            "reference" => "r:local.test:1.0.0",
            "input" => @call
          })
        )

      id = created.schedule_id
      by_id = %{"schedule_id" => id}

      held.("get", "schedule", call.("get", by_id))

      # A second schedule, so a page of one has more after it.
      {:ok, _second} =
        call.("create", %{
          "name" => "answers-2",
          "cron_expression" => "*/5 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      held.("list", "page", call.("list", %{}))
      assert %{more: true, next_offset: 1} = held.("list", "page", call.("list", %{"limit" => 1}))

      held.(
        "update",
        "schedule",
        call.("update", %{
          "schedule_id" => id,
          "name" => "answers-renamed",
          "definition" => read!(ctx, id)
        })
      )

      held.("pause", "schedule", call.("pause", by_id))
      held.("resume", "schedule", call.("resume", by_id))
      held.("re_resolve", "schedule", call.("re_resolve", by_id))
      held.("delete", "receipt", call.("delete", by_id))
    end

    # A receipt reads only what its entry requires: handed a least answer
    # naming the schedule, the card shows the schedule.
    test "the receipts of create and delete read their least answers", %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "least-receipt",
          "cron_expression" => "*/5 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      [tool] = Provider.tools()

      for {action, entry, receipt} <- [
            {"create", "schedule", &Provider.described_create/3},
            {"delete", "receipt", &Provider.described_live/3}
          ] do
        op = Enum.find(tool.operations, &(&1.action == action))
        least = %{Prima.Operation.example_answer(op, entry, :least) | schedule_id: id}

        assert {:ok, %{details: %{"schedule" => "least-receipt"}, kept: %{schedule_id: ^id}}} =
                 receipt.(ctx, %{}, least)
      end
    end
  end

  describe "tools/0" do
    test "returns schedule tool definition" do
      tools = Provider.tools()
      assert length(tools) == 1
      assert hd(tools).name == "schedule"
    end

    # A cron expression is read in UTC, and the model writing one is told
    # so: a "Monday morning" set as 08:30 fired at 16:30 for a person in
    # GMT+8.
    test "the cron expression's argument says it is read in UTC" do
      [tool] = Provider.tools()

      described =
        for op <- tool.operations, arg <- op.args, arg.name == "cron_expression", do: op.action

      assert Enum.sort(described) == ["create", "update"]

      for op <- tool.operations, arg <- op.args, arg.name == "cron_expression" do
        assert arg.description =~ "read in UTC"
        assert arg.description =~ "A time of day a person names is in their own time zone"
      end
    end
  end

  describe "create action" do
    test "creates a schedule", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "test-create",
        "cron_expression" => "*/5 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      }

      assert {:ok, result} = Provider.handle("schedule", ctx, args)
      assert result.name == "test-create"
      assert result.cron_expression == "*/5 * * * *"
      assert result.status == "active"
      assert result.schedule_id != nil
    end

    test "creates with input", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "test-with-input",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => %{"function" => "api#run", "args" => %{"trap" => false}}
      }

      assert {:ok, result} = Provider.handle("schedule", ctx, args)
      assert result.input == %{"function" => "api#run", "args" => %{"trap" => false}}
    end

    test "rejects invalid cron expression", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "bad-cron",
        "cron_expression" => "bad",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      }

      assert {:error, {:invalid_argument, "Invalid cron" <> _}} =
               heard(Provider.handle("schedule", ctx, args))
    end

    test "rejects missing required fields", %{ctx: ctx} do
      args = %{"action" => "create", "name" => "no-ref"}

      assert {:error, {:invalid_argument, "Missing required" <> _}} =
               Provider.handle("schedule", ctx, args)
    end

    test "a name a live or paused schedule holds is refused as a conflict", %{ctx: ctx} do
      assert {:ok, first} = Provider.handle("schedule", ctx, schedule_args("taken"))

      assert {:error, {:conflict, "a live schedule is named taken"}} =
               heard(Provider.handle("schedule", ctx, schedule_args("taken")))

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "pause",
                 "schedule_id" => first.schedule_id
               })

      assert {:error, {:conflict, "a live schedule is named taken"}} =
               heard(Provider.handle("schedule", ctx, schedule_args("taken")))

      assert {:ok, 1} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "schedule")
    end

    test "refuses at the configured ceiling, naming it", %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_schedules_per_athanor", 3)

      for i <- 1..3 do
        assert {:ok, _} = Provider.handle("schedule", ctx, schedule_args("limit-test-#{i}"))
      end

      assert {:error, "Schedule limit reached (3 per athanor)"} =
               Provider.handle("schedule", ctx, schedule_args("limit-test-4"))

      assert {:ok, 3} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "schedule")
    end

    test "the ceiling is the operator's setting: 1,000 unset, and 0 removes it", %{ctx: ctx} do
      assert {:ok, %{default: 1_000}} =
               Cyfr.Platform.Settings.Roster.fetch("max_schedules_per_athanor")

      assert {:ok, 1_000} =
               Arca.PlatformSettings.effective(ctx.instance, "max_schedules_per_athanor")

      Cyfr.Test.Settings.put("max_schedules_per_athanor", 1)
      assert {:ok, _} = Provider.handle("schedule", ctx, schedule_args("ceiling-1"))

      assert {:error, "Schedule limit reached (1 per athanor)"} =
               Provider.handle("schedule", ctx, schedule_args("ceiling-2"))

      Cyfr.Test.Settings.put("max_schedules_per_athanor", 0)

      for i <- 2..3 do
        assert {:ok, _} = Provider.handle("schedule", ctx, schedule_args("ceiling-#{i}"))
      end

      assert {:ok, 3} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "schedule")
    end

    test "a ceiling the store cannot answer refuses the create", %{ctx: ctx} do
      Cyfr.Test.Settings.expire("max_schedules_per_athanor")
      Cyfr.Test.Settings.break_store!()

      assert {:error, {:unavailable, "Storage"}} =
               Provider.handle("schedule", ctx, schedule_args("unanswered"))
    end
  end

  describe "a reagent's call" do
    test "a create without a call, or with input that is not exactly one, is refused and writes no schedule",
         %{ctx: ctx} do
      inputs = [
        :none,
        %{"key" => "value"},
        %{"function" => "api#run"},
        %{"args" => %{}},
        %{"function" => "api#run", "args" => %{}, "extra" => true},
        %{"line" => "Good morning"}
      ]

      for {input, n} <- Enum.with_index(inputs) do
        name = "uncalled-#{n}"

        args =
          if input == :none,
            do: Map.delete(schedule_args(name), "input"),
            else: Map.put(schedule_args(name), "input", input)

        # A create names its input: the declaration refuses one with none.
        if input == :none,
          do: assert({:error, {:invalid_argument, "Missing required field: input"}} = cast(args)),
          else: assert({:ok, _} = cast(args))

        assert heard(Provider.handle("schedule", ctx, args)) ==
                 {:error, {:invalid_argument, @call_input}},
               inspect(input)

        assert {:error, :not_found} =
                 Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), name)
      end
    end

    test "a create whose call names its function by no canonical name is refused and writes no schedule",
         %{ctx: ctx} do
      sentence =
        "function must be a canonical function name: an interface's name, '#', then " <>
          "the function (e.g. 'api#fetch'), or a function's name alone"

      for {function, n} <- Enum.with_index(["api#read_text", "api#", 42]) do
        name = "misnamed-#{n}"
        args = Map.put(schedule_args(name), "input", %{"function" => function, "args" => %{}})

        assert heard(Provider.handle("schedule", ctx, args)) ==
                 {:error, {:invalid_argument, sentence}},
               inspect(function)

        assert {:error, :not_found} =
                 Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), name)
      end
    end

    test "a create, its request before anyone is asked, a new input, a new reagent and a newer " <>
           "version are each refused a function the reagent does not have",
         %{ctx: ctx} do
      publish = fn name, version, guest ->
        {:ok, _entry} =
          Compendium.Registry.publish_bytes(
            ctx,
            Cyfr.Test.Guests.wasm(guest),
            %{name: name, version: version, description: "A reagent"},
            unit_files: Cyfr.Test.Guests.unit_files(guest)
          )
      end

      publish.("echo", "1.0.0", :echo)
      nonsense = %{"function" => "api#nonsense", "args" => %{}}

      create = %{
        "action" => "create",
        "name" => "no-function",
        "cron_expression" => "*/5 * * * *",
        "reference" => "r:local.test",
        "input" => nonsense
      }

      refused = {:invalid_argument, "r:local.test:1.0.0 has no function api#nonsense"}
      assert heard(Provider.handle("schedule", ctx, create)) == {:error, refused}
      assert heard(Provider.described_create(ctx, create)) == {:error, refused}
      assert {:ok, %{schedules: []}} = Provider.handle("schedule", ctx, %{"action" => "list"})

      {:ok, %{schedule_id: id, definition: read} = made} =
        Provider.handle("schedule", ctx, %{create | "input" => @call})

      for {change, reason} <- [
            {%{"input" => nonsense}, refused},
            {%{"reference" => "r:local.echo"},
             {:invalid_argument, "r:local.echo:1.0.0 has no function api#run"}}
          ] do
        update =
          Map.merge(change, %{"action" => "update", "schedule_id" => id, "definition" => read})

        assert {change, heard(Provider.handle("schedule", ctx, update))} ==
                 {change, {:error, reason}}
      end

      # A newer version without the function the schedule calls.
      publish.("test", "1.1.0", :echo)

      assert Provider.handle("schedule", ctx, %{"action" => "re_resolve", "schedule_id" => id}) ==
               {:error, {:invalid_argument, "r:local.test:1.1.0 has no function api#run"}}

      assert {:ok, ^made} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})
    end

    test "a call is stored as given, and get reads it back as that call", %{ctx: ctx} do
      call = %{"function" => "api#run", "args" => %{"trap" => true}}

      {:ok, created} =
        Provider.handle("schedule", ctx, Map.put(schedule_args("called"), "input", call))

      assert created.input == call

      {:ok, read} =
        Provider.handle("schedule", ctx, %{
          "action" => "get",
          "schedule_id" => created.schedule_id
        })

      assert read.input == call

      {:ok, row} = Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), created.schedule_id)
      assert Prima.Call.decode(row.input) == {:ok, call}
    end

    test "an update that names its input null is refused, and the schedule keeps its call",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} = Provider.handle("schedule", ctx, schedule_args("kept-call"))

      update = %{
        "action" => "update",
        "schedule_id" => id,
        "input" => nil,
        "definition" => read!(ctx, id)
      }

      assert {:error, _} = cast(update)

      assert heard(Provider.handle("schedule", ctx, update)) ==
               {:error, {:invalid_argument, @call_input}}

      {:ok, read} = Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})
      assert read.input == @call
    end

    test "turning a line for Aqua into a reagent's schedule without a call is refused, and the line stands",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "a-line",
          "cron_expression" => "0 * * * *",
          "reference" => "agent:local.aqua",
          "input" => %{"line" => "Good morning"}
        })

      turn = %{
        "action" => "update",
        "schedule_id" => id,
        "reference" => "r:local.test:1.0.0",
        "definition" => read!(ctx, id)
      }

      assert Provider.handle("schedule", ctx, turn) == {:error, {:invalid_argument, @call_input}}

      {:ok, line} = Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})
      assert {line.reference, line.input} == {"agent:local.aqua", %{"line" => "Good morning"}}

      # Naming its call, the same update turns it.
      assert {:ok, turned} = Provider.handle("schedule", ctx, Map.put(turn, "input", @call))
      assert {turned.reference, turned.input} == {"r:local.test:1.0.0", @call}
    end
  end

  # A schedule is made or changed from inside a run only by a turn's own
  # call: one that names no turn is a reagent's, a key's run of one among
  # them, and is refused in its own class and sentence with nothing
  # written.
  describe "a call from inside a run that names no turn" do
    test "is a reagent's, which cannot make or change a schedule", %{ctx: ctx} do
      chain = %{ctx | plane: :guest, authenticated: true}

      assert {:error, :schedule_by_reagent} =
               refused = Provider.handle("schedule", chain, schedule_args("from-a-reagent"))

      assert Map.take(Prima.Refusal.classify(elem(refused, 1)), [:class, :message]) == %{
               class: :forbidden,
               message:
                 "A reagent cannot make or change a schedule; Aqua or one of its members " <>
                   "does, in its own turn"
             }

      assert {:ok, []} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx), kind: "schedule")
    end
  end

  describe "a member that lost its slot" do
    # Switches the claimant on and takes a slot through `Arca.ControlPlane`,
    # the suite's CYFR's cached standing and the application environment;
    # both are restored.
    setup %{ctx: ctx} do
      :ok = Cyfr.Test.Lease.keep!(ctx.instance)
      claim = Application.get_env(:arca, :control_plane_claim_enabled)

      on_exit(fn ->
        if is_nil(claim),
          do: Application.delete_env(:arca, :control_plane_claim_enabled),
          else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
      end)

      Application.put_env(:arca, :control_plane_claim_enabled, true)
      node = "node-schedules-#{System.unique_integer([:positive])}"
      {:ok, slot} = Arca.ControlPlane.take(ctx.instance, node, 60_000)
      :ok = Arca.ControlPlane.declare_open(ctx.instance)
      {:ok, slot: slot}
    end

    test "creates, changes and deletes no schedule, answered :not_owner",
         %{ctx: ctx, slot: slot} do
      {:ok, created} = Provider.handle("schedule", ctx, schedule_args("fenced"))
      id = created.schedule_id

      # A successor takes the slot over after this member read it.
      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(l in Arca.Schemas.Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1]
        )

      before = Arca.CronSchedule.get_for_daemon(ctx.instance, id)

      assert {:error, :not_owner} =
               Provider.handle("schedule", ctx, schedule_args("fenced-again"))

      for action <- [
            %{
              "action" => "update",
              "schedule_id" => id,
              "cron_expression" => "*/5 * * * *",
              "definition" => read!(ctx, id)
            },
            %{"action" => "pause", "schedule_id" => id},
            %{"action" => "resume", "schedule_id" => id},
            %{"action" => "delete", "schedule_id" => id}
          ] do
        assert {:error, :not_owner} = Provider.handle("schedule", ctx, action), inspect(action)
      end

      assert Arca.CronSchedule.get_for_daemon(ctx.instance, id) == before
      assert {:ok, 1} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "schedule")
    end
  end

  describe "list action" do
    test "lists user schedules", %{ctx: ctx} do
      Provider.handle("schedule", ctx, %{
        "action" => "create",
        "name" => "list-test",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      })

      assert {:ok, result} = Provider.handle("schedule", ctx, %{"action" => "list"})
      assert result.more == false
      assert [_ | _] = result.schedules
    end
  end

  describe "get action" do
    test "gets schedule by id", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "get-test",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, result} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => created.schedule_id
               })

      assert result.name == "get-test"
    end

    test "gets schedule by name", %{ctx: ctx} do
      Provider.handle("schedule", ctx, %{
        "action" => "create",
        "name" => "get-by-name",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      })

      assert {:ok, result} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => "get-by-name"
               })

      assert result.name == "get-by-name"
    end

    test "returns error for missing schedule", %{ctx: ctx} do
      assert {:error, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => "nonexistent"
               })
    end
  end

  describe "pause/resume actions" do
    test "pauses and resumes schedule", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "pause-test",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, paused} =
               Provider.handle("schedule", ctx, %{
                 "action" => "pause",
                 "schedule_id" => created.schedule_id
               })

      assert paused.status == "paused"

      # A paused schedule shows no next run, though its cursor is kept for
      # the resume.
      assert is_binary(created.next_run_at)
      assert paused.next_run_at == nil

      assert {:ok, %{next_run_at: nil}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => created.schedule_id
               })

      assert {:ok, resumed} =
               Provider.handle("schedule", ctx, %{
                 "action" => "resume",
                 "schedule_id" => created.schedule_id
               })

      assert resumed.status == "active"
      assert is_binary(resumed.next_run_at)
    end

    test "a paused schedule still occupies its cap slot", %{ctx: ctx} do
      # The cap counts every non-deleted row, so pause → create-another
      # cannot mint a seat past it — and resume therefore needs no cap check.
      Cyfr.Test.Settings.put("max_schedules_per_athanor", 3)

      {:ok, first} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "cap-pause-0",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      for i <- 1..2 do
        assert {:ok, _} =
                 Provider.handle("schedule", ctx, %{
                   "action" => "create",
                   "name" => "cap-pause-#{i}",
                   "cron_expression" => "0 * * * *",
                   "reference" => "r:local.test:1.0.0",
                   "input" => @call
                 })
      end

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "pause",
                 "schedule_id" => first.schedule_id
               })

      assert {:error, msg} =
               Provider.handle("schedule", ctx, %{
                 "action" => "create",
                 "name" => "cap-pause-3",
                 "cron_expression" => "0 * * * *",
                 "reference" => "r:local.test:1.0.0",
                 "input" => @call
               })

      assert msg =~ "limit reached"

      # And the paused seat resumes cleanly at the cap.
      assert {:ok, resumed} =
               Provider.handle("schedule", ctx, %{
                 "action" => "resume",
                 "schedule_id" => first.schedule_id
               })

      assert resumed.status == "active"
    end
  end

  describe "a schedule set for one time" do
    defp once!(ctx, at, extra \\ %{}) do
      Provider.handle(
        "schedule",
        ctx,
        Map.merge(
          %{
            "action" => "create",
            "name" => "once-#{System.unique_integer([:positive])}",
            "reference" => "r:local.test:1.0.0",
            "input" => @call,
            "at" => at
          },
          extra
        )
      )
    end

    defp ahead(seconds), do: DateTime.utc_now() |> DateTime.add(seconds, :second)

    defp row!(id), do: Arca.Repo.get!(Arca.Schemas.CronSchedule, id)

    test "at names the minute it fires, rounded up, as its expression in UTC", %{ctx: ctx} do
      # The same instant, written two hours ahead of UTC.
      utc = ahead(3 * 3600)

      local =
        utc |> DateTime.add(7200, :second) |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()

      assert {:ok, created} = once!(ctx, local <> "+02:00")

      minute = %{utc | second: 0, microsecond: {0, 6}}
      minute = if DateTime.compare(minute, utc) == :lt, do: DateTime.add(minute, 60), else: minute

      assert created.once == true

      assert created.cron_expression ==
               "#{minute.minute} #{minute.hour} #{minute.day} #{minute.month} *"

      assert {:ok, next, _} = DateTime.from_iso8601(created.next_run_at)
      assert DateTime.compare(next, minute) == :eq

      assert %{once: true, set_by: "person", maker: nil, thread_id: nil} =
               row!(created.schedule_id)
    end

    test "one sooner than a minute, later than a year, unreadable, beside a cron or with neither is refused",
         %{ctx: ctx} do
      assert {:error, {:invalid_argument, "at must be at least a minute ahead"}} =
               heard(once!(ctx, DateTime.to_iso8601(ahead(20))))

      assert {:error, {:invalid_argument, "at must be at most a year ahead" <> _}} =
               heard(once!(ctx, DateTime.to_iso8601(ahead(370 * 86_400))))

      assert {:error, {:invalid_argument, "at is an ISO 8601 time" <> _}} =
               heard(once!(ctx, "tomorrow at nine"))

      assert {:error,
              {:invalid_argument, "A schedule names a cron_expression or an at, not both"}} =
               once!(ctx, DateTime.to_iso8601(ahead(3600)), %{"cron_expression" => "0 * * * *"})

      assert {:error, {:invalid_argument, "Missing required arguments: cron_expression or at"}} =
               once!(ctx, nil)

      assert {:ok, %{schedules: []}} = Provider.handle("schedule", ctx, %{"action" => "list"})
    end

    test "an update naming no time keeps it once and its cursor; a cron makes it recurring",
         %{ctx: ctx} do
      {:ok, created} = once!(ctx, DateTime.to_iso8601(ahead(7200)))
      cursor = row!(created.schedule_id).next_run_at

      assert {:ok, renamed} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "name" => "renamed-once",
                 "definition" => read!(ctx, created.schedule_id)
               })

      assert %{once: true, next_run_at: ^cursor} = row!(created.schedule_id)
      assert renamed.once

      assert {:ok, recurring} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "cron_expression" => "0 * * * *",
                 "definition" => read!(ctx, created.schedule_id)
               })

      assert recurring.once == false
      assert recurring.cron_expression == "0 * * * *"
    end

    test "a paused one whose time passed is due now when resumed, so it fires at once",
         %{ctx: ctx} do
      {:ok, created} = once!(ctx, DateTime.to_iso8601(ahead(7200)))

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "pause",
                 "schedule_id" => created.schedule_id
               })

      passed = DateTime.add(DateTime.utc_now(), -600, :second)

      {1, _} =
        Ecto.Query.from(s in Arca.Schemas.CronSchedule, where: s.id == ^created.schedule_id)
        |> Arca.Repo.update_all(set: [next_run_at: passed])

      before = DateTime.utc_now()

      assert {:ok, %{status: "active"}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "resume",
                 "schedule_id" => created.schedule_id
               })

      # Due now, a time no earlier fire of it holds; a time still ahead
      # stays where it was.
      resumed = row!(created.schedule_id).next_run_at
      assert DateTime.compare(resumed, before) != :lt
      assert DateTime.compare(resumed, DateTime.utc_now()) != :gt

      {:ok, ahead} = once!(ctx, DateTime.to_iso8601(ahead(7200)))
      at = row!(ahead.schedule_id).next_run_at

      for action <- ~w(pause resume) do
        assert {:ok, _} =
                 Provider.handle("schedule", ctx, %{
                   "action" => action,
                   "schedule_id" => ahead.schedule_id
                 })
      end

      assert row!(ahead.schedule_id).next_run_at == at
    end

    test "who set it or a thread in the arguments is never read", %{ctx: ctx} do
      {:ok, created} =
        once!(ctx, DateTime.to_iso8601(ahead(7200)), %{
          "set_by" => "agent:aqua",
          "maker" => "planner",
          "thread_id" => "thread_forged"
        })

      assert %{set_by: "person", maker: nil, thread_id: nil} = row!(created.schedule_id)
    end
  end

  describe "delete action" do
    test "soft-deletes schedule", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "delete-test",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, result} =
               Provider.handle("schedule", ctx, %{
                 "action" => "delete",
                 "schedule_id" => created.schedule_id
               })

      assert result.deleted == true

      # Should not be findable anymore
      assert {:error, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "get",
                 "schedule_id" => created.schedule_id
               })
    end
  end

  describe "no profile" do
    test "neither create nor update takes a profile_id" do
      for args <- [
            schedule_args("unbound"),
            %{"action" => "update", "schedule_id" => "sched_x"}
          ] do
        assert {:error, {:invalid_argument, "Unknown field: profile_id"}} =
                 cast(Map.put(args, "profile_id", "prof-cron"))
      end
    end

    test "an update re-pointing the reference passes", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "repoint-ok",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, updated} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "reference" => "r:local.test:1.0.0",
                 "definition" => read!(ctx, created.schedule_id)
               })

      assert updated.resolved_reference == "r:local.test:1.0.0"
    end
  end

  describe "create action - resolution failures" do
    test "rejects create with version-less ref to nonexistent reagent", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "bad-resolve",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.nonexistent-reagent",
        "input" => @call
      }

      assert {:error, {:internal, msg}} = heard(Provider.handle("schedule", ctx, args))
      assert msg =~ "Cannot create schedule"
      assert msg =~ "failed to resolve"
    end

    test "create with already-pinned ref fails when reagent not in the Compendium", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "pinned-ref-test",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.nonexistent:1.0.0",
        "input" => @call
      }

      assert {:error, {:internal, msg}} = heard(Provider.handle("schedule", ctx, args))
      assert msg =~ "not found in the Compendium"
    end
  end

  describe "update action - resolution failures" do
    test "rejects update with version-less ref to nonexistent reagent", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "update-resolve-test",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:error, {:internal, msg}} =
               heard(
                 Provider.handle("schedule", ctx, %{
                   "action" => "update",
                   "schedule_id" => created.schedule_id,
                   "reference" => "r:local.nonexistent-reagent",
                   "definition" => read!(ctx, created.schedule_id)
                 })
               )

      assert msg =~ "Cannot update schedule reference"
      assert msg =~ "failed to resolve"
    end
  end

  describe "a target whose installed dependency's stored manifest is damaged" do
    @torn_child "r:local.torn-child:1.0.0"

    defp publish_torn_target!(ctx) do
      for {name, manifest} <- [
            {"torn-child", %{}},
            {"torn-root", %{"dependencies" => %{"static" => [%{"ref" => @torn_child}]}}}
          ] do
        {:ok, _} =
          Compendium.Registry.publish_bytes(
            ctx,
            @valid_wasm,
            %{
              name: name,
              version: "1.0.0",
              manifest:
                Jason.encode!(Map.merge(%{"name" => name, "version" => "1.0.0"}, manifest))
            },
            unit_files: Cyfr.Test.Guests.unit_files(:reagent)
          )
      end
    end

    defp tear_child! do
      Arca.Repo.update_all(
        Ecto.Query.from(c in Arca.Schemas.Entry, where: c.name == "torn-child"),
        set: [manifest: "{not json"]
      )
    end

    @tag :capture_log
    test "create, update and re-resolve answer the damage and leave the schedules as they were",
         %{ctx: ctx} do
      publish_torn_target!(ctx)

      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "torn-target",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.torn-root:1.0.0",
          "input" => @call
        })

      {:ok, other} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "torn-other",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      tear_child!()
      damage = {:corrupt, {:manifest, @torn_child}}

      assert {:error, ^damage} =
               Provider.handle("schedule", ctx, %{
                 "action" => "create",
                 "name" => "torn-again",
                 "cron_expression" => "0 * * * *",
                 "reference" => "r:local.torn-root:1.0.0",
                 "input" => @call
               })

      assert {:error, ^damage} =
               Provider.handle("schedule", ctx, %{
                 "action" => "re_resolve",
                 "schedule_id" => created.schedule_id
               })

      assert {:error, ^damage} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => other.schedule_id,
                 "reference" => "r:local.torn-root:1.0.0",
                 "definition" => read!(ctx, other.schedule_id)
               })

      actor = Sanctum.Context.actor(ctx)
      assert {:error, :not_found} = Arca.CronSchedule.get_by_id_or_name(actor, "torn-again")

      {:ok, torn} = Arca.CronSchedule.get_by_id_or_name(actor, created.schedule_id)
      assert torn.resolved_reference == "r:local.torn-root:1.0.0"

      {:ok, untouched} = Arca.CronSchedule.get_by_id_or_name(actor, other.schedule_id)
      assert untouched.reference == "r:local.test:1.0.0"
      assert untouched.resolved_reference == "r:local.test:1.0.0"
    end
  end

  describe "re-resolve action" do
    test "re-resolve returns error for nonexistent schedule", %{ctx: ctx} do
      assert {:error, {:not_found, "Schedule", "nonexistent"}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "re_resolve",
                 "schedule_id" => "nonexistent"
               })
    end

    test "re-resolve returns error when reference cannot be resolved", %{ctx: ctx} do
      # Create a schedule with a pinned ref, then manually update reference to version-less
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "re-resolve-fail",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      # Manually set reference to a version-less ref that can't resolve
      Arca.CronSchedule.update(Sanctum.Context.actor(ctx), created.schedule_id, %{
        reference: "r:local.nonexistent-reagent"
      })

      assert {:error, msg} =
               Provider.handle("schedule", ctx, %{
                 "action" => "re_resolve",
                 "schedule_id" => created.schedule_id
               })

      assert msg =~ "Failed to re-resolve"
    end

    test "re-resolve re-checks the reagent against the new version", %{ctx: ctx} do
      # Changing a schedule version passes the same existence check as creation and update.
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "name" => "re-resolve-rebinds",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      # A schedule whose reagent still exists re-resolves: the check runs
      # on this path, and it passes.
      assert {:ok, after_} =
               Provider.handle("schedule", ctx, %{
                 "action" => "re_resolve",
                 "schedule_id" => created.schedule_id
               })

      assert after_.resolved_reference == "r:local.test:1.0.0"
    end
  end

  describe "a schedule that does not exist" do
    test "get and pause answer a not_found refusal naming it", %{ctx: ctx} do
      for action <- ~w(get pause) do
        assert {:error, reason} =
                 Provider.handle("schedule", ctx, %{
                   "action" => action,
                   "schedule_id" => "sch_gone"
                 })

        assert %Prima.Refusal{class: :not_found, message: "Schedule not found: sch_gone"} =
                 Prima.Refusal.classify(reason),
               action
      end
    end
  end

  describe "invalid actions" do
    test "the declaration refuses an unknown or missing action" do
      assert {:error, {:unknown_action, "schedule.nope"}} = cast(%{"action" => "nope"})
      assert {:error, :action_missing} = cast(%{})
    end

    test "the declaration refuses a call that names no schedule" do
      for action <- ~w(get update pause resume delete re_resolve) do
        assert {:error, {:invalid_argument, "Missing required field: schedule_id"}} =
                 cast(%{"action" => action}),
               action
      end
    end
  end

  describe "feeds" do
    test "a feed is invisible to the schedule tool, by id and by name", %{ctx: ctx} do
      {:ok, feed} = feed!(ctx, "btc")

      assert {:ok, %{schedules: schedules, more: false}} =
               Provider.handle("schedule", ctx, %{"action" => "list"})

      assert schedules == []

      for action <- ~w(get update pause resume delete re_resolve), id <- [feed.id, "btc"] do
        assert {:error, {:not_found, "Schedule", ^id}} =
                 Provider.handle("schedule", ctx, %{"action" => action, "schedule_id" => id}),
               "#{action} #{id} reached a feed"
      end

      # Nothing the tool was asked touched the feed.
      assert {:ok, %{status: "active", name: "btc", run_count: 0}} =
               Arca.CronSchedule.get_feed(Context.actor(ctx), feed.id)
    end

    test "a schedule may take a feed's name, and the tool finds only the schedule", %{ctx: ctx} do
      {:ok, feed} = feed!(ctx, "btc")
      {:ok, created} = Provider.handle("schedule", ctx, schedule_args("btc"))
      refute created.schedule_id == feed.id

      assert {:ok, %{schedule_id: id}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => "btc"})

      assert id == created.schedule_id

      assert {:ok, %{deleted: true, schedule_id: ^id}} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => "btc"})

      assert {:ok, %{status: "active"}} = Arca.CronSchedule.get_feed(Context.actor(ctx), feed.id)
    end

    test "the schedule cap ignores feeds", %{ctx: ctx} do
      Cyfr.Test.Settings.put("max_schedules_per_athanor", 3)
      for i <- 1..4, do: {:ok, _} = feed!(ctx, "feed-#{i}")

      for i <- 1..3 do
        assert {:ok, _} = Provider.handle("schedule", ctx, schedule_args("cap-#{i}"))
      end

      assert {:error, "Schedule limit reached (3 per athanor)"} =
               Provider.handle("schedule", ctx, schedule_args("cap-4"))

      assert {:ok, 3} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "schedule")
      assert {:ok, 4} = Arca.Test.CronSlots.occupied(Context.actor(ctx), "feed")
    end
  end

  describe "one contract for every caller" do
    defp update!(ctx, id, args),
      do:
        Provider.handle(
          "schedule",
          ctx,
          Map.merge(%{"action" => "update", "schedule_id" => id}, args)
        )

    test "an update carries the definition it read: none is refused, and the schedule stands",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, schedule_args("carries"))

      for args <- [%{"name" => "renamed"}, %{"definition" => nil, "name" => "renamed"}] do
        assert {:error, {:invalid_argument, said}} = update!(ctx, id, args), inspect(args)
        assert said =~ "definition"
      end

      assert {:ok, %{name: "carries", definition: ^read}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})
    end

    test "the row's missed-runs form against a definition read before a change is refused " <>
           "and rewrites no policy",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, schedule_args("row-form"))

      assert {:ok, _} =
               update!(ctx, id, %{
                 "missed_runs" => "catch_up",
                 "catch_up_limit" => 4,
                 "definition" => read
               })

      # The row's form as it was drawn before that change: skip, against
      # what it read then.
      assert {:error, :schedule_changed} =
               update!(ctx, id, %{"missed_runs" => "skip", "definition" => read})

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 4}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})
    end

    test "a list says whether more remain, and next_run lists the soonest first, " <>
           "however old",
         %{ctx: ctx} do
      # The oldest made fires soonest: every minute, against once a year.
      {:ok, %{schedule_id: soonest}} =
        Provider.handle(
          "schedule",
          ctx,
          Map.put(schedule_args("soonest"), "cron_expression", "* * * * *")
        )

      for i <- 1..25 do
        {:ok, _} =
          Provider.handle(
            "schedule",
            ctx,
            Map.put(schedule_args("yearly-#{i}"), "cron_expression", "0 0 1 1 *")
          )
      end

      assert {:ok, %{schedules: page, more: true, next_offset: 25}} =
               Provider.handle("schedule", ctx, %{"action" => "list"})

      assert length(page) == 25
      refute Enum.any?(page, &(&1.schedule_id == soonest))

      assert {:ok, %{schedules: [%{schedule_id: ^soonest}], more: false, next_offset: nil}} =
               Provider.handle("schedule", ctx, %{"action" => "list", "offset" => 25})

      assert {:ok, %{schedules: [%{schedule_id: ^soonest} | _], more: true}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "list",
                 "order" => "next_run",
                 "limit" => 3
               })
    end

    test "a schedule asked for that names no time, or no input it can run, is refused before " <>
           "the person is asked",
         %{ctx: ctx} do
      base = %{
        "name" => "requested",
        "reference" => "r:local.test:1.0.0",
        "input" => @call,
        "cron_expression" => "0 8 * * *"
      }

      for args <- [
            Map.delete(base, "cron_expression"),
            Map.put(base, "cron_expression", "every morning"),
            Map.put(base, "input", %{"function" => "api#run"}),
            Map.merge(base, %{"reference" => "agent:local.aqua", "input" => %{"line" => " "}}),
            Map.put(base, "missed_runs", "catch_up")
          ] do
        assert {:error, {:invalid_argument, _}} =
                 heard(Sanctum.Catalog.describe(ctx, "schedule.create", args)),
               inspect(args)
      end

      assert {:ok, _described} = Sanctum.Catalog.describe(ctx, "schedule.create", base)
    end

    test "a delete and a feed's removal are described by their owner, named, and answer what went",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} = Provider.handle("schedule", ctx, schedule_args("nightly"))

      # A card drawn for a name carries the schedule's id, so its press
      # deletes the schedule it named, never one made under that name since.
      assert {:ok, %{details: %{"schedule" => "nightly"}, takes: %{"schedule_id" => ^id}}} =
               Sanctum.Catalog.describe(ctx, "schedule.delete", %{"schedule_id" => "nightly"})

      assert %{title: "Delete the schedule", sentence: nil} =
               Sanctum.Catalog.words("schedule.delete")

      assert {:ok, %{deleted: true, schedule_id: ^id, name: "nightly"}} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

      {:ok, feed} = feed!(ctx, "btc")

      assert {:ok, %{details: %{"feed" => "btc"}, takes: %{}}} =
               Sanctum.Catalog.describe(ctx, "feed.remove", %{"binding" => feed.id})

      assert %{title: "Remove the feed"} = Sanctum.Catalog.words("feed.remove")

      # The command line asks for the name typed before either destroys.
      for {name, arg} <- [{"schedule.delete", "schedule_id"}, {"feed.remove", "binding"}] do
        [tool, action] = String.split(name, ".")
        {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)

        assert %Prima.Operation{destroys: ^arg} =
                 Enum.find(meta.operations, &(&1.action == action))
      end
    end

    test "an update writes nothing it repeats: a line sent again keeps the chat it was made beside",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        Provider.handle(
          "schedule",
          ctx,
          Map.merge(schedule_args("beside"), %{
            "reference" => "agent:local.aqua",
            "input" => %{"line" => "look at the studio"}
          })
        )

      room = %{"shared_thread_id" => "studio", "title" => "Bo studio"}

      {:ok, made} =
        Arca.CronSchedule.update(
          Context.actor(ctx),
          id,
          %{beside: Arca.CronSchedule.beside(room)},
          by_person: true
        )

      # The person's own session renames it and sends the line again: no
      # chat is named, so the one it was made beside stands.
      assert {:ok, %{name: "renamed"}} =
               update!(ctx, id, %{
                 "name" => "renamed",
                 "input" => %{"line" => "look at the studio"},
                 "definition" => read!(ctx, id)
               })

      {:ok, now} = Arca.CronSchedule.get(Context.actor(ctx), id)
      assert now.input == made.input
      assert Arca.CronSchedule.reach(now.beside) == {:ok, {:beside, room}}
    end

    test "a name-only update leaves the cursor, so a catch-up already due still runs",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        Provider.handle(
          "schedule",
          ctx,
          Map.merge(schedule_args("due"), %{
            "cron_expression" => "* * * * *",
            "missed_runs" => "catch_up",
            "catch_up_limit" => 3
          })
        )

      now = DateTime.utc_now()
      due = DateTime.add(%{now | second: 0, microsecond: {0, 6}}, -120, :second)
      {:ok, before} = Arca.CronSchedule.update(Context.actor(ctx), id, %{next_run_at: due})

      assert {:ok, _} =
               update!(ctx, id, %{"name" => "renamed", "definition" => read!(ctx, id)})

      {:ok, after_rename} = Arca.CronSchedule.get(Context.actor(ctx), id)
      assert after_rename.next_run_at == before.next_run_at
    end

    test "an update is compared on every field it may write, and on the schedule it read",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id}} = Provider.handle("schedule", ctx, schedule_args("compared"))

      for {first, second} <- [
            {%{"missed_runs" => "catch_up", "catch_up_limit" => 2}, %{"missed_runs" => "skip"}},
            {%{"concurrency" => "allow"}, %{"concurrency" => "forbid"}}
          ] do
        read = read!(ctx, id)
        assert {:ok, _} = update!(ctx, id, Map.put(first, "definition", read))

        assert {:error, :schedule_changed} =
                 update!(ctx, id, Map.put(second, "definition", read)),
               inspect(second)
      end

      # One deleted and made again under its name is another schedule: an
      # update read from the first does not rename the second.
      read = read!(ctx, id)
      {:ok, _} = Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})
      {:ok, %{schedule_id: again}} = Provider.handle("schedule", ctx, schedule_args("compared"))

      assert {:error, :schedule_changed} =
               update!(ctx, "compared", %{"name" => "renamed", "definition" => read})

      assert {:ok, %{name: "compared"}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => again})
    end

    test "a delete answers the schedule as the deleting write found it", %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, schedule_args("morning"))

      # Renamed between the delete's lookup and its write.
      race(fn ->
        {:ok, _} = update!(ctx, id, %{"name" => "evening", "definition" => read})
      end)

      assert {:ok, answer} =
               Provider.handle("schedule", ctx, %{"action" => "delete", "schedule_id" => id})

      assert Process.get(:race) == :fired

      assert {:ok, %{status: "deleted", name: "evening"}} =
               Arca.CronSchedule.get(Context.actor(ctx), id)

      assert %{schedule_id: ^id, name: "evening"} = answer
    end

    # The one description of the acts on a live schedule: which one, what it
    # runs once the act is done, and the definition the act is held to.
    test "a change, a pause, a resume and a delete show what the schedule then runs, and take it " <>
           "as it was shown",
         %{ctx: ctx} do
      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "second", version: "1.0.0", description: "A second"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      input = %{"function" => "api#run", "args" => %{"city" => "Paris"}}
      args = Map.put(schedule_args("weather"), "input", input)
      {:ok, %{schedule_id: id, definition: read}} = Provider.handle("schedule", ctx, args)

      described = fn action, args ->
        args = Map.put(args, "schedule_id", "weather")
        assert {:ok, described} = Sanctum.Catalog.describe(ctx, "schedule." <> action, args)
        assert described.takes == %{"schedule_id" => id, "definition" => read}
        assert %{"schedule" => "weather", "runs" => [runs, called, time]} = described.details
        assert Jason.decode!(called) == input
        {runs, time}
      end

      for action <- ~w(pause resume delete),
          do: assert(described.(action, %{}) == {"r:local.test:1.0.0", "0 * * * * (cron, UTC)"})

      # What a change leaves as it is is said with what it changes.
      for {change, runs} <- [
            {%{"reference" => "r:local.second"}, {"r:local.second", "0 * * * * (cron, UTC)"}},
            {%{"cron_expression" => "0 9 * * *"},
             {"r:local.test:1.0.0", "0 9 * * * (cron, UTC)"}},
            {%{"name" => "forecast"}, {"r:local.test:1.0.0", "0 * * * * (cron, UTC)"}}
          ],
          do: assert(described.("update", change) == runs)
    end

    # The four acts' one comparison, in the write's own transaction.
    test "a change, a pause, a resume and a delete of a schedule that moved since it was read are " <>
           "refused and touch nothing, also when it moved after they found it",
         %{ctx: ctx} do
      acts = [
        {"update", %{"name" => "mine"}, "active"},
        {"pause", %{}, "active"},
        {"resume", %{}, "paused"},
        {"delete", %{}, "active"}
      ]

      for {action, args, status} <- acts, moved <- [:before, :between] do
        name = "#{action}-#{moved}"
        {:ok, %{schedule_id: id}} = Provider.handle("schedule", ctx, schedule_args(name))
        actor = Context.actor(ctx)
        {:ok, _} = Arca.CronSchedule.update(actor, id, %{status: status})
        read = read!(ctx, id)

        move = fn ->
          {:ok, _} = Arca.CronSchedule.update(actor, id, %{name: name <> "-2"})
        end

        if moved == :before, do: move.(), else: race(move)

        act = Map.merge(args, %{"action" => action, "schedule_id" => id, "definition" => read})
        assert {:error, :schedule_changed} = Provider.handle("schedule", ctx, act), name

        assert {:ok, %{status: ^status, name: now}} = Arca.CronSchedule.get(actor, id)
        assert now == name <> "-2"
      end
    end

    # A person asks for a time, the minute it is set for is what every
    # surface says of it.
    test "one time asked for is described, bound and kept as the minute it runs at, to set and " <>
           "to change",
         %{ctx: ctx} do
      day = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)
      asked = DateTime.to_iso8601(%{day | second: 15})
      minute = DateTime.add(%{day | second: 0}, 60, :second)
      words = Calendar.strftime(minute, "once, %Y-%m-%d %H:%M UTC")

      create =
        schedule_args("once") |> Map.drop(["action", "cron_expression"]) |> Map.put("at", asked)

      assert {:ok, %{details: %{"time" => ^words}, takes: %{"at" => bound}}} =
               Sanctum.Catalog.describe(ctx, "schedule.create", create)

      assert bound == DateTime.to_iso8601(minute)

      {:ok, %{schedule_id: id, next_run_at: kept}} =
        Provider.handle(
          "schedule",
          ctx,
          Map.merge(create, %{"action" => "create", "at" => bound})
        )

      assert {:ok, ^minute, 0} =
               with(
                 {:ok, at, z} <- DateTime.from_iso8601(kept),
                 do: {:ok, DateTime.truncate(at, :second), z}
               )

      {:ok, %{schedule_id: other}} = Provider.handle("schedule", ctx, schedule_args("hourly"))

      assert {:ok,
              %{
                details: %{"time" => ^words, "runs" => [_reagent, _input, ^words]},
                takes: %{"at" => ^bound}
              }} =
               Sanctum.Catalog.describe(ctx, "schedule.update", %{
                 "schedule_id" => other,
                 "at" => asked
               })

      # Paused past its time, it runs as it is resumed, and says so.
      actor = Context.actor(ctx)
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      {:ok, _} = Arca.CronSchedule.update(actor, id, %{status: "paused", next_run_at: past})

      assert {:ok, %{details: %{"runs" => [_, _, "once, as soon as it is resumed"]}}} =
               Sanctum.Catalog.describe(ctx, "schedule.resume", %{"schedule_id" => id})
    end

    # The two minutes are a year apart, and their cron expression is one.
    test "one time a year after the minute a paused schedule missed is another time: the row " <>
           "keeps the one the card shows",
         %{ctx: ctx} do
      actor = Context.actor(ctx)
      missed = %{DateTime.add(DateTime.utc_now(), -1, :day) | second: 0, microsecond: {0, 6}}
      next = DateTime.shift(missed, year: 1)

      {:ok, %{schedule_id: id}} =
        Provider.handle("schedule", ctx, schedule_args("yearly"))

      {:ok, _} =
        Arca.CronSchedule.update(actor, id, %{
          status: "paused",
          once: true,
          cron_expression: "#{missed.minute} #{missed.hour} #{missed.day} #{missed.month} *",
          next_run_at: missed
        })

      asked = %{"schedule_id" => id, "at" => DateTime.to_iso8601(next)}

      assert {:ok, %{details: %{"time" => shown}, takes: takes}} =
               Sanctum.Catalog.describe(ctx, "schedule.update", asked)

      assert shown == Calendar.strftime(next, "once, %Y-%m-%d %H:%M UTC")
      assert {:ok, _} = update!(ctx, id, Map.merge(asked, takes))

      assert {:ok, %{next_run_at: ^next, status: "paused"}} = Arca.CronSchedule.get(actor, id)

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{"action" => "resume", "schedule_id" => id})

      assert {:ok, %{next_run_at: ^next, status: "active"}} = Arca.CronSchedule.get(actor, id)
    end

    test "a change's request is refused before the card by the change's own checks", %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, schedule_args("checked"))

      for change <- [
            %{"cron_expression" => "weekdays"},
            %{"at" => "tomorrow"},
            %{"name" => "sched_mine"},
            %{"name" => " "},
            %{"input" => %{"function" => "api#run"}},
            %{"input" => %{"function" => "api#nothing", "args" => %{}}},
            %{"missed_runs" => "catch_up"},
            %{"reference" => "r:local.missing:1.0.0"},
            %{"reference" => "agent:local.nobody"}
          ] do
        args = Map.merge(change, %{"schedule_id" => id, "definition" => read})

        assert {:error, _} =
                 refused = Provider.handle("schedule", ctx, Map.put(args, "action", "update")),
               inspect(change)

        assert Sanctum.Catalog.describe(ctx, "schedule.update", args) == refused, inspect(change)
      end
    end

    test "a rename to a name another schedule holds is refused as a create under it is, and " <>
           "changes nothing",
         %{ctx: ctx} do
      {:ok, _} = Provider.handle("schedule", ctx, schedule_args("taken"))

      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, schedule_args("free"))

      assert {:error, %Prima.Refusal{class: :conflict, message: said}} =
               refused = Provider.handle("schedule", ctx, schedule_args("taken"))

      assert said =~ "a live schedule is named taken"
      assert update!(ctx, id, %{"name" => "taken", "definition" => read}) == refused
      assert read!(ctx, id) == read
    end

    test "a list refuses a limit below one and an offset below zero" do
      for args <- [%{"limit" => 0}, %{"limit" => -1}, %{"limit" => -2}, %{"offset" => -1}] do
        assert {:error, {:invalid_argument, _}} = cast(Map.put(args, "action", "list")),
               inspect(args)
      end
    end

    test "a create's request is refused before the card by the create's own whole check",
         %{ctx: ctx} do
      base = %{
        "name" => "requested",
        "reference" => "r:local.test:1.0.0",
        "input" => @call,
        "cron_expression" => "0 8 * * *"
      }

      for args <- [
            Map.put(base, "name", "sched_reserved"),
            Map.put(base, "name", " "),
            Map.put(base, "reference", "r:local.missing:1.0.0")
          ] do
        assert {:error, _} =
                 refused = Provider.handle("schedule", ctx, Map.put(args, "action", "create"))

        assert ^refused = Sanctum.Catalog.describe(ctx, "schedule.create", args), inspect(args)
      end
    end
  end

  # Runs `action` once, in this process, when the next query of the
  # schedules' table this process makes is answered: a change made
  # between a handler's lookup and its write.
  def interleave(_event, _measurements, meta, {test, action}) do
    if self() == test and meta[:source] == "cron_schedules" and Process.get(:race) == :armed do
      Process.put(:race, :fired)
      action.()
    end

    :ok
  end

  describe "a refusal of one argument" do
    test "names the argument in its reason, with what the owner holds of it, and reads as before",
         %{ctx: ctx} do
      most = Opus.Schedules.Scheduler.max_catch_up()
      create = &Provider.handle("schedule", ctx, Map.merge(schedule_args("named"), &1))

      for {args, argument, detail, said} <- [
            {%{"name" => "sched_mine"}, "name",
             "may not begin with sched_ or feed_, as only an id does",
             "name: may not begin with sched_ or feed_, as only an id does"},
            {%{"cron_expression" => "bad"}, "cron_expression", nil, "Invalid cron expression"},
            {%{"missed_runs" => "catch_up", "catch_up_limit" => 0}, "catch_up_limit", most,
             "missed_runs catch_up needs a catch_up_limit of 1 to #{most}"},
            {%{"catch_up_limit" => 2}, "catch_up_limit", nil,
             "catch_up_limit applies only to missed_runs catch_up"},
            {%{"reference" => "r:local.nonexistent:1.0.0"}, "reference", nil,
             "not found in the Compendium"},
            {%{"input" => %{"function" => "api#", "args" => %{}}}, "input.function", nil,
             "function must be a canonical function name"},
            {%{"input" => %{"function" => "api#run", "args" => []}}, "input.args", nil,
             "args must be a JSON object"},
            {%{"input" => %{"function" => "api#run"}}, "input", nil, @call_input}
          ] do
        assert {:error, %Prima.Refusal{reason: {:schedule_argument, ^argument, held}} = refusal} =
                 create.(args),
               inspect(args)

        assert refusal.message =~ said
        assert held == detail
      end

      assert {:error, :not_found} =
               Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), "named")
    end
  end

  defp race(action) do
    id = {:race, self()}
    :telemetry.detach(id)

    :ok =
      :telemetry.attach(id, [:arca, :repo, :query], &__MODULE__.interleave/4, {self(), action})

    on_exit(fn -> :telemetry.detach(id) end)
    Process.put(:race, :armed)
  end

  # The definition the schedule `id` holds now, as a caller reads it
  # (`get` answers it) before it updates.
  # A refusal as a caller reads it, its class and its sentence; the
  # argument a refusal names is asserted where it is the point.
  defp heard({:error, %Prima.Refusal{class: class, message: said}}), do: {:error, {class, said}}
  defp heard(other), do: other

  defp read!(ctx, id) do
    {:ok, row} = Arca.CronSchedule.get(Context.actor(ctx), id)
    Arca.CronSchedule.definition(row)
  end

  # The gate's cast of a call against the tool's declaration.
  defp cast(args) do
    [tool] = Provider.tools()
    Prima.Operation.cast(tool, args)
  end

  defp schedule_args(name) do
    %{
      "action" => "create",
      "name" => name,
      "cron_expression" => "0 * * * *",
      "reference" => "r:local.test:1.0.0",
      "input" => @call
    }
  end

  defp feed!(ctx, name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    Arca.CronSchedule.create_feed(Context.actor(ctx), %{
      binding: binding,
      resolved_reference: "r:local.markets:1.0.0",
      cap: 1_000
    })
  end
end
