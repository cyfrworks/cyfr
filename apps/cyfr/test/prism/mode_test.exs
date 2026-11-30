# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.ModeTest do
  use ExUnit.Case, async: true

  alias Prism.Mode

  test "a person lands in lite and the administrator in dev; a saved preference wins" do
    assert Mode.default(%{platform_admin: false}) == "lite"
    assert Mode.default(nil) == "lite"
    assert Mode.default(%{platform_admin: true}) == "dev"
    assert Mode.mode(nil, %{platform_admin: false}) == "lite"
    assert Mode.mode("dev", %{platform_admin: false}) == "dev"
    assert Mode.mode("garbage", %{platform_admin: true}) == "dev"
  end

  test "dev shows the developer views and lite does not" do
    refute Mode.dev?("lite")
    assert Mode.dev?("dev")
  end
end
