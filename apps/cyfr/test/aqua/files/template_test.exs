# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.TemplateTest do
  @moduledoc """
  The shipped Aqua tree as the athanor's own: a fill copies it in, a
  release that changes the seed changes nothing until a reset asks for it,
  an edited copy is restored by `reset/2` while member work is kept
  (`all: true` for the exact shipped set), a copy still holding an
  earlier release's text follows the seed with the person's choices kept
  (`follow/2`) while one they changed is kept, no pack of scrolls is part of
  the template, and `seed_check/1` fails loud on a v2 or empty
  mount.
  """

  use ExUnit.Case, async: false

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath
  alias Aqua.Files.Template, as: AquaTemplate

  setup tags do
    # A unit is published by its row: every fill, reset and status reads one.
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "aqua_template_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    template = Path.join(seed, "aqua")

    prev_seed = Application.fetch_env!(:arca, :seed_path)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Application.put_env(:arca, :seed_path, seed)

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    write_seed!(template, "v1")

    {:ok, template: template, ctx: Sanctum.TestContext.local()}
  end

  defp write_seed!(template, marker) do
    crew = Path.join(template, "crew")
    File.mkdir_p!(crew)

    File.write!(Path.join(template, "aqua.md"), """
    ---
    title: A.Q.U.A.
    ---

    soul prompt #{marker}
    """)

    # A crew member has no prompt: its line says which copy is read.
    File.write!(Path.join(crew, "scribe.md"), """
    ---
    title: Scribe
    description: writes things #{marker}
    ---
    """)
  end

  # What a fill does for the tree: every shipped unit copied in.
  defp fill!(ctx),
    do: {:ok, _} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), "aqua")

  test "a fill copies the shipped tree in; until then the athanor has no soul", %{ctx: ctx} do
    assert :ok = AquaTemplate.seed_check(Arca.Test.SuiteBoot.instance())
    assert {:error, :not_found} = AquaAgent.get(ctx, "aqua")

    fill!(ctx)

    assert {:ok, agents, []} = AquaAgent.list(ctx)
    assert Enum.map(agents, & &1.name) == ["aqua", "scribe"]
    assert {:ok, %{prompt: "soul prompt v1"}} = AquaAgent.get(ctx, "aqua")

    # Real units of the athanor's own: the soul and the crew member.
    assert {:ok, [_, _]} = Arca.list_recursive(Sanctum.Context.actor(ctx), ["aqua"])
  end

  test "a release's change to the seed is not pushed; a reset brings it in", %{
    ctx: ctx,
    template: template
  } do
    fill!(ctx)
    {:ok, scribe} = AquaAgent.get(ctx, "scribe")

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("scribe"),
        AquaAgent.serialize(%{scribe | description: "ours"})
      )

    # The operator's mount moves (a new release, a live edit): nothing in
    # the athanor changes, edited or not.
    write_seed!(template, "v2")

    assert {:ok, %{prompt: "soul prompt v1"}} = AquaAgent.get(ctx, "aqua")
    assert {:ok, %{description: "ours"}} = AquaAgent.get(ctx, "scribe")

    # A reset restores every copy that differs from what NOW ships — the
    # edited crew member and the soul the release changed alike.
    assert {:ok, %{reverted: ["aqua/aqua.md", "aqua/crew/scribe.md"], kept: []}} =
             reset(ctx, false)

    assert {:ok, %{description: "writes things v2"}} = AquaAgent.get(ctx, "scribe")
    assert {:ok, %{prompt: "soul prompt v2"}} = AquaAgent.get(ctx, "aqua")
  end

  # The rules file is a shipped unit of its own beside the soul: a fill
  # copies the default in, Files edits it in place and refuses its
  # deletion, and a release with another default reaches a new athanor
  # while an edited copy stays byte for byte.
  test "the rules file: copied by a fill, edited in Files, never deleted, never overwritten", %{
    ctx: ctx,
    template: template
  } do
    File.write!(Path.join(template, "rules.md"), "default A\n")
    fill!(ctx)
    actor = Sanctum.Context.actor(ctx)

    assert {:ok, %{content: "default A\n"}} = Arca.Files.read(actor, "aqua/rules.md")

    assert {:ok, %{written: "aqua/rules.md"}} =
             Arca.Files.write(actor, "aqua/rules.md", "ours\n")

    assert Arca.Files.delete(actor, "aqua/rules.md") ==
             {:error,
              {:invalid_argument, "'aqua/rules.md' comes with CYFR and cannot be deleted"}}

    # A release carries default B: the edited copy is the athanor's, and a
    # new athanor's fill copies B.
    File.write!(Path.join(template, "rules.md"), "default B\n")
    assert {:ok, %{content: "ours\n"}} = Arca.Files.read(actor, "aqua/rules.md")

    assert {:ok, [%{path: "aqua/aqua.md"}, %{path: "aqua/crew/scribe.md"}, rules]} =
             AquaTemplate.status(ctx)

    assert rules == %{path: "aqua/rules.md", state: :bundled_modified}

    {_ath_a, other} = Sanctum.TestContext.two_contexts()
    fill!(other)

    assert {:ok, %{content: "default B\n"}} =
             Arca.Files.read(Sanctum.Context.actor(other), "aqua/rules.md")
  end

  test "status/1 tells shipped, modified, and own apart, and lists no pack", %{
    ctx: ctx,
    template: template
  } do
    # CYFR's own pack ships beside the soul, and is no file of the template.
    pack = Path.join([template, "scrolls", "cyfr"])
    File.mkdir_p!(Path.join(pack, "skills/pdf"))
    File.write!(Path.join(pack, ".cyfr-pack.json"), ~s({"origin": "cyfr", "on": true}))
    File.write!(Path.join(pack, "skills/pdf/SKILL.md"), "---\nname: pdf\n---\n\nv1\n")
    fill!(ctx)

    {:ok, scribe} = AquaAgent.get(ctx, "scribe")

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("scribe"),
        AquaAgent.serialize(%{scribe | description: "ours"})
      )

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("mine"),
        AquaAgent.serialize(%{scribe | name: "mine"})
      )

    # A crew member the seed ships later is not the athanor's until pulled.
    File.write!(Path.join([template, "crew", "later.md"]), "---\ntitle: Later\n---\n")

    assert {:ok,
            [
              %{path: "aqua/aqua.md", state: :bundled},
              %{path: "aqua/crew/mine.md", state: :user},
              %{path: "aqua/crew/scribe.md", state: :bundled_modified}
            ]} = AquaTemplate.status(ctx)
  end

  # Aqua's own file holds the person's settings beside its prompt: the
  # crew member it runs on and what it may use. Setting them leaves it a
  # shipped copy, which a reset leaves alone; its prompt's words are what
  # make it edited, and a reset of them keeps the member it runs on.
  test "Aqua's own file is edited by its prompt's words, never by its settings", %{ctx: ctx} do
    fill!(ctx)
    actor = Sanctum.Context.actor(ctx)
    {:ok, soul} = AquaAgent.get(ctx, "aqua")
    set = %{soul | member: "scribe", tools: ["files.read"]}
    :ok = Arca.put(actor, AquaPath.soul_file(), AquaAgent.serialize(set))

    assert {:ok, [%{path: "aqua/aqua.md", state: :bundled} | _]} = AquaTemplate.status(ctx)
    assert {:ok, %{reverted: []}} = reset(ctx, false)
    assert {:ok, %{member: "scribe"}} = AquaAgent.get(ctx, "aqua")

    :ok = Arca.put(actor, AquaPath.soul_file(), AquaAgent.serialize(%{set | prompt: "ours"}))

    assert {:ok, [%{path: "aqua/aqua.md", state: :bundled_modified} | _]} =
             AquaTemplate.status(ctx)

    # Indenting the prompt's first line changes what a turn receives (its
    # Markdown), so it reads edited, and a reset puts the shipped words back.
    indented = %{set | prompt: "    " <> soul.prompt}
    :ok = Arca.put(actor, AquaPath.soul_file(), AquaAgent.serialize(indented))

    assert {:ok, [%{path: "aqua/aqua.md", state: :bundled_modified} | _]} =
             AquaTemplate.status(ctx)

    assert {:ok, %{reverted: reverted}} = reset(ctx, false)
    assert "aqua/aqua.md" in reverted
    assert {:ok, %{prompt: prompt, member: "scribe"}} = AquaAgent.get(ctx, "aqua")
    assert prompt == soul.prompt
    assert {:ok, [%{path: "aqua/aqua.md", state: :bundled} | _]} = AquaTemplate.status(ctx)
  end

  describe "follow/2" do
    # The soul and the rules file as 0.6.0-alpha.22 shipped them, texts
    # `Aqua.Files.Shipped` knows; the seed here ships other words, as a
    # newer release's would.
    @alpha22_soul Path.expand("../../support/fixtures/aqua_alpha22.md", __DIR__)
    @shipped_rules Path.expand("../../../../../seed/aqua/rules.md", __DIR__)

    test "an earlier release's soul follows to the seed's prompt; the person's choices stay",
         %{ctx: ctx} do
      fill!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {:ok, old} = AquaAgent.parse("aqua", File.read!(@alpha22_soul))

      chosen = %{
        old
        | member: "scribe",
          tools: ["files.read"],
          tools_mode: :manual,
          disabled: true,
          title: "Mine"
      }

      :ok = Arca.put(actor, AquaPath.soul_file(), AquaAgent.serialize(chosen))

      assert {:ok, ["aqua/aqua.md"]} = AquaTemplate.follow(ctx)

      assert {:ok,
              %{
                prompt: "soul prompt v1",
                member: "scribe",
                tools: ["files.read"],
                tools_mode: :manual,
                disabled: true,
                title: "Mine"
              }} = AquaAgent.get(ctx, "aqua")

      assert {:ok, [%{path: "aqua/aqua.md", state: :bundled} | _]} = AquaTemplate.status(ctx)
      # Done once: the next call finds the release's text and does nothing.
      assert {:ok, []} = AquaTemplate.follow(ctx)
    end

    test "a soul as alpha.19 shipped it, which offered other tools, is kept", %{ctx: ctx} do
      fill!(ctx)
      actor = Sanctum.Context.actor(ctx)
      alpha19 = File.read!(Path.expand("../../support/fixtures/aqua_alpha19.md", __DIR__))
      :ok = Arca.put(actor, AquaPath.soul_file(), alpha19)

      assert {:ok, []} = AquaTemplate.follow(ctx)
      assert {:ok, ^alpha19} = Arca.get(actor, AquaPath.soul_file())
    end

    test "a soul the person changed is kept as they made it", %{ctx: ctx} do
      fill!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {:ok, old} = AquaAgent.parse("aqua", File.read!(@alpha22_soul))
      ours = AquaAgent.serialize(%{old | prompt: old.prompt <> "\nAnd my own line."})
      :ok = Arca.put(actor, AquaPath.soul_file(), ours)

      assert {:ok, []} = AquaTemplate.follow(ctx)
      assert {:ok, ^ours} = Arca.get(actor, AquaPath.soul_file())

      assert {:ok, [%{path: "aqua/aqua.md", state: :bundled_modified} | _]} =
               AquaTemplate.status(ctx)
    end

    test "a copy already the release's changes nothing", %{ctx: ctx} do
      fill!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {:ok, before} = Arca.get(actor, AquaPath.soul_file())
      {:ok, mark} = Arca.Overlay.change_mark(actor, AquaPath.soul_file())

      assert {:ok, []} = AquaTemplate.follow(ctx)
      assert {:ok, ^before} = Arca.get(actor, AquaPath.soul_file())
      assert {:ok, ^mark} = Arca.Overlay.change_mark(actor, AquaPath.soul_file())

      # Any edit of the copy moves its mark, which a follow compares as it
      # commits.
      :ok = Arca.put(actor, AquaPath.soul_file(), before)
      assert {:ok, %{ready: true} = moved} = Arca.Overlay.change_mark(actor, AquaPath.soul_file())
      assert moved.generation > mark.generation
    end

    test "the rules file follows by its bytes when they are an earlier release's, and an " <>
           "edited one is kept",
         %{ctx: ctx, template: template} do
      File.write!(Path.join(template, "rules.md"), "rules a newer release ships\n")
      fill!(ctx)
      actor = Sanctum.Context.actor(ctx)

      :ok = Arca.put(actor, AquaPath.rules_file(), File.read!(@shipped_rules))
      assert {:ok, ["aqua/rules.md"]} = AquaTemplate.follow(ctx)
      assert {:ok, "rules a newer release ships\n"} = Arca.get(actor, AquaPath.rules_file())

      :ok = Arca.put(actor, AquaPath.rules_file(), "my own rules\n")
      assert {:ok, []} = AquaTemplate.follow(ctx)
      assert {:ok, "my own rules\n"} = Arca.get(actor, AquaPath.rules_file())
    end
  end

  test "reset restores edited copies, pulls what ships, and KEEPS athanor-made agents", %{
    ctx: ctx,
    template: template
  } do
    fill!(ctx)
    {:ok, scribe} = AquaAgent.get(ctx, "scribe")

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("scribe"),
        AquaAgent.serialize(%{scribe | description: "ours"})
      )

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("mine"),
        AquaAgent.serialize(%{scribe | name: "mine"})
      )

    File.write!(Path.join([template, "crew", "later.md"]), "---\ntitle: Later\n---\n")

    assert {:ok,
            %{
              reverted: ["aqua/crew/later.md", "aqua/crew/scribe.md"],
              kept: ["aqua/crew/mine.md"]
            }} = reset(ctx, false)

    assert {:ok, %{description: "writes things v1"}} = AquaAgent.get(ctx, "scribe")
    assert {:ok, %{title: "Later"}} = AquaAgent.get(ctx, "later")
    assert {:ok, _} = AquaAgent.get(ctx, "mine")
  end

  test "reset all: true produces exactly the shipped set — athanor-made agents go too", %{
    ctx: ctx
  } do
    fill!(ctx)
    {:ok, scribe} = AquaAgent.get(ctx, "scribe")

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("scribe"),
        AquaAgent.serialize(%{scribe | description: "ours"})
      )

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("mine"),
        AquaAgent.serialize(%{scribe | name: "mine"})
      )

    assert {:ok, %{reverted: reverted, kept: []}} = reset(ctx, true)
    assert Enum.sort(reverted) == ["aqua/crew/mine.md", "aqua/crew/scribe.md"]

    assert {:ok, %{description: "writes things v1"}} = AquaAgent.get(ctx, "scribe")
    assert {:error, :not_found} = AquaAgent.get(ctx, "mine")
    assert {:ok, [_, _]} = Arca.list_recursive(Sanctum.Context.actor(ctx), ["aqua"])
  end

  test "reset refuses before changing anything when the install ships no template", %{
    ctx: ctx,
    template: template
  } do
    fill!(ctx)

    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        AquaPath.agent_file("mine"),
        "---\ntitle: Mine\n---\n"
      )

    # The install loses its template: reset must refuse and leave the
    # athanor's own work intact — deleting first would destroy the only
    # agents left in existence.
    File.rm_rf!(template)
    File.mkdir_p!(template)

    assert {:error, :template_missing} = AquaTemplate.reset(ctx, false, "sha256:none")
    assert {:error, :template_missing} = AquaTemplate.reset(ctx, true, "sha256:none")
    assert {:ok, _} = Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file("mine"))
    assert {:ok, _} = Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file("scribe"))
  end

  test "seed_check/1 fails loud on broken install media", %{template: template} do
    assert :ok = AquaTemplate.seed_check(Arca.Test.SuiteBoot.instance())

    # A tree without a soul is no template at all.
    File.rm!(Path.join([template, "aqua.md"]))
    assert {:error, :template_missing} = AquaTemplate.seed_check(Arca.Test.SuiteBoot.instance())
  end

  # A reset as its card presses it: with the fingerprint `plan/2` answers.
  defp reset(ctx, all?) do
    {:ok, %{shown: shown}} = AquaTemplate.plan(ctx, all?)
    AquaTemplate.reset(ctx, all?, shown)
  end
end
