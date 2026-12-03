# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.RealRoleTest do
  @moduledoc """
  The one program box (`Opus.Programs.Box`) and the usage reader
  (`Opus.Memory`) against a real keeper and backends role: a Locus stack
  of its own, never a development or check stack, with two CYFRs open in
  this BEAM (`Cyfr.Test.Instances`) whose kept-folder program rows have
  identical local ids (the athanor `ath_test` and one row id).

  1. A close's box side: A and B each run a session of their row in its
     kept folder, which writes bytes there; A's session is counted by the
     keeper. `drain(A)` answers `:ok` once the role has answered `closed`
     for each of A's lifetimes, by which time the keeper's report holds
     A's last counter at no bytes; `read_now(A)` stores that counter and
     moves A's cursor alone. B's owner, session and folder are untouched.
  2. The BEAM restarted, modelled as the next boot: the box is killed, as
     the BEAM's end kills it, and another starts at the host state's next
     generation (`Cyfr.HostState.next_generation/1`); the role takes its
     hello and its reconcile retires B's owner of the boot before. A box
     at the earlier generation is refused `stale_control`. Kept folders
     and their bytes survive.
  3. The neighbour's sweep: A's row gone from A's file with no word of
     it, the reconciler's sweep (`Emissary.External.Reconciler.sweep_homes/0`)
     leaves B's folder of the same local id, and its retire of A's folder
     records nothing in the host's ledger. That the retire lands is its
     own case, skipped until the sweep names the athanor the keeper holds
     the folder in: a row deleted through the product has its folder
     retired at once under its own athanor, and the sweep is the backstop
     for one whose retire never landed.
  4. Removal and the ledger: the host's ledger holds an entry for each
     CYFR's athanor once its owner is held; `remove_disk` of A's archived
     person, answered `removed` by the role, takes A's entry out and
     leaves B's, and no entry this run wrote for A is left.

  Each step prints what it reads: the kept bytes (read from the stack's
  kept volume by a read-only container of the stack's image), the
  owners (`Opus.Programs.status/3`), each CYFR's usage cursor in its own
  file, the stored counters, the role's report and the ledger. The
  program keeps no sign-in, so there is none to read.

  Excluded by default (`:real_backends_role`). Run with
  `--include real_backends_role`, the stack named by:

    * `REAL_BACKENDS_URL`, the backends role's base URL on loopback;
    * `REAL_BACKENDS_KEY_FILE`, a file whose line
      `CYFR_LOCUS_BACKENDS_KEY=` holds the role's key, never printed;
    * `REAL_BACKENDS_HOST_STATE`, the host's state folder, kept across
      runs as a machine keeps it, so each run's generation is above the
      last one the role took;
    * `REAL_BACKENDS_IMAGE` and `REAL_BACKENDS_KEPT_VOLUME`, the stack's
      image and the volume of its kept folders.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Cyfr.Test.Instances
  alias Opus.Programs
  alias Prima.Instance.Wire

  @moduletag :real_backends_role
  @moduletag timeout: 900_000

  @endpoint "real-backends"
  @bytes_file "kept-bytes"
  @wait_ms 90_000

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    Arca.Cache.init()
    _owners = Instances.checkout!()

    a_ctx = Sanctum.TestContext.local()
    b_ctx = %{a_ctx | instance: b}
    Cyfr.Test.Lease.keep!(a_ctx.instance)
    Cyfr.Test.Lease.keep!(b)

    # The box's informational lines (greeting, reconcile) are the run's
    # evidence of what the role answered.
    Logger.put_module_level(Opus.Programs.Box, :info)
    on_exit(fn -> Logger.delete_module_level(Opus.Programs.Box) end)

    {:ok,
     a: a_ctx,
     b: b_ctx,
     url: env!("REAL_BACKENDS_URL"),
     host_state: env!("REAL_BACKENDS_HOST_STATE"),
     image: env!("REAL_BACKENDS_IMAGE"),
     volume: env!("REAL_BACKENDS_KEPT_VOLUME")}
  end

  test "two CYFRs of identical local ids against the real role: a close, the next boot, the sweep and removal",
       ctx do
    %{a: a, b: b, url: url, host_state: host_state} = ctx
    run_started = System.os_time(:second)

    {:ok, g1} = Cyfr.HostState.next_generation(host_state)
    box1 = start_supervised!(box_spec("local", g1, url, host_state))
    greeted!(box1, g1)
    say("box 1 greeted under generation #{g1}")

    {:ok, gate} = Agent.start_link(fn -> %{open?: true, asks: []} end)
    _poller = start_supervised!({Opus.Memory, endpoints: [endpoint(url, gate)]})

    # ── step 1: a close's box side ──────────────────────────────────────
    a_row = kept_row!(a, "kept bytes of A")
    b_row = kept_row!(b, "kept bytes of B", a_row)
    server = a_row.id
    assert b_row.id == server and b.athanor_id == a.athanor_id

    a_athanor = Wire.encode(a.instance, a.athanor_id)
    b_athanor = Wire.encode(b.instance, b.athanor_id)
    held_at = System.os_time(:second)
    a_held = hold!(a, a_row)
    b_held = hold!(b, b_row)
    ledger = ledger(host_state, a, b)
    say("step 1, after both holds: ledger #{inspect(ledger)}")
    # A's CYFR id is the suite's, the same every run, so its entry may be
    # an earlier run's: this hold wrote it again.
    assert a_athanor in ledger.a and written_since?(host_state, a_athanor, held_at)
    assert ledger.b == [b_athanor]

    a_lifetime = open!(a_held, server)
    b_lifetime = open!(b_held, server)
    a_folder = Wire.encode_home(a.instance, server)
    b_folder = Wire.encode_home(b.instance, server)

    eventually("both sessions to write their kept bytes", fn ->
      kept = kept(ctx)
      kept[a_folder] == "kept bytes of A" and kept[b_folder] == "kept bytes of B"
    end)

    eventually("the keeper to count A's and B's sessions and the poller to store them", fn ->
      match?([%{bytes: bytes} | _] when bytes > 0, stored(a.instance)) and
        match?([%{bytes: bytes} | _] when bytes > 0, stored(b.instance))
    end)

    observe("step 1, both sessions running", ctx, server)
    a_running = hd(stored(a.instance))

    # From here the periodic polls read nothing, so whatever A's close
    # leaves the keeper's report holding is unread until A's final read.
    Agent.update(gate, &%{&1 | open?: false})
    b_cursor_before = cursor(b.instance)

    drains = drain!(a.instance)
    say("step 1, drain(A) answers in turn: #{inspect(drains)}")

    a_last = last_counter(report_counters(url), a_athanor, server)
    say("step 1, the role's last counter of A's session as drain answered: #{inspect(a_last)}")
    assert %{bytes: 0} = a_last

    box1_state = :sys.get_state(box1)
    refute Map.has_key?(box1_state.sessions, a_lifetime)
    assert Map.has_key?(box1_state.closed, a_lifetime)
    assert Map.has_key?(box1_state.sessions, b_lifetime)
    assert Map.keys(box1_state.owners) == [{b_athanor, server}]

    a_unread = hd(stored(a.instance))
    say("step 1, A's stored counter before read_now: #{inspect(counter_view(a_unread))}")
    assert a_unread.rev < a_last.rev

    asks_before = length(Agent.get(gate, & &1.asks))
    Agent.update(gate, &%{&1 | open?: true})
    assert :ok = Opus.Memory.read_now(a.instance)
    asks = Agent.get(gate, & &1.asks) |> Enum.drop(asks_before)
    say("step 1, the asks read_now made (after_rev each): #{inspect(asks)}")

    a_read = hd(stored(a.instance))
    say("step 1, A's stored counter after read_now: #{inspect(counter_view(a_read))}")
    assert {a_read.rev, a_read.bytes, a_read.mib_ms} == {a_last.rev, 0, a_last.mib_ms}
    assert a_read.mib_ms >= a_running.mib_ms

    a_cursor = cursor(a.instance)
    b_cursor_after = cursor(b.instance)

    say(
      "step 1, cursors: A #{inspect(a_cursor)}; B before #{inspect(b_cursor_before)}, after #{inspect(b_cursor_after)}"
    )

    assert a_cursor.after >= a_last.rev
    assert b_cursor_after == b_cursor_before

    view = observe("step 1, after drain(A) and read_now(A)", ctx, server)
    assert view.status_a == {:ok, nil}
    assert match?({:ok, %{}}, view.status_b)
    assert view.kept[a_folder] == "kept bytes of A" and view.kept[b_folder] == "kept bytes of B"
    b_live = last_counter(report_counters(url), b_athanor, server)
    say("step 1, B's session as the role counts it: #{inspect(b_live)}")
    assert b_live.bytes > 0

    # ── step 2: the BEAM restarted ──────────────────────────────────────
    monitor = Process.monitor(box1)
    Process.exit(box1, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^box1, :killed}, 5_000

    {:ok, g2} = Cyfr.HostState.next_generation(host_state)
    assert g2 == g1 + 1
    box2 = start_supervised!(box_spec("local", g2, url, host_state))
    greeted!(box2, g2)
    say("step 2, box 2 greeted under generation #{g2}")

    eventually("the reconcile to retire B's owner of the boot before", fn ->
      Programs.status(b.instance, b.athanor_id, server) == {:ok, nil}
    end)

    eventually("B's session to end with its owner", fn ->
      match?(%{bytes: 0}, last_counter(report_counters(url), b_athanor, server))
    end)

    view = observe("step 2, the next boot's box greeted and reconciled", ctx, server)
    assert view.kept[a_folder] == "kept bytes of A" and view.kept[b_folder] == "kept bytes of B"
    assert :sys.get_state(box2).owners == %{}

    {stale, log} =
      with_log(fn ->
        box3 = start_supervised!(box_spec("stale", g1, url, host_state))
        settled = settled!(box3)
        :ok = stop_supervised!({:box, "stale", g1})
        settled
      end)

    say(
      "step 2, a box at generation #{g1}: boot #{inspect(stale.boot)}; its log: #{inspect(lines(log, "later generation"))}"
    )

    assert stale.boot == nil
    assert log =~ "the backends role holds a later generation than this boot's (#{g1})"
    # The refused hello moved no mark: the next boot's box is answered still.
    assert Programs.status(b.instance, b.athanor_id, server) == {:ok, nil}

    # ── step 3: the neighbour's sweep ───────────────────────────────────
    swept_at = System.os_time(:second)
    forget_row!(a, server)
    assert :ok = Emissary.External.Reconciler.sweep_homes()

    eventually("the sweep's retire of A's folder to reach the role", fn ->
      Enum.any?(Map.keys(:sys.get_state(box2).homes), &match?({_athanor, ^a_folder}, &1)) or
        not Map.has_key?(kept(ctx), a_folder)
    end)

    view = observe("step 3, after the sweep", ctx, server)
    say("step 3, retires the box owes: #{inspect(Map.keys(:sys.get_state(box2).homes))}")
    assert view.kept[b_folder] == "kept bytes of B"
    assert written_since(host_state, a.instance, swept_at) == []

    # ── step 4: removal and the ledger ──────────────────────────────────
    ledger_before = ledger(host_state, a, b)
    say("step 4, ledger before the removal: #{inspect(ledger_before)}")
    assert a_athanor in ledger_before.a and ledger_before.b == [b_athanor]

    {owner, admin} =
      Arca.Instance.bind(a.instance, fn ->
        owner = Sanctum.TestContext.owner!()
        n = System.unique_integer([:positive])

        {:ok, ops} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|real-role-ops-#{n}",
            provider: "github",
            email: "ops#{n}@example.com",
            verified: true
          })

        {:ok, _} = Sanctum.TestContext.ensure_platform(ops.id)
        admin = ops.id |> Sanctum.TestContext.session!() |> Map.put(:platform_admin, true)
        _archived = Sanctum.TestContext.archive!(a.athanor_id)
        {owner, admin}
      end)

    removed =
      Arca.Instance.bind(a.instance, fn ->
        Sanctum.TestContext.confirming(admin, &Programs.remove_disk(&1, owner.id))
      end)

    say("step 4, remove_disk of A's archived person: #{inspect(removed)}")
    assert {:ok, %{disk: :removed}} = removed

    ledger_after = ledger(host_state, a, b)
    view = observe("step 4, after the removal", ctx, server)
    say("step 4, ledger after the removal: #{inspect(ledger_after)}")
    refute a_athanor in ledger_after.a
    assert ledger_after.b == [b_athanor]
    refute Map.has_key?(view.kept, a_folder)
    assert view.kept[b_folder] == "kept bytes of B"

    assert written_since(host_state, a.instance, run_started) == []
  end

  @tag skip:
         "the sweep does not retire a kept folder whose retire at its row's deletion never landed: it names no athanor the keeper accepts",
       owner: "moonmoon69",
       expires: "2026-12-17",
       covered_by: "apps/cyfr/test/opus/programs_mounts_test.exs"
  test "the sweep retires a kept folder whose row went with no word of it, and leaves the neighbour's of the same local id",
       ctx do
    %{a: a, b: b, url: url, host_state: host_state} = ctx

    {:ok, generation} = Cyfr.HostState.next_generation(host_state)
    box = start_supervised!(box_spec("local", generation, url, host_state))
    greeted!(box, generation)

    a_row = kept_row!(a, "kept bytes of A")
    b_row = kept_row!(b, "kept bytes of B", a_row)
    server = a_row.id
    _a_lifetime = open!(hold!(a, a_row), server)
    _b_lifetime = open!(hold!(b, b_row), server)
    a_folder = Wire.encode_home(a.instance, server)
    b_folder = Wire.encode_home(b.instance, server)

    eventually("both sessions to write their kept bytes", fn ->
      kept = kept(ctx)
      kept[a_folder] == "kept bytes of A" and kept[b_folder] == "kept bytes of B"
    end)

    forget_row!(a, server)
    assert :ok = Emissary.External.Reconciler.sweep_homes()

    eventually("the sweep to retire A's folder", fn ->
      not Map.has_key?(kept(ctx), a_folder)
    end)

    assert kept(ctx)[b_folder] == "kept bytes of B"
    assert :sys.get_state(box).homes == %{}
  end

  # ── the stack ─────────────────────────────────────────────────────────

  defp env!(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _unset -> raise "#{name} names the stack this test runs against (see the moduledoc)"
    end
  end

  # The role's key, read from its file at each use, so no child spec, crash
  # report or log line holds it.
  defp key! do
    path = env!("REAL_BACKENDS_KEY_FILE")
    prefix = "CYFR_LOCUS_BACKENDS_KEY="

    hex =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.find_value(
        &(String.starts_with?(&1, prefix) && String.replace_prefix(&1, prefix, ""))
      )

    case hex && Base.decode16(hex, case: :mixed) do
      {:ok, <<_::binary-size(32)>> = key} -> key
      _other -> raise "#{path} holds no 32-byte CYFR_LOCUS_BACKENDS_KEY"
    end
  end

  defp box_spec(name, generation, url, host_state) do
    %{
      id: {:box, name, generation},
      start: {__MODULE__, :start_box, [name, generation, url, host_state]},
      restart: :temporary
    }
  end

  @doc false
  def start_box(name, generation, url, host_state) do
    Opus.Programs.Box.start_link(
      box: name,
      name: Programs.via(name),
      generation: generation,
      host_state: host_state,
      url: url,
      root: key!()
    )
  end

  defp greeted!(box, generation) do
    eventually("the box to be greeted under generation #{generation}", fn ->
      state = :sys.get_state(box)
      state.boot != nil and state.generation == generation and state.inflight == nil
    end)
  end

  # The box's first hello sent and answered: the `:tick` its start sends
  # itself is handled before the first state read, and dispatches it.
  defp settled!(box) do
    _dispatched = :sys.get_state(box)

    eventually("the box's first hello to be answered", fn ->
      :sys.get_state(box).inflight == nil
    end)

    :sys.get_state(box)
  end

  defp endpoint(url, gate) do
    %{
      name: @endpoint,
      service: :backends,
      ask: fn after_rev ->
        open? =
          Agent.get_and_update(gate, fn g ->
            {g.open?, %{g | asks: g.asks ++ [{after_rev, g.open?}]}}
          end)

        if open?, do: Opus.Programs.Box.pool(url, key!(), after_rev), else: {:error, :unreachable}
      end
    }
  end

  # ── the rows, owners and sessions ─────────────────────────────────────

  defp kept_row!(ctx, text, same_as \\ nil) do
    command = "printf %s '#{text}' > \"$HOME/#{@bytes_file}\" && exec sleep 3600"

    {:ok, row} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: if(same_as, do: same_as.name, else: "kept-#{System.unique_integer([:positive])}"),
        transport: "program",
        mark: "mcp",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => command, "env" => %{}})
      })

    if same_as do
      Arca.Instance.bind(ctx.instance, fn ->
        {1, _} =
          Arca.Repo.update_all(from(r in Arca.Schemas.McpServer, where: r.id == ^row.id),
            set: [id: same_as.id]
          )
      end)

      %{row | id: same_as.id}
    else
      row
    end
  end

  # The row goes from its CYFR's file with no word of it to the box, as a
  # row whose removal the box never heard of.
  defp forget_row!(ctx, server) do
    Arca.Instance.bind(ctx.instance, fn ->
      {1, _} = Arca.Repo.delete_all(from(r in Arca.Schemas.McpServer, where: r.id == ^server))
    end)
  end

  defp hold!(ctx, row) do
    {:ok, grant} =
      Programs.hold(%{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      })

    grant
  end

  defp open!(grant, server) do
    lifetime =
      Programs.lifetime(grant, %{
        program: Opus.Programs.Definition.program_name(),
        key: "kept",
        home_id: server
      })

    deadline = System.system_time(:millisecond) + 30_000
    assert {:ok, %{resumed: false}} = Programs.box_open(lifetime, self(), %{}, deadline)
    lifetime
  end

  # Each drain's answer until one is `:ok`, within the probe's bound.
  defp drain!(instance, answers \\ [], deadline \\ now() + @wait_ms) do
    answer = Programs.drain(instance, 30_000)
    answers = answers ++ [answer]

    cond do
      answer == :ok -> answers
      now() > deadline -> flunk("drain never answered :ok: #{inspect(answers)}")
      true -> drain!(instance, answers, deadline)
    end
  end

  # ── what each step reads ──────────────────────────────────────────────

  defp observe(step, ctx, server) do
    %{a: a, b: b} = ctx

    view = %{
      kept: kept(ctx),
      status_a: Programs.status(a.instance, a.athanor_id, server),
      status_b: Programs.status(b.instance, b.athanor_id, server),
      cursor_a: cursor(a.instance),
      cursor_b: cursor(b.instance),
      stored_a: Enum.map(stored(a.instance), &counter_view/1),
      stored_b: Enum.map(stored(b.instance), &counter_view/1),
      ledger: ledger(ctx.host_state, a, b)
    }

    a_folder = Wire.encode_home(a.instance, server)
    b_folder = Wire.encode_home(b.instance, server)

    say("""
    #{step}:
      kept bytes: A's folder #{inspect(view.kept[a_folder])}, B's folder #{inspect(view.kept[b_folder])}; #{map_size(view.kept)} kept folders on the volume
      sign-ins: none (the program keeps none)
      owners: A #{inspect(view.status_a)}
              B #{inspect(view.status_b)}
      cursors: A #{inspect(view.cursor_a)}, B #{inspect(view.cursor_b)}
      stored counters: A #{inspect(view.stored_a)}, B #{inspect(view.stored_b)}
      ledger: #{inspect(view.ledger)}\
    """)

    view
  end

  # Every kept folder holding the program's file, by its id, read from the
  # stack's volume by a container of the stack's image, read-only and
  # with no network.
  defp kept(%{image: image, volume: volume}) do
    script =
      ~s[cd /kept && find . -name '#{@bytes_file}' -type f | sort | ] <>
        ~s[while read -r f; do printf '%s\\t%s\\n' "$f" "$(cat "$f")"; done]

    {out, 0} =
      System.cmd(
        "docker",
        ["run", "--rm", "--network", "none", "--user", "0", "-v", "#{volume}:/kept:ro"] ++
          ["--entrypoint", "sh", image, "-c", script],
        env: docker_env(),
        stderr_to_stdout: true
      )

    for line <- String.split(out, "\n", trim: true),
        [path, bytes] <- [String.split(line, "\t", parts: 2)],
        into: %{},
        do: {path |> Path.dirname() |> Path.basename(), bytes}
  end

  # This VM's environment unset but what the docker client reads to reach
  # its daemon.
  defp docker_env do
    keep = ~w(PATH HOME DOCKER_HOST DOCKER_CONFIG DOCKER_CONTEXT XDG_RUNTIME_DIR)
    for {name, _value} <- System.get_env(), name not in keep, do: {name, nil}
  end

  defp ledger(host_state, a, b) do
    read = fn instance ->
      [host_state, "controller", "athanors", instance.id, "*"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.reject(&String.ends_with?(&1, ".tmp"))
      |> Enum.map(&File.read!/1)
      |> Enum.sort()
    end

    %{a: read.(a.instance), b: read.(b.instance)}
  end

  # The athanors of `instance`'s ledger entries written at or after `since`.
  defp written_since(host_state, instance, since) do
    [host_state, "controller", "athanors", instance.id, "*"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.reject(&String.ends_with?(&1, ".tmp"))
    |> Enum.filter(
      &match?({:ok, %{mtime: mtime}} when mtime >= since, File.stat(&1, time: :posix))
    )
    |> Enum.map(&File.read!/1)
    |> Enum.sort()
  end

  defp written_since?(host_state, athanor, since) do
    {:ok, {instance_id, _local}} = Wire.decode(athanor)
    digest = Base.encode16(:crypto.hash(:sha256, athanor), case: :lower)
    path = Path.join([host_state, "controller", "athanors", instance_id, digest])

    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> File.read!(path) == athanor and mtime >= since
      {:error, _reason} -> false
    end
  end

  defp cursor(instance) do
    {:ok, rows} = Arca.MemoryRecord.endpoints(Prima.Actor.system(instance), 60_000)

    case Enum.find(rows, &(&1.endpoint == @endpoint)) do
      nil -> nil
      row -> %{boot: row.boot, after: row.after}
    end
  end

  # This endpoint's counters in `instance`'s file, the latest first.
  defp stored(instance) do
    {:ok, counters} = Arca.MemoryRecord.counters(Prima.Actor.system(instance))

    counters
    |> Enum.filter(&(&1.endpoint == @endpoint))
    |> Enum.sort_by(& &1.rev, :desc)
  end

  defp counter_view(c), do: Map.take(c, [:rev, :athanor, :kind, :subject, :bytes, :mib_ms])

  # The role's whole report, every page, read directly.
  defp report_counters(url, after_rev \\ 0, acc \\ []) do
    {:ok, report} = Opus.Programs.Box.pool(url, key!(), after_rev)
    acc = acc ++ report.counters

    case report.next do
      nil -> acc
      next -> report_counters(url, next, acc)
    end
  end

  defp last_counter(counters, athanor, server) do
    counters
    |> Enum.filter(&(&1.athanor == athanor and &1.subject == server))
    |> Enum.max_by(& &1.rev, fn -> nil end)
  end

  defp lines(log, word),
    do: log |> String.split("\n") |> Enum.filter(&String.contains?(&1, word)) |> Enum.take(4)

  defp say(text), do: IO.puts("[real role] " <> text)

  defp now, do: System.monotonic_time(:millisecond)

  defp eventually(what, fun) do
    unless wait_for(@wait_ms, fun), do: flunk("waited #{@wait_ms} ms for #{what}")
  end

  defp wait_for(ms, fun, deadline \\ nil) do
    deadline = deadline || now() + ms

    cond do
      fun.() ->
        true

      now() > deadline ->
        false

      true ->
        # sleep-ok: poll interval of a bounded wait on the real role and keeper, which send no event here
        Process.sleep(500)
        wait_for(ms, fun, deadline)
    end
  end
end
