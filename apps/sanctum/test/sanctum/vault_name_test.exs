# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.VaultNameTest do
  @moduledoc """
  The vault's name rule, which a run's `connection` is held to before it
  names one of the person's entries: non-empty text a confirmation's
  preview can hold.
  """
  use ExUnit.Case, async: true

  test "a name is non-empty text of at most the preview's length" do
    assert Sanctum.Vault.valid_name?("Work")
    assert Sanctum.Vault.valid_name?("OpenAI key (team)")

    longest = String.duplicate("a", Prima.Confirmation.Preview.max_text())
    assert Sanctum.Vault.valid_name?(longest)
    refute Sanctum.Vault.valid_name?(longest <> "a")

    for name <- ["", nil, 42, "line\nbreak", <<0xFF>>] do
      refute Sanctum.Vault.valid_name?(name), inspect(name)
    end
  end
end
