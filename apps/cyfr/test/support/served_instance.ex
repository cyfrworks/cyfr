# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.ServedInstance do
  @moduledoc """
  One live CYFR for a test that drives `CyfrWeb.Ingress` or a socket's
  connect itself: `serve/1` installs this module as the resolver
  (`Cyfr.Instances.Resolver`) and starts an open gate for its instance, so
  a request through the ingress is admitted as the boot's opening admits
  it, and restores the resolver it found when the test exits.

  It answers every route with its instance unless the test gives its own
  `:acquire`, a function of the route and the served instance, which may
  answer a refusal or report the route it was asked; it runs in the
  process that asks, a listener's. Its gate's lease stands unless the
  test gives `:held?`, the countdown the gate asks at each admission.

  Sanctum holds the served CYFR's values as an opening hands them over
  (`Sanctum.open/2`): the suite's own, or what the test's `:values`, a
  function of them, answers; they are taken back when the test exits. The
  served CYFR has no file: a request that reaches its rows reaches nothing.
  The resolver and the registry are the BEAM's: a test that serves runs
  with `async: false`.
  """

  @behaviour Cyfr.Instances.Resolver

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Cyfr.Instances.{Gate, Resolver, Route}
  alias Prima.Instance

  @answer {__MODULE__, :acquire}

  @doc """
  Serve one instance, open, for the calling test; answers it. `:acquire`
  replaces the answer to every route, `:held?` the lease's countdown,
  `:values` the suite's values handed Sanctum for it.
  """
  @spec serve(keyword()) :: Instance.t()
  def serve(opts \\ []) do
    instance = %Instance{id: Instance.new_id(), activation: Instance.new_activation()}
    acquire = Keyword.get(opts, :acquire, fn %Route{}, served -> {:ok, served} end)
    held? = Keyword.get(opts, :held?, fn -> true end)
    values = Keyword.get(opts, :values, & &1)
    {:ok, suite} = Sanctum.Values.fetch(Arca.Test.SuiteBoot.instance())
    previous = :persistent_term.get({Resolver, :impl}, :not_installed)

    on_exit(fn ->
      case previous do
        :not_installed -> Resolver.reset()
        module -> :persistent_term.put({Resolver, :impl}, module)
      end
    end)

    on_exit(fn -> Sanctum.close(instance) end)
    :ok = Sanctum.open(instance, values.(suite))

    unless Process.whereis(Cyfr.Instances.Registry),
      do: start_supervised!(Cyfr.Instances.Registry)

    start_supervised!(
      Supervisor.child_spec({Gate, {instance, held?: held?}}, id: {Gate, instance.id})
    )

    Prima.Test.Env.put_persistent_term(@answer, {acquire, instance})
    Resolver.install!(__MODULE__)
    instance
  end

  @impl Resolver
  def boot, do: []

  @impl Resolver
  def held, do: []

  @impl Resolver
  def ready?, do: true

  @impl Resolver
  def acquire(%Route{} = route) do
    {acquire, instance} = :persistent_term.get(@answer)
    acquire.(route, instance)
  end
end
