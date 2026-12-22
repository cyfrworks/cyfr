# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Share do
  @moduledoc """
  The sharing sheet, which only the system layer draws: one of the
  person's own vault entries, or one of their tinctures, offered to
  everyone on this CYFR or to one shared thread they sit in, a pair
  included, with two optional daily caps. The threads are the ones the
  prompt names (`threads`), each under the name the person reads; there
  is no list of people to pick. The person's confirm of the sheet is the
  share: nothing else makes one. A tincture's card, what a visit reaches
  and spends, is the share's own confirmation (`Sanctum.Shares`), drawn
  on the sheet when it asks; while a thread is chosen the sheet says the
  chat will show the tincture's line.

  The caps start empty. Empty is no limit, `0` admits no use, and a
  number is the most requests that day, per person or by everyone
  together. The sheet says what a share to everyone means while it is
  chosen, each fact while it is true: to anyone, that with no cap anyone on
  this CYFR may use it without limit; to the platform administrator, that
  it is also what each new person's Aqua uses when it fits. It reads the
  choice from the form's last change (`choice`), which the system layer
  keeps on the shown prompt once `choice/2` has held it to the form.

  `args/2` holds what the sheet sent to `share.create`'s arguments before
  anything is dispatched, through `audience/2` and `caps/1`, which the
  Vault page's audience and caps changes read too; which entry may be
  shared, and to whom, is the operation's to decide. The sheet holds no
  value of the entry and asks for none.

  A page opens the sheet with `prompt/3` for an entry `shareable?/1`
  admits or a tincture of the person's own, offering the threads
  `threads/1` reads. The administrator's setup opens it preset `:setup`:
  everyone, with a daily cap per person filled in. Aqua's offer and a
  chat's insert open it preset `{:thread, id}`: that chat,
  when the sheet offers it. A preset only starts the sheet's choice, held
  to the form like any change (`choice/2`), and what is made is what the
  sheet shows when it is confirmed (`args/2`). A prompt's id names its
  source and a preset thread (`prompt/3`), so sheets of one tincture for
  two chats are two prompts, each confirmed alone.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [field_class: 0]

  require Logger

  @everyone "everyone"
  # A cap is a count: no longer text is one, so none is kept.
  @field_max 32
  @uncapped "Shared with everyone and no cap, anyone on this CYFR may use it without limit."
  @newcomers "You administer this CYFR, so a key you share with everyone is also what each " <>
               "new person's Aqua uses when it fits"
  @thread "shared_thread:"
  @entry_warning [
    "You are responsible for following the provider's terms when sharing this entry.",
    "What recipients send reaches the provider as you.",
    "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
  ]
  @tincture_warning [
    "Whoever visits it runs it as you, in your athanor, on your answers, keys and budget.",
    "You can revoke the share at any time."
  ]
  @chat "The chat will show it: a line there carries its link."
  # The administrator's setup's daily cap per person, until it is decided.
  @setup_person_daily 50

  attr :id, :string, required: true
  attr :prompt, :map, required: true
  attr :administrator, :boolean, required: true
  attr :myself, :any, required: true
  attr :choice, :map, default: %{}
  attr :sharing, :boolean, default: false

  @doc """
  The sheet's form: the audience, the two caps and what they mean. While
  the share it sent waits for its proof (`sharing`), its choice is shown
  as it was sent and cannot be changed.
  """
  def sheet(assigns) do
    ~H"""
    <form
      id={"#{@id}-share"}
      phx-submit="share_create"
      phx-change="share_change"
      phx-target={@myself}
      class="space-y-3"
      data-test="share-sheet"
    >
      <input type="hidden" name="prompt_id" value={@prompt.id} />
      <div class="space-y-1 text-label text-text-secondary" data-test="share-warning">
        <p :for={line <- warning(@prompt.subject)}>{line}</p>
      </div>
      <fieldset class="space-y-1" data-test="share-audience" disabled={@sharing}>
        <legend class="text-note font-semibold">Share {@prompt.subject.name} with</legend>
        <label class="flex min-h-11 items-center gap-3 text-read">
          <input
            type="radio"
            name="audience"
            value={everyone()}
            checked={@choice["audience"] == everyone()}
            required
          />
          <span>Everyone on this CYFR</span>
        </label>
        <label
          :for={thread <- @prompt.subject.threads}
          class="flex min-h-11 items-center gap-3 text-read"
        >
          <input
            type="radio"
            name="audience"
            value={thread_value(thread.id)}
            checked={@choice["audience"] == thread_value(thread.id)}
            data-thread={thread.id}
          />
          <span class="min-w-0">{thread.name}</span>
        </label>
        <p
          :if={@prompt.subject.threads == []}
          class="text-label text-text-secondary"
          data-test="share-no-threads"
        >
          You are in no shared thread, so it can be shared with everyone alone.
        </p>
        <p
          :if={chat_shown?(@prompt.subject, @choice)}
          class="text-label text-text-secondary"
          data-test="share-chat"
        >
          {chat_words()}
        </p>
      </fieldset>
      <fieldset class="space-y-2" data-test="share-caps" disabled={@sharing}>
        <legend class="text-note font-semibold">Daily caps</legend>
        <div class="grid grid-cols-2 items-end gap-3">
          <label class="block text-label text-text-secondary">
            Each person, per day
            <input
              type="number"
              name="person_daily"
              value={@choice["person_daily"]}
              min="0"
              step="1"
              inputmode="numeric"
              data-test="share-person-daily"
              class={["mt-1 w-full", field_class()]}
            />
          </label>
          <label class="block text-label text-text-secondary">
            Everyone together, per day
            <input
              type="number"
              name="total_daily"
              value={@choice["total_daily"]}
              min="0"
              step="1"
              inputmode="numeric"
              data-test="share-total-daily"
              class={["mt-1 w-full", field_class()]}
            />
          </label>
        </div>
        <p class="text-label text-text-secondary" data-test="share-caps-meaning">
          An empty cap is no limit. 0 admits no use. A number is the most requests that day; a day ends at midnight UTC.
        </p>
        <p
          :if={everyone_words(@administrator, @prompt.subject, @choice)}
          class="text-label text-text-secondary"
          data-test="share-everyone"
        >
          {everyone_words(@administrator, @prompt.subject, @choice)}
        </p>
      </fieldset>
    </form>
    """
  end

  @doc """
  `share.create`'s arguments for what the sheet of `subject` sent: the
  entry or tincture the prompt names, the audience chosen, everyone or one
  of the prompt's threads, and each cap typed, a whole number, absent
  when left empty. `{:error, sentence}` for anything else, with nothing
  dispatched.
  """
  @spec args(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def args(%{threads: threads} = subject, params) when is_map(params) do
    with {:ok, audience} <- audience(params["audience"], threads),
         {:ok, caps} <- caps(params) do
      {:ok,
       subject
       |> source_arg()
       |> Map.merge(audience)
       |> Prima.MapUtil.put_present("person_daily", caps["person_daily"])
       |> Prima.MapUtil.put_present("total_daily", caps["total_daily"])}
    end
  end

  @doc """
  The audience a choice names, as `share.create` and `share.set_audience`
  take it: `"everyone"`, or `"shared_thread:<id>"` for one of `threads`, the
  person's own. `{:error, sentence}` for anything else.
  """
  @spec audience(term(), [%{id: String.t()}]) :: {:ok, map()} | {:error, String.t()}
  def audience(@everyone, _threads), do: {:ok, %{"audience" => "everyone"}}

  def audience(@thread <> id, threads) do
    if Enum.any?(threads, &(&1.id == id)),
      do: {:ok, %{"audience" => "thread", "thread_id" => id}},
      else: no_audience()
  end

  def audience(_chosen, _threads), do: no_audience()

  @doc "The choice that names `audience`, as `audience/2` reads it."
  @spec audience_value(map()) :: String.t()
  def audience_value(%{"audience" => "thread", "thread_id" => id}) when is_binary(id),
    do: @thread <> id

  def audience_value(%{"audience" => audience}), do: to_string(audience)

  @doc """
  The choice a change of the sheet of `subject` sent, held to the form:
  the audience, one the sheet offers, and the two caps, each a string of
  at most #{@field_max} bytes, nothing else. `:error` when any of them is
  not, and nothing of that change is kept: the form never sends one.
  """
  @spec choice(map(), %{threads: [%{id: String.t()}]}) :: {:ok, map()} | :error
  def choice(params, %{threads: threads}) when is_map(params) do
    choice = Map.take(params, ["audience", "person_daily", "total_daily"])
    if Enum.all?(choice, &field?(&1, threads)), do: {:ok, choice}, else: :error
  end

  defp field?({"audience", value}, threads), do: match?({:ok, _}, audience(value, threads))
  defp field?({_cap, value}, _threads), do: is_binary(value) and byte_size(value) <= @field_max

  @doc """
  Both daily caps as typed, `person_daily` and `total_daily`: each a whole
  number, or nil when left empty, which is no limit. `{:error, sentence}`
  for anything else.
  """
  @spec caps(map()) :: {:ok, map()} | {:error, String.t()}
  def caps(params) when is_map(params) do
    with {:ok, person} <- cap(params["person_daily"]),
         {:ok, total} <- cap(params["total_daily"]),
         do: {:ok, %{"person_daily" => person, "total_daily" => total}}
  end

  defp source_arg(%{tincture: reference}), do: %{"tincture" => reference}
  defp source_arg(%{entry_id: entry_id}), do: %{"entry_id" => entry_id}

  defp no_audience,
    do: {:error, "Choose who it is shared with: everyone, or one of your threads."}

  defp cap(nil), do: {:ok, nil}

  defp cap(text) when is_binary(text) do
    case String.trim(text) do
      "" ->
        {:ok, nil}

      trimmed ->
        case Integer.parse(trimmed) do
          {number, ""} when number >= 0 -> {:ok, number}
          _not_a_count -> cap_refused()
        end
    end
  end

  defp cap(_other), do: cap_refused()

  defp cap_refused,
    do: {:error, "A cap is a whole number of requests a day, or empty for no limit."}

  defp everyone, do: @everyone
  defp thread_value(id), do: audience_value(%{"audience" => "thread", "thread_id" => id})

  # What sharing the source means, before any audience is chosen: a key's
  # provider and its terms, or that a tincture's visitor runs it as its
  # owner.
  defp warning(%{tincture: _reference}), do: @tincture_warning
  defp warning(_entry), do: @entry_warning

  # A tincture shared with a chat writes its line there, which the sheet
  # says while a thread is chosen; a key's share writes none.
  defp chat_shown?(%{tincture: _reference}, %{"audience" => @thread <> _id}), do: true
  defp chat_shown?(_subject, _choice), do: false

  defp chat_words, do: @chat

  # What a share to everyone means, said only while everyone is chosen and
  # each part only while it is true: no limit while both caps are empty, and
  # to the platform administrator that newcomers' Aqua uses a key, capped
  # or not. A cap that is not a count is not empty. Nil when nothing applies.
  defp everyone_words(administrator, subject, %{"audience" => @everyone} = choice) do
    uncapped = caps(choice) == {:ok, %{"person_daily" => nil, "total_daily" => nil}}

    case {administrator and not Map.has_key?(subject, :tincture), uncapped} do
      {false, false} -> nil
      {false, true} -> @uncapped
      {true, false} -> @newcomers <> "."
      {true, true} -> @uncapped <> " " <> @newcomers <> ", with no limit unless you set one."
    end
  end

  defp everyone_words(_administrator, _subject, _choice), do: nil

  @doc """
  Whether the store would share `entry`, as `vault.list` answers it: the
  rule of `Arca.Shares.eligible/1`. The operation decides again.
  """
  @spec shareable?(map()) :: boolean()
  def shareable?(%{status: "active", attach_only: true, kind: kind, destination: %{} = to}),
    do:
      kind in Prima.CredentialKinds.shareable() and Map.get(to, "methods", []) != [] and
        Map.get(to, "paths", []) != []

  def shareable?(_entry), do: false

  @doc """
  The person's active shared threads as the sheet offers them, each
  `%{id, name}` by the name the share's card gives it
  (`Sanctum.Shares.chats/1`), so two chats of one title read apart. A
  read that fails offers none, said in the log.
  """
  @spec threads(Phoenix.LiveView.Socket.t()) :: [%{id: String.t(), name: String.t()}]
  def threads(socket) do
    case read_threads(socket) do
      {:ok, chats} -> chats
      {:error, _reason} -> []
    end
  end

  @doc """
  The same, or why they could not be read (said in the log), for a page
  that tells a failed read from none (`PrismWeb.VaultLive`).
  """
  @spec read_threads(Phoenix.LiveView.Socket.t()) ::
          {:ok, [%{id: String.t(), name: String.t()}]} | {:error, term()}
  def read_threads(socket) do
    case Sanctum.Shares.chats(socket.assigns.context) do
      {:ok, chats} ->
        {:ok, chats}

      {:error, reason} = error ->
        Logger.warning("[PrismWeb.SystemLayer.Share] the chats failed: #{inspect(reason)}")
        error
    end
  end

  @typedoc "Where a sheet's choice starts (`drawn/1`)."
  @type preset :: :setup | :everyone | {:thread, String.t()}

  @doc """
  The system layer's prompt for sharing `source`, an entry (its `id` and
  `name`) or a tincture (`tincture`, its reference `t:<publisher>.<name>`,
  and `name`), with everyone or one of `threads`. `preset` `:setup` starts
  the sheet at the administrator's setup's choice, `:everyone` (a
  tincture's alone) at everyone with the caps empty, and `{:thread, id}` at that thread. The
  prompt's id is `share-` and a digest of the source and the preset
  thread, if any: one id for one source and thread, whatever their
  length.
  """
  @spec prompt(map(), [map()], preset() | nil) :: map()
  def prompt(source, threads, preset \\ nil) do
    {key, value} = source_of(source)
    subject = %{key => value, name: source.name, threads: threads}

    %{
      id: prompt_id(value, preset),
      kind: :share,
      action: :credential_sharing,
      subject: if(preset, do: Map.put(subject, :preset, preset), else: subject)
    }
  end

  defp source_of(%{tincture: reference}), do: {:tincture, reference}
  defp source_of(%{id: id}), do: {:entry_id, id}

  # A reference and a thread's id together may pass the layer's bound on
  # an id (`PrismWeb.SystemLayer.Prompt`): the id is a digest of the two,
  # one length whatever they are. The source's length leads it, so no
  # source and thread read as another pair.
  defp prompt_id(source, {:thread, thread}), do: digest_id(source, thread)
  defp prompt_id(source, _preset), do: digest_id(source, "")

  defp digest_id(source, thread) do
    pair = <<byte_size(source)::32, source::binary, thread::binary>>
    "share-" <> Prima.Digest.sha256_hex(pair)
  end

  @doc "What the page a sheet was opened from says once its share is made."
  @spec made(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def made(socket), do: Phoenix.LiveView.put_flash(socket, :info, "Shared.")

  @doc """
  Whether `preset` is one a share prompt of `source` may carry: the
  administrator's setup's (`:setup`), a thread's (`{:thread, id}`), or,
  for a tincture's share alone, everyone (`:everyone`).
  """
  @spec preset?(term(), map()) :: boolean()
  def preset?(:setup, _source), do: true
  def preset?(:everyone, source), do: Map.has_key?(source, :tincture)
  def preset?({:thread, id}, _source), do: is_binary(id) and id != ""
  def preset?(_other, _source), do: false

  @doc """
  The choice the sheet of the shown `prompt` draws: the form's last change
  the layer kept, else the prompt's preset held to the form (a thread's
  only while the sheet offers it), else none.
  """
  @spec drawn(map()) :: map()
  def drawn(%{choice: %{} = choice}), do: choice

  def drawn(%{subject: %{preset: :setup, threads: threads}}) do
    {:ok, choice} =
      choice(
        %{
          "audience" => @everyone,
          "person_daily" => Integer.to_string(@setup_person_daily),
          "total_daily" => ""
        },
        %{threads: threads}
      )

    choice
  end

  def drawn(%{subject: %{preset: :everyone}}), do: %{"audience" => @everyone}

  def drawn(%{subject: %{preset: {:thread, id}, threads: threads}}) do
    if Enum.any?(threads, &(&1.id == id)), do: %{"audience" => thread_value(id)}, else: %{}
  end

  def drawn(_prompt), do: %{}
end
