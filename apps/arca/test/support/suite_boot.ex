# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.SuiteBoot do
  @moduledoc """
  What every database app's `test_helper.exs` does before its suite runs,
  in one place: arca's, sanctum's and cyfr's each call `boot!/1` once,
  after their own blocks, with their app's options.

  An umbrella run evaluates each app's helper in one VM, one after
  another, and `ExUnit.after_suite/1` callbacks accumulate there: one
  registered by the first helper runs after every later app's suite too.
  So the storage roots are made by every boot, since the cleanup after the
  previous app's suite removed them, and the cleanup is registered once
  per VM; `boot!/1` refuses to go on when the callback list holds it more
  than once. One `:persistent_term` key holds what the VM's boots leave:
  the roots its first boot made, which that cleanup removes, and the seed
  of the app booted last (`seed!/1`).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @boot_key {__MODULE__, :boot}

  # The suite's CYFR: one id for every run, since the suite's file records
  # the id its first opening was given and refuses every other.
  @instance_id "arcasuitearcasui"

  @doc """
  Prepare the suite's process-wide state and its database.

  Options:

  - `:seed` (required) — a function of an opening committing the athanor
    rows the fixtures name by hand into its file
    (`Arca.Test.Actor.seed_athanors!/1`,
    `Sanctum.TestContext.seed_athanors!/1`), called with the calling
    process bound to that opening (`Arca.Instance.bind/3`). It is kept, so
    a second CYFR opened beside the suite's is seeded with the same local
    ids (`seed!/1`).
  - `:stand_ins` — when true (arca's and sanctum's own builds, which have
    no host), mint the boot identity and install the persistence suite's
    unit locators when nothing has. Default false: in cyfr's suite the
    host's boot has done both.
  - `:seed_templates` — shipped templates under the repository's `seed/`
    copied into the throwaway seed tree, so template reads stay real
    without the suite touching the repository's own tree. Default `[]`.
  """
  @spec boot!(keyword()) :: :ok
  def boot!(opts) when is_list(opts) do
    seed = Keyword.fetch!(opts, :seed)

    if Keyword.get(opts, :stand_ins, false), do: install_stand_ins!()

    # Owned by the test-runner process so it outlives every test and no
    # two tests race to create it. `Prima.Test.SourceTree` fills it lazily.
    Prima.Test.SourceTree.ensure_table()

    {base_path, seed_path} = make_roots!(Keyword.get(opts, :seed_templates, []))

    # The suite's file opened as its CYFR's is: checked for its schema and
    # its id, its pools and writers started (`Arca.Instance`), unless an
    # opening already runs in this VM.
    open_instance!(base_path)

    remember!(base_path, seed_path, seed)

    # The athanor rows the fixtures name by hand, committed once for the run.
    :ok = seed!(instance())
  end

  @doc """
  The after-suite cleanup: removes the two storage roots the first boot
  made, as they were named then. Tests point both keys elsewhere while
  they run (the repository's own `seed/` among those places), and a run
  stopped mid-test would remove whatever the key named at that moment.
  """
  @spec cleanup(term()) :: :ok
  def cleanup(_suite_result) do
    %{roots: {base_path, seed_path}} = :persistent_term.get(@boot_key)
    File.rm_rf(base_path)
    File.rm_rf(seed_path)
    :ok
  end

  @doc """
  Commit the suite's seed (`boot!/1`'s `:seed`) into `instance`'s file:
  the suite's own at boot, and a second CYFR's opened beside it, which so
  holds the same local ids under its own CYFR. The seed runs bound to
  `instance`; it commits outside every sandbox.
  """
  @spec seed!(Prima.Instance.t()) :: :ok
  def seed!(%Prima.Instance{} = instance) do
    %{seed: seed} = :persistent_term.get(@boot_key)

    case Arca.Instance.bind(instance, fn -> seed.(instance) end) do
      {:error, :instance_closed} -> raise "the CYFR #{instance.id} to seed has no opening running"
      _seeded -> :ok
    end
  end

  @doc """
  The opening of the suite's CYFR that runs now: the instance every
  fixture's actor and context acts in, and the one a test's process is
  bound to (`Arca.Test.Sandbox.start_owner!/1`). Raises when none is open.
  """
  @spec instance() :: Prima.Instance.t()
  def instance do
    case Arca.Instance.lookup(@instance_id) do
      {:ok, instance} -> instance
      :none -> raise "the suite's CYFR #{@instance_id} has no opening running"
    end
  end

  @doc """
  The activation of the opening that runs now: the owner a case takes the
  lease under, as the opening's own lease process does, since a slot of
  any other activation is not the opening's
  (`Arca.ControlPlane.member_slot/1`).
  """
  @spec activation() :: Prima.Instance.activation()
  def activation, do: instance().activation

  @doc "The id of the suite's CYFR, which its file records."
  @spec instance_id() :: Prima.Instance.id()
  def instance_id, do: @instance_id

  @doc """
  The local storage root of the suite's CYFR, as the test configuration
  names it (`config :arca, Arca.Test.SuiteBoot, storage: {:local, root}`,
  read by test support alone).
  """
  @spec storage_root() :: Path.t()
  def storage_root do
    {:local, root} = Application.fetch_env!(:arca, __MODULE__)[:storage]
    root
  end

  @doc """
  The opening `boot!/1` starts: the suite's CYFR under a new activation,
  on the file and the storage root the test configuration names.
  """
  @spec opening(Path.t()) :: {Prima.Instance.t(), Arca.Instance.Target.t()}
  def opening(root \\ storage_root()) do
    instance = %Prima.Instance{id: @instance_id, activation: Prima.Instance.new_activation()}

    target = %Arca.Instance.Target{
      database: Application.fetch_env!(:arca, Arca.Repo)[:database],
      storage: {:local, root}
    }

    {instance, target}
  end

  @doc """
  Start `opening` under the `:arca` application's supervisor, so it
  outlives every test, and put its pool in the sandbox's manual mode:
  every connection is lent by a test's sandbox owner.
  """
  @spec start_opening!({Prima.Instance.t(), Arca.Instance.Target.t()}) :: :ok
  def start_opening!({instance, _target} = opening) do
    case Supervisor.start_child(Arca.Supervisor, {Arca.Instance, opening}) do
      {:ok, _pid} -> :ok
      refused -> raise "the suite's file was refused: #{inspect(refused)}"
    end

    manual!(instance)
  end

  @doc """
  Put the main pool of `instance`'s opening in the sandbox's manual mode.
  Every connection is lent by a test's sandbox owner, and never taken by a
  process on its own: in the pool's default automatic mode a process no
  test allowed (the decision log's writer, spawned from an asynchronous
  test) is handed a real connection and its rows commit for the tests
  after it to see.
  """
  @spec manual!(Prima.Instance.t()) :: :ok
  def manual!(%Prima.Instance{} = instance) do
    {:ok, pool} = Arca.Instance.pool(instance)
    :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :manual)
  end

  @doc """
  Stop the opening the `:arca` application's supervisor runs, so a case
  can start its own; `start_opening!/1` puts one back.
  """
  @spec stop_opening!() :: :ok
  def stop_opening! do
    case Supervisor.terminate_child(Arca.Supervisor, Arca.Instance) do
      :ok -> :ok = Supervisor.delete_child(Arca.Supervisor, Arca.Instance)
      {:error, :not_found} -> :ok
    end
  end

  @doc """
  Make the running opening this suite's own for the calling module, from
  its `setup_all`. In an umbrella's VM the host application is running
  when this suite starts, and the opening of the suite's file is the
  host's, under a supervisor that opens the file again whenever its
  opening ends: a case that stops the opening to start one of its own
  would race it. So the host's application stops for the module, this
  suite's opening starts in its place, and afterwards the application
  starts again, which opens the file again. What puts it back is
  registered (`ExUnit.Callbacks.on_exit/1`) before anything stops, so it
  runs however the stop or the start ends. Where the opening is already
  this suite's, nothing changes.
  """
  @spec own_opening!() :: :ok
  def own_opening! do
    case host_of_opening() do
      nil ->
        :ok

      host ->
        on_exit(fn ->
          :ok = stop_opening!()
          {:ok, _started} = Application.ensure_all_started(host)
          manual!(instance())
        end)

        :ok = Application.stop(host)
        :ok = start_opening!(opening())
    end
  end

  # The application whose supervisor runs the opening, when it is not
  # `:arca`'s own: the umbrella's host.
  defp host_of_opening do
    with {:ok, instance} <- Arca.Instance.lookup(@instance_id),
         pid when is_pid(pid) <- Arca.Instance.whereis(instance, Arca.Instance),
         {:ok, host} when host != :arca <- :application.get_application(pid) do
      host
    else
      _suites -> nil
    end
  end

  @doc "How many times the cleanup is registered in this VM: 1 after any boot."
  @spec cleanups() :: non_neg_integer()
  def cleanups do
    cleanup = &__MODULE__.cleanup/1
    :ex_unit |> Application.get_env(:after_suite, []) |> Enum.count(&(&1 == cleanup))
  end

  defp open_instance!(base_path) do
    case Arca.Instance.lookup(@instance_id) do
      :none -> start_opening!(opening(base_path))
      {:ok, instance} -> manual!(instance)
    end
  end

  # Independent app suites have no host: preserve an umbrella boot's
  # identity, and install the unit locators only when nothing has. An
  # umbrella run's boot installed the entry domain's locators and
  # keeps them; a build of the contracts and the persistence app alone
  # has no entry domain, and installs the suite's stand-ins.
  defp install_stand_ins! do
    try do
      Prima.Boot.id()
    rescue
      Prima.Boot.NotInitializedError -> Prima.Boot.mint()
    end

    try do
      Arca.Storage.UnitLocator.impl!()
    rescue
      Arca.Storage.UnitLocator.NotInstalledError ->
        Arca.Storage.UnitLocator.install!(Arca.Test.UnitLocator.locators())
    end

    :ok
  end

  # The throwaway storage roots `config/test.exs` names: the tenant root,
  # and a seed tree with an empty bundle plus the templates asked for.
  defp make_roots!(templates) do
    base_path = storage_root()
    File.mkdir_p!(base_path)

    seed_path = Application.fetch_env!(:arca, :seed_path)
    File.mkdir_p!(Path.join(seed_path, hd(Prima.EntryPath.base_prefix())))

    for template <- templates do
      File.cp_r!(Path.join(repository_seed(), template), Path.join(seed_path, template))
    end

    {base_path, seed_path}
  end

  defp repository_seed, do: Path.expand("../../../../seed", __DIR__)

  # The VM's first boot registers the cleanup of the roots it made; every
  # boot records its app's seed beside them.
  defp remember!(base_path, seed_path, seed) do
    roots =
      case :persistent_term.get(@boot_key, nil) do
        nil ->
          ExUnit.after_suite(&__MODULE__.cleanup/1)
          {base_path, seed_path}

        %{roots: roots} ->
          roots
      end

    :persistent_term.put(@boot_key, %{roots: roots, seed: seed})

    case cleanups() do
      1 -> :ok
      count -> raise "the suite's storage cleanup is registered #{count} times in this VM"
    end
  end
end
