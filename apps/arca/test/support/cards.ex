# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Cards do
  @moduledoc """
  A person's act on a card stored as their post, for fixtures: a `text`
  row of the person's that names the card with its next revision, the
  act as the store judged it in `payload["card"]` and the card as it was
  read before the act in `payload["card_as_read"]`, with the card and
  the thread's state settled in the same transaction. A thread may hold
  such rows, and every reader of a thread's rows reads them; no writer of
  the product makes one.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.Message

  @doc """
  Writes the person's act `act` on the card `card_id` in `thread`, its
  line `content`, the card as read `as_read` (`"key"` and `"title"`).
  `act` is the act as stored: `act`, and an answer's `question`,
  `picked`, `labels` and `words`, or a change's `set`.
  """
  @spec person_act!(Prima.Actor.t(), map(), String.t(), map(), map(), String.t()) ::
          Message.t()
  def person_act!(%Prima.Actor{} = actor, thread, card_id, act, as_read, content) do
    {:ok, row} =
      Arca.Repo.locking_transaction(fn ->
        [locked] = Arca.ThreadStorage.lock_threads!(actor, [thread.id])

        revision =
          from(m in Message,
            where: m.athanor_id == ^actor.athanor_id,
            where: m.id == ^card_id or m.card_id == ^card_id,
            select: max(m.card_rev)
          )
          |> Arca.Repo.one()

        row =
          Arca.ThreadStorage.insert_message!(
            actor,
            locked,
            %{
              kind: "text",
              author: actor.user_id,
              sent_by: "person",
              content: content,
              card_id: card_id,
              client_id: "act-#{System.unique_integer([:positive])}",
              payload: %{"card" => act, "card_as_read" => as_read}
            },
            revision + 1
          )

        deep = if act["act"] == "dismiss", do: [card_id], else: []
        _settled = Arca.Cards.settle!(actor, [card_id], deep)
        :ok = Arca.TurnStorage.settle_state!(actor, thread.id)
        row
      end)

    row
  end
end
