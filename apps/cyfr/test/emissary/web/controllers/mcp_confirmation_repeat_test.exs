# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.MCPConfirmationRepeatTest.Probe do
  @moduledoc false
  # Reports, to the process registered as `Emissary.Web.MCPConfirmationRepeatTest`,
  # the confirmation each call's context names: by a tool call and by a
  # resource read. Nothing it answers carries the value.
  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}

  @impl true
  def service, do: "probe"

  @impl true
  def tools do
    [
      Operation.tool([
        Operation.new("confirmation_probe", "carried", "Report the context's confirmation", [],
          kind: :read,
          planes: [:external],
          answers: [
            Arg.new("reported", {:record, [Arg.new("reported", :boolean, required: true)]})
          ]
        ),
        Operation.new(
          "confirmation_probe",
          "read_resource",
          "Read a cyfrprobe:// resource",
          [Arg.new("uri", :string, required: true)],
          kind: :read,
          planes: [:external],
          recovery: :replay_safe,
          resource_schemes: ["cyfrprobe"],
          answers: [
            Arg.new(
              "content",
              {:record,
               [
                 Arg.new("content", {:record, [Arg.new("uri", :string, required: true)]},
                   required: true
                 )
               ]}
            )
          ]
        )
      ])
    ]
  end

  @impl true
  def resource_templates do
    [%{uriTemplate: "cyfrprobe://{id}", name: "Probe", description: "A probe resource"}]
  end

  @impl true
  def handle(_tool, ctx, %{"action" => "carried"}) do
    report(ctx)
    {:ok, %{"reported" => true}}
  end

  def handle(_tool, ctx, %{"action" => "read_resource", "uri" => uri}) do
    report(ctx)
    {:ok, %{content: %{"uri" => uri}}}
  end

  defp report(ctx),
    do: send(Emissary.Web.MCPConfirmationRepeatTest, {:carried, ctx.confirmation_id})
end

