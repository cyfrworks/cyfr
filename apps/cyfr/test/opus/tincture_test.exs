# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TinctureTest do
  @moduledoc """
  `Opus.Tincture.invoke/3`: a tincture invoking one of its
  dependencies, rooted at the profile its route selects.

  The route decides the profile and nothing else does: a public profile
  never roots the protected route, and the public route needs the
  tincture's active public profile at its public address, whoever asks —
  the caller's own athanor is not consulted, and a tincture with only an
  owner profile is not there for it. The tincture and its profile are read
  on every call, so a profile revoked since a surface cached the tincture
  refuses, and so does a tincture that is gone. A guest-planed context
  refuses. Every refusal is a typed `%Prima.Refusal{}`. The run starts
  holding the classes the tincture's declared reads may carry, on its row
  and in its start event.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.ScriptedWorker
  alias Prima.Test.AuthorityFixtures
  alias Sanctum.Test.ConsentFixtures

  @dep "r:local.tinc-dep"
  @dep_ref "r:local.tinc-dep:0.1.0"
  # `Sanctum.TestContext.athanor!/0`'s route slug.
  @address "@test"
  # The canvas wire's vectors: the invoke a frame posts, and its answer.
  @wire Path.expand("../../../../tests/fixtures/tincture_wire.json", __DIR__)
  @external_resource @wire

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    base = Path.join(System.tmp_dir!(), "tincture_#{System.unique_integer([:positive])}")
    keys = [cyfr: :locus_runtime_workers, arca: :test_storage]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    on_exit(fn ->
      File.rm_rf!(base)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    Application.put_env(:arca, :test_storage, {:local, base})
    ctx = Sanctum.TestContext.local(:prism)
    _athanor = Sanctum.TestContext.athanor!()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    {:ok, dep} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "tinc-dep",
          version: "0.1.0"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {:ok, ctx: ctx, dep: dep}
  end

  # A registered tincture that declares `block` beside its entry and the
  # static dependencies `deps`, by default the dependency alone; its
  # profiles are each test's own.
  defp tincture!(ctx, name, block \\ %{}, deps \\ [%{"ref" => @dep, "reason" => "test"}]) do
    manifest = %{
      "name" => name,
      "type" => "tincture",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => Map.merge(%{"entry" => "index.html"}, block),
      "dependencies" => %{"static" => deps}
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    "t:local.#{name}"
  end

  # A profile of `kind` for the tincture `node`, with a head consent that
  # binds its edge to the dependency.
  defp profile!(ctx, node, kind, status \\ :active) do
    id = "prof_#{kind}_#{System.unique_integer([:positive])}"
    {:ok, entry, _ref} = Compendium.Entry.resolve_entry(ctx, node)
    {:ok, %{graph: activation}} = Compendium.Activation.resolve_verified(ctx, entry)

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{id: id, kind: kind, source_ref: node, label: to_string(kind), status: status},
        %{
          id: "consent_#{id}",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: if(kind == :public, do: :edge_only, else: :open_inert),
          shape_digest: "sha256:shape-#{id}",
          commit_digest: "sha256:commit-#{id}",
          resolved_policy:
            Jason.encode!(%{
              "canonical" => "jcs-1",
              "nodes" => %{
                node => %{
                  "limits" => AuthorityFixtures.limits_map(),
                  "edges" => %{"@ingress" => %{}, @dep => %{}}
                },
                @dep => %{"limits" => AuthorityFixtures.limits_map(), "edges" => %{}}
              }
            }),
          activation: activation,
          vault_refs: []
        }
      )

    id
  end

  # The gate's cast arguments for `route`: the public action also names the
  # tincture's public address, the fixture athanor's slug.
  defp args(name, route) do
    base = %{
      "publisher" => "local",
      "tincture_name" => name,
      "reference" => @dep_ref,
      "function" => "api#run",
      "args" => %{}
    }

    if route == :public, do: Map.put(base, "athanor", @address), else: base
  end

  # A worker service that answers: without one every invocation refuses
  # as the engine not ready, before any profile is read.
  defp worker!(script \\ []),
    do: start_supervised!({ScriptedWorker, ref: @dep_ref, script: script})

  describe "the route selects the profile" do
    test "the protected route runs under the owner profile", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-owner")
      _owner = profile!(ctx, node, :owner)
      worker!([%{"answer" => 42}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      # The answer is the reagent's result itself, and nothing of the run.
      assert {:ok, %{"answer" => 42}} =
               Opus.Tincture.invoke(ctx, args("tinc-owner", :protected), :protected)

      assert [%{execution_id: execution_id}] = ScriptedWorker.calls()
      assert is_binary(execution_id)
    end

    # A frame's invoke names its run before the gate dispatches it, so the
    # endpoint streams that run's events alone.
    test "a protected invoke whose context names its run records its root under that id",
         %{ctx: ctx} do
      node = tincture!(ctx, "tinc-named")
      _owner = profile!(ctx, node, :owner)
      worker!([%{"answer" => 42}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])
      id = Prima.UUID7.execution_id()
      named = %{ctx | execution_id: id}

      assert {:ok, %{"answer" => 42}} =
               Opus.Tincture.invoke(named, args("tinc-named", :protected), :protected)

      assert [%{execution_id: ^id}] = ScriptedWorker.calls()
      assert %{id: ^id} = Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id)
    end

    test "a public profile never roots the protected route", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-pub-only")
      _public = profile!(ctx, node, :public)
      worker!()

      assert {:error, %Prima.Refusal{class: :consent_required, reason: :no_profile} = refusal} =
               Opus.Tincture.invoke(ctx, args("tinc-pub-only", :protected), :protected)

      assert refusal.message == Prima.Refusal.message(:consent_required)
      assert ScriptedWorker.calls() == []
    end

    test "an owner profile is not there for the public route, whoever asks", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-owner-only")
      _owner = profile!(ctx, node, :owner)
      worker!()

      # Indistinguishable from a tincture that does not exist, even for an
      # authenticated member of its athanor.
      assert ctx.authenticated

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(ctx, args("tinc-owner-only", :public), :public)

      assert ScriptedWorker.calls() == []
    end
  end

  describe "what a page is answered" do
    test "a completed invoke answers the reagent's result itself, as the wire's vector holds it",
         %{ctx: ctx} do
      wire = @wire |> File.read!() |> Jason.decode!()
      %{"body" => request} = Enum.find(wire["requests"], &(&1["kind"] == "invoke"))
      %{"body" => answer} = Enum.find(wire["answers"], &(&1["kind"] == "invoke"))

      node = tincture!(ctx, "tinc-vector")
      _owner = profile!(ctx, node, :owner)
      worker!([answer["result"]])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      # Through the tool a frame's call reaches, as the endpoint calls it.
      assert {:ok, result} =
               Sanctum.Gate.call_external("tincture", ctx, %{
                 "action" => "invoke_protected",
                 "publisher" => "local",
                 "tincture_name" => "tinc-vector",
                 "reference" => @dep_ref,
                 "function" => request["function"],
                 "args" => request["args"]
               })

      # The page's answer is the vector's: the result, and nothing of the
      # run beside it.
      assert Prima.TinctureWire.result(result) == answer

      # The run was the call the page asked for.
      assert [%{input: input}] = ScriptedWorker.calls()
      assert input == %{"function" => request["function"], "args" => request["args"]}
    end
  end

  describe "the public route is the tincture's public address" do
    test "it runs under the address's public profile for a caller of no athanor",
         %{ctx: ctx} do
      node = tincture!(ctx, "tinc-public")
      _public = profile!(ctx, node, :public)
      worker!([%{"answer" => 7}, %{"answer" => 7}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])
      # A person at the public page, and a call over the API: each runs on
      # the public profile, whatever path admitted it.
      anonymous =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          client_ip: "198.51.100.7"
        )
        |> Sanctum.TestContext.via(:prism)

      assert anonymous.athanor_id == nil

      for caller <- [anonymous, Sanctum.TestContext.via(anonymous, :api)] do
        assert {:ok, %{"answer" => 7}} =
                 Opus.Tincture.invoke(caller, args("tinc-public", :public), :public)
      end

      # Each run is the public identity's, in the tincture's own athanor.
      assert [%{authority: first}, %{authority: second}] = ScriptedWorker.calls()
      assert first.profile_kind == :public and second.profile_kind == :public
    end

    test "the caller's own athanor is not consulted", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-elsewhere")
      _public = profile!(ctx, node, :public)
      worker!()

      # An address naming no athanor is not found, whatever the caller's.
      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(
                 ctx,
                 Map.put(args("tinc-elsewhere", :public), "athanor", "@no-such-athanor"),
                 :public
               )

      assert ScriptedWorker.calls() == []
    end
  end

  describe "a member of one athanor at another's public address" do
    setup do
      ref = make_ref()
      test = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:cyfr, :opus, :tincture, :invoke, :start],
        fn _event, _measurements, meta, _ -> send(test, {ref, :start, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
      {:ok, ref: ref}
    end

    test "runs as that address's public identity, never as themself", %{ctx: ctx, ref: ref} do
      {:ok, other} =
        Sanctum.Tenancy.Athanors.create(ctx.instance, %{
          id: "ath_tinc_other",
          name: "Other",
          slug: "tinc-other",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: "system"
        })

      owner_b = %{ctx | athanor_id: other.id}

      {:ok, _dep} =
        Compendium.Registry.publish_bytes(
          owner_b,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "tinc-dep",
            version: "0.1.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      node = tincture!(owner_b, "tinc-across")
      _public = profile!(owner_b, node, :public)
      worker!([%{"answer" => 3}])
      ScriptedWorker.fresh_limits!(owner_b, [@dep_ref])

      # The caller is an authenticated member of the fixture athanor; the
      # address names the other one.
      assert ctx.authenticated and ctx.athanor_id != other.id

      # The context the run is rooted under is read where the run receives
      # it: this process's own call into the root admission, traced to a
      # collector (a process's call trace is not delivered to itself).
      test = self()

      collector =
        spawn_link(fn ->
          receive do
            {:trace, _pid, :call, call} -> send(test, {:rooted, call})
          end
        end)

      # A pattern applies only to a loaded module, so it is loaded first, and
      # a pattern that matched nothing fails here rather than tracing nothing.
      Code.ensure_loaded!(Opus)
      on_exit(fn -> :erlang.trace_pattern({Opus, :run_root_edge, 5}, false, [:global]) end)
      assert :erlang.trace_pattern({Opus, :run_root_edge, 5}, true, [:global]) == 1
      :erlang.trace(self(), true, [:call, {:tracer, collector}])

      result =
        Opus.Tincture.invoke(
          ctx,
          Map.put(args("tinc-across", :public), "athanor", "@" <> other.slug),
          :public
        )

      :erlang.trace(self(), false, [:call])
      assert {:ok, %{"answer" => 3}} = result

      assert_receive {:rooted, {Opus, :run_root_edge, [run_ctx | _rest]}}

      # The run is the address's public identity: anonymous, holding
      # `[:execute]` and nothing else, the tincture as its caller as its
      # user (`Prima.Question.Caller`), in the address's athanor — never the
      # caller's own standing.
      assert run_ctx.anonymous
      assert run_ctx.permissions == MapSet.new([:execute])
      assert run_ctx.athanor_id == other.id
      assert run_ctx.user_id == Prima.Question.Caller.encode({:tincture, "local.tinc-across"})
      refute run_ctx.user_id == ctx.user_id

      assert_receive {^ref, :start, start}
      assert start.athanor_id == other.id
      assert start.user_id == run_ctx.user_id

      assert [%{authority: authority}] = ScriptedWorker.calls()
      assert authority.profile_kind == :public
    end
  end

  describe "the run a tincture invokes" do
    test "starts holding no read threads, and its start records none", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-seeded")
      _owner = profile!(ctx, node, :owner)
      worker!([%{"answer" => 1}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      assert {:ok, %{"answer" => 1}} =
               Opus.Tincture.invoke(ctx, args("tinc-seeded", :protected), :protected)

      assert [%{execution_id: execution_id}] = ScriptedWorker.calls()

      actor = Sanctum.Context.actor(ctx)
      assert {:ok, []} = Arca.Execution.read_threads(actor, execution_id)
      assert {:ok, [started | _rest]} = Arca.ExecutionEvents.since(actor, execution_id, 0)
      assert started.type == "execution.started"
      assert started |> Arca.ExecutionEvents.data() |> Map.keys() == ["attempt"]
    end

    test "runs on its profile's grant with no static dependency declared", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-narrow", %{"actions" => ["entry.search"]}, [])
      _owner = profile!(ctx, node, :owner)
      worker!([%{"answer" => 2}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      assert {:ok, %{"answer" => 2}} =
               Opus.Tincture.invoke(ctx, args("tinc-narrow", :protected), :protected)

      assert [%{execution_id: execution_id}] = ScriptedWorker.calls()

      assert {:ok, []} = Arca.Execution.read_threads(Sanctum.Context.actor(ctx), execution_id)
    end
  end

  describe "the tincture and its profile are read on every call" do
    test "a profile revoked since the tincture was read refuses as unconsented", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-stale")
      _owner = profile!(ctx, node, :owner, :revoked)
      worker!()

      assert {:error, %Prima.Refusal{class: :consent_required}} =
               Opus.Tincture.invoke(ctx, args("tinc-stale", :protected), :protected)

      assert ScriptedWorker.calls() == []
    end

    test "a profile that needs consent again refuses as unconsented, keeping its reason",
         %{ctx: ctx} do
      node = tincture!(ctx, "tinc-reconsent")
      _owner = profile!(ctx, node, :owner, :needs_consent)
      worker!()

      assert {:error,
              %Prima.Refusal{
                class: :consent_required,
                reason: {:profile_unavailable, :needs_consent}
              }} = Opus.Tincture.invoke(ctx, args("tinc-reconsent", :protected), :protected)

      assert ScriptedWorker.calls() == []
    end

    test "a public profile revoked since the page was served is not found", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-unpublished")
      _public = profile!(ctx, node, :public, :revoked)
      worker!()

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(ctx, args("tinc-unpublished", :public), :public)
    end

    for route <- [:public, :protected] do
      test "a registry that cannot answer refuses unavailable, and nothing runs: #{route}",
           %{ctx: ctx} do
        node = tincture!(ctx, "tinc-facts-out")
        _public = profile!(ctx, node, :public)
        _owner = profile!(ctx, node, :owner)
        worker!()

        # On the public route the address and the public profile resolve
        # first; on either route the version cannot be read.
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

        assert {:error, %Prima.Refusal{class: :unavailable, reason: :unavailable}} =
                 Opus.Tincture.invoke(ctx, args("tinc-facts-out", unquote(route)), unquote(route))

        assert ScriptedWorker.calls() == []
      end
    end

    for name <- ["tinc-profiles-out", "tinc-missing"] do
      test "a profile store that cannot answer refuses the public route unavailable: #{name}",
           %{ctx: ctx} do
        node = tincture!(ctx, "tinc-profiles-out")
        _public = profile!(ctx, node, :public)
        worker!()

        Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

        assert {:error, %Prima.Refusal{class: :unavailable, reason: :unavailable}} =
                 Opus.Tincture.invoke(ctx, args(unquote(name), :public), :public)

        assert ScriptedWorker.calls() == []
      end
    end

    test "a tincture that is gone is not found on either route", %{ctx: ctx} do
      worker!()

      for route <- [:public, :protected] do
        assert {:error, %Prima.Refusal{class: :not_found}} =
                 Opus.Tincture.invoke(ctx, args("tinc-missing", route), route)
      end
    end
  end

  describe "refusals" do
    test "a guest-planed context refuses on either route, before anything is read",
         %{ctx: ctx} do
      guest = %{ctx | plane: :guest}

      for route <- [:public, :protected] do
        assert {:error,
                %Prima.Refusal{class: :forbidden, reason: {:guest_plane_call, "tincture"}}} =
                 Opus.Tincture.invoke(guest, args("tinc-any", route), route)
      end
    end

    test "an empty reference is the caller's argument refused, before anything runs",
         %{ctx: ctx} do
      node = tincture!(ctx, "tinc-empty-ref")
      _owner = profile!(ctx, node, :owner)
      worker!()

      # The gate's cast admits any string for a required string argument;
      # admission's reference grammar refuses the empty one.
      assert {:error,
              %Prima.Refusal{class: :invalid_argument, reason: {:invalid_reference, _}} =
                refusal} =
               Opus.Tincture.invoke(
                 ctx,
                 Map.put(args("tinc-empty-ref", :protected), "reference", ""),
                 :protected
               )

      assert refusal.message =~ "Invalid reference"
      assert ScriptedWorker.calls() == []
    end

    test "with no worker service answering, execution is unavailable", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-no-engine")
      _owner = profile!(ctx, node, :owner)
      Application.put_env(:cyfr, :locus_runtime_workers, [])

      assert {:error, %Prima.Refusal{class: :unavailable, reason: :execution_unavailable}} =
               Opus.Tincture.invoke(ctx, args("tinc-no-engine", :protected), :protected)
    end
  end

  describe "a key narrowed to named tools" do
    # A key is minted in its person's own athanor: the fixture athanor's
    # owner mints it, so the tincture and its dependency are theirs.
    setup %{ctx: ctx} do
      _owner = Sanctum.TestContext.owner!()

      issuer =
        Sanctum.TestContext.issuer!(%{ctx | user_id: Arca.Test.Actor.owner_id()})

      {:ok, issuer: issuer}
    end

    # A key of `issuer`, narrowed to `tools`, and the context it
    # authenticates as.
    defp key_ctx!(issuer, name, tools) do
      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(issuer, %{name: name, tools: tools})

      {:ok, key_ctx} =
        Sanctum.Caller.establish(issuer.instance, {:api_key, raw}, client_ip: "127.0.0.1")

      Sanctum.TestContext.via(key_ctx, :mcp)
    end

    test "opens another tincture's route refused in the run's own words, and nothing runs",
         %{issuer: issuer} do
      node = tincture!(issuer, "tinc-unlisted")
      _owner = profile!(issuer, node, :owner)
      worker!([%{"answer" => 1}])
      narrowed = key_ctx!(issuer, "listed-elsewhere", ["t:local.tinc-listed"])

      assert {:error,
              %Prima.Refusal{
                class: :forbidden,
                reason: :key_tool_not_named,
                message:
                  "This API key may run only the tools named when it was made, and this is not one of them."
              }} = Opus.Tincture.invoke(narrowed, args("tinc-unlisted", :protected), :protected)

      assert ScriptedWorker.calls() == []
    end

    test "opens a listed tincture's route, whose dependency runs on the person's grant",
         %{issuer: issuer} do
      node = tincture!(issuer, "tinc-listed")
      _owner = profile!(issuer, node, :owner)
      worker!([%{"answer" => 1}, %{"answer" => 2}])
      ScriptedWorker.fresh_limits!(issuer, [@dep_ref])
      narrowed = key_ctx!(issuer, "listed", ["t:local.tinc-listed"])

      # The person's own call runs, so the key's run below is the key's
      # own success under the same grant, not a refusal both share.
      assert {:ok, %{"answer" => 1}} =
               Opus.Tincture.invoke(issuer, args("tinc-listed", :protected), :protected)

      assert {:ok, %{"answer" => 2}} =
               Opus.Tincture.invoke(narrowed, args("tinc-listed", :protected), :protected)

      assert [%{authority: %{profile_kind: :owner}}, %{authority: %{profile_kind: :owner}}] =
               ScriptedWorker.calls()
    end
  end

  describe "telemetry" do
    setup do
      ref = make_ref()
      test = self()

      :telemetry.attach_many(
        {__MODULE__, ref},
        [
          [:cyfr, :opus, :tincture, :invoke, :start],
          [:cyfr, :opus, :tincture, :invoke, :stop]
        ],
        fn event, measurements, meta, _ -> send(test, {ref, event, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
      {:ok, ref: ref}
    end

    test "an invocation is one start and one stop, a refusal carried as its class",
         %{ctx: ctx, ref: ref} do
      node = tincture!(ctx, "tinc-telemetry")
      _public = profile!(ctx, node, :public)
      worker!()

      assert {:error, %Prima.Refusal{class: :consent_required}} =
               Opus.Tincture.invoke(ctx, args("tinc-telemetry", :protected), :protected)

      assert_receive {^ref, [:cyfr, :opus, :tincture, :invoke, :start], _, start}
      assert start.tincture_ref == node
      assert start.reference == @dep_ref
      assert start.athanor_id == ctx.athanor_id

      assert_receive {^ref, [:cyfr, :opus, :tincture, :invoke, :stop], %{duration_ms: ms}, stop}

      assert is_integer(ms)
      assert stop.status == :error
      assert %Prima.Refusal{class: :consent_required} = stop.error
      # The handler runs in the invoking process: a third event would be here.
      refute_received {^ref, _, _, _}
    end
  end
end
