# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.OneFenceTest do
  @moduledoc """
  A holder-only write has one fence, `Arca.Repo.owned/3` and `owned/4`, and
  a transaction's `{:ok, value}` or rollback one reading,
  `Arca.Repo.committed/1`: no Arca module writes its own copy of either.

  The scan reads each module's syntax tree, so a comment, a renamed
  variable or a helper in between changes nothing:

    * a **fence** is a function that opens a transaction — through
      `Arca.Repo.transaction/1,2` or `transact/1,2` (which
      `locking_transaction/2` and `read_transaction/1` run), or a function
      of its own or of another module that opens one — around code that reaches
      `Arca.ControlPlane.verify_held/1`: directly, or through a function of
      its own or a public function of another module that does, called or
      captured (`&fun/1`, `&Mod.fun/1`) and applied or passed on. A call of
      `Arca.Repo.owned/3` or `owned/4` is not one: the write it runs is the
      caller's code;
    * a **reading** is a set of clauses (a `case`, a `fn`, or a function's
      own clauses) holding both `{:ok, value} -> value` and
      `{:error, reason} -> rollback(reason)`.

  `Arca.Repo` and `Arca.ControlPlane` own these. Every other function the
  scan finds is rostered below by why it is not the fence or the reading:
  a new one fails, and a rostered one that no longer is one fails too.
  """

  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)
  @owners [[:Arca, :Repo], [:Arca, :ControlPlane]]

  # Functions that check the member's slot inside a transaction they open,
  # each with refusals, locks or answers of its own that `owned/3` and
  # `owned/4` do not carry.
  @fences %{
    {"arca/agent_storage.ex", "replace_projection/4"} =>
      "a projection replace under an attempt's provisioning claim, checked inside the projection's own transaction (`Arca.ProvisioningClaims.hold?/4`)",
    {"arca/entry_storage.ex", "under_claim/3"} =>
      "a row write under an attempt's provisioning claim, which holds the claim row and verifies its slot (`Arca.ProvisioningClaims.hold?/4`)",
    {"arca/consumer_receipts.ex", "record/4"} =>
      "a receipt under a job claim: the claim judged before and after the slot check, each loss refused as itself",
    {"arca/cards.ex", "close_record/4"} =>
      "a canvas's send record with nothing to deliver is receipted under the thread's lock, where its batch is read once more, judged under the consumer's job claim and slot as `record/4` judges one (`Arca.ConsumerReceipts.record!/4`), so the receipt lands only while the thread is gone, archived or holds no batch",
    {"arca/turn_storage.ex", "refuse_opening/4"} =>
      "an opening refused for good carries the consumer's refused receipt, judged under its job claim and slot as `record/4` judges one (`Arca.ConsumerReceipts.record!/4`), so the receipt lands exactly when the server's error report does",
    {"arca/turn_storage.ex", "nudge_round/4"} =>
      "the server's nudge of a quiet workspace thread is accepted under the nudging job's claim and the member's slot, judged last in its writing transaction as `record/4` judges a receipt's, so a claim or slot lost admits no turn and writes no row",
    {"arca/turn_storage.ex", "accept_message/3"} =>
      "a crew delivery's acceptance carries the consumer's receipt, judged under its job claim and slot as `record/4` judges one (`Arca.ConsumerReceipts.record!/4`), so the receipt lands exactly when the row does; the server's post of a wait carries the nudging job's claim and the member's slot, judged last in the same transaction, so a claim or slot lost lands no post; any other acceptance checks no slot",
    {"arca/budget_reservations.ex", "charge/5"} =>
      "a charge: the authorizing attempt, the reservation and the attempt's root judged first, each refused as itself, then the slot checked with the charge's runner, the owner of the slot verified (`Arca.ControlPlane.claimant!/2`)",
    {"arca/turn_storage.ex", "start/3"} =>
      "a turn's start: the turn's fence, root and thread claim judged first, then the slot checked with the runner it names, the owner of the slot verified (`Arca.ControlPlane.claimant!/2`)",
    {"arca/turn_storage.ex", "resume/3"} =>
      "a paused turn taken up again: the turn, its work lock and its standing judged first, then the slot checked with the runner it names, the owner of the slot verified (`Arca.ControlPlane.claimant!/2`)",
    {"arca/turn_storage.ex", "takeover/3"} =>
      "a turn's recovery: the turn, its recovery spend and its thread judged first, then the slot checked with the successor attempt's holder and the turn's runner (`Arca.ControlPlane.claimant!/2`)",
    {"arca/turn_storage.ex", "pause_recovered/3"} =>
      "a recovered turn set down: the turn, its work lock and its thread judged first, then the slot checked with the successor attempt's holder and the turn's runner (`Arca.ControlPlane.claimant!/2`)",
    {"arca/cron_schedule.ex", "guarded/4"} =>
      "a generic schedule writer: the row locked tenant-scoped first, then the slot checked (`slot_fence/1`)",
    {"arca/decision_log.ex", "write_admission/3"} =>
      "a decision's write: the slot checked first in a transaction under the audit write turn and the writer's pool deadline, which `owned/3` does not carry, and a refusal answered as an audit failure",
    {"arca/decision_log.ex", "write_completion/5"} =>
      "a completion's write: the slot checked first in a transaction under the audit write turn and the writer's pool deadline, which `owned/3` does not carry, and a refusal answered as an audit failure",
    {"arca/job_claims.ex", "under_slot/3"} =>
      "a job claim's take, renewal or release under the slot checked with the claim's owner, which may name the slot's activation as its prefix, answering the claim's own `{:busy, row}`, `:lapsed` and `:taken` as well as its row",
    {"arca/execution.ex", "admit/5"} =>
      "an admission: the athanor's standing first, then the slot checked with the attempt's holder (`Arca.ControlPlane.claimant!/2`), the execution-then-attempt locks after, and the slot checked again before its event (`Arca.ControlPlane.verify_member!/1`)",
    {"arca/fenced_publication.ex", "publish/5"} =>
      "a publication under the writer's slot inside the publication step, with its declared refusals (`:stale`, `:budget`)",
    {"arca/fenced_publication.ex", "remove/5"} =>
      "a removal under the writer's slot inside the publication step, with its declared refusals (`:stale`, `:budget`)",
    {"arca/file_offers.ex", "commit_acceptance/5"} =>
      "an acceptance's second step, under the slot its first step read, beside the offer's own turn",
    {"arca/provisioning_claims.ex", "claim/5"} =>
      "a claim's take, which answers `{:busy, row}` as well as `{:ok, row}` and commits either, under the caller's slot",
    {"arca/provisioning_claims.ex", "under_slot/2"} =>
      "a write whose answer commits whatever it is, under the caller's slot",
    {"arca/schedule_occurrences.ex", "claim/4"} =>
      "an occurrence claim: the schedule row locked first, then the slot checked with its claimant, which must be the slot's owner (`Arca.ControlPlane.claimant!/2`)",
    {"arca/schedule_occurrences.ex", "recover/4"} =>
      "a recoverer's take of an abandoned occurrence, under the slot checked with its claimant (`Arca.ControlPlane.claimant!/2`), answering `:held` to the loser as well as `:ok`",
    {"arca/schedule_occurrences.ex", "ending/4"} =>
      "an occurrence's end (`finish/6`, `settle_dead/5`): the occurrence row locked first, then the slot checked (`Arca.CronSchedule.slot_fence/1`), then the compare-and-set on its claimant and execution",
    {"arca/security_transitions.ex", "run/4"} =>
      "a denial or an allow under the slot its caller names, within the transitions' one-minute deadline, which `owned/4`'s default checkout does not carry",
    {"arca/security_transitions.ex", "restore/2"} =>
      "the restore transition under the slot the boot names, refused as `:slot_lost`, within its deadline",
    {"arca/security_transitions/issuance.ex", "owned/2"} =>
      "a transaction step its callers rescue around: `Arca.ApiKeyStorage.create_key/3` and `Arca.WebhookStorage.create_webhook/3` read a raised unique-index violation as `{:error, :already_exists}`, which `owned/3`'s own rescue would answer `{:error, :database_error}`",
    {"arca/storage_units.ex", "move_pointer/7"} =>
      "a pointer move: the slot and an attempt's claim row verified under the transaction's write lock, the compare in the update's WHERE",
    {"arca/storage_units.ex", "register_draft/4"} =>
      "a draft's take: the slot or claim the holder's token names is read, not the caller's, so a dead writer's draft is freed; a writer holding no slot is never refused here, since the commit verifies its own",
    {"arca/storage_units.ex", "stamped_retire/4"} =>
      "a retire under the slot and an attempt's claim row, as a pointer move is"
  }

  # Functions that read a step's answer themselves, each with why it is
  # not `committed/1`'s reading.
  @readings %{}

  test "no Arca module writes its own fence or its own reading" do
    modules = tree()
    assert length(modules) > 50, "the scan read no code — it is not reading"

    %{fences: fences, readings: readings} = scan(modules)

    # The owners' own definitions are what the scan looks for.
    owners = scan(modules, [])
    assert {"arca/repo.ex", "owned/5"} in owners.fences
    assert {"arca/repo.ex", "committed/1"} in owners.readings

    assert fences -- Map.keys(@fences) == [],
           "these functions open their own slot fence: use Arca.Repo.owned/3 or owned/4, or roster them with why they differ: #{inspect(fences -- Map.keys(@fences))}"

    assert readings -- Map.keys(@readings) == [],
           "these functions read {:ok, value} or roll back themselves: use Arca.Repo.committed/1, or roster them with why they differ: #{inspect(readings -- Map.keys(@readings))}"

    assert Map.keys(@fences) -- fences == [],
           "these rostered fences are gone: remove them from the roster: #{inspect(Map.keys(@fences) -- fences)}"

    assert Map.keys(@readings) -- readings == [],
           "these rostered readings are gone: remove them from the roster: #{inspect(Map.keys(@readings) -- readings)}"
  end

  test "a fence written another way is still a fence, and a write through owned/3 is not" do
    planted =
      planted_module("arca/planted.ex", ~S'''
      defmodule Arca.Planted do
        alias Arca.Repo.Errors

        # The cron form: a caller-supplied slot, checked through a helper,
        # the answer read by Arca.Repo.committed/1.
        defp fenced(tag, slot, write) do
          Errors.with_db_rescue(tag, fn ->
            Arca.Repo.locking_transaction(fn ->
              case held(slot) do
                :ok -> write.() |> Arca.Repo.committed()
                {:error, :not_owner} -> Arca.Repo.rollback(:not_owner)
              end
            end)
          end)
        end

        defp held(slot) do
          case Arca.ControlPlane.verify_held(slot) do
            :ok -> :ok
            :lost -> {:error, :not_owner}
          end
        end

        # The nine's form, with a comment between the slot read and the
        # transaction, and its own reading.
        defp guarded(write) do
          with {:ok, slot} <- Arca.ControlPlane.member_slot(write.instance) do
            # proves the slot first
            Arca.Repo.locking_transaction(fn ->
              case Arca.ControlPlane.verify_held(slot) do
                :ok -> settle(write.())
                :lost -> Arca.Repo.rollback(:not_owner)
              end
            end)
          end
        end

        def settle({:ok, row}), do: row
        def settle({:error, why}), do: Arca.Repo.rollback(why)

        # The check handed, as a closure, to a function that opens the
        # transaction; and a public wrapper of the check in another module.
        def handed(write), do: run_locked(fn -> with :ok <- held(:none), do: write.() end)
        defp run_locked(step), do: Arca.Repo.locking_transaction(step)

        def remote(write) do
          Arca.Repo.locking_transaction(fn ->
            with :ok <- Arca.CronSchedule.slot_fence(write.instance), do: write.()
          end)
        end

        # A reading as a case, and a write through owned/3: only the first
        # is a reading, and neither is a fence.
        def read(step) do
          case step.() do
            {:ok, x} -> x
            {:error, e} -> Arca.Repo.rollback(e)
          end
        end

        def through_owned(write), do: Arca.Repo.owned(write.instance, "Arca.Planted", write)

        # The check two local hops away, called; captured and applied inside
        # the transaction; and captured as the transaction's own function.
        defp hop1(slot), do: hop2(slot)
        defp hop2(slot), do: Arca.ControlPlane.verify_held(slot)
        defp checked, do: hop2(:none)

        def two_hop(write) do
          Arca.Repo.locking_transaction(fn ->
            case hop1(:none) do
              :ok -> write.()
              :lost -> Arca.Repo.rollback(:not_owner)
            end
          end)
        end

        def captured(write) do
          Arca.Repo.locking_transaction(fn ->
            with :ok <- (&hop2/1).(:none), do: write.()
          end)
        end

        def passed, do: Arca.Repo.locking_transaction(&checked/0)

        # The same check inside Repo.transaction and Repo.transact, which
        # locking_transaction/2 runs, called as the alias names them.
        def plain(write) do
          Arca.Repo.transaction(fn ->
            with :ok <- hop2(:none), do: write.()
          end)
        end

        def transacted(write) do
          Repo.transact(fn -> with :ok <- hop2(:none), do: write.() end, [])
        end

        def read_fenced(write) do
          Arca.Repo.read_transaction(fn -> with :ok <- hop2(:none), do: write.() end)
        end
      end
      ''')

    %{fences: fences, readings: readings} = scan([planted | tree()])

    assert for({"arca/planted.ex", fun} <- fences, do: fun) ==
             [
               "captured/1",
               "fenced/3",
               "guarded/1",
               "handed/1",
               "passed/0",
               "plain/1",
               "read_fenced/1",
               "remote/1",
               "transacted/1",
               "two_hop/1"
             ]

    assert for({"arca/planted.ex", fun} <- readings, do: fun) == ["read/1", "settle/1"]
  end

  defp tree do
    for path <- Path.wildcard(Path.join(@lib, "**/*.ex")),
        do: module(Path.relative_to(path, @lib), Prima.Test.SourceTree.quoted(path))
  end

  defp planted_module(relative, source), do: module(relative, Code.string_to_quoted!(source))

  # A source file's module: its name, and each function's clauses as
  # `{args, body}` by `{name, arity}`.
  defp module(relative, ast) do
    # A pipe is the call it pipes into, its left side the first argument,
    # so every call is seen with the arity it has.
    ast =
      Macro.postwalk(ast, fn
        {:|>, _, [lhs, {callee, meta, args}]} when is_list(args) -> {callee, meta, [lhs | args]}
        node -> node
      end)

    name =
      case ast do
        {:defmodule, _, [{:__aliases__, _, name} | _]} -> name
        _ -> []
      end

    {_, clauses} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, body]} = node, acc when kind in [:def, :defp] and is_list(body) ->
          {fun, args} =
            case head do
              {:when, _, [{fun, _, args} | _]} -> {fun, args}
              {fun, _, args} -> {fun, args}
            end

          args = List.wrap(args)
          {node, [{{fun, length(args)}, {args, body}} | acc]}

        node, acc ->
          {node, acc}
      end)

    %{
      relative: relative,
      name: name,
      funs: clauses |> Enum.reverse() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    }
  end

  # Every fence and reading outside the `owners`' modules, as
  # `{relative path, "fun/arity"}`, sorted.
  defp scan(modules, owners \\ @owners) do
    checks = grown(modules, &checks?/3, [{[:Arca, :ControlPlane], {:verify_held, 1}}])

    openers =
      grown(modules, &opens?/3, [
        {[:Arca, :Repo], {:transaction, 1}},
        {[:Arca, :Repo], {:transaction, 2}},
        {[:Arca, :Repo], {:transact, 1}},
        {[:Arca, :Repo], {:transact, 2}},
        {[:Arca, :Repo], {:locking_transaction, 1}},
        {[:Arca, :Repo], {:locking_transaction, 2}}
      ])

    in_scope = Enum.reject(modules, &(&1.name in owners))

    %{
      fences:
        Enum.sort(
          for m <- in_scope,
              {fun, clauses} <- m.funs,
              fence?(clauses, m, checks, openers),
              do: {m.relative, label(fun)}
        ),
      readings:
        Enum.sort(
          for m <- in_scope,
              {fun, clauses} <- m.funs,
              reading_in?(clauses),
              do: {m.relative, label(fun)}
        )
    }
  end

  defp label({fun, arity}), do: "#{fun}/#{arity}"

  # The functions, as `{module name, {fun, arity}}`, that `property` holds
  # for given those already found, from `seeds`: grown to its fixed point.
  defp grown(modules, property, seeds) do
    grow = fn known ->
      for m <- modules,
          {fun, clauses} <- m.funs,
          property.(clauses, m, known),
          into: known,
          do: {m.name, fun}
    end

    Stream.iterate(MapSet.new(seeds), grow)
    |> Stream.chunk_every(2, 1)
    |> Enum.find(fn [a, b] -> a == b end)
    |> hd()
  end

  # Whether `ast` calls a function `known` holds: one of its own module's,
  # or one of another module named by the last part of its alias. A capture
  # (`&fun/1`, `&Mod.fun/1`) is a call of the function it captures, applied
  # where it stands or passed on.
  defp calls?(ast, m, known) do
    remote = MapSet.new(for {name, fun} <- known, name != [], do: {List.last(name), fun})

    {_, hit} =
      Macro.prewalk(ast, false, fn
        node, true ->
          {node, true}

        {:&, _, [{:/, _, [{{:., _, [{:__aliases__, _, alias}, fun]}, _, _}, arity]}]}, false
        when is_atom(fun) and is_integer(arity) ->
          {nil, MapSet.member?(remote, {List.last(alias), {fun, arity}})}

        {:&, _, [{:/, _, [{fun, _, ctx}, arity]}]}, false
        when is_atom(fun) and is_atom(ctx) and is_integer(arity) ->
          {nil, MapSet.member?(known, {m.name, {fun, arity}})}

        {{:., _, [{:__aliases__, _, alias}, fun]}, _, args} = node, false when is_list(args) ->
          {node, MapSet.member?(remote, {List.last(alias), {fun, length(args)}})}

        {fun, _, args} = node, false when is_atom(fun) and is_list(args) ->
          {node, MapSet.member?(known, {m.name, {fun, length(args)}})}

        node, false ->
          {node, false}
      end)

    hit
  end

  # Code that reaches the slot check. A call of `Arca.Repo.owned/3` or
  # `owned/4` does not: the write it runs is the caller's code.
  defp checks?(ast, m, known),
    do: calls?(ast, m, MapSet.reject(known, &match?({[:Arca, :Repo], {:owned, _}}, &1)))

  # Code that opens a locking transaction.
  defp opens?(ast, m, known), do: calls?(ast, m, known)

  # A call that opens a transaction, other than `Arca.Repo.owned/3` and
  # `owned/4`, around code that reaches the check: one of its arguments.
  defp fence?(clauses, m, checks, openers) do
    opener? = fn call -> not owned?(call) and opens?(bare(call), m, openers) end
    reaches? = &checks?(&1, m, checks)

    {_, hit} =
      Macro.prewalk(clauses, false, fn
        node, true ->
          {node, true}

        node, false ->
          {node, around?(node, opener?, reaches?)}
      end)

    hit
  end

  defp around?({_, _, args} = call, opener?, reaches?) when is_list(args),
    do: opener?.(call) and Enum.any?(args, reaches?)

  defp around?(_node, _opener?, _reaches?), do: false

  # The call alone, its arguments blanked, so that only the call itself,
  # not a call among its arguments, is asked whether it opens.
  defp bare({callee, meta, args}) when is_list(args),
    do: {callee, meta, Enum.map(args, fn _ -> nil end)}

  defp bare(node), do: node

  defp owned?({{:., _, [{:__aliases__, _, [:Arca, :Repo]}, :owned]}, _, _}), do: true
  defp owned?(_call), do: false

  # A reading among a function's own clauses, or among the clauses of any
  # `case` or `fn` inside it.
  defp reading_in?(clauses) do
    own = for {[arg], [do: body]} <- clauses, do: {arg, body}

    {_, hit} =
      Macro.prewalk(clauses, reading?(own), fn
        node, true ->
          {node, true}

        [{:->, _, _} | _] = arrows, false ->
          {arrows, reading?(for {:->, _, [[arg], body]} <- arrows, do: {arg, body})}

        node, false ->
          {node, false}
      end)

    hit
  end

  defp reading?(pairs), do: Enum.any?(pairs, &value?/1) and Enum.any?(pairs, &rollback?/1)

  defp value?({{:ok, {var, _, ctx}}, {var, _, ctx2}}) when is_atom(ctx) and is_atom(ctx2),
    do: true

  defp value?(_pair), do: false

  defp rollback?({{:error, {var, _, ctx}}, body}) when is_atom(ctx), do: rolls_back?(body, var)
  defp rollback?(_pair), do: false

  defp rolls_back?({{:., _, [{:__aliases__, _, alias}, :rollback]}, _, [{var, _, _}]}, var),
    do: List.last(alias) == :Repo

  defp rolls_back?({:rollback, _, [{var, _, _}]}, var), do: true
  defp rolls_back?(_body, _var), do: false
end
