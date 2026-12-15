# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.QuestionTest do
  @moduledoc """
  The host's side of an ask, as `Opus.Host` reads and answers it: the
  request's digest reproduces `tests/fixtures/host_api.json`'s
  `question_cases` vectors; an ask or a wait whose args do not read, or a
  wait asking past `Prima.HostAPI.max_question_wait_ms/0`, is lost; and a
  run whose row another write ended while its runner held it is answered
  `ended`, whether it asks or waits, with nothing recorded. The decision
  itself is
  `Sanctum.Questions`'; the runner's loop and the run's ends are proved end
  to end (`Cyfr.QuestionTest`).
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Cyfr.Test.AttemptFixtures
  alias Opus.Host.Question

  @repo Path.expand("../../../../..", __DIR__)

  @vectors Path.expand("../../../../../tests/fixtures/host_api.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @ask %{
    "ask_no" => 1,
    "action" => "delete_table",
    "summary" => "Drop the table users",
    "operation" => "DROP TABLE users"
  }

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    # The reagent these tests ship is laid in a seed tree of their own:
    # the run's shared one stays empty, so a later fill finds no bundle.
    Cyfr.Test.SeedBundle.isolate!()
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx}
  end

  test "a request's digest reproduces every vector" do
    vectors = @vectors["question_cases"]["request_digests"]
    assert length(vectors) >= 3

    for %{"action" => action, "summary" => summary, "operation" => operation, "digest" => digest} <-
          vectors do
      assert Question.request_digest(action, summary, operation) == digest
    end

    # Each field is framed by its length: moving a byte between fields
    # changes the digest.
    refute Question.request_digest("ab", "c", "") == Question.request_digest("a", "bc", "")
  end

  test "the reagent guide shows the interface and the worked example as they are built" do
    guide = File.read!(Path.join(@repo, "reagent-guide.md"))

    [section] =
      Regex.run(~r/### `cyfr:host\/ask`.*?(?=\n### )/s, guide)

    [shown_wit] = Regex.run(~r/```wit\n(.*?)```/s, section, capture: :all_but_first)
    [shown_rust] = Regex.run(~r/```rust\n(.*?)```/s, section, capture: :all_but_first)

    # The ask interface as `wit/host.wit` writes it, its doc comment first.
    host = File.read!(Path.join(@repo, "wit/host.wit"))
    [ask] = Regex.run(~r/\/\/\/ Ask a person.*?\ninterface ask \{\n.*?\n\}\n/s, host)
    assert shown_wit == ask

    source =
      File.read!(Path.join(@repo, "tests/wasm/question_probe/src/lib.rs"))

    assert shown_rust == source
  end

  test "args that do not read are lost, and a wait past the longest one is lost", %{ctx: ctx} do
    fixture = AttemptFixtures.attached!(ctx: ctx)

    for args <- [
          Map.put(@ask, "ask_no", 0),
          Map.put(@ask, "ask_no", "1"),
          Map.delete(@ask, "operation"),
          Map.put(@ask, "summary", 7)
        ] do
      assert %{"error" => "lost"} = AttemptFixtures.call(fixture, "question_ask", args),
             inspect(args)
    end

    max = Prima.HostAPI.max_question_wait_ms()

    for args <- [
          %{"ask_no" => 1, "max_wait_ms" => max + 1},
          %{"ask_no" => 1, "max_wait_ms" => -1},
          %{"ask_no" => 0, "max_wait_ms" => 10}
        ] do
      assert %{"error" => "lost"} = AttemptFixtures.call(fixture, "question_wait", args),
             inspect(args)
    end

    assert no_questions?(ctx)
  end

  test "an attempt whose row a cancel ended is answered ended, its ask and its wait, and " <>
         "nothing is recorded",
       %{ctx: ctx} do
    fixture = AttemptFixtures.attached!(ctx: ctx)
    assert {:ok, _} = Opus.cancel(ctx, fixture.execution_id)

    assert AttemptFixtures.call(fixture, "question_ask", @ask) == %{"v" => 4, "error" => "ended"}

    assert AttemptFixtures.call(fixture, "question_wait", %{"ask_no" => 1, "max_wait_ms" => 0}) ==
             %{"v" => 4, "error" => "ended"}

    assert no_questions?(ctx)
  end

  # ---------------------------------------------------------------------------
  # A live attempt of a reagent that declares its actions
  # ---------------------------------------------------------------------------

  @node "r:local.tables"
  @asks [%{"name" => "delete_table", "title" => "delete a table"}]

  # The reagent shipped in the person's athanor, and an attached attempt
  # of it admitted at its release, as admission hands an attempt the
  # release it selected the artifact from.
  defp asking!(ctx) do
    entry = ship!(ctx)

    AttemptFixtures.attached!(
      ctx: ctx,
      entry_ref: @node <> ":1.0.0",
      release_digest: entry.release_digest
    )
  end

  # The reagent, shipped in the person's athanor with its declared actions.
  defp ship!(ctx) do
    manifest = %{
      "name" => "tables",
      "version" => "1.0.0",
      "publisher" => "local",
      "asks" => @asks
    }

    {:ok, entry} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "tables", "1.0.0",
        manifest: manifest,
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    entry
  end

  defp spent(ctx, fixture) do
    case :ets.lookup(:cyfr_rate_limiter, {:question, ctx.athanor_id, fixture.execution_id}) do
      [{_key, count, _started}] -> count
      [] -> 0
    end
  end

  # Until `pid` waits inside `fun` of `module` (any of its functions for
  # `:any`), or ten seconds have passed.
  defp parked!(pid, module, fun, tries \\ 200) do
    {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)

    cond do
      Enum.any?(stack, fn {m, f, _arity, _location} -> m == module and fun in [f, :any] end) ->
        :ok

      tries == 0 ->
        flunk("#{inspect(pid)} never waited in #{inspect(module)}.#{fun}")

      true ->
        # sleep-ok: poll interval of parked!'s bounded wait (200 tries) on the process's stack
        Process.sleep(50)
        parked!(pid, module, fun, tries - 1)
    end
  end

  test "a wait whose attempt's row ends while it waits is handed ended, never the allow written meanwhile",
       %{ctx: ctx} do
    fixture = asking!(ctx)
    caller = AttemptFixtures.caller(fixture)
    assert {:ok, :pending} = Opus.Host.question_ask(caller, 1, atoms(@ask))

    [question] =
      Arca.Repo.all(from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt))

    waiting =
      Task.async(fn -> Opus.Host.question_wait(AttemptFixtures.caller(fixture), 1, 10_000) end)

    parked!(waiting.pid, Sanctum.Questions, :poll)

    # The attempt's process is held, so the wait's second look at it comes
    # only after both writes: the person's allow, then the run's end.
    :sys.suspend(fixture.pid)
    actor = Sanctum.Context.actor(ctx)

    assert {:ok, %{state: "allowed"}} =
             Arca.Questions.answer(actor, question.ref, "allowed", nil, verify: fn -> :ok end)

    assert {:ok, _ended} =
             Arca.Execution.record_end(
               Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
               fixture.execution_id,
               "cancelled",
               %{completed_at: DateTime.utc_now(), duration_ms: 1},
               fixture.attempt,
               grant: :stored,
               verify: fn _grant -> :ok end
             )

    :sys.resume(fixture.pid)
    assert Task.await(waiting, 15_000) == {:error, :ended}
  end

  test "two admissions of one key at once take the allowance once and open one question", %{
    ctx: ctx
  } do
    fixture = asking!(ctx)

    # Both calls are held at the attempt's process and let go together, so
    # each reads the key before the other has admitted it.
    :sys.suspend(fixture.pid)

    asks =
      for _ <- 1..2 do
        Task.async(fn ->
          Opus.Host.question_ask(AttemptFixtures.caller(fixture), 1, atoms(@ask))
        end)
      end

    for task <- asks, do: parked!(task.pid, :gen, :do_call)
    :sys.resume(fixture.pid)

    assert Task.await_many(asks, 15_000) == [{:ok, :pending}, {:ok, :pending}]
    assert spent(ctx, fixture) == 1

    assert [_one] =
             Arca.Repo.all(
               from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt)
             )
  end

  for decision <- ~w(allowed denied) do
    test "a retry that waited for its key while the run ended is handed ended, never the #{decision} its row holds",
         %{ctx: ctx} do
      fixture = asking!(ctx)

      assert {:ok, :pending} =
               Opus.Host.question_ask(AttemptFixtures.caller(fixture), 1, atoms(@ask))

      [question] =
        Arca.Repo.all(from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt))

      assert {:ok, %{state: unquote(decision)}} =
               Arca.Questions.answer(
                 Sanctum.Context.actor(ctx),
                 question.ref,
                 unquote(decision),
                 nil,
                 verify: fn -> :ok end
               )

      # The attempt is held, as a call of it still deciding holds it: the
      # retry's number waits at the attempt's serialized calls.
      :sys.suspend(fixture.pid)

      retry =
        Task.async(fn ->
          Opus.Host.question_ask(AttemptFixtures.caller(fixture), 1, atoms(@ask))
        end)

      parked!(retry.pid, :gen, :do_call)

      # The run ends while the retry waits; then the attempt is let go, and
      # finds its row ended before the number's decision.
      assert {:ok, _ended} = end!(ctx, fixture)
      :sys.resume(fixture.pid)
      assert Task.await(retry, 15_000) == {:error, :ended}
    end
  end

  test "a child's question its parent's end closes is closed and announced withdrawn, once", %{
    ctx: ctx
  } do
    entry = ship!(ctx)
    test = self()
    events = for stage <- [:opened, :withdrawn, :expired], do: [:cyfr, :sanctum, :question, stage]

    :telemetry.attach_many(
      {__MODULE__, test},
      events,
      fn event, _measurements, meta, _config ->
        send(test, {:question, List.last(event), meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, test}) end)

    # A root, and a reagent child of it running and asking.
    %{parent_execution_id: parent, attempt: parent_attempt} = AttemptFixtures.lineage!(ctx)
    child = Prima.UUID7.execution_id()
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: child,
          root_execution_id: parent,
          parent_execution_id: parent,
          reference: @node <> ":1.0.0",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          origin: :interactive
        },
        parent_attempt: parent_attempt,
        boot_id: Arca.Test.SuiteBoot.activation(),
        lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    run = %{
      execution_id: child,
      attempt_id: attempt.attempt,
      root_execution_id: parent,
      reagent_ref: @node <> ":1.0.0",
      release_digest: entry.release_digest,
      caller: "person",
      deadline: DateTime.add(DateTime.utc_now(), 600, :second)
    }

    request = %{
      line: {:ask, "delete_table"},
      summary: "Drop the table users",
      operation: "DROP TABLE users",
      masked: false,
      request_digest:
        Question.request_digest("delete_table", "Drop the table users", "DROP TABLE users")
    }

    assert {:pending, ref} = Sanctum.Questions.ask(ctx, run, 1, request)
    assert_receive {:question, :opened, %{ref: ^ref}}

    # The parent's cancel settles the child in its write, which closes the
    # child's question; its withdrawal is announced after the commit.
    assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, parent)
    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, child)

    assert %{state: "ended"} = Arca.Repo.get!(Arca.Schemas.Question, ref)
    assert_receive {:question, :withdrawn, %{ref: ^ref}}
    # The cancel announces in its own call, after its commit: a second word would be here.
    refute_received {:question, _stage, %{ref: ^ref}}
  end

  test "an ask whose admitted release was replaced in the registry since is refused, never bound to the new words",
       %{ctx: ctx} do
    fixture = asking!(ctx)

    # The release the run was admitted at is replaced under it: another
    # digest, and the action's title reworded.
    reworded =
      Jason.encode!(%{
        "name" => "tables",
        "version" => "1.0.0",
        "publisher" => "local",
        "asks" => [%{"name" => "delete_table", "title" => "tidy a table"}]
      })

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.Entry,
          where: c.athanor_id == ^ctx.athanor_id and c.name == "tables"
        ),
        set: [release_digest: "sha256:" <> String.duplicate("0", 64), manifest: reworded]
      )

    assert {:ok, {:answer, {:none, :invalid}}} =
             Opus.Host.question_ask(AttemptFixtures.caller(fixture), 1, atoms(@ask))

    assert Arca.Repo.all(
             from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt)
           ) ==
             []
  end

  test "an unwatched run's ask no standing answer covers is answered asked by its number, and its run ends failed",
       %{ctx: ctx} do
    entry = ship!(ctx)

    fixture =
      AttemptFixtures.attached!(
        ctx: %{ctx | origin: :programmatic},
        entry_ref: @node <> ":1.0.0",
        release_digest: entry.release_digest
      )

    assert AttemptFixtures.call(fixture, "question_ask", @ask) ==
             %{"v" => 4, "error" => "asked", "ask_no" => 1}

    stopped = Opus.Close.stopped_at_line(@node, {:ask, "delete_table"})

    assert {:error, %Prima.Refusal{class: :confirmation_required, message: ^stopped}} =
             Cyfr.Test.AttemptWaiter.await(fixture.pid, fixture.close)

    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

    assert [%{state: "left"}] =
             Arca.Repo.all(
               from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt)
             )
  end

  defp end!(ctx, fixture) do
    Arca.Execution.record_end(
      Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
      fixture.execution_id,
      "cancelled",
      %{completed_at: DateTime.utc_now(), duration_ms: 1},
      fixture.attempt,
      grant: :stored,
      verify: fn _grant -> :ok end
    )
  end

  defp atoms(ask),
    do: %{action: ask["action"], summary: ask["summary"], operation: ask["operation"]}

  defp no_questions?(ctx) do
    Arca.Repo.all(from(q in Arca.Schemas.Question, where: q.athanor_id == ^ctx.athanor_id)) == []
  end
end
