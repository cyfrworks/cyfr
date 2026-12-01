# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WasmTest do
  use ExUnit.Case, async: true

  alias Prima.Wasm

  # The smallest core module: the magic and version 1, and no section.
  @core_module <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>>

  # Valid Component Model binary (magic + component preamble)
  @valid_component <<0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00>>

  # A reagent built against cyfr:host: the shipped files reagent, a
  # version that never changes, built from its source as its stamp says.
  # Its exports are async, so it needs `cm-async`.
  @reagent Path.expand("../../../../seed/entries/local/r/files/1.0.0/reagent.wasm", __DIR__)

  # What it imports: the two cyfr:host interfaces it calls, and the WASI
  # interfaces Rust's standard library brings.
  @reagent_imports ["cyfr:host/types@1.0.0", "cyfr:host/storage@1.0.0"] ++
                     for(
                       i <-
                         ~w(io/poll clocks/monotonic-clock io/error io/streams cli/stdout
                            cli/stderr cli/stdin cli/environment cli/exit cli/terminal-input
                            cli/terminal-output cli/terminal-stdin cli/terminal-stdout
                            cli/terminal-stderr),
                       do: "wasi:#{i}@0.2.12"
                     )

  # A core module exporting a function named "run": the magic and
  # version 1, a type section of one () -> (), a function section of one
  # function of type 0, an export section naming it "run", and its empty
  # body.
  @core_module_with_export <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>> <>
                             <<0x01, 0x04, 0x01, 0x60, 0x00, 0x00>> <>
                             <<0x03, 0x02, 0x01, 0x00>> <>
                             <<0x07, 0x07, 0x01, 0x03, "run", 0x00, 0x00>> <>
                             <<0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B>>

  describe "a padded component" do
    test "is valid at exactly every size, across the widths its length's encoding takes" do
      seed = File.read!(@reagent)

      for extra <- [10, 11, 129, 130, 131, 132, 16_386, 16_387, 16_388] do
        padded = Prima.Test.PaddedComponent.pad(seed, byte_size(seed) + extra)
        assert byte_size(padded) == byte_size(seed) + extra
        assert {:ok, %{exports: exports}} = Wasm.validate(padded), "#{extra} bytes more"
        assert {:ok, %{exports: ^exports}} = Wasm.validate(seed)
      end

      assert_raise ArgumentError, ~r/pads to #{byte_size(seed) + 10} bytes or more/, fn ->
        Prima.Test.PaddedComponent.pad(seed, byte_size(seed) + 9)
      end
    end
  end

  describe "validate/1" do
    test "admits a reagent as large as a runner can fetch, and refuses one byte more" do
      max = Prima.HostAPI.max_artifact_bytes()
      seed = File.read!(@reagent)

      assert {:ok, %{size: ^max}} = Wasm.validate(Prima.Test.PaddedComponent.pad(seed, max))

      over = Prima.Test.PaddedComponent.pad(seed, max + 1)
      assert {:error, {:too_large, size, ^max} = reason} = Wasm.validate(over)
      assert size == max + 1

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               Prima.Refusal.classify(reason)

      assert message ==
               "The reagent is #{max + 1} bytes, and a reagent runs only up to #{max} " <>
                 "bytes; make it smaller to register it."
    end

    test "validates Component Model binary" do
      {:ok, result} = Wasm.validate(@valid_component)

      assert result.valid == true
      assert result.size == 8
      assert String.starts_with?(result.digest, "sha256:")
      assert result.exports == []
      assert result.imports == []
      assert result.complete == true
    end

    test "reads a reagent's exports and imports, whatever they are named" do
      {:ok, result} = Wasm.validate(File.read!(@reagent))

      assert result.exports == ["api"]
      assert result.imports == @reagent_imports
      assert result.complete == true

      # Its exports' types are ascribed by a component wit-component nests
      # in it, whose imports are that component's own names.
      assert [%{digest: "sha256:" <> _}] = result.components
    end

    # A reagent with two libraries composed into it by wac plug
    # (`tests/wasm/embed/`): it is admitted, and each library's bytes are
    # one of its nested components, found by its digest.
    test "admits a composed reagent and reads each component nested at its top level" do
      embed = Path.expand("../../../../tests/wasm/embed", __DIR__)
      digest = &Prima.Digest.sha256(File.read!(Path.join(embed, &1)))

      {:ok, result} = Wasm.validate(File.read!(Path.join(embed, "embedder.wasm")))

      assert result.exports == ["test:embedder/api@0.1.0"]
      assert result.complete == true
      assert Enum.all?(result.imports, &String.starts_with?(&1, "wasi:"))

      nested = Map.new(result.components, &{&1.digest, &1})
      assert map_size(nested) == 3
      assert %{complete: true, imports: indicators} = nested[digest.("indicators.wasm")]
      assert Enum.all?(indicators, &String.starts_with?(&1, "wasi:"))
      assert %{complete: true, imports: []} = nested[digest.("stats.wasm")]

      # The third is the embedder's own component, which imports both.
      assert [own] =
               Map.values(Map.drop(nested, [digest.("indicators.wasm"), digest.("stats.wasm")]))

      assert "test:indicators/api@0.1.0" in own.imports
      assert "test:stats/api@0.1.0" in own.imports
    end

    test "refuses a core module as one, whatever it exports, in a sentence the refusal answers" do
      for core <- [@core_module, @core_module_with_export] do
        assert {:error, {:core_module, message} = reason} = Wasm.validate(core)
        assert message =~ "core WebAssembly module, not a component"

        assert %Prima.Refusal{class: :invalid_argument, message: ^message} =
                 Prima.Refusal.classify(reason)
      end
    end

    test "rejects non-binary input" do
      assert {:error, :not_binary} = Wasm.validate(nil)
      assert {:error, :not_binary} = Wasm.validate(123)
      assert {:error, :not_binary} = Wasm.validate(%{})
    end

    test "rejects too small binary" do
      assert {:error, :too_small} = Wasm.validate(<<0, 1, 2, 3>>)
    end

    test "rejects invalid magic bytes" do
      invalid = <<0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00>>
      assert {:error, :invalid_magic_bytes} = Wasm.validate(invalid)
    end

    test "rejects unsupported version" do
      invalid = <<0x00, 0x61, 0x73, 0x6D, 0x02, 0x00, 0x00, 0x00>>
      assert {:error, {:unsupported_version, _}} = Wasm.validate(invalid)
    end

    test "rejects oversized binary" do
      result = Wasm.validate(String.duplicate("x", 100))
      assert {:error, :invalid_magic_bytes} = result
    end
  end
end
