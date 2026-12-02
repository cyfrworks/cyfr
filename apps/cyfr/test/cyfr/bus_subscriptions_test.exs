# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BusSubscriptionsTest do
  @moduledoc """
  A process is subscribed to a global topic once, however often it asks
  (`Cyfr.Bus.subscribe_global/2`, `subscribe_standing/1`): a consumer that
  subscribes for each open CYFR, and again for an opening it sees twice,
  is delivered each message once. One unsubscribe ends it. Read as the
  entries PubSub keeps for the calling process, which is what it delivers
  by: no message is published, so no other test's subscriber is reached.
  """

  use ExUnit.Case, async: true

  alias Cyfr.Bus

  @standing [Bus.sessions(), Bus.caller_invalidated_global(), Bus.athanor_archived_global()]

  defp instance,
    do: %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}

  defp entries(topic), do: length(Registry.values(Cyfr.PubSub, topic, self()))

  test "a global topic asked for again, and for another CYFR, is one subscription, and one unsubscribe ends it" do
    topic = Bus.caller_invalidated_global()
    a = instance()

    :ok = Bus.subscribe_global(a, topic)
    :ok = Bus.subscribe_global(a, topic)
    :ok = Bus.subscribe_global(instance(), topic)
    assert entries(topic) == 1

    :ok = Bus.unsubscribe_global(a, topic)
    assert entries(topic) == 0

    :ok = Bus.subscribe_global(a, topic)
    assert entries(topic) == 1
  end

  test "the standing topics asked for twice are each one subscription" do
    a = instance()

    :ok = Bus.subscribe_standing(a)
    :ok = Bus.subscribe_standing(a)
    assert Enum.map(@standing, &entries/1) == [1, 1, 1]

    :ok = Bus.unsubscribe_standing(a)
    assert Enum.map(@standing, &entries/1) == [0, 0, 0]
  end
end
