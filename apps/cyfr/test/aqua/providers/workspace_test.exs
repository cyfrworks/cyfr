# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.WorkspaceTest.DyingCopy do
  @moduledoc false
  use Arca.Storage.TestDouble

  # A report's copy (`Aqua.Crew` names a report's row `msg_rpt_…`): the
  # hook the delivering process holds runs before the bytes are written,
  # and the try dies once they are, as a node that goes down
  # mid-delivery does.
  def put(actor, path, content) do
    if Enum.any?(path, &String.starts_with?(&1, "msg_rpt_")) do
      if hook = Process.get(:before_report_copy), do: hook.()
      :ok = Arca.Adapters.Local.put(actor, path, content)
      raise "the node went down mid-delivery"
    else
      Arca.Adapters.Local.put(actor, path, content)
    end
  end
end

defmodule Aqua.Providers.WorkspaceTest.LostDatabase do
  @moduledoc false
  use Arca.Storage.TestDouble

  # A copy whose bytes say so is written, and then the database is lost,
  # as a connection dropped while an opening's transaction still runs:
  # the transaction is rolled back with the copy already on disk. The
  # path written is told to the writing process.
  def put(actor, path, content) do
    :ok = Arca.Adapters.Local.put(actor, path, content)

    if content == "the database goes once this is copied" do
      send(self(), {:copied, path})
      raise DBConnection.ConnectionError, "the database went away mid-opening"
    end

    :ok
  end
end

