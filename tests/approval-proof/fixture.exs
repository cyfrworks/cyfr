# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The approval proof's part in the running server, evaluated inside it by
# `bin/cyfr rpc` (tests/approval-proof/run.sh `approval_fixture`). The file
# evaluates to a function of the argument list; each command answers one
# line, `APPROVAL=` and a JSON object of bounded, non-secret facts. It
# grants nothing and binds nothing: the person does that in the browser.
# It calls the real paths named below and reads back what they decided.
# Material the use path resolves, and anything derived from a stored
# entry's sealed bytes but whether they match, is discarded here and never
# serialized.
#
# A person is named by SESSION_TOKEN, their sign-in's session, and acts
# under the context it establishes as a request establishes it
# (`Sanctum.Caller.establish/3`), at Prism (origin interactive). A command
# that takes more than its arguments reads it from ASK, the question file
# the proof wrote, by path, so nothing of it rides the command line.
#
#   clock
#       The database's time (`Arca.ServerMetaStorage.now!/1`).
#
#   publish SESSION_TOKEN DIR NAME VERSION
#       The tincture under DIR committed into the person's athanor as the
#       local tincture NAME at VERSION, one unit, and registered from the tree
#       (`Compendium.Registry.register_from_arca/3`), the release's own
#       install path, as tests/grant-proof/fixture.exs publishes its own.
#
#   state SESSION_TOKEN TINCTURE ASK
#       In one read, everything the proof's README names, every row whole,
#       every column as its schema reads it: every row of the athanor's
#       `vault_entries` (tombstoned ones too), each sealed payload replaced
#       by the outcome of comparing it with the digest ASK's `payloads`
#       names for the entry's id; every row of its `vault_defaults`; every
#       profile of TINCTURE in the athanor, every consent of those profiles and
#       every binding row of those consents; every row of the athanor's
#       `turns` and `executions`; and, once every row is read, the
#       database's time. It picks no row out of a set and leaves no column
#       out.
#
#       Beside it, for each source ASK's `heads` names, every profile of
#       that source in the athanor with its head: the head's revision and
#       how it was granted, each of its binding rows' binding fields, and
#       the vault its source node's ingress edge carries as the owner's
#       parser reads the head's blob (`Prima.Authority.Blob.parse/1`,
#       `edge_to_map/1`), none where the edge binds nothing.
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
#       map as a binding carries it (`Prima.Destination.to_map/1`), and the
#       binding digest over the entry's binding fields
#       (`Sanctum.VaultReader.binding_digest/1`). What the request implies,
#       for the proof to compare with what is stored.
#
#   derived SESSION_TOKEN ASK
#       What a commit of the decisions ASK's `spec` names writes on the
#       consent row of TINCTURE's head: the policy blob's text, its digest, the
#       activation's text, the shape digest and the commit digest, each built
#       by the owner's own public builders from the installed entries and
#       the decisions alone, as `Sanctum.Consent.Commit` builds them
#       (`Sanctum.Consent.BlobBuilder.build/5`, `vault_resource/1`,
#       `provided/3`, `encode/1`, `Sanctum.Consent.ShapeDerivation`,
#       `Sanctum.Consent.ShapeDigest`, `Sanctum.Consent.CommitDigest`), and
#       the source node's edges as the owner's parser reads that blob
#       (`Prima.Authority.Blob.parse/1`, `edge_to_map/1`). An entry is named
#       by its id and the request the person made for it (provider, field,
#       destination), never by its stored row; no consent row is read. A
#       decision names no field map, so each binding projects the automatic
#       map of its need over the one field she typed
#       (`Sanctum.Consent.Plan.field_map/2`), as the commit takes it.
#
#   admit SESSION_TOKEN TINCTURE
#       The real loader's answer for a run of TINCTURE under the person's context
#       (`Opus.authority_for/3`'s path), with no run started: the
#       profile and consent it roots on, the source node and the activation
#       digest it verified for it, and the source node's edges as the loaded
#       authority holds them; or the refusal.
#
#   use SESSION_TOKEN TINCTURE ASK
#       For each use ASK's `uses` names, the decision of the use path an
#       attached request takes (`Sanctum.Attach.resolve/5`): the binding the
#       loaded root's edge carries (the source's own calls, an account named
#       on them, or a dependency's edge), for a request of a method to a URL,
#       under the root execution id the proof names, with the profile and
#       consent the loader admitted. No request is sent and no execution
#       exists for the id: each answers, in the order asked, the request it
#       decides as the proof sent it (its edge, need, account, root, method
#       and URL) beside admitted or the refusal. The material an admission
#       resolves is dropped here, unread. The entries' last-use writes are
#       flushed before the answer (`Arca.RecordSink`).
#
#   thread SESSION_TOKEN
#       A thread of the person's, made through the `thread` operation's
#       `create` as a console makes one, holding no message.
#
#   say SESSION_TOKEN THREAD_ID TEXT
#       The person's own line TEXT on THREAD_ID, the row a person's send
#       leaves (`Aqua.Runner`'s `message/4`: the person as author, sent by
#       `Aqua.Runner.Admission.person()`, a text of what she typed), written
#       and shown to the thread's panes through `Aqua.Tape.append/3`. A send
#       writes that row through `Aqua.Tape.accept/3`, which opens its turn
#       in the same write; this writes the row alone, so no turn exists.
#       Answers the row's id.
#
#   announce SESSION_TOKEN TINCTURE THREAD_ID NAME MESSAGE_ID
#       The resolution a launch of TINCTURE naming the account NAME takes
#       (`Sanctum.Consent.Accounts.resolve/4`); when it is the one a turn
#       ends on, `connection_not_granted`, the event the loop then announces
#       on the turn's thread (`Aqua.Loop.end_for_account/2`), announced on
#       THREAD_ID through `Aqua.Tape.announce/4`: `:consent_required` with
#       the tincture, the person, the account and its need (none, the tincture
#       declaring one) and MESSAGE_ID, the message of the turn that asked
#       (`say`). No turn exists.
#
#   account SESSION_TOKEN TINCTURE NAME
#       `Sanctum.Consent.Accounts.resolve/4` for NAME: the entry and the
#       stored name, or the refusal.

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
      {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)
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

      {:entry_unavailable, _id, status} when is_binary(status) ->
        %{refusal: "entry_unavailable", status: status}

      reason ->
        %{refusal: tag.(reason)}
    end

    rows_of = fn query ->
      query |> Arca.Repo.all() |> Enum.map(&Map.delete(Map.from_struct(&1), :__meta__))
    end

    # What `vault/create` stores for an attach-only entry of `provider`
    # holding the one field `field`, sent to `destination`: the canonical
    # destination text, its map as a binding carries it, and the binding
    # digest over the entry's binding fields.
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

    # The loaded root of TINCTURE under the person's context and the source
    # node's edges by key.
    loaded = fn ctx, tincture ->
      case Opus.Admission.authority_and_stamp_for(ctx, :default, tincture) do
        {:ok, %{authority: authority, stamp: stamp}} ->
          graph = (stamp && stamp.activation_graph) || %{}
          {:ok, node} = Prima.Authority.Blob.node(authority.policy, tincture)
          {:ok, authority, graph, node.edges}

        {:error, reason} ->
          {:error, reason}
      end
    end

    edge_maps = fn edges ->
      Map.new(edges, fn {key, edge} -> {key, Prima.Authority.Blob.edge_to_map(edge)} end)
    end

    case args do
      ["clock"] ->
        answer.(%{now: DateTime.to_iso8601(Arca.ServerMetaStorage.now!(instance))})

      ["publish", token, dir, name, version] ->
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)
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

      ["state", token, tincture, ask] ->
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

        profiles =
          rows_of.(
            Ecto.Query.from(p in Arca.Schemas.Profile,
              where: p.athanor_id == ^athanor_id and p.source_ref == ^tincture
            )
          )

        profile_ids = Enum.map(profiles, & &1.id)

        consents =
          rows_of.(
            Ecto.Query.from(c in Arca.Schemas.Consent,
              where: c.athanor_id == ^athanor_id and c.profile_id in ^profile_ids
            )
          )

        consent_ids = Enum.map(consents, & &1.id)

        refs =
          rows_of.(
            Ecto.Query.from(r in Arca.Schemas.ConsentVaultRef,
              where: r.athanor_id == ^athanor_id and r.consent_id in ^consent_ids
            )
          )

        turns =
          rows_of.(Ecto.Query.from(t in Arca.Schemas.Turn, where: t.athanor_id == ^athanor_id))

        executions =
          rows_of.(Ecto.Query.from(e in Arca.Schemas.Execution, where: e.athanor_id == ^athanor_id))

        # Each named source's profiles with their heads: the binding rows'
        # binding fields and the ingress edge's vault, never a consent's or an
        # athanor's id.
        binding_fields =
          ~w(binding_key vault_entry_id via_label binding_digest lifetime_kind expires_at
             consumed_by_root)a

        head_of = fn profile ->
          head_id = profile.head_consent_id

          [consent] =
            rows_of.(
              Ecto.Query.from(c in Arca.Schemas.Consent,
                where: c.athanor_id == ^athanor_id and c.id == ^head_id
              )
            )

          bound =
            rows_of.(
              Ecto.Query.from(r in Arca.Schemas.ConsentVaultRef,
                where: r.athanor_id == ^athanor_id and r.consent_id == ^head_id
              )
            )

          {:ok, blob} = Prima.Authority.Blob.parse(consent.resolved_policy)
          {:ok, node} = Prima.Authority.Blob.node(blob, profile.source_ref)

          vault =
            case Map.fetch(node.edges, Prima.Authority.Blob.ingress_key()) do
              {:ok, edge} -> Map.get(Prima.Authority.Blob.edge_to_map(edge), "vault")
              :error -> nil
            end

          %{
            label: profile.label,
            kind: profile.kind,
            status: profile.status,
            revision: consent.revision,
            granted_via: consent.granted_via,
            refs: Enum.map(bound, &Map.take(&1, binding_fields)),
            vault: vault
          }
        end

        heads =
          Map.new(Map.get(question, "heads", []), fn source ->
            sourced =
              rows_of.(
                Ecto.Query.from(p in Arca.Schemas.Profile,
                  where: p.athanor_id == ^athanor_id and p.source_ref == ^source
                )
              )

            {source, Enum.map(sourced, head_of)}
          end)

        # The database's time once every row is read: the end of the window a
        # stored time is held to.
        now = Arca.ServerMetaStorage.now!(instance)

        answer.(%{
          now: DateTime.to_iso8601(now),
          entries: entries,
          defaults: defaults,
          profiles: profiles,
          consents: consents,
          refs: refs,
          turns: turns,
          executions: executions,
          heads: heads
        })

      ["requested", _token, ask] ->
        implied =
          for entry <- Map.fetch!(asked.(ask), "entries") do
            Map.take(requested.(entry), [:destination, :map, :binding_digest])
          end

        answer.(%{entries: implied})

      ["derived", token, ask] ->
        ctx = person_ctx.(token)
        spec = Map.fetch!(asked.(ask), "spec")
        tincture = Map.fetch!(spec, "tincture")

        {:ok, root_entry} = Sanctum.Consent.Plan.fetch_entry(ctx, tincture)
        {:ok, activation} = Sanctum.Consent.Entries.resolve(ctx, root_entry)
        graph = activation.graph
        {:ok, rows} = Sanctum.Consent.Plan.closure_rows(ctx, root_entry, graph)

        manifest_of = fn key ->
          {:ok, manifest} =
            Prima.Manifest.decode_strict(Map.get(Map.fetch!(rows, key), :manifest))

          manifest
        end

        need_of = fn key, name ->
          key
          |> manifest_of.()
          |> Prima.Manifest.Needs.from_manifest()
          |> Enum.find(&(&1.name == name))
        end

        lifetime = fn
          %{"kind" => "until", "until" => until} ->
            {:ok, instant, 0} = DateTime.from_iso8601(until)
            %{kind: "until", until: DateTime.truncate(instant, :microsecond)}

          %{"kind" => kind} ->
            %{kind: kind, until: nil}
        end

        digest_lifetime = fn
          %{kind: "until", until: until} -> %{kind: "until", until: DateTime.to_iso8601(until)}
          %{kind: kind} -> %{kind: kind}
        end

        # One decided binding of an entry the person chose, as the commit
        # resolves it: the automatic map of the need over the field she
        # typed, the need's scopes and attach rule, the entry's scope and the
        # destination and digest its request implies.
        bound = fn item, node ->
          need = need_of.(node, Map.fetch!(item, "need"))
          entry = Map.fetch!(item, "entry")
          implied = requested.(entry)

          %{
            need: need.name,
            name: Map.get(item, "name"),
            entry_id: Map.fetch!(entry, "id"),
            binding_digest: implied.binding_digest,
            scope: "athanor",
            destination: implied.map,
            attach: Prima.Manifest.Needs.attach_to_map(need.attach),
            fields: Sanctum.Consent.Plan.field_map(need, [Map.fetch!(entry, "field")]),
            scopes: need.scopes,
            lifetime: lifetime.(Map.fetch!(item, "lifetime")),
            renew: Map.get(item, "renew", false)
          }
        end

        bindings = for item <- Map.get(spec, "bindings", []), do: bound.(item, tincture)

        selections =
          for item <- Map.get(spec, "selections", []) do
            item
            |> bound.(Map.fetch!(item, "dep"))
            |> Map.merge(%{from: Map.fetch!(item, "from"), dep: Map.fetch!(item, "dep")})
          end

        {:ok, subset} =
          Sanctum.Consent.Normalize.subset(
            %{subset: Map.get(spec, "subset", %{})},
            :subset,
            :invalid_decision
          )

        # The source's bindings ride its ingress as one resource: the default
        # with each named account beside it (`Commit`'s `source_resource/1`).
        source_vault =
          case Enum.split_with(bindings, &is_nil(&1.name)) do
            {[], []} ->
              nil

            {[default], named} ->
              Sanctum.Consent.BlobBuilder.vault_resource(
                Map.put(default, :named, Enum.sort_by(named, & &1.name))
              )
          end

        {defaults, named} = Enum.split_with(selections, &is_nil(&1.name))
        chosen = Map.new(defaults, &{{&1.from, &1.dep}, &1})
        named = Enum.group_by(named, &{&1.from, &1.dep})

        # What each node provides each of its dependencies, as the commit
        # reads it (`Commit`'s `provided_edges/3`).
        provided =
          for from <- graph |> Map.keys() |> Enum.sort(),
              manifest = manifest_of.(from),
              dep <- Sanctum.Consent.BlobBuilder.dep_edges(manifest, graph, from),
              %{covered: [{_need, resource}]} <- [
                Sanctum.Consent.BlobBuilder.provided(manifest, dep, manifest_of.(dep))
              ],
              into: %{},
              do: {{from, dep}, resource}

        vault_fn = fn node_key, _row, _manifest -> if node_key == tincture, do: source_vault end

        edge_vault_fn = fn from, dep, _row, _manifest, _provided ->
          case Map.fetch(chosen, {from, dep}) do
            {:ok, selection} ->
              Sanctum.Consent.BlobBuilder.vault_resource(
                Map.put(selection, :named, Enum.sort_by(Map.get(named, {from, dep}, []), & &1.name))
              )

            :error ->
              Map.get(provided, {from, dep})
          end
        end

        {:ok, nodes} =
          Sanctum.Consent.BlobBuilder.build(ctx, graph, tincture, vault_fn,
            rows: rows,
            edge_vault_fn: edge_vault_fn,
            subset: subset
          )

        {:ok, blob_json} = Sanctum.Consent.BlobBuilder.encode(nodes)
        blob_digest = Prima.Digest.sha256(blob_json)
        {:ok, activation_json} = Prima.JCS.encode(graph)
        {:ok, input} = Sanctum.Consent.ShapeDerivation.shape_input(ctx, tincture)
        {:ok, shape_digest} = Sanctum.Consent.ShapeDigest.compute(input)

        # The decisions as the commit digest reads them (`Commit`'s
        # `digest_binding/1` and `digest_selection/1`).
        digest_binding = fn binding ->
          binding
          |> Map.take([:need, :binding_digest, :fields, :scopes, :name, :renew])
          |> Map.put(:entry_id, binding.entry_id)
          |> Map.put(:lifetime, digest_lifetime.(binding.lifetime))
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
        end

        digest_selection = fn selection ->
          selection
          |> Map.take([:from, :dep, :need, :binding_digest, :fields, :renew])
          |> Map.put(:entry_id, selection.entry_id)
          |> Map.put(:lifetime, digest_lifetime.(selection.lifetime))
          |> Prima.MapUtil.put_present(:name, selection.name)
        end

        {:ok, commit_digest} =
          Sanctum.Consent.CommitDigest.compute(%{
            removed: Map.get(spec, "removed", []),
            shape_digest: shape_digest,
            blob_digest: blob_digest,
            label: "default",
            kind: :owner,
            invoke_mode: :open_inert,
            bindings: Enum.map(bindings, digest_binding),
            selections: Enum.map(selections, digest_selection),
            tool_servers: [],
            override: false,
            subset: subset
          })

        {:ok, blob} = Prima.Authority.Blob.parse(blob_json)
        {:ok, node} = Prima.Authority.Blob.node(blob, tincture)

        answer.(%{
          resolved_policy: blob_json,
          blob_digest: blob_digest,
          activation: activation_json,
          shape_digest: shape_digest,
          commit_digest: commit_digest,
          node_digest: Map.get(graph, tincture),
          edges: edge_maps.(node.edges)
        })

      ["admit", token, tincture] ->
        case loaded.(person_ctx.(token), tincture) do
          {:ok, authority, graph, edges} ->
            answer.(%{
              admitted: true,
              profile_id: authority.profile_id,
              consent_id: authority.consent_id,
              node_ref: tincture,
              node_digest: Map.get(graph, tincture),
              edges: edge_maps.(edges)
            })

          {:error, reason} ->
            answer.(Map.put(refusal.(reason), :admitted, false))
        end

      ["use", token, tincture, ask] ->
        ctx = person_ctx.(token)
        uses = Map.fetch!(asked.(ask), "uses")

        case loaded.(ctx, tincture) do
          {:ok, authority, graph, edges} ->
            results =
              for use <- uses do
                target = Map.fetch!(use, "edge")

                found =
                  if target == Prima.Authority.Blob.ingress_key() do
                    Map.fetch(edges, target)
                  else
                    case Enum.find(edges, fn {key, _edge} ->
                           Prima.Authority.Blob.edge_target(key) == {:ok, target}
                         end) do
                      {_key, edge} -> {:ok, edge}
                      nil -> :error
                    end
                  end

                node_ref =
                  if target == Prima.Authority.Blob.ingress_key(), do: tincture, else: target

                facts = %{
                  node_ref: node_ref,
                  activation_digest: Map.get(graph, node_ref),
                  root_execution_id: Map.fetch!(use, "root"),
                  profile_id: authority.profile_id,
                  consent_id: authority.consent_id
                }

                request = %{
                  uri: URI.parse(Map.fetch!(use, "url")),
                  method: Map.fetch!(use, "method")
                }

                decision =
                  with {:ok, edge} <- found,
                       {:ok, vault} <-
                         Prima.Authority.Blob.vault_for(edge, Map.get(use, "account")) do
                    case Sanctum.Attach.resolve(ctx, vault, Map.fetch!(use, "need"), request, facts) do
                      # The material is dropped here, unread.
                      {:ok, _material} -> %{admitted: true}
                      {:error, reason} -> Map.put(refusal.(reason), :admitted, false)
                    end
                  else
                    :error -> %{admitted: false, refusal: "no_edge"}
                    {:error, reason} -> Map.put(refusal.(reason), :admitted, false)
                  end

                # The request this answers, as the proof sent it.
                Map.put(decision, :request, Map.take(use, ~w(edge need account root method url)))
              end

            :ok = Arca.RecordSink.flush(instance)
            answer.(%{admitted: true, results: results})

          {:error, reason} ->
            answer.(Map.put(refusal.(reason), :admitted, false))
        end

      ["thread", token] ->
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)
        {:ok, thread} = PrismWeb.Ops.call_tool(ctx, "thread", %{"action" => "today"})
        answer.(%{thread_id: Map.get(thread, :id) || Map.get(thread, "id")})

      ["say", token, thread_id, text] ->
        ctx = person_ctx.(token)

        {:ok, row} =
          Aqua.Tape.append(ctx, thread_id, %{
            author: ctx.user_id,
            sent_by: Aqua.Runner.Admission.person(),
            content: text
          })

        answer.(%{message_id: row.id})

      ["announce", token, tincture, thread_id, name, message_id] ->
        ctx = person_ctx.(token)

        case Sanctum.Consent.Accounts.resolve(ctx, :default, tincture, name) do
          {:error, :connection_not_granted} ->
            # What `Aqua.Loop.end_for_account/2` announces when a launch names
            # an account its tincture does not bind; the tincture declares one need.
            :ok =
              Aqua.Tape.announce(ctx, thread_id, :consent_required, %{
                ref: tincture,
                user_id: ctx.user_id,
                account: %{name: name, need: nil},
                message_id: message_id
              })

            answer.(%{resolution: "connection_not_granted", announced: true})

          {:ok, _bound} ->
            answer.(%{resolution: "bound", announced: false})

          {:error, reason} ->
            answer.(%{resolution: tag.(reason), announced: false})
        end

      ["account", token, tincture, name] ->
        case Sanctum.Consent.Accounts.resolve(person_ctx.(token), :default, tincture, name) do
          {:ok, %{entry_id: id, name: stored}} ->
            answer.(%{resolved: true, entry_id: id, name: stored})

          {:error, reason} ->
            answer.(Map.put(refusal.(reason), :resolved, false))
        end
    end
  end)
end
