# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.TwoCyfrsTest do
  @moduledoc """
  Two CYFRs in one BEAM, at the endpoint. A is the suite's CYFR, B is
  opened beside it (`Cyfr.Test.Instances`) and seeded with A's local ids;
  each case gives both files the same ids for what it makes itself (a
  session, a key, a webhook, a thread, a stored file's path). Every request
  goes through `CyfrWeb.Endpoint` on the proxy listener, at `a.cyfr.test`
  or `b.cyfr.test`, which the test resolver routes to A or B.

  For reading, writing and hearing: A's person reads, writes and hears A's;
  the same session, credential or token presented at B reads nothing,
  writes nothing of B's (B's file as a whole, `Cyfr.Test.Instances.file_digest/2`)
  and hears nothing.

  Proved elsewhere, and not again here: an upload token A's page signed
  joins nothing on B's socket (`CyfrWeb.UploadChannelTest`); a device's
  unlock ticket and an OAuth return's state minted at A are found and taken
  by nothing at B (`Sanctum.TwoCyfrsTest`).

  Not reached through the endpoint, so proved at the lowest public boundary
  that fails for the same reason: a WebSocket's connect (the console's
  socket, the device channel, a frame's stream), which `Phoenix.ConnTest`
  cannot upgrade, at its `connect/3` with the proxy listener's connect info
  (`CyfrWeb.LiveSocketTest`, `Emissary.TwoCyfrsTest`), and a view rendered
  at A taken at A's socket and not at B's (`CyfrWeb.LiveSocketTest`, "a
  LiveView's signed session"); a frame's credential
  of A refused at B before any row is read (`Sanctum.TwoCyfrsTest`); and an
  execution's event stream, a response the test adapter does not end while
  the run is live, whose credential is judged as every bearer here is.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import CyfrWeb.ConnCase, only: [at: 2]
  import Ecto.Query, only: [from: 2]
  import Emissary.Web.ConnCase, only: [mcp_post: 2]

  alias Arca.PlatformSettings, as: Store
  alias Cyfr.Test.Instances
  alias Sanctum.Test.DirectoryServer

  @endpoint CyfrWeb.Endpoint

  @moduletag :capture_log

  @session_key CyfrWeb.ContextGuard.session_key()

  # A setting the suite pins in no environment, which an administrator
  # changes through the settings tool and the Settings page.
  @setting "frame_invocation_max"

  # Each CYFR's setup token.
  @token_a String.duplicate("a1", 32)
  @token_b String.duplicate("b2", 32)

  # One browser, which asks at A and answers at B: its sign-in binding,
  # the session's CSRF token (a token's own form, or the browser is given
  # a new one), is the same at both.
  @binding Base.url_encode64("one-browser-signin")

  setup_all do
    %{b: Instances.open_b!(), tls: Sanctum.Test.DirectoryServer.tls()}
  end

  setup tags do
    Instances.checkout!(tags)
    Instances.route_hosts!()
    a = Instances.a()
    b = Instances.b()
    # A's browser address is its host on the proxy listener, as B's is.
    :ok = Cyfr.Test.SanctumValues.browser!(a, {:proxy, Instances.origin(:a)})
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    _person = Instances.owner!(a)
    _person = Instances.owner!(b)

    # The test athanor provisioned in each file, so no request starts its
    # fill (`Sanctum.Provisioning.start_provisioning/1`): a fill does not
    # wait for its request and would outlive the case, writing into B's
    # folder and file under whichever test holds them next.
    for instance <- [a, b], do: provisioned!(instance)
    %{a: a, b: b}
  end

  describe "setup and sign-in" do
    # Neither file holds a person, so each CYFR's setup is open to its own
    # setup token alone; each signs in through the scripted directory.
    setup %{a: a, b: b, tls: tls} do
      DirectoryServer.listen!()
      DirectoryServer.seam!(tls)
      dir = DirectoryServer.start!(tls)
      Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
      # The CYFR's setup token is its opening's (`Sanctum.open/2`): the
      # suite's way to give it one is the values' seam.
      :ok = Cyfr.Test.SanctumValues.setup_token!(a, @token_a)
      :ok = Cyfr.Test.SanctumValues.setup_token!(b, @token_b)

      for instance <- [a, b],
          do: Arca.Instance.bind(instance, fn -> Arca.Repo.delete_all(Arca.Schemas.User) end)

      %{dir: dir}
    end

    test "A's setup token opens A's setup and nothing at B", %{b: b} do
      shown!(setup_page(:a, @token_a), "Create your account", true)

      before = snapshot(b)
      {view, _html} = setup_view(:b)
      render_hook(view, "account_token", %{"token" => @token_a})
      assert_redirect(view, "/")
      unchanged!(b, before)

      shown!(setup_page(:b, @token_b), "Create your account", true)
    end

    test "a sign-in A's page asked for is taken by nothing at B and signs no one in there; then it signs in at A",
         %{b: b, dir: dir} do
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      # The account is a person of each CYFR, each by its own setup.
      admitted!(:a, @token_a, account)
      admitted!(:b, @token_b, account)

      {login_a, _html} = login_view(:a)
      login_a |> element(~s([data-test="sign-in"])) |> render_click()
      assert_push_event(login_a, "account:hop", %{url: url})
      answer = answer_of(url, account)

      before = snapshot(b)
      {login_b, _html} = login_view(:b)
      render_hook(login_b, "account_answer", %{"answer" => answer})
      _html = render_async(login_b, 5_000)
      refute_redirected(login_b)
      unchanged!(b, before)

      render_hook(login_a, "account_answer", %{"answer" => answer})
      assert {"/auth/passkey/complete/" <> _ticket, _flash} = assert_redirect(login_a, 5_000)
      settled!()
    end
  end

  describe "a session's cookie" do
    # B holds a session of the same id and token hash, of the same person,
    # at B's own address: only the cookie's issuer tells them apart.
    setup %{a: a, b: b} do
      token = session!(a, :a)
      twin_session!(token, b, :b)
      %{token: token}
    end

    test "reads A's console at A and nothing at B", %{a: a, b: b, token: token} do
      assert at_console(:a, cookie(a, token)).status == 200
      assert at_console(:b, cookie(b, token)).status == 200

      refused = at_console(:b, cookie(a, token))
      assert redirected_to(refused) =~ "/login"
    end

    test "signs out nothing of B's at B, and clears the cookie", %{a: a, b: b, token: token} do
      before = Instances.file_digest(b)

      conn =
        build_conn()
        |> at(:b)
        |> init_test_session(cookie(a, token))
        |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
        |> post("/auth/logout")

      assert redirected_to(conn) == "/login?error=signed_out"
      assert Instances.changed(before, Instances.file_digest(b)) == []
      assert at_console(:b, cookie(b, token)).status == 200
    end
  end

  describe "a session's bearer token" do
    setup do
      # The establish memo on, as the server runs it: a warm memo is what
      # a later request at the other CYFR would find.
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
      :ok
    end

    test "minted at A, B holding none, reads at A and nothing at B once A's memo is warm",
         %{a: a, b: b} do
      admin!(a)
      token = session!(a, :a)
      before = snapshot(b)

      assert {:ok, %{"settings" => _}} = settings(:a, token, %{"action" => "list"})
      assert settings(:b, token, %{"action" => "list"}) == {:status, 401}
      unchanged!(b, before)
    end

    # The same token hash in both files, of A's administrator in A and of
    # a person who is no administrator in B: by design B's session is
    # valid at B, and acts as B's person there.
    test "held by each file for its own person acts as each one's person, both ways round",
         %{a: a, b: b} do
      admin!(a)

      for first <- [:a, :b] do
        token = session!(a, :a)
        twin_session!(token, b, :b)
        before = snapshot(b)
        set = %{"action" => "set", "key" => @setting, "value" => "77"}

        for side <- if(first == :a, do: [:a, :b], else: [:b, :a]) do
          answer = settings(side, token, set)

          case side do
            :a -> assert match?({:ok, %{"value" => 77}}, answer)
            :b -> assert refused?(answer)
          end
        end

        unchanged!(b, before)
      end
    end
  end

  describe "an API key" do
    test "minted at A, B holding none, lists at A and is refused at B", %{a: a, b: b} do
      raw = key!(a, ["execute"])
      before = snapshot(b)

      assert {:ok, [_ | _]} = tools(:a, raw)
      assert tools(:b, raw) == {:status, 401}
      unchanged!(b, before)
    end

    # The same key hash and id in both files, A's key holding one scope
    # and B's another: by design B's key is valid at B, and lists what
    # B's key may call there.
    test "held by each file under its own scope lists each one's tools, both ways round",
         %{a: a, b: b} do
      orders =
        for first <- [:a, :b] do
          raw = key!(a, ["execute", "entry_read", "storage_read"])
          twin_key!(raw, b, ["admin"])
          before = snapshot(b)

          listed =
            for side <- if(first == :a, do: [:a, :b], else: [:b, :a]), into: %{} do
              {:ok, names} = tools(side, raw)
              {side, names}
            end

          unchanged!(b, before)
          listed
        end

      # Each CYFR lists its own key's tools whichever was asked first, and
      # the two keys' lists differ.
      assert [listed, listed] = orders
      refute listed.a == listed.b
    end
  end

  describe "administration" do
    # B holds A's session (its id and token hash) for the same person, who
    # is A's administrator and no administrator of B: by design the
    # session is valid at B, and B judges its person by B's file.
    setup %{a: a, b: b} do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
      admin!(a)
      token = session!(a, :a)
      twin_session!(token, b, :b)
      %{token: token}
    end

    test "A's administrator administers A; at B the session's person administers nothing",
         %{a: a, b: b, token: token} do
      # A's page first, so A's memo of the session is warm.
      view_a = settings_page!(:a, cookie(a, token))
      assert has_element?(view_a, "#allowlist")
      before = snapshot(b)

      view_b = settings_page!(:b, cookie(b, token))
      refute has_element?(view_b, "#allowlist")
      render_hook(view_b, "setting_save", %{"key" => @setting, "value" => "66"})
      assert Store.get(b, @setting) == {:error, :not_found}

      # A's cookie at B is no one's.
      assert {:redirect, "/login" <> _} =
               mounted(live(page_conn(:b, cookie(a, token)), settings_path()))

      # B's records here are its LiveView's, whose request ids the test
      # never sees: they are held to no request of A's.
      unchanged!(b, before, :pages)

      render_hook(view_a, "setting_save", %{"key" => @setting, "value" => "77"})
      assert {:ok, %{value: 77}} = Store.get(a, @setting)
    end
  end

  describe "the settings" do
    # Each CYFR's administrator on their own Settings page, each store
    # holding its own value of the setting.
    setup %{a: a, b: b} do
      admin!(a)
      admin!(b)
      {:ok, _} = Store.put(a, @setting, 11, revision(a), "test")
      {:ok, _} = Store.put(b, @setting, 22, revision(b), "test")

      %{
        view_a: settings_page!(:a, cookie(a, session!(a, :a))),
        view_b: settings_page!(:b, cookie(b, session!(b, :b)))
      }
    end

    test "each CYFR's page reads its own store", %{view_a: view_a, view_b: view_b} do
      assert setting_shown(view_a) == "11"
      assert setting_shown(view_b) == "22"
    end

    test "A's change is written at A alone, and B's page does not hear it; B's own it does",
         %{a: a, b: b, view_a: view_a, view_b: view_b} do
      at_b = revision!(view_b)
      before = snapshot(b)
      # A write to B's store that nothing announces: a page of B that read
      # its listing again would show its revision.
      {:ok, quiet} = Store.put(b, "device_label", "quiet", revision(b), "test")
      quiet_digest = snapshot(b)
      assert Instances.changed(elem(before, 0), elem(quiet_digest, 0)) == ["platform_settings"]

      render_hook(view_a, "setting_save", %{"key" => @setting, "value" => "77"})

      assert setting_shown(view_a) == "77"
      assert revision!(view_b) == at_b
      assert setting_shown(view_b) == "22"
      unchanged!(b, quiet_digest)

      # B's own change, saved on another of B's pages, which read the
      # quiet write: B's first page hears it and reads its listing again.
      other_b = settings_page!(:b, cookie(b, session!(b, :b)))
      render_hook(other_b, "setting_save", %{"key" => @setting, "value" => "55"})
      assert revision!(view_b) == quiet + 1
      assert setting_shown(view_b) == "55"
      assert {:ok, %{value: 77}} = Store.get(a, @setting)
    end
  end

  describe "a stored file" do
    # The same path in the same athanor of each CYFR, each holding its own
    # bytes; each CYFR's person signed in at its own host, by a session of
    # the same id and token hash in both files.
    setup %{a: a, b: b} do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)

      # A's storage is the suite's tree, whose rows roll back with the test
      # and whose bytes do not: what the cases write there is removed after
      # them, and none of it was there before. B's goes with B's folder.
      ours = "athanors/#{Sanctum.TestContext.athanor_id()}/objects/*/data/{twin,upload}.txt"
      written_a = fn -> Path.wildcard(Path.join(storage_root(a), ours)) end
      assert written_a.() == []
      on_exit(fn -> Enum.each(written_a.(), &File.rm!/1) end)

      for {instance, bytes} <- [{a, "of A"}, {b, "of B"}],
          do: {:ok, _} = Arca.Files.write(actor(instance), "data/twin.txt", bytes)

      token = session!(a, :a)
      twin_session!(token, b, :b)
      %{session_a: cookie(a, token), session_b: cookie(b, token)}
    end

    test "is read at each CYFR from its own storage, and A's session reads nothing at B",
         %{session_a: session_a, session_b: session_b} do
      assert download(:a, session_a, "data/twin.txt").resp_body == "of A"
      assert download(:b, session_b, "data/twin.txt").resp_body == "of B"

      refused = download(:b, session_a, "data/twin.txt")
      assert redirected_to(refused) =~ "/login"
    end

    test "written at A, by upload and by its editor, lands in A's storage alone",
         %{b: b, session_a: session_a, session_b: session_b} do
      # B's person reads first, so B's memo of the session is warm.
      assert download(:b, session_b, "data/twin.txt").resp_body == "of B"
      before = snapshot(b)
      listed_b = Arca.Files.list(actor(b), "data")
      tree_b = storage_tree(b)

      {:ok, view, _html} = live(page_conn(:a, session_a), athanor_path("/files") <> "?p=data")

      view
      |> file_input("#files-upload", :files, [
        %{name: "upload.txt", content: "uploaded at A", type: "text/plain"}
      ])
      |> render_upload("upload.txt")

      view |> element("#files-upload") |> render_submit()

      # The path B holds too, edited at A.
      view |> element("#files-entries button", "twin.txt") |> render_click()
      view |> element("#files-open button", "Edit") |> render_click()
      view |> form("#files-editor", %{"content" => "edited at A"}) |> render_submit()

      assert download(:a, session_a, "data/upload.txt").resp_body == "uploaded at A"
      assert download(:a, session_a, "data/twin.txt").resp_body == "edited at A"

      assert download(:b, session_b, "data/twin.txt").resp_body == "of B"
      assert download(:b, session_b, "data/upload.txt").status == 404
      assert Arca.Files.list(actor(b), "data") == listed_b
      # B's tree byte for byte: bytes written under a generation B's rows
      # never name are seen by no listing or download of B's.
      assert storage_tree(b) == tree_b
      unchanged!(b, before)
    end
  end

  describe "a webhook" do
    # The same webhook, by id and slug, in each CYFR, each with the secret
    # its own creation gave it.
    setup %{a: a, b: b} do
      test = self()
      handler = "two-cyfrs-webhook-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:cyfr, :emissary, :webhook, :invoke, :stop],
        fn _event, _measurements, %{request_id: id}, _config -> send(test, {:delivered, id}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      %{slug: slug, secret: secret_a} = webhook!(a)
      %{secret: secret_b} = webhook!(b, twin_of: slug)
      %{slug: slug, secret_a: secret_a, secret_b: secret_b}
    end

    test "A's signed delivery runs at A and is refused at B; B's own runs at B",
         %{b: b, slug: slug, secret_a: secret_a, secret_b: secret_b} do
      assert delivered!(deliver(:a, slug, secret_a))

      before = snapshot(b)
      assert deliver(:b, slug, secret_a).status == 401
      unchanged!(b, before)

      assert delivered!(deliver(:b, slug, secret_b))
    end
  end

  describe "the bus" do
    # The API keys page of the test athanor hears its CYFR's topic of the
    # athanor's keys and lists them again; the same athanor in each CYFR.
    setup %{a: a, b: b} do
      %{
        key_a: name!(key!(a, ["execute"]), a),
        keep_b: name!(key!(b, ["execute"]), b),
        spend_b: name!(key!(b, ["execute"]), b)
      }
    end

    test "a change at A is heard on A's pages and not on B's of the same athanor; B's own is",
         %{a: a, b: b, key_a: key_a, keep_b: keep_b, spend_b: spend_b} do
      session_a = cookie(a, session!(a, :a))
      session_b = cookie(b, session!(b, :b))
      [changing_a, hearing_a] = for _ <- 1..2, do: keys_page!(:a, session_a)
      [changing_b, hearing_b] = for _ <- 1..2, do: keys_page!(:b, session_b)
      shown!(render(hearing_a), key_a, true)

      # A rename in B's file that nothing announces: a page of B that
      # listed its keys again would show it.
      quiet = "quiet-" <> keep_b

      {1, _} =
        Arca.Instance.bind(b, fn ->
          Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.name == ^keep_b),
            set: [name: quiet]
          )
        end)

      changing_a |> element(~s([phx-click="revoke"][phx-value-id="#{key_a}"])) |> render_click()
      shown!(render(hearing_a), key_a, false)
      shown!(render(hearing_b), quiet, false)

      changing_b |> element(~s([phx-click="revoke"][phx-value-id="#{spend_b}"])) |> render_click()
      shown!(render(hearing_b), quiet, true)
    end
  end

  describe "a third file" do
    # C: a file of a third CYFR, opened once with the database checks on
    # (so its keyring's fingerprint is recorded) and closed, then opened
    # again with one thing wrong, as `Cyfr.InstancesOpeningTest` opens it.
    setup do
      Prima.Test.Env.put_app_env(:cyfr, :database_checks_enabled, true)
      {c, folder} = Instances.description(:c)
      on_exit(fn -> Instances.close!(c.id, folder) end)
      assert {:ok, _opened} = Cyfr.Instances.open(c)
      :ok = Instances.close!(c.id)
      %{c: c}
    end

    test "of a wrong schema is refused at its opening while A and B serve", %{c: c} do
      serving!(c)

      Instances.sql!(c.database, "UPDATE server_meta SET value = 'other' WHERE key = ?1", [
        Arca.SchemaFingerprint.key()
      ])

      assert {:error, {:wrong_schema, _sentence}} = Cyfr.Instances.open(c)
      serving!(c)
    end

    test "of a wrong keyring is refused at its opening while A and B serve", %{c: c} do
      serving!(c)
      wrong = %{c | keyring: Instances.keyring("other")}
      assert {:error, {:keyring, _sentence}} = Cyfr.Instances.open(wrong)
      serving!(c)
    end

    test "under another CYFR's id is refused at its opening while A and B serve", %{c: c} do
      other = %{c | id: Prima.Instance.new_id()}
      serving!(other)
      # Closed again if it opened, so a failure here fails this case alone.
      on_exit(fn -> Instances.close!(other.id) end)
      assert Cyfr.Instances.open(other) == {:error, :wrong_instance}
      serving!(other)
    end
  end

  # ---- helpers --------------------------------------------------------------

  # An API key of the test athanor's owner in `instance`, with `scope`.
  # Answers the key.
  defp key!(instance, scope) do
    ctx = %{Sanctum.TestContext.local() | instance: instance}
    issuer = Sanctum.TestContext.issuer!(%{ctx | user_id: Arca.Test.Actor.owner_id()})
    name = "twin-#{System.unique_integer([:positive])}"
    {:ok, %{api_key: raw}} = Sanctum.TestContext.create_key(issuer, %{name: name, scope: scope})
    raw
  end

  # The name of the key `raw` in `instance`'s file.
  defp name!(raw, instance) do
    hash = :crypto.hash(:sha256, raw)

    Arca.Instance.bind(instance, fn ->
      Arca.Repo.get_by!(Arca.Schemas.ApiKey, key_hash: hash).name
    end)
  end

  # The test athanor's API keys page at `side`, loaded.
  defp keys_page!(side, session) do
    {:ok, view, _html} = live(page_conn(side, session), athanor_path("/api-keys"))
    _html = render(view)
    view
  end

  # A key in `instance`'s file with `scope`, given the id, hash and prefix
  # of `raw`'s key in A's file.
  defp twin_key!(raw, instance, scope) do
    hash = :crypto.hash(:sha256, raw)

    original =
      Arca.Instance.bind(Instances.a(), fn ->
        Arca.Repo.get_by!(Arca.Schemas.ApiKey, key_hash: hash)
      end)

    made = :crypto.hash(:sha256, key!(instance, scope))

    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(
          from(k in Arca.Schemas.ApiKey, where: k.key_hash == ^made),
          set: [id: original.id, key_hash: hash, key_prefix: original.key_prefix]
        )
      end)

    :ok
  end

  # The tools `raw`'s bearer lists over MCP at `side`, by name.
  defp tools(side, raw) do
    conn =
      build_conn()
      |> at(side)
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> raw)
      |> mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
      |> sent()

    case {conn.status, conn.status == 200 && Jason.decode!(conn.resp_body)} do
      {200, %{"result" => %{"tools" => tools}}} ->
        {:ok, tools |> Enum.map(& &1["name"]) |> Enum.sort()}

      {status, _body} ->
        {:status, status}
    end
  end

  defp setup_view(side) do
    {:ok, view, html} = live(page_conn(side, %{"_csrf_token" => @binding}), "/setup")
    {view, html}
  end

  defp login_view(side) do
    {:ok, view, html} = live(page_conn(side, %{"_csrf_token" => @binding}), "/login")
    {view, html}
  end

  defp setup_page(side, token) do
    {view, _html} = setup_view(side)
    render_hook(view, "account_token", %{"token" => token})
  end

  # `account` admitted at `side` by its setup token: the setup page's
  # sign-in request, answered by the account's passkey on the sign-in
  # page, as the account pages hand it back.
  defp admitted!(side, token, account) do
    {view, _html} = setup_view(side)
    render_hook(view, "account_token", %{"token" => token})
    view |> element(~s([data-test="setup-sign-in"])) |> render_click()
    assert_push_event(view, "account:hop", %{url: url})

    {login, _html} = login_view(side)
    render_hook(login, "account_answer", %{"answer" => answer_of(url, account)})
    assert {"/auth/passkey/complete/" <> _ticket, _flash} = assert_redirect(login, 5_000)
    :ok
  end

  # The answer `account`'s passkey gives the sign-in request in the
  # account pages' address `url`.
  defp answer_of(url, account) do
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, map} = Prima.SignIn.parse_fragment(fragment)
    {:ok, request} = Prima.SignIn.decode(map)

    request
    |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
    |> Prima.SignIn.fragment()
  end

  # A webhook in `instance`'s test athanor on a registered entry; with
  # `twin_of:`, given that slug and the id A's webhook of it has. Answers
  # its slug and secret.
  defp webhook!(instance, opts \\ []) do
    ctx = %{Sanctum.TestContext.local() | instance: instance}

    # The fixtures act in the CYFR the process is bound to.
    {:ok, %{slug: made, secret: secret}} =
      Arca.Instance.bind(instance, fn ->
        Sanctum.Test.EntryHelpers.register_test_entry("hook", "1.0.0", "r", %{}, ctx)
        profile = Sanctum.Test.ConsentFixtures.bindable_profile(ctx, "r:local.hook")

        Sanctum.TestContext.create_webhook(ctx, %{
          name: "twin-hook",
          target_ref: "r:local.hook",
          function: "api#run",
          profile_id: profile,
          replay_protection: "none"
        })
      end)

    case Keyword.fetch(opts, :twin_of) do
      {:ok, slug} ->
        %{id: id} =
          Arca.Instance.bind(Instances.a(), fn ->
            Arca.Repo.get_by!(Arca.Schemas.Webhook, slug: slug)
          end)

        {1, _} =
          Arca.Instance.bind(instance, fn ->
            Arca.Repo.update_all(from(w in Arca.Schemas.Webhook, where: w.slug == ^made),
              set: [id: id, slug: slug]
            )
          end)

        %{slug: slug, secret: secret}

      :error ->
        %{slug: made, secret: secret}
    end
  end

  # A delivery to `slug` at `side`, signed with `secret`.
  defp deliver(side, slug, secret) do
    body = ~s({"event":"twin"})
    signature = :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)

    build_conn()
    |> at(side)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("x-cyfr-signature", "sha256=" <> signature)
    |> post("/hooks/" <> slug, body)
    |> sent()
  end

  # The delivery was accepted and its run ended.
  defp delivered!(conn) do
    assert conn.status == 200
    %{"request_id" => id} = Jason.decode!(conn.resp_body)
    assert_receive {:delivered, ^id}, 5_000
    true
  end

  # A `live/2` answer as a shape that holds no page: a page carries its
  # signed session, which a failing assertion must not print.
  defp mounted({:ok, _view, _html}), do: :mounted
  defp mounted({:error, {kind, %{to: to}}}), do: {kind, to}
  defp mounted(_other), do: :other

  # Whether a page shows `text`, asserted: a page carries its signed
  # sessions, which a failing match or call would print, so only the
  # answer is compared.
  defp shown!(html, text, expected) do
    shown = String.contains?(html, text)
    assert shown == expected
  end

  # The refused description `c` serves nothing, and A and B each still
  # serve their own person's console through the endpoint.
  defp serving!(c) do
    assert Cyfr.Instances.fetch(c.id) == :error
    assert Arca.Instance.lookup(c.id) == :none

    for {side, instance} <- [a: Instances.a(), b: Instances.b()] do
      assert at_console(side, cookie(instance, session!(instance, side))).status == 200
    end
  end

  # The test athanor of `instance`, as a person's call there acts.
  defp actor(instance), do: Prima.Actor.in_athanor(instance, Sanctum.TestContext.athanor_id())

  defp download(side, session, path),
    do: side |> page_conn(session) |> get(athanor_path("/files/download/" <> path)) |> sent()

  defp athanor_path(path) do
    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.get(Instances.a(), Sanctum.TestContext.athanor_id())

    PrismWeb.Focus.path(Sanctum.Tenancy.Athanors.route_slug(athanor), path)
  end

  defp settings_path, do: athanor_path("/settings")

  defp page_conn(side, session), do: build_conn() |> at(side) |> init_test_session(session)

  # The test athanor's Settings page at `side`, for the browser session
  # `session`, painted and loaded.
  defp settings_page!(side, session) do
    {:ok, view, _html} = live(page_conn(side, session), settings_path())
    PrismWeb.ConnCase.settled_render(view)
    view
  end

  defp revision!(view) do
    text = view |> element("#settings-revision") |> render()
    [_, revision] = Regex.run(~r/Store revision (\d+)/, text)
    String.to_integer(revision)
  end

  # The value the page's form for the setting shows.
  defp setting_shown(view) do
    html = view |> element("#setting-" <> @setting) |> render()
    [_, value] = Regex.run(~r/name="value"[^>]*value="([^"]*)"/, html)
    value
  end

  defp revision(instance) do
    {:ok, %{revision: revision}} = Store.all(instance)
    revision
  end

  # A session of the test athanor's owner in `instance`, made at `side`'s
  # browser address. Answers its token.
  defp session!(instance, side) do
    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: Arca.Test.Actor.owner_id(),
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, Instances.origin(side))
    token
  end

  # A session in `instance`'s file, made at `side`'s address, given the id,
  # token hash and prefix of `token`'s session in A's file.
  defp twin_session!(token, instance, side) do
    hash = Sanctum.Session.token_hash(token)
    original = session_row!(Instances.a(), hash)
    made = Sanctum.Session.token_hash(session!(instance, side))

    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(
          from(s in Arca.Schemas.Session, where: s.token_hash == ^made),
          set: [id: original.id, token_hash: hash, token_prefix: original.token_prefix]
        )
      end)

    :ok
  end

  defp session_row!(instance, hash) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.get_by!(Arca.Schemas.Session, token_hash: hash)
    end)
  end

  # B's own record of a request it judged: the admission decision and the
  # MCP call it logged. A request at B writes them, refused or not, so they
  # are left out of B's file's digest and asserted on instead
  # (`unchanged!/3`). (A person's id is no witness here: B holds A's ids.)
  @records %{"decision_logs" => Arca.Schemas.DecisionLog, "mcp_logs" => Arca.Schemas.McpLog}

  # B's file as a whole and its records, at the start of a window; the
  # requests sent to B before it are no longer the window's.
  defp snapshot(instance) do
    _earlier = sent_to_b()
    {Instances.file_digest(instance, Map.keys(@records)), records(instance)}
  end

  defp records(instance) do
    Arca.Instance.bind(instance, fn ->
      for {_table, schema} <- @records, row <- Arca.Repo.all(schema), into: MapSet.new() do
        {schema, Ecto.primary_key(row), row.request_id}
      end
    end)
  end

  # Nothing of `instance`'s file moved since `snapshot/1` but its own
  # records of the requests it judged. By default (`:sent`) each new
  # record is of a request the case sent to B since then (`sent/1`), so a
  # record of A's request written in B fails it. With `:pages`, for a
  # window whose records come from B's LiveView, whose request ids the
  # test does not see, none is of a request A recorded.
  defp unchanged!(instance, {digest, records}, mode \\ :sent) do
    assert Instances.changed(digest, Instances.file_digest(instance, Map.keys(@records))) == []

    new =
      for {_schema, _id, request_id} <- MapSet.difference(records(instance), records),
          do: request_id

    crossed =
      case mode do
        :sent ->
          sent = sent_to_b()
          Enum.reject(new, &MapSet.member?(sent, &1))

        :pages ->
          of_a = MapSet.new(records(Instances.a()), &elem(&1, 2))
          Enum.filter(new, &MapSet.member?(of_a, &1))
      end

    assert crossed == []
  end

  # `conn`, its request id kept for `unchanged!/3` when it was B's.
  defp sent(%Plug.Conn{} = conn) do
    case {conn.host == Instances.host(:b), conn.assigns[:request_id]} do
      {true, id} when is_binary(id) -> send(self(), {:sent_to_b, id})
      _a_or_none -> :ok
    end

    conn
  end

  # The request ids `sent/1` kept since it was last asked, taken.
  defp sent_to_b(ids \\ MapSet.new()) do
    receive do
      {:sent_to_b, id} -> sent_to_b(MapSet.put(ids, id))
    after
      0 -> ids
    end
  end

  # No athanor of A's or B's is being filled. Each person admitted here
  # asks for their own athanor's fill; its local half runs in the request
  # and fails there in a suite with no seed bundle, starting nothing more,
  # but a fill that did go on would outlive the case and write into B's
  # folder and file under the next test.
  defp settled! do
    Prima.Test.Wait.wait_until(fn -> filling() == [] end, 5_000, "no athanor of A or B filling")
  end

  defp filling do
    for instance <- [Instances.a(), Instances.b()],
        id <-
          Arca.Instance.bind(instance, fn ->
            Arca.Repo.all(from(a in Arca.Schemas.Athanor, select: a.id))
          end),
        ctx = %{Sanctum.TestContext.local() | instance: instance, athanor_id: id},
        Sanctum.Provisioning.status(ctx) == :filling,
        do: id
  end

  # The test athanor marked provisioned in `instance`'s file.
  defp provisioned!(instance) do
    id = Sanctum.TestContext.athanor_id()

    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^id),
          set: [provisioned_at: DateTime.utc_now()]
        )
      end)

    :ok
  end

  # `instance`'s storage root on disk.
  defp storage_root(instance) do
    {:ok, %Arca.Instance.Target{storage: {:local, root}}} = Arca.Instance.target(instance)
    root
  end

  # Every file under `instance`'s storage root, by path, with a digest of
  # its bytes.
  defp storage_tree(instance) do
    root = storage_root(instance)

    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), :crypto.hash(:sha256, File.read!(path))}
  end

  # The test athanor's owner an administrator of `instance`.
  defp admin!(instance) do
    id = Arca.Test.Actor.owner_id()

    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(
          from(u in Arca.Schemas.User, where: u.id == ^id),
          set: [platform_admin_at: DateTime.utc_now()]
        )
      end)

    :ok
  end

  # The session `token` as `instance`'s sign-in writes it into the
  # browser's session (`CyfrWeb.SessionCookie`): the cookie's signature is
  # the server's, which no CYFR owns (`CyfrWeb.SessionCookieTest`).
  defp cookie(instance, token), do: %{@session_key => token, "instance" => instance.id}

  defp at_console(side, session) do
    build_conn() |> at(side) |> init_test_session(session) |> get("/") |> sent()
  end

  # The settings tool called over MCP at `side` with `token`'s bearer.
  # Answers the tool's decoded result, `{:refused, _}` for a tool error,
  # or `{:status, status}` for a refused request.
  defp settings(side, token, arguments) do
    conn =
      build_conn()
      |> at(side)
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "settings", "arguments" => arguments}
      })
      |> sent()

    case conn.status do
      200 -> tool_answer(Jason.decode!(conn.resp_body))
      status -> {:status, status}
    end
  end

  defp tool_answer(%{"result" => %{"isError" => true} = result}), do: {:refused, result}

  defp tool_answer(%{"result" => %{"content" => [%{"text" => text} | _]}}),
    do: {:ok, Jason.decode!(text)}

  defp tool_answer(%{"error" => %{"code" => code}}), do: {:refused, code}

  defp refused?({:refused, _}), do: true
  defp refused?({:status, status}), do: status in [401, 403]
  defp refused?(_answer), do: false
end
