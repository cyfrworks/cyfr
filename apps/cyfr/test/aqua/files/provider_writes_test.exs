# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.ProviderWritesTest do
  # The `aqua` tool's write door: every write is a person's own act, so a
  # standing credential is refused at the registry's dispatch gate and is
  # not shown the writes in `tools/list`; the reads stay open to every
  # surface, because a turn resolves its soul through them.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Aqua.Providers.Aqua, as: Tool
  alias Sanctum.Visibility

  # The reagent a reagent's run in these tests starts.
  @child "r:local.child"
  @writes ~w(create update delete reset skill_create skill_update skill_file skill_delete)
  @reads ~w(list get status skill_list skill_get)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  test "the annotations say who may write" do
    actions = Tool.definition().annotations.actions

    for action <- @writes do
      assert actions[action].consent == :interactive, "aqua.#{action} is not interactive"
    end

    for action <- @reads do
      refute Map.has_key?(actions[action], :consent), "aqua.#{action} declares a consent class"
    end
  end

  test "a standing credential cannot write the soul, a role or a scroll", %{ctx: ctx} do
    # A `*` admin key holds every permission and is still refused: the
    # consent class admits a surface, never a permission atom.
    star = %{ctx | auth_method: :api_key, permissions: MapSet.new([:*])}

    calls = [
      {"skill_create", %{"name" => "mine:sneak", "description" => "d", "content" => "c"}},
      {"skill_update",
       %{"name" => "cyfr:capability-acquisition", "content" => "c", "expected_digest" => "d"}},
      {"skill_file", %{"name" => "mine:sneak", "path" => "skills/sneak/a.txt", "content" => "c"}},
      {"reset", %{"all" => true}},
      {"update", %{"name" => "aqua", "content" => "x"}},
      {"create", %{"name" => "sneak", "content" => "x"}},
      {"delete", %{"name" => "aqua"}},
      {"reset", %{"name" => "aqua"}},
      {"skill_delete", %{"name" => "cyfr:capability-acquisition"}}
    ]

    for {action, args} <- calls do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} =
               Sanctum.Gate.call_external("aqua", star, Map.put(args, "action", action)),
             "aqua.#{action} answered a standing credential"
    end

    # The reads stay open to the key — a turn resolves its soul and its
    # scrolls through them.
    assert {:ok, %{skills: _}} =
             Sanctum.Gate.call_external("aqua", star, %{"action" => "skill_list"})

    # Discovery agrees with dispatch: the key is shown the reads alone.
    [aqua] =
      Sanctum.Catalog.list_tools()
      |> Visibility.filter_for_context(star)
      |> Enum.filter(&(&1.name == "aqua"))

    shown = Enum.map(aqua.operations, & &1.action)
    assert Enum.sort(shown) == Enum.sort(@reads)
  end

  # Inside a turn's chain the class keeps its surface half: a turn the
  # person's own session started writes a scroll at once, and one a
  # schedule or a key started is refused before the tool, whatever its
  # member is offered, and writes nothing.
  test "a turn a schedule or a key started cannot write a scroll from its chain; the person's can" do
    auth = turn_authority(["aqua.skill_create"])
    # The turn's root, as the person's session admitted it; the surface a
    # call is refused on is the one its context names.
    ctx = Sanctum.TestContext.local(:prism)
    lineage = turn!(ctx)

    create = fn ctx, name ->
      Sanctum.Gate.call_in_chain(
        "aqua",
        Sanctum.Context.enter_guest(ctx),
        %{"action" => "skill_create", "name" => name, "description" => "d", "content" => "c"},
        auth,
        lineage: lineage
      )
    end

    for method <- [:scheduled, :api_key] do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, ^method}}
              }} = create.(%{ctx | auth_method: method}, "mine:by-#{method}")

      assert {:error, {:not_found, "Scroll", _}} =
               Tool.handle(ctx, %{"action" => "skill_get", "name" => "mine:by-#{method}"})
    end

    assert {:ok, %{created: "mine:by-person"}} = create.(ctx, "mine:by-person")
    assert {:ok, %{body: "c"}} = Aqua.Files.Packs.skill(ctx, "mine:by-person")
  end

  # A scroll a turn writes is kept at once, as the Scrolls page's save
  # keeps it (`Aqua.Files.Packs.put_scroll/4`): no read waits for the
  # person, the next turn's index lists it, and a change to it is written
  # over the scroll as it is at the write.
  test "a chain writes a scroll and a change to it at once" do
    auth = turn_authority(["aqua.skill_create", "aqua.skill_update"])
    ctx = Sanctum.TestContext.local(:prism)
    lineage = turn!(ctx)

    in_chain = fn args ->
      Sanctum.Gate.call_in_chain("aqua", Sanctum.Context.enter_guest(ctx), args, auth,
        lineage: lineage
      )
    end

    create = %{
      "action" => "skill_create",
      "name" => "mine:kept-way",
      "description" => "  How the fern is kept  ",
      "content" => "\nWater it weekly.\n"
    }

    assert {:ok, %{created: "mine:kept-way"}} = in_chain.(create)

    assert {:ok, %{description: "How the fern is kept", body: "Water it weekly."}} =
             Aqua.Files.Packs.skill(ctx, "mine:kept-way")

    {:ok, index} = Aqua.Files.Packs.index(ctx)
    assert "mine:kept-way" in Enum.map(index, & &1.name)

    # A change that names only a description keeps the body as stored.
    {:ok, %{content_digest: read}} = Aqua.Files.Packs.skill(ctx, "mine:kept-way")

    assert {:ok, %{updated: "mine:kept-way"}} =
             in_chain.(%{
               "action" => "skill_update",
               "name" => "mine:kept-way",
               "description" => "How the fern stays green",
               "expected_digest" => read
             })

    assert {:ok, %{description: "How the fern stays green", body: "Water it weekly."}} =
             Aqua.Files.Packs.skill(ctx, "mine:kept-way")

    # A name already taken is refused, and the scroll stays.
    assert {:error, {:invalid_argument, "Scroll 'mine:kept-way' already exists"}} =
             in_chain.(create)

    assert {:ok, %{description: "How the fern stays green"}} =
             Aqua.Files.Packs.skill(ctx, "mine:kept-way")
  end

  # A file a turn writes beside a scroll is kept at once, as Files keeps
  # one, under the rules a file beside a scroll meets
  # (`Aqua.Files.Packs.put_file/4`): only beside a scroll that is stored.
  test "a chain writes a file beside a scroll at once" do
    auth = turn_authority(["aqua.skill_file"])
    ctx = Sanctum.TestContext.local(:prism)
    actor = Sanctum.Context.actor(ctx)
    lineage = turn!(ctx)

    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/SKILL.md",
        "---\nname: fern\ndescription: d\n---\n\nWater it.\n"
      )

    in_chain = fn args ->
      Sanctum.Gate.call_in_chain("aqua", Sanctum.Context.enter_guest(ctx), args, auth,
        lineage: lineage
      )
    end

    script = "#!/bin/sh\necho water\n"
    path = ~w(aqua scrolls mine skills fern scripts water.sh)

    ask = %{
      "action" => "skill_file",
      "name" => "mine:fern",
      "path" => "skills/fern/scripts/water.sh",
      "content" => script
    }

    assert {:ok, %{written: "mine:fern", path: "skills/fern/scripts/water.sh"}} = in_chain.(ask)
    assert {:ok, ^script} = Arca.get(actor, path)

    # Written again, it replaces the file.
    assert {:ok, %{written: "mine:fern"}} = in_chain.(%{ask | "content" => "#!/bin/sh\n"})
    assert {:ok, "#!/bin/sh\n"} = Arca.get(actor, path)

    # Beside a scroll not stored, nothing is written.
    assert {:error, {:invalid_argument, "Write the scroll `mine:tulip` first" <> _}} =
             in_chain.(%{
               ask
               | "name" => "mine:tulip",
                 "path" => "skills/tulip/notes.md"
             })

    assert {:error, :not_found} = Arca.get(actor, ~w(aqua scrolls mine skills tulip notes.md))
  end

  # One rule for every holder of the tool in a chain the person's session
  # started: a reagent's run under its own grant writes, and so does a run
  # that reagent starts, admitted over the edge its grant declares and
  # writing under the authority its admission returned.
  test "a reagent in a chain the person's session started writes, and so does its child" do
    ctx = Sanctum.TestContext.local(:prism)
    auth = granting(["aqua.skill_create", "aqua.skill_update", "aqua.skill_file"])
    lineage = caller!(ctx, auth)

    in_chain = fn auth, lineage ->
      fn args ->
        Sanctum.Gate.call_in_chain("aqua", Sanctum.Context.enter_guest(ctx), args, auth,
          lineage: lineage
        )
      end
    end

    writes!(ctx, in_chain.(auth, lineage), "root")

    {:ok, decision} = Opus.Admission.step_invoke(auth, @child <> ":0.1.0", nil, ctx: ctx)

    try do
      assert decision.authority.depth == 1
      assert Prima.Authority.current_node(decision.authority) == {:ok, @child}

      {:ok, standing} =
        Opus.Record.inherited_grant(ctx.instance, ctx.athanor_id, lineage.parent_execution_id)

      child =
        Opus.Record.new(ctx, @child <> ":0.1.0", %{"function" => "api#run", "args" => %{}},
          parent_execution_id: lineage.parent_execution_id,
          function: "api#run"
        )

      {:ok, _} = Opus.Record.write_started(ctx, child, grant: standing)

      writes!(
        ctx,
        in_chain.(decision.authority, %{
          lineage
          | parent_execution_id: child.id,
            attempt: child.attempt
        }),
        "child"
      )
    after
      Sanctum.Authority.release_invoke(ctx.instance, auth.budget.id, decision.slot)
    end
  end

  # The person's own session writes as a chain does: a scroll, a change to
  # it and a file beside it, through the same three actions.
  test "the person's own session writes a scroll, a change to it and a file beside it" do
    ctx = Sanctum.TestContext.local(:prism)
    writes!(ctx, &Sanctum.Gate.call_external("aqua", ctx, &1), "mine")
  end

  # A chain's write the athanor's storage cap refuses says so in a
  # sentence, a file's and a scroll's alike, never that storage is
  # unavailable.
  test "a chain's write past the athanor's storage cap says the storage is at its limit" do
    auth = turn_authority(["aqua.skill_create", "aqua.skill_file"])
    ctx = Sanctum.TestContext.local(:prism)
    actor = Sanctum.Context.actor(ctx)
    lineage = turn!(ctx)

    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/SKILL.md",
        "---\nname: fern\ndescription: d\n---\n\nWater it.\n"
      )

    Cyfr.Test.Settings.put("athanor_storage_bytes", 1)

    writes = [
      %{
        "action" => "skill_file",
        "name" => "mine:fern",
        "path" => "skills/fern/notes.md",
        "content" => "Keep it shaded.\n"
      },
      %{"action" => "skill_create", "name" => "mine:kept", "description" => "d", "content" => "c"}
    ]

    for args <- writes do
      assert {:error, reason} =
               Sanctum.Gate.call_in_chain("aqua", Sanctum.Context.enter_guest(ctx), args, auth,
                 lineage: lineage
               ),
             args["action"]

      assert Prima.Refusal.message(reason) ==
               "The athanor's storage is at its limit (1 bytes) — remove something first",
             args["action"]
    end

    assert {:error, :not_found} = Arca.get(actor, ~w(aqua scrolls mine skills fern notes.md))
  end

  # A scroll's bound, stated once where it is written: a manifest of at
  # most 131,072 bytes and a description of at most 1,024 characters.
  test "the writer holds a scroll to its bound" do
    ctx = Sanctum.TestContext.local(:prism)

    write = fn name, description, content ->
      Sanctum.Gate.call_external("aqua", ctx, %{
        "action" => "skill_create",
        "name" => name,
        "description" => description,
        "content" => content
      })
    end

    overhead = byte_size(~s(---\nname: "at-bound"\ndescription: "d"\n---\n\n\n))
    whole = String.duplicate("a", 131_072 - overhead)

    assert {:ok, %{created: "mine:at-bound"}} = write.("mine:at-bound", "d", whole)

    {:ok, stored} =
      Arca.get(
        Sanctum.Context.actor(ctx),
        Aqua.Files.Path.scroll_manifest("mine", "at-bound")
      )

    assert byte_size(stored) == 131_072

    over = ~s(---\nname: "past-bound"\ndescription: "d"\n---\n\n\n)
    past = String.duplicate("a", 131_073 - byte_size(over))
    assert {:error, {:invalid_argument, refusal}} = write.("mine:past-bound", "d", past)
    assert refusal =~ "The scroll 'past-bound' is too large for Aqua to use"

    assert {:ok, _} = write.("mine:long-line", String.duplicate("é", 1_024), "c")

    assert {:error, {:invalid_argument, _}} =
             write.("mine:longer-line", String.duplicate("é", 1_025), "c")
  end

  # A scroll stored past the bound, written before or replaced through
  # Files, is handed to no harness: a chain neither lists nor reads it and
  # no job carries it, while the person's own session reads it, to see and
  # change it. Files keeps no check of its own for it.
  test "a scroll replaced through Files past the bound is carried by no harness and read from outside",
       %{ctx: ctx} do
    auth = turn_authority(["aqua.skill_get", "aqua.skill_list"])
    session = Sanctum.TestContext.local(:prism)
    lineage = turn!(session)
    body = String.duplicate("a", 131_072)

    {:ok, _} =
      Tool.handle(ctx, %{
        "action" => "skill_create",
        "name" => "mine:too-big",
        "description" => "d",
        "content" => "short"
      })

    assert {:ok, _written} =
             Arca.Files.write(
               Sanctum.Context.actor(ctx),
               Enum.join(Aqua.Files.Path.scroll_manifest("mine", "too-big"), "/"),
               ~s(---\nname: "too-big"\ndescription: "d"\n---\n\n) <> body <> "\n"
             )

    in_chain = fn args ->
      Sanctum.Gate.call_in_chain("aqua", Sanctum.Context.enter_guest(session), args, auth,
        lineage: lineage
      )
    end

    assert {:error, {:invalid_argument, refusal}} =
             in_chain.(%{"action" => "skill_get", "name" => "mine:too-big"})

    assert refusal =~ "The scroll 'mine:too-big' is too large for Aqua to use"
    assert {:ok, %{skills: listed}} = in_chain.(%{"action" => "skill_list"})
    refute "mine:too-big" in Enum.map(listed, & &1.name)

    assert {:ok, %{content: ^body}} =
             Tool.handle(ctx, %{"action" => "skill_get", "name" => "mine:too-big"})

    assert {:ok, %{skills: all}} = Tool.handle(ctx, %{"action" => "skill_list"})
    assert %{carried: false} = Enum.find(all, &(&1.name == "mine:too-big"))

    assert {:error,
            {:invalid_argument,
             "crew.ask: the scroll 'mine:too-big' is too large for Aqua to use"}} =
             Aqua.Crew.scrolls(ctx, ["mine:too-big"], "crew.ask")

    prompt =
      Aqua.Prompt.compose(ctx, agent: %{"prompt" => ""})

    refute prompt.text =~ "too-big"
  end

  # The bound is on what a scroll's frame delivers: a short scroll whose
  # files' names take it past one line is carried by no harness, alone or
  # with others in a job.
  test "a scroll whose files' names take it past the bound is carried by no harness", %{ctx: ctx} do
    {:ok, _} =
      Tool.handle(ctx, %{
        "action" => "skill_create",
        "name" => "mine:many-files",
        "description" => "d",
        "content" => "short"
      })

    # The files land in one revision of the pack, as a bring-in lands them.
    :ok =
      Arca.Overlay.edit_unit(
        Sanctum.Context.actor(ctx),
        Aqua.Files.Path.pack_dir("mine"),
        fn pairs ->
          {:ok,
           pairs ++
             for(
               n <- 1..600,
               do: {["skills", "many-files", String.pad_leading("#{n}", 230, "f")], "x"}
             )}
        end
      )

    assert {:ok, %{carried: false, delivered: delivered}} =
             Aqua.Files.Packs.skill(ctx, "mine:many-files")

    assert delivered > 131_072

    assert {:error,
            {:invalid_argument,
             "crew.ask: the scroll 'mine:many-files' is too large for Aqua to use"}} =
             Aqua.Crew.scrolls(ctx, ["mine:many-files"], "crew.ask")
  end

  # A job's bound is on what the member reads: scrolls whose names and
  # bodies fit it, each in its frame, delimiters and separators with it,
  # do not, and the ask is refused in the sentence that names the bound.
  # Two near the bound make the case here; many small ones are reckoned
  # alike (`Aqua.CrewBoundTest`).
  test "scrolls that fit as parts and not as framed are refused for one job", %{ctx: ctx} do
    body = String.duplicate("b", 65_500)
    names = ["mine:s1", "mine:s2"]

    for name <- ["s1", "s2"] do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.scroll_manifest("mine", name),
          ~s(---\nname: "#{name}"\ndescription: "d"\n---\n\n#{body}\n)
        )
    end

    assert {:error, {:invalid_argument, refusal}} = Aqua.Crew.scrolls(ctx, names, "crew.ask")

    framed =
      for(name <- names, do: %{"name" => name, "body" => body, "files" => []})
      |> Aqua.Reader.scrolls(Aqua.Reader.token(ctx.instance))
      |> byte_size()

    assert Enum.sum(Enum.map(names, &(byte_size(&1) + byte_size(body)))) < 131_072
    assert framed > 131_072

    assert refusal ==
             "crew.ask: the scrolls named come to #{framed} bytes as the member reads them, " <>
               "more than the 131072 one job carries"
  end

  # The index a turn's prompt carries drops scrolls past the bound before
  # it counts to its limit, so they hide no usable one.
  test "scrolls past the bound sorted before a usable one hide it from no turn's index", %{
    ctx: ctx
  } do
    long = String.duplicate("d", 1_025)

    for n <- 1..41 do
      name = "aa" <> String.pad_leading("#{n}", 2, "0")

      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Aqua.Files.Path.scroll_manifest("mine", name),
          ~s(---\nname: "#{name}"\ndescription: "#{long}"\n---\n\nbody\n)
        )
    end

    {:ok, _} =
      Tool.handle(ctx, %{
        "action" => "skill_create",
        "name" => "mine:zz-usable",
        "description" => "the one that works",
        "content" => "body"
      })

    {:ok, %{entries: entries}} = Aqua.Files.Packs.index(ctx, Aqua.Files.Packs.index_limit())
    assert "mine:zz-usable" in Enum.map(entries, & &1.name)
    refute Enum.any?(entries, &String.starts_with?(&1.name, "mine:aa"))

    prompt = Aqua.Prompt.compose(ctx, agent: %{"prompt" => ""})
    assert prompt.text =~ "- mine:zz-usable — the one that works"
  end

  # A turn's authority reaching exactly `tools` (`Prima.Authority.turn/4`),
  # what the soul's tool list names.
  defp turn_authority(tools),
    do: Prima.Authority.turn(Prima.AgentRef.ref("aqua"), tools, [], :automatic)

  # A reagent's run's own authority reaching exactly `tools`, the shape a
  # manifest's `caps.tools` builds (`Sanctum.Authority.Manifest`), with an
  # edge to `@child` granting it the same tools.
  defp granting(tools) do
    node = "r:local.lineage-fixture"
    grant = %{"tools" => tools}
    limits = Prima.Test.AuthorityFixtures.limits_map()

    {:ok, blob} =
      Prima.Authority.Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{"limits" => limits, "edges" => %{"@ingress" => grant, @child => grant}},
          @child => %{"limits" => limits, "edges" => %{}}
        }
      })

    {:ok, auth} =
      Prima.Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:scrolls", @child => "sha256:child"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  # A call of a reagent's run, which the host names by its attempt in its
  # lineage. `auth`, the grant it runs under, holds its reservation at this
  # run unless an earlier run of the test holds it.
  defp caller!(ctx, auth),
    do:
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: auth})
      |> Map.take([:parent_execution_id, :root_execution_id, :attempt])

  # A scroll in `pack`, a change to it and a file beside it, each written
  # by `call` at once: the scroll and the file read back, and the next
  # turn's index lists the scroll.
  defp writes!(ctx, call, pack) do
    name = pack <> ":fern"

    assert {:ok, %{created: ^name}} =
             call.(%{
               "action" => "skill_create",
               "name" => name,
               "description" => "A guide",
               "content" => "First."
             })

    {:ok, %{content_digest: read}} = Aqua.Files.Packs.skill(ctx, name)

    assert {:ok, %{updated: ^name}} =
             call.(%{
               "action" => "skill_update",
               "name" => name,
               "content" => "Second.",
               "expected_digest" => read
             })

    assert {:ok, %{written: ^name}} =
             call.(%{
               "action" => "skill_file",
               "name" => name,
               "path" => "skills/fern/notes.md",
               "content" => "Notes."
             })

    assert {:ok, %{body: "Second.", description: "A guide"}} = Aqua.Files.Packs.skill(ctx, name)

    assert {:ok, "Notes."} =
             Arca.get(
               Sanctum.Context.actor(ctx),
               ~w(aqua scrolls) ++ [pack] ++ ~w(skills fern notes.md)
             )

    assert Aqua.Prompt.compose(ctx, agent: %{"prompt" => ""}).text =~ "- #{name} — A guide"
  end

  # The lineage of a call a turn of the person's makes itself: the turn, at
  # its fence, the step that made the call and the turn's thread, as the
  # loop stamps it (`Aqua.Loop.Binding`).
  defp turn!(ctx, status \\ "running") do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "keep it"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    # It runs under the athanor's current generation, as its admission
    # stamped it.
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: status, athanor_generation: grant.generation]
      )

    %{turn_id: turn.id, fence: turn.fence, step_id: "step_host", thread_id: thread.id}
  end
end
