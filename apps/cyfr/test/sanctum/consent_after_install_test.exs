# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ConsentAfterInstallTest do
  @moduledoc """
  What installing a reagent does to what the athanor consented to.

  A baseline consent is minted against the closure that exists when the
  athanor is filled. Installing a reagent a local reagent names as an
  optional dependency widens that closure, whatever else the naming
  reagent declares, so the consent no longer answers for it and a turn is
  refused until its person consents again. The athanor reports that state
  rather than leaving it unexplained — and only for the entries the
  install touched: the bundled assistant's closure ships in the seed and
  stands.
  """
  use ExUnit.Case, async: false

  # The registry: one fixture reagent under `moonmoon69/r/claude`, an OCI
  # manifest naming a cyfr-manifest config blob, the component and the
  # layers that describe it.
  defmodule OCIRegistry do
    @behaviour Plug

    @impl true
    def init(fixtures), do: fixtures

    @impl true
    def call(%Plug.Conn{request_path: path} = conn, fixtures) do
      case Regex.run(~r{^/v1/entries/([^/]+)/([a-z]+)/([^/]+)$}, path) do
        [_, namespace, kind, name] -> latest(conn, fixtures, namespace, kind, name)
        _ -> oci(conn, path, fixtures)
      end
    end

    # The registry's answer for a ref with no version: the one release each
    # fixture holds is its newest eligible, and a ref with no fixture has
    # none.
    defp latest(conn, fixtures, namespace, kind, name) do
      if Map.has_key?(fixtures, "#{namespace}/#{kind}/#{name}") do
        json(conn, 200, %{
          "kind" => kind,
          "namespace_slug" => namespace,
          "name" => name,
          "version" => "1.0.0",
          "status" => "active"
        })
      else
        json(conn, 404, %{"errors" => [%{"code" => "ENTRY_NOT_FOUND"}]})
      end
    end

    defp oci(conn, path, fixtures) do
      case Regex.run(~r{^/v2/(.+)/(manifests/[^/]+|blobs/[^/]+)$}, path) do
        [_, repo, "manifests/" <> tag]
        when is_map_key(fixtures, repo) and tag in ["1.0.0", "latest"] ->
          %{manifest: manifest, manifest_digest: digest} = fixtures[repo]

          conn
          |> Plug.Conn.put_resp_content_type(Compendium.OCI.Manifest.manifest_media_type())
          |> Plug.Conn.put_resp_header("docker-content-digest", digest)
          |> Plug.Conn.send_resp(200, manifest)

        [_, repo, "blobs/" <> digest] when is_map_key(fixtures, repo) ->
          case fixtures[repo].blobs[digest] do
            nil -> json(conn, 404, %{"errors" => [%{"code" => "BLOB_UNKNOWN"}]})
            bytes -> Plug.Conn.send_resp(conn, 200, bytes)
          end

        _ ->
          json(conn, 404, %{"errors" => [%{"code" => "NAME_UNKNOWN", "message" => path}]})
      end
    end

    defp json(conn, status, body) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end
  end

  alias Sanctum.Provisioning
  alias Sanctum.Tenancy.Athanors

  @repo_root Path.expand("../../../..", __DIR__)
  @bundle Path.join(@repo_root, "seed/entries")
  @caller "r:local.uses-remote"
  @reagent "r:local.uses-remote-too"
  @remote "r:moonmoon69.claude"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_install_#{System.unique_integer([:positive])}")
    seed_dir = Path.join(test_dir, "seed")
    bundle_dir = Path.join(seed_dir, "entries")
    copy_bundle!(bundle_dir)
    write_caller!(bundle_dir)
    write_reagent!(bundle_dir)
    File.cp_r!(Path.join(@repo_root, "seed/aqua"), Path.join(seed_dir, "aqua"))

    {:ok, server} =
      Bandit.start_link(plug: {OCIRegistry, fixtures()}, ip: {127, 0, 0, 1}, port: 0)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    keys = [
      arca: :base_path,
      arca: :seed_path,
      cyfr: :oci_registry_url,
      cyfr: :registry_url,
      cyfr: :sigstore
    ]

    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    Application.put_env(:arca, :base_path, test_dir)
    Application.put_env(:arca, :seed_path, seed_dir)
    # A cosign on PATH would try to verify; point it at nothing so it fails fast.
    Application.put_env(:cyfr, :sigstore, verification: :keyed, key_path: "/nonexistent")

    on_exit(fn ->
      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(test_dir)
      Process.exit(server, :normal)
    end)

    # A fill a call asks for runs in the background under the paths above:
    # it stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, port: port}
  end

  test "installing a reagent changes what the athanor consented to, and it says so", %{
    port: port
  } do
    n = System.unique_integer([:positive])

    ctx =
      Sanctum.Context.build(
        user_id: "github|https://github.com|installed-#{n}",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )
      |> Sanctum.TestContext.via(:prism)

    # Filled with the registry unreachable: each consent covers the closure
    # that exists, and a turn can pin it.
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:19")
    Application.put_env(:cyfr, :oci_registry_url, "127.0.0.1:19")

    {:ok, slugs} = Athanors.person_slugs(nil, "Installed #{n}")

    {:ok, athanor} =
      Athanors.create_personal(
        %{name: "Installed #{n}", owner_user_id: ctx.user_id, created_by: ctx.user_id},
        slugs
      )

    in_athanor = %{ctx | athanor_id: athanor.id}
    {:ok, athanor} = Provisioning.provision(athanor, in_athanor)
    assert %DateTime{} = athanor.provisioned_at, inspect(Athanors.settings(athanor))

    assert {:ok, %Prima.Authority{}} =
             Opus.authority_for(in_athanor, :default, @caller)

    assert Aqua.ConsentStatus.state(in_athanor, @caller) == {:ok, :current}
    assert Aqua.ConsentStatus.state(in_athanor, @reagent) == {:ok, :current}

    # The optional provider is installed, as the console's Install does.
    # That widens the closure the caller's consent was minted against, so
    # the consent no longer answers for it and a turn is refused until a
    # member consents again. The athanor must SAY that rather than look
    # unexplained.
    # The same stub answers the REST API, which names the release.
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{port}")
    # `localhost:` is the one host the OCI reference layer maps to http.
    Application.put_env(:cyfr, :oci_registry_url, "localhost:#{port}")

    assert {:ok, _} =
             Sanctum.Gate.call_external("entry", in_athanor, %{
               "action" => "pull",
               "reference" => @remote
             })

    assert {:error, {:consent_required, _}} =
             Opus.authority_for(in_athanor, :default, @caller)

    assert Aqua.ConsentStatus.state(in_athanor, @caller) == {:ok, :stale}
    assert Aqua.ConsentStatus.state(in_athanor, @reagent) == {:ok, :stale}
    # A row for each, whatever else it declares, naming the grant it
    # compared, which its Grant again opens.
    assert {:ok,
            [
              %{ref: @caller, state: :stale, profile_id: caller_profile},
              %{ref: @reagent, state: :stale, profile_id: reagent_profile}
            ]} = Aqua.stale_consent_refs(in_athanor)

    for {ref, profile_id} <- [{@caller, caller_profile}, {@reagent, reagent_profile}] do
      {:ok, profiles} = Sanctum.Consent.profiles(in_athanor, ref)
      assert profile_id in Enum.map(profiles, & &1.id)
    end

    # The bundled assistant names nothing the install touched: its closure
    # ships in the seed, so its consent stands and a turn still pins it.
    assert Aqua.ConsentStatus.state(in_athanor, Prima.AgentRef.soul_ref()) == {:ok, :current}

    assert {:ok, %Prima.Authority{}} =
             Opus.authority_for(in_athanor, :default, "agent:local.aqua")
  end

  # A local reagent that runs others and may use the published provider
  # once it is installed.
  defp write_caller!(bundle_dir) do
    dir = Path.join([bundle_dir, "local", "r", "uses-remote", "1.0.0"])
    lay_reagent!(dir)

    manifest = %{
      "name" => "uses-remote",
      "version" => "1.0.0",
      "publisher" => "local",
      "description" => "Uses a published provider when one is installed",
      "caps" => %{"tools" => ["execution.run"], "limits" => %{"timeout" => "1m"}},
      "dependencies" => %{
        "static" => [
          %{"ref" => "r:local.http", "optional" => false, "reason" => "HTTP"},
          %{"ref" => @remote, "optional" => true, "reason" => "a provider installed later"}
        ]
      }
    }

    File.write!(Path.join(dir, "cyfr-manifest.json"), Jason.encode!(manifest))
  end

  # A local reagent that names the same provider and declares nothing else:
  # what it declares does not change what the install does to its consent.
  defp write_reagent!(bundle_dir) do
    dir = Path.join([bundle_dir, "local", "r", "uses-remote-too", "1.0.0"])
    lay_reagent!(dir)

    manifest = %{
      "name" => "uses-remote-too",
      "version" => "1.0.0",
      "publisher" => "local",
      "description" => "Names a published provider when one is installed",
      "dependencies" => %{
        "static" => [
          %{"ref" => @remote, "optional" => true, "reason" => "a provider installed later"}
        ]
      }
    }

    File.write!(Path.join(dir, "cyfr-manifest.json"), Jason.encode!(manifest))
  end

  # A reagent's version folder as the seed ships one: its component and
  # the WIT folder that describes it.
  defp lay_reagent!(dir) do
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, Compendium.ComponentPath.wasm_name()),
      Cyfr.Test.Guests.wasm(:reagent)
    )

    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
      path = Path.join([dir | segments])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end
  end

  defp fixtures do
    config =
      Jason.encode!(%{
        "name" => "claude",
        "version" => "1.0.0",
        "publisher" => "moonmoon69",
        "description" => "claude (fixture)",
        "dependencies" => %{"static" => []},
        "caps" => %{
          "egress" => %{"domains" => ["api.claude.example"], "methods" => ["GET", "POST"]},
          "limits" => %{"timeout" => "1m"}
        }
      })

    wasm = Cyfr.Test.Guests.wasm(:reagent)

    # The guest's WIT folder as an entry's WIT layer: its files relative to
    # the folder, in a tar+gzip archive.
    {:ok, wit} =
      Compendium.Archive.create_tar_gz(
        for {[_wit | rel], bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
            do: {String.to_charlist(Path.join(rel)), bytes}
      )

    # A pull derives the functions from the WIT folder and the component
    # (`Compendium.Registry`); the functions layer is the registry's index,
    # which no pull reads.
    functions = Jason.encode!([])

    {:ok, manifest_json, config_digest, wasm_digest} =
      Compendium.OCI.Manifest.build(config, wasm, "r", %{},
        functions_bytes: functions,
        wit_bytes: wit
      )

    %{
      "moonmoon69/r/claude" => %{
        manifest: manifest_json,
        manifest_digest: Prima.Digest.sha256(manifest_json),
        blobs: %{
          config_digest => config,
          wasm_digest => wasm,
          Prima.Digest.sha256(functions) => functions,
          Prima.Digest.sha256(wit) => wit
        }
      }
    }
  end

  # The tracked bundle, minus Rust build output that may sit beside a source tree.
  defp copy_bundle!(dest) do
    @bundle
    |> Path.join("**")
    |> Prima.Test.SourceTree.files!(match_dot: false)
    |> Enum.reject(&(String.contains?(&1, "/target/") or File.dir?(&1)))
    |> Enum.each(fn src ->
      target = Path.join(dest, Path.relative_to(src, @bundle))
      File.mkdir_p!(Path.dirname(target))
      File.cp!(src, target)
    end)
  end
end
