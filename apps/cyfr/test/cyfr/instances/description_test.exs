# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.DescriptionTest do
  use ExUnit.Case, async: true

  alias Cyfr.Instances.{Description, Route}

  @key :binary.copy(<<7>>, 32)
  @public String.duplicate("ab", 32)
  @token String.duplicate("0f", 32)

  defp fields(overrides \\ []) do
    Map.merge(
      %{
        id: Prima.Instance.new_id(),
        database: "/var/lib/cyfr/cyfr.db",
        storage: {:local, "/var/lib/cyfr"},
        keyring: %{ring: %{primary: "k1", keys: %{"k1" => @key}}, accept: nil},
        addresses: %{
          private: "http://h-abcdefghijklmnop.localhost:4000",
          browser: {:domain, "https://cyfr.example.com"}
        },
        link: :off
      },
      Map.new(overrides)
    )
  end

  test "a complete description is built, a keyword list as a map" do
    fields = fields(setup_token: @token, link: {:on, @public})
    assert {:ok, %Description{} = described} = Description.new(fields)
    assert Map.take(described, Map.keys(fields)) == fields
    assert {:ok, ^described} = Description.new(Map.to_list(fields))
    assert {:ok, %Description{setup_token: nil}} = Description.new(fields(setup_token: nil))
  end

  test "each required field, missing, is refused by its name" do
    for field <- [:id, :database, :storage, :keyring, :addresses, :link] do
      assert {:error, {^field, sentence}} = Description.new(Map.delete(fields(), field))
      assert sentence =~ "has no #{field}"
    end
  end

  test "each field, malformed, is refused by its name, and no value is quoted" do
    secret = "do-not-print-me"

    cases = [
      id: "ABCDEFGHIJKLMNOP",
      id: Prima.Instance.new_activation(),
      database: "relative/cyfr.db",
      database: "",
      storage: {:local, "relative"},
      storage: {:s3, [region: "eu"]},
      storage: {:s3, [bucket: " "]},
      storage: {:s3, [bucket: "b", prefix: ""]},
      storage: :local,
      keyring: %{ring: %{primary: "k2", keys: %{"k1" => @key}}, accept: nil},
      keyring: %{ring: %{primary: "k1", keys: %{"k1" => "short" <> secret}}, accept: nil},
      keyring: %{ring: %{primary: "k1", keys: %{}}, accept: nil},
      keyring: %{ring: %{primary: "k1", keys: %{"k1" => @key}}},
      keyring: %{ring: %{primary: "k1", keys: %{"k1" => @key}}, accept: ""},
      addresses: %{private: nil, browser: nil},
      addresses: %{private: "http://h.localhost:4000"},
      addresses: %{private: "ftp://h.localhost", browser: nil},
      addresses: %{private: "http://h.localhost:4000/path", browser: nil},
      addresses: %{private: "http://#{secret}@h.localhost", browser: nil},
      addresses: %{private: nil, browser: {:none, "https://cyfr.example.com"}},
      addresses: %{private: nil, browser: "https://cyfr.example.com"},
      link: :on,
      link: {:on, String.upcase(@public)},
      link: {:on, secret},
      setup_token: secret
    ]

    for {field, value} <- cases do
      assert {:error, {^field, sentence}} = Description.new(fields([{field, value}])),
             "#{field} accepted #{inspect(value)}"

      assert sentence =~ "malformed #{field}"
      refute sentence =~ secret
    end
  end

  test "a field it does not know is refused by its name" do
    assert {:error, {:addresess, sentence}} = Description.new(Map.put(fields(), :addresess, %{}))
    assert sentence =~ "does not know"
  end

  test "an S3 storage names its bucket and may name its prefix" do
    for options <- [[bucket: "b"], [bucket: "b", prefix: "cyfrs/x", secret_access_key: "s"]] do
      assert {:ok, %Description{storage: {:s3, ^options}}} =
               Description.new(fields(storage: {:s3, options}))
    end
  end

  test "it inspects as its id, its database and its addresses, never a secret" do
    {:ok, described} =
      Description.new(
        fields(
          setup_token: @token,
          storage: {:s3, [bucket: "b", secret_access_key: "s3-secret-key"]}
        )
      )

    shown = inspect(described)
    assert shown =~ described.id
    refute shown =~ Base.encode64(@key)
    refute shown =~ @token
    refute shown =~ "s3-secret-key"
    refute shown =~ "keyring"
  end

  test "the browser host is the browser address's routing key, and the exposure its kind's" do
    for {kind, exposure} <- [domain: :public, proxy: :public, tailnet: :private] do
      {:ok, described} =
        Description.new(
          fields(addresses: %{private: nil, browser: {kind, "https://CYFR.Example.com.:8443"}})
        )

      assert Description.browser_host(described) == "cyfr.example.com"
      assert Description.exposure(described) == exposure
    end

    {:ok, private_only} =
      Description.new(fields(addresses: %{private: "http://h.localhost:4000", browser: nil}))

    assert Description.browser_host(private_only) == nil
    assert Description.exposure(private_only) == :private
  end

  test "an IPv6 browser address's host is the key a request to it carries" do
    for origin <- ["http://[::1]:4000", "https://[::1]"] do
      {:ok, described} =
        Description.new(fields(addresses: %{private: nil, browser: {:tailnet, origin}}))

      # The listener's route keys `conn.host`, which keeps the brackets.
      assert Description.browser_host(described) == Route.new(:proxy, "[::1]:4000").host
      assert Description.browser_host(described) == "[::1]"
    end
  end

  test "an address whose host has an empty label is refused: nothing could reach it" do
    for origin <- [
          "https://cyfr..example.com",
          "https://.cyfr.example.com",
          "https://cyfr.example.com..",
          "https://cyfr.example.com..:8443"
        ],
        addresses <- [
          %{private: nil, browser: {:domain, origin}},
          %{private: origin, browser: nil}
        ] do
      assert {:error, {:addresses, sentence}} = Description.new(fields(addresses: addresses)),
             "#{origin} accepted"

      assert sentence =~ "malformed addresses"
    end

    assert {:ok, _one_dot} =
             Description.new(
               fields(addresses: %{private: nil, browser: {:domain, "https://cyfr.example.com."}})
             )
  end
end
