# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Brain.Cleanup do
  @moduledoc """
  The `brain_cleanup` consumer of `brain_forget` records
  (`Prima.OutboxRecord.brain_forget/1`): the removal of a program's
  native session from its row's kept folder, owed by every transaction
  that cleared or deleted a thread's `brain_session` a program may have
  held (`Arca.ThreadStorage`).

  It works an athanor's pending records under its job claim
  (`Arca.JobClaims`, kind `brain_cleanup`, keyed by the athanor id), so of
  the drains that hear of the same work exactly one does it. It drains
  when it is told the athanor owes removals (`wake/1`, after a forgetting
  transaction commits), at each opening, and on a tick, which is how a record
  owed while the box was away is tried again once it answers, each drain
  under a ticket of the CYFR's opening (`drain/3`). Each record
  is sent to the holder's cleanup path (`Opus.Brain.forget/1`), which
  reads it again from the store and asks the row's driver to forget that
  one session; the receipt (`Arca.ConsumerReceipts`) is written after the
  answer, under the claim and the opening's slot:

    * `applied` — the driver answered `forgot`: the program's own
      documented removal of the session was asked and confirmed, or the
      program says the session is absent. It speaks for what that removal
      takes and no more.
    * `refused` — the driver said the removal is over without that, and why
      (`Opus.Brain.Wire.refusals/0`): the program, at the version installed,
      documents none; its own passed over the session; or it may have been
      done and was not confirmed. Which it was is logged with the driver's
      words, and it is not asked again: the driver looked, and would find
      the same. The person is told that the program may keep a copy as they
      delete the thread (`Arca.ThreadStorage.deletion/2`), until its folder
      is emptied, which settles it (`gone/3`).
    * `superseded` — the thread holds that session again under a later
      generation, a successor's, which is never removed; or the row is
      gone, and the removal passes to the retirement of the row's whole
      home: the receipt says the reconciler owns it now
      (`Opus.Programs.home/3` on the row's deletion, and the sweep of kept
      homes no row keeps, `Opus.ToolServers.Reconciler.sweep_homes/0`,
      for a deletion whose word was lost), not that the bytes are gone.
      A removal of the person's disk writes it too, for the records owed
      when it was asked, with no driver asked (`gone/2`).

  Anything else leaves the record owed, tried again at the next drain:
  the driver's `refused` (a folder it could not inspect, or the session
  running there), a box that is away or does not answer, an open the box
  refused because the session it would attach to is being closed, one the
  backends service refused because the process that ran the session had
  not gone within its bound, a lost answer, a
  row disabled, a row whose command names no driver (one that still runs
  the bare harness, which nothing answers the wire in, so nothing is
  opened until the row names a driver again), and a holder running under
  the thread's key that is a successor's or runs on another row, until it
  ends. A lost answer may be of a removal that was done; it is asked again
  because every driver finds the session by its exact id before it removes
  anything, so a second try takes nothing else, and one that finds none says
  `forgot`. It never removes a session the record does not
  name, and no folder is ever reset here; a whole-home reset stays the
  person's own operation. A record left owed costs each tick of its
  athanor the outbox's reads, the claim taken, renewed and given up, and
  the record's own reads (the record, its row; the thread too once the
  row names a driver), and nothing of the box's.

  `:brain_cleanup_enabled` false leaves it unstarted: under the test
  sandbox a drain on a tick would work another test's records on the
  connection that test lent, so the suite turns it off and the tests that
  need a consumer call `drain/2`.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  alias Arca.{ConsumerReceipts, JobClaims}

  @consumer "brain_cleanup"
  @kind "brain_forget"
  # A claim outlives one record's removal, a driver's open and answer
  # included, and is renewed after each.
  @lease_ms 180_000
  @tick_ms 30_000

  @doc "The consumer's name, as its receipts and its claim name it."
  @spec consumer() :: String.t()
  def consumer, do: @consumer

  @doc false
  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :brain_cleanup_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @doc """
  `instance`'s athanor owes removals: drain it now. Nothing when the
  consumer does not run.
  """
  @spec wake(Prima.Instance.t(), String.t()) :: :ok
  def wake(%Prima.Instance{} = instance, athanor_id) when is_binary(athanor_id) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:wake, instance, athanor_id})
    end
  end

  @impl true
  def init(opts) do
    # Each opening drains as the first one does: this process lives across
    # them, one for the BEAM, and hears every CYFR's opening on the host's
    # topic.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    send(self(), :drain_all)
    {:ok, %{tick_ms: Keyword.get(opts, :tick_ms, @tick_ms)}}
  end

  # A wake of an opening that has since ended drains nothing: its drain
  # claims under the opening that acts for that CYFR now, or under none.
  @impl true
  def handle_cast({:wake, instance, athanor_id}, state) do
    _ = drain(instance, athanor_id)
    {:noreply, state}
  end

  @impl true
  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance}, state) do
    _ = drain_all(instance)
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(:drain_all, state) do
    Enum.each(Cyfr.Instances.open_instances(), &drain_all/1)
    Process.send_after(self(), :drain_all, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @doc """
  Drain every athanor of `instance` that owes a removal, under one ticket
  of its opening (`drain/3`). A closing or ended opening drains nothing,
  and the answer is empty. Never raises.
  """
  @spec drain_all(Prima.Instance.t()) :: %{String.t() => term()}
  def drain_all(%Prima.Instance{} = instance) do
    case Cyfr.Instances.Gate.held(instance, fn -> each_athanor(instance) end) do
      {:ok, drained} -> drained
      {:error, _refused} -> %{}
    end
  catch
    # A tick has no caller to answer to: a read that raises must not take
    # the consumer down, since one restarted ticks again at once.
    kind, reason ->
      Logger.warning(
        "[Brain.Cleanup] pending records not read: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      %{}
  end

  defp each_athanor(instance) do
    case Arca.Outbox.pending_athanors(instance, @consumer, @kind) do
      {:ok, athanors} ->
        Map.new(athanors, &{&1, claimed(instance, &1, [])})

      {:error, reason} ->
        Logger.warning("[Brain.Cleanup] pending records not read: #{inspect(reason)}")
        %{}
    end
  end

  @doc """
  Work `instance`'s `athanor_id`'s pending records under the consumer's claim on it,
  oldest first. Answers how many records it did each thing for, by the
  outcome it receipted (`applied`, `superseded`), or why a program may keep
  its copy (`refused`'s), and how many it left
  `owed`; a record another writer receipted first keeps that receipt,
  and is counted as what the drain did; `:busy` when another holder has the claim;
  `{:stopped, reason}` when the claim or the slot was lost, after the
  outcomes before it. The claim is given up when the drain ends. Never
  raises.

  A drain is work of `instance`'s opening that no request carries, so it
  holds a ticket of the opening's gate (`Cyfr.Instances.Gate`) from before
  it reads anything to its end, and a close counts it. A closing opening
  refuses it `{:error, :closing}`, and one that has ended
  `{:error, :not_owner}`: it reads, claims, opens and writes nothing.

  `opts`: `:owner`, the claim's owner, by default the activation that
  acts for `instance` (`Arca.ControlPlane.owner/1`), read at each drain;
  with no opening acting the drain claims nothing and answers
  `{:error, :not_owner}`.
  """
  @spec drain(Prima.Instance.t(), String.t(), keyword()) ::
          {:ok, %{String.t() => non_neg_integer()}}
          | :busy
          | {:stopped, term()}
          | {:error, term()}
  def drain(%Prima.Instance{} = instance, athanor_id, opts \\ [])
      when is_binary(athanor_id) and athanor_id != "" do
    case Cyfr.Instances.Gate.held(instance, fn -> claimed(instance, athanor_id, opts) end) do
      {:ok, drained} -> drained
      {:error, :closing} = closing -> closing
      {:error, :closed} -> {:error, :not_owner}
    end
  end

  defp claimed(instance, athanor_id, opts) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    with {:ok, [_ | _]} <- Arca.Outbox.pending(actor, @consumer, @kind),
         {:ok, owner} <- owner(instance, opts),
         {:ok, claim} <- JobClaims.claim(instance, @consumer, athanor_id, owner, @lease_ms) do
      under_claim(actor, claim)
    else
      {:ok, []} -> {:ok, %{}}
      {:busy, _claim} -> :busy
      {:error, _} = refused -> refused
    end
  catch
    kind, reason ->
      Logger.warning(
        "[Brain.Cleanup] the removals of #{athanor_id} were not drained: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      {:error, :crashed}
  end

  # The claim's owner: a test's own, or the open activation.
  defp owner(instance, opts) do
    with :error <- Keyword.fetch(opts, :owner),
         :none <- Arca.ControlPlane.owner(instance),
         do: {:error, :not_owner}
  end

  # The newest claim is given up at the end, whatever the drain did.
  defp under_claim(actor, claim) do
    {answer, last} =
      try do
        worked(actor, claim)
      catch
        kind, reason ->
          _ = JobClaims.release(actor.instance, claim)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    _ = JobClaims.release(actor.instance, last)
    answer
  end

  defp worked(actor, claim) do
    case Arca.Outbox.pending(actor, @consumer, @kind) do
      {:ok, records} ->
        Enum.reduce_while(records, {{:ok, %{}}, claim}, fn record, {{:ok, counts}, claim} ->
          case work(actor, record, claim) do
            {:ok, outcome} ->
              counts = Map.update(counts, outcome, 1, &(&1 + 1))

              case JobClaims.renew(actor.instance, claim, @lease_ms) do
                {:ok, renewed} -> {:cont, {{:ok, counts}, renewed}}
                lost -> {:halt, {{:stopped, lost}, claim}}
              end

            {:stop, reason} ->
              {:halt, {{:stopped, reason}, claim}}
          end
        end)

      {:error, _} = refused ->
        {refused, claim}
    end
  end

  @doc """
  The records of `instance`'s `athanor_id` for the program rows `row_ids`
  whose removal is not known to be done, owed or ended unconfirmed, each by
  its source (`Prima.OutboxRecord.source/1`): the transcript cleanups a
  removal of the disk they lie on, or an emptying of their folder, takes
  with it (`gone/3`), fixed when that is asked, so a record owed since is
  never among them.
  """
  @spec owed(Prima.Instance.t(), String.t(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def owed(%Prima.Instance{} = instance, athanor_id, row_ids)
      when is_binary(athanor_id) and is_list(row_ids) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    with {:ok, records} <- Arca.Outbox.unsettled(actor, @consumer, @kind) do
      {:ok,
       for(
         %Prima.OutboxRecord{snapshot: %{"row_id" => row_id}} = record <- records,
         row_id in row_ids,
         do: Prima.OutboxRecord.source(record)
       )}
    end
  end

  @doc """
  Receipt the records `sources` names (`owed/3`) `superseded`, asking no
  driver: the removal of the disk their transcripts lay on, or the emptying
  of their folder, took them (`Opus.Programs.remove_disk/2`, `home/4`), and a
  driver opened for one after a removal would
  open its program on whatever disk the person has next. Written by the
  removal under no claim (`Arca.ConsumerReceipts.supersede/3`), so it
  waits on no drain, and leaves none of them to pay: `Opus.Brain.forget/1`
  reads each record again before it opens a driver, and only a drain that
  read one before the receipt landed still pays that one. A record
  receipted `applied` stays as it is, and doing it twice changes nothing the
  second time.
  """
  @spec gone(Prima.Instance.t(), String.t(), [map()]) :: :ok | {:error, term()}
  def gone(%Prima.Instance{}, _athanor_id, []), do: :ok

  def gone(%Prima.Instance{} = instance, athanor_id, sources)
      when is_binary(athanor_id) and is_list(sources),
      do:
        Arca.ConsumerReceipts.supersede(
          Prima.Actor.in_athanor(instance, athanor_id),
          @consumer,
          sources
        )

  # `{:ok, outcome}`: the outcome the drain receipted the record with, or
  # `"owed"` for a record left for the next drain; a record another writer
  # receipted first keeps that receipt, and this answers what the drain
  # did. `{:stop, reason}` when the receipt could not be written under the
  # claim and the slot.
  defp work(actor, record, claim) do
    case Opus.Brain.forget(actor.instance, record) do
      :forgot -> receipted(actor, record, claim, "applied")
      {:left, why, reason} -> left(actor, record, claim, why, reason)
      {:error, :successor} -> receipted(actor, record, claim, "superseded")
      # The row's home goes whole, and its retirement is the reconciler's,
      # found again by its sweep when the deletion's word was lost: this
      # receipt hands the removal on, it does not prove the bytes gone.
      {:error, :row_gone} -> receipted(actor, record, claim, "superseded")
      {:error, _not_now} -> {:ok, "owed"}
    end
  end

  # The program keeps its copy, or may: said where an operator reads it, and
  # over.
  defp left(actor, record, claim, why, reason) do
    Logger.warning(
      "[Brain.Cleanup] a session of program row #{record.snapshot["row_id"]} in " <>
        "#{actor.athanor_id} was not removed (#{why}): #{reason}"
    )

    with {:ok, "refused"} <- receipted(actor, record, claim, "refused"), do: {:ok, why}
  end

  defp receipted(actor, record, claim, outcome) do
    receipt =
      record
      |> Prima.OutboxRecord.source()
      |> Map.merge(%{consumer: @consumer, outcome: outcome})

    with {:ok, slot} <- Arca.ControlPlane.member_slot(actor.instance),
         :ok <- ConsumerReceipts.record(actor, claim, slot, receipt) do
      {:ok, outcome}
    else
      {:error, :receipted} -> {:ok, outcome}
      lost when lost in [:taken, :lapsed] -> {:stop, lost}
      {:error, reason} -> {:stop, reason}
    end
  end
end
