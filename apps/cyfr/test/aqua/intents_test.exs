# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.IntentsTest do
  @moduledoc """
  The assistant's browser intents move the browser and write nothing:
  every kind `validate/1` reads is known to it, none of them writes a
  layout, and arranging the canvases is the `layout` tool's `edit`, which
  a running chain reaches through the gate like any tool.
  """

  use ExUnit.Case, async: true

  alias Aqua.Intents

  @root Path.expand("../../../..", __DIR__)

  # The kinds `validate/1` has a clause for: the whole vocabulary.
  defp kinds do
    Path.join(@root, "apps/cyfr/lib/aqua/intents.ex")
    |> Prima.Test.SourceTree.read()
    |> then(&Regex.scan(~r/def validate\(%\{"kind" => "([a-z_.]+)"\}/, &1))
    |> Enum.map(fn [_, kind] -> kind end)
  end

  test "every kind validate/1 reads is a known kind" do
    assert kinds() != []

    for kind <- kinds() do
      refute Intents.validate(%{"kind" => kind}) ==
               {:error, {:invalid_argument, "unknown kind: #{inspect(kind)}"}}
    end
  end

  test "ui.thread.show is a thread's or a chat's link by its id, carrying it, and nothing else" do
    id = Prima.UUID7.generate_id("thread")
    chat = Prima.UUID7.generate_id("sth")

    assert Intents.validate(%{"kind" => "ui.thread.show", "thread" => id}) ==
             {:ok, %{kind: "navigate", to: "/?shell=threads&ref=" <> id, thread: id}}

    assert Intents.validate(%{"kind" => "ui.thread.show", "thread" => chat}) ==
             {:ok, %{kind: "navigate", to: "/?shell=threads&ref=" <> chat, thread: chat}}

    for args <- [
          %{},
          %{"thread" => nil},
          %{"thread" => ""},
          %{"thread" => "daily"},
          %{"thread" => "previous"},
          %{"thread" => 42},
          %{"thread" => ["daily"]},
          %{"thread" => "req_" <> Prima.UUID7.generate()},
          %{"thread" => "sth_-"},
          %{"thread" => "shm_" <> Prima.UUID7.generate()},
          %{"thread" => "thread_-"},
          %{"thread" => "thread_" <> String.upcase(Prima.UUID7.generate())},
          %{"thread" => id <> "/../x"},
          %{"thread" => id <> "\n"}
        ] do
      assert {:error, {:invalid_argument, _said}} =
               Intents.validate(Map.put(args, "kind", "ui.thread.show"))
    end
  end

  # A refusal is `Prima.Refusal`'s, which the turn's step renders for the
  # model (`Aqua.Loop.Binding.render/2`): the sentence still reaches it.
  test "a malformed intent is refused as an invalid argument, its sentence what the model reads" do
    assert {:error, {:invalid_argument, said} = reason} =
             Intents.validate(%{"kind" => "ui.navigate", "path" => "https://example.invalid/x"})

    assert said =~ "is not a page path"
    assert Aqua.Ops.render_refusal(reason) =~ said
  end

  test "a request for the person's keyboard, or to open or close a panel, is unknown" do
    for kind <- ~w(ui.overlay.focus_input ui.overlay.open ui.overlay.close) do
      assert Intents.validate(%{"kind" => kind}) ==
               {:error, {:invalid_argument, "unknown kind: #{inspect(kind)}"}}
    end
  end

  test "no intent writes a layout" do
    for kind <- kinds(), do: refute(kind =~ "layout")

    for kind <- ["ui.layout.edit", "ui.layout.set", "layout.edit"] do
      assert Intents.validate(%{"kind" => kind, "document" => %{}}) ==
               {:error, {:invalid_argument, "unknown kind: #{inspect(kind)}"}}
    end
  end

  test "layout.edit is an operation a running chain reaches through the gate" do
    assert {:ok, {Compendium.Providers.Layout, tool}} = Sanctum.Catalog.lookup("layout")
    assert %{"edit" => edit} = Sanctum.Annotations.actions_of(tool)
    assert :in_chain in edit.planes
    assert Sanctum.Catalog.chain_reachable?("layout", "edit")
  end
end
