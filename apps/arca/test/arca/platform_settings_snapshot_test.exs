# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PlatformSettingsSnapshotTest do
  @moduledoc """
  A read inside a transaction answers what its snapshot shows and caches
  nothing (`Arca.PlatformSettings.effective/1`): its snapshot can be older
  than a write the cache's count already names. A snapshot is a
  connection's own, so the case runs on connections outside the sandbox,
  each write put back as it ends, the store revision with it.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.PlatformSettings
  alias Ecto.Adapters.SQL.Sandbox

  @key "snapshot_rate"

  defp unboxed(fun), do: Sandbox.unboxed_run(Arca.Repo, fun)

  setup do
    before = PlatformSettings.installed()
    {:ok, %{revision: revision}} = unboxed(&PlatformSettings.all/0)

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(r in PlatformSettings.Row, where: r.key == ^@key))

        Arca.Repo.update_all(
          from(r in PlatformSettings.Row, where: r.key == ^PlatformSettings.revision_key()),
          set: [revision: revision]
        )
      end)

      if before,
        do: PlatformSettings.install_defaults!(before),
        else: PlatformSettings.uninstall()
    end)

    PlatformSettings.install_defaults!(%{@key => %{default: 120, stale: :serve}})
    :ok
  end

  test "a read in a transaction whose snapshot is older than a write answers the snapshot, and the next caller the write" do
    answer =
      unboxed(fn ->
        {:ok, answer} =
          Arca.Repo.read_transaction(fn ->
            # The snapshot is taken at the transaction's first read.
            _rows = Arca.Repo.all(PlatformSettings.Row)

            written =
              Task.async(fn ->
                unboxed(fn ->
                  {:ok, %{revision: revision}} = PlatformSettings.all()
                  PlatformSettings.put(@key, 77, revision, "administrator")
                end)
              end)

            assert {:ok, _revision} = Task.await(written)
            PlatformSettings.effective(@key)
          end)

        answer
      end)

    assert answer == {:ok, 120}
    assert unboxed(fn -> PlatformSettings.effective(@key) end) == {:ok, 77}
  end
end
