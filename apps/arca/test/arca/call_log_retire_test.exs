# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CallLogRetireTest do
  @moduledoc """
  The rebuild that follows the deletion of the calls that typed a value
  (`Arca.CallLog.retire/4`), when it runs out of time: the rows are gone,
  the record says the file was not rebuilt, the log says once what may
  remain and how to rebuild it, and no later opening tries again. The
  deletion and every other outcome, through a whole opening, are
  `Cyfr.InstancesOpeningTest`'s.
  """

  # The opening runs on the plain pool a release runs, where the suite's
  # configuration names the SQL sandbox's: alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  @moduletag :tmp_dir

  @literal "sk-typed-canary-0123456789"

  setup %{tmp_dir: dir} do
    config = Application.fetch_env!(:arca, Arca.Repo)

    Prima.Test.Env.put_app_env(
      :arca,
      Arca.Repo,
      Keyword.put(config, :pool, DBConnection.ConnectionPool)
    )

    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    target = %Arca.Instance.Target{
      database: Path.join(dir, "data/cyfr.db"),
      storage: {:local, Path.join(dir, "data")}
    }

    start_supervised!({Arca.Instance, {instance, target}})
    {:ok, instance: instance, database: target.database}
  end

  defp insert!(instance, id, tool, input) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.insert!(%Arca.Schemas.CallLog{
        id: id,
        user_id: "usr_typed",
        athanor_id: "ath_typed",
        timestamp: DateTime.utc_now(),
        tool: tool,
        action: "create",
        via: "screen",
        status: "success",
        input: input
      })
    end)
  end

  defp retire(instance, limit_ms),
    do: with_log(fn -> Arca.CallLog.retire(instance, ["connections"], ["create"], limit_ms) end)

  defp ids(instance) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.query!("SELECT id FROM call_logs ORDER BY id").rows |> List.flatten()
    end)
  end

  defp literal?(database) do
    for(beside <- ["", "-wal"], File.exists?(database <> beside), do: database <> beside)
    |> Enum.any?(&String.contains?(File.read!(&1), @literal))
  end

  test "is recorded, said once and never tried again", %{instance: instance, database: database} do
    insert!(instance, "call_typed", "connections", @literal)

    # Rows enough that writing the file anew outlasts the interrupts by far.
    for n <- 1..64,
        do: insert!(instance, "call_big_#{n}", "storage", String.duplicate("b", 1_000_000))

    assert {:ok, log} = retire(instance, 0)
    refute "call_typed" in ids(instance)
    assert Arca.ServerMetaStorage.get(instance, "call_log_typed_values") == {:ok, "not_rebuilt"}

    assert [_before, said] =
             String.split(log, "the old calls that could hold a typed key are deleted")

    assert said =~ "their bytes may remain in the database file until it is rebuilt"
    assert said =~ "is not tried again"

    # What a person runs, with the file where they find it, then the
    # server's own name for it.
    assert said =~ "stop CYFR with cyfr down, run sqlite3 data/cyfr.db VACUUM in CYFR's folder"
    assert said =~ "The server names the file " <> database
    assert literal?(database)

    # With all the time it needs, the next opening leaves the file alone.
    assert {:ok, quiet} = retire(instance, 45_000)
    refute quiet =~ "Arca.CallLog"
    assert literal?(database)
    assert length(ids(instance)) == 64
  end
end
