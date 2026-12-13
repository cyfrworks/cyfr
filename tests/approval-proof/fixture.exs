# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The approval proof's part in the running server, evaluated inside it by
# `bin/cyfr rpc` (tests/approval-proof/run.sh `approval_fixture`). The file
# evaluates to a function of the argument list; each command answers one
# line, `APPROVAL=` and a JSON object of bounded, non-secret facts. It
# answers no question and makes no entry: the person does that in the
# browser. It calls the real paths named below and reads back what they
# decided. A value the use path decides, and anything derived from a
# stored entry's sealed bytes but whether they match, is discarded here and
# never serialized.
#
# A person is named by SESSION_TOKEN, their sign-in's session, and acts
# under the context it establishes as a request establishes it
# (`Sanctum.Caller.establish/3`), at Prism (origin interactive). A command
# that takes more than its arguments reads it from ASK, the question file
# the proof wrote, by path, so nothing of it rides the command line.
#
# No runner runs here. A run is a root this fixture admits as the host
# admits one (`Sanctum.ExecutionStanding.capture/1`,
# `Arca.Execution.admit/3`), origin interactive, so its questions are
# watched; its credential line is asked as the host asks it
# (`Opus.Host.Question.decide/3`, which calls `Sanctum.Questions.ask/4`);
# and a use is what a guarded call's attach decides for a request
# (`Sanctum.Attach.check/4`, then `attach/5`), with nothing sent.
#
#   clock
#       The database's time (`Arca.ServerMetaStorage.now!/0`).
#
#   publish SESSION_TOKEN DIR NAME VERSION
#       The tincture under DIR committed into the person's athanor as the
#       local tincture NAME at VERSION, one unit, and registered from the tree
#       (`Compendium.Registry.register_from_arca/3`), the release's own
#       install path.
#
#   state SESSION_TOKEN ASK
#       In one read, everything the proof's README names, every row whole,
#       every column as its schema reads it: every row of the athanor's
#       `vault_entries` (tombstoned ones too), each sealed payload replaced
#       by the outcome of comparing it with the digest ASK's `payloads`
#       names for the entry's id; every row of its `vault_defaults`,
#       `questions` and `question_answers`; and, once every row is read, the
#       database's time. It picks no row out of a set and leaves no column
#       out. The executions this fixture admits stand in for running roots
#       and are not read.
#
#       A sealed payload is unsealed here as its owner unseals it
#       (`Sanctum.VaultReader`'s private `unseal_material/2`: the same AAD,
#       `Sanctum.Cipher.decrypt/3` and `Sanctum.Vault.Payload.decode/1`),
#       its decoded document hashed in its canonical text (`Prima.JCS`), and
#       the hash compared with the proof's digest of the document the person
#       typed. The answer is one of `matches`, `differs`, `does_not_unseal`
#       or `absent`; the material and its hash never leave this function.
#
#   requested SESSION_TOKEN ASK
#       For each entry ASK's `entries` describes (provider, field and the
#       destination the person sent), what `vault/create` stores for it: the
#       destination's canonical text (`Prima.Destination.canonical/1`), its
#       map (`Prima.Destination.to_map/1`), and the binding digest over the
#       entry's binding fields (`Sanctum.VaultReader.binding_digest/1`). What
#       the request implies, for the proof to compare with what is stored.
#
#   admit SESSION_TOKEN REFERENCE [CONNECTION]
#       The root a run of REFERENCE stands on, naming the entry CONNECTION
#       (none when empty), with no run started (`Opus.Admission.root/3`):
#       admitted with each credential need its ingress edge carries, as the
#       authority holds it (`Prima.Authority.Blob.Edge.need/2`: provider,
#       fields, scopes, attach rule and whether the reagent reads it), or
#       the refusal.
#
#   ask SESSION_TOKEN CALLER LINE_KIND ROOT ASK_NO [CONNECTION]
#       The credential line of the shipped reagent LINE_KIND (`openai` or
#       `openrouter`) asked for the call ASK_NO of the root ROOT, the run
#       naming the entry CONNECTION (none when empty). The first ask under
#       ROOT admits it: an execution of that id, of the reagent at its
#       installed release (`Compendium.inspect_entry/2`), its caller CALLER
#       (`person`, or a tincture's reference, its run's caller by publisher
#       and name as `Opus.Record` records one), origin interactive, its lease
#       and deadline an hour on; a later ask under ROOT reuses its execution
#       and attempt. The request is the one `Opus.Host.Question.credential/5`
#       builds, its digest SHA-256 of the call's root, number and line.
#       Answers the root's attempt, release and deadline, the decision or
#       the question that opened, and the question's row as the store holds
#       it (`Arca.Questions.by_key/4`).
#
#   decision SESSION_TOKEN ROOT ASK_NO
#       The decision of the call ASK_NO of ROOT as the run reads it
#       (`Sanctum.Questions.wait/4`, waiting none), with the entry it names.
#
#   use SESSION_TOKEN ROOT ASK_NO METHOD URL
#       The entry the call ASK_NO of ROOT was allowed held to a request of
#       METHOD to URL, for the need its line names as the root's authority
#       carries it: `Sanctum.Attach.check/4`, then `attach/5`. The value is
#       dropped here, unread; the answer is admitted with the field map it
#       was read by (`Sanctum.VaultReader.field_map/2`) and the attach rule,
#       or the refusal, beside the request as the proof sent it. The
#       entries' last-use writes are flushed before the answer
#       (`Arca.RecordSink`).

