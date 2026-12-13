# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.CardsTwoCyfrsTest do
  @moduledoc """
  The stream `cards.changes` with a second CYFR open in the same BEAM. B
  is seeded with A's local ids (`Cyfr.Test.Instances`), and the case makes
  a workspace thread under one id in both files, so a card of A's that B's
  frame is handed or hears has crossed a CYFR, not an id.
  """

  use ExUnit.Case, async: false

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Bus
  alias Cyfr.Providers.Cards, as: Provider
  alias Cyfr.Test.Instances
  alias Sanctum.Context

  # The athanor the suite's seed writes into every CYFR's file.
  @athanor "ath_test"
  @thread "thread_cards_two_cyfrs"

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    :ok
  end

  test "a frame of one CYFR is handed nothing of a thread of another's that has the same id" do
    a = person!(Instances.a())
    b = person!(Instances.b())
    for ctx <- [a, b], do: workspace!(Context.actor(ctx))

    actor_b = Context.actor(b)
    :ok = Bus.subscribe(actor_b, Bus.cards(actor_b, @thread))

    actor_a = Context.actor(a)
    turn = turn!(actor_a)

    {:ok, [%{id: card}]} =
      Arca.Cards.put(actor_a, turn.id, %{fence: turn.fence, cards: [%{"title" => "A's alone"}]})

    {:ok, a_items} = Provider.picture(a, @thread)
    {:ok, b_items} = Provider.picture(b, @thread)

    assert card in Enum.map(a_items, & &1.id)
    refute card in Enum.map(b_items, & &1.id)
    refute_received %Bus.Cards{}
  end

  # The seeded athanor's person, minted in `instance`'s file, as a session
  # carries them there.
  defp person!(instance) do
    now = DateTime.utc_now()

    {:ok, _person} =
      Arca.Instance.bind(instance, fn ->
        Arca.Test.People.mint(Prima.Actor.system(instance), %{
          id: Arca.Test.Actor.owner_id(),
          prefs: "{}",
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        })
      end)

    Context.build(
      instance: instance,
      user_id: Arca.Test.Actor.owner_id(),
      provider: "passkey",
      athanor_id: @athanor,
      permissions: [:*],
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # The workspace thread under the one id A's and B's share.
  defp workspace!(actor) do
    {:ok, daily} = Threads.daily(actor, Date.utc_today())

    {:ok, _} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: @thread,
        title: "Two CYFRs",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          sent_by: "person",
          content: "Two CYFRs",
          payload: %{"ask" => "Two CYFRs"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Two CYFRs", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    :ok
  end

  defp turn!(actor) do
    [opening] = Threads.messages(actor, @thread)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, @thread, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end
end
