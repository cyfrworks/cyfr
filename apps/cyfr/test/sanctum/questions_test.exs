# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.QuestionsTest do
  @moduledoc """
  A reagent's questions decided and answered, called directly with no
  runner (`Sanctum.Questions`) and through the gate (`question.*`): every
  exit and refusal of an ask, the answer door and who may use it, the
  match of a standing answer, the fresh confirmation the widest answer
  takes, the announcements after each winning write, and a removed
  reagent's answers.
  """

  use ExUnit.Case, async: false

  alias Prima.Question.Answer
  alias Sanctum.Context
  alias Sanctum.Questions
  alias Sanctum.TestContext
  alias Sanctum.TestContext.Authenticator

  @events [
    [:cyfr, :sanctum, :question, :opened],
    [:cyfr, :sanctum, :question, :answered],
    [:cyfr, :sanctum, :question, :expired],
    [:cyfr, :sanctum, :question, :withdrawn]
  ]
  @reagent "r:local.tables:1.0.0"
  @mailer "r:local.mailer:1.0.0"
  @asks [
    %{"name" => "delete_table", "title" => "delete a table"},
    %{"name" => "delete_rows", "title" => "delete rows from a table"}
  ]

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()

    base = Path.join(System.tmp_dir!(), "questions_#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :ok)
      Prima.Test.RateLimiter.reset!()
      File.rm_rf!(base)
    end)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})

    Cyfr.Test.SeedBundle.isolate!()
    Sanctum.Test.Newcomers.directory!()

    person = person!("questions")
    reagent = ship!(person.ctx, "tables", "1.0.0", @asks)
    pid = self()

    # The handler runs in the announcing process, so a refute that follows
    # the return of the call that would announce needs no wait.
    :telemetry.attach_many(
      {__MODULE__, pid},
      @events,
      fn event, _measurements, meta, _config ->
        send(pid, {:question, List.last(event), meta, Arca.Repo.in_transaction?()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, pid}) end)

    Map.merge(person, %{release: reagent.release_digest})
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  # A person with their own athanor, an account whose passkey answers here,
  # and the context their session establishes there.
  defp person!(tag) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{tag}-#{n}",
        provider: "github",
        email: "#{tag}#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)
    _account = TestContext.account!(user.id)
    %{user: user, athanor: athanor, ctx: session!(user, athanor)}
  end

  # A visit's use of a share of `ctx`'s athanor by `visitor_id`, as the
  # admission of a visit's root names it (`Cyfr.Test.Visit.use!/2`).
  defp visit(_ctx, nil), do: []
  defp visit(ctx, visitor_id), do: [share_use: Cyfr.Test.Visit.use!(ctx, visitor_id)]

  # A session of the person in their athanor: its context, as a page's
  # sign-in establishes it.
  defp session!(user, athanor) do
    built =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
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
      Sanctum.Caller.establish(built.instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    ctx
  end

  defp ship!(ctx, name, version, asks) do
    manifest = %{"name" => name, "version" => version, "publisher" => "local", "asks" => asks}

    {:ok, reagent} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, version,
        manifest: manifest,
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    reagent
  end

  # A running root of the reagent in the person's athanor, with its
  # current attempt, as the host hands it to an ask: a visit's when
  # `visitor_id` names its visitor, admitted with that person's use of a
  # share (`visit/2`), and with `parent`, a running root's child, its row
  # naming no visitor.
  defp run!(%{ctx: ctx, release: release}, opts \\ []) do
    id = Prima.UUID7.execution_id()
    parent = Keyword.get(opts, :parent)
    root = if parent, do: parent.root_execution_id, else: id

    {lineage, under} =
      if parent,
        do: {%{parent_execution_id: parent.execution_id}, [parent_attempt: parent.attempt_id]},
        else: {%{}, visit(ctx, Keyword.get(opts, :visitor_id))}

    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Context.internal(ctx.instance, athanor_id: ctx.athanor_id, scope: :athanor, via: :system)
      )

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        Map.merge(lineage, %{
          id: id,
          turn_id: Keyword.get(opts, :turn_id),
          root_execution_id: root,
          reference: Keyword.get(opts, :reference, @reagent),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#run",
          origin: :interactive
        }),
        under ++
          [
            boot_id: "node@test",
            lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
            grant: grant,
            verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
          ]
      )

    %{
      execution_id: id,
      attempt_id: attempt.attempt,
      root_execution_id: root,
      reagent_ref: Keyword.get(opts, :reference, @reagent),
      release_digest: Keyword.get(opts, :release, release),
      caller: Keyword.get(opts, :caller, "person"),
      deadline: Keyword.get(opts, :deadline, DateTime.add(DateTime.utc_now(), 600, :second))
    }
  end

  defp request(attrs \\ %{}) do
    base = %{
      line: {:ask, "delete_table"},
      summary: "Drop the table users in the project acme",
      operation: "DROP TABLE users;\n\t-- whole",
      masked: false
    }

    request = Map.merge(base, attrs)

    Map.put_new(
      request,
      :request_digest,
      Base.encode16(:crypto.hash(:sha256, inspect(request)), case: :lower)
    )
  end

  # The context a run asks under: the person it acts as, its root's origin.
  defp asking(ctx, origin \\ :interactive), do: %{ctx | origin: origin}

  defp end!(ctx, run, status \\ "cancelled") do
    Arca.Execution.record_end(
      Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
      run.execution_id,
      status,
      %{completed_at: DateTime.utc_now(), duration_ms: 1},
      run.attempt_id,
      grant: :stored,
      verify: fn _grant -> :ok end
    )
  end

  defp call(ctx, action, args),
    do: Sanctum.Gate.call_external("question", ctx, Map.put(args, "action", action))

  defp row(ctx, ref) do
    {:ok, row} = Arca.Questions.get(Context.actor(ctx), ref)
    row
  end

  defp rows(ctx) do
    import Ecto.Query

    Arca.Repo.all(
      from(q in Arca.Schemas.Question, where: q.athanor_id == ^ctx.athanor_id, select: q.ref)
    )
  end

  defp standing(ctx, publisher \\ "local", name \\ "tables") do
    {:ok, rows} = Arca.Questions.standing(Context.actor(ctx), ctx.user_id, publisher, "r", name)
    rows
  end

  # The digest of an action's words as the fixture's reagent declares
  # them: what a page that rendered them sends.
  defp shown(action) do
    title = Enum.find_value(@asks, "drop a database", &(&1["name"] == action && &1["title"]))
    Prima.Manifest.Asks.digest(%{name: action, title: title})
  end

  defp answer(json), do: elem(Answer.decode(json), 1)
  defp once(effect), do: answer(%{"effect" => effect, "lasts" => "once"})

  # Whether `pid` is inside `Questions.wait/4`, asleep between two reads
  # of its question.
  defp between_reads?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        frames = for {module, function, _arity, _location} <- stack, do: {module, function}
        {Process, :sleep} in frames and {Sanctum.Questions, :poll} in frames

      nil ->
        false
    end
  end

  defp hour_from_now,
    do: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

  defp put!(ctx, attrs) do
    {:ok, row} =
      Arca.Questions.put_standing(
        Context.actor(ctx),
        Map.merge(
          %{
            publisher: "local",
            kind: "r",
            name: "tables",
            line: "ask delete_table",
            declaration_digest:
              Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"}),
            caller: "any",
            effect: "allow",
            until: nil
          },
          attrs
        ),
        verify: fn -> :ok end
      )

    row
  end

  defp open!(person, opts \\ []) do
    run = run!(person, opts)
    assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request())
    assert_receive {:question, :opened, %{ref: ^ref}, false}
    {run, ref}
  end

  defp always(effect), do: answer(%{"effect" => effect, "lasts" => "always"})

  # A webhook of the person's athanor that they created: its slug.
  defp webhook!(person) do
    slug = "wh_#{System.unique_integer([:positive])}"

    :ok =
      Arca.WebhookStorage.create_webhook(person.ctx.instance, %{
        name: slug,
        slug: slug,
        target_ref: @reagent,
        function: "api#run",
        secret_encrypted: "sealed",
        athanor_id: person.athanor.id,
        created_by: person.user.id
      })

    slug
  end

  defp execution(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id)

  defp hook_name(person, id) do
    {:ok, %{name: name}} =
      Arca.WebhookStorage.get_created_webhook(Context.actor(person.ctx), person.ctx.user_id, id)

    name
  end

  defp by_key(person, run, n),
    do: Arca.Questions.by_key(Context.actor(person.ctx), person.ctx.user_id, run.attempt_id, n)

  # A reagent that needs an API key for api.example.com, attached to its
  # requests: its release digest.
  defp ship_needing!(ctx) do
    {:ok, reagent} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "mailer", "1.0.0",
        manifest: mailer_manifest(),
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    reagent.release_digest
  end

  defp mailer_manifest do
    %{
      "name" => "mailer",
      "version" => "1.0.0",
      "publisher" => "local",
      "caps" => %{"egress" => %{"domains" => ["api.example.com"]}},
      "needs" => %{
        "key" => %{
          "type" => "api_key:example.com",
          "reason" => "to send mail",
          "hosts" => ["api.example.com"],
          "fields" => ["key"],
          "attach" => %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}
        }
      }
    }
  end

  # An own API key entry for api.example.com, holding `key`, labelled for
  # the provider `example.com` unless `provider` says another, and
  # attach-only unless `over` says otherwise.
  defp vault_entry!(ctx, name, provider \\ "example.com", over \\ %{}) do
    {:ok, entry} =
      Arca.VaultStorage.put(
        Context.actor(ctx),
        Map.merge(
          %{
            name: name,
            kind: "api_key",
            provider_hint: provider,
            sealed_payload: "sealed-bytes",
            binding_digest: "sha256:d0",
            field_names: ~s(["key"]),
            destination: Arca.Test.Shares.destination()
          },
          over
        )
      )

    entry
  end

  defp credential(person, run, n, line, connection) do
    Questions.ask(
      asking(person.ctx),
      run,
      n,
      request(%{line: line, connection: connection, summary: "GET https://api.example.com/v1/"})
    )
  end

  # The confirmation's secret, the record proven by the person's passkey.
  defp proven!(ctx, id) do
    ref = Prima.Confirmation.ref(id)

    assert {:ok, %{request: encoded}} =
             Sanctum.Gate.call_external("confirmation", ctx, %{
               "action" => "request",
               "ref" => ref
             })

    {:ok, request} = Prima.SignIn.decode(encoded)
    account = TestContext.account!(ctx.user_id)

    fragment =
      account.authenticator
      |> Authenticator.answer(request, account.identifier)
      |> Prima.SignIn.fragment()

    assert {:ok, %{state: "confirmed"}} =
             Sanctum.Gate.call_external("confirmation", ctx, %{
               "action" => "confirm",
               "ref" => ref,
               "answer" => fragment
             })
  end

  # ---------------------------------------------------------------------------
  # An ask
  # ---------------------------------------------------------------------------

  describe "an ask" do
    test "opens a question for an interactive run, announced once after the commit", person do
      run = run!(person)
      assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request())

      assert_receive {:question, :opened, meta, false}
      assert meta.ref == ref
      assert meta.athanor_id == person.ctx.athanor_id
      assert meta.user_id == person.ctx.user_id
      assert meta.label == "tables wants to delete a table"
      assert %DateTime{} = meta.opened_at
      assert DateTime.compare(meta.expires_at, run.deadline) == :eq
      refute_received {:question, _, _, _}

      stored = row(person.ctx, ref)
      assert stored.state == "open"
      assert stored.title == "delete a table"
      assert stored.caller == "person"
      assert stored.operation == "DROP TABLE users;\n\t-- whole"
    end

    test "is refused none(invalid), with no row, for each malformed request", person do
      run = run!(person)

      for {label, run, ask_no, request} <- [
            {"ask number", run, 0, request()},
            {"action", run, 1, request(%{line: {:ask, "Delete"}})},
            {"no line", run, 1, request(%{line: {:nope, "x"}})},
            {"a turn's line", run, 1, request(%{line: {:tool, "notes.keep"}})},
            {"connection", run, 1, request(%{connection: ""})},
            {"long summary", run, 1, request(%{summary: String.duplicate("a", 201)})},
            {"two-line summary", run, 1, request(%{summary: "one\ntwo"})},
            {"direction override", run, 1, request(%{summary: "x\u202Ey"})},
            {"line separator in summary", run, 1, request(%{summary: "one\u2028two"})},
            {"paragraph separator in summary", run, 1, request(%{summary: "one\u2029two"})},
            {"next line in summary", run, 1, request(%{summary: "one\u0085two"})},
            {"control in operation", run, 1, request(%{operation: "DROP\a"})},
            {"zero width in operation", run, 1, request(%{operation: "DROP\u200B"})},
            {"digest", run, 1, request(%{request_digest: "nothex"})},
            {"caller", %{run | caller: "any"}, 1, request()},
            {"release digest", %{run | release_digest: "abc"}, 1, request()}
          ] do
        assert Questions.ask(asking(person.ctx), run, ask_no, request) ==
                 {:answer, {:none, :invalid}},
               label
      end

      assert rows(person.ctx) == []
      refute_received {:question, _, _, _}
    end

    test "a summary of 200 characters and an operation of lines and tabs are asked", person do
      run = run!(person)
      operation = "a\r\nb\tc\u2028d\u2029e"

      assert {:pending, ref} =
               Questions.ask(
                 asking(person.ctx),
                 run,
                 1,
                 request(%{summary: String.duplicate("é", 200), operation: operation})
               )

      assert row(person.ctx, ref).operation == operation
    end

    # The rule a caller writes a question's words to is the one an ask is
    # checked by: a character of each kind is taken in a summary or an
    # operation exactly when that rule does not refuse it there, and the
    # summary's length is the rule's.
    test "text_rule/0 is the rule an ask's words are checked by, character by character",
         person do
      run = run!(person)
      rule = Questions.text_rule()

      # A character of each general category, and the line characters.
      samples =
        Enum.map(
          [?A, ?a, 0x01C5, 0x02B0, 0x05D0, 0x0301, 0x0903, 0x20DD, ?1, 0x2160, 0x00B2, ?_]
          |> Enum.concat([?-, ?(, ?), 0x00AB, 0x00BB, ?!, ?+, ?$, ?^, 0x00A9, ?\s, 0x00A0])
          |> Enum.concat([0x2028, 0x2029, 0x0000, 0x0007, ?\t, ?\n, ?\r, 0x007F, 0x0085])
          |> Enum.concat([0x00AD, 0x200D, 0x202E, 0xFEFF, 0xE0001, 0xE000, 0xF0000, 0x0378])
          |> Enum.concat([0xFFFF]),
          &<<&1::utf8>>
        )

      # No empty rule: it refuses a format character and takes a letter.
      assert <<0x200D::utf8>> =~ rule.summary_refuses and
               <<0x200D::utf8>> =~ rule.operation_refuses

      refute "a" =~ rule.summary_refuses or "a" =~ rule.operation_refuses

      asks =
        for char <- samples,
            {field, refuses} <- [summary: rule.summary_refuses, operation: rule.operation_refuses],
            do: {field, char, not (char =~ refuses)}

      for {{field, char, taken}, n} <- Enum.with_index(asks, 1) do
        decided =
          Questions.ask(asking(person.ctx), run, n, request(%{field => "x" <> char <> "y"}))

        assert match?({:pending, _ref}, decided) == taken,
               "#{field} holding #{inspect(char)}: #{inspect(decided)}"
      end

      last = length(asks)
      at_limit = request(%{summary: String.duplicate("é", rule.summary_max)})
      over = request(%{summary: String.duplicate("é", rule.summary_max + 1)})
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, last + 1, at_limit)
      assert {:answer, {:none, :invalid}} = Questions.ask(asking(person.ctx), run, last + 2, over)
    end

    test "an action the running release does not declare is none(invalid)", person do
      run = run!(person)

      assert {:answer, {:none, :invalid}} =
               Questions.ask(
                 asking(person.ctx),
                 run,
                 1,
                 request(%{line: {:ask, "drop_database"}})
               )

      other = "sha256:" <> String.duplicate("0", 64)

      assert {:answer, {:none, :invalid}} =
               Questions.ask(asking(person.ctx), %{run | release_digest: other}, 2, request())

      assert {:answer, {:none, :invalid}} =
               Questions.ask(
                 asking(person.ctx),
                 %{run | reagent_ref: "t:local.tables:1.0.0"},
                 3,
                 request()
               )

      assert rows(person.ctx) == []
    end

    test "a run with no recipient is none(invalid), with no row", person do
      run = run!(person)
      nobody = %{asking(person.ctx, :webhook) | user_id: "webhook:wh_nobody"}
      key = %{asking(person.ctx, :programmatic) | user_id: "key:k_1"}

      assert {:answer, {:none, :invalid}} = Questions.ask(nobody, run, 1, request())
      assert {:answer, {:none, :invalid}} = Questions.ask(key, run, 2, request())
      assert rows(person.ctx) == []
      refute_received {:question, _, _, _}
    end

    test "a root whose origin is not interactive is answered asked, its question left and announced",
         person do
      for {origin, n} <- Enum.with_index([:programmatic, :schedule], 1) do
        run = run!(person)

        assert {:answer, :asked} = Questions.ask(asking(person.ctx, origin), run, n, request())

        assert {:ok, %{state: "left", ref: ref, user_id: user_id}} =
                 Arca.Questions.by_key(
                   Context.actor(person.ctx),
                   person.ctx.user_id,
                   run.attempt_id,
                   n
                 )

        assert user_id == person.ctx.user_id
        assert_receive {:question, :opened, %{ref: ^ref}, false}
        assert {:answer, :asked} = Questions.wait(person.ctx, run.attempt_id, n, 0)
      end
    end

    test "an unwatched run's uncovered host line is answered asked, its question left", person do
      run = run!(person)
      line = %{line: {:http, "api.example.com"}}

      assert {:answer, :asked} =
               Questions.ask(asking(person.ctx, :programmatic), run, 1, request(line))

      assert {:ok, %{state: "left", line: "http api.example.com", title: "http"}} =
               Arca.Questions.by_key(
                 Context.actor(person.ctx),
                 person.ctx.user_id,
                 run.attempt_id,
                 1
               )
    end

    test "a webhook's run asks the webhook's creator, whose always covers its next run",
         person do
      slug = webhook!(person)
      hook = %{asking(person.ctx, :webhook) | user_id: "webhook:" <> slug}
      run = run!(person, caller: "webhook:" <> slug)

      assert {:answer, :asked} = Questions.ask(hook, run, 1, request())

      assert {:ok, %{state: "left", ref: ref, user_id: user_id}} =
               Arca.Questions.by_key(
                 Context.actor(person.ctx),
                 person.ctx.user_id,
                 run.attempt_id,
                 1
               )

      assert user_id == person.user.id
      assert_receive {:question, :opened, %{ref: ^ref, user_id: ^user_id}, false}
      assert {:ok, [%{ref: ^ref, state: "left"}]} = Questions.pending(person.ctx)

      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, always("allow"))

      assert {:answer, :allowed} =
               Questions.ask(hook, run!(person, caller: "webhook:" <> slug), 1, request())
    end

    test "a webhook of another athanor names no recipient here", person do
      other = person!("questions-hook")
      slug = webhook!(other)
      hook = %{asking(person.ctx, :webhook) | user_id: "webhook:" <> slug}

      assert {:answer, {:none, :invalid}} =
               Questions.ask(hook, run!(person, caller: "webhook:" <> slug), 1, request())

      assert rows(person.ctx) == []
      assert rows(other.ctx) == []
    end

    test "a retry is given its first decision; another request under its number is invalid",
         person do
      run = run!(person)
      asked = request()

      assert :none = Questions.find(person.ctx, run.attempt_id, 1, asked.request_digest)
      assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, asked)
      assert {:pending, ^ref} = Questions.ask(asking(person.ctx), run, 1, asked)

      assert {:pending, ^ref} =
               Questions.find(person.ctx, run.attempt_id, 1, asked.request_digest)

      assert {:answer, {:none, :invalid}} =
               Questions.ask(asking(person.ctx), run, 1, request(%{summary: "Something else"}))

      assert {:error, :changed} =
               Questions.find(person.ctx, run.attempt_id, 1, "0" <> String.duplicate("a", 63))

      assert {:ok, _} = Questions.answer(person.ctx, ref, once("allow"))
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), run, 1, asked)

      assert {:answer, :allowed} =
               Questions.find(person.ctx, run.attempt_id, 1, asked.request_digest)

      assert [^ref] = rows(person.ctx)
    end

    test "a retry is given its row even after the reagent left the athanor", person do
      run = run!(person)
      asked = request()
      assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, asked)

      {:ok, _} =
        Arca.EntryStorage.delete_entry(
          Context.actor(person.ctx),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      assert {:pending, ^ref} = Questions.ask(asking(person.ctx), run, 1, asked)
      assert {:answer, {:none, :invalid}} = Questions.ask(asking(person.ctx), run, 2, request())
    end

    test "a run that ended leaves no row and is not allowed", person do
      run = run!(person)
      {:ok, _} = end!(person.ctx, run)

      assert {:answer, {:none, :unavailable}} =
               Questions.ask(asking(person.ctx), run, 1, request())

      assert rows(person.ctx) == []
      refute_received {:question, _, _, _}
    end

    test "an ask is found only in its own athanor, by its own person", person do
      run = run!(person)
      asked = request()
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, asked)
      other = person!("questions-find")
      assert :none = Questions.find(other.ctx, run.attempt_id, 1, asked.request_digest)
      assert {:answer, {:none, :invalid}} = Questions.wait(other.ctx, run.attempt_id, 1, 0)
    end
  end

  # ---------------------------------------------------------------------------
  # Standing answers
  # ---------------------------------------------------------------------------

  describe "a standing answer that covers an ask" do
    test "answers it with no card and names itself; an allow and a deny alike", person do
      allow = put!(person.ctx, %{})
      run = run!(person)
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), run, 1, request())

      assert {:ok, %{state: "allowed", standing_answer_id: id, decided_by: nil}} =
               by_key(person, run, 1)

      assert id == allow.id

      put!(person.ctx, %{effect: "deny"})
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), run, 2, request())
      refute_received {:question, _, _, _}
    end

    test "covers an unattended run of the same person", person do
      put!(person.ctx, %{})
      run = run!(person)

      assert {:answer, :allowed} =
               Questions.ask(asking(person.ctx, :programmatic), run, 1, request())
    end

    test "this caller's beats any caller's, both ways", person do
      put!(person.ctx, %{effect: "deny"})
      put!(person.ctx, %{caller: "agent:helper", effect: "allow"})

      agent = run!(person, caller: "agent:helper")
      page = run!(person)
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), agent, 1, request())
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), page, 1, request())

      put!(person.ctx, %{effect: "allow"})
      put!(person.ctx, %{caller: "person", effect: "deny"})
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), page, 2, request())
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), agent, 2, request())
    end

    test "an unknown caller is covered only by an answer for any caller", person do
      put!(person.ctx, %{caller: "unknown"})
      unknown = run!(person, caller: "unknown")
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), unknown, 1, request())

      put!(person.ctx, %{caller: "any", effect: "deny"})
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), unknown, 2, request())
    end

    test "an allow given under other words is stale and asks again; a deny stays", person do
      reworded = Prima.Manifest.Asks.digest(%{name: "delete_table", title: "remove a table"})
      put!(person.ctx, %{declaration_digest: reworded})
      run = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, request())

      put!(person.ctx, %{declaration_digest: reworded, effect: "deny"})
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), run, 2, request())
    end

    test "one whose deadline passed covers nothing", person do
      put!(person.ctx, %{until: DateTime.add(DateTime.utc_now(), -1, :second)})
      run = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, request())
    end

    test "one whose deadline passed is gone from the reagent's list and from Aqua's tools'",
         person do
      for {line, asker} <- [
            {"ask delete_table", %{}},
            {"tool notes.pin", %{publisher: "local", kind: "agent", name: "aqua"}}
          ] do
        lasts = fn caller, seconds ->
          until = DateTime.add(DateTime.utc_now(), seconds, :second)
          put!(person.ctx, Map.merge(asker, %{line: line, caller: caller, until: until}))
        end

        lasts.("device:over", -1)
        lasts.("device:stands", 60)
      end

      stands = fn {:ok, %{answers: answers}} -> Enum.map(answers, &{&1.line, &1.caller}) end

      assert stands.(Questions.answers(person.ctx, "local", "tables")) ==
               [{"ask delete_table", "device:stands"}]

      assert stands.(Questions.answers(person.ctx)) == [{"tool notes.pin", "device:stands"}]
    end

    test "another action's, reagent's or person's covers nothing", person do
      put!(person.ctx, %{line: "ask delete_rows"})
      put!(person.ctx, %{name: "other"})
      other = person!("questions-other")
      put!(other.ctx, %{})

      run = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, request())
    end
  end

  # ---------------------------------------------------------------------------
  # Lines
  # ---------------------------------------------------------------------------

  describe "a line" do
    test "a host line's always for one caller does not cover another caller's call, " <>
           "while a declared ask answered for any caller still covers it",
         person do
      http = request(%{line: {:http, "api.example.com"}})
      agent = run!(person, caller: "agent:helper")

      assert {:pending, ref} = Questions.ask(asking(person.ctx), run!(person), 1, http)
      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, always("allow"))

      assert [%{line: "http api.example.com", caller: "person", effect: "allow"}] =
               standing(person.ctx)

      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), run!(person), 1, http)
      assert {:pending, second} = Questions.ask(asking(person.ctx), agent, 1, http)

      assert {:error, %Prima.Refusal{reason: :exact_caller}} =
               Questions.answer(
                 person.ctx,
                 second,
                 answer(%{"effect" => "allow", "lasts" => "always", "covers" => "any_caller"})
               )

      put!(person.ctx, %{caller: "any"})
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), agent, 2, request())
    end

    test "a credential line answered always for two entries holds two rows; " <>
           "forgetting one leaves the other allowed",
         person do
      release = ship_needing!(person.ctx)
      first = vault_entry!(person.ctx, "first")
      second = vault_entry!(person.ctx, "second")
      line = {:credential, {"key", "api.example.com"}}
      ask = fn run, n, connection -> credential(person, run, n, line, connection) end
      run = fn -> run!(person, reference: @mailer, release: release) end

      assert {:pending, ref} = ask.(run.(), 1, nil)

      # The provider's first entry is its default, a suggestion; the rest
      # rank by name.
      assert {:ok, [%{ref: ^ref, entries: offered}]} = Questions.pending(person.ctx, ref)

      assert [
               %{vault_entry_id: id_a, allowed: false, suggested: true, fit: "exact"},
               %{vault_entry_id: id_b, allowed: false, suggested: false}
             ] = offered

      assert {id_a, id_b} == {first.id, second.id}

      assert {:error, %Prima.Refusal{reason: :entry_required}} =
               Questions.answer(person.ctx, ref, always("allow"))

      # Another athanor's entry is never one this question can use, on the
      # card or set beforehand.
      other = person!("questions-entry")
      theirs = vault_entry!(other.ctx, "theirs")

      assert {:error, %Prima.Refusal{reason: :entry_not_offered}} =
               Questions.answer(person.ctx, ref, always("allow"), %{vault_entry_id: theirs.id})

      assert {:error, %Prima.Refusal{reason: :entry_not_offered}} =
               Questions.set(
                 person.ctx,
                 "local",
                 "mailer",
                 "credential key api.example.com",
                 Prima.Question.Line.digest("credential key api.example.com"),
                 %Prima.Question.Standing{effect: :allow, caller: :person},
                 %{vault_entry_id: theirs.id}
               )

      assert standing(person.ctx, "local", "mailer") == []

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(person.ctx, ref, always("allow"), %{vault_entry_id: first.id})

      assert {:answer, {:allowed, %{vault_entry_id: first_id}}} = ask.(run.(), 1, nil)
      assert first_id == first.id

      # A run naming the entry no answer allows asks for it.
      assert {:pending, named} = ask.(run.(), 1, second.name)

      assert {:ok, [%{entries: [%{vault_entry_id: ^first_id, allowed: true} | _]}]} =
               Questions.pending(person.ctx, named)

      # The entry the run named is marked so, after the allowed one; a
      # question whose run named none marks none.
      assert {:ok, [%{entries: [%{named: false}, %{vault_entry_id: named_id, named: true}]}]} =
               Questions.pending(person.ctx, named)

      assert named_id == second.id
      assert Enum.map(offered, & &1.named) == [false, false]

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(person.ctx, named, always("allow"), %{vault_entry_id: second.id})

      rows = for row <- standing(person.ctx, "local", "mailer"), do: row
      assert length(rows) == 2

      assert Enum.sort(Enum.map(rows, & &1.vault_entry_id)) ==
               Enum.sort([first.id, second.id])

      # Unnamed, two allowed ask again.
      assert {:pending, _ref} = ask.(run.(), 1, nil)

      assert {:ok, allowed} =
               Questions.allowed_entries(person.ctx, @mailer, "person")

      assert length(allowed["credential key api.example.com"]) == 2

      %{id: forgotten} = Enum.find(rows, &(&1.vault_entry_id == first.id))
      assert :ok = Questions.forget(person.ctx, forgotten)

      assert [%{vault_entry_id: kept}] = standing(person.ctx, "local", "mailer")
      assert kept == second.id
      assert {:answer, {:allowed, %{vault_entry_id: ^kept}}} = ask.(run.(), 1, nil)
    end

    # The name passes the run's admission while its entry is revoked (a
    # revoked entry stays listed), or the entry goes after the run began.
    test "a run naming an entry that is gone asks as for a first use: another allowed " <>
           "entry never answers its line, and an unwatched run stops at it",
         person do
      release = ship_needing!(person.ctx)
      kept = vault_entry!(person.ctx, "kept")
      revoked = vault_entry!(person.ctx, "revoked")
      deleted = vault_entry!(person.ctx, "deleted")
      line = {:credential, {"key", "api.example.com"}}
      summary = "GET https://api.example.com/v1/"

      ask = fn name, origin ->
        Questions.ask(
          asking(person.ctx, origin),
          run!(person, reference: @mailer, release: release),
          1,
          request(%{line: line, connection: name, summary: summary})
        )
      end

      assert {:pending, ref} = ask.(nil, :interactive)

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(person.ctx, ref, always("allow"), %{vault_entry_id: kept.id})

      assert {:answer, {:allowed, %{vault_entry_id: kept_id}}} = ask.(nil, :interactive)
      assert kept_id == kept.id

      # A live entry the line's need does not fit leaves the line unnamed:
      # the name applies where it fits.
      elsewhere =
        vault_entry!(person.ctx, "elsewhere", "example.com", %{
          destination: ~s({"hosts":["other.example.com"],"scheme":"https"})
        })

      assert {:answer, {:allowed, %{vault_entry_id: ^kept_id}}} =
               ask.(elsewhere.name, :interactive)

      assert {:ok, _affected} = Sanctum.Vault.revoke(person.ctx, revoked.id)
      assert {:ok, _took} = Sanctum.Vault.delete(person.ctx, deleted.id)

      for gone <- [revoked.name, deleted.name] do
        assert {:pending, asked} = ask.(gone, :interactive)

        # The card offers what is there, the allowed entry marked so, and
        # names nothing: no entry the run named is there to pick.
        assert {:ok, [%{ref: ^asked, entries: [entry]}]} = Questions.pending(person.ctx, asked)
        assert %{vault_entry_id: ^kept_id, allowed: true, named: false} = entry

        assert {:answer, :asked} = ask.(gone, :programmatic)
      end

      assert [%{vault_entry_id: ^kept_id}] = standing(person.ctx, "local", "mailer")
    end

    # A declared restore leaves every entry waiting to be authorized
    # again: still listed, so its name passes the run's admission.
    test "a run naming an entry waiting to be authorized again asks: another allowed entry " <>
           "never answers its line",
         person do
      release = ship_needing!(person.ctx)
      waiting = vault_entry!(person.ctx, "waiting")
      instance = person.ctx.instance

      {:ok, _} = Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), :none)
      {:ok, restored} = Arca.SecurityTransitions.restore(instance, slot: :none)
      assert waiting.id in restored.needs_reauth_vault_entry_ids

      ctx = session!(person.user, person.athanor)
      person = %{person | ctx: ctx}
      assert {:ok, [%{status: "needs_reauth"}]} = Sanctum.Vault.list(ctx)
      assert :ok = Opus.Admission.connection(ctx, waiting.name)

      kept = vault_entry!(ctx, "kept")
      line = {:credential, {"key", "api.example.com"}}
      text = Prima.Question.Line.encode(line)

      assert {:ok, _} =
               Questions.set(
                 ctx,
                 "local",
                 "mailer",
                 text,
                 Prima.Question.Line.digest(text),
                 %Prima.Question.Standing{effect: :allow, caller: :person},
                 %{vault_entry_id: kept.id}
               )

      run = run!(person, reference: @mailer, release: release)

      assert {:answer, {:allowed, %{vault_entry_id: kept_id}}} =
               credential(person, run, 1, line, nil)

      assert kept_id == kept.id

      assert {:pending, ref} = credential(person, run, 2, line, waiting.name)

      assert {:ok, [%{entries: [%{vault_entry_id: ^kept_id, named: false, allowed: true}]}]} =
               Questions.pending(ctx, ref)
    end

    # What a reader that must open no card asks before it runs a reagent
    # (`Aqua.Models`' listing): the first answer the host's ask would give.
    test "allows/4 says what an unnamed run's ask is decided at once: one allowed entry " <>
           "allows, none or two ask, a deny refuses, a host line's allow covers its caller alone",
         person do
      release = ship_needing!(person.ctx)
      first = vault_entry!(person.ctx, "first")
      second = vault_entry!(person.ctx, "second")
      key = {:credential, {"key", "api.example.com"}}
      http = {:http, "api.example.com"}
      allows = fn line, caller -> Questions.allows(person.ctx, @mailer, caller, line) end
      run = fn caller -> run!(person, reference: @mailer, release: release, caller: caller) end

      stand = fn line, attrs ->
        text = Prima.Question.Line.encode(line)

        put!(
          person.ctx,
          Map.merge(
            %{name: "mailer", line: text, declaration_digest: Prima.Question.Line.digest(text)},
            attrs
          )
        )
      end

      assert allows.(key, "person") == {:ok, false}

      stand.(key, %{caller: "person", vault_entry_id: first.id})
      assert allows.(key, "person") == {:ok, true}
      assert {:answer, {:allowed, _first}} = credential(person, run.("person"), 1, key, nil)
      assert allows.(key, "agent:aqua") == {:ok, false}

      # Two allowed entries: the unnamed run asks, and the read says so.
      stand.(key, %{caller: "person", vault_entry_id: second.id})
      assert {:pending, _ref} = credential(person, run.("person"), 1, key, nil)
      assert allows.(key, "person") == {:ok, false}

      stand.(key, %{caller: "agent:helper", effect: "deny"})
      assert {:answer, :denied} = credential(person, run.("agent:helper"), 1, key, nil)
      assert allows.(key, "agent:helper") == {:ok, false}

      assert allows.(http, "person") == {:ok, false}
      stand.(http, %{caller: "person"})
      assert allows.(http, "person") == {:ok, true}
      assert allows.(http, "agent:aqua") == {:ok, false}

      assert allows.({:secret, "undeclared"}, "person") == {:error, :invalid}
      assert allows.({:tool, "notes.keep"}, "person") == {:error, :invalid}
      assert Questions.allows(person.ctx, "r:local.mailer", "person", http) == {:error, :invalid}
    end

    test "a card ranks its entries by the need's provider label first, and lists an " <>
           "unlabelled one of the need's kind and destination, which an answer may allow",
         person do
      release = ship_needing!(person.ctx)
      labelled = vault_entry!(person.ctx, "z-labelled")
      unlabelled = vault_entry!(person.ctx, "a-unlabelled", "")
      line = {:credential, {"key", "api.example.com"}}
      run = fn -> run!(person, reference: @mailer, release: release) end

      assert {:pending, ref} = credential(person, run.(), 1, line, nil)
      assert {:ok, [%{ref: ^ref, entries: offered}]} = Questions.pending(person.ctx, ref)
      assert Enum.map(offered, & &1.vault_entry_id) == [labelled.id, unlabelled.id]

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(person.ctx, ref, always("allow"), %{vault_entry_id: unlabelled.id})

      assert {:answer, {:allowed, %{vault_entry_id: used}}} =
               credential(person, run.(), 1, line, nil)

      assert used == unlabelled.id
    end

    test "a share offered to the person meets a need its line attaches, and never a secret " <>
           "line or a need the reagent reads itself, which their own disclosed entry alone meets",
         person do
      ship_needing!(person.ctx)
      [need] = Prima.Manifest.Needs.from_manifest(mailer_manifest())
      own = vault_entry!(person.ctx, "own", "example.com", %{attach_only: false})

      # Another person's attach-only key that fits the need, shared with
      # everyone on the CYFR, so it is offered to the person.
      owner = person!("questions-share")
      theirs = vault_entry!(owner.ctx, "theirs")
      share = Arca.Test.Shares.share!(Context.actor(owner.ctx), theirs.id)

      offered = fn need, kind ->
        assert {:ok, entries} = Questions.offered_entries(person.ctx, need, kind)
        Enum.map(entries, &{&1.source, Map.get(&1, :entry_id) || Map.get(&1, :share_id)})
      end

      assert offered.(need, :credential) == [{"own", own.id}, {"share", share.id}]

      # A share's material never crosses to a run: a `secret` line, a need
      # that discloses and a disclose-only need are offered no share.
      assert offered.(need, :secret) == [{"own", own.id}]
      assert offered.(%{need | disclose: true}, :credential) == [{"own", own.id}]
      assert offered.(%{need | attach: nil}, :credential) == [{"own", own.id}]

      set = fn line, entry ->
        Questions.set(
          person.ctx,
          "local",
          "mailer",
          line,
          Prima.Question.Line.digest(line),
          %Prima.Question.Standing{effect: :allow, caller: :person},
          entry
        )
      end

      assert {:error, %Prima.Refusal{reason: :entry_not_offered}} =
               set.("secret key", %{share_id: share.id})

      assert standing(person.ctx, "local", "mailer") == []
      assert {:ok, _own} = set.("secret key", %{vault_entry_id: own.id})
      assert {:ok, _share} = set.("credential key api.example.com", %{share_id: share.id})
    end

    test "an unwatched run's uncovered ask is answered asked; its left question takes always " <>
           "past its deadline and refuses this time only",
         person do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      run = run!(person, deadline: past)

      assert {:answer, :asked} = Questions.ask(asking(person.ctx, :schedule), run, 1, request())
      assert {:ok, %{state: "left", ref: ref}} = by_key(person, run, 1)

      assert {:error, %Prima.Refusal{reason: :left_lasting}} =
               Questions.answer(person.ctx, ref, once("allow"))

      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, always("allow"))
      assert [%{line: "ask delete_table", until: nil}] = standing(person.ctx)

      assert {:answer, :allowed} =
               Questions.ask(asking(person.ctx, :schedule), run!(person), 1, request())
    end

    test "a no on a left card keeps nothing: it waits no more and the next unwatched run " <>
           "asks again",
         person do
      run = run!(person)

      assert {:answer, :asked} = Questions.ask(asking(person.ctx, :schedule), run, 1, request())
      assert {:ok, %{state: "left", ref: ref}} = by_key(person, run, 1)

      assert {:ok, %{state: "denied"}} = Questions.answer(person.ctx, ref, once("deny"))
      assert %{state: "denied", standing_answer_id: nil} = row(person.ctx, ref)
      assert standing(person.ctx) == []
      assert {:ok, []} = Questions.pending(person.ctx)

      next = run!(person)
      assert {:answer, :asked} = Questions.ask(asking(person.ctx, :schedule), next, 1, request())
      assert {:ok, %{state: "left", ref: again}} = by_key(person, next, 1)
      assert again != ref
      assert {:ok, [%{ref: ^again, state: "left"}]} = Questions.pending(person.ctx)
    end

    test "an always on a left card closes the other left cards of its line it covers, one " <>
           "a watched run's deadline left among them, and leaves another caller's waiting",
         person do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      [first, second, agent] =
        for caller <- ["person", "person", "agent:helper"],
            do: run!(person, deadline: past, caller: caller)

      for run <- [first, second, agent] do
        assert {:answer, :asked} = Questions.ask(asking(person.ctx, :schedule), run, 1, request())
      end

      # A watched run's card, left when its run ended past its deadline.
      watched = run!(person, deadline: past)
      assert {:pending, lapsed} = Questions.ask(asking(person.ctx), watched, 1, request())
      assert {:ok, %{closed_questions: [%{state: "left"}]}} = end!(person.ctx, watched)

      [ref, covered, theirs] =
        for run <- [first, second, agent], do: elem(by_key(person, run, 1), 1).ref

      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, always("allow"))

      assert {:ok, [%{ref: ^theirs, state: "left"}]} = Questions.pending(person.ctx)
      [%{id: standing_id}] = standing(person.ctx)

      for closed <- [covered, lapsed] do
        assert %{state: "allowed", standing_answer_id: ^standing_id} = row(person.ctx, closed)
        assert_received {:question, :answered, %{ref: ^closed}, false}
      end

      # A no set beforehand for the other caller closes theirs.
      assert {:ok, _standing} =
               Questions.set(
                 person.ctx,
                 "local",
                 "tables",
                 "ask delete_table",
                 shown("delete_table"),
                 %Prima.Question.Standing{effect: :deny, caller: {:agent, "helper"}}
               )

      assert {:ok, []} = Questions.pending(person.ctx)
      assert %{state: "denied"} = row(person.ctx, theirs)
      assert_received {:question, :answered, %{ref: ^theirs}, false}
    end

    test "an always on a watched run's card settles the same question its other runs wait at, " <>
           "and a lasting no refuses it; another host, caller, reagent or wording waits on",
         person do
      http = fn host -> request(%{line: {:http, host}, summary: "reach it"}) end

      ask = fn attrs, request ->
        run = run!(person, attrs)
        assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request)
        {run, ref}
      end

      for {effect, host, answered} <- [
            {"allow", "wttr.in", :allowed},
            {"deny", "paris.example", :denied}
          ] do
        {_run, pressed} = ask.([], http.(host))
        {waiting, same} = ask.([], http.(host))
        {_run, elsewhere} = ask.([], http.("other.example"))
        {_run, theirs} = ask.([caller: "agent:helper"], http.(host))

        lasting = if effect == "allow", do: always("allow"), else: always("deny")
        assert {:ok, %{ref: ^pressed}} = Questions.answer(person.ctx, pressed, lasting)

        # The other run goes on as if its own card had been pressed.
        assert {:answer, ^answered} = Questions.wait(person.ctx, waiting.attempt_id, 1, 0)
        assert_received {:question, :answered, %{ref: ^same}, _own}
        [%{id: standing_id}] = Enum.filter(standing(person.ctx), &(&1.line == "http " <> host))
        assert %{standing_answer_id: ^standing_id} = row(person.ctx, same)

        for ref <- [elsewhere, theirs], do: assert(%{state: "open"} = row(person.ctx, ref))
      end
    end

    # An open question is settled only while it can be answered: its attempt
    # current, its deadline to come. Nobody hears of one that was not theirs.
    test "an always leaves the same question of a replaced attempt, of a run past its deadline " <>
           "and of another person waiting",
         person do
      import Ecto.Query
      other = person!("questions-other-athanor")
      theirs_release = ship!(other.ctx, "tables", "1.0.0", @asks).release_digest

      {_run, pressed} = open!(person)
      {replaced, replaced_ref} = open!(person)
      {_run, lapsed} = open!(person)
      {_run, theirs} = open!(%{ctx: other.ctx, release: theirs_release})

      Arca.Repo.update_all(
        from(e in Arca.Schemas.Execution, where: e.id == ^replaced.execution_id),
        set: [current_attempt: "att_successor"]
      )

      Arca.Repo.update_all(
        from(q in Arca.Schemas.Question, where: q.ref == ^lapsed),
        set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      assert {:ok, _} = Questions.answer(person.ctx, pressed, always("allow"))
      assert_received {:question, :answered, %{ref: ^pressed}, false}
      refute_received {:question, :answered, _meta, _in_transaction}

      for ref <- [replaced_ref, lapsed],
          do: assert(%{state: "open", standing_answer_id: nil} = row(person.ctx, ref))

      assert %{state: "open"} = row(other.ctx, theirs)
    end

    test "an always under an action's reworded title leaves the question asked in the old " <>
           "words waiting, as a new call in them would ask",
         person do
      run = run!(person)
      assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request())

      import Ecto.Query

      # The same action and caller, its words not those the answer is kept under.
      Arca.Repo.update_all(
        from(q in Arca.Schemas.Question, where: q.ref == ^ref),
        set: [title: "remove a table"]
      )

      second = run!(person)
      assert {:pending, pressed} = Questions.ask(asking(person.ctx), second, 1, request())
      assert {:ok, _} = Questions.answer(person.ctx, pressed, always("allow"))
      assert %{state: "open"} = row(person.ctx, ref)
    end

    test "an always for one key settles the waiting question that names that key, and leaves " <>
           "one naming another key or none",
         person do
      release = ship_needing!(person.ctx)
      [one, two] = for name <- ["one", "two"], do: vault_entry!(person.ctx, name, "example.com")
      line = {:credential, {"key", "api.example.com"}}

      ask = fn connection ->
        run = run!(person, reference: @mailer, release: release)
        assert {:pending, ref} = credential(person, run, 1, line, connection)
        {run, ref}
      end

      {_run, pressed} = ask.("one")
      {same, _ref} = ask.("one")
      {_run, other} = ask.("two")
      {_run, unnamed} = ask.(nil)

      assert {:ok, _} =
               Questions.answer(person.ctx, pressed, always("allow"), %{vault_entry_id: one.id})

      assert {:answer, {:allowed, %{vault_entry_id: used}}} =
               Questions.wait(person.ctx, same.attempt_id, 1, 0)

      assert used == one.id
      assert %{state: "open", vault_entry_id: named} = row(person.ctx, other)
      assert named == two.id
      assert %{state: "open", vault_entry_id: nil} = row(person.ctx, unnamed)
    end

    test "a credential line's and a secret line's always for one caller cover no other " <>
           "caller's call",
         person do
      release = ship_needing!(person.ctx)
      entry = vault_entry!(person.ctx, "disclosed", "example.com", %{attach_only: false})
      run = fn caller -> run!(person, reference: @mailer, release: release, caller: caller) end

      for line <- [{:credential, {"key", "api.example.com"}}, {:secret, "key"}] do
        text = Prima.Question.Line.encode(line)

        assert {:ok, _standing} =
                 Questions.set(
                   person.ctx,
                   "local",
                   "mailer",
                   text,
                   Prima.Question.Line.digest(text),
                   %Prima.Question.Standing{effect: :allow, caller: :person},
                   %{vault_entry_id: entry.id}
                 )

        assert {:answer, {:allowed, %{vault_entry_id: used}}} =
                 credential(person, run.("person"), 1, line, nil)

        assert used == entry.id
        assert {:pending, _ref} = credential(person, run.("agent:helper"), 1, line, nil)
      end
    end

    test "a turn's tool notes.keep question opens with the person's Aqua as caller and is answered",
         person do
      step = %{
        turn_id: "trn_#{System.unique_integer([:positive])}",
        step_id: "stp_1",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second)
      }

      keep = request(%{line: {:tool, "notes.keep"}})

      assert {:pending, ref} = Questions.ask_step(asking(person.ctx), step, keep)

      assert %{
               caller: "agent:aqua",
               reagent_ref: "agent:local.aqua",
               line: "tool notes.keep",
               turn_id: turn_id,
               step_id: "stp_1",
               execution_id: nil,
               user_id: user_id
             } = row(person.ctx, ref)

      assert turn_id == step.turn_id
      assert user_id == person.ctx.user_id
      assert_receive {:question, :opened, %{ref: ^ref}, false}

      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, once("allow"))
      assert {:answer, :allowed} = Questions.decision(person.ctx, ref)

      assert {:pending, again} =
               Questions.ask_step(asking(person.ctx), %{step | step_id: "stp_2"}, keep)

      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, again, always("allow"))

      assert {:answer, :allowed} =
               Questions.ask_step(asking(person.ctx), %{step | step_id: "stp_3"}, keep)
    end

    test "an always for one of Aqua's own tools is listed with no reagent named, to its owner " <>
           "alone, and removed there: the tool asks again",
         person do
      step = fn id ->
        %{
          turn_id: "trn_#{System.unique_integer([:positive])}",
          step_id: id,
          deadline: DateTime.add(DateTime.utc_now(), 600, :second)
        }
      end

      pin = request(%{line: {:tool, "notes.pin"}})
      assert {:pending, ref} = Questions.ask_step(asking(person.ctx), step.("stp_1"), pin)
      assert {:ok, _} = Questions.answer(person.ctx, ref, always("allow"))

      assert {:ok, %{answers: [%{id: id, line: "tool notes.pin", effect: "allow", until: nil}]}} =
               call(person.ctx, "answers", %{})

      # A reagent's list is the reagent's alone, and one half of a name names none.
      assert {:ok, %{answers: []}} =
               call(person.ctx, "answers", %{"publisher" => "local", "name" => "aqua"})

      assert {:error, {:invalid_argument, _}} =
               call(person.ctx, "answers", %{"publisher" => "local"})

      # Another person of the same athanor neither sees nor removes it.
      other = person!("questions-aqua-tools")
      in_mine = %{other.ctx | athanor_id: person.ctx.athanor_id}
      assert {:ok, %{answers: []}} = Questions.answers(in_mine)
      assert {:error, {:not_found, "permission", ^id}} = Questions.forget(in_mine, id)

      assert {:ok, _gone} = call(person.ctx, "forget", %{"id" => id})
      assert {:ok, %{answers: []}} = call(person.ctx, "answers", %{})
      assert {:pending, _ref} = Questions.ask_step(asking(person.ctx), step.("stp_2"), pin)
    end

    test "a step asked again, as a turn its loop resumed asks it, is answered by its own " <>
           "question and opens no second card; open past its deadline it answers asked",
         person do
      step = %{
        turn_id: "trn_#{System.unique_integer([:positive])}",
        step_id: "stp_1",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second)
      }

      keep = request(%{line: {:tool, "notes.keep"}})
      assert {:pending, ref} = Questions.ask_step(asking(person.ctx), step, keep)
      assert_receive {:question, :opened, %{ref: ^ref}, false}

      # Asked again under a deadline of its own: the same question, no
      # second card, and the gate reads that one row.
      resumed = %{step | deadline: DateTime.add(DateTime.utc_now(), 900, :second)}
      assert {:pending, ^ref} = Questions.ask_step(asking(person.ctx), resumed, keep)
      refute_received {:question, :opened, _meta, _}
      assert rows(person.ctx) == [ref]

      # Another request under the same step asks nothing.
      list = request(%{line: {:tool, "notes.list"}})
      assert {:answer, {:none, :invalid}} = Questions.ask_step(asking(person.ctx), step, list)
      assert rows(person.ctx) == [ref]

      # An answer given while no loop waited answers the step asked again.
      assert {:ok, %{state: "allowed"}} = Questions.answer(person.ctx, ref, once("allow"))
      assert {:answer, :allowed} = Questions.ask_step(asking(person.ctx), resumed, keep)

      # A step's question still open past its deadline can no longer be
      # answered: it answers asked to the loop.
      late = %{step | step_id: "stp_2"}
      assert {:pending, open} = Questions.ask_step(asking(person.ctx), late, keep)

      import Ecto.Query, only: [from: 2]

      {1, _} =
        Arca.Repo.update_all(
          from(q in Arca.Schemas.Question, where: q.ref == ^open),
          set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
        )

      assert {:answer, :asked} = Questions.decision(person.ctx, open)
      assert {:answer, :asked} = Questions.ask_step(asking(person.ctx), late, keep)
    end
  end

  # ---------------------------------------------------------------------------
  # The answer door
  # ---------------------------------------------------------------------------

  describe "the answer door" do
    test "pending lists the person's open questions with their previews", person do
      {run, ref} = open!(person)

      assert {:ok, %{questions: [%{ref: ^ref, preview: preview}]}} =
               call(person.ctx, "pending", %{})

      assert preview == %{
               "publisher" => "local",
               "name" => "tables",
               "release_digest" => person.release,
               "line" => "ask delete_table",
               "title" => "delete a table",
               "summary" => "Drop the table users in the project acme",
               "operation" => "DROP TABLE users;\n\t-- whole",
               "caller" => "person",
               "deadline" => DateTime.to_iso8601(row(person.ctx, ref).deadline),
               "masked" => false,
               "visitor" => nil,
               "shared" => false,
               "thread" => nil
             }

      assert {:ok, %{questions: [%{ref: ^ref}]}} = call(person.ctx, "pending", %{"ref" => ref})
      assert {:ok, %{questions: []}} = call(person.ctx, "pending", %{"ref" => "q_other"})
      _ = run
    end

    # What a reagent asks in a turn's run is asked from the turn's thread,
    # by a run under that run too; a run no turn started is asked from none.
    test "pending names the thread whose turn started the asking run, and none for another run",
         person do
      actor = Context.actor(person.ctx)

      {:ok, thread} =
        Arca.Repo.locking_transaction(fn ->
          Arca.ThreadStorage.insert_thread!(actor, %{
            kind: "workspace",
            title: "Grandmother's birthday",
            workspace_state: "open"
          })
        end)

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: person.ctx.user_id, sent_by: "person", content: "plan it"},
          turn: %{agent: "aqua", requested_by: person.ctx.user_id, origin: :interactive}
        })

      root = run!(person, turn_id: turn.id, caller: "agent:aqua")
      under = run!(person, parent: root, caller: "agent:aqua")
      own = run!(person)

      threads =
        for run <- [root, under, own] do
          assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request())
          assert {:ok, %{questions: [entry]}} = call(person.ctx, "pending", %{"ref" => ref})
          entry.preview["thread"]
        end

      assert threads == ["Grandmother's birthday", "Grandmother's birthday", nil]
    end

    # A card names the schedule, webhook or key that started a run by the
    # name the person reads for it, and nothing of another person's.
    test "pending names a run's key, schedule or webhook as the person reads it, and no key " <>
           "another person made",
         person do
      n = System.unique_integer([:positive])
      other = person!("questions-key-maker")
      actor = Context.actor(person.ctx)

      key! = fn name, maker ->
        :ok =
          Arca.ApiKeyStorage.create_key(
            person.ctx.instance,
            %{
              name: name,
              key_hash: :crypto.hash(:sha256, name),
              key_prefix: "cyfr_sk_",
              scope: "[]",
              ip_allowlist: nil,
              created_by: maker,
              athanor_id: person.ctx.athanor_id
            },
            Arca.Test.Actor.issuance(maker)
          )

        {:ok, %{id: id}} = Arca.ApiKeyStorage.get_key(actor, name)
        id
      end

      {:ok, schedule} =
        Arca.CronSchedule.create(actor, %{
          user_id: person.ctx.user_id,
          set_by: "person",
          athanor_id: person.ctx.athanor_id,
          name: "nightly-#{n}",
          cron_expression: "0 3 * * *",
          reference: "r:local.tables",
          resolved_reference: @reagent,
          next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
          cap: 0
        })

      {:ok, %{id: hook}} = Arca.WebhookStorage.get_by_slug(person.ctx.instance, webhook!(person))

      named = [
        {"key:" <> key!.("mine-#{n}", person.ctx.user_id), "mine-#{n}"},
        {"key:" <> key!.("theirs-#{n}", other.ctx.user_id), nil},
        {"schedule:" <> schedule.id, "nightly-#{n}"},
        {"webhook:" <> hook, hook_name(person, hook)},
        {"key:key_gone", nil},
        {"agent:aqua", nil}
      ]

      for {caller, expected} <- named do
        {_run, ref} = open!(person, caller: caller)

        assert {:ok, %{questions: [%{ref: ^ref, caller_name: ^expected}]}} =
                 call(person.ctx, "pending", %{"ref" => ref})
      end
    end

    # A run a schedule, key or webhook started goes on after it is gone, and
    # its answer still covers that run: every answer stays listed, to remove,
    # its caller's name saying what became of it.
    test "a reagent's answers list those of a key, schedule or webhook that is gone, and say so",
         person do
      import Ecto.Query, only: [from: 2]
      n = System.unique_integer([:positive])
      actor = Context.actor(person.ctx)

      key! = fn name ->
        :ok =
          Arca.ApiKeyStorage.create_key(
            person.ctx.instance,
            %{
              name: name,
              key_hash: :crypto.hash(:sha256, name),
              key_prefix: "cyfr_sk_",
              scope: "[]",
              ip_allowlist: nil,
              created_by: person.ctx.user_id,
              athanor_id: person.ctx.athanor_id
            },
            Arca.Test.Actor.issuance(person.ctx.user_id)
          )

        {:ok, %{id: id}} = Arca.ApiKeyStorage.get_key(actor, name)
        "key:" <> id
      end

      {:ok, schedule} =
        Arca.CronSchedule.create(actor, %{
          user_id: person.ctx.user_id,
          athanor_id: person.ctx.athanor_id,
          set_by: "person",
          name: "weekly-#{n}",
          cron_expression: "0 3 * * 1",
          reference: "r:local.tables",
          resolved_reference: @reagent,
          next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
          cap: 0
        })

      {:ok, %{id: hook}} = Arca.WebhookStorage.get_by_slug(person.ctx.instance, webhook!(person))

      kept = key!.("kept-#{n}")
      going = key!.("going-#{n}")
      gone = [going, "schedule:" <> schedule.id, "webhook:" <> hook]

      for caller <- [kept | gone] do
        {_run, ref} = open!(person, caller: caller)

        assert {:ok, %{state: "allowed"}} =
                 call(person.ctx, "answer", %{
                   "ref" => ref,
                   "answer" => %{"effect" => "allow", "lasts" => "always"}
                 })
      end

      read = fn ->
        {:ok, read} =
          call(person.ctx, "answers", %{"publisher" => "local", "name" => "tables"})

        read
      end

      assert read.().answers |> Enum.map(& &1.caller) |> Enum.sort() == Enum.sort([kept | gone])

      Arca.Repo.update_all(
        from(k in Arca.Schemas.ApiKey, where: k.name == ^"going-#{n}"),
        set: [revoked: true]
      )

      Arca.Repo.update_all(
        from(s in Arca.Schemas.CronSchedule, where: s.id == ^schedule.id),
        set: [status: "deleted"]
      )

      {:ok, _} = Arca.WebhookStorage.disable_all(actor, [hook])

      assert %{answers: answers, names: names} = read.()
      assert answers |> Enum.map(& &1.caller) |> Enum.sort() == Enum.sort([kept | gone])

      assert names == %{
               kept => "kept-#{n}",
               going => "going-#{n} (revoked)",
               ("schedule:" <> schedule.id) => "weekly-#{n} (deleted)",
               ("webhook:" <> hook) => hook_name(person, hook) <> " (revoked)"
             }
    end

    test "allow once decides the question, writes no permission, announces once", person do
      {run, ref} = open!(person)

      assert {:ok, %{ref: ^ref, state: "allowed"}} =
               call(person.ctx, "answer", %{
                 "ref" => ref,
                 "answer" => %{"effect" => "allow", "lasts" => "once"}
               })

      assert_receive {:question, :answered, %{ref: ^ref, expires_at: _}, false}
      refute_received {:question, _, _, _}
      assert row(person.ctx, ref).decided_by == person.ctx.user_id
      assert standing(person.ctx) == []
      assert {:answer, :allowed} = Questions.wait(person.ctx, run.attempt_id, 1, 0)
    end

    test "a dismissed card is don't allow, once", person do
      {run, ref} = open!(person)
      assert {:ok, %{state: "denied"}} = Questions.answer(person.ctx, ref, once("deny"))
      assert standing(person.ctx) == []
      assert {:answer, :denied} = Questions.wait(person.ctx, run.attempt_id, 1, 0)
    end

    test "an answer that lasts stands, for this caller or any, on the session", person do
      {_run, ref} = open!(person, caller: "device:pcl_1")
      until = hour_from_now()

      assert {:ok, %{state: "allowed"}} =
               call(person.ctx, "answer", %{
                 "ref" => ref,
                 "answer" => %{
                   "effect" => "allow",
                   "lasts" => %{"until" => DateTime.to_iso8601(until)},
                   "covers" => "this_caller"
                 }
               })

      assert [%{caller: "device:pcl_1", effect: "allow", until: stored, question_ref: ^ref}] =
               standing(person.ctx)

      assert DateTime.compare(stored, until) == :eq

      {_run, second} = open!(person)

      assert {:ok, %{state: "denied"}} =
               Questions.answer(
                 person.ctx,
                 second,
                 answer(%{"effect" => "deny", "lasts" => "always", "covers" => "any_caller"})
               )

      assert [%{caller: "any", effect: "deny", until: nil}] = standing(person.ctx)
    end

    test "an allow for this caller, always, needs the session alone", person do
      {_run, ref} = open!(person)

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(
                 person.ctx,
                 ref,
                 answer(%{"effect" => "allow", "lasts" => "always", "covers" => "this_caller"})
               )

      assert [%{caller: "person", until: nil}] = standing(person.ctx)
    end

    test "of two answers at once one wins and one is announced", person do
      {_run, ref} = open!(person)

      results =
        [once("allow"), once("deny")]
        |> Enum.map(fn choice ->
          Task.async(fn -> Questions.answer(person.ctx, ref, choice) end)
        end)
        |> Enum.map(&Task.await/1)

      assert [{:ok, %{state: won}}] = Enum.filter(results, &match?({:ok, _}, &1))

      assert [{:error, %Prima.Refusal{class: :conflict}}] =
               Enum.filter(results, &match?({:error, _}, &1))

      assert row(person.ctx, ref).state == won
      assert_receive {:question, :answered, %{ref: ^ref}, false}
      refute_received {:question, :answered, _, _}
    end

    test "an answer after the run ended, or past its deadline, is refused", person do
      {run, ref} = open!(person)
      {:ok, %{closed_questions: [%{ref: ^ref}]}} = end!(person.ctx, run)

      assert {:error, %Prima.Refusal{class: :conflict, reason: :not_pending}} =
               Questions.answer(person.ctx, ref, once("allow"))

      {_run, late} = open!(person, deadline: DateTime.add(DateTime.utc_now(), 1, :second))
      # sleep-ok: the question's one-second deadline passes, by 100 ms
      Process.sleep(1100)

      assert {:error, %Prima.Refusal{class: :conflict}} =
               Questions.answer(person.ctx, late, once("allow"))

      refute_received {:question, :answered, _, _}
    end

    test "another person, or another athanor, finds no question", person do
      {_run, ref} = open!(person)
      other = person!("questions-stranger")

      assert {:error, {:not_found, "question", ^ref}} =
               Questions.answer(other.ctx, ref, once("allow"))

      assert {:ok, %{questions: []}} = call(other.ctx, "pending", %{})
      assert row(person.ctx, ref).state == "open"
    end

    test "a key, a frame and a chain are refused", person do
      {_run, ref} = open!(person)

      key =
        Context.build(
          instance: person.ctx.instance,
          user_id: person.ctx.user_id,
          athanor_id: person.ctx.athanor_id,
          scope: :athanor,
          permissions: [:*],
          auth_method: :api_key,
          api_key_id: "key_questions",
          authenticated: true,
          via: :mcp
        )

      chain = Context.enter_guest(person.ctx)
      frame = %{person.ctx | auth_method: :tincture}

      operations = [
        {"pending", %{}},
        {"answer", %{"ref" => ref, "answer" => %{"effect" => "allow", "lasts" => "once"}}},
        {"answers", %{"publisher" => "local", "name" => "tables"}},
        {"set",
         %{
           "publisher" => "local",
           "name" => "tables",
           "line" => "ask delete_table",
           "declaration_digest" => shown("delete_table"),
           "standing" => %{"effect" => "allow", "caller" => "person"}
         }},
        {"forget", %{"id" => "qan_x"}}
      ]

      for {action, args} <- operations do
        assert {:error, _} = call(key, action, args), "key reached question.#{action}"
      end

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Questions.answer(key, ref, once("allow"))

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Questions.answer(chain, ref, once("allow"))

      assert {:error, %Prima.Refusal{class: :unauthenticated}} = Questions.pending(chain)
      assert {:error, %Prima.Refusal{class: :unauthenticated}} = Questions.pending(frame)

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Questions.answer(frame, ref, once("deny"))

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Questions.set(
                 chain,
                 "local",
                 "tables",
                 "ask delete_table",
                 shown("delete_table"),
                 %Prima.Question.Standing{effect: :allow, caller: :person}
               )

      assert {:error, %Prima.Refusal{class: :unauthenticated}} = Questions.forget(chain, "qan_x")

      for %{action: action} = op <- Sanctum.Providers.Question.definition().operations do
        assert op.planes == [:external], action
        assert op.consent == :interactive, action
      end

      assert row(person.ctx, ref).state == "open"
    end

    test "a paired device's answer counts", person do
      {_run, ref} = open!(person)
      %{ctx: device} = Sanctum.Test.Devices.paired!(person.ctx.user_id)

      assert {:ok, %{questions: [%{ref: ^ref}]}} = call(device, "pending", %{})

      assert {:ok, %{state: "denied"}} =
               call(device, "answer", %{
                 "ref" => ref,
                 "answer" => %{"effect" => "deny", "lasts" => "once"}
               })
    end

    test "this caller is refused for a run whose caller is unknown; a passed time too", person do
      {_run, ref} = open!(person, caller: "unknown")

      assert {:error, %Prima.Refusal{reason: :unknown_caller}} =
               Questions.answer(
                 person.ctx,
                 ref,
                 answer(%{"effect" => "allow", "lasts" => "always", "covers" => "this_caller"})
               )

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_iso8601()

      assert {:error, %Prima.Refusal{reason: :until_passed}} =
               Questions.answer(
                 person.ctx,
                 ref,
                 answer(%{
                   "effect" => "deny",
                   "lasts" => %{"until" => past},
                   "covers" => "any_caller"
                 })
               )

      assert {:error, {:invalid_argument, _}} =
               call(person.ctx, "answer", %{"ref" => ref, "answer" => %{"effect" => "maybe"}})

      assert row(person.ctx, ref).state == "open"
    end

    test "a waiting ask sees an answer given meanwhile", person do
      {run, ref} = open!(person)
      waiter = Task.async(fn -> Questions.wait(person.ctx, run.attempt_id, 1, 5_000) end)

      # The answer is given only once the waiter has read the question
      # open and sleeps until its next read. A wait announces nothing and
      # no caller can see one, so this reads the waiter's own stack.
      Prima.Test.Wait.wait_until(
        fn -> between_reads?(waiter.pid) end,
        5_000,
        "the waiter's first read"
      )

      {:ok, _} = Questions.answer(person.ctx, ref, once("allow"))
      assert {:answer, :allowed} = Task.await(waiter)
      assert :pending != Questions.wait(person.ctx, run.attempt_id, 1, 0)
      assert {:answer, {:none, :invalid}} = Questions.wait(person.ctx, run.attempt_id, 9, 0)
    end

    test "a wait that times out answers pending", person do
      {run, _ref} = open!(person)
      assert :pending = Questions.wait(person.ctx, run.attempt_id, 1, 600)
    end
  end

  # ---------------------------------------------------------------------------
  # The fresh confirmation
  # ---------------------------------------------------------------------------

  describe "always allow, for any caller" do
    @widest %{"effect" => "allow", "lasts" => "always", "covers" => "any_caller"}

    test "on the card, is written only after its confirmation", person do
      {run, ref} = open!(person)
      args = %{"ref" => ref, "answer" => @widest}

      assert {:error, {:confirmation_required, %{id: id, operation: "question.answer"}}} =
               call(person.ctx, "answer", args)

      assert row(person.ctx, ref).state == "open"
      assert standing(person.ctx) == []
      refute_received {:question, :answered, _, _}

      proven!(person.ctx, id)
      repeat = %{person.ctx | confirmation_id: id}
      assert {:ok, %{state: "allowed"}} = call(repeat, "answer", args)
      assert [%{caller: "any", effect: "allow", until: nil}] = standing(person.ctx)
      assert_receive {:question, :answered, %{ref: ^ref}, false}

      assert {:ok, %{state: "consumed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )

      assert {:answer, :allowed} = Questions.wait(person.ctx, run.attempt_id, 1, 0)
    end

    test "a proof for another answer, or already spent, does not write it", person do
      {_run, ref} = open!(person)
      {_run, other} = open!(person)

      # Another action's question, which the answer written does not settle.
      rows = request(%{line: {:ask, "delete_rows"}})
      {:pending, third} = Questions.ask(asking(person.ctx), run!(person), 1, rows)

      {:error, {:confirmation_required, %{id: id}}} =
        call(person.ctx, "answer", %{"ref" => other, "answer" => @widest})

      proven!(person.ctx, id)
      repeat = %{person.ctx | confirmation_id: id}

      assert {:error, {:confirmation_required, %{id: fresh}}} =
               call(repeat, "answer", %{"ref" => ref, "answer" => @widest})

      assert fresh != id
      assert row(person.ctx, ref).state == "open"

      assert {:ok, %{state: "allowed"}} =
               call(repeat, "answer", %{"ref" => other, "answer" => @widest})

      assert {:error, {:confirmation_required, _}} =
               call(repeat, "answer", %{"ref" => third, "answer" => @widest})

      assert row(person.ctx, third).state == "open"
    end

    test "a proof for an answer whose question ended writes nothing", person do
      {run, ref} = open!(person)

      {:error, {:confirmation_required, %{id: id}}} =
        call(person.ctx, "answer", %{"ref" => ref, "answer" => @widest})

      proven!(person.ctx, id)
      {:ok, _} = end!(person.ctx, run)

      assert {:error, %Prima.Refusal{reason: :not_pending}} =
               call(%{person.ctx | confirmation_id: id}, "answer", %{
                 "ref" => ref,
                 "answer" => @widest
               })

      assert standing(person.ctx) == []
    end

    test "on question.set, is written only after its confirmation, under the words shown",
         person do
      args = %{
        "publisher" => "local",
        "name" => "tables",
        "line" => "ask delete_table",
        "declaration_digest" => shown("delete_table"),
        "standing" => %{"effect" => "allow", "until" => nil, "caller" => "any"}
      }

      assert {:error, {:confirmation_required, %{id: id, operation: "question.set"}}} =
               call(person.ctx, "set", args)

      assert standing(person.ctx) == []
      proven!(person.ctx, id)

      # A newer version rewords the action meanwhile: the words shown are
      # still an installed version's, and they are what is kept.
      ship!(person.ctx, "tables", "1.1.0", [
        %{"name" => "delete_table", "title" => "remove a table"}
      ])

      assert {:ok, %{caller: "any", effect: "allow", declaration_digest: digest}} =
               call(%{person.ctx | confirmation_id: id}, "set", args)

      assert digest == shown("delete_table")

      # The newer words are another answer, with a confirmation of their own.
      reworded = %{
        args
        | "declaration_digest" =>
            Prima.Manifest.Asks.digest(%{name: "delete_table", title: "remove a table"})
      }

      assert {:error, {:confirmation_required, %{id: fresh}}} = call(person.ctx, "set", reworded)
      refute fresh == id
    end

    test "every other answer set beforehand needs the session alone", person do
      for standing <- [
            %{"effect" => "allow", "until" => nil, "caller" => "person"},
            %{
              "effect" => "allow",
              "until" => DateTime.to_iso8601(hour_from_now()),
              "caller" => "any"
            },
            %{"effect" => "deny", "until" => nil, "caller" => "any"}
          ] do
        assert {:ok, %{effect: _}} =
                 call(person.ctx, "set", %{
                   "publisher" => "local",
                   "name" => "tables",
                   "line" => "ask delete_rows",
                   "declaration_digest" => shown("delete_rows"),
                   "standing" => standing
                 })
      end

      # The deny for any caller removed the allow for one caller.
      assert [%{caller: "any", effect: "deny"}] = standing(person.ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Setting, listing and forgetting
  # ---------------------------------------------------------------------------

  describe "permissions set beforehand" do
    defp set(ctx, action, standing),
      do:
        call(ctx, "set", %{
          "publisher" => "local",
          "name" => "tables",
          "line" => "ask " <> action,
          "declaration_digest" => shown(action),
          "standing" => standing
        })

    test "cover a later run; answers lists them with the callers asked before", person do
      {_run, ref} = open!(person, caller: "agent:helper")
      {:ok, _} = Questions.answer(person.ctx, ref, once("deny"))

      assert {:ok, %{id: id}} =
               set(person.ctx, "delete_table", %{"effect" => "deny", "caller" => "agent:helper"})

      run = run!(person, caller: "agent:helper")
      assert {:answer, :denied} = Questions.ask(asking(person.ctx), run, 1, request())

      assert {:ok, %{answers: [%{id: ^id, caller: "agent:helper"}], callers: ["agent:helper"]}} =
               call(person.ctx, "answers", %{"publisher" => "local", "name" => "tables"})

      assert {:ok, %{}} = call(person.ctx, "forget", %{"id" => id})
      assert standing(person.ctx) == []
      assert {:error, {:not_found, "permission", ^id}} = Questions.forget(person.ctx, id)
    end

    test "bind the words the person was shown, never another version's", person do
      v2 =
        ship!(person.ctx, "tables", "2.0.0", [
          %{"name" => "delete_table", "title" => "delete every table"}
        ])

      until = DateTime.to_iso8601(hour_from_now())

      assert {:ok, %{declaration_digest: digest}} =
               set(person.ctx, "delete_table", %{
                 "effect" => "allow",
                 "until" => until,
                 "caller" => "any"
               })

      assert digest == shown("delete_table")

      # It covers a run of the version whose words were shown, and asks
      # again in a run of the version that reworded them.
      assert {:answer, :allowed} = Questions.ask(asking(person.ctx), run!(person), 1, request())

      v2_run =
        run!(person, reference: "r:local.tables:2.0.0", release: v2.release_digest)

      assert {:pending, _ref} = Questions.ask(asking(person.ctx), v2_run, 1, request())
    end

    test "are refused for another action's words, or the same words of another reagent",
         person do
      title = "delete the warehouse"

      ship!(person.ctx, "warehouse", "1.0.0", [
        %{"name" => "delete_table", "title" => title}
      ])

      for digest <- [
            shown("delete_rows"),
            Prima.Manifest.Asks.digest(%{name: "delete_table", title: title})
          ] do
        assert {:error, %Prima.Refusal{reason: :undeclared}} =
                 call(person.ctx, "set", %{
                   "publisher" => "local",
                   "name" => "tables",
                   "line" => "ask delete_table",
                   "declaration_digest" => digest,
                   "standing" => %{"effect" => "deny", "caller" => "any"}
                 })
      end

      assert standing(person.ctx) == []
    end

    test "are refused while the entry facts cannot be read", person do
      port = Sanctum.Consent.Entries

      # The port with nothing installed, as before boot installs it, for
      # this one call; restored as it was however the test ends.
      Prima.Test.Env.without_persistent_term({port, :impl}, fn ->
        assert {:error, :entry_facts_unavailable} =
                 port.get_latest(person.ctx, "tables", "local", "r")

        assert {:error, :unavailable} =
                 set(person.ctx, "delete_table", %{
                   "effect" => "allow",
                   "caller" => "any",
                   "until" => DateTime.to_iso8601(hour_from_now())
                 })
      end)

      assert standing(person.ctx) == []
    end

    test "are refused when the version shown is removed after its words were read", person do
      handler = {__MODULE__, :removed_after_read}
      on_exit(fn -> :telemetry.detach(handler) end)
      test = self()

      # The first read of the registry that the set makes is followed at
      # once by the version's removal, which finds no answer yet to delete.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, meta, _config ->
            if self() == test and meta[:source] == "entries" do
              :telemetry.detach(handler)

              {:ok, _} =
                Arca.EntryStorage.delete_entry(
                  Context.actor(person.ctx),
                  "tables",
                  "1.0.0",
                  "local",
                  "r"
                )

              send(test, :removed)
            end
          end,
          nil
        )

      {:ok, until_hour} =
        Prima.Question.Standing.decode(%{
          "effect" => "allow",
          "caller" => "any",
          "until" => DateTime.to_iso8601(hour_from_now())
        })

      result =
        Questions.set(
          person.ctx,
          "local",
          "tables",
          "ask delete_table",
          shown("delete_table"),
          until_hour
        )

      assert_received :removed
      assert {:error, %Prima.Refusal{reason: :undeclared}} = result
      assert standing(person.ctx) == []
    end

    test "are refused when the words shown are no installed version's", person do
      # A digest no version declares.
      assert {:error, %Prima.Refusal{reason: :undeclared}} =
               call(person.ctx, "set", %{
                 "publisher" => "local",
                 "name" => "tables",
                 "line" => "ask delete_table",
                 "declaration_digest" => String.duplicate("0", 64),
                 "standing" => %{"effect" => "deny", "caller" => "any"}
               })

      # The version that was shown is replaced by one that rewords the
      # action between the page's rendering and its submitting.
      ship!(person.ctx, "tables", "2.0.0", [
        %{"name" => "delete_table", "title" => "delete every table"}
      ])

      {:ok, _} =
        Arca.EntryStorage.delete_entry(
          Context.actor(person.ctx),
          "tables",
          "1.0.0",
          "local",
          "r"
        )

      assert {:error, %Prima.Refusal{reason: :undeclared}} =
               set(person.ctx, "delete_table", %{"effect" => "deny", "caller" => "any"})

      assert standing(person.ctx) == []
    end

    test "are refused for an undeclared action, an unknown caller or a passed time", person do
      assert {:error, %Prima.Refusal{reason: :undeclared}} =
               set(person.ctx, "drop_database", %{"effect" => "deny", "caller" => "any"})

      assert {:error, %Prima.Refusal{reason: :unknown_caller}} =
               set(person.ctx, "delete_table", %{"effect" => "deny", "caller" => "unknown"})

      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_iso8601()

      assert {:error, %Prima.Refusal{reason: :until_passed}} =
               set(person.ctx, "delete_table", %{
                 "effect" => "allow",
                 "until" => past,
                 "caller" => "person"
               })

      assert {:error, {:invalid_argument, _}} =
               set(person.ctx, "delete_table", %{"effect" => "allow", "caller" => "nobody"})

      assert {:error, {:not_found, "reagent", _}} =
               call(person.ctx, "set", %{
                 "publisher" => "local",
                 "name" => "absent",
                 "line" => "ask delete_table",
                 "declaration_digest" => shown("delete_table"),
                 "standing" => %{"effect" => "deny", "caller" => "any"}
               })

      assert standing(person.ctx) == []
    end

    test "another person's permission cannot be listed or forgotten", person do
      {:ok, %{id: id}} = set(person.ctx, "delete_table", %{"effect" => "deny", "caller" => "any"})
      other = person!("questions-forget")

      assert {:error, {:not_found, "permission", ^id}} =
               call(other.ctx, "forget", %{"id" => id})

      assert {:ok, %{answers: [], callers: []}} =
               call(other.ctx, "answers", %{"publisher" => "local", "name" => "tables"})

      assert [%{id: ^id}] = standing(person.ctx)
    end

    test "a declared restore's effect: questions ended, allows gone, denies kept", person do
      {_run, _ref} = open!(person)
      set(person.ctx, "delete_table", %{"effect" => "allow", "caller" => "person"})
      set(person.ctx, "delete_rows", %{"effect" => "deny", "caller" => "any"})

      instance = person.ctx.instance
      {:ok, _} = Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), :none)
      {:ok, _} = Arca.SecurityTransitions.restore(instance, slot: :none)
      ctx = session!(person.user, person.athanor)

      assert {:ok, %{questions: []}} = call(ctx, "pending", %{})

      assert {:ok, %{answers: [%{line: "ask delete_rows", effect: "deny"}]}} =
               call(ctx, "answers", %{"publisher" => "local", "name" => "tables"})
    end
  end

  # ---------------------------------------------------------------------------
  # While the storage reserve is spent
  # ---------------------------------------------------------------------------

  describe "the declaration a permission rests on" do
    # A reagent `local.archive` at 1.0.0 declaring `delete_table` titled
    # `title`, published through the registry: its row as the port reads it.
    defp publish_archive!(ctx, title) do
      manifest = %{
        "name" => "archive",
        "publisher" => "local",
        "version" => "1.0.0",
        "asks" => [%{"name" => "delete_table", "title" => title}]
      }

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "archive",
            publisher: "local",
            version: "1.0.0",
            manifest: Jason.encode!(manifest)
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, row} = Sanctum.Consent.Entries.get_latest(ctx, "archive", "local", "r")
      row
    end

    defp archive_run!(person, release),
      do:
        run!(person,
          reference: "r:local.archive:1.0.0",
          release: release.release_digest
        )

    defp for_an_hour(effect),
      do: %{
        "effect" => effect,
        "lasts" => %{"until" => DateTime.to_iso8601(hour_from_now())},
        "covers" => "any_caller"
      }

    test "a waiting card's lasting answer is refused once the reagent has left, and a reinstall asks again",
         person do
      release = publish_archive!(person.ctx, "delete a table")

      assert {:pending, ref} =
               Questions.ask(asking(person.ctx), archive_run!(person, release), 1, request())

      assert_receive {:question, :opened, %{ref: ^ref}, false}

      assert {:ok, %{removed_with: []}} =
               Compendium.Registry.delete(person.ctx, "archive", "1.0.0", "local", "r", %{
                 registrations: [],
                 answers: true
               })

      assert {:error, %Prima.Refusal{reason: :removed, message: message}} =
               call(person.ctx, "answer", %{"ref" => ref, "answer" => for_an_hour("allow")})

      assert message =~ "No installed version asks for this permission in these words"
      assert standing(person.ctx, "local", "archive") == []
      assert row(person.ctx, ref).state == "open"
      refute_received {:question, :answered, _meta, _in_transaction}

      # Installed again, its next run is asked: nothing stood in between.
      release = publish_archive!(person.ctx, "delete a table")

      assert {:pending, _ref} =
               Questions.ask(asking(person.ctx), archive_run!(person, release), 1, request())
    end

    test "a release deleted and published again before anything after the removal asks starts again",
         person do
      release = publish_archive!(person.ctx, "delete a table")

      assert {:pending, ref} =
               Questions.ask(asking(person.ctx), archive_run!(person, release), 1, request())

      assert {:ok, _} =
               call(person.ctx, "answer", %{"ref" => ref, "answer" => for_an_hour("allow")})

      assert [_allow] = standing(person.ctx, "local", "archive")
      handler = {__MODULE__, :reinstalled}
      on_exit(fn -> :telemetry.detach(handler) end)
      test = self()

      # The removal's row is deleted; at the first read after it outside
      # any transaction, before the registry's delete answers, the release
      # is published again.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, meta, _config ->
            cond do
              self() != test ->
                :ok

              String.starts_with?(meta.query, ~s(DELETE FROM "entries")) ->
                Process.put(handler, :deleted)

              Process.get(handler) == :deleted and not Arca.Repo.in_transaction?() ->
                :telemetry.detach(handler)
                send(test, {:reinstalled, publish_archive!(person.ctx, "delete a table")})

              true ->
                :ok
            end
          end,
          nil
        )

      assert {:ok, %{removed_with: []}} =
               Compendium.Registry.delete(person.ctx, "archive", "1.0.0", "local", "r", %{
                 registrations: [],
                 answers: true
               })

      assert_received {:reinstalled, release}
      assert standing(person.ctx, "local", "archive") == []

      assert {:pending, _ref} =
               Questions.ask(asking(person.ctx), archive_run!(person, release), 1, request())
    end

    test "a card whose reagent has left is still answered once, and leaves nothing standing",
         person do
      release = publish_archive!(person.ctx, "delete a table")

      assert {:pending, ref} =
               Questions.ask(asking(person.ctx), archive_run!(person, release), 1, request())

      assert {:ok, %{removed_with: []}} =
               Compendium.Registry.delete(person.ctx, "archive", "1.0.0", "local", "r", %{
                 registrations: [],
                 answers: true
               })

      assert {:ok, %{state: "allowed"}} =
               call(person.ctx, "answer", %{
                 "ref" => ref,
                 "answer" => %{"effect" => "allow", "lasts" => "once"}
               })

      assert standing(person.ctx, "local", "archive") == []
    end

    test "a release published again under the same version in other words refuses the words shown",
         person do
      publish_archive!(person.ctx, "delete a table")
      handler = {__MODULE__, :republished}
      on_exit(fn -> :telemetry.detach(handler) end)
      test = self()

      # Right after the set reads the release, it is removed and published
      # again under the same version, in other words.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, meta, _config ->
            if self() == test and meta[:source] == "entries" do
              :telemetry.detach(handler)

              {:ok, %{removed_with: []}} =
                Compendium.Registry.delete(person.ctx, "archive", "1.0.0", "local", "r", %{
                  registrations: [],
                  answers: true
                })

              send(test, {:republished, publish_archive!(person.ctx, "delete every table")})
            end
          end,
          nil
        )

      result =
        call(person.ctx, "set", %{
          "publisher" => "local",
          "name" => "archive",
          "line" => "ask delete_table",
          "declaration_digest" => shown("delete_table"),
          "standing" => %{"effect" => "deny", "caller" => "any"}
        })

      assert_received {:republished, %{manifest: manifest}}
      assert inspect(manifest) =~ "delete every table"
      assert {:error, %Prima.Refusal{reason: :undeclared}} = result
      assert standing(person.ctx, "local", "archive") == []
    end

    # The mailer at 1.0.0 under `manifest`, laid in the person's tree and
    # registered from it: its release digest.
    defp lay_mailer!(ctx, manifest) do
      unit =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "r", "local", "mailer", "1.0.0",
          manifest: manifest
        )

      {:ok, entry} = Compendium.Registry.register_from_arca(ctx, unit, force: true)
      entry.release_digest
    end

    # A credential line's standing answer matches by the line's words, the need's key and host,
    # so a reagent changed in place under them keeps it; making that ask again is a decision.
    for {what, path, value} <- [
          {"attachment header", ["needs", "key", "attach", "name"], "x-service-key"},
          {"field", ["needs", "key", "fields"], ["different"]}
        ] do
      test "a reagent back with another #{what} in its need after its folder went is still " <>
             "covered by the Always given before (matching is by the line's words)",
           %{ctx: ctx} = person do
        old = lay_mailer!(ctx, mailer_manifest())
        entry = vault_entry!(ctx, "kept")
        line = {:credential, {"key", "api.example.com"}}

        ask = fn release ->
          run = run!(person, reference: @mailer, release: release)
          credential(person, run, 1, line, nil)
        end

        assert {:pending, ref} = ask.(old)

        assert {:ok, %{state: "allowed"}} =
                 Questions.answer(ctx, ref, always("allow"), %{vault_entry_id: entry.id})

        unit = Compendium.EntryPath.version_dir("r", "local", "mailer", "1.0.0")
        :ok = Arca.delete_tree(Context.actor(ctx), unit)

        assert {:error, :not_found} =
                 Compendium.Registry.get(ctx, "mailer", "1.0.0", "local", "r")

        assert [_kept] = standing(ctx, "local", "mailer")

        back = lay_mailer!(ctx, put_in(mailer_manifest(), unquote(path), unquote(value)))
        refute back == old
        assert {:answer, {:allowed, _entry}} = ask.(back)
      end
    end
  end

  describe "below the storage reserve's mark" do
    test "the reads are admitted and the writes refused by the gate", person do
      {_run, ref} = open!(person)
      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :depleted)

      assert {:ok, %{questions: [%{ref: ^ref}]}} = call(person.ctx, "pending", %{})

      assert {:ok, %{answers: []}} =
               call(person.ctx, "answers", %{"publisher" => "local", "name" => "tables"})

      reserve = Arca.StorageReserve.refusal()

      for {action, args} <- [
            {"answer", %{"ref" => ref, "answer" => %{"effect" => "deny", "lasts" => "once"}}},
            {"set",
             %{
               "publisher" => "local",
               "name" => "tables",
               "line" => "ask delete_table",
               "declaration_digest" => shown("delete_table"),
               "standing" => %{"effect" => "deny", "caller" => "any"}
             }},
            {"forget", %{"id" => "qan_x"}}
          ] do
        assert {:error, %Prima.Refusal{class: :unavailable, reason: ^reserve}} =
                 call(person.ctx, action, args),
               action
      end

      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :ok)
      assert row(person.ctx, ref).state == "open"
    end
  end

  # ---------------------------------------------------------------------------
  # Run ends and removals
  # ---------------------------------------------------------------------------

  describe "a visit's run" do
    # A visit's run is its owner's, in the owner's athanor, and names the
    # person visiting on its root's row (`Opus.Tincture`).
    test "stops at once at a line nothing covers, its question left to the owner naming the " <>
           "visitor, root and child alike, while the owner's own watched run waits on a card",
         person do
      visitor = person!("questions-visitor")
      visit = run!(person, visitor_id: visitor.user.id)

      for run <- [visit, run!(person, parent: visit)] do
        assert {:answer, :asked} = Questions.ask(asking(person.ctx), run, 1, request())

        assert {:ok, %{state: "left", user_id: owner, visitor_id: visiting}} =
                 by_key(person, run, 1)

        assert {owner, visiting} == {person.ctx.user_id, visitor.user.id}
        assert_receive {:question, :opened, %{user_id: ^owner}, false}
      end

      own = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), own, 1, request())
      assert {:ok, %{state: "open", visitor_id: nil}} = by_key(person, own, 1)
    end

    test "the owner's cards read each visitor's name once, however many of theirs wait", person do
      visitor = person!("twice-visitor")

      for _visit <- 1..2 do
        run = run!(person, visitor_id: visitor.user.id)
        assert {:answer, :asked} = Questions.ask(asking(person.ctx), run, 1, request())
      end

      id = visitor.user.id
      reads = :counters.new(1, [])
      handler = make_ref()

      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measures, meta, _config ->
            if meta.source == "users" and id in (meta.params || []),
              do: :counters.add(reads, 1, 1)
          end,
          nil
        )

      assert {:ok, [%{preview: %{visitor: name}}, %{preview: %{visitor: name}}]} =
               Questions.pending(person.ctx)

      assert is_binary(name)
      assert :counters.get(reads, 1) == 1
    end

    test "a stopped visit closes with the sentence naming its owner, and its child ends the " <>
           "root with it; the owner's own unwatched run keeps the sentence of its screens",
         person do
      visitor = person!("questions-visitor")
      owner = Sanctum.Tenancy.Users.public_name(person.ctx.instance, person.ctx.user_id)
      sentence = Opus.Close.visit_stopped_at_line(owner)
      # The sentence is stored with the run for good: it says what happened,
      # never that anything still waits.
      assert sentence == "Stopped at a question for #{owner}: the question went to their screens."

      refute sentence =~ "your screens"

      attached = fn opts ->
        Cyfr.Test.AttemptFixtures.attached!(
          opts ++ [ctx: asking(person.ctx), entry_ref: @reagent, release_digest: person.release]
        )
      end

      ask = fn fixture ->
        Cyfr.Test.AttemptFixtures.call(fixture, "question_ask", %{
          "ask_no" => 1,
          "action" => "delete_table",
          "summary" => "Drop the table users",
          "operation" => "DROP TABLE users"
        })
      end

      root = attached.(share_use: Cyfr.Test.Visit.use!(person.ctx, visitor.user.id))
      assert %{"error" => "asked"} = ask.(root)
      assert {:error, %{message: ^sentence}} = Cyfr.Test.AttemptWaiter.await(root.pid, root.close)

      # Its row is classed as any run that stopped at a question, so a canvas,
      # which reads a run's cause by its class, reads it as stopped there.
      assert %{error_message: ^sentence, error_class: "confirmation_required"} =
               execution(root.execution_id)

      assert Cyfr.Bus.Payload.cause(:confirmation_required) == :stopped_at_question

      # A child names no visitor; its root's row does, and its stop ends
      # the root with the same words.
      parent = attached.(share_use: Cyfr.Test.Visit.use!(person.ctx, visitor.user.id))

      child =
        attached.(
          parent_execution_id: parent.execution_id,
          parent_attempt: parent.attempt,
          root_execution_id: parent.execution_id
        )

      assert %{"error" => "asked"} = ask.(child)

      assert {:error, %{message: ^sentence}} =
               Cyfr.Test.AttemptWaiter.await(child.pid, child.close)

      assert {:error, %{message: ^sentence}} =
               Cyfr.Test.AttemptWaiter.await(parent.pid, parent.close)

      assert %{error_message: ^sentence} = execution(parent.execution_id)

      own = attached.(ctx: asking(person.ctx, :programmatic))
      assert %{"error" => "asked"} = ask.(own)
      stopped = Opus.Close.stopped_at_line(@reagent, {:ask, "delete_table"})
      assert {:error, %{message: ^stopped}} = Cyfr.Test.AttemptWaiter.await(own.pid, own.close)
    end

    test "a credential line counts no answer naming a share given to the owner, root and " <>
           "child alike, and its card offers none; the owner's own run counts it",
         person do
      release = ship_needing!(person.ctx)
      own = vault_entry!(person.ctx, "own")
      line = {:credential, {"key", "api.example.com"}}
      text = "credential key api.example.com"

      # A third person's key, shared with everyone on the CYFR, so it is
      # offered to the owner.
      third = person!("questions-third")
      theirs = vault_entry!(third.ctx, "theirs")
      share = Arca.Test.Shares.share!(Context.actor(third.ctx), theirs.id)

      visitor = person!("questions-visitor")

      visit = fn ->
        run!(person, reference: @mailer, release: release, visitor_id: visitor.user.id)
      end

      child = fn -> run!(person, reference: @mailer, release: release, parent: visit.()) end
      owners = fn -> run!(person, reference: @mailer, release: release) end
      ask = fn run -> credential(person, run, 1, line, nil) end

      stand = fn entry ->
        assert {:ok, _standing} =
                 Questions.set(
                   person.ctx,
                   "local",
                   "mailer",
                   text,
                   Prima.Question.Line.digest(text),
                   %Prima.Question.Standing{effect: :allow, caller: :person},
                   entry
                 )
      end

      stand.(%{share_id: share.id})
      share_id = share.id
      assert {:answer, {:allowed, %{share_id: ^share_id}}} = ask.(owners.())

      for run <- [visit.(), child.()] do
        assert {:answer, :asked} = ask.(run)
        assert {:ok, %{ref: ref, state: "left", share_id: nil}} = by_key(person, run, 1)

        # The owner's card of the visit's line offers their own entry
        # alone, and an answer naming the share is refused.
        assert {:ok, [%{entries: entries}]} = Questions.pending(person.ctx, ref)
        assert Enum.map(entries, &Map.get(&1, :vault_entry_id)) == [own.id]

        assert {:error, %Prima.Refusal{reason: :entry_not_offered}} =
                 Questions.answer(person.ctx, ref, always("allow"), %{share_id: share.id})
      end

      # With their own entry allowed beside the share, a visit uses it,
      # where the owner's own run has two allowed and asks.
      stand.(%{vault_entry_id: own.id})
      own_id = own.id

      for run <- [visit.(), child.()] do
        assert {:answer, {:allowed, %{vault_entry_id: ^own_id}}} = ask.(run)
      end

      assert {:pending, _ref} = ask.(owners.())
    end

    # The owner's confirm on a share's card is the share: the card reads
    # each line at the release a visit's root resolves, the tincture's own
    # pin, not the newest installed.
    test "a share's card reads a key at the release the tincture pins, as a visit's root " <>
           "resolves it, when a newer release drops its need",
         person do
      ctx = person.ctx
      pinned = ship_needing!(ctx)
      office = vault_entry!(ctx, "office")
      visitor = person!("questions-visitor")
      now = DateTime.utc_now()

      manifest = %{
        "name" => "board",
        "version" => "1.0.0",
        "publisher" => "local",
        "type" => "tincture",
        "tincture" => %{"entry" => "index.html"},
        "dependencies" => %{"static" => [%{"ref" => @mailer, "reason" => "mail"}]}
      }

      digest = "sha256:" <> String.duplicate("a", 64)
      {:ok, release} = Compendium.ReleaseDigest.compute(digest, manifest)

      {:ok, _row} =
        Arca.EntryStorage.put_entry(Context.actor(ctx), %{
          id: "cmp_board_#{System.unique_integer([:positive])}",
          name: "board",
          publisher: "local",
          publisher_id: "local|local|testns",
          version: "1.0.0",
          kind: "t",
          description: "board",
          tags: "[]",
          exports: "[]",
          size: 100,
          manifest: Jason.encode!(manifest),
          digest: digest,
          release_digest: release,
          source: Compendium.Source.filesystem(),
          signature_verified: false,
          inserted_at: now,
          updated_at: now
        })

      text = "credential key api.example.com"

      assert {:ok, _standing} =
               Questions.set(
                 ctx,
                 "local",
                 "mailer",
                 text,
                 Prima.Question.Line.digest(text),
                 %Prima.Question.Standing{effect: :allow, caller: {:tincture, "local.board"}},
                 %{vault_entry_id: office.id}
               )

      card_keys = fn ->
        assert {:error, {:confirmation_required, %{id: id}}} =
                 Sanctum.Shares.create(ctx, %{tincture: "t:local.board", audience: "everyone"})

        {:ok, row} = Arca.PendingConfirmations.get(Context.actor(ctx), Prima.Confirmation.ref(id))
        Jason.decode!(row.preview)["details"]["keys"]
      end

      keys = ["key for api.example.com: office"]
      assert card_keys.() == keys

      # A newer release that needs no key: the visit's root still runs the
      # pinned one, and the key's allow serves it.
      ship!(ctx, "mailer", "2.0.0", @asks)

      assert {:ok, %{version: "2.0.0"}} =
               Sanctum.Consent.Entries.get_latest(ctx, "mailer", "local", "r")

      assert {:ok, %{decision: edge}} =
               Opus.Admission.root_edge(ctx, "t:local.board", @mailer)

      assert edge.entry["release_digest"] == pinned

      visit =
        run!(person,
          reference: edge.reference,
          release: edge.entry["release_digest"],
          visitor_id: visitor.user.id,
          caller: "tincture:local.board"
        )

      office_id = office.id

      assert {:answer, {:allowed, %{vault_entry_id: ^office_id}}} =
               credential(person, visit, 1, {:credential, {"key", "api.example.com"}}, nil)

      assert card_keys.() == keys
    end
  end

  describe "a run's end" do
    test "is announced for each question its write closed, by how it ended", person do
      {run, ref} = open!(person)
      {:ok, %{closed_questions: closed}} = end!(person.ctx, run)
      assert [%{ref: ^ref}] = closed

      :ok = Questions.ended(person.ctx.instance, person.ctx.athanor_id, closed, :withdrawn)
      assert_receive {:question, :withdrawn, %{ref: ^ref, user_id: user_id}, false}
      assert user_id == person.ctx.user_id

      :ok = Questions.ended(person.ctx.instance, person.ctx.athanor_id, closed, :expired)
      assert_receive {:question, :expired, %{ref: ^ref}, false}
      assert {:ok, %{questions: []}} = call(person.ctx, "pending", %{})
    end

    test "waiting lists the open questions for a person's attention", person do
      {_run, ref} = open!(person)

      assert {:ok,
              [%{ref: ^ref, label: "tables wants to delete a table", opened_at: %DateTime{}}]} =
               Questions.waiting(person.ctx)
    end

    test "waiting counts what can still be answered: an open question past its deadline is " <>
           "not, until its run's end leaves it",
         person do
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      run = run!(person, deadline: past)
      assert {:pending, ref} = Questions.ask(asking(person.ctx), run, 1, request())
      assert {:error, _closed} = Questions.answer(person.ctx, ref, always("allow"))
      assert {:ok, []} = Questions.waiting(person.ctx)

      assert {:ok, %{closed_questions: [%{state: "left"}]}} = end!(person.ctx, run)
      assert {:ok, [%{ref: ^ref}]} = Questions.waiting(person.ctx)
    end
  end

  describe "a removal" do
    # The reagent `local.archive` at `version`, declaring the fixture's
    # actions, published through the registry into `ctx`'s athanor.
    defp publish!(ctx, version) do
      manifest =
        %{"name" => "archive", "publisher" => "local", "version" => version, "asks" => @asks}

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "archive",
            publisher: "local",
            version: version,
            manifest: Jason.encode!(manifest)
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      :ok
    end

    defp delete!(ctx, version),
      do:
        assert(
          {:ok, %{removed_with: _}} =
            Compendium.Registry.delete(ctx, "archive", version, "local", "r", %{
              registrations: [],
              answers: true
            })
        )

    defp answers(ctx), do: standing(ctx, "local", "archive")

    defp archive_answer!(ctx, attrs \\ %{}), do: put!(ctx, Map.put(attrs, :name, "archive"))

    defp unit(version),
      do: Compendium.EntryPath.version_dir("r", "local", "archive", version)

    # The reagent `local.archive` at `version` committed into the tree as
    # a unit lands, with `description`; the registry derives its row.
    defp lay!(actor, version, description) do
      manifest = %{
        "name" => "archive",
        "publisher" => "local",
        "version" => version,
        "description" => description,
        "asks" => @asks
      }

      files =
        [
          {[Compendium.EntryPath.wasm_name()], Cyfr.Test.Guests.wasm(:reagent)},
          {[Compendium.EntryPath.manifest_name()], Jason.encode!(manifest)}
        ] ++ Cyfr.Test.Guests.unit_files(:reagent)

      {:ok, _written} =
        Arca.Overlay.commit_unit(actor, unit(version), {:files, files}, cap: :exempt)

      :ok
    end

    test "of the last reagent release deletes its answers, though a tincture of its name remains",
         person do
      actor = Context.actor(person.ctx)
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      {:ok, _tincture} =
        Arca.EntryStorage.put_entry(actor, %{
          id: "test_archive_page",
          name: "archive",
          version: "2.0.0",
          kind: "t",
          description: "The archive's page",
          tags: "[]",
          digest: "sha256:archive-page",
          release_digest: "sha256:archive-page",
          size: 1,
          manifest: Jason.encode!(%{"name" => "archive", "tincture" => %{}}),
          publisher: "local",
          publisher_id: person.ctx.user_id,
          source: Compendium.Source.filesystem(),
          signature_verified: false,
          inserted_at: now,
          updated_at: now
        })

      publish!(person.ctx, "1.0.0")
      archive_answer!(person.ctx)
      archive_answer!(person.ctx, %{line: "ask delete_rows", effect: "deny"})

      delete!(person.ctx, "1.0.0")
      assert answers(person.ctx) == []

      assert {:ok, _tincture} =
               Arca.EntryStorage.get_entry(actor, "archive", "2.0.0", "local", "t")
    end

    test "of one of two releases keeps them, and of the second deletes them", person do
      publish!(person.ctx, "1.0.0")
      publish!(person.ctx, "1.1.0")
      archive_answer!(person.ctx)

      delete!(person.ctx, "1.0.0")
      assert [_kept] = answers(person.ctx)

      delete!(person.ctx, "1.1.0")
      assert answers(person.ctx) == []
    end

    test "of a version while another remains revokes nothing, as before", person do
      publish!(person.ctx, "1.0.0")
      publish!(person.ctx, "1.1.0")
      publish!(person.ctx, "2.0.0")
      archive_answer!(person.ctx)
      events = [[:cyfr, :sanctum, :consent, :changed]]
      pid = self()

      :telemetry.attach_many(
        {__MODULE__, :consent},
        events,
        fn _event, _m, meta, _c -> send(pid, {:consent, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, :consent}) end)

      delete!(person.ctx, "1.0.0")
      assert [_kept] = answers(person.ctx)
      refute_received {:consent, _}
    end

    # A release that goes with its unit, not by its person's uninstall:
    # the answers stay, so the same release back is covered as before.
    test "of the last release by the projection's reconcile keeps its answers", person do
      publish!(person.ctx, "1.0.0")
      archive_answer!(person.ctx)

      :ok = Arca.delete_tree(Context.actor(person.ctx), unit("1.0.0"))

      assert {:error, :not_found} =
               Compendium.Registry.get(person.ctx, "archive", "1.0.0", "local", "r")

      assert [_kept] = answers(person.ctx)
    end

    # The uninstall deletes the files before the row: the reconcile may
    # remove the row in between, and the uninstall's row deletion then
    # finds none. It forgets the answers all the same.
    test "of the last release by an uninstall whose row the reconcile removed first deletes " <>
           "its answers",
         person do
      publish!(person.ctx, "1.0.0")
      archive_answer!(person.ctx)
      actor = Context.actor(person.ctx)

      :ok = Arca.delete_tree(actor, unit("1.0.0"))

      assert {:error, :not_found} =
               Compendium.Registry.get(person.ctx, "archive", "1.0.0", "local", "r")

      assert [_kept] = answers(person.ctx)
      {:ok, _} = Arca.EntryStorage.delete_entry(actor, "archive", "1.0.0", "local", "r")
      assert answers(person.ctx) == []
    end

    test "of a release the reconcile replaces in the same transaction keeps its answers",
         person do
      actor = Context.actor(person.ctx)
      laid = fn description -> lay!(actor, "1.0.0", description) end

      # A unit the tree derives its row from, laid as a unit lands.
      laid.("first")

      assert {:ok, %{description: "first"}} =
               Compendium.Registry.get(person.ctx, "archive", "1.0.0", "local", "r")

      archive_answer!(person.ctx)

      # The same version's manifest rewritten in the tree: its row is
      # removed and written again by one replacement.
      laid.("rewritten")

      assert {:ok, %{description: "rewritten"}} =
               Compendium.Registry.get(person.ctx, "archive", "1.0.0", "local", "r")

      assert [_kept] = answers(person.ctx)
    end

    test "rolled back keeps the answers it deleted", person do
      publish!(person.ctx, "1.0.0")
      archive_answer!(person.ctx)
      actor = Context.actor(person.ctx)

      assert {:error, :undone} =
               Arca.Repo.transaction(fn ->
                 {:ok, _} =
                   Arca.EntryStorage.delete_entry(
                     actor,
                     "archive",
                     "1.0.0",
                     "local",
                     "r"
                   )

                 assert answers(person.ctx) == []
                 Arca.Repo.rollback(:undone)
               end)

      assert [_kept] = answers(person.ctx)

      assert {:ok, _release} =
               Arca.EntryStorage.get_entry(actor, "archive", "1.0.0", "local", "r")
    end

    test "in one athanor leaves another's answers for the same reagent", person do
      other = person!("other-athanor")
      publish!(person.ctx, "1.0.0")
      publish!(other.ctx, "1.0.0")
      archive_answer!(person.ctx)
      archive_answer!(other.ctx)

      delete!(person.ctx, "1.0.0")
      assert answers(person.ctx) == []
      assert [_kept] = answers(other.ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Who may use the door, through the gate
  # ---------------------------------------------------------------------------

  describe "every caller, through the gate, on all five operations" do
    # An open question to answer once and a permission to forget, both the
    # person's own.
    defp fixture!(person) do
      {_run, ref} = open!(person)
      %{id: id} = put!(person.ctx, %{line: "ask delete_table", caller: "agent:fixture"})
      %{ref: ref, id: id}
    end

    defp operations(fixture) do
      [
        {"pending", %{}},
        {"answer", %{"ref" => fixture.ref, "answer" => %{"effect" => "deny", "lasts" => "once"}}},
        {"answers", %{"publisher" => "local", "name" => "tables"}},
        {"set",
         %{
           "publisher" => "local",
           "name" => "tables",
           "line" => "ask delete_rows",
           "declaration_digest" => shown("delete_rows"),
           "standing" => %{"effect" => "deny", "caller" => "person"}
         }},
        {"forget", %{"id" => fixture.id}}
      ]
    end

    # Nothing a refused call could have changed has changed.
    defp untouched!(person, fixture) do
      assert row(person.ctx, fixture.ref).state == "open"
      assert [%{id: id, line: "ask delete_table"}] = standing(person.ctx)
      assert id == fixture.id
    end

    defp granting_authority do
      node = "r:local.question-matrix"

      tools =
        Enum.map(Sanctum.Providers.Question.definition().operations, &"question.#{&1.action}")

      {:ok, blob} =
        Prima.Authority.Blob.parse(%{
          "canonical" => "jcs-1",
          "nodes" => %{
            node => %{
              "limits" => %{
                "timeout" => "1m",
                "max_memory_bytes" => 67_108_864,
                "max_request_size" => 1_048_576,
                "max_response_size" => 5_242_880,
                "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
                "max_concurrent_tasks" => 10
              },
              "edges" => %{"@ingress" => %{"tools" => tools}}
            }
          }
        })

      {:ok, auth} =
        Prima.Authority.root(
          %{
            source_ref: node,
            activation: %{node => "sha256:question-matrix"}
          },
          blob,
          ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
        )

      auth
    end

    test "an API key is refused by the gate's consent class", person do
      fixture = fixture!(person)

      key =
        Context.build(
          instance: person.ctx.instance,
          user_id: person.ctx.user_id,
          athanor_id: person.ctx.athanor_id,
          scope: :athanor,
          permissions: [:*],
          auth_method: :api_key,
          api_key_id: "key_questions",
          authenticated: true,
          via: :mcp
        )

      for {action, args} <- operations(fixture) do
        assert {:error,
                %Prima.Refusal{
                  class: :forbidden,
                  reason: {:consent_class_required, {:surface_not_permitted, :api_key}},
                  stage: :admission
                }} = call(key, action, args),
               action
      end

      untouched!(person, fixture)
    end

    # A frame's context is the person's, under the frame credential's
    # surface (`Sanctum.Caller`'s frame clause sets `auth_method:
    # :tincture` and `frame`); it is assembled here as that clause leaves it.
    test "a frame's credential is refused by the gate's consent class", person do
      fixture = fixture!(person)

      frame = %{
        person.ctx
        | auth_method: :tincture,
          session_token_hash: nil,
          frame: %{id: "fcr_questions", tincture: "t:local.board:1.0.0"}
      }

      for {action, args} <- operations(fixture) do
        assert {:error,
                %Prima.Refusal{
                  class: :forbidden,
                  reason: {:consent_class_required, {:surface_not_permitted, :tincture}},
                  stage: :admission
                }} = call(frame, action, args),
               action
      end

      untouched!(person, fixture)
    end

    test "a running chain a signed-in person started is refused: no action is in-chain", person do
      fixture = fixture!(person)
      chain = Context.enter_guest(%{person.ctx | origin: :interactive})
      auth = granting_authority()

      for {action, args} <- operations(fixture) do
        assert {:error, refusal} =
                 Sanctum.Gate.call_in_chain(
                   "question",
                   chain,
                   Map.put(args, "action", action),
                   auth,
                   lineage: Cyfr.Test.AttemptFixtures.lineage!(chain)
                 ),
               action

        sentence = "Tool action 'question.#{action}' is not reachable from a running chain"

        assert %Prima.Refusal{class: :internal, reason: ^sentence, stage: :admission} = refusal
      end

      untouched!(person, fixture)
    end

    test "an unauthenticated caller is refused before any consent is asked", person do
      fixture = fixture!(person)

      anonymous =
        Context.build(
          instance: person.ctx.instance,
          athanor_id: person.ctx.athanor_id,
          scope: :athanor,
          permissions: [],
          authenticated: false,
          via: :screen
        )

      for {action, args} <- operations(fixture) do
        assert {:error,
                %Prima.Refusal{
                  class: :unauthenticated,
                  reason: {:tool_auth_required, "question"},
                  stage: :admission
                }} = call(anonymous, action, args),
               action
      end

      untouched!(person, fixture)
    end

    test "a signed-in page and a paired device are admitted",
         person do
      %{ctx: device} = Sanctum.Test.Devices.paired!(person.ctx.user_id)

      callers = [
        {"page",
         &PrismWeb.Ops.call_tool(person.ctx, Prima.OperationName.name("question", &1), &2)},
        {"device", &call(device, &1, &2)}
      ]

      for {surface, call} <- callers do
        fixture = fixture!(person)

        results =
          Map.new(operations(fixture), fn {action, args} -> {action, call.(action, args)} end)

        json = fn {:ok, result} -> result |> Jason.encode!() |> Jason.decode!() end

        assert %{"questions" => pending} = json.(results["pending"]), surface
        assert fixture.ref in Enum.map(pending, & &1["ref"]), surface
        assert %{"state" => "denied"} = json.(results["answer"]), surface
        assert %{"answers" => listed} = json.(results["answers"]), surface
        assert fixture.id in Enum.map(listed, & &1["id"]), surface

        assert %{"line" => "ask delete_rows", "effect" => "deny", "caller" => "person"} =
                 json.(results["set"]),
               surface

        assert {:ok, _empty} = results["forget"], surface
        refute fixture.id in Enum.map(standing(person.ctx), & &1.id), surface
        assert row(person.ctx, fixture.ref).state == "denied"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Ownership, one dimension at a time
  # ---------------------------------------------------------------------------

  # A person has one athanor and a session is focused on a seat of its
  # person alone, so no credential names another person in this athanor,
  # or this person in another athanor. Each case is the owner's boundary
  # (`Sanctum.Questions`) asked with the context assembled by hand: a real
  # session of one, refocused on the other's athanor.
  describe "ownership" do
    defp each_door(ctx, fixture) do
      %{
        pending: Questions.pending(ctx),
        one: Questions.pending(ctx, fixture.ref),
        answer: Questions.answer(ctx, fixture.ref, once("allow")),
        answers: Questions.answers(ctx, "local", "tables"),
        forget: Questions.forget(ctx, fixture.id)
      }
    end

    defp refused_every_door!(person, ctx) do
      {_run, ref} = open!(person)
      %{id: id} = put!(person.ctx, %{caller: "agent:owner"})
      fixture = %{ref: ref, id: id}
      doors = each_door(ctx, fixture)

      assert {:ok, []} = doors.pending
      assert {:ok, []} = doors.one
      assert {:error, {:not_found, "question", ^ref}} = doors.answer
      assert {:ok, %{answers: [], callers: []}} = doors.answers
      assert {:error, {:not_found, "permission", ^id}} = doors.forget

      assert row(person.ctx, ref).state == "open"
      assert [%{id: ^id}] = standing(person.ctx)
      refute_received {:question, :answered, _, _}
      fixture
    end

    test "another person in the same athanor reaches none of the person's rows", person do
      other = person!("questions-same-athanor")
      in_mine = %{other.ctx | athanor_id: person.ctx.athanor_id}
      refused_every_door!(person, in_mine)

      # What they set is theirs: it covers no ask of the person's, and the
      # person's list does not show it.
      assert {:ok, %{user_id: user_id}} =
               Questions.set(
                 in_mine,
                 "local",
                 "tables",
                 "ask delete_table",
                 shown("delete_table"),
                 %Prima.Question.Standing{effect: :allow, caller: :person, until: nil}
               )

      assert user_id == other.ctx.user_id
      run = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, request())
      assert [%{caller: "agent:owner"}] = standing(person.ctx)
    end

    test "the same person in another athanor reaches none of their rows here", person do
      other = person!("questions-other-athanor")
      ship!(other.ctx, "tables", "1.0.0", @asks)
      elsewhere = %{person.ctx | athanor_id: other.ctx.athanor_id}
      refused_every_door!(person, elsewhere)

      assert {:ok, %{athanor_id: athanor_id}} =
               Questions.set(
                 elsewhere,
                 "local",
                 "tables",
                 "ask delete_table",
                 shown("delete_table"),
                 %Prima.Question.Standing{effect: :allow, caller: :person, until: nil}
               )

      assert athanor_id == other.ctx.athanor_id
      run = run!(person)
      assert {:pending, _ref} = Questions.ask(asking(person.ctx), run, 1, request())
      assert [%{caller: "agent:owner"}] = standing(person.ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # The fresh confirmation, further
  # ---------------------------------------------------------------------------

  describe "the widest answer's confirmation" do
    @widest_answer %{"effect" => "allow", "lasts" => "always", "covers" => "any_caller"}
    @widest_set %{
      "publisher" => "local",
      "name" => "tables",
      "line" => "ask delete_table",
      "declaration_digest" =>
        Prima.Manifest.Asks.digest(%{name: "delete_table", title: "delete a table"}),
      "standing" => %{"effect" => "allow", "until" => nil, "caller" => "any"}
    }

    # A person whose account lists a device key, and that device paired
    # here and connected over its channel: its proof is its own.
    defp device_person! do
      {pub, _priv} = key = :crypto.generate_key(:eddsa, :ed25519)
      n = System.unique_integer([:positive])

      {:ok, user} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|questions-device-#{n}",
          provider: "github",
          email: "questions-device#{n}@example.com",
          verified: true
        })

      athanor = Sanctum.Test.People.athanor!(user)
      account = TestContext.account!(user.id, device: pub)
      ctx = session!(user, athanor)
      reagent = ship!(ctx, "tables", "1.0.0", @asks)

      {:ok, device_key} = Prima.Identity.Key.new(alg: :ed25519, kind: :device, pub: pub)
      client_id = Prima.UUID7.generate_id("pcl")

      holder =
        Map.merge(Sanctum.Test.Devices.holder(), %{
          client_id: client_id,
          entry: :loopback,
          peer: nil
        })

      :ok =
        Sanctum.DeviceUnlock.pair(ctx.instance, %{id: user.id}, holder, device_key, account.head)

      {:ok, %{certificate: bytes}} =
        Arca.DeviceCertificates.current(
          Prima.Actor.in_athanor(ctx.instance, athanor.id),
          client_id
        )

      {:ok, certificate} = bytes |> Jason.decode!() |> Prima.DeviceCert.decode()

      device =
        Sanctum.Test.Devices.connected!(%{
          client_id: client_id,
          certificate: certificate,
          key: key
        })

      %{
        user: user,
        athanor: athanor,
        ctx: ctx,
        release: reagent.release_digest,
        device: device,
        key: key
      }
    end

    test "is given from a paired device with the device's own proof" do
      %{device: device, key: key} = person = device_person!()
      {_run, ref} = open!(person)
      args = %{"ref" => ref, "answer" => @widest_answer}

      assert {:error, {:confirmation_required, %{id: id}}} = call(device, "answer", args)
      assert row(person.ctx, ref).state == "open"

      cref = Prima.Confirmation.ref(id)

      assert {:ok, %{request: encoded}} =
               Sanctum.Gate.call_external("confirmation", device, %{
                 "action" => "request",
                 "ref" => cref
               })

      {:ok, request} = Prima.SignIn.decode(encoded)

      answer =
        request
        |> Sanctum.Test.Devices.answer(key)
        |> Prima.SignIn.DeviceAnswer.encode()

      assert {:ok, %{state: "confirmed"}} =
               Sanctum.Gate.call_external("confirmation", device, %{
                 "action" => "confirm",
                 "ref" => cref,
                 "answer" => answer
               })

      assert {:ok, %{state: "allowed"}} = call(%{device | confirmation_id: id}, "answer", args)
      assert [%{caller: "any", effect: "allow", until: nil}] = standing(person.ctx)
    end

    test "a proof one person made is no proof for another", person do
      other = person!("questions-other-proof")
      ship!(other.ctx, "tables", "1.0.0", @asks)

      assert {:error, {:confirmation_required, %{id: id}}} = call(person.ctx, "set", @widest_set)
      proven!(person.ctx, id)

      # The very same arguments, repeated by the other person under the
      # first person's proof: asked again, nothing written, the proof unspent.
      assert {:error, {:confirmation_required, %{id: fresh}}} =
               call(%{other.ctx | confirmation_id: id}, "set", @widest_set)

      assert fresh != id
      assert standing(other.ctx) == []

      assert {:ok, %{state: "confirmed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )

      assert {:ok, %{caller: "any"}} =
               call(%{person.ctx | confirmation_id: id}, "set", @widest_set)
    end

    test "a deadline that passes between the proof and the repeat writes nothing", person do
      {_run, ref} = open!(person, deadline: DateTime.add(DateTime.utc_now(), 3, :second))
      args = %{"ref" => ref, "answer" => @widest_answer}

      assert {:error, {:confirmation_required, %{id: id}}} = call(person.ctx, "answer", args)
      proven!(person.ctx, id)

      deadline = row(person.ctx, ref).deadline
      # sleep-ok: the question's deadline under test passes between the proof and the repeat, by
      # 200 ms
      Process.sleep(max(DateTime.diff(deadline, DateTime.utc_now(), :millisecond), 0) + 200)

      assert {:error, %Prima.Refusal{reason: :not_pending}} =
               call(%{person.ctx | confirmation_id: id}, "answer", args)

      assert row(person.ctx, ref).state == "open"
      assert standing(person.ctx) == []

      assert {:ok, %{state: "confirmed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )

      refute_received {:question, :answered, _, _}
    end
  end

  # ---------------------------------------------------------------------------
  # The proof is used with the write
  # ---------------------------------------------------------------------------

  # The write is rolled back after its verification ran: a handler of the
  # repository's own query event (`[:arca, :repo, :query]`, emitted in the
  # querying process), attached by the test alone, watches this process's
  # statements. Once the write has begun (an UPDATE of `questions` or an
  # INSERT into `question_answers`), once the proof was consumed (an
  # UPDATE of `pending_confirmations`), it rolls the write's transaction
  # back to its savepoint, so the write's commit then commits nothing. The
  # test runs in the sandbox's transaction, so the write's transaction is
  # that savepoint, named by the driver; the consumption's own transaction
  # runs inside it and opens none. A proof used outside the write's
  # transaction never arms it, and the write commits.
  describe "the proof's use and the write commit together" do
    defp roll_back_after_consumption! do
      test = self()
      handler = {__MODULE__, :rollback, make_ref()}

      savepoint = "exqlite_savepoint"

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measurements, %{query: query, source: source}, _config ->
            if self() == test, do: watch(query, source, savepoint, test)
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      handler
    end

    defp watch(query, source, savepoint, test) do
      step = Process.get({__MODULE__, :rollback}, :idle)
      verb = query |> String.split(" ", parts: 2) |> hd() |> String.upcase()

      cond do
        step == :idle and
            {verb, source} in [{"UPDATE", "questions"}, {"INSERT", "question_answers"}] ->
          Process.put({__MODULE__, :rollback}, :writing)

        step == :writing and {verb, source} == {"UPDATE", "pending_confirmations"} ->
          Process.put({__MODULE__, :rollback}, :done)
          Arca.Repo.query!("ROLLBACK TO SAVEPOINT #{savepoint}")
          send(test, :write_rolled_back)

        true ->
          :ok
      end
    end

    defp still_unanswered!(person, ref, id) do
      if ref, do: assert(row(person.ctx, ref).state == "open")
      assert standing(person.ctx) == []

      assert {:ok, %{state: "confirmed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )

      assert_received :write_rolled_back
    end

    test "on the card: rolled back, the question stays open and the proof unspent", person do
      {_run, ref} = open!(person)
      args = %{"ref" => ref, "answer" => @widest_answer}
      assert {:error, {:confirmation_required, %{id: id}}} = call(person.ctx, "answer", args)
      proven!(person.ctx, id)
      repeat = %{person.ctx | confirmation_id: id}

      handler = roll_back_after_consumption!()
      _rolled_back = call(repeat, "answer", args)
      :telemetry.detach(handler)
      still_unanswered!(person, ref, id)

      # The person repeats it, and it is written with the proof spent.
      assert {:ok, %{state: "allowed"}} = call(repeat, "answer", args)
      assert [%{caller: "any", effect: "allow"}] = standing(person.ctx)

      assert {:ok, %{state: "consumed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )
    end

    test "on question.set: rolled back, no permission and the proof unspent", person do
      assert {:error, {:confirmation_required, %{id: id}}} = call(person.ctx, "set", @widest_set)
      proven!(person.ctx, id)
      repeat = %{person.ctx | confirmation_id: id}

      handler = roll_back_after_consumption!()
      _rolled_back = call(repeat, "set", @widest_set)
      :telemetry.detach(handler)
      still_unanswered!(person, nil, id)

      assert {:ok, %{caller: "any", effect: "allow"}} = call(repeat, "set", @widest_set)

      assert {:ok, %{state: "consumed"}} =
               Arca.PendingConfirmations.get(
                 Context.actor(person.ctx),
                 Prima.Confirmation.ref(id)
               )
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action of question answers" do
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

    test "each success is its declared entry", person do
      held = fn action, entry, args ->
        Prima.Test.Answers.assert_answer(
          Sanctum.Provider,
          "question",
          action,
          entry,
          call(person.ctx, action, args)
        )
      end

      {_run, ref} = open!(person)
      assert %{questions: [_]} = held.("pending", "waiting", %{"ref" => ref})
      deny_once = %{"effect" => "deny", "lasts" => "once"}
      held.("answer", "settled", %{"ref" => ref, "answer" => deny_once})

      %{id: id} =
        held.("set", "permission", %{
          "publisher" => "local",
          "name" => "tables",
          "line" => "ask delete_table",
          "declaration_digest" => shown("delete_table"),
          "standing" => %{"effect" => "deny", "caller" => "agent:helper"}
        })

      assert %{answers: [_]} =
               held.("answers", "permissions", %{"publisher" => "local", "name" => "tables"})

      held.("forget", "gone", %{"id" => id})
    end

    # A credential line's card offers the entries it may use.
    test "a credential line's question, with the entries it offers, is its declared entry",
         person do
      release = ship_needing!(person.ctx)
      _entry = vault_entry!(person.ctx, "offered")
      line = {:credential, {"key", "api.example.com"}}
      run = run!(person, reference: @mailer, release: release)
      assert {:pending, ref} = credential(person, run, 1, line, nil)

      assert %{questions: [%{entries: [_ | _]}]} =
               Prima.Test.Answers.assert_answer(
                 Sanctum.Provider,
                 "question",
                 "pending",
                 "waiting",
                 call(person.ctx, "pending", %{"ref" => ref})
               )
    end
  end

  defp declared_tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "question"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []
end
