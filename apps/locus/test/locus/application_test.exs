# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.ApplicationTest do
  @moduledoc """
  What a Locus node starts, and when it refuses to: a node serves backends
  or nothing by the key it holds; one started by cyfr-locus starts its
  one client before every role it serves; one that serves backends does
  so under cyfr-locus, or, in a build that does not know the direct
  launcher (every build but the test environment's), not at all.
  """

  # Replaces the logger's level and default formatter for one test.
  use ExUnit.Case, async: false

  alias Locus.Application, as: App

  @release_launcher nil
  @none %{backends: false}
  @backends %{backends: true}
  # The count of the output the role holds (`Locus.Output`), before the
  # role's children.
  @backends_output [{Locus.Output, :backends}]

  @backends_children [
    Locus.Backends.Owners,
    DynamicSupervisor,
    Locus.Backends.LeaseSweeper,
    Bandit
  ]

  defp ids(children) do
    Enum.map(children, fn
      {Locus.Output, role} -> {Locus.Output, role}
      {module, _opts} -> module
      %{id: id} -> id
      module when is_atom(module) -> module
    end)
  end

  test "a node that holds no key serves nothing, whoever started it" do
    assert ids(App.children(@none, false)) == []
    assert ids(App.children(@none, true)) == [Locus.Keeper]
    assert ids(App.children(@none, false, @release_launcher)) == []
  end

  test "a node that serves under cyfr-locus starts the keeper's client before the services that depend on it" do
    for launcher <- [Locus.Executor.direct_launcher(), @release_launcher] do
      assert ids(App.children(@backends, true, launcher)) ==
               [Locus.Keeper | @backends_output] ++ @backends_children
    end
  end

  test "the backends children are the owners, the backend supervisor, the tick and the listener" do
    assert [
             {Locus.Backends.Owners, owners},
             {DynamicSupervisor, supervisor},
             {Locus.Backends.LeaseSweeper, sweeper},
             {Bandit, listener}
           ] = Locus.Backends.children()

    assert owners[:name] == Locus.Backends.Owners
    assert supervisor[:name] == Locus.Backends.BackendSupervisor
    assert sweeper[:owners] == Locus.Backends.Owners
    assert listener[:plug] == Locus.Backends.Service
    assert listener[:ip] == Locus.Config.backends_bind()
    assert listener[:port] == Locus.Config.backends_port()
    assert listener[:http_2_options] == [enabled: false]
  end

  test "serving without cyfr-locus refuses the boot wherever the direct launcher is unknown" do
    assert_raise RuntimeError,
                 ~r/every backend only through cyfr-locus.*fd 3 is not that channel.*`cyfr-locus serve --role backends:… --pool backends:… --/s,
                 fn -> App.children(@backends, false, @release_launcher) end

    # The test build knows the launcher, and serves through it.
    assert Locus.Executor.direct_launcher() == Locus.DirectLauncher
    assert ids(App.children(@backends, false)) == @backends_output ++ @backends_children
  end

  test "the backends service's nonce table exists before the tree, owned by the application" do
    children =
      for {_id, pid, _type, _modules} <- Supervisor.which_children(Locus.Supervisor), do: pid

    table = Locus.Backends.Service.Nonces
    assert :ets.whereis(table) != :undefined
    # Neither a listener's restart nor the tree's forgets what it holds.
    owner = :ets.info(table, :owner)
    refute owner in children
    refute owner == Process.whereis(Locus.Supervisor)
  end

  test "the running tree restarts nothing" do
    # OTP's supervisor state record: {:state, name, strategy, children,
    # dynamics, intensity, ...}.
    state = :sys.get_state(Locus.Supervisor)
    assert {elem(state, 2), elem(state, 5)} == {:one_for_one, 0}
  end

  test "the keeper's client ending ends the node's tree, once, and nothing of it starts again" do
    holder = Locus.Keeper
    test = self()

    # A backends node's tree as it ships, under cyfr-locus: its children's
    # specs and order and its supervisor's options, each child's start
    # alone replaced by a stand-in that says it started.
    tree = for spec <- App.children(@backends, true), do: stand_in(spec, test)
    {:ok, root} = Supervisor.start_link(tree, App.tree_options())
    Process.unlink(root)
    down = Process.monitor(root)
    started = started(%{})
    assert Map.has_key?(started, holder)

    Process.exit(Map.fetch!(started, holder), :kill)

    assert_receive {:DOWN, ^down, :process, ^root, _reason},
                   5_000,
                   "the tree to end with #{inspect(holder)}"

    refute_received {:started, _id, _pid}
    refute_received {:DOWN, ^down, :process, ^root, _again}
  end

  # A child of the shipped tree with its start replaced.
  defp stand_in(spec, test) do
    spec = Supervisor.child_spec(spec, [])
    %{spec | start: {__MODULE__, :start_stand_in, [test, spec.id]}}
  end

  @doc false
  def start_stand_in(test, id) do
    {:ok, pid} = Agent.start_link(fn -> :ok end)
    send(test, {:started, id, pid})
    {:ok, pid}
  end

  # Every stand-in that said it started, by its child's id: a supervisor
  # starts its children before its start returns, so each has said so.
  defp started(acc) do
    receive do
      {:started, id, pid} -> started(Map.put(acc, id, pid))
    after
      0 -> acc
    end
  end

  test "the log level and format the settings name are the logger's once applied" do
    level = Logger.level()
    {:ok, %{formatter: formatter}} = :logger.get_handler_config(:default)

    on_exit(fn ->
      Logger.configure(level: level)
      :logger.update_handler_config(:default, :formatter, formatter)
      Application.delete_env(:locus, :log_level)
      Application.delete_env(:locus, :log_format)
    end)

    Application.put_env(:locus, :log_level, :error)
    Application.put_env(:locus, :log_format, :json)
    assert :ok = App.configure_logging()

    assert Logger.level() == :error
    assert {:ok, %{formatter: {Logger.Formatter, config}}} = :logger.get_handler_config(:default)
    assert inspect(config) =~ "Prima.JsonFormatter"

    # Text leaves the handler's formatter as it was configured.
    :logger.update_handler_config(:default, :formatter, formatter)
    Application.put_env(:locus, :log_format, :text)
    assert :ok = App.configure_logging()
    assert {:ok, %{formatter: ^formatter}} = :logger.get_handler_config(:default)
  end
end
