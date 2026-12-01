# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Test.FakeKeeper do
  @moduledoc """
  The far end of a `Locus.Keeper` channel, standing in for cyfr-locus: it
  answers a spawn by running the command on this machine as the test's own
  user and acting as its relay — it dials the request's attach socket,
  presents the token, carries stdin frames to the command as they arrive
  and its stdout and stderr, apart, as the command writes them, until the
  command exits — then reports `exited` and `released`. A `release` kills
  the command. It isolates nothing; it exercises the client's side of the
  protocol.

  Modes, set with `mode/2`:
  - `:normal`
  - `:capacity` — every spawn is refused with `capacity`
  - `{:exit, exited}` — the command is never run: the relay writes one log
    line and the leader is reported ended as `exited` says (`:code`,
    `:signal`, `:memory`), killed at its bound or the container's among
    them, in any pool
  - `{:measured, reading}`: a `measure` of a place a spawn named is
    answered with whose the place is and `reading` (`:bytes`, `:lesser`,
    `:age_ms`)
  - `:measure_held`: a `measure` is never answered
  - `{:exit_closed, exited}`: a long-lived command runs until it is ended,
    and its leader is then reported as `exited` says, as one the kernel
    killed while it was closing is
  - `{:exec_failed, test}` — every spawn is refused with `exec_failed` under
    the spawn id the fake gave it, as cyfr-locus refuses one whose command
    it could not run after it made the spawn: the spawn's place stays the
    spawn's, `test` is told `{:exec_failed, spawn_id}`, and its `released`
    is reported only by `released/2`
  - `:pool_refused` — every `pool` request is refused with `unknown_pool`
  - `:home_over_cap` — every spawn is refused with `home_over_cap`, as a
    keeper refuses a kept spawn whose home holds its bound
  - `:hosts_unresolved`, `:guard_unavailable` — every spawn is refused so,
    as a keeper refuses one whose hosts resolve to nothing or whose egress
    its guard does not confirm
  - `{:home_refused, code}` — every home request is refused with `code`,
    a `disk_remove` among them
  - `:disk_removing` — every `disk_remove` is answered `removing`, as a
    keeper answers one whose person's VM was not released within its bound
  - `{:home_make_held, test}`: a `home_make` is told to `test` as
    `{:home_make_held, request}` and answered only once released
    (`release_make/2`), having made nothing until then
  - `{:place_held, test}`: a `place` waits for room, as cyfr-locus holds
    one it has no room for: it is told to `test` as `{:place_held, id}`
    and answered only by `answer_place/3`, a `drop` of it freeing it
    unanswered

  A `signal` request signals its process group; a `release` with a grace
  sends it a term signal and the kill once the grace passes. A `pool`
  request is answered
  with a pool of four uids, three free and none quarantined. It keeps
  places as cyfr-locus does (`Prima.KeeperProtocol`, "Places"; `places/1`
  lists them): a `place` of a new id is `placed`, with the memory bound
  cyfr-locus would give its kind on a pool of work of 4 GiB
  (`Prima.LocusPool.cap_bytes/2`), and of a held one
  refused `bad_request`, a `drop` frees one no spawn named, a spawn
  naming no held place or one another spawn named is refused
  `bad_request`, a spawn refused under its id alone frees
  its place and one refused under its spawn id keeps it, and a
  `released` frees its spawn's. A `measure` is refused `unmeasured`
  outside its mode, since nothing here has a group.

  Started with `kept_root: dir` (`start_client!/1`), it keeps homes by
  cyfr-locus's requests, one folder per id under `dir` whatever athanor a
  `home_make` names, as the test's own user, whose uid stands in for every
  disk's: `home_make` answers a made home's
  owner or makes the folder 0700 and answers it, `home_measure` answers the
  bytes of the files under it or refuses one not made `home_absent`,
  `home_reset` makes it again empty, `home_retire` removes it, each of the
  two answering `home_retired` for a home not made, `home_list` answers
  the homes in pages of two ids, and `disk_remove` is answered `removed`,
  touching nothing. A kept spawn of a home not made is
  refused `home_absent`; without a kept root, every home request and kept
  spawn is refused `unavailable`. It holds pack generations as cyfr-locus
  does, with no file: a `packs_hold` is `held` for a generation a put
  completed and `missing` otherwise, a `packs_put` is `taken` until its
  `last`, `held` then, and refused `packs_refused` for a seq out of order,
  and `packs_busy` for a first part while another put of its athanor is
  in progress;
  without a kept root both are refused `unavailable`. A spawn's kept-home and `pty` members
  are recorded among the requests and run as any other spawn; a `resize`
  is recorded and changes nothing, since no spawn here runs on a terminal.
  """

  use GenServer

  @stream_stdin 0
  @stream_stdout 1
  @stream_stderr 2
  @stream_attach 3

  # Named by absolute path, as the direct launcher names its tools: a test
  # that moves this node's PATH must not lose a fifo. Signals go through
  # the direct launcher's group signal (`Locus.DirectLauncher.signal_group/2`).
  @mkfifo "/usr/bin/mkfifo"
  # A home list's page, small so a client gathers several.
  @home_page 2

  @doc "Starts a fake and answers `{fake, client_channel}`, the `:socket` to hand `Locus.Keeper`."
  def start do
    dir = short_tmp_dir()
    path = Path.join(dir, "channel.sock")
    {:ok, listener} = :socket.open(:local, :stream)
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)
    {:ok, client} = :socket.open(:local, :stream)
    :ok = :socket.connect(client, %{family: :local, path: path})
    {:ok, ours} = :socket.accept(listener)
    :socket.close(listener)
    File.rm_rf!(dir)
    {:ok, fake} = GenServer.start(__MODULE__, ours)
    :ok = :socket.setopt(ours, {:otp, :controlling_process}, fake)
    {fake, client}
  end

  @doc """
  A fake and a `Locus.Keeper` client on its channel, started with
  `keeper_opts` beside its channel and attach directory, both stopped and
  the client's attach directory removed when the calling test ends: answers
  `%{fake: fake, name: client, client: client}`, the client addressed
  by its pid. `kept_root: dir` among the options is the fake's own: the
  root it keeps homes under.
  """
  def start_client!(opts \\ []) do
    {kept_root, keeper_opts} = Keyword.pop(opts, :kept_root)
    {fake, channel} = start()
    :ok = GenServer.call(fake, {:kept_root, kept_root})
    attach_dir = short_tmp_dir()

    ExUnit.Callbacks.on_exit(fn ->
      Process.exit(fake, :kill)
      File.rm_rf!(attach_dir)
    end)

    {:ok, client} =
      Locus.Keeper.start_link(
        [channel: channel, attach_dir: attach_dir, name: nil] ++ keeper_opts
      )

    Process.unlink(client)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(client, :kill) end)
    :ok = :socket.setopt(channel, {:otp, :controlling_process}, client)
    %{fake: fake, name: client, client: client}
  end

  @doc """
  A private directory short enough for a unix socket path, new to this
  call: its name carries this VM's OS pid, so another partition's is
  never the same one, and a directory an earlier run left behind under a
  reused pid is passed over.
  """
  def short_tmp_dir do
    dir = Path.join("/tmp", "lsp-#{System.pid()}-#{System.unique_integer([:positive])}")

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        dir

      {:error, :eexist} ->
        short_tmp_dir()
    end
  end

  def mode(fake, mode), do: GenServer.call(fake, {:mode, mode})

  @doc "Carries out the `home_make` held in `{:home_make_held, test}`, and holds no later one."
  def release_make(fake, request), do: GenServer.call(fake, {:release_make, request})

  @doc """
  Answers the place `id` held in `{:place_held, test}`: `:placed`, or
  `{:no_memory, held}` (`held` as the wire spells it), as cyfr-locus
  refuses one it found no room for.
  """
  def answer_place(fake, id, answer), do: GenServer.call(fake, {:answer_place, id, answer})

  # The pool of work the fake's places are bounded on.
  @work_bytes 4096 * 1024 * 1024

  @doc "Every request received so far, decoded, oldest first."
  def requests(fake), do: GenServer.call(fake, :requests)

  @doc "Every place the fake holds, by its id: `%{whose, spawn}`, `spawn` the spawn id that named it or nil."
  def places(fake), do: GenServer.call(fake, :places)

  @doc "Reports `spawn_id` released, as cyfr-locus does once nothing of it is left, which frees its place."
  def released(fake, spawn_id),
    do: GenServer.call(fake, {:send, %{type: "released", spawn_id: spawn_id}})

  @doc "Closes the channel, as cyfr-locus exiting would."
  def close(fake), do: GenServer.call(fake, :close)

  @impl true
  def init(channel) do
    fake = self()
    spawn_link(fn -> read(channel, fake) end)

    {:ok,
     %{
       channel: channel,
       buffer: "",
       mode: :normal,
       requests: [],
       spawns: %{},
       places: %{},
       # The places held waiting for room, by id: their request.
       waiting: %{},
       kept_root: nil,
       # The pack generations held complete and the puts in progress.
       packs: MapSet.new(),
       puts: %{},
       next: 0
     }}
  end

  defp read(channel, fake) do
    case :socket.recv(channel, 0, :infinity) do
      {:ok, data} ->
        send(fake, {:data, data})
        read(channel, fake)

      {:error, _} ->
        :ok
    end
  end

  @impl true
  def handle_call({:mode, mode}, _from, state), do: {:reply, :ok, %{state | mode: mode}}
  def handle_call({:kept_root, root}, _from, state), do: {:reply, :ok, %{state | kept_root: root}}

  def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}
  def handle_call(:places, _from, state), do: {:reply, state.places, state}

  def handle_call({:release_make, request}, _from, state),
    do: {:reply, :ok, handle_request(request, %{state | mode: :normal})}

  def handle_call({:answer_place, id, answer}, _from, state) do
    case Map.pop(state.waiting, id) do
      {nil, _waiting} ->
        {:reply, {:error, :not_waiting}, state}

      {request, waiting} ->
        state = %{state | waiting: waiting}

        case answer do
          :placed ->
            {:reply, :ok, placed(request, state)}

          {:no_memory, held} ->
            {:reply, :ok, write(state, %{type: "error", id: id, code: "no_memory", held: held})}
        end
    end
  end

  # A relay's report written before it answers, so what the relay does
  # next follows it on the channel.
  def handle_call({:send, message}, _from, state), do: {:reply, :ok, write(state, message)}

  def handle_call(:close, _from, state) do
    :socket.close(state.channel)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:data, data}, state) do
    [rest | lines] = (state.buffer <> data) |> String.split("\n") |> Enum.reverse()

    state =
      lines
      |> Enum.reverse()
      |> Enum.reduce(%{state | buffer: rest}, fn line, acc ->
        request = Jason.decode!(line)
        handle_request(request, %{acc | requests: [request | acc.requests]})
      end)

    {:noreply, state}
  end

  def handle_info({:send, message}, state), do: {:noreply, write(state, message)}

  # A signal asked for before the command's pid was known is sent now.
  def handle_info({:running, spawn_id, os_pid}, state) do
    with {:held, sigs} <- state.spawns[spawn_id],
         do: for(sig <- Enum.reverse(sigs), do: Locus.DirectLauncher.signal_group(os_pid, sig))

    {:noreply, put_in(state.spawns[spawn_id], os_pid)}
  end

  def handle_info({:kill_after, spawn_id}, state), do: {:noreply, signal(state, spawn_id, "KILL")}

  def handle_info(_message, state), do: {:noreply, state}

  # A release the fake reports frees its spawn's place once the channel
  # took it.
  defp write(state, message) do
    sent =
      :socket.send(state.channel, [
        Jason.encode!(Map.put(message, :v, Prima.KeeperProtocol.version())),
        ?\n
      ])

    case message do
      _message when sent != :ok ->
        state

      %{type: "released", spawn_id: spawn_id} ->
        places = Map.reject(state.places, fn {_id, place} -> place.spawn == spawn_id end)
        %{state | places: places}

      _other ->
        state
    end
  end

  defp handle_request(%{"type" => "place", "id" => id}, state)
       when is_map_key(state.places, id) do
    send(self(), {:send, %{type: "error", id: id, code: "bad_request"}})
    state
  end

  defp handle_request(
         %{"type" => "place", "id" => id} = request,
         %{mode: {:place_held, test}} = state
       ) do
    send(test, {:place_held, id})
    %{state | waiting: Map.put(state.waiting, id, request)}
  end

  defp handle_request(%{"type" => "place"} = request, state), do: placed(request, state)

  defp handle_request(%{"type" => "drop", "place" => id}, state) do
    case state.places do
      %{^id => %{spawn: nil}} -> %{state | places: Map.delete(state.places, id)}
      _named_or_gone -> %{state | waiting: Map.delete(state.waiting, id)}
    end
  end

  # A spawn names a place held and unnamed, or is refused with nothing done.
  defp handle_request(%{"type" => "spawn", "id" => id, "place" => place} = request, state) do
    case {state.places, kept_refusal(request, state)} do
      {%{^place => %{spawn: nil}}, code} when code != nil ->
        send(self(), {:send, %{type: "error", id: id, code: code}})
        %{state | places: Map.delete(state.places, place)}

      {%{^place => %{spawn: nil}}, nil} ->
        spawn_in_place(request, state)

      _absent_or_named ->
        send(self(), {:send, %{type: "error", id: id, code: "bad_request"}})
        state
    end
  end

  defp handle_request(%{"type" => "disk_remove", "id" => id}, state) do
    reply =
      case state do
        %{mode: {:home_refused, code}} -> %{type: "error", id: id, code: code}
        %{kept_root: nil} -> %{type: "error", id: id, code: "unavailable"}
        %{mode: :disk_removing} -> %{type: "disk", id: id, state: "removing"}
        _kept -> %{type: "disk", id: id, state: "removed"}
      end

    send(self(), {:send, reply})
    state
  end

  defp handle_request(
         %{"type" => "home_" <> _, "id" => id},
         %{mode: {:home_refused, code}} = state
       ) do
    send(self(), {:send, %{type: "error", id: id, code: code}})
    state
  end

  defp handle_request(%{"type" => "packs_" <> _, "id" => id}, %{kept_root: nil} = state) do
    send(self(), {:send, %{type: "error", id: id, code: "unavailable"}})
    state
  end

  defp handle_request(%{"type" => "packs_hold", "id" => id} = request, state) do
    held? = MapSet.member?(state.packs, {request["athanor"], request["digest"]})
    send(self(), {:send, %{type: "packs", id: id, state: if(held?, do: "held", else: "missing")}})
    state
  end

  defp handle_request(%{"type" => "packs_put", "id" => id} = request, state) do
    key = {request["athanor"], request["digest"], request["lifetime"]}
    next = if request["seq"] == 0, do: 0, else: Map.get(state.puts, key)

    under_way? =
      Enum.any?(Map.keys(state.puts), fn {athanor, _d, _l} = other ->
        other != key and athanor == request["athanor"]
      end)

    cond do
      request["seq"] == 0 and under_way? ->
        send(self(), {:send, %{type: "error", id: id, code: "packs_busy"}})
        state

      next != request["seq"] ->
        send(self(), {:send, %{type: "error", id: id, code: "packs_refused"}})
        %{state | puts: Map.delete(state.puts, key)}

      request["last"] ->
        send(self(), {:send, %{type: "packs", id: id, state: "held"}})

        %{
          state
          | puts: Map.delete(state.puts, key),
            packs: MapSet.put(state.packs, {request["athanor"], request["digest"]})
        }

      true ->
        send(self(), {:send, %{type: "packs", id: id, state: "taken"}})
        %{state | puts: Map.put(state.puts, key, next + 1)}
    end
  end

  defp handle_request(%{"type" => "home_" <> _, "id" => id}, %{kept_root: nil} = state) do
    send(self(), {:send, %{type: "error", id: id, code: "unavailable"}})
    state
  end

  defp handle_request(
         %{"type" => "home_make"} = request,
         %{mode: {:home_make_held, test}} = state
       ) do
    send(test, {:home_make_held, request})
    state
  end

  defp handle_request(%{"type" => "home_list", "id" => id} = request, state) do
    ids =
      state.kept_root
      |> File.ls!()
      |> Enum.filter(&(Prima.KeeperProtocol.home_id?(&1) and home_owner(state, &1) != nil))
      |> Enum.sort()
      |> Enum.filter(&(&1 > Map.get(request, "after", "")))

    {page, rest} = Enum.split(ids, @home_page)
    reply = %{type: "homes", id: id, ids: page}
    reply = if rest == [], do: reply, else: Map.put(reply, :next, List.last(page))
    send(self(), {:send, reply})
    state
  end

  defp handle_request(%{"type" => type, "id" => id, "home" => home}, state)
       when type in ~w(home_make home_measure home_reset home_retire) do
    path = Path.join(state.kept_root, home)

    reply =
      case {type, home_owner(state, home)} do
        {"home_make", nil} ->
          %{type: "home_made", id: id, uid: make_home(path)}

        {"home_make", uid} ->
          %{type: "home_made", id: id, uid: uid}

        {"home_measure", nil} ->
          %{type: "error", id: id, code: "home_absent"}

        {"home_measure", _uid} ->
          %{type: "home_measured", id: id, bytes: measured(path)}

        {_change, nil} ->
          %{type: "home_retired", id: id}

        {"home_retire", _uid} ->
          File.rm_rf!(path)
          %{type: "home_retired", id: id}

        {"home_reset", _uid} ->
          File.rm_rf!(path)
          %{type: "home_made", id: id, uid: make_home(path)}
      end

    send(self(), {:send, reply})
    state
  end

  defp handle_request(%{"type" => "measure"}, %{mode: :measure_held} = state), do: state

  # A place a spawn named has a reading in the `{:measured, reading}` mode;
  # any other is unmeasured.
  defp handle_request(%{"type" => "measure", "id" => id, "place" => place}, state) do
    reply =
      case {state.mode, state.places} do
        {{:measured, reading}, %{^place => %{spawn: spawn, whose: whose}}} when spawn != nil ->
          %{type: "measured", id: id} |> Map.merge(whose) |> Map.merge(reading)

        _unmeasured ->
          %{type: "error", id: id, code: "unmeasured"}
      end

    send(self(), {:send, reply})
    state
  end

  defp handle_request(%{"type" => "pool", "id" => id}, %{mode: :pool_refused} = state) do
    send(self(), {:send, %{type: "error", id: id, code: "unknown_pool"}})
    state
  end

  defp handle_request(%{"type" => "pool", "id" => id, "pool" => pool}, state) do
    send(
      self(),
      {:send, %{type: "pool", id: id, pool: pool, size: 4, free: 3, quarantined: 0}}
    )

    state
  end

  defp handle_request(
         %{"type" => "signal", "spawn_id" => spawn_id, "sig" => "SIG" <> sig},
         state
       ),
       do: signal(state, spawn_id, sig)

  defp handle_request(
         %{"type" => "release", "spawn_id" => spawn_id, "grace_ms" => grace_ms},
         state
       )
       when grace_ms > 0 do
    Process.send_after(self(), {:kill_after, spawn_id}, grace_ms)
    signal(state, spawn_id, "TERM")
  end

  defp handle_request(%{"type" => "release", "spawn_id" => spawn_id}, state),
    do: signal(state, spawn_id, "KILL")

  defp handle_request(_request, state), do: state

  defp spawn_in_place(%{"id" => id} = request, %{mode: mode} = state)
       when mode in [
              :capacity,
              :home_over_cap,
              :hosts_unresolved,
              :guard_unavailable
            ] do
    send(self(), {:send, %{type: "error", id: id, code: Atom.to_string(mode)}})
    %{state | places: Map.delete(state.places, request["place"])}
  end

  defp spawn_in_place(%{"id" => id, "place" => place}, %{mode: {:exec_failed, test}} = state) do
    spawn_id = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    send(self(), {:send, %{type: "error", id: id, spawn_id: spawn_id, code: "exec_failed"}})
    send(test, {:exec_failed, spawn_id})
    %{state | places: Map.update!(state.places, place, &%{&1 | spawn: spawn_id})}
  end

  defp spawn_in_place(request, state) do
    spawn_id = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    send(
      self(),
      {:send, %{type: "spawned", id: request["id"], spawn_id: spawn_id, uid: 30_001, pid: 1}}
    )

    fake = self()
    mode = state.mode
    spawn(fn -> relay(fake, spawn_id, request, mode) end)
    place = request["place"]
    places = Map.update!(state.places, place, &%{&1 | spawn: spawn_id})
    %{state | spawns: Map.put(state.spawns, spawn_id, nil), places: places}
  end

  # Whose a place says it is, as a measured reply names it.
  defp whose(request), do: Map.take(request, ["kind", "athanor", "subject"])

  # A place given room: answered with its kind's bound, and held.
  defp placed(%{"id" => id, "kind" => kind} = request, state) do
    bytes = Prima.LocusPool.cap_bytes(Map.fetch!(Prima.LocusPool.kinds(), kind), @work_bytes)
    send(self(), {:send, %{type: "placed", id: id, memory_bytes: bytes}})
    %{state | places: Map.put(state.places, id, %{whose: whose(request), spawn: nil})}
  end

  # Why a spawn's kept home refuses it, or nil for a spawn it starts.
  defp kept_refusal(%{"home_mode" => "kept"}, %{kept_root: nil}), do: "unavailable"

  defp kept_refusal(%{"home_mode" => "kept", "home" => home}, state),
    do: if(home_owner(state, home), do: nil, else: "home_absent")

  defp kept_refusal(_request, _state), do: nil

  # A home's uid is its folder's owner; nil for no folder.
  defp home_owner(state, home) do
    case File.lstat(Path.join(state.kept_root, home)) do
      {:ok, %File.Stat{type: :directory, uid: uid}} -> uid
      _absent_or_other -> nil
    end
  end

  defp make_home(path) do
    File.mkdir_p!(path)
    File.chmod!(path, 0o700)
    File.lstat!(path).uid
  end

  defp measured(path) do
    path
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.map(&File.lstat!/1)
    |> Enum.filter(&(&1.type == :regular))
    |> Enum.map(& &1.size)
    |> Enum.sum()
  end

  # A spawn whose command has not yet started holds the signal until it
  # does, as cyfr-locus signals a spawn it has answered whether or not its
  # command runs yet; an unknown spawn takes none.
  defp signal(state, spawn_id, sig) do
    case Map.fetch(state.spawns, spawn_id) do
      {:ok, os_pid} when is_integer(os_pid) ->
        Locus.DirectLauncher.signal_group(os_pid, sig)
        state

      {:ok, nil} ->
        put_in(state.spawns[spawn_id], {:held, [sig]})

      {:ok, {:held, sigs}} ->
        put_in(state.spawns[spawn_id], {:held, [sig | sigs]})

      :error ->
        state
    end
  end

  # A relay's directory is removed however the relay ends: a client or
  # channel gone mid-spawn ends it before its last frames.
  defp relay(fake, spawn_id, request, mode) do
    dir = short_tmp_dir()

    try do
      relay(fake, spawn_id, request, mode, dir)
    after
      File.rm_rf!(dir)
    end
  end

  defp relay(fake, spawn_id, request, mode, dir) do
    conn = dial(request)

    case mode do
      {:exit, exited} -> exit_as(fake, spawn_id, conn, exited)
      {:exit_closed, exited} -> live(fake, spawn_id, request, conn, dir, exited)
      _mode -> live(fake, spawn_id, request, conn, dir, %{})
    end
  end

  defp dial(request) do
    {:ok, conn} =
      :gen_tcp.connect({:local, request["attach"]["path"]}, 0, [
        :binary,
        active: false,
        packet: :raw
      ])

    :ok = :gen_tcp.send(conn, frame(@stream_attach, request["attach"]["token"]))
    conn
  end

  defp exit_as(fake, spawn_id, conn, exited) do
    finish(conn, [frames(@stream_stderr, "the command's last words\n")])
    send(fake, {:send, Map.merge(%{type: "exited", spawn_id: spawn_id}, exited)})
    send(fake, {:send, %{type: "released", spawn_id: spawn_id}})
  end

  # The relay's last frames, then the end of both streams.
  defp finish(conn, frames) do
    :gen_tcp.send(conn, [frames, frame(@stream_stdout, ""), frame(@stream_stderr, "")])
    :gen_tcp.close(conn)
  end

  # A long-lived spawn: stdin frames reach the command as they arrive, its
  # stdout and its stderr (through a fifo `cat` relays) go back apart as
  # it writes them, and its exit ends the relay.
  defp live(fake, spawn_id, request, conn, dir, reported) do
    log = Path.join(dir, "stderr")
    {_, 0} = System.cmd(@mkfifo, ["-m", "600", log], env: Locus.Test.ProcessFamily.no_env())
    env = Enum.map(request["env"], fn {k, v} -> "#{k}=#{v}" end)

    port =
      Port.open({:spawn_executable, "/usr/bin/env"}, [
        :binary,
        :stream,
        :exit_status,
        :use_stdio,
        cd: dir,
        args:
          ["-i", "HOME=#{dir}", "PATH=#{System.get_env("PATH")}" | env] ++
            ["/bin/sh", "-c", ~s(exec "$@" 2>"$0"), log] ++ request["argv"]
      ])

    relay = Port.open({:spawn_executable, "/bin/cat"}, [:binary, :stream, :eof, args: [log]])

    # A command that has already exited has closed its port, which then
    # names no pid.
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    send(fake, {:running, spawn_id, os_pid})

    pump = self()
    reader = spawn_link(fn -> read_frames(conn, pump) end)
    status = pump_live(port, relay, conn)
    Process.unlink(reader)
    Process.exit(reader, :kill)

    # What is left of the group goes, and the stderr relay drains.
    Locus.DirectLauncher.signal_group(os_pid, "KILL")
    System.cmd("/bin/sh", ["-c", ~s(exec 3<>"$0"), log], env: Locus.Test.ProcessFamily.no_env())
    drain_relay(relay, conn)

    :gen_tcp.send(conn, [frame(@stream_stdout, ""), frame(@stream_stderr, "")])
    :gen_tcp.close(conn)

    exited =
      if status > 128,
        do: %{code: nil, signal: signal_name(status - 128)},
        else: %{code: status, signal: nil}

    report = Map.merge(%{type: "exited", spawn_id: spawn_id, memory: nil}, exited)
    send(fake, {:send, Map.merge(report, reported)})

    send(fake, {:send, %{type: "released", spawn_id: spawn_id}})
  end

  defp signal_name(9), do: "SIGKILL"
  defp signal_name(15), do: "SIGTERM"
  defp signal_name(2), do: "SIGINT"
  defp signal_name(n), do: "SIG#{n}"

  defp read_frames(conn, pump) do
    with {:ok, <<stream, length::32>>} <- :gen_tcp.recv(conn, 5),
         {:ok, payload} <- if(length == 0, do: {:ok, ""}, else: :gen_tcp.recv(conn, length)) do
      send(pump, {:frame, stream, payload})
      read_frames(conn, pump)
    end
  end

  defp pump_live(port, relay, conn) do
    receive do
      {:frame, @stream_stdin, ""} ->
        pump_live(port, relay, conn)

      {:frame, @stream_stdin, payload} ->
        Port.command(port, payload)
        pump_live(port, relay, conn)

      {^port, {:data, data}} ->
        :gen_tcp.send(conn, frames(@stream_stdout, data))
        pump_live(port, relay, conn)

      {^relay, {:data, data}} ->
        :gen_tcp.send(conn, frames(@stream_stderr, data))
        pump_live(port, relay, conn)

      {^port, {:exit_status, status}} ->
        status
    end
  end

  defp drain_relay(relay, conn) do
    receive do
      {^relay, {:data, data}} ->
        :gen_tcp.send(conn, frames(@stream_stderr, data))
        drain_relay(relay, conn)

      {^relay, :eof} ->
        :ok
    after
      1_000 -> :ok
    end
  end

  defp frames(stream, <<chunk::binary-size(65_536), rest::binary>>),
    do: [frame(stream, chunk) | frames(stream, rest)]

  defp frames(_stream, <<>>), do: []
  defp frames(stream, chunk), do: [frame(stream, chunk)]

  defp frame(stream, payload), do: [<<stream, byte_size(payload)::32>>, payload]
end
