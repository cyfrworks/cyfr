# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ScriptedBackends do
  @moduledoc """
  A Locus backends service whose programs answer from a script instead of
  running, as `Cyfr.Test.ScriptedBuilder` stands in for a builds service.
  Test-only; its users are `async: false`, since the box it answers is one
  named process.

  Everything but the programs is the wire's (`Prima.LocusBackends`). It is
  served by an HTTP listener of its own on a loopback port (`url`), at the
  wire's `control`, `session` and `close` routes; `down/1` and `up/1` stop
  and start it on the same port. A stop, `down/1`'s or the test's end,
  ends at once every request the listener still serves, one `hold/2`
  holds or a recv waiting out its `max_wait_ms`, as a service that goes
  down ends its connections. A control message's `x-cyfr-auth` header is verified
  under the control key, its lifetime and its `(generation, seq)` against the
  high-water mark, and its body read strictly (`read_control/1`); a session
  message's header is verified under the key of the owner it names, its
  lifetime and owner version against what runs, and its body read strictly
  (`read_session/1`). An owner holds a lease, set by its `sync` and
  extended by each `renew`; once it has run out the owner is lapsed, as
  Locus lapses one (`Prima.LocusBackends`' text): its sessions end, and it
  stays routed, its session messages and a sync at its version refused
  `lapsed`, a renewal answering it unknown and a status naming it
  `draining`, until a sync at another version, a release, a reconcile that
  does not keep it or its disk's removal retires it. A sync follows the
  wire's ordered rules, lapsed or not: below the routed version it is
  `stale_epoch`, at it defining other programs `conflict`, at it while
  the owner is lapsed `lapsed`. A sync at another version, a reconcile
  that keeps none and a disk's removal end the sessions of the owners
  they retire, and a release and a reconcile answer each one they retired.
  An open answers the session running for its lifetime, waits while
  another lifetime's runs under its key, and is refused `lifetime_over`
  for a lifetime closed, ended or of another boot than the one it runs.
  A close is verified alike but asks for no owner: it ends the one
  lifetime it names, opened or not, and is answered `closed`, since a
  scripted session's place is back as soon as it ends; it is reported,
  held and refused as a session message of type `close`, with the
  `session` its lifetime opened beside its members, where one was.
  `set(fake, :places_held, true)` holds the place of every session that
  ended or ends, as Locus's role does while the keeper's release of it is
  still being written: a release drops the owner's route at once, and a
  status names it no more, while its sessions' places stay held. A close
  of a lifetime whose session took one then ends the lifetime all the
  same and is refused `unavailable` at once, as the role refuses it at
  its bound; set false, every place is back, and the same close sent
  again is answered `closed`. Every answer carries `x-cyfr-boot`, and every refusal
  is `encode_refusal/1` at its code's status. Each accepted control message
  is reported to the test as `{:control, type, message, fields}`, the
  message as its JSON; each session message as `{:session, type, message,
  fields}`; and each JSON-RPC request a `send` carries as
  `{:invoke, method, fields}`.

  Each session is a scripted MCP program, answering as a server over stdio
  does: `initialize`, declaring what the test sets for its server with
  `set(fake, :offers, %{server_id => offers})` (`["tools"]` unless set;
  `"resources"` and `"prompts"` beside it), `tools/list` (the tools the
  test sets for its server with `tools(fake, server_id, names)`: `search`
  unless set), paged one tool a page under `nextCursor` unless
  `set(fake, :page_size, n)`, `tools/call` (`found`, or the answer the
  test sets for its server with `set(fake, :calls, %{server_id => {:ok,
  result} | {:error, error}})`, the test then told `{:called, name,
  arguments}`) and `ping`; for a
  server offering them, `resources/list` (`file:///readme`),
  `resources/templates/list` (`file:///{path}`), `resources/read` of any
  uri (`read <uri>`), `prompts/list` (`greet`, taking `who`) and
  `prompts/get` (`<name> <who>`); a cursor it never issued, a call of a
  tool it does not list and any other method are answered with a
  JSON-RPC error.
  Each answer is a line in its buffer that `recv` reads past `after`,
  waiting up to its `max_wait_ms`; a method the test sets `:silent` is
  never answered. A `terminal` session runs no script: it takes `input`
  and `resize` (the test told of each, as of every message), and `output`
  reads the chunks `write/3` puts in its buffer, each line with a carriage
  return and a newline as a terminal ends it, and those `write_raw/3`
  puts as a program wrote them. `set(fake, :terminal, pid)` hands each
  terminal session's start to `pid` as `{:terminal_opened, fake,
  session}` and each input as `{:terminal_input, fake, session, bytes}`,
  in the order they arrive, so a scripted program answers on its
  terminal (`Cyfr.Test.ScriptedDriver`). A message of the other mode
  is refused `bad_request`. A session the script ends
  (`end_sessions/2`, a reset or retire of its home, or an idle period set
  with `set(fake, :idle_ms, ms)`: no `send` and no `recv` arriving within
  it, a waiting recv counting at its arrival alone) answers `running:
  false`, and the next lifetime of its key starts it afresh (`resumed:
  false`). A session's key is Locus's: its program, home, key and mode.

  `set(fake, :reset_send, true)` resets the connection of the next `send`
  once it has arrived, before any answer, and `set(fake, :lose_close,
  true)` that of the next close once it was carried out, so its answer is
  lost. `set(fake, :dropped, n)` makes
  the next answer that carries lines say `n` were lost before them. `hold/2` holds a control or a
  session message of its type, and `"opened"` holds an open's answer
  once its session stands.

  A `homes` message answers the kept homes the script holds, each with the
  athanor that holds it (`homes`, a map of home id to athanor: each an open
  names, under the athanor of the first open to name it, until its retire;
  `set(fake, :homes, %{id => athanor})`). As Locus does, a `home` message
  naming a home another athanor holds is refused `conflict`, changing
  nothing.
  A `remove_disk` ends every session of the athanor's owners, as Locus
  does first, and answers `state` `removed`, or what
  `set(fake, :disk, "removing")` names.

  The person's packs are held as the keeper holds them, one generation
  for each set digest of each athanor (`generations/2`). A `packs_hold`
  of a lifetime whose session runs answers `held` naming the digest that
  session's open named, whatever it asks; one of a lifetime spent (a
  session started or a close carried out) or of another boot is refused
  `lifetime_over`; any other answers `held` naming its digest when the
  athanor's generation of it is held, and `missing` otherwise. A
  `packs_put` of a lifetime spent or of another boot is refused
  `lifetime_over`; any other's parts are collected by athanor,
  digest and lifetime, each answered `taken`; at its `last` the stream is
  read with `:erl_tar`, as another reader than CYFR's own writer: its
  first entry the manifest `.cyfr-packs.json`, then exactly the regular
  files it names, each by size, SHA-256 and executable bit, which makes
  the generation held and is answered `held` naming its digest. A part
  out of order, or a stream that does not read so, is refused
  `packs_refused` and drops the put; a first part while another put of
  its athanor is collected is refused `packs_busy`, as the keeper's. With
  `set(fake, :put_idle_ms, ms)` a put no part reached for `ms` is dropped,
  as the keeper drops one its idle bound after its last part. A hold, a put or an open naming
  `packs` for a program its sync did not mark `packs` is refused
  `bad_request`; an open's `packs` is kept on its session.

  A status reports `stderr_bytes` of stderr per program (none unless set),
  as its tail for a scratch program and as its length for a kept one: the script does not bound its answers, so a test can see what the
  box makes of an unbounded one. `answer_version` is the protocol version
  its answers name (the wire's unless set).
  """

  import Plug.Conn

  require ExUnit.Assertions

  alias Prima.LocusBackends

  @doc "Start the service for the calling test, reporting to `test` and keyed by `root`."
  def start(test, root) do
    agent =
      ExUnit.Callbacks.start_supervised!(
        {Agent,
         fn ->
           %{
             test: test,
             root: root,
             boot: "bb_first",
             hwm: {0, 0},
             owners: %{},
             leases: %{},
             lapsed: MapSet.new(),
             programs: %{},
             sessions: %{},
             spent: MapSet.new(),
             closed: MapSet.new(),
             tools: %{},
             offers: %{},
             hold: [],
             pool: 32,
             stderr_bytes: 0,
             homes: %{},
             idle_ms: nil,
             silent: [],
             answer_version: LocusBackends.version(),
             refuse: %{},
             refuse_always: %{},
             reset_send: false,
             lose_close: false,
             places_held: false,
             packs: %{},
             puts: %{},
             put_idle_ms: nil,
             put_touched: %{}
           }
         end},
        id: :scripted_backends
      )

    port = listen(agent, 0)
    %{agent: agent, port: port, url: "http://127.0.0.1:#{port}"}
  end

  # A plain listener, not `Cyfr.Test.HTTPStub`: a request whose client goes away mid-way
  # (a reader the server kills while its recv waits, as it may) ends with
  # its connection, and no end-of-test check counts it as a failure. Its
  # handlers trap exits, so a stop would wait up to 15 s on each request
  # still served; `shutdown_timeout: 0` ends them at once.
  @listener :scripted_backends_listener

  defp listen(agent, port) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {__MODULE__.Router, agent},
           scheme: :http,
           ip: {127, 0, 0, 1},
           port: port,
           startup_log: false,
           thousand_island_options: [shutdown_timeout: 0]},
          id: @listener
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end

  @doc "Stop the service's listener: every request is refused at connect, as a service that is down."
  def down(%{}), do: ExUnit.Callbacks.stop_supervised!(@listener)

  @doc "Start the service's listener again on its port."
  def up(%{agent: agent, port: port}) do
    ^port = listen(agent, port)
    :ok
  end

  defmodule Router do
    @moduledoc false
    import Plug.Conn

    def init(agent), do: agent

    def call(%{method: "POST", request_path: path} = conn, agent) do
      cond do
        path == LocusBackends.route(:control) ->
          serve(conn, &Cyfr.Test.ScriptedBackends.control_request(&1, agent))

        path == LocusBackends.route(:session) ->
          serve(conn, &Cyfr.Test.ScriptedBackends.session_request(&1, agent))

        path == LocusBackends.route(:close) ->
          serve(conn, &Cyfr.Test.ScriptedBackends.close_request(&1, agent))

        true ->
          send_resp(conn, 404, "")
      end
    end

    def call(conn, _agent), do: send_resp(conn, 404, "")

    # A store the test already stopped answers a late request 503.
    defp serve(conn, handler) do
      handler.(conn)
    catch
      :exit, _reason -> send_resp(conn, 503, "")
    end
  end

  @doc false
  def control_request(conn, agent), do: control(conn, agent)

  @doc false
  def session_request(conn, agent), do: session(conn, agent)

  @doc false
  def close_request(conn, agent), do: close(conn, agent)

  @doc "A new lifetime: every owner and session forgotten and the high-water mark reset, as a restarted service."
  def restart(%{agent: agent}, boot),
    do:
      Agent.update(
        agent,
        &%{
          &1
          | boot: boot,
            hwm: {0, 0},
            owners: %{},
            leases: %{},
            lapsed: MapSet.new(),
            sessions: %{},
            spent: MapSet.new()
        }
      )

  @doc """
  Refuse the next message of `what` — a control type, a session type, or a
  JSON-RPC method a `send` carries — with `code`, at its status unless
  `status` names another. `{"capacity", held}` refuses it as Locus refuses
  a session its pool found no room for, carrying `held`
  (`Prima.LocusPool.t:held/0`).
  """
  def refuse_once(fake, what, code, status \\ nil)

  def refuse_once(%{agent: agent}, what, {"capacity", held}, nil) do
    Agent.update(agent, &put_in(&1, [:refuse, what], {{:capacity, held}, 409}))
  end

  def refuse_once(%{agent: agent}, what, code, status) do
    status = status || LocusBackends.status(String.to_existing_atom(code))
    Agent.update(agent, &put_in(&1, [:refuse, what], {code, status}))
  end

  @doc "Refuse every message of `what` with `code`, as `refuse_once/4` refuses the next."
  def refuse_always(%{agent: agent}, what, code) do
    status = LocusBackends.status(String.to_existing_atom(code))
    Agent.update(agent, &put_in(&1, [:refuse_always, what], {code, status}))
  end

  def set(%{agent: agent}, key, value), do: Agent.update(agent, &Map.put(&1, key, value))

  @doc "Drop every put of `athanor` being collected, as a put that failed: its next part is out of order."
  def drop_puts(%{agent: agent}, athanor),
    do:
      Agent.update(agent, fn st ->
        %{st | puts: Map.reject(st.puts, fn {{a, _d, _l}, _parts} -> a == athanor end)}
      end)

  @doc """
  End every session of `server`'s owner, as an idle period or a crash
  would; with `exit_code`, as its process exiting with that status, which
  a `recv` of it answers.
  """
  def end_sessions(%{agent: agent}, server, exit_code \\ nil) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if elem(s.owner, 1) == server,
            do: {id, %{s | running: false, exit_code: exit_code}},
            else: {id, s}
        end)

      %{st | sessions: sessions}
    end)
  end

  @doc """
  End every terminal of `server`'s owner, as its program ending of itself,
  with `exit_code` where it is given, and leave what its driver is asked
  running.
  """
  def end_terminals(%{agent: agent}, server, exit_code \\ nil) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          ends? = elem(s.owner, 1) == server and s.mode != :run
          {id, if(ends?, do: %{s | running: false, exit_code: exit_code}, else: s)}
        end)

      %{st | sessions: sessions}
    end)
  end

  @doc """
  Ask every session of `server`'s owner for its place, as the service does
  for other work: one whose last send said that its program waits is let go,
  and every later send to it is refused, with nothing written.
  """
  def give_way(%{agent: agent}, server) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          {id, if(elem(s.owner, 1) == server and s.rests, do: %{s | leaving: true}, else: s)}
        end)

      %{st | sessions: sessions}
    end)
  end

  @doc """
  End every session of `server`'s owner as memory would, by `cause`
  (`:cap`, `:machine` or `:either`): every later answer of each says it
  ended and carries `ended_by`, as the service's does.
  """
  def end_sessions_for_memory(%{agent: agent}, server, cause)
      when cause in [:cap, :machine, :either] do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if elem(s.owner, 1) == server,
            do: {id, %{s | running: false, exit_code: nil, ended_by: cause}},
            else: {id, s}
        end)

      %{st | sessions: sessions}
    end)
  end

  @doc """
  Put `bytes` into the running terminal session `session`'s output as its
  program wrote them, in chunks of at most the wire's
  `Prima.LocusBackends.max_chunk_bytes/0`, as the service buffers them.
  """
  def write_raw(%{agent: agent}, session, bytes) when is_binary(bytes) do
    Agent.update(agent, fn st ->
      case st.sessions[session] do
        %{running: true} = s ->
          s = Enum.reduce(raw_chunks(bytes), s, &emit(&2, {:raw, &1}))
          %{st | sessions: Map.put(st.sessions, session, s)}

        _ended_or_gone ->
          st
      end
    end)
  end

  @doc "End the terminal session `session` as its program exiting by itself, with status 0."
  def exited(%{agent: agent}, session) do
    Agent.update(agent, fn st ->
      case st.sessions[session] do
        %{} = s -> put_in(st.sessions[session], %{s | running: false, exit_code: 0})
        nil -> st
      end
    end)
  end

  defp raw_chunks(bytes) do
    max = LocusBackends.max_chunk_bytes()

    if byte_size(bytes) <= max,
      do: [bytes],
      else: [
        binary_part(bytes, 0, max) | raw_chunks(binary_part(bytes, max, byte_size(bytes) - max))
      ]
  end

  @doc """
  The service's sweep: every owner whose lease has run out lapses, its
  sessions ended, with no message of any client's to find it.
  """
  def lapse(%{agent: agent}), do: lapse_expired(agent)

  @doc """
  Runs every owner's lease out now, as a service finds them whose box let
  its renewals lapse (a machine that slept): the next message lapses them.
  """
  def expire(%{agent: agent}) do
    now = now()
    Agent.update(agent, &%{&1 | leases: Map.new(&1.leases, fn {key, _until} -> {key, now} end)})
  end

  @doc "Whether the service carried out a close of the box's `lifetime`, a refused one being none."
  def closed?(%{agent: agent}, lifetime) do
    named = %{
      owner: {lifetime.athanor, lifetime.server},
      version: {lifetime.generation, lifetime.epoch},
      key: {lifetime.program, lifetime.home_id, lifetime.key, lifetime.mode},
      lifetime: lifetime.id
    }

    Agent.get(agent, &MapSet.member?(&1.closed, named))
  end

  @doc "The sessions of `server`'s owner, by id."
  def sessions(%{agent: agent}, server) do
    Agent.get(agent, fn st ->
      for {id, s} <- st.sessions, elem(s.owner, 1) == server, into: %{}, do: {id, s}
    end)
  end

  @doc """
  The packs' generations held for `athanor`, by set digest: each its
  manifest's lines (`path`, `size`, `sha256`, `executable`, as the JSON
  says them) and its files' bytes by path.
  """
  def generations(%{agent: agent}, athanor),
    do: Agent.get(agent, &Map.get(&1.packs, athanor, %{}))

  @doc "The kept homes the script holds, each id with the athanor that holds it."
  def homes(%{agent: agent}), do: Agent.get(agent, & &1.homes)

  @doc "Write `line` into every running session of `server`, as its program would."
  def write(fake, server, line), do: write_lines(fake, server, [line])

  @doc "A driver's hello, as the driver of `row` says it once its session stands."
  @spec hello(map()) :: map()
  def hello(row),
    do: %{
      "t" => "hello",
      "v" => Opus.Brain.Wire.version(),
      "driver" => Arca.ProgramStorage.driver(row),
      "boot" => "b#{System.unique_integer([:positive])}"
    }

  @doc """
  The next command of `type` a page's driver was sent, decoded, with the
  session it was sent in; the test process reads it from its mailbox.
  """
  @spec sent!(String.t()) :: {String.t(), map()}
  def sent!(type) do
    ExUnit.Assertions.assert_receive(
      {:session, "send", %{"lines" => [line], "session" => session}, _fields},
      5_000
    )

    case Jason.decode!(line) do
      %{"t" => ^type} = command -> {session, command}
      _other -> sent!(type)
    end
  end

  @doc """
  Sets what is known of how `row`'s program stands, as its last status left
  it (`t:Opus.Brain.standing/0`): `known` over a program there, whose driver
  runs its updater.
  """
  @spec stands!(Sanctum.Context.t() | Prima.Actor.t(), map(), Enumerable.t()) :: :ok
  def stands!(%Sanctum.Context{} = ctx, row, known),
    do: stands!(Sanctum.Context.actor(ctx), row, known)

  def stands!(%Prima.Actor{} = actor, row, known) do
    there = %{
      program: :available,
      version: "1.0.0",
      account: nil,
      plan: nil,
      connections: [],
      unanswered: nil,
      login: nil,
      moved: false
    }

    known = Map.new(known)
    offers = for step <- offers(known[:program] || :available), do: String.to_existing_atom(step)
    known = there |> Map.put(:offers, offers) |> Map.merge(known)
    key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :standing)
    :ok = Arca.Cache.put(key, known, :timer.hours(1))
  end

  @doc """
  A driver's answer to the `status` whose id is `id`: a program there, at
  1.0.0, signed in, with `says` over it; a nil member is left out.
  """
  @spec status(String.t(), map()) :: map()
  def status(id, says \\ %{}) do
    %{
      "t" => "status",
      "id" => id,
      "program" => "available",
      "version" => "1.0.0",
      "account" => "signed_in",
      "offers" => offers(says["program"] || "available")
    }
    |> Map.merge(says)
    |> Map.reject(fn {_member, value} -> value == nil end)
  end

  # What a driver does with a program that stands so.
  defp offers(program) do
    case to_string(program) do
      program when program in ["available", "outdated"] -> ["update"]
      "missing" -> ["install"]
      _blocked_or_unknown -> []
    end
  end

  @doc """
  Plays the driver of `row` for every process a page opens in its folder
  until `shown` holds: its hello once each session stands, then for each
  command the answer `answers` gives by the command's `t`. A command it
  has no answer for, or whose answer is nil, is put back in the test
  process's mailbox for a later step's.
  """
  @spec drives!(map(), map(), (-> boolean()), %{String.t() => (map() -> map() | nil)}) :: :ok
  def drives!(fake, row, shown, answers),
    do: drives!(fake, row, shown, answers, System.monotonic_time(:millisecond) + 10_000, [])

  defp drives!(fake, row, shown, answers, deadline, kept) do
    cond do
      shown.() ->
        kept |> Enum.reverse() |> Enum.each(&send(self(), &1))

      System.monotonic_time(:millisecond) > deadline ->
        ExUnit.Assertions.flunk("the page did not show what its program's driver said")

      true ->
        kept =
          receive do
            {:session, "recv", %{"after" => 0, "session" => session}, _fields} ->
              if match?(%{^session => %{running: true}}, sessions(fake, row.id)),
                do: write_session(fake, session, Jason.encode!(hello(row)))

              kept

            {:session, "send", %{"lines" => [line], "session" => session}, _fields} = sent ->
              command = Jason.decode!(line)
              answer = answers[command["t"]]

              case answer && answer.(command) do
                nil ->
                  [sent | kept]

                said ->
                  write_session(fake, session, Jason.encode!(said))
                  kept
              end
          after
            100 -> kept
          end

        drives!(fake, row, shown, answers, deadline, kept)
    end
  end

  @doc """
  The program `row` taken off and another made under its name, Cursor's, with
  the notice each open page hears of it, as the operations give it.
  """
  @spec replaced!(Prima.Actor.t(), map()) :: map()
  def replaced!(actor, row) do
    {:ok, _gone} = Arca.ProgramStorage.delete(actor, row.name, %{id: row.id, epoch: row.epoch})
    made = %{cap: 0, name: row.name, talk: "brain", home: "kept", env: %{}}
    made = Map.put(made, :command, "cyfr-cursor cursor-agent")
    {:ok, new} = Arca.ProgramStorage.insert(actor, made)
    notice = Cyfr.Bus.ProgramRows.new(actor, :changed)
    :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.program_rows(actor), notice)
    new
  end

  @logins Path.expand("../../../../tests/fixtures/program_logins.json", __DIR__)
  @external_resource @logins
  @login_screens @logins
                 |> File.read!()
                 |> Jason.decode!()
                 |> Map.fetch!("logins")
                 |> Map.new(&{&1["program"], &1["writes"]})

  @doc "What the program brain `name`'s own login writes on a terminal (`tests/fixtures/program_logins.json`)."
  def login_screen(name), do: Map.fetch!(@login_screens, name)

  @doc """
  What the driver of the program brain `name` says of an account signed in
  with that login, as a `status` answer's members, and the words the window's
  step then says: Codex alone names a plan, and OpenCode and Cursor cannot
  say that they are signed in.
  """
  def signed_in_as("openai-codex"),
    do: {%{"account" => "signed_in", "plan" => "plus"}, "Signed in · plus"}

  def signed_in_as("opencode"), do: {%{"account" => "unknown"}, "No sign-in needed"}
  def signed_in_as("cursor"), do: {%{"account" => "unknown"}, "Cannot tell"}
  def signed_in_as(_claude_or_antigravity), do: {%{"account" => "signed_in"}, "Signed in"}

  @doc """
  Write `line` into the running session `session` alone, as its program
  would: a row's sessions running side by side each read only their own.
  """
  def write_session(%{agent: agent}, session, line) do
    Agent.update(agent, fn st ->
      case st.sessions[session] do
        %{running: true} = s -> %{st | sessions: Map.put(st.sessions, session, emit(s, line))}
        _ended_or_gone -> st
      end
    end)
  end

  @doc "Write several lines in one update, so a pending recv can only see them together."
  def write_lines(%{agent: agent}, server, lines) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if elem(s.owner, 1) == server and s.running,
            do: {id, Enum.reduce(lines, s, fn line, session -> emit(session, line) end)},
            else: {id, s}
        end)

      %{st | sessions: sessions}
    end)
  end

  @doc """
  Write `line` into every running session of `server` and end each with
  `exit_code` in one step, as a program that prints and exits: no `recv`
  is answered the line without the exit.
  """
  def write_and_exit(%{agent: agent}, server, line, exit_code) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if elem(s.owner, 1) == server and s.running,
            do: {id, %{emit(s, line) | running: false, exit_code: exit_code}},
            else: {id, s}
        end)

      %{st | sessions: sessions}
    end)
  end

  defmodule Teardown do
    @moduledoc false
    use GenServer

    def start_link(stop), do: GenServer.start_link(__MODULE__, stop)

    @impl true
    def init(stop) do
      Process.flag(:trap_exit, true)
      {:ok, stop}
    end

    @impl true
    def terminate(_reason, stop), do: stop.()
  end

  @doc """
  The local box of the programs controller (`Opus.Programs.Box`) under the
  calling test, started with `opts`, and stopped when the test ends as the
  application stops it: after the server processes and sign-in relays,
  which release their owners through it as they stop, and only once it has
  nothing left to send.
  """
  def supervise_controller(opts) do
    opts = Keyword.merge(controller_defaults(), opts)
    controller = ExUnit.Callbacks.start_supervised!({Opus.Programs.Box, opts})
    ExUnit.Callbacks.start_supervised!({Teardown, &quiesce/0}, shutdown: 10_000)
    controller
  end

  @doc """
  The options a test's controller starts with unless it names its own: the
  local box, generation 1 and a host's state folder of the test's own,
  removed when the test ends.
  """
  def controller_defaults do
    host_state =
      Path.join(System.tmp_dir!(), "cyfr_box_host_#{System.unique_integer([:positive])}")

    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(host_state) end)

    [
      box: Opus.Programs.local(),
      name: Opus.Programs.via("local"),
      generation: 1,
      host_state: host_state
    ]
  end

  defp quiesce(deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    # The browser and brain holders close the sessions they hold through
    # the box as they stop, before the terminals go.
    for holders <- [Opus.Brain.Holders, Opus.Browser.Holders],
        Process.whereis(holders),
        {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(holders),
        do: DynamicSupervisor.terminate_child(holders, pid)

    for supervisor <- [Opus.Programs.Mcp.Supervisor, Opus.ToolServers.ServerSupervisor],
        {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor) do
      DynamicSupervisor.terminate_child(supervisor, pid)
    end

    for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(Opus.Programs.Relays) do
      DynamicSupervisor.terminate_child(Opus.Programs.Relays, pid)
    end

    state = :sys.get_state(Opus.Programs.via("local"))

    settled =
      state.owners == %{} and state.releases == %{} and state.claims == %{} and
        state.releasing == %{} and state.inflight == nil and state.beside == %{} and
        :queue.is_empty(state.urgent) and :queue.is_empty(state.queue)

    cond do
      settled ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        ExUnit.Assertions.flunk(
          "timed out waiting for the controller to run no owner, hold no claim and " <>
            "have nothing left to send"
        )

      true ->
        # sleep-ok: poll interval of quiesce's deadline-bounded wait for the controller to settle
        Process.sleep(10)
        quiesce(deadline)
    end
  end

  @doc """
  Have one holder of each owner `controller` (`Opus.Programs.Box`) holds
  ask for it again, as a holder does whose grant the service refused: the
  controller syncs that owner again under the same boot. The grant that
  sync answers is then handed to each holder as the controller hands the
  grant of a sync it started itself (`{Opus.Programs, :owner, grant}`).
  Run in the test, once the controller
  has nothing in flight or queued: the syncs it heard before are then
  dropped from its mailbox, so the next one it hears is this one.
  """
  def hold_again(controller) do
    idle(controller, System.monotonic_time(:millisecond) + 3_000)
    drop_syncs()

    for {{athanor, server_id}, entry} <- :sys.get_state(controller).owners,
        {holder, _ref} <- Enum.take(entry.holders, 1) do
      # The box keys an owner by the athanor it sends the service; a holder
      # names it by its local id.
      {:ok, {_cyfr, athanor_id}} = Prima.Instance.Wire.decode(athanor)

      owner = %{
        instance: entry.instance,
        athanor_id: athanor_id,
        server_id: server_id,
        epoch: entry.epoch
      }

      {:ok, grant} = GenServer.call(controller, {:hold, owner, holder}, 10_000)
      for {pid, _ref} <- entry.holders, do: send(pid, {Opus.Programs, :owner, grant})
    end

    :ok
  end

  defp idle(controller, deadline) do
    state = :sys.get_state(controller)

    cond do
      state.inflight == nil and :queue.is_empty(state.urgent) and :queue.is_empty(state.queue) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        ExUnit.Assertions.flunk("timed out waiting for the controller to have nothing to send")

      true ->
        # sleep-ok: poll interval of a deadline-bounded wait for the controller to settle
        Process.sleep(10)
        idle(controller, deadline)
    end
  end

  defp drop_syncs do
    receive do
      {:control, "sync", _message, _fields} -> drop_syncs()
    after
      0 -> :ok
    end
  end

  @doc "The tool names the program of `server` lists."
  def tools(%{agent: agent}, server, names),
    do: Agent.update(agent, &put_in(&1, [:tools, server], names))

  @doc """
  Hold the next message of `type` until the test sends `:go` to the pid it
  reports, or 5 s pass; `hold(fake, type, ms)` holds it up to `ms`, past a
  caller's own timeout. Each call holds one more message: three calls hold
  the next three. A held control message is answered under the boot that
  took it, as a service answers what it took before it restarted.
  """
  def hold(fake, type, ms \\ 5_000)

  def hold(%{agent: agent}, type, ms),
    do: Agent.update(agent, &%{&1 | hold: &1.hold ++ [{type, ms}]})

  # ————— control —————

  defp control(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    st = Agent.get(agent, & &1)
    header = get_req_header(conn, LocusBackends.auth_header())

    with [header] <- header,
         {:ok, fields} <-
           LocusBackends.verify(:control, st.root, header, body, System.os_time(:millisecond)) do
      case LocusBackends.read_control(body) do
        {:ok, %{type: type}} -> accepted(conn, agent, st, type, Jason.decode!(body), fields)
        {:error, error} -> refuse(conn, st, LocusBackends.refusal_for(error))
      end
    else
      _unauthenticated -> refuse(conn, st, :unauthorized)
    end
  end

  defp accepted(conn, agent, st, type, message, fields) do
    cond do
      fields.boot != if(type == :hello, do: "-", else: st.boot) ->
        refuse(conn, st, :stale_boot)

      {fields.generation, fields.seq} <= st.hwm ->
        refuse(conn, st, :stale_control)

      true ->
        Agent.update(agent, &%{&1 | hwm: {fields.generation, fields.seq}})
        lapse_expired(agent)
        send(st.test, {:control, message["type"], message, fields})
        # Its answer names the boot that took it, however long it is held.
        conn = assign(conn, :boot, st.boot)
        held(agent, message["type"])

        case pop_refusal(agent, message["type"]) do
          nil ->
            handle(conn, agent, message, fields)

          {code, status} ->
            answer(conn, st, status, %{"version" => LocusBackends.version(), "error" => code})
        end
    end
  end

  defp held(agent, type) do
    {held, st} =
      Agent.get_and_update(agent, fn st ->
        case Enum.find(st.hold, &match?({^type, _ms}, &1)) do
          nil -> {{nil, st}, st}
          held -> {{held, st}, %{st | hold: List.delete(st.hold, held)}}
        end
      end)

    case held do
      nil ->
        :ok

      {^type, ms} ->
        send(st.test, {:held, type, self()})

        receive do
          :go -> :ok
        after
          ms -> :ok
        end
    end
  end

  defp handle(conn, agent, %{"type" => "hello"}, _fields) do
    st = Agent.get(agent, & &1)

    control_answer(conn, st, %{
      "boot" => st.boot,
      "pool" => %{"size" => st.pool, "free" => st.pool}
    })
  end

  defp handle(conn, agent, %{"type" => "reconcile", "keep" => keep}, fields) do
    kept =
      for %{"athanor" => a, "server" => s, "e" => e} <- keep,
          do: {{a, s}, {fields.generation, e}}

    gone =
      Agent.get_and_update(agent, fn st ->
        {owners, gone} = Map.split_with(st.owners, fn owner -> owner in kept end)
        {gone, ended(retired(%{st | owners: owners}, Map.keys(gone)), Map.keys(gone))}
      end)

    released =
      for {{a, s}, {g, e}} <- gone,
          do: %{"athanor" => a, "server" => s, "g" => g, "e" => e}

    control_answer(conn, Agent.get(agent, & &1), %{"released" => released})
  end

  # The wire's ordered rules (`Prima.LocusBackends`, "Applying a control
  # message"), a lapsed owner's as any other's.
  defp handle(conn, agent, %{"type" => "sync"} = message, fields) do
    st = Agent.get(agent, & &1)
    %{"owner" => %{"athanor" => athanor, "server" => server}, "e" => e} = message
    key = {athanor, server}
    routed = Map.get(st.owners, key)
    version = {fields.generation, e}

    cond do
      routed != nil and version < routed ->
        refuse(conn, st, :stale_epoch)

      routed == version and definition(st.programs[key]) != definition(message["programs"]) ->
        refuse(conn, st, :conflict)

      routed == version and MapSet.member?(st.lapsed, key) ->
        refuse(conn, st, :lapsed)

      true ->
        sync(conn, agent, st, message, fields)
    end
  end

  defp handle(conn, agent, %{"type" => "renew", "owners" => owners} = message, fields),
    do: renew(conn, agent, owners, message, fields)

  defp handle(conn, agent, %{"type" => "release", "owners" => owners}, fields),
    do: release(conn, agent, owners, fields)

  defp handle(conn, agent, %{"type" => "status", "owners" => named}, _fields),
    do: status(conn, agent, named)

  # As Locus does, a reset or a retire ends every session of the home among
  # the athanor's owners first, and a home another athanor holds is refused.
  defp handle(
         conn,
         agent,
         %{"type" => "home", "op" => op, "athanor" => athanor, "home_id" => home_id},
         _fields
       ) do
    st = Agent.get(agent, & &1)

    if Map.get(st.homes, home_id, athanor) == athanor,
      do: change_home(conn, agent, op, athanor, home_id),
      else: refuse(conn, st, :conflict)
  end

  # A disk's removal retires its athanor's owners, as Locus does, lapsed or
  # not, and ends their sessions.
  defp handle(conn, agent, %{"type" => "remove_disk", "athanor" => athanor}, _fields) do
    Agent.update(agent, fn st ->
      gone = for {{a, _s} = key, _version} <- st.owners, a == athanor, do: key

      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if elem(s.owner, 0) == athanor, do: {id, %{s | running: false}}, else: {id, s}
        end)

      retired(%{st | sessions: sessions, owners: Map.drop(st.owners, gone)}, gone)
    end)

    st = Agent.get(agent, & &1)
    control_answer(conn, st, %{"athanor" => athanor, "state" => Map.get(st, :disk, "removed")})
  end

  defp handle(conn, agent, %{"type" => "homes"}, _fields) do
    st = Agent.get(agent, & &1)

    homes =
      for {id, athanor} <- Enum.sort(st.homes), do: %{"athanor" => athanor, "home_id" => id}

    control_answer(conn, st, %{"homes" => homes})
  end

  defp change_home(conn, agent, op, athanor, home_id) do
    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if s.home_id == home_id and elem(s.owner, 0) == athanor,
            do: {id, %{s | running: false}},
            else: {id, s}
        end)

      homes = if op == "retire", do: Map.delete(st.homes, home_id), else: st.homes
      %{st | sessions: sessions, homes: homes}
    end)

    st = Agent.get(agent, & &1)
    state = if op == "reset", do: "empty", else: "absent"
    control_answer(conn, st, %{"home_id" => home_id, "state" => state})
  end

  # Two syncs define the same programs when they name the same programs in
  # the same order, each with the same members, its `env_names` a set.
  defp definition(programs) do
    for program <- programs, do: Map.update(program, "env_names", [], &Enum.sort(Enum.uniq(&1)))
  end

  # A sync admitted: one at another version retires the owner it replaces,
  # lapsed or not, and ends its sessions.
  defp sync(conn, agent, st, message, fields) do
    %{"owner" => %{"athanor" => athanor, "server" => server}, "e" => e} = message
    owner = %{athanor: athanor, server: server, generation: fields.generation, epoch: e}

    {:ok, plaintext} =
      LocusBackends.open(LocusBackends.seal_key(st.root), owner, st.boot, message["sealed"])

    send(st.test, {:sealed_env, server, Jason.decode!(plaintext)})

    Agent.update(agent, fn st ->
      version = {fields.generation, e}
      held = Map.get(st.owners, {athanor, server}, version)

      st =
        if held == version,
          do: st,
          else: st |> ended([{athanor, server}]) |> retired([{athanor, server}])

      st
      |> put_in([:owners, {athanor, server}], version)
      |> put_in([:leases, {athanor, server}], now() + message["lease_ms"])
      |> put_in([:programs, {athanor, server}], message["programs"])
    end)

    programs = for p <- message["programs"], do: %{"name" => p["name"], "status" => "idle"}
    control_answer(conn, st, %{"status" => "running", "programs" => programs})
  end

  # An owner is renewed, as Locus renews one, only while it runs at exactly
  # the message's `(g, e)` and its lease has not run out; a renewal extends
  # the lease from now by the message's `lease_ms`. Any other is unknown,
  # a lapsed owner among them.
  defp renew(conn, agent, owners, message, fields) do
    now = now()

    {renewed, unknown} =
      Agent.get_and_update(agent, fn st ->
        {renewed, unknown} =
          Enum.split_with(owners, fn %{"athanor" => a, "server" => s, "e" => e} ->
            Map.get(st.owners, {a, s}) == {fields.generation, e} and
              not MapSet.member?(st.lapsed, {a, s}) and
              Map.get(st.leases, {a, s}, now) > now
          end)

        leases =
          Enum.reduce(renewed, st.leases, fn %{"athanor" => a, "server" => s}, leases ->
            Map.put(leases, {a, s}, now + message["lease_ms"])
          end)

        {{renewed, unknown}, %{st | leases: leases}}
      end)

    renewed = for owner <- renewed, do: Map.put(owner, "state", "running")
    control_answer(conn, Agent.get(agent, & &1), %{"renewed" => renewed, "unknown" => unknown})
  end

  # A release retires the owners it names at or above their version, a
  # lapsed one among them.
  defp release(conn, agent, owners, fields) do
    released =
      for %{"athanor" => a, "server" => s, "e" => e} <- owners,
          version = Agent.get(agent, &Map.get(&1.owners, {a, s})),
          version != nil and version <= {fields.generation, e},
          do: %{"athanor" => a, "server" => s, "g" => elem(version, 0), "e" => elem(version, 1)}

    gone = MapSet.new(released, &{&1["athanor"], &1["server"]})

    Agent.update(agent, fn st ->
      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if MapSet.member?(gone, s.owner), do: {id, %{s | running: false}}, else: {id, s}
        end)

      retired(
        %{st | owners: Map.drop(st.owners, MapSet.to_list(gone)), sessions: sessions},
        MapSet.to_list(gone)
      )
    end)

    control_answer(conn, Agent.get(agent, & &1), %{"released" => released})
  end

  # A status names each owner routed, a lapsed one `draining` with no lease
  # left.
  defp status(conn, agent, named) do
    st = Agent.get(agent, & &1)

    owners =
      for owner <- named,
          {g, e} <- List.wrap(Map.get(st.owners, {owner["athanor"], owner["server"]})) do
        key = {owner["athanor"], owner["server"]}

        programs =
          for p <- Map.get(st.programs, key, [%{"name" => "github", "home" => "scratch"}]) do
            running =
              Enum.count(st.sessions, fn {_id, s} ->
                s.owner == key and s.program == p["name"] and s.running
              end)

            %{
              "name" => p["name"],
              "status" => if(running > 0, do: "running", else: "idle"),
              "restarts" => Map.get(st, :restarts, 0),
              "home" => p["home"] || "scratch",
              "over_cap" => false,
              "sessions" => running
            }
            |> Map.merge(
              if p["home"] == "kept",
                do: %{"stderr_bytes" => st.stderr_bytes},
                else: %{"stderr_tail" => String.duplicate("x", st.stderr_bytes)}
            )
          end

        lapsed? = MapSet.member?(st.lapsed, key)

        Map.merge(owner, %{
          "g" => g,
          "e" => e,
          "state" => if(lapsed?, do: "draining", else: "running"),
          "lease_ms_left" => if(lapsed?, do: 0, else: 30_000),
          "programs" => programs
        })
      end

    control_answer(conn, st, %{"owners" => owners})
  end

  # A retired owner's sessions end, as Locus drains them.
  defp ended(st, owners) do
    sessions =
      Map.new(st.sessions, fn {id, s} ->
        if s.owner in owners, do: {id, %{s | running: false}}, else: {id, s}
      end)

    %{st | sessions: sessions}
  end

  # An owner whose lease ran out is lapsed: its sessions end, and it stays
  # routed and lapsed until something retires it (Prima.LocusBackends'
  # text). Done before each message is answered, so every answer finds it
  # lapsed from its lease's end.
  defp lapse_expired(agent) do
    now = now()

    Agent.update(agent, fn st ->
      case for {key, until} <- st.leases, until <= now, Map.has_key?(st.owners, key), do: key do
        [] ->
          st

        expired ->
          sessions =
            Map.new(st.sessions, fn {id, s} ->
              if s.owner in expired, do: {id, %{s | running: false}}, else: {id, s}
            end)

          %{
            st
            | leases: Map.drop(st.leases, expired),
              lapsed: MapSet.union(st.lapsed, MapSet.new(expired)),
              sessions: sessions
          }
      end
    end)
  end

  # The owners retired leave the lapsed and the leases with the owners.
  defp retired(st, owners) do
    %{
      st
      | lapsed: MapSet.difference(st.lapsed, MapSet.new(owners)),
        leases: Map.drop(st.leases, owners)
    }
  end

  # ————— sessions —————

  defp session(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    lapse_expired(agent)
    st = Agent.get(agent, & &1)
    header = get_req_header(conn, LocusBackends.auth_header())
    now = System.os_time(:millisecond)

    with [header] <- header,
         {:ok, fields} <- LocusBackends.verify(:invoke, st.root, header, body, now) do
      case LocusBackends.read_session(body) do
        {:ok, message} ->
          session_admitted(conn, agent, st, fields, message, Jason.decode!(body))

        {:error, error} ->
          refuse(conn, st, LocusBackends.refusal_for(error))
      end
    else
      _unauthenticated -> refuse(conn, st, :unauthorized)
    end
  end

  defp session_admitted(conn, agent, st, fields, message, wire) do
    running = Map.get(st.owners, {fields.athanor, fields.server})
    version = {fields.generation, fields.epoch}

    cond do
      fields.boot != st.boot ->
        refuse(conn, st, :stale_boot)

      running == nil ->
        refuse(conn, st, :unknown_owner)

      version < running ->
        refuse(conn, st, :stale_epoch)

      version > running ->
        refuse(conn, st, :epoch_ahead)

      MapSet.member?(st.lapsed, {fields.athanor, fields.server}) ->
        refuse(conn, st, :lapsed)

      message.owner != %{athanor: fields.athanor, server: fields.server} or
          message.e != fields.epoch ->
        refuse(conn, st, :bad_request)

      true ->
        expire_idle(agent)
        held(agent, wire["type"])
        send(st.test, {:session, wire["type"], wire, fields})

        case pop_refusal(agent, wire["type"]) || send_refusal(agent, message) do
          nil when message.type == :send and st.reset_send ->
            # The send arrived (the test was told), and the connection is
            # reset before any answer: what its sender cannot tell from a
            # send that never left.
            Agent.update(agent, &%{&1 | reset_send: false})
            Process.exit(self(), :kill)

          nil ->
            handle_session(conn, agent, fields, message)

          {{:capacity, _held} = refusal, status} ->
            answer(conn, Agent.get(agent, & &1), status, LocusBackends.encode_refusal(refusal))

          {code, status} ->
            answer(conn, Agent.get(agent, & &1), status, %{
              "version" => LocusBackends.version(),
              "error" => code
            })
        end
    end
  end

  # A close asks nothing of the owner: its header is the proof, and it
  # ends only what that version opened.
  defp close(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    lapse_expired(agent)
    st = Agent.get(agent, & &1)
    header = get_req_header(conn, LocusBackends.auth_header())
    now = System.os_time(:millisecond)

    with [header] <- header,
         {:ok, fields} <- LocusBackends.verify(:invoke, st.root, header, body, now) do
      case LocusBackends.read_close(body) do
        {:ok, message} -> close_admitted(conn, agent, st, fields, message, Jason.decode!(body))
        {:error, error} -> refuse(conn, st, LocusBackends.refusal_for(error))
      end
    else
      _unauthenticated -> refuse(conn, st, :unauthorized)
    end
  end

  defp close_admitted(conn, agent, st, fields, message, wire) do
    cond do
      fields.boot != st.boot ->
        refuse(conn, st, :stale_boot)

      message.owner != %{athanor: fields.athanor, server: fields.server} or
          message.e != fields.epoch ->
        refuse(conn, st, :bad_request)

      true ->
        held(agent, "close")
        named = lifetime(fields, message)
        send(st.test, {:session, "close", reported(agent, wire, named), fields})

        case pop_refusal(agent, "close") do
          nil ->
            case closed(agent, named) do
              :held -> refuse(conn, Agent.get(agent, & &1), :unavailable)
              :lost -> Process.exit(self(), :kill)
              :closed -> session_answer(conn, Agent.get(agent, & &1), %{"status" => "closed"})
            end

          {{:capacity, _held} = refusal, status} ->
            answer(conn, Agent.get(agent, & &1), status, LocusBackends.encode_refusal(refusal))

          {code, status} ->
            answer(conn, Agent.get(agent, & &1), status, %{
              "version" => LocusBackends.version(),
              "error" => code
            })
        end
    end
  end

  # One lifetime, as Locus identifies one.
  defp lifetime(fields, message) do
    %{
      owner: {fields.athanor, fields.server},
      version: {fields.generation, fields.epoch},
      key: {message.program, message.home_id, message.key, message.mode},
      lifetime: message.lifetime
    }
  end

  defp reported(agent, wire, named) do
    Agent.get(agent, fn st ->
      case Enum.find(st.sessions, fn {_id, s} -> s.named == named end) do
        {id, _s} -> Map.put(wire, "session", id)
        nil -> wire
      end
    end)
  end

  # The close carried out: `:held` while the place its session took is
  # held, which ends the lifetime and confirms nothing; `:lost` when its
  # answer is to be lost; `:closed` otherwise.
  defp closed(agent, named) do
    Agent.get_and_update(agent, fn st ->
      took? = Enum.any?(st.sessions, fn {_id, s} -> s.named == named end)

      sessions =
        Map.new(st.sessions, fn {id, s} ->
          if s.named == named, do: {id, %{s | running: false}}, else: {id, s}
        end)

      st = %{st | sessions: sessions, spent: MapSet.put(st.spent, named)}

      cond do
        st.places_held and took? -> {:held, st}
        st.lose_close -> {:lost, %{st | closed: MapSet.put(st.closed, named), lose_close: false}}
        true -> {:closed, %{st | closed: MapSet.put(st.closed, named)}}
      end
    end)
  end

  # A `send` carrying a JSON-RPC request whose method the test refuses.
  defp send_refusal(agent, %{type: :send, lines: lines}) do
    Enum.find_value(lines, fn line ->
      case Jason.decode(line) do
        {:ok, %{"method" => method}} -> pop_refusal(agent, method)
        _ -> nil
      end
    end)
  end

  defp send_refusal(_agent, _message), do: nil

  defp expire_idle(agent) do
    Agent.update(agent, fn
      %{idle_ms: nil} = st ->
        st

      st ->
        now = System.monotonic_time(:millisecond)

        sessions =
          Map.new(st.sessions, fn {id, s} ->
            if s.running and now - s.active >= st.idle_ms,
              do: {id, %{s | running: false}},
              else: {id, s}
          end)

        %{st | sessions: sessions}
    end)
  end

  defp handle_session(conn, agent, fields, %{type: type} = message)
       when type in [:open, :packs_hold, :packs_put] do
    st = Agent.get(agent, & &1)

    cond do
      (type != :open or message.packs != nil) and
          not loads_packs?(st, {fields.athanor, fields.server}, message.program) ->
        refuse(conn, st, :bad_request)

      type == :open ->
        bound = now() + LocusBackends.close_wait_ms()
        opening(conn, agent, lifetime(fields, message), message, bound)

      true ->
        packs(conn, agent, lifetime(fields, message), message)
    end
  end

  defp handle_session(conn, agent, fields, %{session: id} = message) do
    st = Agent.get(agent, & &1)

    case st.sessions[id] do
      _any when st.boot != fields.boot ->
        refuse(conn, st, :stale_boot)

      nil ->
        refuse(conn, st, :unknown_session)

      s ->
        if message.type in LocusBackends.mode_types(s.mode),
          do: handle_mode(conn, agent, fields, message),
          else: refuse(conn, st, :bad_request)
    end
  end

  # An open asked as Locus asks one, again while it is held behind its key.
  defp opening(conn, agent, named, message, bound) do
    case Agent.get_and_update(agent, &admitted(&1, named, message)) do
      {:ok, answer} ->
        # The session stands; its answer may be held (`hold(fake, "opened")`).
        held(agent, "opened")
        session_answer(conn, Agent.get(agent, & &1), answer)

      :behind ->
        if now() >= bound do
          refuse(conn, Agent.get(agent, & &1), :unavailable)
        else
          # sleep-ok: the fake service's held open: it asks every 10 ms, until the wire's bound,
          # whether its key's last process has ended
          Process.sleep(10)
          opening(conn, agent, named, message, bound)
        end

      {:error, code} ->
        refuse(conn, Agent.get(agent, & &1), code)
    end
  end

  defp admitted(st, named, message) do
    running = for {id, %{running: true} = s} <- st.sessions, do: {id, s}
    own = Enum.find(running, fn {_id, s} -> s.named == named end)

    cond do
      own ->
        {id, _s} = own
        {{:ok, opened(id, true)}, touch(st, id)}

      Map.get(st.owners, named.owner) != named.version or MapSet.member?(st.lapsed, named.owner) ->
        {{:error, :lapsed}, st}

      MapSet.member?(st.spent, named) or
          not LocusBackends.lifetime_of?(named.lifetime, st.boot) ->
        {{:error, :lifetime_over}, st}

      Enum.any?(running, fn {_id, %{named: other}} ->
        other.owner == named.owner and other.key == named.key
      end) ->
        {:behind, st}

      true ->
        start_session(st, named, message)
    end
  end

  defp loads_packs?(st, owner, program),
    do: Enum.any?(Map.get(st.programs, owner, []), &(&1["name"] == program and &1["packs"]))

  # A hold of a lifetime whose session runs is held at the generation its
  # open named; any other hold or put is of a lifetime still to open.
  defp packs(conn, agent, named, %{type: :packs_hold, digest: digest}) do
    st = Agent.get(agent, & &1)
    {athanor, _server} = named.owner
    live = Enum.find(Map.values(st.sessions), &(&1.running and &1.named == named and &1.packs))

    cond do
      live ->
        session_answer(conn, st, %{"state" => "held", "digest" => live.packs})

      spent?(st, named) ->
        refuse(conn, st, :lifetime_over)

      Map.has_key?(Map.get(st.packs, athanor, %{}), digest) ->
        session_answer(conn, st, %{"state" => "held", "digest" => digest})

      true ->
        session_answer(conn, st, %{"state" => "missing"})
    end
  end

  defp packs(conn, agent, named, %{type: :packs_put} = message) do
    st = Agent.get(agent, & &1)

    if spent?(st, named),
      do: refuse(conn, st, :lifetime_over),
      else: put(conn, agent, named, message)
  end

  # Every put no part reached for the idle bound is dropped.
  defp idled(%{put_idle_ms: nil} = st), do: st

  defp idled(st) do
    now = System.monotonic_time(:millisecond)
    idle = for {key, at} <- st.put_touched, now - at >= st.put_idle_ms, do: key
    %{st | puts: Map.drop(st.puts, idle), put_touched: Map.drop(st.put_touched, idle)}
  end

  defp spent?(st, named),
    do: MapSet.member?(st.spent, named) or not LocusBackends.lifetime_of?(named.lifetime, st.boot)

  defp put(conn, agent, %{owner: {athanor, _server}}, message) do
    key = {athanor, message.digest, message.lifetime}

    state =
      Agent.get_and_update(agent, fn st ->
        st = idled(st)

        st = %{
          st
          | put_touched: Map.put(st.put_touched, key, System.monotonic_time(:millisecond))
        }

        parts = Map.get(st.puts, key, [])
        puts = Map.delete(st.puts, key)

        under_way? =
          Enum.any?(Map.keys(st.puts), fn {a, _d, _l} = other -> other != key and a == athanor end)

        cond do
          message.seq == 0 and under_way? ->
            {:busy, st}

          message.seq != length(parts) ->
            {:refused, %{st | puts: puts}}

          not message.last ->
            {"taken", %{st | puts: Map.put(st.puts, key, [message.part | parts])}}

          true ->
            case generation(IO.iodata_to_binary(Enum.reverse([message.part | parts]))) do
              {:ok, held} ->
                packs =
                  Map.update(
                    st.packs,
                    athanor,
                    %{message.digest => held},
                    &Map.put(&1, message.digest, held)
                  )

                {"held", %{st | puts: puts, packs: packs}}

              :error ->
                {:refused, %{st | puts: puts}}
            end
        end
      end)

    case state do
      :refused ->
        refuse(conn, Agent.get(agent, & &1), :packs_refused)

      :busy ->
        refuse(conn, Agent.get(agent, & &1), :packs_busy)

      "held" ->
        session_answer(conn, Agent.get(agent, & &1), %{
          "state" => "held",
          "digest" => message.digest
        })

      state ->
        session_answer(conn, Agent.get(agent, & &1), %{"state" => state})
    end
  end

  # A put's stream, read as the keeper reads it.
  defp generation(tar) do
    with {:ok, [{~c".cyfr-packs.json", :regular, _, _, _, _, _} | entries]} <-
           :erl_tar.table({:binary, tar}, [:verbose]),
         true <- Enum.all?(entries, &(elem(&1, 1) == :regular)),
         {:ok, [{_manifest, manifest} | files]} <- :erl_tar.extract({:binary, tar}, [:memory]),
         {:ok, %{"files" => lines}} when is_list(lines) <- Jason.decode(manifest) do
      written =
        for {{name, bytes}, entry} <- Enum.zip(files, entries) do
          %{
            "path" => List.to_string(name),
            "size" => byte_size(bytes),
            "sha256" => Prima.Digest.sha256(bytes),
            "executable" => Bitwise.band(elem(entry, 4), 0o100) != 0
          }
        end

      if Enum.sort(written) == Enum.sort(lines),
        do:
          {:ok,
           %{
             manifest: lines,
             files: Map.new(files, fn {name, bytes} -> {List.to_string(name), bytes} end)
           }},
        else: :error
    else
      _unread -> :error
    end
  end

  defp opened(id, resumed?),
    do: %{"status" => "running", "session" => id, "resumed" => resumed?}

  defp start_session(st, named, message) do
    id = "ss_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    s = %{
      owner: named.owner,
      version: named.version,
      named: named,
      program: message.program,
      key: message.key,
      home_id: message.home_id,
      mode: message.mode,
      size: message.rows && {message.rows, message.cols},
      packs: message.packs,
      lines: [],
      seq: 0,
      running: true,
      exit_code: nil,
      ended_by: nil,
      rests: false,
      leaving: false,
      active: System.monotonic_time(:millisecond)
    }

    st = %{st | sessions: Map.put(st.sessions, id, s), spent: MapSet.put(st.spent, named)}

    st =
      if message.home_id,
        do: %{st | homes: Map.put_new(st.homes, message.home_id, elem(named.owner, 0))},
        else: st

    if message.mode == :terminal and is_pid(Map.get(st, :terminal)),
      do: send(st.terminal, {:terminal_opened, %{agent: self()}, id})

    {{:ok, opened(id, false)}, st}
  end

  defp handle_mode(conn, agent, fields, %{type: :send, session: id, lines: lines} = message) do
    status =
      Agent.get_and_update(agent, fn st ->
        case st.sessions[id] do
          %{running: false} = s ->
            {{:ended, s.ended_by}, st}

          %{leaving: true} ->
            {:leaving, st}

          s ->
            for line <- lines,
                {:ok, %{"method" => method, "id" => _}} <- [Jason.decode(line)],
                do: send(st.test, {:invoke, method, fields})

            s = Enum.reduce(lines, s, &program_line(st, elem(s.owner, 1), &2, &1))
            s = %{s | active: now(), rests: message.rests == true}
            {:running, %{st | sessions: Map.put(st.sessions, id, s)}}
        end
      end)

    st = Agent.get(agent, & &1)

    if status == :leaving,
      do: refuse(conn, st, :unknown_session),
      else: session_answer(conn, st, written(status))
  end

  defp handle_mode(conn, agent, _fields, %{type: type, session: id} = message)
       when type in [:input, :resize] do
    status =
      Agent.get_and_update(agent, fn st ->
        case st.sessions[id] do
          %{running: false} = s ->
            {{:ended, s.ended_by}, st}

          s ->
            s = if type == :resize, do: %{s | size: {message.rows, message.cols}}, else: s

            if type == :input and is_pid(Map.get(st, :terminal)),
              do: send(st.terminal, {:terminal_input, %{agent: agent}, id, message.bytes})

            # A script that is gone, its test over, is a program that exited.
            running =
              not match?(%{terminal: pid} when is_pid(pid), st) or Process.alive?(st.terminal)

            s = %{s | active: now(), running: running}
            {:running, %{st | sessions: Map.put(st.sessions, id, s)}}
        end
      end)

    session_answer(conn, Agent.get(agent, & &1), written(status))
  end

  # A recv counts as the session's use when it arrives, as Locus counts it,
  # not while it waits: a session no line reaches is ended by its idle
  # period even with a recv waiting on it.
  defp handle_mode(conn, agent, fields, %{type: type} = message)
       when type in [:recv, :output] do
    Agent.update(agent, &touch(&1, message.session))
    deadline = now() + message.max_wait_ms
    recv(conn, agent, message.session, message.after, deadline, fields.boot)
  end

  # A recv waiting while the service starts again is of a lifetime it no
  # longer runs: Locus's connection for it ends with that process, and the
  # asker's next try is refused `stale_boot`, which this answers at once.
  defp recv(conn, agent, id, after_seq, deadline, boot) do
    st = Agent.get(agent, & &1)

    case st.sessions[id] do
      _any when st.boot != boot ->
        refuse(conn, st, :stale_boot)

      nil ->
        refuse(conn, st, :unknown_session)

      s ->
        lines =
          for {seq, text} <- Enum.reverse(s.lines), seq > after_seq do
            case {s.mode, text} do
              {:terminal, {:raw, bytes}} -> %{"seq" => seq, "bytes" => Base.encode64(bytes)}
              {:terminal, text} -> %{"seq" => seq, "bytes" => Base.encode64(text <> "\r\n")}
              {_run, text} -> %{"seq" => seq, "text" => text}
            end
          end

        if lines != [] or not s.running or now() >= deadline do
          member = if s.mode == :terminal, do: "chunks", else: "lines"
          dropped = if lines != [], do: take_dropped(agent), else: 0
          answer = %{member => lines, "dropped" => dropped, "running" => s.running}

          answer =
            if s.exit_code != nil and not s.running,
              do: Map.put(answer, "exit_code", s.exit_code),
              else: answer

          answer =
            if s.ended_by != nil and not s.running,
              do: Map.put(answer, "ended_by", Atom.to_string(s.ended_by)),
              else: answer

          session_answer(conn, st, answer)
        else
          # sleep-ok: the fake service's long-poll recv: it looks every 10 ms for lines until its
          # deadline
          Process.sleep(10)
          expire_idle(agent)
          recv(conn, agent, id, after_seq, deadline, boot)
        end
    end
  end

  # Lines the next answer that carries lines says were lost before it
  # (`set(fake, :dropped, n)`), once.
  defp take_dropped(agent),
    do: Agent.get_and_update(agent, &{Map.get(&1, :dropped, 0), Map.put(&1, :dropped, 0)})

  defp touch(st, id) do
    case st.sessions[id] do
      nil -> st
      s -> %{st | sessions: Map.put(st.sessions, id, %{s | active: now()})}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp written(:running), do: %{"status" => "running"}
  defp written({:ended, nil}), do: %{"status" => "ended"}

  defp written({:ended, cause}),
    do: %{"status" => "ended", "ended_by" => Atom.to_string(cause)}

  # The scripted program, answering as an MCP server over stdio does: a
  # JSON-RPC request is answered with a line, a notification with nothing.
  # `tools/list` pages its listing (`:page_size` tools a page, one unless
  # set) under an opaque `nextCursor`; a cursor it never issued, a call of
  # a tool it does not list and a method it does not serve are answered
  # with JSON-RPC errors (-32602, -32602, -32601), never an empty result.
  defp program_line(st, server, s, line) do
    case Jason.decode(line) do
      {:ok, %{"method" => method, "id" => id} = request} when id != nil ->
        if method in st.silent do
          s
        else
          answer =
            case reply(st, server, s, method, Map.get(request, "params") || %{}) do
              {:ok, result} -> %{"jsonrpc" => "2.0", "id" => id, "result" => result}
              {:error, error} -> %{"jsonrpc" => "2.0", "id" => id, "error" => error}
            end

          emit(s, Jason.encode!(answer))
        end

      _ ->
        s
    end
  end

  defp emit(s, text), do: %{s | seq: s.seq + 1, lines: [{s.seq + 1, text} | s.lines]}

  # A program set to refuse its `initialize` (`set(fake,
  # :refuse_initialize, %{row_id => words})`) answers it with a JSON-RPC
  # error of those words.
  defp reply(st, server, _s, "initialize", _params) do
    case Map.get(st, :refuse_initialize, %{}) do
      %{^server => words} ->
        {:error, %{"code" => -32_000, "message" => words}}

      _initialized ->
        {:ok,
         %{
           "protocolVersion" => Prima.MCP.Protocol.legacy_version(),
           "capabilities" => Map.new(offers(st, server), &{&1, %{}}),
           "serverInfo" => %{"name" => "scripted", "version" => "1"}
         }}
    end
  end

  defp reply(st, server, s, "resources/" <> _ = method, params),
    do: offered(st, server, s, "resources", method, params)

  defp reply(st, server, s, "prompts/" <> _ = method, params),
    do: offered(st, server, s, "prompts", method, params)

  defp reply(st, server, _s, "tools/list", params) do
    names = listed(st, server)
    size = Map.get(st, :page_size, 1)

    case page_start(params["cursor"], length(names)) do
      {:ok, start} ->
        tools =
          for name <- Enum.slice(names, start, size),
              do: %{"name" => name, "inputSchema" => %{"type" => "object"}}

        if start + size < length(names),
          do: {:ok, %{"tools" => tools, "nextCursor" => cursor(start + size)}},
          else: {:ok, %{"tools" => tools}}

      :error ->
        {:error, %{"code" => -32_602, "message" => "Invalid cursor"}}
    end
  end

  defp reply(st, server, _s, "tools/call", %{"name" => name} = params) do
    case Map.get(st, :calls, %{}) do
      %{^server => answer} ->
        send(st.test, {:called, name, params["arguments"]})
        answer

      _unscripted ->
        found(st, server, name)
    end
  end

  defp reply(_st, _server, _s, "ping", _params), do: {:ok, %{}}

  defp reply(_st, _server, _s, method, _params),
    do: {:error, %{"code" => -32_601, "message" => "Method not found: #{method}"}}

  defp found(st, server, name) do
    if name in listed(st, server),
      do: {:ok, %{"content" => [%{"type" => "text", "text" => "found"}]}},
      else: {:error, %{"code" => -32_602, "message" => "Unknown tool: #{name}"}}
  end

  # The program's tool names: the test's for its server (`search` unless
  # set).
  defp listed(st, server), do: Map.get(st.tools, server, ["search"])

  # What the program declares: the test's for its server (its tools unless
  # set).
  defp offers(st, server), do: Map.get(st.offers, server, ["tools"])

  # A resources or prompts method, answered only by a program that
  # declares that offering.
  defp offered(st, server, _s, offering, method, params) do
    if offering in offers(st, server),
      do: offering_reply(method, params),
      else: {:error, %{"code" => -32_601, "message" => "Method not found: #{method}"}}
  end

  defp offering_reply("resources/list", _params),
    do: {:ok, %{"resources" => [%{"uri" => "file:///readme", "name" => "readme"}]}}

  defp offering_reply("resources/templates/list", _params),
    do: {:ok, %{"resourceTemplates" => [%{"uriTemplate" => "file:///{path}", "name" => "file"}]}}

  defp offering_reply("resources/read", %{"uri" => uri}),
    do:
      {:ok,
       %{"contents" => [%{"uri" => uri, "mimeType" => "text/plain", "text" => "read " <> uri}]}}

  defp offering_reply("prompts/list", _params),
    do: {:ok, %{"prompts" => [%{"name" => "greet", "arguments" => [%{"name" => "who"}]}]}}

  defp offering_reply("prompts/get", %{"name" => name} = params),
    do:
      {:ok,
       %{
         "messages" => [
           %{
             "role" => "user",
             "content" => %{"type" => "text", "text" => "#{name} #{params["arguments"]["who"]}"}
           }
         ]
       }}

  defp offering_reply(method, _params),
    do: {:error, %{"code" => -32_601, "message" => "Method not found: #{method}"}}

  defp cursor(start), do: Base.url_encode64("page:#{start}", padding: false)

  defp page_start(nil, _count), do: {:ok, 0}

  defp page_start(cursor, count) when is_binary(cursor) do
    with {:ok, "page:" <> digits} <- Base.url_decode64(cursor, padding: false),
         {start, ""} when start > 0 and start < count <- Integer.parse(digits) do
      {:ok, start}
    else
      _ -> :error
    end
  end

  defp page_start(_cursor, _count), do: :error

  defp pop_refusal(agent, what) do
    Agent.get_and_update(agent, fn st ->
      {Map.get(st.refuse, what) || Map.get(st.refuse_always, what),
       %{st | refuse: Map.delete(st.refuse, what)}}
    end)
  end

  defp refuse(conn, st, code),
    do: answer(conn, st, LocusBackends.status(code), LocusBackends.encode_refusal(code))

  defp control_answer(conn, st, body),
    do: answer(conn, st, 200, Map.put(body, "version", st.answer_version))

  defp session_answer(conn, st, body),
    do: answer(conn, st, 200, Map.put(body, "version", st.answer_version))

  defp answer(conn, st, status, body) when is_map(body),
    do: answer(conn, st, status, Jason.encode!(body))

  defp answer(conn, st, status, body) when is_binary(body) do
    conn
    |> put_resp_header(LocusBackends.boot_header(), conn.assigns[:boot] || st.boot)
    |> put_resp_content_type("application/json")
    |> resp(status, body)
  end
end
