# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ModelTest do
  @moduledoc """
  CYFR's chat grammar as the shared vectors pin what a caller sets per
  brain (`tests/fixtures/model_chat.json`): every valid describe's options
  read as the vector says, every invalid one is refused naming its member,
  and so are chat requests. The file's JSON-form calls and results are
  Aqua's and the model crate's to read; here, only that they are there.
  """

  use ExUnit.Case, async: true

  alias Prima.Model

  # Read as this module compiles, so a checkout without the file fails
  # here, naming it, rather than running without the vectors.
  @vectors Path.expand("../../../../tests/fixtures/model_chat.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @categories ~w(option_kinds valid_describes invalid_describes valid_chat_requests invalid_chat_requests calls results normalizations)

  describe "the vectors" do
    test "carry exactly the categories this test reads, none empty" do
      assert @vectors |> Map.keys() |> Enum.sort() == Enum.sort(["comment" | @categories])

      for category <- @categories do
        assert @vectors[category] not in [nil, []], "#{category} is empty"
      end
    end

    test "pin the option kinds this side spells" do
      assert @vectors["option_kinds"] == Model.option_kinds()
    end

    test "every valid describe declares its options as they are" do
      for %{"why" => why, "describe" => described, "options" => options} <-
            @vectors["valid_describes"] do
        assert Model.options(described) == {:ok, options}, why
      end
    end

    test "every invalid describe is refused, naming its member" do
      for %{"why" => why, "describe" => described, "member" => member} <-
            @vectors["invalid_describes"] do
        assert Model.options(described) == {:error, {:invalid, member}}, why
      end
    end

    test "every valid chat request holds under what its brain declares" do
      for %{"why" => why, "declared" => declared, "request" => request} <-
            @vectors["valid_chat_requests"] do
        assert {:ok, ^declared} = Model.options(%{"options" => declared})
        assert Model.check_chat_request(request, declared) == :ok, why
      end
    end

    test "every invalid chat request is refused, naming its member" do
      for %{"why" => why, "declared" => declared, "request" => request, "member" => member} <-
            @vectors["invalid_chat_requests"] do
        assert {:ok, ^declared} = Model.options(%{"options" => declared})
        assert Model.check_chat_request(request, declared) == {:error, {:invalid, member}}, why
      end
    end
  end
end
