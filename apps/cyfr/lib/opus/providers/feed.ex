# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Providers.Feed do
  @moduledoc """
  The `feed` tool and the two streams a canvas reads.

    * `bind` binds one reagent's function, its fixed arguments, an
      interval and labelled actions as a feed of the caller's athanor
      (`Opus.Feeds.bind/2`). The function's declared result shape is
      the shape of its result, and the binding copies it. It is external
      in kind, so the assistant always asks before it binds one.
    * `list` answers the athanor's live feeds: binding ids, names, labels,
      references, functions, intervals, result shapes, actions and the
      revision and time of the last accepted result. Never the arguments
      or a result's value.
    * `remove` removes a feed by its binding id (`Opus.Feeds.remove/2`).
    * `press` presses one of a feed's actions by its binding id, with
      the picked value when the action names a pick
      (`Opus.Feeds.press/4`). It is external only: the person runs it
      from the command line or the API, and a canvas's code has no verb
      that binds, changes, refreshes or presses a feed.

  `bind`, `list` and `remove` answer the athanor's own binding records,
  never a feed's arguments or a result's value.

  The streams (`streams/0`) are canvas-readable, each declaring a shape
  and carrying the delivery contract (`Compendium.Canvas.catalog/1`):

    * `feed.results` rides the athanor's one feeds topic, and its subject
      is a feed's name, which filters the payloads delivered (`filter:
      "feed"`) rather than naming a topic. Its refresh is the feed's last
      accepted envelope (`Opus.Feeds.latest/2`). An item is a binding,
      its revision the binding's result sequence and its `at` when that
      result was accepted.
    * `runs.changes` rides the athanor's executions topic, and takes no
      subject. An item is a run: its reference and the function it calls,
      none for a run of no reagent's function. Its refresh is the athanor's newest runs (`recent_runs/2`).
      An item is a run, which never leaves.
  """

  @behaviour Prima.Provider

  alias Opus.Feeds
  alias Prima.Canvas.Shape
  alias Sanctum.Context

  # The newest runs a `runs.changes` subscriber is handed first.
  @recent_runs 20

  # A day: the longest a grant on either stream lives.
  @deadline_bound 86_400

  # Fifteen minutes: how long a picture of either stream stands before it
  # is read again. Each change is announced, so a read only mends one the
  # bus lost.
  @stale_after 900

  @impl true
  def service, do: "opus"

  @impl true
  def tools, do: [definition()]

  defp definition do
    alias Prima.{Arg, Operation}

    binding =
      Arg.new("binding", :string,
        required: true,
        description: "remove, press: the feed's binding id, as bind and list answer it"
      )

    Operation.tool(
      [
        Operation.new(
          "feed",
          "bind",
          "Bind a feed",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "bind: the feed's name, unique among the athanor's live feeds; a canvas reads " <>
                  "the feed by it"
            ),
            Arg.new("label", :string, required: true, description: "bind: the feed's label"),
            Arg.new("reference", :string,
              required: true,
              description:
                "bind: the reagent, versionless (e.g. 'r:local.http'); its installed version is pinned"
            ),
            Arg.new("function", :string,
              required: true,
              description:
                "bind: the function the feed calls, by its canonical name (e.g. 'api#forecast'), " <>
                  "one the reagent's manifest declares a result shape for: the shape of its result"
            ),
            Arg.new("args", :json,
              required: true,
              description: "bind: the function's fixed arguments, a JSON object"
            ),
            Arg.new("interval_minutes", :integer,
              required: true,
              description:
                "bind: how often the feed runs, in minutes: " <>
                  Enum.map_join(Prima.Feed.intervals(), ", ", &Integer.to_string/1)
            ),
            Arg.new("actions", :json,
              required: true,
              description:
                "bind: up to #{Prima.Feed.Binding.max_actions()} labelled actions the person " <>
                  "may press, [{name, label, kind}]: a refresh reruns the feed; a run " <>
                  "calls its own function with its own args and publishes nothing, and may name " <>
                  "in pick the one argument of its function, absent from its args, that a " <>
                  "press's picked value fills"
            )
          ],
          answers: [bound_answer()],
          kind: :external,
          planes: [:external, :in_chain],
          permission: :execute
        ),
        Operation.new(
          "feed",
          "list",
          "List feeds",
          [],
          answers: [feeds_answer()],
          kind: :read,
          planes: [:external, :in_chain]
        ),
        Operation.new(
          "feed",
          "remove",
          "Remove a feed",
          [binding],
          answers: [removed_answer()],
          kind: :write,
          planes: [:external, :in_chain],
          permission: :execute,
          describe: {Feeds, :described_remove},
          destroys: "binding",
          words: %{
            title: "Remove the feed",
            sentence: "It stops running, and no result of it arrives again.",
            labels: %{"feed" => "Feed", "binding" => "Binding"}
          }
        ),
        Operation.new(
          "feed",
          "press",
          "Press a feed's action",
          [
            binding,
            Arg.new("action_name", :string,
              required: true,
              description: "press: the name of one of the feed's actions"
            ),
            Arg.new("pick", :string,
              description:
                "press: the value picked, which fills the argument the action's pick names; " <>
                  "given exactly when the action names a pick"
            )
          ],
          answers: pressed_answers(),
          kind: :execute,
          planes: [:external],
          permission: :execute
        )
      ],
      description:
        "Your athanor's feeds: one reagent's function run on an interval, whose result a " <>
          "canvas reads by the feed's name. Bind, list and remove feeds, or press a feed's " <>
          "declared action.",
      title: "Feed"
    )
  end

  # What each action answers (`Prima.Operation`'s `answers`), as
  # `Opus.Feeds` and `listed/1` build it.
  defp action_answer do
    Prima.Arg.new(
      nil,
      {:record,
       [
         Prima.Arg.new("name", :string, required: true),
         Prima.Arg.new("label", :string, required: true),
         # Prima.Feed.Action's kinds, held there and read by no function.
         Prima.Arg.new("kind", :string, required: true)
       ]}
    )
  end

  defp bound_answer do
    alias Prima.Arg

    Arg.new(
      "feed",
      {:record,
       [
         Arg.new("binding", :string, required: true),
         Arg.new("feed", :string, required: true),
         Arg.new("label", :string, required: true),
         Arg.new("interval_minutes", :integer, required: true),
         Arg.new("actions", {:array, action_answer()}, required: true)
       ]},
      description: "The feed bound"
    )
  end

  defp feeds_answer do
    alias Prima.Arg

    feed =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("binding", :string, required: true),
           Arg.new("feed", :string, required: true),
           Arg.new("label", :string, required: true),
           Arg.new("reference", :string, required: true),
           Arg.new("function", :string, required: true),
           Arg.new("interval_minutes", :integer, required: true),
           Arg.new("result_shape", :json,
             required: true,
             description: "The shape of the function's result, as its manifest declares it"
           ),
           Arg.new("actions", {:array, action_answer()}, required: true),
           Arg.new("revision", :integer,
             required: true,
             description: "The latest accepted result's number, 0 before the first"
           ),
           Arg.new("at", :string,
             required: true,
             nullable: true,
             description: "When the latest result was accepted"
           )
         ]}
      )

    Arg.new("feeds", {:record, [Arg.new("feeds", {:array, feed}, required: true)]},
      description: "The athanor's live feeds"
    )
  end

  defp removed_answer do
    alias Prima.Arg

    Arg.new(
      "receipt",
      {:record,
       [
         Arg.new("removed", :boolean, required: true, example: true),
         Arg.new("binding", :string, required: true),
         Arg.new("feed", :string, required: true)
       ]},
      description: "The feed removed"
    )
  end

  defp pressed_answers do
    alias Prima.Arg

    [
      Arg.new(
        "refresh",
        {:record,
         [
           Arg.new("binding", :string, required: true),
           Arg.new("action", :string, required: true),
           Arg.new("revision", :integer,
             required: true,
             description: "The result accepted, by its number"
           )
         ]},
        description: "A refresh action: the result it accepted"
      ),
      Arg.new(
        "run",
        {:record,
         [
           Arg.new("binding", :string, required: true),
           Arg.new("action", :string, required: true),
           Arg.new("execution_id", :string, required: true),
           # A run answers once it completed; any other end is its refusal.
           Arg.new("status", :string, required: true, enum: ["completed"])
         ]},
        description: "A run action: the execution it made, never its output"
      )
    ]
  end

  @impl true
  def handle("feed", %Context{} = ctx, %{"action" => "bind"} = args),
    do: Feeds.bind(ctx, args)

  def handle("feed", %Context{} = ctx, %{"action" => "list"}) do
    case Feeds.list(ctx) do
      {:ok, feeds} -> {:ok, %{feeds: Enum.map(feeds, &listed/1)}}
      {:error, :database_error} -> {:error, {:unavailable, "Feeds"}}
      {:error, reason} -> {:error, reason}
    end
  end

  def handle("feed", %Context{} = ctx, %{"action" => "remove", "binding" => binding}),
    do: Feeds.remove(ctx, binding)

  def handle(
        "feed",
        %Context{} = ctx,
        %{"action" => "press", "binding" => binding, "action_name" => action} = args
      ),
      do: Feeds.press(ctx, binding, action, Map.get(args, "pick"))

  @doc """
  The streams a canvas reads: `feed.results` and `runs.changes`, each with
  its shape and refresh (the moduledoc's).
  """
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "feed.results",
        topic: :feeds,
        projection: ["binding", "feed", "revision", "at", "result", "label", "actions"],
        subject: ~S"\A[a-z0-9][a-z0-9-]{0,47}\z",
        deadline_bound: @deadline_bound,
        shape: feed_results_shape(),
        reads:
          "reads the feed named here: its label, its latest results and the actions it offers",
        refresh: {Feeds, :latest},
        filter: "feed",
        key: "binding",
        stale_after: @stale_after
      },
      %Prima.Provider.Stream{
        name: "runs.changes",
        topic: :executions,
        projection: [
          "kind",
          "execution_id",
          "parent_execution_id",
          "reference",
          "function",
          "duration_ms",
          "started_at",
          "ended_at",
          "error",
          "origin",
          "retryable",
          "answered" | Prima.Provider.Stream.delivery_fields()
        ],
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(runs_changes_shape()),
        reads:
          "reads your runs: what ran, how it started, when, for how long, and whether and why " <>
            "it failed",
        refresh: {__MODULE__, :recent_runs},
        key: "execution_id",
        stale_after: @stale_after
      }
    ]
  end

  @doc """
  The refresh of `runs.changes`: the caller's athanor's #{@recent_runs}
  newest runs, read as the runs page reads them (`Opus.Record.list/2`,
  scoped to the athanor); a turn of Aqua's is no run, and each run it
  started is one, which names its turn (`turn_id`). Oldest first, each as the
  change it last made, built as the live payload is
  (`Cyfr.Bus.Execution`): its error is the
  stored sentence under the class its record keeps it with
  (`Opus.Record.fail/3`), read as its cause as a live failure's is, a
  cancel's as `cancelled`, and the sentence itself is never handed on; its
  `started_at` and `ended_at` are the record's, and so are who started it
  (`origin`) and whether retry's rule runs it again (`retryable`,
  `Opus.Record.retryable?/1`), and the case a completed run's answer held
  (`answered`, `Opus.Record.answered/1`). A running run reads as `started`.
  The subject is none.
  """
  @spec recent_runs(Context.t(), nil) :: {:ok, [Cyfr.Bus.Execution.t()]} | {:error, term()}
  def recent_runs(%Context{athanor_id: athanor_id} = ctx, _subject)
      when is_binary(athanor_id) and athanor_id != "" do
    actor = Context.actor(ctx)

    with {:ok, records} <- Opus.Record.list(ctx, limit: @recent_runs) do
      {:ok, records |> Enum.map(&run_change(actor, &1)) |> Enum.reverse()}
    end
  end

  def recent_runs(%Context{}, _subject), do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------

  # A feed as `list` answers it: never its arguments, an action's
  # arguments or a result's value.
  defp listed(%{binding_id: id, binding: binding} = feed) do
    %{
      binding: id,
      feed: binding.name,
      label: binding.label,
      reference: binding.reference,
      function: binding.function,
      interval_minutes: binding.interval_minutes,
      result_shape: binding.result_shape,
      actions:
        Enum.map(binding.actions, fn action ->
          %{name: action.name, label: action.label, kind: Atom.to_string(action.kind)}
        end),
      revision: feed.feed_result_seq,
      at: feed.feed_result_at && DateTime.to_iso8601(feed.feed_result_at)
    }
  end

  # The executions topic's payload of a record: the live failure's error
  # is the sentence and class the record stores, so the same constructor
  # reads both as their cause.
  defp run_change(actor, %Opus.Record{status: status} = record) do
    Cyfr.Bus.Execution.new(actor, change_kind(status),
      execution_id: record.id,
      parent_execution_id: record.parent_execution_id,
      reference: record.reference,
      function: record.function,
      duration_ms: record.duration_ms,
      started_at: record.started_at,
      ended_at: record.completed_at,
      error: run_error(record),
      origin: Opus.Record.origin(record),
      retryable: Opus.Record.retryable?(record),
      answered: answered(record)
    )
  end

  # A cancel's live payload carries the cancel as its error
  # (`Opus.Telemetry.execute_cancelled/2`), and its row keeps no sentence.
  defp run_error(%Opus.Record{status: :cancelled}),
    do: Cyfr.Bus.Execution.error("cancelled", :cancelled)

  defp run_error(%Opus.Record{error: error, error_class: class}),
    do: Cyfr.Bus.Execution.error(error, class)

  # The case a completed run's answer held, as `execution.list` says it.
  defp answered(record) do
    case Opus.Record.answered(record) do
      nil -> nil
      answer -> Atom.to_string(answer)
    end
  end

  defp change_kind(:running), do: :started
  defp change_kind(status) when status in [:completed, :failed, :cancelled], do: status

  defp feed_results_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "binding" => %{"type" => "string", "max" => 64},
        "feed" => %{"type" => "string", "max" => 48},
        "revision" => %{"type" => "integer"},
        "at" => %{"type" => "time"},
        "result" => %{"type" => "json"},
        "label" => %{"type" => "string", "max" => 80},
        "actions" => %{
          "type" => "list",
          "max" => 8,
          "of" => %{
            "type" => "object",
            "fields" => %{
              "name" => %{"type" => "string", "max" => 48},
              "label" => %{"type" => "string", "max" => 40}
            },
            "required" => ["name", "label"]
          }
        }
      },
      "required" => ["binding", "feed", "revision", "at", "result", "label", "actions"]
    })
  end

  defp runs_changes_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{"type" => "enum", "values" => ["started", "completed", "failed", "cancelled"]},
        "execution_id" => %{"type" => "string"},
        "parent_execution_id" => %{"type" => "string", "nullable" => true},
        "reference" => %{"type" => "string"},
        # A canonical function name is ASCII, so its ceiling in bytes is
        # its bound in code points.
        "function" => %{
          "type" => "string",
          "max" => Prima.TinctureWire.max_function_name_bytes(),
          "nullable" => true
        },
        "duration_ms" => %{"type" => "integer", "nullable" => true},
        "started_at" => %{"type" => "time"},
        "ended_at" => %{"type" => "time", "nullable" => true},
        "error" => %{
          "type" => "object",
          "nullable" => true,
          "fields" => %{
            "class" => %{
              "type" => "enum",
              "values" => Enum.map(Prima.Refusal.classes(), &Atom.to_string/1)
            },
            "cause" => cause_shape(Cyfr.Bus.Execution.causes())
          },
          "required" => ["class", "cause"]
        },
        "origin" => %{"type" => "enum", "values" => Prima.Origin.spellings(), "nullable" => true},
        "retryable" => %{"type" => "boolean"},
        # A completed run's answer: `err` when the reagent answered its
        # `result`'s error case, the run completed all the same; null
        # until the run completes, and for a run that failed or was
        # cancelled, which answered nothing.
        "answered" => %{"type" => "enum", "values" => ["ok", "err"], "nullable" => true}
      },
      "required" => [
        "kind",
        "execution_id",
        "parent_execution_id",
        "reference",
        "function",
        "duration_ms",
        "started_at",
        "ended_at",
        "error",
        "origin",
        "retryable",
        "answered"
      ]
    })
  end

  # A cause's enum lists every cause with its readable sentence, so the
  # catalog a canvas reads names what each one says.
  defp cause_shape(causes) do
    %{
      "type" => "enum",
      "values" => Enum.map(causes, fn {cause, _sentence} -> Atom.to_string(cause) end),
      "labels" => Map.new(causes, fn {cause, sentence} -> {Atom.to_string(cause), sentence} end)
    }
  end

  # Declared in the normalized form the stream table keeps
  # (`Prima.Provider.Stream.valid?/1`).
  defp normalized(shape) do
    {:ok, normalized} = Shape.validate(shape)
    normalized
  end
end
