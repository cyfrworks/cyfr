# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.FacadeTest do
  @moduledoc """
  The assistant's door for callers outside it is an exact roster: an
  entry added without a roster change fails here. Each group of entries
  answers what the internal it names answers.
  """

  use ExUnit.Case, async: true

  alias Cyfr.Test.Instances

  @roster [
    action_title: 2,
    # The crew's avatars: a part added, its bound, faces, and what one is
    # chosen from.
    add_avatar_part: 5,
    agent_crew_type: 0,
    agent_file_path: 1,
    agent_soul_type: 0,
    agent_tools_check: 1,
    asked_beside: 2,
    attachment_blob_path: 3,
    attachment_limits: 0,
    attachment_refs: 1,
    attachments_as_kept: 2,
    avatar_part_bound: 0,
    brain_options: 2,
    bring_in_pack: 4,
    browser_turned_off: 0,
    card_titles: 2,
    cards_counts: 2,
    # Whether a program's last check asked a model.
    checked_for?: 2,
    copy_scroll: 3,
    describe_note_result: 1,
    download_pack: 2,
    faces: 3,
    first_pack: 0,
    known_program: 2,
    mark_read: 3,
    # Whether a program's list is asked for the name of a model in use.
    model_named?: 2,
    model_status: 2,
    models: 1,
    models: 2,
    nothing_known: 0,
    offered_pack_sheet: 2,
    offered_share: 2,
    offerings: 3,
    pack_archive_bound: 0,
    pack_dir: 1,
    pack_sheet: 4,
    packs: 1,
    participants: 0,
    pin_max_bytes: 0,
    pinned_note_page: 1,
    program_listing: 2,
    providers: 1,
    put_reading: 3,
    request?: 1,
    roster: 1,
    scroll_view: 3,
    # The model a check of a program asks.
    selected_model: 2,
    selected_model: 3,
    share_offer: 1,
    # A key as CYFR's own shipped definition declares it, for the one-field
    # paste on Aqua's page (`Aqua.Models.shipped_key/2`): its name, field
    # and hosts, or `:not_shipped`. It reads the seed and the brain's
    # installed release; nothing of a stored key.
    shipped_key: 2,
    # Whether a brain's program is known signed out; not asked yet is no.
    signed_out?: 1,
    skill: 2,
    skill_bound: 0,
    steps: 2,
    steps: 3,
    stop_ends?: 2,
    stream_abandoned: 2,
    stream_activity: 1,
    stream_add: 2,
    stream_advance: 2,
    stream_landed: 2,
    stream_new: 0,
    stream_put_activity: 2,
    stream_texts: 1,
    strip_attachment_name: 1,
    switch_pack: 3,
    sync_seeds: 1,
    tell_day: 1,
    thread_canvas: 2,
    # The crew member a thread names for its Aqua to run on.
    thread_member: 2,
    thread_state: 3,
    threads: 2,
    today: 1,
    tool_title: 1,
    turn_reachable?: 2,
    # Why a brain's status takes no job, or `:ready`.
    unready: 1,
    virtual_tool_catalog: 0,
    wardrobe: 3,
    watch_program: 2,
    workspace: 2,
    workspace_thread: 2,
    workspace_threads: 1
  ]

  test "the root answers exactly its roster" do
    exported =
      Aqua.__info__(:functions)
      |> Enum.reject(fn {name, _arity} -> name in [:__info__, :module_info] end)
      |> Enum.sort()

    assert exported == @roster
  end

  test "the brains a setup offers are Aqua.Models'" do
    outside = Sanctum.Context.build(instance: Instances.a(), user_id: "usr_outside", via: :screen)

    assert Aqua.providers(outside) == Aqua.Models.providers(outside)
    assert {:error, :forbidden} = Aqua.providers(outside)
  end

  test "a tool family reads as its declared title, a virtual tool as its family's" do
    assert Aqua.tool_title("notes") == "Notes"
    assert Aqua.tool_title("files") == Sanctum.VirtualTools.table()["files"].title
    assert Aqua.tool_title("no-such-tool") == "no-such-tool"
  end

  test "attachment bounds and names are Aqua.Attachments'" do
    assert Aqua.attachment_limits() == Aqua.Attachments.limits()
    assert Aqua.strip_attachment_name("a\u0000b\nc.txt") == "abc.txt"

    ref = %{"filename" => "a.txt", "stored_name" => "0-a.txt"}
    assert {:ok, path} = Aqua.attachment_blob_path("thr_1", "msg_1", ref)
    assert {:ok, ^path} = Aqua.Attachments.blob_path("thr_1", "msg_1", ref)
    assert :error = Aqua.attachment_blob_path("thr_1", "msg_1", %{"filename" => "a.txt"})

    # A row that holds no file reads no storage and answers none.
    row = %Arca.Schemas.Message{id: "msg_1", thread_id: "thr_1", payload: nil}
    ctx = Sanctum.TestContext.local()
    assert Aqua.attachments_as_kept(ctx, row) == Aqua.Attachments.as_kept(ctx, row)
    assert Aqua.attachments_as_kept(ctx, row) == []
  end

  test "the virtual catalog is Prima's" do
    assert Aqua.virtual_tool_catalog() == Sanctum.VirtualTools.action_kinds()
    assert Aqua.virtual_tool_catalog() == Aqua.Hands.list_for_panel()
  end

  test "Aqua's own actions read as what each does" do
    {:ok, {_module, %{operations: operations}}} = Map.fetch(Sanctum.Catalog.operations(), "aqua")
    titles = Map.new(operations, &{&1.action, Aqua.action_title("aqua", &1.action)})

    assert titles == %{
             "list" => "List Aqua, its crew and its guides",
             "get" => "Read Aqua, a crew member or a guide",
             "create" => "Add a crew member",
             "update" => "Change Aqua or a crew member",
             "delete" => "Remove a crew member",
             "reset" => "Restore Aqua's shipped files",
             "status" => "Where each of Aqua's files came from",
             "skill_list" => "List scrolls",
             "skill_get" => "Read a scroll",
             "skill_create" => "Write a new scroll",
             "skill_update" => "Change a scroll",
             "skill_file" => "Write a file beside a scroll",
             "skill_delete" => "Remove a scroll",
             "skill_pack" => "Offer a pack from a GitHub repository",
             "share_offer" => "Offer to share a tincture",
             "wait" => "Wait until a time"
           }
  end

  test "a permission reads by the words its action is declared with, never its id" do
    {:ok, {_module, %{operations: operations}}} = Map.fetch(Sanctum.Catalog.operations(), "notes")
    %{description: words} = Enum.find(operations, &(&1.action == "pin"))
    assert Aqua.action_title("notes", "pin") == words
    assert Aqua.action_title("files", "read") == "Files: read"

    for {tool, actions} <- Aqua.virtual_tool_catalog(), {action, _kind} <- actions do
      refute Aqua.action_title(tool, action) == "#{tool}.#{action}"
    end
  end

  test "the pinned page's bound and a note's result words are Aqua.Notes'" do
    assert Aqua.pin_max_bytes() == Aqua.Notes.pin_max_bytes()

    assert Aqua.describe_note_result(:not_a_write) == nil
  end

  test "a stream kept through the facade is the one Aqua.Loop.Stream keeps" do
    delta = %{
      fence: 2,
      source: "soul",
      step_id: "stp_1",
      ordinal: 0,
      seq: {1, 1},
      text: "hello",
      role: "soul"
    }

    through_facade =
      Aqua.stream_new()
      |> Aqua.stream_advance(2)
      |> Aqua.stream_add(delta)
      |> Aqua.stream_add(%{delta | seq: {1, 2}, text: " there"})

    assert [%{step_id: "stp_1", text: "hello there"}] = Aqua.stream_texts(through_facade)

    marker = %{fence: 2, source: "soul", step_id: "stp_1", ordinal: 0}

    assert Aqua.stream_abandoned(through_facade, marker) ==
             Aqua.Loop.Stream.abandoned(through_facade, marker)

    assert Aqua.stream_texts(Aqua.stream_abandoned(through_facade, marker)) == []

    assert Aqua.stream_landed(through_facade, %{kind: "note"}) == through_facade

    calls = %{fence: 2, entries: [%{tool: "Bash", status: :running, details: []}]}
    kept = Aqua.stream_put_activity(through_facade, calls)

    assert Aqua.stream_activity(kept) == calls.entries
  end
end
