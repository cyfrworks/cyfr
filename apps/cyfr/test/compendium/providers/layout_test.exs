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
  replaces, while bytes that no longer hold their digest are refused; `Compendium.layout/2` is the console's read of the same document,
  each posture arranging every canvas in order. `arrange` writes a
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
      authenticated: true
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

  # Two canvases: `main` on `canvas`, opening the vault as a window and a
  # tincture nobody installed as a minimised tile on the desk; and
  # `notes`, opening nothing.
  defp document(canvas \\ "t:local.canvas") do
    %{
      "version" => 3,
      "canvases" => [
        %{
          "id" => "main",
          "tincture" => canvas,
          "postures" => %{"desk" => %{"tinctures" => [@vault, @never_installed]}}
        },
        %{"id" => "notes", "tincture" => "t:local.notes-canvas", "postures" => %{}}
      ]
    }
  end

  # A document as an earlier CYFR stored it, which this one does not read.
  defp version_two do
    %{
      "version" => 2,
      "canvases" => [
        %{
          "id" => "main",
          "tincture" => "t:local.canvas",
          "postures" => %{
            "desk" => %{
              "tinctures" => [
                %{"tincture" => "t:local.vault", "mode" => "column", "order" => 0}
              ],
              "floating" => []
            }
          }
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
  # tile on the desk, and the browser view full.
  @arrangement %{
    "postures" => %{"desk" => %{"tinctures" => [@vault, @never_installed]}},
    "browser" => %{"placement" => "full", "order" => 2, "minimised" => false}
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

      assert {:ok,
              %{
                posture: "hand",
                arrangement: [
                  %{"id" => "main", "tincture" => "t:local.canvas", "tinctures" => []}
                ]
              }} = get(ctx, %{"posture" => "hand"})
    end

    test "each canvas is arranged in order, and a posture a canvas does not name places nothing",
         %{ctx: ctx} do
      {:ok, _} = edit(ctx, document(), 0)

      assert {:ok, %{arrangement: [main, notes]}} = get(ctx, %{"posture" => "desk"})

      assert main == %{
               "id" => "main",
               "tincture" => "t:local.canvas",
               "tinctures" => [@vault, @never_installed]
             }

      assert notes == %{
               "id" => "notes",
               "tincture" => "t:local.notes-canvas",
               "tinctures" => []
             }

      assert {:ok, %{arrangement: [%{"tinctures" => []}, %{"tinctures" => []}]}} =
               get(ctx, %{"posture" => "hand"})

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
      assert Enum.any?(
               hd(answer.arrangement)["tinctures"],
               &(&1["tincture"] == "t:acme.never-installed")
             )

      assert {:ok,
              %{
                revision: 1,
                arrangement: [%{id: "main", tincture: "t:local.canvas"}, %{id: "notes"}]
              } = read} = Compendium.layout(ctx, "desk")

      assert %Prima.Layout{} = read.document
    end

    test "an edit over a newer revision is refused and changes nothing", %{ctx: ctx} do
      {:ok, %{revision: 1}} = edit(ctx, document(), 0)
      {:ok, %{revision: 2}} = edit(ctx, document("t:local.second"), 1)

      assert {:error, {:conflict, sentence}} = edit(ctx, document("t:local.late"), 1)
      assert sentence =~ "revision 1"
      assert {:error, {:conflict, _}} = edit(ctx, document("t:local.late"), 0)

      assert {:ok, %{revision: 2, arrangement: [%{"tincture" => "t:local.second"} | _]}} =
               get(ctx, %{"posture" => "desk"})
    end

    test "a layout can only arrange: an operation, a stream or another version's document is refused",
         %{ctx: ctx} do
      [app | _] = hd(document()["canvases"])["postures"]["desk"]["tinctures"]

      with_action =
        update_in(document(), ["canvases"], fn [main | rest] ->
          [
            put_in(main, ["postures", "desk", "tinctures"], [Map.put(app, "action", "vault.list")])
            | rest
          ]
        end)

      with_stream =
        update_in(document(), ["canvases"], fn [main | rest] ->
          [put_in(main, ["postures", "desk", "stream"], "vault.status") | rest]
        end)

      assert {:error, {:invalid_argument, _}} = edit(ctx, with_action, 0)
      assert {:error, {:invalid_argument, _}} = edit(ctx, with_stream, 0)
      assert {:error, {:invalid_argument, sentence}} = edit(ctx, version_two(), 0)
      assert sentence =~ "version must be 3"
      assert {:error, {:invalid_argument, _}} = edit(ctx, %{"version" => 3}, 0)
      assert {:error, {:invalid_argument, _}} = edit(ctx, document(), -1)
      assert {:ok, %{shipped_default: true}} = get(ctx)
    end

    test "a stored version-2 document reads as the shipped default at its revision, and an edit there replaces it",
         %{ctx: ctx} do
      for revision <- 0..5, do: {:ok, _} = edit(ctx, document(), revision)
      assert publish_bytes!(ctx, Jason.encode!(version_two()), 6) == 7

      default = Prima.Layout.default()

      assert {:ok, answer} = get(ctx, %{"posture" => "desk"})

      assert Map.take(answer, [:document, :revision, :digest, :shipped_default, :arrangement]) ==
               %{
                 document: Prima.Layout.to_json(default),
                 revision: 7,
                 digest: Prima.Layout.digest(default),
                 shipped_default: true,
                 arrangement: [
                   %{"id" => "main", "tincture" => "t:local.canvas", "tinctures" => []}
                 ]
               }

      assert {:ok, %{revision: 7, shipped_default: true}} = Compendium.layout(ctx, "desk")
      assert {:error, {:conflict, _}} = edit(ctx, document(), 6)
      assert {:ok, %{revision: 8}} = edit(ctx, document(), 7)

      assert {:ok, %{revision: 8, shipped_default: false, document: document}} = get(ctx)
      assert document == document()
    end

    test "stored bytes that no longer hold their digest are refused, not read as the default",
         %{ctx: ctx} do
      assert publish_bytes!(ctx, Jason.encode!(version_two()), 0) == 1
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

    test "an empty layout is published, and arranges no canvas", %{ctx: ctx} do
      assert {:ok, %{revision: 1}} = edit(ctx, %{"version" => 3, "canvases" => []}, 0)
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

      assert {:ok, %{arrangement: [%{tincture: "t:local.mine"} | _]}} =
               Compendium.layout(ctx, "desk")

      assert {:ok, %{arrangement: [%{tincture: "t:local.theirs"} | _]}} =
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

      assert {:ok, _} = Arca.ThreadStorage.delete(actor, thread)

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
  end

  test "a caller that is not a person has no layout" do
    server = Sanctum.TestContext.local()

    assert {:error, {:invalid_argument, _}} = get(server)
    assert {:error, {:invalid_argument, _}} = edit(server, document(), 0)
    assert {:error, {:invalid_argument, _}} = Compendium.layout(server, "desk")
    assert {:error, {:invalid_argument, _}} = get(server, %{"thread" => "thread_x"})
    assert {:error, {:invalid_argument, _}} = arrange(server, "thread_x", @arrangement, 0)
  end
end
