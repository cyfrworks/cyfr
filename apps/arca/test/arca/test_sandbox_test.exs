# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.SandboxTest do
  @moduledoc """
  The sandbox owner at a test's end (`Arca.Test.Sandbox`): a setting the
  test wrote goes with its transaction, and the settings cache, one per
  node, agrees with the store once the owner is gone, whatever read the
  setting before that, the test itself or work ending after it.

  Each case's check runs in an `on_exit` registered before the owner's,
  so after the rollback, and reads the store as it stands outside every
  sandbox.

  The owner holds its checkout as long as the test may run: a `:timeout`
  past the repo's ownership timeout outlasts it, and a named
  `:ownership_timeout` still ends the checkout when it says. Those cases
  take their owner on an opening of their own, whose pool ends an owner
  after 500 ms, so the test outlives it in a second.
  """

  use ExUnit.Case, async: false

  alias Arca.PlatformSettings

  @key "a_sandboxed_cap"
  @defaults %{@key => %{default: 50, stale: :refuse}}

  setup tags do
    before = PlatformSettings.installed()
    instance = instance()

    on_exit(fn ->
      {:ok, pool} = Arca.Instance.pool(instance)

      after_rollback =
        Arca.Instance.bind(instance, fn ->
          Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
            PlatformSettings.effective(instance, @key)
          end)
        end)

      if before,
        do: PlatformSettings.install_defaults!(before),
        else: PlatformSettings.uninstall()

      assert after_rollback == {:ok, 50}
    end)

    Arca.Test.Sandbox.setup!(tags)
    PlatformSettings.install_defaults!(Map.merge(before || %{}, @defaults))
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp put!(value) do
    {:ok, %{revision: revision}} = PlatformSettings.all(instance())
    {:ok, _next} = PlatformSettings.put(instance(), @key, value, revision, "test")
  end

  test "a setting the test wrote and read is not read from the cache after its rollback" do
    put!(1_000_000)
    assert PlatformSettings.effective(instance(), @key) == {:ok, 1_000_000}
  end

  test "a setting written and read in a transaction the test rolled back itself is not read " <>
         "from the cache after the owner's rollback" do
    assert {:error, :undone} =
             Arca.Repo.transaction(fn ->
               put!(1_000_000)
               assert PlatformSettings.effective(instance(), @key) == {:ok, 1_000_000}
               Arca.Repo.rollback(:undone)
             end)

    assert PlatformSettings.get(instance(), @key) == {:error, :not_found}
  end

  test "a setting read after the test's own invalidation, as its work ends, is not read from " <>
         "the cache after its rollback" do
    put!(1_000_000)
    instance = instance()
    on_exit(fn -> PlatformSettings.effective(instance, @key) end)
    PlatformSettings.invalidate(instance, @key)
  end

  describe "the checkout's ownership" do
    @repo_ms 500

    setup do
      folder =
        Path.join(System.tmp_dir!(), "sandbox-ownership-#{System.unique_integer([:positive])}")

      on_exit(fn -> Arca.Test.StoppedOpening.remove_folder!(folder) end)
      %{folder: folder}
    end

    @tag timeout: 30_000
    test "a test's :timeout past the repo's ownership timeout keeps its connection that long",
         ctx do
      instance = owned!(ctx)
      # sleep-ok: the pool's own ownership timeout passing, which nothing signals
      Process.sleep(3 * @repo_ms)
      assert %{rows: [[1]]} = read!(instance)
    end

    # Named to the owner alone: the module's own owner, on the suite's pool,
    # takes the test's tags too.
    @tag timeout: 30_000
    test "a named :ownership_timeout still ends the checkout when it says", ctx do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          instance = owned!(Map.put(ctx, :ownership_timeout, 100))
          # sleep-ok: the named ownership timeout passing, which nothing signals
          Process.sleep(3 * @repo_ms)

          assert_raise DBConnection.OwnershipError, ~r/using mode :manual/, fn ->
            read!(instance)
          end
        end)

      assert log =~ "owned the connection for longer than 100ms"
    end

    # An opening whose pool ends an owner after @repo_ms, and this test's
    # owner on it, taken with the repo configured so.
    defp owned!(%{folder: folder} = tags) do
      config = Keyword.put(Application.fetch_env!(:arca, Arca.Repo), :ownership_timeout, @repo_ms)

      Prima.Test.Env.with_app_env(:arca, Arca.Repo, config, fn ->
        instance = %Prima.Instance{
          id: Prima.Instance.new_id(),
          activation: Prima.Instance.new_activation()
        }

        target = %Arca.Instance.Target{
          database: Path.join(folder, "cyfr.db"),
          storage: {:local, Path.join(folder, "data")}
        }

        {:ok, opening} = Arca.Instance.start_link({instance, target})
        Process.unlink(opening)
        on_exit(fn -> if Process.alive?(opening), do: Supervisor.stop(opening) end)
        {:ok, pool} = Arca.Instance.pool(instance)
        :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :manual)
        _owner = Arca.Test.Sandbox.owner!(instance, tags)
        instance
      end)
    end

    defp read!(instance),
      do: Arca.Instance.bind(instance, fn -> Arca.Repo.query!("SELECT 1") end)
  end
end
