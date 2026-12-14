# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ApiKeyRecognitionTest do
  @moduledoc """
  Checks API-key recognition by its prefix, through `validate/3`, and
  dummy hashing for malformed keys.
  """
  # async: false — the unknown-key path checks out a sandbox connection and sets
  # shared mode (a global mutation); running concurrently with other async tests
  # would corrupt their connection ownership.
  use ExUnit.Case, async: false

  alias Sanctum.ApiKey

  test "validate/2 returns :invalid_key_format for a string without the one key prefix" do
    for key <- [
          "definitely-not-a-key",
          "",
          "cyfr_pk_abc",
          "cyfr_xx_abc",
          "cyfr_ak_" <> String.duplicate("a", 32)
        ] do
      assert ApiKey.validate(Arca.Test.SuiteBoot.instance(), key) == {:error, :invalid_key_format}
    end
  end

  test "validate/2 returns :invalid_key for a well-formed but unknown key", tags do
    Arca.Test.Sandbox.setup!(tags)

    key = "cyfr_sk_" <> String.duplicate("a", 32)
    assert ApiKey.validate(Arca.Test.SuiteBoot.instance(), key) == {:error, :invalid_key}
  end
end
