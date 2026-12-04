# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.InstancesCloseTest do
  @moduledoc """
  A CYFR's close (`Cyfr.Instances.close/3`, `Cyfr.Instances.Owner`'s "The
  close") while another CYFR serves beside it.

  Each case stops the suite's opening, as `Cyfr.InstancesOpeningTest`
  does, and opens two CYFRs of its own from descriptions in its folder, A
  and B, each holding its file's lease, both seeded by the suite's seed so
  they hold identical local ids. A resolver of this file's own routes
  `a.cyfr.test` to A, opening A from its description when no opening of
  it is live, as a request wakes a closed CYFR, and `b.cyfr.test` to B. A
  participant of this file's own, installed after every real one, lets a
  case pause A's close at a step, fail it, report work outstanding or a
  wake time, for A's opening alone.

  B serves throughout: before, during and after A's close it answers a
  read and a write through its pool, its connected socket stays with its
  ticket, and its schedule's timer stays armed.
  """

  # Stops the suite's opening, which every other case's pool is: alone.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CronSchedule
  alias Cyfr.Instances
  alias Cyfr.Instances.{Description, Gate, Route}
  alias Cyfr.Instances.Registry, as: Openings
  alias Cyfr.InstancesCloseTest.{Participant, Resolver}
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias CyfrWeb.LiveSocket
  alias Opus.Schedules.Scheduler
  alias Prima.Instance
  alias Prima.Test.Wait

  @moduletag :tmp_dir
  @moduletag :capture_log

  @hosts %{a: "a.cyfr.test", b: "b.cyfr.test"}
  @probe "close_test_probe"

  defmodule Participant do
    @moduledoc false
    # What a case plans for one opening, A's: each callback named answers
    # its function of the instance; every other opening, and every
    # callback not named, answers the behaviour's empty default.
    use Prima.InstanceParticipant

    @plan {__MODULE__, :plan}

    def plan_key, do: @plan

    def plan!(%Prima.Instance{} = instance, callbacks) when is_map(callbacks),
      do: Prima.Test.Env.put_persistent_term(@plan, {instance, callbacks})

    @impl Prima.InstanceParticipant
    def outstanding(instance), do: run(instance, :outstanding, [])

    @impl Prima.InstanceParticipant
    def quiesce(instance), do: run(instance, :quiesce, :ok)

    @impl Prima.InstanceParticipant
    def flush(instance), do: run(instance, :flush, :ok)

    @impl Prima.InstanceParticipant
    def close(instance), do: run(instance, :close, :ok)

    @impl Prima.InstanceParticipant
    def wake_at(instance), do: run(instance, :wake_at, nil)

    defp run(instance, callback, default) do
      case :persistent_term.get(@plan, nil) do
        {^instance, %{^callback => answer}} -> answer.(instance)
        _other -> default
      end
    end
  end

  defmodule Resolver do
    @moduledoc false
    # `a.cyfr.test` is A's live opening, or A opened from its description
    # when none is live (`Cyfr.Instances.open/1`, joining an opening under
    # way); `:closing` while A's gate closes. `b.cyfr.test` is B's live
    # opening. Every other route is `:unknown`.
    @behaviour Cyfr.Instances.Resolver

    @routes {__MODULE__, :routes}

    def routes_key, do: @routes

    @impl true
    def boot, do: []

    @impl true
    def held, do: []

    @impl true
    def ready?, do: true

    @impl true
    def acquire(%Route{entry: :proxy, host: host}) do
      case Map.fetch(:persistent_term.get(@routes, %{}), host) do
        {:ok, {:wakes, description}} -> waking(description)
        {:ok, {:serves, id}} -> live(id)
        :error -> {:error, :unknown}
      end
    end

    def acquire(%Route{}), do: {:error, :unknown}

    defp waking(%Cyfr.Instances.Description{id: id} = description) do
      with {:error, :unavailable} <- live(id) do
        case Cyfr.Instances.open(description) do
          {:ok, instance} -> {:ok, instance}
          {:error, _refused} -> {:error, :unavailable}
        end
      end
    end

    defp live(id) do
      with {:ok, instance} <- Cyfr.Instances.fetch(id) do
        case Cyfr.Instances.Gate.state(instance) do
          :open -> {:ok, instance}
          :closing -> {:error, :closing}
          _ended -> {:error, :unavailable}
        end
      else
        :error -> {:error, :unavailable}
      end
    end
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :cyfr

    plug :answer

    def answer(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "served")
  end

  setup %{tmp_dir: dir} do
    # The owners' supervisor stops, every CYFR's opening with it, at a
    # fourth restart of any owner within five seconds (its default
    # intensity): a case that ended an opening other than by a close
    # restarted one, so the next case starts once the supervisor counts
    # no restart.
    Wait.wait_until(fn -> restarts_counted() == 0 end, 8_000, "the owners' restart window passed")

    suite = Cyfr.RuntimeConfig.instance_description()
    # Registered first, so it runs last: every setting and term a case
    # changes is put back first.
    on_exit(&reopen!/0)
    :ok = close!(suite.id)

    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    Prima.Test.Env.put_app_env(:cyfr, :database_checks_enabled, false)
    Prima.Test.Env.put_app_env(:cyfr, :provisioning_boot_enabled, false)
    Prima.Test.Env.put_app_env(:cyfr, :cron_scheduler_enabled, true)

    participants = Instances.participants()
    on_exit(fn -> Instances.install_participants!(participants) end)
    :ok = Instances.install_participants!(participants ++ [Participant])
    Prima.Test.Env.put_persistent_term(Participant.plan_key(), nil)

    a_description = description(dir, :a)
    b_description = description(dir, :b)
    assert {:ok, a} = Instances.open(a_description)
    assert {:ok, b} = Instances.open(b_description)
    :ok = Arca.Test.SuiteBoot.seed!(a)
    :ok = Arca.Test.SuiteBoot.seed!(b)

    route!(%{@hosts.a => {:wakes, a_description}, @hosts.b => {:serves, b.id}})
    Arca.Cache.init()

    # The same schedule, its person and athanor, in each CYFR's file, armed
    # by the scheduler for each opening.
    a_person = person!(a)
    schedule = "sched_close_#{System.unique_integer([:positive])}"
    Enum.each([a_person, person!(b)], &schedule!(&1, schedule))
    scheduler = start_supervised!(Opus.Schedules.Scheduler)
    _ = :sys.get_state(scheduler)
    ctx = %{scheduler: scheduler, schedule: schedule}
    assert {a_timer, _armed_for, ^a} = timer(ctx, a)
    assert {b_timer, _armed_for, ^b} = timer(ctx, b)

    {{:ok, _socket}, b_socket} = socket!(:b)

    {:ok,
     Map.merge(ctx, %{
       a: a,
       b: b,
       a_person: a_person,
       a_description: a_description,
       a_timer: a_timer,
       b_timer: b_timer,
       b_socket: b_socket
     })}
  end

  # ── the fixtures ─────────────────────────────────────────────────────

  defp reopen! do
    for {_id, owner, _type, _modules} <- DynamicSupervisor.which_children(Instances.Supervisor),
        is_pid(owner),
        do: DynamicSupervisor.terminate_child(Instances.Supervisor, owner)

    Cyfr.Test.Instances.reopen_suite!()
  end

  defp close!(id) do
    case Openings.lookup({:owner, id}) do
      {:ok, owner, _footprint} ->
        :ok = DynamicSupervisor.terminate_child(Instances.Supervisor, owner)

      :error ->
        :ok
    end
  end

  # A CYFR of the case's own: a file, a storage root and a keyring of its
  # own, at its proxy address.
  defp description(dir, side) do
    folder = Path.join(dir, Atom.to_string(side))
    File.mkdir_p!(Path.join(folder, "data"))

    {:ok, description} =
      Description.new(%{
        id: Instance.new_id(),
        database: Path.join(folder, "cyfr.db"),
        storage: {:local, Path.join(folder, "data")},
        keyring: %{
          ring: %{primary: "k", keys: %{"k" => :crypto.strong_rand_bytes(32)}},
          accept: nil
        },
        addresses: %{private: nil, browser: {:proxy, "https://" <> @hosts[side]}},
        link: :off
      })

    description
  end

  defp route!(routes) do
    previous = :persistent_term.get({Cyfr.Instances.Resolver, :impl}, :not_installed)

    on_exit(fn ->
      case previous do
        :not_installed -> Cyfr.Instances.Resolver.reset()
        module -> Cyfr.Instances.Resolver.install!(module)
      end
    end)

    Prima.Test.Env.put_persistent_term(Resolver.routes_key(), routes)
    _installed = Cyfr.Instances.Resolver.install!(Resolver)
    :ok
  end

  # The suite's test context (`Sanctum.TestContext.local/0`) at `instance`,
  # its person known there: the suite's own opening is stopped here.
  defp person!(instance) do
    Arca.Instance.bind(instance, fn ->
      {ctx, _person} =
        Sanctum.TestContext.person!(
          Sanctum.Context.build(
            instance: instance,
            user_id: "local|local|testns",
            provider: "local",
            namespace: "testns",
            athanor_id: Sanctum.TestContext.athanor_id(),
            permissions: Sanctum.Context.person_permissions(),
            scope: :athanor,
            auth_method: :session,
            authenticated: true
          )
        )

      ctx
    end)
  end

  # A recurring schedule of `ctx`'s person in its CYFR's file, its cursor
  # an hour away unless `attrs` says otherwise.
  defp schedule!(ctx, schedule, attrs \\ %{}) do
    Arca.Instance.bind(ctx.instance, fn ->
      {:ok, row} =
        CronSchedule.create(
          Sanctum.Context.actor(ctx),
          Map.merge(
            %{
              id: schedule,
              user_id: ctx.user_id,
              athanor_id: ctx.athanor_id,
              name: "close-" <> schedule,
              cron_expression: Cyfr.Test.Cron.hourly_away(),
              reference: "r:local.test:1.0.0",
              resolved_reference: "r:local.test:1.0.0",
              input: Jason.encode!(%{"function" => "api#run", "args" => %{}}),
              profile_id: "prof_test",
              next_run_at: DateTime.add(DateTime.utc_now(), 3600, :second),
              cap: 1_000
            },
            attrs
          )
        )

      row
    end)
  end

  defp timer(%{scheduler: scheduler, schedule: schedule}, instance),
    do: timer(scheduler, instance, schedule)

  defp timer(scheduler, instance, schedule),
    do: :sys.get_state(scheduler).timers[{instance.id, schedule}]

  defp on_file(instance, fun), do: Arca.Instance.bind(instance, fun)

  # A write and a read of it, through `instance`'s pool.
  defp write_read!(instance, value) do
    on_file(instance, fn ->
      Arca.Repo.query!(
        "INSERT INTO server_meta (key, value, updated_at) VALUES (?1, ?2, ?3) " <>
          "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        [@probe, value, DateTime.to_iso8601(DateTime.utc_now())]
      )

      probe(instance)
    end)
  end

  defp probe(instance) do
    with %{rows: rows} <-
           on_file(instance, fn ->
             Arca.Repo.query!("SELECT value FROM server_meta WHERE key = ?1", [@probe])
           end),
         do: rows
  end

  # `instance` serves: it is the live opening of its CYFR, its gate admits,
  # and its file answers a read and a write through its pool.
  defp serves!(%Instance{id: id} = instance) do
    assert Instances.fetch(id) == {:ok, instance}
    assert Gate.state(instance) == :open
    assert {:ok, ticket} = Gate.admit(instance)
    :ok = Gate.release(ticket)

    assert %{rows: [[^id]]} =
             on_file(instance, fn ->
               Arca.Repo.query!("SELECT value FROM server_meta WHERE key = ?1", [
                 Arca.Instance.instance_key()
               ])
             end)

    value = "v#{System.unique_integer([:positive])}"
    assert write_read!(instance, value) == [[value]]
  end

  # B serves, and what it held stands: its socket connected with its
  # ticket (B's one ticket out, or `:b_tickets` where a case holds more),
  # its schedule's timer armed.
  defp b_serves!(%{b: b, b_socket: socket, b_timer: armed} = ctx) do
    serves!(b)
    assert Process.alive?(socket)
    assert CyfrWeb.LiveInstances.pids(:socket, b) == [socket]
    assert Gate.tickets(b) == Map.get(ctx, :b_tickets, 1)
    assert {^armed, _armed_for, ^b} = timer(ctx, b)
    assert is_integer(Process.read_timer(armed))
  end

  # A's opening serves as before its close began: the same activation, a
  # read, a write, a socket admitted, and its schedule's timer still the
  # one armed then.
  defp a_serves_as_before!(%{a: a, a_timer: armed} = ctx) do
    serves!(a)
    {connected, socket} = socket!(:a)
    assert {:ok, %Phoenix.Socket{assigns: %{instance: ^a}}} = connected
    Process.exit(socket, :kill)
    assert {^armed, _armed_for, ^a} = timer(ctx, a)
    assert is_integer(Process.read_timer(armed))
  end

  # A request to `side`'s host as the ingress admits it: the route
  # resolved, a ticket of its gate, a write and a read through its pool.
  # Answers the opening that served it.
  defp request!(side) do
    assert {:ok, instance} =
             Cyfr.Instances.Resolver.acquire(%Route{entry: :proxy, host: @hosts[side]})

    assert {:ok, ticket} = Gate.admit(instance)

    try do
      value = "r#{System.unique_integer([:positive])}"
      assert write_read!(instance, value) == [[value]]
      instance
    after
      Gate.release(ticket)
    end
  end

  # A connect as the proxy listener's upgrade carries it, at `side`'s host.
  defp connect_info(side) do
    %{
      peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
      x_headers: [{"x-cyfr-ingress", "proxy"}],
      uri: URI.parse("https://#{@hosts[side]}/live/websocket")
    }
  end

  # A socket's process at `side`: it connects, tells the test, then handles
  # what it receives as Phoenix's socket does, ending on a stop. Killed
  # when the test ends.
  defp socket!(side) do
    test = self()

    pid =
      spawn(fn ->
        send(
          test,
          {:connected, self(), LiveSocket.connect(%{}, %Phoenix.Socket{}, connect_info(side))}
        )

        serve()
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:connected, ^pid, result}, 5_000
    {result, pid}
  end

  defp serve do
    receive do
      message ->
        case Phoenix.Socket.__info__(message, :state) do
          {:stop, reason, _state} -> exit(reason)
          _otherwise -> serve()
        end
    end
  end

  # A process holding a ticket of `instance`'s gate until told `:let_go`.
  defp hold!(instance) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:holding, self(), Gate.admit(instance)})

        receive do
          :let_go -> :ok
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:holding, ^pid, {:ok, _ticket}}, 5_000
    pid
  end

  # The caller's `persist`: it tells the test what it was asked to store.
  defp persist do
    test = self()

    fn state ->
      send(test, {:persisted, state})
      :ok
    end
  end

  # A participant's callback that tells the test it reached `stage`, in
  # the owner's process, and waits there for the test's word; then answers
  # `answer.()`.
  defp pause(stage, answer \\ fn -> :ok end) do
    test = self()

    fn _instance ->
      send(test, {:paused, stage, self()})

      receive do
        {:go, ^stage} -> answer.()
      after
        30_000 -> {:error, {:never_released, stage}}
      end
    end
  end

  defp paused!(stage) do
    assert_receive {:paused, ^stage, owner}, 10_000
    owner
  end

  defp go(owner, stage), do: send(owner, {:go, stage})

  # The owners' restarts the owners' supervisor still counts against its
  # intensity: those within its period, in its own seconds.
  defp restarts_counted do
    %{restarts: restarts, max_seconds: period} = :sys.get_state(Instances.Supervisor)
    now = System.monotonic_time(:second)
    Enum.count(restarts, &(now <= &1 + period))
  end

  # A participant's callback that tells the test `message` and answers `:ok`.
  defp told(test, message) do
    fn _instance ->
      send(test, message)
      :ok
    end
  end

  # A subscriber of the host topic that, as each `:closed` of the CYFR `id`
  # arrives, reads at once whether that CYFR's file is open here.
  defp watch_closed!(id) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
        send(test, {:watching, self()})
        watch(test, id)
      end)

    assert_receive {:watching, ^pid}, 5_000
    :ok
  end

  defp watch(test, id) do
    receive do
      %Cyfr.Bus.InstanceEvent{kind: :closed, instance: %Instance{id: ^id} = instance} ->
        send(test, {:closed_seen, instance, Arca.Instance.lookup(id)})
        watch(test, id)

      _other ->
        watch(test, id)
    end
  end

  defp lease_of(%Instance{id: id}) do
    {:ok, owner, _footprint} = Openings.lookup({:owner, id})
    %{opening: opening} = :sys.get_state(owner)

    Enum.find_value(Supervisor.which_children(opening), fn
      {Cyfr.Instances.Lease, pid, _type, _modules} when is_pid(pid) -> pid
      _other -> nil
    end)
  end

  # A host call's header of an attempt of `instance`'s opening, as its
  # runner signs one: with the call key derived from that opening's keys
  # (`Opus.Keys.attempt_keys/2`), at `standing`'s generation and member.
  defp callback_header(instance, %{generation: generation, member: member}) do
    attempt = %{
      athanor_id: "ath_close",
      execution_id: "exec_close",
      attempt: "att_close",
      fence: 1,
      generation: generation,
      service: "wrk_close"
    }

    {:ok, %{call: key}} = Opus.Keys.attempt_keys(instance, attempt)

    fields =
      instance
      |> Opus.Keys.wire_attempt(attempt)
      |> Map.merge(%{
        boot: "boot_close",
        runner: "run_close",
        member: member,
        ts: now_ms(),
        nonce: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      })

    {:ok, header} = Prima.WorkerAuth.host_call_header(key, fields, "{}")
    header
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp lease_row!(instance),
    do: on_file(instance, fn -> Arca.Repo.one!(Arca.Schemas.Lease) end)

  # Each round, 16 admitters and the count are let go at once, in a
  # shuffled order, at a barrier; each admitter keeps what it got until
  # the round is checked. A ticket issued after the count would be one
  # more than the count.
  @admitters 16

  defp race(instance, close) do
    test = self()

    admitters =
      for _ <- 1..@admitters do
        spawn_link(fn ->
          receive do
            :go -> send(test, {:admitted, self(), Gate.admit(instance)})
          end

          receive do
            :let_go -> :ok
          end
        end)
      end

    closer =
      spawn_link(fn ->
        receive do
          :go -> send(test, {:counted, close.()})
        end
      end)

    Enum.each(Enum.shuffle([closer | admitters]), &send(&1, :go))

    results =
      for pid <- admitters do
        assert_receive {:admitted, ^pid, result}, 10_000
        result
      end

    assert_receive {:counted, counted}, 10_000

    for result <- results do
      assert match?({:ok, _ticket}, result) or result == {:error, :closing},
             "an admission answered #{inspect(result)}"
    end

    {admitters, Enum.count(results, &match?({:ok, _ticket}, &1)), counted}
  end

  defp end_round(instance, admitters) do
    Enum.each(admitters, &send(&1, :let_go))
    Wait.wait_until(fn -> Gate.tickets(instance) == 0 end, 5_000, "the round's tickets returned")
  end

  # A request to the proxy listener on `port` for `host`: its status line,
  # headers and body.
  defp answer(port, host) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000)
    :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nhost: #{host}\r\nconnection: close\r\n\r\n")
    [head, body] = socket |> read_to_close("") |> String.split("\r\n\r\n", parts: 2)
    [status | lines] = String.split(head, "\r\n")

    {status,
     for line <- lines do
       [name, value] = String.split(line, ":", parts: 2)
       {String.downcase(name), String.trim(value)}
     end, body}
  end

  defp read_to_close(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read_to_close(socket, acc <> bytes)
      {:error, :closed} -> acc
    end
  end

  # ── retention ────────────────────────────────────────────────────────

  # The retention scheduler for the case, started once its first runs,
  # one cycle of each open CYFR, are done, or only `pending` runs.
  defp retention!(pending \\ []) do
    Prima.Test.Env.put_app_env(:cyfr, :retention_scheduler_enabled, true)
    scheduler = start_supervised!(Cyfr.RetentionScheduler)

    Wait.wait_until(
      fn -> Map.keys(:sys.get_state(scheduler).running) == pending end,
      15_000,
      "the first retention cycles done"
    )

    scheduler
  end

  # `instance`'s retention claim as its file holds it now.
  defp retention_claim(instance),
    do: Arca.JobClaims.read(instance, "retention", Arca.JobClaims.instance_key())

  # A cycle of `instance`'s opening ran to its end: the claim is its own,
  # no longer live, and records no step left.
  defp retention_ran?(instance) do
    case retention_claim(instance) do
      {:ok, %{owner: owner, detail: detail} = claim} ->
        owner == instance.activation and not Arca.JobClaims.live?(instance, claim) and
          is_binary(detail) and Jason.decode!(detail)["step"] == nil

      _none ->
        false
    end
  end

  # Holds the retention cycle of the CYFR `id`, run by `scheduler`, at its
  # first query after its claim committed: it tells the test
  # `{:cycle_held, pid}` and waits there until it is killed. Once.
  defp hold_cycle!(id, scheduler_name) do
    handler = "close-hold-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        &__MODULE__.hold_cycle_query/4,
        {self(), handler, id, scheduler_name}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc false
  def hold_cycle_query(_event, _measurements, metadata, {test, handler, id, scheduler_name}) do
    scheduler = Process.whereis(scheduler_name)

    with true <- is_pid(scheduler),
         true <- scheduler in List.wrap(Process.get(:"$ancestors")),
         {:ok, %Instance{id: ^id}, _role} <- Arca.Instance.binding() do
      if Map.get(metadata, :source) == "job_claims", do: Process.put(:claim_seen, true)

      if Process.get(:claim_seen, false) and not Arca.Repo.in_transaction?() do
        :telemetry.detach(handler)
        send(test, {:cycle_held, self()})

        receive do
          :never -> :ok
        after
          30_000 -> :ok
        end
      end
    end

    :ok
  end

  # A device channel of `side`'s host in a process of its own, as the
  # transport runs one: admitted and started there, it hands the first
  # message it receives to `handle_info/2` and reports the answer.
  defp device!(side) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, state} =
          Emissary.Web.DeviceChannel.connect(%{
            endpoint: CyfrWeb.Endpoint,
            transport: :websocket,
            options: [],
            params: %{},
            connect_info: %{
              connect_info(side)
              | uri: URI.parse("https://#{@hosts[side]}/device/websocket")
            }
          })

        {:ok, state} = Emissary.Web.DeviceChannel.init(state)
        send(test, {:device_up, self()})

        receive do
          message ->
            send(
              test,
              {:device_answer, self(), Emissary.Web.DeviceChannel.handle_info(message, state)}
            )
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:device_up, ^pid}, 5_000
    pid
  end

  # ── schedules ────────────────────────────────────────────────────────

  # A schedule of A with no cursor, whose timer the scheduler derived from
  # its expression (`{:derived, time}`), held to `due` and firing in
  # `fire_in_ms`, as a timer armed a while before `due` would be.
  defp uncursored!(%{a: a, a_person: person, scheduler: scheduler}, due, fire_in_ms) do
    id = "sched_uncursored_#{System.unique_integer([:positive])}"
    schedule!(person, id, %{next_run_at: nil})
    :ok = Scheduler.update(a, id)

    Wait.wait_until(
      fn -> match?({_ref, {:derived, _at}, ^a}, timer(scheduler, a, id)) end,
      5_000,
      "the derived timer armed"
    )

    :sys.replace_state(scheduler, fn state ->
      key = {a.id, id}
      {old, _armed_for, by} = state.timers[key]
      Process.cancel_timer(old)
      ref = Process.send_after(scheduler, {:fire, by, id}, fire_in_ms)
      %{state | timers: Map.put(state.timers, key, {ref, {:derived, due}, by})}
    end)

    id
  end

  defp cursor(instance, id) do
    {:ok, row} = CronSchedule.get_for_daemon(instance, id)
    row.next_run_at
  end

  defp put_cursor!(instance, id, at) do
    {1, _} =
      on_file(instance, fn ->
        Arca.Repo.update_all(from(s in Arca.Schemas.CronSchedule, where: s.id == ^id),
          set: [next_run_at: at]
        )
      end)

    :ok
  end

  # The times `id`'s occurrences in `instance`'s file were claimed for.
  defp occurrences(%{a_person: person}, instance, id) do
    {:ok, rows} =
      Arca.ScheduleOccurrences.list(Sanctum.Context.actor(%{person | instance: instance}), id,
        limit: 100
      )

    Enum.map(rows, & &1.scheduled_for)
  end

  # `id`'s occurrence `due` fired in `instance`'s file, it alone, and still
  # alone once a standing pass has read every row again; its cursor moved
  # past now. Its run is let finish before the case ends.
  defp fired_once!(%{scheduler: scheduler} = ctx, instance, id, due) do
    Wait.wait_until(
      fn -> occurrences(ctx, instance, id) != [] end,
      10_000,
      "the occurrence fired"
    )

    send(scheduler, :standing_pass)
    _ = :sys.get_state(scheduler)

    assert [fired] = occurrences(ctx, instance, id)
    assert DateTime.compare(fired, due) == :eq
    assert DateTime.compare(cursor(instance, id), DateTime.utc_now()) == :gt

    Wait.wait_until(
      fn -> :sys.get_state(scheduler).tasks == %{} end,
      15_000,
      "the occurrence's run ended"
    )
  end

  # ── runners and programs ─────────────────────────────────────────────

  # A thread of the seeded athanor in `instance`'s file under `id`, the one
  # id A's and B's share.
  defp thread!(instance, id) do
    actor = Prima.Actor.in_athanor(instance, Sanctum.TestContext.athanor_id())

    {:ok, _thread} =
      on_file(instance, fn ->
        Arca.Repo.locking_transaction(fn ->
          Arca.ThreadStorage.insert_thread!(actor, %{
            id: id,
            kind: "daily",
            day: Arca.Test.Days.next(),
            title: "Close"
          })
        end)
      end)

    :ok
  end

  # `runner` held inside a callback of its own, as a runner waiting on a
  # call that never answers is: it reads no message, its stop ask included.
  defp stuck!(runner) do
    test = self()

    holder =
      spawn(fn ->
        try do
          :sys.replace_state(
            runner,
            fn state ->
              send(test, {:stuck, runner})
              receive do: (:never -> state)
            end,
            :infinity
          )
        catch
          :exit, _killed -> :ok
        end
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive {:stuck, ^runner}, 5_000
  end

  # A person's message queuing a turn on `thread` in `instance`'s file.
  defp turn!(instance, thread) do
    ctx = %{
      Sanctum.Context.internal(instance,
        user_id: Arca.Test.Actor.owner_id(),
        athanor_id: Sanctum.TestContext.athanor_id()
      )
      | origin: :interactive
    }

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua carry on"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn.id
  end

  defp turn_status(instance, turn) do
    %{rows: [[status]]} =
      on_file(instance, fn ->
        Arca.Repo.query!("SELECT status FROM turns WHERE id = ?1", [turn])
      end)

    status
  end

  # A process holding `owner`, a program of A, through the box until told
  # `:let_go`, when it releases it.
  defp program_holder!(owner) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:held, self(), Opus.Programs.hold(owner)})

        receive do
          :let_go -> send(test, {:released, self(), Opus.Programs.release(owner)})
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:held, ^pid, {:ok, _grant}}, 10_000
    pid
  end

  # The scripted backends service and the local box over it, which A's and
  # B's programs share; the box's teardown stops every holder left.
  defp backends!(opts \\ []) do
    root = :crypto.strong_rand_bytes(32)
    fake = Scripted.start(self(), root)

    _box =
      Scripted.supervise_controller([url: fake.url, root: root, tick_ms: 3_600_000] ++ opts)

    assert_receive {:control, "hello", %{"g" => _generation}, _fields}, 2_000
    fake
  end

  # `person`'s program holders in `instance`, each holding a ticket of its
  # opening: a program's server connected through the box, a terminal open
  # on a program, the person's browser while its start waits on its
  # setting, which never answers, and a brain holder, a stand-in
  # registered as one is.
  defp program_holders!(instance, person) do
    person = %{person | origin: :interactive}
    actor = Sanctum.Context.actor(person)
    {server, _row} = program_server!(instance, person)

    {:ok, driven} =
      Arca.McpServerStorage.insert(actor, %{
        cap: 0,
        name: "close-driven",
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        home_max_bytes: 2_147_483_648,
        config_json: command("npx -y @anthropic-ai/claude-code")
      })

    assert {:ok, session} =
             Opus.Programs.start(person, driven.id, %{args: [], rows: 24, cols: 80})

    [{terminal, _owner}] = Registry.lookup(Opus.Programs.Registry, {:terminal, session})

    thread = "thr_close_browser_#{System.unique_integer([:positive])}"
    thread!(instance, thread)
    test = self()

    waits = fn ->
      send(test, {:browser_starting, instance})
      receive do: (:never -> {:ok, %{}})
    end

    assert {:ok, {browser, _watch}} =
             Opus.Browser.watch(person, thread, %{width: 1280, height: 720}, waits)

    assert_receive {:browser_starting, ^instance}, 5_000

    brain = Opus.Attempt.registry_key(instance, {person.athanor_id, thread})

    {:ok, brain} =
      Agent.start(fn ->
        {:ok, _owner} = Registry.register(Opus.Brain.Registry, brain, instance)
        {:ok, _ticket} = Gate.admit(instance)
      end)

    on_exit(fn -> Process.exit(brain, :kill) end)
    %{server: server, terminal: terminal, browser: browser, brain: brain}
  end

  # `person`'s program server in `instance`, connected through the box:
  # its owner held, its session open and its tools listed. Answers the
  # server's process and its row's id.
  defp program_server!(instance, person) do
    person = %{person | origin: :interactive}

    {:ok, served} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(person), %{
        cap: 0,
        name: "close-served",
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: command("npx -y @modelcontextprotocol/server-github")
      })

    assert {:ok, _tools} = Emissary.External.Servers.ensure_started(served, person)
    server = Emissary.External.Server.key(instance, served.name, person.athanor_id)
    [{server, _registration}] = Registry.lookup(Emissary.External.ServerRegistry, server)
    {server, served.id}
  end

  defp command(command), do: Jason.encode!(%{"command" => command, "env" => %{}})

  # ── idle and operator's closes ───────────────────────────────────────

  describe "an idle close" do
    test "answers :busy while a ticket is held or a participant has work outstanding, and A " <>
           "serves as before",
         %{a: a} = ctx do
      test = self()
      flushed = told(test, :flushed)

      Participant.plan!(a, %{flush: flushed})
      holder = hold!(a)

      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      assert Gate.tickets(a) == 1
      a_serves_as_before!(ctx)

      send(holder, :let_go)
      Wait.wait_until(fn -> Gate.tickets(a) == 0 end, 5_000, "the held ticket returned")

      Participant.plan!(a, %{flush: flushed, outstanding: fn _instance -> [:queued_turn] end})
      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}

      refute_received :flushed
      refute_received {:persisted, _state}
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  describe "an operator's close" do
    test "ends A's connected socket and leaves B's, then closes A", %{a: a} = ctx do
      {{:ok, _socket}, a_socket} = socket!(:a)
      socket_ref = Process.monitor(a_socket)
      Participant.plan!(a, %{flush: pause(:flush), close: pause(:close)})

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)

      # Phase 1, flushing: the socket was told to go, its ticket returned.
      owner = paused!(:flush)
      assert_receive {:DOWN, ^socket_ref, :process, ^a_socket, {:shutdown, :disconnected}}, 5_000
      assert CyfrWeb.LiveInstances.pids(:socket, a) == []
      assert Gate.state(a) == :closing
      assert {:error, :closing} = Gate.admit(a)
      b_serves!(ctx)
      go(owner, :flush)

      # Phase 2.
      owner = paused!(:close)
      assert Gate.state(a) == :closed
      b_serves!(ctx)
      go(owner, :close)

      assert {:ok, %DateTime{} = wake_at} = Task.await(closing, 15_000)
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      b_serves!(ctx)
    end

    # The 30 s are the production constant (`Cyfr.Instances.Owner`'s
    # operator wait), waited out whole.
    @tag timeout: 120_000
    test "whose ticket never returns answers :busy after its 30 s wait, and A serves as before",
         %{a: a} = ctx do
      holder = hold!(a)
      started = System.monotonic_time(:millisecond)
      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)

      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
      b_serves!(ctx)

      assert Task.await(closing, 60_000) == {:error, :busy}
      assert System.monotonic_time(:millisecond) - started >= 30_000
      assert Process.alive?(holder)
      assert Gate.tickets(a) == 1
      refute_received {:persisted, _state}
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  # ── the count ────────────────────────────────────────────────────────

  describe "an admission racing the close's count" do
    test "either got a ticket the count holds or was refused :closing, never admitted after it",
         %{a: a} = ctx do
      rounds =
        for _round <- 1..200 do
          {admitters, admitted, counted} = race(a, fn -> Gate.begin_close(a) end)
          assert counted == {:ok, admitted}
          assert Gate.tickets(a) == admitted
          :ok = Gate.reopen(a)
          end_round(a, admitters)
          admitted
        end

      # The race was run: some rounds counted admissions on both sides of
      # the count.
      assert Enum.any?(rounds, &(&1 in 1..(@admitters - 1))), "no round split: #{inspect(rounds)}"

      # Through the close: an idle close answers :busy for any ticket the
      # count holds and goes on to flush only with none (where this
      # participant's flush undoes it).
      Participant.plan!(a, %{flush: fn _instance -> {:error, :undone} end})

      for _round <- 1..30 do
        {admitters, admitted, counted} =
          race(a, fn -> Instances.close(a.id, :idle, fn _state -> :ok end) end)

        if admitted > 0,
          do: assert(counted == {:error, :busy}),
          else: assert(counted == {:error, {:failed, :flush, {Participant, :undone}}})

        assert Gate.state(a) == :open
        end_round(a, admitters)
      end

      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  # ── phase 1 undone ───────────────────────────────────────────────────

  describe "a close that fails before it commits" do
    test "at a flush after the other participants flushed: the gate opens again and A serves " <>
           "as before",
         %{a: a} = ctx do
      test = self()

      Participant.plan!(a, %{
        flush: fn _instance -> {:error, :disk_full} end,
        close: told(test, :closed_rows)
      })

      assert Instances.close(a.id, :idle, persist()) ==
               {:error, {:failed, :flush, {Participant, :disk_full}}}

      refute_received {:persisted, _state}
      refute_received :closed_rows
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end

    test "at persist, after every participant flushed: the gate opens again and A serves as before",
         %{a: a} = ctx do
      test = self()

      Participant.plan!(a, %{
        flush: told(test, :flushed),
        close: told(test, :closed_rows)
      })

      unwritten = fn %{state: :closing} -> {:error, :index_unwritten} end

      assert Instances.close(a.id, :idle, unwritten) ==
               {:error, {:failed, :persist, :index_unwritten}}

      assert_received :flushed
      refute_received :closed_rows
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  # ── phase 2 ──────────────────────────────────────────────────────────

  describe "a failure after the close committed" do
    test "ends the opening for good: no opening of A is started again, and an open of its " <>
           "description opens it under a new activation",
         %{a: a} = ctx do
      test = self()
      watch_closed!(a.id)

      Participant.plan!(a, %{
        close: pause(:close, fn -> raise "this participant could not close" end)
      })

      # `persist` reads the lease while it runs: still this activation's.
      persist = fn state ->
        send(test, {:persisted, state, lease_row!(a).owner})
        :ok
      end

      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:close)
      activation = a.activation
      assert_received {:persisted, %{state: :closing}, ^activation}

      assert Gate.state(a) == :closed
      assert Instances.fetch(a.id) == :error
      b_serves!(ctx)

      {:ok, opener, _footprint} = Openings.lookup({:owner, a.id})
      opener_ref = Process.monitor(opener)
      go(owner, :close)

      assert {:error, {:failed, :close, {Participant, _raised}}} = Task.await(closing, 15_000)

      assert_receive {:DOWN, ^opener_ref, :process, ^opener, _reason}, 5_000

      assert_receive {:closed_seen, ^a, _lookup}, 5_000

      # The supervisor restarts a child in the same step that removes the
      # exited one, so once the exited owner is gone from its children a
      # restart would already be there.
      Wait.wait_until(
        fn ->
          not Enum.any?(
            DynamicSupervisor.which_children(Instances.Supervisor),
            &match?({_id, ^opener, _type, _modules}, &1)
          )
        end,
        5_000,
        "the exited owner leaving the supervisor"
      )

      assert Openings.lookup({:owner, a.id}) == :error
      assert Instances.fetch(a.id) == :error
      assert {:error, :closed} = Gate.admit(a)
      b_serves!(ctx)

      assert {:ok, next} = Instances.open(ctx.a_description)
      assert next.id == a.id
      refute next.activation == a.activation
      serves!(next)
      b_serves!(ctx)
    end

    test "a request that arrives during it is served by the next opening, under a new " <>
           "activation",
         %{a: a} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      watch_closed!(a.id)

      Participant.plan!(a, %{
        close: pause(:close, fn -> raise "this participant could not close" end)
      })

      closing = Task.async(fn -> Instances.close(a.id, :idle, fn _state -> :ok end) end)
      owner = paused!(:close)

      # A request arrives during phase 2 and waits for the next opening.
      request = Task.async(fn -> request!(:a) end)

      Wait.wait_until(
        fn -> Process.info(request.pid, :status) == {:status, :waiting} end,
        5_000,
        "the request waiting"
      )

      go(owner, :close)

      assert {:error, {:failed, :close, {Participant, _raised}}} = Task.await(closing, 15_000)
      assert_receive {:closed_seen, ^a, lookup}, 5_000
      refute lookup == {:ok, a}

      next = Task.await(request, 30_000)
      assert next.id == a.id
      refute next.activation == a.activation
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^next}, 10_000
      serves!(next)
      assert {:error, :closed} = Gate.admit(a)
      b_serves!(ctx)
    end
  end

  # ── a close that succeeds ────────────────────────────────────────────

  describe "a close that succeeds" do
    test "answers the earliest wake time; the owner exits for good, :closed comes after the " <>
           "pools stopped, and a request opens A anew",
         %{a: a} = ctx do
      watch_closed!(a.id)
      {:ok, owner, _footprint} = Openings.lookup({:owner, a.id})
      owner_ref = Process.monitor(owner)
      # Sooner than the schedule's cursor, an hour away.
      due = DateTime.add(DateTime.utc_now(), 600, :second)

      Participant.plan!(a, %{
        wake_at: fn _instance -> due end,
        flush: pause(:flush),
        close: pause(:close)
      })

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      flushing = paused!(:flush)
      b_serves!(ctx)
      go(flushing, :flush)
      committed = paused!(:close)
      b_serves!(ctx)
      go(committed, :close)

      assert Task.await(closing, 15_000) == {:ok, due}
      assert_received {:persisted, %{state: :closing, wake_at: ^due}}
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, {:shutdown, :closed}}, 5_000
      assert_receive {:closed_seen, ^a, :none}, 5_000

      assert Openings.lookup({:owner, a.id}) == :error
      assert Instances.fetch(a.id) == :error
      assert Arca.Instance.lookup(a.id) == :none
      assert Gate.state(a) == :closed
      b_serves!(ctx)

      next = request!(:a)
      assert next.id == a.id
      refute next.activation == a.activation
      serves!(next)
      b_serves!(ctx)
    end

    test "with no participant's wake time answers 24 hours from now", %{a: a} = ctx do
      # A's schedule's cursor would be the earliest wake time: its row goes.
      on_file(a, fn ->
        Arca.Repo.query!("DELETE FROM cron_schedules WHERE id = ?1", [ctx.schedule])
      end)

      before = DateTime.utc_now()
      assert {:ok, wake_at} = Instances.close(a.id, :idle, persist())
      later = DateTime.utc_now()

      assert DateTime.compare(wake_at, DateTime.add(before, 24 * 3600, :second)) != :lt
      assert DateTime.compare(wake_at, DateTime.add(later, 24 * 3600, :second)) != :gt
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      b_serves!(ctx)
    end
  end

  # ── every exit ───────────────────────────────────────────────────────

  describe "a close's exit paths leave no gate closing" do
    test "the closer dying in phase 1 opens the gate again, and A serves as before",
         %{a: a} = ctx do
      _holder = hold!(a)
      test = self()
      persist = persist()

      closer =
        spawn(fn -> send(test, {:answered, Instances.close(a.id, :operator, persist)}) end)

      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
      Process.exit(closer, :kill)

      Wait.wait_until(fn -> Gate.state(a) == :open end, 5_000, "A's gate open again")
      refute_received {:persisted, _state}
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end

    test "the owner dying in phase 1 takes the gate with it; the next opening is another " <>
           "activation, open",
         %{a: a} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      _holder = hold!(a)
      {:ok, owner, _footprint} = Openings.lookup({:owner, a.id})
      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)

      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
      Process.exit(owner, :kill)

      assert Task.await(closing, 10_000) == {:error, :not_open}
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 10_000
      assert next.id == a.id
      refute next.activation == a.activation
      assert Gate.state(a) == :closed
      assert {:ok, _gate, {_activation, :open}} = Openings.lookup({:gate, a.id})
      serves!(next)
      b_serves!(ctx)
    end

    test "the lease lost during an operator's wait answers :not_open, ends the opening, and A " <>
           "opens again",
         %{a: a} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      _holder = hold!(a)
      lease = lease_of(a)
      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)
      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")

      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        on_file(a, fn ->
          Arca.Repo.update_all(Arca.Schemas.Lease, set: [lease_until: past])
        end)

      send(lease, :renew)

      assert Task.await(closing, 10_000) == {:error, :not_open}
      refute_received {:persisted, _state}
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :closed, instance: ^a}, 5_000
      assert Gate.state(a) == :closed
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 15_000
      assert next.id == a.id
      refute next.activation == a.activation
      serves!(next)
      b_serves!(ctx)
    end

    # The same loss, with the wait's next round reached while the ending
    # opening has stopped its gate and not yet the rest of its pieces: the
    # round asks the participants to quiesce, and this participant holds
    # that round until A's gate is gone, as a round's timer can fire then.
    test "the lease lost during an operator's wait answers :not_open when a round meets the " <>
           "gate already gone",
         %{a: a} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      _holder = hold!(a)
      lease = lease_of(a)
      {:ok, owner, _footprint} = Openings.lookup({:owner, a.id})
      test = self()

      Participant.plan!(a, %{
        quiesce: fn instance ->
          receive do
            :hold_round ->
              send(test, :round_held)

              receive do
                :lease_lost -> :ok
              end

              Wait.wait_until(
                fn -> not match?({:ok, _gate, {_, _}}, Openings.lookup({:gate, instance.id})) end,
                5_000,
                "A's gate gone"
              )

              send(test, {:round_met, Arca.Instance.lookup(instance.id)})
          after
            0 -> :ok
          end

          :ok
        end
      })

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)
      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
      send(owner, :hold_round)
      assert_receive :round_held, 5_000

      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        on_file(a, fn ->
          Arca.Repo.update_all(Arca.Schemas.Lease, set: [lease_until: past])
        end)

      send(lease, :renew)
      send(owner, :lease_lost)

      assert_receive {:round_met, _pools}, 10_000
      assert Task.await(closing, 10_000) == {:error, :not_open}
      refute_received {:persisted, _state}
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 15_000
      assert next.id == a.id
      refute next.activation == a.activation
      serves!(next)
      b_serves!(ctx)
    end
  end

  # ── what an ended activation reaches ─────────────────────────────────

  describe "after A closed and opened again" do
    test "a ticket, a write and a timer of the ended activation are refused, and B served " <>
           "throughout",
         %{a: a, scheduler: scheduler, schedule: schedule} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      assert {:ok, _wake_at} = Instances.close(a.id, :idle, persist())
      b_serves!(ctx)

      next = request!(:a)
      refute next.activation == a.activation
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^next}, 10_000

      assert {:error, :closed} = Gate.admit(a)
      assert {:error, :instance_closed} = write_read!(a, "late")
      refute probe(next) == [["late"]]

      # The timer A's ended opening armed, fired: nothing runs.
      send(scheduler, {:fire, a, schedule})
      assert {current, _armed_for, ^next} = timer(ctx, next)
      assert is_integer(Process.read_timer(current))

      assert %{rows: []} =
               on_file(next, fn ->
                 Arca.Repo.query!(
                   "SELECT id FROM schedule_occurrences WHERE schedule_id = ?1",
                   [schedule]
                 )
               end)

      b_serves!(ctx)
    end
  end

  describe "a worker callback of A's ended activation" do
    test "is refused after A opened again, by its opening's keys and by its member, while a " <>
           "callback of the next opening verifies, and B served throughout",
         %{a: a} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      {:ok, ended} = Opus.Keys.standing(a)
      late = callback_header(a, ended)
      assert {:ok, ^a, _fields, _hash} = Opus.Host.opening(late, now_ms())

      assert {:ok, _wake_at} = Instances.close(a.id, :idle, persist())
      b_serves!(ctx)
      next = request!(:a)
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^next}, 10_000
      {:ok, standing} = Opus.Keys.standing(next)

      # Signed with the ended opening's keys, which derive from its
      # activation: it fails the MAC under the next opening's.
      assert Opus.Host.opening(late, now_ms()) == {:error, :bad_mac}

      # Under the next opening's keys, naming the ended activation as its
      # member: refused for the member.
      assert Opus.Host.opening(
               callback_header(next, %{standing | member: ended.member}),
               now_ms()
             ) == {:error, :member_mismatch}

      assert {:ok, ^next, _fields, _hash} =
               Opus.Host.opening(callback_header(next, standing), now_ms())

      b_serves!(ctx)
    end
  end

  # What a lease's expiry can delete is what the opening's participants
  # hold here: the job claims it took lie in A's file, whose pools have
  # stopped by then, so they lapse with their own leases
  # (`Cyfr.Instances.Owner`'s "The end").
  describe "an expired lease of A" do
    test "ends the opening, its close deleting the ended activation's cache rows before the " <>
           "next opening starts; a late close of it leaves the next opening's, and B's stay",
         %{a: a, b: b} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      test = self()
      key = fn instance -> Arca.Cache.Keys.identity_unreachable(instance, "close-probe") end
      :ok = Arca.Cache.put(key.(a), :paused)
      :ok = Arca.Cache.put(key.(b), :paused)

      # This participant closes after every real one, in the ended
      # opening's owner, before the owner exits and the next opening starts.
      Participant.plan!(a, %{
        close: fn instance ->
          send(test, {:closing_read, instance, Arca.Cache.get(key.(instance))})
          :ok
        end
      })

      lease = lease_of(a)
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        on_file(a, fn ->
          Arca.Repo.update_all(Arca.Schemas.Lease, set: [lease_until: past])
        end)

      send(lease, :renew)

      assert_receive {:closing_read, ^a, read}, 10_000
      assert read == :miss
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :closed, instance: ^a}, 5_000
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 15_000
      assert next.id == a.id
      refute next.activation == a.activation

      :ok = Arca.Cache.put(key.(next), :next)
      assert Arca.Cache.close(a) == :ok
      assert Arca.Cache.get(key.(next)) == {:ok, :next}
      assert Arca.Cache.get(key.(b)) == {:ok, :paused}
      serves!(next)
      b_serves!(ctx)
    end
  end

  describe "a request in flight during an operator's close" do
    test "holds the close in its wait by its ticket alone, nothing outstanding: no participant " <>
           "flushes until its read is done and its ticket back",
         %{a: a} = ctx do
      test = self()
      Participant.plan!(a, %{quiesce: told(test, :asked), flush: told(test, :flushed)})

      request =
        spawn(fn ->
          {:ok, ticket} = Gate.admit(a)
          send(test, {:admitted, self()})

          receive do
            :go -> :ok
          end

          send(test, {:read, self(), write_read!(a, "in flight")})
          Gate.release(ticket)
        end)

      on_exit(fn -> Process.exit(request, :kill) end)
      assert_receive {:admitted, ^request}, 5_000

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)

      # The wait's first round asked every participant to quiesce, and no
      # participant has work outstanding: the request's ticket is all that
      # is out, and rounds go by with no participant flushing.
      assert_receive :asked, 5_000
      assert Gate.state(a) == :closing
      assert Enum.flat_map(Instances.participants(), &List.wrap(&1.outstanding(a))) == []
      refute_receive :flushed, 1_000
      assert_received :asked
      assert Gate.tickets(a) == 1
      assert Process.alive?(request)
      send(request, :go)

      assert_receive {:read, ^request, read}, 5_000
      assert read == [["in flight"]]
      assert_receive :flushed, 5_000
      assert {:ok, %DateTime{}} = Task.await(closing, 15_000)
      b_serves!(ctx)
    end
  end

  # ── what an opening starts from ──────────────────────────────────────

  describe "the cache" do
    test "rows an opening killed left are not read by the next opening; B's stay",
         %{a: a, b: b} = ctx do
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      key = fn instance -> Arca.Cache.Keys.identity_unreachable(instance, "close-probe") end
      :ok = Arca.Cache.put(key.(a), :paused)
      :ok = Arca.Cache.put(key.(b), :paused)

      {:ok, owner, _footprint} = Openings.lookup({:owner, a.id})
      Process.exit(owner, :kill)

      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: %Instance{id: id} = next}
                     when id == a.id,
                     15_000

      refute next.activation == a.activation
      assert Arca.Cache.get(key.(next)) == :miss
      assert Arca.Cache.get(key.(b)) == {:ok, :paused}
      b_serves!(ctx)
    end

    test "rows a closed opening left are not read by the next opening; B's stay",
         %{a: a, b: b} = ctx do
      key = fn instance -> Arca.Cache.Keys.identity_unreachable(instance, "close-probe") end
      :ok = Arca.Cache.put(key.(a), :paused)
      :ok = Arca.Cache.put(key.(b), :paused)

      assert {:ok, _wake_at} = Instances.close(a.id, :idle, persist())
      next = request!(:a)

      refute next.activation == a.activation
      assert Arca.Cache.get(key.(next)) == :miss
      assert Arca.Cache.get(key.(b)) == {:ok, :paused}
      b_serves!(ctx)
    end
  end

  describe "an opening ended while the scheduler loads it" do
    # The scheduler every CYFR shares reads an opening's rows when it
    # opens; an opening that ends part-way through that read is that
    # opening closed, and the scheduler goes on.
    test "leaves the scheduler the same process and B's timers as they were, and A's next " <>
           "opening loads its schedules",
         %{a: a, b: b, a_description: a_description, scheduler: scheduler} = ctx do
      :ok = close!(a.id)
      b_timers = timers_of(scheduler, b)

      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.end_during_read/4, %{
          handler: handler,
          read: :occurrences,
          scheduler: scheduler,
          id: a.id,
          test: self()
        })

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, opened} = Instances.open(a_description, restart: :temporary)
      assert_receive {:ended_during_read, ^opened}, 10_000

      # The scheduler has handled the opening past its ended read.
      _ = :sys.get_state(scheduler)
      assert Process.whereis(Scheduler) == scheduler
      assert timers_of(scheduler, b) == b_timers

      assert {:ok, next} = Instances.open(a_description, restart: :temporary)

      Wait.wait_until(
        fn -> match?({_timer, _armed_for, ^next}, timer(ctx, next)) end,
        5_000,
        "A's schedule armed for its next opening"
      )

      assert Process.whereis(Scheduler) == scheduler
      assert timers_of(scheduler, b) == b_timers
      b_serves!(ctx)
    end

    test "or fires its schedule leaves the scheduler the same process and B's timers as they were",
         %{a: a, b: b, a_description: a_description, scheduler: scheduler, schedule: schedule} =
           ctx do
      :ok = close!(a.id)
      assert {:ok, opened} = Instances.open(a_description, restart: :temporary)

      Wait.wait_until(
        fn -> match?({_timer, _armed_for, ^opened}, timer(ctx, opened)) end,
        5_000,
        "A's schedule armed for its opening"
      )

      b_timers = timers_of(scheduler, b)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.end_during_read/4, %{
          handler: handler,
          read: :claim,
          scheduler: scheduler,
          id: a.id,
          test: self()
        })

      on_exit(fn -> :telemetry.detach(handler) end)

      # A's timer, come due: the fire claims the schedule's occurrence.
      send(scheduler, {:fire, opened, schedule})
      assert_receive {:ended_during_read, ^opened}, 10_000

      _ = :sys.get_state(scheduler)
      assert Process.whereis(Scheduler) == scheduler
      assert timers_of(scheduler, b) == b_timers
      b_serves!(ctx)
    end
  end

  # Every timer the scheduler holds for `instance`'s CYFR, whole.
  defp timers_of(scheduler, %Instance{id: id}),
    do: Map.filter(:sys.get_state(scheduler).timers, fn {{cyfr, _id}, _timer} -> cyfr == id end)

  @doc false
  # In the scheduler, at its first read of A's file under an opening of A
  # that is `config.read`'s (`:occurrences`, a recovery's read of the
  # occurrences; `:claim`, a fire's claim of one): that opening's owner is
  # killed and its pools are gone before the read returns, so the same
  # work's next read meets an ended opening's pool.
  def end_during_read(_event, _measurements, metadata, config) do
    with true <- self() == config.scheduler,
         true <- reading?(config.read, metadata),
         {:ok, %Instance{id: id} = instance, _role} when id == config.id <-
           Arca.Instance.binding() do
      :telemetry.detach(config.handler)
      {:ok, owner, _footprint} = Openings.lookup({:owner, id})
      ref = Process.monitor(owner)
      Process.exit(owner, :kill)

      receive do
        {:DOWN, ^ref, :process, ^owner, _reason} -> :ok
      end

      Wait.wait_until(
        fn -> not Arca.Instance.open?(instance) end,
        5_000,
        "A's pools gone"
      )

      send(config.test, {:ended_during_read, instance})
    end

    :ok
  end

  defp reading?(:occurrences, metadata), do: metadata[:source] == "schedule_occurrences"

  defp reading?(:claim, _metadata) do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)

    Enum.any?(frames, fn {module, function, _arity, _location} ->
      module == Arca.ScheduleOccurrences and String.contains?(Atom.to_string(function), "claim")
    end)
  end

  describe "an opening with restart: :temporary" do
    # A hosting application's opening: the owners' supervisor never opens
    # it again, so a CYFR whose opening keeps ending spends none of the
    # restart limit every owner shares (its fourth restart within five
    # seconds would stop B's opening with it).
    test "that ends is not opened again: A's ended four times within five seconds leaves the " <>
           "owners' supervisor and B's opening as they were",
         %{a: a, b: b, a_description: a_description} = ctx do
      owners = Process.whereis(Instances.Supervisor)
      :ok = close!(a.id)

      for _round <- 1..4 do
        assert {:ok, opened} = Instances.open(a_description, restart: :temporary)
        refute opened.activation == a.activation
        # A caller with the default joins that opening and gets its answer.
        assert Instances.open(a_description) == {:ok, opened}

        {:ok, owner, _footprint} = Openings.lookup({:owner, a.id})
        ref = Process.monitor(owner)
        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 5_000

        # Its gate goes with the rest of its opening, a moment after.
        Wait.wait_until(
          fn -> Openings.lookup({:owner, a.id}) == :error and Instances.fetch(a.id) == :error end,
          5_000,
          "A's ended opening gone"
        )
      end

      # Nothing opens A again by itself.
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      id = a.id
      refute_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: %Instance{id: ^id}}, 1_000
      assert Openings.lookup({:owner, a.id}) == :error

      assert DynamicSupervisor.which_children(owners)
             |> Enum.map(fn {_id, pid, _type, _modules} -> pid end)
             |> Enum.reject(&(&1 == :restarting))
             |> length() == 1

      assert Process.whereis(Instances.Supervisor) == owners
      assert restarts_counted() == 0
      assert Instances.fetch(b.id) == {:ok, b}
      b_serves!(ctx)
    end
  end

  describe "the outbox" do
    test "an operator's close that leaves a record pending stores a wake time of now",
         %{a: a} = ctx do
      athanor = Sanctum.TestContext.athanor_id()

      record =
        Prima.OutboxRecord.schedule_outcome(%{
          occurrence: %{
            id: "occ_close_#{System.unique_integer([:positive])}",
            athanor_id: athanor,
            scheduled_for: ~U[2026-10-16 12:00:00.000000Z],
            execution_id: "exec_close",
            note_revision_read: nil
          },
          schedule: %{
            id: "sched_close",
            profile_id: "prof_close",
            updated_at: ~U[2026-10-16 12:00:01.000001Z]
          },
          consent_revision: 3,
          keep: {true, "nightly"},
          output: %{"rows" => 1}
        })

      :ok = on_file(a, fn -> Arca.Outbox.put!(Prima.Actor.in_athanor(a, athanor), record) end)

      before = DateTime.utc_now()
      persist = persist()
      assert {:ok, wake_at} = Instances.close(a.id, :operator, persist)
      later = DateTime.utc_now()

      assert DateTime.compare(wake_at, before) != :lt
      assert DateTime.compare(wake_at, later) != :gt
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      b_serves!(ctx)
    end
  end

  describe "a timer's work of A while A's gate closes" do
    test "writes nothing to A's file after the close's count; once the close fails it does",
         %{a: a} do
      Prima.Test.Env.put_app_env(:cyfr, :schedule_notes_enabled, true)

      Participant.plan!(a, %{
        outstanding: pause(:outstanding, fn -> [] end),
        flush: fn _instance -> {:error, :disk_full} end
      })

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:outstanding)
      assert Gate.state(a) == :closing

      # A record pending for the schedule notes' keeper in A's outbox, as a
      # run's finish leaves one, and the keeper ticking every 100 ms over
      # the open CYFRs, as it does in a running server.
      athanor = Sanctum.TestContext.athanor_id()
      actor = Prima.Actor.in_athanor(a, athanor)
      now = DateTime.utc_now()

      record =
        Prima.OutboxRecord.schedule_outcome(%{
          occurrence: %{
            id: Prima.UUID7.generate_id("occ"),
            athanor_id: athanor,
            scheduled_for: now,
            execution_id: Prima.UUID7.execution_id(),
            note_revision_read: nil
          },
          schedule: %{id: "sched_unkept", profile_id: "prof_unkept", updated_at: now},
          consent_revision: nil,
          keep: {false, nil},
          output: "not for keeping"
        })

      :ok = on_file(a, fn -> Arca.Outbox.put!(actor, record) end)
      source = Prima.OutboxRecord.source(record)
      outcome = fn -> Arca.ConsumerReceipts.outcome(actor, "schedule_notes", source) end
      assert outcome.() == :none

      _keeper = start_supervised!({Aqua.ScheduleNotes, tick_ms: 100})

      # sleep-ok: ten of the keeper's ticks, each over every open CYFR, while A's gate is closing
      Process.sleep(1_000)
      during = outcome.()

      go(owner, :outstanding)
      assert Task.await(closing, 15_000) == {:error, {:failed, :flush, {Participant, :disk_full}}}
      assert Gate.state(a) == :open

      Wait.wait_until(fn -> outcome.() == {:ok, "applied"} end, 5_000, "the keeper drained A")
      assert during == :none
    end
  end

  describe "Sanctum's work of A past its caller's ticket" do
    test "a provisioning keeper of A holds an idle close of A busy while its attempt holds no " <>
           "ticket, reported for A's opening alone",
         %{a: a, b: b} = ctx do
      test = self()

      # An attempt holding A's athanor's claim in a process that holds no
      # ticket of A's gate, as a killed attempt's keeper is left: the
      # keeper renews and gives the claim back on its own.
      attempt =
        spawn(fn ->
          Sanctum.Provisioning.under_claim(a, Sanctum.TestContext.athanor_id(), "provision", fn
            _claim ->
              send(test, {:holding, self()})
              receive do: (:let_go -> :ok)
          end)
        end)

      on_exit(fn -> Process.exit(attempt, :kill) end)
      assert_receive {:holding, ^attempt}, 5_000

      assert Gate.tickets(a) == 0
      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}
      assert [{:provisioning_keeper, keeper}] = Sanctum.Outstanding.outstanding(a)
      assert Process.alive?(keeper)
      assert Sanctum.Outstanding.outstanding(b) == []

      send(attempt, :let_go)
      Wait.wait_until(fn -> not Process.alive?(keeper) end, 5_000, "the keeper ended")
      assert Sanctum.Outstanding.outstanding(a) == []
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  describe "retention" do
    test "an opening after a close runs a retention cycle", %{a: a} = ctx do
      _scheduler = retention!()
      assert retention_ran?(a)

      assert {:ok, _wake_at} = Instances.close(a.id, :idle, persist())
      next = request!(:a)

      Wait.wait_until(fn -> retention_ran?(next) end, 15_000, "the next opening's cycle run")
      b_serves!(ctx)
    end

    test "an operator's close ends a held cycle, and the next opening's cycle takes the claim " <>
           "and runs",
         %{a: a} = ctx do
      hold_cycle!(a.id, Cyfr.RetentionScheduler)
      _scheduler = retention!([a.id])
      assert_receive {:cycle_held, cycle}, 15_000

      # The held cycle holds A's ticket and A's live claim.
      assert Gate.tickets(a) == 1
      assert {:ok, %{owner: owner} = claim} = retention_claim(a)
      assert owner == a.activation
      assert Arca.JobClaims.live?(a, claim)
      cycle_ref = Process.monitor(cycle)

      persist = persist()
      assert {:ok, _wake_at} = Instances.close(a.id, :operator, persist)
      assert_received {:DOWN, ^cycle_ref, :process, ^cycle, :killed}

      next = request!(:a)
      Wait.wait_until(fn -> retention_ran?(next) end, 15_000, "the next opening's cycle run")
      b_serves!(ctx)
    end
  end

  describe "a fill of A's athanor" do
    test "is ended by an operator's close inside its wait, its keeper gives the claim back, " <>
           "and the next opening's first need fills it; B's fill runs on",
         %{a: a, b: b, a_person: person} = ctx do
      fill_seed!()
      a_fill = held_fill!(person)
      b_fill = held_fill!(%{person | instance: b})

      # Each holds a ticket of its opening and its athanor's claim, under a
      # keeper its opening's close waits for.
      assert Gate.tickets(a) == 1
      assert [{:provisioning_keeper, keeper}] = Sanctum.Outstanding.outstanding(a)
      assert [{:provisioning_keeper, b_keeper}] = Sanctum.Outstanding.outstanding(b)
      assert {:ok, %{fence: fence, outcome: nil} = held} = fill_claim(person)
      assert String.starts_with?(held.owner, a.activation <> "/")

      # Another opening of A's CYFR is not this one: its quiesce ends nothing.
      :ok = Compendium.Provisioning.quiesce(%{a | activation: b.activation})
      assert Process.alive?(a_fill)

      fill_ref = Process.monitor(a_fill)
      keeper_ref = Process.monitor(keeper)
      started = System.monotonic_time(:millisecond)
      assert {:ok, %DateTime{}} = Instances.close(a.id, :operator, persist())
      assert System.monotonic_time(:millisecond) - started < 30_000
      assert_receive {:DOWN, ^fill_ref, :process, ^a_fill, :killed}, 5_000
      assert_receive {:DOWN, ^keeper_ref, :process, ^keeper, _gave_back}, 5_000
      assert Process.alive?(b_fill) and Process.alive?(b_keeper)

      # Given back by the keeper, not left to its lease: the next opening's
      # first need takes the claim at the next fence and fills the athanor.
      next = %{person | instance: request!(:a)}
      assert {:ok, %{fence: ^fence, outcome: "released"}} = fill_claim(next)
      :ok = Sanctum.Provisioning.start_provisioning(next)
      send(b_fill, :go)

      for at <- [next, %{person | instance: b}] do
        Wait.wait_until(
          fn -> Sanctum.Provisioning.status(at) == :ready end,
          30_000,
          "the athanor at #{at.instance.id} filled"
        )
      end

      :ok = Cyfr.Test.Fill.ended!(self())
      assert {:ok, %{fence: next_fence, owner: owner, outcome: "ready"}} = fill_claim(next)
      assert next_fence == fence + 1
      assert String.starts_with?(owner, next.instance.activation <> "/")
      b_serves!(ctx)
    end

    test "is not ended by an idle close, which answers :busy; the fill then ends ready",
         %{a: a, a_person: person} = ctx do
      fill_seed!()
      fill = held_fill!(person)
      assert [{:provisioning_keeper, keeper}] = Sanctum.Outstanding.outstanding(a)

      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}
      assert Process.alive?(fill) and Process.alive?(keeper)
      assert Gate.tickets(a) == 1
      assert {:ok, %{outcome: nil}} = fill_claim(person)

      send(fill, :go)

      Wait.wait_until(
        fn -> Sanctum.Provisioning.status(person) == :ready end,
        30_000,
        "A's athanor filled"
      )

      :ok = Cyfr.Test.Fill.ended!(self())
      assert Gate.tickets(a) == 0
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  # A seed tree of the case's own: the suite's Aqua tree and a bundle of
  # one reagent with no published dependency, which a fill copies in and
  # mints for with no registry. It lies outside the checkout, whose every
  # `.wasm` a component admission case reads as one git tracks.
  defp fill_seed!() do
    seed = Path.join(System.tmp_dir!(), "close_fill_seed_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(seed) end)
    reagent = Path.join([seed, "entries", "local", "r", "foo", "1.0.0"])
    Cyfr.Test.Guests.lay!(reagent, :reagent)

    File.write!(
      Path.join(reagent, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "foo",
        "version" => "1.0.0",
        "caps" => %{"egress" => %{"domains" => []}}
      })
    )

    File.cp_r!(
      Path.join(Application.fetch_env!(:arca, :seed_path), "aqua"),
      Path.join(seed, "aqua")
    )

    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
  end

  # The first need's fill of `person`'s athanor at its CYFR, started and
  # held under the athanor's claim at its first read of the athanor, as a
  # pull of minutes holds it: the fill's task waits there for `:go`.
  # Answers the task.
  defp held_fill!(%Sanctum.Context{instance: %Instance{id: id}} = person) do
    handler = "close-fill-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        &__MODULE__.hold_fill_query/4,
        {self(), handler, id}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok = Sanctum.Provisioning.start_provisioning(person)
    assert_receive {:fill_held, ^id, fill}, 10_000
    on_exit(fn -> Process.exit(fill, :kill) end)
    fill
  end

  # A fill task the test started, bound to the CYFR `id`, at a read of the
  # athanor outside a transaction: the first is the attempt's, under its
  # claim. Once.
  @doc false
  def hold_fill_query(_event, _measurements, %{source: "athanors"}, {test, handler, id}) do
    with true <- test in Process.get(:"$callers", []),
         {:ok, %Instance{id: ^id}, _role} <- Arca.Instance.binding(),
         false <- Arca.Repo.in_transaction?(),
         true <- self() in Task.Supervisor.children(Compendium.ProvisioningSupervisor) do
      :telemetry.detach(handler)
      send(test, {:fill_held, id, self()})

      receive do
        :go -> :ok
      after
        60_000 -> :ok
      end
    end

    :ok
  end

  def hold_fill_query(_event, _measurements, _metadata, _config), do: :ok

  defp fill_claim(%Sanctum.Context{instance: instance, athanor_id: athanor_id}),
    do: Arca.ProvisioningClaims.current(%Prima.Actor{instance: instance, athanor_id: athanor_id})

  describe "an operator's close of A's other connections" do
    test "ends A's frame connection and device socket, and leaves B's", %{a: a, b: b} = ctx do
      a_frame =
        Cyfr.Test.FrameSocket.connect(:shared, Prima.UUID7.request_id(),
          instance: a,
          entry: :proxy
        )

      b_frame =
        Cyfr.Test.FrameSocket.connect(:shared, Prima.UUID7.request_id(),
          instance: b,
          entry: :proxy
        )

      for frame <- [a_frame, b_frame], do: Cyfr.Test.FrameSocket.state(frame)

      a_device = device!(:a)
      b_device = device!(:b)
      assert CyfrWeb.LiveInstances.pids(:device, a) == [a_device]
      assert CyfrWeb.LiveInstances.pids(:frame, a) == [a_frame]

      persist = persist()
      assert {:ok, _wake_at} = Instances.close(a.id, :operator, persist)

      assert_receive {:socket_closed, ^a_frame, 1001, "closing"}, 5_000

      assert_receive {:device_answer, ^a_device, {:stop, :normal, {1001, "closing"}, _state}},
                     5_000

      refute_received {:socket_closed, ^b_frame, _code, _reason}
      refute_received {:device_answer, ^b_device, _answer}
      assert %{instance: ^b} = Cyfr.Test.FrameSocket.state(b_frame)
      assert Process.alive?(b_device)
      assert CyfrWeb.LiveInstances.pids(:device, b) == [b_device]

      Process.exit(b_device, :kill)
      Wait.wait_until(fn -> Gate.tickets(b) == 1 end, 5_000, "B's device ticket returned")
      b_serves!(ctx)
    end
  end

  # ── schedules ────────────────────────────────────────────────────────

  describe "a schedule of A" do
    test "with no cursor, closed before its next fire: the close wakes A at that fire, and the " <>
           "opening at it fires it once",
         %{a: a} = ctx do
      due = DateTime.add(DateTime.utc_now(), 2, :second)
      id = uncursored!(ctx, due, 3_600_000)

      assert {:ok, wake_at} = Instances.close(a.id, :idle, persist())
      assert DateTime.compare(wake_at, due) == :eq
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      b_serves!(ctx)

      Wait.wait_until(
        fn -> DateTime.compare(DateTime.utc_now(), due) != :lt end,
        5_000,
        "the wake time reached"
      )

      next = request!(:a)
      fired_once!(ctx, next, id, due)
      b_serves!(ctx)
    end

    test "with no cursor, whose close fails at persist after its flush stored one: the gate " <>
           "opens again and the armed timer fires that occurrence once",
         %{a: a} = ctx do
      due = DateTime.add(DateTime.utc_now(), 1, :second)
      id = uncursored!(ctx, due, 2_000)
      unwritten = fn %{state: :closing} -> {:error, :index_unwritten} end

      assert Instances.close(a.id, :idle, unwritten) ==
               {:error, {:failed, :persist, :index_unwritten}}

      assert DateTime.compare(cursor(a, id), due) == :eq
      assert Gate.state(a) == :open

      fired_once!(ctx, a, id, due)
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end

    test "falling due while A's gate closes is refused and asked again, and fires once the " <>
           "close fails",
         %{a: a, a_person: person, scheduler: scheduler} = ctx do
      id = "sched_refused_#{System.unique_integer([:positive])}"
      schedule!(person, id)
      Participant.plan!(a, %{flush: pause(:flush, fn -> {:error, :disk_full} end)})

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:flush)

      # Due as A's gate closes: its timer, armed for it, fires at once.
      due = DateTime.add(DateTime.utc_now(), -1, :second)
      :ok = put_cursor!(a, id, due)
      :ok = Scheduler.update(a, id)

      Wait.wait_until(
        fn -> match?({_ref, :retry, ^a}, timer(scheduler, a, id)) end,
        5_000,
        "the refused fire asked again"
      )

      assert occurrences(ctx, a, id) == []
      assert DateTime.compare(cursor(a, id), due) == :eq
      b_serves!(ctx)
      go(owner, :flush)

      assert Task.await(closing, 15_000) == {:error, {:failed, :flush, {Participant, :disk_full}}}
      assert Gate.state(a) == :open
      fired_once!(ctx, a, id, due)
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end

    test "whose cursor is overdue makes the close's wake time now, never a past time",
         %{a: a, schedule: id} = ctx do
      Participant.plan!(a, %{outstanding: pause(:outstanding, fn -> [] end)})

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:outstanding)

      # Overdue by two hours, written while A's gate closes, so no fire
      # claims it first.
      :ok = put_cursor!(a, id, DateTime.add(DateTime.utc_now(), -7_200, :second))
      before = DateTime.utc_now()
      go(owner, :outstanding)

      assert {:ok, wake_at} = Task.await(closing, 15_000)
      later = DateTime.utc_now()
      assert DateTime.compare(wake_at, before) != :lt
      assert DateTime.compare(wake_at, later) != :gt
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      b_serves!(ctx)
    end
  end

  # The 15 s are the scheduler's own wait for its answer at a close
  # (`Opus.Schedules.Scheduler`'s close calls), waited out whole: the real
  # scheduler is suspended, and resumed before the case ends.
  describe "a scheduler that does not answer" do
    @tag timeout: 120_000
    test "makes an idle close of A answer :busy, and no participant flushes",
         %{a: a, scheduler: scheduler} = ctx do
      id = uncursored!(ctx, DateTime.add(DateTime.utc_now(), 600, :second), 3_600_000)
      test = self()
      Participant.plan!(a, %{flush: told(test, :flushed)})

      persist = persist()
      :ok = :sys.suspend(scheduler)

      try do
        closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
        Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
        b_serves!(ctx)
        assert Task.await(closing, 30_000) == {:error, :busy}
      after
        :sys.resume(scheduler)
      end

      refute_received :flushed
      refute_received {:persisted, _state}
      assert cursor(a, id) == nil
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end

    @tag timeout: 120_000
    test "at its flush fails an operator's close of A before it commits, and A serves as before",
         %{a: a, scheduler: scheduler} = ctx do
      # The scheduler answered this round's count, and goes quiet before
      # the flushes.
      Participant.plan!(a, %{
        outstanding: fn _instance ->
          :ok = :sys.suspend(scheduler)
          []
        end
      })

      persist = persist()

      try do
        closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)
        Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
        b_serves!(ctx)

        assert Task.await(closing, 30_000) ==
                 {:error, {:failed, :flush, {Scheduler, :scheduler_unanswered}}}
      after
        :sys.resume(scheduler)
      end

      refute_received {:persisted, _state}
      assert Gate.state(a) == :open
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  describe "a schedule of A with no cursor falling due while A's gate closes" do
    test "is fired once by the opening after the close commits", %{a: a} = ctx do
      Participant.plan!(a, %{outstanding: pause(:outstanding, fn -> [] end)})
      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:outstanding)

      due = DateTime.add(DateTime.utc_now(), 1, :second)
      id = uncursored!(ctx, due, 200)

      t0 = System.monotonic_time(:millisecond)

      Wait.wait_until(
        fn ->
          System.monotonic_time(:millisecond) - t0 >= 600 and
            match?({_ref, _armed_for, ^a}, timer(ctx.scheduler, a, id))
        end,
        5_000,
        "the refused fire asked again"
      )

      assert occurrences(ctx, a, id) == []
      go(owner, :outstanding)
      assert {:ok, _wake_at} = Task.await(closing, 15_000)

      Wait.wait_until(
        fn -> DateTime.compare(DateTime.utc_now(), due) != :lt end,
        5_000,
        "the due time reached"
      )

      next = request!(:a)
      fired_once!(ctx, next, id, due)
    end

    test "is fired once by A's opening after the close fails at a later flush", %{a: a} = ctx do
      Participant.plan!(a, %{
        outstanding: pause(:outstanding, fn -> [] end),
        flush: fn _instance -> {:error, :disk_full} end
      })

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:outstanding)

      due = DateTime.add(DateTime.utc_now(), 1, :second)
      id = uncursored!(ctx, due, 200)

      t0 = System.monotonic_time(:millisecond)

      Wait.wait_until(
        fn ->
          System.monotonic_time(:millisecond) - t0 >= 600 and
            match?({_ref, _armed_for, ^a}, timer(ctx.scheduler, a, id))
        end,
        5_000,
        "the refused fire asked again"
      )

      go(owner, :outstanding)
      assert Task.await(closing, 15_000) == {:error, {:failed, :flush, {Participant, :disk_full}}}
      assert Gate.state(a) == :open
      fired_once!(ctx, a, id, due)
    end
  end

  describe "the scheduler's recovery pass over A while A's gate closes" do
    test "ends no occurrence of A after the close's count; once the close fails it does",
         %{a: a, a_person: person, scheduler: scheduler, schedule: schedule} do
      Participant.plan!(a, %{
        outstanding: pause(:outstanding, fn -> [] end),
        flush: fn _instance -> {:error, :disk_full} end
      })

      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)
      owner = paused!(:outstanding)
      assert Gate.state(a) == :closing

      # A started occurrence of A's schedule whose execution is gone and
      # whose claimant is no opening, left in A's file as a crashed run
      # leaves one: a standing pass ends it uncertain.
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3600, :second)

      on_file(a, fn ->
        Arca.Repo.insert!(%Arca.Schemas.ScheduleOccurrence{
          id: "occ_lapsed",
          athanor_id: person.athanor_id,
          schedule_id: schedule,
          scheduled_for: an_hour_ago,
          state: "started",
          execution_id: "exec_gone",
          claimed_by: "gone",
          claimed_at: an_hour_ago
        })
      end)

      state = fn ->
        {:ok, row} =
          Arca.ScheduleOccurrences.get(Sanctum.Context.actor(person), "occ_lapsed")

        row.state
      end

      # The standing pass, as its timer sends it every two ticks and a
      # second, while A's gate is closing.
      send(scheduler, :standing_pass)
      _ = :sys.get_state(scheduler)
      during = state.()

      go(owner, :outstanding)
      assert Task.await(closing, 15_000) == {:error, {:failed, :flush, {Participant, :disk_full}}}
      assert Gate.state(a) == :open

      send(scheduler, :standing_pass)
      Wait.wait_until(fn -> state.() == "uncertain" end, 10_000, "the pass ended it once open")
      assert during == "started"
    end
  end

  # ── runners and programs ─────────────────────────────────────────────

  describe "an operator's close of A's runner" do
    test "stops it, keeps its queued turn on A's file, and the next opening's recovery takes " <>
           "the turn up; B's runner runs on",
         %{a: a, b: b} = ctx do
      thread = "thr_close_#{System.unique_integer([:positive])}"
      athanor = Sanctum.TestContext.athanor_id()
      for instance <- [a, b], do: thread!(instance, thread)

      {:ok, a_runner} = Aqua.Runner.ensure(a, thread, athanor)
      {:ok, b_runner} = Aqua.Runner.ensure(b, thread, athanor)
      ctx = Map.put(ctx, :b_tickets, 2)
      b_serves!(ctx)

      # A's runner waits on a call that never answers, a turn queued behind
      # it.
      stuck!(a_runner)
      turn = turn!(a, thread)
      queued = turn_status(a, turn)
      runner_ref = Process.monitor(a_runner)

      persist = persist()
      before = DateTime.utc_now()
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)
      Wait.wait_until(fn -> Gate.state(a) == :closing end, 5_000, "A's gate closing")
      b_serves!(ctx)

      # Its turn is on A's file to recover: A wakes at once.
      assert {:ok, wake_at} = Task.await(closing, 30_000)
      later = DateTime.utc_now()
      assert_received {:DOWN, ^runner_ref, :process, ^a_runner, _stopped}
      assert DateTime.compare(wake_at, before) != :lt
      assert DateTime.compare(wake_at, later) != :gt
      assert Aqua.Runner.whereis(b, thread) == b_runner
      b_serves!(ctx)

      next = request!(:a)
      assert turn_status(next, turn) == queued
      _recovery = start_supervised!(Aqua.RunnerRecovery)

      Wait.wait_until(
        fn -> turn_status(next, turn) != queued end,
        15_000,
        "the next opening's runner took the turn up"
      )

      assert Aqua.Runner.whereis(b, thread) == b_runner
      b_serves!(ctx)

      :ok = Aqua.Runner.quiesce(next)
      :ok = Aqua.Runner.quiesce(b)
    end
  end

  describe "a turn of A waiting on its sender's line alone" do
    test "lets A close idle once its runner's idle clock ran out, asks no wake, and gets no " <>
           "runner at A's next opening until a line reaches it",
         %{a: a, a_person: person} = ctx do
      person = %{person | origin: :interactive}
      turn = paused_turn!(person)
      {:ok, runner} = Aqua.Runner.ensure(a, turn.thread_id, person.athanor_id)

      assert %{running: false, paused: true, paused_reason: :uncertain} =
               Aqua.Runner.state(a, turn.thread_id, person.athanor_id)

      assert Gate.tickets(a) == 1
      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}

      # The runner's idle clock runs out: it stops, its ticket back.
      runner_ref = Process.monitor(runner)
      send(runner, :idle)
      assert_receive {:DOWN, ^runner_ref, :process, ^runner, :normal}, 5_000
      assert Gate.tickets(a) == 0

      # Its turn asks no wake: A's wake is its schedule's, an hour away.
      soon = DateTime.add(DateTime.utc_now(), 600, :second)
      assert {:ok, wake_at} = Instances.close(a.id, :idle, persist())
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      assert DateTime.compare(wake_at, soon) == :gt
      b_serves!(ctx)

      next = request!(:a)
      assert Aqua.Runner.recover_all(next) == :ok
      assert Aqua.Runner.whereis(next, turn.thread_id) == nil

      person = %{person!(next) | origin: :interactive}

      assert {:ok, %{status: "paused", paused_reason: "uncertain"}} =
               Aqua.Tape.turn(person, turn.id)

      # A call reaching the thread starts its runner, which finds the turn.
      assert %{running: false, paused: true, paused_reason: :uncertain} =
               Aqua.Runner.state(next, turn.thread_id, person.athanor_id)

      :ok = Aqua.Runner.quiesce(next)
      b_serves!(ctx)
    end
  end

  describe "a turn of A paused around a dispatched launch" do
    test "still wakes A at its close, and A's next opening starts its runner, which stops it " <>
           "on the launch",
         %{a: a, a_person: person} = ctx do
      person = %{person | origin: :interactive}
      turn = paused_turn!(person)

      before = DateTime.utc_now()
      assert {:ok, wake_at} = Instances.close(a.id, :idle, persist())
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      assert DateTime.compare(wake_at, before) != :lt
      assert DateTime.compare(wake_at, DateTime.utc_now()) != :gt
      b_serves!(ctx)

      next = request!(:a)
      assert Aqua.Runner.recover_all(next) == :ok
      assert is_pid(Aqua.Runner.whereis(next, turn.thread_id))

      assert {:ok, %{status: "paused", paused_reason: "uncertain"}} =
               Aqua.Tape.turn(%{person!(next) | origin: :interactive}, turn.id)

      :ok = Aqua.Runner.quiesce(next)
      b_serves!(ctx)
    end
  end

  # The grant of `ctx`'s athanor as a root's admission in its CYFR reads it.
  defp grant(ctx) do
    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(ctx.instance, athanor_id: ctx.athanor_id, scope: :athanor)
      )

    grant
  end

  # A turn of `ctx`'s person in its CYFR's file, paused around a launch
  # already dispatched, as a server stopped mid-launch leaves it: the
  # runner that recovers it stops it on the launch, an unknown outcome
  # (`Aqua.Runner.RecoveryTable`), and it then waits for its sender.
  defp paused_turn!(ctx) do
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    {:ok, %{execution: execution, attempt: attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: "exec_close_#{System.unique_integer([:positive])}",
          reference: "agent:local.aqua",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          kind: "turn",
          turn_id: turn.id,
          origin: :interactive
        },
        reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
        grant: grant(ctx),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        root_execution_id: execution.id,
        attempt: attempt.attempt,
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    {:ok, model} = Aqua.Tape.record_model_intent(ctx, turn, %{})

    {:ok, %{asks: [%{step: proposed}]}} =
      Aqua.Tape.commit_events(
        ctx,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "launch",
               tool: "execution",
               action: "run",
               idempotency_key: "call:#{turn.id}:#{model.id}:l1",
               call: %{
                 kind: "tool_call",
                 content: "execution.run",
                 payload: %{
                   "tool_call_id" => "l1",
                   "name" => "execution.run",
                   "tool" => "execution",
                   "action" => "run",
                   "arguments" => %{
                     "reference" => "r:local.nowhere:1.0.0",
                     "function" => "api#run",
                     "args" => %{}
                   },
                   "kind" => "execute",
                   "step_id" => model.id
                 }
               }
             }}
          ],
          position: {:step, model.id}
        }
      )

    {:ok, %{status: "paused", paused_reason: "launch"}} =
      Arca.TurnStorage.pause(Sanctum.Context.actor(ctx), turn.id, %{
        fence: turn.fence,
        reason: "launch",
        launch_step_id: proposed.id
      })

    turn
  end

  describe "an idle close with a program of A held" do
    test "answers :busy, and A serves as before", %{a: a, a_person: person} = ctx do
      root = :crypto.strong_rand_bytes(32)
      fake = Scripted.start(self(), root)
      _box = Scripted.supervise_controller(url: fake.url, root: root, tick_ms: 3_600_000)
      assert_receive {:control, "hello", %{"g" => _generation}, _fields}, 2_000

      {:ok, row} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(person), %{
          cap: 0,
          name: "close-held",
          transport: "program",
          mark: "mcp",
          url: nil,
          config_json: Jason.encode!(%{"command" => "npx -y @modelcontextprotocol/server-github"})
        })

      owner = %{instance: a, athanor_id: person.athanor_id, server_id: row.id, epoch: row.epoch}
      holder = program_holder!(owner)
      assert Gate.tickets(a) == 1

      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}
      a_serves_as_before!(ctx)

      send(holder, :let_go)
      assert_receive {:released, ^holder, :ok}, 5_000
      assert Gate.tickets(a) == 0
      b_serves!(ctx)
    end
  end

  describe "A's program holders" do
    # An operator's close waits up to its 30 s (`Cyfr.Instances.Owner`'s
    # operator wait) for them, so the case's time allows the wait whole.
    @tag timeout: 120_000
    test "an operator's close stops them inside its wait, their tickets back before any flush, " <>
           "and B's run on, still held",
         %{a: a, b: b, a_person: a_person} = ctx do
      _fake = backends!()
      in_a = program_holders!(a, a_person)
      in_b = program_holders!(b, person!(b))
      assert Gate.tickets(a) == 4
      ctx = Map.put(ctx, :b_tickets, 5)
      b_serves!(ctx)

      refs = Map.new(in_a, fn {kind, pid} -> {kind, {pid, Process.monitor(pid)}} end)
      test = self()

      # The close settles only once A's tickets are back, so each holder
      # has ended before the first participant flushes; this one, the last,
      # reads that so.
      Participant.plan!(a, %{
        flush: fn instance ->
          alive = Map.new(in_a, fn {kind, pid} -> {kind, Process.alive?(pid)} end)
          send(test, {:flushing, Gate.tickets(instance), alive})

          :ok
        end
      })

      persist = persist()
      started = System.monotonic_time(:millisecond)
      closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)

      assert {:ok, %DateTime{}} = Task.await(closing, 60_000)
      assert System.monotonic_time(:millisecond) - started < 30_000
      assert_received {:flushing, 0, alive}
      assert alive == %{server: false, terminal: false, browser: false, brain: false}

      for {kind, {pid, ref}} <- refs,
          do: assert_received({:DOWN, ^ref, :process, ^pid, _stopped}, "A's #{kind} stopped")

      assert Enum.all?(in_b, fn {_kind, pid} -> Process.alive?(pid) end)
      assert Gate.tickets(b) == 5
      b_serves!(ctx)
    end

    test "an idle close answers :busy and stops none of them, and A serves as before",
         %{a: a, a_person: a_person} = ctx do
      _fake = backends!()
      in_a = program_holders!(a, a_person)
      assert Gate.tickets(a) == 4

      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}
      assert Enum.all?(in_a, fn {_kind, pid} -> Process.alive?(pid) end)
      assert Gate.tickets(a) == 4
      a_serves_as_before!(ctx)
      b_serves!(ctx)
    end
  end

  describe "A's program server" do
    # The owner's idle period, the box's and the service's alike: no call
    # within it ends the program's session.
    @idle_ms 2_000

    test "holds a ticket while its session is live and gives it back once the session ended " <>
           "idle: an idle close of A answers :busy, then passes; a call takes the ticket again",
         %{a: a, a_person: a_person} = ctx do
      fake = backends!(idle_ms: @idle_ms)
      Scripted.set(fake, :idle_ms, @idle_ms)
      {server, row} = program_server!(a, a_person)

      # Connected: its session live, its ticket held.
      assert Gate.tickets(a) == 1
      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}

      Wait.wait_until(
        fn -> Gate.tickets(a) == 0 end,
        10 * @idle_ms,
        "the server's ticket back once its session ended idle"
      )

      assert [%{running: false}] = Map.values(Scripted.sessions(fake, row))
      assert Process.alive?(server)

      # The next call takes a ticket again, and holds it while the session
      # it opened is live.
      assert {:ok, %{"content" => [%{"text" => "found"}]}} =
               Emissary.External.Server.call_tool(server, "search", %{})

      assert [true, false] =
               fake
               |> Scripted.sessions(row)
               |> Map.values()
               |> Enum.map(& &1.running)
               |> Enum.sort(:desc)

      assert Gate.tickets(a) == 1
      assert Instances.close(a.id, :idle, persist()) == {:error, :busy}
      refute_received {:persisted, _state}
      a_serves_as_before!(ctx)

      Wait.wait_until(
        fn -> Gate.tickets(a) == 0 end,
        10 * @idle_ms,
        "the server's ticket back once its second session ended idle"
      )

      assert [false, false] =
               for(%{running: r} <- Map.values(Scripted.sessions(fake, row)), do: r)

      server_ref = Process.monitor(server)
      assert {:ok, %DateTime{} = wake_at} = Instances.close(a.id, :idle, persist())
      assert_received {:persisted, %{state: :closing, wake_at: ^wake_at}}
      assert_receive {:DOWN, ^server_ref, :process, ^server, _stopped}, 5_000
      b_serves!(ctx)
    end
  end

  # A program of A held through the box over a stand-in service, and an
  # operator's close of A paused at its quiesce, its flush `flush`; the
  # service then forgets A's owner, and a renewal answers it unknown,
  # whose epoch raise A's closing gate refuses. Answers the box, the
  # holder, the paused close and what reads the row's epoch.
  defp owed_raise!(a, person, flush) do
    root = :crypto.strong_rand_bytes(32)
    fake = Scripted.start(self(), root)
    box = Scripted.supervise_controller(url: fake.url, root: root, tick_ms: 3_600_000)
    assert_receive {:control, "hello", %{"g" => _generation}, _fields}, 2_000
    actor = Sanctum.Context.actor(person)

    {:ok, row} =
      Arca.McpServerStorage.insert(actor, %{
        cap: 0,
        name: "close-raised",
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: Jason.encode!(%{"command" => "npx -y @modelcontextprotocol/server-github"})
      })

    owner = %{instance: a, athanor_id: person.athanor_id, server_id: row.id, epoch: row.epoch}
    holder = program_holder!(owner)
    server = row.id
    epoch = fn -> elem(Arca.McpServerStorage.get(actor, row.name), 1).epoch end

    Participant.plan!(a, %{quiesce: pause(:quiesce), flush: flush})
    persist = persist()
    closing = Task.async(fn -> Instances.close(a.id, :operator, persist) end)
    paused = paused!(:quiesce)
    assert Gate.state(a) == :closing

    Scripted.set(fake, :owners, %{})
    send(box, :tick)

    assert_receive {:control, "renew", %{"owners" => [%{"server" => ^server, "e" => 1}]},
                    _fields},
                   2_000

    # The round has settled once the box has revoked the owner.
    Wait.wait_until(
      fn -> box |> :sys.get_state() |> then(&(&1.inflight == nil and &1.owners == %{})) end,
      5_000,
      "the box to settle the renewal"
    )

    assert epoch.() == 1

    # The holder lets go, so the close goes on past its wait.
    send(holder, :let_go)
    assert_receive {:released, ^holder, :ok}, 5_000
    go(paused, :quiesce)
    %{box: box, closing: closing, epoch: epoch}
  end

  # One tick of `box`, waited for until the box has nothing in flight or
  # queued, so whatever it sent for the tick has been answered.
  defp ticked!(box) do
    send(box, :tick)

    Wait.wait_until(
      fn ->
        box
        |> :sys.get_state()
        |> then(
          &(&1.inflight == nil and :queue.is_empty(&1.urgent) and :queue.is_empty(&1.queue))
        )
      end,
      5_000,
      "the box to settle its tick"
    )
  end

  describe "an epoch raise of A's refused while A's close is paused" do
    # The owner, revoked in the box, is named in the next renewal, which
    # raises the epoch once the close has failed and A serves again.
    test "is made at the next renewal after the close failed, so A's row carries it",
         %{a: a, a_person: person} = ctx do
      %{box: box, closing: closing, epoch: epoch} =
        owed_raise!(a, person, fn _instance -> {:error, :disk_full} end)

      assert Task.await(closing, 60_000) == {:error, {:failed, :flush, {Participant, :disk_full}}}
      refute_received {:persisted, _state}
      assert Gate.state(a) == :open

      send(box, :tick)
      Wait.wait_until(fn -> epoch.() == 2 end, 5_000, "the owed raise to land at the renewal")
      b_serves!(ctx)
    end

    # A's opening has ended with the close: the raise is no longer the
    # box's, so no later tick renews for it, or fails to read A for it.
    test "is dropped once the close has committed, and no later tick renews for it",
         %{a: a, a_person: person} = ctx do
      %{box: box, closing: closing} = owed_raise!(a, person, fn _instance -> :ok end)

      assert {:ok, %DateTime{}} = Task.await(closing, 60_000)
      assert Gate.state(a) == :closed

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          ticked!(box)
          ticked!(box)
        end)

      refute_received {:control, "renew", _renew, _fields}
      refute log =~ "renew failed"
      b_serves!(ctx)
    end
  end

  # ── the server's stop ────────────────────────────────────────────────

  describe "the server's stop" do
    setup do
      Prima.Test.Env.put_app_env(:sanctum, :proxy_trust, {:cidrs, ["127.0.0.1"]})

      Prima.Test.Env.put_app_env(:cyfr, Endpoint,
        adapter: CyfrWeb.Ingress,
        http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false],
        proxy: [ip: {127, 0, 0, 1}, port: 0],
        secret_key_base: String.duplicate("instances-close-", 4),
        pubsub_server: Cyfr.PubSub,
        check_origin: false,
        server: true
      )

      start_supervised!(Endpoint)

      {_, proxy, _, _} =
        List.keyfind(Supervisor.which_children(Endpoint), CyfrWeb.Ingress.Proxy, 0)

      [{_, server, _, _}] = Supervisor.which_children(proxy)
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      {:ok, proxy_port: port}
    end

    test "turns every gate closing: a LiveView connect is refused and a request answers 503 " <>
           "with Retry-After: 5",
         %{a: a, b: b, proxy_port: port} do
      assert {"HTTP/1.1 200 OK", _headers, "served"} = answer(port, @hosts.a)
      {connected, socket} = socket!(:a)
      assert {:ok, %Phoenix.Socket{}} = connected
      Process.exit(socket, :kill)

      assert Cyfr.Application.prep_stop(:state) == :state

      assert Gate.state(a) == :closing
      assert Gate.state(b) == :closing
      assert :error = LiveSocket.connect(%{}, %Phoenix.Socket{}, connect_info(:a))

      for host <- [@hosts.a, @hosts.b] do
        assert {"HTTP/1.1 503 Service Unavailable", headers,
                "This CYFR is resting. Try again in a moment."} = answer(port, host)

        assert {"retry-after", "5"} in headers
      end
    end

    test "a close of A that fails after the stop began leaves A's gate closing, as the stop " <>
           "turned it",
         %{a: a, b: b} do
      Participant.plan!(a, %{flush: pause(:flush, fn -> {:error, :refused} end)})
      persist = persist()
      closing = Task.async(fn -> Instances.close(a.id, :idle, persist) end)

      # The close turned A's gate closing before the stop reached it.
      owner = paused!(:flush)
      assert Gate.state(a) == :closing
      assert Cyfr.Application.prep_stop(:state) == :state
      go(owner, :flush)

      assert {:error, {:failed, :flush, {Participant, :refused}}} = Task.await(closing, 15_000)
      refute_received {:persisted, _state}
      assert Gate.state(a) == :closing
      assert {:error, :closing} = Gate.admit(a)
      assert Gate.state(b) == :closing
    end
  end
end
