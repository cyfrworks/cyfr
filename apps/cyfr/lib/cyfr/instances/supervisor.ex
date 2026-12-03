# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Supervisor do
  @moduledoc """
  The owners of the open CYFRs, one an opening (`Cyfr.Instances.Owner`),
  in the infrastructure tier. An owner whose opening ended (its lease lost,
  a piece of it gone) exits, and this supervisor starts it again: a new
  opening, with a new activation and its checks run again. Its restart
  limit, the default's, is shared by every owner it restarts; an owner
  opened with `restart: :temporary` (`Cyfr.Instances.open/2`) is never
  restarted and spends none of it.
  """

  @doc false
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg) do
    %{
      id: __MODULE__,
      start: {DynamicSupervisor, :start_link, [[name: __MODULE__, strategy: :one_for_one]]},
      type: :supervisor
    }
  end
end
