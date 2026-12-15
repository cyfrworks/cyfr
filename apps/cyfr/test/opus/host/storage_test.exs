# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.StorageTest.GatedAdapter do
  @moduledoc false
  use Arca.Storage.TestDouble

  # A put or a usage walk waits for its release while a test process is
  # registered under its gate's name.
  def put(actor, path, content) do
    gate(:host_storage_put_gate)
    Arca.Adapters.Local.put(actor, path, content)
  end

  def usage(actor, path) do
    gate(:host_storage_usage_gate)
    Arca.Adapters.Local.usage(actor, path)
  end

  defp gate(name) do
    case Process.whereis(name) do
      nil ->
        :ok

      gate ->
        send(gate, {:gated, name, self()})

        receive do
          {:release, ^name} -> :ok
        end
    end
  end
end

defmodule Opus.Host.StorageTest.AnsweringAdapter do
  @moduledoc false
  use Arca.Storage.TestDouble

  # A store whose answer is chosen by the file's name: it cannot say whether
  # it wrote `unknown.txt`, keeps losing the append to `contended.txt`, and
  # refuses `refused.txt` outright.
  def put(actor, path, content),
    do: answer(path) || Arca.Adapters.Local.put(actor, path, content)

  def append(actor, path, content),
    do: answer(path) || Arca.Adapters.Local.append(actor, path, content)

  defp answer(path) do
    case List.last(path) do
      "unknown.txt" -> {:error, :unknown}
      "contended.txt" -> {:error, :precondition_failed}
      "refused.txt" -> {:error, :eacces}
      _ -> nil
    end
  end
end

