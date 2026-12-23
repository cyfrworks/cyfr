# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Terminal do
  @moduledoc """
  One terminal session of a program row: the row's command, with the
  arguments its starter gave, on a pseudo-terminal of the backends
  service, owned by the server for one athanor and one person, never by
  a page or a browser credential (`Opus.Programs.start/3`).

  The process holds the row's owner (`Opus.Programs.hold/2`) and asks the
  box for the one lifetime its id is the handle of (`Opus.Programs.Box`,
  "A terminal's id"), so every start is a session of its own. An open the
  box answers past its deadline refuses the start, the process ends, and
  the box closes that lifetime, with it any late
  session. A reader of its own reads the session's output for the
  process's life, one `output` at a time naming the last chunk it was
  answered, so a lost answer is replayed.

  Any number of processes attach to it (`attach/3`), each monitored:
  each is answered the last #{div(256 * 1024, 1024)} KiB of output and the
  terminal's size, then hears `{Opus.Programs, id, {:bytes, delivery,
  output}}` for what the program writes, each delivery named by a token
  of its own that cannot be guessed, and `{Opus.Programs, id, {:ended,
  reason}}` once. A detach, or an
  attached process's exit, ends nothing.

  Nothing a program prints can grow memory here without bound. The
  reader asks the service for the next output only once this process has
  taken the last, so what a program prints faster than it is taken waits
  in the service's own bounded buffer, which drops its oldest. An
  attached process is handed the next output only once it has said it
  took the last by its token (`Opus.Programs.taken/3`, which a page says
  once its browser has drawn it), so one delivery at most is ever
  unacknowledged for it, whatever it sends, and an acknowledgement
  proves the delivery reached it; what comes meanwhile is kept
  for it, at most the last #{div(256 * 1024, 1024)} KiB, and handed whole
  as `{Opus.Programs, id, {:tail, delivery, output}}` when more than that
  came, which replaces what it shows. At the end it is handed what is
  kept for it and then the end, whatever it owes.

  It ends, and only then:

    * `:exited`: the program exited, or the service no longer runs it
      (its answer says so, or it could not be read for a minute);
    * `{:ended_by, cause}`: memory ended the program, as the service's
      answer says by its cause (`:cap`, `:machine` or `:either`);
    * `:restarted`: the service it ran on started again (a read refused
      for a stale boot, or the box syncing the owner again under another
      boot once the session stood; a sync under the same boot leaves it
      going on under the new grant), after which a turn's session stays to answer its
      last output and its ending, as after `:exited`;
    * `:closed`: `close/2` was accepted, carried out by this process
      whether or not the caller still waits, and the box said the place
      is back;
    * `:unanswered`: as `:closed`, but the box did not confirm it and
      still owes the close. Every attached process and the topic hear the
      one or the other, and only once the box has answered;
    * `:idle`: a day passed with nothing attached and nothing printed,
      unless the session is kept (`keep/3`);
    * `:row_changed`: its row was changed, disabled or removed
      (`Opus.Programs.end_mounts/3`, or the box telling it to stand down);
    * `:standing`: its person no longer stands on this CYFR, or the
      athanor is no longer theirs and active, read from the store on
      every standing announcement and every five minutes. A store that
      cannot answer ends nothing, and a sign-out of a browser leaves the
      person standing.

  A person's session of its program's sign-in (`sign_in`,
  `Opus.Programs.start/3`) names its row in the registry, so a person has
  one of a program at a time. It lives on when its page goes, since the
  person may be on the vendor's page, and it also ends:

    * `:exited`: fifteen minutes after its start, when its program did not
      give up first;
    * `:closed`: another sign-in of the row began.

  Its end is announced to its person's topic whether it ever opened or not.

  A person may sign in, or out, in any terminal of a brain's program
  (`account`), its sign-in's or its own. So as one ends, killed included,
  and as a screen leaves its own that runs on, what was known of that program's
  account is forgotten (`Opus.Brain.forget_account/1`) and announced so
  (`Cyfr.Bus.Program`, `account`), on which each page asks the program once:
  only its next answer says how it stands. A sign-in whose program exited
  with status 0 ended well, which is known with its time from then until
  another begins (`Opus.Brain.forget_finished/1`).

  An operator's close of its opening also stops it (`quiesce/1`), with no
  ending said: what attaches to it is that opening's, ended by the same
  close.

  However it ends, killed included, the box closes its lifetime; on the
  way out it asks so itself, which is the fast path.

  A session a turn started (`turn_id`, `by: :aqua`) has no attached
  process: its turn reads what it printed by offset (`read/3`, `wait/4`
  in `Opus.Programs`), the last #{div(256 * 1024, 1024)} KiB kept and
  counted from its first byte, and a wait is answered once output past
  its offset pauses for half a second, the program ends, or its own
  time passes. It also ends with its turn (`:standing`): at once when the
  turn's end says so (`Opus.Programs.end_turn/3`), or at the next
  standing check, which reads the turn. When its program exits by
  itself, it closes its session and releases its owner as any session
  does, but keeps its last output and its ending for its turn to read
  until the turn ends or stops it.

  A session of the person's browser (`by: :browser`, `Opus.Browser`) is
  the person's in what it does: its holder attaches as a person's screen
  does and is handed acknowledged deliveries and the tail, and nothing of
  a turn ends it. That holder, named at its start (`held_by`), keeps its
  idle stop, so the session lives as long as it from the moment it is
  asked for: starting or started, it is closed once that process is
  gone, however it ended, and ends as a close does. A person's session is held by no process and
  only detaches.

  A start may give the session a `farewell`, the words its program ends
  by itself on, as the browser's does, whose Chrome has a profile to
  write. Whatever closes such a session while its program runs, its
  holder, its person, its holder's death or an operator's close, says it
  to the program first and hands on what the program still prints, until
  it exits or eight seconds pass; only then is the box asked. An
  ending of another cause (its row changed, its person no longer stands)
  waits for nothing.

  Every change of
  what `Opus.Programs.running/1` reports is announced on the person's
  own `Cyfr.Bus.programs/2` topic (`Cyfr.Bus.Program`). Nothing that
  passes through is stored or logged: the output it keeps and hands on
  is an `Opus.Programs.Output`, and its status shows none of it.
  """

  use Prima.InstanceParticipant

  # How long a program told its farewell is given to exit, and what the
  # close of its session after it may take more before this process is
  # killed.
  @farewell_ms 8_000
  @stop_ms @farewell_ms + 5_000

  use GenServer, restart: :temporary, shutdown: @stop_ms

  require Prima.TestSeam

  alias Opus.Programs.{Output, Session}

  @tail_bytes 256 * 1024
  # How long a turn's session's output must pause before a wait that saw
  # some is answered.
  @settle_ms 500
  # The most one read of a turn's session answers.
  @read_bytes 64 * 1024
  @idle_ms 86_400_000
  @standing_ms 300_000
  # A sign-in's whole life, from its start: the one bound there is on it.
  @sign_in_ms 900_000
  @recv_wait_ms 25_000
  # How long the reader keeps asking a service that does not answer
  # before it takes the program as gone.
  @read_retry_ms 1_000
  @read_retries 60

  @doc "The most one read of a turn's session answers, in bytes."
  @spec read_bytes() :: pos_integer()
  def read_bytes, do: @read_bytes

  @doc "How long a program told its session's farewell is given to exit (moduledoc)."
  @spec farewell_ms() :: pos_integer()
  def farewell_ms, do: @farewell_ms

  @doc "How long a holder of a session with a farewell may take to stop, its close among it."
  @spec stop_ms() :: pos_integer()
  def stop_ms, do: @stop_ms

  @doc false
  def start_link(args),
    do: GenServer.start_link(__MODULE__, args, name: Keyword.fetch!(args, :name))

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`), stop every terminal session of that
  opening side by side (`Opus.Programs.stop_holders/2`): each closes its
  session and releases its owner as it ends, so its ticket goes back.
  Another opening's of the CYFR, and another CYFR's, run on.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance) do
    Opus.Programs.Registry
    |> Registry.select([{{{:terminal, :_}, :"$1", {:"$2", :_}}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {pid, held} ->
      if Prima.Instance.same?(held, instance), do: [pid], else: []
    end)
    |> Opus.Programs.stop_holders(@stop_ms)
  end

  @impl true
  def init(args) do
    case one_of_its_row(args) do
      :ok -> init_session(args)
      :taken -> :ignore
    end
  end

  # A browser's row holds one session at a time, which names it in the
  # registry, beside its CYFR, as it starts: only one Chrome ever opens its
  # profile. Another start of that row is ignored, and its caller refused
  # `:already_running`. So is a second sign-in of a row, whose caller ends
  # the first (`Opus.Programs.start/3`).
  defp one_of_its_row(args) do
    row_id = Keyword.fetch!(args, :row_id)

    cond do
      Keyword.fetch!(args, :by) == :browser -> only({:browser_row, row_id}, args)
      Keyword.get(args, :sign_in, false) -> only(sign_in_key(args[:instance], row_id), args)
      true -> :ok
    end
  end

  @doc """
  The key the one sign-in of the row `row_id` of `instance` is registered
  under in `Opus.Programs.Registry`: another CYFR's row of the same id is
  another program.
  """
  @spec sign_in_key(Prima.Instance.t(), String.t()) :: term()
  def sign_in_key(%Prima.Instance{} = instance, row_id),
    do: Opus.Attempt.registry_key(instance, {:sign_in, row_id})

  defp only(key, args) do
    case Registry.register(Opus.Programs.Registry, key, Keyword.fetch!(args, :instance)) do
      {:ok, _owner} -> :ok
      {:error, {:already_registered, _pid}} -> :taken
    end
  end

  # The session acts in the CYFR its caller acts in, and hears that CYFR's
  # standing announcements alone.
  defp init_session(args) do
    Process.flag(:trap_exit, true)
    instance = Keyword.fetch!(args, :instance)
    :ok = Cyfr.Bus.subscribe_standing(instance)

    # Registered by its row too, so a change of the row asks its own
    # sessions alone (`Opus.Programs.end_sessions/3`).
    {:ok, _owner} =
      Registry.register(
        Opus.Programs.Registry,
        {:row_session, Keyword.fetch!(args, :row_id), Keyword.fetch!(args, :id)},
        instance
      )

    sign_in = Keyword.get(args, :sign_in, false)

    {:ok,
     %{
       instance: instance,
       id: Keyword.fetch!(args, :id),
       sign_in: sign_in,
       account: Keyword.get(args, :account, false),
       sign_in_over:
         if(sign_in,
           do: Process.send_after(self(), :sign_in_over, @sign_in_ms)
         ),
       lifetime: Keyword.fetch!(args, :lifetime),
       athanor_id: Keyword.fetch!(args, :athanor_id),
       user_id: Keyword.fetch!(args, :user_id),
       turn_id: Keyword.get(args, :turn_id),
       row_id: Keyword.fetch!(args, :row_id),
       name: Keyword.fetch!(args, :row_name),
       home_id: Keyword.fetch!(args, :home_id),
       owner: Keyword.fetch!(args, :owner),
       argv: Keyword.fetch!(args, :argv),
       by: Keyword.fetch!(args, :by),
       held_by: watch(Keyword.get(args, :held_by)),
       farewell: Keyword.get(args, :farewell),
       rows: Keyword.fetch!(args, :rows),
       cols: Keyword.fetch!(args, :cols),
       started_at: DateTime.utc_now(),
       kept: false,
       grant: nil,
       session: nil,
       opening: nil,
       deadline: nil,
       reader: nil,
       subscribers: %{},
       tail: Output.new(""),
       written: 0,
       printed_at: nil,
       ended: nil,
       finished: nil,
       waiters: %{},
       settle: nil,
       idle: nil,
       standing: Process.send_after(self(), :standing, @standing_ms)
     }}
  end

  @impl true
  def handle_call({:open, deadline}, from, %{session: nil, opening: nil} = state) do
    # The person may change the account in it, and works in the program's
    # folder: no program that only waits is kept beside it.
    if state.account, do: Opus.Brain.end_waiting(state.owner)

    case with(:ok <- turn_running(state), do: hold(state, deadline)) do
      {:ok, state} ->
        holder = self()
        lifetime = state.lifetime

        params = %{
          argv: state.argv,
          rows: state.rows,
          cols: state.cols,
          # What the box announces should this process die before it can.
          ended:
            Map.merge(summary(state), %{
              user_id: state.user_id,
              owner: state.owner,
              account: state.account
            })
        }

        spawn_link(fn ->
          send(holder, {:opened, Opus.Programs.box_open(lifetime, holder, params, deadline)})
        end)

        {:noreply, %{state | opening: from, deadline: deadline}}

      {:error, reason} ->
        {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call({:attach, person, pid}, _from, state) do
    if yours?(state, person) do
      subscribers =
        Map.put_new_lazy(state.subscribers, pid, fn ->
          %{monitor: Process.monitor(pid), outstanding: nil, pending: nil, lost: false}
        end)

      state = state |> Map.put(:subscribers, subscribers) |> idle() |> changed()

      {:reply, {:ok, %{tail: state.tail, rows: state.rows, cols: state.cols, kept: state.kept}},
       state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  # An attached process took the delivery it names: when that is the one
  # outstanding for it, it is handed what came since, or the next output
  # when nothing did. Any other token, repeated, guessed or never sent,
  # changes nothing, so one delivery at most is ever unacknowledged per
  # process, and only one that received it can name it.
  def handle_call({:taken, person, pid, delivery}, _from, state) do
    case state.subscribers do
      %{^pid => %{outstanding: ^delivery} = subscriber} when is_binary(delivery) ->
        if yours?(state, person),
          do: {:reply, :ok, put_in(state.subscribers[pid], hand(state, pid, subscriber))},
          else: {:reply, {:error, :not_found}, state}

      %{^pid => _subscriber} ->
        if yours?(state, person),
          do: {:reply, :ok, state},
          else: {:reply, {:error, :not_found}, state}

      _not_attached ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:detach, person, pid}, _from, state) do
    if yours?(state, person) and Map.has_key?(state.subscribers, pid),
      do: {:reply, :ok, unsubscribe(state, pid)},
      else: {:reply, :ok, state}
  end

  def handle_call({:use, principal}, _from, %{ended: ended} = state) when ended != nil do
    if yours?(state, principal),
      do: {:reply, {:error, :ended}, state},
      else: {:reply, {:error, :not_found}, state}
  end

  # A send to the session runs in the caller's process under the grant
  # this process holds, apart from it, so a slow service never delays an
  # attach or a close.
  def handle_call({:use, person}, _from, %{session: session} = state) when session != nil do
    if yours?(state, person),
      do: {:reply, {:ok, state.grant, session}, state},
      else: {:reply, {:error, :not_found}, state}
  end

  def handle_call({:resize, person, rows, cols}, _from, %{session: session} = state)
      when session != nil do
    if yours?(state, person),
      do: {:reply, {:ok, state.grant, session}, %{state | rows: rows, cols: cols}},
      else: {:reply, {:error, :not_found}, state}
  end

  def handle_call({:keep, person, kept}, _from, state) do
    if yours?(state, person),
      do: {:reply, :ok, %{state | kept: kept} |> idle() |> changed()},
      else: {:reply, {:error, :not_found}, state}
  end

  # A change of the row that answers which sessions it ended
  # (`Opus.Programs.end_sessions/3`): a running session of the row answers
  # its own summary as it ends, and any other answers none.
  def handle_call({:row_ended, instance, athanor_id, row_id}, _from, state) do
    if Prima.Instance.same?(instance, state.instance) and state.athanor_id == athanor_id and
         state.row_id == row_id and state.ended == nil do
      ended = {:ended, summary(state)}
      {:stop, reason, state} = finish(state, :row_changed)
      {:stop, reason, ended, state}
    else
      {:reply, :none, state}
    end
  end

  # A session listed is one still running, its own or its person's
  # turn's, and says whether it is still opening: one is attached to only
  # once its open answered.
  def handle_call({:summary, principal}, _from, state) do
    if listed?(state, principal) and state.ended == nil,
      do: {:reply, {:ok, Map.put(summary(state), :opening, state.session == nil)}, state},
      else: {:reply, {:error, :not_found}, state}
  end

  # What a turn's session printed after `offset`, now.
  def handle_call({:read, principal, offset}, _from, state) do
    if yours?(state, principal),
      do: {:reply, {:ok, transcript(state, offset)}, state},
      else: {:reply, {:error, :not_found}, state}
  end

  # The same, once output past `offset` has paused, the program has ended,
  # or `ms` has passed: answered at once when one of these already holds.
  def handle_call({:wait, principal, offset, ms}, {pid, _tag} = from, state) do
    cond do
      not yours?(state, principal) ->
        {:reply, {:error, :not_found}, state}

      state.ended != nil or settled?(state, offset) ->
        {:reply, {:ok, transcript(state, offset)}, state}

      true ->
        ref = make_ref()
        timer = if ms != :infinity, do: Process.send_after(self(), {:waited, ref}, ms)
        waiter = %{from: from, offset: offset, timer: timer, monitor: Process.monitor(pid)}
        {:noreply, settling(%{state | waiters: Map.put(state.waiters, ref, waiter)})}
    end
  end

  # A close names the session it was accepted for, by its id: it is
  # carried out here, so the caller leaving changes nothing, and answers
  # what the box answered. Nothing attaches to a session being closed.
  # One whose program exited is gone only once its place is back; until
  # then it stays, and counts, to be asked again.
  def handle_call({:close, _principal}, _from, %{ended: ended} = state) when ended != nil do
    if close_session(state) == :ok,
      do: {:stop, :normal, {:ok, :already_gone}, unlisted(state)},
      else: {:reply, {:error, :unanswered}, state}
  end

  def handle_call({:close, principal}, _from, state) do
    if listed?(state, principal) do
      if state.opening, do: GenServer.reply(state.opening, {:error, :closed})
      {answer, state} = carry_out_close(state)

      # Only a close the backend confirmed frees the slot: one it left
      # unanswered may still run there, and counts until this process ends.
      state = if answer == {:ok, :closed}, do: unlisted(state), else: state
      {:stop, :normal, answer, answer_waiters(state)}
    else
      {:reply, {:ok, :already_gone}, state}
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :not_found}, state}

  # A close, however it was asked: the ending said is what the box
  # answered, to every attached process alike, and never before it did.
  defp carry_out_close(state) do
    state = state |> fare_well() |> stop_reader()

    {answer, reason} =
      case close_session(state) do
        :ok -> {{:ok, :closed}, :closed}
        {:error, _unanswered} -> {{:error, :unanswered}, :unanswered}
      end

    {answer, %{ended(state, reason) | session: nil, opening: nil}}
  end

  # A close that answered for a program that runs no more has freed its
  # slot: the session leaves the registry before the answer, since this
  # process ends only after it, so a start made on that answer counts its
  # turn's sessions without this one (`Opus.Programs.start/3`). What is
  # left is this process letting its owner go.
  defp unlisted(state) do
    Registry.unregister(Opus.Programs.Registry, {:terminal, state.id})
    state
  end

  # The person's Close of their sign-in, carried out whoever still waits:
  # what its end changed is announced before its start is refused.
  @impl true
  def handle_cast({:end_sign_in, principal}, %{sign_in: true} = state) do
    if listed?(state, principal) do
      opening = state.opening
      {_answer, state} = carry_out_close(state)
      if opening, do: GenServer.reply(opening, {:error, :closed})
      {:stop, :normal, answer_waiters(state)}
    else
      {:noreply, state}
    end
  end

  # The start's caller stopped waiting: the session it asked for is
  # nobody's, and ends; whatever the box gave it, the box closes.
  def handle_cast(:refused, state) do
    if state.opening, do: GenServer.reply(state.opening, {:error, :deadline})
    {_answer, state} = carry_out_close(state)
    {:stop, :normal, state}
  end

  def handle_cast({:row_ended, instance, athanor_id, row_id}, state) do
    if Prima.Instance.same?(instance, state.instance) and state.athanor_id == athanor_id and
         state.row_id == row_id,
       do: finish(state, :row_changed),
       else: {:noreply, state}
  end

  # A turn that ended while its start was opening refuses the start; the
  # box closes whatever it opened for this process as it ends.
  def handle_cast({:turn_ended, turn_id}, %{turn_id: turn_id} = state) when turn_id != nil do
    if state.opening, do: GenServer.reply(state.opening, {:error, :not_found})
    finish(%{state | opening: nil}, :standing)
  end

  def handle_cast({:turn_ended, _another}, state), do: {:noreply, state}

  # An open the box gave is taken only inside its start's deadline: one
  # this process reads later (it was busy, or paused) refuses the start,
  # and the session the box gave is closed as this process ends.
  @impl true
  def handle_info({Opus.Programs, _kind, _owner_or_grant}, %{ended: ended} = state)
      when ended != nil,
      do: {:noreply, state}

  def handle_info({:opened, {:ok, %{session: session}}}, %{opening: from} = state)
      when from != nil do
    if System.system_time(:millisecond) > state.deadline do
      GenServer.reply(from, {:error, :deadline})
      {:stop, :normal, %{state | session: session, opening: nil}}
    else
      opened(state, from, session)
    end
  end

  def handle_info({:opened, {:error, reason}}, %{opening: from} = state) when from != nil do
    GenServer.reply(from, {:error, reason})
    {:stop, :normal, %{state | opening: nil}}
  end

  def handle_info({:read, %Output{} = output, running, ended_by, exit_code}, state) do
    if state.reader, do: send(state.reader, :taken)
    state = output(state, output)

    cond do
      running -> {:noreply, state}
      ended_by != nil -> finish(state, {:ended_by, ended_by})
      true -> finish(%{state | finished: finished(state, exit_code)}, :exited)
    end
  end

  def handle_info({:read_failed, {:refused, :stale_boot, _boot}}, state),
    do: finish(state, :restarted)

  def handle_info({:read_failed, _reason}, state), do: finish(state, :exited)

  # The browser's session lives as long as the process that holds it,
  # which keeps its idle stop: from its start on, opening or open, it ends
  # once that process is gone, killed included, and a start still waiting
  # is refused.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{held_by: {_pid_held, ref}} = state) do
    if state.opening, do: GenServer.reply(state.opening, {:error, :closed})
    {_answer, state} = carry_out_close(state)
    {:stop, :normal, answer_waiters(state)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      match?(%{^pid => %{monitor: ^ref}}, state.subscribers) ->
        {:noreply, unsubscribe(state, pid)}

      waiter = Enum.find(state.waiters, fn {_key, w} -> w.monitor == ref end) ->
        {key, %{timer: timer}} = waiter
        if timer, do: Process.cancel_timer(timer)
        {:noreply, %{state | waiters: Map.delete(state.waiters, key)}}

      true ->
        {:noreply, state}
    end
  end

  # A wait whose time passed is answered what stands.
  def handle_info({:waited, ref}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _waiters} ->
        {:noreply, state}

      {waiter, waiters} ->
        Process.demonitor(waiter.monitor, [:flush])
        GenServer.reply(waiter.from, {:ok, transcript(state, waiter.offset)})
        {:noreply, %{state | waiters: waiters}}
    end
  end

  # Output paused: every wait that saw some is answered.
  def handle_info({:settled, token}, %{settle: {_timer, token}} = state),
    do: {:noreply, settling(answer_settled(%{state | settle: nil}))}

  def handle_info({:settled, _stale}, state), do: {:noreply, state}

  def handle_info({:idle, token}, %{idle: {_timer, token}} = state),
    do: finish(state, :idle)

  def handle_info({:idle, _stale}, state), do: {:noreply, state}

  # A sign-in nobody finished in its life.
  def handle_info(:sign_in_over, %{sign_in: true} = state), do: finish(state, :exited)

  def handle_info(:standing, state) do
    state = %{state | standing: Process.send_after(self(), :standing, @standing_ms)}
    recheck(state)
  end

  def handle_info(
        %Cyfr.Bus.Session{kind: :revoked, user_id: user_id},
        %{user_id: user_id} = state
      ),
      do: recheck(state)

  def handle_info(
        %Cyfr.Bus.AthanorArchived{athanor_id: athanor_id},
        %{athanor_id: athanor_id} = state
      ),
      do: recheck(state)

  def handle_info(%Cyfr.Bus.Session{}, state), do: {:noreply, state}
  def handle_info(%Cyfr.Bus.AthanorArchived{}, state), do: {:noreply, state}
  def handle_info(%Cyfr.Bus.CallerInvalidated{}, state), do: {:noreply, state}

  def handle_info({Opus.Programs, :stand_down, _key}, state),
    do: finish(state, :row_changed)

  # A new grant before the session stands is the one its open is made
  # under (the box synced the owner again for a service that restarted).
  # Once it stands, one under the same boot is a sync the service kept the
  # session through (the athanor's ceiling moved, say): it goes on under
  # the new grant, its reader too. One under another boot is a service
  # that started again, so its program is gone.
  def handle_info({Opus.Programs, :owner, grant}, %{session: nil} = state),
    do: {:noreply, %{state | grant: grant}}

  def handle_info({Opus.Programs, :owner, %{boot: boot} = grant}, %{grant: %{boot: boot}} = state) do
    if state.reader, do: send(state.reader, {:grant, grant})
    {:noreply, %{state | grant: grant}}
  end

  def handle_info({Opus.Programs, :owner, _grant}, state), do: finish(state, :restarted)

  # The reader ends of itself once it has read the program's end. One
  # that dies otherwise leaves nothing reading the session, so it ends as
  # a program the service no longer runs for it does, and is closed.
  def handle_info({:EXIT, reader, :normal}, %{reader: reader} = state),
    do: {:noreply, %{state | reader: nil}}

  def handle_info({:EXIT, reader, _died}, %{reader: reader} = state),
    do: finish(%{state | reader: nil}, :exited)

  # The courier of the box's open ends once it has carried the answer.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(message, state) do
    Prima.LoggerContext.unexpected(__MODULE__, message)
    {:noreply, state}
  end

  # The fast path: the box closes what a holder leaves however it ends.
  @impl true
  def terminate(_reason, state) do
    state = state |> fare_well() |> stop_reader()
    if state.session, do: close_session(state)
    if state.grant, do: Opus.Programs.release(state.owner)
    :ok
  end

  # What the program wrote is an `Output` from the moment it enters this
  # process (the reader hands nothing else), and the words it was started
  # with are `Opus.Programs.Words` from the gate on, in its state and in
  # every message it handles, so no status, debug log or crash report has
  # a byte or a word of either to print.
  @impl true
  def format_status(status), do: Opus.Programs.StatusRedaction.format_status(status)

  # ---------------------------------------------------------------------------

  defp watch(nil), do: nil
  defp watch(pid) when is_pid(pid), do: {pid, Process.monitor(pid)}

  defp opened(state, from, session) do
    GenServer.reply(from, {:ok, state.id})
    terminal = self()
    grant = state.grant
    if state.sign_in, do: Opus.Brain.forget_finished(state.owner)
    reader = spawn_link(fn -> read(terminal, grant, session, 0, 0) end)

    state = %{state | session: session, opening: nil, reader: reader} |> idle()
    announce(state, :started)
    {:noreply, state}
  end

  # The session's owner: the person who started it, the turn, or the
  # person's browser.
  defp yours?(%{by: :person} = state, {athanor_id, user_id}),
    do: state.athanor_id == athanor_id and state.user_id == user_id

  defp yours?(%{by: :aqua, turn_id: turn_id} = state, {athanor_id, user_id, turn_id})
       when is_binary(turn_id),
       do: state.athanor_id == athanor_id and state.user_id == user_id

  defp yours?(%{by: :browser} = state, {athanor_id, user_id, :browser}),
    do: state.athanor_id == athanor_id and state.user_id == user_id

  defp yours?(_state, _principal), do: false

  # Its owner, or the person whose turn or browser started it: who lists
  # and closes it.
  defp listed?(state, {athanor_id, user_id}),
    do: state.athanor_id == athanor_id and state.user_id == user_id

  defp listed?(state, principal), do: yours?(state, principal)

  # How a session ends. A turn's whose program exited by itself, or whose
  # service started again, closes its session and lets its owner go, as
  # every ending does, and stays to answer its last output and its ending
  # until its turn ends or stops it; every other ending stops the
  # process, whose `terminate/2` does the same.
  defp finish(%{turn_id: turn_id, ended: nil} = state, reason)
       when turn_id != nil and reason in [:exited, :restarted] do
    state = state |> stop_reader() |> ended(reason)
    if state.session, do: close_session(state)
    if state.grant, do: Opus.Programs.release(state.owner)
    with {timer, _token} <- state.idle, do: Process.cancel_timer(timer)

    state = %{state | session: nil, grant: nil, idle: nil, ended: reason}
    {:noreply, answer_waiters(state)}
  end

  defp finish(%{ended: nil} = state, reason),
    do: {:stop, :normal, answer_waiters(%{ended(state, reason) | ended: reason})}

  defp finish(state, _reason), do: {:stop, :normal, state}

  # What the session printed after `offset`: from there, or from the first
  # byte it still keeps, at most `@read_bytes`, with what
  # it no longer keeps counted.
  defp transcript(state, offset) do
    kept = state.tail.bytes
    first = state.written - byte_size(kept)
    from = offset |> max(first) |> min(state.written)
    length = min(state.written - from, @read_bytes)

    %{
      program: state.name,
      output: Output.new(binary_part(kept, from - first, length)),
      from: from,
      next: from + length,
      dropped: max(first - offset, 0),
      running: state.ended == nil and state.session != nil,
      ended: state.ended
    }
  end

  defp settled?(state, offset),
    do:
      state.written > offset and state.printed_at != nil and
        System.monotonic_time(:millisecond) - state.printed_at >= @settle_ms

  # The pause clock runs while a wait has output past its offset: from
  # the last output, one timer at a time, its message carrying a token of
  # its own.
  defp settling(state) do
    with {timer, _token} <- state.settle, do: Process.cancel_timer(timer)

    if Enum.any?(state.waiters, fn {_ref, w} -> state.written > w.offset end) do
      left = @settle_ms - (System.monotonic_time(:millisecond) - (state.printed_at || 0))
      token = make_ref()
      timer = Process.send_after(self(), {:settled, token}, max(left, 0))
      %{state | settle: {timer, token}}
    else
      %{state | settle: nil}
    end
  end

  defp answer_settled(state) do
    {ready, waiting} =
      Enum.split_with(state.waiters, fn {_ref, w} -> settled?(state, w.offset) end)

    for {_ref, waiter} <- ready, do: answer(state, waiter)
    %{state | waiters: Map.new(waiting)}
  end

  defp answer_waiters(state) do
    for {_ref, waiter} <- state.waiters, do: answer(state, waiter)
    %{state | waiters: %{}}
  end

  defp answer(state, waiter) do
    if waiter.timer, do: Process.cancel_timer(waiter.timer)
    Process.demonitor(waiter.monitor, [:flush])
    GenServer.reply(waiter.from, {:ok, transcript(state, waiter.offset)})
  end

  # The owner, held under the start's deadline. A hold the box answers
  # too late still registers this process, whose stop then releases it.
  defp hold(state, deadline) do
    case deadline - System.system_time(:millisecond) do
      ms when ms > 0 ->
        with {:ok, grant} <- Opus.Programs.hold(state.owner, ms),
             do: {:ok, %{state | grant: grant}}

      _passed ->
        {:error, :deadline}
    end
  end

  defp close_session(state), do: Opus.Programs.box_close(state.lifetime)

  # The program that runs is told its farewell, and what it prints until it
  # exits is taken as any of its output is, and handed on whatever an
  # attached process still owes: it is the last there is.
  defp fare_well(%{farewell: words, session: session, reader: reader, ended: nil} = state)
       when is_binary(words) and session != nil and reader != nil do
    until = System.monotonic_time(:millisecond) + @farewell_ms

    with {:ok, _running} <- Session.input(state.grant, session, words, @farewell_ms) do
      state = seen_out(state, until)
      handed = Map.new(state.subscribers, fn {pid, s} -> {pid, hand(state, pid, s)} end)
      %{state | subscribers: handed}
    else
      {:error, _unreached} -> state
    end
  end

  defp fare_well(state), do: state

  defp seen_out(%{reader: reader} = state, until) do
    receive do
      {:read, %Output{} = output, true, _ended_by, _exit_code} ->
        send(reader, :taken)
        state |> output(output) |> seen_out(until)

      {:read, %Output{} = output, false, _ended_by, _exit_code} ->
        output(state, output)

      {:read_failed, _reason} ->
        state

      {:EXIT, ^reader, _reason} ->
        %{state | reader: nil}
    after
      max(until - System.monotonic_time(:millisecond), 0) -> state
    end
  end

  defp stop_reader(%{reader: nil} = state), do: state

  defp stop_reader(%{reader: reader} = state) do
    Process.unlink(reader)
    Process.exit(reader, :kill)
    %{state | reader: nil}
  end

  defp output(state, %Output{bytes: ""}), do: state

  defp output(state, %Output{bytes: bytes}) do
    tail = state.tail.bytes <> bytes
    size = byte_size(tail)

    tail =
      if size > @tail_bytes, do: binary_part(tail, size - @tail_bytes, @tail_bytes), else: tail

    subscribers =
      Map.new(state.subscribers, fn {pid, s} -> {pid, offer(state, pid, s, bytes)} end)

    %{
      state
      | tail: Output.new(tail),
        subscribers: subscribers,
        written: state.written + byte_size(bytes),
        printed_at: System.monotonic_time(:millisecond)
    }
    |> idle()
    |> settling()
  end

  # An attached process that took what it was handed last is handed this
  # output now; one that has not keeps it, with what came before it, the
  # last #{div(256 * 1024, 1024)} KiB of them at most.
  defp offer(state, pid, %{outstanding: nil} = subscriber, bytes),
    do: deliver(state, pid, subscriber, :bytes, Output.new(bytes))

  defp offer(_state, _pid, subscriber, bytes) do
    kept = if subscriber.pending, do: subscriber.pending.bytes <> bytes, else: bytes
    size = byte_size(kept)

    if size > @tail_bytes,
      do: %{
        subscriber
        | pending: Output.new(binary_part(kept, size - @tail_bytes, @tail_bytes)),
          lost: true
      },
      else: %{subscriber | pending: Output.new(kept)}
  end

  # What a process that took the last output is handed: what came since,
  # as the tail when some of it was let go, or nothing until more comes.
  defp hand(_state, _pid, %{pending: nil} = subscriber), do: %{subscriber | outstanding: nil}

  defp hand(state, pid, %{pending: pending, lost: lost} = subscriber) do
    kind = if lost, do: :tail, else: :bytes
    deliver(state, pid, %{subscriber | pending: nil, lost: false}, kind, pending)
  end

  # Each delivery to a process carries a fresh random token, which
  # its acknowledgement names (`taken/3`).
  defp deliver(state, pid, subscriber, kind, %Output{} = output) do
    delivery = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    send(pid, {Opus.Programs, state.id, {kind, delivery, output}})
    %{subscriber | outstanding: delivery}
  end

  defp unsubscribe(state, pid) do
    {subscriber, subscribers} = Map.pop(state.subscribers, pid)
    if subscriber, do: Process.demonitor(subscriber.monitor, [:flush])
    # A sign-in goes on behind its page, and its end alone says anything.
    left? = state.account and not state.sign_in
    if left?, do: Opus.Brain.forget_account(state.owner)
    %{state | subscribers: subscribers} |> idle() |> changed(account: left?)
  end

  # The day's clock runs while nothing is attached and the session is not
  # kept, from the last detach or the last output, whichever came later:
  # one timer at a time, the one before it cancelled, and its message
  # carries a token of its own, so one already sent ends nothing.
  defp idle(state) do
    with {timer, _token} <- state.idle, do: Process.cancel_timer(timer)

    if state.subscribers == %{} and not state.kept and state.session != nil do
      token = make_ref()
      timer = Process.send_after(self(), {:idle, token}, idle_ms())
      %{state | idle: {timer, token}}
    else
      %{state | idle: nil}
    end
  end

  defp idle_ms,
    do:
      Prima.TestSeam.value(@idle_ms, fn ->
        Application.get_env(:cyfr, :program_idle_ms, @idle_ms)
      end)

  # The person stands on this CYFR and the athanor is active and theirs
  # (`Opus.Programs.stands/3`), read from the store and from no context,
  # since the session is the person's and no browser's; and a turn's
  # session's turn is still open. A store that cannot answer ends nothing.
  defp recheck(state) do
    stands = Opus.Programs.stands(state.instance, state.athanor_id, state.user_id)

    case {stands, turn_open(state)} do
      {{:ok, false}, _turn} -> finish(state, :standing)
      {_stands, {:ok, false}} -> finish(state, :standing)
      _standing_or_unanswered -> {:noreply, state}
    end
  end

  defp turn_open(%{turn_id: nil}), do: {:ok, true}

  defp turn_open(state) do
    with {:ok, status} <-
           Opus.Programs.turn_status(state.instance, state.athanor_id, state.turn_id),
         do: {:ok, status in Prima.TurnState.open_statuses()}
  end

  # A turn's start opens nothing unless its turn still runs, read once the
  # process is registered under it: a turn's end marks its row before it
  # ends what is registered (`Opus.Programs.end_turn/3`), so either the end
  # finds this process or this read finds the end.
  defp turn_running(%{turn_id: nil}), do: :ok

  defp turn_running(state) do
    case Opus.Programs.turn_status(state.instance, state.athanor_id, state.turn_id) do
      {:ok, "running"} -> :ok
      {:ok, _not_running} -> {:error, :not_found}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp summary(state) do
    %{
      session: state.id,
      row_id: state.row_id,
      name: state.name,
      started_at: state.started_at,
      kept: state.kept,
      attached: state.subscribers != %{},
      by: state.by,
      sign_in: state.sign_in
    }
  end

  defp changed(state, extra \\ [])
  defp changed(%{session: nil} = state, _extra), do: state

  defp changed(state, extra) do
    announce(state, :changed, extra)
    state
  end

  # When a sign-in ended well: its program exited with status 0.
  defp finished(%{sign_in: true}, 0), do: DateTime.utc_now()
  defp finished(_state, _exit_code), do: nil

  # Each attached process is handed what is held for it, whatever it
  # owes, and then the end: the last thing a program printed is shown.
  defp ended(state, reason) do
    # Before anyone hears of the end, and so asks the program.
    heard? = state.session != nil or state.sign_in
    if heard? and state.account, do: Opus.Brain.forget_account(state.owner, state.finished)
    if heard?, do: announce(state, :ended, reason: reason, account: state.account)

    for {pid, subscriber} <- state.subscribers do
      if subscriber.pending, do: hand(state, pid, subscriber)
      send(pid, {Opus.Programs, state.id, {:ended, reason}})
    end

    state
  end

  defp announce(state, kind, extra \\ []) do
    actor = Prima.Actor.in_athanor(state.instance, state.athanor_id)
    payload = Cyfr.Bus.Program.new(actor, kind, Map.merge(summary(state), Map.new(extra)))
    _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.programs(actor, state.user_id), payload)
    :ok
  end

  # The reader waits for the owner's taking of the last output, under the
  # grant the terminal holds now.
  defp read_on(terminal, grant, session, last) do
    receive do
      {:grant, grant} -> read_on(terminal, grant, session, last)
      :taken -> read(terminal, grant, session, last, 0)
    end
  end

  # The reader: one output at a time, each naming the last chunk it was
  # answered, so a lost answer is replayed, and the next asked for only
  # once the owner has taken the last. A service that does not answer is
  # asked again each second for a minute.
  defp read(terminal, grant, session, after_seq, failures) do
    case Session.output(grant, session, after_seq, @recv_wait_ms) do
      {:ok, %{chunks: chunks, running: running, ended_by: ended_by, exit_code: exit_code}} ->
        output = Output.new(IO.iodata_to_binary(Enum.map(chunks, & &1.bytes)))
        last = if chunks == [], do: after_seq, else: List.last(chunks).seq
        send(terminal, {:read, output, running, ended_by, exit_code})

        if running, do: read_on(terminal, grant, session, last)

      {:error, {:refused, _code, _boot} = refused} ->
        send(terminal, {:read_failed, refused})

      {:error, reason} when failures >= @read_retries ->
        send(terminal, {:read_failed, reason})

      {:error, _unanswered} ->
        Process.sleep(@read_retry_ms)
        read(terminal, grant, session, after_seq, failures + 1)
    end
  end
end
