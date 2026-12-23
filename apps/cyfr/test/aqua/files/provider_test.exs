# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.ProviderTest do
  @moduledoc """
  The `aqua` tool's scroll actions over packs: `skill_get` reads a scroll
  by its full name, or one file of its pack by its path; a bare name is
  refused with the full names that match it; a write into a brought pack
  is refused, naming it; and a pack switched off is neither listed nor
  read. `wait` answers at the time it names, at once for one past, and
  refuses one that is not a time.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Files
  alias Aqua.Files.PackArchive
  alias Aqua.Files.Packs
  alias Aqua.Providers.Aqua, as: Tool

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "aqua_tool_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, Path.join(base, "seed"))
    File.mkdir_p!(Path.join(base, "seed/aqua"))

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    ctx = Sanctum.TestContext.local()
    actor = Sanctum.Context.actor(ctx)

    {:ok, _} =
      Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/SKILL.md",
        "---\nname: fern\ndescription: how the fern is kept\n---\n\nWater it weekly.\n"
      )

    {:ok, _} =
      Files.write(actor, "aqua/scrolls/mine/skills/fern/notes.md", "Keep it out of the sun.\n")

    {:ok, _} =
      Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/leaf.png",
        Base.encode64(<<137, 80, 78, 71, 0, 9>>),
        "base64"
      )

    {:ok, _} =
      Files.write(
        actor,
        "aqua/scrolls/mine/skills/how/SKILL.md",
        "---\nname: how\ndescription: kept from the model\ndisable-model-invocation: true\n---\n\nAsk first.\n"
      )

    {:ok, ctx: ctx, actor: actor}
  end

  defp bring_in!(ctx, files) do
    archive = PackArchive.tar_gz(files)
    {:ok, sheet} = Packs.sheet(ctx, archive, "p.tar.gz")

    {:ok, name} =
      Packs.bring_in(ctx, archive, "p.tar.gz", %{
        "folder" => sheet.folder,
        "name" => sheet.name,
        "agreed" => sheet.agreed
      })

    name
  end

  test "skill_get reads a scroll's SKILL.md by its full name, another file of its pack as outside material, and a binary by its type and size",
       %{ctx: ctx} do
    assert {:ok,
            %{name: "mine:fern", content: "Water it weekly.", resources: ["leaf.png", "notes.md"]}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "mine:fern"})

    assert {:ok,
            %{path: "skills/fern/notes.md", format: "text", content: "Keep it out of the sun.\n"}} =
             Tool.handle(ctx, %{
               "action" => "skill_get",
               "name" => "mine:fern",
               "path" => "skills/fern/notes.md"
             })

    assert {:ok, %{format: "binary", type: "image/png", size: 6} = binary} =
             Tool.handle(ctx, %{
               "action" => "skill_get",
               "name" => "mine:fern",
               "path" => "skills/fern/leaf.png"
             })

    refute Map.has_key?(binary, :content)

    assert {:error, {:not_found, "File", _}} =
             Tool.handle(ctx, %{
               "action" => "skill_get",
               "name" => "mine:fern",
               "path" => ".cyfr-pack.json"
             })
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what a scroll's read and a wait answer" do
    test "a scroll, a text file and a binary file of its pack are each their own entry",
         %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Tool, "aqua", "skill_get", &1, &2)
      read = &Tool.handle(ctx, Map.merge(%{"action" => "skill_get", "name" => "mine:fern"}, &1))

      held.("scroll", read.(%{}))
      held.("text", read.(%{"path" => "skills/fern/notes.md"}))
      held.("binary", read.(%{"path" => "skills/fern/leaf.png"}))

      # A scroll is no file of its pack, nor one file the other.
      op = Enum.find(Tool.definition().operations, &(&1.action == "skill_get"))
      {:ok, scroll} = read.(%{})
      {:ok, binary} = read.(%{"path" => "skills/fern/leaf.png"})
      assert Prima.Operation.answer_error(op, "text", scroll)
      assert Prima.Operation.answer_error(op, "text", binary)
      assert Prima.Operation.answer_error(op, "scroll", binary)

      # A scroll's files are named inside its folder, and read by their
      # paths in the pack, as its declaration says.
      {:ok, %{resources: resources}} = read.(%{})
      assert "notes.md" in resources
      assert {:error, {:not_found, _, _}} = read.(%{"path" => "notes.md"})
      assert {:ok, %{content: _}} = read.(%{"path" => "skills/fern/notes.md"})
      [%Prima.Arg{type: {:record, fields}} | _] = op.answers
      described = Enum.find(fields, &(&1.name == "resources")).description
      assert described =~ "inside the scroll's folder" and described =~ "skills/<folder>/<file>"
    end

    # Each entry's example is of its own kind, within the enums one field
    # keeps across an operation's entries.
    test "each entry's examples name its own kind" do
      op = &Enum.find(Tool.definition().operations, fn op -> op.action == &1 end)

      for {action, entry, key, value} <- [
            {"get", "guide", :type, "doc"},
            {"get", "crew", :type, "crew"},
            {"get", "soul", :type, "soul"},
            {"skill_get", "scroll", :format, "markdown"},
            {"skill_get", "text", :format, "text"},
            {"skill_get", "binary", :format, "binary"}
          ],
          size <- [:full, :least] do
        example = Prima.Operation.example_answer(op.(action), entry, size)
        assert Map.fetch!(example, key) == value, "#{action} #{entry} #{size}"
      end
    end

    # A digest is exactly 64 lowercase hex characters: one ending in a
    # newline would pass a `$` and be refused by the exact comparison.
    test "a digest is exactly 64 lowercase hex characters" do
      for {action, entry} <- [{"get", "soul"}, {"skill_get", "scroll"}] do
        op = Enum.find(Tool.definition().operations, &(&1.action == action))
        least = Prima.Operation.example_answer(op, entry, :least)
        assert least.content_digest == Prima.Digest.sha256_hex("")

        for bad <- [
              "no",
              String.upcase(least.content_digest),
              least.content_digest <> "x",
              least.content_digest <> "\n"
            ] do
          assert Prima.Operation.answer_error(op, entry, %{least | content_digest: bad}),
                 "#{action} accepted #{inspect(bad)}"
        end
      end
    end

    test "a wait that came to its time is its declared entry", %{ctx: ctx} do
      {guest, lineage} = running_turn!(ctx)
      past = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -60, :second))

      Prima.Test.Answers.assert_answer(
        Tool,
        "aqua",
        "wait",
        "waited",
        Tool.handle(guest, wait(lineage, past))
      )
    end
  end

  test "a text file past a scroll's bound is cut, with a note saying so", %{
    ctx: ctx,
    actor: actor
  } do
    long = :binary.copy("a", Packs.max_bytes() + 10)
    {:ok, _} = Files.write(actor, "aqua/scrolls/mine/skills/fern/long.md", long)

    assert {:ok, %{content: content, note: note}} =
             Tool.handle(ctx, %{
               "action" => "skill_get",
               "name" => "mine:fern",
               "path" => "skills/fern/long.md"
             })

    assert byte_size(content) == Packs.max_bytes()
    assert note =~ "cut at a scroll's bound"
  end

  test "a bare name is refused with a sentence listing the full names matching it", %{ctx: ctx} do
    assert {:error, {:invalid_argument, "No scroll is named `fern` alone: `mine:fern` is."}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "fern"})

    assert {:error, {:invalid_argument, "No scroll is named `fern` alone: `mine:fern` is."}} =
             Tool.handle(ctx, %{
               "action" => "skill_create",
               "name" => "fern",
               "description" => "d",
               "content" => "c"
             })
  end

  test "skill_create into a brought pack is refused, naming the pack, from a chain and from the person",
       %{ctx: ctx} do
    name = bring_in!(ctx, [{"tools/skills/x/SKILL.md", "---\nname: x\n---\n\nb\n", false}])

    args = %{
      "action" => "skill_create",
      "name" => "#{name}:y",
      "description" => "d",
      "content" => "c"
    }

    # From a turn's own call, as every proposal is, and from the person.
    {guest, lineage} = running_turn!(ctx)

    for {ctx, args} <- [{guest, Map.merge(lineage, args)}, {ctx, args}] do
      assert {:error, {:invalid_argument, sentence}} = Tool.handle(ctx, args)
      assert sentence =~ "`tools` was brought in"
      assert sentence =~ "copy the scroll into a pack of your own"
    end

    {:ok, %{content_digest: read}} =
      Tool.handle(ctx, %{"action" => "skill_get", "name" => "#{name}:x"})

    assert {:error, {:invalid_argument, _}} =
             Tool.handle(ctx, %{
               "action" => "skill_update",
               "name" => "#{name}:x",
               "content" => "c",
               "expected_digest" => read
             })

    assert {:error, {:invalid_argument, _}} =
             Tool.handle(ctx, %{"action" => "skill_delete", "name" => "#{name}:x"})

    assert {:ok, %{content: "b"}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "tools:x"})
  end

  test "a pack switched off is neither listed nor readable", %{ctx: ctx} do
    assert {:ok, %{skills: listed}} = Tool.handle(ctx, %{"action" => "skill_list"})
    assert Enum.map(listed, & &1.name) == ["mine:fern", "mine:how"]

    :ok = Packs.switch(ctx, "mine", false)

    assert {:ok, %{skills: [], count: 0}} = Tool.handle(ctx, %{"action" => "skill_list"})

    assert {:error, {:not_found, "Scroll", "mine:fern"}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "mine:fern"})
  end

  test "a scroll kept from the model is read by its full name and listed with its flag", %{
    ctx: ctx
  } do
    assert {:ok, %{name: "mine:how", content: "Ask first.", kept: true}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "mine:how"})

    assert {:ok, %{skills: listed}} = Tool.handle(ctx, %{"action" => "skill_list"})
    assert %{kept: true} = Enum.find(listed, &(&1.name == "mine:how"))
  end

  test "skill_create makes a pack of the person's own the name names, and a second of one name is refused",
       %{ctx: ctx, actor: actor} do
    args = %{
      "action" => "skill_create",
      "name" => "garden:roses",
      "description" => "d",
      "content" => "c"
    }

    # The answer names the file as Files shows it, its skills/ folder
    # included, so the model never guesses the path.
    assert {:ok, %{created: "garden:roses", path: "aqua/scrolls/garden/skills/roses/SKILL.md"}} =
             Tool.handle(ctx, args)

    assert {:ok, _manifest} = Arca.get(actor, ~w(aqua scrolls garden skills roses SKILL.md))
    assert {:ok, raw} = Arca.get(actor, ~w(aqua scrolls garden .cyfr-pack.json))
    assert {:ok, %{origin: "own", on: true}} = Packs.decode_record(raw)

    assert {:error, {:invalid_argument, "Scroll 'garden:roses' already exists"}} =
             Tool.handle(ctx, args)

    assert {:error, {:invalid_argument, cyfr}} =
             Tool.handle(ctx, %{args | "name" => "cyfr:roses"})

    assert cyfr =~ "CYFR's own pack"
  end

  describe "wait" do
    test "answers a turn's own call at its time, and at once for a time already past",
         %{ctx: ctx} do
      {guest, lineage} = running_turn!(ctx)
      due = DateTime.add(DateTime.utc_now(), 300, :millisecond)

      assert {:ok, %{until: until, now: now}} =
               Tool.handle(guest, wait(lineage, DateTime.to_iso8601(due)))

      assert until == DateTime.to_iso8601(due)
      {:ok, answered, _offset} = DateTime.from_iso8601(now)
      assert DateTime.compare(answered, due) != :lt

      past = DateTime.add(DateTime.utc_now(), -3_600, :second)
      started = System.monotonic_time(:millisecond)

      assert {:ok, _now} =
               Tool.handle(guest, wait(lineage, DateTime.to_iso8601(past, :extended, 3600)))

      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "waits for no call that is not a running turn's own, the person's", %{ctx: ctx} do
      {guest, lineage} = running_turn!(ctx)
      past = "2000-01-01T00:00:00Z"
      {paused_guest, paused} = running_turn!(ctx, "paused")
      {theirs_guest, theirs} = running_turn!(ctx, "running", "someone-else")

      for {who, caller, args} <- [
            {"a reagent the turn started", guest, reagent_lineage(lineage)},
            {"a page through the turn", guest, Map.put(lineage, "called_by_page", true)},
            {"a call naming no turn", guest, %{}},
            {"a paused turn", paused_guest, paused},
            {"another person's turn", theirs_guest, theirs},
            {"a call outside any chain", ctx, lineage}
          ] do
        assert Tool.handle(caller, wait(args, past)) == {:error, :wait_not_a_turn}, who
      end

      assert Prima.Refusal.message(:wait_not_a_turn) =~ "in a turn of its own"
    end

    test "refuses what is not a time with its offset", %{ctx: ctx} do
      {guest, lineage} = running_turn!(ctx)

      for until <- ["tomorrow", "2026-11-26T09:00:00", ""] do
        assert {:error, {:invalid_argument, "aqua.wait: until must be" <> _}} =
                 Tool.handle(guest, wait(lineage, until)),
               until
      end
    end
  end

  defp wait(lineage, until), do: Map.merge(lineage, %{"action" => "wait", "until" => until})

  # A turn of the person's (`by`, the context's by default) in `status`,
  # with the guest context its chain's calls carry and the lineage the
  # gate stamps on them.
  defp running_turn!(ctx, status \\ "running", by \\ nil) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)
    by = by || ctx.user_id

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: by, sent_by: "person", content: "wait"},
        turn: %{agent: "aqua", requested_by: by, origin: :interactive}
      })

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: status]
      )

    lineage = %{
      "turn_id" => turn.id,
      "fence" => turn.fence,
      "step_id" => "step_host",
      "thread_id" => thread.id
    }

    {Sanctum.Context.enter_guest(ctx), lineage}
  end

  # The lineage the gate stamps on a call of a reagent's run in the turn's
  # thread: its attempt, never the turn.
  defp reagent_lineage(%{"thread_id" => thread_id}) do
    %{
      "thread_id" => thread_id,
      "root_execution_id" => "exe_root",
      "parent_execution_id" => "exe_reagent",
      "attempt" => "att_reagent"
    }
  end
end

defmodule Aqua.Files.ProviderToolTest do
  @moduledoc """
  The `aqua` tool through its provider (`Aqua.Providers.Aqua.handle/3`):
  its list, get, status, scroll and delete actions over the athanor's
  soul, crew and guides, and its schema.
  """

  use ExUnit.Case, async: false

  alias Aqua.Providers.Aqua, as: Tool

  # The athanor's own Aqua definitions live under its tenant storage: the
  # soul's file shadows the throwaway seed's, so these tests read exactly
  # this fixture whatever the shipped template says, and two crew members
  # the athanor made, since the seed ships none. Only the soul has a
  # prompt; a crew member's file is its frontmatter. Written through the
  # facade so each write records its origin — the soul's is an edit of the
  # shipped template, the members the athanor's own work.
  defp setup_aqua_dir do
    write = fn name, attrs, prompt ->
      agent =
        Map.merge(
          %{
            name: name,
            title: name,
            description: "",
            disabled: false,
            brain_ref: nil,
            model: nil,
            tools: [],
            prompt: prompt
          },
          attrs
        )

      :ok =
        Arca.put(
          Sanctum.Context.actor(Sanctum.TestContext.local()),
          Aqua.Files.Path.agent_file(name),
          Aqua.Files.Agent.serialize(agent)
        )
    end

    # Aqua runs on the crew member it names, whose brain and model it takes.
    write.(
      "aqua",
      %{
        title: "A.Q.U.A.",
        member: "claude-code",
        tools: ["entry.list", "build.compile"]
      },
      "# A.Q.U.A.\n\nYou are A.Q.U.A."
    )

    write.(
      "explorer",
      %{
        title: "Explorer",
        description: "Research and web search",
        avoid: "Changing files"
      },
      nil
    )

    write.(
      "claude-code",
      %{
        title: "Claude Code",
        description: "Coding work in a workspace of its own",
        brain_ref: "r:moonmoon69.claude",
        model: "claude-opus-4-6"
      },
      nil
    )
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_mcp_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(test_dir)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    # The athanor holds the shipped tree, as a seed leaves it; the fixture
    # then edits the shipped soul and makes two crew members.
    :ok = Sanctum.TestContext.shipped!(Sanctum.TestContext.athanor_id())
    setup_aqua_dir()

    ctx = Sanctum.TestContext.local()

    on_exit(fn -> File.rm_rf!(test_dir) end)

    # A call may ask for the shared athanor's fill, which runs in the
    # background under the paths above: it stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx, test_dir: test_dir}
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    # A caller shown one action of aqua learns of no other from what its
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

    # A waiting action answers the woken string beside its object, so no
    # listing that shows the wait shows an output schema; the external
    # view, which has no wait, shows one.
    test "the tool shows an output schema where its wait is not shown, and none where it is" do
      [external] =
        Sanctum.Catalog.list_tools()
        |> Sanctum.Visibility.filter_for_context(Sanctum.TestContext.local(:prism))
        |> Enum.filter(&(&1.name == "aqua"))

      refute "wait" in Enum.map(external.operations, & &1.action)
      assert %{"type" => "object", "anyOf" => [_ | _]} = external.output_schema

      chain = Prima.Operation.restrict(Tool.definition(), ["skill_get", "wait"])
      refute Map.has_key?(chain, :output_schema)
    end

    test "each read is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Tool, "aqua", &1, &2, &3)
      call = &Tool.handle("aqua", ctx, Map.put(&2, "action", &1))

      held.("list", "roster", call.("list", %{}))
      held.("list", "roster", call.("list", %{"detail" => true, "include_disabled" => true}))
      held.("get", "guide", call.("get", %{"name" => "reagent-guide"}))
      held.("get", "crew", call.("get", %{"name" => "explorer"}))
      soul = held.("get", "soul", call.("get", %{"name" => "aqua"}))
      assert %{member: "claude-code"} = soul
      held.("status", "status", call.("status", %{}))
      held.("skill_list", "index", call.("skill_list", %{}))
      held.("skill_get", "scroll", call.("skill_get", %{"name" => "cyfr:research"}))

      # A crew member's read is no soul's, nor a guide's.
      op = Enum.find(Tool.definition().operations, &(&1.action == "get"))
      {:ok, crew} = call.("get", %{"name" => "explorer"})
      assert Prima.Operation.answer_error(op, "soul", crew)
      assert Prima.Operation.answer_error(op, "guide", crew)
      assert Prima.Operation.answer_error(op, "crew", soul)
    end

    test "each write is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Tool, "aqua", &1, &2, &3)
      call = &Tool.handle("aqua", ctx, Map.put(&2, "action", &1))

      held.("create", "created", call.("create", %{"name" => "scout"}))
      held.("update", "updated", call.("update", %{"name" => "scout", "title" => "Scout"}))
      held.("delete", "deleted", call.("delete", %{"name" => "scout"}))

      held.(
        "skill_create",
        "created",
        call.("skill_create", %{"name" => "mine:pdf", "description" => "d", "content" => "c"})
      )

      {:ok, %{content_digest: digest}} = call.("skill_get", %{"name" => "mine:pdf"})

      held.(
        "skill_update",
        "updated",
        call.("skill_update", %{
          "name" => "mine:pdf",
          "content" => "c2",
          "expected_digest" => digest
        })
      )

      held.(
        "skill_file",
        "written",
        call.("skill_file", %{
          "name" => "mine:pdf",
          "path" => "skills/pdf/notes.md",
          "content" => "n"
        })
      )

      held.("skill_delete", "deleted", call.("skill_delete", %{"name" => "mine:pdf"}))
      held.("reset", "restored", Tool.handle("aqua", ctx, reset_args(ctx, %{"name" => "aqua"})))
      held.("reset", "reset", Tool.handle("aqua", ctx, reset_args(ctx, %{"all" => true})))
    end

    # A reset's receipt reads only what its entry requires: handed the
    # least answer of either entry, it says what the reset took.
    test "a reset's receipt reads its least answers", %{ctx: ctx} do
      op = Enum.find(Tool.definition().operations, &(&1.action == "reset"))

      for entry <- ["restored", "reset"] do
        least = Prima.Operation.example_answer(op, entry, :least)

        assert {:ok, %{details: %{"reverted" => ["Nothing"], "kept" => ["Nothing"]}}} =
                 Tool.described_reset(ctx, %{}, least)
      end
    end
  end

  describe "aqua tool - list action" do
    test "list returns available guides", %{ctx: ctx} do
      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "list"})

      # the soul + the fixture's 2 crew members + 3 doc guides = 6
      assert result.count == 6
      assert length(result.guides) == 6

      names = Enum.map(result.guides, & &1.name)
      assert "reagent-guide" in names
      assert "tincture-guide" in names
      assert "integration-guide" in names
      assert "aqua" in names
      assert "explorer" in names
      assert "claude-code" in names
    end

    test "guides have title and description", %{ctx: ctx} do
      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "list"})

      for guide <- result.guides do
        assert is_binary(guide.name)
        assert is_binary(guide.title)
        assert is_binary(guide.description)
      end
    end

    test "list types the crew as crew, flat", %{ctx: ctx} do
      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "list"})
      crew = Enum.filter(result.guides, &(&1.type == "crew"))

      # The fixture's two members.
      assert length(crew) == 2
      refute Enum.any?(crew, &Map.has_key?(&1, :parent))
    end

    test "list puts the soul first", %{ctx: ctx} do
      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "list"})

      assert [%{name: "aqua", type: "soul"} | _] = result.guides
      assert Enum.count(result.guides, &(&1.type == "soul")) == 1
    end
  end

  describe "aqua tool - get action" do
    test "get reagent-guide returns markdown content", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "reagent-guide"})

      assert result.name == "reagent-guide"
      assert result.format == "markdown"
      assert is_binary(result.content)
      assert result.content == File.read!(Path.expand("../../../../../reagent-guide.md", __DIR__))
    end

    test "get tincture-guide returns markdown content", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "tincture-guide"})

      assert result.name == "tincture-guide"
      assert result.format == "markdown"
      assert is_binary(result.content)
      assert result.content =~ "Tincture Reference"
    end

    test "get integration-guide returns markdown content", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "integration-guide"})

      assert result.name == "integration-guide"
      assert result.format == "markdown"
      assert is_binary(result.content)
      assert result.content =~ "Integration Guide"
    end

    test "get aqua returns the soul with metadata", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      assert result.name == "aqua"
      assert result.type == "soul"
      assert result.format == "markdown"
      assert result.content =~ "You are A.Q.U.A."
      # The brain and model of the crew member Aqua runs on.
      assert result.member == "claude-code"
      assert result.brain_ref == "r:moonmoon69.claude"
      assert result.model == "claude-opus-4-6"
    end

    test "get explorer returns a crew member with metadata, offered the soul's tools", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})

      {:ok, soul} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
      assert soul.tools == ["build.compile", "entry.list"]

      # A crew member has no prompt: nothing to show and no digest to edit.
      assert result == %{
               name: "explorer",
               format: "markdown",
               type: "crew",
               title: "Explorer",
               description: "Research and web search",
               avoid: "Changing files",
               tools: soul.tools,
               brain_ref: nil,
               program: nil,
               model: nil,
               options: %{},
               avatar: nil,
               disabled: false
             }
    end

    test "get returns the soul's declared tools — one list every member is offered", %{
      ctx: ctx
    } do
      {:ok, before} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
      assert "build.compile" in before.tools

      # Editing the declared list goes through the tool — the Aqua page's
      # path — and is written in its one form, sorted.
      edited = ["files.write" | before.tools -- ["build.compile"]]

      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools" => edited
        })

      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      assert result.tools == ["entry.list", "files.write"]
      refute Map.has_key?(result, :tool_policy)

      # Every crew member is offered it.
      {:ok, member} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})
      assert member.tools == result.tools
    end

    test "update rejects a malformed tools entry and a wildcard, whole or patched", %{ctx: ctx} do
      {:ok, bytes} = Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

      # One action an entry: a tool's actions are listed by name, so a
      # wildcard is refused at the door as the parser refuses it.
      for entry <- ["no-dot-here", "files.*"], arg <- ["tools", "tools_add", "tools_remove"] do
        sentence =
          "Invalid tool #{inspect(entry)} — use \"tool.action\", \"native_search\" or " <>
            "\"server:tool\", one action an entry: list each action of a tool by name"

        assert {:error, {:invalid_argument, ^sentence}} =
                 Tool.handle("aqua", ctx, %{
                   "action" => "update",
                   "name" => "aqua",
                   arg => [entry]
                 })
      end

      assert {:ok, ^bytes} =
               Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    end

    test "the door refuses any tools for a crew member — whole, added, removed or on create",
         %{ctx: ctx} do
      sentence =
        "A crew member is offered the soul's tools and has none of its own — edit the soul's"

      {:ok, bytes} =
        Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.agent_file("explorer"))

      for arg <- ["tools", "tools_add", "tools_remove"] do
        assert {:error, {:invalid_argument, ^sentence}} =
                 Tool.handle("aqua", ctx, %{
                   "action" => "update",
                   "name" => "explorer",
                   arg => ["build.compile"]
                 })
      end

      assert {:error, {:invalid_argument, ^sentence}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "create",
                 "name" => "launcher",
                 "tools" => ["build.compile"]
               })

      # The member's file is as it was, and holds no tools.
      assert {:ok, ^bytes} =
               Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.agent_file("explorer"))

      refute bytes =~ "tools"

      # Nothing was created either.
      assert {:error, _} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "launcher"})

      # The soul's own list is still the soul's to write, and the crew is
      # offered it.
      assert {:ok, _} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 "tools_add" => ["execution.run"]
               })

      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})
      assert result.tools == ["build.compile", "entry.list", "execution.run"]
    end

    test "a crew file holding a policy is refused as damage, and a patch cannot reach it",
         %{ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.agent_file("explorer"),
          "---\ntitle: explorer\ntool_policy:\n  build.compile: auto\n---\n\n# explorer\n"
        )

      assert {:error, _} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})

      assert {:error, _} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "explorer",
                 "title" => "Explorer"
               })
    end

    test "a list given beside its patch is the patch's own refusal, whatever the entries",
         %{ctx: ctx} do
      # The arguments' shape is checked before any list is merged, so
      # entries the grammar admits are refused for being given both ways.
      for patch <- [%{"tools_add" => ["files.read"]}, %{"tools_remove" => ["entry.list"]}] do
        assert {:error,
                {:invalid_argument, "Give tools, or tools_add and tools_remove, not both"}} =
                 Tool.handle(
                   "aqua",
                   ctx,
                   Map.merge(
                     %{"action" => "update", "name" => "aqua", "tools" => ["files.read"]},
                     patch
                   )
                 )
      end

      {:ok, result} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
      assert result.tools == ["build.compile", "entry.list"]
    end

    test "update accepts an action, the bare native_search and an outside server's tool",
         %{ctx: ctx} do
      assert {:ok, _} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 "tools" => ["native_search", "github:list_issues", "files.read", "files.write"]
               })

      tools = ["files.read", "files.write", "github:list_issues", "native_search"]
      {:ok, soul} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
      assert soul.tools == tools

      # The tools are the soul's, every crew member's too.
      for name <- ["claude-code", "explorer"] do
        {:ok, member} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => name})
        assert member.tools == tools
      end
    end

    test "the door refuses what no file may hold: an entry the file's grammar refuses",
         %{ctx: ctx} do
      {:ok, bytes} = Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

      for entry <- ["no-dot-here", "a.b.c", ".read", "files.", ":tool", "srv.x:tool", 7] do
        assert {:error, {:invalid_argument, "Invalid tool " <> _}} =
                 Tool.handle("aqua", ctx, %{
                   "action" => "update",
                   "name" => "aqua",
                   "tools" => [entry]
                 })

        # The file's parser refuses the same entry: the one rule both apply.
        file = "---\ntools:\n  - #{Jason.encode!(entry)}\n---\n\nx\n"

        assert Aqua.Files.Agent.parse("aqua", file) ==
                 {:error, {:tools_invalid_entry, entry}}
      end

      assert {:error, {:invalid_argument, "tools must be a list"}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 "tools" => "files.read"
               })

      assert {:ok, ^bytes} =
               Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    end

    test "get claude-code returns a crew member, which has no prompt", %{ctx: ctx} do
      {:ok, result} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "claude-code"})

      assert result.name == "claude-code"
      assert result.type == "crew"
      refute Map.has_key?(result, :content)
      refute Map.has_key?(result, :content_digest)
    end

    test "the door refuses a prompt for a crew member, on create and update, and edits the soul's",
         %{ctx: ctx} do
      sentence =
        "A crew member has no prompt: the job it is handed says what to do, and how a kind " <>
          "of job is done is a scroll — write one with skill_create"

      {:ok, bytes} =
        Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.agent_file("explorer"))

      for args <- [%{"content" => "You are the explorer."}, %{"expected_digest" => "abc"}] do
        assert {:error, {:invalid_argument, ^sentence}} =
                 Tool.handle(
                   "aqua",
                   ctx,
                   Map.merge(%{"action" => "update", "name" => "explorer"}, args)
                 )
      end

      assert {:error, {:invalid_argument, ^sentence}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "create",
                 "name" => "scribe",
                 "content" => "You are the scribe."
               })

      assert {:ok, ^bytes} =
               Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.agent_file("explorer"))

      assert {:error, _} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "scribe"})

      # A member made without one is its frontmatter alone.
      assert {:ok, %{created: "scribe"}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "create",
                 "name" => "scribe",
                 "description" => "Writes"
               })

      assert {:ok, "---\ntitle: scribe\ndescription: Writes\n---\n"} =
               Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.crew_file("scribe"))

      # The soul's prompt is still the soul's to edit, against its digest.
      {:ok, soul} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      assert {:ok, _} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 "content" => "You are Aqua, edited.",
                 "expected_digest" => soul.content_digest
               })

      assert {:ok, %{content: "You are Aqua, edited."}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
    end

    # Nothing runs a prompt CYFR no longer shows: a crew file that still
    # holds one is refused where it is read or edited, and listed with the
    # sentence that says where its words go; the soul's is its own.
    test "a crew file still holding a prompt is refused with its sentence, read, edited or listed",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      file = "---\ntitle: Explorer\ndescription: Research\n---\n\nYou are the explorer.\n"
      :ok = Arca.put(actor, Aqua.Files.Path.agent_file("explorer"), file)
      sentence = Aqua.Files.Agent.prompt_refused("explorer")

      assert {:error, {:conflict, ^sentence}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})

      assert {:error, {:conflict, ^sentence}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "explorer",
                 "title" => "Explorer"
               })

      assert {:ok, ^file} = Arca.get(actor, Aqua.Files.Path.agent_file("explorer"))

      {:ok, listed} =
        Tool.handle("aqua", ctx, %{
          "action" => "list",
          "detail" => true,
          "include_disabled" => true
        })

      assert listed.refused == [%{name: "explorer", reason: sentence}]
      refute Enum.any?(listed.guides, &(&1.name == "explorer"))
      assert [%{name: "aqua", content: "# A.Q.U.A.\n\nYou are A.Q.U.A."} | _] = listed.guides
      assert %{name: "claude-code"} = claude = Enum.find(listed.guides, &(&1.type == "crew"))
      refute Map.has_key?(claude, :content)

      # The soul's body is its prompt, never refused.
      assert {:ok, %{content: "# A.Q.U.A.\n\nYou are A.Q.U.A."}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      # Its instructions taken out, the member is read again.
      :ok =
        Arca.put(
          actor,
          Aqua.Files.Path.agent_file("explorer"),
          "---\ntitle: Explorer\ndescription: Research\n---\n"
        )

      assert {:ok, %{name: "explorer"}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "explorer"})

      assert {:ok, %{refused: []}} = Tool.handle("aqua", ctx, %{"action" => "list"})
    end

    test "get with unknown name returns error", %{ctx: ctx} do
      {:error, msg} =
        Tool.handle("aqua", ctx, %{"action" => "get", "name" => "nonexistent"})

      assert err_msg(msg) =~ "crew member or guide not found"
      assert err_msg(msg) =~ "nonexistent"
    end
  end

  describe "aqua tool - status, skills, delete semantics" do
    test "status speaks the one provenance vocabulary", %{ctx: ctx} do
      # The fixture edited the shipped soul (it shadows the seed's); the
      # shipped scroll is read in place.
      {:ok, %{files: files}} = Tool.handle("aqua", ctx, %{"action" => "status"})

      assert %{state: "bundled_modified"} =
               Enum.find(files, &(&1.path == "aqua/aqua.md"))

      # A pack is no file of the template: it has no provenance here.
      refute Enum.any?(files, &String.starts_with?(&1.path, "aqua/scrolls/"))
    end

    test "reset keeps athanor-made agents unless all=true, and touches no pack", %{ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          ["aqua", "crew", "keeper.md"],
          "---\ntitle: Keeper\n---\n"
        )

      {:ok, %{created: "mine:pdf"}} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:pdf",
          "description" => "fills PDF forms",
          "content" => "Use the reference."
        })

      {:ok, %{reset: true, reverted: reverted, kept: kept}} =
        Tool.handle("aqua", ctx, reset_args(ctx, %{"all" => false}))

      assert "aqua/crew/keeper.md" in kept
      refute Enum.any?(kept ++ reverted, &String.starts_with?(&1, "aqua/scrolls/"))
      assert "aqua/aqua.md" in reverted
      assert Arca.exists?(Sanctum.Context.actor(ctx), ["aqua", "crew", "keeper.md"])

      {:ok, %{reset: true, kept: []}} =
        Tool.handle("aqua", ctx, reset_args(ctx, %{"all" => true}))

      refute Arca.exists?(Sanctum.Context.actor(ctx), ["aqua", "crew", "keeper.md"])
      assert {:ok, %{name: "mine:pdf"}} = Aqua.Files.Packs.skill(ctx, "mine:pdf")
    end

    # A reset with no selector restored the whole set, and a name beat
    # `all`: each is refused now, and nothing changes.
    test "a reset names exactly one of name or all, and is refused otherwise", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, ["aqua", "crew", "keeper.md"], "---\ntitle: Keeper\n---\n")
      {:ok, %{files: before}} = Tool.handle("aqua", ctx, %{"action" => "status"})

      for args <- [
            %{},
            %{"name" => "aqua", "all" => true},
            %{"name" => "aqua", "all" => false},
            %{"all" => "yes"},
            %{"name" => nil, "all" => nil}
          ] do
        assert {:error, {:invalid_argument, said}} =
                 Tool.handle("aqua", ctx, Map.put(args, "action", "reset")),
               inspect(args)

        assert said =~ "exactly one of name"
      end

      assert {:ok, %{files: ^before}} = Tool.handle("aqua", ctx, %{"action" => "status"})
      assert %{state: "bundled_modified"} = Enum.find(before, &(&1.path == "aqua/aqua.md"))
      assert Arca.exists?(actor, ["aqua", "crew", "keeper.md"])
    end

    # What a tincture's request shows of a reset is what the reset then
    # takes: with all, the crew it deletes stands under What goes.
    test "a reset's owner names what it restores, deletes and keeps before it, and what it took after",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, ["aqua", "crew", "keeper.md"], "---\ntitle: Keeper\n---\n")

      assert {:ok, %{details: kept_set, takes: %{"shown" => "sha256:" <> _}, sentence: kept}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"all" => false})

      assert kept == "Your changes to 1 file are lost."
      assert kept_set["consequences"] == ["aqua/aqua.md goes back to what ships"]
      assert "aqua/crew/keeper.md" in kept_set["keeps"]

      assert {:ok, %{details: all_set, sentence: lost}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"all" => true})

      assert lost ==
               "#{length(kept_set["keeps"])} crew members and your changes to 1 file are lost " <>
                 "for good. Aqua also stops until you choose another default crew member."

      assert {:ok, %{sentence: "Your changes to it are lost."}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"name" => "aqua"})

      assert ["aqua/aqua.md goes back to what ships" | deleted] = all_set["consequences"]
      # The fixture's Aqua runs on claude-code, which the reset deletes.
      assert Enum.sort(deleted) ==
               Enum.sort([
                 "claude-code is no longer your assistant, Aqua"
                 | Enum.map(kept_set["keeps"], &"#{&1} is deleted")
               ])

      refute Map.has_key?(all_set, "keeps")

      assert {:error, {:invalid_argument, _}} = Sanctum.Catalog.describe(ctx, "aqua.reset", %{})

      assert {:error, {:invalid_argument, own}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"name" => "keeper"})

      assert own =~ "has no shipped version"

      args = reset_args(ctx, %{"all" => true})
      {:ok, ran} = Tool.handle("aqua", ctx, args)

      assert {:ok, %{details: %{"reverted" => reverted, "kept" => ["Nothing"]}}} =
               Sanctum.Catalog.receipt(ctx, "aqua.reset", args, ran)

      assert Enum.sort(reverted) == Enum.sort(["aqua/aqua.md" | kept_set["keeps"]])
      refute Arca.exists?(actor, ["aqua", "crew", "keeper.md"])
    end

    # A press took whatever stood at the moment of the act, past what its
    # card showed: the describe answers one fingerprint of what the reset
    # takes, and a reset carrying it is refused whole once anything in it
    # was edited, added or removed.
    test "a reset carrying what it was shown is refused with nothing taken once that changed",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      for {args, change} <- [
            {%{"all" => false},
             fn ->
               :ok = Arca.put(actor, ["aqua", "crew", "keeper.md"], "---\ntitle: K\n---\n")
             end},
            {%{"all" => true},
             fn ->
               :ok = Arca.put(actor, ["aqua", "crew", "keeper.md"], "---\ntitle: L\n---\n")
             end},
            {%{"name" => "aqua"},
             fn ->
               :ok = Arca.put(actor, ["aqua", "aqua.md"], "---\ntitle: Aqua\n---\nOther.\n")
             end}
          ] do
        assert {:ok, %{takes: %{"shown" => "sha256:" <> _ = shown}}} =
                 Sanctum.Catalog.describe(ctx, "aqua.reset", args)

        change.()
        {:ok, %{files: before}} = Tool.handle("aqua", ctx, %{"action" => "status"})

        assert {:error, {:conflict, said}} =
                 Tool.handle(
                   "aqua",
                   ctx,
                   Map.merge(args, %{"action" => "reset", "shown" => shown})
                 ),
               inspect(args)

        assert said =~ "changed since you were shown it"
        assert {:ok, %{files: ^before}} = Tool.handle("aqua", ctx, %{"action" => "status"})

        {:ok, %{takes: %{"shown" => again}}} = Sanctum.Catalog.describe(ctx, "aqua.reset", args)

        assert {:ok, %{reset: true}} =
                 Tool.handle(
                   "aqua",
                   ctx,
                   Map.merge(args, %{"action" => "reset", "shown" => again})
                 )
      end
    end

    # A reset with no fingerprint took whatever stood: the cast refuses it,
    # and nothing changes.
    test "a reset without what it was shown is refused with nothing taken", %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, ["aqua", "crew", "keeper.md"], "---\ntitle: K\n---\n")
      {:ok, %{files: before}} = Tool.handle("aqua", ctx, %{"action" => "status"})

      for args <- [%{"all" => true}, %{"all" => false}, %{"name" => "aqua"}] do
        assert {:error, refusal} =
                 Cyfr.Test.AquaTool.call(ctx, Map.put(args, "action", "reset")),
               inspect(args)

        assert Sanctum.Refusals.render(refusal) =~ "Missing required field: shown"
      end

      assert {:ok, %{files: ^before}} = Tool.handle("aqua", ctx, %{"action" => "status"})
      assert Arca.exists?(actor, ["aqua", "crew", "keeper.md"])
    end

    # Reset everything deleted the member Aqua runs on and left Aqua
    # naming it.
    test "reset everything leaves Aqua on no member it deleted, and its card says so",
         %{ctx: ctx} do
      # Aqua's own file as it ships, so only the member it runs on is new.
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, reset_args(ctx, %{"all" => true}))
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "skipper"})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "skipper"
        })

      assert {:ok, %{"member" => "skipper"}} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})

      assert {:ok, %{details: %{"consequences" => goes}}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"all" => true})

      assert "skipper is no longer your assistant, Aqua" in goes

      assert {:ok, %{"reverted" => reverted}} =
               Cyfr.Test.AquaTool.call(ctx, reset_args(ctx, %{"all" => true}))

      assert "aqua/crew/skipper.md" in reverted

      assert {:ok, %{"member" => nil}} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})
    end

    test "a named reset describes exactly the unit it restores", %{ctx: ctx} do
      assert {:ok, %{details: %{"consequences" => ["aqua/aqua.md goes back to what ships"]}}} =
               Sanctum.Catalog.describe(ctx, "aqua.reset", %{"name" => "aqua"})
    end

    # The command line asks for the name typed before each of these, and
    # every page shows the owner's sentence: each declares what it
    # destroys, and its answer names what it removed.
    test "a crew member's and a scroll's delete declare what they destroy and answer what went",
         %{ctx: ctx} do
      for operation <- ["aqua.delete", "aqua.skill_delete"] do
        [tool, action] = String.split(operation, ".")
        {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)
        op = Enum.find(meta.operations, &(&1.action == action))
        assert %{destroys: "name", words: %{sentence: sentence, labels: labels}} = op
        assert sentence =~ "cannot be brought back"
        assert labels == [{"deleted", "Deleted"}]
      end

      {:ok, _} = Tool.handle("aqua", ctx, %{"action" => "create", "name" => "scout"})

      assert {:ok, %{deleted: "scout"}} =
               Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "scout"})

      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:pdf",
          "description" => "d",
          "content" => "c"
        })

      assert {:ok, %{deleted: "mine:pdf"}} =
               Tool.handle("aqua", ctx, %{"action" => "skill_delete", "name" => "mine:pdf"})

      assert {:error, _} = Aqua.Files.Packs.skill(ctx, "mine:pdf")
    end

    test "skill_list and skill_get serve the scrolls by their full names, CYFR's and the person's own",
         %{ctx: ctx} do
      # CYFR's own pack, as the fill copied it in.
      {:ok, shipped} = Tool.handle("aqua", ctx, %{"action" => "skill_list"})

      assert ~w(artisan avatars browser builder canvas capability-acquisition packs planner research web)
             |> Enum.map(&("cyfr:" <> &1)) == Enum.map(shipped.skills, & &1.name)

      by_name = Map.new(shipped.skills, &{&1.name, &1.description})
      assert by_name["cyfr:canvas"] =~ "canvas"
      assert by_name["cyfr:capability-acquisition"] =~ "registry"
      assert by_name["cyfr:builder"] =~ "reagent"
      assert by_name["cyfr:browser"] =~ "your own Chrome"
      refute Map.has_key?(shipped, :hint)

      # The research method a member is handed by name, as instructions for
      # whoever does the job.
      assert {:ok,
              %{
                name: "cyfr:research",
                title: "research",
                description: description,
                format: "markdown",
                content: method,
                resources: []
              }} =
               Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "cyfr:research"})

      assert description == by_name["cyfr:research"]
      assert description =~ "Find, verify and synthesize information on the web"
      assert method =~ "## Research Method\n\n1. **Multiple queries**"
      assert method =~ "- **Confidence** — high/medium/low from source quality and agreement"
      refute method =~ "You are"

      {:ok, %{created: "mine:pdf"}} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:pdf",
          "description" => "fills PDF forms",
          "content" => "Use the reference."
        })

      # A resource beside the manifest, as a member adds one through Files.
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          ["aqua", "scrolls", "mine", "skills", "pdf", "reference.md"],
          "field tables"
        )

      {:ok, listing} = Tool.handle("aqua", ctx, %{"action" => "skill_list"})

      assert Enum.map(listing.skills, & &1.name) ==
               Enum.sort(["mine:pdf" | Enum.map(shipped.skills, & &1.name)])

      {:ok, skill} =
        Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:pdf"})

      assert skill.description == "fills PDF forms"
      assert skill.content =~ "Use the reference."
      assert skill.resources == ["reference.md"]
    end

    test "a scroll is updated in place and keeps its files", %{ctx: ctx} do
      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:pdf",
          "description" => "fills PDF forms",
          "content" => "Use the reference."
        })

      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          ["aqua", "scrolls", "mine", "skills", "pdf", "reference.md"],
          "field tables"
        )

      {:ok, %{content_digest: read}} =
        Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:pdf"})

      {:ok, %{updated: "mine:pdf"}} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_update",
          "name" => "mine:pdf",
          "content" => "Read it twice.",
          "expected_digest" => read
        })

      {:ok, skill} =
        Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:pdf"})

      assert skill.content == "Read it twice."
      assert skill.description == "fills PDF forms"
      assert skill.resources == ["reference.md"]

      assert {:error, {:not_found, "Scroll", "mine:nope"}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_update",
                 "name" => "mine:nope",
                 "content" => "x",
                 "expected_digest" => read
               })
    end

    # Two editors of one scroll: the second save wrote over the first with
    # no word (the walk's S29). A change carries the revision its writer
    # read; one made since refuses it, and a change that names none is
    # refused, never read as whatever stands.
    test "a scroll's change carries the revision read: a scroll changed since, or none named, is refused",
         %{ctx: ctx} do
      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:ivy",
          "description" => "Climbs walls",
          "content" => "Water it."
        })

      {:ok, %{content_digest: read}} =
        Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:ivy"})

      assert {:ok, %{updated: "mine:ivy"}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_update",
                 "name" => "mine:ivy",
                 "content" => "First window.",
                 "expected_digest" => read
               })

      assert {:error, {:conflict, said}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_update",
                 "name" => "mine:ivy",
                 "content" => "Second window.",
                 "expected_digest" => read
               })

      assert said =~ "changed since you read it"

      assert {:error, {:invalid_argument, said}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_update",
                 "name" => "mine:ivy",
                 "description" => "Blind"
               })

      assert said =~ "expected_digest"

      assert {:ok, %{content: "First window.", description: "Climbs walls", content_digest: now}} =
               Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:ivy"})

      assert now != read
    end

    test "a scroll needs a line and a body, and a name nobody holds", %{ctx: ctx} do
      base = %{"action" => "skill_create", "name" => "mine:pdf", "content" => "Use it."}

      assert {:error, {:invalid_argument, msg}} = Tool.handle("aqua", ctx, base)
      assert msg =~ "description"

      assert {:error, {:invalid_argument, msg}} =
               Tool.handle("aqua", ctx, Map.put(base, "description", "two\nlines"))

      assert msg =~ "one line"

      assert {:error, {:invalid_argument, msg}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_create",
                 "name" => "mine:pdf",
                 "description" => "d"
               })

      assert msg =~ "content"

      {:ok, _} = Tool.handle("aqua", ctx, Map.put(base, "description", "d"))

      assert {:error, {:invalid_argument, msg}} =
               Tool.handle("aqua", ctx, Map.put(base, "description", "d"))

      assert msg =~ "already exists"

      assert {:error, {:invalid_argument, _}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "skill_create",
                 "name" => "mine:../x",
                 "description" => "d",
                 "content" => "c"
               })
    end

    test "CYFR's own scroll is never edited or deleted; the person's own goes", %{ctx: ctx} do
      {:ok, %{content_digest: read}} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_get",
          "name" => "cyfr:capability-acquisition"
        })

      for args <- [
            %{"action" => "skill_delete", "name" => "cyfr:capability-acquisition"},
            %{
              "action" => "skill_update",
              "name" => "cyfr:capability-acquisition",
              "content" => "Shortened.",
              "expected_digest" => read
            },
            %{
              "action" => "skill_create",
              "name" => "cyfr:mine",
              "description" => "d",
              "content" => "c"
            }
          ] do
        assert {:error, {:invalid_argument, msg}} = Tool.handle("aqua", ctx, args)
        assert msg =~ "CYFR's own pack"
      end

      {:ok, back} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_get",
          "name" => "cyfr:capability-acquisition"
        })

      assert back.content =~ "entry(action: \"search\""

      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "skill_create",
          "name" => "mine:pdf",
          "description" => "d",
          "content" => "c"
        })

      {:ok, %{deleted: "mine:pdf"}} =
        Tool.handle("aqua", ctx, %{"action" => "skill_delete", "name" => "mine:pdf"})

      assert {:error, {:not_found, "Scroll", "mine:pdf"}} =
               Tool.handle("aqua", ctx, %{"action" => "skill_get", "name" => "mine:pdf"})
    end

    test "a crew member the seed ships refuses delete, edited or not, and points at disable",
         %{ctx: ctx} do
      # CYFR's seed ships no crew member; one a seed ships is copied in as
      # the fill copies the rest, here from a seed of the test's own.
      seed = Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))
      :ok = Cyfr.Test.SeedBundle.member!(seed, "courier")
      :ok = Sanctum.TestContext.shipped!(Sanctum.TestContext.athanor_id())

      # Edited, it is still shipped and still not deletable — disable is
      # the verb, and reset the way back.
      {:ok, %{updated: "courier"}} =
        Tool.handle("aqua", ctx, %{
          "action" => "update",
          "name" => "courier",
          "title" => "Mine"
        })

      {:error, msg} = Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "courier"})
      assert err_msg(msg) =~ "cannot be deleted"
      assert err_msg(msg) =~ "disabled=true"

      {:ok, %{reverted: ["aqua/crew/courier.md"], kept: []}} =
        Tool.handle("aqua", ctx, reset_args(ctx, %{"name" => "courier"}))

      {:ok, %{files: files}} = Tool.handle("aqua", ctx, %{"action" => "status"})
      assert %{state: "bundled"} = Enum.find(files, &(&1.path == "aqua/crew/courier.md"))

      {:ok, %{reverted: ["aqua/crew/courier.md"], kept: []}} =
        Tool.handle("aqua", ctx, reset_args(ctx, %{"name" => "courier"}))

      {:error, msg} = Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "courier"})
      assert err_msg(msg) =~ "cannot be deleted"

      {:ok, _} =
        Tool.handle("aqua", ctx, %{
          "action" => "update",
          "name" => "courier",
          "disabled" => true
        })

      {:ok, listing} = Tool.handle("aqua", ctx, %{"action" => "list"})
      refute Enum.any?(listing.guides, &(&1.name == "courier"))

      # get still answers (so it can be re-enabled), flagged.
      {:ok, got} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "courier"})
      assert got.disabled == true
    end

    test "a restore refused for ownership answers the ownership refusal and keeps the edit",
         %{ctx: ctx} do
      args = reset_args(ctx, %{"name" => "aqua"})
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} = Tool.handle("aqua", ctx, args)

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      {:ok, %{files: files}} = Tool.handle("aqua", ctx, %{"action" => "status"})

      assert %{state: "bundled_modified"} = Enum.find(files, &(&1.path == "aqua/aqua.md"))
    end

    test "no crew member is made under a name CYFR writes lines by: the soul's, the server's or " <>
           "the person's",
         %{ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      for name <- ["aqua", "system", "person"] do
        refused =
          {:error,
           {:invalid_argument,
            "'#{name}' is a name CYFR itself uses, so no crew member can have it. " <>
              "Choose another name."}}

        assert Tool.handle("aqua", ctx, %{"action" => "create", "name" => name}) == refused

        # The other way to make one, in Files.
        assert Arca.Files.write(actor, "aqua/crew/#{name}.md", "---\ntitle: Mine\n---\n") ==
                 refused

        refute Arca.exists?(actor, Aqua.Files.Path.crew_file(name))
      end

      # One already there under such a name is edited and deleted as any.
      held = Aqua.Files.Path.crew_file("system")

      {:ok, _} =
        Arca.Overlay.commit_unit(actor, held, {:files, [{[], "---\ntitle: Old\n---\n"}]},
          cap: :exempt
        )

      assert {:ok, _} =
               Arca.Files.write(actor, "aqua/crew/system.md", "---\ntitle: Ours\n---\n")

      assert {:ok, %{updated: "system"}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "update",
                 "name" => "system",
                 "title" => "Mine"
               })

      assert {:ok, %{type: "crew", title: "Mine"}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "system"})

      assert {:ok, _} = Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "system"})
      refute Arca.exists?(actor, held)
    end

    test "the soul is edited, never created or deleted", %{ctx: ctx} do
      assert {:error, {:invalid_argument, msg}} =
               Tool.handle("aqua", ctx, %{
                 "action" => "create",
                 "name" => "aqua",
                 "content" => "x"
               })

      assert msg =~ "'aqua' is a name CYFR itself uses"

      assert {:error, {:invalid_argument, msg}} =
               Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "aqua"})

      assert msg =~ "Aqua's instructions come with CYFR and cannot be deleted"

      {:ok, %{updated: "aqua"}} =
        Tool.handle("aqua", ctx, %{"action" => "update", "name" => "aqua", "title" => "Mine"})

      assert {:ok, %{type: "soul", title: "Mine"}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})
    end

    test "an athanor-made crew member deletes outright", %{ctx: ctx} do
      {:ok, soul} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      # The create answers what it created, and the soul is left as it was.
      assert {:ok, %{created: "my_agent", type: "crew"} = created} =
               Tool.handle("aqua", ctx, %{
                 "action" => "create",
                 "name" => "my_agent",
                 "avoid" => "Anything risky",
                 "options" => %{"effort" => "high"}
               })

      assert {:ok, %{avoid: "Anything risky", options: %{"effort" => "high"}}} =
               Tool.handle("aqua", ctx, %{"action" => "get", "name" => "my_agent"})

      assert map_size(created) == 2
      assert {:ok, ^soul} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "aqua"})

      {:ok, %{deleted: "my_agent"} = result} =
        Tool.handle("aqua", ctx, %{"action" => "delete", "name" => "my_agent"})

      refute Map.has_key?(result, :reverted)

      {:error, msg} = Tool.handle("aqua", ctx, %{"action" => "get", "name" => "my_agent"})
      assert err_msg(msg) =~ "crew member or guide not found"
    end
  end

  describe "aqua tool - schema" do
    test "aqua tool has required schema fields" do
      tool = Enum.find(Tool.tools(), &(&1.name == "aqua"))

      assert tool.name == "aqua"
      assert is_binary(tool.title)
      assert is_binary(tool.description)
      assert is_map(tool.input_schema)
      assert tool.input_schema["type"] == "object"
      assert "action" in tool.input_schema["required"]
    end

    test "aqua tool has correct actions" do
      tool = Enum.find(Tool.tools(), &(&1.name == "aqua"))
      actions = tool.input_schema["properties"]["action"]["enum"]

      assert "list" in actions
      assert "get" in actions
      assert "create" in actions
      assert "update" in actions
      assert "delete" in actions
      refute "readme" in actions
    end

    test "all internal tools declare per-action kind annotations" do
      for tool <- Tool.tools() do
        action_enum = get_in(tool.input_schema, ["properties", "action", "enum"]) || []
        actions_meta = get_in(tool, [:annotations, :actions]) || %{}

        for a <- action_enum do
          assert Map.has_key?(actions_meta, a),
                 "#{tool.name}.#{a} is missing from annotations.actions"

          %{kind: kind} = actions_meta[a]

          assert kind in [:read, :write, :execute, :destructive, :external],
                 "#{tool.name}.#{a} has unexpected kind #{inspect(kind)}"
        end
      end
    end
  end

  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end

  # A reset as a card presses it: what the reset's describe answers it
  # takes, carried back as `shown`.
  defp reset_args(ctx, args) do
    {:ok, %{takes: %{"shown" => shown}}} = Sanctum.Catalog.describe(ctx, "aqua.reset", args)
    Map.merge(args, %{"action" => "reset", "shown" => shown})
  end
end
