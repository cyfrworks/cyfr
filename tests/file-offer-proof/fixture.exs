# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The file-offer proof's part in the running server, evaluated inside it by
# `bin/cyfr rpc` (tests/file-offer-proof/run.sh `offer_fixture`). The file
# evaluates to a function of the argument list; each command answers one
# line, `OFFER=` and a JSON object. Every step a person takes is the
# proof's, in the browser (proof.mjs). What is here seeds the three people,
# their shared thread and the sender's files through the paths a sign-in and the
# console take, and reads back what the steps committed. Of the files'
# bytes it reads each offer's snapshot and the accepted copy, and answers
# only the digests and sizes it computes from the bytes read, never the
# bytes.
#
#   person SUB
#       The person of the account SUB names, made the first time and
#       signed in by the release fixture's `person`
#       (tests/release-boot/fixture.exs): their device's hello, the
#       installation's first person under the setup token, every later one
#       by the door once its `*` admits. Answers the person, their own
#       athanor, its route segment, their namespace (the name their account
#       holds at the registry, SUB) and the session token.
#
#   admit SESSION_TOKEN
#       The door opened to newcomers by the session's person, an
#       administrator, as the console opens it (`door.switch` on, through
#       the gate).
#
#   thread SESSION_TOKEN USER_ID TITLE
#       A shared thread TITLE made by the session's person and the person
#       USER_ID added to it, as the console does both (`shared_thread.create`,
#       then `shared_thread.add` through the gate).
#
#   file SESSION_TOKEN PATH BASE64
#       The bytes BASE64 written at PATH in the athanor the session is
#       focused on, as the Files page uploads a file (`file.write` through
#       the gate).
#
#   crew SESSION_TOKEN NAME
#       A crew member NAME made by the session's person, as their page makes
#       one (`aqua.create` through the gate).
#
#   settle USER_ID...
#       Each person's own athanor once its first fill has completed and
#       Aqua's seed is in it: the fill, announced at sign-in, writes into
#       its tree, the seed is written there by the first read of Aqua's
#       agents, which a page's mount makes (`Aqua.Files.Seed.ensure/1`), and
#       the storage counts are read from the whole tree. Waits, at most two
#       minutes in all, until each reads `ready` or `failed`, seeds each
#       `ready` one as that first read does, then answers each athanor's
#       state and its seed's answer.
#
#   facts SENDER_ID RECIPIENT_ID OUTSIDER_ID
#       What the three people's own athanors hold, each read under that
#       person's own actor: the offers sent from the sender's athanor and
#       those addressed to the recipient and to the outsider, the receipts
#       in the recipient's and the outsider's athanors, the bytes each
#       offer's snapshot and custody copy hold, each file an offer's
#       snapshot holds (every file stored under its
#       `payloads/offers/<offer id>/`, read under the sender's actor, with
#       the size and SHA-256 of the bytes read, never the row's digest),
#       each athanor's storage usage (the whole tree as the storage cap
#       walks it, `data/` and `payloads/`, and the cap's cached total),
#       and, for each receipt that records a published path, the bytes at
#       that path read under the recipient's actor. The rows are the
#       store's own reads (`Arca.FileOffers`), since `file.offers` lists no
#       receipt once it has completed.
#
# A step that does not answer `{:ok, _}` raises, and the rpc exits non-zero
# naming it.

