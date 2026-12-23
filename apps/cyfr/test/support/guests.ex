# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Guests do
  @moduledoc """
  The suite's reagents (`test_wasm/`, each built from its source and the
  WIT folder beside it), their bytes and their WIT folders, as a test
  registers or lays one:

    * `:reagent` (`guests/reagent.wat`) imports nothing; `api#run` answers
      `{"ran": true}`, or traps when its `trap` argument is true.
    * `:echo` (`guests/echo.wat`) imports nothing; `api#echo(number: f64,
      count: option<u32>, flag: option<bool>)` answers the arguments it
      received.
    * `:watch` (`guests/watch.wat`) imports nothing; `api#look(news:
      option<string>, error: option<string>)` answers a record of the
      `news`, or the error in its place.
    * `:chat_fixture` (`chat_fixture/`) exports `model:chat/chat@1.0.0` and
      plays the script its request carries (`Cyfr.Test.ChatFixture`).
    * `:step_stub` (`step_stub/`) exports `model:chat/chat@1.0.0` and
      answers at once (`Cyfr.Test.StepBench`).
    * `:nested_probe` (`../integration/runtime/support/test_wasm/
      nested_probe/`) drives `cyfr:host/invoke` on command: `api#echo` and
      `api#steps`.

  Registration describes a reagent from its component and its WIT folder
  together, so a test hands both: `wasm/1` with `unit_files/1` to
  `Compendium.Registry.publish_bytes/4`, or `lay!/2` into a version
  directory of an entry tree.
  """

  @test_wasm Path.expand("test_wasm", __DIR__)

  @dirs %{
    reagent: {Path.join(@test_wasm, "guests"), "reagent.wasm", "wit/reagent"},
    echo: {Path.join(@test_wasm, "guests"), "echo.wasm", "wit/echo"},
    watch: {Path.join(@test_wasm, "guests"), "watch.wasm", "wit/watch"},
    chat_fixture: {Path.join(@test_wasm, "chat_fixture"), "chat_fixture.wasm", "wit"},
    step_stub: {Path.join(@test_wasm, "step_stub"), "step_stub.wasm", "wit"},
    nested_probe:
      {Path.expand("../integration/runtime/support/test_wasm/nested_probe", __DIR__),
       "nested_probe.wasm", "wit"}
  }

  @guests Map.keys(@dirs)

  # Each guest's bytes and WIT folder, read at compile time: a rebuilt guest
  # recompiles this module.
  @read (for {guest, {dir, wasm, wit}} <- @dirs, into: %{} do
           wasm_path = Path.join(dir, wasm)
           wit_root = Path.join(dir, wit)
           @external_resource wasm_path

           files =
             for path <- Path.wildcard(Path.join(wit_root, "**/*.wit")) do
               @external_resource path
               {["wit" | Path.split(Path.relative_to(path, wit_root))], File.read!(path)}
             end

           {guest, {File.read!(wasm_path), Enum.sort(files)}}
         end)

  @typedoc "A guest of the suite."
  @type guest :: :reagent | :echo | :watch | :chat_fixture | :step_stub | :nested_probe

  @doc """
  The directory the guest is built in: its source, its binary and its WIT
  folder; a Rust guest's README records the digests its build printed.
  """
  @spec dir(guest()) :: Path.t()
  def dir(guest) when guest in @guests, do: elem(Map.fetch!(@dirs, guest), 0)

  @doc "The guest's component, its bytes."
  @spec wasm(guest()) :: binary()
  def wasm(guest) when guest in @guests, do: elem(Map.fetch!(@read, guest), 0)

  @doc """
  The guest's WIT folder as the unit files a registration takes
  (`publish_bytes/4`'s `:unit_files`): `{["wit" | segments], bytes}`, each
  `.wit` file of the folder.
  """
  @spec unit_files(guest()) :: [{[String.t()], binary()}]
  def unit_files(guest) when guest in @guests, do: elem(Map.fetch!(@read, guest), 1)

  @doc """
  Lay the guest into `dir`, a reagent's version directory of an entry
  tree (`entries/{publisher}/r/{name}/{version}/`): its component as
  `reagent.wasm` and its WIT folder as `wit/`. The manifest is the
  caller's. Answers `dir`.
  """
  @spec lay!(Path.t(), guest()) :: Path.t()
  def lay!(dir, guest) when guest in @guests do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "reagent.wasm"), wasm(guest))

    for {segments, bytes} <- unit_files(guest) do
      path = Path.join([dir | segments])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end

    dir
  end
end
