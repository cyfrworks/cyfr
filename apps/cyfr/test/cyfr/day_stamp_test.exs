# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.DayStampTest do
  @moduledoc """
  A date and time as a person enters it is completed with its seconds and
  an offset, read on the clock of the screen that sent it, so a program's
  form that asks for one never needs its person to know the full form.
  """

  use ExUnit.Case, async: true

  test "every spelling a person may enter becomes RFC 3339, on the screen's clock" do
    for {entered, utc, taipei} <- [
          {"2026-12-25 10:00", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00+08:00"},
          {"2026-12-25T10:00", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00+08:00"},
          {"2026-12-25T10:00:00", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00+08:00"},
          {"2026-12-25T10:00Z", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00Z"},
          {"2026-12-25T10:00:00Z", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00Z"},
          {" 2026-12-25T10:00 ", "2026-12-25T10:00:00Z", "2026-12-25T10:00:00+08:00"}
        ] do
      assert Cyfr.Day.stamp(entered, nil) == utc, entered
      assert Cyfr.Day.stamp(entered, "Asia/Taipei") == taipei, entered
      assert {:ok, _at, _offset} = DateTime.from_iso8601(Cyfr.Day.stamp(entered, "Asia/Taipei"))
    end
  end

  test "a time a clock change skips is the first after it, and words that are no time stay" do
    assert Cyfr.Day.stamp("2026-03-08T02:30", "America/New_York") == "2026-03-08T03:00:00-04:00"
    assert Cyfr.Day.stamp("tomorrow", "Asia/Taipei") == "tomorrow"
    assert Cyfr.Day.stamp("2026-12-25T10:00", "Not/AZone") == "2026-12-25T10:00:00Z"
  end
end
