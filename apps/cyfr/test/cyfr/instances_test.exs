# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.InstancesTest do
  @moduledoc """
  The one file's owner: the opening the boot makes from the environment's
  description, its lease under the opening's activation, and what losing
  that lease does.

  Each lease case holds the lease of an opening of its own, on a file in
  the case's folder beside the suite's CYFR, whose row and gate are its
  own. The claim switch is the BEAM's, so this file runs alone.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 1]

  alias Arca.ControlPlane
  alias Cyfr.Instances
  alias Cyfr.Instances.{Gate, Lease}
  alias Prima.Instance

  @moduletag :tmp_dir

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Process.flag(:trap_exit, true)
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    :ok
  end

  # An opening of a file of the case's own, beside the suite's: Arca's
  # supervisor of the file, under the test's supervisor, so the lease row
  # it holds and the gate it admits through are its own. `instance` is a
  # new CYFR by default; the same CYFR under another activation opens its
  # file again.
  defp opening(
         dir,
         instance \\ %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
       ) do
    target = %Arca.Instance.Target{
      database: Path.join(dir, "cyfr.db"),
      storage: {:local, Path.join(dir, "storage")}
    }

    start_supervised!(
      Supervisor.child_spec({Arca.Instance, {instance, target}}, id: {:file, instance})
    )

    instance
  end

  # A lease, declared open, and a gate for `instance`, as an opening starts
  # them, under the test's supervisor.
  defp open!(instance, opts \\ []) do
    lease = lease!(instance, opts)
    :ok = ControlPlane.declare_open(instance)
    start_supervised!(Supervisor.child_spec({Gate, {instance, []}}, id: {:gate, instance}))
    lease
  end

  # Temporary, so a lease that exits is not restarted.
  defp lease!(instance, opts \\ []) do
    start_supervised!(
      Supervisor.child_spec({Lease, {instance, [renew_ms: :timer.hours(1)] ++ opts}},
        id: {:lease, instance},
        restart: :temporary
      )
    )
  end

  # One renew tick, sent and waited on: the lease's own timer is set
  # beyond every case here.
  defp tick(pid) do
    ref = Process.monitor(pid)
    send(pid, :renew)

    try do
      _ = :sys.get_state(pid)
      Process.demonitor(ref, [:flush])
      :running
    catch
      :exit, _gone ->
        receive do
          {:DOWN, ^ref, :process, ^pid, reason} -> {:stopped, reason}
        end
    end
  end

  # `fun` on `instance`'s file.
  defp on_file(instance, fun), do: Arca.Instance.bind(instance, fun)

  defp row!(instance),
    do: on_file(instance, fn -> Arca.Repo.one!(from(l in Arca.Schemas.Lease)) end)

  defp expire!(instance) do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} =
      on_file(instance, fn ->
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease), set: [lease_until: past])
      end)

    :ok
  end

  describe "the boot's opening" do
    test "opens exactly the environment's description, once" do
      description = Cyfr.RuntimeConfig.instance_description()
      assert Cyfr.Instances.Configured.boot() == [description]
      assert [%Instance{id: id} = open] = Instances.open_instances()
      assert id == description.id
      assert {:ok, ^open} = Instances.fetch(id)

      # The file the opening holds is the description's, under its
      # activation.
      assert Arca.Instance.open?(open)
      assert {:ok, target} = Arca.Instance.target(open)
      assert target.database == description.database
      assert target.storage == description.storage
    end

    test "a second caller in this BEAM joins the opening and gets its instance" do
      [open] = Instances.open_instances()
      assert {:ok, ^open} = Instances.open(Cyfr.RuntimeConfig.instance_description())
      assert Instances.open_instances() == [open]
    end

    test "another CYFR sharing the open one's database is refused before anything starts" do
      shared = %{Cyfr.RuntimeConfig.instance_description() | id: Instance.new_id()}
      assert {:error, {:shared, :database}} = Instances.open(shared)
    end
  end

  describe "the lease" do
    test "is taken under the opening's activation and released at its stop", %{tmp_dir: dir} do
      instance = opening(dir)
      lease = open!(instance)

      assert %{owner: owner, generation: generation} = row!(instance)
      assert owner == instance.activation
      assert ControlPlane.held?(instance)

      :ok = stop_supervised({:lease, instance})
      refute Process.alive?(lease)
      assert DateTime.compare(row!(instance).lease_until, Arca.ServerMetaStorage.now!()) != :gt
      assert row!(instance).generation == generation
    end

    test "a renewal that finds the row taken ends the activation: its gate admits nothing",
         %{tmp_dir: dir} do
      first = opening(dir)
      lease = open!(first)
      {:ok, _ticket} = Gate.admit(first)

      # Another holder took the row over: its fence moved under this one.
      {1, _} =
        on_file(first, fn ->
          Arca.Repo.update_all(from(l in Arca.Schemas.Lease),
            inc: [fence: 1, generation: 1],
            set: [owner: Instance.new_activation()]
          )
        end)

      assert {:stopped, {:lease_lost, _}} = tick(lease)
      assert Gate.state(first) == :closed
      assert {:error, :closed} = Gate.admit(first)
      refute ControlPlane.held?(first)
    end

    test "the next opening is another activation, which takes the row over once it lapsed",
         %{tmp_dir: dir} do
      first = opening(dir)
      lease = open!(first)
      %{generation: generation, fence: fence} = row!(first)
      {:ok, ended_slot} = ControlPlane.member_slot(first)

      # The first opening's lease ran out without a renewal; its successor
      # takes the row over, one generation on.
      expire!(first)
      assert {:stopped, {:lease_lost, _}} = tick(lease)

      # The ended opening's gate and file go with it, as its owner stops
      # them; the next opening opens the file again.
      :ok = stop_supervised({:gate, first})
      :ok = stop_supervised({:file, first})
      next = opening(dir, %Instance{first | activation: Instance.new_activation()})
      refute Instance.same?(first, next)
      _lease = lease!(next)

      assert %{owner: owner, generation: taken, fence: taken_fence} = row!(next)
      assert owner == next.activation
      assert taken == generation + 1
      assert taken_fence > fence

      # A write made with the ended activation's slot is refused in its
      # own transaction.
      assert {:ok, :lost} =
               on_file(next, fn ->
                 Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(ended_slot) end)
               end)
    end

    test "with the database out of reach, the opening ends at the lease's known expiry and " <>
           "admits nothing after it",
         %{tmp_dir: dir} do
      instance = opening(dir)
      lease = open!(instance)
      assert {:ok, _ticket} = Gate.admit(instance)

      # The row cannot be reached: a renewal before the known expiry
      # records nothing and asks again, and the opening goes on.
      on_file(instance, fn -> Arca.Repo.query!("DROP TABLE leases") end)
      assert tick(lease) == :running
      assert {:ok, _ticket} = Gate.admit(instance)

      # The known expiry passes on the opening's own countdown: admission
      # ends at that instant, before any renewal, and the next renewal
      # that cannot reach the row ends the opening.
      :ok = ControlPlane.record(instance, {:held, 0})
      refute ControlPlane.held?(instance)
      assert {:error, :closed} = Gate.admit(instance)

      assert {:stopped, {:lease_lost, :expired}} = tick(lease)
      assert Gate.state(instance) == :closed
    end

    test "an independent claimant of a held file is refused, and nothing is written",
         %{tmp_dir: dir} do
      claimant = opening(dir)

      # The row is another activation's, an opening this BEAM does not
      # run, and stands beyond a lease of the claimant's own, so the
      # claimant does not wait it out.
      _lease = lease!(claimant)
      :ok = stop_supervised({:lease, claimant})
      until = DateTime.add(Arca.ServerMetaStorage.now!(), 60_000, :millisecond)

      {1, _} =
        on_file(claimant, fn ->
          Arca.Repo.update_all(from(l in Arca.Schemas.Lease),
            set: [owner: Instance.new_activation(), lease_until: until]
          )
        end)

      before = row!(claimant)

      assert {:error, :held_elsewhere} =
               Lease.start_link({claimant, [renew_ms: :timer.hours(1)]})

      assert row!(claimant) == before
    end

    test "a server connected to another Erlang node refuses to start, before any take",
         %{tmp_dir: dir} do
      instance = opening(dir)

      assert {:error, {%RuntimeError{message: message}, _stack}} =
               Lease.start_link({instance, [nodes: fn -> [:other@host] end]})

      assert message =~ "never distributed"
      refute message =~ "node"

      assert on_file(instance, fn ->
               Arca.Repo.aggregate(from(l in Arca.Schemas.Lease), :count)
             end) == 0
    end

    test "work that outlasts a lease runs once the row is taken, which is then taken again; " <>
           "work that refuses gives the row up",
         %{tmp_dir: dir} do
      instance = opening(dir)

      # What the row reads after work longer than a lease: no renewal runs
      # meanwhile, so it has run out, and it is this opening's again after.
      lease = open!(instance, once_held: fn -> expire!(instance) end)
      assert ControlPlane.held?(instance)
      assert DateTime.after?(row!(instance).lease_until, Arca.ServerMetaStorage.now!())
      assert tick(lease) == :running
      :ok = stop_supervised!({:lease, instance})

      assert {:error, :not_now} =
               Lease.start_link({instance, [once_held: fn -> {:error, :not_now} end]})

      refute DateTime.after?(row!(instance).lease_until, Arca.ServerMetaStorage.now!())
    end
  end
end

defmodule Cyfr.InstancesOpeningTest do
  @moduledoc """
  The owner's opening, whole: `Cyfr.Instances.open/1` on a description of
  a file of the case's own, with every step the suite's own boot leaves
  out turned on (the lease, the database checks, the declared restore and
  the storage reserve), and what each step that fails does to it.

  Each case stops the suite's opening, so the openings of this BEAM it
  reads are its own, opens CYFRs of its own on files in a folder of its
  own, and at its end stops them, puts back every setting and
  process-wide record it changed, and opens the suite's CYFR again, as the
  boot opened it. Its process is bound to no CYFR: it reads and writes a
  file through the opening that holds it (`on_file/2`).
  """

  # Stops the suite's opening, which every other case's pool is: alone.
  use ExUnit.Case, async: false

  import Cyfr.Test.Instances, only: [close!: 1, keyring: 1, sql!: 2, sql!: 3]

  alias Arca.ControlPlane
  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Instances
  alias Cyfr.Instances.{Description, Gate}
  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    suite = Cyfr.RuntimeConfig.instance_description()
    # Registered first, so it runs last: every setting and term a case
    # changes is put back first (`Prima.Test.Env`, whose restores register
    # after this).
    on_exit(fn -> reopen!(suite) end)

    :ok = close!(suite.id)
    assert Arca.Instance.lookup(suite.id) == :none

    # Every case starts with no claimant: each turns on what its opening
    # needs. Each opening's cached lease state is its own, and starts
    # unclaimed.
    seams(claim: false, checks: false, boot_work: false)

    {:ok, dir: dir, suite: suite}
  end

  defp reopen!(suite) do
    for {_id, owner, _type, _modules} <- DynamicSupervisor.which_children(Instances.Supervisor),
        is_pid(owner),
        do: DynamicSupervisor.terminate_child(Instances.Supervisor, owner)

    # As the boot opened it, then as the suite's helper left its pool and
    # its settings (`Arca.Test.SuiteBoot`, `Cyfr.Test.Settings`).
    {:ok, instance} = Instances.open(suite)
    :ok = Arca.Test.SuiteBoot.manual!(instance)
    Arca.PlatformSettings.invalidate(instance, :all)
    Cyfr.Test.Settings.install!()
  end

  defp seams(opts) do
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, Keyword.fetch!(opts, :claim))
    Prima.Test.Env.put_app_env(:cyfr, :database_checks_enabled, Keyword.fetch!(opts, :checks))

    Prima.Test.Env.put_app_env(
      :cyfr,
      :provisioning_boot_enabled,
      Keyword.fetch!(opts, :boot_work)
    )
  end

  # A CYFR of the case's own: the suite's description with another id, a
  # file and a storage root in the case's folder.
  defp description(suite, dir, overrides \\ []) do
    storage = Path.join(dir, "storage")
    File.mkdir_p!(storage)

    struct!(
      suite,
      [id: Instance.new_id(), database: Path.join(dir, "cyfr.db"), storage: {:local, storage}] ++
        overrides
    )
  end

  # What a refused opening leaves: no opening of the CYFR, no owner, no
  # file open in this BEAM, so nothing of it is served, while the CYFRs
  # open beside it, `serving`, are the only ones open and still serve.
  defp serves_nothing!(%Description{id: id}, serving \\ []) do
    assert Instances.open_instances() == Enum.sort_by(serving, & &1.id)
    assert Instances.fetch(id) == :error
    assert Openings.lookup({:owner, id}) == :error
    assert Arca.Instance.lookup(id) == :none
    Enum.each(serving, &serving!/1)
  end

  # Two CYFRs of the case's own, in folders of their own, opened under
  # the case's settings and serving: A and B beside the third opening the
  # case refuses.
  defp beside!(suite, dir) do
    for side <- ["a", "b"] do
      assert {:ok, instance} = Instances.open(description(suite, Path.join(dir, side)))
      serving!(instance)
      instance
    end
  end

  # `instance` serves: its gate admits, and its file answers through its
  # opening's pool as its own.
  defp serving!(%Instance{id: id} = instance) do
    assert Instances.fetch(id) == {:ok, instance}
    assert Arca.Instance.lookup(id) == {:ok, instance}
    assert {:ok, ticket} = Gate.admit(instance)
    :ok = Gate.release(ticket)

    assert %{rows: [[^id]]} =
             on_file(instance, fn ->
               Arca.Repo.query!("SELECT value FROM server_meta WHERE key = ?1", [
                 Arca.Instance.instance_key()
               ])
             end)
  end

  # `fun` on `instance`'s file, through its opening's pool.
  defp on_file(instance, fun), do: Arca.Instance.bind(instance, fun)

  # The opening's lease process, as its owner's opening supervises it.
  defp lease_of(%Instance{id: id}) do
    {:ok, owner, _footprint} = Openings.lookup({:owner, id})
    %{opening: opening} = :sys.get_state(owner)

    Enum.find_value(Supervisor.which_children(opening), fn
      {Cyfr.Instances.Lease, pid, _type, _modules} when is_pid(pid) -> pid
      _other -> nil
    end)
  end

  defp lease_row!(instance),
    do: on_file(instance, fn -> Arca.Repo.one!(Arca.Schemas.Lease) end)

  # Each of `calls` made in a task of its own while the owners' supervisor
  # is held still, so none can register an owner: the supervisor goes on
  # once every task waits on the call it made and at least `starts` starts
  # of an owner wait at the supervisor. Then every answer, in `calls`'
  # order.
  defp queued(calls, starts) do
    owners = Process.whereis(Instances.Supervisor)
    :ok = :sys.suspend(owners)

    tasks =
      try do
        tasks = Enum.map(calls, &Task.async/1)

        Prima.Test.Wait.wait_until(
          fn ->
            Enum.all?(tasks, &(Process.info(&1.pid, :status) == {:status, :waiting})) and
              starts_waiting(owners) >= starts
          end,
          5_000,
          "every call made and #{starts} owner starts waiting"
        )

        tasks
      after
        :sys.resume(owners)
      end

    Task.await_many(tasks, 20_000)
  end

  defp starts_waiting(owners) do
    {:messages, messages} = Process.info(owners, :messages)
    Enum.count(messages, &match?({:"$gen_call", _from, {:start_child, _child}}, &1))
  end

  # A caller waits on `owner`'s answer.
  defp asked?(owner) do
    {:messages, messages} = Process.info(owner, :messages)
    Enum.any?(messages, &match?({:"$gen_call", {_pid, _ref}, :instance}, &1))
  end

  @doc false
  # Holds the opening's settings step at its read of the settings, in the
  # opening's own process (the parent of its file's supervisor), once the
  # file and the lease are up; it goes on when the case sends `:go`.
  def hold_settings_read(
        _event,
        _measurements,
        %{source: "platform_settings"},
        {test, handler, id}
      ) do
    me = self()

    with {:ok, instance} <- Arca.Instance.lookup(id),
         file when is_pid(file) <- Arca.Instance.whereis(instance, Arca.Instance),
         {:parent, ^me} <- Process.info(file, :parent) do
      :telemetry.detach(handler)
      send(test, {:holding, me})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end
  end

  def hold_settings_read(_event, _measurements, _metadata, _config), do: :ok

  describe "the lease, through the opening" do
    test "a renewal that finds the row taken ends the activation; the next opening is another, " <>
           "which takes the row over once it lapsed",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: false)
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      description = description(suite, dir)

      assert {:ok, first} = Instances.open(description)
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^first}
      assert %{owner: owner, generation: generation} = lease_row!(first)
      assert owner == first.activation

      # The slot a writer of this activation would name, captured now.
      {:ok, ended_slot} = ControlPlane.member_slot(first)

      # Another holder takes the row for a moment: its fence moves under
      # this opening, and its lease runs out a second from now.
      until = DateTime.add(Arca.ServerMetaStorage.now!(), 1_000, :millisecond)

      {1, _} =
        on_file(first, fn ->
          Arca.Repo.update_all(Arca.Schemas.Lease,
            set: [owner: "another", lease_until: until],
            inc: [generation: 1, fence: 1]
          )
        end)

      send(lease_of(first), :renew)

      assert_receive %Cyfr.Bus.InstanceEvent{kind: :closed, instance: ^first}, 5_000
      assert {:error, :closed} = Gate.admit(first)

      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 10_000
      assert next.id == first.id
      refute next.activation == first.activation
      assert Instances.open_instances() == [next]

      # The next activation waited the other holder out and took the row
      # over, one generation on.
      assert %{owner: owner, generation: taken} = lease_row!(next)
      assert owner == next.activation
      assert taken == generation + 2

      # A write made with the ended activation's slot is refused in its
      # own transaction; the next activation's own is not.
      assert {:ok, :lost} =
               on_file(next, fn ->
                 Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(ended_slot) end)
               end)

      {:ok, slot} = ControlPlane.member_slot(next)

      assert {:ok, :ok} =
               on_file(next, fn ->
                 Arca.Repo.locking_transaction(fn -> ControlPlane.verify_held(slot) end)
               end)
    end

    test "a piece's death ends admission before anything else of the opening stops, whatever " <>
           "the lease's countdown says",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: false)
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      description = description(suite, dir)

      assert {:ok, instance} = Instances.open(description)
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^instance}
      assert {:ok, _ticket} = Gate.admit(instance)

      {:ok, owner, _footprint} = Openings.lookup({:owner, description.id})
      %{opening: opening} = :sys.get_state(owner)
      lease = lease_of(instance)

      # The file's supervisor holds its stop: the opening's teardown waits
      # there, with every piece it stops before the file already stopped.
      file = Arca.Instance.whereis(instance, Arca.Instance)
      true = :erlang.suspend_process(file)

      try do
        # Killed, the lease runs no terminate: its countdown still holds.
        Process.exit(lease, :kill)

        Prima.Test.Wait.wait_until(
          fn ->
            {:messages, messages} = Process.info(file, :messages)
            {:EXIT, opening, :shutdown} in messages
          end,
          5_000,
          "the opening's teardown at the file's supervisor"
        )

        assert ControlPlane.held?(instance)
        assert {:error, :closed} = Gate.admit(instance)
        assert Gate.state(instance) == :closed
      after
        # The killed lease never gave its row up: lapsed now, so the next
        # opening takes it at once.
        past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

        {1, _} =
          on_file(instance, fn ->
            Arca.Repo.update_all(Arca.Schemas.Lease, set: [lease_until: past])
          end)

        true = :erlang.resume_process(file)
      end

      assert_receive %Cyfr.Bus.InstanceEvent{kind: :closed, instance: ^instance}, 10_000
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 10_000
      refute next.activation == instance.activation
    end

    test "a lease killed just after its renewal hands the next opening nothing: while that " <>
           "opening waits out the row, no activation acts and a claimant claims nothing",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: false)
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      description = description(suite, dir)

      assert {:ok, first} = Instances.open(description)
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: ^first}
      ended = first.activation

      # Renewed, then killed: it runs no terminate, so its row stands a
      # whole lease and its cached standing, generation and slot stay.
      lease = lease_of(first)
      send(lease, :renew)
      _state = :sys.get_state(lease)
      Process.exit(lease, :kill)
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :closed, instance: ^first}, 10_000

      Prima.Test.Wait.wait_until(
        fn ->
          match?(
            {:ok, %Instance{activation: activation}} when activation != ended,
            Arca.Instance.lookup(description.id)
          )
        end,
        10_000,
        "the next opening's file"
      )

      {:ok, opening} = Arca.Instance.lookup(description.id)

      # Its file's supervisor answers once its pools are up.
      _children = Supervisor.which_children(Arca.Instance.whereis(opening, Arca.Instance))

      # A claimant that lives across openings polls while the next
      # opening's lease waits out the row (`Opus.Memory`, whose poll reads
      # `owner/1` as every claimant does, and claims without a worker).
      poller = start_supervised!({Opus.Memory, endpoints: [], name: :instances_opening_test})
      _state = :sys.get_state(poller)

      assert Arca.JobClaims.read(opening, "memory", Arca.JobClaims.instance_key()) ==
               {:error, :not_found}

      assert ControlPlane.owner(opening) == :none
      assert ControlPlane.member_slot(opening) == {:error, :not_owner}
      assert lease_row!(opening).owner == ended

      # The next opening takes the row once it lapsed, and acts from then.
      assert_receive %Cyfr.Bus.InstanceEvent{kind: :opened, instance: next}, 25_000
      refute next.activation == ended
      assert ControlPlane.owner(next) == {:ok, next.activation}
    end

    test "a lease lost while the opening runs its checks refuses that opening before its gate " <>
           "starts",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: false)
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      description = description(suite, dir)
      handler = {__MODULE__, :hold_settings_read}

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          &__MODULE__.hold_settings_read/4,
          {self(), handler, description.id}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      opening = Task.async(fn -> Instances.open(description) end)
      assert_receive {:holding, step}, 10_000
      {:ok, %Instance{} = instance} = Arca.Instance.lookup(description.id)

      # Another owner holds the row, and the standing records the loss, as
      # the lease's renewal records it on finding the row taken.
      until = DateTime.add(DateTime.utc_now(), 5_000, :millisecond)

      sql!(
        description.database,
        "UPDATE leases SET owner = ?1, lease_until = ?2, generation = generation + 1, " <>
          "fence = fence + 1",
        ["another", DateTime.to_iso8601(until)]
      )

      :ok = ControlPlane.record(instance, :lost)
      send(step, :go)

      assert Task.await(opening, 10_000) ==
               {:error, {:declared_open, "its file's lease was lost while it opened"}}

      refute_received %Cyfr.Bus.InstanceEvent{kind: :opened}
      assert Gate.state(instance) == :closed
      assert {:error, :closed} = Gate.admit(instance)
      serves_nothing!(description)
    end

    test "a second caller joins the opening under way and gets its refusal: the file is held " <>
           "elsewhere",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: false)
      description = description(suite, dir)

      # Built once, then held by an opening this BEAM does not run, whose
      # lease runs out within a lease of the next opening's own, so the
      # next one waits it out once before it takes the row.
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      until = DateTime.add(DateTime.utc_now(), 2_000, :millisecond)

      sql!(description.database, "UPDATE leases SET owner = ?1, lease_until = ?2", [
        "elsewhere",
        DateTime.to_iso8601(until)
      ])

      first = Task.async(fn -> Instances.open(description) end)

      Prima.Test.Wait.wait_until(
        fn -> match?({:ok, _, _}, Openings.lookup({:owner, description.id})) end,
        5_000,
        "the first caller's owner"
      )

      {:ok, owner, _footprint} = Openings.lookup({:owner, description.id})
      second = Task.async(fn -> Instances.open(description) end)

      Prima.Test.Wait.wait_until(
        fn -> asked?(owner) end,
        5_000,
        "the second caller waiting on the opening"
      )

      # The other holder renews while the opening waits: it is live.
      renewed = DateTime.add(DateTime.utc_now(), 60_000, :millisecond)

      sql!(description.database, "UPDATE leases SET lease_until = ?1", [
        DateTime.to_iso8601(renewed)
      ])

      assert Task.await(first, 10_000) == {:error, :held_elsewhere}
      assert Task.await(second, 10_000) == {:error, :held_elsewhere}
      serves_nothing!(description)
      assert [["elsewhere"]] = sql!(description.database, "SELECT owner FROM leases")
    end
  end

  describe "callers that ask before an opening registers" do
    test "for one id make one attempt between them, and each gets its refusal",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: true)
      description = description(suite, dir)
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      # A declared restore that cannot complete: each attempt runs it and
      # logs its refusal once.
      sql!(
        description.database,
        "INSERT INTO server_meta (key, value, updated_at) VALUES " <>
          "('restore_pending', 'rst_declared', '2026-12-01T00:00:00Z')"
      )

      sql!(description.database, "DROP TABLE users")
      open = fn -> Instances.open(description) end

      {answers, log} = ExUnit.CaptureLog.with_log(fn -> queued([open, open], 1) end)

      refusal = {:error, {:declared_restore, {:restore_refused, :database_error}}}
      assert answers == [refusal, refusal]
      assert length(String.split(log, "declared restore refused")) == 2
      serves_nothing!(description)
    end

    test "and meet an owner that closes before it answers get the next opening's instance",
         %{dir: dir, suite: suite} do
      Process.flag(:trap_exit, true)
      description = description(suite, dir)
      owners = Process.whereis(Instances.Supervisor)

      # The caller's decision waits to start an owner while another owner
      # of the id opens, so its start finds that one, which is held at its
      # answer and closes.
      :ok = :sys.suspend(owners)

      {caller, owner, ended} =
        try do
          caller = Task.async(fn -> Instances.open(description) end)

          Prima.Test.Wait.wait_until(
            fn -> starts_waiting(owners) == 1 end,
            5_000,
            "the caller's owner start waiting"
          )

          {:ok, owner} = Instances.Owner.start_link(description)
          assert {:ok, ended} = Instances.fetch(description.id)
          :ok = :sys.suspend(owner)
          {caller, owner, ended}
        after
          :sys.resume(owners)
        end

      Prima.Test.Wait.wait_until(
        fn -> asked?(owner) end,
        5_000,
        "the caller's decision waiting on the owner it found"
      )

      :ok = GenServer.stop(owner, {:shutdown, :closed})

      assert {:ok, %Instance{} = next} = Task.await(caller, 20_000)
      assert next.id == description.id
      assert next.activation != ended.activation
      assert Instances.open_instances() == [next]
    end

    test "and whose own opening ends before it answers are refused, with nothing opened again",
         %{dir: dir, suite: suite} do
      description = description(suite, dir)
      owners = Process.whereis(Instances.Supervisor)
      :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
      :ok = :sys.suspend(owners)

      # The caller's decision stands still from its ask for an owner until
      # the opening that owner made has ended.
      {caller, decision} =
        try do
          caller = Task.async(fn -> Instances.open(description, restart: :temporary) end)

          Prima.Test.Wait.wait_until(
            fn -> starts_waiting(owners) == 1 end,
            5_000,
            "the caller's owner start waiting"
          )

          {:messages, messages} = Process.info(owners, :messages)

          [decision] =
            for {:"$gen_call", {pid, _tag}, {:start_child, _child}} <- messages, do: pid

          true = :erlang.suspend_process(decision)
          {caller, decision}
        after
          :sys.resume(owners)
        end

      id = description.id
      assert_receive %InstanceEvent{kind: :opened, instance: %{id: ^id}}, 10_000
      {:ok, owner, _footprint} = Openings.lookup({:owner, id})
      monitor = Process.monitor(owner)
      %{opening: opening} = :sys.get_state(owner)
      Process.exit(opening, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^owner, {:ended, :killed}}, 10_000
      true = :erlang.resume_process(decision)

      assert Task.await(caller, 20_000) == {:error, :ended}
      refute_received %InstanceEvent{kind: :opened}
      serves_nothing!(description)
    end

    test "for two ids sharing a database open one, and the other is refused before it starts",
         %{dir: dir, suite: suite} do
      first = description(suite, dir)
      second = %{first | id: Instance.new_id()}

      answers =
        queued([fn -> Instances.open(first) end, fn -> Instances.open(second) end], 2)

      assert [{:ok, opened}] = for({:ok, _instance} = opened <- answers, do: opened)
      assert {:error, {:shared, :database}} in answers
      assert Instances.open_instances() == [opened]
    end
  end

  describe "an opening check that fails refuses a third opening, while A and B open beside it serve" do
    test "a file of another schema", %{dir: dir, suite: suite} do
      serving = beside!(suite, dir)
      description = description(suite, Path.join(dir, "c"))
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      sql!(description.database, "UPDATE server_meta SET value = 'other' WHERE key = ?1", [
        Arca.SchemaFingerprint.key()
      ])

      assert {:error, {:wrong_schema, sentence}} = Instances.open(description)
      assert sentence =~ description.database
      serves_nothing!(description, serving)
    end

    test "a file of another CYFR", %{dir: dir, suite: suite} do
      serving = beside!(suite, dir)
      description = description(suite, Path.join(dir, "c"))
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      other = %{description | id: Instance.new_id()}
      assert {:error, :wrong_instance} = Instances.open(other)
      serves_nothing!(other, serving)

      assert [[recorded]] =
               sql!(description.database, "SELECT value FROM server_meta WHERE key = ?1", [
                 Arca.Instance.instance_key()
               ])

      assert recorded == description.id
    end

    test "a keyring that is not the file's", %{dir: dir, suite: suite} do
      seams(claim: false, checks: true, boot_work: false)
      serving = beside!(suite, dir)
      description = description(suite, Path.join(dir, "c"), keyring: keyring("first"))
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      other = %{description | keyring: keyring("second")}
      assert {:error, {:keyring, sentence}} = Instances.open(other)
      assert sentence =~ "not the one this database was sealed with"
      serves_nothing!(other, serving)

      # The file's own keyring opens it again.
      assert {:ok, _instance} = Instances.open(description)
    end

    test "a settings store that cannot be read", %{dir: dir, suite: suite} do
      serving = beside!(suite, dir)
      description = description(suite, Path.join(dir, "c"))
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      sql!(description.database, "DROP TABLE platform_settings")

      assert {:error, {:settings, sentence}} = Instances.open(description)
      assert sentence =~ "platform settings could not be read"
      serves_nothing!(description, serving)
    end

    test "a declared restore that cannot complete keeps its marker for the next opening",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: true)
      serving = beside!(suite, dir)
      description = description(suite, Path.join(dir, "c"))
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      # `cyfr restore` declared it; the transition's first statement then
      # finds no table to answer it.
      sql!(
        description.database,
        "INSERT INTO server_meta (key, value, updated_at) VALUES " <>
          "('restore_pending', 'rst_declared', '2026-12-01T00:00:00Z')"
      )

      sql!(description.database, "DROP TABLE users")

      assert {:error, {:declared_restore, {:restore_refused, :database_error}}} =
               ExUnit.CaptureLog.with_log(fn -> Instances.open(description) end) |> elem(0)

      serves_nothing!(description, serving)

      assert [["rst_declared"]] =
               sql!(description.database, "SELECT value FROM server_meta WHERE key = ?1", [
                 "restore_pending"
               ])
    end
  end

  describe "the setup token" do
    @token String.duplicate("5e", 32)
    @replaced String.duplicate("6f", 32)

    # The file's setup rows, read on a connection of their own: digests
    # alone, never a token.
    defp setup_rows(database),
      do:
        Map.new(
          sql!(
            database,
            "SELECT key, value FROM server_meta WHERE key IN ('setup_current', 'setup_spent')"
          ),
          fn [key, value] -> {key, value} end
        )

    test "the opening writes its description's token as the file's current one, and none leaves none",
         %{dir: dir, suite: suite} do
      description = description(suite, Path.join(dir, "c"), setup_token: @token)
      assert {:ok, instance} = Instances.open(description)
      assert :ok = Sanctum.Newcomer.setup_open(instance, @token)
      :ok = close!(description.id)

      assert setup_rows(description.database) == %{
               "setup_current" => Prima.Digest.sha256_hex(@token)
             }

      assert {:ok, instance} = Instances.open(%{description | setup_token: nil})
      assert {:ok, :none} = Sanctum.Newcomer.setup_state(instance)
      assert {:error, :setup_closed} = Sanctum.Newcomer.setup_open(instance, @token)
    end

    test "a declared restore spends the token current at the opening, the description's own",
         %{dir: dir, suite: suite} do
      seams(claim: true, checks: false, boot_work: true)
      description = description(suite, Path.join(dir, "c"), setup_token: @token)
      assert {:ok, _built} = Instances.open(description)
      :ok = close!(description.id)

      # `cyfr restore` put back a file whose token was unspent, and
      # declared it.
      sql!(
        description.database,
        "INSERT INTO server_meta (key, value, updated_at) VALUES " <>
          "('restore_pending', 'rst_declared', '2026-12-01T00:00:00Z')"
      )

      assert {:ok, instance} =
               ExUnit.CaptureLog.with_log(fn -> Instances.open(description) end) |> elem(0)

      assert {:error, :setup_closed} = Sanctum.Newcomer.setup_open(instance, @token)
      assert {:ok, :spent} = Sanctum.Newcomer.setup_state(instance)
      digest = Prima.Digest.sha256_hex(@token)

      assert setup_rows(description.database) == %{
               "setup_current" => digest,
               "setup_spent" => digest
             }
    end

    test "put_setup_token/2 replaces an open CYFR's token at once; a CYFR not open is refused",
         %{dir: dir, suite: suite} do
      description = description(suite, Path.join(dir, "c"), setup_token: @token)
      assert {:ok, instance} = Instances.open(description)

      assert :ok = Instances.put_setup_token(description.id, @replaced)
      assert {:error, :setup_closed} = Sanctum.Newcomer.setup_open(instance, @token)
      assert :ok = Sanctum.Newcomer.setup_open(instance, @replaced)

      assert {:error, :invalid_token} = Instances.put_setup_token(description.id, "not-a-token")
      assert {:error, :invalid_token} = Instances.put_setup_token(description.id, nil)
      assert :ok = Sanctum.Newcomer.setup_open(instance, @replaced)

      :ok = close!(description.id)
      assert {:error, :not_open} = Instances.put_setup_token(description.id, @token)
    end
  end

  describe "the opening's addresses" do
    test "an opening on other addresses retires the sessions of the old and keeps the new's",
         %{dir: dir, suite: suite} do
      seams(claim: false, checks: true, boot_work: false)
      private = suite.addresses.private

      description =
        description(suite, dir,
          addresses: %{private: private, browser: {:domain, "https://cyfr.example"}}
        )

      assert {:ok, first} = Instances.open(description)

      # The person is made in the opening's own file: test support mints
      # in the CYFR the caller is bound to.
      ctx =
        Arca.Instance.bind(first, fn ->
          Sanctum.Context.build(
            instance: first,
            user_id: "github|https://github.com|opening-#{System.unique_integer([:positive])}",
            email: "opening@example.com",
            provider: "github",
            permissions: [:execute, :read],
            via: :screen
          )
          |> Sanctum.TestContext.issuer!()
        end)

      {:ok, browser} = Sanctum.Session.create(ctx, address: "https://cyfr.example")
      {:ok, at_private} = Sanctum.Session.create(ctx, address: private)
      :ok = close!(description.id)

      # The same addresses: nothing ends.
      assert {:ok, same} = Instances.open(description)
      assert {:ok, _ctx} = Sanctum.Session.load(same, browser.token, :screen)
      :ok = close!(description.id)

      # The browser address moved: what was signed in at the old one ends,
      # and what was signed in at the private address stands.
      moved = %{
        description
        | addresses: %{private: private, browser: {:domain, "https://elsewhere.example"}}
      }

      assert {:ok, opened} = Instances.open(moved)
      assert {:error, :invalid_session} = Sanctum.Session.load(opened, browser.token, :screen)
      assert {:ok, _ctx} = Sanctum.Session.load(opened, at_private.token, :screen)
      :ok = close!(description.id)
    end
  end

  describe "the calls stored before the call log measured a typed value" do
    setup do
      seams(claim: true, checks: true, boot_work: false)
      :ok
    end

    @literal "sk-typed-canary-0123456789"

    # Calls that can hold a typed value, as they were stored: the four that
    # take one, refused ones under an action or a tool nobody declares or
    # under none, and a call that takes none.
    @stored [
      {"connections", "create"},
      {"connections", "update"},
      {"programs", "create"},
      {"programs", "update"},
      {"connections", "add"},
      {"connections", nil},
      {"programs", "install"},
      {"mcp_servers", "create"},
      {"connection", "create"},
      {"storage", "get"}
    ]

    # A call's decision and row as alpha.22 wrote them: the input stored at
    # its start under the names it was typed, the row written again at its
    # end, which moves it and leaves its first bytes in the file.
    defp call!(instance, athanor, tool, action, ended, values \\ %{"X-Key" => @literal}) do
      actor = %{Prima.Actor.in_athanor(instance, athanor) | user_id: "usr_typed"}
      id = Prima.UUID7.generate_id("call")
      now = DateTime.utc_now()
      config = %{"url" => "https://hub.example/mcp", "headers" => values, "env" => values}

      decision =
        Prima.Decision.new(
          call_id: id,
          request_id: "req_typed",
          plane: :external,
          tool: tool,
          action: action,
          inserted_at: now,
          admission: :admitted
        )

      :ok =
        Arca.DecisionLog.append(actor, decision,
          call_log: %{
            id: id,
            request_id: "req_typed",
            user_id: "usr_typed",
            timestamp: now,
            tool: tool,
            action: action,
            via: "screen",
            status: "pending",
            input: Jason.encode!(%{"action" => action, "name" => "hub", "config" => config})
          }
        )

      :ok =
        Arca.DecisionLog.finish(
          actor,
          id,
          if(ended == "error",
            do: %{completion: :failed, completion_class: :internal},
            else: %{completion: :succeeded}
          ),
          call_log: %{status: ended, output: String.duplicate("o", 900)}
        )

      id
    end

    defp call_ids(instance) do
      on_file(instance, fn ->
        Arca.Repo.query!("SELECT id FROM call_logs ORDER BY id").rows |> List.flatten()
      end)
    end

    defp record(instance) do
      on_file(instance, fn -> Arca.ServerMetaStorage.get("call_log_typed_values") end)
    end

    # How many times the literal stands in the file and in what lies beside it.
    defp literals(database) do
      for suffix <- ["", "-wal", "-shm"], reduce: 0 do
        count ->
          case File.read(database <> suffix) do
            {:ok, bytes} -> count + length(:binary.matches(bytes, @literal))
            {:error, :enoent} -> count
          end
      end
    end

    # A file alpha.22 left: its calls stored, its CYFR stopped, and no
    # record of a cleaning, which that release never wrote. Answers how
    # many calls it holds.
    defp before_the_update!(description) do
      {:ok, instance} = Instances.open(description)
      :ok = Arca.Test.SuiteBoot.seed!(instance)
      [living, archived] = athanors(instance)

      on_file(instance, fn ->
        Arca.Repo.query!("UPDATE athanors SET status = 'archived' WHERE id = ?1", [archived])
      end)

      calls =
        for {tool, action} <- @stored,
            athanor <- [living, archived],
            ended <- ["success", "error"],
            values <- [
              %{"X-Key" => @literal, "X-Hub" => "vault:hub"},
              %{"Authorization" => "[REDACTED]"}
            ],
            do: call!(instance, athanor, tool, action, ended, values)

      :ok = close!(description.id)
      sql!(description.database, "DELETE FROM server_meta WHERE key = 'call_log_typed_values'")
      length(calls)
    end

    defp athanors(instance) do
      on_file(instance, fn ->
        Arca.Repo.query!("SELECT id FROM athanors WHERE status = 'active' ORDER BY id LIMIT 2").rows
        |> List.flatten()
      end)
    end

    test "an opening deletes them once, in every athanor, and nothing typed is left in the file " <>
           "or beside it",
         %{dir: dir, suite: suite} do
      description = description(suite, dir)
      stored = before_the_update!(description)
      assert sql!(description.database, "SELECT count(*) FROM call_logs") == [[stored]]
      assert literals(description.database) > 0

      assert {:ok, instance} = Instances.open(description)
      assert call_ids(instance) == []
      assert record(instance) == {:ok, "rebuilt"}
      assert literals(description.database) == 0

      # The decisions, which Activities lists, stay.
      assert %{rows: [[kept]]} =
               on_file(instance, fn ->
                 Arca.Repo.query!(
                   "SELECT count(*) FROM decision_logs WHERE request_id = 'req_typed'"
                 )
               end)

      assert kept == stored

      # A call made since is no old one: the next opening leaves it.
      since = call!(instance, "ath_since", "connections", "update", "success")
      :ok = close!(description.id)
      assert {:ok, next} = Instances.open(description)
      assert call_ids(next) == [since]
      :ok = close!(description.id)
    end

    test "a file that cannot be rebuilt opens all the same, says so, and is rebuilt by a later " <>
           "opening, which deletes nothing more",
         %{dir: dir, suite: suite} do
      description = description(suite, dir)
      _stored = before_the_update!(description)

      # A reader of the file as it was: the log cannot be folded past it.
      {:ok, reader} = Exqlite.Sqlite3.open(description.database)
      :ok = Exqlite.Sqlite3.execute(reader, "BEGIN")
      {:ok, held} = Exqlite.Sqlite3.prepare(reader, "SELECT count(*) FROM call_logs")
      {:ok, _rows} = Exqlite.Sqlite3.fetch_all(reader, held)

      {opened, log} = ExUnit.CaptureLog.with_log(fn -> Instances.open(description) end)
      assert {:ok, instance} = opened
      serving!(instance)
      assert [_before, _after] = String.split(log, "the database was not rebuilt")
      assert log =~ ~r/needs about \d+ MB free/
      assert call_ids(instance) == []
      assert record(instance) == {:ok, "deleted"}
      assert literals(description.database) > 0

      since = call!(instance, "ath_since", "programs", "create", "success", %{})
      :ok = close!(description.id)
      :ok = Exqlite.Sqlite3.release(reader, held)
      :ok = Exqlite.Sqlite3.close(reader)

      assert {:ok, next} = Instances.open(description)
      assert record(next) == {:ok, "rebuilt"}
      assert call_ids(next) == [since]
      assert literals(description.database) == 0
      :ok = close!(description.id)
    end

    test "rows that cannot be deleted refuse the opening with the reason, and the next one deletes them",
         %{dir: dir, suite: suite} do
      description = description(suite, dir)
      stored = before_the_update!(description)

      sql!(
        description.database,
        "CREATE TRIGGER kept BEFORE DELETE ON call_logs BEGIN SELECT RAISE(ABORT, 'kept'); END"
      )

      {refused, _log} = ExUnit.CaptureLog.with_log(fn -> Instances.open(description) end)
      assert {:error, {:call_log, sentence}} = refused

      assert sentence =~
               "the old stored calls could not be deleted: the database refused it (kept"

      serves_nothing!(description)

      assert sql!(description.database, "SELECT count(*) FROM call_logs") == [[stored]]

      assert sql!(
               description.database,
               "SELECT value FROM server_meta WHERE key = 'call_log_typed_values'"
             ) == []

      sql!(description.database, "DROP TRIGGER kept")
      assert {:ok, instance} = Instances.open(description)
      assert call_ids(instance) == []
      :ok = close!(description.id)
    end
  end

  describe "the storage reserve" do
    test "an opening on a depleted filesystem opens, with the reserve latched",
         %{dir: dir, suite: suite} do
      seams(claim: false, checks: false, boot_work: true)

      # A mark above any free space the storage root's filesystem can
      # report: the reading is below it.
      Prima.Test.Env.put_app_env(:cyfr, :storage_reserve_bytes, Bitwise.bsl(1, 62))
      Prima.Test.Env.put_app_env(:cyfr, :storage_reserve_path, nil)
      description = description(suite, dir)

      assert {:ok, instance} =
               ExUnit.CaptureLog.with_log(fn -> Instances.open(description) end) |> elem(0)

      assert Gate.state(instance) == :open
      assert Arca.StorageReserve.depleted?(instance)
      assert {:ok, _ticket} = Gate.admit(instance)
    end
  end
end
