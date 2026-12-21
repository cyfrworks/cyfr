# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Drivers do
  @moduledoc """
  The brain drivers CYFR ships, from the one declaration of them, which the
  drivers and their image read too
  (`apps/locus/keeper/internal/drivers/drivers.json`, whose `comment` says
  what each member is), embedded at compile time.

  A driver is what a program row's command starts with
  (`Arca.ProgramStorage.driver/1`). What is declared here holds for the
  driver a row runs and never for the row's name: a row that is renamed
  keeps it, and a command that is no shipped driver's, whatever its row is
  called, has none of it. What the program can do at the version installed
  is its status's to say (`Opus.Brain.status/3`).
  """

  @path Path.expand("../../../locus/keeper/internal/drivers/drivers.json", __DIR__)
  @external_resource @path

  @members ~w(driver binary name title program sign_in works packs leaves tools)

  # arca:bypass-ok=C — compile-time embed of the tracked declaration.
  declared = @path |> File.read!() |> Jason.decode!() |> Map.fetch!("drivers")

  @drivers Enum.map(declared, fn driver ->
             if Enum.sort(Map.keys(driver)) != Enum.sort(@members),
               do: raise("Prima.Drivers: #{driver["driver"]} is not declared whole in #{@path}")

             tools = driver["tools"]

             %{
               driver: driver["driver"],
               name: driver["name"],
               title: driver["title"],
               command: driver["driver"] <> " " <> driver["program"],
               sign_in: %{"required" => :required, "optional" => :optional}[driver["sign_in"]],
               works?: driver["works"],
               packs?: driver["packs"],
               leaves?: driver["leaves"],
               tools: %{
                 max_description: tools["max_description"],
                 max_bytes: tools["max_bytes"],
                 refuses: tools["refuses"]
               }
             }
           end)

  @typedoc """
  What a program takes of a turn's tools beyond the wire's own bounds, each
  nil for no bound: the UTF-16 code units of a description, the bytes of the
  list, and the pattern of a name it does not take.
  """
  @type tools :: %{
          max_description: pos_integer() | nil,
          max_bytes: pos_integer() | nil,
          refuses: String.t() | nil
        }

  @typedoc """
  One shipped driver: the word it runs under, the row CYFR adds for it (its
  `name` and fixed `command`), the program's `title`, whether its models
  answer unsigned (`sign_in`), whether Aqua and crew may run on it
  (`works?`), whether it loads the person's packs (`packs?`), whether a
  session's removal can leave the program's own files (`leaves?`), and what
  it takes of a turn's tools.
  """
  @type t :: %{
          driver: String.t(),
          name: String.t(),
          title: String.t(),
          command: String.t(),
          sign_in: :required | :optional,
          works?: boolean(),
          packs?: boolean(),
          leaves?: boolean(),
          tools: tools()
        }

  @doc "The shipped drivers, in the order CYFR lists their programs."
  @spec all() :: [t()]
  def all, do: @drivers

  @doc "The words the shipped drivers run under."
  @spec words() :: [String.t()]
  def words, do: unquote(Enum.map(@drivers, & &1.driver))

  @doc "The driver `word` names, or nil: another program's row has none."
  @spec named(String.t() | nil) :: t() | nil
  def named(word), do: Enum.find(@drivers, &(&1.driver == word))
end
