# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.AuthorityPlumbingTest do
  # Verify the authority a run is dispatched with is the one its runner is
  # handed at its attach, read on the suite's wire, and that a run without
  # one fails closed at admission, with nothing attached. The runtime's own
  # refusal of a run without an authority is the runner's, in its crate's
  # tests.
  use ExUnit.Case, async: false

  alias Cyfr.Test.TwoServices
  alias Sanctum.Context

  @test_ref "r:local.authority-plumb:0.1.0"
  @call %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path = Path.join(System.tmp_dir!(), "runtime_auth_plumb_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      user_id: "auth_plumb_user_#{:rand.uniform(100_000)}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:execute]),
      origin: :programmatic
    }

    admin_ctx = Sanctum.TestContext.local()

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        admin_ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "authority-plumb",
          version: "0.1.0",
          description: "Authority plumbing sentinel reagent"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx}
  end

  # Whether any run attached while the test watched the suite's wire.
  defp attached? do
    Enum.any?(TwoServices.calls(), &match?(%{callback: :attach}, &1))
  end

  # The authority as an assignment carries it to its runner: every member
  # but the budget's cap, which a decoded copy never charges.
  defp as_assigned(authority) do
    {:ok, decoded} = Prima.Authority.from_wire(Prima.Authority.to_wire(authority))
    decoded
  end

  test "an :authority passed to a dispatched run reaches its runner as its assignment carries it",
       %{ctx: ctx} do
    authority = Prima.Authority.zero()
    execution_id = "exec_auth_plumb_#{System.unique_integer([:positive])}"

    _result =
      Opus.Dispatch.run(ctx, @test_ref, @call,
        execution_id: execution_id,
        authority: authority
      )

    assert TwoServices.entered(execution_id) == as_assigned(authority)
  end

  test "a run without an authority fails closed, executing nothing", %{ctx: ctx} do
    # Admission raises for a missing authority, and the raise closes the
    # run failed before it reaches the runtime.
    assert {:error, message} =
             Opus.Dispatch.run(ctx, @test_ref, @call)

    assert message =~ "without an authority is not a thing"
    refute attached?()
  end
end
