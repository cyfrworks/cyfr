# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LegalLive do
  @moduledoc """
  Fetches legal Markdown through `registry.legal_page` and renders it in
  the client, including terms, privacy, acceptable use and content policies.

  Each tab triggers a fresh fetch (cached server-side at 5min by the
  upstream Cache-Control); markdown is rendered by the
  `MarkdownContent` JS hook. The pages are the registry's this deployment
  names (cyfr.run unless configured); `registry.legal_page` answers each
  page as fetched with its host and that host's address, and the page names
  its source by that host once one has loaded. The element the page renders
  into names that address as `data-link-base`, against which the hook
  resolves the page's relative links, and is marked `data-flow`: the text
  is wrapped at its source, so its paragraphs flow to the reader's width.

  The Privacy tab opens with a paragraph of this CYFR's own, saying who
  can read what is kept here, before cyfr.run's policy.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  @tabs [
    {"terms", "Terms"},
    {"privacy", "Privacy"},
    {"aup", "AUP"},
    {"content-policy", "Content Policy"},
    {"dmca", "DMCA"},
    {"cookies", "Cookies"},
    {"transparency", "Transparency"}
  ]

  @impl true
  def mount(params, _session, socket) do
    initial = Map.get(params, "page", "terms") |> normalize_tab()

    socket =
      socket
      |> assign(:page_title, "Legal")
      |> assign(:active_nav, "legal")
      |> assign(:tabs, @tabs)
      |> assign(:active_tab, initial)
      |> assign(:title, "")
      |> assign(:markdown, "")
      |> assign(:loading, true)
      |> assign(:error, nil)
      |> assign(:publisher, nil)
      |> assign(:link_base, nil)

    if connected?(socket) do
      send(self(), {:load, initial})
    end

    {:ok, socket}
  end

  @impl true
  def handle_event("select-tab", %{"name" => name}, socket) do
    name = normalize_tab(name)

    {:noreply,
     socket
     |> assign(:active_tab, name)
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> tap(fn _ -> send(self(), {:load, name}) end)}
  end

  @impl true
  def handle_info({:load, name}, socket) do
    case call_tool(socket, "registry.legal_page", %{"name" => name}) do
      {:ok, %{"name" => _, "title" => title, "content_markdown" => md} = page} ->
        {:noreply,
         socket
         |> assign(:title, title)
         |> assign(:markdown, md)
         |> assign(:publisher, page["registry"])
         |> assign(:link_base, page["base_url"])
         |> assign(:loading, false)
         |> assign(:error, nil)}

      {:ok, _other} ->
        {:noreply,
         socket
         |> assign(:loading, false)
         |> assign(:error, "unexpected response shape")}

      {:error, err} ->
        Logger.warning("[LegalLive] load #{name} failed: #{inspect(err)}")

        {:noreply,
         socket
         |> assign(:loading, false)
         |> assign(:error, error_message(err))}
    end
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div>
        <h2 class="text-heading font-semibold text-text-primary">Legal</h2>
        <p class="text-note text-text-secondary mt-1">
          Policy text published by {@publisher || "the registry"}. Lawyer-drafted final copy
          replaces placeholders before public launch.
        </p>
      </div>

      <nav class="flex gap-2 flex-wrap border-b border-border-default pb-2">
        <button
          :for={{name, label} <- @tabs}
          type="button"
          phx-click="select-tab"
          phx-value-name={name}
          class={"text-label px-3 py-1.5 rounded-lg border " <> tab_class(name == @active_tab)}
        >
          {label}
        </button>
      </nav>

      <div :if={@loading} class="text-note text-text-muted">Loading…</div>

      <div
        :if={@error}
        class="rounded-lg border border-status-error bg-error-surface p-3 text-label text-status-error"
      >
        Couldn't load page: {@error}
      </div>

      <section
        :if={@active_tab == "privacy"}
        id="who-reads"
        class="rounded-lg border border-border-default bg-surface-raised p-4 text-note text-text-secondary"
      >
        <h3 class="text-read font-semibold text-text-primary mb-2">Who can read what on this CYFR</h3>
        <p>
          Whoever runs the machine this CYFR runs on can read what it keeps there: your files,
          your vault's values and your messages among them. The people of a thread see its
          messages, and leaving a thread does not take yours out of it. A key someone shares
          with you is used for you and never shown to you. Your questions and the context Aqua
          uses to answer them, including other people's words it reads in shared threads, go to
          the model provider whose key Aqua uses. The policy below is {@publisher || "the registry"}'s, for your account
          and the entries you publish there.
        </p>
      </section>

      <div :if={!@loading && !@error}>
        <%!-- A policy that opens with its own heading is named once, by it. --%>
        <h3 :if={!own_heading?(@markdown)} class="text-read font-semibold text-text-primary mb-3">
          {@title}
        </h3>
        <div
          id={"legal-md-" <> @active_tab}
          phx-hook="MarkdownContent"
          phx-update="ignore"
          data-raw-content={@markdown}
          data-link-base={@link_base}
          data-flow
          class="text-text-secondary prose max-w-none"
        >
        </div>
      </div>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end

  defp tab_class(true),
    do: "bg-surface-overlay text-text-primary border-border-control"

  defp tab_class(false),
    do:
      "text-text-secondary hover:text-text-primary border-border-default hover:border-border-control"

  defp normalize_tab(name) when is_binary(name) do
    case Enum.find(@tabs, fn {n, _} -> n == name end) do
      {n, _} -> n
      nil -> "terms"
    end
  end

  defp normalize_tab(_), do: "terms"

  # Whether the Markdown opens with a heading of its own: `# …`, or a line
  # underlined with `=` or `-`.
  defp own_heading?(markdown),
    do: String.match?(markdown, ~r/\A\s*(\#{1,6}\s|[^\n]*\S[^\n]*\n[ \t]*(=+|-+)[ \t]*(\n|\z))/)
end
