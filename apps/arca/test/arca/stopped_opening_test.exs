# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.StoppedOpeningTest do
  @moduledoc """
  The folder of an opening on the SQL sandbox's pool is removed as soon as
  the opening has stopped (`Arca.Test.StoppedOpening`), though the pool's
  connections are still opening and closing the file in it: the removal is
  not refused.
  """
  # The openings register in the BEAM's registry: one case at a time.
  use ExUnit.Case, async: false

  alias Arca.Test.StoppedOpening

  # A removal at once is refused in some rounds, not each: enough of them
  # that one is.
  @rounds 10

  setup do
    root = Path.join(System.tmp_dir!(), "stopped-opening-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  test "a sandboxed opening's folder is removed straight after its stop", %{root: root} do
    for round <- 1..@rounds do
      folder = Path.join(root, Integer.to_string(round))

      # Two openings in the folder, the second started while the first's
      # pool is still connecting, and stopped in reverse, as a test's own
      # supervisor stops them.
      openings = Enum.map(~w(a b), &open!(folder, &1))
      Enum.each(Enum.reverse(openings), &(:ok = Supervisor.stop(&1)))

      assert StoppedOpening.remove_folder!(folder) == :ok
    end
  end

  defp open!(folder, name) do
    instance = %Prima.Instance{
      id: Prima.Instance.new_id(),
      activation: Prima.Instance.new_activation()
    }

    target = %Arca.Instance.Target{
      database: Path.join([folder, name, "cyfr.db"]),
      storage: {:local, Path.join([folder, name, "data"])}
    }

    {:ok, opening} = Arca.Instance.start_link({instance, target})
    Process.unlink(opening)
    on_exit(fn -> if Process.alive?(opening), do: Supervisor.stop(opening) end)
    opening
  end
end
