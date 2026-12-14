# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP.RouterTenancyTest do
  @moduledoc """
  What a caller with no credential may reach, and that the answer is the
  same one discovery gives.

  Checks anonymous access against the catalog's declared public actions.
  """
  use ExUnit.Case, async: false

  alias Emissary.MCP.Router

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    :ok
  end

  # public_tool_action? is private, so it is exercised through dispatch.

  defp make_context(authenticated) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: if(authenticated, do: "test_user", else: nil),
      athanor_id: if(authenticated, do: "ath_test", else: nil),
      permissions: if(authenticated, do: [:*], else: []),
      scope: :athanor,
      auth_method: if(authenticated, do: :session, else: nil),
      authenticated: authenticated,
      via: :screen
    )
  end

  defp tool_call_msg(tool_name, action, args \\ %{}) do
    %Prima.MCP.Message{
      type: :request,
      method: "tools/call",
      id: "test-#{System.unique_integer([:positive])}",
      params: %{
        "name" => tool_name,
        "arguments" => Map.put(args, "action", action)
      }
    }
  end

  # An anonymous call is refused whether the Router turns it away or the
  # dispatcher does. Both are "you may not", and a test that accepts only one
  # of them mistakes a dead promise for a working door.
  # The gate's own refusal, as opposed to a tool that ran and answered with
  # an error of its own (a missing argument, an unreachable registry).
  defp auth_refused?({:error, :auth_required, _, %{"cyfr/refusalClass" => "unauthenticated"}}),
    do: true

  defp auth_refused?(_), do: false

  defp refused?(result) do
    case result do
      {:error, :auth_required, _, %{"cyfr/refusalClass" => "unauthenticated"}} ->
        true

      {:error, :insufficient_permissions, message, %{"cyfr/refusalClass" => "forbidden"}} ->
        message =~ "Unauthorized"

      {:error, message} when is_binary(message) ->
        message =~ "Unauthorized"

      {:ok, %{"isError" => true, "content" => [%{"text" => text} | _]}} ->
        text =~ "Unauthorized"

      _ ->
        false
    end
  end

  describe "the anonymous surface" do
    test "session and system.status stay reachable" do
      ctx = make_context(false)

      refute refused?(
               Router.dispatch(
                 ctx,
                 tool_call_msg("session", "read_resource", %{"uri" => "sanctum://identity"})
               )
             )

      refute refused?(Router.dispatch(ctx, tool_call_msg("system", "status")))
    end

    test "entry browsing is not reachable" do
      ctx = make_context(false)

      for action <- ~w(list search inspect categories) do
        assert refused?(Router.dispatch(ctx, tool_call_msg("entry", action))),
               "entry.#{action} answered an anonymous caller"
      end
    end

    test "aqua and registry are not reachable" do
      ctx = make_context(false)

      for {tool, action} <- [
            {"aqua", "list"},
            {"aqua", "get"},
            {"aqua", "create"},
            {"registry", "sync"}
          ] do
        assert refused?(Router.dispatch(ctx, tool_call_msg(tool, action))),
               "#{tool}.#{action} answered an anonymous caller"
      end
    end

    test "a session ahead of its claim reaches the registry bootstrap and nothing else" do
      # What `Session.load` builds for a signed-in person who has not
      # claimed a namespace: a user_id, no authentication.
      ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "github|https://github.com|unclaimed",
          athanor_id: nil,
          permissions: [],
          scope: :athanor,
          auth_method: :session,
          authenticated: false,
          via: :screen
        )

      for action <- ~w(legal_page legal_version) do
        refute auth_refused?(Router.dispatch(ctx, tool_call_msg("registry", action))),
               "registry.#{action} refused a signed-in person ahead of the claim"
      end

      for {tool, action} <- [{"aqua", "list"}, {"entry", "list"}, {"registry", "whoami"}] do
        assert refused?(Router.dispatch(ctx, tool_call_msg(tool, action))),
               "#{tool}.#{action} answered a session ahead of its claim"
      end
    end
  end

  describe "an authenticated caller" do
    test "reaches entry browsing" do
      ctx = make_context(true)

      refute refused?(Router.dispatch(ctx, tool_call_msg("entry", "list")))
    end
  end
end
