# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.LayoutTest do
  @moduledoc """
  The `layout` tool: `get` answers the caller's document or the shipped
  default, `edit` holds a whole document to the layout's shape and
  publishes it fenced over the revision read; an edit over a newer
  revision is refused, a document that names an operation or a stream is
  refused and so is a document of another version, a tincture nobody
  installed is kept; a stored document of a version this code does not
  read answers the shipped default at its revision, which the next edit
  replaces, while bytes that no longer hold their digest are refused;
  `Compendium.layout/2` is the console's read of the same document, whose
  two canvases name the daily thread's and the workspace threads' and
  whose postures arrange the daily thread's tinctures. `arrange` writes a
  workspace thread's own arrangement over the revision read, and `get`
  with that thread answers it.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Compendium.Providers.Layout
  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "layout_tool_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    {:ok, ctx: person_ctx()}
  end

  defp person_ctx(user_id \\ Prima.UUID7.generate_id(Prima.PersonId.prefix())) do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user_id,
      athanor_id: Sanctum.TestContext.athanor_id(),
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  @vault %{
    "tincture" => "t:local.vault",
    "placement" => "window",
    "order" => 0,
    "geometry" => %{"x" => 1000, "y" => 500, "w" => 3000, "h" => 6000},
    "minimised" => false
  }
  @never_installed %{
    "tincture" => "t:acme.never-installed",
    "placement" => "tile",
    "order" => 1,
    "side" => "right",
    "share" => 2500,
    "minimised" => true
  }

  # The daily thread on `daily` and every workspace thread that names none
  # on `workspace`, the daily thread opening the vault as a window and a
  # tincture nobody installed as a minimised tile on the desk.
  defp document(daily \\ "t:local.canvas", workspace \\ "t:local.notes-canvas") do
    %{
      "version" => 4,
      "daily" => daily,
      "workspace" => workspace,
      "postures" => %{"desk" => %{"tinctures" => [@vault, @never_installed]}}
    }
  end

  # A document as an earlier CYFR stored it, which this one does not read.
  defp version_three do
    %{
      "version" => 3,
      "canvases" => [
        %{
          "id" => "main",
          "tincture" => "t:local.canvas",
          "postures" => %{"desk" => %{"tinctures" => [@vault]}}
        }
      ]
    }
  end

  # `bytes` published as the person's layout over `revision_read`, as an
  # earlier CYFR published its own documents.
  defp publish_bytes!(ctx, bytes, revision_read) do
    actor = Context.actor(ctx)
    {:ok, staged} = Arca.Storage.stage(actor, "layouts", bytes)
    {:ok, slot} = Arca.ControlPlane.member_slot(Arca.Test.SuiteBoot.instance())

    change = %Arca.FencedPublication.Change{
      resource: {:document, actor.athanor_id, Arca.Layouts.key(ctx.user_id)},
      staged: staged,
      digest: Prima.Digest.sha256(bytes)
    }

    {:ok, revision} =
      Arca.FencedPublication.publish(Arca.Test.SuiteBoot.instance(), change, revision_read, slot)

    revision
  end

  defp get(ctx, args \\ %{}), do: Layout.handle("layout", ctx, Map.put(args, "action", "get"))

  defp arrange(ctx, thread, arrangement, revision),
    do:
      Layout.handle("layout", ctx, %{
        "action" => "arrange",
        "thread" => thread,
        "arrangement" => arrangement,
        "revision" => revision
      })

  # A workspace thread of `actor`'s athanor, opened from today's daily thread.
  defp workspace!(%Prima.Actor{} = actor) do
    Arca.Test.Actor.athanor!(actor.athanor_id)
    {:ok, daily} = Arca.ThreadStorage.daily(actor, Date.utc_today())

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: "usr_moon",
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: "usr_moon",
        origin: :interactive
      })

    workspace
  end

  # The vault as a window and a tincture nobody installed as a minimised
  # tile on the desk, and the browser view a window.
  @arrangement %{
    "postures" => %{"desk" => %{"tinctures" => [@vault, @never_installed]}},
    "browser" => %{
      "placement" => "window",
      "order" => 2,
      "geometry" => %{"x" => 5800, "y" => 600, "w" => 4000, "h" => 6000},
      "minimised" => false
    }
  }

  defp edit(ctx, document, revision),
    do:
      Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => document,
        "revision" => revision
      })

  describe "the declaration" do
    test "get reads and edit and arrange write, on both planes, and none takes an operation or a stream" do
      [tool] = Layout.tools()
      assert tool.name == "layout"
      assert Layout.service() == "compendium"

      ops = Map.new(tool.operations, &{&1.action, &1})
      assert Enum.sort(Map.keys(ops)) == ["arrange", "edit", "get"]
      assert ops["get"].kind == :read
      assert ops["edit"].kind == :write
      assert ops["arrange"].kind == :write

      for {_action, op} <- ops do
        assert op.planes == [:external, :in_chain]
        refute Enum.any?(op.args, &(&1.name in ["operation", "stream", "grant"]))
      end
    end

    test "the descriptions name canvases, tinctures and placements, never apps, the desktop or floating" do
      [tool] = Layout.tools()

      described =
        [
          tool.description
          | Enum.flat_map(tool.operations, fn op ->
              [op.description | Enum.map(op.args, & &1.description)]
            end)
        ]
        |> Enum.join(" ")

      for word <- ["canvases", "tinctures", "window", "tile", "full"],
          do: assert(described =~ word)

      for word <- ["desktop", "slots", "card", "floating", ~r/\bapps?\b/],
          do: refute(described =~ word)
    end

    test "the provider is rostered, so the gate serves it" do
      assert Layout in Application.fetch_env!(:sanctum, :tool_providers)
      assert {:ok, {Layout, _meta}} = Sanctum.Catalog.lookup("layout")
    end
  end

  describe "get" do
    test "a person who never arranged one reads the shipped default at revision 0", %{ctx: ctx} do
      default = Prima.Layout.default()

      assert {:ok, answer} = get(ctx)
      assert answer.document == Prima.Layout.to_json(default)
      assert answer.revision == 0
      assert answer.digest == Prima.Layout.digest(default)
      assert answer.shipped_default

      assert %{"daily" => "t:local.canvas", "workspace" => "t:local.canvas"} = answer.document

      assert {:ok, %{posture: "hand", arrangement: []}} = get(ctx, %{"posture" => "hand"})

      assert {:ok,
              %{document: %Prima.Layout{daily: "t:local.canvas", workspace: "t:local.canvas"}}} =
               Compendium.layout(ctx, "desk")
    end

    test "a posture answers the daily thread's tinctures, and a posture the document does not name places nothing",
         %{ctx: ctx} do
      {:ok, _} = edit(ctx, document(), 0)

      assert {:ok, %{posture: "desk", arrangement: [@vault, @never_installed]}} =
               get(ctx, %{"posture" => "desk"})

      assert {:ok, %{arrangement: []}} = get(ctx, %{"posture" => "hand"})
      assert {:error, {:invalid_argument, _}} = get(ctx, %{"posture" => "wall"})
    end
  end

  describe "edit" do
    test "publishes the document, which get and the facade then read", %{ctx: ctx} do
      assert {:ok, %{revision: 1, digest: digest}} = edit(ctx, document(), 0)

      assert {:ok, answer} = get(ctx, %{"posture" => "desk"})
      assert answer.revision == 1
      assert answer.digest == digest
      refute answer.shipped_default
      assert answer.document == document()

      # A tincture nobody installed is kept.
      assert Enum.any?(answer.arrangement, &(&1["tincture"] == "t:acme.never-installed"))

      assert {:ok,
              %{
                revision: 1,
                document: %Prima.Layout{
                  daily: "t:local.canvas",
                  workspace: "t:local.notes-canvas"
                },
                arrangement: [%{tincture: "t:local.vault"}, %{tincture: "t:acme.never-installed"}]
              }} = Compendium.layout(ctx, "desk")
    end

    test "another canvas named for the daily thread, or for workspace threads, is read back and announced",
         %{ctx: ctx} do
      actor = Context.actor(ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, ctx.user_id))
      user_id = ctx.user_id

      {:ok, %{revision: 1}} = edit(ctx, document(), 0)
      assert_receive %Cyfr.Bus.LayoutPublished{user_id: ^user_id, revision: 1, thread: nil}

      {:ok, %{revision: 2}} = edit(ctx, document("t:alice.example.garden"), 1)
      assert_receive %Cyfr.Bus.LayoutPublished{user_id: ^user_id, revision: 2, thread: nil}

      assert {:ok, %{document: %Prima.Layout{daily: "t:alice.example.garden"} = read}} =
               Compendium.layout(ctx, "desk")

      assert read.workspace == "t:local.notes-canvas"

      {:ok, %{revision: 3}} = edit(ctx, document("t:alice.example.garden", "t:local.board"), 2)
      assert_receive %Cyfr.Bus.LayoutPublished{user_id: ^user_id, revision: 3, thread: nil}

      assert {:ok,
              %{
                revision: 3,
                document: %{"daily" => "t:alice.example.garden", "workspace" => "t:local.board"}
              }} = get(ctx)
    end

    test "an edit over a newer revision is refused and changes nothing", %{ctx: ctx} do
      {:ok, %{revision: 1}} = edit(ctx, document(), 0)
      {:ok, %{revision: 2}} = edit(ctx, document("t:local.second"), 1)

      assert {:error, {:conflict, sentence}} = edit(ctx, document("t:local.late"), 1)
      assert sentence =~ "revision 1"
      assert {:error, {:conflict, _}} = edit(ctx, document("t:local.late"), 0)

      assert {:ok, %{revision: 2, document: %{"daily" => "t:local.second"}}} = get(ctx)
    end

    test "a layout can only arrange: an operation, a stream or another version's document is refused",
         %{ctx: ctx} do
      with_action =
        put_in(document(), ["postures", "desk", "tinctures"], [
          Map.put(@vault, "action", "vault.list")
        ])

      with_stream = put_in(document(), ["postures", "desk", "stream"], "vault.status")
      with_canvases = Map.put(document(), "canvases", [])

      assert {:error, {:invalid_argument, _}} = edit(ctx, with_action, 0)
      assert {:error, {:invalid_argument, _}} = edit(ctx, with_stream, 0)
      assert {:error, {:invalid_argument, _}} = edit(ctx, with_canvases, 0)
      assert {:error, {:invalid_argument, sentence}} = edit(ctx, version_three(), 0)
      assert sentence =~ "version must be 4"
      assert {:error, {:invalid_argument, _}} = edit(ctx, %{"version" => 4}, 0)

      for key <- ~w(daily workspace) do
        assert {:error, {:invalid_argument, sentence}} =
                 edit(ctx, Map.delete(document(), key), 0)

        assert sentence =~ "lacks #{key}"
      end

      assert {:error, {:invalid_argument, _}} = edit(ctx, document(), -1)
      assert {:ok, %{shipped_default: true}} = get(ctx)
    end

    test "a stored version-3 document reads as the shipped default at its revision, and an edit there replaces it",
         %{ctx: ctx} do
      for revision <- 0..5, do: {:ok, _} = edit(ctx, document(), revision)
      assert publish_bytes!(ctx, Jason.encode!(version_three()), 6) == 7

      default = Prima.Layout.default()

      assert {:ok, answer} = get(ctx, %{"posture" => "desk"})

      assert Map.take(answer, [:document, :revision, :digest, :shipped_default, :arrangement]) ==
               %{
                 document: Prima.Layout.to_json(default),
                 revision: 7,
                 digest: Prima.Layout.digest(default),
                 shipped_default: true,
                 arrangement: []
               }

      assert {:ok, %{revision: 7, shipped_default: true}} = Compendium.layout(ctx, "desk")
      assert {:error, {:conflict, _}} = edit(ctx, document(), 6)
      assert {:ok, %{revision: 8}} = edit(ctx, document(), 7)

      assert {:ok, %{revision: 8, shipped_default: false, document: document}} = get(ctx)
      assert document == document()
    end

    test "stored bytes that no longer hold their digest are refused, not read as the default",
         %{ctx: ctx} do
      assert publish_bytes!(ctx, Jason.encode!(version_three()), 0) == 1
      key = Arca.Layouts.key(ctx.user_id)

      {1, _} =
        Arca.Repo.update_all(
          from(d in Arca.Schemas.FencedDocument,
            where: d.athanor_id == ^ctx.athanor_id and d.key == ^key
          ),
          set: [digest: "sha256:" <> String.duplicate("0", 64)]
        )

      assert {:error, {:corrupt, {:digest, "The layout"}}} = get(ctx)
      assert {:error, {:corrupt, _}} = Compendium.layout(ctx, "desk")
    end

    test "an edit refused for ownership answers the ownership refusal and publishes nothing",
         %{ctx: ctx} do
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      assert {:error, :not_owner} = edit(ctx, document(), 0)

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      assert {:ok, %{shipped_default: true, revision: 0}} = get(ctx)
    end

    test "a layout that places nothing is published, and arranges no tincture", %{ctx: ctx} do
      empty = %{
        "version" => 4,
        "daily" => "t:local.canvas",
        "workspace" => "t:local.canvas",
        "postures" => %{}
      }

      assert {:ok, %{revision: 1}} = edit(ctx, empty, 0)
      assert {:ok, %{arrangement: [], shipped_default: false}} = get(ctx, %{"posture" => "desk"})
      assert {:ok, %{arrangement: []}} = Compendium.layout(ctx, "hand")
    end

    test "a published layout is announced on the person's own topic, a refused one is not",
         %{ctx: ctx} do
      actor = Context.actor(ctx)
      other = person_ctx()
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, ctx.user_id))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, other.user_id))
      user_id = ctx.user_id
      athanor_id = ctx.athanor_id

      {:ok, %{revision: 1}} = edit(ctx, document(), 0)

      assert_receive %Cyfr.Bus.LayoutPublished{
        kind: :published,
        user_id: ^user_id,
        athanor_id: ^athanor_id,
        revision: 1
      }

      {:error, {:conflict, _}} = edit(ctx, document("t:local.late"), 0)
      refute_received %Cyfr.Bus.LayoutPublished{}

      {:ok, %{revision: 1}} = edit(other, document(), 0)
      other_id = other.user_id
      assert_receive %Cyfr.Bus.LayoutPublished{user_id: ^other_id}
      refute_receive %Cyfr.Bus.LayoutPublished{}, 50
    end

    test "each person arranges their own", %{ctx: ctx} do
      other = person_ctx()
      {:ok, %{revision: 1}} = edit(ctx, document("t:local.mine"), 0)

      assert {:ok, %{shipped_default: true, revision: 0}} = get(other)
      assert {:ok, %{revision: 1}} = edit(other, document("t:local.theirs"), 0)

      assert {:ok, %{document: %Prima.Layout{daily: "t:local.mine"}}} =
               Compendium.layout(ctx, "desk")

      assert {:ok, %{document: %Prima.Layout{daily: "t:local.theirs"}}} =
               Compendium.layout(other, "desk")
    end
  end

  describe "a workspace thread's arrangement" do
    test "arrange writes it and get with the thread answers it with its revision, the layout unchanged",
         %{ctx: ctx} do
      thread = workspace!(Context.actor(ctx)).id

      assert {:ok, %{thread: ^thread, document: %{"postures" => %{}}, revision: 0}} =
               get(ctx, %{"thread" => thread})

      assert {:ok, %{thread: ^thread, revision: 1}} = arrange(ctx, thread, @arrangement, 0)

      assert {:ok, %{thread: ^thread, document: @arrangement, revision: 1}} =
               get(ctx, %{"thread" => thread})

      assert {:ok, %{shipped_default: true, revision: 0}} = get(ctx)
    end

    test "get with the thread and a posture answers that posture's tinctures of the thread",
         %{ctx: ctx} do
      thread = workspace!(Context.actor(ctx)).id
      {:ok, %{revision: 1}} = arrange(ctx, thread, @arrangement, 0)

      assert {:ok, %{posture: "desk", arrangement: [@vault, @never_installed], revision: 1}} =
               get(ctx, %{"thread" => thread, "posture" => "desk"})

      assert {:ok, %{posture: "hand", arrangement: []}} =
               get(ctx, %{"thread" => thread, "posture" => "hand"})
    end

    test "a write over an older revision is refused and leaves the arrangement as it stands",
         %{ctx: ctx} do
      actor = Context.actor(ctx)
      thread = workspace!(actor).id
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, ctx.user_id))
      user_id = ctx.user_id

      {:ok, %{revision: 1}} = arrange(ctx, thread, @arrangement, 0)
      assert_receive %Cyfr.Bus.LayoutPublished{user_id: ^user_id, thread: ^thread, revision: 1}

      later = %{"postures" => %{"hand" => %{"tinctures" => []}}}
      assert {:error, {:conflict, _}} = arrange(ctx, thread, later, 0)
      refute_received %Cyfr.Bus.LayoutPublished{}

      assert {:ok, %{document: @arrangement, revision: 1}} = get(ctx, %{"thread" => thread})
      assert {:ok, %{revision: 2}} = arrange(ctx, thread, later, 1)
      assert {:ok, %{document: ^later, revision: 2}} = get(ctx, %{"thread" => thread})
    end

    test "another athanor's thread, and a thread of another kind, are not found", %{ctx: ctx} do
      theirs = workspace!(Arca.Test.Actor.in_athanor(Prima.UUID7.generate_id("ath"))).id
      {:ok, daily} = Arca.ThreadStorage.daily(Context.actor(ctx), Date.utc_today())

      for thread <- [theirs, daily.id] do
        assert {:error, {:not_found, "Workspace thread", ^thread}} =
                 arrange(ctx, thread, @arrangement, 0)

        assert {:error, {:not_found, "Workspace thread", ^thread}} =
                 get(ctx, %{"thread" => thread})
      end
    end

    test "a stored arrangement that no longer reads is unavailable, not a digest refusal",
         %{ctx: ctx} do
      thread = workspace!(Context.actor(ctx)).id

      {1, _} =
        from(t in Arca.Schemas.Thread, where: t.id == ^thread)
        |> Arca.Repo.update_all(set: [arrangement: "{}"])

      assert {:error, {:unavailable, "Layout"}} = get(ctx, %{"thread" => thread})
      assert {:error, {:unavailable, "Layout"}} = arrange(ctx, thread, @arrangement, 0)
    end

    test "a deleted thread's arrangement goes with it", %{ctx: ctx} do
      actor = Context.actor(ctx)
      thread = workspace!(actor).id
      {:ok, %{revision: 1}} = arrange(ctx, thread, @arrangement, 0)

      assert {:ok, _} = Arca.Test.Deletion.delete(actor, thread)

      assert {:error, {:not_found, "Workspace thread", ^thread}} =
               get(ctx, %{"thread" => thread})
    end

    test "an arrangement is held to its shape", %{ctx: ctx} do
      thread = workspace!(Context.actor(ctx)).id

      for refused <- [
            %{},
            %{"postures" => %{"desk" => %{"tinctures" => [@vault, @vault]}}},
            %{"postures" => %{}, "canvas" => "t:local.canvas"},
            %{"postures" => %{}, "browser" => Map.delete(@vault, "geometry")},
            %{"postures" => %{}, "browser" => %{"placement" => "full", "order" => 0}}
          ] do
        assert {:error, {:invalid_argument, _}} = arrange(ctx, thread, refused, 0),
               inspect(refused)
      end

      assert {:ok, %{revision: 0}} = get(ctx, %{"thread" => thread})
    end

    test "a view is a window: edit and arrange refuse one placed full or as a tile",
         %{ctx: ctx} do
      thread = workspace!(Context.actor(ctx)).id

      for view <- [
            %{"placement" => "full", "order" => 0, "minimised" => false},
            %{
              "placement" => "tile",
              "order" => 0,
              "side" => "right",
              "share" => 3000,
              "minimised" => false
            }
          ] do
        assert {:error, {:invalid_argument, said}} =
                 edit(ctx, Map.put(document(), "playground", view), 0)

        assert said =~ "the layout's playground: the placement must be window", said

        for key <- ["browser", "playground"] do
          assert {:error, {:invalid_argument, said}} =
                   arrange(ctx, thread, %{"postures" => %{}, key => view}, 0)

          assert said =~ "the arrangement's #{key}: the placement must be window", said
        end
      end

      assert {:ok, %{revision: 0}} = get(ctx, %{"thread" => thread})
    end
  end

  test "a caller that is not a person has no layout" do
    server = Sanctum.TestContext.local()

    assert {:error, {:invalid_argument, _}} = get(server)
    assert {:error, {:invalid_argument, _}} = edit(server, document(), 0)
    assert {:error, {:invalid_argument, _}} = Compendium.layout(server, "desk")
    assert {:error, {:invalid_argument, _}} = get(server, %{"thread" => "thread_x"})
    assert {:error, {:invalid_argument, _}} = arrange(server, "thread_x", @arrangement, 0)
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of layout declares what it answers" do
      [tool] = Layout.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # A caller shown one action of layout learns of no other from the
    # words of its answers: an entry's and its fields' descriptions. Field
    # names are no description.
    test "a view of one action names no other action in an answer's description" do
      [tool] = Layout.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        words = described(Prima.Operation.restrict(tool, [action]))
        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end

      # The answers' words are among those read: a word only an answer of
      # get says.
      assert "shipped" in described(Prima.Operation.restrict(tool, ["get"]))
    end

    test "each success is its declared entry", %{ctx: ctx} do
      held = &Prima.Test.Answers.assert_answer(Layout, "layout", &1, &2, &3)

      assert %{shipped_default: true} = held.("get", "layout", get(ctx))
      held.("edit", "published", edit(ctx, document(), 0))

      assert %{arrangement: [_, _]} =
               held.("get", "layout_posture", get(ctx, %{"posture" => "desk"}))

      thread = workspace!(Context.actor(ctx)).id
      held.("get", "thread", get(ctx, %{"thread" => thread}))
      held.("arrange", "arranged", arrange(ctx, thread, @arrangement, 0))

      assert %{arrangement: [_, _]} =
               held.(
                 "get",
                 "thread_posture",
                 get(ctx, %{"thread" => thread, "posture" => "desk"})
               )
    end
  end

  defp described(view) do
    [Map.get(view, :output_schema)]
    |> descriptions()
    |> Enum.join(" ")
    |> String.downcase()
    |> String.split(~r/[^a-z_]+/)
  end

  defp descriptions(%{} = schema) do
    Enum.flat_map(schema, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
