# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SharesTest.Facts do
  @moduledoc """
  The entry-facts port a tincture's share reads its card through: the
  newest row of the athanor's tincture as `Arca.EntryStorage` holds it,
  its manifest as stored. Every other fact is the suite's own port's.
  """

  @behaviour Sanctum.Consent.Entries

  @impl true
  def get_entry(ctx, name, nil, publisher, kind) do
    case Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx),
           name: name,
           publisher: publisher,
           kind: kind,
           limit: :none
         ) do
      {:ok, [row | _]} -> {:ok, %{version: row.version, manifest: row.manifest}}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def get_entry(ctx, name, version, publisher, kind),
    do: Sanctum.Test.Entries.get_entry(ctx, name, version, publisher, kind)

  @impl true
  defdelegate frame_kind(ctx), to: Sanctum.Test.Entries
  @impl true
  defdelegate default_canvas(ctx), to: Sanctum.Test.Entries
  @impl true
  defdelegate fill(instance, athanor, ctx, kind), to: Sanctum.Test.Entries
end

defmodule Sanctum.SharesTest do
  @moduledoc """
  Sharing a key (`Sanctum.Shares`): the owner's verbs from their own
  athanor and the confirmations they ask, the caps and the usage the
  owner reads, discovery of a share by an audience read at use and by the
  standing of the person and of the owner, and the one resolution of an
  attached request, which refuses in its order and counts a use and
  unseals the owner's entry, under the owner's athanor, only once every
  check before it passed. Every write announces itself once; a refused or
  unchanged write announces nothing.
  """

  # The cases attach to the shares' own announcements.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Context
  alias Sanctum.SharedThreads
  alias Sanctum.Shares
  alias Sanctum.Tenancy.{Athanors, Users}
  alias Sanctum.TestContext

  @secret "sk-market-material"
  @destination %{"hosts" => ["api.example.com"], "methods" => ["GET"], "paths" => ["/v1/"]}
  @inside "https://api.example.com/v1/quotes"
  @everyone %{audience: "everyone", thread_id: nil}

  # A reagent's need of a key for api.example.com, attached to its
  # requests: what a `credential key api.example.com` or `secret key` line
  # is decided against.
  @key_need %{
    "caps" => %{"egress" => %{"domains" => ["api.example.com"]}},
    "needs" => %{
      "key" => %{
        "type" => "api_key:example.com",
        "reason" => "read tables",
        "hosts" => ["api.example.com"],
        "fields" => ["key"],
        "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
      }
    }
  }

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    # A tincture's card reads its manifest through the entry-facts port.
    previous = Sanctum.Consent.Entries.impl!()
    on_exit(fn -> Sanctum.Consent.Entries.install!(previous) end)
    Sanctum.Consent.Entries.install!(Sanctum.SharesTest.Facts)

    test = self()
    handler = "shares-test-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach_many(
        handler,
        for(kind <- Prima.ShareKinds.all(), do: [:cyfr, :sanctum, :share, kind]) ++
          [
            [:cyfr, :sanctum, :shared_thread, :posted],
            [:cyfr, :sanctum, :frame_credential, :changed]
          ],
        fn
          [:cyfr, :sanctum, :share, kind], _measurements, metadata, _config ->
            send(test, {:share, kind, metadata})

          [:cyfr, :sanctum, :shared_thread, :posted], _measurements, metadata, _config ->
            send(test, {:posted, metadata.thread_id})

          [:cyfr, :sanctum, :frame_credential, :changed], _measurements, metadata, _config ->
            send(test, {:frame, metadata.change, metadata.user_id, metadata.credential_id})
        end,
        nil
      )

    {:ok, terry: person!("Terry"), alice: person!("Alice")}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp uniq, do: System.unique_integer([:positive])

  # A person signed in under the display name `name`, in their own
  # athanor: the context a session of theirs carries there.
  defp person!(name) do
    n = uniq()

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "local|local|shares-#{n}", provider: "local", name: name})

    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.id,
      provider: "local",
      namespace: "shares#{n}",
      athanor_id: Sanctum.Test.People.athanor!(user).id,
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # A chat titled Studio `owner` made, with `people` seated in it in order.
  defp studio!(owner, people) do
    {:ok, chat} = SharedThreads.create(owner.instance, owner.user_id, "Studio")

    for person <- people do
      {:ok, :added} =
        SharedThreads.add(owner.instance, owner.user_id, chat.id, user_id: person.user_id)
    end

    chat
  end

  # The chat a share's card into `chat` names, read from its preview.
  defp chat_card!(owner, chat) do
    assert {:error, {:confirmation_required, %{id: id}}} =
             Shares.create(owner, %{
               tincture: tincture!(owner),
               audience: "thread",
               thread_id: chat.id
             })

    Jason.decode!(confirmation!(owner, id).preview)["details"]["chat"]
  end

  # The day a chat was made, as its name on a share's card says it.
  defp day(thread), do: Calendar.strftime(thread.created_at, "%-d %B")

  # A widening from Terry and Alice's chat `traders` to everyone, as its
  # card says it.
  defp widened(traders) do
    %{
      "direction" => "wider: more people may use it",
      "from" => "the chat #{traders.title}, with Alice, made #{day(traders)}",
      "to" => "everyone on this CYFR",
      "visits" => "none"
    }
  end

  # A shared thread `creator` made, with `members` seated in it by them.
  defp thread!(creator, members \\ []) do
    {:ok, thread} = SharedThreads.create(creator.instance, creator.user_id, "Traders #{uniq()}")

    for member <- members do
      {:ok, :added} =
        SharedThreads.add(creator.instance, creator.user_id, thread.id, user_id: member.user_id)
    end

    thread
  end

  # An attach-only key of the owner's own athanor whose destination names
  # its methods and paths, made through the vault; answers its row.
  defp key!(owner, over \\ %{}) do
    {:ok, view} =
      TestContext.create_vault(
        owner,
        Map.merge(
          %{
            name: "market-#{uniq()}",
            kind: "api_key",
            provider_hint: "example.com",
            fields: %{"KEY" => @secret},
            destination: @destination
          },
          over
        )
      )

    {:ok, entry} = Arca.VaultStorage.get(Context.actor(owner), view.id)
    entry
  end

  # The owner shares `entry` with the audience `over` names, everyone
  # unless it says otherwise, under the proof the creation asks. The one
  # announcement the creation makes is taken here.
  defp share!(owner, entry, over \\ %{}) do
    params = Map.merge(%{entry_id: entry.id, audience: "everyone"}, over)
    {:ok, share} = TestContext.confirming(owner, &Shares.create(&1, params))
    id = share.id
    assert_received {:share, :created, %{share_id: ^id}}
    share
  end

  # A tincture of the owner's athanor, its manifest naming the reagents
  # `reagents` (references), registered as the Compendium registers one.
  defp tincture!(owner, reagents \\ []) do
    name = "dash-#{uniq()}"
    tincture_version!(owner, name, "1.0.0", reagents)
    "t:local." <> name
  end

  defp tincture_version!(owner, name, version, reagents) do
    now = DateTime.utc_now()

    manifest = %{
      "version" => version,
      "tincture" => %{"entry" => "index.html"},
      "dependencies" => %{"static" => reagents}
    }

    {:ok, _row} =
      Arca.EntryStorage.put_entry(Context.actor(owner), %{
        id: "cmp_#{name}_#{version}",
        name: name,
        version: version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: "sha256:" <> String.duplicate("d", 64),
        release_digest: "sha256:" <> String.duplicate("e", 64),
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|shares",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    :ok
  end

  # A reagent `publisher`.`name` installed in the owner's athanor as the
  # Compendium installs one, so a standing answer can name its lines.
  defp reagent!(owner, publisher, name, manifest \\ %{}) do
    now = DateTime.utc_now()

    {:ok, _row} =
      Arca.EntryStorage.put_entry(Context.actor(owner), %{
        id: "cmp_#{name}_#{uniq()}",
        name: name,
        version: "1.0.0",
        kind: "r",
        description: name,
        tags: "[]",
        digest: "sha256:" <> String.duplicate("d", 64),
        release_digest: "sha256:" <> String.duplicate("e", 64),
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(Map.merge(%{"version" => "1.0.0"}, manifest)),
        publisher: publisher,
        publisher_id: "local|local|shares",
        source: "filesystem",
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    :ok
  end

  # The owner's standing answer `answer` for the reagent `publisher` and
  # `name` as a visit's run of the tincture `reference` reads one: for the
  # tincture's caller exactly, given under its line's own digest.
  defp for_visits!(owner, reference, publisher, name, answer) do
    "t:" <> tincture = reference

    answered!(
      owner,
      publisher,
      name,
      Map.merge(
        %{
          caller: "tincture:" <> tincture,
          declaration_digest: Sanctum.Questions.line_digest(answer.line)
        },
        answer
      )
    )
  end

  # A share of `reference` refused as too long to show whole, for its
  # `detail`, sharing nothing; and asked once the owner removes their
  # answers, as the refusal says. Answers the refusal.
  defp assert_shortened(owner, reference, detail) do
    ask = fn -> Shares.create(owner, %{tincture: reference, audience: "everyone"}) end
    assert {:error, %Prima.Refusal{reason: {:too_long, ^detail}} = refused} = ask.()

    assert refused.message ==
             "This is too long to show in full where it is confirmed, so it is not asked. " <>
               "It lists what you always allowed its reagents. Remove what it no longer needs " <>
               "on each reagent's page, under Permissions, then share it again."

    assert {:ok, []} = Shares.list(owner)

    {:ok, answers} = Sanctum.Questions.answers(owner, "acme", "tables")
    for answer <- answers.answers, do: :ok = Sanctum.Questions.forget(owner, answer.id)
    assert {:error, {:confirmation_required, _asked}} = ask.()
    refused
  end

  # What the stored `record` shows, once its labels are found to be its
  # operation's own, one for each detail.
  defp shown(record) do
    {labels, preview} = record.preview |> Jason.decode!() |> Map.pop("labels")
    names = Map.keys(preview["details"] || %{})

    assert labels ==
             for({name, label} <- labelled(record.operation, names), do: [name, label])

    preview
  end

  defp labelled(operation, names),
    do: Prima.Operation.labelled(Sanctum.Catalog.words(operation), names)

  # The owner's standing allow of a write to `path` by the reagent
  # `acme.tables`, for the tincture `reference`.
  defp allowed_storage!(owner, reference, path) do
    "t:" <> tincture = reference
    line = "storage write " <> path

    {:ok, _row} =
      Sanctum.Questions.set(
        owner,
        "acme",
        "tables",
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: {:tincture, tincture}}
      )
  end

  # The owner shares the tincture `reference` with the audience `over`
  # names, everyone unless it says otherwise, under the proof the creation
  # asks. The creation's announcement is taken here; a line's, when there
  # is one, is left for the case.
  defp tincture_share!(owner, reference, over \\ %{}) do
    params = Map.merge(%{tincture: reference, audience: "everyone"}, over)
    {:ok, share} = TestContext.confirming(owner, &Shares.create(&1, params))
    id = share.id
    assert_received {:share, :created, %{share_id: ^id}}
    share
  end

  # A visit of the share by `visitor`: a live frame credential of theirs,
  # in their own athanor, naming the share, as a visit's frame holds one.
  defp visit!(visitor, share) do
    now = DateTime.utc_now()

    Arca.Repo.insert!(%Arca.Schemas.FrameCredential{
      id: Prima.UUID7.generate_id("frc"),
      athanor_id: visitor.athanor_id,
      user_id: visitor.user_id,
      publisher: "local",
      name: "dash",
      version: "1.0.0",
      version_digest: "sha256:" <> String.duplicate("e", 64),
      frame_id: "frm_#{uniq()}",
      source_kind: "session",
      source_id: "c2Vzc2lvbg",
      state: "active",
      purpose: "live",
      share_id: share.id,
      deadline: DateTime.add(now, 600, :second),
      inserted_at: now,
      updated_at: now
    })
  end

  defp frame_state(frame), do: Arca.Repo.get!(Arca.Schemas.FrameCredential, frame.id).state

  # The lines of a shared thread, oldest first, as `{author, kind, content, payload}`.
  defp lines(thread) do
    from(m in Arca.Schemas.Message,
      where: m.thread_id == ^thread.id,
      order_by: m.seq,
      select: {m.author, m.kind, m.content, m.payload}
    )
    |> Arca.Repo.all()
  end

  # The standing answer `answer` of the owner's for the reagent
  # `publisher` and `name`, written as a question's answer writes one.
  defp answered!(owner, publisher, name, answer) do
    {:ok, _row} =
      Arca.Questions.put_standing(
        Context.actor(owner),
        Map.merge(
          %{
            publisher: publisher,
            kind: "r",
            name: name,
            declaration_digest: String.duplicate("a", 64),
            caller: "any",
            effect: "allow",
            until: nil
          },
          answer
        ),
        verify: fn -> :ok end
      )

    :ok
  end

  defp revoke!(owner, share) do
    {:ok, _revoked} = Shares.revoke(owner, share.id, Map.take(share, [:audience, :thread_id]))
    id = share.id
    assert_received {:share, :revoked, %{share_id: ^id}}
    :ok
  end

  defp digest!(entry) do
    {:ok, digest} = Sanctum.VaultReader.binding_digest(entry)
    digest
  end

  defp request(url \\ @inside, method \\ "GET"), do: %{uri: URI.parse(url), method: method}

  # The need a reagent reads a shared key by, under the name `field`.
  defp need(field), do: %{provider: "example.com", fields: [field], scopes: [], attach: nil}

  # One attached request through `share`, chosen by the context's person,
  # its need reading the key under `field`.
  defp resolve(ctx, share, request \\ request(), field \\ "MARKET_KEY"),
    do: Shares.attach_value(ctx, share.id, ctx.user_id, request, {field, need(field)})

  # The share's day rows as its owner's athanor holds them, over today and
  # yesterday, so a case that crosses midnight still reads its own.
  defp usage!(owner, share) do
    {:ok, usage} = Arca.ShareUsage.usage(Context.actor(owner), share.id, 2)
    usage
  end

  # Each person's count of the share, and its total, over the same days.
  defp counts(owner, share) do
    %{people: people, totals: totals} = usage!(owner, share)

    by_person =
      Enum.reduce(people, %{}, fn row, acc ->
        Map.update(acc, row.user_id, row.count, &(&1 + row.count))
      end)

    %{people: by_person, total: totals |> Enum.map(& &1.count) |> Enum.sum()}
  end

  defp last_used(owner, entry) do
    {:ok, row} = Arca.VaultStorage.get(Context.actor(owner), entry.id)
    row.last_used_at
  end

  # The entry's last use cleared, so the next unseal shows.
  defp forget_use!(entry) do
    {1, _} =
      Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
        set: [last_used_at: nil]
      )

    :ok
  end

  # What a refusal leaves: no day row of the share, and the source never
  # unsealed, so its last use is still unset.
  defp untouched!(owner, share, entry) do
    assert usage!(owner, share) == %{people: [], totals: []}
    assert last_used(owner, entry) == nil
  end

  defp stored_share(owner, share) do
    {:ok, row} = Arca.Shares.get(Context.actor(owner), share.id)
    row
  end

  defp caps(owner, share) do
    row = stored_share(owner, share)
    {row.person_daily, row.total_daily}
  end

  # The person denied through the transition the door's deny runs.
  defp deny!(ctx) do
    {:ok, user} = Users.get(ctx.instance, ctx.user_id)
    {:ok, _denied} = Users.deny(ctx.instance, user)
    :ok
  end

  # A store that cannot answer the entry: its table renamed inside the
  # test's own sandbox transaction, so it rolls back with the test. A
  # rename, unlike a drop, is let past the shares' foreign key.
  @hide_vault_entries "ALTER TABLE vault_entries RENAME TO vault_entries_hidden"

  # What every preview of `ctx`'s change names besides its resource and
  # details: this home, the athanor by name and the operation.
  defp preview_frame(ctx, operation) do
    {:ok, home} = Prima.Identity.Encoding.canonical_home(Sanctum.private_address(ctx.instance))
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    %{"home" => home, "athanor" => athanor.name, "operation" => operation}
  end

  defp confirmation!(ctx, id) do
    {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(id))
    row
  end

  # ---------------------------------------------------------------------------
  # attach_value/5
  # ---------------------------------------------------------------------------

  describe "attach_value/5" do
    test "answers the one field the need reads, counts one use for the person and the " <>
           "total, and marks the entry used",
         %{terry: terry, alice: alice} do
      entry = key!(terry, %{fields: %{"KEY" => @secret, "ORG" => "org-1"}})
      share = share!(terry, entry)
      assert last_used(terry, entry) == nil

      assert {:ok, @secret} = resolve(alice, share, request(), "KEY")

      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert %DateTime{} = last_used(terry, entry)

      # Another need reads another field, and one reading a field the
      # entry does not hold does not fit it.
      assert {:ok, "org-1"} = resolve(alice, share, request(), "ORG")
      assert {:error, :entry_unfit} = resolve(alice, share, request(), "SECRET")
    end

    # The material is the owner's sealed document, cut short: it opens and
    # does not decode. The refusal is this module's own and carries none
    # of what opened, the field the projection maps or any other.
    test "material that opens and does not decode is refused unseal_failed, carrying none of " <>
           "it, and the use stands counted for the person",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      plaintext = ~s({"v":3,"fields":{"KEY":"#{@secret}","OTHER":"sk-unmapped-canary")
      aad = Sanctum.CipherAAD.vault_entry(terry.athanor_id, entry.id, entry.provider_hint)
      {:ok, sealed} = Sanctum.Cipher.encrypt(terry.instance, plaintext, aad)

      {1, _} =
        Arca.Repo.update_all(
          from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [sealed_payload: sealed]
        )

      assert {:error, :unseal_failed} = refusal = resolve(alice, share)
      refute inspect(refusal) =~ "sk-"
      refute inspect(refusal) =~ plaintext
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert last_used(terry, entry) == nil
    end

    test "a person who does not stand is refused, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)

      assert {:error, :anonymous_denied} =
               resolve(%{alice | authenticated: false}, share)

      :ok = deny!(alice)

      assert {:error, :denied} = resolve(alice, share)
      untouched!(terry, share, entry)
    end

    test "a share revoked, absent, to a thread the person is not in, or their own is not " <>
           "offered, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      traders = thread!(terry)
      threaded = key!(terry)
      to_traders = share!(terry, threaded, %{audience: "thread", thread_id: traders.id})
      revoked_entry = key!(terry)
      revoked = share!(terry, revoked_entry)
      :ok = revoke!(terry, revoked)
      own_entry = key!(terry)
      own = share!(terry, own_entry)

      for {ctx, share, entry} <- [
            {alice, revoked, revoked_entry},
            {alice, to_traders, threaded},
            {terry, own, own_entry}
          ] do
        assert {:error, :not_offered} = resolve(ctx, share), share.id
        untouched!(terry, share, entry)
      end

      absent = %{id: Prima.UUID7.generate_id("shr")}
      assert {:error, :not_offered} = resolve(alice, absent)
      assert last_used(terry, threaded) == nil
    end

    test "a source no longer active is refused with its status, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      {:ok, _} = Arca.VaultStorage.set_status(Context.actor(terry), entry.id, "needs_reauth")

      assert {:error, {:entry_unavailable, "needs_reauth"}} =
               resolve(alice, share)

      untouched!(terry, share, entry)
    end

    test "a request off the destination is refused by scheme, host, port, method or path, " <>
           "with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)

      for {url, method} <- [
            {"http://api.example.com/v1/quotes", "GET"},
            {"https://other.example.com/v1/quotes", "GET"},
            {"https://api.example.com:8443/v1/quotes", "GET"},
            {"https://api.example.com/v1/quotes", "POST"},
            {"https://api.example.com/v2/quotes", "GET"}
          ] do
        assert {:error, :destination_mismatch} =
                 resolve(alice, share, request(url, method)),
               "#{method} #{url}"
      end

      untouched!(terry, share, entry)
    end

    test "a cap that is reached refuses with the next midnight, with nothing more counted or " <>
           "unsealed",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 1})

      assert {:ok, @secret} = resolve(alice, share)
      :ok = forget_use!(entry)

      assert {:error, {:connection_cap, %DateTime{} = reset_at}} =
               resolve(alice, share)

      assert reset_at.time_zone == "Etc/UTC"
      assert DateTime.to_time(reset_at) == ~T[00:00:00.000000]
      assert DateTime.compare(reset_at, DateTime.utc_now()) == :gt
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert last_used(terry, entry) == nil
    end

    test "the first check that refuses answers, whatever a later one would",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 0})
      off = request("https://other.example.com/v1/quotes")

      assert {:error, {:connection_cap, _}} = resolve(alice, share)
      assert {:error, :destination_mismatch} = resolve(alice, share, off)

      {:ok, _} = Arca.VaultStorage.set_status(Context.actor(terry), entry.id, "needs_reauth")

      assert {:error, {:entry_unavailable, "needs_reauth"}} = resolve(alice, share, off)

      assert {:error, :not_offered} = resolve(terry, share, off)
      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The caps
  # ---------------------------------------------------------------------------

  describe "the caps" do
    test "absent caps are no limit: every use is admitted, and each is counted",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry)
      assert caps(terry, share) == {nil, nil}

      for _ <- 1..5, do: assert({:ok, @secret} = resolve(alice, share))
      for _ <- 1..3, do: assert({:ok, @secret} = resolve(bob, share))

      assert counts(terry, share) == %{
               people: %{alice.user_id => 5, bob.user_id => 3},
               total: 8
             }
    end

    test "a cap of 0, per person or in total, admits no use and counts nothing",
         %{terry: terry, alice: alice} do
      for cap <- [%{person_daily: 0}, %{total_daily: 0}] do
        entry = key!(terry)
        share = share!(terry, entry, cap)

        assert {:error, {:connection_cap, %DateTime{}}} = resolve(alice, share),
               inspect(cap)

        untouched!(terry, share, entry)
      end
    end

    test "a cap per person of N admits N uses a day for each person, one apart from another",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 2})

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(alice, share))
      assert {:error, {:connection_cap, _}} = resolve(alice, share)

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(bob, share))
      assert {:error, {:connection_cap, _}} = resolve(bob, share)

      assert counts(terry, share) == %{
               people: %{alice.user_id => 2, bob.user_id => 2},
               total: 4
             }
    end

    test "a total cap of N admits N uses a day between everyone, and holds beside a person's",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 2, total_daily: 3})

      for _ <- 1..2, do: assert({:ok, @secret} = resolve(alice, share))

      # Alice's own cap refuses her; the total still admits Bob, once.
      assert {:error, {:connection_cap, _}} = resolve(alice, share)
      assert {:ok, @secret} = resolve(bob, share)
      assert {:error, {:connection_cap, _}} = resolve(bob, share)

      assert counts(terry, share) == %{
               people: %{alice.user_id => 2, bob.user_id => 1},
               total: 3
             }
    end
  end

  # ---------------------------------------------------------------------------
  # Standing
  # ---------------------------------------------------------------------------

  describe "the owner's standing" do
    test "a denied owner's shares are revoked with them, so none is offered any more",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      shown = tincture_share!(terry, tincture!(terry))
      assert {:ok, [%{id: _}]} = Shares.offered(alice)
      :ok = deny!(terry)

      assert stored_share(terry, share).status == "revoked"
      assert stored_share(terry, shown).status == "revoked"
      assert {:error, :not_offered} = Shares.binding(alice, share.id)
      assert {:error, :not_offered} = resolve(alice, share)
      assert {:ok, []} = Shares.offered_with_use(alice)
      assert {:ok, []} = Shares.offered(alice)
      assert {:error, :not_offered} = Shares.visit(alice, shown.id)
      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # Discovery
  # ---------------------------------------------------------------------------

  describe "discovery" do
    test "a person seated in the thread is offered the share by its owner's name; leaving " <>
           "ends it and joining begins it, with nothing written to the share",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      entry = key!(terry)
      share = share!(terry, entry, %{audience: "thread", thread_id: traders.id})
      id = share.id

      shown =
        tincture_share!(terry, tincture!(terry), %{audience: "thread", thread_id: traders.id})

      tid = shown.id

      assert {:ok, %{id: ^id, owner: "Terry"} = view} = Shares.binding(alice, share.id)
      assert {:ok, [with_use]} = Shares.offered_with_use(alice)
      assert Map.drop(with_use, [:used_today, :person_daily]) == view
      assert {:ok, [%{id: ^tid, owner_name: "Terry"}]} = Shares.offered(alice)
      assert {:error, :not_offered} = Shares.binding(bob, share.id)
      assert {:ok, []} = Shares.offered_with_use(bob)
      assert {:ok, []} = Shares.offered(bob)
      before = stored_share(terry, share)

      :ok =
        SharedThreads.remove(terry.instance, terry.user_id, traders.id, user_id: alice.user_id)

      assert {:error, :not_offered} = Shares.binding(alice, share.id)
      assert {:ok, []} = Shares.offered_with_use(alice)
      assert {:ok, []} = Shares.offered(alice)
      assert {:error, :not_offered} = resolve(alice, share)
      untouched!(terry, share, entry)

      {:ok, :added} =
        SharedThreads.add(terry.instance, terry.user_id, traders.id, user_id: bob.user_id)

      assert {:ok, [%{id: ^id, owner: "Terry"}]} = Shares.offered_with_use(bob)
      assert {:ok, [%{id: ^tid, owner_name: "Terry"}]} = Shares.offered(bob)
      assert stored_share(terry, share) == before
    end

    test "a share to everyone is offered to every active person and never to its owner",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      share = share!(terry, key!(terry))
      id = share.id
      tid = tincture_share!(terry, tincture!(terry)).id

      for ctx <- [alice, bob] do
        assert {:ok, [%{id: ^id, owner: "Terry"}]} = Shares.offered_with_use(ctx)
        assert {:ok, [%{id: ^tid, owner_name: "Terry"}]} = Shares.offered(ctx)
        assert {:ok, %{id: ^id}} = Shares.binding(ctx, share.id)
      end

      assert {:ok, []} = Shares.offered_with_use(terry)
      assert {:ok, []} = Shares.offered(terry)
      assert {:error, :not_offered} = Shares.binding(terry, share.id)

      :ok = deny!(bob)
      assert {:error, :denied} = Shares.offered_with_use(bob)
      assert {:error, :denied} = Shares.offered(bob)
      assert {:error, :denied} = Shares.binding(bob, share.id)
    end

    test "binding/2 answers the source's facts and the digest derived from them, never a name " <>
           "or material",
         %{terry: terry, alice: alice} do
      entry = key!(terry, %{fields: %{"KEY" => @secret, "ORG" => "org-1"}})
      share = share!(terry, entry)
      derived = digest!(entry)

      # The stored digest is a cache: a column that drifted is not what a
      # use is held to.
      {1, _} =
        Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [binding_digest: "sha256:drifted-cache"]
        )

      assert {:ok, view} = Shares.binding(alice, share.id)

      assert view == %{
               id: share.id,
               owner: "Terry",
               audience: "everyone",
               thread_id: nil,
               kind: "api_key",
               provider_hint: "example.com",
               field_names: ["KEY", "ORG"],
               destination: Jason.decode!(entry.destination),
               binding_digest: derived,
               status: "active",
               attach_only: true
             }

      refute inspect(view) =~ entry.name
      refute inspect(view) =~ @secret
      assert {:ok, [with_use]} = Shares.offered_with_use(alice)
      assert Map.drop(with_use, [:used_today, :person_daily]) == view
      assert last_used(terry, entry) == nil
    end

    test "offered_with_use answers each share with the person's own count today, and no one " <>
           "else's",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry, %{person_daily: 25})

      for _ <- 1..2, do: {:ok, @secret} = resolve(alice, share)
      {:ok, @secret} = resolve(bob, share)

      # Each person's own count, and the most a person may use it in a day.
      {:ok, view} = Shares.binding(alice, share.id)

      assert {:ok, [Map.merge(view, %{used_today: 2, person_daily: 25})]} ==
               Shares.offered_with_use(alice)

      assert {:ok, [Map.merge(view, %{used_today: 1, person_daily: 25})]} ==
               Shares.offered_with_use(bob)
    end

    test "an unauthenticated caller, and one no person row names, is offered nothing and binds and " <>
           "resolves nothing",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      unauthenticated = %{alice | authenticated: false}
      stranger = %{alice | user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix())}

      for {ctx, refusal} <- [{unauthenticated, :anonymous_denied}, {stranger, :denied}] do
        assert {:error, ^refusal} = Shares.offered(ctx)
        assert {:error, ^refusal} = Shares.offered_with_use(ctx)
        assert {:error, ^refusal} = Shares.binding(ctx, share.id)
        assert {:error, ^refusal} = resolve(ctx, share)
      end

      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The unseal
  # ---------------------------------------------------------------------------

  describe "the unseal" do
    test "runs under the owner's athanor: the recipient's own context never reads the source",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      digest = digest!(entry)

      for entry_id <- [entry.id, share.id] do
        assert {:error, :not_found} =
                 Sanctum.VaultReader.load_and_unseal(alice, %{
                   entry_id: entry_id,
                   binding_digest: digest
                 })
      end

      assert last_used(terry, entry) == nil
      assert {:ok, @secret} = resolve(alice, share)
    end
  end

  # ---------------------------------------------------------------------------
  # A damaged source
  # ---------------------------------------------------------------------------

  describe "a damaged source" do
    # No write makes one: a share is made only of an attach-only entry of a
    # shareable kind, and a shared entry is never rebound disclosed. So the
    # row is damaged in the store itself.
    test "of a kind no share offers, or disclosed, is offered to no one and refused where it " <>
           "would be bound or resolved, with nothing counted or unsealed",
         %{terry: terry, alice: alice} do
      for damage <- [[kind: "oauth"], [attach_only: false]] do
        entry = key!(terry)
        share = share!(terry, entry)

        {1, _} =
          Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
            set: damage
          )

        assert {:ok, []} = Shares.offered_with_use(alice), inspect(damage)
        assert {:error, :corrupt} = Shares.binding(alice, share.id)
        assert {:error, :corrupt} = resolve(alice, share)
        untouched!(terry, share, entry)
      end
    end

    @tag :capture_log
    test "a field-name column that does not decode reads as none, and serves no need",
         %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      approved = digest!(entry)
      assert {:ok, %{field_names: ["KEY"]}} = Shares.binding(alice, share.id)

      for damaged <- ["not json", ~s({"KEY":true}), ~s("KEY")] do
        {1, _} =
          Arca.Repo.update_all(from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
            set: [field_names: damaged]
          )

        assert {:ok, %{field_names: [], binding_digest: moved}} = Shares.binding(alice, share.id),
               damaged

        refute moved == approved
        assert {:ok, [%{field_names: []}]} = Shares.offered_with_use(alice)
        assert {:error, :entry_unfit} = resolve(alice, share)
      end

      untouched!(terry, share, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # The owner's verbs
  # ---------------------------------------------------------------------------

  describe "the owner's verbs" do
    test "are made from the owner's own athanor alone, with nothing written",
         %{terry: terry} do
      # A context of Terry's naming an athanor not their own.
      {:ok, traders} =
        Athanors.create(terry.instance, %{
          name: "Traders",
          slug: "traders-#{uniq()}",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: "system"
        })

      entry = key!(terry)
      share = share!(terry, entry)
      elsewhere = %{terry | athanor_id: traders.id}
      ids = %{share_id: share.id}

      for answer <- [
            Shares.create(elsewhere, %{entry_id: entry.id, audience: "everyone"}),
            Shares.list(elsewhere),
            Shares.usage(elsewhere, share.id, 1),
            Shares.set_audience(
              elsewhere,
              Map.merge(ids, %{audience: "everyone", expected: @everyone})
            ),
            Shares.set_caps(elsewhere, Map.put(ids, :person_daily, 1)),
            Shares.revoke(elsewhere, share.id, Map.take(share, [:audience, :thread_id]))
          ] do
        assert answer == {:error, :not_own_athanor}
      end

      assert {:ok, [%{id: id, status: "active", person_daily: nil}]} = Shares.list(terry)
      assert id == share.id
      refute_received {:share, _, _}
    end

    test "a creation asks the credential_sharing confirmation, writes nothing without its " <>
           "proof, and the share exists with it",
         %{terry: terry} do
      entry = key!(terry)
      params = %{entry_id: entry.id, audience: "everyone", person_daily: 5}

      assert {:error, {:confirmation_required, %{id: id, operation: "share.create"}}} =
               Shares.create(terry, params)

      record = confirmation!(terry, id)
      assert {record.operation, record.action} == {"share.create", "credential_sharing"}
      assert {:ok, []} = Shares.list(terry)
      refute_received {:share, _, _}

      assert {:ok, share} = TestContext.confirming(terry, &Shares.create(&1, params))
      assert {:ok, [listed]} = Shares.list(terry)

      assert listed == %{
               id: share.id,
               entry_id: entry.id,
               tincture: nil,
               link: nil,
               audience: "everyone",
               thread_id: nil,
               person_daily: 5,
               total_daily: nil,
               status: "active",
               used_today: 0,
               created_at: listed.created_at
             }

      assert %DateTime{} = listed.created_at
    end

    test "an entry no share may offer, and a second share to one audience, are refused before " <>
           "any confirmation is asked, with nothing written",
         %{terry: terry, alice: alice} do
      disclosed = key!(terry, %{disclose: true})

      oauth =
        key!(terry, %{
          kind: "oauth",
          provider_hint: "google",
          fields: %{},
          oauth: %{"access_token" => "ya29.share"},
          oauth_scopes: ["scope.a"]
        })

      incomplete =
        key!(terry, %{destination: %{"hosts" => ["api.example.com"], "methods" => ["GET"]}})

      shared = key!(terry)
      first = share!(terry, shared)

      for {entry, refusal} <- [
            {disclosed, :disclosed_not_shareable},
            {oauth, :kind_not_shareable},
            {incomplete, :destination_incomplete},
            {shared, :already_shared}
          ] do
        assert {:error, ^refusal} =
                 Shares.create(terry, %{entry_id: entry.id, audience: "everyone"}),
               inspect(refusal)
      end

      # An entry the owner's athanor does not hold is not found, as early.
      for entry_id <- [key!(alice).id, Prima.UUID7.generate_id("vlt")] do
        assert {:error, :not_found} =
                 Shares.create(terry, %{entry_id: entry_id, audience: "everyone"})
      end

      assert {:ok, [%{id: id}]} = Shares.list(terry)
      assert id == first.id
      refute_received {:share, _, _}
    end

    test "set_audience compares the audience its caller saw, and a widening alone asks the " <>
           "confirmation",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      desk = thread!(terry, [bob])
      share = share!(terry, key!(terry), %{audience: "thread", thread_id: traders.id})
      id = share.id
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_desk = %{audience: "thread", thread_id: desk.id}

      move = fn ctx, to, expected ->
        Shares.set_audience(ctx, Map.merge(%{share_id: id, expected: expected}, to))
      end

      # The caller saw another audience: a conflict, nothing asked or written.
      assert {:error, {:conflict, _sentence}} = move.(terry, @everyone, @everyone)
      assert {:ok, %{direction: :unchanged}} = move.(terry, to_traders, to_traders)
      refute_received {:share, _, _}

      # Thread to everyone, and thread to another thread, widen: each asks.
      for to <- [@everyone, to_desk] do
        assert {:error, {:confirmation_required, %{id: secret, operation: "share.set_audience"}}} =
                 move.(terry, to, to_traders)

        assert confirmation!(terry, secret).action == "credential_sharing"
      end

      assert %{audience: "thread", thread_id: thread_id} = stored_share(terry, share)
      assert thread_id == traders.id
      refute_received {:share, _, _}

      assert {:ok, %{direction: :moved}} =
               TestContext.confirming(terry, &move.(&1, to_desk, to_traders))

      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, [%{id: ^id}]} = Shares.offered_with_use(bob)
      assert {:ok, []} = Shares.offered_with_use(alice)

      assert {:ok, %{direction: :wider}} =
               TestContext.confirming(terry, &move.(&1, @everyone, to_desk))

      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, [%{id: ^id}]} = Shares.offered_with_use(alice)

      # Everyone to a thread narrows: the session alone.
      assert {:ok, %{direction: :narrower}} = move.(terry, to_traders, @everyone)
      assert_received {:share, :audience, %{share_id: ^id}}
      assert {:ok, []} = Shares.offered_with_use(bob)
      assert {:ok, [%{id: ^id}]} = Shares.offered_with_use(alice)
    end

    # What a person reads before proving a sharing is the sharing itself,
    # never a value: the entry it offers or the share it moves, the
    # audience it becomes and the caps it sets.
    test "a credential_sharing confirmation's preview names the sharing it confirms, never a " <>
           "value or a person's id",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      entry = key!(terry)
      to_traders = %{audience: "thread", thread_id: traders.id}

      assert {:error, {:confirmation_required, %{id: created}}} =
               Shares.create(terry, Map.merge(%{entry_id: entry.id, person_daily: 5}, to_traders))

      shared = key!(terry)
      share = share!(terry, shared, to_traders)

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      for {secret, operation, resource, details} <- [
            {created, "share.create", entry.name,
             %{
               "chat" => "#{traders.title}, with Alice, made #{day(traders)}",
               "person_daily" => "5",
               "total_daily" => "no limit",
               "warnings" => [
                 "You are responsible for following the provider's terms when sharing this entry.",
                 "What recipients send reaches the provider as you.",
                 "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
               ]
             }},
            # A widening names the shared entry as its person sees it, and
            # says who may use it now, who will, and that more people will.
            {widened, "share.set_audience", shared.name, widened(traders)}
          ] do
        record = confirmation!(terry, secret)
        assert record.action == "credential_sharing"

        assert shown(record) ==
                 Map.merge(preview_frame(terry, operation), %{
                   "resource" => resource,
                   "details" => details
                 })

        refute record.preview =~ @secret
        refute record.preview =~ alice.user_id
      end

      refute_received {:share, _, _}
    end

    test "a widening whose entry cannot be read names nothing, never the share's id",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      to_traders = %{audience: "thread", thread_id: traders.id}
      share = share!(terry, key!(terry), to_traders)
      Arca.Repo.query!(@hide_vault_entries)

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      assert shown(confirmation!(terry, widened)) ==
               Map.put(preview_frame(terry, "share.set_audience"), "details", widened(traders))
    end

    test "a widening whose entry's name the preview cannot hold names nothing, and is asked",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      to_traders = %{audience: "thread", thread_id: traders.id}
      entry = key!(terry)
      share = share!(terry, entry, to_traders)

      {1, _} =
        Arca.Repo.update_all(
          from(v in Arca.Schemas.VaultEntry, where: v.id == ^entry.id),
          set: [name: "Work\nkey"]
        )

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      assert shown(confirmation!(terry, widened)) ==
               Map.put(preview_frame(terry, "share.set_audience"), "details", widened(traders))
    end

    test "a widening proven over one audience is a conflict at its repeat once the audience " <>
           "moved, with nothing more written and the proof not spent",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      desk = thread!(terry)
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_desk = %{audience: "thread", thread_id: desk.id}
      share = share!(terry, key!(terry), to_traders)
      widening = %{share_id: share.id, audience: "everyone", thread_id: nil, expected: to_traders}

      # Before the proof's repeat, another of the owner's sessions moves the
      # share to another thread. The repeat is the proven request itself,
      # the audience it was decided against included.
      answer =
        TestContext.confirming(terry, fn ctx ->
          if ctx.confirmation_id do
            send(self(), {:proof, ctx.confirmation_id})

            {:ok, _moved} =
              Arca.Shares.set_audience(Context.actor(terry), share.id, to_traders, to_desk)
          end

          Shares.set_audience(ctx, widening)
        end)

      assert {:error, {:conflict, _sentence}} = answer
      assert %{audience: "thread", thread_id: thread_id} = stored_share(terry, share)
      assert thread_id == desk.id
      refute_received {:share, :audience, _}

      # The conflict came before the proof was asked for: it is not spent on
      # a change that was not made.
      assert_received {:proof, secret}
      assert confirmation!(terry, secret).state == "confirmed"
    end

    test "set_audience without the audience its caller saw, or with one that does not read, " <>
           "is refused before the share is read, with nothing written",
         %{terry: terry} do
      share = share!(terry, key!(terry))
      absent = Prima.UUID7.generate_id("shr")

      for id <- [share.id, absent],
          expected <- [
            :absent,
            nil,
            "everyone",
            [audience: "everyone", thread_id: nil],
            %{},
            %{audience: "anyone", thread_id: nil},
            %{audience: "thread", thread_id: nil},
            %{audience: "everyone", thread_id: "sth_other"}
          ] do
        params = %{share_id: id, audience: "everyone", thread_id: nil}
        params = if expected == :absent, do: params, else: Map.put(params, :expected, expected)

        assert {:error, :invalid_expected} = Shares.set_audience(terry, params),
               inspect({id, expected})
      end

      assert %{audience: "everyone", thread_id: nil} = stored_share(terry, share)
      refute_received {:share, _, _}
    end

    test "set_caps writes both caps together, each absent for no limit",
         %{terry: terry} do
      share = share!(terry, key!(terry))
      id = share.id

      assert {:ok, :changed} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 2, total_daily: 5})

      assert caps(terry, share) == {2, 5}

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id, person_daily: 3})
      assert caps(terry, share) == {3, nil}

      assert {:ok, :unchanged} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 3, total_daily: nil})

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id})
      assert caps(terry, share) == {nil, nil}

      for bad <- [-1, "1", 1.0, Arca.Schemas.Share.max_cap() + 1] do
        assert {:error, :invalid_caps} = Shares.set_caps(terry, %{share_id: id, total_daily: bad})
      end

      assert {:ok, [%{person_daily: nil, total_daily: nil}]} = Shares.list(terry)

      for _ <- 1..3, do: assert_received({:share, :caps, %{share_id: ^id}})
      refute_received {:share, _, _}
    end

    test "a revoke refuses the next use through the share", %{terry: terry, alice: alice} do
      entry = key!(terry)
      share = share!(terry, entry)
      assert {:ok, @secret} = resolve(alice, share)

      assert {:ok, _revoked} =
               Shares.revoke(terry, share.id, Map.take(share, [:audience, :thread_id]))

      assert {:error, :not_offered} = resolve(alice, share)
      assert counts(terry, share) == %{people: %{alice.user_id => 1}, total: 1}
      assert {:ok, [%{id: id, status: "revoked"}]} = Shares.list(terry)
      assert id == share.id
    end

    test "list shows each share with today's total, and usage names each person who used it " <>
           "with their count",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      entry = key!(terry)
      share = share!(terry, entry)
      other = share!(terry, key!(terry))

      for _ <- 1..2, do: {:ok, @secret} = resolve(alice, share)
      {:ok, @secret} = resolve(bob, share)

      assert {:ok, listed} = Shares.list(terry)
      assert Enum.map(listed, &{&1.id, &1.used_today}) == [{share.id, 3}, {other.id, 0}]

      assert {:ok, %{people: people, totals: [%{day: day, count: 3}]}} =
               Shares.usage(terry, share.id, 1)

      assert Enum.sort_by(people, & &1.user_id) ==
               Enum.sort_by(
                 [
                   %{user_id: alice.user_id, display_name: "Alice", day: day, count: 2},
                   %{user_id: bob.user_id, display_name: "Bob", day: day, count: 1}
                 ],
                 & &1.user_id
               )

      assert {:ok, %{people: [], totals: []}} = Shares.usage(terry, other.id, 1)
    end

    test "usage refuses days outside the kept window, and a share of another athanor",
         %{terry: terry, alice: alice} do
      share = share!(terry, key!(terry))

      for days <- [0, -1, Arca.ShareUsage.kept_days() + 1, "1", nil] do
        assert {:error, :invalid_days} = Shares.usage(terry, share.id, days), inspect(days)
      end

      assert {:ok, %{people: [], totals: []}} =
               Shares.usage(terry, share.id, Arca.ShareUsage.kept_days())

      assert {:error, :not_found} = Shares.usage(alice, share.id, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # Announcements
  # ---------------------------------------------------------------------------

  describe "announcements" do
    test "each write announces once its share, its kind and who acted; a refused or " <>
           "unchanged write announces nothing",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      entry = key!(terry)
      params = %{entry_id: entry.id, audience: "everyone"}
      {:ok, share} = TestContext.confirming(terry, &Shares.create(&1, params))
      id = share.id

      assert {:ok, :changed} = Shares.set_caps(terry, %{share_id: id, person_daily: 1})

      assert {:ok, %{direction: :narrower}} =
               Shares.set_audience(terry, %{
                 share_id: id,
                 audience: "thread",
                 thread_id: traders.id,
                 expected: @everyone
               })

      assert {:ok, _revoked} =
               Shares.revoke(terry, id, %{audience: "thread", thread_id: traders.id})

      for kind <- [:created, :caps, :audience, :revoked] do
        assert_received {:share, ^kind, metadata}

        assert metadata == %{
                 instance: terry.instance,
                 share_id: id,
                 kind: kind,
                 user_id: terry.user_id
               }
      end

      refute_received {:share, _, _}

      # A refused or an unchanged write says nothing.
      live_entry = key!(terry)
      live = share!(terry, live_entry)
      seen = %{share_id: live.id, audience: "everyone", thread_id: nil, expected: @everyone}
      to_traders = %{audience: "thread", thread_id: traders.id}

      assert {:error, :already_shared} =
               TestContext.confirming(
                 terry,
                 &Shares.create(&1, %{params | entry_id: live_entry.id})
               )

      assert {:error, {:confirmation_required, _}} =
               Shares.create(terry, %{params | entry_id: key!(terry).id})

      assert {:ok, :unchanged} = Shares.set_caps(terry, %{share_id: live.id})
      assert {:ok, %{direction: :unchanged}} = Shares.set_audience(terry, seen)
      assert {:error, {:conflict, _}} = Shares.set_audience(terry, %{seen | expected: to_traders})

      assert {:error, {:share_unavailable, "revoked"}} =
               Shares.set_caps(terry, %{share_id: id, person_daily: 2})

      refute_received {:share, _, _}
    end
  end

  # ---------------------------------------------------------------------------
  # A tincture's share
  # ---------------------------------------------------------------------------

  # Whether the share admits the person now, read in a transaction of its
  # own as a caller's step reads it.
  defp admits?(share, ctx) do
    {:ok, admits} =
      Arca.Instance.bind(ctx.instance, fn ->
        Arca.Repo.locking_transaction(fn -> Arca.Shares.admits?(share.id, ctx.user_id) end)
      end)

    admits
  end

  # Worded as what happened then, by its owner: a revoke writes no line,
  # so none stays saying the tincture is shared now.
  defp line_words(ctx, reference, share) do
    "t:local." <> name = reference

    Sanctum.Tenancy.Users.public_name(ctx.instance, ctx.user_id) <>
      " shared " <> name <> " here: " <> Shares.link(ctx.instance, share.id)
  end

  # Closes the thread inside the transaction that inserts its line, at
  # that insert, once: the shared thread's one insert then refuses, and
  # the transaction rolls back with everything it wrote.
  @doc false
  def close_at_line(_event, _measurements, %{source: "messages", query: query}, {test, thread_id}) do
    if self() == test and query =~ "INSERT" and not Process.get(:closed_at_line, false) do
      Process.put(:closed_at_line, true)

      Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread_id),
        set: [archived_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  def close_at_line(_event, _measurements, _metadata, _config), do: :ok

  describe "a tincture's share" do
    test "admits a seat of its thread and no one outside it, and after a revoke no one; " <>
           "its owner visits their own; offered/1 answers it by its owner's name",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      reference = tincture!(terry)
      "t:local." <> name = reference
      share = tincture_share!(terry, reference, %{audience: "thread", thread_id: traders.id})
      wide = tincture_share!(terry, tincture!(terry))

      assert admits?(share, alice)
      refute admits?(share, bob)
      assert admits?(wide, bob)

      assert {:ok, %{share: %{id: id}, owner: owner, publisher: "local", name: ^name}} =
               Shares.visit(alice, share.id)

      assert id == share.id
      assert {owner.athanor_id, owner.user_id} == {terry.athanor_id, terry.user_id}
      assert {:error, :not_offered} = Shares.visit(bob, share.id)
      assert {:own, %{publisher: "local", name: ^name}} = Shares.visit(terry, share.id)

      # A tincture's share binds no key.
      assert {:error, :not_offered} = Shares.binding(alice, share.id)
      assert {:ok, []} = Shares.offered_with_use(alice)

      thread_id = traders.id

      assert {:ok, offered} = Shares.offered(alice)

      assert Enum.sort_by(offered, & &1.id) ==
               Enum.sort_by(
                 [
                   %{
                     id: share.id,
                     publisher: "local",
                     name: name,
                     owner_name: "Terry",
                     audience: "thread",
                     thread_id: thread_id
                   },
                   %{
                     id: wide.id,
                     publisher: "local",
                     name: String.replace_prefix(wide.tincture, "t:local.", ""),
                     owner_name: "Terry",
                     audience: "everyone",
                     thread_id: nil
                   }
                 ],
                 & &1.id
               )

      wide_id = wide.id
      assert {:ok, [%{id: ^wide_id}]} = Shares.offered(bob)
      assert {:ok, []} = Shares.offered(terry)

      :ok = revoke!(terry, share)
      refute admits?(share, alice)
      assert {:error, :not_offered} = Shares.visit(alice, share.id)
      assert {:ok, [%{id: ^wide_id}]} = Shares.offered(alice)
    end

    test "is made of a tincture of the owner's own athanor alone: another's is not found, " <>
           "at the store as above it, with nothing written",
         %{terry: terry, alice: alice} do
      "t:local." <> name = reference = tincture!(alice)

      assert {:error, :not_found} =
               TestContext.confirming(
                 terry,
                 &Shares.create(&1, %{tincture: reference, audience: "everyone"})
               )

      # The store reads the tincture's row itself, under its locks.
      assert {:error, :not_found} =
               Arca.Shares.create(
                 Context.actor(terry),
                 %{publisher: "local", name: name, audience: "everyone"},
                 verify: fn -> :ok end
               )

      assert {:ok, []} = Shares.list(terry)
      refute_received {:share, _, _}

      for bad <- ["t:local." <> name <> ":1.0.0", "r:local." <> name, "dash"] do
        assert {:error, :invalid_tincture} =
                 Shares.create(alice, %{tincture: bad, audience: "everyone"}),
               bad
      end
    end

    test "the store takes a share's id of its own form alone, refuses a line with no id and " <>
           "an id a share already holds, each with nothing written",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      actor = Context.actor(terry)
      "t:local." <> first = tincture!(terry)
      "t:local." <> second = tincture!(terry)
      before = lines(traders)
      ok = fn -> :ok end

      to_traders = fn name ->
        %{publisher: "local", name: name, audience: "thread", thread_id: traders.id}
      end

      # An id not of the share's form.
      for bad <- [Prima.UUID7.generate_id("vlt"), "shr_not-an-id", 7] do
        assert {:error, {:invalid, %{id: _}}} =
                 Arca.Shares.create(actor, Map.put(to_traders.(first), :id, bad),
                   verify: ok,
                   line: "words"
                 ),
               inspect(bad)
      end

      # A line with no id handed in names no share.
      assert {:error, {:invalid, %{id: _}}} =
               Arca.Shares.create(actor, to_traders.(first), verify: ok, line: "words")

      assert {:ok, []} = Shares.list(terry)
      assert lines(traders) == before

      # The primary key refuses a second use of one id.
      id = Prima.UUID7.generate_id("shr")

      assert {:ok, %{id: ^id, line_thread: thread_id}} =
               Arca.Shares.create(actor, Map.put(to_traders.(first), :id, id),
                 verify: ok,
                 line: "first"
               )

      assert thread_id == traders.id

      assert {:error, {:invalid, %{id: ["is already a share's"]}}} =
               Arca.Shares.create(actor, Map.put(to_traders.(second), :id, id),
                 verify: ok,
                 line: "second"
               )

      assert {:ok, [%{id: ^id}]} = Shares.list(terry)
      assert lines(traders) == before ++ [{terry.user_id, "text", "first", nil}]
    end

    test "its card lists the reagents its manifest names and the owner's standing answers " <>
           "for them by kind, never a value, and says what a visit spends and opens",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      key = key!(terry, %{fields: %{"key" => @secret}})
      disclosed = key!(terry, %{fields: %{"key" => @secret}, disclose: true})
      reference = tincture!(terry, ["r:acme.weather", %{"ref" => "r:acme.tables"}])
      "t:local." <> name = reference
      reagent!(terry, "acme", "weather", @key_need)
      reagent!(terry, "acme", "tables", @key_need)
      visits = &for_visits!(terry, reference, "acme", &1, &2)

      # Given before the share, as a visit's run reads them: each kind;
      # and, for no visit, an answer for any caller, one for another
      # caller, and one for a reagent the manifest does not name.
      visits.("weather", %{line: "http api.weather.example"})
      visits.("weather", %{line: "credential key api.example.com", vault_entry_id: key.id})
      visits.("tables", %{line: "storage write tables/*"})
      visits.("tables", %{line: "http ads.example", effect: "deny"})
      visits.("tables", %{line: "http anyone.example", caller: "any"})
      visits.("tables", %{line: "http elsewhere.example", caller: "device:d1"})
      answered!(terry, "acme", "other", %{line: "http other.example"})

      to_traders = %{audience: "thread", thread_id: traders.id}

      assert {:error, {:confirmation_required, %{id: created}}} =
               Shares.create(
                 terry,
                 Map.merge(%{tincture: reference, person_daily: 5}, to_traders)
               )

      share = tincture_share!(terry, reference, to_traders)
      assert_received {:posted, _thread}

      # Given after the share: the widening's card shows it.
      visits.("tables", %{line: "secret key", vault_entry_id: disclosed.id})

      assert {:error, {:confirmation_required, %{id: widened}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "everyone",
                 thread_id: nil,
                 expected: to_traders
               })

      warnings = [
        "Whoever visits it runs it as you, in your athanor, on your answers, keys and budget.",
        "An always you give later serves every visitor too.",
        "Its state, used by your window alone until now, opens to its visitors: they see it, change it and see who wrote each key.",
        "You can revoke the share at any time."
      ]

      card = %{
        "reagents" => ["r:acme.weather", "r:acme.tables"],
        "addresses" => ["api.weather.example", "ads.example (always refused)"],
        "keys" => ["key for api.example.com: " <> key.name],
        "storage" => ["write tables/*"],
        "warnings" => warnings
      }

      for {id, operation, details} <- [
            {created, "share.create",
             Map.merge(card, %{
               "chat" => "#{traders.title}, with Alice, made #{day(traders)}",
               "person_daily" => "5",
               "total_daily" => "no limit"
             })},
            {widened, "share.set_audience",
             Map.merge(card, widened(traders))
             |> Map.merge(%{
               "secrets" => ["key: " <> disclosed.name],
               # Its share was made: a visit may have used its state since.
               "warnings" =>
                 List.replace_at(
                   warnings,
                   2,
                   "Its state opens to its visitors: they see it, change it and see who wrote each key."
                 )
             })}
          ] do
        record = confirmation!(terry, id)
        assert record.action == "credential_sharing"

        assert shown(record) ==
                 Map.merge(preview_frame(terry, operation), %{
                   "resource" => name,
                   "details" => details
                 })

        refute record.preview =~ @secret
        refute record.preview =~ "anyone.example"
        refute record.preview =~ "elsewhere.example"
        refute record.preview =~ "other.example"
      end
    end

    # Every item of a card is shown or the share is not asked: nothing is
    # counted in place of being shown.
    test "as many answers of a kind as a confirmation shows are each shown, and one more asks nothing",
         %{terry: terry} do
      reference = tincture!(terry, ["r:acme.weather"])
      reagent!(terry, "acme", "weather")
      ask = fn -> Shares.create(terry, %{tincture: reference, audience: "everyone"}) end

      answer =
        &for_visits!(terry, reference, "acme", "weather", %{line: "http host#{&1}.example"})

      for n <- 101..164, do: answer.(n)

      assert {:error, {:confirmation_required, %{id: id}}} = ask.()
      %{"details" => details} = Jason.decode!(confirmation!(terry, id).preview)
      assert Enum.sort(details["addresses"]) == for(n <- 101..164, do: "host#{n}.example")

      answer.(165)
      assert {:error, %Prima.Refusal{reason: {:too_long, "addresses"}}} = ask.()
    end

    # A chat of any size is named within the preview's bound, and never
    # drops its people silently: the latest seated by name, then how many
    # more, so two chats that differ in a late member read apart.
    test "a large chat's name gives its latest people and how many more, within the " <>
           "preview's bound, so two that differ in a late member read apart",
         %{terry: terry} do
      long = String.duplicate("a long name of a member ", 6)
      common = for n <- 1..42, do: person!("#{n} #{long}")
      [mira, pell] = for name <- ["Mira", "Pell"], do: studio!(terry, common ++ [person!(name)])

      [named_mira, named_pell] =
        for chat <- [mira, pell] do
          name = chat_card!(terry, chat)
          assert byte_size(name) <= Prima.Confirmation.Preview.max_text()
          assert name =~ ~r/ and 35 more, made #{day(chat)}$/
          name
        end

      assert named_mira =~ ~r/^Studio, with Mira, 42 /
      assert named_pell =~ ~r/^Studio, with Pell, 42 /

      assert {:ok, chats} = Shares.chats(terry)
      named = Map.new(chats, &{&1.id, &1.name})
      assert {named[mira.id], named[pell.id]} == {named_mira, named_pell}
    end

    # The card is what the owner agrees to: a person seated while it is
    # open changes what it reads, so the proof asks again, in a chat of any
    # size.
    test "a person seated while a share's card is open makes it ask again, in a large chat " <>
           "and in a small one",
         %{terry: terry, alice: alice} do
      reference = tincture!(terry)
      large = for n <- 1..42, do: person!("member #{n} of a large community of people")

      for people <- [large, [alice]] do
        chat = studio!(terry, people)
        args = %{tincture: reference, audience: "thread", thread_id: chat.id}
        assert {:error, {:confirmation_required, %{id: open}}} = Shares.create(terry, args)
        newcomer = person!("Pell")

        {:ok, :added} =
          SharedThreads.add(terry.instance, terry.user_id, chat.id, user_id: newcomer.user_id)

        TestContext.prove!(terry, open)

        assert {:error, {:confirmation_required, %{id: again}}} =
                 Shares.create(%{terry | confirmation_id: open}, args)

        assert "Studio, with Pell" <> _ =
                 Jason.decode!(confirmation!(terry, again).preview)["details"]["chat"]

        assert {:ok, []} = Shares.list(terry)
      end
    end

    # The owner's confirm on the card is the share: one into a chat names
    # the chat as its owner reads it, a pair by its other person, a chat
    # with people by its title, its other people and the day it was made,
    # so two chats of one title never show one card; the sharing sheet
    # offers each chat by the same name.
    test "a share into a chat names the chat on its card as its owner reads it, a pair by " <>
           "its other person, a chat with people by its title, its people and its day, as " <>
           "the sheet offers it; a move names the chat it moves to",
         %{terry: terry, alice: alice} do
      reference = tincture!(terry)
      traders = thread!(terry, [alice])
      bob = person!("Bob")
      {:ok, bakers} = SharedThreads.create(terry.instance, terry.user_id, traders.title)

      {:ok, :added} =
        SharedThreads.add(terry.instance, terry.user_id, bakers.id, user_id: bob.user_id)

      {:ok, :added} =
        SharedThreads.add(terry.instance, terry.user_id, bakers.id, user_id: alice.user_id)

      for person <- [terry.user_id, alice.user_id],
          do: Sanctum.Test.People.admit!(person, terry.instance)

      {:ok, pair} = SharedThreads.pair(terry.instance, terry.user_id, alice.user_id)

      card = fn thread ->
        assert {:error, {:confirmation_required, %{id: id}}} =
                 Shares.create(terry, %{
                   tincture: reference,
                   audience: "thread",
                   thread_id: thread.id
                 })

        Jason.decode!(confirmation!(terry, id).preview)["details"]
      end

      named = %{
        traders.id => "#{traders.title}, with Alice, made #{day(traders)}",
        bakers.id => "#{traders.title}, with Alice and Bob, made #{day(bakers)}",
        pair.id => "Alice"
      }

      assert %{"chat" => chat} = card.(traders)
      refute Map.has_key?(card.(traders), "audience")
      assert chat == named[traders.id]
      assert card.(bakers)["chat"] == named[bakers.id]
      assert card.(pair)["chat"] == "Alice"
      refute card.(traders) == card.(bakers)

      assert {:ok, chats} = Shares.chats(terry)
      assert Map.new(chats, &{&1.id, &1.name}) == named

      to_traders = %{audience: "thread", thread_id: traders.id}
      share = tincture_share!(terry, reference, to_traders)

      assert {:error, {:confirmation_required, %{id: moved}}} =
               Shares.set_audience(terry, %{
                 share_id: share.id,
                 audience: "thread",
                 thread_id: bakers.id,
                 expected: to_traders
               })

      assert %{"direction" => "moved to another chat", "from" => from, "to" => to} =
               Jason.decode!(confirmation!(terry, moved).preview)["details"]

      assert {from, to} == {"the chat " <> named[traders.id], "the chat " <> named[bakers.id]}
    end

    # A share's card is shown whole where it is confirmed or the share is
    # not asked, and the refusal says where what is stored is shortened:
    # each way out, taken, asks the share.
    test "a long answer is shown whole, never cut", %{terry: terry} do
      reference = tincture!(terry, ["r:acme.tables"])
      reagent!(terry, "acme", "tables")
      path = Enum.join(List.duplicate(String.duplicate("a", 203), 5), "/")
      assert byte_size("write " <> path) == 1_025
      allowed_storage!(terry, reference, path)

      assert {:error, {:confirmation_required, %{id: id}}} =
               Shares.create(terry, %{tincture: reference, audience: "everyone"})

      assert %{"details" => %{"storage" => [shown]}} =
               Jason.decode!(confirmation!(terry, id).preview)

      assert shown == "write " <> path
    end

    test "a share whose card is too long to show whole is refused, shares nothing, and is asked " <>
           "once its owner removes answers as it says",
         %{terry: terry} do
      reference = tincture!(terry, ["r:acme.tables"])
      reagent!(terry, "acme", "tables")
      folder = Enum.join(List.duplicate(String.duplicate("a", 200), 2), "/") <> "/"

      allow = fn ->
        for n <- 1000..1063, do: allowed_storage!(terry, reference, folder <> "#{n}")
      end

      allow.()
      refused = assert_shortened(terry, reference, "storage")

      # The sharing sheet's own operation says the same.
      allow.()

      assert {:error, ^refused} =
               Sanctum.Providers.Share.handle(terry, %{
                 "action" => "create",
                 "tincture" => reference,
                 "audience" => "everyone"
               })
    end

    test "a tincture that uses more reagents than can be shown is shared once a newer version uses fewer",
         %{terry: terry} do
      many = for n <- 1..65, do: "r:acme.part#{n}"
      reference = tincture!(terry, many)
      ask = fn -> Shares.create(terry, %{tincture: reference, audience: "everyone"}) end

      assert {:error, %Prima.Refusal{reason: {:too_long, "reagents"}, message: sentence}} = ask.()
      assert sentence =~ "Share it once its newest version uses fewer."

      "t:local." <> name = reference
      tincture_version!(terry, name, "1.1.0", Enum.take(many, 64))
      assert {:error, {:confirmation_required, _asked}} = ask.()
    end

    test "a move that ends more visits than can be shown is refused, and revoking then sharing asks",
         %{terry: terry, alice: alice} do
      reference = tincture!(terry)
      traders = thread!(terry, [alice])
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_bakers = %{audience: "thread", thread_id: thread!(terry).id}
      share = tincture_share!(terry, reference, to_traders)
      for n <- 1..65, do: visit!(person!("visitor #{n}"), share)

      move = Map.merge(to_bakers, %{share_id: share.id, expected: to_traders})

      assert {:error, %Prima.Refusal{reason: {:too_long, "visits"}, message: sentence}} =
               Shares.set_audience(terry, move)

      assert sentence =~ "Revoke the share, which ends their visits, then share it again."
      assert {:ok, [%{audience: "thread", status: "active"}]} = Shares.list(terry)

      :ok = revoke!(terry, share)

      assert {:error, {:confirmation_required, _asked}} =
               Shares.create(terry, Map.put(to_bakers, :tincture, reference))
    end

    # A visit's run uses its owner's own entries alone, and only answers
    # that stand: the card lists nothing else.
    test "a share's card lists what a visit's run can use now: no key shared with the owner, " <>
           "no answer past its time",
         %{terry: terry, alice: alice} do
      reference = tincture!(terry, ["r:acme.tables"])
      reagent!(terry, "acme", "tables", @key_need)
      own = key!(terry, %{fields: %{"key" => @secret}})
      borrowed = share!(alice, key!(alice, %{fields: %{"key" => @secret}}))
      visits = &for_visits!(terry, reference, "acme", "tables", &1)
      key_line = "credential key api.example.com"

      visits.(%{line: key_line, vault_entry_id: own.id})
      visits.(%{line: key_line, share_id: borrowed.id})
      visits.(%{line: "http api.example.com"})

      visits.(%{
        line: "http expired.example",
        until: DateTime.add(DateTime.utc_now(), -60, :second)
      })

      assert {:error, {:confirmation_required, %{id: id}}} =
               Shares.create(terry, %{tincture: reference, audience: "everyone"})

      details = Jason.decode!(confirmation!(terry, id).preview)["details"]

      assert {details["addresses"], details["keys"]} ==
               {["api.example.com"], ["key for api.example.com: " <> own.name]}
    end

    # Once a share of the tincture was made, someone may have visited
    # through it: only its first share says its state was the owner's alone.
    test "only a tincture's first share says its state was used by the owner's window alone",
         %{terry: terry, alice: alice} do
      reference = tincture!(terry)
      traders = thread!(terry, [alice])
      to_traders = %{audience: "thread", thread_id: traders.id}

      alone =
        "Its state, used by your window alone until now, opens to its visitors: they see it, " <>
          "change it and see who wrote each key."

      opens =
        "Its state opens to its visitors: they see it, change it and see who wrote each key."

      warnings = fn audience ->
        assert {:error, {:confirmation_required, %{id: id}}} =
                 Shares.create(terry, Map.put(audience, :tincture, reference))

        Jason.decode!(confirmation!(terry, id).preview)["details"]["warnings"]
      end

      assert alone in warnings.(to_traders)
      first = tincture_share!(terry, reference, to_traders)
      assert {:ok, _visit} = Shares.visit(alice, first.id)
      :ok = revoke!(terry, first)

      later = warnings.(@everyone)
      assert opens in later
      refute alone in later
    end

    test "a tincture shared to a chat writes one line there by its owner with its visit " <>
           "address, announced once; to everyone, and a key's share, write none; a revoke " <>
           "leaves the line",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      thread_id = traders.id
      reference = tincture!(terry)
      before = lines(traders)

      share = tincture_share!(terry, reference, %{audience: "thread", thread_id: thread_id})
      words = line_words(terry, reference, share)
      assert lines(traders) == before ++ [{terry.user_id, "text", words, nil}]
      assert_received {:posted, ^thread_id}
      refute_received {:posted, _}

      id = share.id
      link = Shares.link(terry.instance, id)
      assert {:visit, ^id} = Prima.Links.kind(link, Sanctum.addresses(terry.instance))

      {:ok, listed} = Shares.list(terry)
      assert [%{tincture: ^reference, link: ^link}] = Enum.filter(listed, &(&1.id == id))

      # Everyone, and a key's share to the thread, write no line.
      _everyone = tincture_share!(terry, tincture!(terry))
      _key = share!(terry, key!(terry), %{audience: "thread", thread_id: thread_id})
      assert lines(traders) == before ++ [{terry.user_id, "text", words, nil}]
      refute_received {:posted, _}

      :ok = revoke!(terry, share)
      assert lines(traders) == before ++ [{terry.user_id, "text", words, nil}]
    end

    test "a move from everyone onto a chat writes exactly one line, announced once; the same " <>
           "request again, a stale expected audience and a failed line write none",
         %{terry: terry, alice: alice} do
      traders = thread!(terry, [alice])
      thread_id = traders.id
      reference = tincture!(terry)
      share = tincture_share!(terry, reference)
      id = share.id
      before = lines(traders)
      to_traders = %{audience: "thread", thread_id: thread_id}
      move = &Shares.set_audience(terry, Map.merge(%{share_id: id, expected: &1}, &2))

      # A stale expected audience: refused, no line.
      assert {:error, {:conflict, _}} = move.(to_traders, @everyone)
      assert lines(traders) == before

      # The line's insert refused inside the move: the audience as it was,
      # no line and no announcement.
      handler = "shares-close-at-line-#{uniq()}"

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          &__MODULE__.close_at_line/4,
          {self(), thread_id}
        )

      try do
        assert {:error, :archived} = move.(@everyone, to_traders)
      after
        :telemetry.detach(handler)
      end

      assert %{audience: "everyone", thread_id: nil} = stored_share(terry, share)
      assert lines(traders) == before
      assert Arca.Repo.get!(Arca.Schemas.Thread, thread_id).archived_at == nil
      refute_received {:posted, _}
      refute_received {:share, _, _}

      # The move: one line by the owner, announced once.
      assert {:ok, %{direction: :narrower}} = move.(@everyone, to_traders)

      assert lines(traders) ==
               before ++ [{terry.user_id, "text", line_words(terry, reference, share), nil}]

      assert_received {:share, :audience, %{share_id: ^id}}
      assert_received {:posted, ^thread_id}
      refute_received {:posted, _}

      # The same request again: unchanged, nothing written or announced.
      assert {:ok, %{direction: :unchanged}} = move.(to_traders, to_traders)
      assert length(lines(traders)) == length(before) + 1
      refute_received {:posted, _}
      refute_received {:share, _, _}
    end

    test "an owner with no seat in the chat is refused the share and the move, with no line",
         %{terry: terry, alice: alice} do
      elsewhere = thread!(alice)
      to_elsewhere = %{audience: "thread", thread_id: elsewhere.id}
      reference = tincture!(terry)
      before = lines(elsewhere)

      assert {:error, :not_member} =
               TestContext.confirming(
                 terry,
                 &Shares.create(&1, Map.put(to_elsewhere, :tincture, reference))
               )

      share = tincture_share!(terry, reference)

      assert {:error, :not_member} =
               Shares.set_audience(
                 terry,
                 Map.merge(%{share_id: share.id, expected: @everyone}, to_elsewhere)
               )

      assert lines(elsewhere) == before
      refute_received {:posted, _}
    end

    test "a revoke and the owner's denial revoke its visits, a revoke announcing each to its " <>
           "visitor once",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      share = tincture_share!(terry, tincture!(terry))
      visit = visit!(alice, share)
      other = tincture_share!(terry, tincture!(terry))
      kept = visit!(bob, other)
      visit_id = visit.id
      alice_id = alice.user_id

      :ok = revoke!(terry, share)
      assert frame_state(visit) == "revoked"
      assert_received {:frame, :revoked, ^alice_id, ^visit_id}
      refute_received {:frame, _, _, _}
      assert frame_state(kept) == "active"

      :ok = deny!(terry)
      assert frame_state(kept) == "revoked"
    end

    test "a narrowing from everyone to a chat is read first and answered as narrower, from " <>
           "and to, the line it writes and the visits it ends, each visitor by their name",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice])
      everyone = %{audience: "everyone", thread_id: nil}
      to_traders = %{audience: "thread", thread_id: traders.id}
      share = tincture_share!(terry, tincture!(terry), everyone)
      left = visit!(bob, share)
      stays = visit!(alice, share)
      bob_name = Sanctum.Tenancy.Users.public_name(terry.instance, bob.user_id)
      chat = Shares.audience_named(terry, to_traders)
      assert "the chat " <> _name = chat

      change = %{
        direction: :narrower,
        from: "everyone on this CYFR",
        to: chat,
        line: chat,
        visits: [bob_name]
      }

      assert {:ok, ^change} = Shares.audience_change(terry, share.id, to_traders, everyone)
      assert frame_state(left) == "active"

      assert {:ok, ^change} =
               Shares.set_audience(
                 terry,
                 Map.merge(%{share_id: share.id, expected: everyone}, to_traders)
               )

      assert frame_state(left) == "revoked"
      assert frame_state(stays) == "active"
    end

    test "a move from one chat to another revokes the visits of the first chat's people with " <>
           "no seat in the second, announcing each, and keeps those seated in both",
         %{terry: terry, alice: alice} do
      bob = person!("Bob")
      traders = thread!(terry, [alice, bob])
      desk = thread!(terry, [bob])
      to_traders = %{audience: "thread", thread_id: traders.id}
      to_desk = %{audience: "thread", thread_id: desk.id}
      share = tincture_share!(terry, tincture!(terry), to_traders)
      left = visit!(alice, share)
      stays = visit!(bob, share)
      {left_id, alice_id} = {left.id, alice.user_id}

      assert {:ok, %{direction: :moved}} =
               TestContext.confirming(
                 terry,
                 &Shares.set_audience(
                   &1,
                   Map.merge(%{share_id: share.id, expected: to_traders}, to_desk)
                 )
               )

      assert frame_state(left) == "revoked"
      assert frame_state(stays) == "active"
      assert_received {:frame, :revoked, ^alice_id, ^left_id}
      refute_received {:frame, _, _, _}
    end
  end
end
