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

  ## At a release

  `test/aqua/files/shipped_test.exs` fails while the seed's soul or rules
  file has a digest this list lacks, and names the digest to add: add it
  in the same change that edits the file, so the release that ships the
  text knows it. The lists below were made from every release tag with

      for tag in $(git tag -l '0.6.0-alpha.*'); do
        git show "$tag:seed/aqua/aqua.md" > /tmp/soul.md 2>/dev/null &&
          mix run --no-start -e 'IO.puts(Aqua.Files.Shipped.digest(
            Aqua.Files.Path.soul_file(), File.read!("/tmp/soul.md")))'
      done

  and the same for `seed/aqua/rules.md` with `Aqua.Files.Path.rules_file()`,
  run from `apps/cyfr`; a tag that ships no such file prints nothing.
  """

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath

  @soul AquaPath.soul_file()
  @rules AquaPath.rules_file()

  # The soul's prompt at 0.6.0-alpha.16 to .19, at .20 to .22, and the
  # text 0.6.0-alpha.23 ships. The souls of .1 to .15 do not parse as a
  # soul today, so a copy of one reads changed and is kept.
  @prompts MapSet.new(~w(
             41b93ba725f4bed0b19baae5df2cdf31646c7fa86fe380d0d9471615a18487b5
             d21bde4fe4e7d476ad5df9a065ec2e680cbafc28efe32a26cd6bc38678cf7aba
             ccc615eaad902c3ff1bdb56307fb575ea1bea848640bdb5714d68d32a78d9759
           ))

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

  @doc "Whether a release shipped the text whose `digest/2` at `unit` is `digest`."
  @spec shipped?(Arca.Storage.path(), String.t() | nil) :: boolean()
  def shipped?(@soul, digest) when is_binary(digest), do: MapSet.member?(@prompts, digest)
  def shipped?(@rules, digest) when is_binary(digest), do: MapSet.member?(@rules_texts, digest)
  def shipped?(_unit, _digest), do: false
end
