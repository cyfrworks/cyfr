# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Door do
  @moduledoc """
  The `door` tool: who is let in to this CYFR. Platform admins only
  (`scope: :platform` on every action).

  Someone comes in because they were invited (`Sanctum.Invitations`) or
  because the switch is on: anyone with this CYFR's link can join. Every
  admission writes the allow of the account it admits, a sign-in the
  switch let in among them, so `switch` off writes nothing: everyone who
  holds an allow of their own stays, and someone whose own allow was
  removed is out and signed out (`Sanctum.Door.Store.switch_off/1`).
  Nobody asks at the door: there are no requests.

  `list` is the People page's one read: the people the door admits by an
  allow of their own, each with their name, the administrator's mark and
  that allow's id; the allows waiting for someone who has not come; the
  denies, each with
  the person it keeps out, which an administrator's removal of their disk
  names (`programs.remove_disk`); and whether the switch is on.

  `deny` (block) writes a sticky exclusion of a person or an identifier,
  which takes their allow whichever way it named them
  (`Sanctum.Door.Store.deny/5`), read from its value
  (`Sanctum.Door.entry/2`): a person's id, an identifier, or a handle
  (`@name`) resolved at the registry before anything is written and
  written as an identifier entry labelled with the handle. It ejects the person when they are already known
  (`Sanctum.Tenancy.Users.deny/2`), whether or not they were ever here, and
  takes back every invitation open for the @name its entry is labelled
  with (`Sanctum.Invitations.revoke_named/2`). `remove` deletes an
  entry: a person's own allow (Remove), an allow waiting (Cancel) or a
  deny (Unblock), which lifts the block and lets nobody in: they come in
  again with an invitation, or while the switch is on, and nothing of
  theirs from before the block works again: a block whose ending failed is
  finished first, and one that cannot be finished is not lifted. Removing
  an allow ejects everyone the door now refuses
  (`Sanctum.Door.reconcile/1`) and ends their apps' reach, since an
  installation stands only while the door admits its person. The switch
  is never removed: it is turned off.

  `mark_admin` makes another person of this CYFR a platform administrator
  and writes their identifier's allow; `clear_admin` takes the mark away,
  never the last one (`Sanctum.Tenancy.Users.mark_platform_admin/3`,
  `clear_platform_admin/2`). Each is a sensitive change
  (`platform_admin_marking`): the administrator's fresh confirmation names
  the person by their name here or else by their account's identifier,
  never by their id (`Sanctum.Consent.Authz.confirm/3`).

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
        Operation.new("door", "list", "List who is here and who is let in", [],
          scope: :platform,
          kind: :read,
          planes: [:external],
          answers: [
            Arg.new(
              "door",
              {:record,
               [
                 Arg.new("people", {:array, Arg.new(nil, {:record, person_fields()})},
                   required: true,
                   description: "The people the door admits now, oldest first"
                 ),
                 Arg.new("waiting", {:array, Arg.new(nil, {:record, entry_fields(:waiting)})},
                   required: true,
                   description:
                     "Allows whose account nobody here holds yet, newest first: allowed, not joined yet"
                 ),
                 Arg.new("blocked", {:array, Arg.new(nil, {:record, entry_fields(:denied)})},
                   required: true,
                   description: "The denies, newest first"
                 ),
                 Arg.new("open", :boolean,
                   required: true,
                   description: "Whether anyone with this CYFR's link can join"
                 )
               ]},
              description:
                "The people here, the allows waiting, the blocks, and whether anyone may join"
            )
          ]
        ),
        Operation.new(
          "door",
          "switch",
          "Turn joining by this CYFR's link on or off",
          [
            Arg.new("open", :boolean,
              required: true,
              description:
                "true: anyone with this CYFR's link can join; false: only people with an invitation (switch)"
            ),
            Arg.new("resolved", :string,
              enum: ["on", "off"],
              description:
                "The switch as it stood when the change was asked about. Where another change made it what was asked meanwhile, it is refused and nothing is written (switch)"
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          words: %{
            title: "Anyone with this CYFR's link can join",
            sentence:
              "On, anyone with this CYFR's link, in the app or at its browser address, can join, " <>
                "and someone removed can come back. Off, only people with an invitation can join; " <>
                "everyone here stays."
          },
          answers: [
            Arg.new(
              "switch",
              {:record,
               [
                 Arg.new("open", :boolean, required: true),
                 said()
               ]},
              description: "The switch as it now stands"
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
                "A person's id (usr_…), a person identifier (per_…) or a handle (@name) to deny. A handle is resolved at the registry and its identifier written, labelled with the handle (deny)"
            ),
            Arg.new("note", :string, nullable: true, description: "Why (deny)"),
            Arg.new("resolved", :string,
              description:
                "What value named when the change was asked about: the identifier a handle named, else value itself. A value that names something else now is refused and nothing is written (deny)"
            )
          ],
          scope: :platform,
          reduces_authority: true,
          kind: :destructive,
          planes: [:external],
          words: %{
            title: "Block",
            sentence:
              "Their sessions and API keys here end and their athanor is archived. They leave " <>
                "their group chats, where somebody in the group can seat them again, and their " <>
                "private chats close, to open again if they come back. The invitations they " <>
                "hold, or open for their @name, are withdrawn, and the files they offered that " <>
                "nobody has accepted yet are taken back."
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
                   Arg.new("invitations_cancelled", :integer,
                     min: 0,
                     description:
                       "How many invitations open for the @name the entry is labelled with " <>
                         "were cancelled; absent when they could not be read"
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
            Arg.new("id", :string,
              required: true,
              description:
                "Entry id: a person's own allow, an allow waiting or a deny, as door.list shows it (remove)"
            ),
            Arg.new("effect", :string,
              required: true,
              description:
                "The entry's effect as door.list shows it: only an entry still of that effect is removed (remove)",
              enum: ["allow", "deny"]
            ),
            Arg.new("resolved", :string,
              enum: ["waiting", "here"],
              description:
                "What an allow stood for when its removal was asked about: someone who has not come in (waiting) or a person here (here). One that is the other now is refused and nothing is removed (remove)"
            ),
            Arg.new("open", :boolean,
              description:
                "Whether anyone with this CYFR's link could join when the removal was asked about. Refused, removing nothing, when that changed since (remove)"
            )
          ],
          scope: :platform,
          kind: :write,
          planes: [:external],
          words: %{
            title: "Remove",
            sentence:
              "Removing someone's allow signs them out, ending their sessions, API keys and " <>
                "apps here; they leave their group chats and their private chats close. They " <>
                "come back only with an invitation, or while anyone may join, and their " <>
                "private chats open again then. Unblocking someone lets them come in again with " <>
                "an invitation, or while anyone may join; their private chats open again when " <>
                "they are back, and somebody in a group gives them back its seat."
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
                 Arg.new("note", :string, description: "Present beside restored"),
                 Arg.new("standing", :string,
                   enum: ["admitted", "denied", "not_allowed"],
                   description:
                     "After the removal, whether whom the entry named may come in now: " <>
                       "admitted, still kept out by another entry, or let in by nothing; " <>
                       "absent when that could not be read"
                 )
               ]},
              description: "The entry taken away, and what it did"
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
              "They may change this CYFR's settings for everyone on it, and could take " <>
                "administrator rights from you."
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
        "Who is let in to this CYFR — platform admins only. Someone comes in because they were invited or because the switch is on (anyone with this CYFR's link can join); every admission writes the allow of the account it admits, so turning the switch off keeps everyone here. A deny (block) names a person or an identifier, stays until it is removed and ejects the person; a deny by handle (@name) writes the identifier the handle names, even of someone never here, and takes back the invitations open for that @name.",
      title: "People and the door"
    )
  end

  # What door's actions answer: an entry as `render/2` shows it (times
  # ISO 8601; a key it has no value for is absent, not null), a person as
  # `list` shows them, the sentence a change says, and an administrator's
  # mark. No word of an entry names an action: a view of the tool shows
  # these to a caller shown only some of its actions. A waiting allow names
  # an identifier; a deny a person or an identifier
  # (`Arca.Doors.kinds/1`), and the person it keeps out when one is here.
  defp entry_fields(:waiting), do: entry_fields(kind: ["identifier"], effect: ["allow"])

  defp entry_fields(:denied),
    do: entry_fields(kind: Arca.Doors.kinds("deny"), effect: ["deny"], person: true)

  defp entry_fields(opts) do
    text = fn name, more -> Arg.new(name, :string, more) end

    [
      text.("id", required: true),
      text.("kind", required: true, enum: opts[:kind]),
      text.("value",
        required: true,
        description: "An identifier (per_…) or a user id (usr_…)"
      ),
      text.("effect", required: true, enum: opts[:effect]),
      text.("added_by", required: true, nullable: true),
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
      )
  end

  defp person_fields,
    do: [
      Arg.new("user_id", :string, required: true),
      Arg.new("name", :string, description: "Their name here, without its @"),
      Arg.new("admin", :boolean,
        required: true,
        description: "Whether they carry the platform administrator's mark"
      ),
      Arg.new("since", :string, required: true, description: "When they came, ISO 8601"),
      Arg.new("allow", :string,
        required: true,
        description: "The id of their own account's allow, by which they are here"
      )
    ]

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
    with {:ok, people} <- stored(Store.here(instance)),
         {:ok, waiting} <- stored(Store.waiting(instance)),
         {:ok, entries} <- stored(Store.list(instance)),
         {:ok, open} <- stored(Store.wildcard(instance)) do
      {:ok,
       %{
         people: Enum.map(people, &person/1),
         waiting: Enum.map(waiting, &render(instance, &1)),
         blocked: for(%{effect: "deny"} = entry <- entries, do: render(instance, entry)),
         open: open
       }}
    end
  end

  # A switch asked about as it stood (`resolved`) is refused where it is
  # already what was asked: another administrator turned it meanwhile.
  def handle(%Context{} = ctx, %{"action" => "switch", "open" => open, "resolved" => resolved})
      when is_boolean(open) and resolved in ["on", "off"] and open != (resolved == "on") do
    shown = resolved == "on"

    case Store.wildcard(ctx.instance) do
      {:ok, ^shown} ->
        handle(ctx, %{"action" => "switch", "open" => open})

      {:ok, _turned} ->
        {:error,
         {:conflict,
          if(open,
            do: "Anyone with this CYFR's link could already join: someone turned it on meanwhile",
            else:
              "Only people with an invitation could already join: someone turned it off meanwhile"
          )}}

      {:error, reason} ->
        refusal("switch", nil, reason)
    end
  end

  def handle(%Context{} = ctx, %{"action" => "switch", "open" => true}) do
    case Store.allow(ctx.instance, "wildcard", "*", ctx.user_id) do
      {:ok, _entry} ->
        Sanctum.Notify.people_changed(ctx.instance)

        {:ok, %{open: true, message: "Anyone with this CYFR's link can join now."}}

      {:error, reason} ->
        refusal("switch", nil, reason)
    end
  end

  # Off, everyone who holds an allow of their own stays; whoever `*`
  # alone let in, their own allow removed, is out, and the door is asked
  # again about everyone, as a removal does, so what they hold ends now.
  def handle(%Context{} = ctx, %{"action" => "switch", "open" => false}) do
    case Store.switch_off(ctx.instance) do
      :ok ->
        {:ok, walked} = Door.reconcile(ctx.instance)
        Sanctum.Notify.people_changed(ctx.instance)

        with :ok <- signed_out(walked, "Only people with an invitation can join now") do
          {:ok,
           %{
             open: false,
             message: "Only people with an invitation can join now; everyone here stays."
           }}
        end

      {:error, :not_found} ->
        {:ok, %{open: false, message: "Only people with an invitation can join."}}

      {:error, reason} ->
        refusal("switch", nil, reason)
    end
  end

  def handle(%Context{} = ctx, %{"action" => "deny", "value" => value} = args)
      when is_binary(value) do
    with {:ok, kind, value, label} <- Door.entry(ctx.instance, value),
         :ok <- as_asked(args, value, label) do
      case Store.deny(ctx.instance, kind, value, ctx.user_id,
             note: Map.get(args, "note"),
             label: label
           ) do
        {:ok, entry} ->
          # A block of an @name takes the invitations open for it; a
          # block of a person takes, in its own transaction, the ones they
          # made and the ones open for their @name (`Users.deny/2`).
          by_name = withdrawn(ctx.instance, label)
          Sanctum.Notify.people_changed(ctx.instance)

          with {:ok, denied} <- known_users(ctx.instance, kind, value) do
            results = Enum.map(denied, &{&1, Users.deny(ctx.instance, &1)})

            failed =
              for {user, {:error, reason}} <- results,
                  do: {user, Sanctum.Refusals.classify(reason)}

            # Signed out: the people whose sessions or keys this call ended,
            # never one an earlier deny already took them from.
            signed_out = Enum.count(results, &match?({_user, {:ok, %{ended: n}}} when n > 0, &1))

            of_people =
              for {_user, {:ok, %{invitations: n}}} <- results, reduce: 0, do: (sum -> sum + n)

            {cancelled, withdrawn} = taken_back(by_name, of_people, label)

            done = "Sign-in is denied: #{counted(signed_out)} signed out" <> withdrawn

            rendered =
              render(ctx.instance, entry)
              |> Map.put(:ejected, signed_out)
              |> Prima.MapUtil.put_present(:invitations_cancelled, cancelled)
              |> Map.put(:message, done <> ".")

            # The entry is written (the door is shut) but a person's sessions,
            # keys or rows may survive — say so rather than report a clean
            # eject, and say what did happen beside it.
            partial(ctx.instance, failed, denied, done, "known people were not ejected", rendered)
          else
            {:error, :unavailable} ->
              unread(
                "Sign-in is denied",
                "nobody was ejected; deny again once it answers"
              )
          end

        {:error, reason} ->
          refusal("deny", value, reason)
      end
    end
  end

  def handle(
        %Context{instance: instance},
        %{"action" => "remove", "id" => id, "effect" => effect} = args
      )
      when is_binary(id) and effect in ["allow", "deny"] do
    # What follows the removal is decided by the entry as it stood when it
    # was removed, read in the removal's own transaction, which removes it
    # only while it is what its remover was shown: its effect, whether its
    # person had come in, and the switch.
    with {:ok, blocked} <- blocked(instance, id, effect),
         {:ok, entry} <- Store.remove(instance, id, effect, asked(args)) |> as_it_is(args) do
      # Removing an allow is closing the door on whoever it admitted, and the
      # credentials it issued would otherwise outlive it by their whole TTL.
      # `Door.reconcile/1` re-asks the door about everyone rather than guess
      # which entry admitted whom. Standing is untouched: this closes a
      # door, it does not deny a person.
      {:ok, walked} =
        if entry.effect == "allow",
          do: Door.reconcile(instance),
          else: {:ok, %{signed_out: 0, failed: [], unchecked: 0, unread: false}}

      Sanctum.Notify.people_changed(instance)

      # Removing a deny undoes what it did to the person's account:
      # otherwise they stay `denied` with no entry left to explain why.
      failed = refused(blocked, &Users.allow(instance, &1))

      with :ok <- signed_out(walked, "The entry is removed"),
           {:ok, done, standing} <- removal_said(instance, entry, walked.signed_out) do
        partial(
          instance,
          failed,
          blocked,
          String.trim_trailing(done, "."),
          @not_restored,
          %{id: id, removed: true, ejected: walked.signed_out}
          |> Prima.MapUtil.put_present(:standing, standing)
          |> with_restore_note(blocked)
          |> said(done)
        )
      end
    else
      {:error, reason} -> refusal("remove", id, reason)
    end
  end

  def handle(%Context{} = ctx, %{"action" => action, "person" => value})
      when action in ["mark_admin", "clear_admin"] and is_binary(value) do
    with {:ok, user} <- person_for(ctx.instance, value),
         {:ok, shown} <- shown(ctx.instance, user, action, value),
         :ok <- still_in(ctx.instance, user, action, shown),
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
          Sanctum.Notify.people_changed(ctx.instance)

          {:ok,
           %{
             user_id: row.id,
             platform_admin: not is_nil(row.platform_admin_at),
             message: marked(action, shown)
           }}

        {:error, reason} when reason in [:not_active, {:door, :denied}] ->
          {:error, {:conflict, "#{shown} is blocked, so they were not made an administrator"}}

        {:error, :not_in} ->
          {:error,
           {:conflict, "#{shown} is not in this CYFR now, so they were not made an administrator"}}

        {:error, reason} ->
          refusal(action, value, reason)
      end
    end
  end

  def handle(_ctx, %{"action" => action}) when action in ["mark_admin", "clear_admin"],
    do: {:error, {:invalid_argument, "Missing required argument: person"}}

  def handle(_ctx, %{"action" => "switch"}),
    do: {:error, {:invalid_argument, "Missing required argument: open (true | false)"}}

  def handle(_ctx, %{"action" => "deny"}),
    do: {:error, {:invalid_argument, "Missing required argument: value"}}

  def handle(_ctx, %{"action" => "remove"}),
    do: {:error, {:invalid_argument, "Missing required arguments: id, effect (allow | deny)"}}

  def handle(_ctx, %{"action" => action}), do: {:error, {:unknown_action, "door.#{action}"}}
  def handle(_ctx, _args), do: {:error, :action_missing}

  # A change asked about one account acts on that account alone: the page
  # resolves a handle once, at the question, and sends what it resolved;
  # a handle the registry has given someone else since is refused here,
  # before anything is written.
  defp as_asked(%{"resolved" => shown}, value, _label)
       when not is_binary(shown) or shown == value,
       do: :ok

  defp as_asked(%{"resolved" => _shown}, _value, label) do
    named = if is_binary(label), do: "@" <> label, else: "That value"

    {:error,
     {:conflict,
      "#{named} belongs to another account now than when you were asked, so nobody was blocked"}}
  end

  defp as_asked(_args, _value, _label), do: :ok

  # A removal refused for what changed answers what is so now: the
  # opposite of what its asker was shown.
  defp as_it_is({:error, {:changed, :here}}, args),
    do: {:error, {:changed, :here, args["resolved"] != "here"}}

  defp as_it_is({:error, {:changed, :open}}, args),
    do: {:error, {:changed, :open, args["open"] != true}}

  defp as_it_is(answer, _args), do: answer

  # What a removal's asker was shown beside the entry (`Store.remove/4`).
  defp asked(args) do
    %{}
    |> then(
      &if(args["resolved"] in ["waiting", "here"],
        do: Map.put(&1, :here, args["resolved"] == "here"),
        else: &1
      )
    )
    |> then(&if(is_boolean(args["open"]), do: Map.put(&1, :open, args["open"]), else: &1))
  end

  # The people an entry names, when they are already known here.
  # Allowing a denied person back reopens their own athanor only; the
  # result says what did not come back so the operator re-adds them where
  # they belong.
  defp with_restore_note(result, []), do: result

  defp with_restore_note(result, restored) do
    Map.merge(result, %{
      restored: length(restored),
      note:
        "Their own athanor is reopened and their private chats open again when they are " <>
          "back; somebody in a group gives them back its seat"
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
  defp removal_said(instance, %{effect: "allow"} = entry, ejected) do
    done = "The entry is removed: #{counted(ejected)} the door no longer admits signed out."

    case admitted(instance, entry.kind, entry.value, done, done) do
      {:ok, _said, standing} -> {:ok, done, standing}
      _unread -> {:ok, done, nil}
    end
  end

  defp removal_said(instance, entry, _ejected) do
    with {:ok, done, standing} <-
           admitted(
             instance,
             entry.kind,
             entry.value,
             "The entry is removed",
             "The entry is removed"
           ),
         do: {:ok, done <> ".", standing}
  end

  defp marked("mark_admin", shown), do: "#{shown} is an administrator here."

  defp marked("clear_admin", shown),
    do: "#{shown} is no longer an administrator here and keeps their account."

  # The mark is given only to someone in this CYFR: one removed or blocked
  # since the question is refused in words before the confirmation is
  # asked, since the mark would let them back. The marking itself checks
  # again where it writes their allow (`Users.mark_platform_admin/3`), so a
  # removal that commits after this read is never undone.
  defp still_in(instance, user, "mark_admin", shown) do
    case Door.admit_person(instance, user) do
      {:ok, :allowed} ->
        :ok

      {:error, :denied} ->
        {:error, {:conflict, "#{shown} is blocked, so they were not made an administrator"}}

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, _not_in} ->
        {:error,
         {:conflict, "#{shown} is not in this CYFR now, so they were not made an administrator"}}
    end
  end

  defp still_in(_instance, _user, _action, _shown), do: :ok

  # The invitations open for the @name a deny is labelled with, taken
  # back (`{:ok, count}`), or `:unread` when the store did not answer: the
  # block stands without it.
  defp withdrawn(instance, name) when is_binary(name) do
    case Sanctum.Invitations.revoke_named(instance, name) do
      {:ok, n} -> {:ok, n}
      {:error, :unavailable} -> :unread
    end
  end

  # A deny of no @name takes back none by name.
  defp withdrawn(_instance, _name), do: {:ok, 0}

  # Every invitation a deny took back, by its @name and of the people it
  # blocked, counted and said beside its answer: none says nothing more,
  # and a name's store that did not answer is said, counting none (`nil`).
  defp taken_back(:unread, _of_people, name),
    do: {nil, ", but the invitations for @#{name} could not be read to take back"}

  defp taken_back({:ok, by_name}, of_people, name) do
    case by_name + of_people do
      0 -> {0, ""}
      1 -> {1, ", and #{their(name, 1)} taken back"}
      n -> {n, ", and #{their(name, n)} taken back"}
    end
  end

  defp their(nil, 1), do: "their invitation"
  defp their(nil, n), do: "their #{n} invitations"
  defp their(name, 1), do: "the invitation for @#{name}"
  defp their(name, n), do: "the #{n} invitations for @#{name}"

  defp counted(1), do: "1 person"
  defp counted(count), do: "#{count} people"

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
  defp partial(_instance, [], _people, _done, _left, result), do: {:ok, result}

  defp partial(instance, [{_user, first} | _] = failed, people, done, left, _result) do
    reasons =
      Enum.map_join(failed, "; ", fn {user, refusal} ->
        # Each by the name people are shown by, never their id.
        "#{Users.public_name(instance, user)}: #{refusal.message}"
      end)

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

        # An id nobody here holds names no account, and the door admits
        # people by their account.
        {:ok, []} ->
          {{:error, :not_allowed}, nil, value}

        {:error, :unavailable} ->
          {{:error, :unavailable}, nil, value}
      end

    case admission do
      {{:ok, :allowed}, _user_id, _identifier} ->
        {:ok, allowed, "admitted"}

      {{:error, :denied}, user_id, identifier} ->
        with {:ok, deny} <- deny_naming(instance, user_id, identifier),
             do: {:ok, stay_denied(lead, deny), "denied"}

      {{:error, :not_allowed}, _user_id, _identifier} ->
        {:ok, "#{lead}; they still may not sign in here", "not_allowed"}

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
  # each part that did not: who could not be signed out, and how many people could
  # not be checked (or that it is not known how many), who stay signed in
  # until the door is asked about them again. None of it is counted as done.
  defp signed_out(%{failed: [], unchecked: 0, unread: false}, _done), do: :ok

  defp signed_out(walked, done) do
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
           "#{done}, but " <>
             Enum.join(parts, "; ") <> stay <> " (#{counted(walked.signed_out)} signed out)"
     }}
  end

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

  # Whom the deny `id` keeps out, denied with everything that ends, before
  # it is removed. A block writes its entry, then ends what its person
  # holds; where that failed they are still active, and while the switch is
  # on the removal alone would give them all of it back. So it is finished
  # here, while the entry stands, read again inside the denial: one removed
  # meanwhile denies nobody (`:not_found`), and one that cannot be finished
  # is not removed.
  defp blocked(_instance, _id, "allow"), do: {:ok, []}

  defp blocked(instance, id, "deny") do
    with {:ok, %{kind: kind, value: value}} <- standing_deny(instance, id),
         {:ok, people} <- known_users(instance, kind, value),
         :ok <- finished(instance, id, people),
         do: {:ok, people}
  end

  defp finished(instance, id, [%{status: "active"} = user]) do
    stands = fn -> with {:ok, _deny} <- standing_deny(instance, id), do: :ok end
    with {:ok, _denied} <- Users.deny(instance, user, stands), do: :ok
  end

  defp finished(_instance, _id, _denied_or_nobody), do: :ok

  defp standing_deny(instance, id) do
    case Store.get(instance, id) do
      {:ok, %{effect: "deny"} = deny} -> {:ok, deny}
      {:ok, _allow} -> {:error, :changed}
      {:error, _reason} = refused -> refused
    end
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

  defp refusal("remove", _subject, :platform_admin),
    do:
      invalid(
        "That allow lets this server's platform administrator sign in, so it is never removed"
      )

  defp refusal("remove", id, :not_found), do: {:error, {:not_found, "Allowlist entry", id}}

  defp refusal("remove", _id, :switch),
    do: invalid("That is the switch: turn it off with door.switch, which keeps everyone here")

  # What the removal was asked about, which the store did not answer for:
  # nothing is removed, and the sentence says CYFR could not check.
  defp refusal("remove", _id, {:unread, _what}) do
    refusal = Sanctum.Refusals.classify({:unavailable, "What this entry names"})

    {:error,
     %{
       refusal
       | message:
           "CYFR could not check whether that changed since you were asked, so nothing was " <>
             "removed. Try again in a moment"
     }}
  end

  # What changed since the removal was asked about, said as it is now.
  defp refusal("remove", _id, {:changed, :here, true}),
    do:
      {:error,
       {:conflict,
        "Whom this entry names has come in since you were asked, so nothing was removed"}}

  defp refusal("remove", _id, {:changed, :here, false}),
    do:
      {:error,
       {:conflict, "Whom this entry names has left since you were asked, so nothing was removed"}}

  defp refusal("remove", _id, {:changed, :open, true}),
    do:
      {:error,
       {:conflict,
        "Anyone with this CYFR's link can join now, which they could not when you were " <>
          "asked, so nothing was removed"}}

  defp refusal("remove", _id, {:changed, :open, false}),
    do:
      {:error,
       {:conflict,
        "Only people with an invitation can join now, which was not so when you were " <>
          "asked, so nothing was removed"}}

  defp refusal("remove", _id, :changed),
    do:
      {:error,
       {:conflict,
        "The allowlist entry you were shown has changed since (another administrator wrote " <>
          "over it): nothing was removed"}}

  defp refusal(action, _subject, :not_found) when action in @marking,
    do: {:error, {:not_found, "Person", nil}}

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
      added_by: entry.added_by,
      note: entry.note,
      created_at: entry.created_at
    }
    |> then(&if(is_binary(entry.label), do: Map.put(&1, :label, entry.label), else: &1))
    |> known(:name, entry.label || namespace(holder))
    |> known(:person, denied_person(entry, holder))
  end

  # A person here as `list` shows them.
  defp person(%{user_id: user_id, admin: admin, since: since, allow: allow} = here) do
    %{user_id: user_id, admin: admin, since: since, allow: allow}
    |> known(:name, if(here.name in [nil, ""], do: nil, else: here.name))
  end

  # The person a deny names, by their id, when this CYFR holds them.
  defp denied_person(%{effect: "deny"}, {:ok, %{id: id}}), do: id
  defp denied_person(_entry, _holder), do: nil

  defp known(rendered, _key, nil), do: rendered
  defp known(rendered, key, name), do: Map.put(rendered, key, name)

  # The person an entry names, by their id or their account's identifier,
  # as this CYFR holds them.
  defp held(instance, "person", user_id), do: Users.get(instance, user_id)
  defp held(instance, "identifier", identifier), do: Users.get_by_identifier(instance, identifier)
  defp held(_instance, _kind, _value), do: nil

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
