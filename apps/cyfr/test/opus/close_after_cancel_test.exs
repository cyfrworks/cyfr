# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.CloseAfterCancelTest do
  @moduledoc """
  A run whose output arrives after a cancel closed its row is answered as
  the row stands: its caller (a scheduler, a parent, an MCP client) reads
  the cancel, never a completion the record does not hold. A reagent's
  result completes its run whatever case it holds, an `err` or an
  `"error"` member included; only a bound of CYFR's, the node's response
  size, fails it.
  """

  use ExUnit.Case, async: false

  alias Opus.{Close, Record}

  @ref "r:local.test:1.0.0"
  @function "api#run"
  @call %{"function" => @function, "args" => %{}}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Sanctum.TestContext.athanor!()
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  describe "a completion after a cancel closed the row" do
    test "answers the cancel and leaves the cancelled row standing", %{ctx: ctx} do
      record = started!(ctx)
      assert {:ok, %{status: :cancelled}} = Record.cancel(ctx, record.id)

      assert {:error, "Execution cancelled"} =
               Close.complete(close(ctx, record), [], %{"late" => true})

      assert %{status: "cancelled", output: nil} =
               Arca.Repo.get!(Arca.Schemas.Execution, record.id)
    end

    test "a completion whose write lands still answers its result", %{ctx: ctx} do
      record = started!(ctx)

      assert {:ok, %{status: :completed, output: %{"ok" => true}}} =
               Close.complete(close(ctx, record), [], %{"ok" => true})

      assert %{status: "completed"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)
    end
  end

  describe "a reagent's result" do
    for {held, output} <- [
          {"an err case", %{"err" => %{"kind" => "unknown-model", "message" => "no model"}}},
          {"an error member", %{"error" => "x"}}
        ] do
      test "holding #{held} completes the run with exactly that output, and nothing fails",
           %{ctx: ctx} do
        output = unquote(Macro.escape(output))
        record = started!(ctx)

        assert {:ok, %{status: :completed, output: ^output, metadata: metadata}} =
                 Close.complete(close(ctx, record), [], output)

        assert %{reference: @ref, function: @function} = metadata
        refute Map.has_key?(metadata, :component_type)

        assert %{status: "completed", error_message: nil, error_class: nil} =
                 Arca.Repo.get!(Arca.Schemas.Execution, record.id)

        assert {:ok, _payload, bytes} =
                 Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), record.id, "result")

        assert Jason.decode!(bytes) == output

        assert {:ok, %{status: :completed, output: ^output, error: nil}} =
                 Record.get(ctx, record.id)

        assert %{state: "completed", outcome: "ok"} =
                 Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), record.id)
      end
    end

    test "past the node's response size fails the run", %{ctx: ctx} do
      record = started!(ctx)
      output = %{"ok" => String.duplicate("x", 64)}
      size = byte_size(Jason.encode!(output))
      limits = %{Prima.Authority.zero_limits() | max_response_size: size - 1}
      message = "Output size (#{size} bytes) exceeds maximum (#{size - 1} bytes)"

      assert {:error, ^message} =
               Close.complete(%{close(ctx, record) | limits: limits}, [], output)

      assert %{status: "failed", error_message: ^message, output: nil} =
               Arca.Repo.get!(Arca.Schemas.Execution, record.id)
    end
  end

  # A reagent's run of `@ref`, admitted.
  defp started!(ctx) do
    record = Record.new(ctx, @ref, @call, function: @function)
    {:ok, _} = Record.write_started(ctx, record)
    record
  end

  defp close(ctx, record) do
    %Close{
      ctx: ctx,
      record: record,
      admission: [retention_class: "api"],
      limits: Prima.Authority.zero_limits(),
      started: true
    }
  end
end
