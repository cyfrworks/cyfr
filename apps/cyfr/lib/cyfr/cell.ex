# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Cell do
  @moduledoc """
  This server's claim on its database: the claimant of its `cell_leases`
  slot. One server runs on a database, and a second one is refused at
  its boot.

  Everything a server holds — turns, attempts, claimed jobs — is alive
  because its slot is, and a successor may take that work only after the
  slot has lapsed on database time.

  ## The claim

  The writes are `Arca.ControlPlane`'s: `take/3` at start, `renew/1` on a
  timer, `release/0` at stop. Each of them records what it won beside the
  row it wrote, and `held?/0` and `generation/0` answer from that record
  without a query. This process keeps **no parallel copy** of lease state:
  what it wrote is what it reads back.

  The lease is 15 s and the renew tick 5 s, both on database time, so a
  server that stops without releasing is taken over within **20 s** — its
  lease plus its successor's next tick. A renew that finds the row taken
  records the loss before returning, so nothing is admitted between the
  discovery and the next gate.

  ## One server per database

  A server takes the slot named by its node and then refuses to boot
  while a live slot under any other name holds this database, giving its
  own back first. A slot under its own name held by another boot is
  waited out once, since only time tells a dead predecessor from a live
  twin; a live one is refused.
  """

  use GenServer

  require Logger

  @lease_ms 15_000
  @renew_ms 5_000

  # How much longer than a lapsed predecessor's own deadline a member
  # waits for its own slot, and the ceiling on that wait.
  @wait_slack_ms 250

  @doc "The slot lease a member takes and renews, in milliseconds of database time."
  @spec lease_ms() :: pos_integer()
  def lease_ms, do: @lease_ms

  # ---- the claimant ----------------------------------------------------------

  @doc """
  Start this member's claimant of its cell slot. Every option defaults to
  this member's own: `:name` (this module), `:lease_ms` and `:renew_ms`
  (the slot lease and its renewal), `:node_name` (the slot this member
  claims, its node's name) and `:release` (the release this boot runs,
  `Prima.Version.current/0`, stamped on the row).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    # Stopped by its supervisor, this member releases the slot it holds
    # (`terminate/2`), so a successor takes it at once instead of waiting
    # out a row nobody renews.
    Process.flag(:trap_exit, true)

    lease_ms = Keyword.get(opts, :lease_ms, @lease_ms)
    renew_ms = Keyword.get(opts, :renew_ms, @renew_ms)
    me = Prima.Boot.id()
    slot = Keyword.get(opts, :node_name, node_name())
    release = Keyword.get_lazy(opts, :release, &Prima.Version.current/0)

    state = %{
      me: me,
      slot: slot,
      lease_ms: lease_ms,
      renew_ms: renew_ms,
      release: release
    }

    case take_or_wait(state) do
      {:ok, won} ->
        refuse_live_peers!(state)
        pins!(won)
        Process.send_after(self(), :renew, renew_ms)
        {:ok, state}

      {:busy, row} ->
        raise "[Cyfr] FATAL: another control plane (#{row.owner}) holds the server slot named " <>
                "#{slot} until #{DateTime.to_iso8601(row.lease_until)} and is renewing it. " <>
                "Two servers on one database each run every sweep and accept every turn. " <>
                "Stop the other one."

      {:error, reason} ->
        raise "[Cyfr] FATAL: this server's slot could not be read or written " <>
                "(#{Prima.LoggerContext.shape(reason)})."
    end
  end

  @impl true
  def handle_info(:renew, state) do
    case Arca.ControlPlane.renew(state.lease_ms) do
      {:ok, _slot} ->
        :ok

      :taken ->
        # The row is a successor's; this member holds nothing and admits
        # nothing. It asks for the slot back, and gets it only once the
        # successor's own lease has run out.
        Logger.error(
          "[Cyfr.Cell] this member's slot was taken over — refusing work until it is won back"
        )

        reclaim(state)

      :unclaimed ->
        reclaim(state)

      {:error, reason} ->
        # The row could not be reached. What this member believes runs out
        # on its own countdown; nothing is recorded, because a member that
        # cannot read the row does not know it lost it.
        Logger.warning("[Cyfr.Cell] slot not renewed (#{inspect(reason)}); asking again")
    end

    Process.send_after(self(), :renew, state.renew_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, _state) do
    # `:taken` is a successor already holding the row, and `:unclaimed` a
    # member that never won one: both are slots this member does not have
    # to give up.
    case Arca.ControlPlane.release() do
      {:error, reason} ->
        Logger.warning(
          "[Cyfr.Cell] slot not released at stop (#{inspect(reason)}); " <>
            "a successor waits it out"
        )

      _given_up ->
        :ok
    end

    :ok
  end

  # A slot this member's node already holds belongs to a live boot or a
  # dead one, and only time tells: a live holder renews before its
  # deadline, a dead one never will. Wait for that deadline once — never
  # longer than a lease of our own — and take it again; a row renewed
  # meanwhile is a live boot's and is refused.
  defp take_or_wait(state) do
    case take(state) do
      {:busy, row} = busy ->
        wait_ms = DateTime.diff(row.lease_until, Arca.ServerMetaStorage.now!(), :millisecond)

        if wait_ms > 0 and wait_ms <= state.lease_ms + @wait_slack_ms do
          Logger.warning(
            "[Cyfr.Cell] #{row.owner} holds this node's slot until " <>
              "#{DateTime.to_iso8601(row.lease_until)}; waiting #{wait_ms} ms for it to " <>
              "renew or lapse"
          )

          Process.sleep(wait_ms + @wait_slack_ms)
          take(state)
        else
          busy
        end

      other ->
        other
    end
  end

  defp take(state),
    do: Arca.ControlPlane.take(state.slot, state.me, state.lease_ms, release: state.release)

  defp reclaim(state) do
    case take(state) do
      {:ok, won} ->
        Logger.warning("[Cyfr.Cell] slot regained")

        # A regained slot is a new generation, and the take retires the
        # pins this member recorded under the one it lost: it records them
        # again under the one it holds.
        case Cyfr.Platform.Settings.claimed(won) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[Cyfr.Cell] this member's settings pins were not recorded again " <>
                "(#{inspect(reason)}); a peer's list shows none until its next boot"
            )
        end

      _refused ->
        :ok
    end
  end

  # The claim that wins a slot retires the pins recorded under that slot's
  # earlier generations and those of every member whose slot is no longer
  # held, so a member that died without retiring its own is cleared by
  # whoever next takes or outlives it, and then records this member's
  # pins under `(node, generation)`. A store that cannot answer refuses
  # the boot, releasing the slot first as every refusal here does.
  defp pins!(won) do
    case Cyfr.Platform.Settings.claimed(won) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = Arca.ControlPlane.release()

        raise "[Cyfr] FATAL: this server's settings pins could not be recorded " <>
                "(#{Prima.LoggerContext.shape(reason)})."
    end
  end

  # One control plane per database: a live peer under any other node name
  # is refused, whatever this member's own slot says. Its own slot is given
  # back first, so a refused boot leaves the row as it found it.
  defp refuse_live_peers!(state), do: refuse_live_peers!(state, :wait)

  defp refuse_live_peers!(state, wait) do
    case peers(state) do
      [] ->
        :ok

      [peer | _] when wait == :wait ->
        # A peer's slot under another node name is a live server or a
        # predecessor whose name changed under it — a host that came back
        # on a new address, a deployment that turned distribution on — and
        # only time tells. Wait its lease out once, never longer than a
        # lease of our own, and look again.
        wait_ms = DateTime.diff(peer.lease_until, Arca.ServerMetaStorage.now!(), :millisecond)

        if wait_ms > 0 and wait_ms <= state.lease_ms + @wait_slack_ms do
          Logger.warning(
            "[Cyfr.Cell] #{peer.owner} on #{peer.node} holds this database until " <>
              "#{DateTime.to_iso8601(peer.lease_until)}; waiting #{wait_ms} ms for it to " <>
              "renew or lapse"
          )

          Process.sleep(wait_ms + @wait_slack_ms)
        end

        refuse_live_peers!(state, :refuse)

      [peer | _] ->
        _ = Arca.ControlPlane.release()

        raise "[Cyfr] FATAL: another control plane (#{peer.owner} on #{peer.node}) holds " <>
                "this database until #{DateTime.to_iso8601(peer.lease_until)} and is " <>
                "renewing it. Two servers on one database each run every sweep and accept " <>
                "every turn. Stop the other one."
    end
  end

  defp peers(state) do
    case Arca.ControlPlane.roster() do
      {:ok, members} ->
        Enum.reject(members, &(&1.node == state.slot))

      {:error, reason} ->
        _ = Arca.ControlPlane.release()

        raise "[Cyfr] FATAL: the database's live slots could not be read (#{Prima.LoggerContext.shape(reason)})."
    end
  end

  defp node_name, do: Atom.to_string(node())
end
