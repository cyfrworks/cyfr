# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.CallLogTest.Patterned do
  @moduledoc false
  # A tool whose argument declares a format: its runs tell the process
  # registered as `:call_log_patterned_observer`.
  @behaviour Prima.Provider

  def tool, do: "patterned_probe"

  @impl true
  def service, do: "probe"

  @impl true
  def tools do
    [
      Prima.Operation.tool([
        Prima.Operation.new(
          "patterned_probe",
          "look",
          "Look a reference up",
          [
            Prima.Arg.new("reference", :string, required: true, pattern: "^ref-[0-9]{1,8}$"),
            Prima.Arg.new("count", :integer),
            Prima.Arg.new("label", :string)
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            Prima.Arg.new("found", {:record, [Prima.Arg.new("found", :boolean, required: true)]})
          ]
        )
      ])
    ]
  end

  @impl true
  def handle(_tool, _ctx, %{"action" => "look"}) do
    send(:call_log_patterned_observer, :ran)
    {:ok, %{"found" => true}}
  end
end

defmodule Sanctum.Gate.CallLogTest do
  @moduledoc """
  The call log's rows as projections of admission decisions: a
  decision opened with its row in one write, the row closed with the
  decision's completion, no row for a decision without a tenant, an
  append that cannot land answered `:ok` with the loss event, and the
  rows read back by the caller's athanor alone.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest, only: [live: 2, render_hook: 3]

  alias Sanctum.{Decisions, CallLog}

  @endpoint CyfrWeb.Endpoint
  alias Prima.{Decision, UUID7}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    ctx = %{Sanctum.TestContext.local() | request_id: UUID7.request_id()}
    %{ctx: ctx}
  end

  defp decision(ctx, extra \\ []) do
    Decision.new(
      Keyword.merge(
        [
          call_id: UUID7.generate_id("call"),
          request_id: ctx.request_id,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "storage",
          action: "get",
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        ],
        extra
      )
    )
  end

  # Every field called `state` in an answer's declaration.
  defp states(%Prima.Arg{name: "state"} = field), do: [field]
  defp states(%Prima.Arg{type: {:record, fields}}), do: Enum.flat_map(fields, &states/1)
  defp states(%Prima.Arg{type: {_list_or_map, item}}), do: states(item)
  defp states(%Prima.Arg{}), do: []

  defp row(call_id), do: Arca.Repo.get(Arca.Schemas.CallLog, call_id)

  defp stored(call_id),
    do: Arca.Repo.get(Arca.Schemas.DecisionLog, call_id)

  defp decode_json(nil), do: nil
  defp decode_json(str) when is_binary(str), do: Jason.decode!(str)

  defp attach(event) do
    ref = make_ref()
    test = self()

    :telemetry.attach(
      {__MODULE__, ref},
      event,
      fn name, measurements, metadata, _ -> send(test, {ref, name, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
    ref
  end

  describe "open/3" do
    test "an admitted decision leaves a pending row and the decision, one write", %{ctx: ctx} do
      decision = decision(ctx)

      assert :ok =
               Decisions.open(ctx, decision, %{
                 input: %{"action" => "get", "path" => "/some/file"}
               })

      log = row(decision.call_id)
      assert log.id == decision.call_id
      assert log.request_id == ctx.request_id
      assert log.user_id == ctx.user_id
      assert log.athanor_id == ctx.athanor_id
      assert log.tool == "storage"
      assert log.action == "get"
      assert log.via == "screen"
      assert log.status == "pending"
      assert log.refusal_class == nil
      assert decode_json(log.input)["path"] == "/some/file"
      assert DateTime.compare(log.timestamp, decision.inserted_at) == :eq
      assert is_nil(log.output)
      assert is_nil(log.duration_ms)

      assert %{admission: "admitted", athanor_id: athanor, completion: nil} =
               stored(decision.call_id)

      assert athanor == ctx.athanor_id
    end

    test "a row names its context's door, whatever the projection says", %{ctx: ctx} do
      for door <- Prima.Via.doors() do
        ctx = %{ctx | via: door}
        decision = decision(ctx)
        assert :ok = Decisions.open(ctx, decision, %{method: "tools/call", via: "system"})
        assert row(decision.call_id).via == Prima.Via.to_wire(door)
      end
    end

    test "a tenant's context with no door, or marked system, raises at its caller and " <>
           "writes neither row",
         %{ctx: ctx} do
      ref = attach([:cyfr, :sanctum, :decision, :lost])

      for via <- [nil, :system] do
        ctx = %{ctx | via: via}
        decision = decision(ctx)

        assert_raise ArgumentError, ~r/comes in by one of/, fn ->
          Decisions.open(ctx, decision, %{input: %{}})
        end

        assert row(decision.call_id) == nil
        assert stored(decision.call_id) == nil
      end

      refute_received {^ref, _, _, _}
    end

    test "a refused decision is a closed error row with its class and sentence", %{ctx: ctx} do
      decision =
        decision(ctx, admission: :refused, refusal_class: :forbidden, reason: "Not allowed.")

      assert :ok = Decisions.open(ctx, decision, %{input: %{"action" => "get"}})

      log = row(decision.call_id)
      assert log.status == "error"
      assert log.refusal_class == "forbidden"
      assert log.error == "Not allowed."

      assert %{admission: "refused", refusal_class: "forbidden", reason: "Not allowed."} =
               stored(decision.call_id)
    end

    test "input is sanitized before it is stored", %{ctx: ctx} do
      decision = decision(ctx)

      assert :ok =
               Decisions.open(ctx, decision, %{
                 input: %{
                   "name" => "my_secret",
                   "secret" => "super_secret_value_123",
                   "password" => "hunter2",
                   "metadata" => %{"token" => "bearer_token_xyz", "safe" => "visible"}
                 }
               })

      input = decode_json(row(decision.call_id).input)
      assert input["secret"] == "[REDACTED]"
      assert input["password"] == "[REDACTED]"
      assert input["metadata"]["token"] == "[REDACTED]"
      assert input["name"] == "my_secret"
      assert input["metadata"]["safe"] == "visible"
    end

    test "a decision without a tenant has no row: the decision alone", %{ctx: ctx} do
      platform = Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(), via: :system)
      decision = decision(platform, request_id: ctx.request_id)

      assert :ok = Decisions.open(platform, decision, %{input: %{}})
      assert row(decision.call_id) == nil
      assert %{athanor_id: nil, user_id: "system"} = stored(decision.call_id)

      refused =
        decision(%{platform | user_id: nil},
          admission: :refused,
          refusal_class: :unauthenticated,
          reason: "Sign in."
        )

      assert :ok = Decisions.open(Arca.Test.SuiteBoot.instance(), refused)
      assert row(refused.call_id) == nil
      assert %{athanor_id: nil, user_id: nil, admission: "refused"} = stored(refused.call_id)
    end

    test "the decision's event is emitted, admitted or refused", %{ctx: ctx} do
      admitted = attach([:cyfr, :sanctum, :decision, :admitted])
      refused = attach([:cyfr, :sanctum, :decision, :refused])

      assert :ok = Decisions.open(ctx, decision(ctx))
      assert_receive {^admitted, _, %{count: 1}, %{plane: :external, tool: "storage"}}

      assert :ok =
               Decisions.open(
                 ctx,
                 decision(ctx, admission: :refused, refusal_class: :not_found, reason: "Gone.")
               )

      assert_receive {^refused, _, %{count: 1}, %{refusal_class: :not_found}}
    end

    test "an append that cannot land answers :ok, emits the decision and the loss", %{ctx: ctx} do
      admitted = attach([:cyfr, :sanctum, :decision, :admitted])
      lost = attach([:cyfr, :sanctum, :decision, :lost])

      # The call id already holds another decision: this one cannot land.
      held = decision(ctx)
      assert :ok = Decisions.open(ctx, held, %{input: %{}})
      assert_receive {^admitted, _, _, _}

      assert :ok = Decisions.open(ctx, %{held | action: "list"}, %{input: %{}})
      assert_receive {^admitted, _, _, %{action: "list"}}
      assert_receive {^lost, _, %{count: 1}, %{stage: :append, kind: :conflict}}

      # Nothing of the second was written, row or decision.
      assert row(held.call_id).action == "get"
      assert stored(held.call_id).action == "get"
    end
  end

  describe "close/3" do
    test "a success completes the decision and the row", %{ctx: ctx} do
      decision = decision(ctx)
      :ok = Decisions.open(ctx, decision, %{input: %{}})

      assert :ok =
               Decisions.close(ctx, decision.call_id, %{
                 result: {:ok, %{status: "ok", data: "file content"}},
                 duration_ms: 150,
                 routed_to: "arca"
               })

      log = row(decision.call_id)
      assert log.status == "success"
      assert decode_json(log.output)["status"] == "ok"
      assert log.duration_ms == 150
      assert log.routed_to == "arca"

      assert %{completion: "succeeded", completion_class: nil, duration_ms: 150} =
               stored(decision.call_id)
    end

    test "a failure is failed with its class, and the row carries the sentence, no code",
         %{ctx: ctx} do
      decision = decision(ctx)
      :ok = Decisions.open(ctx, decision, %{input: %{}})

      assert :ok =
               Decisions.close(ctx, decision.call_id, %{
                 result: {:error, {:not_found, "entry", "c1"}},
                 duration_ms: 10
               })

      log = row(decision.call_id)
      assert log.status == "error"
      assert log.error == Sanctum.Refusals.render({:not_found, "entry", "c1"})
      assert log.duration_ms == 10

      assert %{completion: "failed", completion_class: "not_found"} = stored(decision.call_id)
    end

    test "cancelled and uncertain ends keep their own outcomes", %{ctx: ctx} do
      for {reason, outcome} <- [
            {{:cancelled, "Tool t was cancelled"}, "cancelled"},
            {{:uncertain, "Tool t crashed; its outcome is unknown"}, "uncertain"}
          ] do
        decision = decision(ctx)
        :ok = Decisions.open(ctx, decision, %{input: %{}})
        :ok = Decisions.close(ctx, decision.call_id, %{result: {:error, reason}, duration_ms: 1})

        assert %{completion: ^outcome, completion_class: ^outcome} = stored(decision.call_id)
        assert row(decision.call_id).status == "error"
      end
    end

    test "a completion that cannot land answers :ok with the loss", %{ctx: ctx} do
      lost = attach([:cyfr, :sanctum, :decision, :lost])

      assert :ok =
               Decisions.close(ctx, UUID7.generate_id("call"), %{
                 result: {:ok, %{}},
                 duration_ms: 1
               })

      assert_receive {^lost, _, %{count: 1}, %{stage: :finish, kind: :not_found}}
    end
  end

  describe "the stored output" do
    # The router re-encodes the tool's structured result as a JSON string
    # under "content"[]."text". A credential a tool legitimately returns to
    # its caller (created API key, webhook secret, session token) must not
    # be persisted verbatim.
    defp closed_output(ctx, output) do
      decision = decision(ctx)
      :ok = Decisions.open(ctx, decision, %{input: %{}})
      :ok = Decisions.close(ctx, decision.call_id, %{result: {:ok, output}, duration_ms: 5})
      row(decision.call_id).output
    end

    test "redacts credentials inside the content text JSON", %{ctx: ctx} do
      output =
        closed_output(ctx, %{
          "content" => [
            %{
              "type" => "text",
              "text" =>
                Jason.encode!(%{
                  "api_key" => "cyfr_sk_super_secret_value",
                  "session_token" => "raw-session-token",
                  "secret" => "whsec_value",
                  "name" => "my-key"
                })
            }
          ],
          "isError" => false
        })

      refute output =~ "cyfr_sk_super_secret_value"
      refute output =~ "raw-session-token"
      refute output =~ "whsec_value"

      [%{"text" => text}] = decode_json(output)["content"]
      inner = Jason.decode!(text)
      assert inner["api_key"] == "[REDACTED]"
      assert inner["session_token"] == "[REDACTED]"
      assert inner["secret"] == "[REDACTED]"
      assert inner["name"] == "my-key"
    end

    # How a thing stands is the person's own record; a sign-in's `state`,
    # under the same name, is a secret.
    test "keeps how a thing stands, and redacts any other state", %{ctx: ctx} do
      stored = fn output -> ctx |> closed_output(output) |> decode_json() end

      assert %{"workspace" => "thr_1", "state" => "open"} =
               stored.(%{workspace: "thr_1", title: "Moon report", state: "open"})

      assert %{"state" => "[REDACTED]"} =
               stored.(%{url: "https://accounts.example.com/auth", state: "kT3xqO-0penYs"})

      # A thread's own state, whatever its keys hold, stays out of the log.
      assert %{"state" => "[REDACTED]"} = stored.(%{state: %{"draft" => "open"}})
    end

    # The sanitizer's words are the ones the answers give: each a `state`
    # declares, and for a `state` declared as free text, its owner's. A new
    # free-text one is decided here, the grant's being the secret.
    test "every state an answer says a thing stands in is one the log keeps" do
      declared =
        for %{name: tool, operations: operations} <- Sanctum.Catalog.list_tools(),
            operation <- operations,
            %{type: :string} = state <-
              Enum.flat_map(Prima.Operation.entries(operation), &states/1),
            do: {tool <> "." <> operation.action, state.enum}

      assert for({name, nil} <- declared, uniq: true, do: name) |> Enum.sort() ==
               ~w(aqua.status card.read confirmation.confirm confirmation.pending
                  vault.authorize workspace.list workspace.open workspace.report)

      words =
        Enum.flat_map(declared, fn {_name, enum} -> enum || [] end) ++
          ~w(bundled bundled_modified user) ++
          ["asked", "at work", "stopped", "done" | Arca.Schemas.Message.outcomes()] ++
          Arca.Schemas.PendingConfirmation.states() ++ Arca.Schemas.Thread.workspace_states()

      for word <- Enum.uniq(words),
          do: assert(Prima.Sanitizer.sanitize(%{state: word}) == %{state: word})
    end

    test "redacts credentials in structuredContent", %{ctx: ctx} do
      output =
        closed_output(ctx, %{
          "content" => [%{"type" => "text", "text" => "created"}],
          "structuredContent" => %{"secret" => "whsec_value", "slug" => "hook-1"},
          "isError" => false
        })

      refute output =~ "whsec_value"
      assert decode_json(output)["structuredContent"]["secret"] == "[REDACTED]"
      assert decode_json(output)["structuredContent"]["slug"] == "hook-1"
    end

    test "leaves prose text blocks untouched", %{ctx: ctx} do
      output =
        closed_output(ctx, %{
          "content" => [%{"type" => "text", "text" => "all services healthy"}],
          "isError" => false
        })

      [%{"text" => text}] = decode_json(output)["content"]
      assert text == "all services healthy"
    end

    # The gate closes a call with its owner's native answer: webhook.rotate's
    # whole declared answer is stored, its secret redacted.
    test "stores webhook.rotate's full answer with its secret redacted", %{ctx: ctx} do
      {:ok, {_module, tool}} = Sanctum.Catalog.lookup("webhook")
      rotate = Enum.find(tool.operations, &(&1.action == "rotate"))
      [entry] = Prima.Operation.entries(rotate)
      answer = Prima.Operation.example_answer(rotate, entry.name, :full)
      secret = "whsec_" <> String.duplicate("q", 32)

      stored = decode_json(closed_output(ctx, %{answer | secret: secret}))

      refute inspect(stored) =~ secret

      assert Map.delete(stored, "secret") ==
               answer |> Map.delete(:secret) |> Jason.encode!() |> Jason.decode!()

      assert Map.has_key?(stored, "secret")
    end
  end

  describe "an identity's recovery material" do
    # A recovery secret, as the trusted form draws it: the field is
    # `recovery_secret` wherever it appears.
    defp seed, do: Prima.Identity.Encoding.b64(:crypto.strong_rand_bytes(32))

    # A recovery code (`Prima.RecoveryCode`) over a fresh secret.
    defp recovery_code(identifier),
      do: Prima.RecoveryCode.encode(identifier, :crypto.strong_rand_bytes(32))

    test "an added code's input is stored with the signing code and the new secret redacted",
         %{ctx: ctx} do
      decision = decision(ctx, tool: "person", action: "recovery_code_add")
      signing = recovery_code("per_" <> String.duplicate("4", 64))
      added = seed()

      :ok =
        Decisions.open(ctx, decision, %{
          input: %{
            "action" => "recovery_code_add",
            "recovery_code" => signing,
            "holder" => %{"recovery_secret" => added},
            "request_id" => "req_code"
          }
        })

      stored = row(decision.call_id).input
      refute stored =~ signing
      refute stored =~ added

      input = decode_json(stored)
      assert input["recovery_code"] == "[REDACTED]"
      assert input["holder"] == %{"recovery_secret" => "[REDACTED]"}
      assert input["request_id"] == "req_code"
    end

    # A person's recovery code (`Prima.RecoveryCode`), the one line that
    # restores them, as the operations that take one will carry it.
    test "a call whose arguments carry a recovery code is stored with it redacted", %{ctx: ctx} do
      decision = decision(ctx, tool: "person", action: "recovery_code_add")

      code =
        Prima.RecoveryCode.encode(
          "per_" <> String.duplicate("5", 64),
          :crypto.strong_rand_bytes(32)
        )

      :ok =
        Decisions.open(ctx, decision, %{
          input: %{
            "action" => "recovery_code_add",
            "recovery_code" => code,
            "holder" => %{"recoveryCode" => code},
            "recovery_phase" => "add"
          }
        })

      stored = row(decision.call_id).input
      refute stored =~ code

      input = decode_json(stored)
      assert input["recovery_code"] == "[REDACTED]"
      assert input["holder"] == %{"recoveryCode" => "[REDACTED]"}
      assert input["recovery_phase"] == "add"
    end

    test "a recovery secret a call's input carries is stored redacted", %{ctx: ctx} do
      decision = decision(ctx, tool: "person", action: "recovery_code_add")
      secret = seed()

      :ok =
        Decisions.open(ctx, decision, %{
          input: %{
            "action" => "recovery_code_add",
            "name" => "mira",
            "recovery_secret" => secret,
            "request_id" => "req_setup"
          }
        })

      stored = row(decision.call_id).input
      refute stored =~ secret

      input = decode_json(stored)
      assert input["recovery_secret"] == "[REDACTED]"
      assert input["name"] == "mira"
      assert input["request_id"] == "req_setup"
    end

    test "a recovery code an answer carries is stored redacted, in the MCP text block and the structured content",
         %{ctx: ctx} do
      identifier = "per_" <> String.duplicate("d", 64)
      code = recovery_code(identifier)

      # An answer naming a person's enrollment, as the MCP router encodes a
      # result: the JSON text of the structured value, and the value itself.
      answer = %{
        user_id: "per_x",
        readmitted: false,
        recovery: %{attempt_id: "iat_x", identifier: identifier, name: "mira", code: code}
      }

      output =
        closed_output(ctx, %{
          "content" => [%{"type" => "text", "text" => Jason.encode!(answer)}],
          "structuredContent" => Jason.decode!(Jason.encode!(answer)),
          "isError" => false
        })

      refute output =~ code
      [%{"text" => text}] = decode_json(output)["content"]
      inner = Jason.decode!(text)["recovery"]
      assert inner["code"] == "[REDACTED]"
      assert inner["identifier"] == identifier
      assert inner["name"] == "mira"

      structured = decode_json(output)["structuredContent"]["recovery"]
      assert structured["code"] == "[REDACTED]"
      assert structured["identifier"] == identifier
    end

    test "the console logs neither a recovery code nor a recovery secret" do
      Prima.Test.Env.configure_logger(level: :debug)

      secret = seed()
      code = recovery_code("per_" <> String.duplicate("e", 64))

      # A console event carrying the fields is logged filtered.
      console =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          {:ok, view, _html} = live(Phoenix.ConnTest.build_conn(), "/login")
          render_hook(view, "cancel", %{"recovery_secret" => secret, "recovery_code" => code})
        end)

      refute console =~ secret
      refute console =~ code
    end
  end

  describe "the projections" do
    test "a decision without a tenant projects no row", %{ctx: ctx} do
      assert CallLog.opened(nil, decision(ctx), %{}) == nil

      assert CallLog.opened(
               Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(), via: :system),
               decision(ctx),
               %{}
             ) == nil
    end

    test "a completion's columns leave out what it does not name, and never a code",
         %{ctx: ctx} do
      assert CallLog.closed(ctx, {:error, "No."}, %{duration_ms: 3}) ==
               %{status: "error", error: "No.", duration_ms: 3}

      assert %{status: "success", routed_to: "arca"} =
               CallLog.closed(ctx, {:ok, %{}}, %{routed_to: "arca"})

      # A JSON-RPC code is a transport's rendering of a class: a caller's
      # code is not a column the gate's rows write.
      refute Map.has_key?(CallLog.closed(ctx, {:error, "No."}, %{error_code: -1}), :error_code)
      refute Map.has_key?(CallLog.closed(ctx, {:ok, %{}}, %{error_code: -1}), :error_code)
    end
  end

  describe "list/2" do
    test "answers the caller's athanor's rows alone, whatever athanor the options name",
         %{ctx: ctx} do
      {_ath_a, other} = Sanctum.TestContext.two_contexts()
      other = %{other | request_id: ctx.request_id}
      own = decision(ctx)
      foreign = decision(other)

      assert :ok = Decisions.open(ctx, own, %{input: %{}})
      assert :ok = Decisions.open(other, foreign, %{input: %{}})

      for opts <- [
            [request_id: ctx.request_id],
            [request_id: ctx.request_id, athanor_id: other.athanor_id]
          ] do
        assert {:ok, [log]} = CallLog.list(ctx, opts)
        assert log.id == own.call_id
        assert log.athanor_id == ctx.athanor_id
      end

      # The two athanors share the request id, and each reads its own row.
      assert {:ok, [log]} =
               CallLog.list(other, request_id: ctx.request_id, athanor_id: ctx.athanor_id)

      assert log.id == foreign.call_id
    end

    test "a context with no athanor is refused before any row is read, whatever its scope",
         %{ctx: ctx} do
      assert :ok = Decisions.open(ctx, decision(ctx), %{input: %{}})

      for reader <- [
            %{ctx | athanor_id: nil},
            Sanctum.TestContext.platform(platform_admin: true),
            Sanctum.system_context(Arca.Test.SuiteBoot.instance())
          ] do
        assert {:error, :no_athanor} = CallLog.list(reader, request_id: ctx.request_id)
      end
    end
  end

  # No shipped operation declares a `pattern:`; the probe does.
  describe "a refused call's arguments" do
    setup do
      Process.register(self(), :call_log_patterned_observer)
      :ok
    end

    defp patterned(ctx, args) do
      Sanctum.Catalog.with_providers([__MODULE__.Patterned], fn ->
        Sanctum.Gate.call_external(
          __MODULE__.Patterned.tool(),
          ctx,
          Map.put(args, "action", "look")
        )
      end)
    end

    defp granting(tool_action) do
      node = "r:local.call-log-probe"

      graph = %{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
              "max_concurrent_tasks" => 10
            },
            "edges" => %{"@ingress" => %{"tools" => [tool_action]}}
          }
        }
      }

      {:ok, blob} = Prima.Authority.Blob.parse(graph)

      {:ok, authority} =
        Prima.Authority.root(
          %{source_ref: node, activation: %{node => "sha256:call-log"}},
          blob,
          ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
        )

      authority
    end

    defp patterned_rows(ctx) do
      import Ecto.Query, only: [from: 2]

      Arca.Repo.all(
        from(l in Arca.Schemas.CallLog,
          where: l.athanor_id == ^ctx.athanor_id and l.tool == "patterned_probe"
        )
      )
    end

    defp patterned_decisions(ctx) do
      import Ecto.Query, only: [from: 2]

      Arca.Repo.all(
        from(d in Arca.Schemas.DecisionLog,
          where: d.athanor_id == ^ctx.athanor_id and d.tool == "patterned_probe"
        )
      )
    end

    test "a value failing its declared pattern is refused before the handler, and its row " <>
           "holds the placeholder and no fragment of it",
         %{ctx: ctx} do
      canary = "canary" <> Integer.to_string(System.unique_integer([:positive]))
      value = "ref-" <> canary <> " and more"

      assert {:error, %Prima.Refusal{class: :invalid_argument, stage: :admission} = refusal} =
               patterned(ctx, %{"reference" => value, "label" => "kept"})

      assert refusal.message =~ "Field 'reference' does not match the required pattern"
      refute inspect(refusal) =~ canary
      refute_received :ran

      assert [row] = patterned_rows(ctx)
      assert row.status == "error"
      assert row.refusal_class == "invalid_argument"

      assert decode_json(row.input) == %{
               "action" => "look",
               "reference" => "[REDACTED]",
               "label" => "kept"
             }

      assert [decision] = patterned_decisions(ctx)
      assert decision.admission == "refused"
      assert decision.refusal_class == "invalid_argument"

      for stored <- [row, decision],
          column <- Map.values(Map.from_struct(stored)),
          is_binary(column),
          do: refute(column =~ canary)
    end

    test "each argument is judged by its own declaration", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{class: :invalid_argument}} =
               patterned(ctx, %{"reference" => "ref-42", "count" => "many", "label" => "kept"})

      refute_received :ran
      assert [row] = patterned_rows(ctx)

      assert decode_json(row.input) == %{
               "action" => "look",
               "reference" => "ref-42",
               "count" => "[REDACTED]",
               "label" => "kept"
             }
    end

    test "in a chain, a value failing its declared pattern is withheld from the refused row",
         %{ctx: ctx} do
      canary = "canary" <> Integer.to_string(System.unique_integer([:positive]))
      guest = Sanctum.Context.enter_guest(%{ctx | origin: :programmatic})

      assert {:error, %Prima.Refusal{class: :invalid_argument} = refusal} =
               Sanctum.Catalog.with_providers([__MODULE__.Patterned], fn ->
                 Sanctum.Gate.call_in_chain(
                   __MODULE__.Patterned.tool(),
                   guest,
                   %{"action" => "look", "reference" => canary, "label" => "kept"},
                   granting("patterned_probe.look"),
                   lineage: Cyfr.Test.AttemptFixtures.lineage!(guest)
                 )
               end)

      refute inspect(refusal) =~ canary
      refute_received :ran

      assert [row] = patterned_rows(ctx)
      assert row.status == "error"
      assert %{"reference" => "[REDACTED]", "label" => "kept"} = decode_json(row.input)
      assert [%{admission: "refused", plane: "in_chain"}] = patterned_decisions(ctx)
      refute row.input =~ canary
    end

    test "an admitted call's row holds the values its declarations admitted", %{ctx: ctx} do
      assert {:ok, %{"found" => true}} = patterned(ctx, %{"reference" => "ref-7", "count" => 2})
      assert_received :ran

      assert [row] = patterned_rows(ctx)
      assert decode_json(row.input) == %{"action" => "look", "reference" => "ref-7", "count" => 2}
    end
  end

  # The recording point sanitizes every text both rows store: a caller's
  # action name, a refusal's sentence quoting it, a failure's text.
  describe "the texts a decision and its row store" do
    setup do
      Process.register(self(), :call_log_patterned_observer)
      {:ok, key: Prima.CredentialShape.mint(:api_key)}
    end

    test "an unknown action named with a credential leaves it in neither row, and the " <>
           "caller's refusal is its own",
         %{ctx: ctx, key: key} do
      assert {:error, %Prima.Refusal{} = refusal} =
               Sanctum.Catalog.with_providers([__MODULE__.Patterned], fn ->
                 Sanctum.Gate.call_external(__MODULE__.Patterned.tool(), ctx, %{
                   "action" => key
                 })
               end)

      assert refusal.message =~ key

      assert [row] = patterned_rows(ctx)
      assert row.action == "[REDACTED]"
      assert row.error =~ "[REDACTED]"
      assert [decision] = patterned_decisions(ctx)
      assert decision.action == row.action
      assert decision.reason == row.error

      for stored <- [row, decision],
          column <- Map.values(Map.from_struct(stored)),
          is_binary(column),
          do: refute(column =~ key)
    end

    test "a decision opened and closed with a credential in its texts stores none", %{
      ctx: ctx,
      key: key
    } do
      refused =
        decision(ctx,
          action: key,
          admission: :refused,
          refusal_class: :not_found,
          reason: "Unknown action: storage.#{key}"
        )

      :ok = Decisions.open(ctx, refused, %{input: %{"action" => key}})

      admitted = decision(ctx)
      :ok = Decisions.open(ctx, admitted, %{input: %{}})

      :ok =
        Decisions.close(ctx, admitted.call_id, %{
          result: {:error, {:invalid_argument, "upstream said #{key}"}}
        })

      for call_id <- [refused.call_id, admitted.call_id],
          stored <- [row(call_id), stored(call_id)],
          column <- Map.values(Map.from_struct(stored)),
          is_binary(column),
          do: refute(column =~ key)

      assert row(refused.call_id).action == "[REDACTED]"
      assert row(refused.call_id).error == "Unknown action: storage.[REDACTED]"
      assert stored(refused.call_id).reason == row(refused.call_id).error
      assert row(admitted.call_id).error == "upstream said [REDACTED]"
    end

    test "a method a caller named with a credential is stored nowhere: the row names its door",
         %{ctx: ctx, key: key} do
      ctx = %{ctx | call_id: Decisions.call_id!(nil), via: :mcp}
      message = %Prima.MCP.Message{type: :request, id: 1, method: key, params: %{}}

      assert {:error, :method_not_found, _message, _class} =
               Emissary.MCP.Router.dispatch(ctx, message)

      assert %Arca.Schemas.CallLog{status: "error", via: "mcp"} = stored_row = row(ctx.call_id)

      assert %Arca.Schemas.DecisionLog{} = stored(ctx.call_id)

      for column <- Map.values(Map.from_struct(stored_row)),
          is_binary(column),
          do: refute(column =~ key)
    end

    test "a completion's routing label is stored redacted", %{ctx: ctx, key: key} do
      admitted = decision(ctx)
      :ok = Decisions.open(ctx, admitted, %{input: %{}})

      :ok =
        Decisions.close(ctx, admitted.call_id, %{
          result: {:ok, %{}},
          routed_to: "external:" <> key <> ":lookup"
        })

      assert %Arca.Schemas.CallLog{status: "success", routed_to: "external:[REDACTED]:lookup"} =
               row(admitted.call_id)
    end

    test "every text column a row is built from carries no credential, whichever caller " <>
           "supplied it",
         %{ctx: ctx, key: key} do
      texts = fn columns -> for {_, value} <- columns, is_binary(value), do: value end

      refused =
        decision(ctx,
          tool: key,
          action: key,
          admission: :refused,
          refusal_class: :not_found,
          reason: "Unknown action: #{key}"
        )

      opened = Sanctum.CallLog.opened(ctx, refused, %{input: %{"x" => key}})
      assert opened.via == "screen"
      for text <- texts.(opened), do: refute(text =~ key)

      pending = Sanctum.CallLog.opened(ctx, decision(ctx), %{})
      assert pending.status == "pending"
      for text <- texts.(pending), do: refute(text =~ key)

      failed =
        Sanctum.CallLog.closed(ctx, {:error, "upstream said #{key}"}, %{routed_to: key})

      assert failed.error == "upstream said [REDACTED]"
      assert failed.routed_to == "[REDACTED]"

      succeeded =
        Sanctum.CallLog.closed(
          ctx,
          {:ok, %{"content" => [%{"type" => "text", "text" => key}]}},
          %{routed_to: "external:#{key}:lookup", duration_ms: 3}
        )

      assert succeeded.duration_ms == 3
      for text <- texts.(succeeded), do: refute(text =~ key)

      string_columns =
        for field <- Arca.Schemas.CallLog.__schema__(:fields),
            Arca.Schemas.CallLog.__schema__(:type, field) == :string,
            do: field

      covered = Map.keys(opened) ++ Map.keys(failed) ++ Map.keys(succeeded)
      assert string_columns -- covered == [:athanor_id]
    end

    test "credentials run together in a refusal's reason reach neither the decision nor the row",
         %{ctx: ctx, key: key} do
      refused =
        decision(ctx,
          admission: :refused,
          refusal_class: :not_found,
          reason: "Unknown action: " <> key <> key
        )

      :ok = Decisions.open(ctx, refused, %{input: %{}})

      assert row(refused.call_id).error == stored(refused.call_id).reason
      assert row(refused.call_id).error == "Unknown action: [REDACTED][REDACTED]"
      refute stored(refused.call_id).reason =~ key
    end

    test "an MCP method holding credentials run together stores neither", %{ctx: ctx, key: key} do
      ctx = %{ctx | call_id: Decisions.call_id!(nil), via: :mcp}
      message = %Prima.MCP.Message{type: :request, id: 1, method: key <> key, params: %{}}

      assert {:error, :method_not_found, _message, _class} =
               Emissary.MCP.Router.dispatch(ctx, message)

      assert %Arca.Schemas.CallLog{status: "error", via: "mcp"} = stored_row = row(ctx.call_id)

      for column <- Map.values(Map.from_struct(stored_row)),
          is_binary(column),
          do: refute(column =~ key)

      assert %Arca.Schemas.DecisionLog{} = stored(ctx.call_id)
    end

    test "a name cut to its column is sanitized whole first" do
      key = Prima.CredentialShape.mint(:webhook_secret)
      name = String.duplicate("a", 240) <> key

      refute Decisions.bounded(name) =~ binary_part(key, 0, 15)
      assert Decisions.bounded(name) == String.duplicate("a", 240) <> "[REDACTED]"
    end
  end

  # Each minter draws from `Prima.CredentialShape`, so what it issues is
  # what the call log recognises under any key.
  describe "the credentials the platform mints" do
    test "an API key, the webhook secret and the confirmation secret have their " <>
           "declared shape and reach no row",
         %{ctx: ctx} do
      # The person issues in their own athanor, the only one a credential
      # of theirs is issued into.
      {person, user} = Sanctum.TestContext.person!(ctx)
      own = Sanctum.Test.People.athanor!(user)
      issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})

      opts = %{name: "shape-key", scope: []}

      confirmed =
        Sanctum.TestContext.confirmed(
          issuer,
          :credential_issuance,
          Sanctum.TestContext.key_creation(opts)
        )

      {:ok, %{api_key: key}} = Sanctum.ApiKey.create(confirmed, opts)

      assert {:error, {:confirmation_required, %{id: secret}}} =
               Sanctum.ApiKey.create(issuer, %{name: "unproven", scope: []})

      minted = [{:confirmation_secret, secret}, {:webhook_secret, webhook_secret!(issuer)}]

      for {kind, credential} <- [{:api_key, key} | minted] do
        assert Prima.CredentialShape.match?(kind, credential), inspect(kind)

        decision = decision(ctx)

        :ok =
          Decisions.open(ctx, decision, %{
            input: %{"action" => "get", "path" => "/notes/#{credential}.txt"}
          })

        assert decode_json(row(decision.call_id).input)["path"] == "/notes/[REDACTED].txt"
      end
    end

    defp webhook_secret!(ctx) do
      Sanctum.TestContext.ready!(ctx.athanor_id)
      name = "shape-target-#{System.unique_integer([:positive])}"

      Sanctum.Test.EntryHelpers.register_test_entry(
        name,
        "1.0.0",
        "r",
        %{},
        ctx
      )

      {:ok, %{secret: secret}} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "shape-hook",
          target_ref: "r:local.#{name}",
          function: "api#on-push",
          replay_protection: "none"
        })

      secret
    end
  end
end
