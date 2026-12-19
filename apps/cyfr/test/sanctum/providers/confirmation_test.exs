# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.ConfirmationTest do
  @moduledoc """
  The `confirmation` tool through the gate, as the wire reaches it, and a
  sensitive change met by each surface.

  A change a person asks for without a proof answers the
  `confirmation_required` signal with a secret, its `id`, over MCP as over
  the gate, to that request alone; every client of the person reads the
  record under its public ref, with its preview and the client that asked
  (`pending`), asks this CYFR for the record's `confirm` request
  (`request`), and proves the record by its ref with the answer a passkey
  of the person's account signed for that request at the account pages
  (`confirm`); the change, repeated under the secret, goes ahead once. An
  answer confirms only under the session its request was bound to, once,
  for the record that request names, by a key of the record's own person.
  The ref never repeats a change, and no tool takes the secret as an
  argument, so no call row, decision or log line keeps it. A
  record's facts ride Host's stream `prompt.changes` as kind
  `confirmation`, projecting the ref and what happened to the record.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prima.Identity.Encoding
  alias Sanctum.Context
  alias Sanctum.TestContext
  alias Sanctum.TestContext.Authenticator

  import Ecto.Query, only: [from: 2]

  # The entry `pending` answers, as every client of the person reads it,
  # the box's own screen among them (`apps/codex/internal/shell`).
  @pending_vectors Path.expand("../../../../../tests/fixtures/confirmation_pending.json", __DIR__)
  @words_vectors Path.expand("../../../../../tests/fixtures/confirm_words.json", __DIR__)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    # The deployment's directory, whose account pages a passkey's answer
    # comes from.
    Sanctum.Test.Newcomers.directory!()
    signed_in!()
  end

  # A person with their own athanor and an account whose passkey answers
  # here (`Sanctum.TestContext.account!/1`), and the context their session
  # establishes there.
  defp signed_in! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|confirmation-#{n}",
        provider: "github",
        email: "confirmation#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)
    _account = TestContext.account!(user.id)
    %{user: user, athanor: athanor, session_ctx: session_ctx(user, athanor)}
  end

  defp session_ctx(user, athanor) do
    built =
      Context.build(
        instance: instance(),
        user_id: user.id,
        email: user.email,
        provider: "passkey",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    ctx
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp call(ctx, tool \\ "confirmation", action, args),
    do: Sanctum.Gate.call_external(tool, ctx, Map.put(args, "action", action))

  defp refusal({:error, reason}), do: Sanctum.Refusals.classify(reason)

  defp ref(id), do: Prima.Confirmation.ref(id)

  # A credential entry asked for through the gate, as a page asks for it.
  defp entry(name, secret \\ "sk-confirmation-secret"),
    do: %{
      "name" => name,
      "kind" => "api_key",
      "fields" => %{"KEY" => secret},
      "destination" => %{"hosts" => ["api.example.com"]}
    }

  # The entry asked for with no proof: answers the signal's secret.
  defp asked!(ctx, name \\ "prod-key") do
    assert {:error, {:confirmation_required, %{id: id, operation: "vault.create"}}} =
             call(ctx, "vault", "create", entry(name))

    id
  end

  # The record the secret `id` names, as `pending` lists it by its ref.
  defp pending!(ctx, id) do
    {:ok, %{confirmations: records}} = call(ctx, "pending", %{})
    Enum.find(records, &(&1.ref == ref(id))) || flunk("#{ref(id)} is not pending")
  end

  defp row!(ctx, id) do
    {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), ref(id))
    row
  end

  # This CYFR's `confirm` request for the record, as `request` answers it
  # to the session in `ctx`.
  defp requested!(ctx, id) do
    assert {:ok, %{request: encoded, url: url}} = call(ctx, "request", %{"ref" => ref(id)})
    {:ok, request} = Prima.SignIn.decode(encoded)
    %{request: request, url: url}
  end

  # The account pages' answer to `request` by the passkey of `user_id`'s
  # account, as the fragment they return.
  defp answered(request, user_id) do
    account = TestContext.account!(user_id)

    account.authenticator
    |> Authenticator.answer(request, account.identifier)
    |> Prima.SignIn.fragment()
  end

  # The record proven by the person's passkey through the gate.
  defp proven!(ctx, id) do
    %{request: request} = requested!(ctx, id)

    assert {:ok, %{state: "confirmed"}} =
             call(ctx, "confirm", %{"ref" => ref(id), "answer" => answered(request, ctx.user_id)})
  end

  # A record asked for and cancelled by its ref, and another asked for,
  # proven by its ref and repeated under its secret, as Prism repeats a
  # change (`PrismWeb.Ops`'s `confirmation_id:`). Answers both secrets.
  defp asked_and_repeated!(session_ctx) do
    cancelled = asked!(session_ctx, "cancelled-key")

    assert {:ok, %{ref: cancelled_ref, state: "cancelled"}} =
             call(session_ctx, "cancel", %{"ref" => ref(cancelled)})

    assert cancelled_ref == ref(cancelled)

    repeated = asked!(session_ctx, "repeated-key")
    proven!(session_ctx, repeated)

    assert {:ok, %{entry: %{name: "repeated-key"}}} =
             PrismWeb.Ops.call_tool(
               session_ctx,
               "vault.create",
               entry("repeated-key"),
               confirmation_id: repeated
             )

    [cancelled, repeated]
  end

  # ---------------------------------------------------------------------------
  # The stream
  # ---------------------------------------------------------------------------

  test "the prompt stream carries confirmations, bound to its holder, with no operation or preview" do
    assert {:ok, stream} =
             Prima.Provider.fetch_stream(Sanctum.Catalog.streams(), "prompt.changes")

    assert stream.topic == :prompts
    assert stream.projection == ["kind", "ref", "fact", "expires_at"]
    assert stream.bind == :holder
    assert Cyfr.Bus.grantable?(stream.topic, true)
    assert Sanctum.Provider.streams() |> Enum.map(& &1.name) == ["vault.changes"]
  end

  test "a fact of the stream says what happened to the record, and carries nothing else", %{
    session_ctx: session_ctx
  } do
    {:ok, stream} = Prima.Provider.fetch_stream(Sanctum.Catalog.streams(), "prompt.changes")
    {:ok, grant} = Sanctum.Gate.open_stream(session_ctx, "prompt.changes")
    actor = Context.actor(session_ctx)
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.granted_topic(actor, grant))

    id = asked!(session_ctx)
    {:ok, %{state: "cancelled"}} = call(session_ctx, "cancel", %{"ref" => ref(id)})

    for happened <- [:opened, :cancelled] do
      assert_receive %Cyfr.Bus.Prompt{kind: :confirmation, fact: ^happened} = fact, 2_000
      projected = Prima.StreamGrant.project(grant, Map.from_struct(fact))
      assert Map.keys(projected) |> Enum.sort() == Enum.sort(stream.projection)
      assert projected["kind"] == :confirmation
      assert projected["ref"] == ref(id)
      assert projected["fact"] == happened
      refute inspect(projected) =~ id
      refute Map.has_key?(projected, "operation")
    end
  end

  test "request, confirm and cancel take the ref alone: the secret is never an argument" do
    {:ok, {_provider, %{operations: operations}}} = Sanctum.Catalog.lookup("confirmation")

    assert Enum.map(operations, & &1.action) == ~w(request confirm pending cancel)

    for operation <- operations, operation.action in ~w(request confirm cancel) do
      names = Enum.map(operation.args, & &1.name)
      assert "ref" in names, operation.action
      refute "id" in names, operation.action
    end
  end

  # ---------------------------------------------------------------------------
  # The secret, the ref and the call log
  # ---------------------------------------------------------------------------

  describe "the asking request's secret" do
    test "appears in no call row, decision or log line after cancel, confirm or repeat",
         %{session_ctx: session_ctx} do
      # Every log line, down to debug, is read for the secret.
      {secrets, log} =
        Prima.Test.Env.with_logger([level: :debug], fn ->
          with_log([level: :debug], fn -> asked_and_repeated!(session_ctx) end)
        end)

      assert {:ok, %{logs: rows}} = call(session_ctx, "call_log", "list", %{"limit" => 100})

      assert {:ok, %{decisions: decisions}} =
               call(session_ctx, "decision", "list", %{"limit" => 100})

      stored = inspect({rows, decisions}, limit: :infinity, printable_limit: :infinity)

      # The rows are this test's: the cancel and the confirm name their refs.
      for secret <- secrets, do: assert(stored =~ ref(secret))
      assert Enum.any?(rows, &(&1.tool == "vault" and &1.status == "success"))

      for secret <- secrets do
        refute stored =~ secret
        refute log =~ secret
      end
    end

    test "a client that learned the ref from the stream or the list cannot repeat with it",
         %{session_ctx: session_ctx} do
      id = asked!(session_ctx)
      listed = pending!(session_ctx, id).ref
      assert listed == ref(id)
      proven!(session_ctx, id)

      # Presented as the secret, the ref names no record: the change is
      # asked for again, and nothing is stored.
      assert {:error, {:confirmation_required, %{id: fresh}}} =
               call(
                 %{session_ctx | confirmation_id: listed},
                 "vault",
                 "create",
                 entry("prod-key")
               )

      refute fresh == id
      assert {:ok, entries} = Sanctum.Vault.list(session_ctx)
      refute Enum.any?(entries, &(&1.name == "prod-key"))
      assert row!(session_ctx, id).state == "confirmed"

      # The secret repeats it.
      assert {:ok, %{entry: %{name: "prod-key"}}} =
               call(%{session_ctx | confirmation_id: id}, "vault", "create", entry("prod-key"))
    end

    test "the secret as an argument is refused, never a record's name", %{
      session_ctx: session_ctx
    } do
      id = asked!(session_ctx)

      for {action, args} <- [
            {"request", %{"id" => id}},
            {"confirm", %{"id" => id, "answer" => "x"}},
            {"cancel", %{"id" => id}}
          ] do
        assert {:error, _refused} = call(session_ctx, action, args)
      end

      # Named by the secret where a ref belongs, the record is not found.
      assert {:error, _not_found} = call(session_ctx, "cancel", %{"ref" => id})
      assert {:error, _not_found} = call(session_ctx, "request", %{"ref" => id})
      assert row!(session_ctx, id).state == "pending"
    end
  end

  # ---------------------------------------------------------------------------
  # The signal, the preview and the account's proof
  # ---------------------------------------------------------------------------

  describe "a change a session asks for with no proof" do
    test "answers the signal; pending reads the CYFR's preview, the asker and the proof this client gives",
         %{session_ctx: session_ctx} do
      id = asked!(session_ctx)

      record = pending!(session_ctx, id)
      refute Map.has_key?(record, :id)
      assert record.operation == "vault.create"
      assert record.action == "credential_entry"
      assert record.state == "pending"
      assert record.preview["resource"] == "prod-key"
      assert record.preview["operation"] == "vault.create"
      refute inspect(record) =~ "sk-confirmation-secret"
      refute inspect(record, limit: :infinity, printable_limit: :infinity) =~ id

      # The client that asked: this session, by how it signed in and when
      # it was created.
      assert %{"kind" => "session", "name" => "passkey", "since" => since} = record.asker
      assert {:ok, %DateTime{}, 0} = DateTime.from_iso8601(since)

      # A person's browser proves it by a passkey of their account.
      assert record.methods == ["passkey"]
    end

    test "pending carries the words its operation declares, as the shared vector holds them",
         %{session_ctx: session_ctx} do
      vectors = @pending_vectors |> File.read!() |> Jason.decode!()
      record = pending!(session_ctx, asked!(session_ctx))
      names = &(&1 |> Map.keys() |> Enum.map(fn key -> to_string(key) end) |> Enum.sort())

      assert names.(record) == vectors["entry_fields"]
      assert names.(record.words) == vectors["words_fields"]

      # Each case's words are its operation's declaration, labels and all,
      # so the vector the box's screen draws from moves with them.
      for %{"entry" => entry} <- vectors["cases"] do
        words = Sanctum.Catalog.words(entry["operation"])
        declared = Map.put(words, :labels, Map.new(Map.get(words, :labels, [])))
        assert Jason.decode!(Jason.encode!(declared)) == entry["words"], entry["operation"]
      end

      [%{"entry" => credential} | _] = vectors["cases"]
      assert record.operation == credential["operation"]
      assert Jason.decode!(Jason.encode!(record.words)) == credential["words"]
      refute Map.has_key?(record.preview, "words")
    end

    test "two identical requests open two records, each listed with its own ref",
         %{session_ctx: session_ctx} do
      first = asked!(session_ctx)
      second = asked!(session_ctx)
      refute first == second

      {:ok, %{confirmations: records}} = call(session_ctx, "pending", %{})
      refs = Enum.map(records, & &1.ref)
      assert ref(first) in refs and ref(second) in refs
    end

    test "a passkey of the person's account confirms it by its ref, and the repeat under the secret goes ahead once",
         %{session_ctx: session_ctx, user: user} do
      id = asked!(session_ctx)
      %{request: request, url: url} = requested!(session_ctx, id)

      # The request is this CYFR's, to confirm, sent to the account pages'
      # sign page with the request in the fragment.
      assert request.purpose == :confirm
      assert url == directory_origin() <> "/account/sign#" <> Prima.SignIn.fragment(request)

      fragment = answered(request, user.id)

      log =
        capture_log(fn ->
          assert {:ok, %{ref: confirmed_ref, state: "confirmed"} = answer} =
                   call(session_ctx, "confirm", %{"ref" => ref(id), "answer" => fragment})

          assert confirmed_ref == ref(id)
          refute Map.has_key?(answer, :id)
        end)

      refute log =~ fragment

      # The record names the key that confirmed it and the head it was
      # verified under.
      account = TestContext.account!(user.id)
      confirmed = row!(session_ctx, id)
      assert confirmed.state == "confirmed"
      assert confirmed.head == account.head

      assert {:ok, %{entry: %{name: "prod-key"}}} =
               call(%{session_ctx | confirmation_id: id}, "vault", "create", entry("prod-key"))

      # The same record again is consumed: a new one is asked for.
      assert {:error, {:confirmation_required, %{id: again}}} =
               call(%{session_ctx | confirmation_id: id}, "vault", "create", entry("prod-key-2"))

      refute again == id
    end

    # A passkey's request carries the stored record and its title, as the
    # vector's request that names its change carries them
    # (`tests/fixtures/confirm_words.json`), and a passkey's answer to it
    # confirms the record.
    test "a passkey's request carries the record it signs and its title, as the vector's does",
         %{session_ctx: session_ctx, user: user} do
      %{"cases" => cases} = @words_vectors |> File.read!() |> Jason.decode!()
      named = Enum.find(cases, &(&1["says"] && &1["request"]["title"]))

      carried = asked!(session_ctx, "carried-key")
      %{request: request, url: url} = requested!(session_ctx, carried)
      assert url =~ "/account/sign#"

      assert request |> Prima.SignIn.encode() |> Map.keys() |> Enum.sort() ==
               named["request"] |> Map.keys() |> Enum.sort()

      assert request.record |> Map.keys() |> Enum.sort() ==
               named["request"]["record"] |> Map.keys() |> Enum.sort()

      row = row!(session_ctx, carried)
      assert request.subject == row.digest
      assert request.title == "Add the credential"
      assert request.record["id"] == ref(carried)
      assert request.record["preview"]["resource"] == "carried-key"
      {:ok, record} = Prima.Confirmation.decode(request.record)
      assert Prima.Confirmation.digest(record) == row.digest

      fragment = answered(request, user.id)

      assert {:ok, %{state: "confirmed"}} =
               call(session_ctx, "confirm", %{"ref" => ref(carried), "answer" => fragment})
    end

    test "an answer confirms once, only its own record, only under the session it was bound to",
         %{session_ctx: session_ctx, user: user, athanor: athanor} do
      id = asked!(session_ctx)
      other = asked!(session_ctx, "other-key")

      # No answer is no proof.
      assert %Prima.Refusal{class: :invalid_argument} =
               refusal(call(session_ctx, "confirm", %{"ref" => ref(id)}))

      # An answer to another record's request confirms neither.
      %{request: others} = requested!(session_ctx, other)

      assert %Prima.Refusal{reason: :answer_refused} =
               refusal(
                 call(session_ctx, "confirm", %{
                   "ref" => ref(id),
                   "answer" => answered(others, user.id)
                 })
               )

      # Delivered by another session of the same person, it is refused, and
      # the request it answered is spent.
      %{request: request} = requested!(session_ctx, id)
      fragment = answered(request, user.id)
      elsewhere = session_ctx(user, athanor)

      assert %Prima.Refusal{reason: :answer_refused} =
               refusal(call(elsewhere, "confirm", %{"ref" => ref(id), "answer" => fragment}))

      assert %Prima.Refusal{reason: :answer_refused} =
               refusal(call(session_ctx, "confirm", %{"ref" => ref(id), "answer" => fragment}))

      assert row!(session_ctx, id).state == "pending"
      assert row!(session_ctx, other).state == "pending"

      # A fresh request, answered under its session, confirms; the same
      # answer again confirms nothing more.
      %{request: request} = requested!(session_ctx, id)
      fragment = answered(request, user.id)

      assert {:ok, %{state: "confirmed"}} =
               call(session_ctx, "confirm", %{"ref" => ref(id), "answer" => fragment})

      assert {:error, _replayed} =
               call(session_ctx, "confirm", %{"ref" => ref(id), "answer" => fragment})
    end

    test "an answer by another person's account confirms nothing", %{session_ctx: session_ctx} do
      id = asked!(session_ctx)
      %{user: someone} = signed_in!()
      %{request: request} = requested!(session_ctx, id)

      assert %Prima.Refusal{reason: :answer_refused} =
               refusal(
                 call(session_ctx, "confirm", %{
                   "ref" => ref(id),
                   "answer" => answered(request, someone.id)
                 })
               )

      assert row!(session_ctx, id).state == "pending"
    end

    test "an MCP caller meeting a sensitive change receives the signal with its id, never a success",
         %{session_ctx: session_ctx} do
      name = "mcp-issuer-#{System.unique_integer([:positive])}"

      # An admin key, which may mint keys, minting one.
      opts = %{name: name, scope: ["admin"]}

      issuing =
        TestContext.confirmed(
          session_ctx,
          :credential_issuance,
          TestContext.key_creation(opts)
        )

      {:ok, %{api_key: raw}} = Sanctum.ApiKey.create(issuing, opts)
      {:ok, key_ctx} = Sanctum.Caller.establish(instance(), {:api_key, raw}, via: :mcp)

      message = %Prima.MCP.Message{
        type: :request,
        id: 9,
        method: "tools/call",
        params: %{"name" => "key", "arguments" => %{"action" => "create", "name" => "minted"}}
      }

      assert {:error, :confirmation_required, sentence, data} =
               Emissary.MCP.Router.dispatch(key_ctx, message)

      assert %{"tag" => "confirmation_required", "payload" => %{"id" => id}} =
               data |> Jason.encode!() |> Jason.decode!()

      # The secret rides the signal's data alone, never its sentence, and
      # the person's other clients read the record by its ref, naming the
      # key that asked.
      assert is_binary(id)
      refute sentence =~ id
      assert pending!(session_ctx, id).asker == %{"kind" => "key", "name" => name}

      {:ok, keys} = Sanctum.ApiKey.list(key_ctx)
      refute Enum.any?(keys, &(&1.name == "minted"))
    end
  end

  # ---------------------------------------------------------------------------
  # Cancel and another person
  # ---------------------------------------------------------------------------

  describe "the one step" do
    # A program definition asked for under `ctx`, its preview marked known
    # as the deciding site marks a change CYFR ships, or not.
    defp program_asked!(ctx, known, operation \\ "programs.create") do
      change = %{
        operation: operation,
        arguments: %{"name" => "claude-code", "n" => System.unique_integer([:positive])},
        resource: "claude-code",
        known: known
      }

      assert {:error, {:confirmation_required, %{id: id}}} =
               Sanctum.Consent.confirm_program_definition(ctx, change)

      ref(id)
    end

    defp one_step(ctx, ref) do
      {:ok, %{confirmations: [entry]}} = call(ctx, "pending", %{"request" => ref})
      entry.one_step
    end

    test "is this client's own press on a change CYFR ships, and nothing else",
         %{session_ctx: page, user: user, athanor: athanor} do
      known = program_asked!(page, true)
      plain = program_asked!(page, false)

      # The session that asked, reading the record it asked for.
      assert one_step(page, known)
      refute one_step(page, plain)

      # Another session of the person: not its own press.
      refute one_step(session_ctx(user, athanor), known)

      # A device of the person whose unlock did not make the asking
      # session: not its own press.
      %{ctx: device, client_id: client_id} = Sanctum.Test.Devices.paired!(user.id)
      refute one_step(device, known)

      # The app's page, a session this device's unlock made, asks: the
      # device reads it as its own press. (An unlock reserves its session
      # and the redemption names the client; here the row is named so.)
      {:ok, unlocked} = TestContext.create_session(page)
      hash = :crypto.hash(:sha256, unlocked.token)

      {1, _} =
        Arca.Repo.update_all(
          from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
          set: [client_id: client_id]
        )

      {:ok, app_page} =
        Sanctum.Caller.establish(instance(), unlocked.token,
          focus: athanor.id,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      in_app = program_asked!(app_page, true)
      assert one_step(device, in_app)
      refute one_step(page, in_app)

      # Only an add is the one step, however its preview reads.
      refute one_step(page, program_asked!(page, true, "programs.update"))

      # A session that no longer stands makes no step of its own.
      {1, _} = Arca.Repo.delete_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))
      refute one_step(device, in_app)

      # Once confirmed, it waits for its asker alone: no step is left.
      TestContext.prove!(page, known)
      refute one_step(page, known)
    end
  end

  describe "cancel and another person" do
    test "cancel ends a record once, by its ref", %{session_ctx: session_ctx} do
      id = asked!(session_ctx)
      named = ref(id)

      assert {:ok, %{ref: ^named, state: "cancelled"} = answer} =
               call(session_ctx, "cancel", %{"ref" => named})

      refute Map.has_key?(answer, :id)

      assert %Prima.Refusal{reason: :not_pending} =
               refusal(call(session_ctx, "cancel", %{"ref" => named}))

      {:ok, %{confirmations: records}} = call(session_ctx, "pending", %{})
      refute Enum.any?(records, &(&1.ref == named))
    end

    test "another person reads, asks for, proves and cancels none of a person's records", %{
      session_ctx: session_ctx
    } do
      id = asked!(session_ctx)
      named = ref(id)
      %{user: other, session_ctx: other_ctx} = signed_in!()

      {:ok, %{confirmations: theirs}} = call(other_ctx, "pending", %{})
      refute Enum.any?(theirs, &(&1.ref == named))

      assert {:error, _} = call(other_ctx, "request", %{"ref" => named})

      %{request: request} = requested!(session_ctx, id)

      assert {:error, _} =
               call(other_ctx, "confirm", %{
                 "ref" => named,
                 "answer" => answered(request, other.id)
               })

      assert {:error, _} = call(other_ctx, "cancel", %{"ref" => named})
      assert row!(session_ctx, id).state == "pending"
    end

    test "a ref that names no record is refused", %{session_ctx: session_ctx} do
      id = asked!(session_ctx)

      # A ref that names no record, here or anywhere.
      unknown = ref("cnf_" <> Encoding.b64(:crypto.strong_rand_bytes(32)))

      for action <- ~w(request cancel) do
        assert %Prima.Refusal{class: :not_found} =
                 refusal(call(session_ctx, action, %{"ref" => unknown}))
      end

      assert row!(session_ctx, id).state == "pending"
    end
  end

  # The deployment's directory, whose account pages a browser is sent to.
  defp directory_origin do
    {origin, _path} = Encoding.directory_origin(Sanctum.directory_url())
    origin
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action of confirmation answers" do
    # A caller shown one action learns of no other from the words of its
    # answers (an argument's words are main's, written for every action
    # that shares the argument).
    test "a view of one action names no other action in an answer's description" do
      tool = declared_tool()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{session_ctx: ctx, user: user} do
      held = fn action, entry, args ->
        Prima.Test.Answers.assert_answer(
          Sanctum.Provider,
          "confirmation",
          action,
          entry,
          call(ctx, action, args)
        )
      end

      id = asked!(ctx)
      assert %{confirmations: [_ | _]} = held.("pending", "open", %{})
      assert %{confirmations: [_]} = held.("pending", "open", %{"request" => ref(id)})
      %{request: encoded} = held.("request", "minted", %{"ref" => ref(id)})
      {:ok, request} = Prima.SignIn.decode(encoded)
      held.("confirm", "proven", %{"ref" => ref(id), "answer" => answered(request, user.id)})
      held.("cancel", "ended", %{"ref" => ref(asked!(ctx, "ended-key"))})
    end
  end

  defp declared_tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "confirmation"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
