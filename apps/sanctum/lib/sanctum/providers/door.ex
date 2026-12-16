# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Door do
  @moduledoc """
  The `door` tool: the server allowlist — who may sign in here. Platform
  admins only (`scope: :platform` on every action).

  The entry's kind is read from its value (`Sanctum.Door.entry/3`): `*` is the
  wildcard, a person identifier (`per_…`) an identifier, a person's own
  id (`usr_…`) a person, and a handle (`@name`) the identifier the
  registry answers for it (`Sanctum.Handle.identifier/2`), resolved
  before anything is written and written as an identifier entry labelled
  with the handle. The entry keeps the identifier, so a handle the
  registry later gives someone else moves no access; `list` shows the
  label beside the identifier. Each entry `list` and `requests` answer
  carries the `name` of whom it names, when one is known: its label, else
  the name the person it names holds here; a deny naming a person this
  CYFR holds carries `person`, their id, which an administrator's removal
  of their disk names (`programs.remove_disk`); and a request a member
  asked for carries `asked_by_name`, theirs.

  `allow` writes an allow of an identifier or `*`, by which the door
  admits an account at sign-in. Every person here is an account's, and the
  door admits a person only by their account's identifier: one with no
  identity row names no account and is refused (`Sanctum.Door`), so an
  allow never names a person's own id.
  `deny` writes a sticky exclusion of a person or an identifier, ejects
  the person when they are already known
  (`Sanctum.Tenancy.Users.deny/2`) and withdraws the invitations the
  identifier holds in shared threads either way
  (`Sanctum.SharedThreads.withdraw_identifier/2`); `remove` deletes an entry — and,
  when it was an allow, ejects everyone the door would now refuse
  (`Sanctum.Door.reconcile/1`), which is the only way `*` is covered,
  since it names nobody; `list` shows the door; `requests` what is
  waiting on the operator — an identifier someone invited into a thread, or one whose
  sign-in the door refused; `resolve` approves or drops one. `list` also
  answers the people carrying the administrator's mark, as `admins`, each
  `shown` as the confirmation of a change to them shows them.

  `mark_admin` makes another person of this CYFR a platform administrator
  and writes their identifier's allow; `clear_admin` takes the mark away,
  never the last one (`Sanctum.Tenancy.Users.mark_platform_admin/3`,
  `clear_platform_admin/2`). Each is a sensitive change
  (`platform_admin_marking`): the administrator's fresh confirmation names
  the person as the allowlist does, by their name here or else by their
  account's identifier, never by their id (`Sanctum.Consent.Authz.confirm/3`).

  Each change declares the `words` a person is asked with before it, and
  answers `message`, its one sentence of what it did and took (who was
  signed out, what was withdrawn, that removed thread seats are not
  restored), which every caller shows as it is. A change written whose
  people did not all move answers a refusal whose sentence says what was
  written and what was not.
  """

  require Logger

  @not_restored "denied people were not restored and stay denied"

  alias Prima.{Arg, Operation}
  alias Sanctum.Consent.Authz
  alias Sanctum.Context
  alias Sanctum.Door
  alias Sanctum.Door.Store
  alias Sanctum.Tenancy.Users

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    Operation.tool(
      [
        Operation.new("door", "list", "List sign-in allowlist entries", [],
          scope: :platform,
          kind: :read,
          planes: [:external],
          answers: [
            Arg.new(
              "allowlist",
              {:record,
               [
                 Arg.new("entries", {:array, Arg.new(nil, {:record, entry_fields(:listed)})},
                   required: true,
                   description: "Newest first, asked-for ones among them"
                 ),
                 Arg.new("count", :integer, required: true),
                 Arg.new(
                   "admins",
                   {:array,
                    Arg.new(
                      nil,
                      {:record,
                       [
                         Arg.new("user_id", :string, required: true),
                         Arg.new("shown", :string,
                           required: true,
                           description: "@name, or the account's identifier"
                         )
                       ]}
                    )},
                   required: true,
                   description: "The platform administrators, oldest mark first"
                 )
               ]},
              description: "Every entry of the allowlist, and the administrators"
            )
          ]
        ),
        Operation.new("door", "requests", "List sign-in requests", [],
          scope: :platform,
          kind: :read,
          planes: [:external],
          answers: [
            Arg.new(
              "asked",
              {:record,
               [
                 Arg.new("requests", {:array, Arg.new(nil, {:record, entry_fields(:requested)})},
                   required: true,
                   description: "Oldest first"
                 ),
                 Arg.new("count", :integer, required: true)
               ]},
              description: "The identifiers waiting to be let in"
            )
          ]
        ),
        Operation.new(
          "door",
          "allow",
          "Allow sign-in",
          [
            Arg.new("value", :string,
              required: true,
              description:
                "A person identifier (per_…), a handle (@name) or * to allow; a person's id (usr_…), a person identifier or a handle to deny. A handle is resolved at the registry and its identifier written, labelled with the handle (allow, deny)"
            ),
            Arg.new("note", :string, nullable: true, description: "Why (allow, deny)"),
            Arg.new("resolved", :string,
              description:
                "What value named when the change was asked about: the identifier a handle named, else value itself. A value that names something else now is refused and nothing is written (allow, deny)"
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          words: %{
            title: "Allow sign-in for",
            sentence:
              "They may sign in here. A person denied before gets their own athanor back; " <>
                "the thread seats the deny removed are not restored."
          },
          answers: [
            Arg.new(
              "entry",
              {:record,
               entry_fields(:allowed) ++
                 [
                   said(),
                   Arg.new("restored", :integer,
                     min: 1,
                     max: 1,
                     description:
                       "Present when a person kept out before got their own athanor back; " <>
                         "note then says so"
                   )
                 ]},
              description: "The entry written, and what it did"
            )
          ]
        ),
        Operation.new(
          "door",
          "deny",
          "Deny sign-in",
          [
            Arg.new("value", :string,
              required: true,
              description:
                "A person identifier (per_…), a handle (@name) or * to allow; a person's id (usr_…), a person identifier or a handle to deny. A handle is resolved at the registry and its identifier written, labelled with the handle (allow, deny)"
            ),
            Arg.new("note", :string, nullable: true, description: "Why (allow, deny)"),
            Arg.new("resolved", :string,
              description:
                "What value named when the change was asked about: the identifier a handle named, else value itself. A value that names something else now is refused and nothing is written (allow, deny)"
            )
          ],
          scope: :platform,
          reduces_authority: true,
          kind: :destructive,
          planes: [:external],
          words: %{
            title: "Deny sign-in for",
            sentence:
              "Their sessions and API keys here end and their athanor is archived; their seats " <>
                "in shared threads are removed for good and the invitations they hold are withdrawn. " <>
                "One-to-one talks with them, yours too, leave everyone's lists for good, and the " <>
                "files they offered that nobody has accepted yet are taken back."
          },
          answers: [
            Arg.new(
              "entry",
              {:record,
               entry_fields(:denied) ++
                 [
                   Arg.new("ejected", :integer,
                     required: true,
                     min: 0,
                     max: 1,
                     description: "How many people were signed out"
                   ),
                   Arg.new("invites_withdrawn", :integer,
                     required: true,
                     min: 0,
                     description: "How many invitations they held went"
                   ),
                   said()
                 ]},
              description: "The entry written, and what it did"
            )
          ]
        ),
        Operation.new(
          "door",
          "remove",
          "Remove a sign-in allowlist entry",
          [
            Arg.new("id", :string, required: true, description: "Entry id (remove, resolve)"),
            Arg.new("effect", :string,
              required: true,
              description:
                "The entry's effect as door.list shows it: only an entry still of that effect is removed (remove)",
              enum: ["allow", "deny"]
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          words: %{
            title: "Remove the allowlist entry for",
            sentence:
              "Removing an allow signs out everyone the door no longer admits, ending their " <>
                "sessions and API keys here. Removing a deny lets the person sign in again " <>
                "wherever * or an allow admits them; the thread seats it removed are not restored."
          },
          answers: [
            Arg.new(
              "gone",
              {:record,
               [
                 Arg.new("id", :string, required: true),
                 Arg.new("removed", :boolean, required: true),
                 Arg.new("ejected", :integer,
                   required: true,
                   min: 0,
                   description: "How many people the door no longer admits were signed out"
                 ),
                 said(),
                 Arg.new("restored", :integer,
                   min: 1,
                   max: 1,
                   description:
                     "Present when a person kept out before got their own athanor back; " <>
                       "note then says so"
                 ),
                 Arg.new("note", :string, description: "Present beside restored")
               ]},
              description: "The entry taken away, and what it did"
            )
          ]
        ),
        Operation.new(
          "door",
          "resolve",
          "Resolve a sign-in request",
          [
            Arg.new("id", :string, required: true, description: "Entry id (remove, resolve)"),
            Arg.new("decision", :string,
              required: true,
              description: "For resolve",
              enum: ["allow", "reject"]
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          answers: [
            Arg.new("entry", {:record, entry_fields(:resolved)},
              description: "The identifier let in, by that decision: its entry"
            ),
            Arg.new(
              "rejected",
              {:record,
               [
                 Arg.new("id", :string, required: true),
                 Arg.new("rejected", :boolean, required: true)
               ]},
              description: "The ask dropped, by that decision"
            )
          ]
        ),
        Operation.new(
          "door",
          "mark_admin",
          "Make a person a platform administrator",
          [
            Arg.new("person", :string,
              required: true,
              description:
                "A person of this CYFR: their id (usr_…), their account's identifier (per_…) or the name they hold here (@name) (mark_admin, clear_admin)"
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          words: %{
            title: "Give administrator rights to",
            sentence:
              "They may change this CYFR's settings for everyone on it, and take these rights " <>
                "from any other administrator, you included. You may take them back."
          },
          answers: [admin_answer()]
        ),
        Operation.new(
          "door",
          "clear_admin",
          "Take a person's platform administrator mark away",
          [
            Arg.new("person", :string,
              required: true,
              description:
                "A person of this CYFR: their id (usr_…), their account's identifier (per_…) or the name they hold here (@name) (mark_admin, clear_admin)"
            )
          ],
          scope: :platform,
          reduces_authority: true,
          kind: :write,
          planes: [:external],
          destroys: "person",
          words: %{
            title: "Take administrator rights from",
            sentence:
              "They no longer change this CYFR's settings for everyone on it, and keep their " <>
                "account here."
          },
          answers: [admin_answer()]
        )
      ],
      description:
        "Who may sign in to this server — platform admins only. An account signs in when `*` or an allow names its identifier, and a deny wins over both; setup and a redeemed invitation write the allow of the account they admit. A deny names a person or an identifier, stays until it is removed and ejects the person; an allow or a deny by handle (@name) writes the identifier the handle names. Requests are identifiers members invited or whose sign-in the allowlist refused.",
      title: "Server Allowlist"
    )
  end

  # What door's actions answer: an entry as `render/2` shows it (times
  # ISO 8601; a key it has no value for is absent, not null, but for the
  # three always written), the sentence a change says, and an
  # administrator's mark. No word of an entry names an action: a view of
  # the tool shows these to a caller shown only some of its actions.
  # Each operation declares the entry its handler guarantees
  # (`render/2` below): a request is an identifier asked for; an allow
  # names an identifier or *, a deny a person or an identifier
  # (`Arca.Doors.kinds/1`); only a deny names the person it keeps out,
  # and an allow written by resolving a request names who asked and who
  # let them in. The full list's effect and status are plain strings:
  # their values are `Arca.Schemas.ServerAllowlistEntry`'s, which Arca's
  # boundary does not export.
  defp entry_fields(:listed),
    do:
      entry_fields(
        kind: Arca.Doors.kinds(),
        effect: nil,
        status: nil,
        person: true,
        asked_by: true
      )

  defp entry_fields(:requested),
    do:
      entry_fields(
        kind: ["identifier"],
        effect: ["allow"],
        status: ["requested"],
        requested_by: :present,
        asked_by: true
      )

  defp entry_fields(:allowed),
    do:
      entry_fields(
        kind: Arca.Doors.kinds("allow"),
        effect: ["allow"],
        status: ["allowed"],
        asked_by: true
      )

  defp entry_fields(:denied),
    do:
      entry_fields(
        kind: Arca.Doors.kinds("deny"),
        effect: ["deny"],
        status: ["allowed"],
        person: true
      )

  defp entry_fields(:resolved),
    do:
      entry_fields(
        kind: ["identifier"],
        effect: ["allow"],
        status: ["allowed"],
        requested_by: :present,
        added_by: :present,
        asked_by: true
      )

  defp entry_fields(opts) do
    text = fn name, more -> Arg.new(name, :string, more) end

    vocabulary = fn name, values, description ->
      if values,
        do: text.(name, required: true, enum: values),
        else: text.(name, required: true, description: description)
    end

    present = fn key -> if opts[key] == :present, do: [], else: [nullable: true] end

    [
      text.("id", required: true),
      vocabulary.("kind", opts[:kind], nil),
      text.("value",
        required: true,
        description: "*, an identifier (per_…) or a user id (usr_…)"
      ),
      vocabulary.("effect", opts[:effect], nil),
      vocabulary.("status", opts[:status], "allowed or requested"),
      text.(
        "requested_by",
        [required: true, description: "Who asked to be let in"] ++ present.(:requested_by)
      ),
      text.("added_by", [required: true] ++ present.(:added_by)),
      text.("note", required: true, nullable: true),
      text.("created_at", required: true, description: "ISO 8601"),
      text.("label", description: "The handle it was written by, without its @"),
      text.("name", description: "The name it is shown by, without its @")
    ] ++
      if(opts[:person],
        do: [
          text.("person", description: "The user id of the person it keeps out, when one is here")
        ],
        else: []
      ) ++
      if(opts[:asked_by],
        do: [
          text.("asked_by_name", description: "The name of the person who asked, when one did")
        ],
        else: []
      )
  end

  defp said,
    do: Arg.new("message", :string, required: true, description: "The sentence of what it did")

  defp admin_answer,
    do:
      Arg.new(
        "mark",
        {:record,
         [
           Arg.new("user_id", :string, required: true),
           Arg.new("platform_admin", :boolean, required: true),
           said()
         ]},
        description: "The person's administrator mark as it now stands"
      )

  def handle(%Context{instance: instance}, %{"action" => "list"}) do
    with {:ok, entries} <- stored(Store.list(instance)),
         {:ok, admins} <- admins(instance) do
      {:ok,
       %{
         entries: Enum.map(entries, &render(instance, &1)),
         count: length(entries),
         admins: admins
       }}
    end
  end

  def handle(%Context{instance: instance}, %{"action" => "requests"}) do
    with {:ok, requests} <- stored(Store.requests(instance)) do
      {:ok, %{requests: Enum.map(requests, &render(instance, &1)), count: length(requests)}}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "allow", "value" => value} = args)
      when is_binary(value) do
    with {:ok, kind, value, label} <- Door.entry(ctx.instance, value, "allow"),
         :ok <- as_asked(args, value, label, "allow") do
      case Store.allow(ctx.instance, kind, value, ctx.user_id,
             note: Map.get(args, "note"),
             label: label
           ) do
        {:ok, entry} ->
          Sanctum.Notify.allowlist_changed(ctx.instance)

          # A person denied earlier may sign in again and their own athanor
          # reopens; the thread seats the deny removed stay removed — a
          # thread's people add them again. Said in the result, not left to guess.
          case denied_users(ctx.instance, kind, value) do
            {:ok, restored} ->
              failed = refused(restored, &Users.allow(ctx.instance, &1))

              with {:ok, done} <-
                     admitted(
                       ctx.instance,
                       kind,
                       value,
                       "Sign-in is allowed",
                       "The allow is written"
                     ) do
                partial(
                  failed,
                  restored,
                  done,
                  @not_restored,
                  render(ctx.instance, entry)
                  |> with_restore_note(restored)
                  |> said(done <> ".")
                )
              end

            {:error, :unavailable} ->
              unread(
                "Sign-in is allowed",
                "a denied one was not restored; allow again once it answers"
              )
          end

        {:error, reason} ->
          refusal("allow", value, reason)
      end
    end
  end

  def handle(%Context{} = ctx, %{"action" => "deny", "value" => value} = args)
      when is_binary(value) do
    with {:ok, kind, value, label} <- Door.entry(ctx.instance, value, "deny"),
         :ok <- as_asked(args, value, label, "deny") do
      case Store.deny(ctx.instance, kind, value, ctx.user_id,
             note: Map.get(args, "note"),
             label: label
           ) do
        {:ok, entry} ->
          Sanctum.Notify.allowlist_changed(ctx.instance)

          # An identifier nobody here holds can still hold invitations in
          # shared threads. `Users.deny/2` withdraws them for a person it
          # knows; for an identifier it does not, this is the whole eject.
          # The invitations are withdrawn first, so the count is of what this
          # call withdrew, whoever the deny names.
          with {:ok, denied} <- known_users(ctx.instance, kind, value),
               {:ok, withdrawn} <- withdraw_pending(ctx.instance, kind, value) do
            results = Enum.map(denied, &{&1, Users.deny(ctx.instance, &1)})

            failed =
              for {user, {:error, reason}} <- results,
                  do: {user, Sanctum.Refusals.classify(reason)}

            # Signed out: the people whose sessions or keys this call ended,
            # never one an earlier deny already took them from.
            signed_out = Enum.count(results, &match?({_user, {:ok, %{ended: n}}} when n > 0, &1))

            done =
              "Sign-in is denied: #{counted(signed_out)} signed out and " <>
                "#{invitations(withdrawn)} withdrawn"

            rendered =
              render(ctx.instance, entry)
              |> Map.put(:ejected, signed_out)
              |> Map.put(:invites_withdrawn, withdrawn)
              |> Map.put(:message, done <> ".")

            # The entry is written (the door is shut) but a person's sessions,
            # keys or rows may survive — say so rather than report a clean
            # eject, and say what did happen beside it.
            partial(failed, denied, done, "known people were not ejected", rendered)
          else
            {:error, :unavailable} ->
              unread(
                "Sign-in is denied",
                "nobody was ejected and no invitation withdrawn; deny again once it answers"
              )
          end

        {:error, reason} ->
          refusal("deny", value, reason)
      end
    end
  end

  def handle(%Context{instance: instance}, %{"action" => "remove", "id" => id, "effect" => effect})
      when is_binary(id) and effect in ["allow", "deny"] do
    # What follows the removal is decided by the entry as it stood when it
    # was removed, read in the removal's own transaction, which removes it
    # only while it is the effect its remover was shown.
    with {:ok, entry} <- Store.remove(instance, id, effect) do
      # Removing a deny is letting the person back through: undo what the
      # deny did to their account, exactly as `allow` does — otherwise they
      # stay `denied` with no entry left to explain why.
      restored =
        if entry.effect == "deny",
          do: denied_users(instance, entry.kind, entry.value),
          else: {:ok, []}

      # Removing an allow is closing the door on whoever it admitted, and the
      # credentials it issued would otherwise outlive it by their whole TTL.
      # `Door.reconcile/1` re-asks the door about everyone rather than guess
      # which entry admitted whom — the only way `*` is covered, since it
      # names nobody. Standing is untouched: this closes a door, it does not
      # deny a person.
      {:ok, walked} =
        if entry.effect == "allow",
          do: Door.reconcile(instance),
          else: {:ok, %{signed_out: 0, failed: [], unchecked: 0, unread: false}}

      Sanctum.Notify.allowlist_changed(instance)

      case restored do
        {:ok, restored} ->
          failed = refused(restored, &Users.allow(instance, &1))

          with :ok <- signed_out(walked),
               {:ok, done} <- removal_said(instance, entry, walked.signed_out) do
            partial(
              failed,
              restored,
              String.trim_trailing(done, "."),
              @not_restored,
              %{id: id, removed: true, ejected: walked.signed_out}
              |> with_restore_note(restored)
              |> said(done)
            )
          end

        {:error, :unavailable} ->
          unread(
            "The entry is removed",
            "a denied one stays denied; allow them to let them back in"
          )
      end
    else
      {:error, reason} -> refusal("remove", id, reason)
    end
  end

  def handle(%Context{} = ctx, %{"action" => "resolve", "id" => id, "decision" => decision})
      when is_binary(id) and decision in ["allow", "reject"] do
    result = Store.resolve(ctx.instance, id, String.to_existing_atom(decision), ctx.user_id)
    Sanctum.Notify.allowlist_changed(ctx.instance)

    case result do
      {:ok, entry} ->
        {:ok, render(ctx.instance, entry)}

      :ok ->
        {:ok, %{id: id, rejected: true}}

      {:error, reason} ->
        refusal("resolve", id, reason)
    end
  end

  def handle(%Context{} = ctx, %{"action" => action, "person" => value})
      when action in ["mark_admin", "clear_admin"] and is_binary(value) do
    with {:ok, user} <- person_for(ctx.instance, value),
         {:ok, shown} <- shown(ctx.instance, user, action, value),
         :ok <-
           Authz.confirm(ctx, :platform_admin_marking, %{
             operation: Prima.OperationName.name("door", action),
             arguments: %{"person" => value},
             resource: shown
           }) do
      result =
        case action do
          "mark_admin" -> Users.mark_platform_admin(ctx.instance, user, ctx.user_id)
          "clear_admin" -> Users.clear_platform_admin(ctx.instance, user, ctx.user_id)
        end

      case result do
        {:ok, row} ->
          Sanctum.Notify.allowlist_changed(ctx.instance)

          {:ok,
           %{
             user_id: row.id,
             platform_admin: not is_nil(row.platform_admin_at),
             message: marked(action, shown)
           }}

        {:error, reason} ->
          refusal(action, value, reason)
      end
    end
  end

  def handle(_ctx, %{"action" => action}) when action in ["mark_admin", "clear_admin"],
    do: {:error, {:invalid_argument, "Missing required argument: person"}}

  def handle(_ctx, %{"action" => action}) when action in ["allow", "deny"],
    do: {:error, {:invalid_argument, "Missing required argument: value"}}

  def handle(_ctx, %{"action" => "remove"}),
    do: {:error, {:invalid_argument, "Missing required arguments: id, effect (allow | deny)"}}

  def handle(_ctx, %{"action" => "resolve"}),
    do: {:error, {:invalid_argument, "Missing required arguments: id, decision (allow | reject)"}}

  def handle(_ctx, %{"action" => action}), do: {:error, {:unknown_action, "door.#{action}"}}
  def handle(_ctx, _args), do: {:error, :action_missing}

  # A change asked about one account acts on that account alone: the page
  # resolves a handle once, at the question, and sends what it resolved;
  # a handle the registry has given someone else since is refused here,
  # before anything is written.
  defp as_asked(%{"resolved" => shown}, value, _label, _effect)
       when not is_binary(shown) or shown == value,
       do: :ok

  defp as_asked(%{"resolved" => _shown}, _value, label, effect) do
    named = if is_binary(label), do: "@" <> label, else: "That value"

    {:error,
     {:conflict,
      "#{named} names another account now than the one you were asked about: nothing was " <>
        if(effect == "allow", do: "allowed", else: "denied")}}
  end

  defp as_asked(_args, _value, _label, _effect), do: :ok

  # The people an entry names, when they are already known here.
  # Allowing a denied person back reopens their own athanor only; the
  # result says what did not come back so the operator re-adds them where
  # they belong.
  defp with_restore_note(result, []), do: result

  defp with_restore_note(result, restored) do
    Map.merge(result, %{
      restored: length(restored),
      note: "Their own athanor is reopened; thread seats removed by the deny are not restored"
    })
  end

  # The owner's one sentence of what a write did, which every caller shows
  # as it is: `done`, then the restore's note when the write let someone
  # back in.
  defp said(%{restored: _, note: note} = result, done),
    do: Map.put(result, :message, "#{done} #{note}.")

  defp said(result, done), do: Map.put(result, :message, done)

  # What a removal says it did: an allow's, who it signed out; a deny's,
  # whether the person it named may sign in now, read from the door after
  # the removal and its restore, naming the deny that still holds.
  defp removal_said(_instance, %{effect: "allow"}, ejected),
    do: {:ok, "The entry is removed: #{counted(ejected)} the door no longer admits signed out."}

  defp removal_said(instance, entry, _ejected) do
    with {:ok, done} <-
           admitted(
             instance,
             entry.kind,
             entry.value,
             "The entry is removed",
             "The entry is removed"
           ),
         do: {:ok, done <> "."}
  end

  defp marked("mark_admin", shown), do: "#{shown} is an administrator here."

  defp marked("clear_admin", shown),
    do: "#{shown} is no longer an administrator here and keeps their account."

  defp counted(1), do: "1 person"
  defp counted(count), do: "#{count} people"

  defp invitations(1), do: "1 invitation"
  defp invitations(count), do: "#{count} invitations"

  # `transition` (`Users.deny/2` or `Users.allow/2`) run for each person,
  # answering the ones it refused, each with its refusal.
  defp refused(people, transition) do
    for user <- people,
        {:error, reason} <- [transition.(user)],
        do: {user, Sanctum.Refusals.classify(reason)}
  end

  # What an entry's write answers once it has moved its people: its result
  # when every person moved, else one refusal of the first failure's class
  # whose sentence says the write stands and names each person who did not
  # move with their own refusal's sentence.
  defp partial([], _people, _done, _left, result), do: {:ok, result}

  defp partial([{_user, first} | _] = failed, people, done, left, _result) do
    reasons =
      Enum.map_join(failed, "; ", fn {user, refusal} -> "#{user.id}: #{refusal.message}" end)

    {:error,
     %{
       first
       | message: "#{done}, but #{length(failed)} of #{length(people)} #{left} — #{reasons}"
     }}
  end

  # What an entry's write answers when the people it names, or their
  # invitations, could not be read: the write stands, and nothing was done
  # to them, which the sentence says rather than report a clean result.
  defp unread(done, left) do
    refusal = Sanctum.Refusals.classify({:unavailable, "The people this entry names"})

    {:error,
     %{refusal | message: "#{done}, but the people it names could not be read, so #{left}"}}
  end

  # Every invitation the identifier still holds, withdrawn once; the count
  # is what a pending seat cost.
  defp withdraw_pending(instance, "identifier", value) do
    case Sanctum.SharedThreads.withdraw_identifier(instance, value) do
      {:ok, count} -> {:ok, count}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp withdraw_pending(instance, "person", user_id) do
    case Users.identifier(instance, user_id) do
      {:ok, identifier} -> withdraw_pending(instance, "identifier", identifier)
      {:error, :not_found} -> {:ok, 0}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp withdraw_pending(_instance, _kind, _value), do: {:ok, 0}

  # What a change says of the people its entry names, read from the door
  # after the write by the one admission rule (`Sanctum.Door`): `allowed`
  # when they may sign in; else `lead` and that they stay denied, naming
  # the deny that still holds when one does (a person whose own restore was
  # refused stays denied by their standing alone), or that they still may
  # not sign in. A clause, without its full stop.
  defp admitted(instance, kind, value, allowed, lead) do
    admission =
      case known_users(instance, kind, value) do
        {:ok, [user]} ->
          {Door.admit_person(instance, user), user.id, value}

        {:ok, []} when kind == "identifier" ->
          {Door.admit_identifier(instance, value), nil, value}

        {:ok, []} ->
          {{:ok, :allowed}, nil, value}

        {:error, :unavailable} ->
          {{:error, :unavailable}, nil, value}
      end

    case admission do
      {{:ok, :allowed}, _user_id, _identifier} ->
        {:ok, allowed}

      {{:error, :denied}, user_id, identifier} ->
        with {:ok, deny} <- deny_naming(instance, user_id, identifier),
             do: {:ok, stay_denied(lead, deny)}

      {{:error, :not_allowed}, _user_id, _identifier} ->
        {:ok, "#{lead}; they still may not sign in here"}

      {{:error, :unavailable}, _user_id, _identifier} ->
        unread(lead, "whether they may sign in now is not known")
    end
  end

  defp stay_denied(lead, nil), do: "#{lead}; they stay denied"

  defp stay_denied(lead, deny),
    do: "#{lead}; they stay denied: the deny of #{deny} still holds, remove it to let them in"

  # The deny entry naming the person `user_id` or the identifier, as the
  # allowlist names it, or nil when none does.
  defp deny_naming(instance, user_id, identifier) do
    with {:ok, entries} <- stored(Store.list(instance)) do
      case Enum.find(entries, fn entry ->
             entry.effect == "deny" and
               entry.value in Enum.reject([user_id, identifier], &is_nil/1)
           end) do
        %{label: label, value: value} when is_binary(label) -> {:ok, "@#{label} (#{value})"}
        %{value: value} -> {:ok, value}
        nil -> {:ok, nil}
      end
    end
  end

  # A removal whose walk did not all happen says the entry is removed and
  # each part that did not: who could not be signed out, whose keys could
  # not be retired after their sessions ended, and how many people could
  # not be checked (or that it is not known how many), who stay signed in
  # until the door is asked about them again. None of it is counted as done.
  defp signed_out(%{failed: [], unchecked: 0, unread: false}), do: :ok

  defp signed_out(walked) do
    parts =
      Enum.map(walked.failed, &not_signed_out/1) ++
        if(walked.unchecked > 0,
          do: ["#{counted(walked.unchecked)} could not be checked"],
          else: []
        ) ++
        if(walked.unread,
          do: [
            "the people here could not all be read, so it is not known how many could not be checked"
          ],
          else: []
        )

    stay =
      if walked.unchecked > 0 or walked.unread,
        do: "; those not checked stay signed in until the door is asked about them again",
        else: ""

    refusal = Sanctum.Refusals.classify({:unavailable, "Signing out"})

    {:error,
     %{
       refusal
       | message:
           "The entry is removed, but " <>
             Enum.join(parts, "; ") <> stay <> " (#{counted(walked.signed_out)} signed out)"
     }}
  end

  defp not_signed_out({user_id, {:keys_kept, sessions, reason}}) when sessions > 0,
    do:
      "#{user_id}: signed out, but their API keys could not be retired: " <>
        Sanctum.Refusals.classify(reason).message

  defp not_signed_out({user_id, {:keys_kept, _sessions, reason}}),
    do:
      "#{user_id}: their API keys could not be retired: #{Sanctum.Refusals.classify(reason).message}"

  defp not_signed_out({user_id, reason}),
    do: "#{user_id} could not be signed out: #{Sanctum.Refusals.classify(reason).message}"

  # The people an entry names here, or `{:error, :unavailable}` when they
  # could not be read: never none for a read that failed.
  defp known_users(instance, "person", value), do: people(Users.get(instance, value))

  defp known_users(instance, "identifier", value),
    do: people(Users.get_by_identifier(instance, value))

  defp known_users(_instance, _kind, _value), do: {:ok, []}

  defp people({:ok, user}), do: {:ok, [user]}
  defp people({:error, :not_found}), do: {:ok, []}
  defp people({:error, _unanswered}), do: {:error, :unavailable}

  defp denied_users(instance, kind, value) do
    with {:ok, people} <- known_users(instance, kind, value),
         do: {:ok, Enum.filter(people, &(&1.status == "denied"))}
  end

  # A person of this CYFR, by their id, their account's identifier or the
  # name they hold here.
  defp person_for(instance, value) do
    found =
      cond do
        Prima.PersonId.person?(value) ->
          Users.get(instance, value)

        Prima.Identity.Encoding.identifier?(value) ->
          Users.get_by_identifier(instance, value)

        String.starts_with?(value, "@") ->
          Users.get_by_namespace(instance, String.trim_leading(value, "@"))

        true ->
          :unread
      end

    case found do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        {:error, {:not_found, "Person", value}}

      :unread ->
        {:error,
         {:invalid_argument,
          "A person is named by their id (usr_…), their account's identifier (per_…) or their " <>
            "name here (@name)"}}

      {:error, _unanswered} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  @marking ["mark_admin", "clear_admin"]

  # A store's refusal as `action`'s answer, for every handler that writes:
  # `subject` is what the call named (an entry's id, a value, a person).
  # A change decided under this member's slot answers the ownership
  # refusal when a successor took it, having written nothing.
  defp refusal(_action, _subject, :not_owner), do: {:error, Sanctum.Refusals.classify(:not_owner)}

  defp refusal("deny", _subject, :platform_admin),
    do: invalid("That is this server's platform administrator, who is never denied here")

  defp refusal(action, _subject, :platform_admin) when action in ["remove", "resolve"],
    do:
      invalid(
        "That allow lets this server's platform administrator sign in, so it is never removed"
      )

  defp refusal("remove", id, :not_found), do: {:error, {:not_found, "Allowlist entry", id}}

  defp refusal("remove", _id, :changed),
    do:
      {:error,
       {:conflict,
        "The allowlist entry you were shown has changed since (another administrator wrote " <>
          "over it): nothing was removed"}}

  defp refusal("resolve", id, :not_found), do: {:error, {:not_found, "Request", id}}

  defp refusal(action, _subject, :not_found) when action in @marking,
    do: {:error, {:not_found, "Person", nil}}

  defp refusal("resolve", _id, :not_a_request),
    do: invalid("That entry is not a pending request")

  defp refusal(_action, _subject, :last_admin),
    do:
      invalid(
        "That is this CYFR's last platform administrator, whose mark stays; make another " <>
          "person an administrator first"
      )

  # The administrator who asked was no longer one when the change was
  # decided, though their session still read them as one.
  defp refusal(_action, _subject, :not_admin), do: {:error, :platform_admin_required}

  defp refusal(_action, _subject, :not_active),
    do: invalid("That person is denied here; allow them first")

  defp refusal(_action, _subject, {:door, :denied}),
    do: invalid("A deny names that person's account; remove the deny first")

  defp refusal(_action, _subject, :no_account), do: invalid("That person has no account here")

  defp refusal(action, _subject, reason) do
    Logger.error("[Sanctum.Providers.Door] door.#{action} failed: #{inspect(reason)}")

    if action in @marking,
      do: {:error, {:unavailable, "Storage"}},
      else: {:error, {:unavailable, "The sign-in allowlist"}}
  end

  defp invalid(message), do: {:error, {:invalid_argument, message}}

  # A read of the door that did not answer is its refusal, never none.
  defp stored({:ok, entries}), do: {:ok, entries}
  defp stored({:error, :unavailable}), do: {:error, {:unavailable, "The sign-in allowlist"}}

  # The label is a key only when the entry was made from a handle; a name
  # only when one is known.
  defp render(instance, entry) do
    holder = held(instance, entry.kind, entry.value)

    %{
      id: entry.id,
      kind: entry.kind,
      value: entry.value,
      effect: entry.effect,
      status: entry.status,
      requested_by: entry.requested_by,
      added_by: entry.added_by,
      note: entry.note,
      created_at: entry.created_at
    }
    |> then(&if(is_binary(entry.label), do: Map.put(&1, :label, entry.label), else: &1))
    |> known(:name, entry.label || namespace(holder))
    |> known(:person, denied_person(entry, holder))
    |> known(:asked_by_name, asker_name(instance, entry))
  end

  # The person a deny names, by their id, when this CYFR holds them.
  defp denied_person(%{effect: "deny"}, {:ok, %{id: id}}), do: id
  defp denied_person(_entry, _holder), do: nil

  # The administrators as `list` answers them: each one's id and how they
  # are shown (`shown_name/2`). A roster that could not be read, or one
  # administrator whose identity could not be, fails the list rather than
  # showing nobody or someone by their id.
  defp admins(instance) do
    case Users.platform_admins(instance) do
      {:ok, users} -> shown_admins(instance, users)
      {:error, reason} -> refusal("list", nil, reason)
    end
  end

  defp shown_admins(instance, users) do
    users
    |> Enum.reduce_while({:ok, []}, fn user, {:ok, admins} ->
      case shown_name(instance, user) do
        {:ok, shown} -> {:cont, {:ok, [%{user_id: user.id, shown: shown} | admins]}}
        {:error, reason} -> {:halt, refusal("list", user.id, reason)}
      end
    end)
    |> then(fn
      {:ok, admins} -> {:ok, Enum.reverse(admins)}
      refused -> refused
    end)
  end

  defp known(rendered, _key, nil), do: rendered
  defp known(rendered, key, name), do: Map.put(rendered, key, name)

  # The person an entry names, by their id or their account's identifier,
  # as this CYFR holds them.
  defp held(instance, "person", user_id), do: Users.get(instance, user_id)
  defp held(instance, "identifier", identifier), do: Users.get_by_identifier(instance, identifier)
  defp held(_instance, _kind, _value), do: nil

  # A request is asked by a member, by their id, or by the refused account
  # itself, whose name the entry already carries.
  defp asker_name(instance, %{requested_by: "usr_" <> _ = user_id}),
    do: namespace(Users.get(instance, user_id))

  defp asker_name(_instance, _entry), do: nil

  defp namespace({:ok, %{namespace: name}}) when is_binary(name) and name != "", do: name
  defp namespace(_unnamed), do: nil

  # A person as the administrator reads them, in the administrators' list
  # and in the confirmation of a change to them, as the allowlist shows
  # them: by their name here, else by their account's identifier, which no
  # other person shares; never by their id.
  defp shown_name(instance, user) do
    case namespace({:ok, user}) do
      nil -> Users.identifier(instance, user.id)
      name -> {:ok, "@" <> name}
    end
  end

  # The person a marking names, as its confirmation shows them.
  defp shown(instance, user, action, value) do
    case shown_name(instance, user) do
      {:ok, shown} -> {:ok, shown}
      {:error, :not_found} -> refusal(action, value, :no_account)
      {:error, reason} -> refusal(action, value, reason)
    end
  end
end