require Ecto.Query

# Its homes are a browser proof's, whose people's sessions are made at the
# browser address (tests/release-boot/fixture.exs `person`): each is
# established at the proxy listener.
fn args ->
  # The one CYFR this release has open: every command binds to it.
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    answer = fn map -> "APPROVAL=" <> Jason.encode!(map) end

    # The person as their session establishes them, at Prism.
    person_ctx = fn token ->
      {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy, via: :screen)
      %{ctx | origin: :interactive}
    end

    asked = fn path -> path |> File.read!() |> Jason.decode!() end

    tag = fn
      {tag, _payload} when is_atom(tag) -> Atom.to_string(tag)
      {tag, _one, _two} when is_atom(tag) -> Atom.to_string(tag)
      tag when is_atom(tag) -> Atom.to_string(tag)
      %Prima.Refusal{reason: reason} when is_atom(reason) -> Atom.to_string(reason)
      other -> Prima.LoggerContext.shape(other)
    end

    # A refusal as the proof compares it: its tag, and an entry's status
    # where the refusal names one.
    refusal = fn
      {:entry_unavailable, status} when is_binary(status) ->
        %{refusal: "entry_unavailable", status: status}

      reason ->
        %{refusal: tag.(reason)}
    end

    rows_of = fn query ->
      query |> Arca.Repo.all() |> Enum.map(&Map.delete(Map.from_struct(&1), :__meta__))
    end

    # An optional CONNECTION argument: absent or empty names none.
    connection = fn
      [] -> nil
      [""] -> nil
      [name] -> name
    end

    # The credential line each shipped reagent's run raises for a call to
    # the host its need names, as `Opus.Host.Question.credential/5` raises
    # it: the reagent, its need and that host.
    lines = %{
      "openai" => {"openai", "api_key", "api.openai.com"},
      "openrouter" => {"openrouter", "api_key", "openrouter.ai"}
    }

    # How long a root's lease and its questions' deadline run: past the
    # proof's end, so no sweep ends a root the proof still asks under.
    hold = 3600

    # A run's caller in `Prima.Question.Caller`'s text: `person` for her own
    # run, or the tincture a reference names, by its publisher and name, as
    # a tincture's run records it (`Opus.Record`).
    caller_of = fn
      "person" ->
        Prima.Question.Caller.encode(:person)

      reference ->
        {:ok, %Prima.EntryRef{namespace: publisher, name: name}} = Prima.EntryRef.parse(reference)
        Prima.Question.Caller.encode({:tincture, publisher <> "." <> name})
    end

    run_of = fn root, attempt, reference, digest, caller, started ->
      %{
        execution_id: root,
        attempt_id: attempt,
        root_execution_id: root,
        reagent_ref: reference,
        release_digest: digest,
        caller: caller,
        deadline: DateTime.add(started, hold, :second)
      }
    end

    # The root ROOT names, as the host holds a running one: admitted on the
    # first ask under it, as `tests/canvas-proof/fixture.exs` `questions`
    # admits one; a later ask reuses its execution, attempt, release and
    # caller.
    root_of = fn ctx, root, reagent, caller ->
      case Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), root) do
        %{current_attempt: attempt, reference: reference, caller: text, started_at: started} ->
          {:ok, release} = Compendium.inspect_entry(ctx, reference)
          {:ok, run_of.(root, attempt, reference, release["release_digest"], text, started)}

        nil ->
          {:ok, release} = Compendium.inspect_entry(ctx, Prima.EntryRef.build("r", "local", reagent))
          reference = Prima.EntryRef.build("r", "local", reagent, release["version"])
          text = caller_of.(caller)
          started = DateTime.utc_now()

          {:ok, grant} =
            Sanctum.ExecutionStanding.capture(
              Sanctum.Context.internal(ctx.instance, athanor_id: ctx.athanor_id, scope: :athanor, via: :system)
            )

          case Arca.Execution.admit(
                 ctx.instance,
                 %{
                   id: root,
                   root_execution_id: root,
                   reference: reference,
                   user_id: ctx.user_id,
                   athanor_id: ctx.athanor_id,
                   function: "api#run",
                   origin: :interactive,
                   caller: text,
                   started_at: started
                 },
                 lease_until: DateTime.add(started, hold, :second),
                 grant: grant,
                 verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
               ) do
            {:ok, %{attempt: attempt}} ->
              {:ok,
               run_of.(root, attempt.attempt, reference, release["release_digest"], text, started)}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end

    # What a decision tells the run: allowed with the entry it names,
    # denied, asked, none, or pending with the question's ref when the ask
    # opened one.
    decided = fn
      {:answer, {:allowed, entry}} -> %{decision: "allowed", entry: entry}
      {:answer, :allowed} -> %{decision: "allowed", entry: nil}
      {:answer, :denied} -> %{decision: "denied", entry: nil}
      {:answer, :asked} -> %{decision: "asked", entry: nil}
      {:answer, {:none, reason}} -> %{decision: "none", reason: tag.(reason)}
      {:pending, ref} -> %{decision: "pending", ref: ref}
      :pending -> %{decision: "pending"}
    end

    # Each credential need an edge carries, by name, as the authority holds
    # it.
    needs_of = fn edge ->
      Map.new(Map.keys(edge.needs), fn name ->
        {:ok, need} = Prima.Authority.Blob.Edge.need(edge, name)

        {name,
         %{
           provider: need.provider,
           fields: need.fields,
           scopes: need.scopes,
           attach: need.attach && Prima.Manifest.Needs.attach_to_map(need.attach),
           disclose: Map.get(need, :disclose) == true
         }}
      end)
    end

    # The field map a use read its own entry by: each field the need reads
    # to the entry's field that answers it.
    read_by = fn
      ctx, {:entry, id}, need ->
        {:ok, entry} = Sanctum.VaultReader.chosen(ctx, id, need)
        Sanctum.VaultReader.field_map(entry, need)

      _ctx, {:share, _id}, _need ->
        nil
    end

    # What `vault/create` stores for an attach-only entry of `provider`
    # holding the one field `field`, sent to `destination`: the canonical
    # destination text, its map, and the binding digest over the entry's
    # binding fields.
    requested = fn %{"provider" => provider, "field" => field, "destination" => destination} ->
      {:ok, parsed} = Prima.Destination.from_map(destination)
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

      %{destination: canonical, map: Prima.Destination.to_map(parsed), binding_digest: digest}
    end

    case args do
      ["clock"] ->
        answer.(%{now: DateTime.to_iso8601(Arca.ServerMetaStorage.now!())})

      ["publish", token, dir, name, version] ->
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy, via: :screen)
        actor = Sanctum.Context.actor(ctx)
        unit = Prima.EntryPath.version_dir("t", "local", name, version)

        # One commit of the whole unit, its row and its revision, as a local
        # build lands one (`Arca.Overlay.commit_unit/4`): a plain write under
        # `entries/` needs a unit already committed there.
        files =
          for file <- Path.wildcard(Path.join(dir, "**/*"), match_dot: false),
              File.regular?(file),
              do: {Path.split(Path.relative_to(file, dir)), File.read!(file)}

        {:ok, _written} = Arca.Overlay.commit_unit(actor, unit, {:files, files}, cap: :exempt)
        {:ok, entry} = Compendium.Registry.register_from_arca(ctx, unit, force: true)
        answer.(%{name: name, version: version, entry: Map.get(entry, :id)})

      ["state", token, ask] ->
        question = asked.(ask)
        typed = Map.get(question, "payloads", %{})
        ctx = person_ctx.(token)
        athanor_id = ctx.athanor_id

        # The stored payload against the digest of what the person typed: the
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

        entries =
          for entry <-
                rows_of.(
                  Ecto.Query.from(v in Arca.Schemas.VaultEntry, where: v.athanor_id == ^athanor_id)
                ) do
            Map.put(entry, :sealed_payload, payload.(entry))
          end

        defaults =
          rows_of.(
            Ecto.Query.from(d in Arca.Schemas.VaultDefault, where: d.athanor_id == ^athanor_id)
          )

        questions =
          rows_of.(Ecto.Query.from(q in Arca.Schemas.Question, where: q.athanor_id == ^athanor_id))

        answers =
          rows_of.(
            Ecto.Query.from(a in Arca.Schemas.QuestionAnswer, where: a.athanor_id == ^athanor_id)
          )

        # The database's time once every row is read: the end of the window a
        # stored time is held to.
        now = Arca.ServerMetaStorage.now!()

        answer.(%{
          now: DateTime.to_iso8601(now),
          entries: entries,
          defaults: defaults,
          questions: questions,
          answers: answers
        })

      ["requested", _token, ask] ->
        implied =
          for entry <- Map.fetch!(asked.(ask), "entries") do
            Map.take(requested.(entry), [:destination, :map, :binding_digest])
          end

        answer.(%{entries: implied})

      ["admit", token, reference | named] ->
        case Opus.Admission.root(person_ctx.(token), reference, connection: connection.(named)) do
          {:ok, %{authority: authority}} ->
            answer.(%{admitted: true, needs: needs_of.(authority.resources)})

          {:error, reason} ->
            answer.(Map.put(refusal.(reason), :admitted, false))
        end

      ["ask", token, caller, kind, root, ask_no | named] ->
        ctx = person_ctx.(token)
        number = String.to_integer(ask_no)
        {reagent, need, host} = Map.fetch!(lines, kind)
        line = {:credential, {need, host}}
        text = Prima.Question.Line.encode(line)

        case root_of.(ctx, root, reagent, caller) do
          {:ok, run} ->
            # The request as `Opus.Host.Question.credential/5` builds it; its
            # digest binds the call, here its root, number and line.
            request = %{
              line: line,
              summary: text,
              operation: text,
              masked: false,
              request_digest:
                :crypto.hash(:sha256, Enum.join([root, ask_no, text], " "))
                |> Base.encode16(case: :lower),
              connection: connection.(named)
            }

            decision = Sanctum.Questions.ask(ctx, run, number, request)
            {:ok, recipient} = Sanctum.Questions.recipient(ctx)

            row =
              case Arca.Questions.by_key(
                     Sanctum.Context.actor(ctx),
                     recipient,
                     run.attempt_id,
                     number
                   ) do
                {:ok, row} ->
                  %{
                    ref: row.ref,
                    line: row.line,
                    state: row.state,
                    caller: row.caller,
                    vault_entry_id: row.vault_entry_id,
                    share_id: row.share_id,
                    standing: row.standing_answer_id != nil
                  }

                {:error, reason} ->
                  refusal.(reason)
              end

            answer.(%{
              admitted: true,
              root: root,
              attempt_id: run.attempt_id,
              reagent_ref: run.reagent_ref,
              release_digest: run.release_digest,
              deadline: DateTime.to_iso8601(run.deadline),
              asked: decided.(decision),
              row: row
            })

          {:error, reason} ->
            answer.(Map.put(refusal.(reason), :admitted, false))
        end

      ["decision", token, root, ask_no] ->
        ctx = person_ctx.(token)

        case Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), root) do
          %{current_attempt: attempt} ->
            answer.(decided.(Sanctum.Questions.wait(ctx, attempt, String.to_integer(ask_no), 0)))

          _none ->
            answer.(%{decision: "none", reason: "no_root"})
        end

      ["use", token, root, ask_no, method, url] ->
        ctx = person_ctx.(token)
        actor = Sanctum.Context.actor(ctx)
        number = String.to_integer(ask_no)
        {:ok, recipient} = Sanctum.Questions.recipient(ctx)
        %{current_attempt: attempt, reference: reference} = Arca.Execution.get_tenant(actor, root)
        {:ok, row} = Arca.Questions.by_key(actor, recipient, attempt, number)
        {:ok, {:credential, {name, _host}}} = Prima.Question.Line.decode(row.line)
        {:ok, %{authority: authority}} = Opus.Admission.root(ctx, reference)
        {:ok, need} = Prima.Authority.Blob.Edge.need(authority.resources, name)
        request = %{uri: URI.parse(url), method: method}

        decision =
          case Sanctum.Questions.wait(ctx, attempt, number, 0) do
            {:answer, {:allowed, entry}} ->
              choice =
                case entry do
                  %{vault_entry_id: id} -> {:entry, id}
                  %{share_id: id} -> {:share, id}
                end

              # The value is dropped here, unread: only the rule it would be
              # attached by leaves.
              with {:ok, _checked} <- Sanctum.Attach.check(ctx, recipient, need, choice),
                   {:ok, %{attach: rule}} <-
                     Sanctum.Attach.attach(ctx, recipient, {name, need}, choice, request) do
                %{
                  admitted: true,
                  fields: read_by.(ctx, choice, need),
                  attach: Prima.Manifest.Needs.attach_to_map(rule)
                }
              else
                {:error, reason} -> Map.put(refusal.(reason), :admitted, false)
              end

            other ->
              %{admitted: false, refusal: "not_allowed", decided: decided.(other)}
          end

        :ok = Arca.RecordSink.flush(instance)

        answer.(
          Map.put(decision, :request, %{root: root, ask_no: number, method: method, url: url})
        )
    end
  end)
end
