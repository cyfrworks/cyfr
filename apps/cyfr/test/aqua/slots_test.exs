# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.SlotsTest do
  @moduledoc """
  A turn's slot (`Aqua.Slots`): an athanor whose turns hold every slot
  holds the next turn back at once, with the sentence its person reads,
  which speaks of turns, since a turn is no execution. Turns of enough
  athanors take every slot there is.
  """

  use ExUnit.Case, async: false

  test "an athanor whose turns hold every slot refuses the next turn, saying its turns are " <>
         "at the cap" do
    ctx = %{
      Sanctum.TestContext.local()
      | athanor_id: "ath_slots_#{System.unique_integer([:positive])}"
    }

    key = {ctx.instance.id, ctx.athanor_id}

    held =
      for _ <- 1..Prima.Slots.default_key_max() do
        assert {:ok, ref} = Prima.Slots.acquire(Aqua.Slots, key, :root)
        ref
      end

    assert Aqua.Slots.take(ctx) ==
             {:error,
              "This athanor is running as many turns as it can at once — send again once one ends"}

    Enum.each(held, &Aqua.Slots.give_back/1)
  end

  test "turns of enough athanors run in every slot there is, and one more waits" do
    ctx = Sanctum.TestContext.local()
    run = System.unique_integer([:positive])

    held =
      for n <- 1..Prima.Slots.default_max() do
        athanor = "ath_slots_#{run}_#{div(n, Prima.Slots.default_key_max())}"
        assert {:ok, ref} = Aqua.Slots.take(%{ctx | athanor_id: athanor})
        ref
      end

    another = {ctx.instance.id, "ath_slots_#{run}_another"}
    assert {:error, :timeout} = Prima.Slots.acquire(Aqua.Slots, another, :root, wait_ms: 1)

    Enum.each(held, &Aqua.Slots.give_back/1)
  end
end
