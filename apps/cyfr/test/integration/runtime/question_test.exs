# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.QuestionTest do
  @moduledoc """
  A reagent's ask, end to end: the question probe
  (`tests/wasm/question_probe`) run by the runtime in a runner of its own,
  over the suite's wire (`Cyfr.Test.TwoServices`), through CYFR's host
  (`Opus.Host.Question`) to `Sanctum.Questions`, and answered by its
  person through `question.answer`.

  The probe asks before each statement it is handed and reports what it
  was told. A person's allow and deny reach it. A run nobody watches (one
  over the API, a schedule's, a webhook's) stops at its first ask no
  answer covers: it ends failed with `Opus.Close.stopped_at_line/2`'s
  sentence and its question stays `left` on its recipient's screens, past
  the run's purge, until an answer closes it; an "always" there lets the
  next run through. A webhook's question is its creator's to answer. An
  undeclared action is told `invalid`, and an ask
  whose answer is lost twice `unavailable`, while its card stays until the
  run ends. A lost opening answer is asked again and opens one question;
  an ask past its root's allowance is admitted once there is room, and a
  retry of an admitted ask spends nothing; two admissions of one key at
  once leave one question and take the allowance once. A stop racing an
  allow hands the ended attempt nothing. A stop, a lapse and the run's
  deadline each end the wait and announce the fact that ended it, and the
  deadline a question carries is never later than the runner's end of the
  run. A child asks under its own release and spends its root's
  allowance, however deep it runs, and waits on its card under a watched
  root; a child of an unwatched root that stops at its ask ends the root
  with it. A child its parent's manifest does not declare is refused, and
  asks nothing. A dispensed credential is masked in the summary and the
  operation.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Cyfr.Test.{AttemptFixtures, Guests, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe

  @moduletag timeout: 300_000

  @probe Path.expand(
           "../../../../../tests/wasm/question_probe/question_probe.wasm",
           __DIR__
         )
  @probe_wit Path.expand("../../../../../tests/wasm/question_probe/wit", __DIR__)
  # The probe of every import, which sleeps and fetches as it is told.
  @imports_probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @imports_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)

  @asks [
    %{"name" => "delete_table", "title" => "delete a table"},
    %{"name" => "delete_rows", "title" => "delete rows from a table"}
  ]

  @limits %{
    "timeout" => "1m",
    "max_memory_bytes" => 67_108_864,
    "max_request_size" => 1_048_576,
    "max_response_size" => 5_242_880,
    "rate_limit" => %{"requests" => 10_000, "window" => "1m"}
  }

  @events [
    [:cyfr, :sanctum, :question, :opened],
    [:cyfr, :sanctum, :question, :answered],
    [:cyfr, :sanctum, :question, :expired],
    [:cyfr, :sanctum, :question, :withdrawn]
  ]

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)

    %{ctx: ctx} = person = person!()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    test = self()

    :telemetry.attach_many(
      {__MODULE__, test},
      @events,
      fn event, _measurements, meta, _config ->
        send(test, {:question, List.last(event), meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, test}) end)
    Map.put(person, :ref, publish!(ctx, "question-probe"))
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  # A person with their own athanor and a signed-in session there: their
  # page's context, which starts a run and answers its card.
  defp person! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|asker-#{n}",
        provider: "github",
        email: "asker#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)
    _account = Sanctum.TestContext.account!(user.id)

    instance = Arca.Test.SuiteBoot.instance()

    built =
      Sanctum.Context.build(
        instance: instance,
        user_id: user.id,
        email: user.email,
        provider: "passkey",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{ctx: Sanctum.TestContext.via(ctx, :prism)}
  end

  # The probe, published as the person's own reagent declaring its two
  # actions; `needs` and `caps` as `opts` name them, `extra` bytes after
  # its artifact make another artifact of it, and `exact: true` publishes
  # it under `name` itself.
  defp publish!(ctx, name, opts \\ []) do
    name =
      if Keyword.get(opts, :exact),
        do: name,
        else: "#{name}-#{System.unique_integer([:positive])}"

    manifest =
      %{
        "name" => name,
        "version" => "1.0.0",
        "publisher" => "local",
        "asks" => Keyword.get(opts, :asks, @asks),
        "needs" => Keyword.get(opts, :needs, %{}),
        "caps" =>
          Map.merge(
            %{"limits" => Map.merge(@limits, Keyword.get(opts, :limits, %{}))},
            Keyword.get(opts, :caps, %{})
          )
      }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe) <> Keyword.get(opts, :extra, ""),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Probe.wit_unit_files(@probe_wit)
      )

    "r:local." <> name
  end

  # A root of the probe handed `statements`, run by the runtime in a task:
  # its id and the task, which answers what `Opus.run_root/4` answered.
  # `opts` are the run's as its ingress passes them (a schedule's
  # `schedule_id:`, a webhook's `caller:`), and may name its
  # `execution_id:`.
  defp start!(ctx, ref, statements, opts \\ [])

  defp start!(ctx, ref, statements, opts) when is_list(statements),
    do: start!(ctx, ref, run_call(statements), opts)

  defp start!(ctx, ref, input, opts) when is_map(input) do
    {id, opts} = Keyword.pop_lazy(opts, :execution_id, &Prima.UUID7.execution_id/0)
    callers = [self() | Process.get(:"$callers", [])]

    task =
      Task.async(fn ->
        Process.put(:"$callers", callers)
        Opus.run_root(ctx, pinned(ref), input, [execution_id: id] ++ opts)
      end)

    {id, task}
  end

  # A schedule of the person's that runs `ref`, due now, whose every
  # claim moves its cursor to the claim's time, so the next claim is due
  # too; its occurrences may overlap.
  defp schedule!(ctx, ref) do
    {:ok, schedule} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: "question-#{System.unique_integer([:positive])}",
        cron_expression: Cyfr.Test.Cron.hourly_away(),
        reference: ref,
        resolved_reference: pinned(ref),
        next_run_at: DateTime.add(DateTime.utc_now(), -1, :second),
        concurrency: "allow",
        cap: 1_000
      })

    schedule
  end

  # A fire of `schedule` as the scheduler makes one
  # (`Opus.Schedules.Scheduler`): an occurrence claimed, then the probe
  # handed `statements` under the schedule's origin, running that
  # occurrence; as `start!/4` answers.
  defp fire!(ctx, schedule, statements) do
    {:ok, row} = Arca.CronSchedule.get_for_daemon(ctx.instance, schedule.id)
    {:ok, owner} = Arca.ControlPlane.owner(ctx.instance)

    cadence = %{
      next_after: fn _due -> {:ok, DateTime.utc_now()} end,
      missed_bound_ms: Opus.Schedules.Scheduler.missed_bound_ms()
    }

    {:ok, occurrence} = Arca.ScheduleOccurrences.claim(ctx.instance, row, owner, cadence)

    scheduled =
      Sanctum.Context.for_scheduled(ctx.instance, ctx.user_id, athanor_id: ctx.athanor_id)

    start!(scheduled, row.reference, statements,
      schedule_id: schedule.id,
      occurrence_id: occurrence.id,
      retention_class: "schedule"
    )
  end

  # The call document of the probe's `api#run`, asking before each of
  # `statements`.
  defp slot_key(ctx), do: Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)

  defp run_call(statements),
    do: %{"function" => "api#run", "args" => %{"statements" => statements}}

  # A reference pinned at 1.0.0, unless it names its version.
  defp pinned(ref) do
    if length(String.split(ref, ":")) == 3, do: ref, else: ref <> ":1.0.0"
  end

  # What the probe reported for each statement, as its runner completed
  # its run.
  defp answers!(id, task) do
    Task.await(task, 120_000)
    TwoServices.settled!()

    assert [%{args: %{"outcome" => %{"output" => output}}}] = TwoServices.calls(:complete, id)
    Enum.map(output, & &1["answer"])
  end

  defp opened! do
    assert_receive {:question, :opened, %{ref: ref}}, 60_000
    ref
  end

  defp answer(ctx, ref, effect, lasts \\ "once") do
    Sanctum.Gate.call_external("question", ctx, %{
      "action" => "answer",
      "ref" => ref,
      "answer" => %{"effect" => effect, "lasts" => lasts}
    })
  end

  # A run that stopped at its first ask no answer covers: it answered its
  # caller the one sentence, classed as a question's stop and naming the
  # reagent that asked, completed nothing, and its row ended failed with
  # that sentence. A runner whose guest was still running when CYFR
  # ended its run (a root a child ended) may forward the guest's end after
  # it: CYFR refuses it as ended.
  defp stopped!(id, task) do
    assert {:error, %Prima.Refusal{class: :confirmation_required, message: stopped}} =
             Task.await(task, 120_000)

    assert [%{reagent_ref: asker, line: text}] =
             Arca.Repo.all(
               from(q in Arca.Schemas.Question,
                 where: q.root_execution_id == ^id and q.state == "left"
               )
             )

    {:ok, line} = Prima.Question.Line.decode(text)
    assert stopped == Opus.Close.stopped_at_line(asker, line)
    TwoServices.settled!()

    ended = %{"v" => 4, "error" => "ended"}
    assert Enum.reject(TwoServices.calls(:complete, id), &(&1.answer == ended)) == []

    assert %{status: "failed", error_message: ^stopped} =
             Arca.Repo.get!(Arca.Schemas.Execution, id)
  end

  defp questions(id) do
    Arca.Repo.all(
      from(q in Arca.Schemas.Question, where: q.execution_id == ^id, order_by: q.ask_no)
    )
  end

  defp question!(ref), do: Arca.Repo.get!(Arca.Schemas.Question, ref)

  # The root's ask allowance on this member as the limiter holds it: its
  # count and how long its window has been open.
  @rate_table :cyfr_rate_limiter
  defp allowance_key(ctx, id), do: {:question, ctx.athanor_id, id}

  defp spent(ctx, id) do
    case :ets.lookup(@rate_table, allowance_key(ctx, id)) do
      [{_key, count, _started}] -> count
      [] -> 0
    end
  end

  # The allowance full, its window closing `closes_in_ms` from now.
  defp fill_allowance!(ctx, id, closes_in_ms) do
    started = System.monotonic_time(:millisecond) - (60_000 - closes_in_ms)
    :ets.insert(@rate_table, {allowance_key(ctx, id), 60, started})
  end

  # The first `n` calls of `callback` the run made, once the wire has
  # recorded them: a wait still on the wire never settles it.
  defp recorded!(callback, id, n, tries \\ 300) do
    case TwoServices.calls(callback, id) do
      calls when length(calls) >= n ->
        Enum.take(calls, n)

      _fewer when tries > 0 ->
        # sleep-ok: poll interval of recorded!'s bounded wait (300 tries) for the wire to record
        # the calls
        Process.sleep(100)
        recorded!(callback, id, n, tries - 1)

      calls ->
        flunk("#{length(calls)} #{callback} calls recorded, #{n} awaited")
    end
  end

  # The wire's answers to the run's waits, as CYFR wrote them.
  defp wait_answers(id), do: for(call <- TwoServices.calls(:question_wait, id), do: call.answer)

  # ---------------------------------------------------------------------------
  # Answers
  # ---------------------------------------------------------------------------

  test "the person's allow and deny reach the reagent, each on its own card", %{
    ctx: ctx,
    ref: ref
  } do
    {id, task} = start!(ctx, ref, ["DROP TABLE users", "DELETE FROM users WHERE id = 1"])

    first = opened!()
    assert {:ok, %{state: "allowed"}} = answer(ctx, first, "allow")
    second = opened!()
    assert {:ok, %{state: "denied"}} = answer(ctx, second, "deny")

    assert answers!(id, task) == ~w(allowed denied)

    assert [one, two] = questions(id)
    assert {one.ref, one.ask_no, one.line, one.state} == {first, 1, "ask delete_table", "allowed"}
    assert {two.ref, two.ask_no, two.line, two.state} == {second, 2, "ask delete_rows", "denied"}
    assert one.summary == "drop the table users"
    assert one.operation == "DROP TABLE users"
    assert one.caller == "person"
    refute one.masked
    assert one.reagent_ref == ref <> ":1.0.0"
    assert one.release_digest =~ ~r/\Asha256:[0-9a-f]{64}\z/
    assert one.decided_by == ctx.user_id
  end

  test "a run over the API stops at its first ask no answer covers, its question left, and " <>
         "an undeclared action is invalid",
       %{ctx: ctx, ref: ref} do
    programmatic = Sanctum.TestContext.via(ctx, :api)

    {id, task} =
      start!(programmatic, ref, ["DROP TABLE users", "DELETE FROM users WHERE id = 1"])

    stopped!(id, task)

    # Its first ask is left for its person and announced to their screens,
    # and nothing after it was asked.
    assert [%{ask_no: 1, state: "left", line: "ask delete_table", user_id: user_id} = left] =
             questions(id)

    assert user_id == ctx.user_id
    left_ref = left.ref
    assert_receive {:question, :opened, %{ref: ^left_ref}}

    # A release whose manifest leaves delete_rows out is told its ask under
    # that action is invalid, and the ask leaves no row.
    tables_only = publish!(ctx, "question-probe-tables", asks: [hd(@asks)])
    {id, task} = start!(ctx, tables_only, ["DELETE FROM users WHERE id = 1"])
    assert answers!(id, task) == ~w(invalid)
    assert questions(id) == []
    refute_received {:question, :opened, _meta}
  end

  test "a scheduled run stops at its ask, its question left past the run's purge until its " <>
         "creator's always closes it and lets the next fire through",
       %{ctx: ctx, ref: ref} do
    schedule = schedule!(ctx, ref)
    {id, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    stopped!(id, task)

    # Its question is its creator's, asked for the schedule as its caller.
    assert [%{state: "left", line: "ask delete_table", user_id: user_id, caller: caller} = left] =
             questions(id)

    assert user_id == ctx.user_id
    assert caller == "schedule:" <> schedule.id

    # The run's purge, as retention takes it (its payloads released
    # first), leaves its question waiting.
    actor = Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id)
    assert {:ok, []} = Arca.ExecutionPayloads.release(actor, [id])

    assert {:ok, 1} =
             Arca.Execution.delete_ids(ctx.instance, [id], athanor_id: ctx.athanor_id)

    assert question!(left.ref).state == "left"

    # Its creator's always is a standing answer, and the question goes.
    assert {:ok, _} = answer(ctx, left.ref, "allow", "always")
    assert Arca.Repo.get(Arca.Schemas.Question, left.ref) == nil

    # The next fire passes the line its always covers.
    {next, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    assert answers!(next, task) == ~w(allowed)
  end

  # A reagent that stops registering without its person uninstalling it
  # (its version's folder deleted, as the Files page deletes one) takes
  # neither its schedule nor its person's standing answers
  # (`Compendium.Registry`): the same bytes back, a line an Always covered
  # runs with no card.
  test "a schedule and its creator's always outlive their reagent's folder deleted: " <>
         "the same bytes back, its next fire runs covered",
       %{ctx: ctx, ref: ref} do
    "r:local." <> name = ref
    schedule = schedule!(ctx, ref)
    {id, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    stopped!(id, task)
    assert [%{state: "left"} = left] = questions(id)
    assert {:ok, _} = answer(ctx, left.ref, "allow", "always")

    {covered, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    assert answers!(covered, task) == ~w(allowed)

    unit = Compendium.EntryPath.version_dir("r", "local", name, "1.0.0")
    :ok = Arca.delete_tree(Sanctum.Context.actor(ctx), unit)

    assert {:error, :not_found} =
             Compendium.Registry.get(ctx, name, "1.0.0", "local", "r")

    assert ^ref = publish!(ctx, name, exact: true)

    {again, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    assert answers!(again, task) == ~w(allowed)
    assert Enum.map(questions(again), & &1.state) == ~w(allowed)
  end

  # A standing answer matches its line by the action's name and title alone, so a reagent
  # changed in place under them keeps it; making such a change ask again is a decision.
  for {what, opts} <- [
        {"another artifact", [extra: <<0, 9, 3, "s3x", "v2new">>]},
        {"other capabilities", [limits: %{"timeout" => "45s"}]}
      ] do
    test "a reagent back with #{what} after its folder went is still covered by the Always " <>
           "given before (matching is by the line's words)",
         %{ctx: ctx, ref: ref} do
      "r:local." <> name = ref
      schedule = schedule!(ctx, ref)
      {id, task} = fire!(ctx, schedule, ["DROP TABLE users"])
      stopped!(id, task)
      assert [%{state: "left"} = left] = questions(id)
      assert {:ok, _} = answer(ctx, left.ref, "allow", "always")

      unit = Compendium.EntryPath.version_dir("r", "local", name, "1.0.0")
      :ok = Arca.delete_tree(Sanctum.Context.actor(ctx), unit)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, name, "1.0.0", "local", "r")

      assert ^ref = publish!(ctx, name, [exact: true] ++ unquote(Macro.escape(opts)))
      assert {:ok, back} = Compendium.Registry.get(ctx, name, "1.0.0", "local", "r")
      refute back.release_digest == left.release_digest

      {again, task} = fire!(ctx, schedule, ["DROP TABLE users"])
      assert answers!(again, task) == ~w(allowed)
      assert Enum.map(questions(again), & &1.state) == ~w(allowed)
    end
  end

  # A standing answer stands for the words it was given for, so a reagent changed in place
  # under another title for its action is asked again; changing that is a decision.
  test "a reagent back with another title for its action after its folder went is asked " <>
         "again: the Always given before covers the words it was given for",
       %{ctx: ctx, ref: ref} do
    "r:local." <> name = ref
    schedule = schedule!(ctx, ref)
    {id, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    stopped!(id, task)
    assert [%{state: "left"} = left] = questions(id)
    assert {:ok, _} = answer(ctx, left.ref, "allow", "always")

    unit = Compendium.EntryPath.version_dir("r", "local", name, "1.0.0")
    :ok = Arca.delete_tree(Sanctum.Context.actor(ctx), unit)

    assert {:error, :not_found} =
             Compendium.Registry.get(ctx, name, "1.0.0", "local", "r")

    retitled = [Map.put(hd(@asks), "title", "remove this table") | tl(@asks)]
    assert ^ref = publish!(ctx, name, exact: true, asks: retitled)

    {again, task} = fire!(ctx, schedule, ["DROP TABLE users"])
    stopped!(again, task)
    assert [%{state: "left"}] = questions(again)
  end

  test "a webhook's run stops at its ask, its question its creator's and its run the webhook's",
       %{ctx: ctx, ref: ref} do
    slug = "question-hook-#{System.unique_integer([:positive])}"

    :ok =
      Arca.WebhookStorage.create_webhook(ctx.instance, %{
        name: slug,
        slug: slug,
        target_ref: ref,
        function: "api#run",
        secret_encrypted: "sealed",
        athanor_id: ctx.athanor_id,
        created_by: ctx.user_id
      })

    {:ok, webhook} = Arca.WebhookStorage.get_by_slug(ctx.instance, slug)

    # The context, origin and caller a delivery runs under
    # (`Emissary.Web.WebhookController`).
    {:ok, hook} =
      Sanctum.Caller.establish(ctx.instance, {:webhook, webhook}, entry: :loopback, via: :webhook)

    hook = Sanctum.TestContext.via(hook, :webhook)

    {id, task} = start!(hook, ref, ["DROP TABLE users"], caller: {:webhook, webhook.id})
    stopped!(id, task)

    assert [%{state: "left", user_id: user_id, caller: caller}] = questions(id)
    assert user_id == ctx.user_id
    assert caller == "webhook:" <> webhook.id
    assert Arca.Repo.get!(Arca.Schemas.Execution, id).user_id == "webhook:" <> slug
  end

  test "a statement of two actions joined is declined, and nobody is asked", %{
    ctx: ctx,
    ref: ref
  } do
    {id, task} = start!(ctx, ref, ["DELETE FROM users WHERE id = 1; DROP TABLE users"])
    assert answers!(id, task) == ~w(declined)
    assert TwoServices.calls(:question_ask, id) == []
    assert questions(id) == []
  end

  test "an ask whose wait is answered lost twice is told unavailable, and its card stays until the run ends",
       %{ctx: ctx, ref: ref} do
    TwoServices.plan!(:question_wait, [:drop, :drop])
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    ref_open = opened!()

    assert answers!(id, task) == ~w(unavailable)
    # Two losses, and no third wait: the ask is given up.
    assert TwoServices.seen(:question_wait) == [:drop, :drop]

    # The card stood while the run did; the run's end closed it.
    assert %{state: "ended"} = question!(ref_open)
    assert_receive {:question, :withdrawn, %{ref: ^ref_open}}
  end

  # ---------------------------------------------------------------------------
  # Retries and pacing
  # ---------------------------------------------------------------------------

  test "a lost opening answer is asked again as the same body and opens one question", %{
    ctx: ctx,
    ref: ref
  } do
    TwoServices.plan!(:question_ask, [:forward_then_drop])
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    question = opened!()

    # The repeat finds the first's row: pending, nothing opened again.
    assert [first, again] = recorded!(:question_ask, id, 2)
    assert first.args == again.args
    assert again.answer == %{"v" => 4, "ok" => %{"pending" => true}}
    refute_received {:question, :opened, _meta}
    assert spent(ctx, id) == 1

    assert {:ok, _} = answer(ctx, question, "allow")
    assert answers!(id, task) == ~w(allowed)
    assert [_one] = questions(id)
  end

  test "a paced ask is admitted once there is room, and a retry of an admitted ask spends nothing",
       %{ctx: ctx, ref: ref} do
    id = Prima.UUID7.execution_id()
    input = run_call(["DROP TABLE users"])
    callers = [self() | Process.get(:"$callers", [])]
    # The run's first ask waits on the wire until the allowance is full,
    # so the window it meets closes 1 s after the ask, however long the
    # run took to reach it.
    TwoServices.hold!(:question_ask, id, once: true)

    task =
      Task.async(fn ->
        Process.put(:"$callers", callers)
        Opus.run_root(ctx, ref <> ":1.0.0", input, execution_id: id)
      end)

    assert_receive {:held, ^id, conn}, 60_000
    fill_allowance!(ctx, id, 1_000)
    TwoServices.release!(conn)

    question = opened!()
    assert [paced, admitted] = recorded!(:question_ask, id, 2)
    assert %{"ok" => %{"retry_after_ms" => ms}} = paced.answer
    assert ms in 1..1_000
    assert admitted.args == paced.args
    assert admitted.answer == %{"v" => 4, "ok" => %{"pending" => true}}
    # The new window holds the one ask admitted.
    assert spent(ctx, id) == 1

    # The allowance full again, the admitted ask asked once more as its
    # runner would: answered from its row, the allowance untouched.
    fill_allowance!(ctx, id, 30_000)
    runner = AttemptFixtures.current!(ctx.athanor_id, id)

    assert %{"ok" => %{"pending" => true}} =
             AttemptFixtures.call(runner, "question_ask", paced.args)

    assert spent(ctx, id) == 60

    assert {:ok, _} = answer(ctx, question, "allow")
    assert answers!(id, task) == ~w(allowed)
  end

  test "two admissions of one key at once leave one question and take the allowance once", %{
    ctx: ctx,
    ref: ref
  } do
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    first = opened!()
    runner = AttemptFixtures.current!(ctx.athanor_id, id)

    args = %{
      "ask_no" => 2,
      "action" => "delete_rows",
      "summary" => "Delete every row of the table users",
      "operation" => "DELETE FROM users"
    }

    answered =
      1..2
      |> Enum.map(fn _ ->
        Task.async(fn -> AttemptFixtures.call(runner, "question_ask", args) end)
      end)
      |> Task.await_many(30_000)

    assert answered == List.duplicate(%{"v" => 4, "ok" => %{"pending" => true}}, 2)
    assert [_one, %{ask_no: 2}] = questions(id)
    assert spent(ctx, id) == 2
    assert_receive {:question, :opened, %{ref: second}}
    refute_received {:question, :opened, _meta}

    for ref <- [first, second], do: assert({:ok, _} = answer(ctx, ref, "allow"))
    assert answers!(id, task) == ~w(allowed)
  end

  # ---------------------------------------------------------------------------
  # Ends
  # ---------------------------------------------------------------------------

  test "a stop racing the delivery of an allow hands the ended attempt nothing", %{
    ctx: ctx,
    ref: ref
  } do
    TwoServices.hold!(:question_wait, fn _row, _call -> true end, once: true)
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    question = opened!()
    assert_receive {:held, ^id, conn}, 30_000
    test = self()
    handler = {__MODULE__, :inside_the_wait}
    on_exit(fn -> :telemetry.detach(handler) end)

    # The person allows and stops the run inside the host's wait: right
    # after the wait's first read of its open question, in the wait's own
    # process, so its next read finds the allow and the stop already
    # made. The wait finds the allow under a run the stop ended while its
    # runner held it, and is answered ended.
    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() != test and meta[:source] == "questions" and
               meta.query =~ ~s("ask_no") and not Arca.Repo.in_transaction?() do
            :telemetry.detach(handler)
            send(test, {:stopped, answer(ctx, question, "allow"), Opus.cancel(ctx, id)})
          end
        end,
        nil
      )

    TwoServices.release!(conn)
    assert_receive {:stopped, {:ok, %{state: "allowed"}}, {:ok, _cancelled}}, 30_000

    Task.await(task, 120_000)
    TwoServices.settled!()

    answers = wait_answers(id)
    refute Enum.any?(answers, &match?(%{"ok" => %{"answer" => "allowed"}}, &1)), inspect(answers)
    assert %{"error" => "ended"} = List.first(answers)

    # The guest, told it cannot ask, may finish before its runner is
    # killed and its completion be forwarded: none carries an allow.
    completed =
      for %{args: %{"outcome" => %{"output" => output}}} <- TwoServices.calls(:complete, id),
          is_list(output),
          result <- output,
          do: result["answer"]

    refute "allowed" in completed, inspect(completed)

    # The stop leaves the person's answer on its question and the run
    # recorded as stopped.
    assert %{state: "allowed"} = question!(question)
    assert %{status: "cancelled"} = Arca.Repo.get!(Arca.Schemas.Execution, id)
  end

  test "a stop ends the wait and announces it withdrawn", %{ctx: ctx, ref: ref} do
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    question = opened!()
    assert {:ok, _} = Opus.cancel(ctx, id)
    Task.await(task, 120_000)

    assert_receive {:question, :withdrawn, %{ref: ^question}}, 30_000
    refute_received {:question, :expired, _meta}
    assert %{state: "ended"} = question!(question)
    assert {:error, _closed} = answer(ctx, question, "allow")
  end

  test "a lapse ends the wait and announces it withdrawn", %{ctx: ctx, ref: ref} do
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    question = opened!()
    runner = AttemptFixtures.current!(ctx.athanor_id, id)

    # The runner's worker service reports it exited holding the attempt.
    assert :ok =
             Opus.Lapse.dispatched(ctx.instance, runner.service, runner.boot, runner.runner, [
               runner.attempt
             ])

    assert_receive {:question, :withdrawn, %{ref: ^question}}, 30_000
    assert %{state: "ended"} = question!(question)
    Task.await(task, 120_000)
  end

  test "the run's deadline ends the wait and announces it expired, and leaves its card taking always or no; the question's deadline is never later",
       %{ctx: ctx} do
    ref = publish!(ctx, "question-probe-brief", limits: %{"timeout" => "3s"})
    started = DateTime.utc_now()
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    question = opened!()
    deadline = question!(question).deadline

    # The run's own deadline: its whole timeout from its start, no less.
    assert DateTime.diff(deadline, started, :millisecond) >= 3_000
    Task.await(task, 120_000)

    assert_receive {:question, :expired, %{ref: ^question}}, 30_000
    refute_received {:question, :withdrawn, _meta}

    # The runner ended the run at its budget, at or after the deadline the
    # card showed. The card is left, as an unwatched run's is, and opens
    # again as such: this time only is refused, since its run is gone, and
    # always is the answer the next run reads.
    %{completed_at: ended, status: "failed", error_class: "confirmation_required"} =
      row = Arca.Repo.get!(Arca.Schemas.Execution, id)

    assert row.error_message == Opus.Close.unanswered_sentence(false)
    assert DateTime.compare(deadline, ended) != :gt, "#{deadline} shown, #{ended} ended"
    assert_receive {:question, :opened, %{ref: ^question}}, 30_000
    assert %{state: "left"} = question!(question)
    assert {:error, _once} = answer(ctx, question, "allow")
    assert %{state: "left"} = question!(question)
    assert {:ok, _always} = answer(ctx, question, "allow", "always")
    assert %{state: "allowed"} = question!(question)
  end

  # A run waiting on its person computes nothing, so however many are left
  # there, none is a kill whose work may still run.
  test "nine questions left unanswered refuse their athanor nothing", %{ctx: ctx} do
    ref = publish!(ctx, "question-probe-nine", limits: %{"timeout" => "3s"})

    # Three at a time: nine at once is more than the machine's share. Each
    # question opens, and opens again as it is left.
    for _round <- 1..3 do
      tasks = for _ <- 1..3, do: ctx |> start!(ref, ["DROP TABLE users"]) |> elem(1)
      ended = Task.await_many(tasks, 120_000)
      sentence = Opus.Close.unanswered_sentence(false)

      assert [{:error, %Prima.Refusal{class: :confirmation_required, message: ^sentence}}] =
               Enum.uniq(ended)

      for _ <- 1..6, do: opened!()
    end

    refute Map.has_key?(Prima.Slots.status(Opus.Slots).unreaped, slot_key(ctx))

    # The next run is admitted, asks and is answered.
    {id, task} = start!(ctx, ctx |> publish!("question-probe-tenth"), ["DROP TABLE users"])
    assert {:ok, _} = answer(ctx, opened!(), "allow")
    assert answers!(id, task) == ~w(allowed)
  end

  # A parent waits for its child, and the child for its person: neither
  # computes, though the parent, whose child may have done its work, closes
  # uncertain.
  test "nine parents whose time ends while a child waits at its question refuse nothing",
       %{ctx: ctx, ref: probe} do
    app = nested!(ctx, "nine-parents", [probe], %{"timeout" => "3s"})
    steps = Probe.steps([probe_call(probe)])

    for _round <- 1..3 do
      tasks = for _ <- 1..3, do: ctx |> start!(app, steps) |> elem(1)
      ended = Task.await_many(tasks, 120_000)
      assert Enum.all?(ended, &match?({:error, {:uncertain, "Execution timeout" <> _}}, &1))
      TwoServices.settled!()
    end

    refute Map.has_key?(Prima.Slots.status(Opus.Slots).unreaped, slot_key(ctx))
  end

  # The child's wait ended before its parent's time, so what the parent did
  # after it is its own.
  test "a parent that goes on computing after its child was left at a question is counted",
       %{ctx: ctx} do
    probe = publish!(ctx, "question-probe-short", limits: %{"timeout" => "2s"})
    app = nested!(ctx, "goes-on", [probe], %{"timeout" => "5s"})
    steps = Probe.steps([probe_call(probe), %{"sleep" => 60_000}])
    {_id, task} = start!(ctx, app, steps)

    assert {:error, {:uncertain, "Execution timeout" <> _}} = Task.await(task, 120_000)
    assert Prima.Slots.status(Opus.Slots).unreaped[slot_key(ctx)] == 1
  end

  # Allowed by a standing always with no card shown, refused at its
  # address, then left running to its time: it was never waiting.
  test "a run that goes on from an allowed request its address refused is counted, and is not " <>
         "said to wait",
       %{ctx: ctx} do
    name = "after-allow-#{System.unique_integer([:positive])}"

    caps = %{
      "egress" => %{
        "domains" => ["127.0.0.1"],
        "methods" => ["GET"],
        "schemes" => ["http"],
        "private_ips" => []
      },
      "limits" => %{"timeout" => "3s"}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@imports_probe),
        %{
          name: name,
          version: "1.0.0",
          manifest: Jason.encode!(%{"name" => name, "version" => "1.0.0", "caps" => caps})
        },
        unit_files: Probe.wit_unit_files(@imports_wit)
      )

    line = "http 127.0.0.1"
    always = %Prima.Question.Standing{effect: :allow, caller: :person}
    digest = Prima.Question.Line.digest(line)
    {:ok, _standing} = Sanctum.Questions.set(ctx, "local", name, line, digest, always)

    fetch = %{
      "method" => "get",
      "url" => "http://127.0.0.1:9/x",
      "headers" => [],
      "body" => "",
      "fill" => 0,
      "connection" => nil,
      "end" => true
    }

    {_id, task} =
      start!(ctx, "r:local." <> name, %{
        "function" => "test:probe/api@0.1.0#in-turn",
        "args" => %{"ops" => [%{"fetch" => fetch}, %{"sleep" => 60_000}]}
      })

    assert {:error, {:uncertain, "Execution timeout" <> _}} = Task.await(task, 120_000)
    assert {:ok, []} = Sanctum.Questions.pending(ctx)
    assert Prima.Slots.status(Opus.Slots).unreaped[slot_key(ctx)] == 1
  end

  # The shipped reagents as they are, at a time short enough to run out:
  # what each does first is ask, and nothing of it is done.
  for {unit, function, args} <- [
        {"files", "api#write-text", %{"path" => "data/wait.txt", "content" => "x"}},
        {"http", "api#fetch", %{"url" => "https://unresolved.invalid/"}}
      ] do
    test "the shipped #{unit} reagent left at its first question closes as not answered",
         %{ctx: ctx} do
      [dir] =
        "../../../../../seed/entries/local/r/#{unquote(unit)}/*"
        |> Path.expand(__DIR__)
        |> Path.wildcard()

      name = "left-#{unquote(unit)}-#{System.unique_integer([:positive])}"

      manifest =
        Path.join(dir, "cyfr-manifest.json")
        |> File.read!()
        |> Jason.decode!()
        |> Map.merge(%{"name" => name, "version" => "1.0.0"})
        |> put_in(["caps", "limits", "timeout"], "3s")

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          File.read!(Path.join(dir, "reagent.wasm")),
          %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
          unit_files: Probe.wit_unit_files(Path.join(dir, "wit"))
        )

      call = %{"function" => unquote(function), "args" => unquote(Macro.escape(args))}
      {id, task} = start!(ctx, "r:local." <> name, call)
      question = opened!()

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               Task.await(task, 120_000)

      assert sentence == Opus.Close.unanswered_sentence(false)
      assert %{state: "left"} = question!(question)

      assert %{status: "failed", error_class: "confirmation_required"} =
               Arca.Repo.get!(Arca.Schemas.Execution, id)
    end
  end

  test "an answer past the question's deadline is refused while the runner's end of the run is still on its way",
       %{ctx: ctx} do
    ref = publish!(ctx, "question-probe-held", limits: %{"timeout" => "4s"})
    started = DateTime.utc_now()
    {id, task} = start!(ctx, ref, ["DROP TABLE users"])
    TwoServices.hold!(:fail, id, once: true)
    question = opened!()
    %{deadline: deadline} = question!(question)

    # The run's own deadline: its whole timeout from its start, no less.
    assert DateTime.diff(deadline, started, :millisecond) >= 4_000

    # The runner ended the run at its budget and its failure is held on the
    # wire: the card's deadline has passed, though the run is still open,
    # and the answer is refused all the same.
    assert_receive {:held, ^id, conn}, 30_000
    assert DateTime.compare(DateTime.utc_now(), deadline) == :gt
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, id)
    assert {:error, _closed} = answer(ctx, question, "allow")
    assert %{state: "open"} = question!(question)

    TwoServices.release!(conn)
    Task.await(task, 120_000)
    assert_receive {:question, :expired, %{ref: ^question}}, 30_000
  end

  # ---------------------------------------------------------------------------
  # Children
  # ---------------------------------------------------------------------------

  # The nested probe published as a reagent of the person's own under
  # `name`, naming `static` as its static dependencies, under `limits`
  # where given: its reference.
  defp nested!(ctx, name, static, limits \\ nil) do
    manifest =
      %{"name" => name, "version" => "1.0.0"}
      |> then(fn manifest ->
        if static == [],
          do: manifest,
          else:
            Map.put(manifest, "dependencies", %{"static" => Enum.map(static, &%{"ref" => &1})})
      end)
      |> then(fn manifest ->
        if limits,
          do: Map.put(manifest, "caps", %{"limits" => Map.merge(@limits, limits)}),
          else: manifest
      end)

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Guests.wasm(:nested_probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Guests.unit_files(:nested_probe)
      )

    "r:local." <> name
  end

  # The nested probe's step that runs the probe on one statement.
  defp probe_call(probe),
    do: %{"call" => Probe.run(run_call(["DROP TABLE users"]), reference: probe <> ":1.0.0")}

  # The probe's question, asked `depth` runs below `root`: its row names
  # the probe's own release and the root, it spends the root's allowance
  # alone, and the person's allow reaches the probe.
  defp asked_below!(ctx, probe, root, task, depth) do
    question = opened!()
    row = question!(question)
    {:ok, _entry_ref, entry} = Opus.Admission.inspect_entry(ctx, probe <> ":1.0.0")

    assert row.root_execution_id == root
    assert row.release_digest == entry["release_digest"]
    assert row.reagent_ref == probe <> ":1.0.0"
    assert row.caller == "person"
    assert ancestors(row.execution_id) |> length() == depth
    assert List.last(ancestors(row.execution_id)) == root
    assert spent(ctx, root) == 1
    assert spent(ctx, row.execution_id) == 0

    assert {:ok, _} = answer(ctx, question, "allow")
    Task.await(task, 120_000)
    TwoServices.settled!()

    assert [%{args: %{"outcome" => %{"output" => [%{"answer" => "allowed"}]}}}] =
             TwoServices.calls(:complete, row.execution_id)

    assert [_completed] = TwoServices.calls(:complete, root)
  end

  # Whether `root` started no child.
  defp ancestors_of_none(root),
    do:
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^root)) ==
        []

  # The runs above `id`, nearest first.
  defp ancestors(id) do
    case Arca.Repo.get!(Arca.Schemas.Execution, id).parent_execution_id do
      nil -> []
      parent -> [parent | ancestors(parent)]
    end
  end

  test "a reagent's static child asks under its own release, and spends its root's allowance", %{
    ctx: ctx,
    ref: probe
  } do
    app = nested!(ctx, "question-app-#{System.unique_integer([:positive])}", [probe])
    {root, task} = start!(ctx, app, Probe.steps([probe_call(probe)]))
    asked_below!(ctx, probe, root, task, 1)
  end

  test "a child its parent's manifest does not declare is refused, and nothing is asked", %{
    ctx: ctx,
    ref: probe
  } do
    app = nested!(ctx, "question-app-#{System.unique_integer([:positive])}", [])
    {root, task} = start!(ctx, app, Probe.steps([probe_call(probe)]))
    Task.await(task, 120_000)
    TwoServices.settled!()

    assert [%{args: %{"outcome" => %{"output" => [%{"err" => %{"refused" => _}}]}}}] =
             TwoServices.calls(:complete, root)

    assert ancestors_of_none(root)
    refute_received {:question, :opened, _meta}
  end

  test "a child of an unwatched root that stops at its ask ends the root with it", %{
    ctx: ctx,
    ref: probe
  } do
    app = nested!(ctx, "question-app-#{System.unique_integer([:positive])}", [probe])
    programmatic = Sanctum.TestContext.via(ctx, :api)
    {root, task} = start!(programmatic, app, Probe.steps([probe_call(probe)]))
    stopped!(root, task)

    # The root says what its child said: which reagent asked, and for what.
    %{error_message: stopped} = Arca.Repo.get!(Arca.Schemas.Execution, root)

    assert [%{id: child, status: "failed", error_message: ^stopped}] =
             Arca.Repo.all(
               from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^root)
             )

    assert [%{state: "left", root_execution_id: ^root}] = questions(child)
  end

  test "a child of a child asks under its own release, and spends its root's allowance", %{
    ctx: ctx,
    ref: probe
  } do
    # The nested probe runs itself one level down, and that child runs the
    # probe its manifest declares.
    app = nested!(ctx, "question-app-#{System.unique_integer([:positive])}", [probe])
    nested = Probe.steps([probe_call(probe)])

    {root, task} =
      start!(ctx, app, Probe.steps([%{"call" => Probe.run(nested, reference: app <> ":1.0.0")}]))

    asked_below!(ctx, probe, root, task, 2)
  end

  # ---------------------------------------------------------------------------
  # Masking
  # ---------------------------------------------------------------------------

  test "a credential dispensed to the run is masked in the summary and the operation", %{
    ctx: ctx
  } do
    needs = %{
      "calendar" => %{
        "type" => "oauth:google",
        "reason" => "to hold a credential the run is dispensed",
        "scopes" => ["fixture.scope"],
        "hosts" => ["www.googleapis.com"],
        "disclose" => true
      }
    }

    ref =
      publish!(ctx, "question-probe-masked",
        needs: needs,
        caps: %{"egress" => %{"domains" => ["www.googleapis.com"]}}
      )

    # A token the probe reads as a table's name, in the person's own
    # disclosed entry, which their standing always for the need's line
    # names for their own runs.
    token = "tok_#{System.unique_integer([:positive])}_question"

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "calendar #{System.unique_integer([:positive])}",
        kind: "oauth",
        provider_hint: "google",
        oauth: %{"access_token" => token},
        oauth_scopes: ["fixture.scope"],
        disclose: true,
        destination: %{"hosts" => ["www.googleapis.com"], "scheme" => "https"}
      })

    line = "credential calendar google"
    "r:local." <> name = ref

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               ctx,
               "local",
               name,
               line,
               Prima.Question.Line.digest(line),
               %Prima.Question.Standing{effect: :allow, caller: :person},
               %{vault_entry_id: entry.id}
             )

    # The run's ask waits on the wire while the token is dispensed to it,
    # as its guest's `oauth_token` call dispenses one, under a number its
    # guest never reaches.
    id = Prima.UUID7.execution_id()
    TwoServices.hold!(:question_ask, id, once: true)
    {^id, task} = start!(ctx, ref, ["DROP TABLE #{token}"], execution_id: id)
    assert_receive {:held, ^id, conn}, 60_000
    runner = AttemptFixtures.current!(ctx.athanor_id, id)

    assert %{"ok" => ^token} =
             AttemptFixtures.call(runner, "oauth_token", %{
               "ask_no" => 1_000,
               "provider" => "google"
             })

    TwoServices.release!(conn)
    question = opened!()
    row = question!(question)
    assert row.masked
    refute row.summary =~ token
    refute row.operation =~ token
    assert row.summary =~ "[REDACTED]"
    assert row.operation == "DROP TABLE [REDACTED]"

    assert {:ok, _} = answer(ctx, question, "deny")
    assert answers!(id, task) == ~w(denied)
  end
end
