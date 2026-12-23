# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.BrowserTabs do
  @moduledoc """
  What a thread keeps of its window of Aqua's browser while the window is
  gone: the addresses of its tabs, in the thread's own row
  (`threads.browser_tabs`) as one JSON document whose shape is its
  writer's (`Opus.Browser`). It goes with the row: an archived thread
  keeps it, and a deleted one takes it along.

  An address can carry a secret in its query. The two statements here are
  the only ones that carry the document, and neither is logged nor reported
  to telemetry.

  Both functions take the actor first and reach a thread of the actor's
  athanor alone; for any other id a read answers nothing kept and a write
  changes nothing.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.Thread

  # What keeps a statement's values out of the log and of telemetry.
  @unseen [log: false, telemetry_event: nil]

  @doc "What the actor's thread `thread_id` keeps, nil for nothing."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map() | nil} | {:error, :no_athanor | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.BrowserTabs.get", fn ->
      case Arca.Repo.one(from(t in own(athanor_id, thread_id), select: t.browser_tabs), @unseen) do
        nil -> {:ok, nil}
        bytes -> {:ok, Jason.decode!(bytes)}
      end
    end)
  end

  def get(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc """
  Keep `document` for the actor's thread `thread_id` in place of what it
  kept, nil for nothing, under this server's slot. A thread that is gone
  is `:ok` too: there is nothing to keep it for.
  """
  @spec put(Prima.Actor.t(), String.t(), map() | nil) ::
          :ok | {:error, :no_athanor | :not_owner | :database_error | :instance_closed}
  def put(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, document)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             (is_map(document) or is_nil(document)) do
    bytes = document && Jason.encode!(document)

    with {:ok, _written} <-
           Arca.Repo.owned(actor.instance, "Arca.BrowserTabs.put", fn ->
             own(athanor_id, thread_id)
             |> Arca.Repo.update_all([set: [browser_tabs: bytes]], @unseen)
             |> then(&{:ok, elem(&1, 0)})
           end),
         do: :ok
  end

  def put(%Prima.Actor{}, _thread_id, _document), do: {:error, :no_athanor}

  defp own(athanor_id, thread_id),
    do: from(t in Thread, where: t.athanor_id == ^athanor_id and t.id == ^thread_id)
end
