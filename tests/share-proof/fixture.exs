# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The share proof's part in the running server, evaluated inside it by
# `bin/cyfr rpc` (tests/share-proof/run.sh `share_fixture`). The file
# evaluates to a function of the argument list; each command answers one
# line, `SHARE=` and a JSON object of bounded, non-secret facts. It calls
# the real paths named below and reads back what they decided, and seeds
# one thing, a shared thread of the administrator's holding Bea (`thread`),
# which the narrowing names; a root execution `ask` admits stands in for a
# running root. The administrator's keys and their shares are made on the
# Vault page, in the browser. Material a share unseals is discarded here
# and never serialized.
#
#   clock
#       The database's time (`Arca.ServerMetaStorage.now!/0`): the start of
#       the run's window, which every stored time is held to.
#
#   state ANA_SESSION_TOKEN|- BEA_USER_ID|- PAYLOAD_DIGESTS_JSON
#       In one read, everything the proof's README names, every row whole,
#       every column as its schema reads it, for the proof to compare with
#       its own model after every step: every row of `vault_entries`
#       (tombstoned ones too), its sealed payload replaced by the outcome of
#       comparing it with the digest PAYLOAD_DIGESTS_JSON names for the
#       entry's id (`sealed_payload` below); every row of `shares` and of
#       `share_usage`; once Ana has signed in, every row of `questions` and
#       of `question_answers` in her athanor and the shares offered to her
#       (`Sanctum.Shares.offered/1`); once Bea has signed in, her row
#       (`users`) and the shares offered to her under the context she held
#       (`held_claim` below), or the refusal; and, once every row is read,
#       the database's time and its UTC date, the end of the window and the
#       today a use row's day is held to. It picks no row out of a set and
#       leaves no column out but the `action` of a question and of a
#       standing answer, which the proof does not compare. The executions
#       `ask` admits are not read.
#
#       An entry's sealed payload is unsealed here as its owner unseals it
#       (`Sanctum.VaultReader`: the vault entry's AAD,
#       `Sanctum.Cipher.decrypt/3` and `Sanctum.Vault.Payload.decode/1`),
#       its decoded document hashed in its canonical text (`Prima.JCS`), and
#       the hash compared with the proof's digest of the document its form
#       typed. The answer is one of `matches`, `differs`, `does_not_unseal`
#       or `absent`; the material and its hash never leave this function.
#
#   requested_digest PROVIDER FIELD DESTINATION_JSON
#       What an entry of PROVIDER holding the one field FIELD and bound to
#       DESTINATION_JSON stores, as its owner computes it when it is
#       created: the destination's canonical text
#       (`Prima.Destination.canonical/1`), the bytes the store holds, and the
#       binding digest over it (`Sanctum.VaultReader.binding_digest/1`).
#       What the administrator's request implies, for the proof to compare
#       with what is stored.
#
#   A person is named by SESSION_TOKEN, their sign-in's session, and acts
#   under the context it establishes as a request establishes it
#   (`Sanctum.Caller.establish/3`), at Prism (origin interactive).
#
#   thread SESSION_TOKEN MEMBER_USER_ID NAME
#       The administrator, by their session, makes the shared thread titled
#       NAME (`Sanctum.SharedThreads.create/3`, which seats them) and seats
#       the person MEMBER_USER_ID in it (`Sanctum.SharedThreads.add/4`).
#       Answers the thread's id.
#
#   admit SESSION_TOKEN
#       The root a run of r:local.openai stands on under the person's
#       context, built without running anything and naming no connection
#       (`Opus.Admission.root/3`): its source and the need `api_key` its
#       authority carries (`Prima.Authority.Blob.Edge.need/2`), or the
#       refusal. The root is built once the person's athanor is filled, as a
#       turn is admitted only then (`Sanctum.Provisioning.ready/1`); an
#       athanor not filled within the bound answers the refusal
#       `not_provisioned`.
#
#   ask SESSION_TOKEN ASK_NO
#       A root execution of r:local.openai admitted for the person, origin
#       interactive, with no runner (`Sanctum.ExecutionStanding.capture/1`
#       and `Arca.Execution.admit/3`), and its line `credential api_key
#       api.openai.com` asked under ASK_NO as the host asks it
#       (`Sanctum.Questions.ask/4`: caller `person`, no connection named):
#       the root's execution and attempt, the reagent's reference and
#       release digest, the request's digest and the root's deadline, what
#       the ask answered (a question opened, by its ref, or the decision),
#       and the opened question's line, state and caller as the store holds
#       them (`Arca.Questions.get/2`).
#
#   decision SESSION_TOKEN ATTEMPT_ID ASK_NO
#       What the ask ASK_NO of the attempt ATTEMPT_ID answers at the read
#       (`Sanctum.Questions.wait/4`, waiting none).
#
#   claim SESSION_TOKEN SHARE_ID COUNT URL METHOD NEED_JSON|-
#       COUNT claims of the share SHARE_ID under the person's context, the
#       person its recipient (`Sanctum.Questions.recipient/1`), for a
#       request of METHOD to URL. With `-`, through the host's path for an
#       attached request's chosen share (`Sanctum.Attach.check/4`, then
#       `Sanctum.Attach.attach/5` with `{:share, SHARE_ID}`), for the need
#       `api_key` as the root `admit` builds carries it; with NEED_JSON, a
#       need the proof states (`provider`, its one field in `fields`,
#       `scopes`, `attach`), through the share's own decision, which that
#       path calls (`Sanctum.Shares.attach_value/5`). Each answers
#       admitted, or the refusal with a cap's reset, and the database's
#       next UTC midnight, computed here from its clock. The value attached
#       is dropped here.
#
#   held_claim USER_ID SHARE_ID COUNT URL METHOD
#       `claim`'s claims through the host's path under the person's context
#       as a request established it and still holds it, built from their
#       row (their own athanor, at Prism) rather than from their session,
#       which a deny ends: the share's own checks, not the session's, are
#       what a request already in flight meets.
#
#   focus SESSION_TOKEN ATHANOR_ID
#       The session's person focused on ATHANOR_ID
#       (`Sanctum.Context.focus/2`) and refocused
#       (`Sanctum.Context.refocus/2`): the decision each answers.

