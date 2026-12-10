# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ModelsTest do
  @moduledoc """
  Aqua's brains are a fixed list, `r:local.openai` and
  `r:local.openrouter`, each read at its newest installed release: only
  they are offered, and a reagent of any other name is none, whatever
  it exports. The listing refuses as the Compendium's reads refuse, and a
  model status needs a context and keeps a damaged or unreadable consent
  apart from a key to connect, and a brain whose grant is all it needs
  asks for the grant. The assistant's root roster is
  `Aqua.FacadeTest`'s.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  require Ecto.Query

  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  test "Aqua's brains are the two seeded model reagents, and each ships in the seed" do
    assert Aqua.Models.brains() == ["r:local.openai", "r:local.openrouter"]

    for brain <- Aqua.Models.brains() do
      {:ok, %{kind: "r", namespace: "local", name: name}} =
        Prima.EntryRef.normalize_flexible(brain)

      # A version ships with its manifest beside its component.
      shipped =
        for manifest <-
              Path.wildcard(
                Path.join([seed_root(), "local", "r", name, "*", "cyfr-manifest.json"])
              ),
            File.regular?(Path.join(Path.dirname(manifest), "reagent.wasm")),
            do: manifest

      assert shipped != [], "#{brain} ships no version under seed/entries"
    end
  end

  test "a brain is one of the list by name or at a release, and nothing else is" do
    assert Aqua.Models.brain?("r:local.openai")
    assert Aqua.Models.brain?("r:local.openrouter:2.0.0")
    refute Aqua.Models.brain?("r:local.chat-fixture")
    refute Aqua.Models.brain?("r:alice.openai")
    refute Aqua.Models.brain?("t:local.openai")
    refute Aqua.Models.brain?("reagent:local.openai")
    refute Aqua.Models.brain?(nil)
  end

  # Only the list is offered: a person's own reagent that speaks the same
  # interface is listed nowhere, and an agent naming it has no brain.
  test "only the listed brains are offered; a person's own model:chat reagent is not" do
    ctx = storage_root!("models_offered")
    brain!(ctx, "openai", %{})
    brain!(ctx, "openrouter", %{})
    brain!(ctx, "mybrain", %{})

    {:ok, providers} = Aqua.providers(ctx)

    assert providers |> Enum.map(&{&1.provider, &1.ref}) |> Enum.sort() ==
             [{"openai", "r:local.openai"}, {"openrouter", "r:local.openrouter"}]

    {:ok, catalogue} = Aqua.models(ctx)

    assert catalogue["refs"] == %{
             "openai" => "r:local.openai",
             "openrouter" => "r:local.openrouter"
           }

    agents = [%{"name" => "mine", "brain_ref" => "r:local.mybrain", "model" => "m"}]
    assert Aqua.model_status(ctx, agents) == %{"mine" => {:missing, "r:local.mybrain"}}
    assert Aqua.brain_options(ctx, hd(agents)) == {:error, :brain_not_found}
  end

  test "the listing refuses a caller the Compendium's reads refuse, and runs nothing" do
    local = Sanctum.TestContext.local()

    anonymous = %{local | authenticated: false}
    assert {:error, :forbidden} = Aqua.models(anonymous)

    unfocused = %{local | athanor_id: nil, scope: :platform}
    assert {:error, :forbidden} = Aqua.models(unfocused)

    no_read = %{local | permissions: MapSet.new([:execute])}
    assert {:error, :forbidden} = Aqua.models(no_read)

    assert {:error, :forbidden} = Aqua.models(Context.enter_guest(local))
  end

  test "a models run reads as its list, the provider's decline, or no answer about the key" do
    assert Aqua.Models.listed({:ok, %{"ok" => [%{"id" => "m-1"}, %{"id" => ""}]}}) ==
             {:ok, ["m-1"]}

    assert Aqua.Models.listed({:ok, %{"ok" => []}}) == {:ok, []}

    # The provider declined: its words are the brain's result, its refusal.
    declined = %{"kind" => "authentication", "message" => "invalid x-api-key", "provider" => nil}
    assert Aqua.Models.listed({:ok, %{"err" => declined}}) == {:refused, "invalid x-api-key"}

    # A run that broke is CYFR's error, never the provider's: no run, a
    # sentence CYFR gave, and an answer that is no list declined nothing.
    assert Aqua.Models.listed({:error, :connection_not_granted}) ==
             {:error, Prima.Refusal.message(:connection_not_granted)}

    assert Aqua.Models.listed({:error, "the call does not fit at args.model"}) ==
             {:error, "the call does not fit at args.model"}

    assert Aqua.Models.listed({:ok, %{"ok" => %{}}}) ==
             {:error, "the brain answered no model list"}

    assert Aqua.Models.listed({:ok, %{"status" => 200, "data" => %{"models" => []}}}) ==
             {:error, "the brain answered no model list"}
  end

  test "an athanor whose entry index is behind answers unavailable, not an empty listing" do
    n = System.unique_integer([:positive])
    user = "local|idp|models-#{n}"

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create_personal(
        Instances.a(),
        %{name: "Models #{n}", owner_user_id: user, created_by: user},
        ["models-#{n}"]
      )

    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ctx = %{Sanctum.TestContext.local() | user_id: user, athanor_id: athanor.id}

    assert {:ok, %{"models" => %{}, "refs" => %{}, "errors" => %{}}} = Aqua.models(ctx)

    {:ok, _pending} =
      Arca.StorageProjectionChanges.begin_edit(
        Context.actor(ctx),
        "entries",
        "local/r/openai/2.0.0"
      )

    assert {:error, :unavailable} = Aqua.models(ctx)
  end

  # A brain lookup that cannot be read is not an empty one: whether an
  # agent's brain is installed is not known, so none reads as a model to
  # install. A reagent the list does not name is no brain, read or not.
  test "a brain lookup that cannot be read leaves every listed agent's brain unread" do
    n = System.unique_integer([:positive])
    user = "local|idp|models-unread-#{n}"

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create_personal(
        Instances.a(),
        %{name: "Models unread #{n}", owner_user_id: user, created_by: user},
        ["models-unread-#{n}"]
      )

    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ctx = %{Sanctum.TestContext.local() | user_id: user, athanor_id: athanor.id}

    agents = [
      %{"name" => "aqua", "brain_ref" => "r:local.openai"},
      %{"name" => "explorer", "brain_ref" => "r:local.other"},
      %{"name" => "brainless", "brain_ref" => nil}
    ]

    assert Aqua.model_status(ctx, agents) == %{
             "aqua" => {:missing, "r:local.openai"},
             "explorer" => {:missing, "r:local.other"}
           }

    {:ok, _pending} =
      Arca.StorageProjectionChanges.begin_edit(
        Context.actor(ctx),
        "entries",
        "local/r/openai/2.0.0"
      )

    assert {:error, :unavailable} = Aqua.Models.installed(ctx)

    assert Aqua.model_status(ctx, agents) == %{
             "aqua" => {:model_unavailable, "r:local.openai"},
             "explorer" => {:missing, "r:local.other"}
           }
  end

  # What is known of a program is read and never asked: it needs no box,
  # and a name with no row standing as a program of the kind knows nothing.
  test "what is known of a program is its row's at its epoch, and asks nothing" do
    ctx = Sanctum.TestContext.local()
    actor = Context.actor(ctx)
    name = "known-#{System.unique_integer([:positive])}"
    nothing = %{account: nil, listing: nil, version: nil, checked: nil}
    agent = %{"program" => name}
    assert Aqua.known_program(ctx, agent) == nothing

    {:ok, row} =
      Arca.McpServerStorage.insert(actor, %{
        cap: 0,
        name: name,
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => "cyfr-claude-code claude", "env" => %{}})
      })

    assert Aqua.known_program(ctx, agent) == nothing

    listing = %{models: [%{id: "opus", name: "Opus", efforts: []}], access: [], default: nil}
    checked = %{at: ~U[2026-12-09 10:00:00Z], ready: false}
    known = %{account: :signed_out, listing: listing, version: "2.1.337", checked: checked}

    for {what, value} <- known do
      :ok = Arca.Cache.put(Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, what), value)
    end

    assert Aqua.known_program(ctx, agent) == known
    assert Aqua.known_program(ctx, %{"brain_ref" => "r:local.openai"}) == nothing

    {:ok, _raised} = Arca.McpServerStorage.bump_epoch(actor, row.id)
    assert Aqua.known_program(ctx, agent) == nothing
  end

  test "a model status needs a context" do
    assert Aqua.model_status(nil, [%{"name" => "aqua", "brain_ref" => "r:local.openai"}]) ==
             %{}
  end

  # A model whose own consent exists but is damaged, or that the store
  # could not answer, is no key to connect: connecting cannot repair a
  # consent that exists. One never granted is a key to connect.
  @tag :capture_log
  test "a model whose consent is damaged or unreadable says so, never that it needs a key" do
    {ctx, ref, profile, status} = status_model!()

    :ok =
      ConsentFixtures.seed_profile!(ctx, %{
        id: profile,
        source_ref: ref,
        kind: :owner,
        label: "default",
        status: :active
      })

    assert {:needs_key, resolved} = status.()
    assert resolved =~ ref

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{id: profile, source_ref: ref, kind: :owner, label: "default", status: :active},
        %{
          id: "cons_statusmodel",
          revision: 1,
          scope: :versionless,
          shape_digest: "sha256:shape",
          commit_digest: "sha256:commit",
          resolved_policy: "{}",
          activation: %{ref => "sha256:act"},
          vault_refs: []
        }
      )

    :ok = ConsentFixtures.hand_edit_head!(ctx, profile, scope: "sideways")
    assert {:consent_damaged, ^resolved} = status.()

    :ok = ConsentFixtures.hand_edit_head!(ctx, profile, scope: "versionless")
    Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")
    assert {:consent_unavailable, ^resolved} = status.()
  end

  # A profile row that does not decode, or a profile list the store could
  # not answer, reads as a head that does: damaged or unanswered, never a
  # key to connect.
  @tag :capture_log
  test "a model whose profile row is damaged or unreadable says so, never that it needs a key" do
    {ctx, ref, profile, status} = status_model!()

    :ok =
      ConsentFixtures.seed_profile!(ctx, %{
        id: profile,
        source_ref: ref,
        kind: :owner,
        label: "default",
        status: :active
      })

    assert {:needs_key, resolved} = status.()

    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(p in Arca.Schemas.Profile,
          where: p.athanor_id == ^ctx.athanor_id and p.id == ^profile
        ),
        set: [kind: "sideways"]
      )

    assert {:consent_damaged, ^resolved} = status.()

    Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")
    assert {:consent_unavailable, ^resolved} = status.()
  end

  # A person's walk, from their own page.
  # A brain with no grant to stand on asks for what connecting it takes:
  # the grant alone when it needs nothing else of the person, never a key
  # it does not need, both before its first grant and after a revocation.
  test "a brain whose grant is all it needs asks for the grant, never granted or revoked" do
    ctx = storage_root!("models_grant_only")
    brain!(ctx, "openrouter", %{})

    brain!(ctx, "openai", %{
      "api_key" => %{
        "type" => "api_key:keyed.test",
        "reason" => "to call the model with your key",
        "fields" => ["KEYED_API_KEY"],
        "required" => true,
        "hosts" => ["api.keyed.test"]
      }
    })

    assert states(ctx) == %{"openai" => :needs_key, "openrouter" => :needs_grant}

    commit!(ctx, "r:local.openrouter", %{})
    assert states(ctx) == %{"openai" => :needs_key, "openrouter" => :ready}

    {:ok, %{revoked: [_]}} = Sanctum.Consent.revoke_source(ctx, "r:local.openrouter")
    assert states(ctx) == %{"openai" => :needs_key, "openrouter" => :needs_grant}
  end

  # The limit: an ungranted plan carries no binding, so a brain whose key
  # was bound before its grant was revoked asks for the key again, as one
  # never connected does.
  test "a keyed brain whose grant was revoked asks for its key" do
    ctx = storage_root!("models_revoked_key")

    brain!(ctx, "openai", %{
      "api_key" => %{
        "type" => "api_key:keyed.test",
        "reason" => "to call the model with your key",
        "fields" => ["KEYED_API_KEY"],
        "required" => true,
        "hosts" => ["api.keyed.test"]
      }
    })

    ConsentFixtures.bind_key!(ctx, "r:local.openai", %{"KEYED_API_KEY" => "k-test"})
    assert states(ctx) == %{"openai" => :ready}

    {:ok, %{revoked: [_]}} = Sanctum.Consent.revoke_source(ctx, "r:local.openai")
    assert states(ctx) == %{"openai" => :needs_key}
  end

  # The removal at a test's end: a root it cannot remove fails the test with
  # what the root held. A folder whose entries cannot be removed stands in
  # for one written to while it is removed.
  test "a storage root that cannot be removed fails with what it held, and when" do
    root =
      Path.join(System.tmp_dir!(), "models_unremovable_#{System.unique_integer([:positive])}")

    locked = Path.join(root, "locked")
    File.mkdir_p!(locked)
    File.write!(Path.join(locked, "late.bin"), "12345")
    File.chmod!(locked, 0o500)

    on_exit(fn ->
      File.chmod(locked, 0o700)
      File.rm_rf(root)
    end)

    error = assert_raise ExUnit.AssertionError, fn -> remove_root!(root) end

    assert error.message =~ ~r/^#{Regex.escape(root)} was not removed at \d{4}-\d\d-\d\dT[^ ]+: /
    assert error.message =~ "  locked: directory, "
    assert error.message =~ ~r/  locked\/late\.bin: regular, 5 bytes, modified \d{4}-/
  end

  # A reagent named `name` with `needs`, registered under the test's
  # storage root from the chat fixture's component and WIT folder
  # (`Cyfr.Test.ChatFixture`), which exports `model:chat/chat@1.0.0`: one
  # of Aqua's brains when `name` is one of the list, and a person's own
  # reagent speaking the same interface otherwise.
  defp brain!(ctx, name, needs) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: name,
          version: "0.1.0",
          manifest:
            Jason.encode!(%{
              "needs" => needs,
              "caps" => %{
                "egress" => %{
                  "domains" => Enum.flat_map(Map.values(needs), &(&1["hosts"] || []))
                }
              }
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )
  end

  defp seed_root, do: Path.expand("../../../../seed/entries", __DIR__)

  # The state each of the test's own brains reads in Aqua's setup.
  defp states(ctx) do
    {:ok, providers} = Aqua.providers(ctx)
    Map.new(providers, &{&1.provider, &1.state})
  end

  defp commit!(ctx, ref, over) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    decisions = Map.merge(%{ref: ref}, over)
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  # A context whose storage root is the test's own, removed when it ends.
  defp storage_root!(prefix) do
    test_path = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    on_exit(fn -> remove_root!(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    fills_end_first!()
    %{Sanctum.TestContext.local() | origin: :interactive}
  end

  # The test's athanor is not filled, so a read of it starts its fill in
  # the background, which lays the athanor's folders under whatever root
  # the storage seam (`:arca, :test_storage`) names as it runs. Registered last, this runs first
  # at the test's end: the fills end while the root is still the test's,
  # before the root is restored and removed.
  defp fills_end_first! do
    test = self()
    on_exit(fn -> Cyfr.Test.Fill.ended!(test) end)
  end

  # A root that is not removed fails the test, naming what it held at that
  # moment and when. `File.rm_rf/1` passes over a child it cannot remove and
  # reports only the root's own removal, so "file already exists" means
  # something was left or written while the root was removed; the listing
  # says what, so the run that meets it names the writer.
  defp remove_root!(root) do
    case File.rm_rf(root) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        at = DateTime.utc_now()

        flunk("""
        #{root} was not removed at #{DateTime.to_iso8601(at)}: #{:file.format_error(reason)} at #{path}. It held:
        #{held(root)}
        """)
    end
  end

  # Each path under the root, with its type, size and modification time.
  defp held(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.sort()
    |> Enum.map_join("\n", fn path ->
      name = Path.relative_to(path, root)

      case File.lstat(path, time: :posix) do
        {:ok, %File.Stat{type: type, size: size, mtime: mtime}} ->
          "  #{name}: #{type}, #{size} bytes, modified #{DateTime.to_iso8601(DateTime.from_unix!(mtime))}"

        {:error, reason} ->
          "  #{name}: #{:file.format_error(reason)}"
      end
    end)
  end

  # A brain whose one need is a key, published under a storage root of
  # the test's own: the context, its ref, the id its owner profile takes,
  # and a read of its status as the soul names it.
  defp status_model! do
    test_path =
      Path.join(System.tmp_dir!(), "models_status_#{System.unique_integer([:positive])}")

    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    fills_end_first!()

    ctx = Sanctum.TestContext.local()
    ref = "r:local.openai"

    brain!(ctx, "openai", %{
      "api_key" => %{
        "type" => "api_key:statusmodel.test",
        "reason" => "to call the model with your key",
        "fields" => ["STATUSMODEL_API_KEY"],
        "required" => true,
        "hosts" => ["api.statusmodel.test"]
      }
    })

    soul = [%{"name" => "aqua", "type" => Aqua.Files.Agent.soul_type(), "brain_ref" => ref}]
    {ctx, ref, "prof_statusmodel", fn -> Map.fetch!(Aqua.model_status(ctx, soul), "aqua") end}
  end
end
