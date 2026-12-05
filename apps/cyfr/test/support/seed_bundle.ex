# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.SeedBundle do
  @moduledoc """
  A private seed tree for one test: the shipped Aqua tree and the named
  reagents at their newest shipped version, copied from the repository's
  `seed/` without build droppings. Points `:seed_path` at it until the
  test exits. A test whose turns run on a few shipped reagents lays those
  alone, since every entry the seed holds is copied into its athanor,
  indexed and consented.

  A shipped entry lives at `seed/entries/local/{kind}/{name}/{version}`,
  its kind the reference's letter (`r` a reagent, `t` a tincture), as
  `Compendium.EntryPath` lays an installed one.
  """

  @repo_seed Path.expand("../../../../seed", __DIR__)
  @table :cyfr_test_seed_bundle

  @doc """
  Create the memo table once per VM, owned by the calling test-runner
  process so it outlives every test. Idempotent; computes on the spot when
  absent.
  """
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  defp memo(key, compute) do
    case :ets.whereis(@table) do
      :undefined ->
        compute.()

      _table ->
        case :ets.lookup(@table, key) do
          [{^key, value}] ->
            value

          [] ->
            value = compute.()
            :ets.insert(@table, {key, value})
            value
        end
    end
  end

  @doc "Point `:seed_path` at an empty temp tree until the test exits."
  @spec isolate!() :: String.t()
  def isolate!, do: seed_tree!("seed_isolate", &File.mkdir_p!/1)

  @doc "Copy `source` into a private tree and point `:seed_path` at it until the test exits."
  @spec isolate_from!(String.t()) :: String.t()
  def isolate_from!(source) when is_binary(source),
    do: seed_tree!("seed_isolate", &File.cp_r!(source, &1))

  @typedoc """
  A shipped entry: `kind` its letter, `ref` its versionless reference
  (`r:local.files`) and `rel` its version folder under `seed/entries`
  (`local/r/files/1.0.1`).
  """
  @type unit :: %{
          name: String.t(),
          version: String.t(),
          kind: String.t(),
          rel: String.t(),
          ref: String.t(),
          manifest: map()
        }

  @doc """
  The newest shipped local entry of `kind` (`"r"` or `"t"`) named `name`.
  Raises when that name is absent.
  """
  @spec local_unit!(String.t(), String.t(), String.t()) :: unit()
  def local_unit!(seed \\ @repo_seed, kind, name)
      when is_binary(seed) and kind in ["r", "t"] and is_binary(name) do
    case seed |> shipped_units(kind) |> Enum.filter(&(&1.name == name)) |> newest_by_name() do
      [unit] -> unit
      [] -> raise("no local/#{kind}/#{name} under #{Path.join(seed, "entries")}")
    end
  end

  defp shipped_units(@repo_seed, kind) do
    memo({:shipped_units, kind}, fn -> scan_shipped_units(@repo_seed, kind) end)
  end

  defp shipped_units(seed, kind), do: scan_shipped_units(seed, kind)

  defp scan_shipped_units(seed, kind) do
    entries = Path.join(seed, "entries")
    glob = Path.join([entries, "local", kind, "*", "*", "cyfr-manifest.json"])

    for path <- Prima.Test.SourceTree.files!(glob) do
      version_dir = Path.dirname(path)
      name = Path.basename(Path.dirname(version_dir))

      %{
        name: name,
        version: Path.basename(version_dir),
        kind: kind,
        rel: Path.relative_to(version_dir, entries),
        ref: "#{kind}:local.#{name}",
        manifest: Jason.decode!(File.read!(path))
      }
    end
  end

  defp newest_by_name(units) do
    units
    |> Enum.group_by(& &1.name)
    |> Enum.map(fn {_name, versions} ->
      hd(Compendium.Semver.sort_desc_by(versions, & &1.version))
    end)
  end

  @doc """
  Lay the tree with the reagents `reagents` names, each at its newest
  shipped version, set `:seed_path` to it, and answer its path. Its Aqua
  runs on the crew member `seat!/2` lays, on the brain `r:local.openai`,
  as a shipped athanor's does once its person has chosen one.
  """
  @spec lay!([String.t()]) :: String.t()
  def lay!(reagents) when is_list(reagents) do
    units = Enum.map(reagents, &local_unit!("r", &1))

    seed_tree!("seed_bundle", fn dir ->
      File.mkdir_p!(dir)
      File.cp_r!(Path.join(@repo_seed, "aqua"), Path.join(dir, "aqua"))
      seat!(dir)

      for %{rel: rel} <- units do
        copy_unit!(
          Path.join([@repo_seed, "entries", rel]),
          Path.join([dir, "entries", rel])
        )
      end
    end)
  end

  @seat_member "claude"
  @brain_ref "r:local.openai"

  @doc """
  The crew member a laid tree's Aqua runs on (`seat!/2`).
  """
  @spec seat_member() :: String.t()
  def seat_member, do: @seat_member

  @doc """
  Seat the Aqua tree under `dir` on a crew member of the tree's own: the
  shipped soul names no member and the seed ships no crew, so a tree
  whose turns run on one brain lays a member on it (`member!/3`), and the
  soul's file names it. `opts`: `:member` (`seat_member/0`) and the
  member's own (`member!/3`).
  """
  @spec seat!(Path.t(), keyword()) :: :ok
  def seat!(dir, opts \\ []) do
    {member, opts} = Keyword.pop(opts, :member, @seat_member)
    :ok = member!(dir, member, opts)

    soul = Path.join([dir, "aqua", "aqua.md"])
    "---\n" <> rest = File.read!(soul)
    File.write!(soul, "---\nmember: " <> member <> "\n" <> rest)
  end

  @doc """
  Lay a crew member of the tree's own in the Aqua tree under `dir`, before
  an athanor is filled from it, so the member is one the athanor's seed
  ships and the bootstrap vouches for it. `opts`: `:title` (the name),
  `:description` (the brain it answers on), `:avoid` (none), the brain,
  `:brain_ref` (`r:local.openai`) or `:program`, `:model`
  (`claude-sonnet-5-5`) and `:mode` (`auto`). Any other option raises, so
  a caller naming the brain by another key is not seated on the default.
  """
  @spec member!(Path.t(), String.t(), keyword()) :: :ok
  def member!(dir, name, opts \\ []) do
    opts = Keyword.validate!(opts, ~w(title description avoid brain_ref program model mode)a)
    program = Keyword.get(opts, :program)
    brain = if program, do: nil, else: Keyword.get(opts, :brain_ref, @brain_ref)

    crew = Path.join([dir, "aqua", "crew"])
    File.mkdir_p!(crew)

    File.write!(
      Path.join(crew, name <> ".md"),
      Compendium.AquaAgent.serialize(%{
        name: name,
        title: Keyword.get(opts, :title, name),
        description: Keyword.get(opts, :description, "Answers on #{brain || program}"),
        avoid: Keyword.get(opts, :avoid),
        disabled: false,
        brain_ref: brain,
        program: program,
        model: Keyword.get(opts, :model, "claude-sonnet-5-5"),
        options: %{},
        mode: Keyword.get(opts, :mode, "auto")
      })
    )
  end

  # A tree of this test's own, filled by `fill`, and `:seed_path` pointed at
  # it until the test exits. Its removal is registered before anything is
  # written, so a fill that fails part-way leaves nothing behind.
  defp seed_tree!(prefix, fill) do
    dir = temp_dir(prefix)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    fill.(dir)
    Prima.Test.Env.put_app_env(:arca, :seed_path, dir)
    dir
  end

  defp copy_unit!(src, dest) do
    for {file, rel} <- cached_unit_files(src) do
      target = Path.join(dest, rel)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(file, target)
    end
  end

  defp cached_unit_files(src) do
    memo({:unit_files, src}, fn ->
      src
      |> Path.join("**")
      |> Prima.Test.SourceTree.files!(match_dot: false)
      |> Enum.reject(&(String.contains?(&1, "/target/") or File.dir?(&1)))
      |> Enum.map(&{&1, Path.relative_to(&1, src)})
    end)
  end

  # `System.unique_integer/1` starts over identically in every fresh VM, so
  # it alone names the same directory for two direct runs of one checkout.
  defp temp_dir(prefix) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}_#{suffix}")
  end
end
