# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.Children do
  @moduledoc """
  The host calls a reagent's runner makes for its guest's children
  (`invoke.run`) and catalog tools (`invoke.tool`): `admit_child`,
  `tool_call` and `release_child` (`Prima.HostAPI`).

  `Opus.Host` verifies the call, decodes its body
  (`operation/2`) and checks its nonce before `call/2` acts. Each acts under
  what CYFR holds for the calling attempt (`Opus.Attempt`): the
  authority its run was admitted under, the context its guest's calls run
  in, its root, the declared needs and activation digest the resolver gave
  its reagent. The runner's copy of the authority, of the run's input and
  of its lineage is never read: nothing in a body stands in for them, and
  the lineage is the verified header's. The calling attempt must be held by
  the calling runner and live, with no cancel asked of it and its execution
  running (`Arca.ExecutionAttempts.live?/4`): a call on an attempt whose
  row another write ended under the caller's claim is `ended`
  (`Opus.Attempt.ended?/2`), and any other is `lost`.

  ## A run that can read its credential

  A run that could read its credential at attach, or was dispensed one
  since (`Prima.Authority.credential_holder?/2`), has every `admit_child`
  and `tool_call` refused `credential_holder` before its authority is
  stepped or the catalog is reached: a call of itself, an edge-less child
  and a tool alike. Nothing is admitted or charged. A refused tool call is
  recorded as the gate records a refusal at its entry's head; a refused
  child admission is recorded nowhere, as a denied one is not.

  ## admit_child

  The body names the child's `reference`, the `function` its guest calls,
  a canonical name, and its `args`, a JSON object: the child's input is
  their call document (`Prima.Call`), and a `function` that is not a
  canonical name, or `args` that are not an object, is refused as the
  guest error `invalid_request`. The body names the child's `child_key`,
  the key the runner minted for it (`t:Prima.HostAPI.child_key/0`); a
  body without one, or with a malformed one, is refused as a guest error
  before anything is read, and so is a `connection` that is not an
  account's name. The body's `connection` names the account the child
  asks its edge for: the caller's authority is stepped with it, so the child holds that
  account's binding, or the edge's default when the body names none, and
  an account the edge does not bind is refused `connection_not_granted`,
  setup required, with no default in its place. The child is admitted
  with that call document for the calling runner under that key
  (`Opus.admit_child/5`): the
  caller's authority is stepped, the child's charge is taken, the child's
  limits, rates, policy and attestation are applied, its row is admitted
  under the calling attempt's barrier carrying the key, and its attempt is
  claimed for the calling runner, and what its vault edge discloses is
  handed to that runner: a disclosed entry's fields or a publisher's
  provided values, never an attach-only, instance or shared entry's, which
  CYFR attaches to the child's requests instead. The child's row names the
  calling execution as its parent and carries the parent's origin
  (`Prima.Origin`), read where it is admitted: a child of a scheduled root
  is `schedule`, whatever the body says. The answer carries the child's
  signed assignment, its attempt's keys sealed with the calling attempt's
  seal key (`Prima.WorkerAuth.seal_attempt_keys/3`), the bytes of the call
  document it was admitted with (`Prima.Call.encode/1`), which its
  assignment's `input_digest` binds, and
  the vault fields its edge discloses. The child runs in the calling
  runner, which closes its attempt; its execution slot, invoke-budget slot
  and charge row go back at its terminal write.

  A repeat with the same key — a runner retrying a lost answer
  (`Prima.HostAPI.retry/1`, `:keyed`) — admits nothing and answers the child
  already admitted under it, decided by its row: the same child, its
  assignment signed afresh, its keys and the input it was admitted with. A
  key names the connection its child was admitted with (none for a
  self-call, which crosses no edge), so a repeat naming another is refused
  `invalid_request` before anything is answered from that child. A key
  whose child has ended is `lost`; a different key admits another child.

  ## tool_call

  The tool runs through the catalog's in-chain entry
  (`Sanctum.Gate.call_in_chain/5`) under the attempt's authority and
  context — the context its root was admitted in, so the call carries its
  root's origin — with the header's execution as its parent, the attempt's root
  and the header's attempt as its lineage. A setup refusal is announced on
  the root's event stream. The answer is the tool's result.

  A call whose handler stopped once it may have acted
  (`Sanctum.Dispatch`'s `{:uncertain, sentence}`) gets no answer at all
  (`:unanswered`): its effect may stand, and an answer would reach the
  guest as refused or failed. The runner never asks a tool call again, so
  it ends the guest's call with `cyfr:host`'s own error case `uncertain`,
  naming `tool_call`, and its close names the call among its uncertain
  calls. The handler's sentence stays in CYFR's log.

  A catalog action's answer that carries a thread's posts reaches the
  guest only once the run's read threads hold that thread
  (`Prima.Operation.read_threads/3`, joined through
  `Arca.Execution.join_threads/3`), so deleting the thread finds the run.
  A join that cannot be written answers `unavailable`.

  ## release_child

  A child the runner was handed but could not start (its keys did not
  open, it did not run here) is given back by its parent, named by the
  `child_key` it was admitted under: for the child of the calling execution
  under that key that the calling runner claims on its boot and that still
  runs, CYFR closes it failed and releases what it held, once. A child that
  already ended answers `:ok` too, so a repeat is harmless; a key no child
  of the calling execution carries, or a child held elsewhere, is `lost`. A
  child whose keys CYFR itself could not seal is closed the same way before
  the refusal is answered, so no admitted child waits for its lease. A
  child the runner never gives back ends with its parent: every terminal
  write of the parent settles it (`Arca.Execution.settle_descendants!/2`).

  ## Refusals

  A refusal of the child or of the tool is answered as the error the
  runner hands its guest's `invoke.run` or `invoke.tool`:
  `{:guest_error, type, message}`, and
  `{:guest_error, "setup_required", message, remediation}` for a setup
  refusal (`Prima.Remediation`). An internal term never reaches a message.
  """

  require Logger

  alias Opus.{Attempt, Events, Keys}
  alias Prima.WorkerAuth

  @attempt_fields [:athanor_id, :execution_id, :attempt, :fence, :generation, :service]
  @not_started "Execution refused: its runner could not start"
  @not_sealed "Execution refused: its keys could not be sealed for its runner"

  @typedoc "A decoded `admit_child`, `tool_call` or `release_child` body."
  @type op ::
          {:admit_child,
           %{
             reference: String.t(),
             need: term(),
             function: term(),
             args: term(),
             child_key: Prima.HostAPI.child_key(),
             connection: Prima.HostAPI.connection()
           }}
          | {:tool_call, %{name: String.t(), args: map()}}
          | {:release_child, Prima.HostAPI.child_key()}

  @doc """
  The operation a host call body's `op` and `args` name, `{:error, :lost}`
  for one that is not an operation (a `release_child` whose `child_key` is
  not a child key among them), or the guest error an `admit_child`
  without a well-formed `child_key`, or naming a `connection` that is not
  an account's name, is refused with. Its `function` and `args` are read
  as a call where it is admitted (`call/2`).
  """
  @spec operation(String.t(), map()) ::
          {:ok, op()} | {:error, :lost | Prima.HostAPI.guest_error()}
  def operation("admit_child", %{"reference" => reference} = args) when is_binary(reference) do
    with {:ok, child_key} <- child_key(args),
         {:ok, connection} <- connection(args) do
      {:ok,
       {:admit_child,
        %{
          reference: reference,
          need: Map.get(args, "need"),
          function: Map.get(args, "function"),
          args: Map.get(args, "args"),
          child_key: child_key,
          connection: connection
        }}}
    end
  end

  def operation("tool_call", %{"name" => name, "args" => %{} = tool_args})
      when is_binary(name),
      do: {:ok, {:tool_call, %{name: name, args: tool_args}}}

  def operation("release_child", %{"child_key" => key}) do
    if Prima.HostAPI.valid_child_key?(key),
      do: {:ok, {:release_child, key}},
      else: {:error, :lost}
  end

  def operation(_op, _args), do: {:error, :lost}

  # The child's call document: its function's canonical name and its
  # args, an object, as `Prima.Call` reads them.
  defp call_document(%{function: function, args: args}) do
    case Prima.Call.new(function, args) do
      {:ok, call} ->
        {:ok, call}

      {:error, :function} ->
        {:error, guest_error(:invalid_request, "Invalid function: not a canonical function name")}

      {:error, :args} ->
        {:error, guest_error(:invalid_request, "Invalid args: the arguments are an object")}
    end
  end

  # The key is the runner's, so a runner that sends none, or one outside
  # the contract's shape, is told so rather than losing its attempt.
  defp child_key(%{"child_key" => key}) do
    if Prima.HostAPI.valid_child_key?(key),
      do: {:ok, key},
      else: {:error, guest_error(:invalid_request, "Invalid child_key: not a child key")}
  end

  defp child_key(_args),
    do: {:error, guest_error(:invalid_request, "Invalid child_key: a child needs one")}

  # The account the child asks its edge for: absent for the edge's
  # default (`t:Prima.HostAPI.connection/0`), else a name a named binding
  # may carry.
  defp connection(args) do
    case Map.fetch(args, "connection") do
      :error ->
        {:ok, nil}

      {:ok, name} ->
        if Prima.Authority.Blob.valid_account_name?(name),
          do: {:ok, name},
          else: {:error, guest_error(:invalid_request, "Invalid connection: not an account name")}
    end
  end

  @doc """
  Run a decoded operation for `caller`, the verified header of a host call
  from the reagent's runner. Answers `{:ok, value}` for the host call's
  answer, a guest error refusal, `{:error, :ended | :lost | :unavailable}`,
  or, for a tool call whose handler stopped once it may have acted,
  `{:error, :unanswered}`.
  """
  @spec call(Attempt.caller(), op()) :: {:ok, term()} | {:error, term()}
  def call(caller, {:admit_child, child}) do
    with {:ok, call} <- call_document(child),
         {:ok, chain} <- Attempt.call(caller.instance, caller.execution_id, caller, :chain),
         :ok <- not_holder(chain) do
      child = Map.put(child, :call, call)

      case admit(caller, chain, child) do
        {:ok, claimed} -> answer_child(caller, claimed)
        {:error, reason} when reason in [:lost, :unavailable] -> {:error, reason}
        {:error, reason} -> {:error, child_refusal(reason)}
      end
    end
  end

  def call(caller, {:tool_call, tool}) do
    case Attempt.call(caller.instance, caller.execution_id, caller, :chain) do
      {:ok, chain} ->
        case not_holder(chain) do
          :ok -> call_tool(caller, chain, tool)
          {:error, _refusal} = refused -> holder_tool_refused(chain, tool, refused)
        end

      # The attempt refused the call before any chain existed — its row is
      # not held here, or the store could not answer — so the gate never
      # saw it. This is the HostAPI's admission entry, and the refusal is
      # recorded here as the gate would have: on the in-chain plane, under
      # no actor (there is no context to name one) in the caller's CYFR,
      # with no parent call.
      {:error, reason} = refused ->
        Sanctum.Decisions.open(
          caller.instance,
          Sanctum.Decisions.refused(nil, reason, plane: :in_chain, tool: tool.name)
        )

        refused
    end
  end

  def call(caller, {:release_child, child_key}) do
    with {:ok, chain} <- Attempt.call(caller.instance, caller.execution_id, caller, :chain) do
      release(caller, chain, child_key)
    end
  end

  # ---------------------------------------------------------------------------
  # A run that can read its credential
  # ---------------------------------------------------------------------------

  defp not_holder(chain) do
    if Prima.Authority.credential_holder?(chain.authority, chain.disclosed),
      do: {:error, guest_error(:credential_holder, Prima.Refusal.message(:credential_holder))},
      else: :ok
  end

  # The gate never sees this call, so its refusal is recorded here as the
  # gate records a refusal made at its entry's head
  # (`Sanctum.Dispatch.call_in_chain/5`), field for field: an admission
  # refusal on the in-chain plane, under the run's context, a fresh call id
  # and the context's request or a new one, with the call that admitted the
  # run as its parent and the tool, no action, and a request-log row with
  # no input.
  # Mirrors `Sanctum.Dispatch.head_refused/5`, held to it by Cyfr.CredentialHolderTest.
  defp holder_tool_refused(chain, tool, refused) do
    refusal = %{Sanctum.Refusals.classify(:credential_holder) | stage: :admission}

    decision =
      Sanctum.Decisions.refused(chain.ctx, refusal,
        request_id: chain.ctx.request_id || Prima.UUID7.request_id(),
        plane: :in_chain,
        parent_call_id: parent_call_id(chain.call_id),
        tool: tool.name
      )

    Sanctum.Decisions.open(chain.ctx, decision, %{method: "tools/call", input: %{}})
    refused
  end

  # The call that admitted the run, as the gate reads it off a lineage.
  defp parent_call_id("call_" <> _ = call_id), do: call_id
  defp parent_call_id(_none), do: nil

  # ---------------------------------------------------------------------------
  # release_child
  # ---------------------------------------------------------------------------

  # The child is the caller's to give back only while it is the caller's:
  # admitted under this execution with this key, claimed by this runner on
  # this service and boot, and still running. Its attempt closes it failed,
  # releasing its slot, invoke slot and charge, and the waiter hears the
  # refusal.
  @terminal_attempt_states Prima.ExecutionState.terminal_attempt_states()

  defp release(caller, chain, child_key) do
    actor = Sanctum.Context.actor(chain.ctx)

    with {:ok, %{id: child_id}} <-
           Arca.Execution.child_by_key(actor, caller.execution_id, child_key) do
      case Arca.ExecutionAttempts.current(actor, child_id) do
        %{state: "running", claimed_by: runner, service_id: service, boot_id: boot}
        when runner == caller.runner and service == caller.service and boot == caller.boot ->
          refuse_child(caller.instance, child_id, @not_started)

        %{state: state} when state in @terminal_attempt_states ->
          {:ok, true}

        _ ->
          {:error, :lost}
      end
    else
      _none_or_unread -> {:error, :lost}
    end
  end

  defp refuse_child(instance, child_id, sentence) do
    case Attempt.whereis(instance, child_id) do
      nil ->
        {:error, :lost}

      pid ->
        :closed = Attempt.release(pid, sentence)
        {:ok, true}
    end
  end

  # ---------------------------------------------------------------------------
  # admit_child
  # ---------------------------------------------------------------------------

  # The answer's input is the one CYFR admitted the child with: on a
  # repeat under the key, the one recorded, not what the retry carries.
  defp admit(caller, chain, child) do
    Opus.admit_child(chain.authority, child.reference, child.need, child.call,
      ctx: chain.ctx,
      parent_execution_id: caller.execution_id,
      root_execution_id: chain.root_execution_id,
      attempt: caller.attempt,
      child_key: child.child_key,
      connection: child.connection,
      declared_needs: chain.declared_needs,
      activation_digest: chain.activation_digest,
      runner: caller.runner,
      service_id: caller.service,
      boot_id: caller.boot,
      worker: chain.worker,
      parent_deadline: chain.deadline
    )
  end

  # The child's keys cross sealed under the calling attempt's seal key,
  # which only CYFR and the calling runner hold. Its input crosses as the
  # bytes its assignment's digest binds: its call document's
  # (`Prima.Call.encode/1`).
  defp answer_child(caller, claimed) do
    with {:ok, keys} <- Keys.attempt_keys(caller.instance, Map.take(caller, @attempt_fields)),
         {:ok, sealed} <- WorkerAuth.seal_attempt_keys(keys.seal, claimed.attempt_keys),
         {:ok, input} <- Prima.Call.encode(claimed.input) do
      {:ok,
       %{
         "assignment" => claimed.assignment,
         "attempt_keys" => sealed,
         "input" => input,
         "secrets" => claimed.secrets
       }}
    else
      {:error, reason} ->
        Logger.error(
          "[Opus.Host.Children] a child of #{caller.execution_id} was admitted but " <>
            "its keys could not be sealed: #{inspect(reason)}"
        )

        # The child never reaches its runner: close it now rather than
        # leaving its slot, invoke slot and charge to the lease.
        _ = refuse_child(caller.instance, claimed.attempt.execution_id, @not_sealed)
        {:error, :lost}
    end
  end

  # The chain's authority refused: its own sentence
  # (`Prima.Authority.Transition.deny_message/1`), never the reason's name.
  defp child_refusal({:invoke_denied, reason})
       when reason in [:depth_cap, :invoke_budget_exhausted],
       do: guest_error(:resource_limit, "Invocation denied: " <> deny_message(reason))

  defp child_refusal({:invoke_denied, {:need, _why} = reason}),
    do: guest_error(:invalid_request, "Invocation denied: " <> deny_message(reason))

  # An account the edge does not bind is a grant to make, not a denial: it
  # is answered as the credential refusal it is, setup required, in
  # `Prima.Refusal`'s own sentence.
  defp child_refusal({:invoke_denied, :connection_not_granted}),
    do: guest_error(:connection_not_granted, Prima.Refusal.message(:connection_not_granted))

  defp child_refusal({:invoke_denied, reason}),
    do: guest_error(:tool_denied, "Invocation denied: " <> deny_message(reason))

  defp child_refusal({:invoke_invalid, _reason} = refusal),
    do: guest_error(:invalid_request, deny_message(refusal))

  defp child_refusal({:invalid_need, _need} = refusal),
    do: guest_error(:invalid_request, deny_message(refusal))

  defp child_refusal({:invalid_reference, _reason} = refusal),
    do: guest_error(:invalid_request, render(refusal))

  defp child_refusal({:child_key_reused, :connection}),
    do:
      guest_error(
        :invalid_request,
        "Invalid child_key: its child was admitted with another connection"
      )

  defp child_refusal({:setup_required, %{node_ref: node_ref}} = reason) do
    {:setup_required, remediation} = Prima.Remediation.analyze(reason)
    {:guest_error, "setup_required", "Dependency cannot be satisfied: #{node_ref}", remediation}
  end

  defp child_refusal(reason), do: guest_error(:dispatch_error, render(reason))

  # ---------------------------------------------------------------------------
  # tool_call
  # ---------------------------------------------------------------------------

  defp call_tool(caller, chain, tool) do
    # The call that admitted the calling execution is the parent of this
    # one: read off the execution's own row, never the guest's.
    lineage = %{
      parent_execution_id: caller.execution_id,
      root_execution_id: chain.root_execution_id,
      attempt: caller.attempt,
      call_id: chain.call_id
    }

    result =
      Sanctum.Gate.call_in_chain(tool.name, chain.ctx, tool.args, chain.authority,
        lineage: lineage
      )

    case answered(caller, chain, tool, result) do
      :ok ->
        case result do
          {:ok, result} -> tool_result(result)
          {:error, {:uncertain, sentence}} -> unanswered(caller, sentence)
          {:error, reason} -> {:error, tool_refusal(reason, chain)}
        end

      {:error, :unavailable} ->
        {:error, :unavailable}
    end
  end

  # The threads the call's answer carries join the run before the answer
  # reaches the guest. An outside server's tool names no catalog
  # operation, so its answer joins none.
  defp answered(caller, chain, tool, result) do
    actor = Sanctum.Context.actor(chain.ctx)

    case Prima.Operation.read_threads(operation_of(tool.name, tool.args), actor, result) do
      [] ->
        :ok

      ids ->
        case Arca.Execution.join_threads(actor, caller.execution_id, ids) do
          :ok -> :ok
          {:error, _not_written} -> {:error, :unavailable}
        end
    end
  end

  defp operation_of(name, args) do
    with action when is_binary(action) <- Map.get(args, "action"),
         {_module, %{operations: operations}} when is_list(operations) <-
           Map.get(Sanctum.Catalog.operations(), name) do
      Enum.find(operations, &(&1.action == action))
    else
      _ -> nil
    end
  end

  defp tool_result(result) do
    case Jason.encode(result) do
      {:ok, json} -> {:ok, Jason.Fragment.new(json)}
      {:error, _reason} -> {:error, guest_error(:encoding_error, "Failed to encode response")}
    end
  end

  # A call whose handler stopped once it may have acted is answered
  # nothing: a guest error would reach the guest as refused or failed,
  # which says nothing was done or that it failed, and a guest that read
  # either might repeat the call. With no answer the runner ends the call
  # with the WIT's own uncertain case.
  defp unanswered(caller, sentence) do
    Logger.warning(
      "[Opus.Host.Children] tool_call of #{caller.execution_id} answered nothing: " <>
        Prima.Sanitizer.sanitize(sentence)
    )

    {:error, :unanswered}
  end

  # The typed setup and consent refusals carry their structural cause, so
  # they are analyzed before they are rendered.
  defp tool_refusal(reason, chain) do
    message = render(reason)

    case Prima.Remediation.analyze(reason) do
      {:setup_required, remediation} ->
        announce_setup(chain, remediation, message)
        {:guest_error, "setup_required", message, remediation}

      :not_setup_error ->
        guest_error(:dispatch_error, message)
    end
  end

  defp announce_setup(chain, remediation, message) do
    _ =
      Events.push(
        chain.root_execution_id,
        %{
          "kind" => "setup_required",
          "entry_ref" => remediation["entry_ref"],
          "issues" => remediation["issues"],
          "message" => message
        },
        chain.ctx,
        origin: "host"
      )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Guest errors
  # ---------------------------------------------------------------------------

  defp guest_error(type, message), do: {:guest_error, Atom.to_string(type), message}

  # A refusal's one sentence (`Sanctum.Refusals.render/1`); an internal term
  # is never rendered.
  defp render(reason), do: Sanctum.Refusals.render(reason)

  # A chain-authority refusal in the authority vocabulary's own words; the
  # guest branches on the error's type, never on a reason's name.
  defp deny_message(refusal), do: Prima.Authority.Transition.deny_message(refusal)
end
