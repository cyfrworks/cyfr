# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Providers.Records do
  @moduledoc """
  The `record` tool over what Arca persists about executions, the
  `retention` tool over what the athanor keeps of its records, and the
  reader behind the `arca://files/{path}` resource. The decision record,
  the call log and the policy log are security rows, read through
  Sanctum's own tools; their correlation renders a request's executions
  through this door's projection (`execution_to_map/1`).

  The provider declares `context_kind: :actor`: the gate authorizes every
  call with the caller's full context and hands these handlers the
  `Prima.Actor` it projects, and nothing else. What remains here is the
  residual the annotations cannot express: the stores are tenant-scoped,
  so an actor with no athanor is refused before any row is read (an actor
  of `:platform` scope reads across athanors and is not), and in-chain an
  execution reads its own payload alone, for the attempt the host stamped
  on its lineage and only while that attempt is its current one.

  ## The `retention` tool

  `get` reads the athanor's retention settings, `set` patches them
  (`storage_write`) and answers them as they now stand, and `cleanup`
  runs one kind's policy now (`admin`); it names its `cleanup_type`
  (`Arca.Retention`) and `dry_run`, and one that leaves either out is
  refused. The settable keys and the cleanup vocabulary derive from the
  retention roster. A cleanup answers what it `deleted`, or with
  `dry_run` true what it `would_delete`; for
  `archive_days`, which archives threads and deletes nothing, what it
  `archived` and `would_archive`. Settings are an
  athanor's, so an actor with no athanor is refused whatever its scope.

  ## The files resource

  `read/3` answers an `arca://files/{path}` URI with the file's bytes. It
  is reached only after the gate admitted the declaring operation
  (`resource.read`) and projected the actor, and it is given the exact
  roots the admitted caller may read — computed from the admitted context,
  never from the caller's arguments. It intersects them with
  `Arca.Storage.tenant_roots/0`, refuses an actor with no athanor before
  touching a blob, validates the path and refuses a root outside the list.
  It makes no permission decision of its own: the gate made it.
  """

  @behaviour Prima.Provider

  require Logger

  import Arca.QueryHelpers, only: [maybe_put: 3]

  @impl true
  def service, do: "arca"

  @impl true
  def context_kind, do: :actor

  @impl true
  def tools do
    alias Prima.{Arg, Operation}
    # In-chain, an execution reads its own payload alone, for the
    # attempt the host stamped on its lineage.
    [
      Operation.tool(
        [
          Operation.new(
            "record",
            "get",
            "Get record",
            [Arg.new("id", :string, required: true, description: "Execution ID")],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [execution_answer()]
          ),
          Operation.new(
            "record",
            "list",
            "List record",
            [
              Arg.new("user_id", :string, description: "User who initiated execution"),
              Arg.new("status", :string,
                description: "Execution status: running, completed, failed, cancelled"
              ),
              Arg.new("limit", :integer,
                description: "Maximum number of records to return (default: 20)"
              ),
              Arg.new("parent_execution_id", :string,
                description: "Filter by the parent execution ID"
              )
            ],
            kind: :read,
            recorded: false,
            planes: [:external],
            permission: :storage_read,
            answers: [executions_answer()]
          ),
          Operation.new(
            "record",
            "payload",
            "Payload record",
            [
              Arg.new("id", :string, required: true, description: "Execution ID"),
              Arg.new("kind", :string,
                description: "payload only: which retained payload (default result)",
                enum: ["input", "result"]
              ),
              Arg.new("attempt", :string,
                description:
                  "payload only: the attempt whose payload to answer (default: the execution's current attempt)"
              )
            ],
            kind: :read,
            recorded: false,
            planes: [:external, :in_chain],
            permission: :storage_read,
            answers: [payload_answer()]
          )
        ],
        description: "Query execution records - get or list executions",
        title: "Execution Records"
      ),
      retention_tool()
    ]
  end

  # Both the settable keys and the cleanup vocabulary derive from the
  # roster, so a new kind is on this surface the moment it exists.
  defp retention_tool do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new("retention", "get", "Get retention", [],
          kind: :read,
          planes: [:external],
          permission: :storage_read,
          answers: [settings_answer()]
        ),
        Operation.new(
          "retention",
          "set",
          "Set retention",
          [
            Arg.new(
              "settings",
              {:record,
               Enum.map(Arca.Retention.kinds(), fn kind ->
                 Arg.new(kind.key(), :integer, description: setting_description(kind))
               end)},
              required: true,
              description: "Retention settings"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :storage_write,
          answers: [updated_answer()]
        ),
        Operation.new(
          "retention",
          "cleanup",
          "Cleanup retention",
          [
            Arg.new("cleanup_type", :string,
              required: true,
              enum: Enum.map(Arca.Retention.kinds(), & &1.key()),
              description: "Kind of records to clean up"
            ),
            Arg.new("dry_run", :boolean,
              required: true,
              description:
                "If true, count what the cleanup would delete (or, for archive_days, archive) without doing it"
            )
          ],
          kind: :destructive,
          planes: [:external],
          permission: :admin,
          answers: cleanup_answers()
        )
      ],
      description: "Manage data retention policies - get settings, set settings, or run cleanup",
      title: "Retention"
    )
  end

  # What record's actions answer: an execution as `execution_to_map/1`
  # writes it, a list of them, and a retained payload. No word of an
  # entry names an action.
  defp execution_answer,
    do: Prima.Arg.new("execution", {:record, execution_fields()}, description: "One execution")

  defp executions_answer,
    do:
      Prima.Arg.new(
        "executions",
        {:record,
         [
           Prima.Arg.new(
             "executions",
             {:array, Prima.Arg.new(nil, {:record, execution_fields()})},
             required: true
           )
         ]},
        description: "The executions the filters match"
      )

  defp payload_answer do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    Prima.Arg.new(
      "payload",
      {:record,
       [
         text.("execution_id", []),
         text.("kind", enum: ["input", "result"]),
         text.("digest", []),
         Prima.Arg.new("bytes", :integer, required: true),
         text.("retention_class", []),
         text.("content", description: "The payload's bytes, base64"),
         text.("mimeType", [])
       ]},
      description: "One retained payload"
    )
  end

  @doc false
  # One execution's fields as `execution_to_map/1` writes them. The call
  # log's correlation declares its executions leg with them.
  @spec execution_fields() :: [Prima.Arg.t()]
  def execution_fields do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end
    # The execution's own, as stored; null when none was kept.
    json = fn name -> Prima.Arg.new(name, :json, required: true, nullable: true) end

    [
      text.("id", []),
      text.("request_id", nullable: true),
      text.("reference", []),
      text.("input_hash", nullable: true),
      text.("user_id", []),
      text.("function", []),
      text.("reference_digest", nullable: true),
      text.("started_at", description: "ISO 8601"),
      text.("completed_at", nullable: true, description: "ISO 8601"),
      Prima.Arg.new("duration_ms", :integer, required: true, nullable: true),
      text.("status", enum: Prima.ExecutionState.statuses()),
      text.("error_message", nullable: true),
      json.("input"),
      json.("output"),
      json.("host_policy"),
      text.("parent_execution_id", nullable: true)
    ]
  end

  # What retention's actions answer: the settings as they stand, the
  # same after a change, and what a cleanup did or would do. No word of
  # an entry names an action.
  defp settings_answer,
    do:
      Prima.Arg.new("settings", {:record, [action_echo("get"), settings_field()]},
        description: "The athanor's retention settings"
      )

  defp updated_answer,
    do:
      Prima.Arg.new(
        "updated",
        {:record,
         [
           action_echo("set"),
           Prima.Arg.new("updated", :boolean, required: true),
           settings_field()
         ]},
        description: "The settings as they now stand, every key included"
      )

  defp cleanup_answers do
    kind =
      Prima.Arg.new("cleanup_type", :string,
        required: true,
        enum: Enum.map(Arca.Retention.kinds(), & &1.key())
      )

    dry_run = Prima.Arg.new("dry_run", :boolean, required: true)
    count = fn name -> Prima.Arg.new(name, :integer, required: true) end

    [
      Prima.Arg.new("deleted", {:record, [action_echo("cleanup"), kind, count.("deleted")]},
        description: "With dry_run false, for a kind that deletes: how many records went"
      ),
      Prima.Arg.new(
        "would_delete",
        {:record, [action_echo("cleanup"), kind, dry_run, count.("would_delete")]},
        description: "With dry_run true, for a kind that deletes: how many records would go"
      ),
      Prima.Arg.new("archived", {:record, [action_echo("cleanup"), kind, count.("archived")]},
        description: "With dry_run false, for archive_days: how many threads were archived"
      ),
      Prima.Arg.new(
        "would_archive",
        {:record, [action_echo("cleanup"), kind, dry_run, count.("would_archive")]},
        description: "With dry_run true, for archive_days: how many threads would be archived"
      )
    ]
  end

  # The handler's echo of the action called: each operation answers its
  # own name.
  defp action_echo(action), do: Prima.Arg.new("action", :string, required: true, enum: [action])

  defp settings_field,
    do:
      Prima.Arg.new(
        "settings",
        {:record,
         Enum.map(Arca.Retention.kinds(), fn kind ->
           Prima.Arg.new(kind.key(), :integer,
             required: true,
             description: setting_description(kind)
           )
         end)},
        required: true
      )

  # The wire description of one retention setting, from its unit — no
  # per-kind prose to keep in step with the roster.
  defp setting_description(kind) do
    case kind.unit() do
      :keep -> "Newest records kept per athanor"
      :days -> "Days of records kept per athanor"
      :archive_days -> "Days with no activity before a thread is archived; 0 archives none"
    end
  end

  # ============================================================================
  # Handlers
  # ============================================================================

  # Every tool runs bound to the caller's CYFR, whose rows and storage it
  # reads.
  @impl true
  def handle(tool, %Prima.Actor{} = actor, args),
    do: Arca.Instance.bind(actor.instance, fn -> handled(tool, actor, args) end)

  defp handled("record", %Prima.Actor{} = actor, %{"action" => "get", "id" => id}) do
    with :ok <- tenant_ok(actor) do
      case Arca.Execution.get_tenant(actor, id) do
        nil ->
          {:error, {:not_found, "Execution", id}}

        # get_tenant is db-rescued and answers a tuple on an outage;
        # binding it as the row sends a 2-tuple into execution_to_map/1,
        # whose `is_struct or is_map` guard raises — so `get` answered
        # "the tool crashed" where `list` answers the storage refusal.
        {:error, :database_error} ->
          {:error, {:unavailable, "Storage"}}

        record ->
          # get_tenant already scoped to the athanor, the caller's own, so
          # the record is theirs to read.
          {:ok, execution_to_map(record)}
      end
    end
  end

  defp handled("record", %Prima.Actor{}, %{"action" => "get"}) do
    {:error, {:invalid_argument, "Missing required argument: id"}}
  end

  # A retained payload: the bytes an execution was given or answered,
  # for the person of the athanor that ran it — or, in-chain, for the
  # execution itself: the host-stamped lineage must name it as the
  # caller and the stamped attempt must be its current one.
  defp handled("record", %Prima.Actor{} = actor, %{"action" => "payload", "id" => id} = args) do
    kind = Map.get(args, "kind", "result")

    with :ok <- tenant_ok(actor),
         :ok <- storage_gate(actor),
         true <-
           kind in ["input", "result"] ||
             {:error, {:invalid_argument, "kind must be input or result"}},
         {:ok, attempt} <- payload_attempt(actor, id, args) do
      case Arca.ExecutionPayloads.get(actor, id, kind, attempt: attempt) do
        {:ok, row, bytes} ->
          {:ok,
           %{
             execution_id: id,
             kind: kind,
             digest: row.digest,
             bytes: row.bytes,
             retention_class: row.retention_class,
             content: Base.encode64(bytes),
             mimeType: Prima.MediaType.binary()
           }}

        {:error, :not_found} ->
          {:error, {:not_found, "Payload", "#{id}/#{kind}"}}

        {:error, :payload_corrupt} ->
          {:error, {:corrupt, {:digest, "Payload #{id}/#{kind}"}}}

        {:error, :database_error} ->
          {:error, {:unavailable, "Storage"}}

        {:error, _} = err ->
          err
      end
    end
  end

  defp handled("record", %Prima.Actor{}, %{"action" => "payload"}) do
    {:error, {:invalid_argument, "Missing required argument: id"}}
  end

  defp handled("record", %Prima.Actor{} = actor, %{"action" => "list"} = args) do
    with :ok <- tenant_ok(actor) do
      opts =
        [limit: min(args["limit"] || 20, 1000)]
        # user_id is an optional attribution filter; default
        # is athanor-wide (the athanor is the access boundary).
        |> maybe_put(:user_id, args["user_id"])
        |> maybe_put(:status, args["status"])
        |> maybe_put(:parent_execution_id, args["parent_execution_id"])

      # `list/2` answers a tuple on an outage; mapping over it raised a
      # 500 where the sibling log arms answer the storage refusal.
      case Arca.Execution.list(actor, opts) do
        {:error, :database_error} -> {:error, {:unavailable, "Storage"}}
        records -> {:ok, %{executions: Enum.map(records, &execution_to_map/1)}}
      end
    end
  end

  defp handled("record", %Prima.Actor{}, _args) do
    {:error, Prima.Provider.invalid_action("record", action_enum("record"))}
  end

  # ============================================================================
  # Retention Tool
  # ============================================================================

  defp handled("retention", %Prima.Actor{} = actor, %{"action" => "get"}) do
    with :ok <- athanor_ok(actor) do
      case Arca.Retention.get_settings(actor) do
        {:ok, settings} -> {:ok, %{action: "get", settings: settings}}
        {:error, reason} -> {:error, settings_refusal(reason)}
      end
    end
  end

  defp handled("retention", %Prima.Actor{} = actor, %{"action" => "set", "settings" => settings})
       when is_map(settings) do
    with :ok <- athanor_ok(actor) do
      case Arca.Retention.set_settings(actor, settings) do
        {:ok, merged} ->
          {:ok, %{action: "set", updated: true, settings: merged}}

        {:error, {:unknown_setting, key}} ->
          {:error, {:invalid_argument, "Unknown retention setting: #{key}"}}

        {:error, {:invalid_setting, key}} ->
          {:error,
           {:invalid_argument, "Invalid value for retention setting #{key} — #{wanted(key)}"}}

        {:error, reason} ->
          {:error, settings_refusal(reason)}
      end
    end
  end

  defp handled("retention", %Prima.Actor{}, %{"action" => "set"}) do
    {:error, {:invalid_argument, "Missing required parameter: settings (must be a JSON object)"}}
  end

  defp handled(
         "retention",
         %Prima.Actor{} = actor,
         %{"action" => "cleanup", "cleanup_type" => cleanup_type, "dry_run" => dry_run}
       )
       when is_binary(cleanup_type) and is_boolean(dry_run) do
    with :ok <- athanor_ok(actor) do
      {done, would} = cleanup_words(cleanup_type)

      case Arca.Retention.cleanup(actor, cleanup_type, dry_run: dry_run) do
        {:ok, count} when dry_run ->
          {:ok,
           Map.put(%{action: "cleanup", cleanup_type: cleanup_type, dry_run: true}, would, count)}

        {:ok, count} ->
          {:ok, Map.put(%{action: "cleanup", cleanup_type: cleanup_type}, done, count)}

        {:error, {:unknown_kind, _}} ->
          {:error, {:invalid_argument, "Unknown cleanup_type: #{cleanup_type}"}}

        {:error, :corrupt} ->
          {:error, {:corrupt, {:settings, :retention}}}

        {:error, reason} ->
          Logger.error("[Arca.Providers.Records] Retention cleanup failed: #{inspect(reason)}")
          {:error, {:unavailable, "Retention cleanup"}}
      end
    end
  end

  defp handled("retention", %Prima.Actor{}, %{"action" => "cleanup"}) do
    {:error,
     {:invalid_argument, "Missing required parameters: cleanup_type and dry_run (true or false)"}}
  end

  defp handled("retention", %Prima.Actor{}, _args) do
    {:error, Prima.Provider.invalid_action("retention", action_enum("retention"))}
  end

  defp handled(tool, %Prima.Actor{}, _args), do: {:error, {:not_found, "tool", tool}}

  # What a cleanup of a kind did, and on a dry run would do, and what a
  # setting of it takes: a kind of unit `:archive_days` archives, and its
  # zero archives nothing; every other deletes, and takes a positive
  # integer.
  defp cleanup_words(key),
    do: if(archives?(key), do: {:archived, :would_archive}, else: {:deleted, :would_delete})

  defp wanted(key),
    do:
      if(archives?(key),
        do: "use 0 to archive nothing or a positive whole number of days",
        else: "use a positive integer"
      )

  defp archives?(key) do
    case Arca.Retention.kind(key) do
      nil -> false
      kind -> kind.unit() == :archive_days
    end
  end

  # A settings refusal as the wire renders it.
  defp settings_refusal(:corrupt), do: {:corrupt, {:settings, :retention}}
  defp settings_refusal(:no_athanor), do: :missing_tenant

  defp settings_refusal(reason) do
    Logger.error("[Arca.Providers.Records] Retention settings unavailable: #{inspect(reason)}")
    {:unavailable, "Retention settings"}
  end

  # ============================================================================
  # The files resource
  # ============================================================================

  @doc """
  Read an `arca://files/{path}` resource as `%{content: base64, mimeType:}`
  for `actor`, within `allowed_roots` — the roots the admitted caller may
  read, intersected here with `Arca.Storage.tenant_roots/0`.

  An actor with no athanor refuses as `:missing_tenant` before any blob is
  touched; a path that is empty, unsafe or outside the roots refuses as a
  typed argument error; a URI naming anything but `arca://files/` is an
  unknown resource.
  """
  @spec read(Prima.Actor.t(), String.t(), [String.t()]) ::
          {:ok, %{content: String.t(), mimeType: String.t()}} | {:error, term()}
  def read(%Prima.Actor{} = actor, uri, allowed_roots)
      when is_binary(uri) and is_list(allowed_roots) do
    roots = Enum.filter(allowed_roots, &(&1 in Arca.Storage.tenant_roots()))

    with :ok <- storage_gate(actor),
         {:ok, path} <- files_path(uri),
         segments = String.split(path, "/", trim: true),
         :ok <- validate_segments(segments),
         :ok <- within(roots, segments) do
      case Arca.get(actor, segments) do
        {:ok, content} ->
          {:ok, %{content: Base.encode64(content), mimeType: Prima.MediaType.binary()}}

        {:error, :not_found} ->
          {:error, {:not_found, "File", path}}

        {:error, :forbidden} ->
          {:error, {:invalid_argument, "Forbidden path: #{path}"}}

        {:error, reason} ->
          Logger.error("[Arca.Providers.Records] Failed to read: #{inspect(reason)}")
          {:error, {:unavailable, "Storage"}}
      end
    end
  end

  defp files_path("arca://files/" <> path), do: {:ok, path}

  defp files_path(uri),
    do: {:error, {:invalid_argument, "Unknown resource URI: #{uri}"}}

  defp within(_roots, []), do: {:error, {:invalid_argument, "Forbidden path: /"}}

  defp within(roots, [root | _]) do
    if root in roots,
      do: :ok,
      else: {:error, {:invalid_argument, "Forbidden path: #{root}"}}
  end

  defp validate_segments(segments) do
    case Prima.PathSafety.validate_segments(segments) do
      :ok -> :ok
      {:error, {_reason, message}} -> {:error, {:invalid_argument, "Invalid path: #{message}"}}
    end
  end

  # ============================================================================
  # Tenancy
  # ============================================================================

  # The stores below are tenant-scoped: an actor with no athanor is refused
  # before it can reach any athanor's rows. A `:platform` scope actor reads
  # across athanors and needs none.
  defp tenant_ok(%Prima.Actor{scope: :platform}), do: :ok
  defp tenant_ok(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: :ok
  defp tenant_ok(%Prima.Actor{}), do: {:error, :missing_tenant}

  # Retention settings belong to one athanor, so every actor without one —
  # a `:platform` scope actor included — is refused before they are read.
  defp athanor_ok(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: :ok
  defp athanor_ok(%Prima.Actor{}), do: {:error, :missing_tenant}

  # Blob reads are tenant-relative, so even a platform actor must carry the
  # athanor whose bytes it reads.
  defp storage_gate(actor) do
    if Arca.Storage.athanor_ready?(actor),
      do: :ok,
      else: {:error, :missing_tenant}
  end

  defp payload_attempt(%Prima.Actor{plane: :guest} = actor, id, args) do
    attempt = args["attempt"]

    cond do
      args["parent_execution_id"] != id ->
        {:error,
         {:invalid_argument,
          "in-chain, record.payload answers the calling execution's own payload"}}

      not is_binary(attempt) ->
        {:error, {:invalid_argument, "in-chain, record.payload needs the caller's attempt"}}

      true ->
        case Arca.Execution.get_tenant(actor, id) do
          %{current_attempt: ^attempt} ->
            {:ok, attempt}

          %{} ->
            {:error, {:invalid_argument, "the attempt is no longer the execution's current one"}}

          nil ->
            {:error, {:not_found, "Execution", id}}

          {:error, _} ->
            {:error, {:unavailable, "Storage"}}
        end
    end
  end

  defp payload_attempt(_actor, _id, args) do
    case args["attempt"] do
      attempt when is_binary(attempt) and attempt != "" -> {:ok, attempt}
      nil -> {:ok, nil}
      _ -> {:error, {:invalid_argument, "attempt must be a string"}}
    end
  end

  # ============================================================================
  # Internal
  # ============================================================================

  @doc false
  # An execution as the wire carries it. The call log's correlation
  # (`Sanctum.Providers.CallLog`) renders a request's executions through it.
  @spec execution_to_map(map()) :: map()
  def execution_to_map(exec) when is_struct(exec) or is_map(exec) do
    %{
      id: Map.get(exec, :id),
      request_id: Map.get(exec, :request_id),
      reference: Map.get(exec, :reference),
      input_hash: Map.get(exec, :input_hash),
      user_id: Map.get(exec, :user_id),
      function: Map.get(exec, :function),
      reference_digest: Map.get(exec, :reference_digest),
      started_at: format_datetime(Map.get(exec, :started_at)),
      completed_at: format_datetime(Map.get(exec, :completed_at)),
      duration_ms: Map.get(exec, :duration_ms),
      status: Map.get(exec, :status),
      error_message: Map.get(exec, :error_message),
      input: decode_json(Map.get(exec, :input), "input"),
      output: decode_json(Map.get(exec, :output), "output"),
      host_policy: decode_json(Map.get(exec, :host_policy), "host_policy"),
      parent_execution_id: Map.get(exec, :parent_execution_id)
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
          "[Arca.Providers.Records] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end

  defp action_enum(tool) do
    [tool_def] = for t <- tools(), t.name == tool, do: t
    get_in(tool_def, [:input_schema, "properties", "action", "enum"])
  end
end
