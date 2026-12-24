# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.Shipped do
  @moduledoc """
  What the releases shipped of Aqua's own files, the soul (`aqua/aqua.md`)
  and the rules file (`aqua/rules.md`), as digests: the one record of
  which texts are CYFR's words rather than a person's. An athanor's copy
  whose digest is here, and is not the seed's own, is a shipped text
  nobody changed, which follows the release
  (`Aqua.Files.Template.follow/2`); any other copy is the person's and is
  kept.

  A digest is `digest/2`'s: the soul by its prompt alone, as a turn
  receives it (trailing space dropped), since the settings the Aqua page
  writes into the file are the person's choices and change no prompt;
  the rules file by its bytes. Both are SHA-256, lowercase hex.

  ## Which souls follow

  The follow replaces a soul's prompt and keeps its list of tools, which
  says what Aqua and every crew member are offered. So a soul is listed
  only where its prompt came from a release whose list of tools is the
  one the release now shipping carries: the new prompt then names no tool
  the soul is not offered. Each listed prompt carries the `tools_digest/1`
  of the soul it shipped in. A soul whose release offered other tools is
  not listed and is kept, with its difference and Reset, as a soul that
  does not parse is.

  ## At a release

  `test/aqua/files/shipped_test.exs` fails while the seed's soul or rules
  file has a digest this list lacks, and names the entry to add: add it
  in the same change that edits the file, so the release that ships the
  text knows it. It also fails while a listed soul's tools differ from the
  seed's: a release that changes the soul's list of tools takes out every
  earlier prompt shipped with another list, by the rule above. The lists
  below were made from every release tag with

      for tag in $(git tag -l '0.6.0-alpha.*'); do
        git show "$tag:seed/aqua/aqua.md" > /tmp/soul.md 2>/dev/null &&
          mix run --no-start -e 'b = File.read!("/tmp/soul.md")
            IO.puts([Aqua.Files.Shipped.digest(Aqua.Files.Path.soul_file(), b),
              " ", Aqua.Files.Shipped.tools_digest(b)])'
      done

  and the same for `seed/aqua/rules.md` with `Aqua.Files.Path.rules_file()`
  and `digest/2` alone, run from `apps/cyfr`; a tag that ships no such
  file prints nothing.
  """

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath

  @soul AquaPath.soul_file()
  @rules AquaPath.rules_file()

  # The soul's prompt, by its digest, with the tools digest of the soul it
  # shipped in: 0.6.0-alpha.20 to .22, 0.6.0-alpha.23, 0.6.0-alpha.24, and
  # the text the release after it ships.
  # The souls of .16 to .19 offered other tools and are not listed; those
  # of .1 to .15 do not parse as a soul today. A copy of either is kept.
  @prompts %{
    "d21bde4fe4e7d476ad5df9a065ec2e680cbafc28efe32a26cd6bc38678cf7aba" =>
      "1d39b0d893dfa91b383eecb4722b1027b44de79952229104c201f65b3cd8df2d",
    "ccc615eaad902c3ff1bdb56307fb575ea1bea848640bdb5714d68d32a78d9759" =>
      "1d39b0d893dfa91b383eecb4722b1027b44de79952229104c201f65b3cd8df2d",
    "eb228cc529a4ffeb98c1d23e9b54b7951cacc5046fa834ed22c0a91244da2df7" =>
      "1d39b0d893dfa91b383eecb4722b1027b44de79952229104c201f65b3cd8df2d",
    "8c7d47e9a2359a6a6118d1a5705dfea5d8b0b536183588a8a0b5002fa0502771" =>
      "1d39b0d893dfa91b383eecb4722b1027b44de79952229104c201f65b3cd8df2d"
  }

  # The rules file from 0.6.0-alpha.16, its first release, on.
  @rules_texts MapSet.new(~w(
                 89d46b79c3bf99f489ce64eeabea47cffef7ea70d9b0f60dd19a024e0ea8db52
               ))

  @doc """
  The digest of `bytes` held at `unit`, the soul or the rules file: the
  soul's prompt, or nil for a soul that does not parse; the rules file's
  bytes. Nil for any other unit.
  """
  @spec digest(Arca.Storage.path(), binary()) :: String.t() | nil
  def digest(@soul, bytes) when is_binary(bytes) do
    case AquaAgent.parse(AquaPath.soul_name(), bytes) do
      {:ok, %{prompt: prompt}} -> Prima.Digest.sha256_hex(String.trim_trailing(prompt || ""))
      {:error, _unparsed} -> nil
    end
  end

  def digest(@rules, bytes) when is_binary(bytes), do: Prima.Digest.sha256_hex(bytes)
  def digest(_unit, _bytes), do: nil

  @doc """
  The digest of what a soul's file offers: its tools mode and its tools,
  sorted. Nil for a file that does not parse as a soul.
  """
  @spec tools_digest(binary()) :: String.t() | nil
  def tools_digest(bytes) when is_binary(bytes) do
    case AquaAgent.parse(AquaPath.soul_name(), bytes) do
      {:ok, %{tools: tools, tools_mode: mode}} ->
        Prima.Digest.sha256_hex(Enum.join([to_string(mode) | Enum.sort(tools)], "\n"))

      {:error, _unparsed} ->
        nil
    end
  end

  @doc "Each listed soul's prompt digest with the tools digest it shipped with."
  @spec souls() :: %{String.t() => String.t()}
  def souls, do: @prompts

  @doc "Whether a release shipped the text whose `digest/2` at `unit` is `digest`."
  @spec shipped?(Arca.Storage.path(), String.t() | nil) :: boolean()
  def shipped?(@soul, digest) when is_binary(digest), do: Map.has_key?(@prompts, digest)
  def shipped?(@rules, digest) when is_binary(digest), do: MapSet.member?(@rules_texts, digest)
  def shipped?(_unit, _digest), do: false
end
