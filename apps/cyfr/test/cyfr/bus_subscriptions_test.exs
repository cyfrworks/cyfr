# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BusSubscriptionsTest do
  @moduledoc """
  A process is subscribed to a CYFR's global topic once, however often it
  asks (`Cyfr.Bus.subscribe_global/2`, `subscribe_standing/1`): a
  consumer that sees an opening twice is delivered each message once.
  Each CYFR's topic is its own, so one CYFR's unsubscribe leaves
  another's. Read as the
  entries PubSub keeps for the calling process, which is what it delivers
  by: no message is published, so no other test's subscriber is reached.
  """

  use ExUnit.Case, async: true

  alias Cyfr.Bus

  defp instance,
    do: %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}

  # The calling process's subscriptions, one entry per topic it holds.
  defp entries, do: length(Registry.keys(Cyfr.PubSub, self()))

  test "a global topic asked for again is one subscription, another CYFR's is its own, and " <>
         "one CYFR's unsubscribe leaves the other's" do
    topic = Bus.caller_invalidated_global()
    a = instance()
    b = instance()

    :ok = Bus.subscribe_global(a, topic)
    :ok = Bus.subscribe_global(a, topic)
    assert entries() == 1

    :ok = Bus.subscribe_global(b, topic)
    assert entries() == 2

    :ok = Bus.unsubscribe_global(b, topic)
    assert entries() == 1

    :ok = Bus.unsubscribe_global(a, topic)
    assert entries() == 0
  end

  test "the standing topics asked for twice are each one subscription" do
    a = instance()

    :ok = Bus.subscribe_standing(a)
    :ok = Bus.subscribe_standing(a)
    assert entries() == 3

    :ok = Bus.unsubscribe_standing(a)
    assert entries() == 0
  end
end
