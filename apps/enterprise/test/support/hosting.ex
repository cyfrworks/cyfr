# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Test.Hosting do
  @moduledoc """
  The hosting tree for one test: a data root and a host state of the
  test's own, the tree started on them, the hosting resolver installed,
  and everything put back at the test's exit.

  The tree, the resolver, the openings and the application environment
  are the BEAM's: a test that uses this module runs with `async: false`.

  ## The SQL sandbox and a hosted opening

  The suite's configuration puts every opening's pool on
  `Ecto.Adapters.SQL.Sandbox` (`config/test.exs`), whose mode starts
  automatic. Only the suite's own CYFR is turned manual
  (`Arca.Test.SuiteBoot.manual!/1`), so every connection to its file is
  lent by a test's owner and rolled back. A hosted CYFR opened mid-test,
  by the resolver, the waker or the operator, gets a fresh pool and is
  left in the automatic mode: every process of its opening, its owner's
  checks, its participants and the test's own calls bound to it, checks
  out a connection of its own and commits, as `Cyfr.Test.Instances`'s B
  opens and seeds. Nothing is rolled back and nothing needs to be: the
  file lies in the test's own folder, which is removed at its exit, and
  the next test makes another. So a test needs no owner to use a hosted
  CYFR.

  `checkout!/1` is for a test that wants the suite's semantics on one
  hosted CYFR (every process on one connection, the test's writes rolled
  back): it takes a shared owner on that opening's pool
  (`Arca.Test.Sandbox.owner!/2`). Taking it checks in every connection
  the opening's processes hold, so it is taken while the opening is
  quiet, right after it opens. At the test's exit the owner is released
  and the pool put back in the automatic mode, before the opening is
  stopped, so its close still has connections.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, stop_supervised!: 1]

  alias Cyfr.Instances.{Resolver, Route}

  @tree Enterprise.Hosting.Supervisor
  @resolver Enterprise.Hosting.Resolver

  @doc """
  Start the hosting tree for the calling test on a fresh folder under
  the suite's test run root, its data root and host state set in the
  application environment, and answer them. The hosting resolver is
  installed for the test. At the test's exit the tree stops, every
  opening of a CYFR under the data root is stopped, the resolver the test
  found is put back and the folder removed.
  """
  @spec start!(keyword()) :: %{data_root: Path.t(), host_state: Path.t()}
  def start!(opts \\ []) when is_list(opts) do
    Keyword.validate!(opts, [])

    folder =
      Path.join(
        Path.dirname(Arca.Test.SuiteBoot.storage_root()),
        "hosting-#{System.unique_integer([:positive])}"
      )

    data_root = Path.join(folder, "data")
    host_state = Path.join(folder, "host")

    # Registered first, so it runs last: after the tree has stopped and
    # every other exit of the test has run.
    on_exit(fn ->
      stop_openings(data_root)
      File.rm_rf!(folder)
    end)

    Prima.Test.Env.put_app_env(:enterprise, :data_root, data_root)
    Prima.Test.Env.put_app_env(:cyfr, :host_state_path, host_state)
    install_resolver()

    _tree = start_supervised!(tree_spec(data_root, host_state))
    %{data_root: data_root, host_state: host_state}
  end

  # The hosting resolver for the test, the one it found put back at its
  # exit, as `Cyfr.Test.Instances.route_hosts!/0` installs its own.
  defp install_resolver do
    if Code.ensure_loaded?(@resolver) do
      previous = :persistent_term.get({Resolver, :impl}, :not_installed)

      on_exit(fn ->
        case previous do
          :not_installed -> Resolver.reset()
          module -> Resolver.install!(module)
        end
      end)

      _installed = Resolver.install!(@resolver)
    end

    :ok
  end

  @doc """
  The tree stopped and started again on the same folder, the openings
  left running: the next start of the hosting application, as the suite
  can make one.
  """
  @spec restart!() :: :ok
  def restart! do
    :ok = stop_supervised!(@tree)

    _tree =
      start_supervised!(
        tree_spec(
          Application.fetch_env!(:enterprise, :data_root),
          Application.fetch_env!(:cyfr, :host_state_path)
        )
      )

    :ok
  end

  defp tree_spec(data_root, host_state),
    do: {@tree, data_root: data_root, host_state: host_state}

  @doc "The proxy listener's route to `https://<label>.hosting.test`."
  @spec route(String.t()) :: Route.t()
  def route(label) when is_binary(label), do: Route.new(:proxy, host(label))

  defp host(label), do: label <> ".hosting.test"

  @doc """
  A shared sandbox owner on the live opening of the CYFR `id` for the
  calling test (the moduledoc's "The SQL sandbox and a hosted opening"),
  released at the test's exit with the pool put back in the automatic
  mode. Answers the owner.
  """
  @spec checkout!(String.t()) :: pid()
  def checkout!(id) when is_binary(id) do
    {:ok, instance} = Cyfr.Instances.fetch(id)
    {:ok, pool} = Arca.Instance.pool(instance)

    # Registered before the owner's release, so it runs after it.
    on_exit(fn ->
      try do
        :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :auto)
      catch
        # The opening's pool stopped with it.
        :exit, _gone -> :ok
      end
    end)

    Arca.Test.Sandbox.owner!(instance, %{})
  end

  @doc """
  Make the CYFR `id`'s database at its place, built and recording its id,
  as the operator's create makes it (`Arca.Instance.Offline.create/2`),
  for a row a start's recovery must find healthy.
  """
  @spec make_file!(String.t()) :: :ok
  def make_file!(id) when is_binary(id), do: :ok = Arca.Instance.Offline.create(target(id), id)

  @doc """
  Seed the closed CYFR `id`'s file with the suite's athanors
  (`Sanctum.TestContext.seed_athanors!/1`), written through
  `Arca.Instance.Offline.with_file/3` as a closed file is written offline.
  """
  @spec seed!(String.t()) :: :ok
  def seed!(id) when is_binary(id) do
    {:ok, :ok} =
      Arca.Instance.Offline.with_file(target(id), id, fn instance, _slot ->
        Sanctum.TestContext.seed_athanors!(instance)
      end)

    :ok
  end

  defp target(id) do
    places = Enterprise.Hosting.Layout.places(id)
    %Arca.Instance.Target{database: places.database, storage: {:local, places.storage}}
  end

  @doc """
  Set `fun` to run when the code reaches `step` (`Enterprise.Hosting.Step`)
  for the calling test, cleared at its exit.
  """
  @spec step!(Enterprise.Hosting.Step.step(), (Enterprise.Hosting.Step.step() -> term())) :: :ok
  def step!(step, fun) when is_function(fun, 1) do
    unless step in Enterprise.Hosting.Step.steps(),
      do: raise(ArgumentError, "#{inspect(step)} is not a hosting step")

    key = Enterprise.Hosting.Step.key()
    hooks = :persistent_term.get(key, %{})
    Prima.Test.Env.put_persistent_term(key, Map.put(hooks, step, fun))
    :ok
  end

  # Every opening of a CYFR whose database lies under `data_root`, stopped
  # as the server's stop stops it.
  # An opening the tree's Waker asked for just before the tree stopped is
  # decided in the core's opener, outside the tree, and would start its
  # owner after this list was read, making the file afresh in the folder
  # being removed. Each decision under way is awaited first: it ends once
  # its owner is registered, so the list below holds it.
  defp stop_openings(data_root) do
    for {_id, {decision, _waiting}} <- :sys.get_state(Cyfr.Instances.Opener) do
      ref = Process.monitor(decision)

      receive do
        {:DOWN, ^ref, :process, ^decision, _reason} -> :ok
      after
        30_000 -> raise "an opening decided at the test's exit did not end in 30 s"
      end
    end

    root = Path.split(Path.expand(data_root))

    for {_id, owner, %{places: places}} <- Cyfr.Instances.Registry.live(:owner),
        {:local, segments} = Keyword.fetch!(places, :database),
        List.starts_with?(segments, root) do
      opening = Cyfr.Instances.Owner.instance(owner)

      stop_opening!(owner, fn ->
        DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)
      end)

      end_fills(opening)
    end

    :ok
  end

  @doc """
  Stop the opening whose owner is `owner` by `stop`, a function that
  stops or kills it, and answer once every process the owner started has
  ended: until then its file may still be open and written.

  The suite's config puts an opening's pool on the SQL sandbox
  (`config/test.exs`), whose ownership manager does not trap exits, so an
  opening's stop ends it at once and returns while the connection pool it
  started still closes the pool's connections in its own terminate, each
  folding the write-ahead log and removing `-wal` and `-shm`. Each process
  with the owner among its ancestors is monitored before `stop` runs, and
  awaited after it.
  """
  @spec stop_opening!(pid(), (-> term())) :: :ok
  def stop_opening!(owner, stop) when is_pid(owner) and is_function(stop, 0) do
    tree = monitor_tree(owner)
    _ = stop.()
    await_ended(tree)
  end

  defp monitor_tree(owner) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        owner in Keyword.get(dictionary, :"$ancestors", []),
        do: {pid, Process.monitor(pid)}
  end

  defp await_ended(tree) do
    for {pid, ref} <- tree do
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        30_000 -> raise "a process of a stopped opening did not end in 30 s"
      end
    end

    :ok
  end

  # A background fill of a stopped opening runs on under the core's
  # supervisor and writes into the CYFR's folder (an athanor's staging),
  # so the folder is removed only once each has ended, as an operator's
  # close ends them. Stopped first, the opening starts no fill after this.
  defp end_fills({:ok, opening}), do: Compendium.Provisioning.quiesce(opening)
  defp end_fills(_not_served), do: :ok
end
