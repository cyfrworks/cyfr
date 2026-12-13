# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.OpsTest do
  @moduledoc """
  Aqua's external adapter makes Aqua's own call: whatever door the
  context it was handed came in by, the call comes in by `assistant`
  (`Prima.Via`), and its decision and its call row say so under one call
  id.
  """

  use ExUnit.Case, async: false

  setup do
    Cyfr.Test.Sandbox.setup!()
    :ok
  end

  test "a call made with a subscriber's context is recorded under the assistant's door" do
    request_id = Prima.UUID7.request_id()

    # A screen subscriber's context, refused on its plane so the call is
    # recorded: an admitted status read is a call the audit leaves out.
    borrowed =
      Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | request_id: request_id})

    assert borrowed.via == :screen

    assert {:error, %Prima.Refusal{stage: :admission, class: :forbidden}} =
             Aqua.Ops.call_tool("system", borrowed, %{"action" => "status"})

    assert %{admission: "refused", call_id: call_id} =
             Arca.Repo.get_by(Arca.Schemas.DecisionLog, request_id: request_id)

    assert %{id: ^call_id, via: "assistant"} =
             Arca.Repo.get_by(Arca.Schemas.CallLog, request_id: request_id)
  end
end
