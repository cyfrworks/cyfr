# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.BulkArgumentLogTest do
  @moduledoc """
  An argument an operation declares as bulk content (`Prima.Arg`'s
  `bulk: true`) is what a log records as its size and digest, never its
  bytes, and the catalog's bulk positions are exactly the arguments whose
  content is kept out of the log: file content, a state value, which
  reaches the gate declared bulk, a registry report's words and the
  target they name, and a header or a program's setting that is no vault
  reference. The call log's own rows are
  `Sanctum.Gate.AttachmentBytesLogTest`'s.
  """

  use ExUnit.Case, async: true

  alias Prima.Arg

  defp measured(value) do
    bytes = if is_binary(value), do: value, else: :erlang.term_to_binary(value)

    %{
      "size" => byte_size(bytes),
      "digest" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }
  end

  defp files do
    Arg.new(
      "files",
      {:array,
       Arg.new(
         nil,
         {:record,
          [
            Arg.new("filename", :string, required: true),
            Arg.new("data", :string, required: true, bulk: true)
          ]}
       )}
    )
  end

  describe "the log's projection of a call" do
    test "measures bulk content at any depth and keeps every other value" do
      input = %{
        "files" => [%{"filename" => "a.txt", "data" => "aaaa"}],
        "label" => "kept"
      }

      assert Arg.logged([files(), Arg.new("label", :string)], input) == %{
               "files" => [%{"filename" => "a.txt", "data" => measured("aaaa")}],
               "label" => "kept"
             }
    end

    test "measures whole a value whose shape does not match a declaration holding bulk content" do
      for malformed <- [%{"data" => "bbbb"}, "bbbb"] do
        assert Arg.logged([files()], %{"files" => malformed}) == %{"files" => measured(malformed)}
      end

      # An array of something other than the records it declares: each item
      # is measured whole.
      assert %{"files" => [%{"size" => _, "digest" => "sha256:" <> _}]} =
               logged = Arg.logged([files()], %{"files" => [["bbbb"]]})

      refute inspect(logged) =~ "bbbb"
    end

    test "keeps an absent or null value as it is" do
      assert Arg.logged([files()], %{}) == %{}
      assert Arg.logged([files()], %{"files" => nil}) == %{"files" => nil}
    end

    test "keeps a vault reference at a position that measures literals, and nothing else there" do
      env = Arg.new("env", {:map, Arg.new(nil, :string, bulk: :literal)})
      kept = %{"A" => "vault:gh", "B" => "Bearer vault:gh"}

      literals = %{
        "C" => "sk-1",
        "D" => "vault:",
        "E" => "secret:gh",
        "F" => "",
        "G" => "x y vault:gh"
      }

      assert Arg.logged([env], %{"env" => Map.merge(kept, literals)}) == %{
               "env" => Map.merge(kept, Map.new(literals, fn {k, v} -> {k, measured(v)} end))
             }

      # A map of something other than the strings it declares, or no map.
      assert Arg.logged([env], %{"env" => %{"A" => ["sk-1"]}}) == %{
               "env" => %{"A" => measured(["sk-1"])}
             }

      assert Arg.logged([env], %{"env" => "A=sk-1"}) == %{"env" => measured("A=sk-1")}
    end

    test "keeps a reference only when it is the whole value and its name has no whitespace" do
      env = Arg.new("env", {:map, Arg.new(nil, :string, bulk: :literal)})
      logged = fn value -> Arg.logged([env], %{"env" => %{"A" => value}})["env"]["A"] end

      for value <- [
            "sk-1 vault:gh",
            "vault:gh sk-1",
            "vault:gh\nsk-1",
            "vault:gh\n",
            "vault:gh\u00A0sk-1",
            "sk-1",
            "Bearer sk-1",
            "Bearer sk-1 vault:gh",
            "sk-1vault:gh",
            "Token vault:gh",
            # An entry whose name holds a space cannot be told from these.
            "vault:my key",
            "Bearer vault:my key"
          ] do
        assert logged.(value) == measured(value)
      end

      # What stays: no grammar tells this secret from an entry's name.
      assert logged.("vault:sk-1") == "vault:sk-1"
    end

    test "only a string argument carries bulk content" do
      for bulk <- [true, :literal],
          do: assert_raise(ArgumentError, fn -> Arg.new("n", :integer, bulk: bulk) end)

      assert_raise ArgumentError, fn -> Arg.new("n", :string, bulk: :other) end
    end
  end

  describe "the catalog's bulk positions" do
    test "are exactly the arguments whose content is kept out of the log: file content, a state value, a report, a header and a setting" do
      positions =
        for provider <- Sanctum.Catalog.available_providers(),
            tool <- provider.tools(),
            operation <- Map.get(tool, :operations, []),
            arg <- operation.args,
            path <- bulk_paths(arg, arg.name),
            do: "#{operation.tool}.#{operation.action} #{path}"

      # aqua.create takes no content: only the soul has a prompt, and it is
      # edited with update, never created. A state value, a frame's or
      # Aqua's, is logged by its size and digest as a file's content is, and
      # so are a registry report's words and whom it names. A connection's
      # headers and a program's environment keep their vault references.
      assert Enum.sort(Enum.uniq(positions)) == [
               "aqua.skill_create content",
               "aqua.skill_file content",
               "aqua.skill_update content",
               "aqua.update content",
               "browser.page files[].content",
               "build.validate wasm_base64",
               "canvas.write files{}",
               "connections.create config.headers{}",
               "connections.update config.headers{}",
               "file.write content",
               "notes.keep content",
               "notes.pin content",
               "programs.create config.env{}",
               "programs.update config.env{}",
               "registry.report details",
               "registry.report target_entry_ref",
               "registry.report target_namespace",
               "shared_thread.attach files[].data",
               "source.edit edits[].content",
               "source.write content",
               "state.put value",
               "thread.attach files[].data",
               "thread.post files[].data",
               "threads.put value"
             ]
    end
  end

  defp bulk_paths(%Arg{bulk: bulk}, path) when bulk != false, do: [path]
  defp bulk_paths(%Arg{type: {:array, item}}, path), do: bulk_paths(item, path <> "[]")
  defp bulk_paths(%Arg{type: {:map, value}}, path), do: bulk_paths(value, path <> "{}")

  defp bulk_paths(%Arg{type: {:record, fields}}, path),
    do: Enum.flat_map(fields, &bulk_paths(&1, path <> "." <> &1.name))

  defp bulk_paths(%Arg{}, _path), do: []
end
