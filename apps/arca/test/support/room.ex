# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Room do
  @moduledoc """
  A workspace thread's room for fixtures, driven through
  `Arca.TurnStorage`'s public writes as Aqua, its crew and the person
  drive it: an opening Aqua wrote, its turn started, crew members asked
  and started, pauses at an unknown outcome, reports, ends and the
  person's stops. Each answers what the write answered; a refused write
  raises a match error, so a fixture never builds on a write that did
  not land.
  """

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  @doc "The grant a turn's writes carry, its fence put beside it."
  @spec grant(map()) :: map()
  def grant(%{fence: fence}), do: Map.put(@grant, :fence, fence)

  @doc """
  A workspace thread Aqua opened from `daily`, its opening delivered and
  its turn started: `{workspace, turn}`.
  """
  @spec open!(Prima.Actor.t(), map()) :: {map(), map()}
  def open!(actor, daily) do
    {:ok, %{workspace: workspace, opening: opening}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report", "asked_by" => actor.user_id}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    {workspace, start!(actor, opening_turn!(actor, workspace, opening))}
  end

  @doc "A further opening of `workspace` Aqua wrote from its daily turn: its row."
  @spec open_again!(Prima.Actor.t(), map(), map()) :: map()
  def open_again!(actor, daily, workspace) do
    {:ok, %{opening: opening}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        workspace_id: workspace.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: Prima.Author.agent(),
          sent_by: "aqua",
          content: "and the tides",
          payload: %{"ask" => "and the tides", "asked_by" => actor.user_id}
        },
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    opening
  end

  @doc "An opening's delivery, as the crew's consumer sends it: the turn it opens."
  @spec opening_turn!(Prima.Actor.t(), map(), map()) :: map()
  def opening_turn!(actor, workspace, opening) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  @doc "The person's post in `workspace` that opens a turn: the turn, queued."
  @spec person_turn!(Prima.Actor.t(), map()) :: map()
  def person_turn!(actor, workspace) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "and next"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  @doc "The person's post in `workspace` that opens no turn: its row."
  @spec post!(Prima.Actor.t(), map()) :: map()
  def post!(actor, workspace) do
    {:ok, %{message: row, turn: nil}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "noted"}
      })

    row
  end

  @doc "The person's steer of `turn`: its row."
  @spec steer!(Prima.Actor.t(), map()) :: map()
  def steer!(actor, turn) do
    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor, turn.thread_id, %{
        message: %{sent_by: "person", author: actor.user_id, content: "go on"},
        steer_turn_id: turn.id
      })

    row
  end

  @doc """
  Aqua's request of crew member `member` in `workspace`, delivered into
  the member's thread as the crew's consumer delivers it: `{request,
  turn}`, the turn queued.
  """
  @spec ask!(Prima.Actor.t(), map(), String.t()) :: {map(), map()}
  def ask!(actor, workspace, member \\ "planner") do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: member,
          status: "pending",
          content: "plan it"
        },
        request: %{
          member: member,
          task: "plan it",
          tools: nil,
          options: %{},
          person_id: actor.user_id,
          origin: :interactive
        }
      })

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, member)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, crew.id, %{
        message: %{
          author: "aqua",
          sent_by: request.sent_by,
          addressee: crew.agent,
          content: request.content,
          payload: %{"request_id" => request.id}
        },
        turn: %{agent: crew.agent, requested_by: actor.user_id, origin: :interactive},
        reply_address: %{asking_thread_id: workspace.id, request_id: request.id}
      })

    {request, turn}
  end

  @doc "Crew member `member`'s answer to `request`, landed in `workspace` as a row of no turn."
  @spec answer!(Prima.Actor.t(), map(), map(), String.t()) :: map()
  def answer!(actor, workspace, request, member \\ "planner") do
    {:ok, %{message: row, turn: nil}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: member,
          addressee: "aqua",
          reply_to: request.id,
          outcome: "done",
          content: "planned"
        },
        answers: [request.id]
      })

    row
  end

  @doc "`turn` started: the started turn."
  @spec start!(Prima.Actor.t(), map()) :: map()
  def start!(actor, turn) do
    {:ok, started} = start(actor, turn)
    started
  end

  @doc "`turn`'s start, as the runner asks it."
  @spec start(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, term()}
  def start(actor, turn) do
    TurnStorage.start(actor, turn.id, %{
      grant: Arca.Test.Actor.grant(actor.athanor_id),
      verify: &Arca.Test.Actor.admits/1,
      recovery_limit: 3,
      fence: turn.fence
    })
  end

  @doc "A call of `turn` dispatched: its step."
  @spec dispatched!(Prima.Actor.t(), map()) :: map()
  def dispatched!(actor, turn) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "model",
        purpose: "chat",
        idempotency_key: "model:" <> Prima.UUID7.generate_id("k"),
        fence: turn.fence
      })

    {:ok, _} = TurnStorage.dispatch_step(actor, step.id, grant(turn))
    step
  end

  @doc "A call of `turn` dispatched and its outcome lost: the paused turn."
  @spec pause!(Prima.Actor.t(), map()) :: map()
  def pause!(actor, turn) do
    {:ok, %{turn: paused}} = pause(actor, turn)
    assert paused.status == "paused"
    paused
  end

  @doc "`turn` paused at a call whose outcome is unknown, as the runner asks it."
  @spec pause(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, term()}
  def pause(actor, turn) do
    step = dispatched!(actor, turn)

    TurnStorage.pause_uncertain(
      actor,
      turn.id,
      Map.merge(grant(turn), %{step_id: step.id, generation: 0})
    )
  end

  @doc """
  `turn` set down by a recovery holding an uncertain call: a call of it
  dispatched and marked uncertain, then the turn paused as a dead
  runner's is.
  """
  @spec recovered(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, term()}
  def recovered(actor, turn) do
    with {:ok, step} <-
           TurnStorage.put_step(actor, turn.id, %{
             kind: "model",
             purpose: "chat",
             idempotency_key: "model:" <> Prima.UUID7.generate_id("k"),
             fence: turn.fence
           }),
         {:ok, _} <- TurnStorage.dispatch_step(actor, step.id, grant(turn)),
         {:ok, _} <-
           TurnStorage.mark_step_uncertain(actor, step.id, "lost", %{
             fence: turn.fence,
             generation: 0
           }) do
      TurnStorage.pause_recovered(actor, turn.id, grant(turn))
    end
  end

  @doc "`turn`'s report of its work as `done`."
  @spec report(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, term()}
  def report(actor, turn),
    do:
      TurnStorage.report_workspace(actor, turn.id, "done", %{
        fence: turn.fence,
        summary: "finished"
      })

  @doc "`turn` ended `status`, with `attrs` beside its grant."
  @spec finish(Prima.Actor.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def finish(actor, turn, status, attrs \\ %{}),
    do: TurnStorage.finish(actor, turn.id, status, Map.merge(grant(turn), attrs))

  @doc "`turn` completed."
  @spec finish!(Prima.Actor.t(), map()) :: map()
  def finish!(actor, turn) do
    {:ok, ended} = finish(actor, turn, "completed")
    ended
  end

  @doc "The person's stop of the thread `thread_id`, a workspace or a crew member's."
  @spec stop(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def stop(actor, thread_id),
    do: TurnStorage.stop_work(actor, thread_id, Map.put(@grant, :error, "stopped"))

  @doc "A permission card of a step of `turn`'s that waits on its person: its row."
  @spec card_of_step!(Prima.Actor.t(), map(), map()) :: map()
  def card_of_step!(actor, turn, attrs \\ %{}),
    do: permission!(actor, %{turn_id: turn.id, step_id: "stp_1"}, attrs)

  @doc "A permission card of a run `turn` started that waits on its person: its row."
  @spec card_of_run!(Prima.Actor.t(), map(), map()) :: map()
  def card_of_run!(actor, turn, attrs \\ %{}) do
    id = Prima.UUID7.generate_id("exec")

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        actor.instance,
        %{
          id: id,
          root_execution_id: id,
          reference: "r:acme.tables:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          origin: :interactive
        },
        boot_id: "node@test",
        lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    from(e in Arca.Schemas.Execution, where: e.id == ^id)
    |> Arca.Repo.update_all(set: [turn_id: turn.id])

    permission!(
      actor,
      %{
        execution_id: id,
        attempt_id: attempt.attempt,
        root_execution_id: id,
        ask_no: 1,
        release_digest: Prima.Digest.sha256("release")
      },
      attrs
    )
  end

  defp permission!(actor, asked_by, attrs) do
    {:ok, row} =
      Arca.Questions.admit(
        actor,
        %{
          ref: Prima.UUID7.generate_id("q"),
          request_digest: String.duplicate("a", 64),
          reagent_ref: "r:acme.tables:1.0.0",
          user_id: actor.user_id,
          line: "tool notes.keep",
          title: "tool",
          summary: "Aqua asks to call notes.keep",
          operation: "notes.keep",
          masked: false,
          caller: "person",
          deadline: DateTime.add(DateTime.utc_now(), 24 * 60 * 60, :second),
          state: "open"
        }
        |> Map.merge(asked_by)
        |> Map.merge(attrs)
      )

    row
  end

  @doc "The person allows a permission card."
  @spec allowed!(Prima.Actor.t(), map()) :: map()
  def allowed!(actor, card) do
    {:ok, row} = Arca.Questions.answer(actor, card.ref, "allowed", nil, verify: fn -> :ok end)
    row
  end

  @doc "A card's deadline comes with no answer: the database's clock reads past it."
  @spec run_out!(Prima.Actor.t(), map()) :: :ok
  def run_out!(_actor, card) do
    {1, _} =
      from(q in Arca.Schemas.Question, where: q.ref == ^card.ref)
      |> Arca.Repo.update_all(set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)])

    :ok
  end

  @doc "The run that asked by `card` ends, which closes the card: what closed."
  @spec run_ended!(Prima.Actor.t(), map()) :: [map()]
  def run_ended!(actor, card) do
    {:ok, [_] = closed} =
      Arca.Repo.transaction(fn -> Arca.Questions.close_run!(actor, card.execution_id) end)

    closed
  end

  @doc "`turn` as its row stands now."
  @spec turn(Prima.Actor.t(), map()) :: map()
  def turn(actor, %{id: id}) do
    {:ok, turn} = TurnStorage.get(actor, id)
    turn
  end

  @doc "The workspace thread's row as it stands now."
  @spec thread(Prima.Actor.t(), map()) :: map()
  def thread(actor, workspace), do: elem(Threads.get(actor, workspace.id), 1)

  @doc "The workspace thread's stored state."
  @spec state(Prima.Actor.t(), map()) :: String.t()
  def state(actor, workspace), do: thread(actor, workspace).workspace_state

  @doc """
  The report rows of the athanor's workspace threads, in the order they
  were written, each as `%{id, thread_id, outcome, summary, files, turn_id,
  author}`: how each thread's work ended, written in the thread itself, by
  the turn it names (`"from_turn"`; nil for the server's report of an
  opening refused before any turn started). A report row is of no turn.
  """
  @spec reports(Prima.Actor.t()) :: [map()]
  def reports(%Prima.Actor{athanor_id: athanor_id}) do
    from(m in Arca.Schemas.Message,
      join: t in Arca.Schemas.Thread,
      on: t.id == m.thread_id and t.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and t.kind == "workspace" and m.kind == "report",
      order_by: [asc: m.inserted_at, asc: m.seq]
    )
    |> Arca.Repo.all()
    |> Enum.map(fn row ->
      payload = Threads.payload(row)

      nil = row.turn_id

      %{
        id: row.id,
        thread_id: row.thread_id,
        outcome: payload["outcome"],
        summary: row.content,
        files: payload["files"] || [],
        turn_id: payload["from_turn"],
        author: row.author
      }
    end)
  end
end
