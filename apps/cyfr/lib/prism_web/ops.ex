# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Ops do
  @moduledoc """
  The console's adapter onto the operation catalog.

  All tool invocations go through `Sanctum.Gate.call_external/3`
  using the `Sanctum.Context` stored in socket assigns — in-process: the
  gate, the contract and the handler on the LiveView's own process, with
  no task, timeout or wire encoding between them.

  ## Mutation scope

  Entry, execution, schedule, credential, webhook, connection,
  admission and chat changes, a message's attachments among them, use the
  operation catalog and its authorization gate.

  A person's own UI preferences, time zone and read marks, cache
  invalidation, the browser's own sign-out, the person's own terminal
  sessions (`Opus.Programs`, under their own context) and a watch they
  hold on their browser's window (`Opus.Browser`) call their domain
  functions directly.

  PrismWeb.ToolSeamTest checks the allowed direct domain calls.

  ## Result keys

  `call_tool/3` returns a built-in handler's Elixir term verbatim: atom
  keys, while a field decoded from a stored JSON column keeps its string
  keys. Proxied `server:tool` calls carry decoded JSON throughout. A page
  reads the one shape its producer sends.

  ## Names

  A page names what it calls in one of two forms: an operation's one
  name, `tool.action` (`Prima.OperationName`), with arguments that name
  no action, or an outside server's tool, `server:tool`, whose arguments
  are its own and reach the gate as sent.
  """

  require Logger

  @doc """
  Call the operation `name` names with the socket's context, or with a
  context directly, as the console's call: it comes in by the door
  `screen` (`Prima.Via`). `name` is an operation's name, `tool.action`,
  or an outside server's tool, `server:tool` (its colon tells it, as the
  catalog tells it); see "Names" above.

  The context form supports supervised tasks that have no LiveView socket.
  Either way the context passes `CyfrWeb.ContextGuard.check/1` first: one
  older than the freshness bound is revalidated for this call, and one
  that no longer stands is the call's refusal — nothing is dispatched.
  That refusal never reaches the gate, so it is recorded here as the one
  admission decision of the call, as an entry records a refusal it makes
  before the gate; a call the gate is reached for is the gate's to record.
  The record keeps the person and names no tenant, whatever the state of
  the athanor the context names, as a refusal before sign-in is filed. A
  socket with no context is refused `:no_context` and records nothing:
  there is no caller to attribute it to.

  Once the context stands, an operation's name and arguments are taken to
  the gate's form (`Prima.OperationName.call/2`) before anything else:
  arguments that name an action, or a name that is not an operation's
  (a page's own bug), are refused `invalid_argument` with its sentence,
  recorded here as a refusal before the gate under the person and their
  athanor, and nothing is dispatched.

  A sensitive change the call makes may answer the consent signal
  `{:error, {:confirmation_required, %{id: id, …}}}`. Once the person
  proved that confirmation, the page repeats the same call with
  `confirmation_id: id` in `opts`, and the repeat carries the id in its
  context (`Sanctum.Context`'s `confirmation_id`), where the deciding site
  consumes it. A confirmation is for its one change: the id rides this
  call alone, never the socket's context.

  Returns `{:ok, result}` or `{:error, reason}`.
  """
  def call_tool(socket_or_context, name, args \\ %{}, opts \\ [])

  def call_tool(%Sanctum.Context{} = ctx, name, args, opts) when is_list(opts) do
    # The console's call comes in by its own door (`Prima.Via`), whatever
    # door the context it was handed carries.
    ctx = %{ctx | via: :screen}

    # Who is calling first: the guard re-reads a context past its bound.
    # Then the name, before anything of the operation.
    with {:ok, ctx} <- guarded(ctx, name),
         {:ok, {tool, args}} <- gate_form(ctx, name, args) do
      Sanctum.Gate.call_external(tool, confirming(ctx, opts), args)
    end
  end

  def call_tool(socket, name, args, opts) when is_list(opts) do
    case socket.assigns do
      %{context: %Sanctum.Context{} = ctx} -> call_tool(ctx, name, args, opts)
      _ -> {:error, :no_context}
    end
  end

  defp guarded(ctx, name) do
    case CyfrWeb.ContextGuard.check(ctx) do
      {:ok, ctx} ->
        {:ok, ctx}

      {:error, reason} = refused ->
        record_refusal(attributed(ctx), names(name), reason)
        refused
    end
  end

  # An outside server's tool goes to the gate as named, its arguments
  # untouched: an `"action"` among them is its own argument. Any other
  # name is an operation's, taken to the gate's form once.
  defp gate_form(ctx, name, args) when is_binary(name) do
    cond do
      String.contains?(name, ":") ->
        {:ok, {name, args}}

      is_map(args) and not is_struct(args) ->
        converted(ctx, name, args)

      # Arguments that are no object go to the gate under the tool the name
      # names, whose admission refuses them as it refuses any caller's.
      true ->
        with {:ok, {tool, _named}} <- converted(ctx, name, %{}), do: {:ok, {tool, args}}
    end
  end

  # The screen's name is a string: anything else, the guest's pair
  # `{tool, action}` among them, is no name here, and is refused as the
  # string that names nothing is.
  defp gate_form(ctx, _name, _args), do: converted(ctx, "", %{})

  defp converted(ctx, name, args) do
    case Prima.OperationName.call(name, args) do
      {:ok, call} ->
        {:ok, call}

      {:error, reason} = refused ->
        record_refusal(ctx, names(name), reason)
        refused
    end
  end

  # The tool and action a decision names: an operation's as its name
  # reads, an outside tool by its key and no action, and none for what is
  # not a name.
  defp names(name) when is_binary(name) do
    if String.contains?(name, ":") do
      {name, nil}
    else
      case Prima.OperationName.parse(name) do
        {:ok, names} -> names
        :error -> {nil, nil}
      end
    end
  end

  defp names(_name), do: {nil, nil}

  # A refusal before the gate as the call's one decision, through the path
  # an entry records one on (`Sanctum.Decisions.refused/3`): under the
  # context it is handed (the guard's under no tenant, `attributed/1`), on
  # the plane every ingress takes, with the operation it named and the
  # reason. The call id is minted for it, never a call id the context
  # still carries from an earlier call; the request id is the context's
  # when it has one, as the gate takes it, and a new one otherwise. Audit
  # never decides the refusal: the call is refused whether or not the
  # record lands.
  defp record_refusal(ctx, {tool, action}, reason) do
    decision =
      Sanctum.Decisions.refused(ctx, reason,
        request_id: ctx.request_id || Prima.UUID7.request_id(),
        plane: :external,
        tool: tool,
        action: action
      )

    Sanctum.Decisions.open(ctx, decision, %{input: %{}})
  end

  # A refusal the guard makes is filed under no tenant, whatever the state
  # of the athanor the refused context names, as a refusal before sign-in
  # is: it keeps the person, and the athanor's id reaches neither log.
  # `decision_logs` and `call_logs` rows are erased by athanor id when an
  # athanor is destroyed, and the room can be archived and destroyed at any
  # moment before this write lands, so no read of its state made first
  # could keep a row from outliving that erasure; there is no such read.
  # The swap empties the athanor for this audit write alone: it narrows
  # onto no athanor, grants nothing, and the context is never used to act.
  defp attributed(%Sanctum.Context{} = ctx), do: %{ctx | athanor_id: nil}

  # The confirmation a repeated change names, or none: a caller's own
  # `confirmation_id` never survives into a call that names none.
  defp confirming(ctx, opts) do
    case Keyword.get(opts, :confirmation_id) do
      id when is_binary(id) and id != "" -> %{ctx | confirmation_id: id}
      _none -> %{ctx | confirmation_id: nil}
    end
  end

  @doc """
  Call the operation `name` names, whose result is a list under `key`,
  and unwrap it.

  A list tool answers `{:ok, %{entries: [...]}}`-style maps. Anything
  else — including a refusal — comes back as `{:error, message}` through
  `error_message/1`, so a page shows one vocabulary of failure and never
  a raw term.
  """
  def fetch_list(socket, name, key, args \\ %{}) when is_atom(key) do
    case call_tool(socket, name, args) do
      {:ok, %{^key => list}} when is_list(list) -> {:ok, list}
      {:ok, other} -> {:error, error_message({:unexpected_shape, other})}
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  @doc """
  Run `fun`, a page's call made off its event (a `start_async/4` task),
  to its end whether or not the page is still there to show it: the task
  ignores the exit of the page it was started for, and of a component
  removed meanwhile, since a call stopped in flight may already have done
  what it asked. Its supervisor stops it with the node. A raise is logged
  and answered `{:error, :unavailable}`, so the page never stays waiting.

  The call is work of `instance`'s opening: the task takes a ticket of its
  gate (`Cyfr.Instances.Gate`) before `fun` and holds it until `fun`
  returns, so a close counts it as busy after the page's own socket, and
  that socket's ticket, are gone. A refused admission runs nothing and is
  the call's answer: `{:error, :closing}` while the opening closes, and
  `{:error, :control_plane_lost}` once it has ended or no longer acts, as
  every admission of an opening that does not act answers. The openings'
  registry gone with its tree, between a page's press and the admission,
  is that case here too: the gate's lookup raises then
  (`Cyfr.Instances.Registry.lookup/1`), before anything ran, and the
  task answers the lost control plane, so its page ends the wait as for
  any refusal.
  """
  @spec run_to_end(Prima.Instance.t(), (-> result)) ::
          result | {:error, :unavailable | :closing | :control_plane_lost}
        when result: term()
  def run_to_end(%Prima.Instance{} = instance, fun) when is_function(fun, 0) do
    # Before the admission: a page that exits while the gate answers must
    # not end the task its ticket is then issued to.
    Process.flag(:trap_exit, true)

    case admitted(instance, fun) do
      {:ok, result} -> result
      {:error, :closing} = closing -> closing
      {:error, :closed} -> {:error, :control_plane_lost}
    end
  end

  # `fun`'s own raises are answered inside the ticket (`answered/1`), so
  # an `ArgumentError` out of the admission is the registry's: no table
  # to look the gate up in, and nothing has run.
  defp admitted(instance, fun) do
    Cyfr.Instances.Gate.held(instance, fn -> answered(fun) end)
  rescue
    ArgumentError -> {:error, :closed}
  end

  defp answered(fun) do
    fun.()
  catch
    kind, reason ->
      Logger.error(
        "[PrismWeb.Ops] a page's call crashed: " <>
          Prima.LogFilter.format_exception(kind, reason, __STACKTRACE__)
      )

      {:error, :unavailable}
  end

  @doc """
  What a page asks before it calls the action `operation` on what `named`
  names, in the owner's words (`Sanctum.Catalog.words/1`): the words'
  title followed by the name, and their sentence. A page writes no
  question of its own for an action whose owner declares its words, save
  where one action is several acts the page offers apart, each asked in
  words that say what that act alone does: `door.remove` is Remove,
  Unblock and Cancel their place on the People page.
  """
  @spec asked(String.t(), String.t()) :: %{title: String.t(), sentence: String.t()}
  def asked(operation, named) when is_binary(operation) and is_binary(named) do
    %{title: title, sentence: sentence} = Sanctum.Catalog.words(operation)
    %{title: "#{title} #{named}?", sentence: sentence}
  end

  @doc """
  One user-facing sentence for a tool failure.

  Every refusal renders through the table (`Sanctum.Refusals.render/1`), the
  same sentence on the wire and the page: a bare sentence as its own
  words, an authorization refusal through its vocabulary, anything else
  logged and generalized — internal terms never reach the page.
  """
  def error_message(reason)
  def error_message(:no_context), do: "Not signed in."
  def error_message(reason), do: Sanctum.Refusals.render(reason)

  @doc """
  The call document a page's form names: `function`, and `text`, the
  arguments as the person wrote them, a JSON object keyed by parameter
  name, or nothing for none. The text is read strictly, as text first
  entering CYFR (`Prima.Json.decode_strict!/1`), then held to the call
  document's grammar (`Prima.Call.new/2`). Answers `{:ok, call}` or
  `{:error, sentence}`: text that is not JSON, a member repeated in any
  object (named by its path), anything but an object, or a function that
  is not a canonical name.
  """
  @spec read_call(term(), String.t()) :: {:ok, Prima.Call.t()} | {:error, String.t()}
  def read_call(function, text) when is_binary(text) do
    with {:ok, args} <- read_args(String.trim(text)) do
      case Prima.Call.new(function, args) do
        {:ok, call} -> {:ok, call}
        {:error, :function} -> {:error, "Choose one of the reagent's functions to run."}
      end
    end
  end

  defp read_args(""), do: {:ok, %{}}

  defp read_args(text) do
    case Prima.Json.decode_strict!(text) do
      %{} = object ->
        {:ok, object}

      _other ->
        {:error,
         "The arguments must be a JSON object keyed by parameter name, " <>
           "such as {\"city\": \"Lisbon\"}."}
    end
  rescue
    Jason.DecodeError ->
      {:error, "The arguments are not valid JSON."}

    # `Prima.Json` names the repeat and its path: "repeated member at /city".
    error in ArgumentError ->
      {:error, "The arguments have a #{error.message}: write each member once."}
  end
end
