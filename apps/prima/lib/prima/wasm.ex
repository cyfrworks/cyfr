# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Wasm do
  @moduledoc """
  WebAssembly component validation for the Compendium registry.

  Validates a built reagent before it is registered. Only component-model
  binaries are admitted: a core WebAssembly module is refused
  (`{:core_module, sentence}`), since registration is where an artifact
  enters and the runner (`apps/locus/runner`) runs components only.

  ## Validation Steps

  1. Size limits - At most the largest reagent a runner can fetch
     (`Prima.HostAPI.max_artifact_bytes/0`), refused
     `{:too_large, size, max}`
  2. Magic bytes check - Verify `\\0asm` header
  3. Preamble check - A component's layer preamble; a core module's
     version 1 is refused as a core module, anything else as unsupported
  4. Export and import extraction - The names of the component's
     top-level exports and imports, and each component nested at its top
     level, by its digest and import names: a library composed into a
     reagent is one (`Prima.Manifest.Embeds.verify/2`)
  5. Content digest - Compute SHA-256 hash for deduplication
  6. Features - The component is valid WebAssembly that uses none of the
     features the runtime refuses (`Prima.ReagentFeatures`), checked
     last

  A reagent's exports are its own interfaces, whatever they are named:
  nothing here expects one. Its functions and their types are
  `Prima.JsonForm`'s to describe.

  ## Usage

      {:ok, result} = Prima.Wasm.validate(wasm_bytes)
      # => %{
      #      valid: true,
      #      digest: "sha256:abc123...",
      #      size: 12345,
      #      exports: ["api"],
      #      imports: ["cyfr:host/http@1.0.0", "wasi:io/streams@0.2.12"],
      #      complete: true,
      #      components: [%{digest: "sha256:…", imports: [...], complete: true}]
      #    }
  """

  # WASM magic bytes: \0asm
  @wasm_magic <<0x00, 0x61, 0x73, 0x6D>>

  # A core module's version 1 (MVP)
  @wasm_version_1 <<0x01, 0x00, 0x00, 0x00>>

  # Component Model preamble (layer 0)
  @component_preamble <<0x0D, 0x00, 0x01, 0x00>>

  # Minimum valid WASM size (magic + version or preamble = 8 bytes)
  @min_size 8

  # The sentence a core module is refused with, which `Prima.Refusal`
  # answers as it is.
  @core_module_refusal "The binary is a core WebAssembly module, not a component; " <>
                         "CYFR registers and runs WebAssembly components only."

  @doc """
  Validate a WebAssembly component and read its names.

  - `{:ok, metadata}` - `:valid` (always true), `:digest` (SHA-256 of the
    bytes), `:size`, `:exports` and `:imports` (the top-level names, in
    section order), `:complete` (whether every export and import
    record was parsed; a name list is whole only when it is true) and
    `:components`, each component nested at the top level, in section
    order: its `:digest` (SHA-256 of its bytes as they stand in the
    section), its `:imports` and its own `:complete`. Only the top level
    is walked: a component nested inside a nested one is part of that
    one's bytes.
  - `{:error, {:core_module, sentence}}` - The binary is a core module
  - `{:error, reason}` - Validation failed otherwise
  """
  @spec validate(term()) :: {:ok, map()} | {:error, term()}
  def validate(bytes) when is_binary(bytes) do
    with :ok <- check_size(bytes),
         :ok <- check_magic(bytes),
         :ok <- check_preamble(bytes),
         :ok <- Prima.ReagentFeatures.check(bytes) do
      {exports, imports, complete?, components} = extract_names(bytes, true)

      {:ok,
       %{
         valid: true,
         digest: Prima.Digest.sha256(bytes),
         size: byte_size(bytes),
         exports: exports,
         imports: imports,
         complete: complete?,
         components: components
       }}
    end
  end

  def validate(_), do: {:error, :not_binary}

  # ============================================================================
  # Validation Steps
  # ============================================================================

  defp check_size(bytes) when byte_size(bytes) < @min_size do
    {:error, :too_small}
  end

  defp check_size(bytes) do
    max = Prima.HostAPI.max_artifact_bytes()

    if byte_size(bytes) > max, do: {:error, {:too_large, byte_size(bytes), max}}, else: :ok
  end

  defp check_magic(<<@wasm_magic, _rest::binary>>), do: :ok
  defp check_magic(_), do: {:error, :invalid_magic_bytes}

  defp check_preamble(<<@wasm_magic, @component_preamble, _rest::binary>>), do: :ok

  defp check_preamble(<<@wasm_magic, @wasm_version_1, _rest::binary>>),
    do: {:error, {:core_module, @core_module_refusal}}

  defp check_preamble(<<@wasm_magic, version::binary-size(4), _rest::binary>>) do
    {:error, {:unsupported_version, version}}
  end

  # ============================================================================
  # Component-Model Export and Import Extraction
  # ============================================================================

  # Component section ids (their own id space): 4 is a nested
  # `component`, 10 is `import`, 11 is `export`.
  @component_section_component 4
  @component_section_import 10
  @component_section_export 11

  # Walk the component's top-level sections and collect the names of every
  # export and import record. `complete?` is false when any record used an
  # encoding this parser does not walk, so a caller reading the names can
  # fail closed instead of trusting a partial answer.
  #
  # Grammar (the component binary format):
  #   import     ::= name:<externname> desc:<externdesc>
  #   export     ::= name:<externname> sort idx:leb opt:byte
  #   externname ::= tag:byte(0x00|0x01) len:leb name:bytes
  #   sort       ::= 0x00 core-sort:byte | 0x01..0x05
  #   opt        ::= 0x00 (no ascribed type) | 0x01 externdesc (not walked)
  #   externdesc ::= 0x00 0x11 idx | 0x01 idx | 0x02 valuebound
  #                | 0x03 typebound | 0x04 idx | 0x05 idx
  #   valuebound ::= 0x00 idx | 0x01 valtype
  #   typebound  ::= 0x00 idx | 0x01
  #   valtype    ::= a primitive type's byte (0x64..0x7f) | a type index (s33)
  #
  # `top?` is whether these are the outer component's sections: only its
  # nested components are kept, so a nested one's own are skipped unread.
  defp extract_names(<<_header::binary-size(8), sections::binary>>, top?) do
    walk_sections(sections, {[], [], []}, true, top?)
  end

  defp walk_sections(<<>>, {exports, imports, components}, complete?, _top?),
    do: {Enum.reverse(exports), Enum.reverse(imports), complete?, Enum.reverse(components)}

  defp walk_sections(
         <<id::8, rest::binary>>,
         {exports, imports, components} = names,
         complete?,
         top?
       ) do
    case parse_leb128_u32(rest) do
      {:ok, size, remaining} when byte_size(remaining) >= size ->
        <<content::binary-size(^size), next::binary>> = remaining

        {names, complete?} =
          case id do
            @component_section_export ->
              {found, ok?} = section(content, &export_record/1)
              {{Enum.reverse(found) ++ exports, imports, components}, complete? and ok?}

            @component_section_import ->
              {found, ok?} = section(content, &import_record/1)
              {{exports, Enum.reverse(found) ++ imports, components}, complete? and ok?}

            @component_section_component when top? ->
              {{exports, imports, [nested(content) | components]}, complete?}

            _other ->
              {names, complete?}
          end

        walk_sections(next, names, complete?, top?)

      _truncated_or_bad_leb ->
        {Enum.reverse(exports), Enum.reverse(imports), false, Enum.reverse(components)}
    end
  end

  # A component nested at the top level: its digest, and the names it
  # imports, read as the outer component's are. Bytes that are no
  # component's are named by their digest and read as incomplete.
  defp nested(<<@wasm_magic, @component_preamble, _rest::binary>> = bytes) do
    {_exports, imports, complete?, []} = extract_names(bytes, false)
    %{digest: Prima.Digest.sha256(bytes), imports: imports, complete: complete?}
  end

  defp nested(bytes), do: %{digest: Prima.Digest.sha256(bytes), imports: [], complete: false}

  # A section's records, each read by `record`, as `{names, complete?}`.
  defp section(content, record) do
    case parse_leb128_u32(content) do
      {:ok, count, rest} -> records(rest, count, record, [])
      {:error, _} -> {[], false}
    end
  end

  defp records(_rest, 0, _record, names), do: {Enum.reverse(names), true}

  defp records(rest, count, record, names) do
    case record.(rest) do
      {:ok, name, rest} -> records(rest, count - 1, record, [name | names])
      # Any shape surprise: keep what parsed; later records cannot be
      # trusted.
      :error -> {Enum.reverse(names), false}
    end
  end

  defp export_record(rest) do
    with {:ok, name, rest} <- extern_name(rest),
         {:ok, rest} <- skip_component_sortidx(rest),
         <<0x00, rest::binary>> <- rest do
      {:ok, name, rest}
    else
      _ -> :error
    end
  end

  defp import_record(rest) do
    with {:ok, name, rest} <- extern_name(rest),
         {:ok, rest} <- skip_externdesc(rest) do
      {:ok, name, rest}
    else
      _ -> :error
    end
  end

  defp extern_name(<<tag::8, rest::binary>>) when tag in [0x00, 0x01] do
    with {:ok, len, rest} <- parse_leb128_u32(rest),
         <<name::binary-size(^len), rest::binary>> <- rest do
      {:ok, name, rest}
    else
      _ -> :error
    end
  end

  defp extern_name(_rest), do: :error

  defp skip_externdesc(<<0x00, 0x11, rest::binary>>), do: skip_index(rest)

  defp skip_externdesc(<<tag::8, rest::binary>>) when tag in [0x01, 0x04, 0x05],
    do: skip_index(rest)

  defp skip_externdesc(<<0x02, 0x00, rest::binary>>), do: skip_index(rest)
  defp skip_externdesc(<<0x02, 0x01, rest::binary>>), do: skip_valtype(rest)
  defp skip_externdesc(<<0x03, 0x00, rest::binary>>), do: skip_index(rest)
  defp skip_externdesc(<<0x03, 0x01, rest::binary>>), do: {:ok, rest}
  defp skip_externdesc(_rest), do: :error

  defp skip_valtype(<<byte::8, rest::binary>>) when byte in 0x64..0x7F, do: {:ok, rest}
  defp skip_valtype(rest), do: skip_index(rest)

  defp skip_index(rest) do
    case parse_leb128_u32(rest) do
      {:ok, _idx, rest} -> {:ok, rest}
      {:error, _} -> :error
    end
  end

  defp skip_component_sortidx(<<0x00, _core_sort::8, rest::binary>>), do: skip_index(rest)

  defp skip_component_sortidx(<<sort::8, rest::binary>>) when sort in 0x01..0x05,
    do: skip_index(rest)

  defp skip_component_sortidx(_), do: :error

  # Parse unsigned LEB128 encoded 32-bit integer
  defp parse_leb128_u32(binary, result \\ 0, shift \\ 0)

  defp parse_leb128_u32(<<byte::8, rest::binary>>, result, shift) when shift < 35 do
    value = Bitwise.band(byte, 0x7F)
    new_result = Bitwise.bor(result, Bitwise.bsl(value, shift))

    if Bitwise.band(byte, 0x80) == 0 do
      {:ok, new_result, rest}
    else
      parse_leb128_u32(rest, new_result, shift + 7)
    end
  end

  defp parse_leb128_u32(<<>>, _result, _shift), do: {:error, :incomplete_leb128}
  defp parse_leb128_u32(_binary, _result, _shift), do: {:error, :leb128_overflow}
end
