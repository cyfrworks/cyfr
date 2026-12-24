# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Locus.CompileLockTest do
  @moduledoc """
  A Rust reagent's `Cargo.lock` across its builds, built for real by the
  Locus builds service over the signed build wire
  (`Cyfr.Test.LocusService`): the first build resolves one and it is kept
  in the unit; later builds are locked to it, so a dependency added without
  re-resolving fails with cargo's own message and the kept lock stands;
  `resolve` re-resolves and keeps the new lock, which the next build is
  locked to.
  """
  use ExUnit.Case, async: false

  alias Compendium.Builds.Provider
  alias Compendium.EntryPath
  alias Cyfr.Test.LocusService

  @moduletag :requires_rust
  # Each real build starts with a fresh Cargo home: a cold registry download
  # can outlast the repo's ownership timeout while this test holds its connection.
  @timeout_ms 900_000
  @moduletag timeout: @timeout_ms

  @reference "r:local.locker:0.1.0"
  @src EntryPath.version_dir("r", "local", "locker", "0.1.0") ++ ["src"]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    dir = Path.join(System.tmp_dir!(), "compile_lock_#{System.unique_integer([:positive])}")
    prev = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, dir})

    on_exit(fn ->
      if prev,
        do: Application.put_env(:arca, :test_storage, prev),
        else: Application.delete_env(:arca, :test_storage)

      File.rm_rf!(dir)
    end)

    # Registered after the restore, so it runs before it: the builds'
    # registrations stop while the tree they write is still theirs.
    Cyfr.Test.Sandbox.stop_work_on_exit()
    LocusService.configure!()

    ctx = Sanctum.TestContext.local()
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))

    # The reagent is created as an author creates one, by its scaffold (an
    # entry is never laid by writes), with the reagent's Cargo.toml template
    # and the scaffold's own source and WIT folder, which the builds compile.
    assert {:ok, %{reference: @reference}} =
             Compendium.Scaffold.create(ctx, "locker", "r", "0.1.0")

    {:ok, ctx: ctx}
  end

  test "create, build, add a dependency, re-resolve, rebuild", %{ctx: ctx} do
    assert Cyfr.RuntimeConfig.locus_builds_url() == LocusService.url()

    # A reagent as its scaffold made it builds with nothing to warn of.
    told = build_lines()
    assert {:ok, %{status: "compiled"}} = compile(ctx)
    lines = told.()
    assert Enum.any?(lines, &(&1 =~ "Compiling"))
    assert Enum.filter(lines, &(&1 =~ "warning")) == []

    assert {:ok, first_lock} = Arca.get(Sanctum.Context.actor(ctx), @src ++ ["Cargo.lock"])
    assert first_lock =~ ~s(name = "wit-bindgen"\nversion = "0.64.0"\n)
    refute first_lock =~ ~s(name = "smallvec")

    {:ok, cargo_toml} = Arca.get(Sanctum.Context.actor(ctx), @src ++ ["Cargo.toml"])

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        @src ++ ["Cargo.toml"],
        String.replace(cargo_toml, "[dependencies]\n", "[dependencies]\nsmallvec = \"1\"\n")
      )

    assert {:error, reason} = compile(ctx)
    assert Sanctum.Refusals.render(reason) =~ "--locked"
    assert {:ok, ^first_lock} = Arca.get(Sanctum.Context.actor(ctx), @src ++ ["Cargo.lock"])

    assert {:ok, %{status: "compiled"}} = compile(ctx, %{"resolve" => true})
    assert {:ok, resolved_lock} = Arca.get(Sanctum.Context.actor(ctx), @src ++ ["Cargo.lock"])
    assert resolved_lock =~ ~s(name = "smallvec")

    assert {:ok, %{status: "compiled"}} = compile(ctx)
    assert {:ok, ^resolved_lock} = Arca.get(Sanctum.Context.actor(ctx), @src ++ ["Cargo.lock"])

    # Each successful build started its registration; it ends while the
    # tree it writes is still this test's.
    Prima.Test.Wait.wait_until(
      fn -> Task.Supervisor.children(Compendium.Builds.TaskSupervisor) == [] end,
      60_000,
      "the builds' registrations to finish"
    )
  end

  # The lines the builds tell from here on, read by calling what this answers.
  defp build_lines do
    test = self()
    ref = make_ref()

    :telemetry.attach(
      {__MODULE__, ref},
      [:cyfr, :locus, :build, :progress],
      fn _event, _measures, %{message: message}, _config -> send(test, {ref, message}) end,
      nil
    )

    fn ->
      :telemetry.detach({__MODULE__, ref})
      drain(ref, [])
    end
  end

  defp drain(ref, lines) do
    receive do
      {^ref, line} -> drain(ref, [line | lines])
    after
      0 -> Enum.reverse(lines)
    end
  end

  defp compile(ctx, extra \\ %{}) do
    Provider.handle(
      "build",
      ctx,
      Map.merge(%{"action" => "compile", "reference" => @reference}, extra)
    )
  end
end
