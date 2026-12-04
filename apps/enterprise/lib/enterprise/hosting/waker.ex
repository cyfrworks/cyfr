# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Waker do
  @moduledoc """
  Opens a closed hosted CYFR at its due time, with no request: one timer
  for the earliest `wake_at` of the index's `closed` rows, kept current
  from the index's changes (`Enterprise.Hosting.Index.subscribe/0`). At
  it, each due row is opened (`Enterprise.Hosting.Opener.open/1`) in a
  task of its own, so one slow opening holds no other back. A row in
  `creating`, `removing` or `failed` is never opened here: only `closed`
  rows are read, and the index's claim refuses the rest.

  Each opening is the tree's: a task of `Enterprise.Hosting.Commands`,
  which the tree stops after this process and before the index, so the
  tree's stop ends every opening of the Waker still in flight. Its answer
  comes back as the task's reply; a task that ended without one, crashed
  or ended by the tree's stop, is a failed opening. One whose
  ask had reached the core's opener goes on there, and the index brings
  its row to that opening at its next start.

  ## The retry, hosting's restart limit

  A due opening that failed, or one this process made that ended within
  60 s (its row back to `closed`, with the wake of now an ended opening
  stores), is asked again 5 s later, the delay doubling at each such
  failure up to 5 min; an opening that lasted 60 s starts it again at 5 s.
  The core opens a hosted CYFR with `restart: :temporary` and never again
  by itself, so this is the one limit on how often a CYFR whose opening
  keeps ending is opened, and it is that CYFR's alone.
  """

  use GenServer

  alias Enterprise.Hosting.{Commands, Index, Opener, Row}

  @first_retry_ms 5_000
  @last_retry_ms 5 * 60_000
  # An opening that lasts this long was not one that keeps ending.
  @lasted_ms 60_000

  @doc false
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    :ok = Index.subscribe()

    {:ok,
     arm(%{
       timer: nil,
       # task ref => id of each opening under way
       opening: %{},
       # id => when this process began its latest opening, until its row
       # closes again
       made: %{},
       # id => {delay, not before}, after a failure
       retry: %{}
     })}
  end

  @impl true
  def handle_info(:wake, state), do: {:noreply, state |> Map.put(:timer, nil) |> wake() |> arm()}

  def handle_info({Index, :changed, %Row{} = row}, state),
    do: {:noreply, state |> changed(row) |> arm()}

  def handle_info({Index, :deleted, id}, state) do
    {:noreply,
     arm(%{state | made: Map.delete(state.made, id), retry: Map.delete(state.retry, id)})}
  end

  # An opening's answer, its task's reply.
  def handle_info({ref, answer}, state) when is_map_key(state.opening, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> answered(ref, match?({:ok, _instance}, answer)) |> arm()}
  end

  # An opening that ended without answering: crashed, or ended by the
  # tree's stop.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.opening, ref),
      do: {:noreply, state |> answered(ref, false) |> arm()}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp answered(state, ref, opened?) do
    {id, opening} = Map.pop(state.opening, ref)
    state = %{state | opening: opening}
    if opened?, do: state, else: failed(%{state | made: Map.delete(state.made, id)}, id)
  end

  # A row of this process's latest opening back to `closed`: within 60 s it
  # is a failure, later the retry starts over.
  defp changed(%{made: made} = state, %Row{id: id, state: :closed}) when is_map_key(made, id) do
    {began, made} = Map.pop(made, id)
    state = %{state | made: made}

    if now_ms() - began < @lasted_ms,
      do: failed(state, id),
      else: %{state | retry: Map.delete(state.retry, id)}
  end

  defp changed(state, %Row{}), do: state

  defp failed(state, id) do
    delay =
      case state.retry do
        %{^id => {last, _not_before}} -> min(last * 2, @last_retry_ms)
        %{} -> @first_retry_ms
      end

    %{state | retry: Map.put(state.retry, id, {delay, now_ms() + delay})}
  end

  # Each due row not already opening, opened in a task of its own under
  # the tree's task supervisor, which stops after this process and before
  # the index: the tree's stop ends every opening still in flight. That
  # supervisor is up while this process runs (`rest_for_one`). The task is
  # monitored before it runs, and its answer comes back as its reply.
  defp wake(state) do
    {due, _later} = Enum.split_with(waiting(state), fn {_id, in_ms} -> in_ms == 0 end)

    Enum.reduce(due, state, fn {id, 0}, state ->
      %Task{ref: ref} = Task.Supervisor.async_nolink(Commands, fn -> Opener.open(id) end)

      %{
        state
        | opening: Map.put(state.opening, ref, id),
          made: Map.put(state.made, id, now_ms())
      }
    end)
  end

  # One timer, for the earliest of the rows waiting.
  defp arm(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    in_ms =
      if Index.ready?(),
        do: state |> waiting() |> Enum.map(&elem(&1, 1)) |> Enum.min(fn -> nil end),
        else: @first_retry_ms

    %{state | timer: in_ms && Process.send_after(self(), :wake, in_ms)}
  end

  # Every closed row with a wake time and no opening under way, with how
  # long until it is due: its wake time, or its retry's, whichever is later.
  defp waiting(state) do
    if Index.ready?() do
      opening = MapSet.new(Map.values(state.opening))
      now = DateTime.utc_now()

      for %Row{id: id, state: :closed, wake_at: %DateTime{} = wake_at} <- Index.rows(),
          not MapSet.member?(opening, id) do
        retry_ms =
          case state.retry do
            %{^id => {_delay, not_before}} -> not_before - now_ms()
            %{} -> 0
          end

        {id, Enum.max([DateTime.diff(wake_at, now, :millisecond), retry_ms, 0])}
      end
    else
      []
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
