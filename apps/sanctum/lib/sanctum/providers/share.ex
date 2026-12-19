# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Share do
  @moduledoc """
  The `share` tool: one of a person's attach-only vault entries, or one of
  their tinctures, offered to a shared thread they sit in or to everyone on
  this CYFR. The people a key is offered to grant it to their own
  reagents, which use it with CYFR attaching the key to each request and
  never disclosing it; the people a tincture is offered to visit it at
  its link, running it as its owner. Thin argument mapping over
  `Sanctum.Shares`, which owns every rule.

  `list`, `usage` and `offered` are reads on both planes, so the assistant
  reads them in a chain. `create`, `set_audience`, `set_caps` and `revoke`
  are the owner's writes, on the interactive consent class and the
  external plane alone; `revoke` only takes authority away. No answer
  carries a value of an entry: shares, entries and people are named by id,
  with audiences, caps and counts, and an offered share by its owner's
  name and its entry's kind, provider, field names and destination.
  """

  require Logger
  require Prima.ConsentSignal

  alias Sanctum.Context
  alias Sanctum.Shares

  @doc false
  # The tool's wire definition: schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}

    share_id = Arg.new("share_id", :string, required: true, description: "Share id (shr_…)")

    audience =
      Arg.new("audience", :string,
        required: true,
        enum: Arca.Shares.audiences(),
        description:
          "Who it is offered to: everyone on this CYFR, or the people of one shared thread"
      )

    thread_id =
      Arg.new("thread_id", :string,
        description:
          "The shared thread a thread audience names, one you sit in; none for everyone"
      )

    # The audience the caller saw: a change is decided against it, and one
    # whose stored audience moved since is a conflict, with nothing saved.
    expected =
      Arg.new(
        "expected",
        {:record,
         [
           Arg.new("audience", :string,
             required: true,
             enum: Arca.Shares.audiences(),
             description: "The audience as the caller saw it: everyone, or a thread"
           ),
           Arg.new("thread_id", :string,
             description: "The thread as the caller saw it; none for everyone"
           )
         ]},
        required: true,
        description:
          "The audience the change was decided against, as the caller saw it; a stored " <>
            "audience that differs is a conflict and nothing is saved"
      )

    cap = fn name, description ->
      Arg.new(name, :integer,
        nullable: true,
        min: 0,
        max: Arca.Shares.max_cap(),
        description: description
      )
    end

    person_daily =
      cap.(
        "person_daily",
        "Requests one person may make through it each day; 0 admits none; null, or " <>
          "omitted at create, is no limit"
      )

    total_daily =
      cap.(
        "total_daily",
        "Requests everyone together may make through it each day; 0 admits none; null, " <>
          "or omitted at create, is no limit"
      )

    owner = [planes: [:external], consent: :interactive]
    read = [kind: :read, planes: [:external, :in_chain]]

    Operation.tool(
      [
        Operation.new(
          "share",
          "create",
          "Share a key or a tincture, offered to everyone or to a shared thread you sit in, " <>
            "with optional daily caps: name exactly one of entry_id, an attach-only entry " <>
            "of your own athanor of kind " <>
            Enum.join(Prima.CredentialKinds.shareable(), " or ") <>
            " whose destination names its methods and paths, and tincture, one of your " <>
            "tinctures, whose visitors run it as you; a tincture shared with a thread " <>
            "posts its link there",
          [
            Arg.new("entry_id", :string,
              description: "Vault entry id (vlt_…) of your own athanor; none for a tincture"
            ),
            Arg.new("tincture", :string,
              description: "A tincture of yours, as t:<publisher>.<name>; none for an entry"
            ),
            audience,
            thread_id,
            person_daily,
            total_daily
          ],
          [
            kind: :write,
            # A key's share and a tincture's alike: the name after the
            # title says which, here and on the sharing sheet's heading.
            words: %{
              title: "Share",
              sentence:
                "Those you share it with act as you when they use it, within its daily caps.",
              labels:
                audience_labels() ++
                  [
                    {"person_daily", "Each person's daily cap"},
                    {"total_daily", "Daily cap for everyone"},
                    {"warnings", "Before you share"}
                  ] ++ card_labels()
            },
            answers: [
              Arg.new(
                "made",
                {:record, [Arg.new("share", {:record, share_fields(:made)}, required: true)]},
                description: "The share as it stands"
              )
            ]
          ] ++ owner
        ),
        Operation.new(
          "share",
          "list",
          "Your shares, active and revoked, oldest first: each names its entry or its " <>
            "tincture, a tincture's share its link, its audience and its caps, with " <>
            "today's total use (used_today)",
          [],
          read ++
            [
              answers: [
                Arg.new(
                  "shares",
                  {:record,
                   [
                     Arg.new("shares", {:array, Arg.new(nil, {:record, share_fields(:listed)})},
                       required: true,
                       description: "Oldest first, revoked ones among them"
                     )
                   ]},
                  description: "Your shares"
                )
              ]
            ]
        ),
        Operation.new(
          "share",
          "set_audience",
          "Set a share's audience; widening it to everyone or another thread asks a " <>
            "confirmation",
          [share_id, audience, thread_id, expected],
          [
            kind: :write,
            describe: {__MODULE__, :described_audience},
            # One sentence true of every direction: a narrowing is never
            # worded as letting more people use it. The direction itself
            # is the owner's fact (`Sanctum.Shares.audience_change/4`).
            words: %{
              title: "Change who may use",
              sentence:
                "Who it is offered to changes as listed, within its daily caps: a key is " <>
                  "used by what each of them allows, and a tincture they visit runs as you.",
              labels:
                audience_labels() ++
                  [
                    {"direction", "The change"},
                    {"from", "Offered to"},
                    {"to", "From now on offered to"},
                    {"line", "Its link is posted in"},
                    {"visits", "Visits that end"},
                    {"visits_more", "More visits that end"},
                    {"warnings", "Before you share"}
                  ] ++ card_labels()
            },
            answers: [
              Arg.new(
                "moved",
                {:record,
                 [
                   status("updated"),
                   Arg.new("share_id", :string, required: true),
                   Arg.new("direction", :string,
                     required: true,
                     enum: ["unchanged", "wider", "moved", "narrower"]
                   ),
                   Arg.new("from", :string,
                     required: true,
                     description: "Who it was shared with"
                   ),
                   Arg.new("to", :string,
                     required: true,
                     description: "Who it is shared with from now on"
                   ),
                   Arg.new("line", :string,
                     required: true,
                     nullable: true,
                     description:
                       "The chat a tincture's link is now posted in; null when none is posted"
                   ),
                   visits("The people whose visits ended")
                 ]},
                description: "The audience changed, and what the change ended"
              )
            ]
          ] ++ owner
        ),
        Operation.new(
          "share",
          "set_caps",
          "Set a share's two daily caps: both are named and written, a number the limit, " <>
            "0 none and null no limit",
          [share_id, Arg.required(person_daily), Arg.required(total_daily)],
          [
            kind: :write,
            answers: [
              Arg.new(
                "capped",
                {:record,
                 [
                   status("updated"),
                   Arg.new("share_id", :string, required: true),
                   Arg.new("changed", :boolean,
                     required: true,
                     description: "False when both caps already stood as given"
                   )
                 ]},
                description: "The caps written"
              )
            ]
          ] ++ owner
        ),
        Operation.new(
          "share",
          "revoke",
          "Revoke a share at the audience it was shown with: the next request through it is " <>
            "refused, and a reagent that used it asks again at its next use",
          [share_id, expected],
          [
            kind: :destructive,
            reduces_authority: true,
            destroys: "share_id",
            describe: {__MODULE__, :described_revoke},
            words: %{
              title: "Revoke the share",
              # What a revoke leaves (`Arca.Shares`, `Arca.FrameState`): the
              # tincture's saved data stays in its owner's athanor, and its
              # line in a chat stays as history, a press of it refused.
              sentence:
                "The next request through it is refused, its visits end, and what was " <>
                  "allowed to use it asks again. What a shared tincture saved stays yours, " <>
                  "and its link in a chat stays but opens nothing.",
              labels: [
                {"shared", "Shared"},
                {"offered_to", "Offered to"},
                {"visits", "Visits ended"}
              ]
            },
            answers: [
              Arg.new(
                "ended",
                {:record,
                 [
                   status("revoked"),
                   Arg.new("share_id", :string, required: true),
                   Arg.new("shared", :string,
                     required: true,
                     description: "The key's name, or the tincture's publisher.name"
                   ),
                   Arg.new("offered_to", :string, required: true),
                   visits("The people whose visits ended")
                 ]},
                description: "The share ended"
              )
            ]
          ] ++ owner
        ),
        Operation.new(
          "share",
          "usage",
          "A share's use: each person who used it, by id and display name, with their " <>
            "count by day, and the share's day totals",
          [
            share_id,
            Arg.new("days", :integer,
              required: true,
              min: 1,
              max: Arca.ShareUsage.kept_days(),
              description: "Days of use to read, today included"
            )
          ],
          read ++
            [
              answers: [
                Arg.new(
                  "use",
                  {:record,
                   [
                     Arg.new("share_id", :string, required: true),
                     Arg.new(
                       "people",
                       {:array,
                        Arg.new(
                          nil,
                          {:record,
                           [
                             Arg.new("user_id", :string, required: true),
                             day(),
                             Arg.new("count", :integer, required: true, min: 1),
                             Arg.new("display_name", :string, required: true)
                           ]}
                        )},
                       required: true,
                       description: "Each person's count by day"
                     ),
                     Arg.new(
                       "totals",
                       {:array,
                        Arg.new(
                          nil,
                          {:record, [day(), Arg.new("count", :integer, required: true, min: 1)]}
                        )},
                       required: true,
                       description: "The share's count by day"
                     )
                   ]},
                  description: "The share's use, by day"
                )
              ]
            ]
        ),
        Operation.new(
          "share",
          "offered",
          "The shares offered to you: each with its owner, the entry's kind, provider, " <>
            "field names and destination, how many requests you made through it today " <>
            "(used_today) and the most you may make in a day (person_daily, null for no " <>
            "limit); never another person's use",
          [],
          read ++
            [
              answers: [
                Arg.new(
                  "offers",
                  {:record,
                   [
                     Arg.new("shares", {:array, Arg.new(nil, {:record, offered_fields()})},
                       required: true
                     )
                   ]},
                  description: "The keys offered to you"
                )
              ]
            ]
        )
      ],
      description:
        "Keys shared between people on this CYFR, and tinctures: one of your attach-only vault entries, or one of your tinctures, offered to a shared thread you sit in or to everyone. A key's people may use it in what they run; CYFR attaches the key to each request and never discloses it. A tincture's people visit it at its link and run it as you. list, usage and offered are reads; create, set_audience, set_caps and revoke are the owner's.",
      title: "Shares"
    )
  end

  # What share's actions answer: a share as its owner sees it
  # (`Sanctum.Shares`' owner view), one offered to the caller, a change's
  # receipt and a day's use. Times are ISO 8601, a day YYYY-MM-DD. No word
  # of an entry names an action: a view of the tool shows these to a
  # caller shown only some of its actions.
  # A share just made is active and has had no use; a listed one may be
  # revoked, its status a plain string there: the values are
  # `Arca.StatusTransitions.statuses(:shares)`, which Arca's boundary does
  # not export.
  defp share_fields(made_or_listed) do
    alias Prima.Arg
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    {status, used} =
      case made_or_listed do
        :made -> {text.("status", enum: ["active"]), [min: 0, max: 0]}
        :listed -> {text.("status", description: "active or revoked"), [min: 0]}
      end

    cap = fn name -> Arg.new(name, :integer, required: true, nullable: true) end

    [
      text.("id", []),
      text.("entry_id", nullable: true, description: "The key's entry; null for a tincture"),
      text.("tincture", nullable: true, description: "t:<publisher>.<name>; null for a key"),
      text.("link", nullable: true, description: "A tincture's link; null for a key"),
      text.("audience", enum: Arca.Shares.audiences()),
      text.("thread_id", nullable: true, description: "Null for everyone"),
      cap.("person_daily"),
      cap.("total_daily"),
      status,
      Arg.new("used_today", :integer, [required: true] ++ used),
      text.("created_at", description: "ISO 8601")
    ]
  end

  defp offered_fields do
    alias Prima.Arg
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    [
      text.("id", []),
      text.("owner", description: "The owner's name"),
      text.("audience", enum: Arca.Shares.audiences()),
      text.("thread_id", nullable: true),
      text.("kind", enum: Prima.CredentialKinds.shareable()),
      text.("provider_hint", description: "Empty when none"),
      Arg.new("field_names", {:array, Arg.new(nil, :string)}, required: true),
      Arg.new("destination", {:map, Arg.new(nil, :json)},
        required: true,
        nullable: true,
        description: "Where the key may go; null when it cannot be read"
      ),
      text.("binding_digest", []),
      text.("status", enum: ["active"]),
      Arg.new("attach_only", :boolean, required: true),
      Arg.new("used_today", :integer,
        required: true,
        description: "Your requests through it today"
      ),
      Arg.new("person_daily", :integer,
        required: true,
        nullable: true,
        description: "The most you may make in a day; null for no limit"
      )
    ]
  end

  defp status(value), do: Prima.Arg.new("status", :string, required: true, enum: [value])

  defp visits(description),
    do:
      Prima.Arg.new("visits", {:array, Prima.Arg.new(nil, :string)},
        required: true,
        description: description
      )

  defp day, do: Prima.Arg.new("day", :string, required: true, description: "YYYY-MM-DD")

  def handle(%Context{} = ctx, %{"action" => "create"} = args) do
    params = %{
      entry_id: args["entry_id"],
      tincture: args["tincture"],
      audience: args["audience"],
      thread_id: args["thread_id"],
      person_daily: args["person_daily"],
      total_daily: args["total_daily"]
    }

    case Shares.create(ctx, params) do
      {:ok, share} -> {:ok, %{share: share}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    case Shares.list(ctx) do
      {:ok, shares} -> {:ok, %{shares: shares}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "set_audience", "share_id" => id} = args)
      when is_binary(id) do
    with {:ok, expected} <- expected("set_audience", args) do
      params = %{
        share_id: id,
        audience: args["audience"],
        thread_id: args["thread_id"],
        expected: expected
      }

      case Shares.set_audience(ctx, params) do
        {:ok, change} ->
          {:ok, Map.merge(%{status: "updated", share_id: id}, change_answer(change))}

        {:error, reason} ->
          {:error, fmt(reason)}
      end
    end
  end

  def handle(%Context{} = ctx, %{"action" => "set_caps", "share_id" => id} = args)
      when is_binary(id) do
    params = %{
      share_id: id,
      person_daily: args["person_daily"],
      total_daily: args["total_daily"]
    }

    case Shares.set_caps(ctx, params) do
      {:ok, changed} -> {:ok, %{status: "updated", share_id: id, changed: changed == :changed}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "revoke", "share_id" => id} = args)
      when is_binary(id) do
    with {:ok, expected} <- expected("revoke", args) do
      case Shares.revoke(ctx, id, expected) do
        {:ok, revoked} ->
          {:ok, Map.merge(%{status: "revoked", share_id: id}, revoked_answer(revoked))}

        {:error, reason} ->
          {:error, fmt(reason)}
      end
    end
  end

  def handle(%Context{} = ctx, %{"action" => "usage", "share_id" => id, "days" => days})
      when is_binary(id) do
    case Shares.usage(ctx, id, days) do
      {:ok, usage} -> {:ok, Map.put(usage, :share_id, id)}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "offered"}) do
    case Shares.offered_with_use(ctx) do
      {:ok, shares} -> {:ok, %{shares: shares}}
      {:error, reason} -> {:error, fmt(reason)}
    end
  end

  def handle(_ctx, %{"action" => "usage"}),
    do: {:error, {:invalid_argument, "usage requires share_id and days"}}

  def handle(_ctx, %{"action" => action}) when action in ~w(set_audience set_caps revoke),
    do: {:error, {:invalid_argument, "#{action} requires share_id"}}

  def handle(_ctx, _args),
    do: {:error, Prima.Provider.invalid_action("share", action_enum())}

  # ---------------------------------------------------------------------------

  # The names a share's card shows (`Sanctum.Shares`): the audience and
  # its chat, and a tincture's reagents and its owner's standing answers by
  # kind.
  # ---------------------------------------------------------------------------
  # What a move or a revoke takes, before and after
  # ---------------------------------------------------------------------------

  @doc false
  # What moving the share would take now, as its owner reads it
  # (`Sanctum.Shares.audience_change/4`), for a tincture's request card to
  # show; and, from what the move answered, what it took.
  def described_audience(%Context{} = ctx, %{"share_id" => id} = args) when is_binary(id) do
    with {:ok, expected} <- expected("set_audience", args) do
      audience = %{audience: args["audience"], thread_id: args["thread_id"]}

      case Shares.audience_change(ctx, id, audience, expected) do
        {:ok, change} -> {:ok, %{details: Shares.change_details(change), takes: %{}}}
        {:error, reason} -> {:error, fmt(reason)}
      end
    end
  end

  def described_audience(_ctx, _args),
    do: {:error, {:invalid_argument, "set_audience requires share_id"}}

  @doc false
  def described_audience(_ctx, _args, %{direction: _, from: _, to: _} = moved) do
    kept = Map.take(moved, [:direction, :from, :to, :line, :visits])
    {:ok, %{details: Shares.change_details(kept), kept: kept}}
  end

  def described_audience(_ctx, _args, _other), do: {:error, :unreadable}

  @doc false
  # What revoking the share would take now: the thing shared, by its name,
  # and who it is offered to; and, after, what the revoke took.
  def described_revoke(%Context{} = ctx, %{"share_id" => id} = args) when is_binary(id) do
    with {:ok, expected} <- expected("revoke", args) do
      case Shares.revocation(ctx, id, expected) do
        {:ok, %{shared: shared, audience: offered_to}} ->
          {:ok, %{details: %{"shared" => shared, "offered_to" => offered_to}, takes: %{}}}

        {:error, reason} ->
          {:error, fmt(reason)}
      end
    end
  end

  def described_revoke(_ctx, _args), do: {:error, {:invalid_argument, "revoke requires share_id"}}

  @doc false
  def described_revoke(_ctx, _args, %{shared: _, offered_to: _, visits: _} = revoked) do
    kept = Map.take(revoked, [:shared, :offered_to, :visits])

    {:ok,
     %{
       details: %{
         "shared" => kept.shared,
         "offered_to" => kept.offered_to,
         "visits" => lines(kept.visits)
       },
       kept: kept
     }}
  end

  def described_revoke(_ctx, _args, _other), do: {:error, :unreadable}

  defp change_answer(change), do: %{change | direction: Atom.to_string(change.direction)}

  defp revoked_answer(%{shared: shared, audience: audience, visits: visits}),
    do: %{shared: shared, offered_to: audience, visits: visits}

  defp lines([]), do: "none"
  defp lines(lines), do: lines

  # Who a share reaches, read first; what a tincture's share runs on its
  # owner's behalf (its card), last.
  defp audience_labels, do: [{"audience", "Shared with"}, {"chat", "The chat"}]

  defp card_labels do
    [
      {"reagents", "Reagents it runs"},
      {"reagents_more", "More reagents"},
      {"addresses", "Addresses it may reach"},
      {"addresses_more", "More addresses"},
      {"keys", "Keys it may use"},
      {"keys_more", "More keys"},
      {"storage", "Storage it may use"},
      {"storage_more", "More storage"},
      {"secrets", "Secrets it is handed"},
      {"secrets_more", "More secrets"}
    ]
  end

  # The audience a set_audience or revoke call was decided against, held
  # to its shape before Sanctum is called: present and a record. Whether it
  # is an audience a share may hold is Sanctum's (`:invalid_expected`).
  defp expected(_action, %{"expected" => %{} = expected}),
    do: {:ok, %{audience: expected["audience"], thread_id: expected["thread_id"]}}

  defp expected(_action, %{"expected" => _not_a_record}),
    do:
      {:error,
       {:invalid_argument, "invalid_expected: expected is a record of audience and thread_id"}}

  defp expected(action, _args),
    do:
      {:error,
       {:invalid_argument,
        "expected_required: #{action} names the audience it was decided against, " <>
          "as expected"}}

  # The confirmation signal, whose id the surface confirms, and the typed
  # refusals the gate's vocabulary renders pass as they are.
  defp fmt({:confirmation_required, payload} = signal)
       when Prima.ConsentSignal.is_signal(:confirmation_required, payload),
       do: signal

  defp fmt(reason) when reason in [:not_found, :unavailable, :denied], do: reason

  defp fmt({:conflict, message} = conflict) when is_binary(message), do: conflict

  defp fmt(:conflict),
    do:
      {:conflict, "conflict: the share changed since it was read; read it again and decide anew"}

  # The interactive class, refused as the gate refuses it.
  defp fmt({:surface_not_permitted, _method} = refusal), do: {:consent_class_required, refusal}

  defp fmt(refusal)
       when refusal in [:guest_plane, :not_authenticated, :anonymous, :not_standing],
       do: {:consent_class_required, refusal}

  defp fmt(reason) when reason in [:anonymous_denied, :no_person],
    do: {:consent_class_required, :anonymous}

  defp fmt(:not_own_athanor),
    do:
      {:invalid_argument,
       "not_own_athanor: a key is shared, and its shares read and managed, from your own " <>
         "athanor"}

  defp fmt(:source_required),
    do:
      {:invalid_argument,
       "source_required: name exactly one of entry_id, the entry to share, and tincture, " <>
         "the tincture to share"}

  defp fmt(:invalid_tincture),
    do: {:invalid_argument, "invalid_tincture: name the tincture as t:<publisher>.<name>"}

  defp fmt(:share_required), do: {:invalid_argument, "share_required: name the share by its id"}

  defp fmt(:invalid_audience),
    do:
      {:invalid_argument,
       "invalid_audience: audience is everyone with no thread_id, or thread with the " <>
         "thread_id of a shared thread you sit in"}

  defp fmt(:invalid_expected),
    do:
      {:invalid_argument,
       "invalid_expected: expected is the audience the change was decided against, " <>
         "everyone with no thread_id or thread with its thread_id"}

  defp fmt(:not_member),
    do:
      {:invalid_argument,
       "not_member: a thread audience names an active shared thread you sit in"}

  defp fmt(:already_shared),
    do: {:conflict, "already_shared: the entry or tincture is already shared with that audience"}

  defp fmt(:invalid_caps),
    do:
      {:invalid_argument,
       "invalid_caps: a cap is a whole number from 0 to #{Arca.Shares.max_cap()}, or null " <>
         "for no limit"}

  defp fmt(:invalid_days),
    do: {:invalid_argument, "invalid_days: days is from 1 to #{Arca.ShareUsage.kept_days()}"}

  defp fmt(:disclosed_not_shareable),
    do:
      {:invalid_argument,
       "disclosed_not_shareable: only an attach-only entry is shared; a disclosed entry " <>
         "hands its value to reagents"}

  defp fmt(:kind_not_shareable),
    do:
      {:invalid_argument,
       "kind_not_shareable: a shared entry is one of " <>
         Enum.join(Prima.CredentialKinds.shareable(), ", ")}

  defp fmt(:destination_incomplete),
    do:
      {:invalid_argument,
       "destination_incomplete: a shared entry's destination names its methods and paths; " <>
         "rebind the entry first"}

  defp fmt({:entry_unavailable, status}) when is_binary(status),
    do: {:invalid_argument, "entry_unavailable: the entry is #{status}"}

  defp fmt({:share_unavailable, status}) when is_binary(status),
    do: {:invalid_argument, "share_unavailable: the share is #{status}"}

  # A row the vocabularies refuse, here or in the store: each field named
  # with its rule, never the value given.
  defp fmt({:invalid, %{} = errors}) when map_size(errors) > 0 do
    rules =
      errors
      |> Enum.sort()
      |> Enum.map_join("; ", fn {field, messages} ->
        "#{field} #{Enum.join(List.wrap(messages), ", ")}"
      end)

    {:invalid_argument, "invalid: " <> rules}
  end

  # A share too long to show whole where it is confirmed, in the
  # confirmation's own sentence.
  defp fmt({:invalid_argument, message} = refusal) when is_binary(message), do: refusal

  defp fmt(:invalid_request),
    do: {:invalid_argument, "invalid_request: the change cannot be confirmed as asked"}

  # A reason this tool has no sentence for is logged by its shape and
  # answered as one word: a reason on a credential's surface is never
  # rendered by inspecting it.
  defp fmt(reason) do
    Logger.warning(
      "[Sanctum.Providers.Share] unrenderable reason: " <> Prima.LoggerContext.shape(reason)
    )

    {:unavailable, "Shares"}
  end

  defp action_enum, do: Prima.Provider.action_enum(definition())
end
