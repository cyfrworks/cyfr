# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Providers.Tincture do
  @moduledoc """
  The `tincture` tool: a tincture invoking one of its dependencies, one
  declared operation, `invoke_protected`, which roots the run at the
  tincture's manifest and serves a person signed in to this CYFR: under
  Sanctum's private-access policy, in the caller's own athanor; or, for a
  visit's frame, whose credential's row names a share, as the tincture's
  owner, in the owner's athanor, while the share admits the visitor.
  Nothing in the arguments selects a tenant, a share or the run's caller:
  a frame's call is its own tincture's, and any other caller's its own
  (`Opus.Tincture`). Every surface — the HTTP tincture endpoint and
  `/mcp` — reaches the
  invocation through the gate, which authorizes, casts and logs the call
  once; `Opus.Tincture.invoke/2` does the rest. It is not reachable from a
  running chain.
  """

  @behaviour Prima.Provider

  alias Prima.{Arg, Operation}
  alias Sanctum.Context

  @impl true
  def service, do: "opus"

  @impl true
  def tools do
    [
      Operation.tool(
        [invoke()],
        description:
          "Call a function of a reagent a tincture declares among its dependencies, under " <>
            "the tincture's manifest"
      )
    ]
  end

  defp invoke do
    Operation.new(
      "tincture",
      "invoke_protected",
      "Invoke a tincture's dependency",
      [
        Arg.new("publisher", :string,
          required: true,
          description: "The tincture's publisher (e.g. 'local')"
        ),
        Arg.new("tincture_name", :string, required: true, description: "The tincture's name"),
        Arg.new("reference", :string,
          required: true,
          description: "The reagent to invoke, as the tincture's manifest declares it"
        ),
        Arg.new("function", :string,
          required: true,
          description:
            "The reagent's function to call, by its canonical name (e.g. 'api#forecast')"
        ),
        Arg.new("args", {:map, Arg.new(nil, :json)},
          required: true,
          description:
            "The function's arguments, a JSON object keyed by parameter name; an " <>
              "optional parameter may be left out"
        )
      ],
      # The reagent's own answer, any JSON at its top, as it gave it
      # (`Opus.Tincture`'s finish): the tool shows no output schema.
      answers: [
        Arg.new("output", :json, description: "What the reagent's function returned, as given")
      ],
      kind: :execute,
      planes: [:external],
      consent: nil,
      recovery: nil,
      permission: nil,
      auth: :required
    )
  end

  @impl true
  def handle("tincture", %Context{} = ctx, %{"action" => "invoke_protected"} = args),
    do: Opus.Tincture.invoke(ctx, args)
end
