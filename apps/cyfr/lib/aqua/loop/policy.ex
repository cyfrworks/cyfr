# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.Policy do
  @moduledoc """
  What a resolved call may do: run, ask its person first, or be refused
  with a sentence — and whether it may run beside others.

  A call is decided in this order:

    1. **Shown, not run.** The `ui` event runs: it only shows the person
       something. So does the turn's own start of its program brain
       (`:host_start`), which is no call of its job.
    2. **Not offered.** A call whose key the turn's offered set
       (`Aqua.Offered`) does not hold is refused; a browser action the
       person's browser setting turned off is refused in the browser's
       own words, in either mode. A launch is offered by `execution.run`
       or `execution.run_stream`, an outside server's tool by its
       `server:tool`.
    3. **Run, or ask first.** Under the soul's `tools_mode` `automatic`
       every offered call runs. Under `manual` (`:tools_mode`) each asks
       first, `{:ask, key, then}`: `key` its
       key as the offered set holds it, `then` what it does once its
       person allows it. The loop asks the `tool <key>` question for the
       call's step (`Sanctum.Questions.ask_step/3`), which a standing
       always or no answers at once. The mode is read as each call runs,
       so a switch holds from the next call of every running turn; an edit
       of the tool list holds from the next turn. A crew member's access is its harness's own setting
       (`Opus.Brain`), never a step here.

  A launch is refused when its reference names no entry. A launch that
  runs is decided `{:run, decided}`: the call, which `Aqua.Launch` holds
  the run to as it dispatches (`t:Aqua.Launch.decided/0`). The account it
  names (`connection`) is the name of one of the person's own entries,
  which the run's admission checks; the reagent runs on its own manifest,
  and its person's answers decide which entry a line uses.

  `answer_of/1` says what a call's answer is to the model that asked:
  a scroll, CYFR's own words, or outside data, which the loop frames its
  result row by (`Aqua.Reader`).

  `threads_of/3` names the threads whose posts a call's result carries
  into its turn: a catalog action's as its operation declares them
  (`Prima.Operation.read_threads/3`), and a hand's child's read threads,
  as its completion result carries them (`child_threads/1`).
  """

  alias Aqua.Loop.Binding.Call

  @typedoc """
  What a call does: run, a launch with what its decision read; ask its
  person first, by its key, then do what it would; or be denied or
  refused, with a sentence.
  """
  @type decision ::
          :run
          | {:run, Aqua.Launch.decided()}
          | {:ask, String.t(), :run | {:run, Aqua.Launch.decided()}}
          | {:deny, String.t()}
          | {:refuse, String.t()}

  @doc """
  The decision for `call` among the `offered` set. A restricted turn's
  calls reach here only when replay-safe (`Aqua.Loop` denies the rest
  first). Every member is offered the same set on every job.
  `opts`: `:host_start` (true for the turn's own start of its program
  brain, which is no call of its job), `:title` (the member's title, which
  a refusal names) and `:tools_mode` (the soul's, `:automatic` when
  absent).
  """
  @spec decide(Call.t(), Aqua.Offered.t(), keyword()) :: decision()
  def decide(%Call{} = call, offered, opts) when is_map(offered) do
    cond do
      call.kind == :ui -> :run
      Keyword.get(opts, :host_start) == true -> :run
      true -> decide_offered(call, offered, opts)
    end
  end

  @doc """
  Whether `call` is reviewed as safe to run again after an uncertain
  outcome (`recovery: :replay_safe` on its action): a hand's read or a
  catalog read so declared; nothing else.
  """
  @spec replay_safe?(Call.t()) :: boolean()
  def replay_safe?(%Call{kind: :hand, tool: tool, action: action}),
    do: Sanctum.VirtualTools.recovery(tool, action) == :replay_safe

  def replay_safe?(%Call{kind: :catalog, tool: tool, action: action}),
    do: Aqua.Ops.replay_safe?(tool, action)

  def replay_safe?(%Call{}), do: false

  @doc """
  Whether `call` waits as long as it takes (`waits: true` on its action,
  read from the operation's one definition): a catalog call so declared;
  nothing else. A post answers such a call early (`Aqua.Loop`).
  """
  @spec waits?(Call.t()) :: boolean()
  def waits?(%Call{kind: :catalog, tool: tool, action: action}),
    do: Aqua.Ops.waits?(tool, action)

  def waits?(%Call{}), do: false

  @doc """
  The one call a note flush before a summary may make, `notes.keep`, by
  its tool and action: the flush's request offers it alone, and an ask of
  a flush's step runs only if it is this one (`Aqua.Loop`).
  """
  @spec flush_call() :: {String.t(), String.t()}
  def flush_call, do: {"notes", "keep"}

  defp decide_offered(%Call{} = call, offered, opts) do
    case Map.get(offered, offered_key(call)) do
      "offered" -> call |> offered() |> asked_first(offered_key(call), opts)
      "off" -> {:deny, Aqua.Providers.Browser.turned_off()}
      nil -> {:deny, "#{label(call)} is not among the tools #{title(opts)} is offered"}
    end
  end

  # A launch is refused when it names no entry.
  defp offered(%Call{kind: :launch, target: reference} = call) do
    if entry_ref?(reference),
      do: {:run, %{call: %{action: call.action, args: call.args}}},
      else: {:refuse, "#{inspect(reference)} is not an entry's reference, as r:local.x"}
  end

  defp offered(%Call{}), do: :run

  # Under `manual`, an offered call that would run asks its person first.
  defp asked_first({:refuse, _message} = refused, _key, _opts), do: refused

  defp asked_first(then, key, opts) do
    if Keyword.get(opts, :tools_mode) == :manual, do: {:ask, key, then}, else: then
  end

  # The key a call is offered under: an outside server's tool by its
  # `server:tool`, anything else by its `tool.action`.
  defp offered_key(%Call{kind: :external, tool: tool}), do: tool
  defp offered_key(%Call{} = call), do: key(call)

  @doc """
  The one label of a resolved call, as the person's list names it: an
  outside server's tool by its key `server:tool`, the `ui` event as
  `ui`, anything else by its operation's name (`Prima.OperationName`).
  """
  @spec label(Call.t()) :: String.t()
  def label(%Call{kind: :external, tool: tool}), do: tool
  def label(%Call{kind: :ui}), do: "ui"
  def label(%Call{} = call), do: key(call)

  defp title(opts), do: Keyword.get(opts, :title) || "Aqua"

  # Written only for a call the binding resolved (`Aqua.Loop.Binding`):
  # a hand, a catalog action or a launch whose tool and action its lookup
  # found, never what a caller sent.
  defp key(%Call{tool: tool, action: action}), do: Prima.OperationName.name(tool, action)

  @doc """
  Whether `call` may run beside other calls of the same batch: only a
  read does; a write, an execute and a destructive act run alone.
  """
  @spec overlap(Call.t()) :: :concurrent | :exclusive
  def overlap(%Call{kind: kind, tool: tool, action: action}) when kind in [:hand, :catalog] do
    if Aqua.Kinds.kind_for(tool, action) == :read, do: :concurrent, else: :exclusive
  end

  def overlap(%Call{}), do: :exclusive

  @doc """
  A batch of dispatch items split into the groups the loop runs in order:
  consecutive reads gather into one `{:concurrent, items}` group, and
  anything else stands alone as `{:exclusive, item}`, or as `{:launch,
  item}` for a launch step. A non-read flushes the reads waiting before it
  and stands alone, so no read after it joins it. Which calls share a
  group decides what runs beside what.
  """
  @spec group([map()]) :: [{:concurrent, [map()]} | {:exclusive | :launch, map()}]
  def group(items) when is_list(items) do
    {groups, pending} =
      Enum.reduce(items, {[], []}, fn item, {groups, reads} ->
        cond do
          launch?(item) -> {[{:launch, item} | gather(reads, groups)], []}
          concurrent?(item) -> {groups, [item | reads]}
          true -> {[{:exclusive, item} | gather(reads, groups)], []}
        end
      end)

    pending |> gather(groups) |> Enum.reverse()
  end

  defp gather([], groups), do: groups
  defp gather(reads, groups), do: [{:concurrent, Enum.reverse(reads)} | groups]

  defp launch?(%{step: %{kind: "launch"}}), do: true
  defp launch?(_item), do: false

  defp concurrent?(%{call: {:ok, %Call{} = call}}), do: overlap(call) == :concurrent
  defp concurrent?(_item), do: false

  defp entry_ref?(reference), do: match?({:ok, _}, Prima.EntryRef.parse(reference))

  @doc """
  What a model or hand child's answer says of its read threads:
  `{:carried, threads}` for a completion result carrying those its
  terminal write left (`Opus.Close.complete/3`); `:nothing_ran` for a
  refusal the gate made at admission, before any attempt existed
  (`%Prima.Refusal{stage: :admission}`); `:unknown` for anything else —
  a failure, a death, an answer of another shape — whose read threads
  only the child's row can tell. Row absence never says nothing ran:
  retention may prune a terminal child before its step closes.
  """
  @spec child_threads(term()) :: {:carried, [String.t()]} | :nothing_ran | :unknown
  def child_threads({:ok, %{read_threads: threads}}) when is_list(threads) do
    if Enum.all?(threads, &(is_binary(&1) and &1 != "")),
      do: {:carried, threads},
      else: :unknown
  end

  def child_threads({:error, %Prima.Refusal{stage: :admission}}), do: :nothing_ran
  def child_threads(_answer), do: :unknown

  # The families whose answers are CYFR's own words: its records of the
  # athanor's agents, notes, crew, threads, schedules, layout, shares and
  # system. `threads` (the shared threads, whose titles, names, lines and
  # state their members wrote) and `card` (whose cards on a shared board
  # its members set) are not among them. Every other family is outside
  # until it is named here.
  @own_families ~w(aqua notes crew thread workspace schedule layout share system)

  @doc """
  What `call`'s answer is: `:scroll` for a scroll read by name
  (`aqua.skill_get`); `:own` for a family whose answers are CYFR's own
  words, and the `ui` event; `:outside` for every
  other, an outside server's tool, a launch and a family not named among
  them, whose answer is what an outside source returned. Every answer of
  `threads` is outside too, the list of shared threads among them: their
  titles, the names in them, their lines and their state are what other
  people, or their pages, wrote, whatever it says. So is every answer of
  `card`: a card's title and fields, on a shared board, are its members'.
  An own answer that holds words from outside still reads as from outside
  (`outside?/2`).
  """
  @spec answer_of(Call.t()) :: :scroll | :own | :outside
  def answer_of(%Call{kind: kind}) when kind in [:external, :launch], do: :outside
  def answer_of(%Call{kind: :ui}), do: :own
  def answer_of(%Call{tool: "aqua", action: "skill_get"}), do: :scroll

  def answer_of(%Call{tool: tool}) when tool in @own_families, do: :own
  def answer_of(%Call{}), do: :outside

  @doc """
  Whether `answer`, one of `call`'s own family's (`answer_of/1`), holds
  words from outside, as its operation declares its answers
  (`Prima.Arg.outside?/2`).
  """
  @spec outside?(Call.t(), term()) :: boolean()
  def outside?(%Call{kind: :catalog, tool: tool, action: action}, answer) do
    operation = operation(tool, action)
    Prima.Arg.outside?(if(operation, do: Prima.Operation.entries(operation), else: []), answer)
  end

  def outside?(%Call{}, _answer), do: false

  @doc """
  The threads whose posts `call`'s `result` carries into its turn, read
  under `ctx`, the context the call was dispatched under. A catalog
  action's are its operation's `threads:` declaration's, read from the
  caller's actor and the answer (`Prima.Operation.read_threads/3`). A
  hand carries its child's read threads, as its completion result
  carries them (`child_threads/1`; a hand's failure names none, and the
  loop reads its child's row). Any other call carries none here: a
  launched reagent's join where its step closes.
  """
  @spec threads_of(Call.t(), term(), Sanctum.Context.t()) :: [String.t()]
  def threads_of(%Call{kind: :hand}, result, _ctx) do
    case child_threads(result) do
      {:carried, threads} -> threads
      _not_carried -> []
    end
  end

  def threads_of(
        %Call{kind: :catalog, tool: tool, action: action},
        result,
        %Sanctum.Context{} = ctx
      ),
      do:
        Prima.Operation.read_threads(operation(tool, action), Sanctum.Context.actor(ctx), result)

  def threads_of(%Call{}, _result, _ctx), do: []

  # The catalogued operation a catalog call names, nil when none declares
  # it, read from the operation table as a chain's tool call reads it
  # (`Opus.Host.Children`).
  defp operation(tool, action) when is_binary(action) do
    case Map.get(Sanctum.Catalog.operations(), tool) do
      {_module, %{operations: operations}} when is_list(operations) ->
        Enum.find(operations, &(&1.action == action))

      _undeclared ->
        nil
    end
  end

  defp operation(_tool, _action), do: nil
end
