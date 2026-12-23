# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ProgramsTest do
  @moduledoc """
  The programs controller (`Opus.Programs`, its local box) and an mcp
  program's client (`Opus.Programs.Mcp`), against a scripted backends service
  (`Cyfr.Test.ScriptedBackends`) that speaks the wire (`Prima.LocusBackends`)
  and verifies every signature the way the service does: the box greets the
  service and reconciles at start; an mcp program holds its owner, synced
  with its programs and its env sealed for its version and the service's
  lifetime, and speaks MCP over a session per backend signed with its owner
  key; a session is read only while a call is outstanding, so one left
  alone is ended by idle and the next call opens and initializes it again,
  and one that ends fails the call awaiting it; one opening of the CYFR
  holds each owner's claim, an opening that loses it or no longer acts
  tells its holders to stand down and releases the owner at the service,
  leaving the row to the opening that took it, and a claim that only
  lapsed is asked for again; every stop path releases the owner; renewal
  fences each owner against its row; a restarted service is greeted and
  live owners synced again; a box restarted inside one boot greets at the
  boot's generation, the next boot's box greets at the generation the
  boot minted, above the earlier boot's mark with no CYFR acting, and
  retires the owners that boot left, and a service that holds a later
  generation is logged once and runs nothing until it restarts; nothing
  is sent without the control plane; refusals are answered as their kind requires;
  a status names no more owners than the service answers for and is read
  no further than the answer bound; a terminal program syncs with its
  settings; a kept mcp program runs in its row's own home; a terminal
  opens under the service's current boot; a kept home is reset, and a
  retire is sent again until it lands; no key reaches a status or a crash
  report.
  """
  use ExUnit.Case, async: false

  # Where the cases' entries may go: an external server's credential is
  # resolved by name, and its destination is not what these cases test.
  @destination %{"hosts" => ["api.example.com"]}

  import ExUnit.CaptureLog
  require Ecto.Query

  alias Arca.JobClaims
  alias Arca.Test.SuiteBoot
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs
  alias Opus.Programs.Mcp
  alias Opus.Programs.Operations
  alias Prima.Instance.Wire
  alias Prima.LocusBackends

  @root :crypto.strong_rand_bytes(32)
  @secret "ghp_backends-test-secret-0123456789"
  # An owner that is not the open activation. Every claim assertion below
  # reads the one row of a freshly inserted server id, so it measures this
  # test's own delta on a key nothing else in the suite writes.
  @peer "peer@cell#boot_0199a000-0000-7000-8000-00000000cell"

  # The sandbox owner is not the test process: the controller, which reads
  # the store, still has it while it is stopped after the test.
  setup do
    Cyfr.Test.Sandbox.setup!()
    Arca.Cache.init()

    ctx = Sanctum.TestContext.local()
    Cyfr.Test.Lease.keep!(ctx.instance)
    fake = Scripted.start(self(), @root)

    {:ok, ctx: ctx, fake: fake}
  end

  defp start_controller(fake, opts \\ []) do
    controller =
      supervise_controller(Keyword.merge([url: fake.url, root: @root, tick_ms: 3_600_000], opts))

    assert_receive {:control, "hello", %{"g" => 1}, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000
    await_idle(controller)
    controller
  end

  defp supervise_controller(opts), do: Scripted.supervise_controller(opts)

  # A success held to the entry its action declares (`Prima.Operation`'s
  # `answers`), required fields and all.
  defp held_answer(action, entry, result),
    do: Prima.Test.Answers.assert_answer(Operations, "programs", action, entry, result)

  # An open's deadline: Unix milliseconds, here a window no case outlasts.
  defp soon, do: System.system_time(:millisecond) + 25_000

  defp tick(controller) do
    send(controller, :tick)
    await_idle(controller)
  end

  defp idle?(state),
    do:
      state.inflight == nil and state.beside == %{} and :queue.is_empty(state.urgent) and
        :queue.is_empty(state.queue)

  # Until the controller has no message in flight and none queued.
  defp await_idle(controller, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    state = :sys.get_state(controller)

    cond do
      idle?(state) ->
        state

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the controller did not settle")

      true ->
        # sleep-ok: poll interval of await_idle's bounded wait (3 s) for the controller to settle
        Process.sleep(10)
        await_idle(controller, deadline)
    end
  end

  # Until the box has no open and no close on the way and is idle: whatever
  # it sent the service by then, the service told the test before answering.
  defp await_box do
    box = GenServer.whereis(Programs.via("local"))

    eventually(
      fn ->
        state = :sys.get_state(box)

        state.opens == %{} and
          Enum.all?(state.closing, fn {_id, record} -> record.inflight == nil end)
      end,
      "the box's opens and closes to settle"
    )

    await_idle(box)
  end

  defp eventually(check, what, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    case check.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("timed out waiting for #{what}")

        # sleep-ok: poll interval of eventually's bounded wait (3 s)
        Process.sleep(10)
        eventually(check, what, deadline)

      value ->
        value
    end
  end

  defp await_grant(pid, match) do
    eventually(
      fn ->
        grant = :sys.get_state(pid).grant
        grant != nil and match.(grant) and grant
      end,
      "the server process to hold a matching grant"
    )
  end

  defp mcp_row(ctx, name, env \\ %{"GITHUB_TOKEN" => "vault:gh-token"}) do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "mcp",
        command: "npx -y @modelcontextprotocol/server-github",
        env: env,
        timeout_ms: 5_000
      })

    row
  end

  # A backend's environment hands the value to the process it starts, so
  # the entry it reads is disclosed.
  defp vault_entry(ctx, over \\ %{}) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(
        ctx,
        Map.merge(
          %{
            name: "gh-token",
            kind: "api_key",
            fields: %{"token" => @secret},
            destination: @destination,
            disclose: true
          },
          over
        )
      )

    entry
  end

  defp connect(ctx, row) do
    assert {:ok, [%{"name" => "search"}]} = Mcp.ensure_started(row, ctx)
    server_pid(ctx, row)
  end

  defp server_pid(ctx, row) do
    [{pid, _digest}] =
      Registry.lookup(Mcp.Registry, Mcp.key(ctx.instance, row.name, ctx.athanor_id))

    pid
  end

  defp assert_released(row, epoch) do
    assert_receive {:control, "release", %{"owners" => owners}, _fields}, 3_000
    assert %{"server" => row.id, "e" => epoch} in Enum.map(owners, &Map.delete(&1, "athanor"))
    await_idle(GenServer.whereis(Programs.via("local")))
  end

  # How a binary looks wherever a term holding it is inspected, from its
  # first bytes, so a truncated rendering is caught too.
  defp rendered(key),
    do: inspect(binary_part(key, 0, 8), binaries: :as_binaries) |> String.trim_trailing(">>")

  defp claim_key(ctx, row), do: ctx.athanor_id <> ":" <> row.id

  # The one `job_claims` row of this backend, as it reads now.
  defp claim_row(ctx, row) do
    assert {:ok, %{} = claim} =
             JobClaims.read(SuiteBoot.instance(), "program", claim_key(ctx, row))

    claim
  end

  defp claimed_by_peer(ctx, row) do
    assert {:ok, %{} = peer} =
             JobClaims.claim(
               SuiteBoot.instance(),
               "program",
               claim_key(ctx, row),
               @peer,
               30_000
             )

    peer
  end

  test "at start the controller greets the service under generation 1 and keeps nothing", %{
    fake: fake
  } do
    controller = start_controller(fake)

    assert %{boot: "bb_first", generation: 1} = state = :sys.get_state(controller)
    # The hello's pool of uids is the service's own: the controller keeps
    # no count of it.
    refute Map.has_key?(state, :pool_size)
  end

  # The host's ledger holds an athanor durably before the service hears of
  # work that can make its disk: the sync, held at the service, finds the
  # entry there, and a sync answered leaves it.
  test "an athanor is in the host's ledger before its first sync reaches the service, and stays",
       %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    athanor = Wire.encode(ctx.instance, ctx.athanor_id)
    digest = Base.encode16(:crypto.hash(:sha256, athanor), case: :lower)

    entry =
      Path.join([
        :sys.get_state(controller).host_state,
        "controller",
        "athanors",
        ctx.instance.id,
        digest
      ])

    refute File.exists?(entry)

    row = terminal_row(ctx, "ledgered")
    Scripted.hold(fake, "sync", 10_000)

    holding =
      Task.async(fn ->
        Programs.hold(%{
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          server_id: row.id,
          epoch: 1
        })
      end)

    assert_receive {:held, "sync", syncing}, 2_000
    assert File.read!(entry) == athanor
    send(syncing, :go)

    assert {:ok, _grant} = Task.await(holding)
    await_idle(controller)
    assert File.read!(entry) == athanor
  end

  # A retire makes no disk, so the athanor it names, which no sync named,
  # is not recorded: a folder's retire under an athanor CYFR cannot name
  # leaves no entry that no disk's removal would take out.
  test "a kept folder's retire puts no athanor in the host's ledger", %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    athanor = Wire.encode(ctx.instance, "ath_unsynced")
    digest = Base.encode16(:crypto.hash(:sha256, athanor), case: :lower)

    entry =
      Path.join([
        :sys.get_state(controller).host_state,
        "controller",
        "athanors",
        ctx.instance.id,
        digest
      ])

    assert :ok = Programs.home(ctx.instance, "ath_unsynced", "vlt_retired", :retire)
    assert_receive {:control, "home", %{"op" => "retire", "athanor" => ^athanor}, _fields}, 2_000
    refute File.exists?(entry)
  end

  test "an mcp program syncs with its env sealed for its version and lifetime, and signs every request",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    vault_entry(ctx)
    row = mcp_row(ctx, "gh")
    pid = connect(ctx, row)

    assert_receive {:control, "sync", sync, %{generation: 1, boot: "bb_first"}}, 2_000

    assert %{
             "owner" => %{"athanor" => athanor, "server" => server},
             "e" => 1,
             "lease_ms" => 30_000,
             "idle_ms" => 900_000,
             "programs" => [
               %{"name" => "program", "env_names" => ["GITHUB_TOKEN"], "home" => "scratch"}
             ]
           } = sync

    assert {athanor, server} == {Wire.encode(ctx.instance, ctx.athanor_id), row.id}
    # No ceiling is set: the athanor has none but the machine's memory.
    refute Map.has_key?(sync, "athanor_memory_bytes")
    refute Map.has_key?(hd(sync["programs"]), "env")
    refute Map.has_key?(hd(sync["programs"]), "memory_bytes")
    assert_receive {:sealed_env, ^server, %{"program" => %{"GITHUB_TOKEN" => @secret}}}

    assert_receive {:session, "open", %{"program" => "program", "key" => "mcp", "mode" => "run"},
                    %{athanor: ^athanor, server: ^server, generation: 1, epoch: 1}}

    assert_receive {:invoke, "initialize", _fields}

    assert_receive {:invoke, "tools/list",
                    %{athanor: ^athanor, server: ^server, generation: 1, epoch: 1}}

    assert {:ok, %{"content" => [%{"text" => "found"}]}} =
             Mcp.call_tool(pid, "search", %{"q" => "x"})

    assert_receive {:invoke, "tools/call", %{boot: "bb_first", nonce: first_nonce}}

    assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
    assert_receive {:invoke, "tools/call", %{nonce: second_nonce}}
    refute first_nonce == second_nonce

    # The process holds its owner key and no env value.
    refute inspect(:sys.get_state(pid), limit: :infinity) =~ @secret

    refute inspect(:sys.get_state(GenServer.whereis(Programs.via("local"))), limit: :infinity) =~
             @secret
  end

  describe "one claimed controller per backend" do
    test "the row admits one of two members proposing a backend, and the loser can tell which case it is",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "contended")
      peer = claimed_by_peer(ctx, row)

      assert {:error, :claimed_elsewhere} =
               Programs.hold(%{
                 instance: ctx.instance,
                 athanor_id: ctx.athanor_id,
                 server_id: row.id,
                 epoch: 1
               })

      # Nothing was sent, and nothing read: the row comes before the store
      # and before the vault, so a BEAM that holds no claim resolves no
      # env template.
      await_box()
      refute_received {:control, "sync", _sync, _fields}
      refute_received {:sealed_env, _server, _env}
      assert %{owner: @peer, fence: fence} = claim_row(ctx, row)
      assert fence == peer.fence

      # The other BEAM gives it up and this BEAM takes it: one backend, one row.
      assert :ok = JobClaims.release(SuiteBoot.instance(), peer)

      assert {:ok, %{epoch: 1}} =
               Programs.hold(%{
                 instance: ctx.instance,
                 athanor_id: ctx.athanor_id,
                 server_id: row.id,
                 epoch: 1
               })

      assert_receive {:control, "sync", %{"e" => 1}, _fields}, 2_000
      assert %{owner: owner} = taken = claim_row(ctx, row)
      assert owner == activation()
      assert JobClaims.live?(SuiteBoot.instance(), taken)

      # And giving the owner up here gives the row up with it, lease run
      # out, so the next BEAM takes the backend at once.
      Programs.release(%{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: 1
      })

      given_up = claim_row(ctx, row)
      refute JobClaims.live?(SuiteBoot.instance(), given_up)
      assert given_up.fence > taken.fence
    end

    test "a backend's claim is leased for the service lease and renewed on the tick, so a successor waits out lease plus tick",
         %{ctx: ctx, fake: fake} do
      controller = supervise_controller(url: fake.url, root: @root)
      assert_receive {:control, "hello", _hello, _fields}, 2_000
      assert %{lease_ms: 30_000, tick_ms: 10_000} = :sys.get_state(controller)

      vault_entry(ctx)
      row = mcp_row(ctx, "leased-claim")
      connect(ctx, row)
      claim = claim_row(ctx, row)

      # Every write sets the two together, so the lease a successor waits
      # out is the service lease, and the tick that renews it a third of it.
      assert DateTime.diff(claim.lease_until, claim.updated_at, :millisecond) == 30_000

      # A crash report prints the state, claim rows and all: they survive
      # the redaction whole, holding nothing that has to be redacted.
      {:status, _pid, _module, items} = :sys.get_status(controller)
      assert %Opus.Programs.Box.State{claims: held} = status_state(items, Opus.Programs.Box.State)
      assert [{instance, %{owner: owner}}] = Map.values(held)
      assert {instance, owner} == {ctx.instance, activation()}
    end

    # The lease runs out where this BEAM cannot renew it, and another
    # opening takes the row over at a fence this one has never read. The
    # box is the machine's one controller of the service, so the owner is
    # released there; the row is the other opening's.
    test "an opening that loses its claim stops the backend here, releases it at the service, and leaves the row to the opening that took it",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake, lease_ms: 300)
      vault_entry(ctx)
      row = mcp_row(ctx, "handed-over")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, _fields}, 2_000
      watched = Process.monitor(pid)
      held = claim_row(ctx, row)

      eventually(
        fn -> not JobClaims.live?(SuiteBoot.instance(), held) end,
        "the backend claim to run out"
      )

      taken = claimed_by_peer(ctx, row)

      tick(controller)

      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
      assert_released(row, 1)
      state = await_idle(controller)
      assert state.owners == %{}
      assert state.claims == %{}
      assert state.releases == %{}

      # The row stays as the other opening took it, and the claim this
      # opening held writes nothing: the fence refuses it.
      assert %{owner: @peer, fence: fence} = claim_row(ctx, row)
      assert fence == taken.fence
      assert :taken = JobClaims.release(SuiteBoot.instance(), held)

      # Released once: a holder's release after the stand-down, as one
      # that stops late sends it, sends the service nothing more.
      assert :ok =
               Programs.release(%{
                 instance: ctx.instance,
                 athanor_id: ctx.athanor_id,
                 server_id: row.id,
                 epoch: 1
               })

      await_box()
      refute_received {:control, "release", _release, _fields}
    end

    # The box lives across openings. What it cached for one that has ended
    # is that opening's: the row stands as the ended opening left it, to
    # run out, and the owner under it stands down here.
    test "a claim cached for an opening that has ended is not renewed, and its backend stands down",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "ended-opening")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, _fields}, 2_000
      watched = Process.monitor(pid)
      key = {Wire.encode(ctx.instance, ctx.athanor_id), row.id}

      # The claim as an ended opening's box held it: the row taken under
      # that activation, live, and cached here for it.
      assert :ok = JobClaims.release(SuiteBoot.instance(), claim_row(ctx, row))
      ended = Prima.Instance.new_activation()

      assert {:ok, cached} =
               JobClaims.claim(
                 SuiteBoot.instance(),
                 "program",
                 claim_key(ctx, row),
                 ended,
                 30_000
               )

      :sys.replace_state(
        controller,
        &%{&1 | claims: Map.put(&1.claims, key, {ctx.instance, cached})}
      )

      tick(controller)

      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
      assert claim_row(ctx, row) == cached
      state = await_idle(controller)
      assert state.owners == %{}
      assert state.claims == %{}
    end

    # Only the claim lapses: its row's lease is run out here, as a BEAM
    # that could not write its renewal leaves it, while the service still
    # holds the owner under the lease its sync set. A wait for the claim's
    # own lease would run the service's lease out with it (they are one
    # `lease_ms`), and the service would answer the renewal unknown.
    test "a claim that only lapsed is asked for again, and the backend runs on",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "lapsing")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, _fields}, 2_000
      held = claim_row(ctx, row)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.where(Arca.Schemas.JobClaim, id: ^held.id),
          set: [lease_until: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      refute JobClaims.live?(SuiteBoot.instance(), claim_row(ctx, row))
      tick(controller)

      assert %{owner: owner, fence: fence} = retaken = claim_row(ctx, row)
      assert owner == activation()
      assert fence > held.fence
      assert JobClaims.live?(SuiteBoot.instance(), retaken)
      assert Process.alive?(pid)
      refute_received {:control, "release", _release, _fields}
      assert_receive {:control, "renew", %{"owners" => [%{"e" => 1}]}, _fields}, 2_000
    end

    test "an epoch bump gives the backend up here, and the new configuration takes it again",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "reconfigured")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", %{"e" => 1}, _fields}, 2_000
      first = claim_row(ctx, row)
      assert first.owner == activation()

      watched = Process.monitor(pid)
      {:ok, _} = Arca.ProgramStorage.bump_epoch(Sanctum.Context.actor(ctx), row.id)
      tick(controller)

      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
      assert_released(row, 1)

      given_up = claim_row(ctx, row)
      assert given_up.owner == activation()
      assert given_up.fence > first.fence
      refute JobClaims.live?(SuiteBoot.instance(), given_up)

      assert {:ok, %{epoch: 2} = moved} =
               Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "reconfigured")

      connect(ctx, moved)
      assert_receive {:control, "sync", %{"e" => 2}, _fields}, 2_000
      taken = claim_row(ctx, row)
      assert taken.owner == activation()
      assert taken.fence > given_up.fence
      assert JobClaims.live?(SuiteBoot.instance(), taken)
    end

    # Its CYFR's lease lost, the opening no longer acts: its backends stand
    # down and are released at the service, no one is greeted, and the
    # claim is left to run out, renewed no more.
    test "an opening that no longer acts releases its backends at the service and renews no claim",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "headless-claim")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, _fields}, 2_000
      watched = Process.monitor(pid)
      before = claim_row(ctx, row)

      Arca.ControlPlane.record(SuiteBoot.instance(), :lost)
      tick(controller)

      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
      assert_released(row, 1)
      refute_received {:control, "hello", _hello, _fields}
      assert claim_row(ctx, row).fence == before.fence

      state = await_idle(controller)
      assert state.owners == %{}
      assert state.claims == %{}

      # The release is all the service hears of the owner: no renewal
      # before it, and nothing on the next tick.
      refute_received {:control, _type, _message, _fields}
      tick(controller)
      refute_received {:control, _type, _message, _fields}
    end

    # The controller speaks to the service at its boot's generation, not
    # at any CYFR's lease generation: a CYFR's moving greets no one, and
    # its backend runs on under the claim it holds.
    test "a CYFR's lease generation moving greets no one, and its backend runs on",
         %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "regenerated")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, %{generation: 1}}, 2_000
      before = claim_row(ctx, row)

      :ok = next_generation!()
      tick(controller)

      assert_receive {:control, "renew", %{"owners" => [%{"e" => 1}]}, %{generation: 1}}, 2_000
      refute_received {:control, "hello", _hello, _fields}
      assert Process.alive?(pid)

      after_change = claim_row(ctx, row)
      assert after_change.owner == before.owner
      assert JobClaims.live?(SuiteBoot.instance(), after_change)
    end
  end

  describe "a sync that settles after its holder" do
    setup %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      row = terminal_row(ctx, "left-behind")
      owner = %{instance: ctx.instance, athanor_id: ctx.athanor_id, server_id: row.id, epoch: 1}
      Scripted.hold(fake, "sync", 10_000)
      {:ok, controller: controller, row: row, owner: owner}
    end

    for left <- [:killed, :timed_out] do
      test "was #{left} gives the claim up with the owner it releases",
           %{ctx: ctx, controller: controller, row: row, owner: owner} do
        holder =
          case unquote(left) do
            :killed -> spawn(fn -> Programs.hold(owner) end)
            :timed_out -> spawn(fn -> Programs.hold(owner, 300) end)
          end

        watched = Process.monitor(holder)
        assert_receive {:held, "sync", syncing}, 2_000
        if unquote(left) == :killed, do: Process.exit(holder, :kill)
        assert_receive {:DOWN, ^watched, :process, ^holder, _reason}, 2_000
        eventually(fn -> :sys.get_state(controller).owners == %{} end, "the holder's exit")

        send(syncing, :go)
        assert_released(row, 1)
        settled = claim_row(ctx, row)
        live? = JobClaims.live?(SuiteBoot.instance(), settled)

        tick(controller)
        ticked = claim_row(ctx, row)
        state = :sys.get_state(controller)

        released_again? =
          receive do
            {:control, "release", _release, _fields} -> true
          after
            0 -> false
          end

        after_it = %{
          live: live?,
          renewed: ticked != settled,
          peer:
            elem(
              JobClaims.claim(
                SuiteBoot.instance(),
                "program",
                claim_key(ctx, row),
                @peer,
                30_000
              ),
              0
            ),
          released_again: released_again?,
          held: Map.take(state, [:owners, :claims, :releases, :releasing]),
          at_the_service: Programs.status(ctx.instance, ctx.athanor_id, row.id)
        }

        assert after_it == %{
                 live: false,
                 renewed: false,
                 peer: :ok,
                 released_again: false,
                 held: %{owners: %{}, claims: %{}, releases: %{}, releasing: %{}},
                 at_the_service: {:ok, nil}
               }
      end
    end

    test "was replaced by a newer epoch's keeps the claim for that one",
         %{ctx: ctx, controller: controller, row: row, owner: owner} do
      test = self()
      spawn(fn -> Programs.hold(owner) end)
      assert_receive {:held, "sync", syncing}, 2_000
      taken = claim_row(ctx, row)

      {:ok, _} = Arca.ProgramStorage.bump_epoch(Sanctum.Context.actor(ctx), row.id)
      newer = %{owner | epoch: 2}

      holder =
        spawn(fn ->
          send(test, {:held_newer, Programs.hold(newer)})
          receive do: (:done -> :ok)
        end)

      eventually(
        fn -> match?([%{epoch: 2}], Map.values(:sys.get_state(controller).owners)) end,
        "the newer epoch's hold"
      )

      send(syncing, :go)
      assert_receive {:held_newer, {:ok, %{epoch: 2}}}, 3_000
      # The version it replaced is released; the claim is not given up.
      assert_released(row, 1)
      await_idle(controller)

      kept = claim_row(ctx, row)
      assert kept.fence == taken.fence
      assert JobClaims.live?(SuiteBoot.instance(), kept)

      watched = Process.monitor(holder)
      send(holder, :done)
      assert_receive {:DOWN, ^watched, :process, ^holder, _reason}, 2_000
      assert_released(row, 2)
    end
  end

  describe "every stop path releases the owner" do
    setup %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "stoppable")
      pid = connect(ctx, row)
      assert_receive {:control, "sync", _sync, _fields}, 2_000
      admin = %{ctx | permissions: MapSet.new([:*])}
      {:ok, controller: controller, row: row, pid: pid, admin: admin}
    end

    test "delete commits, then releases", %{ctx: ctx, row: row, admin: admin} do
      deleted =
        Sanctum.TestContext.confirming(admin, fn person ->
          Operations.handle("programs", person, %{
            "action" => "delete",
            "name" => "stoppable"
          })
        end)

      held_answer("delete", "removed", deleted)
      assert {:ok, %{deleted: "stoppable"}} = deleted

      assert_released(row, 1)

      assert {:error, :not_found} =
               Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "stoppable")
    end

    test "disable raises the epoch and releases", %{ctx: ctx, row: row, admin: admin} do
      assert {:ok, %{enabled: false, epoch: 2}} =
               Operations.handle("programs", admin, %{
                 "action" => "disable",
                 "name" => "stoppable"
               })

      assert_released(row, 1)

      assert {:ok, %{epoch: 2}} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "stoppable")
    end

    test "restart releases and syncs again at the next epoch", %{row: row, admin: admin} do
      restarted =
        Operations.handle("programs", admin, %{
          "action" => "restart",
          "name" => "stoppable"
        })

      held_answer("restart", "connected", restarted)
      assert {:ok, %{action: "restarted", epoch: 2, status: "ready"}} = restarted

      assert_released(row, 1)
      assert_receive {:control, "sync", %{"e" => 2}, _fields}, 2_000
    end

    test "a process that exits", %{row: row, pid: pid} do
      Process.exit(pid, :kill)
      assert_released(row, 1)
    end

    test "a release the service did not acknowledge is dropped once the owner is synced again at its epoch",
         %{ctx: ctx, fake: fake, controller: controller, row: row, pid: pid} do
      Scripted.refuse_once(fake, "release", "conflict")
      Process.exit(pid, :kill)
      assert_released(row, 1)
      assert %{releases: pending} = :sys.get_state(controller)
      assert pending == %{{Wire.encode(ctx.instance, ctx.athanor_id), row.id} => 1}

      connect(ctx, row)
      assert_receive {:control, "sync", %{"e" => 1}, _fields}, 2_000
      assert %{releases: releases} = await_idle(controller)
      assert releases == %{}

      tick(controller)
      refute_received {:control, "release", _release, _fields}
    end

    test "a vault change raises the epoch after releasing in memory", %{ctx: ctx, row: row} do
      Prima.Test.Env.put_app_env(:cyfr, :tool_server_reconciler_enabled, true)
      start_supervised!(Opus.ToolServers.Reconciler)

      {:ok, entry} = Arca.VaultStorage.get_by_name(Sanctum.Context.actor(ctx), "gh-token")
      {:ok, _} = Sanctum.Vault.revoke(ctx, entry.id)

      assert_released(row, 1)
      :sys.get_state(Opus.ToolServers.Reconciler)

      assert {:ok, %{epoch: 2}} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "stoppable")
    end

    test "an archived athanor", %{ctx: ctx, row: row} do
      Prima.Test.Env.put_app_env(:cyfr, :tool_server_reconciler_enabled, true)
      start_supervised!(Opus.ToolServers.Reconciler)

      Cyfr.Bus.broadcast_global(
        ctx.instance,
        Cyfr.Bus.athanor_archived_global(),
        Cyfr.Bus.AthanorArchived.new(ctx.athanor_id)
      )

      assert_released(row, 1)
    end

    test "renewal releases an owner whose row moved on, and raises the epoch of one the service forgot",
         %{ctx: ctx, controller: controller, row: row, pid: pid, fake: fake} do
      watched = Process.monitor(pid)
      tick(controller)

      assert_receive {:control, "renew", %{"owners" => [%{"e" => 1}], "lease_ms" => 30_000}, _},
                     2_000

      refute_received {:control, "release", _release, _fields}

      # The service no longer runs it: the epoch is raised and the process stopped.
      Scripted.set(fake, :owners, %{})
      tick(controller)
      assert_receive {:control, "renew", _renew, _fields}, 2_000
      assert_receive {:DOWN, ^watched, :process, ^pid, _reason}, 2_000
      assert_released(row, 1)

      assert {:ok, %{epoch: 2}} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "stoppable")

      # A row whose epoch moved without a stop fails the fence at renewal.
      other = mcp_row(ctx, "fenced")
      other_pid = connect(ctx, other)
      assert_receive {:control, "sync", %{"owner" => %{"server" => server}}, _}, 2_000
      assert server == other.id
      other_watched = Process.monitor(other_pid)
      {:ok, _} = Arca.ProgramStorage.bump_epoch(Sanctum.Context.actor(ctx), other.id)
      tick(controller)
      assert_receive {:DOWN, ^other_watched, :process, ^other_pid, _reason}, 2_000
      assert_released(other, 1)
    end
  end

  test "the operator's lease, idle period and athanor ceiling are what a sync asks for, renewed every third of the lease",
       %{ctx: ctx, fake: fake} do
    # Rows an earlier release stored under the old settings' names are no
    # period and no ceiling: the machine's environment is their one source.
    {:ok, %{revision: revision}} = Arca.PlatformSettings.all(ctx.instance)

    {2, _} =
      Arca.Repo.insert_all(Arca.PlatformSettings.Row, [
        %{
          key: "locus_backends_lease_ms",
          value: "9000",
          revision: revision,
          set_at: DateTime.utc_now()
        },
        %{
          key: "athanor_program_memory_bytes",
          value: "1",
          revision: revision,
          set_at: DateTime.utc_now()
        }
      ])

    Cyfr.Test.Settings.machine(:locus_backends_lease_ms, 6_000)
    Cyfr.Test.Settings.machine(:locus_backends_idle_ms, 120_000)
    Cyfr.Test.Settings.machine(:athanor_program_memory_bytes, 536_870_912)

    controller = supervise_controller(url: fake.url, root: @root)

    assert %{lease_ms: 6_000, idle_ms: 120_000, athanor_memory_bytes: 536_870_912, tick_ms: 2_000} =
             :sys.get_state(controller)

    assert_receive {:control, "hello", _hello, _fields}, 2_000

    vault_entry(ctx)
    connect(ctx, mcp_row(ctx, "leased"))

    assert_receive {:control, "sync",
                    %{
                      "lease_ms" => 6_000,
                      "idle_ms" => 120_000,
                      "athanor_memory_bytes" => 536_870_912
                    }, _fields},
                   2_000

    # A folder's reset may be what makes its person's machine, so it names
    # the ceiling too.
    assert :ok = Programs.home(ctx.instance, ctx.athanor_id, "vlt_leased", :reset)

    assert_receive {:control, "home", %{"athanor_memory_bytes" => 536_870_912}, _fields}, 2_000

    tick(controller)
    assert_receive {:control, "renew", %{"lease_ms" => 6_000}, _fields}, 2_000

    # Read once, as the controller starts: a value written after it is not
    # the controller's.
    Cyfr.Test.Settings.machine(:locus_backends_lease_ms, 9_000)
    Cyfr.Test.Settings.machine(:athanor_program_memory_bytes, 268_435_456)
    tick(controller)

    assert %{lease_ms: 6_000, athanor_memory_bytes: 536_870_912, tick_ms: 2_000} =
             :sys.get_state(controller)
  end

  test "the first home call after a backends restart greets the new boot and is sent again",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    Scripted.restart(fake, "bb_second")
    assert :ok = Programs.home(ctx.instance, ctx.athanor_id, "vlt_restart", :reset)
    assert_receive {:control, "hello", _message, %{boot: "-"}}, 2_000
    assert_receive {:control, "home", %{"op" => "reset"}, %{boot: "bb_second"}}, 2_000
  end

  test "a restarted service is greeted, reconciled and every live owner synced under its new boot",
       %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    vault_entry(ctx)
    row = mcp_row(ctx, "survivor")
    pid = connect(ctx, row)
    assert_receive {:control, "sync", _sync, %{boot: "bb_first"}}, 2_000

    Scripted.restart(fake, "bb_second")
    tick(controller)

    assert_receive {:control, "hello", _hello, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", _reconcile, %{boot: "bb_second"}}, 2_000
    assert_receive {:control, "sync", %{"e" => 1}, %{boot: "bb_second"}}, 2_000
    assert_receive {:sealed_env, _server, _env}
    await_grant(pid, &(&1.boot == "bb_second"))
    assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
    assert_receive {:invoke, "tools/call", %{boot: "bb_second"}}
  end

  test "a second service boot gets a lifetime of its own, and the last one's close ends nothing of it",
       %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    vault_entry(ctx)
    row = mcp_row(ctx, "restart-lifetime")
    pid = connect(ctx, row)
    old = :sys.get_state(pid).lifetime
    assert :ok == Programs.box_close(old)

    Scripted.restart(fake, "bb_second")
    tick(controller)
    await_grant(pid, &(&1.boot == "bb_second"))
    assert {:ok, _} = Mcp.call_tool(pid, "search", %{})

    current = :sys.get_state(pid).lifetime
    assert :ok == Programs.box_close(old)
    running = Enum.any?(Scripted.sessions(fake, row.id), fn {_id, session} -> session.running end)

    assert {old != current, running} == {true, true},
           "the closed lifetime came back, and its old close ended the replacement"
  end

  # One boot, one generation: a controller its supervisor restarts greets
  # the service at the generation it was started with, above the mark the
  # one before left (its seq is later), and keeps no owner; a holder whose
  # next call finds its owner gone makes it again.
  test "a controller restarted inside one boot greets the service at the boot's generation, and a holder makes its owner again",
       %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    vault_entry(ctx)
    row = mcp_row(ctx, "restarted-controller")
    pid = connect(ctx, row)
    assert_receive {:control, "sync", _sync, %{generation: 1}}, 2_000

    Process.exit(controller, :kill)

    assert_receive {:control, "hello", %{"g" => 1}, %{generation: 1}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, %{generation: 1}}, 2_000
    restarted = GenServer.whereis(Programs.via("local"))
    refute restarted == controller
    await_idle(restarted)

    assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
    assert_receive {:control, "sync", %{"e" => 1}, %{generation: 1}}, 2_000
    assert_receive {:invoke, "tools/call", %{generation: 1, epoch: 1}}, 2_000
  end

  # The BEAM restarted: its generation is the host's file's next, and the
  # service's mark is the earlier boot's, at a sequence a new BEAM's does
  # not reach. The next box's hello is taken by its generation alone, with
  # no CYFR acting, and its reconcile retires what the earlier boot left.
  test "a box of the next boot greets the service at its generation with no CYFR acting, and its reconcile retires the earlier boot's owners",
       %{ctx: ctx, fake: fake} do
    opts =
      Keyword.merge(Scripted.controller_defaults(),
        url: fake.url,
        root: @root,
        tick_ms: 3_600_000,
        generation: 2
      )

    earlier =
      start_supervised!(
        Supervisor.child_spec({Opus.Programs.Box, opts}, id: :earlier_boot, restart: :temporary)
      )

    assert_receive {:control, "hello", %{"g" => 2}, %{generation: 2}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, %{generation: 2}}, 2_000
    await_idle(earlier)

    row = terminal_row(ctx, "earlier-boot")
    holder = box_holder(row)
    assert_receive {:control, "sync", %{"e" => 1}, %{generation: 2}}, 2_000
    athanor = Wire.encode(ctx.instance, ctx.athanor_id)
    assert Agent.get(fake.agent, & &1.owners) == %{{athanor, row.id} => {2, 1}}

    # The BEAM stops: its box and the holder end with it, releasing nothing.
    Process.exit(earlier, :kill)
    Process.exit(holder, :kill)

    eventually(
      fn -> GenServer.whereis(Programs.via("local")) == nil end,
      "the earlier boot's box to be gone"
    )

    Scripted.set(fake, :hwm, {2, 1_000_000_000_000_000})
    Arca.ControlPlane.record(SuiteBoot.instance(), :lost)

    controller =
      supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000, generation: 3)

    assert_receive {:control, "hello", %{"g" => 3}, %{generation: 3}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, %{generation: 3}}, 2_000
    assert %{boot: "bb_first", generation: 3, owners: owners} = await_idle(controller)
    assert {owners, Agent.get(fake.agent, & &1.owners)} == {%{}, %{}}
  end

  # The application hands the local box the generation the boot minted,
  # read from the child specs the boot starts.
  test "the application starts the local box at this boot's generation, with the host's state" do
    Prima.Test.Env.put_persistent_term({Cyfr.HostState, :generation}, 7)
    Prima.Test.Env.put_app_env(:cyfr, :host_state_path, "/a/host")

    assert [opts] = box_starts(Cyfr.Application.tiers())
    assert {opts[:generation], opts[:host_state]} == {7, "/a/host"}
  end

  # The host's state lost while the service ran: the service holds a later
  # generation than this boot's and refuses every hello until it restarts.
  # The box says so once, naming the cause and its end, runs nothing
  # meanwhile, and greets the service once it has restarted.
  test "a service holding a later generation than the boot's is logged once while it refuses every hello, and runs nothing until it restarts",
       %{ctx: ctx, fake: fake} do
    Scripted.set(fake, :hwm, {2, 0})
    row = terminal_row(ctx, "refused-generation")
    owner = %{instance: ctx.instance, athanor_id: ctx.athanor_id, server_id: row.id, epoch: 1}

    {controller, log} =
      with_log(fn ->
        controller = supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
        await_idle(controller)
        for _ <- 1..3, do: tick(controller)
        assert named_hold(owner) == {:error, :backends_unavailable}
        assert %{boot: nil, generation_refused: true} = await_idle(controller)
        controller
      end)

    said =
      ~r/the backends role holds a later generation than this boot's \(1\) and refuses every control message: no program runs here until the backends role restarts/

    assert {length(Regex.scan(said, log)), log =~ "hello failed"} == {1, false}
    refute_received {:control, _type, _message, _fields}

    Scripted.restart(fake, "bb_second")
    tick(controller)
    assert_receive {:control, "hello", %{"g" => 1}, %{boot: "-"}}, 2_000
    assert %{boot: "bb_second", generation_refused: false} = await_idle(controller)
  end

  # A hold's answer with its grant named, never shown: a grant carries
  # the owner's key, which a failing assertion would print.
  defp named_hold(owner), do: with({:ok, _grant} <- Programs.hold(owner), do: :granted)

  # The start options of every box in the boot's census.
  defp box_starts(census) do
    Enum.flat_map(census, fn
      {_id, _strategy, _intensity, children} -> box_starts(children)
      %{start: {Opus.Programs.Box, :start_link, [opts]}} -> [opts]
      _child -> []
    end)
  end

  test "nothing is sent, and no owner synced, while this boot does not own the control plane",
       %{ctx: ctx, fake: fake} do
    controller = start_controller(fake)
    row = mcp_row(ctx, "headless", %{"NODE_ENV" => "production"})
    Arca.ControlPlane.record(SuiteBoot.instance(), :lost)

    answer =
      named_hold(%{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: 1
      })

    # Refused before anything is taken: the hold opens no claim row.
    claim = JobClaims.read(SuiteBoot.instance(), "program", claim_key(ctx, row))
    assert {answer, claim} == {{:error, :control_plane_lost}, {:error, :not_found}}

    tick(controller)
    refute_received {:control, _type, _message, _fields}
  end

  test "a call refused as epoch_ahead syncs again and is sent once more", %{ctx: ctx, fake: fake} do
    start_controller(fake)
    row = mcp_row(ctx, "ahead", %{"NODE_ENV" => "production"})
    pid = connect(ctx, row)
    assert_receive {:control, "sync", _sync, _fields}, 2_000

    Scripted.refuse_once(fake, "tools/call", "epoch_ahead")

    assert {:ok, %{"content" => _}} = Mcp.call_tool(pid, "search", %{})

    # The refused send carried the call and nothing ran; the owner is synced
    # again and the call sent once more, which runs.
    assert_receive {:control, "sync", _again, _fields}, 2_000
    assert_receive {:invoke, "tools/call", _retried}
    eventually(fn -> :sys.get_state(pid).in_flight == %{} end, "the server's calls to end")
    refute_received {:invoke, "tools/call", _twice}
  end

  test "a server that fails is not restarted, and its failures take no other server down",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    failing = mcp_row(ctx, "failing", %{"NODE_ENV" => "production"})
    bystander_row = mcp_row(ctx, "bystander", %{"NODE_ENV" => "production"})
    bystander = connect(ctx, bystander_row)
    supervisor = Process.whereis(Mcp.Supervisor)

    # More failures within the supervisor's restart window than its
    # intensity allows: each server is started again by its use alone.
    for _failure <- 1..5 do
      pid = connect(ctx, failing)
      down = Process.monitor(pid)
      capture_log(fn -> catch_exit(GenServer.call(pid, :no_such_call)) end)
      assert_receive {:DOWN, ^down, :process, ^pid, _crash}, 2_000

      assert Registry.lookup(
               Mcp.Registry,
               Mcp.key(ctx.instance, failing.name, ctx.athanor_id)
             ) == []
    end

    assert Process.whereis(Mcp.Supervisor) == supervisor
    assert Process.alive?(bystander)

    assert {:ok, %{"content" => _}} = Mcp.call_tool(bystander, "search", %{})
  end

  test "a call refused as stale_epoch after the row moved leaves the server in error",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    row = mcp_row(ctx, "moved", %{"NODE_ENV" => "production"})
    pid = connect(ctx, row)
    assert_receive {:control, "sync", _sync, _fields}, 2_000

    {:ok, _} = Arca.ProgramStorage.bump_epoch(Sanctum.Context.actor(ctx), row.id)
    Scripted.refuse_once(fake, "tools/call", "stale_epoch")

    assert {:error, message} = Mcp.call_tool(pid, "search", %{})
    assert message =~ "changed"
    assert %{status: :error} = :sys.get_state(pid)
    await_box()
    refute_received {:control, "sync", _sync, _fields}
  end

  # No count of programs is a person's: one athanor may define as many as
  # memory holds, however small the service's pool of uids.
  test "one athanor's programs hold no share of the service's pool", %{ctx: ctx, fake: fake} do
    Scripted.set(fake, :pool, 4)
    start_controller(fake)
    first = mcp_row(ctx, "first", %{"NODE_ENV" => "production"})
    second = mcp_row(ctx, "second", %{"NODE_ENV" => "production"})
    connect(ctx, first)
    first_id = first.id
    assert_receive {:control, "sync", %{"owner" => %{"server" => ^first_id}}, _fields}, 2_000

    assert {:ok, %{epoch: 1}} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: second.id,
               epoch: 1
             })

    second_id = second.id
    assert_receive {:control, "sync", %{"owner" => %{"server" => ^second_id}}, _fields}, 2_000
  end

  test "an env template that does not resolve refuses the sync and sends nothing", %{
    ctx: ctx,
    fake: fake
  } do
    start_controller(fake)
    row = mcp_row(ctx, "unresolved", %{"GITHUB_TOKEN" => "vault:absent"})

    assert {:error, {:env_unresolved, "GITHUB_TOKEN"}} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: row.id,
               epoch: 1
             })

    await_box()
    refute_received {:control, "sync", _sync, _fields}
  end

  test "an mcp program refuses an attach-only entry before starting a backend", %{
    ctx: ctx,
    fake: fake
  } do
    start_controller(fake)
    attached = vault_entry(ctx, %{disclose: false})
    admin = %{ctx | permissions: MapSet.new([:*])}
    actor = Sanctum.Context.actor(ctx)

    naming = fn entry ->
      %{
        "command" => "npx -y @modelcontextprotocol/server-github",
        "env" => %{"GITHUB_TOKEN" => "vault:" <> entry, "NODE_ENV" => "production"}
      }
    end

    # An add names how CYFR talks to the program; an update cannot.
    adding = &Map.put(naming.(&1), "talk", "mcp")

    refusal =
      "GITHUB_TOKEN names a key this program cannot be given. On the Vault page, add the key if " <>
        "it is not there. If it is, press Manage, then Replace key where it says “enter it " <>
        "again”, Sign in again where it says “sign in again”, Delete where it says " <>
        "“revoked”, to add it anew, or Change destination to turn on “Let reagents read the " <>
        "value itself”. Then try again."

    # Neither definition verb stores it, and neither names the entry.
    assert {:error, {:invalid_argument, ^refusal}} =
             Operations.handle("programs", admin, %{
               "action" => "create",
               "name" => "attached",
               "config" => adding.("gh-token")
             })

    assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "attached")

    literal = mcp_row(ctx, "literal", %{"NODE_ENV" => "production"})

    assert {:error, {:invalid_argument, ^refusal}} =
             Operations.handle("programs", admin, %{
               "action" => "update",
               "name" => "literal",
               "epoch" => literal.epoch,
               "config" => naming.("gh-token")
             })

    assert {:ok, %{epoch: 1, env: unchanged}} = Arca.ProgramStorage.get(actor, "literal")
    assert unchanged == %{"NODE_ENV" => "production"}

    # A row naming it underneath is refused at sync, in the reader's words,
    # before its env is sealed or anything reaches the service.
    underneath = mcp_row(ctx, "underneath")

    assert {:error, :disclosure_refused} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: underneath.id,
               epoch: 1
             })

    await_box()
    refute_received {:control, "sync", _sync, _fields}
    refute_received {:sealed_env, _server, _env}

    # Its server process and its Test answer say why, never which entry.
    assert {:error, connect_sentence} = Mcp.ensure_started(underneath, ctx)
    assert connect_sentence == Sanctum.Refusals.render(:disclosure_refused)

    assert {:error, sentence} =
             Operations.handle("programs", admin, %{"action" => "test", "name" => "underneath"})

    assert sentence == Sanctum.Refusals.render(:disclosure_refused)
    refute sentence =~ "gh-token"
    await_box()
    refute_received {:control, "sync", _sync, _fields}

    # Nothing of the entry was unsealed.
    assert {:ok, %{last_used_at: nil}} = Arca.VaultStorage.get(actor, attached.id)

    # A disclosed entry is admitted at create and reaches the backend's env;
    # one a restore set aside is refused until Replace key, as the refusal
    # says.
    disclosed = vault_entry(ctx, %{name: "gh-disclosed"})
    {:ok, _} = Arca.VaultStorage.set_status(actor, disclosed.id, "needs_reauth")

    create_disclosed = fn person ->
      Operations.handle("programs", person, %{
        "action" => "create",
        "name" => "disclosed",
        "config" => adding.("gh-disclosed")
      })
    end

    assert {:error, {:invalid_argument, ^refusal}} = create_disclosed.(admin)

    {:ok, _rev} =
      Sanctum.TestContext.confirming(admin, fn person ->
        Sanctum.Vault.rotate(person, %{
          id: disclosed.id,
          fields: %{"token" => @secret},
          expected_payload_rev: disclosed.payload_rev
        })
      end)

    assert {:ok, %{status: "ready"}} =
             Sanctum.TestContext.confirming(admin, create_disclosed)

    assert_receive {:sealed_env, _server, %{"program" => %{"GITHUB_TOKEN" => @secret}}}, 2_000
  end

  test "a disclosed entry beside an attach-only one is not unsealed: the sync is refused first",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    disclosed = vault_entry(ctx)
    vault_entry(ctx, %{name: "gh-attached", disclose: false})

    # The disclosed entry's variable sorts first, so a resolution that
    # unsealed as it went would have read it before meeting the other.
    row =
      mcp_row(ctx, "mixed", %{
        "A_TOKEN" => "vault:gh-token",
        "B_TOKEN" => "vault:gh-attached"
      })

    assert {:error, :disclosure_refused} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: row.id,
               epoch: 1
             })

    assert {:ok, %{last_used_at: nil}} =
             Arca.VaultStorage.get(Sanctum.Context.actor(ctx), disclosed.id)

    await_box()
    refute_received {:control, "sync", _sync, _fields}
    refute_received {:sealed_env, _server, _env}

    # An entry that is not there refuses the sync alike, the disclosed one
    # still unread.
    absent = mcp_row(ctx, "absent", %{"A_TOKEN" => "vault:gh-token", "B_TOKEN" => "vault:nope"})

    assert {:error, {:env_unresolved, "B_TOKEN"}} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: absent.id,
               epoch: 1
             })

    assert {:ok, %{last_used_at: nil}} =
             Arca.VaultStorage.get(Sanctum.Context.actor(ctx), disclosed.id)
  end

  # A definition a member wrote names an entry of its own athanor and
  # nothing else (`Sanctum.VaultReader`): an env naming, by name, only an
  # entry another person's athanor holds and shares with everyone finds no
  # entry of that name, and the shared entry is neither unsealed nor used.
  test "an env naming only another athanor's shared entry is unresolved and reads nothing of it",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    entry_name = "shared-only-#{System.unique_integer([:positive])}"
    shared = shared_entry!(entry_name)

    assert {:error, :not_found} =
             Arca.VaultStorage.get_by_name(Sanctum.Context.actor(ctx), entry_name)

    before = shared_state(shared)
    assert {%{status: "active", last_used_at: nil}, %{status: "active"}, _usage} = before
    row = mcp_row(ctx, "shared-named", %{"GITHUB_TOKEN" => "vault:" <> entry_name})

    assert {:error, {:env_unresolved, "GITHUB_TOKEN"}} =
             Programs.hold(%{
               instance: ctx.instance,
               athanor_id: ctx.athanor_id,
               server_id: row.id,
               epoch: 1
             })

    await_box()
    refute_received {:control, "sync", _sync, _fields}
    refute_received {:sealed_env, _server, _env}

    # The reader the sync would unseal through, asked directly: no entry of
    # the athanor, nothing unsealed. The sync above refuses before it
    # reaches it.
    assert {:error, :not_found} =
             Sanctum.VaultReader.unseal_disclosed(ctx.instance, ctx.athanor_id, entry_name)

    assert shared_state(shared) == before
  end

  test "get reports what the service runs for an mcp program", %{ctx: ctx, fake: fake} do
    start_controller(fake)
    row = mcp_row(ctx, "described", %{"NODE_ENV" => "production"})
    connect(ctx, row)
    admin = %{ctx | permissions: MapSet.new([:*])}

    described =
      Operations.handle("programs", admin, %{
        "action" => "get",
        "name" => "described"
      })

    held_answer("get", "program", described)

    assert {:ok,
            %{
              talk: "mcp",
              epoch: 1,
              status: "ready",
              programs: [%{"name" => "program"}]
            }} = described

    assert_receive {:control, "status", %{"owners" => [%{"server" => server}]}, _fields}, 2_000
    assert server == row.id
  end

  test "a command that expands a vault-bound name is saved with its warning, and its program starts",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    vault_entry(ctx)
    admin = %{ctx | permissions: MapSet.new([:*])}
    actor = Sanctum.Context.actor(ctx)

    config = fn command ->
      %{"command" => command, "env" => %{"GITHUB_TOKEN" => "vault:gh-token"}}
    end

    expanding = ~s(npx -y @modelcontextprotocol/server-github --token "$GITHUB_TOKEN")

    warning =
      "The command expands GITHUB_TOKEN, a vault-bound env name: the " <>
        "value is placed on the command line, where every process of the program's own " <>
        "session can read it; the safe route is to let the " <>
        "program read it from its environment."

    log =
      capture_log(fn ->
        created =
          Sanctum.TestContext.confirming(admin, fn person ->
            Operations.handle("programs", person, %{
              "action" => "create",
              "name" => "expanding",
              "config" => Map.put(config.(expanding), "talk", "mcp")
            })
          end)

        held_answer("create", "connected", created)
        assert {:ok, %{status: "ready", warnings: [^warning]}} = created
      end)

    # The definition is stored as written, its program runs with the value
    # in its env, and the start says so once in the log.
    assert {:ok, %{epoch: 1, command: ^expanding}} = Arca.ProgramStorage.get(actor, "expanding")
    assert_receive {:control, "sync", %{"e" => 1}, _fields}, 2_000
    assert_receive {:sealed_env, _server, %{"program" => %{"GITHUB_TOKEN" => @secret}}}, 2_000
    assert [_once] = Regex.scan(~r/starts with a warning: #{Regex.escape(warning)}/, log)

    # A later reader sees it on the program.
    assert {:ok, %{warnings: [^warning]}} =
             Operations.handle("programs", admin, %{"action" => "get", "name" => "expanding"})

    # An update keeps the warning while the command expands the name, and
    # drops it once the program reads the value from its environment. A
    # changed command is confirmed.
    update = fn epoch, command ->
      Sanctum.TestContext.confirming(admin, fn person ->
        Operations.handle("programs", person, %{
          "action" => "update",
          "name" => "expanding",
          "epoch" => epoch,
          "config" => config.(command)
        })
      end)
    end

    assert capture_log(fn ->
             updated = update.(1, expanding <> " --stdio")
             held_answer("update", "connected", updated)
             assert {:ok, %{status: "ready", warnings: [^warning], epoch: 2}} = updated
           end) =~ "starts with a warning"

    refute capture_log(fn ->
             assert {:ok, %{status: "ready", warnings: [], epoch: 3}} =
                      update.(2, "npx -y @modelcontextprotocol/server-github")
           end) =~ "starts with a warning"

    assert {:ok, %{warnings: []}} =
             Operations.handle("programs", admin, %{"action" => "get", "name" => "expanding"})
  end

  test "a stored row whose command places a vault-bound value on the command line syncs at start",
       %{ctx: ctx, fake: fake} do
    start_controller(fake)
    vault_entry(ctx)

    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "stored",
        talk: "mcp",
        command: "npx server --token $GITHUB_TOKEN --at `date`",
        env: %{"GITHUB_TOKEN" => "vault:gh-token", "NODE_TOKEN" => "vault:gh-token"}
      })

    owner = %{
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      server_id: row.id,
      epoch: row.epoch
    }

    log =
      capture_log(fn ->
        assert {:ok, %{epoch: epoch}} = Programs.hold(owner)
        assert epoch == row.epoch
      end)

    assert_received {:control, "sync", %{"e" => e}, _fields}
    assert e == row.epoch

    assert_received {:sealed_env, _server,
                     %{"program" => %{"GITHUB_TOKEN" => @secret, "NODE_TOKEN" => @secret}}}

    assert log =~ "starts with a warning: The command expands GITHUB_TOKEN, "

    assert log =~
             ~s(starts with a warning: The command has "`" beside the vault-bound NODE_TOKEN: )

    Programs.release(owner)
  end

  # Every session message the script reported so far, dropped from the
  # mailbox.
  defp flush_sessions do
    receive do
      {:session, _type, _message, _fields} -> flush_sessions()
      {:invoke, _method, _fields} -> flush_sessions()
    after
      0 -> :ok
    end
  end

  defp terminal_row(ctx, name, over \\ %{}) do
    {:ok, row} =
      Arca.ProgramStorage.insert(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{
            cap: 0,
            name: name,
            talk: "terminal",
            home: "kept",
            home_max_bytes: 2_147_483_648,
            command: "npx -y @anthropic-ai/claude-code",
            env: %{}
          },
          over
        )
      )

    row
  end

  # The preview a pending confirmation shows, as the store holds it.
  defp preview(ctx, id) do
    {:ok, record} =
      Arca.PendingConfirmations.get(Sanctum.Context.actor(ctx), Prima.Confirmation.ref(id))

    Jason.decode!(record.preview)
  end

  # The confirmations opened for `operation` in the context's athanor.
  defp confirmations(ctx, operation) do
    Ecto.Query.from(c in Arca.Schemas.PendingConfirmation,
      where: c.athanor_id == ^ctx.athanor_id and c.operation == ^operation
    )
    |> Arca.Repo.all()
  end

  # The session a brain's answer left on the thread (`Arca.TurnStorage`
  # keeps it there).
  # `session` kept on `thread`, stored with the program row `row_id` as a
  # program brain's batch stores it, or with none, as a reagent's is.
  defp keep_session!(thread, session, row_id \\ nil) do
    progress = if row_id, do: Jason.encode!(%{"row" => row_id, "epoch" => 1})

    {1, _} =
      Ecto.Query.from(t in Arca.Schemas.Thread, where: t.id == ^thread.id)
      |> Arca.Repo.update_all(set: [brain_session: session, brain_progress: progress])
  end

  describe "sessions" do
    # The scripted service keys, ends and idles sessions as Locus does.
    defp held(ctx, fake, name) do
      start_controller(fake)
      row = mcp_row(ctx, name, %{"NODE_ENV" => "production"})

      {:ok, grant} =
        Programs.hold(%{
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          server_id: row.id,
          epoch: row.epoch
        })

      grant
    end

    defp opened(grant, home_id, mode) do
      named = %{program: "program", home_id: home_id, key: "k", mode: mode}
      asked(grant, Programs.lifetime(grant, named))
    end

    defp asked(grant, lifetime) do
      size = if lifetime.mode == :terminal, do: %{rows: 24, cols: 80}, else: %{}

      {:ok, answer} =
        Opus.Programs.Session.open(
          SuiteBoot.instance(),
          grant,
          Map.put(size, :lifetime, lifetime)
        )

      answer
    end

    test "the service keys a process by its lifetime, program, home, key and mode", %{
      ctx: ctx,
      fake: fake
    } do
      grant = held(ctx, fake, "keyed")
      named = %{program: "program", home_id: "vlt_keyed", key: "k", mode: :run}
      lifetime = Programs.lifetime(grant, named)
      run = asked(grant, lifetime)
      assert %{resumed: true, session: same} = asked(grant, lifetime)
      assert same == run.session

      assert %{resumed: false, session: terminal} = opened(grant, "vlt_keyed", :terminal)
      assert %{resumed: false, session: other_home} = opened(grant, "vlt_other", :run)
      assert Enum.uniq([run.session, terminal, other_home]) == [run.session, terminal, other_home]
    end

    test "a reset of a home ends every session of that home", %{ctx: ctx, fake: fake} do
      grant = held(ctx, fake, "reset")
      %{session: in_home} = opened(grant, "vlt_reset", :run)
      %{session: elsewhere} = opened(grant, "vlt_spared", :run)

      assert :ok = Programs.home(ctx.instance, ctx.athanor_id, "vlt_reset", :reset)

      assert {:ok, %{running: false}} = Opus.Programs.Session.recv(grant, in_home, 0, 0)
      assert {:ok, %{running: true}} = Opus.Programs.Session.recv(grant, elsewhere, 0, 0)
    end

    test "a waiting recv counts as use at its arrival alone, so idle ends the session it waits on",
         %{ctx: ctx, fake: fake} do
      grant = held(ctx, fake, "waiting")
      %{session: session} = opened(grant, nil, :run)
      Scripted.set(fake, :idle_ms, 300)

      started = System.monotonic_time(:millisecond)
      assert {:ok, %{running: false}} = Opus.Programs.Session.recv(grant, session, 0, 3_000)
      assert System.monotonic_time(:millisecond) - started < 2_500
    end

    test "an mcp program's session is read only while a call is outstanding, so idle ends it and the next call initializes it again",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = mcp_row(ctx, "idling", %{"NODE_ENV" => "production"})
      pid = connect(ctx, row)
      assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
      assert_receive {:invoke, "tools/call", _fields}, 2_000

      # Answered, nothing is outstanding: no reader polls the session, so it
      # sees no activity of this server's.
      flush_sessions()
      refute_receive {:session, "recv", _message, _fields}, 400

      # The service ends it for idleness; the next call finds it ended, opens
      # it again and initializes the backend afresh before calling.
      Scripted.set(fake, :idle_ms, 200)
      # sleep-ok: the fake's 200 ms idle_ms passes, so the service ends the session for idleness
      Process.sleep(300)

      assert {:ok, %{"content" => [%{"text" => "found"}]}} = Mcp.call_tool(pid, "search", %{})

      assert_receive {:session, "open", %{"key" => "mcp"}, _fields}, 2_000
      assert_receive {:invoke, "initialize", _fields}, 2_000
      assert_receive {:invoke, "tools/call", _fields}, 2_000
      assert [_ended, _running] = Map.values(Scripted.sessions(fake, row.id))
    end

    test "a session that ends fails the call awaiting it, and the next call opens it again",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = mcp_row(ctx, "ending", %{"NODE_ENV" => "production"})
      pid = connect(ctx, row)
      Scripted.set(fake, :silent, ["tools/call"])

      call = Task.async(fn -> Mcp.call_tool(pid, "search", %{}) end)
      assert_receive {:invoke, "tools/call", _fields}, 2_000
      Scripted.end_sessions(fake, row.id)

      assert {:error, sentence} = Task.await(call, 5_000)
      assert sentence =~ "ended before it answered"

      Scripted.set(fake, :silent, [])
      assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
      assert_receive {:invoke, "initialize", _fields}, 2_000
    end

    for {cause, words} <- [
          cap: "it needed more memory than one piece of work may use on this machine.",
          machine: "the memory it shares with other work ran out.",
          either:
            "it ran out of memory, and CYFR could not tell whether its own cap or a limit " <>
              "above it did it."
        ] do
      @cause cause
      @words words
      test "a session memory ends (#{cause}) fails the call awaiting it saying so, and the " <>
             "next call opens it again",
           %{ctx: ctx, fake: fake} do
        start_controller(fake)
        row = mcp_row(ctx, "hungry-#{@cause}", %{"NODE_ENV" => "production"})
        pid = connect(ctx, row)
        Scripted.set(fake, :silent, ["tools/call"])

        call = Task.async(fn -> Mcp.call_tool(pid, "search", %{}) end)
        assert_receive {:invoke, "tools/call", _fields}, 2_000
        Scripted.end_sessions_for_memory(fake, row.id, @cause)

        assert {:error, sentence} = Task.await(call, 5_000)
        assert sentence =~ "#{row.name} stopped: #{@words}"

        Scripted.set(fake, :silent, [])
        assert {:ok, _} = Mcp.call_tool(pid, "search", %{})
        assert_receive {:invoke, "initialize", _fields}, 2_000
      end
    end

    test "a tool's start refused for room says so, naming no program, size or sum",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      other = mcp_row(ctx, "holder", %{"NODE_ENV" => "production"})
      row = mcp_row(ctx, "refused", %{"NODE_ENV" => "production"})

      held = %{
        need: 402_653_184,
        free: 0,
        mine: [%{kind: "program", subject: other.id, bytes: 524_288_000}],
        others_bytes: 104_857_600
      }

      Scripted.refuse_once(fake, "open", {"capacity", held})

      assert {:error, sentence} = Mcp.ensure_started(row, ctx)

      assert sentence =~
               "refused could not start: not enough memory is free for it. Stop one on the " <>
                 "Programs page, or wait."

      refute sentence =~ "holder"

      refute sentence =~ "backends"
    end

    # A reagent in a chain is untrusted code: what its call of a program's
    # tool is told of a start refused for room names no program, size or sum.
    test "a reagent's call of a program tool refused for room is told no name, size or sum",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      other = mcp_row(ctx, "holder", %{"NODE_ENV" => "production"})
      row = mcp_row(ctx, "refused", %{"NODE_ENV" => "production"})

      held = %{
        need: 402_653_184,
        free: 0,
        mine: [%{kind: "program", subject: other.id, bytes: 524_288_000}],
        others_bytes: 104_857_600
      }

      Scripted.refuse_once(fake, "open", {"capacity", held})

      # As the proxy reaches it (`Opus.ToolServers.Proxy.dispatch/4`).
      assert {:ok, pid} = Mcp.started(row, ctx)

      assert {:error, reason} = Mcp.call_tool(pid, "search", %{})

      # The proxy's `classified/1`, then `Opus.Host.Children.tool_refusal/2`'s message.
      message = reason |> Sanctum.Refusals.classify() |> Sanctum.Refusals.render()

      assert message =~ "not enough memory is free"
      refute message =~ "holder"
      refute message =~ ~r/\d+(\.\d+)? ?[KMGT]?B\b/
      refute message =~ ~r/others|of yours/i
    end

    test "a terminal program syncs its program with its settings and has no MCP process",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = terminal_row(ctx, "claude")

      owner = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

      assert {:ok, %{epoch: 1, url: url}} = Programs.hold(owner)
      assert url == fake.url

      assert_receive {:control, "sync",
                      %{
                        "programs" => [
                          %{
                            "name" => "program",
                            "home" => "kept",
                            "home_max_bytes" => 2_147_483_648,
                            "env_names" => []
                          }
                        ]
                      }, _fields},
                     2_000

      assert {:error, {:invalid_argument, sentence}} = Mcp.ensure_started(row, ctx)
      assert sentence =~ "is no MCP program: CYFR speaks MCP only to a program whose talk is mcp"
      Programs.release(owner)
      assert_released(row, 1)
    end

    test "a row's hosts go with its sync, and a stored list that does not read syncs nothing",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      listed = terminal_row(ctx, "listed", %{hosts: Jason.encode!(["api.anthropic.com"])})

      owner = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: listed.id,
        epoch: listed.epoch
      }

      assert {:ok, _held} = Programs.hold(owner)

      assert_receive {:control, "sync", %{"programs" => [%{"hosts" => ["api.anthropic.com"]}]},
                      _fields},
                     2_000

      Programs.release(owner)
      assert_released(listed, 1)

      # A list that does not read is never read as no list, which would
      # open the program to every public host.
      broken = terminal_row(ctx, "broken", %{hosts: ~s(["API.example.com"])})

      assert {:error, {:invalid_argument, sentence}} =
               Programs.hold(%{
                 instance: ctx.instance,
                 athanor_id: ctx.athanor_id,
                 server_id: broken.id,
                 epoch: 1
               })

      assert sentence =~ "hosts"
      await_box()
      refute_received {:control, "sync", _sync, _fields}
    end

    test "a program's hosts are defined with it, shown as a list, checked and cleared",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      admin = %{ctx | permissions: MapSet.new([:*])}
      actor = Sanctum.Context.actor(ctx)

      config = fn hosts ->
        %{"home" => "kept", "command" => "npx -y @anthropic-ai/claude-code", "env" => %{}}
        |> then(&if(hosts, do: Map.put(&1, "hosts", hosts), else: &1))
      end

      created =
        Sanctum.TestContext.confirming(admin, fn person ->
          Operations.handle("programs", person, %{
            "action" => "create",
            "name" => "claude",
            "config" =>
              Map.put(
                config.(["api.anthropic.com", "statsig.anthropic.com"]),
                "talk",
                "terminal"
              )
          })
        end)

      # A terminal program has no tools to discover: it answers ready.
      held_answer("create", "ready", created)
      assert {:ok, _} = created

      assert {:ok, row} = Arca.ProgramStorage.get(actor, "claude")
      assert Jason.decode!(row.hosts) == ["api.anthropic.com", "statsig.anthropic.com"]

      assert {:ok, %{config: shown}} =
               Operations.handle("programs", admin, %{"action" => "get", "name" => "claude"})

      assert shown["hosts"] == ["api.anthropic.com", "statsig.anthropic.com"]

      # The refusal begins with the host that is wrong, and with no field's
      # name.
      many = for n <- 1..33, do: "h#{n}.example"

      for {hosts, begins} <- [
            {[], "A program's hosts are a list of 1 to 32"},
            {["a.example", "*.anthropic.com"], ~s("*.anthropic.com" is not an exact)},
            {["https://api.anthropic.com"], ~s("https://api.anthropic.com" is not)},
            {["api.anthropic.com:443"], ~s("api.anthropic.com:443" is not)},
            {["API.anthropic.com"], ~s("API.anthropic.com" is not)},
            {["1.1.1.1"], ~s("1.1.1.1" is not)},
            {["2606:4700::1111"], ~s("2606:4700::1111" is not)},
            {["a.example", nil, "*.anthropic.com"], "nil is not an exact"},
            {List.duplicate("a.example", 3), ~s("a.example" is named more than once)},
            {many, "A program's hosts are a list of 1 to 32"},
            {"api.anthropic.com", "A program's hosts are a list of 1 to 32"}
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Operations.handle("programs", admin, %{
                   "action" => "update",
                   "name" => "claude",
                   "epoch" => row.epoch,
                   "config" => config.(hosts)
                 })

        assert String.starts_with?(sentence, begins), sentence
      end

      # An update that leaves the hosts out keeps them: no missing key
      # widens what the program reaches, and its definition did not move, so
      # nothing is asked.
      kept_hosts =
        Operations.handle("programs", admin, %{
          "action" => "update",
          "name" => "claude",
          "epoch" => row.epoch,
          "config" => config.(nil)
        })

      held_answer("update", "ready", kept_hosts)
      assert {:ok, _} = kept_hosts

      assert {:ok, %{hosts: kept} = row} = Arca.ProgramStorage.get(actor, "claude")
      assert Jason.decode!(kept) == ["api.anthropic.com", "statsig.anthropic.com"]

      # Null is every public host: more than the list, so it is confirmed.
      assert {:ok, _} =
               Sanctum.TestContext.confirming(admin, fn person ->
                 Operations.handle("programs", person, %{
                   "action" => "update",
                   "name" => "claude",
                   "epoch" => row.epoch,
                   "config" => Map.put(config.(nil), "hosts", nil)
                 })
               end)

      assert {:ok, %{hosts: nil}} = Arca.ProgramStorage.get(actor, "claude")
    end

    test "a kept mcp program runs its sessions in its row's own home",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)

      {:ok, row} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "gh",
          talk: "mcp",
          home: "kept",
          command: "gh mcp",
          env: %{"NODE_ENV" => "production"}
        })

      home = Wire.encode_home(ctx.instance, row.id)
      assert {:ok, [%{"name" => "search"}]} = Mcp.ensure_started(row, ctx)
      assert_receive {:session, "open", %{"home_id" => ^home, "mode" => "run"}, _}, 2_000
    end
  end

  describe "definitions, terminals and homes" do
    setup %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      row = terminal_row(ctx, "claude")
      admin = %{ctx | permissions: MapSet.new([:*])}
      {:ok, controller: controller, row: row, admin: admin}
    end

    test "replacing a definition is refused whatever adding the same definition is refused",
         %{ctx: ctx, admin: admin} do
      vault_entry(ctx, %{name: "attached", disclose: false})
      vault_entry(ctx)
      actor = Sanctum.Context.actor(ctx)

      # An update's config: an add's names how CYFR talks to the program too.
      program = fn over -> Map.merge(%{"command" => "npx -y editable", "env" => %{}}, over) end

      with_env = fn env ->
        program.(%{
          "command" => "npx -y editable",
          "env" => env
        })
      end

      assert {:ok, _} =
               Sanctum.TestContext.confirming(admin, fn person ->
                 Operations.handle("programs", person, %{
                   "action" => "create",
                   "name" => "editable",
                   "config" => program.(%{"talk" => "mcp"})
                 })
               end)

      {:ok, before} = Arca.ProgramStorage.get(actor, "editable")

      for config <- [
            with_env.(%{"GITHUB_TOKEN" => "vault:absent"}),
            with_env.(%{"GITHUB_TOKEN" => "vault:attached"}),
            with_env.(%{"MODE" => "a literal where a credential belongs"}),
            program.(%{"home" => "kept", "login_entry_id" => "vlt_01"}),
            program.(%{"backends" => [%{"name" => "a", "command" => "a", "env" => %{}}]}),
            program.(%{"command" => String.duplicate("x", 5_000)}),
            program.(%{"command" => nil}),
            program.(%{"hosts" => ["*.example.com"]}),
            program.(%{"command" => "run vault:gh-token", "env" => %{}}),
            program.(%{"memory_bytes" => 1_073_741_824})
          ] do
        # A create of the same name validates the definition before it
        # meets the row that exists, so the two refusals are comparable.
        assert {:error, {:invalid_argument, added}} =
                 Operations.handle("programs", admin, %{
                   "action" => "create",
                   "name" => "editable",
                   "config" => Map.put(config, "talk", "mcp")
                 })

        assert {:error, {:invalid_argument, ^added}} =
                 Operations.handle("programs", admin, %{
                   "action" => "update",
                   "name" => "editable",
                   "epoch" => before.epoch,
                   "config" => config
                 }),
               "an update took what a create refuses: #{added}"
      end

      assert {:ok, ^before} = Arca.ProgramStorage.get(actor, "editable")

      # No program names a memory bound: one asked for is refused by its
      # name, never dropped and saved without it.
      assert {:error, {:invalid_argument, sentence}} =
               Operations.handle("programs", admin, %{
                 "action" => "create",
                 "name" => "bounded",
                 "config" => program.(%{"talk" => "mcp", "memory_bytes" => 1_073_741_824})
               })

      assert sentence == "config has unknown keys: memory_bytes"
      assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "bounded")
    end

    # A program's definition is the person's confirmed act
    # (`program_definition`): the record shows the whole definition and is
    # bound to it, so it admits that definition and no other.
    test "an add asks once, shows the whole definition and is admitted with its confirmation",
         %{ctx: ctx, admin: admin} do
      vault_entry(ctx, %{name: "personal"})
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)

      args = %{
        "action" => "create",
        "name" => "coder",
        "config" => %{
          "talk" => "terminal",
          "home" => "kept",
          "command" => "npx -y coder",
          "hosts" => ["api.coder.test"],
          "env" => %{"TOKEN" => "vault:personal", "NODE_ENV" => "production"}
        }
      }

      assert {:error, {:confirmation_required, %{id: id}}} =
               Operations.handle("programs", person, args)

      assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "coder")

      assert %{
               "operation" => "programs.create",
               "resource" => "coder",
               "details" => %{
                 "command" => "npx -y coder",
                 "folder" => "a folder of its own on this CYFR, made now",
                 "hosts" => ["api.coder.test"],
                 "home_max_bytes" => "no limit of its own",
                 "environment" => ["NODE_ENV (a literal, not shown)", "TOKEN=vault:personal"]
               }
             } = preview(person, id)

      refute preview(person, id) |> Jason.encode!() =~ "production"
      refute Map.has_key?(preview(person, id), "known")

      Sanctum.TestContext.prove!(person, id)
      confirmed = %{person | confirmation_id: id}
      assert {:ok, %{name: "coder"}} = Operations.handle("programs", confirmed, args)
      assert {:ok, %{talk: "terminal", home: "kept"}} = Arca.ProgramStorage.get(actor, "coder")

      # It was asked once, and is spent.
      assert [_one] = confirmations(person, "programs.create")
    end

    # The one-step rule's first half, decided where the change is: an add
    # is a change CYFR ships only when its arguments are exactly the brain
    # CYFR installs under that name, asked for on its own screen. A byte
    # otherwise, an argument more, or Aqua's turn asking, is shown as every
    # change is.
    test "an add of a brain exactly as CYFR ships it, on its screen, is known; any other is not",
         %{admin: admin} do
      {person, _user} = Sanctum.TestContext.person!(admin)
      person = %{person | via: :screen}
      shipped = Opus.Programs.Definition.brain_config("claude-code")

      known? = fn ctx, args ->
        assert {:error, {:confirmation_required, %{id: id}}} =
                 Operations.handle("programs", ctx, Map.put(args, "action", "create"))

        Map.get(preview(ctx, id), "known", false)
      end

      assert known?.(person, %{"name" => "claude-code", "config" => shipped})

      refute known?.(person, %{
               "name" => "claude-code",
               "config" => %{shipped | "command" => shipped["command"] <> " "}
             })

      refute known?.(person, %{
               "name" => "claude-code",
               "config" => Map.put(shipped, "hosts", ["api.anthropic.com"])
             })

      refute known?.(person, %{"name" => "my-claude", "config" => shipped})
      refute known?.(%{person | via: :assistant}, %{"name" => "claude-code", "config" => shipped})
    end

    test "a confirmation shown for TOKEN=vault:personal refuses a definition carrying " <>
           "TOKEN=vault:work",
         %{ctx: ctx, admin: admin} do
      vault_entry(ctx, %{name: "personal"})
      vault_entry(ctx, %{name: "work"})
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)

      create = fn ctx, entry ->
        Operations.handle("programs", ctx, %{
          "action" => "create",
          "name" => "coder",
          "config" => %{
            "talk" => "terminal",
            "command" => "npx -y coder",
            "env" => %{"TOKEN" => "vault:" <> entry}
          }
        })
      end

      assert {:error, {:confirmation_required, %{id: id}}} = create.(person, "personal")
      Sanctum.TestContext.prove!(person, id)
      confirmed = %{person | confirmation_id: id}

      # The proven record is another definition's: nothing is stored, and
      # a record of its own is opened for it.
      assert {:error, {:confirmation_required, %{id: other}}} = create.(confirmed, "work")
      assert other != id
      assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "coder")

      assert {:ok, _} = create.(confirmed, "personal")
      {:ok, row} = Arca.ProgramStorage.get(actor, "coder")
      assert row.env == %{"TOKEN" => "vault:personal"}

      # An update is bound the same way.
      update = fn ctx, entry ->
        Operations.handle("programs", ctx, %{
          "action" => "update",
          "name" => "coder",
          "epoch" => row.epoch,
          "config" => %{
            "command" => "npx -y coder",
            "env" => %{"TOKEN" => "vault:personal", "OTHER" => "vault:" <> entry}
          }
        })
      end

      assert {:error, {:confirmation_required, %{id: id}}} = update.(person, "personal")
      Sanctum.TestContext.prove!(person, id)
      confirmed = %{person | confirmation_id: id}
      assert {:error, {:confirmation_required, %{id: _another}}} = update.(confirmed, "work")
      assert {:ok, ^row} = Arca.ProgramStorage.get(actor, "coder")
      assert {:ok, %{epoch: 2}} = update.(confirmed, "personal")
    end

    # Every change to what a program's definition holds asks, a narrower
    # one too: there is no change that is only narrowing. A re-save that
    # changes nothing asks nothing.
    # A kept program's folder holds the records of the sessions its
    # driver's harness ran, which only that driver removes.
    test "a kept program keeps its driver once its command names one; what follows the driver " <>
           "changes as any change does",
         %{ctx: ctx, admin: admin, row: row} do
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)

      program = fn command ->
        %{
          "home" => "kept",
          "command" => command,
          "home_max_bytes" => 2_147_483_648,
          "env" => %{}
        }
      end

      update = fn epoch, config ->
        Sanctum.TestContext.confirming(person, fn person ->
          Operations.handle("programs", person, %{
            "action" => "update",
            "name" => "claude",
            "epoch" => epoch,
            "config" => config
          })
        end)
      end

      # The bare harness saved again with its driver.
      assert {:ok, %{epoch: 2}} =
               update.(row.epoch, program.("cyfr-claude-code npx -y @anthropic-ai/claude-code"))

      {:ok, kept} = Arca.ProgramStorage.get(actor, "claude")

      line =
        "Program 'claude' keeps the records of the sessions it ran with cyfr-claude-code, " <>
          "so its command must still start with cyfr-claude-code. Add a new program to run " <>
          "another one."

      for {why, config} <- [
            {"another driver", program.("cyfr-codex npx -y @openai/codex")},
            {"no driver", program.("npx -y @anthropic-ai/claude-code")}
          ] do
        assert update.(2, config) == {:error, {:invalid_argument, line}}, why
        assert Arca.ProgramStorage.get(actor, "claude") == {:ok, kept}, why
      end

      folder =
        "Program 'claude' keeps the records of its sessions in its folder, so its folder " <>
          "stays. Remove the program to remove them."

      scratch =
        "cyfr-claude-code npx -y @anthropic-ai/claude-code"
        |> program.()
        |> Map.put("home", "scratch")
        |> Map.delete("home_max_bytes")

      assert update.(2, scratch) == {:error, {:invalid_argument, folder}}
      assert Arca.ProgramStorage.get(actor, "claude") == {:ok, kept}

      assert {:ok, %{epoch: 3}} =
               update.(2, program.("cyfr-claude-code npx -y @anthropic-ai/claude-code@2.1.330"))
    end

    test "every change to a program's definition asks, and a re-save that changes nothing " <>
           "asks nothing",
         %{ctx: ctx, admin: admin, row: row} do
      vault_entry(ctx, %{name: "personal"})
      vault_entry(ctx, %{name: "work"})
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)

      wide = %{
        "home" => "kept",
        "command" => "npx -y @anthropic-ai/claude-code",
        "hosts" => ["a.example", "b.example"],
        "home_max_bytes" => 2_147_483_648,
        "env" => %{"TOKEN" => "vault:personal", "NODE_ENV" => "production"}
      }

      update = fn ctx, epoch, config ->
        Operations.handle("programs", ctx, %{
          "action" => "update",
          "name" => "claude",
          "epoch" => epoch,
          "config" => config
        })
      end

      assert {:ok, %{epoch: 2}} =
               Sanctum.TestContext.confirming(person, &update.(&1, row.epoch, wide))

      # The same definition, its hosts in another order, is saved again
      # with nothing asked.
      assert {:ok, %{epoch: 3}} =
               update.(person, 2, Map.put(wide, "hosts", ["b.example", "a.example"]))

      assert confirmations(person, "programs.update") |> length() == 1

      for {why, config} <- [
            {"a host removed", Map.put(wide, "hosts", ["a.example"])},
            {"a host added", Map.put(wide, "hosts", ["a.example", "b.example", "c.example"])},
            {"no host list", Map.put(wide, "hosts", nil)},
            {"a smaller disk bound", Map.put(wide, "home_max_bytes", 1_073_741_824)},
            {"a binding removed", Map.put(wide, "env", %{"NODE_ENV" => "production"})},
            {"a binding changed", put_in(wide, ["env", "TOKEN"], "vault:work")},
            {"a literal's value changed", put_in(wide, ["env", "NODE_ENV"], "development")},
            {"a literal removed", Map.put(wide, "env", %{"TOKEN" => "vault:personal"})},
            {"another command", Map.put(wide, "command", "npx -y other")},
            {"a scratch folder",
             wide |> Map.put("home", "scratch") |> Map.delete("home_max_bytes")}
          ] do
        assert {:error, {:confirmation_required, _signal}} = update.(person, 3, config), why
      end

      assert {:ok, %{epoch: 3}} = Arca.ProgramStorage.get(actor, "claude")
    end

    # A literal environment value is part of what a program is: with
    # `sh -c "$DEBUG"`, DEBUG from "printf safe" to "cat .credentials" is
    # another program in the same signed-in folder. The change asks.
    test "a literal environment value changed asks again",
         %{ctx: ctx, admin: admin, row: row} do
      {person, _user} = Sanctum.TestContext.person!(%{admin | origin: :interactive})
      actor = Sanctum.Context.actor(ctx)

      update = fn ctx, epoch, debug ->
        Operations.handle("programs", ctx, %{
          "action" => "update",
          "name" => "claude",
          "epoch" => epoch,
          "config" => %{
            "home" => "kept",
            "command" => ~s(sh -c "$DEBUG"),
            "home_max_bytes" => 2_147_483_648,
            "env" => %{"DEBUG" => debug}
          }
        })
      end

      assert {:ok, %{epoch: 2}} =
               Sanctum.TestContext.confirming(person, &update.(&1, row.epoch, "printf safe"))

      assert {:error, {:confirmation_required, %{id: id}}} =
               update.(person, 2, "cat .credentials")

      assert {:ok, %{epoch: 2}} = Arca.ProgramStorage.get(actor, "claude")

      # What the prompt shows is what happens.
      assert %{
               "operation" => "programs.update",
               "details" => %{"environment" => ["DEBUG (a literal, not shown)"]}
             } = preview(person, id)

      Sanctum.TestContext.prove!(person, id)
      assert {:ok, %{epoch: 3}} = update.(%{person | confirmation_id: id}, 2, "cat .credentials")
    end

    # Enabling and disabling are the stated exception to "a moved digest
    # asks": disabling only stops, and enabling brings back the definition
    # last confirmed, since every change made while disabled was confirmed.
    test "a change made while a program is disabled asks, and enabling it afterwards asks " <>
           "nothing and runs the confirmed definition",
         %{ctx: ctx, admin: admin} do
      vault_entry(ctx)
      mcp_row(ctx, "gh")
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)
      toggle = &Operations.handle("programs", person, %{"action" => &1, "name" => "gh"})

      assert {:ok, %{enabled: false, epoch: 2}} = toggle.("disable")

      update =
        &Operations.handle("programs", &1, %{
          "action" => "update",
          "name" => "gh",
          "epoch" => 2,
          "config" => %{
            "command" => "npx -y @modelcontextprotocol/server-github --read-only",
            "env" => %{"GITHUB_TOKEN" => "vault:gh-token"}
          }
        })

      assert {:error, {:confirmation_required, %{id: id}}} = update.(person)
      Sanctum.TestContext.prove!(person, id)
      # A change to a disabled program saves it off: it answers disabled.
      updated = update.(%{person | confirmation_id: id})
      held_answer("update", "disabled", updated)
      assert {:ok, _} = updated

      turned_on = toggle.("enable")
      held_answer("enable", "changed", turned_on)
      assert {:ok, %{enabled: true, epoch: 4}} = turned_on
      assert [_the_change] = confirmations(person, "programs.update")
      assert confirmations(person, "programs.enable") == []

      {:ok, enabled} = Arca.ProgramStorage.get(actor, "gh")
      assert {:ok, [%{"name" => "search"}]} = Mcp.ensure_started(enabled, ctx)

      assert_receive {:control, "sync",
                      %{
                        "programs" => [
                          %{"command" => "npx -y @modelcontextprotocol/server-github --read-only"}
                        ]
                      }, _fields},
                     2_000
    end

    # An approval is given for one row: another row made under its name
    # since, with the same definition, is not removed on it.
    test "a removal confirmed for one row does not remove another made under its name",
         %{ctx: ctx, admin: admin} do
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)
      first = terminal_row(ctx, "twin", %{home: "scratch", home_max_bytes: nil})
      delete = &Operations.handle("programs", &1, %{"action" => "delete", "name" => "twin"})

      assert {:error, {:confirmation_required, %{id: id}}} = delete.(person)
      Sanctum.TestContext.prove!(person, id)

      # The row is replaced under its name, the same definition.
      {:ok, _} = Arca.ProgramStorage.delete(actor, "twin")
      second = terminal_row(ctx, "twin", %{home: "scratch", home_max_bytes: nil})
      refute second.id == first.id

      assert {:error, {:confirmation_required, %{id: other}}} =
               delete.(%{person | confirmation_id: id})

      refute other == id
      assert {:ok, %{id: standing}} = Arca.ProgramStorage.get(actor, "twin")
      assert standing == second.id
    end

    # Removing a program ends its sessions and retires its folder: the
    # confirmation says so before it is given.
    test "a removal asks, saying its folder goes, bound to the row it removes",
         %{ctx: ctx, admin: admin, row: row} do
      ctx = %{ctx | origin: :interactive}
      {person, _user} = Sanctum.TestContext.person!(%{admin | origin: :interactive})
      actor = Sanctum.Context.actor(ctx)
      delete = &Operations.handle("programs", &1, %{"action" => "delete", "name" => "claude"})

      assert {:error, {:confirmation_required, %{id: id}}} = delete.(person)
      assert {:ok, ^row} = Arca.ProgramStorage.get(actor, "claude")

      assert %{
               "operation" => "programs.delete",
               "resource" => "claude",
               "details" => %{"consequences" => goes} = details
             } = preview(person, id)

      # The person reads what goes and nothing else; the record binds the
      # very row, never shown as an id.
      assert map_size(details) == 1
      assert goes == "its sessions, and its folder with everything kept there"
      refute preview(person, id) |> Jason.encode!() =~ row.id

      {:ok, record} =
        Arca.PendingConfirmations.get(Sanctum.Context.actor(person), Prima.Confirmation.ref(id))

      %{arguments: arguments} = Operations.removal_change("claude", row)
      {:ok, bound} = Sanctum.Consent.Authz.args_digest(person.instance, arguments)
      assert record.args_digest == bound
      assert {arguments["row"], arguments["epoch"]} == {row.id, row.epoch}

      Sanctum.TestContext.prove!(person, id)
      assert {:ok, %{deleted: "claude"}} = delete.(%{person | confirmation_id: id})
    end

    # A removal names what goes, not the definition over again, so no
    # program is too large to remove: the largest that can be added, and
    # one an earlier CYFR added past what is asked today.
    test "a program of any size is removed", %{ctx: ctx, admin: admin} do
      {person, _user} = Sanctum.TestContext.person!(admin)

      config = fn last ->
        patterns = for(n <- 1..21, do: String.pad_trailing("tool_#{n}_", 950, "x")) ++ [last]
        %{"talk" => "mcp", "command" => "npx -y big", "tool_patterns" => patterns}
      end

      add =
        &Operations.handle("programs", person, %{
          "action" => "create",
          "name" => "big",
          "config" => config.(&1)
        })

      assert {:error, {:confirmation_required, %{id: id}}} = add.("x")
      size = fn preview -> byte_size(Prima.Identity.Encoding.jcs!(preview)) end
      room = Prima.Confirmation.Preview.max_bytes() - size.(preview(person, id))
      assert {:error, {:confirmation_required, _largest}} = add.(String.duplicate("x", 1 + room))

      assert {:error, %Prima.Refusal{reason: {:too_long, "tool_patterns"}}} =
               add.(String.duplicate("x", 2 + room))

      for {name, last} <- [
            {"largest", String.duplicate("x", 1 + room)},
            {"earlier", String.duplicate("x", 1_024)}
          ] do
        {:ok, row} =
          Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
            cap: 0,
            name: name,
            talk: "mcp",
            command: "npx -y big",
            env:
              Map.new(
                1..if(name == "earlier", do: 60, else: 0)//1,
                &{"SETTING_#{&1}", "vault:gh"}
              ),
            tool_patterns: config.(last)["tool_patterns"],
            timeout_ms: 5_000
          })

        delete = &Operations.handle("programs", &1, %{"action" => "delete", "name" => name})
        assert {:ok, %{deleted: ^name, id: id}} = Sanctum.TestContext.confirming(person, delete)
        assert id == row.id
      end
    end

    # A change's confirmation says which parts it moves: two changes that
    # are not alike never read alike, but for a literal's value, which is
    # bound and never shown. A timeout moved alone moves no definition, so
    # it asks nothing.
    test "a change says what it changes, the timeout and the command line's reach among it",
         %{ctx: ctx, admin: admin} do
      vault_entry(ctx)
      row = mcp_row(ctx, "gh")
      {person, _user} = Sanctum.TestContext.person!(admin)
      server = "npx -y @modelcontextprotocol/server-github"

      asked = fn config ->
        standing = %{"command" => server, "env" => row.env, "timeout_ms" => 5_000}

        assert {:error, {:confirmation_required, %{id: id}}} =
                 Operations.handle("programs", person, %{
                   "action" => "update",
                   "name" => "gh",
                   "epoch" => row.epoch,
                   "config" => Map.merge(standing, config)
                 })

        preview(person, id)["details"]
      end

      read_only = %{"command" => server <> " --read-only"}
      command = asked.(read_only)
      assert command["changes"] == ["Command"]
      refute Map.has_key?(command, "timeout")
      refute Map.has_key?(command, "console")

      slower = asked.(Map.merge(read_only, %{"timeout_ms" => 9_000, "console" => true}))

      assert slower["changes"] ==
               ["Command", "Timeout", "Its tools may be called from the command line"]

      assert {slower["timeout"], slower["console"]} == {"9000 ms", "yes"}

      assert %{"changes" => ["Settings it is given"], "environment" => "none"} =
               asked.(%{"env" => %{}})

      literal = &asked.(%{"env" => Map.put(row.env, "NODE_ENV", &1)})
      assert literal.("production") == literal.("test")
      assert literal.("test")["changes"] == ["Settings it is given"]
      refute inspect(literal.("production")) =~ "production"

      assert {:ok, _saved} =
               Operations.handle("programs", person, %{
                 "action" => "update",
                 "name" => "gh",
                 "epoch" => row.epoch,
                 "config" => %{"command" => server, "env" => row.env, "timeout_ms" => 9_000}
               })
    end

    # A row whose stored hosts do not read has no record, so it cannot be
    # shown as it would be saved; an update with hosts that read, confirmed
    # as the command line confirms it, makes it whole again, and a removal,
    # which shows what goes, is asked either way.
    test "a row whose stored hosts do not read is saved again by an update, or removed as it is",
         %{ctx: ctx, admin: admin} do
      {person, _user} = Sanctum.TestContext.person!(admin)
      actor = Sanctum.Context.actor(ctx)
      broken = terminal_row(ctx, "broken", %{hosts: "not a list"})
      delete = &Operations.handle("programs", &1, %{"action" => "delete", "name" => "broken"})

      assert {:error, _unread} = Sanctum.ToolServerDigest.recorded(broken)
      assert {:error, {:confirmation_required, _asked}} = delete.(person)
      assert {:ok, ^broken} = Arca.ProgramStorage.get(actor, "broken")

      update =
        &Operations.handle("programs", &1, %{
          "action" => "update",
          "name" => "broken",
          "epoch" => broken.epoch,
          "config" => %{
            "home" => "kept",
            "command" => "npx -y @anthropic-ai/claude-code",
            "home_max_bytes" => 2_147_483_648,
            "hosts" => ["api.anthropic.com"],
            "env" => %{}
          }
        })

      assert {:error, {:confirmation_required, %{id: id}}} = update.(person)

      assert %{
               "operation" => "programs.update",
               "details" => %{"hosts" => ["api.anthropic.com"]}
             } =
               preview(person, id)

      Sanctum.TestContext.prove!(person, id)
      assert {:ok, _saved} = update.(%{person | confirmation_id: id})

      assert {:ok, saved} = Arca.ProgramStorage.get(actor, "broken")
      assert {saved.id, saved.hosts} == {broken.id, ~s(["api.anthropic.com"])}
      assert {:ok, _record} = Sanctum.ToolServerDigest.recorded(saved)

      assert {:ok, %{deleted: "broken"}} = Sanctum.TestContext.confirming(person, delete)
      assert {:error, :not_found} = Arca.ProgramStorage.get(actor, "broken")
    end

    test "a terminal after a backends restart opens its session under the new boot",
         %{fake: fake, row: row, admin: admin} do
      # A live owner answers the terminal's hold at once, with the grant of
      # the boot it was synced under.
      holder = box_holder(row)
      assert {:ok, %{session: _}} = box_open(holder, "k")
      Scripted.restart(fake, "bb_second")

      assert {:ok, %{session: _session}} =
               Operations.handle("programs", admin, %{"action" => "open", "name" => "claude"})

      assert_receive {:session, "open", %{"mode" => "terminal"}, %{boot: "bb_second"}}, 3_000
    end

    test "reset_home empties the row's kept home through the box",
         %{admin: admin, row: row} do
      assert {:ok, %{reset: "claude"}} =
               Operations.handle("programs", admin, %{
                 "action" => "reset_home",
                 "name" => "claude"
               })

      home = Wire.encode_home(admin.instance, row.id)

      assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^home, "athanor" => _},
                      _},
                     2_000

      assert {:error, {:not_found, "Program", "nobody"}} =
               Operations.handle("programs", admin, %{
                 "action" => "reset_home",
                 "name" => "nobody"
               })
    end

    # A brain that is a program names its row by name, with no consent
    # edge to it: the threads its sessions lived in are the ones that store
    # the row's id with their session, whatever the member's name answers
    # now. Another thread of the same member, whose session is stored with
    # another row, keeps it.
    test "a reset forgets the brain session of every thread that stores the row with it",
         %{ctx: ctx, row: row} do
      root = Path.join(System.tmp_dir!(), "programs_coder_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, root})
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, Aqua.Files.Path.soul_file(), "---\n---\n\nsoul\n")

      :ok =
        Arca.put(
          actor,
          Aqua.Files.Path.crew_file("coder"),
          "---\nprogram: #{row.name}\nmodel: opus\n---\n"
        )

      {:ok, _} = Aqua.Files.Index.sync(ctx)
      {:ok, room} = Arca.Test.Days.thread(actor)
      {:ok, later} = Arca.Test.Days.thread(actor)
      {:ok, coder} = Arca.ThreadStorage.crew_thread(actor, room.id, "coder")
      {:ok, moved} = Arca.ThreadStorage.crew_thread(actor, later.id, "coder")
      {:ok, other} = Arca.ThreadStorage.crew_thread(actor, room.id, "elsewhere")
      keep_session!(coder, "claude-session-1", row.id)
      keep_session!(moved, "claude-session-2", "mcp_another")
      keep_session!(other, "other-session-1")

      assert :ok = Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset)

      assert {:ok, %{brain_session: nil, brain_generation: 1}} =
               Arca.ThreadStorage.get(actor, coder.id)

      assert {:ok, %{brain_session: "claude-session-2", brain_generation: 0}} =
               Arca.ThreadStorage.get(actor, moved.id)

      assert {:ok, %{brain_session: "other-session-1", brain_generation: 0}} =
               Arca.ThreadStorage.get(actor, other.id)
    end

    # The folder took each copy that lay in it, so no program is asked to
    # remove one, and a thread's delete names none.
    test "a reset settles the removals of the folder it emptied, and no other's",
         %{ctx: ctx, fake: fake, row: row} do
      actor = Sanctum.Context.actor(ctx)
      consumer = Opus.Brain.Cleanup.consumer()
      {:ok, held} = Arca.Test.Days.thread(actor)
      {:ok, let_go} = Arca.Test.Days.thread(actor)
      keep_session!(held, "session-held", row.id)

      owed =
        for {row_id, generation, outcome} <- [
              {row.id, 3, nil},
              {row.id, 4, "refused"},
              {row.id, 5, "applied"},
              {"mcp_another", 6, "refused"}
            ] do
          record =
            Prima.OutboxRecord.brain_forget(%{
              athanor_id: ctx.athanor_id,
              thread_id: let_go.id,
              row_id: row_id,
              session: "session-#{generation}",
              generation: generation
            })

          source = Prima.OutboxRecord.source(record)

          {:ok, _} =
            Arca.Repo.transaction(fn ->
              :ok = Arca.Outbox.put!(actor, record)

              if outcome,
                do:
                  Arca.ConsumerReceipts.put!(
                    actor,
                    Map.merge(source, %{consumer: consumer, outcome: outcome})
                  )
            end)

          source
        end

      outcomes = fn ->
        for source <- owed, do: Arca.ConsumerReceipts.outcome(actor, consumer, source)
      end

      # A reset the box refused took nothing.
      before = outcomes.()
      Scripted.refuse_once(fake, "home", "unavailable")
      assert {:error, _refused} = Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset)
      assert outcomes.() == before

      # The refused reset let the thread's session go, its removal owed.
      assert {:ok, [_ | _]} = Opus.Brain.Cleanup.owed(ctx.instance, ctx.athanor_id, [row.id])
      keep_session!(held, "session-again", row.id)
      assert :ok = Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset)

      assert outcomes.() == [
               {:ok, "superseded"},
               {:ok, "superseded"},
               {:ok, "applied"},
               {:ok, "refused"}
             ]

      assert {:ok, []} = Opus.Brain.Cleanup.owed(ctx.instance, ctx.athanor_id, [row.id])
      assert {:ok, %{programs: []}} = Arca.ThreadStorage.deletion(actor, held.id)
    end

    # What is known of a program went with its folder: a reset the box
    # acknowledged forgets it at every epoch of the row, and a reset the
    # box refused forgets nothing.
    test "a reset forgets what is known of the row's program, at every epoch",
         %{ctx: ctx, fake: fake, row: row} do
      actor = Sanctum.Context.actor(ctx)

      listing = %{
        models: [%{id: "opus", name: "Opus", efforts: []}],
        access: [],
        default: "opus"
      }

      nothing = Opus.Brain.nothing_known()

      standing =
        nothing
        |> Map.take(~w(program version account plan connections offers unanswered)a)
        |> Map.merge(%{program: :available, version: "2.1.337", account: :signed_in, offers: []})

      known = %{
        standing: standing,
        listing: listing,
        install: %{at: ~U[2026-12-09 09:00:00Z], reason: "Claude Code's installer failed."}
      }

      all =
        Map.merge(%{nothing | unsaid: false}, Map.merge(Map.delete(known, :standing), standing))

      places = [{row.id, row.epoch}, {row.id, row.epoch + 1}, {"mcp_another", row.epoch}]

      keys =
        for {row_id, epoch} <- places,
            {what, _value} <- known,
            do: Arca.Cache.Keys.brain_known(actor, row_id, epoch, what)

      on_exit(fn -> Enum.each(keys, &Arca.Cache.invalidate/1) end)

      for {row_id, epoch} <- places, {what, value} <- known do
        :ok = Arca.Cache.put(Arca.Cache.Keys.brain_known(actor, row_id, epoch, what), value)
      end

      Scripted.refuse_once(fake, "home", "unavailable")
      assert {:error, _refused} = Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset)

      # What is known names the row and epoch it is of.
      at = fn known, id, epoch -> %{known | shown: {id, epoch}} end
      assert Opus.Brain.known(ctx, row.id, row.epoch) == at.(all, row.id, row.epoch)

      assert :ok = Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset)

      assert Opus.Brain.known(ctx, row.id, row.epoch) == at.(nothing, row.id, row.epoch)
      assert Opus.Brain.known(ctx, row.id, row.epoch + 1) == at.(nothing, row.id, row.epoch + 1)

      assert Opus.Brain.known(ctx, "mcp_another", row.epoch) == at.(all, "mcp_another", row.epoch)
    end

    test "a retire that does not land is sent again on every tick until it does",
         %{ctx: ctx, fake: fake, controller: controller} do
      Scripted.refuse_once(fake, "home", "unavailable")

      assert {:error, :backends_unavailable} =
               Programs.home(ctx.instance, ctx.athanor_id, "vlt_gone", :retire)

      assert_receive {:control, "home", %{"op" => "retire"}, _fields}, 2_000
      assert %{homes: homes} = await_idle(controller)
      gone = Wire.encode_home(ctx.instance, "vlt_gone")
      assert %{op: :retire} = homes[{Wire.encode(ctx.instance, ctx.athanor_id), gone}]

      tick(controller)
      assert_receive {:control, "home", %{"op" => "retire", "home_id" => ^gone}, _}, 2_000
      assert %{homes: homes} = await_idle(controller)
      assert homes == %{}
    end
  end

  # The session's close reaches the service, and only then its owner's
  # release: whichever of the two came first is the one received first.
  defp assert_closed_then_released(row, session, wait \\ 3_000) do
    first =
      receive do
        {:session, "close", %{"session" => ^session}, _fields} -> :close
        {:control, "release", _message, _fields} -> :release
      after
        wait -> flunk("neither the session's close nor its owner's release arrived")
      end

    assert first == :close, "the owner's release outran the session's close"
    assert_released(row, 1)
  end

  # A holder of its own, as `Opus.Brain` and a terminal are: it holds the
  # row's owner, opens and closes its keys' sessions through the box
  # (`Opus.Programs.box_open/4`, `box_close/3`) and tells the test what the
  # box answered and anything else it heard. Its way out closes what it
  # opened, then releases the owner, as theirs does.
  defp box_holder(row) do
    test = self()

    owner = %{
      instance: SuiteBoot.instance(),
      athanor_id: row.athanor_id,
      server_id: row.id,
      epoch: row.epoch
    }

    holder =
      spawn(fn ->
        # It ends with its test, so the box runs no owner of it after.
        Process.monitor(test)
        {:ok, grant} = Programs.hold(owner)
        send(test, {:holding, self()})
        holding(test, %{owner: owner, grant: grant}, %{})
      end)

    assert_receive {:holding, ^holder}, 3_000
    holder
  end

  # A holder, by key: the lifetime it last opened there, and whether it
  # has still to close it as it stops.
  defp holding(test, held, named) do
    receive do
      {:open, key, deadline} ->
        lifetime = lifetime(held, key)
        send(test, {:opened, self(), key, opened_by(self(), lifetime, deadline)})
        holding(test, held, Map.put(named, key, {lifetime, :open}))

      # As a terminal opens: by a courier, so the holder can close meanwhile.
      {:open_beside, key, deadline} ->
        holder = self()
        lifetime = lifetime(held, key)

        spawn(fn ->
          send(test, {:opened, holder, key, opened_by(holder, lifetime, deadline)})
        end)

        holding(test, held, Map.put(named, key, {lifetime, :open}))

      {:ask_again, key} ->
        {lifetime, _open} = Map.fetch!(named, key)
        send(test, {:opened, self(), key, opened_by(self(), lifetime, soon())})
        holding(test, held, named)

      {:named, key} ->
        {lifetime, _open} = Map.fetch!(named, key)
        send(test, {:lifetime, self(), key, lifetime})
        holding(test, held, named)

      # A key it never opened is closed as a lifetime of its own.
      {:close, key} ->
        {lifetime, _open} =
          Map.get_lazy(named, key, fn -> {lifetime(held, key), :open} end)

        send(test, {:closed, self(), key, Programs.box_close(lifetime)})
        holding(test, held, Map.put(named, key, {lifetime, :closed}))

      :release ->
        Programs.release(held.owner)

      :stop ->
        for {_key, {lifetime, :open}} <- named, do: Programs.box_close(lifetime)
        Programs.release(held.owner)

      {:DOWN, _monitor, :process, ^test, _reason} ->
        :ok

      heard ->
        send(test, {:heard, self(), heard})
        holding(test, held, named)
    end
  end

  defp lifetime(%{owner: owner, grant: grant}, key) do
    named = %{
      program: Opus.Programs.Definition.program_name(),
      home_id: owner.server_id,
      key: key,
      mode: :run
    }

    Programs.lifetime(grant, named)
  end

  defp opened_by(holder, lifetime, deadline) do
    params = %{argv: Opus.Programs.Words.new([])}
    Programs.box_open(lifetime, holder, params, deadline)
  end

  # The holder's lifetime of `key`, as it would name it.
  defp lifetime_of(holder, key) do
    send(holder, {:named, key})
    assert_receive {:lifetime, ^holder, ^key, lifetime}, 2_000
    lifetime
  end

  # The box killed, and the one its supervisor started in its place.
  defp replaced_box!(controller) do
    Process.exit(controller, :kill)

    eventually(
      fn -> GenServer.whereis(Programs.via("local")) not in [nil, controller] end,
      "a box in the killed one's place"
    )

    GenServer.whereis(Programs.via("local"))
  end

  # The holder's open of `key`, awaited.
  defp box_open(holder, key, deadline \\ soon()) do
    send(holder, {:open, key, deadline})
    assert_receive {:opened, ^holder, ^key, answer}, 5_000
    answer
  end

  describe "a holder's sessions" do
    setup %{ctx: ctx} do
      row = terminal_row(ctx, "claude")
      {:ok, row: row, home: Wire.encode_home(ctx.instance, row.id)}
    end

    test "a second open of the same lifetime answers its session, and one that ended starts again as another",
         %{fake: fake, row: row, home: home} do
      start_controller(fake)
      holder = box_holder(row)

      assert {:ok, %{session: first, resumed: false}} = box_open(holder, "k1")

      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^home, "key" => "k1"}, _},
                     2_000

      send(holder, {:ask_again, "k1"})
      assert_receive {:opened, ^holder, "k1", {:ok, %{session: ^first, resumed: true}}}, 3_000

      Scripted.end_sessions(fake, row.id)
      send(holder, {:ask_again, "k1"})
      assert_receive {:opened, ^holder, "k1", {:error, {:refused, :lifetime_over, _boot}}}, 3_000
      assert {:ok, %{session: second, resumed: false}} = box_open(holder, "k1")
      refute second == first
    end

    test "a close answered while its open is still on the way leaves that open nothing to start",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      Scripted.hold(fake, "open")
      send(holder, {:open_beside, "k", soon()})
      assert_receive {:held, "open", arriving}, 2_000

      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", answer}, 3_000
      send(arriving, :go)
      assert_receive {:opened, ^holder, "k", {:error, _over}}, 3_000
      assert answer == :ok
      assert Scripted.sessions(fake, row.id) == %{}
    end

    test "a second holder of a key is never given the first's process, and the first's close ends nothing of it",
         %{fake: fake, row: row} do
      start_controller(fake)
      first = box_holder(row)
      second = box_holder(row)
      assert {:ok, %{session: earlier}} = box_open(first, "k")

      send(second, {:open_beside, "k", soon()})
      refute_receive {:opened, ^second, "k", _answer}, 300
      Scripted.end_sessions(fake, row.id)
      assert_receive {:opened, ^second, "k", {:ok, %{session: later, resumed: false}}}, 3_000
      assert later != earlier

      send(first, {:close, "k"})
      assert_receive {:closed, ^first, "k", :ok}, 3_000
      assert %{^later => %{running: true}} = Scripted.sessions(fake, row.id)
    end

    test "a slot lost before dispatch sends no open", %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      flush_sessions()
      Arca.ControlPlane.record(SuiteBoot.instance(), :lost)

      assert box_open(holder, "k") == {:error, :control_plane_lost}
      await_box()
      refute_received {:session, "open", _wire, _fields}
      Arca.ControlPlane.record(SuiteBoot.instance(), :unclaimed)
    end

    test "a slot lost before handover gives no session, and its lifetime is closed once the slot is back",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      Scripted.hold(fake, "opened")
      send(holder, {:open, "k", soon()})
      assert_receive {:held, "opened", answering}, 2_000

      Arca.ControlPlane.record(SuiteBoot.instance(), :lost)
      send(answering, :go)
      assert_receive {:opened, ^holder, "k", answer}, 3_000
      assert answer == {:error, :control_plane_lost}

      Arca.ControlPlane.record(SuiteBoot.instance(), :unclaimed)
      tick(controller)

      eventually(
        fn -> not Enum.any?(Scripted.sessions(fake, row.id), fn {_id, s} -> s.running end) end,
        "the session nobody was given to be closed"
      )
    end

    test "a holder that ends on its own closes its sessions before its owner is released",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: session}} = box_open(holder, "k")

      send(holder, :stop)
      assert_closed_then_released(row, session)
    end

    test "a holder killed has its session closed by the box, its row's other holder untouched",
         %{fake: fake, row: row} do
      start_controller(fake)
      killed = box_holder(row)
      kept = box_holder(row)
      assert {:ok, %{session: first}} = box_open(killed, "a")
      assert {:ok, %{session: second}} = box_open(kept, "b")
      flush_sessions()

      # Killed, it closes nothing itself: the box closes its program, and
      # keeps the owner for the other.
      Process.exit(killed, :kill)
      assert_receive {:session, "close", %{"session" => ^first}, _}, 2_000
      await_box()
      refute_received {:control, "release", _message, _fields}
      assert %{^second => %{running: true}} = Scripted.sessions(fake, row.id)
    end

    test "a holder killed before it hears the box's answer leaves the box its session to close",
         %{fake: fake, row: row} do
      start_controller(fake)
      kept = box_holder(row)
      assert {:ok, %{session: sibling}} = box_open(kept, "b")
      killed = box_holder(row)
      flush_sessions()
      Scripted.hold(fake, "opened")

      # The backend's session stands; its answer is on its way when the
      # holder that asked is killed.
      send(killed, {:open, "a", soon()})
      assert_receive {:held, "opened", answer}, 2_000
      Process.exit(killed, :kill)
      send(answer, :go)

      assert_receive {:session, "close", %{"session" => closed}, _}, 3_000
      refute closed == sibling
      await_box()
      refute_received {:control, "release", _message, _fields}
      assert %{^sibling => %{running: true}} = Scripted.sessions(fake, row.id)
    end

    # A close the box owes for an open whose holder died needs no owner:
    # the service confirms it by the opening grant's proof once the owner
    # it named is gone.
    test "a late close settles after its backend owner expires", %{fake: fake, row: row} do
      controller = start_controller(fake, lease_ms: 500)
      kept = box_holder(row)
      assert {:ok, %{session: _sibling}} = box_open(kept, "b")
      killed = box_holder(row)
      Scripted.hold(fake, "opened")

      send(killed, {:open, "a", soon()})
      assert_receive {:held, "opened", answer}, 2_000
      Process.exit(killed, :kill)

      eventually(
        fn ->
          Agent.get(fake.agent, fn st ->
            Enum.any?(st.leases, fn {_key, until} ->
              until <= System.monotonic_time(:millisecond)
            end)
          end)
        end,
        "the backend owner's lease to expire"
      )

      send(answer, :go)

      eventually(
        fn ->
          state = :sys.get_state(controller)

          state.opens == %{} and
            Enum.all?(state.closing, fn {_id, record} -> not record.inflight end)
        end,
        "the late open and its first close to settle"
      )

      for _ <- 1..3, do: tick(controller)

      eventually(
        fn -> :sys.get_state(controller).closing == %{} end,
        "the late close to be confirmed by its proof"
      )
    end

    test "a close refused once is owed by the box past its holder's release, and lands on the sweep",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      kept = box_holder(row)
      assert {:ok, %{session: _sibling}} = box_open(kept, "b")
      closing = box_holder(row)
      assert {:ok, %{session: session}} = box_open(closing, "a")
      flush_sessions()
      Scripted.refuse_once(fake, "close", "unavailable")

      # The holder closes and releases; the box's close is refused.
      send(closing, {:close, "a"})
      assert_receive {:session, "close", %{"session" => ^session}, _}, 2_000
      assert_receive {:closed, ^closing, "a", {:error, :unanswered}}, 3_000
      gone = Process.monitor(closing)
      send(closing, :stop)
      assert_receive {:DOWN, ^gone, :process, ^closing, _reason}, 3_000
      await_box()
      refute_received {:control, "release", _message, _fields}

      # The sweep sends it again, and the program ends.
      tick(controller)
      assert_receive {:session, "close", %{"session" => ^session}, _}, 2_000
      assert %{^session => %{running: false}} = Scripted.sessions(fake, row.id)
    end

    test "a close whose answer was lost is sent again whether or not its CYFR acts, and confirmed by the opening grant",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: session}} = box_open(holder, "k")
      assert_receive {:session, "open", _wire, %{generation: 1, epoch: 1}}, 2_000

      Scripted.set(fake, :lose_close, true)
      send(holder, {:close, "k"})
      assert_receive {:session, "close", %{"session" => ^session}, _fields}, 2_000
      assert_receive {:closed, ^holder, "k", {:error, :unanswered}}, 3_000
      flush_sessions()

      # Its CYFR's lease lost and the service of a later lifetime: a close
      # is the machine's to send, and the retry is the opening grant's, at
      # the current boot.
      Arca.ControlPlane.record(SuiteBoot.instance(), :lost)
      Scripted.set(fake, :boot, "bb_second")
      Scripted.set(fake, :hwm, {0, 0})

      for _ <- 1..2, do: tick(controller)

      assert_receive {:session, "close", %{"session" => ^session},
                      %{generation: 1, epoch: 1, boot: "bb_second"}},
                     3_000

      eventually(fn -> :sys.get_state(controller).closing == %{} end, "the close to be confirmed")
    end

    # Until the service is greeted the box speaks to no boot: a close asked
    # then is answered at once, sends nothing and stays owed, and is sent
    # under the boot the greeting names.
    test "a close asked before the service is greeted is answered unanswered at once, and sent once it is",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: session}} = box_open(holder, "k")
      flush_sessions()

      # The service of a later lifetime, its greeting held.
      Scripted.set(fake, :boot, "bb_second")
      Scripted.set(fake, :hwm, {0, 0})
      Scripted.hold(fake, "hello")
      send(controller, :tick)
      assert_receive {:held, "hello", hello}, 3_000
      assert :sys.get_state(controller).boot == nil

      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", {:error, :unanswered}}, 1_000
      refute_received {:session, "close", _wire, _fields}
      assert map_size(:sys.get_state(controller).closing) == 1

      send(hello, :go)

      assert_receive {:session, "close", %{"session" => ^session}, %{boot: "bb_second"}},
                     3_000

      eventually(fn -> :sys.get_state(controller).closing == %{} end, "the close to be confirmed")
    end

    # Its CYFR's lease lost, the owner is released at the service, and a
    # close of the session it held is still sent and confirmed.
    test "a CYFR whose lease is lost has its owner released, and a close of its session is sent and confirmed",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: session}} = box_open(holder, "k")
      flush_sessions()

      Arca.ControlPlane.record(SuiteBoot.instance(), :lost)
      tick(controller)
      assert_released(row, 1)

      send(holder, {:close, "k"})
      assert_receive {:session, "close", %{"session" => ^session}, _fields}, 2_000
      assert_receive {:closed, ^holder, "k", :ok}, 3_000
      assert %{^session => %{running: false}} = Scripted.sessions(fake, row.id)
      assert :sys.get_state(controller).closing == %{}
    end

    test "a second close of a lifetime waits on the first, whoever asks, its dead holder's successor too",
         %{fake: fake, row: row} do
      start_controller(fake)
      _kept = box_holder(row)
      dying = box_holder(row)
      assert {:ok, %{session: session}} = box_open(dying, "k")
      lifetime = lifetime_of(dying, "k")
      flush_sessions()
      Scripted.hold(fake, "close")

      Process.exit(dying, :kill)
      assert_receive {:held, "close", service}, 2_000
      left = Task.async(fn -> Programs.box_close(lifetime) end)
      beside = Task.async(fn -> Programs.box_close(lifetime) end)

      assert Task.yield(left, 200) == nil
      assert Task.yield(beside, 0) == nil
      send(service, :go)

      assert Task.await(left) == :ok
      assert Task.await(beside) == :ok
      assert_receive {:session, "close", %{"session" => ^session}, _fields}, 1_000
      refute_received {:session, "close", _wire, _fields}
    end

    test "a holder that releases without closing leaves its session a close owed, its row's other holder untouched",
         %{fake: fake, row: row} do
      start_controller(fake)
      kept = box_holder(row)
      leaving = box_holder(row)
      assert {:ok, %{session: sibling}} = box_open(kept, "b")
      assert {:ok, %{session: left}} = box_open(leaving, "a")
      flush_sessions()

      send(leaving, :release)
      assert_receive {:session, "close", %{"session" => ^left}, _fields}, 2_000
      await_box()
      refute_received {:session, "close", %{"session" => ^sibling}, _fields}
    end

    test "a close of a holder's own lifetime ends nothing of another holder's of the same key",
         %{fake: fake, row: row} do
      start_controller(fake)
      a = box_holder(row)
      b = box_holder(row)
      assert {:ok, %{session: session}} = box_open(a, "k")

      send(b, {:close, "k"})
      assert_receive {:closed, ^b, "k", :ok}, 2_000
      assert %{^session => %{running: true}} = Scripted.sessions(fake, row.id)
    end

    test "an open whose worker was lost after dispatch has its lifetime closed, and the key starts afresh",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      Scripted.hold(fake, "opened")

      {:monitors, before} = Process.info(controller, :monitors)
      send(holder, {:open_beside, "k", soon()})
      assert_receive {:held, "opened", service}, 2_000
      {:monitors, now} = Process.info(controller, :monitors)
      assert [{:process, worker}] = now -- before

      Process.exit(worker, :kill)
      assert_receive {:opened, ^holder, "k", {:error, _lost}}, 2_000
      send(service, :go)

      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", :ok}, 3_000
      assert [{session, %{running: false}}] = Map.to_list(Scripted.sessions(fake, row.id))

      assert {:ok, %{session: next, resumed: false}} = box_open(holder, "k")
      assert next != session
    end

    test "each lifetime a dead holder left waits for its own release, the newest confirmed first",
         %{fake: fake, row: row} do
      start_controller(fake)
      _kept = box_holder(row)
      dying = box_holder(row)
      assert {:ok, _} = box_open(dying, "a")
      assert {:ok, _} = box_open(dying, "b")
      {a, b} = {lifetime_of(dying, "a"), lifetime_of(dying, "b")}
      flush_sessions()

      Scripted.hold(fake, "close", 50_000)
      send(dying, {:close, "a"})
      assert_receive {:held, "close", first}, 2_000
      on_exit(fn -> send(first, :go) end)

      Scripted.hold(fake, "close", 40_000)
      Process.exit(dying, :kill)
      assert_receive {:held, "close", second}, 2_000
      on_exit(fn -> send(second, :go) end)

      closing =
        {Task.async(fn -> Programs.box_close(a) end), Task.async(fn -> Programs.box_close(b) end)}

      assert Task.yield(elem(closing, 0), 100) == nil
      send(second, :go)
      assert Task.await(elem(closing, 1)) == :ok
      assert Task.yield(elem(closing, 0), 300) == nil, "one release answered for both"
      send(first, :go)
      assert Task.await(elem(closing, 0)) == :ok
    end

    test "a replacement box waits on what a dead holder left, as the box before it would",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      dying = box_holder(row)
      assert {:ok, %{session: session}} = box_open(dying, "k")
      lifetime = lifetime_of(dying, "k")
      flush_sessions()

      Scripted.hold(fake, "close", 50_000)
      Process.exit(dying, :kill)
      assert_receive {:held, "close", first}, 2_000
      on_exit(fn -> send(first, :go) end)

      Scripted.hold(fake, "close", 40_000)
      replacement = replaced_box!(controller)

      eventually(
        fn -> :sys.get_state(replacement).boot end,
        "the replacement to greet the service"
      )

      left = Task.async(fn -> Programs.box_close(lifetime) end)
      assert Task.yield(left, 500) == nil, "a close was answered from an empty record"
      assert_receive {:held, "close", second}, 3_000
      send(second, :go)
      assert Task.await(left) == :ok
      assert %{^session => %{running: false}} = Scripted.sessions(fake, row.id)
    end

    test "an open of a lifetime of a boot the box knows is over is refused stale_boot and never sent",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      Scripted.restart(fake, "bb_second")
      tick(controller)
      assert_receive {:heard, ^holder, {Opus.Programs, :owner, %{boot: "bb_second"}}}, 3_000
      flush_sessions()

      # The holder mints under the grant it was first given, the last boot's.
      send(holder, {:open, "k", soon()})

      assert_receive {:opened, ^holder, "k", {:error, {:refused, :stale_boot, "bb_second"}}},
                     3_000

      await_box()
      refute_received {:session, "open", _wire, _fields}
    end

    test "a confirmed close is answered at once and sent once, whoever asks again",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      assert {:ok, _opened} = box_open(holder, "k")
      lifetime = lifetime_of(holder, "k")
      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", :ok}, 3_000
      flush_sessions()

      # A second send would wait here past every wait below.
      Scripted.hold(fake, "close", 30_000)
      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", :ok}, 1_000
      assert Task.await(Task.async(fn -> Programs.box_close(lifetime) end), 1_000) == :ok

      send(holder, {:ask_again, "k"})

      assert_receive {:opened, ^holder, "k", {:error, {:refused, :lifetime_over, nil}}}, 1_000
      refute_received {:session, _type, _wire, _fields}
    end

    test "a confirmed close is remembered no longer than its holder runs",
         %{fake: fake, row: row} do
      controller = start_controller(fake)
      _kept = box_holder(row)
      holder = box_holder(row)
      assert {:ok, _opened} = box_open(holder, "k")
      lifetime = lifetime_of(holder, "k")
      send(holder, {:close, "k"})
      assert_receive {:closed, ^holder, "k", :ok}, 3_000
      assert Map.keys(:sys.get_state(controller).closed) == [lifetime]
      flush_sessions()

      Process.exit(holder, :kill)
      eventually(fn -> :sys.get_state(controller).closed == %{} end, "the close to be forgotten")

      assert Programs.box_close(lifetime) == :ok
      assert_receive {:session, "close", _wire, _fields}, 2_000
    end

    test "a close of a lifetime the box does not know is answered by the service alone",
         %{fake: fake, row: row} do
      start_controller(fake)

      unknown =
        Programs.lifetime(
          %{
            athanor: Wire.encode(SuiteBoot.instance(), row.athanor_id),
            server: row.id,
            generation: 1,
            epoch: row.epoch,
            boot: "bb_first"
          },
          %{program: "program", key: "k"}
        )

      Scripted.refuse_once(fake, "close", "unavailable")
      assert Programs.box_close(unknown) == {:error, :unanswered}
      assert_receive {:session, "close", _wire, _fields}, 2_000

      assert Programs.box_close(unknown) == :ok
      assert_receive {:session, "close", _wire, _fields}, 2_000
    end

    test "a late first answer never closes the session a second open of the key was given",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: _sibling}} = box_open(holder, "b")
      flush_sessions()

      # The first open's session stands at the backend, its answer held
      # past its caller's deadline.
      Scripted.hold(fake, "opened")
      deadline = System.system_time(:millisecond) + 1_000
      send(holder, {:open, "a", deadline})
      assert_receive {:held, "opened", answer}, 2_000
      assert_receive {:opened, ^holder, "a", {:error, :deadline}}, 3_000

      # A second open of the key is given the session.
      assert {:ok, %{session: session}} = box_open(holder, "a")
      flush_sessions()

      # The first answer, late, closes nothing of it.
      send(answer, :go)
      refute_receive {:session, "close", %{"session" => ^session}, _}, 1_000
      assert %{^session => %{running: true}} = Scripted.sessions(fake, row.id)
    end

    test "a late answer left for a second open that then fails is closed, so its key can be confirmed",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      assert {:ok, _} = box_open(holder, "b")
      flush_sessions()

      # The first open's session stands, its answer past its deadline.
      Scripted.hold(fake, "opened", 30_000)
      send(holder, {:open_beside, "a", System.system_time(:millisecond) + 1_000})
      assert_receive {:held, "opened", late}, 2_000
      assert_receive {:opened, ^holder, "a", {:error, :deadline}}, 3_000

      # The late answer comes while a second open is out, which then fails.
      Scripted.hold(fake, "open", 30_000)
      send(holder, {:open_beside, "a", soon()})
      assert_receive {:held, "open", second}, 2_000
      send(late, :go)
      box = GenServer.whereis(Programs.via("local"))
      eventually(fn -> map_size(:sys.get_state(box).opens) == 1 end, "the late answer to settle")

      Scripted.refuse_once(fake, "open", "capacity")
      send(second, :go)
      assert_receive {:opened, ^holder, "a", {:error, _refused}}, 2_000

      assert_receive {:session, "close", %{"session" => _late}, _fields}, 2_000
      send(holder, {:close, "a"})
      assert_receive {:closed, ^holder, "a", :ok}, 3_000
    end

    test "a success queued before the deadline and handled after it is closed, never given",
         %{fake: fake, row: row} do
      start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: sibling}} = box_open(holder, "b")
      flush_sessions()
      box = GenServer.whereis(Programs.via("local"))

      Scripted.hold(fake, "opened")
      deadline = System.system_time(:millisecond) + 1_500
      send(holder, {:open, "a", deadline})
      assert_receive {:held, "opened", answer}, 2_000

      # The answer reaches the box before the deadline, and is handled
      # only after it.
      :sys.suspend(box)
      send(answer, :go)
      # sleep-ok: the box is held 300 ms past the open's deadline under test, so the answer is
      # handled late
      Process.sleep(max(deadline - System.system_time(:millisecond), 0) + 300)
      :sys.resume(box)

      assert_receive {:opened, ^holder, "a", {:error, :deadline}}, 3_000
      assert_receive {:session, "close", %{"session" => closed}, _}, 3_000
      refute closed == sibling
    end

    test "a dropped owner's session is a close owed, and no one hears closed before it is confirmed",
         %{ctx: ctx, fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: session}} = box_open(holder, "k")
      Scripted.hold(fake, "close")

      {:ok, _} =
        Arca.ProgramStorage.update(Sanctum.Context.actor(ctx), "claude", %{enabled: false})

      send(controller, :tick)
      assert_receive {:heard, ^holder, {Opus.Programs, :stand_down, _key}}, 3_000
      send(holder, {:close, "k"})

      assert_receive {:held, "close", service}, 2_000
      refute_receive {:closed, ^holder, "k", _answer}, 200
      send(service, :go)

      assert_receive {:session, "close", %{"session" => ^session}, _}, 2_000
      assert_receive {:closed, ^holder, "k", :ok}, 3_000
    end

    test "a row that is disabled stands its holders down", %{ctx: ctx, fake: fake, row: row} do
      controller = start_controller(fake)
      holder = box_holder(row)
      assert {:ok, %{session: _session}} = box_open(holder, "k")

      {:ok, _} =
        Arca.ProgramStorage.update(Sanctum.Context.actor(ctx), "claude", %{enabled: false})

      tick(controller)
      assert_receive {:heard, ^holder, {Opus.Programs, :stand_down, _key}}, 3_000
    end

    # A holder's call finds its owner lapsed at the service while another
    # holder's close of it is out. The release that retires the lapsed
    # version waits for that close, and the sync that admits the version
    # again waits for the release: the call, and a holder that joins
    # meanwhile, are answered at the same epoch once both have landed, and
    # the close is confirmed, once.
    test "a hold that finds its owner lapsed while another holder's close is out is answered once that close and the release have landed",
         %{fake: fake, row: row} do
      controller = start_controller(fake)

      owner = %{
        instance: SuiteBoot.instance(),
        athanor_id: row.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

      key = {Wire.encode(owner.instance, row.athanor_id), row.id}
      test = self()

      asker =
        Task.async(fn ->
          {:ok, _grant} = Programs.hold(owner)
          send(test, :holding)

          receive do
            :again -> Programs.hold(owner)
          end
        end)

      assert_receive :holding, 3_000
      assert_receive {:control, "sync", _message, _fields}, 2_000
      closing = box_holder(row)
      assert {:ok, %{session: session}} = box_open(closing, "k")
      lifetime = lifetime_of(closing, "k")
      Scripted.hold(fake, "close", 15_000)
      send(closing, {:close, "k"})
      assert_receive {:held, "close", service}, 2_000

      Scripted.expire(fake)
      send(asker.pid, :again)
      assert_receive {:control, "sync", _message, _fields}, 2_000
      await_idle(controller)
      assert Task.yield(asker, 0) == nil

      joiner = Task.async(fn -> Programs.hold(owner) end)

      eventually(
        fn ->
          entry = :sys.get_state(controller).owners[key]
          entry == nil or match?(%{waiters: [_, _]}, entry)
        end,
        "the joining holder to wait with the asker, or the owner to be dropped"
      )

      await_idle(controller)
      assert Task.yield(asker, 0) == nil
      assert Task.yield(joiner, 0) == nil
      refute_received {:control, _type, _message, _fields}

      send(service, :go)
      assert_receive {:closed, ^closing, "k", :ok}, 3_000
      assert_receive {:control, "release", %{"owners" => [%{"e" => epoch}]}, _fields}, 3_000
      assert epoch == row.epoch
      assert {:ok, %{epoch: ^epoch}} = Task.await(asker)
      assert {:ok, %{epoch: ^epoch}} = Task.await(joiner)
      assert_received {:control, "sync", %{"e" => ^epoch}, _fields}

      assert_received {:session, "close", %{"session" => ^session}, _fields}
      refute_received {:session, "close", _message, _fields}
      assert Scripted.closed?(fake, lifetime)
    end
  end

  describe "status" do
    test "is nil for an owner the service runs nothing for, its entry for one it runs, and names no more owners than the service's bound",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      assert {:ok, nil} = Programs.status(ctx.instance, ctx.athanor_id, "mcp_nothing")
      assert_receive {:control, "status", %{"owners" => [%{"server" => "mcp_nothing"}]}, _}, 2_000

      row = mcp_row(ctx, "running", %{"NODE_ENV" => "production"})
      connect(ctx, row)

      assert {:ok, %{"e" => 1, "programs" => [%{"name" => "program", "home" => "scratch"}]}} =
               Programs.status(ctx.instance, ctx.athanor_id, row.id)

      assert_receive {:control, "status", %{"owners" => owners}, _fields}, 2_000
      assert length(owners) <= LocusBackends.max_status_owners()
    end

    test "each refusal of the service is its typed result, and a service that cannot be reached is unavailable",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = mcp_row(ctx, "bounded", %{"NODE_ENV" => "production"})
      connect(ctx, row)

      Scripted.refuse_once(fake, "status", "too_many_owners", 400)
      assert {:error, :too_many_owners} = Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.refuse_once(fake, "status", "status_too_large")
      assert {:error, :status_too_large} = Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.down(fake)

      assert {:error, :backends_unavailable} =
               Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.up(fake)
      assert {:ok, %{"e" => 1}} = Programs.status(ctx.instance, ctx.athanor_id, row.id)
    end

    test "an answer the service did not bound is stopped at the answer bound and is status_too_large as well: neither read whole, emptied nor unavailable",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = mcp_row(ctx, "verbose", %{"NODE_ENV" => "production"})
      connect(ctx, row)
      Scripted.set(fake, :stderr_bytes, LocusBackends.max_status_answer_bytes() + 1)
      assert {:error, :status_too_large} = Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.set(fake, :stderr_bytes, 0)
      assert {:ok, %{"e" => 1}} = Programs.status(ctx.instance, ctx.athanor_id, row.id)
    end

    # The controller asks a status for at most `max_status_owners/0` owners
    # and reads its answer no further than `max_status_answer_bytes/0`
    # (`Prima.LocusBackends`): the bounds the service keeps. A disk's
    # removal waits past the service's own bound on it, so the service's
    # answer is what it hears.
    test "the bounds a status is asked and read within, and a removal waited for, are the wire's, as its vector file states them" do
      bounds =
        Path.expand("../../../../tests/fixtures/locus_backends.json", __DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.fetch!("bounds")

      assert LocusBackends.max_status_owners() == bounds["max_status_owners"]
      assert LocusBackends.max_status_answer_bytes() == bounds["max_status_answer_bytes"]
      assert LocusBackends.remove_disk_wait_ms() == bounds["remove_disk_wait_ms"]
      assert Opus.Programs.Box.disk_wait_ms() == bounds["remove_disk_wait_ms"] + 10_000
      assert Opus.Programs.Box.disk_call_timeout_ms() > Opus.Programs.Box.disk_wait_ms()
    end

    test "a refused signature, and a refusal or an answer at another protocol version, are their own typed results",
         %{ctx: ctx, fake: fake} do
      start_controller(fake)
      row = mcp_row(ctx, "versioned", %{"NODE_ENV" => "production"})
      connect(ctx, row)

      Scripted.refuse_once(fake, "status", "unauthorized")

      assert {:error, :backends_refused_signature} =
               Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.refuse_once(fake, "status", "version")
      assert {:error, :protocol_mismatch} = Programs.status(ctx.instance, ctx.athanor_id, row.id)

      Scripted.set(fake, :answer_version, LocusBackends.version() + 1)
      assert {:error, :protocol_mismatch} = Programs.status(ctx.instance, ctx.athanor_id, row.id)

      # A code that is not the one its status carries reads as nothing.
      Scripted.set(fake, :answer_version, LocusBackends.version())
      Scripted.refuse_once(fake, "status", "too_many_owners", 409)

      assert {:error, {:backends_status, 409}} =
               Programs.status(ctx.instance, ctx.athanor_id, row.id)

      assert {:ok, %{"e" => 1}} = Programs.status(ctx.instance, ctx.athanor_id, row.id)
    end
  end

  describe "no key reaches a status or a crash report" do
    test "the controller's, with a sync in flight", %{ctx: ctx, fake: fake} do
      controller = start_controller(fake)
      vault_entry(ctx)
      row = mcp_row(ctx, "held")
      Scripted.hold(fake, "sync")
      Task.start(fn -> Mcp.ensure_started(row, ctx) end)
      assert_receive {:held, "sync", held}, 2_000

      keys = [@root, LocusBackends.control_key(@root), LocusBackends.seal_key(@root)]
      assert %{inflight: {_ref, {:sync, _key}, spec}} = state = :sys.get_state(controller)
      for key <- keys, do: refute(inspect(spec, limit: :infinity) =~ rendered(key))

      # The state printed whole, spec and all, as any line that prints it
      # does: its own Inspect leaves the root and the derived keys out.
      printed = inspect(state, limit: :infinity, printable_limit: :infinity)
      assert printed =~ "inflight: {"
      for key <- keys, do: refute(printed =~ rendered(key))

      {:status, _pid, _module, items} = :sys.get_status(controller)

      assert %Opus.Programs.Box.State{
               root: "[REDACTED]",
               control_key: "[REDACTED]",
               seal_key: "[REDACTED]"
             } =
               status_state(items, Opus.Programs.Box.State)

      status = inspect(items, limit: :infinity, printable_limit: :infinity)
      for key <- keys, do: refute(status =~ rendered(key))

      # The report of a crash names the failed callback by its arity
      # (`Prima.LogFilter`): the state its frame carries, spec and all, is
      # never printed.
      log =
        capture_log(fn ->
          catch_exit(GenServer.call(controller, :no_such_call))
        end)

      released = Process.monitor(held)
      send(held, :go)
      assert_receive {:DOWN, ^released, :process, ^held, _reason}, 5_000
      assert log =~ "Opus.Programs.Box.handle_call/3"
      for key <- keys, do: refute(log =~ rendered(key))
    end

    test "an mcp program's client's, with its grant", %{ctx: ctx, fake: fake} do
      start_controller(fake)
      vault_entry(ctx)
      pid = connect(ctx, mcp_row(ctx, "granted"))
      owner_key = :sys.get_state(pid).grant.owner_key

      {:status, _pid, _module, items} = :sys.get_status(pid)

      assert %Mcp.State{grant: %{owner_key: "[REDACTED]"}} = status_state(items, Mcp.State)

      refute inspect(items, limit: :infinity, printable_limit: :infinity) =~ rendered(owner_key)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(pid, :no_such_call))
        end)

      assert log =~ "Opus.Programs.Mcp"
      refute log =~ rendered(owner_key)
      refute log =~ @secret
    end

    test "a message carrying a grant, and a reason carrying a state, are redacted" do
      grant = %{
        url: "http://locus:4101/locus/v1/backends/session",
        owner_key: :crypto.strong_rand_bytes(32),
        epoch: 1
      }

      spec = %{control_key: :crypto.strong_rand_bytes(32), seal_key: <<1>>, sealed: "x", seq: 7}

      headers = %{"authorization" => "Bearer #{@secret}"}

      reason =
        {:function_clause,
         [{Opus.Programs.Box, :handle_call, [:bogus, spec, [headers: headers]], []}]}

      assert %{
               message:
                 {Opus.Programs, :owner,
                  %{
                    owner_key: "[REDACTED]",
                    url: "http://locus:4101/locus/v1/backends/session"
                  }},
               reason:
                 {:function_clause,
                  [
                    {Opus.Programs.Box, :handle_call,
                     [
                       :bogus,
                       %{
                         control_key: "[REDACTED]",
                         seal_key: "[REDACTED]",
                         sealed: "[REDACTED]",
                         seq: 7
                       },
                       [headers: %{"authorization" => "[REDACTED]"}]
                     ], []}
                  ]},
               log: [[:io | "data"]]
             } =
               Opus.Programs.StatusRedaction.format_status(%{
                 message: {Opus.Programs, :owner, grant},
                 reason: reason,
                 log: [[:io | "data"]]
               })
    end
  end

  # The state term `:sys.get_status/1` reports for a GenServer.
  defp status_state(items, module) do
    items
    |> List.last()
    |> Keyword.get_values(:data)
    |> List.flatten()
    |> Enum.find_value(fn
      {~c"State", %^module{} = state} -> state
      _ -> nil
    end)
  end

  # An attach-only entry named `entry_name` in another person's own vault,
  # at the destination these cases' entries name, and the owner's share of
  # it with everyone: the owner's context, the entry and the share.
  defp shared_entry!(entry_name) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "local|local|backends-owner-#{n}",
        provider: "local",
        name: "Owner #{n}"
      })

    own = Sanctum.Test.People.athanor!(user)
    owner = %{Sanctum.TestContext.local(:prism) | user_id: user.id, athanor_id: own.id}

    {:ok, entry} =
      Sanctum.TestContext.create_vault(owner, %{
        name: entry_name,
        kind: "api_key",
        fields: %{"token" => @secret},
        destination: Map.merge(@destination, %{"methods" => ["POST"], "paths" => ["/mcp"]})
      })

    {:ok, share} =
      Sanctum.TestContext.confirming(
        owner,
        &Sanctum.Shares.create(&1, %{entry_id: entry.id, audience: "everyone"})
      )

    %{owner: owner, entry: entry, share: share}
  end

  # The shared entry's stored row, the share's, and the share's use today,
  # as their owner reads them.
  defp shared_state(%{owner: owner, entry: entry, share: share}) do
    actor = Sanctum.Context.actor(owner)
    {:ok, entry_row} = Arca.VaultStorage.get(actor, entry.id)
    {:ok, share_row} = Arca.Shares.get(actor, share.id)
    {:ok, usage} = Arca.ShareUsage.usage(actor, share.id, 1)
    {entry_row, share_row, usage}
  end

  # The open activation: the lease's owner every claimant names.
  defp activation do
    {:ok, activation} = Arca.ControlPlane.owner(SuiteBoot.instance())
    activation
  end

  # The open opening takes its lease row twice, the second time once the
  # first ran out, so it holds a slot at generation 2: a BEAM that won its
  # slot back. The generation is the slot's, and only the open opening's
  # slot is a BEAM's, so a generation with no slot behind it names none.
  # The opening's cached lease state's restore is registered before it
  # changes.
  defp next_generation! do
    instance = SuiteBoot.instance()
    :ok = Cyfr.Test.Lease.keep!(instance)
    :ok = Arca.ControlPlane.reset(instance)
    node = "node-regen-#{System.unique_integer([:positive])}"
    {:ok, %{generation: 1}} = Arca.ControlPlane.take(instance, node, 60_000)

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, %{generation: 2}} = Arca.ControlPlane.take(instance, node, 60_000)

    :ok
  end
end
