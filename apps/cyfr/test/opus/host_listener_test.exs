# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.HostListenerTest do
  @moduledoc """
  A runner's host calls and a worker service's reports, of a runner's
  exit and of its runners' operator events, reach `Opus.Host` over HTTP
  through one listener of CYFR's own, and
  the listener refuses what the header alone disproves before it reads
  the body: a wrong key, another worker service, a stale generation, a
  reused nonce, a runner other than the one the attempt row is claimed by
  on any call but the attach that claims it, a body that is not the
  header's, a body over the bound, a boot that does not hold the control
  plane, and a route that is no host route. A host call's body and answer cross sealed under the attempt's
  seal key, as the call the header names; a body that does not open so is
  refused. Nothing refused leaves a claim, an event or a terminal row, and
  the answer of a call that passes is the JSON `Host` produces.

  A call on an attempt whose row another write ended (a cancel, a lapse,
  its parent's close) while its runner held it is answered `ended`, final:
  by the listener, before the body is read, when the row had ended by its
  check, by the attempt itself when the write lands after that check, and
  by the row when no attempt process is left to ask. A header naming
  another runner or another fence on that row, or an attempt no row
  holds, and a renewal, are `lost`.

  Every `pre_body_refusals` vector of `tests/fixtures/host_api.json` is
  answered at its status, in the documented order, on a connection the
  listener closes without reading the body; every `body_refusals` vector
  is refused, once opened, with the error it names. A report of events
  is emitted whole, as `events_report` says, never twice, and not at all
  when one record is off the runner's roster.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias Opus.{Attempt, HostListener, Keys}
  alias Cyfr.Test.{AttemptFixtures, AttemptWaiter, ScriptedWorker}
  alias Prima.{WorkerAuth, WorkerWire}

  @service "wrk_listener_test"
  @auth WorkerWire.auth_header()

  @vectors_path Path.expand("../../../../tests/fixtures/host_api.json", __DIR__)
  @external_resource @vectors_path
  @vectors @vectors_path |> File.read!() |> Jason.decode!()

  # A socket whose transport reports a shut to the test instead of making
  # one, so the deadline's helper can be observed without a connection.
  defmodule ShutReporter do
    @moduledoc false
    def shutdown(test, way), do: send(test, {:shut, way})
  end

  # A second loopback address: Linux answers the whole of 127.0.0.0/8 on
  # its loopback. A host that refuses to bind it as an unavailable address
  # cannot show a listener bound to one address alone; any other answer
  # leaves the test to run and fail on it.
  @second_loopback {127, 0, 0, 2}
  @second_loopback_unavailable (case :gen_tcp.listen(0, ip: @second_loopback) do
                                  {:ok, socket} ->
                                    :ok = :gen_tcp.close(socket)
                                    false

                                  {:error, reason} ->
                                    reason == :eaddrnotavail
                                end)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    listener = start_supervised!({HostListener, bind: {127, 0, 0, 1}, port: 0, drain_ms: 5_000})
    {:ok, listener: listener, url: "http://127.0.0.1:#{HostListener.port(listener)}"}
  end

  # One request to `path` on the listener at `url`, with the auth headers
  # given (none, one or several), any other `:headers` and `body`, answered
  # as its status and decoded JSON.
  defp post(url, path, headers, body, opts \\ []) do
    response =
      Req.request!(
        url: url <> path,
        method: Keyword.get(opts, :method, :post),
        headers: Enum.map(headers, &{@auth, &1}) ++ Keyword.get(opts, :headers, []),
        body: body,
        retry: false,
        decode_body: false
      )

    if Keyword.get(opts, :raw, false),
      do: {response.status, response.body},
      else: {response.status, Jason.decode!(response.body)}
  end

  # A sealed, signed host call of `op` for `fixture`, posted to `op`'s
  # route, its answer opened. `opts` are `Cyfr.Test.AttemptFixtures.header/3`'s
  # header overrides, plus `:seal_key` (default the fixture's), `:sealed_as`
  # (the header fields the body is sealed for, default the call's own),
  # `:body` to post another body than the one signed and `:path` for
  # another route.
  defp call(url, fixture, op, args, opts \\ []) do
    fields = fields(fixture, opts)
    seal_key = Keyword.get(opts, :seal_key, fixture.keys.seal)
    json = AttemptFixtures.body(op, args)

    {:ok, sealed} =
      WorkerAuth.seal_call(seal_key, :body, Keyword.get(opts, :sealed_as, fields), json)

    key = Keyword.get(opts, :call_key, fixture.call_key)
    {:ok, header} = WorkerAuth.host_call_header(key, fields, sealed)

    path =
      Keyword.get_lazy(opts, :path, fn -> WorkerWire.host_route(String.to_existing_atom(op)) end)

    {status, answer} = post(url, path, [header], Keyword.get(opts, :body, sealed), raw: true)
    {status, open_answer(seal_key, fields, answer)}
  end

  # An answer opens as the `:answer` of the call it was sealed for; a
  # listener refusal is plain JSON.
  defp open_answer(seal_key, fields, answer) do
    case WorkerAuth.open_call(seal_key, :answer, fields, answer) do
      {:ok, json} -> Jason.decode!(json)
      {:error, :unsealable} -> Jason.decode!(answer)
    end
  end

  # A host call's header fields for `fixture`, with `opts` overriding them
  # as `Cyfr.Test.AttemptFixtures.header/3` takes them.
  defp fields(fixture, opts) do
    %{
      athanor_id: AttemptFixtures.wire(fixture, fixture.athanor_id),
      execution_id: AttemptFixtures.wire(fixture, fixture.execution_id),
      attempt: AttemptFixtures.wire(fixture, fixture.attempt),
      fence: Keyword.get(opts, :fence, fixture.fence),
      generation: Keyword.get(opts, :generation, fixture.generation),
      service: Keyword.get(opts, :service, fixture.service),
      boot: Keyword.get(opts, :boot, fixture.boot),
      runner: Keyword.get(opts, :runner, fixture.runner),
      member: Keyword.get(opts, :member, fixture.member),
      ts: Keyword.get_lazy(opts, :ts, &now/0),
      nonce: Keyword.get_lazy(opts, :nonce, fn -> "n_#{System.unique_integer([:positive])}" end)
    }
  end

  describe "the CYFR a header names" do
    # B, beside the suite's CYFR, for these tests alone: it holds its
    # lease while the suite's is lost (`Cyfr.Test.Instances`).
    setup do
      :ok = Cyfr.Test.Lease.keep!()
      b = Cyfr.Test.Instances.open_b!()
      _owner = Arca.Test.Sandbox.owner!(b, %{})
      {:ok, b: b}
    end

    # The header names the athanor of a CYFR no opening here holds, under
    # the keys that CYFR's opening would have: it is answered, and logged,
    # as a header whose MAC fails is, and nothing names that CYFR.
    test "a header naming no open CYFR is refused as a bad MAC is", %{url: url} do
      fixture = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), attach: false)
      unopened = %{fixture.instance | id: Prima.Instance.new_id()}
      elsewhere = %{fixture | instance: unopened}
      keys = AttemptFixtures.attempt_keys(elsewhere)

      {bad_mac, bad_mac_log} =
        with_log(fn -> attach(url, fixture, call_key: :crypto.strong_rand_bytes(32)) end)

      {none, none_log} =
        with_log(fn -> attach(url, elsewhere, call_key: keys.call, seal_key: keys.seal) end)

      assert {401, _lost} = bad_mac
      assert none == bad_mac
      assert bad_mac_log =~ "attach refused: bad_mac"
      assert none_log =~ "attach refused: bad_mac"
      refute none_log =~ unopened.id
    end

    # The suite's CYFR has lost its lease while B holds its own. Its
    # header is verified before its lease is read: a bad MAC is refused
    # as one (401), and the lease answers only a header that verified
    # (503).
    @tag :capture_log
    test "a header is verified under its opening's keys before the opening's lease is read",
         %{url: url, b: b} do
      fixture = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), attach: false)
      Arca.ControlPlane.record(fixture.instance, :lost)
      assert Arca.ControlPlane.held?(b)

      assert {401, _lost} = attach(url, fixture, call_key: :crypto.strong_rand_bytes(32))
      assert {503, _lost} = attach(url, fixture)
    end

    # The suite's CYFR opened again: a callback made under its ended
    # opening's keys, naming that opening's member, is refused as a bad
    # MAC is, before its attempt is read; the opening that holds the
    # attempt then attaches it, untouched by the refused call.
    @tag :capture_log
    test "a callback of an ended opening of an open CYFR is refused before its attempt is read",
         %{url: url} do
      fixture = AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), attach: false)
      ended = %{fixture.instance | activation: Prima.Instance.new_activation()}
      before = %{fixture | instance: ended, member: Opus.Keys.member(ended)}
      keys = AttemptFixtures.attempt_keys(before)

      assert {401, _lost} = attach(url, before, call_key: keys.call, seal_key: keys.seal)
      assert {200, %{"ok" => _secrets}} = attach(url, fixture)
    end
  end

  defp attach(url, fixture, opts \\ []),
    do: call(url, fixture, "attach", %{"assignment" => fixture.assignment}, opts)

  defp push(url, fixture, text, opts \\ []) do
    event = Jason.encode!(%{"type" => "note", "text" => text})

    call(
      url,
      fixture,
      "push_deltas",
      %{"deltas" => [AttemptFixtures.delta(fixture, event)]},
      opts
    )
  end

  defp renew(url, fixture, opts \\ []),
    do:
      call(
        url,
        fixture,
        "renew",
        %{"attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]},
        opts
      )

  # A report of the exit of `fixture`'s runner, signed with the dispatch
  # key of the service it names, or of `:signer`.
  defp report(url, fixture, opts \\ []) do
    body =
      AttemptFixtures.body("runner_exited", %{
        "member" => fixture.member,
        "runner" => fixture.runner,
        "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
      })

    fields = %{
      service: fixture.service,
      boot: fixture.boot,
      ts: now(),
      nonce: "n_#{System.unique_integer([:positive])}"
    }

    {:ok, header} =
      WorkerAuth.report_header(dispatch_key(opts[:signer] || @service), fields, body)

    post(url, WorkerWire.host_route(:runner_exited), [header], body)
  end

  defp dispatch_key(service) do
    {:ok, worker_key} = Keys.locus_runtime_key(service)
    WorkerAuth.dispatch_key(worker_key)
  end

  defp claimed_by(fixture),
    do: Arca.Repo.get!(Arca.Schemas.ExecutionAttempt, fixture.attempt).claimed_by

  defp row(fixture), do: Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id)

  defp live_events do
    receive do
      %Cyfr.Bus.ExecutionEvent{} = event -> [Cyfr.Bus.ExecutionEvent.event(event) | live_events()]
    after
      200 -> []
    end
  end

  defp now, do: System.system_time(:millisecond)

  # A ref the test process is sent `{ref, :sent}` under each time a
  # listener connection has written a `413`, as the server's own telemetry
  # reports the bytes it sent.
  defp refusals_sent do
    ref = make_ref()
    handler = {__MODULE__, ref}
    send_event = [:thousand_island, :connection, :send]
    :ok = :telemetry.attach(handler, send_event, &__MODULE__.refusal_sent/4, {self(), ref})
    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  @doc false
  def refusal_sent(_event, %{data: data}, _metadata, {test, ref}) do
    if match?("HTTP/1.1 413 " <> _, IO.iodata_to_binary(data)), do: send(test, {ref, :sent})
  end

  describe "a call that passes" do
    test "reaches Host, which answers as it does in process", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service,
          vault: %{kind: "api_key", fields: %{"KEY" => "sk-fixture"}}
        )

      :ok = Opus.Events.subscribe(fixture.execution_id, fixture.ctx)

      assert {200, %{"ok" => %{"KEY" => "sk-fixture"}}} = attach(url, fixture)
      assert claimed_by(fixture) == fixture.runner

      assert {200, %{"ok" => %{} = renewals}} = renew(url, fixture)
      assert %{"lease_until" => _} = renewals[AttemptFixtures.wire(fixture, fixture.attempt)]

      assert {200, %{"ok" => [_reply]}} = push(url, fixture, "over the wire")
      assert [%{type: "emit", data: %{"text" => "over the wire"}}] = live_events()

      outcome = AttemptFixtures.outcome(fixture, "completed", %{"output" => %{"said" => "done"}})

      assert {200, %{"ok" => %{"said" => "done"}}} =
               call(url, fixture, "complete", %{"outcome" => outcome})

      assert {:ok, %{status: :completed}} = AttemptWaiter.await(fixture.pid, fixture.close)
    end

    @tag :capture_log
    test "a refusal Host answers is an answer, not a transport failure", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      other = AttemptFixtures.attempt_keys(fixture, %{service: "wrk_other"})

      # The boot is signed beside the service but is no key input: the
      # header verifies, and the row's boot is what refuses it, in Host. A
      # header naming another worker service, signed under that service's
      # key, verifies as that service's; the assignment's service refuses
      # it, in Host.
      assert {200, %{"error" => "lost"}} = attach(url, fixture, boot: "boot_other")

      assert {200, %{"error" => "lost"}} =
               attach(url, fixture,
                 service: "wrk_other",
                 call_key: other.call,
                 seal_key: other.seal
               )

      assert claimed_by(fixture) == nil
      assert {200, %{"ok" => _}} = attach(url, fixture)
    end

    # An admitted attached request's frames stream as a chunked answer
    # (`Opus.Host.AttachedFetchTest`, against a loopback upstream);
    # one refused before its admission is an ordinary sealed answer.
    @tag :capture_log
    test "an attached request refused before admission is one sealed answer naming its call id",
         %{url: url} do
      [vector] = Enum.filter(@vectors["calls"], &(&1["callback"] == "attached_fetch"))
      %{"args" => args} = Jason.decode!(vector["body"])

      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      assert {200, answer} = call(url, fixture, "attached_fetch", args)

      assert answer == %{
               "v" => 4,
               "error" => "guest_error",
               "type" => "connection_not_granted",
               "message" => Prima.Refusal.message(:connection_not_granted),
               "call_id" => args["call_id"]
             }

      assert row(fixture).status == "running"
    end

    # A host outside the edge's domains is refused by CYFR's pin, for its
    # domain, and recorded there once, as the domain refusal it is: no
    # runner records a pin's refusal again.
    test "a pin for a host outside the edge's domains is answered domain, recorded once as domain_blocked",
         %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: @service,
          authority: %{
            Prima.Authority.zero()
            | resources: %Prima.Authority.Blob.Edge{
                egress: %{
                  domains: ["api.example.test"],
                  methods: ["GET"],
                  schemes: ["https"],
                  private_ips: []
                }
              }
          }
        )

      assert {200, %{"v" => 4, "error" => "domain"}} =
               call(url, fixture, "egress_pin", %{
                 "url" => "https://outside.example.org/v1/items?token=sk-outside",
                 "purpose" => "fetch"
               })

      {:ok, rows} =
        Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), fixture.athanor_id), limit: 100)

      assert [row] = Enum.filter(rows, &(&1.entry_ref == fixture.entry_ref))
      assert row.event_type == "domain_blocked" and row.decision == "denied"
      assert row.decision_reason == "fetch: host outside.example.org is not in the egress domains"
      assert row(fixture).status == "running"
    end

    test "a report lapses the reporting service's attempts", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      assert {200, %{"ok" => true}} = report(url, fixture)

      assert {:error, {:uncertain, "Execution terminated: runner stopped without cleanup"}} =
               AttemptWaiter.await(fixture.pid, fixture.close)

      assert %{state: "lapsed"} =
               Arca.ExecutionAttempts.get(
                 Prima.Actor.in_athanor(instance(), fixture.athanor_id),
                 fixture.attempt
               )
    end
  end

  describe "refused by the header, before the body is read" do
    @tag :capture_log
    test "a wrong key, another service's key for this attempt, or a stale generation", %{
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      other = AttemptFixtures.attempt_keys(fixture, %{service: "wrk_other"})

      stale =
        AttemptFixtures.attempt_keys(fixture, %{generation: fixture.generation + 1})

      log =
        capture_log(fn ->
          assert {401, %{"error" => "lost"}} =
                   attach(url, fixture, call_key: :crypto.strong_rand_bytes(32))

          assert {401, %{"error" => "lost"}} = attach(url, fixture, call_key: fixture.keys.seal)

          assert {401, %{"error" => "lost"}} = attach(url, fixture, call_key: other.call)

          assert {401, %{"error" => "lost"}} =
                   attach(url, fixture,
                     generation: fixture.generation + 1,
                     call_key: stale.call
                   )

          assert {401, %{"error" => "lost"}} = attach(url, fixture, ts: now() - 60_000)
        end)

      assert log =~ "bad_mac"
      assert log =~ "generation_mismatch"
      assert log =~ "outside_window"
      assert claimed_by(fixture) == nil
      assert {200, %{"ok" => _}} = attach(url, fixture)
    end

    @tag :capture_log
    test "no header, or more than one", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      fields = fields(fixture, [])
      json = AttemptFixtures.body("attach", %{"assignment" => fixture.assignment})
      {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)
      path = WorkerWire.host_route(:attach)

      assert {401, %{"error" => "lost"}} = post(url, path, [], body)
      assert {401, %{"error" => "lost"}} = post(url, path, [header, header], body)
      assert claimed_by(fixture) == nil
    end

    @tag :capture_log
    test "a reused nonce on a call that is not idempotent; an idempotent one repeats", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      :ok = Opus.Events.subscribe(fixture.execution_id, fixture.ctx)

      nonce = "n_reused"
      delta = AttemptFixtures.delta(fixture, ~s({"type":"note","text":"once"}))

      assert {200, %{"ok" => [_reply]}} =
               call(url, fixture, "push_deltas", %{"deltas" => [delta]}, nonce: nonce)

      assert capture_log(fn ->
               assert {401, %{"error" => "lost"}} =
                        call(url, fixture, "push_deltas", %{"deltas" => [delta]}, nonce: nonce)
             end) =~ "presented before"

      assert [%{type: "emit", data: %{"text" => "once"}}] = live_events()

      assert {200, %{"ok" => %{}}} = renew(url, fixture, nonce: nonce)
      assert {200, %{"ok" => %{}}} = renew(url, fixture, nonce: nonce)
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a report signed by another worker service, or with the assign key", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      assert {401, %{"error" => "lost"}} = report(url, fixture, signer: "wrk_other")

      body =
        AttemptFixtures.body("runner_exited", %{
          "member" => fixture.member,
          "runner" => fixture.runner,
          "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
        })

      fields = %{service: @service, boot: fixture.boot, ts: now(), nonce: "n_forged"}
      {:ok, forged} = WorkerAuth.report_header(Keys.assign_key(), fields, body)

      assert {401, %{"error" => "lost"}} =
               post(url, WorkerWire.host_route(:runner_exited), [forged], body)

      assert %{state: "running"} =
               Arca.ExecutionAttempts.get(
                 Prima.Actor.in_athanor(instance(), fixture.athanor_id),
                 fixture.attempt
               )

      assert Process.alive?(fixture.pid)
      Attempt.refuse(fixture.pid, "not started")
    end

    @tag :capture_log
    test "a boot that does not hold the control plane refuses every route", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      :ok = Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)

      assert {503, %{"error" => "lost"}} = attach(url, fixture)
      assert {503, %{"error" => "unavailable"}} = report(url, fixture)

      assert claimed_by(fixture) == nil
      assert %{status: "running"} = row(fixture)

      assert %{state: "running"} =
               Arca.ExecutionAttempts.get(
                 Prima.Actor.in_athanor(instance(), fixture.athanor_id),
                 fixture.attempt
               )
    end
  end

  describe "the claim" do
    @tag :capture_log
    test "a call naming another runner than the attempt's claim is refused before its body is read",
         %{listener: listener, url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      port = HostListener.port(listener)
      assert claimed_by(fixture) == fixture.runner

      # The header verifies: the runner is signed, never a key input. The
      # row's claim refuses it, answered `lost` as `Host` answers it,
      # sealed for the call, on a closed connection with the body unread.
      for route <- [:renew, :storage, :push_deltas, :complete] do
        opts = [runner: "runner_elsewhere", ts: now(), nonce: "n_#{route}"]

        log =
          capture_log(fn ->
            assert {200, %{"connection" => "close"}, sealed} =
                     unread_post(port, WorkerWire.host_route(route), [live_header(fixture, opts)],
                       raw: true
                     )

            assert open_answer(fixture.keys.seal, fields(fixture, opts), sealed) ==
                     %{"v" => 4, "error" => "lost"}
          end)

        assert log =~ "refused lost: the attempt is not held by the runner the header names",
               Atom.to_string(route)
      end

      # The claiming runner's calls go on.
      assert {200, %{"ok" => %{} = renewals}} = renew(url, fixture)
      assert %{"lease_until" => _} = renewals[AttemptFixtures.wire(fixture, fixture.attempt)]
      assert claimed_by(fixture) == fixture.runner
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "attach is the claim: no call is taken before it, and the claiming runner's are after it",
         %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      assert {200, %{"error" => "lost"}} = renew(url, fixture)
      assert {200, %{"error" => "lost"}} = push(url, fixture, "too early")
      assert claimed_by(fixture) == nil

      assert {200, %{"ok" => _}} = attach(url, fixture)
      assert claimed_by(fixture) == fixture.runner
      assert {200, %{"ok" => [_reply]}} = push(url, fixture, "claimed")

      assert {200, %{"error" => "lost"}} =
               push(url, fixture, "another runner", runner: "runner_elsewhere")
    end

    @tag :capture_log
    test "a call on an attempt its runner's exit lapsed is answered ended before its body", %{
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      assert {200, %{"ok" => true}} = report(url, fixture)

      assert {:error, {:uncertain, "Execution terminated: runner stopped without cleanup"}} =
               AttemptWaiter.await(fixture.pid, fixture.close)

      assert {200, %{"v" => 4, "error" => "ended"}} == push(url, fixture, "after the lapse")
    end
  end

  describe "the refusal ended" do
    setup do
      Arca.Cache.init()

      test_path =
        Path.join(System.tmp_dir!(), "host_listener_ended_#{System.unique_integer([:positive])}")

      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
      ctx = Sanctum.TestContext.local(:api)

      on_exit(fn ->
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
        )

        File.rm_rf!(test_path)
      end)

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "ended-target", version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      Cyfr.Test.Sandbox.stop_work_on_exit()
      start_supervised!({ScriptedWorker, ref: "r:local.unscripted", script: []})
      {:ok, ctx: ctx}
    end

    @tag :capture_log
    test "a cancel that lands after the listener passed a child's fail is answered ended by its " <>
           "attempt, and a complete after the attempt stopped by the listener, before its body",
         %{ctx: ctx, listener: listener, url: url} do
      %{child: child} = admitted!(ctx)
      pid = Attempt.whereis(instance(), child.execution_id)
      watch = Process.monitor(pid)

      # The child's attempt is held, so the fail the listener passed waits in
      # it while the cancel ends the row.
      :ok = :sys.suspend(pid)
      opts = [ts: now(), nonce: "n_ended_fail"]
      outcome = AttemptFixtures.outcome(child, "failed", %{"error" => "late"})
      failing = Task.async(fn -> call(url, child, "fail", %{"outcome" => outcome}, opts) end)
      wait_until(fn -> waiting_call?(pid, "n_ended_fail") end)

      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, child.execution_id)
      :ok = :sys.resume(pid)

      assert Task.await(failing, 15_000) == {200, %{"v" => 4, "error" => "ended"}}
      assert_receive {:DOWN, ^watch, :process, ^pid, :normal}, 5_000

      ended = ended_row(child)
      assert %{status: "cancelled"} = ended.execution

      assert %{state: "cancelled", outcome: "cancelled", fence: fence, claimed_by: runner} =
               ended.attempt

      assert {fence, runner} == {child.fence, child.runner}

      port = HostListener.port(listener)

      log =
        capture_log(fn ->
          assert unread_answer(port, child, :complete, [], child.keys.seal) ==
                   %{"v" => 4, "error" => "ended"}
        end)

      assert log =~ "complete refused ended"
      assert ended_row(child) == ended
    end

    @tag :capture_log
    test "a child its parent's close ended is answered ended before the body once its attempt " <>
           "stopped; another runner, another fence and a renewal are lost",
         %{ctx: ctx, listener: listener} do
      %{parent: parent, child: child} = admitted!(ctx)
      pid = Attempt.whereis(instance(), child.execution_id)
      watch = Process.monitor(pid)

      outcome = AttemptFixtures.outcome(parent, "completed", %{"output" => %{"done" => true}})

      assert %{"ok" => %{"done" => true}} =
               AttemptFixtures.call(parent, "complete", %{"outcome" => outcome})

      # The parent's close stopped the child's attempt.
      assert_receive {:DOWN, ^watch, :process, ^pid, :normal}, 5_000

      ended = ended_row(child)
      assert %{status: "failed", error_message: "Parent execution ended"} = ended.execution

      assert %{state: "failed", outcome: "error", fence: fence, claimed_by: runner} =
               ended.attempt

      assert {fence, runner} == {child.fence, child.runner}

      port = HostListener.port(listener)
      refenced = AttemptFixtures.attempt_keys(child, %{fence: child.fence + 1})
      rowless = rowless(child)

      log =
        capture_log(fn ->
          for route <- [:fail, :complete] do
            assert unread_answer(port, child, route, [], child.keys.seal) ==
                     %{"v" => 4, "error" => "ended"},
                   Atom.to_string(route)
          end

          for {fixture, route, opts, seal_key} <- [
                {child, :fail, [runner: "runner_elsewhere"], child.keys.seal},
                {child, :complete, [runner: "runner_elsewhere"], child.keys.seal},
                {child, :complete, [fence: child.fence + 1, call_key: refenced.call],
                 refenced.seal},
                {rowless, :complete, [], rowless.keys.seal},
                {child, :renew, [], child.keys.seal}
              ] do
            assert unread_answer(port, fixture, route, opts, seal_key) ==
                     %{"v" => 4, "error" => "lost"},
                   inspect({fixture.attempt, route, opts})
          end
        end)

      assert log =~ "fail refused ended"
      assert log =~ "complete refused ended"
      assert log =~ "renew refused lost"
      assert ended_row(child) == ended
    end

    # Once past the listener's check, a call reaches `Opus.Host`, which
    # hands it to `Opus.Attempt.call/3`; with no process left for the
    # execution, the answer is read off the row the header names.
    @tag :capture_log
    test "a call that finds no attempt process is answered ended when its row ended under the " <>
           "caller's claim, else lost",
         %{ctx: ctx} do
      %{parent: parent, child: child} = admitted!(ctx)
      pid = Attempt.whereis(instance(), child.execution_id)
      watch = Process.monitor(pid)

      outcome = AttemptFixtures.outcome(parent, "completed", %{"output" => %{"done" => true}})

      assert %{"ok" => %{"done" => true}} =
               AttemptFixtures.call(parent, "complete", %{"outcome" => outcome})

      assert_receive {:DOWN, ^watch, :process, ^pid, :normal}, 5_000
      wait_until(fn -> Attempt.whereis(instance(), child.execution_id) == nil end)
      ended = ended_row(child)

      refenced = AttemptFixtures.attempt_keys(child, %{fence: child.fence + 1})
      rowless = rowless(child)
      late = %{"outcome" => AttemptFixtures.outcome(child, "completed", %{"output" => %{}})}

      assert AttemptFixtures.call(child, "complete", late) == %{"v" => 4, "error" => "ended"}

      for {fixture, opts} <- [
            {child, [runner: "runner_elsewhere"]},
            {child, [fence: child.fence + 1, call_key: refenced.call]},
            {rowless, []}
          ] do
        assert AttemptFixtures.call(fixture, "complete", late, opts) ==
                 %{"v" => 4, "error" => "lost"},
               inspect({fixture.attempt, opts})
      end

      assert ended_row(child) == ended
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # A caller's attempt, attached by its runner, whose edge reaches
  # `r:local.ended-target`, and the child it admitted for that runner
  # (`admit_child`): the child's attempt is claimed for the same runner
  # and handed to it, so nothing on CYFR waits for it.
  defp admitted!(ctx) do
    caller = "r:local.ended-caller"
    target = "r:local.ended-target"
    limits = Prima.Test.AuthorityFixtures.limits_map()

    {:ok, blob} =
      Prima.Authority.Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          caller => %{"limits" => limits, "edges" => %{"@ingress" => %{}, target => %{}}},
          target => %{"limits" => limits, "edges" => %{}}
        }
      })

    {:ok, authority} =
      Prima.Authority.root(
        %{
          profile_id: "prof-ended",
          consent_id: "consent-ended",
          source_ref: caller,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{caller => Prima.Digest.sha256("ended-caller")}
        },
        blob,
        ceiling: Prima.Test.AuthorityFixtures.ceiling()
      )

    parent =
      AttemptFixtures.attached!(
        ctx: ctx,
        authority: authority,
        entry_ref: caller <> ":1.0.0",
        worker: ScriptedWorker.endpoint(),
        reservation: true
      )

    assert %{"ok" => admitted} =
             AttemptFixtures.call(parent, "admit_child", %{
               "reference" => target <> ":1.0.0",
               "function" => "api#run",
               "args" => %{},
               "child_key" => "ck_ended_#{System.unique_integer([:positive])}"
             })

    %{parent: parent, child: Cyfr.Test.HostCaller.child(parent, admitted)}
  end

  # `fixture`'s execution named under an attempt no row holds, with the
  # keys CYFR derives for that attempt.
  defp rowless(fixture) do
    attempt = Prima.UUID7.generate_id("att")
    keys = AttemptFixtures.attempt_keys(fixture, %{attempt: attempt})
    %{fixture | attempt: attempt, keys: keys, call_key: keys.call}
  end

  # The execution row and the attempt row of `fixture`'s attempt.
  defp ended_row(fixture) do
    %{
      execution: Arca.Repo.get!(Arca.Schemas.Execution, fixture.execution_id),
      attempt: Arca.Repo.get!(Arca.Schemas.ExecutionAttempt, fixture.attempt)
    }
  end

  # Whether the host call presented under `nonce` waits in `pid`'s mailbox.
  defp waiting_call?(pid, nonce) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, {:call, %{nonce: ^nonce}, _op}}, &1))
  end

  # A call of `route` on `fixture`'s attempt, `opts` overriding its header
  # as `fields/2` takes them, over a body never sent: the answer the
  # listener gave without reading one, on a connection it closed, opened as
  # the `:answer` of the header's call under `seal_key`.
  defp unread_answer(port, fixture, route, opts, seal_key) do
    opts = Keyword.merge([ts: now(), nonce: "n_#{System.unique_integer([:positive])}"], opts)

    assert {200, %{"connection" => "close"}, sealed} =
             unread_post(port, WorkerWire.host_route(route), [live_header(fixture, opts)],
               raw: true
             )

    assert {:ok, json} = WorkerAuth.open_call(seal_key, :answer, fields(fixture, opts), sealed)
    Jason.decode!(json)
  end

  describe "the seal" do
    test "a call's body opens as the header's call, and its answer is sealed for it", %{
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service,
          vault: %{kind: "api_key", fields: %{"KEY" => "sk-fixture"}}
        )

      fields = fields(fixture, [])
      json = AttemptFixtures.body("attach", %{"assignment" => fixture.assignment})
      {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)

      assert {200, sealed} = post(url, WorkerWire.host_route(:attach), [header], body, raw: true)

      assert {:error, :unsealable} =
               WorkerAuth.open_call(fixture.keys.seal, :body, fields, sealed)

      assert {:ok, answer} = WorkerAuth.open_call(fixture.keys.seal, :answer, fields, sealed)
      assert %{"ok" => %{"KEY" => "sk-fixture"}} = Jason.decode!(answer)
      refute sealed =~ "sk-fixture"
      assert claimed_by(fixture) == fixture.runner
    end

    @tag :capture_log
    test "a body that does not open under the attempt's seal key is refused, and nothing of it is logged",
         %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      log =
        capture_log(fn ->
          assert {401, %{"error" => "lost"}} =
                   attach(url, fixture, seal_key: :crypto.strong_rand_bytes(32))

          assert {401, %{"error" => "lost"}} =
                   post(
                     url,
                     WorkerWire.host_route(:attach),
                     [AttemptFixtures.header(fixture, "not sealed at all")],
                     "not sealed at all"
                   )
        end)

      assert log =~ "does not open"
      refute log =~ fixture.assignment
      assert claimed_by(fixture) == nil
      assert {200, %{"ok" => _}} = attach(url, fixture)
    end

    @tag :capture_log
    test "a body sealed for another call than the header's is refused", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      other = fields(fixture, nonce: "n_other")

      assert {401, %{"error" => "lost"}} = attach(url, fixture, sealed_as: other)

      assert {401, %{"error" => "lost"}} =
               attach(url, fixture, sealed_as: %{other | runner: "r2"})

      assert claimed_by(fixture) == nil
    end
  end

  describe "refused by the body" do
    @tag :capture_log
    test "a body that is not the one the header names is refused, and nothing of it is logged", %{
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      :ok = Opus.Events.subscribe(fixture.execution_id, fixture.ctx)

      {:ok, tampered} =
        WorkerAuth.seal_call(
          fixture.keys.seal,
          :body,
          fields(fixture, []),
          AttemptFixtures.body("push_deltas", %{
            "deltas" => [AttemptFixtures.delta(fixture, ~s({"type":"note","text":"sk-canary"}))]
          })
        )

      log =
        capture_log(fn ->
          assert {401, %{"error" => "lost"}} = push(url, fixture, "signed", body: tampered)
        end)

      assert log =~ "not the header's"
      refute log =~ "sk-canary"
      assert live_events() == []
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a body over the bound is refused by its declared length, or as it streams past the bound",
         %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      :ok = Opus.Events.subscribe(fixture.execution_id, fixture.ctx)
      max = Prima.HostAPI.max_body_bytes()
      text = String.duplicate("x", max)

      json =
        AttemptFixtures.body("push_deltas", %{
          "deltas" => [
            AttemptFixtures.delta(fixture, Jason.encode!(%{"type" => "note", "text" => text}))
          ]
        })

      fields = fields(fixture, [])
      {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      assert byte_size(body) > max
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)
      path = WorkerWire.host_route(:push_deltas)

      assert {413, %{"error" => "lost"}} = post(url, path, [header], body)

      # A refused request's nonce was presented all the same; the streamed
      # repeat is a new call, sealed for it.
      fields = fields(fixture, [])
      {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)
      chunks = for <<chunk::binary-size(65_536) <- body>>, do: chunk

      rest =
        binary_part(
          body,
          byte_size(body) - rem(byte_size(body), 65_536),
          rem(byte_size(body), 65_536)
        )

      assert {413, %{"error" => "lost"}} =
               post(url, path, [header], Stream.concat(chunks, [rest]))

      assert live_events() == []
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a client still writing a body over the bound when it is refused reads the refusal",
         %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      :ok = Opus.Events.subscribe(fixture.execution_id, fixture.ctx)
      max = Prima.HostAPI.max_body_bytes()
      text = String.duplicate("x", max)
      refusals = refusals_sent()
      path = WorkerWire.host_route(:push_deltas)

      json =
        AttemptFixtures.body("push_deltas", %{
          "deltas" => [
            AttemptFixtures.delta(fixture, Jason.encode!(%{"type" => "note", "text" => text}))
          ]
        })

      # Each body is written whole before its answer is read, as
      # the Go runtime's host client writes one, and its rest only once the listener
      # has sent its refusal: by the declared length, after a first part of
      # the body none of which is read, and as the body streams past the
      # bound, after a first part that passes it.
      for {declared?, at} <- [{true, 65_536}, {false, max + 65_536}] do
        fields = fields(fixture, [])
        {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
        {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)
        <<first::binary-size(^at), later::binary>> = body

        later =
          Stream.flat_map([later], fn later ->
            assert_receive {^refusals, :sent}, 10_000
            [later]
          end)

        headers = if declared?, do: [{"content-length", "#{byte_size(body)}"}], else: []

        assert {413, %{"error" => "lost"}} =
                 post(url, path, [header], Stream.concat([first], later), headers: headers)
      end

      assert live_events() == []
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a body naming another operation than its route", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      outcome = AttemptFixtures.outcome(fixture, "completed", %{"output" => %{}})

      assert {400, %{"error" => "malformed"}} =
               call(url, fixture, "complete", %{"outcome" => outcome},
                 path: WorkerWire.host_route(:renew)
               )

      assert %{status: "running"} = row(fixture)
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a runner's call at another route whose sealed body is a batch of events", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      events = Jason.decode!(@vectors["events_report"]["body"])["args"]

      assert {400, %{"error" => "malformed"}} =
               call(url, fixture, "report_events", events, path: WorkerWire.host_route(:renew))

      assert %{status: "running"} = row(fixture)
    end

    @tag :capture_log
    test "a report at the runner_exited route whose body is a batch of events", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      {header, body} = events_report(@vectors["events_report"]["body"])

      assert {400, %{"error" => "malformed"}} =
               post(url, WorkerWire.host_route(:runner_exited), [header], body)

      assert %{status: "running"} = row(fixture)
    end
  end

  describe "the rest of a body over the bound" do
    # Each listener here is the test's own, its receive timeout configured
    # short. A client trickles what is left of its body after the refusal,
    # a piece every 20 ms, well inside the timeout, so no single receive
    # ever times out: a body of declared length whose requested read never
    # completes, and a chunked body of one-byte chunks, each of which
    # completes a receive. The drain ends at one timeout in all, counted
    # from the refusal, and the listener answers the next request.
    @tag :capture_log
    test "is dropped until one receive timeout of the listener in all, however it trickles" do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      # Two timeouts far enough apart that each closing time can only be
      # its own listener's.
      for timeout <- [200, 2_500] do
        {_server, port} = listener_timing_out_at(timeout)

        for shape <- [:declared, :chunked] do
          elapsed = trickled_until_closed(port, fixture, shape, timeout + 1_000)

          assert elapsed >= div(timeout, 2) and elapsed <= timeout + 1_000,
                 "#{shape} at #{timeout} ms closed after #{elapsed} ms"
        end

        assert {200, %{"v" => 4, "ok" => _renewed}} =
                 renew("http://127.0.0.1:#{port}", fixture)
      end
    end
  end

  describe "the shut at the drain's deadline" do
    @tag :capture_log
    test "ends with the connection's process, and nothing fires after it" do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      timeout = 1_000
      events = connection_events()
      {server, port} = listener_timing_out_at(timeout)
      declared = Prima.HostAPI.max_body_bytes() + 1
      fields = fields(fixture, [])

      {:ok, header} =
        WorkerAuth.host_call_header(fixture.call_key, fields, :binary.copy("x", declared))

      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
      {:ok, client_port} = :inet.port(client)

      assert_receive {^events, :start,
                      %{remote_port: ^client_port, telemetry_span_context: connection_span}},
                     5_000

      # A length over the bound, refused before the body is read; the drain
      # then waits for a body that never comes.
      :ok =
        :gen_tcp.send(client, [
          "POST ",
          WorkerWire.host_route(:push_deltas),
          " HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: #{declared}\r\n",
          @auth,
          ": ",
          header,
          "\r\n\r\n"
        ])

      assert {413, _answer} = read_answer(client, "")
      deadline = System.monotonic_time(:millisecond) + timeout
      {:ok, [connection]} = ThousandIsland.connection_pids(server)

      helper = shut_process(connection, deadline - div(timeout, 2))
      helper_watch = if helper, do: Process.monitor(helper)
      watch = Process.monitor(connection)
      Process.exit(connection, :kill)
      assert_receive {:DOWN, ^watch, :process, ^connection, :killed}, 5_000

      # Past the drain's deadline, no shut was made for the connection.
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      refute_receive {^events, :socket_shutdown, %{telemetry_span_context: ^connection_span}},
                     left + 500

      # It was the drain's own process, and it ended with the connection's.
      assert is_pid(helper), "no process of the drain's monitored the connection's"
      assert_receive {:DOWN, ^helper_watch, :process, ^helper, _reason}, 1_000
      :gen_tcp.close(client)
    end

    test "waits only for the time left to its one deadline" do
      socket = reporting_socket()
      now = System.monotonic_time(:millisecond)

      # Started past its deadline (a delayed schedule), the helper shuts at
      # once: its wait is what is left, never a fresh duration of its own.
      late = spawn(Opus.HostListener, :shut_at, [self(), socket, now - 1])
      assert_receive {:shut, :read}, 1_000
      late_watch = Process.monitor(late)
      assert_receive {:DOWN, ^late_watch, :process, ^late, _}, 1_000

      # Started with time left, it shuts when the deadline comes, not before.
      deadline = System.monotonic_time(:millisecond) + 150
      timely = spawn(Opus.HostListener, :shut_at, [self(), socket, deadline])
      assert_receive {:shut, :read}, 5_000
      assert System.monotonic_time(:millisecond) >= deadline
      timely_watch = Process.monitor(timely)
      assert_receive {:DOWN, ^timely_watch, :process, ^timely, _}, 1_000

      # Told to stop before its deadline, it shuts nothing and ends.
      stopped =
        spawn(Opus.HostListener, :shut_at, [
          self(),
          socket,
          System.monotonic_time(:millisecond) + 60_000
        ])

      stopped_watch = Process.monitor(stopped)
      send(stopped, :stop)
      assert_receive {:DOWN, ^stopped_watch, :process, ^stopped, _}, 1_000
      refute_received {:shut, _}
    end
  end

  describe "a route that is no host route" do
    test "is not found, whatever it carries", %{url: url} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          attach: false,
          service_id: @service
        )

      fields = fields(fixture, [])
      json = AttemptFixtures.body("attach", %{"assignment" => fixture.assignment})
      {:ok, body} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, body)

      assert {404, %{"error" => "not_found"}} = post(url, "/host/v1/nope", [header], body)

      assert {404, %{"error" => "not_found"}} =
               post(url, WorkerWire.worker_route(:start), [header], body)

      assert {404, %{"error" => "not_found"}} =
               post(url, WorkerWire.host_route(:attach), [header], body, method: :get)

      assert claimed_by(fixture) == nil
    end
  end

  describe "the drain" do
    # The Bandit server is started with the drain as its
    # `shutdown_timeout`: on shutdown it stops accepting and lets the
    # calls already open finish for that long.
    test "reaches the server's options as the supervisor names it", %{listener: listener} do
      drained =
        start_supervised!({HostListener, bind: {127, 0, 0, 1}, port: 0, drain_ms: 1_234},
          id: :drained
        )

      assert drain(listener) == 5_000
      assert drain(drained) == 1_234
    end
  end

  describe "the bind" do
    # The socket is bound to the address the supervisor names and to no
    # other. The test holds the port on 127.0.0.1 first, as any 127.0.0.1
    # listener on the host may hold the port a port-0 bind on another
    # loopback address is given: the listening socket's own address shows
    # the bind, the held socket answers 127.0.0.1, and 127.0.0.3, which no
    # test binds, refuses the port.
    @tag skip: @second_loopback_unavailable && "this host cannot bind 127.0.0.2"
    test "binds only the address the supervisor names" do
      {:ok, held} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, {_, port}} = :inet.sockname(held)

      bound =
        start_supervised!({HostListener, bind: @second_loopback, port: port, drain_ms: 5_000},
          id: :bound
        )

      assert listening_address(bound) == {@second_loopback, port}
      assert {404, _} = post("http://127.0.0.2:#{port}", "/nowhere", [], "", raw: true)

      assert {:error, :econnrefused} =
               :gen_tcp.connect({127, 0, 0, 3}, port, [:binary, active: false], 1_000)

      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
      assert {:ok, accepted} = :gen_tcp.accept(held, 1_000)
      :ok = :gen_tcp.close(accepted)
      :ok = :gen_tcp.close(client)
      :ok = :gen_tcp.close(held)

      # Still listening on its own address after the refusal.
      assert {:ok, socket} =
               :gen_tcp.connect(@second_loopback, port, [:binary, active: false], 1_000)

      :ok = :gen_tcp.close(socket)
      assert Process.alive?(bound)
    end
  end

  describe "the vectors of tests/fixtures/host_api.json" do
    @tag :capture_log
    test "every pre-body refusal is answered at its status, closed, with the body unread", %{
      listener: listener,
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      port = HostListener.port(listener)
      vectors = @vectors["pre_body_refusals"]

      assert Enum.map(vectors, & &1["name"]) ==
               ~w(unknown_version malformed outside_window bad_mac other_generation
                  other_member reused_nonce)

      for vector <- vectors do
        headers = pre_body_header(vector, fixture, url)

        log =
          capture_log(fn ->
            {status, response_headers, answer} =
              unread_post(port, WorkerWire.host_route(pre_body_route(vector)), headers)

            assert status == vector["status"], vector["name"]
            assert response_headers["connection"] == "close", vector["name"]

            # A peer at another version is told so; every other header is
            # refused as lost, its reason logged.
            name = if vector["error"] == "unknown_version", do: "unknown_version", else: "lost"
            assert answer == %{"v" => 4, "error" => name}, vector["name"]
          end)

        assert log =~ vector["error"], vector["name"]
      end

      assert claimed_by(fixture) == fixture.runner
      assert Process.alive?(fixture.pid)
    end

    @tag :capture_log
    test "a header failing two checks is refused by the earlier, before the body", %{
      listener: listener,
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      port = HostListener.port(listener)
      renew = WorkerWire.host_route(:renew)

      stale =
        AttemptFixtures.attempt_keys(fixture, %{generation: fixture.generation + 1})

      bad_key = :crypto.strong_rand_bytes(32)

      refused = fn path, headers, reason ->
        log = capture_log(fn -> send(self(), {:answer, unread_post(port, path, headers)}) end)
        assert_received {:answer, {_status, %{"connection" => "close"}, answer}}
        assert log =~ reason, reason
        answer
      end

      # The route before the plane, the plane before the header count.
      :ok = Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)

      assert %{"error" => "not_found"} = refused.("/host/v1/nope", [], "")

      assert %{"error" => "lost"} =
               refused.(renew, [], "no opening of this BEAM holds its lease")

      Arca.ControlPlane.record(instance(), :unclaimed)

      # The header count before its version, its version before its shape.
      assert %{"error" => "lost"} = refused.(renew, ["v2 x", "v2 x"], "2 x-cyfr-auth headers")

      assert %{"error" => "unknown_version"} =
               refused.(renew, ["v2 kind=call"], "unknown_version")

      # The window before the MAC, the MAC before the generation, the
      # generation before the member.
      assert %{"error" => "lost"} =
               refused.(
                 renew,
                 [live_header(fixture, ts: now() - 60_000, call_key: bad_key)],
                 "outside_window"
               )

      assert %{"error" => "lost"} =
               refused.(
                 renew,
                 [live_header(fixture, generation: fixture.generation + 1, call_key: bad_key)],
                 "bad_mac"
               )

      assert %{"error" => "lost"} =
               refused.(
                 renew,
                 [
                   live_header(fixture,
                     generation: fixture.generation + 1,
                     call_key: stale.call,
                     member: "cyfr@elsewhere#boot_other"
                   )
                 ],
                 "generation_mismatch"
               )

      # The member before the nonce: a call presented with a nonce already
      # seen, to another opening, is refused as misrouted.
      storage = WorkerWire.host_route(:storage)
      {header, body} = storage_call(fixture, nonce: "n_order")
      assert {200, _sealed} = post(url, storage, [header], body, raw: true)

      {misrouted, _body} =
        storage_call(fixture, nonce: "n_order", member: "cyfr@elsewhere#boot_other")

      assert %{"error" => "lost"} = refused.(storage, [misrouted], "member_mismatch")

      # The nonce before the body.
      assert %{"error" => "lost"} = refused.(storage, [header], "replayed")
    end

    @tag :capture_log
    test "every body refusal is answered once the body is opened, before its op is read", %{
      url: url
    } do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      vectors = @vectors["body_refusals"]

      assert Enum.map(vectors, & &1["error"]) ==
               ~w(unknown_version unknown_version unknown_version malformed malformed malformed
                  malformed malformed)

      for %{"name" => name, "body" => json, "error" => error} <- vectors do
        fields = fields(fixture, [])
        {:ok, sealed} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
        {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, sealed)

        assert {400, %{"v" => 4, "error" => ^error}} =
                 post(url, WorkerWire.host_route(:renew), [header], sealed),
               name
      end

      assert %{state: "running"} =
               Arca.ExecutionAttempts.get(
                 Prima.Actor.in_athanor(instance(), fixture.athanor_id),
                 fixture.attempt
               )

      assert Process.alive?(fixture.pid)
    end

    test "a call's answer and a report's carry the wire's version first", %{url: url} do
      fixture =
        AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), service_id: @service)

      fields = fields(fixture, [])

      json =
        WorkerWire.request_body(:renew, %{
          "attempts" => [AttemptFixtures.wire(fixture, fixture.attempt)]
        })
        |> Jason.encode!()

      {:ok, sealed} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
      {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, sealed)

      assert {200, raw} = post(url, WorkerWire.host_route(:renew), [header], sealed, raw: true)
      assert {:ok, answer} = WorkerAuth.open_call(fixture.keys.seal, :answer, fields, raw)
      assert String.starts_with?(answer, ~s({"v":4,"ok":))

      assert {200, %{"v" => 4, "ok" => true}} = report(url, fixture)
    end
  end

  describe "a report of a worker service's runner events" do
    setup do
      test = self()
      id = "host-listener-runner-events-#{System.unique_integer([:positive])}"
      events = Enum.map(@vectors["events_report"]["emitted"], &emitted_event/1)
      :ok = :telemetry.attach_many(id, events, &__MODULE__.forward_event/4, test)
      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    @tag :capture_log
    test "one signed batch of every roster event is emitted, each as the vector says; its replay is " <>
           "refused 401; one record off the roster, or another report's route, refuses it 400 " <>
           "whole",
         %{url: url} do
      report = @vectors["events_report"]
      {header, body} = events_report(report["body"])

      assert Enum.sort(Enum.map(report["emitted"], &emitted_event/1)) ==
               Enum.sort(
                 Enum.map(
                   Prima.RunnerControl.event_roster(),
                   &Opus.Host.RunnerEvents.event(&1.name)
                 )
               )

      assert {200, Jason.decode!(report["answer"])} ==
               post(url, WorkerWire.host_route(:report_events), [header], body)

      for emitted <- report["emitted"] do
        event = emitted_event(emitted)
        assert_receive {:runner_event, ^event, measurements, metadata}
        assert measurements == emitted_measurements(emitted)
        assert metadata == emitted_metadata(emitted)
      end

      # Never sent again: the same header and body is a replay.
      assert {401, %{"v" => 4, "error" => report["replay_error"]}} ==
               post(url, WorkerWire.host_route(:report_events), [header], body)

      off = report["off_roster"]
      {off_header, off_body} = events_report(off["body"])

      assert {400, %{"v" => 4, "error" => off["error"]}} ==
               post(url, WorkerWire.host_route(:report_events), [off_header], off_body)

      # The batch is read at its own route alone.
      other = report["other_route"]
      {other_header, other_body} = events_report(report["body"])
      route = WorkerWire.host_route(String.to_existing_atom(other["route"]))

      assert {400, %{"v" => 4, "error" => other["error"]}} ==
               post(url, route, [other_header], other_body)

      refute_received {:runner_event, _event, _measurements, _metadata}
    end

    @tag :capture_log
    test "a handler that raises on a record is detached, and no record of the batch is " <>
           "emitted twice, to it or to another",
         %{url: url} do
      report = @vectors["events_report"]
      [first, second | _rest] = Enum.map(report["emitted"], &emitted_event/1)
      test = self()
      id = "host-listener-raising-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(id, [first, second], &__MODULE__.raise_on/4, {test, second})

      on_exit(fn -> :telemetry.detach(id) end)

      {header, body} = events_report(report["body"])

      assert {200, Jason.decode!(report["answer"])} ==
               post(url, WorkerWire.host_route(:report_events), [header], body)

      # The raising handler heard the first record and the second, which it
      # raised on, and was detached; every record reached the other once.
      assert_receive {:raising_heard, ^first}
      assert_receive {:raising_heard, ^second}

      for emitted <- report["emitted"] do
        event = emitted_event(emitted)
        assert_receive {:runner_event, ^event, _measurements, _metadata}
        refute_received {:runner_event, ^event, _measurements, _metadata}
      end

      refute_received {:raising_heard, _event}

      # The batch is never emitted again: the same post is a replay.
      assert {401, %{"v" => 4, "error" => report["replay_error"]}} ==
               post(url, WorkerWire.host_route(:report_events), [header], body)

      refute_received {:runner_event, _event, _measurements, _metadata}
    end
  end

  @doc false
  def raise_on(event, _measurements, _metadata, {test, raise_at}) do
    send(test, {:raising_heard, event})
    if event == raise_at, do: raise("a handler that raises")
  end

  @doc false
  def forward_event(event, measurements, metadata, test),
    do: send(test, {:runner_event, event, measurements, metadata})

  # A report of events carrying `body`, signed with this service's
  # dispatch key under a fresh nonce: the vector's keys are not this
  # deployment's.
  defp events_report(body) do
    fields = %{
      service: @service,
      boot: "boot_#{System.unique_integer([:positive])}",
      ts: now(),
      nonce: "n_#{System.unique_integer([:positive])}"
    }

    {:ok, header} = WorkerAuth.report_header(dispatch_key(@service), fields, body)
    {header, body}
  end

  defp emitted_event(%{"event" => event}), do: Enum.map(event, &String.to_existing_atom/1)

  # The vector's system_time is nanoseconds since the epoch: this VM emits
  # it in its native unit.
  defp emitted_measurements(%{"measurements" => measurements}) do
    Map.new(measurements, fn
      {"system_time", ns} ->
        {:system_time, System.convert_time_unit(ns, :nanosecond, :native)}

      {name, value} ->
        {String.to_existing_atom(name), value}
    end)
  end

  defp emitted_metadata(%{"metadata" => metadata, "atoms" => atoms}) do
    Map.new(metadata, fn {name, value} ->
      {String.to_existing_atom(name),
       if(name in atoms, do: String.to_existing_atom(value), else: value)}
    end)
  end

  # The live header carrying the defect a pre-body vector names. A vector
  # whose header decides its refusal on its own (a version token, a shape,
  # a timestamp long past) is posted as it is; the rest are made against
  # the live attempt, whose keys and standing the vector's cannot be.
  defp pre_body_header(%{"error" => error, "header" => header}, _fixture, _url)
       when error in ~w(unknown_version malformed outside_window),
       do: [header]

  defp pre_body_header(%{"error" => "bad_mac"}, fixture, _url),
    do: [live_header(fixture, call_key: :crypto.strong_rand_bytes(32))]

  defp pre_body_header(%{"error" => "generation_mismatch"}, fixture, _url) do
    keys = AttemptFixtures.attempt_keys(fixture, %{generation: fixture.generation + 1})
    [live_header(fixture, generation: fixture.generation + 1, call_key: keys.call)]
  end

  defp pre_body_header(%{"error" => "member_mismatch"}, fixture, _url),
    do: [live_header(fixture, member: "cyfr@10.0.0.2#boot_01a09fee-6e8f-7091-a2b3-c4d5e6f70819")]

  # A storage call is never retried: its nonce, once presented, is replayed.
  defp pre_body_header(%{"error" => "replayed"}, fixture, url) do
    {header, body} = storage_call(fixture, [])
    assert {200, _sealed} = post(url, WorkerWire.host_route(:storage), [header], body, raw: true)
    [header]
  end

  defp pre_body_route(%{"error" => "replayed"}), do: :storage
  defp pre_body_route(_vector), do: :renew

  # A renew header for `fixture`, over a body never sent.
  defp live_header(fixture, opts) do
    {:ok, header} =
      WorkerAuth.host_call_header(
        Keyword.get(opts, :call_key, fixture.call_key),
        fields(fixture, opts),
        "a body never sent"
      )

    header
  end

  defp storage_call(fixture, opts) do
    fields = fields(fixture, opts)

    json =
      WorkerWire.request_body(:storage, %{"action" => "exists", "path" => "notes/a.txt"})
      |> Jason.encode!()

    {:ok, sealed} = WorkerAuth.seal_call(fixture.keys.seal, :body, fields, json)
    {:ok, header} = WorkerAuth.host_call_header(fixture.call_key, fields, sealed)
    {header, sealed}
  end

  # A request whose headers declare a body that is never sent: an answer
  # that arrives is one given without reading it. Answers the status, the
  # response headers and the decoded answer, once the listener has closed
  # the connection; a listener that kept it open to read the body fails
  # the read's deadline.
  defp unread_post(port, path, auth_headers, opts \\ []) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)

    request = [
      "POST ",
      path,
      " HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\n",
      "content-length: 1024\r\n",
      Enum.map(auth_headers, &[@auth, ": ", &1, "\r\n"]),
      "\r\n"
    ]

    :ok = :gen_tcp.send(socket, request)
    {:ok, response} = read_until_closed(socket, "")
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> status_line | header_lines] = String.split(head, "\r\n")
    {status, _reason} = Integer.parse(status_line)

    headers =
      Map.new(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    {status, headers, if(Keyword.get(opts, :raw, false), do: body, else: Jason.decode!(body))}
  end

  defp read_until_closed(socket, read) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, more} -> read_until_closed(socket, read <> more)
      {:error, :closed} -> {:ok, read}
      {:error, :timeout} -> {:still_open, read}
    end
  end

  # A listener of the test's own, its receive timeout `timeout` ms, and the
  # port it is bound to.
  defp listener_timing_out_at(timeout) do
    server =
      start_supervised!(
        {Bandit,
         plug: {HostListener, %{nonces: HostListener.Nonces.new()}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [read_timeout: timeout]},
        id: {:receive_timeout, timeout}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {server, port}
  end

  # A push_deltas call over the bound whose header verifies, refused, then
  # trickled until the listener closes the connection: the milliseconds
  # from the refusal's arrival to the close, which must come within
  # `within_ms`. `:declared` declares a length over the bound, refused
  # before any of the body is read, and trickles one byte at a time;
  # `:chunked` sends a chunk past the bound, refused as it is read, then
  # one-byte chunks.
  defp trickled_until_closed(port, fixture, shape, within_ms) do
    max = Prima.HostAPI.max_body_bytes()
    declared = max + 65_536
    fields = fields(fixture, [])

    {:ok, header} =
      WorkerAuth.host_call_header(fixture.call_key, fields, :binary.copy("x", declared))

    options = [:binary, active: false, show_econnreset: true]
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, options, 5_000)

    {framing, first, piece} =
      case shape do
        :declared ->
          {"content-length: #{declared}\r\n", "", "x"}

        :chunked ->
          {"transfer-encoding: chunked\r\n",
           [Integer.to_string(max + 1, 16), "\r\n", :binary.copy("x", max + 1), "\r\n"],
           "1\r\nx\r\n"}
      end

    :ok =
      :gen_tcp.send(socket, [
        "POST ",
        WorkerWire.host_route(:push_deltas),
        " HTTP/1.1\r\nhost: 127.0.0.1\r\n",
        framing,
        @auth,
        ": ",
        header,
        "\r\n\r\n",
        first
      ])

    {status, answer} = read_answer(socket, "")
    assert {status, Jason.decode!(answer)} == {413, %{"error" => "lost", "v" => 4}}
    refused_at = System.monotonic_time(:millisecond)
    trickler = spawn_link(fn -> trickle(socket, piece) end)
    watch = Process.monitor(trickler)

    try do
      case :gen_tcp.recv(socket, 0, within_ms) do
        {:error, reason} when reason in [:closed, :econnreset] ->
          System.monotonic_time(:millisecond) - refused_at

        other ->
          flunk(
            "#{shape}: the connection was still open #{within_ms} ms after the refusal: " <>
              inspect(other)
          )
      end
    after
      send(trickler, :stop)
      assert_receive {:DOWN, ^watch, :process, ^trickler, _reason}, 5_000
      :gen_tcp.close(socket)
    end
  end

  # A ref the test process is sent `{ref, :start | :socket_shutdown, span}`
  # under as a listener connection starts, with its span the remote port
  # the connection is from, and each time its socket is shut, as the
  # server's telemetry reports them.
  defp connection_events do
    ref = make_ref()
    handler = {__MODULE__, ref}

    events = [
      [:thousand_island, :connection, :start],
      [:thousand_island, :connection, :socket_shutdown]
    ]

    :ok = :telemetry.attach_many(handler, events, &__MODULE__.connection_event/4, {self(), ref})
    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  @doc false
  def connection_event(event, _measurements, metadata, {test, ref}),
    do: send(test, {ref, List.last(event), metadata})

  # The process the drain started to shut `connection`'s socket at its
  # deadline, found among those monitoring it before `until`, or nil.
  defp reporting_socket do
    %ThousandIsland.Socket{
      socket: self(),
      transport_module: __MODULE__.ShutReporter,
      read_timeout: 1_000,
      handshake_timeout: 1_000,
      peername: {{127, 0, 0, 1}, 0},
      silent_terminate_on_error: false,
      span:
        ThousandIsland.Telemetry.start_span(:connection, %{}, %{handler: __MODULE__.ShutReporter})
    }
  end

  defp shut_process(connection, until) do
    shut =
      for pid <- Process.info(connection, :monitored_by) |> elem(1),
          is_pid(pid),
          Process.info(pid, :initial_call) == {:initial_call, {HostListener, :shut_at, 3}},
          do: pid

    cond do
      shut != [] ->
        hd(shut)

      System.monotonic_time(:millisecond) < until ->
        receive do
        after
          10 -> shut_process(connection, until)
        end

      true ->
        nil
    end
  end

  # One piece every 20 ms until told to stop or the connection refuses it.
  defp trickle(socket, piece) do
    receive do
      :stop -> :ok
    after
      20 ->
        case :gen_tcp.send(socket, piece) do
          :ok -> trickle(socket, piece)
          {:error, _closed} -> :ok
        end
    end
  end

  # An answer read to its length on a connection left open: its status and
  # its body.
  defp read_answer(socket, read) do
    with [head, rest] <- String.split(read, "\r\n\r\n", parts: 2),
         ["HTTP/1.1 " <> status_line | lines] <- String.split(head, "\r\n"),
         [length] <-
           for("content-length: " <> length <- Enum.map(lines, &String.downcase/1), do: length),
         length = String.to_integer(length),
         true <- byte_size(rest) >= length do
      {status, _reason} = Integer.parse(status_line)
      {status, binary_part(rest, 0, length)}
    else
      _incomplete ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 10_000)
        read_answer(socket, read <> more)
    end
  end

  # The address and port the listener's socket reports as its own
  # (`:inet.sockname/1` on the listening socket, as ThousandIsland reads
  # it once the socket listens).
  defp listening_address(listener) do
    {:server, bandit, _type, _modules} =
      listener |> Supervisor.which_children() |> List.keyfind(:server, 0)

    {:ok, address} = ThousandIsland.listener_info(bandit)
    address
  end

  defp drain(listener) do
    {:ok, %{start: {Bandit, :start_link, [options]}}} =
      :supervisor.get_childspec(listener, :server)

    options |> Keyword.fetch!(:thousand_island_options) |> Keyword.fetch!(:shutdown_timeout)
  end
end
