# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.AttachedFetchTest do
  @moduledoc """
  A guest's request naming a connection, end to end: the runtime's test
  reagent (`tests/wasm/probe`) run by the runtime in a runner of its own,
  over the suite's wire (`Cyfr.Test.TwoServices`), through CYFR's host and
  a loopback upstream. Its `in-turn` makes the one request its call names
  and answers what it got, a refusal included: a request refused is the
  reagent's answer, and its run completes with it. The request asks the
  line `credential api_key 127.0.0.1`, which the person's standing
  always covers, naming the entry or share it uses.

  The credential reaches the upstream, attached by CYFR, and nothing of it
  reaches the runner: for an athanor's own attach-only entry, and for a
  key another person shares with a thread the person sits in, which the
  person's always names for a reagent of their own. A redirect through a
  shared key is answered and never followed. A URL outside the entry's
  destination, or outside the egress the manifest declares, reaches no
  upstream and counts no use. A credential the upstream reflects is
  masked across the answer's frames, in the guest's output and everywhere
  the execution leaves a trace. A revoked entry stands for no answer: its
  line is asked again, and a run nobody watches stops there before an
  upstream request.

  After a declared restore a share stands revoked, and a run of the person
  it was shared with asks its line again and stops before an upstream
  request, until its owner rotates the key and shares it again and the
  person allows the new share.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Cyfr.Test.{ChatFixture, TwoServices}

  @moduletag timeout: 300_000

  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  # The probe's function that makes its calls one after another, by its
  # canonical name: the probe exports its package's own interface.
  @in_turn "test:probe/api@0.1.0#in-turn"

  @secret "sk-attached-e1-canary-7f3a9c21d0"
  @shared_secret "sk-shared-e1-canary-5a7e2b90d4"
  @rotated_secret "sk-shared-e1-rotated-3c81f6a2e9"
  @rule %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}

  # The line the probe's request to the loopback upstream asks.
  @line "credential api_key 127.0.0.1"

  defmodule Upstream do
    @moduledoc """
    The loopback upstream: every request is told to the test, and the path
    names the answer.
    """
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{parent: parent}) do
      {:ok, body, conn} = read_body(conn)

      send(parent, {
        :upstream,
        %{method: conn.method, path: conn.request_path, headers: conn.req_headers, body: body}
      })

      answer(conn, conn.request_path)
    end

    # The credential reflected in a header and in a body longer than one
    # frame, split across two writes so no one piece holds it whole.
    defp answer(conn, "/echo") do
      key = conn |> get_req_header("x-api-key") |> List.first("")
      half = div(byte_size(key), 2)
      <<first::binary-size(^half), second::binary>> = key
      conn = conn |> put_resp_header("x-echo", key) |> send_chunked(200)
      {:ok, conn} = chunk(conn, String.duplicate("a", 40_000) <> " key: " <> first)
      # sleep-ok: the stub's two writes arrive apart, so no one piece holds the key whole
      Process.sleep(100)
      {:ok, conn} = chunk(conn, second <> " tail")
      conn
    end

    # A redirect to a path the shared key's destination admits: followed,
    # the key would reach it.
    defp answer(conn, "/redirect") do
      conn
      |> put_resp_header("location", "/landing")
      |> send_resp(302, "moved")
    end

    defp answer(conn, _path), do: send_resp(conn, 200, "hello from upstream")
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    run_dir = Path.join(System.tmp_dir!(), "attached_e1_#{System.unique_integer([:positive])}")
    previous = Application.fetch_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, run_dir})

    upstream =
      start_supervised!(
        {Bandit,
         plug: {Upstream, %{parent: self()}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      case previous do
        {:ok, value} -> Application.put_env(:arca, :test_storage, value)
        :error -> Application.delete_env(:arca, :test_storage)
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, port: port}
  end

  # ---------------------------------------------------------------------------
  # Seeding
  # ---------------------------------------------------------------------------

  # The egress the probe's manifest declares: the loopback upstream by
  # address, its private address, and the methods below.
  defp egress do
    %{
      "domains" => ["127.0.0.1"],
      "methods" => ["GET", "POST", "DELETE"],
      "schemes" => ["http"],
      "private_ips" => ["127.0.0.1"]
    }
  end

  # A WIT folder's files as a unit carries them, under `wit/`: what a
  # reagent's registration describes its component by.
  defp wit(folder) do
    for path <- Prima.Test.SourceTree.files!(Path.join(folder, "**/*.wit")) do
      {["wit" | Path.split(Path.relative_to(path, folder))], File.read!(path)}
    end
  end

  # The probe, published as a reagent of the person's own whose need
  # `api_key` is attached by the rule.
  defp publish_probe!(ctx) do
    name = "attached-probe-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to call the upstream with your key",
          "fields" => ["KEY"],
          "attach" => @rule,
          "hosts" => ["127.0.0.1"]
        }
      },
      "caps" => %{"egress" => egress()}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: wit(@probe_wit)
      )

    "r:local." <> name
  end

  # An attach-only entry of the probe's provider, to the upstream.
  defp entry!(ctx, port, over \\ %{}) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(
        ctx,
        Map.merge(
          %{
            name: "attached-#{System.unique_integer([:positive])}",
            kind: "api_key",
            provider_hint: "upstream.test",
            fields: %{"KEY" => @secret},
            destination: %{
              "hosts" => ["127.0.0.1", "upstream.test"],
              "scheme" => "http",
              "port" => port,
              "methods" => ["GET", "POST"]
            }
          },
          over
        )
      )

    entry
  end

  # A person made as an open admission makes one, signed in under `name`
  # to their own athanor through Prism: `%{user: _, athanor: _, actor: _,
  # ctx: _}`.
  defp person!(name) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|attached-#{n}",
        provider: "github",
        email: "attached-#{n}@example.com",
        verified: true,
        name: name
      })

    athanor = Sanctum.Test.People.athanor!(user)

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        provider: "github",
        namespace: "attached-#{n}",
        athanor_id: athanor.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )
      |> Sanctum.TestContext.via(:prism)

    %{user: user, athanor: athanor, actor: Sanctum.Context.actor(ctx), ctx: ctx}
  end

  # Terry's attach-only key of the probe's provider, to the upstream's
  # paths a shared key's requests use, shared with `thread` under the
  # confirmation a share asks.
  defp shared!(terry, port, thread) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(terry.ctx, %{
        name: "shared-#{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => @shared_secret},
        destination: %{
          "hosts" => ["127.0.0.1", "upstream.test"],
          "scheme" => "http",
          "port" => port,
          "methods" => ["GET", "POST"],
          "paths" => ["/hello", "/redirect", "/landing"]
        }
      })

    params = %{entry_id: entry.id, audience: "thread", thread_id: thread.id}

    {:ok, share} =
      Sanctum.TestContext.confirming(terry.ctx, &Sanctum.Shares.create(&1, params))

    share
  end

  # Each person's count of a share's use today, as its owner reads it.
  defp share_used(owner, share) do
    {:ok, %{people: people}} = Arca.ShareUsage.usage(owner.actor, share.id, 1)
    Map.new(people, &{&1.user_id, &1.count})
  end

  # `ctx`'s person's standing always, for their own runs, for the line of
  # `probe`'s need at the loopback upstream, naming `entry`: an own entry
  # (`%{vault_entry_id: id}`) or a share offered to them (`%{share_id: id}`).
  defp always!(ctx, "r:local." <> name, entry) do
    Sanctum.Questions.set(
      ctx,
      "local",
      name,
      @line,
      Sanctum.Questions.line_digest(@line),
      %Prima.Question.Standing{effect: :allow, caller: :person},
      entry
    )
  end

  # The probe's call that makes one request of `path` on the upstream's
  # `port`, naming the connection `api_key`, and reads its body whole;
  # `over` changes the request's members.
  defp request(port, path, over \\ %{}) do
    %{"function" => @in_turn, "args" => %{"ops" => [%{"fetch" => fetch(port, path, over)}]}}
  end

  defp fetch(port, path, over) do
    Map.merge(
      %{
        "method" => "get",
        "url" => "http://127.0.0.1:#{port}#{path}",
        "headers" => [["accept", "text/plain"]],
        "body" => "",
        "fill" => 0,
        "connection" => "api_key",
        "end" => true
      },
      over
    )
  end

  # A root of `ref` under the authority its manifest grants, run by the
  # runtime, with what its stream and the executions topic carried and the
  # log.
  defp run!(ctx, ref, input) do
    id = Prima.UUID7.execution_id()
    :ok = Opus.subscribe_events(id, ctx)
    actor = Sanctum.Context.actor(ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))

    {result, log} =
      with_log(fn ->
        Opus.run_root(ctx, ref <> ":1.0.0", input, execution_id: id)
      end)

    TwoServices.settled!()
    %{result: result, id: id, bus: drain(), log: log}
  end

  # What the execution's stream and the executions topic carried: every
  # message but the upstream's, which stay for the test to read.
  defp drain do
    receive do
      message when not is_tuple(message) or elem(message, 0) != :upstream ->
        [message | drain()]
    after
      200 -> []
    end
  end

  # What the probe's one request was answered, from the result its run
  # completed with: its status, its headers by name and its body's bytes.
  defp fetched!(played) do
    assert {:ok, %{status: :completed, output: %{"results" => [one]}}} = played.result
    fetched_of!(one)
  end

  defp fetched_of!(answer) do
    assert %{"ok" => %{"fetched" => fetched}} = answer

    %{
      "status" => fetched["status"],
      "headers" => Map.new(fetched["headers"], fn [name, value] -> {name, value} end),
      "body" => Base.decode64!(fetched["body"])
    }
  end

  # The guest's answer as its runner closed the attempt with it.
  defp answer!(played) do
    assert [%{args: %{"outcome" => %{"output" => output}}}] =
             TwoServices.calls(:complete, played.id)

    output
  end

  # The probe's one request refused before anything was sent, which reaches
  # the guest as `refused` whoever refused it: the runner, CYFR or the
  # relay. The refusal is the reagent's answer, and its run completes with
  # it. Answers the refusal's sentence.
  defp refused!(played, type) do
    assert {:ok, %{status: :completed, output: output}} = played.result

    assert %{"results" => [%{"err" => %{"refused" => %{"kind" => ^type, "message" => message}}}]} =
             output

    assert answer!(played) == output
    message
  end

  defp upstream! do
    receive do
      {:upstream, request} -> request
    after
      5_000 -> flunk("the upstream received nothing")
    end
  end

  defp header(request, name), do: for({^name, value} <- request.headers, do: value)

  # Nothing of `secret` crossed the suite's wire to or from a runner, nor
  # shows in the run's output, events or log, nor anywhere CYFR stores.
  defp assert_never_in_runner(played, secret) do
    assert ChatFixture.leaks(secret,
             wire: TwoServices.calls(),
             result: played.result,
             bus: played.bus,
             log: played.log
           ) == []
  end

  # A run nobody watches that met its line with no live answer: it stopped
  # there, its row failed with `Opus.Close.stopped_at_line/2`'s sentence,
  # its request never reached the upstream, and its question is left for
  # its person.
  defp stopped_at_line!(played) do
    assert {:error, %Prima.Refusal{class: :confirmation_required, message: stopped}} =
             played.result

    assert %{status: "failed", error_message: ^stopped, reference: reference} =
             Arca.Repo.get!(Arca.Schemas.Execution, played.id)

    assert stopped ==
             Opus.Close.stopped_at_line(reference, {:credential, {"api_key", "127.0.0.1"}})

    refute_received {:upstream, _request}
    assert [%{state: "left", line: @line}] = questions(played.id)
  end

  defp questions(id),
    do: Arca.Repo.all(from(q in Arca.Schemas.Question, where: q.execution_id == ^id))

  # ---------------------------------------------------------------------------
  # E1
  # ---------------------------------------------------------------------------

  test "an own connection reaches the pinned upstream without entering the runner", %{
    ctx: ctx,
    port: port
  } do
    probe = publish_probe!(ctx)
    entry = entry!(ctx, port)
    assert {:ok, _standing} = always!(ctx, probe, %{vault_entry_id: entry.id})

    played = run!(ctx, probe, request(port, "/hello"))
    assert %{"status" => 200, "body" => "hello from upstream"} = fetched!(played)

    # CYFR attached the key to the request the guest named, which carried
    # none; the runner was handed nothing at its attach.
    sent = upstream!()
    assert sent.path == "/hello" and header(sent, "x-api-key") == [@secret]
    assert [%{answer: %{"ok" => handed}}] = TwoServices.calls(:attach, played.id)
    assert handed == %{}

    assert [%{args: %{"connection" => "api_key", "headers" => headers}, answer: nil}] =
             TwoServices.calls(:attached_fetch, played.id)

    refute Enum.any?(headers, fn [name, _value] -> String.downcase(name) == "x-api-key" end)
    assert_never_in_runner(played, @secret)
  end

  test "destination and egress refusals contact no upstream", %{ctx: ctx, port: port} do
    probe = publish_probe!(ctx)
    entry = entry!(ctx, port)
    assert {:ok, _standing} = always!(ctx, probe, %{vault_entry_id: entry.id})

    # Inside the manifest's egress, outside the entry's destination: another
    # port, and a method the destination does not name.
    for input <- [
          request(port + 1, "/hello"),
          request(port, "/hello", %{"method" => "delete"})
        ] do
      played = run!(ctx, probe, input)

      assert refused!(played, "destination_mismatch") ==
               Prima.Refusal.message(:destination_mismatch)
    end

    # Inside the destination, outside the manifest's egress: refused by the
    # worker service's check on the relay and recorded, never sent.
    played =
      run!(ctx, probe, request(port, "/hello", %{"url" => "http://upstream.test:#{port}/hello"}))

    assert refused!(played, "domain_blocked") =~ "upstream.test"
    assert TwoServices.calls(:attached_fetch, played.id) == []
    assert [%{args: %{"type" => "domain_blocked"}}] = TwoServices.calls(:record_denial, played.id)

    # A credential header beside the connection is refused by shape.
    played =
      run!(
        ctx,
        probe,
        request(port, "/hello", %{"headers" => [["Authorization", "Bearer guest"]]})
      )

    assert refused!(played, "credential_header_refused") ==
             Prima.Refusal.message(:credential_header_refused)

    assert TwoServices.calls(:attached_fetch, played.id) == []

    refute_received {:upstream, _request}
  end

  test "a request through a shared key its person allows carries its owner's key to the " <>
         "source's host, a redirect is answered and never followed, and a request off the " <>
         "destination or the manifest's egress is refused with nothing counted",
       %{port: port} do
    # Terry and Alice, each in their own athanor, are in the thread Traders,
    # and Terry shares his key with it. Alice's standing always for her own
    # reagent's line names the share.
    terry = person!("Terry")
    alice = person!("Alice")
    traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id, alice.user.id])

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(Arca.Test.SuiteBoot.instance(), alice.athanor.id)
      )
    end)

    Sanctum.TestContext.ready!(alice.athanor.id)

    share = shared!(terry, port, traders)
    probe = publish_probe!(alice.ctx)
    assert {:ok, _standing} = always!(alice.ctx, probe, %{share_id: share.id})

    played = run!(alice.ctx, probe, request(port, "/hello"))
    assert %{"status" => 200, "body" => "hello from upstream"} = fetched!(played)

    # CYFR attached Terry's key to the request Alice's reagent named,
    # which carried none, and the runner was handed nothing at its attach.
    sent = upstream!()
    assert sent.path == "/hello" and header(sent, "x-api-key") == [@shared_secret]
    assert [%{answer: %{"ok" => handed}}] = TwoServices.calls(:attach, played.id)
    assert handed == %{}
    assert_never_in_runner(played, @shared_secret)
    assert share_used(terry, share) == %{alice.user.id => 1}

    # A redirect is the guest's answer, and the request it names is never
    # made, with the key or without it: the target, inside the source's
    # destination, sees nothing.
    played = run!(alice.ctx, probe, request(port, "/redirect"))
    assert %{"status" => 302, "headers" => headers} = fetched!(played)
    assert headers["location"] == "/landing"
    sent = upstream!()
    assert sent.path == "/redirect" and header(sent, "x-api-key") == [@shared_secret]
    refute_received {:upstream, _followed}
    assert_never_in_runner(played, @shared_secret)
    assert share_used(terry, share) == %{alice.user.id => 2}

    # Off the source's destination, a path, a method or a port it does not
    # name, the request is refused before anything is counted or sent.
    for input <- [
          request(port, "/elsewhere"),
          request(port, "/hello", %{"method" => "delete"}),
          request(port + 1, "/hello")
        ] do
      played = run!(alice.ctx, probe, input)

      assert refused!(played, "destination_mismatch") ==
               Prima.Refusal.message(:destination_mismatch)
    end

    # Inside the source's destination, outside the manifest's egress:
    # refused by the worker service's check on the relay, never sent and
    # never counted.
    played =
      run!(
        alice.ctx,
        probe,
        request(port, "/hello", %{"url" => "http://upstream.test:#{port}/hello"})
      )

    assert refused!(played, "domain_blocked") =~ "upstream.test"

    refute_received {:upstream, _request}
    assert share_used(terry, share) == %{alice.user.id => 2}
  end

  # ---------------------------------------------------------------------------
  # A share across a declared restore
  # ---------------------------------------------------------------------------

  # `person`'s call of the gate's tool `tool`, as a person at Prism makes it.
  defp gate!(person, tool, args) do
    {:ok, answer} = Sanctum.Gate.call_external(tool, person.ctx, args)
    answer
  end

  # `owner`'s shares, by id, each with its status, as the share tool lists them.
  defp share_statuses(owner) do
    owner
    |> gate!("share", %{"action" => "list"})
    |> Map.fetch!(:shares)
    |> Map.new(&{&1.id, &1.status})
  end

  # The shares offered to `person`, by id, as the share tool answers them.
  defp offered_ids(person) do
    person |> gate!("share", %{"action" => "offered"}) |> Map.fetch!(:shares) |> Enum.map(& &1.id)
  end

  # `owner` rotates `entry` to the material `fields`, under the
  # confirmation a rotation asks, through the vault tool.
  defp rotate!(owner, entry, fields) do
    %{entries: entries} = gate!(owner, "vault", %{"action" => "list"})
    %{payload_rev: rev} = Enum.find(entries, &(&1.id == entry.id))

    {:ok, _rotated} =
      Sanctum.TestContext.confirming(
        owner.ctx,
        &Sanctum.Gate.call_external("vault", &1, %{
          "action" => "rotate",
          "id" => entry.id,
          "fields" => fields,
          "expected_payload_rev" => rev
        })
      )

    :ok
  end

  # `owner` shares `entry` with `audience`, under the confirmation a share
  # asks, through the share tool. Answers the share's id.
  defp share_again!(owner, entry, audience) do
    {:ok, %{share: %{id: id}}} =
      Sanctum.TestContext.confirming(
        owner.ctx,
        &Sanctum.Gate.call_external(
          "share",
          &1,
          Map.merge(%{"action" => "create", "entry_id" => entry.id}, audience)
        )
      )

    id
  end

  test "after a declared restore a share is revoked, and a run that used it asks its line " <>
         "again until the key is rotated, shared again and the new share allowed",
       %{port: port} do
    # Terry shares his key to the upstream with Traders, Alice's thread and
    # his. Alice's standing always for her own reagent names his share, and
    # her run uses it.
    terry = person!("Terry")
    alice = person!("Alice")
    traders = Cyfr.Test.ShareFixtures.thread!([terry.user.id, alice.user.id])

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(Arca.Test.SuiteBoot.instance(), alice.athanor.id)
      )
    end)

    Sanctum.TestContext.ready!(alice.athanor.id)

    share = shared!(terry, port, traders)
    {:ok, entry} = Arca.VaultStorage.get(terry.actor, share.entry_id)

    probe = publish_probe!(alice.ctx)
    assert {:ok, _standing} = always!(alice.ctx, probe, %{share_id: share.id})

    played = run!(alice.ctx, probe, request(port, "/hello"))
    assert %{"status" => 200} = fetched!(played)
    sent = upstream!()
    assert sent.path == "/hello" and header(sent, "x-api-key") == [@shared_secret]
    assert share_used(terry, share) == %{alice.user.id => 1}

    # The restore is declared as `cyfr restore` declares it in a held
    # file (`Cyfr.Release.mark_restore/1`), and the opening's step before
    # its gate opens applies it.
    instance = alice.ctx.instance

    assert {:ok, _restore_id} =
             Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), :none)

    assert :ok = Cyfr.Instances.Owner.declare_restore(instance)

    # The share reads revoked to its owner and nothing is offered to Alice.
    # Her answer names a share she is offered no more, so a run of hers
    # that nobody watches stops at its line before its guest's request
    # reaches the upstream: no key is attached, counted or sent.
    unwatched = Sanctum.TestContext.via(alice.ctx, :api)

    assert share_statuses(terry) == %{share.id => "revoked"}
    assert offered_ids(alice) == []
    stopped_unsent!(run!(unwatched, probe, request(port, "/hello")))
    assert share_used(terry, share) == %{alice.user.id => 1}

    # Terry rotates his key, confirmed by his account. A rotation revives
    # neither the share nor Alice's answer: the share stays revoked, her
    # run stops at its line, and no answer of hers can name the share.
    :ok = rotate!(terry, entry, %{"KEY" => @rotated_secret})

    assert share_statuses(terry) == %{share.id => "revoked"}
    assert offered_ids(alice) == []
    stopped_unsent!(run!(unwatched, probe, request(port, "/hello")))
    assert {:error, _not_offered} = always!(alice.ctx, probe, %{share_id: share.id})

    # Terry shares the key with Traders again: a new share, offered to
    # Alice. Her answer still names the one the restore revoked, so her run
    # stops at its line until she allows the new one.
    again = share_again!(terry, entry, %{"audience" => "thread", "thread_id" => traders.id})
    refute again == share.id

    assert share_statuses(terry) == %{share.id => "revoked", again => "active"}
    assert offered_ids(alice) == [again]
    stopped_unsent!(run!(unwatched, probe, request(port, "/hello")))

    # Alice allows the new share, and her run carries the rotated key to
    # the source's host, counted on the new share alone.
    assert {:ok, _standing} = always!(alice.ctx, probe, %{share_id: again})
    played = run!(alice.ctx, probe, request(port, "/hello"))
    assert %{"status" => 200, "body" => "hello from upstream"} = fetched!(played)
    sent = upstream!()
    assert sent.path == "/hello" and header(sent, "x-api-key") == [@rotated_secret]
    assert_never_in_runner(played, @rotated_secret)
    assert share_used(terry, %{id: again}) == %{alice.user.id => 1}
    assert share_used(terry, share) == %{alice.user.id => 1}
  end

  # A run of Alice's the restore left with no live answer: stopped at its
  # line, and nothing of either key crossed into the runner.
  defp stopped_unsent!(played) do
    stopped_at_line!(played)
    assert_never_in_runner(played, @shared_secret)
    assert_never_in_runner(played, @rotated_secret)
  end

  # ---------------------------------------------------------------------------
  # E2
  # ---------------------------------------------------------------------------

  test "reflected credentials are masked across frames and execution exits", %{
    ctx: ctx,
    port: port
  } do
    probe = publish_probe!(ctx)
    entry = entry!(ctx, port)
    assert {:ok, _standing} = always!(ctx, probe, %{vault_entry_id: entry.id})

    played = run!(ctx, probe, request(port, "/echo"))
    sent = upstream!()

    # The upstream reflected the key in a header and across two writes of
    # a body longer than one frame; the guest read neither.
    assert %{"status" => 200, "headers" => headers, "body" => body} = fetched!(played)
    assert Map.has_key?(headers, "x-echo") and not String.contains?(headers["x-echo"], @secret)
    assert String.starts_with?(body, String.duplicate("a", 40_000) <> " key: ")
    assert String.ends_with?(body, " tail")
    refute String.contains?(body, @secret)
    assert_never_in_runner(played, @secret)

    # The scan finds the key where it is: the upstream was sent it.
    assert {:term, :upstream} in ChatFixture.leaks(@secret, upstream: sent)
  end

  # ---------------------------------------------------------------------------
  # E7
  # ---------------------------------------------------------------------------

  test "a revoked entry asks its line again, and a run nobody watches stops there before an " <>
         "upstream request",
       %{ctx: ctx, port: port} do
    probe = publish_probe!(ctx)
    entry = entry!(ctx, port)
    assert {:ok, _standing} = always!(ctx, probe, %{vault_entry_id: entry.id})
    unwatched = Sanctum.TestContext.via(ctx, :api)

    assert %{"status" => 200} = fetched!(run!(unwatched, probe, request(port, "/standing")))
    assert upstream!().path == "/standing"
    {:ok, _affected} = Sanctum.Vault.revoke(ctx, entry.id)

    # A revoked entry dispenses nothing, attached or not: the next root's
    # request meets its line with no live answer and stops there.
    stopped_at_line!(run!(unwatched, probe, request(port, "/revoked")))
  end
end
