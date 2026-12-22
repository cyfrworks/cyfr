# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Nudge do
  @moduledoc """
  The nudge of a workspace thread whose work is in flight and silent, on
  the server's own clock, after the quiet period (`quiet_seconds/0`,
  fifteen minutes): Aqua is told to check on what it waits for. Nothing
  of it reaches a daily thread: a thread that waits on its person says so in
  the person's list and in the thread itself.

  ## The nudge

  A workspace thread in which work is in flight and nothing has happened
  for the quiet period, in it or in a crew thread under it, gets one line
  of the server's for its own Aqua: nothing new has come, work is still
  running, check on what you are waiting for and say where it stands. In
  flight is work that can run there: a turn that has not reported, running
  or queued, a request its crew member has not answered, an opening
  waiting for its turn. With none, silence means nothing: a thread whose
  last turn ended is not nudged, reported done or not, nor is one with
  only an open task card. A turn that waits on its person is not stuck: one
  paused, or one waiting for their answer to its program's question or to a
  permission card, is not in flight, and neither is what waits behind it,
  its own thread's next turns or the request its crew member works on; any
  other work there still is. What has happened is a post, a step
  starting or ending, a turn accepted or ended and a wait on the person
  ended, by their answer, at its deadline or with what asked; a turn that
  waits until a time it named (`aqua.wait`) is not silent before that
  time. Aqua's own silence is silence, and a page's own calls, reads, read
  marks, this process's reads, a delivery's receipt and output
  streamed and not recorded are no activity
  (`Arca.TurnStorage.nudge/3`). It goes to the thread alone, never through
  the daily thread.

  The line joins the turn that holds the thread when that turn is Aqua's
  and asks a model, whatever waits behind it, read at its next model
  round from storage on whichever member runs it, a steer that keeps that
  turn's own person, origin and brain options; with no turn open there,
  when what is in flight is its crew's, it opens one, bound to the
  thread's current work: the newest turn of Aqua's there, whose person,
  origin and brain options it keeps, beside the chat of the room's newest
  work (`Arca.TurnStorage.workspace_cause/2`), the person's standing asked
  again (`Sanctum.Tenancy.continuation/5`). While an
  opening waits for its turn, or a turn is queued with nothing holding
  the thread, that is the work and no nudge opens a turn. The tick binds
  to the turn it read, and the acceptance refuses a binding the thread's
  lock no longer finds, so authority is never borrowed from work that
  moved. Anything else open there (a page's call's turn, a turn paused
  on an uncertain call) leaves it to the next tick. An
  archived thread is not nudged, and no line of this process's takes one
  out of the archive.

  A quiet stretch is nudged once. The turn that carried the nudge, which
  it opened or joined, is its answer whole, so nothing that turn does is
  the activity that earns the next; a person's post, into that turn too,
  any other turn and a crew member's start a new stretch. And a thread is
  nudged no more than `most_nudges/0` times, three, since a person last
  posted there, or since it began where none has: work that answers each
  nudge with more work of its own ends there too. A nudge's turn is the
  thread's work as any turn is; one that ends with no report leaves the
  thread `open`, which its person's pages say is no turn at work.

  ## The tick

  Every minute this process reads the CYFR's workspace threads that may
  have work in flight, a page at a time
  (`Arca.TurnStorage.nudge_candidates/2`), and works each page's
  athanors in turn under each one's job claim (`Arca.JobClaims`, kind
  `aqua_nudge`, keyed by the athanor), renewed before each acceptance and
  held in each acceptance's transaction, so a claim lost lands nothing
  more. It keeps nothing between ticks: whether a thread is due is
  decided from the rows each time and decided again under the thread's
  lock as it is accepted, so a restart, a lost answer or a change of the
  claim's holder leaves the next tick to find what is due, what landed
  stays landed, and a refusal that may pass (busy, held elsewhere, the
  engine down) writes nothing and is asked again.

  `:nudge_enabled` false leaves it unstarted: under the test sandbox a
  tick would work another test's threads, so the suite turns it off and
  ticks by hand (`tick/1`).
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger
  require Prima.TestSeam

  alias Aqua.Tape
  alias Arca.JobClaims
  alias Arca.TurnStorage
  alias Cyfr.Instances.Gate

  # The silence of work in flight before its nudge.
  @quiet_seconds 15 * 60
  # The most nudges a thread gets with no post of a person's between them.
  @most_nudges 3
  @tick_ms 60_000
  @lease_ms 30_000
  @page 100

  @nudge "No news in this thread for #{div(@quiet_seconds, 60)} minutes, and work here is " <>
           "still running. Check on what you are waiting for, and say where it stands."

  @doc "The silence, in seconds, of work in flight before its nudge."
  @spec quiet_seconds() :: pos_integer()
  def quiet_seconds, do: @quiet_seconds

  @doc "The most nudges a thread gets since a person last posted there, or since it began."
  @spec most_nudges() :: pos_integer()
  def most_nudges, do: @most_nudges

  @doc "The nudge's line, the server's words to the thread's Aqua."
  @spec nudge_line() :: String.t()
  def nudge_line, do: @nudge

  @doc false
  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn -> Application.get_env(:cyfr, :nudge_enabled, true) end) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @impl true
  def init(opts) do
    send(self(), :tick)
    {:ok, %{tick_ms: Keyword.get(opts, :tick_ms, @tick_ms)}}
  end

  @impl true
  def handle_info(:tick, state) do
    Enum.each(Cyfr.Instances.open_instances(), fn instance ->
      Gate.held(instance, fn -> tick(instance) end)
    end)

    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @doc """
  One tick of `instance`'s CYFR: each page of candidates in turn, each
  athanor of it under its claim. The process's tick runs it under a
  ticket of the CYFR's opening (`Cyfr.Instances.Gate.held/2`), and
  refused, while the CYFR closes or once it has, skips the CYFR until the
  next. Answers what each athanor's work
  landed, by athanor. Never raises.
  """
  @spec tick(Prima.Instance.t()) :: %{String.t() => map() | :busy | {:stopped, term()}}
  def tick(%Prima.Instance{} = instance) do
    pages(instance, nil, %{})
  catch
    # A tick has no caller to answer to: a read that raises must not take
    # the process down, whose restart would tick again at once.
    kind, reason ->
      Logger.warning(
        "[Aqua.Nudge] tick stopped: " <> Prima.LogFilter.format_exception(kind, reason)
      )

      %{}
  end

  # The CYFR's candidates a page at a time, each page's athanors worked as
  # they come: what one landed stays landed whatever a later page does,
  # and a page not read ends the tick.
  defp pages(instance, cursor, answers) do
    case TurnStorage.nudge_candidates(instance, cursor, @page) do
      {:ok, rows} ->
        answers =
          rows
          |> Enum.chunk_by(& &1.athanor_id)
          |> Enum.reduce(answers, fn [%{athanor_id: athanor_id} | _] = threads, answers ->
            answer = athanor(instance, athanor_id, threads)
            Map.update(answers, athanor_id, answer, &merged(&1, answer))
          end)

        case rows do
          rows when length(rows) < @page -> answers
          rows -> pages(instance, {List.last(rows).athanor_id, List.last(rows).id}, answers)
        end

      {:error, reason} ->
        Logger.warning("[Aqua.Nudge] candidates not read: #{Prima.LoggerContext.shape(reason)}")
        answers
    end
  end

  # An athanor whose candidates two pages held: both works' counts.
  defp merged(%{} = first, %{} = second), do: Map.merge(first, second, fn _k, a, b -> a + b end)
  defp merged(_first, second), do: second

  # One athanor's candidates, under its claim, given up when the work
  # ends. The claim is the instance's activation's while it is the one
  # that acts (`Arca.ControlPlane.owner?/2`), read at each claim; with
  # that opening not acting nothing is claimed.
  defp athanor(%Prima.Instance{activation: owner} = instance, athanor_id, threads) do
    with true <- Arca.ControlPlane.owner?(instance, owner),
         {:ok, claim} <- JobClaims.claim(instance, "aqua_nudge", athanor_id, owner, @lease_ms) do
      {answer, last} = work(Prima.Actor.in_athanor(instance, athanor_id), threads, claim)
      _ = JobClaims.release(instance, last)
      answer
    else
      false -> {:stopped, :not_owner}
      {:busy, _claim} -> :busy
      {:error, reason} -> {:stopped, reason}
    end
  end

  defp work(actor, threads, claim) do
    case Arca.ControlPlane.member_slot(actor.instance) do
      {:ok, slot} -> work(actor, threads, claim, slot)
      {:error, reason} -> {{:stopped, reason}, claim}
    end
  end

  defp work(actor, threads, claim, slot) do
    views =
      Enum.flat_map(threads, fn %{id: id} ->
        case TurnStorage.nudge_view(actor, id, @quiet_seconds, @most_nudges) do
          {:ok, view} -> [view]
          {:error, _} -> []
        end
      end)

    case nudges(actor, views, claim, slot) do
      {:ok, counts, claim} -> {counts, claim}
      {:stopped, reason, claim} -> {{:stopped, reason}, claim}
    end
  end

  defp nudges(actor, views, claim, slot) do
    views
    |> Enum.filter(&(&1.due? and is_map(&1.work)))
    |> Enum.reduce_while({:ok, %{}, claim}, fn view, {:ok, counts, claim} ->
      case renewed(actor.instance, claim) do
        {:ok, fresh} ->
          outcome =
            with {:ok, ctx} <- bound(actor, view.work),
                 {:ok, reach} <- Tape.reach(ctx, view.about) do
              landed(Aqua.Runner.nudge(ctx, view.id, reach, nudge_attrs(view.work, fresh, slot)))
            else
              {:error, _unbound} -> "refused"
            end

          {:cont, {:ok, count(counts, outcome), fresh}}

        {:lost, reason} ->
          {:halt, {:stopped, reason, claim}}
      end
    end)
  end

  # The claim renewed before an acceptance, which holds it again in its
  # own transaction; a claim lost stops the athanor's work for this tick.
  defp renewed(instance, claim) do
    case JobClaims.renew(instance, claim, @lease_ms) do
      {:ok, renewed} -> {:ok, renewed}
      {:error, reason} -> {:lost, reason}
      lost -> {:lost, lost}
    end
  end

  # The nudge's turn as the thread's current work's person, under its
  # origin, the person's standing asked again.
  defp bound(%Prima.Actor{} = actor, %{person: person, origin: origin}),
    do: Sanctum.Tenancy.continuation(actor.instance, person, actor.athanor_id, origin, :assistant)

  # What the work's turn was asked to work under: the brain options it set.
  defp nudge_attrs(%{options: options} = work, claim, slot) do
    kept =
      case is_binary(options) && Jason.decode(options) do
        {:ok, %{} = stored} -> Map.take(stored, ["brain_options"])
        _none -> %{}
      end

    %{
      content: @nudge,
      options: kept,
      work: work.id,
      quiet: @quiet_seconds,
      most: @most_nudges,
      claim: claim,
      slot: slot
    }
  end

  defp landed({:ok, %{joined: true}}), do: "joined"
  defp landed({:ok, _accepted}), do: "opened"
  defp landed({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp landed({:error, _reason}), do: "refused"

  defp count(counts, outcome), do: Map.update(counts, outcome, 1, &(&1 + 1))
end
