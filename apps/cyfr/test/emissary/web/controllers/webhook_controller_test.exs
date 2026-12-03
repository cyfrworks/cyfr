# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.WebhookControllerTest do
  use CyfrWeb.ConnCase, async: false

  require Arca.Repo.Errors

  alias Cyfr.Test.ScriptedWorkerListener
  alias Sanctum.Webhook

  # A worker service that answers its status as itself, `wrk_once`, the
  # first time it is asked, and as another service every time after: a
  # delivery's availability check finds it, and its run's own lookup of a
  # worker skips it.
  defmodule AnswersOnce do
    @moduledoc false
    @behaviour Prima.WorkerAPI

    def child_spec(_opts) do
      %{id: __MODULE__, start: {Agent, :start_link, [fn -> 0 end, [name: __MODULE__]]}}
    end

    @impl true
    def start(_token, _input, _sealed_keys), do: {:error, :malformed}

    @impl true
    def kill(_execution_id), do: {:error, :not_found}

    @impl true
    def status do
      asked = Agent.get_and_update(__MODULE__, &{&1, &1 + 1})

      {:ok,
       %{
         service: if(asked == 0, do: "wrk_once", else: "wrk_elsewhere"),
         boot: "boot_once",
         runners: %{fresh: 1, idle: 0, busy: 0, tainted: 0},
         attempts: [],
         memory_bytes: nil,
         refusal: nil
       }}
    end
  end

  setup do
    # Each hook targets a unique registered-but-artifact-less reagent:
    # create-time target validation passes, while execution still fails
    # cleanly (blob fetch finds nothing). The controller dispatches async,
    # so that failure surfaces as `[:invoke, :stop]` telemetry with
    # `status: :error` from inside the spawned task — the HTTP response is
    # always `200 {"status":"accepted",...}` regardless.

    # Attach a single telemetry handler (per-test, detached on exit) so tests
    # can synchronize on the async invoke completing.
    handler_id = "wh-ctrl-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:cyfr, :emissary, :webhook, :invoke, :stop],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    Sanctum.TestContext.ready!(Sanctum.TestContext.athanor_id())
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp create_hook!(ctx, name, opts \\ %{}) do
    target = "wh-target-#{System.unique_integer([:positive])}"
    Sanctum.Test.EntryHelpers.register_test_entry(target, "1.0.0", "r", %{})
    # A webhook's runs are webhook runs: the grant names them.
    profile =
      Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.#{target}")

    {:ok, result} =
      Sanctum.TestContext.create_webhook(
        ctx,
        Map.merge(
          %{
            name: name,
            target_ref: "r:local.#{target}",
            function: "api#run",
            profile_id: profile
          },
          opts
        )
        |> Map.put_new(:replay_protection, "none")
      )

    result
  end

  # Ecto.Query's `where` is a macro, so the pin lives inside a function that
  # imports it rather than at the call site.
  defp unbind_query(slug) do
    import Ecto.Query, only: [where: 3]
    where(Arca.Schemas.Webhook, [w], w.slug == ^slug)
  end

  # The functions document an entry's row holds, replaced as stored
  # (`Arca.Schemas.Entry`).
  defp put_functions!(name, functions) do
    import Ecto.Query, only: [where: 3]

    {1, _} =
      Arca.Schemas.Entry
      |> where([e], e.name == ^name and e.kind == "r")
      |> Arca.Repo.update_all(set: [functions: Jason.encode!(functions)])

    :ok
  end

  defp hmac_hex(secret, body) do
    :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
  end

  defp post_signed(conn, slug, secret, body, header \\ "x-cyfr-signature") do
    sig = "sha256=" <> hmac_hex(secret, body)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header(header, sig)
    |> post("/hooks/" <> slug, body)
  end

  describe "POST /hooks/:slug — the shipped rate limits" do
    # Each test sends from an address of its own; the limits are checked
    # before the signature, so an unsigned delivery is counted as any is.
    defp unsigned(conn, slug, n) do
      %{conn | remote_ip: {198, 51, 102, n}}
      |> put_req_header("content-type", "application/json")
      |> post("/hooks/" <> slug, ~s({}))
    end

    test "a known webhook takes 100 deliveries a minute and refuses the next",
         %{conn: conn, ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "ceiling")

      for _ <- 1..100, do: assert(unsigned(conn, slug, 1).status == 401)

      over = unsigned(conn, slug, 1)
      assert json_response(over, 429)["code"] == "rate_limited"
      assert [_seconds] = get_resp_header(over, "retry-after")
    end

    test "unknown slugs from one address take 10 a minute together and refuse the next",
         %{conn: conn} do
      for n <- 1..10, do: assert(unsigned(conn, "wh_unknown_#{n}", 2).status == 404)

      assert unsigned(conn, "wh_unknown_11", 2).status == 429
    end

    # 6,000 a minute is too many to run up in a test; the proof is in two
    # halves: the machine setting's shipped value is what its accessor
    # answers unset, and the per-address ceiling is that setting.
    test "one address's ceiling across every webhook is the operator's, shipped at 6,000",
         %{conn: conn, ctx: ctx} do
      assert Application.fetch_env(:cyfr, :webhook_per_ip_rate_limit_max) == :error
      assert Cyfr.RuntimeConfig.webhook_per_ip_rate_limit_max() == 6_000

      Cyfr.Test.Settings.machine(:webhook_per_ip_rate_limit_max, 3)
      slugs = for n <- 1..4, do: create_hook!(ctx, "per-ip-#{n}").slug

      for slug <- Enum.take(slugs, 3), do: assert(unsigned(conn, slug, 3).status == 401)
      assert unsigned(conn, List.last(slugs), 3).status == 429
    end
  end

  describe "POST /hooks/:slug — auth boundaries" do
    test "404 on unknown slug", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cyfr-signature", "sha256=deadbeef")
        |> post("/hooks/wh_does_not_exist", ~s({}))

      assert conn.status == 404
      assert json_response(conn, 404)["code"] == "not_found"
    end

    test "404 on disabled webhook (no enumeration leak)", %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} = create_hook!(ctx, "disabled")
      :ok = Webhook.revoke(ctx, "disabled")

      body = ~s({})
      conn = post_signed(conn, slug, secret, body)

      assert conn.status == 404
    end

    test "the channel is the athanor's: an archived athanor or a denied creator closes it (no enumeration leak)",
         %{conn: conn, ctx: ctx} do
      n = System.unique_integer([:positive])

      # The creator is a person this server knows, in their own athanor.
      {:ok, creator} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|hooks-#{n}",
          provider: "github",
          email: "hooks#{n}@example.com",
          verified: true
        })

      athanor = Sanctum.Test.People.athanor!(creator)
      in_athanor = %{ctx | user_id: creator.id, athanor_id: athanor.id}

      target = "wh-chan-#{n}"

      Sanctum.Test.EntryHelpers.register_test_entry(target, "1.0.0", "r", %{}, in_athanor)

      profile =
        Sanctum.Test.ConsentFixtures.bindable_profile(in_athanor, "r:local.#{target}")

      {:ok, %{slug: slug, secret: secret}} =
        Sanctum.TestContext.create_webhook(in_athanor, %{
          name: "channel",
          replay_protection: "none",
          target_ref: "r:local.#{target}",
          function: "api#run",
          profile_id: profile
        })

      refute post_signed(conn, slug, secret, ~s({})).status == 404

      # an archived athanor closes it, without leaking existence
      Sanctum.TestContext.archive!(athanor.id)
      conn2 = post_signed(conn, slug, secret, ~s({}))
      assert conn2.status == 404
      assert json_response(conn2, 404)["code"] == "not_found"
      Sanctum.TestContext.reopen!(athanor.id)

      # a creator that names nobody, of any shape, closes it; one of the
      # server's own principals keeps it
      for nobody <- ["github|https://github.com|nobody-#{n}", "usr_nobody-#{n}"] do
        {1, _} = Arca.Repo.update_all(unbind_query(slug), set: [created_by: nobody])
        assert post_signed(conn, slug, secret, ~s({})).status == 404
      end

      {1, _} = Arca.Repo.update_all(unbind_query(slug), set: [created_by: "_seed"])
      refute post_signed(conn, slug, secret, ~s({})).status == 404
      {1, _} = Arca.Repo.update_all(unbind_query(slug), set: [created_by: creator.id])

      # a denied creator closes it too
      {:ok, _} = Sanctum.Tenancy.Users.deny(Arca.Test.SuiteBoot.instance(), creator)
      assert post_signed(conn, slug, secret, ~s({})).status == 404
    end

    test "401 on missing signature header", %{conn: conn, ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "no-sig")

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/hooks/" <> slug, ~s({}))

      assert conn.status == 401
      assert json_response(conn, 401)["code"] == "unauthenticated"
    end

    test "401 on signature mismatch", %{conn: conn, ctx: ctx} do
      %{slug: slug} = create_hook!(ctx, "mismatch")

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cyfr-signature", "sha256=0000")
        |> post("/hooks/" <> slug, ~s({"x":1}))

      assert conn.status == 401
    end

    test "401 on tampered body (signature was for different bytes)", %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} = create_hook!(ctx, "tamper")
      signed_body = ~s({"original":true})
      sig = "sha256=" <> hmac_hex(secret, signed_body)

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cyfr-signature", sig)
        |> post("/hooks/" <> slug, ~s({"tampered":true}))

      assert conn.status == 401
    end

    test "401 with default header when webhook configured to use custom header", %{
      conn: conn,
      ctx: ctx
    } do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "custom-header", %{signature_header: "X-Hub-Signature-256"})

      body = ~s({})
      sig = "sha256=" <> hmac_hex(secret, body)

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cyfr-signature", sig)
        |> post("/hooks/" <> slug, body)

      assert conn.status == 401
    end

    test "passes signature check with custom header configured", %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "github-style", %{signature_header: "X-Hub-Signature-256"})

      body = ~s({"github":"event"})

      conn = post_signed(conn, slug, secret, body, "x-hub-signature-256")

      # Signature OK → controller accepts and dispatches async → 200 accepted.
      # A missing artifact is the run's refusal, reported by telemetry.
      assert conn.status == 200
      response = json_response(conn, 200)
      assert response["status"] == "accepted"
      request_id = response["request_id"]

      # Sync on the spawned task so the test process doesn't exit while
      # `Opus.Dispatch.run/4` is still mid-query (would yank the Ecto sandbox
      # connection and produce noisy crash logs).
      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _measurements,
                      %{request_id: ^request_id}},
                     2_000
    end
  end

  describe "POST /hooks/:slug — async dispatch on valid signature" do
    test "returns 200 accepted with request_id immediately; a missing artifact surfaces via :invoke, :stop telemetry",
         %{
           conn: conn,
           ctx: ctx
         } do
      %{slug: slug, secret: secret} = create_hook!(ctx, "valid")
      body = ~s({"event":"x"})

      conn = post_signed(conn, slug, secret, body)

      # HTTP path: 200 accepted with correlation request_id.
      assert conn.status == 200
      response = json_response(conn, 200)
      assert response["status"] == "accepted"
      request_id = response["request_id"]
      assert is_binary(request_id)

      # The missing target produces an async execution error reported through
      # [:invoke, :stop] telemetry after the HTTP response has been sent.
      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _measurements,
                      %{request_id: ^request_id, status: :error}},
                     2_000
    end

    test "an unbound registration is unrepresentable", %{ctx: ctx} do
      # A webhook fires under its bound profile's consent or not at all.
      # `create/2` and `update/3` both refuse a nil profile_id, and the
      # column is NOT NULL — even a raw write cannot mint an unbound row.
      %{slug: slug} = create_hook!(ctx, "unbound")

      # Adapter-portable NOT NULL assertion: the storage layer owns which
      # driver's error a constraint violation arrives as.
      message =
        try do
          Arca.Repo.update_all(unbind_query(slug), set: [profile_id: nil])
          flunk("expected the unbind to violate the NOT NULL constraint")
        rescue
          e in Arca.Repo.Errors.db_errors() -> Exception.message(e)
        end

      assert message =~ ~r/not.?null/i
    end

    test "a valid signature with an args_template is accepted and its run reported", %{
      conn: conn,
      ctx: ctx
    } do
      %{slug: slug, secret: secret} =
        create_hook!(ctx, "with-template", %{
          args_template: %{"channel" => "alerts", "priority" => "high"}
        })

      body = ~s({"event":"deploy"})

      conn = post_signed(conn, slug, secret, body)

      # 200 accepted; the call is built by the spawned task and surfaces as
      # `[:invoke, :stop]` (status: :error because the target has no
      # artifact).
      assert conn.status == 200
      request_id = json_response(conn, 200)["request_id"]

      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _measurements,
                      %{request_id: ^request_id}},
                     2_000
    end
  end

  describe "POST /hooks/:slug — body integrity" do
    test "raw body preservation across Plug.Parsers (signature verifies because body_reader cached the bytes)",
         %{
           conn: conn,
           ctx: ctx
         } do
      %{slug: slug, secret: secret} = create_hook!(ctx, "raw-body")

      # Exact-byte-match scenario: parsers decode JSON and rebuild body_params,
      # but signature MUST verify against the raw bytes. If body_reader didn't
      # cache the raw body, signature would fail → 401. The 200 accepted
      # response (and the subsequent telemetry) proves body_reader cached
      # correctly.
      body = ~s({"a":1,"b":2})

      conn = post_signed(conn, slug, secret, body)

      assert conn.status == 200
      request_id = json_response(conn, 200)["request_id"]

      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _measurements,
                      %{request_id: ^request_id}},
                     2_000
    end
  end

  describe "POST /hooks/:slug — the delivery is one recorded decision" do
    defp decisions_for(request_id) do
      import Ecto.Query, only: [from: 2]

      Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))
    end

    defp log_rows_for(request_id) do
      import Ecto.Query, only: [from: 2]
      Arca.Repo.all(from(l in Arca.Schemas.McpLog, where: l.request_id == ^request_id))
    end

    defp executions_for(call_id) do
      import Ecto.Query, only: [from: 2]
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.call_id == ^call_id))
    end

    # A delivery refused before its task is spawned is closed in the
    # request: its stop telemetry, sent before the response, carries the
    # sentence of `:no_worker_for_target`.
    defp assert_refused_no_worker do
      sentence = Sanctum.Refusals.render(:no_worker_for_target)

      assert_received {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                       %{status: :error, error: ^sentence}}
    end

    # A hook whose target runs: the suite's guest published as a reagent,
    # its profile's head consent activating that release, and a scripted
    # worker service that answers the run. `:functions` replaces the
    # functions document registration derived: the scripted worker never
    # runs the guest, so the stored document alone decides the call.
    defp runnable_hook!(ctx, opts \\ %{}) do
      {limits, opts} = Map.pop(opts, :limits, %{})
      {functions, opts} = Map.pop(opts, :functions)

      name = "wh-run-#{System.unique_integer([:positive])}"
      reference = "r:local.#{name}"

      {:ok, entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      if functions, do: put_functions!(name, functions)

      profile_id = "prof_#{name}"

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{
            id: profile_id,
            kind: :owner,
            source_ref: reference,
            label: "default",
            status: :active
          },
          %{
            id: "consent-#{profile_id}",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: "sha256:shape-#{profile_id}",
            commit_digest: "sha256:commit-#{profile_id}",
            resolved_policy:
              Jason.encode!(%{
                "canonical" => "jcs-1",
                "nodes" => %{
                  reference => %{
                    "limits" => Prima.Test.AuthorityFixtures.limits_map(limits),
                    "edges" => %{"@ingress" => %{}}
                  }
                }
              }),
            activation: %{reference => entry.release_digest},
            # A delivery's run is a webhook run: the grant names it.
            vault_refs: []
          }
        )

      previous = Application.get_env(:cyfr, :locus_runtime_workers)
      on_exit(fn -> Application.put_env(:cyfr, :locus_runtime_workers, previous) end)

      Application.put_env(
        :cyfr,
        :locus_runtime_workers,
        Cyfr.Test.ScriptedWorker.workers(reference, previous)
      )

      start_supervised!({Cyfr.Test.ScriptedWorker, ref: reference, script: [%{"ran" => true}]})

      {:ok, hook} =
        Sanctum.TestContext.create_webhook(
          ctx,
          Map.merge(
            %{
              name: "audited",
              target_ref: "#{reference}:1.0.0",
              function: "api#run",
              profile_id: profile_id,
              replay_protection: "none"
            },
            opts
          )
        )

      hook
    end

    # Every loss of a decision or its completion; a second completion that
    # differed from the first would be one (a conflict).
    defp watch_losses do
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:cyfr, :sanctum, :decision, :lost],
        fn _event, _measurements, metadata, test -> send(test, {:decision_lost, metadata}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "a signed delivery is one admitted decision with its row, its run's execution and one completion",
         %{conn: conn, ctx: ctx} do
      watch_losses()
      %{slug: slug, secret: secret} = runnable_hook!(ctx)

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))
      request_id = json_response(conn, 200)["request_id"]

      # The completion is recorded before the task's stop telemetry.
      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                      %{request_id: ^request_id}},
                     5_000

      assert [decision] = decisions_for(request_id)
      assert "call_" <> _ = decision.call_id
      assert decision.tool == "webhook"
      assert decision.action == "invoke"
      assert decision.plane == "external"
      assert decision.admission == "admitted"
      # Attributed as the delivery was established: the webhook's athanor
      # and its own identity.
      assert decision.athanor_id == ctx.athanor_id
      assert decision.user_id == "webhook:" <> slug
      assert decision.completion == "succeeded"
      assert %DateTime{} = decision.completed_at

      assert [row] = log_rows_for(request_id)
      assert row.id == decision.call_id
      assert row.method == "POST /hooks/:slug"
      assert row.status == "success"

      # The run the delivery started names the decision it was admitted under.
      assert [execution] = executions_for(decision.call_id)
      assert execution.request_id == request_id
      assert execution.status == "completed"

      refute_received {:decision_lost, _}
    end

    test "a delivery whose runner stops uncertain keeps its key against another run", %{
      conn: conn,
      ctx: ctx
    } do
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{
          idempotency_key_header: "X-Cyfr-Delivery"
        })

      # End spawned work before the helper restores worker routing and the
      # sandbox owner releases its database connection, including on failure.
      Cyfr.Test.Sandbox.stop_work_on_exit()
      handler_id = {__MODULE__, :uncertain_delivery, make_ref()}
      test_pid = self()
      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok =
        :telemetry.attach(
          handler_id,
          [:cyfr, :emissary, :webhook, :invoke, :stop],
          fn _event, _measurements, metadata, _config ->
            send(test_pid, {:delivery_task, self(), metadata.request_id})
          end,
          nil
        )

      # Stop telemetry precedes claim settlement. Waiting for this task to
      # exit observes the finished settlement without mutating the claim or
      # prescribing which non-retryable status the implementation must use.
      await_delivery = fn request_id ->
        assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                        %{request_id: ^request_id}},
                       10_000

        assert_receive {:delivery_task, task, ^request_id}, 5_000
        monitor = Process.monitor(task)
        assert_receive {:DOWN, ^monitor, :process, ^task, _}, 5_000
        :ok = Cyfr.Test.ScriptedWorker.await_reports()
      end

      body = ~s({"event":"once-even-when-the-answer-is-unknown"})
      key = "evt-uncertain-#{System.unique_integer([:positive])}"
      # The scripted worker exposes duplicate admission of a run; this check
      # does not claim an actual upstream side effect occurred.
      :ok = Cyfr.Test.ScriptedWorker.script([{:probe, self()}, :hang])

      first =
        conn
        |> put_req_header("x-cyfr-delivery", key)
        |> post_signed(slug, secret, body)
        |> json_response(200)

      assert first["status"] == "accepted"
      assert_receive {:scripted_probe, first_runner, first_execution}, 10_000
      Process.exit(first_runner, :kill)
      await_delivery.(first["request_id"])

      assert [decision] = decisions_for(first["request_id"])
      assert decision.completion == "uncertain"
      actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
      assert %{outcome: "uncertain"} = Arca.ExecutionAttempts.current(actor, first_execution)
      {:ok, hook} = Arca.WebhookStorage.get_by_slug(Arca.Test.SuiteBoot.instance(), slug)

      settled_claim =
        Arca.Repo.get_by!(Arca.Schemas.WebhookDelivery,
          webhook_id: hook.id,
          idempotency_key: key
        )

      # Replacing the script also discards the old :hang item: the first
      # runner was killed while paused at its probe, before consuming it.
      :ok = Cyfr.Test.ScriptedWorker.script([{:probe, self()}, %{"ran" => true}])

      retry =
        build_conn()
        |> put_req_header("x-cyfr-delivery", key)
        |> post_signed(slug, secret, body)
        |> json_response(200)

      # Drain an incorrectly admitted second run before asserting the
      # contract, so the failing regression leaves no asynchronous work.
      second_execution =
        if retry["status"] == "accepted" do
          assert_receive {:scripted_probe, second_runner, execution}, 10_000
          send(second_runner, :continue)
          await_delivery.(retry["request_id"])
          execution
        end

      observed = %{
        first_execution: first_execution,
        first_outcome: decision.completion,
        settled_claim: settled_claim.status,
        second_execution: second_execution,
        retry_status: retry["status"]
      }

      assert retry["status"] == "duplicate",
             "uncertain delivery must not be readmitted: #{inspect(observed)}"

      assert Enum.map(Cyfr.Test.ScriptedWorker.calls(), & &1.execution_id) == [first_execution]
    end

    test "a delivery whose run is stopped at its time budget keeps its key against another run",
         %{conn: conn, ctx: ctx} do
      # Consented two seconds, the run never answers: the worker service
      # stops it at its budget, its native work possibly still running.
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{
          idempotency_key_header: "X-Cyfr-Delivery",
          limits: %{"timeout" => "2s"}
        })

      Cyfr.Test.Sandbox.stop_work_on_exit()

      on_exit(fn ->
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
        )
      end)

      :ok = Cyfr.Test.ScriptedWorker.script([:hang])
      body = ~s({"event":"once-even-when-it-timed-out"})
      key = "evt-timeout-#{System.unique_integer([:positive])}"

      first =
        conn
        |> put_req_header("x-cyfr-delivery", key)
        |> post_signed(slug, secret, body)
        |> json_response(200)

      assert first["status"] == "accepted"
      request_id = first["request_id"]

      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                      %{request_id: ^request_id}},
                     15_000

      assert [decision] = decisions_for(request_id)
      assert decision.completion == "uncertain"
      assert [first_execution] = Enum.map(Cyfr.Test.ScriptedWorker.calls(), & &1.execution_id)

      assert %{
               status: "failed",
               error_class: "uncertain",
               error_message: "Execution timeout" <> _
             } =
               Arca.Repo.get!(Arca.Schemas.Execution, first_execution)

      :ok = Cyfr.Test.ScriptedWorker.script([%{"ran" => true}])

      again =
        build_conn()
        |> put_req_header("x-cyfr-delivery", key)
        |> post_signed(slug, secret, body)
        |> json_response(200)

      assert again["status"] == "duplicate"
      assert Enum.map(Cyfr.Test.ScriptedWorker.calls(), & &1.execution_id) == [first_execution]
    end

    test "a delivery refused for want of an engine is closed once, failed", %{
      conn: conn,
      ctx: ctx
    } do
      watch_losses()
      %{slug: slug, secret: secret} = create_hook!(ctx, "no-engine")

      previous = Application.get_env(:cyfr, :locus_runtime_workers)
      on_exit(fn -> Application.put_env(:cyfr, :locus_runtime_workers, previous) end)
      Application.put_env(:cyfr, :locus_runtime_workers, [])

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))
      assert conn.status == 503
      Application.put_env(:cyfr, :locus_runtime_workers, previous)
      assert_refused_no_worker()

      assert [decision] = Arca.Repo.all(Arca.Schemas.DecisionLog)
      assert decision.tool == "webhook"
      assert decision.admission == "admitted"
      assert decision.completion == "failed"
      assert decision.completion_class == "unavailable"

      assert [row] = log_rows_for(decision.request_id)
      assert row.id == decision.call_id
      assert row.status == "error"
      assert executions_for(decision.call_id) == []

      refute_received {:decision_lost, _}
    end

    test "a delivery whose target no worker service runs is refused 503 while another reagent's answers",
         %{conn: conn, ctx: ctx} do
      watch_losses()
      %{slug: slug, secret: secret} = create_hook!(ctx, "no-worker-for-target")

      # The boot's healthy worker service, routed to another reagent alone:
      # an engine answers, and none runs this hook's target.
      previous = Application.get_env(:cyfr, :locus_runtime_workers)
      [endpoint | _] = previous
      on_exit(fn -> Application.put_env(:cyfr, :locus_runtime_workers, previous) end)

      Application.put_env(:cyfr, :locus_runtime_workers, [
        Map.put(endpoint, :reagents, ["r:local.another-reagent"])
      ])

      assert Opus.available?()

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))
      assert json_response(conn, 503)["code"] == "unavailable"
      Application.put_env(:cyfr, :locus_runtime_workers, previous)
      assert_refused_no_worker()

      assert [decision] = Arca.Repo.all(Arca.Schemas.DecisionLog)
      assert decision.tool == "webhook"
      assert decision.completion == "failed"
      assert decision.completion_class == "unavailable"
      assert [row] = log_rows_for(decision.request_id)
      assert row.status == "error"
      assert executions_for(decision.call_id) == []

      refute_received {:decision_lost, _}
    end

    # The CYFR turns closing while the delivery's request is in flight,
    # after the ingress admitted it and before its task is spawned: the
    # task is refused its ticket and runs nothing, and the delivery is
    # answered 503, which the sender retries.
    @tag capture_log: true
    test "a delivery whose CYFR turns closing before its task starts runs nothing and is refused 503",
         %{conn: conn, ctx: ctx} do
      watch_losses()
      %{slug: slug, secret: secret} = runnable_hook!(ctx)
      instance = ctx.instance
      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      handler = {__MODULE__, :closing, make_ref()}

      :telemetry.attach(
        handler,
        [:cyfr, :emissary, :webhook, :invoke, :start],
        fn _event, _measurements, _metadata, _config ->
          {:ok, _out} = Cyfr.Instances.Gate.begin_close(instance)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))
      assert json_response(conn, 503)["code"] == "unavailable"

      sentence = Sanctum.Refusals.render(:closing)

      assert_received {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                       %{status: :error, error: ^sentence}}

      assert [decision] = Arca.Repo.all(Arca.Schemas.DecisionLog)
      assert decision.completion == "failed"
      assert decision.completion_class == "unavailable"
      assert executions_for(decision.call_id) == []
      refute_received {:decision_lost, _}
    end

    @tag capture_log: true
    test "a run that raises is closed once, failed, by the task's rescue", %{
      conn: conn,
      ctx: ctx
    } do
      watch_losses()
      %{slug: slug, secret: secret} = create_hook!(ctx, "raises")

      # A worker roster whose one service answers the delivery's
      # availability check and then answers as another service, and whose
      # rest is not a list: the delivery is accepted, and the run's own
      # lookup of a worker reads past that service and raises inside the
      # task.
      start_supervised!(AnswersOnce)

      listener =
        start_supervised!({ScriptedWorkerListener, worker: AnswersOnce, service: "wrk_once"})

      previous = Application.get_env(:cyfr, :locus_runtime_workers)
      on_exit(fn -> Application.put_env(:cyfr, :locus_runtime_workers, previous) end)

      Application.put_env(:cyfr, :locus_runtime_workers, [
        ScriptedWorkerListener.endpoint(listener, "wrk_once") | :not_a_worker
      ])

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))
      request_id = json_response(conn, 200)["request_id"]

      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                      %{request_id: ^request_id, error: "execution_crashed"}},
                     5_000

      Application.put_env(:cyfr, :locus_runtime_workers, previous)

      assert [decision] = decisions_for(request_id)
      assert decision.completion == "failed"
      assert decision.completion_class == "internal"

      assert [row] = log_rows_for(request_id)
      assert row.status == "error"

      refute_received {:decision_lost, _}
    end
  end

  describe "POST /hooks/:slug — the call a delivery makes" do
    # `api#deliver(note: string, webhook: webhook-request)`, its record
    # written as registration writes `cyfr:host/types.webhook-request`.
    @delivering [
      %{
        "name" => "api#deliver",
        "docs" => "",
        "params" => [
          %{"name" => "note", "type" => "string"},
          %{
            "name" => "webhook",
            "type" => %{
              "record" => %{
                "name" => "webhook-request",
                "docs" => "",
                "fields" =>
                  for(
                    {name, type} <- [
                      {"headers", %{"list" => %{"tuple" => ["string", "string"]}}},
                      {"body", "string"},
                      {"body-json", %{"option" => "string"}},
                      {"webhook-slug", "string"},
                      {"webhook-name", "string"},
                      {"received-at", "string"},
                      {"request-id", "string"}
                    ],
                    do: %{"name" => name, "type" => type, "docs" => ""}
                  )
              }
            }
          }
        ],
        "result" => nil,
        "json" => true
      }
    ]

    defp delivered!(request_id) do
      assert_receive {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _,
                      %{request_id: ^request_id, status: :ok}},
                     5_000

      assert [%{input: input}] = Cyfr.Test.ScriptedWorker.calls()
      input
    end

    test "a function that declares webhook receives the delivery beside the template's arguments, no signature or credential header among its headers",
         %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{
          functions: @delivering,
          function: "api#deliver",
          args_template: %{"note" => "from the template"}
        })

      body = ~s({"action":"opened"})

      # The request's headers in the order sent, one name twice; the
      # signature this webhook verifies with is appended by `post_signed`.
      conn = %{
        conn
        | req_headers: [
            {"content-type", "application/json"},
            {"user-agent", "GitHub-Hookshot/1"},
            {"x-github-event", "pull_request"},
            {"authorization", "Bearer not-for-the-reagent"},
            {"x-github-event", "ping"},
            {"x-hub-signature-256", "sha256=another-scheme"},
            {"stripe-signature", "t=1,v1=another-scheme"},
            {"x-github-delivery", "d-1"},
            {"x-request-id", "rq-1"}
          ]
      }

      request_id = json_response(post_signed(conn, slug, secret, body), 200)["request_id"]

      assert %{"function" => "api#deliver", "args" => args} = delivered!(request_id)
      assert Map.keys(args) |> Enum.sort() == ["note", "webhook"]
      assert args["note"] == "from the template"

      delivery = args["webhook"]

      assert delivery["headers"] == [
               ["content-type", "application/json"],
               ["user-agent", "GitHub-Hookshot/1"],
               ["x-github-event", "pull_request"],
               ["x-github-event", "ping"],
               ["x-github-delivery", "d-1"],
               ["x-request-id", "rq-1"]
             ]

      assert delivery["body"] == body
      assert delivery["body-json"] == body
      assert delivery["webhook-slug"] == slug
      assert delivery["webhook-name"] == "audited"
      assert delivery["request-id"] == request_id
      assert {:ok, _at, 0} = DateTime.from_iso8601(delivery["received-at"])

      assert Map.keys(delivery) |> Enum.sort() ==
               ~w(body body-json headers received-at request-id webhook-name webhook-slug)
    end

    test "a body that is not JSON arrives as text, its body-json none",
         %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{functions: @delivering, function: "api#deliver"})

      body = "event=push&ref=main"
      sig = "sha256=" <> hmac_hex(secret, body)

      response =
        conn
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> put_req_header("x-cyfr-signature", sig)
        |> post("/hooks/" <> slug, body)
        |> json_response(200)

      assert %{"args" => %{"webhook" => delivery}} = delivered!(response["request_id"])
      assert delivery["body"] == body
      assert delivery["body-json"] == nil
    end

    test "a function that does not declare webhook is an ordinary call with the template's arguments",
         %{conn: conn, ctx: ctx} do
      # The guest's own `api#run(trap: option<bool>)`, as registration
      # derived it.
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{args_template: %{"trap" => false}})

      request_id =
        json_response(post_signed(conn, slug, secret, ~s({"event":"x"})), 200)["request_id"]

      assert delivered!(request_id) == %{"function" => "api#run", "args" => %{"trap" => false}}
    end

    test "a stored template that names webhook is refused at dispatch and nothing runs",
         %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{functions: @delivering, function: "api#deliver"})

      # Creation refuses such a template; a row written past it is refused
      # here too, so no template field stands in for the delivery.
      forged = Jason.encode!(%{"note" => "n", "webhook" => %{"body" => "forged"}})
      {1, _} = Arca.Repo.update_all(unbind_query(slug), set: [args_template: forged])

      conn = post_signed(conn, slug, secret, ~s({"event":"x"}))

      assert json_response(conn, 500)["code"] == "internal"
      assert Cyfr.Test.ScriptedWorker.calls() == []
      refute_received {:telemetry, [:cyfr, :emissary, :webhook, :invoke, :stop], _, _}
    end

    test "a body that is not UTF-8 is refused 400 before any reagent runs",
         %{conn: conn, ctx: ctx} do
      %{slug: slug, secret: secret} =
        runnable_hook!(ctx, %{functions: @delivering, function: "api#deliver"})

      for {type, body} <- [
            {"application/json", <<"{\"event\":\"", 0xFF, "\"}">>},
            {"application/x-www-form-urlencoded", "event=%FF"}
          ] do
        sig = "sha256=" <> hmac_hex(secret, body)

        assert_error_sent 400, fn ->
          conn
          |> put_req_header("content-type", type)
          |> put_req_header("x-cyfr-signature", sig)
          |> post("/hooks/" <> slug, body)
        end
      end

      assert Cyfr.Test.ScriptedWorker.calls() == []
    end
  end
end
