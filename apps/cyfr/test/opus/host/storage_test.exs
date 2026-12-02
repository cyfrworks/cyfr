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
  write outside the attempt's consented scope is refused on CYFR and writes
  nothing, an artifact is answered only by the attempt's own digest, and a
  denial is recorded for the attempt's reagent, by its reference, in its
  athanor, and a field denial is audited under it.

  A storage write is accepted only while the attempt holds its row, decided
  with the record of its intent: a cancel or takeover that commits first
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
    Arca.Cache.init()
    Arca.Cache.delete_match({:scope_usage, :_, :_, :_})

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

  defp attached(paths, actions \\ ["read", "write", "append", "list", "delete", "exists"]) do
    edge = %Edge{storage: %{paths: paths, actions: actions}}

    AttemptFixtures.attached!(
      ctx: Sanctum.TestContext.local(:api),
      authority: %{Authority.zero() | resources: edge}
    )
  end

  defp write(path, text),
    do: %{"action" => "write", "path" => path, "content" => Base.encode64(text)}

  defp storage(fixture, args), do: AttemptFixtures.call(fixture, "storage", args)

  defp gated_adapter, do: Application.put_env(:arca, :test_storage_adapter, GatedAdapter)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp row(fixture), do: Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

  defp intents(fixture),
    do:
      Arca.ExecutionAttempts.write_intents(
        Prima.Actor.in_athanor(instance(), fixture.athanor_id),
        fixture.attempt
      )

  describe "storage" do
    test "a validly signed operation outside the consented scope is refused on CYFR and writes nothing" do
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

    test "after a cancel or a takeover a write is ended, the ones after it lost, and none " <>
           "leaves bytes" do
      cancelled = attached(["data/"])

      assert %{"ok" => %{"written" => true}} =
               storage(cancelled, write("data/before.txt", "kept"))

      assert {:ok, %{cancelled: true}} =
               Opus.cancel(cancelled.ctx, cancelled.execution_id)

      # The attempt answers the first write from its ended row and stops;
      # with no live attempt of the run in any CYFR, the rest are refused
      # before their bodies.
      assert %{"v" => 4, "error" => "ended"} ==
               storage(cancelled, write("data/after.txt", "late"))

      Prima.Test.Wait.wait_until(fn -> not Process.alive?(cancelled.pid) end)

      for args <- [
            write("data/before.txt", "overwritten"),
            %{"action" => "delete", "path" => "data/before.txt"}
          ] do
        assert %{"v" => 4, "error" => "lost"} == storage(cancelled, args)
      end

      taken = attached(["data/"])

      {:ok, _successor} =
        Arca.ExecutionAttempts.takeover(
          Prima.Actor.in_athanor(instance(), taken.athanor_id),
          taken.execution_id,
          boot_id: Arca.Test.SuiteBoot.activation(),
          lease_until: Arca.ExecutionAttempts.lease_until(),
          grant: :stored,
          verify: &Sanctum.ExecutionStanding.verify(instance(), &1)
        )

      assert %{"v" => 4, "error" => "ended"} == storage(taken, write("data/stale.txt", "late"))

      refute Arca.exists?(Sanctum.Context.actor(cancelled.ctx), ["data", "after.txt"])
      refute Arca.exists?(Sanctum.Context.actor(cancelled.ctx), ["data", "stale.txt"])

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

    test "a takeover while a write is in flight leaves it uncertain under the stale fence" do
      fixture = attached(["data/"])
      gated_adapter()
      Process.register(self(), :host_storage_put_gate)

      writer = Task.async(fn -> storage(fixture, write("data/stale.txt", "stale")) end)
      assert_receive {:gated, :host_storage_put_gate, putter}, 5_000

      {:ok, %{attempt: %{fence: 2}}} =
        Arca.ExecutionAttempts.takeover(
          Prima.Actor.in_athanor(instance(), fixture.athanor_id),
          fixture.execution_id,
          boot_id: Arca.Test.SuiteBoot.activation(),
          lease_until: Arca.ExecutionAttempts.lease_until(),
          grant: :stored,
          verify: &Sanctum.ExecutionStanding.verify(instance(), &1)
        )

      send(putter, {:release, :host_storage_put_gate})

      assert :unanswered == Task.await(writer)
      assert [%{state: "uncertain", reason: "taken_over", fence: 1}] = intents(fixture)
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

            %{"error" => refused} when refused in ["lost", "ended"] ->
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

    test "a disclosure refusal is audited by field and reason, apart from a secret denial" do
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

      assert_received {:denied, %{field: "API_KEY", reason: "disclosure_refused"} = refused}
      assert refused.execution_id == fixture.execution_id
      assert refused.entry_ref == fixture.entry_ref
      assert_received {:denied, secret}
      assert secret.field == "API_KEY" and not Map.has_key?(secret, :reason)
      assert secret.entry_ref == fixture.entry_ref

      # Each audit carries these members exactly; only a disclosure
      # refusal adds its reason.
      audit_keys =
        ~w(athanor_id attempt consent_id entry_ref execution_id fence field runner service
           user_id)a

      assert Enum.sort(Map.keys(refused)) == Enum.sort([:reason | audit_keys])
      assert Enum.sort(Map.keys(secret)) == audit_keys

      # The same field-name bound as a secret denial: a name that is no
      # field name is lost and audits nothing.
      for name <- ["", String.duplicate("f", 257), "bad\nname"] do
        assert %{"error" => "lost"} =
                 AttemptFixtures.call(fixture, "record_denial", %{
                   "type" => "disclosure_refused",
                   "message" => name
                 })
      end

      refute_received {:denied, _}
      assert rows(fixture) == []
    end
  end
end
