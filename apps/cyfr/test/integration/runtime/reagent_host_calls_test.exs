# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/caller_host_helper.exs", __DIR__)
Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.ReagentHostCallsTest do
  @moduledoc """
  What CYFR decides of the host calls a reagent's imports make, each
  posted as its runner's worker service posts it, over the suite's wire
  with the keys of an attached reagent attempt: a child's admission
  along the edges its manifest declares, invoke and in-chain plane
  containment, the entry a child names, and the events a reagent emits,
  masked of a secret it was handed. A child it admits is handed to the
  runner the attempt presents, which is no process and starts nothing, so
  its admission is what is asserted, and the test gives it back.

  A reagent's children run for real: the `nested-probe` reagent, in a
  runner of its own, starts children that run in its runner, waits for
  them, drops them or leaves them to end with it, and answers what each
  import answered it; a function that returns its `err` case completes
  with that result, at a root and as a child; and a reagent whose children
  each name one of the person's own entries has each child's request
  reach a loopback upstream with that entry's credential.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.{AttemptFixtures, ChatFixture, CallerHost, Guests, HostCaller, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Prima.Authority
  alias Prima.Authority.Blob

  @moduletag :capture_log

  @test_ref "r:local.test-math:0.1.0"
  @test_node "r:local.test-math"
  @fh_node "r:local.fh-root"
  @act_fh Prima.Digest.sha256("act-fh")
  @emit_secret "sk-super-secret-value"
  @run %{"function" => "api#run", "args" => %{}}

  # The runtime's test reagent, whose `in-turn` makes the requests its call
  # names and answers what each got (`Cyfr.AttachedFetchTest`).
  @attached_probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @attached_probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @in_turn "test:probe/api@0.1.0#in-turn"
  @entry_secrets %{
    "Work" => "sk-account-work-8a3f",
    "Home" => "sk-account-home-2d7b"
  }

  defmodule Upstream do
    @moduledoc """
    A loopback upstream: every request it receives is told to the test,
    with its path and headers, and answered.
    """
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{parent: parent}) do
      send(parent, {:upstream, %{path: conn.request_path, headers: conn.req_headers}})
      send_resp(conn, 200, "hello from upstream")
    end
  end

  setup tags do
    test_path = Path.join(System.tmp_dir!(), "reagent_handler_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    ctx = Sanctum.TestContext.local(:api)

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Guests.wasm(:reagent),
        %{name: "test-math", version: "0.1.0", description: "Test math reagent"},
        unit_files: Guests.unit_files(:reagent)
      )

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, test_path: test_path, ref: @test_ref}
  end

  # A reagent's attempt attached under `authority`, whose events go on
  # `stream_id` when given.
  defp host!(ctx, authority, opts \\ []) do
    CallerHost.attached!(
      [
        ctx: ctx,
        authority: authority,
        entry_ref: @fh_node <> ":0.1.0",
        activation_digest: @act_fh
      ] ++ opts
    )
  end

  defp limits_map do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 10
    }
  end

  # A root authority bound at @fh_node. `tools` grants ride the ingress
  # edge; `edges` are the invoke targets its manifest declares, and no
  # other is reachable.
  defp authority(opts \\ []) do
    edges = Keyword.get(opts, :edges, %{})
    tools = Keyword.get(opts, :tools, [])

    extra_nodes =
      edges
      |> Map.keys()
      |> Map.new(fn target -> {target, %{"limits" => limits_map(), "edges" => %{}}} end)

    blob_map = %{
      "canonical" => "jcs-1",
      "nodes" =>
        Map.merge(
          %{
            @fh_node => %{
              "limits" => limits_map(),
              "edges" => Map.merge(%{"@ingress" => %{"tools" => tools}}, edges)
            }
          },
          extra_nodes
        )
    }

    {:ok, blob} = Blob.parse(blob_map)

    {:ok, auth} =
      Authority.root(%{source_ref: @fh_node, activation: %{@fh_node => @act_fh}}, blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # A child of `host`'s attempt on `reference`, calling its `api#run`, with
  # the call's other `args`.
  defp admit(host, reference, args \\ %{}),
    do: CallerHost.admit_child(host, reference, @run, args)

  # A child CYFR admitted is handed to the runner the attempt presents,
  # which is no process: it gives the child back by the key it was admitted
  # under, as a runner that cannot start one does, which closes it failed
  # and releases what it held.
  defp release!(host, {:ok, admitted}) do
    child = HostCaller.child(host, admitted)

    assert {:ok, true} =
             CallerHost.call(host, :release_child, %{
               "child_key" => Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id).child_key
             })

    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)
    child
  end

  # The event `event` (JSON text) emitted by `host`'s attempt, and CYFR's
  # reply to it.
  defp emit(host, event) do
    delta = AttemptFixtures.delta(host, event)
    assert {:ok, [reply]} = CallerHost.call(host, :push_deltas, %{"deltas" => [delta]})
    Jason.decode!(reply)
  end

  # A run of a reagent of the person's own declaring the disclose-only
  # key `api`, under the authority its manifest grants, whose events go on
  # `stream_id`, handed the key's field by `secret_get` after its line
  # `secret api`, which the person's standing always allows naming their
  # own entry: the value joins the attempt's masking set before the reply.
  defp secret_host!(stream_id) do
    {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    name = "emit-secret-#{System.unique_integer([:positive])}"
    ref = "r:local.#{name}:1.0.0"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "needs" => %{
        "api" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to sign the upstream's requests",
          "fields" => ["KEY"],
          "hosts" => ["upstream.test"],
          "disclose" => true
        }
      },
      "caps" => %{"egress" => %{"domains" => ["upstream.test"], "methods" => ["GET"]}}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        person,
        Guests.wasm(:reagent),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Guests.unit_files(:reagent)
      )

    {:ok, _ref, reagent} = Opus.Admission.inspect_entry(person, ref)
    {:ok, %{authority: authority}} = Opus.Admission.root(person, ref)

    host =
      CallerHost.attached!(
        ctx: person,
        authority: authority,
        entry_ref: ref,
        release_digest: reagent["release_digest"],
        stream_id: stream_id
      )

    {:ok, entry} =
      Sanctum.TestContext.create_vault(person, %{
        name: "upstream key",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => @emit_secret},
        disclose: true,
        destination: %{"hosts" => ["upstream.test"], "scheme" => "https"}
      })

    {:ok, caller} = Opus.Record.caller(host.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               person,
               "local",
               name,
               "secret api",
               Sanctum.Questions.line_digest("secret api"),
               %Prima.Question.Standing{effect: :allow, caller: caller},
               %{vault_entry_id: entry.id}
             )

    assert {:ok, @emit_secret} =
             CallerHost.call(host, :secret_get, %{"ask_no" => 1, "field" => "KEY"})

    host
  end

  @not_reachable "not reachable from a running chain"

  # The one child CYFR admitted for `host`'s attempt, as the answer to its
  # admission crossed the suite's wire: its execution and the authority
  # handed to the runner that would start it.
  defp admitted!(host) do
    parent_id = host.execution_id

    [token] =
      for %{
            callback: :admit_child,
            fields: %{execution_id: ^parent_id},
            answer: %{"ok" => %{"assignment" => token}}
          } <- TwoServices.calls(),
          do: token

    {:ok, assignment} = Prima.Assignment.read(token)
    {:ok, authority} = Authority.from_wire(assignment.authority)
    %{execution_id: assignment.execution_id, authority: authority}
  end

  # The probe run as a root whose guest takes `steps` in order, in a
  # process of its own that sends `{:root, result}` when it ends.
  defp start_steps(ctx, root_id, steps) do
    test_pid = self()
    input = Probe.steps(steps)

    spawn(fn ->
      send(
        test_pid,
        {:root, Opus.run_root(ctx, Probe.probe_ref(), input, execution_id: root_id)}
      )
    end)
  end

  # Run the probe as a root taking `steps`, and answer its execution id and
  # what the host answered each step.
  defp run_steps!(ctx, steps) do
    root_id = Prima.UUID7.execution_id()
    start_steps(ctx, root_id, steps)
    {root_id, results!(root_id)}
  end

  # What the host answered each step of the root `root_id`, once it ended:
  # its result, one answer a step.
  defp results!(root_id) do
    assert_receive {:root, {:ok, result}}, 60_000
    assert result.status == :completed, "root #{root_id}: #{inspect(result)}"
    assert is_list(result.output)
    result.output
  end

  # The value a child running the probe's `api#echo` answered: its result
  # is the JSON text it echoed, and the call's answer that result's JSON.
  defp echoed(%{"ok" => answer}), do: answer |> Jason.decode!() |> Jason.decode!()

  # Each child of `parent_id` is held at the catalog call it makes: the
  # test receives `{:held, id, conn}` for each.
  defp hold_children!(parent_id) do
    TwoServices.hold!(:tool_call, fn row, _call ->
      row != nil and row.parent_execution_id == parent_id
    end)
  end

  defp children(parent_id),
    do:
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id))

  # ============================================================================
  # A child of the reagent
  # ============================================================================

  describe "a child of the reagent" do
    test "is admitted on a declared edge, bound to the target's node", %{ctx: ctx, ref: ref} do
      auth = authority(edges: %{@test_node => %{}})
      host = host!(ctx, auth)

      answer = admit(host, ref)
      assert {:ok, _admitted} = answer
      assert %{authority: %{cursor: {:bound, @test_node}}} = admitted!(host)
      release!(host, answer)
    end

    test "on a declared edge to a reagent the registry cannot resolve is refused at its " <>
           "admission, with no remediation",
         %{ctx: ctx} do
      host = host!(ctx, authority(edges: %{"r:local.missing" => %{}}))

      assert {:error, "guest_error",
              %{
                "type" => "dispatch_error",
                "message" => "Entry not found: r:local.missing:0.1.0"
              } = refusal} = admit(host, "r:local.missing:0.1.0")

      refute Map.has_key?(refusal, "remediation")
      assert children(host.execution_id) == []
    end

    test "is no catalog call: execution.run is not reachable from a running chain", %{ctx: ctx} do
      host = host!(ctx, authority(tools: ["execution.run"]))

      assert {:error, "guest_error", %{"type" => "dispatch_error", "message" => message}} =
               CallerHost.tool_call(
                 host,
                 "execution",
                 "run",
                 Map.put(@run, "reference", "r:local.missing:0.1.0")
               )

      assert message =~ @not_reachable
    end
  end

  # ============================================================================
  # Invoke containment
  # ============================================================================

  describe "invoke containment" do
    test "an invoke no edge declares is denied, holding nothing", %{ctx: ctx, ref: ref} do
      auth = authority()
      host = host!(ctx, auth)
      denied = "Invocation denied: " <> Prima.Authority.Transition.deny_message(:edge_only)

      assert {:error, "guest_error", %{"type" => "tool_denied", "message" => ^denied}} =
               admit(host, ref)

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
      assert children(host.execution_id) == []
    end
  end

  # ============================================================================
  # A child naming an entry
  # ============================================================================

  describe "a child naming an entry" do
    test "a child naming none of the person's own entries is answered " <>
           "connection_not_granted, and no other entry stands in for it",
         %{ctx: ctx, ref: ref} do
      not_bound = Prima.Refusal.message(:connection_not_granted)

      # Whether or not an edge declares the target, a name that is none of
      # the person's entries is refused before the step.
      for {auth, target} <- [
            {authority(edges: %{@test_node => %{}}), ref},
            {authority(), "r:local.elsewhere:0.1.0"}
          ] do
        host = host!(ctx, auth)

        assert {:error, "guest_error",
                %{"type" => "connection_not_granted", "message" => ^not_bound}} =
                 admit(host, target, %{"connection" => "Work"})

        assert children(host.execution_id) == []
      end
    end

    test "a connection that breaks the vault's name rule is refused as the request's error", %{
      ctx: ctx,
      ref: ref
    } do
      host = host!(ctx, authority(edges: %{@test_node => %{}}))

      for connection <- ["", nil, "line\nbreak"] do
        assert {:error, "guest_error", %{"type" => "invalid_request", "message" => message}} =
                 admit(host, ref, %{"connection" => connection})

        assert message =~ "connection"
      end

      assert children(host.execution_id) == []
    end
  end

  describe "execution.run from outside a chain" do
    test "a run naming none of the person's own entries is refused setup required " <>
           "before anything runs, and a stream naming one is refused",
         %{ctx: ctx, ref: ref} do
      # The entry a call names is no resource the operation declares.
      assert {:ok, %{resource: nil}} = Sanctum.Catalog.action_declaration("execution.run")

      before = Arca.Repo.aggregate(Arca.Schemas.Execution, :count)
      named = Map.merge(@run, %{"reference" => ref, "connection" => "Work"})

      # The run stands on its manifest; the name is none of the person's
      # entries, and no other entry runs in its place.
      assert {:error, refused} =
               Sanctum.Gate.call_external("execution", ctx, Map.put(named, "action", "run"))

      assert %Prima.Refusal{class: :setup_required, reason: :connection_not_granted} =
               Prima.Refusal.classify(refused)

      # A stream declares no connection, and is refused naming it.
      assert {:error, %Prima.Refusal{class: :invalid_argument, message: message}} =
               Sanctum.Gate.call_external(
                 "execution",
                 ctx,
                 Map.put(named, "action", "run_stream")
               )

      assert message =~ "connection"
      assert Arca.Repo.aggregate(Arca.Schemas.Execution, :count) == before
    end
  end

  # ============================================================================
  # In-chain plane containment
  # ============================================================================

  describe "in-chain plane containment" do
    # session/key/policy mutation actions are external-plane only: the
    # reachability gate refuses them from a running chain before any
    # grant is consulted, so even an edge that grants one cannot open it.

    test "blocks an external-only tool with no grant", %{ctx: ctx} do
      host = host!(ctx, authority())

      assert {:error, "guest_error", %{"type" => "dispatch_error", "message" => message}} =
               CallerHost.tool_call(host, "session", "logout")

      assert message =~ @not_reachable
    end

    test "blocks an external-only tool even when the edge grants it", %{ctx: ctx} do
      host = host!(ctx, authority(tools: ["vault.create"]))

      assert {:error, "guest_error", %{"type" => "dispatch_error", "message" => message}} =
               CallerHost.tool_call(host, "vault", "create", %{"name" => "n", "fields" => %{}})

      assert message =~ @not_reachable
    end

    test "blocks key.create in-chain regardless of grants", %{ctx: ctx} do
      host = host!(ctx, authority(tools: ["key.create"]))

      assert {:error, "guest_error", %{"type" => "dispatch_error", "message" => message}} =
               CallerHost.tool_call(host, "key", "create")

      assert message =~ @not_reachable
    end

    test "execution.run_stream is no child of a chain: refused as an external-only tool, admitting nothing",
         %{ctx: ctx} do
      host = host!(ctx, authority(tools: ["execution.run_stream"]))
      before = Arca.Repo.aggregate(Arca.Schemas.Execution, :count)

      assert {:error, "guest_error", %{"type" => "dispatch_error", "message" => message}} =
               CallerHost.tool_call(
                 host,
                 "execution",
                 "run_stream",
                 Map.put(Probe.echo(), "reference", Probe.probe_ref())
               )

      assert message =~ @not_reachable
      assert Arca.Repo.aggregate(Arca.Schemas.Execution, :count) == before
    end

    test "allows granted in-chain tools through to the catalog", %{ctx: ctx} do
      host = host!(ctx, authority(tools: ["tools.list"]))

      assert {:ok, output} = CallerHost.tool_call(host, "tools", "list")
      assert is_map(output)
    end
  end

  # ============================================================================
  # A reagent's children, run in its runner
  # ============================================================================

  describe "a reagent's children, run in its runner" do
    setup %{ctx: ctx} do
      :ok = Probe.publish_probe!(ctx)
      :ok
    end

    test "a started child is waited for its result, and the hold it took goes back", %{ctx: ctx} do
      {root_id, [started, waited]} =
        run_steps!(ctx, [%{"start" => Probe.run(Probe.echo(%{"n" => 1}))}, %{"wait" => 0}])

      assert started == %{"ok" => nil}
      assert echoed(waited) == %{"n" => 1}

      authority = TwoServices.entered(root_id)
      wait_until(fn -> Sanctum.TestContext.invoke_budget(authority).in_flight == 0 end)
      assert [%{status: "completed"}] = children(root_id)
    end

    test "children started together are each waited for", %{ctx: ctx} do
      {root_id, [first, second, one, two]} =
        run_steps!(ctx, [
          %{"start" => Probe.run(Probe.echo(%{"n" => 1}))},
          %{"start" => Probe.run(Probe.echo(%{"n" => 2}))},
          %{"wait" => 0},
          %{"wait" => 1}
        ])

      assert [first, second] == [%{"ok" => nil}, %{"ok" => nil}]
      assert [echoed(one), echoed(two)] == [%{"n" => 1}, %{"n" => 2}]
      assert [%{status: "completed"}, %{status: "completed"}] = children(root_id)
    end

    test "dropping a started child stops it and gives back what it held", %{ctx: ctx} do
      root_id = Prima.UUID7.execution_id()
      hold_children!(root_id)
      TwoServices.hold!(:tool_call, root_id, once: true)

      # The reagent starts a child and makes a catalog call of its own, held
      # until the child is held at its own, so the child runs when the
      # reagent drops it.
      start_steps(ctx, root_id, [
        %{"start" => Probe.run(Probe.held_input())},
        %{"call" => Probe.search()},
        %{"drop" => 0}
      ])

      held = for _ <- 1..2, do: assert_receive({:held, _id, _conn}, 30_000)
      [{:held, ^root_id, root_call}] = for {:held, ^root_id, _} = call <- held, do: call
      [child] = children(root_id)

      TwoServices.release!(root_call)
      assert [%{"ok" => nil}, _called, %{"ok" => nil}] = results!(root_id)

      authority = TwoServices.entered(root_id)
      wait_until(fn -> Arca.Repo.get!(Arca.Schemas.Execution, child.id).status == "failed" end)
      wait_until(fn -> Sanctum.TestContext.invoke_budget(authority).in_flight == 0 end)
      wait_until(fn -> Opus.Attempt.whereis(ctx.instance, child.id) == nil end)
    end

    test "children a reagent leaves running end with it, and CYFR reclaims their holds", %{
      ctx: ctx
    } do
      root_id = Prima.UUID7.execution_id()
      hold_children!(root_id)
      TwoServices.hold!(:tool_call, root_id, once: true)

      # The reagent starts two children and makes a catalog call of its own,
      # held until both children are held at theirs; its steps then end with
      # both calls begun, which drops them.
      start_steps(ctx, root_id, [
        %{"start" => Probe.run(Probe.held_input())},
        %{"start" => Probe.run(Probe.held_input())},
        %{"call" => Probe.search()}
      ])

      held = for _ <- 1..3, do: assert_receive({:held, _id, _conn}, 30_000)
      [{:held, ^root_id, root_call}] = for {:held, ^root_id, _} = call <- held, do: call

      authority = TwoServices.entered(root_id)
      assert Sanctum.TestContext.invoke_budget(authority).in_flight == 2
      assert length(children(root_id)) == 2

      TwoServices.release!(root_call)
      assert [%{"ok" => nil}, %{"ok" => nil}, _called] = results!(root_id)

      for child <- children(root_id) do
        wait_until(fn -> Arca.Repo.get!(Arca.Schemas.Execution, child.id).status == "failed" end)
        wait_until(fn -> Opus.Attempt.whereis(ctx.instance, child.id) == nil end)
      end

      wait_until(fn -> Sanctum.TestContext.invoke_budget(authority).in_flight == 0 end)
    end

    @tag timeout: 180_000
    test "a real reagent's children each reach the upstream with the entry they name, and a " <>
           "name that is none of the person's entries is refused" do
      {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      port = upstream!()
      probe = publish_attached_probe!(person)
      app = publish_app!(person, probe)

      # The person's own entries, each allowed for the probe's credential
      # line by a standing always of the person's own runs.
      for {name, secret} <- @entry_secrets do
        always!(person, probe, "credential api_key 127.0.0.1", entry!(person, port, name, secret))
      end

      # The child's one request names the need `api_key` as its connection;
      # the child itself names the entry its run uses.
      request = %{
        "function" => @in_turn,
        "args" => %{
          "ops" => [
            %{
              "fetch" => %{
                "method" => "get",
                "url" => "http://127.0.0.1:#{port}/hello",
                "headers" => [["accept", "text/plain"]],
                "body" => "",
                "fill" => 0,
                "connection" => "api_key",
                "end" => true
              }
            }
          ]
        }
      }

      call = fn connection ->
        %{"call" => Probe.run(request, reference: probe <> ":1.0.0", connection: connection)}
      end

      steps = Probe.steps([call.("Work"), call.("Home"), call.("Elsewhere")])

      assert {:ok, %{status: :completed, output: [work, home, elsewhere]}} =
               Opus.run_root(person, app <> ":1.0.0", steps, [])

      for answer <- [work, home] do
        assert %{"ok" => result} = answer

        assert %{"results" => [%{"ok" => %{"fetched" => %{"status" => 200, "body" => body}}}]} =
                 Jason.decode!(result)

        assert Base.decode64!(body) == "hello from upstream"
      end

      # A name that is none of the person's entries is refused, and no other
      # entry stands in for it: no third request reaches the upstream.
      assert %{
               "err" => %{
                 "refused" => %{
                   "kind" => "connection_not_granted",
                   "message" => message,
                   "remediation" => _remediation
                 }
               }
             } = elsewhere

      assert message == Prima.Refusal.message(:connection_not_granted)

      # Each child's one request reached the upstream with its own entry's
      # key, attached by CYFR, in the order the reagent called.
      assert for(_ <- 1..2, do: upstream_key!()) ==
               Enum.map(["Work", "Home"], &Map.fetch!(@entry_secrets, &1))

      refute_received {:upstream, _request}
    end

    # The owner's Always covers a visit whose run uses the entry chosen: a
    # visit whose child names a revoked entry asks the owner each time, and
    # the sentence the visitor reads promises nothing of what an answer does.
    @tag timeout: 180_000
    test "a visit whose child names a revoked entry stops at the owner's question: Always " <>
           "for another entry leaves the next visit asking" do
      _ = Sanctum.TestContext.owner!()

      person =
        Sanctum.TestContext.issuer!(%{
          Sanctum.TestContext.local(:prism)
          | user_id: Arca.Test.Actor.owner_id()
        })

      {visitor, _} =
        Sanctum.TestContext.person!(%{
          Sanctum.TestContext.local(:prism)
          | user_id: "local|local|visitor"
        })

      port = upstream!()
      "r:local." <> name = probe = publish_attached_probe!(person)
      app = publish_app!(person, probe)
      caller = {:tincture, "local.mail"}

      {tincture, share_use} = Cyfr.Test.Visit.open!(person, visitor, "mail", app)
      opts = [caller: {:tincture, %{publisher: "local", name: "mail"}}, share_use: share_use]

      work = entry!(person, port, "Work", @entry_secrets["Work"])
      home = entry!(person, port, "Home", @entry_secrets["Home"])
      assert {:ok, _} = Sanctum.Vault.revoke(person, work.id)
      line = "credential api_key 127.0.0.1"

      assert {:ok, _} =
               Sanctum.Questions.set(
                 person,
                 "local",
                 name,
                 line,
                 Sanctum.Questions.line_digest(line),
                 %Prima.Question.Standing{effect: :allow, caller: caller},
                 %{vault_entry_id: home.id}
               )

      request = %{
        "function" => @in_turn,
        "args" => %{
          "ops" => [
            %{
              "fetch" => %{
                "method" => "get",
                "url" => "http://127.0.0.1:#{port}/hello",
                "headers" => [["accept", "text/plain"]],
                "body" => "",
                "fill" => 0,
                "connection" => "api_key",
                "end" => true
              }
            }
          ]
        }
      }

      steps =
        Probe.steps([
          %{"call" => Probe.run(request, reference: probe <> ":1.0.0", connection: work.name)}
        ])

      owner = Sanctum.Tenancy.Users.public_name(person.instance, person.user_id)

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: reason}} =
               Opus.run_root_edge(person, tincture, app <> ":1.0.0", steps, opts)

      assert reason == Opus.Close.visit_stopped_at_line(owner)
      refute reason =~ "always"
      TwoServices.settled!()

      assert {:ok, [%{ref: ref, state: "left", entries: [%{name: "Home", allowed: true}]}]} =
               Sanctum.Questions.pending(person)

      {:ok, always} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => "always"})
      assert {:ok, _} = Sanctum.Questions.answer(person, ref, always, %{vault_entry_id: home.id})
      assert {:ok, []} = Sanctum.Questions.pending(person)

      assert {:error, %Prima.Refusal{message: ^reason}} =
               Opus.run_root_edge(person, tincture, app <> ":1.0.0", steps, opts)

      TwoServices.settled!()
      assert {:ok, [%{ref: again, state: "left"}]} = Sanctum.Questions.pending(person)
      refute again == ref
      refute_received {:upstream, _request}
    end
  end

  # ============================================================================
  # A function's err result
  # ============================================================================

  describe "a function that returns its err case" do
    # The chat fixture, a reagent exporting `model:chat/chat@1.0.0`, under a
    # name of this test's own, beside the probe. Its `chat` of a request
    # whose script has no step to play declines `invalid-request`, calling
    # nothing (`Cyfr.Test.ChatFixture`).
    @chat "r:local.err-chat:0.1.0"
    @chat_function "model:chat/chat@1.0.0#chat"

    # The chat fixture goes first: the probe declares it as its one
    # dependency, the edge its child is admitted on.
    setup %{ctx: ctx} do
      :ok =
        Probe.publish_probe!(ctx,
          name: "err-chat",
          wasm: Guests.wasm(:chat_fixture),
          unit_files: Guests.unit_files(:chat_fixture),
          allowed_tools: []
        )

      :ok =
        Probe.publish_probe!(ctx, dependencies: [%{"ref" => "r:local.err-chat"}], isolate: false)

      :ok
    end

    test "completes with that result, at a root and as a child, and its parent is answered it",
         %{ctx: ctx} do
      root_id = Prima.UUID7.execution_id()

      assert {:ok, %{status: :completed, output: output}} =
               Opus.run_root(ctx, @chat, empty_script(), execution_id: root_id)

      # The fixture's own `declined`, whole: its sentence is the fixture's.
      assert %{"err" => %{"message" => message}} = output
      assert is_binary(message)

      declined = %{
        "err" => %{"kind" => "invalid-request", "message" => message, "provider" => nil}
      }

      assert output == declined
      completed_with!(ctx, root_id, declined)

      # The same function as a child of the probe: its run completes with
      # its err, and its parent's call is answered ok with that result.
      parent_id = Prima.UUID7.execution_id()
      steps = Probe.steps([%{"call" => Probe.run(empty_script(), reference: @chat)}])

      assert {:ok, %{status: :completed, output: [%{"ok" => answer}]}} =
               Opus.run_root(ctx, Probe.probe_ref(), steps, execution_id: parent_id)

      assert Jason.decode!(answer) == declined
      assert [child] = children(parent_id)
      completed_with!(ctx, child.id, declined)
    end
  end

  # The chat fixture's `chat` of one person's line whose script has no step.
  defp empty_script do
    message = %{"role" => "user", "content" => [%{"text" => ChatFixture.message([])}]}

    %{
      "function" => @chat_function,
      "args" => %{"request" => %{"model" => ChatFixture.model(), "messages" => [message]}}
    }
  end

  # The run `id` as recorded: completed with `output` by its function, no
  # failure on its row, its attempt closed ok, and one terminal event, its
  # completion.
  defp completed_with!(ctx, id, output) do
    actor = Sanctum.Context.actor(ctx)
    attempt = Arca.ExecutionAttempts.current(actor, id)
    {:ok, events} = Arca.ExecutionEvents.since(actor, id, 0)
    terminal = Arca.ExecutionEvents.terminal_types()

    assert {:ok, %Opus.Record{} = record} = Opus.get(ctx, id)

    assert {record.status, record.function, record.output, record.error, record.error_class} ==
             {:completed, @chat_function, output, nil, nil}

    assert {attempt.state, attempt.outcome} == {"completed", "ok"}
    assert for(%{type: type} <- events, type in terminal, do: type) == ["execution.completed"]
  end

  # The loopback upstream's port, for this test.
  defp upstream! do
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
    port
  end

  # The `x-api-key` the upstream's next request carried.
  defp upstream_key! do
    receive do
      {:upstream, %{path: "/hello", headers: headers}} ->
        [key] = for {"x-api-key", value} <- headers, do: value
        key
    after
      10_000 -> flunk("the upstream received nothing")
    end
  end

  # The runtime's test reagent, published as a reagent of the person's own
  # whose need `api_key` is attached to its request as an `x-api-key`
  # header.
  defp publish_attached_probe!(ctx) do
    name = "entry-probe-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to call the upstream with your key",
          "fields" => ["KEY"],
          "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
          "hosts" => ["127.0.0.1"]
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
        File.read!(@attached_probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Probe.wit_unit_files(@attached_probe_wit)
      )

    "r:local." <> name
  end

  # An app of the person's own, the nested probe's bytes, which calls
  # `probe` as its one dependency.
  defp publish_app!(ctx, probe) do
    name = "entry-app-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "dependencies" => %{"static" => [%{"ref" => probe}]}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Guests.wasm(:nested_probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Guests.unit_files(:nested_probe)
      )

    "r:local." <> name
  end

  # The person's own attach-only entry `name` of the probe's provider,
  # holding `secret`, to the upstream.
  defp entry!(ctx, port, name, secret) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => secret},
        destination: %{
          "hosts" => ["127.0.0.1"],
          "scheme" => "http",
          "port" => port,
          "methods" => ["GET"]
        }
      })

    entry
  end

  # The person's standing always for the reagent `ref`'s `line`, for
  # their own runs, naming `entry`.
  defp always!(ctx, "r:local." <> name, line, entry) do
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

  # ============================================================================
  # Emit
  # ============================================================================

  describe "emit" do
    test "a reply is ok with its sequence number", %{ctx: ctx} do
      # A stream id of its own: the sequence a stream starts at belongs to the
      # VM, so the expected first sequence holds only for an id no other test takes.
      stream = "exec_emit_test_#{System.unique_integer([:positive])}"
      host = host!(ctx, Authority.zero(), stream_id: stream)

      parsed = emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))

      assert parsed["ok"] == true
      # No durable event yet: the delta rides prefix 0.
      assert parsed["sequence"] == "0.1"
    end

    test "the sequence increments across emits", %{ctx: ctx} do
      stream = "exec_emit_seq_#{System.unique_integer([:positive])}"
      host = host!(ctx, Authority.zero(), stream_id: stream)

      r1 = emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))
      r2 = emit(host, Jason.encode!(%{"kind" => "text_delta", "content" => "hi"}))
      r3 = emit(host, Jason.encode!(%{"kind" => "tool_use", "tool" => "read"}))

      assert r1["sequence"] == "0.1"
      assert r2["sequence"] == "0.2"
      assert r3["sequence"] == "0.3"
    end

    test "an event that is not JSON is refused, not swallowed", %{ctx: ctx} do
      host = host!(ctx, Authority.zero(), stream_id: "exec_emit_bad")

      # Under an authority a malformed emit is refused loudly: the guest
      # gets a typed error.
      assert emit(host, "not valid json")["error"]["type"] == "invalid_request"
    end

    test "an event is delivered via PubSub", %{ctx: ctx} do
      execution_id = "exec_emit_pubsub_#{:rand.uniform(100_000)}"
      host = host!(ctx, Authority.zero(), stream_id: execution_id)

      Opus.Events.subscribe(execution_id, ctx)
      emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))

      assert_receive %Cyfr.Bus.ExecutionEvent{} = event, 2000
      assert event.type == "emit"
      assert event.execution_id == execution_id
      assert event.sequence == "0.1"
      assert event.data["kind"] == "turn_start"
      assert event.data["turn"] == 1

      Opus.Events.unsubscribe(execution_id, ctx)
    end

    test "an event is masked of a secret the run was handed before it is delivered" do
      execution_id = "exec_emit_mask_#{:rand.uniform(100_000)}"
      host = secret_host!(execution_id)

      Opus.Events.subscribe(execution_id, host.ctx)

      emit(
        host,
        Jason.encode!(%{"kind" => "text_delta", "content" => "key is #{@emit_secret}"})
      )

      assert_receive %Cyfr.Bus.ExecutionEvent{} = event, 2000
      assert event.data["content"] == "key is [REDACTED]"
      refute inspect(event) =~ @emit_secret

      Opus.Events.unsubscribe(execution_id, host.ctx)
    end

    test "events are buffered for replay via since/2", %{ctx: ctx} do
      execution_id = "exec_emit_buffer_#{:rand.uniform(100_000)}"
      host = host!(ctx, Authority.zero(), stream_id: execution_id)

      emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))
      emit(host, Jason.encode!(%{"kind" => "text_delta", "content" => "hello"}))
      emit(host, Jason.encode!(%{"kind" => "tool_use", "tool" => "read_file"}))

      events = Opus.Events.since(ctx.instance, execution_id, {0, 0}, ctx.athanor_id)
      assert length(events) == 3
      assert Enum.map(events, & &1.sequence) == ["0.1", "0.2", "0.3"]
      assert Enum.map(events, & &1.data["kind"]) == ["turn_start", "text_delta", "tool_use"]

      events_after_1 = Opus.Events.since(ctx.instance, execution_id, {0, 1}, ctx.athanor_id)
      assert length(events_after_1) == 2
      assert Enum.map(events_after_1, & &1.sequence) == ["0.2", "0.3"]
    end

    # CYFR's own telemetry: the host emits it as it pushes the event to the
    # stream.
    test "telemetry fires on each emit", %{ctx: ctx} do
      test_pid = self()
      execution_id = "exec_emit_telem_#{:rand.uniform(100_000)}"
      handler = "test-reagent-emit-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :opus, :emit],
          fn _event, measurements, metadata, _config ->
            send(test_pid, {:emitted, metadata, measurements})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      host = host!(ctx, Authority.zero(), stream_id: execution_id)
      emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))

      assert_receive {:emitted, %{execution_id: ^execution_id}, %{sequence: "0.1"}}, 2000
    end
  end

  # ============================================================================
  # emit routes to the stream its attempt is opened on
  # ============================================================================

  describe "emit routes to the stream its attempt is opened on" do
    test "a reagent's attempt on its root delivers there, not to the reagent's own stream",
         %{ctx: ctx} do
      root_id = "exec_root_#{:rand.uniform(100_000)}"
      host = host!(ctx, Authority.zero(), stream_id: root_id)

      Opus.Events.subscribe(root_id, ctx)
      Opus.Events.subscribe(host.execution_id, ctx)

      emit(host, Jason.encode!(%{"kind" => "turn_start", "turn" => 1}))

      assert_receive %Cyfr.Bus.ExecutionEvent{} = event, 2000
      assert event.execution_id == root_id
      assert event.data["kind"] == "turn_start"

      refute_received %Cyfr.Bus.ExecutionEvent{}

      Opus.Events.unsubscribe(root_id, ctx)
      Opus.Events.unsubscribe(host.execution_id, ctx)
    end
  end

  # ============================================================================
  # Opus.Events durable events
  # ============================================================================

  describe "Opus.Events durable events" do
    test "a published lifecycle row reaches subscribers with its number", %{ctx: ctx} do
      execution_id = "exec_terminal_#{:rand.uniform(100_000)}"

      Opus.Events.subscribe(execution_id, ctx)

      :ok =
        Opus.Events.publish(execution_id, ctx, "execution.completed", 7, %{
          "status" => "completed",
          "duration_ms" => 1234
        })

      assert_receive %Cyfr.Bus.ExecutionEvent{} = event, 2000
      assert event.type == "execution.completed"
      assert event.execution_id == execution_id
      assert event.sequence == "7"
      assert event.durable == 7
      assert event.data["status"] == "completed"
      assert event.data["duration_ms"] == 1234

      Opus.Events.unsubscribe(execution_id, ctx)
    end
  end
end
