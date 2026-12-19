# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ConfirmWordsTest do
  @moduledoc """
  A confirm request's record and title (`tests/fixtures/confirm_words.json`),
  as the CYFR reads them: a request carrying none reads as every version
  reads it; one carrying the record whose digest is its subject reads and
  writes back as it came; a record that is not the one its subject names
  is refused, so no CYFR holds or answers such a request.
  """

  use ExUnit.Case, async: true

  alias Prima.Confirmation.Preview

  @vectors Path.expand("../../../../tests/fixtures/confirm_words.json", __DIR__)

  test "every request reads as the vector says, and a record that is not the one it signs is refused" do
    %{"cases" => cases} = @vectors |> File.read!() |> Jason.decode!()
    assert length(cases) >= 10

    for %{"name" => name, "request" => request} = c <- cases do
      case c do
        %{"refused" => reason, "field" => field} ->
          assert Prima.SignIn.decode(request) ==
                   {:error, {String.to_existing_atom(reason), field}},
                 name

        %{"says" => _says} ->
          assert {:ok, read} = Prima.SignIn.decode(request), name
          assert Prima.SignIn.encode(read) == request, name

          if record = request["record"] do
            {:ok, confirmation} = Prima.Confirmation.decode(record)
            assert Prima.Confirmation.digest(confirmation) == request["subject"], name
          end
      end
    end
  end

  # What a change may hold is what the link to the account pages carries
  # beside everything else at its longest: the home's address, the relying
  # party, the ids, the operation, the action and the title. The account
  # pages read the same size (`pages.test.mjs`).
  test "the longest preview there is fits the longest request there is" do
    max = Preview.max_bytes()
    assert Jason.decode!(File.read!(@vectors))["max_preview_bytes"] == max

    host = Enum.map_join(1..4, ".", fn _ -> String.duplicate("h", 61) end) <> ".hhhhh"
    assert byte_size(host) == 253
    home = "https://" <> host <> ":65535"
    id = String.duplicate("i", 128)
    operation = "tool_#{String.duplicate("t", 40)}.act_#{String.duplicate("a", 40)}"

    preview = fn text ->
      %{
        "home" => home,
        "athanor" => "Household",
        "operation" => operation,
        "details" => %{"long" => for(_ <- 1..22, do: String.duplicate("x", 920)) ++ [text]},
        "labels" => [["long", "Long"]]
      }
    end

    size = &byte_size(Prima.Identity.Encoding.jcs!(&1))
    room = max - size.(preview.("x"))
    longest = preview.(String.duplicate("x", 1 + room))
    assert size.(longest) == max
    assert {:ok, _preview} = Preview.decode(longest)

    assert Preview.decode(preview.(String.duplicate("x", 2 + room))) ==
             {:error, {:too_long, "long"}}

    {:ok, record} =
      Prima.Confirmation.decode(%{
        "protocol" => Prima.Confirmation.protocol(),
        "id" => id,
        "home" => home,
        "rp_id" => host,
        "athanor" => id,
        "person" => "usr_01a09fee-0000-7000-8000-000000000001",
        "operation" => operation,
        "args_digest" => "sha256:" <> String.duplicate("a", 64),
        "action" => String.duplicate("a", 63),
        "preview" => longest,
        "challenge" => Prima.Identity.Encoding.b64(<<0::256>>),
        "expires_at" => 1_790_000_300_000
      })

    {:ok, request} =
      Prima.SignIn.new(
        purpose: :confirm,
        audience: home,
        challenge: <<0::256>>,
        expires_at: 1_790_000_300_000,
        return: home <> "/login",
        subject: Prima.Confirmation.digest(record),
        record: Prima.Confirmation.encode(record),
        title: String.duplicate("T", 255)
      )

    fragment = Prima.SignIn.fragment(request)
    assert byte_size(fragment) <= Prima.SignIn.max_fragment_bytes()
    assert {:ok, read} = Prima.SignIn.parse_fragment(fragment)
    assert {:ok, ^request} = Prima.SignIn.decode(read)
  end
end
