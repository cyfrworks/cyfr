# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Consent.AuthzTest do
  @moduledoc """
  Who may make a change only a person makes, and how a sensitive change
  is decided.

  Such a change needs an interactive caller: a session, or a paired
  device, which passes as its person's session does. A paired client is
  the device channel's alone: a context that names one without being the
  channel's, or the channel's without its client, is refused. Keys,
  tincture sessions and the guest plane stay refused. No client holds a
  rank.

  `confirm/3`, `check/3` and `consume/2` decide a sensitive change: a
  grant and an approval need the session alone; every request for a
  sensitive change opens a pending confirmation of its own for its exact
  person, athanor, operation, argument digest and preview, answered to it
  alone under a secret, announced and stored under the secret's ref, and
  goes ahead only by consuming that record once it was proven, under the
  secret and from the credential that asked, with the person's standing
  read again. A caller that could never confirm is refused rather than
  asked, and so is a person whose keys are at another home. Standing a
  revalidation cannot name refuses rather than crashing.
  """
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Arca.Test.SuiteBoot
  alias Sanctum.Consent.Authz
  alias Sanctum.Context
  alias Sanctum.Tenancy.Users

  defp ctx(attrs) do
    Context.build(
      Map.merge(
        %{
          instance: SuiteBoot.instance(),
          user_id: "user_1",
          authenticated: true,
          permissions: [:*],
          via: :screen
        },
        Map.new(attrs)
      )
    )
  end

  defp change(operation \\ "vault.create"),
    do: %{operation: operation, arguments: %{name: "prod-key"}, resource: "prod-key"}

  # ============================================================================
  # Standing, from the store
  # ============================================================================

  defp checkout(tags) do
    Arca.Cache.init()
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  # A person with their own athanor, and the context a session
  # established for them there.
  defp standing_session(_tags) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|authz-#{n}",
        provider: "github",
        email: "authz#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: SuiteBoot.instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, session_ctx} =
      Sanctum.Caller.establish(built.instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{user: user, athanor: athanor, session: session, session_ctx: session_ctx}
  end

  # A device of that person's account paired here, and the context its
  # channel mints once it proves its key.
  defp paired_device(%{session_ctx: session_ctx}) do
    source = "192.0.2.#{rem(System.unique_integer([:positive]), 250) + 1}"
    %{ctx: device_ctx} = Sanctum.Test.Devices.paired!(session_ctx.user_id, source)
    %{device_ctx: device_ctx}
  end

  describe "the refusals" do
    test "render through the vocabulary's owner" do
      assert Authz.message(:not_standing) =~ "no longer stands"
      assert Authz.message(:unavailable) =~ "try again"
      assert Authz.message(:identity_stale) == Prima.Refusal.message(:identity_stale)
      assert Authz.message(:identity_gone) == Prima.Refusal.message(:identity_gone)
      refute Authz.message(:identity_gone) =~ "try again"
    end

    # One sentence answers a key for every act only a person makes, so it
    # names no act's page: it gave a vault entry's value on the Vault
    # page for a crew member's delete too (the walk's S66).
    test "a key's refusal names no one act's example, as it answers every act" do
      assert Authz.message({:surface_not_permitted, :api_key}) ==
               "Only a person signed in to CYFR can do this; an API key cannot."
    end
  end

  describe "a revalidation's refusal" do
    test "is named here: a stale or gone identity as itself, one this vocabulary does not know as unavailable" do
      assert Authz.standing_refusal(:unauthenticated) == :not_authenticated
      assert Authz.standing_refusal(:not_standing) == :not_standing
      assert Authz.standing_refusal(:not_member) == :not_standing
      assert Authz.standing_refusal(:identity_stale) == :identity_stale
      assert Authz.standing_refusal(:identity_gone) == :identity_gone
      assert Authz.standing_refusal(:unavailable) == :unavailable

      # A refusal revalidation learns later still refuses, never crashes.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Authz.standing_refusal(:a_refusal_not_yet_named) == :unavailable
          assert Authz.standing_refusal({:refused, :elsewhere}) == :unavailable
        end)

      assert log =~ "unknown refusal"
    end
  end

  describe "a paired device" do
    setup [:checkout, :standing_session, :paired_device]

    test "reads the staging listing and passes the interactive arm as its person's session does",
         %{device_ctx: device_ctx} do
      assert device_ctx.auth_method == :device
      assert Authz.authorize_staging(device_ctx) == :ok
      assert Authz.authorize_interactive(device_ctx) == {:ok, :interactive}
    end
  end

  # ============================================================================
  # A sensitive change consumed in its write's transaction
  # ============================================================================

  # A caller's write that consumes `change`'s confirmation in its own
  # transaction, rolled back with the consumption's refusal.
  defp consumed_in_a_write(ctx, change) do
    Arca.Repo.transaction(fn ->
      case Authz.consume(ctx, {:credential_entry, change}) do
        :ok -> :consumed
        {:error, reason} -> Arca.Repo.rollback(reason)
      end
    end)
  end

  # What `fun` answers, and the statements this process ran meanwhile as
  # `{source, query}`, in order: this module runs asynchronously, and a
  # handler hears every test's.
  defp with_statements(fun) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:arca, :repo, :query],
      fn _, _, meta, _ ->
        if self() == test, do: send(test, {:statement, meta[:source], meta[:query]})
      end,
      nil
    )

    try do
      answer = fun.()
      {answer, ran()}
    after
      :telemetry.detach(id)
    end
  end

  defp ran do
    receive do
      {:statement, source, query} -> [{source, query} | ran()]
    after
      0 -> []
    end
  end

  # The first run of `sources` among `statements`, back to back.
  defp run_of(statements, sources) do
    statements
    |> Enum.chunk_every(length(sources), 1, :discard)
    |> Enum.find(fn chunk -> Enum.map(chunk, &elem(&1, 0)) == sources end)
  end

  # A handler on the repo's statements: the process that put
  # `{test, actor, client_id}` under `:revoke_in_place` revokes that client
  # right after its first read of a paired client inside a transaction,
  # and tells the test what the revocation answered.
  @doc false
  def revoke_in_place(_event, _measurements, %{source: "paired_clients"}, _config) do
    with {test, actor, client_id} <- Process.get(:revoke_in_place),
         true <- Arca.Repo.in_transaction?() do
      Process.delete(:revoke_in_place)
      send(test, {:revoked_in_place, Arca.PairedClients.revoke(actor, client_id)})
    end

    :ok
  end

  def revoke_in_place(_event, _measurements, _metadata, _config), do: :ok

  describe "a paired device's change consumed in its write's transaction" do
    setup [:checkout, :standing_session, :paired_device]

    test "holds the device there: the person, the athanor, the client and its certificates read before the record",
         %{device_ctx: device_ctx} do
      confirmed = Sanctum.TestContext.confirmed(device_ctx, :credential_entry, change())

      {answer, statements} = with_statements(fn -> consumed_in_a_write(confirmed, change()) end)

      assert answer == {:ok, :consumed}
      assert record(device_ctx, confirmed.confirmation_id).state == "consumed"

      {before_record, [{"pending_confirmations", _} | _]} =
        Enum.split_while(statements, &(elem(&1, 0) != "pending_confirmations"))

      held =
        run_of(before_record, ~w(users athanors paired_clients device_certificates))

      assert held, "no hold of the device before its record: #{inspect(statements)}"
    end

    test "a revocation landing after its standing was read refuses it: the record stays confirmed",
         %{device_ctx: device_ctx, session_ctx: session_ctx} do
      confirmed = Sanctum.TestContext.confirmed(device_ctx, :credential_entry, change())
      handler = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.revoke_in_place/4, nil)
      on_exit(fn -> :telemetry.detach(handler) end)
      Process.put(:revoke_in_place, {self(), Context.actor(session_ctx), device_ctx.client_id})

      answer = consumed_in_a_write(confirmed, change())
      :telemetry.detach(handler)

      # The revocation lands inside the write's own transaction, after the
      # device's standing was read there: the one point a sandboxed test's
      # single connection can place it. The refusal rolls it back with the
      # rest.
      assert_received {:revoked_in_place, {:ok, %{standing: "revoked"}}}
      assert answer == {:error, :not_standing}
      assert record(device_ctx, confirmed.confirmation_id).state == "confirmed"
    end

    test "a session's takes no device hold, and goes ahead",
         %{session_ctx: session_ctx} do
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())

      {answer, statements} = with_statements(fn -> consumed_in_a_write(confirmed, change()) end)

      assert answer == {:ok, :consumed}
      assert record(session_ctx, confirmed.confirmation_id).state == "consumed"
      sources = Enum.map(statements, &elem(&1, 0))
      refute "paired_clients" in sources
      refute "device_certificates" in sources
    end
  end

  describe "a paired client is the device channel's alone" do
    test "a guest-plane context carrying a client id is refused before anything else" do
      for method <- [:device, :session] do
        guest = Context.enter_guest(ctx(auth_method: method, client_id: "pcl_1"))

        assert Authz.authorize_staging(guest) == {:error, :guest_plane}
        assert Authz.authorize_interactive(guest) == {:error, :guest_plane}
      end

      # The in-chain arm stays the session's: a device's chain is refused.
      assert Authz.authorize_interactive_in_chain(
               Context.enter_guest(ctx(auth_method: :device, client_id: "pcl_1"))
             ) == {:error, {:surface_not_permitted, :device}}
    end

    test "a tincture credential, a session or a key claiming a client id is refused" do
      for method <- [:tincture, :session, :api_key] do
        claiming = ctx(auth_method: method, client_id: "pcl_1")
        refused = {:error, {:surface_not_permitted, method}}

        assert Authz.authorize_staging(claiming) == refused
        assert Authz.authorize_interactive(claiming) == refused
      end
    end

    test "the channel's surface naming no client is refused" do
      unpaired = ctx(auth_method: :device)
      refused = {:error, {:surface_not_permitted, :device}}

      assert Authz.authorize_staging(unpaired) == refused
      assert Authz.authorize_interactive(unpaired) == refused
    end

    test "a standing lookup that cannot reach the store is unavailable, never a denial" do
      assert Sanctum.Unauthorized.class({:consent_class_required, :unavailable}) == :unavailable

      assert Sanctum.Unauthorized.message({:consent_class_required, :unavailable}) ==
               Authz.message(:unavailable)

      # Every other consent refusal keeps its class.
      assert Sanctum.Unauthorized.class({:consent_class_required, :not_standing}) == :forbidden

      assert Sanctum.Unauthorized.class({:consent_class_required, :not_authenticated}) ==
               :unauthenticated
    end
  end

  # ============================================================================
  # Who may make the change
  # ============================================================================

  describe "interactive, in-chain" do
    # Inside a running chain every call is guest-planed, so the plane
    # conjunct is dropped for all of them; the surface conjunct is what
    # keeps a key- or schedule-started run of the same reagent out.
    test "a :session chain gets through, guest plane and all" do
      assert Authz.authorize_interactive_in_chain(ctx(auth_method: :session, plane: :guest)) ==
               {:ok, :interactive}
    end

    test "a key, a schedule and the system plane are refused exactly as at the door" do
      for method <- [:api_key, :scheduled, :system] do
        assert {:error, {:surface_not_permitted, ^method}} =
                 Authz.authorize_interactive_in_chain(ctx(auth_method: method, plane: :guest))
      end
    end

    # The sentence a key's refusal reads names only what admits the change
    # at the door and in a chain alike: a person signed in.
    test "a key's refusal in a chain names no way the chain refuses" do
      {:error, refusal} =
        Authz.authorize_interactive_in_chain(ctx(auth_method: :api_key, plane: :guest))

      message = Authz.message(refusal)
      assert message == "Only a person signed in to CYFR can do this; an API key cannot."
      refute message =~ "device"

      assert Authz.authorize_interactive_in_chain(ctx(auth_method: :device, plane: :guest)) ==
               {:error, {:surface_not_permitted, :device}}
    end

    test "the door still asks the plane; the chain does not" do
      guest = ctx(auth_method: :session, plane: :guest)
      assert {:error, _} = Authz.authorize_interactive(guest)
      assert {:ok, :interactive} = Authz.authorize_interactive_in_chain(guest)
    end
  end

  describe "interactive" do
    test "permissions are never consulted" do
      # The whole reason the change is not a permission: `:*` satisfies
      # every permission check, so a permission could not exclude admin
      # keys.
      no_permissions = ctx(auth_method: :session, permissions: [])
      assert Authz.authorize_interactive(no_permissions) == {:ok, :interactive}
    end
  end

  describe "refused surfaces" do
    test "no non-interactive surface may make the change, nor the device channel's naming no " <>
           "client" do
      for method <- [:api_key, :tincture, :webhook, :scheduled, :system, :device, nil] do
        assert {:error, {:surface_not_permitted, ^method}} =
                 Authz.authorize_interactive(ctx(auth_method: method)),
               "#{inspect(method)} was allowed to make the change"
      end
    end

    test "an unauthenticated caller may not make the change" do
      unauthenticated =
        Context.build(%{
          instance: SuiteBoot.instance(),
          authenticated: false,
          auth_method: :session,
          via: :screen
        })

      assert Authz.authorize_interactive(unauthenticated) == {:error, :not_authenticated}
    end

    test "the guest plane is refused before anything else is considered" do
      for method <- [:session, :api_key] do
        guest = Context.enter_guest(ctx(auth_method: method))
        assert Authz.authorize_interactive(guest) == {:error, :guest_plane}
      end
    end
  end

  # ============================================================================
  # Sensitive changes
  # ============================================================================

  defp opened!(ctx, change \\ change()) do
    assert {:error, {:confirmation_required, %{id: id, operation: operation, expires_at: at}}} =
             Authz.check(ctx, :credential_entry, change)

    assert operation == change.operation
    assert %DateTime{} = at
    id
  end

  # The record whose secret the signal answered, read by its ref.
  defp record(ctx, id) do
    {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref(id))
    row
  end

  defp ref(id), do: Prima.Confirmation.ref(id)

  # The announcements about `user_id`'s records alone: this module runs
  # asynchronously, and a handler hears every test's.
  defp capture(events, user_id) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, meta, _ ->
        if meta[:user_id] == user_id, do: send(test, {:announced, event, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  describe "a sensitive change" do
    setup [:checkout, :standing_session]

    test "a grant or an approval needs the session alone", %{session_ctx: session_ctx} do
      for action <- [:grant, :approval] do
        assert Authz.confirm(session_ctx, action, change()) == :ok
        assert Authz.check(session_ctx, action, change()) == :ok
        assert Authz.consume(session_ctx, {action, change()}) == :ok
      end

      for action <- Sanctum.Pairing.actions(), action not in [:grant, :approval] do
        assert Sanctum.Pairing.sensitive?(action), inspect(action)
      end
    end

    # The change names an operation by its one name (`Prima.OperationName`):
    # a part with a hyphen, a double underscore or a trailing underscore,
    # which the tincture grammar the check once read admitted, names none,
    # so nothing is decided for it, at the session's own actions or a
    # sensitive one.
    test "a change naming what is not an operation's name is refused", %{
      session_ctx: session_ctx
    } do
      for name <- ~w(a-b.c a__b.c a_.c a.b.c Vault.create),
          action <- [:approval, :grant, :credential_entry] do
        assert Authz.confirm(session_ctx, action, change(name)) == {:error, :invalid_request},
               "#{action} #{name}"

        assert Authz.check(session_ctx, action, change(name)) == {:error, :invalid_request}
        assert Authz.consume(session_ctx, {action, change(name)}) == {:error, :invalid_request}
      end
    end

    test "a thief holding the asking session's own token shares the record of that very change alone, " <>
           "and the change goes ahead once",
         %{session: session, athanor: athanor} do
      # Two contexts built from one session token: the thief's, which asks
      # first, and the person's, which asks for the identical change.
      {:ok, thief} =
        Sanctum.Caller.establish(SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      {:ok, person} =
        Sanctum.Caller.establish(SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      assert thief.session_token_hash == person.session_token_hash

      # One session through one door is one asker to CYFR: the person's
      # request for the identical change is answered the record the
      # thief's opened, which shows the person that very change.
      thief_id = opened!(thief)
      person_id = opened!(person)
      assert person_id == thief_id
      assert %{state: "confirmed"} = Sanctum.TestContext.prove!(person, person_id)

      # The proof is for the change stored and no other: the thief's own
      # change, under the proven secret or the ref it can learn, is asked
      # anew, and consumes nothing.
      theirs = %{change() | arguments: %{name: "thief-key"}, resource: "thief-key"}

      for named <- [person_id, ref(person_id)] do
        assert {:error, {:confirmation_required, %{id: fresh}}} =
                 Authz.confirm(%{thief | confirmation_id: named}, :credential_entry, theirs)

        refute fresh == person_id

        assert {:error, {:conflict, _}} =
                 Authz.consume(%{thief | confirmation_id: named}, {:credential_entry, theirs})
      end

      assert record(person, person_id).state == "confirmed"

      # The change goes ahead once, whichever of the two repeats it.
      assert Authz.confirm(%{person | confirmation_id: person_id}, :credential_entry, change()) ==
               :ok

      assert record(person, person_id).state == "consumed"

      assert {:error, {:conflict, _}} =
               Authz.consume(%{thief | confirmation_id: person_id}, {:credential_entry, change()})
    end

    test "a request opens a record announced by its ref and never by its secret; another change another",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :opened]], user.id)
      id = opened!(session_ctx)

      # Asked for another change, a second record answers, under a secret of
      # its own.
      second = %{change() | arguments: %{name: "second-key"}, resource: "second-key"}

      assert {:error, {:confirmation_required, %{id: again}}} =
               Authz.confirm(session_ctx, :credential_entry, second)

      refute again == id

      # The secret: 256 bits, a valid id, and never the record's name.
      assert "cnf_" <> body = id
      assert {:ok, <<_::256>>} = Base.url_decode64(body, padding: false)

      row = record(session_ctx, id)
      assert row.ref == ref(id)

      assert {row.user_id, row.operation, row.action, row.state} ==
               {user.id, "vault.create", "credential_entry", "pending"}

      assert Jason.decode!(row.asker) |> Map.take(["kind", "name"]) ==
               %{"kind" => "session", "name" => "github"}

      refute inspect(row, limit: :infinity, printable_limit: :infinity) =~ id

      for secret <- [id, again] do
        assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :opened], meta}

        assert Enum.sort(Map.keys(meta)) ==
                 [:athanor_id, :expires_at, :instance, :opened_at, :operation, :ref, :user_id]

        assert meta.opened_at == record(session_ctx, secret).opened_at
        assert meta.ref == ref(secret)
        refute inspect(meta) =~ secret
      end

      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
    end

    test "a repeat before the proof waits on its own record: the same id, its expiry, nothing opened",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :opened]], user.id)
      id = opened!(session_ctx)
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
      expires_at = record(session_ctx, id).expires_at
      repeat = %{session_ctx | confirmation_id: id}

      # Repeated twice, through each deciding mode: the same secret, the
      # record's own expiry, and no record opened or announced.
      for decide <- [
            &Authz.check(&1, :credential_entry, change()),
            &Authz.confirm(&1, :credential_entry, change())
          ] do
        assert {:error,
                {:confirmation_required,
                 %{id: ^id, operation: "vault.create", expires_at: ^expires_at}}} =
                 decide.(repeat)
      end

      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}

      {:ok, open} =
        Arca.PendingConfirmations.list_open(Context.actor(session_ctx), session_ctx.user_id)

      assert Enum.map(open, & &1.ref) == [ref(id)]
      assert record(session_ctx, id).state == "pending"

      # Once the person proves it, the repeat completes.
      Sanctum.TestContext.prove!(session_ctx, id)
      assert Authz.confirm(repeat, :credential_entry, change()) == :ok
      assert record(session_ctx, id).state == "consumed"
    end

    test "asked again with no secret by the session and the door that asked, the change is answered " <>
           "the record that waits for it, under its own secret and expiry; nothing is opened",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :opened]], user.id)
      id = opened!(session_ctx)
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
      expires_at = record(session_ctx, id).expires_at

      for decide <- [
            &Authz.check(&1, :credential_entry, change()),
            &Authz.confirm(&1, :credential_entry, change())
          ] do
        assert {:error, {:confirmation_required, %{id: ^id, expires_at: ^expires_at}}} =
                 decide.(session_ctx)
      end

      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}

      # Another change, its arguments differing under the same resource
      # name, is matched by its argument digest and so opens its own.
      other = %{change() | arguments: %{name: "prod-key", note: "another"}}

      assert {:error, {:confirmation_required, %{id: for_other}}} =
               Authz.check(session_ctx, :credential_entry, other)

      refute for_other == id
    end

    test "a confirmed record asked for again by its own session completes once, within the life " <>
           "it had, and never past it",
         %{session_ctx: session_ctx} do
      id = opened!(session_ctx)
      expires_at = record(session_ctx, id).expires_at
      Sanctum.TestContext.prove!(session_ctx, id)

      # The page that asked is gone; its session asks again and is handed
      # the proven record, its expiry as it was, then repeats it once.
      assert {:error, {:confirmation_required, %{id: ^id, expires_at: ^expires_at}}} =
               Authz.confirm(session_ctx, :credential_entry, change())

      assert record(session_ctx, id).expires_at == expires_at

      assert Authz.confirm(%{session_ctx | confirmation_id: id}, :credential_entry, change()) ==
               :ok

      assert record(session_ctx, id).state == "consumed"

      # A proven record past the life it had is never handed again: the
      # change asks anew.
      second = opened!(session_ctx)
      refute second == id
      Sanctum.TestContext.prove!(session_ctx, second)

      Arca.Repo.update_all(
        from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^ref(second)),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               Authz.confirm(session_ctx, :credential_entry, change())

      refute fresh in [id, second]
    end

    test "a frame, an API key, Aqua's turn, another device and an ended session are never handed " <>
           "a page's record",
         %{session_ctx: page, session: session} = tags do
      id = opened!(page)
      Sanctum.TestContext.prove!(page, id)
      %{device_ctx: device} = paired_device(tags)

      others = [
        frame: %{page | frame: %{id: "frm_authz_other"}},
        key: %{page | auth_method: :api_key, api_key_id: "key_authz_other"},
        assistant: %{page | via: :assistant},
        turn: %{page | via: :turn},
        device: device
      ]

      for {who, ctx} <- others do
        case Authz.check(ctx, :credential_entry, change()) do
          {:error, {:confirmation_required, %{id: theirs}}} ->
            refute theirs == id, "#{who} was handed the page's record"

          refused ->
            assert {:error, _} = refused, "#{who}: #{inspect(refused)}"
        end
      end

      assert record(page, id).state == "confirmed"

      # The session signs out: asking again hands it nothing.
      {:ok, :removed} =
        Sanctum.Session.destroy_by_hash(
          page.instance,
          page.session_token_hash,
          Sanctum.private_address(page.instance)
        )

      _ = session
      assert {:error, refusal} = Authz.check(page, :credential_entry, change())
      refute match?({:confirmation_required, _}, refusal)
      assert record(page, id).state == "confirmed"
    end

    test "a repeat before the proof for another change asks anew",
         %{session_ctx: session_ctx} do
      id = opened!(session_ctx)
      repeat = %{session_ctx | confirmation_id: id}
      other = %{change() | arguments: %{name: "other-key"}, resource: "other-key"}

      assert {:error, {:confirmation_required, %{id: for_other}}} =
               Authz.check(repeat, :credential_entry, other)

      refute for_other == id
    end

    test "a repeat of a cancelled record is refused as cancelled, and nothing is opened",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :opened]], user.id)
      id = opened!(session_ctx)
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
      repeat = %{session_ctx | confirmation_id: id}
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(session_ctx), ref(id))

      for decide <- [
            &Authz.check(&1, :credential_entry, change()),
            &Authz.confirm(&1, :credential_entry, change())
          ] do
        assert {:error, Authz.cancelled()} == decide.(repeat)
      end

      assert Authz.message(Authz.cancelled()) ==
               "The change was cancelled while it waited for confirmation, so nothing was changed"

      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}

      assert {:ok, []} =
               Arca.PendingConfirmations.list_open(
                 Context.actor(session_ctx),
                 session_ctx.user_id
               )

      assert record(session_ctx, id).state == "cancelled"
    end

    test "a cancel that lands between a repeat's two reads of its record is refused as cancelled, " <>
           "and nothing is opened",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :opened]], user.id)
      id = opened!(session_ctx)
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
      actor = Context.actor(session_ctx)
      test = self()
      handler = {__MODULE__, make_ref()}

      # The person's cancel commits right after the repeat's first read of
      # the record, which finds it still pending, and before the next.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            if self() == test and metadata[:source] == "pending_confirmations" and
                 Process.get(:cancel_after_first_read) == :armed do
              Process.put(:cancel_after_first_read, :done)
              {:ok, _} = Arca.PendingConfirmations.cancel(actor, ref(id))
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      Process.put(:cancel_after_first_read, :armed)

      assert {:error, Authz.cancelled()} ==
               Authz.check(%{session_ctx | confirmation_id: id}, :credential_entry, change())

      assert Process.get(:cancel_after_first_read) == :done
      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :opened], _}
      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor, session_ctx.user_id)
    end

    test "a cancelled record named for another change, or by another opener, is no match: " <>
           "a record is opened, and nothing says it was cancelled",
         %{session_ctx: asking, user: user, athanor: athanor} do
      id = opened!(asking)
      {:ok, _} = Arca.PendingConfirmations.cancel(Context.actor(asking), ref(id))
      other = %{change() | arguments: %{name: "other-key"}, resource: "other-key"}

      assert {:error, {:confirmation_required, %{id: for_other}}} =
               Authz.check(%{asking | confirmation_id: id}, :credential_entry, other)

      refute for_other == id

      built =
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: user.id,
          email: user.email,
          provider: "github",
          athanor_id: athanor.id,
          permissions: [:*],
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, session} = Sanctum.TestContext.create_session(built)

      {:ok, another} =
        Sanctum.Caller.establish(SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      assert {:error, {:confirmation_required, %{id: own}}} =
               Authz.check(%{another | confirmation_id: id}, :credential_entry, change())

      refute own in [id, for_other]
      assert record(asking, for_other).state == "pending"
      assert record(asking, own).state == "pending"
    end

    test "under another opener, the same secret opens a record for that opener",
         %{session_ctx: asking, user: user, athanor: athanor} do
      id = opened!(asking)

      built =
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: user.id,
          email: user.email,
          provider: "github",
          athanor_id: athanor.id,
          permissions: [:*],
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, session} = Sanctum.TestContext.create_session(built)

      {:ok, other} =
        Sanctum.Caller.establish(SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      assert {:error, {:confirmation_required, %{id: own}}} =
               Authz.check(%{other | confirmation_id: id}, :credential_entry, change())

      refute own == id
      refute record(asking, own).opener == record(asking, id).opener
      assert record(asking, id).state == "pending"
    end

    test "one credential's requests hold at most eight open records; the oldest is announced voided",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :voided]], user.id)
      bound = 8

      changes =
        for n <- 0..bound,
            do: %{change() | arguments: %{name: "key-#{n}"}, resource: "key-#{n}"}

      [oldest | kept] = for change <- Enum.take(changes, bound), do: opened!(session_ctx, change)
      refute_received {:announced, [:cyfr, :sanctum, :confirmation, :voided], _}

      newest = opened!(session_ctx, List.last(changes))
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :voided], meta}
      assert meta.ref == ref(oldest) and meta.operation == "vault.create"
      refute inspect(meta) =~ oldest
      assert record(session_ctx, oldest).state == "voided"

      {:ok, open} =
        Arca.PendingConfirmations.list_open(Context.actor(session_ctx), session_ctx.user_id)

      assert Enum.sort(Enum.map(open, & &1.ref)) == Enum.sort(Enum.map([newest | kept], &ref/1))
    end

    test "the asker's name is cut within 255 bytes at a UTF-8 boundary, never mid-character" do
      for {name, kept} <- [
            {"short", "short"},
            {String.duplicate("a", 300), String.duplicate("a", 255)},
            {String.duplicate("é", 200), String.duplicate("é", 127)},
            {String.duplicate("🦫", 100), String.duplicate("🦫", 63)},
            {String.duplicate("a", 254) <> "é", String.duplicate("a", 254)},
            {<<0xFF, 0xFE>>, ""}
          ] do
        bounded = Authz.utf8_prefix(name, 255)
        assert bounded == kept
        assert byte_size(bounded) <= 255 and String.valid?(bounded)
      end
    end

    test "a caller that could never confirm is refused, not asked", %{session_ctx: session_ctx} do
      assert Authz.confirm(Context.enter_guest(session_ctx), :credential_entry, change()) ==
               {:error, :guest_plane}

      assert Authz.confirm(%{session_ctx | authenticated: false}, :credential_entry, change()) ==
               {:error, :not_authenticated}

      assert Authz.confirm(ctx(auth_method: :session), :credential_entry, change()) ==
               {:error, {:surface_not_permitted, :session}}

      assert Authz.confirm(%{session_ctx | athanor_id: nil}, :credential_entry, change()) ==
               {:error, :missing_tenant}
    end

    test "a proven record goes ahead once, and only for its own change",
         %{session_ctx: session_ctx, user: user} do
      # The person's passkey first: its registration is confirmed too, and
      # its records' announcements are not this change's.
      Sanctum.TestContext.passkey!(session_ctx.user_id)

      capture(
        [
          [:cyfr, :sanctum, :confirmation, :confirmed],
          [:cyfr, :sanctum, :confirmation, :consumed]
        ],
        user.id
      )

      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :confirmed], _}

      # Other arguments, a secret among them, are another change.
      other = put_in(change().arguments[:fields], %{"KEY" => "sk-other"})

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               Authz.confirm(confirmed, :credential_entry, other)

      refute fresh == confirmed.confirmation_id
      assert record(session_ctx, confirmed.confirmation_id).state == "confirmed"

      assert Authz.confirm(confirmed, :credential_entry, change()) == :ok
      assert record(session_ctx, confirmed.confirmation_id).state == "consumed"
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :consumed], meta}
      assert meta.ref == ref(confirmed.confirmation_id)

      # Consumed twice: asked for again.
      assert {:error, {:confirmation_required, %{id: again}}} =
               Authz.confirm(confirmed, :credential_entry, change())

      refute again == confirmed.confirmation_id
    end

    test "a program's definition goes ahead on its own confirmation alone, and once",
         %{session_ctx: session_ctx} do
      # Another action's confirmed change, on the resource the program
      # definition names, is not the program's.
      entry = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())

      program = %{
        operation: "programs.create",
        arguments: %{name: "prod-key", talk: "mcp", command: "prod-key serve"},
        resource: "prod-key"
      }

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               Sanctum.Consent.confirm_program_definition(entry, program)

      refute fresh == entry.confirmation_id
      assert record(session_ctx, entry.confirmation_id).state == "confirmed"

      confirmed = Sanctum.TestContext.confirmed(session_ctx, :program_definition, program)
      assert record(session_ctx, confirmed.confirmation_id).action == "program_definition"
      assert Sanctum.Consent.confirm_program_definition(confirmed, program) == :ok
      assert record(session_ctx, confirmed.confirmation_id).state == "consumed"

      assert {:error, {:confirmation_required, %{id: again}}} =
               Sanctum.Consent.confirm_program_definition(confirmed, program)

      refute again == confirmed.confirmation_id
    end

    # The program action is as narrow as its name: a change of any other
    # operation is refused before a record is opened or read, even one
    # confirmed under the program action.
    test "a program's definition is confirmed for the three program operations alone",
         %{session_ctx: session_ctx} do
      for operation <- [
            "vault.create",
            "programs.enable",
            "programs.remove_disk",
            "connections.create",
            "mcp_servers.create"
          ] do
        change = %{operation: operation, arguments: %{name: "prod-key"}, resource: "prod-key"}
        confirmed = Sanctum.TestContext.confirmed(session_ctx, :program_definition, change)

        assert {:error, :invalid_request} =
                 Sanctum.Consent.confirm_program_definition(confirmed, change),
               operation

        assert record(session_ctx, confirmed.confirmation_id).state == "confirmed"
      end

      assert {:error, :invalid_request} =
               Sanctum.Consent.confirm_program_definition(session_ctx, %{arguments: %{}})
    end

    # A disk's removal is confirmed for its one operation alone.
    test "a disk's removal is confirmed for programs.remove_disk alone",
         %{session_ctx: session_ctx} do
      for operation <- ["programs.delete", "mcp_servers.remove_disk", "vault.create"] do
        change = %{operation: operation, arguments: %{person: "usr_gone"}, resource: "usr_gone"}
        confirmed = Sanctum.TestContext.confirmed(session_ctx, :disk_removal, change)

        assert {:error, :invalid_request} =
                 Sanctum.Consent.confirm_disk_removal(confirmed, change),
               operation

        assert record(session_ctx, confirmed.confirmation_id).state == "confirmed"
      end

      change = %{
        operation: "programs.remove_disk",
        arguments: %{person: "usr_gone"},
        resource: "usr_gone"
      }

      # Its operation is the removal's, so the confirmation decides it: this
      # session's person is no platform administrator.
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :disk_removal, change)

      assert Sanctum.Consent.confirm_disk_removal(confirmed, change) ==
               {:error, :platform_admin_required}
    end

    test "check/3 consumes nothing, and consume/2 consumes inside the caller's transaction",
         %{session_ctx: session_ctx} do
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())

      assert Authz.check(confirmed, :credential_entry, change()) == :ok
      assert record(session_ctx, confirmed.confirmation_id).state == "confirmed"

      assert {:ok, :ok} =
               Arca.Repo.transaction(fn ->
                 Authz.consume(confirmed, {:credential_entry, change()})
               end)

      assert record(session_ctx, confirmed.confirmation_id).state == "consumed"

      # Once consumed, consume/2 opens nothing inside a transaction: it
      # refuses, and the caller rolls back.
      assert {:error, {:conflict, _}} = Authz.consume(confirmed, {:credential_entry, change()})

      # consume/2 with no confirmation named was not asked first.
      assert Authz.consume(session_ctx, {:credential_entry, change()}) ==
               {:error, :invalid_request}
    end

    test "a record past its expiry is asked for again, and announced expired",
         %{session_ctx: session_ctx, user: user} do
      capture([[:cyfr, :sanctum, :confirmation, :expired]], user.id)
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())

      stale = ref(confirmed.confirmation_id)

      Arca.Repo.update_all(
        from(c in Arca.Schemas.PendingConfirmation, where: c.ref == ^stale),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               Authz.confirm(confirmed, :credential_entry, change())

      refute fresh == confirmed.confirmation_id
      assert_receive {:announced, [:cyfr, :sanctum, :confirmation, :expired], meta}
      assert meta.ref == stale
    end

    test "another person's record is theirs: naming it opens one's own", %{
      session_ctx: session_ctx
    } do
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())

      n = System.unique_integer([:positive])

      {:ok, other} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|authz-other-#{n}",
          provider: "github",
          email: "authz-other#{n}@example.com",
          verified: true
        })

      theirs = %{
        ctx(
          auth_method: :session,
          user_id: other.id,
          athanor_id: Sanctum.Test.People.athanor!(other).id
        )
        | confirmation_id: confirmed.confirmation_id
      }

      assert {:error, {:confirmation_required, %{id: own}}} =
               Authz.confirm(theirs, :credential_entry, change())

      refute own == confirmed.confirmation_id
      assert record(session_ctx, confirmed.confirmation_id).state == "confirmed"

      # A context no stored credential backs is named by this home.
      assert Jason.decode!(record(theirs, own).asker) ==
               %{"kind" => "unbound", "name" => Sanctum.private_address(SuiteBoot.instance())}
    end

    test "another session of the same person never takes a record this one opened, even proven",
         %{session_ctx: asking, user: user, athanor: athanor} do
      # A second session of the same person, as a stolen one would be,
      # listening for the proof on the person's confirmation stream.
      built =
        Context.build(
          instance: SuiteBoot.instance(),
          user_id: user.id,
          email: user.email,
          provider: "github",
          athanor_id: athanor.id,
          permissions: [:*],
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, session} = Sanctum.TestContext.create_session(built)

      {:ok, stolen} =
        Sanctum.Caller.establish(SuiteBoot.instance(), session.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      refute stolen.session_token_hash == asking.session_token_hash

      proven = Sanctum.TestContext.confirmed(asking, :credential_entry, change())
      id = proven.confirmation_id
      assert record(asking, id).state == "confirmed"

      # The stolen session names the record: it is asked for its own proof,
      # on a record of its own, and the proven one stands untouched.
      assert {:error, {:confirmation_required, %{id: own}}} =
               Authz.confirm(%{stolen | confirmation_id: id}, :credential_entry, change())

      refute own == id
      assert record(asking, id).state == "confirmed"

      # Checked again, it is answered its own record, never the proven one.
      assert {:error, {:confirmation_required, %{id: checked}}} =
               Authz.check(%{stolen | confirmation_id: id}, :credential_entry, change())

      refute checked == id

      assert {:error, {:conflict, _}} =
               Authz.consume(%{stolen | confirmation_id: id}, {:credential_entry, change()})

      # Asked for the same change again with no secret, the asking session
      # is handed its own proven record, never the stolen one's, and
      # repeats it once.
      assert {:error, {:confirmation_required, %{id: ^id}}} =
               Authz.check(asking, :credential_entry, change())

      assert Authz.confirm(proven, :credential_entry, change()) == :ok
      assert record(asking, id).state == "consumed"
      assert record(asking, own).state == "pending"
    end

    test "the person's standing is read again as the record is consumed",
         %{session_ctx: session_ctx, user: user} do
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())
      {:ok, _denied} = Users.deny(session_ctx.instance, user)

      # The denial retired the session the context holds, and its open
      # confirmations with it: the proven record goes nowhere.
      assert Authz.confirm(confirmed, :credential_entry, change()) == {:error, :not_authenticated}
      refute record(session_ctx, confirmed.confirmation_id).state == "consumed"
    end

    test "confirmed by a passkey whose key the account then removed: the record is void, and asked for again",
         %{session_ctx: session_ctx} do
      confirmed = Sanctum.TestContext.confirmed(session_ctx, :credential_entry, change())
      %{kid: kid, head: head} = record(session_ctx, confirmed.confirmation_id)
      %{identifier: identifier} = Sanctum.TestContext.account!(session_ctx.user_id)
      system = Prima.Actor.system(session_ctx.instance)
      {:ok, cached} = Arca.DirectoryHeads.get(system, identifier)
      assert cached.head_hash == head

      # A refresh that read the key's removal walks it as the head moves.
      {:ok, %{retired: %{confirmation_ids: voided}}} =
        Arca.DirectoryHeads.advance(
          system,
          identifier,
          head,
          %{
            genesis: cached.genesis,
            directory_url: cached.directory_url,
            head_hash: Prima.Digest.sha256("the head after the removal"),
            state: cached.state,
            keys_added: cached.keys_added
          },
          [{:remove_key, kid}]
        )

      assert ref(confirmed.confirmation_id) in voided

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               Authz.confirm(confirmed, :credential_entry, change())

      refute fresh == confirmed.confirmation_id
    end

    test "a key's context asks for its creator's confirmation, and repeats one they gave",
         %{session_ctx: session_ctx} do
      name = "authz-plain-#{System.unique_integer([:positive])}"
      opts = %{name: name}

      confirmed =
        Sanctum.TestContext.confirmed(
          session_ctx,
          :credential_issuance,
          Sanctum.TestContext.key_creation(opts)
        )

      {:ok, %{api_key: raw}} = Sanctum.ApiKey.create(confirmed, opts)
      {:ok, key_ctx} = Sanctum.Caller.establish(SuiteBoot.instance(), {:api_key, raw}, via: :mcp)
      minted = %{operation: "key.create", arguments: %{name: "minted"}, resource: "minted"}

      assert {:error, {:confirmation_required, %{id: id}}} =
               Authz.confirm(key_ctx, :credential_issuance, minted)

      assert record(key_ctx, id).user_id == key_ctx.user_id

      # The record names the key that asked, so its person tells it from
      # their own sessions' requests.
      assert Jason.decode!(record(key_ctx, id).asker) == %{"kind" => "key", "name" => name}

      Sanctum.TestContext.prove!(key_ctx, id)

      assert Authz.confirm(%{key_ctx | confirmation_id: id}, :credential_issuance, minted) == :ok
    end

    test "names an action of the table and a well-formed change" do
      session = ctx(auth_method: :session)

      assert Authz.confirm(session, :delete_everything, change()) == {:error, :invalid_request}

      for bad <- [
            %{operation: "vault/create", arguments: %{}},
            %{operation: "vault.create"},
            %{operation: "vault.create", arguments: %{}, preview: %{"resource" => "x"}},
            %{operation: nil, arguments: %{}},
            %{operation: "vault.create", arguments: %{ratio: 1.5}},
            "vault.create"
          ] do
        assert Authz.confirm(session, :credential_entry, bad) == {:error, :invalid_request},
               inspect(bad)
      end
    end
  end

  describe "the argument digest" do
    setup [:checkout]

    test "the same arguments bind the same digest, however spelled" do
      instance = SuiteBoot.instance()

      {:ok, digest} =
        Authz.args_digest(instance, %{name: "k", fields: %{"KEY" => "sk-1"}, note: nil})

      assert Authz.args_digest(instance, %{"name" => "k", "fields" => %{"KEY" => "sk-1"}}) ==
               {:ok, digest}

      assert Authz.args_digest(instance, %{fields: %{"KEY" => "sk-1"}, name: :k}) == {:ok, digest}
      assert "sha256:" <> hex = digest
      assert byte_size(hex) == 64

      at = ~U[2026-09-30 12:00:00Z]

      assert Authz.args_digest(instance, %{until: at}) ==
               Authz.args_digest(instance, %{until: DateTime.to_iso8601(at)})
    end

    test "any changed argument, a secret value included, binds another digest" do
      instance = SuiteBoot.instance()
      {:ok, one} = Authz.args_digest(instance, %{name: "k", fields: %{"KEY" => "sk-1"}})
      {:ok, two} = Authz.args_digest(instance, %{name: "k", fields: %{"KEY" => "sk-2"}})
      {:ok, three} = Authz.args_digest(instance, %{name: "k2", fields: %{"KEY" => "sk-1"}})
      assert Enum.uniq([one, two, three]) == [one, two, three]
    end

    test "is keyed: no plain hash of the arguments, or of a secret, is the digest" do
      arguments = %{"name" => "k", "fields" => %{"KEY" => "sk-guessable"}}
      {:ok, digest} = Authz.args_digest(SuiteBoot.instance(), arguments)
      {:ok, plain} = Prima.JCS.hash(arguments)

      refute digest == plain
      refute digest == Prima.Digest.sha256("sk-guessable")
    end

    test "a float, a nil in a list, a string not UTF-8, another struct or colliding keys are no request" do
      for arguments <- [
            %{ratio: 1.5},
            %{list: ["a", nil]},
            %{bytes: <<255, 254>>},
            %{at: ~D[2026-09-30]},
            %{"name" => "a", name: "b"},
            %{"name" => nil, name: "b"}
          ] do
        assert Authz.args_digest(SuiteBoot.instance(), arguments) == {:error, :invalid_request},
               inspect(arguments)
      end
    end
  end

  describe "the stored record" do
    setup [:checkout, :standing_session]

    test "holds the keyed digest and a secret-free preview, never a plain hash of an argument",
         %{session_ctx: session_ctx} do
      secret = "sk-stored-#{System.unique_integer([:positive])}"
      arguments = %{name: "prod-key", kind: "api_key", fields: %{"KEY" => secret}}
      change = %{operation: "vault.create", arguments: arguments, resource: "prod-key"}
      id = opened!(session_ctx, change)
      row = record(session_ctx, id)

      {:ok, digest} = Authz.args_digest(session_ctx.instance, arguments)
      assert row.args_digest == digest

      {:ok, plain} =
        Prima.JCS.hash(%{
          "name" => "prod-key",
          "kind" => "api_key",
          "fields" => %{"KEY" => secret}
        })

      stored = inspect(row, limit: :infinity, printable_limit: :infinity)
      refute stored =~ secret
      refute stored =~ plain
      refute stored =~ Prima.Digest.sha256(secret)
      assert Jason.decode!(row.preview)["resource"] == "prod-key"
    end

    test "names the athanor as its members know it while the preview holds the name, by its id past that",
         %{session_ctx: session_ctx, athanor: athanor} do
      bound = Prima.Confirmation.Preview.max_text()

      names = [{String.duplicate("n", bound), :name}, {String.duplicate("n", bound + 1), :id}]

      for {name, shown} <- names do
        actor = Prima.Actor.in_athanor(session_ctx.instance, athanor.id)
        :ok = Arca.Athanors.set(actor, name: name)
        key = "k-#{byte_size(name)}"

        id =
          opened!(session_ctx, %{
            operation: "vault.create",
            arguments: %{name: key},
            resource: key
          })

        expected = if shown == :name, do: name, else: athanor.id
        assert Jason.decode!(record(session_ctx, id).preview)["athanor"] == expected
      end
    end
  end

  describe "a request's preview" do
    setup [:checkout, :standing_session]

    test "names the home, the athanor, the operation, its resource and every argument as it runs",
         %{session_ctx: ctx, athanor: athanor} do
      args = %{
        "name" => "digest",
        "cron_expression" => "0 8 * * *",
        "tags" => ["a", "b"],
        "input" => %{"z" => 1, "a" => [true, nil]},
        "catch_up_limit" => 3,
        "note" => "two\nlines",
        "label" => ""
      }

      assert {:ok, %Prima.Confirmation.Preview{} = preview} =
               Authz.request_preview(ctx, "schedule.create", args, "digest")

      assert preview.operation == "schedule.create"
      assert preview.resource == "digest"
      assert preview.athanor in [athanor.name, athanor.id]

      assert preview.details == %{
               "name" => "digest",
               "cron_expression" => "0 8 * * *",
               "tags" => ["a", "b"],
               "input" => ~s({"a":[true,null],"z":1}),
               "catch_up_limit" => "3",
               "note" => ~s("two\\nlines"),
               "label" => ~s("")
             }
    end

    test "refuses a secret, a value too long to show, a name it cannot hold and too many arguments",
         %{session_ctx: ctx} do
      too_many = Map.new(1..33, &{"a#{&1}", "x"})

      for args <- [
            %{"api_key" => "sk-1"},
            %{"password" => "hunter2"},
            %{"name" => String.duplicate("a", 1_025)},
            %{"Name" => "x"},
            too_many
          ] do
        assert {:error, {:invalid_argument, sentence}} =
                 Authz.request_preview(ctx, "feed.bind", args, nil),
               inspect(Map.keys(args))

        assert is_binary(sentence)
      end
    end
  end
end
