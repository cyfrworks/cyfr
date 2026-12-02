# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.InstanceParticipantTest.Holds do
  @moduledoc false
  use Prima.InstanceParticipant
end

defmodule Prima.InstanceParticipantTest.Waits do
  @moduledoc false
  use Prima.InstanceParticipant

  @impl Prima.InstanceParticipant
  def outstanding(%Prima.Instance{activation: activation}), do: [{:job, activation}]
end

defmodule Prima.InstanceParticipantTest do
  @moduledoc """
  A module that `use`s `Prima.InstanceParticipant` is one, and by default
  holds nothing of an opening: no outstanding work, nothing to quiesce,
  flush or delete, and no work due. A participant overrides what it does
  hold and keeps the other defaults.
  """
  use ExUnit.Case, async: true

  alias Prima.Instance
  alias Prima.InstanceParticipantTest.Holds
  alias Prima.InstanceParticipantTest.Waits

  defp new_instance, do: %Instance{id: Instance.new_id(), activation: Instance.new_activation()}

  defp answers(module, instance) do
    {module.outstanding(instance), module.quiesce(instance), module.flush(instance),
     module.close(instance), module.wake_at(instance)}
  end

  test "a participant by default holds nothing of the opening it is asked about" do
    behaviours =
      Holds.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    assert Prima.InstanceParticipant in behaviours

    assert answers(Holds, new_instance()) == {[], :ok, :ok, :ok, nil}
  end

  test "a participant overrides what it holds and keeps the other defaults" do
    instance = new_instance()

    assert answers(Waits, instance) == {[{:job, instance.activation}], :ok, :ok, :ok, nil}
  end
end
