# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.SecretAuditTest do
  @moduledoc """
  What a runner does with a credential reaches the audit trail, which lives
  in the control plane: a runner is an OS process of its own, and nothing
  it emits reaches this VM.

  A run is handed no credential at attach, and an attach its runner
  retries after the answer was lost hands nothing again. A guest's get of
  a field (`secret_get`) is a guarded call of its own: the field of a need
  its manifest declares, once its line `secret <need>` is answered, is
  audited as one `[:cyfr, :opus, :secret, :dispensed]` entry, by name,
  under the identity the attempt was admitted with. A get of a field no
  declared need holds is refused by CYFR before any card and audited as
  `[:cyfr, :opus, :secret, :denied]` for the attempt whose call key signed
  it; a name past its bound or carrying a control byte is refused unasked
  and audited by no one. No credential value is audited, logged, stored
  or published.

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
  holds three fields, and the need its manifest declares reads two. The
  audit trail is read the way a deployment's own reads it: by attaching
  to `[:cyfr, :audit, :recorded]`, the one event `Arca.AuditHandler`
  emits per entry, already sanitized.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Cyfr.Test.{AttemptFixtures, ChatFixture, RuntimeService, TwoServices}

  @moduletag timeout: 120_000

  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @ref "r:local.vault-probe:0.1.0"

  @canary "sk-canary-3b9e61f0d2a74c58"
  @second "sk-second-a18c5e27f94b0d36"
  @hidden "sk-hidden-5d0f2c8b7e19a643"
  @fields %{"PROBE_KEY" => @canary, "PROBE_SECOND" => @second, "PROBE_HIDDEN" => @hidden}
  @declared ["PROBE_KEY", "PROBE_SECOND"]

  # The probe's one need: two of the entry's three fields, disclosed to
  # the reagent, which reads them itself.
  @line "secret probe"
  @needs %{
    "probe" => %{
      "type" => "api_key:probe.test",
      "reason" => "to read two fields of your key",
      "fields" => @declared,
      "hosts" => ["probe.test"],
      "disclose" => true
    }
  }

  @dispensed [:cyfr, :opus, :secret, :dispensed]
  @denied [:cyfr, :opus, :secret, :denied]

  # The probe's reads, in order: a field its need declares, a field of the
  # same entry it leaves out, a name past the 256-byte bound on a field
  # name, and a name carrying a control byte. Each is answered by its size
  # alone: the probe never answers a value.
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

    # A person signed in, running over the API: a run nobody watches.
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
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
          description: "Reads four field names from its vault",
          manifest:
            Jason.encode!(%{
              "name" => "vault-probe",
              "version" => "0.1.0",
              "needs" => @needs,
              "caps" => %{"egress" => %{"domains" => ["probe.test"]}}
            })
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

  # The person's disclosed entry of the probe's provider, holding three
  # fields, and their standing always for the need's line, naming it: each
  # get of a declared field passes unasked.
  defp allowed!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "probe key #{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "probe.test",
        fields: @fields,
        disclose: true,
        destination: %{"hosts" => ["probe.test"], "scheme" => "https"}
      })

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               ctx,
               "local",
               "vault-probe",
               @line,
               Sanctum.Questions.line_digest(@line),
               %Prima.Question.Standing{effect: :allow, caller: :person},
               %{vault_entry_id: entry.id}
             )

    entry
  end

  # Run the probe with the runtime under the authority its manifest
  # grants, watching the execution's events, and answer its result, its
  # id, what its stream and the executions topic carried, and the log.
  defp probe!(ctx) do
    id = Prima.UUID7.execution_id()
    :ok = Opus.subscribe_events(id, ctx)
    actor = Sanctum.Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))

    {result, log} = with_log(fn -> Opus.run_root(ctx, @ref, @reads, execution_id: id) end)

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

  # The entries of `event` for the run `execution_id`: a dispense names the
  # attempt's execution, and a refused get the root it runs under.
  defp of(entries, event, execution_id),
    do: Enum.filter(entries, &(&1.name == event and run?(&1, execution_id)))

  defp run?(entry, execution_id),
    do: execution_id in [entry.metadata[:execution_id], entry.metadata[:root_execution_id]]

  # The identity every entry of the run carries: the attempt the host
  # verified, as its row and the assignment it signed name it.
  defp identity(ctx, id) do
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
      runner: row.claimed_by,
      service: RuntimeService.service()
    }
  end

  defp values, do: Map.values(@fields)

  # The probe's answer to `@reads`: the declared field's size, CYFR's
  # refusal of the field no declared need holds, and the runner's of each
  # name no field carries, none of them a value.
  defp assert_sizes!(output) do
    assert [%{"ok" => size}, %{"err" => hidden}, %{"err" => long}, %{"err" => control}] = output
    assert size == byte_size(@canary)
    assert %{"refused" => %{"kind" => "secret_denied"}} = hidden

    for refusal <- [long, control],
        do: assert(%{"refused" => %{"kind" => "invalid_request"}} = refusal)
  end

  describe "through a runner" do
    setup %{ctx: ctx} do
      {:ok, entry: allowed!(ctx)}
    end

    test "the field got and the one refused are audited under the attempt's identity, and no value shows anywhere",
         %{ctx: ctx} do
      played = probe!(ctx)

      assert {:ok, %{status: :completed, output: output}} = played.result
      assert_sizes!(output)
      mine = Enum.filter(audited(), &run?(&1, played.id))
      identity = identity(ctx, played.id)

      # One entry for the one declared field the guest got, by name, as
      # CYFR handed it over; the declared field it never asked for is
      # never dispensed.
      dispensed = of(mine, @dispensed, played.id)
      assert Enum.map(dispensed, & &1.metadata.field) == ["PROBE_KEY"]

      for entry <- dispensed do
        assert Map.delete(entry.metadata, :field) == identity
        assert entry.athanor_id == ctx.athanor_id and entry.user_id == ctx.user_id
      end

      # The guest's get of the left-out field was refused by CYFR, which
      # audited it for the run; the names past the bound were refused in
      # the runner and reached no one.
      assert [denied] = of(mine, @denied, played.id)

      assert denied.metadata == %{
               athanor_id: ctx.athanor_id,
               user_id: ctx.user_id,
               entry_ref: identity.entry_ref,
               root_execution_id: played.id,
               field: "PROBE_HIDDEN",
               reason: "secret_denied"
             }

      # The probe reads at once, so its gets cross in any order.
      assert :secret_get
             |> TwoServices.calls(played.id)
             |> Enum.map(& &1.args["field"])
             |> Enum.sort() == ["PROBE_HIDDEN", "PROBE_KEY"]

      assert TwoServices.calls(:record_denial, played.id) == []

      # Beside the run's own lifecycle entries, nothing else about a secret.
      assert Enum.count(mine, &match?([:cyfr, :opus, :secret | _], &1.name)) == 2

      # No value was audited, logged, stored, written or published.
      for value <- values() do
        assert ChatFixture.leaks(value, audit: mine, bus: played.bus, log: played.log) == [],
               value
      end

      # The scan finds what is there: a field name in the trail.
      assert {:term, :audit} in ChatFixture.leaks("PROBE_KEY", audit: mine)
    end

    test "an attach its runner retries after the answer was lost hands nothing, and the field got is audited once",
         %{ctx: ctx} do
      :ok = TwoServices.plan!(:attach, [:forward_then_drop])

      played = probe!(ctx)

      assert {:ok, %{status: :completed, output: output}} = played.result
      assert_sizes!(output)

      # The first attach was answered and the answer lost on the wire; the
      # runner attached again and was answered the same nothing.
      assert [%{action: :forward_then_drop}, %{action: :forward, answer: %{"ok" => handed}}] =
               TwoServices.calls(:attach, played.id)

      assert handed == %{}

      dispensed = of(audited(), @dispensed, played.id)
      assert Enum.map(dispensed, & &1.metadata.field) == ["PROBE_KEY"]
    end
  end

  describe "at the host" do
    # Two attempts whose authority declares no need: every field a get
    # names is refused before any card.
    setup %{ctx: ctx} do
      {:ok, mine: AttemptFixtures.attached!(ctx: ctx), other: AttemptFixtures.attached!(ctx: ctx)}
    end

    defp get(fixture, ask_no, name, opts \\ []) do
      AttemptFixtures.call(fixture, "secret_get", %{"ask_no" => ask_no, "field" => name}, opts)
    end

    test "a refused get is audited for the attempt the call key signed for, and a body naming another is lost",
         %{mine: mine, other: other} do
      body =
        Jason.encode!(%{
          "v" => 4,
          "op" => "secret_get",
          "args" => %{
            "ask_no" => 1,
            "field" => "NOT_GRANTED",
            "execution_id" => other.execution_id,
            "athanor_id" => "ath_forged",
            "entry_ref" => other.entry_ref
          }
        })

      assert %{"error" => "lost"} = AttemptFixtures.call(mine, "secret_get", %{}, body: body)
      assert %{"error" => "guest_error", "type" => "secret_denied"} = get(mine, 1, "NOT_GRANTED")

      entries = audited()
      assert [entry] = of(entries, @denied, mine.execution_id)

      assert entry.metadata == %{
               athanor_id: mine.athanor_id,
               user_id: mine.ctx.user_id,
               entry_ref: mine.entry_ref,
               root_execution_id: mine.execution_id,
               field: "NOT_GRANTED",
               reason: "secret_denied"
             }

      assert of(entries, @denied, other.execution_id) == []
    end

    @tag :capture_log
    test "a runner holding another attempt's call key cannot write an entry for this attempt",
         %{mine: mine, other: other} do
      # A header naming `other`, signed with `mine`'s call key, verifies as
      # neither.
      assert %{"error" => "lost"} = get(other, 1, "FORGED", call_key: mine.call_key)
      entries = audited()
      assert of(entries, @denied, other.execution_id) == []
      assert of(entries, @denied, mine.execution_id) == []

      # Its own attempt's get is still audited.
      assert %{"error" => "guest_error", "type" => "secret_denied"} = get(mine, 1, "OWN")
      assert [%{metadata: %{field: "OWN"}}] = of(audited(), @denied, mine.execution_id)
    end

    @tag :capture_log
    test "a name past its bound or carrying a control byte is refused and audits nothing",
         %{mine: mine} do
      for name <- [String.duplicate("N", 257), "PROBE\nKEY", "nul\0byte", "del\x7F", ""] do
        assert %{"error" => "lost"} = get(mine, 1, name), inspect(name)
      end

      assert of(audited(), @denied, mine.execution_id) == []

      # The attempt is untouched: a well-formed name is still audited.
      assert %{"error" => "guest_error", "type" => "secret_denied"} =
               get(mine, 1, String.duplicate("N", 256))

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

      always!(person, probe, entry)

      id = Prima.UUID7.execution_id()
      :ok = Opus.subscribe_events(id, person)

      {result, log} =
        with_log(fn ->
          Opus.run_root(
            person,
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

  # The person's standing always for the line of `probe`'s need at the
  # loopback upstream, for their own runs, naming `entry`.
  defp always!(ctx, "r:local." <> name, entry) do
    line = "credential api_key 127.0.0.1"

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               ctx,
               "local",
               name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: :person},
               %{vault_entry_id: entry.id}
             )
  end
end
