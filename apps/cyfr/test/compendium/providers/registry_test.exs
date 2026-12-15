# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.RegistryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Compendium.Providers.Registry, as: RegistryProvider
  alias Compendium.Registry.CredentialStore
  alias Cyfr.Test.HTTPStub
  alias Sanctum.Refusals
  alias Sanctum.Test.{DirectoryServer, RegistryStub}

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  test "a legal page answers as fetched, with the registry it came from and its address",
       %{ctx: ctx} do
    page =
      "Report it [here][r], <a href='/legal/dmca'>or here</a>, `[code](/legal/x)` " <>
        "or [elsewhere](https://example.com/x).\n\n[r]: /legal/ncii/report"

    # A page that names a registry or an address of its own names neither.
    RegistryStub.start!(fn %{method: "GET", path: "/v1/legal/terms"} ->
      {200,
       RegistryStub.answer(%{
         "name" => "terms",
         "title" => "Terms",
         "content_markdown" => page,
         "registry" => "elsewhere.example",
         "base_url" => "https://elsewhere.example"
       })}
    end)

    host = Compendium.RegistryHost.canonical_rest_host()

    assert {:ok,
            %{
              "name" => "terms",
              "title" => "Terms",
              "content_markdown" => page,
              "registry" => host,
              "base_url" => Compendium.RegistryHost.base_url(host)
            }} == RegistryProvider.handle(ctx, %{"action" => "legal_page", "name" => "terms"})
  end

  # The registry's 404 for a page names no entry, so the refusal carries no
  # advice to verify an entry's reference.
  test "a legal page the registry does not serve refuses as not found, with no entry advice",
       %{ctx: ctx} do
    RegistryStub.start!(fn %{method: "GET", path: "/v1/legal/terms"} ->
      {404, RegistryStub.answer(%{"error" => "not found"})}
    end)

    host = Compendium.RegistryHost.canonical_rest_host()

    {{:error, refusal}, _log} =
      with_log(fn ->
        RegistryProvider.handle(ctx, %{"action" => "legal_page", "name" => "terms"})
      end)

    assert %{
             class: :not_found,
             reason: {:registry, :not_found},
             message: "Resource not found on #{host} (HTTP 404, not_found)"
           } == Map.take(refusal, [:class, :reason, :message])
  end

  # A client reads the tool's description from the catalog: it speaks of
  # the configured registry, never of cyfr.run.
  test "the registry tool describes registry operations, never cyfr.run's" do
    {:ok, tool} = Sanctum.Catalog.get_tool("registry")
    assert tool.description =~ "Registry operations, each a request your identity signs"
    refute tool.description =~ "cyfr.run"
  end

  # whoami asks the registry nothing: the tool's description says what the
  # action does, as the action's own does.
  test "the registry tool's description says whoami lists the push tokens held here" do
    {:ok, tool} = Sanctum.Catalog.get_tool("registry")

    assert tool.description =~
             "list the push tokens this CYFR holds, asking the registry nothing"

    refute tool.description =~ "registry-side identity"
  end

  # Valid mutation arguments reach the credential check.
  # A signed act with no effect of its own beside the registry's answer.
  @appeal %{
    "action" => "appeal",
    "action_type" => "takedown",
    "action_ref" => "cmp_1",
    "argument" => "it was not mine"
  }

  describe "gated identity mutations reach their handlers with valid args" do
    test "tokens_revoke", %{ctx: ctx} do
      assert {:error, reason} =
               RegistryProvider.handle(ctx, %{
                 "action" => "tokens_revoke",
                 "slug" => "someslug",
                 "token_id" => "tok_1"
               })

      assert Refusals.render(reason) =~ "no push token"
    end

    test "members_add", %{ctx: ctx} do
      assert {:error, reason} =
               RegistryProvider.handle(ctx, %{
                 "action" => "members_add",
                 "slug" => "someslug",
                 "target_personal_slug" => "bob",
                 "role" => "member"
               })

      assert Refusals.render(reason) =~ "no push token"
    end

    test "members_update", %{ctx: ctx} do
      assert {:error, reason} =
               RegistryProvider.handle(ctx, %{
                 "action" => "members_update",
                 "slug" => "someslug",
                 "target_personal_slug" => "bob",
                 "role" => "admin"
               })

      assert Refusals.render(reason) =~ "no push token"
    end

    test "members_remove", %{ctx: ctx} do
      assert {:error, reason} =
               RegistryProvider.handle(ctx, %{
                 "action" => "members_remove",
                 "slug" => "someslug",
                 "target_personal_slug" => "bob"
               })

      assert Refusals.render(reason) =~ "no push token"
    end
  end

  describe "a push token that cannot be read" do
    @tag :capture_log
    test "a damaged stored token refuses as the damaged credential, not as 'no push token'",
         %{ctx: ctx} do
      registry = Compendium.RegistryHost.canonical_host()
      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "damagedslug")
      {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "damagedslug",
          credential_ciphertext: ciphertext
        })

      assert {:error, {:corrupt, :registry_credential}} =
               RegistryProvider.handle(ctx, %{"action" => "tokens_list", "slug" => "damagedslug"})
    end

    @tag :capture_log
    test "a damaged row among the caller's tokens refuses the bearer choice, never another token",
         %{ctx: ctx} do
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          ctx,
          registry,
          "zeta.example",
          "cyfr_pt_usable",
          "personal"
        )

      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "alice")
      {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "alice",
          credential_ciphertext: ciphertext
        })

      assert {:error, {:corrupt, :registry_credential} = reason} =
               RegistryProvider.handle(ctx, %{"action" => "list_my_reports"})

      assert %Prima.Refusal{class: :corrupt} = Refusals.classify(reason)
      assert Refusals.render(reason) =~ "get a push token on the Registry page"
    end

    @tag :capture_log
    test "a credential store that cannot answer refuses as unavailable", %{ctx: ctx} do
      Arca.Repo.query!("ALTER TABLE registry_tokens RENAME TO registry_tokens_unavailable")

      assert {:error, {:unavailable, "Registry credentials"}} =
               RegistryProvider.handle(ctx, %{"action" => "tokens_list", "slug" => "someslug"})

      assert {:error, {:unavailable, "Registry credentials"}} =
               RegistryProvider.handle(ctx, %{"action" => "whoami"})
    end
  end

  # What this CYFR holds names the registry it is held for, so a client
  # never assumes cyfr.run.
  test "whoami names the registry this CYFR is configured with", %{ctx: ctx} do
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "dir.test")

    assert {:ok, %{registry: "dir.test", push_tokens: [], damaged_credentials: []} = answer} =
             RegistryProvider.handle(ctx, %{"action" => "whoami"})

    assert Map.keys(answer) |> Enum.sort() == [
             :damaged_credentials,
             :name,
             :push_tokens,
             :registry
           ]
  end

  # A push token is a credential issued (`Sanctum.Pairing`'s
  # `credential_issuance`): issuing one waits on a fresh confirmation, whose
  # preview names what is issued and holds no secret. The registry is an HTTP stub,
  # which fails the test on any request it expects none of.
  describe "issuing another push token" do
    setup do
      stub = HTTPStub.open()
      original_url = Application.get_env(:cyfr, :registry_url)

      on_exit(fn ->
        restore_env(:cyfr, :registry_url, original_url)
      end)

      Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

      {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      registry = Compendium.RegistryHost.canonical_host()

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          person,
          registry,
          "alice",
          "cyfr_pt_held_bearer",
          "personal"
        )

      {:ok, stub: stub, person: person}
    end

    test "asks a fresh confirmation and reaches no registry until it is proven",
         %{person: person} do
      args = %{"action" => "tokens_issue", "slug" => "alice", "label" => "ci-runner"}

      assert {:error, {:confirmation_required, %{id: id, operation: "registry.tokens_issue"}}} =
               RegistryProvider.handle(person, args)

      {:ok, row} =
        Arca.PendingConfirmations.get(
          Sanctum.Context.actor(person),
          Prima.Confirmation.ref(id)
        )

      assert row.action == "credential_issuance"
      preview = Jason.decode!(row.preview)
      assert preview["operation"] == "registry.tokens_issue"
      assert preview["resource"] == "alice"
      assert preview["details"]["label"] == "ci-runner"
      refute inspect(row) =~ "cyfr_pt_"
    end

    test "issues the token once the person proves it", %{stub: stub, person: person} do
      HTTPStub.expect_once(stub, "POST", "/v1/namespaces/alice/tokens", fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == [
                 "Bearer cyfr_pt_held_bearer"
               ]

        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw) == %{"label" => "ci-runner"}

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(201, Jason.encode!(%{"id" => "tok_2", "token" => "cyfr_pt_issued"}))
      end)

      args = %{"action" => "tokens_issue", "slug" => "alice", "label" => "ci-runner"}

      assert {:ok, body} =
               Sanctum.TestContext.confirming(person, &RegistryProvider.handle(&1, args))

      assert inspect(body) =~ "cyfr_pt_issued"
    end
  end

  # Every operation a person makes at the registry is a request a key of
  # their account signs (`Prima.RegistryRequest`), in two calls of one
  # action: without an answer it answers the request to sign; with the
  # terminal's signed request, or a passkey's answer from the account
  # pages, it sends it and does what its success does. The registry is a
  # stub that checks each request is the one the device signed, and fails
  # the case on any other.
  describe "the operations a person signs" do
    setup do
      user = RegistryStub.person!()
      device = Sanctum.Test.Devices.paired!(user.id)
      {:ok, ctx} = Sanctum.DeviceCerts.verify_request(device.certificate, device.ctx)

      {:ok, identifier} =
        Sanctum.Tenancy.Users.identifier(Arca.Test.SuiteBoot.instance(), user.id)

      %{user: user, device: device, ctx: ctx, identifier: identifier}
    end

    # The registry: each request checked as the device's signature over its
    # own bytes, and answered by `answer.(request)`.
    defp registry(%{key: {pub, _priv}}, answer) do
      RegistryStub.start!(fn %{body: body} = request ->
        {:ok, signed} = body |> Jason.decode!() |> Prima.RegistryRequest.decode()

        if signed.signer == Prima.Identity.Key.kid(pub) and
             :crypto.verify(
               :eddsa,
               :none,
               Prima.RegistryRequest.signing_bytes(signed),
               signed.sig,
               [pub, :ed25519]
             ),
           do: answer.(Map.put(request, :signed, signed)),
           else: flunk("the registry refused the request: #{inspect(signed)}")
      end)
    end

    # The registry request a call answered, signed by the device as its
    # terminal signs it: the signed request's JSON. `change` alters it
    # first.
    defp signs(%{key: {pub, priv}}, {:ok, %{request: %{"registry_request" => map}}}, change) do
      {:ok, request} = Prima.RegistryRequest.to_sign(map)
      request = change.(%{request | signer: Prima.Identity.Key.kid(pub)})
      {:ok, bytes} = Prima.RegistryRequest.sign(request, priv)
      Jason.decode!(bytes)
    end

    defp signs(device, asked), do: signs(device, asked, & &1)

    # Both calls of `args`: the request, then the device's answer.
    defp signed(ctx, device, args) do
      asked = RegistryProvider.handle(ctx, args)
      RegistryProvider.handle(ctx, Map.put(args, "answer", signs(device, asked)))
    end

    defp namespace(user_id) do
      {:ok, user} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user_id)
      user.namespace
    end

    defp push_token(ctx, slug),
      do:
        Compendium.Registry.CredentialStore.get(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          slug
        )

    test "without an answer, each answers the registry request to sign for the caller's account, and sends nothing",
         %{ctx: ctx, device: device, identifier: identifier} do
      registry(device, fn _request -> flunk("nothing is sent before it is signed") end)

      for {args, operation, body} <- [
            {%{
               "action" => "appeal",
               "action_type" => "ban",
               "action_ref" => "per_x",
               "argument" => "mine"
             }, "appeal.file",
             %{"action_type" => "ban", "action_ref" => "per_x", "argument" => "mine"}},
            {%{"action" => "claim_publisher", "slug" => "acme.com"}, "publisher.claim",
             %{"slug" => "acme.com"}},
            {%{"action" => "verify_publisher", "slug" => "acme.com"}, "publisher.verify",
             %{
               "slug" => "acme.com",
               "label" => CredentialStore.wire_label(Arca.Test.SuiteBoot.instance())
             }},
            {%{"action" => "sync"}, "tokens.mint",
             %{"label" => CredentialStore.wire_label(Arca.Test.SuiteBoot.instance())}}
          ] do
        assert {:ok, %{request: request} = answer} = RegistryProvider.handle(ctx, args)

        # A device's request travels over its channel: no page.
        refute Map.has_key?(answer, :url)
        assert {:ok, %Prima.SignIn{purpose: :registry} = decoded} = Prima.SignIn.decode(request)

        assert %Prima.RegistryRequest{
                 registry: "127.0.0.1",
                 operation: ^operation,
                 identifier: ^identifier,
                 body: ^body,
                 signer: nil
               } = decoded.registry_request
      end

      refute_received {:registry_request, _}
    end

    test "the device's signed request is sent, and an appeal and a publisher claim answer the registry",
         %{ctx: ctx, device: device} do
      registry(device, fn %{path: path, signed: signed} ->
        case path do
          "/v1/appeals" ->
            {201, RegistryStub.answer(%{"id" => "apl_1"})}

          "/v1/namespaces/publisher/claim" ->
            assert signed.body == %{"slug" => "acme.com"}
            {201, RegistryStub.answer(%{"slug" => "acme.com", "txt_value" => "cyfr-verify=x"})}
        end
      end)

      assert {:ok, %{"id" => "apl_1"}} =
               signed(ctx, device, %{
                 "action" => "appeal",
                 "action_type" => "takedown",
                 "action_ref" => "cmp_1",
                 "argument" => "it was not mine"
               })

      assert {:ok, %{"slug" => "acme.com"}} =
               signed(ctx, device, %{"action" => "claim_publisher", "slug" => "acme.com"})

      # One request each, and no bearer on any.
      for _ <- 1..2 do
        assert_received {:registry_request, %{method: "POST", headers: headers}}
        refute Enum.any?(headers, &String.starts_with?(String.downcase(&1), "authorization"))
      end
    end

    test "a sync that stored no token announces nothing", %{ctx: ctx, device: device} do
      registry(device, fn %{path: "/v1/tokens/mint"} ->
        {200,
         RegistryStub.answer(%{
           "memberships" => [
             %{"slug" => "acme.com", "role" => "admin", "token" => "cyfr_pt_fixture"}
           ]
         })}
      end)

      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))

      {{:error, _reason}, _} =
        ExUnit.CaptureLog.with_log(fn ->
          Arca.Repo.query!("ALTER TABLE registry_tokens RENAME TO registry_tokens_unavailable")

          try do
            signed(ctx, device, %{"action" => "sync"})
          after
            Arca.Repo.query!("ALTER TABLE registry_tokens_unavailable RENAME TO registry_tokens")
          end
        end)

      assert {:error, :not_found} = push_token(ctx, "acme.com")
      refute_received %Cyfr.Bus.Entries{kind: :changed}
    end

    test "a sync mints, records the personal namespace and stores every token, naming none",
         %{ctx: ctx, device: device, user: user} do
      registry(device, fn %{path: "/v1/tokens/mint", signed: signed} ->
        assert signed.body == %{
                 "label" => CredentialStore.wire_label(Arca.Test.SuiteBoot.instance())
               }

        {200,
         RegistryStub.answer(%{
           "personal_namespace" => %{"slug" => "mint-person", "token" => "cyfr_pt_personal"},
           "memberships" => [
             %{"slug" => "acme.com", "role" => "admin", "token" => "cyfr_pt_acme"}
           ]
         })}
      end)

      # A Registry page open elsewhere hears of the tokens stored.
      actor = Sanctum.Context.actor(ctx)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))

      assert {:ok, answer} = signed(ctx, device, %{"action" => "sync"})
      assert_received %Cyfr.Bus.Entries{kind: :changed}

      assert answer == %{
               personal_namespace: "mint-person",
               memberships: [%{slug: "acme.com", role: "admin"}]
             }

      refute inspect(answer) =~ "cyfr_pt_"
      assert namespace(user.id) == "mint-person"

      assert {:ok, %{token: "cyfr_pt_personal", role: "personal"}} =
               push_token(ctx, "mint-person")

      assert {:ok, %{token: "cyfr_pt_acme", role: "admin"}} = push_token(ctx, "acme.com")
    end

    test "a verification stores the founding token, and a repeat that mints none stores nothing",
         %{ctx: ctx, device: device} do
      {:ok, answers} = Agent.start_link(fn -> [] end)

      registry(device, fn %{path: "/v1/namespaces/publisher/verify"} ->
        Agent.get_and_update(answers, &{hd(&1), tl(&1)})
      end)

      Agent.update(answers, fn _ ->
        [
          {200, RegistryStub.answer(%{"slug" => "acme.com", "token" => "cyfr_pt_founder"})},
          {200, RegistryStub.answer(%{"slug" => "acme.com"})}
        ]
      end)

      args = %{"action" => "verify_publisher", "slug" => "acme.com"}
      assert {:ok, %{slug: "acme.com", token_stored: true}} = signed(ctx, device, args)
      assert {:ok, %{token: "cyfr_pt_founder", role: "admin"}} = push_token(ctx, "acme.com")

      assert {:ok, %{token_stored: false}} = signed(ctx, device, args)
      assert {:ok, %{token: "cyfr_pt_founder"}} = push_token(ctx, "acme.com")
    end

    test "a mint answer outside its shape, or no answer, writes nothing",
         %{ctx: ctx, device: device, user: user} do
      {:ok, answers} = Agent.start_link(fn -> nil end)
      registry(device, fn _request -> Agent.get(answers, & &1) end)

      for answer <- [
            {200, ~s({"personal_namespace":{"slug":"mint-null","token":null},"memberships":[]})},
            {200, ~s({"personal_namespace":null,"memberships":[]})},
            {200,
             ~s({"personal_namespace":{"slug":"mint-ok","token":"cyfr_pt_ok"},"memberships":["acme.com"]})},
            {200, ~s({"personal_namespace":{"slug":"mint-ok","token":"cyfr_pt_ok"}})},
            {503, "Bad Gateway"}
          ] do
        Agent.update(answers, fn _ -> answer end)

        capture_log(fn ->
          assert {:error, reason} = signed(ctx, device, %{"action" => "sync"})
          assert reason in [:malformed_answer, :registry_unavailable], inspect(answer)
        end)

        assert namespace(user.id) == nil
        assert {:error, :not_found} = push_token(ctx, "mint-ok")
        assert {:error, :not_found} = push_token(ctx, "acme.com")
      end
    end

    test "an account the registry does not know, a closed one among them, is refused as one",
         %{ctx: ctx, device: device} do
      registry(device, fn _request -> RegistryStub.refusal(:unknown_identity) end)

      capture_log(fn ->
        assert {:error, :unknown_identity = reason} =
                 signed(ctx, device, @appeal)

        assert Refusals.render(reason) == "This account is not registered."
      end)
    end

    test "an answer is taken once: a replay, another request, another identifier or another channel sends nothing",
         %{ctx: ctx, device: device, user: user} do
      registry(device, fn _request -> {201, RegistryStub.answer(%{"id" => "apl_1"})} end)
      args = @appeal

      # Replayed, it meets a spent request.
      answer = signs(device, RegistryProvider.handle(ctx, args))
      assert {:ok, _filed} = RegistryProvider.handle(ctx, Map.put(args, "answer", answer))
      assert_received {:registry_request, _}

      assert {:error, %Prima.Refusal{reason: :answer_refused}} =
               RegistryProvider.handle(ctx, Map.put(args, "answer", answer))

      # A signed request that is not the one held: another body, or another
      # identifier.
      for change <- [
            &%{&1 | body: %{&1.body | "argument" => "another"}},
            &%{&1 | identifier: "per_" <> String.duplicate("ab", 32)}
          ] do
        answer = signs(device, RegistryProvider.handle(ctx, args), change)

        assert {:error, %Prima.Refusal{reason: :answer_refused}} =
                 RegistryProvider.handle(ctx, Map.put(args, "answer", answer))
      end

      # The completing call names another operation or body than the request.
      answer = signs(device, RegistryProvider.handle(ctx, args))

      assert {:error, %Prima.Refusal{reason: :answer_refused}} =
               RegistryProvider.handle(
                 ctx,
                 %{@appeal | "argument" => "another"} |> Map.put("answer", answer)
               )

      # Another device of the same person: its channel holds no such request.
      other = Sanctum.Test.Devices.paired!(user.id)
      {:ok, other_ctx} = Sanctum.DeviceCerts.verify_request(other.certificate, other.ctx)
      answer = signs(device, RegistryProvider.handle(ctx, args))

      assert {:error, %Prima.Refusal{reason: :answer_refused}} =
               RegistryProvider.handle(other_ctx, Map.put(args, "answer", answer))

      # A malformed answer is no answer.
      assert {:error, %Prima.Refusal{reason: :answer_refused}} =
               RegistryProvider.handle(ctx, Map.put(args, "answer", %{"not" => "a request"}))

      refute_received {:registry_request, _}
    end

    test "a caller that is no client of a person's asks for nothing" do
      # A context with neither a session nor a device's channel.
      for args <- [%{"action" => "sync"}, %{"action" => "claim_publisher", "slug" => "acme.com"}] do
        assert {:error, %Prima.Refusal{reason: :unauthenticated}} =
                 RegistryProvider.handle(Sanctum.TestContext.local(), args)
      end
    end
  end

  # The browser's way: the request is bound to the person's session and
  # names the account pages' sign page, where their passkey signs it; the
  # answer the pages return completes it in the same call.
  describe "a passkey at the account pages" do
    setup %{tls: tls} do
      DirectoryServer.listen!()
      DirectoryServer.seam!(tls)
      dir = DirectoryServer.start!(tls)
      Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

      user = RegistryStub.person!()
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      :ok = DirectoryServer.account_person!(user.id, account)
      athanor = Sanctum.Test.People.athanor!(user)

      {:ok, session} =
        Sanctum.TestContext.create_session(
          Sanctum.Context.build(
            instance: Arca.Test.SuiteBoot.instance(),
            user_id: user.id,
            athanor_id: athanor.id,
            provider: "passkey",
            permissions: Sanctum.Context.person_permissions(),
            auth_method: :session,
            authenticated: true,
            via: :screen
          )
        )

      {:ok, ctx} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      %{ctx: ctx, account: account, dir: dir}
    end

    test "signs the request named at the sign page, and the answer completes it",
         %{ctx: ctx, account: account, dir: dir} do
      {:ok, state} = Prima.Identity.verify_chain(account.log)

      RegistryStub.start!(fn %{path: "/v1/appeals", body: body} ->
        {:ok, _signed} =
          Prima.RegistryRequest.verify(
            body,
            state,
            %{host: RegistryStub.host(), directory: account.url},
            System.system_time(:millisecond)
          )

        {201, RegistryStub.answer(%{"id" => "apl_1"})}
      end)

      args = @appeal
      asked = RegistryProvider.handle(ctx, args)
      assert {:ok, %{request: map, url: url}} = asked
      assert url =~ dir.url <> "/account/sign#"

      Prima.Test.Answers.assert_answer(
        Compendium.Provider,
        "registry",
        "appeal",
        "sign_page",
        asked
      )

      {:ok, request} = Prima.SignIn.decode(map)

      fragment =
        request
        |> DirectoryServer.passkey_answer(account, hd(account.passkeys))
        |> Prima.SignIn.fragment()

      assert {:ok, %{"id" => "apl_1"}} =
               RegistryProvider.handle(ctx, Map.put(args, "answer", fragment))

      # A passkey of another account signs nothing for this one.
      stranger =
        DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))

      assert {:ok, %{request: map}} = RegistryProvider.handle(ctx, args)
      {:ok, request} = Prima.SignIn.decode(map)

      fragment =
        request
        |> DirectoryServer.passkey_answer(stranger, hd(stranger.passkeys))
        |> Prima.SignIn.fragment()

      assert {:error, %Prima.Refusal{reason: :answer_refused}} =
               RegistryProvider.handle(ctx, Map.put(args, "answer", fragment))
    end

    # A browser session's request always names the sign page, a device's
    # never: each is its own entry.
    test "each signed action asked from the browser is its sign page",
         %{ctx: ctx} do
      for {action, args} <- [
            {"sync", %{}},
            {"claim_publisher", %{"slug" => "acme.com"}},
            {"verify_publisher", %{"slug" => "acme.com"}},
            {"appeal", @appeal}
          ] do
        asked = Compendium.Provider.handle("registry", ctx, Map.put(args, "action", action))

        Prima.Test.Answers.assert_answer(
          Compendium.Provider,
          "registry",
          action,
          "sign_page",
          asked
        )
      end
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # The gate casts every call against its action's declaration
  # (`Prima.Operation.cast/2`) before the handler runs.
  describe "gated identity mutations refuse incomplete args" do
    test "each required argument missing is refused by the declaration" do
      definition = RegistryProvider.definition()

      complete = %{
        "slug" => "someslug",
        "token_id" => "tok_1",
        "target_personal_slug" => "bob",
        "role" => "member"
      }

      for {action, required} <- [
            {"tokens_revoke", ~w(slug token_id)},
            {"members_add", ~w(slug target_personal_slug role)},
            {"members_update", ~w(slug target_personal_slug role)},
            {"members_remove", ~w(slug target_personal_slug)}
          ] do
        args = complete |> Map.take(required) |> Map.put("action", action)
        assert {:ok, _} = Prima.Operation.cast(definition, args), action

        for field <- required do
          assert {:error, {:invalid_argument, "Missing required field: " <> ^field}} =
                   Prima.Operation.cast(definition, Map.delete(args, field)),
                 "#{action} without #{field}"
        end
      end
    end
  end

  # Each action as its handler reaches the registry
  # (`Compendium.Registry.Client`): a POST or PATCH changes something
  # there, a DELETE deletes it, a GET reads.
  @remote_changes ~w(sync claim_publisher verify_publisher tokens_issue
                     members_add members_update report appeal)
  @remote_deletes ~w(tokens_revoke members_remove)
  @reads ~w(tokens_list members_list whoami get_namespace list_my_reports legal_page
            legal_version)

  describe "an action that changes the registry" do
    test "is external, or destructive where it deletes; a read stays a read" do
      operations = Map.new(RegistryProvider.definition().operations, &{&1.action, &1})

      assert Enum.sort(Map.keys(operations)) ==
               Enum.sort(@remote_changes ++ @remote_deletes ++ @reads)

      for action <- @remote_changes,
          do: assert(%{kind: :external} = operations[action], action)

      for action <- @remote_deletes,
          do: assert(%{kind: :destructive} = operations[action], action)

      for action <- @reads, do: assert(%{kind: :read} = operations[action], action)
    end
  end

  # A report as a person sends it from the screen, through the gate, to a
  # registry that tells the test every request (`RegistryStub`) and
  # answers each report with what `answer` holds; the person holds a push
  # token for it.
  describe "a report through the gate" do
    setup %{ctx: ctx} do
      ctx = %{ctx | origin: :interactive}
      answer = start_supervised!({Agent, fn -> {201, Jason.encode!(%{"id" => "rep_1"})} end})

      RegistryStub.start!(fn %{method: "POST", path: "/v1/abuse-reports"} ->
        Agent.get(answer, & &1)
      end)

      :ok =
        CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "reporter",
          "cyfr_pt_reporter",
          "personal"
        )

      {:ok, ctx: ctx, answer: answer}
    end

    defp report(ctx, extra) do
      Sanctum.Gate.call_external(
        "registry",
        ctx,
        Map.merge(
          %{
            "action" => "report",
            "target_namespace" => "alice",
            "details" => "It copies my published work."
          },
          extra
        )
      )
    end

    # The body of each report the registry was sent, in order.
    defp bodies_sent do
      receive do
        {:registry_request, %{method: "POST", path: "/v1/abuse-reports", body: body}} ->
          [Jason.decode!(body) | bodies_sent()]
      after
        0 -> []
      end
    end

    @unacknowledged "A copyright claim needs the report sheet's three acknowledgements ticked before it is sent."

    test "a copyright claim without the acknowledgements is refused before the registry",
         %{ctx: ctx} do
      for extra <- [%{}, %{"attestations_signed" => false}] do
        assert {:error, reason} = report(ctx, Map.put(extra, "category", "dmca"))

        assert Refusals.classify(reason) == %Prima.Refusal{
                 class: :invalid_argument,
                 reason: {:invalid_argument, @unacknowledged},
                 message: @unacknowledged,
                 stage: :execution
               }
      end

      assert bodies_sent() == []
    end

    test "a copyright claim with them carries the statement", %{ctx: ctx} do
      assert {:ok, %{"id" => "rep_1"}} =
               report(ctx, %{"category" => "dmca", "attestations_signed" => true})

      assert bodies_sent() == [
               %{
                 "category" => "dmca",
                 "target_namespace" => "alice",
                 "target_entry_id" => nil,
                 "details" => "It copies my published work.",
                 "attestations_signed" => true
               }
             ]
    end

    # A complaint's words and whom it names are the person's alone: the
    # athanor's call log keeps each as its size and digest, and the answer
    # it keeps is the registry's receipt, the report's id.
    test "the call log keeps a report's text and target as their size and digest, never their words",
         %{ctx: ctx} do
      details = "It copies my published work."

      assert {:ok, %{"id" => "rep_1"}} =
               report(ctx, %{"category" => "dmca", "attestations_signed" => true})

      assert {:ok, [log]} = Sanctum.CallLog.list(ctx, tool: "registry")
      row = inspect({log.input, log.output})
      refute row =~ "copies my published work"
      refute row =~ "alice"

      assert %{
               "action" => "report",
               "category" => "dmca",
               "attestations_signed" => true,
               "details" => %{
                 "size" => byte_size(details),
                 "digest" => Prima.Digest.sha256(details)
               },
               "target_namespace" => %{"size" => 5, "digest" => Prima.Digest.sha256("alice")}
             } == Jason.decode!(log.input)

      assert %{"id" => "rep_1"} == Jason.decode!(log.output)
    end

    # The statement is a copyright claim's; another category's reporter
    # never saw it, so it is never sent for them.
    test "any other category is sent without the statement, whatever the call says",
         %{ctx: ctx} do
      for extra <- [%{}, %{"attestations_signed" => true}] do
        assert {:ok, %{"id" => "rep_1"}} = report(ctx, Map.put(extra, "category", "malware"))
      end

      sent = %{
        "category" => "malware",
        "target_namespace" => "alice",
        "target_entry_id" => nil,
        "details" => "It copies my published work.",
        "attestations_signed" => false
      }

      assert bodies_sent() == [sent, sent]
    end

    # Who may file a report: a person from their own session. A key and a
    # run are each refused before the registry; a tincture's request is
    # refused by the rules (`Compendium.Tincture.RulesTest`).
    test "a report sent with an API key is refused, and nothing reaches the registry",
         %{ctx: ctx} do
      assert {:error, reason} = report(%{ctx | auth_method: :api_key}, %{"category" => "dmca"})
      assert %Prima.Refusal{class: :forbidden} = Refusals.classify(reason)
      assert bodies_sent() == []
    end

    # Every kind of context a call can carry, and what a report gives each:
    # a person's own signed-in session files it; a paired device, a key, a
    # schedule, a webhook, a tincture, the system and an anonymous call are
    # each refused, and nothing reaches the registry.
    test "only a person's own session files a report: every other kind of context is refused",
         %{ctx: ctx} do
      assert {:ok, %{"id" => "rep_1"}} = report(ctx, %{"category" => "malware"})
      assert [_sent] = bodies_sent()

      for {kind, caller} <- [
            device: %{ctx | auth_method: :device, client_id: "cli_review"},
            api_key: %{ctx | auth_method: :api_key},
            scheduled: %{ctx | auth_method: :scheduled},
            webhook: %{ctx | auth_method: :webhook},
            tincture: %{ctx | auth_method: :tincture},
            system: %{ctx | auth_method: :system},
            anonymous: %{ctx | auth_method: nil, authenticated: false, user_id: nil}
          ] do
        assert {:error, _refused} = report(caller, %{"category" => "malware"}), "#{kind}"
        assert bodies_sent() == [], "#{kind} reached the registry"
      end
    end

    # Review 1143 round two (13): an Aqua turn's and a schedule's context
    # carry the person's session (`Sanctum.Tenancy.continuation/5`), so the
    # session alone does not say the person filed it. A report comes in by
    # the screen's door, which the console stamps on its own call
    # (`PrismWeb.Ops`); every other door is refused, with the sentence the
    # refusal has, and nothing reaches the registry.
    @session_required "A report is filed from your own signed-in session on CYFR, never from a " <>
                        "paired device, a key or a run."

    test "a report from an Aqua turn or a schedule is refused, though their context carries the session",
         %{ctx: ctx} do
      # A person who holds a push token, so nothing but the door refuses.
      person = Cyfr.Test.ShareFixtures.person!("Ro")

      :ok =
        CredentialStore.put_push_token(
          person.ctx,
          Compendium.RegistryHost.canonical_host(),
          "ro",
          "cyfr_pt_ro",
          "personal"
        )

      for {via, origin} <- [turn: "interactive", schedule: "schedule"] do
        {:ok, caller} =
          Sanctum.Tenancy.continuation(
            ctx.instance,
            person.user.id,
            person.athanor.id,
            origin,
            via
          )

        assert caller.auth_method == :session

        assert {:error, reason} =
                 report(caller, %{"category" => "dmca", "attestations_signed" => true})

        assert %Prima.Refusal{class: :forbidden, message: @session_required} =
                 Refusals.classify(reason),
               "#{via}"

        assert bodies_sent() == [], "#{via} reached the registry"
      end
    end

    test "a session's report is refused by every door but the screen's, and the sheet's own call passes",
         %{ctx: ctx} do
      for via <- Prima.Via.doors() -- [:screen] do
        assert {:error, reason} = report(%{ctx | via: via}, %{"category" => "malware"})
        assert %Prima.Refusal{message: @session_required} = Refusals.classify(reason), "#{via}"
        assert bodies_sent() == [], "#{via} reached the registry"
      end

      # The report sheet's call (`PrismWeb.ReportComponent`) goes through
      # the console, which stamps its door on whatever context it holds.
      args = %{
        "category" => "malware",
        "target_namespace" => "alice",
        "details" => "It copies my published work."
      }

      assert {:ok, %{"id" => "rep_1"}} =
               PrismWeb.Ops.call_tool(%{ctx | via: :turn}, "registry.report", args)

      assert [_sent] = bodies_sent()
    end

    test "a report asked from inside a run is refused at the plane, and nothing reaches the registry",
         %{ctx: ctx} do
      auth = reporting_authority()

      guest =
        Sanctum.Context.enter_guest(%{
          ctx
          | permissions: MapSet.new([:*]),
            authenticated: true,
            request_id: "req_report_in_chain"
        })

      assert {:error, _refused} =
               Sanctum.Gate.call_in_chain(
                 "registry",
                 guest,
                 %{
                   "action" => "report",
                   "category" => "malware",
                   "target_namespace" => "alice",
                   "details" => "It copies my published work."
                 },
                 auth,
                 lineage: Cyfr.Test.AttemptFixtures.lineage!(guest, %{authority: auth})
               )

      assert bodies_sent() == []
    end

    test "the registry's refusal of a report is shown in its own words",
         %{ctx: ctx, answer: answer} do
      message = "target_namespace not found"

      Agent.update(answer, fn _ ->
        {400, Jason.encode!(%{"errors" => [%{"code" => "EMPTY_TARGET", "message" => message}]})}
      end)

      assert {:error, reason} = report(ctx, %{"category" => "spam"})

      # The registry's words come last, alone; CYFR's naming of the
      # registry carries the answer's status.
      assert %Prima.Refusal{
               class: :invalid_argument,
               reason: {:registry, :invalid_request},
               message: said,
               stage: :execution
             } = Refusals.classify(reason)

      assert {naming, ^message} = Prima.Refusal.words(said)
      assert naming =~ ~r/\A\S+ \(HTTP 400, invalid_request\) said:\z/
    end
  end

  # A person who holds no push token yet is sent to the Registry page,
  # where the sync mints one, and nothing reaches the registry.
  # An authority whose run's ingress may call registry.report, so only the
  # operation's own plane decides.
  defp reporting_authority do
    node = "r:local.reporter"

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
            "max_concurrent_tasks" => 10
          },
          "edges" => %{"@ingress" => %{"tools" => ["registry.report"]}}
        }
      }
    }

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, auth} =
      Prima.Authority.root(
        %{source_ref: node, activation: %{node => "sha256:reporter"}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  test "a report or a report listing with no push token offers the Registry page's sync",
       %{ctx: ctx} do
    RegistryStub.start!(fn _request -> {500, ""} end)
    ctx = %{ctx | origin: :interactive}

    calls = [
      %{"action" => "list_my_reports"},
      %{
        "action" => "report",
        "category" => "spam",
        "target_namespace" => "alice",
        "details" => "Floods the search."
      }
    ]

    for args <- calls do
      assert {:error, reason} = Sanctum.Gate.call_external("registry", ctx, args)

      assert Refusals.classify(reason) == %Prima.Refusal{
               class: :setup_required,
               reason: :no_push_token,
               message: "You hold no push token yet: get a push token on the Registry page.",
               stage: :execution
             }
    end

    refute_received {:registry_request, _}
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all, as the
  # tool's provider answers it (`Compendium.Provider`).
  describe "what each action answers" do
    # A caller shown one action of registry learns of no other from the
    # words of its answers. Only descriptions are read: a field's name may
    # be an action's word.
    test "a view of one action names no other action in an answer's description" do
      tool = RegistryProvider.definition()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        answers =
          for operation <- view.operations,
              entry <- Prima.Operation.entries(operation),
              do: Prima.Arg.value_schema(entry)

        words =
          answers
          |> Enum.flat_map(&descriptions/1)
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each read and change of the registry is its declared entry", %{ctx: ctx} do
      RegistryStub.start!(fn
        %{method: "GET", path: "/v1/namespaces/alice"} ->
          {200, RegistryStub.answer(%{"slug" => "alice", "kind" => "personal"})}

        %{method: "GET", path: "/v1/namespaces/alice/tokens"} ->
          {200, RegistryStub.answer(%{"tokens" => [%{"id" => "tok_1", "label" => "laptop"}]})}

        %{method: "POST", path: "/v1/namespaces/alice/tokens"} ->
          {201, RegistryStub.answer(%{"id" => "tok_2", "token" => "cyfr_pt_issued"})}

        %{method: "DELETE", path: "/v1/namespaces/alice/tokens/tok_1"} ->
          {204, ""}

        %{method: "GET", path: "/v1/namespaces/alice/members"} ->
          {200, RegistryStub.answer(%{"members" => [%{"slug" => "bob", "role" => "member"}]})}

        %{method: "POST", path: "/v1/namespaces/alice/members"} ->
          {201, RegistryStub.answer(%{"slug" => "bob", "role" => "member"})}

        %{method: "PATCH", path: "/v1/namespaces/alice/members/bob"} ->
          {200, RegistryStub.answer(%{"slug" => "bob", "role" => "admin"})}

        %{method: "DELETE", path: "/v1/namespaces/alice/members/bob"} ->
          {204, ""}

        %{method: "POST", path: "/v1/abuse-reports"} ->
          {201, RegistryStub.answer(%{"id" => "rep_1"})}

        %{method: "GET", path: "/v1/abuse-reports/mine" <> _query} ->
          {200, RegistryStub.answer(%{"reports" => [%{"id" => "rep_1"}]})}

        %{method: "GET", path: "/v1/legal/version"} ->
          {200, RegistryStub.answer(%{"policy_version" => "2026-01-01", "policies" => []})}

        %{method: "GET", path: "/v1/legal/terms"} ->
          {200,
           RegistryStub.answer(%{
             "name" => "terms",
             "title" => "Terms",
             "content_markdown" => "# Terms"
           })}

        %{method: "GET", path: "/v1/legal/unwritten"} ->
          {200, RegistryStub.answer(%{"name" => "unwritten"})}
      end)

      :ok =
        CredentialStore.put_push_token(
          ctx,
          Compendium.RegistryHost.canonical_host(),
          "alice",
          "cyfr_pt_alice",
          "personal"
        )

      call = fn ctx, action, args ->
        Compendium.Provider.handle("registry", ctx, Map.put(args, "action", action))
      end

      held = &Prima.Test.Answers.assert_answer(Compendium.Provider, "registry", &1, &2, &3)
      alice = %{"slug" => "alice"}
      bob = Map.put(alice, "target_personal_slug", "bob")

      held.("get_namespace", "namespace", call.(ctx, "get_namespace", alice))
      held.("tokens_list", "tokens", call.(ctx, "tokens_list", alice))
      held.("members_list", "members", call.(ctx, "members_list", alice))

      {person, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))

      :ok =
        CredentialStore.put_push_token(
          person,
          Compendium.RegistryHost.canonical_host(),
          "alice",
          "cyfr_pt_person",
          "personal"
        )

      issue = Map.merge(alice, %{"action" => "tokens_issue", "label" => "ci-runner"})

      assert %{"token" => "cyfr_pt_issued"} =
               held.(
                 "tokens_issue",
                 "issued",
                 Sanctum.TestContext.confirming(
                   person,
                   &Compendium.Provider.handle("registry", &1, issue)
                 )
               )

      revoke = Map.put(alice, "token_id", "tok_1")

      assert %{revoked: "tok_1", namespace: "alice"} =
               held.("tokens_revoke", "revoked", call.(ctx, "tokens_revoke", revoke))

      held.("members_add", "member", call.(ctx, "members_add", Map.put(bob, "role", "member")))

      held.(
        "members_update",
        "member",
        call.(ctx, "members_update", Map.put(bob, "role", "admin"))
      )

      assert %{removed: "bob", namespace: "alice"} =
               held.("members_remove", "removed", call.(ctx, "members_remove", bob))

      held.(
        "report",
        "filed",
        call.(ctx, "report", %{
          "category" => "spam",
          "target_namespace" => "alice",
          "details" => "Floods the search."
        })
      )

      held.("list_my_reports", "filed", call.(ctx, "list_my_reports", %{}))
      held.("legal_version", "version", call.(ctx, "legal_version", %{}))

      assert %{"registry" => _, "base_url" => _} =
               held.("legal_page", "page", call.(ctx, "legal_page", %{"name" => "terms"}))

      held.("legal_page", "other", call.(ctx, "legal_page", %{"name" => "unwritten"}))
    end

    @tag :capture_log
    test "whoami is what this CYFR holds, a row that does not open among it", %{ctx: ctx} do
      registry = Compendium.RegistryHost.canonical_host()
      :ok = CredentialStore.put_push_token(ctx, registry, "alice", "cyfr_pt_alice", "personal")
      aad = Sanctum.CipherAAD.registry_token(ctx.user_id, registry, "damagedslug")
      {:ok, ciphertext} = Sanctum.Cipher.encrypt(Arca.Test.SuiteBoot.instance(), "not json", aad)

      :ok =
        Arca.RegistryTokenStorage.put(Arca.Test.SuiteBoot.instance(), %{
          user_id: ctx.user_id,
          registry: registry,
          namespace_slug: "damagedslug",
          credential_ciphertext: ciphertext
        })

      assert %{push_tokens: [%{namespace: "alice"}], damaged_credentials: [%{status: :corrupt}]} =
               Prima.Test.Answers.assert_answer(
                 Compendium.Provider,
                 "registry",
                 "whoami",
                 "held",
                 Compendium.Provider.handle("registry", ctx, %{"action" => "whoami"})
               )
    end

    # A device's request, and its signed answer completing it.
    test "each signed action is its request, then what its completion answers" do
      user = RegistryStub.person!()
      device = Sanctum.Test.Devices.paired!(user.id)
      {:ok, ctx} = Sanctum.DeviceCerts.verify_request(device.certificate, device.ctx)

      registry(device, fn %{path: path} ->
        case path do
          "/v1/tokens/mint" ->
            {200,
             RegistryStub.answer(%{
               "personal_namespace" => %{"slug" => "held-person", "token" => "cyfr_pt_personal"},
               "memberships" => [
                 %{"slug" => "acme.com", "role" => "admin", "token" => "cyfr_pt_acme"}
               ]
             })}

          "/v1/namespaces/publisher/claim" ->
            {201, RegistryStub.answer(%{"slug" => "acme.com", "txt_value" => "cyfr-verify=x"})}

          "/v1/namespaces/publisher/verify" ->
            {200, RegistryStub.answer(%{"slug" => "acme.com", "token" => "cyfr_pt_founder"})}

          "/v1/appeals" ->
            {201, RegistryStub.answer(%{"id" => "apl_1"})}
        end
      end)

      held = &Prima.Test.Answers.assert_answer(Compendium.Provider, "registry", &1, &2, &3)

      for {action, args, completed} <- [
            {"sync", %{}, "synced"},
            {"claim_publisher", %{"slug" => "acme.com"}, "claimed"},
            {"verify_publisher", %{"slug" => "acme.com"}, "verified"},
            {"appeal",
             %{"action_type" => "takedown", "action_ref" => "cmp_1", "argument" => "not mine"},
             "filed"}
          ] do
        args = Map.put(args, "action", action)
        asked = Compendium.Provider.handle("registry", ctx, args)
        held.(action, "request", asked)

        answer = signs(device, asked)

        held.(
          action,
          completed,
          Compendium.Provider.handle("registry", ctx, Map.put(args, "answer", answer))
        )
      end
    end
  end

  # Every description in a schema, at any depth.
  defp descriptions(%{} = schema) do
    own =
      case schema do
        %{"description" => text} when is_binary(text) -> [text]
        _other -> []
      end

    own ++ Enum.flat_map(Map.values(schema), &descriptions/1)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
