# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Authority.ZeroAuthorityTest do
  use ExUnit.Case, async: true

  alias Prima.Authority

  # A zero authority's invoke budget admits one call at a time, per zero/0 call.

  test "zero budget admits exactly one call" do
    zero = Authority.zero()

    assert Sanctum.TestContext.invoke_budget(zero) == %{in_flight: 0, cap: 1}

    assert Sanctum.Authority.guarded_acquire_invoke(Arca.Test.SuiteBoot.instance(), zero, "chg_1") ==
             :ok

    assert Sanctum.Authority.guarded_acquire_invoke(Arca.Test.SuiteBoot.instance(), zero, "chg_2") ==
             {:error, :invoke_budget_exhausted}

    assert Sanctum.Authority.release_invoke(
             Arca.Test.SuiteBoot.instance(),
             zero.budget.id,
             "chg_1"
           ) == :ok

    assert Sanctum.Authority.guarded_acquire_invoke(Arca.Test.SuiteBoot.instance(), zero, "chg_2") ==
             :ok
  end

  test "every zero/0 call is an independent budget" do
    a = Authority.zero()
    b = Authority.zero()

    assert Sanctum.Authority.guarded_acquire_invoke(Arca.Test.SuiteBoot.instance(), a, "chg_1") ==
             :ok

    assert Sanctum.Authority.guarded_acquire_invoke(Arca.Test.SuiteBoot.instance(), b, "chg_1") ==
             :ok
  end
end
