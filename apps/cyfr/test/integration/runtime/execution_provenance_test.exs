# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.ExecutionProvenanceTest do
  # What a row keeps of an output and where the bytes go. These tests
  # reach the record through the executor, the way production does, so a
  # hop that drops the retention class is caught here and not only in a
  # record built by hand.
  use ExUnit.Case, async: false

  alias Cyfr.Test.NestedExecution, as: Probe

  @moduletag timeout: 120_000

  setup tags do
    test_path = Path.join(System.tmp_dir!(), "provenance_#{:rand.uniform(1_000_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    Cyfr.Test.Sandbox.setup!(tags)

    ctx = Sanctum.TestContext.local(:api)
    :ok = Probe.publish_probe!(ctx)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    {:ok, ctx: ctx}
  end

  # The probe's result: the JSON text it echoes, which names a marker the
  # row's envelope must never hold.
  @marker "kept-only-in-the-store"
  @echoed Jason.encode!(%{"marker" => @marker})

  defp run(ctx, opts) do
    {:ok, result} =
      Opus.run_root(
        ctx,
        Probe.probe_ref(),
        %{"function" => "api#echo", "args" => %{"input" => @echoed}},
        opts
      )

    assert result.status == :completed
    row = Arca.Repo.get(Arca.Schemas.Execution, result.metadata.execution_id)
    {row, Jason.decode!(row.output)}
  end

  # A run a turn starts is a root of its own that names the turn.
  test "a run a turn started keeps its result under chat_step, an envelope on the row", %{
    ctx: ctx
  } do
    {row, output} =
      run(ctx, turn_id: "turn_provenance", read_threads: [], retention_class: "chat_step")

    assert row.turn_id == "turn_provenance"
    assert row.parent_execution_id == nil
    assert row.root_execution_id == row.id
    assert output["envelope"] == "v1"
    assert is_binary(output["output_hash"])
    refute row.output =~ @marker

    assert %{kind: "result", retention_class: "chat_step", attempt: attempt} =
             Arca.Repo.get_by(Arca.Schemas.ExecutionPayload, execution_id: row.id, kind: "result")

    assert attempt == row.current_attempt
  end

  test "any other execution's result is an envelope on its row and bytes in the store", %{
    ctx: ctx
  } do
    {row, output} = run(ctx, [])

    assert output["envelope"] == "v1"

    assert %{kind: "result", retention_class: "api", digest: digest} =
             Arca.Repo.get_by(Arca.Schemas.ExecutionPayload, execution_id: row.id, kind: "result")

    assert digest == output["output_hash"]

    assert {:ok, _payload, bytes} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), row.id, "result")

    assert Prima.Digest.sha256(bytes) == digest
    assert {:ok, %{output: @echoed = joined}} = Opus.get(ctx, row.id)
    assert Jason.decode!(bytes) == joined
  end
end
