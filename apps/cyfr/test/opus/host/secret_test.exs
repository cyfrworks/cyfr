# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.SecretTest do
  @moduledoc """
  A guest holds a credential's field only through `secret_get`
  (`Opus.Host`), each get its own guarded call: the field of a need its
  manifest declares to disclose, after the line `secret <need>`, read
  from the entry the answer chose, added to the attempt's masking set and
  the run marked as holding a credential before the reply. A field no
  declared need holds, and a field of a need CYFR only attaches, are
  refused before any card; a need that both attaches and discloses is
  read. A run that holds a credential calls no reagent and no
  tool, and what it emits is masked. An OAuth token is dispensed so too,
  after the line `credential <need> <provider>` of the need declared for
  its provider, and never for a need CYFR only attaches: refused before
  any card and recorded. Of two needs of one provider, or holding one
  field, the one the reagent reads is read, and one CYFR only attaches is
  passed over.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.AttemptFixtures

  @secret "sk-secret-canary-0123456789"

  @needs %{
    # Attach-only needs that sort first beside the provider's and the
    # field's needs the reagent reads (`gh`, `api`).
    "akey" => %{
      "type" => "api_key:upstream.test",
      "reason" => "to call the upstream with your key",
      "fields" => ["KEY"],
      "hosts" => ["upstream.test"],
      "attach" => %{"in" => "header", "name" => "x-upstream-key", "template" => "{value}"}
    },
    "cal" => %{
      "type" => "oauth:google",
      "reason" => "to read your calendar for you",
      "scopes" => ["fixture.scope"],
      "hosts" => ["www.googleapis.com"],
      "attach" => %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}
    },
    "api" => %{
      "type" => "api_key:upstream.test",
      "reason" => "to sign the upstream's requests",
      "fields" => ["KEY"],
      "hosts" => ["upstream.test"],
      "disclose" => true
    },
    "hooked" => %{
      "type" => "api_key:upstream.test",
      "reason" => "to call the upstream with your key",
      "fields" => ["HOOK"],
      "hosts" => ["upstream.test"],
      "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
    },
    "signed" => %{
      "type" => "api_key:upstream.test",
      "reason" => "to sign the upstream's requests and its own payloads",
      "fields" => ["SIGN"],
      "hosts" => ["upstream.test"],
      "attach" => %{"in" => "header", "name" => "x-signature-key", "template" => "{value}"},
      "disclose" => true
    },
    "gh" => %{
      "type" => "oauth:google",
      "reason" => "to read your calendar",
      "scopes" => ["fixture.scope"],
      "hosts" => ["www.googleapis.com"],
      "disclose" => true
    },
    "mail" => %{
      "type" => "oauth:microsoft",
      "reason" => "to send mail as you",
      "scopes" => ["fixture.scope"],
      "hosts" => ["graph.microsoft.com"],
      "attach" => %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}
    }
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Cyfr.Test.QuestionFixtures.isolate!()
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    {:ok, ctx: ctx}
  end

  # A reagent declaring `@needs`, shipped into the person's athanor, and a
  # watched run of it under the authority its manifest grants: each need
  # unbound, as `Sanctum.Authority.Manifest` offers it. With `:share_use`
  # a visit's root (`Cyfr.Test.Visit.use!/2`), and with `:parent_execution_id`, `:parent_attempt` and
  # `:root_execution_id` that root's child (`AttemptFixtures.attached!/1`).
  defp run!(ctx, opts \\ []) do
    name = "secret-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "caps" => %{
        "egress" => %{
          "domains" => ["upstream.test", "www.googleapis.com", "graph.microsoft.com"],
          "methods" => ["GET"],
          "schemes" => ["https"]
        }
      },
      "needs" => @needs
    }

    {:ok, reagent} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest: manifest
      )

    source = "r:local." <> name

    rows = %{
      source => %{manifest: Jason.encode!(manifest), release_digest: reagent.release_digest}
    }

    {:ok, blob} =
      Sanctum.Authority.Manifest.build(ctx, %{source => reagent.release_digest}, source,
        rows: rows
      )

    {:ok, %Prima.Authority.Blob.Edge{needs: needs}} = Prima.Authority.Blob.ingress(blob, source)

    ctx
    |> then(
      &AttemptFixtures.attached!(
        [
          ctx: &1,
          authority: %{
            Prima.Authority.zero()
            | resources: %Prima.Authority.Blob.Edge{needs: needs}
          },
          entry_ref: Prima.EntryRef.build("r", "local", name, "1.0.0"),
          release_digest: reagent.release_digest
        ] ++
          Keyword.take(opts, [
            :timeout_ms,
            :share_use,
            :parent_execution_id,
            :parent_attempt,
            :root_execution_id
          ])
      )
    )
    |> Map.put(:reagent, reagent)
  end

  # The person's own disclosed entry holding `field`, fitting the need
  # `api` (or `signed` for `SIGN`).
  defp entry!(ctx, field \\ "KEY") do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "upstream key #{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{field => @secret},
        disclose: true,
        destination: %{"hosts" => ["upstream.test"], "scheme" => "https"}
      })

    entry
  end

  # The person's own disclosed OAuth entry fitting the need `gh`.
  defp oauth_entry!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "calendar #{System.unique_integer([:positive])}",
        kind: "oauth",
        provider_hint: "google",
        oauth: %{"access_token" => "ya29.tok"},
        oauth_scopes: ["fixture.scope"],
        disclose: true,
        destination: %{"hosts" => ["www.googleapis.com"], "scheme" => "https"}
      })

    entry
  end

  # The person's own OAuth entry fitting the need `mail`, disclosed, with
  # the endpoints a provider with no preset names.
  defp mail_entry!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "mail #{System.unique_integer([:positive])}",
        kind: "oauth",
        provider_hint: "microsoft",
        oauth: %{"access_token" => "eyJ.mail-token"},
        oauth_endpoints: %{
          "authorize_url" => "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
          "token_url" => "https://login.microsoftonline.com/common/oauth2/v2.0/token"
        },
        oauth_scopes: ["fixture.scope"],
        disclose: true,
        destination: %{"hosts" => ["graph.microsoft.com"], "scheme" => "https"}
      })

    entry
  end

  # The person's standing always for `line` (`secret api` unless named)
  # and the run's caller, naming `entry`.
  defp always!(fixture, line \\ "secret api", entry) do
    {:ok, caller} = Opus.Record.caller(fixture.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               fixture.ctx,
               "local",
               fixture.reagent.name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller},
               %{vault_entry_id: entry.id}
             )
  end

  defp get(fixture, ask_no, field),
    do: AttemptFixtures.call(fixture, "secret_get", %{"ask_no" => ask_no, "field" => field})

  defp waiting(ctx) do
    {:ok, waiting} = Sanctum.Questions.pending(ctx)
    waiting
  end

  # Each `[:cyfr, :opus, :secret, stage]` the attempt emits, sent here.
  defp audits! do
    test = self()
    handler = "secret-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:cyfr, :opus, :secret, :dispensed], [:cyfr, :opus, :secret, :denied]],
      fn [_, _, _, stage], _measurements, metadata, _config ->
        send(test, {:secret, stage, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  test "each get asks, and the answer covers its number until the get spends it", %{ctx: ctx} do
    fixture = run!(ctx)
    entry = entry!(ctx)

    assert get(fixture, 1, "KEY") == %{"v" => 4, "error" => "asked", "ask_no" => 1}
    assert [%{ref: ref, preview: %{line: "secret api"}}] = waiting(ctx)

    {:ok, once} = Prima.Question.Answer.decode(%{"effect" => "allow", "lasts" => "once"})

    assert {:ok, _answered} =
             Sanctum.Questions.answer(ctx, ref, once, %{vault_entry_id: entry.id})

    assert get(fixture, 1, "KEY") == %{"v" => 4, "ok" => @secret}
    assert get(fixture, 1, "KEY") == %{"v" => 4, "error" => "spent", "ask_no" => 1}
    assert get(fixture, 2, "KEY") == %{"v" => 4, "error" => "asked", "ask_no" => 2}
  end

  test "with always naming the entry, each get passes unasked under a number of its own", %{
    ctx: ctx
  } do
    fixture = run!(ctx)
    always!(fixture, entry!(ctx))
    audits!()

    for ask_no <- [1, 2], do: assert(get(fixture, ask_no, "KEY") == %{"v" => 4, "ok" => @secret})

    assert get(fixture, 1, "KEY") == %{"v" => 4, "error" => "spent", "ask_no" => 1}
    assert waiting(ctx) == []
    assert_received {:secret, :dispensed, %{field: "KEY"} = audit}
    refute inspect(audit) =~ @secret
  end

  test "a field no declared need holds and a field of an attached need are refused before any card",
       %{ctx: ctx} do
    fixture = run!(ctx)
    audits!()

    assert %{"error" => "guest_error", "type" => "secret_denied", "message" => "NOPE"} =
             get(fixture, 1, "NOPE")

    assert %{"error" => "guest_error", "type" => "disclosure_refused", "message" => "HOOK"} =
             get(fixture, 2, "HOOK")

    assert waiting(ctx) == []
    assert_received {:secret, :denied, %{field: "NOPE", reason: "secret_denied"}}
    assert_received {:secret, :denied, %{field: "HOOK", reason: "disclosure_refused"}}
    refute_received {:secret, :dispensed, _}

    # Neither refusal bound its number: a get of a declared field under
    # it asks its line.
    assert get(fixture, 1, "KEY") == %{"v" => 4, "error" => "asked", "ask_no" => 1}
  end

  test "a field of a need that both attaches and discloses is read under its line", %{ctx: ctx} do
    fixture = run!(ctx)
    always!(fixture, "secret signed", entry!(ctx, "SIGN"))

    assert get(fixture, 1, "SIGN") == %{"v" => 4, "ok" => @secret}
  end

  test "a run that got a secret calls no reagent and no tool, and its output is masked", %{
    ctx: ctx
  } do
    fixture = run!(ctx)
    always!(fixture, entry!(ctx))

    assert %{"v" => 4, "ok" => @secret} = get(fixture, 1, "KEY")

    assert %{"error" => "guest_error", "type" => "credential_holder"} =
             AttemptFixtures.call(fixture, "admit_child", %{
               "reference" => fixture.entry_ref,
               "function" => "api#run",
               "args" => %{},
               "child_key" => "ck_#{System.unique_integer([:positive])}"
             })

    assert %{"error" => "guest_error", "type" => "credential_holder"} =
             AttemptFixtures.call(fixture, "tool_call", %{
               "name" => "system",
               "action" => "status",
               "args" => %{}
             })

    assert %{"ok" => %{"said" => "[REDACTED]"}} =
             AttemptFixtures.call(fixture, "complete", %{
               "outcome" =>
                 AttemptFixtures.outcome(fixture, "completed", %{"output" => %{"said" => @secret}})
             })
  end

  test "a token's line names its provider's need, and the token is masked before it is answered",
       %{ctx: ctx} do
    fixture = run!(ctx)

    assert AttemptFixtures.call(fixture, "oauth_token", %{"ask_no" => 1, "provider" => "google"}) ==
             %{"v" => 4, "error" => "asked", "ask_no" => 1}

    assert [%{preview: %{line: "credential gh google"}}] = waiting(ctx)

    fresh = run!(ctx)
    always!(fresh, "credential gh google", oauth_entry!(ctx))

    assert %{"v" => 4, "ok" => "ya29.tok"} =
             AttemptFixtures.call(fresh, "oauth_token", %{"ask_no" => 1, "provider" => "google"})

    # A provider no declared need names asks nobody.
    assert %{"error" => "guest_error", "type" => "oauth_error"} =
             AttemptFixtures.call(fresh, "oauth_token", %{"ask_no" => 2, "provider" => "github"})

    assert %{"ok" => %{"said" => "[REDACTED]"}} =
             AttemptFixtures.call(fresh, "complete", %{
               "outcome" =>
                 AttemptFixtures.outcome(fresh, "completed", %{
                   "output" => %{"said" => "ya29.tok"}
                 })
             })
  end

  test "a token of a need CYFR only attaches is refused before any card, even with an " <>
         "entry its line allows",
       %{ctx: ctx} do
    fixture = run!(ctx)
    always!(fixture, "credential mail microsoft", mail_entry!(ctx))
    audits!()

    assert %{"error" => "guest_error", "type" => "disclosure_refused", "message" => "microsoft"} =
             AttemptFixtures.call(fixture, "oauth_token", %{
               "ask_no" => 1,
               "provider" => "microsoft"
             })

    assert waiting(ctx) == []

    # Recorded for the attempt as a field's refusal is, by the provider
    # the guest asked for.
    assert_received {:secret, :denied, %{provider: "microsoft", reason: "disclosure_refused"}}
    refute_received {:secret, :dispensed, _}

    # The refusal bound no number: a token of a need the reagent reads
    # itself asks its line under it.
    assert AttemptFixtures.call(fixture, "oauth_token", %{"ask_no" => 1, "provider" => "google"}) ==
             %{"v" => 4, "error" => "asked", "ask_no" => 1}
  end

  test "a token and a field are read under the need the reagent reads, passing over one of " <>
         "the same provider or field CYFR only attaches",
       %{ctx: ctx} do
    fixture = run!(ctx)
    always!(fixture, "credential gh google", oauth_entry!(ctx))
    always!(fixture, entry!(ctx))

    assert %{"v" => 4, "ok" => "ya29.tok"} =
             AttemptFixtures.call(fixture, "oauth_token", %{"ask_no" => 1, "provider" => "google"})

    assert get(fixture, 2, "KEY") == %{"v" => 4, "ok" => @secret}
  end

  # A visit's run is its owner's (`Opus.Tincture`): a key another person
  # shared with the owner is never passed on to the person visiting, not
  # as a field nor as a token. No door lets an answer naming a share stand
  # for a line the reagent reads itself, so the answers are written to the
  # store as any could have been.
  test "a visit's root and its child, each with an answer naming a share, are refused the " <>
         "share's field and token, stopping at once with the visitor named",
       %{ctx: ctx} do
    third = someone_else!(ctx)
    visitor = someone_else!(ctx)

    {:ok, theirs} =
      Sanctum.TestContext.create_vault(third, %{
        name: "theirs",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => @secret},
        destination: %{
          "hosts" => ["upstream.test"],
          "scheme" => "https",
          "methods" => ["GET"],
          "paths" => ["/"]
        }
      })

    share = Arca.Test.Shares.share!(Sanctum.Context.actor(third), theirs.id)
    root = run!(ctx, share_use: Cyfr.Test.Visit.use!(ctx, visitor.user_id))
    parent = run!(ctx, share_use: Cyfr.Test.Visit.use!(ctx, visitor.user_id))

    child =
      run!(ctx,
        parent_execution_id: parent.execution_id,
        parent_attempt: parent.attempt,
        root_execution_id: parent.execution_id
      )

    for fixture <- [root, child], line <- ["secret api", "credential gh google"] do
      {:ok, caller} = Opus.Record.caller(fixture.record)

      {:ok, _standing} =
        Arca.Questions.put_standing(
          Sanctum.Context.actor(ctx),
          %{
            publisher: "local",
            kind: "r",
            name: fixture.reagent.name,
            line: line,
            declaration_digest: Sanctum.Questions.line_digest(line),
            caller: Prima.Question.Caller.encode(caller),
            effect: "allow",
            share_id: share.id,
            until: nil
          },
          verify: fn -> :ok end
        )
    end

    assert get(child, 1, "KEY") == %{"v" => 4, "error" => "asked", "ask_no" => 1}

    assert AttemptFixtures.call(root, "oauth_token", %{"ask_no" => 1, "provider" => "google"}) ==
             %{"v" => 4, "error" => "asked", "ask_no" => 1}

    # Each stopped its run at once, its question left to the owner and
    # naming the visitor, and named no entry.
    lines =
      for fixture <- [child, root] do
        assert {:error, %Prima.Refusal{message: "Stopped at a question for " <> _}} =
                 Cyfr.Test.AttemptWaiter.await(fixture.pid, fixture.close)

        assert [%{state: "left", visitor_id: visiting, share_id: nil, line: line}] =
                 Arca.Repo.all(
                   from(q in Arca.Schemas.Question, where: q.attempt_id == ^fixture.attempt)
                 )

        assert visiting == visitor.user_id
        line
      end

    assert lines == ["secret api", "credential gh google"]

    # The child's stop ended its root with the same words.
    assert {:error, %Prima.Refusal{message: "Stopped at a question for " <> _}} =
             Cyfr.Test.AttemptWaiter.await(parent.pid, parent.close)
  end

  # Another person of the CYFR, in an athanor of their own, as `ctx`
  # would be theirs.
  defp someone_else!(ctx) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|secret-#{n}",
        provider: "github",
        email: "secret#{n}@example.com",
        verified: true
      })

    %{ctx | user_id: user.id, athanor_id: Sanctum.Test.People.athanor!(user).id}
  end

  for {op, args} <- [
        {"secret_get", %{"ask_no" => 1, "field" => "KEY"}},
        {"oauth_token", %{"ask_no" => 1, "provider" => "google"}}
      ] do
    test "a run whose time ends at its first #{op} question closes as not answered", %{ctx: ctx} do
      fixture = run!(ctx, timeout_ms: 1_500)

      assert %{"error" => "asked"} =
               AttemptFixtures.call(fixture, unquote(op), unquote(Macro.escape(args)))

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence == Opus.Close.unanswered_sentence(false)
    end
  end
end
