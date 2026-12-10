# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellCanvasTest do
  @moduledoc """
  The canvases in the shell, and the fallback.

  The shell shows the daily thread's canvas, its working version opened
  as a canvas frame on the canvas's own page, and draws the picker only
  when no canvas runs: a thread whose canvas nobody installed. A new
  person sees the shipped canvas, validated once and then opened live. A
  canvas is decided against the listing read as it is decided, so what
  was installed or removed while the shell is open is decided as it now
  stands. Nothing whose presence varies comes before the canvas layer,
  and no element around its frames pushes an event. It reads the layout
  again when one of the person's own sessions publishes it. A full frame
  over a canvas freezes it; moving to another thread freezes the canvas
  left and its apps, and shows that thread's, with no wrap.
  A canvas's `open` places a listed tincture where its arrangement puts
  it. A canvas shown and not ready
  within the whole period from its showing, one that fails before its
  ready, one whose frame dies and one refused at open fall back: the
  shipped canvas in its place, every app kept, one line offering to try
  again and the kept version, which restores and opens only that canvas.

  Takes a slot through `Arca.ControlPlane` in the ownership case, which
  writes the process-wide standing record; that case saves and restores it.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Prism.Frames

  # The shipped canvas's versions, as the seed holds them.
  @seed_canvas Path.expand("../../../../../seed/entries/local/t/canvas", __DIR__)

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_canvas_#{System.unique_integer([:positive])}")
    original_path = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      Application.put_env(:arca, :test_storage, original_path)
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, user: user, athanor: athanor, ctx: ctx}
  end

  # ---- what the athanor holds -----------------------------------------------

  # A tincture version laid in the athanor's tree with its entry row:
  # `tincture` its manifest's block, `files` its files, under `publisher`
  # (`local` unless named). Answers the row's release digest.
  defp lay!(ctx, name, version, tincture, files, opts \\ []) do
    publisher = Keyword.get(opts, :publisher, "local")

    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => publisher,
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
      manifest: manifest,
      files: files
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name <> version), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: publisher,
        publisher_id: "local|#{publisher}|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    acknowledged!(ctx)

    if Keyword.get(opts, :granted, true),
      do: Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:#{publisher}.#{name}")

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    release_digest
  end

  # The rows these fixtures write are the registry's, as a commit would
  # have written them: the root's projection is told it holds them after a
  # row is written and after a unit is laid, so a read derives nothing
  # over them from the units the fixtures commit.
  defp acknowledged!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  defp tincture!(ctx, name, tincture \\ %{}) do
    lay!(ctx, name, "1.0.0", Map.merge(%{"entry" => "index.html"}, tincture), [
      {"index.html", "<html><head></head><body>#{name}</body></html>"}
    ])
  end

  # Every version of tincture `name` gone from the athanor's tree — each
  # version's unit cleared beneath its name, as a reset of the tree takes
  # them — and the registry scanned again.
  defp unlay!(ctx, name) do
    cleared =
      Arca.Overlay.with_internal_writes(fn ->
        Arca.delete_tree(Sanctum.Context.actor(ctx), ["entries", "local", "t", name])
      end)

    true = cleared in [:ok, {:error, :not_found}]
    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
  end

  # A canvas version, granted as the person would grant it unless
  # `granted: false` leaves the grant as it was.
  defp canvas!(
         ctx,
         name,
         version \\ "1.0.0",
         desktop \\ %{"data" => ["runs.changes"]},
         opts \\ []
       ) do
    lay!(
      ctx,
      name,
      version,
      %{"entry" => "index.html", "canvas" => desktop},
      [{"index.html", "<html><head></head><body>#{name}</body></html>"}],
      opts
    )
  end

  # The shipped canvas: the newest version the seed holds.
  defp seed,
    do: Path.join(@seed_canvas, Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version)

  defp seed_manifest,
    do: seed() |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()

  # The shipped canvas, as the seed holds it, installed in the athanor.
  defp shipped!(ctx) do
    manifest = seed_manifest()

    files =
      for path <- Path.wildcard(Path.join(seed(), "**/*")),
          File.regular?(path),
          relative = Path.relative_to(path, seed()),
          relative != "cyfr-manifest.json",
          do: {relative, File.read!(path)}

    lay!(ctx, "canvas", manifest["version"], manifest["tincture"], files)
  end

  # Version `version` of tincture `name` gone from the athanor's tree and
  # its rows, and the registry scanned again.
  defp unlay_version!(ctx, name, version) do
    actor = Sanctum.Context.actor(ctx)

    {:ok, :deleted} =
      Arca.Overlay.drop_unit(actor, ["entries", "local", "t", name, version])

    :ok = Arca.EntryStorage.delete_entry(actor, name, version, "local", "t")
    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
  end

  # The canvas `name`'s versions document, as a glass's validation leaves it.
  defp versions!(ctx, name, fields) do
    actor = Sanctum.Context.actor(ctx)

    revision =
      case Arca.CanvasVersions.get(actor, Prima.EntryRef.canvas_key("local", name)) do
        {:ok, %{revision: revision}} -> revision
        {:error, :not_found} -> 0
      end

    {:ok, _} =
      Arca.CanvasVersions.publish(
        actor,
        Prima.EntryRef.canvas_key("local", name),
        Map.merge(Arca.CanvasVersions.empty(), fields),
        revision
      )
  end

  defp versions(ctx, name) do
    case Arca.CanvasVersions.get(
           Sanctum.Context.actor(ctx),
           Prima.EntryRef.canvas_key("local", name)
         ) do
      {:ok, %{document: document}} -> document
      {:error, :not_found} -> Arca.CanvasVersions.empty()
    end
  end

  defp posture(apps), do: %{"tinctures" => apps}

  defp app(tincture, placement, order \\ 0, minimised \\ false) do
    %{
      "tincture" => tincture,
      "placement" => placement,
      "order" => order,
      "minimised" => minimised
    }
    |> Map.merge(
      case placement do
        "window" -> %{"geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}}
        "tile" -> %{"side" => "right", "share" => 2500}
        "full" -> %{}
      end
    )
  end

  # Publish the person's layout as the layout tool does, from another
  # session of theirs: `daily` the daily thread's canvas, `:workspace` the
  # canvas of a workspace thread whose row names none (`daily` unless
  # given), `:postures` the daily thread's apps.
  defp layout!(user, athanor, daily, opts \\ []) do
    ctx = person(user, athanor)

    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(ctx)

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => %{
          "version" => 4,
          "daily" => daily,
          "workspace" => Keyword.get(opts, :workspace, daily),
          "postures" => Keyword.get(opts, :postures, %{})
        },
        "revision" => revision
      })
  end

  # A workspace thread of the athanor titled `title`, its work done, that
  # runs `:canvas` when given and the layout's `workspace` otherwise.
  # Answers its id.
  defp thread!(ctx, title, opts \\ []) do
    id = Prima.UUID7.generate_id("thread")
    now = DateTime.utc_now()

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.Thread, [
        %{
          id: id,
          athanor_id: ctx.athanor_id,
          kind: "workspace",
          workspace_state: "done",
          title: title,
          canvas: Keyword.get(opts, :canvas),
          created_by: Prima.Author.system(),
          last_message_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

    id
  end

  # Workspace thread `id` announced on the person's list, as a change to
  # it is announced: the shell reads it again by its id.
  defp listed!(view, ctx, id),
    do: send(view.pid, Cyfr.Bus.ThreadListed.new(Sanctum.Context.actor(ctx), :workspace, id: id))

  # Workspace thread `id` archived, which takes it off the list, and the
  # change announced.
  defp archive!(view, ctx, id) do
    {:ok, _} = Arca.ThreadStorage.archive(Sanctum.Context.actor(ctx), id)
    listed!(view, ctx, id)
  end

  # The person's own context, as another of their sessions holds it.
  defp person(user, athanor) do
    Sanctum.Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.user_id,
      athanor_id: athanor.id,
      permissions: Sanctum.Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  # ---- the shell ------------------------------------------------------------

  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)
    Process.put(:view, view)
    # The canvas's read and the shell's placing are messages to the view;
    # they end in a canvas decided on, or in its fallback.
    settle!(view, fn ->
      assigns = assigns(view)
      assigns.showing != :pending or assigns.fallbacks != %{}
    end)

    view
  end

  # The canvas reads the layout again through messages the view handles
  # in turn: render until `check` holds, a bounded number of times.
  defp settle!(view, check) do
    wait_until(fn -> render(view) && check.() end, 2_000, "the shell to settle")
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns
  defp frames(view), do: assigns(view).frames
  defp canvas(view, id \\ "daily"), do: Frames.get(frames(view), {:canvas, id})
  defp validation(view, id \\ "daily"), do: Frames.get(frames(view), {:validation, id})
  defp opened(view), do: Frames.list(frames(view))

  # The answer the shell tells a frame over its port, as the canvas hook
  # hands it on.
  defp answer!(view, frame_id, verb) do
    assert_push_event(view, "canvas_answer", %{frame: ^frame_id, verb: ^verb, args: args}, 5_000)
    args
  end

  defp dropped(view), do: Frames.dropped(frames(view))

  defp row(frame_id) do
    Arca.Repo.one(from(f in Arca.Schemas.FrameCredential, where: f.frame_id == ^frame_id))
  end

  defp rows, do: Arca.Repo.all(Arca.Schemas.FrameCredential)

  # Frame `frame_id`'s credential revoked behind the shell's back, so the
  # activation its trial reports spends nothing and records nothing.
  defp revoke!(frame_id) do
    {1, _} =
      Arca.Repo.update_all(
        from(f in Arca.Schemas.FrameCredential, where: f.frame_id == ^frame_id),
        set: [state: "revoked"]
      )
  end

  defp verify(bearer),
    do:
      Sanctum.TinctureAuth.verify_frame_credential(Arca.Test.SuiteBoot.instance(), bearer,
        entry: :loopback
      )

  defp past?(at), do: DateTime.compare(at, DateTime.utc_now()) == :lt

  # Every `frame_bearer` and `frame_state` the view pushed for `frame_id`
  # so far, in the order it pushed them.
  defp frame_pushes(%{proxy: {ref, _topic, _}} = view, frame_id) do
    _ = render(view)

    receive do
      {^ref, {:push_event, event, %{frame: ^frame_id} = payload}}
      when event in ["frame_bearer", "frame_state"] ->
        [{event, payload} | frame_pushes(view, frame_id)]
    after
      0 -> []
    end
  end

  # Every session of the person ended a minute ago.
  defp end_sessions!(user) do
    sessions = from(s in Arca.Schemas.Session, where: s.user_id == ^user.user_id)
    hashes = Arca.Repo.all(from(s in sessions, select: s.token_hash))
    assert hashes != []
    Arca.Repo.update_all(sessions, set: [expires_at: DateTime.add(DateTime.utc_now(), -60)])
    Enum.each(hashes, &Sanctum.Caller.invalidate_hash(Arca.Test.SuiteBoot.instance(), &1))
  end

  # The frame credential's lifetime, installed beside whatever the run
  # installed and restored after.
  defp deadline_setting!(seconds) do
    previous = Arca.PlatformSettings.installed()

    on_exit(fn ->
      if previous,
        do: Arca.PlatformSettings.install_defaults!(previous),
        else: Arca.PlatformSettings.uninstall()
    end)

    Arca.PlatformSettings.install_defaults!(
      Map.put(previous || %{}, "frame_credential_deadline_s", %{default: seconds, stale: :serve})
    )
  end

  # A canvas frame's handshake: the wire's canvas handshake reply.
  defp handshake!(view, frame_id) do
    render_hook(view, "frame_handshake", %{"frame" => frame_id})
    assert_reply(view, %{"credential" => _, "canvas" => _} = reply)
    reply
  end

  # A canvas's stream connection on its own path, as its page's SDK opens
  # one (`Cyfr.Test.FrameSocket`).
  defp canvas_socket(frame_id), do: Cyfr.Test.FrameSocket.connect({:canvas, frame_id})

  # Subscription `sub` to `stream` under `bearer` on `socket`: the first
  # answer the connection gives it.
  defp canvas_stream(socket, sub, bearer, stream) do
    Cyfr.Test.FrameSocket.subscribe(socket, sub, bearer, stream)
    assert_receive {:socket, ^socket, %{"sub" => ^sub} = answer}, 10_000
    answer
  end

  # The end of subscription `sub` on `socket`, past any event before it.
  defp canvas_stream_ended(socket, sub) do
    assert_receive {:socket, ^socket, %{"sub" => ^sub, "type" => "ended"} = ended}, 10_000
    ended
  end

  # The visible canvas's open of the listed tincture `ref`, a person's verb.
  defp open!(view, ref) do
    shown = canvas(view, Frames.visible_canvas(frames(view)))
    canvas_verb!(view, shown.id, :open, %{"ref" => ref})
  end

  defp canvas_verb!(view, frame_id, verb, args \\ %{}),
    do:
      render_hook(view, "frame_verb", %{
        "frame" => frame_id,
        "message" => Prima.TinctureWire.shell_message(verb, frame_id, with_call(verb, args))
      })

  # An open carries the call number its answer comes back under.
  defp with_call(:open, args),
    do: Map.put_new(args, "call", System.unique_integer([:positive, :monotonic]))

  defp with_call(_verb, args), do: args

  # `#shell`'s children in document order, each by its id, or by its tag
  # when it has none.
  defp shell_children(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#shell > *")
    |> Enum.map(fn child ->
      List.first(LazyHTML.attribute(child, "id")) || hd(LazyHTML.tag(child))
    end)
  end

  # Every ancestor of the element `selector` names in the shell's render,
  # nearest first.
  defp ancestors(view, selector) do
    [node] =
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.to_list()

    parents(LazyHTML.parent_node(node))
  end

  defp parents(node) do
    if Enum.empty?(node), do: [], else: [node | parents(LazyHTML.parent_node(node))]
  end

  defp label(node), do: List.first(LazyHTML.attribute(node, "id")) || hd(LazyHTML.tag(node))

  # The element's hook and event bindings, each as its element and attribute:
  # an event pushed from an element locks it until the reply.
  @bindings ~w(phx-hook phx-click phx-click-away phx-capture-click phx-blur phx-focus phx-change phx-submit
               phx-mounted phx-connected phx-disconnected phx-remove)

  defp bindings(node) do
    [attributes] = LazyHTML.attributes(node)

    for {name, _value} <- attributes,
        name in @bindings or
          String.starts_with?(name, ["phx-window-", "phx-key", "phx-viewport-"]),
        do: {label(node), name}
  end

  defp iframe(html, frame_id) do
    [tag] = Regex.run(~r/<iframe[^>]*id="#{frame_id}"[^>]*>/, html)
    tag
  end

  defp attribute(tag, name) do
    case Regex.run(~r/\s#{name}="([^"]*)"/, tag) do
      [_, value] -> value
      nil -> nil
    end
  end

  # The install media ships the canvas: a seed tree of the test's own,
  # restored when it ends.
  defp shipped_seed! do
    seed =
      Path.join(System.tmp_dir!(), "shell_canvas_seed_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(seed) end)
    File.mkdir_p!(Path.join(seed, "entries/local/t/canvas"))

    File.cp_r!(
      seed(),
      Path.join(seed, "entries/local/t/canvas/#{Path.basename(seed())}")
    )

    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
  end

  # The person's stored layout no longer holds its digest: every read of
  # it, `Compendium.layout/2`'s included, answers an error.
  defp break_layout!(ctx, user, athanor) do
    key = Arca.Layouts.key(user.user_id)

    {1, _} =
      Arca.Repo.update_all(
        from(d in Arca.Schemas.FencedDocument,
          where: d.athanor_id == ^ctx.athanor_id and d.key == ^key
        ),
        set: [digest: "sha256:" <> String.duplicate("0", 64)]
      )

    assert {:error, _} = Compendium.layout(person(user, athanor), "desk")
  end

  # The digest the person's stored layout holds, and that digest put back
  # after `break_layout!/3`: reads answer again.
  defp layout_digest(ctx, user) do
    key = Arca.Layouts.key(user.user_id)

    Arca.Repo.one(
      from(d in Arca.Schemas.FencedDocument,
        where: d.athanor_id == ^ctx.athanor_id and d.key == ^key,
        select: d.digest
      )
    )
  end

  defp mend_layout!(ctx, user, athanor, digest) do
    key = Arca.Layouts.key(user.user_id)

    {1, _} =
      Arca.Repo.update_all(
        from(d in Arca.Schemas.FencedDocument,
          where: d.athanor_id == ^ctx.athanor_id and d.key == ^key
        ),
        set: [digest: digest]
      )

    assert {:ok, _} = Compendium.layout(person(user, athanor), "desk")
  end

  # The layout published, as the bus tells this shell.
  defp published!(view, ctx, user),
    do: send(view.pid, Cyfr.Bus.LayoutPublished.new(Sanctum.Context.actor(ctx), user.user_id, 9))

  defp layout_notes(view),
    do: length(Regex.scan(~r/data-canvas-layout="unavailable"/, render(view)))

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none.
  defp claimant! do
    instance = Arca.Test.SuiteBoot.instance()
    # What the opening cached is put back when the test ends, registered
    # before the switch and the take change it (`Cyfr.Test.Lease`).
    :ok = Cyfr.Test.Lease.keep!(instance)
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    node = "node-shell-canvas-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    slot
  end

  # A successor takes the slot over; this member still believes it holds it.
  defp take_over!(slot) do
    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1]
      )

    assert Arca.ControlPlane.held?(Arca.Test.SuiteBoot.instance())
  end

  # Two threads on two canvases with working versions: the daily thread
  # on markets, `postures` its apps, and one workspace thread on
  # notes-canvas, the layout's canvas for workspace threads. Answers the
  # workspace thread's id.
  defp two_canvases!(ctx, user, athanor, postures \\ %{}) do
    canvas!(ctx, "markets")
    canvas!(ctx, "notes-canvas")
    versions!(ctx, "markets", %{working: "1.0.0"})
    versions!(ctx, "notes-canvas", %{working: "1.0.0"})

    layout!(user, athanor, "t:local.markets",
      workspace: "t:local.notes-canvas",
      postures: postures
    )

    thread!(ctx, "Work")
  end

  # A shell whose daily canvas runs 1.0.1, 1.0.0 kept, and is hidden by
  # `hidden_by`: a switch to the workspace thread, or a full frame its own
  # open put over it, which freezes it while its thread stays shown.
  defp hidden_canvas!(conn, ctx, user, athanor, hidden_by) do
    tincture!(ctx, "app-dash")
    full = %{"desk" => posture([app("t:local.app-dash", "full", 0, true)])}
    work = two_canvases!(ctx, user, athanor, if(hidden_by == :full_frame, do: full, else: %{}))
    canvas!(ctx, "markets", "1.0.1")
    versions!(ctx, "markets", %{working: "1.0.1", kept: "1.0.0"})

    view = shell!(conn)
    assert %{reference: %{version: "1.0.1"}, state: :live} = main = canvas(view)

    case hidden_by do
      :switch -> render_hook(view, "switch_canvas", %{"canvas" => work})
      :full_frame -> canvas_verb!(view, main.id, :open, %{"ref" => "t:local.app-dash"})
    end

    assert %{state: :frozen, visible: false} = canvas(view)
    view
  end

  # The hidden daily canvas shown again as `hidden_canvas!/5` hid it.
  defp show_again!(view, :switch), do: render_hook(view, "switch_canvas", %{"canvas" => "daily"})
  defp show_again!(view, :full_frame), do: render_click(view, "close_active_tincture", %{})

  # A shell whose daily canvas opened hidden: a full frame its own open
  # put over it is shown when the layout gives the daily thread another
  # tincture, whose frame opens frozen under that full frame. Closing the
  # full frame shows it. Answers the view and the workspace thread's id.
  defp opened_hidden!(conn, ctx, user, athanor) do
    tincture!(ctx, "app-dash")
    full = %{"desk" => posture([app("t:local.app-dash", "full", 0, true)])}
    work = two_canvases!(ctx, user, athanor, full)
    view = shell!(conn)
    first = canvas(view)
    canvas_verb!(view, first.id, :open, %{"ref" => "t:local.app-dash"})
    assert %{state: :frozen} = canvas(view)

    layout!(user, athanor, "t:local.notes-canvas", workspace: "t:local.markets", postures: full)

    settle!(view, fn -> match?(%{reference: %{name: "notes-canvas"}}, canvas(view)) end)
    assert %{state: :frozen, visible: false} = opened = canvas(view)
    refute opened.id == first.id
    assert row(opened.id).state == "suspended"
    {view, work}
  end

  # The period a shown canvas has to send ready: ten seconds, as
  # `PrismWeb.ShellLive` documents it.
  @ready_ms 10_000

  # When the timer of a ready deadline the shell holds fires, in
  # monotonic milliseconds.
  defp fires_at(timer) do
    left = Process.read_timer(timer)
    assert is_integer(left)
    System.monotonic_time(:millisecond) + left
  end

  # Time passes beyond every ready deadline the shell holds: each is
  # delivered as its timer delivers it, its timer cancelled first so it
  # arrives once.
  defp deadlines_pass!(view) do
    for {frame_id, {timer, token}} <- assigns(view).canvas_deadlines do
      Process.cancel_timer(timer)
      send(view.pid, {:canvas_deadline, frame_id, token})
    end

    _ = render(view)
  end

  # ===========================================================================

  describe "the canvas" do
    test "the visible canvas is the daily thread's, opened as a canvas frame, and the picker is not drawn",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      digest = canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")
      view = shell!(conn)

      assert %{
               state: :live,
               visible: true,
               placement: :canvas,
               reference: %{name: "markets", version: "1.0.0"}
             } = main = canvas(view)

      assert canvas(view, work) == nil
      assert Frames.visible_canvas(frames(view)) == "daily"

      html = render(view)
      refute html =~ ~s(id="shell-picker")
      assert html =~ ~s(data-canvas-place="canvas")

      # The canvas's own page under an asset credential, its sandbox the
      # rules', and no allow attribute.
      tag = iframe(html, main.id)
      assert attribute(tag, "data-frame-kind") == "canvas"
      assert attribute(tag, "src") =~ ~r{^/_c/v1/[^/]+/#{main.id}$}
      assert "/_c/v1/" <> _ = attribute(tag, "src")
      assert attribute(tag, "src") == main.src

      assert attribute(tag, "sandbox") ==
               Enum.join(Compendium.tincture_canvas_sandbox_tokens(), " ")

      assert attribute(tag, "allow") == nil

      row = row(main.id)
      assert row.state == "active"
      assert row.purpose == "live"
      assert {row.name, row.version, row.version_digest} == {"markets", "1.0.0", digest}

      # Its handshake is the wire's canvas handshake, its bearer beside
      # its block and its thread, once.
      reply = handshake!(view, main.id)

      assert reply ==
               Prima.TinctureWire.canvas_handshake(
                 main.id,
                 reply["credential"],
                 "live",
                 [%{"name" => "runs.changes", "subject" => nil}],
                 %{
                   "prefs" => %{"document" => Prima.CanvasPrefs.empty(), "revision" => 0},
                   "appearance" => Prism.Appearance.block(%{}),
                   "person" => %{"name" => reply["canvas"]["person"]["name"]},
                   "thread" => %{"kind" => "daily", "id" => "daily", "title" => "Today"}
                 }
               )

      assert reply["canvas"]["data_path"] == Prima.TinctureWire.data_path(main.id)

      assert {:ok, %{frame_id: frame_id, mode: :live}} =
               Sanctum.TinctureAuth.verify_frame_credential(
                 Arca.Test.SuiteBoot.instance(),
                 reply["credential"],
                 entry: :loopback
               )

      assert frame_id == main.id
      refute render(view) =~ reply["credential"]

      # It is told what it may open: the listed tinctures that are not canvases.
      main_id = main.id
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: installed})

      assert installed == [
               %{ref: "t:local.app-dash", name: "app-dash", icon: nil, open: false}
             ]

      render_hook(view, "frame_handshake", %{"frame" => main.id})
      assert_reply(view, %{error: "no_credential"})
    end

    test "installed carries each tincture's emoji, or none, and whether it is open over the visible canvas",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      tincture!(ctx, "app-dash", %{"icon" => "🧭"})
      tincture!(ctx, "plain-dash", %{"icon" => String.duplicate("🧭", 17)})
      tincture!(ctx, "word-dash", %{"icon" => "palette"})

      layout!(user, athanor, "t:local.markets",
        postures: %{"desk" => posture([app("t:local.app-dash", "window")])}
      )

      view = shell!(conn)
      assert %{state: :live, id: main_id} = canvas(view)

      assert %{visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})

      _reply = handshake!(view, main_id)

      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: installed})

      assert installed == [
               %{ref: "t:local.app-dash", name: "app-dash", icon: "🧭", open: true},
               %{ref: "t:local.plain-dash", name: "plain-dash", icon: nil, open: false},
               %{ref: "t:local.word-dash", name: "word-dash", icon: nil, open: false}
             ]
    end

    test "the daily thread alone, its canvas nobody installed and nothing placed, opens and mints nothing: the picker is drawn",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      tincture!(ctx, "app-dash")
      layout!(user, athanor, "t:local.no-canvas")
      view = shell!(conn)

      assert opened(view) == []
      assert Frames.visible_canvas(frames(view)) == "daily"
      assert render(view) =~ ~s(id="shell-picker")
      assert rows() == []

      assert has_element?(
               view,
               ~s(#shell-picker [data-test="picker-missing-canvas"]),
               "no-canvas is not installed, so no canvas shows here."
             )
    end

    test "a canvas of another publisher that is not installed is named with its publisher in the picker",
         %{conn: conn, user: user, athanor: athanor} do
      layout!(user, athanor, "t:alice.no-canvas")
      view = shell!(conn)

      assert has_element?(
               view,
               ~s(#shell-picker [data-test="picker-missing-canvas"]),
               "no-canvas by alice is not installed, so no canvas shows here."
             )
    end

    test "a canvas nobody installed is not shown: the picker is drawn and its apps still open",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      tincture!(ctx, "clock")

      layout!(user, athanor, "t:local.no-canvas",
        postures: %{
          "desk" =>
            posture([
              app("t:local.app-dash", "window"),
              app("t:local.clock", "tile", 1)
            ])
        }
      )

      view = shell!(conn)

      assert canvas(view) == nil
      assert validation(view) == nil
      assert render(view) =~ ~s(id="shell-picker")

      assert %{state: :live, visible: true, placement: {:window, %{x: 1000, w: 3000}}} =
               Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})

      assert %{state: :live, visible: true, placement: {:tile, :right, 2500}} =
               Frames.get(frames(view), {:app, "daily", "t:local.clock"})
    end

    test "a new person sees the shipped canvas", %{conn: conn, ctx: ctx} do
      digest = shipped!(ctx)
      view = shell!(conn)

      # Its newest version is neither working, kept nor failed: it is
      # trialled first, hidden and inert, before anything opens live.
      assert canvas(view) == nil

      assert %{state: :live, visible: false, reference: %{name: "canvas"}} =
               trial = validation(view)

      assert row(trial.id).purpose == "validation"
      assert render(view) =~ ~r/data-canvas-place="validation"[^>]*inert/
      refute render(view) =~ ~s(id="shell-picker")

      %{"version" => version, "tincture" => %{"canvas" => %{"data" => data}}} = seed_manifest()
      reply = handshake!(view, trial.id)
      assert reply["canvas"]["mode"] == "validation"

      # The handshake names the streams the canvas block's data derives.
      assert reply["canvas"]["streams"] == Enum.map(data, &%{"name" => &1, "subject" => nil})

      canvas_verb!(view, trial.id, :ready)

      # The trial's credential was spent, the version activated, and the
      # working version opened live.
      assert validation(view) == nil
      assert row(trial.id).state == "revoked"
      assert %{working: ^version, kept: nil, failed: nil} = versions(ctx, "canvas")

      assert %{state: :live, visible: true, reference: %{name: "canvas", version: ^version}} =
               shipped = canvas(view)

      assert row(shipped.id).version_digest == digest

      # Validated once per new version, not per mount.
      GenServer.stop(view.pid, :normal)
      again = shell!(conn)
      assert validation(again) == nil
      assert %{state: :live, reference: %{version: ^version}} = canvas(again)
    end

    test "the canvas is frozen while a full frame covers it and live again once it closes",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")

      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.app-dash", "full", 0, true)])
      })

      view = shell!(conn)
      main = canvas(view)
      id = main.id

      canvas_verb!(view, id, :open, %{"ref" => "t:local.app-dash"})
      assert %{state: :frozen, visible: false} = canvas(view)
      assert row(id).state == "suspended"
      assert_push_event(view, "frame_state", %{frame: ^id, state: "frozen"})

      assert %{state: :live, visible: true, placement: :full} =
               Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})

      render_click(view, "close_active_tincture", %{})
      assert %{id: ^id, state: :live, visible: true} = canvas(view)
      assert row(id).state == "active"
    end

    test "a shown full frame takes the canvas under it out of reach, and only that: the top bar stays",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")

      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.app-dash", "full", 0, true)])
      })

      view = shell!(conn)

      refute has_element?(view, ~s([data-canvas-place="canvas"][inert]))

      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.app-dash"})

      # Every canvas layer under the full frame.
      assert has_element?(view, ~s([data-canvas-place="canvas"][inert]))

      # The full frame and its capsule, the shell's own Devices control, the
      # system layer and the shelf's right end, the gear and the one nested
      # panel, stay reachable. The top bar is the page's, outside the
      # desktop.
      refute has_element?(view, ~s([data-canvas-place="full"][inert]))
      refute has_element?(view, ~s([inert] button[phx-click="close_active_tincture"]))

      for reachable <-
            ~w(#shell-devices #system-layer-desktop #shelf-end #shelf-gear #aqua-panel) do
        assert has_element?(view, reachable), reachable
        refute has_element?(view, "[inert] #{reachable}"), reachable
        refute has_element?(view, "#{reachable}[inert]"), reachable
      end

      refute has_element?(view, "#chat-overlay")

      render_click(view, "close_active_tincture", %{})
      refute has_element?(view, ~s([data-canvas-place="canvas"][inert]))
    end

    # Where it stands, from the top bar's bottom edge to the shelf's top
    # edge, is the canvas proof's to measure (`app_over_canvas`).
    test "a full app opens in the full place, its capsule inside",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")

      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.app-dash", "full", 0, true)])
      })

      view = shell!(conn)
      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.app-dash"})
      html = render(view)

      assert html =~ ~r/data-canvas-place="full".*role="toolbar" aria-label="Tincture controls"/s
      assert html =~ ~s(aria-label="Close tincture")
      # The tincture is named app-dash: a label may hold exactly that name,
      # and no other app word.
      says_app? = fn text ->
        ~r/aria-label="([^"]*)"/
        |> Regex.scan(text, capture: :all_but_first)
        |> List.flatten()
        |> Enum.any?(
          &(&1
            |> String.replace(~r/\bapp-dash\b/, "")
            |> String.match?(~r/\b[Aa]pps?\b/))
        )
      end

      for label <- ["Apps-dash", "Apps", "Close app", "app-other"],
          do: assert(says_app?.(~s(aria-label="#{label}")), label)

      refute says_app?.(~s(aria-label="app-dash"))
      refute says_app?.(html)
    end

    test "a layout published by another session of the same person is read again here; another person's is not",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{name: "markets"}} = canvas(view)

      # Another person arranges their own layout, in their own athanor.
      other = test_user()
      theirs = Sanctum.Test.People.athanor!(other.user_id)
      layout!(other, theirs, "t:local.notes-canvas")
      _ = render(view)
      assert %{reference: %{name: "markets"}} = canvas(view)

      # A payload naming someone else never moves this shell, however it arrives.
      send(view.pid, Cyfr.Bus.LayoutPublished.new(Sanctum.Context.actor(ctx), other.user_id, 9))
      _ = render(view)
      assert %{reference: %{name: "markets"}} = canvas(view)

      # The same person, from another session.
      old = canvas(view).id
      layout!(user, athanor, "t:local.notes-canvas")
      settle!(view, fn -> match?(%{reference: %{name: "notes-canvas"}}, canvas(view)) end)

      assert %{reference: %{name: "notes-canvas"}, state: :live} = canvas(view)
      assert row(old).state == "revoked"
    end

    test "a version written while the shell is open is validated before its canvas opens",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live, reference: %{version: "1.0.0"}} = main = canvas(view)

      # A newer version installed after the shell listed its tinctures, and
      # a fresh thread on the same tincture shown.
      canvas!(ctx, "markets", "1.0.1")
      fresh = thread!(ctx, "Fresh")
      render_hook(view, "switch_canvas", %{"canvas" => fresh})
      assert Frames.visible_canvas(frames(view)) == fresh

      assert %{state: :live, visible: false, reference: %{name: "markets", version: "1.0.1"}} =
               trial = validation(view, fresh)

      assert canvas(view, fresh) == nil
      assert %{purpose: "validation", version: "1.0.1"} = row(trial.id)
      assert row(main.id).state == "suspended"
      assert %{working: "1.0.0"} = versions(ctx, "markets")
    end

    test "a version written during a validation is validated once that validation ends, before the working version opens",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live, reference: %{version: "1.1.0"}} = first = validation(view)

      # 1.2.0 is written while 1.1.0 is trialled; 1.1.0's ready activates it.
      canvas!(ctx, "markets", "1.2.0")
      canvas_verb!(view, first.id, :ready)

      assert row(first.id).state == "revoked"
      assert %{working: "1.1.0"} = versions(ctx, "markets")
      assert canvas(view) == nil

      assert %{state: :live, visible: false, reference: %{version: "1.2.0"}} =
               newer = validation(view)

      assert %{purpose: "validation", version: "1.2.0"} = row(newer.id)

      # 1.2.0's ready activates it, and with nothing newer the working
      # version opens: no third trial.
      canvas_verb!(view, newer.id, :ready)

      assert validation(view) == nil
      assert %{working: "1.2.0", kept: "1.1.0"} = versions(ctx, "markets")
      assert %{state: :live, visible: true, reference: %{version: "1.2.0"}} = canvas(view)
      assert assigns(view).fallbacks == %{}
    end

    test "a validation that ends with no newer version written opens the working version and starts no trial",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live, reference: %{version: "1.1.0"}} = first = validation(view)

      canvas_verb!(view, first.id, :ready)

      assert validation(view) == nil
      assert [%{purpose: "validation"}] = rows() |> Enum.filter(&(&1.purpose == "validation"))
      assert %{working: "1.1.0"} = versions(ctx, "markets")
      assert %{state: :live, visible: true, reference: %{version: "1.1.0"}} = canvas(view)
    end

    test "a validation that records nothing, with no newer version written, opens the working version and trials nothing again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = first = validation(view)

      # 1.1.0's credential is gone before its ready: the activation records
      # nothing, and 1.1.0, the version just tried, is still the newest.
      revoke!(first.id)
      canvas_verb!(view, first.id, :ready)

      assert validation(view) == nil
      assert Enum.count(rows(), &(&1.purpose == "validation")) == 1
      assert %{working: "1.0.0", failed: nil} = versions(ctx, "markets")
      assert %{state: :live, reference: %{version: "1.0.0"}} = canvas(view)
    end

    test "while a version is tried its place says so; one that does not start is said not to, beside the version shown",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = trial = validation(view)
      assert has_element?(view, ~s([data-canvas-trial="1.1.0"]), "Trying markets 1.1.0…")

      canvas_verb!(view, trial.id, :failed, %{"stage" => "load"})

      assert %{state: :live, reference: %{version: "1.0.0"}} = canvas(view)
      refute has_element?(view, "[data-canvas-trial]")
      assert render(view) =~ "markets 1.1.0 did not start; showing markets 1.0.0"
    end

    test "a trial that does not start, with the working version refused for its grant, says the trial did not start and what is asked, never that the working version shows",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = trial = validation(view)

      # The grant is taken back while the trial runs: the working version
      # is refused for it as it opens.
      owner_head!(ctx, :needs_consent)
      canvas_verb!(view, trial.id, :failed, %{"stage" => "load"})

      assert %{state: :refused, refusal: :ungranted, reference: %{version: "1.0.0"}} =
               canvas(view)

      assert render(view) =~ ~s(data-kind="grant")
      html = render(view)

      assert html =~
               "markets 1.1.0 did not start. markets 1.0.0 asks for what you have not granted it yet."

      refute html =~ "did not start; showing"
    end

    test "a trial that does not start with no working version falls back: its words name the trial alone, and the line says what shows",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      shipped = seeded!(ctx)
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = trial = validation(view)

      canvas_verb!(view, trial.id, :failed, %{"stage" => "load"})

      assert %{reason: :not_validated} = fallback(view)
      assert %{reference: %{name: "canvas", version: ^shipped}, state: :live} = canvas(view)

      html = render(view)
      assert html =~ "markets 1.1.0 did not start."
      refute html =~ "did not start; showing"
      refute html =~ "canvas 1.1.0"

      assert notice_text(view) =~ "new version could not be used. Showing the standard one."
    end

    test "a newer version whose trial records nothing is not trialled again when it stays the newest",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = first = validation(view)

      canvas!(ctx, "markets", "1.2.0")
      canvas_verb!(view, first.id, :ready)
      assert %{reference: %{version: "1.2.0"}} = newer = validation(view)

      # 1.2.0's credential is gone before its ready: the activation is
      # refused and records nothing, and 1.2.0 is still the newest.
      revoke!(newer.id)
      canvas_verb!(view, newer.id, :ready)

      assert validation(view) == nil
      assert %{working: "1.1.0", kept: "1.0.0", failed: nil} = versions(ctx, "markets")
      assert %{state: :live, reference: %{version: "1.1.0"}} = canvas(view)
    end

    for meanwhile <- ["activated", "recorded as failed"] do
      @tag meanwhile: meanwhile
      test "a newer version another glass #{meanwhile} during a validation is not trialled at its end",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, meanwhile: meanwhile} do
        canvas!(ctx, "markets", "1.0.0")
        versions!(ctx, "markets", %{working: "1.0.0"})
        canvas!(ctx, "markets", "1.1.0")
        layout!(user, athanor, "t:local.markets")
        view = shell!(conn)
        assert %{reference: %{version: "1.1.0"}} = first = validation(view)

        # 1.2.0 is written, and another glass decides it before 1.1.0's
        # ready: activated, so 1.1.0's ready is a late report (conflict); or
        # recorded as failed, with 1.1.0's credential gone so its ready
        # records nothing over that failure.
        canvas!(ctx, "markets", "1.2.0")

        {working, document} =
          case meanwhile do
            "activated" ->
              {"1.2.0", %{working: "1.2.0", kept: "1.0.0"}}

            "recorded as failed" ->
              # A ready would clear `failed`, so 1.1.0's must record nothing.
              revoke!(first.id)
              failure = %{version: "1.2.0", outcome: "died", at: "2026-10-12T00:00:00Z"}
              {"1.0.0", %{working: "1.0.0", failed: failure}}
          end

        versions!(ctx, "markets", document)
        canvas_verb!(view, first.id, :ready)

        assert row(first.id).state == "revoked"
        assert validation(view) == nil
        assert Enum.count(rows(), &(&1.purpose == "validation")) == 1
        assert %{state: :live, reference: %{version: ^working}} = canvas(view)
        assert versions(ctx, "markets") == Map.merge(Arca.CanvasVersions.empty(), document)
      end
    end

    test "a version trialled at a validation's end is trialled from there once, however the newest version moves",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{reference: %{version: "1.1.0"}} = first = validation(view)

      # Every trial here records nothing: its credential is gone before
      # its ready, or its version is.
      canvas!(ctx, "markets", "1.2.0")
      revoke!(first.id)
      canvas_verb!(view, first.id, :ready)
      assert %{reference: %{version: "1.2.0"}} = second = validation(view)

      unlay_version!(ctx, "markets", "1.2.0")
      canvas_verb!(view, second.id, :ready)
      assert %{reference: %{version: "1.1.0"}} = third = validation(view)

      # 1.2.0 is the newest again, and was trialled from here already.
      canvas!(ctx, "markets", "1.2.0")
      revoke!(third.id)
      canvas_verb!(view, third.id, :ready)

      assert validation(view) == nil
      assert %{working: "1.0.0", failed: nil} = versions(ctx, "markets")
      assert %{state: :live, reference: %{version: "1.0.0"}} = canvas(view)
    end

    test "a canvas installed while the shell is open is decided, never taken for uninstalled",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = canvas(view)

      # Installed after the shell listed its tinctures, then run by a new
      # thread of the list, which is shown.
      canvas!(ctx, "notes-canvas")
      work = thread!(ctx, "Work", canvas: "t:local.notes-canvas")
      listed!(view, ctx, work)
      settle!(view, fn -> Enum.any?(assigns(view).arrangement || [], &(&1.id == work)) end)
      render_hook(view, "switch_canvas", %{"canvas" => work})

      assert %{
               state: :live,
               visible: false,
               reference: %{name: "notes-canvas", version: "1.0.0"}
             } = validation(view, work)

      assert assigns(view).showing == :canvas
      refute render(view) =~ ~s(id="shell-picker")
    end

    test "nothing whose presence varies comes before the canvas layer",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})

      layout!(user, athanor, "t:local.markets")
      ghost = thread!(ctx, "Ghost", canvas: "t:local.no-canvas")

      view = shell!(conn)
      refute has_element?(view, "#shell-picker")
      without = shell_children(view)
      assert ["canvas" | _] = without

      # The picker drawn over the held frames, for a canvas whose tincture
      # nobody installed: the last child, every other child as it was.
      render_hook(view, "switch_canvas", %{"canvas" => ghost})
      assert %{state: :frozen} = canvas(view)
      assert has_element?(view, "#shell-picker")
      drawn = shell_children(view)
      assert ["canvas" | _] = drawn
      assert List.last(drawn) == "shell-picker"
      assert List.delete(drawn, "shell-picker") == without

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      refute has_element?(view, "#shell-picker")
      assert shell_children(view) == without
    end

    test "a tincture installed while the shell is open as anything but a canvas, then named as a canvas, falls back not_ready",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = canvas(view)

      # Installed after the shell listed its tinctures, not as a canvas, then
      # named as a canvas by a new thread of the list, which is shown.
      tincture!(ctx, "plain-dash")
      work = thread!(ctx, "Work", canvas: "t:local.plain-dash")
      listed!(view, ctx, work)
      settle!(view, fn -> Enum.any?(assigns(view).arrangement || [], &(&1.id == work)) end)
      render_hook(view, "switch_canvas", %{"canvas" => work})

      assert %{^work => %{fallback: %{reason: :not_ready}}} = assigns(view).fallbacks
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "the same tincture installed before the shell mounted falls back not_ready on the same switch",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      tincture!(ctx, "plain-dash")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = canvas(view)

      work = thread!(ctx, "Work", canvas: "t:local.plain-dash")
      listed!(view, ctx, work)
      settle!(view, fn -> Enum.any?(assigns(view).arrangement || [], &(&1.id == work)) end)
      render_hook(view, "switch_canvas", %{"canvas" => work})

      assert %{^work => %{fallback: %{reason: :not_ready}}} = assigns(view).fallbacks
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "a tincture listed at mount and removed since, then named as a canvas, draws the picker and does not fall back",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      tincture!(ctx, "plain-dash")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = canvas(view)
      assert Enum.any?(assigns(view).tinctures, &(&1.name == "plain-dash"))

      # Removed after the shell listed its tinctures, then named as a canvas
      # by a new thread of the list, which is shown.
      unlay!(ctx, "plain-dash")
      work = thread!(ctx, "Work", canvas: "t:local.plain-dash")
      listed!(view, ctx, work)
      settle!(view, fn -> Enum.any?(assigns(view).arrangement || [], &(&1.id == work)) end)
      render_hook(view, "switch_canvas", %{"canvas" => work})

      assert assigns(view).fallbacks == %{}
      assert assigns(view).showing == :none
      assert render(view) =~ ~s(id="shell-picker")
    end

    test "a listing a decision reads is pushed to every held canvas frame",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      tincture!(ctx, "app-dash")

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")

      view = shell!(conn)
      assert %{state: :live, id: main_id} = canvas(view)
      _reply = handshake!(view, main_id)

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}]
      })

      # Installed after the shell listed its tinctures: the switch's decision
      # reads the listing again, and every held canvas frame is told.
      tincture!(ctx, "plain-dash")
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :live} = canvas(view, work)
      assert %{state: :frozen} = canvas(view, "daily")
      assert Enum.sort(Enum.map(assigns(view).tinctures, & &1.name)) == ["app-dash", "plain-dash"]

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}, %{name: "plain-dash"}]
      })
    end

    test "a refreshed listing is pushed to every held canvas frame",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      tincture!(ctx, "app-dash")

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      thread!(ctx, "Work")

      view = shell!(conn)
      assert %{state: :live, id: main_id} = canvas(view)
      _reply = handshake!(view, main_id)

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}]
      })

      tincture!(ctx, "plain-dash")
      send(view.pid, :tinctures_refreshed)
      _ = render(view)
      assert Enum.sort(Enum.map(assigns(view).tinctures, & &1.name)) == ["app-dash", "plain-dash"]

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}, %{name: "plain-dash"}]
      })
    end

    test "a decision whose read changes nothing pushes no installed",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      tincture!(ctx, "app-dash")

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")

      view = shell!(conn)
      assert %{state: :live, id: main_id} = canvas(view)
      _reply = handshake!(view, main_id)

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}]
      })

      # Nothing installed or removed since: the switch's decision reads the
      # same listing, and no frame is pushed `installed`.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :live} = canvas(view, work)
      assert %{state: :frozen} = canvas(view, "daily")
      refute_push_event(view, "canvas_installed", %{frame: _})
    end

    test "a tincture removed since the last read is pushed out at a decision",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      tincture!(ctx, "app-dash")
      tincture!(ctx, "plain-dash")

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")

      view = shell!(conn)
      assert %{state: :live, id: main_id} = canvas(view)
      _reply = handshake!(view, main_id)

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}, %{name: "plain-dash"}]
      })

      unlay!(ctx, "plain-dash")
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :live} = canvas(view, work)
      assert %{state: :frozen} = canvas(view, "daily")
      assert Enum.map(assigns(view).tinctures, & &1.name) == ["app-dash"]

      assert_push_event(view, "canvas_installed", %{
        frame: ^main_id,
        tinctures: [%{name: "app-dash"}]
      })
    end

    test "no ancestor of the frames container carries a hook or an event binding",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = canvas(view)

      ancestors = ancestors(view, "#canvas-frames")
      labels = Enum.map(ancestors, &label/1)

      # The walk reaches the canvas layer and the shell, the desktop's own
      # root: the desktop is no page's, so no page's element stands around it.
      assert Enum.take(labels, 2) == ["canvas", "shell"]
      refute "page-content" in labels or "main" in labels

      assert Enum.flat_map(ancestors, &bindings/1) == []
    end
  end

  describe "switching" do
    test "back to a held canvas whose newer version was written meanwhile validates that version",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      assert %{reference: %{version: "1.0.0"}, state: :live} = held = canvas(view)

      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      # A new version written while the canvas is hidden, as `canvas.write`
      # writes one: installed, its versions document unchanged.
      canvas!(ctx, "markets", "1.0.1")

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      assert %{reference: %{version: "1.0.1"}} = validation(view)
      assert canvas(view) == nil
      assert row(held.id).state == "revoked"
    end

    test "back to a held canvas whose versions are unchanged thaws the same frame",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      held = canvas(view)

      render_hook(view, "switch_canvas", %{"canvas" => work})
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      held_id = held.id
      assert %{id: ^held_id, state: :live, visible: true} = canvas(view)
      assert validation(view) == nil
    end

    test "freezes the canvas it leaves whatever it declares, and its apps, and shows the next; nothing wraps",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")

      work =
        two_canvases!(ctx, user, athanor, %{
          "desk" => posture([app("t:local.app-dash", "window")])
        })

      view = shell!(conn)
      main = canvas(view)
      column = Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})
      assert %{state: :live, visible: true} = column

      assert render(view) =~ ~s(id="canvas-shelf")

      # The chord at the daily thread, the first: no wrap.
      render_hook(view, "switch_canvas", %{"direction" => "previous"})
      assert Frames.visible_canvas(frames(view)) == "daily"

      render_hook(view, "switch_canvas", %{"direction" => "next"})

      assert Frames.visible_canvas(frames(view)) == work
      assert %{state: :live, visible: true} = shown = canvas(view, work)
      assert row(shown.id).state == "active"
      assert %{state: :frozen, visible: false} = canvas(view)
      assert row(main.id).state == "suspended"
      main_id = main.id
      assert_push_event(view, "frame_state", %{frame: ^main_id, state: "frozen"})

      assert %{state: :frozen, visible: false} =
               Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})

      # At the last thread, next goes nowhere.
      render_hook(view, "switch_canvas", %{"direction" => "next"})
      assert Frames.visible_canvas(frames(view)) == work

      # Back by the chord: the canvas left is held, frozen, and thaws.
      render_hook(view, "switch_canvas", %{"direction" => "previous"})
      assert %{id: ^main_id, state: :live, visible: true} = canvas(view)
      assert row(main.id).state == "active"
      assert %{state: :frozen} = canvas(view, work)

      # A thread the person does not have, or no thread at all, is no switch.
      render_hook(view, "switch_canvas", %{"canvas" => "elsewhere"})
      render_hook(view, "switch_canvas", %{"direction" => "sideways"})
      assert Frames.visible_canvas(frames(view)) == "daily"
    end

    test "a hidden canvas reads and acts on nothing; shown again, it reads its streams once more, once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      bearer = handshake!(view, main.id)["credential"]
      topic = Cyfr.Bus.executions(Sanctum.Context.actor(ctx))

      # The subscriptions a stream's forwarder holds on the runs' topic;
      # other parts of the shell hold their own there.
      held_by = fn pid ->
        for {^pid, _value} <- Registry.lookup(Cyfr.PubSub, topic), do: pid
      end

      forwarder = fn socket, sub -> Cyfr.Test.FrameSocket.state(socket).subs[sub].forwarder end

      socket = canvas_socket(main.id)
      assert %{"type" => "subscribed"} = canvas_stream(socket, 1, bearer, "runs.changes")
      first = forwarder.(socket, 1)
      assert [_one] = held_by.(first)

      # Hidden: the switch returns once the canvas is frozen and its
      # credential suspended, which ends its open subscription with a
      # refusal.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :frozen, visible: false} = canvas(view)
      assert row(main.id).state == "suspended"
      assert {:error, :suspended} = verify(bearer)

      assert %{"error" => %{"class" => "forbidden"}} = canvas_stream_ended(socket, 1)
      wait_until(fn -> held_by.(first) == [] end, 5_000)

      # A later read is refused, and its open and ask are dropped.
      assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} =
               canvas_stream(socket, 2, bearer, "runs.changes")

      before = dropped(view)
      canvas_verb!(view, main.id, :open, %{"ref" => "t:local.app-dash"})

      canvas_verb!(view, main.id, :ask, %{"widget" => "runs"})

      assert dropped(view) == before + 2
      refute Enum.any?(opened(view), &match?(%{key: {:app, _, "t:local.app-dash"}}, &1))

      # Shown again, its credential resumes and a new open reads again,
      # holding one subscription.
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert row(main.id).state == "active"
      assert {:ok, _} = verify(bearer)

      assert %{"type" => "subscribed"} = canvas_stream(socket, 3, bearer, "runs.changes")
      assert [3] = Map.keys(Cyfr.Test.FrameSocket.state(socket).subs)
      assert [_one] = held_by.(forwarder.(socket, 3))

      # The connection reads the store at each revalidation, on the test's
      # one shared connection, and one stopped inside a read takes that
      # connection with it. So the view stops first, while the test still
      # owns the sandbox, and its end revokes the canvas's credential, which
      # ends the subscription with a refusal: the connection then holds
      # nothing and reads nothing when it is stopped.
      GenServer.stop(view.pid, :normal)
      assert %{"error" => %{}} = canvas_stream_ended(socket, 3)
    end

    test "a canvas shown again before its deadline is resumed under a new bearer; while it stays shown, its bearer and deadline stand",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      main_id = main.id
      old = handshake!(view, main_id)["credential"]
      %{deadline: first} = row(main_id)

      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert row(main_id).state == "suspended"
      _ = frame_pushes(view, main_id)
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      assert [{"frame_bearer", %{credential: new}}, {"frame_state", %{state: "live"}}] =
               frame_pushes(view, main_id)

      refute new == old
      assert %{id: ^main_id, state: :live, deadline: resumed} = canvas(view)
      assert DateTime.compare(resumed, first) == :gt
      assert %{state: "active", deadline: ^resumed} = row(main_id)
      assert {:ok, %{frame_id: ^main_id, deadline: ^resumed}} = verify(new)
      # The bearer it replaced keeps only its own deadline.
      assert {:ok, %{frame_id: ^main_id, deadline: ^first}} = verify(old)

      # Shown and left shown, nothing moves its credential.
      _ = frame_pushes(view, main_id)
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert %{state: :live, deadline: ^resumed} = canvas(view)
      assert %{state: "active", deadline: ^resumed} = row(main_id)
      assert frame_pushes(view, main_id) == []
    end

    test "a canvas shown again after its deadline passed is resumed under a new bearer and reads its streams again, recorded as before",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      deadline_setting!(2)
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      main_id = main.id
      old = handshake!(view, main_id)["credential"]
      socket = canvas_socket(main_id)
      assert %{"type" => "subscribed"} = canvas_stream(socket, 1, old, "runs.changes")

      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert row(main_id).state == "suspended"
      assert %{"error" => %{"class" => "forbidden"}} = canvas_stream_ended(socket, 1)

      wait_until(
        fn -> past?(row(main_id).deadline) and verify(old) == {:error, :expired_credential} end,
        5_000,
        "the hidden canvas's deadline to pass"
      )

      deadline_setting!(900)
      _ = frame_pushes(view, main_id)
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      # The new bearer reaches the frame ahead of the signal that makes it
      # live.
      assert [{"frame_bearer", %{credential: new}}, {"frame_state", %{state: "live"}}] =
               frame_pushes(view, main_id)

      assert %{id: ^main_id, state: :live, deadline: deadline} = canvas(view)
      assert DateTime.diff(deadline, DateTime.utc_now()) in 890..900
      assert %{state: "active", deadline: ^deadline} = row(main_id)
      assert {:ok, %{frame_id: ^main_id, deadline: ^deadline}} = verify(new)
      assert {:error, :expired_credential} = verify(old)
      refute render(view) =~ "Sign in again"

      # The lapsed bearer opens nothing; the new one reads the stream again.
      assert %{"type" => "ended", "error" => %{"class" => "unauthenticated"}} =
               canvas_stream(socket, 2, old, "runs.changes")

      assert %{"type" => "subscribed"} = canvas_stream(socket, 3, new, "runs.changes")

      # Each open is the gate's decision, the second recorded as the first.
      assert [first, again] =
               Arca.Repo.all(
                 from(d in Arca.Schemas.DecisionLog,
                   where:
                     d.athanor_id == ^ctx.athanor_id and d.tool == "stream:runs.changes" and
                       d.admission == "admitted",
                   order_by: d.inserted_at
                 )
               )

      fields = [:user_id, :athanor_id, :plane, :tool, :action, :admission, :refusal_class]
      assert Map.take(again, fields) == Map.take(first, fields)
      assert first.user_id == user.user_id

      GenServer.stop(view.pid, :normal)
      assert %{"error" => %{}} = canvas_stream_ended(socket, 3)
    end

    test "a canvas hidden past its deadline whose session has ended is never resumed: the shell asks for a sign-in and revokes it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      deadline_setting!(2)
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main_id = canvas(view).id
      old = handshake!(view, main_id)["credential"]

      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert row(main_id).state == "suspended"

      wait_until(
        fn -> past?(row(main_id).deadline) end,
        5_000,
        "the hidden canvas's deadline to pass"
      )

      deadline_setting!(900)
      _ = frame_pushes(view, main_id)
      %{deadline: deadline} = row(main_id)
      Process.flag(:trap_exit, true)
      end_sessions!(user)

      assert_redirect(view, "/login", 5_000)
      wait_until(fn -> row(main_id).state == "revoked" end, 5_000, "the canvas's revocation")
      assert %{deadline: ^deadline} = row(main_id)
      assert {:error, _refused} = verify(old)
      refute_push_event(view, "frame_bearer", %{frame: ^main_id})
    end

    test "a canvas hidden past its deadline whose grant moved is resumed, and its streams are refused as for any frame whose grant moved",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      deadline_setting!(2)
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main_id = canvas(view).id
      handshake!(view, main_id)
      socket = canvas_socket(main_id)

      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert row(main_id).state == "suspended"

      wait_until(
        fn -> past?(row(main_id).deadline) end,
        5_000,
        "the hidden canvas's deadline to pass"
      )

      deadline_setting!(900)
      Sanctum.Test.ConsentFixtures.grant_tincture!(ctx, "t:local.markets", 2)
      _ = frame_pushes(view, main_id)
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      assert [{"frame_bearer", %{credential: new}}, {"frame_state", %{state: "live"}}] =
               frame_pushes(view, main_id)

      assert %{"type" => "ended", "error" => %{"class" => "forbidden", "message" => message}} =
               canvas_stream(socket, 1, new, "runs.changes")

      assert message =~ "changed since its frame opened"
    end

    test "a shown canvas's credential is renewed before its deadline and its new bearer pushed for its wire; hidden, it is renewed no more",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      main_id = main.id
      old = handshake!(view, main_id)["credential"]
      %{deadline: deadline} = row(main_id)

      assert %{^main_id => {timer, token}} = assigns(view).renewals
      Process.cancel_timer(timer)
      send(view.pid, {:frame_renewal, main_id, deadline, token})
      _ = render(view)

      assert_push_event(view, "frame_bearer", %{frame: ^main_id, credential: new})
      refute new == old
      assert {:ok, %{frame_id: ^main_id, deadline: renewed}} = verify(new)
      assert DateTime.compare(renewed, deadline) == :gt
      assert %{state: "active", deadline: ^renewed} = row(main_id)
      assert %{state: :live, deadline: ^renewed, bearer: nil} = canvas(view)

      # The bearer it replaced keeps its own deadline.
      assert {:ok, %{frame_id: ^main_id, deadline: ^deadline}} = verify(old)

      # Armed again for the new deadline while shown; hidden, it is not.
      assert %{^main_id => {_next, next_token}} = assigns(view).renewals
      refute next_token == token
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert row(main_id).state == "suspended"
      refute Map.has_key?(assigns(view).renewals, main_id)
    end

    test "a switch during validation tears the trial down and activates nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")

      view = shell!(conn)
      trial = validation(view)
      assert %{state: :live} = trial

      render_hook(view, "switch_canvas", %{"canvas" => work})

      assert validation(view) == nil
      assert row(trial.id).state == "revoked"
      assert %{working: nil, failed: nil} = versions(ctx, "markets")

      # Its ready, or its deadline, arriving now changes nothing.
      canvas_verb!(view, trial.id, :ready)

      send(view.pid, {:validation_deadline, trial.id})
      _ = render(view)
      assert %{working: nil, failed: nil} = versions(ctx, "markets")

      # Shown again, it is validated again.
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert %{state: :live} = again = validation(view)
      refute again.id == trial.id
    end

    test "a change during validation, the thread given another canvas or leaving the list, tears the trial down and activates nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      work = thread!(ctx, "Work")

      view = shell!(conn)
      daily_trial = validation(view)
      assert %{state: :live, reference: %{name: "markets"}} = daily_trial

      # The daily thread given another canvas: its trial goes, nothing
      # activated, and the canvas named opens as its versions say.
      layout!(user, athanor, "t:local.notes-canvas", workspace: "t:local.markets")
      settle!(view, fn -> match?(%{reference: %{name: "notes-canvas"}}, canvas(view)) end)

      assert validation(view) == nil
      assert row(daily_trial.id).state == "revoked"
      assert %{working: nil, kept: nil, failed: nil} = versions(ctx, "markets")

      render_hook(view, "switch_canvas", %{"canvas" => work})
      trial = validation(view, work)
      assert %{state: :live, reference: %{name: "markets"}} = trial

      # Given another canvas, the thread opens it as that tincture's versions say.
      layout!(user, athanor, "t:local.notes-canvas")

      settle!(view, fn ->
        match?(%{reference: %{name: "notes-canvas"}}, canvas(view, work))
      end)

      assert validation(view, work) == nil
      assert row(trial.id).state == "revoked"
      assert %{working: nil, kept: nil, failed: nil} = versions(ctx, "markets")

      # Given back, it is trialled anew; leaving the list, its trial goes
      # the same way.
      layout!(user, athanor, "t:local.notes-canvas", workspace: "t:local.markets")
      settle!(view, fn -> match?(%{state: :live}, validation(view, work)) end)
      again = validation(view, work)
      refute again.id == trial.id

      archive!(view, ctx, work)
      settle!(view, fn -> Frames.visible_canvas(frames(view)) == "daily" end)

      assert validation(view, work) == nil
      assert row(again.id).state == "revoked"
      assert %{state: :live, reference: %{name: "notes-canvas"}} = canvas(view)
      assert %{working: nil, kept: nil, failed: nil} = versions(ctx, "markets")
    end
  end

  describe "a validation's grant prompt" do
    # A canvas tincture's owner profile, markets' unless named: `status`
    # :needs_consent while its grant waits for the person, :active once the
    # person granted it its newest version's shape.
    defp owner_head!(ctx, name \\ "markets", status) do
      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{
            id: "prof_#{String.replace(name, "-", "_")}",
            kind: :owner,
            source_ref: "t:local.#{name}",
            label: "owner",
            status: status
          },
          %{
            id: "cons_#{String.replace(name, "-", "_")}",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: :live,
            commit_digest: "sha256:commit",
            resolved_policy: Sanctum.Test.ConsentFixtures.empty_policy("t:local.#{name}"),
            activation: %{"t:local.#{name}" => "sha256:act"}
          }
        )
    end

    test "a version that reads a stream its grant does not name is refused at its trial's open and asks again; confirmed, it is validated under the grant that names it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})

      canvas!(
        ctx,
        "markets",
        "1.0.1",
        %{"data" => ["runs.changes", "mcp_servers.changes"]},
        granted: false
      )

      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)

      # The grant names 1.0.0's streams: 1.0.1's trial opens nothing and
      # the grant is asked for again.
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)
      assert validation(view) == nil
      refute Enum.any?(rows(), &(&1.version == "1.0.1"))
      assert render(view) =~ "Grant markets"

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

      settle!(view, fn -> match?(%{state: :live}, validation(view)) end)
      assert %{reference: %{name: "markets", version: "1.0.1"}} = trial = validation(view)
      assert row(trial.id).state == "active"
    end

    test "after a wider version's trial fails, the working version asks for its own grant and, granted, opens with no prompt again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})

      canvas!(
        ctx,
        "markets",
        "1.0.1",
        %{"data" => ["runs.changes", "mcp_servers.changes"]},
        granted: false
      )

      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)

      # 1.0.1's trial asks for 1.0.1's grant; granted, it is trialled, and
      # it fails.
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)
      assert render(view) =~ "Grant markets"
      assert render(view) =~ "t:local.markets:1.0.1"

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")
      settle!(view, fn -> match?(%{state: :live}, validation(view)) end)
      trial = validation(view)
      canvas_verb!(view, trial.id, :failed, %{"stage" => "load"})

      # The grant now names 1.0.1, so the working 1.0.0 asks for its own.
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)
      assert validation(view) == nil
      assert %{working: "1.0.0", failed: %{version: "1.0.1"}} = versions(ctx, "markets")
      assert render(view) =~ "Grant markets"
      assert render(view) =~ "t:local.markets:1.0.0"

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(
        fn -> assigns(view).grant_prompts == %{} end,
        5_000,
        "the working version's grant"
      )

      # Granted, 1.0.0 opens, and showing it again asks nothing more.
      settle!(view, fn -> match?(%{state: :live}, canvas(view)) end)
      assert %{reference: %{version: "1.0.0"}} = canvas(view)

      layout!(user, athanor, "t:local.no-canvas")
      settle!(view, fn -> canvas(view) == nil end)
      layout!(user, athanor, "t:local.markets")
      settle!(view, fn -> match?(%{state: :live}, canvas(view)) end)
      assert %{reference: %{version: "1.0.0"}} = canvas(view)
      assert assigns(view).grant_prompts == %{}
      refute render(view) =~ ~s(data-kind="grant")
    end

    test "a trial refused at its open for want of the grant is torn down at once and asks for it; dismissed, the canvas shows its refusal; confirmed, it is validated again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)

      # Refused at its open, the trial minted nothing and is not held; the
      # prompt is asked as activation's consent_required asks it.
      assert validation(view) == nil
      assert rows() == []
      assert render(view) =~ ~s(data-kind="grant")

      assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      # Dismissed, with no working version: the canvas shows its refusal.
      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="dismiss"]))
      |> render_click()

      _ = render(view)

      assert assigns(view).grant_prompts == %{}
      assert %{state: :refused, refusal: :ungranted} = canvas(view)
      assert validation(view) == nil
      assert assigns(view).fallbacks == %{}
      assert rows() == []

      # Shown anew, it is refused at its open and asks again; confirmed,
      # the canvas is validated again under the grant now held.
      layout!(user, athanor, "t:local.no-canvas")
      settle!(view, fn -> canvas(view) == nil end)
      layout!(user, athanor, "t:local.markets")
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)
      assert validation(view) == nil

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

      assert %{state: :live, reference: %{name: "markets"}} = trial = validation(view)
      assert row(trial.id).state == "active"
      assert assigns(view).fallbacks == %{}
    end

    for asked_at <- ["activation", "open"] do
      @tag asked_at: asked_at
      test "asked at its #{asked_at}, withdrawn once a newer trial of its canvas is held, it tears down nothing and shows nothing",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, asked_at: asked_at} do
        canvas!(ctx, "markets")
        canvas!(ctx, "notes-canvas")
        versions!(ctx, "notes-canvas", %{working: "1.0.0"})

        layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")

        # The grant waits for the person: before the trial opens, so its
        # open is refused, or once it is underway, so its ready answers
        # consent_required. Either way the prompt is asked with no trial held.
        if asked_at == "open", do: owner_head!(ctx, :needs_consent)
        view = shell!(conn)
        first = validation(view)

        if asked_at == "activation" do
          assert %{state: :live} = first
          owner_head!(ctx, :needs_consent)
          canvas_verb!(view, first.id, :ready)
          assert row(first.id).state == "revoked"
        end

        assert validation(view) == nil
        assert render(view) =~ ~s(data-kind="grant")

        assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
                 Map.to_list(assigns(view).grant_prompts)

        # The person granted it another way, and the layout published
        # again decides the canvas, still shown, anew: a newer trial starts,
        # and the first prompt, which that decision does not ask for, is
        # withdrawn.
        owner_head!(ctx, :active)

        layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")

        settle!(view, fn -> match?(%{state: :live}, validation(view)) end)
        assert %{state: :live} = newer = validation(view)
        if first, do: refute(first.id == newer.id)

        assert assigns(view).grant_prompts == %{}
        refute render(view) =~ ~s(data-kind="grant")
        newer_id = newer.id
        assert %{id: ^newer_id, state: :live} = validation(view)
        assert row(newer_id).state == "active"
        assert canvas(view) == nil
        assert assigns(view).fallbacks == %{}
        assert %{working: nil, kept: nil, failed: nil} = versions(ctx, "markets")
      end
    end
  end

  describe "a grant prompt answered once its canvas was decided again" do
    # The first trial's activation finds the grant waiting, and asks; the
    # grant is then met another way, and a newer trial, started by the
    # layout published again, is refused activation for the slot this
    # member lost.
    # Answers the view, the first prompt and the refusal the canvas shows.
    defp decided_since!(conn, ctx, user, athanor) do
      canvas!(ctx, "markets", "1.0.0")
      canvas!(ctx, "markets", "1.0.1")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")

      slot = claimant!()
      view = shell!(conn)

      assert %{state: :live, reference: %{version: "1.0.1"}} = first = validation(view)
      owner_head!(ctx, :needs_consent)
      canvas_verb!(view, first.id, :ready)
      assert validation(view) == nil

      assert [{prompt, {{:activation, "daily"}, "t:local.markets:1.0.1"}}] =
               Map.to_list(assigns(view).grant_prompts)

      owner_head!(ctx, :active)

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")

      settle!(view, fn -> match?(%{state: :live}, validation(view)) end)
      assert %{state: :live} = newer = validation(view)
      take_over!(slot)
      canvas_verb!(view, newer.id, :ready)

      assert validation(view) == nil
      assert %{state: :refused, refusal: :unavailable} = refused = canvas(view)
      assert assigns(view).fallbacks == %{}
      {view, prompt, refused}
    end

    test "withdrawn by the decision that started the newer trial, which ended in not_owner, it leaves the canvas's refusal: no fallback, nothing opened",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {view, _prompt, refused} = decided_since!(conn, ctx, user, athanor)
      held = opened(view)
      minted = rows()

      refute render(view) =~ ~s(data-kind="grant")

      assert assigns(view).grant_prompts == %{}
      assert assigns(view).fallbacks == %{}
      assert canvas(view) == refused
      assert validation(view) == nil
      assert opened(view) == held
      assert rows() == minted
    end

    test "confirmed after a newer trial ended in not_owner, it starts nothing, and the canvas keeps its refusal",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {view, prompt, refused} = decided_since!(conn, ctx, user, athanor)
      held = opened(view)
      minted = rows()

      # The system layer's report of the confirmed grant, as it sends it
      # once its commit lands.
      send(view.pid, {:system_layer, prompt, :confirmed})
      _ = render(view)

      assert assigns(view).grant_prompts == %{}
      assert assigns(view).fallbacks == %{}
      assert canvas(view) == refused
      assert validation(view) == nil
      assert opened(view) == held
      assert rows() == minted
    end
  end

  describe "the live canvas's grant" do
    test "a working version whose grant waits shows its refusal and one grant prompt, no fallback; decided again while it is open, nothing more is asked; dismissed, the refusal stays, and a layout change decides it again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)

      assert assigns(view).fallbacks == %{}

      assert %{state: :refused, refusal: :ungranted, reference: %{version: "1.0.0"}} =
               first = canvas(view)

      assert validation(view) == nil
      assert rows() == []
      assert render(view) =~ ~s(data-kind="grant")

      assert [{prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      # A layout change while the prompt is open decides the canvas again,
      # refused again, and asks nothing more: the open prompt stands.
      first_id = first.id
      layout!(user, athanor, "t:local.markets")

      settle!(view, fn ->
        case canvas(view) do
          %{state: :refused, id: id} -> id != first_id
          _deciding -> false
        end
      end)

      assert %{state: :refused, refusal: :ungranted} = refused = canvas(view)

      assert [{^prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      # Dismissed, the refusal stays, and nothing is asked again.
      dismiss!(view)

      assert assigns(view).grant_prompts == %{}
      assert canvas(view) == refused
      refute render(view) =~ ~s(data-kind="grant")
      assert assigns(view).fallbacks == %{}

      # A layout change decides the canvas again: refused, it asks once more.
      layout!(user, athanor, "t:local.markets")
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)

      assert %{state: :refused, refusal: :ungranted} = again = canvas(view)
      refute again.id == refused.id

      assert [{another, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      refute another == prompt
    end

    test "dismissed, the refusal says the canvas is not shown, and See what it asks opens its sheet again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, refusal: :ungranted} = canvas(view)
      dismiss!(view)

      assert assigns(view).grant_prompts == %{}

      assert render(view) =~
               "This canvas asks for what you have not granted it yet, so it is not shown."

      view |> element("button", "See what it asks") |> render_click()

      assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert render(view) =~ ~s(data-kind="grant")
    end

    test "See what it asks offers the grant of the version whose refusal shows, never a newer one decided again; pressed again while that sheet is open, it opens nothing new",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      canvas!(ctx, "markets", "1.0.1")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)

      assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.1"}}] =
               Map.to_list(assigns(view).grant_prompts)

      # Dismissed, the working version's refusal shows.
      dismiss!(view)

      assert %{state: :refused, refusal: :ungranted, reference: %{version: "1.0.0"}} =
               refused = canvas(view)

      assert assigns(view).grant_prompts == %{}

      view |> element("button", "See what it asks") |> render_click()

      assert [{prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert render(view) =~ ~s(data-kind="grant")
      assert canvas(view) == refused
      assert validation(view) == nil

      render_hook(view, "grant_again", %{"frame" => refused.id})

      assert [{^prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)
    end

    test "dismissing a validation's grant prompt when the working version's grant also waits shows the refusal, with no second prompt; a switch back decides it again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      canvas!(ctx, "markets", "1.0.1")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      work = thread!(ctx, "Work")

      view = shell!(conn)

      # The newer version's trial is refused at its open, and asks.
      assert validation(view) == nil
      assert canvas(view) == nil

      assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.1"}}] =
               Map.to_list(assigns(view).grant_prompts)

      # Dismissed, the working version opens and is refused for want of the
      # same grant: its refusal shows, and nothing is asked again.
      dismiss!(view)

      assert %{state: :refused, refusal: :ungranted, reference: %{version: "1.0.0"}} =
               canvas(view)

      assert assigns(view).grant_prompts == %{}
      refute render(view) =~ ~s(data-kind="grant")
      assert assigns(view).fallbacks == %{}
      assert rows() == []

      # A switch back decides the canvas again: its trial is refused and asks once more.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})

      assert canvas(view) == nil
      assert validation(view) == nil

      assert [{_prompt, {{:activation, "daily"}, "t:local.markets:1.0.1"}}] =
               Map.to_list(assigns(view).grant_prompts)
    end

    test "decided again while its prompt is open, the prompt stands for the newer decision, and confirming it opens the working version live",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, refusal: :ungranted} = first = canvas(view)

      assert [{prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      first_id = first.id
      layout!(user, athanor, "t:local.markets")

      settle!(view, fn ->
        case canvas(view) do
          %{state: :refused, id: id} -> id != first_id
          _deciding -> false
        end
      end)

      assert [{^prompt, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

      assert %{state: :live, reference: %{version: "1.0.0"}} = live = canvas(view)
      assert row(live.id).state == "active"
      assert assigns(view).fallbacks == %{}
    end

    test "confirming a working version's grant prompt opens the working version live",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, refusal: :ungranted} = refused = canvas(view)

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

      assert %{state: :live, reference: %{version: "1.0.0"}} = live = canvas(view)
      refute live.id == refused.id
      assert row(live.id).state == "active"
      assert validation(view) == nil
      assert assigns(view).fallbacks == %{}
    end

    test "a prompt open for one tincture is withdrawn when the layout gives the canvas another tincture whose grant waits: that tincture is asked for its own grant, and its prompt is the one drawn",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      owner_head!(ctx, "markets", :needs_consent)
      owner_head!(ctx, "notes-canvas", :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, refusal: :ungranted, reference: %{name: "markets"}} = canvas(view)

      assert [{markets, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert render(view) =~ "Grant markets"

      layout!(user, athanor, "t:local.notes-canvas")
      settle!(view, fn -> match?(%{reference: %{name: "notes-canvas"}}, canvas(view)) end)

      assert %{state: :refused, refusal: :ungranted} = refused = canvas(view)

      # notes-canvas is asked for once, under a prompt of its own; markets'
      # prompt is gone from the shell and from the system layer, and
      # notes-canvas's is the one drawn.
      assert [{notes, {{:activation, "daily"}, "t:local.notes-canvas:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      refute notes == markets
      refute Map.has_key?(assigns(view).grant_decisions, markets)
      html = render(view)
      assert html =~ ~s(data-prompt-id="#{notes}")
      refute html =~ ~s(data-prompt-id="#{markets}")
      assert html =~ "Grant notes-canvas"
      refute html =~ "Grant markets"

      # Dismissing the prompt drawn answers notes-canvas's own: the canvas
      # keeps its refusal, and nothing more is asked.
      dismiss!(view)

      assert canvas(view) == refused
      assert assigns(view).grant_prompts == %{}
      refute render(view) =~ ~s(data-kind="grant")
      assert assigns(view).fallbacks == %{}
    end

    test "a prompt open for one tincture is withdrawn when the layout gives the canvas another tincture that opens live",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})
      owner_head!(ctx, "markets", :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, reference: %{name: "markets"}} = canvas(view)

      assert [{markets, {{:activation, "daily"}, "t:local.markets:1.0.0"}}] =
               Map.to_list(assigns(view).grant_prompts)

      layout!(user, athanor, "t:local.notes-canvas")
      settle!(view, fn -> match?(%{reference: %{name: "notes-canvas"}}, canvas(view)) end)

      assert %{state: :live} = canvas(view)
      assert assigns(view).grant_prompts == %{}
      refute Map.has_key?(assigns(view).grant_decisions, markets)
      html = render(view)
      refute html =~ ~s(data-prompt-id="#{markets}")
      refute html =~ ~s(data-kind="grant")
      assert assigns(view).fallbacks == %{}
    end
  end

  describe "a grant prompt whose canvas left the screen" do
    for leaves_by <- ["a switch", "its thread leaving the list"] do
      @tag leaves_by: leaves_by
      test "is withdrawn when its canvas leaves by #{leaves_by}, and showing the canvas again asks anew",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, leaves_by: leaves_by} do
        canvas!(ctx, "markets")
        canvas!(ctx, "notes-canvas")
        versions!(ctx, "markets", %{working: "1.0.0"})
        versions!(ctx, "notes-canvas", %{working: "1.0.0"})
        layout!(user, athanor, "t:local.notes-canvas", workspace: "t:local.markets")
        work = thread!(ctx, "Work")
        owner_head!(ctx, "markets", :needs_consent)

        view = shell!(conn)
        render_hook(view, "switch_canvas", %{"canvas" => work})
        assert %{state: :refused, refusal: :ungranted} = canvas(view, work)

        assert [{markets, {{:activation, ^work}, "t:local.markets:1.0.0"}}] =
                 Map.to_list(assigns(view).grant_prompts)

        assert render(view) =~ ~s(data-prompt-id="#{markets}")

        case leaves_by do
          "a switch" ->
            render_hook(view, "switch_canvas", %{"canvas" => "daily"})

          "its thread leaving the list" ->
            archive!(view, ctx, work)
            settle!(view, fn -> Frames.visible_canvas(frames(view)) == "daily" end)
        end

        assert %{state: :live} = canvas(view)
        assert assigns(view).grant_prompts == %{}
        refute Map.has_key?(assigns(view).grant_decisions, markets)
        html = render(view)
        refute html =~ ~s(data-prompt-id="#{markets}")
        refute html =~ ~s(data-kind="grant")

        # Shown again, markets is decided again and asks under a new prompt:
        # the thread taken out of the archive, as new work there takes it,
        # is shown by its id.
        if leaves_by == "its thread leaving the list" do
          {1, _} =
            Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^work),
              set: [archived_at: nil]
            )
        end

        render_hook(view, "switch_canvas", %{"canvas" => work})

        assert [{again, {{:activation, ^work}, "t:local.markets:1.0.0"}}] =
                 Map.to_list(assigns(view).grant_prompts)

        refute again == markets
        assert render(view) =~ ~s(data-prompt-id="#{again}")
      end
    end
  end

  describe "a canvas's open" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "full-dash")
      tincture!(ctx, "column-dash")
      tincture!(ctx, "loose-dash")
      tincture!(ctx, "clock")

      work =
        two_canvases!(ctx, user, athanor, %{
          "desk" =>
            posture([
              app("t:local.full-dash", "full", 0, true),
              app("t:local.clock", "window", 1, true)
            ]),
          "hand" => posture([])
        })

      {:ok, work: work}
    end

    test "opens a listed tincture where the arrangement puts it, or as a window on the desk, and writes it",
         %{conn: conn} do
      view = shell!(conn)
      id = canvas(view).id

      # A minimised app is placed but not opened with the canvas.
      assert Frames.get(frames(view), {:app, "daily", "t:local.clock"}) == nil
      assert Frames.get(frames(view), {:app, "daily", "t:local.full-dash"}) == nil

      canvas_verb!(view, id, :open, %{"ref" => "t:local.full-dash"})

      assert %{placement: :full, visible: true, state: :live} =
               Frames.get(frames(view), {:app, "daily", "t:local.full-dash"})

      # Closing it closes the app on the layout too.
      render_click(view, "close_active_tincture", %{})
      assert Frames.get(frames(view), {:app, "daily", "t:local.full-dash"}) == nil

      canvas_verb!(view, id, :open, %{"ref" => "t:local.loose-dash"})
      canvas_verb!(view, id, :open, %{"ref" => "t:local.column-dash"})

      assert %{placement: {:window, loose}, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.loose-dash"})

      assert %{placement: {:window, column}, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.column-dash"})

      assert column.x > loose.x

      # The minimised window, asked for, comes back where it stood.
      canvas_verb!(view, id, :open, %{"ref" => "t:local.clock"})

      assert %{placement: {:window, %{x: 1000, y: 1000}}, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.clock"})

      # Every open is the person's, written once the gestures settle.
      send(view.pid, :write_layout)
      _ = render(view)

      assert {:ok, %{revision: 2, arrangement: apps}} =
               Compendium.layout(person_of(view), "desk")

      assert Enum.map(apps, &{&1.tincture, &1.minimised}) == [
               {"t:local.loose-dash", false},
               {"t:local.column-dash", false},
               {"t:local.clock", false}
             ]

      assert dropped(view) == 0
    end

    test "opens full in the hand", %{conn: conn} do
      view = shell!(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settle!(view, fn -> assigns(view).posture == "hand" end)

      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.loose-dash"})

      assert %{placement: :full, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.loose-dash"})
    end

    test "an open with an extra key, of an unlisted tincture or a canvas, or from a hidden canvas, is dropped",
         %{conn: conn, work: work} do
      view = shell!(conn)
      main = canvas(view).id

      render_hook(view, "frame_verb", %{
        "frame" => main,
        "message" => %{
          "v" => 1,
          "verb" => "open",
          "frame" => main,
          "args" => %{"ref" => "t:local.loose-dash", "place" => "full"}
        }
      })

      canvas_verb!(view, main, :open, %{"ref" => "t:local.nobody"})
      canvas_verb!(view, main, :open, %{"ref" => "t:local.notes-canvas"})

      render_hook(view, "switch_canvas", %{"canvas" => work})
      canvas_verb!(view, main, :open, %{"ref" => "t:local.loose-dash"})

      assert dropped(view) == 4
      refute Enum.any?(opened(view), &match?(%{key: {:app, _, "t:local.loose-dash"}}, &1))
    end

    test "every open is answered under its call: opened, and refused for a tincture not listed; each runs with no input of the person's",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      canvas_verb!(view, main, :open, %{"ref" => "t:local.loose-dash", "call" => 41})
      assert answer!(view, main, "opened") == %{"call" => 41, "outcome" => "opened"}

      canvas_verb!(view, main, :open, %{"ref" => "t:local.nobody", "call" => 42})

      assert answer!(view, main, "opened") ==
               %{"call" => 42, "outcome" => "refused", "reason" => "not_found"}

      # One straight after another, as the bridge forwards them, naming no
      # input of the person's: each runs.
      open = fn ref, call ->
        render_hook(view, "frame_verb", %{
          "frame" => main,
          "message" =>
            Prima.TinctureWire.shell_message(:open, main, %{"ref" => ref, "call" => call})
        })
      end

      open.("t:local.column-dash", 43)
      assert answer!(view, main, "opened") == %{"call" => 43, "outcome" => "opened"}
      open.("t:local.full-dash", 44)
      assert answer!(view, main, "opened") == %{"call" => 44, "outcome" => "opened"}
    end

    test "a canvas's title, close and credential are dropped: they are an app's verbs",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      canvas_verb!(view, main, :title, %{"title" => "Mine"})
      canvas_verb!(view, main, :close)
      canvas_verb!(view, main, :credential, %{"name" => "api"})

      assert dropped(view) == 3
      assert %{state: :live} = canvas(view)
      assert assigns(view).credential_prompts == %{}
    end

    test "a message naming another frame than the port it came from, or malformed, is dropped",
         %{conn: conn} do
      view = shell!(conn)
      main = canvas(view).id

      # The port's frame and the message's differ.
      render_hook(view, "frame_verb", %{
        "frame" => main,
        "message" =>
          Prima.TinctureWire.shell_message(:open, "frm_another_frame", %{
            "ref" => "t:local.loose-dash"
          })
      })

      # An ask with arguments its verb does not take, and a failure at no stage.
      canvas_verb!(view, main, :ask, %{"widget" => "runs", "binding" => "btc"})
      canvas_verb!(view, main, :failed, %{"stage" => "boot"})

      assert dropped(view) == 3
      assert %{state: :live} = canvas(view)
      assert assigns(view).fallbacks == %{}
      refute Enum.any?(opened(view), &match?(%{key: {:app, _, "t:local.loose-dash"}}, &1))
    end

    test "a canvas's verb or a failure from a frame that is no canvas's is dropped",
         %{conn: conn} do
      view = shell!(conn)
      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.loose-dash"})

      assert %{id: app, state: :live, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.loose-dash"})

      before = dropped(view)
      canvas_verb!(view, app, :ask, %{"widget" => "runs"})
      canvas_verb!(view, app, :failed, %{"stage" => "runtime"})

      assert dropped(view) == before + 2
      assert assigns(view).fallbacks == %{}
      assert %{state: :live} = canvas(view)
    end
  end

  # Search and Aqua's show name an app by the desktop's address
  # (`?publisher=&tincture_name=`), which the desktop's hook hands the shell
  # as `focus_named`: the app opens, by the launch the picker's own Launch
  # makes, on a canvas desktop as without one, and only an app the person's
  # own listing holds.
  describe "an app the desktop's address names" do
    defp named!(view, name, publisher \\ "local"),
      do: render_hook(view, "focus_named", %{"publisher" => publisher, "name" => name})

    defp launched(view, name) do
      Enum.find(opened(view), &match?(%{key: {:full, _}, reference: %{name: ^name}}, &1))
    end

    test "opens over a canvas desktop, which draws no picker",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      refute render(view) =~ ~s(id="shell-picker")

      named!(view, "app-dash")

      assert %{state: :live, visible: true, placement: :full} = launched(view, "app-dash")
      assert %{state: :frozen, visible: false} = canvas(view)
    end

    test "opens over a thread whose canvas nobody installed, focused in the picker",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      tincture!(ctx, "clock")
      layout!(user, athanor, "t:local.no-canvas")
      view = shell!(conn)

      named!(view, "clock")

      assert %{state: :live, visible: true, placement: :full} = launched(view, "clock")
      assert Enum.at(assigns(view).tinctures, assigns(view).focused_index).name == "clock"
      assert launched(view, "app-dash") == nil
    end

    test "an app not granted yet is refused and asks for its grant, as a Launch of it does",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      lay!(
        ctx,
        "app-dash",
        "1.0.0",
        %{"entry" => "index.html"},
        [{"index.html", "<html><head></head><body>app-dash</body></html>"}],
        granted: false
      )

      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      named!(view, "app-dash")

      assert %{state: :refused, refusal: :ungranted} = launched(view, "app-dash")
      settle!(view, fn -> assigns(view).grant_prompts != %{} end)
    end

    # The named address is used once: the answer names the desktop's plain
    # address, which the hook puts in its place, whatever the shell did.
    test "is answered with the desktop's plain address, opened or not",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      desktop = athanor_path("", athanor)

      named!(view, "app-dash")
      assert_reply(view, %{desktop: ^desktop})
      assert %{state: :live} = launched(view, "app-dash")

      named!(view, "nobody")
      assert_reply(view, %{desktop: ^desktop})
    end

    test "an app the person's listing does not hold opens nothing: another person's, another publisher's, or none",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {:ok, other} =
        Sanctum.Tenancy.Athanors.create(Arca.Test.SuiteBoot.instance(), %{
          name: "elsewhere",
          slug: "elsewhere-#{System.unique_integer([:positive])}",
          owner_user_id: "user_elsewhere",
          created_by: "user_elsewhere"
        })

      tincture!(%{ctx | athanor_id: other.id}, "their-dash")
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      before = opened(view)

      named!(view, "their-dash")
      named!(view, "app-dash", "acme")
      named!(view, "nobody")

      assert opened(view) == before
      assert %{state: :live, visible: true} = canvas(view)
    end
  end

  describe "an app's request for a grant" do
    # A reagent installed in the athanor, which no frame opens, with no
    # grant of the person's yet, and `manifest`'s declarations. Answers its
    # versionless reference.
    defp reagent!(ctx, manifest \\ %{}) do
      name = "app-grant-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "0.1.0",
            description: "A reagent an app asks a grant for",
            manifest: Jason.encode!(manifest)
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      "r:local.#{name}"
    end

    # A connection the reagent needs, which a grant binds to an entry.
    @needs_account %{
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:example.com",
          "reason" => "to call the example API",
          "required" => true,
          "fields" => ["KEY"],
          "hosts" => ["api.example.com"],
          "attach" => %{
            "in" => "header",
            "name" => "Authorization",
            "template" => "Bearer {value}"
          }
        }
      },
      "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
    }

    setup %{ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "asker")
      placed = posture([app("t:local.asker", "window")])
      work = two_canvases!(ctx, user, athanor, %{"desk" => placed, "hand" => placed})
      {:ok, reagent: reagent!(ctx), work: work}
    end

    # The request the app placed on the daily thread, a frame the person
    # sees, makes for the grant of `ref` under `call`. Answers its frame.
    defp grant!(view, ref, call) do
      %{id: asker, visible: true} = app_frame(view, "asker")

      canvas_verb!(view, asker, :request, %{
        "operation" => "grant",
        "args" => %{"ref" => ref},
        "call" => call
      })

      asker
    end

    test "a grant whose account binding has passed its until is offered again, to renew it",
         %{conn: conn, ctx: ctx} do
      reagent = reagent!(ctx, @needs_account)
      view = shell!(conn)
      person = person_of(view)

      {:ok, entry} =
        Sanctum.TestContext.create_vault(person, %{
          name: "expiring-canvas-key",
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "test-value"},
          destination: %{"hosts" => ["api.example.com"]}
        })

      ahead = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      decisions = %{
        ref: reagent,
        bindings: [
          %{
            need: "api_key",
            entry_id: entry.id,
            lifetime: %{kind: "until", until: DateTime.to_iso8601(ahead)}
          }
        ]
      }

      {:ok, plan} = Sanctum.Consent.Plan.plan(person, %{ref: reagent})
      {:ok, preview} = Sanctum.Consent.Commit.preview(person, decisions)

      {:ok, _} =
        Sanctum.Consent.Commit.commit(person, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })

      {:ok, [profile]} = Sanctum.Consent.profiles(person, reagent)
      {:ok, head} = Sanctum.Consent.head_consent(person, profile.id)
      [binding] = head.vault_refs
      resource = %{binding_key: binding.binding_key}
      use = %{profile_id: profile.id, consent_id: head.id}
      assert :ok = Sanctum.Attach.lifetime(person, resource, use)

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.ConsentVaultRef,
            where:
              r.athanor_id == ^person.athanor_id and r.consent_id == ^head.id and
                r.vault_entry_id == ^entry.id
          ),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60)]
        )

      # Its attach refuses it, and its setup plan says it is not ready.
      assert {:error, :grant_expired} = Sanctum.Attach.lifetime(person, resource, use)

      assert {:ok, %{consent: %{ready: false}}} =
               Compendium.Entry.setup_plan(person, reagent)

      asker = grant!(view, reagent, 1)
      assert %{"call" => 1} = answer!(view, asker, "requested")
      assert has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))
      assert dropped(view) == 0
    end

    test "confirmed, the grant is made and no frame opens, even after a switch of thread",
         %{conn: conn, reagent: reagent, work: work} do
      view = shell!(conn)
      grant!(view, reagent, 2)
      render_hook(view, "switch_canvas", %{"canvas" => work})
      before = Enum.map(opened(view), & &1.id)

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      settle!(view, fn -> assigns(view).grant_prompts == %{} end)

      assert Enum.map(opened(view), & &1.id) == before

      assert {:ok, %{consent: %{ready: true}}} =
               Compendium.Entry.setup_plan(person_of(view), reagent)

      assert dropped(view) == 0
    end

    test "an offer open for an app the canvas opened is the one offer: a request for its grant is cancelled busy",
         %{conn: conn, ctx: ctx} do
      tincture!(ctx, "grant-app")
      owner_head!(ctx, "grant-app", :needs_consent)
      view = shell!(conn)
      main = canvas(view).id

      canvas_verb!(view, main, :open, %{"ref" => "t:local.grant-app"})
      assert map_size(assigns(view).grant_prompts) == 1
      assert has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))

      asker = grant!(view, "t:local.grant-app", 5)

      assert answer!(view, asker, "decided") ==
               %{"call" => 5, "outcome" => "cancelled", "reason" => "busy"}

      assert map_size(assigns(view).grant_prompts) == 1

      # Dismissed, no second offer stands behind it.
      dismiss!(view)
      refute has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))
    end

    test "for an installed reagent with no frame, the system layer offers the grant, and its outcome opens no frame",
         %{conn: conn, reagent: reagent} do
      view = shell!(conn)
      before = Enum.map(opened(view), & &1.id)

      asker = grant!(view, reagent, 6)
      assert %{"call" => 6} = answer!(view, asker, "requested")

      assert [{_prompt, {{:entry, ^reagent}, nil}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))
      assert render(view) =~ reagent
      assert dropped(view) == 0

      # Dismissed, nothing opens and the canvas stays live; asked again at
      # an installed version, the same reagent is offered.
      dismiss!(view)
      assert assigns(view).grant_prompts == %{}
      assert Enum.map(opened(view), & &1.id) == before
      assert %{state: :live} = canvas(view)

      grant!(view, reagent <> ":0.1.0", 7)
      assert %{"call" => 7} = answer!(view, asker, "requested")

      assert [{_prompt, {{:entry, ^reagent}, nil}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert dropped(view) == 0
    end

    test "asked again while its offer is open, nothing more is offered", %{
      conn: conn,
      reagent: reagent
    } do
      view = shell!(conn)
      asker = grant!(view, reagent, 8)
      assert %{"call" => 8} = answer!(view, asker, "requested")
      grant!(view, reagent <> ":0.1.0", 9)

      assert answer!(view, asker, "decided") ==
               %{"call" => 9, "outcome" => "cancelled", "reason" => "busy"}

      assert map_size(assigns(view).grant_prompts) == 1
    end

    test "a reference that names nothing installed, or a reagent granted with nothing its grant needs missing, is refused and offers nothing",
         %{conn: conn, reagent: reagent} do
      view = shell!(conn)

      for {ref, call} <- [{"r:local.nobody", 10}, {reagent <> ":9.9.9", 11}] do
        asker = grant!(view, ref, call)

        assert answer!(view, asker, "decided") ==
                 %{"call" => call, "outcome" => "refused", "reason" => "not_found"}
      end

      # Granted through the walk, and needing nothing more: its setup plan
      # reads ready, as its run stands on the grant.
      person = person_of(view)
      decisions = %{ref: reagent}
      {:ok, plan} = Sanctum.Consent.Plan.plan(person, %{ref: reagent})
      {:ok, preview} = Sanctum.Consent.Commit.preview(person, decisions)

      {:ok, _} =
        Sanctum.Consent.Commit.commit(person, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })

      assert {:ok, %{consent: %{ready: true}}} = Compendium.Entry.setup_plan(person, reagent)
      assert {:ok, _authority} = Opus.Admission.authority_for(person, :default, reagent)

      asker = grant!(view, reagent, 12)

      assert answer!(view, asker, "decided") ==
               %{"call" => 12, "outcome" => "refused", "reason" => "conflict"}

      assert assigns(view).grant_prompts == %{}
      refute has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))
    end

    test "a reagent granted with the account it needs missing is offered again, the sheet asking for the account",
         %{conn: conn, ctx: ctx} do
      reagent = reagent!(ctx, @needs_account)
      _profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, reagent)

      view = shell!(conn)

      # Granted, its connection unbound: its setup plan does not read ready.
      assert {:ok, %{consent: %{ready: false}}} =
               Compendium.Entry.setup_plan(person_of(view), reagent)

      asker = grant!(view, reagent, 13)
      assert %{"call" => 13} = answer!(view, asker, "requested")

      assert [{_prompt, {{:entry, ^reagent}, nil}}] =
               Map.to_list(assigns(view).grant_prompts)

      assert has_element?(view, ~s(#system-layer-desktop-dialog [data-kind="grant"]))
      assert render(view) =~ "api_key"
      assert dropped(view) == 0
    end
  end

  describe "the fallback" do
    # The install media ships the canvas, laid in the athanor too.
    # Answers the shipped version.
    defp seeded!(ctx) do
      shipped_seed!()
      shipped!(ctx)
      Path.basename(seed())
    end

    defp fallback(view, canvas \\ "daily"),
      do: get_in(assigns(view).fallbacks, [canvas, :fallback])

    defp notice(view, offer),
      do: element(view, ~s(#system-layer-desktop-notice button[phx-value-offer="#{offer}"]))

    # The notice's words, as a person reads them.
    defp notice_text(view) do
      view
      |> element("#system-layer-desktop-notice")
      |> render()
      |> String.replace(~r/<[^>]*>/, " ")
      |> String.split()
      |> Enum.join(" ")
    end

    test "a canvas that never sends ready falls back at its deadline: the shipped canvas in its place, every app kept, one line",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      shipped = seeded!(ctx)
      tincture!(ctx, "app-dash")

      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.app-dash", "window")])
      })

      view = shell!(conn)
      main = canvas(view)
      handshake!(view, main.id)
      dash = app_frame(view, "app-dash")
      assert %{state: :live, visible: true} = dash
      refute has_element?(view, "#system-layer-desktop-notice")

      deadlines_pass!(view)

      assert %{reason: :not_ready, canvas: "daily", kept: nil} = fallback(view)
      assert row(main.id).state == "revoked"
      assert %{reference: %{name: "canvas", version: ^shipped}, state: :live} = canvas(view)

      # The window stands as it stood, the same frame.
      assert app_frame(view, "app-dash") == dash
      assert row(dash.id).state == "active"

      # One line, offering to try again alone: no version is kept.
      assert has_element?(
               view,
               "#system-layer-desktop-notice",
               "Your canvas did not start. Showing the standard one."
             )

      assert has_element?(
               view,
               ~s(#system-layer-desktop-notice button[phx-value-offer="retry"]),
               "Try again"
             )

      refute has_element?(view, ~s(#system-layer-desktop-notice button[phx-value-offer="kept"]))
      refute has_element?(view, "#system-layer-desktop-dialog[open]")
      refute render(view) =~ ~r/safe mode/i
    end

    test "a canvas ready before its deadline stands; a late ready from one fallen back changes nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      id = canvas(view).id
      handshake!(view, id)

      # Ready at nine seconds: before the deadline message.
      canvas_verb!(view, id, :ready)
      deadlines_pass!(view)
      assert assigns(view).fallbacks == %{}
      assert %{id: ^id, state: :live} = canvas(view)

      # Away and back: the workspace thread's canvas, never ready, falls back
      # at its deadline, and its late ready reaches a frame no longer held.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      shown = canvas(view, work)
      handshake!(view, shown.id)
      deadlines_pass!(view)
      assert %{reason: :not_ready} = fallback(view, work)

      canvas_verb!(view, shown.id, :ready)
      assert %{reason: :not_ready} = fallback(view, work)
      refute MapSet.member?(assigns(view).canvas_ready, shown.id)
      assert row(shown.id).state == "revoked"

      # The line is the shown canvas's: back on the daily thread, none; on
      # the workspace thread, its.
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      refute has_element?(view, "#system-layer-desktop-notice")
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "a canvas whose frame opens and never handshakes falls back at its deadline",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      # Its deadline is armed at its open, with no handshake: the page never
      # took its credential.
      assert %{id: id, state: :live} = canvas(view)
      assert row(id).state == "active"
      assert %{^id => {timer, _token}} = assigns(view).canvas_deadlines
      assert is_integer(Process.read_timer(timer))
      refute MapSet.member?(assigns(view).canvas_ready, id)

      # The deadline fires: its timer's own message reaches the shell.
      wait_until(fn -> assigns(view).fallbacks != %{} end, 30_000, "the ready deadline")
      assert Process.read_timer(timer) == false
      assert %{reason: :not_ready} = fallback(view)
      assert row(id).state == "revoked"
      refute Map.has_key?(assigns(view).canvas_deadlines, id)
    end

    test "a handshake arms no second deadline", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      id = canvas(view).id
      assert %{^id => {timer, _token}} = deadlines = assigns(view).canvas_deadlines
      assert map_size(deadlines) == 1

      handshake!(view, id)

      # The timer armed at the open runs on, the only one.
      assert assigns(view).canvas_deadlines == deadlines
      assert is_integer(Process.read_timer(timer))
    end

    test "a canvas opened hidden runs no deadline; shown, it has the whole period from its showing, and falls back once that passes",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {view, _work} = opened_hidden!(conn, ctx, user, athanor)
      %{id: id} = canvas(view)

      # Opened hidden: the shell runs no ready deadline for it.
      refute Map.has_key?(assigns(view).canvas_deadlines, id)

      # Shown, however near the end of a period counted from its open that
      # is: the whole period runs from its showing.
      shown_at = System.monotonic_time(:millisecond)
      render_click(view, "close_active_tincture", %{})
      assert %{id: ^id, state: :live, visible: true} = canvas(view)
      assert %{^id => {timer, token}} = assigns(view).canvas_deadlines
      assert map_size(assigns(view).canvas_deadlines) == 1

      # Its deadline, the only one held, falls due no sooner than the whole
      # period from its showing, within the clocks' millisecond rounding.
      assert fires_at(timer) >= shown_at + @ready_ms - 2

      # Before then nothing falls it back: a deadline that is not the one
      # held changes nothing.
      send(view.pid, {:canvas_deadline, id, make_ref()})
      _ = render(view)
      assert assigns(view).fallbacks == %{}
      assert %{^id => {^timer, ^token}} = assigns(view).canvas_deadlines

      # The whole period passes, and it is still not ready.
      deadlines_pass!(view)
      assert %{reason: :not_ready} = fallback(view)
      assert row(id).state == "revoked"
    end

    test "a canvas never shown never falls back",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {view, work} = opened_hidden!(conn, ctx, user, athanor)
      %{id: id} = canvas(view)
      refute Map.has_key?(assigns(view).canvas_deadlines, id)

      # Time passes: every deadline the shell holds falls due.
      deadlines_pass!(view)
      assert assigns(view).fallbacks == %{}

      # Away to the workspace thread and back, which shows the full frame
      # over the daily canvas again: the canvas is never shown, and no deadline is ever its.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :live, visible: true} = canvas(view, work)
      assert %{state: :frozen, visible: false} = canvas(view)
      refute Map.has_key?(assigns(view).canvas_deadlines, id)

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert %{id: ^id, state: :frozen, visible: false} = canvas(view)
      assert assigns(view).canvas_deadlines == %{}

      deadlines_pass!(view)
      assert assigns(view).fallbacks == %{}
      assert %{id: ^id, state: :frozen} = canvas(view)
    end

    test "a stale deadline, for a canvas no longer held or a timer cancelled since, changes nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      id = canvas(view).id
      assert %{^id => held} = assigns(view).canvas_deadlines

      send(view.pid, {:canvas_deadline, "frm_not_this_canvas", make_ref()})
      # The shown canvas's frame, under a token other than the one held: a
      # timer cancelled after it fired.
      send(view.pid, {:canvas_deadline, id, make_ref()})
      _ = render(view)

      assert assigns(view).fallbacks == %{}
      assert %{^id => ^held} = assigns(view).canvas_deadlines
    end

    test "a canvas that fails before its ready falls back, its kept version offered; one that fails after it stands",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      canvas!(ctx, "markets", "1.0.1")
      versions!(ctx, "markets", %{working: "1.0.1", kept: "1.0.0"})
      view = shell!(conn)
      main = canvas(view)

      # The workspace thread's canvas reports ready, then a page error:
      # nothing.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      shown = canvas(view, work)
      canvas_verb!(view, shown.id, :ready)
      canvas_verb!(view, shown.id, :failed, %{"stage" => "runtime"})
      assert assigns(view).fallbacks == %{}
      assert %{id: shown_id, state: :live} = canvas(view, work)
      assert shown_id == shown.id

      # The daily canvas fails before its ready, at whatever stage it names.
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert %{id: main_id} = canvas(view)
      assert main_id == main.id
      canvas_verb!(view, main.id, :failed, %{"stage" => "runtime"})

      assert %{reason: :not_ready, kept: "1.0.0"} = fallback(view)
      assert row(main.id).state == "revoked"

      assert has_element?(
               view,
               ~s(#system-layer-desktop-notice button[phx-value-offer="retry"]),
               "Try again"
             )

      assert has_element?(
               view,
               ~s(#system-layer-desktop-notice button[phx-value-offer="kept"]),
               "Restore the last working one"
             )
    end

    test "the visible canvas's frame dying falls back gone",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)

      render_hook(view, "frame_gone", %{"frame" => main.id})

      assert %{reason: :gone} = fallback(view)
      assert row(main.id).state == "revoked"
      assert %{reference: %{name: "canvas"}, state: :live} = canvas(view)
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "the shipped canvas dying in turn is torn down with its credential and renewal, its fallback, line and apps standing, and opens again only on trying again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      tincture!(ctx, "app-dash")

      work =
        two_canvases!(ctx, user, athanor, %{
          "desk" => posture([app("t:local.app-dash", "window")])
        })

      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      shipped = canvas(view)
      assert shipped.reference.name == "canvas"
      bearer = handshake!(view, shipped.id)["credential"]
      canvas_verb!(view, shipped.id, :ready)
      kept = assigns(view).fallbacks
      dash = app_frame(view, "app-dash")
      assert row(shipped.id).state == "active"
      assert Map.has_key?(assigns(view).renewals, shipped.id)

      assert notice_text(view) =~ "Your canvas stopped. Showing the standard one."

      render_hook(view, "frame_gone", %{"frame" => shipped.id})

      assert assigns(view).fallbacks == kept
      assert app_frame(view, "app-dash") == dash
      assert has_element?(view, "#system-layer-desktop-notice")

      # Its line no longer says the standard canvas shows.
      assert notice_text(view) =~ "Your canvas stopped. The standard one cannot be opened."
      refute notice_text(view) =~ "Showing"
      assert row(shipped.id).state == "revoked"
      refute Map.has_key?(assigns(view).renewals, shipped.id)
      assert {:error, _} = verify(bearer)

      # Nothing opens in its place again by itself: not on a switch away
      # and back, nor when the deadlines pass.
      assert canvas(view) == nil
      render_hook(view, "switch_canvas", %{"canvas" => work})
      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      deadlines_pass!(view)
      assert canvas(view) == nil
      assert assigns(view).fallbacks == kept

      # Trying again opens the person's canvas.
      view |> notice("retry") |> render_click()
      assert assigns(view).fallbacks == %{}
      assert %{reference: %{name: "markets"}, state: :live} = canvas(view)
      refute has_element?(view, "#system-layer-desktop-notice")
    end

    test "the shipped canvas's renewal refused for good leaves its fallback's line saying the standard one cannot be opened",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      shipped = canvas(view)
      assert shipped.reference.name == "canvas"
      handshake!(view, shipped.id)
      canvas_verb!(view, shipped.id, :ready)
      assert notice_text(view) =~ "Your canvas stopped. Showing the standard one."

      %{deadline: deadline} = canvas(view)
      {timer, token} = Map.fetch!(assigns(view).renewals, shipped.id)
      {:ok, _} = Arca.FrameCredentials.revoke(Sanctum.Context.actor(ctx), row(shipped.id).id)
      Process.cancel_timer(timer)
      send(view.pid, {:frame_renewal, shipped.id, deadline, token})
      _ = render(view)

      assert %{state: :refused, reference: %{name: "canvas"}} = canvas(view)
      assert notice_text(view) =~ "Your canvas stopped. The standard one cannot be opened."
      refute notice_text(view) =~ "Showing"
    end

    test "a hidden canvas's frame dying is torn down with no call, and showing it again opens it anew",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      render_hook(view, "frame_gone", %{"frame" => main.id})

      assert canvas(view) == nil
      assert row(main.id).state == "revoked"
      assert assigns(view).fallbacks == %{}
      assert %{state: :live, visible: true} = canvas(view, work)
      assert %{working: "1.0.0", failed: nil} = versions(ctx, "markets")

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert %{state: :live, visible: true} = again = canvas(view)
      refute again.id == main.id
      assert row(again.id).state == "active"
    end

    # A canvas hidden by a switch, or frozen under a full frame over it,
    # and shown again by the switch back or the full frame's close.
    for hidden_by <- [:switch, :full_frame] do
      @tag hidden_by: hidden_by
      test "a canvas hidden by #{hidden_by} that reports ready is ready: no deadline, hidden or shown again, falls it back",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, hidden_by: hidden_by} do
        view = hidden_canvas!(conn, ctx, user, athanor, hidden_by)
        main = canvas(view)
        assert %{state: :frozen, visible: false} = main
        before = dropped(view)

        canvas_verb!(view, main.id, :ready)

        assert dropped(view) == before
        assert MapSet.member?(assigns(view).canvas_ready, main.id)

        # Hidden, it runs no deadline; shown again, ready, it is given none.
        refute Map.has_key?(assigns(view).canvas_deadlines, main.id)
        show_again!(view, hidden_by)
        assert %{id: id, state: :live, visible: true} = canvas(view)
        assert id == main.id
        refute Map.has_key?(assigns(view).canvas_deadlines, main.id)

        deadlines_pass!(view)
        assert assigns(view).fallbacks == %{}
      end

      @tag hidden_by: hidden_by
      test "a canvas hidden by #{hidden_by} before it is ready runs no deadline while hidden, and shown again has the whole period from its showing",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, hidden_by: hidden_by} do
        view = hidden_canvas!(conn, ctx, user, athanor, hidden_by)
        main = canvas(view)
        refute Map.has_key?(assigns(view).canvas_deadlines, main.id)

        # Time passes while it is hidden: whatever the shell holds falls due,
        # and none of it is this canvas's. The canvas shown meanwhile, if
        # any, is ready.
        for %{key: {:canvas, _}, state: :live, id: shown} <- opened(view),
            do: canvas_verb!(view, shown, :ready)

        deadlines_pass!(view)
        assert assigns(view).fallbacks == %{}
        assert %{state: :frozen} = canvas(view)

        shown_at = System.monotonic_time(:millisecond)
        show_again!(view, hidden_by)
        assert %{id: id, state: :live, visible: true} = canvas(view)
        assert id == main.id
        assert %{^id => {timer, _token}} = assigns(view).canvas_deadlines

        # Its deadline falls due no sooner than the whole period from its
        # showing, within the clocks' millisecond rounding.
        assert fires_at(timer) >= shown_at + @ready_ms - 2

        deadlines_pass!(view)
        assert %{reason: :not_ready} = fallback(view)
      end

      @tag hidden_by: hidden_by
      test "a canvas hidden by #{hidden_by} that fails before its ready is died: nothing while hidden, it falls back once shown",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor, hidden_by: hidden_by} do
        view = hidden_canvas!(conn, ctx, user, athanor, hidden_by)
        main = canvas(view)
        before = dropped(view)

        canvas_verb!(view, main.id, :failed, %{"stage" => "load"})

        # Hidden, it acts on nothing and is held as it was.
        assert dropped(view) == before
        assert assigns(view).fallbacks == %{}
        assert MapSet.member?(assigns(view).canvas_died, main.id)
        assert %{id: id, state: :frozen} = canvas(view)
        assert id == main.id

        # Shown again, it falls back, as a failure while shown does, its
        # kept version offered.
        show_again!(view, hidden_by)
        assert %{reason: :not_ready, kept: "1.0.0"} = fallback(view)
        assert row(main.id).state == "revoked"
        assert has_element?(view, ~s(#system-layer-desktop-notice button[phx-value-offer="kept"]))
      end
    end

    test "a canvas refused at open falls back", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      # Named as the layout's canvas, but not declared as one.
      tincture!(ctx, "plain-dash")
      layout!(user, athanor, "t:local.plain-dash")
      view = shell!(conn)

      assert %{reason: :not_ready} = fallback(view)
      assert rows() == []
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "a working version refused at its open for anything but its grant falls back", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      # The listed version is a canvas; the working one is not declared as one.
      lay!(ctx, "markets", "1.0.0", %{"entry" => "index.html"}, [
        {"index.html", "<html><head></head><body>markets</body></html>"}
      ])

      canvas!(ctx, "markets", "1.0.1")
      versions!(ctx, "markets", %{working: "1.0.0", kept: "1.0.1"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)

      assert %{reason: :not_ready} = fallback(view)
      assert rows() == []
      assert assigns(view).grant_prompts == %{}
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "trying again opens the canvas as it stands, and one that dies again falls back with the same line",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      render_hook(view, "frame_gone", %{"frame" => main.id})
      line = notice_text(view)
      assert line =~ "Your canvas stopped. Showing the standard one."

      view |> notice("retry") |> render_click()

      assert assigns(view).fallbacks == %{}
      refute has_element?(view, "#system-layer-desktop-notice")
      assert %{reference: %{name: "markets"}, state: :live} = again = canvas(view)
      refute again.id == main.id

      render_hook(view, "frame_gone", %{"frame" => again.id})
      assert %{reason: :gone} = fallback(view)
      assert notice_text(view) == line
    end

    test "restoring the last working one restores it and opens only that canvas",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      canvas!(ctx, "markets", "1.0.1")
      canvas!(ctx, "notes-canvas")
      versions!(ctx, "markets", %{working: "1.0.1", kept: "1.0.0"})
      versions!(ctx, "notes-canvas", %{working: "1.0.0"})

      layout!(user, athanor, "t:local.markets", workspace: "t:local.notes-canvas")
      thread!(ctx, "Work")

      view = shell!(conn)
      assert %{reference: %{version: "1.0.1"}} = main = canvas(view)
      render_hook(view, "frame_gone", %{"frame" => main.id})

      view |> notice("kept") |> render_click()
      settle!(view, fn -> canvas(view) != nil end)

      assert %{working: "1.0.0", kept: "1.0.1"} = versions(ctx, "markets")

      # Restored, the newest version is the kept one: nothing is validated,
      # and only the visible canvas opens, at its working version.
      assert [%{key: {:canvas, "daily"}, state: :live, reference: %{version: "1.0.0"}}] =
               opened(view)

      assert assigns(view).fallbacks == %{}
      refute has_element?(view, "#system-layer-desktop-notice")
    end

    test "the person goes on arranging: a drag leaves the shipped canvas and the window standing, and its save keeps the fallback",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      tincture!(ctx, "app-dash")

      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.app-dash", "window")])
      })

      actor = Sanctum.Context.actor(person(user, athanor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, user.user_id))
      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      assert %{id: shipped_id, reference: %{name: "canvas"}} = canvas(view)
      dash = app_frame(view, "app-dash")

      geometry = %{"x" => 500, "y" => 600, "w" => 4000, "h" => 5000}
      render_hook(view, "frame_move", %{"frame" => dash.id, "geometry" => geometry})
      revision = assigns(view).layout_base.revision
      send(view.pid, :write_layout)
      settle!(view, fn -> assigns(view).layout_base.revision == revision + 1 end)
      assert_receive %Cyfr.Bus.LayoutPublished{}
      _ = render(view)

      assert %{id: ^shipped_id, reference: %{name: "canvas"}} = canvas(view)
      assert %{id: dash_id, placement: {:window, %{x: 500, y: 600}}} = app_frame(view, "app-dash")
      assert dash_id == dash.id
      assert %{reason: :gone} = fallback(view)
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "in the hand the same line is drawn",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      line = notice_text(view)

      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settle!(view, fn -> assigns(view).posture == "hand" end)

      assert %{reason: :gone} = fallback(view)
      assert notice_text(view) == line
    end

    # Where the line stands beside a full app is the canvas proof's to
    # measure (`crash_fallback`, `app_over_canvas`).
    test "in the hand, a full app opens shown while the fallback's line stands",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settle!(view, fn -> assigns(view).posture == "hand" end)
      open!(view, "t:local.app-dash")

      assert %{placement: :full, visible: true} = app_frame(view, "app-dash")
      assert %{reason: :gone} = fallback(view)
      assert has_element?(view, "#system-layer-desktop-notice")
    end

    test "no safe mode is left to ask for: no chip, and the Devices chip stays",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#shell-safe-mode")
      assert has_element?(view, "#shell-devices", "Devices")
      refute render(view) =~ ~r/safe mode/i
    end

    test "the shipped canvas is shown on this glass alone, nothing is written, and it stays until the layout names another canvas",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      shipped = seeded!(ctx)
      tincture!(ctx, "fallback-app")
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      {:ok, %{revision: layout_revision}} = Compendium.layout(person(user, athanor), "desk")

      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      settle!(view, fn -> canvas(view) != nil end)

      assert %{reference: %{name: "canvas", version: ^shipped}, state: :live} = canvas(view)
      assert validation(view) == nil

      assert {:ok, %{revision: ^layout_revision}} =
               Compendium.layout(person(user, athanor), "desk")

      assert {:error, :not_found} =
               Arca.CanvasVersions.get(
                 Sanctum.Context.actor(ctx),
                 Prima.EntryRef.canvas_key("local", "canvas")
               )

      assert %{working: "1.0.0"} = versions(ctx, "markets")

      # A publication that only arranges, the canvas's tincture kept, keeps
      # the shipped canvas: saving a gesture never opens the failed one.
      shipped_id = canvas(view).id
      layout!(user, athanor, "t:local.markets", postures: %{"desk" => posture([])})
      settle!(view, fn -> assigns(view).layout_base.revision == layout_revision + 1 end)
      assert %{id: ^shipped_id, reference: %{name: "canvas"}} = canvas(view)

      # A layout naming another tincture for the canvas lets it go, and
      # that canvas opens; read when a gesture's write meets it as a newer
      # revision, it lets it go all the same.
      canvas!(ctx, "markets-two")
      versions!(ctx, "markets-two", %{working: "1.0.0"})
      open!(view, "t:local.fallback-app")
      layout!(user, athanor, "t:local.markets-two")
      send(view.pid, :write_layout)
      _ = render(view)
      assert assigns(view).pending == []
      assert assigns(view).fallbacks == %{}
      settle!(view, fn -> match?(%{reference: %{name: "markets-two"}}, canvas(view)) end)
      assert row(shipped_id).state == "revoked"
      refute has_element?(view, "#system-layer-desktop-notice")
    end
  end

  describe "the shipped canvas's grant" do
    # The fallback's shipped canvas, shown while its own grant waits for the
    # person. Answers the view, the layout's revision and the refusal shown.
    defp shipped_ungranted!(conn, ctx, user, athanor) do
      shipped_seed!()
      shipped!(ctx)
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      {:ok, %{revision: revision}} = Compendium.layout(person(user, athanor), "desk")

      view = shell!(conn)
      assert %{state: :live, reference: %{name: "markets"}} = markets = canvas(view)
      owner_head!(ctx, "canvas", :needs_consent)
      render_hook(view, "frame_gone", %{"frame" => markets.id})
      settle!(view, fn -> canvas(view) != nil end)

      assert %{reference: %{name: "canvas"}, state: :refused, refusal: :ungranted} =
               refused = canvas(view)

      {view, revision, refused}
    end

    test "refused for want of its grant, it asks for t:local.canvas's grant; confirmed, the shipped canvas opens live and nothing is written",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      {view, revision, refused} = shipped_ungranted!(conn, ctx, user, athanor)

      html = render(view)
      assert html =~ "Grant canvas"
      refute html =~ "Grant markets"

      shipped_ref = "t:local.canvas:" <> seed_manifest()["version"]

      assert [{_prompt, {{:activation, "daily"}, ^shipped_ref}}] =
               Map.to_list(assigns(view).grant_prompts)

      view
      |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
      |> render_click()

      wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

      assert %{reference: %{name: "canvas"}, state: :live} = live = canvas(view)
      refute live.id == refused.id
      assert row(live.id).state == "active"
      assert Map.has_key?(assigns(view).fallbacks, "daily")
      assert {:ok, %{revision: ^revision}} = Compendium.layout(person(user, athanor), "desk")

      assert {:error, :not_found} =
               Arca.CanvasVersions.get(
                 Sanctum.Context.actor(ctx),
                 Prima.EntryRef.canvas_key("local", "canvas")
               )

      assert %{working: "1.0.0"} = versions(ctx, "markets")
    end

    test "dismissed, the shipped canvas's refusal stays", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      {view, _revision, refused} = shipped_ungranted!(conn, ctx, user, athanor)

      dismiss!(view)

      assert assigns(view).grant_prompts == %{}
      assert canvas(view) == refused
      assert Map.has_key?(assigns(view).fallbacks, "daily")
      refute render(view) =~ ~s(data-kind="grant")
    end
  end

  describe "a layout change whose read fails" do
    test "keeps the canvas's refusal, and draws the layout note once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      owner_head!(ctx, :needs_consent)
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :refused, refusal: :ungranted} = refused = canvas(view)
      dismiss!(view)
      assert canvas(view) == refused

      break_layout!(ctx, user, athanor)
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 1 end)

      assert canvas(view) == refused
      assert render(view) =~ ~s(data-tincture-state=)
      assert assigns(view).fallbacks == %{}
      assert assigns(view).grant_prompts == %{}
      refute render(view) =~ ~s(id="shell-picker")
    end

    test "keeps the shipped canvas a fallback shows, and draws the layout note once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      shipped_seed!()
      shipped!(ctx)
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      settle!(view, fn -> canvas(view) != nil end)
      assert %{reference: %{name: "canvas"}, state: :live} = shipped = canvas(view)

      break_layout!(ctx, user, athanor)
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 1 end)

      assert canvas(view) == shipped
      assert row(shipped.id).state == "active"
      assert Map.has_key?(assigns(view).fallbacks, "daily")
      refute render(view) =~ ~s(id="shell-picker")
    end

    test "keeps the live canvas, and draws the layout note once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      assert %{state: :live} = live = canvas(view)

      break_layout!(ctx, user, athanor)
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 1 end)

      assert canvas(view) == live
      assert row(live.id).state == "active"
    end

    test "at mount, with nothing shown, draws the picker and the layout note once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      break_layout!(ctx, user, athanor)

      view = shell!(conn)

      assert assigns(view).showing == :none
      assert opened(view) == []
      assert render(view) =~ ~s(id="shell-picker")
      assert layout_notes(view) == 1
    end

    test "a change whose read failed before the fallback does not drop the shipped canvas shown after it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      shipped_seed!()
      shipped!(ctx)
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")

      view = shell!(conn)
      assert %{state: :live, reference: %{name: "markets"}} = canvas(view)

      # A layout published whose read fails; then the store answers again.
      digest = layout_digest(ctx, user)
      break_layout!(ctx, user, athanor)
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 1 end)
      assert %{state: :live, reference: %{name: "markets"}} = canvas(view)
      mend_layout!(ctx, user, athanor, digest)

      # Only then the canvas's frame dies, and the shipped canvas shows.
      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})
      settle!(view, fn -> canvas(view) != nil end)
      assert %{reference: %{name: "canvas"}, state: :live} = shipped = canvas(view)

      # The change still waiting is read at last, keeping the canvas's
      # tincture: the shipped canvas stays.
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 0 end)
      assert canvas(view) == shipped
      assert Map.has_key?(assigns(view).fallbacks, "daily")
    end
  end

  describe "arranging" do
    @moved %{"x" => 500, "y" => 600, "w" => 4000, "h" => 5000}

    setup %{ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      tincture!(ctx, "side-dash")
      tincture!(ctx, "loose-dash")

      placed =
        posture([
          app("t:local.app-dash", "window", 0),
          app("t:local.side-dash", "tile", 1)
        ])

      work = two_canvases!(ctx, user, athanor, %{"desk" => placed, "hand" => placed})

      actor = Sanctum.Context.actor(person(user, athanor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.layouts(actor, user.user_id))
      {:ok, work: work}
    end

    defp app_frame(view, name),
      do: Frames.get(frames(view), {:app, "daily", "t:local.#{name}"})

    # A settled gesture as the canvas hook sends it, which nothing answers.
    defp gesture!(view, event, params), do: render_hook(view, event, params)

    defp written!(view) do
      send(view.pid, :write_layout)
      _ = render(view)
    end

    defp stored(user, athanor) do
      {:ok, layout} = Compendium.layout(person(user, athanor), "desk")
      layout
    end

    defp stored_app(user, athanor, name) do
      %{arrangement: apps} = stored(user, athanor)
      Enum.find(apps, &(&1.tincture == "t:local.#{name}"))
    end

    defp identity(frame), do: Map.take(frame, [:id, :credential_id, :src])

    test "a settled move writes exactly one edit, at the revision read, and the next reload keeps the view",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      assert %{revision: 1} = stored(user, athanor)
      dash = app_frame(view, "app-dash")
      assert %{placement: {:window, _}, state: :live} = dash

      gesture!(view, "frame_move", %{"frame" => dash.id, "geometry" => @moved})

      gesture!(view, "frame_resize", %{
        "frame" => app_frame(view, "side-dash").id,
        "share" => 3500
      })

      # Made at once on the frames, before any write.
      moved = %{x: 500, y: 600, w: 4000, h: 5000}
      assert %{placement: {:window, ^moved}} = app_frame(view, "app-dash")
      assert identity(app_frame(view, "app-dash")) == identity(dash)
      assert %{revision: 1} = stored(user, athanor)
      refute_received %Cyfr.Bus.LayoutPublished{}

      written!(view)
      # A second wake finds nothing left to write.
      written!(view)

      assert %{revision: 2} = stored(user, athanor)
      assert %{placement: :window, geometry: ^moved} = stored_app(user, athanor, "app-dash")
      assert %{placement: :tile, share: 3500} = stored_app(user, athanor, "side-dash")
      assert_receive %Cyfr.Bus.LayoutPublished{revision: 2}
      refute_received %Cyfr.Bus.LayoutPublished{}
      assert assigns(view).pending == []
      assert assigns(view).layout_base.revision == 2

      # Its own announcement read back changes nothing it holds.
      settle!(view, fn -> assigns(view).layout_changed == false end)
      assert identity(app_frame(view, "app-dash")) == identity(dash)
      assert row(dash.id).state == "active"

      # Another shell of the person opens the frames where they were left.
      again = shell!(conn)
      assert %{placement: {:window, ^moved}} = app_frame(again, "app-dash")
      assert %{placement: {:tile, :right, 3500}} = app_frame(again, "side-dash")
    end

    test "a frame keeps its id and credential through a move, a resize, a raise, a tile and a full",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      render_hook(view, "frame_handshake", %{"frame" => dash.id})
      assert_reply(view, %{"credential" => bearer})

      for {event, params} <- [
            {"frame_move", %{"geometry" => @moved}},
            {"frame_resize", %{"geometry" => %{@moved | "w" => 9000}}},
            {"frame_raise", %{}},
            {"frame_tile", %{"side" => "left", "share" => 2000}},
            {"frame_full", %{}}
          ] do
        gesture!(view, event, Map.put(params, "frame", dash.id))
        assert identity(app_frame(view, "app-dash")) == identity(dash), event
      end

      assert %{placement: :full, visible: true} = app_frame(view, "app-dash")
      assert %{key: {:app, "daily", "t:local.app-dash"}} = Frames.active(frames(view))
      assert {:ok, _} = verify(bearer)

      written!(view)
      assert %{placement: :full, order: 1} = stored_app(user, athanor, "app-dash")
    end

    test "minimise, restore, close and open follow the layout, and each tells the canvas what is open",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      main = canvas(view)
      _ = handshake!(view, main.id)
      main_id = main.id
      assert_push_event(view, "canvas_installed", %{frame: ^main_id})
      dash = app_frame(view, "app-dash")

      gesture!(view, "frame_minimise", %{"frame" => dash.id})
      assert %{minimised: true, visible: false} = app_frame(view, "app-dash")
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: installed})
      assert %{open: true} = Enum.find(installed, &(&1.name == "app-dash"))

      gesture!(view, "app_restore", %{"ref" => "t:local.app-dash"})
      assert %{minimised: false, visible: true} = app_frame(view, "app-dash")
      assert identity(app_frame(view, "app-dash")) == identity(dash)
      assert_push_event(view, "canvas_installed", %{frame: ^main_id})

      gesture!(view, "frame_close", %{"frame" => dash.id})
      assert app_frame(view, "app-dash") == nil
      assert row(dash.id).state == "revoked"
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: installed})
      assert %{open: false} = Enum.find(installed, &(&1.name == "app-dash"))

      open!(view, "t:local.loose-dash")
      assert %{placement: {:window, _}, visible: true} = app_frame(view, "loose-dash")
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: installed})
      assert %{open: true} = Enum.find(installed, &(&1.name == "loose-dash"))

      written!(view)
      assert stored_app(user, athanor, "app-dash") == nil
      assert %{placement: :window, order: 1} = stored_app(user, athanor, "loose-dash")
    end

    test "a gesture outside its bounds, on a frame not held or on a hidden canvas is refused and changes nothing",
         %{conn: conn, user: user, athanor: athanor, work: work} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      side = app_frame(view, "side-dash")
      before = frames(view)

      for {event, params} <- [
            {"frame_move", %{"frame" => "frm_nobody_held", "geometry" => @moved}},
            {"frame_move", %{"frame" => dash.id, "geometry" => %{@moved | "x" => 10_001}}},
            {"frame_move", %{"frame" => dash.id, "geometry" => %{@moved | "w" => 0}}},
            {"frame_move", %{"frame" => dash.id, "geometry" => %{@moved | "h" => 2.5}}},
            {"frame_resize", %{"frame" => side.id, "share" => 0}},
            {"frame_resize", %{"frame" => side.id, "share" => 10_001}},
            {"frame_tile", %{"frame" => dash.id, "share" => 2000}},
            {"frame_tile", %{"frame" => dash.id, "side" => "top", "share" => 2000}},
            {"frame_raise", %{"frame" => canvas(view).id}},
            {"app_restore", %{"ref" => "t:local.nobody"}},
            {"app_restore", %{"ref" => "t:local.loose-dash"}}
          ] do
        gesture!(view, event, params)
        assert frames(view) == before, inspect({event, params})
        assert assigns(view).pending == [], inspect({event, params})
      end

      # An app of a canvas the glass no longer shows is not arranged.
      render_hook(view, "switch_canvas", %{"canvas" => work})
      hidden = app_frame(view, "app-dash")
      gesture!(view, "frame_raise", %{"frame" => dash.id})
      assert app_frame(view, "app-dash") == hidden
      assert assigns(view).pending == []

      written!(view)
      assert %{revision: 1} = stored(user, athanor)
    end

    test "a write refused for a newer revision reloads and makes again the gestures that still apply",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      side = app_frame(view, "side-dash")

      gesture!(view, "frame_move", %{"frame" => dash.id, "geometry" => @moved})

      gesture!(view, "frame_minimise", %{"frame" => side.id})

      # Another screen of the person arranges meanwhile: it closes the tile
      # and opens another app.
      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{
          "desk" =>
            posture([
              app("t:local.app-dash", "window", 0),
              app("t:local.loose-dash", "tile", 1)
            ])
        }
      )

      assert_receive %Cyfr.Bus.LayoutPublished{revision: 2}
      # The view keeps its gestures while they wait: its read leaves them.
      _ = render(view)
      assert %{placement: {:window, %{x: 500}}} = app_frame(view, "app-dash")

      written!(view)

      assert %{revision: 3} = stored(user, athanor)

      assert %{placement: :window, geometry: %{x: 500, y: 600}} =
               stored_app(user, athanor, "app-dash")

      assert %{placement: :tile} = stored_app(user, athanor, "loose-dash")
      # The tile the other screen closed is not brought back by its minimise.
      assert stored_app(user, athanor, "side-dash") == nil
      assert app_frame(view, "side-dash") == nil
      assert identity(app_frame(view, "app-dash")) == identity(dash)
      assert assigns(view).pending == []
    end

    test "an app raised or reopened while another is full is brought forward, and the full one waits hidden",
         %{conn: conn} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      gesture!(view, "frame_full", %{"frame" => dash.id})
      assert %{key: {:app, "daily", "t:local.app-dash"}} = Frames.active(frames(view))
      assert %{visible: false} = app_frame(view, "side-dash")

      # From the shelf, the canvas being hidden under the full app.
      gesture!(view, "app_restore", %{"ref" => "t:local.side-dash"})
      assert Frames.active(frames(view)) == nil
      assert %{visible: true, state: :live} = app_frame(view, "side-dash")
      assert %{visible: false, placement: :full} = app_frame(view, "app-dash")
      assert %{state: :live, visible: true} = canvas(view)

      gesture!(view, "frame_raise", %{"frame" => dash.id})
      assert %{key: {:app, "daily", "t:local.app-dash"}} = Frames.active(frames(view))
    end

    test "windows stack by their rank, distinct whatever orders the layout holds",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)

      z = fn name ->
        html = render(view)
        frame = app_frame(view, name)
        [tag] = Regex.run(~r/<div[^>]*data-canvas-frame="#{frame.id}"[^>]*>/, html)
        [_, z] = Regex.run(~r/z-index: ([0-9]+)/, tag)
        String.to_integer(z)
      end

      for {a, b} <- [{100, 200}, {300, 200}] do
        layout!(user, athanor, "t:local.markets",
          workspace: "t:local.notes-canvas",
          postures: %{
            "desk" =>
              posture([
                app("t:local.app-dash", "window", a),
                app("t:local.side-dash", "window", b)
              ])
          }
        )

        settle!(view, fn -> app_frame(view, "app-dash").stack == a end)
      end

      assert {z.("side-dash"), z.("app-dash")} == {30, 31}
    end

    test "an app that closes itself is closed on the layout and stays closed after another gesture",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      side = app_frame(view, "side-dash")

      render_hook(view, "frame_verb", %{
        "frame" => dash.id,
        "message" => Prima.TinctureWire.shell_message(:close, dash.id)
      })

      assert app_frame(view, "app-dash") == nil
      assert row(dash.id).state == "revoked"

      gesture!(view, "frame_move", %{"frame" => side.id, "geometry" => @moved})

      assert app_frame(view, "app-dash") == nil

      written!(view)
      assert stored_app(user, athanor, "app-dash") == nil
      assert %{placement: :window} = stored_app(user, athanor, "side-dash")
    end

    test "each canvas is told the apps open over it, a hidden one included",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor, work: work} do
      view = shell!(conn)
      main = canvas(view)
      main_id = main.id
      _ = handshake!(view, main_id)
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: first})
      assert %{open: true} = Enum.find(first, &(&1.name == "app-dash"))

      render_hook(view, "switch_canvas", %{"canvas" => work})
      work_id = canvas(view, work).id
      _ = handshake!(view, work_id)
      assert_push_event(view, "canvas_installed", %{frame: ^work_id, tinctures: told})
      assert %{open: false} = Enum.find(told, &(&1.name == "app-dash"))

      open!(view, "t:local.loose-dash")
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: hidden})
      assert %{open: true} = Enum.find(hidden, &(&1.name == "app-dash"))
      assert %{open: false} = Enum.find(hidden, &(&1.name == "loose-dash"))
      assert_push_event(view, "canvas_installed", %{frame: ^work_id, tinctures: shown})
      assert %{open: false} = Enum.find(shown, &(&1.name == "app-dash"))
      assert %{open: true} = Enum.find(shown, &(&1.name == "loose-dash"))

      # The app opened over the workspace thread is that thread's: written
      # to its own arrangement, the layout left as it was.
      written!(view)
      assert %{revision: 1} = stored(user, athanor)

      assert {:ok, %{revision: 1, arrangement: %{postures: %{"desk" => %{apps: [loose]}}}}} =
               Arca.ThreadArrangements.get(Sanctum.Context.actor(ctx), work)

      assert loose.tincture == "t:local.loose-dash"
    end

    test "a publication from elsewhere tells each held canvas its open apps again",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      main_id = canvas(view).id
      _ = handshake!(view, main_id)
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: initial})
      assert %{open: false} = Enum.find(initial, &(&1.name == "loose-dash"))

      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{
          "desk" =>
            posture([
              app("t:local.app-dash", "window", 0),
              app("t:local.side-dash", "tile", 1),
              app("t:local.loose-dash", "window", 2)
            ])
        }
      )

      settle!(view, fn ->
        assigns(view).layout_base.revision == 2 and app_frame(view, "loose-dash") != nil
      end)

      assert app_frame(view, "loose-dash").visible
      assert canvas(view).id == main_id
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: later})
      assert %{open: true} = Enum.find(later, &(&1.name == "loose-dash"))
    end

    test "a change of posture tells the canvas its open apps again",
         %{conn: conn, user: user, athanor: athanor} do
      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{
          "desk" => posture([app("t:local.app-dash", "window", 0)]),
          "hand" => posture([])
        }
      )

      view = shell!(conn)
      main_id = canvas(view).id
      _ = handshake!(view, main_id)
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: initial})
      assert %{open: true} = Enum.find(initial, &(&1.name == "app-dash"))

      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})

      settle!(view, fn ->
        assigns(view).posture == "hand" and app_frame(view, "app-dash") == nil
      end)

      assert canvas(view).id == main_id
      assert_push_event(view, "canvas_installed", %{frame: ^main_id, tinctures: later})
      assert %{open: false} = Enum.find(later, &(&1.name == "app-dash"))
    end

    # That the switcher stays above the topmost is the canvas proof's to
    # measure (`window_drag`).
    test "the topmost of many windows is shown, held to the apps' area",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      apps =
        for n <- 1..27 do
          name = "many-#{n}"
          tincture!(ctx, name)

          app("t:local.#{name}", "window", n)
          |> Map.put("geometry", %{"x" => 0, "y" => 0, "w" => 10_000, "h" => 10_000})
        end

      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{"desk" => posture(apps)}
      )

      view = shell!(conn)
      canvas_verb!(view, canvas(view).id, :ready)
      top = app_frame(view, "many-27")
      assert top.visible
      assert Enum.count(opened(view), &match?(%{key: {:app, "daily", _}}, &1)) == 27

      html = render(view)
      [tag] = Regex.run(~r/<div[^>]*data-canvas-frame="#{top.id}"[^>]*>/, html)
      assert tag =~ "left: 0.00%; top: 0.00%; width: 100.00%; height: 100.00%;"
    end

    test "a write the store cannot answer is tried five more times, then let go: the saved arrangement is back and later publications are followed",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      dash = app_frame(view, "app-dash")
      saved = dash.placement

      gesture!(view, "frame_move", %{"frame" => dash.id, "geometry" => @moved})

      Process.cancel_timer(assigns(view).write_timer)

      # The store refuses every write while its root is a file.
      {:local, original} = Application.fetch_env!(:arca, :test_storage)
      blocked = Path.join(original, "arrange-blocked-#{System.unique_integer([:positive])}")
      File.write!(blocked, "not a directory")

      Prima.Test.Env.with_app_env(:arca, :test_storage, {:local, blocked}, fn ->
        for attempt <- 1..5 do
          written!(view)
          assert assigns(view).pending != [], "attempt #{attempt}"
          assert is_reference(assigns(view).write_timer), "attempt #{attempt}"
          Process.cancel_timer(assigns(view).write_timer)
        end

        written!(view)
      end)

      File.rm(blocked)
      assert assigns(view).pending == []
      assert assigns(view).write_timer == nil
      assert %{placement: ^saved} = app_frame(view, "app-dash")
      assert identity(app_frame(view, "app-dash")) == identity(dash)
      assert render(view) =~ "Your arrangement could not be saved"

      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{
          "desk" => posture([app("t:local.app-dash", "tile", 0)])
        }
      )

      settle!(view, fn -> assigns(view).layout_base.revision == 2 end)
      assert %{placement: {:tile, :right, 2500}} = app_frame(view, "app-dash")
      assert app_frame(view, "side-dash") == nil
    end

    test "a window opened just before a switch is saved though another screen published meanwhile",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      open!(view, "t:local.loose-dash")
      assert %{placement: {:window, geometry}} = app_frame(view, "loose-dash")
      Process.cancel_timer(assigns(view).write_timer)
      assert assigns(view).pending != []
      revision = assigns(view).layout_base.revision

      # Another screen publishes before the save: the view still holds the
      # revision it read.
      layout!(user, athanor, "t:local.markets",
        workspace: "t:local.notes-canvas",
        postures: %{
          "desk" =>
            posture([
              app("t:local.app-dash", "window", 0),
              app("t:local.side-dash", "tile", 1)
            ])
        }
      )

      assert stored(user, athanor).revision == revision + 1
      assert assigns(view).layout_base.revision == revision

      # The document ends.
      # The test hears the view's end as a message, not as its own.
      Process.flag(:trap_exit, true)
      GenServer.stop(view.pid, {:shutdown, :closed})

      # Written once more on the newer layout, the other screen's apps kept.
      assert %{revision: written} = stored(user, athanor)
      assert written == revision + 2
      assert %{placement: :window, geometry: ^geometry} = stored_app(user, athanor, "loose-dash")
      assert %{placement: :tile} = stored_app(user, athanor, "side-dash")
    end

    test "a window survives a reload of the document, even inside the write window",
         %{conn: conn, user: user, athanor: athanor} do
      view = shell!(conn)
      open!(view, "t:local.loose-dash")
      assert %{placement: {:window, geometry}, id: first_id} = app_frame(view, "loose-dash")
      assert assigns(view).pending != []

      # The document ends, and the desktop with it.
      # The test hears the view's end as a message, not as its own.
      Process.flag(:trap_exit, true)
      GenServer.stop(view.pid, {:shutdown, :closed})
      assert row(first_id).state == "revoked"
      assert %{placement: :window, geometry: ^geometry} = stored_app(user, athanor, "loose-dash")

      again = shell!(conn)

      assert %{placement: {:window, ^geometry}, state: :live, id: id} =
               app_frame(again, "loose-dash")

      assert id != first_id
    end

    test "in the hand every app shows full in stacking order, and a placement gesture is refused",
         %{conn: conn} do
      view = shell!(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settle!(view, fn -> assigns(view).posture == "hand" end)

      dash = app_frame(view, "app-dash")

      gesture!(view, "frame_tile", %{"frame" => dash.id, "side" => "left", "share" => 2000})
      assert %{placement: :full} = app_frame(view, "app-dash")
      assert assigns(view).pending == []

      gesture!(view, "frame_raise", %{"frame" => dash.id})
      assert %{placement: :full, visible: true} = app_frame(view, "app-dash")
      assert %{placement: :full, visible: false} = app_frame(view, "side-dash")
    end
  end

  describe "a canvas's failure after it reported ready" do
    test "changes nothing while it is shown", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      canvas_verb!(view, main.id, :ready)

      canvas_verb!(view, main.id, :failed, %{"stage" => "runtime"})

      assert assigns(view).fallbacks == %{}
      assert %{id: id, state: :live} = canvas(view)
      assert id == main.id
    end

    test "changes nothing while it is hidden, nor once it is shown again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main = canvas(view)
      canvas_verb!(view, main.id, :ready)
      render_hook(view, "switch_canvas", %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      canvas_verb!(view, main.id, :failed, %{"stage" => "runtime"})
      refute MapSet.member?(assigns(view).canvas_died, main.id)

      render_hook(view, "switch_canvas", %{"canvas" => "daily"})
      assert assigns(view).fallbacks == %{}
      assert %{id: id, state: :live} = canvas(view)
      assert id == main.id
    end
  end

  defp person_of(view), do: assigns(view).context

  # The system layer's dismissal of the prompt in front.
  defp dismiss!(view) do
    view
    |> element(~s(#system-layer-desktop-dialog button[phx-click="dismiss"]))
    |> render_click()

    _ = render(view)
  end

  describe "the playground" do
    @declared %{"x" => 6000, "y" => 500, "w" => 3500, "h" => 6000}
    @page ~s(<!doctype html><p id="made">Aqua made this</p>)

    # A canvas that declares the playground's window, as the daily thread's.
    defp playground_canvas!(ctx, user, athanor, declared \\ @declared) do
      desktop = %{"data" => ["runs.changes"], "playground" => declared}
      canvas!(ctx, "play-canvas", "1.0.0", desktop)
      versions!(ctx, "play-canvas", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.play-canvas")
    end

    defp page_path(thread), do: Enum.join(Prima.TinctureUrl.playground_file(thread), "/")

    # The page written as Aqua's files hand writes it; the bridge
    # announces the write on the athanor's files topic.
    defp page!(ctx, thread, content) do
      {:ok, _} = Arca.Files.write(Sanctum.Context.actor(ctx), page_path(thread), content)
    end

    defp playground_id(view) do
      case playground_tag(render(view)) do
        nil -> nil
        tag -> attribute(tag, "id")
      end
    end

    defp playground_tag(html) do
      case Regex.run(~r/<iframe[^>]*id="canvas-playground-\d+"[^>]*>/, html) do
        [tag] -> tag
        nil -> nil
      end
    end

    test "opens where the canvas declares it, its page under its own credential, with no bridge",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      page!(ctx, "daily", @page)
      view = shell!(conn)

      html = render(view)
      assert html =~ ~s(id="canvas-playground")
      assert html =~ ~s(data-canvas-frame="playground")
      assert html =~ ~s(data-canvas-geometry="6000 500 3500 6000")

      tag = playground_tag(html)
      assert attribute(tag, "id") == "canvas-playground-0"
      assert attribute(tag, "sandbox") == "allow-scripts"
      assert "/_p/v1/" <> _ = src = attribute(tag, "src")

      # No bridge: no hook, no frame id or kind, nothing the shell holds.
      for name <- ~w(phx-hook data-frame-id data-frame-kind allow),
          do: assert(attribute(tag, name) == nil, name)

      refute Enum.any?(opened(view), &(&1.src == src))
      render_hook(view, "frame_handshake", %{"frame" => "canvas-playground-0"})
      assert_reply(view, %{error: _})

      # The page's address serves the page under its policy.
      served = get(build_conn(), src)
      assert {served.status, served.resp_body} == {200, @page}
      assert [policy] = get_resp_header(served, "content-security-policy")
      assert policy =~ "connect-src 'none'"
    end

    test "is drawn only while the canvas declares it and the thread has its page; each write " <>
           "loads it once more, and its removal takes the window",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      view = shell!(conn)
      refute render(view) =~ ~s(id="canvas-playground")

      page!(ctx, "daily", @page)
      settle!(view, fn -> playground_id(view) == "canvas-playground-0" end)

      page!(ctx, "daily", "<p>rewritten")
      settle!(view, fn -> playground_id(view) == "canvas-playground-1" end)
      tag = playground_tag(render(view))
      assert get(build_conn(), attribute(tag, "src")).resp_body == "<p>rewritten"

      # A write of another file, or of another thread's page, reloads
      # nothing, and no credential is minted for a page not drawn.
      other = Prima.UUID7.generate_id("thread")
      page!(ctx, other, "<p>theirs")

      {:ok, _} =
        Arca.Files.write(Sanctum.Context.actor(ctx), "data/playground/daily/notes.html", "x")

      assert attribute(playground_tag(render(view)), "id") == "canvas-playground-1"

      # The folder deleted whole, which the bridge announces by its path.
      {:ok, _} = Arca.Files.delete(Sanctum.Context.actor(ctx), "data/playground")
      settle!(view, fn -> playground_id(view) == nil end)
      refute render(view) =~ ~s(id="canvas-playground")
      # The bridge announces in order, so the other page's write was read.
      refute Map.has_key?(assigns(view).playground_pages, other)
    end

    test "a shared pick draws the daily canvas with no playground window; a layout read and " <>
           "a page's close keep the pick, and previous returns to the thread before",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      page!(ctx, "daily", @page)

      {:ok, team} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), user.user_id, "Team")

      view = shell!(conn)
      settle!(view, fn -> playground_id(view) == "canvas-playground-0" end)
      daily = canvas(view).id

      render_hook(view, "switch_canvas", %{"canvas" => team.id})
      assert assigns(view).shown == team.id
      assert %{id: ^daily, visible: true} = canvas(view)
      refute render(view) =~ ~s(id="canvas-playground")
      refute Map.has_key?(assigns(view).playground_pages, team.id)

      # The layout read again, and a page closing over the canvas: the pick
      # stays, the daily thread's canvas drawn under it.
      published!(view, ctx, user)
      settle!(view, fn -> assigns(view).layout_changed == false end)
      assert assigns(view).shown == team.id
      refute render(view) =~ ~s(id="canvas-playground")

      render_hook(view, "show_canvas", %{})
      assert assigns(view).shown == team.id
      assert %{id: ^daily, visible: true} = canvas(view)

      # The thread before it.
      send(view.pid, {:show_thread, "previous"})
      settle!(view, fn -> assigns(view).shown == "daily" end)
      assert assigns(view).previous == team.id
      settle!(view, fn -> playground_id(view) != nil end)
    end

    test "a canvas that declares none draws no window, whatever page stands",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      page!(ctx, "daily", @page)
      view = shell!(conn)

      refute render(view) =~ ~s(id="canvas-playground")
      assert assigns(view).playground_pages["daily"]
    end

    # A view is a window: the shell draws one only in a window's box, so an
    # edit placing the playground full is refused and the shell that mounts
    # after it draws the window where the canvas declares it.
    test "a layout edit placing the playground full is refused, and the shell mounts after it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      page!(ctx, "daily", @page)
      person = person(user, athanor)
      {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(person)

      edited =
        Compendium.Providers.Layout.handle("layout", person, %{
          "action" => "edit",
          "document" => %{
            "version" => 4,
            "daily" => "t:local.play-canvas",
            "workspace" => "t:local.play-canvas",
            "postures" => %{},
            "playground" => %{"placement" => "full", "order" => 0, "minimised" => false}
          },
          "revision" => revision
        })

      view = shell!(conn)
      assert render(view) =~ ~s(data-canvas-geometry="6000 500 3500 6000")
      assert {:error, {:invalid_argument, said}} = edited
      assert said =~ "the layout's playground: the placement must be window"
    end

    test "is moved, resized, minimised and restored as the person's, written to the layout",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      page!(ctx, "daily", @page)
      view = shell!(conn)
      moved = %{"x" => 1000, "y" => 1200, "w" => 4000, "h" => 3000}

      render_hook(view, "frame_move", %{"frame" => "playground", "geometry" => moved})

      render_hook(view, "frame_resize", %{
        "frame" => "playground",
        "geometry" => %{moved | "w" => 4500}
      })

      assert render(view) =~ ~s(data-canvas-geometry="1000 1200 4500 3000")

      render_hook(view, "frame_minimise", %{"frame" => "playground"})
      html = render(view)
      assert html =~ ~s(data-canvas-shelf-app="playground")

      render_hook(view, "app_restore", %{"ref" => "playground"})
      refute render(view) =~ ~s(data-canvas-shelf-app="playground")

      send(view.pid, :write_layout)
      _ = render(view)

      {:ok, %{document: stored}} = Compendium.layout(person(user, athanor), "desk")

      assert stored.playground == %{
               placement: :window,
               order: 0,
               geometry: %{x: 1000, y: 1200, w: 4500, h: 3000},
               side: nil,
               share: nil,
               minimised: false
             }

      # A window the canvas places is a window the shell holds: its
      # tile, full and close are refused, and nothing is written for them.
      for event <- ~w(frame_full frame_close frame_raise) do
        render_hook(view, event, %{"frame" => "playground"})
      end

      assert assigns(view).pending == []
    end
  end
end
