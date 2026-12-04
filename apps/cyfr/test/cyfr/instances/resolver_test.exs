# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.ResolverTest do
  # The port's term is the BEAM's: the test restores what it found.
  use ExUnit.Case, async: false

  alias Cyfr.Instances.{Resolver, Route}

  defmodule Answers do
    @behaviour Cyfr.Instances.Resolver

    @impl true
    def boot, do: []

    @impl true
    def held, do: []

    @impl true
    def ready?, do: false

    @impl true
    def acquire(%Route{host: "known"}),
      do: {:ok, %Prima.Instance{id: "aaaaaaaaaaaaaaaa", activation: String.duplicate("b", 26)}}

    def acquire(%Route{}), do: {:error, :unknown}
  end

  defmodule NoAcquire do
    def boot, do: []
    def held, do: []
    def ready?, do: true
  end

  defmodule NoReady do
    def boot, do: []
    def held, do: []
    def acquire(_route), do: {:error, :unknown}
  end

  setup do
    previous = :persistent_term.get({Resolver, :impl}, :not_installed)

    on_exit(fn ->
      case previous do
        :not_installed -> Resolver.reset()
        module -> :persistent_term.put({Resolver, :impl}, module)
      end
    end)

    Resolver.reset()
  end

  test "uninstalled, it refuses where it is asked" do
    assert_raise Resolver.NotInstalledError, fn -> Resolver.impl!() end

    assert_raise Resolver.NotInstalledError, fn ->
      Resolver.acquire(Route.new(:proxy, "known"))
    end
  end

  test "installed, it answers through the implementation" do
    assert Resolver.install!(Answers) == Answers
    assert Resolver.impl!() == Answers
    assert {:ok, %Prima.Instance{}} = Resolver.acquire(Route.new(:proxy, "KNOWN:443"))
    assert {:error, :unknown} = Resolver.acquire(Route.new(:proxy, "other"))
    assert Resolver.boot() == []
    refute Resolver.ready?()
  end

  test "a module without the four callbacks is refused at install" do
    for module <- [NoAcquire, NoReady] do
      assert_raise ArgumentError, ~r/boot\/0, held\/0, acquire\/1 and ready\?\/0/, fn ->
        Resolver.install!(module)
      end
    end

    assert_raise Resolver.NotInstalledError, fn -> Resolver.impl!() end
  end
end
