# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersEntriesTest do
  @moduledoc """
  The pages that read a completed write of `entry`, `registry` and
  `layout` read it by what its entry requires: handed the least answer
  each declaration allows (`Cyfr.Test.LeastAnswers`), each still shows
  the act done.
  """

  use PrismWeb.ConnCase, async: false

  alias Sanctum.Test.RegistryStub

  # The notes window on the desk, as a layout places it, and where a move takes it.
  @notes %{
    "tincture" => "t:local.notes",
    "placement" => "window",
    "order" => 0,
    "minimised" => false,
    "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}
  }

  @moved %{"x" => 500, "y" => 600, "w" => 4000, "h" => 5000}

  setup %{conn: conn} do
    user = test_user()
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  defp operation(provider, tool, action) do
    %{operations: operations} = Enum.find(provider.tools(), &(&1.name == tool))
    Enum.find(operations, &(&1.action == action))
  end

  defp least(provider, tool, action, entry),
    do: Prima.Operation.example_answer(operation(provider, tool, action), entry, :least)

  # The page as the person sees it, and a sentence as it reads there.
  defp shows?(view, sentence),
    do: render(view) =~ sentence |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  describe "the Compendium" do
    setup %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/compendium")
      {:ok, view: view}
    end

    test "a reset answered its least receipt says what it replaced", %{view: view} do
      %{replaced: replaced} = least(Compendium.Provider, "entry", "reset", "receipt")

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, fn ->
        render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})
      end)

      assert shows?(view, "Reset shelf-tool 1.0.0: replaced #{replaced}.")
    end

    # The least receipt took nothing with the entry and forgot one answer:
    # the sentence names nothing taken and counts that one.
    test "a removal answered its least receipt says the entry went and the answers it forgot",
         %{view: view} do
      %{removed_with: [], answers_forgotten: 1} =
        least(Compendium.Provider, "entry", "delete", "receipt")

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, fn ->
        render_click(view, "remove", %{
          "ref" => "r:local.shelf-tool:1.0.0",
          "shown" => %{"registrations" => [], "answers" => false}
        })
      end)

      assert shows?(
               view,
               "Removed shelf-tool 1.0.0. 1 standing answer given for it was forgotten."
             )
    end

    test "a push answered its least receipt says where it was pushed", %{view: view} do
      %{oci_reference: oci} = receipt = least(Compendium.Provider, "entry", "push", "receipt")
      send(view.pid, {:push_complete, "r:local.shelf-tool:1.0.0", {:ok, receipt}})

      assert shows?(view, "Pushed → #{oci}")
    end
  end

  describe "a pull's receipt" do
    test "names the entry each least answer landed, and lists nothing it does not carry" do
      for entry <- ~w(shipped registry registry_stale with_dependencies with_dependencies_stale) do
        answer = least(Compendium.Provider, "entry", "pull", entry)

        assert PrismWeb.PullReceipt.read(answer) == %{
                 entry: answer.entry_ref,
                 pulled: [],
                 failed: [],
                 optional_missing: [],
                 # A stale pull's note is the warning it carries.
                 note: Map.get(answer, :warning)
               },
               entry
      end
    end
  end

  describe "the registry page" do
    setup %{conn: conn, user: user} do
      RegistryStub.start!(fn
        %{method: "GET", path: "/v1/namespaces/acme.dev/tokens"} ->
          {200, Jason.encode!(%{"tokens" => []})}

        %{method: "GET", path: "/v1/namespaces/acme.dev/members"} ->
          {200, Jason.encode!(%{"members" => []})}

        %{method: "GET"} ->
          {404, ""}

        # An issuance the registry completes with no body to read.
        %{method: "POST", path: "/v1/namespaces/acme.dev/tokens"} ->
          {201, "null"}

        %{method: method, path: path} ->
          flunk("the page sent #{method} #{path} to the registry")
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
          "acme.dev",
          "cyfr_pt_acme",
          "admin"
        )

      {view, _html} = mount_athanor(conn, "/registry")
      render_async(view, 5_000)
      {:ok, view: view, ctx: ctx}
    end

    # An issued token is never shown as a failure: one request went out
    # and the registry made the token, whether or not its secret came back.
    @issued_unread "Push token issued, but its secret could not be read. " <>
                     "Revoke it and issue another to copy one."

    test "an issued token whose answer carries no secret says it was issued", %{view: view} do
      manage!(view)

      Cyfr.Test.LeastAnswers.serve(
        Compendium.Provider,
        %{"registry.tokens_issue" => "issued"},
        fn ->
          render_submit(view, "issue-token", %{"label" => "review"})
          render_async(view, 5_000)
        end
      )

      html = render(view)
      assert html =~ Phoenix.HTML.html_escape(@issued_unread) |> Phoenix.HTML.safe_to_string()
      refute html =~ "could not be read.</"
      refute html =~ "Issuing failed"
    end

    test "a confirmed issuance the registry answers 201 null says it was issued",
         %{view: view, ctx: ctx} do
      manage!(view)
      view |> form("#issue-token", %{"label" => "review"}) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "registry.tokens_issue"}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), ctx.user_id)

      Sanctum.TestContext.prove!(ctx, ref)

      assert_receive {:registry_request,
                      %{method: "POST", path: "/v1/namespaces/acme.dev/tokens"}},
                     5000

      escaped = Phoenix.HTML.html_escape(@issued_unread) |> Phoenix.HTML.safe_to_string()

      Prima.Test.Wait.wait_until(
        fn -> String.contains?(render(view), [escaped, "answer could not be read"]) end,
        5000,
        "the issuance's message"
      )

      html = render(view)
      refute_received {:registry_request, %{method: "POST"}}
      assert html =~ escaped
    end

    defp manage!(view) do
      render_click(view, "manage", %{"slug" => "acme.dev"})
      render_async(view, 5_000)
      view
    end

    test "a revoke answered its least receipt says which token went, of which namespace",
         %{view: view} do
      %{revoked: id, namespace: slug} =
        least(Compendium.Provider, "registry", "tokens_revoke", "revoked")

      manage!(view)

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, fn ->
        render_click(view, "revoke-token", %{"id" => "tok_least", "slug" => "acme.dev"})
        render_async(view, 5_000)
      end)

      assert shows?(view, "Revoked push token #{id} of #{slug}.")
    end

    test "a member's removal answered its least receipt says who went, from which namespace",
         %{view: view} do
      %{removed: handle, namespace: slug} =
        least(Compendium.Provider, "registry", "members_remove", "removed")

      manage!(view)

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, fn ->
        render_click(view, "remove-member", %{"handle" => "bob", "slug" => "acme.dev"})
        render_async(view, 5_000)
      end)

      assert shows?(view, "Removed #{handle} from #{slug}.")
    end

    # The page reads only `url` of the request, which the least answer
    # lacks, so its sentence is the same for any answer without one: the
    # call log's row of the sync is what shows the page sent it and was
    # answered that request.
    test "a sync answered its least request, which names no sign page, still says it was asked",
         %{view: view} do
      request = least(Compendium.Provider, "registry", "sync", "request")
      refute Map.has_key?(request, :url)

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, %{"registry.sync" => "request"}, fn ->
        render_click(view, "sync", %{})
      end)

      refute shows?(view, "Getting a push token failed")

      assert shows?(
               view,
               "The request waits for your passkey, but CYFR named no page to sign it on here."
             )

      {:ok, rows} = Sanctum.CallLog.list(:sys.get_state(view.pid).socket.assigns.context, [])
      assert [%{status: "success", output: output}] = Enum.filter(rows, &(&1.action == "sync"))
      assert Map.keys(Jason.decode!(output)) == Enum.map(Map.keys(request), &Atom.to_string/1)
    end

    test "a sync answered its least sign page opens that page and says to sign there",
         %{view: view} do
      %{url: url} = least(Compendium.Provider, "registry", "sync", "sign_page")

      Cyfr.Test.LeastAnswers.serve(Compendium.Provider, %{"registry.sync" => "sign_page"}, fn ->
        render_click(view, "sync", %{})
      end)

      assert_push_event(view, "system_layer:hop", %{url: ^url})
      assert shows?(view, "Sign the request for a push token with your passkey in the new tab.")
    end
  end

  describe "the desktop's arrangement writes" do
    setup %{user: user} do
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}
      base = Path.join(System.tmp_dir!(), "answers_entries_#{System.unique_integer([:positive])}")
      Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

      on_exit(fn ->
        File.rm_rf(base)
        reload_registry(athanor.id)
      end)

      lay!(ctx, "board", %{"entry" => "index.html", "canvas" => %{"data" => ["runs.changes"]}})

      {:ok, _} =
        Arca.CanvasVersions.publish(
          Sanctum.Context.actor(ctx),
          Prima.EntryRef.canvas_key("local", "board"),
          %{Arca.CanvasVersions.empty() | working: "1.0.0"},
          0
        )

      lay!(ctx, "notes", %{"entry" => "index.html", "frame" => %{}})

      person =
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

      {:ok, %{revision: revision}} = Compendium.Providers.Layout.read(person)

      # Published twice, so the layout the shell holds stands at a revision
      # past the least answer's.
      for published <- [revision, revision + 1] do
        {:ok, %{revision: _}} =
          Compendium.Providers.Layout.handle("layout", person, %{
            "action" => "edit",
            "document" => %{
              "version" => 4,
              "daily" => "t:local.board",
              "workspace" => "t:local.board",
              "postures" => %{"desk" => %{"tinctures" => [@notes]}}
            },
            "revision" => published
          })
      end

      {:ok, athanor: athanor, person: person}
    end

    # A tincture version committed in the athanor's tree and its entry row.
    defp lay!(ctx, name, tincture) do
      manifest = %{
        "name" => name,
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => tincture
      }

      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
        manifest: manifest,
        files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
      )

      digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
      {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      {:ok, _} =
        Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
          id: "cmp_#{name}_#{System.unique_integer([:positive])}",
          name: name,
          version: "1.0.0",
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

      Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    end

    defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

    defp shell!(conn) do
      {view, _html} = mount_desktop(conn)

      Prima.Test.Wait.wait_until(
        fn ->
          render(view)
          %{arrangement: arrangement, showing: showing} = assigns(view)
          arrangement != nil and showing != :pending
        end,
        5_000,
        "the shell to settle"
      )

      ready!(view)
    end

    # The canvas shown reports `ready`, so no ready deadline falls it back.
    defp ready!(view) do
      frames = assigns(view).frames

      case Prism.Frames.get(frames, {:canvas, Prism.Frames.visible_canvas(frames)}) do
        %{state: :live, id: id} ->
          render_hook(view, "frame_verb", %{
            "frame" => id,
            "message" => Prima.TinctureWire.shell_message(:ready, id, %{})
          })

        _none ->
          :ok
      end

      view
    end

    defp notes(view, subject),
      do: Prism.Frames.get(assigns(view).frames, {:app, subject, "t:local.notes"})

    # A move of the notes window, written under the least answers.
    defp moved!(view, subject) do
      Cyfr.Test.LeastAnswers.serve(Compendium.Providers.Layout, fn ->
        render_hook(view, "frame_move", %{
          "frame" => notes(view, subject).id,
          "geometry" => @moved
        })

        send(view.pid, :write_layout)
        render(view)
      end)
    end

    test "a move of the daily thread's window, published at its least answer, stands on that revision",
         %{conn: conn} do
      %{revision: revision, digest: digest} =
        least(Compendium.Providers.Layout, "layout", "edit", "published")

      view = shell!(conn)
      held = assigns(view).layout_base
      assert held.revision != revision and held.digest != digest
      moved!(view, "daily")

      assert %{revision: ^revision, digest: ^digest} = assigns(view).layout_base
      assert assigns(view).pending == []
      assert %{placement: {:window, %{x: 500, y: 600}}} = notes(view, "daily")
      refute shows?(view, "Your arrangement could not be saved")
    end

    test "a move of a workspace thread's window, arranged at its least answer, stands on that revision",
         %{conn: conn, athanor: athanor, person: person} do
      %{revision: revision} = least(Compendium.Providers.Layout, "layout", "arrange", "arranged")
      thread = Prima.UUID7.generate_id("thread")
      now = DateTime.utc_now()

      {1, _} =
        Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
          Arca.Repo.insert_all(Arca.Schemas.Thread, [
            %{
              id: thread,
              athanor_id: athanor.id,
              kind: "workspace",
              workspace_state: "done",
              title: "Busy",
              created_by: Prima.Author.system(),
              last_message_at: now,
              inserted_at: now,
              updated_at: now
            }
          ])
        end)

      # Arranged twice, so the arrangement the shell holds stands at a
      # revision past the least answer's.
      for written <- [0, 1] do
        {:ok, _} =
          Compendium.Providers.Layout.handle("layout", person, %{
            "action" => "arrange",
            "thread" => thread,
            "arrangement" => %{"postures" => %{"desk" => %{"tinctures" => [@notes]}}},
            "revision" => written
          })
      end

      view = shell!(conn)
      Cyfr.Test.ShellAddress.address(view, %{"canvas" => thread})
      ready!(view)
      assert %{base: %{revision: held}} = assigns(view).arrangements[thread]
      assert held != revision
      moved!(view, thread)

      assert %{base: %{revision: ^revision}} = assigns(view).arrangements[thread]
      assert assigns(view).pending == []
      refute shows?(view, "Your arrangement could not be saved")
    end
  end

  describe "a build's and a canvas trial's completion" do
    # The flash is one sentence for every build that answered; what the
    # page takes from the answer is its output, the answer it was handed.
    test "a build answered its least compiled answer says the build completed", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/builds")
      compiled = least(Compendium.Builds.Provider, "build", "compile", "compiled")

      send(view.pid, {:build_complete, {:ok, compiled}})

      assert shows?(view, "Build completed successfully.")
      refute has_element?(view, "[data-test=build-refusal]")
    end

    # `next/1` reads nothing of an activation: any answer shows the working
    # version. What depends on the answer is that it is one, so a refusal
    # in its place does not.
    test "a canvas trial answered its least activation shows the working version" do
      trial = least(Compendium.Providers.Canvas, "canvas", "activate", "trial")
      refused = %Prima.Refusal{class: :not_owner, reason: :not_owner, message: "Not yours."}

      assert Prism.CanvasValidation.next({:ok, trial}) == {:show_working, :else_fallback}
      refute Prism.CanvasValidation.next({:error, refused}) == {:show_working, :else_fallback}
    end
  end
end
