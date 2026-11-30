# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Application do
  @moduledoc """
  A Locus node's supervision tree.

  Every boot of this release is a service node serving builds, backends or
  both. The runtime role is no boot of this release: cyfr-locus runs it as
  a role of its own (`cyfr-locus role runtime`, `apps/locus/keeper`), and
  its runners are the runner program (`apps/locus/runner`).

  A service node serves each role whose key it holds: builds with a builds
  key (`Locus.Config.request_key/0`), backends with a backends key
  (`Locus.Config.backends_key/0`). The `locus` release holds at least
  one, since its boot refuses without either (`config/locus_runtime.exs`).
  A node whose environment was never read serves none (the test suite). A
  `mix` boot from the umbrella root is given none: it runs CYFR alone.

  A node that serves runs every build and backend through cyfr-locus,
  each under a uid and a memory bound of its own, so serving without the
  keeper's channel refuses the boot. The test build alone serves without
  it, through the direct launcher its test support compiles
  (`Locus.Executor.direct_launcher/0`), which no other build compiles: no
  setting of a release reaches it.

  The tree starts, in dependency order: the build slots, the one client
  of cyfr-locus (`Locus.Keeper`) when this node was started by it, the
  count of the output each role it serves holds (`Locus.Output`), and no
  other role's, the builds service's listener when builds are served, and
  the backends service's children (`Locus.Backends.children/0`) when
  backends are.

  Nothing in it is restarted (`tree_options/0`, the options of
  `Locus.Supervisor`): a child's exit, for any reason, ends the tree, and
  with it the application and the release. The client and the build
  slots hold the account of what cyfr-locus holds for this node, and
  every other role's process holds a part of it or a connection that
  does; one started again would begin with an empty account while
  cyfr-locus, which sees no close (the client reads a duplicate of fd 3,
  and the node still holds fd 3 itself), still held every spawn of the
  first, so every session and build those spawns served would be lost
  without their uids, places or memory given back. The node's end is what
  cyfr-locus reads as its client gone: it retires every spawn it holds,
  and the node started after it begins with a true account.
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

    # The nonces each service has seen, made before the tree so each
    # listener finds its table from its first request.
    :ok = Locus.BuilderService.init_nonces()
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
  @type roles :: %{builds: boolean(), backends: boolean()}

  @doc false
  # The roles a node whose `:locus` application environment is `env`
  # serves: builds with a builds key, backends with a backends key.
  @spec node_roles(keyword()) :: roles()
  def node_roles(env) when is_list(env),
    do: %{
      builds: Keyword.get(env, :request_key) != nil,
      backends: Keyword.get(env, :backends_key) != nil
    }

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

  defp served?(%{builds: builds?, backends: backends?}), do: builds? or backends?

  @doc """
  The children of `Locus.Supervisor` for a node that serves `roles`,
  started by cyfr-locus or not, under the direct launcher this build has
  (`Locus.Executor.direct_launcher/0`, `nil` in every build but the test
  one's). Serving builds or backends without the keeper and without a
  direct launcher raises: the boot is refused.
  """
  @spec children(roles(), boolean(), module() | nil) :: [
          Supervisor.child_spec() | {module(), keyword()} | module()
        ]
  def children(roles, keeper?, direct_launcher \\ Locus.Executor.direct_launcher())

  def children(
        %{builds: builds?, backends: backends?} = roles,
        false = _keeper?,
        direct_launcher
      )
      when builds? or backends? do
    if direct_launcher do
      served(roles, [build_slots()])
    else
      raise "[Locus] FATAL: a Locus server runs every build and every backend only through " <>
              "cyfr-locus, which starts it with its channel on fd 3 (KEEPER_CHANNEL); fd 3 " <>
              "is not that channel. Start the release through `cyfr-locus serve " <>
              pools(roles) <> " -- /app/bin/locus start` (the image's entrypoint)."
    end
  end

  def children(roles, keeper?, _direct_launcher) do
    served(roles, [build_slots()] ++ if(keeper?, do: [Locus.Keeper], else: []))
  end

  defp served(%{builds: builds?, backends: backends?} = roles, children) do
    children ++
      for(role <- [:builds, :backends], Map.fetch!(roles, role), do: {Locus.Output, role}) ++
      if(builds?, do: [listener()], else: []) ++
      if(backends?, do: Locus.Backends.children(), else: [])
  end

  # The `--role` and `--pool` arguments of each role served under the
  # launcher, each named as the role table names it.
  defp pools(%{builds: builds?, backends: backends?}) do
    [if(builds?, do: :builds), if(backends?, do: :backends)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(" ", &pool/1)
  end

  defp pool(name) do
    role = Prima.LocusRoles.role!(name)
    "--role #{role.name}:… --pool #{role.pool}:…"
  end

  @doc """
  The build slots, `Locus.BuildSlots`: one `Prima.Slots` instance keyed by a
  request's `athanor_id`, whose one cap, `Locus.Config.max_concurrent/0`,
  is read once at boot and bounds every athanor's builds and each one's
  alike: one athanor may hold every slot. A build past it is refused, never
  queued: a backlog of multi-minute builds behind a waiting caller helps
  nobody.
  The connection serving a build holds its slot and names the slots the
  heir of the build's run, so a connection that dies gives the slot back
  once the executor holds nothing of the run (`Locus.Executor.fence/1`).
  """
  @spec build_slots() :: {Prima.Slots, [Prima.Slots.option()]}
  def build_slots do
    {Prima.Slots,
     name: Locus.BuildSlots,
     max: Locus.Config.max_concurrent(),
     key_max: Locus.Config.max_concurrent(),
     child_reserve: 0,
     policy: :reject,
     fence: {Locus.Executor, :fence, []}}
  end

  @doc """
  The builds service's listener on the address `Locus.Config` names, or on
  `opts` (`:ip`, `:port`) in its place: HTTP/1.1 alone, so a connection
  carries one request at a time and its socket is the one the service asks
  about its peer. In compose the container sits on the builds network
  alone, so every interface is that network; elsewhere `LOCUS_BUILDS_BIND`
  names the one address to listen on.
  """
  @spec listener(keyword()) :: {module(), keyword()}
  def listener(opts \\ []) do
    {Bandit,
     Keyword.merge(
       [
         plug: Locus.BuilderService,
         ip: Locus.Config.bind(),
         port: Locus.Config.port(),
         http_2_options: [enabled: false]
       ],
       opts
     )}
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
