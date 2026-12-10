# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.CanvasWriteTest do
  @moduledoc """
  Aqua writes a canvas itself, through `canvas.write`. A scripted turn's
  call runs as the model made it: the new version is laid whole, the card
  pieces among its files, registered and allocated, while the turn opens
  no stream and the request log holds each file as its size and digest.
  What the canvas reads of a card's params and the acts it sends are
  written in its block, and inspecting the version answers a manifest
  that holds them. A React
  canvas is built by `Cyfr.Test.ScriptedBuilder`, and its version holds
  the pieces too.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Aqua.Tape
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Test.{ScriptedBuilder, ScriptedWorker}
  alias Sanctum.Consent.Bootstrap

  @model "r:local.openai"
  @canvas "runs-board"
  @files %{
    "index.html" =>
      ~S|<!DOCTYPE html><html><head><link rel="stylesheet" href="style.css"></head><body><ul id="runs"></ul><script src="app.js"></script></body></html>|,
    "app.js" =>
      ~S|cyfr.stream("runs.changes", null, () => {}).catch(() => {}).finally(() => cyfr.ready()) // CANVAS_FILE_MARKER|,
    "style.css" => "body { margin: 0 }"
  }
  @data ["cards.changes", "runs.changes", "schedules.changes"]
  @acts ["answer.words", "dismiss"]
  @feeds ["btc"]
  @params %{
    "type" => "object",
    "fields" => %{
      "reading" => %{"type" => "number"},
      "unit" => %{
        "type" => "enum",
        "values" => ["c", "f"],
        "labels" => %{"c" => "Degrees Celsius", "f" => "Degrees Fahrenheit"}
      }
    }
  }

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "canvas_write_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, cyfr: :locus_runtime_workers]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, test_path})
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    # The loops' work stops before the paths it runs under are restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Sanctum.TestContext.local(:prism)
    # A turn's model call is a root of its own, admitted only in a filled
    # athanor.
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    {:ok, _} = Bootstrap.run(ctx)
    # The brain's key is bound, which its runner's requests carry.
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {:ok, ctx: ctx, thread: thread}
  end

  test "the write runs as the model made it: the version laid whole with the card pieces " <>
         "and the params it reads, registered and allocated, no stream opened and each file " <>
         "logged as its size and digest",
       %{ctx: ctx, thread: thread} do
    turn = asked!(ctx, thread, write_args("vanilla", @files))
    assert %{dispatch_state: "closed", outcome: "ok"} = canvas_step(ctx, turn)

    # The version directory, whole: the files, the card pieces and the
    # manifest.
    actor = Sanctum.Context.actor(ctx)
    {manifest, files} = Map.pop!(version_files!(ctx), "cyfr-manifest.json")
    pieces = Compendium.Scaffold.template_files(@canvas, "vanilla")
    assert Map.keys(pieces) == ["cards.js"]
    assert files == Map.merge(@files, pieces)

    assert %{"entry" => "index.html", "canvas" => block} = Jason.decode!(manifest)["tincture"]
    assert block == %{"data" => @data, "feeds" => @feeds, "params" => @params, "acts" => @acts}

    # Inspected pinned to that version, its manifest holds the block's
    # params and acts, which whoever writes a card for it reads there.
    assert {:ok, %{"manifest" => %{"tincture" => %{"canvas" => inspected}}}} =
             Compendium.Providers.Entry.handle(ctx, %{
               "action" => "inspect",
               "reference" => "t:local.#{@canvas}:0.1.0"
             })

    assert Map.take(inspected, ["data", "params", "acts"]) ==
             %{"data" => @data, "params" => @params, "acts" => @acts}

    # Registered as a canvas, and allocated in its versions document; a
    # browser activates it, the turn does not.
    assert {:ok, %{"release_digest" => "sha256:" <> _}} =
             Compendium.inspect_entry(ctx, "t:local.#{@canvas}:0.1.0")

    assert {:ok, %{document: %{allocated: "0.1.0", working: nil}, revision: 1}} =
             Compendium.canvas_versions(ctx, "t:local.#{@canvas}")

    # The result the model read back is the version, never a value.
    [result] =
      for %{kind: "tool_result", content: content} <- Threads.messages(actor, thread.id),
          do: content

    assert result =~ "t:local.#{@canvas}:0.1.0"

    # No stream was opened by anything the turn ran, and the request log
    # holds each file as its size and digest, never its text.
    logs =
      Arca.Repo.all(from(l in Arca.Schemas.McpLog, where: l.athanor_id == ^ctx.athanor_id))

    refute Enum.any?(logs, &(&1.method == "streams/open"))
    assert [write] = Enum.filter(logs, &({&1.tool, &1.action} == {"canvas", "write"}))
    refute write.input =~ "CANVAS_FILE_MARKER"

    assert Jason.decode!(write.input)["files"] ==
             Map.new(@files, fn {path, text} -> {path, measured(text)} end)
  end

  test "a React canvas the model writes is built with the card pieces among its sources, " <>
         "and its version holds them",
       %{ctx: ctx, thread: thread} do
    ScriptedBuilder.start!()

    files = %{
      "index.html" =>
        ~S|<html><body><div id="root"></div><script type="module" src="/src/main.tsx"></script></body></html>|,
      "src/main.tsx" => "document.getElementById(\"root\")!.textContent = \"runs\";\n"
    }

    built = %{
      "index.html" =>
        ~S|<!DOCTYPE html><html><head><script type="module" src="./assets/index-a1.js"></script></head><body><div id="root"></div></body></html>|,
      "assets/index-a1.js" => "console.log(1)",
      "third-party-notices.json" => "[]"
    }

    ScriptedBuilder.script([
      {:stream,
       [
         {:result,
          %{language: :javascript, target_type: :tincture, outputs: built, diagnostics: []}}
       ]}
    ])

    turn = asked!(ctx, thread, write_args("react", files))
    assert %{dispatch_state: "closed", outcome: "ok"} = canvas_step(ctx, turn)

    template = Compendium.Scaffold.template_files(@canvas, "react")
    assert [request] = ScriptedBuilder.requests()
    assert request.sources == Map.merge(files, template)

    {_manifest, version} = Map.pop!(version_files!(ctx), "cyfr-manifest.json")
    assert %{"src/cards.js" => pieces} = template
    assert pieces =~ "export function drawCard("
    assert version["src/cards.js"] == pieces

    assert version ==
             files
             |> Map.merge(template)
             |> Map.merge(Map.new(built, fn {path, bytes} -> {"dist/" <> path, bytes} end))
  end

  defp write_args(template, files) do
    %{
      "action" => "write",
      "name" => @canvas,
      "template" => template,
      "files" => files,
      "data" => @data,
      "feeds" => @feeds,
      "params" => @params,
      "acts" => @acts
    }
  end

  # The written version's files, by relative path.
  defp version_files!(ctx) do
    dir = Compendium.EntryPath.version_dir("t", "local", @canvas, "0.1.0")
    {:ok, pairs} = Arca.read_subtree(Sanctum.Context.actor(ctx), dir)
    Map.new(pairs, fn {segments, bytes} -> {Enum.join(segments, "/"), bytes} end)
  end

  # The turn that asks to write the canvas with `args`, run to its end.
  defp asked!(ctx, thread, args) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{
          author: ctx.user_id,
          sent_by: "person",
          content: "@aqua make me a canvas of my runs"
        },
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         %{
           "content" => [
             %{"type" => "tool_call", "id" => "c1", "name" => "canvas", "arguments" => args}
           ],
           "stop_reason" => "tool_call",
           "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
         },
         %{
           "content" => [%{"type" => "text", "text" => "Your canvas is written."}],
           "stop_reason" => "end_turn",
           "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
         }
       ]}
    )

    assert :completed =
             Task.await(Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end), 60_000)

    turn
  end

  defp canvas_step(ctx, turn) do
    {:ok, steps} = Tape.steps(ctx, turn)
    [step] = for %{kind: "tool", tool: "canvas", action: "write"} = step <- steps, do: step
    step
  end

  defp measured(bytes) do
    %{
      "size" => byte_size(bytes),
      "digest" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }
  end
end