defmodule Aqua.Providers.WorkspaceTest do
  @moduledoc """
  Workspace threads: opened from a daily thread in one transaction with
  their pointer and the record that starts the soul's turn there, reporting
  back to the daily thread current when the report is delivered, every
  move of their state in the transaction of the write that moves it, and
  forgotten with everything other threads kept of them. The crew's
  delivery consumer is off in the suite (`:crew_delivery_enabled`), so
  each case drains by hand, as its wake and its tick do.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.{Crew, Runner, Tape}
  alias Aqua.Providers.Workspace
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"
  @chat Aqua.ModelChat.functions().chat
  @west "Etc/GMT+12"
  @east "Etc/GMT-14"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    ctx = person!()
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    Cyfr.Test.Sandbox.stop_work_on_exit()
    {:ok, %{provisioned_at: %DateTime{}}} = provisioned(ctx)
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, daily} = Arca.Test.Days.thread(actor(ctx))
    {:ok, ctx: ctx, daily: daily}
  end

  defp person! do
    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    on_exit(fn -> File.rm_rf!(tree) end)
    Process.put({__MODULE__, :athanor, ctx.athanor_id}, athanor)
    ctx
  end

  defp provisioned(ctx),
    do:
      Sanctum.Provisioning.provision(
        ctx.instance,
        Process.get({__MODULE__, :athanor, ctx.athanor_id}),
        ctx
      )

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp call(id, name, args),
    do: %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp rows(ctx, thread_id), do: Threads.messages(actor(ctx), thread_id)
  defp thread(ctx, id), do: elem(Threads.get(actor(ctx), id), 1)
  defp drain(ctx), do: Crew.drain(Instances.a(), ctx.athanor_id)

  defp records(ctx, kind) do
    {:ok, records} = Arca.Outbox.pending(actor(ctx), "crew_delivery", kind)
    records
  end

  defp await_status(ctx, turn_id, status) do
    wait_until(
      fn -> match?({:ok, %{status: ^status}}, Tape.turn(ctx, turn_id)) end,
      45_000,
      "turn #{turn_id} to be #{status}"
    )
  rescue
    error in ExUnit.AssertionError ->
      {:ok, turn} = Tape.turn(ctx, turn_id)
      flunk("#{error.message}; it is #{turn.status} (#{inspect(turn.error)})")
  end

  # A post of the person's on a thread, which opens nothing.
  defp post!(ctx, thread, text, attachments \\ []) do
    payload = if attachments == [], do: nil, else: %{"attachments" => attachments}

    {:ok, %{message: row}} =
      TurnStorage.accept_message(actor(ctx), thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text, payload: payload}
      })

    row
  end

  # The person opens a workspace thread from a post of the daily thread.
  defp open(ctx, daily, args) do
    asked = post!(ctx, daily, "please write the moon report")

    Workspace.handle(
      "workspace",
      ctx,
      Map.merge(
        %{
          "action" => "open",
          "thread" => daily.id,
          "refs" => [asked.id],
          "title" => "Moon report",
          "ask" => "write the moon report"
        },
        args
      )
    )
  end

  defp open!(ctx, daily, args \\ %{}) do
    {:ok, %{workspace: id}} = open(ctx, daily, args)
    thread(ctx, id)
  end

  # A turn of the person's in a thread, accepted and never run.
  defp turn!(ctx, thread_id, text \\ "go on") do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), thread_id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    turn
  end

  # A turn a page's call opens in a thread, on the call's own row, as the
  # runner opens one (`Aqua.Runner`), accepted and never run.
  defp page_turn!(ctx, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), thread.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "page_call",
          content: "entry.list",
          client_id: Prima.UUID7.generate_id("pgc")
        },
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    stamped!(ctx, turn)
  end

  # Under its athanor's standing, as a start stamps a turn: its end writes
  # under the stamp.
  defp stamped!(ctx, turn) do
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [athanor_generation: grant.generation]
      )

    %{turn | athanor_generation: grant.generation}
  end

  # The threads a turn has read, as its row records them.
  defp read!(turn, threads) do
    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [read_threads: Arca.ThreadStorage.threads_text(threads)]
      )
  end

  defp read_threads(ctx, turn_id) do
    {:ok, %{read_threads: read}} = Tape.turn(ctx, turn_id)
    Arca.ThreadStorage.threads_of(read)
  end

  defp stop!(ctx, turn) do
    {:ok, current} = Tape.turn(ctx, turn.id)
    {:ok, _} = Tape.finish(ctx, current, "cancelled", %{error: "stopped"})
  end

  # The turn a workspace thread's first opening still waiting opens, as
  # its delivery opens it, accepted and never run.
  defp work!(ctx, workspace) do
    [opening | _] =
      Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening" and is_nil(&1.turn_id)))

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), workspace.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    turn
  end

  # `turn` running, as the loop runs a turn before it reports: started
  # while it waits to start, as it stands otherwise.
  defp running!(ctx, turn) do
    {:ok, current} = Tape.turn(ctx, turn.id)

    case current.status do
      "accepted" ->
        {:ok, started} =
          Tape.start_turn(ctx, current, %{
            grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
            recovery_limit: 3
          })

        started

      _running_or_over ->
        current
    end
  end

  defp outcome(ctx, %Prima.OutboxRecord{} = record) do
    Arca.ConsumerReceipts.outcome(actor(ctx), "crew_delivery", Prima.OutboxRecord.source(record))
  end

  # The model calls whose grant chain starts at `chain_head`: a turn's
  # calls run under its brain's own grant.
  defp chats(chain_head) do
    Enum.filter(
      ScriptedWorker.calls(),
      &(&1.input["function"] == @chat and hd(&1.authority.chain) == chain_head)
    )
  end

  # The chat request a brain's call carried, in the interface's JSON form
  # (`Aqua.ModelChat.chat/1`).
  defp request_of(%{input: %{"function" => @chat, "args" => %{"request" => request}}}),
    do: request

  defp sent(call), do: Jason.encode!(request_of(call)["messages"])

  # A workspace thread whose turn reported done with a chart it posted,
  # the turn stopped: the `workspace_report` record waiting for its
  # delivery.
  defp charted!(ctx, daily) do
    script!([reply("Working."), reply("Here it is.")])
    workspace = open!(ctx, daily)
    turn = work!(ctx, workspace)
    chart = Prima.UUID7.generate_id("msg")
    png = %{"filename" => "chart.png", "media_type" => "image/png", "bytes" => "PNG-chart"}
    {:ok, [ref]} = Aqua.Attachments.copy(ctx, workspace.id, chart, [png])

    {:ok, _} =
      Tape.post(ctx, turn, %{
        id: chart,
        content: "",
        payload: %{"post" => true, "attachments" => [ref]}
      })

    {:ok, _} =
      Tape.report_workspace(ctx, running!(ctx, turn), "done", %{
        summary: "Charted.",
        attachments: [%{"message_id" => chart, "stored_name" => ref["stored_name"]}]
      })

    stop!(ctx, turn)
    [record] = records(ctx, "workspace_report")
    record
  end

  # `fun` under the double whose report copy dies once written: a
  # delivery try in it dies there.
  defp dying_try(fun) do
    {answer, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        Prima.Test.Env.with_app_env(:arca, :test_storage_adapter, __MODULE__.DyingCopy, fun)
      end)

    answer
  end

  # `fun` under the double that loses the database once an opening's copy
  # is written.
  defp lost_database(fun) do
    {answer, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        Prima.Test.Env.with_app_env(:arca, :test_storage_adapter, __MODULE__.LostDatabase, fun)
      end)

    answer
  end

  # The files stored under the message `id` of `thread_id`.
  defp copies(ctx, thread_id, id) do
    case Arca.list_recursive(actor(ctx), Arca.ThreadStorage.blob_root(thread_id) ++ [id]) do
      {:ok, files} -> files
      {:error, :not_found} -> []
    end
  end

  describe "opening" do
    test "the soul opens one from its daily turn: the thread, its opening and the daily thread's pointer land with one record, and the turn goes on",
         %{ctx: ctx, daily: daily} do
      script!([
        call("w1", "workspace", %{
          "action" => "open",
          "title" => "Moon report",
          "ask" => "write the moon report"
        }),
        reply("I opened a workspace thread for it."),
        reply("Working on the moon report.")
      ])

      {:ok, %{turn_id: soul, message_id: asked}} =
        Runner.send_message(ctx, daily.id, "make me a moon report", :no_chat, [])

      await_status(ctx, soul, "completed")

      [workspace] = Threads.list(actor(ctx), kind: "workspace")

      assert %{title: "Moon report", workspace_state: "open", opened_from: ^asked} = workspace

      # The soul wrote the opening: it reads as Aqua's line, never the
      # person's, and names the person as who asked.
      assert [%{kind: "opening", sent_by: "aqua", author: "aqua"} = opening] =
               rows(ctx, workspace.id)

      daily_id = daily.id

      assert %{
               "ask" => "write the moon report",
               "asked_by" => asked_by,
               "from" => %{"thread" => ^daily_id, "message" => ^asked},
               "refs" => [],
               "apart" => false,
               "title" => "Moon report"
             } = Tape.payload(opening)

      assert asked_by == ctx.user_id

      pointer = Enum.find(rows(ctx, daily.id), &(&1.kind == "pointer"))
      assert %{sent_by: "aqua", workspace_id: workspace_id} = pointer
      assert workspace_id == workspace.id

      assert [%{snapshot: %{"opening_id" => opening_id}}] = records(ctx, "workspace_open")
      assert opening_id == opening.id

      # Delivered, the soul's turn there opens on the opening itself,
      # offered every tool the soul holds: nothing narrows its work.
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      %{turn_id: turn_id} = Enum.find(rows(ctx, workspace.id), &(&1.id == opening.id))
      await_status(ctx, turn_id, "completed")

      # The turn is sent by the person who asked, whose next line goes on
      # with it.
      assert {:ok,
              %{
                message_id: ^opening_id,
                agent: "aqua",
                sent_by: "person",
                requested_by: requested_by,
                options: options
              }} = Tape.turn(ctx, turn_id)

      assert requested_by == ctx.user_id

      refute Map.has_key?(Jason.decode!(options), "tools")

      # Its first turn reads its envelope: the ask, attributed to the person.
      first =
        Enum.find(chats(@model), &(sent(&1) =~ "asked, in this workspace thread"))

      assert sent(first) =~ ~s(asked, in this workspace thread \\"Moon report\\")
      assert sent(first) =~ "write the moon report"

      # Each turn of the soul reads where it is from its prompt: the daily
      # thread's, and the workspace thread's with its title and ask.
      assert request_of(first)["system"] =~ "## Where you are"

      assert request_of(first)["system"] =~
               ~s(You are working the workspace thread "Moon report")

      assert request_of(first)["system"] =~ "> write the moon report"

      daily_call = Enum.find(chats(@model), &(sent(&1) =~ "make me a moon report"))
      assert request_of(daily_call)["system"] =~ "## Where you are"
      assert request_of(daily_call)["system"] =~ "on the person's daily thread"
      refute request_of(daily_call)["system"] =~ "working the workspace thread"

      # Once.
      assert {:ok, %{}} = drain(ctx)
      assert records(ctx, "workspace_open") == []
    end

    test "an opening whose transaction fails once its files are copied writes nothing and " <>
           "leaves none of the copies",
         %{ctx: ctx, daily: daily} do
      blob = %{
        "filename" => "moon.png",
        "media_type" => "image/png",
        "bytes" => "the database goes once this is copied"
      }

      shot = Prima.UUID7.generate_id("msg")
      {:ok, [ref]} = Aqua.Attachments.store(ctx, daily.id, shot, [blob])

      {:ok, _} =
        Tape.accept(ctx, daily.id, %{
          message: %{
            id: shot,
            author: ctx.user_id,
            sent_by: "person",
            content: "this one",
            payload: %{"attachments" => [ref]}
          }
        })

      daily_rows = rows(ctx, daily.id)

      assert {:error, {:unavailable, "Storage"}} =
               lost_database(fn ->
                 open(ctx, daily, %{
                   "attachments" => [%{"message_id" => shot, "stored_name" => ref["stored_name"]}]
                 })
               end)

      # The copy was written under the workspace thread the opening named,
      # and is gone with the transaction.
      assert_received {:copied, ["threads", workspace_id, opening_id, "0-moon.png"]}
      refute_received {:copied, _}
      refute Arca.exists?(actor(ctx), ["threads", workspace_id, opening_id, "0-moon.png"])
      assert copies(ctx, workspace_id, opening_id) == []

      # Nothing of the opening was written: no thread, no pointer (the post
      # it was asked from is the daily thread's one new row), no record,
      # and the post's own file stays.
      assert Threads.list(actor(ctx), kind: "workspace") == []
      assert {:error, :not_found} = Threads.get(actor(ctx), workspace_id)
      assert [%{kind: kind}] = rows(ctx, daily.id) -- daily_rows
      refute kind == "pointer"
      assert records(ctx, "workspace_open") == []
      assert copies(ctx, daily.id, shot) == [["threads", daily.id, shot, ref["stored_name"]]]
    end

    test "an opening from a post whose file was deleted from Files says the file is no longer " <>
           "kept, and writes nothing",
         %{ctx: ctx, daily: daily} do
      blob = %{"filename" => "moon.png", "media_type" => "image/png", "bytes" => "PNG!"}
      shot = Prima.UUID7.generate_id("msg")
      {:ok, [ref]} = Aqua.Attachments.store(ctx, daily.id, shot, [blob])

      {:ok, _} =
        Tape.accept(ctx, daily.id, %{
          message: %{
            id: shot,
            author: ctx.user_id,
            sent_by: "person",
            content: "this one",
            payload: %{"attachments" => [ref]}
          }
        })

      {:ok, _} = Arca.Files.delete(actor(ctx), "threads/#{daily.id}/#{shot}")

      assert {:error, reason} =
               open(ctx, daily, %{
                 "attachments" => [%{"message_id" => shot, "stored_name" => ref["stored_name"]}]
               })

      assert Prima.Refusal.message(reason) == "A file it carried is no longer kept"
      assert Threads.list(actor(ctx), kind: "workspace") == []
      refute Enum.any?(rows(ctx, daily.id), &(&1.kind == "pointer"))
      assert records(ctx, "workspace_open") == []
    end

    test "two openings at once make two workspace threads, each with its pointer and record",
         %{ctx: ctx, daily: daily} do
      opened =
        ["Moon report", "Sun report"]
        |> Enum.map(fn title -> Task.async(fn -> open(ctx, daily, %{"title" => title}) end) end)
        |> Enum.map(&Task.await(&1, 30_000))

      assert [{:ok, %{workspace: a}}, {:ok, %{workspace: b}}] = opened
      assert a != b

      assert Threads.list(actor(ctx), kind: "workspace") |> Enum.map(& &1.id) |> Enum.sort() ==
               Enum.sort([a, b])

      pointed = for %{kind: "pointer", workspace_id: id} <- rows(ctx, daily.id), do: id
      assert Enum.sort(pointed) == Enum.sort([a, b])

      assert records(ctx, "workspace_open") |> Enum.map(& &1.source_id) |> Enum.sort() ==
               Enum.sort([a, b])
    end

    # An opening names its scrolls as a crew request does: read by name
    # under the opener's actor, kept as read in the opening, and read after
    # the ask in the workspace thread's scroll frame. A name this athanor
    # has no scroll of opens nothing.
    test "an opening carries the scrolls it names, read after the ask; an unknown one opens nothing",
         %{ctx: ctx, daily: daily} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "skill_create",
          "name" => "mine:fern-care",
          "description" => "How the fern is kept",
          "content" => "Water it weekly."
        })

      assert {:error,
              {:invalid_argument,
               "workspace.open: this athanor has no scroll named \"mine:nowhere\""}} =
               open(ctx, daily, %{"scrolls" => ["mine:nowhere"]})

      assert Threads.list(actor(ctx), kind: "workspace") == []
      assert records(ctx, "workspace_open") == []

      script!([reply("Working on it.")])
      workspace = open!(ctx, daily, %{"scrolls" => ["mine:fern-care"]})
      [opening] = Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))

      assert %{
               "scrolls" => [
                 %{"name" => "mine:fern-care", "body" => "Water it weekly.", "files" => []}
               ]
             } =
               Tape.payload(opening)

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      %{turn_id: turn_id} = Enum.find(rows(ctx, workspace.id), &(&1.id == opening.id))
      await_status(ctx, turn_id, "completed")

      mark = Aqua.Reader.mark(Instances.a(), workspace.id)
      [first] = chats(@model)

      assert [%{"role" => "user", "content" => [%{"text" => text} | _]}] =
               request_of(first)["messages"]

      assert String.ends_with?(
               text,
               "write the moon report\n\n⟦#{mark} scroll \"mine:fern-care\"⟧\nWater it weekly.\n" <>
                 "⟦#{mark} end⟧"
             )
    end

    test "a thread, a post or a workspace thread of another athanor is not found, and nothing is written",
         %{ctx: ctx, daily: daily} do
      other = person!()
      {:ok, theirs} = Arca.Test.Days.thread(actor(other))
      their_post = post!(other, theirs, "theirs")
      their_workspace = open!(other, theirs)

      assert {:error, {:not_found, "thread", _}} =
               Workspace.handle("workspace", ctx, %{
                 "action" => "open",
                 "thread" => theirs.id,
                 "refs" => [their_post.id],
                 "title" => "Mine",
                 "ask" => "take theirs"
               })

      assert {:error, {:not_found, "post", _}} = open(ctx, daily, %{"refs" => [their_post.id]})

      assert {:error, {:not_found, "thread", _}} =
               open(ctx, daily, %{"title" => nil, "workspace" => their_workspace.id})

      assert {:error, {:invalid_argument, _}} =
               open(ctx, daily, %{
                 "attachments" => [%{"message_id" => their_post.id, "stored_name" => "0-x"}]
               })

      assert Threads.list(actor(ctx), kind: "workspace") == []
      assert records(ctx, "workspace_open") == []
    end

    test "a caller that is no turn of the soul in a daily thread, a forged lineage among them, opens nothing",
         %{ctx: ctx, daily: daily} do
      guest = Sanctum.Context.enter_guest(ctx)
      args = %{"action" => "open", "title" => "Moon report", "ask" => "write it"}

      # A lineage that names no open turn.
      assert {:error, {:invalid_argument, _}} =
               Workspace.handle(
                 "workspace",
                 guest,
                 Map.merge(args, %{
                   "thread_id" => daily.id,
                   "turn_id" => "turn_forged",
                   "fence" => 1
                 })
               )

      # The person's session names a daily thread, or opens nothing.
      assert {:error, {:invalid_argument, _}} = Workspace.handle("workspace", ctx, args)

      workspace = open!(ctx, daily)

      assert {:error, {:invalid_argument, _}} =
               Workspace.handle(
                 "workspace",
                 ctx,
                 Map.merge(args, %{"thread" => workspace.id, "refs" => ["msg_x"]})
               )

      # Titles are one line of at most 64 characters, refs at most twenty.
      assert {:error, {:invalid_argument, _}} =
               open(ctx, daily, %{"title" => String.duplicate("m", 65)})

      assert {:error, {:invalid_argument, _}} = open(ctx, daily, %{"title" => "two\nlines"})

      assert {:error, {:invalid_argument, _}} =
               open(ctx, daily, %{"refs" => Enum.map(1..21, &"msg_#{&1}")})

      assert [_one] = Threads.list(actor(ctx), kind: "workspace")
    end

    test "the person's own words, naming no post of the daily thread, open a thread of their " <>
           "own: the pointer is the one line on the daily thread, and the report lands there",
         %{ctx: ctx, daily: daily} do
      script!([
        call("r1", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "The garden is planned."
        }),
        reply("Reported.")
      ])

      ask = "Plan the garden\nwith raised beds"

      assert {:ok, %{workspace: id, title: "Plan the garden", tags: []}} =
               Workspace.handle("workspace", ctx, %{
                 "action" => "open",
                 "thread" => daily.id,
                 "title" => "Plan the garden",
                 "ask" => ask,
                 # A zone nobody knows is none.
                 "time_zone" => "Not/A_Zone"
               })

      assert %{opened_from: nil, workspace_state: "open"} = thread(ctx, id)
      me = ctx.user_id
      daily_id = daily.id

      # Their words are the opening, theirs, and name the daily thread and
      # no post of it.
      assert [%{kind: "opening", author: ^me, content: ^ask} = opening] = rows(ctx, id)

      assert %{"ask" => ^ask, "asked_by" => ^me, "from" => from, "refs" => []} =
               Tape.payload(opening)

      assert from == %{"thread" => daily_id}
      refute Map.has_key?(Tape.payload(opening), "time_zone")

      # Nothing of theirs stands on the daily thread but the pointer.
      assert [%{kind: "pointer", author: ^me, workspace_id: ^id}] = rows(ctx, daily.id)

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [%{turn_id: turn_id}] = Enum.filter(rows(ctx, id), &(&1.kind == "opening"))
      await_status(ctx, turn_id, "completed")
      assert %{} = Crew.drain_all(Instances.a())

      {:ok, today} = Aqua.Day.current(ctx)

      assert [%{content: "The garden is planned.", workspace_id: ^id, turn_id: nil}] =
               Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
    end

    test "new work's title is its first line holding words, cut at a word within 64 characters, " <>
           "or at 64 in one long word, and the title rule takes each" do
      long_word = String.duplicate("m", 70)
      words = Enum.map_join(1..20, " ", &"word#{&1}")

      for {typed, title} <- [
            {"\n \n  Plan the garden  \nmore", "Plan the garden"},
            {long_word, String.duplicate("m", 64)},
            {"\r\n" <> long_word <> " after", String.duplicate("m", 64)},
            {words, "word1 word2 word3 word4 word5 word6 word7 word8 word9 word10"},
            {"tab\there\u0085and", "tab here and"},
            {" \n\u2028\t", "New work"}
          ] do
        assert Aqua.Crew.title_from(typed) == title
        assert {:ok, ^title} = Aqua.Crew.parse_title(title, "workspace.open")
      end
    end

    test "the person's own open with no title takes its first line; Aqua's road still names one",
         %{ctx: ctx, daily: daily} do
      assert {:ok, %{title: "Plan the garden"}} =
               Workspace.handle("workspace", ctx, %{
                 "action" => "open",
                 "thread" => daily.id,
                 "ask" => "\n Plan the garden\nwith raised beds"
               })

      args =
        Map.merge(lineage_of(turn!(ctx, daily.id)), %{"action" => "open", "ask" => "write it"})

      assert {:error, {:invalid_argument, _}} =
               Workspace.handle("workspace", Sanctum.Context.enter_guest(ctx), args)
    end

    test "an opening the soul writes from a person's line says so; from a schedule's fire it is its own",
         %{ctx: ctx, daily: daily} do
      by = fn turn ->
        args =
          Map.merge(lineage_of(turn), %{"action" => "open", "title" => "Job", "ask" => "do it"})

        {:ok, %{workspace: id}} =
          Workspace.handle("workspace", Sanctum.Context.enter_guest(ctx), args)

        [opening] = rows(ctx, id)
        Tape.payload(opening)["from"]
      end

      assert %{"by" => "person"} = by.(turn!(ctx, daily.id))

      {:ok, %{turn: fired}} =
        TurnStorage.accept_message(actor(ctx), daily.id, %{
          message: %{
            author: Prima.Author.system(),
            sent_by: Prima.Author.system(),
            content: "Schedule morning: look at the news"
          },
          turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :schedule}
        })

      refute Map.has_key?(by.(fired), "by")
    end

    test "a new thread asks nothing of the person's screen: the post in their daily thread names it",
         %{ctx: ctx, daily: daily} do
      :ok = Runner.subscribe(ctx.instance, daily.id, ctx.athanor_id)
      args = Map.merge(lineage_of(turn!(ctx, daily.id)), %{"action" => "open"})
      args = Map.merge(args, %{"title" => "Moon report", "ask" => "write it"})

      assert {:ok, %{workspace: moon}} =
               Workspace.handle("workspace", Sanctum.Context.enter_guest(ctx), args)

      assert Enum.any?(
               Threads.messages(actor(ctx), daily.id),
               &(Threads.payload(&1)["workspace"] == moon)
             )

      refute_received %Cyfr.Bus.ThreadEvent{kind: :intents}
    end
  end

  describe "posting and reporting under the turn's fence" do
    test "a superseded or ended turn posts and reports nothing", %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      turn = turn!(ctx, workspace.id)

      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          inc: [fence: 1]
        )

      before = rows(ctx, workspace.id)
      id = Prima.UUID7.generate_id("msg")

      assert {:error, :superseded} =
               Tape.post(ctx, turn, %{id: id, content: "late", payload: nil})

      assert {:error, :superseded} = Tape.report_workspace(ctx, turn, "done", %{summary: "late"})
      assert rows(ctx, workspace.id) == before
      assert records(ctx, "workspace_report") == []
      assert thread(ctx, workspace.id).workspace_state == "open"

      {:ok, current} = Tape.turn(ctx, turn.id)
      {:ok, _} = Tape.finish(ctx, current, "cancelled", %{error: "stopped"})

      assert {:error, :not_open} =
               Tape.post(ctx, current, %{id: id, content: "late", payload: nil})

      assert {:error, :not_open} = Tape.report_workspace(ctx, current, "done", %{summary: "late"})
      assert records(ctx, "workspace_report") == []
    end

    test "a report from a turn of a daily thread is refused; a workspace thread reports once",
         %{ctx: ctx, daily: daily} do
      daily_turn = turn!(ctx, daily.id)

      assert {:error, :not_a_workspace} =
               Tape.report_workspace(ctx, daily_turn, "done", %{summary: "x"})

      workspace = open!(ctx, daily)
      turn = work!(ctx, workspace)

      assert {:ok, %{workspace_state: "done"}} =
               Tape.report_workspace(ctx, running!(ctx, turn), "done", %{summary: "Done."})

      assert {:error, :reported} =
               Tape.report_workspace(ctx, running!(ctx, turn), "done", %{summary: "again"})

      assert [%{snapshot: %{"outcome" => "done", "summary" => "Done."}}] =
               records(ctx, "workspace_report")
    end
  end

  test "a report names each card of its thread by its title, since its key names another card where it lands",
       %{ctx: ctx, daily: daily} do
    workspace = open!(ctx, daily)
    turn = running!(ctx, work!(ctx, workspace))

    {:ok, [%{key: key}]} =
      Tape.put_cards(ctx, turn, %{
        fence: turn.fence,
        cards: [%{"title" => "Shed leak checklist"}]
      })

    assert {:ok, _} =
             Workspace.handle(
               "workspace",
               Sanctum.Context.enter_guest(ctx),
               Map.merge(lineage_of(turn), %{
                 "action" => "report",
                 "outcome" => "done",
                 "summary" => "The checklist is on #{key}; C999999 is no card."
               })
             )

    said = "The checklist is on «Shed leak checklist»; C999999 is no card."
    assert [%{snapshot: %{"summary" => ^said}}] = records(ctx, "workspace_report")
  end

  test "a report with a task card open lands and says the job stays open while it is, " <>
         "naming the open tasks and no tool; closing them reads done with no second report",
       %{ctx: ctx, daily: daily} do
    workspace = open!(ctx, daily)
    turn = running!(ctx, work!(ctx, workspace))

    {:ok, [_group, %{key: book}, %{key: plan}, _done, _dropped, _note]} =
      Tape.put_cards(ctx, turn, %{
        fence: turn.fence,
        cards: [
          %{"title" => "Weekend away", "kind" => "group", "as" => "g"},
          %{"title" => "Book the stay", "kind" => "task", "inside" => "g"},
          %{"title" => "Plan the basics", "kind" => "task", "inside" => "g"},
          %{"title" => "Pick dates", "kind" => "task", "inside" => "g", "mark" => "done"},
          %{"title" => "Rent a van", "kind" => "task", "inside" => "g", "mark" => "dropped"},
          %{"title" => "What we know", "kind" => "note", "inside" => "g"}
        ]
      })

    # Taken as any report is, and the job reads open while its tasks are:
    # a note, a done and a dropped task are none of them.
    assert {:ok, %{state: "open", note: note}} = report!(ctx, turn, "Dates picked.")

    assert note ==
             "The daily thread is told, as a post of its own. The job stays open while these " <>
               "task cards are open: #{book} «Book the stay», #{plan} «Plan the basics»."

    assert [%{snapshot: %{"summary" => "Dates picked."}}] = records(ctx, "workspace_report")
    assert thread(ctx, workspace.id).workspace_state == "open"

    {:ok, _} =
      Tape.put_cards(ctx, turn, %{
        fence: turn.fence,
        cards: [%{"card" => book, "mark" => "done"}, %{"card" => plan, "mark" => "dropped"}]
      })

    assert thread(ctx, workspace.id).workspace_state == "done"
    assert length(records(ctx, "workspace_report")) == 1
  end

  test "a report with no task open says nothing of tasks", %{ctx: ctx, daily: daily} do
    workspace = open!(ctx, daily)
    turn = running!(ctx, work!(ctx, workspace))

    assert {:ok, %{state: "done", note: "The daily thread is told, as a post of its own."}} =
             report!(ctx, turn, "Done.")
  end

  test "a report from a crew thread, or from Today with a task of its own open, is refused " <>
         "as reporting no workspace thread",
       %{ctx: ctx, daily: daily} do
    workspace = open!(ctx, daily)
    {:ok, child} = Threads.crew_thread(actor(ctx), workspace.id, "planner")

    {:ok, %{turn: member}} =
      TurnStorage.accept_message(actor(ctx), child.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "plan it"},
        turn: %{agent: "planner", requested_by: ctx.user_id, origin: :interactive}
      })

    assert {:error, {:invalid_argument, "workspace.report reports the workspace thread" <> _}} =
             report!(ctx, running!(ctx, member), "Done.")

    today = running!(ctx, turn!(ctx, daily.id))

    {:ok, [_task]} =
      Tape.put_cards(ctx, today, %{
        fence: today.fence,
        cards: [%{"title" => "Today's task", "kind" => "task"}]
      })

    assert {:error, {:invalid_argument, "workspace.report reports the workspace thread" <> _}} =
             report!(ctx, today, "Done.")
  end

  defp report!(ctx, turn, summary) do
    Workspace.handle(
      "workspace",
      Sanctum.Context.enter_guest(ctx),
      Map.merge(lineage_of(turn), %{
        "action" => "report",
        "outcome" => "done",
        "summary" => summary
      })
    )
  end

  describe "the state's moves" do
    test "a turn that ends failed with no report is the server's error, reported; a cancel nobody named moves nothing",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      {:ok, _} = Tape.finish(ctx, turn!(ctx, workspace.id), "cancelled", %{error: "stopped"})
      assert thread(ctx, workspace.id).workspace_state == "open"
      assert records(ctx, "workspace_report") == []

      {:ok, _} = Tape.finish(ctx, work!(ctx, workspace), "failed", %{error: "the build broke"})
      assert thread(ctx, workspace.id).workspace_state == "error"

      assert [%{snapshot: %{"outcome" => "error", "summary" => "the build broke"}}] =
               records(ctx, "workspace_report")
    end

    test "Aqua asks the person with a card: once its turn ends the thread needs them, " <>
           "until the person acts on the card",
         %{ctx: ctx, daily: daily} do
      script!([
        call("c1", "card", %{
          "action" => "put",
          "cards" => [%{"title" => "Which account should the report go to?", "asks" => "words"}]
        }),
        call("r1", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "Asked which account the report goes to."
        }),
        reply("Asked.")
      ])

      workspace = open!(ctx, daily)
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [%{turn_id: turn_id}] = Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))
      await_status(ctx, turn_id, "completed")
      assert thread(ctx, workspace.id).workspace_state == "needs_you"

      assert [%{snapshot: %{"outcome" => "done", "turn_id" => ^turn_id} = snapshot}] =
               records(ctx, "workspace_report")

      assert snapshot["summary"] == "Asked which account the report goes to."

      # A post of the person's is new work, and the card still waits.
      post!(ctx, workspace, "the work account")
      assert thread(ctx, workspace.id).workspace_state == "needs_you"

      [card] = for %{kind: "card", card_id: nil} = row <- rows(ctx, workspace.id), do: row

      {:ok, _} =
        Arca.Cards.send(actor(ctx), workspace.id, %{
          frame: workspace.id,
          canvas: "t:alice.board:1.0.0",
          acts: [%{"card" => card.id, "act" => "dismiss"}],
          person_id: ctx.user_id,
          origin: :interactive,
          frame_credential: Arca.Test.Cards.frame!(actor(ctx), workspace.id, ctx.user_id).id
        })

      assert thread(ctx, workspace.id).workspace_state == "open"
    end

    test "workspace.report takes done; failed and needs_you are refused, and nothing is written",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      turn = work!(ctx, workspace)

      for outcome <- ["failed", "needs_you"] do
        assert {:error, {:invalid_argument, "workspace.report takes an 'outcome' of done"}} =
                 Workspace.handle(
                   "workspace",
                   Sanctum.Context.enter_guest(ctx),
                   Map.merge(lineage_of(turn), %{
                     "action" => "report",
                     "outcome" => outcome,
                     "summary" => "Which account?"
                   })
                 )

        assert {:error, :illegal_transition} =
                 Tape.report_workspace(ctx, turn, outcome, %{summary: "Which account?"})
      end

      assert records(ctx, "workspace_report") == []
      assert thread(ctx, workspace.id).workspace_state == "open"
    end

    test "a turn a page's call opened is no work of the thread: it keeps no thread at work, " <>
           "ends no thread in error or done, and reports nothing",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      first = work!(ctx, workspace)
      {:ok, _} = Tape.report_workspace(ctx, running!(ctx, first), "done", %{summary: "Done."})
      stop!(ctx, first)
      assert thread(ctx, workspace.id).workspace_state == "done"
      reported = records(ctx, "workspace_report")

      # Accepted and running, then failed: the thread stays done.
      call = page_turn!(ctx, workspace)
      assert thread(ctx, workspace.id).workspace_state == "done"
      {:ok, _} = Tape.finish(ctx, call, "failed", %{error: "the brain could not be described"})
      assert thread(ctx, workspace.id).workspace_state == "done"
      assert records(ctx, "workspace_report") == reported

      # At work, a page's turn that ends uncertain leaves it at work.
      post!(ctx, workspace, "one more thing")
      work = turn!(ctx, workspace.id)
      assert thread(ctx, workspace.id).workspace_state == "open"
      {:ok, _} = Tape.finish(ctx, page_turn!(ctx, workspace), "uncertain", %{error: "lost"})
      assert thread(ctx, workspace.id).workspace_state == "open"
      assert records(ctx, "workspace_report") == reported

      # In error by Aqua's own turn, it stays in error when a page's turn
      # completes.
      {:ok, current} = Tape.turn(ctx, work.id)
      {:ok, _} = Tape.finish(ctx, current, "failed", %{error: "the build broke"})
      assert thread(ctx, workspace.id).workspace_state == "error"
      {:ok, _} = Tape.finish(ctx, page_turn!(ctx, workspace), "completed")
      assert thread(ctx, workspace.id).workspace_state == "error"
      assert length(records(ctx, "workspace_report")) == length(reported) + 1
    end

    test "a finished one opens again when the person writes in it, or when an ask is sent there, and reports nothing",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      first = work!(ctx, workspace)
      {:ok, _} = Tape.report_workspace(ctx, running!(ctx, first), "done", %{summary: "Done."})
      assert thread(ctx, workspace.id).workspace_state == "done"
      stop!(ctx, first)

      post!(ctx, workspace, "one more thing")
      assert thread(ctx, workspace.id).workspace_state == "open"

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, turn!(ctx, workspace.id)), "done", %{
          summary: "Done again."
        })

      assert thread(ctx, workspace.id).workspace_state == "done"

      assert {:ok, %{workspace: id, state: "open"}} =
               open(ctx, daily, %{
                 "title" => nil,
                 "workspace" => workspace.id,
                 "ask" => "try again"
               })

      assert id == workspace.id
      assert thread(ctx, workspace.id).workspace_state == "open"

      openings = for %{kind: "opening", content: ask} <- rows(ctx, workspace.id), do: ask
      assert openings == ["write the moon report", "try again"]

      assert length(records(ctx, "workspace_report")) == 2
      assert length(records(ctx, "workspace_open")) == 2
    end
  end

  describe "the report's delivery" do
    test "a report is delivered once after a crash before the wake, on the daily thread current then, opens no turn and asks no model, and the next daily turn reads it",
         %{ctx: ctx, daily: daily} do
      script!([
        call("r1", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "The moon report is written."
        }),
        reply("Reported."),
        reply("Your moon report is ready.")
      ])

      workspace = open!(ctx, daily)
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [%{turn_id: turn_id}] = Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))
      await_status(ctx, turn_id, "completed")
      assert thread(ctx, workspace.id).workspace_state == "done"
      asked = length(chats(@model))

      # Nothing woke the consumer; its tick delivers the report.
      [record] = records(ctx, "workspace_report")
      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "applied"} = outcome(ctx, record)

      {:ok, today} = Aqua.Day.current(ctx)

      assert [%{sent_by: "aqua", content: "The moon report is written.", turn_id: nil} = report] =
               Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))

      assert report.workspace_id == workspace.id
      assert %{"outcome" => "done", "from_turn" => ^turn_id} = Tape.payload(report)

      # The report is a row for the person: no turn opened on the daily
      # thread, and no model was asked because of it.
      assert {:ok, []} = Tape.open_turns(ctx, today.id)
      assert length(chats(@model)) == asked
      refute Enum.any?(chats(@model), &(sent(&1) =~ "Report from"))

      # The next turn the person starts there reads it.
      {:ok, %{turn_id: daily_turn}} =
        Runner.send_message(ctx, today.id, "Is the moon report done?", :no_chat, [])

      await_status(ctx, daily_turn, "completed")
      assert [read | _] = chats(@model) |> Enum.filter(&(sent(&1) =~ "Report from"))
      assert sent(read) =~ ~s(Report from the workspace thread \\"Moon report\\")
      assert sent(read) =~ "The moon report is written."

      # The daily turn read the workspace thread, and the daily thread the
      # workspace thread's turn read through its opening.
      assert read_threads(ctx, daily_turn) == Enum.sort([daily.id, workspace.id])

      assert %{} = Crew.drain_all(Instances.a())
      assert [_once] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
    end

    test "the threads a workspace thread's turn read reach the next daily turn, which reads its report",
         %{ctx: ctx, daily: daily} do
      script!([reply("Working."), reply("The moon is full tonight.")])
      workspace = open!(ctx, daily)
      turn = turn!(ctx, workspace.id)

      # What the reporting turn read: another thread's posts.
      read!(turn, ["thr_moon"])
      {:ok, turn} = Tape.turn(ctx, turn.id)

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, turn), "done", %{summary: "Full moon tonight."})

      stop!(ctx, turn)

      assert %{} = Crew.drain_all(Instances.a())
      {:ok, today} = Aqua.Day.current(ctx)
      [%{turn_id: nil}] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))

      {:ok, %{turn_id: daily_turn}} =
        Runner.send_message(ctx, today.id, "What did the moon thread find?", :no_chat, [])

      await_status(ctx, daily_turn, "completed")

      # What the reporting turn read rides with the report, beside the
      # workspace thread it came from.
      assert read_threads(ctx, daily_turn) == Enum.sort(["thr_moon", workspace.id])
    end

    test "a report delivered after midnight lands on the new day's daily thread",
         %{ctx: ctx, daily: daily} do
      :ok = Aqua.put_reading(Instances.a(), ctx.user_id, %{"time_zone" => @west})
      workspace = open!(ctx, daily)
      turn = turn!(ctx, workspace.id)
      {:ok, _} = Tape.report_workspace(ctx, running!(ctx, turn), "done", %{summary: "Done."})
      stop!(ctx, turn)
      {:ok, before} = Aqua.Day.current(ctx)

      :ok = Aqua.put_reading(Instances.a(), ctx.user_id, %{"time_zone" => @east})
      {:ok, after_midnight} = Aqua.Day.current(ctx)
      assert after_midnight.id != before.id

      [record] = records(ctx, "workspace_report")
      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "applied"} = outcome(ctx, record)

      assert [%{kind: "report"}] =
               Enum.filter(rows(ctx, after_midnight.id), &(&1.kind == "report"))

      assert Enum.filter(rows(ctx, before.id), &(&1.kind == "report")) == []
    end

    test "an envelope's file and a report's file each read back from the row that holds it",
         %{ctx: ctx, daily: daily} do
      script!([reply("Working."), reply("Here it is.")])
      blob = %{"filename" => "moon.png", "media_type" => "image/png", "bytes" => "PNG-moon"}
      shot = Prima.UUID7.generate_id("msg")
      {:ok, [ref]} = Aqua.Attachments.store(ctx, daily.id, shot, [blob])

      {:ok, _} =
        Tape.accept(ctx, daily.id, %{
          message: %{
            id: shot,
            author: ctx.user_id,
            sent_by: "person",
            content: "this one",
            payload: %{"attachments" => [ref]}
          }
        })

      workspace =
        open!(ctx, daily, %{
          "attachments" => [%{"message_id" => shot, "stored_name" => ref["stored_name"]}]
        })

      [opening] = rows(ctx, workspace.id)
      [carried] = Aqua.Attachments.refs_of(opening)
      assert %{"filename" => "moon.png", "media_type" => "image/png"} = carried

      assert [%{"data" => data}] =
               Aqua.Attachments.load(ctx, workspace.id, [%{message_id: opening.id, ref: carried}])

      assert Base.decode64!(data) == "PNG-moon"

      # The workspace thread posts a picture and reports it.
      chart = Prima.UUID7.generate_id("msg")
      turn = turn!(ctx, workspace.id)
      png = %{"filename" => "chart.png", "media_type" => "image/png", "bytes" => "PNG-chart"}
      {:ok, [chart_ref]} = Aqua.Attachments.copy(ctx, workspace.id, chart, [png])

      {:ok, _} =
        Tape.post(ctx, turn, %{
          id: chart,
          content: "the chart",
          payload: %{"post" => true, "attachments" => [chart_ref]}
        })

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, turn), "done", %{
          summary: "Charted.",
          attachments: [%{"message_id" => chart, "stored_name" => chart_ref["stored_name"]}]
        })

      stop!(ctx, turn)
      assert %{} = Crew.drain_all(Instances.a())
      {:ok, today} = Aqua.Day.current(ctx)
      [report] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
      [copied] = Aqua.Attachments.refs_of(report)

      assert [%{"data" => data}] =
               Aqua.Attachments.load(ctx, today.id, [%{message_id: report.id, ref: copied}])

      assert Base.decode64!(data) == "PNG-chart"
    end

    # Every opening accepted reports once.
    test "two openings sent before either runs each report once, in order, and the thread is done after the second",
         %{ctx: ctx, daily: daily} do
      script!([
        call("r1", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "First done"
        }),
        reply("Reported the first."),
        call("r2", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "Second done"
        }),
        reply("Reported the second.")
      ])

      workspace = open!(ctx, daily)

      {:ok, _} =
        open(ctx, daily, %{"title" => nil, "workspace" => workspace.id, "ask" => "and a second"})

      assert {:ok, %{"applied" => 2}} = drain(ctx)

      for %{kind: "opening", turn_id: turn_id} <- rows(ctx, workspace.id),
          do: await_status(ctx, turn_id, "completed")

      assert [
               %{snapshot: %{"outcome" => "done", "summary" => "First done"}},
               %{snapshot: %{"outcome" => "done", "summary" => "Second done"}}
             ] = records(ctx, "workspace_report")

      assert thread(ctx, workspace.id).workspace_state == "done"

      # The person reads two reports on the daily thread, in order.
      assert %{} = Crew.drain_all(Instances.a())
      {:ok, today} = Aqua.Day.current(ctx)

      assert ["First done", "Second done"] =
               for(%{kind: "report", content: text} <- rows(ctx, today.id), do: text)
    end

    # A try that dies after its copy leaves the place it recorded first;
    # the next try discards there, behind any number of daily threads and
    # across midnight.
    test "a report tried again after midnight discards what a try that died copied, behind 200 more recently active daily threads",
         %{ctx: ctx, daily: daily} do
      :ok = Aqua.put_reading(Instances.a(), ctx.user_id, %{"time_zone" => @west})
      record = charted!(ctx, daily)
      id = Crew.report_id(record)
      {:ok, earlier} = Aqua.Day.current(ctx)

      assert {:error, :crashed} = dying_try(fn -> drain(ctx) end)
      assert [_residue] = copies(ctx, earlier.id, id)

      now = DateTime.utc_now()

      rows =
        for _ <- 1..200 do
          %{
            id: Prima.UUID7.generate_id("thread"),
            athanor_id: ctx.athanor_id,
            kind: "daily",
            day: Arca.Test.Days.next(),
            title: "a day",
            created_by: ctx.user_id,
            inserted_at: now,
            updated_at: now,
            last_message_at: DateTime.add(now, 60)
          }
        end

      {200, _} = Arca.Repo.insert_all(Arca.Schemas.Thread, rows)

      :ok = Aqua.put_reading(Instances.a(), ctx.user_id, %{"time_zone" => @east})
      {:ok, today} = Aqua.Day.current(ctx)
      assert today.id != earlier.id

      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "applied"} = outcome(ctx, record)
      assert [%{id: ^id} = report] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
      assert [_one] = Aqua.Attachments.refs_of(report)
      assert copies(ctx, earlier.id, id) == []
    end

    test "a report tried again discards what a try copied under a daily thread deleted while it copied",
         %{ctx: ctx, daily: daily} do
      record = charted!(ctx, daily)
      id = Crew.report_id(record)
      {:ok, earlier} = Aqua.Day.current(ctx)
      test = self()

      # The try has read its day and starts to copy; the person deletes
      # that day's thread; then the copy writes and the try dies.
      dying_try(fn ->
        try =
          Task.async(fn ->
            Process.put(:before_report_copy, fn ->
              send(test, :copying)
              assert_receive :go, 10_000
            end)

            drain(ctx)
          end)

        assert_receive :copying, 10_000
        assert {:ok, _} = Arca.Test.Deletion.delete(actor(ctx), earlier.id)
        send(try.pid, :go)
        assert {:error, :crashed} = Task.await(try, 15_000)
      end)

      assert [_residue] = copies(ctx, earlier.id, id)

      {:ok, today} = Aqua.Day.current(ctx)
      assert today.id != earlier.id

      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "applied"} = outcome(ctx, record)
      assert [%{id: ^id}] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
      assert copies(ctx, earlier.id, id) == []
    end

    test "a report tried again discards what the earlier try stored under its row",
         %{ctx: ctx, daily: daily} do
      script!([reply("Working."), reply("Here it is.")])
      workspace = open!(ctx, daily)
      turn = turn!(ctx, workspace.id)
      chart = Prima.UUID7.generate_id("msg")
      png = %{"filename" => "chart.png", "media_type" => "image/png", "bytes" => "PNG-chart"}
      {:ok, [ref]} = Aqua.Attachments.copy(ctx, workspace.id, chart, [png])

      {:ok, _} =
        Tape.post(ctx, turn, %{
          id: chart,
          content: "",
          payload: %{"post" => true, "attachments" => [ref]}
        })

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, turn), "done", %{
          summary: "Charted.",
          attachments: [%{"message_id" => chart, "stored_name" => ref["stored_name"]}]
        })

      stop!(ctx, turn)

      # An earlier try that crashed after its copy and before its row.
      {:ok, today} = Aqua.Day.current(ctx)
      [record] = records(ctx, "workspace_report")
      id = Crew.report_id(record)
      {:ok, [_residue]} = Aqua.Attachments.copy(ctx, today.id, id, [png])

      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "applied"} = outcome(ctx, record)
      [report] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
      assert report.id == id
      assert [_one] = Aqua.Attachments.refs_of(report)
    end

    test "a follow-up Aqua writes on its report's delivery, with no line of the person's, " <>
           "leaves the workspace Done once its turn ends",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)

      script!([
        call("r1", "workspace", %{
          "action" => "report",
          "outcome" => "done",
          "summary" => "The moon report is written."
        }),
        reply("Reported."),
        call("w2", "workspace", %{
          "action" => "open",
          "workspace" => workspace.id,
          "ask" => "Keep this draft. Nothing else to do."
        }),
        reply("The moon report is ready."),
        reply("No changes.")
      ])

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [%{turn_id: turn_id}] = Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))
      await_status(ctx, turn_id, "completed")
      assert %{workspace_state: "done"} = thread(ctx, workspace.id)

      # The report's delivery wakes Aqua's daily turn, which writes the
      # follow-up into the workspace thread as its own line.
      assert {:ok, %{"applied" => 1}} = drain(ctx)
      {:ok, today} = Aqua.Day.current(ctx)

      [%{sent_by: "aqua", turn_id: report}] =
        Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))

      await_status(ctx, report, "completed")

      assert [_, %{sent_by: "aqua", author: "aqua"}] =
               Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))

      # Aqua's follow-up waits for its turn: work that can run.
      assert %{workspace_state: "open"} = thread(ctx, workspace.id)

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      [_, %{turn_id: follow_up}] = Enum.filter(rows(ctx, workspace.id), &(&1.kind == "opening"))
      await_status(ctx, follow_up, "completed")

      refute TurnStorage.stop_ends?(actor(ctx), workspace.id)
      assert %{workspace_state: "done"} = thread(ctx, workspace.id)
    end
  end

  describe "a copied file's provenance" do
    # A file copied into an opening or a report carries the read threads
    # of the post that held it.
    test "an opening's file carries the read threads of the daily post it was copied from, " <>
           "refs or none",
         %{ctx: ctx, daily: daily} do
      script!([reply("Working on it."), reply("More.")])

      # A daily turn that read another thread's posts posts a file.
      reader = turn!(ctx, daily.id, "draw the moon")
      read!(reader, ["thr_moon"])
      {:ok, reader} = Tape.turn(ctx, reader.id)
      post_id = Prima.UUID7.generate_id("msg")
      png = %{"filename" => "moon.png", "media_type" => "image/png", "bytes" => "PNG-moon"}
      {:ok, [ref]} = Aqua.Attachments.copy(ctx, daily.id, post_id, [png])

      {:ok, _} =
        Tape.post(ctx, reader, %{
          id: post_id,
          content: "the moon",
          payload: %{"post" => true, "attachments" => [ref]}
        })

      stop!(ctx, reader)

      # Opened with that file and without that post among its refs.
      workspace =
        open!(ctx, daily, %{
          "attachments" => [%{"message_id" => post_id, "stored_name" => ref["stored_name"]}]
        })

      [opening] = rows(ctx, workspace.id)
      assert [%{"read_threads" => ["thr_moon"]}] = Aqua.Attachments.refs_of(opening)

      assert {:ok, %{"applied" => 1}} = drain(ctx)
      %{turn_id: turn_id} = Enum.find(rows(ctx, workspace.id), &(&1.id == opening.id))
      await_status(ctx, turn_id, "completed")

      # The workspace thread's turn read the file's thread, and the daily
      # thread its opening refers to.
      assert read_threads(ctx, turn_id) == Enum.sort(["thr_moon", daily.id])
    end

    test "a report's file carries the read threads of the post that held it, not only the " <>
           "reporting turn's, to the next daily turn",
         %{ctx: ctx, daily: daily} do
      script!([reply("Here is the chart."), reply("More.")])
      workspace = open!(ctx, daily)

      # One turn of the workspace thread read another thread's posts and
      # posted a chart; another, which read none, reports it.
      poster = turn!(ctx, workspace.id, "chart it")
      read!(poster, ["thr_moon"])
      {:ok, poster} = Tape.turn(ctx, poster.id)
      chart = Prima.UUID7.generate_id("msg")
      png = %{"filename" => "chart.png", "media_type" => "image/png", "bytes" => "PNG-chart"}
      {:ok, [ref]} = Aqua.Attachments.copy(ctx, workspace.id, chart, [png])

      {:ok, _} =
        Tape.post(ctx, poster, %{
          id: chart,
          content: "",
          payload: %{"post" => true, "attachments" => [ref]}
        })

      stop!(ctx, poster)
      reporter = work!(ctx, workspace)

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, reporter), "done", %{
          summary: "Charted.",
          attachments: [%{"message_id" => chart, "stored_name" => ref["stored_name"]}]
        })

      stop!(ctx, reporter)
      assert read_threads(ctx, reporter.id) == []

      assert %{} = Crew.drain_all(Instances.a())
      {:ok, today} = Aqua.Day.current(ctx)
      [%{turn_id: nil} = report] = Enum.filter(rows(ctx, today.id), &(&1.kind == "report"))
      assert [%{"read_threads" => ["thr_moon"]}] = Aqua.Attachments.refs_of(report)

      # The next daily turn reads the report and its file's read threads.
      {:ok, %{turn_id: reader}} =
        Runner.send_message(ctx, today.id, "Show me the chart.", :no_chat, [])

      await_status(ctx, reader, "completed")
      assert read_threads(ctx, reader) == Enum.sort(["thr_moon", workspace.id])
    end
  end

  describe "forgetting" do
    test "deleting a workspace thread removes its pointer and reports, voids its queued deliveries, and in a thread that read it deletes the later compactions, clears the session and stops the turn that read it",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, turn!(ctx, workspace.id)), "done", %{
          summary: "Done."
        })

      # A report landed earlier on the daily thread, by its row.
      {:ok, _} =
        TurnStorage.accept_message(actor(ctx), daily.id, %{
          message: %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            kind: "report",
            workspace_id: workspace.id,
            content: "Done.",
            payload: %{"workspace" => workspace.id, "title" => "Moon report", "outcome" => "done"}
          }
        })

      earlier = compaction!(ctx, daily, "before it read")
      reader = turn!(ctx, daily.id, "what did it say?")

      read!(reader, [workspace.id])

      later = compaction!(ctx, daily, "the report said done")

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.Thread, where: c.id == ^daily.id),
          set: [brain_session: "session-1"]
        )

      generation = thread(ctx, daily.id).brain_generation

      assert {:ok, %{cancelled: cancelled}} = Cyfr.Test.Deletion.delete_thread(ctx, workspace.id)
      assert reader.id in Enum.map(cancelled, & &1.turn_id)
      assert {:ok, %{status: "cancelled"}} = Tape.turn(ctx, reader.id)

      kept = rows(ctx, daily.id)
      refute Enum.any?(kept, &(&1.kind in ["pointer", "report"]))
      assert Enum.any?(kept, &(&1.id == earlier.id))
      refute Enum.any?(kept, &(&1.id == later.id))

      assert %{brain_session: nil, brain_generation: raised} = thread(ctx, daily.id)
      assert raised == generation + 1

      # Its queued deliveries deliver nothing, each receipted once.
      [opening_record] = records(ctx, "workspace_open")
      [report_record] = records(ctx, "workspace_report")
      assert %{} = Crew.drain_all(Instances.a())
      assert {:ok, "refused"} = outcome(ctx, opening_record)
      assert {:ok, "refused"} = outcome(ctx, report_record)
      {:ok, today} = Aqua.Day.current(ctx)
      refute Enum.any?(rows(ctx, today.id), &(&1.kind == "report"))
    end

    test "a delivery from a deleted workspace thread lands nothing on the daily thread",
         %{ctx: ctx, daily: daily} do
      workspace = open!(ctx, daily)
      {:ok, _} = Cyfr.Test.Deletion.delete_thread(ctx, workspace.id)

      assert {:error, :workspace_gone} =
               TurnStorage.accept_message(actor(ctx), daily.id, %{
                 message: %{
                   author: Prima.Author.agent(),
                   sent_by: "aqua",
                   kind: "report",
                   workspace_id: workspace.id,
                   content: "Done."
                 }
               })

      refute Enum.any?(rows(ctx, daily.id), &(&1.kind == "report"))
    end

    test "the setting keeps a workspace thread at work and archives a finished one, every pointer kept, and the person's list marks it archived",
         %{ctx: ctx, daily: daily} do
      working = open!(ctx, daily, %{"title" => "Working"})
      finished = open!(ctx, daily, %{"title" => "Finished"})

      {:ok, _} =
        Tape.report_workspace(ctx, running!(ctx, work!(ctx, finished)), "done", %{
          summary: "Done."
        })

      for turn <-
            Arca.Repo.all(from(t in Arca.Schemas.Turn, where: t.athanor_id == ^ctx.athanor_id)),
          turn.status in Prima.TurnState.open_statuses() do
        {:ok, _} = Tape.finish(ctx, turn, "cancelled", %{error: "stopped"})
      end

      # The daily thread stays by a turn still open there.
      _open = turn!(ctx, daily.id)
      future = DateTime.add(DateTime.utc_now(), 3600, :second)
      assert {:ok, 1} = Threads.count_idle(actor(ctx), future)
      assert {:ok, 1} = Threads.archive_idle(actor(ctx), future)

      archived = Threads.list(actor(ctx), kind: "workspace", archived: true)
      assert Enum.map(archived, & &1.id) == [finished.id]
      active = Threads.list(actor(ctx), kind: "workspace", archived: false)
      assert Enum.map(active, & &1.id) == [working.id]
      pointed = for %{kind: "pointer", workspace_id: id} <- rows(ctx, daily.id), do: id
      assert Enum.sort(pointed) == Enum.sort([working.id, finished.id])

      {:ok, listed} = Aqua.threads(ctx, title: nil)
      assert %{archived: true, state: "done"} = Enum.find(listed, &(&1.id == finished.id))
      assert %{archived: false, state: "open"} = Enum.find(listed, &(&1.id == working.id))
    end
  end

  # A tincture of the person's athanor, installed and never granted: a
  # canvas when its manifest carries the canvas block.
  defp tincture!(ctx, name, tincture) do
    {:ok, _} =
      Sanctum.Test.EntryHelpers.register_test_entry(
        name,
        "1.0.0",
        "t",
        %{"name" => name, "version" => "1.0.0", "publisher" => "local", "tincture" => tincture},
        ctx
      )

    "t:local." <> name
  end

  defp board!(ctx), do: tincture!(ctx, "board", %{"canvas" => %{}, "entry" => "index.html"})

  # The lineage the gate stamps on a turn's own call.
  defp lineage_of(turn),
    do: %{
      "turn_id" => turn.id,
      "fence" => turn.fence,
      "step_id" => "step_of_#{turn.id}",
      "thread_id" => turn.thread_id
    }

  # The lineage the gate stamps on a call of a reagent's run in
  # `thread_id`: it names the run's chain and no turn.
  defp by_reagent(thread_id),
    do: %{
      "thread_id" => thread_id,
      "root_execution_id" => "exe_reagent",
      "parent_execution_id" => "exe_reagent",
      "attempt" => "att_reagent"
    }

  # The call as the gate passes it on: its arguments cast against the
  # operation's declaration (`Sanctum.Catalog.validate_arguments/2`), a
  # refusal there answered as the gate answers it, then the lineage the
  # host stamps.
  defp name(ctx, lineage, args) do
    with {:ok, cast} <-
           Sanctum.Catalog.validate_arguments("workspace", Map.put(args, "action", "canvas")) do
      Workspace.handle("workspace", Sanctum.Context.enter_guest(ctx), Map.merge(cast, lineage))
    end
  end

  # The thread's row as the call may change it.
  defp named(ctx, id), do: Map.take(thread(ctx, id), [:title, :canvas])

  # Each announcement of the workspace thread `thread_id` of the person's
  # own CYFR and athanor, as it is told: whether its writer is still inside
  # a transaction then, and the thread's row as a reader then finds it.
  # Another thread's, athanor's or CYFR's announcement is not heard.
  defp hear_named(ctx, thread_id) do
    test = self()
    id = {__MODULE__, make_ref()}
    %{instance: instance, athanor_id: athanor_id} = ctx

    :ok =
      :telemetry.attach(
        id,
        [:cyfr, :arca, :thread, :named],
        fn
          _event,
          _measurements,
          %{instance: ^instance, athanor_id: ^athanor_id, thread_id: ^thread_id},
          _config ->
            send(test, {:named, Arca.Repo.in_transaction?(), named(ctx, thread_id)})

          _event, _measurements, _another, _config ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The person's layout naming `keys`' canvases, written whole over the
  # revision read, as the setting writes it.
  defp layout!(ctx, keys) do
    {:ok, %{document: document, revision: revision}} = Compendium.layout(ctx, "desk")

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => Map.merge(Prima.Layout.to_json(document), keys),
        "revision" => revision
      })
  end

  describe "naming a workspace thread's canvas and title" do
    test "an open answers the thread's canvas: the layout's workspace for a new thread, the new " <>
           "default after an edit of that key, and for a further ask the one its Aqua named",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      tracker = tincture!(ctx, "tracker", %{"canvas" => %{}, "entry" => "index.html"})
      layout!(ctx, %{"workspace" => board})

      assert {:ok, %{workspace: first, canvas: ^board}} = open(ctx, daily, %{})

      layout!(ctx, %{"workspace" => tracker})
      assert {:ok, %{canvas: ^tracker}} = open(ctx, daily, %{"title" => "Sun report"})

      {:ok, _} =
        name(ctx, lineage_of(turn!(ctx, daily.id)), %{"workspace" => first, "canvas" => board})

      assert {:ok, %{workspace: ^first, canvas: ^board}} =
               open(ctx, daily, %{"title" => nil, "workspace" => first, "ask" => "and more"})
    end

    test "the row an open makes names no canvas, from a turn of Aqua's and from the person's own open alike",
         %{ctx: ctx, daily: daily} do
      assert open!(ctx, daily).canvas == nil

      turn = turn!(ctx, daily.id, "open a moon report")

      assert {:ok, %{workspace: id}} =
               Workspace.handle(
                 "workspace",
                 Sanctum.Context.enter_guest(ctx),
                 Map.merge(
                   %{"action" => "open", "title" => "Moon report", "ask" => "write it"},
                   lineage_of(turn)
                 )
               )

      assert thread(ctx, id).canvas == nil
    end

    test "Aqua's turn in a daily thread names a workspace thread's canvas, and one in a workspace " <>
           "thread its own; a canvas installed and not granted is named",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      tracker = tincture!(ctx, "tracker", %{"canvas" => %{}, "entry" => "index.html"})
      workspace = open!(ctx, daily)
      from_daily = lineage_of(turn!(ctx, daily.id))

      assert {:ok, %{workspace: id, title: "Moon report", canvas: ^board}} =
               name(ctx, from_daily, %{"workspace" => workspace.id, "canvas" => board})

      assert id == workspace.id
      assert named(ctx, workspace.id) == %{title: "Moon report", canvas: board}

      from_its_own = lineage_of(work!(ctx, workspace))

      assert {:ok, %{canvas: ^tracker}} = name(ctx, from_its_own, %{"canvas" => tracker})
      assert named(ctx, workspace.id) == %{title: "Moon report", canvas: tracker}
    end

    test "a canvas with a version, no tincture's reference, one not installed or one with no " <>
           "canvas block is refused, and nothing is written",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      page = tincture!(ctx, "page", %{"entry" => "index.html"})
      workspace = open!(ctx, daily)
      lineage = lineage_of(turn!(ctx, daily.id))
      hear_named(ctx, workspace.id)

      answers =
        for canvas <- [
              board <> ":1.0.0",
              "r:local.board",
              "board",
              "t:LOCAL.board",
              "t:local.Board",
              42,
              "t:local.absent",
              page
            ],
            do:
              {canvas,
               name(ctx, lineage, %{
                 "workspace" => workspace.id,
                 "canvas" => canvas,
                 "title" => "Renamed"
               })}

      assert Enum.all?(answers, &match?({_, {:error, {:invalid_argument, _}}}, &1)),
             inspect(answers)

      assert named(ctx, workspace.id) == %{title: "Moon report", canvas: nil}
      refute_received {:named, _, _}
    end

    test "a turn of one workspace thread names no other; a crew member's turn, a page's call, a " <>
           "reagent's call and the person's own session name nothing",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      moon = open!(ctx, daily)
      sun = open!(ctx, daily, %{"title" => "Sun report"})
      args = %{"workspace" => sun.id, "canvas" => board, "title" => "Renamed"}

      from_moon = lineage_of(work!(ctx, moon))
      assert {:error, {:invalid_argument, _}} = name(ctx, from_moon, args)

      # A crew member's turn, in its own thread under the workspace thread
      # and in the workspace thread itself.
      {:ok, child} = Threads.crew_thread(actor(ctx), sun.id, "planner")

      for thread_id <- [child.id, sun.id] do
        {:ok, %{turn: member}} =
          TurnStorage.accept_message(actor(ctx), thread_id, %{
            message: %{author: ctx.user_id, sent_by: "person", content: "plan it"},
            turn: %{agent: "planner", requested_by: ctx.user_id, origin: :interactive}
          })

        assert {:error, {:invalid_argument, _}} = name(ctx, lineage_of(member), args)
      end

      # A page's call through the soul's own turn, and a reagent's run's
      # call, which names no turn.
      from_daily = lineage_of(turn!(ctx, daily.id))

      assert {:error, {:invalid_argument, _}} =
               name(ctx, Map.put(from_daily, "called_by_page", true), args)

      assert {:error, {:invalid_argument, _}} = name(ctx, by_reagent(daily.id), args)

      # The person's own session, outside any chain.
      assert {:error, :not_in_a_turn} =
               Workspace.handle("workspace", ctx, Map.put(args, "action", "canvas"))

      assert named(ctx, sun.id) == %{title: "Sun report", canvas: nil}
    end

    test "a title alone, a canvas alone or both are written; a title left out stays; " <>
           "a null, blank, two-line or 65-character title, or neither field, is refused and writes nothing",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      workspace = open!(ctx, daily)
      lineage = lineage_of(turn!(ctx, daily.id))
      args = %{"workspace" => workspace.id}

      assert {:ok, %{title: "Moon notes", canvas: nil}} =
               name(ctx, lineage, Map.put(args, "title", "  Moon notes "))

      assert named(ctx, workspace.id) == %{title: "Moon notes", canvas: nil}

      assert {:ok, _} = name(ctx, lineage, Map.put(args, "canvas", board))
      assert named(ctx, workspace.id) == %{title: "Moon notes", canvas: board}

      tracker = tincture!(ctx, "tracker", %{"canvas" => %{}, "entry" => "index.html"})

      assert {:ok, %{title: "Moon tracker", canvas: ^tracker}} =
               name(
                 ctx,
                 lineage,
                 Map.merge(args, %{"canvas" => tracker, "title" => "Moon tracker"})
               )

      assert named(ctx, workspace.id) == %{title: "Moon tracker", canvas: tracker}

      for refused <- [
            %{},
            %{"title" => nil},
            %{"title" => nil, "canvas" => board},
            %{"title" => ""},
            %{"title" => "   "},
            %{"title" => "", "canvas" => board},
            %{"title" => "two\nlines", "canvas" => board},
            %{"title" => String.duplicate("m", 65), "canvas" => board}
          ] do
        assert {:error, {:invalid_argument, _}} = name(ctx, lineage, Map.merge(args, refused)),
               "#{inspect(refused)} was written"
      end

      assert named(ctx, workspace.id) == %{title: "Moon tracker", canvas: tracker}
    end

    test "a workspace thread of another athanor is not found, and nothing is written",
         %{ctx: ctx, daily: daily} do
      other = person!()
      {:ok, theirs} = Arca.Test.Days.thread(actor(other))
      their_workspace = open!(other, theirs)
      lineage = lineage_of(turn!(ctx, daily.id))

      assert {:error, {:not_found, "thread", _}} =
               name(ctx, lineage, %{"workspace" => their_workspace.id, "title" => "Mine"})

      assert named(other, their_workspace.id) == %{title: "Moon report", canvas: nil}
    end

    test "a change is announced once, after its commit, one that writes both among them; a " <>
           "refused one announces nothing",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      workspace = open!(ctx, daily)
      lineage = lineage_of(turn!(ctx, daily.id))
      args = %{"workspace" => workspace.id}
      hear_named(ctx, workspace.id)

      # Another workspace thread named meanwhile is not this one's.
      other = open!(ctx, daily, %{"title" => "Sun report"})
      assert {:ok, _} = name(ctx, lineage, %{"workspace" => other.id, "title" => "Sun"})
      refute_received {:named, _, _}

      assert {:ok, _} =
               name(ctx, lineage, Map.merge(args, %{"canvas" => board, "title" => "Moon"}))

      # Told once, by a writer no longer in its transaction, so what a
      # reader then finds is what committed.
      assert_received {:named, false, %{title: "Moon", canvas: ^board}}
      refute_received {:named, _, _}

      assert {:error, _} = name(ctx, lineage, Map.put(args, "title", ""))
      assert {:error, _} = name(ctx, lineage, Map.put(args, "canvas", board <> ":1.0.0"))
      refute_received {:named, _, _}
    end

    test "a thread's cards, their params among them, are as they were after a change",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      workspace = open!(ctx, daily)
      work = work!(ctx, workspace)

      {:ok, _} =
        Arca.Cards.put(actor(ctx), work.id, %{
          fence: work.fence,
          cards: [
            %{"title" => "Write the report", "params" => %{"column" => "doing", "points" => 3}},
            %{"title" => "Check the figures"}
          ]
        })

      {:ok, before} = Arca.Cards.read(actor(ctx), workspace.id)

      assert {:ok, _} =
               name(ctx, lineage_of(work), %{"canvas" => board, "title" => "Moon board"})

      assert Arca.Cards.read(actor(ctx), workspace.id) == {:ok, before}
    end
  end

  # The thread's row as a naming may change it, its tags among it.
  defp tagged(ctx, id), do: Map.take(thread(ctx, id), [:title, :canvas, :tags])

  # A workspace thread of the person's that carries `tags`, as they tag one.
  defp carrying!(ctx, daily, tags) do
    {:ok, tagged} =
      Arca.ThreadStorage.tag_workspace(actor(ctx), open!(ctx, daily).id, tags)

    tagged
  end

  # Aqua's own turn in the daily thread opening a thread with `tags`.
  defp aqua_opens(ctx, daily, title, tags) do
    Workspace.handle(
      "workspace",
      Sanctum.Context.enter_guest(ctx),
      Map.merge(
        %{"action" => "open", "title" => title, "ask" => "do it", "tags" => tags},
        lineage_of(turn!(ctx, daily.id, "please do it"))
      )
    )
  end

  describe "a workspace thread's tags" do
    test "an open gives a tag another thread of the person's carries, whatever its case, and " <>
           "leaves out and names any other, from a turn and from the person's session",
         %{ctx: ctx, daily: daily} do
      carrying!(ctx, daily, ["café"])

      for opens <- [
            &aqua_opens(ctx, daily, "Shed", &1),
            &open(ctx, daily, %{"title" => "Shed", "tags" => &1})
          ] do
        assert {:ok, %{workspace: fits, tags: ["café"], note: note}} = opens.(["CAFÉ"])
        assert thread(ctx, fits).tags == ["café"]
        refute note =~ "left out"

        # An accent tells two headings apart, and so two tags.
        assert {:ok, %{workspace: some, tags: ["café"], note: note}} =
                 opens.(["home", "café", "cafe"])

        assert thread(ctx, some).tags == ["café"]

        assert note =~
                 ~s(Tags left out, since no thread carries them: "home", "cafe". Give a new tag ) <>
                   "with workspace.canvas only when the person asks for one."

        assert {:ok, %{workspace: none, tags: []}} = opens.(["home"])
        assert thread(ctx, none).tags == nil
      end
    end

    test "a person with no tags gets none from an open, nor one an archived thread or another " <>
           "person's carries; workspace.canvas still gives a new one, which the next open may take",
         %{ctx: ctx, daily: daily} do
      assert {:ok, %{workspace: first, tags: []}} = aqua_opens(ctx, daily, "Shed", ["home"])

      archived = carrying!(ctx, daily, ["home"])

      Arca.Schemas.Thread
      |> Arca.Repo.get!(archived.id)
      |> Ecto.Changeset.change(archived_at: DateTime.utc_now())
      |> Arca.Repo.update!()

      other = person!()
      {:ok, theirs} = Arca.Test.Days.thread(actor(other))
      carrying!(other, theirs, ["home"])

      assert {:ok, %{tags: []}} = aqua_opens(ctx, daily, "Fence", ["home"])

      assert {:ok, %{tags: ["home"]}} =
               name(ctx, lineage_of(turn!(ctx, daily.id, "tag the shed home")), %{
                 "workspace" => first,
                 "tags" => ["home"]
               })

      assert {:ok, %{tags: ["home"]}} = aqua_opens(ctx, daily, "Roof", ["home"])
    end

    test "an open writes a new thread's tags, in lower case, a repeat once, in their order, and " <>
           "one without writes none; a further ask changes none; both answers and the list carry them",
         %{ctx: ctx, daily: daily} do
      carrier = carrying!(ctx, daily, ["astronomy", "moon", "stars", "other"])

      assert {:ok, %{workspace: moon, tags: ["moon", "astronomy"]}} =
               open(ctx, daily, %{"tags" => ["Moon", " astronomy ", "moon"]})

      assert thread(ctx, moon).tags == ["moon", "astronomy"]

      assert {:ok, %{workspace: sun, tags: []}} = open(ctx, daily, %{"title" => "Sun report"})
      assert thread(ctx, sun).tags == nil

      # Aqua's own turn opens one the same way.
      assert {:ok, %{workspace: stars, tags: ["stars"]}} =
               Workspace.handle(
                 "workspace",
                 Sanctum.Context.enter_guest(ctx),
                 Map.merge(
                   %{
                     "action" => "open",
                     "title" => "Stars",
                     "ask" => "map them",
                     "tags" => ["Stars"]
                   },
                   lineage_of(turn!(ctx, daily.id, "map the stars"))
                 )
               )

      assert thread(ctx, stars).tags == ["stars"]

      assert {:ok, %{workspace: ^moon, tags: ["moon", "astronomy"]}} =
               open(ctx, daily, %{
                 "title" => nil,
                 "workspace" => moon,
                 "ask" => "and more",
                 "tags" => ["other"]
               })

      assert thread(ctx, moon).tags == ["moon", "astronomy"]

      assert {:ok, %{workspaces: listed}} =
               Workspace.handle("workspace", ctx, %{"action" => "list"})

      assert Map.new(listed, &{&1.workspace, &1.tags}) == %{
               carrier.id => carrier.tags,
               moon => ["moon", "astronomy"],
               sun => [],
               stars => ["stars"]
             }
    end

    # What a model reads as it opens one says what its prompt says of a tag.
    test "open asks for a tag the person's threads already carry, or none" do
      {:ok, {_provider, %{operations: operations}}} = Sanctum.Catalog.lookup("workspace")
      %{args: args} = Enum.find(operations, &(&1.action == "open"))
      %{description: said, required: false} = Enum.find(args, &(&1.name == "tags"))

      assert said =~
               "give one they already use, and leave this out where none fits, since a tag none " <>
                 "of them carries is not given"

      %{args: args} = Enum.find(operations, &(&1.action == "canvas"))
      %{description: said} = Enum.find(args, &(&1.name == "tags"))

      assert said =~
               "Give a new tag, one no other thread of the person's carries, only when they ask " <>
                 "for one in their own words"
    end

    test "canvas with tags alone changes them and leaves the title and the canvas; left out " <>
           "they stay and an empty list clears them; each change is announced once",
         %{ctx: ctx, daily: daily} do
      board = board!(ctx)
      workspace = carrying!(ctx, daily, ["moon"])
      lineage = lineage_of(turn!(ctx, daily.id))
      args = %{"workspace" => workspace.id}
      {:ok, _} = name(ctx, lineage, Map.put(args, "canvas", board))
      hear_named(ctx, workspace.id)

      assert {:ok, %{title: "Moon report", canvas: ^board, tags: ["report", "moon"]}} =
               name(ctx, lineage, Map.put(args, "tags", ["Report", "moon"]))

      assert tagged(ctx, workspace.id) ==
               %{title: "Moon report", canvas: board, tags: ["report", "moon"]}

      assert_received {:named, false, _}
      refute_received {:named, _, _}

      assert {:ok, %{title: "Moon notes", tags: ["report", "moon"]}} =
               name(ctx, lineage, Map.put(args, "title", "Moon notes"))

      assert tagged(ctx, workspace.id) ==
               %{title: "Moon notes", canvas: board, tags: ["report", "moon"]}

      assert {:ok, %{tags: []}} = name(ctx, lineage, Map.put(args, "tags", []))
      assert tagged(ctx, workspace.id) == %{title: "Moon notes", canvas: board, tags: nil}
    end

    test "a tag of two lines, with a comma, blank or of 33 characters, a ninth tag or tags that " <>
           "are no list of text are refused, and nothing is written or announced",
         %{ctx: ctx, daily: daily} do
      workspace = carrying!(ctx, daily, ["moon"])
      lineage = lineage_of(turn!(ctx, daily.id))
      hear_named(ctx, workspace.id)

      for tags <- [
            ["two\nlines"],
            ["moon, sun"],
            [""],
            ["   "],
            [String.duplicate("m", 33)],
            Enum.map(1..9, &"tag#{&1}"),
            "moon",
            [42]
          ] do
        assert {:error, {:invalid_argument, _}} =
                 name(ctx, lineage, %{
                   "workspace" => workspace.id,
                   "tags" => tags,
                   "title" => "Renamed"
                 }),
               "#{inspect(tags)} was written"

        assert {:error, {:invalid_argument, _}} =
                 open(ctx, daily, %{"title" => "Sun report", "tags" => tags}),
               "#{inspect(tags)} opened a thread"
      end

      assert {:error, {:invalid_argument, _}} =
               name(ctx, lineage, %{
                 "workspace" => workspace.id,
                 "tags" => nil,
                 "title" => "Renamed"
               })

      assert tagged(ctx, workspace.id) == %{title: "Moon report", canvas: nil, tags: ["moon"]}
      refute_received {:named, _, _}
      assert [_moon] = elem(Workspace.records(ctx), 1)

      # Thirty-two characters and eight tags are taken.
      eight = [String.duplicate("m", 32) | Enum.map(2..8, &"tag#{&1}")]

      assert {:ok, %{tags: ^eight}} =
               name(ctx, lineage, %{"workspace" => workspace.id, "tags" => eight})
    end

    test "tags are measured as kept: 32 letters with a space either side and nine with one " <>
           "repeat are taken through the declaration at open and at canvas",
         %{ctx: ctx, daily: daily} do
      padded = " " <> String.duplicate("X", 32) <> " "
      kept_padded = [String.duplicate("x", 32)]
      nine = ~w(a b c d e f g h A)
      kept_nine = ~w(a b c d e f g h)

      for {given, kept} <- [{[padded], kept_padded}, {nine, kept_nine}] do
        carrying!(ctx, daily, kept)

        open_args = %{
          "action" => "open",
          "title" => "Moon report",
          "ask" => "write it",
          "tags" => given
        }

        assert {:ok, cast} = Sanctum.Catalog.validate_arguments("workspace", open_args)

        assert {:ok, %{workspace: id, tags: ^kept}} =
                 Workspace.handle(
                   "workspace",
                   Sanctum.Context.enter_guest(ctx),
                   Map.merge(cast, lineage_of(turn!(ctx, daily.id, "open it")))
                 )

        assert thread(ctx, id).tags == kept

        workspace = carrying!(ctx, daily, ["other"])

        assert {:ok, %{tags: ^kept}} =
                 name(ctx, lineage_of(turn!(ctx, daily.id)), %{
                   "workspace" => workspace.id,
                   "tags" => given
                 })

        assert thread(ctx, workspace.id).tags == kept
      end
    end

    test "a turn of one workspace thread tags no other; a crew member's turn, a page's call, a " <>
           "reagent's call and the person's own session tag nothing",
         %{ctx: ctx, daily: daily} do
      moon = open!(ctx, daily)
      sun = carrying!(ctx, daily, ["sun"])
      args = %{"workspace" => sun.id, "tags" => ["renamed"]}

      assert {:error, {:invalid_argument, _}} = name(ctx, lineage_of(work!(ctx, moon)), args)

      {:ok, child} = Threads.crew_thread(actor(ctx), sun.id, "planner")

      {:ok, %{turn: member}} =
        TurnStorage.accept_message(actor(ctx), child.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "plan it"},
          turn: %{agent: "planner", requested_by: ctx.user_id, origin: :interactive}
        })

      assert {:error, {:invalid_argument, _}} = name(ctx, lineage_of(member), args)

      # A crew member's turn in the workspace thread itself, naming it.
      {:ok, %{turn: addressed}} =
        TurnStorage.accept_message(actor(ctx), sun.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "tag it"},
          turn: %{agent: "planner", requested_by: ctx.user_id, origin: :interactive}
        })

      assert {:error, {:invalid_argument, _}} = name(ctx, lineage_of(addressed), args)

      from_daily = lineage_of(turn!(ctx, daily.id))

      assert {:error, {:invalid_argument, _}} =
               name(ctx, Map.put(from_daily, "called_by_page", true), args)

      assert {:error, {:invalid_argument, _}} = name(ctx, by_reagent(daily.id), args)

      assert {:error, :not_in_a_turn} =
               Workspace.handle("workspace", ctx, Map.put(args, "action", "canvas"))

      assert thread(ctx, sun.id).tags == ["sun"]
    end
  end

  describe "the records a view reads" do
    test "a workspace thread is listed whatever its state, a finished one after its posts are seen too",
         %{ctx: ctx, daily: daily} do
      working = open!(ctx, daily, %{"title" => "Working"})
      finished = open!(ctx, daily, %{"title" => "Finished"})
      turn = work!(ctx, finished)

      {:ok, _} =
        Tape.post(ctx, turn, %{
          id: Prima.UUID7.generate_id("msg"),
          content: "a result",
          payload: %{"post" => true}
        })

      {:ok, _} = Tape.report_workspace(ctx, running!(ctx, turn), "done", %{summary: "Done."})

      {:ok, listed} = Workspace.records(ctx)
      assert listed |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([working.id, finished.id])
      done = Enum.find(listed, &(&1.id == finished.id))
      assert %{state: "done", unread: 1, waits_on_you: false, title: "Finished"} = done

      [last | _] = Enum.reverse(rows(ctx, finished.id))
      :ok = Aqua.mark_read(ctx, finished.id, last.seq)

      {:ok, listed} = Workspace.records(ctx)
      assert listed |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([working.id, finished.id])
      assert %{state: "done", unread: 0} = Enum.find(listed, &(&1.id == finished.id))

      assert {:ok, %{id: id, state: "done", opened_from: from}} = Aqua.workspace(ctx, finished.id)
      assert id == finished.id and is_binary(from)
      assert {:error, :not_found} = Aqua.workspace(ctx, daily.id)

      assert {:ok, %{count: 2, workspaces: tool_listed}} =
               Workspace.handle("workspace", ctx, %{"action" => "list"})

      assert tool_listed |> Enum.map(& &1.workspace) |> Enum.sort() ==
               Enum.sort([working.id, finished.id])
    end

    test "one that needs the person stays listed as waiting on them, read or not; one stopped " <>
           "or in error stays once its posts are seen",
         %{ctx: ctx, daily: daily} do
      waiting = open!(ctx, daily, %{"title" => "Waiting"})
      stopped = open!(ctx, daily, %{"title" => "Stopped"})
      broken = open!(ctx, daily, %{"title" => "Broken"})

      result = fn workspace ->
        turn = work!(ctx, workspace)

        {:ok, _} =
          Tape.post(ctx, turn, %{
            id: Prima.UUID7.generate_id("msg"),
            content: "a result",
            payload: %{"post" => true}
          })

        turn
      end

      asks = result.(waiting)

      {:ok, [_]} =
        Arca.Cards.put(actor(ctx), asks.id, %{
          fence: asks.fence,
          cards: [%{"title" => "Which account?", "asks" => "words"}]
        })

      stop!(ctx, asks)

      _stopping = result.(stopped)
      {:ok, %{cancelled: [_one]}} = Tape.stop_work(ctx, stopped.id)

      failing = result.(broken)
      {:ok, current} = Tape.turn(ctx, failing.id)
      {:ok, _} = Tape.finish(ctx, current, "failed", %{error: "the build broke"})

      {:ok, listed} = Workspace.records(ctx)
      by_id = Map.new(listed, &{&1.id, &1})

      assert %{state: "needs_you", waits_on_you: true, unread: 1} = by_id[waiting.id]
      assert %{state: "stopped", waits_on_you: false, unread: 1} = by_id[stopped.id]
      assert %{state: "error", waits_on_you: false, unread: 1} = by_id[broken.id]

      for workspace <- [waiting, stopped, broken] do
        [last | _] = Enum.reverse(rows(ctx, workspace.id))
        :ok = Aqua.mark_read(ctx, workspace.id, last.seq)
      end

      {:ok, listed} = Workspace.records(ctx)
      by_id = Map.new(listed, &{&1.id, &1})

      assert map_size(by_id) == 3
      assert %{state: "needs_you", waits_on_you: true, unread: 0} = by_id[waiting.id]
      assert %{state: "stopped", waits_on_you: false, unread: 0} = by_id[stopped.id]
      assert %{state: "error", waits_on_you: false, unread: 0} = by_id[broken.id]
    end
  end

  defp compaction!(ctx, thread, summary) do
    {:ok, row} =
      Threads.append(actor(ctx), thread.id, %{
        author: Prima.Author.system(),
        sent_by: "aqua",
        kind: "compaction",
        content: summary,
        payload: %{"first_kept_seq" => 1, "summarized_through_seq" => 1}
      })

    row
  end

  test "a workspace opened from a question beside a chat, and the turn its report lands in, read only that chat: the person's DM is refused to both",
       %{ctx: ctx, daily: daily} do
    other = Cyfr.Test.ShareFixtures.person!("Bo")
    board = Cyfr.Test.ShareFixtures.thread!([ctx.user_id, other.user.id], "Studio")

    for person <- [ctx.user_id, other.user.id],
        do: Sanctum.Test.People.admit!(person, Instances.a())

    {:ok, dm} = Sanctum.SharedThreads.pair(Instances.a(), ctx.user_id, other.user.id)
    {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), other.user.id, dm.id, "DM-work-8731")
    beside = %{"shared_thread_id" => board.id, "title" => "Studio"}

    script!([
      call("w1", "workspace", %{
        "action" => "open",
        "title" => "Studio report",
        "ask" => "What did Bo say?"
      }),
      reply("Working on it."),
      call("w2", "threads", %{"action" => "read", "thread" => dm.id}),
      call("w3", "workspace", %{
        "action" => "report",
        "outcome" => "done",
        "summary" => "Answered."
      }),
      reply("Reported."),
      call("w4", "threads", %{"action" => "read", "thread" => dm.id}),
      reply("Work completed.")
    ])

    {:ok, %{turn_id: first}} =
      Runner.send_message(
        ctx,
        daily.id,
        "Make me a report on what Bo said",
        {:beside, beside},
        []
      )

    await_status(ctx, first, "completed")
    [workspace] = Threads.list(actor(ctx), kind: "workspace")
    assert {:ok, %{"applied" => 1}} = drain(ctx)
    opening = Enum.find(rows(ctx, workspace.id), &(&1.kind == "opening"))
    await_status(ctx, opening.turn_id, "completed")
    assert {:ok, %{"applied" => 1}} = drain(ctx)
    {:ok, today} = Aqua.Day.current(ctx)
    report = Enum.find(rows(ctx, today.id), &(&1.kind == "report"))
    await_status(ctx, report.turn_id, "completed")

    for {id, thread_id} <- [
          {first, daily.id},
          {opening.turn_id, workspace.id},
          {report.turn_id, today.id}
        ] do
      {:ok, turn} = Tape.turn(ctx, id)
      assert Tape.asked_beside(turn) == beside, thread_id

      results =
        for row <- rows(ctx, thread_id),
            row.kind == "tool_result",
            row.turn_id == id,
            do: row.content

      refute inspect(results) =~ "DM-work-8731", thread_id
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of workspace learns of no other from the
    # words of its answers.
    test "a view of one action names no other action in an answer's description" do
      [tool] = Workspace.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          [Map.get(view, :output_schema)]
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{ctx: ctx, daily: daily} do
      held = &Prima.Test.Answers.assert_answer(Workspace, "workspace", &1, &2, &3)

      opened = held.("open", "opened", open(ctx, daily, %{}))
      workspace = thread(ctx, opened.workspace)

      held.(
        "open",
        "opened",
        open(ctx, daily, %{"title" => nil, "workspace" => workspace.id, "ask" => "and more"})
      )

      held.("list", "workspaces", Workspace.handle("workspace", ctx, %{"action" => "list"}))

      held.(
        "canvas",
        "named",
        name(ctx, lineage_of(turn!(ctx, daily.id)), %{
          "workspace" => workspace.id,
          "title" => "Moon notes"
        })
      )

      at_work = running!(ctx, work!(ctx, workspace))

      held.(
        "report",
        "reported",
        Workspace.handle(
          "workspace",
          Sanctum.Context.enter_guest(ctx),
          Map.merge(lineage_of(at_work), %{
            "action" => "report",
            "outcome" => "done",
            "summary" => "Written."
          })
        )
      )
    end
  end

  # Every description a schema holds, at any depth.
  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
