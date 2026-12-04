# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ReagentFeaturesTest do
  @moduledoc """
  The validator a reagent passes before it is stored or compiled: the
  pinned wasm-tools accepts each refused feature's name, a shipped
  reagent passes it, and it fails closed. A validator not installed,
  answering other than valid or invalid, or past its deadline refuses the
  reagent; it reads the reagent on its standard input with no
  environment, and nothing of the reagent is written anywhere.

  The shared vectors (`tests/fixtures/reagent_features.json`) hold the
  refused features and their families to the module's, each refusal's
  sentence to `Prima.Refusal.message/1`'s, and every case to what
  `check/1` answers with the pinned validator; each feature's guest is
  valid with its feature on and every other refused one off, and invalid
  with its feature off; and a refusal for a feature is logged naming the
  feature's family. The runner crate's tests (`apps/locus/runner/tests`)
  hold its engine to the same cases.

  Each test that installs another validator puts the configured one back.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prima.ReagentFeatures

  @reagent Path.expand(
             "../../../../seed/entries/local/r/http/2.0.1/reagent.wasm",
             __DIR__
           )

  @reagent_wit Path.expand(
                 "../../../../seed/entries/local/r/http/2.0.1/src/wit/http.wit",
                 __DIR__
               )

  @root Path.expand("../../../..", __DIR__)

  @vectors Path.join(@root, "tests/fixtures/reagent_features.json")
           |> File.read!()
           |> Jason.decode!()

  # The features a refused feature's guest needs beside its own, which
  # the validator admits it only with: the stackful ABI and the more async
  # builtins are forms of component-model async, and GC's structs are GC
  # types.
  @builds_on %{
    "cm-async-stackful" => ["cm-async"],
    "cm-more-async-builtins" => ["cm-async"],
    "gc" => ["gc-types"]
  }

  setup do
    configured = Application.fetch_env!(:prima, :wasm_tools)

    on_exit(fn ->
      Application.put_env(:prima, :wasm_tools, configured)
      :ok = ReagentFeatures.install!()
    end)

    %{validator: configured}
  end

  # A stand-in validator: a shell script, its body a function of its own
  # directory, with no PATH to look anything up by, since the check hands
  # it an empty environment. One that answers reads its input to the end
  # first, as wasm-tools does.
  defp fake!(body) do
    dir = Path.join(System.tmp_dir!(), "fake-validator-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "wasm-tools")
    File.write!(path, "#!/bin/sh\n" <> body.(dir) <> "\n")
    File.chmod!(path, 0o755)
    {dir, path}
  end

  # The validator runs as the check runs it, with no environment: a nil value
  # unsets each inherited name.
  defp no_env, do: Enum.map(System.get_env(), fn {name, _value} -> {name, nil} end)

  defp install!(path) do
    Application.put_env(:prima, :wasm_tools, path)
    ReagentFeatures.install!()
  end

  test "the pinned validator accepts every refused feature's name, and a shipped reagent passes",
       %{validator: validator} do
    bytes = File.read!(@reagent)
    assert ReagentFeatures.check(bytes) == :ok

    # An unknown name is a usage error (status 2), never a refusal of the
    # reagent; each name the check passes is the pinned version's own.
    for flag <- ReagentFeatures.refused() do
      assert {_output, 0} =
               System.cmd(validator, ["validate", "--features=-" <> flag, @reagent],
                 env: no_env()
               )
    end

    assert {_output, 2} =
             System.cmd(validator, ["validate", "--features=-no-such-feature", @reagent],
               env: no_env(),
               stderr_to_stdout: true
             )
  end

  test "install! refuses a path that is not absolute, names nothing, or is not executable" do
    {dir, _path} = fake!(fn _dir -> "exit 0" end)
    plain = Path.join(dir, "plain")
    File.write!(plain, "")
    File.chmod!(plain, 0o644)

    for {path, words} <- [
          {"_tools/wasm-tools", "is not an absolute path"},
          {Path.join(dir, "missing"), "names no executable file"},
          {plain, "names no executable file"},
          {dir, "names no executable file"}
        ] do
      assert_raise ArgumentError, ~r/#{words}/, fn -> install!(path) end
    end
  end

  test "with no validator installed, a reagent is refused unchecked" do
    :persistent_term.erase({ReagentFeatures, :validator})

    log =
      capture_log(fn ->
        assert ReagentFeatures.check(File.read!(@reagent)) ==
                 {:error, :reagent_validator_unavailable}
      end)

    assert log =~ "no validator is installed"
  end

  test "a validator that ends other than valid or invalid refuses the reagent" do
    {_dir, path} = fake!(fn _dir -> "/usr/bin/cat > /dev/null\nexit 3" end)
    install!(path)

    log =
      capture_log(fn ->
        assert ReagentFeatures.check(File.read!(@reagent)) ==
                 {:error, :reagent_validator_unavailable}
      end)

    assert log =~ "it ended with status 3"
  end

  test "a validator that refuses with its own defaults too names the reagent invalid" do
    {_dir, path} = fake!(fn _dir -> "/usr/bin/cat > /dev/null\nexit 1" end)
    install!(path)
    bytes = File.read!(@reagent)

    capture_log(fn ->
      assert ReagentFeatures.check(bytes) ==
               {:error, {:reagent_invalid, Prima.Digest.sha256(bytes)}}
    end)
  end

  test "a validator past its deadline is killed with its process group, and the reagent refused" do
    {dir, path} = fake!(&"echo $$ > #{&1}/pid\nexec /bin/sleep 30")
    install!(path)

    log =
      capture_log(fn ->
        assert ReagentFeatures.check(File.read!(@reagent)) ==
                 {:error, :reagent_validator_unavailable}
      end)

    assert log =~ "did not answer within 10000 ms and was killed"
    pid = dir |> Path.join("pid") |> File.read!() |> String.trim()
    Prima.Test.Wait.wait_until(fn -> not running?(pid) end, 5_000, "the validator to be gone")
  end

  test "the validator reads the reagent on its input, with an empty environment" do
    {dir, path} =
      fake!(fn dir ->
        ~s"""
        /usr/bin/cat > #{dir}/received
        /usr/bin/env > #{dir}/env
        exit 0
        """
      end)

    install!(path)
    System.put_env("CYFR_VALIDATOR_ENV_PROBE", "must-not-leak")
    on_exit(fn -> System.delete_env("CYFR_VALIDATOR_ENV_PROBE") end)
    bytes = File.read!(@reagent)

    assert ReagentFeatures.check(bytes) == :ok

    assert File.read!(Path.join(dir, "received")) == bytes
    env = File.read!(Path.join(dir, "env"))
    refute env =~ "CYFR_VALIDATOR_ENV_PROBE"
    refute env =~ "HOME="
    # In the stand-in's owned directory, the check wrote only its receipt
    # files beside the validator executable.
    assert Enum.sort(File.ls!(dir)) == ["env", "received", "wasm-tools"]
  end

  describe "wit/1" do
    @api_wit """
    package local:greet@0.1.0;

    interface api {
      /// Greets a city.
      greet: func(city: string) -> string;
    }

    world greeter {
      export api;
    }
    """

    test "reads a reagent's WIT and a folder's, as Prima.JsonForm compares them" do
      host = File.read!(Path.join(@root, "wit/host.wit"))
      http = File.read!(@reagent_wit)

      assert {:ok, %{"worlds" => [_root], "packages" => _}} =
               ReagentFeatures.wit(File.read!(@reagent))

      assert {:ok, %{"worlds" => worlds}} =
               ReagentFeatures.wit(
                 {:folder, [{["http.wit"], http}, {["deps", "cyfr-host", "host.wit"], host}]}
               )

      assert length(worlds) == 2

      assert {:ok, %{"interfaces" => [%{"name" => "api"}]}} =
               ReagentFeatures.wit({:folder, [{["greet.wit"], @api_wit}]})
    end

    test "WIT it cannot read, and a folder file outside its rules, are wit_invalid" do
      capture_log(fn ->
        assert ReagentFeatures.wit("not a component") == {:error, :wit_invalid}

        assert ReagentFeatures.wit({:folder, [{["greet.wit"], "package local:greet;\nworld {"}]}) ==
                 {:error, :wit_invalid}
      end)

      for files <- [
            [{["..", "greet.wit"], @api_wit}],
            [{["greet.txt"], @api_wit}],
            [{[], @api_wit}],
            [{["greet.wit"], @api_wit}, {["greet.wit"], @api_wit}],
            :not_a_list
          ] do
        assert ReagentFeatures.wit({:folder, files}) == {:error, :wit_invalid}, inspect(files)
      end
    end

    test "with no validator installed, it is unavailable" do
      Prima.Test.Env.erase_persistent_term({ReagentFeatures, :validator})

      log =
        capture_log(fn ->
          assert ReagentFeatures.wit({:folder, [{["greet.wit"], @api_wit}]}) ==
                   {:error, :reagent_validator_unavailable}
        end)

      assert log =~ "a WIT folder refused unchecked: no validator is installed"
    end

    test "a folder is written for its run alone and removed after it" do
      {dir, path} =
        fake!(fn dir ->
          ~s"""
          echo "$4" > #{dir}/folder
          /usr/bin/find "$4" -type f | /usr/bin/sort > #{dir}/files
          /usr/bin/stat -c %a "$4" > #{dir}/mode
          echo '{"worlds": []}'
          """
        end)

      install!(path)

      assert ReagentFeatures.wit(
               {:folder, [{["greet.wit"], @api_wit}, {["deps", "x", "x.wit"], "package x:x;"}]}
             ) == {:ok, %{"worlds" => []}}

      folder = dir |> Path.join("folder") |> File.read!() |> String.trim()

      assert File.read!(Path.join(dir, "files")) ==
               "#{folder}/deps/x/x.wit\n#{folder}/greet.wit\n"

      assert File.read!(Path.join(dir, "mode")) == "700\n"
      refute File.exists?(folder)
    end

    test "an answer past its bound is wit_invalid" do
      {_dir, path} =
        fake!(fn _dir ->
          "/usr/bin/cat > /dev/null\n/usr/bin/head -c #{ReagentFeatures.wit_max_bytes() + 1} /dev/zero"
        end)

      install!(path)

      capture_log(fn ->
        assert ReagentFeatures.wit(File.read!(@reagent)) == {:error, :wit_invalid}
      end)
    end
  end

  describe "passes remembered" do
    # A stand-in that answers `status` to every run, an empty WIT on a
    # pass, and counts its runs.
    defp counting!(status) do
      {dir, path} = fake!(&counting_body(&1, status))
      install!(path)
      {dir, path}
    end

    defp counting_body(dir, status) do
      ~s"""
      /usr/bin/cat > /dev/null
      echo run >> #{dir}/runs
      [ "$1" = component ] && [ #{status} = 0 ] && echo '{"worlds": []}'
      exit #{status}
      """
    end

    defp runs(dir) do
      case File.read(Path.join(dir, "runs")) do
        {:ok, runs} -> runs |> String.split("\n", trim: true) |> length()
        {:error, :enoent} -> 0
      end
    end

    test "the same question of the same bytes runs the validator once" do
      {dir, _path} = counting!(0)
      bytes = File.read!(@reagent)
      folder = {:folder, [{["greet.wit"], @api_wit}]}

      assert ReagentFeatures.check(bytes) == :ok
      assert ReagentFeatures.check(bytes) == :ok
      assert runs(dir) == 1

      assert ReagentFeatures.wit(bytes) == {:ok, %{"worlds" => []}}
      assert ReagentFeatures.wit(bytes) == {:ok, %{"worlds" => []}}
      assert ReagentFeatures.wit(folder) == {:ok, %{"worlds" => []}}
      assert ReagentFeatures.wit(folder) == {:ok, %{"worlds" => []}}
      assert runs(dir) == 3
    end

    test "other bytes, a validator replaced, rewritten or installed again, run again" do
      {dir, path} = counting!(0)
      bytes = File.read!(@reagent)

      assert ReagentFeatures.check(bytes) == :ok
      assert ReagentFeatures.check(bytes <> <<0>>) == :ok

      assert ReagentFeatures.wit({:folder, [{["other.wit"], @api_wit}]}) ==
               {:ok, %{"worlds" => []}}

      assert runs(dir) == 3

      # Replaced as the pinned installer replaces it: a new file renamed
      # into place.
      fresh = Path.join(dir, "fresh")
      File.write!(fresh, "#!/bin/sh\n" <> counting_body(dir, 0) <> "\n")
      File.chmod!(fresh, 0o755)
      File.rename!(fresh, path)
      assert ReagentFeatures.check(bytes) == :ok
      assert runs(dir) == 4

      # Rewritten in place.
      File.write!(path, "#!/bin/sh\n" <> counting_body(dir, 0) <> "\n# rewritten\n")
      assert ReagentFeatures.check(bytes) == :ok
      assert runs(dir) == 5

      install!(path)
      assert ReagentFeatures.check(bytes) == :ok
      assert runs(dir) == 6
      assert ReagentFeatures.check(bytes) == :ok
      assert runs(dir) == 6
    end

    test "a refusal and a missing answer are asked again" do
      bytes = File.read!(@reagent)

      for {status, answer} <- [
            {1, {:error, {:reagent_invalid, Prima.Digest.sha256(bytes)}}},
            {3, {:error, :reagent_validator_unavailable}}
          ] do
        {dir, _path} = counting!(status)

        capture_log(fn ->
          assert ReagentFeatures.check(bytes) == answer
          once = runs(dir)
          assert ReagentFeatures.check(bytes) == answer
          assert runs(dir) == 2 * once

          assert {:error, _} = ReagentFeatures.wit(bytes)
          assert {:error, _} = ReagentFeatures.wit(bytes)
          assert runs(dir) == 2 * once + 2
        end)
      end
    end
  end

  describe "the shared vectors" do
    defp case_bytes(%{"path" => path}), do: File.read!(Path.join(@root, path))
    defp case_bytes(%{"hex" => hex}), do: Base.decode16!(hex, case: :lower)

    defp outcome(:ok), do: "admitted"
    defp outcome({:error, {refusal, _digest}}), do: Atom.to_string(refusal)

    test "the refused features and their families are the module's" do
      assert @vectors["refused"] == ReagentFeatures.refused()

      assert Enum.map(ReagentFeatures.families(), fn {family, flags} ->
               {Atom.to_string(family), flags}
             end) == Enum.sort_by(@vectors["families"], &family_order/1)

      assert Enum.flat_map(ReagentFeatures.families(), &elem(&1, 1)) ==
               ReagentFeatures.refused()
    end

    test "each refusal's sentence is Prima.Refusal's, its digest in its place" do
      digest = Prima.Digest.sha256("a reagent")

      for {refusal, sentence} <- @vectors["sentences"] do
        assert Prima.Refusal.message({String.to_existing_atom(refusal), digest}) ==
                 String.replace(sentence, "{digest}", digest)
      end

      assert Enum.sort(Map.keys(@vectors["sentences"])) ==
               ["reagent_feature_refused", "reagent_invalid"]
    end

    test "every case is what check/1 answers with the pinned validator" do
      cases = @vectors["cases"]

      capture_log(fn ->
        for vector <- cases do
          assert outcome(ReagentFeatures.check(case_bytes(vector))) == vector["outcome"],
                 vector["why"]
        end
      end)

      # Every refused feature has a guest, threads two: an atomic
      # instruction and a shared memory each use it alone.
      features = for %{"feature" => feature} <- cases, uniq: true, do: feature
      assert Enum.sort(features) == Enum.sort(ReagentFeatures.refused())
      assert Enum.any?(cases, &Map.has_key?(&1, "hex"))
      assert Enum.count(cases, &(&1["outcome"] == "admitted")) >= 3
    end

    test "a refusal for a feature is logged naming the family of the feature its guest uses" do
      families =
        for %{"outcome" => "reagent_feature_refused", "feature" => feature} = vector <-
              @vectors["cases"] do
          bytes = case_bytes(vector)
          digest = Prima.Digest.sha256(bytes)

          {family, _features} =
            Enum.find(@vectors["families"], fn {_family, features} -> feature in features end)

          log =
            capture_log(fn ->
              assert ReagentFeatures.check(bytes) ==
                       {:error, {:reagent_feature_refused, digest}}
            end)

          assert log =~
                   "[Prima.ReagentFeatures] #{digest} refused: it uses the #{family} feature",
                 vector["why"]

          family
        end

      # Every family is named but async's: the validator's own defaults
      # leave each of its features off now that base async is admitted, so
      # a guest using one is an invalid reagent, refused before any
      # family is looked for.
      async = Map.fetch!(@vectors["families"], "async")

      for %{"feature" => feature} = vector <- @vectors["cases"], feature in async do
        assert vector["outcome"] == "reagent_invalid", vector["why"]
      end

      assert Enum.sort(Enum.uniq(families)) ==
               Enum.sort(Map.keys(@vectors["families"]) -- ["async"])
    end

    test "each feature's guest uses its feature and no other refused one", %{validator: validator} do
      for %{"feature" => feature, "path" => path} = vector <- @vectors["cases"] do
        on = [feature | Map.get(@builds_on, feature, [])]
        off = ReagentFeatures.refused() -- on
        file = Path.join(@root, path)

        assert validate(validator, [
                 "--features=" <> Enum.join(on ++ Enum.map(off, &("-" <> &1)), ","),
                 file
               ]) == 0,
               vector["why"]

        assert validate(validator, ["--features=-" <> feature, file]) == 1, vector["why"]
      end
    end
  end

  defp validate(validator, args) do
    {_output, status} =
      System.cmd(validator, ["validate" | args], env: no_env(), stderr_to_stdout: true)

    status
  end

  defp family_order({family, _flags}),
    do: Enum.find_index(ReagentFeatures.families(), &(Atom.to_string(elem(&1, 0)) == family))

  # Whether the process `pid` names still runs: gone, or a zombie its
  # killed parent left for init to reap.
  defp running?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not String.contains?(stat, ") Z ")
      {:error, _} -> false
    end
  end
end
