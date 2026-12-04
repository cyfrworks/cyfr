# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Resolver do
  @moduledoc """
  The hosting release's resolver (`Cyfr.Instances.Resolver`): which hosted
  CYFR a route reaches, read from the index (`Enterprise.Hosting.Index`).

  Only the proxy listener reaches a hosted CYFR, by its request's host: the
  routing key the index holds for exactly one CYFR's browser address
  (`Enterprise.Hosting.Index.by_host/1`). The answer is that row's CYFR or
  a refusal, never another's. The loopback and tunnel entries reach none
  (`:unknown`): a hosted CYFR's way in is the shared ingress, its way back
  in the operator's setup link.

  A host no row holds is `:unknown`. Until the index has loaded, and for a
  row not yet recovered at this start or in `creating`, `removing` or
  `failed`, the answer is `:unavailable`. A live opening answers itself
  while its gate is open and `:closing` while it closes; a CYFR with no
  live opening is opened (`Enterprise.Hosting.Opener`), every concurrent
  request joining that one opening.

  `boot/0` opens nothing: a hosted CYFR opens on its first request, at its
  due time (`Enterprise.Hosting.Waker`) or by its start's recovery.
  `held/0` reads the index's file cold, for the machine's offline commands.
  `ready?/0` is the index's readiness (`Enterprise.Hosting.Index.ready?/0`):
  the machine serves once its index has loaded, with no CYFR open.
  """

  @behaviour Cyfr.Instances.Resolver

  alias Cyfr.Instances.{Gate, Route}
  alias Enterprise.Hosting.{Index, Layout, Opener, Row}

  @impl true
  def boot, do: []

  @impl true
  def ready?, do: Index.ready?()

  @impl true
  def acquire(%Route{entry: :proxy, host: host}) do
    if Index.ready?() do
      case Index.by_host(host) do
        {:ok, row} -> reach(row)
        :error -> {:error, :unknown}
      end
    else
      {:error, :unavailable}
    end
  end

  def acquire(%Route{}), do: {:error, :unknown}

  defp reach(%Row{id: id, state: state}) do
    cond do
      state in [:creating, :removing, :failed] -> {:error, :unavailable}
      not Index.recovered?(id) -> {:error, :unavailable}
      true -> live_or_opened(id)
    end
  end

  defp live_or_opened(id) do
    case Cyfr.Instances.fetch(id) do
      {:ok, instance} ->
        case Gate.state(instance) do
          :open -> {:ok, instance}
          :closing -> {:error, :closing}
          :closed -> Opener.open(id)
        end

      :error ->
        Opener.open(id)
    end
  end

  @doc """
  Every hosted CYFR whose file must exist, read from the index's file
  (`index.db` in the host's state) with nothing started and nothing
  written: each row's description but a `creating` row whose database
  does not exist yet and a `removing` row whose database is gone. Any
  other row whose database is missing, or whose description cannot be
  built, raises naming its id, so the offline command refuses and changes
  nothing. One whose secrets do not read, a `failed` row's among them,
  raises the sentence that names the CYFR, its secrets folder and what to
  do (`unreadable_secrets/3`): that CYFR holds the machine's backup,
  update and restore until it is mended or removed, which reads no
  secret. No index file holds no CYFR.
  """
  @impl true
  def held do
    case index_file() do
      nil ->
        []

      path ->
        case Index.rows_from_file(path) do
          {:ok, rows} ->
            Enum.flat_map(rows, &held_row/1)

          {:error, reason} ->
            raise "the hosting index cannot be read: #{Prima.LoggerContext.shape(reason)}"
        end
    end
  end

  defp index_file do
    # arca:bypass-ok=D — the index is the host's own file, outside every CYFR's.
    with root when is_binary(root) <- Cyfr.HostState.root(),
         path = Path.join(root, "index.db"),
         true <- File.regular?(path) do
      path
    else
      _none -> nil
    end
  end

  defp held_row(%Row{id: id, state: state} = row) do
    # arca:bypass-ok=B — whether a closed CYFR's file exists, before any opening.
    database? = File.exists?(Layout.places(id).database)

    cond do
      not database? and state in [:creating, :removing] ->
        []

      not database? ->
        raise "the hosted CYFR #{id} is #{state} in the index and its database is missing"

      true ->
        case Layout.description(row) do
          {:ok, description} ->
            [description]

          {:error, {field, sentence}} when field in [:keyring, :setup_token] ->
            raise unreadable_secrets(id, field, sentence)

          {:error, {field, sentence}} ->
            raise "the hosted CYFR #{id}'s description cannot be built: #{field}: #{sentence}"
        end
    end
  end

  # The refusal of a CYFR whose secrets do not read, held by `cyfr backup`,
  # `cyfr update` and `cyfr restore` alike, which show it as their own:
  # the field and the reader's sentence, which names a file and never a
  # value.
  defp unreadable_secrets(id, field, sentence) do
    "The hosted CYFR #{id}'s secrets at #{Layout.places(id).secrets} do not read " <>
      "(#{field}: #{sentence}), so this machine's CYFRs cannot be listed for a backup, " <>
      "an update or a restore; nothing was changed. Put that folder back from a backup, " <>
      "or remove the CYFR with Enterprise.Hosting.Operator.remove(\"#{id}\") while the " <>
      "stack runs, then run this again."
  end
end
