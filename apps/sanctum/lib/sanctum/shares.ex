# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Shares do
  @moduledoc """
  The rules of sharing: one attach-only entry of a person's own athanor,
  or one of its tinctures, offered to an audience, `everyone` or the
  people seated in one shared thread, with the owner's caps. The rows are
  `Arca.Shares`' and the day counts `Arca.ShareUsage`'s; who may share, who
  may bind or visit, and every confirmation are decided here. A share
  holds no material: every reader reaches its source through it, and only
  while its owner stands. A tincture share is visited like a website: its
  visitor runs it as its owner, in the owner's athanor, on the owner's
  answers, keys and budget (`visit/2`), and its line in a chat carries its
  visit address (`link/2`).

  This is the one module that reads across athanors for a share. Each
  crossing is one of the store's named reads, by the key it is asked
  for: `Arca.Shares.offered_to/2` (the shares whose audience holds the
  person), `Arca.Shares.member?/3` (one seat in a shared thread, read at use)
  and `Arca.Shares.get_for_source/2` (one share and its source, by the id
  an answer names). The use count and the unseal read the owner's
  rows under the owner's own internal context (`owner_context/1`, the
  one place that context is built for a share), every query scoped to
  the owner's athanor.

  ## The owner's verbs

  `create/2`, `set_audience/2`, `set_caps/2` and `revoke/3` are writes,
  made from the person's own athanor (`{:error, :not_own_athanor}`
  otherwise) on the interactive consent class
  (`Sanctum.Consent.Authz.authorize_interactive/1`). Creating a share and
  widening its audience, from a thread to everyone or to another thread,
  confirm `credential_sharing`; a creation spends its confirmation in the
  store's transaction (`Arca.Shares.create/3`), under the locks it takes,
  so the proof and the share commit together. A narrowing, an unchanged
  audience, the caps and a revoke need the session alone. `list/1` and
  `usage/3` are the owner's reads.

  Caps are the share's own, per person and in total per day: absent is
  no limit, `0` admits no use and `N` at most `N` that day
  (`Arca.Schemas.Share.max_cap/0`). There is no platform default, and no
  reagent policy: any reagent the recipient grants may use the key,
  and the entry's destination is the one bound on where it goes.

  ## A person's use

  `binding/2` answers one key's share as the context's person may use it,
  and `offered_with_use/1` every key's share offered to them, each with the
  owner's display name and the source entry's binding facts, never its
  name or material. A share answers only while it is active, its audience
  includes the person (everyone, or a person seated in an active shared
  thread, read now), the person is not its owner, the person and the owner stand
  (`Sanctum.Caller.stands?/2`), and the source is active and attach-only.

  `attach_value/5` is the attach path's read (`Sanctum.Attach`), in the
  order its doc gives, nothing counted or unsealed before a check that
  refuses.

  ## Announcements

  Every durable change announces `[:cyfr, :sanctum, :share, kind]` with
  the share id, the kind (`Prima.ShareKinds.all/0`) and the acting person, never a value
  or an audience; a refused or unchanged write announces nothing.
  """

  alias Arca.ShareUsage, as: Usage
  alias Arca.Shares, as: Store
  alias Prima.Question.Caller
  alias Sanctum.Consent.Authz
  alias Sanctum.Context
  alias Sanctum.Tenancy.Users
  alias Sanctum.VaultReader

  @kinds Prima.ShareKinds.all()

  # What an audience change meets when the stored audience is not the one
  # its caller saw: `Prima.Refusal` keeps the sentence.
  @audience_conflict "The audience changed since it was shown, so nothing was saved."
  @revoke_conflict "The share changed since it was shown, so nothing was revoked."

  @entry_warnings [
    "You are responsible for following the provider's terms when sharing this entry.",
    "What recipients send reaches the provider as you.",
    "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
  ]

  @typedoc "What a share announces happened to it."
  @type kind :: Prima.ShareKinds.t()

  @typedoc "A share as its owner sees it, with today's total use. It holds no material."
  @type share_view :: %{
          id: String.t(),
          entry_id: String.t() | nil,
          tincture: String.t() | nil,
          link: String.t() | nil,
          audience: String.t(),
          thread_id: String.t() | nil,
          person_daily: non_neg_integer() | nil,
          total_daily: non_neg_integer() | nil,
          status: String.t(),
          used_today: non_neg_integer(),
          created_at: DateTime.t() | nil
        }

  @typedoc """
  A share as a person may use it: the source entry's binding facts, the
  digest derived from them, the owner's display name, and the audience
  the share was read at (`audience`, `thread_id`). No name of the entry
  and no material.
  """
  @type binding_view :: %{
          id: String.t(),
          owner: String.t(),
          audience: String.t(),
          thread_id: String.t() | nil,
          kind: String.t(),
          provider_hint: String.t(),
          field_names: [String.t()],
          destination: %{String.t() => term()} | nil,
          binding_digest: String.t(),
          status: String.t(),
          attach_only: true
        }

  @typedoc "An audience as a write names it."
  @type audience :: %{audience: String.t(), thread_id: String.t() | nil}

  # ---------------------------------------------------------------------------
  # The owner's verbs
  # ---------------------------------------------------------------------------

  @doc """
  Share exactly one source of the context's own athanor, the entry
  `params.entry_id` or the tincture `params.tincture` (its reference,
  `t:<publisher>.<name>`), with `params.audience`, `"everyone"` or
  `"thread"` with `params.thread_id`, a shared thread the person sits in,
  and the optional caps `params.person_daily` and `params.total_daily`,
  each absent for no limit. An entry is active, attach-only, of a kind in
  `Prima.CredentialKinds.shareable/0` and has a destination naming its
  methods and paths; a tincture is one of the athanor's own. The store's
  refusals are `Arca.Shares.create/3`'s, each with nothing written.
  Confirms `credential_sharing`, a visit spending the owner's means as a
  key's use does, asked only once the source read is one the store would
  share and no active share of it holds the audience; the store holds the
  row it reads in its write's transaction to both again.

  A tincture shared to a thread writes its line there by the owner, in
  the share's transaction (`Arca.Shares`' module doc), announced once
  after the commit (`Sanctum.SharedThreads.posted/2`).
  """
  @spec create(Context.t(), map()) :: {:ok, share_view()} | {:error, term()}
  def create(%Context{} = ctx, params) when is_map(params) do
    with :ok <- owner(ctx),
         {:ok, audience} <- audience_param(params),
         {:ok, caps} <- caps_param(params),
         {:ok, source} <- source_param(params),
         {:ok, shown} <- shareable(ctx, source),
         {:ok, to} <- audience_shown(ctx, audience),
         :ok <- not_shared(ctx, source, audience) do
      # The share's id is drawn here, with the store's generator, so its
      # line's words name it; the store writes both in one transaction.
      id = Prima.UUID7.generate_id("shr")
      attrs = source |> source_attrs() |> Map.merge(audience) |> Map.merge(caps)
      change = sharing_change("share.create", attrs, shown, to, caps)

      with :ok <- Authz.check(ctx, :credential_sharing, change),
           {:ok, share} <-
             Store.create(Context.actor(ctx), Map.put(attrs, :id, id),
               verify: fn -> Authz.consume(ctx, {:credential_sharing, change}) end,
               line: line_words(ctx, source, id)
             ) do
        Authz.consumed(ctx)
        announce(ctx.instance, ctx, :created, share.id)
        posted(ctx.instance, share.line_thread)
        {:ok, owner_view(ctx.instance, share, 0)}
      end
    end
  end

  @doc """
  The context's own athanor's shares, active and revoked, oldest first,
  each with today's total use (`used_today`).
  """
  @spec list(Context.t()) :: {:ok, [share_view()]} | {:error, term()}
  def list(%Context{} = ctx) do
    actor = Context.actor(ctx)

    with :ok <- owner_reader(ctx),
         {:ok, shares} <- Store.list(actor) do
      collect(shares, fn share ->
        with {:ok, %{totals: totals}} <- Usage.usage(actor, share.id, 1) do
          {:ok, owner_view(ctx.instance, share, Enum.reduce(totals, 0, &(&1.count + &2)))}
        end
      end)
    end
  end

  @doc """
  A share's use over the last `days` days, today included, for its owner:
  each person who used it, by id and display name, with their count by
  day (`people`), and the share's day totals (`totals`). `days` is from 1
  to `Arca.ShareUsage.kept_days/0`; any other is
  `{:error, :invalid_days}` before any read. A share the context's
  athanor does not hold is `{:error, :not_found}`.
  """
  @spec usage(Context.t(), String.t(), term()) :: {:ok, map()} | {:error, term()}
  def usage(%Context{} = ctx, share_id, days) when is_binary(share_id) do
    actor = Context.actor(ctx)

    with :ok <- owner_reader(ctx),
         :ok <- usage_days(days),
         {:ok, _share} <- Store.get(actor, share_id),
         {:ok, %{people: people, totals: totals}} <- Usage.usage(actor, share_id, days) do
      names =
        people
        |> Enum.map(& &1.user_id)
        |> Enum.uniq()
        |> Map.new(&{&1, Users.public_name(ctx.instance, &1)})

      people = Enum.map(people, &Map.put(&1, :display_name, names[&1.user_id]))
      {:ok, %{people: people, totals: totals}}
    end
  end

  @typedoc """
  What moving a share to another audience takes, read before the move
  (`audience_change/4`) and answered after it (`set_audience/2`): its
  `direction` (`unchanged`, `wider` to everyone, `moved` from one chat to
  another, `narrower` from everyone to a chat), who it was offered to
  (`from`) and will be (`to`), each as `audience_named/2` says it, the
  chat its line is written in (`line`, a tincture share moved onto a chat
  it did not name; nil otherwise), and the people whose visits it ends
  (`visits`), each by the name people are shown each other by
  (`Sanctum.Tenancy.Users.public_name/2`).
  """
  @type audience_change :: %{
          direction: :unchanged | :wider | :moved | :narrower,
          from: String.t(),
          to: String.t(),
          line: String.t() | nil,
          visits: [String.t()]
        }

  @doc """
  What moving the share `share_id` of the context's own athanor from
  `expected` to `audience` (each `%{audience: _, thread_id: _}`) would
  take now (`t:audience_change/0`), read from the share, its chats and
  its visits; nothing is written. A share no longer at `expected` is
  `{:error, {:conflict, sentence}}`, as the move refuses it.
  """
  @spec audience_change(Context.t(), String.t(), map(), map()) ::
          {:ok, audience_change()} | {:error, term()}
  def audience_change(%Context{} = ctx, share_id, audience, expected)
      when is_binary(share_id) and is_map(audience) do
    with {:ok, share, expected, audience} <-
           moving(ctx, share_id, Map.put(audience, :expected, expected)),
         {:ok, visitors} <- left_out(Context.actor(ctx), share_id, expected, audience) do
      line = if lines?(share, audience), do: audience_named(ctx, audience)
      {:ok, change(ctx, expected, audience, line, visitors)}
    end
  end

  @doc """
  Move a share of the context's own athanor to another audience
  (`params`: `:share_id`, `:audience` and `:thread_id` as `create/2` names
  them, and `:expected`, the `%{audience: _, thread_id: _}` the caller
  saw). `expected` is compared with the stored audience before anything
  is decided: one that moved is `{:error, {:conflict, sentence}}`, with
  nothing written and no confirmation asked. Then a change to everyone,
  or from one thread to another, confirms `credential_sharing`, its proof
  binding `expected`; a narrowing to a thread needs the session; an
  unchanged audience writes and announces nothing. The write is the
  store's compare-and-set on `expected` (`Arca.Shares.set_audience/5`),
  never retried. A tincture share moved onto a thread it did not name
  writes its line there, announced once after the commit; the visits of
  every person the new audience leaves out are revoked in the move and
  each announced to its visitor after it. Answers what the move took
  (`t:audience_change/0`).
  """
  @spec set_audience(Context.t(), map()) :: {:ok, audience_change()} | {:error, term()}
  def set_audience(%Context{} = ctx, %{share_id: id} = params) when is_binary(id) do
    with {:ok, share, expected, audience} <- moving(ctx, id, params) do
      cond do
        audience == expected ->
          {:ok, change(ctx, expected, audience, nil, [])}

        widens?(expected, audience) ->
          arguments = %{share_id: id, audience: audience, expected: expected}

          with {:ok, shown} <- shown(ctx, share_source(share)),
               {:ok, moving} <- audience_change(ctx, id, audience, expected),
               :ok <-
                 Authz.confirm(
                   ctx,
                   :credential_sharing,
                   audience_confirmation(arguments, shown, moving)
                 ),
               do: write_audience(ctx, share, expected, audience)

        true ->
          write_audience(ctx, share, expected, audience)
      end
    end
  end

  def set_audience(%Context{}, _params), do: {:error, :share_required}

  defp write_audience(ctx, share, expected, audience) do
    with {:ok, moved} <-
           Store.set_audience(Context.actor(ctx), share.id, expected, audience,
             line: line_words(ctx, share_source(share), share.id)
           ) do
      announce(ctx.instance, ctx, :audience, share.id)
      frames_revoked(ctx.instance, moved.frames)
      posted(ctx.instance, moved.line_thread)
      line = if moved.line_thread, do: audience_named(ctx, audience)
      visitors = moved.frames |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
      {:ok, change(ctx, expected, audience, line, visitors)}
    end
  end

  # The one resolve of a move, for what it would take
  # (`audience_change/4`) and for the move itself (`set_audience/2`), so
  # nothing is described that the move refuses: the owner's athanor, the
  # audience and `expected` as named, the share held, still at `expected`
  # and active, and a chat it moves to one the owner sits in. The store's
  # compare-and-set decides again in the move's transaction.
  defp moving(ctx, id, params) do
    with :ok <- owner(ctx),
         {:ok, audience} <- audience_param(params),
         {:ok, expected} <- expected_param(params),
         {:ok, share} <- Store.get(Context.actor(ctx), id),
         :ok <- as_expected(share, expected),
         :ok <- movable(share),
         :ok <- admits(ctx, expected, audience) do
      {:ok, share, expected, audience}
    end
  end

  defp movable(%{status: "active"}), do: :ok
  defp movable(%{status: status}), do: {:error, {:share_unavailable, status}}

  defp admits(_ctx, same, same), do: :ok

  defp admits(ctx, _expected, audience) do
    with {:ok, _shown} <- audience_shown(ctx, audience), do: :ok
  end

  defp left_out(_actor, _share_id, same, same), do: {:ok, []}

  defp left_out(actor, share_id, _expected, audience),
    do: Store.left_out(actor, share_id, audience)

  # Whether a move to `audience` writes the share's line: a tincture share
  # moved onto a chat it did not name (`Arca.Shares.set_audience/5`).
  defp lines?(%{publisher: publisher, thread_id: held}, %{audience: "thread", thread_id: to}),
    do: is_binary(publisher) and to != held

  defp lines?(_share, _audience), do: false

  defp change(ctx, expected, audience, line, visitors) do
    %{
      direction: direction(expected, audience),
      from: audience_named(ctx, expected),
      to: audience_named(ctx, audience),
      line: line,
      visits: Enum.map(visitors, &Users.public_name(ctx.instance, &1))
    }
  end

  @doc """
  The facts of an audience change (`t:audience_change/0`, its direction
  an atom or its name) as a person reads them, by the keys
  `share.set_audience`'s words label: the change, who it was offered to,
  who it will be, the chat its line is written in, and the visits it ends.
  The one wording of a move: its confirmation's card, its request's card
  and its answer read it.
  """
  @spec change_details(map()) :: %{String.t() => String.t() | [String.t()]}
  def change_details(%{direction: direction, from: from, to: to, line: line, visits: visits}) do
    %{
      "direction" => direction_words(to_string(direction)),
      "from" => from,
      "to" => to,
      "visits" => if(visits == [], do: "none", else: visits)
    }
    |> then(&if line, do: Map.put(&1, "line", line), else: &1)
  end

  defp direction_words("unchanged"), do: "none: it is offered to them already"
  defp direction_words("wider"), do: "wider: more people may use it"
  defp direction_words("moved"), do: "moved to another chat"
  defp direction_words("narrower"), do: "narrower: fewer people may use it"

  # A widening or a move asked under its passkey, its card saying who may
  # use the share now, who will, and the change, as `change_details/1`
  # words them, each within the preview's bounds; a tincture's card beside.
  defp audience_confirmation(arguments, shown, moving) do
    {resource, card} =
      case shown do
        {:entry, name} -> {name, %{}}
        {:tincture, name, card} -> {name, card}
      end

    details =
      case change_details(moving) do
        %{"visits" => "none"} = details ->
          Map.new(details, fn {key, text} -> {key, fitted(text)} end)

        details ->
          details
          |> Map.delete("visits")
          |> Map.new(fn {key, text} -> {key, fitted(text)} end)
          |> Map.merge(Map.new(bounded("visits", moving.visits)))
      end

    %{
      operation: "share.set_audience",
      arguments: arguments,
      resource: resource,
      details: Map.merge(card, details)
    }
  end

  defp direction(same, same), do: :unchanged
  defp direction(%{audience: "everyone"}, _thread), do: :narrower
  defp direction(_thread, %{audience: "everyone"}), do: :wider
  defp direction(_thread, _other_thread), do: :moved

  @doc """
  Set a share's two daily caps (`params`: `:share_id`, `:person_daily`,
  `:total_daily`), both written together: each absent or nil is no limit,
  `0` admits no use, `N` at most `N` a day. Caps already as named write
  and announce nothing.
  """
  @spec set_caps(Context.t(), map()) :: {:ok, :changed | :unchanged} | {:error, term()}
  def set_caps(%Context{} = ctx, %{share_id: id} = params) when is_binary(id) do
    actor = Context.actor(ctx)

    with :ok <- owner(ctx),
         {:ok, caps} <- caps_param(params),
         {:ok, share} <- Store.get(actor, id) do
      if Map.take(share, [:person_daily, :total_daily]) == caps and share.status == "active" do
        {:ok, :unchanged}
      else
        with {:ok, _set} <- Store.set_caps(actor, id, caps.person_daily, caps.total_daily) do
          announce(ctx.instance, ctx, :caps, id)
          {:ok, :changed}
        end
      end
    end
  end

  def set_caps(%Context{}, _params), do: {:error, :share_required}

  @doc """
  Revoke a share of the context's own athanor that still holds
  `expected`, the `%{audience: _, thread_id: _}` the caller was shown
  (`Arca.Shares.revoke/3`, which compares it in the revoke's transaction):
  the next use through it is refused, and a recipient's standing answer
  that names it no longer serves, so its line asks again. A share moved
  to another audience since is `{:error, {:conflict, sentence}}`, with
  nothing revoked; an absent or malformed `expected` is
  `{:error, :invalid_expected}`, never read as any audience. Its visits
  are revoked in the same transaction and each announced to its visitor
  after the commit, so their sockets end the frames' streams at once. A
  share already revoked is revoked again, so a retry finishes the job.
  """
  @spec revoke(Context.t(), String.t(), map()) :: {:ok, revoked()} | {:error, term()}
  def revoke(%Context{} = ctx, share_id, expected) when is_binary(share_id) do
    with {:ok, share, expected} <- revoking(ctx, share_id, expected),
         {:ok, revoked} <- revoke_as_shown(ctx, share_id, expected) do
      announce(ctx.instance, ctx, :revoked, share_id)
      frames_revoked(ctx.instance, revoked.frames)
      visitors = revoked.frames |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

      {:ok,
       %{
         shared: source_named(ctx, share),
         audience: audience_named(ctx, expected),
         visits: Enum.map(visitors, &Users.public_name(ctx.instance, &1))
       }}
    end
  end

  @doc """
  What revoking the share `share_id` of the context's own athanor, shown
  at `expected`, would take now: the thing it shares, by its name
  (`source_named/2`), and who it is offered to (`audience`, as
  `audience_named/2` says it). It refuses what `revoke/3` refuses before
  its transaction: a share the athanor does not hold
  (`{:error, :not_found}`), one moved from `expected`
  (`{:error, {:conflict, sentence}}`), an absent or malformed `expected`.
  """
  @spec revocation(Context.t(), String.t(), map()) ::
          {:ok, %{shared: String.t(), audience: String.t()}} | {:error, term()}
  def revocation(%Context{} = ctx, share_id, expected) when is_binary(share_id) do
    with {:ok, share, expected} <- revoking(ctx, share_id, expected) do
      {:ok, %{shared: source_named(ctx, share), audience: audience_named(ctx, expected)}}
    end
  end

  # The one resolve of a revoke, for what it would take (`revocation/3`)
  # and for the revoke itself (`revoke/3`): the owner's athanor, `expected`
  # as named, the share held and still at `expected`. A revoked share at
  # `expected` resolves, so a retry finishes the job; the store compares
  # `expected` again in the revoke's transaction.
  defp revoking(ctx, share_id, expected) do
    with :ok <- owner(ctx),
         {:ok, expected} <- expected_param(%{expected: expected}),
         {:ok, share} <- Store.get(Context.actor(ctx), share_id) do
      if %{audience: share.audience, thread_id: share.thread_id} == expected,
        do: {:ok, share, expected},
        else: {:error, {:conflict, @revoke_conflict}}
    end
  end

  @typedoc """
  What a revoke took: the thing that was `shared`, by its name, who it
  was offered to (`audience`, as `audience_named/2` says it), and the
  people whose visits it ended (`visits`), each by their public name.
  """
  @type revoked :: %{shared: String.t(), audience: String.t(), visits: [String.t()]}

  @doc """
  The name of the thing the share `share` shares, as its owner reads it:
  a key by its entry's name, a tincture by its own.
  """
  @spec source_named(Context.t(), map()) :: String.t()
  def source_named(%Context{} = ctx, share) do
    case share_source(share) do
      {:entry, id} ->
        case entry_name(ctx, id) do
          name when is_binary(name) -> name
          nil -> "a key whose name could not be read"
        end

      {:tincture, publisher, name} ->
        publisher <> "." <> name
    end
  end

  @doc """
  The active shares of the tincture `publisher` and `name` in the
  context's athanor, each `%{id, audience}` by its audience's words
  ("with everyone", "with one chat"), and their `digest`
  (`Arca.Shares.digest/1`): what uninstalling the tincture's last version
  takes with it, read before the person confirms
  (`Compendium.Cascade.related/2`), whose card carries the digest back. A
  store that cannot answer is `{:error, :unavailable}`, never a shorter
  list.
  """
  @spec of_tincture(Context.t(), String.t(), String.t()) ::
          {:ok, %{shares: [%{id: String.t(), audience: String.t()}], digest: String.t()}}
          | {:error, term()}
  def of_tincture(%Context{} = ctx, publisher, name)
      when is_binary(publisher) and is_binary(name) do
    with {:ok, shares} <- unavailable(Store.list(Context.actor(ctx))) do
      standing =
        for %{status: "active", publisher: ^publisher, name: ^name} = share <- shares,
            do: share

      {:ok,
       %{
         shares: Enum.map(standing, &%{id: &1.id, audience: audience_words(&1)}),
         digest: Store.digest(standing)
       }}
    end
  end

  defp audience_words(%{audience: "everyone"}), do: "with everyone"
  defp audience_words(_thread), do: "with one chat"

  @doc """
  Revoke every active share of the tincture `publisher` and `name` in the
  context's athanor: the uninstall of its last version, which the gate
  admitted (`Compendium.Cascade`), takes its shares before anything else
  goes, when they are the shares its person was shown, `shown` being
  their digest (`of_tincture/3`, nil when the card bound none). A share
  made, revoked or moved since
  refuses the revocation with nothing revoked, `{:error, :changed}`
  (`Arca.Shares.revoke_tincture/4`). Each revoked share is announced and
  its visits end as `revoke/3`'s do. Answers the shares revoked, each as
  `of_tincture/3` names it.
  """
  @spec revoke_tincture(Context.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, [%{id: String.t(), audience: String.t()}]}
          | {:error, :changed | term()}
  def revoke_tincture(%Context{} = ctx, publisher, name, shown)
      when is_binary(publisher) and is_binary(name) and (is_binary(shown) or is_nil(shown)) do
    # A card that bound no shares showed none: the digest of none.
    shown = shown || Store.digest([])

    with {:ok, %{shares: named}} <- of_tincture(ctx, publisher, name),
         {:ok, revoked} <- Store.revoke_tincture(Context.actor(ctx), publisher, name, shown) do
      revoked_with_tincture(ctx, %{
        share_ids: Enum.map(revoked.shares, & &1.id),
        frames: revoked.frames,
        shares: named
      })
    end
  end

  @doc """
  Announce the shares a tincture's removal revoked in its own transaction
  (`Arca.EntryStorage.delete_entry/6`, whose last revocation takes a
  share confirmed while the uninstall ran), and end their visits, as
  `revoke/3` does. Answers them, each `%{id, audience}` in its audience's
  words.
  """
  @spec revoked_with_tincture(Context.t(), %{
          share_ids: [String.t()],
          frames: list(),
          shares: [map()]
        }) :: {:ok, [%{id: String.t(), audience: String.t()}]}
  def revoked_with_tincture(%Context{} = ctx, %{share_ids: ids, frames: frames, shares: shares}) do
    Enum.each(ids, &announce(ctx.instance, ctx, :revoked, &1))
    frames_revoked(ctx.instance, frames)

    {:ok,
     for(
       share <- shares,
       share.id in ids,
       do: %{id: share.id, audience: words_of(share.audience)}
     )}
  end

  defp words_of("everyone"), do: "with everyone"
  defp words_of("with " <> _ = words), do: words
  defp words_of(_thread), do: "with one chat"

  defp revoke_as_shown(ctx, share_id, expected) do
    case Store.revoke(Context.actor(ctx), share_id, expected) do
      {:error, :conflict} -> {:error, {:conflict, @revoke_conflict}}
      result -> result
    end
  end

  # ---------------------------------------------------------------------------
  # Discovery
  # ---------------------------------------------------------------------------

  @doc """
  The share `share_id` as the context's person may use it
  (`t:binding_view/0`), or why not, in order: an unauthenticated caller
  (`{:error, :anonymous_denied}`), a person who does not stand
  (`{:error, :denied}`), a share that is absent, revoked, not to an
  audience holding the person or the person's own
  (`{:error, :not_offered}`), an owner who does not stand
  (`{:error, :owner_not_standing}`), a source no longer active
  (`{:error, {:entry_unavailable, status}}`) and a source that is not an
  attach-only entry of a shareable kind with a derivable digest
  (`{:error, :corrupt}`). A store that cannot answer is
  `{:error, :unavailable}`. Nothing is unsealed and no use is counted.
  """
  @spec binding(Context.t(), String.t()) :: {:ok, binding_view()} | {:error, term()}
  def binding(%Context{} = ctx, share_id) when is_binary(share_id) do
    with :ok <- person(ctx),
         :ok <- recipient_stands(ctx),
         {:ok, offered} <- source(ctx.instance, share_id),
         :ok <- offered_to(ctx, offered),
         :ok <- owner_stands(ctx.instance, offered) do
      view(ctx.instance, offered)
    end
  end

  @doc """
  The open chats the context's person sits in, each `%{id, name}` by the
  name a share's card gives it (a pair by its other person, a chat with
  people by its title, its other people and the day it was made), the
  latest message first: what the sharing sheet offers. A store that
  cannot answer is `{:error, :unavailable}`, never a shorter list.
  """
  @spec chats(Context.t()) :: {:ok, [%{id: String.t(), name: String.t()}]} | {:error, term()}
  def chats(%Context{} = ctx) do
    with :ok <- person(ctx),
         {:ok, threads} <- unavailable(Sanctum.SharedThreads.list(ctx.instance, ctx.user_id)) do
      collect(for(%{status: "active"} = thread <- threads, do: thread), fn thread ->
        with {:ok, name} <-
               unavailable(Sanctum.SharedThreads.described(ctx.instance, ctx.user_id, thread)),
             do: {:ok, %{id: thread.id, name: name}}
      end)
    end
  end

  @doc """
  Every tincture share offered to the context's person now, newest
  first, each `%{id, publisher, name, owner_name, audience, thread_id}`:
  active, to an audience holding the person, not their own, and its owner
  standing, as `visit/2` reads one. A store that cannot answer is
  `{:error, :unavailable}`, never a shorter list. A key's shares are
  `offered_with_use/1`'s.
  """
  @spec offered(Context.t()) :: {:ok, [map()]} | {:error, term()}
  def offered(%Context{} = ctx) do
    with :ok <- person(ctx),
         :ok <- recipient_stands(ctx),
         {:ok, rows} <- unavailable(Store.offered_to(Context.actor(ctx), [])),
         {:ok, pairs} <-
           admitted(
             ctx.instance,
             Enum.filter(rows, &tincture?/1),
             &offered_to(ctx, &1),
             &tincture_view/2
           ) do
      {:ok, Enum.map(pairs, &elem(&1, 1))}
    end
  end

  @doc """
  The tincture share `share_id` as the context's person may visit it now,
  by `binding/2`'s checks: `{:ok, %{share, owner, publisher, name}}`, its
  `owner` the owner's own context in the share's athanor, naming the
  owner; `{:own, %{publisher, name}}` for a tincture share of the person's
  own athanor; `{:error, :not_offered}` for every refusal alike (an
  absent, revoked or key share, an audience not holding the person, a
  person or an owner who does not stand); `{:error, :unavailable}` for a
  store that cannot answer.
  """
  @spec visit(Context.t(), String.t()) ::
          {:ok, %{share: map(), owner: Context.t(), publisher: String.t(), name: String.t()}}
          | {:own, %{publisher: String.t(), name: String.t()}}
          | {:error, :not_offered | :unavailable}
  def visit(%Context{} = ctx, share_id) when is_binary(share_id) do
    with :ok <- person(ctx),
         {:ok, %{source: nil, share: share} = offered} <- source(ctx.instance, share_id) do
      if offered.owner_user_id == ctx.user_id do
        {:own, %{publisher: share.publisher, name: share.name}}
      else
        with :ok <- recipient_stands(ctx),
             :ok <- offered_to(ctx, offered),
             :ok <- owner_stands(ctx.instance, offered) do
          {:ok,
           %{
             share: share,
             owner: owner_context(ctx.instance, offered),
             publisher: share.publisher,
             name: share.name
           }}
        end
      end
    end
    |> case do
      {:ok, %{owner: %Context{}}} = admitted -> admitted
      {:own, _tincture} = own -> own
      {:error, :unavailable} -> {:error, :unavailable}
      _refused -> {:error, :not_offered}
    end
  end

  @doc """
  The tincture share `share_id` as a card in the shared thread
  `thread_id` may open it for the context's person, read in one statement
  with their seat there (`Arca.Shares.visit_in/3`): `:visit` for a share
  to that thread, the person seated in it and both they and the owner
  standing; `:own` for the person's own share to that thread, they seated
  in it; `{:error, :not_offered}` for every refusal alike, a share of
  theirs to everyone or to another thread among them; `{:error,
  :unavailable}` for a store that cannot answer.
  """
  @spec visit_in(Context.t(), String.t(), String.t()) ::
          :visit | :own | {:error, :not_offered | :unavailable}
  def visit_in(%Context{} = ctx, share_id, thread_id)
      when is_binary(share_id) and is_binary(thread_id) do
    with :ok <- person(ctx) do
      case Store.visit_in(Context.actor(ctx), share_id, thread_id) do
        {:ok, %{owner_user_id: owner}} when owner == ctx.user_id ->
          :own

        {:ok, offered} ->
          with :ok <- recipient_stands(ctx),
               :ok <- owner_stands(ctx.instance, offered),
               do: :visit

        {:error, :not_found} ->
          {:error, :not_offered}

        {:error, _unanswered} ->
          {:error, :unavailable}
      end
    end
    |> case do
      result when result in [:visit, :own] -> result
      {:error, :unavailable} -> {:error, :unavailable}
      _refused -> {:error, :not_offered}
    end
  end

  @doc """
  The shares of keys offered to the context's person, as `binding/2`
  answers each, newest first, each with the person's own count of its use
  today (`used_today`), as a claim counts it, and no other person's, and
  the most a person may use it in a day (`person_daily`, nil for no
  limit). A share `binding/2` would refuse is left out; a store that
  cannot answer is `{:error, :unavailable}`, never a shorter list.
  """
  @spec offered_with_use(Context.t()) :: {:ok, [map()]} | {:error, term()}
  def offered_with_use(%Context{} = ctx) do
    with {:ok, pairs} <- offered_pairs(ctx) do
      collect(pairs, fn {offered, view} ->
        owner = Context.actor(owner_context(ctx.instance, offered))

        with {:ok, count} <- unavailable(Usage.used_today(owner, view.id, ctx.user_id)),
             do:
               {:ok,
                view
                |> Map.put(:used_today, count)
                |> Map.put(:person_daily, offered.share.person_daily)}
      end)
    end
  end

  defp offered_pairs(ctx) do
    with :ok <- person(ctx),
         :ok <- recipient_stands(ctx),
         {:ok, rows} <- unavailable(Store.offered_to(Context.actor(ctx), [])) do
      admitted(ctx.instance, Enum.reject(rows, &tincture?/1), &offered_to(ctx, &1))
    end
  end

  defp tincture?(%{source: source}), do: is_nil(source)

  # ---------------------------------------------------------------------------
  # The attach path
  # ---------------------------------------------------------------------------

  @doc """
  The share `share_id` as a run's credential line may use it, read as
  `recipient`'s, the person the run's questions ask (a webhook's run is
  its creator's): `binding/2`'s checks and view, with `recipient` in the
  place of the context's person, so a share is used only while it is
  offered to the one who chose it. Nothing is unsealed and no use is
  counted.
  """
  @spec usable(Context.t(), String.t(), String.t()) :: {:ok, binding_view()} | {:error, term()}
  def usable(%Context{} = ctx, share_id, recipient)
      when is_binary(share_id) and is_binary(recipient),
      do: binding(as_recipient(ctx, recipient), share_id)

  @doc """
  Resolve the share `share_id`, chosen by `recipient`'s answer to a
  credential line, for one attached request: the value of the source
  entry's field that answers the need's field `need_field` of `need`
  (`Sanctum.VaultReader.field_map/2`), for `request` (`%{uri: %URI{},
  method: _}`).

  In order, nothing counted or unsealed before a check that refuses:
  `recipient` stands, the share is active and offered to them now and is
  not their own, its owner stands, its source is active, attach-only and
  of a shareable kind (`usable/3`'s refusals); the source fits the need
  (`{:error, :entry_unfit}`); the request is inside the source's
  destination (`{:error, :destination_mismatch}`); one use is counted
  under the share's caps, refused under a set cap that is reached
  (`{:error, {:connection_cap, reset_at}}`) and as not offered when the
  row was revoked or its audience moved; then the material is unsealed
  under the owner's internal context at the digest just read
  (`{:error, :binding_went_stale}` when the source moved in between) and
  the one field is read (`{:error, {:missing_field, need_field}}`).

  A use counted stands whatever follows: the request was admitted. The
  value is answered alone; the rest of the material never leaves here.
  """
  @spec attach_value(
          Context.t(),
          String.t(),
          String.t(),
          %{uri: URI.t(), method: String.t()},
          {String.t(), map()}
        ) :: {:ok, String.t()} | {:error, term()}
  def attach_value(
        %Context{} = ctx,
        share_id,
        recipient,
        %{uri: %URI{}, method: method} = request,
        {need_field, need}
      )
      when is_binary(share_id) and is_binary(recipient) and is_binary(method) and
             is_binary(need_field) and is_map(need) do
    ctx = as_recipient(ctx, recipient)

    with :ok <- person(ctx),
         :ok <- recipient_stands(ctx),
         {:ok, offered} <- source(ctx.instance, share_id),
         :ok <- offered_to(ctx, offered),
         :ok <- owner_stands(ctx.instance, offered),
         {:ok, view} <- view(ctx.instance, offered),
         {:ok, %{^need_field => entry_field}} <- field_map(view, need),
         :ok <- inside(offered.source.destination, request) do
      owner = owner_context(ctx.instance, offered)

      with {:ok, _counted} <- claim(owner, offered.share, ctx.user_id),
           {:ok, payload} <- unseal(owner, offered.source.id, view.binding_digest) do
        field_value(payload, {:field, need_field, entry_field})
      end
    else
      {:ok, _no_such_field} -> {:error, :entry_unfit}
      {:error, _} = refused -> refused
    end
  end

  # The share's source as the need reads it: its field map, when it fits.
  defp field_map(view, need) do
    if VaultReader.fits?(view, need),
      do: {:ok, VaultReader.field_map(view, need)},
      else: {:error, :entry_unfit}
  end

  # The context a share's checks read as `recipient`'s: the person whose
  # answer chose the share, in the run's athanor.
  defp as_recipient(%Context{} = ctx, recipient), do: %Context{ctx | user_id: recipient}

  @doc """
  Delete the day counts older than `Arca.ShareUsage.kept_days/0`, in
  every athanor, under the platform's system actor, naming no share and
  no person, for `Cyfr.RetentionScheduler`. Answers how many went.
  """
  @spec sweep_usage(Prima.Instance.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep_usage(instance), do: Usage.sweep(Prima.Actor.system(instance))

  @doc false
  # Announce `kind` for each share in `share_ids`, a change another
  # module's transaction made to the share's source: an entry's rebind,
  # rotation, revoke or delete (`Sanctum.Vault`), or a standing transition.
  @spec announce_each(Prima.Instance.t(), Context.t() | nil, kind(), [String.t()]) :: :ok
  def announce_each(instance, ctx, kind, share_ids) when kind in @kinds and is_list(share_ids) do
    Enum.each(share_ids, &announce(instance, ctx, kind, &1))
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # The owner's own internal context, in the share's athanor, naming the
  # owner: the one place it is built for a share. It projects a system
  # actor of that athanor alone, wider than a person's, and reads only the
  # share's own use rows and its source entry, for the person whose answer
  # chose it, or runs a visit of the owner's tincture.
  defp owner_context(instance, %{share: share, owner_user_id: owner}),
    do:
      Context.internal(instance,
        via: :system,
        athanor_id: share.athanor_id,
        scope: :athanor,
        user_id: owner
      )

  # The claim is held to the audience the person was admitted under: a
  # revoke that landed after the share was read is waited for by the
  # claim's lock and refuses it, and a narrowing, which takes no lock, is
  # read under that lock and refuses it too. Either way the share is no
  # longer offered.
  defp claim(owner, share, user_id) do
    admitted = %{audience: share.audience, thread_id: share.thread_id}

    case Usage.claim(Context.actor(owner), share.id, user_id, admitted) do
      {:ok, counted} -> {:ok, counted}
      {:error, {:share_unavailable, _status}} -> {:error, :not_offered}
      {:error, :audience_changed} -> {:error, :not_offered}
      {:error, :not_found} -> {:error, :not_offered}
      {:error, {:connection_cap, _reset_at}} = capped -> capped
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The one unseal, through the owner's own read. Its refusals are this
  # module's own words and carry nothing the read decoded: a source moved
  # since the digest was compared is stale, one gone is no longer offered,
  # and any material that does not open or decode is `:unseal_failed`,
  # whatever the reader or the decoder answered.
  defp unseal(owner, entry_id, digest) do
    case VaultReader.load_and_unseal(owner, %{entry_id: entry_id, binding_digest: digest}) do
      {:ok, _entry, payload} ->
        {:ok, payload}

      {:error, {:entry_unavailable, status}} when is_binary(status) ->
        {:error, {:entry_unavailable, status}}

      {:error, :binding_mismatch} ->
        {:error, :binding_went_stale}

      {:error, :not_found} ->
        {:error, :not_offered}

      {:error, outage} when outage in [:unavailable, :database_error] ->
        {:error, :unavailable}

      {:error, _unopened_or_undecoded} ->
        {:error, :unseal_failed}
    end
  end

  defp person(%Context{authenticated: false}), do: {:error, :anonymous_denied}
  defp person(%Context{user_id: user_id}) when is_binary(user_id) and user_id != "", do: :ok
  defp person(%Context{}), do: {:error, :anonymous_denied}

  # A write is made in the person's own athanor, on the interactive class.
  defp owner(ctx) do
    with :ok <- owner_reader(ctx) do
      case Authz.authorize_interactive(ctx) do
        {:ok, :interactive} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp owner_reader(%Context{} = ctx) do
    with :ok <- person(ctx) do
      if Sanctum.Tenancy.Users.own_athanor?(ctx.instance, ctx.user_id, ctx.athanor_id),
        do: :ok,
        else: {:error, :not_own_athanor}
    end
  end

  defp recipient_stands(ctx) do
    case Sanctum.Caller.stands?(ctx.instance, ctx.user_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :denied}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp owner_stands(instance, %{owner_user_id: owner}) do
    case Sanctum.Caller.stands?(instance, owner) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :owner_not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The share and its source by the id a binding names. An absent share is
  # not offered to anyone.
  defp source(instance, share_id) do
    case Store.get_for_source(Prima.Actor.system(instance), share_id) do
      {:ok, offered} -> {:ok, offered}
      {:error, :not_found} -> {:error, :not_offered}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Offered to the context's person: active, to an audience that holds
  # them, read now, and never their own.
  defp offered_to(ctx, %{share: share} = offered) do
    with :ok <- active(offered),
         :ok <- not_own(ctx, offered) do
      in_audience(ctx, share)
    end
  end

  defp active(%{share: %{status: "active"}}), do: :ok
  defp active(%{share: _revoked}), do: {:error, :not_offered}

  defp not_own(%Context{user_id: user_id}, %{owner_user_id: user_id}), do: {:error, :not_offered}
  defp not_own(%Context{}, _offered), do: :ok

  defp in_audience(_ctx, %{audience: "everyone"}), do: :ok

  defp in_audience(ctx, %{audience: "thread", thread_id: thread_id}) when is_binary(thread_id) do
    case Store.member?(Context.actor(ctx), thread_id, ctx.user_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :not_offered}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp in_audience(_ctx, _share), do: {:error, :not_offered}

  # The offered rows `admit` holds for the person, each through the owner's
  # standing and the source's checks as `binding/2` makes them, beside its
  # view. A refusal leaves the share out; an outage fails the whole read.
  defp admitted(instance, rows, admit, view \\ &view/2) do
    rows
    |> Enum.reduce_while({:ok, []}, fn offered, {:ok, acc} ->
      result =
        with :ok <- admit.(offered),
             :ok <- owner_stands(instance, offered),
             do: view.(instance, offered)

      case result do
        {:ok, view} -> {:cont, {:ok, [{offered, view} | acc]}}
        {:error, :unavailable} -> {:halt, {:error, :unavailable}}
        {:error, _refused} -> {:cont, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, views} -> {:ok, Enum.reverse(views)}
      error -> error
    end
  end

  # A tincture share as it is offered: its tincture and its owner's name.
  defp tincture_view(instance, %{share: share, source: nil, owner_user_id: owner}) do
    {:ok,
     %{
       id: share.id,
       publisher: share.publisher,
       name: share.name,
       owner_name: Users.public_name(instance, owner),
       audience: share.audience,
       thread_id: share.thread_id
     }}
  end

  # A tincture share binds no key.
  defp view(_instance, %{source: nil}), do: {:error, :not_offered}

  # The source's binding facts with the digest derived from its columns,
  # or why it binds nothing: a source no longer active, and a row no share
  # could have named (not attach-only, of a kind no share offers, or with
  # binding columns that derive no digest), which is damage.
  defp view(instance, %{share: share, source: source, owner_user_id: owner}) do
    with :ok <- source_active(source),
         :ok <- source_held(source),
         {:ok, digest} <- derived_digest(source) do
      {:ok,
       %{
         id: share.id,
         owner: Users.public_name(instance, owner),
         audience: share.audience,
         thread_id: share.thread_id,
         kind: source.kind,
         provider_hint: source.provider_hint || "",
         field_names: decode_list(source.field_names),
         destination: decode_destination(source.destination),
         binding_digest: digest,
         status: source.status,
         attach_only: true
       }}
    end
  end

  defp source_active(%{status: "active"}), do: :ok
  defp source_active(%{status: status}), do: {:error, {:entry_unavailable, status}}

  defp source_held(%{attach_only: true, kind: kind}) do
    if kind in Prima.CredentialKinds.shareable(), do: :ok, else: corrupt()
  end

  defp source_held(_disclosed), do: corrupt()

  defp derived_digest(source) do
    case VaultReader.binding_digest(source) do
      {:ok, digest} -> {:ok, digest}
      {:error, _underivable} -> corrupt()
    end
  end

  defp corrupt, do: {:error, :corrupt}

  # The request inside the source's destination, its stored text read back
  # through the grammar: a row whose destination is absent or does not
  # read admits nothing.
  defp inside(text, %{uri: uri, method: method}) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map),
         true <- Prima.Destination.matches?(destination, uri, method) do
      :ok
    else
      _outside_absent_or_unreadable -> {:error, :destination_mismatch}
    end
  end

  defp field_value(%{"fields" => fields}, {:field, need_field, entry_field}) do
    case Map.fetch(fields, entry_field) do
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _absent -> {:error, {:missing_field, need_field}}
    end
  end

  defp field_value(_payload, {:field, need_field, _entry_field}),
    do: {:error, {:missing_field, need_field}}

  # The entry of the person's own athanor a creation names, read for the
  # confirmation's preview; the store reads it again under its lock.
  # The shared entry by the name its person sees it under, for a
  # confirmation's preview: an entry that cannot be read, or a name the
  # preview cannot hold, names nothing, never the share's id, and changes
  # nothing else about the change.
  defp entry_name(ctx, entry_id) do
    with {:ok, %{name: name}} <- own_entry(ctx, entry_id),
         true <- Prima.Identity.Encoding.text?(name, Prima.Confirmation.Preview.max_text()) do
      name
    else
      _unnamed -> nil
    end
  end

  defp own_entry(ctx, entry_id) do
    case Arca.VaultStorage.get(Context.actor(ctx), entry_id) do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # A second active share of one source to one audience is refused before
  # a confirmation is asked; the store's natural keys refuse one that lands
  # between this read and its insert.
  defp not_shared(ctx, source, audience) do
    case Store.list(Context.actor(ctx)) do
      {:ok, shares} ->
        if Enum.any?(shares, &same_share?(&1, source, audience)),
          do: {:error, :already_shared},
          else: :ok

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp same_share?(share, source, audience) do
    share.status == "active" and share_source(share) == source and
      %{audience: share.audience, thread_id: share.thread_id} == audience
  end

  # Exactly one source: an entry by its id, or a tincture by its reference
  # (`t:<publisher>.<name>`, every version of it).
  defp source_param(params) do
    case {Map.get(params, :entry_id), Map.get(params, :tincture)} do
      {id, nil} when is_binary(id) and id != "" -> {:ok, {:entry, id}}
      {nil, reference} when is_binary(reference) -> tincture_param(reference)
      _neither_or_both -> {:error, :source_required}
    end
  end

  defp tincture_param(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %Prima.EntryRef{kind: "t", namespace: publisher, name: name, version: nil}} ->
        {:ok, {:tincture, publisher, name}}

      _other ->
        {:error, :invalid_tincture}
    end
  end

  defp share_source(%{vault_entry_id: id}) when is_binary(id), do: {:entry, id}
  defp share_source(%{publisher: publisher, name: name}), do: {:tincture, publisher, name}

  defp source_attrs({:entry, id}), do: %{entry_id: id}
  defp source_attrs({:tincture, publisher, name}), do: %{publisher: publisher, name: name}

  # The source a creation names, read for its card: an entry the store
  # would share (`Arca.Shares.eligible/1`), or a tincture of the athanor.
  defp shareable(ctx, {:entry, id}) do
    with {:ok, entry} <- own_entry(ctx, id),
         :ok <- Store.eligible(entry),
         do: {:ok, {:entry, entry.name}}
  end

  defp shareable(ctx, {:tincture, _publisher, _name} = source), do: shown(ctx, source)

  # What a confirmation shows of a share's source: an entry by the name its
  # person sees it under, or nil when it cannot be read; a tincture by its
  # card, which a store that cannot answer refuses rather than shortens.
  defp shown(ctx, {:entry, id}), do: {:ok, {:entry, entry_name(ctx, id)}}

  defp shown(ctx, {:tincture, publisher, name}) do
    with {:ok, manifest} <- tincture_manifest(ctx, publisher, name),
         {:ok, reagents} <- reagents(manifest),
         {:ok, answers} <-
           standing(ctx, Caller.encode({:tincture, publisher <> "." <> name}), reagents),
         {:ok, shared?} <- ever_shared(ctx, {:tincture, publisher, name}) do
      {:ok, {:tincture, name, card(reagents, answers, shared?)}}
    end
  end

  # Whether any share of `source` was ever made in the athanor, active or
  # revoked.
  defp ever_shared(ctx, source) do
    case Store.list(Context.actor(ctx)) do
      {:ok, shares} -> {:ok, Enum.any?(shares, &(share_source(&1) == source))}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The newest version's manifest of the athanor's tincture, through the
  # entry-facts port.
  defp tincture_manifest(ctx, publisher, name) do
    case Sanctum.Consent.Entries.get_latest(ctx, name, publisher, "t") do
      {:ok, %{manifest: stored}} ->
        case Prima.Manifest.decode_strict(stored) do
          {:ok, manifest} -> {:ok, manifest}
          {:error, _undecoded} -> {:error, :unavailable}
        end

      {:error, :not_found} ->
        {:error, :not_found}

      _unanswered ->
        {:error, :unavailable}
    end
  end

  # The reagents the tincture's manifest names, each `{publisher, name,
  # version}`, the version it pins or nil, beside its reference.
  defp reagents(manifest) do
    case Prima.Manifest.Dependencies.from_manifest(manifest) do
      {:ok, dependencies} ->
        {:ok,
         for(
           %{dep_kind: "r", dep_namespace: publisher, dep_name: name, dep_version: version} <-
             dependencies,
           uniq: true,
           do: {Prima.EntryRef.build("r", publisher, name), publisher, name, version}
         )}

      {:error, _unread} ->
        {:error, :unavailable}
    end
  end

  # The owner's standing answers for those reagents that a visit's run of
  # the tincture would use now, each at the release the tincture pins, read
  # by the rule the run reads them by (`Sanctum.Questions.visit_uses/5`).
  defp standing(ctx, caller, reagents) do
    collect(reagents, fn {_reference, publisher, name, version} ->
      case Sanctum.Questions.visit_uses(ctx, publisher, name, version, caller) do
        {:ok, uses} -> {:ok, uses}
        {:error, _unanswered} -> {:error, :unavailable}
      end
    end)
    |> case do
      {:ok, answers} -> {:ok, List.flatten(answers)}
      error -> error
    end
  end

  # A tincture share's card: the reagents its manifest names, the owner's
  # standing answers for them a visit's run would use now, by kind, never
  # a value, and what a visit spends and opens. What is distinct is decided
  # on the whole item, before any cut (`bounded/2`).
  defp card(reagents, answers, shared?) do
    by_kind =
      Enum.reduce(answers, %{}, fn answer, acc ->
        case answer_item(answer) do
          {kind, item} -> Map.update(acc, kind, [item], &[item | &1])
          nil -> acc
        end
      end)

    lists =
      [{"reagents", Enum.uniq(Enum.map(reagents, &elem(&1, 0)))}] ++
        for kind <- ~w(addresses keys storage secrets),
            items = Enum.uniq(Enum.reverse(Map.get(by_kind, kind, []))),
            items != [],
            do: {kind, items}

    lists
    |> Enum.flat_map(fn {name, items} -> bounded(name, items) end)
    |> Map.new()
    |> Map.put("warnings", tincture_warnings(shared?))
  end

  # What a tincture's card says of its state: that only the owner's window
  # used it is true while no share of it was ever made (a share is never
  # deleted, `Arca.Shares`), since a visit may have come through any.
  defp tincture_warnings(shared?) do
    [
      "Whoever visits it runs it as you, in your athanor, on your answers, keys and budget.",
      "An always you give later serves every visitor too.",
      if(shared?,
        do: "Its state opens to its visitors: they see it, change it and see who wrote each key.",
        else:
          "Its state, used by your window alone until now, opens to its visitors: they see it, change it and see who wrote each key."
      ),
      "You can revoke the share at any time."
    ]
  end

  # A list of distinct items past the confirmation's bound shows its first
  # items and the count of the rest; each shown item is cut last, so two
  # that read alike once cut both show.
  defp bounded(name, items) do
    {shown, rest} = Enum.split(items, Prima.Confirmation.Preview.max_list())
    shown = {name, Enum.map(shown, &fitted/1)}
    if rest == [], do: [shown], else: [shown, {name <> "_more", "#{length(rest)} more"}]
  end

  # An item the confirmation's bound cannot hold whole, cut to it at a
  # character's edge and marked, so no answer the owner could give
  # prevents a share; the bound stays the preview's.
  defp fitted(item), do: fitted(item, Prima.Confirmation.Preview.max_text())

  defp fitted(item, max) do
    if byte_size(item) <= max,
      do: item,
      else: whole_characters(binary_part(item, 0, max - byte_size("…"))) <> "…"
  end

  # A cut that split a character steps back to its start.
  defp whole_characters(bytes) do
    if String.valid?(bytes),
      do: bytes,
      else: whole_characters(binary_part(bytes, 0, byte_size(bytes) - 1))
  end

  # One standing answer as its card names it, by kind, never a value: an
  # address, a key by its entry's name, a storage act with its pattern, a
  # secret by name. An answer that refuses says so.
  defp answer_item(%{line: line, effect: effect} = answer) do
    refused = if effect == "deny", do: " (always refused)", else: ""

    case Prima.Question.Line.decode(line) do
      {:ok, {:http, host}} ->
        {"addresses", host <> refused}

      {:ok, {:credential, {need, target}}} ->
        {"keys", "#{need} for #{target}#{used(answer)}#{refused}"}

      {:ok, {:storage, {act, path}}} ->
        {"storage", "#{act} #{path}#{refused}"}

      {:ok, {:secret, need}} ->
        {"secrets", "#{need}#{used(answer)}#{refused}"}

      _other_kind ->
        nil
    end
  end

  # The entry an allow uses, by the name its person sees it under.
  defp used(%{entry: %{name: name}}), do: ": " <> name
  defp used(_deny), do: ""

  # The change a creation or a widening confirms: the source by its name,
  # the audience and caps, and for a tincture its card.
  defp sharing_change(operation, arguments, {:entry, name}, audience, caps) do
    details =
      if operation == "share.create",
        do: Map.put(sharing_details(audience, caps), "warnings", @entry_warnings),
        else: sharing_details(audience, caps)

    %{operation: operation, arguments: arguments, resource: name, details: details}
  end

  defp sharing_change(operation, arguments, {:tincture, name, card}, audience, caps) do
    %{
      operation: operation,
      arguments: arguments,
      resource: name,
      details: Map.merge(sharing_details(audience, caps), card)
    }
  end

  # The words of a tincture share's line in a chat, naming its owner and the
  # share by its visit address, worded as what happened then, so a revoke,
  # which writes no line, leaves none that says it is shared now; a key's
  # share writes none.
  defp line_words(ctx, {:tincture, _publisher, name}, share_id),
    do:
      Users.public_name(ctx.instance, ctx.user_id) <>
        " shared " <> name <> " here: " <> link(ctx.instance, share_id)

  defp line_words(_ctx, {:entry, _id}, _share_id), do: nil

  @doc """
  The visit address of the share `share_id`: the CYFR's shared address
  (`Sanctum.shared_address/1`, which every opened CYFR has), then
  `/visit/` and the id. `Prima.Links.kind/2` reads it as this CYFR's visit.
  """
  @spec link(Prima.Instance.t(), String.t()) :: String.t()
  def link(%Prima.Instance{} = instance, share_id) when is_binary(share_id),
    do: Sanctum.shared_address(instance) <> "/visit/" <> share_id

  # A line written in a thread, announced once its transaction committed.
  defp posted(_instance, nil), do: :ok
  defp posted(instance, thread_id), do: Sanctum.SharedThreads.posted(instance, thread_id)

  # Each visit a committed change revoked, told to its visitor, as a
  # frame's own revocation is, so its socket ends the frame's streams at
  # once.
  defp frames_revoked(instance, frames) do
    Enum.each(frames, fn {owner, id} ->
      Sanctum.Telemetry.frame_credential_changed(instance, owner, id, :revoked)
    end)
  end

  defp audience_param(params) do
    audience = %{audience: Map.get(params, :audience), thread_id: Map.get(params, :thread_id)}

    if Store.audience_valid?(audience),
      do: {:ok, audience},
      else: {:error, :invalid_audience}
  end

  defp expected_param(%{expected: %{} = expected}) do
    audience = %{audience: Map.get(expected, :audience), thread_id: Map.get(expected, :thread_id)}

    if Store.audience_valid?(audience),
      do: {:ok, audience},
      else: {:error, :invalid_expected}
  end

  defp expected_param(_params), do: {:error, :invalid_expected}

  defp as_expected(share, expected) do
    if %{audience: share.audience, thread_id: share.thread_id} == expected,
      do: :ok,
      else: {:error, {:conflict, @audience_conflict}}
  end

  # Widening: the audience becomes everyone, or another thread.
  defp widens?(%{audience: "everyone"}, _requested), do: false
  defp widens?(_held, %{audience: "everyone"}), do: true
  defp widens?(%{thread_id: held}, %{thread_id: requested}), do: held != requested

  # Each cap absent for no limit, else an integer from 0 to the share's
  # maximum; a text or a float is refused, never cast.
  defp caps_param(params) do
    caps = %{
      person_daily: Map.get(params, :person_daily),
      total_daily: Map.get(params, :total_daily)
    }

    if Enum.all?(Map.values(caps), &Store.cap?/1),
      do: {:ok, caps},
      else: {:error, :invalid_caps}
  end

  defp usage_days(days) when is_integer(days) and days >= 1 do
    if days <= Usage.kept_days(), do: :ok, else: {:error, :invalid_days}
  end

  defp usage_days(_days), do: {:error, :invalid_days}

  # What a person proving a share is shown: who it is offered to
  # (`audience_shown/2`) and its caps, never a value.
  defp sharing_details(to, caps), do: Map.merge(to, cap_details(caps))

  # Who a share is offered to, as its owner reads it before the passkey:
  # `audience`, everyone on this CYFR, or `chat`, a chat by its name with
  # its people and day (`Sanctum.SharedThreads.described/3`), which the
  # preview's bound holds whole; the
  # confirmation's arguments bind the chat's id. A chat the owner holds no
  # seat in is refused as the store refuses it.
  defp audience_shown(_ctx, %{audience: "everyone"}),
    do: {:ok, %{"audience" => "everyone on this CYFR"}}

  defp audience_shown(ctx, %{audience: "thread", thread_id: thread_id}) do
    with {:ok, thread} <- Sanctum.SharedThreads.get(ctx.instance, ctx.user_id, thread_id),
         {:ok, name} <- Sanctum.SharedThreads.described(ctx.instance, ctx.user_id, thread) do
      {:ok, %{"chat" => name}}
    else
      {:error, {:not_found, _what, _id}} -> {:error, :not_member}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  Who the share `share` (its `audience` and `thread_id`) is offered to,
  as the context's person, its owner, reads it: everyone on this CYFR, or
  a chat by its name (`Sanctum.SharedThreads.described/3`). A chat the
  owner no longer sits in, whose name they may not read, is said as such.
  """
  @spec audience_named(Context.t(), map()) :: String.t()
  def audience_named(%Context{}, %{audience: "everyone"}), do: "everyone on this CYFR"

  def audience_named(%Context{} = ctx, %{audience: "thread", thread_id: thread_id}) do
    case audience_shown(ctx, %{audience: "thread", thread_id: thread_id}) do
      {:ok, %{"chat" => name}} -> "the chat " <> name
      {:error, :not_member} -> "a chat you are no longer in"
      {:error, _unanswered} -> "a chat whose name could not be read"
    end
  end

  @doc """
  The words that tell apart two of the owner's shares that read alike in
  every other way, by the order they were made in, `nth` counting from 1:
  "made first", "made second", "made 4th". Never "1 of 2", which reads as
  a page count.
  """
  @spec made_order(pos_integer()) :: String.t()
  def made_order(1), do: "made first"
  def made_order(2), do: "made second"
  def made_order(3), do: "made third"

  def made_order(nth) when is_integer(nth) and nth > 3 do
    suffix =
      cond do
        rem(nth, 100) in 11..13 -> "th"
        rem(nth, 10) == 1 -> "st"
        rem(nth, 10) == 2 -> "nd"
        rem(nth, 10) == 3 -> "rd"
        true -> "th"
      end

    "made #{nth}#{suffix}"
  end

  defp cap_details(caps) when map_size(caps) == 0, do: %{}

  defp cap_details(caps) do
    %{
      "person_daily" => cap_words(caps.person_daily),
      "total_daily" => cap_words(caps.total_daily)
    }
  end

  defp cap_words(nil), do: "no limit"
  defp cap_words(cap), do: Integer.to_string(cap)

  defp unavailable({:ok, _} = ok), do: ok
  defp unavailable({:error, _unanswered}), do: {:error, :unavailable}

  defp collect(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp owner_view(instance, share, used_today) do
    %{
      id: share.id,
      entry_id: share.vault_entry_id,
      tincture: share.publisher && Prima.EntryRef.build("t", share.publisher, share.name),
      link: share.publisher && link(instance, share.id),
      audience: share.audience,
      thread_id: share.thread_id,
      person_daily: share.person_daily,
      total_daily: share.total_daily,
      status: share.status,
      used_today: used_today,
      created_at: share.inserted_at
    }
  end

  defp decode_destination(text) when is_binary(text) do
    case Prima.Json.decode(text) do
      {:ok, %{} = destination} -> destination
      _ -> nil
    end
  end

  defp decode_destination(_absent), do: nil

  defp decode_list(json) when is_binary(json) do
    case Prima.Json.decode(json) do
      {:ok, list} when is_list(list) -> list |> Enum.filter(&is_binary/1) |> Enum.sort()
      _ -> []
    end
  end

  defp decode_list(_absent), do: []

  # One event per kind, the kinds `Prima.ShareKinds.all/0`'s and no other:
  # the telemetry catalog's source scan finds the family here and reads its
  # kinds from that list. The share, the kind and who acted travel; never
  # an entry, an audience or a value.
  defp announce(instance, ctx, kind, id) when kind in @kinds do
    :telemetry.execute(
      [:cyfr, :sanctum, :share, kind],
      %{count: 1},
      %{instance: instance, share_id: id, kind: kind, user_id: actor_id(ctx)}
    )
  end

  defp actor_id(%Context{user_id: user_id}), do: user_id
  defp actor_id(nil), do: nil
end
