# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.CatalogDescribeTest.Probe do
  @moduledoc false
  # An action whose owner describes what a call takes and what it took,
  # one answer per `name`, and one that describes nothing.
  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}

  @impl true
  def service, do: "probe"

  @impl true
  def context_kind, do: :actor

  @impl true
  def tools do
    [
      Operation.tool([
        Operation.new(
          "describe_probe",
          "take",
          "Take it",
          [Arg.new("name", :string, required: true), Arg.new("folder", :string)],
          kind: :write,
          planes: [:external],
          words: %{title: "Take it", sentence: "It is taken."},
          describe: {__MODULE__, :described},
          answers: [Arg.new("empty", {:record, []})]
        ),
        Operation.new("describe_probe", "plain", "Plain", [Arg.new("name", :string)],
          kind: :write,
          planes: [:external],
          answers: [Arg.new("empty", {:record, []})]
        )
      ])
    ]
  end

  @impl true
  def handle(_tool, _actor, _args), do: {:ok, %{}}

  def described(%Prima.Actor{}, %{"name" => "folded"}),
    do:
      {:ok,
       %{details: %{"owner" => "Ada", "files" => ["a.txt"]}, takes: %{"folder" => "data/in"}}}

  # This call's own sentence, in place of the declared one, or none.
  def described(_actor, %{"name" => "counted"}),
    do: {:ok, %{details: %{}, takes: %{}, sentence: "2 files are lost."}}

  def described(_actor, %{"name" => "silent"}),
    do: {:ok, %{details: %{}, takes: %{}, sentence: nil}}

  def described(_actor, %{"name" => "blank"}),
    do: {:ok, %{details: %{}, takes: %{}, sentence: ""}}

  # A detail named as an argument would show one value while the call
  # runs with another.
  def described(_actor, %{"name" => "shadow"}),
    do: {:ok, %{details: %{"folder" => "data/elsewhere"}, takes: %{}}}

  def described(_actor, %{"name" => "stranger"}),
    do: {:ok, %{details: %{}, takes: %{"other" => "x"}}}

  def described(_actor, %{"name" => "refused"}), do: {:error, {:conflict, "Not now"}}
  def described(_actor, %{"name" => "numbers"}), do: {:ok, %{details: %{"n" => 1}, takes: %{}}}
  def described(_actor, %{"name" => "raised"}), do: raise("lookup failed")

  def described(_actor, %{"name" => "exited"}),
    do: exit({:timeout, {GenServer, :call, [:owner, :details, 100]}})

  # An owner that never answers.
  def described(_actor, %{"name" => "hung"}) do
    receive do
      :never -> {:ok, %{details: %{}, takes: %{}}}
    end
  end

  def described(_actor, %{"name" => "killed"}), do: Process.exit(self(), :kill)
  def described(_actor, %{"name" => "thrown"}), do: throw(:offline)
  def described(_actor, _args), do: :malformed

  def described(_actor, _args, %{raise: true}), do: raise("receipt failed")

  def described(%Prima.Actor{}, _args, %{took: took}),
    do: {:ok, %{details: %{"took" => took}, kept: %{took: took}}}

  def described(_actor, _args, _result), do: {:ok, %{"took" => 1}}
end

defmodule Sanctum.CatalogDescribeTest do
  @moduledoc """
  The owner's description of a call (`Sanctum.Catalog.describe/3`) and of
  what it took (`receipt/4`): handed what the handler is handed, its
  refusal answered as it gave it, and an answer outside the shape, a
  detail named as an argument among them, never shown.
  """

  use ExUnit.Case, async: false

  alias Sanctum.CatalogDescribeTest.Probe

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp described(fun), do: Sanctum.Catalog.with_providers([Probe], fun)

  test "an owner's details and the values it takes, handed the actor its handler is", %{ctx: ctx} do
    described(fn ->
      assert Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => "folded"}) ==
               {:ok,
                %{
                  details: %{"owner" => "Ada", "files" => ["a.txt"]},
                  takes: %{"folder" => "data/in"},
                  sentence: "It is taken."
                }}

      assert Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => "refused"}) ==
               {:error, {:conflict, "Not now"}}

      for {name, sentence} <- [{"counted", "2 files are lost."}, {"silent", nil}] do
        assert Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => name}) ==
                 {:ok, %{details: %{}, takes: %{}, sentence: sentence}}
      end

      # An action that declares none takes what it was given.
      assert Sanctum.Catalog.describe(ctx, "describe_probe.plain", %{"name" => "x"}) ==
               {:ok, %{details: %{}, takes: %{}, sentence: nil}}

      assert Sanctum.Catalog.receipt(ctx, "describe_probe.take", %{}, %{took: "two files"}) ==
               {:ok, %{details: %{"took" => "two files"}, kept: %{took: "two files"}}}

      assert Sanctum.Catalog.receipt(ctx, "describe_probe.plain", %{}, %{}) == :none
    end)
  end

  test "a detail named as an argument, a value for an argument the action lacks or any other " <>
         "shape is shown on nothing",
       %{ctx: ctx} do
    described(fn ->
      for name <- ~w(shadow stranger numbers blank malformed) do
        assert Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => name}) ==
                 {:error, {:unavailable, "What describe_probe.take takes"}},
               name
      end

      assert Sanctum.Catalog.receipt(ctx, "describe_probe.take", %{}, %{}) ==
               {:error, {:unavailable, "What describe_probe.take takes"}}
    end)
  end

  test "an owner that raises, exits or never answers refuses the request, the caller standing",
       %{ctx: ctx} do
    described(fn ->
      for name <- ~w(raised exited hung) do
        assert Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => name}) ==
                 {:error, {:unavailable, "What describe_probe.take takes"}},
               name
      end

      assert Sanctum.Catalog.receipt(ctx, "describe_probe.take", %{}, %{raise: true}) ==
               {:error, {:unavailable, "What describe_probe.take takes"}}

      # An owner killed outright, or one that throws, is refused the same
      # way, and the process that asked lives on to say so.
      for name <- ~w(killed thrown) do
        {pid, ref} =
          spawn_monitor(fn ->
            exit(Sanctum.Catalog.describe(ctx, "describe_probe.take", %{"name" => name}))
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, answer}, 5_000

        assert answer == {:error, {:unavailable, "What describe_probe.take takes"}}, name
      end
    end)
  end
end
