# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Builds.ProviderTest do
  # The builds service is application configuration and the scripted
  # builder one named process.
  use ExUnit.Case, async: false

  alias Compendium.Builds.Provider
  alias Cyfr.Test.ScriptedBuilder

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  # Builds are on, against a builder that would refuse any build it was
  # asked for: every refusal below is made here, before one is.
  setup tags do
    # A unit is read through its row: the build's own processes read the
    # tree under the shared sandbox.
    Cyfr.Test.Sandbox.setup!(tags)
    # A validation spends the caller's budget of ten a minute, and every
    # test here is the same caller: each starts with the budget whole.
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    ScriptedBuilder.start!()
    :ok
  end

  defp local_ctx do
    Sanctum.TestContext.local()
  end

  # ============================================================================
  # Tools
  # ============================================================================

  describe "tools/0" do
    test "returns build tool with correct schema" do
      [tool] = Provider.tools()

      assert tool.name == "build"
      assert tool.title == "Build"
      assert is_binary(tool.description)

      schema = tool.input_schema

      assert schema["properties"]["action"]["enum"] == [
               "compile",
               "validate",
               "toolchains",
               "status"
             ]

      # One flat object: every action's arguments are properties, and an
      # argument only some actions declare says which.
      assert schema["properties"]["reference"]["type"] == "string"
      assert schema["properties"]["reference"]["description"] =~ "Actions: compile"
      assert schema["properties"]["wasm_base64"]["type"] == "string"
      assert schema["required"] == ["action"]
      refute Map.has_key?(schema, "oneOf")

      # Each action's own requirement lives on its declaration.
      compile = Enum.find(tool.operations, &(&1.action == "compile"))
      validate = Enum.find(tool.operations, &(&1.action == "validate"))
      assert Enum.any?(compile.args, &(&1.name == "reference" and &1.required))
      assert Enum.any?(validate.args, &(&1.name == "wasm_base64" and &1.required))
    end
  end

  # ============================================================================
  # build.toolchains
  # ============================================================================

  describe "handle build.toolchains" do
    test "returns available toolchain info" do
      assert {:ok, result} = Provider.handle("build", local_ctx(), %{"action" => "toolchains"})
      assert is_map(result.toolchains)
      assert Map.has_key?(result.toolchains, :rust)
      assert is_boolean(result.toolchains.rust.available)
    end

    test "includes javascript toolchain" do
      assert {:ok, result} = Provider.handle("build", local_ctx(), %{"action" => "toolchains"})
      assert Map.has_key?(result.toolchains, :javascript)
      assert is_boolean(result.toolchains.javascript.available)
      assert result.toolchains.javascript.command == "npm"
    end
  end

  # ============================================================================
  # build.validate
  # ============================================================================

  describe "handle build.validate" do
    test "validates valid WASM bytes" do
      wasm_b64 = Base.encode64(@valid_wasm)

      assert {:ok, result} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "validate",
                 "wasm_base64" => wasm_b64
               })

      assert result.valid == true
      assert String.starts_with?(result.digest, "sha256:")
      assert result.size == byte_size(@valid_wasm)
      {:ok, %{exports: exports}} = Prima.Wasm.validate(@valid_wasm)
      assert result.exports == exports
      # No kind is guessed from what a reagent exports.
      assert Map.keys(result) |> Enum.sort() == [:digest, :exports, :size, :valid]
    end

    test "answers a component too large to fetch invalid, by its tag and with both sizes" do
      max = Prima.HostAPI.max_artifact_bytes()
      over = Prima.Test.PaddedComponent.pad(@valid_wasm, max + 1)

      assert {:ok, %{valid: false, reason: "too_large", message: message}} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "validate",
                 "wasm_base64" => Base.encode64(over)
               })

      assert message ==
               "The reagent is #{max + 1} bytes, and a reagent runs only up to #{max} " <>
                 "bytes; make it smaller to register it."
    end

    test "answers a core module invalid, by its tag" do
      core_module = <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>>

      assert {:ok, %{valid: false, reason: "core_module"}} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "validate",
                 "wasm_base64" => Base.encode64(core_module)
               })
    end

    test "rejects invalid bytes" do
      bad_b64 = Base.encode64("not wasm")

      assert {:ok, result} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "validate",
                 "wasm_base64" => bad_b64
               })

      assert result.valid == false
      assert is_binary(result.reason)
    end

    test "returns error for invalid base64" do
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "validate",
                 "wasm_base64" => "!!!notbase64!!!"
               })

      assert err_msg(msg) =~ "base64"
    end
  end

  # ============================================================================
  # build.compile (reference-based)
  # ============================================================================

  describe "handle build.compile" do
    test "returns error for invalid reference format" do
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "compile",
                 "reference" => "not-a-ref"
               })

      assert err_msg(msg) =~ "Invalid" or err_msg(msg) =~ "Source not found"
    end

    test "returns error when source file doesn't exist" do
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "compile",
                 "reference" => "r:local.nonexistent:0.1.0"
               })

      assert err_msg(msg) =~ "Source not found" or err_msg(msg) =~ "lib.rs"
    end

    test "returns error for tincture without package.json" do
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "compile",
                 "reference" => "t:local.nonexistent:0.1.0"
               })

      assert err_msg(msg) =~ "package.json" or err_msg(msg) =~ "Vanilla tinctures"
    end

    test "refuses a non-local namespace instead of renamespacing it" do
      # `r:acme.foo` would resolve acme's version and then compile
      # into local/foo — a different reagent. The namespace policy refuses.
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "compile",
                 "reference" => "r:acme.foo:1.0.0"
               })

      assert err_msg(msg) =~ "local namespace"
      assert err_msg(msg) =~ "acme"
    end

    test "a reference this server refuses is refused before the builder is asked for anything" do
      for reference <- [
            "not-a-ref",
            "r:local.nonexistent:0.1.0",
            "t:local.nonexistent:0.1.0",
            "r:acme.foo:1.0.0"
          ] do
        assert {:error, _} =
                 Provider.handle("build", local_ctx(), %{
                   "action" => "compile",
                   "reference" => reference
                 })
      end

      assert ScriptedBuilder.requests() == []
    end

    test "accepts a tincture's reference" do
      # Should fail at source lookup, not at the reference's kind
      assert {:error, msg} =
               Provider.handle("build", local_ctx(), %{
                 "action" => "compile",
                 "reference" => "t:local.test:0.1.0"
               })

      refute err_msg(msg) =~ "kind"
    end
  end

  # Providers answer typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so tests assert through
  # it — a reason it cannot render is itself a failure. Plain strings pass
  # through unchanged.
  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of build learns of no other from the
    # words of its answers: an entry's and its fields' descriptions. Field
    # names are no description.
    test "a view of one action names no other action in an answer's description" do
      [tool] = Provider.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        words = described(Prima.Operation.restrict(tool, [action]))
        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end

      # The answers' words are among those read: a word only an answer of
      # toolchains says.
      assert "language" in described(Prima.Operation.restrict(tool, ["toolchains"]))
    end

    test "each success is its declared entry" do
      held = &Prima.Test.Answers.assert_answer(Provider, "build", &1, &2, &3)
      call = &Provider.handle("build", local_ctx(), Map.put(&1, "action", &2))

      held.("toolchains", "toolchains", call.(%{}, "toolchains"))

      held.(
        "validate",
        "valid",
        call.(%{"wasm_base64" => Base.encode64(@valid_wasm)}, "validate")
      )

      # A reason the refusal table does not read is its tag alone; one it
      # reads carries its sentence too.
      assert %{reason: "invalid_magic_bytes"} =
               held.(
                 "validate",
                 "invalid",
                 call.(%{"wasm_base64" => Base.encode64("not wasm")}, "validate")
               )

      core_module = <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>>

      held.(
        "validate",
        "refused",
        call.(%{"wasm_base64" => Base.encode64(core_module)}, "validate")
      )

      over = Prima.Test.PaddedComponent.pad(@valid_wasm, Prima.HostAPI.max_artifact_bytes() + 1)

      held.("validate", "refused", call.(%{"wasm_base64" => Base.encode64(over)}, "validate"))
    end

    # A build runs against the scripted builder, on a unit of its own.
    test "a build, a started build and its rows are their declared entries" do
      dir = Path.join(System.tmp_dir!(), "build_answers_#{System.unique_integer([:positive])}")
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, dir})
      on_exit(fn -> File.rm_rf!(dir) end)
      # Registered after the restore, so it runs before it: a build's tasks
      # stop while the tree they write is still theirs.
      Cyfr.Test.Sandbox.stop_work_on_exit()

      ctx = local_ctx()
      :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
      {:ok, _} = Compendium.Scaffold.create(ctx, "adder", "r", "0.1.0")

      result = %{
        language: :rust,
        target_type: :reagent,
        outputs:
          Map.new(Cyfr.Test.Guests.unit_files(:reagent), fn {path, bytes} ->
            {Path.join(path), bytes}
          end)
          |> Map.put("reagent.wasm", @valid_wasm),
        diagnostics: []
      }

      test = self()

      ScriptedBuilder.script([
        {:stream, [{:result, result}]},
        {:stream, [{:hold, test}, {:result, result}]},
        {:stream, [{:refusal, {:failed, {:status, 1}}, []}]}
      ])

      held = &Prima.Test.Answers.assert_answer(Provider, "build", &1, &2, &3)

      compile =
        &Provider.handle(
          "build",
          ctx,
          Map.merge(%{"action" => "compile", "reference" => "r:local.adder:0.1.0"}, &1)
        )

      row = fn id ->
        Provider.handle("build", ctx, %{"action" => "status", "build_id" => id})
      end

      held.("compile", "compiled", compile.(%{}))
      held.("compile", "started", compile.(%{"async" => true, "build_id" => "answers"}))

      assert_receive {:scripted_builder, :holding, handler}, 5_000
      held.("status", "started", row.("answers"))
      send(handler, :continue)

      Prima.Test.Wait.wait_until(
        fn -> match?({:ok, %{"status" => "compiled"}}, row.("answers")) end,
        10_000,
        "the build's row to carry its result"
      )

      held.("status", "compiled", row.("answers"))

      held.("compile", "started", compile.(%{"async" => true, "build_id" => "answers-failed"}))

      Prima.Test.Wait.wait_until(
        fn -> match?({:ok, %{"status" => "failed"}}, row.("answers-failed")) end,
        10_000,
        "the failed build's row to carry why"
      )

      held.("status", "failed", row.("answers-failed"))
      ScriptedBuilder.await_builds()
    end
  end

  defp described(view) do
    [Map.get(view, :output_schema)]
    |> descriptions()
    |> Enum.join(" ")
    |> String.downcase()
    |> String.split(~r/[^a-z_]+/)
  end

  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
