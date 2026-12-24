# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Provider do
  @moduledoc """
  The provider of the execution operations.

  Provides a single `execution` tool with action-based dispatch:
  - `run` - Run a reagent's function with its arguments
  - `run_stream` - Start one in the background and answer its event stream
  - `list` - List execution instances
  - `logs` - Retrieve execution record and logs
  - `cancel` - Cancel a running execution
  - `retry` - Run a schedule's or a feed's failed run again, as it ran
  - `status` - Execution slot diagnostics
  - `read_resource` - Read an `opus://executions/…` resource

  Runs and cancels go through `Opus`; reads
  come from the execution records (`Opus.Record`). Its service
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

  A run stands on its reagent's manifest and names no profile
  (`Opus.run_root/4`). It is `programmatic` (`Prima.Origin`), so nobody
  watches it: at its first line no standing answer covers it stops, its
  card waiting on the person's screens, and it answers as any failed run
  does, with its row's error, the one sentence `Opus.Close.stopped_at_line/2`
  writes, in its class, `confirmation_required`. A run that was admitted
  and broke is refused under its id (`Prima.Refusal`'s `execution_id`),
  by which `logs` reads its record.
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

  # The names of the schedules that made any of `records`, by id.
  defp schedule_names(ctx, records) do
    case for(%{schedule_id: id} when is_binary(id) <- records, uniq: true, do: id) do
      [] -> {:ok, %{}}
      ids -> Arca.CronSchedule.names(Context.actor(ctx), ids)
    end
  end

  # A turn's empty listing says what emptied it, the turn read again with
  # no filter: a model reading a bare empty list reports that no run
  # exists anywhere, and one told "no runs" while a filter hid them
  # reports that the turn started none.
  defp turn_note(ctx, {:turn, _turn} = chain, []) do
    with {:ok, any} <- Record.list(ctx, limit: 1, status: :all, chain: chain) do
      {:ok,
       if(any == [],
         do: "No runs in this turn",
         else: "This turn has runs, and none match the status and limit asked"
       )}
    end
  end

  defp turn_note(_ctx, _chain, _records), do: {:ok, nil}

  # A run with no duration yet, one still open, reads "-" as the
  # Executions list's column does, never "0ms".
  defp duration(ms) when is_integer(ms), do: "#{ms}ms"
  defp duration(nil), do: "-"

  # A run's status as its log says it, with what its end is called where it
  # is no failure: "failed (Bad input)".
  defp status(%{status: status, error_class: class}) do
    case Cyfr.Bus.Execution.no_failure(class) do
      nil -> "#{status}"
      words -> "#{status} (#{words})"
    end
  end

  # Format execution record as human-readable logs
  defp format_execution_logs(record) do
    lines = [
      "=== Execution #{record.id} ===",
      "Status: #{status(record)}",
      "Function: #{record.function}",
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
              Arg.new("connection", :string,
                description:
                  "The vault entry the run uses where a credential need it fits is asked for, by its name: one of your own entries. A name that is none of them is refused `connection_not_granted`; a revoked entry's name passes, and its credential line asks, unless your standing \"don't allow\" for that caller refuses it. Omitted names none."
              )
            ],
            answers: [run_answer()],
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
              )
            ],
            answers: [stream_answer()],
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
            answers: executions_answers(),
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
            answers: [execution_answer()],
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
            answers: [cancelled_answer()],
            kind: :write,
            planes: [:external, :in_chain],
            permission: :execute
          ),
          # A run started again is an external act, decided when it is
          # asked as a run is. A desktop offers it as a direct control
          # (`Compendium.Tincture.Rules`), since it repeats what the person
          # already ran.
          Operation.new(
            "execution",
            "retry",
            "Retry execution",
            [
              Arg.new("execution_id", :string,
                required: true,
                description:
                  "retry: the failed run to run again, one a schedule or a feed started; it " <>
                    "runs as a new run with the same reagent and call, answered " <>
                    "accepted with the new run's id once it starts"
              )
            ],
            answers: [accepted_answer()],
            kind: :execute,
            planes: [:external],
            permission: :execute
          ),
          # Slot diagnostics are tenant-operational: global counters
          # with no chain grain to scope them to, so the operation is out
          # of the in-chain plane rather than serving a number that means
          # nothing to the caller.
          Operation.new("execution", "status", "Status execution", [],
            answers: slots_answers(),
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
            answers: [resource_answer()],
            kind: :read,
            planes: [:external],
            permission: :storage_read,
            recovery: :replay_safe,
            resource_schemes: ["opus"]
          )
        ],
        description:
          "Run reagents' functions and manage their runs. A call from a turn lists, reads and " <>
            "cancels only that turn's runs and what they started, and a call from a reagent run " <>
            "only its own chain's: the person's other runs are on their Executions page.",
        title: "Execution"
      )
    ]
  end

  # What each action answers (`Prima.Operation`'s `answers`), as its
  # handler below builds it. A run's `result` and a record's `input` and
  # `output` are the reagent's and the caller's own JSON, kept as given.
  defp run_answer do
    Arg.new(
      "run",
      {:record,
       [
         # A run answers once it completed; any other end is its refusal.
         Arg.new("status", :string, required: true, enum: ["completed"]),
         Arg.new("execution_id", :string, required: true),
         Arg.new("result", :json,
           required: true,
           nullable: true,
           description: "What the function returned, as it returned it"
         ),
         Arg.new("duration_ms", :integer, required: true),
         Arg.new("reference_digest", :string, required: true),
         Arg.new("user_id", :string, required: true),
         Arg.new("reference", :string, required: true),
         Arg.new("policy_applied", {:record, policy_fields()},
           required: true,
           description: "The edge and limits the execution was held to"
         ),
         Arg.new("read_threads", {:array, Arg.new(nil, :string)},
           required: true,
           description: "The threads the execution read, which its result carries"
         )
       ]},
      description: "The execution, ended, with what its function returned"
    )
  end

  # The policy a run was admitted under (`Opus.Admission`'s host policy).
  defp policy_fields do
    texts = fn name -> Arg.new(name, {:array, Arg.new(nil, :string)}, required: true) end

    [
      texts.("allowed_domains"),
      Arg.new(
        "rate_limit",
        {:record,
         [
           Arg.new("requests", :integer, required: true),
           Arg.new("window", :string, required: true, example: "1m")
         ]},
        required: true
      ),
      Arg.new("max_memory_bytes", :integer, required: true),
      Arg.new("timeout", :string, required: true, example: "3m"),
      texts.("allowed_tools"),
      texts.("allowed_paths"),
      texts.("allowed_actions")
    ]
  end

  defp stream_answer do
    Arg.new(
      "stream",
      {:record,
       [
         Arg.new("execution_id", :string, required: true),
         Arg.new("stream_url", :string,
           required: true,
           description: "Its events, as server-sent events"
         )
       ]},
      description: "The execution, started, and where its events stream"
    )
  end

  defp error_class_field do
    Arg.new("error_class", :string,
      required: true,
      nullable: true,
      enum: Enum.map(Prima.Refusal.classes(), &Atom.to_string/1),
      description: "The kind of error it is; confirmation_required where it stopped at a question"
    )
  end

  defp executions_answers do
    run =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("execution_id", :string, required: true),
           Arg.new("request_id", :string, required: true, nullable: true),
           Arg.new("parent_execution_id", :string, required: true, nullable: true),
           Arg.new("status", :string, required: true, enum: Prima.ExecutionState.statuses()),
           Arg.new("reference", :string, required: true),
           Arg.new("function", :string, required: true),
           Arg.new("started_at", :string, required: true),
           Arg.new("completed_at", :string, required: true, nullable: true),
           Arg.new("duration_ms", :integer, required: true, nullable: true),
           Arg.new("error", :string, required: true, nullable: true),
           error_class_field(),
           Arg.new("answered", :string,
             required: true,
             nullable: true,
             enum: ["ok", "err"],
             description:
               "err when the reagent gave its result's error case; null until it completed"
           ),
           Arg.new("visitor_id", :string, required: true, nullable: true),
           Arg.new("schedule", :string,
             required: true,
             nullable: true,
             description:
               "The name of the schedule it was started by; null when no schedule started it"
           )
         ]}
      )

    listing = fn empty ->
      [
        Arg.new("executions", {:array, run}, required: true, example: empty),
        Arg.new("count", :integer, required: true, example: empty && 0),
        Arg.new("user_id", :string, required: true)
      ]
    end

    [
      Arg.new("executions", {:record, listing.(nil)},
        description: "The executions, newest first"
      ),
      Arg.new(
        "turn_empty",
        {:record,
         listing.([]) ++
           [
             Arg.new("note", :string,
               required: true,
               example: "No runs in this turn",
               description: "Why the listing is empty: the turn has no executions, or none match"
             )
           ]},
        description: "A turn's listing with no execution in it, saying why"
      )
    ]
  end

  defp execution_answer do
    Arg.new(
      "execution",
      {:record,
       [
         Arg.new("execution_id", :string, required: true),
         Arg.new("request_id", :string, required: true, nullable: true),
         Arg.new("user_id", :string, required: true),
         Arg.new("status", :string, required: true, enum: Prima.ExecutionState.statuses()),
         Arg.new("started_at", :string, required: true),
         Arg.new("completed_at", :string, required: true, nullable: true),
         Arg.new("duration_ms", :integer, required: true, nullable: true),
         Arg.new("error", :string, required: true, nullable: true),
         error_class_field(),
         Arg.new("function", :string, required: true),
         Arg.new("reference_digest", :string, required: true, nullable: true),
         Arg.new("reference", :string, required: true),
         Arg.new("input", :json, required: true, nullable: true),
         Arg.new("output", :json, required: true, nullable: true),
         Arg.new("logs", :string, required: true, description: "The execution's record as text")
       ]},
      description: "The execution's record"
    )
  end

  defp cancelled_answer do
    Arg.new(
      "cancelled",
      {:record,
       [
         Arg.new("cancelled", :boolean, required: true, example: true),
         Arg.new("execution_id", :string, required: true)
       ]},
      description: "The execution cancelled"
    )
  end

  defp accepted_answer do
    Arg.new(
      "accepted",
      {:record,
       [
         # The one word a retry answers, written in its handler.
         Arg.new("status", :string, required: true, enum: ["accepted"]),
         Arg.new("execution_id", :string, required: true, description: "The new execution"),
         Arg.new("retry_of", :string, required: true, description: "The execution it repeats")
       ]},
      description: "The new execution, started"
    )
  end

  # The slots' counts as a person reads them, or, for the server's own
  # contexts, with every athanor's holdings (`scoped_slot_status/2`). Slots
  # that could not be read answer every count 0 and nothing held
  # (`Prima.Slots.status/1`).
  defp slots_answers do
    count = fn name, unread -> Arg.new(name, :integer, required: true, example: unread && 0) end

    # Each class counted, 0 when none waits.
    classes =
      {:record,
       for(class <- ~w(root child background), do: Arg.new(class, :integer, required: true))}

    counts = fn unread ->
      Enum.map(
        ~w(max active available child_reserve key_max root_active child_active background_active queued),
        &count.(&1, unread)
      ) ++
        [
          Arg.new("queued_by_class", classes,
            required: true,
            example: unread && %{root: 0, child: 0, background: 0}
          )
        ]
    end

    unread = [
      Arg.new("error", :string,
        required: true,
        example: "unavailable",
        description: "The slots could not be read: every count is 0"
      )
    ]

    holder =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("pid", :string, required: true),
           Arg.new("alive", :boolean, required: true),
           Arg.new("held_ms", :integer, required: true),
           Arg.new("class", :string, required: true),
           Arg.new("key", :string, required: true, description: "The athanor holding it")
         ]}
      )

    person = fn unread -> [count.("key_active", unread), count.("key_unreaped", unread)] end

    instance = fn unread ->
      none = if unread, do: %{}

      [
        Arg.new("holders", {:array, holder}, required: true, example: unread && []),
        Arg.new("keys", {:map, Arg.new(nil, :integer)}, required: true, example: none),
        Arg.new("unreaped", {:map, Arg.new(nil, :integer)}, required: true, example: none)
      ]
    end

    [
      Arg.new("slots", {:record, counts.(nil) ++ person.(nil)},
        description: "This CYFR's counts and the athanor in focus's"
      ),
      Arg.new("instance", {:record, counts.(nil) ++ instance.(nil)},
        description: "This CYFR's counts with every athanor's, for the server's own contexts"
      ),
      Arg.new("slots_unread", {:record, counts.(true) ++ person.(true) ++ unread},
        description: "A person's counts while the slots could not be read"
      ),
      Arg.new("instance_unread", {:record, counts.(true) ++ instance.(true) ++ unread},
        description: "The server's own counts while the slots could not be read"
      )
    ]
  end

  defp resource_answer do
    Arg.new(
      "resource",
      {:record,
       [
         Arg.new("content", :string, required: true),
         Arg.new("mimeType", :string, required: true)
       ]},
      description: "The resource's content and its media type"
    )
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
  # Authority from an in-chain call — the confused-deputy shape the
  # in-chain entry (`Opus.admit_child/5`) exists to prevent. A reagent runs a child through its own import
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
           Record.list(ctx, limit: limit, status: status_filter, chain: chain),
         {:ok, schedules} <- schedule_names(ctx, records),
         {:ok, note} <- turn_note(ctx, chain, records) do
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
            error: record.error,
            error_class: record.error_class && Atom.to_string(record.error_class),
            answered: record |> Record.answered() |> answered(),
            visitor_id: record.visitor_id,
            schedule: schedules[record.schedule_id]
          }
        end)

      result = %{executions: executions, count: length(executions), user_id: ctx.user_id}
      {:ok, if(note, do: Map.put(result, :note, note), else: result)}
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
         error_class: record.error_class && Atom.to_string(record.error_class),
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
  # as a root of its own with the pinned reagent and the call document, on
  # its manifest as any run stands. Only such a run is repeated exactly
  # from its row: its seed was empty and it named no connection, while a
  # run started anywhere else may have carried a launch's read threads or
  # a connection the row does not record. The retry starts as the caller's
  # own run, recording the caller's origin. It
  # answers `accepted` with the new run's id once the run is admitted
  # (`Opus.start_root/4`), and the run goes on as a fired run does: its
  # outcome is the run's own, on its row and `runs.changes`, never the
  # retry's answer.
  def handle("execution", %Context{} = ctx, %{"action" => "retry", "execution_id" => id})
      when is_binary(id) do
    with :ok <- may_read_runs(ctx),
         {:ok, record} <- retriable(ctx, id),
         :ok <- Record.retriable(record),
         {:ok, call} <- Record.input(ctx, record) do
      case Opus.start_root(ctx, record.reference, call, []) do
        {:ok, execution_id} ->
          {:ok, %{status: "accepted", execution_id: execution_id, retry_of: record.id}}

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

  # Admit the run, then answer its id and stream URL while it goes on in
  # the background (`Opus.start_root/4`); the caller follows the SSE
  # endpoint for its events. A run admission refuses answers that refusal
  # here, in the words and code a plain run answers with, and leaves no
  # stream behind.
  defp start_root("run_stream", ctx, call, args) do
    reference = args["reference"]
    execution_id = Record.generate_id()

    # This execution is the root: its events are its own stream.
    opts = [execution_id: execution_id] ++ build_run_opts(args)

    case Opus.start_root(ctx, reference, call, opts) do
      {:ok, ^execution_id} ->
        {:ok,
         %{
           execution_id: execution_id,
           stream_url: "/api/executions/#{execution_id}/events"
         }}

      refused ->
        {:error, reason} = format_root_result(refused)
        {:error, refused_under(ctx, execution_id, reason)}
    end
  end

  # Run the reagent's function to completion as a root, under an id minted
  # here so that a run that breaks is refused under it. A turn's launch
  # named its run's id itself, on the context (`Aqua.Launch`), and reads
  # that run's row.
  defp start_root("run", %Context{launch: nil} = ctx, call, args) do
    execution_id = Record.generate_id()

    with {:error, reason} <- run_root(ctx, call, args, execution_id: execution_id),
         do: {:error, refused_under(ctx, execution_id, reason)}
  end

  defp start_root("run", ctx, call, args), do: run_root(ctx, call, args, [])

  defp run_root(ctx, call, args, opts) do
    case ctx
         |> Opus.run_root(args["reference"], call, opts ++ build_run_opts(args))
         |> format_root_result() do
      {:ok, result} ->
        # Format response for MCP (convert atoms to strings for JSON)
        {:ok, format_run_result(result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `reason` as the refusal of the run `execution_id`, where admission wrote
  # its row; a call no run came of is refused as it is.
  defp refused_under(ctx, execution_id, reason) do
    case Arca.Execution.get_tenant(Context.actor(ctx), execution_id) do
      %{} -> %{Sanctum.Refusals.classify(reason) | execution_id: execution_id}
      _no_row -> reason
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

  # A confirmation the run asks for stays typed for its protocol code,
  # structured data and shared rendering.
  defp format_root_result({:error, {:confirmation_required, payload}} = refused)
       when is_map(payload),
       do: refused

  # A connection that is none of the person's own entries stays
  # typed, in its own sentence (`Prima.Refusal`).
  defp format_root_result({:error, :connection_not_granted} = refused), do: refused

  # A reference, or a dependency of its graph, that the registry does not
  # hold stays typed: not found, naming it.
  defp format_root_result({:error, {:not_found, {:entry, _ref}}} = refused), do: refused

  # A read the root's building could not make right now, or read damaged,
  # stays typed, so the caller is answered in its own class (unavailable
  # or corrupt) and sentence, never as an authority error: the entry index
  # and the graph of reagents (`Prima.Refusal`). Any read answered as an
  # outage of what it names, `{:unavailable, subject}`, keeps that class
  # by its shape, whatever the subject's words.
  defp format_root_result({:error, :projection_unavailable} = refused), do: refused

  defp format_root_result({:error, {:unavailable, subject}} = refused) when is_binary(subject),
    do: refused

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

  # A run that stopped at a question, or whose call was not accepted,
  # keeps its class (`Opus.Close.fail/4`).
  defp format_root_result({:error, %Prima.Refusal{class: class}} = refused)
       when class in [:confirmation_required, :invalid_argument],
       do: refused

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

    # The vault entry the run uses, by name
    opts = if args["connection"], do: [{:connection, args["connection"]} | opts], else: opts

    opts
  end

  # Format the root run's result for the MCP response
  # Converts atoms to strings for JSON serialization. The reference is the
  # version that ran, whatever the caller named.
  defp format_run_result(result) do
    meta = result.metadata

    %{
      status: to_string(result.status),
      execution_id: meta.execution_id,
      result: result.output,
      duration_ms: meta.duration_ms,
      reference_digest: meta.reference_digest,
      user_id: meta.user_id,
      reference: meta.reference,
      policy_applied: meta.policy_applied,
      # The tree's read threads as its root's terminal write left them:
      # what its result carries into whoever launched it.
      read_threads: result.read_threads
    }
  end

  # Each execution status a list may filter on and its atom, made at
  # compile time so a caller's filter never makes one.
  @status_filters Map.new(Prima.ExecutionState.statuses(), &{&1, String.to_atom(&1)})

  defp parse_status_filter(status) when is_map_key(@status_filters, status),
    do: @status_filters[status]

  defp parse_status_filter(_), do: :all

  # A completed run's answer as a listing says it (`Opus.Record.answered/1`).
  defp answered(nil), do: nil
  defp answered(answer), do: Atom.to_string(answer)
end
