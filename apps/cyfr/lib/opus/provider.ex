# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Provider do
  @moduledoc """
  MCP tool provider for executions.

  Provides a single `execution` tool with action-based dispatch:
  - `run` - Run a reagent's function with its arguments
  - `run_stream` - Start one in the background and answer its event stream
  - `list` - List execution instances
  - `logs` - Retrieve execution record and logs
  - `cancel` - Cancel a running execution
  - `retry` - Run a schedule's or a feed's failed run again, as it ran
  - `status` - Execution slot diagnostics
  - `read_resource` - Read an `opus://executions/…` resource
  - `usage` - The runs one profile admitted, each with its origin, root
    and time

  Runs and cancels go through `Opus`; reads
  come from the execution records (`Opus.Record`), and `usage` from
  their read by profile (`Arca.Execution.list_by_profile/3`). Its service
  name is `"opus"` and its resources are `opus://executions/…`.
  It declares no stream.

  Implements `Prima.Provider` (`tools/0` and `handle/3`), whose operation
  table is validated at boot.

  ## A run

  A run names a reagent by its reference, the function it calls by its
  canonical name (`Prima.TinctureWire.function_name?/1`) and the
  function's arguments, a JSON object keyed by parameter name, `{}` when
  absent. They become the run's call document (`Prima.Call`), which the
  run carries whole to its runner; the runner holds the arguments to the
  function's types. A function that is not a canonical name is refused
  here as an invalid argument, and nothing runs.
  """

  @behaviour Prima.Provider

  @impl true
  def service, do: "opus"

  require Logger

  alias Opus.Record
  alias Prima.{Arg, Operation}
  alias Sanctum.Context

  @slots Opus.Slots

  # ============================================================================
  # Resources
  # ============================================================================

  @doc """
  Returns the execution resource templates (RFC 6570 URI templates). A
  read of either is the `execution.read_resource` operation, admitted by
  the gate under `:storage_read`.
  """
  @impl true
  def resource_templates do
    [
      %{
        uriTemplate: "opus://executions/{id}",
        name: "Execution State",
        description: "Get execution state by ID",
        mimeType: Prima.MediaType.json()
      },
      %{
        uriTemplate: "opus://executions/{id}/logs",
        name: "Execution Logs",
        description: "Get execution logs by ID",
        mimeType: "text/plain"
      }
    ]
  end

  # The gate admitted the read (authenticated, `:storage_read`, the
  # external plane); `Opus.Record.get/3` supplies the tenant
  # scoping under the caller's own context.
  defp read_resource(%Context{} = ctx, "opus://executions/" <> rest) do
    case parse_execution_uri(rest) do
      {:execution, exec_id} ->
        get_execution_resource(ctx, exec_id)

      {:execution_logs, exec_id} ->
        get_execution_logs_resource(ctx, exec_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_resource(_ctx, uri),
    do: {:error, {:invalid_argument, "Unknown resource URI: #{uri}"}}

  # Parse the URI path after "opus://executions/"
  # Supports: {id} -> execution state, {id}/logs -> execution logs
  defp parse_execution_uri(path) do
    case String.split(path, "/", parts: 2) do
      [exec_id, "logs"] when byte_size(exec_id) > 0 ->
        {:execution_logs, exec_id}

      [exec_id] when byte_size(exec_id) > 0 ->
        {:execution, exec_id}

      _ ->
        {:error,
         {:invalid_argument,
          "Invalid execution URI format. Expected: opus://executions/{id} or opus://executions/{id}/logs"}}
    end
  end

  # Get execution state as JSON resource
  defp get_execution_resource(ctx, exec_id) do
    case Record.get(ctx, exec_id) do
      {:ok, record} ->
        content = %{
          execution_id: record.id,
          request_id: record.request_id,
          status: Atom.to_string(record.status),
          reference: record.reference,
          function: record.function,
          reference_digest: record.reference_digest,
          started_at: DateTime.to_iso8601(record.started_at),
          completed_at: record.completed_at && DateTime.to_iso8601(record.completed_at),
          duration_ms: record.duration_ms,
          error: record.error,
          input: record.input,
          output: record.output
        }

        case Jason.encode(content, pretty: true) do
          {:ok, json} ->
            {:ok, %{content: json, mimeType: Prima.MediaType.json()}}

          {:error, err} ->
            Logger.error("[Opus.Provider] Failed to encode execution record: #{inspect(err)}")

            {:error, "Failed to encode execution record"}
        end

      {:error, :not_found} ->
        {:error, {:not_found, "Execution", exec_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Get execution logs as text resource
  defp get_execution_logs_resource(ctx, exec_id) do
    case Record.get(ctx, exec_id) do
      {:ok, record} ->
        logs = format_execution_logs(record)
        {:ok, %{content: logs, mimeType: "text/plain"}}

      {:error, :not_found} ->
        {:error, {:not_found, "Execution", exec_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # In-chain callers see only their own chain: a reagent run's lineage
  # scopes them to its root's subtree, a turn's to the turn's runs and
  # their descendants. The lineage arrives on args, but only ever
  # host-stamped: the gate drops the guest's copy of every lineage key
  # before stamping its own (`Sanctum.Dispatch`). An in-chain call with
  # neither lineage is outside every chain: it is refused, never shown the
  # athanor-wide view, which is the external plane's alone.
  defp caller_chain(%Context{plane: plane}, args) do
    case args do
      %{"root_execution_id" => root} when is_binary(root) and root != "" -> {:ok, {:root, root}}
      %{"turn_id" => turn} when is_binary(turn) and turn != "" -> {:ok, {:turn, turn}}
      _no_lineage when plane == :external -> {:ok, nil}
      _no_lineage -> :outside
    end
  end

  # The record a logs or cancel names, read in the caller's chain. The
  # chain is judged first, on the row's stored id and root
  # (`Opus.Record.get/3`'s `:chain`): a row outside it answers the one
  # chain refusal whether it is intact or damaged, and only a row the
  # caller may read reports its damage.
  defp read_in_chain(ctx, execution_id, args) do
    with {:ok, chain} <- chain_of(ctx, execution_id, args) do
      read_chain_row(ctx, execution_id, chain)
    end
  end

  defp read_chain_row(ctx, execution_id, chain) do
    case Record.get(ctx, execution_id, chain: chain) do
      {:ok, record} ->
        {:ok, record}

      {:error, :outside_chain} ->
        chain_scoped_refusal(execution_id)

      # A missing row reports as missing; the caller learns nothing
      # about executions outside its chain either way.
      {:error, :not_found} ->
        {:error, {:not_found, "Execution", execution_id}}

      # A row stored damaged, or a store that cannot answer, refuses as itself.
      {:error, _reason} = refused ->
        refused
    end
  end

  # Logs, cancel and retry are `:execute` operations that read the run's
  # record, and reading a record needs `:storage_read` too
  # (`Opus.Record.get/3`). A caller who may not use it, for want of the
  # permission or from inside a running reagent, is told so before any
  # row is read, so the answer is the same whether the id names a run or
  # not; a caller who may reads a missing run and another athanor's alike,
  # as not found.
  defp may_read_runs(ctx), do: Context.require_permission(ctx, :storage_read)

  # The chain a call that names `execution_id` is scoped to, or the one
  # chain refusal for an in-chain call that carries no lineage.
  defp chain_of(ctx, execution_id, args) do
    case caller_chain(ctx, args) do
      {:ok, chain} -> {:ok, chain}
      :outside -> chain_scoped_refusal(execution_id)
    end
  end

  # An in-chain cancel reads its row in the chain before anything is
  # cancelled; an external-plane cancel leaves the read to the cancel.
  defp check_chain_scope(ctx, execution_id, args) do
    case chain_of(ctx, execution_id, args) do
      {:ok, nil} ->
        :ok

      {:ok, chain} ->
        with {:ok, _record} <- read_chain_row(ctx, execution_id, chain), do: :ok

      refused ->
        refused
    end
  end

  defp chain_scoped_refusal(execution_id) do
    {:error, "Execution not found in this chain: #{execution_id}"}
  end

  defp list_chain(ctx, args) do
    case caller_chain(ctx, args) do
      {:ok, chain} -> {:ok, chain}
      :outside -> {:error, "Executions are listed in the calling chain, and this call names none"}
    end
  end

  # A run with no duration yet, one still open, reads "-" as the
  # Executions list's column does, never "0ms".
  defp duration(ms) when is_integer(ms), do: "#{ms}ms"
  defp duration(nil), do: "-"

  # Format execution record as human-readable logs
  defp format_execution_logs(record) do
    lines = [
      "=== Execution #{record.id} ===",
      "Status: #{record.status}",
      "Function: #{record.function || "none"}",
      "Digest: #{record.reference_digest || "unknown"}",
      "Started: #{Prima.Time.iso8601(record.started_at)}",
      "Completed: #{Prima.Time.iso8601(record.completed_at) || "N/A"}",
      "Duration: #{duration(record.duration_ms)}",
      "",
      "Reference: #{record.reference}",
      "",
      "Input:",
      Prima.Json.safe_encode(record.input),
      ""
    ]

    lines =
      if record.status == :completed do
        lines ++
          [
            "Output:",
            Prima.Json.safe_encode(record.output),
            ""
          ]
      else
        lines
      end

    lines =
      if record.error do
        lines ++
          [
            "Error:",
            record.error,
            ""
          ]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  # ============================================================================
  # Prima.Provider (validated at boot)
  # ============================================================================

  @impl true
  def tools do
    [
      Operation.tool(
        [
          # External-plane only. A running reagent runs a child only
          # through its own import (`invoke.run`, `Opus.Host.Children`),
          # under the chain's authority, never by naming this action: an
          # in-chain call of it is refused by its plane, so no chain
          # re-roots. A launch the assistant decides is run by
          # `Aqua.Launch`. `run_stream` is external alone too: a chain runs
          # no detached child, so no child outlives its parent.
          Operation.new(
            "execution",
            "run",
            "Run execution",
            [
              reference_arg(),
              function_arg(),
              args_arg(),
              Arg.new(
                "verify",
                {:record,
                 [
                   Arg.new("identity", :string,
                     description:
                       "The signer identity the reagent's row must record, exactly: a keyed signature records 'key:sha256:<hex>' of its key; a keyless one records none, so a pin on it is refused"
                   ),
                   Arg.new("issuer", :string,
                     description:
                       "The signer issuer the reagent's row must record, exactly: 'key' for a keyed signature; a keyless one records none, so a pin on it is refused"
                   )
                 ]},
                description: "Optional signature verification requirements (run action)"
              ),
              Arg.new("profile", :string,
                description:
                  "The owner profile ID or label; omitted selects the default owner profile"
              ),
              Arg.new("connection", :string,
                description:
                  "The account the run's root or call uses, by the name it was granted under: a reagent's child call asks its edge for it, and a run started outside a chain asks its profile's own calls for it. Omitted uses the default account. A name not granted is refused `connection_not_granted`."
              )
            ],
            kind: :execute,
            planes: [:external],
            permission: :execute
          ),
          Operation.new(
            "execution",
            "run_stream",
            "Run stream execution",
            [
              reference_arg(),
              function_arg(),
              args_arg(),
              Arg.new(
                "verify",
                {:record,
                 [
                   Arg.new("identity", :string,
                     description:
                       "The signer identity the reagent's row must record, exactly: a keyed signature records 'key:sha256:<hex>' of its key; a keyless one records none, so a pin on it is refused"
                   ),
                   Arg.new("issuer", :string,
                     description:
                       "The signer issuer the reagent's row must record, exactly: 'key' for a keyed signature; a keyless one records none, so a pin on it is refused"
                   )
                 ]},
                description: "Optional signature verification requirements (run action)"
              ),
              Arg.new("profile", :string,
                description:
                  "The owner profile ID or label; omitted selects the default owner profile"
              )
            ],
            kind: :execute,
            planes: [:external],
            permission: :execute
          ),
          Operation.new(
            "execution",
            "list",
            "List execution",
            [
              Arg.new("limit", :integer,
                description: "Maximum results to return (list action)",
                default: 20
              ),
              Arg.new("status", :string,
                description: "Filter by status (list action)",
                enum: Prima.ExecutionState.statuses() ++ ["all"],
                default: "all"
              )
            ],
            kind: :read,
            threads: {__MODULE__, :read_threads},
            planes: [:external, :in_chain],
            permission: :execute
          ),
          Operation.new(
            "execution",
            "logs",
            "Logs execution",
            [
              Arg.new("execution_id", :string,
                required: true,
                description: "Execution ID (logs/cancel actions)"
              )
            ],
            kind: :read,
            threads: {__MODULE__, :read_threads},
            planes: [:external, :in_chain],
            permission: :execute
          ),
          Operation.new(
            "execution",
            "cancel",
            "Cancel execution",
            [
              Arg.new("execution_id", :string,
                required: true,
                description: "Execution ID (logs/cancel actions)"
              )
            ],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute
          ),
          # A run started again is an external act, decided when it is
          # asked as a run is. A desktop offers it as a direct control
          # (`Compendium.Tincture.Rules`), since it repeats what the person
          # already ran, under the grant revision it ran at.
          Operation.new(
            "execution",
            "retry",
            "Retry execution",
            [
              Arg.new("execution_id", :string,
                required: true,
                description:
                  "retry: the failed run to run again, one a schedule or a feed started; it " <>
                    "runs as a new run with the same reagent, call and grant, answered " <>
                    "accepted with the new run's id once it starts"
              )
            ],
            kind: :execute,
            planes: [:external],
            permission: :execute
          ),
          # Slot diagnostics are tenant-operational: global counters
          # with no chain grain to scope them to, so the operation is out
          # of the in-chain plane rather than serving a number that means
          # nothing to the caller.
          Operation.new("execution", "status", "Status execution", [],
            kind: :read,
            planes: [:external],
            permission: :execute
          ),
          # The admission of an MCP `resources/read` of an opus:// URI
          # (`resource_templates/0`).
          Operation.new(
            "execution",
            "read_resource",
            "Read an opus://executions/ resource",
            [
              Arg.new("uri", :string,
                required: true,
                description:
                  "opus://executions/{id} for an execution's state, or opus://executions/{id}/logs for its logs"
              )
            ],
            kind: :read,
            planes: [:external],
            permission: :storage_read,
            recovery: :replay_safe,
            resource_schemes: ["opus"]
          ),
          # Which runs a grant admitted, with how each started.
          Operation.new(
            "execution",
            "usage",
            "Runs under a profile",
            [
              Arg.new("profile_id", :string,
                required: true,
                description: "usage: the profile whose runs to show, with each run's origin"
              ),
              Arg.new("limit", :integer,
                description: "Maximum results to return (list action)",
                default: 20
              )
            ],
            kind: :read,
            planes: [:external],
            permission: :execute
          )
        ],
        description: "Run reagents' functions and manage their runs",
        title: "Execution"
      )
    ]
  end

  defp reference_arg do
    Arg.new("reference", :string,
      required: true,
      description: "The reagent's reference (e.g. 'r:local.http:2.0.4')"
    )
  end

  defp function_arg do
    Arg.new("function", :string,
      required: true,
      description:
        "The function to call, by its canonical name: the exported interface's name, '#', " <>
          "then the function (e.g. 'api#fetch'), or the function's name alone when the " <>
          "reagent exports it itself"
    )
  end

  defp args_arg do
    Arg.new("args", {:map, Arg.new(nil, :json)},
      description:
        "The function's arguments, a JSON object keyed by parameter name; an optional " <>
          "parameter may be left out. Omitted is {}"
    )
  end

  # ============================================================================
  # Tool Handlers - Action-based dispatch
  # ============================================================================

  @doc """
  The call document (`Prima.Call`) of `function` with `args`, as a tool
  that runs a reagent's function takes them, or the invalid argument it
  is refused as: a function that is not a canonical name, or args that
  are not a JSON object. The one sentence of each, for every tool that
  takes a call.
  """
  @spec call(term(), term()) :: {:ok, Prima.Call.t()} | {:error, {:invalid_argument, String.t()}}
  def call(function, args) do
    case Prima.Call.new(function, args) do
      {:ok, call} ->
        {:ok, call}

      {:error, :function} ->
        {:error,
         {:invalid_argument,
          "function must be a canonical function name: an interface's name, '#', then " <>
            "the function (e.g. 'api#fetch'), or a function's name alone"}}

      {:error, :args} ->
        {:error, {:invalid_argument, "args must be a JSON object"}}
    end
  end

  @doc """
  The threads an execution read's answer carries (the `logs` and `list`
  operations' `threads:` declaration, `Prima.Operation.read_threads/3`):
  the union of the read threads of every execution it answers
  (`Arca.Execution.read_threads/2`), read under `actor`. A record of a
  sibling or child carries the threads its run read when it wrote what
  the record shows; one whose read threads cannot be read, or whose row
  is gone, adds none.
  """
  @spec read_threads(Prima.Actor.t() | nil, term()) :: [String.t()]
  def read_threads(%Prima.Actor{} = actor, answer) do
    answer
    |> answered_ids()
    |> Enum.flat_map(fn id ->
      case Arca.Execution.read_threads(actor, id) do
        {:ok, ids} -> ids
        {:error, _unread} -> []
      end
    end)
  end

  def read_threads(_actor, _answer), do: []

  defp answered_ids(%{executions: executions}) when is_list(executions),
    do: for(%{execution_id: id} <- executions, is_binary(id), do: id)

  defp answered_ids(%{execution_id: id}) when is_binary(id), do: [id]
  defp answered_ids(_answer), do: []

  # A guest-planed context reaching run/run_stream would re-root a fresh
  # Authority from an in-chain call — the confused-deputy shape run_child
  # exists to prevent. A reagent runs a child through its own import
  # (`invoke.run`), and a chain runs no `run_stream`; both actions are
  # external, so nothing legitimate arrives here guest-planed. Fail closed
  # regardless of the identity's permissions.
  @impl true
  def handle("execution", %Context{plane: :guest}, %{"action" => action})
      when action in ["run", "run_stream"] do
    {:error,
     "execution.#{action} cannot be invoked in-chain; a reagent runs a child through invoke.run, not by re-rooting"}
  end

  # An agent is addressed in a thread (`thread.send`) and answers in a
  # turn of Aqua's, which is no execution; it is never rooted from here,
  # whatever the caller's grants, so the harness and the console start a
  # turn one way.
  #
  # A run started here roots at its profile: a `connection` it names is the
  # named binding the profile's ingress holds under that name, picked as
  # the root's vault (`Opus.run_root/5`), never the default in its
  # place.
  def handle("execution", %Context{} = ctx, %{"action" => action} = args)
      when action in ["run", "run_stream"] do
    reference = args["reference"]

    cond do
      Prima.AgentRef.agent_ref?(reference) ->
        {:error,
         {:invalid_argument,
          "#{reference} is an agent: it is addressed in a thread (thread.send), never run"}}

      true ->
        with {:ok, call} <- call(args["function"], args["args"] || %{}),
             do: start_root(action, ctx, call, args)
    end
  end

  # List action - list execution instances
  def handle("execution", %Context{} = ctx, %{"action" => "list"} = args) do
    limit = min(args["limit"] || 20, 1000)
    status_filter = parse_status_filter(args["status"])

    # In-chain listings are chain-scoped for the same reason cancel and
    # logs are: the caller has no business enumerating the tenant, and an
    # in-chain call naming no chain lists nothing. A row the listing reads
    # stored damaged refuses it whole, as itself
    # (`{:corrupt, {:execution, id}}`), as a store that cannot answer
    # does; a row outside the caller's chain is never read.
    with {:ok, chain} <- list_chain(ctx, args),
         {:ok, records} <-
           Record.list(ctx, limit: limit, status: status_filter, chain: chain) do
      executions =
        Enum.map(records, fn record ->
          %{
            execution_id: record.id,
            request_id: record.request_id,
            parent_execution_id: record.parent_execution_id,
            status: Atom.to_string(record.status),
            reference: record.reference,
            function: record.function,
            started_at: DateTime.to_iso8601(record.started_at),
            completed_at: record.completed_at && DateTime.to_iso8601(record.completed_at),
            duration_ms: record.duration_ms,
            error: record.error
          }
        end)

      {:ok, %{executions: executions, count: length(executions), user_id: ctx.user_id}}
    end
  end

  # Logs action — the execution record and a text rendering of its
  # metadata in `logs`.
  def handle(
        "execution",
        %Context{} = ctx,
        %{"action" => "logs", "execution_id" => execution_id} = args
      ) do
    with :ok <- may_read_runs(ctx),
         {:ok, record} <- read_in_chain(ctx, execution_id, args) do
      logs = format_execution_logs(record)

      {:ok,
       %{
         execution_id: record.id,
         request_id: record.request_id,
         user_id: record.user_id,
         status: Atom.to_string(record.status),
         started_at: DateTime.to_iso8601(record.started_at),
         completed_at: record.completed_at && DateTime.to_iso8601(record.completed_at),
         duration_ms: record.duration_ms,
         error: record.error,
         function: record.function,
         reference_digest: record.reference_digest,
         reference: record.reference,
         input: record.input,
         output: record.output,
         logs: logs
       }}
    end
  end

  # Cancel action - cancel a running execution (kills process + updates record)
  def handle(
        "execution",
        %Context{} = ctx,
        %{
          "action" => "cancel",
          "execution_id" => execution_id
        } = args
      ) do
    with :ok <- may_read_runs(ctx),
         :ok <- check_chain_scope(ctx, execution_id, args) do
      case Opus.cancel(ctx, execution_id) do
        {:ok, result} ->
          {:ok, result}

        {:error, :not_found} ->
          {:error, {:not_found, "Execution", execution_id}}

        {:error, :not_cancellable} ->
          {:error, "Execution already completed, failed, or cancelled"}

        # A row stored damaged is refused as the damage it is: nothing was
        # cancelled, and nothing but writing it again repairs it.
        {:error, {:corrupt, {:execution, _id}}} = damaged ->
          damaged

        {:error, reason} ->
          Logger.error("[Opus.Provider] Failed to cancel execution: #{inspect(reason)}")
          {:error, "Failed to cancel execution"}
      end
    end
  end

  # Retry action: a failed run of the caller's athanor that a schedule or
  # a feed started, known to have failed rather than uncertain, run again
  # as a root of its own with the pinned reagent, the call document and the
  # profile it ran with, at the consent revision it rooted at
  # (`Opus.run_root/5`'s `:consent_id`), so a grant changed since runs
  # nothing. Only such a run is repeated exactly from
  # its row: its seed was empty and it named no account, while a run
  # started anywhere else may have carried a launch's read threads or an
  # account the row does not record. The retry starts as the caller's own
  # run, recording the caller's origin. It
  # answers `accepted` with the new run's id once the run is admitted
  # (`Opus.start_root/5`), and the run goes on as a fired run does: its
  # outcome is the run's own, on its row and `runs.changes`, never the
  # retry's answer.
  def handle("execution", %Context{} = ctx, %{"action" => "retry", "execution_id" => id})
      when is_binary(id) do
    with :ok <- may_read_runs(ctx),
         {:ok, record} <- retriable(ctx, id),
         :ok <- Record.retriable(record),
         {:ok, consent_id} <- rooted_at(ctx, record),
         {:ok, call} <- Record.input(ctx, record) do
      case Opus.start_root(ctx, {:id, record.profile_id}, record.reference, call,
             consent_id: consent_id
           ) do
        {:ok, execution_id} ->
          {:ok, %{status: "accepted", execution_id: execution_id, retry_of: record.id}}

        # The profile it ran under is gone or no longer active: its grant
        # is not current.
        {:error, {:not_found, _selector}} ->
          {:error, :retry_grant_moved}

        {:error, {:profile_unavailable, _status}} ->
          {:error, :retry_grant_moved}

        refused ->
          format_root_result(refused)
      end
    end
  end

  # Status action - execution slot diagnostics
  def handle("execution", %Context{} = ctx, %{"action" => "status"}) do
    {:ok, scoped_slot_status(ctx, slot_status(ctx))}
  end

  def handle("execution", %Context{} = ctx, %{"action" => "read_resource", "uri" => uri})
      when is_binary(uri),
      do: read_resource(ctx, uri)

  # Which runs a grant admitted: the profile is read through its owner
  # first, in the caller's athanor, so another athanor's profile or none
  # at all is refused, and a profile of this athanor with no runs answers
  # an empty list rather than a refusal.
  def handle(
        "execution",
        %Context{} = ctx,
        %{"action" => "usage", "profile_id" => profile_id} = args
      )
      when is_binary(profile_id) and profile_id != "" do
    with {:ok, limit} <- usage_limit(args["limit"]),
         :ok <- usage_profile(ctx, profile_id),
         {:ok, rows} <- usage_runs(ctx, profile_id, limit) do
      runs = Enum.map(rows, &usage_run/1)
      {:ok, %{profile_id: profile_id, runs: runs, count: length(runs)}}
    end
  end

  def handle("execution", _ctx, %{"action" => "usage"}) do
    {:error, {:invalid_argument, "Missing required argument: profile_id"}}
  end

  # Admit the run, then answer its id and stream URL while it goes on in
  # the background (`Opus.start_root/5`); the caller follows the SSE
  # endpoint for its events. A run admission refuses answers that refusal
  # here, in the words and code a plain run answers with, and leaves no
  # stream behind.
  defp start_root("run_stream", ctx, call, args) do
    reference = args["reference"]
    selector = profile_selector(args)
    execution_id = Record.generate_id()

    # This execution IS the root: its emit target, where a setup_required
    # event is streamed, is itself.
    opts = [execution_id: execution_id, root_execution_id: execution_id] ++ build_run_opts(args)

    case Opus.start_root(ctx, selector, reference, call, opts) do
      {:ok, ^execution_id} ->
        {:ok,
         %{
           execution_id: execution_id,
           stream_url: "/api/executions/#{execution_id}/events"
         }}

      refused ->
        format_admission(refused, ctx, selector, reference)
    end
  end

  # Run the reagent's function to completion as a root.
  defp start_root("run", ctx, call, args) do
    reference = args["reference"]

    # Build options for the root run
    opts = build_run_opts(args)

    case run_root_formatted(ctx, reference, call, opts, args) do
      {:ok, result} ->
        # Format response for MCP (convert atoms to strings for JSON)
        {:ok, format_run_result(result, reference)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # The run a retry repeats is the caller's athanor's own, and repeated
  # only as retry's rule admits it (`Opus.Record.retriable/1`). Another
  # athanor's run reads as one that does not exist.
  defp retriable(ctx, id) do
    case Record.get(ctx, id) do
      {:ok, %Record{athanor_id: athanor_id} = record} when athanor_id == ctx.athanor_id ->
        {:ok, record}

      {:ok, _another_athanors} ->
        {:error, {:not_found, "Execution", id}}

      {:error, :not_found} ->
        {:error, {:not_found, "Execution", id}}

      {:error, _} = refused ->
        refused
    end
  end

  # The consent revision the run rooted at, which its retry must root at
  # too; a run that records no profile or no revision has no grant to be
  # current.
  defp rooted_at(ctx, %Record{id: id, profile_id: profile_id}) when is_binary(profile_id) do
    case Arca.Execution.root_consent(Context.actor(ctx), id) do
      {:ok, consent_id} when is_binary(consent_id) -> {:ok, consent_id}
      {:ok, nil} -> {:error, :retry_grant_moved}
      {:error, :database_error} -> {:error, {:unavailable, "Executions"}}
      {:error, _} = refused -> refused
    end
  end

  defp rooted_at(_ctx, %Record{}), do: {:error, :retry_grant_moved}

  defp run_root_formatted(ctx, reference, call, opts, args) do
    selector = profile_selector(args)

    ctx
    |> Opus.run_root(selector, reference, call, opts)
    |> format_admission(ctx, selector, reference)
  end

  # A run's answer, or its refusal in the words a run and a stream share.
  # A run stands on its person's grant. With none to stand on, the refusal
  # names its cause: a reference that names no reagent is not found,
  # whatever profiles exist, and otherwise the reagent was never granted
  # or its grant was revoked (`Sanctum.Consent.ungranted/2`).
  defp format_admission(result, ctx, selector, reference) do
    case result do
      {:error, :no_profile} when selector == :default ->
        ungranted(ctx, reference)

      other ->
        format_root_result(other)
    end
  end

  defp ungranted(ctx, reference) do
    with {:ok, entry_ref, _entry} <- Opus.Admission.inspect_entry(ctx, reference),
         {:ok, name_ref} <- Prima.EntryRef.to_name_ref(entry_ref) do
      case Sanctum.Consent.ungranted(ctx, name_ref) do
        {:ok, cause} -> {:error, {:consent_required, %{cause: cause, ref: name_ref}}}
        {:error, _unanswered} -> {:error, {:unavailable, "Profiles"}}
      end
    end
  end

  # The one place a caller-supplied string becomes a selector. `"profile"`
  # takes an id or a label because a person naming their own grant should
  # not have to know which of the two they are holding;
  # `RootSelect.decode/1` owns the discrimination, and the label grammar
  # is what keeps it from being a guess.
  defp profile_selector(args), do: Prima.Authority.RootSelect.decode(args["profile"])

  # Keep consent signals typed for protocol codes, structured data and shared rendering.
  defp format_root_result({:error, {tag, payload}})
       when tag in [
              :setup_required,
              :consent_required,
              :consent_conflict,
              :confirmation_required
            ] and is_map(payload) do
    {:error, {tag, payload}}
  end

  defp format_root_result({:error, {:ambiguous, ids}}) do
    {:error, "profile_ambiguous: pass a 'profile' selector; candidates: #{Enum.join(ids, ", ")}"}
  end

  defp format_root_result({:error, {:not_found, selector}}) do
    {:error, "profile_not_found: #{selector}"}
  end

  defp format_root_result({:error, {:profile_unavailable, status}}) do
    {:error, "profile_unavailable: #{status}"}
  end

  # An athanor still being filled stays typed, so the run is answered as a
  # turn is: unavailable, in the sentence that says it is being prepared.
  defp format_root_result({:error, :not_provisioned} = refused), do: refused

  # An account the root's ingress does not bind stays typed: the gate
  # classes it setup required, in its own sentence (`Prima.Refusal`).
  defp format_root_result({:error, :connection_not_granted} = refused), do: refused

  # A root whose loaded binding is not the account a launch's decision
  # resolved (its entry under its stored name, or a name
  # no longer bound) stays typed: the launch answers it in its own
  # sentence, naming the account, and the gate classes it a conflict
  # (`Prima.Refusal`).
  defp format_root_result({:error, :approved_entry_moved} = refused), do: refused

  # A retry's grant with a new revision since its run stays typed, a
  # conflict in its own sentence, with nothing run.
  defp format_root_result({:error, :retry_grant_moved} = refused), do: refused

  # A consent the root's load could not read right now, or read damaged,
  # stays typed, so the caller is answered in its own class (unavailable
  # or corrupt) and sentence, never as an authority error or a grant to
  # make: the loader's head and lender refusals (`Sanctum.Unauthorized`),
  # and admission's own reads of the profile rows, the entry index and
  # the graph of reagents (`Prima.Refusal`). Any read answered as an
  # outage of what it names, `{:unavailable, subject}`, keeps that class
  # by its shape, whatever the subject's words.
  defp format_root_result({:error, {:head_unavailable, _profile_id}} = refused), do: refused
  defp format_root_result({:error, {:head_corrupt, _profile_id}} = refused), do: refused
  defp format_root_result({:error, {:lender_unavailable, _target}} = refused), do: refused

  defp format_root_result({:error, {:lender_corrupt, _target, _profile_id}} = refused),
    do: refused

  defp format_root_result({:error, :projection_unavailable} = refused), do: refused

  defp format_root_result({:error, {:unavailable, subject}} = refused) when is_binary(subject),
    do: refused

  defp format_root_result({:error, {:corrupt, {:profile, _id}}} = refused), do: refused
  defp format_root_result({:error, {:corrupt, {:entry_graph, _ref}}} = refused), do: refused

  # The chain wraps a ref-grammar refusal (`Prima.EntryRef`'s crafted
  # prose) — client-safe by construction.
  defp format_root_result({:error, {:invalid_reference, reason}}) when is_binary(reason) do
    {:error, "invalid_reference: #{reason}"}
  end

  # A run whose outcome is unknown — its attempt ended before it closed
  # it, or its result was not kept — stays typed, so its caller (a turn's
  # launch, the gate's decision) records an unknown outcome, never a
  # failure (`Opus.Close.lost/1`).
  defp format_root_result({:error, {tag, message}} = unknown)
       when tag in [:uncertain, :result_lost] and is_binary(message),
       do: unknown

  defp format_root_result({:error, reason}) when not is_binary(reason) do
    # Render refusals through the gate's renderer; an internal term reads
    # as the fixed sentence and is logged by its shape.
    {:error, "authority_error: #{Sanctum.Refusals.render(reason)}"}
  end

  defp format_root_result(other), do: other

  # The execution slots' status (`Prima.Slots.status/1`) as `ctx`'s CYFR
  # sees it. The slots are the machine's, one set every CYFR shares, keyed
  # by each CYFR's athanor (`Opus.Attempt.slot_key/2`). The caps (`max`,
  # `key_max`, `child_reserve`) are that one set's; every count is this
  # CYFR's own: its holders and waiters by class, `available` the cap less
  # its own holders, and its athanors' holdings and unreaped kills, named by
  # athanor. Another CYFR's activity is not its to see, nor to read as the
  # difference from a total: that the machine is full is what a refusal
  # says (`Prima.Slots.refusal/1`). With one CYFR open, every count is the
  # machine's.
  defp slot_status(%Context{instance: %Prima.Instance{id: cyfr}}) do
    status = Prima.Slots.status(@slots)
    holders = for %{key: {^cyfr, athanor}} = held <- status.holders, do: %{held | key: athanor}
    waiters = for %{key: {^cyfr, _athanor}} = waiting <- status.waiters, do: waiting
    held = Enum.frequencies_by(holders, & &1.class)

    status
    |> Map.delete(:waiters)
    |> Map.merge(%{
      active: length(holders),
      available: max(status.max - length(holders), 0),
      root_active: Map.get(held, :root, 0),
      child_active: Map.get(held, :child, 0),
      background_active: Map.get(held, :background, 0),
      queued: length(waiters),
      queued_by_class:
        Map.new(status.queued_by_class, fn {class, _all} ->
          {class, Enum.count(waiters, &(&1.class == class))}
        end),
      holders: holders,
      keys: own_keys(status.keys, cyfr),
      unreaped: own_keys(status.unreaped, cyfr)
    })
  end

  defp own_keys(counts, cyfr),
    do: for({{^cyfr, athanor}, count} <- counts, into: %{}, do: {athanor, count})

  # Within the CYFR, the server's own contexts keep the full diagnostic; a
  # person gets the CYFR's counts plus those of the athanor in focus:
  # other athanors' identifiers and activity levels are not theirs to
  # enumerate. A platform administrator is answered as any person is:
  # their capability is over the instance, whose counts these are, and
  # not over the athanors holding them.
  defp scoped_slot_status(%Context{scope: :platform}, status), do: status

  defp scoped_slot_status(%Context{} = ctx, status) do
    status
    |> Map.drop([:holders, :keys, :unreaped])
    |> Map.put(:key_active, Map.get(status.keys, ctx.athanor_id, 0))
    |> Map.put(:key_unreaped, Map.get(status.unreaped, ctx.athanor_id, 0))
  end

  # Build the root run's options from MCP args
  defp build_run_opts(args) do
    opts = []

    # Add verify block if specified
    opts = if args["verify"], do: [{:verify, args["verify"]} | opts], else: opts

    # The account the root's own calls name, picked from its ingress
    opts = if args["connection"], do: [{:connection, args["connection"]} | opts], else: opts

    opts
  end

  # Format the root run's result for the MCP response
  # Converts atoms to strings for JSON serialization
  defp format_run_result(result, reference) do
    meta = result.metadata

    %{
      status: to_string(result.status),
      execution_id: meta.execution_id,
      result: result.output,
      duration_ms: meta.duration_ms,
      reference_digest: meta.reference_digest,
      user_id: meta.user_id,
      reference: reference,
      policy_applied: meta.policy_applied,
      # The tree's read threads as its root's terminal write left them:
      # what its result carries into whoever launched it.
      read_threads: result.read_threads
    }
  end

  # `usage`'s page: the declared default when absent, capped as `list`
  # caps it, and a count that bounds nothing refused.
  defp usage_limit(nil), do: {:ok, 20}
  defp usage_limit(limit) when is_integer(limit) and limit > 0, do: {:ok, min(limit, 1000)}

  defp usage_limit(_limit),
    do: {:error, {:invalid_argument, "limit must be a positive integer"}}

  # The profile is read through its owner in the caller's athanor, so a
  # profile of another athanor reads exactly as one that does not exist.
  # A head that no longer decodes is still this athanor's profile, and
  # the runs it admitted are facts of their own rows.
  defp usage_profile(ctx, profile_id) do
    case Sanctum.Consent.head_consent(ctx, profile_id) do
      {:ok, _consent} -> :ok
      {:error, :corrupt} -> :ok
      {:error, :not_found} -> {:error, {:not_found, "Profile", profile_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp usage_runs(ctx, profile_id, limit),
    do: Arca.Execution.list_by_profile(Context.actor(ctx), profile_id, limit)

  defp usage_run(row) do
    %{
      execution_id: row.id,
      root_execution_id: row.root_execution_id,
      origin: row.origin,
      kind: row.kind,
      status: row.status,
      reference: row.reference,
      turn_id: row.turn_id,
      schedule_id: row.schedule_id,
      started_at: DateTime.to_iso8601(row.started_at),
      completed_at: row.completed_at && DateTime.to_iso8601(row.completed_at)
    }
  end

  # Each execution status a list may filter on and its atom, made at
  # compile time so a caller's filter never makes one.
  @status_filters Map.new(Prima.ExecutionState.statuses(), &{&1, String.to_atom(&1)})

  defp parse_status_filter(status) when is_map_key(@status_filters, status),
    do: @status_filters[status]

  defp parse_status_filter(_), do: :all
end
