# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.Binding do
  @moduledoc """
  The one host-side table from a model-visible call to what runs it.

  A model is handed each tool by its name, its action among its
  arguments; a page calls by the operation's one name, `tool.action`
  (`Prima.OperationName`), converted once to that form, an action among
  its arguments refused. The binding answers what a call is — a hand
  (`Aqua.Hands`, run as a root of its own on a local reagent, on that
  reagent's own manifest), a catalog action (dispatched in-chain through
  the one gate), an outside server's tool (`server__tool` to a model, a
  name of `outside_name/1`'s grammar alone, `server:tool` in the soul's
  list), the `ui` event, or an application
  launch — with the canonical operation every policy decision is made
  on: a `files` call inside the storage boundary is the storage
  operation of the same effect, an `execution.run` of a wrapped reagent's
  function is the hand it aliases, an `execution.run` of an agent is
  refused (a
  crew member is asked with `crew.ask`, never launched), and any other
  `execution.run` is a launch the loop hands to `Aqua.Launch` once the
  policy runs it, its arguments as the model wrote them, the
  account it names (`connection`) among them.

  `dispatch/2` runs a hand, a catalog call or an external call from a
  worker of the loop's: a hand as a root naming the turn and its step, a
  catalog or external call through the gate's turn entry with the turn's
  lineage; a launch and the `ui` event are the loop's to handle. `render/2` turns a result into the text
  the model reads.
  """

  alias Aqua.Hands

  defmodule Call do
    @moduledoc "One model-visible call, resolved to what runs it."

    @type kind :: :hand | :catalog | :external | :ui | :launch

    @type t :: %__MODULE__{
            kind: kind(),
            tool: String.t(),
            action: String.t() | nil,
            args: map(),
            target: String.t() | nil,
            model_name: String.t(),
            tool_call_id: String.t() | nil
          }

    @enforce_keys [:kind, :tool, :args]
    defstruct [:kind, :tool, :action, :args, :target, :model_name, :tool_call_id]
  end

  @ui_tool "ui"
  @max_result_bytes 256_000

  # An outside tool's name to a model, `<server>__<tool>`: each part
  # letters, digits, `_` and `-`, neither holding `__`, the server's not
  # ending in `_` and the tool's not beginning with one, so the name holds
  # exactly one `__` and splits there into one key. No tool is named
  # `resources` or `prompts`: those spell a server's reserved names, its
  # resources (`<server>:@resources`) and its prompts (`<server>:@prompts`),
  # always. The whole name is at most 64 characters, the least an API
  # provider CYFR runs documents.
  @server ~r/\A[A-Za-z0-9_-]*[A-Za-z0-9-]\z/
  @tool ~r/\A(?!(?:resources|prompts)\z)[A-Za-z0-9-][A-Za-z0-9_-]*\z/
  @reserved %{"@resources" => "resources", "@prompts" => "prompts"}
  @spelled Map.new(@reserved, fn {name, spelled} -> {spelled, name} end)
  @max_outside_name 64

  @doc """
  The name a model is handed an outside server's tool by, for its key
  `server:tool`: `server__tool`, when both names are of that grammar and
  the whole is at most 64 characters, so that one name spells one key on
  every turn and thread, and `server__resources` and `server__prompts` for
  the server's reserved names; `:error` for any other key.
  """
  @spec outside_name(String.t()) :: {:ok, String.t()} | :error
  def outside_name(key) when is_binary(key) do
    with [server, tool] <- String.split(key, ":", parts: 2),
         {:ok, spelled} <- spelled(tool),
         name = server <> "__" <> spelled,
         true <- outside?(server, name) do
      {:ok, name}
    else
      _ -> :error
    end
  end

  @doc """
  The key `server:tool` a handed outside name (`outside_name/1`) spells;
  `:error` for a name of no other grammar, which is never an outside
  tool's.
  """
  @spec host_name(String.t()) :: {:ok, String.t()} | :error
  def host_name(name) when is_binary(name) do
    with [server, spelled] <- String.split(name, "__", parts: 2),
         {:ok, tool} <- tool_of(spelled),
         true <- outside?(server, name) do
      {:ok, server <> ":" <> tool}
    else
      _ -> :error
    end
  end

  defp spelled(tool) do
    case @reserved do
      %{^tool => spelled} -> {:ok, spelled}
      _tool -> if tool?(tool), do: {:ok, tool}, else: :error
    end
  end

  defp tool_of(spelled) do
    case @spelled do
      %{^spelled => reserved} -> {:ok, reserved}
      _tool -> if tool?(spelled), do: {:ok, spelled}, else: :error
    end
  end

  defp tool?(tool), do: not String.contains?(tool, "__") and Regex.match?(@tool, tool)

  defp outside?(server, name),
    do:
      String.length(name) <= @max_outside_name and not String.contains?(server, "__") and
        Regex.match?(@server, server)

  @doc """
  Resolve one model call. `opts`: `:tool_call_id`. Answers the call with
  its canonical operation, or a refusal the loop records as the call's
  result. A dotted name is an operation's one name, converted first
  (`Prima.OperationName.call/2`): an `"action"` among its arguments,
  whatever its value, and a dotted name of no operation are refused
  `invalid_argument` before anything else reads the call. A call with an
  argument the canonical form (`Prima.JCS`) has no form for, at any
  depth, is refused `invalid_argument` before anything runs: a null,
  since an explicit null and an omitted argument can be two operations,
  a decimal number, or an integer past 2^53 - 1.
  """
  @spec resolve(String.t(), map(), keyword()) ::
          {:ok, Call.t()} | {:error, String.t() | {:invalid_argument, String.t()}}
  def resolve(name, args, opts \\ []) when is_binary(name) and is_map(args) do
    tool_call_id = Keyword.get(opts, :tool_call_id)

    result =
      cond do
        String.contains?(name, ".") ->
          resolve_dotted(name, args)

        refusal = unencodable(name, args) ->
          {:error, refusal}

        name == @ui_tool ->
          {:ok, %Call{kind: :ui, tool: @ui_tool, action: str(args, "action"), args: args}}

        true ->
          resolve_named(name, args)
      end

    case result do
      {:ok, call} -> {:ok, %{call | model_name: name, tool_call_id: tool_call_id}}
      error -> error
    end
  end

  # An operation's one name (no outside name, the `ui` event or handed
  # tool holds a dot) is the handed form once converted, so it passes
  # every check the handed form does and runs as nothing else: an action
  # among its arguments is refused before the canonical form or any lookup
  # reads it.
  defp resolve_dotted(name, args) do
    with {:ok, {tool, args}} <- Prima.OperationName.call(name, args) do
      case unencodable(name, args) do
        nil -> resolve_own(tool, args)
        refusal -> {:error, refusal}
      end
    end
  end

  # An outside server's tool by the one name that spells its key
  # (`host_name/1`); any other name is CYFR's own tool, its action carried
  # in its arguments, as every catalog tool's schema declares.
  defp resolve_named(name, args) do
    case host_name(name) do
      {:ok, key} -> {:ok, %Call{kind: :external, tool: key, action: nil, args: args, target: key}}
      :error -> resolve_own(name, args)
    end
  end

  defp resolve_own(tool, args) do
    case Map.pop(args, "action") do
      {action, rest} when is_binary(action) -> resolve_action(tool, action, rest)
      _ -> {:error, "unknown tool: #{tool}"}
    end
  end

  # The refusal of the first argument the canonical form refuses, in a
  # sentence the caller can act on, or nil when it takes them all.
  defp unencodable(name, args) do
    case Prima.JCS.encode(args) do
      {:ok, _canonical} ->
        nil

      {:error, refusal} ->
        Prima.JCS.call_refusal(name, refusal)
    end
  end

  defp resolve_action("execution", action, args) when action in ["run", "run_stream"] do
    reference = str(args, "reference")
    function = Map.get(args, "function")
    call_args = Map.get(args, "args") || %{}

    cond do
      Prima.AgentRef.agent_ref?(reference) ->
        {:error, "an agent is never run: ask a crew member with crew.ask instead"}

      true ->
        case Hands.canonical(reference, function, if(is_map(call_args), do: call_args, else: %{})) do
          {:ok, [%{tool: tool, action: canonical_action, args: canonical_args} | _]} ->
            {:ok,
             %Call{
               kind: :hand,
               tool: tool,
               action: canonical_action,
               args: canonical_args,
               target: Hands.reagent_for(tool)
             }}

          {:error, :not_virtual} ->
            {:ok,
             %Call{
               kind: :launch,
               tool: "execution",
               action: action,
               args: args,
               target: reference
             }}

          {:error, :unknown_operation} ->
            {:error, "#{reference}'s #{inspect(function)} is not a call Aqua's hands make"}
        end
    end
  end

  defp resolve_action("files", action, args) do
    case Hands.canonical_files(action, args) do
      # An entry's source is host-side: the files reagent's manifest
      # reaches `data/`, so the path never belonged to a hand.
      {:ok, %{tool: "source", action: canonical_action, args: canonical_args}} ->
        {:ok,
         %Call{kind: :catalog, tool: "source", action: canonical_action, args: canonical_args}}

      {:ok, %{tool: tool, action: canonical_action, args: canonical_args}} ->
        {:ok,
         %Call{
           kind: :hand,
           tool: tool,
           action: canonical_action,
           args: canonical_args,
           target: Hands.reagent_for(tool)
         }}

      {:error, :not_a_storage_operation} ->
        {:error, "files.#{action} has no storage equivalent inside data/storage/"}

      {:error, :unknown_operation} ->
        {:error, "unknown files action: #{action}"}
    end
  end

  defp resolve_action(tool, action, args) do
    cond do
      Hands.hand?(tool) ->
        if Map.has_key?(Hands.catalog()[tool].actions, action),
          do:
            {:ok,
             %Call{
               kind: :hand,
               tool: tool,
               action: action,
               args: args,
               target: Hands.reagent_for(tool)
             }},
          else: {:error, "unknown #{tool} action: #{action}"}

      Aqua.Ops.action_kind(tool, action) ->
        {:ok, %Call{kind: :catalog, tool: tool, action: action, args: args}}

      true ->
        {:error, "unknown tool: #{tool}.#{action}"}
    end
  end

  @doc """
  The reagent and the call document a hand call becomes
  (`Aqua.Hands.child_call/4`), a `files` call under `data/playground/` in
  `playground`, the turn's thread's folder there.
  """
  @spec child_input(Call.t(), String.t() | nil) ::
          {:ok, %{reagent: String.t(), call: Prima.Call.t()}} | {:error, String.t()}
  def child_input(call, playground \\ nil)

  def child_input(%Call{kind: :hand, tool: tool, action: action, args: args}, playground),
    do: Hands.child_call(tool, action, args, playground)

  def child_input(%Call{kind: kind}, _playground),
    do: {:error, "a #{kind} call builds no reagent's call"}

  @doc """
  Run a resolved call. `dispatch`: `:ctx` (guest-planed), `:root_ctx`
  (the actor's external-plane context a hand's root is admitted in),
  `:servers` (the digest of each outside server's revision the turn read,
  by name, `Aqua.Loop.Turn`), `:turn` (its row, as the loop holds it
  under its fence), `:step` (`%{id, generation}`),
  `:execution_id` (a hand's pre-minted id), `:playground` (the turn's
  thread's playground folder, `Aqua.Hands.playground_folder/1`),
  `:called_by_page` and `:page_tincture` (the tincture whose page made the
  call, `%{publisher, name}`, or nil). A hand runs as a root of its own
  on its reagent's own manifest (`Opus.run_root/4`), its caller the page's
  tincture when one made it, naming the turn and its step, its read
  threads seeded from the turn's; a catalog or external call goes
  through the gate's turn entry with the turn's lineage, an outside one
  on the revision of its server the turn read (`Sanctum.Gate.call_in_turn/4`).
  A launch and the `ui` event are not dispatched here.
  """
  @spec dispatch(Call.t(), map()) :: {:ok, term()} | {:error, term()}
  def dispatch(%Call{kind: :hand} = call, dispatch) do
    turn = Map.fetch!(dispatch, :turn)

    with {:ok, %{reagent: reagent, call: input}} <-
           child_input(call, Map.get(dispatch, :playground)) do
      Opus.run_root(
        Map.fetch!(dispatch, :root_ctx),
        reagent,
        input,
        page_caller(dispatch) ++
          [
            turn_id: turn.id,
            step: Map.fetch!(dispatch, :step),
            execution_id: Map.get(dispatch, :execution_id),
            # The turn's read threads as its row stands now: a thread it
            # joined since the loop read the turn reaches this run too.
            read_threads: Aqua.Tape.turn_threads(Map.fetch!(dispatch, :ctx), turn.id),
            retention_class: "chat_step"
          ]
      )
    end
  end

  def dispatch(%Call{kind: kind} = call, dispatch) when kind in [:catalog, :external] do
    args =
      case call.action do
        nil -> call.args
        action -> Map.put(call.args, "action", action)
      end

    Aqua.Ops.call_in_turn(
      call.tool,
      Map.fetch!(dispatch, :ctx),
      args,
      [
        lineage: lineage(dispatch),
        cancel_handle: Map.get(dispatch, :cancel_handle),
        runner: :supervised
      ] ++ offered_revision(call, dispatch)
    )
  end

  def dispatch(%Call{kind: kind}, _dispatch), do: {:error, {:not_dispatchable, kind}}

  # An outside call stands on the revision of its server the turn read,
  # which the server's owner checks; a server the turn read no revision
  # of reaches nothing.
  defp offered_revision(%Call{kind: :external, tool: key}, dispatch) do
    [server, _tool] = String.split(key, ":", parts: 2)
    [server_digest: dispatch |> Map.get(:servers, %{}) |> Map.get(server)]
  end

  defp offered_revision(%Call{}, _dispatch), do: []

  # A hand a tincture's page runs names that tincture its caller, nearer
  # than Aqua's turn (`Opus.Record`).
  defp page_caller(%{page_tincture: %{publisher: _, name: _} = tincture}),
    do: [caller: {:tincture, tincture}]

  defp page_caller(_dispatch), do: []

  @doc """
  The text a result becomes for the model. A hand's answer is its
  reagent's result (`Aqua.Hands.answer/3`): its `ok` value, as text or
  pretty JSON, or its `err` value, the reagent's own failure, which the
  model reads as an error; a catalog or external answer is pretty JSON;
  CYFR's error names its source. The projection copy is bounded
  (`max_result_bytes/0`); the canonical row keeps the digest and size of
  the whole.
  """
  @spec render(Call.t(), {:ok, term()} | {:error, term()}) :: %{
          text: String.t(),
          is_error: boolean()
        }
  def render(%Call{kind: :hand} = call, {:ok, %{output: output}}),
    do: hand_text(Hands.answer(call.tool, call.action, output))

  # A launched reagent's result is its own type's, read for nothing: the
  # model reads it whole.
  def render(%Call{kind: :launch}, {:ok, %{output: output}}),
    do: %{text: bounded(to_text(output)), is_error: false}

  def render(%Call{kind: :external, target: server}, {:error, reason}),
    do: %{
      text: bounded("Error from external server '#{server}': #{Aqua.Ops.render_refusal(reason)}"),
      is_error: true
    }

  # What a page's box says is beside the refusal, in a field of its own.
  def render(%Call{}, {:error, %Prima.Refusal{reason: {:page_box, box}} = refusal}),
    do: %{text: bounded(to_text(%{error: refusal.message, box: box})), is_error: true}

  def render(%Call{}, {:error, reason}),
    do: %{text: bounded("Error: " <> Aqua.Ops.render_refusal(reason)), is_error: true}

  def render(%Call{}, {:ok, result}), do: %{text: bounded(to_text(result)), is_error: false}

  @doc "The bound on a rendered result's bytes in the projection."
  def max_result_bytes, do: @max_result_bytes

  # The turn's lineage, which the gate admits while the turn stands at its
  # fence and stamps on the call's arguments (`Sanctum.Dispatch`): a turn
  # has no admitting call, so its call names no parent call.
  defp lineage(dispatch) do
    turn = Map.fetch!(dispatch, :turn)

    %{
      turn_id: turn.id,
      fence: turn.fence,
      step_id: Map.fetch!(dispatch, :step).id,
      thread_id: turn.thread_id,
      # Whether a page in Aqua's browser made the call through the turn.
      called_by_page: Map.get(dispatch, :called_by_page)
    }
  end

  defp hand_text(%{"ok" => value}), do: %{text: bounded(to_text(value)), is_error: false}

  defp hand_text(%{"err" => failure}),
    do: %{text: bounded("Error: " <> to_text(failure)), is_error: true}

  defp hand_text(other), do: %{text: bounded(to_text(other)), is_error: false}

  defp to_text(text) when is_binary(text), do: text
  defp to_text(nil), do: ""
  defp to_text(value), do: Jason.encode!(value, pretty: true)

  defp bounded(text) when byte_size(text) <= @max_result_bytes, do: text

  defp bounded(text) do
    kept = binary_part(text, 0, @max_result_bytes)
    kept <> "\n…[truncated: #{byte_size(text) - @max_result_bytes} more bytes]"
  end

  defp str(args, key) do
    case Map.get(args, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end
end
