# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Providers.TinctureTest do
  @moduledoc """
  The `tincture` tool's one declared operation, `invoke_protected`: what
  it declares, and what the gate makes of the declaration. It serves an
  authenticated caller alone and is not reachable from a running chain or
  a guest-planed context; its arguments name the tincture, the
  dependency, its function and the function's arguments, and nothing that
  could select a tenant, a profile or a route; and the gate files one
  call row per call, naming the action. `/mcp` lists and serves it
  as it does any declared operation, running the dependency on the
  tincture's manifest.
  """

  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Opus.Providers.Tincture
  alias Cyfr.Test.ScriptedWorker
  alias Sanctum.Context

  @dep "r:local.tinc-mcp-dep"
  @dep_ref "r:local.tinc-mcp-dep:0.1.0"

  defp args(extra \\ %{}) do
    Map.merge(
      %{
        "action" => "invoke_protected",
        "publisher" => "local",
        "tincture_name" => "no-such-tincture",
        "reference" => "r:local.echo:1.0.0",
        "function" => "api#run",
        "args" => %{}
      },
      extra
    )
  end

  describe "the declarations" do
    test "one action under one tool, exactly as fixed" do
      assert [%{name: "tincture", operations: [op]}] = Tincture.tools()

      assert %Prima.Operation{
               tool: "tincture",
               action: "invoke_protected",
               kind: :execute,
               planes: [:external],
               consent: nil,
               recovery: nil,
               permission: nil,
               scope: nil,
               resource_schemes: [],
               auth: :required
             } = op

      # It works in the caller's own athanor and names no address.
      assert Enum.map(op.args, &{&1.name, &1.type, &1.required}) == [
               {"publisher", :string, true},
               {"tincture_name", :string, true},
               {"reference", :string, true},
               {"function", :string, true},
               {"args", {:map, Prima.Arg.new(nil, :json)}, true}
             ]
    end

    test "the provider is configured, audited and in the operation table" do
      assert Tincture in Sanctum.Catalog.configured_providers()
      assert Sanctum.Catalog.audit_action_kinds([Tincture]) == :ok
      assert {:ok, {Tincture, _tool}} = Sanctum.Catalog.lookup("tincture")
      assert Tincture.service() == "opus"
    end

    test "the action is not reachable from a running chain" do
      refute Sanctum.Catalog.chain_reachable?("tincture", "invoke_protected")
    end

    test "every action of tincture declares what it answers" do
      [tool] = Tincture.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # An answer's words name no action of the tool but its own: a caller
    # shown one action learns of no other from what it answers.
    test "no answer's description names another action of tincture" do
      [tool] = Tincture.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for op <- tool.operations,
          entry <- Prima.Operation.entries(op),
          word <- answer_words(entry) do
        refute word in (actions -- [op.action]), "#{op.action} #{entry.name}: #{word}"
      end
    end

    # The reagent's answer is any JSON at its top, so the tool shows no
    # output schema.
    test "the tool carries no output schema" do
      [tool] = Tincture.tools()
      refute Map.get(tool, :output_schema)
    end
  end

  describe "discovery" do
    defp listed(ctx) do
      Sanctum.Catalog.list_tools()
      |> Sanctum.Visibility.filter_for_context(ctx)
      |> Enum.find(&(&1.name == "tincture"))
    end

    test "a caller with no credential is not shown the tool" do
      anonymous =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          authenticated: false,
          via: :screen
        )

      assert listed(anonymous) == nil
    end

    test "an authenticated caller is shown its action" do
      assert %{input_schema: schema} = listed(Sanctum.TestContext.local(:prism))
      assert schema["properties"]["action"]["enum"] == ["invoke_protected"]
    end
  end

  describe "the gate" do
    test "an unauthenticated caller is refused, and invoke_public is no action at all" do
      public_ctx =
        Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          athanor_id: Sanctum.TestContext.athanor_id(),
          authenticated: false,
          via: :screen
        )

      assert {:error, %Prima.Refusal{class: :unauthenticated, stage: :admission}} =
               Sanctum.Gate.call_external("tincture", public_ctx, args())

      # The public address's action is gone: no caller reaches a handler
      # through it, signed in or not.
      for ctx <- [public_ctx, Sanctum.TestContext.local(:prism)] do
        assert {:error, %Prima.Refusal{stage: :admission}} =
                 Sanctum.Gate.call_external(
                   "tincture",
                   ctx,
                   args(%{"action" => "invoke_public", "athanor" => "@test"})
                 )
      end
    end

    test "a guest-planed context is refused before any handler" do
      guest = %{Sanctum.TestContext.local(:prism) | plane: :guest}

      assert {:error, %Prima.Refusal{class: :forbidden, stage: :admission}} =
               Sanctum.Gate.call_external("tincture", guest, args())
    end

    test "no argument selects a tenant, a profile or a route" do
      ctx = Sanctum.TestContext.local(:prism)

      for extra <- [
            %{"athanor" => "other"},
            %{"athanor_id" => "ath_other"},
            %{"profile" => "prof_other"},
            %{"route" => "public"}
          ] do
        assert {:error, %Prima.Refusal{class: :invalid_argument, stage: :admission}} =
                 Sanctum.Gate.call_external("tincture", ctx, args(extra))
      end

      assert {:error,
              %Prima.Refusal{
                class: :invalid_argument,
                message: "Missing required field: reference"
              }} =
               Sanctum.Gate.call_external("tincture", ctx, Map.delete(args(), "reference"))
    end

    test "the gate files one row per call, naming the action" do
      ctx = Sanctum.TestContext.local(:prism)

      assert {:error, %Prima.Refusal{class: :not_found}} =
               Sanctum.Gate.call_external("tincture", ctx, args())

      assert [row] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.CallLog,
                   where: l.tool == "tincture" and l.athanor_id == ^ctx.athanor_id
                 )
               )

      assert row.action == "invoke_protected"
      assert row.via == "screen"
      assert row.status == "error"
    end
  end

  describe "over /mcp" do
    @describetag auth: :key

    defp mcp(conn, id, method, params) do
      conn
      |> put_req_header("content-type", "application/json")
      |> mcp_post(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
      |> json_response(200)
    end

    test "the tool is listed and served, and the call is filed once", %{conn: conn} do
      %{"result" => %{"tools" => tools}} = mcp(conn, 1, "tools/list", %{})
      assert %{"inputSchema" => schema} = Enum.find(tools, &(&1["name"] == "tincture"))

      assert schema["properties"]["action"]["enum"] == ["invoke_protected"]

      # A refusal the handler made is the call's failed result, with its
      # sentence and no term.
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               mcp(with_key(build_conn()), 2, "tools/call", %{
                 "name" => "tincture",
                 "arguments" => args()
               })

      assert text =~ "Not found"

      assert [row] =
               Arca.Repo.all(
                 from(l in Arca.Schemas.CallLog,
                   where:
                     l.tool == "tincture" and l.athanor_id == ^Sanctum.TestContext.athanor_id()
                 )
               )

      assert row.action == "invoke_protected"
    end
  end

  describe "a signed-in caller's run over /mcp" do
    setup do
      Arca.Cache.init()

      base = Path.join(System.tmp_dir!(), "tincture_mcp_#{System.unique_integer([:positive])}")
      keys = [cyfr: :locus_runtime_workers, arca: :test_storage]
      prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
      Application.put_env(:arca, :test_storage, {:local, base})
      ctx = Sanctum.TestContext.local(:prism)
      _athanor = Sanctum.TestContext.athanor!()

      on_exit(fn ->
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
        )

        File.rm_rf(base)

        for {{app, key}, value} <- prev do
          if value,
            do: Application.put_env(app, key, value),
            else: Application.delete_env(app, key)
        end
      end)

      {:ok, _dep} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "tinc-mcp-dep",
            version: "0.1.0"
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, ctx: ctx}
    end

    defp call(arguments) do
      with_key(build_conn())
      |> put_req_header("content-type", "application/json")
      |> mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "tools/call",
        "params" => %{"name" => "tincture", "arguments" => arguments}
      })
      |> json_response(200)
    end

    test "runs the dependency on the tincture's manifest", %{ctx: ctx} do
      node = tincture!(ctx, "tinc-mcp-run")
      start_supervised!({ScriptedWorker, ref: @dep_ref, script: [%{"answer" => 3}]})
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      assert %{"result" => %{"content" => [%{"text" => text}]} = result} =
               call(args(%{"tincture_name" => "tinc-mcp-run", "reference" => @dep_ref}))

      # The answer is the reagent's result alone, from its one run, which
      # ran under the authority the tincture's manifest built.
      refute result["isError"]
      assert Jason.decode!(text) == %{"answer" => 3}
      assert [%{authority: authority}] = ScriptedWorker.calls()
      assert authority.source_ref == node
    end

    # Through the gate, the handler's success is the reagent's answer,
    # held to the one entry the action declares.
    test "a run's success is its declared output", %{ctx: ctx} do
      tincture!(ctx, "tinc-gate-run")
      start_supervised!({ScriptedWorker, ref: @dep_ref, script: [%{"answer" => 3}]})
      ScriptedWorker.fresh_limits!(ctx, [@dep_ref])

      result =
        Sanctum.Gate.call_external(
          "tincture",
          ctx,
          args(%{"tincture_name" => "tinc-gate-run", "reference" => @dep_ref})
        )

      assert Prima.Test.Answers.assert_answer(
               Tincture,
               "tincture",
               "invoke_protected",
               "output",
               result
             ) == %{"answer" => 3}
    end
  end

  # A registered tincture that declares the dependency.
  defp tincture!(ctx, name) do
    manifest = %{
      "name" => name,
      "type" => "tincture",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"},
      "dependencies" => %{"static" => [%{"ref" => @dep, "reason" => "test"}]}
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

  # The words of an answer's description and its fields', at every depth.
  defp answer_words(%Prima.Arg{description: description, type: type}) do
    words = (description || "") |> String.downcase() |> String.split(~r/[^a-z_]+/, trim: true)

    words ++
      case type do
        {:record, fields} -> Enum.flat_map(fields, &answer_words/1)
        {kind, item} when kind in [:array, :map] -> answer_words(item)
        _scalar -> []
      end
  end
end
