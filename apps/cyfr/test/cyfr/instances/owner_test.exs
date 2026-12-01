# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.OwnerTest do
  @moduledoc """
  An opening one of whose pieces already runs for another CYFR: the
  refusal names the piece, and the CYFR that runs it goes on.
  """
  # Opens a second CYFR beside the suite's, in the one registry: alone.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.Description

  @moduletag :tmp_dir

  test "a piece another CYFR's opening runs refuses this opening and leaves that one open",
       %{tmp_dir: dir} do
    running = Process.whereis(Arca.Instance)
    {:ok, suite} = Cyfr.Instances.fetch(Cyfr.RuntimeConfig.instance_description().id)

    other = %Description{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: nil, browser: nil}
    }

    assert {:error, {:already_running, sentence}} = Cyfr.Instances.open(other)
    assert sentence == "Arca.Instance is already running for another CYFR"
    assert Cyfr.Instances.fetch(other.id) == :error

    assert Process.alive?(running)
    assert Process.whereis(Arca.Instance) == running
    assert Cyfr.Instances.fetch(suite.id) == {:ok, suite}
  end
end
