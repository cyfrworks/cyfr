# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ValidationCredentialTest do
  @moduledoc """
  The validation credential: a frame credential whose row's purpose is
  `validation`, minted with the frame credential's arguments and checks
  for 60 seconds, never past its source; established as a validation
  frame; never suspended or resumed; and spent once, by its own person's
  primary context, only for the digest it was minted for and only on a
  member that still owns its slot. No log line or refusal names its
  bearer.
  """

  # Takes a slot through `Arca.ControlPlane`, which writes the opening's
  # cached standing, and raises the global log level for one case; each is
  # restored when its case ends.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [with_log: 2]

  alias Arca.Schemas.FrameCredential
  alias Sanctum.Context
  alias Sanctum.TinctureAuth

  @person "github|https://github.com|validation-person"
  @digest "sha256:" <> String.duplicate("e", 64)
  @other_digest "sha256:" <> String.duplicate("f", 64)
  @tincture %{publisher: "acme", name: "canvas", version: "1.0.3"}

  # What a validation credential of `@tincture` at `@digest` is spent for.
  @trialled %{reference: @tincture, version_digest: @digest}
  @other_trialled %{reference: @tincture, version_digest: @other_digest}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    settings!(3_600, 900)
    user = person!(@person)
    {session, ctx} = session_ctx!(user)
    {:ok, user: user, session: session, source: ctx}
  end

  describe "minting" do
    test "a validation credential has the frame credential's form, its row's purpose, and 60 seconds",
         %{source: ctx} do
      frame = frame_id()

      assert {:ok, %{credential: bearer, id: id, deadline: deadline}} =
               TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 3, frame)

      refute bearer =~ ctx.user_id
      # The frame credential setting is 900 seconds; a validation trial's
      # life is its own.
      assert DateTime.diff(deadline, DateTime.utc_now()) in 50..60

      assert %FrameCredential{
               purpose: "validation",
               state: "active",
               frame_id: ^frame,
               version_digest: @digest,
               grant_revision: 3
             } = Arca.Repo.get(FrameCredential, id)

      assert {:ok, %{id: ^id, frame_id: ^frame, mode: :validation, deadline: ^deadline}} =
               TinctureAuth.verify_frame_credential(ctx.instance, bearer,
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      {:ok, %{id: live_id, deadline: live}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, 3, frame_id())

      assert DateTime.diff(live, DateTime.utc_now()) in 890..900
      assert %FrameCredential{purpose: "live"} = Arca.Repo.get(FrameCredential, live_id)
    end

    test "takes the frame credential's checks", %{source: ctx} do
      frame = frame_id()
      {:ok, _} = TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, 1, frame)

      assert {:error, :conflict} =
               TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

      assert {:error, :missing_frame_id} =
               TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, "short")

      assert {:error, :invalid_reference} =
               TinctureAuth.mint_validation_credential(
                 ctx,
                 %{@tincture | version: "latest"},
                 @digest,
                 1,
                 frame_id()
               )

      assert {:error, :invalid_version} =
               TinctureAuth.mint_validation_credential(ctx, @tincture, "sha256:no", 1, frame_id())

      assert {:error, :invalid_grant_revision} =
               TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, -1, frame_id())

      {:ok, %{credential: bearer}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame_id())

      {:ok, framed} =
        Sanctum.Caller.establish(ctx.instance, {:frame_credential, bearer}, entry: :loopback)

      assert {:error, :not_primary} =
               TinctureAuth.mint_validation_credential(framed, @tincture, @digest, 1, frame_id())

      assert Arca.Repo.aggregate(
               from(f in FrameCredential, where: f.purpose == "validation"),
               :count
             ) == 1
    end

    test "its deadline never outlives its source", %{source: ctx, session: session} do
      ends = expire_session_in!(session, 10)

      {:ok, %{deadline: deadline}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame_id())

      refute DateTime.compare(deadline, ends) == :gt
      assert DateTime.diff(deadline, DateTime.utc_now()) <= 10
    end
  end

  describe "the established frame" do
    test "names the validation mode, and a live frame the live one", %{source: ctx} do
      frame = frame_id()

      {:ok, %{credential: bearer, id: id, deadline: deadline}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 2, frame)

      assert {:ok, framed} =
               Sanctum.Caller.establish(ctx.instance, {:frame_credential, bearer},
                 client_ip: "127.0.0.1",
                 entry: :loopback
               )

      assert framed.frame == %{
               id: id,
               frame_id: frame,
               reference: @tincture,
               version_digest: @digest,
               grant_revision: 2,
               mode: :validation
             }

      assert framed.auth_method == :tincture
      assert framed.credential_deadline == deadline

      {:ok, %{credential: live}} =
        TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, 2, frame_id())

      assert {:ok, %Context{frame: %{mode: :live}}} =
               Sanctum.Caller.establish(ctx.instance, {:frame_credential, live}, entry: :loopback)
    end

    test "is never suspended or resumed, and is revoked as any frame is", %{source: ctx} do
      frame = frame_id()

      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

      before = Arca.Repo.get(FrameCredential, id)

      assert {:error, :validation} = TinctureAuth.suspend_frame(ctx, id)
      assert {:error, :validation} = TinctureAuth.resume_frame(ctx, id)
      assert Arca.Repo.get(FrameCredential, id) == before
      assert {:ok, %{frame: %{mode: :validation}}} = establish(bearer)

      assert {:ok, %{state: "revoked"}} = TinctureAuth.revoke_frame(ctx, id)
      assert {:error, :revoked} = establish(bearer)
      assert {:error, :validation} = TinctureAuth.resume_frame(ctx, id)
      assert {:error, :not_validated} = TinctureAuth.consume_validation(ctx, frame, @trialled)
    end
  end

  describe "consuming" do
    test "a consume with the wrong digest, or for another publisher's version of the same digest, " <>
           "changes nothing and the right one then succeeds",
         %{source: ctx} do
      frame = frame_id()

      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

      before = Arca.Repo.get(FrameCredential, id)

      for wrong <- [@other_trialled, %{@trialled | reference: %{@tincture | publisher: "local"}}] do
        assert {:error, :not_validated} = TinctureAuth.consume_validation(ctx, frame, wrong)
      end

      assert Arca.Repo.get(FrameCredential, id) == before

      assert {:ok, %{mode: :validation}} =
               TinctureAuth.verify_frame_credential(ctx.instance, bearer, entry: :loopback)

      assert :ok = TinctureAuth.consume_validation(ctx, frame, @trialled)
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get(FrameCredential, id)

      assert {:error, :revoked} =
               TinctureAuth.verify_frame_credential(ctx.instance, bearer, entry: :loopback)

      # Spent once: the same consume again spends nothing.
      assert {:error, :not_validated} = TinctureAuth.consume_validation(ctx, frame, @trialled)
    end

    test "a live credential, another person's or an expired one is not consumed", %{
      source: ctx
    } do
      live = frame_id()
      {:ok, %{id: live_id}} = TinctureAuth.mint_frame_credential(ctx, @tincture, @digest, 1, live)

      assert {:error, :not_validated} = TinctureAuth.consume_validation(ctx, live, @trialled)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, live_id)

      mine = frame_id()

      {:ok, %{id: mine_id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, mine)

      {_session, theirs} = session_ctx!(person!("github|https://github.com|validation-other"))
      assert {:error, :not_validated} = TinctureAuth.consume_validation(theirs, mine, @trialled)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, mine_id)
      assert :ok = TinctureAuth.consume_validation(ctx, mine, @trialled)

      expired = frame_id()

      {:ok, %{id: expired_id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, expired)

      {1, _} =
        Arca.Repo.update_all(from(f in FrameCredential, where: f.id == ^expired_id),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      assert {:error, :not_validated} = TinctureAuth.consume_validation(ctx, expired, @trialled)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, expired_id)
    end

    test "a frame's own context spends nothing", %{source: ctx} do
      frame = frame_id()

      {:ok, %{credential: bearer, id: id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

      {:ok, framed} = establish(bearer)

      assert {:error, :not_primary} = TinctureAuth.consume_validation(framed, frame, @trialled)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, id)
    end

    test "ownership lost before the consume spends nothing", %{source: ctx} do
      slot = claimant!()
      frame = frame_id()

      {:ok, %{id: id}} =
        TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

      # A successor takes the slot over; this member still believes it
      # holds it, so only the consume's own live check stands between it
      # and the write.
      :ok = Arca.Test.Lease.take_over!(slot, ctx.instance)

      assert Arca.ControlPlane.held?(ctx.instance)
      assert {:error, :not_owner} = TinctureAuth.consume_validation(ctx, frame, @trialled)
      assert %FrameCredential{state: "active"} = Arca.Repo.get(FrameCredential, id)
    end

    test "no log line or refusal names the bearer", %{source: ctx} do
      previous = Logger.level()
      on_exit(fn -> Logger.configure(level: previous) end)
      Logger.configure(level: :debug)

      frame = frame_id()

      {{bearer, refusals}, log} =
        with_log([level: :debug], fn ->
          {:ok, %{credential: bearer, id: id}} =
            TinctureAuth.mint_validation_credential(ctx, @tincture, @digest, 1, frame)

          refusals = [
            TinctureAuth.suspend_frame(ctx, id),
            TinctureAuth.resume_frame(ctx, id),
            TinctureAuth.consume_validation(ctx, frame, @other_trialled),
            TinctureAuth.consume_validation(ctx, "frm_never_opened", @trialled)
          ]

          {:ok, _framed} = establish(bearer)
          assert :ok = TinctureAuth.consume_validation(ctx, frame, @trialled)
          {bearer, refusals ++ [establish(bearer)]}
        end)

      assert refusals == [
               {:error, :validation},
               {:error, :validation},
               {:error, :not_validated},
               {:error, :not_validated},
               {:error, :revoked}
             ]

      refute log =~ bearer
    end
  end

  # ---- helpers ---------------------------------------------------------------

  defp frame_id, do: "frm_#{System.unique_integer([:positive])}_trial"

  defp establish(bearer),
    do:
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), {:frame_credential, bearer},
        client_ip: "127.0.0.1",
        entry: :loopback
      )

  # The two settings the frame protocol reads, installed beside whatever
  # the run installed and restored after.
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

  defp person!(id) do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: id,
        provider: "github",
        email: String.replace(id, ~r/\A.*\|/, "") <> "@example.com",
        verified: true
      })

    user
  end

  # A session of `user`, focused on their own athanor.
  defp session_ctx!(user) do
    athanor_id = Sanctum.Test.People.athanor!(user).id

    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        provider: "github",
        athanor_id: athanor_id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    {:ok, session} = Sanctum.TestContext.create_session(ctx)

    {:ok, established} =
      Sanctum.Caller.establish(ctx.instance, session.token, focus: athanor_id, entry: :loopback)

    {session, %{established | client_ip: "127.0.0.1"}}
  end

  defp expire_session_in!(session, seconds) do
    hash = Sanctum.Session.token_hash(session.token)
    at = DateTime.add(DateTime.utc_now(), seconds, :second)

    {1, _} =
      Arca.Repo.update_all(
        from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
        set: [expires_at: at]
      )

    Sanctum.Caller.invalidate_hash(Arca.Test.SuiteBoot.instance(), hash)
    at
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave
  # the consume's live check nothing to check.
  defp claimant!, do: Arca.Test.Lease.hold!()
