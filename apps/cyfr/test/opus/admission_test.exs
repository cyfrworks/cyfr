# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AdmissionTest do
  @moduledoc """
  The authority an execution would run under, decided without running it:
  a root stands on its manifest, naming no profile, and a connection that
  is none of the person's own entries is refused; a root edge roots
  at a tincture's manifest and steps the edge it declares; a child steps
  its caller's authority along an edge its manifest declares, charging
  the step and refusing an undeclared invoke, a connection that is not
  the person's or a malformed need before any charge. A run's input is
  its call document: one that is not, and a reference that is not a
  reagent's, are refused with no row, and the call's function is the
  row's.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Opus.Admission
  alias Sanctum.Context

  @root_node "r:local.chain-root"
  @target_node "r:local.chain-target"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "admission_test_#{System.unique_integer([:positive])}")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      user_id: "admission_test_user_#{System.unique_integer([:positive])}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:execute]),
      authenticated: true,
      origin: :interactive
    }

    Sanctum.TestContext.ready!(ctx.athanor_id)
    admin_ctx = Sanctum.TestContext.local()

    root_entry =
      publish!(admin_ctx, %{
        name: "chain-root",
        version: "0.1.0",
        description: "Chain root test reagent"
      })

    # Give the target a distinct manifest digest so the call cannot match self-invocation.
    _target_entry =
      publish!(admin_ctx, %{
        name: "chain-target",
        version: "0.1.0",
        description: "Chain target test reagent",
        manifest:
          Jason.encode!(%{
            "name" => "chain-target",
            "version" => "0.1.0",
            "caps" => %{"tools" => ["entry.search"]}
          })
      })

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    {:ok, ctx: ctx, root: root_entry}
  end

  # The suite's reagent guest, published with its WIT folder, which
  # registration holds its exports to.
  defp publish!(ctx, metadata) do
    {:ok, entry} =
      Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(:reagent), metadata,
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    entry
  end

  test "a row cached before a delete and republish elsewhere answers no read after it", %{
    ctx: ctx
  } do
    reference = "#{@root_node}:0.1.0"
    {:ok, _, old} = Admission.inspect_entry(ctx, reference)
    key = Arca.Cache.Keys.entry_meta(Sanctum.Context.actor(ctx), reference)
    {:ok, held} = Arca.Cache.get(key)

    assert {:ok, %{removed_with: []}} =
             Compendium.Registry.delete(
               Sanctum.TestContext.local(),
               "chain-root",
               "0.1.0",
               "local",
               "r",
               %{registrations: [], answers: true}
             )

    assert {:ok, _} =
             Compendium.Registry.publish_bytes(
               Sanctum.TestContext.local(),
               Cyfr.Test.Guests.wasm(:reagent) <> <<0, 9, 3, "s3x", "v2new">>,
               %{
                 name: "chain-root",
                 version: "0.1.0",
                 description: "republished description"
               },
               unit_files: Cyfr.Test.Guests.unit_files(:reagent)
             )

    # Another server of the cell keeps what it cached: the writer's sweep
    # of its own cache reaches no peer's.
    :ok = Arca.Cache.put(key, held, :timer.minutes(5))

    {:ok, _, current} = Admission.inspect_entry(ctx, reference)
    refute current["release_digest"] == old["release_digest"]
  end

  test "a row cached before the entry index fell behind answers the index's refusal", %{
    ctx: ctx
  } do
    reference = "#{@root_node}:0.1.0"
    assert {:ok, _, _} = Admission.inspect_entry(ctx, reference)

    {root, unit_key} =
      Arca.Storage.UnitLocator.unit_key(
        Prima.EntryPath.version_dir("r", "local", "chain-root", "0.1.0")
      )

    assert {:ok, _} =
             Arca.StorageProjectionChanges.begin_edit(Context.actor(ctx), root, unit_key)

    assert {:error, :projection_unavailable} = Admission.inspect_entry(ctx, reference)
  end

  defp limits_map do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 5
    }
  end

  # A root authority at `source` as `Opus.Admission.root/3` builds one,
  # naming no profile or consent: its node declares an edge to each key of
  # `edges`, each a node of the graph, and `digest` is its release.
  defp authority_at(source, digest, edges) do
    nodes =
      Map.new([source | Map.keys(edges)], fn node ->
        node_edges = if node == source, do: Map.put(edges, "@ingress", %{}), else: %{}
        {node, %{"limits" => limits_map(), "edges" => node_edges}}
      end)

    {:ok, blob} = Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Authority.root(%{source_ref: source, activation: %{source => digest}}, blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  defp authority_with_edges(edges), do: authority_at(@root_node, "sha256:act-root", edges)

  # A child's step holds its slot under its charge's id, which Opus mints
  # under the parent's attempt; here, one of its own.
  defp child_opts(ctx, overrides \\ []) do
    Keyword.merge(
      [ctx: Context.enter_guest(ctx), charge: %{id: Prima.UUID7.generate_id("chg")}],
      overrides
    )
  end

  # An entry of the person's own vault, in the test's athanor, entered as
  # they enter one.
  defp vault_entry!(name) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(Sanctum.TestContext.local(:prism), %{
        name: name,
        kind: "api_key",
        fields: %{"KEY" => "k-" <> name},
        destination: %{"hosts" => ["api.example.com"], "scheme" => "https"}
      })

    entry
  end

  # A tincture registered from its unit, declaring `deps` its static
  # dependencies: its name-level reference.
  defp tincture!(name, deps) do
    admin = Sanctum.TestContext.local()
    unit = Prima.EntryPath.version_dir("t", "local", name, "0.1.0")

    Arca.Test.UnitFixtures.lay_unit!(admin, unit, [
      {"cyfr-manifest.json",
       Jason.encode!(%{
         "tincture" => %{"entry" => "index.html"},
         "dependencies" => %{"static" => deps}
       })},
      {"index.html", "<html></html>"}
    ])

    {:ok, _} = Compendium.Registry.register_from_arca(admin, unit)
    "t:local." <> name
  end

  describe "root/3" do
    test "roots a freshly published reagent at its manifest, with no profile anywhere, and " <>
           "stamps the graph it was built from",
         %{ctx: ctx, root: root} do
      assert {:ok, %{authority: %Authority{} = authority, stamp: stamp}} =
               Admission.root(ctx, "#{@root_node}:0.1.0")

      assert authority.source_ref == @root_node
      assert authority.cursor == {:bound, @root_node}
      assert authority.activation == %{@root_node => root.release_digest}
      assert stamp.activation_graph == authority.activation
      assert {:ok, stamp.activation_digest} == Prima.JCS.hash(stamp.activation_graph)
    end

    test "a connection names one of the person's own entries: any other is refused " <>
           "before the reference is read, even beside an entry of theirs",
         %{ctx: ctx} do
      own = vault_entry!("admission-root-own")
      reference = "#{@root_node}:0.1.0"

      assert {:error, :connection_not_granted} =
               Admission.root(ctx, reference, connection: "not-mine")

      assert {:error, :connection_not_granted} =
               Admission.root(ctx, "r:local.gone:1.0.0", connection: "not-mine")

      assert {:ok, %{authority: %Authority{source_ref: @root_node}}} =
               Admission.root(ctx, reference, connection: own.name)
    end
  end

  describe "root_edge/3" do
    test "roots at a tincture's manifest with no route, binds the edge it declares and " <>
           "refuses an invoke it does not declare",
         %{ctx: ctx} do
      frame = tincture!("chain-frame", [@target_node])

      assert {:ok, %{root: root, decision: decision}} =
               Admission.root_edge(ctx, frame, "#{@target_node}:0.1.0")

      assert root.authority.source_ref == frame
      assert decision.authority.cursor == {:bound, @target_node}
      assert decision.authority.chain == [frame, @target_node]
      assert decision.authority.depth == 1
      # The dependency runs as the root, which holds no slot of its own budget.
      assert decision.slot == nil

      assert {:error, {:invoke_denied, :edge_only}} =
               Admission.root_edge(ctx, frame, "#{@root_node}:0.1.0")
    end
  end

  describe "step_invoke/4" do
    test "a declared edge binds the child to it", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})

      assert {:ok, decision} =
               Admission.step_invoke(auth, "#{@target_node}:0.1.0", nil, child_opts(ctx))

      assert decision.reference == "#{@target_node}:0.1.0"
      assert decision.entry["entry_ref"] == "#{@target_node}:0.1.0"
      assert decision.authority.cursor == {:bound, @target_node}
      assert decision.authority.chain == [@root_node, @target_node]
    end

    test "an invoke no edge of the caller's manifest declares is refused edge_only, charging " <>
           "nothing",
         %{ctx: ctx} do
      auth = authority_with_edges(%{})

      assert {:error, {:invoke_denied, :edge_only}} =
               Admission.step_invoke(auth, "#{@target_node}:0.1.0", nil, child_opts(ctx))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a need containing the edge separator is rejected before edge lookup", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})

      assert {:error, {:invalid_need, "a|b"}} =
               Admission.step_invoke(auth, "#{@target_node}:0.1.0", "a|b", child_opts(ctx))
    end

    test "a call's connection is one of the person's own entries, carried on its " <>
           "decision; any other is denied before the step, charging nothing",
         %{ctx: ctx} do
      own = vault_entry!("admission-child-own")
      auth = authority_with_edges(%{@target_node => %{}})
      ref = "#{@target_node}:0.1.0"

      assert {:error, {:invoke_denied, :connection_not_granted}} =
               Admission.step_invoke(auth, ref, nil, child_opts(ctx, connection: "not-mine"))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      assert {:ok, decision} =
               Admission.step_invoke(auth, ref, nil, child_opts(ctx, connection: own.name))

      assert decision.connection == own.name
      assert decision.authority.cursor == {:bound, @target_node}

      assert {:ok, %{connection: nil}} = Admission.step_invoke(auth, ref, nil, child_opts(ctx))
    end

    test "a step charges the root budget and a denied step does not", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      {:ok, decision} =
        Admission.step_invoke(auth, "#{@target_node}:0.1.0", nil, child_opts(ctx))

      assert Sanctum.TestContext.invoke_budget(decision.authority).in_flight == 1

      :ok =
        Sanctum.Authority.release_invoke(
          ctx.instance,
          decision.authority.budget.id,
          decision.slot
        )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      # A depth-capped step consumes nothing.
      deep =
        Enum.reduce(1..Authority.depth_cap(), auth, fn _i, a ->
          Authority.self_child(a, @root_node)
        end)

      assert {:error, {:invoke_denied, :depth_cap}} =
               Admission.step_invoke(deep, "#{@target_node}:0.1.0", nil, child_opts(ctx))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end
  end

  defp children_of(fixture) do
    Arca.Repo.all(
      Ecto.Query.from(e in Arca.Schemas.Execution,
        where: e.parent_execution_id == ^fixture.execution_id,
        select: e.id
      )
    )
  end

  describe "what a child's manifest declares" do
    @stream_root "r:local.stream-root"

    setup %{ctx: ctx} do
      api = Sanctum.TestContext.local(:api)

      # The root asks for tools; each child declares what its name says.
      publish = fn name, declares ->
        publish!(api, %{
          name: name,
          version: "0.1.0",
          manifest: Jason.encode!(Map.merge(%{"name" => name, "version" => "0.1.0"}, declares))
        })
      end

      publish.("stream-root", %{"caps" => %{"tools" => ["execution.run"]}})
      publish.("stream-deps", %{"dependencies" => %{"static" => [@target_node]}})
      publish.("stream-tools", %{"caps" => %{"tools" => ["entry.search"]}})
      publish.("stream-plain", %{"description" => "declares nothing"})

      publish.("stream-empty", %{
        "dependencies" => %{"static" => []},
        "caps" => %{"tools" => []}
      })

      on_exit(fn ->
        Arca.Cache.delete_match(Arca.Cache.Keys.match_entry_meta(Context.actor(api)))

        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(api.instance, api.athanor_id)
        )
      end)

      Cyfr.Test.Sandbox.stop_work_on_exit()
      start_supervised!({Cyfr.Test.ScriptedWorker, ref: "r:local.unscripted", script: []})
      {:ok, api: api, ctx: ctx}
    end

    # The root reagent, attached under an authority whose node declares an
    # edge to each child.
    defp stream_root!(api) do
      {:ok, _ref, entry} = Admission.inspect_entry(api, @stream_root <> ":0.1.0")

      children =
        Map.new(~w(stream-deps stream-tools stream-plain stream-empty), &{"r:local." <> &1, %{}})

      authority = authority_at(@stream_root, entry["release_digest"], children)

      Cyfr.Test.AttemptFixtures.attached!(
        ctx: api,
        authority: authority,
        entry_ref: @stream_root <> ":0.1.0",
        worker: Cyfr.Test.ScriptedWorker.endpoint(),
        reservation: true
      )
    end

    # A child of `caller` admitted at `reference`, calling `api#run` with
    # `args`: its answer, and the host-call fields its runner would present.
    defp child_of(caller, reference, args) do
      answer =
        Cyfr.Test.AttemptFixtures.call(caller, "admit_child", %{
          "reference" => reference,
          "need" => nil,
          "function" => "api#run",
          "args" => args,
          "child_key" => "ck_#{System.unique_integer([:positive])}"
        })

      with %{"ok" => %{"assignment" => token}} <- answer do
        {:ok, admitted} = Prima.Assignment.read(token)
        {:ok, {_cyfr, id}} = Prima.Instance.Wire.decode(admitted.execution_id)
        {answer, Cyfr.Test.AttemptFixtures.current!(caller.athanor_id, id)}
      end
    end

    # The stream an event `child` emits is delivered on: the root's, which
    # the caller subscribes to once, or its own.
    defp delivered_on(root, child) do
      Opus.Events.subscribe(child.execution_id, root.ctx)
      on_exit(fn -> Opus.Events.unsubscribe(child.execution_id, root.ctx) end)

      delta =
        Cyfr.Test.AttemptFixtures.delta(child, Jason.encode!(%{"kind" => "turn_start"}))

      assert %{"ok" => _} =
               Cyfr.Test.AttemptFixtures.call(child, "push_deltas", %{"deltas" => [delta]})

      assert_receive %Cyfr.Bus.ExecutionEvent{
                       execution_id: stream,
                       data: %{"kind" => "turn_start"}
                     },
                     2000

      # The attempt broadcasts while it answers the push: a second event would be here.
      refute_received %Cyfr.Bus.ExecutionEvent{}
      if stream == root.execution_id, do: :root, else: :own
    end

    @tag :capture_log
    test "a child whose manifest names a dependency or a tool has its events on its root's " <>
           "stream; one that names neither, an empty block included, has its own",
         %{api: api} do
      root = stream_root!(api)
      Opus.Events.subscribe(root.execution_id, root.ctx)
      on_exit(fn -> Opus.Events.unsubscribe(root.execution_id, root.ctx) end)

      for {name, stream} <- [
            {"r:local.stream-deps", :root},
            {"r:local.stream-tools", :root},
            {"r:local.stream-plain", :own},
            {"r:local.stream-empty", :own}
          ] do
        {_answer, child} = child_of(root, name <> ":0.1.0", %{})
        assert delivered_on(root, child) == stream, "#{name} was delivered on the wrong stream"
      end
    end

    # A child's row is read again where it is admitted, and its assignment
    # is signed from that row: the count of libraries among it.
    @tag :capture_log
    test "a child whose stored manifest was changed under its release digest is refused as " <>
           "the damaged graph of reagents with the root's integrity alarm, and nothing of it " <>
           "is admitted",
         %{api: api} do
      root = stream_root!(api)
      alarm = watch_integrity_alarm()

      # An intact child under the same root is admitted.
      assert {%{"ok" => %{"assignment" => _}}, _child} =
               child_of(root, "r:local.stream-empty:0.1.0", %{})

      assert [_intact] = intact = children_of(root)

      # The row altered outside the publish path: its manifest now pins two
      # libraries, under the release digest registration computed without them.
      pins =
        for {name, fill} <- [{"indicators", "1"}, {"stats", "2"}],
            do: %{
              "reference" => "r:local.#{name}:0.1.0",
              "digest" => "sha256:" <> String.duplicate(fill, 64)
            }

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.Entry,
            where: e.athanor_id == ^api.athanor_id and e.name == "stream-plain"
          ),
          set: [
            manifest:
              Jason.encode!(%{"name" => "stream-plain", "version" => "0.1.0", "embeds" => pins})
          ]
        )

      assert %{
               "error" => "guest_error",
               "type" => "dispatch_error",
               "message" =>
                 "The graph of reagents this run needs is stored damaged and cannot be used."
             } = child_of(root, "r:local.stream-plain:0.1.0", %{})

      assert children_of(root) == intact

      # Its alarm names the child's parent, in its athanor: the child's
      # root is the store's to derive, at an admission it never reached.
      assert_receive {^alarm, %{count: 1},
                      %{
                        nodes: ["r:local.stream-plain:0.1.0"],
                        athanor_id: athanor_id,
                        parent_execution_id: parent_execution_id
                      } = metadata}

      assert {map_size(metadata), athanor_id, parent_execution_id} ==
               {3, api.athanor_id, root.execution_id}

      refute_received {^alarm, _measurements, _metadata}

      assert %Prima.Refusal{class: :corrupt} =
               Sanctum.Refusals.classify({:corrupt, {:entry_graph, "r:local.stream-plain:0.1.0"}})
    end
  end

  describe "inspect_entry/2" do
    test "answers the registry row with string keys and its canonical reference, and serves " <>
           "it from the cache after",
         %{ctx: ctx} do
      reference = "#{@target_node}:0.1.0"

      assert {:ok, entry_ref, entry} = Admission.inspect_entry(ctx, reference)
      assert entry_ref == reference
      assert entry_ref == entry["entry_ref"]
      assert entry["kind"] == "r"
      assert is_binary(entry["release_digest"])

      assert {:ok, :cached} = cached?(ctx, reference)

      assert {:ok, ^entry_ref, ^entry} = Admission.inspect_entry(ctx, reference)
    end

    test "an unresolvable reference answers Compendium's own refusal", %{ctx: ctx} do
      assert {:error, {:not_found, {:entry, "r:local.gone:1.0.0"}}} =
               Admission.inspect_entry(ctx, "r:local.gone:1.0.0")
    end
  end

  describe "the call document" do
    @not_a_call "Invalid input: a run's input is exactly its function and its args"
    @not_canonical "Invalid function: not a canonical function name"
    @not_an_object "Invalid args: the arguments are an object"

    # `input` admitted at `reference` is refused `refusal`, and nothing of
    # a run is recorded: no row, no start or exception telemetry.
    defp refused_unrecorded(ctx, reference, input, refusal) do
      lifecycle = watch_lifecycle()
      execution_id = Prima.UUID7.execution_id()

      assert Admission.admit(ctx, reference, input,
               authority: Authority.zero(),
               execution_id: execution_id
             ) == {:error, refusal},
             "#{inspect(input)} at #{reference}"

      assert Arca.Repo.get(Arca.Schemas.Execution, execution_id) == nil
      refute_received {^lifecycle, _event, ^execution_id}
    end

    # A delegation's roster, role or tool policy at an input's top level
    # is no member of a call, whether or not the call stands beside it.
    test "an input that is not exactly a function and its args is refused with no row, a " <>
           "roster, a role or a tool policy beside them included",
         %{ctx: ctx} do
      roster = [%{"name" => "web", "prompt" => "browse the web"}]

      for input <- [
            %{},
            %{"a" => 1},
            %{"function" => "api#run"},
            %{"args" => %{}},
            Map.put(@call, "input", %{}),
            %{"sub_agents" => roster},
            %{"role" => "web", "system" => "widened"},
            Map.put(@call, "sub_agents", roster),
            Map.put(@call, "role", "web"),
            Map.put(@call, "tool_policy", %{"files.delete" => "auto"})
          ] do
        refused_unrecorded(
          ctx,
          "#{@target_node}:0.1.0",
          input,
          {:invalid_argument, @not_a_call}
        )
      end
    end

    test "a function that is not a canonical name is refused with no row", %{ctx: ctx} do
      for function <- ["api#read_text", "", "api#run#again", 7, nil] do
        refused_unrecorded(
          ctx,
          "#{@target_node}:0.1.0",
          %{"function" => function, "args" => %{}},
          {:invalid_argument, @not_canonical}
        )
      end
    end

    test "args that are not an object are refused with no row", %{ctx: ctx} do
      for args <- [[], ["a"], "{}", 1, nil] do
        refused_unrecorded(
          ctx,
          "#{@target_node}:0.1.0",
          %{"function" => "api#run", "args" => args},
          {:invalid_argument, @not_an_object}
        )
      end
    end

    test "a tincture's reference is refused with no row: only a reagent runs", %{ctx: ctx} do
      # A tincture of the reagent's own name: the kind is part of the key,
      # so the reference's letter alone tells the two apart.
      reference = tincture!("chain-target", []) <> ":0.1.0"
      refusal = {:invalid_reference, "#{reference} is not a reagent, and only a reagent runs"}
      refused_unrecorded(ctx, reference, @call, refusal)

      assert %Prima.Refusal{class: :invalid_argument} = Sanctum.Refusals.classify(refusal)
    end
  end

  describe "a run's call" do
    setup %{ctx: ctx} do
      Cyfr.Test.Sandbox.stop_work_on_exit()

      on_exit(fn ->
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
        )
      end)

      assert {:ok,
              %{
                status: :completed,
                output: %{"ran" => true},
                metadata: %{execution_id: id, function: "api#run"}
              }} = Opus.run_root(ctx, "#{@root_node}:0.1.0", @call, [])

      {:ok, execution_id: id}
    end

    # The record is read by a person of the athanor: the run's own context
    # holds `execute` alone, not the read a record asks for.
    test "names its function on the run's row and its record", %{execution_id: id} do
      assert %{function: "api#run"} = Arca.Repo.get!(Arca.Schemas.Execution, id)

      assert {:ok, %Opus.Record{function: "api#run"}} =
               Opus.get(Sanctum.TestContext.local(), id)
    end

    test "is consulted under the run's reference, the policy log's entry_ref", %{
      ctx: ctx,
      execution_id: id
    } do
      assert [%{entry_ref: "r:local.chain-root:0.1.0", decision: "allowed"}] =
               ctx |> policy_logs("policy_consultation") |> Enum.filter(&(&1.execution_id == id))
    end
  end

  describe "the policy a run is admitted under" do
    @tag :capture_log
    test "an input's size is its call document's bytes, and its refusal names the run's " <>
           "reference",
         %{ctx: ctx} do
      reference = "#{@target_node}:0.1.0"
      max = Authority.zero_limits().max_request_size

      # Args that fit alone, in a document that does not.
      call = %{"function" => "api#run", "args" => %{"blob" => String.duplicate("x", max - 20)}}
      assert byte_size(Jason.encode!(call["args"])) <= max
      {:ok, bytes} = Prima.Call.encode(call)
      size = byte_size(bytes)
      assert size > max

      assert Admission.admit(ctx, reference, call,
               authority: Authority.zero(),
               execution_id: Prima.UUID7.execution_id()
             ) ==
               {:error,
                %Prima.Refusal{
                  class: :invalid_argument,
                  reason: :call_refused,
                  message:
                    "Execution failed: Input size (#{size} bytes) exceeds maximum (#{max} bytes)"
                }}

      assert [%{entry_ref: ^reference, decision: "denied", decision_reason: reason}] =
               policy_logs(ctx, "request_size")

      assert reason == "input size #{size} bytes exceeds maximum #{max} bytes"
    end

    @tag :capture_log
    test "a rate denial records the run's reference and names the bucket that refused it", %{
      ctx: ctx
    } do
      reference = "#{@target_node}:0.1.0"
      limits = %{rate_limit: Authority.zero_limits().rate_limit}

      # The node's bucket is the run's reference, spent before it is asked.
      for _ <- 1..limits.rate_limit.requests do
        assert {:ok, _} = Opus.Rates.check(Context.actor(ctx), reference, limits)
      end

      assert {:error, _} =
               Admission.admit(ctx, reference, @call,
                 authority: Authority.zero(),
                 execution_id: Prima.UUID7.execution_id()
               )

      assert [%{entry_ref: ^reference, decision: "denied", decision_reason: reason}] =
               policy_logs(ctx, "rate_limit")

      assert reason =~
               ~r/\Arate limit exceeded \(retry in \d+ms\), bucket r:local\.chain-target:0\.1\.0\z/
    end
  end

  # The policy log rows of `event_type` in the context's athanor.
  defp policy_logs(ctx, event_type) do
    Arca.Repo.all(
      Ecto.Query.from(p in Arca.Schemas.PolicyLog,
        where: p.athanor_id == ^ctx.athanor_id and p.event_type == ^event_type
      )
    )
  end

  describe "the reagent's bytes" do
    test "bytes that do not hash to the recorded digest are corrupt, never unavailable" do
      ctx = Sanctum.TestContext.local(:prism)
      actor = Sanctum.Context.actor(ctx)

      {:ok, row} =
        Arca.EntryStorage.get_entry(actor, "chain-target", "0.1.0", "local", "r")

      # The row altered outside the publish path: it now records a digest
      # its stored bytes do not hash to.
      digest = Prima.Digest.sha256("not the bytes the row's artifact holds")

      {1, _} =
        Ecto.Query.from(c in Arca.Schemas.Entry, where: c.id == ^row.id)
        |> Arca.Repo.update_all(set: [digest: digest])

      assert {:error, {:corrupt, {:artifact, ^digest}} = reason} =
               Opus.Artifacts.fetch(ctx, digest, "#{@target_node}:0.1.0")

      assert %Prima.Refusal{class: :corrupt} = Sanctum.Refusals.classify(reason)
    end
  end

  describe "the opening's standing" do
    test "a member that holds no slot admits nothing, and asking costs no query", %{ctx: ctx} do
      instance = Arca.Test.SuiteBoot.instance()
      :ok = Cyfr.Test.Lease.keep!(instance)
      Arca.ControlPlane.record(instance, :lost)

      # Every road into the engine passes here, so the check that refuses
      # is a term read: it must not put a query in front of every start.
      assert {:error, :control_plane_lost} =
               Arca.Test.QueryCounter.assert_queries(0, fn ->
                 Admission.admit(ctx, "#{@root_node}:0.1.0", @call, [])
               end)

      # With the standing back, admission is past this gate and refuses
      # for its own reasons, not the cell's.
      Arca.ControlPlane.record(instance, :unclaimed)

      assert {:error, refusal} = Admission.admit(ctx, "#{@root_node}:0.1.0", @call, [])
      refute refusal == :control_plane_lost
    end

    # The cached standing is the fast path, never the authority: a member
    # whose slot a successor took over still passes it, and the
    # admission's own transaction refuses it as a barrier, recording
    # nothing, whether the run was being admitted or an earlier refusal
    # was being recorded on its row.
    for {label, input} <- [
          {"a run", :call},
          {"a refused run's record", :oversized}
        ] do
      test "#{label} of a member whose slot was taken over is refused :not_owner, with nothing recorded",
           %{ctx: ctx} do
        slot = claimant!()
        lifecycle = watch_lifecycle()
        take_over!(slot)
        assert Arca.ControlPlane.held?(Arca.Test.SuiteBoot.instance())
        execution_id = Prima.UUID7.execution_id()

        log =
          ExUnit.CaptureLog.capture_log([level: :error], fn ->
            send(
              self(),
              {:answer,
               Admission.admit(
                 ctx,
                 "#{@root_node}:0.1.0",
                 input(unquote(input)),
                 authority: Authority.zero(),
                 execution_id: execution_id
               )}
            )
          end)

        assert_received {:answer, answer}
        assert answer == {:error, :not_owner}
        assert Arca.Repo.get(Arca.Schemas.Execution, execution_id) == nil
        refute_received {^lifecycle, _event, ^execution_id}
        assert log == ""

        assert %Prima.Refusal{class: :not_owner} = Sanctum.Refusals.classify(:not_owner)
      end
    end
  end

  defp input(:call), do: @call

  defp input(:oversized) do
    blob = String.duplicate("x", Authority.zero_limits().max_request_size + 1)
    %{"function" => "api#run", "args" => %{"blob" => blob}}
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave
  # admission's live check nothing to check. The standing record and the
  # switch are restored when the case ends.
  defp claimant! do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cyfr.Test.Lease.keep!(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-admission-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance)
    slot
  end

  # A successor takes the slot over in the database; this member's cached
  # standing is left as it was.
  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Ecto.Query.from(l in Arca.Schemas.Lease, where: l.node == ^node)
      |> Arca.Repo.update_all(set: [owner: node <> "#boot_b", generation: generation + 1])

    :ok
  end

  # The run's start and exception telemetry, tagged for this case.
  defp watch_lifecycle do
    test = self()
    tag = make_ref()
    handler = "admission-lifecycle-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:cyfr, :opus, :execute, :start], [:cyfr, :opus, :execute, :exception]],
      fn event, _measurements, metadata, _config ->
        send(test, {tag, event, metadata[:execution_id]})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    tag
  end

  # Each integrity alarm raised from now, as `{tag, measurements, metadata}`.
  defp watch_integrity_alarm do
    test = self()
    tag = make_ref()
    handler = "admission-integrity-alarm-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cyfr, :sanctum, :consent, :integrity_alarm],
      fn _event, measurements, metadata, _config -> send(test, {tag, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    tag
  end

  defp cached?(ctx, reference) do
    case Arca.Cache.get(Arca.Cache.Keys.entry_meta(Sanctum.Context.actor(ctx), reference)) do
      {:ok, _} -> {:ok, :cached}
      :miss -> :miss
    end
  end
end
