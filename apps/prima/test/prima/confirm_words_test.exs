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

  @vectors Path.expand("../../../../tests/fixtures/confirm_words.json", __DIR__)

  test "every request reads as the vector says, and a record that is not the one it signs is refused" do
    %{"cases" => cases} = @vectors |> File.read!() |> Jason.decode!()
    assert length(cases) >= 4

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
end
