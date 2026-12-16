# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TinctureTest do
  @moduledoc """
  `Opus.Tincture.invoke/2`: a tincture invoking one of its
  dependencies, rooted at the tincture's own manifest, for a person
  signed in, in their own athanor.

  No profile or consent is read: a tincture runs a dependency its
  manifest declares, and one it does not declare is refused. The
  tincture is read on every call, so a tincture that is gone refuses. A
  guest-planed context refuses. Every refusal is a typed
  `%Prima.Refusal{}`. The run starts holding no read threads, on its row
  and in its start event.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Cyfr.Test.ScriptedWorker

  @dep "r:local.tinc-dep"
  @dep_ref "r:local.tinc-dep:0.1.0"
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
  # static dependencies `deps`, by default the dependency alone.
  defp tincture!(
         ctx,
         name,
         block \\ %{},
         deps \\ [%{"ref" => @dep, "reason" => "test"}],
         version \\ "1.0.0"
       ) do
    manifest = %{
      "name" => name,
      "type" => "tincture",
      "version" => version,
      "publisher" => "local",
      "tincture" => Map.merge(%{"entry" => "index.html"}, block),
      "dependencies" => %{"static" => deps}
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name <> version), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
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

  # The gate's cast arguments of `invoke_protected`.
  defp args(name) do
    %{
      "publisher" => "local",
      "tincture_name" => name,
      "reference" => @dep_ref,
      "function" => "api#run",
      "args" => %{}
    }
  end

  # A worker service that answers: without one every invocation refuses
  # as the engine not ready.
  defp worker!(script \\ []),
    do: start_supervised!({ScriptedWorker, ref: @dep_ref, script: script})

  describe "the tool" do
    test "declares invoke_protected alone: no route runs a tincture for a caller signed in " <>
           "to no CYFR" do
      [tool] = Opus.Providers.Tincture.tools()

      assert Enum.map(tool.operations, & &1.action) == ["invoke_protected"]
      refute "invoke_public" in tool.input_schema["properties"]["action"]["enum"]
    end
  end

  describe "a protected invoke" do
    test "runs the dependency on the tincture's manifest", %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-owner")
      worker!([%{"answer" => 42}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      # The answer is the reagent's result itself, and nothing of the run.
      assert {:ok, %{"answer" => 42}} = Opus.Tincture.invoke(ctx, args("tinc-owner"))

      assert [%{execution_id: execution_id}] = ScriptedWorker.calls()
      assert is_binary(execution_id)
    end

    # A frame's invoke names its run before the gate dispatches it, so the
    # endpoint streams that run's events alone.
    test "a protected invoke whose context names its run records its root under that id",
         %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-named")
      worker!([%{"answer" => 42}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])
      id = Prima.UUID7.execution_id()
      named = %{ctx | execution_id: id}

      assert {:ok, %{"answer" => 42}} = Opus.Tincture.invoke(named, args("tinc-named"))

      assert [%{execution_id: ^id}] = ScriptedWorker.calls()
      assert %{id: ^id} = Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id)
    end
  end

  describe "what a page is answered" do
    test "a completed invoke answers the reagent's result itself, as the wire's vector holds it",
         %{ctx: ctx} do
      wire = @wire |> File.read!() |> Jason.decode!()
      %{"body" => request} = Enum.find(wire["requests"], &(&1["kind"] == "invoke"))
      %{"body" => answer} = Enum.find(wire["answers"], &(&1["kind"] == "invoke"))

      _node = tincture!(ctx, "tinc-vector")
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

  describe "the run a tincture invokes" do
    test "starts holding no read threads, and its start records none", %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-seeded")
      worker!([%{"answer" => 1}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      assert {:ok, %{"answer" => 1}} = Opus.Tincture.invoke(ctx, args("tinc-seeded"))

      assert [%{execution_id: execution_id}] = ScriptedWorker.calls()

      actor = Sanctum.Context.actor(ctx)
      assert {:ok, []} = Arca.Execution.read_threads(actor, execution_id)
      assert {:ok, [started | _rest]} = Arca.ExecutionEvents.since(actor, execution_id, 0)
      assert started.type == "execution.started"
      assert started |> Arca.ExecutionEvents.data() |> Map.keys() == ["attempt"]
    end

    test "is refused when the tincture's manifest declares no edge to it, and nothing runs",
         %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-narrow", %{"actions" => ["entry.search"]}, [])
      worker!([%{"answer" => 2}])
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      assert {:error, %Prima.Refusal{class: :forbidden, reason: {:invoke_denied, :edge_only}}} =
               Opus.Tincture.invoke(ctx, args("tinc-narrow"))

      assert ScriptedWorker.calls() == []
    end
  end

  describe "the tincture is read on every call" do
    test "a registry that cannot answer refuses unavailable, and nothing runs", %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-facts-out")
      worker!()

      Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

      assert {:error, %Prima.Refusal{class: :unavailable, reason: :unavailable}} =
               Opus.Tincture.invoke(ctx, args("tinc-facts-out"))

      assert ScriptedWorker.calls() == []
    end

    test "a tincture that is gone is not found", %{ctx: ctx} do
      worker!()

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(ctx, args("tinc-missing"))
    end
  end

  describe "refusals" do
    test "a guest-planed context refuses, before anything is read", %{ctx: ctx} do
      guest = %{ctx | plane: :guest}

      assert {:error, %Prima.Refusal{class: :forbidden, reason: {:guest_plane_call, "tincture"}}} =
               Opus.Tincture.invoke(guest, args("tinc-any"))
    end

    test "an empty reference is the caller's argument refused, before anything runs",
         %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-empty-ref")
      worker!()

      # The gate's cast admits any string for a required string argument;
      # admission's reference grammar refuses the empty one.
      assert {:error,
              %Prima.Refusal{class: :invalid_argument, reason: {:invalid_reference, _}} =
                refusal} =
               Opus.Tincture.invoke(ctx, Map.put(args("tinc-empty-ref"), "reference", ""))

      assert refusal.message =~ "Invalid reference"
      assert ScriptedWorker.calls() == []
    end

    test "with no worker service answering, execution is unavailable", %{ctx: ctx} do
      _node = tincture!(ctx, "tinc-no-engine")
      Application.put_env(:cyfr, :locus_runtime_workers, [])

      assert {:error, %Prima.Refusal{class: :unavailable, reason: :execution_unavailable}} =
               Opus.Tincture.invoke(ctx, args("tinc-no-engine"))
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
        Sanctum.Caller.establish(issuer.instance, {:api_key, raw},
          client_ip: "127.0.0.1",
          via: :mcp
        )

      Sanctum.TestContext.via(key_ctx, :mcp)
    end

    test "opens another tincture's route refused in the run's own words, and nothing runs",
         %{issuer: issuer} do
      _node = tincture!(issuer, "tinc-unlisted")
      worker!([%{"answer" => 1}])
      narrowed = key_ctx!(issuer, "listed-elsewhere", ["t:local.tinc-listed"])

      assert {:error,
              %Prima.Refusal{
                class: :forbidden,
                reason: :key_tool_not_named,
                message:
                  "This API key may run only the tools named when it was made, and this is not one of them."
              }} = Opus.Tincture.invoke(narrowed, args("tinc-unlisted"))

      assert ScriptedWorker.calls() == []
    end

    test "opens a listed tincture's route, whose dependency runs on the tincture's manifest",
         %{issuer: issuer} do
      _node = tincture!(issuer, "tinc-listed")
      worker!([%{"answer" => 1}, %{"answer" => 2}])
      ScriptedWorker.fresh_limits!(issuer, [@dep_ref])
      narrowed = key_ctx!(issuer, "listed", ["t:local.tinc-listed"])

      # The person's own call runs, so the key's run below is the key's
      # own success on the same manifest, not a refusal both share.
      assert {:ok, %{"answer" => 1}} = Opus.Tincture.invoke(issuer, args("tinc-listed"))
      assert {:ok, %{"answer" => 2}} = Opus.Tincture.invoke(narrowed, args("tinc-listed"))

      assert [%{execution_id: _}, %{execution_id: _}] = ScriptedWorker.calls()
    end

    # The arguments name the tincture, never the caller: the person's own
    # call and the key's are each its own run, so only its own standing
    # answers cover it, never the tincture's.
    test "each caller's run names that caller, never the tincture its arguments name",
         %{issuer: issuer} do
      _node = tincture!(issuer, "tinc-callers")
      worker!([%{"answer" => 1}, %{"answer" => 2}])
      ScriptedWorker.fresh_limits!(issuer, [@dep_ref])
      narrowed = key_ctx!(issuer, "callers", ["t:local.tinc-callers"])

      assert {:ok, %{"answer" => 1}} = Opus.Tincture.invoke(issuer, args("tinc-callers"))
      assert {:ok, %{"answer" => 2}} = Opus.Tincture.invoke(narrowed, args("tinc-callers"))

      callers =
        for %{execution_id: id} <- ScriptedWorker.calls(),
            do: Arca.Repo.get!(Arca.Schemas.Execution, id).caller

      assert callers == ["person", "key:" <> narrowed.api_key_id]
    end
  end

  describe "a visit" do
    # Terry owns the tincture and its dependency, which declares an ask;
    # Alice visits it through Terry's share, from a frame whose
    # credential's row names the share, built here as the frame's
    # admission builds it (`Sanctum.Context`'s `frame`).
    @ask %{
      "ask_no" => 1,
      "action" => "delete_table",
      "summary" => "Drop the table users",
      "operation" => "DROP TABLE users"
    }

    setup %{ctx: ctx} do
      terry = person!(ctx, "Terry", :prism)
      alice = person!(ctx, "Alice", :api)

      on_exit(fn ->
        for who <- [terry, alice] do
          Prima.Test.Slots.clear_unreaped(
            Opus.Slots,
            Opus.Attempt.slot_key(who.instance, who.athanor_id)
          )
        end
      end)

      {:ok, _dep} =
        Compendium.Registry.publish_bytes(
          terry,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "tinc-dep",
            version: "0.1.0",
            manifest:
              Jason.encode!(%{
                "asks" => [%{"name" => "delete_table", "title" => "delete a table"}]
              })
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      _node = tincture!(terry, "tinc-shared")
      share = share!(terry, "t:local.tinc-shared")
      ScriptedWorker.fresh_limits!(terry, [@dep_ref])

      {:ok, terry: terry, alice: alice, share: share}
    end

    # A person signed in, in their own athanor, admitted through `path`.
    defp person!(ctx, name, path) do
      n = System.unique_integer([:positive])

      {:ok, user} =
        Sanctum.Test.People.linked(%{id: "local|local|visit-#{n}", provider: "local", name: name})

      Sanctum.Context.build(
        instance: ctx.instance,
        user_id: user.id,
        provider: "local",
        namespace: "visit#{n}",
        athanor_id: Sanctum.Test.People.athanor!(user).id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )
      |> Sanctum.TestContext.via(path)
    end

    # The owner shares `reference` with everyone, under the proof the
    # creation asks.
    defp share!(owner, reference) do
      {:ok, share} =
        Sanctum.TestContext.confirming(
          owner,
          &Sanctum.Shares.create(&1, %{tincture: reference, audience: "everyone"})
        )

      share
    end

    # The release digest of the owner's tincture `name` at `version`.
    defp release!(owner, name, version) do
      {:ok, row} = Sanctum.Consent.Entries.get_entry(owner, name, version, "local", "t")
      row.release_digest
    end

    # `visitor`'s context in a frame of the share's tincture at `version`,
    # pinned to its release then, its credential's row, in the visitor's
    # athanor, naming the share: as `Sanctum.Caller` reads it.
    defp framed(visitor, owner, share, name, version \\ "1.0.0") do
      reference = %{publisher: "local", name: name, version: version}
      digest = release!(owner, name, version)

      {:ok, row} =
        Arca.FrameCredentials.mint(Sanctum.Context.actor(visitor), %{
          user_id: visitor.user_id,
          publisher: "local",
          name: name,
          version: version,
          version_digest: digest,
          frame_id: "frm_#{System.unique_integer([:positive])}",
          source_kind: "session",
          source_id: "c2Vzc2lvbg",
          deadline: DateTime.add(DateTime.utc_now(), 600, :second),
          share_id: share.id
        })

      %{
        visitor
        | frame: %{
            id: row.id,
            frame_id: row.frame_id,
            reference: reference,
            version_digest: digest,
            mode: :live,
            share_id: share.id
          },
          frame_thread: :unbound,
          frame_ref: reference
      }
    end

    defp row(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id)

    test "runs in the owner's athanor, the owner its principal and the tincture its caller, " <>
           "and its root names the visitor",
         %{terry: terry, alice: alice, share: share} do
      worker!([%{"answer" => 42}])
      owner = Sanctum.Context.actor(terry)
      :ok = Cyfr.Bus.subscribe(owner, Cyfr.Bus.executions(owner))

      assert {:ok, %{"answer" => 42}} =
               Opus.Tincture.invoke(
                 framed(alice, terry, share, "tinc-shared"),
                 args("tinc-shared")
               )

      assert [%{execution_id: id}] = ScriptedWorker.calls()

      # Told to the owner's canvas, live and read again, as started by no
      # one of theirs: the visitor started it.
      for kind <- [:started, :completed],
          do:
            assert_receive(
              %Cyfr.Bus.Execution{kind: ^kind, execution_id: ^id, origin: nil},
              5_000
            )

      {:ok, runs} = Opus.Providers.Feed.recent_runs(terry, nil)
      assert %{origin: nil} = Enum.find(runs, &(&1.execution_id == id))

      assert %{
               athanor_id: athanor,
               user_id: principal,
               caller: "tincture:local.tinc-shared",
               visitor_id: visitor,
               parent_execution_id: nil
             } = row(id)

      assert {athanor, principal, visitor} == {terry.athanor_id, terry.user_id, alice.user_id}

      # Nothing of the run is in the visitor's own athanor.
      assert Arca.Repo.aggregate(
               Ecto.Query.from(e in Arca.Schemas.Execution,
                 where: e.athanor_id == ^alice.athanor_id
               ),
               :count
             ) == 0

      # One use of the share is counted, the visitor's.
      assert {:ok, 1} =
               Arca.ShareUsage.used_today(Sanctum.Context.actor(terry), share.id, alice.user_id)
    end

    test "charges the owner one root slot, budget and storage, and the visitor none of them",
         %{terry: terry, alice: alice, share: share} do
      worker!([{:probe, self()}, %{"answer" => 1}])
      visit = framed(alice, terry, share, "tinc-shared")
      task = Task.async(fn -> Opus.Tincture.invoke(visit, args("tinc-shared")) end)

      assert_receive {:scripted_probe, player, id}, 10_000

      held = Prima.Slots.status(Opus.Slots).keys
      assert Map.get(held, Opus.Attempt.slot_key(terry.instance, terry.athanor_id)) == 1
      refute Map.has_key?(held, Opus.Attempt.slot_key(alice.instance, alice.athanor_id))

      for {schema, column} <- [
            {Arca.Schemas.BudgetReservation, :root_execution_id},
            {Arca.Schemas.ExecutionPayload, :execution_id}
          ] do
        athanors =
          Arca.Repo.all(
            Ecto.Query.from(r in schema, where: field(r, ^column) == ^id, select: r.athanor_id)
          )

        assert athanors != [] and Enum.uniq(athanors) == [terry.athanor_id], inspect(schema)
      end

      send(player, :continue)
      assert {:ok, %{"answer" => 1}} = Task.await(task, 15_000)
    end

    test "stops at a line no answer covers, its card the owner's; the owner's always lets " <>
           "the next visit through",
         %{terry: terry, alice: alice, share: share} do
      worker!([{:ask, @ask}, {:ask, @ask}, %{"answer" => 7}])
      visit = framed(alice, terry, share, "tinc-shared")

      assert {:error, %Prima.Refusal{}} = Opus.Tincture.invoke(visit, args("tinc-shared"))
      assert [%{execution_id: stopped}] = ScriptedWorker.calls()

      # The card is the owner's: the run's principal answers it, asked for
      # the tincture, and nothing reaches the visitor.
      assert [%{state: "left", user_id: recipient, caller: "tincture:local.tinc-shared"} = left] =
               Arca.Repo.all(
                 Ecto.Query.from(q in Arca.Schemas.Question, where: q.execution_id == ^stopped)
               )

      assert recipient == terry.user_id

      assert {:ok, _} =
               Sanctum.Gate.call_external("question", terry, %{
                 "action" => "answer",
                 "ref" => left.ref,
                 "answer" => %{"effect" => "allow", "lasts" => "always"}
               })

      assert {:ok, %{"answer" => 7}} = Opus.Tincture.invoke(visit, args("tinc-shared"))
    end

    test "after the owner installs a newer version, runs the version at the frame's pin",
         %{terry: terry, alice: alice, share: share} do
      # The newer version declares no dependency: a run of it would be
      # refused its edge.
      _newer = tincture!(terry, "tinc-shared", %{}, [], "2.0.0")
      worker!([%{"answer" => 3}])

      assert {:ok, %{"answer" => 3}} =
               Opus.Tincture.invoke(
                 framed(alice, terry, share, "tinc-shared"),
                 args("tinc-shared")
               )

      # A frame pinned to the newer release runs it, and is refused its edge.
      assert {:error, %Prima.Refusal{reason: {:invoke_denied, :edge_only}}} =
               Opus.Tincture.invoke(
                 framed(alice, terry, share, "tinc-shared", "2.0.0"),
                 args("tinc-shared")
               )

      # A pin whose release the version no longer carries is a missing tincture.
      moved = framed(alice, terry, share, "tinc-shared")

      moved = %{
        moved
        | frame: %{moved.frame | version_digest: "sha256:" <> String.duplicate("0", 64)}
      }

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(moved, args("tinc-shared"))

      assert [_one] = ScriptedWorker.calls()
    end

    test "a frame naming a revoked share is refused as a missing tincture, and nothing runs",
         %{terry: terry, alice: alice, share: share} do
      worker!([%{"answer" => 1}])
      visit = framed(alice, terry, share, "tinc-shared")

      {:ok, _revoked} =
        Sanctum.Shares.revoke(terry, share.id, Map.take(share, [:audience, :thread_id]))

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(visit, args("tinc-shared"))

      assert ScriptedWorker.calls() == []
    end

    test "a frame whose credential ended after its call was admitted runs nothing and counts " <>
           "no use, while the share still admits its visitor",
         %{terry: terry, alice: alice, share: share} do
      worker!([%{"answer" => 1}])
      visit = framed(alice, terry, share, "tinc-shared")

      # The window closed after the gate read its credential.
      {:ok, _} = Arca.FrameCredentials.revoke(Sanctum.Context.actor(alice), visit.frame.id)

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(visit, args("tinc-shared"))

      assert ScriptedWorker.calls() == []

      assert [] =
               Arca.Repo.all(
                 Ecto.Query.from(e in Arca.Schemas.Execution,
                   where: e.visitor_id == ^alice.user_id
                 )
               )

      assert {:ok, 0} =
               Arca.ShareUsage.used_today(Sanctum.Context.actor(terry), share.id, alice.user_id)
    end

    test "a frame whose share is of another tincture runs nothing, even one whose release " <>
           "carries the frame's digest",
         %{terry: terry, alice: alice} do
      worker!([%{"answer" => 1}])
      digest = release!(terry, "tinc-shared", "1.0.0")
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      # Another tincture of the owner's, written past the registry's own
      # checks with the release digest of the frame's tincture.
      {:ok, _row} =
        Arca.EntryStorage.put_entry(Sanctum.Context.actor(terry), %{
          id: "cmp_tinc-other_#{System.unique_integer([:positive])}",
          name: "tinc-other",
          version: "1.0.0",
          kind: "t",
          description: "tinc-other",
          tags: "[]",
          digest: "sha256:" <> String.duplicate("a", 64),
          release_digest: digest,
          size: 100,
          exports: "[]",
          manifest:
            Jason.encode!(%{
              "name" => "tinc-other",
              "type" => "tincture",
              "version" => "1.0.0",
              "publisher" => "local",
              "tincture" => %{"entry" => "index.html"},
              "dependencies" => %{"static" => [%{"ref" => @dep, "reason" => "test"}]}
            }),
          publisher: "local",
          publisher_id: "local|local|testns",
          source: Compendium.Source.filesystem(),
          signature_verified: false,
          inserted_at: now,
          updated_at: now
        })

      other = share!(terry, "t:local.tinc-other")

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(
                 framed(alice, terry, other, "tinc-shared"),
                 args("tinc-shared")
               )

      assert ScriptedWorker.calls() == []
    end

    test "a share's cap reached refuses the visit at admission, and nothing runs",
         %{terry: terry, alice: alice, share: share} do
      worker!([%{"answer" => 1}])
      {:ok, _} = Arca.Shares.set_caps(Sanctum.Context.actor(terry), share.id, 0, nil)

      assert {:error, %Prima.Refusal{class: :rate_limited}} =
               Opus.Tincture.invoke(
                 framed(alice, terry, share, "tinc-shared"),
                 args("tinc-shared")
               )

      assert ScriptedWorker.calls() == []
    end

    test "the owner's own frame naming their share runs nothing as a visit",
         %{terry: terry, share: share} do
      worker!([%{"answer" => 1}])

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Opus.Tincture.invoke(
                 framed(terry, terry, share, "tinc-shared"),
                 args("tinc-shared")
               )

      assert ScriptedWorker.calls() == []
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
      # The tincture declares no dependency, so its invoke is denied.
      node = tincture!(ctx, "tinc-telemetry", %{}, [])
      worker!()

      assert {:error, %Prima.Refusal{class: :forbidden}} =
               Opus.Tincture.invoke(ctx, args("tinc-telemetry"))

      assert_receive {^ref, [:cyfr, :opus, :tincture, :invoke, :start], _, start}
      assert start.tincture_ref == node
      assert start.reference == @dep_ref
      assert start.athanor_id == ctx.athanor_id

      assert_receive {^ref, [:cyfr, :opus, :tincture, :invoke, :stop], %{duration_ms: ms}, stop}

      assert is_integer(ms)
      assert stop.status == :error
      assert %Prima.Refusal{class: :forbidden} = stop.error
      # The handler runs in the invoking process: a third event would be here.
      refute_received {^ref, _, _, _}
    end
  end
end
