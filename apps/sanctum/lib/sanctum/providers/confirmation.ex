# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Confirmation do
  @moduledoc """
  The `confirmation` tool: a person's pending confirmations of sensitive
  changes, in the athanor in focus. A confirmation is never a permission
  for a similar change: each proves one record, which the change's
  repeat consumes (`Sanctum.Consent.Authz`).

  Every action names a record by its public `ref`
  (`Prima.Confirmation.ref/1`), as `pending` and the stream list it, so
  any client of the person reads, proves and cancels it. None takes the
  secret `id` the `confirmation_required` signal answered to the asking
  request: that secret is presented only by that request's client, when
  it repeats the change (`PrismWeb.Ops`'s `confirmation_id:`, the device
  intent's `confirmation_id`), never as an argument, so no call row
  keeps it, and a `ref` never repeats a change.

  A record is confirmed by a key of the person's account signing this
  CYFR's `confirm` request that names it (`Sanctum.SignIn`), and by
  nothing else: no sign-in method, emailed code or other CYFR's word. The
  request is minted, and its answer taken, at the address of the
  caller's own entry; the record names the address where the change was
  asked, which may be the other one: a change asked at the browser
  address is confirmed by a device of the person's at the private
  address, the one flow that crosses the server's two addresses.

    * `request` mints that request for one pending record of the caller's
      own person, bound to what asked: a person's browser by their
      session, with `url`, the account pages' sign page that a passkey
      signs it at, the request carrying the stored record and the title
      `pending`'s words name the change by, or a protected device by its
      own channel, which signs it after its local unlock.
    * `confirm` takes the answer and dispatches it: a passkey's answer
      (the fragment the account pages returned, under the session the
      request was bound to) or a device's (`{challenge, kid, sig}`, on
      its own channel). The answer must be to that record's request, by a
      key the person's account lists under the head this CYFR reads
      (`Sanctum.SignIn.answer/4`), and the record is then confirmed by
      that key at that head.
    * `pending` answers the person's open confirmations, or with a
      `request` the one record that ref names, with the previews the CYFR
      stored, so another of their devices shows the CYFR's record rather
      than the asking client's word, and with the asker, a name for the
      client that asked, so the person tells their own request from
      another's; with `methods`, the proof this client gives: `passkey`
      for a person's browser, `device` for a protected device's channel;
      with `one_step`, whether this client's own press asked for it, for a
      change CYFR ships, read from the stored record alone (`known` in its
      preview, and its opener this client's own session), so the client
      confirms it in one step, its proof's own prompt;
      and with `words`, the change's title and sentence, as its
      operation declares them (`Prima.Operation`), which every surface
      that shows the record reads; what each detail is called is in the
      preview itself (`Prima.Confirmation.Preview`).
    * `cancel` ends one.

  While the CYFR's storage reserve is depleted (`Arca.StorageReserve`),
  `pending` answers only the person's records of an action declared
  `reduces_authority`, so a client reconnecting then still finds a
  revocation waiting on it, and the gate admits a `request`, a proof or a
  cancel only by a ref naming such a record: the freed reserve completes a
  revocation, not another change.

  Every action is the person's own, on the external plane, through an
  interactive surface (`consent: :interactive`), and reaches only records
  of the context's own person.

  A client of the person hears each record of theirs opened, confirmed,
  consumed, cancelled, voided or expired on Host's stream
  `prompt.changes`, as kind `confirmation`, its `ref`, what happened to
  it (`fact`) and its `expires_at`, never the secret, the operation, the
  arguments or the preview, which it reads through `pending` under its
  own session. The asking client knows its own
  record's facts by the `ref` of the secret it holds, and repeats its
  change once its record is confirmed, wherever it was proven.
  """

  alias Prima.{Arg, Operation}
  alias Sanctum.{Context, Pairing}

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    Operation.tool(
      [
        Operation.new(
          "confirmation",
          "request",
          "Ask a key of your account to confirm a pending change",
          [ref()],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "minted",
              {:record,
               [
                 Arg.new("request", :json,
                   required: true,
                   description: "The signed request for a key of your account to sign"
                 ),
                 Arg.new("url", :string,
                   description:
                     "The account pages' sign page a passkey signs it at; absent for a device"
                 )
               ]},
              description: "The proof asked for one record"
            )
          ]
        ),
        Operation.new(
          "confirmation",
          "confirm",
          "Confirm a pending change",
          [
            ref(),
            Arg.new("answer", :json,
              required: true,
              description:
                "confirm: the answer to the confirmation's request, from a passkey at the account pages or from your device"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "proven",
              {:record,
               [
                 Arg.new("ref", :string, required: true),
                 state(),
                 Arg.new("expires_at", :string,
                   description: "ISO 8601; absent when the record could not be read again"
                 )
               ]},
              description: "The record, proven"
            )
          ]
        ),
        Operation.new(
          "confirmation",
          "pending",
          "List your pending confirmations",
          [
            Arg.new("request", :string,
              description:
                "pending: one pending confirmation's ref, to read that request's record alone"
            )
          ],
          kind: :read,
          planes: [:external],
          consent: :interactive,
          # A person's own screen and paired device read it, no key, each
          # time the stream speaks; its previews hold what the change holds,
          # a program's command whole among it, which no log keeps.
          recorded: false,
          answers: [
            Arg.new(
              "open",
              {:record,
               [
                 Arg.new("confirmations", {:array, Arg.new(nil, {:record, open_fields()})},
                   required: true
                 )
               ]},
              description: "Your open records"
            )
          ]
        ),
        Operation.new("confirmation", "cancel", "Cancel a pending change", [ref()],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "ended",
              {:record,
               [
                 Arg.new("ref", :string, required: true),
                 Arg.new("state", :string, required: true, enum: ["cancelled"])
               ]},
              description: "The record, ended"
            )
          ]
        )
      ],
      description:
        "Your pending confirmations of sensitive changes: confirm one with a passkey of your account or a device of yours after its unlock, list them with what each would change and which client asked, or cancel one.",
      title: "Confirmations"
    )
  end

  defp ref,
    do:
      Arg.new("ref", :string,
        required: true,
        description:
          "The pending confirmation's ref, as confirmation.pending and the prompt.changes stream name it"
      )

  defp state,
    do: Arg.new("state", :string, required: true, description: "The record's state")

  # An open record as a client of its person reads it (`pending/3` below),
  # the CYFR app among them: a field an older app requires and no longer
  # finds raises `Prima.Confirmation.first_app/0`.
  defp open_fields do
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    json_map = fn name, description ->
      Arg.new(name, {:map, Arg.new(nil, :json)}, required: true, description: description)
    end

    [
      text.("ref", []),
      text.("operation", description: "The operation it would run, as tool.action"),
      text.("action", description: "The name of the confirmed act in Sanctum's table"),
      json_map.("preview", "What it would change, as the CYFR stored it"),
      json_map.("asker", "A name for the client that asked"),
      state(),
      text.("expires_at", description: "ISO 8601"),
      Arg.new("methods", {:array, Arg.new(nil, :string, enum: ["passkey", "device"])},
        required: true,
        min: 1,
        max: 1,
        description: "The proof this client gives"
      ),
      Arg.new("one_step", :boolean,
        description:
          "Whether this client's own press asked for it, for a change CYFR ships: its proof's own prompt is the one step; absent from a CYFR that marks none, which is false"
      ),
      Arg.new(
        "words",
        {:record,
         [
           text.("title", []),
           text.("sentence", description: "Empty when the title says it all")
         ]},
        required: true,
        nullable: true,
        description: "What a person reads of the change; null for an operation that declares none"
      )
    ]
  end

  def handle(%Context{} = ctx, %{"action" => "request", "ref" => ref}) when is_binary(ref) do
    with {:ok, user_id} <- person(ctx),
         {:ok, row} <- own(Context.actor(ctx), ref, user_id),
         {:ok, binding, opts} <- Sanctum.SignIn.binding(ctx) do
      named = [ctx: ctx, ref: ref, title: title(row.operation)]

      case Sanctum.SignIn.request(ctx.instance, :confirm, binding, named ++ opts) do
        {:ok, %{request: request, url: url}} ->
          {:ok, Prima.MapUtil.put_present(%{request: Prima.SignIn.encode(request)}, :url, url)}

        {:error, reason} ->
          {:error, refusal(reason)}
      end
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "confirm", "ref" => ref, "answer" => answer})
      when is_binary(ref) do
    with {:ok, user_id} <- person(ctx),
         {:ok, _row} <- own(Context.actor(ctx), ref, user_id),
         {:ok, binding, _opts} <- Sanctum.SignIn.binding(ctx),
         {:ok, answer} <- answer(answer) do
      case Sanctum.SignIn.answer(ctx.instance, answer, binding, ref: ref, entry: ctx.entry) do
        {:ok, %{purpose: :confirm, ref: ^ref}} ->
          confirmed(ctx, ref)

        {:error, reason} ->
          {:error, refusal(reason)}
      end
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "pending"} = args) do
    with {:ok, user_id} <- person(ctx),
         {:ok, rows} <- open(ctx, user_id) do
      methods = if device?(ctx), do: ["device"], else: ["passkey"]

      confirmations =
        ctx.instance
        |> requested(rows, args["request"])
        |> Enum.map(&pending(&1, methods, one_step?(ctx, &1)))

      {:ok, %{confirmations: confirmations}}
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "cancel", "ref" => ref}) when is_binary(ref) do
    actor = Context.actor(ctx)

    with {:ok, user_id} <- person(ctx),
         {:ok, _row} <- own(actor, ref, user_id) do
      case Arca.PendingConfirmations.cancel(actor, ref) do
        {:ok, row} ->
          Sanctum.Consent.Authz.announce(ctx.instance, :cancelled, row)
          {:ok, %{ref: row.ref, state: row.state}}

        {:error, :not_open} ->
          {:error, :not_pending}

        {:error, _unanswered} ->
          {:error, refusal(:unavailable)}
      end
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def handle(_ctx, %{"action" => "confirm", "ref" => ref}) when is_binary(ref),
    do: {:error, {:invalid_argument, "Missing required argument: answer"}}

  def handle(_ctx, %{"action" => action}) when action in ~w(request confirm cancel),
    do: {:error, {:invalid_argument, "Missing required argument: ref"}}

  def handle(_ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "confirmation.#{action}"}}

  def handle(_ctx, _args), do: {:error, :action_missing}

  # A passkey's answer as the fragment the account pages returned, or a
  # device's as its JSON.
  defp answer(fragment) when is_binary(fragment), do: {:ok, fragment}

  defp answer(%{} = map) do
    case Prima.SignIn.DeviceAnswer.decode(map) do
      {:ok, answer} -> {:ok, answer}
      {:error, _malformed} -> {:error, :answer_refused}
    end
  end

  defp answer(_answer), do: {:error, :answer_refused}

  # The confirmed record, as the person's clients read it.
  defp confirmed(ctx, ref) do
    case Arca.PendingConfirmations.get(Context.actor(ctx), ref) do
      {:ok, row} -> {:ok, %{ref: row.ref, state: row.state, expires_at: row.expires_at}}
      {:error, _unanswered} -> {:ok, %{ref: ref, state: "confirmed"}}
    end
  end

  # A protected device's channel: the device gives its own proof.
  defp device?(%Context{auth_method: :device, client_id: client_id}) when is_binary(client_id),
    do: true

  defp device?(%Context{}), do: false

  # A person, in an athanor, who could give a proof.
  defp person(%Context{} = ctx) do
    if Pairing.can_confirm?(ctx) and is_binary(ctx.athanor_id) and ctx.athanor_id != "",
      do: {:ok, ctx.user_id},
      else: {:error, :unauthenticated}
  end

  # The records a `pending` read answers: the one its `request` names, or
  # every open one. While the storage reserve is depleted, only those of
  # an action declared `reduces_authority` (`Sanctum.Catalog`), whose
  # confirmations the gate still admits.
  defp requested(instance, rows, request) do
    rows = if is_binary(request), do: Enum.filter(rows, &(&1.ref == request)), else: rows

    if Arca.StorageReserve.depleted?(instance),
      do: Enum.filter(rows, &Sanctum.Catalog.reduces_authority?(&1.operation)),
      else: rows
  end

  defp open(ctx, user_id) do
    case Arca.PendingConfirmations.list_open(Context.actor(ctx), user_id) do
      {:ok, rows} -> {:ok, rows}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The record `ref` names, in the context's athanor, of the context's own
  # person: a ref of another person, another athanor or none is not found.
  defp own(actor, ref, user_id) do
    case Arca.PendingConfirmations.get(actor, ref) do
      {:ok, %{user_id: ^user_id} = row} -> {:ok, row}
      {:ok, _another} -> {:error, {:not_found, "confirmation", ref}}
      {:error, :not_found} -> {:error, {:not_found, "confirmation", ref}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # An open record as a client of its person reads it: its ref, what it
  # would change, as the CYFR stored it, which client asked, the proof
  # this client gives, and the words its operation declares for a person
  # (`Prima.Operation`); nil for an operation that declares none. The title
  # and the sentence are read from the declaration, never stored with the
  # record or in its preview, which carries the labels alone.
  defp pending(row, methods, one_step) do
    preview = Jason.decode!(row.preview)

    %{
      ref: row.ref,
      operation: row.operation,
      action: row.action,
      preview: preview,
      asker: Jason.decode!(row.asker),
      state: row.state,
      expires_at: row.expires_at,
      methods: methods,
      one_step: one_step,
      words: words(row.operation, preview["details"] || %{})
    }
  end

  # Whether this client's own press asked for the record: a program's add
  # CYFR ships, asked for on its own screen (`programs.create`, `known` in
  # the stored preview), still waiting, and opened by this very client's
  # session, this browser's own or the one this device's unlock made,
  # which still stands (its row unexpired and the device's). Read from the
  # stored record alone, and false for anything else, so such a client
  # shows the change in one step, its proof's own prompt, and every other
  # record the ordinary way.
  defp one_step?(ctx, %{
         state: "pending",
         operation: "programs.create",
         preview: preview,
         opener: "session:" <> hex
       }) do
    with {:ok, %{"known" => true}} <- Jason.decode(preview),
         {:ok, hash} <- Base.decode16(hex, case: :lower) do
      own_session?(ctx, hash)
    else
      _not_known -> false
    end
  end

  defp one_step?(_ctx, _row), do: false

  defp own_session?(%Context{auth_method: :session, session_token_hash: hash}, hash), do: true

  defp own_session?(%Context{auth_method: :device, client_id: client_id} = ctx, hash)
       when is_binary(client_id) do
    match?(
      {:ok, %{client_id: ^client_id, user_id: user_id}} when user_id == ctx.user_id,
      Arca.SessionStorage.get_session(ctx.instance, hash)
    )
  end

  defp own_session?(_ctx, _hash), do: false

  # The title a passkey's page names the change by, beside the record it
  # checks: the same words `pending` answers.
  defp title(operation) do
    case words(operation, %{}) do
      %{title: title} when is_binary(title) -> title
      nil -> nil
    end
  end

  defp words(operation, details) do
    case Sanctum.Catalog.words(operation) do
      # Text for none too: the CYFR app reads this field as required.
      %{title: title} = words ->
        %{title: title, sentence: Prima.Operation.sentence(words, details) || ""}

      nil ->
        nil
    end
  end

  # The confirmations' own refusals in the one refusal shape every surface
  # renders (`Prima.Refusal`), each with the sentence its person reads; the
  # vocabulary's and the stores' own reasons pass as they are.
  defp refusal(:answer_refused),
    do:
      refused(
        :unauthenticated,
        :answer_refused,
        "That answer does not confirm this change here: confirm it again"
      )

  defp refusal(:revoked),
    do:
      refused(
        :forbidden,
        :revoked,
        "The device or passkey that would confirm this no longer stands here"
      )

  defp refusal(:unauthenticated),
    do:
      refused(
        :unauthenticated,
        :unauthenticated,
        "Only a person signed in here, or on a device of theirs, can confirm"
      )

  defp refusal(reason), do: reason

  defp refused(class, reason, message),
    do: %Prima.Refusal{class: class, reason: reason, message: message}
end