defmodule Opus.Host.StorageTest do
  @moduledoc """
  A runner's `storage`, `fetch_artifact` and `record_denial` host calls act
  for its attempt, never for what the call names: a validly signed storage
  write outside the attempt's declared scope is refused on CYFR, asks
  nobody and writes nothing, an artifact is answered only by the attempt's
  own digest, and a denial is recorded for the attempt's reagent, by its
  reference, in its athanor; a field a runner reports refused is not the
  runner's to audit.

  A declared storage act raises the line `storage <act> <declared path>`,
  the declared entry its path falls under, and its card shows the actual
  path: an answer "always" covers that entry for that act alone.

  A storage write is accepted only while the attempt holds its row, decided
  with the record of its intent: a cancel that commits first
  refuses it, `ended`, and leaves no bytes and no intent. One that commits
  while the store call is in flight never waits for the store: it settles
  the intent uncertain with its own row, and the call is answered nothing
  (`:unanswered`), as it is when the store cannot say what it did. A
  store's refusal and an append's exhausted conflict are failed intents and
  their own guest errors.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Opus.Host.StorageTest.{AnsweringAdapter, GatedAdapter}
  alias Cyfr.Test.AttemptFixtures

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    # The reagent these tests ship is laid in a seed tree of their own:
    # the run's shared one stays empty, so a later fill finds no bundle.
    Cyfr.Test.SeedBundle.isolate!()
    Arca.Cache.init()
    Arca.Cache.delete_match(Arca.Cache.Keys.match_every(:scope_usage))

    test_dir =
      Path.join(System.tmp_dir!(), "host_storage_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)

    previous =
      Map.new([:test_storage, :test_storage_adapter], &{&1, Application.get_env(:arca, &1)})

    Application.put_env(:arca, :test_storage, {:local, test_dir})

    on_exit(fn ->
      File.rm_rf!(test_dir)

      for {key, value} <- previous do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    :ok
  end

  # An unwatched run whose edge declares `actions` on `paths`, each act on
  # each declared path standing answered always for its caller, so the
  # declared calls these cases make run unasked.
  defp attached(paths, actions \\ ["read", "write", "append", "list", "delete", "exists"]) do
    fixture = run!(person(:api), paths, actions)

    for path <- paths, action <- actions, do: always!(fixture, "storage #{action} #{path}")

    fixture
  end

  # A run of a reagent of its own, shipped into the context's athanor,
  # whose edge declares `actions` on `paths`.
  defp run!(ctx, paths, actions, opts \\ []) do
    reagent =
      Cyfr.Test.QuestionFixtures.reagent!(ctx, "storage-#{System.unique_integer([:positive])}")

    [
      ctx: ctx,
      authority: %{
        Authority.zero()
        | resources: %Edge{storage: %{paths: paths, actions: actions}}
      },
      entry_ref: Prima.EntryRef.build("r", "local", reagent.name, reagent.version),
      release_digest: reagent.release_digest
    ]
    |> Keyword.merge(opts)
    |> AttemptFixtures.attached!()
    |> Map.put(:reagent, reagent)
  end

  # A signed-in person's context, admitted through `path`.
  defp person(path),
    do: path |> Sanctum.TestContext.local() |> Sanctum.TestContext.person!() |> elem(0)

  # The person's standing always for the run's reagent, `line` and caller.
  defp always!(fixture, line) do
    {:ok, caller} = Opus.Record.caller(fixture.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               fixture.ctx,
               "local",
               fixture.reagent.name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller}
             )
  end

  defp waiting(ctx) do
    {:ok, waiting} = Sanctum.Questions.pending(ctx)
    waiting
  end

  defp write(path, text),
    do: %{"action" => "write", "path" => path, "content" => Base.encode64(text)}

  # Each storage call is its own guarded call, with a number of its own.
  defp storage(fixture, args),
    do:
      AttemptFixtures.call(
        fixture,
        "storage",
        Map.put_new_lazy(args, "ask_no", fn -> System.unique_integer([:positive]) end)
      )

  defp gated_adapter, do: Application.put_env(:arca, :test_storage_adapter, GatedAdapter)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp row(fixture), do: Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

  defp intents(fixture),
    do:
      Arca.Test.StorageJournal.intents(
        Prima.Actor.in_athanor(instance(), fixture.athanor_id),
        fixture.attempt
      )

  describe "storage" do
    test "a validly signed operation outside the declared scope is refused on CYFR and writes nothing" do
      fixture = attached(["data/reports/"], ["read", "write"])

      for {path, type} <- [
            {"data/secrets/key.json", "storage_path_denied"},
            {"data/reports/../secrets/key.json", "storage_path_denied"},
            {"/data/reports/x.txt", "storage_path_denied"},
            {"aqua/agent.json", "storage_path_denied"},
            {"threads/thread_1/x.txt", "storage_path_denied"},
            {"entries/moonmoon69/r/x/1.0.0/reagent.wasm", "storage_path_denied"}
          ] do
        assert %{"error" => "guest_error", "type" => ^type} =
                 storage(fixture, write(path, "forged"))
      end

      assert %{"error" => "guest_error", "type" => "action_denied"} =
               storage(fixture, %{"action" => "delete", "path" => "data/reports/x.txt"})

      for segments <- [
            ["data", "secrets", "key.json"],
            ["data", "reports", "x.txt"],
            ["aqua", "agent.json"],
            ["threads", "thread_1", "x.txt"],
            ["entries", "moonmoon69", "r", "x", "1.0.0", "reagent.wasm"]
          ],
          do: refute(Arca.exists?(Sanctum.Context.actor(fixture.ctx), segments))

      assert %{"ok" => %{"written" => true}} =
               storage(fixture, write("data/reports/q3.txt", "granted"))

      assert {:ok, "granted"} =
               Arca.get(Sanctum.Context.actor(fixture.ctx), ["data", "reports", "q3.txt"])
    end

    test "a run with nobody to ask is refused its line as a no by its number, never as an outage" do
      # An API key's context names no person: no one can answer its lines.
      fixture = run!(Sanctum.TestContext.local(:api), ["data/"], ["write"])

      assert %{"error" => "line_denied", "ask_no" => 7} =
               storage(fixture, Map.put(write("data/a.txt", "unasked"), "ask_no", 7))

      refute Arca.exists?(Sanctum.Context.actor(fixture.ctx), ["data", "a.txt"])
    end

    test "an operation a runner's parse could not have produced is lost, and the attempt keeps running" do
      fixture = attached(["data/"])

      for args <- [
            %{"action" => "truncate", "path" => "data/a.txt"},
            %{"action" => "write", "path" => "data/a.txt", "content" => 42},
            %{"action" => "read"},
            %{"path" => "data/a.txt"}
          ] do
        assert %{"error" => "lost"} = storage(fixture, args)
      end

      assert %{"ok" => %{"written" => true}} = storage(fixture, write("data/a.txt", "still held"))
    end

    test "after a cancel a write is ended and leaves no bytes" do
      cancelled = attached(["data/"])

      assert %{"ok" => %{"written" => true}} =
               storage(cancelled, write("data/before.txt", "kept"))

      assert {:ok, %{cancelled: true}} =
               Opus.cancel(cancelled.ctx, cancelled.execution_id)

      for args <- [
            write("data/after.txt", "late"),
            write("data/before.txt", "overwritten"),
            %{"action" => "delete", "path" => "data/before.txt"}
          ] do
        assert %{"v" => 4, "error" => "ended"} == storage(cancelled, args)
      end

      refute Arca.exists?(Sanctum.Context.actor(cancelled.ctx), ["data", "after.txt"])

      assert {:ok, "kept"} =
               Arca.get(Sanctum.Context.actor(cancelled.ctx), ["data", "before.txt"])
    end

    test "a cancel that commits after a write's checks and before the write refuses it" do
      # A unit's file is counted by the store's own walk, which the gate
      # holds (`data/` is counted from its rows).
      fixture = attached(["entries/"])
      gated_adapter()
      Process.register(self(), :host_storage_usage_gate)
      path = "entries/local/r/pkg/0.1.0/between.txt"

      writer = Task.async(fn -> storage(fixture, write(path, "late")) end)

      # The write has passed the row check and stands in the scope's usage
      # walk, before it writes.
      assert_receive {:gated, :host_storage_usage_gate, walker}, 5_000
      assert {:ok, %{cancelled: true}} = Opus.cancel(fixture.ctx, fixture.execution_id)
      # The checks read the file's usage and the scope's; only the first
      # waits.
      Process.unregister(:host_storage_usage_gate)
      send(walker, {:release, :host_storage_usage_gate})

      # The cancel ended the row under the runner's claim, so the write's
      # hold, read at the store, answers it ended.
      assert %{"v" => 4, "error" => "ended"} == Task.await(writer)
      refute Arca.exists?(Sanctum.Context.actor(fixture.ctx), String.split(path, "/"))
      assert row(fixture).status == "cancelled"
    end

    test "a cancel while a write is in flight does not wait for the store, and the write is uncertain" do
      fixture = attached(["data/"])
      gated_adapter()
      Process.register(self(), :host_storage_put_gate)

      writer = Task.async(fn -> storage(fixture, write("data/in-flight.txt", "landed")) end)
      assert_receive {:gated, :host_storage_put_gate, putter}, 5_000

      # The intent stands, no transaction does: the cancel commits at once
      # and settles the intent with its terminal row.
      assert [%{state: "pending", op: "put", path: "data/in-flight.txt", bytes: 6}] =
               intents(fixture)

      assert {:ok, %{cancelled: true}} = Opus.cancel(fixture.ctx, fixture.execution_id)
      assert row(fixture).status == "cancelled"
      assert [%{state: "uncertain", reason: "cancelled"}] = intents(fixture)

      refute Arca.Adapters.Local.exists?(Sanctum.Context.actor(fixture.ctx), [
               "data",
               "in-flight.txt"
             ])

      send(putter, {:release, :host_storage_put_gate})

      assert :unanswered == Task.await(writer)
      assert [%{state: "uncertain", reason: "cancelled"}] = intents(fixture)
      assert row(fixture).status == "cancelled"

      # The attempt no longer holds its row, which the cancel ended: its
      # next write is ended.
      assert %{"v" => 4, "error" => "ended"} == storage(fixture, write("data/next.txt", "late"))
      refute Arca.exists?(Sanctum.Context.actor(fixture.ctx), ["data", "next.txt"])
    end

    @tag :capture_log
    test "a store that cannot say, one that refused and an append that kept losing are told apart" do
      fixture = attached(["data/"])
      Application.put_env(:arca, :test_storage_adapter, AnsweringAdapter)
      append = &%{"action" => "append", "path" => &1, "content" => Base.encode64("x")}

      assert :unanswered == storage(fixture, write("data/unknown.txt", "x"))
      assert :unanswered == storage(fixture, append.("data/unknown.txt"))

      assert %{"error" => "guest_error", "type" => "storage_conflict"} =
               storage(fixture, append.("data/contended.txt"))

      assert %{"error" => "guest_error", "type" => "storage_error"} =
               storage(fixture, write("data/refused.txt", "x"))

      assert %{"ok" => %{"written" => true}} = storage(fixture, write("data/fine.txt", "x"))

      assert [
               {"put", "data/unknown.txt", "uncertain", "unknown_outcome"},
               {"append", "data/unknown.txt", "uncertain", "unknown_outcome"},
               {"append", "data/contended.txt", "failed", "precondition_failed"},
               {"put", "data/refused.txt", "failed", "eacces"},
               {"put", "data/fine.txt", "confirmed", nil}
             ] == for(i <- intents(fixture), do: {i.op, i.path, i.state, i.reason})

      # An uncertain write ends nothing: the attempt still holds its row.
      assert row(fixture).status == "running"
    end

    test "a write racing a cancel is written before the terminal row, lost with nothing written, or uncertain" do
      outcomes =
        for n <- 1..20 do
          fixture = attached(["data/"])
          path = ["data", "race-#{n}.txt"]

          writer = Task.async(fn -> storage(fixture, write(Enum.join(path, "/"), "raced")) end)

          canceller =
            Task.async(fn ->
              # sleep-ok: the cancel's random 0-3 ms stagger against the write, the race under
              # test
              Process.sleep(Enum.random(0..3))
              {:ok, %{cancelled: true}} = Opus.cancel(fixture.ctx, fixture.execution_id)
              {Arca.exists?(Sanctum.Context.actor(fixture.ctx), path), intents(fixture)}
            end)

          written = Task.await(writer)
          {existed_at_cancel, intents_at_cancel} = Task.await(canceller)

          # The terminal row never leaves an intent pending.
          refute Enum.any?(intents_at_cancel, &(&1.state == "pending"))

          case written do
            %{"ok" => %{"written" => true}} ->
              assert existed_at_cancel, "a write answered written landed after the terminal row"
              assert [%{state: "confirmed"}] = intents(fixture)
              :landed

            # A cancel that ended the run before the write's line was
            # decided leaves its question unrecorded: unavailable.
            %{"error" => refused} when refused in ["lost", "ended", "unavailable"] ->
              refute existed_at_cancel
              refute Arca.exists?(Sanctum.Context.actor(fixture.ctx), path)
              assert [] = intents(fixture)
              :refused

            :unanswered ->
              assert [%{state: "uncertain", reason: "cancelled"}] = intents(fixture)
              :uncertain
          end
        end

      assert Enum.all?(outcomes, &(&1 in [:landed, :refused, :uncertain]))
    end
  end

  describe "fetch_artifact" do
    test "answers the bytes of the attempt's own reagent, and nothing by another digest" do
      ctx = Sanctum.TestContext.local(:api)
      wasm = Cyfr.Test.Guests.wasm(:reagent)

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          wasm,
          %{name: "host-storage-artifact", version: "0.1.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      digest = Prima.Digest.sha256(wasm)
      fixture = AttemptFixtures.attached!(ctx: ctx, digest: digest)

      assert %{"ok" => encoded} =
               AttemptFixtures.call(fixture, "fetch_artifact", %{"digest" => digest})

      assert Base.decode64!(encoded) == wasm

      other = AttemptFixtures.attached!(ctx: ctx)

      assert %{"error" => "not_found"} =
               AttemptFixtures.call(other, "fetch_artifact", %{"digest" => digest})

      # The attempt's own digest, with no artifact in the registry.
      assert %{"error" => "not_found"} =
               AttemptFixtures.call(other, "fetch_artifact", %{
                 "digest" => Prima.Digest.sha256(other.entry_ref)
               })

      assert %{"error" => "lost"} =
               AttemptFixtures.call(fixture, "fetch_artifact", %{"digest" => 42})
    end
  end

  describe "record_denial" do
    defp rows(fixture) do
      {:ok, rows} =
        Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), fixture.athanor_id), limit: 50)

      Enum.filter(rows, &(&1.entry_ref == fixture.entry_ref))
    end

    test "records a policy refusal for the attempt's reagent, bounded, and ignores any other" do
      fixture = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api))

      assert %{"ok" => true} =
               AttemptFixtures.call(fixture, "record_denial", %{
                 "type" => "private_ip_blocked",
                 "message" => String.duplicate("x", 5_000)
               })

      assert %{"ok" => true} =
               AttemptFixtures.call(fixture, "record_denial", %{
                 "type" => "invalid_json",
                 "message" => "Invalid JSON request"
               })

      assert [row] = rows(fixture)
      assert row.event_type == "denied"
      assert row.decision == "denied"
      assert String.length(row.decision_reason) == 1_024

      assert %{"error" => "lost"} =
               AttemptFixtures.call(fixture, "record_denial", %{"type" => "domain_blocked"})
    end

    test "a field a runner reports refused is not its to audit: it is ignored" do
      fixture = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api))
      test = self()
      handler = "storage-denied-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:cyfr, :opus, :secret, :denied],
        fn _event, _measurements, metadata, _config -> send(test, {:denied, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      for type <- ["disclosure_refused", "secret_denied"] do
        assert %{"ok" => true} =
                 AttemptFixtures.call(fixture, "record_denial", %{
                   "type" => type,
                   "message" => "API_KEY"
                 })
      end

      refute_received {:denied, _}
      assert rows(fixture) == []
    end
  end

  describe "the storage line" do
    test "an undeclared act is refused with no question" do
      ctx = person(:prism)
      fixture = run!(ctx, ["data/"], ["read", "write"])

      assert %{"error" => "guest_error", "type" => "action_denied"} =
               storage(fixture, %{
                 "action" => "append",
                 "path" => "data/a.txt",
                 "content" => Base.encode64("x")
               })

      assert waiting(ctx) == []
    end

    test "two declared writes to different files each ask, showing their own path" do
      ctx = person(:prism)
      fixture = run!(ctx, ["data/"], ["write"])

      for path <- ["data/a.txt", "data/b.txt"] do
        assert %{"v" => 4, "error" => "asked", "ask_no" => _n} =
                 storage(fixture, write(path, "x"))
      end

      assert ctx |> waiting() |> Enum.map(&{&1.preview.line, &1.preview.operation}) |> Enum.sort() ==
               [
                 {"storage write data/", "write data/a.txt"},
                 {"storage write data/", "write data/b.txt"}
               ]

      refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "a.txt"])
    end

    test "a write under the longest declared folder asks for it, and always covers that folder's write alone" do
      ctx = person(:prism)
      fixture = run!(ctx, ["*", "data/notes/"], ["write", "append"])

      assert %{"error" => "asked", "ask_no" => 1} =
               storage(fixture, Map.put(write("data/notes/a.txt", "x"), "ask_no", 1))

      assert [%{ref: ref, preview: %{line: "storage write data/notes/"}}] = waiting(ctx)
      {:ok, always} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => "always"})
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, always)

      assert %{"ok" => %{"written" => true}} =
               storage(fixture, Map.put(write("data/notes/a.txt", "x"), "ask_no", 1))

      assert %{"ok" => %{"written" => true}} = storage(fixture, write("data/notes/b.txt", "y"))

      assert %{"error" => "asked"} =
               storage(fixture, %{
                 "action" => "append",
                 "path" => "data/notes/b.txt",
                 "content" => Base.encode64("z")
               })
    end
  end

  # A run whose time ends while its person still reads the card: its runner
  # stops it and reports it abandoned, as it reports every run it stops.
  describe "a run whose time ends at a question" do
    test "closes as a question not answered, its write not done, and its card starts nothing again" do
      ctx = person(:prism)
      fixture = brief!(ctx, ["write"])
      asks!(fixture, 1, write("data/a.txt", "x"))

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence ==
               "The run ended while it waited for an answer, so the call it waited on was not done."

      assert sentence == Opus.Close.unanswered_sentence(false)

      assert %{status: "failed", error_class: "confirmation_required", error_message: ^sentence} =
               Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

      assert attempt_outcome(fixture) == "error"

      # The card stays, taking no "this time": the run it would let
      # through is gone. An always is for later runs, and writes nothing.
      assert [%{ref: ref, state: "left"}] = waiting(ctx)

      assert {:error, %Prima.Refusal{reason: :left_lasting, message: told}} =
               Sanctum.Questions.answer(ctx, ref, allow("once"))

      assert told == "The run that asked has stopped, so this question takes always or no"
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, allow("always"))
      assert %{"error" => _closed} = storage(fixture, numbered(1, write("data/a.txt", "x")))
      refute exists?(ctx, "a.txt")
    end

    test "says an earlier write it was let through stands" do
      ctx = person(:prism)
      fixture = brief!(ctx, ["write", "append"])
      always!(fixture, "storage write data/")
      assert %{"ok" => %{"written" => true}} = storage(fixture, write("data/a.txt", "x"))

      asks!(fixture, 1, %{write("data/a.txt", "y") | "action" => "append"})

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence ==
               "The run ended while it waited for an answer, so the call it waited on was not done. " <>
                 "Its other calls that were let through stand."

      assert attempt_outcome(fixture) == "error"
      assert {:ok, "x"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "a.txt"])
    end

    test "an edit, read and then asking to write, leaves the file as it was" do
      ctx = person(:prism)
      :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "a.txt"], "one")
      fixture = brief!(ctx, ["read", "write"])
      always!(fixture, "storage read data/")

      assert %{"ok" => _read} = storage(fixture, %{"action" => "read", "path" => "data/a.txt"})
      asks!(fixture, 1, write("data/a.txt", "two"))

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence == Opus.Close.unanswered_sentence(true)
      assert {:ok, "one"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "a.txt"])
    end

    test "says another call let through while it waited stands, the same call twice among them" do
      ctx = person(:prism)
      fixture = brief!(ctx, ["append"])
      append = %{write("data/a.txt", "x") | "action" => "append"}
      first = asks!(fixture, 1, append)
      assert %{"error" => "asked"} = storage(fixture, numbered(2, append))
      assert [%{ref: second}] = Enum.reject(waiting(ctx), &(&1.ref == first))
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, second, allow("once"))
      assert %{"ok" => %{"appended" => true}} = storage(fixture, numbered(2, append))

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence == Opus.Close.unanswered_sentence(true)
      assert {:ok, "x"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "a.txt"])
    end

    # The answer and the close meet: the allow is in the question's row,
    # and what decides is whether the call was posted again before the
    # attempt heard of the run's end.
    test "an allow the run never posted again did nothing" do
      ctx = person(:prism)
      fixture = brief!(ctx, ["write"])
      ref = asks!(fixture, 1, write("data/a.txt", "x"))
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, allow("once"))

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence == Opus.Close.unanswered_sentence(false)
      assert %{"error" => _closed} = storage(fixture, numbered(1, write("data/a.txt", "x")))
      refute exists?(ctx, "a.txt")
    end

    test "an allow the run posted again was let through, so its end is uncertain" do
      ctx = person(:prism)
      fixture = brief!(ctx, ["write"])
      ref = asks!(fixture, 1, write("data/a.txt", "x"))
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, allow("once"))
      assert %{"ok" => _written} = storage(fixture, numbered(1, write("data/a.txt", "x")))

      uncertain!(fixture, &AttemptFixtures.time_ends!/1)
      assert exists?(ctx, "a.txt")
    end
  end

  describe "a run stopped at a question with anything of it in doubt closes uncertain" do
    setup do
      ctx = person(:prism)
      {:ok, ctx: ctx}
    end

    test "a post its runner cannot know the effect of", %{ctx: ctx} do
      fixture = brief!(ctx, ["write"])
      asks!(fixture, 1, write("data/a.txt", "x"))
      post = %{"op" => "storage", "key" => Base.url_encode64("another", padding: false)}
      uncertain!(fixture, &AttemptFixtures.time_ends!(&1, %{"uncertain" => [post]}))
    end

    for {op, args} <- [
          {"tool_call", %{"name" => "system", "action" => "status", "args" => %{}}},
          {"admit_child",
           %{
             "reference" => "r:local.kid:1.0.0",
             "function" => "api#run",
             "args" => %{},
             "child_key" => "kid"
           }}
        ] do
      test "a guest that reached for #{op}", %{ctx: ctx} do
        fixture = brief!(ctx, ["write"])
        _answered = AttemptFixtures.call(fixture, unquote(op), unquote(Macro.escape(args)))
        asks!(fixture, 1, write("data/a.txt", "x"))
        uncertain!(fixture, &AttemptFixtures.time_ends!/1)
      end
    end

    test "a stop before its time ended", %{ctx: ctx} do
      fixture = run!(ctx, ["data/"], ["write"])
      asks!(fixture, 1, write("data/a.txt", "x"))
      uncertain!(fixture, &AttemptFixtures.stopped!/1)
    end

    test "a question its person said no to", %{ctx: ctx} do
      fixture = brief!(ctx, ["write"])
      ref = asks!(fixture, 1, write("data/a.txt", "x"))
      {:ok, no} = Prima.Question.Answer.decode(%{"effect" => "deny", "lasts" => "once"})
      assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, no)
      uncertain!(fixture, &AttemptFixtures.time_ends!/1)

      # Its guest went on from the no, so it was computing at its time.
      assert AttemptFixtures.unreaped(fixture) == 1
    end

    test "a run another reagent started", %{ctx: ctx} do
      parent = run!(ctx, ["data/"], ["write"])

      fixture =
        brief!(ctx, ["write"],
          parent_execution_id: parent.execution_id,
          parent_attempt: parent.attempt
        )

      asks!(fixture, 1, write("data/a.txt", "x"))
      uncertain!(fixture, &AttemptFixtures.time_ends!/1)

      # It only waited, so its kill is no work that may still run.
      assert AttemptFixtures.unreaped(fixture) == 0
    end
  end

  # A run with a second and a half of its own time.
  defp brief!(ctx, actions, opts \\ []) do
    run!(ctx, ["data/"], actions, [timeout_ms: 1_500] ++ opts)
  end

  defp numbered(ask_no, args), do: Map.put(args, "ask_no", ask_no)

  # The run's call under `ask_no` asks its person: the question's name.
  defp asks!(fixture, ask_no, args) do
    assert %{"error" => "asked", "ask_no" => ^ask_no} = storage(fixture, numbered(ask_no, args))
    assert [%{ref: ref, state: "open"}] = waiting(fixture.ctx)
    ref
  end

  defp uncertain!(fixture, stop) do
    assert {:error, {:uncertain, "Execution timeout after 1500ms"}} = stop.(fixture)
    assert attempt_outcome(fixture) == "uncertain"
  end

  defp attempt_outcome(fixture) do
    Arca.ExecutionAttempts.current(
      Prima.Actor.in_athanor(instance(), fixture.athanor_id),
      fixture.execution_id
    ).outcome
  end

  defp allow(lasts) do
    {:ok, answer} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => lasts})
    answer
  end

  defp exists?(ctx, name), do: Arca.exists?(Sanctum.Context.actor(ctx), ["data", name])
end
