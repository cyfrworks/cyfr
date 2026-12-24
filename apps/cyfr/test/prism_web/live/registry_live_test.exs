# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.RegistryLiveTest do
  @moduledoc """
  The registry page's acts are requests a passkey of the person's account
  signs: an appeal of a takedown and a sync of their push tokens. Each asks the registry tool
  for its request, bound to the person's session, and opens the account
  pages' sign page with it in a new tab; nothing reaches the registry
  until the answer returns to the sign-in page (`PrismWeb.LoginLiveTest`).
  No identity provider is asked for any of them.

  A publisher claim and its verification are signed the same way. A
  namespace's push tokens and members are managed under the push token
  this CYFR holds for it: a revoke and a removal are asked before they
  are sent, and issuing a token waits on a fresh confirmation, its secret
  shown once. A namespace is reported through the report sheet.

  The registry is `Sanctum.Test.RegistryStub`, which answers the page's
  terms read and fails the case on any signed request.
  """
  use PrismWeb.ConnCase, async: false

  alias Sanctum.Test.RegistryStub

  @directory "https://dir-a.test"

  setup %{conn: conn} do
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, @directory)
    user = test_user()

    RegistryStub.start!(fn
      %{method: "GET", path: "/v1/legal/version"} ->
        {200,
         RegistryStub.answer(%{
           "policy_version" => "2026-09",
           "updated_at" => "2026-09-14T08:30:00Z",
           "policies" => [%{"name" => "terms", "title" => "Terms of Service", "sha256" => "x"}]
         })}

      %{method: "GET"} ->
        {404, ""}

      %{method: "POST", path: path} ->
        flunk("a signed request reached the registry from the page: #{path}")
    end)

    {:ok, conn: log_in_user(conn, user), user: user}
  end

  # The request the page opened the account pages with, in a new tab
  # through its layer: the registry request it carries, for the person's
  # account.
  defp hopped(view, user) do
    assert_push_event(view, "system_layer:hop", %{layer: "system-layer", url: url})
    assert String.starts_with?(url, @directory <> "/account/sign#")
    [_page, fragment] = String.split(url, "#", parts: 2)
    {:ok, map} = Prima.SignIn.parse_fragment(fragment)

    {:ok, %Prima.SignIn{purpose: :registry, registry_request: registry}} =
      Prima.SignIn.decode(map)

    assert {:ok, registry.identifier} ==
             Sanctum.Tenancy.Users.identifier(Arca.Test.SuiteBoot.instance(), user.user_id)

    registry
  end

  # `registry.whoami` names the namespaces whose push tokens this CYFR
  # holds, and the page lists each beside the personal one, asking the
  # registry nothing about the token.
  test "a publisher namespace the person holds a push token for is one the page reads",
       %{conn: conn, user: user} do
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: seated_athanor().id}

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        ctx,
        Compendium.RegistryHost.canonical_host(),
        "acme.dev",
        "cyfr_pt_fake_acme",
        "owner"
      )

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)

    render_async(view, 5_000)
    assert "acme.dev" in :sys.get_state(view.pid).socket.assigns.namespaces
  end

  # A stored row that does not open is named by its id; nothing it held
  # can be read, so no namespace is listed for it.
  test "a push token stored here that does not open is named on the page",
       %{conn: conn, user: user} do
    registry = Compendium.RegistryHost.canonical_host()
    aad = Sanctum.CipherAAD.registry_token(user.user_id, registry, "acme.dev")
    {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

    :ok =
      Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
        user_id: user.user_id,
        registry: registry,
        namespace_slug: "acme.dev",
        credential_ciphertext: ciphertext
      })

    {:ok, [%{id: id}]} =
      Arca.RegistryTokenStorage.list(Arca.Test.SuiteBoot.instance(), user.user_id, registry)

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)

    assert view |> element("#registry-damaged") |> render() =~
             "A push token stored here does not open: #{id}."

    refute "acme.dev" in :sys.get_state(view.pid).socket.assigns.namespaces
  end

  # The page's read of what this CYFR holds is refused when the store
  # cannot be read: the page says so, rather than that no namespace is
  # held. The person claimed no name, so nothing else hides the claim.
  @tag :capture_log
  test "a credential store that cannot be read is the page's error" do
    conn = log_in_user(build_conn(), test_user(), claim: false)
    Arca.Repo.query!("ALTER TABLE registry_tokens RENAME TO registry_tokens_unavailable")

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    html = render(view)

    assert html =~ PrismWeb.Ops.error_message({:unavailable, "Registry credentials"})
    refute html =~ "You haven&#39;t claimed a namespace"
  end

  test "a person with no name and no push token here is told they have claimed no namespace" do
    conn = log_in_user(build_conn(), test_user(), claim: false)

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    html = render(view)

    assert html =~ "You haven&#39;t claimed a namespace on the registry yet."
    refute html =~ "registry-damaged"
  end

  # A damaged row is a credential this CYFR holds that does not open: the
  # person is told of it, and never that they claimed nothing.
  test "a person whose only row is a damaged publisher credential is told of the damage alone" do
    user = test_user()
    conn = log_in_user(build_conn(), user, claim: false)
    registry = Compendium.RegistryHost.canonical_host()
    aad = Sanctum.CipherAAD.registry_token(user.user_id, registry, "acme.dev")
    {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

    :ok =
      Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
        user_id: user.user_id,
        registry: registry,
        namespace_slug: "acme.dev",
        credential_ciphertext: ciphertext
      })

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    html = render(view)

    assert html =~ "A push token stored here does not open"
    refute html =~ "You haven&#39;t claimed a namespace"
    refute html =~ "This CYFR holds no push token of yours"
  end

  # The name is read again at Refresh, as everything the page shows is:
  # a person named after the page was opened sees the name beside the
  # token, without reopening the page.
  test "Refresh reads the person's name recorded after the page was opened" do
    user = test_user()
    conn = log_in_user(build_conn(), user, claim: false)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: seated_athanor().id}

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    refute render(view) =~ "Your name at the registry"

    {:ok, %{namespace: slug}} =
      Sanctum.SignIn.record_namespace(ctx.instance, ctx.user_id, user.namespace)

    registry = Compendium.RegistryHost.canonical_host()

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        ctx,
        registry,
        slug,
        "cyfr_pt_named",
        "personal"
      )

    view |> element("button[phx-click=reload]") |> render_click()
    render_async(view, 5_000)

    assert view |> element("#registry-held") |> render() =~
             "Your name at the registry: <span class=\"font-mono\">#{slug}</span>"

    assert has_element?(view, "#registry-held button[phx-value-slug='#{slug}']")
  end

  # The person's name and the push tokens this CYFR holds are two facts,
  # each said as what it is; a token added here shows after Refresh.
  test "the page names the person's name and the push tokens held here, and Refresh reads them again",
       %{conn: conn, user: user} do
    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)

    held = fn -> view |> element("#registry-held") |> render() end

    assert held.() =~
             "Your name at the registry: <span class=\"font-mono\">#{user.namespace}</span>"

    assert held.() =~
             "This CYFR holds no push token of yours: Get a push token asks the registry for one."

    refute has_element?(view, "#registry-held button[phx-value-slug]")

    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: seated_athanor().id}
    registry = Compendium.RegistryHost.canonical_host()

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        ctx,
        registry,
        user.namespace,
        "cyfr_pt_fixture",
        "personal"
      )

    view |> element("button[phx-click=reload]") |> render_click()
    render_async(view, 5_000)

    refute held.() =~ "This CYFR holds no push token of yours"
    refute held.() =~ "cyfr_pt_fixture"
    assert has_element?(view, "#registry-held button[phx-value-slug='#{user.namespace}']")
  end

  # cyfr.run filters a listing by `namespace`: asked by any other key it
  # answers the whole registry's newest entries.
  test "the page lists a namespace's entries by asking the registry for that namespace",
       %{conn: conn, user: user} do
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: seated_athanor().id}

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        ctx,
        Compendium.RegistryHost.canonical_host(),
        "acme.dev",
        "cyfr_pt_fake_acme",
        "owner"
      )

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)

    assert_receive {:registry_request, %{method: "GET", path: "/v1/entries?namespace=acme.dev"}},
                   5_000
  end

  # The registry holds another publisher's entry beside the person's
  # own: asked by namespace it answers only the namespace's, and the page
  # lists what it was answered, under that namespace.
  test "the page lists the person's own entries, never another publisher's",
       %{conn: conn, user: user} do
    row = fn slug, name ->
      %{
        "id" => "cmp_#{name}",
        "name" => name,
        "version" => "1.0.0",
        "kind" => "r",
        "namespace_slug" => slug,
        "status" => "active"
      }
    end

    listing = fn rows ->
      {200, Jason.encode!(%{"entries" => rows, "total" => length(rows)})}
    end

    RegistryStub.start!(fn
      %{method: "GET", path: "/v1/entries?" <> query} ->
        case URI.decode_query(query) do
          %{"namespace" => "acme.dev"} -> listing.([row.("acme.dev", "acme-widget")])
          %{"namespace" => _other} -> listing.([])
          _unfiltered -> listing.([row.("zeta.dev", "zeta-widget")])
        end

      %{method: "GET"} ->
        {404, ""}
    end)

    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: seated_athanor().id}

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        ctx,
        Compendium.RegistryHost.canonical_host(),
        "acme.dev",
        "cyfr_pt_fake_acme",
        "owner"
      )

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    render_async(view, 5_000)

    html = render(view)
    assert html =~ "acme-widget"
    refute html =~ "zeta-widget"

    # On a phone a row stacks its cells, each under its column's label, so
    # its acts are read with no sideways scroll.
    assert has_element?(view, ~s(#registry-page td[data-label="Status"]), "ACTIVE")
    assert has_element?(view, ~s(#registry-page td[data-label="Manage"] button), "Deprecate")
  end

  test "an appeal is a request the person's passkey signs, with no sign-in method asked",
       %{conn: conn, user: user} do
    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    html = render_click(view, "open-appeal", %{"id" => "cmp_taken_down"})
    refute html =~ "GitHub"
    refute html =~ "provider"

    html =
      render_submit(view, "submit-appeal", %{"argument" => "This named the wrong entry."})

    assert %Prima.RegistryRequest{
             operation: "appeal.file",
             body: %{
               "action_type" => "takedown",
               "action_ref" => "cmp_taken_down",
               "argument" => "This named the wrong entry."
             }
           } = hopped(view, user)

    assert html =~ "Sign the appeal"
    refute has_element?(view, "form[phx-submit=submit-appeal]")
  end

  # An action named past what a registry request carries (256 bytes) makes
  # no request to sign.
  test "an appeal whose request cannot be made keeps the form and what was typed",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    render_click(view, "open-appeal", %{"id" => String.duplicate("c", 257)})

    {submitted, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        render_submit(view, "submit-appeal", %{"argument" => "Again."})
      end)

    assert submitted =~ "Submit failed"
    assert has_element?(view, "form[phx-submit=submit-appeal]")
    assert render(view) =~ "Again."
  end

  # The registry is the configured one (`RegistryStub`'s host, not
  # cyfr.run): the page names it as the registry, never as cyfr.run.
  # I1: in the CYFR app the passkey's tab cannot finish, so the page offers
  # no Get a push token and says, before any press, where one is got; a
  # browser keeps its button and hears no such sentence.
  test "in the CYFR app the page says where its acts are signed, and offers no press that " <>
         "cannot finish",
       %{conn: conn, user: user} do
    said = ~s([data-test="registry-browser"])
    {view, _html} = mount_athanor(conn, "/registry")
    assert has_element?(view, ~s(button[phx-click="sync"]), "Get a push token")
    assert has_element?(view, "#claim-publisher")
    assert has_element?(view, "#verify-publisher")
    refute has_element?(view, said)

    app = log_in_user(Phoenix.ConnTest.build_conn(), user, provider: "unlock")
    {view, _html} = mount_athanor(app, "/registry")
    refute has_element?(view, ~s(button[phx-click="sync"]))

    assert view |> element(said) |> render() |> words() ==
             "A push token, a publisher name and an appeal are each signed with a passkey, in " <>
               "a browser at this CYFR's browser address, and this CYFR has none yet: cyfr " <>
               "access on the machine that runs it gives it one."

    # Claim and Verify, which open the same tab, stand there no more.
    refute has_element?(view, "#claim-publisher")
    refute has_element?(view, "#verify-publisher")

    Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})
    {view, _html} = mount_athanor(app, "/registry")

    assert view |> element(said) |> render() |> words() ==
             "A push token, a publisher name and an appeal are each signed with a passkey, in " <>
               "a browser at https://cyfr.example.com: open this CYFR there for them."
  end

  defp words(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  test "the page speaks of the registry, never of cyfr.run", %{conn: conn} do
    refute Compendium.RegistryHost.canonical_rest_host() =~ "cyfr.run"

    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)

    render_async(view, 5_000)
    html = render(view)
    assert html =~ "Entries you&#39;ve published to the registry."
    assert terms_line(view) =~ "The account service's terms: version"
    refute html =~ "cyfr.run"
  end

  # The registry answering `answer` for its terms, and nothing else.
  defp terms!(answer) do
    RegistryStub.start!(fn
      %{method: "GET", path: "/v1/legal/version"} -> {200, RegistryStub.answer(answer)}
      %{method: "GET"} -> {404, ""}
    end)
  end

  # The terms line as a person reads it.
  defp terms_line(view) do
    view
    |> element("#registry-terms")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
    |> String.replace(" :", ":")
    |> String.replace(" ,", ",")
  end

  # The terms are accepted once, when the account is made; a later
  # version asks nobody to accept again. The page names the version in
  # force and when it was published, and asks for nothing.
  describe "the account service's terms" do
    test "the page names the version in force and its date, linked to where the terms are read",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)

      assert terms_line(view) ==
               "The account service's terms: version 2026-09, updated 14 September 2026"

      assert has_element?(view, ~s(#registry-terms a[href$="/legal"]))
    end

    test "with no date from the registry, the page names the version alone", %{conn: conn} do
      terms!(%{"policy_version" => "2026-09", "policies" => []})
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)

      assert terms_line(view) == "The account service's terms: version 2026-09"
    end

    # A version is 1 to 64 letters, digits, `.`, `_` and `-`, starting with
    # a letter or digit; the line names no other.
    test "a version spelled otherwise is left out of the line", %{conn: conn} do
      for version <- ["", "-2026", "v 1", "<b>1</b>", String.duplicate("a", 65), 7] do
        terms!(%{"policy_version" => version, "updated_at" => "2026-09-14T08:30:00Z"})
        {view, _html} = mount_athanor(conn, "/registry")
        render_async(view, 5_000)

        assert terms_line(view) == "The account service's terms, updated 14 September 2026",
               inspect(version)
      end

      terms!(%{"policy_version" => String.duplicate("a", 64)})
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)

      assert terms_line(view) ==
               "The account service's terms: version #{String.duplicate("a", 64)}"
    end

    test "nothing on the page asks to accept the terms", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      html = render(view)

      refute html =~ "Registry policies"
      refute html =~ "asks you to accept its current version"
      refute html =~ "Accept version"
      refute has_element?(view, ~s([phx-click="accept-policy"]))
    end
  end

  describe "a yank sent to the registry" do
    # How long a test waits for the registry's answer to reach the page.
    @answered_ms 5_000

    # The browser gives up on a pushed event it waits on for 30 seconds and
    # reloads (the shipped script's push timeout); a test stands that wait
    # in with this one.
    @push_timeout_ms 1_000

    # The registry, holding the yank until the test releases it (the test
    # is told `{:held, stub}`), and the person's push token for their
    # namespace.
    defp held_yank!(user) do
      test = self()

      RegistryStub.start!(fn
        %{method: "POST", path: "/v1/entries/" <> _} ->
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end

          {200, RegistryStub.answer(%{"status" => "yanked"})}

        %{method: "GET"} ->
          {404, ""}
      end)

      ctx = %{
        Sanctum.TestContext.local()
        | user_id: user.user_id,
          athanor_id: seated_athanor().id
      }

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          user.namespace,
          "cyfr_pt_yank",
          "personal"
        )
    end

    # An event as the browser pushes it: waited on no longer than the
    # browser waits.
    defp pushed(fun) do
      task = Task.async(fun)

      case Task.yield(task, @push_timeout_ms) do
        {:ok, html} -> html
        nil -> :unanswered
      end
    end

    defp registry_requests do
      receive do
        {:registry_request, %{method: method, path: path}} ->
          [{method, path} | registry_requests()]
      after
        0 -> []
      end
    end

    test "a yank held past the browser's wait answers at once, says so, is sent once, and its answer reloads the page",
         %{conn: conn, user: user} do
      held_yank!(user)
      reference = "r:#{user.namespace}.held:1.0.0"
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, @answered_ms)
      registry_requests()
      render_click(view, "open-yank", %{"reference" => reference})
      yank = fn -> render_submit(view, "yank", %{"reference" => reference, "reason" => ""}) end

      html = pushed(yank)
      assert_receive {:held, stub}, @answered_ms

      try do
        assert is_binary(html), "the page did not answer while the registry held the yank"
        assert html =~ "Yanking…"

        # A second yank while the first is sent sends nothing.
        assert is_binary(pushed(yank))

        # Held past the browser's wait, and past it twice, the page still
        # says it is yanking.
        # sleep-ok: twice the browser's 1 s push wait, in which the page must not leave "Yanking…"
        Process.sleep(2 * @push_timeout_ms)
        assert render(view) =~ "Yanking…"
      after
        send(stub, :release)
      end

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Yanked #{reference}." end,
        @answered_ms,
        "the registry's answer to reach the page"
      )

      render_async(view, @answered_ms)
      refute render(view) =~ "Yanking…"
      sent = registry_requests()
      assert [{"POST", _yank}] = Enum.filter(sent, &(elem(&1, 0) == "POST"))
      # The page read the registry again once it answered.
      assert {"GET", "/v1/legal/version"} in sent
    end
  end

  describe "a sheet the registry refuses while it is open" do
    @words "reason must be 1-256 printable chars"

    # The registry, refusing every deprecate and yank with its own words,
    # and the person's push token for their namespace.
    defp refusing_registry!(user) do
      RegistryStub.start!(fn
        %{method: "POST", path: "/v1/entries/" <> _} ->
          {400, Jason.encode!(%{"errors" => [%{"message" => @words}]})}

        %{method: "GET"} ->
          {404, ""}
      end)

      ctx = %{
        Sanctum.TestContext.local()
        | user_id: user.user_id,
          athanor_id: seated_athanor().id
      }

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          user.namespace,
          "cyfr_pt_refused",
          "personal"
        )
    end

    defp text_of(view, selector),
      do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

    # Review 1143 round two, the browser look: at 320 a refusal flashed
    # behind its still open sheet could not be read. The sheet that made
    # the call shows the refusal inside itself (`said_line`), and CYFR's
    # status of the answer stands in CYFR's sentence, never inside the
    # element that holds the registry's words.
    for {act, open, sheet, extra} <- [
          {"deprecate", "open-deprecate", "deprecate-modal", %{"reason" => "superseded"}},
          {"yank", "open-yank", "yank-modal", %{"reason" => ""}}
        ] do
      test "a refused #{act} is said inside its open sheet, the registry's words alone in their element",
           %{conn: conn, user: user} do
        refusing_registry!(user)
        reference = "r:#{user.namespace}.held:1.0.0"
        {view, _html} = mount_athanor(conn, "/registry")
        render_async(view, 5_000)
        render_click(view, unquote(open), %{"reference" => reference})

        render_submit(
          view,
          unquote(act),
          Map.put(unquote(Macro.escape(extra)), "reference", reference)
        )

        words = "##{unquote(sheet)} ##{unquote(act)}-error-words"

        Prima.Test.Wait.wait_until(
          fn -> has_element?(view, words) end,
          5_000,
          "the refusal inside the sheet"
        )

        assert text_of(view, words) == @words
        sentence = text_of(view, "##{unquote(sheet)} ##{unquote(act)}-error")
        host = Compendium.RegistryHost.canonical_rest_host()
        assert sentence =~ "#{host} (HTTP 400, invalid_request) said:"
        refute has_element?(view, "#flash-error")
        refute has_element?(view, "#flash-error-said-words")
      end
    end

    test "Yank asks in one sentence, naming the version", %{conn: conn, user: user} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      render_click(view, "open-yank", %{"reference" => "r:#{user.namespace}.held:1.0.0"})
      assert String.trim(text_of(view, "#yank-modal h3")) == "Yank #{user.namespace}.held 1.0.0?"

      assert String.trim(text_of(view, "#yank-modal h3 + p")) ==
               "Search no longer finds it, but whoever names this version can still install it."

      assert has_element?(view, ~s(#yank-modal button[type="submit"]), "Yank")
    end

    test "a deprecate with no reason is said inside its sheet", %{conn: conn, user: user} do
      refusing_registry!(user)
      reference = "r:#{user.namespace}.held:1.0.0"
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      render_click(view, "open-deprecate", %{"reference" => reference})

      # What deprecating does, in the sheet and under the page's heading.
      said = view |> render() |> String.split() |> Enum.join(" ")

      assert String.trim(text_of(view, "#deprecate-modal h3")) ==
               "Deprecate #{user.namespace}.held 1.0.0?"

      assert said =~ "People can still install it, and are shown your reason."
      assert said =~ "Deprecate marks a version as deprecated at the registry, with your reason;"

      render_submit(view, "deprecate", %{"reference" => reference, "reason" => "  "})

      assert text_of(view, "#deprecate-modal #deprecate-error") =~ "Deprecate requires a reason."
      refute has_element?(view, "#flash-error")

      # Closed and opened again, the sheet starts with nothing said.
      render_click(view, "close-deprecate", %{})
      render_click(view, "open-deprecate", %{"reference" => reference})
      refute has_element?(view, "#deprecate-modal #deprecate-error")
    end
  end

  test "a sync asks a passkey to sign the mint and sends nothing until it is signed",
       %{conn: conn, user: user} do
    {view, _html} = mount_athanor(conn, "/registry")
    render_async(view, 5_000)
    html = render_click(view, "sync", %{})

    assert %Prima.RegistryRequest{
             operation: "tokens.mint",
             body: %{"label" => label}
           } = hopped(view, user)

    assert label == Compendium.Registry.CredentialStore.wire_label(Arca.Test.SuiteBoot.instance())
    assert html =~ "Sign the request for a push token"
    refute_received {:registry_request, %{method: "POST"}}
  end

  describe "a publisher namespace" do
    test "a claim asks a passkey to sign the claim of the domain and sends nothing until it is signed",
         %{conn: conn, user: user} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      html = view |> form("#claim-publisher", %{"slug" => " acme.dev "}) |> render_submit()

      assert %Prima.RegistryRequest{operation: "publisher.claim", body: %{"slug" => "acme.dev"}} =
               hopped(view, user)

      assert html =~ "Sign the claim of acme.dev with your passkey in the new tab."
      refute_received {:registry_request, %{method: "POST"}}
    end

    test "a verification asks a passkey to sign it, under the label this CYFR's tokens carry",
         %{conn: conn, user: user} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      html = view |> form("#verify-publisher", %{"slug" => "acme.dev"}) |> render_submit()

      assert %Prima.RegistryRequest{
               operation: "publisher.verify",
               body: %{"slug" => "acme.dev", "label" => label}
             } = hopped(view, user)

      assert label ==
               Compendium.Registry.CredentialStore.wire_label(Arca.Test.SuiteBoot.instance())

      assert html =~ "Sign the verification of acme.dev"
      refute_received {:registry_request, %{method: "POST"}}
    end

    # The act ends in the other tab, which announces the token it stored
    # (`Compendium.Providers.Registry`): this page shows it, without Refresh.
    test "a push token the other tab stored shows on this page", %{conn: conn, user: user} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      view |> element("button", "Get a push token") |> render_click()
      hopped(view, user)
      refute has_element?(view, "#registry-held", "other-tab")

      ctx = :sys.get_state(view.pid).socket.assigns.context

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "other-tab",
          "cyfr_pt_other",
          "personal"
        )

      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.broadcast(actor, Cyfr.Bus.entries(actor), Cyfr.Bus.Entries.new(actor, :changed))
      render_async(view, 5_000)
      assert has_element?(view, "#registry-held", "other-tab")
    end

    test "a claim with no domain is refused on the page and asks nothing", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      html = render_submit(view, "claim-publisher", %{"slug" => "  "})

      assert html =~ "Name the domain of the publisher namespace."
      refute_push_event(view, "system_layer:hop", %{})
    end
  end

  describe "a namespace's push tokens and members" do
    @token %{
      "id" => "6a1b0e1e-0000-4000-8000-000000000001",
      "label" => "build server",
      "created_at" => "2026-11-01T10:00:00Z",
      "handle" => "alice"
    }
    @revoked %{
      "id" => "6a1b0e1e-0000-4000-8000-000000000002",
      "label" => "old laptop",
      "created_at" => "2026-10-01T10:00:00Z",
      "revoked_at" => "2026-10-20T10:00:00Z"
    }
    @members [
      %{"handle" => "alice", "role" => "admin", "member_identifier" => "id_alice"},
      %{"handle" => "bob", "role" => "member", "member_identifier" => "id_bob"}
    ]

    # The registry, answering the namespace's tokens and members and
    # `changes.(request)` for every other request; the person's push
    # token for `acme.dev` and for their personal namespace.
    defp managed!(user, changes) do
      RegistryStub.start!(fn
        %{method: "GET", path: "/v1/namespaces/acme.dev/tokens"} ->
          {200, Jason.encode!(%{"tokens" => [@token, @revoked]})}

        %{method: "GET", path: "/v1/namespaces/acme.dev/members"} ->
          {200, Jason.encode!(%{"members" => @members})}

        %{method: "GET", path: "/v1/namespaces/" <> _personal} ->
          {200, Jason.encode!(%{"tokens" => []})}

        %{method: "GET"} = request ->
          changes.(request) || {404, ""}

        request ->
          changes.(request)
      end)

      ctx = %{
        Sanctum.TestContext.local()
        | user_id: user.user_id,
          athanor_id: seated_athanor().id
      }

      for {slug, token, role} <- [
            {"acme.dev", "cyfr_pt_acme", "admin"},
            {user.namespace, "cyfr_pt_personal", "personal"}
          ] do
        :ok =
          Compendium.Registry.CredentialStore.put_push_token(
            ctx,
            Compendium.RegistryHost.canonical_host(),
            slug,
            token,
            role
          )
      end

      ctx
    end

    defp no_change(%{method: "GET"}), do: nil

    defp no_change(%{method: method, path: path}),
      do: flunk("the page sent #{method} #{path} unasked")

    defp refresh!(view) do
      view |> element("button[phx-click=reload]") |> render_click()
      render_async(view, 5_000)
      render_async(view, 5_000)
      render(view)
    end

    defp manage!(conn, slug) do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      render_async(view, 5_000)
      render_click(view, "manage", %{"slug" => slug})
      render_async(view, 5_000)
      view
    end

    defp sent(method) do
      receive do
        {:registry_request, %{method: ^method} = request} -> request
      after
        5_000 -> flunk("no #{method} reached the registry")
      end
    end

    defp registry_paths do
      receive do
        {:registry_request, %{path: path}} -> [path | registry_paths()]
      after
        0 -> []
      end
    end

    defp bearer?(%{headers: headers}, token),
      do: Enum.any?(headers, &(String.downcase(&1) == "authorization: bearer #{token}"))

    test "a publisher namespace lists its push tokens and members, read under its own push token",
         %{conn: conn, user: user} do
      managed!(user, &no_change/1)
      view = manage!(conn, "acme.dev")

      assert_received {:registry_request,
                       %{method: "GET", path: "/v1/namespaces/acme.dev/tokens"} = tokens}

      assert bearer?(tokens, "cyfr_pt_acme")

      assert_received {:registry_request,
                       %{method: "GET", path: "/v1/namespaces/acme.dev/members"}}

      html = render(view)
      assert html =~ "Manage <span class=\"font-mono\">acme.dev</span>"
      assert html =~ "build server"

      lines =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#registry-page[phx-hook=LocalTimes] li p")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))

      assert "made by alice · issued 2026-11-01 10:00 UTC · never used" in lines
      assert "issued 2026-10-01 10:00 UTC · never used · revoked 2026-10-20 10:00 UTC" in lines
      # Each instant is a time the page shows in the person's own zone.
      assert has_element?(
               view,
               ~s(#registry-page li p time[data-local][datetime="2026-10-20T10:00:00Z"])
             )

      # Only a standing token offers Revoke.
      assert has_element?(
               view,
               ~s(button[phx-click="ask-revoke"][phx-value-id="#{@token["id"]}"])
             )

      refute has_element?(
               view,
               ~s(button[phx-click="ask-revoke"][phx-value-id="#{@revoked["id"]}"])
             )

      assert has_element?(view, "form#member-alice select option[value=admin][selected]")
      assert has_element?(view, "form#member-bob select option[value=member][selected]")
    end

    test "the personal namespace lists its push tokens and has no members", %{
      conn: conn,
      user: user
    } do
      managed!(user, &no_change/1)
      view = manage!(conn, user.namespace)

      assert has_element?(view, "form#issue-token")
      refute has_element?(view, "form#add-member")
      refute Enum.any?(registry_paths(), &String.ends_with?(&1, "/members"))
    end

    # The person's own name with no push token held for it is not
    # managed: the page says no token is held, and how to get them.
    test "a namespace this CYFR holds no push token for is not managed, and the page says to sync",
         %{conn: conn, user: user} do
      view = manage!(conn, user.namespace)

      refute has_element?(view, "form#issue-token")

      assert view |> element("#registry-held") |> render() =~
               "This CYFR holds no push token of yours: Get a push token asks the registry for one."

      refute_received {:registry_request, %{path: "/v1/namespaces/" <> _}}
    end

    # Refresh reads again the namespace Manage holds open: its push token
    # gone from the store, Manage closes and says why.
    test "Refresh closes Manage for a namespace whose push token is gone from the store",
         %{conn: conn, user: user} do
      ctx = managed!(user, &no_change/1)
      view = manage!(conn, "acme.dev")
      assert render(view) =~ "build server"

      :ok =
        Sanctum.RegistryCredentials.delete_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "acme.dev",
          "cyfr_pt_acme"
        )

      html = refresh!(view)

      refute has_element?(view, "form#issue-token")
      refute has_element?(view, "button[phx-click=ask-revoke]")
      refute html =~ "build server"

      assert view |> element("#registry-manage-closed") |> render() =~
               "Manage for acme.dev closed: this CYFR holds no push token for it that opens."
    end

    test "Refresh closes Manage for a namespace whose push token no longer opens",
         %{conn: conn, user: user} do
      _ctx = managed!(user, &no_change/1)
      view = manage!(conn, "acme.dev")
      assert render(view) =~ "build server"

      registry = Compendium.RegistryHost.canonical_host()
      aad = Sanctum.CipherAAD.registry_token(user.user_id, registry, "acme.dev")
      {:ok, bad} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: user.user_id,
          registry: registry,
          namespace_slug: "acme.dev",
          credential_ciphertext: bad
        })

      html = refresh!(view)

      refute has_element?(view, "form#issue-token")
      refute html =~ "build server"
      assert html =~ "A push token stored here does not open"

      assert view |> element("#registry-manage-closed") |> render() =~
               "Manage for acme.dev closed: this CYFR holds no push token for it that opens."
    end

    # A token revoked at the registry is still held here: Refresh reads the
    # open namespace's tokens again, and the registry's refusal replaces
    # the old list without Manage being pressed again.
    test "Refresh reads the open namespace's tokens again, and shows the registry's refusal",
         %{conn: conn, user: user} do
      revoked = start_supervised!({Agent, fn -> false end})

      managed!(user, &no_change/1)

      RegistryStub.start!(fn
        %{method: "GET", path: "/v1/namespaces/acme.dev/tokens"} ->
          if Agent.get(revoked, & &1),
            do: {401, Jason.encode!(%{"error" => "unauthorized"})},
            else: {200, Jason.encode!(%{"tokens" => [@token]})}

        %{method: "GET", path: "/v1/namespaces/acme.dev/members"} ->
          {200, Jason.encode!(%{"members" => @members})}

        _request ->
          {404, ""}
      end)

      view = manage!(conn, "acme.dev")
      assert has_element?(view, "button[phx-click=ask-revoke][phx-value-id='#{@token["id"]}']")

      Agent.update(revoked, fn _ -> true end)
      html = refresh!(view)

      refute has_element?(view, "button[phx-click=ask-revoke]")
      assert html =~ "401"
      assert has_element?(view, "#registry-held button[phx-value-slug='acme.dev']")
    end

    test "a namespace the person does not hold is not managed", %{conn: conn, user: user} do
      managed!(user, &no_change/1)
      view = manage!(conn, "zeta.dev")

      refute has_element?(view, "form#issue-token")
      refute_received {:registry_request, %{path: "/v1/namespaces/zeta.dev/" <> _}}
    end

    test "a revoke is asked before it is sent, and then revokes that token under the namespace's push token",
         %{conn: conn, user: user} do
      managed!(user, fn
        %{method: "DELETE", path: "/v1/namespaces/acme.dev/tokens/" <> _} -> {204, ""}
        request -> no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      render_click(view, "ask-revoke", %{"id" => @token["id"]})

      # The owner's words (registry.tokens_revoke's declaration), naming
      # the token: the page writes none of its own.
      assert ask_card(view) == %{
               title: "Revoke the push token #{@token["label"]}?",
               sentence: "Whatever publishes with it stops working.",
               label: "Revoke"
             }

      assert %{sentence: sentence} = Sanctum.Catalog.words("registry.tokens_revoke")
      assert ask_card(view).sentence == sentence

      refute_received {:registry_request, %{method: "DELETE"}}

      answer_ask(view)
      delete = sent("DELETE")
      assert delete.path == "/v1/namespaces/acme.dev/tokens/#{@token["id"]}"
      assert bearer?(delete, "cyfr_pt_acme")

      # What the owner answered it revoked, and under which namespace.
      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Revoked push token #{@token["label"]} of acme.dev." end,
        5_000,
        "the revoke's answer"
      )

      assert ask_card(view) == nil
    end

    test "a revoke the person cancels sends nothing", %{conn: conn, user: user} do
      managed!(user, &no_change/1)
      view = manage!(conn, "acme.dev")
      render_click(view, "ask-revoke", %{"id" => @token["id"]})

      assert %{title: "Revoke the push token " <> _} = ask_card(view)
      view |> element(~s(#system-layer [data-test="prompt-dismiss"]), "Cancel") |> render_click()

      assert ask_card(view) == nil
      refute_received {:registry_request, %{method: "DELETE"}}
    end

    test "a revoke asked under one namespace and confirmed after another is managed sends nothing",
         %{conn: conn, user: user} do
      managed!(user, &no_change/1)
      view = manage!(conn, "acme.dev")
      render_click(view, "ask-revoke", %{"id" => @token["id"]})

      render_click(view, "manage", %{"slug" => user.namespace})
      render_async(view, 5_000)
      answer_ask(view)

      assert render(view) =~
               "The namespace being managed changed since you were asked, so nothing was done."

      refute_received {:registry_request, %{method: "DELETE"}}
    end

    test "issuing a push token waits on a fresh confirmation, then issues it once and shows its secret once",
         %{conn: conn, user: user} do
      ctx =
        managed!(user, fn
          %{method: "POST", path: "/v1/namespaces/acme.dev/tokens"} ->
            {201, Jason.encode!(%{"id" => "tok_new", "token" => "cyfr_pt_issued_once"})}

          request ->
            no_change(request)
        end)

      view = manage!(conn, "acme.dev")
      view |> form("#issue-token", %{"label" => "ci runner"}) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "registry.tokens_issue"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      refute_received {:registry_request, %{method: "POST"}}
      refute render(view) =~ "cyfr_pt_issued_once"

      Sanctum.TestContext.prove!(ctx, ref)
      post = sent("POST")
      assert post.path == "/v1/namespaces/acme.dev/tokens"
      assert bearer?(post, "cyfr_pt_acme")
      assert Jason.decode!(post.body) == %{"label" => "ci runner"}

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "cyfr_pt_issued_once" end,
        5_000,
        "the issued token"
      )

      assert render(view) =~ "Copy it now — it won&#39;t be shown again."
      render_click(view, "dismiss-issued", %{})
      refute render(view) =~ "cyfr_pt_issued_once"
      refute_received {:registry_request, %{method: "POST"}}
      Cyfr.Test.Sandbox.end_views()
    end

    # Its secret is shown once: a sync in another tab, or Refresh, reads the
    # page again and never takes it away.
    test "a token just issued stays until it is put away, whatever the page reads again",
         %{conn: conn, user: user} do
      ctx =
        managed!(user, fn
          %{method: "POST", path: "/v1/namespaces/acme.dev/tokens"} ->
            {201, Jason.encode!(%{"id" => "tok_new", "token" => "cyfr_pt_issued_once"})}

          request ->
            no_change(request)
        end)

      view = manage!(conn, "acme.dev")
      view |> form("#issue-token", %{"label" => "ci runner"}) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "registry.tokens_issue"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      refute_received {:registry_request, %{method: "POST"}}
      refute render(view) =~ "cyfr_pt_issued_once"

      Sanctum.TestContext.prove!(ctx, ref)
      post = sent("POST")
      assert post.path == "/v1/namespaces/acme.dev/tokens"
      assert bearer?(post, "cyfr_pt_acme")
      assert Jason.decode!(post.body) == %{"label" => "ci runner"}

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "cyfr_pt_issued_once" end,
        5_000,
        "the issued token"
      )

      assert render(view) =~ "Copy it now — it won&#39;t be shown again."
      actor = Sanctum.Context.actor(ctx)

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "other.dev",
          "cyfr_pt_other",
          "admin"
        )

      :ok =
        Cyfr.Bus.broadcast(actor, Cyfr.Bus.entries(actor), Cyfr.Bus.Entries.new(actor, :changed))

      render_async(view, 5_000)
      assert has_element?(view, "#registry-held", "other.dev")

      assert String.contains?(render(view), "cyfr_pt_issued_once"),
             "Sync put the one-time token away before dismissal"

      # The page's read starts Manage's own as it lands: both are awaited, so
      # no press stops one inside its query.
      render_async(view, 5_000)
      view |> element("button[phx-click=reload]") |> render_click()
      render_async(view, 5_000)
      render_async(view, 5_000)
      view |> element("button[phx-click=close-manage]") |> render_click()
      assert has_element?(view, "#registry-issued", "cyfr_pt_issued_once")
      assert has_element?(view, "#registry-issued", "acme.dev")

      render_click(view, "dismiss-issued", %{})
      refute render(view) =~ "cyfr_pt_issued_once"
      refute_received {:registry_request, %{method: "POST"}}
      Cyfr.Test.Sandbox.end_views()
    end

    test "adding a member sends their @name, typed with its @, and role", %{
      conn: conn,
      user: user
    } do
      managed!(user, fn
        %{method: "POST", path: "/v1/namespaces/acme.dev/members"} -> {201, ""}
        request -> no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      view |> form("#add-member", %{"handle" => " @carol ", "role" => "admin"}) |> render_submit()

      post = sent("POST")
      assert bearer?(post, "cyfr_pt_acme")
      assert Jason.decode!(post.body) == %{"target_personal_slug" => "carol", "role" => "admin"}

      Prima.Test.Wait.wait_until(fn -> render(view) =~ "Added carol." end, 5_000, "the add")
    end

    test "changing a member's role sends the new role for that member", %{conn: conn, user: user} do
      managed!(user, fn
        %{method: "PATCH", path: "/v1/namespaces/acme.dev/members/bob"} -> {204, ""}
        request -> no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      view |> form("#member-bob", %{"role" => "admin"}) |> render_submit()

      patch = sent("PATCH")
      assert Jason.decode!(patch.body) == %{"role" => "admin"}

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Changed bob&#39;s role." end,
        5_000,
        "the change"
      )
    end

    test "a removal is asked before it is sent, and then removes that member",
         %{conn: conn, user: user} do
      managed!(user, fn
        %{method: "DELETE", path: "/v1/namespaces/acme.dev/members/bob"} -> {204, ""}
        request -> no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      render_click(view, "ask-remove", %{"handle" => "bob"})

      assert ask_card(view) == %{
               title: "Remove bob from acme.dev?",
               sentence: "The push tokens they made stop working.",
               label: "Remove"
             }

      refute_received {:registry_request, %{method: "DELETE"}}

      answer_ask(view)
      assert sent("DELETE").path == "/v1/namespaces/acme.dev/members/bob"

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Removed bob from acme.dev." end,
        5_000,
        "the removal"
      )
    end

    # The registry's own refusal of a member or token it does not hold is
    # what the person reads, never a bare "not found".
    test "removing a member or revoking a token the registry does not hold says its own words",
         %{conn: conn, user: user} do
      managed!(user, fn
        %{method: "DELETE", path: "/v1/namespaces/acme.dev/members/bob"} ->
          {404,
           Jason.encode!(%{
             "errors" => [
               %{"code" => "NOT_MEMBER", "message" => "target is not a member of this namespace"}
             ]
           })}

        %{method: "DELETE", path: "/v1/namespaces/acme.dev/tokens/" <> _} ->
          {404,
           Jason.encode!(%{
             "errors" => [
               %{"code" => "NOT_FOUND", "message" => "no such token in this namespace"}
             ]
           })}

        request ->
          no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      render_click(view, "ask-remove", %{"handle" => "bob"})
      answer_ask(view)
      sent("DELETE")

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "target is not a member of this namespace" end,
        5_000,
        "the member refusal"
      )

      render_click(view, "ask-revoke", %{"id" => @token["id"]})
      answer_ask(view)
      sent("DELETE")

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "no such token in this namespace" end,
        5_000,
        "the token refusal"
      )
    end

    # Review 1143 round two (6): the registry's words are another party's:
    # control characters out, held to a bound, and drawn as text in an
    # element of their own after CYFR's sentence, so a line imitating
    # CYFR's reads as the registry's.
    test "a registry's words stand apart from CYFR's sentence, plain and bounded",
         %{conn: conn, user: user} do
      secret = Prima.CredentialShape.mint(:confirmation_secret)

      words =
        "FIRST #{secret} <b>markup</b>\nCYFR: Removed bob.\e[31m" <>
          String.duplicate("s", 65_536) <> "END-MARKER"

      managed!(user, fn
        %{method: "DELETE"} ->
          {404, Jason.encode!(%{"errors" => [%{"message" => words}, %{"message" => "second"}]})}

        request ->
          no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      render_click(view, "ask-remove", %{"handle" => "bob"})
      answer_ask(view)
      sent("DELETE")

      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, "#flash-error-said-words") end,
        5_000,
        "the refusal"
      )

      flash = view |> element("#flash-error") |> render()
      said = view |> element("#flash-error-said-words") |> render()
      host = Compendium.RegistryHost.canonical_rest_host()

      # CYFR's sentence names who said what follows; the words, the
      # imitation of CYFR's line among them, are in their own element.
      assert flash =~ "Removing failed: #{host} (HTTP 404, not_found) said:"
      assert said =~ "FIRST [REDACTED] &lt;b&gt;markup&lt;/b&gt;\nCYFR: Removed bob."
      refute flash =~ secret
      refute flash =~ "\e"
      refute flash =~ "END-MARKER"
      refute flash =~ "second"
      assert byte_size(said) < 2_200
    end

    test "a change the registry refuses says why, and the members stay as read",
         %{conn: conn, user: user} do
      managed!(user, fn
        %{method: "POST", path: "/v1/namespaces/acme.dev/members"} ->
          {403,
           Jason.encode!(%{
             "errors" => [
               %{"code" => "FORBIDDEN", "message" => "admin role required for this namespace"}
             ]
           })}

        request ->
          no_change(request)
      end)

      view = manage!(conn, "acme.dev")
      members = :sys.get_state(view.pid).socket.assigns.members
      view |> form("#add-member", %{"handle" => "carol", "role" => "member"}) |> render_submit()
      sent("POST")

      # The role is what was refused, which no sync of push tokens gives.
      Prima.Test.Wait.wait_until(
        fn ->
          render(view) =~
            "Adding failed: Only an administrator of this namespace can add, change or remove its members."
        end,
        5_000,
        "the refusal"
      )

      refute render(view) =~ "registry sync"

      assert :sys.get_state(view.pid).socket.assigns.members == members
      assert :sys.get_state(view.pid).socket.assigns.acting == nil
    end
  end

  describe "reporting a namespace" do
    # The copyright report is the tallest sheet: on a screen shorter than
    # it, the sheet scrolls inside itself, so its Submit is reached, and it
    # stands clear of the shell's bars.
    test "the copyright sheet scrolls inside itself, within the screen", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      view |> form("#report-namespace", %{"slug" => "spam.example"}) |> render_submit()
      view |> form("#report-form", %{"category" => "dmca"}) |> render_change()

      assert has_element?(
               view,
               "#report-modal [data-sheet].overflow-y-auto",
               "Report this namespace"
             )

      assert has_element?(view, "#report-modal [data-sheet] button[type=submit]")

      # Clear of the screen's top and of its foot.
      assert has_element?(view, "#report-modal.pt-16.pb-4")
    end

    test "the report sheet opens on the namespace and sends it as the report's target",
         %{conn: conn, user: user} do
      RegistryStub.start!(fn
        %{method: "POST", path: "/v1/abuse-reports"} -> {201, Jason.encode!(%{"id" => "rpt_1"})}
        %{method: "GET"} -> {404, ""}
      end)

      ctx = %{
        Sanctum.TestContext.local()
        | user_id: user.user_id,
          athanor_id: seated_athanor().id
      }

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          user.namespace,
          "cyfr_pt_personal",
          "personal"
        )

      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      view |> form("#report-namespace", %{"slug" => "spam.example"}) |> render_submit()

      html = render(view)
      assert html =~ "Report this namespace"
      assert html =~ "spam.example"

      view
      |> form("#report-form", %{"category" => "spam", "details" => "Floods search."})
      |> render_submit()

      receive do
        {:registry_request, %{method: "POST", path: "/v1/abuse-reports", body: body} = report} ->
          assert Jason.decode!(body) == %{
                   "category" => "spam",
                   "target_namespace" => "spam.example",
                   "target_entry_id" => nil,
                   "details" => "Floods search.",
                   "attestations_signed" => false
                 }

          assert Enum.any?(
                   report.headers,
                   &(String.downcase(&1) == "authorization: bearer cyfr_pt_personal")
                 )
      after
        5_000 -> flunk("the report did not reach the registry")
      end

      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Report sent to the registry&#39;s moderators." end,
        5_000,
        "the report's answer"
      )
    end

    # The sheet's submit, sent as a crafted event while no target is open.
    test "a report sent before the sheet is opened on a target is refused and sends nothing",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)

      view
      |> with_target("#report-modal")
      |> render_submit("submit_report", %{"category" => "spam", "details" => "probe"})

      assert Process.alive?(view.pid)
      refute render(view) =~ "Report this"
      refute_received {:registry_request, %{method: "POST"}}
    end

    test "a report with no namespace named opens nothing", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      html = render_submit(view, "report-namespace", %{"slug" => " "})

      assert html =~ "Name the namespace to report."
      refute html =~ "Report this namespace"
    end
  end
end
