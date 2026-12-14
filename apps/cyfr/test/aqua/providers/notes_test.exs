# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.NotesTest.Staging do
  @moduledoc false
  # A storage cap that runs what a test planted before it answers, which
  # guards itself to act once. `Arca.Storage.stage/3` asks it while a
  # note's bytes are staged, before the publication's transaction, so what
  # is planted lands in that window. The test plants it through
  # `Prima.Test.Env`, which restores it.
  @behaviour Prima.Caps

  @impl Prima.Caps
  def check_counted(_actor, _key, _count), do: :ok

  @impl Prima.Caps
  def check_storage(_actor, _incoming) do
    case :persistent_term.get({__MODULE__, :once}, nil) do
      nil -> :ok
      between -> between.()
    end

    :ok
  end
end

defmodule Aqua.Providers.NotesTest do
  # Notes are not the transcript. These pin the difference, and the rule
  # that makes "whose notes" a fact about where you are rather than an
  # argument: a note lands in the athanor in focus.
  use ExUnit.Case, async: false

  alias Aqua.Providers.Notes, as: Tool
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "notes_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    n = System.unique_integer([:positive])

    {:ok, u} =
      Sanctum.Test.People.linked(%{id: "local|idp|note-#{n}", provider: "local"})

    user = u.id

    # The person works in their own athanor, the one their admission made.
    mine = Sanctum.Test.People.athanor!(u)
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: user, athanor_id: mine.id}

    # Another person, working in their own athanor.
    {:ok, o} =
      Sanctum.Test.People.linked(%{id: "local|idp|note-other-#{n}", provider: "local"})

    theirs = Sanctum.Test.People.athanor!(o)
    other = %{Sanctum.TestContext.local(:prism) | user_id: o.id, athanor_id: theirs.id}
    {:ok, ctx: ctx, other: other, mine: mine, theirs: theirs}
  end

  defp call(ctx, args), do: Tool.handle("notes", ctx, args)

  # A chain authority granting exactly `pairs`, the shape a manifest's
  # `caps.tools` builds (`Sanctum.Authority.Manifest`).
  defp granting(pairs) do
    node = "r:local.assistant"
    tools = pairs |> Enum.map(fn {tool, action} -> "#{tool}.#{action}" end) |> Enum.sort()

    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
              "max_concurrent_tasks" => 10
            },
            "edges" => %{"@ingress" => %{"tools" => tools}}
          }
        }
      })

    {:ok, auth} =
      Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:notes"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # A reagent run's in-chain call comes from a real execution's attempt,
  # which the host names in its lineage: its parent, its root and the
  # attempt, and no turn.
  defp in_chain(ctx, args, auth) do
    Sanctum.Gate.call_in_chain("notes", Context.enter_guest(ctx), args, auth,
      lineage: Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth})
    )
  end

  # A turn's call, with the turn's lineage, which the gate admits only
  # while the turn runs at its fence.
  defp in_turn(ctx, lineage, args) do
    Sanctum.Gate.call_in_turn("notes", Context.enter_guest(ctx), args, lineage: lineage)
  end

  # The lineage the host stamps on a call the turn makes.
  defp lineage_of(turn),
    do: %{
      turn_id: turn.id,
      fence: turn.fence,
      step_id: "step_of_#{turn.id}",
      thread_id: turn.thread_id
    }

  test "a note lands in the athanor you are working in, and nowhere else", %{
    ctx: ctx,
    other: other,
    mine: mine,
    theirs: theirs
  } do
    {:ok, kept} = call(ctx, %{"action" => "keep", "name" => "decided", "content" => "Lisbon"})
    assert kept.athanor_id == mine.id

    {:ok, at_theirs} =
      call(other, %{"action" => "keep", "name" => "flight", "content" => "BA117"})

    assert at_theirs.athanor_id == theirs.id

    # Where you are is what you see.
    assert {:ok, %{notes: [%{name: "decided"}]}} = call(ctx, %{"action" => "list"})
    assert {:ok, %{notes: [%{name: "flight"}]}} = call(other, %{"action" => "list"})
    refute theirs.id == mine.id
  end

  test "keeping under a name that exists replaces it, and says so", %{ctx: ctx} do
    assert {:ok, %{kept: "decided", replaced: false}} =
             call(ctx, %{"action" => "keep", "name" => "decided", "content" => "Lisbon"})

    assert {:ok, %{kept: "decided", replaced: true}} =
             call(ctx, %{"action" => "keep", "name" => "decided", "content" => "Porto"})

    assert {:ok, %{content: "Porto"}} = call(ctx, %{"action" => "read", "name" => "decided"})
    assert {:ok, %{notes: [_]}} = call(ctx, %{"action" => "list"})
  end

  test "forgetting removes it", %{ctx: ctx} do
    {:ok, _} = call(ctx, %{"action" => "keep", "name" => "temp", "content" => "x"})
    {:ok, %{forgot: "temp"}} = call(ctx, %{"action" => "forget", "name" => "temp"})

    assert {:ok, %{notes: []}} = call(ctx, %{"action" => "list"})

    assert {:error, {:not_found, "note", "temp"}} =
             call(ctx, %{"action" => "read", "name" => "temp"})

    assert {:error, {:not_found, "note", "temp"}} =
             call(ctx, %{"action" => "forget", "name" => "temp"})
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of notes declares what it answers" do
      assert Enum.all?(Tool.definition().operations, &match?([_ | _], &1.answers))
    end

    # A caller shown one action of notes learns of no other from what its
    # answers say of themselves.
    test "a view of one action names no other action in an answer's words" do
      tool = Tool.definition()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> Jason.encode!()
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Tool, "notes", &1, &2, &3)
      call = &call(ctx, Map.put(&2, "action", &1))

      held.("keep", "kept", call.("keep", %{"name" => "flight", "content" => "BA117"}))
      held.("keep", "kept", call.("keep", %{"name" => "flight", "content" => "BA118"}))
      held.("read", "note", call.("read", %{"name" => "flight"}))
      held.("read", "note", call.("read", %{"name" => "about-you"}))

      held.(
        "pin",
        "pinned",
        call.("pin", %{"name" => "about-you", "content" => "A trip.", "revision" => 0})
      )

      {:ok, %{revision: revision}} = call.("read", %{"name" => "about-you"})

      held.(
        "pin",
        "cleared",
        call.("pin", %{"name" => "about-you", "content" => "", "revision" => revision})
      )

      held.("keep", "kept", call.("keep", %{"name" => "hotel", "content" => "The Ritz"}))
      assert %{more: true, next: "flight"} = held.("list", "page", call.("list", %{"limit" => 1}))
      assert %{more: false, next: nil} = held.("list", "page", call.("list", %{}))
      held.("search", "matches", call.("search", %{"query" => "ritz"}))
      held.("search", "matches", call.("search", %{"query" => "a", "limit" => 1}))
      held.("forget", "forgot", call.("forget", %{"name" => "flight"}))
    end

    # A keep's receipt, read where a turn's step is named, reads only what
    # its entry requires.
    test "a keep's least receipt names the note it kept" do
      [tool] = Tool.tools()
      op = Enum.find(tool.operations, &(&1.action == "keep"))
      answer = Prima.Operation.example_answer(op, "kept", :least)
      assert Aqua.describe_note_result(answer) == "📝 Kept a note: #{answer.kept}"
    end
  end

  test "a pinned page is short, and pinning nothing clears it", %{ctx: ctx} do
    {:ok, %{pinned: "about-you"}} =
      call(ctx, %{
        "action" => "pin",
        "name" => "about-you",
        "content" => "We are planning a trip.",
        "revision" => 0
      })

    assert {:ok, %{content: "We are planning a trip.", revision: read}} =
             call(ctx, %{"action" => "read", "name" => "about-you"})

    # Over the cap is refused, never truncated — a page read into every
    # turn is trimmed by a person, not by the tool.
    long = String.duplicate("x", Aqua.Notes.pin_max_bytes() + 1)

    assert {:error, {:invalid_argument, msg}} =
             call(ctx, %{
               "action" => "pin",
               "name" => "about-you",
               "content" => long,
               "revision" => read
             })

    assert msg =~ "bytes"

    assert {:ok, %{content: "We are planning a trip."}} =
             call(ctx, %{"action" => "read", "name" => "about-you"})

    {:ok, %{cleared: "about-you"}} =
      call(ctx, %{"action" => "pin", "name" => "about-you", "content" => "  ", "revision" => read})

    # Cleared, the pinned page reads empty again, as before it was written.
    assert {:ok, %{name: "about-you", content: "", revision: 0}} =
             call(ctx, %{"action" => "read", "name" => "about-you"})

    # Only the pinned name takes a pin.
    assert {:error, {:invalid_argument, msg}} =
             call(ctx, %{
               "action" => "pin",
               "name" => "flight",
               "content" => "BA117",
               "revision" => 0
             })

    assert msg =~ "about-you"
  end

  test "pinned names are protected from keep and forget", %{ctx: ctx} do
    {:ok, _} =
      call(ctx, %{
        "action" => "pin",
        "name" => "about-you",
        "content" => "A trip.",
        "revision" => 0
      })

    assert {:error, {:invalid_argument, msg}} =
             call(ctx, %{"action" => "keep", "name" => "about-you", "content" => "overwrite"})

    assert msg =~ "pin"

    assert {:error, {:invalid_argument, msg}} =
             call(ctx, %{"action" => "forget", "name" => "about-you"})

    assert msg =~ "pin"

    assert {:ok, %{content: "A trip."}} = call(ctx, %{"action" => "read", "name" => "about-you"})
  end

  test "a note carries who kept it and when, and the body is only the body", %{ctx: ctx} do
    {:ok, _} = call(ctx, %{"action" => "keep", "name" => "decided", "content" => "Lisbon\n"})

    assert {:ok, note} = call(ctx, %{"action" => "read", "name" => "decided"})
    assert note.content == "Lisbon"
    assert note.kept_by == ctx.user_id
    assert {:ok, _, 0} = DateTime.from_iso8601(note.kept_at)
    assert is_nil(note.thread)
    assert is_nil(note.execution)
  end

  test "search finds a note by content or name", %{ctx: ctx} do
    {:ok, _} =
      call(ctx, %{"action" => "keep", "name" => "decided", "content" => "We go to Lisbon in May."})

    {:ok, _} =
      call(ctx, %{"action" => "keep", "name" => "porto-hotel", "content" => "Booked, room 4."})

    assert {:ok, %{matches: [%{name: "decided", snippet: "We go to Lisbon in May."}]}} =
             call(ctx, %{"action" => "search", "query" => "lisbon"})

    # A name matches too, and the snippet is then the first line.
    assert {:ok, %{matches: [%{name: "porto-hotel", snippet: "Booked, room 4."}]}} =
             call(ctx, %{"action" => "search", "query" => "PORTO"})
  end

  test "a guest cannot name the root; a chain reaches the tool, interactively" do
    # `Arca.Storage`'s layout gives `notes/` no guest name, so a WASM guest
    # cannot write to it as a path. The tool is what a chain reaches — by
    # proposing, and a person clicking — and the credential gate is the
    # same on both planes.
    refute Map.has_key?(Arca.Storage.guest_scopes(), "notes")
    assert "notes" in Arca.Storage.tenant_roots()

    for {name, spec} <- Tool.definition().annotations.actions do
      assert spec.planes == [:external, :in_chain], "#{name} is not reachable from a chain"
      assert spec.consent == :interactive, "#{name} is reachable by a standing credential"
    end
  end

  test "a turn's call keeps a note from inside the chain, kept by Aqua, and only a signed-in session's chain may",
       %{ctx: ctx, mine: mine} do
    auth = granting([{"notes", "keep"}, {"notes", "read"}])

    # What the model wrote as provenance — ignored in a chain: the host
    # stamps the turn and its thread as lineage, and those are the only
    # provenance the tool records there. The guest's own lineage keys are
    # dropped before the stamp.
    args = %{
      "action" => "keep",
      "name" => "decided",
      "content" => "Lisbon",
      "thread" => "forged",
      "execution" => "forged",
      "thread_id" => "forged",
      "root_execution_id" => "forged"
    }

    {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
    turn = running!(ctx, daily)

    # The person's own session, now guest-planed by the turn: the plane is
    # not asked again, the surface is.
    assert {:ok, %{kept: "decided", athanor_id: id}} =
             in_turn(ctx, lineage_of(turn), args)

    assert id == mine.id

    assert {:ok, %{thread: thread, execution: execution, kept_by: kept_by}} =
             in_chain(ctx, %{"action" => "read", "name" => "decided"}, auth)

    # A note a turn keeps names Aqua as its keeper, as its pin does, and no
    # execution: a turn is none.
    assert thread == daily.id and execution == nil
    assert kept_by == Prima.Author.agent()

    # A lineage that names a thread no open turn of it answers for keeps
    # nothing.
    unheld = %{lineage_of(turn) | thread_id: "thread_1"}

    assert {:error, :not_in_a_turn} =
             in_turn(ctx, unheld, %{args | "name" => "unheld"})

    assert {:error, {:not_found, "note", "unheld"}} = Aqua.Notes.read(ctx, "unheld")

    # A reagent's chain, whose lineage names no thread: the forged values
    # are still not recorded, the execution kept is the calling run's.
    assert {:ok, _} = in_chain(ctx, %{args | "name" => "bare"}, auth)

    # A chain whose lineage names no thread keeps it as the person it runs
    # for.
    assert {:ok, %{thread: nil, execution: execution, kept_by: bare_by}} =
             in_chain(ctx, %{"action" => "read", "name" => "bare"}, auth)

    assert String.starts_with?(execution, "exec_")
    assert bare_by == ctx.user_id

    # The same reagent started by a key or a schedule is refused inside the
    # chain exactly as it is at the door — the call was a session's.
    for method <- [:api_key, :scheduled] do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, ^method}}
              }} =
               in_chain(%{ctx | auth_method: method}, args, auth)
    end

    # And the door still refuses the guest plane outright — before the
    # surface is even consulted.
    assert {:error, %Prima.Refusal{stage: :admission, reason: {:guest_plane_call, "notes"}}} =
             Sanctum.Gate.call_external("notes", Context.enter_guest(ctx), args)

    # A chain whose authority predates the notes actions is denied before
    # the tool is reached, legibly.
    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              class: :forbidden,
              reason: {:invoke_denied, :tool_not_granted},
              message: "Denied by chain authority: " <> _
            }} = in_chain(ctx, args, granting([{"notes", "read"}]))
  end

  # The pinned page is a slot, not a note: left out after the page was
  # cut, a page held one fewer note than its limit and a note past it
  # was never offered.
  test "a list leaves the pinned page out before it counts the page", %{ctx: ctx} do
    {:ok, _} =
      call(ctx, %{"action" => "pin", "name" => "about-you", "content" => "Me.", "revision" => 0})

    for name <- ~w(a1 b1),
        do: {:ok, _} = call(ctx, %{"action" => "keep", "name" => name, "content" => "x"})

    assert {:ok, %{notes: notes, more: false, next: nil}} =
             call(ctx, %{"action" => "list", "limit" => 2})

    assert Enum.map(notes, & &1.name) == ["a1", "b1"]
  end

  # The command line asks for the name typed before it, and the Aqua page
  # shows the owner's sentence: forget declares what it destroys, and its
  # answer names what went.
  test "forget declares what it destroys and answers what went", %{ctx: ctx} do
    {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), "notes")
    forget = Enum.find(meta.operations, &(&1.action == "forget"))

    assert %{destroys: "name", words: %{title: "Forget the note", sentence: sentence}} = forget
    assert sentence =~ "cannot be brought back"

    {:ok, _} = call(ctx, %{"action" => "keep", "name" => "plan", "content" => "x"})
    assert {:ok, %{forgot: "plan"}} = call(ctx, %{"action" => "forget", "name" => "plan"})
  end

  test "list and search answer pages", %{ctx: ctx} do
    for prefix <- ~w(e m),
        n <- 1..3,
        do:
          {:ok, _} =
            call(ctx, %{"action" => "keep", "name" => "#{prefix}#{n}", "content" => "lisbon #{n}"})

    # Names sorted; a page of two, then the next page from its cursor (the
    # last name shown), and so on — no overlap, nothing skipped.
    {:ok, %{notes: page1, more: true, next: "e2" = cursor1}} =
      call(ctx, %{"action" => "list", "limit" => 2})

    assert Enum.map(page1, & &1.name) == ["e1", "e2"]

    {:ok, %{notes: page2, more: true, next: "m1" = cursor2}} =
      call(ctx, %{"action" => "list", "limit" => 2, "after" => cursor1})

    assert Enum.map(page2, & &1.name) == ["e3", "m1"]

    {:ok, %{notes: page3, more: false, next: nil}} =
      call(ctx, %{"action" => "list", "limit" => 2, "after" => cursor2})

    assert Enum.map(page3, & &1.name) == ["m2", "m3"]

    # A search pages the same way, and reads no note past its page.
    {:ok, %{matches: hits, more: true, next: cursor}} =
      call(ctx, %{"action" => "search", "query" => "lisbon", "limit" => 4})

    assert length(hits) == 4

    {:ok, %{matches: rest, more: false}} =
      call(ctx, %{"action" => "search", "query" => "lisbon", "after" => cursor})

    assert Enum.map(rest, & &1.name) == ["m2", "m3"]

    # A cursor is a name a page answered; an empty one is refused.
    assert {:error, {:invalid_argument, msg}} = call(ctx, %{"action" => "list", "after" => ""})

    assert msg =~ "cursor"
  end

  test "a pinned page is the athanor's own", %{ctx: ctx, other: other} do
    assert {:ok, %{pinned: "about-you"}} =
             call(ctx, %{
               "action" => "pin",
               "name" => "about-you",
               "content" => "Prefers mornings.",
               "revision" => 0
             })

    assert {:ok, %{name: "about-you", content: "Prefers mornings."}} = Aqua.Notes.pinned(ctx)
    assert :none = Aqua.Notes.pinned(other)
  end

  # A device's pin, at the door, names the revision it read as a turn's
  # does: one that names none is refused, at the declaration and at the
  # owner alike, and the page stands.
  test "a pin at the door that names no revision is refused and writes nothing", %{ctx: ctx} do
    {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Likes ramen.")
    unread = %{"action" => "pin", "name" => "about-you", "content" => "Prefers mornings."}

    assert {:error, {:invalid_argument, "Missing required field: revision"}} =
             Sanctum.Catalog.validate_arguments("notes", unread)

    assert {:error, {:invalid_argument, message}} = call(ctx, unread)
    assert message =~ "names, as revision, the revision of the page it read"

    assert {:ok, %{content: "Likes ramen."}} = Aqua.Notes.read(ctx, "about-you")
  end

  test "a person's save during a turn stands: the turn's pin over the page it read, or over none, " <>
         "is refused and writes nothing, and one over the page read again writes it",
       %{ctx: ctx} do
    {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Likes ramen.")

    # The turn's prompt shows the page with the revision it stands at.
    composed = Aqua.Prompt.compose(ctx, agent: %{"prompt" => "", "tool_policy" => %{}})
    [_, read] = Regex.run(~r/### Pinned: about-you \(revision (\d+)\)/, composed.text)
    read = String.to_integer(read)

    # The person saves the page on the Aqua page while the turn works.
    assert {:ok, %{pinned: "about-you"}} =
             call(ctx, %{
               "action" => "pin",
               "name" => "about-you",
               "content" => "Likes ramen; vegetarian since May.",
               "revision" => read
             })

    {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
    turn = running!(ctx, daily)

    pin = fn args ->
      call(
        Context.enter_guest(ctx),
        Map.merge(
          %{
            "action" => "pin",
            "name" => "about-you",
            "content" => "Likes ramen.\nPrefers mornings.",
            "thread_id" => daily.id,
            "turn_id" => turn.id,
            "fence" => turn.fence
          },
          args
        )
      )
    end

    # A pin that names no revision, and one over the revision the turn read.
    assert {:error, {:invalid_argument, unread}} = pin.(%{})
    assert unread =~ "revision"
    assert {:error, {:conflict, moved}} = pin.(%{"revision" => read})
    assert moved =~ "Read it again with notes.read"

    assert {:ok, %{content: "Likes ramen; vegetarian since May.", kept_by: by, revision: now}} =
             Aqua.Notes.read(ctx, "about-you")

    assert by == ctx.user_id and now == read + 1

    # Read again, the turn writes over what the person wrote.
    assert {:ok, %{pinned: "about-you"}} =
             pin.(%{"revision" => now, "content" => "Vegetarian since May.\nPrefers mornings."})

    assert {:ok, %{content: "Vegetarian since May.\nPrefers mornings.", kept_by: "aqua"}} =
             Aqua.Notes.read(ctx, "about-you")
  end

  # A running turn under its athanor's standing, as the loop starts one.
  defp running!(ctx, thread) do
    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "draw the moon"},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    turn
  end

  describe "a turn's page under its fence" do
    setup do
      installed = Prima.Caps.impl!()
      on_exit(fn -> Prima.Caps.install!(installed) end)
      Prima.Caps.install!(Aqua.Providers.NotesTest.Staging)
      :ok
    end

    test "a pin admitted before its turn loses the fence publishes nothing", %{ctx: ctx} do
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
      turn = running!(ctx, daily)
      parent = self()

      # The turn is superseded while the page's bytes are staged, after the
      # gate admitted the call and before the publication commits.
      once = :atomics.new(1, [])

      Prima.Test.Env.put_persistent_term({Aqua.Providers.NotesTest.Staging, :once}, fn ->
        if :atomics.compare_exchange(once, 1, 0, 1) == :ok do
          assert {:ok, _} = Aqua.Tape.supersede(ctx, turn)
          send(parent, :superseded_before_publication)
        end
      end)

      result =
        in_turn(
          ctx,
          lineage_of(turn),
          %{
            "action" => "pin",
            "name" => "about-you",
            "content" => "stale owner's page",
            "revision" => 0
          }
        )

      assert_received :superseded_before_publication
      assert {:ok, fresh} = Aqua.Tape.turn(ctx, turn.id)
      assert fresh.fence > turn.fence
      assert {:error, _refused} = result
      assert :none = Aqua.Notes.pinned(ctx)
    end

    test "a turn that lost its fence clears no page", %{ctx: ctx} do
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Likes ramen.")
      {:ok, %{revision: read}} = Aqua.Notes.read(ctx, "about-you")
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
      turn = running!(ctx, daily)
      assert {:ok, _} = Aqua.Tape.supersede(ctx, turn)

      assert {:error, {:declined, :superseded}} =
               Aqua.Notes.pin(ctx, "about-you", "", [],
                 revision: read,
                 verify: fn -> Aqua.Tape.hold(ctx, turn) end
               )

      assert {:ok, %{content: "Likes ramen."}} = Aqua.Notes.pinned(ctx)
    end
  end

  describe "a write from a turn that ended" do
    # The turn ends as the gate admits the call, before its handler runs.
    defp ended_on_admission!(ctx, turn, action) do
      handler = "notes-ended-#{System.unique_integer([:positive])}"
      parent = self()
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :admitted],
          fn _event, _measure, meta, _config ->
            if meta.tool == "notes" and meta.action == action do
              :telemetry.detach(handler)
              assert {:ok, _} = Aqua.Tape.finish(ctx, turn, "cancelled")
              send(parent, :ended_on_admission)
            end
          end,
          nil
        )
    end

    defp pin_args(content, revision),
      do: %{
        "action" => "pin",
        "name" => "about-you",
        "content" => content,
        "revision" => revision
      }

    test "an ended turn cannot be treated as a chain with no turn", %{ctx: ctx} do
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
      turn = running!(ctx, daily)
      assert {:ok, _} = Aqua.Tape.finish(ctx, turn, "cancelled")

      assert {:error, _} =
               in_turn(ctx, lineage_of(turn), pin_args("after ending", 0))

      assert :none = Aqua.Notes.pinned(ctx)
    end

    test "a turn ended after admission cannot publish a pin", %{ctx: ctx} do
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
      turn = running!(ctx, daily)
      ended_on_admission!(ctx, turn, "pin")

      assert {:error, _} =
               in_turn(ctx, lineage_of(turn), pin_args("after ending", 0))

      assert_received :ended_on_admission
      assert :none = Aqua.Notes.pinned(ctx)
    end

    test "a turn ended after admission cannot clear the page", %{ctx: ctx} do
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Keep this page")
      {:ok, %{revision: revision}} = Aqua.Notes.read(ctx, "about-you")
      turn = running!(ctx, daily)
      ended_on_admission!(ctx, turn, "pin")

      assert {:error, _} =
               in_turn(ctx, lineage_of(turn), pin_args("", revision))

      assert_received :ended_on_admission
      assert {:ok, %{content: "Keep this page"}} = Aqua.Notes.pinned(ctx)
    end

    test "a note a turn keeps is not kept once that turn ended, before its call or after its admission",
         %{ctx: ctx} do
      args = %{"action" => "keep", "name" => "late", "content" => "kept late"}
      {:ok, daily} = Arca.Test.Days.thread(Context.actor(ctx))

      turn = running!(ctx, daily)
      assert {:ok, _} = Aqua.Tape.finish(ctx, turn, "cancelled")
      assert {:error, _} = in_turn(ctx, lineage_of(turn), args)

      turn = running!(ctx, daily)
      ended_on_admission!(ctx, turn, "keep")
      assert {:error, _} = in_turn(ctx, lineage_of(turn), args)
      assert_received :ended_on_admission

      assert {:error, {:not_found, "note", "late"}} = Aqua.Notes.read(ctx, "late")
    end

    test "a call at the door, with no chain, still writes the page and keeps a note", %{ctx: ctx} do
      assert {:ok, %{pinned: "about-you"}} = call(ctx, pin_args("Prefers mornings.", 0))
      assert {:ok, %{content: "Prefers mornings."}} = Aqua.Notes.pinned(ctx)

      assert {:ok, %{kept: "door"}} =
               call(ctx, %{"action" => "keep", "name" => "door", "content" => "at the door"})
    end
  end

  test "the shipped soul's list grants its turn the notes actions it names" do
    # A turn is offered exact `tool.action` members of the soul's list as
    # written, so this pins that every notes action the turn needs is one
    # the shipped list names.
    granted = shipped_soul().tools

    for action <- ~w(keep pin forget list read search) do
      assert "notes.#{action}" in granted, "notes.#{action} is not in the shipped caps"
    end

    for action <- ~w(skill_list skill_get skill_create skill_update skill_file) do
      assert "aqua.#{action}" in granted, "aqua.#{action} is not in the shipped caps"
    end

    refute "aqua.skill_delete" in granted
  end

  # The shipped soul, parsed from its own file.
  defp shipped_soul do
    seed = Path.expand("../../../../../seed/aqua", __DIR__)
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(Path.join(seed, "aqua.md")))
    soul
  end

  test "the annotations say forget is destructive" do
    assert Tool.definition().annotations.actions["forget"].kind == :destructive
  end

  # A workspace thread keeps no notes: its work stands as its cards.
  test "notes.workspace is no action", %{ctx: ctx} do
    refute "workspace" in Aqua.Kinds.actions_of("notes")
    refute Map.has_key?(Tool.definition().annotations.actions, "workspace")

    assert {:error,
            %Prima.Refusal{class: :invalid_argument, reason: {:unknown_action, "notes.workspace"}}} =
             in_chain(
               ctx,
               %{"action" => "workspace", "content" => "half done"},
               granting([{"notes", "workspace"}])
             )
  end

  test "a standing credential cannot keep, read or forget notes", %{ctx: ctx} do
    # The host-only root stops the guest; this stops the credential. A key
    # must not reach the athanor's notes through anything.
    star = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
            }} =
             Sanctum.Gate.call_external("notes", star, %{
               "action" => "keep",
               "name" => "sneak",
               "content" => "x"
             })

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
            }} =
             Sanctum.Gate.call_external("notes", star, %{"action" => "list"})

    # Discovery agrees with dispatch: the key is not shown the tool.
    shown =
      Sanctum.Visibility.filter_for_context(
        Sanctum.Catalog.list_tools(),
        star
      )

    refute Enum.any?(shown, &(&1.name == "notes"))
  end

  test "a note name is held to a grammar", %{ctx: ctx} do
    assert {:error, {:invalid_argument, _}} =
             call(ctx, %{"action" => "keep", "name" => "../escape", "content" => "x"})

    assert {:error, {:invalid_argument, _}} = call(ctx, %{"action" => "read", "name" => "a/b"})
  end
end
