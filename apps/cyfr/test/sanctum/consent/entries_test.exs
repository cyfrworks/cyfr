# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Consent.EntriesTest do
  @moduledoc """
  The entry-facts port, and the one thing it exists to keep straight.

  The identity domain cannot read a manifest or the registry for itself.
  It asks through `Sanctum.Consent.Entries`, which the Compendium domain
  answers (`Compendium.ConsentFacts`).

  An athanor whose facts cannot be read is not an athanor that holds
  nothing. So the port answers one word of its own, and these cases hold
  it apart from the two it must never be confused with — the entry does
  not exist, and the caller is refused.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Consent.Entries

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "consent_entries_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    Cyfr.Test.SeedBundle.isolate!()

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # The port with no implementation installed: what a deployment whose
  # boot did not install it looks like from inside the auth domain.
  defp without_facts(fun) do
    previous = Entries.impl!()
    Sanctum.TestContext.uninstall_port(Entries)

    try do
      fun.()
    after
      Entries.install!(previous)
    end
  end

  defp ship!(ctx, name) do
    {:ok, entry} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest: %{
          "name" => name,
          "version" => "1.0.0",
          "publisher" => "local",
          "description" => "entry facts test"
        },
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    entry
  end

  test "the one implementation is the Compendium domain's, and it answers the port" do
    assert Entries.impl!() == Compendium.ConsentFacts

    behaviours =
      Compendium.ConsentFacts.__info__(:attributes)
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    assert Sanctum.Consent.Entries in behaviours
  end

  test "the accessor raises when nothing is installed; the calls answer their word instead" do
    without_facts(fn ->
      error = assert_raise Entries.NotInstalledError, fn -> Entries.impl!() end
      assert error.message =~ "Sanctum.Consent.Entries.install!/1"
    end)
  end

  test "an install that does not answer every callback is refused, and changes nothing" do
    assert_raise ArgumentError, ~r/does not implement Sanctum.Consent.Entries/, fn ->
      Entries.install!(Sanctum.Proxy)
    end

    assert_raise ArgumentError, ~r/does not implement/, fn ->
      Entries.install!(Sanctum.Consent.EntriesTest.NoSuchModule)
    end

    assert Entries.impl!() == Compendium.ConsentFacts
  end

  test "every call refuses in its own word when no implementation is written", %{ctx: ctx} do
    ship!(ctx, "facts-shipped")

    without_facts(fn ->
      assert {:error, :entry_facts_unavailable} =
               Entries.get_latest(ctx, "facts-shipped", "local", "r")

      assert {:error, :entry_facts_unavailable} =
               Entries.get_entry(ctx, "facts-shipped", "1.0.0", "local", "r")
    end)
  end

  test "unreadable facts, an absent entry and a denial are three different words", %{ctx: ctx} do
    ship!(ctx, "facts-present")

    # The athanor holds no entry by that name: `:not_found`.
    assert {:error, :not_found} = Entries.get_latest(ctx, "facts-absent", "local", "r")

    # It holds this one, at this version, and not at another.
    assert {:ok, _} = Entries.get_entry(ctx, "facts-present", "1.0.0", "local", "r")

    assert {:error, :not_found} =
             Entries.get_entry(ctx, "facts-present", "9.9.9", "local", "r")

    # The facts cannot be read at all: a third word, and not either of
    # those. A decision that took this for `:not_found` would report an
    # athanor that holds nothing.
    without_facts(fn ->
      assert {:error, :entry_facts_unavailable} =
               Entries.get_latest(ctx, "facts-present", "local", "r")
    end)

    # And neither is any refusal `Authz` renders: its vocabulary is
    # closed, and a word outside it falls through to the generic
    # sentence. Both of these do, which is what says the port's
    # word is not a denial wearing another name.
    generic = Sanctum.Consent.Authz.message(:invalid_request)
    assert Sanctum.Consent.Authz.message(:entry_facts_unavailable) == generic
    assert Sanctum.Consent.Authz.message(:guest_plane) != generic
  end

  # A person signed in, in their own athanor, with nothing installed.
  defp person!(name) do
    Sanctum.TestContext.issuer!(%{Sanctum.TestContext.local() | user_id: name})
  end

  # The canvas `name` installed in the person's athanor at 1.0.0, its
  # working version when `working` (as a validation leaves it), and the
  # person's layout naming it their workspace threads' canvas.
  defp default_canvas!(ctx, name, tincture, working) do
    :ok = install!(ctx, name, "1.0.0", tincture)
    actor = Sanctum.Context.actor(ctx)

    if working do
      {:ok, _} =
        Arca.CanvasVersions.publish(
          actor,
          Prima.EntryRef.canvas_key("local", name),
          %{Arca.CanvasVersions.empty() | working: "1.0.0"},
          0
        )
    end

    layout = %{Prima.Layout.default() | workspace: "t:local." <> name}
    {:ok, _} = Arca.Layouts.publish(actor, ctx.user_id, layout, 0)
    :ok
  end

  # The tincture `name` at `version` installed in the person's athanor.
  defp install!(ctx, name, version, tincture) do
    unit =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
        manifest: %{
          "name" => name,
          "version" => version,
          "publisher" => "local",
          "tincture" => tincture
        },
        files: [{"index.html", "<p>#{name}</p>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, unit)
    :ok
  end

  test "a person's default canvas is the layout's workspace at its working version, read from their own registry" do
    ctx = person!("facts-default-#{System.unique_integer([:positive])}")
    :ok = default_canvas!(ctx, "facts-board", %{"canvas" => %{}, "entry" => "index.html"}, true)

    assert {:ok,
            %{
              reference: %{publisher: "local", name: "facts-board", version: "1.0.0"},
              version_digest: "sha256:" <> _,
              manifest: %{"tincture" => %{"canvas" => %{}}},
              declaration: %Prima.Manifest.Tincture{} = declaration
            }} = Entries.default_canvas(ctx)

    assert Prima.Manifest.Tincture.canvas?(declaration)

    # Another person's own athanor holds none of it.
    other = person!("facts-other-#{System.unique_integer([:positive])}")
    assert {:error, _none} = Entries.default_canvas(other)

    # Installed and never opened: no working version, so the version an
    # opening gets, the latest installed, read as a working one is.
    unworked = person!("facts-unworked-#{System.unique_integer([:positive])}")

    :ok =
      default_canvas!(
        unworked,
        "facts-unworked",
        %{"canvas" => %{}, "entry" => "index.html"},
        false
      )

    :ok =
      install!(unworked, "facts-unworked", "1.2.0", %{"canvas" => %{}, "entry" => "index.html"})

    assert {:ok,
            %{
              reference: %{publisher: "local", name: "facts-unworked", version: "1.2.0"},
              version_digest: "sha256:" <> _,
              manifest: %{"version" => "1.2.0", "tincture" => %{"canvas" => %{}}},
              declaration: %Prima.Manifest.Tincture{} = unworked_declaration
            }} = Entries.default_canvas(unworked)

    assert Prima.Manifest.Tincture.canvas?(unworked_declaration)
  end

  test "a thread its maker makes before ever opening their default canvas holds it, served to a member" do
    instance = Arca.Test.SuiteBoot.instance()
    maker = person!("facts-unopened-#{System.unique_integer([:positive])}")
    member = person!("facts-joiner-#{System.unique_integer([:positive])}")

    :ok =
      default_canvas!(maker, "facts-unopened", %{"canvas" => %{}, "entry" => "index.html"}, false)

    {:ok, thread} = Sanctum.SharedThreads.create(instance, maker.user_id, "Family")

    {:ok, :added} =
      Sanctum.SharedThreads.add(instance, maker.user_id, thread.id, user_id: member.user_id)

    assert {:ok, %{reference: %{name: "facts-unopened", version: "1.0.0"}, segments: segments}} =
             Sanctum.SharedThreads.page(instance, member.user_id, thread.id)

    assert {:ok, "<p>facts-unopened</p>"} =
             Arca.get(Prima.Actor.system(instance), segments ++ ["index.html"])
  end

  test "a thread made holds its maker's default canvas, which a member with nothing installed is served" do
    instance = Arca.Test.SuiteBoot.instance()
    maker = person!("facts-maker-#{System.unique_integer([:positive])}")
    member = person!("facts-member-#{System.unique_integer([:positive])}")
    :ok = default_canvas!(maker, "facts-page", %{"canvas" => %{}, "entry" => "index.html"}, true)

    {:ok, thread} = Sanctum.SharedThreads.create(instance, maker.user_id, "Family")

    {:ok, :added} =
      Sanctum.SharedThreads.add(instance, maker.user_id, thread.id, user_id: member.user_id)

    assert {:ok, %{reference: %{name: "facts-page", version: "1.0.0"}, segments: segments}} =
             Sanctum.SharedThreads.page(instance, member.user_id, thread.id)

    assert {:ok, "<p>facts-page</p>"} =
             Arca.get(Prima.Actor.system(instance), segments ++ ["index.html"])

    # A default that is no canvas leaves the next thread made with no page.
    app = person!("facts-app-#{System.unique_integer([:positive])}")
    :ok = default_canvas!(app, "facts-app", %{"entry" => "index.html"}, true)
    {:ok, plain} = Sanctum.SharedThreads.create(instance, app.user_id, "Plain")

    assert Sanctum.SharedThreads.page(instance, app.user_id, plain.id) ==
             {:error, {:not_found, "Page", plain.id}}
  end

  # Consent reaches the transport through the ports and nowhere else: no
  # module under `sanctum/consent` names it.
  test "consent names no Emissary module" do
    root = Path.expand("../../../../..", __DIR__)

    reaches =
      for file <-
            Prima.Test.SourceTree.files!(
              Path.join(root, "apps/sanctum/lib/sanctum/consent/**/*.ex")
            ),
          line <- file |> Prima.Test.SourceTree.read() |> Prima.Test.CodeLines.lines(),
          line =~ ~r/\bEmissary\./,
          do: "#{Path.relative_to(file, root)}: #{String.trim(line)}"

    assert reaches == []
  end
end
