# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Resolver do
  @moduledoc """
  The port that says which CYFRs this machine holds and turns a route into
  one of them. Host declares it; the ordinary release's implementation is
  `Cyfr.Instances.Configured`, and the module `:cyfr, :instance_resolver`
  names is written in by `Cyfr.Application` with `install!/1` before the
  endpoint starts.

  ## Four questions

    * `c:boot/0` — the descriptions Host opens at boot.
    * `c:held/0` — every CYFR this machine holds whose file must exist,
      answered without the application started, for the machine's offline
      commands. A CYFR being made whose file does not exist yet, or being
      removed whose file is gone, is left out; any other whose file is
      missing makes it raise naming its id. `Cyfr.Release` calls the
      module the configuration names directly, never through `impl!/0`,
      which answers only once the application has installed it.
    * `c:acquire/1` — the live CYFR a route reaches, or why none:
      `:unknown`, no CYFR here answers to it; `:closing`, it is closing;
      `:unavailable`, it cannot be served now. A request asks before any
      plug that reads a cookie, and a socket at its connect.
    * `c:ready?/0` — whether the machine itself is ready to serve, before
      any CYFR's own checks: the ordinary release when its one CYFR has a
      live opening, a release of many CYFRs when it can open them. The
      machine's health asks it on the loopback listener, which no CYFR
      admits.

  Choosing the CYFR discharges no other check: what an entry checks of its
  own (the link's switch and secret, a peer's standing) runs as before,
  after the choice.

  ## Fail closed

  `impl!/0` raises `Cyfr.Instances.Resolver.NotInstalledError` when
  nothing has been installed: a route asked before the boot wired the
  port is refused where it asked, never served as some CYFR.
  """

  alias Cyfr.Instances.{Description, Route}

  defmodule NotInstalledError do
    @moduledoc """
    Raised by `Cyfr.Instances.Resolver.impl!/0` when nothing has installed
    the resolver.
    """

    defexception message:
                   "Cyfr.Instances.Resolver has no installed implementation: nothing called " <>
                     "Cyfr.Instances.Resolver.install!/1. No route reaches a CYFR until " <>
                     "boot installs one."
  end

  # The port's own term, written once at boot and read on every route.
  @key {__MODULE__, :impl}

  @typedoc "Why no CYFR is served for a route."
  @type refusal :: :unknown | :closing | :unavailable

  @doc "The descriptions Host opens at boot."
  @callback boot() :: [Description.t()]

  @doc """
  Every CYFR this machine holds whose file must exist, read without
  starting the application.
  """
  @callback held() :: [Description.t()]

  @doc "The live CYFR `route` reaches, or why none."
  @callback acquire(Route.t()) :: {:ok, Prima.Instance.t()} | {:error, refusal()}

  @doc "Whether the machine itself is ready to serve, before any CYFR's checks."
  @callback ready?() :: boolean()

  @doc """
  Install the resolver's implementation. Called once by `Cyfr.Application`
  at boot, before the endpoint starts.

  A module that does not export the four callbacks is refused here, at
  boot, and not on the first request.
  """
  @spec install!(module()) :: module()
  def install!(module) when is_atom(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :boot, 0) and
             function_exported?(module, :held, 0) and function_exported?(module, :acquire, 1) and
             function_exported?(module, :ready?, 0) do
      raise ArgumentError,
            "#{inspect(module)} does not implement Cyfr.Instances.Resolver: boot/0, held/0, " <>
              "acquire/1 and ready?/0 are required"
    end

    :persistent_term.put(@key, module)
    module
  end

  @doc """
  Erase the installed implementation, leaving the port as boot found it,
  for a test that installs one of its own. A running server never calls
  it.
  """
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@key)
    :ok
  end

  @doc """
  The installed implementation. Raises
  `Cyfr.Instances.Resolver.NotInstalledError` when there is none.
  """
  @spec impl!() :: module()
  def impl! do
    case :persistent_term.get(@key, :not_installed) do
      :not_installed -> raise NotInstalledError
      module -> module
    end
  end

  @doc "Ask the installed implementation `c:acquire/1`."
  @spec acquire(Route.t()) :: {:ok, Prima.Instance.t()} | {:error, refusal()}
  def acquire(%Route{} = route), do: impl!().acquire(route)

  @doc "Ask the installed implementation `c:boot/0`."
  @spec boot() :: [Description.t()]
  def boot, do: impl!().boot()

  @doc "Ask the installed implementation `c:ready?/0`."
  @spec ready?() :: boolean()
  def ready?, do: impl!().ready?()
end
