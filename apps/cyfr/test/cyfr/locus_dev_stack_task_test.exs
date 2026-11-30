# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Mix.Tasks.Cyfr.Locus.DevStackTest do
  @moduledoc """
  `mix cyfr.locus.dev_stack` derives CYFR's settings for the source
  development stack from its compose declarations, reads `.env` and the
  environment as a mix boot does, provisions into `.env` what nothing
  sets, and answers the server's settings and the services' keys (the
  runtime's checked against `tests/fixtures/worker_auth.json`), or
  Prism's port; a setting that disagrees with the declarations is
  refused by name, and nothing is written when anything is refused. The
  server's registry, OCI registry and account service are the local
  cyfr.run's whatever `.env` says, and the settings refuse until both of
  its names resolve to 127.0.0.1 and its certificate authority is in the
  operating system's trust store. It also says whether the dev database
  the checkout configures is yet to be made.

  The working directory, the shell, the variables and the resolver's
  lookup are node-wide, so this module runs alone and restores them. The
  names resolve here through the resolver's own hosts table alone, never
  the machine's hosts file, and the trusted authority is one the operating
  system's store already holds.
  """

  use ExUnit.Case, async: false

  import Bitwise

  alias Mix.Tasks.Cyfr.Locus.DevStack

  @fixture Path.expand("../../../../tests/fixtures/worker_auth.json", __DIR__)
  @external_resource @fixture
  @vectors @fixture |> File.read!() |> Jason.decode!()

  @server ~w(CYFR_PORT CYFR_PROXY_PORT CYFR_LOCUS_RUNTIME_WORKERS CYFR_HOST_API_BIND CYFR_HOST_API_PORT
             CYFR_LOCUS_BACKENDS_URL CYFR_PRIVATE_EGRESS_TARGETS)
  @provisioned ~w(CYFR_SETUP_TOKEN CYFR_LOCUS_RUNTIME_ROOT CYFR_LOCUS_BACKENDS_KEY
                  CYFR_LOCUS_BUILDS_KEY)
  @registry_names ~w(CYFR_REGISTRY_URL CYFR_DIRECTORY_URL CYFR_OCI_REGISTRY_URL)
  @database_names ~w(CYFR_DATA_PATH CYFR_DATABASE_PATH CYFR_DATABASE_URL)
  @names ["RELEASE_ROOT", "CYFR_HOST_API_URL", "CYFR_BIND_ADDRESS", "CYFR_BROWSER"] ++
           @server ++ @provisioned ++ @registry_names ++ @database_names
  @domain "cyfr.test"
  @hosts [~c"cyfr.test", ~c"registry.cyfr.test"]

  @setup_token String.duplicate("5e", 32)
  @backends_key String.duplicate("b1", 32)
  @builds_key String.duplicate("c2", 32)

  # A directory of the test's own under the partition's TMPDIR: ExUnit's
  # tmp_dir is the checkout's tmp/<module>/<test>, which two adapters run
  # in one checkout would share and delete under each other.
  setup do
    shell = Mix.shell()
    cwd = File.cwd!()
    saved = Map.new(@names, &{&1, System.get_env(&1)})
    lookup = :inet_db.res_option(:lookup)
    hosts_file = :inet_db.res_option(:hosts_file)

    dir =
      Path.join(
        System.tmp_dir!(),
        "dev_stack_task_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      File.cd!(cwd)
      File.rm_rf!(dir)
      Mix.shell(shell)

      for address <- [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}, {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}],
          do: :inet_db.del_host(address)

      :inet_db.set_hosts_file(hosts_file)
      :inet_db.set_lookup(lookup)

      for {name, value} <- saved,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Mix.shell(Mix.Shell.Process)
    Enum.each(@names, &System.delete_env/1)
    File.mkdir_p!(dir)
    File.cd!(dir)
    File.write!(".env.example", "CYFR_PORT=4000\n")
    File.write!("stack.json", Jason.encode!(declarations()))
    {:ok, dir: dir}
  end

  # The local cyfr.run's names on this machine's loopback, as a hosts entry
  # maps them, in the resolver's own table, the one it reads.
  defp resolving do
    :inet_db.set_lookup([:file])
    :inet_db.set_hosts_file(~c"/dev/null")
    :inet_db.add_host({127, 0, 0, 1}, @hosts)
  end

  defp pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  # docker-compose.dev.yml as `docker compose config --format json`
  # resolves it, its values the test's own, and the fields the task reads
  # among the rest.
  defp declarations do
    %{
      "name" => "cyfr-dev-0123456789",
      "x-prism" => "127.0.0.1:4555",
      "x-prism-proxy" => "4556",
      "services" => %{
        "locus" => %{
          "image" => "cyfr-locus:in-0123456789abcdef0123",
          "network_mode" => "service:locus-guard",
          "environment" => %{
            "LOCUS_RUNTIME_SERVICE_ID" => service(),
            "LOCUS_RUNTIME_HOST_API_URL" => "http://172.16.250.1:4566",
            "LOCUS_RUNTIME_KEY" => ""
          }
        },
        "locus-guard" => %{
          "image" => "cyfr-locus:in-0123456789abcdef0123",
          "expose" => ["4100", "4101", "4200"],
          "networks" => %{"locus" => %{"aliases" => ["locus"], "ipv4_address" => "172.16.250.2"}},
          "ports" => [
            %{
              "mode" => "ingress",
              "host_ip" => "127.0.0.1",
              "target" => 4200,
              "published" => "4565",
              "protocol" => "tcp"
            }
          ]
        }
      }
    }
  end

  defp server_lines do
    [
      "server CYFR_PORT=4555",
      "server CYFR_PROXY_PORT=4556",
      "server CYFR_LOCUS_RUNTIME_WORKERS=#{service()}=http://127.0.0.1:4565",
      "server CYFR_HOST_API_BIND=172.16.250.1",
      "server CYFR_HOST_API_PORT=4566",
      "server CYFR_LOCUS_BACKENDS_URL=http://172.16.250.2:4101",
      "server CYFR_PRIVATE_EGRESS_TARGETS=172.16.250.2,cyfr.test,registry.cyfr.test",
      "server CYFR_REGISTRY_URL=cyfr.test",
      "server CYFR_OCI_REGISTRY_URL=registry.cyfr.test",
      "server CYFR_DIRECTORY_URL=https://cyfr.test"
    ]
  end

  defp service, do: @vectors["service"]
  defp root, do: @vectors["root_hex"]

  # tests/fixtures/link.json's first tunnel key, and the private address it
  # gives Prism's port.
  @link_vector Path.expand("../../../../tests/fixtures/link.json", __DIR__)
               |> File.read!()
               |> Jason.decode!()
               |> Map.fetch!("names")
               |> hd()

  defp private_address, do: "http://#{@link_vector["name"]}.localhost:4555"

  defp complete,
    do: """
    CYFR_SETUP_TOKEN=#{@setup_token}
    CYFR_LOCUS_RUNTIME_ROOT=#{root()}
    CYFR_LOCUS_BACKENDS_KEY=#{@backends_key}
    CYFR_LOCUS_BUILDS_KEY=#{@builds_key}
    CYFR_LINK_KEY=#{@link_vector["key"]}
    CYFR_LINK_PUBLIC=#{@link_vector["public"]}
    """

  # The server's settings and the services' keys, the builds key the
  # server's too.
  defp answered(backends \\ @backends_key, builds \\ @builds_key) do
    ["address " <> private_address()] ++
      server_lines() ++
      [
        "server CYFR_LOCUS_BUILDS_KEY=" <> builds,
        "compose LOCUS_RUNTIME_KEY=" <> @vectors["keys"]["worker_hex"],
        "compose CYFR_LOCUS_BACKENDS_KEY=" <> backends,
        "compose CYFR_LOCUS_BUILDS_KEY=" <> builds
      ]
  end

  defp settings!, do: DevStack.run(["settings", "stack.json", @domain, "root.crt"])

  defp answers do
    receive do
      {:mix_shell, :info, [line]} -> [line | answers()]
    after
      0 -> []
    end
  end

  defp refused(message, run \\ &settings!/0) do
    before = File.read(".env")
    error = assert_raise Mix.Error, run
    assert Exception.message(error) =~ message
    assert answers() == []
    assert File.read(".env") == before, ".env changed on a refusal"
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  describe "settings" do
    # The names resolve, and the authority is trusted, unless a test says
    # otherwise. Only these tests replace the resolver's table: the
    # database tests reach their server by name.
    setup do
      resolving()
      [{:cert, der, _} | _] = :public_key.cacerts_get()
      File.write!("root.crt", pem(der))
      :ok
    end

    test "derives CYFR's settings from the declarations and answers each service's key" do
      File.write!(".env", complete())
      settings!()
      assert answers() == answered()
      assert File.read!(".env") == complete()
    end

    test "provisions every missing name into a new .env, mode 0600, as cyfr init mints keys" do
      settings!()

      assert [
               "wrote CYFR_SETUP_TOKEN CYFR_LOCUS_RUNTIME_ROOT CYFR_LOCUS_BACKENDS_KEY " <>
                 "CYFR_LINK_KEY CYFR_LINK_PUBLIC",
               "address " <> address,
               "setup " <> setup_link
               | rest
             ] = answers()

      assert mode(".env") == 0o600

      assert [
               "CYFR_SETUP_TOKEN=" <> setup_token,
               "CYFR_LOCUS_RUNTIME_ROOT=" <> minted_root,
               "CYFR_LOCUS_BACKENDS_KEY=" <> backends,
               "CYFR_LINK_KEY=privkey:" <> link_key,
               "CYFR_LINK_PUBLIC=" <> public,
               ""
             ] = String.split(File.read!(".env"), "\n")

      # The tunnel key as `cyfr init` mints it: the public half is the
      # private half's, and the address is its private name on Prism's port.
      [private, "psk:" <> psk] = String.split(link_key, ",")
      private = Base.decode16!(private, case: :lower)
      assert {pub, ^private} = :crypto.generate_key(:ecdh, :x25519, private)
      assert Base.encode16(pub, case: :lower) == public
      assert psk =~ ~r/\A[0-9a-f]{64}\z/ and psk != String.duplicate("0", 64)

      assert address ==
               "http://#{Cyfr.RuntimeConfig.private_name(pub)}.localhost:4555"

      assert String.starts_with?(setup_link, address <> "/setup#")
      link_token = String.replace_prefix(setup_link, address <> "/setup#", "")

      # Every other mix boot of the checkout reads this .env alone, and
      # accepts it: no builds key without the backends URL.
      file = Cyfr.EnvFiles.source!([".env"], side_effect: false)
      assert {:ok, nil} = Cyfr.RuntimeConfig.resolve_locus_builds(&Map.get(file, &1))

      # The builds key, which a boot refuses without the backends URL, is
      # the run's alone, the server's as the builds role's.
      "server CYFR_LOCUS_BUILDS_KEY=" <> builds = Enum.at(rest, length(server_lines()))

      # The setup token as `cyfr init` mints it, which the boot accepts, in
      # the link printed once, as `cyfr init` prints it.
      assert link_token == setup_token
      assert Prima.Device.setup_token?(setup_token)

      for key <- [setup_token, minted_root, backends, builds],
          do: assert(key =~ ~r/\A[0-9a-f]{64}\z/)

      assert Enum.uniq([setup_token, minted_root, backends, builds]) |> length() == 4

      {:ok, runtime_key} =
        Prima.WorkerAuth.worker_key(Base.decode16!(minted_root, case: :lower), service())

      assert rest ==
               server_lines() ++
                 [
                   "server CYFR_LOCUS_BUILDS_KEY=" <> builds,
                   "compose LOCUS_RUNTIME_KEY=" <> Base.encode16(runtime_key, case: :lower),
                   "compose CYFR_LOCUS_BACKENDS_KEY=" <> backends,
                   "compose CYFR_LOCUS_BUILDS_KEY=" <> builds
                 ]

      # A second run keeps every value it wrote, writes nothing and prints
      # no link; the builds key is minted afresh.
      written = File.read!(".env")
      settings!()
      again = answers()
      refute Enum.any?(again, &String.starts_with?(&1, "setup "))
      assert hd(again) == "address " <> address
      assert Enum.take(tl(again), length(server_lines())) == server_lines()
      refute ("server CYFR_LOCUS_BUILDS_KEY=" <> builds) in again
      assert ("compose CYFR_LOCUS_BACKENDS_KEY=" <> backends) in again
      assert File.read!(".env") == written
    end

    test "keeps what .env or the environment sets, adding only what is missing" do
      kept = "CYFR_LOCUS_RUNTIME_ROOT = #{root()} # the stack's root"
      File.write!(".env", "# mine\n" <> kept)
      File.chmod!(".env", 0o644)
      System.put_env("CYFR_SETUP_TOKEN", " " <> @setup_token <> " ")
      settings!()

      assert hd(answers()) ==
               "wrote CYFR_LOCUS_BACKENDS_KEY CYFR_LINK_KEY CYFR_LINK_PUBLIC"

      assert mode(".env") == 0o600

      assert [
               "# mine",
               ^kept,
               "CYFR_LOCUS_BACKENDS_KEY=" <> _,
               "CYFR_LINK_KEY=" <> _,
               "CYFR_LINK_PUBLIC=" <> _,
               ""
             ] = String.split(File.read!(".env"), "\n")

      # A value only the environment sets, or one .env sets empty and
      # again later, is kept as the boot reads it.
      File.write!(
        ".env",
        String.replace(
          complete(),
          "CYFR_LOCUS_BUILDS_KEY=",
          "CYFR_LOCUS_BUILDS_KEY=\nCYFR_LOCUS_BUILDS_KEY="
        )
      )

      System.put_env("CYFR_LOCUS_BACKENDS_KEY", String.duplicate("d3", 32))
      settings!()
      assert answers() == answered(String.duplicate("d3", 32), @builds_key)
    end

    test "refuses a setup token the boot refuses, writing nothing" do
      for bad <- [String.upcase(@setup_token), "abc"] do
        File.write!(".env", complete() <> "CYFR_SETUP_TOKEN=#{bad}\n")
        refused("CYFR_SETUP_TOKEN is not 64 lowercase hexadecimal digits.")
      end
    end

    test "refuses a name the environment sets empty over .env, writing nothing" do
      for name <- @provisioned do
        File.write!(".env", complete())
        System.put_env(name, "")

        refused(
          "#{name} is set empty in the environment, which overrides .env. Unset it there",
          fn -> settings!() end
        )

        System.delete_env(name)
      end
    end

    test "refuses a malformed key by name" do
      for name <- ~w(CYFR_LOCUS_RUNTIME_ROOT CYFR_LOCUS_BACKENDS_KEY CYFR_LOCUS_BUILDS_KEY),
          bad <- ["abc", String.duplicate("g", 64)] do
        File.write!(".env", complete() <> "#{name}=#{bad}\n")
        refused("#{name} is not 64 hexadecimal digits. Generate one with `openssl rand -hex 32`")
      end
    end

    test "reads a key as the boot does: literal, never trimmed" do
      # A root the boot cannot decode, which trimming would have hidden.
      File.write!(".env", complete())
      System.put_env("CYFR_LOCUS_RUNTIME_ROOT", " " <> root() <> " ")
      refused("CYFR_LOCUS_RUNTIME_ROOT is not 64 hexadecimal digits")
      assert :error = Prima.MacEnvelope.decode_root(" " <> root() <> " ")

      # Whitespace alone is a value the boot reads, refused before anything
      # is written: here, nothing else is set either.
      File.rm!(".env")

      for name <- @provisioned do
        System.put_env(name, " ")

        refused(
          "#{name} holds only whitespace in .env or the environment. Remove it, or set a value.",
          fn -> settings!() end
        )

        refute File.exists?(".env")
        System.delete_env(name)
      end
    end

    test "reads a role's key as the boot does: trimmed, then decoded" do
      File.write!(".env", complete())
      System.put_env("CYFR_LOCUS_BACKENDS_KEY", "  " <> @backends_key <> " ")
      System.put_env("CYFR_LOCUS_BUILDS_KEY", " " <> @builds_key <> "\t")

      assert {:ok, <<_::256>>} =
               Prima.EnvValue.hex_key(&System.get_env/1, "CYFR_LOCUS_BACKENDS_KEY")

      settings!()
      assert answers() == answered()
    end

    test "accepts each server setting .env or the environment sets as the declarations do" do
      File.write!(".env", """
      #{complete()}CYFR_PORT = 4555 # Prism
      CYFR_PROXY_PORT=4556
      CYFR_LOCUS_RUNTIME_WORKERS=#{service()}=http://127.0.0.1:4565
      CYFR_HOST_API_BIND=172.16.250.1
      CYFR_HOST_API_URL=http://172.16.250.1:4566/
      CYFR_LOCUS_BACKENDS_URL=http://172.16.250.2:4101/
      CYFR_PRIVATE_EGRESS_TARGETS= 172.16.250.2 , cyfr.test,registry.cyfr.test
      CYFR_BIND_ADDRESS=127.0.0.1
      """)

      System.put_env("CYFR_HOST_API_PORT", "4566")
      settings!()
      assert answers() == answered()
    end

    test "refuses, by name, a server setting from .env or the environment that disagrees" do
      for {name, value} <- [
            {"CYFR_PORT", "4000"},
            {"CYFR_PROXY_PORT", "4001"},
            {"CYFR_LOCUS_RUNTIME_WORKERS", "wrk_elsewhere=http://127.0.0.1:4565"},
            {"CYFR_LOCUS_RUNTIME_WORKERS", "#{service()}=http://127.0.0.1:4200"},
            {"CYFR_LOCUS_RUNTIME_WORKERS",
             "#{service()}=http://127.0.0.1:4565,wrk_two=http://h:1"},
            {"CYFR_HOST_API_BIND", "0.0.0.0"},
            {"CYFR_HOST_API_PORT", "4300"},
            {"CYFR_HOST_API_URL", "http://cyfr:4566"},
            {"CYFR_LOCUS_BACKENDS_URL", "http://locus:4101"},
            {"CYFR_PRIVATE_EGRESS_TARGETS", "172.16.250.2,127.0.0.1"},
            {"CYFR_PRIVATE_EGRESS_TARGETS", "172.16.250.2"},
            {"CYFR_BIND_ADDRESS", "::1"}
          ] do
        File.write!(".env", complete() <> "#{name} = #{value} # a note\n")
        refused("#{name} is #{value}, and the dev stack needs ")
        File.write!(".env", complete())
        System.put_env(name, value)
        refused("#{name} is #{value}, and the dev stack needs ")
        System.delete_env(name)
      end
    end

    test "refuses a backends URL naming an IPv6 address without brackets, saying what is accepted" do
      File.write!(".env", complete() <> "CYFR_LOCUS_BACKENDS_URL=http://2001:db8::1\n")

      refused(
        ~s(CYFR_LOCUS_BACKENDS_URL="http://2001:db8::1" must be an http or https URL with a ) <>
          "host name, an IPv4 address or an IPv6 address in brackets, and no path."
      )

      File.write!(".env", complete())
    end

    test "names the local cyfr.run as registry, OCI registry and account service, whatever .env says" do
      File.write!(".env", """
      #{complete()}CYFR_REGISTRY_URL=cyfr.run
      CYFR_DIRECTORY_URL=https://cyfr.run
      CYFR_OCI_REGISTRY_URL=registry.elsewhere.example
      """)

      Prima.Test.Env.with_system_env("CYFR_REGISTRY_URL", "cyfr.run", fn ->
        settings!()
        assert answers() == answered()
      end)
    end

    # A boot's default is the public cyfr.run in every build, so the loop's
    # three addresses are all that keep its server on this machine: each
    # is one the boot accepts (config/runtime.exs reads them with these
    # predicates), none is the public one, and a loop whose server would be
    # handed the public names refuses.
    test "answers three addresses the boot accepts, none of them the public cyfr.run's" do
      File.write!(".env", complete())
      settings!()

      registry =
        for "server " <> line <- answers(),
            [name, value] = String.split(line, "=", parts: 2),
            name in @registry_names,
            into: %{},
            do: {name, value}

      assert registry == %{
               "CYFR_REGISTRY_URL" => "cyfr.test",
               "CYFR_OCI_REGISTRY_URL" => "registry.cyfr.test",
               "CYFR_DIRECTORY_URL" => "https://cyfr.test"
             }

      assert Sanctum.registry_url?(registry["CYFR_REGISTRY_URL"])
      assert Sanctum.oci_registry_url?(registry["CYFR_OCI_REGISTRY_URL"])
      assert Sanctum.enrollment_directory?(registry["CYFR_DIRECTORY_URL"])
      refute Enum.any?(Map.values(registry), &String.contains?(&1, "cyfr.run"))

      for public <- ["cyfr.run", "registry.cyfr.run"] do
        refused("#{public} is the public cyfr.run's name", fn ->
          DevStack.run(["settings", "stack.json", public, "root.crt"])
        end)
      end

      # https://cyfr.run, the public account service, is no name at all.
      refused("https://cyfr.run is not the local cyfr.run's name", fn ->
        DevStack.run(["settings", "stack.json", "https://cyfr.run", "root.crt"])
      end)
    end

    test "refuses the public cyfr.run's name, and a name that is not a DNS name" do
      File.write!(".env", complete())

      for domain <- ["cyfr.run", "registry.cyfr.run", "a.b.cyfr.run"] do
        refused(
          "#{domain} is the public cyfr.run's name; the dev stack's cyfr.run is a local one.",
          fn ->
            DevStack.run(["settings", "stack.json", domain, "root.crt"])
          end
        )
      end

      for domain <- [
            "cyfr",
            "Cyfr.test",
            "cyfr.test:443",
            "https://cyfr.test",
            "-a.test",
            "cyfr..test",
            ""
          ] do
        refused("#{domain} is not the local cyfr.run's name, a lowercase DNS name.", fn ->
          DevStack.run(["settings", "stack.json", domain, "root.crt"])
        end)
      end
    end

    test "refuses until both names resolve to 127.0.0.1, naming the hosts entry" do
      File.write!(".env", complete())

      want =
        ", and both names must resolve to 127.0.0.1 alone on this machine, where the local " <>
          "cyfr.run answers. Map both once: echo '127.0.0.1 cyfr.test registry.cyfr.test' " <>
          "| sudo tee -a /etc/hosts"

      :inet_db.del_host({127, 0, 0, 1})
      refused("cyfr.test does not resolve to 127.0.0.1" <> want)

      # One name on another loopback address, where nothing answers.
      :inet_db.add_host({127, 0, 0, 2}, [~c"cyfr.test"])
      refused("cyfr.test resolves to 127.0.0.2, which is not 127.0.0.1" <> want)
      :inet_db.del_host({127, 0, 0, 2})

      :inet_db.add_host({127, 0, 0, 1}, [~c"cyfr.test"])
      refused("registry.cyfr.test does not resolve to 127.0.0.1" <> want)

      resolving()
      settings!()
      assert answers() == answered()
    end

    # A name the hosts file maps to loopback and to another address could
    # be pinned to the other one.
    test "refuses a name with a non-loopback address beside loopback" do
      File.write!(".env", complete())
      :inet_db.del_host({127, 0, 0, 1})

      File.write!(
        "mixed.hosts",
        "127.0.0.1 cyfr.test registry.cyfr.test\n203.0.113.9 cyfr.test registry.cyfr.test\n"
      )

      :inet_db.set_hosts_file(String.to_charlist(Path.expand("mixed.hosts")))
      assert {:ok, {127, 0, 0, 1}} = :inet.getaddr(~c"cyfr.test", :inet)
      assert {:ok, addresses} = :inet.getaddrs(~c"cyfr.test", :inet)
      assert {203, 0, 113, 9} in addresses
      refused("cyfr.test resolves to 203.0.113.9, which is not 127.0.0.1, and both names must")
    end

    test "accepts ::1 beside 127.0.0.1, and refuses any other IPv6 address" do
      File.write!(".env", complete())
      :inet_db.add_host({0, 0, 0, 0, 0, 0, 0, 1}, [~c"cyfr.test", ~c"registry.cyfr.test"])
      settings!()
      assert answers() == answered()

      :inet_db.add_host({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}, [~c"registry.cyfr.test"])
      refused("registry.cyfr.test resolves to 2001:db8::1, which is not 127.0.0.1")

      # IPv6 alone is not enough: the server pins an IPv4 address first.
      :inet_db.del_host({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1})
      :inet_db.del_host({127, 0, 0, 1})
      refused("cyfr.test does not resolve to 127.0.0.1")
    end

    test "refuses an authority the operating system does not trust, naming how to trust it" do
      File.write!(".env", complete())
      %{cert: der} = :public_key.pkix_test_root_cert(~c"CYFR dev stack test", [])
      File.write!("untrusted.crt", pem(der))

      refused(
        ~r/\AThe local cyfr\.run's certificate authority \(untrusted\.crt\) is not in this machine's trust store, which the server's TLS reads\. Trust it once: sudo .*untrusted\.crt/,
        fn -> DevStack.run(["settings", "stack.json", @domain, "untrusted.crt"]) end
      )

      File.write!("empty.crt", "")

      refused("empty.crt holds no certificate as PEM.", fn ->
        DevStack.run(["settings", "stack.json", @domain, "empty.crt"])
      end)

      refused("absent.crt holds no certificate as PEM.", fn ->
        DevStack.run(["settings", "stack.json", @domain, "absent.crt"])
      end)
    end

    test "refuses a setting its own resolver refuses with the boot's sentence" do
      File.write!(".env", complete() <> "CYFR_BIND_ADDRESS=0.0.0.0\n")
      refused("CYFR_BIND_ADDRESS `0.0.0.0` is not a loopback address")

      File.write!(".env", complete() <> "CYFR_HOST_API_PORT=65536\n")
      refused("CYFR_HOST_API_PORT=\"65536\" is not a port from 1 to 65535.")

      File.write!(".env", complete() <> "CYFR_PROXY_PORT=4556x\n")
      refused("CYFR_PROXY_PORT")
    end

    test "refuses declarations it cannot read, naming what is missing" do
      File.write!(".env", complete())

      for {edit, message} <- [
            {&Map.delete(&1, "x-prism"), "does not declare x-prism as 127.0.0.1:<port>"},
            {&Map.put(&1, "x-prism", "0.0.0.0:4000"),
             "does not declare x-prism as 127.0.0.1:<port>"},
            {&Map.delete(&1, "x-prism-proxy"), "does not declare x-prism-proxy as a port"},
            {&Map.put(&1, "x-prism-proxy", "127.0.0.1:4556"),
             "does not declare x-prism-proxy as a port"},
            {&put_in(&1, ["services", "locus-guard", "ports"], []),
             "does not declare the runtime's id and callback address, and the guard's one port"},
            {&put_in(&1, ["services", "locus", "environment"], %{}),
             "does not declare the runtime's id and callback address"},
            # The runtime refuses a callback whose host is an IPv6 literal, so the task does too.
            {&put_in(
               &1,
               ["services", "locus", "environment", "LOCUS_RUNTIME_HOST_API_URL"],
               "http://[fd00::1]:4300"
             ), "does not declare the runtime's callback as http://<gateway>:<port>"},
            {&put_in(&1, ["services", "locus-guard", "networks"], %{}),
             "builds' ports, fixed on locus"},
            {&put_in(&1, ["services", "locus-guard", "expose"], ["4101", "4200"]),
             "does not declare locus-guard exposing the backends' and builds' ports"}
          ] do
        File.write!("stack.json", Jason.encode!(edit.(declarations())))
        refused(message)
      end

      File.write!("stack.json", "not json")
      refused("stack.json holds no compose configuration as JSON.")
    end
  end

  describe "endpoint" do
    test "answers Prism's declared port and writes nothing" do
      DevStack.run(["endpoint", "stack.json", @domain])
      assert answers() == ["CYFR_PORT=4555"]
      refute File.exists?(".env")

      File.write!(".env", "CYFR_PORT=4000\n")

      refused("CYFR_PORT is 4000, and the dev stack needs 4555", fn ->
        DevStack.run(["endpoint", "stack.json", @domain])
      end)
    end

    test "refuses a callback its runtime refuses, an IPv6 literal" do
      File.write!(
        "stack.json",
        Jason.encode!(
          put_in(
            declarations(),
            ["services", "locus", "environment", "LOCUS_RUNTIME_HOST_API_URL"],
            "http://[fd00::1]:4300"
          )
        )
      )

      refused("does not declare the runtime's callback as http://<gateway>:<port>", fn ->
        DevStack.run(["endpoint", "stack.json", @domain])
      end)
    end
  end

  describe "database" do
    # The answer of one `database` run, which writes nothing.
    defp database_new do
      before = listing()
      DevStack.run(["database"])
      assert listing() == before, "the database check wrote a file"
      answers()
    end

    defp listing, do: "**" |> Path.wildcard(match_dot: true) |> Map.new(&{&1, File.read(&1)})

    test "a dev database not made yet is new, and one that exists is not" do
      case Arca.adapter_facts().adapter do
        :sqlite ->
          assert database_new() == ["DEV_STACK_DATABASE_NEW=1"]
          File.mkdir_p!("data")
          File.write!("data/cyfr.db", "")
          assert database_new() == ["DEV_STACK_DATABASE_NEW=0"]

          # Another file the checkout names is the one asked about.
          File.write!(".env", "CYFR_DATABASE_PATH=elsewhere.db\n")
          assert database_new() == ["DEV_STACK_DATABASE_NEW=1"]
          File.write!("elsewhere.db", "")
          assert database_new() == ["DEV_STACK_DATABASE_NEW=0"]

        :postgres ->
          # The partition's own database, which exists, from the fields Ecto
          # parsed its URL into.
          c = Arca.Repo.config()

          url =
            "postgres://#{c[:username]}:#{c[:password]}@#{c[:hostname]}:#{c[:port] || 5432}/" <>
              c[:database]

          File.write!(".env", "CYFR_DATABASE_URL=#{url}\n")
          assert database_new() == ["DEV_STACK_DATABASE_NEW=0"]

          absent =
            String.replace(
              url,
              ~r{/[^/]+$},
              "/cyfr_dev_stack_absent_#{System.unique_integer([:positive])}"
            )

          File.write!(".env", "CYFR_DATABASE_URL=#{absent}\n")
          assert database_new() == ["DEV_STACK_DATABASE_NEW=1"]
      end
    end
  end

  # A release reads the .env at RELEASE_ROOT, the stack's mix boot the
  # checkout's: with it set the two would read two files, so nothing is
  # read or written, and nothing is answered.
  test "RELEASE_ROOT set refuses every command before anything is read", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "release"))
    File.write!(Path.join(dir, "release/.env"), complete())

    for release_root <- [Path.join(dir, "release"), ""],
        args <- [
          ["settings", "stack.json", @domain, "root.crt"],
          ["endpoint", "stack.json", @domain],
          ["database"],
          []
        ] do
      System.put_env("RELEASE_ROOT", release_root)
      error = assert_raise Mix.Error, fn -> DevStack.run(args) end

      assert Exception.message(error) ==
               "RELEASE_ROOT is set, and it names a release: the dev stack runs CYFR from the " <>
                 "checkout, which reads the .env at its root. Unset RELEASE_ROOT and run again."

      assert error.mix == 1
      assert answers() == []
      refute File.exists?(".env")
    end
  end

  test "any other arguments are refused with the usage" do
    for args <- [
          [],
          ["settings"],
          ["settings", "stack.json"],
          ["settings", "stack.json", @domain],
          ["settings", "stack.json", @domain, "root.crt", "b"],
          ["endpoint"],
          ["endpoint", "stack.json"],
          ["database", "data/cyfr.db"],
          ["names", "stack.json"],
          ["key"]
        ] do
      error = assert_raise Mix.Error, fn -> DevStack.run(args) end
      assert Exception.message(error) =~ "usage: mix cyfr.locus.dev_stack"
    end
  end
end
