# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.RecordTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Opus.Record
  alias Sanctum.Context

  @ref "r:local.test:0.1.0"
  @function "api#run"
  @chat "model:chat/chat@1.0.0#chat"

  setup tags do
    # Use a test-specific base path to avoid state leaking between tests
    test_path = Path.join(System.tmp_dir!(), "exec_record_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # Checkout the Ecto sandbox to isolate SQLite data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    rand_id = :rand.uniform(100_000)

    # A run over the API: the admission path every case here models but the
    # missing-origin refusal below.
    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "exec_rec_user_#{rand_id}",
        # Unique athanor per test: executions are athanor-scoped (shared within
        # a tenant), so isolation between tests is by athanor, not user.
        athanor_id: "ath_exec_rec_#{rand_id}",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true,
        via: :screen
      )
      |> Sanctum.TestContext.via(:api)

    # A run is admitted only in an athanor that stands: the test's own has a row.
    Arca.Test.Actor.athanor!(ctx.athanor_id)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: ctx, test_path: test_path}
  end

  # ============================================================================
  # Record Creation
  # ============================================================================

  describe "the origin a root records" do
    test "a root whose context names no origin is refused, with nothing written", %{ctx: ctx} do
      unnamed = Sanctum.TestContext.via(ctx, nil)
      record = reagent_run(unnamed)

      assert {:error, :no_origin} = Record.write_started(unnamed, record)
      refute Arca.Repo.get(Arca.Schemas.Execution, record.id)

      named = reagent_run(ctx)
      assert {:ok, _} = Record.write_started(ctx, named)
      assert %{origin: "programmatic"} = Arca.Repo.get!(Arca.Schemas.Execution, named.id)
    end

    test "a root reads its origin, and a child none, alike at admission and from its row",
         %{ctx: ctx} do
      root = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, root)

      child = reagent_run(ctx, parent_execution_id: root.id)
      {:ok, _} = Record.write_started(ctx, child, grant: inherited!(ctx, root.id))

      # The child's row stores its parent's origin; the record does not
      # take it for the child's own.
      child_row = Arca.Repo.get!(Arca.Schemas.Execution, child.id)
      assert child_row.origin == "programmatic"

      assert {:ok, read_root} = Record.get(ctx, root.id)
      assert {:ok, read_child} = Record.get(ctx, child.id)
      {:ok, listed} = Record.list(ctx, limit: 10)

      assert [root.admitted.origin, read_root.admitted.origin, Record.origin(root)] ==
               [:programmatic, :programmatic, :programmatic]

      assert [child.admitted.origin, read_child.admitted.origin, Record.origin(child_row)] ==
               [nil, nil, nil]

      assert Map.new(listed, &{&1.id, &1.admitted.origin}) ==
               %{root.id => :programmatic, child.id => nil}
    end
  end

  describe "the caller a root records" do
    test "each starter's admission is stored as its text and read back from the row", %{
      ctx: ctx
    } do
      for {text, starter, opts} <- starters(ctx) do
        record = reagent_run(starter, opts)
        assert {:ok, _} = Record.write_started(starter, record)

        assert Arca.Repo.get!(Arca.Schemas.Execution, record.id).caller == text,
               "#{text} from #{inspect(opts)}"

        assert {:ok, read} = Record.get(ctx, record.id)
        assert {:ok, read.admitted.caller} == Prima.Question.Caller.decode(text)
        assert Record.caller(read) == {:ok, read.admitted.caller}
      end
    end

    test "a turn's run is a root, Aqua's over the person who asked, naming its turn and " <>
           "seeded with its read threads",
         %{ctx: ctx} do
      # The turn's brain is a root of its own.
      brain =
        reagent_run(ctx,
          ref: "r:local.brain:1.0.0",
          function: @chat,
          turn_id: "turn_rec",
          read_threads: ["thr_rec"]
        )

      assert brain.read_threads == ["thr_rec"]
      assert {:ok, _} = Record.write_started(ctx, brain)
      row = Arca.Repo.get!(Arca.Schemas.Execution, brain.id)
      assert {row.caller, row.turn_id, row.parent_execution_id} == {"agent:aqua", "turn_rec", nil}

      # A root naming no turn takes no read threads from its caller.
      assert reagent_run(ctx, read_threads: ["thr_rec"]).read_threads == []

      # What it starts is its child, and reads its caller.
      child = reagent_run(ctx, parent_execution_id: brain.id)

      assert {:ok, _} = Record.write_started(ctx, child, grant: inherited!(ctx, brain.id))
      assert Arca.Repo.get!(Arca.Schemas.Execution, child.id).caller == nil
      assert {:ok, %Record{admitted: %{caller: nil}} = read} = Record.get(ctx, child.id)
      assert Record.caller(read) == {:ok, {:agent, "aqua"}}
    end

    test "a child records none, whatever its context, and reads its root's", %{ctx: ctx} do
      root = reagent_run(ctx, ref: "r:local.parent:1.0.0")
      {:ok, _} = Record.write_started(ctx, root)

      key = %{ctx | auth_method: :api_key, api_key_id: "key_rec"}

      child =
        reagent_run(key, parent_execution_id: root.id, caller: {:webhook, "wh_rec"})

      assert child.admitted.caller == nil
      {:ok, _} = Record.write_started(key, child, grant: inherited!(ctx, root.id))

      assert Arca.Repo.get!(Arca.Schemas.Execution, child.id).caller == nil
      assert {:ok, read} = Record.get(ctx, child.id)
      assert Record.caller(read) == {:ok, :person}
    end

    test "a listing reads each row's caller as a read of the row does", %{ctx: ctx} do
      ids =
        for {_text, starter, opts} <- starters(ctx) do
          record = reagent_run(starter, opts)
          {:ok, _} = Record.write_started(starter, record)
          record.id
        end

      root = List.first(ids)

      child = reagent_run(ctx, parent_execution_id: root)

      {:ok, _} = Record.write_started(ctx, child, grant: inherited!(ctx, root))

      assert {:ok, listed} = Record.list(ctx, limit: 100)
      listed = Map.new(listed, &{&1.id, &1})

      for id <- [child.id | ids] do
        assert {:ok, read} = Record.get(ctx, id)
        assert listed[id].admitted == read.admitted
        assert Record.caller(listed[id]) == Record.caller(read)
      end

      assert Record.caller(listed[child.id]) == {:ok, :person}
    end

    test "a root that recorded none reads as unknown" do
      record = %Record{
        parent_execution_id: nil,
        admitted: %{call_id: nil, origin: nil, caller: nil}
      }

      assert Record.caller(record) == {:ok, :unknown}
    end

    test "the handed option names a tincture or a webhook alone: an agent, a person or a key " <>
           "raises, so an agent's name rides only the launch stamp",
         %{ctx: ctx} do
      for handed <- [
            {:agent, "aqua"},
            :person,
            {:key, "key_rec"},
            {:tincture, ""},
            {:tincture, "t:local.page"},
            {:tincture, %{publisher: "", name: "page"}},
            {:webhook, ""},
            "agent:x"
          ] do
        assert_raise ArgumentError, fn ->
          reagent_run(ctx, caller: handed)
        end
      end
    end

    test "a stored caller the codec refuses is damage", %{ctx: ctx} do
      id = insert_row!(ctx, reference: @ref, kind: "reagent", function: @function, caller: "any")

      assert {:error, {:corrupt, {:execution, ^id}}} =
               ExUnit.CaptureLog.with_log(fn -> Record.get(ctx, id) end) |> elem(0)
    end
  end

  describe "new/4" do
    test "creates a record with UUID execution_id", %{ctx: ctx} do
      record = reagent_run(ctx)

      assert String.starts_with?(record.id, "exec_")
      uuid_part = String.replace_prefix(record.id, "exec_", "")
      assert String.length(uuid_part) == 36

      assert Regex.match?(
               ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
               uuid_part
             )
    end

    test "captures request_id from context", %{ctx: ctx} do
      ctx_with_request = %{ctx | request_id: "req_test-123"}
      record = reagent_run(ctx_with_request)

      assert record.request_id == "req_test-123"
    end

    test "captures user_id from context", %{ctx: ctx} do
      record = reagent_run(ctx)

      assert record.user_id == ctx.user_id
    end

    test "is a reagent's run by default, naming the function its call names", %{ctx: ctx} do
      record = Record.new(ctx, @ref, call(@function, %{}), function: @function)

      assert {record.kind, record.function} == {"reagent", @function}
    end

    # The longest local id the worker wire carries under its CYFR's id
    # (`Prima.Instance.Wire`), whose encoding is the wire's 256 bytes.
    test "a supplied execution or parent id the worker wire cannot carry is refused",
         %{ctx: ctx} do
      longest = "exec_" <> String.duplicate("x", 234)

      for key <- [:execution_id, :parent_execution_id] do
        assert %Record{} = Record.new(ctx, @ref, %{}, [{key, longest}, function: @function])

        for refused <- [longest <> "y", "exec x", ""] do
          assert_raise ArgumentError, ~r/^#{key} is no id/, fn ->
            Record.new(ctx, @ref, %{}, [{key, refused}, function: @function])
          end
        end
      end
    end

    test "a turn's run is a reagent's run that names its turn", %{ctx: ctx} do
      record = reagent_run(ctx, turn_id: "turn_rec")

      assert {record.kind, record.turn_id, record.parent_execution_id} ==
               {"reagent", "turn_rec", nil}
    end

    test "accepts parent_execution_id option", %{ctx: ctx} do
      record = reagent_run(ctx, parent_execution_id: "exec_parent-123")

      assert record.parent_execution_id == "exec_parent-123"
    end

    test "parent_execution_id defaults to nil", %{ctx: ctx} do
      record = reagent_run(ctx)

      assert record.parent_execution_id == nil
    end

    test "sets status to :running", %{ctx: ctx} do
      record = reagent_run(ctx)

      assert record.status == :running
    end

    test "captures started_at timestamp", %{ctx: ctx} do
      before = DateTime.utc_now()
      record = reagent_run(ctx)
      after_time = DateTime.utc_now()

      assert DateTime.compare(record.started_at, before) in [:gt, :eq]
      assert DateTime.compare(record.started_at, after_time) in [:lt, :eq]
    end
  end

  # ============================================================================
  # Status Transitions
  # ============================================================================

  describe "complete/2" do
    test "sets status to :completed", %{ctx: ctx} do
      record = reagent_run(ctx)
      completed = Record.complete(record, %{"result" => 42})

      assert completed.status == :completed
    end

    test "captures output", %{ctx: ctx} do
      record = reagent_run(ctx)
      output = %{"result" => 42, "data" => [1, 2, 3]}
      completed = Record.complete(record, output)

      assert completed.output == output
    end

    test "sets completed_at timestamp", %{ctx: ctx} do
      record = reagent_run(ctx)
      completed = Record.complete(record, %{})

      assert %DateTime{} = completed.completed_at
      assert DateTime.compare(completed.completed_at, record.started_at) in [:gt, :eq]
    end

    test "calculates duration_ms", %{ctx: ctx} do
      record = reagent_run(ctx)
      # sleep-ok: 10 ms of run, so duration_ms is at least 10
      :timer.sleep(10)
      completed = Record.complete(record, %{})

      assert completed.duration_ms >= 10
    end
  end

  describe "fail/2" do
    test "sets status to :failed", %{ctx: ctx} do
      record = reagent_run(ctx)
      failed = Record.fail(record, "Something went wrong")

      assert failed.status == :failed
    end

    test "captures error message", %{ctx: ctx} do
      record = reagent_run(ctx)
      failed = Record.fail(record, "Reagent crashed")

      assert failed.error == "Reagent crashed"
    end

    test "sets completed_at timestamp", %{ctx: ctx} do
      record = reagent_run(ctx)
      failed = Record.fail(record, "error")

      assert %DateTime{} = failed.completed_at
    end

    test "calculates duration_ms", %{ctx: ctx} do
      record = reagent_run(ctx)
      # sleep-ok: 10 ms of run, so duration_ms is at least 10
      :timer.sleep(10)
      failed = Record.fail(record, "error")

      assert failed.duration_ms >= 10
    end
  end

  # ============================================================================
  # Crash-Resilient Storage
  # ============================================================================

  describe "write_started/2" do
    test "writes execution start to SQLite", %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)

      # Verify record exists in SQLite
      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record != nil
      assert db_record.id == record.id
      assert db_record.user_id == record.user_id
      assert db_record.status == "running"

      # Reference is stored as a plain string (not JSON)
      assert db_record.reference == @ref

      # The row keeps an envelope of the input, never the input: what ran,
      # a digest to tell inputs apart, sizes and keys.
      sent = call(@function, %{"a" => 1})
      {:ok, input} = Jason.decode(db_record.input)

      assert input == %{
               "envelope" => "v1",
               "reference" => @ref,
               "keys" => ["args", "function"],
               "bytes" => byte_size(Jason.encode!(sent)),
               "input_hash" => Arca.Execution.hash_input(sent)
             }

      assert db_record.input_hash == input["input_hash"]
    end

    test "the input's envelope reads no member of the reagent's arguments", %{ctx: ctx} do
      data = Base.encode64("secret bytes")

      args = %{
        "task" => "look at this",
        "attachments" => [%{"filename" => "a.txt", "media_type" => "text/plain", "data" => data}]
      }

      record = reagent_run(ctx, args: args)
      {:ok, _} = Record.write_started(ctx, record)
      {:ok, input} = Jason.decode(Arca.Repo.get(Arca.Schemas.Execution, record.id).input)

      assert Enum.sort(Map.keys(input)) == ~w(bytes envelope input_hash keys reference)

      assert input["keys"] == ["args", "function"]

      for said <- [data, "look at this", "a.txt", "attachments"],
          do: refute(String.contains?(Jason.encode!(input), said))
    end

    test "every output is an envelope on the row and bytes in the payload store, read back joined",
         %{ctx: ctx} do
      request = %{"request" => %{"model" => "m", "messages" => []}}

      # A turn's model call, a root of its own naming its turn.
      child =
        reagent_run(ctx,
          ref: "r:local.openai:2.0.0",
          function: @chat,
          args: request,
          turn_id: "trn_1"
        )

      {:ok, _} = Record.write_started(ctx, child, retention_class: "chat_step")

      # A model's result, its usage among it: the row's envelope reads
      # nothing of it.
      reply = %{
        "ok" => %{
          "content" => [%{"text" => "the reply"}],
          "stop-reason" => "end-turn",
          "usage" => %{"input-tokens" => 9, "output-tokens" => 2}
        }
      }

      {:ok, _read_threads} =
        Record.write_completed(Record.complete(child, reply), retention_class: "chat_step")

      {:ok, output} = Jason.decode(Arca.Repo.get(Arca.Schemas.Execution, child.id).output)

      assert output == %{
               "envelope" => "v1",
               "output_hash" => Prima.Digest.sha256(Jason.encode!(reply)),
               "bytes" => byte_size(Jason.encode!(reply))
             }

      # The bytes are the attempt's payload, under the run's class; the
      # input was kept with admission.
      assert {:ok, %{retention_class: "chat_step", attempt: attempt}, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), child.id, "result")

      assert attempt == child.attempt
      assert Jason.decode!(bytes) == reply

      assert {:ok, _, input} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), child.id, "input")

      assert Jason.decode!(input) == call(@chat, request)

      # A read joins them back; swept, the envelope alone answers.
      assert {:ok, %{output: ^reply}} = Record.get(ctx, child.id)
      old = DateTime.add(DateTime.utc_now(), -2 * 86_400, :second)
      {2, _} = Arca.Repo.update_all(Arca.Schemas.ExecutionPayload, set: [inserted_at: old])

      {:ok, 2} =
        Arca.ExecutionPayloads.delete_older_than_days(Sanctum.Context.actor(ctx), 1, ["chat_step"])

      assert {:ok, %{output: %{"envelope" => "v1"}}} = Record.get(ctx, child.id)
    end

    test "the row's envelope reads nothing of a result: a declined model answer's is the same shape",
         %{ctx: ctx} do
      record =
        reagent_run(ctx,
          ref: "r:local.openai:2.0.0",
          function: @chat,
          args: %{"request" => %{"model" => "m", "messages" => []}}
        )

      {:ok, _} = Record.write_started(ctx, record)

      declined = %{
        "err" => %{"kind" => "rate-limited", "message" => "slow down", "provider" => nil}
      }

      {:ok, _read_threads} =
        Record.write_completed(Record.complete(record, declined), retention_class: "api")

      assert Jason.decode!(Arca.Repo.get(Arca.Schemas.Execution, record.id).output) == %{
               "envelope" => "v1",
               "output_hash" => Prima.Digest.sha256(Jason.encode!(declined)),
               "bytes" => byte_size(Jason.encode!(declined))
             }
    end

    test "any other reagent's output is the same shape, under its own class", %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      assert Record.default_retention_class(ctx) == "api"
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, _read_threads} =
        Record.write_completed(Record.complete(record, %{"sum" => 2}),
          retention_class: "api"
        )

      assert {:ok, %{"envelope" => "v1"}} =
               Jason.decode(Arca.Repo.get(Arca.Schemas.Execution, record.id).output)

      assert {:ok, %{retention_class: "api"}, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), record.id, "result")

      assert Jason.decode!(bytes) == %{"sum" => 2}
      assert {:ok, %{output: %{"sum" => 2}}} = Record.get(ctx, record.id)
    end

    test "an attempt this control plane holds names the open activation as its holder",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)
      {:ok, activation} = Arca.ControlPlane.owner(ctx.instance)

      # No worker service holds it: the opening that holds the lease does,
      # so the next opening finds it abandoned.
      assert %{service_id: nil, boot_id: ^activation} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), record.id)
    end

    test "a result that cannot be kept closes the attempt result_lost, never as completed",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)

      Application.put_env(:arca, :execution_payload_store, __MODULE__.RefusingStore)
      on_exit(fn -> Application.delete_env(:arca, :execution_payload_store) end)

      assert {:error, {:result_lost, :disk_full}} =
               Record.write_completed(Record.complete(record, %{"sum" => 2}),
                 retention_class: "api"
               )

      row = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert row.status == "failed"
      assert row.error_message == "result not retained"

      assert %{state: "failed", outcome: "result_lost"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), record.id)

      # An input that cannot be kept admits nothing.
      other = reagent_run(ctx, args: %{"b" => 2})
      assert {:error, {:payload_not_retained, :disk_full}} = Record.write_started(ctx, other)
      assert Arca.Repo.get(Arca.Schemas.Execution, other.id) == nil
    end

    test "a result and an ending that both cannot be kept answer not_recorded, never result_lost",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)

      Prima.Test.Env.put_app_env(:arca, :execution_payload_store, __MODULE__.RefusingStore)
      Cyfr.Test.StoreRefusal.refuse_update!("executions", [{"status", "failed"}])

      assert {:error, {:not_recorded, _sentence}} =
               Record.write_completed(Record.complete(record, %{"sum" => 2}),
                 retention_class: "api"
               )

      assert %{status: "running"} = Arca.Repo.get(Arca.Schemas.Execution, record.id)
    end

    test "stores the function a reagent's run calls", %{ctx: ctx} do
      record = reagent_run(ctx, function: @chat)
      {:ok, _} = Record.write_started(ctx, record)

      assert %{kind: "reagent", function: @chat} =
               Arca.Repo.get(Arca.Schemas.Execution, record.id)
    end

    test "includes reference_digest in record", %{ctx: ctx} do
      digest = "sha256:abc123def456"
      record = %{reagent_run(ctx) | reference_digest: digest}
      {:ok, _} = Record.write_started(ctx, record)

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.reference_digest == digest
    end

    test "includes parent_execution_id in record", %{ctx: ctx} do
      parent = parent!(ctx)

      record = reagent_run(ctx, parent_execution_id: parent)

      {:ok, _} = Record.write_started(ctx, record, grant: inherited!(ctx, parent))

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.parent_execution_id == parent
    end

    test "a child whose parent is not a row inherits no grant", %{ctx: ctx} do
      assert {:error, :not_standing} =
               Record.inherited_grant(ctx.instance, ctx.athanor_id, "exec_parent-456")
    end

    test "parent_execution_id nil when not set", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.parent_execution_id == nil
    end
  end

  describe "the read round-trip" do
    test "get/2 restores the stamped activation graph; list/2 omits payloads by design",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      graph = ~s({"canonical":"jcs-1","nodes":{}})
      record = %{record | activation_graph: graph}

      {:ok, _} = Record.write_started(ctx, record)

      # The declared struct field must survive a database read.
      assert {:ok, read} = Record.get(ctx, record.id)
      assert read.activation_graph == graph

      # The list select omits payload columns (input, output, host_policy,
      # the graph) — list rows are summaries, get/2 is the full read.
      assert {:ok, [row]} = Record.list(ctx, limit: 5)
      assert row.activation_graph == nil
    end
  end

  describe "a row's stored JSON" do
    test "a NULL host policy and output read as absent, beside the input's envelope",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)

      assert {:ok, %{input: %{"envelope" => "v1"}, host_policy: nil, output: nil}} =
               Record.get(ctx, record.id)
    end

    for column <- [:input, :host_policy, :output] do
      @tag capture_log: true
      test "a row whose #{column} is stored as bytes that are not JSON is refused as damaged",
           %{ctx: ctx} do
        record = reagent_run(ctx, args: %{"a" => 1})
        {:ok, _} = Record.write_started(ctx, record)
        id = record.id

        {1, _} =
          from(e in "executions", where: e.id == ^id)
          |> Arca.Repo.update_all(set: [{unquote(column), "{"}])

        assert {:error, {:corrupt, {:execution, ^id}}} = Record.get(ctx, id)

        # A listing reads no payload column, so its summary of the row stands.
        assert {:ok, [%{id: ^id}]} = Record.list(ctx)
      end
    end
  end

  describe "the row shape has one owner" do
    test "write_started's attrs are exactly the schema's start fields" do
      # The schema owns the shape; the engine's write attrs must not
      # drift from what start_changeset/1 casts.
      assert Enum.sort(Arca.Execution.start_fields()) ==
               Enum.sort(
                 Arca.Execution.fields() --
                   [
                     :completed_at,
                     :duration_ms,
                     :error_message,
                     :error_class,
                     :output,
                     :uncertain_posts
                   ]
               )
    end
  end

  describe "write_completed/2" do
    test "updates record with completion data", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      completed = Record.complete(record, %{"result" => 42})
      {:ok, _read_threads} = Record.write_completed(completed, retention_class: "api")

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.status == "completed"
      assert db_record.completed_at != nil
      assert is_integer(db_record.duration_ms)

      {:ok, output} = Jason.decode(db_record.output)
      assert output["envelope"] == "v1"
    end

    test "answers the run's read threads as its terminal write read them", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      :ok =
        Arca.Execution.join_threads(Sanctum.Context.actor(ctx), record.id, ["thr_b", "thr_a"])

      completed = Record.complete(record, %{"result" => 42})

      assert Record.write_completed(completed, retention_class: "api") ==
               {:ok, ["thr_a", "thr_b"]}
    end

    test "rejects non-completed records", %{ctx: ctx} do
      record = reagent_run(ctx)
      result = Record.write_completed(record, retention_class: "api")

      assert {:error, _} = result
    end
  end

  describe "a terminal event" do
    # One event has one shape: what a subscriber receives live is what a
    # reader of the stored stream reads back.
    test "is received live as it is read back, outcome included", %{ctx: ctx} do
      completed = reagent_run(ctx)
      failed = reagent_run(ctx)
      cancelled = reagent_run(ctx)

      for record <- [completed, failed, cancelled] do
        {:ok, _} = Record.write_started(ctx, record)
        :ok = Opus.Events.subscribe(record.id, ctx)
      end

      {:ok, _} =
        Record.write_completed(Record.complete(completed, %{"result" => 42}),
          retention_class: "api"
        )

      :ok = Record.write_failed(Record.fail(failed, "Reagent crashed"))
      {:ok, _} = Record.cancel(ctx, cancelled.id)

      shapes =
        for record <- [completed, failed, cancelled] do
          live = received_terminal(record.id)
          stored = List.last(Opus.Events.since(ctx.instance, record.id, {0, 0}, ctx.athanor_id))
          {live.type, live.data, stored.data}
        end

      assert [
               {"execution.completed", %{"outcome" => "ok"} = completed_live, completed_live},
               {"execution.failed", %{"outcome" => "error"} = failed_live, failed_live},
               {"execution.cancelled", %{"outcome" => "cancelled"} = cancelled_live,
                cancelled_live}
             ] = shapes
    end
  end

  defp received_terminal(id) do
    # Each record is subscribed after its start, so its first lifecycle
    # event received is its terminal one.
    receive do
      %Cyfr.Bus.ExecutionEvent{execution_id: ^id, type: "execution." <> _} = message ->
        Cyfr.Bus.ExecutionEvent.event(message)
    after
      2_000 -> flunk("no terminal event was received for #{id}")
    end
  end

  describe "write_failed/1" do
    test "updates record with failure data", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      failed = Record.fail(record, "Reagent crashed")
      :ok = Record.write_failed(failed)

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.status == "failed"
      assert db_record.error_message == "Reagent crashed"
    end

    test "updates record with cancelled status", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, cancelled} = Record.cancel(ctx, record.id)

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.status == "cancelled"
      assert cancelled.status == :cancelled
    end

    test "rejects non-failed/cancelled records", %{ctx: ctx} do
      record = reagent_run(ctx)
      result = Record.write_failed(record)

      assert {:error, _} = result
    end
  end

  # ============================================================================
  # Crash Detection (started without completed/failed)
  # ============================================================================

  describe "parent_execution_id roundtrip" do
    test "write_started and get roundtrip preserves parent_execution_id", %{ctx: ctx} do
      parent = parent!(ctx)

      record = reagent_run(ctx, parent_execution_id: parent)

      {:ok, _} = Record.write_started(ctx, record, grant: inherited!(ctx, parent))

      {:ok, loaded} = Record.get(ctx, record.id)
      assert loaded.parent_execution_id == parent
    end

    test "nil parent_execution_id roundtrips correctly", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, loaded} = Record.get(ctx, record.id)
      assert loaded.parent_execution_id == nil
    end
  end

  describe "crash detection" do
    test "record with only started has :running status", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      # Load record - should show as running (crashed/interrupted)
      {:ok, loaded} = Record.get(ctx, record.id)

      assert loaded.status == :running
      assert loaded.completed_at == nil
    end

    test "record with started and completed has :completed status", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      completed = Record.complete(record, %{"result" => 42})
      {:ok, _read_threads} = Record.write_completed(completed, retention_class: "api")

      {:ok, loaded} = Record.get(ctx, record.id)

      assert loaded.status == :completed
      assert loaded.output == %{"result" => 42}
    end

    test "record with started and failed has :failed status", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      failed = Record.fail(record, "boom")
      :ok = Record.write_failed(failed)

      {:ok, loaded} = Record.get(ctx, record.id)

      assert loaded.status == :failed
      assert loaded.error == "boom"
    end
  end

  # ============================================================================
  # Concurrent Executions
  # ============================================================================

  describe "concurrent executions" do
    test "multiple concurrent executions have unique IDs", %{ctx: ctx} do
      records =
        for _ <- 1..10 do
          reagent_run(ctx)
        end

      ids = Enum.map(records, & &1.id)
      unique_ids = Enum.uniq(ids)

      assert length(unique_ids) == 10
    end

    test "concurrent writes don't conflict", %{ctx: ctx} do
      records =
        for i <- 1..5 do
          reagent_run(ctx, ref: "r:local.test-#{i}:0.1.0", args: %{"i" => i})
        end

      # Write all started records concurrently
      tasks =
        for record <- records do
          Task.async(fn ->
            Record.write_started(ctx, record)
          end)
        end

      results = Task.await_many(tasks)
      assert Enum.all?(results, &match?({:ok, %Record{}}, &1))

      # Verify all can be loaded
      for record <- records do
        {:ok, loaded} = Record.get(ctx, record.id)
        assert loaded.id == record.id
      end
    end
  end

  # ============================================================================
  # List and Filter
  # ============================================================================

  describe "list/2" do
    test "returns empty list when no executions", %{ctx: ctx} do
      {:ok, records} = Record.list(ctx)

      assert records == []
    end

    test "returns executions sorted by started_at descending", %{ctx: ctx} do
      # Create records with small delays to ensure different timestamps
      records =
        for i <- 1..3 do
          record = reagent_run(ctx, ref: "r:local.test-#{i}:0.1.0")
          {:ok, _} = Record.write_started(ctx, record)
          # sleep-ok: the clock ticks between starts, so the three started_at values order the
          # list
          :timer.sleep(10)
          record
        end

      {:ok, loaded} = Record.list(ctx)

      # Most recent first
      assert length(loaded) == 3
      assert hd(loaded).id == List.last(records).id
    end

    test "respects limit option", %{ctx: ctx} do
      for i <- 1..5 do
        record = reagent_run(ctx, ref: "r:local.test-#{i}:0.1.0")
        {:ok, _} = Record.write_started(ctx, record)
      end

      {:ok, loaded} = Record.list(ctx, limit: 2)

      assert length(loaded) == 2
    end

    test "filters by status", %{ctx: ctx} do
      # Create one running and one completed
      running = reagent_run(ctx, ref: "r:local.running:0.1.0")
      {:ok, _} = Record.write_started(ctx, running)

      completed_record = reagent_run(ctx, ref: "r:local.completed:0.1.0")
      {:ok, _} = Record.write_started(ctx, completed_record)
      completed = Record.complete(completed_record, %{})
      {:ok, _read_threads} = Record.write_completed(completed, retention_class: "api")

      # Filter by running
      {:ok, running_list} = Record.list(ctx, status: :running)
      assert length(running_list) == 1
      assert hd(running_list).status == :running

      # Filter by completed
      {:ok, completed_list} = Record.list(ctx, status: :completed)
      assert length(completed_list) == 1
      assert hd(completed_list).status == :completed
    end
  end

  # ============================================================================
  # Cancel
  # ============================================================================

  describe "lifecycle events" do
    test "every write appends its row, numbered in order, and a lost result is its own kind",
         %{ctx: ctx} do
      record = reagent_run(ctx, args: %{"a" => 1})
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, _read_threads} =
        Record.write_completed(Record.complete(record, %{"sum" => 2}),
          retention_class: "api"
        )

      {:ok, rows} = Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), record.id, 0)

      assert [
               %{seq: 1, type: "execution.started"},
               %{seq: 2, type: "execution.completed"}
             ] = rows

      assert %{"attempt" => attempt} = Arca.ExecutionEvents.data(hd(rows))
      assert attempt == record.attempt
      assert %{"status" => "completed"} = Arca.ExecutionEvents.data(List.last(rows))

      failed = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, failed)
      :ok = Record.write_failed(Record.fail(failed, "boom"))

      assert {:ok, [_, %{type: "execution.failed"} = row]} =
               Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), failed.id, 0)

      assert %{"error" => "boom"} = Arca.ExecutionEvents.data(row)

      lost = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, lost)
      Application.put_env(:arca, :execution_payload_store, __MODULE__.RefusingStore)
      on_exit(fn -> Application.delete_env(:arca, :execution_payload_store) end)

      {:error, {:result_lost, _}} =
        Record.write_completed(Record.complete(lost, %{"sum" => 2}),
          retention_class: "api"
        )

      assert {:ok, [_, %{type: "execution.result_lost"}]} =
               Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), lost.id, 0)
    end
  end

  describe "cancel/2" do
    @tag capture_log: true
    test "an unavailable execution table returns the storage refusal without cancelling", %{
      ctx: ctx
    } do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      # DDL stays inside this synchronous test's sandbox transaction.
      Arca.Repo.query!("ALTER TABLE executions RENAME TO unavailable_executions")

      try do
        assert {:error, :database_error} = Record.cancel(ctx, record.id)
      after
        Arca.Repo.query!("ALTER TABLE unavailable_executions RENAME TO executions")
      end

      assert {:ok, %{status: :running}} = Record.get(ctx, record.id)
    end

    test "cancels a running execution", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, cancelled} = Record.cancel(ctx, record.id)

      assert cancelled.status == :cancelled
    end

    test "returns error for completed execution", %{ctx: ctx} do
      record = reagent_run(ctx)
      {:ok, _} = Record.write_started(ctx, record)
      completed = Record.complete(record, %{})
      {:ok, _read_threads} = Record.write_completed(completed, retention_class: "api")

      result = Record.cancel(ctx, record.id)

      assert {:error, :not_cancellable} = result
    end

    test "returns error for non-existent execution", %{ctx: ctx} do
      result = Record.cancel(ctx, "exec_nonexistent")

      assert {:error, :not_found} = result
    end
  end

  # ============================================================================
  # Reference Normalization
  # ============================================================================

  describe "reference normalization" do
    test "string reference is stored as-is", %{ctx: ctx} do
      record = reagent_run(ctx, ref: "r:local.openrouter:0.1.0")
      {:ok, _} = Record.write_started(ctx, record)

      db_record = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert db_record.reference == "r:local.openrouter:0.1.0"
    end

    test "string reference roundtrips through a read", %{ctx: ctx} do
      record = reagent_run(ctx, ref: "r:local.list-models:0.1.0")
      {:ok, _} = Record.write_started(ctx, record)

      {:ok, loaded} = Record.get(ctx, record.id)
      assert loaded.reference == "r:local.list-models:0.1.0"
    end
  end

  describe "a row's kind" do
    test "a read-back row carries its kind and function: a reagent's run its function",
         %{ctx: ctx} do
      run = reagent_run(ctx, ref: "r:local.demo:1.0.0")
      {:ok, _} = Record.write_started(ctx, run)
      assert {:ok, %{kind: "reagent", function: @function}} = Record.get(ctx, run.id)

      assert {:ok, listed} = Record.list(ctx)

      assert Map.new(listed, &{&1.id, {&1.kind, &1.function}}) == %{
               run.id => {"reagent", @function}
             }
    end

    test "an MCP tool call's row reads back as a tool_call naming no function, with nothing " <>
           "logged",
         %{ctx: ctx} do
      id = insert_row!(ctx, kind: "tool_call")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{kind: "tool_call", function: nil}} = Record.get(ctx, id)
          assert {:ok, records} = Record.list(ctx)
          assert [%{kind: "tool_call", function: nil}] = Enum.filter(records, &(&1.id == id))
        end)

      refute log =~ "stored damaged"
    end

    for kind <- ["entry", "widget"] do
      @tag capture_log: true
      test "a row of kind #{inspect(kind)}, outside Arca.Execution.kinds/0, reads as damaged",
           %{ctx: ctx} do
        refute unquote(kind) in Arca.Execution.kinds()
        id = insert_row!(ctx, kind: unquote(kind))

        assert {:error, {:corrupt, {:execution, ^id}}} = Record.get(ctx, id)
        assert {:error, {:corrupt, {:execution, ^id}}} = Record.list(ctx)
      end
    end
  end

  # What each starter's admission hands the record: its context, as
  # its entry builds it, and the options only that entry passes.
  defp starters(ctx) do
    key = %{ctx | auth_method: :api_key, api_key_id: "key_rec"}
    device = %{ctx | auth_method: :device, client_id: "cli_rec"}
    system = %{ctx | auth_method: :system}
    launch = %{read_threads: [], agent: "aqua"}
    page = %{publisher: "local", name: "page"}

    # A frame's context, as its credential's verification builds it.
    framed = fn version ->
      %{
        ctx
        | auth_method: :tincture,
          frame: %{
            id: "fcr_rec",
            frame_id: "frm_rec",
            reference: Map.put(page, :version, version),
            version_digest: "sha256:rec",
            mode: :live
          }
      }
    end

    # A person's context the shell made a call for a frame under (a
    # control, a feed's press, a request the person approved), as
    # `PrismWeb.ShellLive` reads it from the frame's credential row.
    shell_framed = %{ctx | frame_thread: :unbound, frame_ref: Map.put(page, :version, "1.0.0")}

    [
      {"person", ctx, []},
      {"key:key_rec", key, []},
      {"device:cli_rec", device, []},
      {"webhook:wh_rec", system, [caller: {:webhook, "wh_rec"}]},
      {"tincture:local.page", system, [caller: {:tincture, page}]},
      # A frame's credential names its tincture's version; the caller does
      # not, so every version of one tincture is the same caller.
      {"tincture:local.page", framed.("1.0.0"), []},
      {"tincture:local.page", framed.("2.0.0"), []},
      # The shell's call for a frame is the frame's, over the person whose
      # page it is, whichever thread the frame draws.
      {"tincture:local.page", shell_framed, []},
      {"tincture:local.page", %{shell_framed | frame_thread: "thread_rec"}, []},
      # Nearer starters win: an agent over the person whose turn launched
      # it, a frame over the key behind it and over the person, a
      # webhook over a key. A schedule's row names a claimed occurrence,
      # so its cases are the scheduler's (`Cyfr.AdmissionOriginTest`).
      {"agent:aqua", ctx, [launch: Map.put(launch, :execution_id, Record.generate_id())]},
      {"tincture:local.page", key, [caller: {:tincture, page}]},
      {"tincture:local.page", ctx, [caller: {:tincture, page}]},
      {"tincture:local.page", %{framed.("1.0.0") | api_key_id: "key_rec"}, []},
      {"webhook:wh_rec", key, [caller: {:webhook, "wh_rec"}]},
      # The server's own context and one no sign-in proved name no
      # starter.
      {"unknown", system, []},
      {"unknown", %{ctx | authenticated: false}, []}
    ]
  end

  # A row as a writer outside `Opus.Record` stamps it (`Opus.ToolServers.Proxy`
  # writes an MCP tool call's), with `attrs` over its columns. With no parent
  # it is a root, and carries its own id as its root, as `Record.new/4` stamps one.
  defp insert_row!(ctx, attrs) do
    id = Prima.UUID7.execution_id()

    {1, _} =
      Arca.Repo.insert_all("executions", [
        Map.merge(
          %{
            id: id,
            root_execution_id: id,
            athanor_id: ctx.athanor_id,
            user_id: ctx.user_id,
            reference: "mcp-server:remote_tool",
            started_at: NaiveDateTime.utc_now(),
            status: "running"
          },
          Map.new(attrs)
        )
      ])

    id
  end

  # ============================================================================
  # Correlation ID Format
  # ============================================================================

  describe "correlation ID format" do
    test "execution_id follows exec_<uuid> format", %{ctx: ctx} do
      record = reagent_run(ctx)

      assert String.starts_with?(record.id, "exec_")

      uuid_part = String.replace_prefix(record.id, "exec_", "")
      # UUID format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
      assert Regex.match?(
               ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
               uuid_part
             )
    end

    test "execution IDs are unique", %{ctx: ctx} do
      record1 = reagent_run(ctx, ref: "r:local.test1:0.1.0")
      record2 = reagent_run(ctx, ref: "r:local.test2:0.1.0")

      assert record1.id != record2.id
    end
  end

  defmodule RefusingStore do
    @moduledoc false
    @behaviour Arca.ExecutionPayloads.Store

    @impl true
    def put(_ctx, _segments, _bytes), do: {:error, :disk_full}
    @impl true
    def get(_ctx, _segments), do: {:error, :not_found}
    @impl true
    def delete(_ctx, _segments), do: :ok
  end

  describe "a retained input" do
    test "is what the store keeps, while the row's hash and envelope describe the input sent",
         %{ctx: ctx} do
      sent = call(@function, %{"text" => "hello", "transient" => "ROOM"})
      kept = call(@function, %{"text" => "hello"})

      record = reagent_run(ctx, args: sent["args"])
      assert record.input == sent
      {:ok, _} = Record.write_started(ctx, record, retained_input: kept)

      assert {:ok, _payload, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), record.id, "input")

      assert Jason.decode!(bytes) == kept

      row = Arca.Repo.get(Arca.Schemas.Execution, record.id)
      assert row.input_hash == Arca.Execution.hash_input(sent)
      assert %{"keys" => ["args", "function"]} = Jason.decode!(row.input)
    end
  end

  # The stamp a child of `parent` is admitted under, as admission names it.
  defp inherited!(ctx, parent) do
    {:ok, grant} = Record.inherited_grant(ctx.instance, ctx.athanor_id, parent)
    grant
  end

  # A parent row, admitted with its attempt: a child inherits the grant it
  # stores.
  defp parent!(ctx) do
    parent = reagent_run(ctx, ref: "r:local.parent:1.0.0")
    {:ok, _} = Record.write_started(ctx, parent)
    parent.id
  end

  # A reagent's run of `@ref` (`:ref` another), its input the call document
  # of `:function` (default `@function`) with `:args` (default none), the
  # rest of `opts` the record's own.
  defp reagent_run(ctx, opts \\ []) do
    {ref, opts} = Keyword.pop(opts, :ref, @ref)
    {function, opts} = Keyword.pop(opts, :function, @function)
    {args, opts} = Keyword.pop(opts, :args, %{})
    Record.new(ctx, ref, call(function, args), [function: function] ++ opts)
  end

  defp call(function, args), do: %{"function" => function, "args" => args}
end
