# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.RegistryStub do
  @moduledoc """
  A registry on a loopback port, the OCI store and the REST index in one,
  that a pull is made against. Test-only.

  `start/1` is a setup callback. It points the athanor's storage at a
  directory of the test's own and `:oci_registry_url` at the stub, each
  through `Prima.Test.Env`, and answers the context: `registry` (its
  host and port), `agent` (the stub's state), callers `a` and `b` holding
  push tokens `tok_a` and `tok_b` for the `alice` namespace, and the
  served release's `wasm`, `wasm_digest`, `wit`, `manifest` and `pin`.

  It answers as cyfr.run does: a read (GET, HEAD) is served with no
  token, and one that carries any is refused 401, as the registry refuses
  a token that no longer stands; a push is taken only under a push token
  `allow/2` names, 401 with none and 403 under another. It serves the
  guest reagent with its WIT folder as `alice/r/pinned` under every tag
  and pin; `publish/3` puts a release's own manifest under its tag, of
  `pinned` or of another entry under `alice/r/`. It takes a push of an
  entry under `alice/r/` as a registry does, each blob kept by the digest
  its bytes hash to and the manifest under its tag, and serves them back
  as it serves a published release; `uploaded/3` reads what a push
  uploaded. Every request it sees is recorded, and `requests/1` hands
  them over oldest first.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, start_supervised!: 2]

  alias Compendium.OCI.Cache
  alias Compendium.Registry.CredentialStore

  defmodule Server do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(agent), do: agent

    @impl Plug
    def call(conn, agent) do
      auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

      state =
        Agent.get_and_update(agent, fn state ->
          {state, %{state | requests: [{conn.method, conn.request_path, auth} | state.requests]}}
        end)

      read? = conn.method in ["GET", "HEAD"]

      cond do
        read? and auth == nil -> serve(conn, state, agent)
        read? -> Plug.Conn.send_resp(conn, 401, "")
        auth in state.allowed -> serve(conn, state, agent)
        auth == nil -> Plug.Conn.send_resp(conn, 401, "")
        true -> Plug.Conn.send_resp(conn, 403, "")
      end
    end

    # The manifest a reference of `name` serves: the one published under
    # it, else, for `pinned`, its own under every tag and pin. Another
    # entry serves only what was published for it.
    @doc false
    def manifest(state, name, ref) do
      default = if name == "pinned", do: state.manifest
      Map.get(state.manifests, {name, ref}, default)
    end

    # A push: an upload begun answers where its bytes go; the bytes are
    # kept under the digest they hash to, refused when the digest the
    # upload names is another; a manifest is kept under its tag.
    defp serve(%{method: "POST"} = conn, _state, _agent) do
      case conn.path_info do
        ["v2", "alice", "r", name, "blobs", "uploads"] ->
          id = System.unique_integer([:positive])

          conn
          |> Plug.Conn.put_resp_header("location", "/v2/alice/r/#{name}/blobs/uploads/#{id}")
          |> Plug.Conn.send_resp(202, "")

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end

    defp serve(%{method: "PUT"} = conn, _state, agent) do
      {bytes, conn} = body(conn, "")

      case conn.path_info do
        ["v2", "alice", "r", _name, "blobs", "uploads", _id] ->
          digest = Prima.Digest.sha256(bytes)

          if Plug.Conn.fetch_query_params(conn).query_params["digest"] == digest do
            Agent.update(agent, &%{&1 | blobs: Map.put(&1.blobs, digest, bytes)})
            Plug.Conn.send_resp(conn, 201, "")
          else
            Plug.Conn.send_resp(conn, 400, "")
          end

        ["v2", "alice", "r", name, "manifests", tag] ->
          Agent.update(agent, &%{&1 | manifests: Map.put(&1.manifests, {name, tag}, bytes)})

          conn
          |> Plug.Conn.put_resp_header("docker-content-digest", Prima.Digest.sha256(bytes))
          |> Plug.Conn.send_resp(201, "")

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end

    defp serve(conn, state, _agent) do
      case conn.path_info do
        # The OCI store's tag list keeps every published tag, a yanked
        # release's among them.
        ["v2", "alice", "r", "pinned", "tags", "list"] ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "name" => "alice/r/pinned",
              "tags" => ["1.0.0" | for({"pinned", tag} <- Map.keys(state.manifests), do: tag)]
            })
          )

        # The registry's answer for the entry with no version: the newest
        # release it holds eligible, or 404 when none is.
        ["v1", "entries", "alice", "r", "pinned"] when is_binary(state.latest) ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "kind" => "r",
              "namespace_slug" => "alice",
              "name" => "pinned",
              "version" => state.latest,
              "status" => "active"
            })
          )

        # A release's own entry, as `stand/4` left it.
        ["v1", "entries", "alice", "r", name, version]
        when is_map_key(state.standings, {name, version}) ->
          {status, reason} = state.standings[{name, version}]

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "kind" => "r",
              "namespace_slug" => "alice",
              "name" => name,
              "version" => version,
              "status" => status,
              "status_reason" => reason
            })
          )

        ["v2", "alice", "r", name, "manifests", ref] when state.manifest_status == 200 ->
          case manifest(state, name, ref) do
            nil ->
              Plug.Conn.send_resp(conn, 404, "")

            manifest ->
              conn
              |> Plug.Conn.put_resp_header("docker-content-digest", Prima.Digest.sha256(manifest))
              |> Plug.Conn.send_resp(200, manifest)
          end

        ["v2", "alice", "r", _name, "manifests", _ref] ->
          Plug.Conn.send_resp(conn, state.manifest_status, "")

        # Blobs are shared by digest across the entries.
        ["v2", "alice", "r", _name, "blobs", digest] ->
          case Map.get(state.blobs, digest) do
            nil -> Plug.Conn.send_resp(conn, 404, "")
            {:status, status} -> Plug.Conn.send_resp(conn, status, "")
            bytes -> Plug.Conn.send_resp(conn, 200, bytes)
          end

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end

    defp body(conn, read) do
      case Plug.Conn.read_body(conn) do
        {:ok, chunk, conn} -> {read <> chunk, conn}
        {:more, chunk, conn} -> body(conn, read <> chunk)
      end
    end
  end

  @doc "Starts the stub for the test; a setup callback (see the moduledoc)."
  def start(_context) do
    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_oci_stub_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    # The guest reagent and its WIT folder: a pull that gets as far as
    # storing it stores it.
    wasm = Cyfr.Test.Guests.wasm(:reagent)
    wit = wit_layer()
    {manifest_json, wasm_digest} = manifest_fixture(wasm, wit)
    pin = Prima.Digest.sha256(manifest_json)

    blobs = %{
      Prima.Digest.sha256(config_fixture()) => config_fixture(),
      wasm_digest => wasm,
      Prima.Digest.sha256(functions_fixture()) => functions_fixture(),
      Prima.Digest.sha256(wit) => wit
    }

    agent = start_supervised!({Agent, fn -> registry_state(manifest_json, blobs) end})

    server =
      start_supervised!(
        {Bandit, plug: {Server, agent}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :registry
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    registry = "localhost:#{port}"
    Prima.Test.Env.put_app_env(:cyfr, :oci_registry_url, registry)

    a = caller("oci_stub_a")
    b = caller("oci_stub_b")
    :ok = CredentialStore.put_push_token(a, registry, "alice", "tok_a", "personal")
    :ok = CredentialStore.put_push_token(b, registry, "alice", "tok_b", "personal")

    {:ok,
     registry: registry,
     agent: agent,
     a: a,
     b: b,
     wasm: wasm,
     wasm_digest: wasm_digest,
     wit: wit,
     manifest: manifest_json,
     pin: pin}
  end

  @doc """
  Points the tag at a different manifest (same layers, one more
  annotation) and answers its digest.
  """
  def move_tag(agent) do
    Agent.get_and_update(agent, fn state ->
      manifest =
        state.manifest
        |> Jason.decode!()
        |> Map.put("annotations", %{"moved" => "true"})
        |> Jason.encode!()

      {Prima.Digest.sha256(manifest), %{state | manifest: manifest}}
    end)
  end

  @doc """
  A signed-in caller of the `alice` namespace, its user id unique: the
  suite's signed-in person (`Sanctum.TestContext.local/0`) under another
  id and namespace, holding every permission.
  """
  def caller(user_id) do
    %{
      Sanctum.TestContext.local()
      | user_id: "#{user_id}_#{System.unique_integer([:positive])}",
        namespace: "alice",
        permissions: MapSet.new([:*])
    }
  end

  defp registry_state(manifest_json, blobs) do
    %{
      allowed: [],
      manifest: manifest_json,
      # A release's own manifest, where one is published under its tag,
      # by the entry's name and the tag; and the release the registry
      # names newest eligible (none: 404).
      manifests: %{},
      latest: nil,
      standings: %{},
      manifest_status: 200,
      blobs: blobs,
      requests: []
    }
  end

  @doc "The push tokens the stub takes a push under, as `Authorization` values."
  def allow(agent, credentials), do: Agent.update(agent, &%{&1 | allowed: credentials})

  @doc "Makes a release under `alice/r/` stand as `status`, for `reason`, in the REST index."
  def stand(agent, name, version, {_status, _reason} = standing),
    do:
      Agent.update(
        agent,
        &%{&1 | standings: Map.put(&1.standings, {name, version}, standing)}
      )

  @doc "The requests the registry saw since the last call, oldest first."
  def requests(agent),
    do: Agent.get_and_update(agent, &{Enum.reverse(&1.requests), %{&1 | requests: []}})

  @doc """
  Adds a README layer to the manifest whose blob the registry answers
  with `status` (with `readme` as its body under 200), and answers its
  digest.
  """
  def with_readme(agent, status, readme \\ "readme-#{System.unique_integer([:positive])}") do
    digest = Prima.Digest.sha256(readme)
    blob = if status == 200, do: readme, else: {:status, status}

    Agent.update(agent, fn state ->
      manifest =
        state.manifest
        |> Jason.decode!()
        |> Map.update!("layers", fn layers ->
          layers ++
            [
              %{
                "mediaType" => "application/vnd.cyfr.readme.v1+markdown",
                "size" => byte_size(readme),
                "digest" => digest
              }
            ]
        end)
        |> Jason.encode!()

      %{state | manifest: manifest, blobs: Map.put(state.blobs, digest, blob)}
    end)

    digest
  end

  @doc """
  Adds a src/ layer to the manifest whose blob the registry answers with
  `bytes`.
  """
  def with_source(agent, bytes) do
    digest = Prima.Digest.sha256(bytes)

    Agent.update(agent, fn state ->
      manifest =
        state.manifest
        |> Jason.decode!()
        |> Map.update!("layers", fn layers ->
          layers ++
            [
              %{
                "mediaType" => Compendium.OCI.Manifest.source_media_type(),
                "size" => byte_size(bytes),
                "digest" => digest
              }
            ]
        end)
        |> Jason.encode!()

      %{state | manifest: manifest, blobs: Map.put(state.blobs, digest, bytes)}
    end)
  end

  @doc """
  The CYFR manifest a release's config blob carries: `pinned` at
  `version`, with `fields` merged over it.
  """
  def config_fixture(version \\ "1.0.0", fields \\ %{}),
    do: Jason.encode!(Map.merge(%{"name" => "pinned", "version" => version}, fields))

  @doc """
  Publishes `version` beside 1.0.0: its own manifest under its tag and
  the same reagent layers under its own config. The OCI store keeps the
  tag whatever the registry later says of the release.

  `name:` publishes it as another entry under `alice/r/` (`pinned` by
  default), and `config:` adds fields to its CYFR manifest, a
  `dependencies` block for one.
  """
  def publish(agent, version, opts \\ []) do
    name = Keyword.get(opts, :name, "pinned")
    config = config_fixture(version, Map.put(Keyword.get(opts, :config, %{}), "name", name))

    Agent.update(agent, fn state ->
      manifest =
        state.manifest
        |> Jason.decode!()
        |> put_in(["config"], %{
          "mediaType" => "application/vnd.cyfr.manifest.v1+json",
          "size" => byte_size(config),
          "digest" => Prima.Digest.sha256(config)
        })
        |> Jason.encode!()

      %{
        state
        | manifests: Map.put(state.manifests, {name, version}, manifest),
          blobs: Map.put(state.blobs, Prima.Digest.sha256(config), config)
      }
    end)
  end

  @doc """
  The release the registry names newest eligible for a pull with no
  version: a yanked release is never it.
  """
  def newest_eligible(agent, version), do: Agent.update(agent, &%{&1 | latest: version})

  @doc """
  What a push of `name` uploaded under `tag`: its OCI manifest, decoded,
  and the bytes of its config and of its content layer.
  """
  def uploaded(agent, name, tag) do
    Agent.get(agent, fn state ->
      manifest = state.manifests |> Map.fetch!({name, tag}) |> Jason.decode!()
      [content | _described] = manifest["layers"]

      %{
        manifest: manifest,
        config: Map.fetch!(state.blobs, manifest["config"]["digest"]),
        content: Map.fetch!(state.blobs, content["digest"])
      }
    end)
  end

  @doc "A tag's manifest as the registry serves it, `pinned`'s by default."
  def manifest_of(agent, tag, name \\ "pinned"),
    do: Agent.get(agent, &Server.manifest(&1, name, tag))

  @doc """
  The guest reagent, told apart from another by a custom section named
  `tag` after its last section.
  """
  def wasm_module(tag) do
    Cyfr.Test.Guests.wasm(:reagent) <> <<0, byte_size(tag) + 1, byte_size(tag)>> <> tag
  end

  @doc """
  The guest's WIT folder as a reagent's WIT layer. Its tar records when
  it was made, so a test makes it once and serves those bytes.
  """
  def wit_layer do
    {:ok, layer} =
      Compendium.Archive.create_tar_gz(
        for {["wit" | segments], bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
            do: {String.to_charlist(Path.join(segments)), bytes}
      )

    layer
  end

  @doc """
  A reagent's functions layer. A pull does not read it: registration
  derives the functions from the component and its WIT folder.
  """
  def functions_fixture, do: ~s([{"name":"api#run"}])

  @doc "The reagent's config blob, its component and its WIT layer, in the blob cache."
  def put_blobs(wasm_digest, wasm, wit) do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Cache.put_blob(instance, Prima.Digest.sha256(config_fixture()), config_fixture())
    :ok = Cache.put_blob(instance, Prima.Digest.sha256(wit), wit)
    Cache.put_blob(instance, wasm_digest, wasm)
  end

  @doc """
  A reagent's OCI image manifest: the given component, the functions
  fixture and the given WIT layer. Returns {manifest_json,
  wasm_layer_digest}.
  """
  def manifest_fixture(wasm_bytes, wit_bytes) do
    manifest =
      Jason.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => "application/vnd.oci.image.manifest.v1+json",
        "artifactType" => "application/vnd.cyfr.entry.v1",
        "config" => descriptor("application/vnd.cyfr.manifest.v1+json", config_fixture()),
        "layers" => [
          descriptor("application/vnd.cyfr.reagent.v1+wasm", wasm_bytes),
          descriptor("application/vnd.cyfr.functions.v1+json", functions_fixture()),
          descriptor("application/vnd.cyfr.wit.v1.tar+gzip", wit_bytes)
        ],
        "annotations" => %{}
      })

    {manifest, Prima.Digest.sha256(wasm_bytes)}
  end

  @doc "An OCI descriptor of `bytes` under `media_type`."
  def descriptor(media_type, bytes),
    do: %{
      "mediaType" => media_type,
      "size" => byte_size(bytes),
      "digest" => Prima.Digest.sha256(bytes)
    }

  @doc "Serves the manifest with its layers replaced by `fun`'s answer."
  def serve_layers(agent, fun) do
    Agent.update(agent, fn state ->
      manifest =
        state.manifest
        |> Jason.decode!()
        |> Map.update!("layers", fun)
        |> Jason.encode!()

      %{state | manifest: manifest}
    end)
  end
end
