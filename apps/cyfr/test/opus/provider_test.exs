# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ProviderTest do
  use ExUnit.Case, async: false

  # Runs and cancels run on the runtime's worker service.

  import Ecto.Query, only: [from: 2]

  alias Opus.Provider
  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures

  @test_ref "r:local.test-math:0.1.0"
  # A call of the guest's one function, with no args.
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    # Use a test-specific base path to avoid state leaking between tests
    test_path = Path.join(System.tmp_dir!(), "execution_mcp_test_#{:rand.uniform(100_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    # Every execution roots under a profile's consent: bootstrap mints one
    # through the production DB source, and the loader reads it back.

    # Check out the Ecto sandbox to isolate data between tests
    Cyfr.Test.Sandbox.setup!(tags)

    rand_id = :rand.uniform(100_000)

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "mcp_test_user_#{rand_id}",
        # Unique athanor per test: executions/logs are athanor-scoped (shared
        # within a tenant), so isolation between tests is by athanor.
        athanor_id: "ath_mcp_test_#{rand_id}",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )
      |> Sanctum.TestContext.via(:api)

    # A run is admitted only in an athanor that stands and is filled: the
    # test's own has a row, marked filled.
    Arca.Test.Actor.athanor!(ctx.athanor_id)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    # Plant the test WASM in a private seed so bootstrap can mint it.
    Cyfr.Test.SeedBundle.isolate!()
    wasm_bytes = Cyfr.Test.Guests.wasm(:reagent)

    {:ok, _entry} =
      Arca.Test.UnitFixtures.ship_bytes!(ctx, wasm_bytes, %{
        name: "test-math",
        version: "0.1.0",
        description: "Test math reagent",
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      })

    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    # A call may ask for an athanor's fill, which runs in the background
    # under the base path above: it stops before the path is put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx, test_path: test_path, ref: @test_ref}
  end

  # ============================================================================
  # Tool Discovery
  # ============================================================================

  describe "tools/0" do
    test "an agent is never rooted from the wire: a turn starts through thread.send alone",
         %{ctx: ctx} do
      for action <- ["run", "run_stream"] do
        assert {:error, {:invalid_argument, message}} =
                 Provider.handle("execution", ctx, %{
                   "action" => action,
                   "reference" => "agent:local.aqua",
                   "function" => "api#run",
                   "args" => %{}
                 })

        assert message =~ "thread.send"
      end

      assert {:error, {:invalid_argument, _}} =
               Sanctum.Gate.call_external("execution", ctx, %{
                 "action" => "run",
                 "reference" => "agent:local.aqua",
                 "function" => "api#run",
                 "args" => %{}
               })
    end

    test "returns the execution tool alone, action-based, and declares no stream" do
      tools = Provider.tools()
      assert Enum.map(tools, & &1.name) == ["execution"]
      Code.ensure_loaded!(Provider)
      refute function_exported?(Provider, :streams, 0)
    end

    test "each tool has required schema fields" do
      for tool <- Provider.tools() do
        assert is_binary(tool.name)
        assert is_binary(tool.title)
        assert is_binary(tool.description)
        assert is_map(tool.input_schema)
        assert tool.input_schema["type"] == "object"
        assert "action" in tool.input_schema["required"]
      end
    end

    test "execution tool has correct actions" do
      tools = Provider.tools()
      tool = Enum.find(tools, &(&1.name == "execution"))
      actions = tool.input_schema["properties"]["action"]["enum"]
      assert "run" in actions
      assert "list" in actions
      assert "logs" in actions
      assert "cancel" in actions
    end
  end

  # ============================================================================
  # Resources
  # ============================================================================

  describe "resource_templates/0" do
    test "returns execution resource templates" do
      templates = Provider.resource_templates()
      assert length(templates) == 2

      uris = Enum.map(templates, & &1.uriTemplate)
      assert "opus://executions/{id}" in uris
      assert "opus://executions/{id}/logs" in uris
    end
  end

  # ============================================================================
  # Execution Tool - Run Action
  #
  # The reagent guest's `api#run` answers `{"ran":true}` unless its args
  # are `{"trap":true}`, on which it traps; a run either way writes its
  # record started and then completed or failed, which is what these cases
  # inspect.
  # ============================================================================

  describe "a run over the API" do
    defp run(ctx, ref) do
      Provider.handle("execution", ctx, %{
        "action" => "run",
        "reference" => ref,
        "function" => "api#run",
        "args" => %{}
      })
    end

    test "stands on its person's grant, and records that the API started it",
         %{ctx: ctx, ref: ref} do
      {:ok, %{profile_id: profile_id}} = Opus.authority_for(ctx, :default, ref)

      _ = run(ctx, ref)

      assert {:ok, %{executions: [%{execution_id: id}]}} =
               Provider.handle("execution", ctx, %{"action" => "list"})

      assert %{origin: "programmatic", profile_id: ^profile_id} =
               Arca.Repo.get!(Arca.Schemas.Execution, id)
    end

    test "a reference naming no reagent is not found, recording nothing", %{ctx: ctx} do
      missing = "r:local.test-mat"

      assert run(ctx, missing) == {:error, {:not_found, {:entry, missing}}}
      assert {:ok, %{count: 0}} = Provider.handle("execution", ctx, %{"action" => "list"})
    end

    test "a reagent never granted, and one whose grant was revoked, each say so",
         %{ctx: ctx, ref: ref} do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "never-granted",
            version: "0.1.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      assert run(ctx, "r:local.never-granted:0.1.0") ==
               {:error, {:consent_required, %{cause: :no_grant, ref: "r:local.never-granted"}}}

      # The person revokes it.
      {:ok, [%{id: profile_id}]} = Sanctum.Consent.profiles(ctx, "r:local.test-math")
      :ok = Arca.ProfileStorage.revoke_by_person(Sanctum.Context.actor(ctx), profile_id)

      assert run(ctx, ref) ==
               {:error, {:consent_required, %{cause: :revoked, ref: "r:local.test-math"}}}

      assert {:ok, %{count: 0}} = Provider.handle("execution", ctx, %{"action" => "list"})
    end
  end

  describe "execution tool - run action" do
    test "executes registered reagent and creates failed record", %{ctx: ctx, ref: ref} do
      # The guest traps on these args, so the run fails as it runs.
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # List to get the execution record
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1

      execution = hd(list_result.executions)
      assert String.starts_with?(execution.execution_id, "exec_")
      assert execution.status == "failed"

      # Get detailed logs to verify the function and error
      {:ok, logs_result} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => execution.execution_id
        })

      assert logs_result.function == "api#run"
      assert logs_result.status == "failed"
      assert logs_result.error =~ "Reagent call failed"
    end

    test "returns error for missing reference", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => "",
          "function" => "api#run",
          "args" => %{}
        })

      assert err_msg(msg) =~ "cannot be empty"
    end

    test "returns error for unregistered reagent", %{ctx: ctx} do
      # A reference naming nothing installed in the caller's athanor is not
      # found, before any grant is asked about.
      ref = "r:local.nonexistent:0.1.0"

      assert Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => ref,
               "function" => "api#run",
               "args" => %{}
             }) == {:error, {:not_found, {:entry, ref}}}
    end

    test "a connection roots the run under the account its profile's ingress binds by that " <>
           "name, and a name it lacks is refused setup required with nothing run" do
      person = Sanctum.TestContext.local(:prism)
      caller = Sanctum.TestContext.local(:api)
      ref = named_app!(person)
      Sanctum.TestContext.ready!(caller.athanor_id)

      run = fn connection ->
        Provider.handle("execution", caller, %{
          "action" => "run",
          "reference" => ref <> ":1.0.0",
          "function" => "api#run",
          "args" => %{},
          "connection" => connection
        })
      end

      listed = fn ->
        {:ok, %{executions: executions}} =
          Provider.handle("execution", caller, %{"action" => "list"})

        executions
      end

      # A name the ingress does not bind is a grant to make, typed: no row.
      for name <- ["Home", "Works"] do
        assert {:error, :connection_not_granted} = run.(name)
      end

      assert listed.() == []

      assert %Prima.Refusal{class: :setup_required} =
               Prima.Refusal.classify(:connection_not_granted)

      # The account it binds is admitted, never refused for being named:
      # the run is rooted and recorded.
      result = run.("Work")
      refute match?({:error, {:invalid_argument, _}}, result)
      refute match?({:error, :connection_not_granted}, result)
      assert [%{execution_id: id}] = listed.()
      assert %{reference: reference} = Arca.Repo.get!(Arca.Schemas.Execution, id)
      assert String.starts_with?(reference, ref)
    end
  end

  # ============================================================================
  # A consent or entry graph a run cannot read, as an MCP client reads it
  # ============================================================================

  describe "a consent or entry graph the run cannot read" do
    # A store that cannot answer a run's consent or entry graph, or a
    # consent or graph stored damaged, is answered in its own class
    # (`unavailable`, `corrupt`) and sentence, never as an authority error
    # or a grant to make, and nothing starts. An MCP client reads the
    # loader's head and lender refusals (`Sanctum.Unauthorized`) as a
    # JSON-RPC error of that class, and admission's own reads of the
    # profile rows and the entry graph (`Prima.Refusal`) as a failed
    # tool result whose text is their sentence; the gate's decision log
    # records the class of each.

    @lender "r:local.lend-key"

    test "a head the store cannot answer is unavailable", %{ctx: ctx, ref: ref} do
      call = fn ->
        Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")
        answer = over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}})
        Arca.Repo.query!("ALTER TABLE consents_unavailable RENAME TO consents")
        answer
      end

      rpc_error!(
        ctx,
        call,
        -33103,
        "This consent cannot be read right now — try again.",
        "unavailable"
      )
    end

    test "a head stored damaged is corrupt", %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)
      :ok = ConsentFixtures.hand_edit_head!(ctx, profile_id, scope: "sideways")

      rpc_error!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
        -33104,
        "This consent is damaged and cannot be used — revoke profile " <>
          "#{profile_id} and grant it again.",
        "corrupt"
      )
    end

    test "a lender the store cannot answer is unavailable", %{ctx: ctx} do
      root = lending_root!(ctx)

      # The store stops answering profiles once the run's own head is read
      # whole, so only the lender's read meets the outage.
      call = fn ->
        away_after_head!("profiles", "consent-lent-root")
        answer = over_mcp(ctx, %{"reference" => root, "function" => "api#run", "args" => %{}})
        Arca.Repo.query!("ALTER TABLE profiles_unavailable RENAME TO profiles")
        answer
      end

      rpc_error!(
        ctx,
        call,
        -33103,
        "A profile that lends a key here cannot be read right now — try again.",
        "unavailable"
      )
    end

    test "a lender stored damaged is corrupt", %{ctx: ctx} do
      root = lending_root!(ctx)
      set_profile!(ctx, "prof-lend-key", kind: "sideways")

      rpc_error!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => root, "function" => "api#run", "args" => %{}}) end,
        -33104,
        "A profile that lends a key here is damaged and cannot lend its key — " <>
          "revoke profile prof-lend-key and grant it again.",
        "corrupt"
      )
    end

    test "a profile list the store cannot answer is unavailable", %{ctx: ctx, ref: ref} do
      call = fn ->
        Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")
        answer = over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}})
        Arca.Repo.query!("ALTER TABLE profiles_unavailable RENAME TO profiles")
        answer
      end

      failed_tool!(
        ctx,
        call,
        "Consent profiles is unavailable — retry shortly",
        "unavailable"
      )
    end

    test "a profile row stored damaged is corrupt", %{ctx: ctx, ref: ref} do
      set_profile!(ctx, own_profile_id(ctx), kind: "sideways")

      failed_tool!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
        "The stored profile is damaged and cannot be used.",
        "corrupt"
      )
    end

    # The run's own grant, stored in each way the consent loader cannot
    # trust, is damage in the run's own sentence: each case first pins the
    # loader's own answer for its damage, then reads what an MCP client
    # receives for it.

    test "an active profile with no head is a damaged head", %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)
      set_profile!(ctx, profile_id, head_consent_id: nil)

      assert {:error, {:no_head_consent, ^profile_id}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    test "a head whose bytes fail their digest is a damaged head", %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)

      :ok =
        ConsentFixtures.hand_edit_head!(ctx, profile_id,
          blob_digest: "sha256:" <> String.duplicate("0", 64)
        )

      assert {:error, {:blob_digest_mismatch, _}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    test "a head whose bytes do not parse is a damaged head", %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)

      :ok =
        ConsentFixtures.hand_edit_head!(ctx, profile_id,
          resolved_policy: "not a blob",
          blob_digest: Prima.Digest.sha256("not a blob")
        )

      assert {:error, {:invalid_blob, _}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    test "a head whose revision pins a version its scope does not is a damaged head",
         %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)
      :ok = ConsentFixtures.hand_edit_head!(ctx, profile_id, pinned_version: "0.1.0")

      assert {:error, {:invalid_consent, :pinned_version}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    test "a head whose stored bindings are not the ones its grant holds is a damaged head",
         %{ctx: ctx} do
      root = lending_root!(ctx)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.ConsentVaultRef,
            where: r.athanor_id == ^ctx.athanor_id and r.consent_id == "consent-lent-root"
          ),
          set: [via_label: "elsewhere"]
        )

      assert {:error, {:blob_refs_mismatch, _}} = own_load(ctx, root)

      damaged_head!(ctx, root, "prof-lent-root")
    end

    test "a head that binds one entry under two digests is a damaged head", %{ctx: ctx} do
      root = bound_twice_root!(ctx)

      assert {:error, {:inconsistent_binding_digest, "vault-twice"}} = own_load(ctx, root)

      damaged_head!(ctx, root, "prof-twice-root")
    end

    # A release row that does not re-derive is the entry's damage, which
    # no grant repairs: never the damaged head, whose sentence says to
    # revoke and grant again.
    @tag :capture_log
    test "a release whose stored digest does not re-derive from its row is a damaged " <>
           "entry graph, never a damaged consent",
         %{ctx: ctx, ref: ref} do
      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.Entry,
            where: c.athanor_id == ^ctx.athanor_id and c.name == "test-math"
          ),
          set: [release_digest: "sha256:" <> String.duplicate("0", 64)]
        )

      assert {:error, {:integrity_alarm, [_tampered]}} = own_load(ctx, ref)

      failed_tool!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
        "The graph of reagents this run needs is stored damaged and cannot be used.",
        "corrupt"
      )

      # The reason names the run's own root, as admission holds it.
      before = started(ctx)

      assert Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => ref,
               "function" => "api#run",
               "args" => %{}
             }) == {:error, {:corrupt, {:entry_graph, ref}}}

      assert started(ctx) == before
    end

    test "a head whose grant holds no node for the run's own reagent is a damaged head",
         %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)

      rewrite_grant!(ctx, profile_id, fn %{"nodes" => nodes} = policy ->
        {node, others} = Map.pop!(nodes, "r:local.test-math")
        %{policy | "nodes" => Map.put(others, "r:local.not-test-math", node)}
      end)

      assert {:error, {:unknown_source_node, "r:local.test-math"}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    test "a head whose grant holds no ingress for the run's own reagent is a damaged head",
         %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)

      rewrite_grant!(
        ctx,
        profile_id,
        &update_in(&1, ["nodes", "r:local.test-math", "edges"], fn edges ->
          Map.delete(edges, "@ingress")
        end)
      )

      assert {:error, {:missing_ingress, "r:local.test-math"}} = own_load(ctx, ref)

      damaged_head!(ctx, ref, profile_id)
    end

    # A public profile row over a head that opens every call inert is no
    # grant a commit writes: the profile cannot root an authority, which
    # is the damaged profile admission names, never a damaged head.
    test "a profile and head that cannot root an authority is a damaged profile",
         %{ctx: ctx, ref: ref} do
      profile_id = own_profile_id(ctx)
      set_profile!(ctx, profile_id, kind: "public")

      assert {:error, {:invalid_profile, :public_requires_edge_only}} =
               own_load(ctx, ref, {:id, profile_id})

      failed_tool!(
        ctx,
        fn ->
          over_mcp(ctx, %{
            "reference" => ref,
            "function" => "api#run",
            "args" => %{},
            "profile" => profile_id
          })
        end,
        "The stored profile is damaged and cannot be used.",
        "corrupt"
      )
    end

    test "an entry index the store cannot give right now is unavailable, never a setup to make",
         %{ctx: ctx, ref: ref} do
      # The entry's registry row was read within its cache's minutes,
      # as by an earlier run; the cached row answers no run the index has
      # not caught up with.
      assert {:ok, _ref, _entry} = Opus.Admission.inspect_entry(ctx, ref)

      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(
          Context.actor(ctx),
          hd(Prima.EntryPath.base_prefix()),
          "local/r/test-math/0.1.0"
        )

      failed_tool!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
        "The entry index is catching up with its files — retry shortly",
        "unavailable"
      )
    end

    # The root's own row reads current from its cache and its profiles
    # answer; the store stops answering before the graph the consent is
    # judged against is read, so that graph cannot be given. The outage
    # keeps its class, whatever its subject's words, never an authority
    # error.
    test "a graph of reagents the store cannot give right now is unavailable, never a setup " <>
           "to make",
         %{ctx: ctx, ref: ref} do
      assert {:ok, _ref, _entry} = Opus.Admission.inspect_entry(ctx, ref)
      away_at_graph!("r:local.test-math")

      call = fn ->
        answer =
          over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}})

        Arca.Repo.query!(
          "ALTER TABLE storage_projection_roots_unavailable RENAME TO storage_projection_roots"
        )

        answer
      end

      failed_tool!(
        ctx,
        call,
        "The graph of reagents this run needs is unavailable — retry shortly",
        "unavailable"
      )
    end

    # SQLite keeps whatever bytes a text column is given, so a row written
    # outside the publish path can hold a release digest that is not text,
    # and the run's graph does not hash.
    test "an entry graph stored damaged is corrupt", %{ctx: ctx, ref: ref} do
      assert {1, _} =
               Arca.Repo.update_all(
                 from(c in Arca.Schemas.Entry,
                   where: c.athanor_id == ^ctx.athanor_id and c.name == "test-math"
                 ),
                 set: [release_digest: <<"sha256:", 0xFF, 0xFE>>]
               )

      failed_tool!(
        ctx,
        fn ->
          over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}})
        end,
        "The graph of reagents this run needs is stored damaged and cannot be used.",
        "corrupt"
      )

      # The reason names the run's own root, as admission holds it.
      before = started(ctx)

      assert Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => ref,
               "function" => "api#run",
               "args" => %{}
             }) == {:error, {:corrupt, {:entry_graph, ref}}}

      assert started(ctx) == before
    end

    test "a brain's grant reads unavailable, not a key to connect, while its graph is",
         %{ctx: _ctx} do
      n = System.unique_integer([:positive])
      user = "local|idp|graph-outage-#{n}"

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.create(Arca.Test.SuiteBoot.instance(), %{
          name: "Graph outage #{n}",
          slug: "graph-outage-#{n}",
          owner_user_id: user,
          created_by: user
        })

      {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
      # The athanor's Aqua runs on the shipped openai, its key bound
      # (`Cyfr.Test.SeedBundle`).
      ctx = PrismWeb.ConnCase.ready_athanor!(athanor.id, user)
      brain = Cyfr.Test.SeedBundle.local_unit!("r", "openai")
      {:ok, brain_name} = Prima.EntryRef.to_name_ref(brain.ref)

      agents = [
        %{
          "name" => "aqua",
          "type" => Aqua.Files.Agent.soul_type(),
          "brain_ref" => brain.ref
        }
      ]

      assert %{"aqua" => {:ready, _resolved}} = Aqua.model_status(ctx, agents)
      assert {:ok, _authority} = Opus.authority_for(ctx, :default, brain_name)

      # The entry index falls behind as the brain's load reads its
      # profiles: a turn's model call roots on that grant, and is refused
      # as any root's is while the index cannot catch up.
      behind_at_profiles!(ctx, brain_name, brain.rel)

      assert {:error, :projection_unavailable} = Opus.authority_for(ctx, :default, brain_name)
    end
  end

  # The run gate asks for readiness first, as a turn does: an athanor still
  # being filled is refused, its fill asked for, and nothing is admitted,
  # reserved or written. The same run in the same athanor, once filled,
  # starts, so nothing else refused it.
  describe "an athanor still being filled" do
    setup %{ctx: ctx} do
      {1, _} =
        Arca.Repo.update_all(
          from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
          set: [provisioned_at: nil]
        )

      Cyfr.Test.FillWatch.watch!(ctx.athanor_id)
    end

    test "execution.run answers not_provisioned, asks for the fill and starts nothing",
         %{ctx: ctx, ref: ref} do
      {executions, _attempts} = before = started(ctx)
      slots = slots(ctx)

      assert {:error, :not_provisioned} =
               Provider.handle("execution", ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => "api#run",
                 "args" => %{}
               })

      assert_receive {:fill_requested, _athanor_id, "first_need", _in_transaction}
      assert {started(ctx), slots(ctx)} == {before, slots}

      Sanctum.TestContext.ready!(ctx.athanor_id)

      Provider.handle("execution", ctx, %{
        "action" => "run",
        "reference" => ref,
        "function" => "api#run",
        "args" => %{}
      })

      assert elem(started(ctx), 0) == executions + 1
    end

    test "over MCP the run is unavailable in the turn's sentence, recorded so", %{
      ctx: ctx,
      ref: ref
    } do
      failed_tool!(
        ctx,
        fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
        "This athanor is still being prepared — retry shortly",
        "unavailable"
      )

      assert_receive {:fill_requested, _athanor_id, "first_need", _in_transaction}
    end

    # `run_stream` answers once its run is admitted, so a refusal at
    # admission answers the stream's caller as it answers a run's, in the
    # same words and class, leaves what the run's leaves (here, before any
    # row: nothing), and opens no stream.
    test "execution.run_stream answers the run's refusal and leaves what it leaves",
         %{ctx: ctx, ref: ref} do
      before = {started(ctx), slots(ctx)}
      args = %{"reference" => ref, "function" => "api#run", "args" => %{}}

      assert Provider.handle("execution", ctx, Map.put(args, "action", "run_stream")) ==
               {:error, :not_provisioned}

      assert_receive {:fill_requested, _athanor_id, "first_need", _in_transaction}, 5_000

      {answer, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          over_mcp(ctx, Map.put(args, "action", "run_stream"))
        end)

      refute Map.has_key?(answer, "error")

      assert {answer["result"]["isError"], answer["result"]["content"]} ==
               {true,
                [
                  %{
                    "type" => "text",
                    "text" => "This athanor is still being prepared — retry shortly"
                  }
                ]}

      assert {started(ctx), slots(ctx)} == before
    end
  end

  # A stream is admitted as a run is: its root reserves its invocation
  # budget, a refusal after its row is admitted leaves what a run's does,
  # and a stream nobody follows ends as the run it is.
  describe "a streamed root, as a run" do
    test "reserves the root's budget, which a child's charge stands on", %{ctx: ctx, ref: ref} do
      actor = Context.actor(ctx)
      stream_id = Opus.Record.generate_id()

      for shape <- [[], [execution_id: stream_id, root_execution_id: stream_id]] do
        {:ok, %{authority: authority, stamp: stamp, profile: profile}} =
          Opus.Admission.authority_and_stamp_for(ctx, :default, ref)

        opts =
          shape ++
            [
              authority: authority,
              activation_stamp: stamp,
              activation_digest: stamp.activation_digest,
              profile_id: profile.id
            ]

        {:ok, {admitted, _endpoint, _opts}, id} =
          Opus.Dispatch.admit(ctx, ref, @call, opts)

        %{current_attempt: attempt} = Arca.Repo.get!(Arca.Schemas.Execution, id)
        budget = authority.budget.id

        assert %{root_execution_id: ^id, charged: 0, released_at: nil} =
                 Arca.BudgetReservations.lookup(actor, budget),
               inspect(shape)

        # A child's charge, under the root's attempt, stands on it.
        assert Arca.BudgetReservations.charge(
                 actor,
                 budget,
                 %{id: "chg_#{id}", attempt: attempt},
                 1
               ) ==
                 :ok,
               inspect(shape)

        _closed = Opus.Attempt.refuse(admitted.attempt, "test over")
      end
    end

    test "refused after its row is admitted, it leaves what a refused run leaves", %{
      ctx: ctx,
      ref: ref
    } do
      # Over the consented max_request_size: refused once the row stands,
      # before any runner reads its args.
      args = %{
        "reference" => ref,
        "function" => "api#run",
        "args" => %{"trap" => String.duplicate("x", 1_100_000)}
      }

      {run, run_rows} = refused_with(ctx, Map.put(args, "action", "run"))
      {stream, stream_rows} = refused_with(ctx, Map.put(args, "action", "run_stream"))

      assert {:error, _refusal} = run
      assert stream == run
      assert stream_rows == run_rows
    end

    test "a stream nobody follows ends as its run, its reservation as a run's", %{
      ctx: ctx,
      ref: ref
    } do
      args = %{"reference" => ref, "function" => "api#run", "args" => %{}}

      {:ok, %{execution_id: streamed}} =
        Provider.handle("execution", ctx, Map.put(args, "action", "run_stream"))

      {:ok, %{execution_id: ran}} =
        Provider.handle("execution", ctx, Map.put(args, "action", "run"))

      Prima.Test.Wait.wait_until(fn -> terminal?(streamed) end, 30_000, "the streamed run's end")

      assert left_behind(streamed) == left_behind(ran)
    end
  end

  # What a call refused after admission leaves in the athanor: its answer,
  # and each execution row it wrote with its reservation, compared by
  # what is not an id or a time.
  defp refused_with(ctx, args) do
    before = Arca.Repo.all(from(e in Arca.Schemas.Execution, select: e.id))
    {answer, _log} = ExUnit.CaptureLog.with_log(fn -> Provider.handle("execution", ctx, args) end)

    ids =
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.id not in ^before, select: e.id))

    Enum.each(ids, fn id ->
      Prima.Test.Wait.wait_until(fn -> terminal?(id) end, 30_000, "the refused run's end")
    end)

    {answer, Enum.map(ids, &left_behind/1)}
  end

  defp terminal?(id),
    do:
      Arca.Repo.get!(Arca.Schemas.Execution, id).status in Arca.Schemas.Execution.terminal_statuses()

  defp left_behind(id) do
    row = Arca.Repo.get!(Arca.Schemas.Execution, id)

    reservation =
      Arca.Repo.one(
        from(r in Arca.Schemas.BudgetReservation,
          where: r.root_execution_id == ^id,
          select: %{cap: r.cap, charged: r.charged, released: not is_nil(r.released_at)}
        )
      )

    charges =
      Arca.Repo.aggregate(
        from(c in Arca.Schemas.BudgetCharge,
          join: r in Arca.Schemas.BudgetReservation,
          on: r.id == c.reservation_id,
          where: r.root_execution_id == ^id
        ),
        :count
      )

    attempts =
      Arca.Repo.all(
        from(a in Arca.Schemas.ExecutionAttempt, where: a.execution_id == ^id, select: a.state)
      )

    %{
      status: row.status,
      error: {row.error_class, row.error_message},
      kind: row.kind,
      reference: row.reference,
      attempts: attempts,
      reservation: reservation,
      charges: charges
    }
  end

  # The execution slots the context's athanor holds.
  defp slots(ctx),
    do:
      Map.get(
        Prima.Slots.status(Opus.Slots).keys,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id),
        0
      )

  # What an MCP client receives for `tools/call` of `execution.run`, or the
  # action `args` names, with `args`: the JSON-RPC body the transport writes for the router's answer.
  defp over_mcp(ctx, args) do
    message = %Prima.MCP.Message{
      type: :request,
      id: 1,
      method: "tools/call",
      params: %{"name" => "execution", "arguments" => Map.put_new(args, "action", "run")}
    }

    case Emissary.MCP.Router.dispatch(ctx, message) do
      {:ok, result} -> Prima.MCP.Message.encode_result(1, result)
      {:error, code, text} -> Prima.MCP.Message.encode_error(1, code, text)
      {:error, code, text, data} -> Prima.MCP.Message.encode_error(1, code, text, data)
    end
  end

  # `call` answers an MCP client the JSON-RPC error `code` with `sentence`;
  # the gate records the call admitted and failed in `class`; nothing reads
  # the refusal as a reason the refusal table does not know; and nothing
  # starts.
  defp rpc_error!(ctx, call, code, sentence, class) do
    before = started(ctx)
    {answer, log} = ExUnit.CaptureLog.with_log(call)

    # Read with the tool result beside it, so a call answered as a failed
    # tool result shows what it said.
    assert {answer["error"], answer["result"]["content"]} ==
             {%{"code" => code, "message" => sentence}, nil}

    assert decided(ctx) == [{"admitted", "failed", class}]
    refute log =~ "Prima.Refusal"
    assert started(ctx) == before
  end

  # An `execution.run` of `ref` answers an MCP client the run's own head
  # damaged, naming its profile `profile_id` (`rpc_error!/5`).
  defp damaged_head!(ctx, ref, profile_id) do
    rpc_error!(
      ctx,
      fn -> over_mcp(ctx, %{"reference" => ref, "function" => "api#run", "args" => %{}}) end,
      -33104,
      "This consent is damaged and cannot be used — revoke profile " <>
        "#{profile_id} and grant it again.",
      "corrupt"
    )
  end

  # The consent loader's own answer for the root of `ref` under
  # `selector`, asked with what admission asks it with (the profile, the
  # verified entry graph and the live shape), before admission answers
  # it.
  defp own_load(ctx, ref, selector \\ :default) do
    {:ok, name_ref} = Prima.EntryRef.to_name_ref(ref)
    {:ok, candidates} = Sanctum.Consent.profiles(ctx, name_ref)
    {:ok, profile} = Prima.Authority.RootSelect.select(candidates, selector)
    {:ok, entry, _ref} = Compendium.Entry.resolve_entry(ctx, ref)

    shape =
      case Sanctum.Consent.ShapeDerivation.live_digest(ctx, profile.source_ref) do
        {:ok, digest} -> digest
        {:error, _} -> nil
      end

    Sanctum.Consent.Loader.load_root(ctx, profile,
      live: Compendium.resolve_verified_activation(ctx, entry),
      live_shape_digest: shape
    )
  end

  # The head of `profile_id` with its grant rewritten by `fun` (the stored
  # policy decoded in, the policy to store out), stored with its own
  # digest, so the grant's bytes still match it.
  defp rewrite_grant!(ctx, profile_id, fun) do
    {:ok, head} = Sanctum.Consent.head_consent(ctx, profile_id)
    policy = head.resolved_policy |> Jason.decode!() |> fun.() |> Jason.encode!()

    :ok =
      ConsentFixtures.hand_edit_head!(ctx, profile_id,
        resolved_policy: policy,
        blob_digest: Prima.Digest.sha256(policy)
      )
  end

  # `call` answers an MCP client a failed tool result whose one text block
  # is `sentence`, never a JSON-RPC error; the gate records the call
  # admitted and failed in `class`; nothing reads the refusal as a reason
  # the refusal table does not know; and nothing starts.
  defp failed_tool!(ctx, call, sentence, class) do
    before = started(ctx)
    {answer, log} = ExUnit.CaptureLog.with_log(call)

    refute Map.has_key?(answer, "error")
    assert answer["result"]["isError"] == true
    assert answer["result"]["content"] == [%{"type" => "text", "text" => sentence}]
    assert decided(ctx) == [{"admitted", "failed", class}]
    refute log =~ "Prima.Refusal"
    assert started(ctx) == before
  end

  # The gate's decisions on `execution.run` in the context's athanor.
  defp decided(ctx) do
    Arca.Repo.all(
      from(d in Arca.Schemas.DecisionLog,
        where: d.athanor_id == ^ctx.athanor_id and d.tool == "execution" and d.action == "run",
        select: {d.admission, d.completion, d.completion_class}
      )
    )
  end

  # What has started in the context's athanor: its execution rows and
  # their attempts.
  defp started(ctx) do
    {Arca.Repo.aggregate(
       from(e in Arca.Schemas.Execution, where: e.athanor_id == ^ctx.athanor_id),
       :count
     ),
     Arca.Repo.aggregate(
       from(a in Arca.Schemas.ExecutionAttempt, where: a.athanor_id == ^ctx.athanor_id),
       :count
     )}
  end

  # The profile the bootstrap minted for the setup's reagent.
  defp own_profile_id(ctx) do
    {:ok, [%{id: id}]} = Sanctum.Consent.profiles(ctx, "r:local.test-math")
    id
  end

  # A profile row written as no writer of the table would.
  defp set_profile!(ctx, id, changes) do
    {1, _} =
      Arca.Repo.update_all(
        from(p in Arca.Schemas.Profile, where: p.athanor_id == ^ctx.athanor_id and p.id == ^id),
        set: changes
      )
  end

  # A root of the person's own whose edge to `@lender` selects the key the
  # lender's own profile binds, labelled `default`; both grants admit a
  # run over the API. Answers the root's reference.
  defp lending_root!(ctx) do
    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "lent-root",
          version: "0.1.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    root = "r:local.lent-root"
    limits = Prima.Test.AuthorityFixtures.limits_map()
    lender_key = Prima.Authority.Blob.binding_key(@lender, "@ingress", nil)

    lender_policy =
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @lender => %{
            "limits" => limits,
            "edges" => %{
              "@ingress" => %{
                "vault" => %{
                  "entry_id" => "vault-lend-key",
                  "binding_digest" => "sha256:lend-key",
                  "scope" => "athanor",
                  "destination" => %{"hosts" => ["api.example.com"], "scheme" => "https"},
                  "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
                  "projection" => %{"fields" => %{"KEY" => "KEY"}, "scopes" => []},
                  "binding_key" => lender_key
                }
              }
            }
          }
        }
      })

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof-lend-key",
          kind: :owner,
          source_ref: @lender,
          label: "default",
          status: :active
        },
        %{
          id: "consent-lend-key",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape-lend-key",
          commit_digest: "sha256:commit-lend-key",
          resolved_policy: lender_policy,
          activation: %{@lender => "sha256:act-lend-key"},
          vault_refs: [
            %{
              binding_key: lender_key,
              vault_entry_id: "vault-lend-key",
              binding_digest: "sha256:lend-key"
            }
          ]
        }
      )

    root_policy =
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          root => %{
            "limits" => limits,
            "edges" => %{
              "@ingress" => %{},
              @lender => %{"vault" => %{"via" => %{"label" => "default"}}}
            }
          },
          @lender => %{"limits" => limits, "edges" => %{}}
        }
      })

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof-lent-root",
          kind: :owner,
          source_ref: root,
          label: "default",
          status: :active
        },
        %{
          id: "consent-lent-root",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape-lent-root",
          commit_digest: "sha256:commit-lent-root",
          resolved_policy: root_policy,
          activation: %{root => entry.release_digest},
          vault_refs: [
            %{
              binding_key: Prima.Authority.Blob.binding_key(root, @lender, nil),
              via_label: "default",
              binding_digest: nil
            }
          ]
        }
      )

    root <> ":0.1.0"
  end

  # A root of the person's own whose head binds one entry on two edges,
  # its ingress and its edge to `@lender`, under two binding digests, its
  # stored bindings the same two. Answers the root's reference.
  defp bound_twice_root!(ctx) do
    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "twice-root",
          version: "0.1.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    root = "r:local.twice-root"
    limits = Prima.Test.AuthorityFixtures.limits_map()
    ingress_key = Prima.Authority.Blob.binding_key(root, "@ingress", nil)
    edge_key = Prima.Authority.Blob.binding_key(root, @lender, nil)

    vault = fn binding_key, digest ->
      %{
        "entry_id" => "vault-twice",
        "binding_digest" => digest,
        "scope" => "athanor",
        "destination" => %{"hosts" => ["api.example.com"], "scheme" => "https"},
        "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"},
        "projection" => %{"fields" => %{"KEY" => "KEY"}, "scopes" => []},
        "binding_key" => binding_key
      }
    end

    policy =
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          root => %{
            "limits" => limits,
            "edges" => %{
              "@ingress" => %{"vault" => vault.(ingress_key, "sha256:twice-one")},
              @lender => %{"vault" => vault.(edge_key, "sha256:twice-two")}
            }
          },
          @lender => %{"limits" => limits, "edges" => %{}}
        }
      })

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof-twice-root",
          kind: :owner,
          source_ref: root,
          label: "default",
          status: :active
        },
        %{
          id: "consent-twice-root",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape-twice-root",
          commit_digest: "sha256:commit-twice-root",
          resolved_policy: policy,
          activation: %{root => entry.release_digest},
          vault_refs:
            for {key, digest} <- [
                  {ingress_key, "sha256:twice-one"},
                  {edge_key, "sha256:twice-two"}
                ] do
              %{
                binding_key: key,
                vault_entry_id: "vault-twice",
                binding_digest: digest
              }
            end
        }
      )

    root <> ":0.1.0"
  end

  # `table` stops answering once the head `consent_id` names is read whole
  # (its `consent_vault_refs`, the last read of that head), before what
  # follows it. The router runs a tool call on a task of this test's, so
  # the read is this process's or one it started.
  defp away_after_head!(table, consent_id) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if test in [self() | Process.get(:"$callers", [])] and
               meta[:source] == "consent_vault_refs" and
               consent_id in (meta[:params] || []) do
            :telemetry.detach(handler)
            Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The entry index's standing (`storage_projection_roots`) stops
  # answering between a root's inspection and its graph. After `source`'s
  # profiles are read, the inspection reads the standing twice, its
  # barrier and its acknowledged epoch, and answers the row it cached at
  # that epoch; the next read is the graph's own barrier
  # (`Compendium.Activation.resolve_verified/2`). The router runs a tool
  # call on a task of this test's, so the reads are this process's or one
  # it started.
  defp away_at_graph!(source) do
    test = self()
    handler = {__MODULE__, make_ref()}
    # 0 until the profiles are read, then 1 plus the standing's reads.
    seen = :counters.new(1, [])

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if test in [self() | Process.get(:"$callers", [])] do
            cond do
              meta[:source] == "profiles" and source in (meta[:params] || []) ->
                :counters.put(seen, 1, 1)

              meta[:source] == "storage_projection_roots" and :counters.get(seen, 1) > 0 ->
                :counters.add(seen, 1, 1)

                if :counters.get(seen, 1) == 3 do
                  :telemetry.detach(handler)

                  Arca.Repo.query!(
                    "ALTER TABLE storage_projection_roots " <>
                      "RENAME TO storage_projection_roots_unavailable"
                  )
                end

              true ->
                :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The athanor's entry index falls behind (`Arca.StorageProjectionChanges`
  # leaves a change of the unit `unit_key` whose bytes are still moving)
  # the moment `source`'s profiles are read, by the test or a task it
  # started, and stays behind.
  defp behind_at_profiles!(ctx, source, unit_key) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if test in [self() | Process.get(:"$callers", [])] and
               meta[:source] == "profiles" and source in (meta[:params] || []) do
            :telemetry.detach(handler)

            {:ok, _pending} =
              Arca.StorageProjectionChanges.begin_edit(
                Context.actor(ctx),
                hd(Prima.EntryPath.base_prefix()),
                unit_key
              )
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # ============================================================================
  # Execution Tool - List Action
  # ============================================================================

  describe "execution tool - list action" do
    test "returns empty list initially", %{ctx: ctx} do
      {:ok, result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert result.executions == []
      assert result.count == 0
    end

    test "returns executions after running", %{ctx: ctx, ref: ref} do
      # A run the guest traps on fails.
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Now list should show the failed record
      {:ok, result} = Provider.handle("execution", ctx, %{"action" => "list"})

      assert result.count >= 1
      execution = hd(result.executions)
      assert is_binary(execution.execution_id)
      assert execution.status == "failed"
    end

    test "filters by status", %{ctx: ctx, ref: ref} do
      # One run the guest traps on, which fails, and one it answers, which
      # completes.
      for args <- [%{"trap" => true}, %{}] do
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => args
        })
      end

      {:ok, failed_result} =
        Provider.handle("execution", ctx, %{"action" => "list", "status" => "failed"})

      assert [%{status: "failed"}] = failed_result.executions

      {:ok, completed_result} =
        Provider.handle("execution", ctx, %{"action" => "list", "status" => "completed"})

      assert [%{status: "completed"}] = completed_result.executions

      # Filter by running (should be empty since execution finishes quickly)
      {:ok, running_result} =
        Provider.handle("execution", ctx, %{"action" => "list", "status" => "running"})

      assert running_result.count == 0
    end

    test "cancelled is a filter the gate admits, answering only the athanor's cancelled rows" do
      ctx = Sanctum.TestContext.local() |> Sanctum.TestContext.via(:api)
      now = NaiveDateTime.utc_now()
      [cancelled, running, foreign] = for _ <- 1..3, do: Prima.UUID7.execution_id()

      reference = "r:local.filter:1.0.0"

      for {id, status, athanor} <- [
            {cancelled, "cancelled", ctx.athanor_id},
            {running, "running", ctx.athanor_id},
            {foreign, "cancelled", ctx.athanor_id <> "_other"}
          ] do
        {1, _} =
          Arca.Repo.insert_all("executions", [
            %{
              id: id,
              root_execution_id: id,
              athanor_id: athanor,
              user_id: ctx.user_id,
              reference: reference,
              started_at: now,
              status: status
            }
          ])
      end

      assert {:ok, %{count: 1, executions: [%{execution_id: ^cancelled, status: "cancelled"}]}} =
               Sanctum.Gate.call_external("execution", ctx, %{
                 "action" => "list",
                 "status" => "cancelled"
               })
    end

    test "respects limit parameter", %{ctx: ctx, ref: ref} do
      for _ <- 1..3 do
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })
      end

      {:ok, result} = Provider.handle("execution", ctx, %{"action" => "list", "limit" => 2})
      assert result.count <= 2
    end
  end

  # ============================================================================
  # Execution Tool - Logs Action
  # ============================================================================

  describe "execution tool - logs action" do
    test "returns logs for execution", %{ctx: ctx, ref: ref} do
      # A run the guest traps on fails.
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      {:ok, logs_result} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => execution_id
        })

      assert logs_result.execution_id == execution_id
      assert logs_result.status == "failed"

      # The text names the reference and shows the input as JSON, never
      # as Elixir terms.
      assert logs_result.logs =~
               "\nReference: #{logs_result.reference}\n\nInput:\n" <>
                 Jason.encode!(logs_result.input) <> "\n"

      refute logs_result.logs =~ "%{"
      refute logs_result.logs =~ "=>"
    end

    test "a run that has not ended reads no duration, as the list's column does",
         %{ctx: ctx} do
      record = Opus.Record.new(ctx, "r:local.open:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(ctx, record)

      {:ok, %{logs: logs}} =
        Provider.handle("execution", ctx, %{"action" => "logs", "execution_id" => record.id})

      assert logs =~ "\nCompleted: N/A\nDuration: -\n"
    end

    test "returns error for non-existent execution", %{ctx: ctx} do
      # Typed at the provider; every boundary renders it to one sentence.
      {:error, reason} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => "exec_nonexistent"
        })

      assert reason == {:not_found, "Execution", "exec_nonexistent"}
      assert Prima.Refusal.message(reason) =~ "not found"
    end
  end

  # Logs, cancel and retry read the run's record, which needs
  # `:storage_read` beside the operations' `:execute`. A caller without
  # it, and a caller inside a running reagent, is told so before any row
  # is read, the same for its own run, an unknown id and another athanor's
  # run, and nothing is cancelled.
  describe "execution tool - reading a run without storage_read" do
    test "logs, cancel and retry name the permission whatever the id", %{ctx: ctx} do
      own = Opus.Record.new(ctx, "r:local.reader:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(ctx, own)

      other = %{ctx | athanor_id: ctx.athanor_id <> "_other", user_id: ctx.user_id <> "_other"}
      Arca.Test.Actor.athanor!(other.athanor_id)
      foreign = Opus.Record.new(other, "r:local.reader:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(other, foreign)

      execute_only = %{ctx | permissions: MapSet.new([:execute])}
      guest = Context.enter_guest(execute_only)
      ids = [own.id, "exec_nonexistent", foreign.id]

      for {caller, refusal} <- [
            {execute_only, {:missing_permission, :storage_read}},
            {guest, {:guest_plane, :storage_read}}
          ],
          action <- ["logs", "cancel", "retry"],
          id <- ids do
        assert Provider.handle("execution", caller, %{
                 "action" => action,
                 "execution_id" => id
               }) == {:error, refusal},
               "#{caller.plane} #{action} #{id}"
      end

      # What an outside caller reads: the gate answers the refusal as a
      # JSON-RPC error in the permission's words.
      for id <- ids do
        answer = over_mcp(execute_only, %{"action" => "logs", "execution_id" => id})

        assert {answer["error"], answer["result"]} ==
                 {%{
                    "code" => -33004,
                    "message" => "Unauthorized: missing required permission 'storage_read'"
                  }, nil},
               id
      end

      assert %Prima.Refusal{
               class: :forbidden,
               message:
                 "Unauthorized: missing required permission 'storage_read' " <>
                   "(\"Read files, runs and logs\" on the API Keys form; " <>
                   "API key does not include this scope — recreate with --scope storage_read)"
             } = Sanctum.Refusals.classify({:missing_permission, :storage_read}, :api_key)

      assert ["running", "running"] =
               Arca.Repo.all(
                 from(e in "executions", where: e.id in ^[own.id, foreign.id], select: e.status)
               )

      # With the permission, another athanor's run reads as an unknown one.
      for id <- ["exec_nonexistent", foreign.id] do
        assert Provider.handle("execution", ctx, %{"action" => "logs", "execution_id" => id}) ==
                 {:error, {:not_found, "Execution", id}}
      end
    end
  end

  # ============================================================================
  # Execution Tool - Cancel Action
  # ============================================================================

  describe "execution tool - cancel action" do
    test "returns error for non-existent execution", %{ctx: ctx} do
      {:error, reason} =
        Provider.handle("execution", ctx, %{
          "action" => "cancel",
          "execution_id" => "exec_nonexistent"
        })

      assert reason == {:not_found, "Execution", "exec_nonexistent"}
      assert Prima.Refusal.message(reason) =~ "not found"
    end

    test "returns error for failed execution", %{ctx: ctx, ref: ref} do
      # A run the guest traps on fails.
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      # Try to cancel the failed execution
      {:error, msg} =
        Provider.handle("execution", ctx, %{
          "action" => "cancel",
          "execution_id" => execution_id
        })

      assert err_msg(msg) =~ "already completed" or err_msg(msg) =~ "already failed" or
               err_msg(msg) =~ "not cancellable" or
               msg =~ "cancelled"
    end
  end

  # ============================================================================
  # A Damaged Execution Row
  # ============================================================================

  describe "an execution row stored damaged" do
    # A row its writer admitted, then given a kind outside the set the
    # row's writers stamp: every read of it is refused as damage.
    setup %{ctx: ctx} do
      record = Opus.Record.new(ctx, "r:local.damaged:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(ctx, record)

      {1, _} =
        from(e in "executions", where: e.id == ^record.id)
        |> Arca.Repo.update_all(set: [kind: "widget"])

      {:ok, damaged: record.id}
    end

    @tag capture_log: true
    test "list answers the corrupt refusal", %{ctx: ctx, damaged: id} do
      assert {:error, {:corrupt, {:execution, ^id}} = reason} =
               Provider.handle("execution", ctx, %{"action" => "list"})

      assert_damaged_record(reason)

      assert {:error, {:corrupt, {:execution, ^id}}} =
               Provider.handle("execution", ctx, %{"action" => "list", "root_execution_id" => id})
    end

    @tag capture_log: true
    test "logs answer the corrupt refusal, in chain and out", %{ctx: ctx, damaged: id} do
      for lineage <- [%{}, %{"root_execution_id" => id}] do
        assert {:error, {:corrupt, {:execution, ^id}} = reason} =
                 Provider.handle(
                   "execution",
                   ctx,
                   Map.merge(%{"action" => "logs", "execution_id" => id}, lineage)
                 )

        assert_damaged_record(reason)
      end

      for uri <- ["opus://executions/#{id}", "opus://executions/#{id}/logs"] do
        assert {:error, {:corrupt, {:execution, ^id}}} = read(ctx, uri)
      end
    end

    @tag capture_log: true
    test "a cancel, in chain and out, answers the corrupt refusal and cancels nothing",
         %{ctx: ctx, damaged: id} do
      for lineage <- [%{"root_execution_id" => id}, %{}] do
        assert {:error, {:corrupt, {:execution, ^id}} = reason} =
                 Provider.handle(
                   "execution",
                   ctx,
                   Map.merge(%{"action" => "cancel", "execution_id" => id}, lineage)
                 )

        assert_damaged_record(reason)
      end

      assert ["running"] =
               Arca.Repo.all(from(e in "executions", where: e.id == ^id, select: e.status))
    end

    # The chain is judged before the row is read: a caller in another
    # chain hears what an intact stranger's row answers, never the damage.
    @tag capture_log: true
    test "outside the caller's chain it answers as any stranger's row does",
         %{ctx: ctx, damaged: id} do
      root = Opus.Record.new(ctx, "r:local.caller:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(ctx, root)
      intact = Opus.Record.new(ctx, "r:local.stranger:1.0.0", @call, function: "api#run")
      :ok = Opus.Record.write_started(ctx, intact)
      lineage = %{"root_execution_id" => root.id}

      for action <- ["logs", "cancel"], stranger <- [intact.id, id] do
        assert Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(%{"action" => action, "execution_id" => stranger}, lineage)
               ) == {:error, "Execution not found in this chain: #{stranger}"},
               "#{action} #{stranger}"
      end

      assert {:ok, %{executions: [%{execution_id: listed}]}} =
               Provider.handle("execution", ctx, Map.put(lineage, "action", "list"))

      assert listed == root.id

      assert ["running", "running"] =
               Arca.Repo.all(
                 from(e in "executions", where: e.id in ^[id, intact.id], select: e.status)
               )
    end
  end

  # ============================================================================
  # A Turn's Chain
  # ============================================================================

  describe "a call from a turn" do
    # Two runs a turn started, each a root naming its turn, a child one of
    # them started, which names the turn too; and, in the same athanor, a
    # run another turn started and a run no turn started. The turn's
    # lineage is the one the gate stamps (`Sanctum.Dispatch`).
    setup %{ctx: ctx} do
      first = turn_run!(ctx, turn_id: "turn_scope")
      second = turn_run!(ctx, turn_id: "turn_scope")

      child =
        Opus.Record.new(ctx, "r:local.child:1.0.0", @call,
          function: "api#run",
          parent_execution_id: first.id,
          root_execution_id: first.id
        )

      {:ok, grant} = Opus.Record.inherited_grant(ctx.instance, ctx.athanor_id, first.id)
      :ok = Opus.Record.write_started(ctx, child, grant: grant)

      lineage = %{
        "turn_id" => "turn_scope",
        "fence" => 1,
        "step_id" => "step_scope",
        "thread_id" => "thread_scope"
      }

      {:ok,
       lineage: lineage,
       mine: [first.id, second.id, child.id],
       others: [turn_run!(ctx, turn_id: "turn_other").id, turn_run!(ctx, []).id]}
    end

    test "logs and cancel of another run in the athanor are refused as outside the chain",
         %{ctx: ctx, lineage: lineage, mine: mine, others: others} do
      for action <- ["logs", "cancel"], other <- others do
        assert Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(%{"action" => action, "execution_id" => other}, lineage)
               ) == {:error, "Execution not found in this chain: #{other}"},
               "#{action} #{other}"
      end

      # The turn's own runs, and what they started, are its to read.
      for id <- mine do
        assert {:ok, %{execution_id: ^id}} =
                 Provider.handle(
                   "execution",
                   ctx,
                   Map.merge(%{"action" => "logs", "execution_id" => id}, lineage)
                 )
      end

      assert ["running"] ==
               Arca.Repo.all(
                 from(e in "executions", where: e.id in ^(mine ++ others), select: e.status)
               )
               |> Enum.uniq()
    end

    test "list lists the turn's runs and their descendants and nothing else",
         %{ctx: ctx, lineage: lineage, mine: mine} do
      assert {:ok, %{executions: listed}} =
               Provider.handle("execution", ctx, Map.put(lineage, "action", "list"))

      assert Enum.sort(for(%{execution_id: id} <- listed, do: id)) == Enum.sort(mine)
    end

    test "list lists the turn's runs when the athanor's newer runs outnumber its limit",
         %{ctx: ctx, lineage: lineage, mine: mine} do
      # Newer than every run of the turn, and as many as the limit takes.
      for _ <- mine, do: turn_run!(ctx, [])

      assert {:ok, %{executions: listed}} =
               Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(lineage, %{"action" => "list", "limit" => length(mine)})
               )

      assert Enum.sort(for(%{execution_id: id} <- listed, do: id)) == Enum.sort(mine)
    end

    test "an in-chain call carrying no lineage is refused, never shown the athanor's runs",
         %{ctx: ctx, mine: mine, others: others} do
      guest = Context.enter_guest(ctx)

      assert {:error, "Executions are listed in the calling chain, and this call names none"} =
               Provider.handle("execution", guest, %{"action" => "list"})

      for action <- ["logs", "cancel"], id <- mine ++ others do
        assert {:error, _refused} =
                 Provider.handle("execution", guest, %{"action" => action, "execution_id" => id})
      end

      # The external plane keeps the athanor-wide view.
      assert {:ok, %{count: 5}} = Provider.handle("execution", ctx, %{"action" => "list"})
    end
  end

  defp turn_run!(ctx, opts) do
    record = Opus.Record.new(ctx, @test_ref, @call, [function: "api#run"] ++ opts)
    :ok = Opus.Record.write_started(ctx, record)
    record
  end

  defp assert_damaged_record(reason) do
    assert %Prima.Refusal{class: :corrupt, message: "The stored execution record is damaged."} =
             Prima.Refusal.classify(reason)
  end

  # ============================================================================
  # Slot status
  # ============================================================================

  describe "execution tool - slot status" do
    test "a platform administrator's status names no athanor: the instance's totals and the focused athanor's count alone" do
      admin_ctx = %{Sanctum.TestContext.local(:api) | platform_admin: true}

      {:ok, result} = Provider.handle("execution", admin_ctx, %{"action" => "status"})

      refute Map.has_key?(result, :keys), "execution.status named the executing athanors"
      refute Map.has_key?(result, :holders), "execution.status named the slots' holders"
      refute Map.has_key?(result, :unreaped), "execution.status named the penalised athanors"
      assert is_integer(result.key_active)
      assert is_integer(result.key_unreaped)
      assert is_integer(result.key_max)
    end

    test "a member's status names no other athanor's unreaped kills, only its own count", %{
      ctx: ctx
    } do
      foreign = "ath_unreaped_" <> Integer.to_string(System.unique_integer([:positive]))
      key = Opus.Attempt.slot_key(ctx.instance, foreign)
      on_exit(fn -> Prima.Test.Slots.clear_unreaped(Opus.Slots, key) end)
      {:ok, 1} = Prima.Slots.note_unreaped(Opus.Slots, key, "exec_foreign_kill")

      {:ok, result} = Provider.handle("execution", ctx, %{"action" => "status"})

      refute inspect(result) =~ foreign
      assert result.key_unreaped == 0
    end

    test "no one releases every athanor's slots: the action is unknown, and offered to no one",
         %{ctx: ctx} do
      admin_ctx = %{Sanctum.TestContext.local(:api) | platform_admin: true}

      for caller <- [ctx, admin_ctx] do
        assert {:error,
                %Prima.Refusal{
                  stage: :admission,
                  reason: {:unknown_action, "execution.force_release"}
                }} =
                 Sanctum.Gate.call_external("execution", caller, %{"action" => "force_release"})
      end

      [tool] =
        Sanctum.Visibility.filter_for_context(
          Enum.filter(Sanctum.Catalog.list_tools(), &(&1["name"] == "execution")),
          ctx
        )

      refute "force_release" in get_in(tool, ["inputSchema", "properties", "action", "enum"])
    end
  end

  # ============================================================================
  # Permission Gates
  #
  # Tests that restricted (non-admin) contexts are properly gated on actions
  # that require elevated permissions, while still allowing general actions.
  # ============================================================================

  describe "permission gates" do
    setup do
      restricted_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "restricted_user",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: MapSet.new([:execute]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      no_execute_ctx = %Context{
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "no_exec_user",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: MapSet.new([:entry_read]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, restricted_ctx: restricted_ctx, no_execute_ctx: no_execute_ctx}
    end

    test "non-admin user can still run executions", %{restricted_ctx: restricted_ctx, ref: ref} do
      # The run action is open to all authenticated users: through the
      # dispatcher, where a permission refusal would come from (the handler
      # alone refuses nothing on permission), the call is admitted and then
      # refused for its athanor's state alone — this athanor is not filled.
      assert {:error, :not_provisioned} =
               Sanctum.Gate.call_external("execution", restricted_ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => "api#run",
                 "args" => %{}
               })
    end

    test "non-admin user can list their own executions", %{restricted_ctx: restricted_ctx} do
      {:ok, result} = Provider.handle("execution", restricted_ctx, %{"action" => "list"})
      assert is_list(result.executions)
      assert is_integer(result.count)
    end

    test "execution.status denied without :execute permission", %{no_execute_ctx: no_execute_ctx} do
      # Through the dispatcher — the :execute gate lives in the action
      # annotation, enforced by the catalog, not in the handler.
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :execute}}} =
               Sanctum.Gate.call_external("execution", no_execute_ctx, %{
                 "action" => "status"
               })
    end

    test "execution.cancel denied without :execute permission", %{no_execute_ctx: no_execute_ctx} do
      assert {:error, %Prima.Refusal{stage: :admission, reason: {:missing_permission, :execute}}} =
               Sanctum.Gate.call_external("execution", no_execute_ctx, %{
                 "action" => "cancel",
                 "execution_id" => "exec_nonexistent"
               })
    end

    test "execution.status allowed with :execute permission", %{restricted_ctx: restricted_ctx} do
      {:ok, result} = Provider.handle("execution", restricted_ctx, %{"action" => "status"})
      assert is_map(result)
    end
  end

  # ============================================================================
  # Verify Block
  # ============================================================================

  describe "execution tool - verify block" do
    test "verify block is included in tool schema" do
      tools = Provider.tools()
      tool = Enum.find(tools, &(&1.name == "execution"))

      for action <- ["run", "run_stream"] do
        verify_schema = action_schema(tool, action)["properties"]["verify"]
        assert verify_schema != nil
        assert verify_schema["type"] == "object"
        assert verify_schema["properties"]["identity"]["type"] == "string"
        assert verify_schema["properties"]["issuer"]["type"] == "string"
        assert verify_schema["additionalProperties"] == false
      end
    end

    test "accepts verify block with identity and issuer", %{ctx: ctx, ref: ref} do
      # The run completes, so the verify block refused nothing.
      assert {:ok, %{status: "completed", result: %{"ran" => true}}} =
               Provider.handle("execution", ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => "api#run",
                 "args" => %{},
                 "verify" => %{
                   "identity" => "test@example.com",
                   "issuer" => "https://github.com/login/oauth"
                 }
               })
    end

    test "verify block is optional", %{ctx: ctx, ref: ref} do
      assert {:ok, %{status: "completed", result: %{"ran" => true}}} =
               Provider.handle("execution", ctx, %{
                 "action" => "run",
                 "reference" => ref,
                 "function" => "api#run",
                 "args" => %{}
               })
    end
  end

  # ============================================================================
  # Reference Digest
  #
  # The reference digest is computed from WASM bytes before execution, so a
  # run that fails as it runs still records it.
  # ============================================================================

  describe "execution tool - reference digest" do
    test "returns reference_digest in failed record", %{ctx: ctx, ref: ref} do
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      {:ok, logs_result} =
        Provider.handle("execution", ctx, %{
          "action" => "logs",
          "execution_id" => execution_id
        })

      assert logs_result.reference_digest != nil
      assert String.starts_with?(logs_result.reference_digest, "sha256:")
    end

    test "digest is consistent for same WASM bytes", %{ctx: ctx, ref: ref} do
      # Run two executions with same WASM
      _result1 =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })

      _result2 =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })

      # List both executions and check their digests via logs
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 2

      digests =
        Enum.map(list_result.executions, fn exec ->
          {:ok, logs} =
            Provider.handle("execution", ctx, %{
              "action" => "logs",
              "execution_id" => exec.execution_id
            })

          logs.reference_digest
        end)

      # All digests should be the same since they use the same WASM bytes
      assert Enum.uniq(digests) |> length() == 1
    end
  end

  # ============================================================================
  # Error Recovery
  # ============================================================================

  describe "execution tool - error handling" do
    test "handles unregistered reagent gracefully", %{ctx: ctx} do
      # A reference naming nothing installed reads as itself, not as a
      # grant to make.
      ref = "r:local.nonexistent-entry:0.1.0"

      result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })

      assert result == {:error, {:not_found, {:entry, ref}}}
      assert err_msg(elem(result, 1)) == "Entry not found: #{ref}"
    end

    test "handles empty reference gracefully", %{ctx: ctx} do
      {:error, msg} =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => "",
          "function" => "api#run",
          "args" => %{}
        })

      assert err_msg(msg) =~ "cannot be empty"
    end
  end

  # ============================================================================
  # Crash-Resilient Storage
  #
  # Each run's record is written started and then failed when the guest
  # traps, so crash-resilient storage is testable with failed records.
  # ============================================================================

  describe "execution tool - crash-resilient storage" do
    test "writes the execution record before execution", %{ctx: ctx, ref: ref} do
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      # Check that the execution record exists
      db_record = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert db_record != nil
      assert db_record.id == execution_id
    end

    test "marks execution as failed after a run that traps", %{ctx: ctx, ref: ref} do
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      db_record = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert db_record != nil
      assert db_record.status == "failed"
      assert db_record.completed_at != nil
    end

    test "an unregistered reagent is refused before any record is written", %{ctx: ctx} do
      # It is not found before a record could be written; a failed record is
      # the trapping run's, above.
      ref = "r:local.unregistered-crash:0.1.0"

      assert Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => ref,
               "function" => "api#run",
               "args" => %{}
             }) == {:error, {:not_found, {:entry, ref}}}

      assert Arca.Execution.list(Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
               user_id: ctx.user_id,
               limit: 10
             ) == []
    end
  end

  # ============================================================================
  # Telemetry Events
  #
  # A run that fails emits start and exception telemetry events (not stop).
  # ============================================================================

  describe "execution tool - telemetry" do
    setup do
      test_pid = self()
      handler_id = "mcp-test-telemetry-#{:rand.uniform(100_000)}"

      :telemetry.attach_many(
        handler_id,
        [
          [:cyfr, :opus, :execute, :start],
          [:cyfr, :opus, :execute, :stop],
          [:cyfr, :opus, :execute, :exception]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(handler_id)
      end)

      :ok
    end

    test "emits start and exception telemetry events on a run that fails", %{
      ctx: ctx,
      ref: ref
    } do
      # The guest traps on these args.
      _result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      assert_receive {:telemetry, [:cyfr, :opus, :execute, :start], _, start_meta}
      assert start_meta.function == "api#run"

      assert_receive {:telemetry, [:cyfr, :opus, :execute, :exception], _, exception_meta}
      assert exception_meta.outcome == :failure
    end

    test "a reagent that never resolves opens no execution span", %{ctx: ctx} do
      # A reference naming nothing installed is not found before the
      # executor is reached.
      ref = "r:local.unregistered-telemetry:0.1.0"

      assert Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => ref,
               "function" => "api#run",
               "args" => %{}
             }) == {:error, {:not_found, {:entry, ref}}}

      # And no span is opened for it. A `:start` with no `:stop` or
      # `:exception` is an execution that leaks — every consumer counting
      # in-flight runs off this event would be permanently one high — so
      # "which one of start/stop/exception fired" is exactly what must not
      # be left as a best-effort maybe. A run is answered only once it ran
      # to its end, so a span it opened would be here.
      refute_received {:telemetry, [:cyfr, :opus, :execute, _], _, _}
    end
  end

  # ============================================================================
  # Resource Provider
  #
  # The runs here are given the args the guest traps on, so resource reads
  # return the failed execution record with status "failed" and no output.
  # ============================================================================

  # A resource read is the declared `execution.read_resource`, admitted by
  # the gate like any other call; the answer is `%{content:, mimeType:}`.
  defp read(ctx, uri),
    do:
      Sanctum.Gate.call_external("execution", ctx, %{
        "action" => "read_resource",
        "uri" => uri
      })

  describe "execution.read_resource - execution state resource" do
    test "returns execution state for existing execution", %{ctx: ctx, ref: ref} do
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      uri = "opus://executions/#{execution_id}"
      {:ok, %{content: content, mimeType: "application/json"}} = read(ctx, uri)

      # Content should be valid JSON
      {:ok, parsed} = Jason.decode(content)

      assert parsed["execution_id"] == execution_id
      assert parsed["status"] == "failed"
      assert parsed["function"] == "api#run"
      assert is_binary(parsed["reference_digest"])
    end

    test "returns error for non-existent execution", %{ctx: ctx} do
      uri = "opus://executions/exec_nonexistent"
      {:error, reason} = read(ctx, uri)

      assert reason == {:not_found, "Execution", "exec_nonexistent"}
      assert Prima.Refusal.message(reason) =~ "not found"
    end

    test "parses execution ID correctly", %{ctx: ctx, ref: ref} do
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      # URI with just ID
      uri = "opus://executions/#{execution_id}"
      {:ok, %{content: content}} = read(ctx, uri)

      {:ok, parsed} = Jason.decode(content)
      assert parsed["execution_id"] == execution_id
    end
  end

  describe "execution.read_resource - execution logs resource" do
    test "returns logs for existing execution", %{ctx: ctx, ref: ref} do
      _exec_result =
        Provider.handle("execution", ctx, %{
          "action" => "run",
          "reference" => ref,
          "function" => "api#run",
          "args" => %{"trap" => true}
        })

      # Get execution_id from list
      {:ok, list_result} = Provider.handle("execution", ctx, %{"action" => "list"})
      assert list_result.count >= 1
      execution_id = hd(list_result.executions).execution_id

      uri = "opus://executions/#{execution_id}/logs"
      {:ok, %{content: content, mimeType: "text/plain"}} = read(ctx, uri)

      # Content should be text logs
      assert is_binary(content)
      assert content =~ "=== Execution #{execution_id} ==="
      assert content =~ "Status: failed"
      assert content =~ "Function: api#run"
      assert content =~ "Error:"
    end

    test "returns error for non-existent execution logs", %{ctx: ctx} do
      uri = "opus://executions/exec_nonexistent/logs"
      {:error, reason} = read(ctx, uri)

      assert reason == {:not_found, "Execution", "exec_nonexistent"}
      assert Prima.Refusal.message(reason) =~ "not found"
    end
  end

  describe "execution.read_resource - unknown URIs" do
    test "a URI outside opus://executions/ is a typed argument refusal", %{ctx: ctx} do
      {:error, {:invalid_argument, msg}} = read(ctx, "unknown://resource")
      assert msg =~ "Unknown resource URI"
    end

    test "returns error for invalid execution URI format", %{ctx: ctx} do
      # Empty execution ID
      {:error, {:invalid_argument, msg}} = read(ctx, "opus://executions/")
      assert msg =~ "Invalid execution URI format"
    end
  end

  # The provider answers typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so assert through it.
  # Plain strings (the consent-tag wire forms included) pass through
  # unchanged.
  # An app of the person's own whose own calls bind a default and the
  # account "Work" beside it, admitting runs over the API, through the
  # consent walk.
  defp named_app!(person) do
    name = "named-run-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:example.com",
          "reason" => "to call the example API",
          "fields" => ["KEY"],
          "hosts" => ["api.example.com"]
        }
      },
      "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        person,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "1.0.0",
          manifest: Jason.encode!(manifest)
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    entry = fn label ->
      {:ok, view} =
        Sanctum.TestContext.create_vault(person, %{
          name: "#{name} #{label}",
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "k-#{label}"},
          destination: %{"hosts" => ["api.example.com"]},
          disclose: true
        })

      view
    end

    ref = "r:local." <> name

    decisions = %{
      ref: ref,
      bindings: [
        %{need: "api_key", entry_id: entry.("default").id},
        %{need: "api_key", name: "Work", entry_id: entry.("work").id}
      ]
    }

    {:ok, plan} = Sanctum.Consent.Plan.plan(person, %{ref: ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(person, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(person, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    ref
  end

  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end

  # One action's own declaration, as `Prima.Operation.cast/2` applies it;
  # the tool's discovery schema merges every action into one flat object.
  defp action_schema(tool, action) do
    case Enum.find(tool.operations, &(&1.action == action)) do
      nil ->
        flunk("missing schema for #{tool.name}.#{action}")

      operation ->
        operation.args
        |> Prima.Arg.schema()
        |> put_in(["properties", "action"], %{"type" => "string", "const" => action})
        |> Map.update!("required", &["action" | &1])
    end
  end
end
