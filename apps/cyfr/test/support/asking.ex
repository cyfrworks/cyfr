# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Cyfr.Test.Asking do
  @moduledoc """
  The soul's turn a crew request's row names as asking it (`from_turn`),
  as `Aqua.Crew.ask/2` writes one: a delivery reads its reach from that
  turn (`Aqua.Tape.reach/2`), and a request naming none is refused. Made
  in `thread_id` for the context's person, asked beside `room` (nil for no
  chat), and ended at once, so no runner takes it up.
  """

  @spec turn!(Sanctum.Context.t(), map() | nil) :: String.t()
  def turn!(ctx, room \\ nil) do
    {:ok, %{id: thread_id}} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    options = if room, do: %{"agent" => "aqua", "room" => room}, else: %{"agent" => "aqua"}
    ctx = %{ctx | origin: ctx.origin || :interactive}

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread_id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "ask the crew"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          origin: ctx.origin,
          options: options
        }
      })

    {:ok, _} = Aqua.Tape.finish(ctx, turn, "cancelled", %{error: "asked"})
    turn.id
  end
end
