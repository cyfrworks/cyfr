# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TinctureAuthTest do
  # async: false — API-key validation hits the shared Arca.Repo sandbox.
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.Context
  alias Sanctum.TinctureAuth

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # ---- the frame protocol's two credentials ----------------------------------

  @person "github|https://github.com|frame-person"
  @digest "sha256:" <> String.duplicate("c", 64)
  @tincture %{publisher: "acme", name: "dash", version: "1.0.0"}
  @other_digest "sha256:" <> String.duplicate("d", 64)

  # The two settings the credentials read, installed beside whatever the
  # run installed and restored after: another test reads the rest.
  defp settings!(window, deadline) do
    previous = Arca.PlatformSettings.installed()

    on_exit(fn ->
      if previous,
        do: Arca.PlatformSettings.install_defaults!(previous),
        else: Arca.PlatformSettings.uninstall()
    end)

    Arca.PlatformSettings.install_defaults!(
      Map.merge(previous || %{}, %{
        "asset_credential_window_s" => %{default: window, stale: :serve},
        "frame_credential_deadline_s" => %{default: deadline, stale: :serve}
      })
    )
  end

  defp frame_person! do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: @person,
        provider: "github",
        email: "frame-person@example.com",
        verified: true
      })

    user
  end

  # A session of `user`, focused on their own athanor.
  defp session_ctx!(user) do
    athanor_id = Sanctum.Test.People.athanor!(user).id

    ctx =
      Context.build(
        instance: instance(),
        user_id: user.id,
        provider: "github",
        athanor_id: athanor_id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(ctx)

    {:ok, established} =
      Sanctum.Caller.establish(instance(), session.token,
        focus: athanor_id,
        entry: :loopback,
        via: :screen
      )

    {session, %{established | client_ip: "127.0.0.1"}}
  end

  defp expire_session_in!(session, seconds) do
    hash = Sanctum.Session.token_hash(session.token)
    at = DateTime.add(DateTime.utc_now(), seconds, :second)

    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
        set: [expires_at: at]
      )

    Sanctum.Caller.invalidate_hash(instance(), hash)
    at
  end

  defp end_session!(session) do
    hash = Sanctum.Session.token_hash(session.token)
    Arca.Repo.delete_all(Ecto.Query.from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))
    Sanctum.Caller.invalidate_hash(instance(), hash)
  end

  describe "the asset credential" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 3_600)
      user = frame_person!()
      {session, ctx} = session_ctx!(user)
      {:ok, user: user, session: session, source: ctx}
    end

    test "is URL-safe, opens its version for its person, and has at most the window left", %{
      source: ctx
    } do
      assert {:ok, %{credential: credential, expires_at: expires_at}} =
               TinctureAuth.mint_asset_credential(ctx, @digest)

      assert Prima.TinctureUrl.credential?(credential)
      assert Prima.TinctureUrl.asset_path(credential, ["index.html"]) =~ "/_s/"
      refute credential =~ ctx.user_id

      assert {:ok, opened} =
               TinctureAuth.verify_asset_credential(instance(), credential,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      assert opened.user_id == ctx.user_id
      assert opened.athanor_id == ctx.athanor_id
      assert opened.version_digest == @digest
      assert opened.expires_at == expires_at
      assert opened.remaining_s > 1_800 and opened.remaining_s <= 3_600
    end

    test "is stable for one person, version and source within its window, and differs otherwise",
         %{source: ctx, user: user} do
      {:ok, %{credential: one}} = TinctureAuth.mint_asset_credential(ctx, @digest)
      {:ok, %{credential: again}} = TinctureAuth.mint_asset_credential(ctx, @digest)
      assert one == again

      {:ok, %{credential: other_version}} = TinctureAuth.mint_asset_credential(ctx, @other_digest)
      refute other_version == one

      {_session, other_source} = session_ctx!(user)
      {:ok, %{credential: other}} = TinctureAuth.mint_asset_credential(other_source, @digest)
      refute other == one
    end

    test "a window set to zero is refused", %{source: ctx} do
      settings!(0, 3_600)
      assert {:error, :invalid_window} = TinctureAuth.mint_asset_credential(ctx, @digest)
    end

    test "the window is the setting's: a shorter one set is a shorter lifetime", %{source: ctx} do
      settings!(60, 3_600)
      before = System.system_time(:second)

      {:ok, %{credential: short, expires_at: expiry}} =
        TinctureAuth.mint_asset_credential(ctx, @digest)

      after_mint = System.system_time(:second)

      assert DateTime.to_unix(expiry) > before + 30
      assert DateTime.to_unix(expiry) <= after_mint + 60

      before_verify = System.system_time(:second)

      {:ok, %{remaining_s: left}} =
        TinctureAuth.verify_asset_credential(instance(), short, entry: :loopback)

      after_verify = System.system_time(:second)
      assert left >= DateTime.to_unix(expiry) - after_verify
      assert left <= DateTime.to_unix(expiry) - before_verify
    end

    test "never outlives its source's remaining life", %{source: ctx, session: session} do
      ends = expire_session_in!(session, 100)

      {:ok, %{credential: credential, expires_at: expires_at}} =
        TinctureAuth.mint_asset_credential(ctx, @digest)

      refute DateTime.compare(expires_at, ends) == :gt

      {:ok, %{remaining_s: left}} =
        TinctureAuth.verify_asset_credential(instance(), credential, entry: :loopback)

      assert left <= 100
    end

    test "a retired source, or a standing transition, refuses every later fetch", %{
      source: ctx,
      session: session,
      user: user
    } do
      {:ok, %{credential: credential}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      assert {:ok, _} =
               TinctureAuth.verify_asset_credential(instance(), credential, entry: :loopback)

      end_session!(session)

      assert {:error, :not_standing} =
               TinctureAuth.verify_asset_credential(instance(), credential, entry: :loopback)

      {_session, fresh} = session_ctx!(user)
      {:ok, %{credential: second}} = TinctureAuth.mint_asset_credential(fresh, @digest)
      {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), user)

      assert {:error, _retired} =
               TinctureAuth.verify_asset_credential(instance(), second, entry: :loopback)
    end

    test "anything else is not an asset credential", %{source: ctx} do
      {:ok, %{credential: credential}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_asset_credential(instance(), credential <> "x",
                 entry: :loopback
               )

      {:ok, %{credential: bearer}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, "frm_asset_not")

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_asset_credential(instance(), bearer, entry: :loopback)

      assert {:error, :invalid_version} = TinctureAuth.mint_asset_credential(ctx, "sha256:nope")
    end
  end

  describe "the playground credential" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 3_600)
      user = frame_person!()
      {session, ctx} = session_ctx!(user)
      {:ok, user: user, session: session, source: ctx, thread: Prima.UUID7.generate_id("thread")}
    end

    test "opens its person's athanor and thread, and has at most the window left", %{
      source: ctx,
      thread: thread
    } do
      assert {:ok, %{credential: credential, expires_at: expires_at}} =
               TinctureAuth.mint_playground_credential(ctx, thread)

      assert Prima.TinctureUrl.credential?(credential)
      assert Prima.TinctureUrl.playground_path(credential) == "/_p/v1/" <> credential
      refute credential =~ ctx.user_id

      assert {:ok, opened} =
               TinctureAuth.verify_playground_credential(instance(), credential,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      assert opened.user_id == ctx.user_id
      assert opened.athanor_id == ctx.athanor_id
      assert opened.thread == thread
      assert opened.expires_at == expires_at
      assert opened.remaining_s > 1_800 and opened.remaining_s <= 3_600
      refute Map.has_key?(opened, :version_digest)

      # The daily thread's playground is `daily`.
      {:ok, %{credential: daily}} = TinctureAuth.mint_playground_credential(ctx, "daily")

      assert {:ok, %{thread: "daily"}} =
               TinctureAuth.verify_playground_credential(instance(), daily, entry: :loopback)
    end

    test "names one thread: another thread's is another credential, and a thread outside the grammar none",
         %{source: ctx, thread: thread} do
      {:ok, %{credential: one}} = TinctureAuth.mint_playground_credential(ctx, thread)
      {:ok, %{credential: again}} = TinctureAuth.mint_playground_credential(ctx, thread)
      assert one == again

      {:ok, %{credential: other}} =
        TinctureAuth.mint_playground_credential(ctx, Prima.UUID7.generate_id("thread"))

      refute other == one

      for bad <- [
            "",
            "../daily",
            "thread_x",
            "daily/..",
            "thread_" <> String.duplicate("a", 36),
            nil
          ] do
        assert {:error, :invalid_thread} = TinctureAuth.mint_playground_credential(ctx, bad)
        refute Prima.TinctureUrl.playground_thread?(bad)
      end

      assert Prima.TinctureUrl.playground_file(thread) ==
               ["data", "playground", thread, "index.html"]

      assert_raise ArgumentError, fn -> Prima.TinctureUrl.playground_file("../daily") end
    end

    test "is no asset or frame credential, and neither of those is one", %{
      source: ctx,
      thread: thread
    } do
      {:ok, %{credential: playground}} = TinctureAuth.mint_playground_credential(ctx, thread)
      {:ok, %{credential: asset}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      {:ok, %{credential: bearer}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, "frm_playground_not")

      for other <- [asset, bearer, playground <> "x"] do
        assert {:error, :invalid_credential} =
                 TinctureAuth.verify_playground_credential(instance(), other, entry: :loopback)
      end

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_asset_credential(instance(), playground, entry: :loopback)
    end

    test "a retired source, or a standing transition, refuses every later fetch", %{
      source: ctx,
      session: session,
      user: user,
      thread: thread
    } do
      {:ok, %{credential: credential}} = TinctureAuth.mint_playground_credential(ctx, thread)

      assert {:ok, _} =
               TinctureAuth.verify_playground_credential(instance(), credential, entry: :loopback)

      end_session!(session)

      assert {:error, :not_standing} =
               TinctureAuth.verify_playground_credential(instance(), credential, entry: :loopback)

      {_session, fresh} = session_ctx!(user)
      {:ok, %{credential: second}} = TinctureAuth.mint_playground_credential(fresh, thread)
      {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), user)

      assert {:error, _retired} =
               TinctureAuth.verify_playground_credential(instance(), second, entry: :loopback)
    end
  end

  describe "a credential minted under a session at one address" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 900)

      Sanctum.TestContext.change_values!(
        &put_in(&1.addresses.browser, {:domain, "https://cyfr.example"})
      )

      {_session, ctx} = session_ctx!(frame_person!())
      {:ok, source: ctx}
    end

    test "opens nothing at the other, the asset credential and the frame credential alike", %{
      source: ctx
    } do
      {:ok, %{credential: asset}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      {:ok, %{credential: bearer}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, "frm_other_address")

      for entry <- [:proxy, nil] do
        assert {:error, :not_standing} =
                 TinctureAuth.verify_asset_credential(instance(), asset,
                   client_ip: "127.0.0.1",
                   entry: entry
                 )

        assert {:error, :not_standing} =
                 TinctureAuth.verify_frame_credential(instance(), bearer,
                   client_ip: "127.0.0.1",
                   entry: entry
                 )
      end

      assert {:ok, _} =
               TinctureAuth.verify_asset_credential(instance(), asset,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      # The frame's context carries the entry it was established at, which
      # a confirmation it asks records.
      assert {:ok, %Context{entry: :loopback}} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 client_ip: "127.0.0.1",
                 entry: :loopback,
                 via: :frame
               )

      assert {:error, _refused} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 client_ip: "127.0.0.1",
                 entry: :proxy,
                 via: :frame
               )
    end
  end

  describe "the frame credential" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 900)
      user = frame_person!()
      {session, ctx} = session_ctx!(user)
      {:ok, user: user, session: session, source: ctx}
    end

    defp frame_id, do: "frm_#{System.unique_integer([:positive])}_open"

    test "binds the person, the version and the frame, under its own deadline",
         %{source: ctx} do
      frame = frame_id()
      athanor_id = ctx.athanor_id

      assert {:ok, %{credential: bearer, id: id, deadline: deadline}} =
               TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame)

      refute bearer =~ ctx.user_id
      assert DateTime.diff(deadline, DateTime.utc_now()) in 890..900

      assert {:ok, authority} =
               TinctureAuth.verify_frame_credential(instance(), bearer,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      assert %{
               id: ^id,
               frame_id: ^frame,
               athanor_id: ^athanor_id,
               reference: @tincture,
               version_digest: @digest,
               mode: :live,
               deadline: ^deadline
             } = authority

      assert %{purpose: "live"} = Arca.Repo.get(Arca.Schemas.FrameCredential, id)

      assert authority.user_id == ctx.user_id
      assert authority.credential_binding.source_kind == :session
    end

    test "a credential minted with a thread verifies as that thread after a renewal, and after a suspension and a resume",
         %{source: ctx} do
      thread = "thread_#{System.unique_integer([:positive])}"

      {:ok, %{credential: minted, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id(), thread)

      {:ok, %{credential: unbound}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      assert {:ok, %{thread: ^thread}} = verified(minted)
      assert {:ok, %{thread: nil}} = verified(unbound)

      {:ok, %{credential: renewed, id: ^id}} = TinctureAuth.renew_frame(ctx, id)
      assert {:ok, %{thread: ^thread}} = verified(renewed)

      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)
      {:ok, %{credential: resumed, id: ^id}} = TinctureAuth.resume_frame(ctx, id)
      assert {:ok, %{thread: ^thread}} = verified(resumed)

      # The context the bearer establishes carries the row's thread and
      # the frame's tincture; one of no thread is unbound.
      assert {:ok, %{frame_thread: ^thread, frame_ref: @tincture}} = established(resumed)
      assert {:ok, %{frame_thread: :unbound, frame_ref: @tincture}} = established(unbound)
      assert {ctx.frame_thread, ctx.frame_ref} == {nil, nil}
    end

    # A visit's frame: the share's id in the thread's argument names the
    # share on the row and on both credentials, never a thread, and every
    # read of the credential answers it, so the row, not an argument, makes
    # a call a visit.
    test "a share's id names the share on a visit's frame and asset credentials, never a thread",
         %{source: ctx} do
      share = visit_share!()

      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id(), share.id)

      share_id = share.id
      assert %{share_id: ^share_id, thread: nil} = Arca.Repo.get(Arca.Schemas.FrameCredential, id)
      assert {:ok, %{share: ^share_id, thread: nil}} = verified(bearer)

      assert TinctureAuth.frame_binding(ctx, id) ==
               {:ok,
                %{thread: nil, share: share_id, reference: @tincture, version_digest: @digest}}

      assert {:ok, %{frame: %{share_id: ^share_id}, frame_thread: :unbound}} = established(bearer)

      {:ok, %{credential: renewed, id: ^id}} = TinctureAuth.renew_frame(ctx, id)
      assert {:ok, %{share: ^share_id}} = verified(renewed)
      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)
      {:ok, %{credential: resumed, id: ^id}} = TinctureAuth.resume_frame(ctx, id)
      assert {:ok, %{frame: %{share_id: ^share_id}}} = established(resumed)

      # A frame of no share carries no share, on the row and the context.
      {:ok, %{credential: own, id: own_id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      assert %{share_id: nil} = Arca.Repo.get(Arca.Schemas.FrameCredential, own_id)
      assert {:ok, %{frame: own_frame}} = established(own)
      refute Map.has_key?(own_frame, :share_id)

      {:ok, %{credential: asset}} = TinctureAuth.mint_asset_credential(ctx, @digest, share.id)

      assert {:ok, %{share: ^share_id, thread: nil, version_digest: @digest}} =
               TinctureAuth.verify_asset_credential(instance(), asset,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      {:ok, %{credential: plain}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      assert {:ok, %{share: nil, thread: nil}} =
               TinctureAuth.verify_asset_credential(instance(), plain,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      assert {:error, :invalid_thread} =
               TinctureAuth.mint_asset_credential(ctx, @digest, "shr_")
    end

    test "a visit's frame is minted only while its share admits the person", %{source: ctx} do
      share = visit_share!()

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(s in Arca.Schemas.Share, where: s.id == ^share.id),
          set: [status: "revoked"]
        )

      assert {:error, :not_found} =
               TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id(), share.id)

      assert Arca.Repo.aggregate(
               Ecto.Query.from(f in Arca.Schemas.FrameCredential, where: f.share_id == ^share.id),
               :count
             ) == 0
    end

    # A share to everyone of the tincture `@tincture`, of another person's
    # own athanor, as the store holds one.
    defp visit_share! do
      {:ok, owner} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|share-owner-#{System.unique_integer([:positive])}",
          provider: "github",
          email: "share-owner-#{System.unique_integer([:positive])}@example.com",
          verified: true
        })

      athanor = Sanctum.Test.People.athanor!(owner)

      %{
        id: Prima.UUID7.generate_id("shr"),
        athanor_id: athanor.id,
        publisher: @tincture.publisher,
        name: @tincture.name,
        audience: "everyone",
        created_by: owner.id
      }
      |> Arca.Schemas.Share.changeset()
      |> Arca.Repo.insert!()
    end

    defp verified(bearer),
      do: TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)

    defp established(bearer),
      do:
        Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
          entry: :loopback,
          via: :frame
        )

    test "without a frame id, a tincture version or a deadline, nothing is minted", %{source: ctx} do
      for missing <- [nil, "", "short", "has space in it"] do
        assert {:error, :missing_frame_id} =
                 TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, missing)
      end

      for reference <- [nil, %{@tincture | version: nil}, %{@tincture | version: "latest"}] do
        assert {:error, :invalid_reference} =
                 TinctureAuth.mint_frame_credential(ctx, reference, @digest, frame_id())
      end

      settings!(3_600, 0)

      assert {:error, :missing_deadline} =
               TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      assert Arca.Repo.aggregate(Arca.Schemas.FrameCredential, :count) == 0
    end

    test "is suspended, resumed and revoked through Sanctum, and each is its standing", %{
      source: ctx
    } do
      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      assert {:ok, %{state: "suspended"}} = TinctureAuth.suspend_frame(ctx, id)

      assert {:error, :suspended} =
               TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)

      assert {:ok, %{credential: resumed, id: ^id}} = TinctureAuth.resume_frame(ctx, id)
      assert %{state: "active"} = Arca.Repo.get(Arca.Schemas.FrameCredential, id)

      assert {:ok, _} =
               TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)

      assert {:ok, _} =
               TinctureAuth.verify_frame_credential(instance(), resumed, entry: :loopback)

      assert {:ok, %{state: "revoked"}} = TinctureAuth.revoke_frame(ctx, id)

      assert {:error, :revoked} =
               TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)

      assert {:error, :revoked} = TinctureAuth.resume_frame(ctx, id)
    end

    for {change, act} <- [suspended: :suspend_frame, revoked: :revoke_frame] do
      @tag change: change, act: act
      test "#{act} announces the standing change once it is stored, naming the credential and never its bearer",
           %{source: ctx, change: change, act: act} do
        {:ok, %{credential: bearer, id: id}} =
          TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

        handler = "frame-credential-#{change}-#{System.unique_integer([:positive])}"
        test_pid = self()

        :ok =
          :telemetry.attach(
            handler,
            [:cyfr, :sanctum, :frame_credential, :changed],
            fn _event, measurements, metadata, _config ->
              send(test_pid, {:frame_credential_changed, measurements, metadata})
            end,
            nil
          )

        on_exit(fn -> :telemetry.detach(handler) end)

        assert {:ok, %{id: ^id}} = apply(TinctureAuth, act, [ctx, id])
        assert %{state: stored} = Arca.Repo.get(Arca.Schemas.FrameCredential, id)
        assert stored == Atom.to_string(change)

        assert_receive {:frame_credential_changed, %{count: 1}, metadata}

        assert metadata == %{
                 instance: ctx.instance,
                 user_id: ctx.user_id,
                 credential_id: id,
                 change: change
               }

        refute inspect(metadata) =~ bearer
      end
    end

    test "another person's frame reads as absent", %{source: ctx} do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, other} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|frame-other",
          provider: "github",
          email: "frame-other@example.com",
          verified: true
        })

      {_session, theirs} = session_ctx!(other)

      assert {:error, :not_found} = TinctureAuth.suspend_frame(theirs, id)
      assert {:error, :not_found} = TinctureAuth.revoke_frame(theirs, id)
    end

    test "its deadline never outlives its source, and past it the bearer opens nothing", %{
      source: ctx,
      session: session
    } do
      ends = expire_session_in!(session, 100)

      {:ok, %{credential: bearer, id: id, deadline: deadline}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      refute DateTime.compare(deadline, ends) == :gt

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(f in Arca.Schemas.FrameCredential, where: f.id == ^id),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      assert {:error, :expired_credential} =
               TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)
    end

    test "a retired source and a standing transition each refuse it", %{
      source: ctx,
      session: session,
      user: user
    } do
      {:ok, %{credential: first}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      end_session!(session)

      assert {:error, :not_standing} =
               TinctureAuth.verify_frame_credential(instance(), first, entry: :loopback)

      {_session, fresh} = session_ctx!(user)

      {:ok, %{credential: second, id: id}} =
        TinctureAuth.mint_frame_credential(fresh, @tincture, @digest, frame_id())

      {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), user)

      assert {:error, :revoked} =
               TinctureAuth.verify_frame_credential(instance(), second, entry: :loopback)

      assert %{state: "revoked"} = Arca.Repo.get(Arca.Schemas.FrameCredential, id)
    end

    test "a retired source gives no binding, as it opens nothing", %{
      source: ctx,
      session: session
    } do
      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      # The row's thread, reference, and the release digest it was minted
      # under, which a canvas's send is held to.
      assert TinctureAuth.frame_binding(ctx, id) ==
               {:ok, %{thread: nil, share: nil, reference: @tincture, version_digest: @digest}}

      end_session!(session)

      assert {:error, :not_standing} =
               TinctureAuth.verify_frame_credential(instance(), bearer, entry: :loopback)

      assert {:error, :not_standing} = TinctureAuth.frame_binding(ctx, id)
    end

    test "a row minted under another source of the same person gives no binding", %{
      source: ctx,
      user: user
    } do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {_session, other} = session_ctx!(user)

      assert {:error, :not_found} = TinctureAuth.frame_binding(other, id)
      assert {:ok, %{reference: @tincture}} = TinctureAuth.frame_binding(ctx, id)
    end

    test "establishes a context bound to the frame, refused once the frame stops standing", %{
      source: ctx
    } do
      frame = frame_id()

      {:ok, %{credential: bearer, id: id, deadline: deadline}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame)

      assert {:ok, framed} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 client_ip: "127.0.0.1",
                 entry: :loopback,
                 via: :frame
               )

      assert framed.frame == %{
               id: id,
               frame_id: frame,
               reference: @tincture,
               version_digest: @digest,
               mode: :live
             }

      assert {framed.user_id, framed.athanor_id} == {ctx.user_id, ctx.athanor_id}
      assert framed.auth_method == :tincture
      assert framed.authenticated
      assert framed.credential_deadline == deadline
      assert %DateTime{} = framed.validated_at
      # No other clause stamps a frame.
      assert ctx.frame == nil

      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)

      assert {:error, :suspended} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 entry: :loopback,
                 via: :frame
               )

      {:ok, _} = TinctureAuth.resume_frame(ctx, id)

      assert {:ok, _} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 entry: :loopback,
                 via: :frame
               )

      {:ok, _} = TinctureAuth.revoke_frame(ctx, id)

      assert {:error, :revoked} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer},
                 entry: :loopback,
                 via: :frame
               )

      assert {:error, :invalid_credential} =
               Sanctum.Caller.establish(instance(), {:frame_credential, bearer <> "x"},
                 entry: :loopback,
                 via: :frame
               )
    end

    test "a renew rotates the bearer, and the one it replaced ends at its own deadline", %{
      source: ctx
    } do
      settings!(3_600, 2)

      {:ok, %{credential: old, id: id, deadline: old_deadline}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      settings!(3_600, 900)

      assert {:ok, %{credential: new, id: ^id, deadline: deadline}} =
               TinctureAuth.renew_frame(ctx, id)

      refute new == old
      assert DateTime.compare(deadline, old_deadline) == :gt
      assert DateTime.diff(deadline, DateTime.utc_now()) in 890..900
      assert %{state: "active", deadline: ^deadline} = frame_row(id)

      # A stream opened with the old bearer is held to the old deadline.
      assert {:ok, %{credential_deadline: ^old_deadline}} =
               Sanctum.Caller.establish(instance(), {:frame_credential, old},
                 client_ip: "127.0.0.1",
                 entry: :loopback,
                 via: :frame
               )

      assert {:ok, %{credential_deadline: ^deadline}} =
               Sanctum.Caller.establish(instance(), {:frame_credential, new},
                 client_ip: "127.0.0.1",
                 entry: :loopback,
                 via: :frame
               )

      # Past the old bearer's own deadline it is refused, while the row and
      # the new bearer stand.
      Prima.Test.Wait.wait_until(
        fn ->
          TinctureAuth.verify_frame_credential(instance(), old, entry: :loopback) ==
            {:error, :expired_credential} and
            match?(
              {:ok, %{id: ^id}},
              TinctureAuth.verify_frame_credential(instance(), new, entry: :loopback)
            ) and
            DateTime.compare(frame_row(id).deadline, DateTime.utc_now()) == :gt
        end,
        5_000,
        "the old bearer refused at its own deadline while the row stands"
      )
    end

    test "a renewed bearer binds the row's own version digest", %{
      source: ctx
    } do
      frame = frame_id()

      {:ok, %{id: id}} = TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame)
      {:ok, %{credential: renewed}} = TinctureAuth.renew_frame(ctx, id)

      assert {:ok,
              %{
                id: ^id,
                frame_id: ^frame,
                reference: @tincture,
                version_digest: @digest,
                mode: :live
              }} = TinctureAuth.verify_frame_credential(instance(), renewed, entry: :loopback)

      assert %{version_digest: @digest} = frame_row(id)
    end

    test "a suspended, a revoked or a validation row is not renewed, and nothing is written", %{
      source: ctx
    } do
      {:ok, %{id: suspended}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, _} = TinctureAuth.suspend_frame(ctx, suspended)

      {:ok, %{id: revoked}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, _} = TinctureAuth.revoke_frame(ctx, revoked)

      {:ok, %{id: validation}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, frame_id())

      before = Map.new([suspended, revoked, validation], &{&1, frame_row(&1)})

      assert {:error, :suspended} = TinctureAuth.renew_frame(ctx, suspended)
      assert {:error, :revoked} = TinctureAuth.renew_frame(ctx, revoked)
      assert {:error, :validation} = TinctureAuth.renew_frame(ctx, validation)

      for {id, row} <- before, do: assert(frame_row(id) == row)
    end

    test "a member that lost its slot renews nothing", %{source: ctx} do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      row = frame_row(id)
      lose_slot!()

      assert {:error, :not_owner} = TinctureAuth.renew_frame(ctx, id)
      assert %{deadline: deadline, updated_at: updated_at} = frame_row(id)
      assert {deadline, updated_at} == {row.deadline, row.updated_at}
    end

    test "a renew never sets a deadline past the session's own expiry", %{
      source: ctx,
      session: session
    } do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      ends = expire_session_in!(session, 100)

      assert {:ok, %{credential: renewed, deadline: deadline}} = TinctureAuth.renew_frame(ctx, id)
      refute DateTime.compare(deadline, ends) == :gt
      assert DateTime.diff(ends, deadline, :millisecond) < 1_000

      assert {:ok, %{deadline: bound}} =
               TinctureAuth.verify_frame_credential(instance(), renewed, entry: :loopback)

      refute DateTime.compare(bound, ends) == :gt
    end

    test "a renew or a resume from another source of the same person is refused", %{
      source: ctx,
      user: user
    } do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {_session, other} = session_ctx!(user)
      row = frame_row(id)

      assert {:error, :not_found} = TinctureAuth.renew_frame(other, id)
      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)
      suspended = frame_row(id)
      assert {:error, :not_found} = TinctureAuth.resume_frame(other, id)
      assert frame_row(id) == suspended
      assert suspended.deadline == row.deadline
    end

    test "a resume after the deadline passed while suspended rotates the bearer", %{source: ctx} do
      settings!(3_600, 2)

      {:ok, %{credential: old, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)

      Prima.Test.Wait.wait_until(
        fn -> DateTime.compare(frame_row(id).deadline, DateTime.utc_now()) == :lt end,
        5_000,
        "the suspended row's deadline to pass"
      )

      settings!(3_600, 900)

      assert {:ok, %{credential: new, id: ^id, deadline: deadline}} =
               TinctureAuth.resume_frame(ctx, id)

      assert DateTime.diff(deadline, DateTime.utc_now()) in 890..900
      assert %{state: "active", deadline: ^deadline} = frame_row(id)

      assert {:ok, %{id: ^id, deadline: ^deadline}} =
               TinctureAuth.verify_frame_credential(instance(), new, entry: :loopback)

      assert {:error, :expired_credential} =
               TinctureAuth.verify_frame_credential(instance(), old, entry: :loopback)
    end

    test "a resume after the deadline passed is refused once its session ended, and writes nothing",
         %{source: ctx, session: session} do
      settings!(3_600, 2)

      {:ok, %{credential: old, id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, _} = TinctureAuth.suspend_frame(ctx, id)

      Prima.Test.Wait.wait_until(
        fn -> DateTime.compare(frame_row(id).deadline, DateTime.utc_now()) == :lt end,
        5_000,
        "the suspended row's deadline to pass"
      )

      settings!(3_600, 900)
      end_session!(session)
      suspended = frame_row(id)

      assert {:error, :not_standing} = TinctureAuth.resume_frame(ctx, id)
      assert frame_row(id) == suspended

      assert {:error, _refused} =
               TinctureAuth.verify_frame_credential(instance(), old, entry: :loopback)
    end

    test "a resume of a revoked row, or of one retention removed, fails", %{source: ctx} do
      {:ok, %{id: id}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, _} = TinctureAuth.revoke_frame(ctx, id)
      assert {:error, :revoked} = TinctureAuth.resume_frame(ctx, id)

      {:ok, swept} =
        Arca.FrameCredentials.delete_revoked_before(
          ctx.instance,
          DateTime.add(DateTime.utc_now(), 60),
          athanor_id: ctx.athanor_id
        )

      assert swept >= 1
      assert frame_row(id) == nil
      assert {:error, :not_found} = TinctureAuth.resume_frame(ctx, id)
      assert {:error, :not_found} = TinctureAuth.renew_frame(ctx, id)
    end

    test "a bearer this server did not sign as one opens nothing", %{source: ctx} do
      {:ok, %{credential: bearer}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_frame_credential(instance(), bearer <> "x", entry: :loopback)

      {:ok, %{credential: asset}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      assert {:error, :invalid_credential} =
               TinctureAuth.verify_frame_credential(instance(), asset, entry: :loopback)
    end

    test "a context's frame names its mode, and a frame without a known one is refused" do
      frame = %{
        id: "frc_mode",
        frame_id: "frm_mode_aaaaaaaa",
        reference: @tincture,
        version_digest: @digest
      }

      for mode <- [:live, :validation] do
        assert %Context{frame: %{mode: ^mode}} = framed_context(Map.put(frame, :mode, mode))
      end

      for malformed <- [frame, Map.put(frame, :mode, "live"), Map.put(frame, :mode, :trial)] do
        assert_raise ArgumentError, ~r/frame is malformed/, fn -> framed_context(malformed) end
      end
    end

    # A visit's frame names the share it opened through; any other id there
    # would let a frame of no share pass for a visit's, or a thread's id for
    # a share's.
    test "a context's frame names a share or none, and a frame naming another id there is refused" do
      frame = %{
        id: "frc_share",
        frame_id: "frm_share_aaaaaaaa",
        reference: @tincture,
        version_digest: @digest,
        mode: :live
      }

      share_id = Prima.UUID7.generate_id("shr")

      assert %Context{frame: %{share_id: ^share_id}} =
               framed_context(Map.put(frame, :share_id, share_id))

      assert %Context{frame: %{share_id: nil}} = framed_context(Map.put(frame, :share_id, nil))
      assert %Context{frame: built} = framed_context(frame)
      assert Map.get(built, :share_id) == nil

      for other <- [Prima.UUID7.generate_id("sth"), "shr_", "", :share, 1] do
        assert_raise ArgumentError, ~r/frame is malformed/, fn ->
          framed_context(Map.put(frame, :share_id, other))
        end
      end
    end
  end

  describe "the page's frame" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 900)
      user = frame_person!()
      {_session, ctx} = session_ctx!(user)
      {:ok, %{credential: credential}} = TinctureAuth.mint_asset_credential(ctx, @digest)

      {:ok, authority} =
        TinctureAuth.verify_asset_credential(instance(), credential,
          client_ip: "127.0.0.1",
          entry: :loopback
        )

      {:ok, user: user, source: ctx, authority: authority}
    end

    defp page_frame_id, do: "frm_#{System.unique_integer([:positive])}_page"

    defp opened!(ctx, mint \\ :mint_frame_credential, digest \\ @digest) do
      frame = page_frame_id()
      {:ok, %{id: id}} = apply(TinctureAuth, mint, [ctx, @tincture, digest, frame])
      {frame, id}
    end

    test "answers the version a standing frame of the credential's person and version opened",
         %{source: ctx, authority: authority} do
      opened = {:ok, %{reference: @tincture, version_digest: @digest}}

      {live, live_id} = opened!(ctx)
      assert TinctureAuth.page_frame(instance(), authority, live) == opened

      # Suspended is still the open's: its page is shown again when it is.
      {:ok, _} = TinctureAuth.suspend_frame(ctx, live_id)
      assert TinctureAuth.page_frame(instance(), authority, live) == opened

      # A validation trial's frame is a page's too.
      {trial, _id} = opened!(ctx, :mint_validation_credential)
      assert TinctureAuth.page_frame(instance(), authority, trial) == opened
    end

    test "a revoked, expired, absent or other version's frame is not found",
         %{source: ctx, authority: authority} do
      {revoked, revoked_id} = opened!(ctx)
      {:ok, _} = TinctureAuth.revoke_frame(ctx, revoked_id)

      {expired, expired_id} = opened!(ctx)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(f in Arca.Schemas.FrameCredential, where: f.id == ^expired_id),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      {another_version, _id} = opened!(ctx, :mint_frame_credential, @other_digest)

      for frame <- [revoked, expired, another_version, page_frame_id()] do
        assert {:error, :not_found} = TinctureAuth.page_frame(instance(), authority, frame), frame
      end
    end

    test "another person's frame and another athanor's are not found", %{
      source: ctx,
      authority: authority
    } do
      {:ok, other} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|page-other",
          provider: "github",
          email: "page-other@example.com",
          verified: true
        })

      {_session, theirs} = session_ctx!(other)
      {their_frame, _id} = opened!(theirs)

      # The person's own row of the same version, in another athanor.
      elsewhere = page_frame_id()

      {:ok, _row} =
        Arca.FrameCredentials.mint(Prima.Actor.in_athanor(instance(), "ath_page_other"), %{
          user_id: ctx.user_id,
          publisher: @tincture.publisher,
          name: @tincture.name,
          version: @tincture.version,
          version_digest: @digest,
          frame_id: elsewhere,
          source_kind: "session",
          source_id: ctx.credential_binding.source_id,
          deadline: DateTime.add(DateTime.utc_now(), 600, :second)
        })

      for frame <- [their_frame, elsewhere] do
        assert {:error, :not_found} = TinctureAuth.page_frame(instance(), authority, frame), frame
      end
    end
  end

  defp frame_row(id), do: Arca.Repo.get(Arca.Schemas.FrameCredential, id)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # This member loses its slot for the rest of the test, and has it back
  # after.
  defp lose_slot! do
    instance = instance()
    saved = Arca.ControlPlane.cached_state(instance)
    on_exit(fn -> Arca.ControlPlane.restore_cached_state(instance, saved) end)
    Arca.ControlPlane.record(instance, :lost)
  end

  # `Prima.CredentialShape` pins `Plug.Crypto`'s signed form, whose header
  # the library keeps private: every credential minted here is held to it,
  # so the pin cannot drift from what is issued.
  describe "the signed credentials' shape" do
    setup do
      Arca.Cache.init()
      settings!(3_600, 900)
      user = frame_person!()
      {_session, ctx} = session_ctx!(user)
      {:ok, source: ctx}
    end

    test "every asset, playground, frame and validation credential is a signed token the sanitizer redacts",
         %{source: ctx} do
      {:ok, %{credential: asset}} = TinctureAuth.mint_asset_credential(ctx, @digest)
      {:ok, %{credential: playground}} = TinctureAuth.mint_playground_credential(ctx, "daily")

      assert Prima.Sanitizer.sanitize(%{"path" => Prima.TinctureUrl.playground_path(playground)}) ==
               %{"path" => "/_p/v1/[REDACTED]"}

      {:ok, %{credential: live}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, frame_id())

      {:ok, %{credential: validation}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, frame_id())

      for credential <- [asset, playground, live, validation] do
        assert Prima.CredentialShape.match?(:signed_token, credential)

        [_header, payload, _signature] = String.split(credential, ".")
        assert byte_size(payload) <= Prima.CredentialShape.signed_token_payload_max()

        assert Prima.Sanitizer.sanitize(%{"path" => "/_s/#{credential}/index.html"}) ==
                 %{"path" => "/_s/[REDACTED]/index.html"}
      end
    end
  end

  defp framed_context(frame) do
    Context.build(
      instance: instance(),
      user_id: "usr_framed",
      athanor_id: "ath_acme",
      scope: :athanor,
      auth_method: :tincture,
      authenticated: true,
      frame: frame,
      via: :screen
    )
  end
end
