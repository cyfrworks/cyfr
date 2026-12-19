# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Instances do
  @moduledoc """
  Two CYFRs in one BEAM, for a test that proves what one of them reaches
  of the other.

  A is the suite's own opening (`a/0`, `Arca.Test.SuiteBoot.instance/0`).
  B is opened beside it by `open_b!/1`, through the owner of the openings
  (`Cyfr.Instances.open/1`), as the boot opens A: its own file and
  storage root in a folder of its own, and its own keyring, under another
  CYFR id, seeded by the suite's own seed (`Arca.Test.SuiteBoot.seed!/1`)
  with **identical local ids** — the athanors, people and rows A's
  fixtures name by hand are in B's file under the same ids — so a test
  that finds B's row from A's side, or A's from B's, has crossed a CYFR
  and not an id. B is closed and its folder removed when the test module
  ends.

  Routing: `route_hosts!/0` installs `Cyfr.Test.Instances.Resolver` for
  the calling test, which answers the proxy listener's host
  `a.cyfr.test` with A and `b.cyfr.test` with B, the loopback listener
  with A as the configured resolver answers it with its one CYFR, and
  everything else `:unknown`; the resolver the test found is put back
  when it exits.

  The database: `checkout!/1` checks a connection out of each opening's
  pool for the test (`Arca.Test.Sandbox.owner!/2`) and binds the test's
  process to neither, so every call the test makes names its CYFR through
  its actor, or binds itself (`Arca.Instance.bind/3`).

  The resolver, the openings and the pools are the BEAM's: a test that
  uses this module runs with `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Cyfr.Instances.{Description, Resolver, Route}

  @hosts %{a: "a.cyfr.test", b: "b.cyfr.test"}

  # B's opening while a module's tests run, a test-run key of no CYFR.
  @b_key {__MODULE__, :b}

  @typedoc "Which of the two CYFRs."
  @type side :: :a | :b

  @doc "A: the suite's own opening."
  @spec a() :: Prima.Instance.t()
  def a, do: Arca.Test.SuiteBoot.instance()

  @doc """
  Open B beside A for the calling test module, from its `setup_all`, and
  answer it. Its file is made and seeded with the local ids A's fixtures
  name; its CYFR id and keyring are its own. Closed, and its folder
  removed, when the module's tests have run. Options: `:addresses`, the
  description's addresses, by default the proxy address `b.cyfr.test`.
  """
  @spec open_b!(keyword()) :: Prima.Instance.t()
  def open_b!(opts \\ []) when is_list(opts) do
    {description, folder} = description(:b, opts)

    # Registered before anything opens, so a refusal half-way still
    # closes what it opened and removes the folder.
    on_exit(fn -> close!(description.id, folder) end)

    {:ok, b} = Cyfr.Instances.open(description)
    :ok = Arca.Test.SuiteBoot.seed!(b)
    :ok = Arca.Test.SuiteBoot.manual!(b)
    # Its restore runs before B's close, registered above.
    :ok = Prima.Test.Env.put_persistent_term(@b_key, b)
    b
  end

  @doc "B: the opening `open_b!/1` started for the calling test module."
  @spec b() :: Prima.Instance.t()
  def b do
    case :persistent_term.get(@b_key, nil) do
      %Prima.Instance{} = b -> b
      nil -> raise "no B is open: call Cyfr.Test.Instances.open_b!/1 from setup_all"
    end
  end

  @doc """
  The description of a CYFR of the test's own beside the suite's, and the
  folder that holds its file and storage root, `cyfr-<name>-<id>` beside
  the suite's storage: a new CYFR id, a keyring of its own (`keyring/1`),
  and by default the proxy address `<name>.cyfr.test`, so no place of it
  is an open CYFR's. Options: `:addresses`. Nothing is opened or made on
  disk.
  """
  @spec description(atom(), keyword()) :: {Description.t(), Path.t()}
  def description(name, opts \\ []) when is_atom(name) and is_list(opts) do
    id = Prima.Instance.new_id()
    label = Atom.to_string(name)
    folder = Path.join(Path.dirname(Arca.Test.SuiteBoot.storage_root()), "cyfr-#{label}-" <> id)

    addresses =
      Keyword.get(opts, :addresses, %{
        private: nil,
        browser: {:proxy, "https://#{label}.cyfr.test"}
      })

    {:ok, description} =
      Description.new(%{
        id: id,
        database: Path.join(folder, "cyfr.db"),
        storage: {:local, Path.join(folder, "data")},
        keyring: keyring(label),
        addresses: addresses,
        link: :off
      })

    {description, folder}
  end

  @doc "A keyring of one new key under `label`, as a description holds it."
  @spec keyring(String.t()) :: map()
  def keyring(label) when is_binary(label),
    do: %{ring: %{primary: label, keys: %{label => :crypto.strong_rand_bytes(32)}}, accept: nil}

  @doc """
  The opening of the CYFR `id` stopped, as the server's stop stops it (its
  pieces in reverse, its pools last), if one runs, and `folder`, when
  given, removed. Its owner is found by the id: one that ended and opened
  again is still that CYFR's.
  """
  @spec close!(String.t(), Path.t() | nil) :: :ok
  def close!(id, folder \\ nil) when is_binary(id) do
    case Cyfr.Instances.Registry.lookup({:owner, id}) do
      {:ok, owner, _footprint} ->
        :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

      :error ->
        :ok
    end

    if folder, do: Arca.Test.StoppedOpening.remove_folder!(folder)
    :ok
  end

  @doc """
  The restarts the owners' supervisor has counted, forgotten: it stops,
  every CYFR's opening with it, the suite's among them, at a fourth
  restart of any owner within five seconds, and each opening a test ends
  other than by a close is one. A test that ends openings calls it before
  it does and once it is done.
  """
  @spec forget_restarts!() :: :ok
  def forget_restarts! do
    %{restarts: []} = :sys.replace_state(Cyfr.Instances.Supervisor, &%{&1 | restarts: []})
    :ok
  end

  @doc """
  The suite's CYFR opened anew, its opening stopped first if one runs, as
  a restarted server opens it: a gate the server's stop turned closing
  never opens again (`Cyfr.Instances.Gate.stop/1`). Its settings are read
  again from the new opening.
  """
  @spec reopen_suite!() :: :ok
  def reopen_suite! do
    suite = Cyfr.RuntimeConfig.instance_description()
    :ok = close!(suite.id)
    {:ok, instance} = Cyfr.Instances.open(suite)
    :ok = Arca.Test.SuiteBoot.manual!(instance)
    Arca.PlatformSettings.invalidate(instance, :all)
    Cyfr.Test.Settings.install!()
  end

  @doc """
  `statement` on the file `database` through a connection of its own,
  with no opening of it running, as an operator's tool reaches it.
  Answers the rows.
  """
  @spec sql!(Path.t(), String.t(), list()) :: [list()]
  def sql!(database, statement, params \\ []) do
    {:ok, conn} = Exqlite.Sqlite3.open(database)

    try do
      {:ok, prepared} = Exqlite.Sqlite3.prepare(conn, statement)
      :ok = Exqlite.Sqlite3.bind(prepared, params)
      {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, prepared)
      :ok = Exqlite.Sqlite3.release(conn, prepared)
      rows
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  @doc """
  `instance`'s file as a whole, read through its opening's pool (the
  calling test's sandbox, so the test's own writes count): each table's
  name and a digest of all its rows, in an order of their own. Two answers
  are equal when no row of any table was written, added or removed between
  them; `changed/2` names the tables that differ, never a value. `except`
  names tables left out, each for a reason its caller states. SQLite's own
  tables (`sqlite_*`) hold none of the CYFR's rows.
  """
  @spec file_digest(Prima.Instance.t(), [String.t()]) :: %{String.t() => binary()}
  def file_digest(%Prima.Instance{} = instance, except \\ []) when is_list(except) do
    Arca.Instance.bind(instance, fn ->
      %{rows: tables} =
        Arca.Repo.query!(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' " <>
            "ORDER BY name"
        )

      for [table] <- tables, table not in except, into: %{} do
        %{rows: rows} = Arca.Repo.query!(~s(SELECT * FROM "#{table}"))
        {table, :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(rows)))}
      end
    end)
  end

  @doc "The tables whose rows differ between two `file_digest/2` answers."
  @spec changed(map(), map()) :: [String.t()]
  def changed(before, now) when is_map(before) and is_map(now) do
    (Map.keys(before) ++ Map.keys(now))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(before, &1) != Map.get(now, &1)))
    |> Enum.sort()
  end

  @doc """
  The test athanor's owner (`Arca.Test.Actor.owner_id/0`) in `instance`'s
  file, with their account's identity row, as `Sanctum.TestContext.owner!/0`
  makes them in the suite's: B is seeded with A's local ids, and a session
  whose holder has no account is refused. Answers the row.
  """
  @spec owner!(Prima.Instance.t()) :: map()
  def owner!(%Prima.Instance{} = instance) do
    id = Arca.Test.Actor.owner_id()

    person =
      case Sanctum.Tenancy.Users.get(instance, id) do
        {:ok, person} ->
          person

        {:error, :not_found} ->
          now = DateTime.utc_now()

          row = %{
            id: id,
            namespace: Sanctum.TestContext.local().namespace,
            prefs: "{}",
            first_seen_at: now,
            last_seen_at: now,
            created_at: now,
            updated_at: now
          }

          {:ok, person} =
            Arca.Instance.bind(instance, fn ->
              Arca.Test.People.mint(Prima.Actor.system(instance), row)
            end)

          person
      end

    _account =
      Arca.Instance.bind(instance, fn -> Sanctum.TestContext.account!(id, instance: instance) end)

    person
  end

  @doc """
  A sandbox owner on each opening's pool for the calling test (`tags` as
  `Arca.Test.Sandbox.start_owner!/1` takes them), the test's process
  bound to neither. Answers the two owners.

  A sync test's work is stopped before the owners go: the sweep of
  `Cyfr.Test.Sandbox.stop_work_on_exit/1` is registered after the owners'
  release, so it runs before it, sparing the owners and what the test
  started before them. An async test (`async: true` in `tags`) is not
  swept, as `Cyfr.Test.Sandbox` sweeps none: it must leave no work.
  """
  @spec checkout!(map()) :: %{a: pid(), b: pid()}
  def checkout!(tags \\ %{}) when is_map(tags) do
    # What the test started before its owners is scaffolding it means to
    # outlive them, as `Cyfr.Test.Sandbox.setup!/1` spares it.
    before = Cyfr.Test.Sandbox.descendants(self())
    owners = %{a: Arca.Test.Sandbox.owner!(a(), tags), b: Arca.Test.Sandbox.owner!(b(), tags)}

    unless Map.get(tags, :async, false),
      do: :ok = Cyfr.Test.Sandbox.stop_work_on_exit(Map.values(owners) ++ before)

    owners
  end

  @doc """
  Route the proxy listener's two test hosts to the two openings for the
  calling test (`Cyfr.Test.Instances.Resolver`).
  """
  @spec route_hosts!() :: :ok
  def route_hosts! do
    previous = :persistent_term.get({Resolver, :impl}, :not_installed)

    on_exit(fn ->
      case previous do
        :not_installed -> Resolver.reset()
        module -> Resolver.install!(module)
      end
    end)

    _installed = Resolver.install!(Cyfr.Test.Instances.Resolver)
    :ok
  end

  @doc "The proxy listener's host that routes to `side`."
  @spec host(side()) :: String.t()
  def host(side) when side in [:a, :b], do: Map.fetch!(@hosts, side)

  @doc "The browser address of `side`'s host on the proxy listener."
  @spec origin(side()) :: String.t()
  def origin(side) when side in [:a, :b], do: "https://" <> host(side)

  @doc "The route a request to `side`'s host arrives by on the proxy listener."
  @spec route(side()) :: Route.t()
  def route(side) when side in [:a, :b], do: %Route{entry: :proxy, host: host(side)}
end

defmodule Cyfr.Test.Instances.Resolver do
  @moduledoc """
  The resolver `Cyfr.Test.Instances.route_hosts!/0` installs: the proxy
  listener's `a.cyfr.test` is A, `b.cyfr.test` is B, the loopback
  listener is A (the suite's CYFR, as the configured resolver answers
  loopback with its one), and every other route is `:unknown`. It opens
  nothing at boot and holds no file.
  """

  @behaviour Cyfr.Instances.Resolver

  @impl Cyfr.Instances.Resolver
  def boot, do: []

  @impl Cyfr.Instances.Resolver
  def held, do: []

  @impl Cyfr.Instances.Resolver
  def ready?, do: true

  @impl Cyfr.Instances.Resolver
  def acquire(%Cyfr.Instances.Route{entry: :proxy, host: "a.cyfr.test"}),
    do: {:ok, Cyfr.Test.Instances.a()}

  def acquire(%Cyfr.Instances.Route{entry: :proxy, host: "b.cyfr.test"}),
    do: {:ok, Cyfr.Test.Instances.b()}

  def acquire(%Cyfr.Instances.Route{entry: :loopback}), do: {:ok, Cyfr.Test.Instances.a()}

  def acquire(%Cyfr.Instances.Route{}), do: {:error, :unknown}
end
