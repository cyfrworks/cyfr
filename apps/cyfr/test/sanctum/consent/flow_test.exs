# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Consent.FlowTest do
  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Sanctum.Consent.Commit
  alias Sanctum.Consent.Loader
  alias Sanctum.Consent.Plan
  alias Sanctum.Providers.Profile
  alias Sanctum.Vault

  @wasm Cyfr.Test.Guests.wasm(:reagent)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "consent_flow_#{:rand.uniform(1_000_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp publish!(ctx, name, version \\ "1.0.0", attrs \\ %{}) do
    {:ok, component} =
      Compendium.Registry.publish_bytes(
        ctx,
        @wasm,
        Map.merge(%{name: name, version: version, type: "reagent"}, attrs)
      )

    component
  end

  # Entering a credential is a sensitive change: the entry is created
  # under the confirmation its person proved
  # (`Sanctum.TestContext.create_vault/2`). The walks and grants below
  # then run on the session alone.
  defp entry!(ctx, over \\ %{}) do
    {:ok, view} =
      Sanctum.TestContext.create_vault(
        ctx,
        Map.merge(
          %{
            name: "conn-#{System.unique_integer([:positive])}",
            kind: "api_key",
            # The label and the host the cases' declared need names; a slot
            # of a manifest declaring none matches neither.
            provider_hint: "anthropic.com",
            fields: %{"url" => "https://db.example", "anon_key" => "anon"},
            # A case reads what the attach answers, so the entry is disclosed.
            destination: %{"hosts" => ["api.anthropic.com"]},
            disclose: true
          },
          over
        )
      )

    view
  end

  defp walk!(ctx, ref, decisions_over \\ %{}) do
    {:ok, plan} = Plan.plan(ctx, %{ref: ref})
    decisions = Map.merge(%{ref: ref}, decisions_over)
    {:ok, preview} = Commit.preview(ctx, decisions)

    Commit.commit(ctx, %{
      decisions: decisions,
      plan_token: plan.plan_token,
      proof: preview.proof,
      commit_digest: preview.commit_digest,
      expected_consent_revision: plan.expected_consent_revision
    })
  end

  # A walk through the profile tool, in the wire shape the sheet and the
  # command line send: plan, preview of `decisions`, commit.
  defp tool_walk!(ctx, ref, decisions) do
    {:ok, plan} = Profile.handle(ctx, %{"action" => "plan", "ref" => ref})

    {:ok, preview} =
      Profile.handle(ctx, %{"action" => "preview", "decisions" => decisions})

    Profile.handle(ctx, %{
      "action" => "commit",
      "decisions" => decisions,
      "plan_token" => plan.plan_token,
      "proof" => preview.proof,
      "commit_digest" => preview.commit_digest,
      "expected_consent_revision" => plan.expected_consent_revision
    })
  end

  describe "grant" do
    test "binds a credential to an unmoved owner consent as the next revision", %{ctx: ctx} do
      publish!(ctx, "flow-grant")
      entry = entry!(ctx)
      ref = "reagent:local.flow-grant"
      assert {:ok, %{profile_id: profile_id, revision: 1}} = walk!(ctx, ref)

      grant = %{
        profile_id: profile_id,
        bindings: [%{need: "@ingress", entry_id: entry.id}],
        expected_consent_revision: 1
      }

      assert {:ok, %{profile_id: ^profile_id, revision: 2}} = Commit.grant(ctx, grant)

      {:ok, head} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id)
      assert head.revision == 2
      assert Enum.any?(head.vault_refs, &(&1.vault_entry_id == entry.id))

      # The revision is the compare-and-set: the same grant again is stale.
      assert {:error, {:consent_conflict, %{cause: :stale_plan}}} = Commit.grant(ctx, grant)

      # A moved shape refuses the grant — a new version with a different ask.
      publish!(ctx, "flow-grant", "1.1.0", %{
        manifest:
          Jason.encode!(%{
            "name" => "flow-grant",
            "version" => "1.1.0",
            "type" => "reagent",
            "caps" => %{"egress" => %{"domains" => ["api.example"], "methods" => ["GET"]}}
          })
      })

      assert {:error, :shape_moved} = Commit.grant(ctx, %{grant | expected_consent_revision: 2})
    end

    test "a walk and a grant need the session alone: no confirmation is asked or opened",
         %{ctx: ctx} do
      {person, _user} = Sanctum.TestContext.person!(ctx)
      publish!(person, "flow-grant-session")
      entry = entry!(person)
      actor = Sanctum.Context.actor(person)
      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor, person.user_id)

      # The session itself, naming no confirmation.
      assert person.confirmation_id == nil

      assert {:ok, %{profile_id: profile_id, revision: 1}} =
               walk!(person, "reagent:local.flow-grant-session")

      assert {:ok, %{revision: 2}} =
               Commit.grant(person, %{
                 profile_id: profile_id,
                 bindings: [%{need: "@ingress", entry_id: entry.id}],
                 expected_consent_revision: 1
               })

      assert {:ok, []} = Arca.PendingConfirmations.list_open(actor, person.user_id)
    end

    test "only an active owner profile takes a grant", %{ctx: ctx} do
      publish!(ctx, "flow-grant-owner")
      entry = entry!(ctx)
      assert {:ok, %{profile_id: profile_id}} = walk!(ctx, "reagent:local.flow-grant-owner")

      :ok =
        Arca.ProfileStorage.revoke_by_person(Sanctum.Context.actor(ctx), profile_id)

      assert {:error, :profile_revoked} =
               Commit.grant(ctx, %{
                 profile_id: profile_id,
                 bindings: [%{need: "@ingress", entry_id: entry.id}],
                 expected_consent_revision: 1
               })
    end
  end

  describe "plan → preview → commit" do
    test "mints a loadable first revision with a bound vault entry", %{ctx: ctx} do
      publish!(ctx, "flow-happy")
      entry = entry!(ctx)

      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-happy"})
      assert plan.expected_consent_revision == 0
      assert plan.profile_id == nil
      assert Enum.any?(plan.candidates, &(&1.id == entry.id))
      assert [%{need: "@ingress"}] = plan.needs

      decisions = %{
        ref: "reagent:local.flow-happy",
        bindings: [
          %{
            need: "@ingress",
            entry_id: entry.id,
            fields: %{"url" => "url", "anon_key" => "anon_key"}
          }
        ]
      }

      {:ok, preview} = Commit.preview(ctx, decisions)

      assert [
               %{
                 "kind" => "credential",
                 "node" => "reagent:local.flow-happy",
                 "values" => %{
                   "name" => entry_name,
                   "edge" => "@ingress",
                   "fields" => %{"anon_key" => "anon_key", "url" => "url"}
                 }
               }
             ] = Enum.filter(preview.rows, &(&1["kind"] == "credential"))

      assert entry_name == entry.name

      {:ok, committed} =
        Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: 0
        })

      assert committed.revision == 1

      # The revision loads through the production source into an Authority
      # whose ingress edge carries the bound vault resource, projected.
      {:ok, [profile]} =
        Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "reagent:local.flow-happy")

      assert profile.status == :active

      {:ok, component} = Compendium.Registry.get_latest(ctx, "flow-happy", "local", "reagent")
      {:ok, live} = Compendium.Activation.resolve_verified(ctx, component)

      assert {:ok, %Authority{} = auth, _stamp} =
               Loader.load_root(ctx, profile, live: {:ok, live})

      assert auth.resources.vault.entry_id == entry.id
      assert auth.resources.vault.projection.fields == %{"anon_key" => "anon_key", "url" => "url"}

      # The binding is the athanor's own, keyed where it sits; a manifest
      # declaring no need is disclose-only, so nothing is attached.
      assert auth.resources.vault.scope == "athanor"
      assert auth.resources.vault.binding_key == "reagent:local.flow-happy|@ingress|default"
      assert auth.resources.vault.attach == nil

      {:ok, consent} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile.id)

      entry_id = entry.id
      digest = auth.resources.vault.binding_digest

      assert [
               %{
                 binding_key: "reagent:local.flow-happy|@ingress|default",
                 scope: "athanor",
                 vault_entry_id: ^entry_id,
                 binding_digest: ^digest,
                 via_label: nil,
                 share_id: nil,
                 lifetime_kind: "standing"
               }
             ] = consent.vault_refs
    end

    test "a second walk writes a delta revision and advances the head", %{ctx: ctx} do
      publish!(ctx, "flow-delta")

      assert {:ok, %{revision: 1}} = walk!(ctx, "reagent:local.flow-delta")

      assert {:ok, %{revision: 2, profile_id: profile_id}} =
               walk!(ctx, "reagent:local.flow-delta")

      {:ok, consent} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile_id)
      assert consent.revision == 2
    end

    test "granted_via records the interactive class", %{ctx: ctx} do
      publish!(ctx, "flow-via")
      {:ok, %{profile_id: profile_id}} = walk!(ctx, "reagent:local.flow-via")

      {:ok, head, _refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile_id)
      assert head.granted_via == "interactive"
      assert head.granted_by == ctx.user_id
    end
  end

  describe "labels" do
    test "an id-shaped label is refused on the sheet by every verb, with the insert's shape",
         %{ctx: ctx} do
      publish!(ctx, "flow-label")
      ref = "reagent:local.flow-label"
      sneaky = %{ref: ref, label: "prof_sneaky"}

      assert {:error, {:invalid_label, "prof_sneaky"}} = Plan.plan(ctx, sneaky)
      assert {:error, {:invalid_label, "prof_sneaky"}} = Commit.preview(ctx, sneaky)

      # A commit that was planned and previewed honestly, then handed the
      # bad label at the last step: refused on the label before any token
      # is consumed.
      {:ok, plan} = Plan.plan(ctx, %{ref: ref})
      {:ok, preview} = Commit.preview(ctx, %{ref: ref})

      assert {:error, {:invalid_label, "prof_sneaky"}} =
               Commit.commit(ctx, %{
                 decisions: sneaky,
                 plan_token: plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: plan.expected_consent_revision
               })

      assert {:ok, []} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)
    end
  end

  describe "conflicts" do
    test "a plan staged against a superseded revision is stale", %{ctx: ctx} do
      publish!(ctx, "flow-stale")

      {:ok, stale_plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-stale"})

      # Someone else finishes a walk first.
      {:ok, _} = walk!(ctx, "reagent:local.flow-stale")

      decisions = %{ref: "reagent:local.flow-stale"}
      {:ok, preview} = Commit.preview(ctx, decisions)

      assert {:error, {:consent_conflict, %{cause: :stale_plan, actual_revision: 1}}} =
               Commit.commit(ctx, %{
                 decisions: decisions,
                 plan_token: stale_plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: stale_plan.expected_consent_revision
               })
    end

    test "a rebind between preview and commit changes the digest and refuses", %{ctx: ctx} do
      publish!(ctx, "flow-rebind")
      entry = entry!(ctx)

      decisions = %{
        ref: "reagent:local.flow-rebind",
        bindings: [%{need: "@ingress", entry_id: entry.id}]
      }

      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-rebind"})
      {:ok, preview} = Commit.preview(ctx, decisions)

      {:ok, _} =
        Sanctum.TestContext.confirming(
          ctx,
          &Vault.rebind(&1, %{id: entry.id, field_names: ["anon_key", "region", "url"]})
        )

      assert {:error, {:consent_conflict, %{cause: :digest_changed}}} =
               Commit.commit(ctx, %{
                 decisions: decisions,
                 plan_token: plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: 0
               })
    end

    test "a shape move between plan and commit burns the plan token as digest_changed",
         %{ctx: ctx} do
      publish!(ctx, "flow-shape")
      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-shape"})

      # A new release widens its ask — the live shape moves.
      publish!(ctx, "flow-shape", "1.0.1", %{
        manifest: Jason.encode!(%{"caps" => %{"tools" => ["component.search"]}})
      })

      decisions = %{ref: "reagent:local.flow-shape"}
      {:ok, preview} = Commit.preview(ctx, decisions)

      assert {:error, {:consent_conflict, %{cause: :digest_changed}}} =
               Commit.commit(ctx, %{
                 decisions: decisions,
                 plan_token: plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: 0
               })
    end

    test "a committed walk cannot be replayed — the tokens are burned", %{ctx: ctx} do
      publish!(ctx, "flow-replay")

      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-replay"})
      decisions = %{ref: "reagent:local.flow-replay"}
      {:ok, preview} = Commit.preview(ctx, decisions)

      params = %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: 0
      }

      assert {:ok, _} = Commit.commit(ctx, params)

      # Replay: the revision moved AND the tokens are gone; the revision
      # check fires first and reports the conflict honestly.
      assert {:error, {:consent_conflict, %{cause: :stale_plan}}} = Commit.commit(ctx, params)
    end
  end

  describe "authorization" do
    test "an api_key without a capability cannot commit", %{ctx: ctx} do
      publish!(ctx, "flow-key")
      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-key"})
      decisions = %{ref: "reagent:local.flow-key"}
      {:ok, preview} = Commit.preview(ctx, decisions)

      key_ctx = %{ctx | auth_method: :api_key}

      assert {:error, :no_capability} =
               Commit.commit(key_ctx, %{
                 decisions: decisions,
                 plan_token: plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: 0
               })
    end

    test "a guest-planed context is refused at staging", %{ctx: ctx} do
      guest = Sanctum.Context.enter_guest(ctx)

      assert {:error, :guest_plane} = Plan.plan(guest, %{ref: "reagent:local.anything"})
    end
  end

  describe "re-consent" do
    test "a fresh revision reactivates a needs_consent profile", %{ctx: ctx} do
      publish!(ctx, "flow-reauth")
      entry = entry!(ctx)

      {:ok, %{profile_id: profile_id}} =
        walk!(ctx, "reagent:local.flow-reauth", %{
          bindings: [%{need: "@ingress", entry_id: entry.id}]
        })

      # Rebinding the entry blocks the profile.
      {:ok, %{affected: [^profile_id]}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Vault.rebind(&1, %{id: entry.id, field_names: ["anon_key", "region", "url"]})
        )

      {:ok, blocked} = Arca.ProfileStorage.get(Sanctum.Context.actor(ctx), profile_id)
      assert blocked.status == "needs_consent"

      # Re-consenting with the rebound entry unblocks it.
      assert {:ok, %{revision: 2}} =
               walk!(ctx, "reagent:local.flow-reauth", %{
                 bindings: [%{need: "@ingress", entry_id: entry.id}]
               })

      {:ok, unblocked} = Arca.ProfileStorage.get(Sanctum.Context.actor(ctx), profile_id)
      assert unblocked.status == "active"
    end
  end

  describe "tool-server grants" do
    test "a consent can grant an external server; the digest is resolved live", %{ctx: ctx} do
      publish!(ctx, "flow-mcp")

      {:ok, server} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "flowsrv",
          url: "https://127.0.0.1:9/mcp",
          config_json: Jason.encode!(%{"headers" => %{}, "timeout_ms" => 1_000})
        })

      {:ok, expected_digest} = Sanctum.ToolServerDigest.from_server(server)

      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-mcp"})
      assert Enum.any?(plan.tool_server_candidates, &(&1.name == "flowsrv"))

      decisions = %{
        ref: "reagent:local.flow-mcp",
        tool_servers: [%{server_name: "flowsrv", tool_patterns: ["issues.*"]}]
      }

      {:ok, preview} = Commit.preview(ctx, decisions)

      {:ok, %{profile_id: profile_id}} =
        Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: 0
        })

      {:ok, head, _refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile_id)
      blob = Jason.decode!(head.resolved_policy)

      [grant] =
        get_in(blob, ["nodes", "reagent:local.flow-mcp", "edges", "@ingress", "tool_servers"])

      assert grant["server_digest"] == expected_digest
      assert grant["server_name"] == "flowsrv"
      assert grant["tool_patterns"] == ["issues.*"]
    end

    test "the digest, the grant and the preview derive from one row and agree, and none " <>
           "carries a literal's value",
         %{ctx: ctx} do
      publish!(ctx, "flow-mcp-record")
      ref = "reagent:local.flow-mcp-record"
      literal = "tenant-literal-#{System.unique_integer([:positive])}"

      {:ok, server} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "recordsrv",
          url: "https://127.0.0.1:9/mcp",
          config_json:
            Jason.encode!(%{
              "headers" => %{"authorization" => "Bearer vault:flow-token", "x-tenant" => literal},
              "timeout_ms" => 1_000
            })
        })

      {:ok, digest} = Sanctum.ToolServerDigest.from_server(server)
      {:ok, record} = Sanctum.ToolServerDigest.recorded(server)

      assert record == %{
               "address" => "https://127.0.0.1:9/mcp",
               "headers" => [
                 %{"name" => "authorization", "entry" => "flow-token", "scheme" => "Bearer"},
                 %{"name" => "x-tenant", "literal" => true}
               ]
             }

      {:ok, plan} = Plan.plan(ctx, %{ref: ref})
      decisions = %{ref: ref, tool_servers: [%{server_name: "recordsrv"}]}
      {:ok, preview} = Commit.preview(ctx, decisions)

      assert [%{"values" => %{"name" => "recordsrv", "digest" => ^digest, "record" => ^record}}] =
               Enum.filter(preview.rows, &(&1["kind"] == "tool_servers"))

      {:ok, %{profile_id: profile_id}} =
        Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: 0
        })

      {:ok, head, _refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile_id)

      assert [%{"server_digest" => ^digest, "server_name" => "recordsrv", "record" => ^record}] =
               head.resolved_policy
               |> Jason.decode!()
               |> get_in(["nodes", ref, "edges", "@ingress", "tool_servers"])

      # A re-grant's plan holds the head's record for the card to compare.
      {:ok, again} = Plan.plan(ctx, %{ref: ref})

      assert again.head_tool_servers == [%{name: "recordsrv", digest: digest, record: record}]

      # The literal's value is in neither the whole grant nor the whole preview.
      refute head.resolved_policy =~ literal
      refute Jason.encode!(preview) =~ literal
      refute inspect(again) =~ literal
    end

    test "a re-grant as the sheet sends it renews the head whole: its invoke mode and its " <>
           "tool servers are kept, never reset to the defaults, but a server the athanor " <>
           "no longer holds",
         %{ctx: ctx} do
      publish!(ctx, "flow-mcp-regrant")
      ref = "reagent:local.flow-mcp-regrant"
      actor = Sanctum.Context.actor(ctx)

      for name <- ["regrantsrv", "gonesrv"] do
        {:ok, _server} =
          Arca.McpServerStorage.insert(actor, %{
            cap: 0,
            name: name,
            url: "https://127.0.0.1:9/mcp",
            config_json: Jason.encode!(%{"headers" => %{}, "timeout_ms" => 1_000})
          })
      end

      # The first grant, as the command line commits it: edge_only, with two
      # tool servers and their patterns, none of which the sheet offers.
      first = %{
        "ref" => ref,
        "invoke_mode" => "edge_only",
        "tool_servers" => [
          %{"server_name" => "regrantsrv", "tool_patterns" => ["issues.*"]},
          %{"server_name" => "gonesrv", "tool_patterns" => ["pulls.*"]}
        ]
      }

      assert {:ok, %{profile_id: profile_id, revision: 1}} = tool_walk!(ctx, ref, first)
      {:ok, before, []} = Arca.ConsentStorage.get_head(actor, profile_id)
      assert before.invoke_mode == "edge_only"

      # One of its servers leaves the athanor, which blocks the profile to
      # be granted again.
      assert {:ok, _deleted} = Arca.McpServerStorage.delete(actor, "gonesrv")

      # Grant again, as the sheet opens it (`PrismWeb.SystemLayer.grant_prompt/4`):
      # the plan's choices, its head's narrowing and its head's decisions.
      {:ok, plan} = Plan.plan(ctx, %{ref: ref})

      assert plan.head_decisions == %{
               "invoke_mode" => "edge_only",
               "tool_servers" => [
                 %{"server_name" => "regrantsrv", "tool_patterns" => ["issues.*"]}
               ]
             }

      assert plan.head_tool_servers_gone == ["gonesrv"]

      choices = Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now())

      again =
        Prism.ConsentChoices.decisions(
          ref,
          nil,
          plan.head_narrowing,
          choices,
          plan.head_decisions
        )

      {:ok, shown} = Profile.handle(ctx, %{"action" => "preview", "decisions" => again})

      assert {:ok, %{profile_id: ^profile_id, revision: 2}} =
               Profile.handle(ctx, %{
                 "action" => "commit",
                 "decisions" => again,
                 "plan_token" => plan.plan_token,
                 "proof" => shown.proof,
                 "commit_digest" => shown.commit_digest,
                 "expected_consent_revision" => 1
               })

      {:ok, renewed, []} = Arca.ConsentStorage.get_head(actor, profile_id)

      # The renewed revision is the one it renews, one revision on, every
      # column but its own id and time, and the policy, its digest and the
      # commit's digest, which differ by the gone server alone.
      own = [:id, :revision, :granted_at]
      policy = [:resolved_policy, :blob_digest, :commit_digest]
      assert renewed.revision == before.revision + 1
      assert Map.drop(renewed, own ++ policy) == Map.drop(before, own ++ policy)

      without_gone =
        before.resolved_policy
        |> Jason.decode!()
        |> update_in(
          ["nodes", ref, "edges", "@ingress", "tool_servers"],
          &Enum.reject(&1, fn server -> server["server_name"] == "gonesrv" end)
        )

      assert Jason.decode!(renewed.resolved_policy) == without_gone
      assert renewed.blob_digest == Prima.Digest.sha256(renewed.resolved_policy)
      assert renewed.commit_digest == shown.commit_digest
      assert renewed.commit_digest != before.commit_digest
    end

    @tag :capture_log
    test "a head's tool server whose read fails refuses the plan, never reads as gone",
         %{ctx: ctx} do
      publish!(ctx, "flow-mcp-unread")
      ref = "reagent:local.flow-mcp-unread"

      {:ok, _server} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "unreadsrv",
          url: "https://127.0.0.1:9/mcp",
          config_json: Jason.encode!(%{"headers" => %{}, "timeout_ms" => 1_000})
        })

      held = %{
        "ref" => ref,
        "tool_servers" => [%{"server_name" => "unreadsrv", "tool_patterns" => ["issues.*"]}]
      }

      assert {:ok, %{revision: 1}} = tool_walk!(ctx, ref, held)

      # The servers' store, gone from under the plan and back.
      Arca.Repo.query!("ALTER TABLE mcp_servers RENAME TO mcp_servers_unavailable")
      answer = Plan.plan(ctx, %{ref: ref})
      Arca.Repo.query!("ALTER TABLE mcp_servers_unavailable RENAME TO mcp_servers")

      assert answer == {:error, {:unavailable, "Tool servers"}}
    end

    test "an unknown server cannot be granted", %{ctx: ctx} do
      publish!(ctx, "flow-mcp-ghost")

      assert {:error, {:tool_server_not_found, "ghost"}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-mcp-ghost",
                 tool_servers: [%{server_name: "ghost"}]
               })
    end
  end

  describe "publish" do
    defp publish_walk!(ctx, staged) do
      {:ok, preview} = Commit.preview(ctx, staged.decisions)

      Commit.commit(ctx, %{
        decisions: staged.decisions,
        plan_token: staged.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: staged.expected_consent_revision
      })
    end

    test "publishes an attenuated public twin: pinned, edge_only, zero limits, read-only storage",
         %{ctx: ctx} do
      publish!(ctx, "flow-pub")
      entry = entry!(ctx)

      {:ok, %{profile_id: owner_id}} =
        walk!(ctx, "reagent:local.flow-pub", %{
          bindings: [%{need: "@ingress", entry_id: entry.id}]
        })

      {:ok, staged} =
        Commit.stage_publish(ctx, %{profile_id: owner_id, need_ids: ["@ingress"]})

      assert staged.decisions.kind == :public
      assert {:ok, %{profile_id: public_id, revision: 1}} = publish_walk!(ctx, staged)
      refute public_id == owner_id

      {:ok, head, refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), public_id)
      assert head.scope == "pinned"
      assert head.pinned_version == "1.0.0"
      assert head.invoke_mode == "edge_only"
      # The kept credential rides along, digest-verified live.
      assert [%{vault_entry_id: ref_entry}] = refs
      assert ref_entry == entry.id

      blob = Jason.decode!(head.resolved_policy)
      source = blob["nodes"]["reagent:local.flow-pub"]
      assert source["limits"]["timeout"] == "30s"
      assert source["limits"]["max_concurrent_tasks"] == 1
      assert source["limits"]["max_memory_bytes"] == 67_108_864

      ingress = source["edges"]["@ingress"]
      actions = ingress["storage"]["actions"]
      assert Enum.all?(actions, &(&1 in ["read", "list", "exists"]))
      assert ingress["vault"]["entry_id"] == entry.id

      {:ok, profiles} =
        Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "reagent:local.flow-pub")

      public = Enum.find(profiles, &(&1.kind == :public))
      assert public.id == public_id
    end

    test "a widened decision cannot ride an approved digest", %{ctx: ctx} do
      # Storage caps are the point: `durable_storage` decides whether the
      # published edge keeps them whole or is filtered to read-only, so a
      # manifest that asks for none would make the flag a no-op and the
      # test vacuous.
      publish!(ctx, "flow-pub-widen", "1.0.0", %{
        manifest:
          Jason.encode!(%{
            "name" => "flow-pub-widen",
            "version" => "1.0.0",
            "type" => "reagent",
            "caps" => %{
              "storage" => %{"paths" => ["data/"], "actions" => ["read", "write", "delete"]}
            }
          })
      })

      {:ok, %{profile_id: owner_id}} = walk!(ctx, "reagent:local.flow-pub-widen", %{})

      # Approve a read-only publish. `durable_storage: false` is what makes
      # `publish_edge/4` filter every edge's storage actions down to
      # read/list/exists.
      {:ok, staged} =
        Commit.stage_publish(ctx, %{profile_id: owner_id, need_ids: [], durable_storage: false})

      {:ok, preview} = Commit.preview(ctx, staged.decisions)

      # Reuse the plan token, proof and digest with durable_storage flipped; commit must reject it.
      widened = Map.put(staged.decisions, :durable_storage, true)

      # `check_presented_digest/2` is the gate: the recomputed digest no
      # longer matches what the operator approved, because the blob it now
      # covers is a different blob.
      assert {:error, {:consent_conflict, %{cause: :digest_changed}}} =
               Commit.commit(ctx, %{
                 decisions: widened,
                 plan_token: staged.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: staged.expected_consent_revision
               })

      # And the honest walk still works, so the refusal is about the
      # widening rather than the publish path being broken. It needs a
      # fresh stage: `consume_plan_token/3` runs before the digest check
      # and takes the token either way — single-use is take-before-compare,
      # so a refused commit still spends it.
      {:ok, restaged} =
        Commit.stage_publish(ctx, %{profile_id: owner_id, need_ids: [], durable_storage: false})

      assert {:ok, %{revision: 1}} = publish_walk!(ctx, restaged)

      # The approved read-only grant is what actually landed.
      {:ok, profiles} =
        Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "reagent:local.flow-pub-widen")

      public = Enum.find(profiles, &(&1.kind == :public))
      {:ok, head, _refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), public.id)

      actions =
        Jason.decode!(head.resolved_policy)["nodes"]["reagent:local.flow-pub-widen"]["edges"][
          "@ingress"
        ]["storage"]["actions"]

      # An intersection with the read-only set, not a replacement: the
      # manifest asked for read/write/delete, so `read` is all that
      # survives — it never asked for `list` or `exists`.
      assert actions == ["read"]
      refute "write" in actions
      refute "delete" in actions
    end

    test "the stored policy is verifiable against its own digest", %{ctx: ctx} do
      publish!(ctx, "flow-pub-digest")

      {:ok, %{profile_id: owner_id}} =
        walk!(ctx, "reagent:local.flow-pub-digest", %{})

      {:ok, head, _refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), owner_id)

      assert head.blob_digest == Prima.Digest.sha256(head.resolved_policy),
             "a consent row must carry the hash of the policy it stores"
    end

    test "publishing without need_ids exposes no credentials", %{ctx: ctx} do
      publish!(ctx, "flow-pub-bare")
      entry = entry!(ctx)

      {:ok, %{profile_id: owner_id}} =
        walk!(ctx, "reagent:local.flow-pub-bare", %{
          bindings: [%{need: "@ingress", entry_id: entry.id}]
        })

      {:ok, staged} = Commit.stage_publish(ctx, %{profile_id: owner_id})
      {:ok, %{profile_id: public_id}} = publish_walk!(ctx, staged)

      {:ok, head, refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), public_id)
      assert refs == []

      blob = Jason.decode!(head.resolved_policy)
      refute get_in(blob, ["nodes", "reagent:local.flow-pub-bare", "edges", "@ingress", "vault"])
    end

    test "publish requires a living owner profile", %{ctx: ctx} do
      assert {:error, :not_found} = Commit.stage_publish(ctx, %{profile_id: "prof_missing"})
    end
  end

  describe "decision validation" do
    test "rejects an undeclared need", %{ctx: ctx} do
      publish!(ctx, "flow-need")
      entry = entry!(ctx)

      assert {:error, {:unknown_need, "dest"}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-need",
                 bindings: [%{need: "dest", entry_id: entry.id}]
               })
    end

    test "a revoked entry cannot be bound", %{ctx: ctx} do
      publish!(ctx, "flow-revoked")
      entry = entry!(ctx)
      {:ok, _} = Vault.revoke(ctx, entry.id)

      assert {:error, {:entry_unavailable, _, "revoked"}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-revoked",
                 bindings: [%{need: "@ingress", entry_id: entry.id}]
               })
    end
  end

  @needs_manifest %{
    "needs" => %{
      "api_key" => %{
        "type" => "api_key:anthropic.com",
        "hosts" => ["api.anthropic.com"],
        "reason" => "to call the API with your key",
        "fields" => ["ANTHROPIC_API_KEY"]
      }
    },
    "caps" => %{"egress" => %{"domains" => ["api.anthropic.com"]}}
  }

  # Include private egress and scheme constraints in the displayed consent.
  @private_egress_manifest %{
    "caps" => %{
      "egress" => %{
        "domains" => ["internal.corp"],
        "methods" => ["GET"],
        "schemes" => ["http"],
        "private_ips" => ["10.0.0.0/8"]
      }
    }
  }

  defp publish_private_egress!(ctx, name) do
    publish!(ctx, name, "1.0.0", %{
      manifest:
        Jason.encode!(
          Map.merge(
            %{"name" => name, "version" => "1.0.0", "type" => "reagent"},
            @private_egress_manifest
          )
        )
    })
  end

  defp publish_needs!(ctx, name) do
    publish!(ctx, name, "1.0.0", %{
      manifest:
        Jason.encode!(
          Map.merge(%{"name" => name, "version" => "1.0.0", "type" => "reagent"}, @needs_manifest)
        )
    })
  end

  defp ship!(ctx, name, manifest \\ %{}) do
    {:ok, row} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "reagent", "local", name, "1.0.0",
        manifest:
          Map.merge(
            %{"name" => name, "type" => "reagent", "version" => "1.0.0", "publisher" => "local"},
            manifest
          ),
        wasm: @wasm
      )

    row
  end

  describe "declared needs" do
    test "the plan shows the declared need's reason, never key names", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-plan")

      {:ok, plan} = Plan.plan(ctx, %{ref: "reagent:local.flow-needs-plan"})

      assert [need] = plan.needs
      assert need.need == "api_key"
      assert need.reason =~ "to call the API"
      assert need.required
      # The declared ask sources the caps section.
      assert plan.caps["egress"]["domains"] == ["api.anthropic.com"]
      # No api_key entry exists yet — the plan says so up front.
      assert Enum.any?(plan.warnings, &(&1 =~ "api_key"))
    end

    # Exercise projection defaults through the MCP tool. Omitted fields
    # must retain the manifest’s subset, and the consent sheet must show
    # every granted resource and node limit.
    test "the rows disclose private egress, schemes and the node's limits",
         %{ctx: ctx} do
      publish_private_egress!(ctx, "flow-private-egress")
      ref = "reagent:local.flow-private-egress"

      {:ok, preview} = Commit.preview(ctx, %{ref: ref})
      rows = Enum.group_by(preview.rows, &{&1["kind"], &1["node"]}, & &1["values"])

      assert [egress] = rows[{"egress", ref}]
      assert "internal.corp" in egress["domains"]
      assert "10.0.0.0/8" in egress["private_ips"]
      assert "http" in egress["schemes"]

      assert [limits] = rows[{"limits", ref}]

      assert Map.keys(limits) |> Enum.sort() ==
               Prima.Limits.fields() |> Enum.map(&Atom.to_string/1) |> Enum.sort()
    end

    test "an MCP binding that omits fields still gets the manifest's subset",
         %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-wire")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-wire", "OTHER" => "x"}})
      ref = "reagent:local.flow-needs-wire"

      decisions = %{"bindings" => [%{"need" => "api_key", "entry_id" => entry.id}], "ref" => ref}

      {:ok, plan} = Profile.handle(ctx, %{"action" => "plan", "ref" => ref})
      {:ok, preview} = Profile.handle(ctx, %{"action" => "preview", "decisions" => decisions})

      {:ok, _} =
        Profile.handle(ctx, %{
          "action" => "commit",
          "decisions" => decisions,
          "plan_token" => plan.plan_token,
          "proof" => preview.proof,
          "commit_digest" => preview.commit_digest,
          "expected_consent_revision" => plan.expected_consent_revision
        })

      {:ok, [profile]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)

      {:ok, component} =
        Compendium.Registry.get_latest(ctx, "flow-needs-wire", "local", "reagent")

      {:ok, live} = Compendium.Activation.resolve_verified(ctx, component)
      {:ok, auth, _} = Loader.load_root(ctx, profile, live: {:ok, live})

      # The manifest's declared subset, NOT every field of the entry.
      assert auth.resources.vault.projection.fields == %{
               "ANTHROPIC_API_KEY" => "ANTHROPIC_API_KEY"
             }
    end

    test "binding the declared need mints a loadable revision with the projection",
         %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-bind")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-1"}})

      assert {:ok, %{revision: 1}} =
               walk!(ctx, "reagent:local.flow-needs-bind", %{
                 bindings: [%{need: "api_key", entry_id: entry.id}]
               })

      {:ok, [profile]} =
        Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "reagent:local.flow-needs-bind")

      {:ok, component} =
        Compendium.Registry.get_latest(ctx, "flow-needs-bind", "local", "reagent")

      {:ok, live} = Compendium.Activation.resolve_verified(ctx, component)

      assert {:ok, auth, _stamp} =
               Loader.load_root(ctx, profile, live: {:ok, live})

      assert auth.resources.vault.entry_id == entry.id
      # The projection defaulted to the need's declared fields.
      assert auth.resources.vault.projection.fields == %{
               "ANTHROPIC_API_KEY" => "ANTHROPIC_API_KEY"
             }

      assert auth.resources.egress.domains == ["api.anthropic.com"]
    end

    test "an explicit empty projection is refused, never read as every field", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-empty")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-1"}})
      ref = "reagent:local.flow-needs-empty"

      # An empty field map names none of the need's fields.
      assert {:error, {:invalid_field_map, "api_key"}} =
               Commit.preview(ctx, %{
                 ref: ref,
                 bindings: [%{need: "api_key", entry_id: entry.id, fields: %{}}]
               })

      assert {:error, {:invalid_argument, message}} =
               Commit.preview(ctx, %{
                 ref: ref,
                 bindings: [%{need: "api_key", entry_id: entry.id, scopes: []}]
               })

      assert message =~ "api_key"
    end

    test "a key need grants no scopes, so its edge never dispenses a token", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-scopes")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-1"}})

      assert {:error, {:invalid_argument, message}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-needs-scopes",
                 bindings: [%{need: "api_key", entry_id: entry.id, scopes: ["s"]}]
               })

      assert message =~ "api_key"
    end

    test "an ingress binding on a manifest without needs names the entry's fields",
         %{ctx: ctx} do
      publish!(ctx, "flow-ingress-named")
      entry = entry!(ctx)
      ref = "reagent:local.flow-ingress-named"

      assert {:ok, %{revision: 1}} =
               walk!(ctx, ref, %{bindings: [%{need: "@ingress", entry_id: entry.id}]})

      {:ok, [profile]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)

      {:ok, component} =
        Compendium.Registry.get_latest(ctx, "flow-ingress-named", "local", "reagent")

      {:ok, live} = Compendium.Activation.resolve_verified(ctx, component)
      {:ok, auth, _} = Loader.load_root(ctx, profile, live: {:ok, live})

      # The edge references its entry under a named projection, and the
      # attach's read answers exactly those fields.
      assert auth.resources.vault.projection.fields == %{"anon_key" => "anon_key", "url" => "url"}

      use = %{
        root_execution_id: "exec_flow",
        profile_id: auth.profile_id,
        consent_id: auth.consent_id
      }

      assert {:ok, %{"url" => "https://db.example", "anon_key" => "anon"}} =
               Sanctum.VaultReader.fetch(ctx, auth.resources.vault, use)
    end

    test "the preview names the fields the edge projects", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-sheet")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-1", "OTHER" => "x"}})

      {:ok, preview} =
        Commit.preview(ctx, %{
          ref: "reagent:local.flow-needs-sheet",
          bindings: [%{need: "api_key", entry_id: entry.id}]
        })

      # The row names exactly the fields the edge projects, never the
      # entry's other fields.
      entry_name = entry.name

      assert [
               %{
                 "node" => "reagent:local.flow-needs-sheet",
                 "values" => %{
                   "name" => ^entry_name,
                   "edge" => "@ingress",
                   "fields" => %{"ANTHROPIC_API_KEY" => "ANTHROPIC_API_KEY"},
                   "scopes" => []
                 }
               }
             ] = Enum.filter(preview.rows, &(&1["kind"] == "credential"))
    end

    test "the implicit slot retires when needs are declared", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-implicit")
      entry = entry!(ctx)

      assert {:error, {:unknown_need, "@ingress"}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-needs-implicit",
                 bindings: [%{need: "@ingress", entry_id: entry.id}]
               })

      assert {:error, {:unknown_need, "dest"}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-needs-implicit",
                 bindings: [%{need: "dest", entry_id: entry.id}]
               })
    end

    test "a second binding has nowhere to ride and is refused", %{ctx: ctx} do
      publish_needs!(ctx, "flow-needs-two")
      a = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-a"}})
      b = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-b"}})

      # Two defaults of one need: the second names no account to ride as.
      assert {:error, {:invalid_argument, why}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-needs-two",
                 bindings: [
                   %{need: "api_key", entry_id: a.id},
                   %{need: "api_key", entry_id: b.id}
                 ]
               })

      assert why =~ "Two bindings for api_key name no account"

      # Bindings of two needs have one edge to ride: refused in words that
      # name both needs and say to bind one, never an unclassified reason
      # the person reads as an outcome that could not be confirmed.
      publish!(ctx, "flow-needs-pair", "1.0.0", %{
        manifest:
          Jason.encode!(%{
            "name" => "flow-needs-pair",
            "version" => "1.0.0",
            "type" => "reagent",
            "needs" => %{
              "api_key" => @needs_manifest["needs"]["api_key"],
              "other_key" => @needs_manifest["needs"]["api_key"]
            },
            "caps" => @needs_manifest["caps"]
          })
      })

      sentence =
        "reagent:local.flow-needs-pair's own calls carry one need's credentials: " <>
          "bind api_key or other_key, not both"

      assert {:error, {:invalid_argument, ^sentence} = reason} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-needs-pair",
                 bindings: [
                   %{need: "other_key", entry_id: b.id},
                   %{need: "api_key", entry_id: a.id}
                 ]
               })

      assert PrismWeb.Ops.error_message(reason) == sentence
    end

    test "a second implicit binding is refused too, with no needs block", %{ctx: ctx} do
      # The refusal was guarded `when declared != nil`, which exempted the
      # one case its own comment describes: a manifest with no needs block,
      # whose bindings are all the implicit "@ingress" slot. Both entered the
      # approved digest and `build_blob/2` rode only the first — a consent
      # that says it approved a credential it did not.
      publish!(ctx, "flow-implicit-two")
      a = entry!(ctx)
      b = entry!(ctx)

      assert {:error, {:invalid_argument, why}} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-implicit-two",
                 bindings: [
                   %{need: "@ingress", entry_id: a.id},
                   %{need: "@ingress", entry_id: b.id}
                 ]
               })

      assert why =~ "Two bindings for @ingress name no account"

      # One still binds.
      assert {:ok, preview} =
               Commit.preview(ctx, %{
                 ref: "reagent:local.flow-implicit-two",
                 bindings: [%{need: "@ingress", entry_id: a.id}]
               })

      assert is_binary(preview.commit_digest)
    end

    test "setup readiness joins the declared needs", %{ctx: ctx} do
      Cyfr.Test.SeedBundle.isolate!()
      ship!(ctx, "flow-needs-ready", @needs_manifest)
      {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

      # Bootstrapped with nothing bound: the required need is unmet.
      {:ok, plan} = Compendium.Component.setup_plan(ctx, "reagent:local.flow-needs-ready")
      refute plan.ready
      assert Enum.any?(plan.consent.needs, &(&1[:need] == "api_key" and not &1.satisfied))

      # Binding through the walk (a delta revision) makes it ready.
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-2"}})

      assert {:ok, _} =
               walk!(ctx, "reagent:local.flow-needs-ready", %{
                 bindings: [%{need: "api_key", entry_id: entry.id}]
               })

      {:ok, plan} = Compendium.Component.setup_plan(ctx, "reagent:local.flow-needs-ready")
      assert plan.ready
    end
  end

  describe "the digest covers which profile the grant lands on" do
    # Proofs must distinguish profile labels even when their policy blobs are identical.
    test "a proof minted for one label does not commit under another", %{ctx: ctx} do
      publish!(ctx, "flow-labelled")
      ref = "reagent:local.flow-labelled"

      prod = %{ref: ref, label: "prod"}
      {:ok, plan} = Plan.plan(ctx, %{ref: ref, label: "prod"})
      {:ok, preview} = Commit.preview(ctx, prod)

      # Same everything, different label. The blob is byte-identical.
      staging = %{ref: ref, label: "staging"}

      assert {:error, {:consent_conflict, %{cause: :digest_changed}}} =
               Commit.commit(ctx, %{
                 decisions: staging,
                 plan_token: plan.plan_token,
                 proof: preview.proof,
                 commit_digest: preview.commit_digest,
                 expected_consent_revision: plan.expected_consent_revision
               })

      # And the honest walk still works.
      assert {:ok, %{revision: 1}} = walk!(ctx, ref, %{label: "prod"})
    end

    test "the label is part of the digest, so the two differ", %{ctx: ctx} do
      publish!(ctx, "flow-label-digest")
      ref = "reagent:local.flow-label-digest"

      {:ok, prod} = Commit.preview(ctx, %{ref: ref, label: "prod"})
      {:ok, staging} = Commit.preview(ctx, %{ref: ref, label: "staging"})

      refute prod.commit_digest == staging.commit_digest
    end
  end

  describe "every minted revision carries a blob digest" do
    # Verify blob digests on both commit and bootstrap writes.
    test "an operator walk and a machine mint both store one", %{ctx: ctx} do
      publish!(ctx, "flow-walked")
      {:ok, _} = walk!(ctx, "reagent:local.flow-walked")

      Cyfr.Test.SeedBundle.isolate!()
      ship!(ctx, "flow-machine")
      {:ok, %{minted: minted}} = Sanctum.Consent.Bootstrap.run(ctx)
      assert "reagent:local.flow-machine" in minted

      for ref <- ["reagent:local.flow-walked", "reagent:local.flow-machine"] do
        {:ok, [profile]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)
        {:ok, consent} = Arca.ConsentStorage.head_consent(Sanctum.Context.actor(ctx), profile.id)

        assert is_binary(consent.blob_digest) and consent.blob_digest != "",
               "#{ref} was minted without a blob digest"

        assert consent.blob_digest == Prima.Digest.sha256(consent.resolved_policy),
               "#{ref}'s stored digest does not describe its stored policy"
      end
    end
  end

  describe "a head stored before the field map" do
    # A revision whose bound entry's projection is the list a release
    # before the field map wrote. Its bytes keep their blob digest, so the
    # refusal is the blob grammar's, and nothing converts the list.
    test "a head stored with a list projection is refused as damaged at a run and at a plan",
         %{ctx: ctx} do
      publish_needs!(ctx, "flow-list-projection")
      entry = entry!(ctx, %{fields: %{"ANTHROPIC_API_KEY" => "sk-listed"}})
      ref = "reagent:local.flow-list-projection"

      {:ok, %{profile_id: profile_id}} =
        walk!(ctx, ref, %{bindings: [%{need: "api_key", entry_id: entry.id}]})

      assert {:ok, %{profile_id: ^profile_id}} = Opus.authority_for(ctx, :default, ref)
      {:ok, head} = Sanctum.Consent.head_consent(ctx, profile_id)
      path = ["nodes", ref, "edges", "@ingress", "vault", "projection"]
      blob = Jason.decode!(head.resolved_policy)

      assert get_in(blob, path) == %{
               "fields" => %{"ANTHROPIC_API_KEY" => "ANTHROPIC_API_KEY"},
               "scopes" => []
             }

      {:ok, listed} =
        blob
        |> put_in(path, %{"fields" => ["ANTHROPIC_API_KEY"], "scopes" => []})
        |> Prima.JCS.encode()

      :ok =
        Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, profile_id,
          resolved_policy: listed,
          blob_digest: Prima.Digest.sha256(listed)
        )

      {:ok, stored} = Sanctum.Consent.head_consent(ctx, profile_id)
      assert stored.blob_digest == Prima.Digest.sha256(stored.resolved_policy)

      assert Loader.head_blob(stored) ==
               {:error,
                {:invalid_blob,
                 {:invalid_resource, ref, "@ingress", :vault, "fields must be an object"}}}

      assert {:error, {:head_corrupt, ^profile_id} = reason} =
               Opus.authority_for(ctx, :default, ref)

      damaged =
        "This consent is damaged and cannot be used — " <>
          "revoke profile #{profile_id} and grant it again."

      assert %Prima.Refusal{class: :corrupt, message: ^damaged} =
               Sanctum.Refusals.classify(reason)

      assert Plan.plan(ctx, %{ref: ref}) == {:error, {:corrupt, {:profile, profile_id}}}

      # Nothing was rewritten on the way: the stored bytes are the list.
      {:ok, after_reads} = Sanctum.Consent.head_consent(ctx, profile_id)
      assert after_reads.resolved_policy == listed
    end
  end
end