defmodule Emissary.Web.MCPConfirmationRepeatTest do
  @moduledoc """
  A change repeated over MCP: a `tools/call` names the confirmation it
  repeats under in `params._meta["cyfr/confirmationId"]`, whose value is
  the secret id the `confirmation_required` signal answered.

  A repeat before the person's proof waits on its own record, answered the
  same id, and opens nothing; after the proof the repeat completes, once. A
  value not spelled as a secret is refused `-32602` at `400` before any
  handler runs, and opens nothing. The value rides a `tools/call`'s context
  alone. No call row, decision, telemetry event or log line records
  the secret, Phoenix's own `Parameters:` line included.
  """

  use Emissary.Web.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Prima.MCP.Protocol
  alias Sanctum.{Context, TestContext}

  @key "cyfr/confirmationId"

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)

    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|mcp-repeat-#{n}",
        provider: "github",
        email: "mcp-repeat#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    # The person's key, which their client presents to `/mcp`: it may ask
    # for a key of its own, a change that waits for the person's proof.
    {:ok, %{api_key: key}} = TestContext.create_key(built, %{name: "client", scope: ["admin"]})

    %{user: user, token: key, ctx: ctx}
  end

  # ---------------------------------------------------------------------------
  # The wire
  # ---------------------------------------------------------------------------

  # One JSON-RPC message to `/mcp`, sent as the CLI sends it: the body as
  # JSON, the declared metadata in `params._meta` with `meta` beside it, and
  # the mirrored headers.
  defp send_mcp(token, body, meta) do
    params = Map.get(body, "params", %{})

    declared = %{
      Protocol.meta_protocol_version_key() => Protocol.version(),
      Protocol.meta_client_info_key() => %{"name" => "cyfr", "version" => "test"},
      Protocol.meta_client_capabilities_key() => %{}
    }

    body = Map.put(body, "params", Map.put(params, "_meta", Map.merge(declared, meta)))

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("mcp-protocol-version", Protocol.version())
      |> put_req_header("mcp-method", body["method"])

    conn =
      case Protocol.named_subject(body) do
        name when is_binary(name) -> put_req_header(conn, "mcp-name", name)
        _ -> conn
      end

    Phoenix.ConnTest.dispatch(conn, CyfrWeb.Endpoint, :post, "/mcp", Jason.encode!(body))
  end

  defp tools_call(token, name, arguments, meta \\ %{}) do
    send_mcp(
      token,
      %{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      },
      meta
    )
  end

  defp repeat(id), do: %{@key => id}

  defp key(name), do: %{"action" => "create", "name" => name, "scope" => ["execute"]}

  # The signal as the wire carries it: its secret and its expiry.
  defp signal!(conn) do
    assert %{
             "error" => %{
               "code" => -33_505,
               "data" => %{
                 "tag" => "confirmation_required",
                 "payload" => %{"id" => id, "expires_at" => expires_at}
               }
             }
           } = json_response(conn, 400)

    assert id =~ ~r/\Acnf_[A-Za-z0-9_-]{43}\z/
    {id, expires_at}
  end

  defp open_records(ctx, user) do
    {:ok, rows} = Arca.PendingConfirmations.list_open(Context.actor(ctx), user.id)
    rows
  end

  defp keys(ctx, name) do
    {:ok, keys} = Sanctum.ApiKey.list(ctx)
    Enum.filter(keys, &(&1.name == name))
  end

  def handle_telemetry(event, measurements, metadata, pid),
    do: send(pid, {:telemetry_seen, event, measurements, metadata})

  defp drain_telemetry(acc \\ []) do
    receive do
      {:telemetry_seen, _event, _measurements, _metadata} = seen -> drain_telemetry([seen | acc])
    after
      0 -> acc
    end
  end

  # ---------------------------------------------------------------------------
  # The repeat
  # ---------------------------------------------------------------------------

  describe "a tools/call repeated under _meta" do
    test "after its record was cancelled is refused saying so, and opens nothing",
         %{token: token, ctx: ctx, user: user} do
      {id, _expires_at} = signal!(tools_call(token, "key", key("cancelled-key")))
      [%{ref: ref}] = open_records(ctx, user)
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(ctx), ref)

      conn = tools_call(token, "key", key("cancelled-key"), repeat(id))

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => message}]}} =
               json_response(conn, 200)

      assert message ==
               "The change was cancelled while it waited for confirmation, so nothing was changed"

      assert open_records(ctx, user) == []
      assert keys(ctx, "cancelled-key") == []
    end

    test "waits on its own record before the proof, completes once after it, and the secret is recorded nowhere",
         %{token: token, ctx: ctx, user: user} do
      authenticator = TestContext.passkey!(user.id)

      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach_many(
          handler,
          Cyfr.Telemetry.Catalog.events(),
          &__MODULE__.handle_telemetry/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Every log line, down to debug, is read for the secret.
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      {id, log} =
        with_log([level: :debug], fn ->
          # Asked with no proof: the signal and its secret, one record.
          {id, expires_at} = signal!(tools_call(token, "key", key("repeat-key")))
          assert [_one] = open_records(ctx, user)

          # Repeated before the proof: the same secret and expiry, still one
          # record, nothing stored.
          assert {^id, ^expires_at} =
                   signal!(tools_call(token, "key", key("repeat-key"), repeat(id)))

          assert [_still_one] = open_records(ctx, user)
          assert keys(ctx, "repeat-key") == []

          # Proven by the person, by its ref; repeated under its secret: done.
          TestContext.prove!(ctx, id, authenticator)

          conn = tools_call(token, "key", key("repeat-key"), repeat(id))

          assert %{"result" => %{"content" => [%{"text" => text}]} = result} =
                   json_response(conn, 200)

          refute result["isError"]
          assert text =~ "repeat-key"
          assert [_created] = keys(ctx, "repeat-key")

          # Once: the record is spent, so the same secret asks again.
          {again, _expires_at} =
            signal!(tools_call(token, "key", key("repeat-key"), repeat(id)))

          refute again == id
          assert [_still_created] = keys(ctx, "repeat-key")

          id
        end)

      Logger.configure(level: previous)

      seen = drain_telemetry()
      instance = Arca.Test.SuiteBoot.instance()

      # The bridge drops an event that names no CYFR: the request's own does.
      assert Enum.any?(
               seen,
               &match?({_, [:cyfr, :emissary, :request], _, %{instance: ^instance}}, &1)
             )

      assert {:ok, %{logs: logs}} =
               Sanctum.Gate.call_external("call_log", ctx, %{"action" => "list", "limit" => 100})

      assert {:ok, %{decisions: decisions}} =
               Sanctum.Gate.call_external("decision", ctx, %{"action" => "list", "limit" => 100})

      assert Enum.any?(logs, &(&1.tool == "key" and &1.status == "success"))

      rows = {Arca.Repo.all(Arca.Schemas.CallLog), Arca.Repo.all(Arca.Schemas.DecisionLog)}

      for {name, recorded} <- [
            {"the call log", logs},
            {"the decisions", decisions},
            {"the stored rows", rows},
            {"the telemetry", seen},
            {"the log", log}
          ] do
        text =
          if is_binary(recorded),
            do: recorded,
            else: inspect(recorded, limit: :infinity, printable_limit: :infinity)

        refute text =~ id, "#{name} recorded the secret"
      end

      assert log =~ "Parameters:", "Phoenix's request line was not captured"
    end

    test "names a confirmation only in a tools/call's context", %{token: token} do
      Process.register(self(), __MODULE__)
      id = "cnf_" <> String.duplicate("A", 43)

      Sanctum.Catalog.with_providers([__MODULE__.Probe], fn ->
        conn = tools_call(token, "confirmation_probe", %{"action" => "carried"}, repeat(id))
        assert json_response(conn, 200)
        assert_received {:carried, ^id}

        conn = tools_call(token, "confirmation_probe", %{"action" => "carried"})
        assert json_response(conn, 200)
        assert_received {:carried, nil}

        conn =
          send_mcp(
            token,
            %{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "resources/read",
              "params" => %{"uri" => "cyfrprobe://one"}
            },
            repeat(id)
          )

        assert json_response(conn, 200)
        assert_received {:carried, nil}

        conn =
          send_mcp(token, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}, repeat(id))

        assert %{"result" => %{"tools" => [_ | _]}} = json_response(conn, 200)
      end)
    end

    test "Phoenix's own request line hides the secret", %{token: token} do
      id = "cnf_" <> String.duplicate("B", 43)

      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :debug], fn ->
          send_mcp(token, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}, repeat(id))
        end)

      Logger.configure(level: previous)

      # Phoenix names the parameters as the router dispatches, before
      # `/mcp`'s pipeline has read the body; were they logged later, the
      # endpoint's filter would hide the key's value.
      assert log =~ "Parameters:"
      refute log =~ id
      assert Phoenix.Logger.filter_values(%{@key => id}) == %{@key => "[FILTERED]"}
    end
  end

  # ---------------------------------------------------------------------------
  # A malformed value
  # ---------------------------------------------------------------------------

  describe "the spelling the plug admits" do
    # A notification carries no id, so only the confirmation's spelling is
    # checked: the grammar is `Prima.CredentialShape`'s.
    defp metadata(value) do
      Plug.Test.conn(:post, "/mcp")
      |> Map.put(:body_params, %{
        "jsonrpc" => "2.0",
        "method" => "notifications/probe",
        "params" => %{"_meta" => %{@key => value}}
      })
      |> Emissary.Web.Plugs.MCPRequestMetadata.call([])
    end

    test "a minted confirmation secret is admitted, and a near miss is refused" do
      secret = Prima.CredentialShape.mint(:confirmation_secret)

      admitted = metadata(secret)
      refute admitted.halted
      assert admitted.assigns.mcp_confirmation_id == secret

      for near <- [
            binary_part(secret, 0, byte_size(secret) - 1),
            secret <> "A",
            String.upcase(binary_part(secret, 0, 4)) <>
              binary_part(secret, 4, byte_size(secret) - 4),
            binary_part(secret, 0, byte_size(secret) - 1) <> "+"
          ] do
        refused = metadata(near)
        assert refused.halted
        assert refused.status == 400
        refute refused.resp_body =~ near
      end
    end
  end

  describe "a _meta value not spelled as a secret" do
    test "is refused -32602 at 400 before any handler runs, unechoed, and opens nothing",
         %{token: token, ctx: ctx, user: user} do
      valid = "cnf_" <> String.duplicate("C", 43)

      for value <- [
            "cnf_short",
            "cnf_" <> String.duplicate("C", 44),
            "cnf_" <> String.duplicate("C", 42) <> "!",
            "CNF_" <> String.duplicate("C", 43),
            " " <> valid,
            Prima.Confirmation.ref(valid),
            "",
            42,
            nil,
            %{"id" => valid},
            [valid]
          ] do
        conn = tools_call(token, "key", key("malformed-key"), repeat(value))

        assert %{"error" => %{"code" => -32_602, "message" => message}} = json_response(conn, 400),
               "#{inspect(value)} was not refused"

        assert message =~ @key

        if is_binary(value) and value != "",
          do: refute(conn.resp_body =~ String.trim(value), "#{inspect(value)} was echoed")
      end

      # Nothing reached the change: no record was opened, nothing stored.
      assert open_records(ctx, user) == []
      assert keys(ctx, "malformed-key") == []

      # A notification carrying one is refused the same way.
      conn =
        send_mcp(
          token,
          %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
          repeat("cnf_short")
        )

      assert %{"error" => %{"code" => -32_602}} = json_response(conn, 400)
    end
  end

  # ---------------------------------------------------------------------------
  # The withdrawal
  # ---------------------------------------------------------------------------

  describe "a tools/call that withdraws under _meta" do
    defp withdraw(id), do: %{@key => id, Protocol.meta_confirmation_withdraw_key() => true}

    defp record(ctx, id) do
      {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(id))
      row
    end

    defp cancels_seen(ctx) do
      handler = {__MODULE__, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :confirmation, :cancelled],
          &__MODULE__.handle_telemetry/4,
          test
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      ctx
    end

    # Nothing was waiting for this pair: one answer, whatever the reason,
    # naming only the ref the caller derives from its own secret.
    defp nothing_waited!(conn, id) do
      assert %{"error" => %{"code" => -32_602, "message" => message}} = json_response(conn, 400)
      assert message == "confirmation not found: " <> Prima.Confirmation.ref(id)
      refute conn.resp_body =~ id
    end

    test "by the request's own secret and credential cancels its pending record, says so, " <>
           "and makes nothing",
         %{token: token, ctx: ctx, user: user} do
      cancels_seen(ctx)
      {id, _expires_at} = signal!(tools_call(token, "key", key("withdrawn-key")))

      conn = tools_call(token, "key", key("withdrawn-key"), withdraw(id))

      assert %{"error" => %{"code" => -33_101, "message" => message}} = json_response(conn, 400)

      assert message ==
               "The change was cancelled while it waited for confirmation, so nothing was changed"

      refute conn.resp_body =~ id
      assert record(ctx, id).state == "cancelled"
      assert open_records(ctx, user) == []
      assert keys(ctx, "withdrawn-key") == []

      ref = Prima.Confirmation.ref(id)

      assert_receive {:telemetry_seen, [:cyfr, :sanctum, :confirmation, :cancelled], _,
                      %{ref: ^ref}}

      # A second withdrawal claims no cancel it did not make.
      nothing_waited!(tools_call(token, "key", key("withdrawn-key"), withdraw(id)), id)
    end

    test "of a request the person already confirmed cancels it the same way, and its repeat " <>
           "makes nothing",
         %{token: token, ctx: ctx, user: user} do
      TestContext.passkey!(user.id)
      {id, _expires_at} = signal!(tools_call(token, "key", key("confirmed-key")))
      TestContext.prove!(ctx, id)
      assert record(ctx, id).state == "confirmed"

      conn = tools_call(token, "key", key("confirmed-key"), withdraw(id))
      assert %{"error" => %{"code" => -33_101}} = json_response(conn, 400)
      assert record(ctx, id).state == "cancelled"

      conn = tools_call(token, "key", key("confirmed-key"), repeat(id))
      assert %{"result" => %{"isError" => true}} = json_response(conn, 200)
      assert keys(ctx, "confirmed-key") == []
    end

    test "by the right secret under another credential of the same person changes nothing",
         %{token: token, ctx: ctx} do
      {id, _expires_at} = signal!(tools_call(token, "key", key("theirs-key")))
      {:ok, %{api_key: other}} = TestContext.create_key(ctx, %{name: "other", scope: ["admin"]})

      nothing_waited!(tools_call(other, "key", key("theirs-key"), withdraw(id)), id)
      assert record(ctx, id).state == "pending"
    end

    test "by the opener with another secret changes nothing", %{token: token, ctx: ctx} do
      {id, _expires_at} = signal!(tools_call(token, "key", key("wrong-secret-key")))
      wrong = Prima.CredentialShape.mint(:confirmation_secret)

      nothing_waited!(
        tools_call(token, "key", key("wrong-secret-key"), withdraw(wrong)),
        wrong
      )

      assert record(ctx, id).state == "pending"
    end

    test "of a request the person cancelled claims no cancel", %{token: token, ctx: ctx} do
      {id, _expires_at} = signal!(tools_call(token, "key", key("cancelled-first-key")))
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(ctx), Prima.Confirmation.ref(id))

      nothing_waited!(tools_call(token, "key", key("cancelled-first-key"), withdraw(id)), id)
    end

    test "with no confirmation named, or a value other than true, is refused -32602 at 400 " <>
           "and runs nothing",
         %{token: token, ctx: ctx, user: user} do
      {id, _expires_at} = signal!(tools_call(token, "key", key("unflagged-key")))
      key = Protocol.meta_confirmation_withdraw_key()

      for meta <- [%{key => true}, %{@key => id, key => "true"}, %{@key => id, key => false}] do
        conn = tools_call(token, "key", key("unflagged-key"), meta)

        assert %{"error" => %{"code" => -32_602, "message" => message}} =
                 json_response(conn, 400),
               "#{inspect(meta)} was not refused"

        assert message =~ key
        refute conn.resp_body =~ id
      end

      assert [%{state: "pending"}] = open_records(ctx, user)
      assert keys(ctx, "unflagged-key") == []
    end
  end
end
