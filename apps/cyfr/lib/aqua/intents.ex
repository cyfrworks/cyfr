# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Intents do
  @moduledoc """
  Navigation and UI intents — what an agent may ask the browser to do —
  and the routes they may name. The web adapter maps an intent to a
  page; the intent itself names no athanor, the athanor in focus is added
  when it is pushed.

  A `ui.navigate` path is checked for shape alone — absolute, no scheme or
  host, no dot segments — and whether the console serves it is the web
  adapter's decision (`PrismWeb.Nav.page?/1`): the engine names a page, it
  does not read the router. Resource-focus intents compute their target
  paths. `ui.thread.show` names the thread a screen is to show, `daily`,
  `previous` or a workspace thread's id, checked for shape alone: which
  turn may ask it is the loop's (`Aqua.Loop`), and what the screen then
  shows is its shell's.

  The vocabulary, exactly the kinds `validate/1` reads (any other is
  refused as unknown), moves the browser and nothing else: no
  intent writes a person's state. Arranging the canvases is the `layout`
  tool's `edit`, called through the gate like any tool.
  """

  @allowed_overlay_states ~w(half full)

  # A thread's id as the store mints one: `thread_` and a UUID v7
  # (`Prima.UUID7.generate_id/1`).
  @thread_id_re ~r/\Athread_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  @thread_show_shape "ui.thread.show: 'thread' must be a workspace thread's id, " <>
                       "\"daily\" or \"previous\""

  # One optional colon: an external MCP server's tool is proposed as
  # `server:tool`, the shape `kind_for/2`'s `:external` branch speaks.
  # Anchored `\A…\z`, not `^…$`: `$` matches before a trailing newline.
  @id_re ~r/\A[\w.\-]+(:[\w.\-]+)?\z/

  # A generous ceiling for a pasted code block, and a bound on what a model
  # can push through the LiveView channel into a browser in one action.
  @max_clipboard_bytes 100_000

  def validate(%{"kind" => "ui.navigate"} = obj) do
    with {:ok, path} <- string_field(obj, "path"),
         :ok <- check_page_path(path) do
      {:ok, %{kind: "navigate", to: path}}
    end
  end

  def validate(%{"kind" => "ui.thread.show"} = obj) do
    case Map.get(obj, "thread") do
      thread when thread in ["daily", "previous"] ->
        {:ok, %{kind: "thread_show", thread: thread}}

      thread when is_binary(thread) ->
        if Regex.match?(@thread_id_re, thread),
          do: {:ok, %{kind: "thread_show", thread: thread}},
          else: {:error, @thread_show_shape}

      _other ->
        {:error, @thread_show_shape}
    end
  end

  def validate(%{"kind" => "ui.overlay.open"} = obj) do
    case Map.get(obj, "state") do
      nil ->
        {:ok, %{kind: "overlay_open"}}

      state when is_binary(state) ->
        if state in @allowed_overlay_states do
          {:ok, %{kind: "overlay_open", state: state}}
        else
          {:error, "ui.overlay.open: state must be \"half\" or \"full\""}
        end

      _other ->
        {:error, "ui.overlay.open: state must be a string"}
    end
  end

  def validate(%{"kind" => "ui.overlay.close"} = _obj), do: {:ok, %{kind: "overlay_close"}}

  def validate(%{"kind" => "ui.overlay.focus_input"} = _obj),
    do: {:ok, %{kind: "overlay_focus_input"}}

  def validate(%{"kind" => "ui.copy_clipboard"} = obj) do
    case Map.get(obj, "text") do
      text when is_binary(text) ->
        if byte_size(text) > @max_clipboard_bytes do
          {:error,
           "ui.copy_clipboard: 'text' exceeds #{@max_clipboard_bytes} bytes " <>
             "(got #{byte_size(text)})"}
        else
          {:ok, %{kind: "copy_clipboard", text: sanitize_clipboard(text)}}
        end

      _ ->
        {:error, "ui.copy_clipboard: requires string 'text'"}
    end
  end

  def validate(%{"kind" => "ui.activity.focus"} = obj),
    do: focus_intent(obj, "id", "req_", &"/activities?id=#{&1}")

  def validate(%{"kind" => "ui.execution.focus"} = obj),
    do: focus_intent(obj, "id", "exec_", &"/executions?id=#{&1}")

  def validate(%{"kind" => "ui.schedule.focus"} = obj),
    do: focus_intent(obj, "id", "sched_", &"/schedules?id=#{&1}")

  def validate(%{"kind" => "ui.entry.focus"} = obj) do
    with {:ok, ref} <- string_field(obj, "ref"),
         :ok <- entry_focus_ref(ref) do
      {:ok, %{kind: "navigate", to: "/compendium/#{URI.encode(ref, &URI.char_unreserved?/1)}"}}
    end
  end

  def validate(%{"kind" => "ui.tincture.focus"} = obj) do
    with {:ok, publisher} <- string_field(obj, "publisher"),
         {:ok, name} <- string_field(obj, "name"),
         :ok <- check_id_shape(publisher, "ui.tincture.focus", "publisher"),
         :ok <- check_id_shape(name, "ui.tincture.focus", "name") do
      path =
        "/?publisher=#{URI.encode_www_form(publisher)}" <>
          "&tincture_name=#{URI.encode_www_form(name)}"

      {:ok, %{kind: "navigate", to: path}}
    end
  end

  def validate(%{"kind" => "ui.mcp_server.focus"} = obj) do
    with {:ok, name} <- string_field(obj, "name") do
      {:ok, %{kind: "navigate", to: "/programs?name=#{URI.encode_www_form(name)}"}}
    end
  end

  def validate(%{"kind" => kind}), do: {:error, "unknown kind: #{inspect(kind)}"}

  defp focus_intent(obj, key, prefix, path_fn) do
    with {:ok, id} <- string_field(obj, key),
         :ok <- check_id_shape(id, "focus", key),
         :ok <- check_prefix(id, prefix, key) do
      {:ok, %{kind: "navigate", to: path_fn.(id)}}
    end
  end

  defp string_field(obj, key) do
    case Map.get(obj, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "requires non-empty string '#{key}'"}
    end
  end

  # A page path as the console spells one: absolute, without scheme or
  # host, no dot segments, unreserved characters and percent-escapes in
  # the segments, and an optional query string. Whether the console serves
  # it is the web adapter's decision (`PrismWeb.Nav.page?/1`).
  @page_path ~r{\A/(?:[\w.~%-]+(?:/[\w.~%-]+)*/?)?(?:\?[\w.~%=&+-]*)?\z}

  defp check_page_path(path) do
    segments = path |> String.split("?", parts: 2) |> hd() |> String.split("/")

    if Regex.match?(@page_path, path) and not Enum.any?(segments, &(&1 in [".", ".."])),
      do: :ok,
      else: {:error, "ui.navigate: path #{inspect(path)} is not a page path"}
  end

  # The clipboard is the one action whose output leaves the browser: whatever
  # lands there can be pasted anywhere, and a terminal treats a carriage
  # return or a trailing newline as Enter — so model-written text ending in
  # one runs on paste without a second keystroke. Newlines and tabs inside
  # the text stay (a pasted code block needs them); what goes is every other
  # C0 control character, and any run of them at the end.

  defp sanitize_clipboard(text) do
    text
    |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/, "")
    |> String.trim_trailing("\n")
  end

  # Accept an entry's reference (`r:publisher.name:version`), validated by
  # its owner, or a bare dotted name.

  defp entry_focus_ref(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, _} -> :ok
      {:error, _} -> check_id_shape(ref, "ui.entry.focus", "ref")
    end
  end

  defp check_id_shape(value, kind, key) do
    if Regex.match?(@id_re, value) do
      :ok
    else
      {:error, "#{kind}: #{key} #{inspect(value)} contains disallowed characters"}
    end
  end

  defp check_prefix(value, prefix, key) do
    if String.starts_with?(value, prefix) do
      :ok
    else
      {:error, "focus.#{key} #{inspect(value)} must start with #{prefix}"}
    end
  end
end
