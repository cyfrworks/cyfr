# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Question do
  @moduledoc """
  The `question` tool: the lines a run's host asks its person about
  before a call crosses them (`Prima.Question.Line`), and the person's
  answers that stand, in the athanor in focus (`Sanctum.Questions`).

    * `pending` answers the person's waiting questions, `open` and
      `left`, or with a `ref` the one it names, each with its `state`,
      its preview (`Prima.Question.Preview`), what a surface draws, read
      under the reader's own session, and for a `credential` or `secret`
      line the `entries` its card offers, the allowed first, and the
      `caller_name` the person reads for the schedule, webhook or API key
      that started the run.
    * `answer` answers one (`Prima.Question.Answer`'s JSON); a
      `credential` or `secret` line's allow names its `entry`. An answer
      that lasts stands as a permission, written with it. A `left`
      question takes always or no alone.
    * `answers` lists the person's permissions for one reagent, and
      the callers its questions to them have had.
    * `set` sets a permission before any question (`Prima.Question.Standing`'s
      JSON), for a line under the declaration the person was shown, its
      `declaration_digest`, which an installed version of the reagent
      must declare.
    * `forget` removes one.

  Every action is the person's own, on the external plane, through an
  interactive surface (`consent: :interactive`): a session or a paired
  device, never a key, a frame or a running chain, so a reagent's run
  cannot answer its own question. An allow that is always and for any
  caller needs a fresh confirmation, whose card reads the operation's
  description; every other answer needs the session.

  A person's clients hear each question opened, answered, expired or
  withdrawn on Host's stream `prompt.changes`, as kind `question`, its
  `ref`, the fact and its `expires_at`, never the summary or the
  operation, which they read through `pending`.
  """

  alias Prima.{Arg, Operation}
  alias Prima.Question.{Answer, Preview, Standing}

  # The one answer of either action that waits for a confirmation: an
  # allow, always, for everyone (`Sanctum.Questions`).
  @always_any_words %{
    title: "Always allow, for everyone, the reagent",
    sentence: "It does this action without asking anyone again.",
    labels: %{"action" => "Action", "caller" => "For"}
  }

  @doc false
  def definition do
    Operation.tool(
      [
        Operation.new(
          "question",
          "pending",
          "List the questions runs are waiting on you to answer",
          [
            Arg.new("ref", :string,
              description: "pending: one question's ref, to read that question alone"
            )
          ],
          kind: :read,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "question",
          "answer",
          "Answer a run that asks before a call",
          [
            ref(),
            Arg.new("answer", :json,
              required: true,
              description:
                "answer: {effect: allow or deny, lasts: once, always or {until: a UTC time}, " <>
                  "covers: any_caller or this_caller}"
            ),
            entry()
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          words: @always_any_words
        ),
        Operation.new(
          "question",
          "answers",
          "List your permissions for a reagent's lines",
          [publisher(), name()],
          kind: :read,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "question",
          "set",
          "Let a reagent cross a line without asking you, or never",
          [
            publisher(),
            name(),
            Arg.new("line", :string,
              required: true,
              description:
                "set: the line, as http <host>, credential <need> <host or provider>, " <>
                  "storage <act> <declared path>, secret <need> or ask <action>"
            ),
            Arg.new("declaration_digest", :string,
              required: true,
              description:
                "set: for an ask line, the digest of the action's name and title as you were " <>
                  "shown them; for any other line, the SHA-256 of the line's text " <>
                  "(64 lowercase hexadecimal characters)"
            ),
            Arg.new("standing", :json,
              required: true,
              description:
                "set: {effect: allow or deny, until: null or a UTC time, caller: any or a " <>
                  "caller; any only for an ask line}"
            ),
            entry()
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          words: @always_any_words
        ),
        Operation.new(
          "question",
          "forget",
          "Remove a permission you gave a reagent",
          [
            Arg.new("id", :string,
              required: true,
              description: "forget: the permission's id, as question.answers lists it"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive
        )
      ],
      description:
        "What runs ask you before a call crosses a line their manifest declares: " <>
          "answer a waiting question, and list, set or remove the permissions your " <>
          "answers leave.",
      title: "Reagent questions"
    )
  end

  defp ref,
    do:
      Arg.new("ref", :string,
        required: true,
        description:
          "The question's ref, as question.pending and the prompt.changes stream name it"
      )

  defp entry,
    do:
      Arg.new("entry", :json,
        description:
          "For a credential or secret line's allow: the entry it uses, " <>
            "{vault_entry_id: an own entry's id} or {share_id: a share's id}"
      )

  defp publisher,
    do: Arg.new("publisher", :string, required: true, description: "The reagent's publisher")

  defp name,
    do: Arg.new("name", :string, required: true, description: "The reagent's name")

  def handle(ctx, %{"action" => "pending"} = args) do
    with {:ok, questions} <- Sanctum.Questions.pending(ctx, args["ref"]) do
      {:ok,
       %{
         questions:
           Enum.map(
             questions,
             &%{
               ref: &1.ref,
               state: &1.state,
               preview: Preview.to_json(&1.preview),
               entries: &1.entries,
               caller_name: &1.caller_name
             }
           )
       }}
    end
  end

  def handle(ctx, %{"action" => "answer", "ref" => ref, "answer" => answer} = args)
      when is_binary(ref) do
    with {:ok, answer} <- Answer.decode(answer),
         {:ok, entry} <- entry(args),
         {:ok, row} <- Sanctum.Questions.answer(ctx, ref, answer, entry) do
      {:ok, %{ref: row.ref, state: row.state}}
    end
  end

  def handle(ctx, %{"action" => "answers", "publisher" => publisher, "name" => name})
      when is_binary(publisher) and is_binary(name) do
    with {:ok, %{answers: answers, callers: callers, names: names}} <-
           Sanctum.Questions.answers(ctx, publisher, name) do
      {:ok, %{answers: Enum.map(answers, &standing/1), callers: callers, names: names}}
    end
  end

  def handle(
        ctx,
        %{
          "action" => "set",
          "publisher" => publisher,
          "name" => name,
          "line" => line,
          "declaration_digest" => digest,
          "standing" => standing
        } = args
      )
      when is_binary(publisher) and is_binary(name) and is_binary(line) and is_binary(digest) do
    with {:ok, standing} <- Standing.decode(standing),
         {:ok, entry} <- entry(args),
         {:ok, row} <-
           Sanctum.Questions.set(ctx, publisher, name, line, digest, standing, entry) do
      {:ok, standing(row)}
    end
  end

  def handle(ctx, %{"action" => "forget", "id" => id}) when is_binary(id) do
    with :ok <- Sanctum.Questions.forget(ctx, id), do: {:ok, %{}}
  end

  def handle(_ctx, %{"action" => action}) when action in ~w(answer answers set forget),
    do: {:error, {:invalid_argument, "Missing required argument for question.#{action}"}}

  def handle(_ctx, %{"action" => action}), do: {:error, {:unknown_action, "question.#{action}"}}
  def handle(_ctx, _args), do: {:error, :action_missing}

  # The entry an allow names: one own entry or one share, by id.
  defp entry(%{"entry" => nil}), do: {:ok, nil}

  defp entry(%{"entry" => %{"vault_entry_id" => id} = e}) when map_size(e) == 1 and is_binary(id),
    do: {:ok, %{vault_entry_id: id}}

  defp entry(%{"entry" => %{"share_id" => id} = e}) when map_size(e) == 1 and is_binary(id),
    do: {:ok, %{share_id: id}}

  defp entry(%{"entry" => _other}),
    do: {:error, {:invalid_argument, "entry is {vault_entry_id: an id} or {share_id: an id}"}}

  defp entry(_args), do: {:ok, nil}

  # A permission as its person reads it.
  defp standing(row) do
    %{
      id: row.id,
      publisher: row.publisher,
      name: row.name,
      line: row.line,
      vault_entry_id: Map.get(row, :vault_entry_id),
      share_id: Map.get(row, :share_id),
      declaration_digest: row.declaration_digest,
      caller: row.caller,
      effect: row.effect,
      until: row.until,
      answered_at: row.answered_at,
      question_ref: row.question_ref
    }
  end
end
