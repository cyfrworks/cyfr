# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ReagentSizeTest do
  @moduledoc """
  The largest reagent registration admits is one its runner can fetch.
  A reagent padded to `Prima.HostAPI.max_artifact_bytes/0` registers, and
  its run fetches its bytes from CYFR across the suite's wire, as one
  `fetch_artifact` answer, and completes; padded one byte more, it is
  refused at registration with its size and the largest size that runs.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.TwoServices
  alias Prima.Test.PaddedComponent

  @moduletag timeout: 120_000

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path =
      Path.join(System.tmp_dir!(), "reagent_size_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    Cyfr.Test.Sandbox.stop_work_on_exit()
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  defp publish(ctx, wasm, name) do
    Compendium.Registry.publish_bytes(ctx, wasm, %{name: name, version: "0.1.0"},
      unit_files: Cyfr.Test.Guests.unit_files(:reagent)
    )
  end

  test "the largest reagent registration admits is fetched and runs", %{ctx: ctx} do
    max = Prima.HostAPI.max_artifact_bytes()
    wasm = PaddedComponent.pad(Cyfr.Test.Guests.wasm(:reagent), max)

    assert {:ok, _entry} = publish(ctx, wasm, "largest-fetched")
    execution_id = Prima.UUID7.execution_id()

    assert {:ok, %{status: :completed, output: %{"ran" => true}}} =
             Opus.Dispatch.run(
               ctx,
               "r:local.largest-fetched:0.1.0",
               %{"function" => "api#run", "args" => %{}},
               execution_id: execution_id,
               authority: Prima.Authority.zero()
             )

    assert [_fetched] = TwoServices.calls(:fetch_artifact, execution_id)
  end

  test "a reagent one byte larger is refused at registration, with both sizes", %{ctx: ctx} do
    max = Prima.HostAPI.max_artifact_bytes()
    wasm = PaddedComponent.pad(Cyfr.Test.Guests.wasm(:reagent), max + 1)

    assert {:error, reason} = publish(ctx, wasm, "one-byte-over")

    assert Sanctum.Refusals.render(reason) ==
             "The reagent is #{max + 1} bytes, and a reagent runs only up to #{max} " <>
               "bytes; make it smaller to register it."

    assert {:error, :not_found} = Compendium.Registry.get(ctx, "one-byte-over", "0.1.0", nil, "r")
  end
end
