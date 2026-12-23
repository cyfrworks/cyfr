# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Question.Line do
  @moduledoc """
  The line a question asks to cross, as every store, wire and card names
  it: `{kind, subject}`, one of six kinds.

    * `{:http, host}` — a request to `host`: `http <host>`
    * `{:credential, {need, target}}` — the credential `need` used toward
      `target`, a host or a provider: `credential <need> <host or provider>`
    * `{:storage, {act, path}}` — the storage `act` on the declared
      `path` the call falls under (`Prima.EntryPath.covering_grant/2`):
      `storage <act> <declared path>`
    * `{:secret, need}` — the need's material handed to the reagent:
      `secret <need>`
    * `{:ask, action}` — an action the reagent asks about before it acts:
      `ask <action>`
    * `{:tool, key}` — a tool a turn calls: `tool <key>`

  Its text is the kind and the subject's parts joined by single spaces.
  Each part is a non-empty string with no control character; the last
  part is the rest of the text and may hold a space, every other part
  holds none, so a text reads back as the one line it was written from.
  """

  alias Prima.Manifest.{Caps, Needs}

  @kinds [:http, :credential, :storage, :secret, :ask, :tool]
  @pairs [:credential, :storage]
  @by_spelling Map.new(@kinds, &{Atom.to_string(&1), &1})

  @type kind :: :http | :credential | :storage | :secret | :ask | :tool
  @type t ::
          {:http, String.t()}
          | {:credential, {String.t(), String.t()}}
          | {:storage, {String.t(), String.t()}}
          | {:secret, String.t()}
          | {:ask, String.t()}
          | {:tool, String.t()}

  @doc "The six kinds, in their fixed order."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "Whether `value` is a line."
  @spec line?(term()) :: boolean()
  def line?({kind, {first, last}}) when kind in @pairs, do: first?(first) and last?(last)
  def line?({kind, subject}) when kind in @kinds and kind not in @pairs, do: last?(subject)
  def line?(_other), do: false

  @doc "A line's text. A value that is no line (`line?/1`) raises."
  @spec encode(t()) :: String.t()
  def encode(line) do
    if line?(line),
      do: Enum.join([Atom.to_string(elem(line, 0)) | parts(line)], " "),
      else: raise(ArgumentError, "not a question line: #{Prima.LoggerContext.shape(line)}")
  end

  @doc "The line a text names; any other text is refused."
  @spec decode(term()) :: {:ok, t()} | {:error, {:unknown_line, term()}}
  def decode(text) when is_binary(text) do
    with [spelling, rest] <- String.split(text, " ", parts: 2),
         {:ok, kind} <- Map.fetch(@by_spelling, spelling),
         line = read(kind, rest),
         true <- line?(line) do
      {:ok, line}
    else
      _ -> {:error, {:unknown_line, text}}
    end
  end

  def decode(other), do: {:error, {:unknown_line, other}}

  @doc """
  The host lines a reagent's calls can raise by its `manifest`, each with
  the need a credential or secret line answers (`Prima.Manifest.Needs`,
  nil for the others), in the order a page lists them: each host its
  egress names, each host a credential is attached at, each credential it
  reads itself, as a sign-in's token by its provider or as a secret, and
  each storage act on each path. A host is in lower case, as a call's line
  names it; one declared by a pattern stands as the pattern, which is no
  call's line (`pattern?/1`).
  """
  @spec reached_by(map()) :: [%{line: String.t(), need: map() | nil}]
  def reached_by(manifest) when is_map(manifest) do
    caps = Caps.from_manifest(manifest, fn _held -> true end) || Caps.empty()

    needs =
      for need <- Needs.from_manifest(manifest) || [],
          need.kind in Needs.binding_kinds(),
          do: need

    lines =
      for(host <- caps.egress.domains, do: {{:http, String.downcase(host)}, nil}) ++
        for(
          %{attach: %{}} = need <- needs,
          host <- need.hosts,
          do: {{:credential, {need.name, String.downcase(host)}}, need}
        ) ++
        for(need <- needs, is_nil(need.attach) or need.disclose, do: {handed(need), need}) ++
        for(
          path <- caps.storage.paths,
          act <- caps.storage.actions,
          do: {{:storage, {String.downcase(act), path}}, nil}
        )

    for {line, need} <- lines, line?(line), uniq: true, do: %{line: encode(line), need: need}
  end

  # What a need the reagent reads itself asks.
  defp handed(%{kind: "oauth"} = need), do: {:credential, {need.name, need.qualifier}}
  defp handed(need), do: {:secret, need.name}

  @doc "Whether a declared line names its host by a pattern, so no call's line is it."
  @spec pattern?(t()) :: boolean()
  def pattern?({:http, host}), do: String.starts_with?(host, "*")
  def pattern?({:credential, {_need, target}}), do: String.starts_with?(target, "*")
  def pattern?(_line), do: false

  @doc """
  The digest a standing answer for a line other than `ask` is given under:
  SHA-256 of the line's text, as lowercase hexadecimal. An `ask` line's is
  its action's (`Prima.Manifest.Asks.digest/1`).
  """
  @spec digest(String.t()) :: String.t()
  def digest(text) when is_binary(text),
    do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  @doc "What the line asks, as a clause after \"wants to\"."
  @spec wants(t()) :: String.t()
  def wants({:http, host}), do: "reach #{host}"
  def wants({:credential, {need, target}}), do: "use its #{need} at #{target}"
  def wants({:storage, {act, path}}), do: storing(act, path, "something")
  def wants({:secret, need}), do: "be handed the secret #{need}"
  def wants({:ask, action}), do: "do its action #{action}"
  def wants({:tool, key}), do: "use the tool #{key}"

  @doc """
  A storage act's words in a sentence, before and after what it acts on:
  an act the host names by its operation (`Prima.HostAPI`'s `storage_op`)
  that is no English verb there is written as one.
  """
  @spec act_words(String.t()) :: {String.t(), String.t()}
  def act_words("append"), do: {"add to", ""}
  def act_words("exists"), do: {"check whether", " exists"}
  def act_words(act), do: {act, ""}

  @doc """
  A storage act on what a declared `path` reaches
  (`Prima.EntryPath.covering_grant/2`), `which` ("something", "anything")
  of it when the path is a folder or every file.
  """
  @spec storing(String.t(), String.t(), String.t()) :: String.t()
  def storing(act, path, which) do
    {before, behind} = act_words(act)

    reached =
      cond do
        path == "*" -> "#{which} in your files"
        String.ends_with?(path, "/") -> "#{which} under #{path}"
        true -> path
      end

    "#{before} #{reached}#{behind}"
  end

  @doc """
  How work that ended at the line's question is told, after who did the
  work ("The run", "Aqua"): what `asker` asked, and where its card went.
  It is stored with the work for good, so it says what happened and never
  that the card still waits.
  """
  @spec stopped(String.t(), t()) :: String.t()
  def stopped(asker, line) when is_binary(asker) do
    "stopped at a question: #{asker} wanted to #{wants(line)}. " <>
      "Its card went to your screens in CYFR, where you answer it."
  end

  defp parts({kind, {first, last}}) when kind in @pairs, do: [first, last]
  defp parts({_kind, subject}), do: [subject]

  defp read(kind, rest) when kind in @pairs do
    case String.split(rest, " ", parts: 2) do
      [first, last] -> {kind, {first, last}}
      _one -> :none
    end
  end

  defp read(kind, rest), do: {kind, rest}

  defp first?(part), do: last?(part) and not String.contains?(part, " ")

  defp last?(part),
    do: is_binary(part) and part != "" and String.valid?(part) and not control?(part)

  defp control?(part), do: String.match?(part, ~r/[\x00-\x1F\x7F]/)
end
