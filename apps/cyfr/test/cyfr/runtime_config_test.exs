# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RuntimeConfigTest do
  use ExUnit.Case, async: true

  alias Cyfr.RuntimeConfig

  # Build a getenv reader over a plain map (blank/absent both read as nil-ish).
  defp env(map), do: fn key -> Map.get(map, key) end

  describe "resolve_paths/1" do
    test "unset => the documented defaults, expanded" do
      assert {:ok, paths} = RuntimeConfig.resolve_paths(env(%{}))

      assert paths.base_path == Path.expand("data")
      assert paths.seed_path == Path.expand("seed")
      assert paths.database_path == Path.join(paths.base_path, "cyfr.db")
    end

    test "every root is overridable, and the database follows the data root" do
      assert {:ok, paths} =
               RuntimeConfig.resolve_paths(
                 env(%{
                   "CYFR_DATA_PATH" => "/srv/cyfr",
                   "CYFR_SEED_PATH" => "/media/seed"
                 })
               )

      assert paths.base_path == "/srv/cyfr"
      assert paths.seed_path == "/media/seed"
      assert paths.database_path == "/srv/cyfr/cyfr.db"
    end

    test "CYFR_DATABASE_PATH points the SQLite file elsewhere" do
      assert {:ok, paths} =
               RuntimeConfig.resolve_paths(
                 env(%{"CYFR_DATA_PATH" => "/srv/cyfr", "CYFR_DATABASE_PATH" => "/db/cyfr.db"})
               )

      assert paths.database_path == "/db/cyfr.db"
    end

    test "a set-but-blank variable fails the boot instead of defaulting" do
      for var <- ~w(CYFR_DATA_PATH CYFR_SEED_PATH CYFR_DATABASE_PATH) do
        assert {:error, message} = RuntimeConfig.resolve_paths(env(%{var => "   "}))
        assert message =~ var
      end
    end
  end

  describe "resolve_pool_size/2" do
    test "unset => 20, or the default given; a value must be a positive integer" do
      assert {:ok, 20} = RuntimeConfig.resolve_pool_size(env(%{}))
      assert {:ok, 4} = RuntimeConfig.resolve_pool_size(env(%{}), 4)
      assert {:ok, 64} = RuntimeConfig.resolve_pool_size(env(%{"CYFR_DB_POOL_SIZE" => "64"}))
      assert {:ok, 64} = RuntimeConfig.resolve_pool_size(env(%{"CYFR_DB_POOL_SIZE" => "64"}), 4)

      # Set-or-default, never silent fallback: quietly serving 20
      # connections to an operator who asked for 200 is a capacity
      # incident found under load, not at boot.
      for bad <- ["nope", "0", "-4", "12x", "1.5"] do
        assert {:error, message} =
                 RuntimeConfig.resolve_pool_size(env(%{"CYFR_DB_POOL_SIZE" => bad}))

        assert message =~ "CYFR_DB_POOL_SIZE"
      end
    end
  end

  describe "resolve_storage/1" do
    test "unset => local default" do
      assert {:ok, :local} = RuntimeConfig.resolve_storage(env(%{}))
    end

    test "explicit local => local" do
      assert {:ok, :local} = RuntimeConfig.resolve_storage(env(%{"CYFR_STORAGE" => "local"}))
    end

    test "s3 with full credentials => {:s3, opts}" do
      assert {:ok, {:s3, opts}} =
               RuntimeConfig.resolve_storage(
                 env(%{
                   "CYFR_STORAGE" => "s3",
                   "CYFR_S3_BUCKET" => "b",
                   "CYFR_S3_REGION" => "us-east-1",
                   "CYFR_S3_ACCESS_KEY_ID" => "ak",
                   "CYFR_S3_SECRET_ACCESS_KEY" => "sk",
                   "CYFR_S3_PATH_STYLE" => "on",
                   "CYFR_S3_ENDPOINT" => "http://minio:9000"
                 })
               )

      assert opts[:bucket] == "b"
      assert opts[:region] == "us-east-1"
      assert opts[:access_key_id] == "ak"
      assert opts[:secret_access_key] == "sk"
      assert opts[:path_style] == true
      assert opts[:endpoint] == "http://minio:9000"
    end

    test "CYFR_S3_PATH_STYLE is a switch: on, off by default, any other spelling refuses" do
      base = %{
        "CYFR_STORAGE" => "s3",
        "CYFR_S3_BUCKET" => "b",
        "CYFR_S3_REGION" => "r",
        "CYFR_S3_ACCESS_KEY_ID" => "ak",
        "CYFR_S3_SECRET_ACCESS_KEY" => "sk"
      }

      assert {:ok, {:s3, opts}} =
               RuntimeConfig.resolve_storage(env(Map.put(base, "CYFR_S3_PATH_STYLE", "on")))

      assert opts[:path_style] == true

      for other <- ~w(yes 1 TRUE) do
        assert {:error, _message} =
                 RuntimeConfig.resolve_storage(env(Map.put(base, "CYFR_S3_PATH_STYLE", other)))
      end

      assert {:ok, {:s3, opts}} = RuntimeConfig.resolve_storage(env(base))
      assert opts[:path_style] == false

      assert {:error, message} =
               RuntimeConfig.resolve_storage(env(Map.put(base, "CYFR_S3_PATH_STYLE", "virtual")))

      assert message =~ "CYFR_S3_PATH_STYLE"
    end

    test "s3 omits absent optional keys" do
      assert {:ok, {:s3, opts}} =
               RuntimeConfig.resolve_storage(
                 env(%{
                   "CYFR_STORAGE" => "s3",
                   "CYFR_S3_BUCKET" => "b",
                   "CYFR_S3_REGION" => "us-east-1",
                   "CYFR_S3_ACCESS_KEY_ID" => "ak",
                   "CYFR_S3_SECRET_ACCESS_KEY" => "sk"
                 })
               )

      refute Keyword.has_key?(opts, :endpoint)
      refute Keyword.has_key?(opts, :prefix)
      assert opts[:path_style] == false
    end

    test "s3 missing a required var => error naming it" do
      assert {:error, msg} =
               RuntimeConfig.resolve_storage(
                 env(%{"CYFR_STORAGE" => "s3", "CYFR_S3_REGION" => "us-east-1"})
               )

      assert msg =~ "CYFR_S3_BUCKET"
    end

    test "unknown value => error" do
      assert {:error, msg} = RuntimeConfig.resolve_storage(env(%{"CYFR_STORAGE" => "gcs"}))
      assert msg =~ "Unknown CYFR_STORAGE"
    end

    test "the receive timeout rides in the s3 opts, and a wrong one fails the boot" do
      base = %{
        "CYFR_STORAGE" => "s3",
        "CYFR_S3_BUCKET" => "b",
        "CYFR_S3_REGION" => "us-east-1",
        "CYFR_S3_ACCESS_KEY_ID" => "ak",
        "CYFR_S3_SECRET_ACCESS_KEY" => "sk"
      }

      assert {:ok, {:s3, opts}} =
               RuntimeConfig.resolve_storage(
                 env(Map.put(base, "CYFR_S3_RECEIVE_TIMEOUT_MS", "90000"))
               )

      assert opts[:receive_timeout_ms] == 90_000

      # Unset leaves the adapter's own default in charge rather than a nil.
      assert {:ok, {:s3, plain}} = RuntimeConfig.resolve_storage(env(base))
      refute Keyword.has_key?(plain, :receive_timeout_ms)

      for bad <- ["0", "-1", "sixty", "60s"] do
        assert {:error, msg} =
                 RuntimeConfig.resolve_storage(
                   env(Map.put(base, "CYFR_S3_RECEIVE_TIMEOUT_MS", bad))
                 )

        assert msg =~ "CYFR_S3_RECEIVE_TIMEOUT_MS", "#{bad} should be refused by name"
      end
    end
  end

  describe "resolve_workers/1 — the worker services, in order" do
    test "unset => the local runtime" do
      assert {:ok, [%{id: "wrk_local", url: "http://127.0.0.1:4200", reagents: nil}]} =
               RuntimeConfig.resolve_workers(env(%{}))

      assert {:ok, [%{id: "wrk_local"}]} =
               RuntimeConfig.resolve_workers(env(%{"CYFR_LOCUS_RUNTIME_WORKERS" => " "}))
    end

    test "entries are <service_id>=<url>, comma-separated, in order, each running any reagent" do
      assert {:ok,
              [
                %{id: "wrk_locus", url: "http://locus:4200", reagents: nil},
                %{id: "wrk_b-2", url: "https://b.internal", reagents: nil}
              ]} =
               RuntimeConfig.resolve_workers(
                 env(%{
                   "CYFR_LOCUS_RUNTIME_WORKERS" =>
                     " wrk_locus = http://locus:4200/ ,, wrk_b-2=https://b.internal "
                 })
               )
    end

    test "a malformed id or URL, or an entry that is not a pair, refuses the boot naming the entry" do
      for bad <- [
            "runtime=http://locus:4200",
            "wrk_=http://locus:4200",
            "wrk_#{String.duplicate("a", 65)}=http://locus:4200",
            "wrk_locus",
            "wrk_locus=",
            "wrk_locus=locus:4200",
            "wrk_locus=http://locus:4200/worker",
            "wrk_locus=ftp://locus:4200"
          ] do
        assert {:error, message} =
                 RuntimeConfig.resolve_workers(env(%{"CYFR_LOCUS_RUNTIME_WORKERS" => bad}))

        assert message =~ "CYFR_LOCUS_RUNTIME_WORKERS"
        assert message =~ String.trim(bad)
      end
    end

    test "an IPv6 address is a worker's address in brackets alone: written bare it refuses the boot" do
      assert {:ok, [%{url: "http://[fd00::1]:4301"}, %{url: "http://[fd00::2]"}]} =
               RuntimeConfig.resolve_workers(
                 env(%{
                   "CYFR_LOCUS_RUNTIME_WORKERS" =>
                     "wrk_a=http://[fd00::1]:4301,wrk_b=http://[fd00::2]/"
                 })
               )

      for bad <- ["wrk_a=http://2001:db8::1", "wrk_a=http://fe80::1%25eth0:4200"] do
        assert {:error, message} =
                 RuntimeConfig.resolve_workers(env(%{"CYFR_LOCUS_RUNTIME_WORKERS" => bad}))

        assert message =~ bad

        assert message =~
                 "a URL is http or https with a host name, an IPv4 address or an IPv6 " <>
                   "address in brackets, and no path."
      end
    end

    test "two entries of one service id refuse the boot" do
      assert {:error, message} =
               RuntimeConfig.resolve_workers(
                 env(%{"CYFR_LOCUS_RUNTIME_WORKERS" => "wrk_a=http://a:4200,wrk_a=http://b:4200"})
               )

      assert message =~ ~s("wrk_a")
    end
  end

  describe "resolve_host_api/1 — where the host API listens" do
    test "unset => loopback, 4300, and no address of this member's own" do
      assert {:ok, %{bind: {127, 0, 0, 1}, port: 4300, url: nil}} =
               RuntimeConfig.resolve_host_api(env(%{}))
    end

    test "CYFR_HOST_API_URL is the address this member's assignments carry" do
      assert {:ok, %{url: "http://cyfr-1:4300"}} =
               RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_URL" => "http://cyfr-1:4300"}))

      # A route is appended to it as it is, so the trailing slash goes.
      assert {:ok, %{url: "https://member-2.internal"}} =
               RuntimeConfig.resolve_host_api(
                 env(%{"CYFR_HOST_API_URL" => "https://member-2.internal/"})
               )
    end

    test "an address that is not a base URL a route appends to refuses the boot naming it" do
      for bad <- ["cyfr:4300", "ftp://cyfr:4300", "http://", "http://cyfr/host/v1", "/host/v1"] do
        assert {:error, message} =
                 RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_URL" => bad}))

        assert message =~ "CYFR_HOST_API_URL"
      end
    end

    test "an address whose host is an IPv6 literal refuses the boot: a worker calls CYFR over IPv4 alone" do
      for bad <- [
            "http://[fd00::1]",
            "http://[fe80::1%25eth0]:4300",
            "https://[::1]:4300",
            "http://2001:db8::1"
          ] do
        assert {:error, message} =
                 RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_URL" => bad}))

        assert message ==
                 "CYFR_HOST_API_URL=#{inspect(bad)} is not an http or https URL with a host " <>
                   "name or IPv4 address and no path (the address a worker service reaches " <>
                   "this server's host API at, such as http://cyfr:4300)."
      end

      assert {:ok, %{url: "http://172.16.231.2:4300"}} =
               RuntimeConfig.resolve_host_api(
                 env(%{"CYFR_HOST_API_URL" => "http://172.16.231.2:4300"})
               )
    end

    test "an IPv4 or IPv6 address and a port from 1 to 65535" do
      assert {:ok, %{bind: {0, 0, 0, 0}, port: 4301}} =
               RuntimeConfig.resolve_host_api(
                 env(%{"CYFR_HOST_API_BIND" => "0.0.0.0", "CYFR_HOST_API_PORT" => "4301"})
               )

      assert {:ok, %{bind: {0, 0, 0, 0, 0, 0, 0, 1}}} =
               RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_BIND" => "::1"}))
    end

    test "a value that is not an address, or not a port, refuses the boot naming it" do
      for bad <- ["cyfr", "127.0.0.1:4300", "256.1.1.1"] do
        assert {:error, message} =
                 RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_BIND" => bad}))

        assert message =~ "CYFR_HOST_API_BIND"
      end

      for bad <- ["0", "65536", "-1", "4300x", "port"] do
        assert {:error, message} =
                 RuntimeConfig.resolve_host_api(env(%{"CYFR_HOST_API_PORT" => bad}))

        assert message =~ "CYFR_HOST_API_PORT"
      end
    end
  end

  describe "resolve_locus_builds/1 — the builds role, from its key, beside the backends" do
    @key_hex String.duplicate("0f", 32)

    test "no key => no builds: this server builds nothing, whatever the backends URL" do
      assert {:ok, nil} = RuntimeConfig.resolve_locus_builds(env(%{}))

      assert {:ok, nil} =
               RuntimeConfig.resolve_locus_builds(
                 env(%{
                   "CYFR_LOCUS_BACKENDS_URL" => "http://locus:4101",
                   "CYFR_LOCUS_BUILDS_KEY" => ""
                 })
               )
    end

    test "a 64-digit key => the backends' host at the builds role's port, and the key's 32 bytes" do
      port = Prima.LocusRoles.role!(:builds).port

      for {backends, builds} <- [
            {"http://locus:4101/", "http://locus:#{port}"},
            {"http://172.16.240.130:4101", "http://172.16.240.130:#{port}"},
            {"https://locus.example.net", "https://locus.example.net:#{port}"}
          ] do
        assert {:ok, %{url: ^builds, key: key}} =
                 RuntimeConfig.resolve_locus_builds(
                   env(%{
                     "CYFR_LOCUS_BACKENDS_URL" => backends,
                     "CYFR_LOCUS_BUILDS_KEY" => String.upcase(@key_hex)
                   })
                 ),
               backends

        assert key == :binary.copy(<<0x0F>>, 32)
      end
    end

    test "a backends URL naming an IPv6 address without brackets refuses the boot" do
      assert {:error, message} =
               RuntimeConfig.resolve_locus_builds(
                 env(%{
                   "CYFR_LOCUS_BACKENDS_URL" => "http://2001:db8::1",
                   "CYFR_LOCUS_BUILDS_KEY" => @key_hex
                 })
               )

      assert message ==
               ~s(CYFR_LOCUS_BACKENDS_URL="http://2001:db8::1" must be an http or https URL ) <>
                 "with a host name, an IPv4 address or an IPv6 address in brackets, and no path."
    end

    test "the key without the backends URL refuses the boot, naming it and never the key" do
      assert {:error, message} =
               RuntimeConfig.resolve_locus_builds(env(%{"CYFR_LOCUS_BUILDS_KEY" => @key_hex}))

      assert message =~ "CYFR_LOCUS_BACKENDS_URL is not"
      refute message =~ @key_hex
    end

    test "a key of another form, or a malformed backends URL, refuses the boot and never echoes the key" do
      for bad <- ["short", @key_hex <> "0", String.replace(@key_hex, "0", "g")] do
        assert {:error, message} =
                 RuntimeConfig.resolve_locus_builds(
                   env(%{
                     "CYFR_LOCUS_BACKENDS_URL" => "http://locus:4101",
                     "CYFR_LOCUS_BUILDS_KEY" => bad
                   })
                 )

        assert message =~ "CYFR_LOCUS_BUILDS_KEY"
        refute message =~ bad
      end

      assert {:error, message} =
               RuntimeConfig.resolve_locus_builds(
                 env(%{
                   "CYFR_LOCUS_BACKENDS_URL" => "locus:4101",
                   "CYFR_LOCUS_BUILDS_KEY" => @key_hex
                 })
               )

      assert message =~ "CYFR_LOCUS_BACKENDS_URL"
      refute message =~ @key_hex
    end
  end

  describe "resolve_link_secret/1, as tests/fixtures/link.json holds it" do
    # The link service and `cyfr access link on` (apps/codex/internal/link's
    # ValidSecret) take and refuse every row alike.
    test "takes each of the vectors' secrets and refuses each other form, or none set, " <>
           "without quoting it" do
      vectors = link_vectors()
      assert [_ | _] = vectors["secrets"]
      assert [_ | _] = vectors["secret_refusals"]

      for %{"text" => secret} <- vectors["secrets"],
          do: assert(RuntimeConfig.resolve_link_secret(secret) == {:ok, secret}, secret)

      for bad <- [nil | for(%{"text" => text} <- vectors["secret_refusals"], do: text)] do
        assert {:error, sentence} = RuntimeConfig.resolve_link_secret(bad), inspect(bad)
        assert sentence =~ "CYFR_LINK_SECRET"
        refute is_binary(bad) and String.trim(bad) != "" and sentence =~ bad
      end
    end
  end

  describe "resolve_access/1, as tests/fixtures/access.json holds it" do
    # The access engine (apps/codex/internal/access) reads the same file and
    # agrees with every answer here.
    @access_vectors Path.expand("../../../../tests/fixtures/access.json", __DIR__)

    defp access_vectors, do: @access_vectors |> File.read!() |> Jason.decode!()

    defp access_input(%{"file" => file, "process" => process, "release?" => release?}),
      do: %{file: file, process: process, release?: release?}

    # A result in the vector file's shape.
    defp access_json({:ok, access}) do
      listener = fn
        :none -> "none"
        {address, port} -> [address, port]
      end

      trust =
        case access.trust do
          :none -> "none"
          {:cidrs, cidrs} -> %{"cidrs" => cidrs}
          {:hops, hops} -> %{"hops" => hops}
        end

      assert Map.keys(access) |> Enum.sort() ==
               ~w(assertion browser browser_address canonical digest exposure head hsts listeners trust)a

      assert Map.keys(access.listeners) |> Enum.sort() == ~w(loopback proxy published tunnel)a

      %{
        "access" => %{
          "browser" => Atom.to_string(access.browser),
          "exposure" => Atom.to_string(access.exposure),
          "head" => access.head,
          "canonical" => access.canonical,
          "digest" => access.digest,
          "browser_address" => access.browser_address || "none",
          "listeners" => %{
            "loopback" => listener.(access.listeners.loopback),
            "proxy" => listener.(access.listeners.proxy),
            "published" => listener.(access.listeners.published),
            "tunnel" =>
              if(access.listeners.tunnel == :none, do: "none", else: access.listeners.tunnel)
          },
          "trust" => trust,
          "hsts" => Atom.to_string(access.hsts),
          "assertion" => Atom.to_string(access.assertion)
        }
      }
    end

    defp access_json({:error, %{code: code, class: class, payload: payload} = refusal}) do
      assert map_size(refusal) == 3

      %{
        "refusal" => %{
          "code" => Atom.to_string(code),
          "class" => Atom.to_string(class),
          "payload" => Map.new(payload, fn {key, value} -> {Atom.to_string(key), value} end),
          "sentence" => Prima.Refusal.message({code, payload})
        }
      }
    end

    test "every boot vector resolves to its answer, refusals to their code, class, payload and sentence" do
      boot = access_vectors()["boot"]
      assert boot != []

      for vector <- boot do
        expected = Map.take(vector, ["access", "refusal"])
        assert map_size(expected) == 1, vector["name"]

        assert access_json(RuntimeConfig.resolve_access(access_input(vector["input"]))) ==
                 expected,
               vector["name"]
      end

      codes = for %{"refusal" => %{"code" => code}} <- boot, uniq: true, do: code

      # Every boot refusal the access resolver makes, and the malformed
      # setting, is among the vectors.
      assert Enum.sort(codes) ==
               Enum.sort(~w(access_source_conflict access_assertion_from_file access_missing
                            access_unknown_browser access_none_mismatch access_tailnet_host_invalid
                            access_tailnet_node_invalid access_domain_host_invalid
                            access_public_url_mismatch access_key_outside_browser
                            access_bind_not_loopback access_setting_invalid
                            access_proxy_trust_missing))
    end

    # A .env's own read: on an ordinary machine the boot's access settings,
    # then the CYFR's description's addresses (`instance_addresses/5`), as
    # the access engine reads them; on a hosting machine, whose release
    # reads no CYFR from its environment, the access settings alone.
    test "every .env's own read holds its head or its refusal, on an ordinary and a hosting machine" do
      heads = access_vectors()["heads"]
      hosting = Enum.filter(heads, &(&1["env"]["CYFR_ENTERPRISE"] == "on"))
      assert hosting != [] and length(hosting) < length(heads)

      for %{"env" => env} = vector <- heads do
        hosting? = env["CYFR_ENTERPRISE"] == "on"

        result =
          with {:ok, access} <-
                 RuntimeConfig.resolve_access(%{file: env, process: env, release?: true}),
               {:ok, _addresses} <-
                 if(hosting?,
                   do: {:ok, :none},
                   else:
                     RuntimeConfig.instance_addresses(
                       access.browser,
                       access.browser_address,
                       env["CYFR_LINK_PUBLIC"],
                       elem(access.listeners.loopback, 1),
                       true
                     )
                 ) do
            %{"head" => access.head}
          else
            {:error, refusal} -> access_json({:error, refusal})
          end

        assert result == Map.take(vector, ["head", "refusal"]), vector["name"]
      end
    end

    test "the canonical bytes and digest of every derived head are these" do
      derive = access_vectors()["derive"]
      heads = for %{"head" => head} = vector <- derive, do: {head, vector}
      assert heads != []

      for {head, vector} <- heads do
        assert RuntimeConfig.access_digest(head) ==
                 %{canonical: vector["canonical"], digest: vector["digest"]},
               vector["name"]

        assert {:ok, digest} = Prima.JCS.hash(head)
        assert digest == vector["digest"]
        refute vector["canonical"] =~ "null"
      end

      # Every refused derivation is a row of the refusal table, of its class.
      refused = for %{"refusal" => refusal} = vector <- derive, do: {refusal, vector["name"]}
      assert refused != []

      for {%{"code" => code, "class" => class, "payload" => payload}, name} <- refused do
        reason =
          {String.to_existing_atom(code),
           Map.new(payload, fn {key, value} -> {String.to_existing_atom(key), value} end)}

        assert %Prima.Refusal{class: refused_class, message: message} =
                 Prima.Refusal.classify(reason)

        assert Atom.to_string(refused_class) == class, name
        assert message != Prima.Refusal.unconfirmed(), name
      end

      # Each derived head is its own: a change of port, email or node
      # gives a new digest.
      digests = for {_head, vector} <- heads, do: vector["digest"]
      assert Enum.uniq(digests) == digests
    end

    test "the compose selection of a head" do
      profiles = access_vectors()["profiles"]
      assert profiles != []

      for %{"browser" => browser, "link" => link?, "profiles" => expected} = vector <- profiles do
        assert RuntimeConfig.access_profiles(browser, link?) == expected, inspect(vector)
      end
    end

    test "the names a browser address is written with" do
      names = access_vectors()["names"]

      for {section, check} <- [
            {"tailnet_names", &RuntimeConfig.tailnet_name?/1},
            {"node_ids", &RuntimeConfig.tailnet_node_id?/1},
            {"domains", &RuntimeConfig.public_domain?/1},
            {"proxy_hosts", &RuntimeConfig.proxy_host?/1}
          ] do
        cases = names[section]
        assert Enum.any?(cases, & &1["valid"]) and Enum.any?(cases, &(not &1["valid"])), section

        for %{"value" => value, "valid" => valid, "why" => why} <- cases do
          assert check.(value) == valid, "#{section} #{inspect(value)} (#{why})"
        end
      end
    end

    # The retired access setting is no input: the resolver handed it alone
    # answers as for no setting (a real boot refuses the name first, by the
    # roster's rule: runtime_config_wiring_test).
    test "the retired CYFR_ACCESS is read as no setting" do
      env = %{"CYFR_ACCESS" => "local"}

      assert {:error, %{code: :access_missing, class: :setup_required, payload: %{}}} =
               RuntimeConfig.resolve_access(%{file: env, process: env, release?: true})
    end

    test "a dev or test run without a kind is none, and a release without one is refused" do
      assert {:ok, %{browser: :none, exposure: :private, assertion: :absent}} =
               RuntimeConfig.resolve_access(%{file: nil, process: %{}, release?: false})

      assert {:error, %{code: :access_missing, class: :setup_required, payload: %{}}} =
               RuntimeConfig.resolve_access(%{file: nil, process: %{}, release?: true})
    end

    test "with no .env read, the process alone decides and no source rule applies" do
      process = %{
        "CYFR_BROWSER" => "none",
        "CYFR_BIND_ADDRESS" => "172.16.230.2",
        "CYFR_LOCAL_INGRESS_ASSERTED" => "true"
      }

      assert {:ok, %{assertion: :process, listeners: %{loopback: {"172.16.230.2", 4000}}}} =
               RuntimeConfig.resolve_access(%{file: nil, process: process, release?: true})

      # The same assignment read from .env is refused, whatever its value.
      for value <- ["true", "false", ""] do
        assert {:error, %{code: :access_assertion_from_file}} =
                 RuntimeConfig.resolve_access(%{
                   file: %{"CYFR_LOCAL_INGRESS_ASSERTED" => value},
                   process: process,
                   release?: true
                 })
      end
    end
  end

  describe "instance_addresses/5" do
    # Proxy with no browser address of the machine's own is a hosting
    # machine's: a CYFR's description refuses it, before its link key.
    test "refuses proxy with no browser address, naming the command that gives it one" do
      for link <- [nil, String.duplicate("ab", 32)] do
        assert {:error, %{code: code, class: :invalid_argument, payload: payload}} =
                 RuntimeConfig.instance_addresses(:proxy, nil, link, 4000, true)

        assert {code, payload} ==
                 {:access_domain_host_invalid, %{browser: "proxy", host: "localhost"}}

        assert Prima.Refusal.message({code, payload}) =~
                 "Run `cyfr access browser proxy --domain <your domain>`."
      end

      assert {:ok, %{browser: {:proxy, "https://cyfr.example.com"}, private: "http://" <> _}} =
               RuntimeConfig.instance_addresses(
                 :proxy,
                 "https://cyfr.example.com",
                 String.duplicate("ab", 32),
                 4000,
                 true
               )
    end
  end

  describe "resolve_link/3, as tests/fixtures/link.json holds it" do
    # The access engine (apps/codex/internal/link) derives every row alike.
    @link_vectors Path.expand("../../../../tests/fixtures/link.json", __DIR__)

    defp link_vectors, do: @link_vectors |> File.read!() |> Jason.decode!()

    test "every tunnel key's public half gives its private name and address" do
      names = link_vectors()["names"]
      assert length(names) >= 3

      for %{"key" => key, "public" => public, "name" => name, "port" => port} = row <- names do
        # The public half is the X25519 public key of the private half.
        ["privkey:" <> private, "psk:" <> psk] = String.split(key, ",")
        assert byte_size(Base.decode16!(psk, case: :lower)) == 32
        private = Base.decode16!(private, case: :lower)
        assert {pub, ^private} = :crypto.generate_key(:ecdh, :x25519, private)
        assert Base.encode16(pub, case: :lower) == public, row["why"]

        assert RuntimeConfig.private_name(pub) == name, row["why"]
        assert RuntimeConfig.resolve_link(public, port, true) == {:ok, row["address"]}, row["why"]
      end
    end

    test "a value that is not a public key refuses the boot, and none refuses a release" do
      for %{"value" => value, "why" => why} <- link_vectors()["refused"] do
        assert {:error, %{code: :access_link_invalid, class: :invalid_argument, payload: %{}}} =
                 RuntimeConfig.resolve_link(value, 4000, true),
               why
      end

      for absent <- [nil, "", "  "] do
        assert {:error, %{code: :access_link_missing, class: :setup_required, payload: %{}}} =
                 RuntimeConfig.resolve_link(absent, 4000, true)

        # A development or test boot takes the development key's: the
        # first row's.
        [first | _] = link_vectors()["names"]
        assert {:ok, address} = RuntimeConfig.resolve_link(absent, first["port"], false)
        assert address == first["address"]
      end
    end
  end

  describe "resolve_access/1's input rules" do
    defp resolve(process) do
      RuntimeConfig.resolve_access(%{file: nil, process: process, release?: true})
    end

    @domain %{
      "CYFR_BROWSER" => "domain",
      "CYFR_HOST" => "cyfr.example.com",
      "CYFR_PUBLIC_URL" => "https://cyfr.example.com"
    }

    @tailnet %{
      "CYFR_BROWSER" => "tailnet",
      "CYFR_HOST" => "cyfr.tail1a2b3c.ts.net",
      "CYFR_TAILNET_NODE_ID" => "nAbc123XYZ1CNTRL",
      "CYFR_PUBLIC_URL" => "https://cyfr.tail1a2b3c.ts.net"
    }

    @proxy %{@domain | "CYFR_BROWSER" => "proxy"}

    test "a value that is not UTF-8 is refused by its name, never a crash" do
      for key <- ~w(CADDY_ACME_EMAIL CYFR_HOST CYFR_BROWSER CYFR_PORT CYFR_PROXY_PUBLISH) do
        assert {:error,
                %{
                  code: :access_setting_invalid,
                  class: :invalid_argument,
                  payload: %{key: ^key} = payload
                }} =
                 resolve(Map.put(@domain, key, "a" <> <<255>>)),
               key

        refute Map.has_key?(payload, :value), key
        assert String.valid?(Prima.Refusal.message({:access_setting_invalid, payload}))
      end

      # The file's own read is held to the same rule.
      assert {:error, %{code: :access_setting_invalid, payload: %{key: "CYFR_HOST"}}} =
               RuntimeConfig.resolve_access(%{
                 file: %{"CYFR_HOST" => <<255>>},
                 process: %{"CYFR_BROWSER" => "none", "CYFR_HOST" => <<255>>},
                 release?: true
               })
    end

    test "proxy publishes its proxy listener on the loopback; proxy and domain are public, none and tailnet private" do
      assert {:ok,
              %{
                browser: :proxy,
                exposure: :public,
                listeners: %{
                  loopback: {"127.0.0.1", 4000},
                  proxy: {"127.0.0.1", 4001},
                  published: {"127.0.0.1", 4001}
                },
                trust: {:hops, 1},
                head: %{"publish" => "127.0.0.1:4001", "profiles" => []}
              }} = resolve(Map.put(@proxy, "CYFR_TRUSTED_PROXY_HOPS", "1"))

      assert {:ok,
              %{listeners: %{published: {"127.0.0.2", 4000}}, trust: {:cidrs, ["172.16.230.1"]}}} =
               resolve(
                 Map.merge(@proxy, %{
                   "CYFR_PROXY_PUBLISH" => "127.0.0.2:4000",
                   "CYFR_TRUSTED_PROXY_CIDRS" => "172.16.230.1"
                 })
               )

      # The publication is an IPv4 loopback address alone.
      for value <- ["[::1]:4002", "0.0.0.0:4002", "localhost:4002", "127.0.0.1"] do
        assert {:error,
                %{
                  code: :access_setting_invalid,
                  payload: %{key: "CYFR_PROXY_PUBLISH", value: ^value} = payload
                }} =
                 resolve(
                   Map.merge(@proxy, %{
                     "CYFR_PROXY_PUBLISH" => value,
                     "CYFR_TRUSTED_PROXY_HOPS" => "1"
                   })
                 ),
               value

        assert map_size(payload) == 2, value
      end

      for {process, browser, exposure} <- [
            {%{"CYFR_BROWSER" => "none"}, :none, :private},
            {@tailnet, :tailnet, :private},
            {@domain, :domain, :public}
          ] do
        assert {:ok,
                %{browser: ^browser, exposure: ^exposure, listeners: %{published: :none}} = access} =
                 resolve(process)

        refute Map.has_key?(access.head, "publish"), inspect(browser)
      end
    end

    test "proxy refuses a trust left unstated; tailnet and domain take the default hops" do
      assert {:error, %{code: :access_proxy_trust_missing, class: :setup_required, payload: %{}}} =
               resolve(@proxy)

      for process <- [@tailnet, @domain] do
        assert {:ok, %{trust: {:hops, 1}}} = resolve(process), process["CYFR_BROWSER"]
      end
    end

    test "CYFR_PROXY_PUBLISH is refused with every other kind, and at the loopback listener's own" do
      for process <- [%{"CYFR_BROWSER" => "none"}, @tailnet, @domain] do
        browser = process["CYFR_BROWSER"]

        assert {:error,
                %{
                  code: :access_key_outside_browser,
                  class: :invalid_argument,
                  payload: %{key: "CYFR_PROXY_PUBLISH", browser: ^browser, needs: "proxy"}
                }} = resolve(Map.put(process, "CYFR_PROXY_PUBLISH", "127.0.0.1:4001"))
      end

      assert {:error,
              %{
                code: :access_setting_invalid,
                payload: %{key: "CYFR_PROXY_PUBLISH", value: "127.0.0.1:4000", port: "4000"}
              }} =
               resolve(
                 Map.merge(@proxy, %{
                   "CYFR_PROXY_PUBLISH" => "127.0.0.1:4000",
                   "CYFR_TRUSTED_PROXY_HOPS" => "1"
                 })
               )
    end
  end

  describe "crypto_keyring/2" do
    defp keyring_json(keys, primary) do
      Jason.encode!(%{
        "primary" => primary,
        "keys" => Map.new(keys, fn {label, bytes} -> {label, Base.encode64(bytes)} end)
      })
    end

    defp material(seed), do: :crypto.hash(:sha256, seed)

    defp keyring(json),
      do: RuntimeConfig.crypto_keyring(env(%{"CYFR_CRYPTO_KEYRING" => json}), true)

    test "unset, a production boot is refused naming the setting; a development one keeps its own" do
      for unset <- [nil, ""] do
        assert {:error, message} =
                 RuntimeConfig.crypto_keyring(env(%{"CYFR_CRYPTO_KEYRING" => unset}), true)

        assert message =~ "CYFR_CRYPTO_KEYRING is not set"
        assert message =~ "`cyfr up` writes one into each new .env"

        assert {:ok, nil} =
                 RuntimeConfig.crypto_keyring(env(%{"CYFR_CRYPTO_KEYRING" => unset}), false)
      end
    end

    test "accepts a well-formed keyring" do
      json = keyring_json(%{"k1" => material("a"), "k2" => material("b")}, "k2")

      assert {:ok, %{primary: "k2", keys: keys}} = keyring(json)
      assert keys == %{"k1" => material("a"), "k2" => material("b")}
    end

    test "refuses the same material under two labels — a rotation that is not one" do
      # The derived key is a function of the material and the purpose, never
      # the label, so these two labels are one key with two names.
      # Re-encrypting onto "new" would leave every row under the key it
      # already had while the rotation audit reported success.
      shared = material("same")
      json = keyring_json(%{"old" => shared, "new" => shared}, "new")

      assert {:error, message} = keyring(json)
      assert message =~ "reuses the same key material"
    end

    test "refuses a label the envelope's one length byte cannot describe" do
      json = keyring_json(%{String.duplicate("x", 256) => material("a")}, "k")

      assert {:error, message} = keyring(json)
      assert message =~ "labels must be 1..255 bytes"
    end

    test "refuses an empty label — it decrypts but reads as unknown to the rotation audit" do
      # An empty `primary` is the outer shape guard's; this is a valid
      # primary alongside an empty-labelled key, which
      # `Sanctum.Cipher.envelope/1` (llen > 0) cannot classify.
      json = keyring_json(%{"k" => material("a"), "" => material("b")}, "k")

      assert {:error, message} = keyring(json)
      assert message =~ "a label in CYFR_CRYPTO_KEYRING's keys is empty"
    end

    test "refuses short material and a primary that names no key" do
      short = Jason.encode!(%{"primary" => "k", "keys" => %{"k" => Base.encode64("tooshort")}})
      assert {:error, message} = keyring(short)
      assert message =~ "must be base64 of at least 32 bytes"

      orphan = keyring_json(%{"k" => material("a")}, "absent")
      assert {:error, message} = keyring(orphan)
      assert message =~ "primary must name an entry in its keys"
    end

    # An operator's slip puts a key where its label belongs: the refusal
    # says so by place and rule and shows nothing of the ring.
    test "a primary holding a key instead of its label is refused without the key" do
      key = Base.encode64(material("a"))
      assert {:error, message} = keyring(~s({"primary":"#{key}","keys":{"k1":"#{key}"}}))
      assert message =~ "primary must name an entry in its keys"
      refute message =~ key
    end

    test "no refusal shows a label or a value of the ring" do
      long = String.duplicate("L", 256)

      for {keys, primary} <- [
            {%{"label-one" => material("a"), "label-two" => material("a")}, "label-two"},
            {%{long => material("a")}, long},
            {%{"label-one" => binary_part(material("a"), 0, 31)}, "label-one"},
            {%{"label-one" => material("a")}, "label-absent"}
          ] do
        assert {:error, message} = keyring(keyring_json(keys, primary))

        for shown <- [primary | Map.keys(keys)] ++ Enum.map(Map.values(keys), &Base.encode64/1) do
          refute message =~ shown
        end
      end
    end

    test "refuses a value that is not the JSON form, never quoting it" do
      for value <- ["not-a-keyring", ~s({"primary":"k"}), ~s({"primary":"k","keys":{"k":7}})] do
        assert {:error, message} = keyring(value)
        assert message =~ "CYFR_CRYPTO_KEYRING"
        refute String.contains?(message, value)
      end
    end
  end
end
