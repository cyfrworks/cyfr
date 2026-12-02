# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.SecretAuditTest do
  @moduledoc """
  What a runner does with a credential reaches the audit trail, which lives
  in the control plane: a runner is an OS process of its own, and nothing
  it emits reaches this VM.

  Host audits what it hands over: at the attach that claims a run's
  attempt, one `[:cyfr, :opus, :secret, :dispensed]` entry per field of the
  consented projection, by name, under the identity the attempt was
  admitted with, never a field the runner sent. An attach its runner
  retries after the answer was lost audits nothing again. A guest's read
  of a field outside the projection is refused in the runner and reported
  (`record_denial`, `secret_denied`), and Host audits it as
  `[:cyfr, :opus, :secret, :denied]` for the attempt whose call key signed
  the report; a name past its bound or carrying a control byte is audited
  by no one. No credential value is audited, logged, stored or published.

  A field CYFR attaches to a guest's request naming a connection, never
  handing it to the runner, is audited once per request as
  `[:cyfr, :opus, :secret, :dispensed]`: by the field, the connection and
  the request's `scheme://host:port`, under the attempt's identity. The
  runner's attach is handed nothing, and nothing the runner sent or was
  sent carries the value.

  The guest is the runtime's test reagent (`tests/wasm/probe`), run by the
  runtime in a runner over the suite's wire (`Cyfr.Test.TwoServices`):
  its `test:probe/api@0.1.0#sizes` reads four field names from its vault
  at once and answers each answer's size, never a value. Its vault entry
  holds three fields, and its projection grants two. The audit trail is read the way a
  deployment's own reads it: by attaching to `[:cyfr, :audit, :recorded]`,
  the one event `Arca.AuditHandler` emits per entry, already sanitized.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Cyfr.Test.{AttemptFixtures, ChatFixture, RuntimeService, TwoServices}
  alias Sanctum.Consent.{Commit, Plan}

  @moduletag timeout: 120_000

  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @node "r:local.vault-probe"
  @ref "r:local.vault-probe:0.1.0"

  @canary "sk-canary-3b9e61f0d2a74c58"
  @second "sk-second-a18c5e27f94b0d36"
  @hidden "sk-hidden-5d0f2c8b7e19a643"
  @fields %{"PROBE_KEY" => @canary, "PROBE_SECOND" => @second, "PROBE_HIDDEN" => @hidden}
  @projected ["PROBE_KEY", "PROBE_SECOND"]

  @dispensed [:cyfr, :opus, :secret, :dispensed]
  @denied [:cyfr, :opus, :secret, :denied]

  # The probe's reads, in order: the field the projection grants, a field
  # of the same entry it leaves out, a name past the 256-byte bound on a
  # field name, and a name carrying a control byte. Each is answered by
  # its size alone: the probe never answers a value.
  @reads %{
    "function" => "test:probe/api@0.1.0#sizes",
    "args" => %{
      "ops" => [
        %{"secret" => "PROBE_KEY"},
        %{"secret" => "PROBE_HIDDEN"},
        %{"secret" => String.duplicate("N", 257)},
        %{"secret" => "PROBE\nKEY"}
      ]
    }
  }

  defmodule Upstream do
    @moduledoc false
    # A loopback upstream that tells the test what it was sent.
    @behaviour Plug

    @impl true
    def init(test), do: test

    @impl true
    def call(conn, test) do
      send(test, {:upstream, %{path: conn.request_path, headers: conn.req_headers}})
      Plug.Conn.send_resp(conn, 200, "audited")
    end
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    run_dir = Path.join(System.tmp_dir!(), "secret_audit_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.fetch_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, run_dir})

    # Every entry the audit trail records while this case runs, as a
    # deployment's own attach receives it.
    test = self()
    attach_id = "secret-audit-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      attach_id,
      [:cyfr, :audit, :recorded],
      fn _event, _measurements, %{audited: audited}, _config ->
        send(test, {:audited, audited})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(attach_id) end)

    ctx = Sanctum.TestContext.local(:api)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      for {{app, key}, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe),
        %{
          name: "vault-probe",
          version: "0.1.0",
          description: "Reads four field names from its vault"
        },
        unit_files: probe_wit()
      )

    {:ok, ctx: ctx}
  end

  # The probe's WIT folder, the unit files its registration describes it
  # by.
  defp probe_wit do
    for path <- Prima.Test.SourceTree.files!(Path.join(@probe_wit, "**/*.wit")) do
      {["wit" | Path.split(Path.relative_to(path, @probe_wit))], File.read!(path)}
    end
  end

  # The probe's authority: its node's own limits, and an edge whose vault
  # resource projects two of the entry's three fields, pinned to an active
  # profile at its head consent so attach unseals it.
  defp authority(ctx) do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 100, "window" => "1m"},
              "max_concurrent_tasks" => 1
            },
            "edges" => %{"@ingress" => %{}}
          }
        }
      })

    profile = %{
      profile_id: "prof-vault-probe",
      consent_id: "consent-vault-probe",
      source_ref: @node,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@node => "sha256:act-vault-probe"}
    }

    {:ok, root} =
      Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

    {%Authority{resources: %Edge{vault: vault}} = authority, _entry} =
      AttemptFixtures.vault_authority!(ctx, %{kind: "api_key", fields: @fields}, root)

    fields = Map.new(@projected, &{&1, &1})
    projected = %{vault | projection: %{fields: fields, scopes: []}}
    %{authority | resources: %Edge{vault: projected}}
  end

  # Run the probe with the runtime, watching the execution's events,
  # and answer its result, its id, what its stream and the executions topic
  # carried, and the log.
  defp probe!(ctx, authority) do
    id = Prima.UUID7.execution_id()
    :ok = Opus.subscribe_events(id, ctx)
    actor = Sanctum.Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))

    {result, log} =
      with_log(fn ->
        Opus.Dispatch.run(ctx, @ref, @reads, authority: authority, execution_id: id)
      end)

    TwoServices.settled!()
    %{result: result, id: id, bus: drain(), log: log}
  end

  # What the execution's stream and the executions topic carried: every
  # message but the sink's.
  defp drain do
    receive do
      message when not is_tuple(message) or elem(message, 0) != :audited ->
        [message | drain()]
    after
      200 -> []
    end
  end

  # Every entry the sink has received since this was last asked.
  defp audited do
    receive do
      {:audited, %Arca.Audit.Event{} = event} -> [event | audited()]
    after
      500 -> []
    end
  end

  defp of(entries, event, execution_id),
    do: Enum.filter(entries, &(&1.name == event and &1.metadata[:execution_id] == execution_id))

  # The identity every entry of the run carries: the attempt the host
  # verified, as its row and the assignment it signed name it.
  defp identity(ctx, id, authority) do
    row = Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)
    [%{args: %{"assignment" => token}} | _] = TwoServices.calls(:attach, id)
    {:ok, assignment} = Prima.Assignment.read(token)

    %{
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id,
      execution_id: id,
      attempt: row.attempt,
      fence: row.fence,
      entry_ref: assignment.reagent.ref,
      consent_id: authority.consent_id,
      runner: row.claimed_by,
      service: RuntimeService.service()
    }
  end

  defp values, do: Map.values(@fields)

  # The probe's answer to `@reads`: the granted field's size, and the
  # refusal of each other name, none of them a value.
  defp assert_sizes!(output) do
    assert [%{"ok" => size}, %{"err" => hidden}, %{"err" => long}, %{"err" => control}] = output
    assert size == byte_size(@canary)

    for refusal <- [hidden, long, control],
        do: assert(%{"refused" => %{"kind" => "secret_denied"}} = refusal)
  end

  describe "through a runner" do
    test "the fields dispensed and the one refused are audited under the attempt's identity, and no value shows anywhere",
         %{ctx: ctx} do
      authority = authority(ctx)
      played = probe!(ctx, authority)

      assert {:ok, %{status: :completed, output: output}} = played.result
      assert_sizes!(output)
      mine = Enum.filter(audited(), &(&1.metadata[:execution_id] == played.id))
      identity = identity(ctx, played.id, authority)

      # One entry per projected field, by name, as Host handed them over at
      # attach; the field the projection leaves out is never dispensed.
      dispensed = of(mine, @dispensed, played.id)
      assert Enum.map(dispensed, & &1.metadata.field) == @projected

      for entry <- dispensed do
        assert Map.delete(entry.metadata, :field) == identity
        assert entry.athanor_id == ctx.athanor_id and entry.user_id == ctx.user_id
      end

      # The guest's read of the left-out field was refused in its runner and
      # reported; the names past the bound were reported to no one.
      assert [denied] = of(mine, @denied, played.id)
      assert denied.metadata == Map.put(identity, :field, "PROBE_HIDDEN")

      assert [%{args: %{"type" => "secret_denied", "message" => "PROBE_HIDDEN"}}] =
               TwoServices.calls(:record_denial, played.id)

      # Beside the run's own lifecycle entries, nothing else about a secret.
      assert Enum.count(mine, &match?([:cyfr, :opus, :secret | _], &1.name)) == 3

      # No value was audited, logged, stored, written or published.
      for value <- values() do
        assert ChatFixture.leaks(value, audit: mine, bus: played.bus, log: played.log) == [],
               value
      end

      # The scan finds what is there: a field name in the trail.
      assert {:term, :audit} in ChatFixture.leaks("PROBE_SECOND", audit: mine)
    end

    test "an attach its runner retries after the answer was lost audits each field once",
         %{ctx: ctx} do
      authority = authority(ctx)
      :ok = TwoServices.plan!(:attach, [:forward_then_drop])

      played = probe!(ctx, authority)

      assert {:ok, %{status: :completed, output: output}} = played.result
      assert_sizes!(output)

      # The first attach was answered and the answer lost on the wire; the
      # runner attached again and was answered the same fields.
      assert [%{action: :forward_then_drop}, %{action: :forward, answer: %{"ok" => fields}}] =
               TwoServices.calls(:attach, played.id)

      assert fields |> Map.keys() |> Enum.sort() == @projected

      dispensed = of(audited(), @dispensed, played.id)
      assert Enum.map(dispensed, & &1.metadata.field) == @projected
    end
  end

  describe "at the host" do
    setup %{ctx: ctx} do
      {authority, _entry} =
        AttemptFixtures.vault_authority!(ctx, %{kind: "api_key", fields: %{"KEY" => @canary}})

      mine = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), authority: authority)
      other = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api))
      {:ok, mine: mine, other: other}
    end

    defp deny(fixture, name, opts \\ []) do
      AttemptFixtures.call(
        fixture,
        "record_denial",
        %{"type" => "secret_denied", "message" => name},
        opts
      )
    end

    test "an attach audits each field once, and a repeat or another runner's attach audits nothing",
         %{mine: mine, other: other} do
      entries = audited()
      assert [entry] = of(entries, @dispensed, mine.execution_id)
      assert entry.metadata.field == "KEY"
      assert entry.metadata.runner == mine.runner
      assert entry.metadata.attempt == mine.attempt

      # An attempt whose edge projects nothing is handed nothing to audit.
      assert of(entries, @dispensed, other.execution_id) == []

      assert %{"ok" => %{"KEY" => @canary}} =
               AttemptFixtures.call(mine, "attach", %{"assignment" => mine.assignment})

      assert %{"error" => "replayed"} =
               AttemptFixtures.call(mine, "attach", %{"assignment" => mine.assignment},
                 runner: "runner_other"
               )

      assert of(audited(), @dispensed, mine.execution_id) == []
    end

    test "a denial is attributed to the attempt the call key signed for, whatever its body says",
         %{mine: mine, other: other} do
      body =
        Jason.encode!(%{
          "v" => 4,
          "op" => "record_denial",
          "args" => %{
            "type" => "secret_denied",
            "message" => "NOT_GRANTED",
            "execution_id" => other.execution_id,
            "athanor_id" => "ath_forged",
            "entry_ref" => other.entry_ref
          }
        })

      assert %{"ok" => true} = AttemptFixtures.call(mine, "record_denial", %{}, body: body)

      entries = audited()
      assert [entry] = of(entries, @denied, mine.execution_id)
      assert entry.metadata.field == "NOT_GRANTED"
      assert entry.metadata.athanor_id == mine.athanor_id
      assert entry.metadata.entry_ref == mine.entry_ref
      assert entry.metadata.attempt == mine.attempt
      assert of(entries, @denied, other.execution_id) == []
    end

    @tag :capture_log
    test "a runner holding another attempt's call key cannot write an entry for this attempt",
         %{mine: mine, other: other} do
      # A header naming `other`, signed with `mine`'s call key, verifies as
      # neither.
      assert %{"error" => "lost"} = deny(other, "FORGED", call_key: mine.call_key)
      entries = audited()
      assert of(entries, @denied, other.execution_id) == []
      assert of(entries, @denied, mine.execution_id) == []

      # Its own attempt it can still report for.
      assert %{"ok" => true} = deny(mine, "OWN")
      assert [%{metadata: %{field: "OWN"}}] = of(audited(), @denied, mine.execution_id)
    end

    @tag :capture_log
    test "a name past its bound or carrying a control byte is refused and audits nothing",
         %{mine: mine} do
      for name <- [String.duplicate("N", 257), "PROBE\nKEY", "nul\0byte", "del\x7F", ""] do
        assert %{"error" => "lost"} = deny(mine, name), inspect(name)
      end

      assert of(audited(), @denied, mine.execution_id) == []

      # The attempt is untouched: a well-formed name is still audited.
      assert %{"ok" => true} = deny(mine, String.duplicate("N", 256))
      assert [_entry] = of(audited(), @denied, mine.execution_id)
    end
  end

  describe "an attached request" do
    test "an attached value is audited by field and destination without material" do
      upstream =
        start_supervised!(
          {Bandit, plug: {Upstream, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
      {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      probe = publish_attached_probe!(person)

      {:ok, entry} =
        Sanctum.TestContext.create_vault(person, %{
          name: "attached-audit-#{System.unique_integer([:positive])}",
          kind: "api_key",
          provider_hint: "upstream.test",
          fields: %{"KEY" => @canary},
          destination: %{"hosts" => ["127.0.0.1"], "scheme" => "http", "port" => port}
        })

      consent_id = consent!(person, probe, [%{need: "api_key", entry_id: entry.id}])

      id = Prima.UUID7.execution_id()
      :ok = Opus.subscribe_events(id, person)

      {result, log} =
        with_log(fn ->
          Opus.run_root(
            person,
            :default,
            probe <> ":1.0.0",
            fetch("http://127.0.0.1:#{port}/audited?q=1"),
            execution_id: id
          )
        end)

      TwoServices.settled!()

      assert {:ok, %{status: :completed, output: %{"results" => [fetched]}}} = result
      assert %{"ok" => %{"fetched" => %{"status" => 200, "body" => body}}} = fetched
      assert Base.decode64!(body) == "audited"
      assert_receive {:upstream, sent}, 5_000
      assert {"x-api-key", @canary} in sent.headers

      # One entry for the attached request, under the attempt's identity,
      # naming the field it filled, the connection and the request's origin,
      # and nothing more: not the value, nor the request's path or query.
      mine = Enum.filter(audited(), &(&1.metadata[:execution_id] == id))
      assert [dispensed] = of(mine, @dispensed, id)
      assert Enum.count(mine, &match?([:cyfr, :opus, :secret | _], &1.name)) == 1

      # The runner's attach handed nothing; neither it nor the runner's
      # events carried the value, nor did anything the trail recorded.
      assert [%{args: %{"assignment" => token}, answer: %{"ok" => handed}}] =
               TwoServices.calls(:attach, id)

      assert handed == %{}
      {:ok, assignment} = Prima.Assignment.read(token)
      row = Arca.ExecutionAttempts.current(Sanctum.Context.actor(person), id)

      assert dispensed.metadata == %{
               athanor_id: person.athanor_id,
               user_id: person.user_id,
               execution_id: id,
               attempt: row.attempt,
               fence: row.fence,
               entry_ref: assignment.reagent.ref,
               consent_id: consent_id,
               runner: row.claimed_by,
               service: RuntimeService.service(),
               connection: "api_key",
               field: "KEY",
               destination: "http://127.0.0.1:#{port}"
             }

      assert dispensed.athanor_id == person.athanor_id and dispensed.user_id == person.user_id
      refute inspect(dispensed) =~ "/audited"
      refute inspect(dispensed) =~ "q=1"

      assert ChatFixture.leaks(@canary,
               audit: mine,
               wire: TwoServices.calls(),
               events: drain(),
               log: log
             ) == []
    end
  end

  # The call of the probe that makes one GET of `url` naming the
  # connection `api_key`, read whole, and answers what it was answered.
  defp fetch(url) do
    %{
      "function" => "test:probe/api@0.1.0#in-turn",
      "args" => %{
        "ops" => [
          %{
            "fetch" => %{
              "method" => "get",
              "url" => url,
              "headers" => [],
              "body" => "",
              "fill" => 0,
              "connection" => "api_key",
              "end" => true
            }
          }
        ]
      }
    }
  end

  # The runtime's test reagent, published as a reagent of the person's own
  # whose need `api_key` CYFR attaches by header.
  defp publish_attached_probe!(ctx) do
    name = "audited-probe-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to call the upstream with your key",
          "fields" => ["KEY"],
          "hosts" => ["127.0.0.1"],
          "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
        }
      },
      "caps" => %{
        "egress" => %{
          "domains" => ["127.0.0.1"],
          "methods" => ["GET"],
          "schemes" => ["http"],
          "private_ips" => ["127.0.0.1"]
        }
      }
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: probe_wit()
      )

    "r:local." <> name
  end

  # `ref`'s owner consent binding `bindings`, through the consent walk;
  # answers the consent it committed.
  defp consent!(ctx, ref, bindings) do
    {:ok, plan} = Plan.plan(ctx, %{ref: ref})
    decisions = %{ref: ref, bindings: bindings}
    {:ok, preview} = Commit.preview(ctx, decisions)

    {:ok, %{profile_id: profile_id}} =
      Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    {:ok, head} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id)
    head.id
  end
end
