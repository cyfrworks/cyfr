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
  Nothing is filled in from it and nothing of it is stored; a reference
  that names no reagent, or does not resolve, opens the plain form. Aqua's
  page is the one that links here with a need (its Add key and Change
  key), so a form opened with one offers the way to Aqua.

  The create form makes an entry of whatever the person names, whether
  or not an entry is installed: a name, its kind (`API key` or `Bundle
  of fields`; an OAuth entry is made through the OAuth form), an optional
  label, its fields as `FIELD=value` lines under any name the person
  types, and where its material may go. What a need is offered is decided
  by its hosts against the entry's destination; the label only ranks an
  entry for a need of that provider and names the default an entry
  becomes.

  Every new entry names where its material may go — the destination's
  hosts, and optionally its scheme, port, methods and paths — and whether
  a reagent may read it. Neither is prefilled: the person types the
  destination, and disclosure is off until they turn it on
  (`PrismWeb.SystemLayer.destination_params/1`). Each entry's row shows
  where it goes and whether reagents may read it, and Change
  destination moves both through `vault.rebind`, which asks a fresh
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
  row names what uses it, `Used by <reagent>` for each standing allow
  that names it (`vault.list`'s `used_by`), with the caller it was given
  for when it is not every caller, named as a question's card names it
  (`PrismWeb.SystemLayer.Question.caller_words/2`), another person's key
  by the end of its id, or `Nothing uses it
  yet.`; when those answers cannot be read the page says so once above
  the rows and says neither. The programs and connections that read an entry by its name
  (a `vault:` header or environment value) are named on its row too, each
  as the Programs page names its kind.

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
  the record is confirmed, and the page makes the change then. A grant,
  which carries no typed secret, the page starts again itself.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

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
      |> assign(:pending_grant, nil)
      |> assign(:grant_at, nil)
      |> assign(:rotating, nil)
      |> assign(:need_hint, nil)
      |> assign(:from_aqua, false)
      |> assign(:loading, true)

    {:ok, socket}
  end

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
  # fields: its reference, reason, fields and hosts. A hint is no value
  # and no permission: nothing of it is filled in or stored, and the
  # vault learns no kind of API from it. A reference that does not
  # resolve, or names no reagent, hints nothing. A reference with no
  # version resolves to the newest version installed, as a run by that
  # name resolves it (`Compendium.inspect_entry/2`).
  defp need_hint(ctx, reference) do
    with {:ok, %{kind: "r"}} <- Prima.EntryRef.parse(reference),
         {:ok, %{"manifest" => stored, "entry_ref" => canonical}} <-
           Compendium.inspect_entry(ctx, reference),
         {:ok, %{name: name}} <- Prima.EntryRef.parse(canonical),
         {:ok, manifest} <- Prima.Manifest.decode_strict(stored),
         %{} = need <-
           manifest
           |> Prima.Manifest.Needs.from_manifest()
           |> Prima.Manifest.Needs.required_credential() do
      %{
        reference: canonical,
        name: name,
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

    {:noreply,
     assign(socket,
       show_add: shown,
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
    args =
      Map.merge(
        %{"provider" => String.trim(provider), "client_id" => String.trim(client_id)},
        client_secret(params)
      )

    case SystemLayer.call(socket, :set_client, "oauth.set_client", args, form: client_form()) do
      {:ok, _, socket} ->
        # A grant that was refused for want of this client is offered again:
        # a new entry's form opens again, a re-authorization is asked again.
        stored = args["provider"]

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
         |> put_flash(:info, client_stored(args["provider"], waited))}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, "Could not store: #{fmt(reason)}")}
    end
  end

  # The press carries the client the row showed, by its id: a client set
  # again since is another, and the owner removes nothing then.
  # The removal's yes or no: the operation's words and what its owner
  # reads it would take now; one the owner refuses asks nothing.
  def handle_event("ask_delete_client", %{"provider" => provider, "id" => id}, socket) do
    operation = "oauth.delete_client"
    %{title: title, sentence: sentence} = words = Sanctum.Catalog.words(operation)
    args = %{"provider" => provider, "id" => id}

    case Sanctum.Catalog.describe(socket.assigns.context, operation, args) do
      {:ok, %{details: details}} ->
        {:noreply,
         SystemLayer.ask(socket, %{
           title: "#{title} #{provider}?",
           sentence: Enum.join([sentence | facts(words, details)], " "),
           label: "Remove credentials",
           event: "delete_client",
           params: args
         })}

      {:error, reason} ->
        {:noreply, socket |> fetch_clients() |> put_flash(:error, fmt(reason))}
    end
  end

  def handle_event("delete_client", %{"provider" => provider, "id" => id} = args, socket) do
    case call_tool(socket, "oauth.delete_client", %{"provider" => provider, "id" => id}) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> fetch_clients()
         |> put_flash(:info, done(socket, "oauth.delete_client", args, answer))}

      {:error, reason} ->
        {:noreply, socket |> fetch_clients() |> put_flash(:error, fmt(reason))}
    end
  end

  # The entry is what the form names: its kind one the form makes, its
  # label the one typed, none when left empty.
  def handle_event("create", %{"name" => name, "fields" => fields_text} = params, socket) do
    with {:ok, kind} <- form_kind(params["kind"]),
         {:ok, fields} <- parse_fields(fields_text) do
      args =
        %{
          "name" => name,
          "kind" => kind,
          "fields" => fields,
          "destination" => SystemLayer.destination_params(params),
          "disclose" => SystemLayer.disclose_param(params)
        }
        |> Prima.MapUtil.put_present("provider_hint", String.trim(params["provider_hint"] || ""))

      case SystemLayer.call(socket, :create, "vault.create", args, form: create_form()) do
        {:ok, _, socket} ->
          {:noreply,
           socket
           |> fetch_entries()
           |> assign(show_add: nil)
           |> put_flash(:info, "Entry created.")}

        {:asked, socket} ->
          {:noreply, socket}

        {:error, reason, socket} ->
          {:noreply, put_flash(socket, :error, "Create failed: #{fmt(reason)}")}
      end
    else
      :not_a_kind ->
        {:noreply,
         unreadable(
           socket,
           :create,
           "Choose whether the entry is an API key or a bundle of fields"
         )}

      {:error, number} ->
        {:noreply,
         unreadable(
           socket,
           :create,
           bad_line(number, fields_placeholder(socket.assigns.need_hint))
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
    {:noreply, assign(socket, :rotating, if(socket.assigns.rotating == id, do: nil, else: id))}
  end

  def handle_event(
        "rotate",
        %{"entry_id" => id, "fields" => fields_text, "payload_rev" => rev},
        socket
      ) do
    with {:ok, fields} <- parse_fields(fields_text),
         {rev_int, ""} <- Integer.parse(rev) do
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
           |> put_flash(:info, "Material rotated.")}

        {:asked, socket} ->
          {:noreply, socket}

        {:error, reason, socket} ->
          {:noreply, put_flash(socket, :error, "Rotate failed: #{fmt(reason)}")}
      end
    else
      {:error, number} ->
        held =
          for %{id: ^id, field_names: [_ | _] = names} <- socket.assigns.entries, do: names

        example = fields_placeholder(%{fields: List.flatten(held)})
        {:noreply, unreadable(socket, {:rotate, id}, bad_line(number, example))}

      _ ->
        {:noreply, unreadable(socket, {:rotate, id}, "Rotate failed: bad payload revision")}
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
         |> put_flash(
           :error,
           "Not renamed: who reads this entry by its name could not be read. Try again shortly."
         )}

      %{id: ^id, readers: ^readers} ->
        rename(socket, id, name)

      _changed_or_unopened ->
        {:noreply,
         socket
         |> assign(:renaming, %{id: id, readers: readers})
         |> put_flash(
           :error,
           "Not renamed: who reads this entry changed. Check the list and save again."
         )}
    end
  end

  # The default a grant suggests for the entry's provider. It binds nothing.
  def handle_event("set_default", %{"id" => id, "provider" => provider}, socket) do
    case call_tool(socket, "vault.set_default", %{"provider_hint" => provider, "entry_id" => id}) do
      {:ok, _} ->
        {:noreply,
         socket |> fetch_entries() |> put_flash(:info, "Now the default for #{provider}.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Not made the default: #{fmt(reason)}")}
    end
  end

  # Revoke and delete are asked with what the vault reads they take now
  # (`Sanctum.Vault.impact/3`, through the operation's describe), in the
  # operation's own words, and say what the vault answers they took.
  def handle_event("ask_revoke", %{"id" => id}, socket),
    do: {:noreply, ask_effect(socket, "vault.revoke", id, "revoke", "Revoke entry")}

  def handle_event("ask_delete", %{"id" => id}, socket),
    do: {:noreply, ask_effect(socket, "vault.delete", id, "delete", "Delete entry")}

  def handle_event(act, %{"id" => id}, socket) when act in ["revoke", "delete"] do
    args = %{"id" => id}
    operation = Prima.OperationName.name("vault", act)

    case call_tool(socket, operation, args) do
      {:ok, answer} ->
        {:noreply,
         socket
         |> fetch_entries()
         |> fetch_shares()
         |> put_flash(:info, done(socket, operation, args, answer))}

      {:error, reason} ->
        {:noreply, socket |> fetch_entries() |> put_flash(:error, fmt(reason))}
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
        {:noreply, put_flash(socket, :error, @chats_unread)}

      true ->
        case Share.audience(chosen, socket.assigns.threads) do
          {:ok, audience} ->
            args = Map.merge(audience, %{"share_id" => id, "expected" => expected})
            share_call(socket, {:share_audience, id}, "share.set_audience", args)

          {:error, sentence} ->
            {:noreply, put_flash(socket, :error, sentence)}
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
        {:noreply, put_flash(socket, :error, sentence)}
    end
  end

  def handle_event("share_caps", %{"share_id" => _id}, socket),
    do:
      {:noreply,
       put_flash(socket, :error, "Name both daily caps: a number, or empty for no limit.")}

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
  def system_layer_report("share-" <> _entry_id, :confirmed, socket),
    do: {:noreply, socket |> fetch_shares() |> put_flash(:info, "Shared.")}

  def system_layer_report("share-" <> _entry_id, _outcome, socket), do: {:noreply, socket}

  # A question's card answered on any of the person's screens may have let
  # a reagent use an entry: what uses each is read again. The row's forms
  # keep what is typed in them (`phx-update="ignore"`).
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
         |> assign(pending_grant: url, grant_at: at, show_add: nil, client_needed: nil)}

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
        {:noreply, put_flash(socket, :error, "Authorization failed: #{fmt(reason)}")}
    end
  end

  defp rebind(socket, %{"id" => id} = args) do
    case SystemLayer.call(socket, {:rebind, id}, "vault.rebind", args) do
      {:ok, _result, socket} ->
        {:noreply,
         socket
         |> fetch_entries()
         |> assign(:rebinding, nil)
         |> put_flash(:info, "Destination changed.")}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, "Not changed: #{fmt(reason)}")}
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

  # The forms that carry typed material, each kept as typed by the browser
  # (`phx-update="ignore"`) so it can be submitted again once its
  # confirmation is given.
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
  # than kept for a later submit to spend. The form's error is shown, and a
  # cancel that fails, which still drops the secret, is said in the same
  # message: the record ends at its expiry.
  defp unreadable(socket, tag, message) do
    case SystemLayer.release(socket, tag, :form_unreadable) do
      {:cancel_failed, socket} ->
        put_flash(
          socket,
          :error,
          message <> ". The approval could not be withdrawn; it ends when it expires."
        )

      {_released_or_none, socket} ->
        put_flash(socket, :error, message)
    end
  end

  # A line that does not read is named by its number, never its content: a
  # value pasted without its name would otherwise be shown back. The
  # example is the field the form asks for, as its box shows it.
  defp bad_line(number, example) do
    "Line #{number} needs a name in front of the value: type the name, an equals sign, " <>
      "then the value (#{example})"
  end

  defp client_form, do: "vault-client-form"

  # The athanor's entries and its default per provider, read together.
  defp fetch_entries(socket) do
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
  defp share_sheet(%{assigns: %{threads: :unread}} = socket, _entry),
    do: put_flash(socket, :error, @chats_unread)

  defp share_sheet(socket, entry) do
    SystemLayer.show(SystemLayer.layer_id(), Share.prompt(entry, socket.assigns.threads))
    socket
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
        {:noreply,
         socket
         |> fetch_shares()
         |> put_flash(:info, share_done(socket, tag, operation, args, answer))}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        socket = socket |> fetch_shares() |> put_flash(:error, "Not saved: #{fmt(reason)}")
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
        named = share_name(share, shares, entries, threads)

        %{title: title, sentence: sentence} = Sanctum.Catalog.words("share.revoke")

        SystemLayer.ask(socket, %{
          title: "#{title} of #{named}?",
          sentence: sentence,
          label: "Revoke share",
          event: "share_revoke",
          params: %{"id" => id, "audience" => share.audience, "thread_id" => share.thread_id}
        })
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

  # The yes or no of a revoke or a delete: the operation's words, the
  # facts its owner reads it would take now, and the programs and
  # connections that read the entry, read from their lists as it is asked.
  # A read the owner refuses asks nothing and says why.
  defp ask_effect(socket, operation, id, event, label) do
    socket = fetch_used_by(socket)
    entry = Enum.find(socket.assigns.entries, &(&1.id == id))
    %{title: title, sentence: sentence} = words = Sanctum.Catalog.words(operation)

    case Sanctum.Catalog.describe(socket.assigns.context, operation, %{"id" => id}) do
      {:ok, %{details: details}} ->
        SystemLayer.ask(socket, %{
          title: "#{title} #{entry_name(entry)}?",
          sentence:
            Enum.join(
              [sentence | facts(words, Map.delete(details, "entry"))] ++
                readers_fact(entry, socket.assigns.used_by),
              " "
            ),
          label: label,
          event: event,
          params: %{"id" => id}
        })

      {:error, reason} ->
        put_flash(socket, :error, fmt(reason))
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

  # Each fact the operation's words label, as "Label: value.", what was
  # acted on first; a list is joined.
  @fact_order ~w(entry shared provider client_id offered_to shares direction from to line visits affected value)

  defp facts(words, details) do
    labels = Map.get(words, :labels, %{})

    for {field, label} <- Enum.sort_by(labels, &fact_rank/1), Map.has_key?(details, field) do
      "#{label}: #{fact(details[field])}."
    end
  end

  defp fact_rank({field, _label}),
    do: {Enum.find_index(@fact_order, &(&1 == field)) || length(@fact_order), field}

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
         |> put_flash(:info, "Renamed.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Not renamed: #{fmt(reason)}")}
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
  defp client_secret(%{"public_client" => "true"}), do: %{"client_secret" => nil}

  defp client_secret(params) do
    case blank_to_nil(params["client_secret"]) do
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
  # whatever precedes it, spaces inside included, and is never empty.
  defp parse_fields(text) when is_binary(text) do
    text
    |> split_lines()
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {line, number}, {:ok, acc} ->
      with [key, value] <- String.split(line, "=", parts: 2),
           key when key != "" <- String.trim(key) do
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
  # for under Endpoints, closed until they are needed.
  defp fmt(reason) do
    case error_message(reason) do
      "endpoints_required" <> _params ->
        "CYFR does not know this provider's addresses. Open Endpoints in the form and fill in " <>
          "its Authorize URL and Token URL."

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

  defp status_class("active"), do: "text-emerald-500"
  defp status_class("needs_reauth"), do: "text-amber-500"
  defp status_class(_), do: "text-red-500"

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <.page_header title="Vault">
        <:actions>
          <.button variant="ghost" phx-click="show_add" phx-value-mode="oauth">
            Authorize OAuth
          </.button>
          <.button phx-click="show_add" phx-value-mode="fields">
            Add entry
          </.button>
        </:actions>
      </.page_header>

      <!-- Add: sealed fields -->
      <.card :if={@show_add == "fields"}>
        <%!-- Aqua's Add key and Change key open the form with a need; the
              page tracks no history, so the link says where it goes. --%>
        <.link
          :if={@from_aqua}
          navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/aqua")}
          data-test="go-to-aqua"
          class="mb-4 inline-block text-sm text-blue-400 hover:underline"
        >
          Go to Aqua
        </.link>
        <form
          id={create_form()}
          phx-update="ignore"
          phx-submit="create"
          class="space-y-4"
        >
          <p :if={@need_hint} class="text-sm text-gray-300" data-test="need-hint">
            {@need_hint.reference} asks for a key{if @need_hint.reason, do: ": " <> @need_hint.reason}
          </p>
          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Name</label>
              <.input
                name="name"
                required
                placeholder={if @need_hint, do: "My #{@need_hint.name} key", else: "My xAI key"}
              />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Kind</label>
              <select
                name="kind"
                required
                class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary"
              >
                <option :for={{kind, words} <- form_kinds()} value={kind}>{words}</option>
              </select>
            </div>
          </div>
          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">Label (optional)</label>
            <input
              type="text"
              name="provider_hint"
              placeholder="example.com"
              class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary placeholder-gray-500 focus:border-blue-500 focus:ring-1 focus:ring-blue-500"
            />
          </div>
          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">
              Fields — one FIELD=value per line, sealed at rest
            </label>
            <.textarea
              name="fields"
              rows="4"
              required
              placeholder={fields_placeholder(@need_hint)}
              class="font-mono"
            />
            <p
              :if={@need_hint && @need_hint.fields != []}
              class="mt-1 text-xs text-gray-400"
              data-test="need-hint"
            >
              It reads the {if match?([_], @need_hint.fields), do: "field", else: "fields"} {Enum.join(
                @need_hint.fields,
                ", "
              )}.
            </p>
          </div>
          <.destination_inputs prefix="create" share hosts={@need_hint && @need_hint.hosts} />
          <.button type="submit">Create entry</.button>
        </form>
      </.card>

      <!-- Add: OAuth grant, and its answer under Start authorization -->
      <.card :if={@show_add == "oauth" or (@grant_at == :new and @pending_grant != nil)}>
        <.grant_answer
          :if={@show_add != "oauth"}
          at="new"
          pending_grant={@pending_grant}
          redirect_uri={@redirect_uri}
        />
        <form :if={@show_add == "oauth"} phx-submit="authorize_new" class="space-y-4">
          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Name</label>
              <.input name="name" required placeholder="My Google" />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Provider</label>
              <.input name="provider" required list="vault-oauth-presets" placeholder="google" />
              <datalist id="vault-oauth-presets">
                <option :for={preset <- @presets} value={preset}></option>
              </datalist>
            </div>
          </div>
          <div>
            <label class="block text-xs text-gray-500 uppercase mb-1">
              Scopes — one per line
            </label>
            <.textarea name="scopes" rows="2" class="font-mono" />
          </div>
          <details>
            <summary class="text-xs text-gray-500 cursor-pointer" data-test="oauth-endpoints">
              {endpoints_words(@presets)}
            </summary>
            <div class="grid grid-cols-2 gap-4 mt-2">
              <div>
                <label class="block text-xs text-gray-500 uppercase mb-1">Authorize URL</label>
                <.input name="authorize_url" placeholder="https://…" />
              </div>
              <div>
                <label class="block text-xs text-gray-500 uppercase mb-1">Token URL</label>
                <.input name="token_url" placeholder="https://…" />
              </div>
            </div>
          </details>
          <.destination_inputs prefix="oauth" />
          <p class="text-xs text-gray-500">
            An OAuth entry is authorized through the provider's OAuth client, set under OAuth
            client credentials below.
          </p>
          <.button type="submit">Start authorization</.button>
          <.grant_answer
            :if={@grant_at == :new}
            at="new"
            client_needed={@client_needed}
            redirect_uri={@redirect_uri}
          />
        </form>
      </.card>

      <!-- Entries list -->
      <.card>
        <div :if={@loading} class="py-8 text-center text-gray-500">Loading...</div>
        <p
          :if={!@loading && @entries_error}
          role="alert"
          class="py-4 text-sm text-red-400"
          data-test="entries-unread"
        >
          Your entries could not be read: {@entries_error}
        </p>
        <div :if={!@loading && is_nil(@entries_error) && @entries == []} class="py-8">
          <.empty_state message="No vault entries yet" />
        </div>
        <p
          :if={!@loading && uses_unread?(@entries)}
          role="alert"
          class="mb-2 text-sm text-amber-400"
          data-test="entry-uses-unread"
        >
          What uses these entries could not be read right now.
        </p>
        <.table :if={!@loading && @entries != []} id="vault-entries" rows={@entries}>
          <:col :let={entry} label="Name">
            <div class="space-y-1" data-test="entry-name" data-id={entry.id}>
              <span :if={!renaming?(@renaming, entry)} class="font-medium">{entry.name}</span>
              <form
                :if={renaming?(@renaming, entry)}
                id={"vault-rename-form-" <> entry.id}
                phx-update="ignore"
                phx-submit="rename"
                class="flex items-center gap-2"
                data-test="rename-form"
              >
                <input type="hidden" name="entry_id" value={entry.id} />
                <.input name="name" required value={entry.name} />
                <.button type="submit">Save</.button>
                <.button
                  type="button"
                  variant="ghost"
                  phx-click="show_rename"
                  phx-value-id={entry.id}
                >
                  Cancel
                </.button>
              </form>
              <div
                :if={renaming?(@renaming, entry) and @renaming.readers not in [[], :unread]}
                class="text-xs text-amber-400/90"
                data-test="rename-readers"
              >
                {rename_readers(@renaming.readers)}
              </div>
              <div
                :if={renaming?(@renaming, entry) and @renaming.readers == :unread}
                role="alert"
                class="text-xs text-amber-400/90"
                data-test="rename-readers-unread"
              >
                {readers_unread()}
              </div>
              <form
                :if={@rotating == entry.id and entry.status != "revoked"}
                id={rotate_form(entry.id)}
                phx-update="ignore"
                phx-submit="rotate"
                class="space-y-2 whitespace-normal pt-1"
              >
                <input type="hidden" name="entry_id" value={entry.id} />
                <input type="hidden" name="payload_rev" value={entry.payload_rev} />
                <label class="block text-xs text-gray-500 mb-1">
                  New material for {entry.name} — every field, one FIELD=value per line
                  ({Enum.join(entry.field_names || [], ", ")})
                </label>
                <.textarea
                  name="fields"
                  rows="3"
                  required
                  phx-mounted={JS.focus()}
                  class="min-w-64 font-mono"
                />
                <p class="text-xs text-gray-500">
                  Rotation replaces material only — what uses this entry goes on using it.
                </p>
                <.button type="submit">Rotate material</.button>
              </form>
              <div class="text-xs text-gray-500 font-mono break-all">{entry.id}</div>
              <div
                :for={use <- entry.used_by || []}
                class="text-xs text-gray-400"
                data-test="entry-use"
              >
                Used by {use_words(use, @caller_names)}
              </div>
              <div :if={entry.used_by == []} class="text-xs text-gray-500" data-test="entry-unused">
                Nothing uses it yet.
              </div>
              <div
                :if={readers_named(@used_by, entry.name) not in [[], :unread]}
                class="text-xs text-amber-400/90"
              >
                {used_by_line(readers_named(@used_by, entry.name))}
              </div>
              <div
                :if={readers_named(@used_by, entry.name) == :unread}
                class="text-xs text-amber-400/90"
                data-test="entry-readers-unread"
              >
                {readers_unknown()}
              </div>
            </div>
          </:col>
          <:col :let={entry} label="Kind">
            <span class="font-mono text-xs">{entry.kind}</span>
            <span :if={entry.provider_hint not in [nil, ""]} class="text-xs text-gray-500">
              · {entry.provider_hint}
            </span>
            <div
              :if={default?(@defaults, entry.provider_hint, %{vault_entry_id: entry.id})}
              class="text-xs text-emerald-400"
              data-test="entry-default"
            >
              default for {entry.provider_hint}
            </div>
            <.button
              :if={
                entry.status == "active" and entry.provider_hint not in [nil, ""] and
                  not default?(@defaults, entry.provider_hint, %{vault_entry_id: entry.id})
              }
              variant="ghost"
              phx-click="set_default"
              phx-value-id={entry.id}
              phx-value-provider={entry.provider_hint}
              data-test="entry-make-default"
            >
              Make default
            </.button>
          </:col>
          <:col :let={entry} label="Holds">
            <span class="font-mono text-xs text-gray-400">
              {Enum.join(entry.field_names || [], ", ")}
            </span>
            <span :if={entry.kind == "oauth"} class="text-xs text-gray-500">
              {Enum.join(entry.oauth_scopes || [], " ")}
            </span>
          </:col>
          <:col :let={entry} label="Goes to">
            <div class="font-mono text-xs break-all" data-test="entry-destination">
              {destination_line(entry.destination)}
            </div>
            <div
              class="text-xs text-gray-500"
              data-test="entry-disclosure"
            >
              {if entry.attach_only == false,
                do: "disclosed: reagents read it",
                else:
                  "attach-only: never handed to a reagent; CYFR attaches it to requests " <>
                    "bound for its destination"}
            </div>
          </:col>
          <:col :let={entry} label="Status">
            <span
              class={["text-xs font-medium", status_class(entry.status)]}
              data-test="entry-status"
            >
              {status_label(entry)}
            </span>
          </:col>
          <:col :let={entry} label="Actions">
            <.grant_answer
              :if={@grant_at == entry.id}
              at={entry.id}
              pending_grant={@pending_grant}
              client_needed={@client_needed}
              redirect_uri={@redirect_uri}
            />
            <div class="flex flex-wrap gap-1">
              <.button
                :if={@own and Share.shareable?(entry)}
                variant="ghost"
                phx-click="share"
                phx-value-id={entry.id}
                data-test="entry-share"
              >
                Share
              </.button>
              <.button
                :if={entry.kind != "oauth" and entry.status != "revoked"}
                variant="ghost"
                phx-click="show_rotate"
                phx-value-id={entry.id}
              >
                Rotate
              </.button>
              <.button
                :if={entry.kind == "oauth" and entry.status != "revoked"}
                variant="ghost"
                phx-click="reauthorize"
                phx-value-id={entry.id}
              >
                Re-authorize
              </.button>
              <.button
                :if={entry.status != "revoked"}
                variant="ghost"
                phx-click="show_rename"
                phx-value-id={entry.id}
                data-test="entry-rename"
              >
                Rename
              </.button>
              <.button
                :if={entry.status != "revoked"}
                variant="ghost"
                phx-click="show_rebind"
                phx-value-id={entry.id}
                data-test="entry-rebind"
              >
                Change destination
              </.button>
              <.button
                :if={entry.status != "revoked"}
                variant="ghost"
                phx-click="ask_revoke"
                phx-value-id={entry.id}
              >
                Revoke
              </.button>
              <.button
                variant="ghost"
                phx-click="ask_delete"
                phx-value-id={entry.id}
              >
                Delete
              </.button>
            </div>
          </:col>
        </.table>
      </.card>

      <.card :if={@own}>
        <section data-test="shared-by-you" class="space-y-2">
          <h3 class="text-sm font-medium text-gray-400">Shared by you</h3>
          <p class="text-xs text-gray-500">
            Keys and tinctures of yours that others on this CYFR may use. No one sees a key but
            whoever runs the machine this CYFR runs on: CYFR attaches it to their requests bound
            for its destination. Today's use counts everyone's requests; a day ends at midnight
            UTC. An empty cap is no limit, and 0 admits no use.
          </p>
          <p
            :if={@shares_error}
            role="alert"
            class="text-xs text-red-400"
            data-test="shared-by-you-unread"
          >
            Your shares could not be read: {@shares_error}
          </p>
          <p
            :if={@threads == :unread}
            role="alert"
            class="text-xs text-red-400"
            data-test="chats-unread"
          >
            {chats_unread()}
          </p>
          <div
            :if={!@loading && is_nil(@shares_error) && @shares == []}
            class="text-xs text-gray-500"
            data-test="shared-by-you-none"
          >
            You share no key or tincture.
          </div>
          <ul :if={@shares != []} class="divide-y divide-gray-800">
            <li
              :for={share <- @shares}
              class="space-y-2 py-2 text-sm"
              data-test="shared-by-you-row"
              data-id={share.id}
              data-status={share.status}
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <span data-test="share-line">{share_line(share, @shares, @entries, @threads)}</span>
                <.button
                  :if={share.status == "active"}
                  variant="ghost"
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
                  class="flex max-w-full items-end gap-2"
                  data-test="share-audience-form"
                >
                  <input type="hidden" name="share_id" value={share.id} />
                  <input type="hidden" name="expected_audience" value={share.audience} />
                  <input type="hidden" name="expected_thread_id" value={share.thread_id || ""} />
                  <label class="block min-w-0 text-xs text-gray-500">
                    Shared with
                    <select
                      name="audience"
                      class="mt-1 block max-w-full rounded-lg bg-gray-800 border border-gray-700 px-2 py-1 text-sm text-text-primary"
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
                  </label>
                  <.button type="submit" variant="ghost" data-test="share-audience-save">
                    Change
                  </.button>
                </form>
                <form
                  id={"share-caps-" <> share.id}
                  phx-submit="share_caps"
                  class="flex items-end gap-2"
                  data-test="share-caps-form"
                >
                  <input type="hidden" name="share_id" value={share.id} />
                  <label class="block text-xs text-gray-500">
                    Each person, per day
                    <input
                      type="number"
                      name="person_daily"
                      min="0"
                      step="1"
                      value={cap_input(share.person_daily)}
                      class="mt-1 block w-28 rounded-md border border-gray-600 bg-transparent px-2 py-1 text-sm"
                    />
                  </label>
                  <label class="block text-xs text-gray-500">
                    Everyone together, per day
                    <input
                      type="number"
                      name="total_daily"
                      min="0"
                      step="1"
                      value={cap_input(share.total_daily)}
                      class="mt-1 block w-28 rounded-md border border-gray-600 bg-transparent px-2 py-1 text-sm"
                    />
                  </label>
                  <.button type="submit" variant="ghost" data-test="share-caps-save">
                    Save caps
                  </.button>
                </form>
              </div>
            </li>
          </ul>
        </section>
      </.card>

      <.card :if={@own}>
        <section data-test="shared-with-you" class="space-y-2">
          <h3 class="text-sm font-medium text-gray-400">Shared with you</h3>
          <p class="text-xs text-gray-500">
            Keys others on this CYFR share with you, which you may use in what you run. You
            never see a key: CYFR attaches it to your requests bound for its destination. Your use today
            counts your own requests alone.
          </p>
          <p
            :if={@shared_with_you_error}
            role="alert"
            class="text-xs text-red-400"
            data-test="shared-with-you-unread"
          >
            What is shared with you could not be read: {@shared_with_you_error}
          </p>
          <div
            :if={!@loading && is_nil(@shared_with_you_error) && @shared_with_you == []}
            class="text-xs text-gray-500"
            data-test="shared-with-you-none"
          >
            No one shares a key with you.
          </div>
          <ul :if={@shared_with_you != []} class="divide-y divide-gray-800">
            <li
              :for={offer <- @shared_with_you}
              class="space-y-1 py-2 text-sm"
              data-test="shared-with-you-row"
              data-id={offer.id}
            >
              <div>
                <span class="font-medium">{shared_provider(offer)}</span>
                <span class="text-xs text-gray-500">· {offer.kind}</span>
              </div>
              <div class="font-mono text-xs" data-test="shared-destination">
                {destination_line(offer.destination)}
              </div>
              <div class="text-xs text-gray-400" data-test="shared-by">Shared by {offer.owner}</div>
              <div class="text-xs text-gray-500" data-test="shared-use">
                Your use: {used_today(offer.used_today)}
              </div>
            </li>
          </ul>
        </section>
      </.card>

      <!-- Rebind form: where an entry may go, and whether reagents read it -->
      <.card :if={rebound(@entries, @rebinding)}>
        <% entry = rebound(@entries, @rebinding) %>
        <form
          id={"vault-rebind-form-" <> entry.id}
          phx-update="ignore"
          phx-submit="rebind"
          class="space-y-4"
          data-test="rebind-form"
        >
          <input type="hidden" name="entry_id" value={entry.id} />
          <p class="text-sm">
            Where {entry.name} may go. A use it no longer fits asks again after the change.
          </p>
          <.destination_inputs
            prefix="rebind"
            share={entry.kind in Prima.CredentialKinds.shareable()}
            destination={entry.destination}
            disclosed={entry.attach_only == false}
          />
          <.button type="submit">Change destination</.button>
        </form>
      </.card>

      <!-- OAuth client credentials: the operator's app per provider -->
      <.card>
        <div class="flex items-center justify-between mb-2">
          <h3 class="text-sm font-medium text-gray-400">OAuth client credentials</h3>
          <.button variant="ghost" phx-click="show_add" phx-value-mode="client">
            {if @show_add == "client", do: "Cancel", else: "Set client"}
          </.button>
        </div>
        <p class="text-xs text-gray-500 mb-3">
          The OAuth app (client id and secret) an OAuth vault entry is authorized through, one
          per provider. Stored sealed in this athanor; only the provider name is ever shown.
        </p>
        <p :if={@redirect_uri} class="text-xs text-gray-500 mb-3" data-test="client-redirect-uri">
          Register this return address with the provider's OAuth app:
          <span class="font-mono text-gray-300">{@redirect_uri}</span>
          <span :if={is_nil(Sanctum.browser_address(@context.instance))}>
            CYFR has no browser address, so the provider returns to this address on the machine
            that runs CYFR, and connecting finishes only in a browser on that machine.
          </span>
        </p>

        <form
          :if={@show_add == "client"}
          id={client_form()}
          phx-update="ignore"
          phx-submit="set_client"
          class="space-y-3 mb-4"
        >
          <div class="grid grid-cols-3 gap-3">
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Provider</label>
              <.input
                name="provider"
                required
                placeholder="google"
                value={@client_provider}
                list="vault-oauth-presets"
              />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Client id</label>
              <.input name="client_id" required placeholder="…apps.googleusercontent.com" />
            </div>
            <div>
              <label class="block text-xs text-gray-500 uppercase mb-1">Client secret</label>
              <.input id="vault-client-secret" name="client_secret" type="password" required />
            </div>
          </div>
          <%!-- The secret is required until the public choice, which takes the
               requirement off and puts it back when unticked: the form's own
               markup decides, the owner refuses an empty one all the same. --%>
          <label class="flex items-center gap-2 text-xs text-gray-400">
            <input
              type="checkbox"
              name="public_client"
              value="true"
              data-test="client-public"
              phx-click={JS.toggle_attribute({"required", "required"}, to: "#vault-client-secret")}
            /> A public client: it has no secret, and any stored secret is removed
          </label>
          <.button type="submit">Store client credentials</.button>
        </form>

        <p :if={@clients_error} role="alert" class="text-xs text-red-400" data-test="clients-unread">
          The sign-in apps could not be read: {@clients_error}
        </p>
        <div :if={is_nil(@clients_error) && @clients == []} class="text-xs text-gray-500">
          No client credentials stored.
        </div>
        <ul :if={@clients != []} class="divide-y divide-gray-800">
          <li
            :for={c <- @clients}
            class="flex items-center justify-between py-2 text-sm"
          >
            <span>
              <span class="font-medium text-gray-200">{c[:provider]}</span>
              <span class="ml-2 text-xs text-gray-500" data-test="client-set-by">
                set by {set_by(@context, c[:created_by])}
              </span>
            </span>
            <.button
              variant="ghost"
              phx-click="ask_delete_client"
              phx-value-provider={c[:provider]}
              phx-value-id={c[:id]}
            >
              Remove
            </.button>
          </li>
        </ul>
      </.card>

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  # A grant's answer, where it was asked: the provider's consent to open,
  # or a refusal for want of an OAuth client with the way to set one.
  attr :at, :string, required: true
  attr :pending_grant, :string, default: nil
  attr :client_needed, :map, default: nil
  attr :redirect_uri, :string, default: nil

  defp grant_answer(assigns) do
    ~H"""
    <div :if={@pending_grant} class="mt-3 space-y-2" data-test="oauth-pending" data-at={@at}>
      <p class="text-sm">
        Continue in your browser to finish authorizing. This page updates when the
        provider redirects back.
      </p>
      <div class="flex items-center gap-3">
        <a
          href={@pending_grant}
          target="_blank"
          rel="noopener noreferrer"
          class="inline-flex items-center rounded-md bg-indigo-600 px-3 py-2 text-sm font-semibold text-white hover:bg-indigo-500"
        >
          Open provider consent
        </a>
        <.button type="button" variant="ghost" phx-click="dismiss_grant">Dismiss</.button>
      </div>
    </div>
    <div
      :if={@client_needed}
      role="alert"
      class="mt-3 space-y-2 text-sm"
      data-test="oauth-client-needed"
      data-at={@at}
    >
      <p>
        No OAuth client is set for {@client_needed.provider}. Create one in {@client_needed.provider}'s developer console, register this return address with it,
        then set its client id and secret here.
      </p>
      <p :if={@redirect_uri} class="font-mono text-xs break-all" data-test="oauth-redirect-uri">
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

  # The destination and disclosure an entry names, asked of the person: a
  # new entry's prefilled with nothing and disclosure off until it is
  # turned on; a rebind's with what the entry holds. Methods and paths are
  # what sharing needs (`shareable?/1`), so a kind that can be shared asks
  # them as that.
  attr :prefix, :string, required: true
  attr :share, :boolean, default: false
  attr :destination, :map, default: %{}
  attr :disclosed, :boolean, default: false
  # A need's hosts, hinted beside the empty hosts field (`need_hint/2`).
  attr :hosts, :list, default: nil

  defp destination_inputs(assigns) do
    assigns =
      assign(assigns,
        to: if(is_map(assigns.destination), do: assigns.destination, else: %{}),
        extra: if(assigns.share, do: " — needed to share it", else: " (optional)")
      )

    ~H"""
    <fieldset class="space-y-2" data-test={"#{@prefix}-destination"}>
      <legend class="text-xs text-gray-500 uppercase">Where its material may go</legend>
      <div>
        <label class="block text-xs text-gray-500 mb-1">
          Hosts — for example api.example.com, or *.example.com
        </label>
        <.input
          name="destination_hosts"
          required
          placeholder={hosts_placeholder(@hosts)}
          value={Enum.join(Map.get(@to, "hosts", []), " ")}
        />
        <p :if={@hosts not in [nil, []]} class="mt-1 text-xs text-gray-400" data-test="need-hint">
          The reagent sends the key to {Enum.join(@hosts, ", ")}: type that here.
        </p>
      </div>
      <div class="grid grid-cols-2 gap-4">
        <div>
          <label class="block text-xs text-gray-500 mb-1">Scheme</label>
          <select
            name="destination_scheme"
            class="w-full rounded-lg bg-gray-800 border border-gray-700 px-4 py-2 text-sm text-text-primary"
          >
            <option value="https">https</option>
            <option value="http" selected={Map.get(@to, "scheme") == "http"}>http</option>
          </select>
        </div>
        <div>
          <label class="block text-xs text-gray-500 mb-1">Port (optional)</label>
          <.input name="destination_port" placeholder="443" value={Map.get(@to, "port")} />
        </div>
      </div>
      <div class="grid grid-cols-2 gap-4">
        <div>
          <label class="block text-xs text-gray-500 mb-1">Methods{@extra}</label>
          <.input
            name="destination_methods"
            placeholder="GET POST"
            value={Enum.join(Map.get(@to, "methods", []), " ")}
          />
        </div>
        <div>
          <label class="block text-xs text-gray-500 mb-1">Path prefixes{@extra}</label>
          <.input
            name="destination_paths"
            placeholder="/v1/"
            value={Enum.join(Map.get(@to, "paths", []), " ")}
          />
        </div>
      </div>
      <label class="flex items-start gap-2 text-sm">
        <input
          type="checkbox"
          name="disclose"
          value="true"
          checked={@disclosed}
          data-test={"#{@prefix}-disclose"}
        />
        <span>
          Let reagents read the value itself. Left off, the value is never handed to a
          reagent: CYFR attaches it to requests bound for the entry's destination, and a
          reagent asking for it is refused.
        </span>
      </label>
    </fieldset>
    """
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

  # The entry whose destination is being changed; one revoked meanwhile has
  # no form left open.
  defp rebound(entries, id), do: Enum.find(entries, &(&1.id == id and &1.status != "revoked"))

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

  defp used_by_line(readers), do: "used by " <> readers_words(readers)

  # An entry as its ask names it: by its name, or as "this entry" once it
  # left the list.
  defp entry_name(%{name: name}) when is_binary(name), do: name
  defp entry_name(_gone), do: "this entry"

  # The programs and connections that read the entry by its name, as their
  # own lists name them: the vault does not hold them, so this page reads
  # them beside the vault's facts.
  defp readers_fact(entry, used_by) do
    case readers_named(used_by, entry_name(entry)) do
      :unread -> [readers_unknown()]
      [] -> []
      [_one] = readers -> [capitalize(readers_words(readers)) <> " reads it by its name."]
      readers -> [capitalize(readers_words(readers)) <> " read it by its name."]
    end
  end
end
