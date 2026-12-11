# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.ValuesTest do
  @moduledoc """
  The values an owner hands Sanctum are its opening's alone: a seal made
  under one CYFR's keyring opens under no other CYFR's, even under the
  same label, and once an opening ends, or the CYFR opens again under
  another activation, its keyring and addresses answer nothing.
  """

  use ExUnit.Case, async: true

  alias Sanctum.Cipher

  @aad %{purpose: :vault_entry, athanor: "ath_values", name: "ve_values", sub: "values"}

  # An opening of a CYFR of its own, its values handed over and taken back
  # when the test ends.
  defp opened!(key, opts \\ []) do
    instance =
      Keyword.get_lazy(opts, :instance, fn ->
        %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}
      end)

    on_exit(fn -> Sanctum.close(instance) end)

    :ok =
      Sanctum.open(instance, %{
        addresses: %{private: "https://private.values.test", browser: nil},
        exposure: :private,
        keyring: %{primary: "k1", keys: %{"k1" => key}}
      })

    instance
  end

  test "a seal under one CYFR's keyring opens under no other's with the same label, and under its own" do
    a = opened!(:crypto.strong_rand_bytes(32))
    b = opened!(:crypto.strong_rand_bytes(32))

    {:ok, sealed} = Cipher.encrypt(a, "a's secret", @aad)

    assert {:error, _} = Cipher.decrypt(b, sealed, @aad)
    assert {:ok, "a's secret"} = Cipher.decrypt(a, sealed, @aad)
  end

  test "a closed opening's keyring and addresses answer nothing" do
    a = opened!(:crypto.strong_rand_bytes(32))
    assert Sanctum.address(a, :loopback) == "https://private.values.test"
    {:ok, sealed} = Cipher.encrypt(a, "a's secret", @aad)

    :ok = Sanctum.close(a)

    assert Sanctum.address(a, :loopback) == nil
    assert_raise ArgumentError, fn -> Cipher.keyring!(a) end
    assert_raise ArgumentError, fn -> Cipher.decrypt(a, sealed, @aad) end
  end

  test "an ended activation's keyring and addresses answer nothing once its CYFR opens again" do
    key = :crypto.strong_rand_bytes(32)
    ended = opened!(key)
    {:ok, _sealed} = Cipher.encrypt(ended, "warms the derived key", @aad)

    again = opened!(key, instance: %{ended | activation: Prima.Instance.new_activation()})

    assert Sanctum.address(again, :loopback) == "https://private.values.test"
    assert Sanctum.address(ended, :loopback) == nil
    assert_raise ArgumentError, fn -> Cipher.keyring!(ended) end
    assert_raise ArgumentError, fn -> Cipher.encrypt(ended, "x", @aad) end
  end

  # Each address as an owner may write it, and its origin as a browser
  # serializes it (the URL standard's), or :refused where a browser reads it
  # as another address than the one written.
  @spellings [
    {"https://board.example", "https://board.example"},
    {"https://Board.Example:443", "https://board.example"},
    {"http://LOCALHOST:4000", "http://localhost:4000"},
    {"http://[0:0::1]", "http://[::1]"},
    {"http://127.1", :refused},
    {"http://0x7f.0.0.1:4000", :refused},
    {"http://2130706433", :refused},
    {"https://café.example", :refused}
  ]

  test "a CYFR opens only on addresses a browser reads as written, and its share link as a browser writes it is its own visit" do
    id = Prima.UUID7.generate_id("shr")

    for {address, serialized} <- @spellings,
        values <- [
          %{private: address, browser: nil},
          %{private: nil, browser: {:domain, address}}
        ] do
      instance = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      on_exit(fn -> Sanctum.close(instance) end)

      opened =
        Sanctum.open(instance, %{
          addresses: values,
          exposure: :private,
          keyring: %{primary: "k1", keys: %{"k1" => :crypto.strong_rand_bytes(32)}}
        })

      case serialized do
        :refused ->
          assert {^address, {:error, {:addresses, sentence}}} = {address, opened}
          refute sentence =~ address

        origin ->
          assert {address, opened} == {address, :ok}

          assert {address,
                  Prima.Links.kind(origin <> "/visit/" <> id, Sanctum.addresses(instance))} ==
                   {address, {:visit, id}}
      end
    end
  end
end
