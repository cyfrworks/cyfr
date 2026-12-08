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
  # publish check, with `files` beside its manifest and an active public
  # profile written as a commit would write one.
  defp public_version!(name, tincture, files) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => tincture
    }

    stored_version!(name, Jason.encode!(manifest), files)
  end

  # The same, with the row's manifest column stored as it is given: valid
  # JSON, JSON that is no object, text that is not JSON, or none at all,
  # in `ctx`'s athanor.
  defp stored_version!(name, stored, files, ctx \\ Sanctum.TestContext.local()) do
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

    {:ok, _} =
      Arca.Test.Writers.put_profile(%{
        id: "prof_#{name}_#{:rand.uniform(1_000_000)}",
        athanor_id: ctx.athanor_id,
        source_ref: "t:local.#{name}",
        kind: "public",
        label: "public",
        status: "active"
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

  defp undecodable_versions!(ctx \\ Sanctum.TestContext.local()) do
    for {name, stored} <- @undecodable,
        do: stored_version!(name, stored, @undecodable_files, ctx)

    Map.keys(@undecodable)
  end

  # Each of `paths` under `name`'s address answers exactly as the same
  # request under a tincture that does not exist.
  defp assert_not_public(name, paths) do
    for path <- paths do
      served = get(build_conn(), "/t/@test/local/#{name}#{path}")
      absent = get(build_conn(), "/t/@test/local/nonexistent#{path}")
      assert json_response(absent, 404)["code"] == "not_found"

      assert {name, path, served.status, get_resp_header(served, "content-type"),
              served.resp_body} ==
               {name, path, absent.status, get_resp_header(absent, "content-type"),
                absent.resp_body}
    end
  end

  # The suite's versions, written into `ctx`'s athanor: a private
  # tincture (auth-dash), public ones with their active public profiles
  # (pub-dash, rl-dash, nl-dash, built-dash), registered as a commit
  # would have registered them.
  defp versions!(ctx) do
    # ── Private tincture (auth-dash) ─────────────────────────────────
    private_manifest = %{
      "name" => "auth-dash",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{
        "entry" => "index.html",
        "window" => %{"width" => 800, "height" => 600}
      }
    }

    private =
      Arca.Test.UnitFixtures.tenant_entry!(
        ctx,
        "t",
        "local",
        "auth-dash",
        "1.0.0",
        manifest: private_manifest,
        files: [
          {"index.html", "<html><head></head><body>Auth</body></html>"},
          {"app.js", "// auth app"},
          {"data.db", "secret db"}
        ]
      )

    # ── Public tincture (pub-dash) ───────────────────────────────────
    public_manifest = %{
      "name" => "pub-dash",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{
        "entry" => "index.html",
        "connect" => ["*.supabase.co"]
      },
      "dependencies" => %{
        "static" => [
          %{"ref" => "r:local.echo", "reason" => "echo test"}
        ]
      }
    }

    public =
      Arca.Test.UnitFixtures.tenant_entry!(
        ctx,
        "t",
        "local",
        "pub-dash",
        "1.0.0",
        manifest: public_manifest,
        files: [
          {"index.html", "<html><head></head><body>Public</body></html>"},
          {"style.css", "body { margin: 0; }"}
        ]
      )

    # ── Register entries ─────────────────────────────────────────────
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    rl_manifest = %{public_manifest | "name" => "rl-dash"}

    # A manifest whose connect list carries a control character: the domain
    # check has to reject it before it reaches a response header.
    nl_manifest =
      public_manifest
      |> Map.put("name", "nl-dash")
      |> put_in(["tincture", "connect"], ["evil.com\n", "ok.example.com"])

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "nl-dash", "1.0.0",
      manifest: nl_manifest,
      files: [{"index.html", "<html><head></head><body>NL</body></html>"}]
    )

    # A built tincture: its entry and assets live in the build's dist/.
    built_manifest =
      public_manifest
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

    for {name, manifest} <- [
          {"auth-dash", private_manifest},
          {"pub-dash", public_manifest},
          {"rl-dash", rl_manifest},
          {"nl-dash", nl_manifest},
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

    # ── Public tincture with a rate-limited policy (rl-dash) ─────────
    # Dedicated fixture for the fail-closed test: its policy carries a rate
    # limit from the start, so the test swaps no policy and invalidates no
    # cache mid-test.
    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "rl-dash", "1.0.0",
      manifest: rl_manifest,
      files: [{"index.html", "<html><head></head><body>RL</body></html>"}]
    )

    # A tincture is public by its published profile. Each public fixture
    # gets an active public profile; its rates ride the authority path.

    for name <- ["pub-dash", "rl-dash", "nl-dash", "built-dash"] do
      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof_#{name}_#{:rand.uniform(1_000_000)}",
          athanor_id: ctx.athanor_id,
          source_ref: "t:local.#{name}",
          kind: "public",
          label: "public",
          status: "active"
        })
    end

    acknowledged!(ctx)

    %{private: private, public: public}
  end

  setup do
    base = Path.join(System.tmp_dir!(), "tincture_ctrl_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    # The athanor behind the test context must exist as an active row: the
    # `/t/<athanor>/…` route resolves it by slug ("test") before any lookup.
    _athanor = Sanctum.TestContext.athanor!()

    on_exit(fn ->
      File.rm_rf!(base)
    end)

    versions!(Sanctum.TestContext.local())
  end

  # ── A private tincture at its address: served to nobody ─────────

  # A private tincture's files are served only under an asset credential
  # in their path; its address answers as a missing tincture does, whatever
  # credential the request carries.
  describe "private tincture at its address" do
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
      %{api_key: key, session: session, address: "/t/@#{athanor.slug}/local/auth-dash"}
    end

    test "is not found without a credential", %{conn: conn, address: address} do
      assert get(conn, address).status == 404
      assert get(build_conn(), address <> "/app.js").status == 404
      assert get(build_conn(), address <> "/data.db").status == 404
    end

    test "is not found under an Authorization bearer", %{
      api_key: key,
      session: session,
      address: address
    } do
      for bearer <- [key, session.token],
          path <- [address, address <> "/app.js"] do
        conn = build_conn() |> put_req_header("authorization", "Bearer #{bearer}") |> get(path)
        assert json_response(conn, 404)["code"] == "not_found", path
        refute conn.resp_body =~ "Auth"
      end
    end
  end

  # ── Public tincture (no auth needed) ─────────────────────────────

  describe "public tincture — unauthenticated" do
    test "a version whose stored manifest does not decode is not public" do
      for name <- undecodable_versions!() do
        assert_not_public(name, ["", "/index.html", "/app.js", "/style.css"])
      end
    end

    test "serves index.html without authentication", %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash")
      assert conn.status == 200
      assert conn.resp_body =~ "Public"
    end

    test "serves a frame: the tincture routes read no session to refuse it for",
         %{conn: conn} do
      page = conn |> put_req_header("sec-fetch-dest", "iframe") |> get("/t/@test/local/pub-dash")
      assert page.status == 200
      assert page.resp_body =~ "Public"

      asset =
        build_conn()
        |> put_req_header("sec-fetch-dest", "iframe")
        |> get("/t/@test/local/pub-dash/style.css")

      assert asset.status == 200
    end

    test "its policy is the frame's rules' derivation, sandboxed like a private one's",
         %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash")
      [csp] = get_resp_header(conn, "content-security-policy")
      [_, nonce] = Regex.run(~r/'nonce-([A-Za-z0-9_-]+)'/, csp)

      {:ok, entry} =
        Compendium.inspect_entry(Sanctum.TestContext.local(), "t:local.pub-dash:1.0.0")

      manifest = entry["manifest"]

      # The policy is the frame's rules' derivation: connect-src names the
      # wire's routes, the stream connection over the endpoint's WebSocket
      # origin (`ws` for `http`, `wss` for `https`), the files at the
      # tincture's address and the declared domains, never `'self'`, and
      # the document is sandboxed.
      endpoint =
        Emissary.Web.TinctureAssets.endpoint_origin(
          Plug.Test.conn(:get, "/")
          |> CyfrWeb.ConnCase.admitted()
          |> Sanctum.ClientIp.put_ingress(:loopback)
        )

      files = "/t/@test/local/pub-dash/"

      assert csp ==
               Compendium.tincture_frame_policy(manifest, %{
                 endpoint: endpoint,
                 nonce: nonce,
                 files: files
               })

      "http" <> rest = endpoint

      assert csp =~
               "connect-src #{endpoint}/_f/v1/action #{endpoint}/_f/v1/invoke " <>
                 "ws#{rest}/_f/v1/socket #{endpoint}#{files} https://*.supabase.co;"

      assert csp =~ "img-src #{endpoint}#{files} data: blob:;"
      refute csp =~ "connect-src 'self'"
      assert String.ends_with?(csp, "; sandbox allow-scripts")

      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
      # The address follows the latest version, so it is revalidated.
      assert get_resp_header(conn, "cache-control") == ["no-cache"]
    end

    test "a connect domain with a trailing newline is rejected, not put in a header",
         %{conn: conn} do
      # `~r/^…$/` matches before a trailing newline in Elixir, so "evil.com\n"
      # passed the domain check, reached the CSP string, and
      # `put_resp_header/3` raised on the control character — a manifest could
      # 500 its own tincture's index for good, with nothing pointing at the
      # field. `\A…\z` is the anchor that means what this check meant.
      conn = get(conn, "/t/@test/local/nl-dash")

      assert conn.status == 200
      [csp] = get_resp_header(conn, "content-security-policy")
      refute csp =~ "evil.com"
      assert csp =~ "https://ok.example.com"
      refute csp =~ "\n"
    end

    test "a second HTML page gets the tincture's CSP, not the asset lockdown",
         %{conn: conn, public: public} do
      # A multi-page tincture links from its entry to another page. That page
      # is served by the ASSET route, whose pipeline sets
      # `default-src 'none'; frame-ancestors 'none'` — right for a script,
      # fatal for a document: nothing on the page could load and the iframe
      # could not frame it.
      Arca.Test.UnitFixtures.unit_write!(
        Sanctum.TestContext.local(),
        public,
        "page2.html",
        "<html><body>Two</body></html>"
      )

      conn = get(conn, "/t/@test/local/pub-dash/page2.html")

      assert conn.status == 200
      [csp] = get_resp_header(conn, "content-security-policy")
      # The page's own policy, which loads its scripts from the tincture's
      # files and names the shell as its frame's ancestor.
      assert csp =~ ~r{script-src https?://[^ ]+/t/@test/local/pub-dash/ 'nonce-}
      assert csp =~ "frame-ancestors "
      assert csp =~ "; sandbox allow-scripts"
      refute csp =~ "frame-ancestors 'none'"
    end

    test "its pages, its files and their refusals refuse the camera, the microphone and screen capture",
         %{public: public} do
      Arca.Test.UnitFixtures.unit_write!(
        Sanctum.TestContext.local(),
        public,
        "page2.html",
        "<html><body>Two</body></html>"
      )

      for {path, status} <- [
            {"/t/@test/local/pub-dash", 200},
            {"/t/@test/local/pub-dash/page2.html", 200},
            {"/t/@test/local/pub-dash/style.css", 200},
            {"/t/@test/local/no-such-dash", 404},
            {"/t/@test/local/pub-dash/none.html", 404}
          ] do
        conn = get(build_conn(), path)

        assert {path, conn.status, get_resp_header(conn, "permissions-policy")} ==
                 {path, status, @devices_refused}
      end
    end

    test "a non-HTML asset keeps the locked-down header", %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash/style.css")

      assert conn.status == 200
      [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "default-src 'none'"
    end

    test "injects plain base tag (no token) for public tincture", %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash")
      assert conn.resp_body =~ ~s(<base href="/t/@test/local/pub-dash/">)
      refute conn.resp_body =~ "_s/"
    end

    test "a built entry is served from dist/, and its relative assets resolve there",
         %{conn: conn} do
      page = get(conn, "/t/@test/local/built-dash")
      assert page.status == 200
      assert page.resp_body =~ "Built"
      assert page.resp_body =~ ~s(<base href="/t/@test/local/built-dash/dist/">)

      asset = get(build_conn(), "/t/@test/local/built-dash/dist/assets/app.js")
      assert asset.status == 200
      assert asset.resp_body == "// built"
    end

    test "returns 404 for nonexistent tincture (indistinguishable from private)", %{conn: conn} do
      conn = get(conn, "/t/@test/local/nonexistent")
      assert conn.status == 404
    end

    test "a canvas version is never served on the public route, even with a public profile" do
      # A public profile written as a commit would write one, which no
      # staging mints for a canvas.
      :ok =
        public_version!(
          "canvas-dash",
          %{
            "canvas" => %{},
            "entry" => "index.html"
          },
          [
            {"index.html", "<html><head></head><body>Canvas</body></html>"},
            {"app.js", "cyfr.ready();"},
            {"style.css", "body { margin: 0; }"}
          ]
        )

      # Its address, its page, its script and its other files each answer
      # exactly as the same request for a tincture that does not exist.
      assert_not_public("canvas-dash", ["", "/index.html", "/app.js", "/style.css"])

      # A tincture that is no canvas is still served at its address.
      page = get(build_conn(), "/t/@test/local/pub-dash")
      assert page.status == 200
      assert page.resp_body =~ "Public"
      assert get(build_conn(), "/t/@test/local/pub-dash/style.css").status == 200
    end

    test "a version whose declaration today's rules refuse is never served on the public route, even with a public profile" do
      # Installed past the publish check, as a rules change after install
      # leaves a version: a placement the rules no longer name, with a page
      # or a script for its entry, and a canvas off its templates. Each is
      # held as a canvas.
      plants = [
        {"desk-dash", %{"frame" => %{"placement" => "desktop"}, "entry" => "index.html"}},
        {"desk-js", %{"frame" => %{"placement" => "desktop"}, "entry" => "main.js"}},
        {"off-canvas", %{"canvas" => %{}, "entry" => "main.js"}}
      ]

      for {name, tincture} <- plants do
        assert {:error, _refused} = Compendium.tincture_declaration(%{"tincture" => tincture})

        :ok =
          public_version!(name, tincture, [
            {"index.html", "<html><head></head><body>Desk</body></html>"},
            {"main.js", "const t = \"<head></head>\";\n"},
            {"style.css", "body { margin: 0; }"}
          ])

        assert_not_public(name, ["", "/index.html", "/main.js", "/style.css"])
      end

      # A tincture whose declaration the rules read is still served.
      assert get(build_conn(), "/t/@test/local/pub-dash").status == 200
    end

    test "does not serve a public tincture from a different athanor", %{conn: conn} do
      # pub-dash is public in the test athanor; another athanor must not
      # resolve it (athanor isolation), an unknown athanor is a 404 too, and
      # so is the test athanor's bare slug: the segment is `@<namespace>`.
      {:ok, _} =
        Sanctum.Tenancy.Athanors.create(Arca.Test.SuiteBoot.instance(), %{
          name: "Other",
          slug: "other",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: "test"
        })

      assert get(conn, "/t/@other/local/pub-dash").status == 404
      assert get(conn, "/t/@nobody/local/pub-dash").status == 404
      assert get(conn, "/t/test/local/pub-dash").status == 404
    end

    test "an athanor the store cannot resolve is a 503, never a 404", %{conn: conn} do
      assert get(conn, "/t/@test/local/pub-dash").status == 200

      # The route's athanor segment is read before any lookup; with the
      # table gone the store cannot say whether it exists.
      Arca.Repo.query!("ALTER TABLE athanors RENAME TO athanors_unavailable")

      for path <- ["/t/@test/local/pub-dash", "/t/@test/local/pub-dash/style.css"] do
        refused = get(build_conn(), path)
        assert json_response(refused, 503)["code"] == "unavailable"
        assert get_resp_header(refused, "retry-after") == ["5"]
        refute refused.resp_body =~ "Public"
      end
    end

    for path <- ["/t/@test/local/pub-dash", "/t/@test/local/pub-dash/style.css"] do
      test "a registry that cannot answer for a public tincture is a 503, never a 404 or a " <>
             "crash: #{path}",
           %{conn: conn} do
        assert get(conn, "/t/@test/local/pub-dash").status == 200

        # The athanor and the public profile resolve; the version cannot.
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

        refused = get(build_conn(), unquote(path))
        assert json_response(refused, 503)["code"] == "unavailable"
        assert get_resp_header(refused, "retry-after") == ["5"]
        refute refused.resp_body =~ "Public"
      end
    end

    for path <- [
          "/t/@test/local/pub-dash",
          "/t/@test/local/pub-dash/style.css",
          "/t/@test/local/auth-dash",
          "/t/@test/local/nonexistent"
        ] do
      test "a profile store that cannot answer is a 503 for a public, a private and an absent " <>
             "tincture alike, never a 404: #{path}" do
        Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

        refused = get(build_conn(), unquote(path))
        assert json_response(refused, 503)["code"] == "unavailable"
        assert get_resp_header(refused, "retry-after") == ["5"]
        refute refused.resp_body =~ "Public"
      end
    end
  end

  # ── Assets (no auth required) ────────────────────────────────────

  describe "assets — public tinctures" do
    test "serves public tincture assets with CORS header", %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash/style.css")
      assert conn.status == 200
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert get_resp_header(conn, "cache-control") == ["public, max-age=3600"]
    end

    test "returns 404 for asset requests for unknown tincture", %{conn: conn} do
      conn = get(conn, "/t/@test/local/no-such-tincture/app.js")
      assert conn.status == 404
    end

    test "blocks data.db for public tincture", %{conn: conn} do
      conn = get(conn, "/t/@test/local/pub-dash/data.db")
      assert conn.status == 404
    end
  end

  # ── A private tincture version under its asset credential ────────

  describe "a private tincture version under its asset credential" do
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
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token, entry: :loopback)

      versions!(ctx)

      {:ok, reader: reader, session: session, ctx: ctx}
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

      assert String.ends_with?(csp, "; sandbox allow-scripts")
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

    test "the credential never reaches the request path anything names the request by",
         %{conn: conn, ctx: ctx} do
      credential = credential(ctx)
      asset = get(conn, served(credential, ["app.js"]))

      assert asset.status == 200
      refute asset.request_path =~ credential
      assert asset.request_path == "/_s/[REDACTED]/local/auth-dash/1.0.0/app.js"
    end

    test "no telemetry span or request log names the credential, while routing still reads it",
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
      assert get(conn, served(credential, ["index.html"], "pub-dash")).status == 404

      missing =
        Prima.TinctureUrl.asset_path(credential, ["local", "auth-dash", "9.9.9", "app.js"])

      assert get(build_conn(), missing).status == 404

      other = credential(ctx, "pub-dash")
      assert get(build_conn(), served(other, ["app.js"])).status == 404
      assert get(build_conn(), served(other, ["style.css"], "pub-dash")).status == 200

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
          client_ip: "127.0.0.1"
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

  describe "transport rate limiting" do
    # The shipped ceilings, per address and tincture in a minute: 60 page
    # requests and 300 asset requests (`Emissary.Router`'s `:tincture` and
    # `:tincture_asset` pipelines). The suite lifts them
    # (`:tincture_rate_limit_max` in config/test.exs); these tests remove
    # that, from a clean slate, since earlier tests here counted under it.
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      Prima.Test.Env.delete_app_env(:cyfr, :tincture_rate_limit_max)
      :ok
    end

    test "page requests past the shipped 60 a minute get 429 with retry-after" do
      for _ <- 1..60 do
        assert get(build_conn(), "/t/@test/local/pub-dash").status == 200
      end

      blocked = get(build_conn(), "/t/@test/local/pub-dash")
      assert blocked.status == 429
      assert get_resp_header(blocked, "retry-after") != []

      # Other tinctures are unaffected (separate bucket key).
      assert get(build_conn(), "/t/@test/local/auth-dash").status != 429
    end

    test "asset requests past the shipped 300 a minute get 429" do
      for _ <- 1..300 do
        assert get(build_conn(), "/t/@test/local/pub-dash/style.css").status == 200
      end

      assert get(build_conn(), "/t/@test/local/pub-dash/style.css").status == 429
    end
  end
end
