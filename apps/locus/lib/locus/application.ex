# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Application do
  @moduledoc """
  A Locus node's supervision tree.

  Every boot of this release is a service node serving backends. The
  builds role and the runtime role are no boot of this release:
  cyfr-locus runs each as a role of its own (`cyfr-locus role builds`,
  `cyfr-locus role runtime`, `apps/locus/keeper`), and the runtime's
  runners are the runner program (`apps/locus/runner`).

  A service node serves backends when it holds a backends key
  (`Locus.Config.backends_key/0`). The `locus` release holds one, since
  its boot refuses without it (`config/locus_runtime.exs`). A node whose
  environment was never read serves none (the test suite). A `mix` boot
  from the umbrella root is given none: it runs CYFR alone.

  A node that serves runs every backend through cyfr-locus, each under a
  uid and a memory bound of its own, so serving without the keeper's
  channel refuses the boot. The test build alone serves without it,
  through the direct launcher its test support compiles
  (`Locus.Executor.direct_launcher/0`), which no other build compiles: no
  setting of a release reaches it.

  The tree starts, in dependency order: the one client of cyfr-locus
  (`Locus.Keeper`) when this node was started by it, then, when backends
  are served, the count of the output the role holds (`Locus.Output`)
  and the backends service's children (`Locus.Backends.children/0`).

  Nothing in it is restarted (`tree_options/0`, the options of
  `Locus.Supervisor`): a child's exit, for any reason, ends the tree, and
  with it the application and the release. The client holds the account
  of what cyfr-locus holds for this node, and every other process of the
  tree holds a part of it or a connection that does; one started again
  would begin with an empty account while cyfr-locus, which sees no close
  (the client reads a duplicate of fd 3, and the node still holds fd 3
  itself), still held every spawn of the first, so every session those
  spawns served would be lost without their uids, places or memory given
  back. The node's end is what cyfr-locus reads as its client gone: it
  retires every spawn it holds, and the node started after it begins with
  a true account.
  """

  use Application

  @impl true
  def start(_type, _args) do
    # Before anything logs, so that a node's log events have their stack
    # frames reduced to their arity from the first (`Prima.LogFilter`).
    :ok = Prima.LogFilter.install()

    roles = node_roles(Application.get_all_env(:locus))
    keeper? = Locus.Keeper.channel_inherited?()
    :ok = release_logging(roles)

    # The nonces the backends service has seen, made before the tree so its
    # listener finds its table from its first request.
    :ok = Locus.Backends.init_nonces()

    Supervisor.start_link(children(roles, keeper?), [name: Locus.Supervisor] ++ tree_options())
  end

  @doc """
  The options `Locus.Supervisor` is started with beside its name: it
  restarts no child, so a child's exit ends the node.
  """
  @spec tree_options() :: [Supervisor.init_option()]
  def tree_options, do: [strategy: :one_for_one, max_restarts: 0]

  @typedoc "Which roles a service node serves."
  @type roles :: %{backends: boolean()}

  @doc false
  # The roles a node whose `:locus` application environment is `env`
  # serves: backends with a backends key.
  @spec node_roles(keyword()) :: roles()
  def node_roles(env) when is_list(env),
    do: %{backends: Keyword.get(env, :backends_key) != nil}

  @doc false
  # The release's one log setting, applied on a release node whatever role
  # it serves. `config/locus_runtime.exs` is the only writer of
  # `:log_level` and it writes it on every boot it lets through, so the key
  # is set exactly when this is a release boot. A `mix` boot or the test
  # suite never reads that file and keeps the logger its config files set.
  @spec release_logging(roles()) :: :ok
  def release_logging(roles) do
    if served?(roles) and Application.fetch_env(:locus, :log_level) != :error,
      do: configure_logging(),
      else: :ok
  end

  defp served?(%{backends: backends?}), do: backends?

  @doc """
  The children of `Locus.Supervisor` for a node that serves `roles`,
  started by cyfr-locus or not, under the direct launcher this build has
  (`Locus.Executor.direct_launcher/0`, `nil` in every build but the test
  one's). Serving backends without the keeper and without a direct
  launcher raises: the boot is refused.
  """
  @spec children(roles(), boolean(), module() | nil) :: [
          Supervisor.child_spec() | {module(), keyword()} | module()
        ]
  def children(roles, keeper?, direct_launcher \\ Locus.Executor.direct_launcher())

  def children(%{backends: true} = roles, false = _keeper?, direct_launcher) do
    if direct_launcher do
      served(roles, [])
    else
      raise "[Locus] FATAL: a Locus server runs every backend only through " <>
              "cyfr-locus, which starts it with its channel on fd 3 (KEEPER_CHANNEL); fd 3 " <>
              "is not that channel. Start the release through `cyfr-locus serve " <>
              pool(:backends) <> " -- /app/bin/locus start` (the image's entrypoint)."
    end
  end

  def children(roles, keeper?, _direct_launcher) do
    served(roles, if(keeper?, do: [Locus.Keeper], else: []))
  end

  defp served(%{backends: backends?}, children) do
    children ++
      if(backends?, do: [{Locus.Output, :backends} | Locus.Backends.children()], else: [])
  end

  # The `--role` and `--pool` arguments of a role served under the
  # launcher, named as the role table names it.
  defp pool(name) do
    role = Prima.LocusRoles.role!(name)
    "--role #{role.name}:… --pool #{role.pool}:…"
  end

  @doc false
  # The level and format `LOCUS_LOG_*` name, the node's whichever role it
  # serves, applied where the environment was read; the format replaces
  # only the default handler's, keeping the metadata roster the release was
  # configured with.
  def configure_logging do
    Logger.configure(level: Locus.Config.log_level())

    with {_module, _function} = format <- Locus.Config.log_formatter() do
      formatter =
        :logger
        |> Application.get_env(:default_formatter, [])
        |> Keyword.put(:format, format)
        |> Logger.Formatter.new()

      :logger.update_handler_config(:default, :formatter, formatter)
    end

    :ok
  end
end
