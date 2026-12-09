# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.TinctureDataControllerTest do
  @moduledoc """
  The tincture data routes (`/_f/v1/invoke`, `/_f/v1/action`): a frame's
  per-open credential as a bearer and nothing else, held at every request
  to its row, its source, the version it opened and the grant it was
  opened under; the tincture's declaration as the grant, enforced before
  dispatch; a public tincture's page admitted under its public profile
  only; and the per-frame invocation rate.

  A frame whose page connects to origins beyond the endpoint is admitted
  as any frame is: by its credential, its version and its grant.

  A canvas's credential, a validation trial's among them, is refused on
  these routes (`canvas_path_required`) before any charge, and a canvas's
  own data path routes no invoke or action.
  """

  # Mints and suspends frame credentials, writes platform settings and
  # meters rates, all of them process-wide.
  use CyfrWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.FrameSocket, as: Socket
  alias Prima.TinctureWire
  alias Sanctum.TinctureAuth

  # A provider of one read. Each read tells the process registered as
  # `:tincture_read_probe`, so a case sees whether the read was made at
  # all.
  defmodule ReadProbe do
    @moduledoc false
    @behaviour Prima.Provider

    alias Prima.Operation

    @impl true
    def service, do: "read-probe"

    @impl true
    def tools do
      [
        Operation.tool([
          Operation.new("read_probe", "read", "Read the probe", [],
            kind: :read,
            planes: [:external]
          )
        ])
      ]
    end

    @impl true
    def handle("read_probe", _ctx, %{"action" => "read"}) do
      if observer = Process.whereis(:tincture_read_probe), do: send(observer, :read_probe_read)
      {:ok, %{"read" => true}}
    end
  end

  @version "1.0.0"

  # How long a read or a stream connection's answer may take on a loaded
  # host. Each wait ends on the answer itself; this bounds one that never
  # comes.
  @answer_ms 10_000

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)

    # The source is a person signed in and working in their own athanor.
    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    own = Sanctum.Test.People.athanor!(user)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
    {:ok, session} = Sanctum.TestContext.create_session(issuer)

    {:ok, source} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token, entry: :loopback)

    echo!(source)

    {:ok, source: source, session: session}
  end

  for damage <- [:node, :ingress], route <- [:action, :invoke] do
    test "a frame whose grant lost its own #{damage} is refused its #{route} as a damaged head",
         %{source: source} do
      damage = unquote(damage)
      route = unquote(route)
      name = "lost-#{damage}-#{route}"
      ref = "t:local.#{name}"

      digest =
        tincture!(
          source,
          name,
          %{"connect" => ["api.beyond.example"], "actions" => ["system.status"]},
          [%{"ref" => "r:local.echo", "reason" => "echo"}]
        )

      frame = frame!(source, name, digest)
      assert action(frame.bearer, "system.status").status == 200

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          source,
          %{
            id: "prof_" <> String.replace(name, "-", "_"),
            kind: :owner,
            source_ref: ref,
            label: "default",
            status: :active
          },
          %{
            id: "cons_lost_#{damage}_#{route}",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: :live,
            commit_digest: "sha256:commit",
            resolved_policy: lost_policy(damage, ref),
            activation: %{ref => "sha256:act"}
          }
        )

      assert %{class: "corrupt"} = refused(lost_request(route, frame.bearer), route)
    end
  end

  # A head's policy that lost the tincture's own node, or kept the node and
  # lost its ingress.
  defp lost_policy(:node, _ref), do: Jason.encode!(%{"canonical" => "jcs-1", "nodes" => %{}})

  defp lost_policy(:ingress, ref),
    do:
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          ref => %{"limits" => Prima.Test.AuthorityFixtures.limits_map(), "edges" => %{}}
        }
      })

  defp lost_request(:action, bearer), do: action(bearer, "system.status")

  defp lost_request(:invoke, bearer),
    do:
      data(
        :invoke,
        TinctureWire.request(:invoke, %{ref: "r:local.echo:1.0.0", function: "api#run", args: %{}}),
        bearer: bearer
      )

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  # A tincture version in the source's athanor declaring `block` (its
  # actions and streams) and `deps` (its static dependencies). Answers
  # its release digest.
  defp tincture!(ctx, name, block, deps) do
    put_version!(ctx, name, %{
      "name" => name,
      "version" => @version,
      "publisher" => "local",
      "tincture" => Map.merge(%{"entry" => "index.html"}, block),
      "dependencies" => %{"static" => deps}
    })
  end

  # A canvas version in the source's athanor with the canvas block
  # `desktop`, put as any version's row is: a canvas declaring a stream no
  # provider declares yet is refused at publish, not at this row. Answers
  # its release digest.
  defp canvas!(ctx, name, desktop) do
    put_version!(ctx, name, %{
      "name" => name,
      "version" => @version,
      "publisher" => "local",
      "tincture" => %{
        "entry" => "index.html",
        "canvas" => desktop
      }
    })
  end

  # The reagent the fixtures' tinctures name as their static dependency,
  # installed so a tincture's closure resolves as an installed one does.
  defp echo!(ctx) do
    put_row!(ctx, "r", "echo", %{
      "name" => "echo",
      "version" => @version,
      "publisher" => "local"
    })
  end

  defp put_version!(ctx, name, manifest), do: put_row!(ctx, "t", name, manifest)

  defp put_row!(ctx, kind, name, manifest) do
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: Map.get(manifest, "version", @version),
        kind: kind,
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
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

    release_digest
  end

  defp declared!(ctx, name) do
    tincture!(
      ctx,
      name,
      %{"actions" => ["system.status"], "streams" => [%{"name" => "mcp_servers.changes"}]},
      [%{"ref" => "r:local.echo", "reason" => "echo"}]
    )
  end

  defp frame_id, do: "frm_data_#{System.unique_integer([:positive])}"

  # A public tincture's address names its athanor by its route segment.
  defp address(ctx) do
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    Sanctum.Tenancy.Athanors.route_slug(athanor)
  end

  # The frame the shell would open for `name`: its credential, row id and
  # frame id, minted at `revision`, or by default at the revision of the
  # grant the version opens under, granted first as the person would grant
  # it (`Sanctum.Test.ConsentFixtures.grant_tincture!/3`) when it holds none.
  defp frame!(source, name, digest, revision \\ nil) do
    reference = %{publisher: "local", name: name, version: @version}
    revision = revision || standing_revision!(source, name)
    frame = frame_id()

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_frame_credential(source, reference, digest, revision, frame)

    %{bearer: bearer, id: id, frame_id: frame}
  end

  defp standing_revision!(source, name) do
    case Sanctum.Consent.tincture_grant(source, "t:local.#{name}:#{@version}") do
      {:ok, %{revision: revision}} ->
        revision

      {:error, :ungranted} ->
        Sanctum.Test.ConsentFixtures.grant_tincture!(source, "t:local.#{name}")
        1
    end
  end

  defp data(kind, body, opts \\ []) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", Keyword.get(opts, :origin, "null"))
      |> Map.put(:remote_ip, Keyword.get(opts, :ip, {127, 0, 0, 1}))

    conn =
      case Keyword.get(opts, :bearer) do
        nil -> conn
        bearer -> put_req_header(conn, "authorization", TinctureWire.bearer(bearer))
      end

    post(conn, Keyword.get(opts, :path, TinctureWire.route(kind)), Jason.encode!(body))
  end

  defp action(bearer, operation, opts \\ []) do
    body = TinctureWire.request(:action, %{operation: operation, args: %{}})
    data(:action, body, Keyword.put(opts, :bearer, bearer))
  end

  defp answer(conn, kind), do: TinctureWire.decode_answer(kind, Jason.decode!(conn.resp_body))

  defp refused(conn, kind) do
    assert {:refused, projection} = answer(conn, kind)
    projection
  end

  defp mcp_rows(tool),
    do: Arca.Repo.all(from(l in Arca.Schemas.McpLog, where: l.tool == ^tool))

  # The gate's decisions for `tool`: what was dispatched, whether or not
  # the request log keeps a row of it.
  defp decisions(tool),
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))

  # ---------------------------------------------------------------------------
  # Who is asking
  # ---------------------------------------------------------------------------

  describe "the frame credential" do
    test "a declared action runs through the gate as the frame's person, in its athanor",
         %{source: source} do
      frame = frame!(source, "act-dash", declared!(source, "act-dash"))
      conn = action(frame.bearer, "system.status")

      assert conn.status == 200
      assert {:ok, _status} = answer(conn, :action)
      assert get_resp_header(conn, "access-control-allow-origin") == ["null"]
      assert get_resp_header(conn, "access-control-allow-credentials") == []

      # A refusal after the frame was established is recorded as its
      # person's, in its athanor.
      assert action(frame.bearer, "execution.list").status == 403
      assert [row] = decisions("tincture")
      assert {row.action, row.admission} == {"system_action", "refused"}
      assert {row.user_id, row.athanor_id} == {source.user_id, source.athanor_id}
    end

    test "a request with no credential and no public tincture is no frame", %{source: source} do
      declared!(source, "none-dash")

      conn =
        data(:action, TinctureWire.request(:action, %{operation: "system.status", args: %{}}))

      assert conn.status == 401
      assert %{class: "unauthenticated", stage: "admission"} = refused(conn, :action)
      assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
    end

    test "a session token, an API key or a session cookie is never a frame credential",
         %{source: source, session: session} do
      declared!(source, "cookie-dash")
      body = TinctureWire.request(:action, %{operation: "system.status", args: %{}})

      conn = data(:action, body, bearer: session.token)
      assert %{class: "unauthenticated"} = refused(conn, :action)

      cookie =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("cookie", "_cyfr_key=" <> session.token)
        |> post(TinctureWire.route(:action), Jason.encode!(body))

      assert cookie.status == 401
      assert Enum.all?(decisions("tincture"), &(&1.admission == "refused" and is_nil(&1.user_id)))
    end

    test "a suspended frame is refused, a resumed one admitted, a revoked one refused at once",
         %{source: source} do
      frame = frame!(source, "state-dash", declared!(source, "state-dash"))

      {:ok, _} = TinctureAuth.suspend_frame(source, frame.id)
      suspended = action(frame.bearer, "system.status")
      assert suspended.status == 403
      assert %{class: "forbidden", stage: "admission"} = refused(suspended, :action)

      {:ok, _} = TinctureAuth.resume_frame(source, frame.id)
      assert action(frame.bearer, "system.status").status == 200

      # A closed tab: the shell's terminate revokes every credential it
      # minted, and the next request is refused.
      {:ok, _} = TinctureAuth.revoke_frame(source, frame.id)
      assert %{class: "unauthenticated"} = refused(action(frame.bearer, "system.status"), :action)
    end

    test "an unobserved frame's credential past its deadline is refused at the next request",
         %{source: source} do
      # A killed shell revokes nothing; the deadline is the backstop.
      frame = frame!(source, "late-dash", declared!(source, "late-dash"))
      assert action(frame.bearer, "system.status").status == 200

      {1, _} =
        Arca.Repo.update_all(
          from(f in Arca.Schemas.FrameCredential, where: f.id == ^frame.id),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      assert %{class: "unauthenticated"} = refused(action(frame.bearer, "system.status"), :action)
    end

    test "a bearer this server did not sign as a frame credential is refused", %{source: source} do
      frame = frame!(source, "forged-dash", declared!(source, "forged-dash"))

      assert %{class: "unauthenticated"} =
               refused(action(frame.bearer <> "x", "system.status"), :action)

      {:ok, %{credential: asset}} =
        TinctureAuth.mint_asset_credential(source, declared!(source, "a2"))

      assert %{class: "unauthenticated"} = refused(action(asset, "system.status"), :action)
    end

    test "a credential presented for another version is refused", %{source: source} do
      frame = frame!(source, "moved-dash", declared!(source, "moved-dash"))

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.Entry, where: c.name == "moved-dash"),
          set: [release_digest: "sha256:" <> String.duplicate("f", 64)]
        )

      conn = action(frame.bearer, "system.status")
      assert conn.status == 403
      assert %{class: "forbidden", stage: "admission"} = refused(conn, :action)
    end

    test "a tincture with no grant reaches nothing: its declaration is never its grant, and it is asked for one",
         %{source: source} do
      frame = frame!(source, "bare-dash", declared!(source, "bare-dash"), 0)

      conn = action(frame.bearer, "system.status")
      assert %{class: "consent_required", stage: "admission"} = refused(conn, :action)
    end

    test "a version that reads more than its grant names reaches nothing and is asked again",
         %{source: source} do
      # 1.0.0 declares a stream; the newest, 1.0.1, which the grant was
      # made for, declares none.
      older = declared!(source, "more-dash")

      put_version!(source, "more-dash", %{
        "name" => "more-dash",
        "version" => "1.0.1",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html", "actions" => ["system.status"]},
        "dependencies" => %{"static" => [%{"ref" => "r:local.echo", "reason" => "echo"}]}
      })

      Sanctum.Test.ConsentFixtures.grant_tincture!(source, "t:local.more-dash")
      frame = frame!(source, "more-dash", older, 1)

      conn = action(frame.bearer, "system.status")
      assert %{class: "consent_required", stage: "admission"} = refused(conn, :action)
    end

    test "a credential presented for another grant is refused", %{source: source} do
      frame = frame!(source, "grant-dash", declared!(source, "grant-dash"))
      assert action(frame.bearer, "system.status").status == 200

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          source,
          %{
            id: "prof_grant_dash",
            kind: :owner,
            source_ref: "t:local.grant-dash",
            label: "owner",
            status: :active
          },
          %{
            id: "cons_grant_dash",
            revision: 2,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: :live,
            commit_digest: "sha256:commit",
            resolved_policy: Sanctum.Test.ConsentFixtures.empty_policy("t:local.grant-dash"),
            activation: %{"t:local.grant-dash" => "sha256:act"}
          }
        )

      assert %{class: "forbidden"} = refused(action(frame.bearer, "system.status"), :action)

      # A frame opened under the grant as it now stands is admitted.
      current = frame!(source, "grant-dash", digest_of("grant-dash"), 2)
      assert action(current.bearer, "system.status").status == 200
    end

    test "a credential replayed from elsewhere carries its bound authority and nothing wider",
         %{source: source} do
      frame = frame!(source, "replay-dash", declared!(source, "replay-dash"))
      elsewhere = [ip: {203, 0, 113, 9}, origin: "https://attacker.example"]

      # Proven, not refused: the same person, athanor and declaration...
      conn = action(frame.bearer, "system.status", elsewhere)
      assert conn.status == 200
      # ...and no CORS grant for an origin the deployment does not list.
      assert get_resp_header(conn, "access-control-allow-origin") == []

      # ...and nothing the declaration does not name, as the same person.
      assert %{class: "forbidden"} =
               refused(action(frame.bearer, "execution.list", elsewhere), :action)

      assert [row] = decisions("tincture")
      assert {row.user_id, row.athanor_id} == {source.user_id, source.athanor_id}
    end
  end

  defp digest_of(name) do
    Arca.Repo.one!(
      from(c in Arca.Schemas.Entry, where: c.name == ^name, select: c.release_digest)
    )
  end

  # ---------------------------------------------------------------------------
  # The grant
  # ---------------------------------------------------------------------------

  describe "the declaration is the grant" do
    test "an action outside it is refused before dispatch", %{source: source} do
      frame = frame!(source, "narrow-dash", declared!(source, "narrow-dash"))
      conn = action(frame.bearer, "execution.list")

      assert conn.status == 403

      assert %{class: "forbidden", stage: "admission", message: message} =
               refused(conn, :action)

      assert message =~ "does not declare that action"
      # The one decision is this route's refusal: the gate never saw it.
      assert [%{tool: "tincture", action: "system_action", refusal_class: "forbidden"}] =
               Arca.Repo.all(Arca.Schemas.DecisionLog)
    end

    # A stored version whose declaration names a tool only an agent asks
    # for never reached its row through publish; read at the request, its
    # declaration does not read, and nothing of it is dispatched.
    for tool <- ["layout.edit", "schedule.create", "schedule.update"] do
      test "a declared #{tool} is refused before dispatch, and so is the rest of its declaration",
           %{source: source} do
        tool = unquote(tool)
        name = "agent-only-#{String.replace(tool, ".", "-")}"

        digest =
          tincture!(source, name, %{"actions" => ["system.status", tool]}, [])

        frame = frame!(source, name, digest)

        for operation <- [tool, "system.status"] do
          conn = action(frame.bearer, operation)

          assert conn.status == 403, operation

          assert %{class: "forbidden", stage: "admission", message: message} =
                   refused(conn, :action)

          assert message =~ "declares nothing it can reach: its declaration does not read",
                 operation
        end

        # Each decision is this route's refusal: the gate never saw either.
        assert [_, _] = rows = Arca.Repo.all(Arca.Schemas.DecisionLog)

        assert Enum.all?(
                 rows,
                 &match?(
                   %{tool: "tincture", action: "system_action", refusal_class: "forbidden"},
                   &1
                 )
               )

        assert Arca.Repo.all(Arca.Schemas.CronSchedule) == []
      end
    end

    test "a declared reagent's function is invoked through the tincture operation with its function and args",
         %{source: source} do
      frame = frame!(source, "inv-dash", declared!(source, "inv-dash"))

      body =
        TinctureWire.request(:invoke, %{
          ref: "r:local.echo:1.0.0",
          function: "api#run",
          args: %{"x" => 1}
        })

      conn = data(:invoke, body, bearer: frame.bearer)
      refute conn.resp_body =~ "does not declare"

      assert [row] = mcp_rows("tincture")
      assert row.action == "invoke_protected"

      assert %{
               "publisher" => "local",
               "tincture_name" => "inv-dash",
               "reference" => "r:local.echo:1.0.0",
               "function" => "api#run",
               "args" => %{"x" => 1}
             } = Jason.decode!(row.input)
    end

    test "a reagent outside it is refused before dispatch", %{source: source} do
      frame = frame!(source, "inv-narrow", declared!(source, "inv-narrow"))

      body =
        TinctureWire.request(:invoke, %{ref: "r:local.stripe", function: "api#run", args: %{}})

      conn = data(:invoke, body, bearer: frame.bearer)

      assert conn.status == 403
      assert %{class: "forbidden", message: message} = refused(conn, :invoke)
      assert message =~ "does not declare that reagent"
      refute Enum.any?(decisions("tincture"), &(&1.action == "invoke_protected"))
    end

    test "a body at another version or with a field its kind does not carry is refused unread",
         %{source: source} do
      frame = frame!(source, "body-dash", declared!(source, "body-dash"))
      body = TinctureWire.request(:action, %{operation: "system.status", args: %{}})

      for bad <- [%{body | "v" => 2}, Map.put(body, "credential", frame.bearer)] do
        conn = data(:action, bad, bearer: frame.bearer)
        assert conn.status == 400
        assert %{class: "invalid_argument"} = refused(conn, :action)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # A public tincture's page
  # ---------------------------------------------------------------------------

  describe "a page's call reaches its function" do
    # A reagent the page declares, published from the suite's guest, whose
    # functions document names one qualified function; a scripted worker
    # service runs it, so what its runner receives is the call document
    # as dispatched.
    @qualified "model:chat/chat@1.0.0#chat"

    defp chat_dep!(source) do
      name = "qualified-dep"
      reference = "r:local.#{name}:#{@version}"

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          source,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: @version},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {1, _} =
        from(e in Arca.Schemas.Entry, where: e.name == ^name and e.kind == "r")
        |> Arca.Repo.update_all(
          set: [
            functions:
              Jason.encode!([
                %{
                  "name" => @qualified,
                  "docs" => "",
                  "params" => [%{"name" => "request", "type" => "string"}],
                  "result" => "string",
                  "json" => true
                }
              ])
          ]
        )

      previous = Application.get_env(:cyfr, :locus_runtime_workers)

      Prima.Test.Env.put_app_env(
        :cyfr,
        :locus_runtime_workers,
        Cyfr.Test.ScriptedWorker.workers(reference, previous)
      )

      start_supervised!({Cyfr.Test.ScriptedWorker, ref: reference, script: [%{"ran" => true}]})
      Cyfr.Test.ScriptedWorker.fresh_limits!(source, [reference])
      Cyfr.Test.Sandbox.stop_work_on_exit()
      reference
    end

    # The tincture's owner profile, its head activating the tincture and
    # the reagent and granting the edge between them.
    defp owner_profile!(source, node, dep) do
      {:ok, entry, _ref} = Compendium.Entry.resolve_entry(source, node)
      {:ok, %{graph: activation}} = Compendium.Activation.resolve_verified(source, entry)
      limits = Prima.Test.AuthorityFixtures.limits_map(%{})

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          source,
          %{
            id: "prof_qualified",
            kind: :owner,
            source_ref: node,
            label: "owner",
            status: :active
          },
          %{
            id: "consent_prof_qualified",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :open_inert,
            shape_digest: "sha256:shape-qualified",
            commit_digest: "sha256:commit-qualified",
            resolved_policy:
              Jason.encode!(%{
                "canonical" => "jcs-1",
                "nodes" => %{
                  node => %{"limits" => limits, "edges" => %{"@ingress" => %{}, dep => %{}}},
                  dep => %{"limits" => limits, "edges" => %{}}
                }
              }),
            activation: activation,
            vault_refs: []
          }
        )
    end

    test "a qualified function name a frame sends is the call its reagent's run receives, as written",
         %{source: source} do
      reference = chat_dep!(source)
      dep = "r:local.qualified-dep"
      node = "t:local.qualified-dash"
      digest = tincture!(source, "qualified-dash", %{}, [%{"ref" => dep, "reason" => "chat"}])
      owner_profile!(source, node, dep)
      frame = frame!(source, "qualified-dash", digest, 1)

      args = %{"request" => "hello"}
      body = TinctureWire.request(:invoke, %{ref: reference, function: @qualified, args: args})

      assert data(:invoke, body, bearer: frame.bearer).status == 200
      assert [%{input: input}] = Cyfr.Test.ScriptedWorker.calls()
      assert input == %{"function" => @qualified, "args" => args}
    end
  end

  # ---------------------------------------------------------------------------
  # A frame's invoke: its run as it happens
  # ---------------------------------------------------------------------------

  describe "a frame's invoke" do
    # A frame of a tincture declaring the scripted reagent, run under the
    # tincture's owner profile, whose runs play `script`.
    defp streaming!(source, name, script) do
      reference = chat_dep!(source)
      :ok = Cyfr.Test.ScriptedWorker.script(script)
      dep = "r:local.qualified-dep"
      node = "t:local.#{name}"
      digest = tincture!(source, name, %{}, [%{"ref" => dep, "reason" => "chat"}])
      owner_profile!(source, node, dep)
      {reference, frame!(source, name, digest, 1)}
    end

    defp invoke!(frame, reference, args \\ %{"request" => "hello"}) do
      body = TinctureWire.request(:invoke, %{ref: reference, function: @qualified, args: args})
      data(:invoke, body, bearer: frame.bearer)
    end

    defp streamed(conn) do
      assert conn.status == 200
      assert {:ok, events, answer} = TinctureWire.decode_stream(:invoke, conn.resp_body)
      {events, answer}
    end

    defp delta(text), do: %{"type" => "text.delta", "text" => text}

    test "streams its run's events, the deltas between its durable ones in order, then its result",
         %{source: source} do
      {reference, frame} =
        streaming!(source, "stream-dash", [
          {:emit, [delta("Sun"), delta("ny")]},
          {:output, %{"temperature" => 21}}
        ])

      conn = invoke!(frame, reference)
      assert [type] = get_resp_header(conn, "content-type")
      assert String.starts_with?(type, TinctureWire.stream_type())
      assert {events, {:ok, %{"temperature" => 21}}} = streamed(conn)

      # Every event of its run, each once, in the order a reader of its
      # stream reads them, the deltas still buffered among them. (A live
      # durable event's data is what its writer published, which a row
      # need not hold whole.)
      assert [%{"type" => "execution.started", "execution_id" => id} | _] = events
      assert %{"type" => "execution.completed"} = List.last(events)

      replayed =
        Arca.Test.SuiteBoot.instance()
        |> Opus.events_since(id, {0, 0}, source.athanor_id)
        |> Jason.encode!()
        |> Jason.decode!()

      fields = &Map.take(&1, ~w(execution_id type sequence durable delta))
      assert Enum.map(events, fields) == Enum.map(replayed, fields)

      # The two deltas under the durable event before them, then a durable
      # one after them.
      {before, [first, second, next | _]} = Enum.split_while(events, &(&1["type"] != "emit"))
      %{"durable" => durable, "delta" => nil} = List.last(before)
      assert %{"sequence" => sequence, "data" => %{"text" => "Sun"}} = first
      assert sequence == "#{durable}.1"
      assert %{"sequence" => sequence, "data" => %{"text" => "ny"}} = second
      assert sequence == "#{durable}.2"
      assert %{"delta" => nil} = next
    end

    test "a run of more deltas than its replay keeps, its answer taken before any event, " <>
           "streams every event once, in order, before its result",
         %{source: source} do
      texts = Enum.map(1..60, &Integer.to_string/1)

      {reference, frame} =
        streaming!(source, "stream-many", [
          {:emit, Enum.map(texts, &delta/1)},
          {:output, %{"done" => true}}
        ])

      # Let go once the gate's answer is in its mailbox, behind every event
      # of the run, the endpoint takes the answer before any event.
      endpoint = held!(frame, reference, "stream-many")
      true = :erlang.resume_process(endpoint.pid)
      assert {events, {:ok, %{"done" => true}}} = streamed(Task.await(endpoint, @answer_ms))

      assert [%{"type" => "execution.started", "execution_id" => id} | _] = events
      assert %{"type" => "execution.completed"} = List.last(events)
      assert for(%{"type" => "emit", "data" => %{"text" => text}} <- events, do: text) == texts
      assert Enum.uniq_by(events, & &1["sequence"]) == events

      # The replay alone holds fewer of them.
      replayed = Opus.events_since(Arca.Test.SuiteBoot.instance(), id, {0, 0}, source.athanor_id)
      assert Enum.count(replayed, &(&1.type == "emit")) < length(texts)
    end

    test "a frame whose standing ends while its run's events wait in the endpoint reads those " <>
           "events, then the refusal",
         %{source: source} do
      # Its context stays fresh throughout, so the news alone ends it.
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)

      {reference, frame} =
        streaming!(source, "stream-drain", [
          {:emit, [delta("a"), delta("b")]},
          {:output, %{"done" => true}}
        ])

      # The news comes behind the run's events and the gate's answer.
      endpoint = held!(frame, reference, "stream-drain")
      {:ok, _} = TinctureAuth.suspend_frame(source, frame.id)

      Prima.Test.Wait.wait_until(
        fn -> waiting?(endpoint.pid, &match?(%Cyfr.Bus.FrameCredential{}, &1)) end,
        @answer_ms,
        "the frame credential's news in the endpoint's mailbox"
      )

      true = :erlang.resume_process(endpoint.pid)

      assert {events, {:refused, %{class: "forbidden"}}} =
               streamed(Task.await(endpoint, @answer_ms))

      assert [%{"type" => "execution.started"} | _] = events
      assert %{"type" => "execution.completed"} = List.last(events)

      assert for(%{"type" => "emit", "data" => %{"text" => text}} <- events, do: text) == [
               "a",
               "b"
             ]
    end

    test "two frames' runs at once: each frame's stream carries its own run's events and none " <>
           "of the other's",
         %{source: source} do
      reference = chat_dep!(source)
      dep = "r:local.qualified-dep"
      digest = tincture!(source, "two-dash", %{}, [%{"ref" => dep, "reason" => "chat"}])
      owner_profile!(source, "t:local.two-dash", dep)
      [first, second] = for _ <- 1..2, do: frame!(source, "two-dash", digest, 1)

      # The first run holds while the second runs its whole course.
      :ok =
        Cyfr.Test.ScriptedWorker.script([
          {:hold, self()},
          {:emit, [delta("second")]},
          {:output, %{"run" => "second"}},
          {:emit, [delta("first")]},
          {:output, %{"run" => "first"}}
        ])

      held = Task.async(fn -> invoke!(first, reference) end)
      assert_receive {:scripted_probe, player, first_id}, @answer_ms
      assert {second_events, {:ok, %{"run" => "second"}}} = streamed(invoke!(second, reference))
      send(player, :continue)
      assert {first_events, {:ok, %{"run" => "first"}}} = streamed(Task.await(held, @answer_ms))

      assert [%{"execution_id" => second_id} | _] = second_events
      assert second_id != first_id

      for {events, id, text} <- [
            {first_events, first_id, "first"},
            {second_events, second_id, "second"}
          ] do
        assert Enum.all?(events, &(&1["execution_id"] == id)), text
        assert %{"type" => "execution.completed"} = List.last(events)
        assert for(%{"type" => "emit", "data" => %{"text" => t}} <- events, do: t) == [text]
      end
    end

    test "a frame credential suspended mid-run ends the stream, and the run goes on to its end",
         %{source: source} do
      {reference, frame} =
        streaming!(source, "stream-held", [
          {:emit, [delta("before")]},
          {:hold, self()},
          {:output, %{"done" => true}}
        ])

      endpoint = Task.async(fn -> invoke!(frame, reference) end)
      assert_receive {:scripted_probe, player, execution_id}, @answer_ms

      {:ok, _} = TinctureAuth.suspend_frame(source, frame.id)
      conn = Task.await(endpoint, @answer_ms)
      send(player, :continue)

      # The frame is told why, and nothing of the run after it.
      assert {events, {:refused, %{class: "forbidden"}}} = streamed(conn)
      assert [%{"type" => "execution.started", "execution_id" => ^execution_id} | _] = events
      refute Enum.any?(events, &(&1["type"] == "execution.completed"))

      Prima.Test.Wait.wait_until(
        fn ->
          match?(
            %{status: "completed"},
            Arca.Execution.get_tenant(Sanctum.Context.actor(source), execution_id)
          )
        end,
        @answer_ms,
        "the run completed"
      )
    end

    test "a declared call the gate refuses before admission is answered its refusal at its status, " <>
           "as one object",
         %{source: source} do
      # A version of a reagent the tincture declares by name that is not
      # installed: the gate refuses it before any run is admitted.
      frame = frame!(source, "unrun-dash", declared!(source, "unrun-dash"))

      body =
        TinctureWire.request(:invoke, %{ref: "r:local.echo:2.0.0", function: "api#run", args: %{}})

      conn = data(:invoke, body, bearer: frame.bearer)
      assert {:refused, %{class: class}} = answer(conn, :invoke)
      assert conn.status == Prima.Refusal.http_status(String.to_existing_atom(class))
      assert conn.status >= 400
      assert Enum.any?(decisions("tincture"), &(&1.action == "invoke_protected"))
      assert Arca.Repo.all(Arca.Schemas.Execution) == []
    end

    test "an argument past a stream message's bound and within a request body's runs",
         %{source: source} do
      {reference, frame} = streaming!(source, "stream-large", [{:output, %{"done" => true}}])
      request = String.duplicate("a", TinctureWire.max_message_bytes() * 4)
      args = %{"request" => request}

      assert {_events, {:ok, %{"done" => true}}} = streamed(invoke!(frame, reference, args))
      assert [%{input: %{"args" => ^args}}] = Cyfr.Test.ScriptedWorker.calls()
    end
  end

  # A frame's invoke and its stream connection hold a frame alike: each
  # reads which standing news is about it by the one definition, and keeps
  # no rule of its own.
  test "a frame's invoke and its stream connection read a frame's standing news by one rule" do
    for holder <- [Emissary.Web.FrameSocket, Emissary.Web.TinctureDataController] do
      {:ok, {^holder, [imports: imports, locals: locals]}} =
        :beam_lib.chunks(:code.which(holder), [:imports, :locals])

      assert {Emissary.Web.FrameAdmission, :about?, 2} in imports, inspect(holder)
      refute {:about?, 2} in locals, inspect(holder)
    end

    ctx = %Sanctum.Context{
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: "usr_frame",
      athanor_id: "ath_frame",
      frame: %{id: "frc_frame"}
    }

    news = [
      {%Cyfr.Bus.Session{kind: :revoked, user_id: "usr_frame"}, true},
      {%Cyfr.Bus.Session{kind: :created, user_id: "usr_frame"}, false},
      {%Cyfr.Bus.Session{kind: :revoked, user_id: "usr_other"}, false},
      {%Cyfr.Bus.AthanorArchived{kind: :archived, athanor_id: "ath_frame"}, true},
      {%Cyfr.Bus.AthanorArchived{kind: :archived, athanor_id: "ath_other"}, false},
      {%Cyfr.Bus.CallerInvalidated{kind: :invalidated, session_key: "key"}, true},
      {%Cyfr.Bus.FrameCredential{kind: :suspended, user_id: "usr_frame", id: "frc_frame"}, true},
      {%Cyfr.Bus.FrameCredential{kind: :revoked, user_id: "usr_frame", id: "frc_other"}, false}
    ]

    for {message, about} <- news do
      assert Emissary.Web.FrameAdmission.about?(message, ctx) == about, inspect(message)
    end
  end

  # The run of the invoke of `ref` tells the test before it is admitted,
  # and waits for its word.
  @doc false
  def held_invoke(_event, _measurements, %{tincture_ref: ref}, %{ref: ref} = config) do
    :telemetry.detach(config.handler)
    send(config.test, {:invoke_starting, self()})

    receive do
      :admit -> :ok
    after
      @answer_ms -> :ok
    end
  end

  def held_invoke(_event, _measurements, _meta, _config), do: :ok

  # The endpoint of a frame's invoke of `name`'s tincture, held from its
  # run's start until the gate's answer is in its mailbox, behind every
  # event of the run: the run waits at its start for the endpoint to be
  # held. The test lets it go.
  defp held!(frame, reference, name) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :opus, :tincture, :invoke, :start],
        &__MODULE__.held_invoke/4,
        %{ref: Prima.EntryRef.build("t", "local", name), test: self(), handler: handler}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    endpoint = Task.async(fn -> invoke!(frame, reference) end)
    assert_receive {:invoke_starting, run}, @answer_ms
    true = :erlang.suspend_process(endpoint.pid)
    send(run, :admit)

    Prima.Test.Wait.wait_until(
      fn -> waiting?(endpoint.pid, &match?({ref, {:ok, _result}} when is_reference(ref), &1)) end,
      @answer_ms,
      "the gate's answer in the endpoint's mailbox"
    )

    endpoint
  end

  # Whether a message `pid` has not yet read matches.
  defp waiting?(pid, matches?) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, matches?)
  end

  describe "a public tincture's page" do
    setup %{source: source} do
      declared!(source, "pub-data")

      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof_pub_data_#{System.unique_integer([:positive])}",
          athanor_id: source.athanor_id,
          source_ref: "t:local.pub-data",
          kind: "public",
          label: "public",
          status: "active"
        })

      declared!(source, "priv-data")
      {:ok, address: address(source)}
    end

    test "invokes under its public profile, named by its address, with no bearer",
         %{address: address} do
      body =
        TinctureWire.request(:invoke, %{
          ref: "r:local.echo:1.0.0",
          function: "api#run",
          args: %{},
          public: public(address, "pub-data")
        })

      conn = data(:invoke, body)
      refute conn.status in [400, 401, 404]

      assert [row] = mcp_rows("tincture")
      assert row.action == "invoke_public"

      assert %{"athanor" => ^address, "tincture_name" => "pub-data"} =
               Jason.decode!(row.input)
    end

    test "a private tincture named as public is not found, whoever asks", %{address: address} do
      body =
        TinctureWire.request(:action, %{
          operation: "system.status",
          args: %{},
          public: public(address, "priv-data")
        })

      conn = data(:action, body)
      assert conn.status == 404
      assert %{class: "not_found"} = refused(conn, :action)
    end

    test "a request with a bearer and a public tincture is refused unread",
         %{source: source, address: address} do
      frame = frame!(source, "pub-data", digest_of("pub-data"))

      body =
        TinctureWire.request(:action, %{
          operation: "system.status",
          args: %{},
          public: public(address, "pub-data")
        })

      conn = data(:action, body, bearer: frame.bearer)
      assert conn.status == 400
      assert %{class: "invalid_argument"} = refused(conn, :action)
    end

    # Every kind is admitted through the same caller.
    for kind <- [:invoke, :action] do
      test "a registry that cannot answer for it is refused unavailable at admission: #{kind}",
           %{address: address} do
        # The athanor and the public profile resolve; the version cannot.
        Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")

        conn = data(unquote(kind), public_request(unquote(kind), address, "pub-data"))
        assert conn.status == 503
        assert %{class: "unavailable", stage: "admission"} = refused(conn, unquote(kind))
      end

      for name <- ["pub-data", "priv-data", "no-such-data"] do
        test "a profile store that cannot answer is unavailable, never not found: " <>
               "#{kind} #{name}",
             %{address: address} do
          Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")

          conn = data(unquote(kind), public_request(unquote(kind), address, unquote(name)))
          assert conn.status == 503
          assert %{class: "unavailable", stage: "admission"} = refused(conn, unquote(kind))
        end
      end
    end
  end

  # The public tincture `name` at the athanor `address`.
  defp public(address, name), do: %{athanor: address, publisher: "local", name: name}

  # A request of `kind` naming the public tincture `name` at `address`.
  defp public_request(:invoke, address, name),
    do:
      TinctureWire.request(:invoke, %{
        ref: "r:local.echo:1.0.0",
        function: "api#run",
        args: %{},
        public: public(address, name)
      })

  defp public_request(:action, address, name),
    do:
      TinctureWire.request(:action, %{
        operation: "system.status",
        args: %{},
        public: public(address, name)
      })

  # ---------------------------------------------------------------------------
  # Limits
  # ---------------------------------------------------------------------------

  describe "the per-frame invocation rate" do
    setup do
      Cyfr.Test.Settings.put("frame_invocation_max", 2)
      Cyfr.Test.Settings.put("frame_invocation_window_ms", 60_000)
      :ok
    end

    test "is charged per request, refused over its bound with a typed refusal, one frame at a time",
         %{source: source} do
      digest = declared!(source, "rate-dash")
      frame = frame!(source, "rate-dash", digest)
      other = frame!(source, "rate-dash", digest)

      # An undeclared attempt is charged too.
      assert action(frame.bearer, "execution.list").status == 403
      assert action(frame.bearer, "system.status").status == 200

      over = action(frame.bearer, "system.status")
      assert over.status == 429
      assert %{class: "rate_limited", stage: "admission"} = refused(over, :action)
      assert [_seconds] = get_resp_header(over, "retry-after")

      assert action(other.bearer, "system.status").status == 200
    end
  end

  describe "the transport back-stop" do
    # The shipped ceiling of the data routes, per address in a minute
    # (`Cyfr.RuntimeConfig.tincture_default_invoke_max/0`, 120), under the
    # per-frame limits. The suite lifts it (`:tincture_rate_limit_max` in
    # config/test.exs); this test removes that.
    setup do
      Prima.Test.Env.delete_app_env(:cyfr, :tincture_rate_limit_max)
      :ok
    end

    test "refuses the request past the shipped 120 a minute from one address, 429 in the wire's shape" do
      ip = {198, 51, 100, 120}
      body = TinctureWire.request(:action, %{operation: "system.status", args: %{}})

      for _ <- 1..120 do
        assert data(:action, body, ip: ip).status == 401
      end

      over = data(:action, body, ip: ip)
      assert over.status == 429
      assert %{class: "rate_limited"} = refused(over, :action)
      assert [_seconds] = get_resp_header(over, "retry-after")

      # Another address has its own budget.
      assert data(:action, body, ip: {198, 51, 100, 121}).status == 401
    end
  end

  # ---------------------------------------------------------------------------
  # A frame that connects beyond its endpoint
  # ---------------------------------------------------------------------------

  describe "a frame that connects beyond its endpoint" do
    # Under the grant the person gives by default, whose ingress edge holds
    # nothing. The action is the probe's.
    test "reads an action and invokes a reagent under the grant it opened with",
         %{source: source} do
      Sanctum.Catalog.with_providers([ReadProbe], fn ->
        Process.register(self(), :tincture_read_probe)
        name = "beyond-dash"

        digest =
          tincture!(
            source,
            name,
            %{"connect" => ["api.beyond.example"], "actions" => ["read_probe.read"]},
            [%{"ref" => "r:local.echo", "reason" => "echo"}]
          )

        frame = frame!(source, name, digest)
        conn = action(frame.bearer, "read_probe.read")

        assert conn.status == 200
        assert {:ok, _answer} = answer(conn, :action)
        assert_receive :read_probe_read, @answer_ms

        body =
          TinctureWire.request(:invoke, %{
            ref: "r:local.echo:1.0.0",
            function: "api#run",
            args: %{"x" => 1}
          })

        data(:invoke, body, bearer: frame.bearer)

        # The route admitted it: its one row is the gate's tincture
        # operation, called with the frame's input.
        assert [row] = mcp_rows("tincture")
        assert row.action == "invoke_protected"

        assert %{
                 "publisher" => "local",
                 "tincture_name" => "beyond-dash",
                 "reference" => "r:local.echo:1.0.0",
                 "function" => "api#run",
                 "args" => %{"x" => 1}
               } = Jason.decode!(row.input)
      end)
    end

    # A public page roots at its public profile, whose head here grants
    # its ingress nothing: nothing of where the page's material goes is
    # read before the invoke is handed to the gate.
    test "a public page's invoke runs on its public profile's grant", %{source: source} do
      name = "beyond-pub"
      node = "t:local.#{name}"

      tincture!(source, name, %{"connect" => ["api.beyond.example"]}, [
        %{"ref" => "r:local.echo", "reason" => "echo"}
      ])

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          source,
          %{
            id: "prof_beyond_pub_public",
            kind: :public,
            source_ref: node,
            label: "public",
            status: :active
          },
          %{
            id: "cons_beyond_pub_public",
            revision: 1,
            scope: :versionless,
            pinned_version: "",
            invoke_mode: :edge_only,
            shape_digest: :live,
            commit_digest: "sha256:commit",
            resolved_policy: Sanctum.Test.ConsentFixtures.empty_policy(node),
            activation: %{node => "sha256:act"}
          }
        )

      address = address(source)

      body =
        TinctureWire.request(:invoke, %{
          ref: "r:local.echo:1.0.0",
          function: "api#run",
          args: %{"x" => 1},
          public: public(address, name)
        })

      data(:invoke, body)

      assert [row] = mcp_rows("tincture")
      assert row.action == "invoke_public"

      assert %{
               "athanor" => ^address,
               "tincture_name" => "beyond-pub",
               "reference" => "r:local.echo:1.0.0",
               "function" => "api#run",
               "args" => %{"x" => 1}
             } = Jason.decode!(row.input)
    end
  end

  # ---------------------------------------------------------------------------
  # A canvas
  # ---------------------------------------------------------------------------

  # The hidden trial the shell opens a canvas version in: its credential,
  # row id and frame id.
  defp validation!(source, name, digest) do
    reference = %{publisher: "local", name: name, version: @version}
    frame = frame_id()
    revision = standing_revision!(source, name)

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_validation_credential(source, reference, digest, revision, frame)

    %{bearer: bearer, id: id, frame_id: frame}
  end

  # Every stream decision the gate recorded: an open admitted or refused.
  defp stream_decisions,
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: like(d.tool, "stream:%")))

  describe "a canvas" do
    setup %{source: source} do
      digest = canvas!(source, "home-canvas", %{"data" => ["mcp_servers.changes"]})
      {:ok, digest: digest, mine: frame!(source, "home-canvas", digest)}
    end

    test "the shared routes refuse a canvas credential", %{
      source: source,
      digest: digest,
      mine: mine
    } do
      Cyfr.Test.Settings.put("frame_invocation_max", 1)
      Cyfr.Test.Settings.put("frame_invocation_window_ms", 60_000)
      trial = validation!(source, "home-canvas", digest)

      requests = [
        invoke:
          TinctureWire.request(:invoke, %{
            ref: "r:local.echo:1.0.0",
            function: "api#run",
            args: %{}
          }),
        action: TinctureWire.request(:action, %{operation: "system.status", args: %{}})
      ]

      for frame <- [mine, trial], {kind, body} <- requests do
        conn = data(kind, body, bearer: frame.bearer)
        assert conn.status == 403
        assert %{class: "forbidden", stage: "admission", message: message} = refused(conn, kind)
        assert message =~ "(canvas_path_required)"
      end

      # Nothing ran and nothing opened: every decision is this route's
      # refusal, recorded as the frame's person's.
      assert [_, _, _, _] = refusals = decisions("tincture")
      assert Enum.all?(refusals, &(&1.admission == "refused" and &1.user_id == source.user_id))
      assert decisions("system") == []
      assert stream_decisions() == []

      # The refusals came before the charge: the open's one request in the
      # window is spent binding its own stream connection, and a second
      # connection is over it.
      for {expected, socket} <- [
            forbidden: Socket.connect({:canvas, mine.frame_id}),
            rate_limited: Socket.connect({:canvas, mine.frame_id})
          ] do
        Socket.subscribe(socket, 1, mine.bearer, "executions.deltas", "exec_1")

        assert_receive {:socket, ^socket, %{"sub" => 1, "type" => "ended", "error" => error}},
                       @answer_ms

        assert error["class"] == Atom.to_string(expected)
      end
    end

    test "a canvas path has no invoke or action route", %{mine: mine} do
      requests = [
        {"invoke",
         TinctureWire.request(:invoke, %{
           ref: "r:local.echo:1.0.0",
           function: "api#run",
           args: %{}
         })},
        {"action", TinctureWire.request(:action, %{operation: "system.status", args: %{}})}
      ]

      for {route, body} <- requests do
        path = Prima.TinctureWire.data_path(mine.frame_id) <> route
        conn = data(:action, body, bearer: mine.bearer, path: path)
        assert conn.status == 404, path
        refute Map.has_key?(conn.private, :phoenix_action)
      end

      # The router answered: no route reached a controller, and nothing was
      # decided or run.
      assert decisions("tincture") == []
      assert decisions("system") == []
      assert mcp_rows("tincture") == []
    end
  end
end
