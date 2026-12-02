# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.HostStateTest do
  @moduledoc """
  The host's state (`Cyfr.HostState`): each boot's generation is the next
  of the one its folder holds, a folder that holds none refuses the boot's,
  and an athanor's ledger entry lies where removal finds it, holding the
  athanor, until it is forgotten.
  """

  # The configured folder and the minted generation are the BEAM's own.
  use ExUnit.Case, async: false

  alias Cyfr.HostState
  alias Prima.Instance.Wire

  setup do
    root = Path.join(System.tmp_dir!(), "cyfr_host_state_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, generation_file: Path.join(root, "controller.generation")}
  end

  describe "the generation" do
    test "is 1 for a folder that holds none, and each next one after the one it holds",
         %{root: root, generation_file: file} do
      assert HostState.next_generation(root) == {:ok, 1}
      assert File.read!(file) == "1"
      assert HostState.next_generation(root) == {:ok, 2}
      assert File.read!(file) == "2"

      File.write!(file, "41\n")
      assert HostState.next_generation(root) == {:ok, 42}
      assert File.read!(file) == "42"
      assert File.ls!(root) == ["controller.generation"]
    end

    test "is refused for a file that holds no generation, which is left as it was",
         %{root: root, generation_file: file} do
      File.mkdir_p!(root)

      for text <- ["", "0", "-3", "seven", "4 5"] do
        File.write!(file, text)
        assert HostState.next_generation(root) == {:error, :malformed}, inspect(text)
        assert File.read!(file) == text
      end
    end

    test "is minted once for the boot from the configured folder, and refuses the boot when it cannot be",
         %{root: root, generation_file: file} do
      previous = Application.fetch_env(:cyfr, :host_state_path)
      minted = HostState.generation()

      on_exit(fn ->
        case previous do
          {:ok, path} -> Application.put_env(:cyfr, :host_state_path, path)
          :error -> Application.delete_env(:cyfr, :host_state_path)
        end

        if minted,
          do: :persistent_term.put({HostState, :generation}, minted),
          else: :persistent_term.erase({HostState, :generation})
      end)

      Application.put_env(:cyfr, :host_state_path, root)
      File.mkdir_p!(root)
      File.write!(file, "6")

      assert HostState.mint_generation() == :ok
      assert HostState.generation() == 7
      assert File.read!(file) == "7"

      File.write!(file, "seven")
      assert_raise RuntimeError, ~r/generation could not be minted/, &HostState.mint_generation/0
      assert HostState.generation() == 7
    end
  end

  describe "the athanor ledger" do
    test "holds an athanor at its CYFR's entry for it until it is forgotten", %{root: root} do
      instance = Arca.Test.SuiteBoot.instance()
      athanor = Wire.encode(instance, "ath_ledger")
      digest = Base.encode16(:crypto.hash(:sha256, athanor), case: :lower)
      entry = Path.join([root, "controller", "athanors", instance.id, digest])

      assert HostState.record_athanor(root, athanor) == :ok
      assert File.read!(entry) == athanor
      assert HostState.record_athanor(root, athanor) == :ok
      assert File.ls!(Path.dirname(entry)) == [digest]

      assert HostState.forget_athanor(root, athanor) == :ok
      refute File.exists?(entry)
      assert HostState.forget_athanor(root, athanor) == :ok
    end

    test "takes one athanor recorded many times at once, each record landing whole",
         %{root: root} do
      athanor = Wire.encode(Arca.Test.SuiteBoot.instance(), "ath_together")

      results =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> HostState.record_athanor(root, athanor) end) end)
        |> Task.await_many()

      assert results == List.duplicate(:ok, 8)
      [folder] = Path.wildcard(Path.join([root, "controller", "athanors", "*"]))
      assert [entry] = File.ls!(folder)
      assert File.read!(Path.join(folder, entry)) == athanor
    end

    test "has no entry for an id that names no CYFR", %{root: root} do
      for id <- ["ath_bare", "x/ath_short", ""] do
        assert HostState.record_athanor(root, id) == {:error, :not_an_athanor}
        assert HostState.forget_athanor(root, id) == {:error, :not_an_athanor}
      end

      refute File.exists?(root)
    end
  end
end
