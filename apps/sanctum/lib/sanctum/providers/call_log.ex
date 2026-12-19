# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.CallLog do
  @moduledoc """
  The `call_log` tool over the call log (`Arca.CallLog`): one row per
  recorded call, each the projection of its admission decision. The rows
  are security rows, so Sanctum is their one reader.

  The provider declares `context_kind: :actor`: the gate authorizes every
  call with the caller's full context and hands these handlers the
  `Prima.Actor` it projects, and nothing else. What remains here is the
  residual the annotations cannot express: the log is tenant-scoped, so an
  actor with no athanor is refused before any row is read. An actor of
  `:platform` scope passes that check, and each store's reader decides what
  it reads: `list` and `stats` read one athanor's rows, the actor's. A
  row's `output` is what the call answered from that athanor; a call that
  answered from another holds `%{"redacted" => "cross_athanor"}` there
  instead (`Sanctum.CallLog`).

  `correlate` answers what a request left behind: its call rows,
  the executions it started and its policy logs (`correlation/2`, which
  the `decision` tool's `correlate` joins its own decisions to), beside
  its decisions, rendered by `Sanctum.Providers.Decision`. A leg that
  could not be read fails the lookup by the record it could not read; an
  id that every leg answered for and none carries is not found.
  """

  @behaviour Prima.Provider

  require Logger

  alias Sanctum.Providers.{Decision, PolicyLog}

  @impl true
  def service, do: "sanctum"

  @impl true
  def context_kind, do: :actor

  @impl true
  def tools do
    alias Prima.{Arg, Operation}

    [
      Operation.tool(
        [
          Operation.new(
            "call_log",
            "list",
            "List call log",
            [
              Arg.new("request_id", :string,
                description:
                  "The ingress request. Groups a whole chain: the call an ingress received and every tool a running reagent reached beneath it."
              ),
              Arg.new("tool", :string, description: "Tool name filter"),
              Arg.new("since", :string,
                description: "ISO8601 timestamp — return logs after this time"
              ),
              Arg.new("user_id", :string, description: "Filter by user ID"),
              Arg.new("status", :string, description: "Filter by status"),
              Arg.new("limit", :integer, description: "Max results (default: 20)")
            ],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [logs_answer()]
          ),
          Operation.new(
            "call_log",
            "get",
            "Get call log",
            [
              Arg.new("id", :string,
                required: true,
                description:
                  "The row's id, as list answers it: the one recorded call's id, not its ingress request_id."
              )
            ],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [call_answer()]
          ),
          Operation.new(
            "call_log",
            "correlate",
            "Correlate call log",
            [
              Arg.new("request_id", :string,
                required: true,
                description:
                  "The ingress request. Groups a whole chain: the call an ingress received and every tool a running reagent reached beneath it."
              )
            ],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [correlation_answer()]
          ),
          Operation.new(
            "call_log",
            "stats",
            "Stats call log",
            [
              Arg.new("since_hours", :integer,
                description: "Number of hours of request statistics (default: 1)"
              )
            ],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [stats_answer()]
          )
        ],
        description: "Query call logs - list, get, correlate, or view stats",
        title: "Call Log"
      )
    ]
  end

  # What call_log's actions answer: rows as `call_log_to_map/1` writes
  # them, a request's correlation and the recent counts. No word of an
  # entry names an action.
  defp logs_answer,
    do:
      Prima.Arg.new(
        "logs",
        {:record,
         [
           Prima.Arg.new("logs", {:array, Prima.Arg.new(nil, {:record, call_log_fields()})},
             required: true,
             description: "Newest first"
           ),
           not_kept_field("Why the list holds no older call, where an update took them")
         ]},
        description: "The rows the filters match"
      )

  defp call_answer,
    do: Prima.Arg.new("call", {:record, call_log_fields()}, description: "One recorded call")

  defp stats_answer do
    count = fn name -> Prima.Arg.new(name, :integer, required: true) end

    Prima.Arg.new(
      "stats",
      {:record,
       [
         Prima.Arg.new("since", :string, required: true, description: "ISO 8601"),
         count.("total"),
         count.("errors"),
         count.("avg_duration_ms"),
         Prima.Arg.new("error_rate", :number,
           required: true,
           description: "Errors as a percentage of the total, to one decimal"
         )
       ]},
      description: "The counts of the calls recorded since a time"
    )
  end

  @doc false
  # What a request left behind, as `correlate` answers it here and in the
  # `decision` tool: its call rows, executions, policy logs and decisions.
  @spec correlation_answer() :: Prima.Arg.t()
  def correlation_answer do
    leg = fn name, fields ->
      Prima.Arg.new(name, {:array, Prima.Arg.new(nil, {:record, fields})}, required: true)
    end

    Prima.Arg.new(
      "correlation",
      {:record,
       [
         Prima.Arg.new("request_id", :string, required: true),
         leg.("call_logs", call_log_fields()),
         leg.("executions", Arca.Providers.Records.execution_fields()),
         leg.("policy_logs", PolicyLog.policy_log_fields()),
         leg.("decisions", Decision.decision_fields()),
         not_kept_field("Why a call of the request has no row, where an update took it")
       ]},
      description: "Everything recorded under one request"
    )
  end

  defp not_kept_field(description),
    do: Prima.Arg.new("not_kept", :string, description: description)

  # One row's fields as `call_log_to_map/1` writes them.
  defp call_log_fields do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    [
      text.("id", []),
      text.("request_id", nullable: true),
      text.("user_id", []),
      text.("timestamp", description: "ISO 8601"),
      text.("tool", nullable: true),
      text.("action", nullable: true),
      text.("via", enum: Enum.map(Prima.Via.doors(), &Prima.Via.to_wire/1)),
      text.("status", enum: Arca.CallLog.statuses()),
      Prima.Arg.new("duration_ms", :integer, required: true, nullable: true),
      text.("routed_to", nullable: true),
      text.("refusal_class",
        nullable: true,
        enum: Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
      ),
      # The call's own, sanitized as recorded; null when none was kept.
      Prima.Arg.new("input", :json, required: true, nullable: true),
      Prima.Arg.new("output", :json, required: true, nullable: true),
      text.("error", nullable: true)
    ]
  end

  # ============================================================================
  # Handlers
  # ============================================================================

  @impl true
  def handle("call_log", %Prima.Actor{} = actor, %{"action" => "get", "id" => id}) do
    with :ok <- tenant_ok(actor) do
      case Arca.CallLog.get_tenant(actor, id) do
        nil ->
          missing(actor, id)

        # get_tenant is db-rescued and answers a tuple on an outage, the
        # storage refusal here rather than a row.
        {:error, :database_error} ->
          {:error, {:unavailable, "Storage"}}

        record ->
          {:ok, call_log_to_map(record)}
      end
    end
  end

  def handle("call_log", %Prima.Actor{}, %{"action" => "get"}) do
    {:error, {:invalid_argument, "Missing required argument: id"}}
  end

  def handle("call_log", %Prima.Actor{} = actor, %{"action" => "list"} = args) do
    with :ok <- tenant_ok(actor) do
      opts =
        [limit: min(args["limit"] || 20, 1000)]
        |> maybe_put(:user_id, args["user_id"])
        |> maybe_put(:status, args["status"])
        |> maybe_put(:request_id, args["request_id"])
        |> maybe_put(:tool, args["tool"])

      with {:ok, opts} <- since_opt(opts, args["since"]),
           {:ok, records} <- Arca.CallLog.list(actor, opts) do
        # Read to its end, and not the rows of one request, whose calls are
        # made within one opening.
        whole? = length(records) < opts[:limit] and (records == [] or is_nil(opts[:request_id]))

        {:ok,
         Map.merge(
           %{logs: Enum.map(records, &call_log_to_map/1)},
           if(whole?, do: list_begins(actor, opts[:since]), else: %{})
         )}
      else
        {:error, :no_athanor} -> {:error, :missing_tenant}
        {:error, :database_error} -> {:error, {:unavailable, "Storage"}}
        {:error, _} = err -> err
      end
    end
  end

  def handle("call_log", %Prima.Actor{} = actor, %{
        "action" => "correlate",
        "request_id" => request_id
      }) do
    with :ok <- tenant_ok(actor) do
      read = Arca.DecisionLog.correlate(actor, request_id)

      decisions =
        with {:ok, rows} <- read, do: {:ok, Enum.map(rows, &Decision.decision_to_map/1)}

      legs = legs(actor, request_id)

      with {:ok, answer} <- legs |> Map.put(:decisions, decisions) |> concluded(request_id),
           do: {:ok, Map.merge(answer, not_kept(actor, read, legs.call_logs))}
    end
  end

  def handle("call_log", %Prima.Actor{}, %{"action" => "correlate"}) do
    {:error, {:invalid_argument, "Missing required argument: request_id"}}
  end

  def handle("call_log", %Prima.Actor{} = actor, %{"action" => "stats"} = args) do
    with :ok <- tenant_ok(actor) do
      since_hours = args["since_hours"] || 1

      since = DateTime.utc_now() |> DateTime.add(-since_hours * 3600, :second)

      case Arca.CallLog.stats(actor, since: since) do
        {:ok, stats} ->
          {:ok,
           %{
             since: DateTime.to_iso8601(since),
             total: stats.total,
             errors: stats.errors,
             avg_duration_ms: stats.avg_duration_ms,
             error_rate:
               if(stats.total > 0,
                 do: Float.round(stats.errors / stats.total * 100, 1),
                 else: 0.0
               )
           }}

        {:error, :no_athanor} ->
          {:error, :missing_tenant}

        {:error, :database_error} ->
          {:error, {:unavailable, "Storage"}}
      end
    end
  end

  def handle("call_log", %Prima.Actor{}, _args) do
    {:error, Prima.Provider.invalid_action("call_log", action_enum("call_log"))}
  end

  # ============================================================================
  # The correlation
  # ============================================================================

  @doc false
  # What a request left behind besides its decisions, joined best-effort:
  # a storage outage on one leg leaves that leg empty rather than raising
  # on the error tuple. The executions are rendered by the records door and
  # the policy logs by the policy log's, each the owner of its projection.
  # `decisions` are the request's own, as the decision log read them.
  @spec correlation(Prima.Actor.t(), String.t(), [Prima.Decision.t()]) :: map()
  def correlation(%Prima.Actor{} = actor, request_id, decisions) do
    legs = legs(actor, request_id)

    legs
    |> Map.new(fn {leg, read} -> {leg, rows_or_empty(read)} end)
    |> Map.put(:request_id, request_id)
    |> Map.merge(not_kept(actor, {:ok, decisions}, legs.call_logs))
  end

  # A call the log holds no row of: one an update took says so, where its
  # decision still stands; any other is not found.
  defp missing(actor, id) do
    with {:ok, decision} <- Arca.DecisionLog.get(actor, id),
         {:ok, words} when is_binary(words) <- Sanctum.CallLog.not_kept(actor, decision, []) do
      {:error, :call_not_kept}
    else
      {:error, :database_error} -> {:error, {:unavailable, "Storage"}}
      _no_such_call -> {:error, {:not_found, "Call", id}}
    end
  end

  # What a list read to its end says of the calls before it: where it
  # begins and why, when an update took older rows its `since` asks for.
  # Best-effort, as the correlation's is: a store that cannot say leaves
  # the rows to stand alone.
  defp list_begins(actor, since) do
    case Arca.CallLog.retired_before(actor) do
      {:ok, %DateTime{} = at} ->
        if is_nil(since) or DateTime.before?(since, at) do
          begins = at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

          %{not_kept: "The list begins at #{begins}. " <> Prima.Refusal.message(:call_not_kept)}
        else
          %{}
        end

      _none_or_unread ->
        %{}
    end
  end

  # The oldest decision of the request, as `correlate` reads them, says it
  # for the rest: a request's calls are made within one opening.
  defp not_kept(actor, {:ok, [oldest | _]}, {:ok, rows}) do
    case Sanctum.CallLog.not_kept(actor, oldest, rows) do
      {:ok, words} when is_binary(words) -> %{not_kept: words}
      _kept_or_unread -> %{}
    end
  end

  defp not_kept(_actor, _decisions, _rows), do: %{}

  defp rows_or_empty({:ok, rows}), do: rows
  defp rows_or_empty({:error, _}), do: []

  # Each leg's read as its store answered it: its rows, or the failure.
  defp legs(actor, request_id) do
    %{
      call_logs:
        case Arca.CallLog.list(actor, request_id: request_id, limit: 100) do
          {:ok, rows} -> {:ok, Enum.map(rows, &call_log_to_map/1)}
          {:error, _} = error -> error
        end,
      executions:
        case Arca.Execution.list_by_request(actor, request_id) do
          rows when is_list(rows) ->
            {:ok, Enum.map(rows, &Arca.Providers.Records.execution_to_map/1)}

          {:error, _} = error ->
            error
        end,
      policy_logs:
        case Arca.PolicyLog.list(actor, request_id: request_id, limit: 100) do
          {:ok, rows} -> {:ok, Enum.map(rows, &PolicyLog.policy_log_to_map/1)}
          {:error, _} = error -> error
        end
    }
  end

  @leg_names %{
    decisions: "the decision log",
    call_logs: "the call log",
    executions: "the executions",
    policy_logs: "the policy log"
  }

  # What the legs' reads conclude. A leg that could not be read fails the
  # lookup by the record it could not read: a failed read is never drawn
  # as an empty leg, nor as a request that is not there. Only when every
  # leg answered and none holds the id, a row's call id passed for its
  # request id among them, is the request not found.
  defp concluded(reads, request_id) do
    case for {leg, {:error, _}} <- reads, do: @leg_names[leg] do
      [] ->
        rows = Map.new(reads, fn {leg, {:ok, rows}} -> {leg, rows} end)

        if Enum.all?(Map.values(rows), &(&1 == [])),
          do: {:error, {:not_found, "Request", request_id}},
          else: {:ok, Map.put(rows, :request_id, request_id)}

      unread ->
        {:error,
         {:unavailable,
          "The lookup of #{request_id} could not be completed, since " <>
            Enum.join(Enum.sort(unread), " and ") <> " could not be read; storage"}}
    end
  end

  @doc false
  # A `since` argument as the stores filter on it: an ISO8601 timestamp,
  # or the caller's error. The `decision` tool's filters read it too.
  @spec since_opt(keyword(), String.t() | nil) :: {:ok, keyword()} | {:error, term()}
  def since_opt(opts, nil), do: {:ok, opts}

  def since_opt(opts, since_str) do
    case DateTime.from_iso8601(since_str) do
      {:ok, dt, _} -> {:ok, Keyword.put(opts, :since, dt)}
      _ -> {:error, {:invalid_argument, "Invalid ISO8601 timestamp for 'since': #{since_str}"}}
    end
  end

  # ============================================================================
  # Tenancy
  # ============================================================================

  # The log is tenant-scoped: an actor with no athanor is refused before it
  # can reach any athanor's rows. A `:platform` scope actor reads across
  # athanors and needs none.
  defp tenant_ok(%Prima.Actor{scope: :platform}), do: :ok
  defp tenant_ok(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: :ok
  defp tenant_ok(%Prima.Actor{}), do: {:error, :missing_tenant}

  # ============================================================================
  # Internal
  # ============================================================================

  defp call_log_to_map(%{id: _} = log) do
    %{
      id: log.id,
      request_id: log.request_id,
      user_id: log.user_id,
      timestamp: format_datetime(log.timestamp),
      tool: log.tool,
      action: log.action,
      via: log.via,
      status: log.status,
      duration_ms: log.duration_ms,
      routed_to: log.routed_to,
      # The row's meaning: a refused call's class. A JSON-RPC code is a
      # transport's rendering of it, and the rows carry none.
      refusal_class: log.refusal_class,
      input: decode_json(log.input, "input"),
      output: decode_json(log.output, "output"),
      error: log.error
    }
  end

  defp format_datetime(value), do: Prima.Time.iso8601(value)

  defp decode_json(nil, _field), do: nil

  # An audit field: corrupt JSON must read AS corruption, never silently
  # pass through as a string where a map was recorded.
  defp decode_json(str, field) when is_binary(str),
    do: decode_stored(str, %{"_decode_error" => "stored snapshot was not valid JSON"}, field)

  # A stored JSON column that does not decode reads as its default. The
  # line names the column and its size, never its bytes. `decode_json/2`
  # answers nil itself.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Sanctum.Providers.CallLog] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end

  # `Arca.QueryHelpers.maybe_put/3`, which Arca does not export.
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp action_enum(tool) do
    [tool_def] = for t <- tools(), t.name == tool, do: t
    get_in(tool_def, [:input_schema, "properties", "action", "enum"])
  end
end
