# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

unless Code.ensure_loaded?(Cyfr.Test.FormulaHost) do
  defmodule Cyfr.Test.FormulaHost do
    @moduledoc """
    A reagent's attempt as its runner holds it, for tests of what CYFR
    decides of each host call a reagent's imports make, under the
    authority the attempt holds, without running the reagent's guest.

    `attached!/1` admits a reagent's row under an authority, opens its
    attempt dispatched to the running runtime service and attaches a runner
    of that service's boot (`Cyfr.Test.AttemptFixtures`). `call/3` posts one
    host call for it as a runner's worker service does
    (`Cyfr.Test.HostCaller`), over the suite's wire
    (`Cyfr.Test.TwoServices.wire/0`) to the host API listener, so what it
    asks and what it is answered can be read there. The runner it presents
    is no process: a child CYFR admits and claims for it is started by no
    runner. A child's own run is a real reagent's in a real runner
    (`Cyfr.Test.NestedExecution`). `current!/2` is the attempt of a
    reagent a real run has attached.
    """

    alias Cyfr.Test.{AttemptFixtures, HostCaller, RuntimeService, TwoServices}

    @run %{"function" => "api#run", "args" => %{}}

    @doc """
    An attached reagent attempt (`Cyfr.Test.AttemptFixtures.attached!/1`).
    Options are the fixture's; the worker service defaults to the running
    runtime service, and the row is admitted with its authority's
    reservation.
    """
    @spec attached!(keyword()) :: map()
    def attached!(opts \\ []) do
      %{service: service, boot: boot} = RuntimeService.status()

      AttemptFixtures.attached!(
        Keyword.merge(
          [
            worker: RuntimeService.endpoint(),
            service_id: service,
            boot_id: boot,
            reservation: true
          ],
          opts
        )
      )
    end

    @doc """
    The attempt that owns the running execution `execution_id`, presenting
    as the runner that claimed it.
    """
    @spec current!(String.t(), String.t()) :: map()
    def current!(athanor_id, execution_id), do: AttemptFixtures.current!(athanor_id, execution_id)

    @doc "Post the host call `op` with `args` for `attempt` over the suite's wire, once."
    @spec call(map(), atom(), map()) :: HostCaller.answer()
    def call(attempt, op, args), do: HostCaller.call(attempt, TwoServices.wire().url, op, args)

    @doc """
    Admit a child of `attempt` on `reference` calling `call`, its call
    document (default `api#run` with no args), as `invoke.run` asks: its
    `function` and `args` under a fresh child key and no need. `args` add
    the call's other members (`need`, `connection`) or replace any of
    these.
    """
    @spec admit_child(map(), String.t(), map(), map()) :: HostCaller.answer()
    def admit_child(attempt, reference, call \\ @run, args \\ %{}) do
      call(
        attempt,
        :admit_child,
        Map.merge(
          %{
            "reference" => reference,
            "need" => nil,
            "function" => Map.get(call, "function"),
            "args" => Map.get(call, "args"),
            "child_key" => Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
          },
          args
        )
      )
    end

    @doc "A catalog tool call of `attempt`, as `invoke.tool` asks: `tool` with `action` and `args`."
    @spec tool_call(map(), String.t(), String.t(), map()) :: HostCaller.answer()
    def tool_call(attempt, tool, action, args \\ %{}) do
      call(attempt, :tool_call, %{"name" => tool, "args" => Map.put(args, "action", action)})
    end
  end
end
