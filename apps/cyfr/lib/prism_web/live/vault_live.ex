# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VaultLive do
  @moduledoc """
  The operator's vault entries: list, create, rename, rotate,
  re-authorize, change where an entry may go, make one its provider's
  default, revoke, delete — all through the vault MCP verbs, so this
  surface holds no rules of its own. Material flows one way: forms
  accept field values; nothing here ever displays them.

  OAuth entries start a browser grant via `vault.authorize`; the
  callback completes it server-side and the vault PubSub topic refreshes
  this view when the entry lands. A grant for a provider with no OAuth
  client set is refused for it before anything is confirmed, and the page
  says a client is needed, offers Set client for that provider and shows
  the return address to register with it. A grant's answer stands where
  it was asked: under Start authorization, or in the row of the entry
  re-authorized. The return address and the
  providers whose endpoints are preset are what `oauth.list` answers
  beside the stored clients; an entry for any other provider names its
  endpoints.

  `/vault?need=<reagent reference>` opens the create form with the key
  the reagent declares it needs (`Prima.Manifest.Needs.required_credential/1`)
  as plain hints beside the empty fields: its reason, field names and hosts.
  Nothing is filled in from it; of it, only the name of the field the
  reagent reads is used, as the field a key typed with no field name of
  its own is stored under, which the form says in plain sight beside its
  fold before anything is confirmed. A reference that names no reagent, or does not
  resolve, opens the plain form. Aqua's
  page is the one that links here with a need (its Add key and Change
  key), so a form opened with one offers the way to Aqua.

  The create form makes a key of three fields, whether or not an entry
  is installed: its name, its one value, and where it may be sent
  (`PrismWeb.VaultKey.create_args/1`). Under Advanced stand what few need:
  an optional label, the name of the key's field, its kind (`API key` or
  `Bundle of fields`; an OAuth entry is made through the OAuth form),
  several fields as `FIELD=value` lines in place of the one value, the
  rest of its destination and whether reagents may read it. A form
  refused says so under the field the refusal is about, opening the fold
  that holds it, and under itself when it is about no one field; the
  refusal goes when that field changes or the form is sent again. A key just added is marked where it
  stands in the list. What a need is offered is decided
  by its hosts against the entry's destination; the label only ranks an
  entry for a need of that provider and names the default an entry
  becomes.

  Every new entry names where its material may go — the destination's
  hosts, and optionally its scheme, port, methods and paths — and whether
  a reagent may read it. Neither is prefilled: the person types the
  destination, and disclosure is off until they turn it on
  (`PrismWeb.SystemLayer.destination_params/1`). Each entry's row shows
  its name, where it goes, whether reagents may read it and what uses
  it, and one Manage, which opens the row on its acts (replace, rename,
  change destination, share, make default, revoke, delete) and on its
  Details, where its identifier, kind and field names are; the row is
  open while one of its acts is under way. Each act is answered where it
  was pressed, until the next press: a refusal under the row's acts (a
  share's under its row, the providers' apps' and the sign-in's under
  their forms), a key or share changed marked where it stands, and what a
  revoke took said in the row; a notice says only what has no place left
  on the page, a key deleted or an app removed. While a form is open the
  header offers nothing, and the form's one Cancel closes it. A key of one
  field is replaced by its new value alone. The parts on sharing and on
  the providers' OAuth apps are drawn only when they hold something. Change
  destination moves where it goes and who reads it through `vault.rebind`, which asks a fresh
  confirmation when it widens what the entry admits: an attach-only
  entry's value is never handed to a reagent, and CYFR attaches it to
  requests bound for the entry's destination. Each entry the athanor uses
  by default for its provider (`vault.list`'s `defaults`) says so, and
  any other active entry naming a provider offers Make default
  (`vault.set_default`), which moves no consent. Rename (`vault.rename`),
  offered on every entry but a revoked one, changes an entry's name
  alone. A program or connection that reads the entry by its name finds
  it by that name, so the rename form names each, read when the form
  opens and again at save: a list that changed meanwhile is shown in the
  form again, and nothing is renamed until the person saves over the
  list they saw. A list that cannot be read is no empty list: the form
  says it cannot tell who reads the entry, and nothing is renamed until a
  read succeeds. Each
  row names under `Used by` everything that uses it, a line each: the
  reagent of each standing allow that names it (`vault.list`'s `used_by`),
  with the caller it was given for when it is not every caller, named as a
  question's card names it
  (`PrismWeb.SystemLayer.Question.caller_words/2`), another person's key
  by the end of its id; then each program and connection that reads it by
  its name (a `vault:` header or environment value), as the Programs page
  names its kind. It says `Nothing uses it yet.` only when both were read
  and neither names one; answers that cannot be read are said once above
  the rows, and programs and connections on the row.

  Share, on an entry the store would share (`Arca.Shares.eligible/1`'s
  rule: active, attach-only, of a kind in
  `Prima.CredentialKinds.shareable/0`, with a destination naming its
  methods and paths, which the create form asks for as what sharing
  needs), opens the system layer's sharing sheet
  (`PrismWeb.SystemLayer.Share`) for it, offering everyone and the
  shared threads the person sits in (`Sanctum.Shares.chats/1`, each by
  the name a share's card gives it), which makes the
  share through `share.create` under its fresh confirmation. "Shared by
  you" lists the person's shares (`share.list`), each in one line: the
  entry, its audience, today's use and its caps, or that it is revoked;
  an active one changes its audience (`share.set_audience`, naming the
  audience the row showed as `expected`; a widening asks a fresh
  confirmation through the page's layer), its caps (`share.set_caps`) and
  is revoked (`share.revoke`, naming the audience its dialog showed as
  `expected`; one moved since is refused and the dialog asks again,
  naming the share as it now reads). "Shared with you" lists what
  `share.offered` answers and nothing more: each share's provider, kind
  and destination, "Shared by" its owner's name, and the person's own use
  today. Both sections read again on every `Cyfr.Bus.shares/0`
  announcement, which names a share and a kind and nothing else, and on
  every change to a shared thread they sit in (`Cyfr.Bus.SharedThreadChanged`),
  since leaving a thread ends what it was offered and writes nothing to a
  share.
  A read that failed says so, and is never drawn as nothing shared. A
  key is shared, and a share granted, from the person's own athanor
  alone, so Share and both sections are drawn on its Vault page and on
  no other.

  Entering material — an entry, its rotation, an OAuth grant, an OAuth
  app's client credentials — is a sensitive change: the page asks for a
  fresh confirmation through its system layer
  (`PrismWeb.SystemLayer.call/5`), which shows the request as this page's
  own. A typed value is never held here while it waits: the forms keep
  what was typed in the browser, which submits the same form again once
  the record is confirmed, and the page makes the change then. No event
  carries one either: a submit carries a token for it, which the page
  opens as it hands the value over (`CyfrWeb.TypedSecrets`). A grant,
  which carries no typed secret, the page starts again itself.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.JS
  alias PrismWeb.SystemLayer
  alias PrismWeb.SystemLayer.Share
  require Logger

  # Said in the rename form, and when a save is refused, while who reads
  # the entry cannot be read.
  @readers_unread "Who reads this entry by its name could not be read, so nothing is " <>
                    "renamed until it can be. Try again shortly."

  # Said on the page, and when a share or a change of audience is asked,
  # while the chats a share may be offered to cannot be read.
  @chats_unread "The chats could not be read, so who a share is offered to cannot be " <>
                  "chosen or changed until they can. Try again shortly."

  @share_kinds Prima.ShareKinds.all()

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe once, at mount — handle_params re-fires on every patch,
    # and PubSub's :duplicate registry would deliver every message twice.
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_changed(actor))
      Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.shares())

      if is_binary(actor.user_id),
        do: Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.shared_threads(actor.user_id))
    end

    socket =
      socket
      |> assign(:page_title, "Vault")
      |> assign(:active_nav, "vault")
      |> assign(:entries, [])
      |> assign(:entries_error, nil)
      |> assign(:defaults, %{})
      |> assign(:shares, [])
      |> assign(:shares_error, nil)
      |> assign(:shared_with_you, [])
      |> assign(:shared_with_you_error, nil)
      |> assign(:threads, [])
      |> assign(:own, own_vault?(socket.assigns[:context]))
      |> assign(:used_by, %{})
      |> assign(:caller_names, %{})
      |> assign(:clients, [])
      |> assign(:clients_error, nil)
      |> assign(:redirect_uri, nil)
      |> assign(:presets, [])
      |> assign(:client_needed, nil)
      |> assign(:client_provider, nil)
      |> assign(:rebinding, nil)
      |> assign(:renaming, nil)
      |> assign(:show_add, nil)
      |> assign(:managing, nil)
      |> assign(:made, nil)
      |> assign(:answer, nil)
      |> assign(:unfolded, %{})
      |> assign(:shares_before_sheet, MapSet.new())
      |> assign(:pending_grant, nil)
      |> assign(:grant_at, nil)
      |> assign(:rotating, nil)
      |> assign(:need_hint, nil)
      |> assign(:from_aqua, false)
      |> assign(:loading, true)

    # What the last press was answered with, in its place, and the mark of
    # what it made or changed, stand until the next press.
    {:ok, attach_hook(socket, :answered, :handle_event, &next_press/3)}
  end

  # A field changed is no press. It ends the refusal its own form stands
  # under when that refusal is about the field, or about no one field;
  # another field's, and another form's, stand.
  defp next_press("edited", params, socket) do
    changed = List.last(params["_target"] || [])

    case {socket.assigns.answer, edited_at(params)} do
      {%{at: at, refusal: _} = answer, at} when not is_nil(at) ->
        if Map.get(answer, :field) in [nil, changed],
          do: {:halt, assign(socket, :answer, nil)},
          else: {:halt, socket}

      _another_forms_or_none ->
        {:halt, socket}
    end
  end

  defp next_press(_event, _params, socket),
    do: {:cont, socket |> clear_flash() |> assign(answer: nil, made: nil)}

  # Where a form's answer stands, read from what the form sends.
  defp edited_at(%{"entry_id" => id}) when is_binary(id), do: id
  defp edited_at(%{"share_id" => id}) when is_binary(id), do: {:share, id}
  defp edited_at(%{"form" => "create"}), do: :create
  defp edited_at(%{"form" => "oauth"}), do: :oauth
  defp edited_at(%{"form" => "clients"}), do: :clients
  defp edited_at(_unnamed), do: nil

  @impl true
  def handle_params(params, _uri, socket) do
    # Paint the frame first; the three fetches land in :load.
    if connected?(socket), do: send(self(), :load)

    case params do
      %{"need" => reference} when is_binary(reference) ->
        {:noreply,
         assign(socket,
           show_add: "fields",
           need_hint: need_hint(socket.assigns[:context], reference),
           from_aqua: true
         )}

      _none ->
        {:noreply, socket}
    end
  end

  # The key a reagent declares it needs
  # (`Prima.Manifest.Needs.required_credential/1`), shown beside the create form's empty
  # fields: the reagent by its name and version, its reference under
  # Details, its reason, fields and hosts. A hint is no value
  # and no permission: nothing of it is filled in or stored, and the
  # vault learns no kind of API from it. A reference that does not
  # resolve, or names no reagent, hints nothing. A reference with no
  # version resolves to the newest version installed, as a run by that
  # name resolves it (`Compendium.inspect_entry/2`).
  defp need_hint(ctx, reference) do
    with {:ok, %{kind: "r"}} <- Prima.EntryRef.parse(reference),
         {:ok, %{"manifest" => stored, "entry_ref" => canonical}} <-
           Compendium.inspect_entry(ctx, reference),
         {:ok, %{name: name, version: version}} <- Prima.EntryRef.parse(canonical),
         {:ok, manifest} <- Prima.Manifest.decode_strict(stored),
         %{} = need <-
           manifest
           |> Prima.Manifest.Needs.from_manifest()
           |> Prima.Manifest.Needs.required_credential() do
      %{
        reference: canonical,
        name: name,
        version: version,
        reason: need.reason,
        fields: need.fields,
        hosts: need.hosts
      }
    else
      _unresolved -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Events — create
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("show_add", %{"mode" => mode} = params, socket) do
    shown = if socket.assigns.show_add == mode, do: nil, else: mode

    # The form that stood there goes, and what it asked for with it.
    socket =
      socket |> SystemLayer.form_closed(create_form()) |> SystemLayer.form_closed(client_form())

    {:noreply,
     assign(socket,
       show_add: shown,
       unfolded: %{},
       client_provider: if(shown == "client", do: params["provider"]),
       client_needed: if(shown == "client", do: socket.assigns.client_needed)
     )}
  end

  # The operator's OAuth app for a provider — the client id/secret an
  # entry's OAuth grant is obtained with. Stored per athanor; listed by
  # provider name only, never the secret.
  def handle_event(
        "set_client",
        %{"provider" => provider, "client_id" => client_id} = params,
        socket
      ) do
    named = %{"provider" => String.trim(provider), "client_id" => String.trim(client_id)}

    opened =
      TypedSecrets.open(socket, params, fn typed ->
        args = Map.merge(named, client_secret(params, typed))
        SystemLayer.call(socket, :set_client, "oauth.set_client", args, form: client_form())
      end)

    case opened do
      {:ok, _, socket} ->
        # A grant that was refused for want of this client is offered again:
        # a new entry's form opens again, a re-authorization is asked again.
        stored = named["provider"]

        waited =
          case socket.assigns.client_needed do
            %{provider: ^stored, new: new?} -> new?
            _other -> nil
          end

        {:noreply,
         socket
         |> fetch_clients()
         |> assign(
           show_add: if(waited, do: "oauth"),
           client_needed: nil,
           client_provider: nil
         )
         |> said(:clients, client_stored(stored, waited))}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, {:not_arrived, field}} ->
        {:noreply, unreadable(socket, :set_client, :clients, TypedSecrets.not_arrived(), field)}

      {:error, reason, socket} ->
        {:noreply,
         refused(socket, :clients, "Could not store: #{fmt(reason)}", field_of(reason, :clients))}
    end
  end

  # The press carries the client the row showed, by its id: a client set
  # again since is another, and the owner removes nothing then.
  # The removal's yes or no, in the operation's sentence; one the owner
  # refuses to describe asks nothing.
  def handle_event("ask_delete_client", %{"provider" => provider, "id" => id}, socket) do
    operation = "oauth.delete_client"
    %{sentence: sentence} = Sanctum.Catalog.words(operation)
    args = %{"provider" => provider, "id" => id}

    case Sanctum.Catalog.describe(socket.assigns.context, operation, args) do
      {:ok, _described} ->
        {:noreply,
         SystemLayer.ask(socket, %{
           title: "Remove the #{provider} sign-in app?",
           sentence: sentence,
           label: "Remove",
           event: "delete_client",
           params: args
         })}

      {:error, reason} ->
        {:noreply, socket |> fetch_clients() |> refused(:clients, fmt(reason))}
    end
  end

  def handle_event("delete_client", %{"provider" => provider, "id" => id} = args, socket) do
    case call_tool(socket, "oauth.delete_client", %{"provider" => provider, "id" => id}) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> fetch_clients()
         # The app's row is gone: there is nowhere on the page to say it.
         |> put_flash(:info, done(socket, "oauth.delete_client", args, answer))}

      {:error, reason} ->
        {:noreply, socket |> fetch_clients() |> refused(:clients, fmt(reason))}
    end
  end

  # A row's Manage, which opens the row on its acts and closes it again.
  def handle_event("manage", %{"id" => id}, socket) do
    {:noreply, assign(socket, :managing, if(socket.assigns.managing == id, do: nil, else: id))}
  end

  # A key is what the form names. Three fields make one: its name, its
  # value and where it may be sent, built by `PrismWeb.VaultKey`; what the
  # form's Advanced holds is laid over that. Several fields typed there,
  # one FIELD=value per line, are the key's fields in place of the one
  # value, of the kind chosen.
  def handle_event("create", %{"name" => name} = params, socket) do
    with {:ok, kind} <- form_kind(params["kind"]),
         {:noreply, _socket} = made <-
           TypedSecrets.open(socket, params, &create(socket, kind, name, params, &1)) do
      made
    else
      :not_a_kind ->
        {:noreply,
         unreadable(
           socket,
           :create,
           :create,
           "Choose whether it holds an API key or a bundle of fields",
           "kind"
         )}

      :no_key ->
        {:noreply, unreadable(socket, :create, :create, "Paste the key", "value")}

      :both ->
        {:noreply,
         unreadable(
           socket,
           :create,
           :create,
           "Paste the key above, or type its fields here, not both",
           "fields"
         )}

      {:error, {:not_arrived, field}} ->
        {:noreply, unreadable(socket, :create, :create, TypedSecrets.not_arrived(), field)}

      {:error, number} ->
        {:noreply,
         unreadable(
           socket,
           :create,
           :create,
           bad_line(number, fields_placeholder(socket.assigns.need_hint)),
           "fields"
         )}
    end
  end

  def handle_event("authorize_new", params, socket) do
    args =
      %{
        "name" => params["name"],
        "provider_hint" => params["provider"],
        "oauth_scopes" => split_lines(params["scopes"] || ""),
        "destination" => SystemLayer.destination_params(params),
        "disclose" => SystemLayer.disclose_param(params)
      }
      |> maybe_endpoints(params)

    start_grant(socket, args, :new)
  end

  def handle_event("reauthorize", %{"id" => id}, socket) do
    start_grant(socket, %{"id" => id}, id)
  end

  def handle_event("dismiss_grant", _params, socket) do
    {:noreply, assign(socket, :pending_grant, nil)}
  end

  # Where an entry's material may go and whether reagents may read it,
  # moved by `vault.rebind`. It carries no typed secret, so a rebind that
  # asks a fresh confirmation is started again here once it is given.
  def handle_event("show_rebind", %{"id" => id}, socket) do
    {:noreply, assign(socket, :rebinding, if(socket.assigns.rebinding == id, do: nil, else: id))}
  end

  def handle_event("rebind", %{"entry_id" => id} = params, socket) do
    args = %{
      "id" => id,
      "destination" => rebind_destination(params),
      "disclose" => SystemLayer.disclose_param(params)
    }

    rebind(socket, args)
  end

  # ---------------------------------------------------------------------------
  # Events — per-entry
  # ---------------------------------------------------------------------------

  def handle_event("show_rotate", %{"id" => id}, socket) do
    rotating = socket.assigns.rotating
    socket = if rotating, do: SystemLayer.form_closed(socket, rotate_form(rotating)), else: socket
    {:noreply, assign(socket, :rotating, if(rotating == id, do: nil, else: id))}
  end

  # A key of one field is replaced by its new value alone, stored under
  # the field the vault holds for it; one of several by every field, as
  # FIELD=value lines.
  def handle_event("rotate", %{"entry_id" => id} = params, socket) do
    rev = params["payload_rev"]

    case TypedSecrets.open(socket, params, &rotate_typed(socket, id, &1, rev)) do
      {:noreply, socket} ->
        {:noreply, socket}

      {:error, {:not_arrived, field}} ->
        {:noreply, unreadable(socket, {:rotate, id}, id, TypedSecrets.not_arrived(), field)}
    end
  end

  # The readers named in the form are read as it opens, so a program or
  # connection made since the page loaded is named.
  def handle_event("show_rename", %{"id" => id}, socket) do
    case socket.assigns.renaming do
      %{id: ^id} ->
        {:noreply, assign(socket, :renaming, nil)}

      _other ->
        socket = fetch_used_by(socket)
        {:noreply, assign(socket, :renaming, %{id: id, readers: readers_of(socket, id)})}
    end
  end

  # Saved only over the readers the form showed: when they changed since,
  # the form shows the new list and nothing is renamed.
  def handle_event("rename", %{"entry_id" => id, "name" => name}, socket) do
    socket = fetch_used_by(socket)
    readers = readers_of(socket, id)

    case socket.assigns.renaming do
      _any when readers == :unread ->
        {:noreply,
         socket
         |> assign(:renaming, %{id: id, readers: :unread})
         |> refused(
           id,
           "Not renamed: who reads this entry by its name could not be read. Try again shortly."
         )}

      %{id: ^id, readers: ^readers} ->
        rename(socket, id, name)

      _changed_or_unopened ->
        {:noreply,
         socket
         |> assign(:renaming, %{id: id, readers: readers})
         |> refused(
           id,
           "Not renamed: who reads this entry changed. Check the list and save again."
         )}
    end
  end

  # The default a grant suggests for the entry's provider. It binds nothing.
  def handle_event("set_default", %{"id" => id, "provider" => provider}, socket) do
    case call_tool(socket, "vault.set_default", %{"provider_hint" => provider, "entry_id" => id}) do
      {:ok, _} ->
        {:noreply, socket |> fetch_entries() |> changed(id)}

      {:error, reason} ->
        {:noreply, refused(socket, id, "Not made the default: #{fmt(reason)}")}
    end
  end

  # Revoke and delete are asked with what the vault reads they take now
  # (`Sanctum.Vault.impact/3`, through the operation's describe), in the
  # operation's own words, and say what the vault answers they took.
  def handle_event("ask_revoke", %{"id" => id}, socket),
    do: {:noreply, ask_effect(socket, "vault.revoke", id, "revoke")}

  def handle_event("ask_delete", %{"id" => id}, socket),
    do: {:noreply, ask_effect(socket, "vault.delete", id, "delete")}

  def handle_event(act, %{"id" => id}, socket) when act in ["revoke", "delete"] do
    args = %{"id" => id}
    operation = Prima.OperationName.name("vault", act)

    case call_tool(socket, operation, args) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> fetch_entries()
         |> fetch_shares()
         |> took(id, done(socket, operation, args, answer))}

      {:error, reason} ->
        {:noreply, socket |> fetch_entries() |> refused(id, fmt(reason))}
    end
  end

  # ---------------------------------------------------------------------------
  # Events — sharing
  # ---------------------------------------------------------------------------

  # The sheet is the system layer's: it reads the threads as they are now,
  # and makes the share under its own confirmation.
  def handle_event("share", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.entries, &(&1.id == id)) do
      %{} = entry ->
        if socket.assigns.own and Share.shareable?(entry) do
          {:noreply, share_sheet(fetch_threads(socket), entry)}
        else
          {:noreply, socket}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("ask_share_revoke", %{"id" => id}, socket),
    do: {:noreply, ask_share_revoke(socket, id)}

  # The revoke carries the audience its dialog named as `expected`: a share
  # moved since is the operation's refusal, and nothing is revoked.
  def handle_event("share_revoke", %{"id" => id} = params, socket) do
    args = %{"share_id" => id, "expected" => shown_audience(params)}
    share_call(socket, {:share_revoke, id}, "share.revoke", args)
  end

  # The audience chosen, sent beside the one the row showed as `expected`:
  # a share whose audience moved since is the operation's conflict, and
  # nothing is saved. The row's own audience chosen again sends nothing.
  def handle_event("share_audience", %{"share_id" => id, "audience" => chosen} = params, socket) do
    expected =
      shown_audience(%{
        "audience" => params["expected_audience"],
        "thread_id" => params["expected_thread_id"]
      })

    cond do
      # The row's own audience, a chat its owner left among them, is the
      # owner's to answer unchanged.
      chosen == Share.audience_value(expected) ->
        args = Map.merge(expected, %{"share_id" => id, "expected" => expected})
        share_call(socket, {:share_audience, id}, "share.set_audience", args)

      socket.assigns.threads == :unread ->
        {:noreply, refused(socket, {:share, id}, @chats_unread)}

      true ->
        case Share.audience(chosen, socket.assigns.threads) do
          {:ok, audience} ->
            args = Map.merge(audience, %{"share_id" => id, "expected" => expected})
            share_call(socket, {:share_audience, id}, "share.set_audience", args)

          {:error, sentence} ->
            {:noreply, refused(socket, {:share, id}, sentence)}
        end
    end
  end

  # Both caps are written, each empty for no limit; an event that carries
  # one is refused here as the owner refuses it, and nothing is sent.
  def handle_event("share_caps", %{"share_id" => id} = params, socket)
      when is_map_key(params, "person_daily") and is_map_key(params, "total_daily") do
    case Share.caps(params) do
      {:ok, caps} ->
        share_call(socket, {:share_caps, id}, "share.set_caps", Map.put(caps, "share_id", id))

      {:error, sentence} ->
        {:noreply, refused(socket, {:share, id}, sentence)}
    end
  end

  def handle_event("share_caps", %{"share_id" => id}, socket),
    do:
      {:noreply,
       refused(socket, {:share, id}, "Name both daily caps: a number, or empty for no limit.")}

  # ---------------------------------------------------------------------------
  # PubSub — the callback landing an OAuth grant refreshes the list
  # ---------------------------------------------------------------------------

  # A change this page asked for was confirmed: a grant is started again
  # here, once; a typed form is submitted again by the browser.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:authorize, at}, _tool, args, socket),
    do: start_grant(socket, args, at)

  def system_layer_repeat({:rebind, _id}, _tool, args, socket), do: rebind(socket, args)

  def system_layer_repeat({kind, _id} = tag, tool, args, socket)
      when kind in [:share_revoke, :share_audience, :share_caps],
      do: share_call(socket, tag, tool, args)

  # The sharing sheet made its share: the person's shares are read again.
  # Any other outcome leaves the page as it was; the sheet says a refusal.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report("share-" <> _entry_id, :confirmed, socket) do
    # The shares the page held as the sheet opened: a share's own
    # announcement may have brought the new one in before this report.
    before = socket.assigns.shares_before_sheet
    socket = fetch_shares(socket)

    # The share made is marked where it stands among the person's shares.
    case Enum.reject(socket.assigns.shares, &MapSet.member?(before, &1.id)) do
      [%{id: id} | _] -> {:noreply, assign(socket, :made, id)}
      [] -> {:noreply, put_flash(socket, :info, "Shared.")}
    end
  end

  def system_layer_report("share-" <> _entry_id, _outcome, socket), do: {:noreply, socket}

  # A question's card answered on any of the person's screens may have let
  # a reagent use an entry: what uses each is read again. The row's forms
  # keep what is typed in them (`typed/1`).
  def system_layer_report("question-" <> _ref, _outcome, socket),
    do: {:noreply, fetch_entries(socket)}

  def system_layer_report(_prompt_id, _outcome, _socket), do: :pass

  @impl true
  def handle_info(:load, socket) do
    {:noreply,
     socket
     |> fetch_entries()
     |> fetch_threads()
     |> fetch_shares()
     |> fetch_shared_with_you()
     |> fetch_used_by()
     |> fetch_clients()
     |> assign(:loading, false)}
  end

  def handle_info(%Cyfr.Bus.VaultEntryChanged{}, socket) do
    {:noreply, socket |> fetch_entries() |> assign(:pending_grant, nil)}
  end

  # A share changed somewhere on this CYFR: the announcement names it and
  # nothing else, so what this person shares and is offered is read again
  # under their own context.
  def handle_info(%Cyfr.Bus.ShareChanged{kind: kind}, socket) when kind in @share_kinds do
    {:noreply, socket |> fetch_shares() |> fetch_shared_with_you()}
  end

  # A thread the person sits in changed: one joined or left offers more or
  # less, with nothing written to any share.
  def handle_info(%Cyfr.Bus.SharedThreadChanged{kind: :changed}, socket) do
    {:noreply, socket |> fetch_threads() |> fetch_shared_with_you()}
  end

  def handle_info(%Cyfr.Bus.SharedThreadChanged{}, socket), do: {:noreply, socket}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # `at` is where the grant was asked, `:new` for the OAuth form or the
  # entry's id, where its answer stands.
  defp start_grant(socket, args, at) do
    case SystemLayer.call(socket, {:authorize, at}, "vault.authorize", args) do
      {:ok, result, socket} ->
        url = result[:url]

        {:noreply,
         socket
         |> grant_form_closed()
         |> assign(pending_grant: url, grant_at: at, client_needed: nil)}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, {:oauth_client_required, provider}, socket} ->
        {:noreply,
         assign(socket,
           client_needed: %{provider: provider, new: at == :new},
           grant_at: at,
           pending_grant: nil
         )}

      {:error, reason, socket} ->
        {:noreply,
         refused(
           socket,
           if(at == :new, do: :oauth, else: at),
           "Authorization failed: #{fmt(reason)}",
           if(at == :new, do: field_of(reason, :oauth))
         )}
    end
  end

  # The sign-in's form goes once its grant stands; another form above the
  # list is the person's, with what it asked for.
  defp grant_form_closed(%{assigns: %{show_add: "oauth"}} = socket),
    do: assign(socket, :show_add, nil)

  defp grant_form_closed(socket), do: socket

  # A new key, of what the form names and what was typed into it.
  defp create(socket, kind, name, params, typed) do
    with {:ok, args} <- create_args(kind, name, params, typed, socket.assigns.need_hint) do
      case SystemLayer.call(socket, :create, "vault.create", args, form: create_form()) do
        {:ok, answer, socket} ->
          {:noreply,
           socket
           |> fetch_entries()
           |> assign(show_add: nil, unfolded: %{})
           |> made(answer)}

        {:asked, socket} ->
          {:noreply, socket}

        {:error, reason, socket} ->
          {:noreply,
           refused(socket, :create, "Not added: #{fmt(reason)}", field_of(reason, :create))}
      end
    end
  end

  defp rotate_typed(socket, id, %{"value" => value}, rev) do
    held = for %{id: ^id, field_names: [name]} <- socket.assigns.entries, do: name

    case {held, String.trim(value)} do
      {[_field], ""} ->
        {:noreply, unreadable(socket, {:rotate, id}, id, "Paste the new key", "value")}

      {[field], new} ->
        rotate(socket, id, {:ok, %{field => new}}, rev)

      {_none_or_several, _value} ->
        {:noreply,
         unreadable(socket, {:rotate, id}, id, "Rotate failed: this key holds several fields")}
    end
  end

  defp rotate_typed(socket, id, typed, rev),
    do: rotate(socket, id, parse_fields(typed["fields"] || ""), rev)

  # A key's value replaced, with the fields read from its form.
  defp rotate(socket, id, read, rev) do
    with {:ok, fields} <- read,
         {rev_int, ""} <- Integer.parse(rev || "") do
      args = %{
        "id" => id,
        "fields" => fields,
        "expected_payload_rev" => rev_int
      }

      case SystemLayer.call(socket, {:rotate, id}, "vault.rotate", args, form: rotate_form(id)) do
        {:ok, _, socket} ->
          # What a brain listed under the old value says nothing of the
          # new one: the next page that shows the catalogue asks again.
          with %{instance: instance, athanor_id: athanor_id} when is_binary(athanor_id) <-
                 socket.assigns[:context],
               do: PrismWeb.ModelCatalog.forget(instance, athanor_id)

          {:noreply,
           socket
           |> fetch_entries()
           |> assign(:rotating, nil)
           |> changed(id)}

        {:asked, socket} ->
          {:noreply, socket}

        {:error, reason, socket} ->
          {:noreply, refused(socket, id, "Rotate failed: #{fmt(reason)}")}
      end
    else
      {:error, number} ->
        held =
          for %{id: ^id, field_names: [_ | _] = names} <- socket.assigns.entries, do: names

        example = fields_placeholder(%{fields: List.flatten(held)})
        {:noreply, unreadable(socket, {:rotate, id}, id, bad_line(number, example), "fields")}

      _ ->
        {:noreply, unreadable(socket, {:rotate, id}, id, "Rotate failed: bad payload revision")}
    end
  end

  defp rebind(socket, %{"id" => id} = args) do
    case SystemLayer.call(socket, {:rebind, id}, "vault.rebind", args) do
      {:ok, _result, socket} ->
        {:noreply,
         socket
         |> fetch_entries()
         |> assign(:rebinding, nil)
         |> changed(id)}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, refused(socket, id, "Not changed: #{fmt(reason)}", field_of(reason, :rebind))}
    end
  end

  # A rebind names the destination's methods and paths: a field the person
  # left empty on the form is any, sent as null; one the form did not
  # send is left out, for the vault to refuse.
  defp rebind_destination(params) do
    for {field, key} <- [{"destination_methods", "methods"}, {"destination_paths", "paths"}],
        is_map_key(params, field),
        reduce: SystemLayer.destination_params(params) do
      destination -> Map.put_new(destination, key, nil)
    end
  end

  defp client_stored(provider, true),
    do: "Client credentials stored for #{provider}. Start authorization again."

  defp client_stored(provider, false),
    do: "Client credentials stored for #{provider}. Re-authorize the entry again."

  defp client_stored(provider, nil), do: "Client credentials stored for #{provider}."

  # What a person typed is kept by the browser, control by control
  # (`typed/1`), so a form can be submitted again once its confirmation is
  # given while the page draws a refusal under the field it is about.
  # The arguments `vault.create` is asked with. With no line under
  # "Several fields" the key is one value (`PrismWeb.VaultKey.create_args/1`),
  # stored under the field typed, else the first field the need that opened
  # the form reads, else the vault's own; the destination and disclosure
  # the form submitted are laid over it, which changes nothing while
  # Advanced is untouched. With lines there, they are the fields, each
  # line without the spaces around it and its value otherwise as typed
  # (`split_lines/1`), under the name as the builder names every
  # credential.
  defp create_args(kind, name, params, typed, need) do
    advanced = %{
      "destination" => SystemLayer.destination_params(params),
      "disclose" => SystemLayer.disclose_param(params)
    }

    hint = String.trim(params["provider_hint"] || "")
    # The builder takes the value as pasted and trims it; here only whether
    # one was pasted is read.
    value = typed["value"] || ""

    case {String.trim(typed["fields"] || ""), String.trim(value)} do
      {"", ""} ->
        :no_key

      {"", _pasted} ->
        field =
          case String.trim(params["field"] || "") do
            "" -> key_field(need)
            named -> named
          end

        {:ok,
         %{
           name: name,
           value: value,
           hosts: params["destination_hosts"] || "",
           field: field,
           provider_hint: hint
         }
         |> PrismWeb.VaultKey.create_args()
         |> Map.merge(advanced)
         |> Map.put("kind", kind)}

      {_lines, ""} ->
        with {:ok, fields} <- parse_fields(typed["fields"]) do
          {:ok,
           %{"name" => PrismWeb.VaultKey.name(name), "kind" => kind, "fields" => fields}
           |> Map.merge(advanced)
           |> Prima.MapUtil.put_present("provider_hint", hint)}
        end

      {_lines, _value} ->
        :both
    end
  end

  # The key just added is marked where it stands; one the answer does not
  # name is said instead.
  defp made(socket, answer) do
    case answer do
      %{entry: %{id: id}} when is_binary(id) -> assign(socket, :made, id)
      %{"entry" => %{"id" => id}} when is_binary(id) -> assign(socket, :made, id)
      _unnamed -> put_flash(socket, :info, "Key added.")
    end
  end

  defp rotate_form(entry_id), do: "vault-rotate-form-" <> entry_id
  defp create_form, do: "vault-create-form"

  # The empty Hosts box's grey words, which ask for a host and so are never
  # read as one already in it.
  defp hosts_placeholder(hosts) when hosts in [nil, []], do: "Type a host"
  defp hosts_placeholder(hosts), do: "Type " <> Enum.join(hosts, " ")

  defp fields_placeholder(%{fields: [field | _]}), do: field <> "=…"
  defp fields_placeholder(_no_hint), do: "API key=…"

  # A form this page sends again once its change is confirmed, arriving
  # with values that no longer read, dispatches nothing: the proof held for
  # it is let go (`SystemLayer.release/3`), its record cancelled, rather
  # than kept for a later submit to spend. The form's error is shown at
  # `at`, under `field` when it is about one, and a cancel that fails,
  # which still drops the secret, is said in the same message: the record
  # ends at its expiry.
  defp unreadable(socket, tag, at, message, field \\ nil) do
    case SystemLayer.release(socket, tag, :form_unreadable) do
      {:cancel_failed, socket} ->
        refused(
          socket,
          at,
          String.trim_trailing(message, ".") <>
            ". The approval could not be withdrawn; it ends when it expires.",
          field
        )

      {_released_or_none, socket} ->
        refused(socket, at, message, field)
    end
  end

  # A press is answered where it was made: `at` is a key's id, `{:share,
  # id}` for a share's row, `:clients` for the providers' apps, `:oauth`
  # for the sign-in form and `:create` for a new key's. A refusal is drawn
  # there: under the form's field it is about (`field`, the name the form
  # sends it by), whose fold is opened, or as the form's own when it is
  # about no one field. A key changed is marked in its row; what an act
  # took is said in the row while the row stands, and by a notice once it
  # is gone, there being nowhere to say it.
  defp refused(socket, at, words, field \\ nil)

  defp refused(socket, at, words, field) when is_binary(at) do
    # A key the page does not list has no row to answer in.
    if Enum.any?(socket.assigns.entries, &(&1.id == at)),
      do: assign(socket, :answer, %{at: at, refusal: under(field, words), field: field}),
      else: put_flash(socket, :error, words)
  end

  defp refused(socket, at, words, field) do
    socket
    |> assign(:answer, %{at: at, refusal: under(field, words), field: field})
    |> unfold(fold_of(at, field))
  end

  # A refusal as it stands under the field it is about, which its place
  # names: the admission's `Field '<argument>'` there is "this".
  defp under(nil, words), do: words
  defp under(_field, words), do: String.replace(words, ~r/Field '[^']+'/, "this", global: false)

  # Each refusal that lands in a fold is counted for it, so each draws the
  # fold anew (`fold_id/2`).
  defp unfold(socket, nil), do: socket

  defp unfold(socket, fold),
    do: update(socket, :unfolded, &Map.update(&1, fold, 1, fn n -> n + 1 end))

  # The fold a form keeps a field in, which a refusal under that field
  # opens: it stays as it is until the form closes or the next refusal
  # lands in it, so it does not shut on the person mending the field.
  @advanced ~w(destination_scheme destination_port destination_methods destination_paths)
  defp fold_of(:create, field) when field in ~w(provider_hint field kind fields),
    do: "vault-create-advanced"

  defp fold_of(:create, field) when field in @advanced, do: "vault-create-advanced"
  defp fold_of(:oauth, field) when field in @advanced, do: "vault-oauth-advanced"

  defp fold_of(:oauth, field) when field in ~w(authorize_url token_url),
    do: "vault-oauth-endpoints"

  defp fold_of(_at, _field), do: nil

  # A fold a refusal opened is another element than the one before it,
  # drawn open: `details_fold/1` leaves a fold as the person set it, so
  # one they closed is opened again only by being drawn as a new one, under
  # an id that counts the refusals that landed in it.
  defp fold_id(id, unfolded) do
    case unfolded do
      %{^id => refusals} -> "#{id}-open-#{refusals}"
      _closed -> id
    end
  end

  # The field of `form` a refusal is about, by the argument its owner
  # names in it: the admission's `Field '<argument>'`, the destination
  # part the vault's sentence names, or the word its refusal leads with.
  # One that cannot be shown whole where it is confirmed names the detail
  # that makes it so. A refusal that names none, or one the form does not ask, is
  # the form's own.
  defp field_of(%Prima.Refusal{reason: {unshown, part}}, form)
       when unshown in [:too_long, :not_shown] and is_binary(part) do
    argument =
      case part do
        "provider" -> "provider_hint"
        "scopes" -> "oauth_scopes"
        "refresh_address" -> "oauth_endpoints.token_url"
        "sign_in_address" -> "oauth_endpoints.authorize_url"
        part -> "destination." <> part
      end

    Map.get(form_fields(form), argument)
  end

  # An address that does not read or carries a secret is refused by its key.
  defp field_of(%Prima.Refusal{reason: {unfit, key}}, form)
       when unfit in [:secret_in_endpoint, :unread_endpoint],
       do: Map.get(form_fields(form), "oauth_endpoints." <> key)

  defp field_of(reason, form) do
    words = error_message(reason)

    argument =
      case Regex.run(~r/\AField '([a-z_]+(?:\.[a-z_]+)?)/, words) do
        [_all, named] -> named
        nil -> argument_said(words)
      end

    Map.get(form_fields(form), argument)
  end

  defp argument_said("invalid_destination: " <> said) do
    Enum.find_value(~w(host scheme port method path), fn part ->
      if String.contains?(said, part),
        do: "destination." <> part <> if(part in ~w(scheme port), do: "", else: "s")
    end)
  end

  defp argument_said("name_taken" <> _said), do: "name"
  defp argument_said("name_required" <> _said), do: "name"
  defp argument_said("A name is " <> _rule), do: "name"
  defp argument_said("provider_required" <> _said), do: "provider_hint"
  defp argument_said("endpoints_required" <> _said), do: "oauth_endpoints"
  defp argument_said(_unnamed), do: nil

  @destination_fields %{
    "destination.hosts" => "destination_hosts",
    "destination.scheme" => "destination_scheme",
    "destination.port" => "destination_port",
    "destination.methods" => "destination_methods",
    "destination.paths" => "destination_paths"
  }

  defp form_fields(:create),
    do:
      Map.merge(@destination_fields, %{
        "name" => "name",
        "provider_hint" => "provider_hint",
        "kind" => "kind"
      })

  defp form_fields(:oauth),
    do:
      Map.merge(@destination_fields, %{
        "name" => "name",
        "provider_hint" => "provider",
        "oauth_scopes" => "scopes",
        "oauth_endpoints" => "authorize_url",
        "oauth_endpoints.authorize_url" => "authorize_url",
        "oauth_endpoints.token_url" => "token_url"
      })

  defp form_fields(:rebind), do: @destination_fields
  defp form_fields(:rename), do: %{"name" => "name"}

  defp form_fields(:clients),
    do: %{
      "provider" => "provider",
      "client_id" => "client_id",
      "client_secret" => "client_secret"
    }

  # The refusal standing under `field` of the form answered at `at`.
  defp refusal_of(%{at: at, refusal: words, field: field}, at, field) when is_binary(field),
    do: words

  defp refusal_of(_answer, _at, _field), do: nil
  defp said(socket, at, words), do: assign(socket, :answer, %{at: at, said: words})
  defp changed(socket, id), do: assign(socket, :made, id)

  defp took(socket, id, words) do
    if Enum.any?(socket.assigns.entries, &(&1.id == id)),
      do: socket |> said(id, words) |> changed(id),
      else: put_flash(socket, :info, words)
  end

  # A line that does not read is named by its number, never its content: a
  # value pasted without its name would otherwise be shown back. The
  # example is the field the form asks for, as its box shows it.
  defp bad_line(number, example) do
    "Line #{number} needs a name and a value: type the name, an equals sign, " <>
      "then the value (#{example})"
  end

  defp client_form, do: "vault-client-form"

  # The athanor's entries and its default per provider, read together.
  defp fetch_entries(socket), do: socket |> read_entries() |> rotating_listed()

  # A key's new-value form is drawn in its row: one whose row the list no
  # longer holds, or that was revoked, closes, and what it asked for with it.
  defp rotating_listed(%{assigns: %{rotating: nil}} = socket), do: socket

  defp rotating_listed(%{assigns: %{rotating: id, entries: entries}} = socket) do
    if Enum.any?(entries, &(&1.id == id and &1.status != "revoked")),
      do: socket,
      else: socket |> SystemLayer.form_closed(rotate_form(id)) |> assign(:rotating, nil)
  end

  defp read_entries(socket) do
    case call_tool(socket, "vault.list", %{}) do
      {:ok, %{entries: list} = listing} when is_list(list) ->
        socket
        |> assign(:entries, Enum.map(list, &normalize_entry/1))
        |> assign(:caller_names, caller_names(socket, list))
        |> assign(:defaults, Map.get(listing, :defaults) || %{})
        |> assign(:entries_error, nil)

      {:ok, other} ->
        Logger.warning("[VaultLive] vault.list failed: #{fmt({:unexpected_shape, other})}")
        assign(socket, entries: [], defaults: %{}, entries_error: fmt({:unexpected_shape, other}))

      {:error, reason} ->
        Logger.warning("[VaultLive] vault.list failed: #{fmt(reason)}")
        assign(socket, entries: [], defaults: %{}, entries_error: fmt(reason))
    end
  end

  # The names the person reads for the keys, schedules and webhooks the
  # uses were given for, as a reagent's Permissions list reads them
  # (`question.answers`, which names the person's own answers' callers
  # alone), asked once of each reagent that has one; unread, each is said
  # by the end of its id.
  defp caller_names(socket, entries) do
    askers =
      for entry <- entries,
          use <- entry[:used_by] || [],
          {:ok, {kind, _id}} when kind in [:key, :schedule, :webhook] <-
            [Prima.Question.Caller.decode(use.caller)],
          {:ok, %{namespace: publisher, name: name}} <- [Prima.EntryRef.parse(use.asker)],
          uniq: true,
          do: %{"publisher" => publisher, "name" => name}

    Enum.reduce(askers, %{}, fn asker, names ->
      case call_tool(socket, "question.answers", asker) do
        {:ok, %{names: read}} -> Map.merge(names, read)
        {:error, _unread} -> names
      end
    end)
  end

  # The person's shares, active and revoked, each with today's use.
  defp fetch_shares(%{assigns: %{own: false}} = socket), do: socket

  defp fetch_shares(socket) do
    case fetch_list(socket, "share.list", :shares) do
      {:ok, shares} ->
        assign(socket, shares: shares, shares_error: nil)

      {:error, message} ->
        Logger.warning("[VaultLive] share.list failed: #{message}")
        assign(socket, shares: [], shares_error: message)
    end
  end

  # What is shared with this person, exactly as `share.offered` answers it.
  defp fetch_shared_with_you(%{assigns: %{own: false}} = socket), do: socket

  defp fetch_shared_with_you(socket) do
    case fetch_list(socket, "share.offered", :shares) do
      {:ok, offered} ->
        assign(socket, shared_with_you: offered, shared_with_you_error: nil)

      {:error, message} ->
        Logger.warning("[VaultLive] share.offered failed: #{message}")
        assign(socket, shared_with_you: [], shared_with_you_error: message)
    end
  end

  # The active shared threads the person sits in, pairs included, each
  # named as the person reads it: the audiences a share of theirs may name.
  # A list that cannot be read is `:unread`, never none: no share is then
  # said to be in a chat its owner left, and no audience is offered.
  defp fetch_threads(%{assigns: %{own: false}} = socket), do: socket

  defp fetch_threads(socket) do
    case Share.read_threads(socket) do
      {:ok, chats} -> assign(socket, :threads, chats)
      {:error, _said_in_the_log} -> assign(socket, :threads, :unread)
    end
  end

  # A sheet needs the chats it offers: while they cannot be read it is not
  # drawn, and the page says why.
  defp share_sheet(%{assigns: %{threads: :unread}} = socket, entry),
    do: refused(socket, entry.id, @chats_unread)

  defp share_sheet(socket, entry) do
    SystemLayer.show(SystemLayer.layer_id(), Share.prompt(entry, socket.assigns.threads))
    assign(socket, :shares_before_sheet, MapSet.new(socket.assigns.shares, & &1.id))
  end

  # Whether this is the person's own athanor's vault, where a key is
  # shared and a share granted.
  defp own_vault?(%Sanctum.Context{athanor_id: id} = ctx) when is_binary(id),
    do: PrismWeb.Athanors.own?(%{id: id}, ctx)

  defp own_vault?(_ctx), do: false

  # The page's own share writes: through the layer, so one that needs a
  # fresh confirmation (a widened audience) is asked there and made again
  # once confirmed. A refusal, a conflict among them, saves nothing and is
  # said; the shares are read again either way.
  defp share_call(socket, tag, operation, args) do
    case SystemLayer.call(socket, tag, operation, args) do
      {:ok, answer, socket} ->
        words = share_done(socket, tag, operation, args, answer)
        socket = fetch_shares(socket)
        {_act, id} = tag

        # Said in the share's row; by a notice where the row is gone.
        if Enum.any?(socket.assigns.shares, &(&1.id == id)),
          do: {:noreply, socket |> said({:share, id}, words) |> changed(id)},
          else: {:noreply, put_flash(socket, :info, words)}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {_act, id} = tag
        socket = socket |> fetch_shares() |> refused({:share, id}, "Not saved: #{fmt(reason)}")
        {:noreply, ask_again(socket, tag, reason)}
    end
  end

  # A revoke refused because the share changed since its dialog was shown
  # asks again, naming the share as it now reads.
  defp ask_again(socket, {:share_revoke, id}, {:conflict, _sentence}),
    do: ask_share_revoke(socket, id)

  defp ask_again(socket, _tag, _reason), do: socket

  # Revoke asked on the page's card, naming the share's source and the
  # audience it holds as the page read it; the yes sends that audience.
  defp ask_share_revoke(socket, id) do
    case Enum.find(socket.assigns.shares, &(&1.id == id)) do
      nil ->
        socket

      share ->
        %{shares: shares, entries: entries, threads: threads} = socket.assigns
        named = share |> share_name(shares, entries, threads) |> offered()

        SystemLayer.ask(
          socket,
          Map.merge(PrismWeb.Ops.asked("share.revoke", named), %{
            label: "Stop sharing",
            event: "share_revoke",
            params: %{"id" => id, "audience" => share.audience, "thread_id" => share.thread_id}
          })
        )
    end
  end

  # The audience a row or dialog showed, as the share operations name it:
  # a thread with its id, or everyone with none. An absent one is sent as
  # absent, for the operation to refuse.
  defp shown_audience(%{"audience" => "thread", "thread_id" => thread_id}),
    do: %{"audience" => "thread", "thread_id" => thread_id}

  defp shown_audience(params), do: %{"audience" => params["audience"]}

  defp share_done(_socket, {:share_caps, _id}, _operation, _args, _answer), do: "Caps saved."

  defp share_done(socket, _tag, operation, args, answer),
    do: done(socket, operation, args, answer)

  # The yes or no of a revoke or a delete, saying what still uses the
  # entry: the reagents and shares its owner reads it would take now, and
  # the programs and connections that read it by its name, read from their
  # lists as it is asked. A read the owner refuses asks nothing and says
  # why.
  defp ask_effect(socket, operation, id, event) do
    socket = fetch_used_by(socket)
    entry = Enum.find(socket.assigns.entries, &(&1.id == id))
    act = if event == "revoke", do: "Revoke", else: "Delete"

    case Sanctum.Catalog.describe(socket.assigns.context, operation, %{"id" => id}) do
      {:ok, %{details: details}} ->
        SystemLayer.ask(socket, %{
          title: "#{act} #{entry_name(entry)}?",
          sentence: still_used(entry, details, socket.assigns.used_by),
          label: act,
          event: event,
          params: %{"id" => id}
        })

      {:error, reason} ->
        refused(socket, id, fmt(reason))
    end
  end

  # What an act took, as its owner answers it: its receipt's facts
  # (`Sanctum.Catalog.receipt/4`) or, for an act that declares none, the
  # fields of its answer its words label, each by its label.
  defp done(socket, operation, args, answer) do
    words = Sanctum.Catalog.words(operation)

    details =
      case Sanctum.Catalog.receipt(socket.assigns.context, operation, args, answer) do
        {:ok, %{details: details}} -> details
        _none_or_unread -> Map.new(answer, fn {field, value} -> {to_string(field), value} end)
      end

    Enum.join(["Done." | facts(words, details)], " ")
  end

  # Each fact the operation's words label, as "Label: value.", in the
  # words' order; a list is joined.
  defp facts(words, details) do
    for {field, label} <- Map.get(words, :labels, []), Map.has_key?(details, field) do
      "#{label}: #{fact(details[field])}."
    end
  end

  defp fact(values) when is_list(values), do: Enum.map_join(values, "; ", &fact/1)
  defp fact(value) when is_binary(value), do: value
  defp fact(value), do: to_string(value)

  # One share as its owner reads it: its name (`share_name/4`), and today's
  # use and the caps, or that it is revoked.
  defp share_line(share, shares, entries, threads) do
    name = share_name(share, shares, entries, threads)

    case share.status do
      "active" ->
        "#{name}, #{share.used_today} today, " <>
          caps_words(share.person_daily, share.total_daily)

      status ->
        "#{name}, #{status}"
    end
  end

  # A share's name where a question says who it stops being shared with:
  # "X with everyone", for "X, shared with everyone".
  defp offered(named), do: String.replace(named, ~r/, shared (?=with )/, " ")

  # A share's name, the one place "Shared by you" and the revoke dialog
  # take it from: its source, a key by its entry's name or a tincture by its
  # own, and who it is shared with. Two of the person's shares that would
  # read alike are told apart by what each share recorded when it was
  # made, never by a fresh read: a tincture by its publisher, a thread the
  # person no longer sits in (whose name they may not read) by the day the
  # share was made, and two still alike by the order they were made in
  # (`Prima.ShareOrder`).
  defp share_name(share, shares, entries, threads) do
    alike =
      Enum.filter(
        shares,
        &(plain_name(&1, entries, threads) == plain_name(share, entries, threads))
      )

    case alike do
      [_one] ->
        plain_name(share, entries, threads)

      _several ->
        told = told_name(share, entries, threads)

        case shares
             |> Enum.filter(&(&1 in alike and told_name(&1, entries, threads) == told))
             |> Enum.sort_by(& &1.created_at, DateTime) do
          [_one] ->
            told

          same ->
            "#{told} (#{Prima.ShareOrder.made(share.id, Enum.map(same, &%{id: &1.id, made_at: &1.created_at}))})"
        end
    end
  end

  defp plain_name(share, entries, threads),
    do: "#{source_words(share, entries)}, #{audience_words(share, threads)}"

  defp told_name(%{tincture: reference} = share, _entries, threads) when is_binary(reference),
    do: "the tincture #{published_name(reference)}, #{audience_words(share, threads)}"

  defp told_name(share, entries, threads) do
    if share.audience == "thread" and left?(share, threads) do
      "#{source_words(share, entries)}, shared on #{Calendar.strftime(share.created_at, "%-d %B")} " <>
        "with a thread you are no longer in"
    else
      plain_name(share, entries, threads)
    end
  end

  defp published_name(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{namespace: publisher, name: name}} -> "#{publisher}.#{name}"
      {:error, _unread} -> reference
    end
  end

  defp source_words(%{tincture: reference}, _entries) when is_binary(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{name: name}} -> "the tincture " <> name
      {:error, _unread} -> "the tincture " <> reference
    end
  end

  defp source_words(share, entries) do
    case Enum.find(entries, &(&1.id == share.entry_id)) do
      %{name: name} -> name
      nil -> "a deleted entry"
    end
  end

  defp audience_words(%{audience: "everyone"}, _threads), do: "shared with everyone"

  defp audience_words(_share, :unread), do: "shared with a chat whose name could not be read"

  defp audience_words(%{thread_id: id}, threads) do
    case Enum.find(threads, &(&1.id == id)) do
      %{name: name} -> "shared with #{name}"
      nil -> "shared with a thread you are no longer in"
    end
  end

  # Whether a thread share's chat is one its owner no longer sits in; while
  # the chats cannot be read, none is said to be.
  defp left?(_share, :unread), do: false
  defp left?(share, threads), do: not Enum.any?(threads, &(&1.id == share.thread_id))

  defp chats_unread, do: @chats_unread

  # Who set a sign-in app, by the name people are shown each other by.
  defp set_by(context, user_id), do: Sanctum.Tenancy.Users.public_name(context.instance, user_id)

  defp caps_words(nil, nil), do: "no cap"

  defp caps_words(person, total) do
    [cap_words(person, "a person"), cap_words(total, "in all")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp cap_words(nil, _whose), do: nil
  defp cap_words(0, whose), do: "no use #{whose}"
  defp cap_words(cap, whose), do: "at most #{cap} #{whose} a day"

  defp cap_input(nil), do: ""
  defp cap_input(cap), do: Integer.to_string(cap)

  # The kinds of entry the create form makes, each with the words it is
  # offered under. An OAuth entry is made by its own form, through a grant.
  @form_kinds [{"api_key", "API key"}, {"bundle", "Bundle of fields"}]

  defp form_kind(kind) do
    if List.keymember?(@form_kinds, kind, 0), do: {:ok, kind}, else: :not_a_kind
  end

  defp form_kinds, do: @form_kinds

  # A kind in the words the form offers it under; one it does not make,
  # as the vault names it.
  defp kind_words(kind) do
    {_kind, words} = List.keyfind(@form_kinds, kind, 0, {kind, kind})
    words
  end

  # Which programs and connections draw on each entry by its name (a
  # connection's headers, a program's env), each with its kind as the
  # Programs and MCP servers pages say it — shown on the row, so revoking
  # one is done knowing what it breaks. Either list unread leaves the
  # readers unread.
  defp fetch_used_by(socket) do
    used_by =
      with {:ok, connections} <- readers(socket, "connections.list", :connections, :connection),
           {:ok, programs} <- readers(socket, "programs.list", :programs, :program) do
        Enum.reduce(connections ++ programs, %{}, fn {reader, refs}, acc ->
          Enum.reduce(refs, acc, fn ref, acc ->
            Map.update(acc, ref, [reader], &[reader | &1])
          end)
        end)
      end

    assign(socket, :used_by, sorted_readers(used_by))
  end

  # A listing that failed stays `:unread`: it is never no readers.
  defp sorted_readers(:unread), do: :unread

  defp sorted_readers(used_by),
    do:
      Map.new(used_by, fn {ref, readers} -> {ref, Enum.sort_by(readers, &{&1.name, &1.kind})} end)

  # The readers of `name`, or `:unread` when the listing failed, which the
  # row and Revoke's warning say rather than naming none.
  defp readers_named(:unread, _name), do: :unread
  defp readers_named(used_by, name), do: Map.get(used_by, name, [])

  # Each row of one list as a reader of the kind it names, with the vault
  # entries it draws on; `:unread` when the list fails.
  defp readers(socket, tool, key, kind) do
    case call_tool(socket, tool, %{}) do
      {:ok, %{^key => rows}} when is_list(rows) ->
        {:ok, for(row <- rows, do: {%{name: row[:name], kind: kind}, row[:vault_refs] || []})}

      {:ok, other} ->
        Logger.warning("[VaultLive] #{tool} failed: #{fmt({:unexpected_shape, other})}")
        :unread

      {:error, reason} ->
        Logger.warning("[VaultLive] #{tool} failed: #{fmt(reason)}")
        :unread
    end
  end

  # The readers of the entry `id` names, by the name it holds now, or
  # `:unread` when the listing failed.
  defp readers_of(%{assigns: %{used_by: :unread}}, _id), do: :unread

  defp readers_of(socket, id) do
    case Enum.find(socket.assigns.entries, &(&1.id == id)) do
      %{name: name} -> Map.get(socket.assigns.used_by, name, [])
      nil -> []
    end
  end

  defp rename(socket, id, name) do
    case call_tool(socket, "vault.rename", %{"id" => id, "name" => name}) do
      {:ok, _} ->
        {:noreply,
         socket
         |> fetch_entries()
         |> fetch_used_by()
         |> assign(:renaming, nil)
         |> changed(id)}

      {:error, reason} ->
        {:noreply, refused(socket, id, "Not renamed: #{fmt(reason)}", field_of(reason, :rename))}
    end
  end

  # The stored clients, the return address a client registers and the
  # providers whose endpoints are preset, read together.
  defp fetch_clients(socket) do
    case call_tool(socket, "oauth.list", %{}) do
      {:ok, %{providers: rows} = listing} when is_list(rows) ->
        assign(socket,
          clients: rows,
          clients_error: nil,
          redirect_uri: listing[:redirect_uri],
          presets: listing[:presets] || []
        )

      {:ok, other} ->
        assign(socket,
          clients: [],
          clients_error: fmt({:unexpected_shape, other}),
          redirect_uri: nil,
          presets: []
        )

      {:error, reason} ->
        assign(socket, clients: [], clients_error: fmt(reason), redirect_uri: nil, presets: [])
    end
  end

  # A public client, which has no secret, is the form's own choice, sent
  # as null; a secret typed is sent as typed; a box left blank without that
  # choice is left out, for the owner to refuse, so a stored secret is
  # never erased by an empty box.
  defp client_secret(%{"public_client" => "true"}, _typed), do: %{"client_secret" => nil}

  defp client_secret(_params, typed) do
    case blank_to_nil(typed["client_secret"]) do
      nil -> %{}
      secret -> %{"client_secret" => secret}
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)

  @entry_keys ~w(id name kind provider_hint status field_names oauth_scopes destination attach_only payload_rev last_used_at used_by)a

  defp normalize_entry(entry) do
    Map.new(@entry_keys, fn key -> {key, entry[key]} end)
  end

  # Each line `FIELD=value`, split at its first `=`: a field's name is
  # whatever precedes it, spaces inside included, and is never empty. A line
  # with nothing after it but more `=` is a token pasted alone, whose name
  # would be the secret: names are stored in clear, shown and confirmed.
  defp parse_fields(text) when is_binary(text) do
    text
    |> split_lines()
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {line, number}, {:ok, acc} ->
      with [key, value] <- String.split(line, "=", parts: 2),
           key when key != "" <- String.trim(key),
           true <- String.trim(value, "=") != "" do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ -> {:halt, {:error, number}}
      end
    end)
  end

  defp split_lines(text) do
    text
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp maybe_endpoints(args, %{"authorize_url" => auth, "token_url" => token})
       when auth != "" and token != "" do
    Map.put(args, "oauth_endpoints", %{"authorize_url" => auth, "token_url" => token})
  end

  defp maybe_endpoints(args, _params), do: args

  # The custom endpoints are for a provider with no preset.
  defp endpoints_words([]), do: "Endpoints"

  defp endpoints_words(presets),
    do: "Endpoints — preset for #{Enum.join(presets, ", ")}; any other provider names its own"

  # Renders through the console's one refusal seam — never `inspect/1`,
  # which put internal terms on the page.
  # A provider CYFR does not know needs its addresses, which the form asks
  # for under Endpoints, closed until they are needed: the refusal stands
  # under the first of them, in the fold it opens.
  defp fmt(reason) do
    case error_message(reason) do
      "endpoints_required" <> _params ->
        "CYFR does not know this provider's addresses. Fill in its Authorize URL and Token URL."

      sentence ->
        sentence
    end
  end

  # Where an entry's material may go, in one line: scheme and hosts, the
  # port, and the methods and paths it is held to when it names them.
  defp destination_line(%{} = destination) do
    hosts = Enum.join(Map.get(destination, "hosts", []), ", ")

    [
      "#{Map.get(destination, "scheme", "https")}://#{hosts}",
      if(port = Map.get(destination, "port"), do: ":#{port}"),
      if(methods = Map.get(destination, "methods"), do: " · #{Enum.join(methods, " ")}"),
      if(paths = Map.get(destination, "paths"), do: " · #{Enum.join(paths, " ")}")
    ]
    |> Enum.join()
  end

  defp destination_line(_none), do: "no destination"

  # Whether this athanor's default for `provider` is the entry `target`
  # names, from the same rows `vault.list` answers.
  defp default?(defaults, provider, target) when is_binary(provider) and provider != "",
    do: Map.get(defaults, provider) == target

  defp default?(_defaults, _provider, _target), do: false

  defp shared_provider(%{provider_hint: provider}) when provider not in [nil, ""], do: provider
  defp shared_provider(_offer), do: "A shared key"

  defp used_today(0), do: "none today"
  defp used_today(1), do: "1 request today"
  defp used_today(count) when is_integer(count), do: "#{count} requests today"
  defp used_today(_unread), do: "-"

  # A sign-in that ran out, or a value a restore set aside, says what the
  # person does about it with the row's own button.
  defp status_label(%{status: "needs_reauth", kind: "oauth"}), do: "sign in again"
  defp status_label(%{status: "needs_reauth"}), do: "enter it again"
  defp status_label(entry), do: entry.status

  defp status_class("active"), do: "text-status-success"
  defp status_class("needs_reauth"), do: "text-status-warning"
  defp status_class(_), do: "text-status-error"

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <%!-- `data-vault` says once the page has read what it lists: a part
          that holds nothing is not drawn, so its absence alone says nothing
          while the read is on its way. --%>
    <div class="space-y-6" data-vault={if @loading, do: "reading", else: "read"}>
      <.page_header title="Vault" explain="Keys CYFR uses to reach other services.">
        <%!-- An open form carries its own Cancel, beside its solid button:
              the header offers nothing while one is open, a row's among them. --%>
        <:actions :if={
          is_nil(@show_add) and is_nil(@renaming) and is_nil(@rotating) and is_nil(@rebinding)
        }>
          <.button variant="ghost" phx-click="show_add" phx-value-mode="oauth">
            Sign in with OAuth
          </.button>
          <.button phx-click="show_add" phx-value-mode="fields">Add a key</.button>
        </:actions>
      </.page_header>

      <%!-- A key: its name, its value, where it may be sent. What few
            need is under Advanced. --%>
      <.part
        :if={@show_add == "fields"}
        id="vault-add"
        title="Add a key"
        explain="CYFR keeps it sealed and sends it only where you say."
      >
        <%!-- Aqua's Add key and Change key open the form with a need; the
              page tracks no history, so the link says where it goes. --%>
        <.link
          :if={@from_aqua}
          navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/aqua")}
          data-test="go-to-aqua"
          class="mb-4 inline-block text-note text-text-primary underline hover:text-text-secondary"
        >
          Go to Aqua
        </.link>
        <form
          id={create_form()}
          phx-submit="create"
          phx-change="edited"
          aria-describedby="vault-create-refusal"
          class="max-w-xl space-y-4"
        >
          <input type="hidden" name="form" value="create" />
          <%!-- The reagent that asks, as a person names it; its reference
                is under Details. --%>
          <div :if={@need_hint} class="space-y-1">
            <p class="text-read text-text-secondary" data-test="need-hint">
              {need_name(@need_hint)} asks for a key{if @need_hint.reason,
                do: ": " <> @need_hint.reason}
            </p>
            <.details_fold id="vault-create-need">
              <span class="font-mono [overflow-wrap:anywhere]" data-test="need-reference">
                {@need_hint.reference}
              </span>
            </.details_fold>
          </div>
          <.form_field
            label="Name"
            for="vault-create-name"
            refusal={refusal_of(@answer, :create, "name")}
          >
            <.typed id="vault-create-name-typed">
              <.input
                id="vault-create-name"
                name="name"
                required
                placeholder={if @need_hint, do: "My #{@need_hint.name} key", else: "My xAI key"}
              />
            </.typed>
          </.form_field>
          <.form_field
            label="Key"
            for="vault-create-value"
            hint="Paste it here. It is sealed and never shown again."
            refusal={refusal_of(@answer, :create, "value")}
          >
            <.typed id="vault-create-value-typed">
              <.secret_field id="vault-create-value" field="value" />
            </.typed>
          </.form_field>
          <.hosts_field
            id="vault-create-hosts"
            hosts={@need_hint && @need_hint.hosts}
            refusal={refusal_of(@answer, :create, "destination_hosts")}
          />
          <%!-- The field a need names is what the key is stored under: said
                in plain sight, before anything is confirmed. --%>
          <p
            :if={@need_hint && @need_hint.fields != []}
            class="max-w-prose-line text-note text-text-secondary"
            data-test="need-field"
          >
            Stored as <code class="font-mono text-text-primary">{key_field(@need_hint)}</code>, the field {@need_hint.name} reads, unless you name another under Advanced.
          </p>
          <.details_fold
            id={fold_id("vault-create-advanced", @unfolded)}
            open={is_map_key(@unfolded, "vault-create-advanced")}
            summary="Advanced"
          >
            <div class="space-y-4">
              <.form_field
                label="Label"
                for="vault-create-label"
                hint="A provider's name, such as example.com. The first key with a label is that provider's default."
                refusal={refusal_of(@answer, :create, "provider_hint")}
              >
                <.typed id="vault-create-label-typed">
                  <.input id="vault-create-label" name="provider_hint" placeholder="example.com" />
                </.typed>
              </.form_field>
              <.form_field
                label="The key's field name"
                for="vault-create-field"
                hint="The name a reagent reads the key by."
                refusal={refusal_of(@answer, :create, "field")}
              >
                <.typed id="vault-create-field-typed">
                  <.input
                    id="vault-create-field"
                    name="field"
                    placeholder={key_field(@need_hint)}
                    class="font-mono"
                  />
                </.typed>
                <p
                  :if={@need_hint && @need_hint.fields != []}
                  class="text-note text-text-muted"
                  data-test="need-hint"
                >
                  It reads the {if match?([_], @need_hint.fields), do: "field", else: "fields"} {Enum.join(
                    @need_hint.fields,
                    ", "
                  )}.
                </p>
              </.form_field>
              <.form_field
                label="What it holds"
                for="vault-create-kind"
                refusal={refusal_of(@answer, :create, "kind")}
              >
                <.typed id="vault-create-kind-typed">
                  <select id="vault-create-kind" name="kind" class={select_class()}>
                    <option :for={{kind, words} <- form_kinds()} value={kind}>{words}</option>
                  </select>
                </.typed>
              </.form_field>
              <.form_field
                label="Several fields"
                for="vault-create-fields"
                hint="One FIELD=value per line, in place of the key above."
                refusal={refusal_of(@answer, :create, "fields")}
              >
                <.typed id="vault-create-fields-typed">
                  <.secret_field
                    id="vault-create-fields"
                    field="fields"
                    as="lines"
                    rows="3"
                    placeholder={fields_placeholder(@need_hint)}
                    class="font-mono"
                  />
                </.typed>
              </.form_field>
              <.destination_more prefix="create" share answer={@answer} at={:create} />
            </div>
          </.details_fold>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit" phx-disable-with="Adding…">Add key</.button>
            <.button type="button" variant="ghost" phx-click="show_add" phx-value-mode="fields">
              Cancel
            </.button>
          </div>
          <.answer answer={@answer} at={:create} id="vault-create-refusal" />
        </form>
      </.part>

      <%!-- A sign-in with OAuth, and its answer under Start --%>
      <.part
        :if={@show_add == "oauth" or (@grant_at == :new and @pending_grant != nil)}
        id="vault-oauth"
        title="Sign in with OAuth"
        explain="A sign-in at a provider, kept in the Vault and renewed by CYFR."
      >
        <.grant_answer
          :if={@show_add != "oauth"}
          at="new"
          pending_grant={@pending_grant}
          redirect_uri={@redirect_uri}
        />
        <form
          :if={@show_add == "oauth"}
          id="vault-oauth-form"
          phx-submit="authorize_new"
          phx-change="edited"
          aria-describedby="vault-answer-oauth"
          class="max-w-xl space-y-4"
        >
          <input type="hidden" name="form" value="oauth" />
          <.form_field
            label="Name"
            for="vault-oauth-name"
            refusal={refusal_of(@answer, :oauth, "name")}
          >
            <.typed id="vault-oauth-name-typed">
              <.input id="vault-oauth-name" name="name" required placeholder="My Google" />
            </.typed>
          </.form_field>
          <.form_field
            label="Provider"
            for="vault-oauth-provider"
            refusal={refusal_of(@answer, :oauth, "provider")}
          >
            <.typed id="vault-oauth-provider-typed">
              <.input
                id="vault-oauth-provider"
                name="provider"
                required
                list="vault-oauth-presets"
                placeholder="google"
              />
            </.typed>
            <datalist id="vault-oauth-presets">
              <option :for={preset <- @presets} value={preset}></option>
            </datalist>
          </.form_field>
          <.form_field
            label="Scopes"
            for="vault-oauth-scopes"
            hint="One per line."
            refusal={refusal_of(@answer, :oauth, "scopes")}
          >
            <.typed id="vault-oauth-scopes-typed">
              <.textarea id="vault-oauth-scopes" name="scopes" rows="2" class="font-mono" />
            </.typed>
          </.form_field>
          <.hosts_field
            id="vault-oauth-hosts"
            refusal={refusal_of(@answer, :oauth, "destination_hosts")}
          />
          <.details_fold
            id={fold_id("vault-oauth-endpoints", @unfolded)}
            open={is_map_key(@unfolded, "vault-oauth-endpoints")}
            summary={endpoints_words(@presets)}
          >
            <div class="grid gap-4 sm:grid-cols-2">
              <.form_field
                label="Authorize URL"
                for="vault-oauth-authorize"
                refusal={refusal_of(@answer, :oauth, "authorize_url")}
              >
                <.typed id="vault-oauth-authorize-typed">
                  <.input id="vault-oauth-authorize" name="authorize_url" placeholder="https://…" />
                </.typed>
              </.form_field>
              <.form_field
                label="Token URL"
                for="vault-oauth-token"
                refusal={refusal_of(@answer, :oauth, "token_url")}
              >
                <.typed id="vault-oauth-token-typed">
                  <.input id="vault-oauth-token" name="token_url" placeholder="https://…" />
                </.typed>
              </.form_field>
            </div>
          </.details_fold>
          <.details_fold
            id={fold_id("vault-oauth-advanced", @unfolded)}
            open={is_map_key(@unfolded, "vault-oauth-advanced")}
            summary="Advanced"
          >
            <.destination_more prefix="oauth" answer={@answer} at={:oauth} />
          </.details_fold>
          <p class="max-w-prose-line text-note text-text-muted">
            The sign-in goes through the provider's own app, which you set once for each provider.
            <button
              type="button"
              phx-click="show_add"
              phx-value-mode="client"
              class="text-text-primary underline hover:text-text-secondary"
              data-test="oauth-clients-open"
            >
              Set a provider's app
            </button>
          </p>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit" phx-disable-with="Starting…">Start sign-in</.button>
            <.button type="button" variant="ghost" phx-click="show_add" phx-value-mode="oauth">
              Cancel
            </.button>
          </div>
          <.answer answer={@answer} at={:oauth} id="vault-answer-oauth" />
          <.grant_answer
            :if={@grant_at == :new}
            at="new"
            client_needed={@client_needed}
            redirect_uri={@redirect_uri}
          />
        </form>
      </.part>

      <%!-- The keys --%>
      <section class="rounded-lg border border-border-default bg-surface-raised">
        <div :if={@loading} class="px-5 py-8 text-center text-read text-text-muted">Loading...</div>
        <p
          :if={!@loading && @entries_error}
          role="alert"
          class="px-5 py-4 text-read text-status-error"
          data-test="entries-unread"
        >
          Your keys could not be read: {@entries_error}
        </p>
        <div :if={!@loading && is_nil(@entries_error) && @entries == []} class="px-5 py-8">
          <.empty_state message="No keys yet" />
        </div>
        <p
          :if={!@loading && uses_unread?(@entries)}
          role="alert"
          class="px-5 pt-4 text-note text-status-warning"
          data-test="entry-uses-unread"
        >
          What uses these keys could not be read right now.
        </p>
        <ul
          :if={!@loading && @entries != []}
          id="vault-entries"
          class="divide-y divide-border-default"
        >
          <li
            :for={entry <- @entries}
            id={"vault-entry-" <> entry.id}
            class={["space-y-3 px-5 py-4", made_class(@made == entry.id)]}
            data-test="entry-name"
            data-id={entry.id}
          >
            <div class="grid items-start gap-x-6 gap-y-2 lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)_minmax(0,3fr)_auto]">
              <div class="min-w-0 space-y-1">
                <div class="text-read font-medium text-text-primary" data-test="entry-title">
                  {entry.name}
                </div>
                <div
                  :if={default?(@defaults, entry.provider_hint, %{vault_entry_id: entry.id})}
                  class="text-note text-status-success"
                  data-test="entry-default"
                >
                  default for {entry.provider_hint}
                </div>
                <div
                  :if={entry.status != "active"}
                  class={["text-note font-medium", status_class(entry.status)]}
                  data-test="entry-status"
                >
                  {status_label(entry)}
                </div>
              </div>
              <div class="min-w-0 space-y-1">
                <div class="text-label text-text-muted">Goes to</div>
                <div class="text-read text-text-primary" data-test="entry-destination">
                  {destination_line(entry.destination)}
                </div>
                <div class="text-note text-text-muted" data-test="entry-disclosure">
                  {disclosure_words(entry)}
                </div>
              </div>
              <div class="min-w-0 space-y-1">
                <div class="text-label text-text-muted">Used by</div>
                <div
                  :for={use <- uses(entry, @used_by, @caller_names)}
                  class="text-read text-text-secondary"
                  data-test="entry-use"
                >
                  {use}
                </div>
                <div
                  :if={entry.used_by == [] and readers_named(@used_by, entry.name) == []}
                  class="text-read text-text-muted"
                  data-test="entry-unused"
                >
                  Nothing uses it yet.
                </div>
                <div
                  :if={readers_named(@used_by, entry.name) == :unread}
                  class="text-note text-status-warning"
                  data-test="entry-readers-unread"
                >
                  {readers_unknown()}
                </div>
              </div>
              <div>
                <.button
                  variant="secondary"
                  size="sm"
                  phx-click="manage"
                  phx-value-id={entry.id}
                  aria-expanded={to_string(managing?(assigns, entry))}
                  aria-controls={"vault-manage-" <> entry.id}
                  data-test="entry-manage"
                >
                  Manage
                </.button>
              </div>
            </div>

            <%!-- The row's acts are drawn closed until Manage opens them. --%>
            <div
              hidden={not managing?(assigns, entry)}
              id={"vault-manage-" <> entry.id}
              class="space-y-4 rounded-lg bg-surface-overlay/50 p-4"
              data-test="entry-manage-panel"
            >
              <div class="flex flex-wrap gap-2">
                <.button
                  :if={entry.kind != "oauth" and entry.status != "revoked"}
                  variant="ghost"
                  size="sm"
                  phx-click="show_rotate"
                  phx-value-id={entry.id}
                  data-test="entry-rotate"
                >
                  Replace key
                </.button>
                <.button
                  :if={entry.kind == "oauth" and entry.status != "revoked"}
                  variant="ghost"
                  size="sm"
                  phx-click="reauthorize"
                  phx-value-id={entry.id}
                >
                  Sign in again
                </.button>
                <.button
                  :if={entry.status != "revoked"}
                  variant="ghost"
                  size="sm"
                  phx-click="show_rename"
                  phx-value-id={entry.id}
                  data-test="entry-rename"
                >
                  Rename
                </.button>
                <.button
                  :if={entry.status != "revoked"}
                  variant="ghost"
                  size="sm"
                  phx-click="show_rebind"
                  phx-value-id={entry.id}
                  data-test="entry-rebind"
                >
                  Change destination
                </.button>
                <.button
                  :if={@own and Share.shareable?(entry)}
                  variant="ghost"
                  size="sm"
                  phx-click="share"
                  phx-value-id={entry.id}
                  data-test="entry-share"
                >
                  Share
                </.button>
                <.button
                  :if={
                    entry.status == "active" and entry.provider_hint not in [nil, ""] and
                      not default?(@defaults, entry.provider_hint, %{vault_entry_id: entry.id})
                  }
                  variant="ghost"
                  size="sm"
                  phx-click="set_default"
                  phx-value-id={entry.id}
                  phx-value-provider={entry.provider_hint}
                  data-test="entry-make-default"
                >
                  Make default
                </.button>
                <.button
                  :if={entry.status != "revoked"}
                  variant="ghost"
                  size="sm"
                  phx-click="ask_revoke"
                  phx-value-id={entry.id}
                >
                  Revoke
                </.button>
                <.button variant="danger" size="sm" phx-click="ask_delete" phx-value-id={entry.id}>
                  Delete
                </.button>
              </div>

              <.answer answer={@answer} at={entry.id} id={"vault-answer-" <> entry.id} />

              <.grant_answer
                :if={@grant_at == entry.id}
                at={entry.id}
                pending_grant={@pending_grant}
                client_needed={@client_needed}
                redirect_uri={@redirect_uri}
              />

              <form
                :if={renaming?(@renaming, entry)}
                id={"vault-rename-form-" <> entry.id}
                phx-submit="rename"
                phx-change="edited"
                aria-describedby={"vault-answer-" <> entry.id}
                class="flex flex-wrap items-end gap-2"
                data-test="rename-form"
              >
                <input type="hidden" name="entry_id" value={entry.id} />
                <.form_field
                  label="Name"
                  for={"vault-rename-name-" <> entry.id}
                  refusal={refusal_of(@answer, entry.id, "name")}
                >
                  <.typed id={"vault-rename-name-" <> entry.id <> "-typed"}>
                    <.input
                      id={"vault-rename-name-" <> entry.id}
                      name="name"
                      required
                      value={entry.name}
                    />
                  </.typed>
                </.form_field>
                <.button type="submit" size="sm">Save</.button>
                <.button
                  type="button"
                  variant="ghost"
                  size="sm"
                  phx-click="show_rename"
                  phx-value-id={entry.id}
                >
                  Cancel
                </.button>
              </form>
              <div
                :if={renaming?(@renaming, entry) and @renaming.readers not in [[], :unread]}
                class="text-note text-status-warning"
                data-test="rename-readers"
              >
                {rename_readers(@renaming.readers)}
              </div>
              <div
                :if={renaming?(@renaming, entry) and @renaming.readers == :unread}
                role="alert"
                class="text-note text-status-warning"
                data-test="rename-readers-unread"
              >
                {readers_unread()}
              </div>

              <form
                :if={@rotating == entry.id and entry.status != "revoked"}
                id={rotate_form(entry.id)}
                phx-submit="rotate"
                phx-change="edited"
                aria-describedby={"vault-answer-" <> entry.id}
                class="max-w-xl space-y-2"
              >
                <input type="hidden" name="entry_id" value={entry.id} />
                <input type="hidden" name="payload_rev" value={entry.payload_rev} />
                <%!-- A key of one field takes its new value alone; one of
                      several takes every field. --%>
                <.form_field
                  :if={match?([_], entry.field_names)}
                  label={"The new key for " <> entry.name}
                  for={rotate_form(entry.id) <> "-value"}
                  refusal={refusal_of(@answer, entry.id, "value")}
                >
                  <.typed id={rotate_form(entry.id) <> "-value-typed"}>
                    <.secret_field
                      id={rotate_form(entry.id) <> "-value"}
                      field="value"
                      required
                      phx-mounted={JS.focus()}
                    />
                  </.typed>
                </.form_field>
                <.form_field
                  :if={not match?([_], entry.field_names)}
                  label={
                    "The new value of #{entry.name}: every field, one FIELD=value per line " <>
                      "(#{Enum.join(entry.field_names || [], ", ")})"
                  }
                  for={rotate_form(entry.id) <> "-fields"}
                  refusal={refusal_of(@answer, entry.id, "fields")}
                >
                  <.typed id={rotate_form(entry.id) <> "-fields-typed"}>
                    <.secret_field
                      id={rotate_form(entry.id) <> "-fields"}
                      field="fields"
                      as="lines"
                      rows="3"
                      required
                      phx-mounted={JS.focus()}
                      class="font-mono"
                    />
                  </.typed>
                </.form_field>
                <p class="text-note text-text-muted">
                  Only the value changes: what uses this key goes on using it.
                </p>
                <div class="flex flex-wrap items-center gap-2">
                  <.button type="submit" size="sm" phx-disable-with="Replacing…">Replace key</.button>
                  <.button
                    type="button"
                    variant="ghost"
                    size="sm"
                    phx-click="show_rotate"
                    phx-value-id={entry.id}
                  >
                    Cancel
                  </.button>
                </div>
              </form>

              <%!-- Where a key may go, and whether reagents read it --%>
              <form
                :if={@rebinding == entry.id and entry.status != "revoked"}
                id={"vault-rebind-form-" <> entry.id}
                phx-submit="rebind"
                phx-change="edited"
                aria-describedby={"vault-answer-" <> entry.id}
                class="max-w-xl space-y-4"
                data-test="rebind-form"
              >
                <input type="hidden" name="entry_id" value={entry.id} />
                <p class="text-read text-text-secondary">
                  Where {entry.name} may go. A use it no longer fits asks again after the change.
                </p>
                <.hosts_field
                  id={"vault-rebind-hosts-" <> entry.id}
                  destination={entry.destination}
                  refusal={refusal_of(@answer, entry.id, "destination_hosts")}
                />
                <.destination_more
                  prefix="rebind"
                  key={"rebind-" <> entry.id}
                  answer={@answer}
                  at={entry.id}
                  share={entry.kind in Prima.CredentialKinds.shareable()}
                  destination={entry.destination}
                  disclosed={entry.attach_only == false}
                />
                <div class="flex flex-wrap items-center gap-2">
                  <.button type="submit" size="sm" phx-disable-with="Changing…">
                    Change destination
                  </.button>
                  <.button
                    type="button"
                    variant="ghost"
                    size="sm"
                    phx-click="show_rebind"
                    phx-value-id={entry.id}
                  >
                    Cancel
                  </.button>
                </div>
              </form>

              <.details_fold id={"vault-details-" <> entry.id}>
                <dl
                  class="grid gap-x-4 gap-y-1 sm:grid-cols-[auto_minmax(0,1fr)]"
                  data-test="entry-details"
                >
                  <dt class="text-text-muted">Id</dt>
                  <dd class="font-mono [overflow-wrap:anywhere]">{entry.id}</dd>
                  <dt class="text-text-muted">Kind</dt>
                  <dd>
                    {entry.kind}{if entry.provider_hint not in [nil, ""],
                      do: " · " <> entry.provider_hint}
                  </dd>
                  <dt class="text-text-muted">Holds</dt>
                  <dd class="font-mono">{Enum.join(entry.field_names || [], ", ")}</dd>
                  <dt :if={entry.kind == "oauth"} class="text-text-muted">Scopes</dt>
                  <dd :if={entry.kind == "oauth"}>{Enum.join(entry.oauth_scopes || [], " ")}</dd>
                </dl>
              </.details_fold>
            </div>
          </li>
        </ul>
      </section>

      <.part
        :if={@own and (@shares != [] or @shares_error != nil or @threads == :unread)}
        id="vault-shared-by-you"
        title="Shared by you"
        explain="Keys and tinctures of yours that others on this CYFR may use. No one sees a key but whoever runs the machine this CYFR runs on."
      >
        <div data-test="shared-by-you" class="space-y-2">
          <p
            :if={@shares_error}
            role="alert"
            class="text-note text-status-error"
            data-test="shared-by-you-unread"
          >
            Your shares could not be read: {@shares_error}
          </p>
          <p
            :if={@threads == :unread}
            role="alert"
            class="text-note text-status-error"
            data-test="chats-unread"
          >
            {chats_unread()}
          </p>
          <ul :if={@shares != []} class="divide-y divide-border-default">
            <li
              :for={share <- @shares}
              class={["space-y-2 py-3 text-read", made_class(@made == share.id)]}
              data-test="shared-by-you-row"
              data-id={share.id}
              data-status={share.status}
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <span data-test="share-line">{share_line(share, @shares, @entries, @threads)}</span>
                <.button
                  :if={share.status == "active"}
                  variant="ghost"
                  size="sm"
                  phx-click="ask_share_revoke"
                  phx-value-id={share.id}
                  data-test="share-revoke"
                >
                  Revoke
                </.button>
              </div>
              <div :if={share.status == "active"} class="flex flex-wrap items-end gap-4">
                <form
                  :if={@threads != :unread}
                  id={"share-audience-" <> share.id}
                  phx-submit="share_audience"
                  phx-change="edited"
                  aria-describedby={"vault-answer-share-" <> share.id}
                  class="flex max-w-full items-end gap-2"
                  data-test="share-audience-form"
                >
                  <input type="hidden" name="share_id" value={share.id} />
                  <input type="hidden" name="expected_audience" value={share.audience} />
                  <input type="hidden" name="expected_thread_id" value={share.thread_id || ""} />
                  <.form_field
                    label="Shared with"
                    for={"share-audience-" <> share.id <> "-chosen"}
                    class="min-w-0"
                  >
                    <%!-- Kept as the person chose it, and drawn again when
                          the share's audience or the chats offered move. --%>
                    <.typed id={
                      "share-audience-#{share.id}-typed-#{:erlang.phash2({share.audience, share.thread_id, @threads})}"
                    }>
                      <select
                        id={"share-audience-" <> share.id <> "-chosen"}
                        name="audience"
                        class={["block max-w-full", select_class()]}
                      >
                        <option
                          :if={share.audience == "thread" and left?(share, @threads)}
                          value={
                            Share.audience_value(%{
                              "audience" => "thread",
                              "thread_id" => share.thread_id
                            })
                          }
                          selected
                        >
                          {share_name(share, @shares, @entries, @threads)}
                        </option>
                        <option value="everyone" selected={share.audience == "everyone"}>
                          Everyone on this CYFR
                        </option>
                        <option
                          :for={thread <- @threads}
                          value={
                            Share.audience_value(%{"audience" => "thread", "thread_id" => thread.id})
                          }
                          selected={share.thread_id == thread.id}
                        >
                          {thread.name}
                        </option>
                      </select>
                    </.typed>
                  </.form_field>
                  <.button type="submit" variant="ghost" size="sm" data-test="share-audience-save">
                    Change
                  </.button>
                </form>
                <form
                  id={"share-caps-" <> share.id}
                  phx-submit="share_caps"
                  phx-change="edited"
                  aria-describedby={"vault-answer-share-" <> share.id}
                  class="flex flex-wrap items-end gap-2"
                  data-test="share-caps-form"
                >
                  <input type="hidden" name="share_id" value={share.id} />
                  <.form_field
                    :for={
                      {label, name, cap} <- [
                        {"Each person, per day", "person_daily", share.person_daily},
                        {"Everyone together, per day", "total_daily", share.total_daily}
                      ]
                    }
                    label={label}
                    for={"share-caps-#{share.id}-#{name}"}
                  >
                    <%!-- Kept as typed, and drawn again when the cap moves. --%>
                    <.typed id={"share-caps-#{share.id}-#{name}-typed-#{cap_input(cap)}"}>
                      <input
                        id={"share-caps-#{share.id}-#{name}"}
                        type="number"
                        name={name}
                        min="0"
                        step="1"
                        value={cap_input(cap)}
                        class={["block w-28", select_class()]}
                      />
                    </.typed>
                  </.form_field>
                  <.button type="submit" variant="ghost" size="sm" data-test="share-caps-save">
                    Save caps
                  </.button>
                </form>
              </div>
              <.answer
                answer={@answer}
                at={{:share, share.id}}
                id={"vault-answer-share-" <> share.id}
              />
            </li>
          </ul>
          <p :if={@shares != []} class="max-w-prose-line text-note text-text-muted">
            Today's use counts everyone's requests; a day ends at midnight UTC. An empty cap is
            no limit, and 0 admits no use.
          </p>
        </div>
      </.part>

      <.part
        :if={@own and (@shared_with_you != [] or @shared_with_you_error != nil)}
        id="vault-shared-with-you"
        title="Shared with you"
        explain="Keys others on this CYFR share with you, which you may use in what you run. You never see a key."
      >
        <div data-test="shared-with-you" class="space-y-2">
          <p
            :if={@shared_with_you_error}
            role="alert"
            class="text-note text-status-error"
            data-test="shared-with-you-unread"
          >
            What is shared with you could not be read: {@shared_with_you_error}
          </p>
          <ul :if={@shared_with_you != []} class="divide-y divide-border-default">
            <li
              :for={offer <- @shared_with_you}
              class="space-y-1 py-3 text-read"
              data-test="shared-with-you-row"
              data-id={offer.id}
            >
              <div class="font-medium text-text-primary">
                {shared_provider(offer)}
                <span class="font-normal text-text-secondary" data-test="shared-kind">
                  · {kind_words(offer.kind)}
                </span>
              </div>
              <div class="text-read text-text-secondary" data-test="shared-destination">
                {destination_line(offer.destination)}
              </div>
              <div class="text-note text-text-secondary" data-test="shared-by">
                Shared by {offer.owner}
              </div>
              <div class="text-note text-text-muted" data-test="shared-use">
                Your use: {used_today(offer.used_today)}
              </div>
            </li>
          </ul>
        </div>
      </.part>

      <%!-- A provider's own app, through which a sign-in is made --%>
      <.part
        :if={@clients != [] or @clients_error != nil or @show_add == "client"}
        id="vault-clients"
        title="Providers' apps for sign-in"
        explain="The app at each provider (its client id and secret) that a sign-in with OAuth goes through. Only the provider's name is ever shown."
      >
        <:actions :if={@show_add != "client"}>
          <.button variant="ghost" size="sm" phx-click="show_add" phx-value-mode="client">
            Set an app
          </.button>
        </:actions>
        <p
          :if={@redirect_uri}
          class="mb-3 max-w-prose-line text-note text-text-muted"
          data-test="client-redirect-uri"
        >
          Register this return address with the provider's OAuth app:
          <span class="font-mono text-text-secondary [overflow-wrap:anywhere]">{@redirect_uri}</span>
          <span :if={is_nil(Sanctum.browser_address(@context.instance))}>
            CYFR has no browser address, so the provider returns to this address on the machine
            that runs CYFR, and connecting finishes only in a browser on that machine.
          </span>
        </p>

        <form
          :if={@show_add == "client"}
          id={client_form()}
          phx-submit="set_client"
          phx-change="edited"
          aria-describedby="vault-answer-clients"
          class="mb-4 max-w-xl space-y-4"
        >
          <input type="hidden" name="form" value="clients" />
          <.form_field
            label="Provider"
            for="vault-client-provider"
            refusal={refusal_of(@answer, :clients, "provider")}
          >
            <.typed id="vault-client-provider-typed">
              <.input
                id="vault-client-provider"
                name="provider"
                required
                placeholder="google"
                value={@client_provider}
                list="vault-oauth-presets"
              />
            </.typed>
          </.form_field>
          <.form_field
            label="Client id"
            for="vault-client-id"
            refusal={refusal_of(@answer, :clients, "client_id")}
          >
            <.typed id="vault-client-id-typed">
              <.input
                id="vault-client-id"
                name="client_id"
                required
                placeholder="…apps.googleusercontent.com"
              />
            </.typed>
          </.form_field>
          <.form_field
            label="Client secret"
            for="vault-client-secret"
            refusal={refusal_of(@answer, :clients, "client_secret")}
          >
            <.typed id="vault-client-secret-typed">
              <.secret_field id="vault-client-secret" field="client_secret" required />
            </.typed>
          </.form_field>
          <%!-- The secret is required until the public choice, which takes the
               requirement off and puts it back when unticked: the form's own
               markup decides, the owner refuses an empty one all the same. --%>
          <.typed id="vault-client-public-typed">
            <.tick_field
              for="vault-client-public"
              label="A public client: it has no secret, and any stored secret is removed"
            >
              <input
                id="vault-client-public"
                type="checkbox"
                name="public_client"
                value="true"
                data-test="client-public"
                class="mt-1"
                phx-click={JS.toggle_attribute({"required", "required"}, to: "#vault-client-secret")}
              />
            </.tick_field>
          </.typed>
          <div class="flex flex-wrap items-center gap-2">
            <.button type="submit" phx-disable-with="Storing…">Store the app</.button>
            <.button type="button" variant="ghost" phx-click="show_add" phx-value-mode="client">
              Cancel
            </.button>
          </div>
        </form>
        <.answer answer={@answer} at={:clients} id="vault-answer-clients" />

        <p
          :if={@clients_error}
          role="alert"
          class="text-note text-status-error"
          data-test="clients-unread"
        >
          The sign-in apps could not be read: {@clients_error}
        </p>
        <ul :if={@clients != []} class="divide-y divide-border-default">
          <li :for={c <- @clients} class="flex items-center justify-between py-2 text-read">
            <span>
              <span class="font-medium text-text-primary">{c[:provider]}</span>
              <span class="ml-2 text-note text-text-muted" data-test="client-set-by">
                set by {set_by(@context, c[:created_by])}
              </span>
            </span>
            <.button
              variant="ghost"
              size="sm"
              phx-click="ask_delete_client"
              phx-value-provider={c[:provider]}
              phx-value-id={c[:id]}
            >
              Remove
            </.button>
          </li>
        </ul>
      </.part>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  defp select_class,
    do:
      "rounded-lg border border-border-control bg-surface-raised px-3.5 py-2 text-read text-text-primary"

  # A row is open while Manage was pressed on it or one of its acts is
  # under way, so an act asked for stands where it was asked.
  defp managing?(assigns, %{id: id} = entry) do
    assigns.managing == id or assigns.rotating == id or assigns.rebinding == id or
      assigns.grant_at == id or renaming?(assigns.renaming, entry) or
      match?(%{at: ^id}, assigns.answer)
  end

  # What a press was answered with, where it was made: a refusal about no
  # one field (a field's stands under it, `refusal_of/3`), or what the act
  # took. A form names this by its id as what describes it.
  attr :answer, :any, required: true
  attr :at, :any, required: true
  attr :id, :string, required: true

  defp answer(assigns) do
    ~H"""
    <.field_refusal :if={match?(%{at: at, refusal: _, field: nil} when at == @at, @answer)} id={@id}>
      {@answer.refusal}
    </.field_refusal>
    <p
      :if={match?(%{at: at, said: _} when at == @at, @answer)}
      id={@id}
      role="status"
      data-said
      class="max-w-prose-line text-note text-text-secondary"
    >
      {@answer.said}
    </p>
    """
  end

  # What becomes of the key's value, in a person's words.
  defp disclosure_words(%{attach_only: false}), do: "Reagents can read it."
  defp disclosure_words(_attached), do: "CYFR sends it there itself; no reagent reads it."

  # The reagent a need comes from, as a person names it: its name and its
  # version.
  defp need_name(%{name: name, version: version}) when is_binary(version),
    do: name <> " " <> version

  defp need_name(%{name: name}), do: name

  # A control kept as the person left it, typed, chosen or ticked, while
  # the page draws around it: a label, a refusal under it, a fold opening.
  # A different id is a different control, drawn afresh.
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp typed(assigns) do
    ~H"""
    <div id={@id} phx-update="ignore">{render_slot(@inner_block)}</div>
    """
  end

  # The field a new key's value is stored under when none is typed: the
  # first one the need that opened the form reads, or the vault's own.
  defp key_field(%{fields: [field | _]}), do: field
  defp key_field(_no_need), do: PrismWeb.VaultKey.default_field()

  # A grant's answer, where it was asked: the provider's consent to open,
  # or a refusal for want of an OAuth client with the way to set one.
  attr :at, :string, required: true
  attr :pending_grant, :string, default: nil
  attr :client_needed, :map, default: nil
  attr :redirect_uri, :string, default: nil

  defp grant_answer(assigns) do
    ~H"""
    <div :if={@pending_grant} class="mt-3 space-y-2" data-test="oauth-pending" data-at={@at}>
      <p class="text-read text-text-secondary">
        Continue in your browser to finish signing in. This page updates when the
        provider redirects back.
      </p>
      <div class="flex items-center gap-3">
        <a
          href={@pending_grant}
          target="_blank"
          rel="noopener noreferrer"
          class={button_class("primary")}
        >
          Open provider consent
        </a>
        <.button type="button" variant="ghost" phx-click="dismiss_grant">Dismiss</.button>
      </div>
    </div>
    <div
      :if={@client_needed}
      role="alert"
      class="mt-3 space-y-2 text-read text-text-secondary"
      data-test="oauth-client-needed"
      data-at={@at}
    >
      <p>
        No OAuth client is set for {@client_needed.provider}. Create one in {@client_needed.provider}'s developer console, register this return address with it,
        then set its client id and secret here.
      </p>
      <p
        :if={@redirect_uri}
        class="font-mono text-note [overflow-wrap:anywhere]"
        data-test="oauth-redirect-uri"
      >
        {@redirect_uri}
      </p>
      <.button
        type="button"
        variant="ghost"
        phx-click="show_add"
        phx-value-mode="client"
        phx-value-provider={@client_needed.provider}
        data-test="oauth-set-client"
      >
        Set client
      </.button>
    </div>
    """
  end

  # Where a key may be sent: its hosts, the one thing of a destination
  # every form asks in plain sight. A need's hosts are hinted beside the
  # empty field (`need_hint/2`), never filled in.
  attr :id, :string, required: true
  attr :destination, :map, default: %{}
  attr :hosts, :list, default: nil
  attr :refusal, :string, default: nil

  defp hosts_field(assigns) do
    assigns =
      assign(assigns, :to, if(is_map(assigns.destination), do: assigns.destination, else: %{}))

    ~H"""
    <.form_field
      label="Where it may be sent"
      for={@id}
      hint="A host, such as api.example.com or *.example.com. CYFR sends the key nowhere else."
      refusal={@refusal}
    >
      <.typed id={@id <> "-typed"}>
        <.input
          id={@id}
          name="destination_hosts"
          required
          placeholder={hosts_placeholder(@hosts)}
          value={Enum.join(Map.get(@to, "hosts", []), " ")}
        />
      </.typed>
      <p :if={@hosts not in [nil, []]} class="text-note text-text-muted" data-test="need-hint">
        The reagent sends the key to {Enum.join(@hosts, ", ")}: type that here.
      </p>
    </.form_field>
    """
  end

  # The rest of a destination, and disclosure: a new key's prefilled with
  # nothing and disclosure off until it is turned on; a change's with what
  # the key holds. Methods and paths are what sharing needs
  # (`shareable?/1`), so a kind that can be shared asks them as that.
  attr :prefix, :string, required: true
  attr :key, :string, default: nil, doc: "what its controls' ids carry, the prefix when none"
  attr :share, :boolean, default: false
  attr :destination, :map, default: %{}
  attr :disclosed, :boolean, default: false
  attr :answer, :any, default: nil
  attr :at, :any, default: nil

  defp destination_more(assigns) do
    assigns =
      assign(assigns,
        to: if(is_map(assigns.destination), do: assigns.destination, else: %{}),
        extra: if(assigns.share, do: " — needed to share it", else: " (optional)"),
        key: assigns.key || assigns.prefix
      )

    ~H"""
    <fieldset class="space-y-4" data-test={"#{@prefix}-destination"}>
      <div class="grid gap-4 sm:grid-cols-2">
        <.form_field
          label="Scheme"
          for={"vault-#{@key}-scheme"}
          refusal={refusal_of(@answer, @at, "destination_scheme")}
        >
          <.typed id={"vault-#{@key}-scheme-typed"}>
            <select
              id={"vault-#{@key}-scheme"}
              name="destination_scheme"
              class={["w-full", select_class()]}
            >
              <option value="https">https</option>
              <option value="http" selected={Map.get(@to, "scheme") == "http"}>http</option>
            </select>
          </.typed>
        </.form_field>
        <.form_field
          label="Port (optional)"
          for={"vault-#{@key}-port"}
          refusal={refusal_of(@answer, @at, "destination_port")}
        >
          <.typed id={"vault-#{@key}-port-typed"}>
            <.input
              id={"vault-#{@key}-port"}
              name="destination_port"
              placeholder="443"
              value={Map.get(@to, "port")}
            />
          </.typed>
        </.form_field>
        <.form_field
          label={"Methods" <> @extra}
          for={"vault-#{@key}-methods"}
          refusal={refusal_of(@answer, @at, "destination_methods")}
        >
          <.typed id={"vault-#{@key}-methods-typed"}>
            <.input
              id={"vault-#{@key}-methods"}
              name="destination_methods"
              placeholder="GET POST"
              value={Enum.join(Map.get(@to, "methods", []), " ")}
            />
          </.typed>
        </.form_field>
        <.form_field
          label={"Path prefixes" <> @extra}
          for={"vault-#{@key}-paths"}
          refusal={refusal_of(@answer, @at, "destination_paths")}
        >
          <.typed id={"vault-#{@key}-paths-typed"}>
            <.input
              id={"vault-#{@key}-paths"}
              name="destination_paths"
              placeholder="/v1/"
              value={Enum.join(Map.get(@to, "paths", []), " ")}
            />
          </.typed>
        </.form_field>
      </div>
      <.typed id={"vault-#{@key}-disclose-typed"}>
        <.tick_field
          for={"vault-#{@key}-disclose"}
          label="Let reagents read the value itself"
          hint="Left off, no reagent is ever handed it: CYFR sends it with requests bound for where the key goes, and a reagent asking for it is refused."
        >
          <input
            id={"vault-#{@key}-disclose"}
            type="checkbox"
            name="disclose"
            value="true"
            checked={@disclosed}
            data-test={"#{@prefix}-disclose"}
            class="mt-1"
          />
        </.tick_field>
      </.typed>
    </fieldset>
    """
  end

  # Everything that uses the entry, a line each: the standing allows that
  # name it, then the programs and connections that read it by its name.
  # What could not be read is said apart, never as no use.
  defp uses(entry, used_by, caller_names) do
    readers =
      case readers_named(used_by, entry.name) do
        :unread -> []
        readers -> Enum.map(readers, &capitalize(reader_words(&1)))
      end

    Enum.map(entry.used_by || [], &use_words(&1, caller_names)) ++ readers
  end

  # A standing allow that names an entry: the reagent it was given to, by
  # name, and its caller when it is not every caller, in the words a
  # question's card names a caller by.
  defp use_words(use, names) do
    named =
      case Prima.EntryRef.parse(use[:asker] || "") do
        {:ok, %{name: name}} when is_binary(name) -> name
        _unparsed -> use[:asker]
      end

    if use[:caller] in [nil, Prima.Question.Caller.any()],
      do: named,
      else: "#{named} (#{SystemLayer.Question.caller_words(use[:caller], names[use[:caller]])})"
  end

  # Grants that could not be read leave every entry's `used_by` nil.
  defp uses_unread?(entries), do: Enum.any?(entries, &is_nil(&1.used_by))

  defp readers_unread, do: @readers_unread

  defp readers_unknown,
    do: "Which programs and connections read this entry by its name could not be read."

  defp renaming?(_renaming, %{status: "revoked"}), do: false
  defp renaming?(%{id: id}, %{id: id}), do: true
  defp renaming?(_renaming, _entry), do: false

  # Each reader by what it is: a program, a connection.
  defp readers_words(readers), do: readers |> Enum.map(&reader_words/1) |> join_words()

  defp reader_words(%{kind: :program, name: name}), do: "the program #{name}"
  defp reader_words(%{kind: :connection, name: name}), do: "the connection #{name}"

  defp join_words([one]), do: one
  defp join_words(words), do: Enum.join(Enum.drop(words, -1), ", ") <> " and " <> List.last(words)

  defp rename_readers([_one] = readers),
    do:
      capitalize(readers_words(readers)) <>
        " reads this entry by its name; renamed, it no longer finds it."

  defp rename_readers(readers),
    do:
      capitalize(readers_words(readers)) <>
        " read this entry by its name; renamed, they no longer find it."

  defp capitalize("the " <> rest), do: "The " <> rest
  defp capitalize(counted), do: counted

  # An entry as its ask names it: by its name, or as "this entry" once it
  # left the list.
  defp entry_name(%{name: name}) when is_binary(name), do: name
  defp entry_name(_gone), do: "this entry"

  # What still uses an entry, one of a kind by its name and several by
  # their count, or nil when nothing does. A revoked entry serves nothing.
  # Where any of it could not be read, that is said rather than a list
  # that might be short.
  defp still_used(%{status: "revoked"}, _details, _used_by), do: nil

  defp still_used(entry, details, used_by) do
    case {readers_named(used_by, entry_name(entry)), details["affected"], details["shares"]} do
      {readers, affected, shares}
      when is_list(readers) and (is_list(affected) or affected == "none") ->
        named = Enum.group_by(readers, & &1.kind)

        [
          used(named[:program], "program"),
          used(named[:connection], "connection"),
          counted(affected, "reagent"),
          counted(shares, "share")
        ]
        |> Enum.reject(&is_nil/1)
        |> still_use()

      _some_unread ->
        "What uses it could not be read."
    end
  end

  defp used(nil, _kind), do: nil
  defp used([%{name: name}], kind), do: "the #{kind} #{name}"
  defp used(readers, kind), do: counted(readers, kind)

  defp counted("none", _what), do: nil
  defp counted([_one], what), do: "1 #{what}"
  defp counted(many, what), do: "#{length(many)} #{what}s"

  defp still_use([]), do: nil

  defp still_use(users) do
    one? = match?(["the " <> _name], users) or match?(["1 " <> _what], users)
    capitalize(join_words(users)) <> if(one?, do: " still uses it.", else: " still use it.")
  end
end
