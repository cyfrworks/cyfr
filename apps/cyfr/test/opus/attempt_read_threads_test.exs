# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AttemptReadThreadsTest do
  @moduledoc """
  A storage read of a `data/` object joins the read threads its settled
  generation was written with into the run before the runner is
  answered, so a run that reads what another wrote holds the threads
  whose posts the bytes carry.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.AttemptFixtures
  alias Prima.Authority
  alias Prima.Authority.Blob.Edge

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp read_threads(fixture) do
    {:ok, threads} =
      Arca.Execution.read_threads(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), fixture.athanor_id),
        fixture.execution_id
      )

    threads
  end

  # A real attached attempt of a reagent shipped into a signed-in person's
  # athanor, run over the API, under an authority that declares reads of
  # `data/`, with the line `storage read data/` standing answered always
  # for its caller, so its reads cross unasked.
  defp reading! do
    Cyfr.Test.QuestionFixtures.isolate!()
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
    reagent = Cyfr.Test.QuestionFixtures.reagent!(ctx, "read-threads")

    fixture =
      AttemptFixtures.attached!(
        ctx: ctx,
        entry_ref: Prima.EntryRef.build("r", "local", reagent.name, reagent.version),
        release_digest: reagent.release_digest,
        authority: %{
          Authority.zero()
          | resources: %Edge{storage: %{paths: ["data/"], actions: ["read", "list", "exists"]}}
        }
      )

    {:ok, caller} = Opus.Record.caller(fixture.record)
    line = "storage read data/"

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               ctx,
               "local",
               reagent.name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller}
             )

    fixture
  end

  # A storage read is its own guarded call, with a number of its own.
  defp read(fixture, path),
    do:
      AttemptFixtures.call(fixture, "storage", %{
        "action" => "read",
        "path" => path,
        "ask_no" => System.unique_integer([:positive])
      })

  test "a read of a guest object joins the read threads it was written with, and one written with none joins none" do
    fixture = reading!()

    actor = Sanctum.Context.actor(fixture.ctx)
    :ok = Arca.put(actor, ["data", "clean.txt"], "mine")
    :ok = Arca.put(actor, ["data", "region.txt"], "eu-west", threads: ["thr_region"])

    assert %{"ok" => %{"content" => _}} = read(fixture, "data/clean.txt")

    assert read_threads(fixture) == []

    assert %{"ok" => %{"content" => _}} = read(fixture, "data/region.txt")

    assert read_threads(fixture) == ["thr_region"]
  end
end