require Ecto.Query

# Its homes are a browser proof's, whose people's sessions are made at the
# browser address (tests/release-boot/fixture.exs `person`): each is
# established at the proxy listener.
fn args ->
  # The one CYFR this release has open: every command binds to it.
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    answer = fn map -> "SHARE=" <> Jason.encode!(map) end
    openai = "r:local.openai"
    # The shipped model reagent's one credential need and the line a
    # request through it raises.
    need_name = "api_key"
    line = {:credential, {need_name, "api.openai.com"}}

    # The person as their session establishes them, focused where it is.
    person_ctx = fn token ->
      {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)
      %{ctx | origin: :interactive}
    end

    tag = fn
      {tag, _payload} when is_atom(tag) -> Atom.to_string(tag)
      tag when is_atom(tag) -> Atom.to_string(tag)
      %Prima.Refusal{reason: reason} when is_atom(reason) -> Atom.to_string(reason)
      other -> Prima.LoggerContext.shape(other)
    end

    today = fn -> DateTime.to_date(Arca.ServerMetaStorage.now!()) end

    # A row as its table holds it: every column, read by its schema.
    stored = fn schema, id ->
      case Arca.Repo.get(schema, id) do
        nil -> nil
        row -> Map.delete(Map.from_struct(row), :__meta__)
      end
    end

    # The person's athanor ready to run a turn, as a turn's admission asks
    # before anything is built (`Sanctum.Provisioning.ready/1`), bounded:
    # `:filled`, or `:timeout`.
    filled = fn ctx ->
      deadline = System.monotonic_time(:millisecond) + 180_000

      Stream.repeatedly(fn ->
        cond do
          Sanctum.Provisioning.ready(ctx) == :ok -> :filled
          System.monotonic_time(:millisecond) > deadline -> :timeout
          true -> Process.sleep(500)
        end
      end)
      |> Enum.find(&(&1 != :ok))
    end

    # The root a run of r:local.openai stands on once the athanor is
    # filled, and the need `api_key` its authority carries, as the host
    # reads it for an attached request (`Opus.Host.AttachedFetch`).
    admitted = fn ctx ->
      with :filled <- filled.(ctx),
           {:ok, %{authority: authority}} <- Opus.Admission.root(ctx, openai, []),
           edge = if(is_struct(authority.resources), do: authority.resources),
           {:ok, need} <- Prima.Authority.Blob.Edge.need(edge, need_name) do
        {:ok, authority, need}
      else
        :timeout -> {:error, :not_provisioned}
        :error -> {:error, :need_not_carried}
        {:error, reason} -> {:error, reason}
      end
    end

    next_midnight = fn ->
      DateTime.new!(Date.add(today.(), 1), ~T[00:00:00.000000], "Etc/UTC")
    end

    rows_of = fn query ->
      query |> Arca.Repo.all() |> Enum.map(&Map.delete(Map.from_struct(&1), :__meta__))
    end

    # A person's context as a request established it and still holds it,
    # built from their own athanor, at Prism, rather than from their
    # session: a deny ends the session, and the share's own checks, not
    # the session's, are what a request already in flight meets.
    held_ctx = fn user_id ->
      {:ok, own} = Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id)

      ctx =
        Sanctum.Context.build(
          instance: instance,
          user_id: user_id,
          athanor_id: own.id,
          permissions: Sanctum.Context.person_permissions(),
          scope: :athanor,
          auth_method: :session,
          authenticated: true
        )

      %{ctx | origin: :interactive}
    end

    # The shares offered to the person `ctx` names, by id, or the refusal.
    shared_with = fn ctx ->
      case Sanctum.Shares.offered(ctx) do
        {:ok, shared} -> Enum.map(shared, & &1.id)
        {:error, reason} -> %{refused: tag.(reason)}
      end
    end

    # The person a run's questions ask, whose offer a share is read under.
    recipient = fn ctx ->
      case Sanctum.Questions.recipient(ctx) do
        {:ok, recipient} -> {:ok, recipient}
        _none -> {:error, :no_recipient}
      end
    end

    # A need the proof states, as an edge carries one: its provider, its
    # one field, its scopes and its attach rule.
    stated_need = fn json ->
      %{"provider" => provider, "fields" => [field], "scopes" => scopes, "attach" => attach} =
        Jason.decode!(json)

      {:ok, rule} = Prima.Manifest.Needs.read_attach(attach)
      {field, %{provider: provider, fields: [field], scopes: scopes, attach: rule}}
    end

    # What an ask or a wait answered, as bounded facts: a question waiting
    # (by its ref when the ask opened it), or the decision and the entry an
    # allow names.
    decided = fn
      {:pending, ref} -> %{pending: true, ref: ref}
      :pending -> %{pending: true}
      {:answer, {:allowed, %{share_id: id}}} -> %{answer: "allowed", share_id: id}
      {:answer, {:allowed, %{vault_entry_id: id}}} -> %{answer: "allowed", vault_entry_id: id}
      {:answer, {:none, reason}} -> %{answer: "none", reason: tag.(reason)}
      {:answer, decision} when is_atom(decision) -> %{answer: Atom.to_string(decision)}
    end

    claim_for = fn ctx, id, count, url, method, stated ->
      request = %{uri: URI.parse(url), method: method}

      # One claim of the share, the value attached dropped here, unread.
      use =
        case stated do
          nil ->
            chosen =
              with {:ok, _authority, need} <- admitted.(ctx),
                   {:ok, recipient} <- recipient.(ctx),
                   do: {:ok, recipient, need}

            fn ->
              with {:ok, recipient, need} <- chosen,
                   {:ok, _checked} <- Sanctum.Attach.check(ctx, recipient, need, {:share, id}),
                   {:ok, _attached} <-
                     Sanctum.Attach.attach(ctx, recipient, {need_name, need}, {:share, id}, request),
                   do: :admitted
            end

          {field, need} ->
            fn ->
              with {:ok, recipient} <- recipient.(ctx),
                   {:ok, _value} <-
                     Sanctum.Shares.attach_value(ctx, id, recipient, request, {field, need}),
                   do: :admitted
            end
        end

      results =
        for _ <- 1..String.to_integer(count) do
          case use.() do
            :admitted ->
              %{admitted: true}

            {:error, {:connection_cap, %DateTime{} = reset_at}} ->
              %{
                admitted: false,
                refusal: "connection_cap",
                reset_at: DateTime.to_iso8601(reset_at)
              }

            {:error, {:entry_unavailable, status}} ->
              %{admitted: false, refusal: "entry_unavailable", status: status}

            {:error, reason} ->
              %{admitted: false, refusal: tag.(reason)}
          end
        end

      answer.(%{
        results: results,
        next_utc_midnight: DateTime.to_iso8601(next_midnight.())
      })
    end

    case args do
      ["clock"] ->
        answer.(%{now: DateTime.to_iso8601(Arca.ServerMetaStorage.now!())})

      ["state", ana_token, bea_id, payload_digests] ->
        # Every row of each table, whole, none picked out. The owner's reads
        # would drop rows or columns: `Arca.VaultStorage.list/1` leaves out
        # tombstoned rows, and `Arca.ShareUsage.usage/3` leaves out
        # `updated_at`. The sealed payload is replaced here, before anything
        # is serialized, by the outcome of comparing it with what its form
        # typed.
        typed = Jason.decode!(payload_digests)

        # The stored payload against the digest of what its form typed: the
        # one fact that leaves here.
        payload = fn entry ->
          aad = Sanctum.CipherAAD.vault_entry(entry.athanor_id, entry.id, entry.provider_hint)

          with sealed when is_binary(sealed) and sealed != "" <- entry.sealed_payload,
               {:ok, plaintext} <- Sanctum.Cipher.decrypt(instance, sealed, aad),
               {:ok, document} <- Sanctum.Vault.Payload.decode(plaintext),
               {:ok, text} <- Prima.JCS.encode(document) do
            digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
            if digest == Map.get(typed, entry.id), do: "matches", else: "differs"
          else
            absent when absent in [nil, ""] -> "absent"
            _unsealed_none -> "does_not_unseal"
          end
        end

        vault_entries =
          for entry <- rows_of.(Arca.Schemas.VaultEntry) do
            Map.put(entry, :sealed_payload, payload.(entry))
          end

        shares = rows_of.(Arca.Schemas.Share)
        share_usage = rows_of.(Arca.Schemas.ShareUsage)

        ana =
          if ana_token == "-" do
            nil
          else
            ctx = person_ctx.(ana_token)
            athanor_id = ctx.athanor_id

            # A question and a standing answer are named by their line: the
            # `action` column stays out of the comparison.
            questions =
              Ecto.Query.from(q in Arca.Schemas.Question, where: q.athanor_id == ^athanor_id)
              |> rows_of.()
              |> Enum.map(&Map.delete(&1, :action))

            answers =
              Ecto.Query.from(a in Arca.Schemas.QuestionAnswer,
                where: a.athanor_id == ^athanor_id
              )
              |> rows_of.()
              |> Enum.map(&Map.delete(&1, :action))

            %{questions: questions, answers: answers, shared: shared_with.(ctx)}
          end

        bea =
          if bea_id == "-",
            do: nil,
            else: %{
              user: stored.(Arca.Schemas.User, bea_id),
              shared: shared_with.(held_ctx.(bea_id))
            }

        # The database's time once every row is read: the end of the window a
        # stored time is held to, and the today a use row's day is.
        now = Arca.ServerMetaStorage.now!()

        answer.(%{
          now: DateTime.to_iso8601(now),
          today: Date.to_iso8601(DateTime.to_date(now)),
          vault_entries: vault_entries,
          shares: shares,
          share_usage: share_usage,
          ana: ana,
          bea: bea
        })

      ["requested_digest", provider, field, destination] ->
        {:ok, parsed} = Prima.Destination.from_map(Jason.decode!(destination))
        canonical = Prima.Destination.canonical(parsed)

        {:ok, digest} =
          Sanctum.VaultReader.binding_digest(%{
            provider_hint: provider,
            field_names: Jason.encode!([field]),
            oauth_endpoints: nil,
            oauth_scopes: nil,
            destination: canonical,
            attach_only: true
          })

        answer.(%{destination: canonical, binding_digest: digest})

      ["thread", token, member_id, name] ->
        admin = person_ctx.(token)
        {:ok, thread} = Sanctum.SharedThreads.create(instance, admin.user_id, name)
        {:ok, :added} = Sanctum.SharedThreads.add(instance, admin.user_id, thread.id, user_id: member_id)
        answer.(%{thread_id: thread.id})

      ["admit", token] ->
        case admitted.(person_ctx.(token)) do
          {:ok, authority, need} ->
            answer.(%{admitted: true, source_ref: authority.source_ref, need: need})

          {:error, reason} ->
            answer.(%{admitted: false, refusal: tag.(reason)})
        end

      ["ask", token, ask_no] ->
        ctx = person_ctx.(token)

        {:ok, %{"entry_ref" => reference, "release_digest" => digest}} =
          Compendium.inspect_entry(ctx, openai)

        id = Prima.UUID7.execution_id()
        deadline = DateTime.add(DateTime.utc_now(), 600, :second)

        {:ok, grant} =
          Sanctum.ExecutionStanding.capture(
            Sanctum.Context.internal(ctx.instance, athanor_id: ctx.athanor_id, scope: :athanor)
          )

        {:ok, %{attempt: attempt}} =
          Arca.Execution.admit(
            ctx.instance,
            %{
              id: id,
              root_execution_id: id,
              reference: reference,
              user_id: ctx.user_id,
              athanor_id: ctx.athanor_id,
              function: "model:chat/chat@1.0.0#chat",
              origin: :interactive
            },
            lease_until: deadline,
            grant: grant,
            verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
          )

        run = %{
          execution_id: id,
          attempt_id: attempt.attempt,
          root_execution_id: id,
          reagent_ref: reference,
          release_digest: digest,
          caller: "person",
          deadline: deadline
        }

        # The request as the host builds a credential line's
        # (`Opus.Host.Question.credential/5`): the line's text its summary
        # and operation, nothing masked, no connection named.
        text = Prima.Question.Line.encode(line)
        request = %{line: line, summary: text, operation: text, masked: false, connection: nil}

        request =
          Map.put(
            request,
            :request_digest,
            Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(request)), case: :lower)
          )

        asked = Sanctum.Questions.ask(ctx, run, String.to_integer(ask_no), request)

        row =
          with {:pending, ref} <- asked do
            case Arca.Questions.get(Sanctum.Context.actor(ctx), ref) do
              {:ok, row} -> %{ref: row.ref, line: row.line, state: row.state, caller: row.caller}
              {:error, reason} -> %{error: tag.(reason)}
            end
          else
            _decided -> nil
          end

        answer.(%{
          execution_id: id,
          attempt_id: attempt.attempt,
          reagent_ref: reference,
          release_digest: digest,
          request_digest: request.request_digest,
          deadline: DateTime.to_iso8601(deadline),
          asked: decided.(asked),
          row: row
        })

      ["decision", token, attempt_id, ask_no] ->
        ctx = person_ctx.(token)
        answer.(decided.(Sanctum.Questions.wait(ctx, attempt_id, String.to_integer(ask_no), 0)))

      ["claim", token, id, count, url, method, need] ->
        stated = if need == "-", do: nil, else: stated_need.(need)
        claim_for.(person_ctx.(token), id, count, url, method, stated)

      ["held_claim", user_id, id, count, url, method] ->
        claim_for.(held_ctx.(user_id), id, count, url, method, nil)

      ["focus", token, athanor_id] ->
        {:ok, admin} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)

        decision = fn
          {:ok, _focused} -> "admitted"
          {:error, reason} -> tag.(reason)
        end

        answer.(%{
          platform_admin: admin.platform_admin,
          in_focus: admin.athanor_id,
          focus: decision.(Sanctum.Context.focus(admin, athanor_id)),
          refocus: decision.(Sanctum.Context.refocus(admin, athanor_id))
        })
    end
  end)
end