end

defmodule Sanctum.ValidationCredentialRaceTest do
  @moduledoc """
  Two consumes of one validation credential at once, on connections of
  their own: inside the sandbox one shared connection would serialize
  them. Exactly one spends it: SQLite's one write lock admits one
  transaction at a time, so the two run as two processes. The case works
  in an athanor of its own, whose rows it deletes when it ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.FrameCredential
  alias Ecto.Adapters.SQL.Sandbox
  alias Sanctum.Context
  alias Sanctum.TinctureAuth

  @digest "sha256:" <> String.duplicate("e", 64)
  @trialled %{
    reference: %{publisher: "acme", name: "canvas", version: "1.0.3"},
    version_digest: @digest
  }

  setup do
    athanor = "ath_vcred_race_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn ->
        Arca.Repo.delete_all(from(f in FrameCredential, where: f.athanor_id == ^athanor))
      end)
    end)

    {:ok, athanor: athanor}
  end

  test "two concurrent consumes of one credential: exactly one answers :ok", %{
    athanor: athanor
  } do
    ctx =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: "usr_vcred_race",
        athanor_id: athanor,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    frame = "frm_#{System.unique_integer([:positive])}_race"

    {:ok, row} =
      unboxed(fn ->
        Arca.FrameCredentials.mint(Context.actor(ctx), %{
          user_id: ctx.user_id,
          publisher: "acme",
          name: "canvas",
          version: "1.0.3",
          version_digest: @digest,
          grant_revision: 1,
          frame_id: frame,
          source_kind: "session",
          source_id: "c2Vzc2lvbi1yYWNl",
          purpose: "validation",
          deadline: DateTime.add(DateTime.utc_now(), 60, :second)
        })
      end)

    consume = fn ->
      Task.async(fn ->
        unboxed(fn -> TinctureAuth.consume_validation(ctx, frame, @trialled) end)
      end)
    end

    answers = [consume.(), consume.()] |> Enum.map(&Task.await(&1, 30_000))

    assert Enum.sort(answers) == [:ok, {:error, :not_validated}]

    assert %FrameCredential{state: "revoked"} =
             unboxed(fn -> Arca.Repo.get(FrameCredential, row.id) end)
  end

  # Outside the sandbox, on a connection of the suite's opening's pool,
  # bound to its CYFR: neither the test's process nor its tasks are entered.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end
end
