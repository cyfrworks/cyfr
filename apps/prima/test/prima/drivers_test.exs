# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.DriversTest do
  use ExUnit.Case, async: true

  alias Prima.Drivers

  test "each shipped driver is declared once, its row's command its own word before the program's" do
    drivers = Drivers.all()

    for member <- [:driver, :name, :title] do
      values = Enum.map(drivers, & &1[member])
      assert values != [] and values == Enum.uniq(values)
    end

    for driver <- drivers do
      assert [word, _program] = String.split(driver.command, " ")
      assert word == driver.driver
      assert driver.sign_in in [:required, :optional]
      assert Enum.all?([driver.works?, driver.packs?, driver.leaves?], &is_boolean/1)
      assert Drivers.named(word) == driver
    end

    assert Drivers.words() == Enum.map(drivers, & &1.driver)
  end

  test "a row's name is no driver's word" do
    assert Drivers.named("claude-code") == nil
    assert Drivers.named(nil) == nil
  end
end
