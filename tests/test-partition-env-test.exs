# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
System.put_env("CYFR_TEST_PARTITION_ENV_LIBRARY", "1")
Code.require_file("../scripts/test-partition-env.exs", __DIR__)
System.delete_env("CYFR_TEST_PARTITION_ENV_LIBRARY")
ExUnit.start()

defmodule Cyfr.TestPartitionEnvTest do
  use ExUnit.Case, async: false
  alias Cyfr.TestPartitionEnv, as: Env

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "partition-env-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    keys = ~w(CYFR_TEST_RUN_ROOT MIX_TEST_PARTITION MIX_BUILD_PATH)

    old = Map.new(keys, &{&1, System.get_env(&1)})
    Enum.each(keys, &System.delete_env/1)

    on_exit(fn ->
      File.rm_rf!(root)

      Enum.each(old, fn {key, value} ->
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end)
    end)

    %{root: root}
  end

  test "each partition has its own root, its values shell-safe", %{root: root} do
    run = Path.join(root, "run 'one'")
    File.mkdir_p!(run)
    Env.prepare!(run, 2)
    first = File.read!(Path.join(run, "p1.env"))
    second = File.read!(Path.join(run, "p2.env"))
    refute first == second
    assert first =~ "p1/tmp"
    assert second =~ "p2/tmp"

    {output, 0} =
      System.cmd("bash", [
        "-c",
        "source \"$1\"; printf %s \"$CYFR_TEST_RUN_ROOT\"; test -d \"$TMPDIR\"",
        "test",
        Path.join(run, "p1.env")
      ])

    assert output == Path.join(run, "p1")
  end

  test "test config consumes the partition root", %{root: root} do
    System.put_env("CYFR_TEST_RUN_ROOT", root)
    System.put_env("MIX_TEST_PARTITION", "3")
    config_path = Path.expand("../config/test.exs", __DIR__)
    arca = Config.Reader.read!(config_path, env: :test)[:arca]
    assert arca[Arca.Repo][:database] == Path.join(root, "test.db")
    assert arca[Arca.Test.SuiteBoot][:storage] == {:local, Path.join(root, "data")}
    assert arca[:seed_path] == Path.join(root, "seed")
  end

  test "direct config evaluations isolate roots without a runner and include checkout and partition" do
    System.put_env("MIX_TEST_PARTITION", "7")
    config_path = Path.expand("../config/test.exs", __DIR__)
    first = Config.Reader.read!(config_path, env: :test)[:arca]
    second = Config.Reader.read!(config_path, env: :test)[:arca]
    {:local, first_root} = first[Arca.Test.SuiteBoot][:storage]
    {:local, second_root} = second[Arca.Test.SuiteBoot][:storage]
    refute first_root == second_root
    refute first[Arca.Repo][:database] == second[Arca.Repo][:database]
    assert first_root =~ "cyfr_test_#{:erlang.phash2(Path.expand("."))}_"
    assert first_root =~ "_p7/data"
    assert Path.dirname(first_root) == Path.dirname(first[Arca.Repo][:database])
  end

  defp record(failures), do: :erlang.term_to_binary({1, failures})
  defp read_record(path), do: path |> File.read!() |> :erlang.binary_to_term()

  # A run directory seeded from the canonical record of checkout `root`,
  # and the record each of its partitions ends with: a map, `:all`, `:seed`
  # (it never reached its suite's end) or `:missing`.
  defp partition_run(root, name, count, ends) do
    run = Path.join(root, name)
    File.mkdir_p!(run)
    Env.failures_seed!(run, count, root)

    for {partition, final} <- ends do
      file = Path.join([run, "p#{partition}", "failures"])

      case final do
        :seed -> :ok
        :missing -> File.rm!(file)
        :all -> File.write!(file, :erlang.term_to_binary({1, :all}))
        %{} = failures -> File.write!(file, record(failures))
      end
    end

    run
  end

  @a {ATest, :"test a"}
  @b {BTest, :"test b"}
  @c {CTest, :"test c"}

  test "the seed copies the canonical record to the base and every partition", %{root: root} do
    canonical = Path.join(root, "_build/test/test_failures")
    run = Path.join(root, "run")
    File.mkdir_p!(run)
    Env.failures_seed!(run, 2, root)
    # No canonical record yet: every copy is the empty record.
    for file <- ["base", "p1/failures", "p2/failures"] do
      assert read_record(Path.join(run, file)) == {1, %{}}
    end

    File.mkdir_p!(Path.dirname(canonical))
    File.write!(canonical, record(%{@a => "/a_test.exs"}))
    Env.failures_seed!(run, 2, root)

    for file <- ["base", "p1/failures", "p2/failures"] do
      assert File.read!(Path.join(run, file)) == File.read!(canonical)
    end

    # A record of :all is marked for the runner, which then drops --failed.
    refute File.exists?(Path.join(run, "base-all"))
    File.write!(canonical, :erlang.term_to_binary({1, :all}))
    Env.failures_seed!(run, 2, root)
    assert File.exists?(Path.join(run, "base-all"))

    System.put_env("MIX_BUILD_PATH", "_build/other")
    assert Env.canonical_failures(root) == Path.join(root, "_build/other/test_failures")
  end

  test "the merge unites the partitions' new failures and removes what passed", %{root: root} do
    canonical = Path.join(root, "_build/test/test_failures")
    run = partition_run(root, "union", 2, [{1, %{@a => "/a"}}, {2, %{@b => "/b"}}])
    Env.failures_merge!(run, [1, 2], nil, root)
    assert read_record(canonical) == {1, %{@a => "/a", @b => "/b"}}

    # A passed in partition 1; B failed again in partition 2, which held it.
    run = partition_run(root, "removal", 2, [{1, %{@b => "/b"}}, {2, %{@a => "/a", @b => "/b"}}])
    Env.failures_merge!(run, [1, 2], nil, root)
    assert read_record(canonical) == {1, %{@b => "/b"}}
  end

  test "a partition that never finished, or left no record, contributes nothing", %{root: root} do
    canonical = Path.join(root, "_build/test")
    File.mkdir_p!(canonical)
    canonical = Path.join(canonical, "test_failures")
    File.write!(canonical, record(%{@a => "/a", @b => "/b"}))
    run = partition_run(root, "partial", 3, [{1, :seed}, {2, :missing}, {3, %{@a => "/a"}}])
    Env.failures_merge!(run, [1, 2, 3], nil, root)
    # Partition 3 passed B; 1 and 2 say nothing of A or B.
    assert read_record(canonical) == {1, %{@a => "/a"}}
    # A partition the runner did not start is not read at all.
    run = partition_run(root, "unstarted", 2, [{1, %{@a => "/a", @c => "/c"}}, {2, %{}}])
    Env.failures_merge!(run, [1], nil, root)
    assert read_record(canonical) == {1, %{@a => "/a", @c => "/c"}}
  end

  test "an :all on either side", %{root: root} do
    canonical = Path.join(root, "_build/test/test_failures")
    run = partition_run(root, "partition-all", 2, [{1, :all}, {2, %{@a => "/a"}}])
    Env.failures_merge!(run, [1, 2], nil, root)
    assert read_record(canonical) == {1, :all}

    # A base of :all: the union of what the partitions recorded.
    run = partition_run(root, "base-all", 2, [{1, %{@b => "/b"}}, {2, %{@c => "/c"}}])
    Env.failures_merge!(run, [1, 2], nil, root)
    assert read_record(canonical) == {1, %{@b => "/b", @c => "/c"}}

    # ...unless a partition never finished and still holds the seed's :all.
    File.write!(canonical, :erlang.term_to_binary({1, :all}))
    run = partition_run(root, "base-all-partial", 2, [{1, %{@b => "/b"}}, {2, :seed}])
    Env.failures_merge!(run, [1, 2], nil, root)
    assert read_record(canonical) == {1, :all}

    # ...and any run of less than every file to its end, such as one
    # shard's, leaves it owed though every partition it started finished,
    # and says why; the same partitions of a whole run settle it.
    File.write!(canonical, :erlang.term_to_binary({1, :all}))
    run = partition_run(root, "base-all-shard", 4, [{1, %{}}, {3, %{}}])

    said =
      ExUnit.CaptureIO.capture_io(fn -> Env.failures_merge!(run, [1, 3], "shard 1/2", root) end)

    assert read_record(canonical) == {1, :all}

    assert said =~
             "the failures record stays :all, the whole suite's rerun still owed: this run had shard 1/2"

    run = partition_run(root, "base-all-whole", 4, [{1, %{}}, {3, %{}}])

    assert ExUnit.CaptureIO.capture_io(fn -> Env.failures_merge!(run, [1, 3], nil, root) end) ==
             ""

    assert read_record(canonical) == {1, %{}}
  end

  test "two merges in a row each keep the other's result", %{root: root} do
    canonical = Path.join(root, "_build/test/test_failures")
    File.mkdir_p!(Path.dirname(canonical))
    File.write!(canonical, record(%{@a => "/a", @b => "/b"}))
    # Two runs seeded from the same record, ending in either order.
    first = partition_run(root, "first", 1, [{1, %{@b => "/b", @c => "/c"}}])
    second = partition_run(root, "second", 1, [{1, %{@a => "/a"}}])
    Env.failures_merge!(first, [1], nil, root)
    assert read_record(canonical) == {1, %{@b => "/b", @c => "/c"}}
    Env.failures_merge!(second, [1], nil, root)
    assert read_record(canonical) == {1, %{@c => "/c"}}
  end

  test "the merge replaces the record whole, by a rename", %{root: root} do
    canonical = Path.join(root, "_build/test/test_failures")
    File.mkdir_p!(Path.dirname(canonical))
    File.write!(canonical, record(%{@a => "/a"}))
    %{inode: before} = File.stat!(canonical)
    run = partition_run(root, "renamed", 1, [{1, %{@a => "/a", @b => "/b"}}])
    Env.failures_merge!(run, [1], nil, root)
    # A new file took the old one's name: a reader never sees a part of it.
    refute File.stat!(canonical).inode == before
    refute File.exists?(canonical <> ".partial")
    assert read_record(canonical) == {1, %{@a => "/a", @b => "/b"}}

    # A merge that cannot write its new record leaves the old one whole.
    old = File.read!(canonical)
    File.mkdir_p!(canonical <> ".partial")
    run = partition_run(root, "unwritable", 1, [{1, %{@c => "/c"}}])
    assert_raise File.Error, fn -> Env.failures_merge!(run, [1], nil, root) end
    assert File.read!(canonical) == old
  end

  test "the weights table's grammar", %{root: root} do
    table = Path.join(root, "weights.tsv")
    File.write!(table, "# comment\n12.5\tapps/a/test/a_test.exs\n3\tapps/b/test/b_test.exs\n")

    assert Env.weights!(table, true) == %{
             "apps/a/test/a_test.exs" => 12.5,
             "apps/b/test/b_test.exs" => 3.0
           }

    # Only the default table's absence means equal weights.
    assert Env.weights!(Path.join(root, "absent.tsv"), false) == %{}
    assert_raise Env.Refusal, fn -> Env.weights!(Path.join(root, "absent.tsv"), true) end
    assert_raise Env.Refusal, fn -> Env.weights!(root, false) end

    for bad <- ["12.5 apps/a_test.exs", "x\tapps/a_test.exs", "1\t", "", "1\ta\tb", "-1\ta"] do
      File.write!(table, "1\tok_test.exs\n#{bad}\n")
      assert_raise Env.Refusal, ~r/line 2/, fn -> Env.weights!(table, false) end
    end
  end

  test "the split: largest first, to the lightest partition, ties to the lower number" do
    assert Env.median(%{}) == 1.0
    assert Env.median(%{"a" => 1.0, "b" => 5.0, "c" => 3.0}) == 3.0
    assert Env.median(%{"a" => 1.0, "b" => 5.0}) == 3.0

    units = [{"a", 1.0}, {"b", 9.0}, {"c", 4.0}, {"d", 4.0}, {"e", 2.0}]
    assert Env.split(units, 2) == [["b", "a"], ["c", "d", "e"]]
    assert Env.split(Enum.reverse(units), 2) == Env.split(units, 2)
    # Equal weights fill the partitions in turn.
    assert Env.split([{"x", 1.0}, {"y", 1.0}, {"z", 1.0}], 2) == [["x", "z"], ["y"]]
    assert Env.split([{"x", 1.0}], 3) == [["x"], [], []]
  end
end
