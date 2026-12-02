# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Instances do
  @moduledoc """
  Two CYFRs in one BEAM, for a test that proves what one of them reaches
  of the other.

  A is the suite's own opening (`a/0`, `Arca.Test.SuiteBoot.instance/0`).
  B is opened beside it by `open_b!/1`, through the owner of the openings
  (`Cyfr.Instances.open/1`), as the boot opens A: its own file, storage
  root, secrets folder and keyring, under another CYFR id, from a seed of
  **identical local ids** — the athanors, people and rows A's fixtures
  name by hand are in B's file under the same ids — so a test that finds
  B's row from A's side, or A's from B's, has crossed a CYFR and not an
  id. B is closed and its folder removed when the test module ends.

  Routing: `route_hosts!/0` installs `Cyfr.Test.Instances.Resolver` for
  the calling test, which answers the proxy listener's host
  `a.cyfr.test` with A and `b.cyfr.test` with B, and everything else
  `:unknown`; the resolver the test found is put back when it exits.

  The database: `checkout!/1` checks a connection out of each opening's
  pool for the test (`Arca.Instance.pool/2`) and binds the test's process
  to neither, so every call the test makes names its CYFR through its
  actor, or binds itself (`Arca.Instance.bind/3`).

  The resolver, the openings and the pools are the BEAM's: a test that
  uses this module runs with `async: false`.
  """

  alias Cyfr.Instances.Route

  @hosts %{a: "a.cyfr.test", b: "b.cyfr.test"}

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
    _ = opts
    raise "Cyfr.Test.Instances.open_b!/1 is built by S1d part 1's bodies commit"
  end

  @doc "B: the opening `open_b!/1` started for the calling test module."
  @spec b() :: Prima.Instance.t()
  def b, do: raise("Cyfr.Test.Instances.b/0 is built by S1d part 1's bodies commit")

  @doc """
  A sandbox owner on each opening's pool for the calling test (`tags` as
  `Arca.Test.Sandbox.start_owner!/1` takes them), the test's process
  bound to neither. Answers the two owners.
  """
  @spec checkout!(map()) :: %{a: pid(), b: pid()}
  def checkout!(tags \\ %{}) when is_map(tags) do
    _ = tags
    raise "Cyfr.Test.Instances.checkout!/1 is built by S1d part 1's bodies commit"
  end

  @doc """
  Route the proxy listener's two test hosts to the two openings for the
  calling test (`Cyfr.Test.Instances.Resolver`).
  """
  @spec route_hosts!() :: :ok
  def route_hosts!,
    do: raise("Cyfr.Test.Instances.route_hosts!/0 is built by S1d part 1's bodies commit")

  @doc "The proxy listener's host that routes to `side`."
  @spec host(side()) :: String.t()
  def host(side) when side in [:a, :b], do: Map.fetch!(@hosts, side)

  @doc "The route a request to `side`'s host arrives by on the proxy listener."
  @spec route(side()) :: Route.t()
  def route(side) when side in [:a, :b], do: %Route{entry: :proxy, host: host(side)}
end

defmodule Cyfr.Test.Instances.Resolver do
  @moduledoc """
  The resolver `Cyfr.Test.Instances.route_hosts!/0` installs: the proxy
  listener's `a.cyfr.test` is A, `b.cyfr.test` is B, and every other
  route is `:unknown`. It opens nothing at boot and holds no file.
  """

  @behaviour Cyfr.Instances.Resolver

  @impl Cyfr.Instances.Resolver
  def boot, do: []

  @impl Cyfr.Instances.Resolver
  def held, do: []

  @impl Cyfr.Instances.Resolver
  def acquire(%Cyfr.Instances.Route{entry: :proxy, host: "a.cyfr.test"}),
    do: {:ok, Cyfr.Test.Instances.a()}

  def acquire(%Cyfr.Instances.Route{entry: :proxy, host: "b.cyfr.test"}),
    do: {:ok, Cyfr.Test.Instances.b()}

  def acquire(%Cyfr.Instances.Route{}), do: {:error, :unknown}
end