# Its homes are a browser proof's, whose people's sessions are made at the
# browser address (tests/release-boot/fixture.exs `person`): each is
# established at the proxy listener.
fn args ->
  # The one CYFR this release has open: every command binds to it.
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    answer = fn map -> "OFFER=" <> Jason.encode!(map) end

    # The person's context as a session reaches it, focused on their own
    # athanor.
    person_ctx = fn user_id ->
      {:ok, user} = Sanctum.Tenancy.Users.get(instance, user_id)

      ctx =
        Sanctum.Context.build(
          instance: instance,
          user_id: user.id,
          email: user.email,
          provider: "github",
          athanor_id: nil,
          permissions: Sanctum.Context.person_permissions(),
          via: :screen
        )

      {:ok, ctx} = Sanctum.Tenancy.resolve_status(%{ctx | namespace: user.namespace}, force: true)
      {:ok, own} = Sanctum.Tenancy.Athanors.get_by_owner(instance, user.id)
      {:ok, ctx} = Sanctum.Context.focus(ctx, own.id)
      ctx
    end

    actor = fn user_id -> user_id |> person_ctx.() |> Sanctum.Context.actor() end

    segment = fn athanor_id ->
      {:ok, athanor} = Sanctum.Tenancy.Athanors.get(instance, athanor_id)
      Sanctum.Tenancy.Athanors.route_slug(athanor)
    end

    # A tool called as the console calls it for the session's person
    # (`PrismWeb.Ops.call_tool/3`, through the gate).
    console = fn token, tool, arguments ->
      {:ok, ctx} =
        Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy, via: :screen)

      case PrismWeb.Ops.call_tool(ctx, tool, arguments) do
        {:ok, result} -> result
        {:error, reason} -> raise "#{tool} was refused: #{inspect(reason)}"
      end
    end

    bytes_under = fn who, path ->
      {:ok, %{bytes: bytes}} = Arca.usage(who, path)
      bytes
    end

    sha256 = fn bytes -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) end

    # What an offer's snapshot holds, as its stored bytes answer: each entry
    # under `payloads/offers/<offer id>/`, a file with the size and digest of
    # the bytes read there. A released snapshot holds nothing.
    snapshot_files = fn who, offer_id ->
      dir = ["payloads", "offers", offer_id]

      case Arca.list_typed(who, dir) do
        {:ok, entries} ->
          Map.new(entries, fn
            {name, :file} ->
              {:ok, bytes} = Arca.get(who, dir ++ [name])
              {name, %{size: byte_size(bytes), sha256: sha256.(bytes)}}

            {name, kind} ->
              {name, %{kind: kind}}
          end)

        {:error, :not_found} ->
          %{}
      end
    end

    usage = fn who ->
      {:ok, cap} = Arca.Usage.athanor_bytes(who)

      %{
        total: bytes_under.(who, []),
        data: bytes_under.(who, ["data"]),
        payloads: bytes_under.(who, ["payloads"]),
        cap: cap
      }
    end

    offer_fact = fn row ->
      Map.take(row, [
        :offer_id,
        :filename,
        :size,
        :digest,
        :status,
        :sender_user_id,
        :recipient_user_id
      ])
    end

    receipt_fact = fn row ->
      Map.take(row, [
        :offer_id,
        :filename,
        :size,
        :digest,
        :status,
        :folder,
        :attempt_path,
        :attempt_state,
        :ever_issued,
        :recipient_user_id,
        :sender_user_id
      ])
    end

    case args do
      ["person", sub] ->
        {release, _binding} = Code.eval_file(Path.expand("../release-boot/fixture.exs", __DIR__))
        "FIXTURE=" <> signed_in = release.(["person", sub])
        %{"user_id" => user_id, "token" => token} = Jason.decode!(signed_in)
        ctx = person_ctx.(user_id)
        {:ok, user} = Sanctum.Tenancy.Users.get(instance, user_id)

        answer.(%{
          user_id: user.id,
          namespace: user.namespace,
          athanor_id: ctx.athanor_id,
          segment: segment.(ctx.athanor_id),
          token: token
        })

      ["admit", token] ->
        switch = console.(token, "door.switch", %{"open" => true})
        answer.(%{open: switch.open})

      ["thread", token, user_id, title] ->
        thread = console.(token, "shared_thread.create", %{"title" => title})

        added =
          console.(token, "shared_thread.add", %{"thread" => thread.id, "user_id" => user_id})

        answer.(%{id: thread.id, title: thread.title, added: added.state})

      ["file", token, path, base64] ->
        console.(token, "file.write", %{
          "path" => path,
          "content" => base64,
          "encoding" => "base64"
        })

        answer.(%{path: path, size: byte_size(Base.decode64!(base64))})

      ["crew", token, name] ->
        console.(token, "aqua.create", %{"name" => name})
        answer.(%{name: name})

      ["settle" | user_ids] ->
        deadline = System.monotonic_time(:millisecond) + 120_000

        wait = fn last ->
          if System.monotonic_time(:millisecond) > deadline do
            {:halt, last}
          else
            Process.sleep(250)
            {:cont, last}
          end
        end

        settled =
          Map.new(user_ids, fn user_id ->
            ctx = person_ctx.(user_id)

            # Sign-in only announces the fill, so an athanor not yet claimed
            # reads `:unfilled`, and a store that cannot answer `:unavailable`:
            # both are waited past, as `:filling` is. `:ready` is the fill
            # completed; `:failed` is a fill that ended without completing.
            # Aqua's seed is no part of the fill, so a filled athanor is
            # seeded here before any page opens, or a page's first read of
            # Aqua's agents would write it while the proof counts; a seed
            # another attempt's claim holds back is waited past.
            state_and_seed =
              Enum.reduce_while(Stream.repeatedly(fn -> :tick end), nil, fn :tick, _ ->
                case Sanctum.Provisioning.status(ctx) do
                  :ready ->
                    case Aqua.Files.Seed.ensure(ctx) do
                      :ok -> {:halt, {:ready, "ok"}}
                      {:error, :provisioning_busy} = busy -> wait.({:ready, inspect(busy)})
                      refused -> {:halt, {:ready, inspect(refused)}}
                    end

                  :failed ->
                    {:halt, {:failed, nil}}

                  waiting ->
                    wait.({waiting, nil})
                end
              end)

            {user_id, state_and_seed}
          end)

        answer.(%{
          states: Map.new(settled, fn {user_id, {state, _}} -> {user_id, state} end),
          seeds: Map.new(settled, fn {user_id, {_, seed}} -> {user_id, seed} end)
        })

      ["facts", sender_id, recipient_id, outsider_id] ->
        sender = actor.(sender_id)
        recipient = actor.(recipient_id)
        outsider = actor.(outsider_id)

        {:ok, outbox} = Arca.FileOffers.outbox(sender)
        {:ok, inbox} = Arca.FileOffers.inbox(recipient)
        {:ok, outsider_inbox} = Arca.FileOffers.inbox(outsider)
        {:ok, outsider_outbox} = Arca.FileOffers.outbox(outsider)
        {:ok, receipts} = Arca.FileOffers.receipts(recipient)
        {:ok, outsider_receipts} = Arca.FileOffers.receipts(outsider)

        offer_ids = (outbox ++ inbox) |> Enum.map(& &1.offer_id) |> Enum.uniq()

        landed =
          for %{attempt_path: path, status: status} = receipt <- receipts,
              is_binary(path) and status in ["published", "completed"] do
            {:ok, bytes} = Arca.get(recipient, String.split(path, "/"))

            %{
              offer_id: receipt.offer_id,
              path: path,
              size: byte_size(bytes),
              sha256: sha256.(bytes)
            }
          end

        answer.(%{
          outbox: Enum.map(outbox, offer_fact),
          inbox: Enum.map(inbox, offer_fact),
          outsider_inbox: Enum.map(outsider_inbox, offer_fact),
          outsider_outbox: Enum.map(outsider_outbox, offer_fact),
          receipts: Enum.map(receipts, receipt_fact),
          outsider_receipts: Enum.map(outsider_receipts, receipt_fact),
          snapshots: Map.new(offer_ids, &{&1, bytes_under.(sender, ["payloads", "offers", &1])}),
          snapshot_files: Map.new(offer_ids, &{&1, snapshot_files.(sender, &1)}),
          custody:
            Map.new(offer_ids, &{&1, bytes_under.(recipient, ["payloads", "receipts", &1])}),
          usage: %{
            sender: usage.(sender),
            recipient: usage.(recipient),
            outsider: usage.(outsider)
          },
          landed: landed
        })
    end
  end)
end
