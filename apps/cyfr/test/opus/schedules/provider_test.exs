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

    # A schedule binds a consented profile at create; seed one owner
    # profile for the target these tests point at.

    Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.test", profile_id: "prof-cron")

    on_exit(fn ->
      if prev_storage,
        do: Application.put_env(:arca, :test_storage, prev_storage),
        else: Application.delete_env(:arca, :test_storage)

      File.rm_rf!(test_dir)
    end)

    {:ok, ctx: ctx}
  end

  describe "the answer" do
    test "names the profile a reagent's schedule fires under, and none for a line for Aqua",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id, profile_id: "prof-cron"}} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
          "name" => "answer-profile",
          "cron_expression" => "*/5 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, %{profile_id: "prof-cron"}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      assert {:ok, %{schedules: [%{schedule_id: ^id, profile_id: "prof-cron"}]}} =
               Provider.handle("schedule", ctx, %{"action" => "list"})
    end

    test "names the definition an update is made against, and an update against an old one is refused",
         %{ctx: ctx} do
      {:ok, %{schedule_id: id, definition: read}} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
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
      # schedule, a reference or a profile the schedule's grant refuses.
      for stale <- [
            %{"input" => %{"line" => "x"}, "reference" => "agent:local.aqua"},
            %{"reference" => "r:local.nothing:9.9.9"},
            %{"profile_id" => "prof-none"},
            %{"cron_expression" => "not a time"}
          ] do
        assert {:error, :schedule_changed} = update.(Map.put(stale, "definition", read)),
               inspect(stale)
      end

      # Without one, an update is made against whatever the schedule holds.
      assert {:ok, %{cron_expression: "*/10 * * * *"}} =
               update.(%{"cron_expression" => "*/10 * * * *"})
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
            "profile_id" => "prof-cron",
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
        assert {:error, {:invalid_argument, _}} = create!(ctx, extra), inspect(extra)
      end

      # A policy outside the declared two never reaches the handler.
      assert {:error, {:invalid_argument, "Field 'missed_runs' is not an allowed value"}} =
               cast(%{
                 "action" => "create",
                 "profile_id" => "prof-cron",
                 "name" => "sometimes",
                 "cron_expression" => "*/5 * * * *",
                 "reference" => "r:local.test:1.0.0",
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
          Map.merge(%{"action" => "update", "schedule_id" => id}, &1)
        )

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 2}} =
               update.(%{"missed_runs" => "catch_up", "catch_up_limit" => 2})

      # An update naming neither keeps both.
      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 2}} =
               update.(%{"name" => "renamed"})

      assert {:ok, %{catch_up_limit: 5}} = update.(%{"catch_up_limit" => 5})

      for extra <- [%{"catch_up_limit" => 0}, %{"catch_up_limit" => nil}] do
        assert {:error, {:invalid_argument, _}} = update.(extra)
      end

      assert {:ok, %{missed_runs: "catch_up", catch_up_limit: 5}} =
               Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      # Back to skip, the limit goes with it.
      assert {:ok, %{missed_runs: "skip", catch_up_limit: nil}} =
               update.(%{"missed_runs" => "skip"})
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
        "profile_id" => "prof-cron",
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

    test "creates with input and metadata", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "profile_id" => "prof-cron",
        "name" => "test-with-input",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => %{"function" => "api#run", "args" => %{"trap" => false}},
        "metadata" => %{"env" => "test"}
      }

      assert {:ok, result} = Provider.handle("schedule", ctx, args)
      assert result.input == %{"function" => "api#run", "args" => %{"trap" => false}}
      assert result.metadata == %{"env" => "test"}
    end

    # A caller that cannot send a null clears metadata with an empty object.
    test "an update's empty metadata clears it, and its declaration takes no null", %{ctx: ctx} do
      {:ok, %{schedule_id: id}} =
        Provider.handle(
          "schedule",
          ctx,
          Map.put(schedule_args("cleared-metadata"), "metadata", %{"keep_outcome" => true})
        )

      clear = %{"action" => "update", "schedule_id" => id, "metadata" => %{}}
      assert {:ok, _} = cast(clear)
      assert {:ok, %{metadata: nil}} = Provider.handle("schedule", ctx, clear)
      {:ok, row} = Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), id)
      assert row.metadata == nil

      assert {:error, _} = cast(%{clear | "metadata" => nil})
    end

    test "rejects invalid cron expression", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "profile_id" => "prof-cron",
        "name" => "bad-cron",
        "cron_expression" => "bad",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      }

      assert {:error, {:invalid_argument, "Invalid cron" <> _}} =
               Provider.handle("schedule", ctx, args)
    end

    test "rejects missing required fields", %{ctx: ctx} do
      args = %{"action" => "create", "name" => "no-ref"}

      assert {:error, {:invalid_argument, "Missing required" <> _}} =
               Provider.handle("schedule", ctx, args)
    end

    test "a name a live or paused schedule holds is refused as a conflict", %{ctx: ctx} do
      assert {:ok, first} = Provider.handle("schedule", ctx, schedule_args("taken"))

      assert {:error, {:conflict, "a live schedule is named taken"}} =
               Provider.handle("schedule", ctx, schedule_args("taken"))

      assert {:ok, _} =
               Provider.handle("schedule", ctx, %{
                 "action" => "pause",
                 "schedule_id" => first.schedule_id
               })

      assert {:error, {:conflict, "a live schedule is named taken"}} =
               Provider.handle("schedule", ctx, schedule_args("taken"))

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

        assert {:ok, _} = cast(args)

        assert Provider.handle("schedule", ctx, args) ==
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

        assert Provider.handle("schedule", ctx, args) == {:error, {:invalid_argument, sentence}},
               inspect(function)

        assert {:error, :not_found} =
                 Arca.CronSchedule.get_by_id_or_name(Context.actor(ctx), name)
      end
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
      update = %{"action" => "update", "schedule_id" => id, "input" => nil}

      assert {:error, _} = cast(update)

      assert Provider.handle("schedule", ctx, update) ==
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
        "profile_id" => "prof-cron"
      }

      assert Provider.handle("schedule", ctx, turn) == {:error, {:invalid_argument, @call_input}}

      {:ok, line} = Provider.handle("schedule", ctx, %{"action" => "get", "schedule_id" => id})

      assert {line.reference, line.profile_id, line.input} ==
               {"agent:local.aqua", nil, %{"line" => "Good morning"}}

      # Naming its call, the same update turns it.
      assert {:ok, turned} = Provider.handle("schedule", ctx, Map.put(turn, "input", @call))

      assert {turned.reference, turned.profile_id, turned.input} ==
               {"r:local.test:1.0.0", "prof-cron", @call}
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
            %{"action" => "update", "schedule_id" => id, "cron_expression" => "*/5 * * * *"},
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
        "profile_id" => "prof-cron",
        "name" => "list-test",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      })

      assert {:ok, result} = Provider.handle("schedule", ctx, %{"action" => "list"})
      assert result.count >= 1
      assert is_list(result.schedules)
    end
  end

  describe "get action" do
    test "gets schedule by id", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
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
        "profile_id" => "prof-cron",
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
          "profile_id" => "prof-cron",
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
          "profile_id" => "prof-cron",
          "name" => "cap-pause-0",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      for i <- 1..2 do
        assert {:ok, _} =
                 Provider.handle("schedule", ctx, %{
                   "action" => "create",
                   "profile_id" => "prof-cron",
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
                 "profile_id" => "prof-cron",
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
            "profile_id" => "prof-cron",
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
      assert %{once: true, maker: nil, thread_id: nil} = row!(created.schedule_id)
    end

    test "one sooner than a minute, later than a year, unreadable, beside a cron or with neither is refused",
         %{ctx: ctx} do
      assert {:error, {:invalid_argument, "at must be at least a minute ahead"}} =
               once!(ctx, DateTime.to_iso8601(ahead(20)))

      assert {:error, {:invalid_argument, "at must be at most a year ahead" <> _}} =
               once!(ctx, DateTime.to_iso8601(ahead(370 * 86_400)))

      assert {:error, {:invalid_argument, "at is an ISO 8601 time" <> _}} =
               once!(ctx, "tomorrow at nine")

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
                 "name" => "renamed-once"
               })

      assert %{once: true, next_run_at: ^cursor} = row!(created.schedule_id)
      assert renamed.once

      assert {:ok, recurring} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "cron_expression" => "0 * * * *"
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

    test "a maker or a thread in the arguments is never read", %{ctx: ctx} do
      {:ok, created} =
        once!(ctx, DateTime.to_iso8601(ahead(7200)), %{
          "maker" => "planner",
          "thread_id" => "thread_forged"
        })

      assert %{maker: nil, thread_id: nil} = row!(created.schedule_id)
    end
  end

  describe "delete action" do
    test "soft-deletes schedule", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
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

  describe "profile binding" do
    # A line for Aqua binds no profile, so the declaration leaves
    # `profile_id` to the handler, which refuses a reagent's schedule
    # without one before it resolves anything.
    test "create of a reagent's schedule without a profile_id is refused", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "name" => "unbound",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.test:1.0.0",
        "input" => @call
      }

      assert {:ok, ^args} = cast(args)

      assert Provider.handle("schedule", ctx, args) ==
               {:error, {:invalid_argument, "Missing required field: profile_id"}}

      assert {:error, :not_found} =
               Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), "unbound")
    end

    test "update with an explicit nil profile_id (unbind) is refused by its declaration" do
      assert {:error, {:invalid_argument, "Field 'profile_id' must be a string"}} =
               cast(%{"action" => "update", "schedule_id" => "sched_x", "profile_id" => nil})
    end

    test "update that re-points the reference re-runs the binding gate", %{ctx: ctx} do
      # Revalidate profile binding when a schedule target changes, even without a profile_id update.
      Compendium.Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "unblessed",
          version: "1.0.0",
          description: "No profile is bound to this one"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
          "name" => "repoint-gate",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:error, {:invalid_argument, message}} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "reference" => "r:local.unblessed:1.0.0"
               })

      assert message ==
               "profile binding refused: the profile belongs to another reagent"

      # The row was not moved.
      {:ok, row} =
        Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), created.schedule_id)

      assert row.resolved_reference == "r:local.test:1.0.0"
    end

    test "update re-pointing within the profile's authorized target passes", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
          "name" => "repoint-ok",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:ok, updated} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "reference" => "r:local.test:1.0.0"
               })

      assert updated.resolved_reference == "r:local.test:1.0.0"
    end
  end

  describe "a profile binding the store cannot read, or reads damaged" do
    # The binding's own class is the class the gate answers and records:
    # an outage is `unavailable` and a damaged head `corrupt`, each in the
    # binding's sentence, never the caller's argument; and the schedule is
    # as it was.
    @outage "profile binding refused: the profile's consent cannot be read right now — try again"
    @damaged "profile binding refused: the profile's consent is damaged and cannot be used — " <>
               "revoke profile prof-cron and grant it again"

    @create %{
      "action" => "create",
      "profile_id" => "prof-cron",
      "name" => "refused-bind",
      "cron_expression" => "*/5 * * * *",
      "reference" => "r:local.test:1.0.0",
      "input" => @call
    }

    @tag :capture_log
    test "a create over a consent outage is unavailable, and no schedule is written",
         %{ctx: ctx} do
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")

      refused!(ctx, "create", @create, @outage, "unavailable")
      assert names(ctx) == []
    end

    test "a create over a damaged head is corrupt, and no schedule is written", %{ctx: ctx} do
      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, "prof-cron", scope: "sideways")

      refused!(ctx, "create", @create, @damaged, "corrupt")
      assert names(ctx) == []
    end

    @tag :capture_log
    test "a repointing update over a consent outage is unavailable, and the schedule stands",
         %{ctx: ctx} do
      {:ok, created} = Provider.handle("schedule", ctx, Map.put(@create, "name", "repointed"))
      before = stored(ctx, created.schedule_id)
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")

      refused!(ctx, "update", repoint(created), @outage, "unavailable")
      Arca.Repo.query!("ALTER TABLE consents_unavailable RENAME TO consents")
      assert stored(ctx, created.schedule_id) == before
    end

    test "a repointing update over a damaged head is corrupt, and the schedule stands",
         %{ctx: ctx} do
      {:ok, created} = Provider.handle("schedule", ctx, Map.put(@create, "name", "repointed"))
      before = stored(ctx, created.schedule_id)
      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, "prof-cron", scope: "sideways")

      refused!(ctx, "update", repoint(created), @damaged, "corrupt")
      assert stored(ctx, created.schedule_id) == before
    end

    # An update that re-points the schedule's reference and binding, and
    # changes its timing beside them.
    defp repoint(created) do
      %{
        "action" => "update",
        "schedule_id" => created.schedule_id,
        "reference" => "r:local.test:1.0.0",
        "profile_id" => "prof-cron",
        "cron_expression" => "*/7 * * * *"
      }
    end

    # `action` over MCP answers a failed tool result whose one text block is
    # `sentence`, as every refusal the tool returns is answered; the gate
    # classes it `class` and records its one call admitted and failed in
    # that class.
    defp refused!(ctx, action, args, sentence, class) do
      assert decided(ctx) == []
      answer = over_mcp(ctx, args)

      refute Map.has_key?(answer, "error")

      assert {answer["result"]["isError"], answer["result"]["content"]} ==
               {true, [%{"type" => "text", "text" => sentence}]}

      assert decided(ctx) == [{action, "admitted", "failed", class}]
    end

    defp over_mcp(ctx, args) do
      message = %Prima.MCP.Message{
        type: :request,
        id: 1,
        method: "tools/call",
        params: %{"name" => "schedule", "arguments" => args}
      }

      case Emissary.MCP.Router.dispatch(ctx, message) do
        {:ok, result} -> Prima.MCP.Message.encode_result(1, result)
        {:error, code, text} -> Prima.MCP.Message.encode_error(1, code, text)
        {:error, code, text, data} -> Prima.MCP.Message.encode_error(1, code, text, data)
      end
    end

    # The gate's records of the schedule tool in the context's athanor.
    defp decided(ctx) do
      Arca.Repo.all(
        Ecto.Query.from(d in Arca.Schemas.DecisionLog,
          where: d.athanor_id == ^ctx.athanor_id and d.tool == "schedule",
          select: {d.action, d.admission, d.completion, d.completion_class}
        )
      )
    end

    # The whole stored row of a schedule.
    defp stored(ctx, id) do
      {:ok, row} = Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), id)
      row
    end

    defp names(ctx) do
      {:ok, rows} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx))
      for row <- rows, row.name == "refused-bind", do: row.name
    end
  end

  describe "create action - resolution failures" do
    test "rejects create with version-less ref to nonexistent reagent", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "profile_id" => "prof-cron",
        "name" => "bad-resolve",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.nonexistent-reagent",
        "input" => @call
      }

      assert {:error, msg} = Provider.handle("schedule", ctx, args)
      assert msg =~ "Cannot create schedule"
      assert msg =~ "failed to resolve"
    end

    test "create with already-pinned ref fails when reagent not in the Compendium", %{ctx: ctx} do
      args = %{
        "action" => "create",
        "profile_id" => "prof-cron",
        "name" => "pinned-ref-test",
        "cron_expression" => "0 * * * *",
        "reference" => "r:local.nonexistent:1.0.0",
        "input" => @call
      }

      assert {:error, msg} = Provider.handle("schedule", ctx, args)
      assert msg =~ "not found in the Compendium"
    end
  end

  describe "update action - resolution failures" do
    test "rejects update with version-less ref to nonexistent reagent", %{ctx: ctx} do
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
          "name" => "update-resolve-test",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      assert {:error, msg} =
               Provider.handle("schedule", ctx, %{
                 "action" => "update",
                 "schedule_id" => created.schedule_id,
                 "reference" => "r:local.nonexistent-reagent"
               })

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

      Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.torn-root",
        profile_id: "prof-torn"
      )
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
          "profile_id" => "prof-torn",
          "name" => "torn-target",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.torn-root:1.0.0",
          "input" => @call
        })

      {:ok, other} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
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
                 "profile_id" => "prof-torn",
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
                 "reference" => "r:local.torn-root:1.0.0"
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
          "profile_id" => "prof-cron",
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

    test "re-resolve re-checks the profile binding against the new version", %{ctx: ctx} do
      # Changing a schedule version must pass the same profile-binding gates as creation and update.
      {:ok, created} =
        Provider.handle("schedule", ctx, %{
          "action" => "create",
          "profile_id" => "prof-cron",
          "name" => "re-resolve-rebinds",
          "cron_expression" => "0 * * * *",
          "reference" => "r:local.test:1.0.0",
          "input" => @call
        })

      # A schedule bound to an authorized target still re-resolves: the two
      # gates now run on this path, and they pass.
      assert {:ok, after_} =
               Provider.handle("schedule", ctx, %{
                 "action" => "re_resolve",
                 "schedule_id" => created.schedule_id
               })

      assert after_.resolved_reference == "r:local.test:1.0.0"

      # And the row kept its binding rather than being re-pointed unbound.
      {:ok, row} =
        Arca.CronSchedule.get_by_id_or_name(Sanctum.Context.actor(ctx), created.schedule_id)

      assert row.profile_id == "prof-cron"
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

      assert {:ok, %{schedules: schedules, count: 0}} =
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

  # The gate's cast of a call against the tool's declaration.
  defp cast(args) do
    [tool] = Provider.tools()
    Prima.Operation.cast(tool, args)
  end

  defp schedule_args(name) do
    %{
      "action" => "create",
      "profile_id" => "prof-cron",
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
      profile_id: "prof-cron",
      cap: 1_000
    })
  end
end
