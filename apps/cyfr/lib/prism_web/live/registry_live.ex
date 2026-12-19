# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.RegistryLive do
  @moduledoc """
  Lists entries you've published to cyfr.run and lets you manage them
  (deprecate, yank). Unlike `CompendiumLive`, the Compendium — which shows
  the entries *installed locally* on this machine — this view is strictly
  the remote namespace state owned by the current user.

  Sources:
    * The person's name at the registry, as this CYFR recorded it — `registry.whoami`.
    * The namespaces whose push tokens this CYFR holds — `registry.whoami`,
      which also names a stored token that does not open. The page says the
      person's name and the tokens held as two facts, and manages only a
      namespace a token is held for.

  For each owned namespace we call `entry.discover` (which hits
  `/v1/entries?namespace=<slug>` on cyfr.run) and merge results into a
  single flat list, keyed by `{namespace, kind, name, version}`, the kind
  as its letter.

  The person's registry acts here are each a request a passkey of their
  account signs (`registry.sync`, `registry.claim_publisher`,
  `registry.verify_publisher`, `registry.appeal`); no identity provider
  is asked. The action answers
  the request to sign, and the page opens the account pages with it in a
  new tab (`system_layer:hop`), so this page stays; the answer returns to
  the sign-in page in that tab, which completes the act and says what it
  did (`PrismWeb.LoginLive`). In the CYFR app that tab cannot finish: the
  answer comes back to the app's own address under the app's own session,
  which the person's browser has neither of. So the app offers none of
  these acts (Get a push token, Claim, Verify, Appeal) and says, before
  any press and in one sentence, where they are signed: with a passkey in
  a browser at this CYFR's browser address, or, where it has none, that
  `cyfr access` gives it one (`signed_in_a_browser/1`, which Reports says
  too). The push tokens it stores are announced
  (`Cyfr.Bus.Entries`), and this page reads what is held again. A claim is
  listed by nothing this CYFR or the registry answers, so the page cannot
  show its DNS record: the same claim made again answers it again.

  A namespace's push tokens and members are managed under the push token
  this CYFR holds for it (`registry.tokens_*`, `registry.members_*`).
  Issuing a token needs a fresh confirmation, asked through the system
  layer and repeated from `system_layer_repeat/4`, so it is the one change
  sent on the page's process, where the layer holds what it asked; its
  secret is shown once. A revoke and a removal are asked before they are
  sent.

  The registry is read, and every other change sent, off the page's
  process (`start_async/4`): a registry request has no total deadline, a
  read is one per namespace, and the browser gives up on an event it
  waits on for 30 seconds. A change is sent once, its button says so
  until the registry answers, and it runs to its end if the person
  leaves (`PrismWeb.Ops.run_to_end/2`); a read in flight is replaced by
  the next.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  alias Phoenix.LiveView.JS
  alias PrismWeb.SystemLayer
  require Logger

  @impl true
  def mount(_params, _session, socket) do
    # Render instantly with the sidebar highlighted + a spinner in the main
    # panel; the registry's answer (`load_registry/1`) flips `:loading` to
    # false and fills `:entries`.
    if connected?(socket) do
      actor = Sanctum.Context.actor(socket.assigns[:context])
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
    end

    socket =
      socket
      |> assign(:page_title, "My Registry")
      |> assign(:active_nav, "registry")
      |> assign(:namespaces, [])
      |> assign(:name, nil)
      |> assign(:held, nil)
      |> assign(:in_app, PrismWeb.DeviceUnlockController.shell?(socket.assigns[:context]))
      |> assign(:damaged, [])
      |> assign(:manage_closed, nil)
      |> assign(:entries, [])
      |> assign(:loading, true)
      |> assign(:error, nil)
      |> assign(:deprecate_pending, nil)
      |> assign(:yank_pending, nil)
      # What the open Deprecate or Yank sheet says of its refusal, inside
      # itself: a page's flash stands behind an open sheet.
      |> assign(:sheet_error, nil)
      # What a change is sent for (a reference, a token id, a member's
      # handle), until the registry answers.
      |> assign(:acting, nil)
      |> assign(:terms, nil)
      |> assign(:managing, nil)
      # A token just issued, its secret shown once: it stays until the
      # person puts it away, whatever is read or managed meanwhile.
      |> assign(:issued, nil)
      |> assign_managed_idle()
      |> assign_appeal_idle()

    {:ok, if(connected?(socket), do: load_registry(socket), else: socket)}
  end

  # The namespace being managed: its tokens and members as last read
  # (`nil` while read, `{:ok, rows}` or `{:error, message}`).
  defp assign_managed_idle(socket) do
    socket
    |> assign(:tokens, nil)
    |> assign(:members, nil)
  end

  defp assign_appeal_idle(socket) do
    socket
    |> assign(:appeal_pending, nil)
    |> assign(:appeal_argument, "")
    |> assign(:appeal_error, nil)
  end

  @unreadable "The registry's answer could not be read."
  @issued_unread "Push token issued, but its secret could not be read. " <>
                   "Revoke it and issue another to copy one."
  @no_sign_page "The request waits for your passkey, but CYFR named no page to sign it on here."

  @acts ~w(deprecate yank revoke-token add-member update-member remove-member)

  # The changes made to the namespace being managed.
  @managed ~w(issue-token revoke-token add-member update-member remove-member)

  @impl true
  def handle_event(event, _params, %{assigns: %{acting: acting}} = socket)
      when event in @acts and is_binary(acting),
      do: {:noreply, socket}

  def handle_event(event, _params, %{assigns: %{managing: nil}} = socket)
      when event in @managed,
      do: {:noreply, socket}

  def handle_event("open-deprecate", %{"reference" => reference}, socket) do
    {:noreply, assign(socket, deprecate_pending: reference, sheet_error: nil)}
  end

  def handle_event("close-deprecate", _params, socket) do
    {:noreply, assign(socket, deprecate_pending: nil, sheet_error: nil)}
  end

  def handle_event("open-yank", %{"reference" => reference}, socket) do
    {:noreply, assign(socket, yank_pending: reference, sheet_error: nil)}
  end

  def handle_event("close-yank", _params, socket) do
    {:noreply, assign(socket, yank_pending: nil, sheet_error: nil)}
  end

  # ---- Appeal flow ----
  # An appeal of a takedown is a request a passkey of the person's account
  # signs (`registry.appeal`); the registry binds it to the action's
  # rightful appellant by that account.
  def handle_event("open-appeal", %{"id" => id}, socket) do
    {:noreply, socket |> assign_appeal_idle() |> assign(:appeal_pending, id)}
  end

  def handle_event("close-appeal", _params, socket) do
    {:noreply, assign_appeal_idle(socket)}
  end

  def handle_event("submit-appeal", params, socket) do
    argument = params |> Map.get("argument", "") |> String.trim()
    entry_id = socket.assigns.appeal_pending

    cond do
      argument == "" ->
        {:noreply, assign(socket, :appeal_error, "Argument is required.")}

      byte_size(argument) > 4000 ->
        {:noreply, assign(socket, :appeal_error, "Argument exceeds 4000 bytes.")}

      true ->
        args = %{
          "action_type" => "takedown",
          "action_ref" => entry_id,
          "argument" => argument
        }

        asked = "Sign the appeal for #{entry_id} with your passkey in the new tab."

        case sign(socket, "registry.appeal", args, asked) do
          {:error, err} ->
            {:noreply,
             socket
             |> assign(:appeal_argument, argument)
             |> assign(:appeal_error, "Submit failed: #{error_message(err)}")}

          socket ->
            {:noreply, assign_appeal_idle(socket)}
        end
    end
  end

  # ---- Push tokens ----
  def handle_event("sync", _params, socket), do: {:noreply, sync(socket)}

  # ---- Publisher namespaces ----
  # A claim answers the DNS record the registry looks for under the
  # domain; the verification finds it and mints the founding member's
  # push token. Both are signed in the new tab, which says what came of
  # them.
  def handle_event("claim-publisher", %{"slug" => slug}, socket),
    do: {:noreply, sign_publisher(socket, "registry.claim_publisher", slug, "claim")}

  def handle_event("verify-publisher", %{"slug" => slug}, socket),
    do: {:noreply, sign_publisher(socket, "registry.verify_publisher", slug, "verification")}

  # ---- A namespace's push tokens and members ----
  def handle_event("manage", %{"slug" => slug}, socket) do
    if slug in (socket.assigns.held || []) do
      {:noreply,
       socket
       |> assign(:managing, slug)
       |> assign(:manage_closed, nil)
       |> assign_managed_idle()
       |> load_managed()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close-manage", _params, socket),
    do:
      {:noreply,
       socket |> cancel_async(:managed) |> assign(:managing, nil) |> assign_managed_idle()}

  def handle_event("issue-token", params, socket) do
    label = params |> Map.get("label", "") |> String.trim()
    args = %{"slug" => socket.assigns.managing}
    issue(socket, if(label == "", do: args, else: Map.put(args, "label", label)))
  end

  def handle_event("dismiss-issued", _params, socket),
    do: {:noreply, assign(socket, :issued, nil)}

  # A revoke and a removal are asked in the owner's words (each
  # operation's declared `words`), and the yes takes the namespace the ask
  # was shown under: one that is no longer the namespace being managed is
  # refused, nothing sent.
  def handle_event("ask-revoke", %{"id" => id}, socket) do
    {:noreply, ask_destroy(socket, "registry.tokens_revoke", id, "revoke-token", %{"id" => id})}
  end

  def handle_event("revoke-token", %{"id" => id, "slug" => slug}, socket) when is_binary(id) do
    {:noreply,
     shown_namespace(socket, slug, fn socket ->
       args = %{"slug" => slug, "token_id" => id}
       act(socket, :revoke, id, "registry.tokens_revoke", args)
     end)}
  end

  def handle_event("add-member", %{"handle" => handle, "role" => role}, socket) do
    case handle |> String.trim() |> String.trim_leading("@") do
      "" ->
        {:noreply, put_flash(socket, :error, "Name the person to add by their @name.")}

      handle ->
        args = %{
          "slug" => socket.assigns.managing,
          "target_personal_slug" => handle,
          "role" => role
        }

        {:noreply, act(socket, :add_member, handle, "registry.members_add", args)}
    end
  end

  def handle_event("update-member", %{"handle" => handle, "role" => role}, socket) do
    args = %{"slug" => socket.assigns.managing, "target_personal_slug" => handle, "role" => role}
    {:noreply, act(socket, :update_member, handle, "registry.members_update", args)}
  end

  def handle_event("ask-remove", %{"handle" => handle}, socket) do
    {:noreply,
     ask_destroy(socket, "registry.members_remove", handle, "remove-member", %{
       "handle" => handle
     })}
  end

  def handle_event("remove-member", %{"handle" => handle, "slug" => slug}, socket)
      when is_binary(handle) do
    {:noreply,
     shown_namespace(socket, slug, fn socket ->
       args = %{"slug" => slug, "target_personal_slug" => handle}
       act(socket, :remove_member, handle, "registry.members_remove", args)
     end)}
  end

  # ---- Reporting a namespace ----
  def handle_event("report-namespace", %{"slug" => slug}, socket) do
    case String.trim(slug) do
      "" ->
        {:noreply, put_flash(socket, :error, "Name the namespace to report.")}

      slug ->
        PrismWeb.ReportComponent.open_namespace("report", slug)
        {:noreply, socket}
    end
  end

  def handle_event("deprecate", %{"reason" => reason} = params, socket) do
    reference = params["reference"] || socket.assigns[:deprecate_pending]
    reason = String.trim(reason)

    cond do
      !is_binary(reference) or reference == "" ->
        {:noreply, assign(socket, :sheet_error, "No entry selected for deprecation.")}

      reason == "" ->
        {:noreply, assign(socket, :sheet_error, "Deprecate requires a reason.")}

      true ->
        args = %{"reference" => reference, "reason" => reason}

        {:noreply,
         socket
         |> assign(:sheet_error, nil)
         |> act(:deprecate, reference, "entry.deprecate", args)}
    end
  end

  def handle_event("yank", params, socket) do
    reference = params["reference"] || socket.assigns[:yank_pending]
    reason = Map.get(params, "reason", "") |> String.trim()

    if !is_binary(reference) or reference == "" do
      {:noreply, assign(socket, :sheet_error, "No entry selected for yank.")}
    else
      args = %{"reference" => reference}
      args = if reason == "", do: args, else: Map.put(args, "reason", reason)
      {:noreply, socket |> assign(:sheet_error, nil) |> act(:yank, reference, "entry.yank", args)}
    end
  end

  def handle_event("reload", _params, socket),
    do: {:noreply, socket |> assign(:loading, true) |> load_registry()}

  @impl true
  def handle_info(%Cyfr.Bus.Entries{}, socket) do
    {:noreply, load_registry(socket)}
  end

  def handle_info({:report_component, :submitted}, socket),
    do: {:noreply, put_flash(socket, :info, "Report sent to the registry's moderators.")}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # A token issue this page asked for was confirmed: sent again, once.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:token_issue, _slug}, _tool, args, socket), do: issue(socket, args)

  @impl true
  def handle_async(:act, {:ok, {tag, act, reference, result}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        assign(socket, :acting, nil),
        tag,
        &{:noreply, acted(&1, act, reference, result)}
      )

  def handle_async(:load, {:ok, {tag, loaded}}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, loaded(&1, loaded)})

  def handle_async(:managed, {:ok, {tag, slug, managed}}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &{:noreply, managed(&1, slug, managed)})

  # Only the node's shutdown stops an act (`run_to_end/2`); a read is
  # stopped only by the next one.
  def handle_async(_name, {:exit, _reason}, socket), do: {:noreply, socket}

  # A change sent to the registry, off the event and run to its end.
  defp act(socket, act, reference, tool, args) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> assign(:acting, reference)
    |> start_async(
      :act,
      fn ->
        {tag, act, reference, run_to_end(ctx.instance, fn -> call_tool(ctx, tool, args) end)}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp acted(socket, :deprecate, reference, {:ok, _}) do
    socket
    |> put_flash(:info, "Deprecated #{reference}.")
    |> assign(:deprecate_pending, nil)
    |> load_registry()
  end

  defp acted(socket, :yank, reference, {:ok, _}) do
    socket
    |> put_flash(:info, "Yanked #{reference}.")
    |> assign(:yank_pending, nil)
    |> load_registry()
  end

  defp acted(socket, :revoke, _id, {:ok, %{revoked: id, namespace: slug}}) do
    socket
    |> put_flash(:info, "Revoked push token #{id} of #{slug}.")
    |> load_managed()
  end

  defp acted(socket, :add_member, handle, {:ok, _}),
    do: socket |> put_flash(:info, "Added #{handle}.") |> load_managed()

  defp acted(socket, :update_member, handle, {:ok, _}),
    do: socket |> put_flash(:info, "Changed #{handle}'s role.") |> load_managed()

  defp acted(socket, :remove_member, _handle, {:ok, %{removed: handle, namespace: slug}}) do
    socket
    |> put_flash(:info, "Removed #{handle} from #{slug}.")
    |> load_managed()
  end

  # A sheet still open on the reference it sent says the refusal inside
  # itself; closed meanwhile, the page's flash says it.
  defp acted(socket, act, reference, {:error, err}) do
    said = "#{failed(act)} failed: #{error_message(err)}"

    if sheet_open?(socket, act, reference),
      do: assign(socket, :sheet_error, said),
      else: put_flash(socket, :error, said)
  end

  defp sheet_open?(socket, :deprecate, reference),
    do: socket.assigns.deprecate_pending == reference

  defp sheet_open?(socket, :yank, reference), do: socket.assigns.yank_pending == reference
  defp sheet_open?(_socket, _act, _reference), do: false

  # The ask of a destroying act, in its owner's declared words: the title
  # followed by the name of what goes, and the sentence. The namespace
  # being managed rides on the yes.
  defp ask_destroy(socket, operation, named, event, params) do
    %{title: title, sentence: sentence} = Sanctum.Catalog.words(operation)

    SystemLayer.ask(socket, %{
      title: "#{title} #{named}?",
      sentence: sentence,
      label: title,
      event: event,
      params: Map.put(params, "slug", socket.assigns.managing)
    })
  end

  defp shown_namespace(%{assigns: %{managing: slug}} = socket, slug, act), do: act.(socket)

  defp shown_namespace(socket, _shown, _act),
    do:
      put_flash(
        socket,
        :error,
        "The namespace being managed changed since you were asked, so nothing was done."
      )

  defp failed(:deprecate), do: "Deprecate"
  defp failed(:yank), do: "Yank"
  defp failed(:revoke), do: "Revoke"
  defp failed(:add_member), do: "Adding"
  defp failed(:update_member), do: "Changing the role"
  defp failed(:remove_member), do: "Removing"

  # Issuing a push token needs a fresh confirmation (`SystemLayer.call/5`);
  # the answer carries the token's secret, shown once.
  defp issue(socket, %{"slug" => slug} = args) do
    case SystemLayer.call(socket, {:token_issue, slug}, "registry.tokens_issue", args) do
      {:ok, %{"token" => token}, socket} when is_binary(token) ->
        socket =
          if socket.assigns.managing == slug,
            do: socket,
            else: socket |> assign(:managing, slug) |> assign_managed_idle()

        {:noreply,
         socket
         |> assign(:issued, %{namespace: slug, token: token})
         |> put_flash(:info, "Push token issued. Copy it now — it won't be shown again.")
         |> load_managed()}

      # The registry made the token whatever its answer carried: never a
      # failure, and the token is listed to revoke.
      {:ok, _no_token, socket} ->
        socket =
          if socket.assigns.managing == slug,
            do: socket,
            else: socket |> assign(:managing, slug) |> assign_managed_idle()

        {:noreply, socket |> put_flash(:info, @issued_unread) |> load_managed()}

      {:asked, socket} ->
        {:noreply, socket}

      {:error, reason, socket} ->
        {:noreply, put_flash(socket, :error, "Issuing failed: #{error_message(reason)}")}
    end
  end

  defp sync(socket) do
    case sign(
           socket,
           "registry.sync",
           %{},
           "Sign the request for a push token with your passkey in the new tab."
         ) do
      {:error, reason} ->
        put_flash(socket, :error, "Getting a push token failed: #{error_message(reason)}")

      socket ->
        socket
    end
  end

  defp sign_publisher(socket, tool, slug, what) do
    case String.trim(slug) do
      "" ->
        put_flash(socket, :error, "Name the domain of the publisher namespace.")

      slug ->
        asked = "Sign the #{what} of #{slug} with your passkey in the new tab."

        case sign(socket, tool, %{"slug" => slug}, asked) do
          {:error, reason} ->
            put_flash(socket, :error, "The #{what} failed: #{error_message(reason)}")

          socket ->
            socket
        end
    end
  end

  # The request a registry act answers, signed at the account pages in a
  # new tab through this page's layer, the sentence `asked` saying so. The
  # request is made whether or not CYFR names a page to sign it on: one
  # without `url` says it waits for the passkey, never that it failed.
  defp sign(socket, tool, args, asked) do
    case call_tool(socket, tool, args) do
      {:ok, %{url: url}} when is_binary(url) ->
        socket
        |> push_event("system_layer:hop", %{layer: SystemLayer.layer_id(), url: url})
        |> put_flash(:info, asked)

      {:ok, _no_page} ->
        put_flash(socket, :info, @no_sign_page)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ============================================================================
  # Data loading
  # ============================================================================

  # The version of the account service's terms in force and when it was
  # published, for the line the page shows. The terms are accepted once,
  # when the account is made; a later version is accepted by going on
  # using the registry, so the page asks for nothing.
  defp terms(ctx) do
    case call_tool(ctx, "registry.legal_version", %{}) do
      {:ok, %{} = answer} ->
        %{version: version(answer["policy_version"]), updated: updated(answer["updated_at"])}

      _unavailable ->
        nil
    end
  end

  # A version is shown only as the terms' versions are spelled: 1 to 64
  # letters, digits, `.`, `_` and `-`, starting with a letter or digit.
  # Anything else the registry answers is left out of the line.
  @version ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  defp version(version) when is_binary(version),
    do: if(Regex.match?(@version, version), do: version)

  defp version(_none), do: nil

  defp updated(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> Calendar.strftime(at, "%-d %B %Y")
      {:error, _unreadable} -> nil
    end
  end

  defp updated(_none), do: nil

  # The page's read of the registry, off the page's process; a read still
  # in flight is stopped, since only the newest is shown.
  defp load_registry(socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    socket
    |> cancel_async(:load)
    |> start_async(:load, fn -> {tag, read_registry(ctx)} end, supervisor: Prism.TaskSupervisor)
  end

  # The managed namespace's push tokens and, for a publisher's, its
  # members, read off the page's process under the push token this CYFR
  # holds for it; a read still in flight is stopped. An answer for a
  # namespace no longer managed is dropped (`managed/3`).
  defp load_managed(%{assigns: %{managing: nil}} = socket), do: socket

  defp load_managed(socket) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    slug = socket.assigns.managing
    publisher? = slug != socket.assigns.name

    socket
    |> cancel_async(:managed)
    |> start_async(
      :managed,
      fn ->
        tokens = rows(call_tool(ctx, "registry.tokens_list", %{"slug" => slug}), "tokens")

        members =
          if publisher?,
            do: rows(call_tool(ctx, "registry.members_list", %{"slug" => slug}), "members")

        {tag, slug, %{tokens: tokens, members: members}}
      end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp rows({:ok, %{} = body}, key) do
    case Map.get(body, key) do
      rows when is_list(rows) -> {:ok, Enum.filter(rows, &is_map/1)}
      _malformed -> {:error, @unreadable}
    end
  end

  defp rows({:ok, _malformed}, _key), do: {:error, @unreadable}
  defp rows({:error, reason}, _key), do: {:error, error_message(reason)}

  defp managed(%{assigns: %{managing: slug}} = socket, slug, %{tokens: tokens, members: members}),
    do: socket |> assign(:tokens, tokens) |> assign(:members, members)

  defp managed(socket, _slug, _managed), do: socket

  # Everything the page shows of what this CYFR holds is `registry.whoami`'s
  # one answer, read again at each Refresh and never kept from an earlier
  # read: the person's name as recorded here, the namespaces of the push
  # tokens stored here (`held`, nil when the read is refused, which is then
  # the page's error) and the rows that do not open. The entries listed are
  # those of the name and of every held namespace.
  defp read_registry(ctx) do
    case call_tool(ctx, "registry.whoami", %{}) do
      {:ok, %{name: name, push_tokens: tokens, damaged_credentials: damaged}} ->
        held = Enum.map(tokens, & &1.namespace)
        namespaces = listed_namespaces(name, held)

        %{
          terms: terms(ctx),
          name: name,
          namespaces: namespaces,
          held: held,
          damaged: Enum.map(damaged, & &1.id),
          entries: fetch_entries(ctx, namespaces)
        }

      {:error, reason} ->
        %{
          terms: terms(ctx),
          name: nil,
          namespaces: [],
          held: nil,
          damaged: [],
          entries: {:error, reason}
        }
    end
  end

  defp loaded(
         socket,
         %{terms: terms, namespaces: namespaces, held: held, damaged: damaged} = read
       ) do
    socket =
      socket
      |> assign(:terms, terms)
      |> assign(:name, read.name)
      |> assign(:namespaces, namespaces)
      |> assign(:held, held)
      |> assign(:damaged, damaged)
      |> assign(:loading, false)
      |> managed_again()

    case read.entries do
      {:ok, entries} -> socket |> assign(:entries, entries) |> assign(:error, nil)
      {:error, err} -> socket |> assign(:entries, []) |> assign(:error, error_message(err))
    end
  end

  # The namespace Manage holds open is read again with the rest: still
  # held, its tokens and members are read anew; no longer held (gone from
  # the store, or a row that no longer opens), Manage closes and says why.
  defp managed_again(%{assigns: %{managing: nil}} = socket), do: socket

  defp managed_again(%{assigns: %{managing: slug, held: held}} = socket) do
    if slug in (held || []) do
      socket |> assign_managed_idle() |> load_managed()
    else
      socket
      |> cancel_async(:managed)
      |> assign(:managing, nil)
      |> assign_managed_idle()
      |> assign(:manage_closed, slug)
    end
  end

  defp manage_closed(slug),
    do: "Manage for #{slug} closed: this CYFR holds no push token for it that opens."

  # The name and the held namespaces, a slug that is both listed once.
  defp listed_namespaces(name, held) do
    [name | held]
    |> Enum.reject(&(not is_binary(&1) or &1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp fetch_entries(_ctx, []), do: {:ok, []}

  defp fetch_entries(ctx, namespaces) do
    results =
      Enum.map(namespaces, fn ns ->
        case call_tool(ctx, "entry.discover", %{"namespace" => ns}) do
          {:ok, %{entries: entries}} when is_list(entries) -> {ns, {:ok, entries}}
          {:ok, _other} -> {ns, {:ok, []}}
          {:error, err} -> {ns, {:error, err}}
        end
      end)

    case Enum.find(results, fn {_, r} -> match?({:error, _}, r) end) do
      {_, {:error, err}} ->
        {:error, err}

      nil ->
        entries =
          results
          |> Enum.flat_map(fn {ns, {:ok, entries}} ->
            Enum.map(entries, fn c -> Map.put(c, :_namespace, ns) end)
          end)
          |> Enum.sort_by(&sort_key/1)

        {:ok, entries}
    end
  end

  defp sort_key(c) do
    {
      c._namespace,
      c[:kind] || "",
      c[:name] || "",
      c[:version] || ""
    }
  end

  # ============================================================================
  # Render
  # ============================================================================

  @doc """
  Where the person's registry acts are signed, as the CYFR app says it
  before any press, in one sentence for them all: a push token, a
  publisher name and an appeal are signed with a passkey in a browser at
  this CYFR's browser address, or, where this CYFR has none, `cyfr access`
  gives it one first.
  """
  attr :instance, Prima.Instance, required: true

  def signed_in_a_browser(assigns) do
    assigns = assign(assigns, :address, Sanctum.browser_address(assigns.instance))

    ~H"""
    <p
      class="rounded-lg border border-border-default bg-surface-raised p-3 text-note text-text-secondary"
      data-test="registry-browser"
    >
      <%= if @address do %>
        A push token, a publisher name and an appeal are each signed with a passkey, in a browser at <span class="font-mono">{@address}</span>: open this CYFR there for them.
      <% else %>
        A push token, a publisher name and an appeal are each signed with a passkey, in a browser at this CYFR's browser address, and this CYFR has none yet:
        <code>cyfr access</code> on the machine that runs it gives it one.
      <% end %>
    </p>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="registry-page" class="space-y-6" phx-hook="LocalTimes">
      <div class="flex items-start justify-between gap-4">
        <div>
          <h2 class="text-heading font-semibold text-text-primary">My Registry</h2>
          <p class="text-note text-text-secondary mt-1">
            Entries you've published to the registry. Deprecate marks a version as deprecated at the registry, with your reason; people can still install it, and nothing warns them when they do. Yank takes a version out of search, so that only someone who names that version can still install it.
          </p>
        </div>
        <div class="flex gap-2">
          <button
            :if={!@in_app}
            phx-click="sync"
            phx-disable-with="Asking the registry…"
            class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-primary underline border border-border-focus hover:bg-surface-overlay disabled:opacity-50"
          >
            Get a push token
          </button>
          <button
            phx-click="reload"
            phx-disable-with="Loading…"
            class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50"
          >
            Refresh
          </button>
        </div>
      </div>

      <.signed_in_a_browser :if={@in_app} instance={@context.instance} />

      <p :if={@terms} id="registry-terms" class="text-label text-text-secondary">
        <a
          href={PrismWeb.Focus.path(@athanor_route, "/legal")}
          class="underline hover:text-text-secondary"
        >
          The account service's terms<span :if={@terms.version}>: version <span class="font-mono">{@terms.version}</span></span>{if @terms.updated,
            do: ", updated #{@terms.updated}"}
        </a>
      </p>

      <.card>
        <h3 class="text-note font-semibold text-text-primary">Publisher namespaces</h3>
        <p class="text-label text-text-secondary mt-1">
          A publisher namespace is named after a domain you control. Claiming it shows you the DNS record to add, and claiming it again shows the same record. Once the record is published, verifying it makes the namespace yours and gives this CYFR its first push token.
        </p>
        <div :if={!@in_app} class="grid gap-4 sm:grid-cols-2 mt-3">
          <form id="claim-publisher" phx-submit="claim-publisher" class="space-y-2">
            <label class="text-label text-text-muted" for="claim-publisher-slug">
              Claim a domain
            </label>
            <input
              id="claim-publisher-slug"
              name="slug"
              required
              placeholder="example.com"
              class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
            />
            <button
              type="submit"
              phx-disable-with="Claiming…"
              class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
            >Claim</button>
          </form>
          <form id="verify-publisher" phx-submit="verify-publisher" class="space-y-2">
            <label class="text-label text-text-muted" for="verify-publisher-slug">
              Verify a claimed domain
            </label>
            <input
              id="verify-publisher-slug"
              name="slug"
              required
              placeholder="example.com"
              class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
            />
            <button
              type="submit"
              phx-disable-with="Verifying…"
              class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
            >Verify</button>
          </form>
        </div>
      </.card>

      <div
        :if={@issued}
        id="registry-issued"
        class="rounded-lg border border-status-success bg-work-surface p-3 space-y-2"
      >
        <p class="text-label text-status-success">
          Your new push token for <span class="font-mono">{@issued.namespace}</span>. Copy it now — it won't be shown again.
        </p>
        <code class="block break-all font-mono text-label text-text-primary">{@issued.token}</code>
        <button
          type="button"
          phx-click="dismiss-issued"
          class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
        >Done</button>
      </div>

      <div :if={@loading} class="flex flex-col items-center justify-center py-16 gap-3">
        <.spinner class="h-6 w-6 text-text-secondary" />
        <p class="text-note text-text-muted">Loading your registry…</p>
      </div>

      <div :if={!@loading}>
        <div :if={@namespaces == [] && @damaged == [] && !@error}>
          <.empty_state message="You haven't claimed a namespace on the registry yet." />
        </div>

        <div
          :if={@error}
          class="rounded-lg bg-error-surface border border-status-error px-4 py-3 text-note text-status-error"
        >
          <.said_line id="registry-error" line={@error} />
        </div>

        <p :if={@damaged != []} id="registry-damaged" class="mt-3 text-note text-status-warning">
          A push token stored here does not open: {Enum.join(@damaged, ", ")}.
        </p>

        <p :if={@manage_closed} id="registry-manage-closed" class="mt-3 text-note text-status-warning">
          {manage_closed(@manage_closed)}
        </p>

        <div :if={@entries == [] && @namespaces != [] && !@error}>
          <.empty_state message="No entries published to your namespace(s) yet." />
        </div>

        <.card :if={@entries != []}>
          <table class="min-w-full">
            <thead>
              <tr class="text-left text-label text-text-muted border-b border-border-default">
                <th class="px-3 py-2">Namespace</th>
                <th class="px-3 py-2">Kind</th>
                <th class="px-3 py-2">Name</th>
                <th class="px-3 py-2">Version</th>
                <th class="px-3 py-2">Status</th>
                <th class="px-3 py-2 text-right">Manage</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-border-default">
              <tr :for={c <- @entries} class="text-note">
                <td class="px-3 py-2 font-mono text-text-secondary">{c._namespace}</td>
                <td class="px-3 py-2 text-text-secondary">{kind_word(c[:kind])}</td>
                <td class="px-3 py-2 text-text-primary">{c[:name]}</td>
                <td class="px-3 py-2 font-mono text-text-secondary">{c[:version]}</td>
                <td class="px-3 py-2">
                  <span class={badge_class(c)}>
                    {String.upcase(status(c))}
                  </span>
                  <p :if={reason = c[:status_reason]} class="text-label text-text-muted mt-0.5">
                    {reason}
                  </p>
                </td>
                <td class="px-3 py-2">
                  <div
                    :if={status(c) not in ["yanked", "taken_down"]}
                    class="flex gap-2 justify-end"
                  >
                    <button
                      :if={status(c) != "deprecated"}
                      type="button"
                      phx-click="open-deprecate"
                      phx-value-reference={reference_of(c)}
                      class="px-2 py-1 text-label rounded-full bg-warning-surface text-status-warning border border-status-warning whitespace-nowrap disabled:opacity-50"
                    >
                      Deprecate
                    </button>
                    <button
                      type="button"
                      phx-click="open-yank"
                      phx-value-reference={reference_of(c)}
                      class="px-2 py-1 text-label rounded-full bg-error-surface text-status-error border border-status-error whitespace-nowrap disabled:opacity-50"
                    >
                      Yank
                    </button>
                  </div>
                  <button
                    :if={status(c) == "taken_down" and !@in_app}
                    type="button"
                    phx-click="open-appeal"
                    phx-value-id={c[:id]}
                    class="text-label text-text-primary underline hover:text-text-secondary whitespace-nowrap"
                  >
                    Appeal this takedown →
                  </button>
                  <span :if={status(c) == "yanked"} class="text-label text-text-muted">
                    —
                  </span>
                </td>
              </tr>
            </tbody>
          </table>
        </.card>

        <div :if={@held} id="registry-held" class="mt-6">
          <.card>
            <h3 class="text-note font-semibold text-text-primary">Your name and push tokens</h3>
            <p :if={@name} class="text-note text-text-secondary mt-2">
              Your name at the registry: <span class="font-mono">{@name}</span>
            </p>
            <p class="text-label text-text-secondary mt-2">
              A push token lets this CYFR publish to a namespace and manage its tokens; a publisher namespace's administrators add and remove its members.
            </p>
            <p
              :if={@held == [] && @damaged == [] && !@in_app}
              class="text-note text-text-secondary mt-3"
            >
              This CYFR holds no push token of yours: Get a push token asks the registry for one.
            </p>
            <ul :if={@held != []} class="mt-3 divide-y divide-border-default">
              <li :for={ns <- @held} class="flex items-center justify-between gap-3 py-2">
                <span class="font-mono text-note text-text-secondary">{ns}</span>
                <button
                  type="button"
                  phx-click="manage"
                  phx-value-slug={ns}
                  class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
                >
                  Manage
                </button>
              </li>
            </ul>
          </.card>
        </div>

        <.card :if={@managing} class="mt-6">
          <div class="flex items-start justify-between gap-4">
            <h3 class="text-note font-semibold text-text-primary">
              Manage <span class="font-mono">{@managing}</span>
            </h3>
            <button
              type="button"
              phx-click="close-manage"
              class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
            >Close</button>
          </div>

          <h4 class="mt-4 text-label font-semibold text-text-secondary">Push tokens</h4>
          <.spinner :if={is_nil(@tokens)} class="h-4 w-4 mt-2 text-text-secondary" />
          <p :if={match?({:error, _}, @tokens)} class="mt-2 text-label text-status-error">
            <.said_line id="tokens-error" line={elem(@tokens, 1)} />
          </p>
          <ul :if={match?({:ok, _}, @tokens)} class="mt-2 divide-y divide-border-default">
            <li :if={elem(@tokens, 1) == []} class="py-2 text-label text-text-muted">
              No push tokens.
            </li>
            <li
              :for={token <- token_rows(@tokens)}
              class="flex items-center justify-between gap-3 py-2 text-note"
            >
              <div>
                <span class="text-text-primary">{token["label"]}</span>
                <p class="text-label text-text-muted">
                  <.token_line token={token} />
                </p>
              </div>
              <button
                :if={is_nil(token["revoked_at"])}
                type="button"
                phx-click="ask-revoke"
                phx-value-id={token["id"]}
                class="px-2 py-1 text-label rounded-full bg-error-surface text-status-error border border-status-error whitespace-nowrap"
              >
                Revoke
              </button>
            </li>
          </ul>
          <form id="issue-token" phx-submit="issue-token" class="mt-3 flex flex-wrap items-end gap-2">
            <div class="flex-1 min-w-[12rem]">
              <label class="text-label text-text-muted" for="issue-token-label">
                Label (optional)
              </label>
              <input
                id="issue-token-label"
                name="label"
                maxlength="64"
                placeholder="e.g. build server"
                class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
              />
            </div>
            <button
              type="submit"
              phx-disable-with="Issuing…"
              class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
            >
              Issue a push token
            </button>
          </form>

          <div :if={@managing != @name}>
            <h4 class="mt-6 text-label font-semibold text-text-secondary">Members</h4>
            <.spinner :if={is_nil(@members)} class="h-4 w-4 mt-2 text-text-secondary" />
            <p :if={match?({:error, _}, @members)} class="mt-2 text-label text-status-error">
              <.said_line id="members-error" line={elem(@members, 1)} />
            </p>
            <ul :if={match?({:ok, _}, @members)} class="mt-2 divide-y divide-border-default">
              <li
                :for={member <- member_rows(@members)}
                class="flex flex-wrap items-center justify-between gap-3 py-2 text-note"
              >
                <span class="font-mono text-text-primary">{member["handle"]}</span>
                <form
                  id={"member-" <> member["handle"]}
                  phx-submit="update-member"
                  class="flex items-center gap-2"
                >
                  <input type="hidden" name="handle" value={member["handle"]} />
                  <select
                    name="role"
                    class="rounded-md bg-surface-overlay border border-border-control px-2 py-1 text-label text-text-primary"
                  >
                    <option
                      :for={role <- ~w(admin member)}
                      value={role}
                      selected={member["role"] == role}
                    >
                      {role_label(role)}
                    </option>
                  </select>
                  <button
                    type="submit"
                    disabled={@acting != nil}
                    class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
                  >
                    Change role
                  </button>
                  <button
                    type="button"
                    phx-click="ask-remove"
                    phx-value-handle={member["handle"]}
                    class="px-2 py-1 text-label rounded-full bg-error-surface text-status-error border border-status-error whitespace-nowrap"
                  >
                    Remove
                  </button>
                </form>
              </li>
            </ul>
            <form id="add-member" phx-submit="add-member" class="mt-3 flex flex-wrap items-end gap-2">
              <div class="flex-1 min-w-[12rem]">
                <label class="text-label text-text-muted" for="add-member-handle">
                  Their @name
                </label>
                <input
                  id="add-member-handle"
                  name="handle"
                  required
                  placeholder="their personal namespace"
                  class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
                />
              </div>
              <select
                name="role"
                class="rounded-md bg-surface-overlay border border-border-control px-2 py-2 text-label text-text-primary"
              >
                <option value="member">{role_label("member")}</option>
                <option value="admin">{role_label("admin")}</option>
              </select>
              <button
                type="submit"
                disabled={@acting != nil}
                class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
              >Add</button>
            </form>
          </div>
        </.card>
      </div>

      <.card>
        <h3 class="text-note font-semibold text-text-primary">Report a namespace</h3>
        <form
          id="report-namespace"
          phx-submit="report-namespace"
          class="mt-2 flex flex-wrap items-end gap-2"
        >
          <div class="flex-1 min-w-[12rem]">
            <label class="text-label text-text-muted" for="report-namespace-slug">
              Namespace
            </label>
            <input
              id="report-namespace-slug"
              name="slug"
              required
              placeholder="example.com"
              class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
            />
          </div>
          <button
            type="submit"
            class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay disabled:opacity-50 whitespace-nowrap"
          >Report…</button>
        </form>
      </.card>

      <!-- Yank modal -->
      <.modal
        id="yank-modal"
        show={@yank_pending != nil}
        on_cancel={JS.push("close-yank")}
      >
        <div class="space-y-4">
          <div>
            <h3 class="text-read font-semibold text-text-primary">Yank entry</h3>
            <p class="text-note text-text-secondary mt-1">
              <span class="font-mono text-text-secondary">{@yank_pending}</span>
            </p>
            <p class="text-label text-text-muted mt-2">
              Yanking removes this version from search and unpinned resolution.
              Anyone who pinned it explicitly can still install it for reproducibility.
              Reversible by re-publishing a fresh version.
            </p>
          </div>
          <div
            :if={@sheet_error}
            id="yank-error"
            class="rounded-lg border border-status-error bg-error-surface p-3 text-label text-status-error"
            role="alert"
          >
            <.said_line id="yank-error" line={@sheet_error} />
          </div>

          <form phx-submit="yank" class="space-y-3">
            <input type="hidden" name="reference" value={@yank_pending} />
            <div>
              <label class="text-label text-text-muted">Reason (optional)</label>
              <textarea
                name="reason"
                rows="3"
                placeholder="e.g. accidental publish, broken build"
                class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-status-error focus:ring-border-focus"
                autofocus
              ></textarea>
            </div>
            <div class="flex justify-end gap-2">
              <button
                type="button"
                phx-click="close-yank"
                class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="submit"
                phx-disable-with="Yanking…"
                disabled={@acting != nil}
                class="px-3 py-1.5 text-label rounded-full bg-error-surface text-status-error border border-status-error hover:bg-error-surface disabled:opacity-50"
              >
                {if @acting, do: "Yanking…", else: "Confirm yank"}
              </button>
            </div>
          </form>
        </div>
      </.modal>

      <!-- Appeal modal -->
      <.modal
        id="appeal-modal"
        show={@appeal_pending != nil}
        on_cancel={JS.push("close-appeal")}
      >
        <div class="space-y-4">
          <div>
            <h3 class="text-read font-semibold text-text-primary">Appeal this takedown</h3>
            <p class="text-note text-text-secondary mt-1">
              <span class="font-mono text-text-secondary">{@appeal_pending}</span>
            </p>
            <p class="text-label text-text-muted mt-2">
              Your identity signs the appeal; moderators review every appeal manually.
            </p>
          </div>

          <div
            :if={@appeal_error}
            class="rounded-lg border border-status-error bg-error-surface p-3 text-label text-status-error"
          >
            <.said_line id="appeal-error" line={@appeal_error} />
          </div>

          <form phx-submit="submit-appeal" class="space-y-3">
            <div>
              <label class="text-label text-text-muted">Argument</label>
              <textarea
                name="argument"
                required
                rows="5"
                maxlength="4000"
                placeholder="Why should this takedown be reversed? (max 4000 characters)"
                class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus focus:ring-border-focus"
              >{@appeal_argument}</textarea>
            </div>
            <div class="flex justify-end gap-2">
              <button
                type="button"
                phx-click="close-appeal"
                class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="submit"
                phx-disable-with="Filing…"
                class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-primary underline border border-border-focus hover:bg-surface-overlay disabled:opacity-50"
              >
                File appeal
              </button>
            </div>
          </form>
        </div>
      </.modal>

      <!-- Deprecate modal -->
      <.modal
        id="deprecate-modal"
        show={@deprecate_pending != nil}
        on_cancel={JS.push("close-deprecate")}
      >
        <div class="space-y-4">
          <div>
            <h3 class="text-read font-semibold text-text-primary">Deprecate entry</h3>
            <p class="text-note text-text-secondary mt-1">
              <span class="font-mono text-text-secondary">{@deprecate_pending}</span>
            </p>
            <p class="text-label text-text-muted mt-2">
              The version stays installable, and nobody who has it or installs
              it is warned. The registry lists it as deprecated, with your reason.
            </p>
          </div>
          <div
            :if={@sheet_error}
            id="deprecate-error"
            class="rounded-lg border border-status-error bg-error-surface p-3 text-label text-status-error"
            role="alert"
          >
            <.said_line id="deprecate-error" line={@sheet_error} />
          </div>

          <form phx-submit="deprecate" class="space-y-3">
            <input type="hidden" name="reference" value={@deprecate_pending} />
            <div>
              <label class="text-label text-text-muted">Deprecation reason</label>
              <textarea
                name="reason"
                required
                rows="3"
                placeholder="e.g. superseded by v2, security fix in 1.1.0"
                class="w-full mt-1 rounded-lg bg-surface-overlay border border-border-control px-3 py-2 text-note text-text-primary focus:border-status-warning focus:ring-border-focus"
                autofocus
              ></textarea>
            </div>
            <div class="flex justify-end gap-2">
              <button
                type="button"
                phx-click="close-deprecate"
                class="px-3 py-1.5 text-label rounded-full bg-surface-overlay text-text-secondary border border-border-control hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="submit"
                phx-disable-with="Deprecating…"
                disabled={@acting != nil}
                class="px-3 py-1.5 text-label rounded-full bg-warning-surface text-status-warning border border-status-warning hover:bg-warning-surface disabled:opacity-50"
              >
                {if @acting, do: "Deprecating…", else: "Confirm deprecate"}
              </button>
            </div>
          </form>
        </div>
      </.modal>

      <.live_component
        module={PrismWeb.ReportComponent}
        id="report"
        context={@context}
        athanor_route={@athanor_route}
      />

      <.live_component module={SystemLayer} id={SystemLayer.layer_id()} context={@context} />
    </div>
    """
  end

  # Shared spinner SVG.
  attr :class, :string, default: "h-4 w-4"

  defp spinner(assigns) do
    ~H"""
    <svg class={"animate-spin #{@class}"} fill="none" viewBox="0 0 24 24">
      <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="4" />
      <path
        class="opacity-75"
        fill="currentColor"
        d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4z"
      />
    </svg>
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp status(c), do: c[:status] || "active"

  defp token_rows({:ok, rows}), do: rows

  defp member_rows({:ok, rows}), do: Enum.filter(rows, &is_binary(&1["handle"]))

  # Who made a push token, when it was issued, last used and revoked,
  # each instant in the person's own zone.
  defp token_line(assigns) do
    token = assigns.token

    parts =
      Enum.filter(
        [
          token["handle"] && {"made by " <> token["handle"], nil},
          token["created_at"] && {"issued ", token["created_at"]},
          if(token["last_used_at"],
            do: {"last used ", token["last_used_at"]},
            else: {"never used", nil}
          ),
          token["revoked_at"] && {"revoked ", token["revoked_at"]}
        ],
        & &1
      )

    assigns = assign(assigns, :parts, Enum.with_index(parts))

    ~H"""
    <span :for={{{words, at}, i} <- @parts}>{if i > 0, do: " · "}{words}<.local_time
      :if={at}
      at={at}
    /></span>
    """
  end

  defp role_label("admin"), do: "Administrator"
  defp role_label("member"), do: "Member"

  # cyfr.run's /v1/entries answer names each entry's kind by its letter,
  # the reference's own (`Prima.EntryRef`).
  defp reference_of(c),
    do: Prima.EntryRef.build(c[:kind], c._namespace, c[:name] || "", c[:version] || "")

  defp kind_word("r"), do: "reagent"
  defp kind_word("t"), do: "tincture"
  defp kind_word(kind), do: kind

  defp badge_class(c) do
    base = "inline-flex items-center px-2 py-0.5 rounded-md text-label font-semibold"

    color =
      case status(c) do
        "active" -> "bg-work-surface text-status-success border border-status-success"
        "deprecated" -> "bg-warning-surface text-status-warning border border-status-warning"
        "yanked" -> "bg-warning-surface text-status-warning border border-status-warning"
        "taken_down" -> "bg-error-surface text-status-error border border-status-error"
        _ -> "bg-surface-overlay text-text-secondary border border-border-control"
      end

    "#{base} #{color}"
  end
end
