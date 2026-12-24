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

    digest = Prima.Digest.sha256(:erlang.term_to_binary({name, version, files}))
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

  # A canvas version.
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

    {:ok, _} = Arca.EntryStorage.delete_entry(actor, name, version, "local", "t")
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
  # change announced. Its work is done first, as the product does it: a
  # turn the person's line starts reports Done and ends.
  defp archive!(view, ctx, id) do
    :ok = done!(ctx, id)

    assert {:ok, {:turn, _}} = Arca.TurnStorage.workspace_cause(Sanctum.Context.actor(ctx), id)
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
      authenticated: true,
      via: :screen
    )
  end

  # A person's name as another person reads it.
  defp named(%{user_id: user_id}),
    do: Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), user_id)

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

  # A press of the shown window's Close, which names that window.
  defp close_active!(view),
    do: render_click(view, "close_active_tincture", %{"frame" => Frames.active(frames(view)).id})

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

  # A publication the view holds taken: it asks the canvas to read the
  # layout again, the canvas reads it and hands the read to the shell, each
  # a message of the view's own, so the third render follows the read.
  defp read_back!(view), do: for(_ <- 1..3, do: render(view))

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
      :switch -> Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      :full_frame -> canvas_verb!(view, main.id, :open, %{"ref" => "t:local.app-dash"})
    end

    assert %{state: :frozen, visible: false} = canvas(view)
    view
  end

  # The hidden daily canvas shown again as `hidden_canvas!/5` hid it.
  defp show_again!(view, :switch),
    do: Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})

  defp show_again!(view, :full_frame), do: close_active!(view)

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
                   "appearance" => Prism.Appearance.block(%{}, "dark"),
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

      close_active!(view)
      assert %{id: ^id, state: :live, visible: true} = canvas(view)
      assert row(id).state == "active"
    end

    test "a shown full frame takes the canvas under it out of reach, and only that: the strip stays",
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

      # The full frame and its capsule, the dock, the system layer and
      # the strip, the one nested panel's, stay reachable.
      refute has_element?(view, ~s([data-canvas-place="full"][inert]))
      refute has_element?(view, ~s([inert] button[phx-click="close_active_tincture"]))

      for reachable <-
            ~w(#canvas-dock #system-layer-desktop #aqua-strip #aqua-panel) do
        assert has_element?(view, reachable), reachable
        refute has_element?(view, "[inert] #{reachable}"), reachable
        refute has_element?(view, "#{reachable}[inert]"), reachable
      end

      refute has_element?(view, "#chat-overlay")

      close_active!(view)
      refute has_element?(view, ~s([data-canvas-place="canvas"][inert]))
    end

    # Where it stands, from the screen's top to the dock's top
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => fresh})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => ghost})
      assert %{state: :frozen} = canvas(view)
      assert has_element?(view, "#shell-picker")
      drawn = shell_children(view)
      assert ["canvas" | _] = drawn
      assert List.last(drawn) == "shell-picker"
      assert List.delete(drawn, "shell-picker") == without

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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

  describe "a row of what was opened" do
    # What cuts a canvas off leaves a trace: each frame the shell opens is
    # a row of the person's Activities, the canvas's and a tincture's.
    test "the canvas and a tincture opened from it each leave a row naming the tincture",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      canvas_id = canvas(view).id
      open!(view, "t:local.app-dash")
      app_id = app_frame(view, "app-dash").id

      opened =
        Arca.Repo.all(
          from(d in Arca.Schemas.DecisionLog,
            where: d.athanor_id == ^athanor.id and d.tool == "tincture",
            order_by: [asc: d.inserted_at]
          )
        )

      assert [canvas_row] = Enum.filter(opened, &(&1.action == "canvas"))
      assert [app_row] = Enum.filter(opened, &(&1.action == "open"))

      for row <- [canvas_row, app_row] do
        assert %{admission: "admitted", completion: "succeeded", user_id: user_id} = row
        assert user_id == user.user_id
      end

      inputs =
        for row <- [canvas_row, app_row],
            do: Arca.Repo.get(Arca.Schemas.CallLog, row.call_id).input

      assert Enum.at(inputs, 0) =~ canvas_id
      assert Enum.at(inputs, 1) =~ "t:local.app-dash"
      assert Enum.at(inputs, 1) =~ app_id
    end
  end

  describe "a row of a canvas opened again" do
    # The shell's reopening of a denied canvas opens it by its own path,
    # so it leaves its row as any canvas's open does.
    test "a denied canvas the shell opens again leaves a second canvas row",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main_id = canvas(view).id

      canvas_rows = fn ->
        Arca.Repo.all(
          from(d in Arca.Schemas.DecisionLog,
            where: d.athanor_id == ^athanor.id and d.tool == "tincture" and d.action == "canvas",
            select: d.call_id
          )
        )
      end

      assert [_first] = canvas_rows.()
      canvas_verb!(view, main_id, :denied)
      refute canvas(view).id == main_id
      assert [_, _] = canvas_rows.()
    end
  end

  describe "a canvas opened again" do
    # The frame credential row of frame `frame_id` run out, as one whose
    # renewal came late.
    defp ran_out!(frame_id) do
      {1, _} =
        Arca.Repo.update_all(
          from(f in Arca.Schemas.FrameCredential, where: f.frame_id == ^frame_id),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1)]
        )
    end

    test "a shown canvas whose renewal finds its credential run out is opened again, by itself",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      %{id: main_id, deadline: deadline} = canvas(view)
      handshake!(view, main_id)
      ran_out!(main_id)

      assert %{^main_id => {timer, token}} = assigns(view).renewals
      Process.cancel_timer(timer)
      send(view.pid, {:frame_renewal, main_id, deadline, token})
      _ = render(view)

      assert %{id: again, state: :live} = canvas(view)
      refute again == main_id
      assert row(main_id).state == "revoked"
      assert row(again).state == "active"
    end

    test "a canvas whose credential lives shorter than a renewal's wait is opened again once a minute, " <>
           "not at every renewal",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      Cyfr.Test.Settings.put("frame_credential_deadline_s", 10)
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      %{id: first, deadline: first_deadline} = canvas(view)
      handshake!(view, first)
      assert %{^first => {timer, token}} = assigns(view).renewals
      # The renewal is armed past the credential's own deadline.
      assert Process.read_timer(timer) >
               DateTime.diff(first_deadline, DateTime.utc_now(), :millisecond)

      ran_out!(first)
      Process.cancel_timer(timer)
      send(view.pid, {:frame_renewal, first, first_deadline, token})
      _ = render(view)
      assert %{id: second, deadline: second_deadline, state: :live} = canvas(view)
      refute second == first

      handshake!(view, second)
      assert %{^second => {timer, token}} = assigns(view).renewals
      ran_out!(second)
      Process.cancel_timer(timer)
      send(view.pid, {:frame_renewal, second, second_deadline, token})
      _ = render(view)

      # Inside the minute the canvas stays the one it is.
      assert %{id: ^second} = canvas(view)
    end

    test "a canvas of the person's own thread whose stream was denied is opened again once; " <>
           "denied again inside the minute, it stays",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main_id = canvas(view).id

      canvas_verb!(view, main_id, :denied)
      assert %{id: again, state: :live} = canvas(view)
      refute again == main_id
      assert row(main_id).state == "revoked"

      # The frame let go names nothing the shell holds: its message is dropped.
      canvas_verb!(view, main_id, :denied)
      assert canvas(view).id == again

      canvas_verb!(view, again, :denied)
      assert %{id: ^again, state: :live} = canvas(view)
      assert row(again).state == "active"
    end

    test "a denial from a canvas the shell holds hidden opens nothing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      main_id = canvas(view).id

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      canvas_verb!(view, main_id, :denied)
      assert %{id: ^main_id, state: :frozen} = canvas(view)
      assert assigns(view).reopened == %{}
    end
  end

  describe "switching" do
    test "back to a held canvas whose newer version was written meanwhile validates that version",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      assert %{reference: %{version: "1.0.0"}, state: :live} = held = canvas(view)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      # A new version written while the canvas is hidden, as `canvas.write`
      # writes one: installed, its versions document unchanged.
      canvas!(ctx, "markets", "1.0.1")

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})

      assert %{reference: %{version: "1.0.1"}} = validation(view)
      assert canvas(view) == nil
      assert row(held.id).state == "revoked"
    end

    test "back to a held canvas whose versions are unchanged thaws the same frame",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      work = two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      held = canvas(view)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})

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

      assert render(view) =~ ~s(id="canvas-dock")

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "elsewhere"})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :frozen, visible: false} = canvas(view)
      assert row(main.id).state == "suspended"
      assert {:error, :suspended} = verify(bearer)

      assert %{"error" => %{"class" => "forbidden"}} = canvas_stream_ended(socket, 1)
      wait_until(fn -> held_by.(first) == [] end, 5_000)

      # A later read is refused, and its open and settings are dropped.
      assert %{"type" => "ended", "error" => %{"class" => "forbidden"}} =
               canvas_stream(socket, 2, bearer, "runs.changes")

      before = dropped(view)
      canvas_verb!(view, main.id, :open, %{"ref" => "t:local.app-dash"})

      canvas_verb!(view, main.id, :settings, %{"page" => "schedules"})

      assert dropped(view) == before + 2
      refute Enum.any?(opened(view), &match?(%{key: {:app, _, "t:local.app-dash"}}, &1))

      # Shown again, its credential resumes and a new open reads again,
      # holding one subscription.
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert row(main_id).state == "suspended"
      _ = frame_pushes(view, main_id)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert row(main_id).state == "suspended"
      assert %{"error" => %{"class" => "forbidden"}} = canvas_stream_ended(socket, 1)

      wait_until(
        fn -> past?(row(main_id).deadline) and verify(old) == {:error, :expired_credential} end,
        5_000,
        "the hidden canvas's deadline to pass"
      )

      deadline_setting!(900)
      _ = frame_pushes(view, main_id)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})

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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})

      assert validation(view) == nil
      assert row(trial.id).state == "revoked"
      assert %{working: nil, failed: nil} = versions(ctx, "markets")

      # Its ready, or its deadline, arriving now changes nothing.
      canvas_verb!(view, trial.id, :ready)

      send(view.pid, {:validation_deadline, trial.id})
      _ = render(view)
      assert %{working: nil, failed: nil} = versions(ctx, "markets")

      # Shown again, it is validated again.
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      close_active!(view)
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

    test "an app's chip on the dock carries no drag's mark", %{conn: conn} do
      view = shell!(conn)
      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.loose-dash"})
      settle!(view, fn -> Frames.get(frames(view), {:app, "daily", "t:local.loose-dash"}) end)

      assert has_element?(
               view,
               ~s(#canvas-dock-apps [data-canvas-dock-app="t:local.loose-dash"])
             )

      refute has_element?(
               view,
               "#canvas-dock-apps [draggable], #canvas-dock-apps [data-share-tincture]"
             )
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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

      # A settings with arguments its verb does not take, and a failure at no stage.
      canvas_verb!(view, main, :settings, %{"page" => "schedules", "binding" => "btc"})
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
      canvas_verb!(view, app, :settings, %{"page" => "schedules"})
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
  describe "a card's link" do
    setup %{ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "board", "1.0.0", %{"data" => ["cards.changes"]})
      versions!(ctx, "board", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.board")
      tincture!(ctx, "clock")
      :ok
    end

    test "in an own thread opens the address stored in a card the thread publishes now; " <>
           "with the activation passed the shell draws it as its own link and opens nothing",
         %{conn: conn, user: user, athanor: athanor} do
      person = person(user, athanor)

      %{ids: [card]} =
        cards!(person, ["See https://example.com/plan, then (https://example.org/b)."])

      view = shell!(conn)
      main = canvas(view).id
      revision = published_revision(person, card)

      link!(view, main, card, revision, "https://example.com/plan", 51)
      assert answer!(view, main, "opened") == %{"call" => 51, "outcome" => "opened"}
      assert_push_event(view, "canvas_link", %{frame: ^main, url: "https://example.com/plan"})
      refute has_element?(view, "#shell-link")

      # The hook found the activation passed: the shell draws the address
      # it admitted, whatever the hook says, and opens nothing itself.
      render_hook(view, "canvas_link_draw", %{"url" => "https://evil.example/"})

      assert [anchor] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#shell-link a")
               |> Enum.to_list()

      assert LazyHTML.text(anchor) =~ "https://example.com/plan"
      assert LazyHTML.attribute(anchor, "href") == []

      render_click(view, "canvas_link_dismiss", %{})
      refute has_element?(view, "#shell-link")

      # A listed tincture opens as built beside it.
      canvas_verb!(view, main, :open, %{"ref" => "t:local.clock", "call" => 52})
      assert answer!(view, main, "opened") == %{"call" => 52, "outcome" => "opened"}
    end

    test "a drawn link opens only while its card still carries it: its press is checked again " <>
           "as the canvas's open was, and a card changed since takes the link away",
         %{conn: conn, user: user, athanor: athanor} do
      person = person(user, athanor)
      url = "https://example.com/plan"
      %{thread: daily, ids: [card]} = cards!(person, ["See #{url}"])
      view = shell!(conn)
      main = canvas(view).id

      link!(view, main, card, published_revision(person, card), url, 71)
      assert answer!(view, main, "opened") == %{"call" => 71, "outcome" => "opened"}
      assert_push_event(view, "canvas_link", %{frame: ^main, url: ^url})
      render_hook(view, "canvas_link_draw", %{})

      # The drawn link names no address the browser opens by itself: its
      # press is the shell's, which opens it while the card carries it.
      assert has_element?(view, "#shell-link a")
      refute has_element?(view, "#shell-link a[href]")
      view |> element("#shell-link a") |> render_click()
      assert_push_event(view, "canvas_link", %{frame: ^main, url: ^url})
      refute has_element?(view, "#shell-link")

      # Drawn again, then the card edited on another screen: the press
      # opens nothing, and the link goes.
      render_hook(view, "canvas_link_draw", %{})
      assert has_element?(view, "#shell-link a")
      change!(person, daily, card, "See https://example.com/elsewhere")
      view |> element("#shell-link a") |> render_click()
      refute_push_event(view, "canvas_link", %{}, 100)
      refute has_element?(view, "#shell-link")
    end

    test "a card not published now, a revision changed since, and an address not in its text, " <>
           "a visit's or one of this CYFR's are each refused not_found",
         %{conn: conn, user: user, athanor: athanor} do
      person = person(user, athanor)
      origin = this_origin!()
      visit = origin <> "/visit/shr_01jz8k3m4n5p6q7r8s9t0v1w2x"

      cyfr =
        for suffix <- ["/?x=1", "/#top", "/", "/settings"],
            do: origin <> suffix

      # A task done on another day: the daily binding sends a closed card
      # only on the day it closed.
      %{thread: before, ids: [old]} =
        cards!(person, [
          %{"text" => "Old https://example.com/old", "kind" => "task", "mark" => "done"}
        ])

      {_rows, _} =
        Arca.Repo.update_all(from(m in Arca.Schemas.Message, where: m.thread_id == ^before.id),
          set: [inserted_at: ~U[2000-01-01 00:00:00.000000Z]]
        )

      %{thread: today, ids: [kept, gone, many]} =
        cards!(person, [
          "Kept https://example.com/kept #{visit} " <> Enum.join(cyfr, " "),
          "Gone https://example.com/gone",
          "Many https://example.com/many"
        ])

      dismiss!(person, today, gone)
      view = shell!(conn)
      main = canvas(view).id
      kept_at = published_revision(person, kept)
      refute published?(person, old)
      refute published?(person, gone)

      refusals = [
        # Of another day than the daily binding's, and dismissed.
        {old, kept_at, "https://example.com/old"},
        {gone, kept_at, "https://example.com/gone"},
        # The revision the canvas read is no longer the card's.
        {kept, kept_at - 1, "https://example.com/kept"},
        # An address the card's text does not hold, or not as a link.
        {kept, kept_at, "https://example.com/many"},
        {kept, kept_at, "https://example.com/kept/"},
        {kept, kept_at, "javascript:alert(1)"},
        # A visit address, which an own thread never has, and this CYFR's.
        {kept, kept_at, visit}
        | Enum.map(cyfr, &{kept, kept_at, &1})
      ]

      for {{card, revision, url}, call} <- Enum.with_index(refusals, 60) do
        link!(view, main, card, revision, url, call)

        assert answer!(view, main, "opened") ==
                 %{"call" => call, "outcome" => "refused", "reason" => "not_found"},
               url
      end

      refute_push_event(view, "canvas_link", %{}, 50)
      refute has_element?(view, "#shell-link")
      _ = many
    end

    test "a card past the stream's window is refused not_found", %{
      conn: conn,
      user: user,
      athanor: athanor
    } do
      person = person(user, athanor)
      texts = for n <- 1..201, do: "Card #{n} https://example.com/#{n}"
      %{ids: ids} = cards!(person, texts)
      view = shell!(conn)
      main = canvas(view).id

      assert [past] = Enum.reject(ids, &published?(person, &1))
      {:ok, %{cards: cards}} = Arca.Cards.read(Sanctum.Context.actor(person), daily_of(person).id)
      %{card: %{fields: %{"text" => text}}} = Enum.find(cards, &(&1.card.id == past))
      [url] = Prima.Links.of(text)

      link!(view, main, past, 0, url, 70)

      assert answer!(view, main, "opened") == %{
               "call" => 70,
               "outcome" => "refused",
               "reason" => "not_found"
             }

      refute_push_event(view, "canvas_link", %{}, 50)
    end
  end

  describe "a visit" do
    # Ada (the owner, another person with an athanor of her own) shares her
    # tincture `keeper`, which declares acts that ask the person; the
    # setup's person, signed in on `conn`, visits it, with nothing installed
    # but `clock`.
    setup %{ctx: ctx} do
      tincture!(ctx, "clock")
      ada = test_user(%{name: "Ada"})
      ada_conn = log_in_user(Phoenix.ConnTest.build_conn(), ada)
      ada_athanor = seated_athanor()
      ada_ctx = %{Sanctum.TestContext.local() | athanor_id: ada_athanor.id}
      tincture!(ada_ctx, "keeper", %{"actions" => ["vault.create", "vault.list"]})
      ada_person = person(ada, ada_athanor)
      everyone = tincture_share!(ada_person, "keeper", %{audience: "everyone"})

      {:ok, ada: ada, ada_conn: ada_conn, ada_person: ada_person, everyone: everyone}
    end

    test "opens for the person offered it as a window naming the share, whose request and " <>
           "credential are answered as not run, the person asked nothing",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      share_id = share.id
      render_hook(view, "open_visit", %{"share" => share_id})

      assert %{state: :live, visible: true, share: ^share_id, id: frame_id} =
               Frames.get(frames(view), {:full, share_id})

      assert flash(view) == nil

      # In the hand the list stood before it: the panel turns to the canvas,
      # as for one of the person's own, and not for a visit refused.
      send(view.pid, {:aqua_panel, self()})
      render_hook(view, "open_visit", %{"share" => share_id})
      assert_receive :canvas
      render_hook(view, "open_visit", %{"share" => Prima.UUID7.generate_id("share")})
      refute_received :canvas
      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      dropped_before = dropped(view)

      canvas_verb!(view, frame_id, :credential, %{"name" => "api"})
      assert_push_event(view, "frame_credential", %{frame: ^frame_id, saved: false})
      refute_push_event(view, "frame_credential", %{}, 50)
      assert assigns(view).credential_prompts == %{}
      assert dropped(view) == dropped_before + 1

      canvas_verb!(view, frame_id, :request, %{
        "operation" => "vault.list",
        "args" => %{},
        "call" => 7
      })

      assert answer!(view, frame_id, "decided") == %{"call" => 7, "outcome" => "cancelled"}
      assert assigns(view).requests == %{}
      refute render(view) =~ ~s(data-kind="credential_entry")
      refute render(view) =~ ~s(data-kind="request")
    end

    test "a visit's credential and request that reach the shell after its window went behind " <>
           "another are each answered as not run, once",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      share_id = share.id
      render_hook(view, "open_visit", %{"share" => share_id})
      %{state: :live, id: frame_id} = Frames.get(frames(view), {:full, share_id})

      # Both were posted while the visit showed; the shell hears them after
      # the person moved to their own clock, which froze the visit.
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})

      assert %{state: :frozen, visible: false} = Frames.get(frames(view), {:full, share_id})

      canvas_verb!(view, frame_id, :credential, %{"name" => "api"})
      assert_push_event(view, "frame_credential", %{frame: ^frame_id, saved: false})

      canvas_verb!(view, frame_id, :request, %{
        "operation" => "vault.list",
        "args" => %{},
        "call" => 9
      })

      assert answer!(view, frame_id, "decided") == %{"call" => 9, "outcome" => "cancelled"}
      assert assigns(view).credential_prompts == %{}
      assert assigns(view).requests == %{}

      close_active!(view)

      assert %{state: :live, visible: true} = Frames.get(frames(view), {:full, share_id})
      refute_push_event(view, "frame_credential", %{}, 50)
      refute_push_event(view, "canvas_answer", %{}, 50)
    end

    test "a revoked share, an ended seat, one never offered and a made-up address each open " <>
           "nothing and say the same words",
         %{conn: conn, user: user, ada: ada, ada_person: ada_person, everyone: everyone} do
      seated = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id], "Seated")
      apart = Cyfr.Test.ShareFixtures.thread!([ada.user_id], "Apart")

      to_seated =
        tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: seated.id})

      never = tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: apart.id})

      {:ok, _took} =
        Sanctum.Shares.revoke(
          ada_person,
          everyone.id,
          Map.take(everyone, [:audience, :thread_id])
        )

      :ok = Cyfr.Test.ShareFixtures.leave!(seated, %{user: %{id: user.user_id}})
      view = shell!(conn)

      for share_id <- [
            everyone.id,
            to_seated.id,
            never.id,
            Prima.UUID7.generate_id("shr"),
            "nothing"
          ] do
        render_hook(view, "open_visit", %{"share" => share_id})
        assert flash(view) == "This tincture is no longer shared with you.", share_id
        assert Frames.get(frames(view), {:full, share_id}) == nil, share_id
        refute Enum.any?(opened(view), &(&1.share != nil)), share_id
        assert credentials_naming(share_id) == [], share_id
        render_click(view, "lv:clear-flash", %{"key" => "error"})
      end
    end

    # Review 1135, 8: a minimised window brought back from the dock while a
    # visit shows.
    test "a minimised window's item pressed under a visit brings the window back, the visit " <>
           "minimised",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor, everyone: share} do
      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.clock", "window", 0, true)])
      })

      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit} = Frames.active(frames(view))

      view
      |> element(~s(#canvas-dock-apps [data-canvas-dock-app="t:local.clock"]))
      |> render_click()

      assert %{visible: true} = Frames.get(frames(view), {:app, "daily", "t:local.clock"})
      assert %{visible: false} = Frames.find_frame(frames(view), visit)
    end

    # Review 1135, 8: a launch's More lists a visit, named with its owner.
    test "a launch's More lists a minimised visit and names its owner",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit} = Frames.active(frames(view))
      render_click(view, "select_tincture", %{"tincture" => "t:local.clock"})
      %{id: launch} = Frames.active(frames(view))

      assert has_element?(
               view,
               ~s(#capsule-menu-#{launch} [data-canvas-menu-app="#{visit}"]),
               "keeper, Ada's"
             )
    end

    # Review 1135, 1: a refused press leaves no item and no owner's name of
    # what the refusal shows to be gone.
    test "a minimised visit whose owner's release is gone leaves both lists when its press " <>
           "is refused",
         %{conn: conn, ada_person: owner, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})
      item = ~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])
      unlay!(owner, "keeper")

      view |> element(item) |> render_click()

      assert flash(view) == "This tincture is no longer shared with you."
      refute Frames.active(frames(view))
      refute has_element?(view, item)
    end

    test "a visit revoked while the session waited on verification leaves both lists when " <>
           "its press is refused",
         %{conn: conn, user: user, everyone: share, ada_person: ada_person} do
      stale_identity = pausable_identity!(ada_person.instance, user)
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})
      item = ~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])
      assert has_element?(view, item)
      assert has_element?(view, ~s(#shell-door [data-door-item="#{share.id}"]), "keeper")
      stale_identity.(true)

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      render(view)
      assert flash(view) == Prima.Refusal.message(:identity_stale)
      stale_identity.(false)

      view |> element(item) |> render_click()

      assert flash(view) == "This tincture is no longer shared with you."
      assert Frames.active(frames(view)) == nil

      assert {has_element?(view, item, "keeper, Ada's"),
              has_element?(view, ~s(#shell-door [data-door-item="#{share.id}"]))} ==
               {false, false}
    end

    # Review 1135, 4: the dock is drawn from the open tinctures alone.
    test "a minimised launch keeps its item when the first layout read failed",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")
      break_layout!(ctx, user, athanor)
      view = shell!(conn)
      assert has_element?(view, "#shell-picker")
      render_click(view, "select_tincture", %{"tincture" => "t:local.clock"})
      %{id: id, visible: true} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})

      assert %{visible: false} = Frames.find_frame(frames(view), id)
      assert has_element?(view, ~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"]))
    end

    # Review 1135, 5: nothing moves until the pressed target is admitted.
    test "a press whose window another tab closed first leaves the launch showing",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor, everyone: share} do
      two_canvases!(ctx, user, athanor, %{"desk" => posture([app("t:local.clock", "window")])})
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit} = Frames.active(frames(view))
      %{id: target} = Frames.get(frames(view), {:app, "daily", "t:local.clock"})
      layout!(user, athanor, "t:local.markets")
      settle!(view, fn -> is_nil(Frames.find_frame(frames(view), target)) end)
      assert %{id: ^visit} = Frames.active(frames(view))

      render_click(view, "frame_raise", %{"frame" => target})

      assert %{id: ^visit} = Frames.active(frames(view))
    end

    # Review 1135, 2: a press on an item under a page of the shell leaves the
    # page, as the shell's own navigation does from it, and the tincture
    # shows; a refused one leaves the page where it is.
    test "a minimised visit's item pressed under Settings leaves the page and shows the visit",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      move = assigns(view).moves + 1

      view |> element(~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])) |> render_click()

      assert %{id: ^id, visible: true} = Frames.active(frames(view))
      assert_push_event(view, "navigate", %{to: to, move: ^move})
      assert PrismWeb.DesktopLive.own?(to)
    end

    test "a minimised window's item pressed under the Vault leaves the page and shows the window",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor, %{
        "desk" => posture([app("t:local.clock", "window", 0, true)])
      })

      view = shell!(conn)
      render_hook(view, "page_shown", %{"path" => "/a/@me/vault"})
      move = assigns(view).moves + 1

      view
      |> element(~s(#canvas-dock-apps [data-canvas-dock-app="t:local.clock"]))
      |> render_click()

      assert %{visible: true, minimised: false} =
               Frames.get(frames(view), {:app, "daily", "t:local.clock"})

      assert_push_event(view, "navigate", %{to: to, move: ^move})
      assert PrismWeb.DesktopLive.own?(to)
    end

    test "a refused item pressed under Settings leaves the page standing",
         %{conn: conn, ada_person: owner, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})
      render_hook(view, "page_shown", %{"path" => "/a/@me/settings"})
      unlay!(owner, "keeper")
      moves = assigns(view).moves

      view |> element(~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])) |> render_click()

      assert flash(view) == "This tincture is no longer shared with you."
      assert assigns(view).moves == moves
    end

    # Review 1135, 7: a tincture brought back takes the keyboard, so Escape
    # typed next is its window's and not the dock button's.
    test "an item pressed hands the keyboard to the window it shows",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})

      view |> element(~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])) |> render_click()

      assert_push_event(view, "frame_focus", %{frame: ^id})
      assert has_element?(view, ~s([data-canvas-frame="#{id}"][tabindex="-1"]))
    end

    test "a refused item pressed hands the keyboard to nothing",
         %{conn: conn, ada_person: owner, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: id} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => id})
      unlay!(owner, "keeper")

      view |> element(~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])) |> render_click()

      refute_push_event(view, "frame_focus", %{}, 50)
    end

    # Review 1135, 3: More stays inside the screen and scrolls inside itself;
    # a name cut short is whole in the item's accessible name.
    test "a launch's More scrolls inside the screen and names each tincture whole",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit} = Frames.active(frames(view))
      render_click(view, "select_tincture", %{"tincture" => "t:local.clock"})
      %{id: launch} = Frames.active(frames(view))
      menu = "#capsule-menu-#{launch}"

      assert has_element?(
               view,
               ~s(#{menu}[class*="overflow-y-auto"][class*="max-h-"][class*="max-w-"])
             )

      assert has_element?(
               view,
               ~s(#{menu} [data-canvas-menu-app="#{visit}"][aria-label="keeper, Ada's, minimised: restore it"] span.min-w-0.truncate),
               "keeper, Ada's"
             )
    end

    # R30: a minimised visit came back from neither its chat link nor the
    # dock.
    test "a minimised visit is an item of Open tinctures naming its owner, and pressing it " <>
           "shows the same window again through the visit's own open",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      share_id = share.id
      render_hook(view, "open_visit", %{"share" => share_id})
      %{id: id} = Frames.get(frames(view), {:full, share_id})
      assert has_element?(view, ~s(#capsule-#{id} [data-canvas-owner]), "keeper, Ada's")
      refute has_element?(view, ~s(#capsule-menu-#{id} [data-canvas-menu="share"]))

      render_click(view, "frame_minimise", %{"frame" => id})
      assert %{visible: false, state: :frozen} = Frames.get(frames(view), {:full, share_id})

      item = ~s(#canvas-dock-apps [data-canvas-dock-app="#{id}"])
      assert has_element?(view, item <> ~s([data-canvas-minimised="true"]), "keeper, Ada's")

      view |> element(item) |> render_click()

      assert %{id: ^id, visible: true, state: :live, share: ^share_id} =
               Frames.get(frames(view), {:full, share_id})

      assert flash(view) == nil
    end

    test "a visit's open answers the address of the thread shown, so its own is used once",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      assert_reply(view, %{desktop: "/" <> _rest = desktop})
      refute desktop =~ "/visit/"
    end

    # R45 and the stale list: Shared with you was read once, at mount.
    test "the door follows a share revoked and made while the shell is open",
         %{conn: conn, ada_person: ada_person, everyone: share} do
      view = shell!(conn)
      listed = ~s(#shell-door [data-door-item="#{share.id}"])
      assert has_element?(view, listed, "keeper")
      assert has_element?(view, "#shell-door[data-door-shared]")

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      # The revocation's announcement reached the shell before this read.
      render(view)
      refute has_element?(view, listed)
      # Nothing shared: the root no longer says so, and a person with no
      # athanor of their own has no button to it (aqua_panel.css).
      refute has_element?(view, "#shell-door[data-door-shared]")

      again = tincture_share!(ada_person, "keeper", %{audience: "everyone"})
      render(view)

      assert has_element?(view, ~s(#shell-door [data-door-item="#{again.id}"]), "keeper")
      assert has_element?(view, "#shell-door[data-door-shared]")
    end

    test "the door loses a share to a thread once the person's seat there ends",
         %{conn: conn, user: user, ada: ada, ada_person: ada_person} do
      instance = Arca.Test.SuiteBoot.instance()
      third = test_user()
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id, third.user_id], "Trio")
      share = tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: thread.id})
      view = shell!(conn)
      listed = ~s(#shell-door [data-door-item="#{share.id}"])
      assert has_element?(view, listed)

      :ok = Sanctum.SharedThreads.remove(instance, ada.user_id, thread.id, user_id: user.user_id)

      render(view)
      refute has_element?(view, listed)
    end

    test "an open visit whose share the owner revokes closes at once and says the words",
         %{conn: conn, ada_person: ada_person, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{state: :live, visible: true} = Frames.get(frames(view), {:full, share.id})

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      # The revocation's announcement reached the shell before this read.
      render(view)
      assert Frames.get(frames(view), {:full, share.id}) == nil
      refute Enum.any?(opened(view), &(&1.share != nil))
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
    end

    test "an open visit closes at once when its person is removed from the thread it names",
         %{conn: conn, user: user, ada: ada, ada_person: ada_person} do
      instance = Arca.Test.SuiteBoot.instance()
      third = test_user()
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id, third.user_id], "Trio")
      share = tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: thread.id})

      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{state: :live, visible: true} = Frames.get(frames(view), {:full, share.id})

      :ok = Sanctum.SharedThreads.remove(instance, ada.user_id, thread.id, user_id: user.user_id)

      render(view)
      assert Frames.get(frames(view), {:full, share.id}) == nil
      refute Enum.any?(opened(view), &(&1.share != nil))
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
    end

    test "visits that end together are told once, by how many and their names",
         %{conn: conn, user: user, ada: ada, ada_person: ada_person} do
      instance = Arca.Test.SuiteBoot.instance()
      third = test_user()
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id, third.user_id], "Trio")
      keeper = tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: thread.id})
      tincture!(%{Sanctum.TestContext.local() | athanor_id: ada_person.athanor_id}, "ledger")
      ledger = tincture_share!(ada_person, "ledger", %{audience: "thread", thread_id: thread.id})

      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => keeper.id})
      render_hook(view, "open_visit", %{"share" => ledger.id})
      # Both held: the first hidden behind the second, which is shown.
      assert %{state: :frozen} = Frames.get(frames(view), {:full, keeper.id})
      assert %{state: :live} = Frames.get(frames(view), {:full, ledger.id})

      :ok = Sanctum.SharedThreads.remove(instance, ada.user_id, thread.id, user_id: user.user_id)

      render(view)
      assert Frames.get(frames(view), {:full, keeper.id}) == nil
      assert Frames.get(frames(view), {:full, ledger.id}) == nil
      name = named(ada_person)

      assert flash(view) ==
               "2 shares you opened have ended: #{name}'s keeper and #{name}'s ledger."
    end

    test "two visits of tinctures of one name, two people's, are told as two by whose they are",
         %{conn: conn, user: user, ada: ada, ada_person: ada_person} do
      instance = Arca.Test.SuiteBoot.instance()
      ben = test_user(%{name: "Ben"})
      _ben_conn = log_in_user(Phoenix.ConnTest.build_conn(), ben)
      home = seated_athanor()
      tincture!(%{Sanctum.TestContext.local() | athanor_id: home.id}, "keeper")
      ben_person = person(ben, home)
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id, ben.user_id], "Trio")
      first = tincture_share!(ada_person, "keeper", %{audience: "thread", thread_id: thread.id})
      second = tincture_share!(ben_person, "keeper", %{audience: "thread", thread_id: thread.id})

      view = shell!(conn)
      for share <- [first, second], do: render_hook(view, "open_visit", %{"share" => share.id})
      assert %{state: :frozen} = Frames.get(frames(view), {:full, first.id})
      assert %{state: :live} = Frames.get(frames(view), {:full, second.id})

      :ok = Sanctum.SharedThreads.remove(instance, ada.user_id, thread.id, user_id: user.user_id)

      render(view)
      assert Frames.get(frames(view), {:full, first.id}) == nil
      assert Frames.get(frames(view), {:full, second.id}) == nil
      named = &Sanctum.Tenancy.Users.public_name(instance, &1)

      assert flash(view) ==
               "2 shares you opened have ended: " <>
                 Enum.join(
                   Enum.sort([
                     "#{named.(ada.user_id)}'s keeper",
                     "#{named.(ben.user_id)}'s keeper"
                   ]),
                   " and "
                 ) <>
                 "."
    end

    test "a Close pressed on a visit and reaching the shell after its revocation closes no " <>
           "other window",
         %{conn: conn, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      %{id: clock_id, key: clock_key} = Frames.active(frames(view))
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id} = Frames.active(frames(view))

      # The press as the visit's capsule makes it, sent before the
      # revocation's patch reached the browser.
      [button] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#capsule-#{visit_id} button[aria-label="Close tincture"]))
        |> Enum.to_list()

      [event] = LazyHTML.attribute(button, "phx-click")
      [attributes] = LazyHTML.attributes(button)
      params = for {"phx-value-" <> key, value} <- attributes, into: %{}, do: {key, value}

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      render_click(view, event, params)

      assert Frames.get(frames(view), {:full, share.id}) == nil
      assert %{visible: false, id: ^clock_id} = Frames.get(frames(view), clock_key)
      assert row(clock_id).state == "suspended"
    end

    # Walk 20, D13: the person's own tincture of the same name came forward.
    test "a share taken back in front of the person shows the canvas, their own tincture of " <>
           "the same name still minimised, and says whose ended",
         %{conn: conn, ctx: ctx, everyone: share, ada_person: ada_person} do
      tincture!(ctx, "keeper")
      view = shell!(conn)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "keeper"})
      %{id: own, key: own_key} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => own})
      render_hook(view, "open_visit", %{"share" => share.id})

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      render(view)
      assert Frames.active(frames(view)) == nil
      assert %{id: ^own, visible: false} = Frames.get(frames(view), own_key)
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."

      item = ~s(#canvas-dock-apps [data-canvas-dock-app="#{own}"][data-canvas-minimised="true"])

      assert view |> element(item) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() =~
               ~r/keeper\s*\z/
    end

    # Review 1207, 1: on a phone the canvas's own windows fill its area, and
    # the person's keeper came up in the place of Ada's.
    test "on a phone a share taken back shows the canvas itself, the person's own windows in " <>
           "it minimised",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor, everyone: share, ada_person: owner} do
      tincture!(ctx, "keeper")

      two_canvases!(ctx, user, athanor, %{
        "hand" => posture([app("t:local.clock", "full"), app("t:local.keeper", "full", 1)])
      })

      view = shell!(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      settle!(view, fn -> assigns(view).posture == "hand" end)
      assert %{placement: :full, reference: %{name: "keeper"}} = Frames.active(frames(view))
      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{share: share_id} = Frames.active(frames(view))
      assert share_id == share.id

      {:ok, _revoked} =
        Sanctum.Shares.revoke(owner, share.id, Map.take(share, [:audience, :thread_id]))

      settle!(view, fn -> is_nil(Frames.get(frames(view), {:full, share.id})) end)
      assert %{visible: true, state: :live} = canvas(view)
      assert Frames.active(frames(view)) == nil

      for name <- ["clock", "keeper"] do
        ref = "t:local." <> name
        assert %{minimised: true} = Frames.get(frames(view), {:app, "daily", ref})
        assert has_element?(view, ~s(#canvas-dock-apps [data-canvas-dock-app="#{ref}"]))
      end
    end

    # Review 1207, 2.
    test "the person's own window in the canvas, changed while it was minimised, opens what it " <>
           "is now when it is brought up again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      ref = "t:local.clock"
      key = {:app, "daily", ref}
      open!(view, ref)
      %{id: first} = Frames.get(frames(view), key)
      render_click(view, "frame_minimise", %{"frame" => first})
      open!(view, ref)
      assert %{id: ^first, minimised: false} = Frames.get(frames(view), key)
      render_click(view, "frame_minimise", %{"frame" => first})

      lay!(ctx, "clock", "1.1.0", %{"entry" => "index.html"}, [
        {"index.html", "<html><head></head><body>filled</body></html>"}
      ])

      actor = Sanctum.Context.actor(ctx)
      changed = Cyfr.Bus.Tinctures.new(actor, :changed)
      :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.tinctures(actor), changed)
      settle!(view, fn -> Enum.any?(assigns(view).tinctures, &(&1.version == "1.1.0")) end)

      open!(view, ref)
      assert %{visible: true, reference: %{version: "1.1.0"}} = Frames.get(frames(view), key)
      assert row(first).state == "revoked"
    end

    # The browser asks for a window's page by an address that serves one
    # release alone, and says in its own words that it was refused.
    test "an open app keeps its window while its own version stands, a newer one beside it, and " <>
           "opens anew once that version is made again or gone",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      key = {:app, "daily", "t:local.clock"}
      open!(view, "t:local.clock")
      held = fn -> Frames.get(frames(view), key) end
      page = &has_element?(view, ~s(iframe[data-frame-id="#{&1}"]))

      told = fn check ->
        actor = Sanctum.Context.actor(ctx)
        changed = Cyfr.Bus.Tinctures.new(actor, :changed)
        :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.tinctures(actor), changed)
        settle!(view, check)
      end

      lay = fn version, body ->
        lay!(ctx, "clock", version, %{"entry" => "index.html"}, [
          {"index.html", "<html><head></head><body>#{body}</body></html>"}
        ])
      end

      %{id: typed_into} = held.()
      lay.("1.1.0", "newer")
      told.(fn -> Enum.any?(assigns(view).tinctures, &(&1.version == "1.1.0")) end)
      assert %{id: ^typed_into, state: :live, reference: %{version: "1.0.0"}} = held.()
      assert page.(typed_into)

      lay.("1.0.0", "made again")
      told.(fn -> match?(%{state: :live}, held.()) and held.().id != typed_into end)
      %{id: again, reference: %{version: opened}} = held.()
      refute page.(typed_into)
      assert page.(again)

      {:ok, _} =
        Compendium.Registry.delete(ctx, "clock", opened, "local", "t", %{
          registrations: [],
          answers: false
        })

      told.(fn -> match?(%{state: :live}, held.()) and held.().id != again end)
      refute page.(again)
      assert page.(held.().id)
    end

    # Review 1207, 7: the notice said the tincture was shared no more.
    test "a share ended while another of the same tincture stands is told as that share's end, " <>
           "and the other opens",
         %{conn: conn, user: user, ada: ada, ada_person: owner, everyone: everyone} do
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user_id, user.user_id], "Seated")
      one = tincture_share!(owner, "keeper", %{audience: "thread", thread_id: thread.id})
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => one.id})

      {:ok, _revoked} =
        Sanctum.Shares.revoke(owner, one.id, Map.take(one, [:audience, :thread_id]))

      settle!(view, fn -> is_nil(Frames.get(frames(view), {:full, one.id})) end)
      assert flash(view) == "The share of #{named(owner)}'s keeper you opened has ended."

      render_hook(view, "open_visit", %{"share" => everyone.id, "from" => "dock"})
      assert %{visible: true, state: :live} = Frames.get(frames(view), {:full, everyone.id})
    end

    test "a visit in front whose link is pressed once its release is gone shows the canvas",
         %{conn: conn, everyone: share, ada_person: owner} do
      view = shell!(conn)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      render_hook(view, "open_visit", %{"share" => share.id})
      unlay!(owner, "keeper")

      render_hook(view, "open_visit", %{"share" => share.id})

      assert flash(view) == "This tincture is no longer shared with you."
      assert Frames.active(frames(view)) == nil
    end

    # Walk 20, D5: the window held since before the owner's change came back
    # however often the link was opened.
    test "opening the link of a tincture its owner changed opens what it is now, held " <>
           "minimised or in front",
         %{conn: conn, everyone: share, ada_person: owner} do
      view = shell!(conn)
      key = {:full, share.id}
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: first, credential_id: credential} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => first})

      lay!(owner, "keeper", "1.1.0", %{"entry" => "index.html"}, [
        {"index.html", "<html><head></head><body>filled</body></html>"}
      ])

      render_hook(view, "open_visit", %{"share" => share.id})

      assert %{id: second, visible: true, state: :live, reference: %{version: "1.1.0"}} =
               Frames.get(frames(view), key)

      assert second != first
      assert Arca.Repo.get!(Arca.Schemas.FrameCredential, credential).state == "revoked"

      lay!(owner, "keeper", "1.2.0", %{"entry" => "index.html"}, [
        {"index.html", "<html><head></head><body>filled again</body></html>"}
      ])

      render_hook(view, "open_visit", %{"share" => share.id})

      assert %{id: third, visible: true, reference: %{version: "1.2.0"}} =
               Frames.active(frames(view))

      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{id: ^third} = Frames.active(frames(view))
      assert length(Enum.filter(opened(view), & &1.share)) == 1
    end

    test "the owner's own window of a tincture changed since it was opened opens what it is " <>
           "now, the one unchanged comes back as it was",
         %{ada_conn: ada_conn, ada_person: owner} do
      view = shell!(ada_conn)

      press = fn ->
        render_hook(view, "focus_named", %{"publisher" => "local", "name" => "keeper"})
      end

      press.()
      %{id: first} = Frames.active(frames(view))
      render_click(view, "frame_minimise", %{"frame" => first})
      press.()
      assert %{id: ^first} = Frames.active(frames(view))

      lay!(owner, "keeper", "1.1.0", %{"entry" => "index.html"}, [
        {"index.html", "<html><head></head><body>filled</body></html>"}
      ])

      actor = Sanctum.Context.actor(owner)
      changed = Cyfr.Bus.Tinctures.new(actor, :changed)
      :ok = Cyfr.Bus.broadcast(actor, Cyfr.Bus.tinctures(actor), changed)
      settle!(view, fn -> Enum.any?(assigns(view).tinctures, &(&1.version == "1.1.0")) end)
      press.()
      assert %{id: second, reference: %{version: "1.1.0"}} = Frames.active(frames(view))
      assert second != first
      assert row(first).state == "revoked"
    end

    test "a visit whose frame another window's opening let go before the revocation's news " <>
           "still says the words, once",
         %{conn: conn, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{state: :live} = Frames.get(frames(view), {:full, share.id})

      # The revocation committed and its announcement held back while the
      # person opens their clock, which leaves the visit's frame.
      test = self()
      ref = make_ref()

      :ok =
        :telemetry.attach(
          ref,
          [:cyfr, :sanctum, :share, :revoked],
          fn _event, _measures, %{share_id: id}, _config ->
            if id == share.id do
              send(test, {ref, self()})

              receive do
                {^ref, :go} -> :ok
              after
                5_000 -> :ok
              end
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(ref) end)

      revoking =
        Task.async(fn ->
          Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))
        end)

      assert_receive {^ref, revoker}, 5_000
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      send(revoker, {ref, :go})
      assert {:ok, _revoked} = Task.await(revoking, 5_000)

      render(view)
      assert Frames.get(frames(view), {:full, share.id}) == nil
      assert %{state: :live, share: nil} = Frames.active(frames(view))
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
    end

    test "a paused identity's shell is given nothing, its own visit's revocation included",
         %{conn: conn, user: user, everyone: share, ada_person: ada_person} do
      stale_identity = pausable_identity!(ada_person.instance, user)
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{credential_id: credential} = Frames.get(frames(view), {:full, share.id})

      {:ok, team} = Sanctum.SharedThreads.create(ada_person.instance, user.user_id, "Team")
      stale_identity.(true)

      for held <- [
            {:show_thread, team.id},
            Cyfr.Bus.FrameCredential.new(:suspended, user.user_id, credential),
            Cyfr.Bus.FrameCredential.new(:revoked, user.user_id, credential)
          ] do
        send(view.pid, held)
        render(view)
        refute_push_event(view, "navigate", %{}, 50)
        assert flash(view) == Prima.Refusal.message(:identity_stale)
        assert %{state: :live} = Frames.get(frames(view), {:full, share.id})
      end
    end

    test "a paused page holds a revoked frame's notice, another person's on the shell and its " <>
           "own on Settings",
         %{conn: conn, user: user, athanor: athanor, everyone: share, ada_person: ada_person} do
      other = test_user()
      theirs = shell!(log_in_user(Phoenix.ConnTest.build_conn(), other))
      render_hook(theirs, "open_visit", %{"share" => share.id})
      %{credential_id: their_credential} = Frames.active(frames(theirs))

      stale_identity = pausable_identity!(ada_person.instance, user)
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{credential_id: credential} = Frames.active(frames(view))
      {settings, _html} = mount_athanor(conn, "/settings", athanor)
      render(settings)
      stale_identity.(true)

      for {page, notice} <- [
            {view, Cyfr.Bus.FrameCredential.new(:revoked, other.user_id, their_credential)},
            {settings, Cyfr.Bus.FrameCredential.new(:revoked, user.user_id, credential)}
          ] do
        socket = :sys.get_state(page.pid).socket
        assert {:halt, _held} = Phoenix.LiveView.Lifecycle.handle_info(notice, socket)
      end
    end

    test "two paused tabs visiting one share are told alike when the owner revokes it",
         %{conn: conn, user: user, everyone: share, ada_person: ada_person} do
      stale_identity = pausable_identity!(ada_person.instance, user)

      views =
        for _tab <- 1..2 do
          view = shell!(conn)
          render_hook(view, "open_visit", %{"share" => share.id})
          view
        end

      stale_identity.(true)

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      told =
        for view <- views do
          render(view)
          {Frames.get(frames(view), {:full, share.id}) != nil, flash(view)}
        end

      assert told == List.duplicate({true, Prima.Refusal.message(:identity_stale)}, 2)
    end

    test "a visit revoked while the person's identity is paused ends at their next act once " <>
           "the identity is fresh, and says the words",
         %{conn: conn, user: user, everyone: share, ada_person: ada_person} do
      stale_identity = pausable_identity!(ada_person.instance, user)
      view = shell!(conn)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      %{id: clock_id, key: clock_key} = Frames.active(frames(view))
      render_hook(view, "open_visit", %{"share" => share.id})
      %{state: :live} = Frames.get(frames(view), {:full, share.id})

      stale_identity.(true)

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      render(view)
      assert %{state: :live} = Frames.get(frames(view), {:full, share.id})
      assert flash(view) == Prima.Refusal.message(:identity_stale)

      stale_identity.(false)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      assert Frames.get(frames(view), {:full, share.id}) == nil
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
      assert %{state: :live, id: ^clock_id} = Frames.get(frames(view), clock_key)
    end

    test "a visit whose credential was revoked unannounced ends, and says the words once, when " <>
           "another window's opening hides it",
         %{conn: conn, user: user, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id, credential_id: credential} = Frames.active(frames(view))

      revoke!(visit_id)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      assert Frames.get(frames(view), {:full, share.id}) == nil
      refute Map.has_key?(assigns(view).renewals, visit_id)
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
      assert %{state: :live, share: nil} = Frames.active(frames(view))

      # Its news, late, says nothing more.
      render_click(view, "lv:clear-flash", %{"key" => "error"})
      send(view.pid, Cyfr.Bus.FrameCredential.new(:revoked, user.user_id, credential))
      render(view)
      assert flash(view) == nil
    end

    test "a hidden visit whose credential was revoked unannounced ends, and says the words, " <>
           "when it is shown again",
         %{conn: conn, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id} = Frames.active(frames(view))
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      assert %{state: :frozen} = Frames.get(frames(view), {:full, share.id})

      revoke!(visit_id)
      close_active!(view)
      assert Frames.get(frames(view), {:full, share.id}) == nil
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
    end

    test "a visit whose credential was revoked unannounced ends, and says the words, when its " <>
           "renewal is refused",
         %{conn: conn, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id, deadline: deadline} = Frames.active(frames(view))
      {_timer, token} = assigns(view).renewals[visit_id]

      revoke!(visit_id)
      send(view.pid, {:frame_renewal, visit_id, deadline, token})
      render(view)
      assert Frames.get(frames(view), {:full, share.id}) == nil
      assert flash(view) == "The share of #{named(ada_person)}'s keeper you opened has ended."
    end

    test "Escape pressed on a visit and reaching the shell after its revocation closes no " <>
           "other window",
         %{conn: conn, everyone: share, ada_person: ada_person} do
      view = shell!(conn)
      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      %{id: clock_id} = Frames.active(frames(view))
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id} = Frames.active(frames(view))

      # The key as the page's hook sends it: the frame the page names.
      assert shown_frame(view) == visit_id

      {:ok, _revoked} =
        Sanctum.Shares.revoke(ada_person, share.id, Map.take(share, [:audience, :thread_id]))

      render(view)
      assert shown_frame(view) == nil
      render_hook(view, "keynav", %{"key" => "Escape", "frame" => visit_id})
      assert row(clock_id).state == "suspended"

      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "clock"})
      render_hook(view, "keynav", %{"key" => "Escape", "frame" => visit_id})
      assert %{id: ^clock_id, state: :live} = Frames.active(frames(view))

      render_hook(view, "keynav", %{"key" => "Escape", "frame" => shown_frame(view)})
      assert Frames.active(frames(view)) == nil
    end

    test "the menu's Close names the window it was opened on", %{conn: conn, everyone: share} do
      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      %{id: visit_id} = Frames.active(frames(view))

      [js] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#capsule-#{visit_id} button[data-canvas-menu="close"]))
        |> LazyHTML.attribute("phx-click")

      assert [["push", %{"event" => "close_active_tincture", "value" => %{"frame" => ^visit_id}}]] =
               js |> Jason.decode!() |> Enum.filter(&match?(["push", _], &1))
    end

    test "the owner's own address opens their own window, no frame naming the share and no use",
         %{ada_conn: ada_conn, everyone: share} do
      view = shell!(ada_conn)
      render_hook(view, "open_visit", %{"share" => share.id})

      %{id: own} = Enum.find(assigns(view).tinctures, &(&1.name == "keeper"))
      assert %{state: :live, visible: true, share: nil} = Frames.get(frames(view), {:full, own})
      assert Frames.get(frames(view), {:full, share.id}) == nil
      refute Enum.any?(opened(view), &(&1.share != nil))
      assert flash(view) == nil
      assert credentials_naming(share.id) == []
      assert uses_of(share.id) == []
    end

    test "its address names no athanor: signed out it goes to sign in; signed in a visit opens " <>
           "and a missing one says the words",
         %{conn: conn, everyone: share} do
      signed_out = get(Phoenix.ConnTest.build_conn(), "/visit/" <> share.id)
      assert redirected_to(signed_out) =~ "/login"

      for share_id <- [share.id, Prima.UUID7.generate_id("shr")] do
        assert {:ok, _page, _html} = live(conn, "/visit/" <> share_id)
      end

      view = shell!(conn)
      render_hook(view, "open_visit", %{"share" => share.id})
      assert %{state: :live} = Frames.get(frames(view), {:full, share.id})

      missing = Prima.UUID7.generate_id("shr")
      render_hook(view, "open_visit", %{"share" => missing})
      assert flash(view) == "This tincture is no longer shared with you."
      assert Frames.get(frames(view), {:full, missing}) == nil
    end

    test "a canvas shared with the person is not in the door, which lists no canvas",
         %{conn: conn, ada_person: ada, everyone: share} do
      canvas!(%{Sanctum.TestContext.local() | athanor_id: ada.athanor_id}, "calendar")
      shared = tincture_share!(ada, "calendar", %{audience: "everyone"})
      view = shell!(conn)

      refute has_element?(view, ~s(#shell-door [data-door-item="#{shared.id}"]))
      assert has_element?(view, ~s(#shell-door [data-door-item="#{share.id}"]))
    end

    test "the door lists what is shared with the person beside their own, the owner named, " <>
           "and a shared one's press opens its visit",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      share_id = share.id
      item = ~s(#shell-door [data-door-item="#{share_id}"])
      [own | _] = assigns(view).tinctures

      assert has_element?(view, item, "keeper")
      assert has_element?(view, item, "Ada's")
      refute has_element?(view, item <> " [data-door-new]")
      assert has_element?(view, ~s(#shell-door [data-door-item="#{own.id}"]))

      view |> element("#shell-door form") |> render_change(%{"query" => "ada"})
      assert has_element?(view, item)
      refute has_element?(view, ~s(#shell-door [data-door-item="#{own.id}"]))

      view |> element(item) |> render_click()
      assert %{key: {:full, ^share_id}, visible: true} = Frames.active(frames(view))
    end

    test "the strip's Tinctures button is the door's, which holds what is shared; the " <>
           "picker's own tincture carries no drag's mark",
         %{conn: conn, everyone: share} do
      view = shell!(conn)
      share_id = share.id
      item = ~s(#shell-door [data-door-item="#{share_id}"])

      assert has_element?(view, ~s(#shell-picker button[phx-click="select_tincture"]))
      refute has_element?(view, "#shell-picker [draggable], #shell-picker [data-share-tincture]")

      # The door is the browser's popover, closed until a button that names
      # it is pressed: the strip's, at its foot. The list Shared with you,
      # which it replaces, is gone.
      assert has_element?(view, "#shell-door[popover][data-door-shared]")
      refute has_element?(view, "#shell-shared")
      strip = find_live_child(view, "aqua-panel")

      assert has_element?(
               strip,
               ~s(#aqua-strip-foot button#shell-door-button[popovertarget="shell-door"]),
               "Tinctures"
             )

      # A person with an athanor of their own has the button whatever is shared.
      refute has_element?(strip, "#shell-door-button[data-shared-only]")
      refute has_element?(strip, "#shell-shared-button")

      assert has_element?(view, item <> ~s([popovertargetaction="hide"]), "keeper")

      view |> element(item) |> render_click()
      assert %{share: ^share_id, visible: true} = Frames.active(frames(view))
    end
  end

  # Ada's share of her tincture `name` to `audience`, confirmed as a
  # person confirms it.
  defp tincture_share!(person, name, audience) do
    {:ok, share} =
      Sanctum.TestContext.confirming(
        person,
        &Sanctum.Shares.create(&1, Map.put(audience, :tincture, "t:local." <> name))
      )

    share
  end

  defp flash(view), do: Phoenix.Flash.get(assigns(view).flash, :error)

  # The frame the page names to its hook (`#shell-page`'s `data-frame`),
  # which its Escape carries.
  defp shown_frame(view) do
    case view
         |> render()
         |> LazyHTML.from_fragment()
         |> LazyHTML.query("#shell-page")
         |> LazyHTML.attribute("data-frame") do
      [frame] -> frame
      _none -> nil
    end
  end

  # A remote person's identity that can be paused: the CYFR is public, so
  # its sessions read the directory's head, and the answered function
  # moves the head's verification past its bound (true) or back (false).
  defp pausable_identity!(instance, user) do
    Cyfr.Test.SanctumValues.exposure!(instance, :public)
    identifier = Sanctum.TestContext.account!(user.user_id).identifier
    head = from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^identifier)

    fn stale? ->
      at =
        if stale?, do: DateTime.add(DateTime.utc_now(), -400, :second), else: DateTime.utc_now()

      {1, _} = Arca.Repo.update_all(head, set: [verified_at: at])
      :ok
    end
  end

  defp credentials_naming(share_id),
    do: Arca.Repo.all(from(f in Arca.Schemas.FrameCredential, where: f.share_id == ^share_id))

  defp uses_of(share_id),
    do: Arca.Repo.all(from(u in Arca.Schemas.ShareUsage, where: u.share_id == ^share_id))

  # Whether a statement the store ran during `fun` read the shares and the
  # seats of a chat together: a share's audience and the presser's seat
  # are one read, never two a revoke or a leave can fall between.
  defp share_read_with_seat?(fun) do
    ref = make_ref()
    me = self()

    :ok =
      :telemetry.attach(
        ref,
        [:arca, :repo, :query],
        fn _event, _measures, meta, _config ->
          query = meta[:query] || ""

          if String.contains?(query, ~s("shares")) and
               String.contains?(query, ~s("thread_members")),
             do: send(me, {ref, :together})
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(ref)
    end

    receive do
      {^ref, :together} -> true
    after
      0 -> false
    end
  end

  describe "a shared thread's page" do
    # Unrun on G1b's branch: the page is placed by G2's
    # `Sanctum.SharedThreads.set_page/4` and drawn by G2's
    # `Prism.Frames.open_thread/4`, and its cards are written by G1a's
    # shared `Arca.Cards.put/3`; the merged tree runs them.
    @board %{
      "data" => ["cards.changes"],
      "acts" => ~w(answer.words dismiss change.words change.params),
      "prefs" => %{
        "widgets" => %{"runs" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}}
      }
    }

    # Ada (the setup's person) places her canvas `board` as the page of a
    # thread she shares with Bob. Each holds tinctures of their own, and
    # Bob installed no canvas at all.
    setup %{ctx: ctx, user: ada, athanor: ada_athanor} do
      release = canvas!(ctx, "board", "1.0.0", @board)
      tincture!(ctx, "clock")
      instance = Arca.Test.SuiteBoot.instance()
      ada_person = person(ada, ada_athanor)

      bob = test_user()
      bob_conn = log_in_user(Phoenix.ConnTest.build_conn(), bob)
      bob_athanor = seated_athanor()
      bob_ctx = %{Sanctum.TestContext.local() | athanor_id: bob_athanor.id}
      tincture!(bob_ctx, "clock")
      tincture!(bob_ctx, "secret-tool")

      {:ok, thread} = Sanctum.SharedThreads.create(instance, ada.user_id, "Board")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, ada.user_id, thread.id, user_id: bob.user_id)

      manifest = %{
        "name" => "board",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html", "canvas" => @board}
      }

      {:ok, declaration} = Compendium.tincture_declaration(manifest)
      actor = Sanctum.Context.actor(ada_person)
      # A started turn of the placer's: a page is placed in an Aqua's turn.
      {:ok, day} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: accepted}} =
        Arca.TurnStorage.accept_message(actor, day.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(actor, accepted.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: accepted.fence
        })

      {:ok, _} =
        Sanctum.SharedThreads.set_page(
          thread.id,
          ada_person,
          %{
            reference: %{publisher: "local", name: "board", version: "1.0.0"},
            version_digest: release,
            manifest: manifest,
            declaration: declaration
          },
          %{turn_id: turn.id, fence: turn.fence}
        )

      {:ok,
       thread: thread,
       release: release,
       ada_person: ada_person,
       bob: bob,
       bob_conn: bob_conn,
       bob_person: person(bob, bob_athanor)}
    end

    test "neither viewer's preferences or tinctures reach the page: no prefs, no installed list, " <>
           "its prefs write refused and its open of a tincture refused alike",
         %{conn: conn, bob_conn: bob_conn, thread: thread} do
      for viewer <- [conn, bob_conn] do
        view = shell!(viewer)
        page = pick_page!(view, thread.id)
        reply = handshake!(view, page.id)

        assert %{"thread" => %{"kind" => "shared", "id" => id}} = canvas = reply["canvas"]
        assert id == thread.id
        refute Map.has_key?(canvas, "prefs")
        refute_push_event(view, "canvas_installed", %{frame: _}, 100)

        canvas_verb!(view, page.id, :prefs, %{"document" => %{}, "call" => 81})

        assert %{"call" => 81, "outcome" => "refused"} = answer!(view, page.id, "prefs")

        # A tincture both installed, and one only Bob holds: alike.
        for {ref, call} <- [{"t:local.clock", 82}, {"t:local.secret-tool", 83}] do
          canvas_verb!(view, page.id, :open, %{"ref" => ref, "call" => call})

          assert answer!(view, page.id, "opened") ==
                   %{"call" => call, "outcome" => "refused", "reason" => "not_found"}
        end

        refute Enum.any?(opened(view), &match?(%{key: {:app, _, _}}, &1))
      end
    end

    test "a card's visit link of a share to the chat opens it for a seated member by a page " <>
           "move, no tab or drawn link; its owner gets their own window",
         %{conn: conn, user: ada, bob_conn: bob_conn, thread: thread, ada_person: ada_person} do
      share = tincture_share!(ada_person, "clock", %{audience: "thread", thread_id: thread.id})
      share_id = share.id
      url = this_origin!() <> "/visit/" <> share_id
      web = "https://example.com/plan"

      [%{id: card, revision: revision}] =
        shared_cards!(ada_person, thread, [
          %{"title" => "Plan", "text" => "Try #{url}? Or #{web}"}
        ])

      # Bob, seated, with a clock of his own installed.
      view = shell!(bob_conn)
      page = pick_page!(view, thread.id)
      handshake!(view, page.id)

      assert share_read_with_seat?(fn ->
               link!(view, page.id, card, revision, url, 31)
               assert answer!(view, page.id, "opened") == %{"call" => 31, "outcome" => "opened"}
             end)

      assert_push_event(view, "navigate", %{to: to})
      assert to == "/visit/" <> share_id
      refute_push_event(view, "canvas_link", %{}, 50)
      render_hook(view, "canvas_link_draw", %{})
      refute has_element?(view, "#shell-link")
      assert flash(view) == nil

      link!(view, page.id, card, revision, web, 32)
      assert answer!(view, page.id, "opened") == %{"call" => 32, "outcome" => "opened"}
      assert_push_event(view, "canvas_link", %{frame: _, url: ^web})

      # The address the page moved to opens the visit, full over the chat.
      render_hook(view, "open_visit", %{"share" => share_id})
      assert %{state: :live, share: ^share_id} = Frames.get(frames(view), {:full, share_id})

      # Ada, the owner: her press moves her page there too, where her own
      # window opens and no frame names the share.
      view = shell!(conn)
      page = pick_page!(view, thread.id)
      handshake!(view, page.id)

      assert share_read_with_seat?(fn ->
               link!(view, page.id, card, revision, url, 33)
               assert answer!(view, page.id, "opened") == %{"call" => 33, "outcome" => "opened"}
             end)

      assert_push_event(view, "navigate", %{to: ^to})
      render_hook(view, "open_visit", %{"share" => share_id})

      %{id: own} = Enum.find(assigns(view).tinctures, &(&1.name == "clock"))
      assert %{state: :live, share: nil} = Frames.get(frames(view), {:full, own})
      refute Enum.any?(opened(view), &(&1.share != nil))
      refute Enum.any?(credentials_naming(share_id), &(&1.user_id == ada.user_id))
      assert uses_of(share_id) == []
    end

    test "a card's visit address opens as written and in look-alike spellings; with a query, " <>
           "a fragment or a trailing slash it is no link",
         %{bob_conn: bob_conn, thread: thread, ada_person: ada_person} do
      share = tincture_share!(ada_person, "clock", %{audience: "thread", thread_id: thread.id})
      origin = this_origin!()
      %URI{scheme: scheme, host: host} = URI.parse(origin)
      path = "/visit/" <> share.id
      "shr_" <> rest = share.id

      admitted = [
        origin <> path,
        String.replace_prefix(
          origin,
          "#{scheme}://#{host}",
          "#{String.upcase(scheme)}://#{String.upcase(host)}"
        ) <> path,
        origin <> "/x/.." <> path,
        origin <> "/visit/%73hr_" <> rest
      ]

      refused = [origin <> path <> "?x=1", origin <> path <> "#top", origin <> path <> "/"]

      [%{id: card, revision: revision}] =
        shared_cards!(ada_person, thread, [
          %{"title" => "Plan", "text" => Enum.join(admitted ++ refused, " ")}
        ])

      view = shell!(bob_conn)
      page = pick_page!(view, thread.id)
      handshake!(view, page.id)

      for {url, call} <- Enum.with_index(admitted, 40) do
        link!(view, page.id, card, revision, url, call)
        assert answer!(view, page.id, "opened") == %{"call" => call, "outcome" => "opened"}, url
        assert_push_event(view, "navigate", %{to: ^path})
      end

      for {url, call} <- Enum.with_index(refused, 50) do
        link!(view, page.id, card, revision, url, call)

        assert answer!(view, page.id, "opened") ==
                 %{"call" => call, "outcome" => "refused", "reason" => "not_found"},
               url
      end

      refute_push_event(view, "navigate", %{}, 50)
      refute_push_event(view, "canvas_link", %{}, 50)
    end

    test "a card's visit link to everyone's, another chat's, a key's, a revoked or a made-up " <>
           "share is forbidden alike for two members and the shares' owner, who are told",
         %{conn: conn, bob_conn: bob_conn, bob: bob, thread: thread, ada_person: ada_person} =
           context do
      instance = Arca.Test.SuiteBoot.instance()
      ada = context.user
      carol = test_user()
      carol_conn = log_in_user(Phoenix.ConnTest.build_conn(), carol)

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, ada.user_id, thread.id, user_id: carol.user_id)

      # Another chat of the three, a share offered to Bob and Carol there.
      {:ok, elsewhere} = Sanctum.SharedThreads.create(instance, ada.user_id, "Elsewhere")

      for person <- [bob, carol],
          do:
            {:ok, :added} =
              Sanctum.SharedThreads.add(instance, ada.user_id, elsewhere.id,
                user_id: person.user_id
              )

      actor = Sanctum.Context.actor(ada_person)
      everyone = tincture_share!(ada_person, "clock", %{audience: "everyone"})

      other_chat =
        tincture_share!(ada_person, "clock", %{audience: "thread", thread_id: elsewhere.id})

      key =
        Arca.Test.Shares.share!(actor, Cyfr.Test.ShareFixtures.key!(%{actor: actor}).id, %{
          audience: "thread",
          thread_id: thread.id
        })

      revoked = tincture_share!(ada_person, "clock", %{audience: "thread", thread_id: thread.id})

      {:ok, _took} =
        Sanctum.Shares.revoke(ada_person, revoked.id, Map.take(revoked, [:audience, :thread_id]))

      made_up = Prima.UUID7.generate_id("shr")
      origin = this_origin!()

      urls =
        for share_id <- [everyone.id, other_chat.id, key.id, revoked.id, made_up],
            do: origin <> "/visit/" <> share_id

      [%{id: card, revision: revision}] =
        shared_cards!(ada_person, thread, [%{"title" => "Plan", "text" => Enum.join(urls, " ")}])

      # Bob holds a clock of his own and the share to everyone is offered
      # to him; Carol installed nothing; Ada owns each share but the made-up
      # one, and none of hers is an open share to this chat.
      answers =
        for viewer <- [bob_conn, carol_conn, conn] do
          view = shell!(viewer)
          page = pick_page!(view, thread.id)
          handshake!(view, page.id)

          for {url, call} <- Enum.with_index(urls, 60) do
            link!(view, page.id, card, revision, url, call)
            answer = answer!(view, page.id, "opened")

            assert flash(view) ==
                     if(viewer == conn and url == origin <> "/visit/" <> revoked.id,
                       do: "You ended this share.",
                       else: "This tincture is no longer shared with you."
                     ),
                   url

            render_click(view, "lv:clear-flash", %{"key" => "error"})
            answer
          end
          |> tap(fn _answers ->
            refute_push_event(view, "navigate", %{}, 50)
            refute_push_event(view, "canvas_link", %{}, 50)
            refute Enum.any?(opened(view), &(&1.share != nil))
          end)
        end

      expected =
        for call <- 60..64,
            do: %{"call" => call, "outcome" => "refused", "reason" => "forbidden"}

      assert answers == [expected, expected, expected]
    end

    test "a member who left the chat and presses a card's visit link before their shell hears " <>
           "of it is answered forbidden and told",
         %{bob: bob, bob_conn: bob_conn, thread: thread, ada_person: ada_person} do
      share = tincture_share!(ada_person, "clock", %{audience: "thread", thread_id: thread.id})
      url = this_origin!() <> "/visit/" <> share.id

      [%{id: card, revision: revision}] =
        shared_cards!(ada_person, thread, [%{"title" => "Try", "text" => url}])

      view = shell!(bob_conn)
      page = pick_page!(view, thread.id)
      handshake!(view, page.id)

      :ok = Cyfr.Test.ShareFixtures.leave!(thread, %{user: %{id: bob.user_id}})
      link!(view, page.id, card, revision, url, 70)

      assert answer!(view, page.id, "opened") ==
               %{"call" => 70, "outcome" => "refused", "reason" => "forbidden"}

      assert flash(view) == "This tincture is no longer shared with you."
      refute_push_event(view, "navigate", %{}, 50)
      assert uses_of(share.id) == []
    end

    test "is handed the chat's one name: renamed from another seat, and once another chat of " <>
           "the viewer's takes its title, the page opens again under the name the viewer reads",
         %{user: ada, bob: bob, bob_conn: bob_conn, thread: thread} do
      instance = Arca.Test.SuiteBoot.instance()
      view = shell!(bob_conn)
      page = pick_page!(view, thread.id)
      assert %{"canvas" => %{"thread" => %{"title" => "Board"}}} = handshake!(view, page.id)

      {:ok, _} = Sanctum.SharedThreads.rename(instance, ada.user_id, thread.id, "Garden")
      renamed = reopened!(view, thread.id, page.id)
      assert %{"canvas" => %{"thread" => %{"title" => "Garden"}}} = handshake!(view, renamed.id)

      {:ok, other} = Sanctum.SharedThreads.create(instance, ada.user_id, "Garden")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, ada.user_id, other.id, user_id: bob.user_id)

      told = reopened!(view, thread.id, renamed.id)
      {:ok, %{name: name}} = Sanctum.SharedThreads.get(instance, bob.user_id, thread.id)
      assert name =~ ~r/^Garden, /
      assert %{"canvas" => %{"thread" => %{"title" => ^name}}} = handshake!(view, told.id)
      assert List.last(assigns(view).arrangement).title == name
    end

    test "a member with nothing installed acts on a card there, and a stale change is answered " <>
           "with the revision that stands",
         %{bob_conn: bob_conn, thread: thread, ada_person: ada_person, bob_person: bob_person} do
      [%{id: card, revision: revision}] =
        shared_cards!(ada_person, thread, [%{"title" => "Plan"}])

      view = shell!(bob_conn)
      page = pick_page!(view, thread.id)
      handshake!(view, page.id)

      change = fn set, base, call ->
        canvas_verb!(view, page.id, :card, %{
          "acts" => [%{"card" => card, "act" => "change", "set" => set, "base" => base}],
          "call" => call
        })

        answer!(view, page.id, "card")
      end

      assert change.(%{"title" => "Plan it"}, revision, 91) ==
               %{"call" => 91, "outcome" => "accepted"}

      {:ok, %{cards: [%{card: stored}]}} =
        Arca.Cards.read(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), thread.id,
          user: bob_person.user_id
        )

      assert stored.fields["title"] == "Plan it"
      current = stored.revision

      # The base Bob's page read before his own change landed.
      assert change.(%{"title" => "Plan it again"}, revision, 92) ==
               %{
                 "call" => 92,
                 "outcome" => "refused",
                 "reason" => "stale",
                 "at" => 0,
                 "revision" => current
               }
    end

    test "a page placed or replaced is drawn for a member looking at the chat: the first page " <>
           "of a chat with none, and a new page in place of the one drawn, whose frame goes",
         %{ctx: ctx, bob: bob, bob_conn: bob_conn, ada_person: ada, thread: thread} = context do
      instance = Arca.Test.SuiteBoot.instance()
      # Bob made it and installed no canvas: it starts with no page.
      {:ok, empty} = Sanctum.SharedThreads.create(instance, bob.user_id, "Empty")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance, bob.user_id, empty.id, user_id: ada.user_id)

      view = shell!(bob_conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => empty.id})
      settle!(view, fn -> assigns(view).shown == empty.id end)
      refute canvas(view, empty.id)

      place_page!(empty, ada, "1.0.0", context.release)
      settle!(view, fn -> match?(%{state: :live}, canvas(view, empty.id)) end)

      # A page drawn, replaced by another version of Ada's.
      drawn = pick_page!(view, thread.id)
      newer = canvas!(ctx, "board", "1.1.0", @board)
      place_page!(thread, ada, "1.1.0", newer)

      settle!(view, fn ->
        match?(%{state: :live, reference: %{version: "1.1.0"}}, canvas(view, thread.id))
      end)

      refute canvas(view, thread.id).id == drawn.id
      refute Enum.any?(opened(view), &(&1.id == drawn.id))
      assert row(drawn.id).state == "revoked"
    end

    test "a page's settings reach neither viewer's Aqua nor their settings: each is " <>
           "dropped, as its prefs and open are refused",
         %{conn: conn, bob_conn: bob_conn, thread: thread} do
      for viewer <- [conn, bob_conn] do
        view = shell!(viewer)
        # This test's process stands in for the viewer's Aqua panel.
        send(view.pid, {:aqua_panel, self()})
        page = pick_page!(view, thread.id)
        handshake!(view, page.id)
        before = dropped(view)

        # Aqua's panel, its threads and a page of the viewer's settings.
        for tab <- ["aqua", "chat", "threads", "schedules"],
            do: canvas_verb!(view, page.id, :settings, %{"page" => tab})

        assert dropped(view) == before + 4
        refute_received {:open, _tab, _ref}
        refute_push_event(view, "navigate", %{to: _}, 50)
      end
    end

    test "a pair's page is headed with the name its chat's header shows, the other person's",
         %{bob: bob, bob_conn: bob_conn, ada_person: ada} = context do
      instance = Arca.Test.SuiteBoot.instance()
      for person <- [ada.user_id, bob.user_id], do: Sanctum.Test.People.admit!(person, instance)
      {:ok, pair} = Sanctum.SharedThreads.pair(instance, ada.user_id, bob.user_id)
      place_page!(pair, ada, "1.0.0", context.release)
      {:ok, %{with: %{name: name}}} = Sanctum.SharedThreads.get(instance, bob.user_id, pair.id)
      assert is_binary(name) and name != ""

      view = shell!(bob_conn)
      page = pick_page!(view, pair.id)

      assert page.thread["title"] == name
    end

    test "picking the thread draws its page and no playground window, and the shell stays up",
         %{conn: conn, thread: thread} do
      view = shell!(conn)
      page = pick_page!(view, thread.id)

      assert page.thread["kind"] == "shared"
      assert %{reference: %{name: "board"}} = page
      refute render(view) =~ ~s(id="canvas-playground")
      refute Map.has_key?(assigns(view).playground_pages, thread.id)
      assert Process.alive?(view.pid)
    end
  end

  # Version `version` of Ada's canvas `board`, of digest `digest`, placed
  # as shared thread `thread`'s page by `person`.
  defp place_page!(thread, person, version, digest) do
    manifest = %{
      "name" => "board",
      "version" => version,
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "canvas" => @board}
    }

    {:ok, declaration} = Compendium.tincture_declaration(manifest)
    # A started turn of the placer's, which ends once the page is placed:
    # a page is placed in an Aqua's turn.
    actor = Sanctum.Context.actor(person)
    {:ok, day} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: accepted}} =
      Arca.TurnStorage.accept_message(actor, day.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "place the board"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, turn} =
      Arca.TurnStorage.start(actor, accepted.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: accepted.fence
      })

    {:ok, _} =
      Sanctum.SharedThreads.set_page(
        thread.id,
        person,
        %{
          reference: %{publisher: "local", name: "board", version: version},
          version_digest: digest,
          manifest: manifest,
          declaration: declaration
        },
        %{turn_id: turn.id, fence: turn.fence}
      )

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })
  end

  # Thread `id` picked, and its page's frame once it opens live.
  defp pick_page!(view, id) do
    Cyfr.Test.ShellAddress.address(view, %{"canvas" => id})
    settle!(view, fn -> match?(%{state: :live}, canvas(view, id)) end)
    canvas(view, id)
  end

  # Shared thread `id`'s page, live in a frame other than `before`.
  defp reopened!(view, id, before) do
    settle!(view, fn -> match?(%{state: :live, id: now} when now != before, canvas(view, id)) end)
    canvas(view, id)
  end

  # Cards Ada's Aqua puts in shared thread `thread` under a turn of hers.
  defp shared_cards!(person, thread, entries) do
    actor = Sanctum.Context.actor(person)
    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: accepted}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    # Started, as the loop starts one: Aqua writes there under its stamp.
    {:ok, turn} =
      Arca.TurnStorage.start(actor, accepted.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: accepted.fence
      })

    {:ok, made} =
      Arca.Cards.put(Prima.Actor.system(actor.instance), turn.id, %{
        fence: turn.fence,
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        cards: entries,
        thread: thread.id,
        athanor_id: actor.athanor_id
      })

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    made
  end

  # A canvas's `open` of the link `url` in card `card` at `revision`.
  defp link!(view, frame_id, card, revision, url, call),
    do:
      canvas_verb!(view, frame_id, :open, %{
        "card" => card,
        "revision" => revision,
        "url" => url,
        "call" => call
      })

  # One of this CYFR's own origins, as the shell reads them.
  defp this_origin! do
    assert [address | _] = Sanctum.addresses(Arca.Test.SuiteBoot.instance())
    %URI{scheme: scheme, host: host, port: port} = URI.parse(address)

    if port && port != URI.default_port(scheme),
      do: "#{scheme}://#{host}:#{port}",
      else: "#{scheme}://#{host}"
  end

  # Cards Aqua put, one a text of `texts`, in a daily thread of a date of
  # its own, the newest until another is made: the daily binding's.
  defp cards!(person, texts) do
    actor = Sanctum.Context.actor(person)
    {:ok, daily} = Arca.Test.Days.thread(actor)
    Process.put(:daily, daily)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, daily.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "ask me"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, made} =
      Arca.Cards.put(actor, turn.id, %{
        fence: turn.fence,
        cards: Enum.map(texts, &card_fields/1)
      })

    {:ok, _} =
      Arca.TurnStorage.finish(actor, turn.id, "cancelled", %{
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1,
        fence: turn.fence
      })

    %{thread: daily, ids: Enum.map(made, & &1.id)}
  end

  defp card_fields(%{} = fields), do: Map.put(fields, "title", "Card")
  defp card_fields(text), do: %{"title" => "Card", "text" => text}

  defp daily_of(_person), do: Process.get(:daily)

  defp dismiss!(person, thread, card) do
    actor = Sanctum.Context.actor(person)

    {:ok, _} =
      Arca.Cards.send(actor, thread.id, %{
        frame: thread.id,
        canvas: "t:local.board:1.0.0",
        acts: [%{"card" => card, "act" => "dismiss"}],
        person_id: actor.user_id,
        origin: :interactive,
        frame_credential: Arca.Test.Cards.frame!(actor, thread.id, actor.user_id).id
      })
  end

  # Card `card`'s text set to `text` on another screen, over the revision
  # stored now.
  defp change!(person, thread, card, text) do
    actor = Sanctum.Context.actor(person)
    {:ok, %{cards: cards}} = Arca.Cards.read(actor, thread.id)
    %{card: %{revision: base}} = Enum.find(cards, &(&1.card.id == card))

    {:ok, _} =
      Arca.Cards.send(actor, thread.id, %{
        frame: thread.id,
        canvas: "t:local.board:1.0.0",
        acts: [%{"card" => card, "act" => "change", "set" => %{"text" => text}, "base" => base}],
        person_id: actor.user_id,
        origin: :interactive,
        frame_credential: Arca.Test.Cards.frame!(actor, thread.id).id
      })
  end

  defp picture(person) do
    {:ok, items} = Cyfr.Providers.Cards.picture(person, "daily")
    items
  end

  defp published?(person, id), do: Enum.any?(picture(person), &(&1.id == id))

  defp published_revision(person, id) do
    %{revision: revision} = Enum.find(picture(person), &(&1.id == id))
    revision
  end

  describe "the door" do
    defp door_item(name), do: ~s(#shell-door [data-door-item="t:local.#{name}"])
    defp door_new(name), do: door_item(name) <> " [data-door-new]"
    defp door_press!(view, name), do: view |> element(door_item(name)) |> render_click()

    defp arrived!(view, ctx, name) do
      tincture!(ctx, name)
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.tinctures(actor),
          Cyfr.Bus.Tinctures.new(actor, :changed)
        )

      settle!(view, fn -> Enum.any?(assigns(view).tinctures, &(&1.name == name)) end)
    end

    test "lists every tincture of the person's and no canvas, and its search narrows it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      tincture!(ctx, "clock", %{"tagline" => "Tells the time"})
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      assert has_element?(view, "#shell-door[popover]")
      assert has_element?(view, door_item("app-dash"), "app-dash")
      assert has_element?(view, door_item("clock"), "Tells the time")
      refute has_element?(view, door_item("markets"))
      refute has_element?(view, door_item("notes-canvas"))
      refute has_element?(view, "#shell-door [data-door]")

      view |> element("#shell-door form") |> render_change(%{"query" => " Time "})
      assert has_element?(view, door_item("clock"))
      refute has_element?(view, door_item("app-dash"))

      view |> element("#shell-door form") |> render_change(%{"query" => "zebra"})
      assert has_element?(view, ~s(#shell-door [data-door="no-match"]), "zebra")
    end

    test "with nothing to open it says so in one line",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      assert has_element?(
               view,
               ~s(#shell-door [data-door="empty"]),
               "Nothing here yet. Ask Aqua to build a tincture and it shows here."
             )

      refute has_element?(view, "#shell-door [data-door-item]")
    end

    test "a press opens the tincture where the thread's arrangement places it, as the " <>
           "canvas's own open does, and no full launch",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      tincture!(ctx, "clock")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      door_press!(view, "app-dash")
      open!(view, "t:local.clock")

      by_door = Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})
      by_canvas = Frames.get(frames(view), {:app, "daily", "t:local.clock"})
      assert %{state: :live, visible: true, minimised: false} = by_door
      assert {:window, _where} = by_door.placement
      assert {:window, _beside} = by_canvas.placement
      assert launched(view, "app-dash") == nil
      assert %{state: :live, visible: true} = canvas(view)
    end

    test "a press closes a search made, and one on a tincture minimised brings it back",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      view |> element("#shell-door form") |> render_change(%{"query" => "app"})
      door_press!(view, "app-dash")
      assert assigns(view).door_query == ""

      %{id: id} = Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})
      render_hook(view, "frame_minimise", %{"frame" => id})
      assert %{minimised: true} = Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})

      door_press!(view, "app-dash")

      assert %{minimised: false, visible: true} =
               Frames.get(frames(view), {:app, "daily", "t:local.app-dash"})
    end

    test "over a thread whose canvas nobody installed, a press opens it as the picker does",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "clock")
      layout!(user, athanor, "t:local.no-canvas")
      view = shell!(conn)

      door_press!(view, "clock")

      assert %{state: :live, visible: true, placement: :full} = launched(view, "clock")
    end

    test "a tincture built while the screen is open is listed at once, marked New on every " <>
           "screen of the person's until it is opened once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      refute has_element?(view, door_item("fresh"))

      arrived!(view, ctx, "fresh")

      assert has_element?(view, door_new("fresh"), "New")
      refute has_element?(view, door_new("app-dash"))

      later = shell!(conn)
      assert has_element?(later, door_new("fresh"))

      door_press!(later, "fresh")
      refute has_element?(later, door_new("fresh"))
      assert has_element?(later, door_item("fresh"))

      refute has_element?(shell!(conn), door_new("fresh"))
    end

    test "a new tincture opened another way, by the canvas or by its address, is new no more",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      arrived!(view, ctx, "fresh")
      arrived!(view, ctx, "other")
      assert has_element?(view, door_new("fresh"))

      open!(view, "t:local.fresh")
      refute has_element?(view, door_new("fresh"))
      assert has_element?(view, door_new("other"))

      render_hook(view, "focus_named", %{"publisher" => "local", "name" => "other"})
      refute has_element?(view, door_new("other"))
    end

    test "a new tincture removed is forgotten, so one of its name built later is new again",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      arrived!(view, ctx, "fresh")

      unlay!(ctx, "fresh")
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.tinctures(actor),
          Cyfr.Bus.Tinctures.new(actor, :changed)
        )

      settle!(view, fn -> assigns(view).tinctures == [] end)
      assert MapSet.size(assigns(view).door_new) == 0
      assert door_marks(user) == []
    end

    test "a mark is one key of the person's own, by athanor: another athanor's of the same " <>
           "name marks nothing here and is left as it is",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      tincture!(ctx, "fresh")
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, row} = Sanctum.Tenancy.Users.get(instance, user.user_id)
      theirs = "door_new:ath_elsewhere:t:local.fresh"
      {:ok, _} = Sanctum.Tenancy.Users.put_prefs(instance, row, %{theirs => true})
      view = shell!(conn)
      refute has_element?(view, door_new("fresh"))

      arrived!(view, ctx, "second")

      assert Enum.sort(door_marks(user)) ==
               Enum.sort([theirs, "door_new:#{athanor.id}:t:local.second"])

      door_press!(view, "second")
      assert door_marks(user) == [theirs]
    end

    test "a mark cleared on one screen is gone on another when its door is next shown, " <>
           "with no reload",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      first = shell!(conn)
      arrived!(first, ctx, "fresh")
      second = shell!(conn)
      assert has_element?(first, door_new("fresh"))
      assert has_element?(second, door_new("fresh"))

      door_press!(second, "fresh")
      refute has_element?(second, door_new("fresh"))

      render_hook(first, "door_shown", %{})
      refute has_element?(first, door_new("fresh"))
      assert has_element?(first, door_item("fresh"))
    end

    test "no screen brings back a mark another cleared",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      first = shell!(conn)
      arrived!(first, ctx, "fresh")
      arrived!(first, ctx, "other")
      second = shell!(conn)

      door_press!(second, "fresh")
      # The first screen still holds both as it last read them.
      assert MapSet.member?(assigns(first).door_new, "t:local.fresh")
      door_press!(first, "other")

      assert door_marks(user) == []
      refute has_element?(first, door_new("fresh"))
      later = shell!(conn)
      refute has_element?(later, door_new("fresh"))
      refute has_element?(later, door_new("other"))
    end

    test "an open refused leaves the mark: the tincture is new until it has opened",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      tincture!(ctx, "bad-clock", %{"frame" => %{"capabilities" => ["unsupported"]}})
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.tinctures(actor),
          Cyfr.Bus.Tinctures.new(actor, :changed)
        )

      settle!(view, fn -> has_element?(view, door_new("bad-clock")) end)
      door_press!(view, "bad-clock")

      assert %{state: :refused} = Frames.get(frames(view), {:app, "daily", "t:local.bad-clock"})
      assert has_element?(view, door_new("bad-clock"))
      assert has_element?(shell!(conn), door_new("bad-clock"))
    end

    test "a tincture the picker's refresh lists before the change is announced is marked all the same",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "clock")
      layout!(user, athanor, "t:local.no-canvas")
      view = shell!(conn)
      tincture!(ctx, "fresh")

      view |> element(~s(button[phx-click="refresh_tinctures"])) |> render_click()
      settle!(view, fn -> has_element?(view, door_item("fresh")) end)
      assert has_element?(view, door_new("fresh"))
      refute has_element?(view, door_new("clock"))

      actor = Sanctum.Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.tinctures(actor),
          Cyfr.Bus.Tinctures.new(actor, :changed)
        )

      _ = render(view)
      assert has_element?(view, door_new("fresh"))
      refute has_element?(view, door_new("clock"))
    end

    test "a long name's tile carries the whole name", %{
      conn: conn,
      ctx: ctx,
      user: user,
      athanor: athanor
    } do
      tincture!(ctx, "weekly-report-costs")
      tincture!(ctx, "weekly-report-sales")
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)

      for name <- ~w(weekly-report-costs weekly-report-sales) do
        assert has_element?(view, door_item(name) <> ~s([title="#{name}"]), name)
      end
    end
  end

  # The person's marks of what is New in the door, as their row holds them.
  defp door_marks(user) do
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)
    for {"door_new:" <> _ = key, true} <- Sanctum.Tenancy.Users.prefs(row), do: key
  end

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

      # A notice behind the dock's button, offering to try again alone:
      # no version is kept.
      assert has_element?(
               view,
               ~s(#system-layer-desktop-notice[popover][data-reason="not_ready"])
             )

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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      refute has_element?(view, "#system-layer-desktop-notice")
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      close_active!(view)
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :live, visible: true} = canvas(view, work)
      assert %{state: :frozen, visible: false} = canvas(view)
      refute Map.has_key?(assigns(view).canvas_deadlines, id)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      shown = canvas(view, work)
      canvas_verb!(view, shown.id, :ready)
      canvas_verb!(view, shown.id, :failed, %{"stage" => "runtime"})
      assert assigns(view).fallbacks == %{}
      assert %{id: shown_id, state: :live} = canvas(view, work)
      assert shown_id == shown.id

      # The daily canvas fails before its ready, at whatever stage it names.
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      render_hook(view, "frame_gone", %{"frame" => main.id})

      assert canvas(view) == nil
      assert row(main.id).state == "revoked"
      assert assigns(view).fallbacks == %{}
      assert %{state: :live, visible: true} = canvas(view, work)
      assert %{working: "1.0.0", failed: nil} = versions(ctx, "markets")

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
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

    test "a working version refused at its open falls back", %{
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

    test "no safe mode is left to ask for: no chip",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      two_canvases!(ctx, user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#shell-safe-mode")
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

  describe "a layout change whose read fails" do
    # The canvas's refusal: a trial of its newer version that this member,
    # its slot lost, activates nothing for.
    test "keeps the canvas's refusal, and draws the layout note once",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "markets", "1.0.0")
      canvas!(ctx, "markets", "1.0.1")
      versions!(ctx, "markets", %{working: "1.0.0"})
      layout!(user, athanor, "t:local.markets")

      slot = claimant!()
      view = shell!(conn)
      assert %{state: :live, reference: %{version: "1.0.1"}} = trial = validation(view)
      take_over!(slot)
      canvas_verb!(view, trial.id, :ready)
      assert %{state: :refused, refusal: :unavailable} = refused = canvas(view)

      break_layout!(ctx, user, athanor)
      published!(view, ctx, user)
      settle!(view, fn -> layout_notes(view) == 1 end)

      assert canvas(view) == refused
      assert render(view) =~ ~s(data-tincture-state=)
      assert assigns(view).fallbacks == %{}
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
      read_back!(view)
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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

      # From the dock, the canvas being hidden under the full app.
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

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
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
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => work})
      assert %{state: :frozen} = canvas(view)

      canvas_verb!(view, main.id, :failed, %{"stage" => "runtime"})
      refute MapSet.member?(assigns(view).canvas_died, main.id)

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => "daily"})
      assert assigns(view).fallbacks == %{}
      assert %{id: id, state: :live} = canvas(view)
      assert id == main.id
    end
  end

  defp person_of(view), do: assigns(view).context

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
      assert attribute(tag, "sandbox") == "allow-scripts allow-forms"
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

    test "a shared pick draws no daily canvas and no playground window; a layout read and " <>
           "a page's close keep the pick, and the daily thread picked again has both back",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      page!(ctx, "daily", @page)

      {:ok, team} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), user.user_id, "Team")

      view = shell!(conn)
      settle!(view, fn -> playground_id(view) == "canvas-playground-0" end)
      daily = canvas(view).id

      Cyfr.Test.ShellAddress.address(view, %{"canvas" => team.id})
      assert assigns(view).shown == team.id
      # The thread's own page is its canvas: the daily thread's is hidden.
      assert %{id: ^daily, visible: false} = canvas(view)
      refute render(view) =~ ~s(id="canvas-playground")
      refute Map.has_key?(assigns(view).playground_pages, team.id)

      # The layout read again, and a page closing over the canvas: the pick
      # stays, and the daily thread's canvas stays hidden.
      published!(view, ctx, user)
      read_back!(view)
      assert assigns(view).shown == team.id
      refute render(view) =~ ~s(id="canvas-playground")

      render_hook(view, "show_canvas", %{})
      assert assigns(view).shown == team.id
      assert %{id: ^daily, visible: false} = canvas(view)

      send(view.pid, {:show_thread, "daily"})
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

    # In the hand the playground fills the screen, as a full tincture does.
    test "in the hand, where it fills the screen, hides the dock by itself while it stands",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      playground_canvas!(ctx, user, athanor)
      tincture!(ctx, "app-dash")
      page!(ctx, "daily", @page)
      view = shell!(conn)
      view |> element("#canvas-hook") |> render_hook("posture", %{"posture" => "hand"})
      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.app-dash"})
      settle!(view, fn -> app_frame(view, "app-dash") end)
      hides = ~s(#canvas-dock[data-canvas-autohide="true"])

      render_hook(view, "frame_minimise", %{"frame" => app_frame(view, "app-dash").id})
      assert has_element?(view, hides)

      render_hook(view, "frame_minimise", %{"frame" => "playground"})
      assert has_element?(view, "#canvas-dock")
      refute has_element?(view, hides)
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
      assert html =~ ~s(data-canvas-dock-app="playground")

      render_hook(view, "app_restore", %{"ref" => "playground"})
      refute render(view) =~ ~s(data-canvas-dock-app="playground")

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

  # Workspace thread `id`'s work done as the product does it: a turn the
  # person's line starts reports Done and ends.
  defp done!(ctx, id) do
    actor = Sanctum.Context.actor(ctx)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "wrap it up"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(actor.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    {:ok, _} = Aqua.Tape.report_workspace(ctx, turn, "done", %{summary: "Done."})
    {:ok, _} = Aqua.Tape.finish(ctx, turn, "completed")
    :ok
  end
end
