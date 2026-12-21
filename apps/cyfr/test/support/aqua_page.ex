# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AquaPage do
  @moduledoc """
  What the tests of Aqua's page share: the page, its Tool Permissions, and
  the canvas settings on Preferences, whose shipped
  canvases the dock's tests ship too.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  import PrismWeb.ConnCase, only: [mount_athanor: 3]

  @endpoint CyfrWeb.Endpoint

  @doc """
  Aqua's page with Tool Permissions opened by its button, answered as
  `PrismWeb.ConnCase.mount_athanor/3` answers a page.
  """
  def mount_permissions(conn, athanor \\ nil) do
    {view, _html} = mount_athanor(conn, "/aqua", athanor)

    view
    |> element(~s(#aqua-permissions [data-test="permissions-press"]), "Open")
    |> render_click()

    {view, render(view)}
  end

  @doc """
  A store of the test's own for the rest of the test, put back and
  removed as it ends. Call it from `setup`.
  """
  @spec tree!() :: :ok
  def tree! do
    test_path = Path.join(System.tmp_dir!(), "aqua_live_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    # Registered after the setting's restore, so it runs before it. A turn
    # the test left finishing may still write under the path; the runners
    # are stopped after this callback, so the removal tolerates it.
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(test_path) end)

    :ok
  end

  @doc "The manifest of local tincture `name` at `version`, `block` beside its entry."
  @spec tincture(String.t(), String.t(), String.t(), map()) :: map()
  def tincture(publisher, name, version, block) do
    %{
      "name" => name,
      "version" => version,
      "publisher" => publisher,
      "tincture" => Map.put(block, "entry", "index.html")
    }
  end

  @doc """
  A seed of the test's own, the suite's copied, shipping each local
  tincture `units` names, `{name, version, block}`.
  """
  @spec shipped!([{String.t(), String.t(), map()}]) :: :ok
  def shipped!(units) do
    Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))

    for {name, version, block} <- units do
      Arca.Test.UnitFixtures.seed_entry!("t", "local", name, version,
        manifest: tincture("local", name, version, block),
        files: [{"index.html", "<!doctype html><title>#{name}</title>"}]
      )
    end

    :ok
  end

  # The crew members these tests make, as the person makes one on the Aqua
  # page: the seed ships none.
  @members %{
    "claude-code" => %{"title" => "Claude Code", "program" => "claude-code", "model" => "opus"},
    "openai-codex" => %{
      "title" => "OpenAI Codex",
      "program" => "openai-codex",
      "model" => "gpt-6.1-sol"
    },
    "opencode" => %{"title" => "OpenCode", "program" => "opencode"},
    "explorer" => %{
      "title" => "Explorer",
      "brain_ref" => "r:local.gemini",
      "model" => "gemini-pro-latest"
    }
  }

  # An agent as the `aqua` tool's `get` answers it.
  def get_agent(ctx, name),
    do: Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => name})

  # A crew member of `@members` made as the person makes one.
  def member!(ctx, name) do
    args = Map.merge(%{"action" => "create", "name" => name}, Map.fetch!(@members, name))
    {:ok, %{"created" => ^name}} = Cyfr.Test.AquaTool.call(ctx, args)
    :ok
  end

  # The text of each element `selector` finds, trimmed, less what the page
  # keeps under it for its room alone, unseen and unread.
  def texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(fn element ->
      [{_tag, _attributes, children}] = LazyHTML.to_tree(element)
      children |> seen() |> LazyHTML.from_tree() |> LazyHTML.text() |> String.trim()
    end)
  end

  # Whether an element `selector` finds shows `words`, read as `texts/2` does.
  def shows?(view, selector, words), do: Enum.any?(texts(view, selector), &(&1 =~ words))

  defp seen(nodes) do
    for node <- nodes, not held?(node) do
      case node do
        {tag, attributes, children} -> {tag, attributes, seen(children)}
        text_or_comment -> text_or_comment
      end
    end
  end

  defp held?({_tag, attributes, _children}) do
    attributes = Map.new(attributes)

    attributes["aria-hidden"] == "true" and
      "invisible" in String.split(attributes["class"] || "")
  end

  defp held?(_text_or_comment), do: false

  # A section re-reads itself on a message the write sends after it
  # answers, so a card's new state is awaited rather than read at once.
  def settled(fun, label), do: Prima.Test.Wait.wait_until(fun, 2_000, label)

  # Each entry of a group, by its key, in the page's order, with whether
  # its switch is on.
  def entries(view, group) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(group <> " [data-key]")
    |> Enum.map(fn entry ->
      [key] = LazyHTML.attribute(entry, "data-key")
      on = entry |> LazyHTML.query("input[type=checkbox][checked]") |> Enum.count()
      {key, on == 1}
    end)
  end

  # The switch of the entry `key` in `group`.
  def entry_box(group, key),
    do: group <> ~s( [data-key="#{key}"] input[phx-click=editor_toggle_capability])

  # Aqua as it ships, as a person's setup leaves it.
  def aqua_shipped!(ctx) do
    Cyfr.Test.SeedBundle.lay!(~w(files http))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
  end
end
