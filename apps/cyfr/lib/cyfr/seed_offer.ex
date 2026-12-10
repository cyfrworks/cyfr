# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.SeedOffer do
  @moduledoc """
  The seed offer: a new release may ship new seed media (bundle
  versions, a new Aqua template), and the athanors that already exist are
  offered it — additively, never over anything they own
  (`Compendium.sync_seeds/1`) — at boot and at each CYFR's opening. Each
  CYFR open as the offer starts (`Cyfr.Instances.open_instances/0`) is
  offered it in turn, each under its own claim; the boot's offer follows
  the openings too (`follow: true`): it hears each one published
  (`Cyfr.Bus.InstanceEvent` `:opened` on `Cyfr.Bus.instances/0`) and
  offers that CYFR in its turn, so a CYFR first opened long after boot is
  offered the media as one open at boot is.

  Optional work, and never a gate. It starts after the boot's gate
  (`Cyfr.Application`), last in the infra tier and before the web tier that
  holds the endpoint, and its start returns at once: the offer runs after `init/1`, so the infra tier
  finishes and the endpoint starts without waiting for it. A person who
  signs in while it runs finds the athanor claim the sync holds, and their
  fill is skipped rather than waited for; the next sign-in or the next
  boot tries again. Nothing that goes wrong here stops the boot, and the
  server is temporary, so a failed offer restarts nothing.

  Each offer is its CYFR's: it runs under that CYFR's `seed_release`
  claim (`Arca.JobClaims`, key `"instance"`), taken for the activation
  that acts (`Arca.ControlPlane.owner/1`, read as that offer starts), and
  an offer that finds another live owner holding it does not wait. It
  acts for that activation alone: once it no longer acts
  (`Arca.ControlPlane.owner?/2`),
  the next renewal stops the task as a lost renewal does and leaves the
  ended opening's claim to its lease.

  Each offer holds a ticket of its CYFR's opening
  (`Cyfr.Instances.Gate.admit/1`) from before its claim is taken until the
  claim is given back, so a close of that CYFR waits for it, or refuses
  it: an offer refused its ticket, while the CYFR closes or once it has,
  is skipped, and the CYFR's next opening offers it again.

  The work runs in a task linked to this server, which renews the claim
  at a third of its lease while the task runs and carries the fence each
  renewal answers. The claim is given back only once the task is dead,
  whichever way the offer ends: the work done or raised, the task killed,
  a renewal lost (the task is stopped first) or this server shut down
  (`terminate/2` stops the task first). A server killed outright takes
  the task with it through the link, and the claim is left to its lease.

  An offer that follows the openings never stops by itself: once its
  last CYFR's offer ends it waits for the next opening. One that does not
  stops once the last CYFR's offer ends, with that offer's
  `{:shutdown, outcome}`: `:ok`, `:skipped` when a
  live peer holds the claim, or `{:error, reason}` — `:closing` or
  `:closed` when its gate refused the ticket, `:not_owner` when no
  opening acts, `:database_error` when the claim could not be read, `:exception` when the work raised,
  `:died` when its task died without answering, `:claim_lost` when a
  renewal did not land. An offer that ran ends in
  `[:cyfr, :seed_offer, :completed]`, and one that took the claim or tried
  to and did not finish in `[:cyfr, :seed_offer, :aborted]` with its
  `reason` (`:shutdown` for a stop from the supervisor). A peer's offer
  emits neither.
  """

  # The stop bound: a stop from the supervisor kills the task outright
  # (`stop_task/1`) and gives the claim back in one write, well inside it.
  use GenServer, restart: :temporary, shutdown: 5_000
  use Prima.InstanceParticipant

  require Logger

  alias Arca.JobClaims
  alias Cyfr.Instances.Gate

  @lease_ms :timer.minutes(5)

  @type outcome ::
          :ok
          | :skipped
          | {:error,
             :closing
             | :closed
             | :not_owner
             | :database_error
             | :exception
             | :died
             | :claim_lost}

  @doc """
  Start the offer; it runs once `start_link/1` has returned.

  `opts`: `:instances` (the CYFRs offered, in turn: those open as it
  starts by default), `:follow` (true to offer each CYFR whose opening is
  published after it starts as well, and never stop by itself; false by
  default), `:key` (`"instance"` by default), `:owner` (the
  claim's owner, the acting activation by default), `:lease_ms`, and
  `:sync`, the work itself, given the instance it offers to, which the
  composition root names (`Cyfr.Application.sync_seeds/1`, the
  Compendium's and Aqua's): the host names no domain.
  """
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    # The claim is released only once the task is dead, and the task is
    # linked: trapping exits keeps a task's death a message here, and makes
    # a stop from the supervisor run `terminate/2`, which stops it.
    Process.flag(:trap_exit, true)
    follow = Keyword.get(opts, :follow, false)

    # Subscribed before the open CYFRs are read, so an opening published
    # in between is heard; one heard twice is offered once.
    if follow, do: :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    [instance | pending] =
      case Keyword.get_lazy(opts, :instances, &Cyfr.Instances.open_instances/0) do
        [] -> [nil]
        instances -> instances
      end

    state = %{
      follow: follow,
      # The CYFR offered now, and those offered after it.
      instance: instance,
      pending: pending,
      key: Keyword.get(opts, :key, JobClaims.instance_key()),
      owner: Keyword.get(opts, :owner),
      # The opening the offer acts for, read as it starts.
      activation: nil,
      lease_ms: Keyword.get(opts, :lease_ms, @lease_ms),
      sync: Keyword.fetch!(opts, :sync),
      # The offer's ticket of its CYFR's opening, held while it runs.
      ticket: nil,
      claim: nil,
      task: nil,
      timer: nil,
      answer: nil,
      began: nil
    }

    {:ok, state, {:continue, :offer}}
  end

  @impl true
  def handle_continue(:offer, %{instance: nil, follow: true} = state), do: {:noreply, state}

  def handle_continue(:offer, %{instance: nil} = state) do
    Logger.info("[Cyfr.SeedOffer] no CYFR is open; skipping the seed offer")
    {:stop, {:shutdown, {:error, :not_owner}}, state}
  end

  def handle_continue(:offer, %{instance: instance} = state) do
    case Gate.admit(instance) do
      {:ok, ticket} ->
        take_claim(%{state | ticket: ticket})

      {:error, refused} ->
        Logger.debug("[Cyfr.SeedOffer] #{instance.id} is #{refused}; skipping its seed offer")
        next_or_stop(state, {:error, refused})
    end
  end

  @impl true
  # The task's answer arrives before its death; the claim waits for the
  # death.
  def handle_info({ref, answer}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, %{state | answer: answer}}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    outcome = state.answer || died(reason)
    stop(%{state | task: nil}, outcome)
  end

  # The opening the offer acts for has ended: the work stops, and the
  # claim, that opening's, is left to its lease.
  def handle_info(:renew, %{task: %Task{}} = state) do
    if Arca.ControlPlane.owner?(state.instance, state.activation),
      do: renew(state),
      else: ended(state)
  end

  # The task's link: its monitor is what decides.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # A CYFR opened: offered at once when no offer runs, else in its turn.
  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: opened}, state) do
    cond do
      opened == state.instance or opened in state.pending -> {:noreply, state}
      state.instance == nil -> {:noreply, %{state | instance: opened}, {:continue, :offer}}
      true -> {:noreply, %{state | pending: state.pending ++ [opened]}}
    end
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp ended(state) do
    Logger.error("[Cyfr.SeedOffer] the opening the seed offer ran for has ended; stopping it")
    state = stop_task(%{state | timer: nil})
    stop(%{state | claim: nil}, state.answer || {:error, :claim_lost})
  end

  defp renew(state) do
    case JobClaims.renew(state.instance, state.claim, state.lease_ms) do
      {:ok, claim} ->
        # The renewal raised the fence: the claim this server answers for,
        # and gives back, is the row it wrote.
        {:noreply, renew_later(%{state | claim: claim})}

      lost ->
        # The work may no longer write under this claim: it is stopped
        # first, and only then is the claim given up — unless a peer holds
        # it, or the CYFR has closed, when there is nothing of this server's
        # left to give.
        Logger.error("[Cyfr.SeedOffer] the seed_release claim was not renewed (#{lost(lost)})")
        state = stop_task(%{state | timer: nil})

        state =
          if lost in [:taken, {:error, :instance_closed}],
            do: %{state | claim: nil},
            else: state

        stop(state, state.answer || {:error, :claim_lost})
    end
  end

  @impl true
  # A stop from the supervisor while the offer runs. The stops this server
  # makes itself have already given the claim up and left it `nil`.
  def terminate(_reason, %{claim: claim} = state) when claim != nil do
    state |> stop_task() |> cleanup()
    aborted(state, :shutdown)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---- internal --------------------------------------------------------------

  # The offer's claim, taken under its ticket; an offer that takes none
  # gives the ticket back before the next.
  defp take_claim(%{instance: instance} = state) do
    with {:ok, activation} <- Arca.ControlPlane.owner(instance),
         owner = state.owner || activation,
         {:ok, claim} <-
           JobClaims.claim(instance, "seed_release", state.key, owner, state.lease_ms) do
      began = System.monotonic_time()
      task = Task.async(fn -> offer(state.sync, instance) end)

      {:noreply,
       renew_later(%{state | activation: activation, claim: claim, task: task, began: began})}
    else
      # No opening acts, the owner named for the claim is not the one that
      # does, or the CYFR closed before its claim was read.
      refused when refused in [:none, {:error, :not_owner}, {:error, :instance_closed}] ->
        Logger.info("[Cyfr.SeedOffer] no opening of #{instance.id} acts; skipping its seed offer")
        next_or_stop(returned(state), {:error, :not_owner})

      {:busy, %{owner: peer}} ->
        Logger.info("[Cyfr.SeedOffer] the seed offer of #{instance.id} is #{peer}'s")
        next_or_stop(returned(state), :skipped)

      {:error, :database_error} ->
        Logger.error("[Cyfr.SeedOffer] the seed_release claim could not be read; skipping")
        aborted(state, :database_error)
        next_or_stop(returned(state), {:error, :database_error})
    end
  end

  defp returned(%{ticket: ticket} = state) do
    if ticket, do: Gate.release(ticket)
    %{state | ticket: nil}
  end

  # Run inside the task. Nothing is printed from an exception but its
  # module, and the task answers rather than crashing, so a failure
  # carries no crash report.
  defp offer(sync, instance) do
    sync.(instance)
    :ok
  rescue
    e ->
      Logger.error("[Cyfr.SeedOffer] seed offer failed: #{inspect(e.__struct__)}")
      {:error, :exception}
  catch
    kind, _reason ->
      Logger.error("[Cyfr.SeedOffer] seed offer failed: #{kind}")
      {:error, :exception}
  end

  # Every stop this server makes once the task is dead: the timer, then the
  # claim, then the event, and the claim is forgotten so `terminate/2`
  # gives nothing back twice.
  defp stop(%{task: nil} = state, outcome) do
    cleanup(state)

    case outcome do
      :ok ->
        :telemetry.execute(
          [:cyfr, :seed_offer, :completed],
          %{duration: System.monotonic_time() - state.began},
          %{key: state.key, instance: state.instance}
        )

      {:error, reason} ->
        aborted(state, reason)
    end

    next_or_stop(%{state | claim: nil, timer: nil, ticket: nil}, outcome)
  end

  # The next CYFR's offer, from a clean slate; with none, the wait for the
  # next opening when the server follows them, or else the server's stop
  # with the last offer's outcome.
  defp next_or_stop(%{pending: [next | pending]} = state, _outcome),
    do: {:noreply, cleared(state, next, pending), {:continue, :offer}}

  defp next_or_stop(%{follow: true} = state, _outcome), do: {:noreply, cleared(state, nil, [])}

  defp next_or_stop(state, outcome), do: {:stop, {:shutdown, outcome}, state}

  defp cleared(state, instance, pending) do
    %{
      state
      | instance: instance,
        pending: pending,
        activation: nil,
        ticket: nil,
        claim: nil,
        task: nil,
        timer: nil,
        answer: nil,
        began: nil
    }
  end

  defp aborted(state, reason) do
    :telemetry.execute([:cyfr, :seed_offer, :aborted], %{duration: elapsed(state)}, %{
      key: state.key,
      instance: state.instance,
      reason: reason
    })
  end

  defp elapsed(%{began: nil}), do: 0
  defp elapsed(%{began: began}), do: System.monotonic_time() - began

  defp died(reason) do
    Logger.error("[Cyfr.SeedOffer] the seed offer's task died: #{died_class(reason)}")
    {:error, :died}
  end

  defp died_class(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp died_class(_reason), do: "exit"

  defp lost(:taken), do: "taken"
  defp lost(:lapsed), do: "lapsed"
  defp lost({:error, :database_error}), do: "unreadable"
  defp lost({:error, :instance_closed}), do: "closed"

  # A third of the lease, so a renewal held up behind a slow store still
  # lands while the lease stands; one that does not land ends the offer.
  defp renew_later(state),
    do: %{state | timer: Process.send_after(self(), :renew, max(div(state.lease_ms, 3), 1))}

  # `Task.shutdown/2` with `:brutal_kill` returns only once the task's
  # monitor has fired: the task is dead when it returns. An answer it sent
  # first is kept.
  defp stop_task(%{task: %Task{} = task} = state) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> %{state | task: nil, answer: answer}
      _dead -> %{state | task: nil}
    end
  end

  defp stop_task(state), do: state

  # The ticket goes back last: the claim's give-back is the offer's last
  # write.
  defp cleanup(%{task: nil} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.claim, do: release(state.instance, state.claim)
    _ = returned(state)
    :ok
  end

  defp release(instance, claim) do
    case JobClaims.release(instance, claim) do
      :ok ->
        :ok

      other ->
        Logger.warning(
          "[Cyfr.SeedOffer] the seed_release claim was not given back (#{inspect(other)}); " <>
            "it is left to its lease"
        )
    end
  end
end
