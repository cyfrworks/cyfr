# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.TinctureControllerTest do
  use CyfrWeb.ConnCase, async: false

  import Prima.Test.Wait

  # What every answer of the tincture routes says of the devices.
  @devices_refused ["camera=(), microphone=(), display-capture=()"]

  # A version's artifact digest, and its release digest (its bytes bound to
  # its manifest, `Compendium.ReleaseDigest`) as the registry records them:
  # the release digest is what an asset credential names.
  defp digest(name), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
  defp release_digest(name), do: digest("release:" <> name)

  # A version written straight into the registry's storage, past the
  # publish check, its manifest column stored as it is given: valid JSON,
  # JSON that is no object, text that is not JSON, or none at all, in
  # `ctx`'s athanor.
  defp stored_version!(name, stored, files, ctx) do
    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
      manifest: stored || "",
      files: files
    )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "test_#{name}_#{:rand.uniform(1_000_000)}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest(name),
        release_digest: release_digest(name),
        size: 100,
        exports: "[]",
        manifest: stored,
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    acknowledged!(ctx)
    :ok
  end

  # The rows these fixtures write are the registry's as a commit would have
  # written them: the root's projection is told it holds them, so a read
  # derives nothing over them from the units the fixtures committed.
  defp acknowledged!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  # A version's manifest column as stored when it does not decode to a JSON
  # object: text that is not JSON, JSON that is no object, and none at all.
  @undecodable %{
    "bad-json" => "{\"name\": \"bad-json\",",
    "list-json" => "[]",
    "no-manifest" => nil
  }
  @undecodable_files [
    {"index.html", "<html><head></head><body>Page</body></html>"},
    {"app.js", "console.log('app')"},
    {"style.css", "body { margin: 0; }"}
  ]

  defp undecodable_versions!(ctx) do
    for {name, stored} <- @undecodable,
        do: stored_version!(name, stored, @undecodable_files, ctx)

    Map.keys(@undecodable)
  end

  # The suite's versions, written into `ctx`'s athanor: two tinctures
  # (auth-dash, other-dash) and a built one whose entry lives in its
  # build's dist/ (built-dash), registered as a commit would have
  # registered them.
  defp versions!(ctx) do
    auth_manifest = %{
      "name" => "auth-dash",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{
        "entry" => "index.html",
        "window" => %{"width" => 800, "height" => 600}
      }
    }

    auth =
      Arca.Test.UnitFixtures.tenant_entry!(
        ctx,
        "t",
        "local",
        "auth-dash",
        "1.0.0",
        manifest: auth_manifest,
        files: [
          {"index.html", "<html><head></head><body>Auth</body></html>"},
          {"app.js", "// auth app"},
          {"data.db", "secret db"}
        ]
      )

    other_manifest = %{
      "name" => "other-dash",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"},
      "dependencies" => %{
        "static" => [
          %{"ref" => "r:local.echo", "reason" => "echo test"}
        ]
      }
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "other-dash", "1.0.0",
      manifest: other_manifest,
      files: [
        {"index.html", "<html><head></head><body>Other</body></html>"},
        {"style.css", "body { margin: 0; }"}
      ]
    )

    built_manifest =
      other_manifest
      |> Map.put("name", "built-dash")
      |> put_in(["tincture", "entry"], "dist/index.html")
      |> put_in(["tincture", "build"], %{"tool" => "vite"})

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "built-dash", "1.0.0",
      manifest: built_manifest,
      files: [
        {"index.html", "<html><head></head><body>Source</body></html>"},
        {"dist/index.html",
         ~s(<html><head></head><body>Built<script src="./assets/app.js"></script></body></html>)},
        {"dist/assets/app.js", "// built"}
      ]
    )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    for {name, manifest} <- [
          {"auth-dash", auth_manifest},
          {"other-dash", other_manifest},
          {"built-dash", built_manifest}
        ] do
      {:ok, _} =
        Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
          id: "test_#{name}_#{:rand.uniform(1_000_000)}",
          name: name,
          version: "1.0.0",
          kind: "t",
          description: name,
          tags: "[]",
          digest: digest(name),
          release_digest: release_digest(name),
          size: 100,
          exports: "[]",
          manifest: Jason.encode!(manifest),
          publisher: "local",
          publisher_id: "local|local|testns",
          source: Compendium.Source.filesystem(),
          signature_verified: false,
          inserted_at: now,
          updated_at: now
        })
    end

    acknowledged!(ctx)

    %{auth: auth}
  end

  setup do
    base = Path.join(System.tmp_dir!(), "tincture_ctrl_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    versions!(Sanctum.TestContext.local())
  end

  # ── A tincture's address: served to nobody ──────────────────────

  # A tincture opens for a person signed in to this CYFR, its files only
  # under an asset credential in their path; its `/t/` address and the
  # files under it answer not found, whoever asks and however.
  describe "a tincture's address" do
    # The tinctures are a person's, in their own athanor, and the
    # credentials are that person's there.
    setup do
      {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      athanor = Sanctum.Test.People.athanor!(user)
      ctx = Sanctum.TestContext.issuer!(%{ctx | athanor_id: athanor.id})
      versions!(ctx)

      {:ok, %{api_key: key}} =
        Sanctum.TestContext.create_key(ctx, %{
          name: "tincture-address-key-#{:rand.uniform(1_000_000)}",
          scope: ["execute", "entry_read", "storage_read"]
        })

      {:ok, session} = Sanctum.TestContext.create_session(ctx)

      {:ok, established} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          entry: :loopback,
          via: :screen
        )

      %{api_key: key, session: session, ctx: established, slug: athanor.slug}
    end

    test "answers not found, signed in or not, while a version's files under their asset " <>
           "credential are served",
         %{api_key: key, session: session, ctx: ctx, slug: slug} do
      paths =
        for name <- ["auth-dash", "other-dash"],
            file <- ["", "/index.html", "/app.js", "/style.css", "/data.db"],
            do: "/t/@#{slug}/local/#{name}#{file}"

      signed_in =
        Plug.Test.init_test_session(build_conn(), %{
          CyfrWeb.ContextGuard.session_key() => session.token,
          instance: Arca.Test.SuiteBoot.instance().id
        })

      askers = [
        {"nobody", build_conn()},
        {"a signed-in browser", signed_in},
        {"a key's bearer", put_req_header(build_conn(), "authorization", "Bearer #{key}")},
        {"a session's bearer",
         put_req_header(build_conn(), "authorization", "Bearer #{session.token}")}
      ]

      for {who, conn} <- askers, path <- paths do
        answer = get(conn, path)
        assert {who, path, answer.status} == {who, path, 404}
        refute answer.resp_body =~ "Auth"
        refute answer.resp_body =~ "Other"
      end

      {:ok, %{credential: credential}} =
        Sanctum.TinctureAuth.mint_asset_credential(ctx, release_digest("auth-dash"))

      page =
        get(
          build_conn(),
          Prima.TinctureUrl.asset_path(credential, ["local", "auth-dash", "1.0.0", "index.html"])
        )

      assert page.status == 200
      assert page.resp_body =~ "Auth"
    end
  end

  # ── A tincture version under its asset credential ────────────────

  describe "a tincture version under its asset credential" do
    setup do
      # The credential is minted from the reader's own session: a private
      # app's files are theirs to read while that session and their
      # athanor stand, not anyone's who has the URL. The versions are in the
      # reader's own athanor, where they work.
      {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      own = Sanctum.Test.People.athanor!(user)
      reader = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
      {:ok, session} = Sanctum.TestContext.create_session(reader)

      {:ok, ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          entry: :loopback,
          via: :screen
        )

      %{auth: auth} = versions!(ctx)

      {:ok, reader: reader, session: session, ctx: ctx, auth: auth}
    end

    defp credential(ctx, name \\ "auth-dash") do
      {:ok, %{credential: credential}} =
        Sanctum.TinctureAuth.mint_asset_credential(ctx, release_digest(name))

      credential
    end

    # The asset credential's window set to `seconds`, beside whatever the
    # run installed, and restored after.
    defp window!(seconds) do
      previous = Arca.PlatformSettings.installed()

      on_exit(fn ->
        if previous,
          do: Arca.PlatformSettings.install_defaults!(previous),
          else: Arca.PlatformSettings.uninstall()
      end)

      Arca.PlatformSettings.install_defaults!(
        Map.merge(previous || %{}, %{
          "asset_credential_window_s" => %{default: seconds, stale: :serve}
        })
      )
    end

    defp served(credential, file, name \\ "auth-dash"),
      do: Prima.TinctureUrl.asset_path(credential, ["local", name, "1.0.0" | file])

    test "a version whose stored manifest does not decode is not found, its pages and files alike",
         %{conn: conn, ctx: ctx} do
      for name <- undecodable_versions!(ctx), {file, _bytes} <- @undecodable_files do
        answer = get(conn, served(credential(ctx, name), [file], name))
        assert {name, file, answer.status} == {name, file, 404}
      end
    end

    test "serves the entry page with the SDK, based under the credential's own path",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx)
      page = get(conn, served(credential, ["index.html"]))

      assert page.status == 200
      assert page.resp_body =~ "Auth"
      assert page.resp_body =~ "window.cyfr"

      base = Prima.TinctureUrl.asset_path(credential, ["local", "auth-dash", "1.0.0"]) <> "/"
      assert page.resp_body =~ ~s(<base href="#{base}">)

      # The document's policy is the frame's rules' derivation from the
      # version's declaration, with its sandbox: a direct navigation to
      # the page is never a first-party page of this origin.
      [csp] = get_resp_header(page, "content-security-policy")
      [_, nonce] = Regex.run(~r/'nonce-([A-Za-z0-9_-]+)'/, csp)
      {:ok, entry} = Compendium.inspect_entry(ctx, "t:local.auth-dash:1.0.0")
      manifest = entry["manifest"]

      assert csp ==
               Compendium.tincture_frame_policy(manifest, %{
                 endpoint:
                   Emissary.Web.TinctureAssets.endpoint_origin(
                     Plug.Test.conn(:get, "/")
                     |> CyfrWeb.ConnCase.admitted()
                     |> Sanctum.ClientIp.put_ingress(:loopback)
                   ),
                 nonce: nonce,
                 files: base
               })

      assert String.ends_with?(csp, "; sandbox allow-scripts allow-forms")
      assert get_resp_header(page, "referrer-policy") == ["no-referrer"]
    end

    test "a credential minted under a session at the private address serves nothing at the " <>
           "browser address",
         %{ctx: ctx} do
      Cyfr.Test.SanctumValues.browser!({:domain, Cyfr.Test.Instances.origin(:a)})
      Cyfr.Test.Instances.route_hosts!()
      path = served(credential(ctx), ["index.html"])

      # Refused as a credential whose source no longer stands, on the proxy
      # listener at the host that routes to this CYFR.
      assert get(CyfrWeb.ConnCase.at(build_conn(), :a), path).status == 403
      assert get(Sanctum.ClientIp.put_ingress(build_conn(), :loopback), path).status == 200
    end

    test "its pages, its files and their refusals refuse the camera, the microphone and screen capture",
         %{ctx: ctx} do
      credential = credential(ctx)

      for {what, status, path} <- [
            {"the entry", 200, served(credential, ["index.html"])},
            {"a file", 200, served(credential, ["app.js"])},
            {"no such file", 404, served(credential, ["none.html"])}
          ] do
        conn = get(build_conn(), path)

        assert {what, conn.status, get_resp_header(conn, "permissions-policy")} ==
                 {what, status, @devices_refused}
      end
    end

    test "serves the version's files, cached for no longer than the credential has left",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx)

      {:ok, %{remaining_s: left}} =
        Sanctum.TinctureAuth.verify_asset_credential(Arca.Test.SuiteBoot.instance(), credential,
          entry: :loopback
        )

      asset = get(conn, served(credential, ["app.js"]))
      assert asset.status == 200
      assert asset.resp_body =~ "auth app"
      # CORS required for sandboxed frames (opaque origin).
      assert get_resp_header(asset, "access-control-allow-origin") == ["*"]
      assert get_resp_header(asset, "referrer-policy") == ["no-referrer"]

      ["private, max-age=" <> seconds] = get_resp_header(asset, "cache-control")
      assert String.to_integer(seconds) in 1..left

      # A shorter window is a shorter lifetime.
      window!(60)
      short = credential(ctx)

      ["private, max-age=" <> seconds] =
        get_resp_header(get(build_conn(), served(short, ["app.js"])), "cache-control")

      assert String.to_integer(seconds) <= 60
    end

    test "compresses a script for a client that accepts it", %{conn: conn, ctx: ctx} do
      asset =
        conn
        |> put_req_header("accept-encoding", "gzip")
        |> get(served(credential(ctx), ["app.js"]))

      assert get_resp_header(asset, "content-encoding") == ["gzip"]
      assert :zlib.gunzip(asset.resp_body) == "// auth app"
    end

    test "a second HTML page gets the tincture's policy, not the asset lockdown",
         %{conn: conn, ctx: ctx, auth: auth} do
      # A multi-page tincture links from its entry to another page, served
      # as a document under its own policy: the asset lockdown would let
      # nothing on it load, and the shell could not frame it.
      Arca.Test.UnitFixtures.unit_write!(ctx, auth, "page2.html", "<html><body>Two</body></html>")
      credential = credential(ctx)
      page = get(conn, served(credential, ["page2.html"]))

      assert page.status == 200
      [csp] = get_resp_header(page, "content-security-policy")
      base = Prima.TinctureUrl.asset_path(credential, ["local", "auth-dash", "1.0.0"]) <> "/"
      assert csp =~ ~r{script-src https?://[^ ]+#{Regex.escape(base)} 'nonce-}
      assert csp =~ "frame-ancestors "
      assert csp =~ "; sandbox allow-scripts"
      refute csp =~ "frame-ancestors 'none'"
    end

    test "a non-HTML file keeps the locked-down policy", %{conn: conn, ctx: ctx} do
      asset = get(conn, served(credential(ctx), ["app.js"]))

      assert asset.status == 200
      [csp] = get_resp_header(asset, "content-security-policy")
      assert csp =~ "default-src 'none'"
    end

    test "a built entry is served from dist/, and its relative assets resolve there",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx, "built-dash")
      page = get(conn, served(credential, ["dist", "index.html"], "built-dash"))

      assert page.status == 200
      assert page.resp_body =~ "Built"

      base =
        Prima.TinctureUrl.asset_path(credential, ["local", "built-dash", "1.0.0", "dist"]) <> "/"

      assert page.resp_body =~ ~s(<base href="#{base}">)

      asset = get(build_conn(), served(credential, ["dist", "assets", "app.js"], "built-dash"))
      assert asset.status == 200
      assert asset.resp_body == "// built"
    end

    test "the credential never reaches the request path anything names the request by",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx)
      asset = get(conn, served(credential, ["app.js"]))

      assert asset.status == 200
      refute asset.request_path =~ credential
      assert asset.request_path == "/_s/[REDACTED]/local/auth-dash/1.0.0/app.js"
    end

    test "no telemetry span or call log names the credential, while routing still reads it",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx)
      test_pid = self()
      handler = "c1-scrub-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler,
          [
            [:phoenix, :endpoint, :start],
            [:phoenix, :endpoint, :stop],
            [:phoenix, :router_dispatch, :start]
          ],
          fn event, _measurements, %{conn: seen} = metadata, _config ->
            send(test_pid, {:seen, event, seen.request_path, Map.get(metadata, :route)})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      asset = get(conn, served(credential, ["app.js"]))
      assert asset.status == 200
      assert asset.resp_body =~ "auth app"

      redacted = "/_s/[REDACTED]/local/auth-dash/1.0.0/app.js"

      for event <- [[:phoenix, :endpoint, :start], [:phoenix, :endpoint, :stop]] do
        assert_received {:seen, ^event, ^redacted, _route}
      end

      # The dispatch names the route by its pattern, not the path.
      assert_received {:seen, [:phoenix, :router_dispatch, :start], ^redacted, "/_s/*path"}
      refute_received {:seen, _event, _path_with_credential, _route}
    end

    test "never serves a reserved file", %{conn: conn, ctx: ctx} do
      assert json_response(get(conn, served(credential(ctx), ["data.db"])), 404)["code"] ==
               "not_found"
    end

    test "serves only the version whose digest the credential names", %{conn: conn, ctx: ctx} do
      # Another tincture's path, a version the athanor does not hold, and a
      # credential for another digest: none is this credential's version.
      credential = credential(ctx)
      assert get(conn, served(credential, ["index.html"], "other-dash")).status == 404

      missing =
        Prima.TinctureUrl.asset_path(credential, ["local", "auth-dash", "9.9.9", "app.js"])

      assert get(build_conn(), missing).status == 404

      other = credential(ctx, "other-dash")
      assert get(build_conn(), served(other, ["app.js"])).status == 404
      assert get(build_conn(), served(other, ["style.css"], "other-dash")).status == 200

      # The version's identity is its release digest: a credential naming
      # its bare artifact digest, which a manifest change would leave
      # standing, opens nothing.
      {:ok, %{credential: artifact}} =
        Sanctum.TinctureAuth.mint_asset_credential(ctx, digest("auth-dash"))

      assert get(build_conn(), served(artifact, ["app.js"])).status == 404
    end

    test "a credential this server did not sign is refused by name", %{conn: conn} do
      forged = String.duplicate("A", 40) <> "." <> String.duplicate("B", 40)
      refused = get(conn, served(forged, ["app.js"]))
      assert json_response(refused, 401)["code"] == "unauthenticated"
      refute Enum.any?(get_resp_header(refused, "cache-control"), &(&1 =~ "private, max-age"))

      # A segment outside the credential grammar is no served file at all.
      assert get(build_conn(), "/_s/short/local/auth-dash/1.0.0/app.js").status == 404
    end

    test "a file requested after the window is refused", %{conn: conn, ctx: ctx} do
      window!(1)
      credential = credential(ctx)
      path = served(credential, ["app.js"])

      assert get(conn, path).status in [200, 401]

      wait_until(
        fn -> get(build_conn(), path).status == 401 end,
        5_000,
        "the one-second credential to expire"
      )

      assert json_response(get(build_conn(), path), 401)["code"] == "unauthenticated"
    end

    test "a retired source refuses the next request under its credential",
         %{conn: conn, ctx: ctx, session: session} do
      credential = credential(ctx)
      assert get(conn, served(credential, ["app.js"])).status == 200

      {:ok, :removed} =
        Sanctum.Session.destroy(Arca.Test.SuiteBoot.instance(), session.token, :loopback)

      gone = get(build_conn(), served(credential, ["app.js"]))
      assert json_response(gone, 403)["code"] == "forbidden"
      refute gone.resp_body =~ "auth app"
    end

    test "a key's allowlist holds its credential: admitted address served, other refused",
         %{reader: reader} do
      {:ok, %{api_key: key}} =
        Sanctum.TestContext.create_key(reader, %{
          name: "allowlisted-#{:rand.uniform(1_000_000)}",
          scope: ["execute", "entry_read", "storage_read"],
          ip_allowlist: ["127.0.0.1"]
        })

      {:ok, key_ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), {:api_key, key},
          client_ip: "127.0.0.1",
          via: :mcp
        )

      key_ctx = %{key_ctx | client_ip: "127.0.0.1"}
      path = served(credential(key_ctx), ["app.js"])

      assert get(build_conn(), path).status == 200

      elsewhere = get(%{build_conn() | remote_ip: {198, 51, 100, 1}}, path)
      assert json_response(elsewhere, 403)["code"] == "forbidden"
    end

    test "a store that cannot answer serves nothing", %{conn: conn, ctx: ctx} do
      path = served(credential(ctx), ["app.js"])
      Arca.Repo.query!("ALTER TABLE sessions RENAME TO sessions_unavailable")

      asset = get(conn, path)
      assert json_response(asset, 503)["code"] == "unavailable"
      assert get_resp_header(asset, "retry-after") == ["5"]
      refute asset.resp_body =~ "auth app"
    end

    test "a registry that cannot say which version it holds serves nothing, and says so",
         %{conn: conn, ctx: ctx} do
      path = served(credential(ctx), ["app.js"])
      Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

      asset = get(conn, path)
      assert json_response(asset, 503)["code"] == "unavailable"
      refute asset.resp_body =~ "auth app"
    end
  end

  # ── A visit's files: the owner's release, through the share ─────

  describe "a visit's files" do
    # Ada owns the versions and shares auth-dash; Bob visits it, from an
    # athanor of his own.
    setup do
      ada = signed_in!()
      bob = signed_in!()
      %{auth: auth} = versions!(ada.ctx)
      {:ok, ada: ada, bob: bob, auth: auth}
    end

    defp signed_in! do
      {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      own = Sanctum.Test.People.athanor!(user)
      issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
      {:ok, session} = Sanctum.TestContext.create_session(issuer)

      {:ok, ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          entry: :loopback,
          via: :screen
        )

      %{ctx: ctx, user: user}
    end

    defp share!(owner, audience) do
      {:ok, share} =
        Sanctum.TestContext.confirming(
          owner.ctx,
          &Sanctum.Shares.create(&1, Map.put(audience, :tincture, "t:local.auth-dash"))
        )

      share
    end

    # The window a visit of `share` opens: its asset credential, naming
    # the share, at the owner's release.
    defp window(visitor, share) do
      {:ok, %{credential: credential}} =
        Sanctum.TinctureAuth.mint_asset_credential(
          visitor.ctx,
          release_digest("auth-dash"),
          share.id
        )

      credential
    end

    defp page(credential),
      do: get(build_conn(), served(credential, ["index.html"]))

    test "a visitor with nothing installed, then with another release of that name, draws the " <>
           "owner's release at the window's digest, from the owner's athanor",
         %{ada: ada, bob: bob} do
      window = window(bob, share!(ada, %{audience: "everyone"}))

      assert %{status: 200, resp_body: body} = page(window)
      assert body =~ "Auth"

      assert %{status: 200, resp_body: "// auth app"} =
               get(build_conn(), served(window, ["app.js"]))

      # Bob installs a release of his own under that name and version: the
      # window still reads Ada's.
      stored_version!(
        "auth-dash",
        Jason.encode!(%{"name" => "auth-dash", "version" => "1.0.0", "publisher" => "local"}),
        [{"index.html", "<html><head></head><body>Bobs</body></html>"}],
        bob.ctx
      )

      assert %{status: 200, resp_body: body} = page(window)
      assert body =~ "Auth"
      refute body =~ "Bobs"

      # Bob's own credential for that digest reads nothing of Ada's.
      {:ok, %{credential: own}} =
        Sanctum.TinctureAuth.mint_asset_credential(bob.ctx, release_digest("auth-dash"))

      refute page(own).resp_body =~ "Auth"
    end

    test "revoking one of two shares of one tincture refuses its window's files while the " <>
           "other's are served; so does an audience narrowed past the visitor and a seat ended",
         %{ada: ada, bob: bob} do
      thread = Cyfr.Test.ShareFixtures.thread!([ada.user.id, bob.user.id], "Visits")
      apart = Cyfr.Test.ShareFixtures.thread!([ada.user.id], "Apart")
      everyone = share!(ada, %{audience: "everyone"})
      to_thread = share!(ada, %{audience: "thread", thread_id: thread.id})
      [wide, narrow] = [window(bob, everyone), window(bob, to_thread)]

      assert page(wide).status == 200
      assert page(narrow).status == 200

      {:ok, _took} =
        Sanctum.Shares.revoke(ada.ctx, to_thread.id, Map.take(to_thread, [:audience, :thread_id]))

      assert %{status: 404} = page(narrow)
      assert page(wide).status == 200

      # The everyone share narrowed onto a thread Bob has no seat in.
      {:ok, %{direction: _}} =
        Sanctum.Shares.set_audience(ada.ctx, %{
          share_id: everyone.id,
          audience: "thread",
          thread_id: apart.id,
          expected: %{audience: "everyone", thread_id: nil}
        })

      assert %{status: 404} = page(wide)

      # A share to the thread Bob sits in, then Bob's seat ended.
      seated = share!(ada, %{audience: "thread", thread_id: thread.id})
      window = window(bob, seated)
      assert page(window).status == 200
      :ok = Cyfr.Test.ShareFixtures.leave!(thread, bob)
      assert %{status: 404} = page(window)

      # The owner's own credential for the release serves it all along.
      assert page(credential(ada.ctx)).status == 200
    end
  end

  describe "transport rate limiting" do
    # The shipped ceiling of a version's files under one asset credential:
    # 300 requests a minute (`Emissary.Router`'s `:tincture_asset`
    # pipeline). The suite lifts it (`:tincture_rate_limit_max` in
    # config/test.exs); these tests remove that, from a clean slate, since
    # earlier tests here counted under it.
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      Prima.Test.Env.delete_app_env(:cyfr, :tincture_rate_limit_max)

      {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      own = Sanctum.Test.People.athanor!(user)
      reader = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
      {:ok, session} = Sanctum.TestContext.create_session(reader)

      {:ok, ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          entry: :loopback,
          via: :screen
        )

      versions!(ctx)

      {:ok, %{credential: credential}} =
        Sanctum.TinctureAuth.mint_asset_credential(ctx, release_digest("other-dash"))

      {:ok, credential: credential}
    end

    test "requests for a version's files past the shipped 300 a minute get 429",
         %{credential: credential} do
      path =
        Prima.TinctureUrl.asset_path(credential, ["local", "other-dash", "1.0.0", "style.css"])

      for _ <- 1..300 do
        assert get(build_conn(), path).status == 200
      end

      blocked = get(build_conn(), path)
      assert blocked.status == 429
      assert get_resp_header(blocked, "retry-after") != []
    end
  end
end
