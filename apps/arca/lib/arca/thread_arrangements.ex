# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ThreadArrangements do
  @moduledoc """
  A workspace thread's arrangement (`Prima.Layout.validate_thread_arrangement/1`):
  its tinctures per posture and its two views' placements, kept in the
  thread's own row (`threads.arrangement`) as one canonical JSON document
  that also holds the `revision` it was written at. It goes with the row:
  an archived thread keeps it, and a deleted one takes it along.

  `put/4` writes the arrangement whole over the revision its writer read,
  under this server's slot. A write over any other revision is `:stale`
  and leaves the stored arrangement as it stands, so of two devices that
  write from the same revision one lands and the other reads again. A
  thread never arranged reads at revision 0, placing nothing.

  Every function takes the actor first and reads or writes a workspace
  thread of the actor's athanor alone: any other id, another athanor's
  thread or a thread of another kind, is `:not_found`. Which person may
  arrange is the caller's decision; this module keeps the document.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.Thread

  @typedoc "A thread's arrangement and the revision it is at, 0 for one never written."
  @type stored :: %{arrangement: Prima.Layout.thread_arrangement(), revision: non_neg_integer()}

  @typedoc "Why a read answered no arrangement."
  @type read_refusal :: :not_found | :corrupt | :no_athanor | :database_error | :instance_closed

  @doc """
  The arrangement of the workspace thread `thread_id` in the actor's
  athanor, with its revision: revision 0 and nothing placed for a thread
  never arranged. `:corrupt` where the stored document no longer reads
  as an arrangement.
  """
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, stored()} | {:error, read_refusal()}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.ThreadArrangements.get", fn ->
      stored(athanor_id, thread_id)
    end)
  end

  def get(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc """
  Write `arrangement` as the workspace thread `thread_id`'s, over
  `revision_read`, the revision the writer read (0 for none), under this
  server's slot. Answers `{:ok, revision}`, the revision it now holds;
  `:stale` when the thread's arrangement is no longer at `revision_read`,
  writing nothing; `:not_found`, `:corrupt`, `:not_owner`, `:no_athanor`,
  `:database_error` or `:instance_closed`.
  """
  @spec put(Prima.Actor.t(), String.t(), Prima.Layout.thread_arrangement(), non_neg_integer()) ::
          {:ok, pos_integer()}
          | {:error, read_refusal() | :stale | :not_owner}
  def put(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, arrangement, revision_read)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_map(arrangement) and is_integer(revision_read) and revision_read >= 0 do
    Arca.Repo.owned(actor.instance, "Arca.ThreadArrangements.put", fn ->
      with {:ok, %{revision: ^revision_read}} <- stored(athanor_id, thread_id) do
        revision = revision_read + 1

        {1, _} =
          workspace(athanor_id, thread_id)
          |> Arca.Repo.update_all(set: [arrangement: encode(arrangement, revision)])

        {:ok, revision}
      else
        {:ok, %{revision: _newer}} -> {:error, :stale}
        {:error, _} = refused -> refused
      end
    end)
  end

  def put(%Prima.Actor{}, _thread_id, _arrangement, _revision_read), do: {:error, :no_athanor}

  # ---- internals -------------------------------------------------------------

  defp workspace(athanor_id, thread_id) do
    from(t in Thread,
      where: t.athanor_id == ^athanor_id and t.id == ^thread_id and t.kind == "workspace"
    )
  end

  defp stored(athanor_id, thread_id) do
    case from(t in workspace(athanor_id, thread_id), select: {t.arrangement})
         |> Arca.Repo.one() do
      nil -> {:error, :not_found}
      {nil} -> {:ok, %{arrangement: %{postures: %{}, browser: nil, playground: nil}, revision: 0}}
      {bytes} -> decode(bytes)
    end
  end

  defp encode(arrangement, revision) do
    {:ok, bytes} =
      arrangement
      |> Prima.Layout.thread_arrangement_to_json()
      |> Map.put("revision", revision)
      |> Prima.JCS.encode()

    bytes
  end

  defp decode(bytes) do
    with {:ok, %{"revision" => revision} = document}
         when is_integer(revision) and revision > 0 <- Prima.Json.decode(bytes),
         {:ok, arrangement} <-
           Prima.Layout.validate_thread_arrangement(Map.delete(document, "revision")) do
      {:ok, %{arrangement: arrangement, revision: revision}}
    else
      _ -> {:error, :corrupt}
    end
  end
end
