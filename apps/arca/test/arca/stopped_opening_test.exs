# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.StoppedOpeningTest do
  @moduledoc """
  The folder of an opening on the SQL sandbox's pool is removed whole as
  soon as the opening has stopped (`Arca.Test.StoppedOpening`), though the
  pool's connections are still opening and closing the file in it.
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

  test "a sandboxed opening's folder is removed whole straight after its stop", %{root: root} do
    for round <- 1..@rounds do
      folder = Path.join(root, Integer.to_string(round))

      instance = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      target = %Arca.Instance.Target{
        database: Path.join(folder, "cyfr.db"),
        storage: {:local, Path.join(folder, "data")}
      }

      {:ok, opening} = Arca.Instance.start_link({instance, target})
      Process.unlink(opening)

      # Stopped as soon as it has started, while its pool's connections are
      # still opening the file.
      :ok = Supervisor.stop(opening)

      assert StoppedOpening.remove_folder!(folder) == :ok
      refute File.exists?(folder)
    end
  end
end
