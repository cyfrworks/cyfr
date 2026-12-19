# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Lease do
  @moduledoc """
  One opening's claim on its file: the claimant of the file's one lease
  row (`Arca.ControlPlane`), taken under the opening's activation, renewed
  on a timer and released at the opening's stop.

  Everything an opening holds (turns, attempts, claimed jobs) is alive
  because its activation holds the lease; a later opening takes that work
  only once this one's lease has lapsed on the database's clock.

  ## Losing it ends the opening

  The lease is 15 s and the renewal tick 5 s, both on database time. A
  renewal that finds the row another's, or its own lease lapsed, has lost
  it: the gate is shut at once and this process stops, which ends the
  opening (`Cyfr.Instances.Owner`); the next opening is another activation,
  which takes the row over once it has expired. Nothing regains the lease
  under the activation that lost it. A renewal that cannot reach the
  database records nothing, since a holder that cannot read the row does
  not know it lost it; once the lease's known expiry passes on this
  process's countdown (`Arca.ControlPlane.held?/1`), the opening ends all
  the same, and its gate has admitted nothing since that instant.

  A server connected to another Erlang node refuses to start: a CYFR
  server is never distributed.
  """

  use GenServer

  require Logger

  alias Cyfr.Instances.Gate
  alias Prima.Instance

  @lease_ms 15_000
  @renew_ms 5_000

  # How much longer than a lapsed holder's own deadline an opening waits
  # for the row before it takes it over.
  @wait_slack_ms 250

  @doc "The lease an opening takes and renews, in milliseconds of database time."
  @spec lease_ms() :: pos_integer()
  def lease_ms, do: @lease_ms

  @doc """
  Take the lease for `instance`'s activation and hold it. Options, each
  defaulting to the opening's own: `:lease_ms` and `:renew_ms`, `:node_name`
  (the node the row is stamped with), `:release` (stamped on the row,
  `Prima.Version.current/0`), `:nodes` (the connected nodes,
  `Node.list/0`) and `:once_held`, none by default: a function run here,
  under the row just taken and before the renewal's first tick, for work
  that holds the file's write lock longer than a lease lasts, which a
  renewal would wait on until it lost the row. The row is taken again
  after it, so one that lapsed meanwhile is this opening's again unless
  another took it. `{:error, reason}` from it gives the row up and
  refuses the opening.
  """
  @spec start_link({Instance.t(), keyword()}) :: GenServer.on_start()
  def start_link({%Instance{} = instance, opts}),
    do: GenServer.start_link(__MODULE__, {instance, opts})

  @doc false
  def child_spec({%Instance{}, _opts} = arg),
    # 5 s: its terminate releasing the row.
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, shutdown: 5_000}

  @impl true
  def init({%Instance{} = instance, opts}) do
    # Stopped with its opening, it releases the row (`terminate/2`), so
    # the next opening takes it at once instead of waiting it out.
    Process.flag(:trap_exit, true)

    refuse_connected_nodes!(Keyword.get(opts, :nodes, &Node.list/0))

    state = %{
      instance: instance,
      node: Keyword.get_lazy(opts, :node_name, fn -> Atom.to_string(node()) end),
      lease_ms: Keyword.get(opts, :lease_ms, @lease_ms),
      renew_ms: Keyword.get(opts, :renew_ms, @renew_ms),
      release: Keyword.get_lazy(opts, :release, &Prima.Version.current/0)
    }

    case held(state, Keyword.get(opts, :once_held)) do
      {:ok, _won} ->
        Process.send_after(self(), :renew, state.renew_ms)
        {:ok, state}

      {:refused, reason} ->
        :ok = terminate(:refused, state)
        {:stop, reason}

      {:busy, row} ->
        Logger.error(
          "[Cyfr.Instances.Lease] #{row.owner} holds this CYFR's file until " <>
            "#{DateTime.to_iso8601(row.lease_until)} and is renewing it; this opening is refused"
        )

        {:stop, :held_elsewhere}

      {:error, reason} ->
        {:stop, {:lease_unreadable, reason}}
    end
  end

  @impl true
  def handle_info(:renew, state) do
    case Arca.ControlPlane.renew(state.instance, state.lease_ms) do
      {:ok, _slot} ->
        Process.send_after(self(), :renew, state.renew_ms)
        {:noreply, state}

      {:error, reason} ->
        # The row could not be reached: what this opening believes runs
        # out on its own countdown, and at its end the opening ends.
        if Arca.ControlPlane.held?(state.instance) do
          Logger.warning(
            "[Cyfr.Instances.Lease] the lease was not renewed (#{inspect(reason)}); asking again"
          )

          Process.send_after(self(), :renew, state.renew_ms)
          {:noreply, state}
        else
          lost(state, :expired)
        end

      lost ->
        lost(state, lost)
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    # `:taken` is a successor already holding the row, and `:unclaimed` an
    # opening that holds none: neither has a row to give up.
    case Arca.ControlPlane.release(state.instance) do
      {:error, reason} ->
        Logger.warning(
          "[Cyfr.Instances.Lease] the lease was not released at stop (#{inspect(reason)}); " <>
            "the next opening waits it out"
        )

      _given_up ->
        :ok
    end

    :ok
  end

  # The opening ends at once: its gate admits nothing more, and this
  # process's exit stops the opening's other pieces.
  defp lost(state, why) do
    Logger.error(
      "[Cyfr.Instances.Lease] this opening lost its lease (#{inspect(why)}); it ends, " <>
        "and the next opening takes the file over"
    )

    :ok = Gate.shut(state.instance)
    {:stop, {:lease_lost, why}, state}
  end

  defp held(state, nil), do: take_or_wait(state)

  defp held(state, once_held) do
    with {:ok, _won} <- take_or_wait(state) do
      case once_held.() do
        :ok -> take(state)
        {:error, reason} -> {:refused, reason}
      end
    end
  end

  # A live row of another activation belongs to a live opening or a dead
  # one, and only time tells: a live holder renews before its deadline, a
  # dead one never will, and an opening that ended in this BEAM leaves its
  # row standing until it lapses. Wait for that deadline once, never
  # longer than a lease of our own, and take it again; a row renewed
  # meanwhile is a live holder's and is refused.
  defp take_or_wait(state) do
    case take(state) do
      {:busy, row} = busy ->
        wait_ms =
          DateTime.diff(
            row.lease_until,
            Arca.ServerMetaStorage.now!(),
            :millisecond
          )

        if wait_ms > 0 and wait_ms <= state.lease_ms + @wait_slack_ms do
          Logger.warning(
            "[Cyfr.Instances.Lease] #{row.owner} holds this CYFR's file until " <>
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

  # The row is taken under the instance's activation.
  defp take(state),
    do: Arca.ControlPlane.take(state.instance, state.node, state.lease_ms, release: state.release)

  # A server is never distributed: an Erlang node already connected at
  # its start would receive what the bus broadcasts. A remote console is
  # a hidden node, which `Node.list/0` leaves out.
  defp refuse_connected_nodes!(nodes) do
    case nodes.() do
      [] ->
        :ok

      others ->
        raise "[Cyfr] FATAL: this server is connected to other Erlang runtimes " <>
                "(#{length(others)} in total). A CYFR server runs alone and is never " <>
                "distributed: a connected runtime would receive every event this server " <>
                "broadcasts. Start it without connecting it to another Erlang runtime."
    end
  end
end
