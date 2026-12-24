# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CompendiumLiveTest do
  @moduledoc """
  Provenance in the Compendium: a bundled copy wears its badge,
  offers Reset and no Remove (it isn't the athanor's to delete); Reset
  restores the shipped bytes over an edit; a newer shipped version is
  offered as Update and pulled in beside the copy. An expanded entry
  offers no grant and lists none: a reagent runs on its manifest.
  """

  use PrismWeb.ConnCase, async: false

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  @version_dir ["entries", "local", "r", "shelf-tool", "1.0.0"]

  # The shipped copy's Reset, offered once its row is open on its versions.
  @reset ~s(button[phx-click="ask_reset"][phx-value-ref="r:local.shelf-tool:1.0.0"])

  # The line's badge saying a newer shipped version waits to be taken.
  @update_badge ~s(span[title="a newer shipped version exists"])

  # The words before Update is pressed and after any pull: what the
  # person holds stays, and which copy runs by name.
  @kept "Your copies and their edits stay in the versions you hold; " <>
          "runs that name no version use the newest installed copy."

  # What CYFR ships and the athanor holds in no version.
  @offered ~s([data-test="offered"])

  # The seed ships `version` of `name` beside what it already ships.
  defp ship_version!(seed, version, name \\ "shelf-tool") do
    dir = Path.join([seed, "entries", "local", "r", name, version])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => version, "description" => "shipped"})
    )

    File.write!(Path.join(dir, "reagent.wasm"), @valid_wasm)
    lay_wit!(dir)
  end

  # A reagent the person made themselves, scaffolded, built and
  # registered: its version folder.
  defp own_reagent!(ctx, name, version) do
    {:ok, _} = Compendium.Scaffold.create(ctx, name, "r", version)
    dir = ["entries", "local", "r", name, version]
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, dir ++ ["reagent.wasm"], @valid_wasm)

    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
        do: :ok = Arca.put(actor, dir ++ segments, bytes)

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, dir)
    dir
  end

  # A pull pressed on a page read before the athanor came to hold the
  # version, refused with nothing written.
  defp refused_pull(view, ref) do
    render_click(view, "pull", %{"ref" => ref})

    Prima.Test.Wait.wait_until(fn ->
      render(view) =~ "a copy of that version is already yours here"
    end)
  end

  # The guest's WIT folder, written into the unit folder `dir` as a
  # unit's files are laid: each file's segments under the unit.
  defp lay_wit!(dir) do
    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
      path = Path.join([dir | segments])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end
  end

  setup %{conn: conn} do
    # A private seed tree shipping one reagent; the suite's shared seed
    # stays untouched.
    base = Path.join(System.tmp_dir!(), "compendium_live_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    shipped = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.0.0"])
    File.mkdir_p!(shipped)

    File.write!(
      Path.join(shipped, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.0.0", "description" => "shipped"})
    )

    File.write!(Path.join(shipped, "reagent.wasm"), @valid_wasm)
    lay_wit!(shipped)

    prev_seed = Application.fetch_env!(:arca, :seed_path)
    Application.put_env(:arca, :seed_path, seed)

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    user = test_user()
    conn = log_in_user(conn, user)

    # Signing in copied the shipped version into the athanor the view
    # will mount; the scan mints its row.
    ctx =
      Sanctum.Context.internal(
        Arca.Test.SuiteBoot.instance(),
        user_id: "_test",
        athanor_id: seated_athanor().id,
        scope: :athanor,
        via: :system
      )

    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)

    {:ok, conn: conn, ctx: ctx, seed: seed}
  end

  # The page reads what the athanor holds off its own process
  # (`PrismWeb.CompendiumLive`): a test looks once that read has landed.
  # The bound is a loaded machine's thousand rows, never waited out by a
  # read that lands.
  @listed_ms 30_000

  # The page settled: every read out let go (`hold_reads/1`) and landed.
  # A read that ends while another of its kind waits starts that one, so
  # the page has settled when no read is out.
  defp listed(view) do
    {:ok, out} = Phoenix.LiveView.Channel.async_pids(view.pid)
    Enum.each(out, &release_read/1)
    html = render_async(view, @listed_ms)

    case Phoenix.LiveView.Channel.async_pids(view.pid) do
      {:ok, []} -> html
      {:ok, _out} -> listed(view)
    end
  end

  # The page mounted and its first read landed: `{view, html}`.
  defp listed_page(conn) do
    {view, _html} = mount_athanor(conn, "/compendium")
    {view, listed(view)}
  end

  # Holds each read of the page's entries at its first query, and tells
  # the test, until the test lets it go (`release_read/1`): a read is a
  # task of the console's supervisor linked to the view that started it,
  # the view `owner`, or any of the test's views with no owner. A read
  # never let go goes on after @listed_ms.
  defp hold_reads(owner) do
    test = self()
    handler = "compendium-reads-held-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:source] == "entries" and self() != test and
               test in Process.get(:"$callers", []) and read_of?(owner) and
               Process.put(handler, :held) == nil do
            send(test, {:read_held, self()})

            receive do
              :release -> :ok
            after
              @listed_ms -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp read_of?(owner) do
    {:links, links} = Process.info(self(), :links)
    view = List.first(Process.get(:"$callers", []))

    view in links and owner in [nil, view] and
      Process.whereis(Prism.TaskSupervisor) in Process.get(:"$ancestors", [])
  end

  # The read the page now waits on, held at its query.
  defp held_read(view) do
    {:ok, [reader]} = Phoenix.LiveView.Channel.async_pids(view.pid)
    assert_receive {:read_held, ^reader}, @listed_ms
    reader
  end

  # Every task the page now waits on (its read of the entries and its
  # search), each held at its query.
  defp held_reads(view) do
    {:ok, readers} = Phoenix.LiveView.Channel.async_pids(view.pid)
    for reader <- readers, do: assert_receive({:read_held, ^reader}, @listed_ms)
    readers
  end

  defp release_read(reader), do: send(reader, :release)

  defp expanded_html(conn) do
    {view, _html} = listed_page(conn)
    render_click(view, "toggle_expand", %{"ref" => "r:local.shelf-tool"})
    {view, render(view)}
  end

  # What a push does is said before it: the name it is published under,
  # that its source is there to read, and that it stays.
  test "Push says under which name, that the source is public, and that it stays",
       %{conn: conn} do
    {view, _html} = listed_page(conn)
    render_click(view, "ask_push", %{"ref" => "r:local.shelf-tool:1.0.0"})
    slug = :sys.get_state(view.pid).socket.assigns.context.namespace

    assert ask_card(view) == %{
             title: "Publish shelf-tool 1.0.0 as #{slug}.shelf-tool?",
             sentence:
               "Anyone can install it and read its source, and you cannot delete it later.",
             label: "Publish"
           }
  end

  # The page reads what the athanor holds beside its own process: held in
  # its query, the read leaves the page answering, with Loading… until
  # the read lands.
  test "the page answers while its read of the entries is held", %{
    conn: conn
  } do
    test = self()
    held = :atomics.new(1, [])
    handler = "compendium-read-held-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:source] == "entries" and self() != test and
               test in Process.get(:"$callers", []) and
               :atomics.compare_exchange(held, 1, 0, 1) == :ok do
            send(test, {:read_held, self()})

            receive do
              :release -> :ok
            after
              @listed_ms -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, view, _html} = live(conn, PrismWeb.ConnCase.athanor_path("/compendium"))
    assert_receive {:read_held, reader}, @listed_ms
    refute reader == view.pid

    assert has_element?(view, "#page-content .waits", "Loading…")

    send(reader, :release)
    html = listed(view)
    refute has_element?(view, "#page-content .waits", "Loading…")
    assert html =~ "shelf-tool"

    Cyfr.Test.Sandbox.end_views()
  end

  describe "while the page reads its entries again" do
    # A refresh after the person's own write shows no list it knows is out
    # of date: the removed version is not offered while the list is read.
    test "a version removed is not offered while the list is read again", %{
      conn: conn,
      ctx: ctx
    } do
      own_tool!(ctx, "1.0.0")
      view = ask_remove!(conn, "1.0.0")
      hold_reads(view.pid)
      row = ~s(tr[phx-click="toggle_expand"][phx-value-ref="r:local.own-tool"])

      answer_ask(view)
      reader = held_read(view)

      html = render(view)
      assert html =~ "Removed own-tool 1.0.0."
      assert has_element?(view, "#page-content .waits", "Loading…")
      refute has_element?(view, row)

      release_read(reader)
      listed(view)
      refute has_element?(view, row)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a copy reset does not show the description the reset erased while the list is read again",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Arca.put(
          actor,
          @version_dir ++ ["cyfr-manifest.json"],
          Jason.encode!(%{"version" => "1.0.0", "description" => "editing locally"})
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, @version_dir)
      {view, html} = expanded_html(conn)
      assert html =~ "editing locally"
      hold_reads(view.pid)

      render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})
      reader = held_read(view)

      html = render(view)
      assert html =~ "Reset shelf-tool 1.0.0:"
      assert has_element?(view, "#page-content .waits", "Loading…")
      refute html =~ "editing locally"

      release_read(reader)
      refute listed(view) =~ "editing locally"

      Cyfr.Test.Sandbox.end_views()
    end

    # A change announced on the bus keeps the list while it is read, and a
    # row the person opens meanwhile stays open when its line comes back
    # as it was.
    test "a row opened while the list is read again stays open when its line is unchanged",
         %{conn: conn, ctx: ctx} do
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)

      send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
      reader = held_read(view)

      view
      |> element(~s(tr[phx-click="toggle_expand"][phx-value-ref="r:local.shelf-tool"]))
      |> render_click()

      assert has_element?(view, @reset)

      release_read(reader)
      listed(view)
      assert has_element?(view, @reset)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a row opened while the list is read again closes when the read changed its line",
         %{conn: conn, ctx: ctx} do
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)
      own_reagent!(ctx, "shelf-tool", "1.2.0")

      send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
      reader = held_read(view)

      view
      |> element(~s(tr[phx-click="toggle_expand"][phx-value-ref="r:local.shelf-tool"]))
      |> render_click()

      assert has_element?(view, @reset)

      release_read(reader)
      listed(view)
      assert has_element?(view, ~s(tr[phx-value-ref="r:local.shelf-tool"]), "2v")
      refute has_element?(view, @reset)

      Cyfr.Test.Sandbox.end_views()
    end

    # The guard keeps an answer from a page whose session cannot be
    # checked; the read ends all the same, as a list that could not be
    # read, and the next refresh reads again.
    test "a read whose answer the guard keeps from the page ends as a list that could not be read",
         %{conn: conn} do
      hold_reads(nil)
      {view, _html} = mount_athanor(conn, "/compendium")
      reader = held_read(view)
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      html =
        try do
          release_read(reader)
          listed(view)
        after
          Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
        end

      assert html =~ "Your session could not be checked just now."
      assert has_element?(view, ~s([data-test="entries-refusal"][role="alert"]))
      refute has_element?(view, "#page-content .waits", "Loading…")

      render_click(view, "filter_kind", %{"kind" => "r"})
      release_read(held_read(view))
      assert listed(view) =~ "shelf-tool"

      Cyfr.Test.Sandbox.end_views()
    end
  end

  test "the tinctures are grouped under Tinctures", %{conn: conn, ctx: ctx} do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {view, _html} = listed_page(conn)

    assert has_element?(view, ~s(section[data-kind="t"] h3), "Tinctures")
    assert has_element?(view, ~s(section[data-kind="t"] [data-glossary="tincture"]))
    refute render(view) =~ ~r/>\s*Apps\s*</

    Cyfr.Test.Sandbox.end_views()
  end

  # A canvas is what a thread shows, a tincture an app a person opens:
  # the manifest's `tincture.canvas` block, never the name, puts an entry
  # in a section of its own, counted and filtered apart, that says where a
  # canvas is chosen.
  test "a canvas is listed under Canvases, never under Tinctures", %{conn: conn, ctx: ctx} do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    canvas!(ctx, "shelf-board")
    {view, _html} = listed_page(conn)

    row = fn section, ref ->
      ~s(section[data-kind="#{section}"] tr[phx-value-ref="#{ref}"])
    end

    count = fn section ->
      view |> element(~s(section[data-kind="#{section}"] h3 + span)) |> render()
    end

    assert has_element?(view, ~s(section[data-kind="r"] h3), "Reagents")
    assert has_element?(view, row.("r", "r:local.shelf-tool"))
    assert has_element?(view, ~s(section[data-kind="t"] h3), "Tinctures")
    assert has_element?(view, row.("t", "t:local.shelf-app"))
    refute has_element?(view, row.("t", "t:local.shelf-board"))
    assert count.("t") =~ ~r/>\s*1\s*</
    assert has_element?(view, ~s(section[data-kind="canvas"] h3), "Canvases")
    assert has_element?(view, row.("canvas", "t:local.shelf-board"))
    refute has_element?(view, row.("canvas", "t:local.shelf-app"))
    assert count.("canvas") =~ ~r/>\s*1\s*</

    assert has_element?(
             view,
             ~s(section[data-kind="canvas"] [data-glossary="canvas"]),
             "A canvas is the page a thread shows. Choose yours in Preferences."
           )

    assert has_element?(
             view,
             ~s(section[data-kind="canvas"] a[href$="/settings/preferences#canvases"])
           )

    for {chip, shown, hidden} <- [{"canvas", "canvas", ["r", "t"]}, {"t", "t", ["r", "canvas"]}] do
      view
      |> element(~s(button[phx-click="filter_kind"][phx-value-kind="#{chip}"]))
      |> render_click()

      listed(view)
      assert has_element?(view, ~s(section[data-kind="#{shown}"]))
      for section <- hidden, do: refute(has_element?(view, ~s(section[data-kind="#{section}"])))
    end

    Cyfr.Test.Sandbox.end_views()
  end

  test "the Canvases filter with no canvas held says nothing was found", %{conn: conn, ctx: ctx} do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {view, _html} = listed_page(conn)

    view
    |> element(~s(button[phx-click="filter_kind"][phx-value-kind="canvas"]))
    |> render_click()

    assert listed(view) =~ "No entries found"

    Cyfr.Test.Sandbox.end_views()
  end

  # The words a person first meets here, each with its sentence
  # (`Prima.Glossary`), and the list filtered by the kind's letter.
  test "says what the Compendium, an entry and a reference are, and filters by kind", %{
    conn: conn,
    ctx: ctx
  } do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {view, _html} = listed_page(conn)

    assert has_element?(view, "h2", "Compendium")

    for {word, key} <- [compendium: "compendium", entry: "entry", reference: "reference"] do
      assert has_element?(view, ~s([data-glossary="#{key}"]), Prima.Glossary.sentence(word))
    end

    assert has_element?(view, ~s(section[data-kind="r"] h3), "Reagents")
    assert has_element?(view, ~s(section[data-kind="r"] [data-glossary="reagent"]))

    # An entry opens from its name, a button, which says whether it is open.
    name = ~s(section[data-kind="t"] button[type="button"][phx-click="toggle_expand"])
    assert has_element?(view, name <> ~s([aria-expanded="false"]), "shelf-app")
    view |> element(name, "shelf-app") |> render_click()
    assert has_element?(view, name <> ~s([aria-expanded="true"]), "shelf-app")

    view |> element(~s(button[phx-click="filter_kind"][phx-value-kind="t"])) |> render_click()
    listed(view)
    assert has_element?(view, ~s(section[data-kind="t"]))
    refute has_element?(view, ~s(section[data-kind="r"]))

    view |> element(~s(button[phx-click="filter_kind"][phx-value-kind="r"])) |> render_click()
    listed(view)
    assert has_element?(view, ~s(section[data-kind="r"]))
    refute has_element?(view, ~s(section[data-kind="t"]))

    Cyfr.Test.Sandbox.end_views()
  end

  # A person's uninstall of a component's last version takes its
  # schedules and feeds, revokes its webhooks and forgets the standing
  # answers given for it (`Compendium.Cascade`): its confirmation says
  # what else goes in the removal read's own sentence before the person
  # confirms, and the confirm takes it.
  describe "Remove's confirmation" do
    test "names what goes with the last version, and the confirm takes it",
         %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      actor = Sanctum.Context.actor(ctx)

      {:ok, schedule} =
        Arca.CronSchedule.create(actor, %{
          user_id: ctx.user_id,
          set_by: "person",
          athanor_id: ctx.athanor_id,
          name: "nightly",
          cron_expression: "0 3 * * *",
          reference: "r:local.own-tool",
          resolved_reference: "r:local.own-tool:1.0.0",
          next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
          cap: 0
        })

      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "on-push",
          replay_protection: "none",
          target_ref: "r:local.own-tool",
          function: "api#run"
        })

      view = ask_remove!(conn, "1.0.0")

      assert ask_card(view) == %{
               title: "Remove own-tool and its files?",
               sentence: "Its schedule nightly and webhook on-push go with it.",
               label: "Remove"
             }

      answer_ask(view)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, "own-tool", "1.0.0", "local", "r")

      assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, schedule.id)
      assert {:ok, []} = Arca.WebhookStorage.list_webhooks(actor)

      Cyfr.Test.Sandbox.end_views()
    end

    # The receipt said "Deleted own-tool 1.0.0" after a card that named
    # the schedule, the webhook and the answers (the walk's S67): it says
    # what the owner's answer says it took, the answers it forgot among
    # them, as cyfr remove does.
    test "the receipt names what the removal took with it", %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      schedule!(ctx, "nightly", "r:local.own-tool")
      remember!(Sanctum.Context.actor(ctx), "own-tool")

      {:ok, _} =
        Sanctum.TestContext.create_webhook(ctx, %{
          name: "on-push",
          replay_protection: "none",
          target_ref: "r:local.own-tool",
          function: "api#run"
        })

      html = answer_ask(ask_remove!(conn, "1.0.0"))

      assert html =~
               "Removed own-tool 1.0.0 with its schedule nightly, webhook on-push. " <>
                 "1 standing answer given for it was forgotten."

      Cyfr.Test.Sandbox.end_views()
    end

    # A local entry's files are its only copy, so the card's title says
    # they go, and says nothing more when nothing else does; a file
    # written since is gone all the same.
    test "is its title alone when only the entry and its files go, a file written since among them",
         %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      view = ask_remove!(conn, "1.0.0")

      assert ask_card(view) == %{
               title: "Remove own-tool and its files?",
               sentence: nil,
               label: "Remove"
             }

      refute has_element?(view, "#system-layer-dialog[aria-describedby]")

      dir = Compendium.EntryPath.version_dir("r", "local", "own-tool", "1.0.0")
      :ok = Arca.put(Sanctum.Context.actor(ctx), dir ++ ["src", "lib.rs"], "// written since\n")
      answer_ask(view)
      refute Arca.exists?(Sanctum.Context.actor(ctx), dir ++ ["src", "lib.rs"])

      Cyfr.Test.Sandbox.end_views()
    end

    test "of one of two versions names the version in its title alone",
         %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      own_tool!(ctx, "1.1.0")

      assert %{title: "Remove own-tool 1.0.0 and its files?", sentence: nil} =
               ask_card(ask_remove!(conn, "1.0.0"))

      Cyfr.Test.Sandbox.end_views()
    end

    # What goes is what the person was shown, by each registration's id
    # in the card's own params: one made after the card opened stays
    # under its own governance, and the confirm asks nothing again.
    test "a schedule made after it opened stays, and the version goes",
         %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      view = ask_remove!(conn, "1.0.0")
      assert %{sentence: nil} = ask_card(view)
      row = schedule!(ctx, "late", "r:local.own-tool")

      answer_ask(view)
      actor = Sanctum.Context.actor(ctx)
      assert {:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, row.id)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, "own-tool", "1.0.0", "local", "r")

      assert ask_card(view) == nil

      Cyfr.Test.Sandbox.end_views()
    end

    # Each card carries what it showed: a second card queued behind the
    # first, naming a schedule made between them, lends the first nothing.
    test "the first of two cards removes only what it showed", %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      view = ask_remove!(conn, "1.0.0")
      assert %{sentence: nil} = ask_card(view)
      row = schedule!(ctx, "new", "r:local.own-tool")
      press_remove!(view, "1.0.0")
      assert %{sentence: nil} = ask_card(view)

      answer_ask(view)

      assert {:ok, %{status: "active"}} =
               Arca.CronSchedule.get(Sanctum.Context.actor(ctx), row.id)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, "own-tool", "1.0.0", "local", "r")

      Cyfr.Test.Sandbox.end_views()
    end

    # The registration shown is the one removed, by its id: another made
    # under a shown one's name after the card opened is not it.
    test "a schedule made under a shown one's name stays", %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      own_tool!(ctx, "1.0.0")
      old = schedule!(ctx, "nightly", "r:local.own-tool")
      view = ask_remove!(conn, "1.0.0")
      assert ask_card(view).sentence =~ "schedule nightly"
      {:ok, _} = Arca.CronSchedule.soft_delete(actor, old.id)
      new = schedule!(ctx, "nightly", "r:local.own-tool")
      refute old.id == new.id

      answer_ask(view)

      assert {:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, new.id)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, "own-tool", "1.0.0", "local", "r")

      Cyfr.Test.Sandbox.end_views()
    end

    # A card that said the other version stays forgets nothing and takes
    # nothing, even when that other version went meanwhile: the component
    # then no longer registers, its registrations and answers left as a
    # component that stops registering leaves them.
    test "two cards on two versions take nothing unshown and forget no answer",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      own_tool!(ctx, "1.0.0")
      own_tool!(ctx, "2.0.0")
      row = schedule!(ctx, "nightly", "r:local.own-tool")
      remember!(actor, "own-tool")
      left = ask_remove!(conn, "1.0.0")
      right = ask_remove!(conn, "2.0.0")
      assert %{title: "Remove own-tool 1.0.0 and its files?", sentence: nil} = ask_card(left)
      assert %{title: "Remove own-tool 2.0.0 and its files?", sentence: nil} = ask_card(right)

      answer_ask(left)
      answer_ask(right)

      for version <- ["1.0.0", "2.0.0"] do
        assert {:error, :not_found} =
                 Compendium.Registry.get(ctx, "own-tool", version, "local", "r")
      end

      assert {:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, row.id)
      assert kept(actor, "own-tool") == ["allow"]
      assert ask_card(right) == nil

      Cyfr.Test.Sandbox.end_views()
    end

    # A share made after the card opened would outlive the tincture
    # unseen: the press is refused as changed with nothing removed, and
    # the card asks again naming the share.
    test "a share made after it opened refuses the press, and the card asks again naming it",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Compendium.Scaffold.create(ctx, "own-shelf", "t", "1.0.0")
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {view, _html} = listed_page(conn)
      render_click(view, "toggle_expand", %{"ref" => "t:local.own-shelf"})

      view
      |> element(~s(button[phx-click="ask_remove"][phx-value-ref="t:local.own-shelf:1.0.0"]))
      |> render_click()

      assert %{sentence: nil} = ask_card(view)

      {:ok, _share} =
        Arca.Test.Shares.create(
          %{Sanctum.Context.actor(ctx) | user_id: seated_athanor().owner_user_id},
          %{
            publisher: "local",
            name: "own-shelf",
            audience: "everyone"
          }
        )

      html = answer_ask(view)

      assert html =~ "shares changed since you were shown them, so nothing was removed."
      assert ask_card(view).sentence == "The people you shared it with can no longer open it."
      assert {:ok, _} = Compendium.Registry.get(ctx, "own-shelf", "1.0.0", "local", "t")

      answer_ask(view)

      assert {:error, :not_found} =
               Compendium.Registry.get(ctx, "own-shelf", "1.0.0", "local", "t")

      Cyfr.Test.Sandbox.end_views()
    end

    # A version another tab already removed is answered as gone, with no
    # second offer to remove it.
    test "a version already removed is said to be gone", %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      schedule!(ctx, "nightly", "r:local.own-tool")
      left = ask_remove!(conn, "1.0.0")
      right = ask_remove!(conn, "1.0.0")
      for tab <- [left, right], do: assert(ask_card(tab).sentence =~ "schedule nightly")
      answer_ask(left)

      html = answer_ask(right)

      assert ask_card(right) == nil
      assert html =~ "own-tool 1.0.0 was already removed."
      refute html =~ "Failed to remove"

      Cyfr.Test.Sandbox.end_views()
    end

    # The card reads the registry as the removal will: another version's
    # folder deleted just before is already gone from it.
    test "reads past another version whose folder was just deleted", %{conn: conn, ctx: ctx} do
      own_tool!(ctx, "1.0.0")
      own_tool!(ctx, "2.0.0")
      row = schedule!(ctx, "unseen", "r:local.own-tool")
      {view, _html} = listed_page(conn)
      render_click(view, "toggle_expand", %{"ref" => "r:local.own-tool"})
      remove = ~s(button[phx-click="ask_remove"][phx-value-ref="r:local.own-tool:1.0.0"])
      Prima.Test.Wait.wait_until(fn -> has_element?(view, remove) end, 3_000, "expanded")
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Arca.delete_tree(
          actor,
          Compendium.EntryPath.version_dir("r", "local", "own-tool", "2.0.0")
        )

      view
      |> element(~s(button[phx-click="ask_remove"][phx-value-ref="r:local.own-tool:1.0.0"]))
      |> render_click()

      assert ask_card(view).sentence == "Its schedule unseen goes with it."

      answer_ask(view)
      assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, row.id)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  defp schedule!(ctx, name, reference) do
    {:ok, row} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: "person",
        athanor_id: ctx.athanor_id,
        name: name,
        cron_expression: "0 3 * * *",
        reference: reference,
        resolved_reference: reference <> ":1.0.0",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    row
  end

  defp own_tool!(ctx, version) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(ctx, @valid_wasm, %{name: "own-tool", version: version},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  # The page open on own-tool's versions, its Remove of `version` pressed.
  defp ask_remove!(conn, version) do
    {view, _html} = listed_page(conn)
    render_click(view, "toggle_expand", %{"ref" => "r:local.own-tool"})
    press_remove!(view, version)
  end

  defp press_remove!(view, version) do
    view
    |> element(~s(button[phx-click="ask_remove"][phx-value-ref="r:local.own-tool:#{version}"]))
    |> render_click()

    view
  end

  # A standing answer of the person's for `name`'s line.
  defp remember!(actor, name) do
    {:ok, _} =
      Arca.Questions.put_standing(
        actor,
        %{
          publisher: "local",
          kind: "r",
          name: name,
          line: "ask delete_table",
          declaration_digest:
            Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"}),
          caller: "any",
          effect: "allow",
          until: nil
        },
        verify: fn -> :ok end
      )

    assert kept(actor, name) == ["allow"]
  end

  # A scaffolded tincture whose manifest is given the canvas block.
  defp canvas!(ctx, name) do
    {:ok, _} = Compendium.Scaffold.create(ctx, name, "t", "0.1.0")
    actor = Sanctum.Context.actor(ctx)
    path = Compendium.EntryPath.manifest_path("t", "local", name, "0.1.0")
    {:ok, manifest} = Arca.get_json(actor, path)
    block = Map.put(manifest["tincture"] || %{}, "canvas", %{})
    :ok = Arca.put(actor, path, Jason.encode!(Map.put(manifest, "tincture", block)))
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
  end

  defp kept(actor, name) do
    {:ok, rows} = Arca.Questions.standing(actor, actor.user_id, "local", "r", name)
    Enum.map(rows, & &1.effect)
  end

  test "a copy that comes with CYFR says so, offers Reset and no Remove", %{conn: conn} do
    {view, html} = expanded_html(conn)

    assert html =~ "shelf-tool"
    assert html =~ ~r/>\s*Comes with CYFR\s*</
    refute has_element?(view, ~s(button[phx-click="ask_remove"]))

    # Reset asks first, naming the copy by its name and version, in the
    # owner's words (entry.reset's declaration), which the page writes none
    # of.
    view |> element(@reset, "Reset") |> render_click()

    assert ask_card(view) == %{
             title: "Reset shelf-tool 1.0.0?",
             sentence: "Your changes to it are lost.",
             label: "Reset"
           }

    assert %{sentence: sentence} = Sanctum.Catalog.words("entry.reset")
    assert ask_card(view).sentence == sentence

    Cyfr.Test.Sandbox.end_views()
  end

  # A copy reset with no edit says what was replaced as it was: never an
  # edited copy.
  test "Reset of an unedited copy says it replaced the copy, never an edited one", %{conn: conn} do
    {view, _html} = expanded_html(conn)
    render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})

    html = render(view)
    assert html =~ "Reset shelf-tool 1.0.0: replaced its copy, by the version CYFR ships."
    refute html =~ "edited copy"

    Cyfr.Test.Sandbox.end_views()
  end

  test "Reset restores the shipped bytes over an edit", %{conn: conn, ctx: ctx} do
    :ok = Arca.put(Sanctum.Context.actor(ctx), @version_dir ++ ["notes.txt"], "edited")
    assert {:ok, true} = Arca.Overlay.edited?(Sanctum.Context.actor(ctx), @version_dir)

    {view, _html} = expanded_html(conn)
    render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})

    # What it replaced, as the owner answered it.
    assert render(view) =~
             "Reset shelf-tool 1.0.0: replaced its copy, by the version CYFR ships."

    # The edit is gone; the copy matches the shipped version again, and a
    # fresh mount agrees.
    refute Arca.exists?(Sanctum.Context.actor(ctx), @version_dir ++ ["notes.txt"])
    assert {:ok, false} = Arca.Overlay.edited?(Sanctum.Context.actor(ctx), @version_dir)

    {_view, html} = expanded_html(conn)
    assert html =~ ~r/>\s*Comes with CYFR\s*</

    Cyfr.Test.Sandbox.end_views()
  end

  test "a newer shipped version is offered as Update and pulled in beside the copy", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    newer = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.1.0"])
    File.mkdir_p!(newer)

    File.write!(
      Path.join(newer, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.1.0", "description" => "shipped"})
    )

    File.write!(Path.join(newer, "reagent.wasm"), @valid_wasm)
    lay_wit!(newer)

    {view, html} = expanded_html(conn)
    assert html =~ "Update to 1.1.0"
    refute html =~ "1.1.0</span>"
    hold_reads(view.pid)

    render_click(view, "pull", %{"ref" => "r:local.shelf-tool:1.1.0"})

    # The copy lands, registered, and the page shows it as the latest
    # version with nothing left to update to, named as a person reads it:
    # by its name and version, never its reference. While the list is read
    # again the receipt never stands beside the offer it answered.
    Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled shelf-tool 1.1.0" end)
    reader = held_read(view)

    html = render(view)
    refute html =~ "Pulled r:"
    refute html =~ "Update to"
    assert html =~ "1.1.0"

    release_read(reader)
    refute listed(view) =~ "Update to"

    newer_dir = ["entries", "local", "r", "shelf-tool", "1.1.0"]
    assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), newer_dir) == {:ok, :shipped}
    assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), @version_dir) == {:ok, :shipped}

    assert {:ok, %{version: "1.1.0"}} =
             Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")

    Cyfr.Test.Sandbox.end_views()
  end

  # An entry a later release adds stands on the page of an athanor set up
  # before it, in a list of its own; one press takes it, and it is then an
  # entry like any other.
  test "an entry a later release adds is offered, and Install takes it", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    {view, _html} = listed_page(conn)
    refute has_element?(view, @offered)

    ship_version!(seed, "0.9.0", "new-lamp")
    ship_version!(seed, "1.0.0", "new-lamp")
    ship_version!(seed, "1.1.0")

    {view, _html} = listed_page(conn)
    row = @offered <> ~s( li[data-ref="r:local.new-lamp:1.0.0"])
    assert has_element?(view, @offered, "Comes with CYFR, not installed")
    assert has_element?(view, row, "shipped")
    # The newest version alone, and a newer version of what is held is its
    # own row's Update.
    refute has_element?(view, @offered <> " li + li")
    refute has_element?(view, ~s(tr[phx-value-ref="r:local.new-lamp"]))
    # The filter holds it to its kind.
    render_click(view, "filter_kind", %{"kind" => "t"})
    listed(view)
    refute has_element?(view, @offered)
    render_click(view, "filter_kind", %{"kind" => ""})
    listed(view)

    view |> element(row <> " button", "Install") |> render_click()
    Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled new-lamp 1.0.0" end)
    listed(view)

    refute has_element?(view, @offered)
    assert has_element?(view, ~s(tr[phx-value-ref="r:local.new-lamp"]))
    assert {:ok, _} = Compendium.Registry.get(ctx, "new-lamp", "1.0.0", "local", "r")

    Cyfr.Test.Sandbox.end_views()
  end

  test "a kind with something to install is not said to be empty", %{conn: conn} do
    Arca.Test.UnitFixtures.seed_entry!("t", "local", "new-view", "1.0.0",
      manifest: %{"version" => "1.0.0", "tincture" => %{"entry" => "index.html"}},
      files: [{"index.html", "<html></html>"}]
    )

    {view, _html} = listed_page(conn)
    row = @offered <> ~s( li[data-ref="t:local.new-view:1.0.0"])

    render_click(view, "filter_kind", %{"kind" => "t"})
    refute listed(view) =~ "No entries found"
    assert has_element?(view, row, "Install")

    # It is no canvas, and there is none to install.
    render_click(view, "filter_kind", %{"kind" => "canvas"})
    assert listed(view) =~ "No entries found"
    refute has_element?(view, row)

    Cyfr.Test.Sandbox.end_views()
  end

  # A pull's receipt is the owner's answer: the reference it resolved, and
  # a dependency it could not pull said as a warning beside what it did
  # pull, never a bare success.
  test "a pull that could not pull one dependency says so beside what it pulled", %{conn: conn} do
    {view, _html} = expanded_html(conn)

    send(
      view.pid,
      {:pull_complete, "r:acme.weather",
       {:ok,
        %{
          status: "pulled",
          entry_ref: "r:acme.weather:1.2.0",
          pulled_dependencies: ["r:acme.http:1.0.0"],
          failed_pulls: ["r:acme.geo:2.0.0"],
          optional_missing: []
        }}}
    )

    assert has_element?(view, ~s([data-test="pull-receipt"]), "Pulled weather 1.2.0.")
    assert has_element?(view, ~s([data-test="pull-receipt-pulled"]), "http 1.0.0")

    assert has_element?(
             view,
             ~s([data-test="pull-receipt-failed"][role="alert"]),
             "Could not pull its dependency geo 2.0.0"
           )

    Cyfr.Test.Sandbox.end_views()
  end

  # The owner's optional dependencies missing and its note are the
  # receipt's too, beside the reference it resolved.
  test "a pull's receipt names its optional dependencies missing and the owner's note",
       %{conn: conn} do
    {view, _html} = expanded_html(conn)

    send(
      view.pid,
      {:pull_complete, "r:acme.asked",
       {:ok,
        %{
          entry_ref: "r:acme.actual:2.3.0",
          optional_missing: ["t:acme.optional:2.0.0"],
          warning: "Check this copy"
        }}}
    )

    assert has_element?(view, ~s([data-test="pull-receipt"]), "Pulled actual 2.3.0.")

    assert has_element?(
             view,
             ~s([data-test="pull-receipt-optional"]),
             "Optional dependency not here: optional 2.0.0."
           )

    assert has_element?(view, ~s([data-test="pull-receipt-note"]), "Check this copy")

    Cyfr.Test.Sandbox.end_views()
  end

  # Two pulls may run at once: each answer keeps its own receipt, the
  # first's failed dependency still said when the second lands, and each
  # is dismissed on its own.
  test "two pulls each keep their own receipt, and each is dismissed on its own", %{conn: conn} do
    {view, _html} = expanded_html(conn)

    send(
      view.pid,
      {:pull_complete, "r:acme.first",
       {:ok, %{entry_ref: "r:acme.first:1.0.0", failed_pulls: ["r:acme.geo:2.0.0"]}}}
    )

    send(view.pid, {:pull_complete, "r:acme.second", {:ok, %{entry_ref: "r:acme.second:3.0.0"}}})

    assert has_element?(view, ~s([data-test="pull-receipt"]), "Pulled first 1.0.0.")
    assert has_element?(view, ~s([data-test="pull-receipt"]), "Pulled second 3.0.0.")
    assert has_element?(view, ~s([data-test="pull-receipt-failed"]), "geo 2.0.0")

    view
    |> element(~s([data-receipt="r:acme.second:3.0.0"] button[phx-click="dismiss_receipt"]))
    |> render_click()

    refute has_element?(view, ~s([data-test="pull-receipt"]), "Pulled second 3.0.0.")
    assert has_element?(view, ~s([data-test="pull-receipt-failed"]), "geo 2.0.0")

    Cyfr.Test.Sandbox.end_views()
  end

  # A pull is pressed on a row far down the list: its receipt stands last
  # in the page and sticks to the foot of its panel, seen wherever the
  # page is scrolled.
  test "a pull's receipt sticks to the foot of the page, wherever it is scrolled",
       %{conn: conn} do
    {view, _html} = expanded_html(conn)
    send(view.pid, {:pull_complete, "r:acme.asked", {:ok, %{entry_ref: "r:acme.asked:1.0.0"}}})

    assert has_element?(
             view,
             ~s(#pull-receipts.sticky.bottom-4 [data-test="pull-receipt"]),
             "asked 1.0.0"
           )

    Cyfr.Test.Sandbox.end_views()
  end

  # Review 1143 round two (8): a receipt that arrives is brought into view,
  # even with the receipts above it scrolled to the oldest: each asks the
  # browser to reveal it as it is drawn.
  test "each receipt is brought into view as it arrives", %{conn: conn} do
    {view, _html} = expanded_html(conn)

    for n <- 1..7 do
      send(view.pid, {:pull_complete, "r:acme.p#{n}", {:ok, %{entry_ref: "r:acme.p#{n}:1.0.0"}}})
    end

    assert has_element?(view, ~s([data-receipt="r:acme.p7:1.0.0"]))

    # Each has an id of its own, so the browser draws the newest as a new
    # element first in the place, and the reveal is its own, never that of
    # the last element reused for the oldest.
    ids =
      for n <- 1..7 do
        selector = ~s([data-receipt="r:acme.p#{n}:1.0.0"][phx-mounted*="phx:reveal"])
        assert has_element?(view, selector)
        view |> element(selector) |> render() |> LazyHTML.from_fragment() |> receipt_id()
      end

    assert length(Enum.uniq(ids)) == 7

    Cyfr.Test.Sandbox.end_views()
  end

  defp receipt_id(html) do
    [id] = html |> LazyHTML.query("[data-receipt]") |> LazyHTML.attribute("id")
    assert String.starts_with?(id, "receipt-")
    id
  end

  test "a list of entries that cannot be read is said as that, never as no entries", %{
    conn: conn,
    ctx: ctx
  } do
    {view, _html} = expanded_html(conn)

    {_html, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unread")

        try do
          send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
          listed(view)
        after
          Arca.Repo.query!("ALTER TABLE entries_unread RENAME TO entries")
        end
      end)

    assert has_element?(view, ~s([data-test="entries-refusal"][role="alert"]))
    refute render(view) =~ "No entries found"

    Cyfr.Test.Sandbox.end_views()
  end

  # A release that ships 1.1.0 and retires 1.0.0 from the bundle: the
  # athanor's copy of 1.0.0, unchanged or edited, is still offered 1.1.0,
  # which lands beside it and leaves the copy as it was. Once it is held,
  # neither the button nor the line's update badge remains.
  test "a copy of a version retired from the bundle is offered the newer shipped version", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    ship_version!(seed, "1.1.0")
    File.rm_rf!(Path.join([seed | @version_dir]))
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, @version_dir ++ ["notes.txt"], "edited")

    {view, _html} = expanded_html(conn)
    assert has_element?(view, @update_badge)
    assert has_element?(view, ~s(button[phx-click="pull"]), "Update to 1.1.0")
    hold_reads(view.pid)

    view
    |> element(~s(button[phx-click="pull"][phx-value-ref="r:local.shelf-tool:1.1.0"]))
    |> render_click()

    Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled shelf-tool 1.1.0" end)
    reader = held_read(view)

    refute has_element?(view, ~s(button[phx-click="pull"]))
    refute has_element?(view, @update_badge)

    release_read(reader)
    listed(view)
    refute has_element?(view, ~s(button[phx-click="pull"]))
    refute has_element?(view, @update_badge)

    assert {:ok, "edited"} = Arca.get(actor, @version_dir ++ ["notes.txt"])

    assert {:ok, %{version: "1.1.0"}} =
             Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")

    Cyfr.Test.Sandbox.end_views()
  end

  # Before the press and after it, the person reads what happens to the
  # copy they hold and which copy runs by name.
  test "Update says the held copy keeps its edits and which copy runs by name", %{
    conn: conn,
    seed: seed
  } do
    ship_version!(seed, "1.1.0")

    {view, _html} = expanded_html(conn)
    assert has_element?(view, ~s([data-test="update-note"]), @kept)

    view
    |> element(~s(button[phx-click="pull"][phx-value-ref="r:local.shelf-tool:1.1.0"]))
    |> render_click()

    Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled shelf-tool 1.1.0" end)
    assert render(view) =~ "Pulled shelf-tool 1.1.0. " <> @kept

    Cyfr.Test.Sandbox.end_views()
  end

  # A draft of the newer version the person scaffolded and edited, never
  # built and so never listed: the page offers nothing, and a pull pressed
  # anyway writes nothing over it.
  test "Update never lands over an unbuilt draft of the newer version", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-tool", "r", "1.1.0")
    file = ["entries", "local", "r", "shelf-tool", "1.1.0", "src", "lib.rs"]
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, file, "// my draft, never built")
    ship_version!(seed, "1.1.0")

    {view, _html} = expanded_html(conn)
    refute has_element?(view, ~s(button[phx-click="pull"]))
    refute has_element?(view, @update_badge)

    refused_pull(view, "r:local.shelf-tool:1.1.0")
    assert {:ok, "// my draft, never built"} = Arca.get(actor, file)

    Cyfr.Test.Sandbox.end_views()
  end

  # The listing carries a thousand rows; the held, edited newer version
  # is not among them. The page reads what is held from the athanor, not
  # from the listing, and the write refuses all the same.
  @tag timeout: 300_000
  test "Update never lands over a held copy the listing did not carry", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    ship_version!(seed, "1.1.0")
    {:ok, _} = Compendium.Pull.pull_shipped(ctx, "r:local.shelf-tool:1.1.0")
    readme = ["entries", "local", "r", "shelf-tool", "1.1.0", "README.md"]
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, readme, "my edited copy")

    for n <- 1..999 do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{name: "spacer", publisher: "alice", version: "1.0.#{n}", manifest: "{}"},
          origin: :remote,
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    own_reagent!(ctx, "shelf-tool", "0.1.0")

    {:ok, %{entries: rows}} =
      Compendium.Providers.Entry.handle(ctx, %{"action" => "list"})

    assert length(rows) == 1000
    assert ["0.1.0"] == for(row <- rows, row.name == "shelf-tool", do: row.version)

    {view, _html} = listed_page(conn)
    render_click(view, "toggle_expand", %{"ref" => "r:local.shelf-tool"})
    refute has_element?(view, ~s(button[phx-click="pull"]))

    refused_pull(view, "r:local.shelf-tool:1.1.0")
    assert {:ok, "my edited copy"} = Arca.get(actor, readme)

    Cyfr.Test.Sandbox.end_views()
  end

  # A fork whose upstream has a newer version wears its own "upstream
  # updated" hint, and no update badge: nothing ships for it to take.
  test "a fork's newer upstream is no shipped update: no badge, no button", %{
    conn: conn,
    ctx: ctx
  } do
    for version <- ~w(1.0.0 1.1.0) do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{
            name: "desk",
            publisher: "alice",
            version: version,
            manifest:
              Jason.encode!(%{"name" => "desk", "version" => version, "publisher" => "alice"})
          },
          origin: :remote,
          unit_files: [
            {["src", "src", "lib.rs"], "// desk"} | Cyfr.Test.Guests.unit_files(:reagent)
          ]
        )
    end

    {:ok, ref} = Prima.EntryRef.parse("r:alice.desk:1.0.0")
    {:ok, _} = Compendium.Fork.fork(ctx, ref)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)

    {view, _html} = listed_page(conn)
    refute has_element?(view, @update_badge)
    render_click(view, "toggle_expand", %{"ref" => "r:local.desk"})
    assert render(view) =~ "upstream updated"
    refute has_element?(view, ~s(button[phx-click="pull"]))

    Cyfr.Test.Sandbox.end_views()
  end

  # A line is its kind, publisher and name, and CYFR keeps no record of
  # where a copy came from: a reagent the person made under a name the
  # bundle ships, before it shipped or after, IS that line, and is offered
  # the shipped version. Taking it lands beside the person's copy and
  # changes none of it.
  for made <- [:before_it_ships, :after_it_ships] do
    @tag made: made
    test "the person's own reagent under a shipped name is offered the shipped version, #{made}, and keeps every file",
         %{conn: conn, ctx: ctx, seed: seed, made: made} do
      if made == :after_it_ships, do: ship_version!(seed, "1.0.0", "lamp")
      dir = own_reagent!(ctx, "lamp", "0.1.0")
      if made == :before_it_ships, do: ship_version!(seed, "1.0.0", "lamp")
      actor = Sanctum.Context.actor(ctx)
      {:ok, before} = Arca.read_subtree(actor, dir)

      {view, _html} = listed_page(conn)
      assert has_element?(view, @update_badge)
      render_click(view, "toggle_expand", %{"ref" => "r:local.lamp"})

      view
      |> element(
        ~s(button[phx-click="pull"][phx-value-ref="r:local.lamp:1.0.0"]),
        "Update to 1.0.0"
      )
      |> render_click()

      Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled lamp 1.0.0" end)
      assert {:ok, ^before} = Arca.read_subtree(actor, dir)

      assert {:ok, %{version: "1.0.0"}} =
               Compendium.Registry.get_latest(ctx, "lamp", "local", "r")

      Cyfr.Test.Sandbox.end_views()
    end
  end

  test "a pull asked while the CYFR is closing starts nothing and says so", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    newer = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.1.0"])
    File.mkdir_p!(newer)

    File.write!(
      Path.join(newer, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.1.0", "description" => "shipped"})
    )

    File.write!(Path.join(newer, "reagent.wasm"), @valid_wasm)
    lay_wit!(newer)

    {view, html} = expanded_html(conn)
    assert html =~ "Update to 1.1.0"

    instance = ctx.instance
    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, _out} = Cyfr.Instances.Gate.begin_close(instance)

    assert render_click(view, "pull", %{"ref" => "r:local.shelf-tool:1.1.0"}) =~
             "Failed to start pull"

    assert {:ok, %{version: "1.0.0"}} =
             Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")

    Cyfr.Test.Sandbox.end_views()
  end

  describe "a reagent whose dependency is stored damaged" do
    # Inspecting the reagent walks its dependencies and finds one stored
    # damaged: the card says so in the detail's place.
    @damaged_dep "r:local.shelf-damaged-dep"
    @damaged_app "r:local.shelf-damaged-app"

    test "the card shows the damage", %{conn: conn, ctx: ctx} do
      ship_reagent!(ctx, "shelf-damaged-dep", %{
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:example.com",
            "reason" => "to call the example API",
            "fields" => ["KEY"],
            "attach" => %{
              "in" => "header",
              "name" => "Authorization",
              "template" => "Bearer {value}"
            },
            "hosts" => ["api.example.com"]
          }
        },
        "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
      })

      ship_reagent!(ctx, "shelf-damaged-app", %{
        "dependencies" => %{"static" => [%{"ref" => @damaged_dep}]}
      })

      Arca.Repo.query!(
        "UPDATE entries SET manifest = '{not json' WHERE name = 'shelf-damaged-dep'"
      )

      Arca.Cache.delete_match(:_)

      {view, _html} = listed_page(conn)
      render_click(view, "toggle_expand", %{"ref" => @damaged_app})
      render(view)

      assert has_element?(
               view,
               ~s([data-test="detail-refused"]),
               Prima.Refusal.message({:corrupt, {:manifest, @damaged_dep}})
             )

      Cyfr.Test.Sandbox.end_views()
    end
  end

  defp ship_reagent!(ctx, name, manifest) do
    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest:
          Map.merge(manifest, %{
            "name" => name,
            "version" => "1.0.0",
            "publisher" => "local"
          }),
        wasm: @valid_wasm,
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  test "an expanded entry shows its description and tags", %{conn: conn} do
    ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: seated_athanor().id}

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "described-tool",
          version: "1.0.0",
          publisher: "local",
          description: "A distinctive description",
          tags: ["distinctive-tag"],
          manifest: Jason.encode!(%{})
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {view, _html} = listed_page(conn)
    render_click(view, "toggle_expand", %{"ref" => "r:local.described-tool"})
    html = view |> element(~s(tr[data-test="entry-detail"])) |> render()

    assert html =~ "A distinctive description"
    assert html =~ "distinctive-tag"

    Cyfr.Test.Sandbox.end_views()
  end

  describe "Search Registry" do
    # The search's rows, once the owner has answered whether each is held.
    defp search!(view, query) do
      view |> form(~s(form[phx-submit="search"]), %{"query" => query}) |> render_submit()
      render_async(view, @listed_ms)
    end

    @empty ~s(The registry lists nothing matching "shelf".)

    test "a registry that answers nothing says so beside the local rows", %{conn: conn} do
      stub = Cyfr.Test.HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      Cyfr.Test.HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => [], "total" => 0}))
      end)

      {view, _html} = listed_page(conn)
      search!(view, "shelf")

      assert has_element?(view, ~s([data-test="registry-empty"]), @empty)
      assert has_element?(view, ~s(tr[phx-click="toggle_search_expand"]), "shelf-tool")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a registry row with no version is shown, and the line says nothing of it", %{
      conn: conn
    } do
      stub = Cyfr.Test.HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      Cyfr.Test.HTTPStub.expect_once(stub, "GET", "/v1/entries", fn conn ->
        row = %{"name" => "weather", "kind" => "r", "namespace_slug" => "alice"}

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => [row], "total" => 1}))
      end)

      {view, _html} = listed_page(conn)
      search!(view, "weather")

      assert has_element?(view, ~s(tr[phx-click="toggle_search_expand"]), "weather")
      assert has_element?(view, ~s(button[phx-click="pull"][phx-value-ref="r:alice.weather"]))
      refute has_element?(view, ~s([data-test="registry-empty"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # config/test.exs points the registry at a port with no listener: what
    # CYFR ships is found with no network.
    test "a search finds what comes with CYFR and is not installed, and installs it", %{
      conn: conn,
      seed: seed
    } do
      ship_version!(seed, "1.0.0", "new-lamp")
      {view, _html} = listed_page(conn)
      search!(view, "lamp")

      row = ~s(tr[phx-value-name="new-lamp"])
      assert has_element?(view, row, "Comes with CYFR")

      view
      |> element(row <> ~s( button[phx-value-ref="r:local.new-lamp:1.0.0"]), "Install")
      |> render_click()

      Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled new-lamp 1.0.0" end)
      listed(view)

      Prima.Test.Wait.wait_until(fn ->
        has_element?(view, row, "Installed") and not has_element?(view, row, "Comes with CYFR")
      end)

      Cyfr.Test.Sandbox.end_views()
    end

    # The installed 1.0.0 does not say "lantern"; the version CYFR ships
    # beside it does.
    test "a search finds a newer version by what it says of itself", %{conn: conn, seed: seed} do
      ship_version!(seed, "1.1.0")

      File.write!(
        Path.join(seed, "entries/local/r/shelf-tool/1.1.0/cyfr-manifest.json"),
        Jason.encode!(%{"version" => "1.1.0", "description" => "Now with a lantern"})
      )

      {view, _html} = listed_page(conn)
      refute search!(view, "lantern") =~ "No results for"

      row = ~s(tr[phx-value-name="shelf-tool"])
      assert has_element?(view, row, "Comes with CYFR")

      assert has_element?(
               view,
               row <> ~s( button[phx-value-ref="r:local.shelf-tool:1.1.0"]),
               "Update"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # config/test.exs points the registry at a port with no listener.
    test "a registry that could not be searched shows its note and never says it lists nothing",
         %{conn: conn} do
      {view, _html} = listed_page(conn)
      html = search!(view, "shelf")

      assert html =~ "INCOMPLETE RESULTS"
      refute has_element?(view, ~s([data-test="registry-empty"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a search the store cannot answer shows the store's refusal", %{conn: conn} do
      {view, _html} = listed_page(conn)

      try do
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")
        search!(view, "shelf")
      after
        Arca.Repo.query!("ALTER TABLE entries_unavailable RENAME TO entries")
      end

      line = view |> element(~s([data-test="search-note"])) |> render()
      assert line =~ "Could not search: " <> PrismWeb.Ops.error_message(:database_error)
      refute line =~ "crashed"

      Cyfr.Test.Sandbox.end_views()
    end

    # The registry answering each search with `rows`.
    defp registry!(rows) do
      stub = Cyfr.Test.HTTPStub.open()
      Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      Cyfr.Test.HTTPStub.expect(stub, "GET", "/v1/entries", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{"entries" => rows, "total" => length(rows)}))
      end)
    end

    # Whether the person holds what a search row shows is the search's own
    # answer, the Compendium's: a search row is offered a Pull only when
    # the answer says the person does not hold it. The page open on a
    # search for "shelf" that finds the held shelf-tool, and the
    # registry's `rows` beside it.
    defp held_search!(conn, rows \\ []) do
      registry!(rows)
      {view, _html} = listed_page(conn)
      search!(view, "shelf")
      assert has_element?(view, ~s(tr[phx-click="toggle_search_expand"]), "Installed")
      view
    end

    @held_pull ~s(button[phx-click="pull"][phx-value-ref^="r:local.shelf-tool"])
    @row ~s(tr[phx-click="toggle_search_expand"])

    # The registry's row of alice's shelf-remote 1.0.0, and its Pull.
    @remote %{
      "name" => "shelf-remote",
      "version" => "1.0.0",
      "kind" => "r",
      "namespace_slug" => "alice"
    }
    @remote_pull ~s(button[phx-click="pull"][phx-value-ref^="r:alice.shelf-remote"])

    @search_note ~s([data-test="search-note"])
    @unanswered "No answer came within thirty seconds."

    # The search's deadline passing, as its timer would send it.
    defp search_deadline!(view) do
      token = :sys.get_state(view.pid).socket.assigns.task_timeouts[:search]
      send(view.pid, {:task_timeout, :search, token})
    end

    # The searches the gate has recorded.
    defp searches do
      %{rows: [[count]]} =
        Arca.Repo.query!(
          "SELECT count(*) FROM call_logs WHERE tool = 'entry' AND action = 'search'"
        )

      count
    end

    # A copy of alice's `name` at `version`, held as a pull lands it.
    defp remote_copy!(ctx, name, version) do
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          @valid_wasm,
          %{name: name, publisher: "alice", version: version, manifest: "{}"},
          origin: :remote,
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )
    end

    # A change announced on the bus asks the search again: while it is out
    # its rows stay, with no status and no Pull, and the list shows
    # Loading… as after the person's own write.
    test "a search asked again after a change offers no Pull while it is out", %{
      conn: conn,
      ctx: ctx
    } do
      view = held_search!(conn)
      hold_reads(view.pid)
      send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
      readers = held_reads(view)
      assert length(readers) == 2
      # The list gives way as it does after the person's own write.
      assert has_element?(view, "#page-content .waits", "Loading…")
      assert has_element?(view, @row, "shelf-tool")
      refute has_element?(view, ~s(button[phx-click="pull"]))
      refute has_element?(view, @row, "Installed")

      Enum.each(readers, &release_read/1)
      listed(view)
      assert has_element?(view, @row, "Installed")
      refute has_element?(view, @held_pull)

      Cyfr.Test.Sandbox.end_views()
    end

    # Twelve quick searches run one at a time: while one is out the newest
    # waits, and when it ends the waiting one starts; the answers of the
    # ones between are never asked for.
    test "twelve quick searches run one at a time, the newest waiting", %{conn: conn} do
      registry!([%{"name" => "weather", "kind" => "r", "namespace_slug" => "alice"}])
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)

      view |> form(~s(form[phx-submit="search"]), %{"query" => "shelf"}) |> render_submit()
      first = held_read(view)
      watch = Process.monitor(first)

      for query <- Enum.map(1..10, &"shelf #{&1}") ++ ["weather"],
          do: view |> form(~s(form[phx-submit="search"]), %{"query" => query}) |> render_submit()

      assert {:ok, [^first]} = Phoenix.LiveView.Channel.async_pids(view.pid)
      refute has_element?(view, ~s(button[phx-click="pull"]))

      release_read(first)
      assert_receive {:DOWN, ^watch, :process, ^first, _reason}, @listed_ms
      second = held_read(view)
      release_read(second)
      listed(view)

      assert has_element?(view, ~s(button[phx-click="pull"][phx-value-ref="r:alice.weather"]))
      refute has_element?(view, @row, "shelf-tool")

      Cyfr.Test.Sandbox.end_views()
    end

    # A search with no answer within the page's deadline for its tasks is
    # said as one that could not be run and lets the waiting one start; its
    # answer, landing later, is dropped. Its call is never stopped.
    test "a search with no answer in time lets the waiting one start, and its late answer is dropped",
         %{conn: conn} do
      registry!([%{"name" => "weather", "kind" => "r", "namespace_slug" => "alice"}])
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)

      view |> form(~s(form[phx-submit="search"]), %{"query" => "shelf"}) |> render_submit()
      first = held_read(view)
      view |> form(~s(form[phx-submit="search"]), %{"query" => "weather"}) |> render_submit()
      assert {:ok, [^first]} = Phoenix.LiveView.Channel.async_pids(view.pid)

      # The search's deadline passes (`arm_task_timeout/2`'s message), and
      # its notice stays while the waiting one runs.
      search_deadline!(view)
      second = held_read(view)
      assert Process.alive?(first)
      assert has_element?(view, @search_note, @unanswered)

      release_read(second)
      watch = Process.monitor(first)
      release_read(first)
      assert_receive {:DOWN, ^watch, :process, ^first, _reason}, @listed_ms
      listed(view)

      assert has_element?(view, ~s(button[phx-click="pull"][phx-value-ref="r:alice.weather"]))
      refute has_element?(view, @row, "shelf-tool")
      refute has_element?(view, @search_note, @unanswered)

      Cyfr.Test.Sandbox.end_views()
    end

    # The same with a change on the bus asking the same search again.
    test "a search with no answer in time keeps its notice while the bus's retry runs", %{
      conn: conn,
      ctx: ctx
    } do
      registry!([])
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)

      view |> form(~s(form[phx-submit="search"]), %{"query" => "shelf"}) |> render_submit()
      first = held_read(view)
      send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
      {:ok, out} = Phoenix.LiveView.Channel.async_pids(view.pid)
      [listing] = out -- [first]
      assert_receive {:read_held, ^listing}, @listed_ms

      search_deadline!(view)
      assert has_element?(view, @search_note, @unanswered)

      listed(view)
      refute has_element?(view, @search_note, @unanswered)
      assert has_element?(view, @row, "Installed")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a search with no answer in time and none waiting says it could not be run", %{
      conn: conn
    } do
      registry!([])
      {view, _html} = listed_page(conn)
      hold_reads(view.pid)

      view |> form(~s(form[phx-submit="search"]), %{"query" => "shelf"}) |> render_submit()
      first = held_read(view)
      search_deadline!(view)

      assert has_element?(view, @search_note, "Could not search: " <> @unanswered)

      watch = Process.monitor(first)
      release_read(first)
      assert_receive {:DOWN, ^watch, :process, ^first, _reason}, @listed_ms
      listed(view)

      refute has_element?(view, @row, "shelf-tool")

      assert has_element?(view, @search_note, @unanswered)

      Cyfr.Test.Sandbox.end_views()
    end

    # Twelve changes on the bus with a search open read the list and the
    # search twice each, not twelve times.
    test "twelve changes on the bus read the list and the search at most twice each", %{
      conn: conn,
      ctx: ctx
    } do
      view = held_search!(conn)
      hold_reads(view.pid)
      actor = Sanctum.Context.actor(ctx)
      for _ <- 1..12, do: send(view.pid, Cyfr.Bus.Entries.new(actor, :changed))

      first = held_reads(view)
      assert length(first) == 2
      watches = Enum.map(first, &Process.monitor/1)
      Enum.each(first, &release_read/1)

      for watch <- watches,
          do: assert_receive({:DOWN, ^watch, :process, _pid, _reason}, @listed_ms)

      second = held_reads(view)
      assert length(second) == 2
      Enum.each(second, &release_read/1)
      listed(view)

      assert {:ok, []} = Phoenix.LiveView.Channel.async_pids(view.pid)
      assert has_element?(view, @row, "Installed")

      Cyfr.Test.Sandbox.end_views()
    end

    # A write asks the search again, and every row is unknown until it
    # lands; an answer the guard keeps from the page leaves no row held or
    # offered.
    test "after a reset, a search whose answer is kept from the page offers no Pull for the copy still held",
         %{conn: conn, ctx: ctx} do
      view = held_search!(conn)
      hold_reads(view.pid)
      render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})
      readers = held_reads(view)
      assert length(readers) == 2
      refute has_element?(view, @held_pull)
      refute has_element?(view, @row, "Installed")
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      html =
        try do
          Enum.each(readers, &release_read/1)
          listed(view)
        after
          Arca.Repo.query!("ALTER TABLE sessions_unavailable RENAME TO sessions")
        end

      assert html =~ "Your session could not be checked just now."

      assert {:ok, %{version: "1.0.0"}} =
               Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")

      refute has_element?(view, @held_pull)
      refute has_element?(view, @row, "Installed")

      Cyfr.Test.Sandbox.end_views()
    end

    # A filter asks the search again: an entry that landed with nothing
    # announced is in the list and held in search alike.
    test "a filter asks the search again, so the list and search agree on an entry that landed unannounced",
         %{conn: conn, ctx: ctx} do
      view = held_search!(conn, [@remote])
      assert has_element?(view, @remote_pull)
      remote_copy!(ctx, "shelf-remote", "1.0.0")

      render_click(view, "filter_kind", %{"kind" => "r"})
      listed(view)

      assert has_element?(
               view,
               ~s(tr[phx-click="toggle_expand"][phx-value-ref="r:alice.shelf-remote"])
             )

      refute has_element?(view, @remote_pull)
      assert has_element?(view, ~s(#{@row}[phx-value-name="shelf-remote"]), "Up to date")

      Cyfr.Test.Sandbox.end_views()
    end

    # A versionless registry row of a held entry is Installed, not Up to
    # date, since the registry named no version, and beside the held rows
    # it offers no versionless Pull of its own; a row whose reference the
    # Compendium would refuse is not shown, and the note says so.
    test "a versionless row of a held entry is held, and a row with a bad version is not shown",
         %{conn: conn, ctx: ctx} do
      remote_copy!(ctx, "shelf-alpha", "1.0.0")
      remote_copy!(ctx, "shelf-alpha", "1.1.0")
      versionless = Map.delete(%{@remote | "name" => "shelf-alpha"}, "version")
      bad = %{@remote | "name" => "shelf-bad", "version" => "not-a-version"}
      view = held_search!(conn, [versionless, bad])
      row = ~s(#{@row}[phx-value-name="shelf-alpha"])
      view |> element(row) |> render_click()

      assert has_element?(view, row, "Installed")
      refute has_element?(view, row, "Up to date")

      refute has_element?(
               view,
               ~s(button[phx-click="pull"][phx-value-ref^="r:alice.shelf-alpha"])
             )

      refute has_element?(view, ~s(#{@row}[phx-value-name="shelf-bad"]))
      assert has_element?(view, ~s([data-test="search-note"]), "it is not shown")

      Cyfr.Test.Sandbox.end_views()
    end

    # A held entry's versionless row that only the registry returned came
    # from the registry: the page never says the registry lists nothing.
    test "a held versionless row from the registry is the registry's answer", %{
      conn: conn,
      ctx: ctx
    } do
      remote_copy!(ctx, "gust", "1.0.0")
      view = held_search!(conn, [Map.delete(%{@remote | "name" => "gust"}, "version")])

      assert has_element?(view, ~s(#{@row}[phx-value-name="gust"]), "Installed")
      refute has_element?(view, ~s([data-test="registry-empty"]))

      Cyfr.Test.Sandbox.end_views()
    end

    # Several versions held of one entry are each held, and no Update is
    # shown while the newest held is the registry's newest.
    test "several held versions of one entry are each held, with no Update", %{
      conn: conn,
      ctx: ctx
    } do
      remote_copy!(ctx, "shelf-remote", "1.0.0")
      remote_copy!(ctx, "shelf-remote", "2.0.0")
      view = held_search!(conn, [@remote, %{@remote | "version" => "2.0.0"}])
      row = ~s(#{@row}[phx-value-name="shelf-remote"])
      view |> element(row) |> render_click()

      assert has_element?(view, row, "Up to date")
      refute has_element?(view, row, "Update")
      refute has_element?(view, @remote_pull)

      Cyfr.Test.Sandbox.end_views()
    end

    # A version removed with the search open is offered again once the
    # search, asked again, says the person no longer holds it.
    test "a version removed with the search open is offered Pull", %{conn: conn, ctx: ctx} do
      remote_copy!(ctx, "shelf-remote", "1.0.0")
      view = held_search!(conn, [@remote])
      row = ~s(#{@row}[phx-value-name="shelf-remote"])
      assert has_element?(view, row, "Up to date")

      render_click(view, "toggle_expand", %{"ref" => "r:alice.shelf-remote"})

      view
      |> element(~s(button[phx-click="ask_remove"][phx-value-ref="r:alice.shelf-remote:1.0.0"]))
      |> render_click()

      searches = searches()
      answer_ask(view)
      listed(view)

      # Its own refresh and the bus's news of it, one waiting on the other.
      assert searches() - searches <= 2

      assert has_element?(
               view,
               ~s(button[phx-click="pull"][phx-value-ref="r:alice.shelf-remote:1.0.0"])
             )

      refute has_element?(view, row, "Up to date")

      Cyfr.Test.Sandbox.end_views()
    end

    # A filter's list cannot say what the person holds of another kind: a
    # held reagent stays held under Tinctures, and one not held is still
    # offered.
    test "a kind filter keeps a held row held and still offers one not held", %{conn: conn} do
      weather = %{"name" => "weather", "kind" => "r", "namespace_slug" => "alice"}
      view = held_search!(conn, [weather])
      assert has_element?(view, ~s(button[phx-click="pull"][phx-value-ref="r:alice.weather"]))

      render_click(view, "filter_kind", %{"kind" => "t"})
      listed(view)

      refute has_element?(view, ~s(section[data-kind="r"]))
      refute has_element?(view, @held_pull)
      assert has_element?(view, ~s(tr[phx-click="toggle_search_expand"]), "Installed")
      assert has_element?(view, ~s(button[phx-click="pull"][phx-value-ref="r:alice.weather"]))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a list that could not be read offers no Pull for what is held", %{conn: conn, ctx: ctx} do
      view = held_search!(conn)

      html =
        try do
          Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unread")
          send(view.pid, Cyfr.Bus.Entries.new(Sanctum.Context.actor(ctx), :changed))
          listed(view)
        after
          Arca.Repo.query!("ALTER TABLE entries_unread RENAME TO entries")
        end

      assert html =~ "Your entries could not be read"
      refute has_element?(view, @held_pull)

      Cyfr.Test.Sandbox.end_views()
    end

    # A search row's digest is the search's own copy of the local one, not
    # the registry's: after a reset the restored version is held, not an
    # update, and neither the row nor its version offers Pull.
    test "a reset with search open shows the restored version held, with no Update and no Pull",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      :ok = Arca.put(actor, @version_dir ++ ["reagent.wasm"], Cyfr.Test.Guests.wasm(:echo))
      :ok = Arca.delete(actor, @version_dir ++ ["wit", "reagent.wit"])

      for {path, bytes} <- Cyfr.Test.Guests.unit_files(:echo),
          do: :ok = Arca.put(actor, @version_dir ++ path, bytes)

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, @version_dir)
      view = held_search!(conn)
      row = ~s(tr[phx-click="toggle_search_expand"][phx-value-name="shelf-tool"])
      view |> element(row) |> render_click()

      render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})
      assert listed(view) =~ "Reset shelf-tool 1.0.0"

      assert has_element?(view, row, "Installed")
      refute has_element?(view, row, "Update")
      refute has_element?(view, @held_pull)

      Cyfr.Test.Sandbox.end_views()
    end

    # The listing is capped at a thousand versions and the search is not:
    # an entry held beyond the cap is held, a newer version of it in the
    # registry is an Update and offered, and one not held is offered.
    @tag timeout: 300_000
    test "an entry held beyond the listing's cap is held, its newer version is an Update, and one not held is offered",
         %{conn: conn, ctx: ctx} do
      remote_copy!(ctx, "shelf-held", "1.0.0")

      # Newer than shelf-tool and shelf-held and named before them, each
      # spacer lists first.
      for n <- 1..1000 do
        {:ok, _} =
          Compendium.Registry.publish_bytes(
            ctx,
            @valid_wasm,
            %{name: "a-spacer", publisher: "alice", version: "1.0.#{n}", manifest: "{}"},
            origin: :remote,
            unit_files: Cyfr.Test.Guests.unit_files(:reagent)
          )
      end

      remote = %{
        "name" => "shelf-remote",
        "version" => "1.0.0",
        "kind" => "r",
        "namespace_slug" => "alice"
      }

      held = %{remote | "name" => "shelf-held"}
      view = held_search!(conn, [remote, held, %{held | "version" => "2.0.0"}])
      listing = :sys.get_state(view.pid).socket.assigns.all_entries
      assert length(listing) == 1000
      refute Enum.any?(listing, &(&1.name in ["shelf-tool", "shelf-held"]))

      row = ~s(#{@row}[phx-value-name="shelf-held"])
      view |> element(row) |> render_click()
      assert has_element?(view, row, "Installed")
      assert has_element?(view, row, "Update")

      refute has_element?(
               view,
               ~s(button[phx-click="pull"][phx-value-ref="r:alice.shelf-held:1.0.0"])
             )

      assert has_element?(
               view,
               ~s(button[phx-click="pull"][phx-value-ref="r:alice.shelf-held:2.0.0"])
             )

      assert has_element?(
               view,
               ~s(button[phx-click="pull"][phx-value-ref^="r:alice.shelf-remote"])
             )

      refute has_element?(view, @held_pull)

      Cyfr.Test.Sandbox.end_views()
    end

    test "a search that could not be run says why, and can still be cleared", %{
      conn: conn,
      ctx: ctx
    } do
      {view, _html} = listed_page(conn)

      # A change of an entry's unit still moving: the index answers
      # unavailable, so the search is refused whole.
      {:ok, _pending} =
        Arca.StorageProjectionChanges.begin_edit(
          Sanctum.Context.actor(ctx),
          "entries",
          "local/r/shelf-tool/1.0.0"
        )

      html = search!(view, "shelf")

      reason = PrismWeb.Ops.error_message({:unavailable, "Entry index"})
      assert has_element?(view, ~s([data-test="search-note"]), "Could not search: " <> reason)
      refute html =~ "No results for"
      refute has_element?(view, ~s([data-test="registry-empty"]))

      # The box keeps the query, and Clear still empties it.
      assert has_element?(view, ~s(input[name="query"][value="shelf"]))
      view |> element(~s(button[phx-click="clear_search"]), "Clear") |> render_click()
      refute has_element?(view, ~s(input[name="query"][value="shelf"]))
      refute has_element?(view, ~s([data-test="search-note"]))

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "the expanded row" do
    test "links the reagent's run page", %{conn: conn} do
      {view, _html} = expanded_html(conn)

      assert has_element?(
               view,
               ~s(a[data-test="run-page"][href$="/compendium/r:local.shelf-tool:1.0.0"])
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # A reagent runs on its manifest, so the row has no grant to ask,
    # list or revoke, and no setup plan to read.
    test "offers no grant, lists none and reads no setup plan", %{conn: conn} do
      {view, html} = expanded_html(conn)

      assert has_element?(view, @reset, "Reset")
      refute html =~ "Grant access"
      refute html =~ "Needs grant"
      refute html =~ "setup plan"
      refute has_element?(view, ~s([id^="grants-"]))

      Cyfr.Test.Sandbox.end_views()
    end
  end
end
