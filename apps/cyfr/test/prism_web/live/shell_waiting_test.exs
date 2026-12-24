# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellWaitingTest do
  @moduledoc """
  What waits for the person, as the shell counts it
  (`PrismWeb.ShellLive.Waiting`) and the dock tells it
  (`PrismWeb.CanvasLive`): the confirmations, questions and frames'
  requests that wait for their answer, read again at the count's press,
  whenever the attention stream says one moved and under a new grant at
  the old one's deadline; the files offered to them; a passkey that waits
  to be added; a newer version of the canvas their threads are drawn on;
  and the fallen canvas's notice. While any of them stands
  the dock stands and does not hide, whatever is open and whatever the
  person chose.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Prism.Frames

  # The shipped canvas's versions, as the seed holds them.
  @seed_canvas Path.expand("../../../../../seed/entries/local/t/canvas", __DIR__)

  @stands ~s(#canvas-dock[data-canvas-waits="true"])
  @hides "#canvas-dock[data-canvas-autohide]"

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_waiting_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, user: user, athanor: athanor, ctx: ctx}
  end

  # ---- what the athanor holds -----------------------------------------------

  # A tincture version laid in the athanor's tree with its entry row.
  defp lay!(ctx, name, version, tincture, files) do
    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => "local",
      "tincture" => tincture
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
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
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    # The rows this writes are the registry's, as a commit would have
    # written them: the root's projection is told it holds them, so a read
    # derives nothing over them from the units laid here.
    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    release_digest
  end

  defp tincture!(ctx, name) do
    lay!(ctx, name, "1.0.0", %{"entry" => "index.html"}, [
      {"index.html", "<html><head></head><body>#{name}</body></html>"}
    ])
  end

  # A canvas version.
  defp canvas!(ctx, name, version) do
    lay!(
      ctx,
      name,
      version,
      %{"entry" => "index.html", "canvas" => %{"data" => ["runs.changes"]}},
      [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )
  end

  # The shipped canvas: the newest version the seed holds.
  defp seed,
    do: Path.join(@seed_canvas, Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version)

  # The install media ships the canvas, laid in the athanor too: what a
  # fallen canvas falls back to.
  defp seeded!(ctx) do
    media =
      Path.join(System.tmp_dir!(), "shell_waiting_seed_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(media) end)
    File.mkdir_p!(Path.join(media, "entries/local/t/canvas"))
    File.cp_r!(seed(), Path.join(media, "entries/local/t/canvas/#{Path.basename(seed())}"))
    Prima.Test.Env.put_app_env(:arca, :seed_path, media)

    manifest = seed() |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()

    files =
      for path <- Path.wildcard(Path.join(seed(), "**/*")),
          File.regular?(path),
          relative = Path.relative_to(path, seed()),
          relative != "cyfr-manifest.json",
          do: {relative, File.read!(path)}

    lay!(ctx, "canvas", manifest["version"], manifest["tincture"], files)
  end

  # The canvas `name`'s working version, as a glass's validation leaves it.
  defp working!(ctx, name, version, fields \\ %{}) do
    {:ok, _} =
      Arca.CanvasVersions.publish(
        Sanctum.Context.actor(ctx),
        Prima.EntryRef.canvas_key("local", name),
        Map.merge(Arca.CanvasVersions.empty(), Map.put(fields, :working, version)),
        0
      )
  end

  # The person's layout published as the layout tool does, from another
  # session of theirs: `daily` the daily thread's canvas, `apps` its apps
  # at the desk.
  defp layout!(user, athanor, daily, apps \\ []) do
    ctx = person(user, athanor)
    {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(ctx)

    {:ok, _} =
      Compendium.Providers.Layout.handle("layout", ctx, %{
        "action" => "edit",
        "document" => %{
          "version" => 4,
          "daily" => daily,
          "workspace" => daily,
          "postures" => if(apps == [], do: %{}, else: %{"desk" => %{"tinctures" => apps}})
        },
        "revision" => revision
      })
  end

  defp app(tincture, "window") do
    %{
      "tincture" => tincture,
      "placement" => "window",
      "order" => 0,
      "minimised" => false,
      "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}
    }
  end

  defp app(tincture, "full"),
    do: %{"tincture" => tincture, "placement" => "full", "order" => 0, "minimised" => true}

  # The daily thread on the canvas markets, its working version, with
  # `apps` at the desk.
  defp markets!(ctx, user, athanor, apps \\ []) do
    canvas!(ctx, "markets", "1.0.0")
    working!(ctx, "markets", "1.0.0")
    layout!(user, athanor, "t:local.markets", apps)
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

  # ---- the shell ------------------------------------------------------------

  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)
    # The canvas's read and the shell's placing are messages to the view;
    # they end in a canvas decided on, or in its fallback.
    settle!(view, fn ->
      assigns = assigns(view)
      assigns.showing != :pending or assigns.fallbacks != %{}
    end)

    view
  end

  defp settle!(view, check) do
    wait_until(fn -> render(view) && check.() end, 2_000, "the shell to settle")
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns
  defp canvas(view), do: Frames.get(assigns(view).frames, {:canvas, "daily"})

  defp canvas_verb!(view, frame_id, verb, args) do
    args =
      if verb == :open,
        do: Map.put_new(args, "call", System.unique_integer([:positive, :monotonic])),
        else: args

    render_hook(view, "frame_verb", %{
      "frame" => frame_id,
      "message" => Prima.TinctureWire.shell_message(verb, frame_id, args)
    })
  end

  # ---- what waits -----------------------------------------------------------

  # A frame's request of the person, held by this process as a shell holds
  # it: one more that waits for their answer.
  defp asked!(ctx) do
    request = "req-#{System.unique_integer([:positive])}"
    :ok = Cyfr.Requests.open(ctx, request, "vault.list")
    request
  end

  defp counted!(view, count) do
    wait_until(
      fn -> render(view) =~ ~r/#{count} waiting\s*</ end,
      5_000,
      "#{count} counted as waiting"
    )
  end

  defp none!(view) do
    wait_until(
      fn -> render(view) && not has_element?(view, "#answers-waiting") end,
      5_000,
      "the count hidden at none"
    )
  end

  # A credential another browser of the person's asks for: a confirmation
  # that waits for them. Answers that browser's caller and the
  # confirmation's id.
  defp confirmation!(ctx, name) do
    {:ok, session} = Sanctum.TestContext.create_session(%{ctx | provider: "github"})

    {:ok, other} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: ctx.athanor_id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    assert {:error, {:confirmation_required, %{id: id}}} =
             PrismWeb.Ops.call_tool(other, "vault.create", %{
               "name" => "#{name}-#{System.unique_integer([:positive])}",
               "kind" => "api_key",
               "fields" => %{"KEY" => "x"},
               "destination" => %{"hosts" => ["api.example.com"]}
             })

    {other, id}
  end

  # Sam, who shares a thread with the person and holds `names` under
  # `data/`: an offer between them may be made. Answers Sam's context.
  defp sam!(user, names) do
    sam = test_user(name: "Sam")
    sams = Sanctum.Test.People.athanor!(sam.user_id)
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, thread} = Sanctum.SharedThreads.create(instance, sam.user_id, "Plans #{sam.namespace}")

    {:ok, :added} =
      Sanctum.SharedThreads.add(instance, sam.user_id, thread.id, user_id: user.user_id)

    ctx = person(sam, sams)
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    for name <- names, do: :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", name], name)
    ctx
  end

  defp offer!(sam_ctx, user, paths) do
    {:ok, %{offer_id: offer_id}} =
      Sanctum.Gate.call_external("file", sam_ctx, %{
        "action" => "offer",
        "paths" => paths,
        "to" => user.user_id
      })

    offer_id
  end

  # A passkey the account pages made in a browser for the account
  # `identifier`, offered to the browser's own sign-in request.
  defp passkey_offered!(identifier) do
    instance = Arca.Test.SuiteBoot.instance()
    binding = {:browser, "csrf-#{System.unique_integer([:positive])}"}

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(instance, :sign_in, binding, entry: :loopback)

    {pub, _priv} = :crypto.generate_key(:ecdh, :secp256r1)

    {:ok, key} =
      Prima.Identity.Key.new(
        alg: :es256,
        kind: :passkey,
        pub: pub,
        credential_id: :crypto.strong_rand_bytes(16)
      )

    answer = %Prima.SignIn.NewPasskey{
      challenge: request.challenge,
      identifier: identifier,
      key: key
    }

    assert {:ok, %{waiting: _code}} =
             Sanctum.SignIn.answer(instance, answer, binding, entry: :loopback)

    key
  end

  defp route(athanor), do: Sanctum.Tenancy.Athanors.route_slug(athanor)

  describe "the dock" do
    test "stands with nothing open while something waits, and goes when nothing does",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = person(user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#canvas-dock")

      request = asked!(ctx)
      counted!(view, 1)

      assert has_element?(view, @stands)
      refute has_element?(view, @hides)

      assert has_element?(
               view,
               ~s(#canvas-dock #canvas-dock-waits[role="group"][aria-label="Waiting for you"] #answers-waiting),
               "1 waiting"
             )

      :ok = Cyfr.Requests.decide(ctx.instance, request, :resolved)
      none!(view)
      refute has_element?(view, "#canvas-dock")
    end

    test "set to hide itself, it shows itself while something waits",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, row} = Sanctum.Tenancy.Users.get(instance, user.user_id)
      {:ok, _} = Sanctum.Tenancy.Users.put_prefs(instance, row, %{"dock_autohide" => true})

      tincture!(ctx, "app-dash")
      markets!(ctx, user, athanor, [app("t:local.app-dash", "window")])
      view = shell!(conn)
      settle!(view, fn -> has_element?(view, "#canvas-dock") end)

      # The person's choice holds while nothing waits.
      assert has_element?(view, ~s(#canvas-dock[data-canvas-autohide="true"]))
      refute has_element?(view, "#canvas-dock[data-canvas-waits]")

      mine = person(user, athanor)
      request = asked!(mine)
      counted!(view, 1)
      assert has_element?(view, @stands)
      refute has_element?(view, @hides)

      :ok = Cyfr.Requests.decide(mine.instance, request, :resolved)
      none!(view)
      assert has_element?(view, ~s(#canvas-dock[data-canvas-autohide="true"]))
      refute has_element?(view, "#canvas-dock[data-canvas-waits]")
    end

    test "under a full tincture, which hides it, it shows itself while something waits",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      tincture!(ctx, "app-dash")
      markets!(ctx, user, athanor, [app("t:local.app-dash", "full")])
      view = shell!(conn)
      canvas_verb!(view, canvas(view).id, :open, %{"ref" => "t:local.app-dash"})

      assert %{placement: :full, visible: true} =
               Frames.get(assigns(view).frames, {:app, "daily", "t:local.app-dash"})

      assert has_element?(view, ~s(#canvas-dock[data-canvas-autohide="true"]))
      refute has_element?(view, "#canvas-dock[data-canvas-waits]")

      mine = person(user, athanor)
      request = asked!(mine)
      counted!(view, 1)
      assert has_element?(view, @stands)
      refute has_element?(view, @hides)
      # What waits is told after the open tinctures, in the one dock.
      assert has_element?(view, ~s(#canvas-dock [data-canvas-dock-app]))

      :ok = Cyfr.Requests.decide(mine.instance, request, :resolved)
      none!(view)
      assert has_element?(view, ~s(#canvas-dock[data-canvas-autohide="true"]))
    end
  end

  describe "the count of what waits for an answer" do
    test "shows while a confirmation, a reagent's question or a frame's request waits for " <>
           "the person, hides at none, and its press brings back what the page's layers put away",
         %{conn: conn, user: user, athanor: athanor} do
      Cyfr.Test.QuestionFixtures.isolate!()
      ctx = person(user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#answers-waiting")

      {other, id} = confirmation!(ctx, "counted")
      counted!(view, 1)

      # A reagent's question to the person.
      reagent = Cyfr.Test.QuestionFixtures.reagent!(ctx)
      {run, _ref} = Cyfr.Test.QuestionFixtures.open!(ctx, reagent)
      counted!(view, 2)

      request = asked!(ctx)
      counted!(view, 3)

      # Its press is the page's own: every system layer on it hears it,
      # and the shell reads the count again.
      press = view |> element("#answers-waiting") |> render()
      assert press =~ "cyfr:bring-back"
      assert press =~ "count_answers"

      :ok = Cyfr.Requests.decide(ctx.instance, request, :resolved)
      counted!(view, 2)

      _closed = Cyfr.Test.QuestionFixtures.end!(ctx, run, :withdrawn)
      counted!(view, 1)

      {:ok, _cancelled} =
        PrismWeb.Ops.call_tool(other, "confirmation.cancel", %{
          "ref" => Prima.Confirmation.ref(id)
        })

      none!(view)
    end

    test "its press reads it again: a confirmation that expired untold leaves it",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = person(user, athanor)
      view = shell!(conn)
      {_other, id} = confirmation!(ctx, "expiring")
      counted!(view, 1)

      # It expires, and nothing tells the shell: its asker never repeats.
      ref = Prima.Confirmation.ref(id)

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^ref),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
        )

      :sys.get_state(view.pid)
      assert has_element?(view, "#answers-waiting", "1 waiting")

      view |> element("#answers-waiting") |> render_click()
      refute has_element?(view, "#answers-waiting")
      refute has_element?(view, "#canvas-dock")
    end

    # A confirmation the person proved waits for its asker alone: a command
    # line that exited never repeats it. Nothing of it waits for the
    # person, so the count drops it, and its press has nothing to open.
    test "a confirmation the person confirmed leaves it, though its asker never repeats",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = person(user, athanor)
      view = shell!(conn)
      {_other, id} = confirmation!(ctx, "proven")
      counted!(view, 1)

      Sanctum.TestContext.prove!(ctx, id)
      none!(view)

      # Read again, as the press reads it: still none.
      render_hook(view, "count_answers", %{})
      refute has_element?(view, "#answers-waiting")
    end

    test "is heard under a new grant at the old one's deadline; a grant already left changes nothing",
         %{conn: conn, user: user, athanor: athanor} do
      ctx = person(user, athanor)
      view = shell!(conn)
      %{grant: first} = assigns(view).hearing

      send(view.pid, {:hear_answers, "grant-left-before"})
      assert assigns(view).hearing.grant.grant_id == first.grant_id

      # What the timer set at the grant's opening sends at its deadline.
      send(view.pid, {:hear_answers, first.grant_id})
      %{grant: second} = assigns(view).hearing
      refute second.grant_id == first.grant_id

      # What moves after it is heard under the new grant.
      request = asked!(ctx)
      counted!(view, 1)
      :ok = Cyfr.Requests.decide(ctx.instance, request, :resolved)
      none!(view)
    end
  end

  describe "the files offered" do
    test "are counted for the person on each of their browsers as they come and go, with the " <>
           "way to Files",
         %{conn: conn, user: user, athanor: athanor} do
      # A second browser of the same person: a session of its own.
      other = log_in_user(Phoenix.ConnTest.build_conn(), user)
      sam = sam!(user, ~w(a.txt b.txt c.txt))
      views = for browser <- [conn, other], do: shell!(browser)

      for view <- views, do: refute(has_element?(view, "#file-offers"))

      # One offer of two files is one offer, heard by every browser.
      first = offer!(sam, user, ["data/a.txt", "data/b.txt"])

      for view <- views do
        :sys.get_state(view.pid)
        assert has_element?(view, @stands)

        assert has_element?(
                 view,
                 ~s(#canvas-dock-waits #file-offers[href="/a/#{route(athanor)}/files"]),
                 "1 file offer"
               )
      end

      _second = offer!(sam, user, ["data/c.txt"])

      for view <- views do
        :sys.get_state(view.pid)
        assert has_element?(view, "#file-offers", "2 file offers")
      end

      # Declined, it waits no longer; the other still does.
      assert {:ok, %{status: "declined"}} =
               Sanctum.Gate.call_external("file", person(user, athanor), %{
                 "action" => "decline",
                 "offer_id" => first
               })

      for view <- views do
        :sys.get_state(view.pid)
        assert has_element?(view, "#file-offers", "1 file offer")
        refute has_element?(view, "#file-offers", "2 file offers")
      end
    end

    test "one past its expiry counts for nothing before the sweep removes it",
         %{conn: conn, user: user} do
      sam = sam!(user, ~w(a.txt b.txt))

      # Still `offered`, its expiry passed, and no sweep has run.
      expired = offer!(sam, user, ["data/a.txt"])

      {1, _} =
        Arca.Repo.update_all(
          from(o in Arca.Schemas.FileOffer, where: o.offer_id == ^expired),
          set: [expires_at: DateTime.add(DateTime.utc_now(), -60, :second)]
        )

      view = shell!(conn)
      :sys.get_state(view.pid)
      refute has_element?(view, "#file-offers")
      refute has_element?(view, "#canvas-dock")

      # A live offer beside it is counted alone.
      _live = offer!(sam, user, ["data/b.txt"])
      :sys.get_state(view.pid)
      assert has_element?(view, "#file-offers", "1 file offer")
      refute has_element?(view, "#file-offers", "2 file offers")
    end
  end

  describe "a passkey that waits to be added" do
    test "stands the dock with the way to Devices, and goes as its time ends",
         %{conn: conn, user: user, athanor: athanor} do
      identifier = Sanctum.TestContext.account!(user.user_id).identifier
      view = shell!(conn)
      refute has_element?(view, "#passkeys-waiting")

      passkey_offered!(identifier)

      wait_until(
        fn ->
          has_element?(
            view,
            ~s(#canvas-dock-waits #passkeys-waiting[href="/a/#{route(athanor)}/settings/devices"]),
            "Passkey waiting"
          )
        end,
        5_000,
        "the passkey told in the dock"
      )

      assert has_element?(view, @stands)
      refute has_element?(view, @hides)

      # Its time ends: what the timer the read set sends is all the shell hears.
      instance = Arca.Test.SuiteBoot.instance()

      for {held, _waiting} <-
            Sanctum.CyfrCache.match(instance, {:sign_in_new_passkey, identifier, :_}),
          do: Sanctum.CyfrCache.invalidate(instance, held)

      send(view.pid, :waiting_passkeys)
      refute has_element?(view, "#passkeys-waiting")
      refute has_element?(view, "#canvas-dock")
    end
  end

  describe "a newer version of the person's canvas" do
    @line "#canvas-dock-waits #canvas-newer"

    # The canvas `name` held at 1.0.0, a version Aqua wrote and its working
    # one, while CYFR ships it at `shipped`: a canvas the person changed,
    # which is kept and told of. One never changed follows the release by
    # itself and is not told of.
    defp older!(ctx, name, shipped) do
      canvas!(ctx, name, "1.0.0")
      working!(ctx, name, "1.0.0", %{allocated: "1.0.0"})
      Cyfr.Test.AquaPage.shipped!([{name, shipped, %{"canvas" => %{}}}])
    end

    defp told!(view) do
      wait_until(
        fn -> render(view) && has_element?(view, @line) end,
        5_000,
        "the newer canvas told"
      )
    end

    defp untold!(view) do
      wait_until(
        fn -> render(view) && not has_element?(view, @line) end,
        5_000,
        "the newer canvas no longer told"
      )
    end

    # The versions of each canvas the person put away, as their keys hold them.
    defp put_away(user) do
      {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

      for {"canvas_newer_closed:" <> rest, true} <- Sanctum.Tenancy.Users.prefs(row), into: %{} do
        [version, name | _athanor] = rest |> String.split(":") |> Enum.reverse()
        {name, version}
      end
    end

    test "is not told of a canvas the person never changed, which follows the release by itself",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "garden", "1.0.0")
      working!(ctx, "garden", "1.0.0")
      Cyfr.Test.AquaPage.shipped!([{"garden", "1.1.0", %{"canvas" => %{}}}])
      layout!(user, athanor, "t:local.garden")
      view = shell!(conn)

      refute has_element?(view, @line)
      refute has_element?(view, "#canvas-dock")
    end

    test "is told in the dock, and its press opens Preferences at Canvases",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")
      view = shell!(conn)

      assert has_element?(view, @stands)
      assert has_element?(view, @line, "A newer version of garden is ready")

      assert has_element?(
               view,
               ~s(#canvas-dock-waits #canvas-newer-close[aria-label="Do not show this again"])
             )

      view |> element("#canvas-newer") |> render_click()
      assert_push_event(view, "navigate", %{to: to})
      assert to == "/a/#{route(athanor)}/settings/preferences#canvases"
    end

    # A passkey and a newer canvas wait together: both stand in the one row
    # the dock scrolls sideways, each with its control, and the canvas's
    # line carries the two words a phone shows in the sentence's place.
    test "stands beside a waiting passkey, each reachable, with short words for a phone",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")
      passkey_offered!(Sanctum.TestContext.account!(user.user_id).identifier)
      view = shell!(conn)
      send(view.pid, :waiting_passkeys)

      assert has_element?(view, "#canvas-dock-waits > #passkeys-waiting")
      assert has_element?(view, "#canvas-dock-waits #canvas-newer-close")

      assert has_element?(
               view,
               @line <>
                 ~s([aria-label="A newer version of garden is ready"]) <>
                 " .canvas-dock-wait-long",
               "A newer version of garden is ready"
             )

      assert has_element?(
               view,
               @line <> ~s( .canvas-dock-wait-short[aria-hidden="true"]),
               "Newer garden"
             )
    end

    # The person who updated in place and never chose a canvas: their layout
    # is the shipped default, whose daily thread is drawn on `canvas`.
    test "is told to a person who never chose a canvas, of the default one their daily thread is drawn on",
         %{conn: conn, ctx: ctx} do
      [_, name] = Regex.run(~r/\At:local\.(.+)\z/, Prima.Layout.default().daily)
      older!(ctx, name, "1.1.0")
      view = shell!(conn)
      assert has_element?(view, @line, "A newer version of #{name} is ready")
    end

    test "is not told of a canvas none of their threads is drawn on, until their layout names it",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      markets!(ctx, user, athanor)
      view = shell!(conn)

      refute has_element?(view, @line)
      refute has_element?(view, "#canvas-dock")

      layout!(user, athanor, "t:local.garden")
      told!(view)
    end

    test "goes once the newer version is installed",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")
      view = shell!(conn)
      assert has_element?(view, @line)

      # The Update on Preferences: the pull of the shipped version, as the person.
      assert {:ok, _pulled} =
               PrismWeb.Ops.call_tool(person(user, athanor), "entry.pull", %{
                 "reference" => "t:local.garden:1.1.0"
               })

      untold!(view)
      assert put_away(user) == %{}
    end

    # Update is pressed on Preferences, a page over the desktop: closing it
    # shows the canvas again, at the version taken, or at the old one when
    # that version does not start.
    for {verb, args, shown} <- [
          {:ready, %{}, "1.1.0"},
          {:failed, %{"stage" => "load"}, "1.0.0"}
        ] do
      test "taken under Settings, is tried when Settings closes, and #{shown} shows once it says #{verb}",
           %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
        older!(ctx, "garden", "1.1.0")
        layout!(user, athanor, "t:local.garden")
        view = shell!(conn)
        old = canvas(view)

        render_hook(view, "page_shown", %{"path" => "/a/@me/settings/preferences"})

        assert {:ok, _pulled} =
                 PrismWeb.Ops.call_tool(person(user, athanor), "entry.pull", %{
                   "reference" => "t:local.garden:1.1.0"
                 })

        untold!(view)
        assert canvas(view).id == old.id

        render_hook(view, "page_shown", %{"path" => "/a/@me"})

        assert %{reference: %{version: "1.1.0"}} =
                 trial = Frames.get(assigns(view).frames, {:validation, "daily"})

        canvas_verb!(view, trial.id, unquote(verb), unquote(Macro.escape(args)))

        assert %{state: :live, visible: true, reference: %{version: unquote(shown)}} =
                 canvas(view)

        assert assigns(view).fallbacks == %{}
      end
    end

    # The iframe is untouched, so the page keeps what it holds, an open card
    # edit among it.
    test "is all a closing page looks for: with nothing newer taken, the canvas keeps its very frame",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")
      view = shell!(conn)
      held = canvas(view)
      iframe = ~s(iframe[data-frame-id="#{held.id}"])
      drawn = view |> element(iframe) |> render()

      render_hook(view, "page_shown", %{"path" => "/a/@me/settings/preferences"})
      render_hook(view, "page_shown", %{"path" => "/a/@me"})

      assert canvas(view) == held
      assert view |> element(iframe) |> render() == drawn
      assert Frames.get(assigns(view).frames, {:validation, "daily"}) == nil
      refute_push_event(view, "frame_state", %{})
      refute_push_event(view, "frame_credential", %{})
    end

    test "put away, is not told again for that version, and is for a later one",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")
      view = shell!(conn)

      view |> element("#canvas-newer-close") |> render_click()
      refute has_element?(view, @line)
      assert put_away(user) == %{"garden" => "1.1.0"}

      # A fresh shell of theirs, on any browser.
      refute has_element?(shell!(conn), @line)

      Cyfr.Test.AquaPage.shipped!([{"garden", "1.2.0", %{"canvas" => %{}}}])
      later = shell!(conn)
      assert has_element?(later, @line <> ~s([title^="garden 1.2.0"]))
    end

    # Two of the person's screens, each putting away another canvas: each
    # writes one key of its own against what the store holds, so neither
    # loses the other's, as a map written whole from one screen would.
    test "two screens that put away different canvases both keep theirs, each under a key of its own",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      canvas!(ctx, "garden", "1.0.0")
      working!(ctx, "garden", "1.0.0", %{allocated: "1.0.0"})
      canvas!(ctx, "meadow", "1.0.0")
      working!(ctx, "meadow", "1.0.0", %{allocated: "1.0.0"})

      Cyfr.Test.AquaPage.shipped!([
        {"garden", "1.1.0", %{"canvas" => %{}}},
        {"meadow", "1.1.0", %{"canvas" => %{}}}
      ])

      person = person(user, athanor)
      {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(person)

      {:ok, _} =
        Compendium.Providers.Layout.handle("layout", person, %{
          "action" => "edit",
          "document" => %{
            "version" => 4,
            "daily" => "t:local.garden",
            "workspace" => "t:local.meadow",
            "postures" => %{}
          },
          "revision" => revision
        })

      one = shell!(conn)
      assert has_element?(one, @line <> ~s([title^="garden 1.1.0"]))

      # The first puts the daily canvas's away and is told of the other,
      # which a second screen, opened then, puts away.
      assert has_element?(one, @line, "A newer version of garden is ready")
      one |> element("#canvas-newer-close") |> render_click()
      assert has_element?(one, @line <> ~s([title^="meadow 1.1.0"]))
      assert has_element?(one, @line, "A newer version of meadow is ready")
      two = shell!(conn)
      assert has_element?(two, @line <> ~s([title^="meadow 1.1.0"]))
      two |> element("#canvas-newer-close") |> render_click()

      assert put_away(user) == %{"garden" => "1.1.0", "meadow" => "1.1.0"}

      {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

      assert Enum.sort(
               for {"canvas_newer_closed:" <> _ = key, true} <- Sanctum.Tenancy.Users.prefs(row),
                   do: key
             ) ==
               Enum.sort(
                 for name <- ~w(garden meadow),
                     do: "canvas_newer_closed:#{athanor.id}:#{name}:1.1.0"
               )

      refute has_element?(shell!(conn), @line)
    end

    test "is each person's own: nobody is told of another's canvas, and one's putting away " <>
           "leaves the other's",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      # Another person, whose own athanor, filled before CYFR ships the
      # newer version, holds another canvas alone.
      other = test_user()
      others = log_in_user(Phoenix.ConnTest.build_conn(), other)
      theirs = seated_athanor()
      Process.put(:prism_test_athanor_id, athanor.id)
      their_ctx = %{ctx | athanor_id: theirs.id}
      markets!(their_ctx, other, theirs)

      older!(ctx, "garden", "1.1.0")
      layout!(user, athanor, "t:local.garden")

      mine = shell!(conn)
      assert has_element?(mine, @line)
      refute has_element?(shell!(others), @line)

      # Their athanor holds the same canvas as old, and their layout names it.
      canvas!(their_ctx, "garden", "1.0.0")
      working!(their_ctx, "garden", "1.0.0", %{allocated: "1.0.0"})
      layout!(other, theirs, "t:local.garden")
      assert has_element?(shell!(others), @line)

      mine |> element("#canvas-newer-close") |> render_click()
      refute has_element?(mine, @line)
      assert put_away(other) == %{}
      assert has_element?(shell!(others), @line)
    end
  end

  describe "the fallen canvas's notice" do
    # The dock stands on the notice, whose press opens what the system
    # layer says of it.
    defp noticed?(view, words) do
      has_element?(
        view,
        ~s(#{@stands} #canvas-dock-waits #canvas-notice[popovertarget="system-layer-desktop-notice"]),
        words
      )
    end

    test "says a canvas that never said it was ready did not start",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      markets!(ctx, user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#canvas-notice")

      # Time passes beyond every ready deadline the shell holds: each is
      # delivered as its timer delivers it, cancelled first so it arrives
      # once.
      for {frame_id, {timer, token}} <- assigns(view).canvas_deadlines do
        Process.cancel_timer(timer)
        send(view.pid, {:canvas_deadline, frame_id, token})
      end

      assert noticed?(view, "Canvas did not start")
      refute has_element?(view, @hides)
      refute has_element?(view, "#answers-waiting")
    end

    test "says a canvas whose frame died stopped",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      markets!(ctx, user, athanor)
      view = shell!(conn)
      refute has_element?(view, "#canvas-notice")

      render_hook(view, "frame_gone", %{"frame" => canvas(view).id})

      assert noticed?(view, "Canvas stopped")
    end

    test "says a new canvas that did not start, with none working, was not used",
         %{conn: conn, ctx: ctx, user: user, athanor: athanor} do
      seeded!(ctx)
      canvas!(ctx, "markets", "1.1.0")
      layout!(user, athanor, "t:local.markets")
      view = shell!(conn)
      refute has_element?(view, "#canvas-notice")

      trial = Frames.get(assigns(view).frames, {:validation, "daily"})
      canvas_verb!(view, trial.id, :failed, %{"stage" => "load"})

      assert noticed?(view, "New canvas not used")
    end
  end
end
