# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AquaPage do
  @moduledoc """
  What the tests of Aqua's pages share: the Aqua page, the page of what
  Aqua may use, and the canvas settings on Preferences.
  """

  @doc """
  A store of the test's own for the rest of the test, put back and
  removed as it ends. Call it from `setup`.
  """
  @spec tree!() :: :ok
  def tree! do
    test_path = Path.join(System.tmp_dir!(), "aqua_live_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    ExUnit.Callbacks.on_exit(fn ->
      # A turn the test left finishing may still write under the path; the
      # runners are stopped after this callback, so the removal tolerates it.
      File.rm_rf(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    :ok
  end
end
