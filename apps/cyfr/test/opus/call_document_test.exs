# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.CallDocumentTest do
  @moduledoc """
  A run's input is its call document (`Prima.Call`), carried whole from
  the caller to the reagent's typed parameters: its JSON numbers and
  nulls are never put through the signer's canonical encoding, which
  refuses both, and the bytes the runner reads are the bytes the
  assignment signs. A run that keeps a retained form of its input keeps
  that form, while its reagent receives the call as it was sent.

  The guest is the suite's `echo` reagent, whose `api#echo` answers its
  arguments as it received them (`Cyfr.Test.Guests`).
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context

  @echo "r:local.echo:0.1.0"

  setup tags do
    test_path =
      Path.join(System.tmp_dir!(), "call_document_#{System.unique_integer([:positive])}")

    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    Cyfr.Test.Sandbox.setup!(tags)

    rand_id = System.unique_integer([:positive])

    ctx =
      Context.build(
        user_id: "call_document_user_#{rand_id}",
        athanor_id: "ath_call_document_#{rand_id}",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        namespace: "testns",
        authenticated: true
      )
      |> Sanctum.TestContext.via(:api)

    Arca.Test.Actor.athanor!(ctx.athanor_id)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    Cyfr.Test.SeedBundle.isolate!()

    {:ok, _entry} =
      Arca.Test.UnitFixtures.ship_bytes!(ctx, Cyfr.Test.Guests.wasm(:echo), %{
        name: "echo",
        version: "0.1.0",
        description: "Answers its arguments as it received them",
        unit_files: Cyfr.Test.Guests.unit_files(:echo)
      })

    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx}
  end

  test "a fractional argument, an option left out and a null reach the reagent's parameters as sent",
       %{ctx: ctx} do
    # As a caller's JSON text decodes: `count` left out, `flag` null.
    args = Jason.decode!(~s({"number": 1.5, "flag": null}))

    assert {:ok, %{status: "completed", execution_id: id, result: result}} =
             Sanctum.Gate.call_external("execution", ctx, %{
               "action" => "run",
               "reference" => @echo,
               "function" => "api#echo",
               "args" => args
             })

    # The reagent received 1.5 as its f64, and none for both options.
    assert result == %{"number" => 1.5, "count" => nil, "flag" => nil}

    # The run is the call it was asked for: its row names the function,
    # and its input is the call document as sent, the fraction and the
    # null kept.
    assert {:ok, record} = Opus.Record.get(ctx, id)
    assert record.function == "api#echo"

    assert Opus.Record.input(ctx, record) ==
             {:ok, %{"function" => "api#echo", "args" => %{"number" => 1.5, "flag" => nil}}}
  end

  test "a function that is not a canonical name is refused, and nothing runs", %{ctx: ctx} do
    for function <- ["api#", "#echo", "Api#echo", "api#echo#again", String.duplicate("a", 513)] do
      assert {:error, refusal} =
               Sanctum.Gate.call_external("execution", ctx, %{
                 "action" => "run",
                 "reference" => @echo,
                 "function" => function,
                 "args" => %{"number" => 1.5}
               })

      assert %Prima.Refusal{class: :invalid_argument, message: message} =
               Sanctum.Refusals.classify(refusal)

      assert message =~ "function must be a canonical function name"
    end

    assert {:ok, []} = Opus.Record.list(ctx, limit: 10)
  end

  test "a run's retained input is kept while its reagent receives the call as it was sent",
       %{ctx: ctx} do
    # The boundary a model step of Aqua's crosses (`Aqua.Harness.API`): a
    # child run whose input carries content the store must not keep, and
    # its retained form in `:retained_input`.
    sent = %{"function" => "api#echo", "args" => %{"number" => 2.5, "count" => 7}}
    kept = %{"function" => "api#echo", "args" => %{"number" => 2.5}}

    {:ok, authority} = Opus.authority_for(ctx, :default, @echo)
    lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)
    id = Prima.UUID7.execution_id()

    assert {:ok, %{status: :completed, output: received}} =
             Opus.run_child(authority, @echo, nil, sent,
               ctx: Context.enter_guest(ctx),
               execution_id: id,
               parent_execution_id: lineage.parent_execution_id,
               root_execution_id: lineage.root_execution_id,
               retained_input: kept
             )

    # What the reagent received: the call as sent, `count` included.
    assert received == %{"number" => 2.5, "count" => 7, "flag" => nil}

    # What the store keeps: the retained form alone, which differs.
    assert {:ok, _payload, bytes} = Arca.ExecutionPayloads.get(Context.actor(ctx), id, "input")
    assert Jason.decode!(bytes) == kept
    refute Jason.decode!(bytes) == sent
  end
end
