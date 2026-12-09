# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Providers.FeedTest do
  @moduledoc """
  The `feed` tool through the gate, and the two streams it declares.

  A bind pins the installed version, copies the function's declared
  result shape, authorizes the profile and refuses one whose grant does
  not admit the `schedule` origin; the assistant's ceiling always asks
  before it binds. A list answers bindings, shapes and actions, never
  arguments or values. A press runs under the binding's own profile: a
  `refresh` publishes its accepted result on the athanor's feeds topic
  once the accept committed, a `run` publishes nothing, a press carries a
  picked value exactly when its action names a pick, and a binding id
  that is no longer live refuses, so a press naming a binding since
  rebound never presses the new one. A refused, stale or fenced-off result
  publishes nothing.

  Presses run with the scripted worker service: everything but the
  reagent is real.
  """

  # Takes a slot through `Arca.ControlPlane` (the suite's CYFR's cached
  # standing) for the ownership cases, which restore it.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CronSchedule
  alias Opus.Feeds
  alias Opus.Providers.Feed
  alias Prima.Canvas.Shape
  alias Cyfr.Bus.FeedPublished
  alias Cyfr.Test.ScriptedWorker
  alias Prima.Test.AuthorityFixtures
  alias Sanctum.Test.ConsentFixtures

  # The canvas wire's vectors, whose `stream_events` hold this stream's
  # payloads as a canvas reads them.
  @wire Path.expand("../../../../../tests/fixtures/tincture_wire.json", __DIR__)

  @reference "r:local.markets"
  @pinned "r:local.markets:1.0.0"
  @profile_id "prof_feed_tool"

  @price %{
    "type" => "object",
    "fields" => %{"price" => %{"type" => "number"}},
    "required" => ["price"]
  }

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "feed_tool_#{System.unique_integer([:positive])}")
    keys = [cyfr: :locus_runtime_workers, arca: :test_storage]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      ScriptedWorker.workers(@reference, prev[{:cyfr, :locus_runtime_workers}])
    )

    Application.put_env(:arca, :test_storage, {:local, test_path})
    ctx = Sanctum.TestContext.local(:prism)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    digest = published!(ctx)
    consented!(ctx, digest)
    {:ok, ctx: ctx, actor: Sanctum.Context.actor(ctx), digest: digest}
  end

  # ---------------------------------------------------------------------------
  # The declaration
  # ---------------------------------------------------------------------------

  describe "the declaration" do
    test "four operations, with the operation table's kinds, planes and permissions" do
      [tool] = Feed.tools()
      assert tool.name == "feed"
      assert Feed.service() == "opus"

      ops = operations()
      assert Enum.sort(Map.keys(ops)) == ~w(bind list press remove)

      assert {ops["bind"].kind, ops["bind"].planes, ops["bind"].permission} ==
               {:external, [:external, :in_chain], :execute}

      assert {ops["list"].kind, ops["list"].planes, ops["list"].permission} ==
               {:read, [:external, :in_chain], nil}

      assert {ops["remove"].kind, ops["remove"].planes, ops["remove"].permission} ==
               {:write, [:external, :in_chain], :execute}

      assert {ops["press"].kind, ops["press"].planes, ops["press"].permission} ==
               {:execute, [:external], :execute}

      for {_action, op} <- ops do
        assert {op.consent, op.resource} == {nil, nil}
      end
    end

    test "each takes the arguments the table names, all required but a press's pick, JSON as a JSON value" do
      args = fn action -> Map.new(operations()[action].args, &{&1.name, &1}) end

      assert Enum.sort(Map.keys(args.("bind"))) ==
               ~w(actions args function interval_minutes label name profile_id reference)

      assert args.("list") == %{}
      assert Map.keys(args.("remove")) == ["binding"]
      assert Enum.sort(Map.keys(args.("press"))) == ~w(action_name binding pick)

      for action <- ~w(bind remove press), {name, arg} <- args.(action), name != "pick" do
        assert arg.required, "#{action}.#{arg.name} is required"
      end

      assert %Prima.Arg{type: :string, required: false, nullable: false} = args.("press")["pick"]

      assert args.("bind")["args"].type == :json
      assert args.("bind")["actions"].type == :json
      assert args.("bind")["interval_minutes"].type == :integer

      for name <- ~w(name label reference profile_id function),
          do: assert(args.("bind")[name].type == :string)
    end

    test "the provider is rostered after the schedules', and a press never runs from a chain" do
      providers = Application.fetch_env!(:sanctum, :tool_providers)

      assert Enum.find_index(providers, &(&1 == Feed)) ==
               Enum.find_index(providers, &(&1 == Opus.Schedules.Provider)) + 1

      assert {:ok, {Feed, _meta}} = Sanctum.Catalog.lookup("feed")

      for action <- ~w(bind list remove),
          do: assert(Sanctum.Catalog.chain_reachable?("feed", action))

      refute Sanctum.Catalog.chain_reachable?("feed", "press")
    end

    test "the two streams a canvas reads, each with its shape, refresh and filter" do
      [results, runs] = Feed.streams()

      for stream <- [results, runs] do
        assert Prima.Provider.Stream.valid?(stream), stream.name
        assert stream.deadline_bound == 86_400
        assert {:ok, {Feed, ^stream}} = Sanctum.Catalog.lookup_stream(stream.name)
      end

      assert {results.name, results.topic, results.filter, results.refresh} ==
               {"feed.results", :feeds, "feed", {Feeds, :latest}}

      assert results.subject == ~S"\A[a-z0-9][a-z0-9-]{0,47}\z"
      assert results.projection == ~w(binding feed revision at result label actions)
      assert Enum.sort(results.shape["required"]) == Enum.sort(results.projection)

      assert {runs.name, runs.topic, runs.subject, runs.filter, runs.refresh} ==
               {"runs.changes", :executions, nil, nil, {Feed, :recent_runs}}

      assert runs.projection ==
               ~w(kind execution_id parent_execution_id reference function duration_ms
                  started_at ended_at error origin retryable revision at)

      # A run names the function it calls, none for a run of no reagent's
      # function, and the field holds the longest name CYFR admits.
      assert runs.shape["fields"]["function"] ==
               %{"type" => "string", "max" => 512, "nullable" => true}

      assert runs.shape["fields"]["function"]["max"] ==
               Prima.TinctureWire.max_function_name_bytes()

      # Each carries the delivery contract: a feed's result by its binding,
      # revisioned by its result's sequence; a run by its id, never leaving.
      assert {results.key, results.removal, results.reread, results.stale_after} ==
               {"binding", nil, [], 900}

      assert {runs.key, runs.removal, runs.reread, runs.stale_after} ==
               {"execution_id", nil, [], 900}

      # When the run started and when it ended, ISO 8601 times; a run that
      # has not ended has no end.
      assert runs.shape["fields"]["started_at"] == %{"type" => "time", "nullable" => false}
      assert runs.shape["fields"]["ended_at"] == %{"type" => "time", "nullable" => true}

      assert runs.shape["fields"]["kind"]["values"] == ~w(started completed failed cancelled)

      # An error is absent or a class and its cause, the class never nil and
      # no sentence beside them; every cause is listed with what it says.
      error = runs.shape["fields"]["error"]

      assert {error["type"], error["nullable"], Enum.sort(error["required"])} ==
               {"object", true, ["cause", "class"]}

      assert Map.keys(error["fields"]) |> Enum.sort() == ["cause", "class"]

      cause = error["fields"]["cause"]

      assert cause["values"] ==
               Enum.map(Cyfr.Bus.Execution.causes(), &Atom.to_string(elem(&1, 0)))

      assert cause["labels"] ==
               Map.new(Cyfr.Bus.Execution.causes(), fn {c, s} -> {Atom.to_string(c), s} end)

      run = %{
        "kind" => "failed",
        "execution_id" => "e",
        "parent_execution_id" => nil,
        "reference" => "r:local.x:1.0.0",
        "function" => "api#run",
        "duration_ms" => 1,
        "started_at" => "2026-11-09T10:00:00.000001Z",
        "ended_at" => "2026-11-09T10:00:01Z",
        "origin" => "schedule",
        "retryable" => true,
        "revision" => 1_794_218_401_000_000,
        "at" => "2026-11-09T10:00:01Z"
      }

      assert :ok = Shape.check(runs.shape, Map.put(run, "error", nil))

      # Who started it is one of the four origins, or none for a run
      # another run started; whether Retry runs it is a boolean.
      for origin <- [nil | Prima.Origin.spellings()],
          do:
            assert(
              :ok = Shape.check(runs.shape, Map.merge(run, %{"error" => nil, "origin" => origin}))
            )

      assert {:error, _} =
               Shape.check(runs.shape, Map.merge(run, %{"error" => nil, "origin" => "you"}))

      assert {:error, _} =
               Shape.check(runs.shape, Map.merge(run, %{"error" => nil, "retryable" => nil}))

      running = Map.merge(run, %{"kind" => "started", "ended_at" => nil, "error" => nil})
      assert :ok = Shape.check(runs.shape, running)
      assert {:error, _} = Shape.check(runs.shape, %{running | "started_at" => nil})
      assert {:error, _} = Shape.check(runs.shape, %{running | "started_at" => "today"})

      assert :ok =
               Shape.check(
                 runs.shape,
                 Map.put(run, "error", %{"class" => "internal", "cause" => "failed"})
               )

      assert {:error, _} =
               Shape.check(
                 runs.shape,
                 Map.put(run, "error", %{"class" => nil, "cause" => "failed"})
               )

      assert {:error, %{path: "/error/message", reason: "unknown_field"}} =
               Shape.check(
                 runs.shape,
                 Map.put(run, "error", %{
                   "class" => "internal",
                   "cause" => "failed",
                   "message" => "x"
                 })
               )
    end
  end

  # ---------------------------------------------------------------------------
  # bind
  # ---------------------------------------------------------------------------

  describe "bind" do
    test "pins the installed version, copies the declared result shape, and answers no arguments",
         %{ctx: ctx, actor: actor} do
      assert {:ok, answer} = call(ctx, bind_args("btc"))

      assert answer |> Map.keys() |> Enum.sort() ==
               ~w(actions binding feed interval_minutes label)a

      assert %{feed: "btc", label: "Feed btc", interval_minutes: 5} = answer

      assert answer.actions == [
               %{name: "refresh", label: "Refresh", kind: "refresh"},
               %{name: "buy", label: "Buy", kind: "run"}
             ]

      refute inspect(answer) =~ "SECRET"

      assert {:ok, row} = CronSchedule.get_feed(actor, answer.binding)

      assert {row.resolved_reference, row.profile_id, row.reference} ==
               {@pinned, @profile_id, @reference}

      {:ok, shape} = Prima.Canvas.Shape.validate(@price)
      assert {:ok, feeds} = Feeds.list(ctx)

      assert %{binding: %{result_shape: ^shape}} =
               Enum.find(feeds, &(&1.binding_id == answer.binding))
    end

    test "an in-chain bind is external" do
      assert Aqua.Kinds.kind_for("feed", "bind") == :external
    end

    test "refuses an uninstalled reference, a function with no declared result, and a binding " <>
           "its grammar refuses, binding nothing",
         %{ctx: ctx, actor: actor} do
      assert %Prima.Refusal{class: :not_found, message: missing} =
               refused(call(ctx, bind_args("btc", %{"reference" => "r:local.nothere"})))

      assert missing == "Reagent not found: r:local.nothere"

      assert %Prima.Refusal{class: :invalid_argument, message: undeclared} =
               refused(call(ctx, bind_args("btc", %{"function" => "api#sell"})))

      assert undeclared == "api#sell declares no result shape"

      for {overrides, sentence} <- [
            {%{"interval_minutes" => 7}, "/interval_minutes: enum"},
            {%{"name" => "BTC"}, "/name: name"},
            {%{"args" => ["SECRET"]}, "/args: type"},
            {%{"actions" => [%{"name" => "x", "label" => "X", "kind" => "fly"}]},
             "/actions/0/kind: enum"},
            {%{"reference" => @pinned}, "/reference: reference"}
          ] do
        assert %Prima.Refusal{class: :invalid_argument, message: ^sentence} =
                 refused(call(ctx, bind_args("btc", overrides))),
               inspect(overrides)
      end

      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "refuses a profile of another reagent, a name a live feed holds and one past the cap",
         %{ctx: ctx, actor: actor} do
      other = ConsentFixtures.bindable_profile(ctx, "r:local.elsewhere")

      assert %Prima.Refusal{class: :invalid_argument, message: other_profile} =
               refused(call(ctx, bind_args("btc", %{"profile_id" => other})))

      assert other_profile == "profile binding refused: the profile belongs to another reagent"

      assert {:ok, _} = call(ctx, bind_args("btc"))

      assert %Prima.Refusal{class: :conflict, message: "a live feed is named btc"} =
               refused(call(ctx, bind_args("btc")))

      Cyfr.Test.Settings.put("max_feeds_per_athanor", 3)
      for i <- 2..3, do: {:ok, _} = call(ctx, bind_args("feed-#{i}"))

      assert %Prima.Refusal{class: :forbidden, reason: :feed_cap, message: capped} =
               refused(call(ctx, bind_args("feed-4")))

      assert capped ==
               "This athanor holds 3 live feeds, the most it may; " <>
                 "remove one to bind another (feed_cap)"

      assert {:ok, 3} = Arca.Test.CronSlots.occupied(actor, "feed")
    end

    test "the feed ceiling is the operator's setting: 1,000 unset, and 0 removes it",
         %{ctx: ctx, actor: actor} do
      assert {:ok, %{default: 1_000}} =
               Cyfr.Platform.Settings.Roster.fetch("max_feeds_per_athanor")

      assert {:ok, 1_000} = Arca.PlatformSettings.effective(ctx.instance, "max_feeds_per_athanor")

      Cyfr.Test.Settings.put("max_feeds_per_athanor", 1)
      assert {:ok, _} = call(ctx, bind_args("feed-1"))
      assert %Prima.Refusal{reason: :feed_cap} = refused(call(ctx, bind_args("feed-2")))

      Cyfr.Test.Settings.put("max_feeds_per_athanor", 0)
      for i <- 2..3, do: assert({:ok, _} = call(ctx, bind_args("feed-#{i}")))
      assert {:ok, 3} = Arca.Test.CronSlots.occupied(actor, "feed")
    end

    test "a feed ceiling the store cannot answer refuses the bind", %{ctx: ctx} do
      Cyfr.Test.Settings.expire("max_feeds_per_athanor")
      Cyfr.Test.Settings.break_store!()

      assert %Prima.Refusal{class: :unavailable} = refused(call(ctx, bind_args("btc")))
    end

    # A profile list or a head the store cannot answer, and a profile row
    # or a head stored damaged: each in the binding's own class and
    # sentence (`Sanctum.Consent.RegistrationBinding.refusal/1`), the class
    # the gate records, and nothing bound.
    @tag :capture_log
    test "a profile list the store cannot answer refuses unavailable", %{ctx: ctx, actor: actor} do
      Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

      binding_refused!(
        ctx,
        :unavailable,
        "the reagent's profiles cannot be read right now — try again"
      )

      Arca.Repo.query!("ALTER TABLE profiles_unavailable RENAME TO profiles")
      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    @tag :capture_log
    test "a head the store cannot answer refuses unavailable", %{ctx: ctx, actor: actor} do
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")

      binding_refused!(
        ctx,
        :unavailable,
        "the profile's consent cannot be read right now — try again"
      )

      Arca.Repo.query!("ALTER TABLE consents_unavailable RENAME TO consents")
      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "a profile row stored damaged refuses corrupt", %{ctx: ctx, actor: actor} do
      {1, _} =
        Arca.Repo.update_all(
          from(p in Arca.Schemas.Profile,
            where: p.athanor_id == ^ctx.athanor_id and p.id == @profile_id
          ),
          set: [kind: "sideways"]
        )

      binding_refused!(
        ctx,
        :corrupt,
        "the profile is damaged and cannot be used — revoke profile #{@profile_id} and grant it again"
      )

      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "a head stored damaged refuses corrupt", %{ctx: ctx, actor: actor} do
      :ok = ConsentFixtures.hand_edit_head!(ctx, @profile_id, scope: "sideways")

      binding_refused!(
        ctx,
        :corrupt,
        "the profile's consent is damaged and cannot be used — " <>
          "revoke profile #{@profile_id} and grant it again"
      )

      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end

    test "refuses a member that lost its slot, creating nothing", %{ctx: ctx, actor: actor} do
      slot = claimant!()
      take_over!(slot)

      assert %Prima.Refusal{class: :not_owner} = refused(call(ctx, bind_args("btc")))
      assert {:ok, []} = CronSchedule.list_feeds(actor)
    end
  end

  # ---------------------------------------------------------------------------
  # list and remove
  # ---------------------------------------------------------------------------

  describe "list" do
    test "answers each live feed's binding, shape, actions and revision, never arguments or values",
         %{ctx: ctx, actor: actor} do
      {:ok, %{binding: btc}} = call(ctx, bind_args("btc"))
      {:ok, %{binding: eth}} = call(ctx, bind_args("eth"))
      {:ok, slot} = Arca.ControlPlane.member_slot(ctx.instance)
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, eth)
      {:ok, _envelope} = Feeds.accept(ctx, eth, 1, %{"price" => 9_876.5}, slot)

      assert {:ok, %{feeds: [first, second]}} = call(ctx, %{"action" => "list"})
      {:ok, shape} = Prima.Canvas.Shape.validate(@price)

      assert %{
               binding: ^btc,
               feed: "btc",
               label: "Feed btc",
               reference: @reference,
               function: "api#quote",
               interval_minutes: 5,
               result_shape: ^shape,
               revision: 0,
               at: nil
             } = first

      assert %{binding: ^eth, feed: "eth", revision: 1, at: at} = second
      assert {:ok, _at, 0} = DateTime.from_iso8601(at)

      assert first.actions == [
               %{name: "refresh", label: "Refresh", kind: "refresh"},
               %{name: "buy", label: "Buy", kind: "run"}
             ]

      assert first |> Map.keys() |> Enum.sort() ==
               ~w(actions at binding feed function interval_minutes label reference result_shape revision)a

      refute inspect([first, second]) =~ "SECRET"
      refute inspect([first, second]) =~ "9876.5"
    end
  end

  describe "remove" do
    test "removes a live feed, and refuses an id that is no live binding of the athanor", %{
      ctx: ctx,
      actor: actor
    } do
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert {:ok, %{removed: true, binding: ^id, feed: "btc"}} =
               call(ctx, %{"action" => "remove", "binding" => id})

      assert {:error, :not_found} = CronSchedule.get_feed(actor, id)

      assert %Prima.Refusal{class: :not_found, message: message} =
               refused(call(ctx, %{"action" => "remove", "binding" => id}))

      assert message == "Feed not found: #{id}"

      {:ok, %{binding: kept}} = call(ctx, bind_args("eth"))

      assert %Prima.Refusal{class: :not_found} =
               refused(call(foreign(ctx), %{"action" => "remove", "binding" => kept}))

      assert {:ok, %{status: "active"}} = CronSchedule.get_feed(actor, kept)
    end
  end

  # ---------------------------------------------------------------------------
  # press
  # ---------------------------------------------------------------------------

  describe "press" do
    test "a refresh press publishes through the fence", %{ctx: ctx, actor: actor} do
      script!([%{"price" => 7.5}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert {:ok, %{binding: ^id, action: "refresh", revision: 1}} = press(ctx, id, "refresh")

      assert_received %FeedPublished{binding: ^id, feed: "btc", revision: 1} = published
      assert published.result == %{"price" => 7.5}
      refute inspect(published) =~ "SECRET"

      assert {:ok, %{feed_fire_seq: 1, feed_result_seq: 1}} = CronSchedule.get_feed(actor, id)

      # The binding's call, its function and arguments, ran under its own
      # profile and pinned version.
      assert [%{input: input}] = ScriptedWorker.calls()
      assert input == %{"function" => "api#quote", "args" => %{"symbol" => "SECRET-btc"}}
    end

    test "a run press publishes nothing", %{ctx: ctx, actor: actor} do
      script!([%{"ordered" => "SECRET-RECEIPT"}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert {:ok, answer} = press(ctx, id, "buy")

      assert %{binding: ^id, action: "buy", status: "completed", execution_id: "exec_" <> _} =
               answer

      refute inspect(answer) =~ "SECRET"

      assert [%{input: input}] = ScriptedWorker.calls()
      assert input == %{"function" => "api#buy", "args" => %{"qty" => "SECRET-QTY"}}

      refute_received %FeedPublished{}

      assert {:ok, %{feed_fire_seq: 0, feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, id)
    end

    test "after a rebind with different arguments, a press naming the old binding refuses", %{
      ctx: ctx,
      actor: actor
    } do
      script!([%{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, %{binding: old}} = call(ctx, bind_args("btc"))
      {:ok, _} = call(ctx, %{"action" => "remove", "binding" => old})

      {:ok, %{binding: new}} =
        call(ctx, bind_args("btc", %{"args" => %{"symbol" => "SECRET-other"}}))

      refute new == old

      assert %Prima.Refusal{class: :not_found, message: message} =
               refused(press(ctx, old, "refresh"))

      assert message == "Feed not found: #{old}"
      assert ScriptedWorker.calls() == []
      refute_received %FeedPublished{}
      assert {:ok, %{feed_fire_seq: 0}} = CronSchedule.get_feed(actor, new)
    end

    test "refuses an unknown action and another athanor's binding, running nothing", %{ctx: ctx} do
      script!([%{"price" => 1.0}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert %Prima.Refusal{class: :not_found, message: "Action not found: sell"} =
               refused(press(ctx, id, "sell"))

      assert %Prima.Refusal{class: :not_found, message: message} =
               refused(press(foreign(ctx), id, "refresh"))

      assert message == "Feed not found: #{id}"
      assert ScriptedWorker.calls() == []
    end

    test "a run action that names a pick runs with the press's picked value as its argument", %{
      ctx: ctx
    } do
      script!([%{"ordered" => "SECRET-RECEIPT"}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc", %{"actions" => [picked_action()]}))

      assert {:ok, %{binding: ^id, action: "buy", status: "completed"}} =
               call(ctx, %{
                 "action" => "press",
                 "binding" => id,
                 "action_name" => "buy",
                 "pick" => "lisbon"
               })

      assert [%{input: input}] = ScriptedWorker.calls()

      assert input == %{
               "function" => "api#buy",
               "args" => %{"qty" => "SECRET-QTY", "venue" => "lisbon"}
             }
    end

    test "a pick is given exactly when the action names one, a refresh never, and refused before anything runs",
         %{ctx: ctx, actor: actor} do
      script!([%{"price" => 1.0}])
      watch_feeds(actor)

      {:ok, %{binding: id}} =
        call(ctx, bind_args("btc", %{"actions" => [refresh_action(), picked_action()]}))

      {:ok, %{binding: plain}} = call(ctx, bind_args("eth"))

      for {binding, action, pick, sentence} <- [
            {id, "refresh", "lisbon", "action refresh takes no pick"},
            {plain, "buy", "lisbon", "action buy takes no pick"},
            {id, "buy", nil, "action buy takes a pick, which fills venue"}
          ] do
        args = %{"action" => "press", "binding" => binding, "action_name" => action}
        args = if pick, do: Map.put(args, "pick", pick), else: args

        assert %Prima.Refusal{class: :invalid_argument, message: ^sentence} =
                 refused(call(ctx, args))
      end

      assert ScriptedWorker.calls() == []
      refute_received %FeedPublished{}

      for binding <- [id, plain] do
        assert {:ok, %{feed_fire_seq: 0, feed_result_seq: 0}} =
                 CronSchedule.get_feed(actor, binding)
      end
    end

    test "a failed run answers the run's own refusal and publishes nothing", %{
      ctx: ctx,
      actor: actor
    } do
      script!([{:error, "upstream gone"}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert %Prima.Refusal{message: message} = refused(press(ctx, id, "refresh"))
      refute message =~ "the result was refused"
      refute_received %FeedPublished{}
      assert {:ok, %{feed_result_seq: 0, feed_result: nil}} = CronSchedule.get_feed(actor, id)
    end
  end

  # ---------------------------------------------------------------------------
  # Publication
  # ---------------------------------------------------------------------------

  describe "publication" do
    test "an accepted result is broadcast after its commit", %{ctx: ctx, actor: actor} do
      script!([%{"price" => 3.25}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      test = self()

      # A subscriber that reads the row the moment it hears the event.
      spawn_link(fn ->
        :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feeds(actor))
        send(test, :watching)

        receive do
          %FeedPublished{} = published ->
            {:ok, row} = CronSchedule.get_feed(actor, published.binding)
            send(test, {:heard, published, row})
        end
      end)

      assert_receive :watching
      assert {:ok, %{revision: 1}} = press(ctx, id, "refresh")

      assert_receive {:heard, %FeedPublished{binding: ^id, revision: 1} = published, row}, 5_000
      assert row.feed_result_seq == 1
      assert {:ok, published.result} == Prima.Json.decode(row.feed_result)
    end

    test "a refused result broadcasts nothing", %{ctx: ctx, actor: actor} do
      script!([%{"price" => "SECRET-high"}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               refused(press(ctx, id, "refresh"))

      assert message ==
               ~s(the result was refused at "/price": ) <>
                 Prima.Feed.reasons()["type"]

      refute message =~ "SECRET"
      refute_received %FeedPublished{}

      assert {:ok, %{feed_fire_seq: 1, feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, id)
    end

    test "a result shaped like an envelope is kept as answered, refused by the shape alone", %{
      ctx: ctx
    } do
      script!([{:output, %{"status" => 503, "data" => %{"price" => 1}}}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               refused(press(ctx, id, "refresh"))

      assert message ==
               ~s(the result was refused at "/data": ) <> Prima.Feed.reasons()["unknown_field"]
    end

    test "another athanor's subscriber hears nothing", %{ctx: ctx, actor: actor} do
      script!([%{"price" => 2.0}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      other =
        Prima.Actor.in_athanor(
          ctx.instance,
          "ath_feed_other_#{System.unique_integer([:positive])}"
        )

      test = self()

      stranger =
        spawn_link(fn ->
          :ok = Cyfr.Bus.subscribe(other, Cyfr.Bus.feeds(other))
          send(test, :watching)

          receive do
            :look -> send(test, {:held, Process.info(self(), :messages)})
          end
        end)

      assert_receive :watching
      assert {:ok, %{revision: 1}} = press(ctx, id, "refresh")
      assert_received %FeedPublished{binding: ^id}

      # The publish was sent from this process before it answered, so
      # anything it delivered elsewhere is queued before the look.
      send(stranger, :look)
      assert_receive {:held, {:messages, []}}
    end

    test "a stale press result broadcasts nothing", %{ctx: ctx, actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      pressing = Task.async(fn -> press(ctx, id, "refresh") end)
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # A later claim's result is accepted while the press runs.
      {:ok, slot} = Arca.ControlPlane.member_slot(ctx.instance)
      {:ok, 2} = CronSchedule.claim_feed_seq(actor, id)
      {:ok, _envelope} = Feeds.accept(ctx, id, 2, %{"price" => 2.0}, slot)

      send(worker, :continue)

      assert %Prima.Refusal{class: :conflict, message: message} =
               refused(Task.await(pressing, 10_000))

      assert message == "a newer result of feed btc was accepted"
      refute_received %FeedPublished{}
      assert {:ok, %{feed_result_seq: 2}} = CronSchedule.get_feed(actor, id)
    end

    test "a press whose feed is removed during the run refuses not_found and broadcasts nothing",
         %{ctx: ctx, actor: actor} do
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      pressing = Task.async(fn -> press(ctx, id, "refresh") end)
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      assert {:ok, _removed} = CronSchedule.remove_feed(actor, id)
      send(worker, :continue)

      assert %Prima.Refusal{class: :not_found, message: message} =
               refused(Task.await(pressing, 10_000))

      assert message == "Feed not found: #{id}"
      refute_received %FeedPublished{}

      assert {:ok, %{status: "deleted", feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_for_daemon(ctx.instance, id)
    end

    test "a stale member's accepted-looking result broadcasts nothing", %{ctx: ctx, actor: actor} do
      slot = claimant!()
      script!([{:probe, self()}, %{"price" => 1.0}])
      watch_feeds(actor)
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))

      pressing = Task.async(fn -> press(ctx, id, "refresh") end)
      assert_receive {:scripted_probe, worker, _execution_id}, 10_000

      # Taken over while the run is in flight: the result is valid, and
      # only the acceptance's own fence refuses it.
      take_over!(slot)
      send(worker, :continue)

      assert %Prima.Refusal{class: :not_owner} = refused(Task.await(pressing, 10_000))
      refute_received %FeedPublished{}

      assert {:ok, %{feed_result_seq: 0, feed_result: nil}} =
               CronSchedule.get_feed(actor, id)
    end
  end

  # ---------------------------------------------------------------------------
  # The refreshes
  # ---------------------------------------------------------------------------

  describe "the refreshes" do
    test "a feed's is its last accepted envelope, by name, in its shape", %{
      ctx: ctx,
      actor: actor
    } do
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      {:ok, _} = call(ctx, bind_args("eth"))
      assert {:ok, []} = Feeds.latest(ctx, "btc")

      {:ok, slot} = Arca.ControlPlane.member_slot(ctx.instance)
      {:ok, 1} = CronSchedule.claim_feed_seq(actor, id)
      {:ok, accepted} = Feeds.accept(ctx, id, 1, %{"price" => 4.0}, slot)

      assert {:ok, [^accepted]} = Feeds.latest(ctx, "btc")
      assert {:ok, []} = Feeds.latest(ctx, "eth")
      assert {:ok, []} = Feeds.latest(ctx, "nobody")
      assert {:ok, []} = Feeds.latest(foreign(ctx), "btc")

      {:ok, {_feed, stream}} = Sanctum.Catalog.lookup_stream("feed.results")
      assert :ok = Prima.Canvas.Shape.check(stream.shape, accepted)
    end

    test "the runs' is the athanor's newest runs as their last change, in its shape", %{
      ctx: ctx
    } do
      script!([%{"price" => 1.0}, %{"ok" => true}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      {:ok, _} = press(ctx, id, "refresh")
      {:ok, %{execution_id: ran}} = press(ctx, id, "buy")

      {:ok, {_feed, stream}} = Sanctum.Catalog.lookup_stream("runs.changes")
      assert {:ok, items} = Feed.recent_runs(ctx, nil)
      changes = Enum.map(items, &on_the_wire(stream, &1))

      assert length(changes) == 2
      assert %{"kind" => "completed", "reference" => @pinned, "error" => nil} = List.last(changes)
      assert List.last(changes)["execution_id"] == ran
      assert Enum.all?(changes, &(Map.keys(&1) |> Enum.sort() == Enum.sort(stream.projection)))
      for change <- changes, do: assert(:ok = Prima.Canvas.Shape.check(stream.shape, change))

      assert {:ok, []} = Feed.recent_runs(foreign(ctx), nil)
      assert {:error, :no_athanor} = Feed.recent_runs(%{ctx | athanor_id: nil}, nil)
    end

    test "the runs' lists a turn's run as any run: a turn is no run, and roots none",
         %{ctx: ctx} do
      script!([%{"ok" => true}])
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      {:ok, %{execution_id: ran}} = press(ctx, id, "buy")

      # A run a turn started: a root of its own, naming its turn.
      run =
        Opus.Record.new(ctx, @pinned, %{"function" => "api#run", "args" => %{}},
          function: "api#run",
          turn_id: "turn_feed"
        )

      :ok = Opus.Record.write_started(ctx, run)

      assert {:ok, items} = Feed.recent_runs(ctx, nil)
      assert Enum.map(items, & &1.execution_id) == [ran, run.id]
      assert {:ok, listed} = Opus.Record.list(ctx)
      assert Enum.all?(listed, &(&1.kind == "reagent"))
    end

    test "the runs' carries a failed run's error as the live failure carried it: a class and its cause",
         %{ctx: ctx, actor: actor} do
      long = String.duplicate("é", 150)
      script!([{:error, "upstream gone"}, {:error, long}])
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      {:error, _} = press(ctx, id, "refresh")
      {:error, _} = press(ctx, id, "refresh")

      {:ok, {_feed, stream}} = Sanctum.Catalog.lookup_stream("runs.changes")
      live = live_failures(2) |> Enum.map(&on_the_wire(stream, Map.from_struct(&1)))
      assert {:ok, items} = Feed.recent_runs(ctx, nil)
      refreshed = Enum.map(items, &on_the_wire(stream, &1))

      for %{"execution_id" => execution_id} = failed <- refreshed do
        assert %{"kind" => "failed", "error" => %{"class" => class, "cause" => cause} = error} =
                 failed

        assert Map.keys(error) |> Enum.sort() == ["cause", "class"]
        assert class in Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
        assert cause in Enum.map(Cyfr.Bus.Execution.causes(), &Atom.to_string(elem(&1, 0)))
        assert :ok = Prima.Canvas.Shape.check(stream.shape, failed)

        assert %{"error" => ^error} = Enum.find(live, &(&1["execution_id"] == execution_id)),
               "the refreshed error differs from the live one"
      end

      # Neither the reagent's words nor the long sentence travel.
      refute Jason.encode!(refreshed ++ live) =~ "upstream gone"
      refute Jason.encode!(refreshed ++ live) =~ "é"
    end

    test "the runs' reads a stored failure in the class it failed in, as the live one did, with its times",
         %{ctx: ctx, actor: actor, digest: digest} do
      # A run whose output passes its limit fails `rate_limited`, a class
      # of the run's own refusal rather than a reagent's sentence.
      consented!(ctx, digest, %{"max_response_size" => 64})
      script!([{:output, %{"status" => 200, "data" => String.duplicate("x", 256)}}])
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))
      {:ok, %{binding: id}} = call(ctx, bind_args("btc"))
      {:error, _} = press(ctx, id, "buy")

      {:ok, {_feed, stream}} = Sanctum.Catalog.lookup_stream("runs.changes")
      [live] = live_failures(1) |> Enum.map(&on_the_wire(stream, Map.from_struct(&1)))

      # The stream reopens: its refresh reads the stored row.
      assert {:ok, items} = Feed.recent_runs(ctx, nil)

      [refreshed] =
        items |> Enum.map(&on_the_wire(stream, &1)) |> Enum.filter(&(&1["kind"] == "failed"))

      assert %{
               "execution_id" => execution_id,
               "error" => %{"class" => "rate_limited", "cause" => "rate_limited"},
               "started_at" => started_at,
               "ended_at" => ended_at
             } = refreshed

      assert unstamped(refreshed) == unstamped(live)
      assert {:ok, %Opus.Record{error_class: :rate_limited}} = Opus.Record.get(ctx, execution_id)

      {:ok, started, 0} = DateTime.from_iso8601(started_at)
      {:ok, ended, 0} = DateTime.from_iso8601(ended_at)
      assert DateTime.compare(started, ended) in [:lt, :eq]
      assert :ok = Prima.Canvas.Shape.check(stream.shape, refreshed)
    end
  end

  describe "the wire's run events" do
    test "are a running run's and an ended run's payloads, in the stream's shape and projection",
         %{actor: actor} do
      vectors = @wire |> File.read!() |> Jason.decode!()
      events = for %{"event" => event} <- vectors["stream_events"]["runs.changes"], do: event
      assert Enum.map(events, & &1["kind"]) == ["started", "failed"]

      {:ok, {_feed, stream}} = Sanctum.Catalog.lookup_stream("runs.changes")
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))

      for event <- events do
        assert Enum.sort(Map.keys(event)) == Enum.sort(stream.projection)
        assert :ok = Shape.check(stream.shape, event)

        # The payload the run's lifecycle telemetry makes of its record,
        # as the stream delivers it live.
        :ok = emit(vector_record(actor, event))

        assert_receive %Cyfr.Bus.Execution{} = payload, 5_000
        told = on_the_wire(stream, Map.from_struct(payload))

        # Whether Retry runs it is read from its closed attempt
        # (`Opus.Record.retriable/1`), which this record has none of, so it
        # reads no Retry; a real run's is `Opus.ProviderRetryTest`'s.
        assert told["retryable"] == false

        assert Map.delete(unstamped(told), "retryable") ==
                 Map.delete(unstamped(event), "retryable")

        assert is_integer(told["revision"]) and is_binary(told["at"])
      end
    end
  end

  # The record a vector's event is the payload of: the fields the event
  # names, its error kept as a sentence under the event's class.
  defp vector_record(actor, event) do
    {:ok, started_at, 0} = DateTime.from_iso8601(event["started_at"])

    ended_at =
      with ended when is_binary(ended) <- event["ended_at"],
           {:ok, at, 0} <- DateTime.from_iso8601(ended),
           do: at

    %Opus.Record{
      id: event["execution_id"],
      instance: actor.instance,
      athanor_id: actor.athanor_id,
      user_id: "local|local|vector",
      reference: event["reference"],
      function: event["function"],
      parent_execution_id: event["parent_execution_id"],
      status: String.to_existing_atom(event["kind"]),
      started_at: started_at,
      completed_at: ended_at,
      duration_ms: event["duration_ms"],
      error: event["error"] && "Execution failed: a sentence that never travels",
      error_class: event["error"] && String.to_existing_atom(event["error"]["class"]),
      admitted: %{
        call_id: nil,
        origin: event["origin"] && String.to_existing_atom(event["origin"])
      }
    }
  end

  defp emit(%Opus.Record{status: :started} = record), do: Opus.Telemetry.execute_start(record)

  defp emit(%Opus.Record{status: :failed} = record),
    do: Opus.Telemetry.execute_exception(record, record.error)

  # A refresh item or a live payload as a canvas reads it: projected by the
  # grant and passed through JSON.
  # A change as a canvas reads it, its delivery stamp aside: the time a
  # change is told is the teller's.
  defp unstamped(data), do: Map.drop(data, ~w(revision at))

  defp on_the_wire(stream, payload) do
    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: nil,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_wire"
    }

    grant |> Prima.StreamGrant.project(payload) |> wire()
  end

  defp live_failures(0), do: []

  defp live_failures(n) do
    assert_receive %Cyfr.Bus.Execution{kind: :failed} = failed, 10_000
    [failed | live_failures(n - 1)]
  end

  defp wire(data), do: data |> Jason.encode!() |> Jason.decode!()

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp operations do
    [tool] = Feed.tools()
    Map.new(tool.operations, &{&1.action, &1})
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("feed", ctx, args)

  defp press(ctx, binding, action),
    do: call(ctx, %{"action" => "press", "binding" => binding, "action_name" => action})

  # A bind through the gate refused in `class` with the binding's
  # `sentence`, and the gate's one record of it failed in that class.
  defp binding_refused!(ctx, class, sentence) do
    assert bind_decisions(ctx) == []

    assert %Prima.Refusal{class: ^class, message: message} =
             refused(call(ctx, bind_args("btc")))

    assert message == "profile binding refused: " <> sentence
    assert bind_decisions(ctx) == [{"admitted", "failed", Atom.to_string(class)}]
  end

  defp bind_decisions(ctx) do
    Arca.Repo.all(
      from(d in Arca.Schemas.DecisionLog,
        where: d.athanor_id == ^ctx.athanor_id and d.tool == "feed" and d.action == "bind",
        select: {d.admission, d.completion, d.completion_class}
      )
    )
  end

  # A refused answer as every surface renders it: its class and sentence
  # (`Sanctum.Refusals.classify/1`).
  defp refused({:error, reason}), do: Sanctum.Refusals.classify(reason)

  defp refresh_action, do: %{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"}

  # A run action whose press's picked value fills `venue`.
  defp picked_action do
    %{
      "name" => "buy",
      "label" => "Buy",
      "kind" => "run",
      "function" => "api#buy",
      "args" => %{"qty" => "SECRET-QTY"},
      "pick" => "venue"
    }
  end

  defp bind_args(name, overrides \\ %{}) do
    Map.merge(
      %{
        "action" => "bind",
        "name" => name,
        "label" => "Feed #{name}",
        "reference" => @reference,
        "profile_id" => @profile_id,
        "function" => "api#quote",
        "args" => %{"symbol" => "SECRET-#{name}"},
        "interval_minutes" => 5,
        "actions" => [
          %{"name" => "refresh", "label" => "Refresh", "kind" => "refresh"},
          %{
            "name" => "buy",
            "label" => "Buy",
            "kind" => "run",
            "function" => "api#buy",
            "args" => %{"qty" => "SECRET-QTY"}
          }
        ]
      },
      overrides
    )
  end

  # The same person's context, focused on another athanor.
  defp foreign(ctx),
    do: %{ctx | athanor_id: "ath_feed_foreign", user_id: "local|local|feed-stranger"}

  defp watch_feeds(actor), do: :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.feeds(actor))

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @reference, script: items})

  # The reagent, its `api#quote` function's result shape declared.
  defp published!(ctx) do
    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "markets",
          version: "1.0.0",
          manifest: Jason.encode!(%{"results" => %{"api#quote" => @price}})
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    entry.release_digest
  end

  defp consented!(ctx, release_digest, limits \\ %{}) do
    profile = %{
      id: @profile_id,
      kind: :owner,
      source_ref: @reference,
      label: "default",
      status: :active
    }

    :ok =
      ConsentFixtures.seed_head!(ctx, profile, %{
        id: "consent-#{@profile_id}",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-#{@profile_id}",
        commit_digest: "sha256:commit-#{@profile_id}",
        resolved_policy:
          Jason.encode!(%{
            "canonical" => "jcs-1",
            "nodes" => %{
              @reference => %{
                "limits" => AuthorityFixtures.limits_map(limits),
                "edges" => %{"@ingress" => %{}}
              }
            }
          }),
        activation: %{@reference => release_digest},
        vault_refs: []
      })
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave a
  # write's live check nothing to check. Restored when the case ends.
  defp claimant! do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.Lease.keep!(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-feed-tool-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    # An opening acts once declared open: admissions and claims ask it.
    :ok = Arca.ControlPlane.declare_open(instance)
    slot
  end

  # A successor takes the slot over after this member read it: this member
  # still believes it holds it, so only a write's own live check stands
  # between it and the row.
  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [owner: node <> "#boot_b", generation: generation + 1]
      )

    :ok
  end
end
