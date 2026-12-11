# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Cards do
  @moduledoc """
  A live frame a canvas sends acts from (`frame!/2`), and a person's act
  on a card stored as their post, for fixtures: a `text`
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
  A live frame credential row of the actor's person (or `user_id`'s, in
  the actor's athanor), bound to `binding`
  (`"daily"` or a workspace thread's id), as the frame a canvas sends
  acts from holds one (`Arca.Cards.send/3` reads it at the commit). Its
  `id` is the send's `:frame_credential`.
  """
  @spec frame!(Prima.Actor.t(), String.t(), String.t() | nil) :: Arca.Schemas.FrameCredential.t()
  def frame!(%Prima.Actor{} = actor, binding, user_id \\ nil) when is_binary(binding) do
    now = DateTime.utc_now()

    # On the actor's own CYFR's store.
    Arca.Instance.bind(actor.instance, fn ->
      Arca.Repo.insert!(%Arca.Schemas.FrameCredential{
        id: Prima.UUID7.generate_id("frc"),
        athanor_id: actor.athanor_id,
        user_id: user_id || actor.user_id,
        publisher: "alice",
        name: "board",
        version: "1.2.0",
        version_digest: "sha256:" <> String.duplicate("a", 64),
        frame_id: "frm_#{System.unique_integer([:positive])}",
        source_kind: "session",
        source_id: "c2Vzc2lvbg",
        state: "active",
        purpose: "live",
        thread: binding,
        deadline: DateTime.add(now, 600, :second),
        inserted_at: now,
        updated_at: now
      })
    end)
  end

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
