# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.Authority.TransitionTotalityTest do
  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Transition
  alias Prima.Test.AuthorityFixtures, as: Fixtures

  # Enumerate every cursor, guest-function and target combination and verify its defined outcome.

  test "the relation enumerates exactly the full cross product" do
    expected =
      for cursor <- Transition.cursor_tags(),
          fun <- Transition.guest_functions(),
          tag <- Transition.target_tags(),
          into: MapSet.new() do
        {cursor, fun, tag}
      end

    assert MapSet.new(Map.keys(Transition.relation())) == expected
    assert map_size(Transition.relation()) == 2 * 2 * 4
    assert Transition.guest_functions() == [:call, :emit]
    assert Transition.target_tags() == [:invoke, :tool, :external_tool, :event]
  end

  test "every combination steps to an outcome in the closed union" do
    representatives = %{
      invoke:
        Fixtures.invoke("r:supabase.com.database",
          need: "source",
          declared_needs: ["source", "dest"]
        ),
      tool: {:tool, %{tool: "storage", action: "read"}},
      external_tool: {:external_tool, %{server_digest: "sha256:x", tool: "issues_list"}},
      event: {:event, %{"msg" => "hi"}}
    }

    authorities = %{bound: Fixtures.root!(), unbound: Authority.zero()}

    # An invoke naming an account is the same target tag: the relation
    # decides it in the same cells.
    named =
      Fixtures.invoke("r:supabase.com.database",
        need: "source",
        declared_needs: ["source", "dest"],
        connection: "Archive"
      )

    for {cursor, auth} <- authorities,
        fun <- Transition.guest_functions(),
        {tag, target} <- Map.to_list(representatives) ++ [{:invoke, named}] do
      outcome = Transition.step(auth, fun, target)

      assert valid_outcome?(outcome),
             "undefined outcome for {#{cursor}, #{fun}, #{tag}}: #{inspect(outcome)}"
    end
  end

  test "outcome tags are the pinned closed set" do
    assert Transition.outcome_tags() == [
             :child,
             :child_zero,
             :deny,
             :allow_tool,
             :allow_emit,
             :invalid
           ]
  end

  test "terms outside the target vocabulary are caller bugs, not policy outcomes" do
    auth = Fixtures.root!()

    assert_raise ArgumentError, fn -> Transition.step(auth, :call, {:garbage, 1}) end
    assert_raise ArgumentError, fn -> Transition.step(auth, :call, {:event, "hi"}) end
    assert_raise ArgumentError, fn -> Transition.step(auth, :call, {:task, "task_1"}) end
    assert_raise ArgumentError, fn -> Transition.step(auth, :call, nil) end

    # apply/3 keeps the deliberately-invalid atom out of the type checker.
    assert_raise FunctionClauseError, fn ->
      apply(Transition, :step, [auth, :spawn, {:event, %{"msg" => "hi"}}])
    end
  end

  # The decision's closed outcome union, spelled out. It charges no budget,
  # so `{:deny, :invoke_budget_exhausted}` is not among them.
  defp valid_outcome?({:child, %Authority{}}), do: true
  defp valid_outcome?({:child_zero, %Authority{cursor: :unbound, policy: :none}}), do: true
  defp valid_outcome?({:deny, :depth_cap}), do: true
  defp valid_outcome?({:deny, :edge_only}), do: true
  defp valid_outcome?({:deny, {:need, kind}}), do: kind in [:required, :undeclared]
  defp valid_outcome?({:deny, :tool_not_granted}), do: true
  defp valid_outcome?({:deny, :tool_server_not_granted}), do: true
  defp valid_outcome?({:deny, :unbound_control_plane}), do: true
  defp valid_outcome?({:deny, :connection_not_granted}), do: true
  defp valid_outcome?({:allow_tool, {:tools, action}}), do: is_binary(action)
  defp valid_outcome?({:allow_tool, {:tool_server, digest}}), do: is_binary(digest)

  defp valid_outcome?({:allow_emit, {:attributed, node}}), do: is_binary(node)
  defp valid_outcome?({:allow_emit, :untrusted}), do: true

  defp valid_outcome?({:invalid, {:malformed_target, fun, tag}}),
    do: fun in Transition.guest_functions() and tag in Transition.target_tags()

  defp valid_outcome?(_), do: false
end
