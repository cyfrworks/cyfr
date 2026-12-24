# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Question do
  @moduledoc """
  A question as its card draws it, which only the system layer does: a
  frame of CYFR's own around the line a run asks to cross
  (`Prima.Question.Line`) and the reagent's words.

  The frame is fixed in place. Its heading is one sentence of CYFR's
  around the names (`headline/1`), by the line's kind: who started the
  run by its short name in italics (`name/1`), "wants" the reagent's name
  in bold, then what it wants to do:

    * `http`: "to reach" the host;
    * `credential`: "to use" the need "at" the host or provider, with the
      entries that fit it to choose from (`entries/1`);
    * `storage`: the act, the actual path and "under" the declared path
      an answer that lasts covers;
    * `secret`: "to read the secret" the need "itself", in the strongest
      words the layer has: the reagent holds the value, and its run then
      starts no reagent and calls no tool;
    * `tool`: a turn's tool, by its key, the person's Aqua asking;
    * `ask`: "is trying to use" the reagent "to" its declared action, by
      its title, "and it will" this run's summary, the developer's words
      drawn apart from CYFR's, so a summary that reads like CYFR speaking
      is still seen as the reagent's.

  Every part is plain escaped text. Under it, for a turn's question, the
  title of the thread it asks from, which Aqua may have worded: a quoted
  name in the line's own plain weight, cut short, the whole of it in its
  tooltip, so it is not read as CYFR's own words. Then Details, closed as
  each card opens and left as the person sets it while the card is shown,
  and beside it the time the question still waits, which the browser
  counts down each second from the deadline. Opened, Details shows the exact
  operation of this one call, as plain escaped text with its line breaks
  kept, set apart by its own border, in a region of a fixed height that
  scrolls on its own, so no length of text moves the frame or the
  choices, and text that reads like a button stays text inside the
  block. Masking is said. Then, each with its label, the full names the
  sentence shortens: who started it by its kind and publisher
  (`caller_words/1`), the reagent with its publisher, so a reagent named
  like CYFR is seen for what it is, and until when it waits, in the
  person's own time. A question its run left (`left`) waits for no
  deadline: its card draws neither the time left nor until when, and
  says instead that the attempt ended at the question, guessing no
  reason and promising no next run.

  A visit's card (a shared tincture run as its owner's for another
  person, `Opus.Tincture`) starts its sentence with the person visiting,
  "Vera is using weather, which wants ...", names them in Details, and,
  left, says they wait. A card of a
  tincture shared now says that an answer that lasts serves everyone it
  is shared with.

  A `credential` or `secret` line's card lists the entries that fit its
  need as the question's owner ranks them (`Sanctum.Questions`): the ones
  this caller's answers already allow first, each marked, and the
  athanor's default for the provider marked as a suggestion: those marks
  are words beside an entry, read again with the card, and select
  nothing. The card never chooses an entry for the person (`selected/1`):
  one entry offered is the one an allow names, there being nothing to
  choose; of several, none is selected until the person presses one,
  except the entry the run named as its connection, which its caller
  chose, selected while it is still offered. A card with no fitting
  entry, or with several and none selected, offers no allow, by button
  or by key. The entries are read again whenever the layer reads the
  question again (`reconcile/2`): a selected entry no longer offered is
  dropped and said, and nothing takes its place.

  The choices (`offered/1`, each named for the answer it sends,
  `answer/1`), under "Allow this?", in a group named for the caller that
  started the run ("For you", "For *q-asker*"): "This time only", which
  lets this one call through and keeps nothing; "For the next … minutes",
  the number the person's to change, which covers what "Always" does
  until they are over, counted from the answer; and "Always", which
  covers this caller alone. No card offers an answer for every caller.
  Under them, where "Always" is offered, one line says what it covers and
  where it is taken back (`lasting_words/2`); on a line for which another
  entry is allowed already it promises no later call, since a run that
  names no entry then asks (`Sanctum.Questions`). A
  question its run left (`left`, nobody watching it) takes "Always"
  alone, and its words say that "Don't allow" keeps nothing. A
  caller CYFR does not know cannot be named in an
  answer that lasts, so its card offers "This time only" alone. Once an
  answer that lasts is refused because no installed version of the
  reagent stands for it, the card offers only "This time only"
  (`once_only`, kept on the shown prompt by the layer, so it ends with
  the prompt) and says so in words read from the card as it stands
  (`said/1`), so a card read again as left says what is left. The card's "Don't
  allow" is no, once (`dismissal/0`). A card whose last read
  failed decides nothing: it offers no answer, "Don't allow" included,
  and its footer offers to read it again.

  No button is drawn filled, so no answer, the one that lasts least of
  all, looks like the card's default.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [button_class: 1, field_class: 0, local_time: 1]
  import PrismWeb.DisplayHelpers, only: [truncate: 2]
  import PrismWeb.Drawings, only: [icon: 1]

  alias Phoenix.LiveView.JS
  alias Prima.Question.{Caller, Line}

  @once "allow_once"
  @minutes "allow_minutes_this_caller"
  @always "allow_always_this_caller"

  # The most minutes an allow may last that ends after them: a day.
  @most_minutes 1440

  # A left card's words for its Don't allow (`left_words/1`).
  @left_no "Don't allow keeps nothing."

  # The lines whose allow names an entry: the need's material crosses.
  @with_entry [:credential, :secret]

  @doc """
  The card's kept choice: whether only an answer given once is left
  (`once_only`, from a refusal of the store), and the entry selected
  (`entry`, an own entry's or a share's identity): the person's own
  press, or, as the card is first drawn, the entry the run named, which
  its caller chose; nil otherwise. The card holds it from then on while
  it is offered (`reconcile/3`). Whether the card dropped a selection a
  read no longer offered (`dropped`), for the card's life until the
  person selects an entry themselves.
  """
  @spec choice(map()) :: %{once_only: boolean(), entry: map() | nil, dropped: boolean()}
  def choice(%{choice: choice}), do: choice
  def choice(%{subject: subject}), do: %{once_only: false, entry: named(subject), dropped: false}

  defp named(subject) do
    case Enum.find(Map.get(subject, :entries, []), & &1.named) do
      nil -> nil
      entry -> identity(entry)
    end
  end

  @doc """
  The entry an allow of the card names: the one selected
  (`choice/1`), else the one entry offered, there being nothing to
  choose; nil when several are offered and none is selected, or none.
  A card names its one entry by itself only until it has dropped a
  selection: from then on only the person's own selection names one.
  """
  @spec selected(map()) :: map() | nil
  def selected(%{subject: subject} = prompt) do
    choice = choice(prompt)

    case {choice.entry, Map.get(subject, :entries, [])} do
      {%{} = entry, _entries} -> entry
      {nil, [only]} -> if Map.get(choice, :dropped, false), do: nil, else: identity(only)
      {nil, _entries} -> nil
    end
  end

  @entry_gone "The selected entry is no longer one this question can use."

  @doc """
  The card `held` as a fresh read of the same question (`read`, a prompt
  of `PrismWeb.SystemLayer.Prompt.question/1`) draws it: the read's
  contents, with what only the layer holds kept (the words said on it,
  its selected entry). The entry selected stays
  selected while the read still offers it; one the read no longer offers
  is dropped, said, and nothing is selected in its place, the one entry
  left included, for the card's life until the person selects one
  (`dropped`); so is an entry the card named as its only one, and a card
  read again while it showed none selected names its one entry by itself
  no more. What the card
  offers is the read's: only answers given once are left (`once_only`)
  only when `refused?`, the read that follows the store's refusal of an
  answer that lasts; any later read offers what the question allows
  then.
  """
  @spec reconcile(map(), map(), boolean()) :: map()
  def reconcile(held, read, refused? \\ false) do
    %{entry: entry, once_only: once_only} = choice = choice(held)
    shown = selected(held)
    read = Map.merge(read, Map.take(held, [:said]))
    once_only = refused? and once_only

    if is_nil(shown) or offers?(read, shown),
      do:
        Map.put(read, :choice, %{
          choice
          | once_only: once_only,
            entry: entry,
            dropped: Map.get(choice, :dropped, false) or is_nil(shown)
        }),
      else:
        read
        |> Map.put(:choice, %{once_only: once_only, entry: nil, dropped: true})
        |> Map.put(:said, @entry_gone)
  end

  @doc """
  The words said on the card: a refusal's, else, once only an answer
  given once is left, what the card offers as it stands now
  (`once_only_words/1`).
  """
  @spec said(map()) :: String.t() | nil
  def said(%{kind: :question} = prompt) do
    cond do
      Map.get(prompt, :said) -> prompt.said
      choice(prompt).once_only -> once_only_words(prompt)
      true -> nil
    end
  end

  def said(prompt), do: Map.get(prompt, :said)

  defp offers?(%{subject: subject}, entry),
    do: Enum.any?(Map.get(subject, :entries, []), &(identity(&1) == entry))

  @doc "An offered entry's identity, as an allow names it."
  @spec identity(map()) :: %{vault_entry_id: String.t()} | %{share_id: String.t()}
  def identity(%{vault_entry_id: id}), do: %{vault_entry_id: id}
  def identity(%{share_id: id}), do: %{share_id: id}

  @doc "An entry's identity as the card's buttons carry it: `vault_entry_id:<id>` or `share_id:<id>`."
  @spec entry_value(map()) :: String.t()
  def entry_value(%{vault_entry_id: id}), do: "vault_entry_id:" <> id
  def entry_value(%{share_id: id}), do: "share_id:" <> id

  @doc """
  The entry of the card's `value` (`entry_value/1`), when the card offers
  it; `:error` otherwise.
  """
  @spec offered_entry(map(), term()) :: {:ok, map()} | :error
  def offered_entry(%{subject: subject}, value) when is_binary(value) do
    case Enum.find(Map.get(subject, :entries, []), &(entry_value(&1) == value)) do
      nil -> :error
      entry -> {:ok, identity(entry)}
    end
  end

  def offered_entry(_prompt, _value), do: :error

  @doc """
  The choices the card offers, in their order, by the names its buttons
  carry. The layer sends no other.
  """
  @spec offered(map()) :: [String.t()]
  def offered(%{subject: subject} = prompt) do
    cond do
      Map.get(prompt, :unread, false) -> []
      Map.get(prompt, :gone, false) -> []
      entry_line?(subject) and selected(prompt) == nil -> []
      left?(subject) and (choice(prompt).once_only or not known_caller?(subject)) -> []
      left?(subject) -> [@always]
      choice(prompt).once_only -> [@once]
      known_caller?(subject) -> [@once, @minutes, @always]
      true -> [@once]
    end
  end

  @doc """
  The `question.answer` JSON a choice `offered/1` names
  (`Prima.Question.Answer`): this time only, for the next `minutes`, as
  the card's field sent them, counted from now, or always for this
  caller. Minutes that are no whole number the card takes are an error,
  as the card says it.
  """
  @spec answer(String.t(), term()) :: {:ok, map()} | {:error, String.t()}
  def answer(choice, minutes \\ nil)

  def answer(@once, _minutes), do: {:ok, %{"effect" => "allow", "lasts" => "once"}}
  def answer(@always, _minutes), do: {:ok, lasting("always")}

  def answer(@minutes, minutes) do
    case is_binary(minutes) and Integer.parse(minutes) do
      {minutes, ""} when minutes in 1..@most_minutes ->
        until = DateTime.utc_now() |> DateTime.add(minutes, :minute) |> DateTime.to_iso8601()
        {:ok, lasting(%{"until" => until})}

      _untaken ->
        {:error, "Enter a whole number of minutes, from 1 to #{@most_minutes}."}
    end
  end

  defp lasting(lasts), do: %{"effect" => "allow", "lasts" => lasts, "covers" => "this_caller"}

  @doc """
  The `entry` argument an allow of the card sends: the chosen entry's
  identity, as `question.answer` takes it, on a line that names one; nil
  on any other.
  """
  @spec entry_arg(map()) :: map() | nil
  def entry_arg(%{subject: subject} = prompt) do
    case entry_line?(subject) && selected(prompt) do
      %{vault_entry_id: id} -> %{"vault_entry_id" => id}
      %{share_id: id} -> %{"share_id" => id}
      _none -> nil
    end
  end

  @doc "The answer the card's \"Don't allow\" gives: no, once."
  @spec dismissal() :: map()
  def dismissal, do: %{"effect" => "deny", "lasts" => "once"}

  @doc """
  The card's sentence once an answer that lasts is refused because no
  installed version of the reagent stands for it: what the card then
  offers, by what is on it now (`offered/1`): "This time only" is promised
  only while the card offers it. A question its run left takes no answer
  given once, so its card is left with no alone.
  """
  @spec once_only_words(map()) :: String.t()
  def once_only_words(%{subject: subject} = prompt) do
    cannot = "No installed version asks for this permission in these words, so this answer "

    cond do
      left?(subject) ->
        cannot <> "cannot be kept, and its run has stopped: you can only not allow it."

      @once in offered(prompt) ->
        cannot <> "cannot be kept: you can still allow it this time only, or not allow it."

      true ->
        cannot <> "cannot be kept: you can only not allow it."
    end
  end

  @doc "The line a card asks about, read from its text; nil for a text that is no line."
  @spec line(map()) :: Line.t() | nil
  def line(%{line: text}) do
    case Line.decode(text) do
      {:ok, line} -> line
      {:error, _unknown} -> nil
    end
  end

  def line(_subject), do: nil

  defp entry_line?(subject), do: match?({kind, _} when kind in @with_entry, line(subject))

  defp left?(subject), do: Map.get(subject, :state) == "left"

  # How the developer's words inside CYFR's sentence are drawn.
  @developer "font-normal text-status-warning"
  # How the names CYFR reads off the line are drawn.
  @named "font-mono text-text-primary [overflow-wrap:anywhere]"

  attr :subject, :map, required: true

  @doc """
  The card's heading, one sentence of CYFR's around the names, by the
  line's kind (the module doc). CYFR's own words are plain weight; a
  reagent's own words are drawn apart from them. Every part is plain
  escaped text: nothing in a reagent's words is read as markup.
  """
  def headline(assigns) do
    line = line(assigns.subject)
    visitor = visitor(assigns.subject)

    {caller, verb} =
      said_by(name(assigns.subject.caller, caller_name(assigns.subject)), line, visitor)

    assigns =
      assign(assigns,
        visitor: visitor,
        caller: caller,
        verb: verb,
        line: line,
        kind: line && elem(line, 0),
        developer: @developer,
        named: @named
      )

    ~H"""
    <span data-test="question-headline">
      <%= if @visitor do %>
        <em class="italic" data-test="question-visitor">{@visitor}</em> is using
      <% end %>
      <em :if={@caller} class="italic" data-test="question-caller">{@caller}</em>{@verb}
      <%= case @line do %>
        <% {:http, host} -> %>
          <.reagent subject={@subject} />
          to reach <span
            class={@named}
            data-test="question-host"
          >{host}</span>.
        <% {:credential, {need, target}} -> %>
          <.reagent subject={@subject} /> to use
          <span
            class={@named}
            data-test="question-need"
          >{need}</span>
          at <span class={@named} data-test="question-host">{target}</span>.
        <% {:storage, {act, pattern}} -> %>
          <.reagent subject={@subject} /> to
          <span
            class={@named}
            data-test="question-act"
          >{elem(Line.act_words(act), 0)}</span><span class={@named} data-test="question-path">{" " <> actual_path(@subject, act)}</span>{elem(
            Line.act_words(act),
            1
          )}, under <span
            class={@named}
            data-test="question-pattern"
          >{pattern}</span>.
        <% {:secret, need} -> %>
          <.reagent subject={@subject} /> to read the secret
          <span
            class={@named}
            data-test="question-need"
          >{need}</span> itself.
        <% {:tool, key} -> %>
          to use the tool <span class={@named} data-test="question-tool">{key}</span>.
        <% _ask -> %>
          trying to use <.ask_words subject={@subject} developer={@developer} />
      <% end %>
    </span>
    """
  end

  attr :subject, :map, required: true

  defp reagent(assigns) do
    ~H"""
    <strong class="font-bold" data-test="question-reagent-name">{@subject.name}</strong>
    """
  end

  attr :subject, :map, required: true
  attr :developer, :string, required: true

  # A declared `ask`: the action's title and this run's summary, the
  # developer's words.
  defp ask_words(assigns) do
    summary = String.trim_trailing(assigns.subject.summary)

    assigns =
      assign(assigns,
        summary: summary,
        joined: if(summary != "", do: " and it will "),
        stop: if(ends_unstopped?(summary), do: ".")
      )

    ~H"""
    <.reagent subject={@subject} />
    to <span
      class={@developer}
      data-test="question-title"
    >{@subject.title}</span>{@joined}<span
      :if={@summary != ""}
      class={@developer}
      data-test="question-summary"
    >{@summary}</span>{@stop}
    """
  end

  # The path a storage call acts on, from its operation (`<act> <path>`).
  defp actual_path(%{operation: operation}, act) do
    case String.split(operation, " ", parts: 2) do
      [^act, path] -> path
      _other -> operation
    end
  end

  # The sentence's subject and its verb: "You want", or the caller's
  # name, drawn apart, then " wants"; for a declared `ask`, "You are" or
  # " is" (trying to use). The card's own words for a caller start the
  # sentence with a capital; a caller's own name is written as it is. A
  # visit's sentence starts with its visitor ("Vera is using weather,
  # which wants ...").
  defp said_by(name, line, nil), do: subject(name, line)

  defp said_by(name, line, _visitor) do
    {caller, verb} = subject(name, line)
    {caller, "," <> String.replace_prefix(verb, " ", " which ")}
  end

  defp subject(name, {:ask, _action}), do: subject(name, "are", "is")
  defp subject(name, _line), do: subject(name, "want", "wants")

  defp subject(:you, you, _them), do: {nil, "You " <> you}
  defp subject({:named, name}, _you, them), do: {name, " " <> them}
  defp subject({:words, words}, _you, them), do: {capital(words), " " <> them}

  @doc """
  Who started a run, by the name a person knows it by: `:you`; a tincture
  or an assistant by its own name alone (`{:named, "q-asker"}`), which
  Details names in full (`caller_words/2`); and any other caller by the
  card's words for it, with the name read for it where there is one
  (`{:words, "the schedule nightly"}`).
  """
  @spec name(String.t(), String.t() | nil) :: :you | {:named, String.t()} | {:words, String.t()}
  def name(text, caller_name \\ nil) do
    case Caller.decode(text) do
      {:ok, :person} -> :you
      {:ok, {:agent, name}} -> {:named, name}
      {:ok, {:tincture, ref}} -> {:named, app_name(ref)}
      _other -> {:words, caller_words(text, caller_name)}
    end
  end

  # A tincture's own name, from its reference (`<publisher>.<name>`) as the
  # reference's owner reads it: a publisher may hold dots, a name none.
  defp app_name(ref) do
    case Prima.EntryRef.parse("t:" <> ref) do
      {:ok, %Prima.EntryRef{name: name}} -> name
      {:error, _unread} -> ref
    end
  end

  defp capital(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # The card ends the sentence with a full stop unless the reagent's last
  # words end it already, past any white space (the summary is drawn with
  # none at its end): after the summary, or after the title when there is
  # no summary.
  defp ends_unstopped?(summary), do: not String.ends_with?(summary, [".", "!", "?"])

  @doc """
  Who started a run, from its caller's text (`Prima.Question.Caller`), as
  a person reads it: "you", the assistant's name, the tincture's publisher
  and name, a key, a schedule or a webhook by its kind and `caller_name`,
  the name the person reads for it (`Sanctum.Questions.pending/2`), and
  a device, or a key, schedule or webhook no name was read for, by its
  kind and the end of its id. `any`, a standing answer's caller, is
  anyone.
  """
  @spec caller_words(String.t(), String.t() | nil) :: String.t()
  def caller_words(text, caller_name \\ nil) do
    if text == Caller.any() do
      "anyone"
    else
      case Caller.decode(text) do
        {:ok, caller} -> words(caller, caller_name)
        {:error, _unread} -> "someone CYFR does not know"
      end
    end
  end

  defp words({:key, _id}, name) when is_binary(name), do: "the API key #{name}"

  defp words({:schedule, id}, name) do
    case Caller.schedule(id) do
      {id, true} -> "one run of " <> words({:schedule, id}, name)
      {_id, false} when is_binary(name) -> "the schedule #{name}"
      {id, false} -> "a schedule (#{short(id)})"
    end
  end

  defp words({:webhook, _id}, name) when is_binary(name), do: "the webhook #{name}"
  defp words(caller, _name), do: words(caller)

  defp words(:person), do: "you"
  defp words(:unknown), do: "someone CYFR does not know"
  defp words({:agent, name}), do: "the assistant #{name}"
  defp words({:tincture, name}), do: "the tincture #{name}"
  defp words({:device, id}), do: "a paired device (#{short(id)})"
  defp words({:key, id}), do: "an API key (#{short(id)})"
  defp words({:webhook, id}), do: "a webhook (#{short(id)})"

  # The end of an id, enough to tell two apart.
  defp short(id) do
    if String.length(id) > 8, do: "…" <> String.slice(id, -6, 6), else: id
  end

  defp known_caller?(%{caller: caller}), do: caller != Caller.encode(:unknown)

  defp caller_name(subject), do: Map.get(subject, :caller_name)

  # The person whose visit of a shared tincture ran, by their name; nil
  # for any other run.
  defp visitor(subject), do: Map.get(subject, :visitor)

  defp shared?(subject), do: Map.get(subject, :shared) == true

  attr :prompt, :map, required: true

  @doc """
  The card's body: a secret's warning, a left question's line, Details,
  holding the exact operation of this one call and the frame's line (who
  started it, the reagent with its publisher and, unless left, until when
  it waits, in the person's own time), and beside it, unless left, the
  time left.
  """
  def card(assigns) do
    assigns =
      assign(assigns,
        subject: assigns.prompt.subject,
        line: line(assigns.prompt.subject),
        unread: Map.get(assigns.prompt, :unread, false)
      )

    ~H"""
    <section
      data-test="question"
      data-ref={@subject.ref}
      data-line={@line && elem(@line, 0)}
      data-state={@subject.state}
    >
      <p
        :if={@subject.thread}
        class="mb-3 text-note text-text-secondary [overflow-wrap:anywhere]"
        data-test="question-thread"
      >
        In the thread
        <span title={@subject.thread}>“<bdi>{truncate(@subject.thread, 48)}</bdi>”</span>
      </p>
      <%!-- The strongest words the layer has: the value leaves CYFR's
        hands for the reagent's. --%>
      <p
        :if={match?({:secret, _need}, @line)}
        class="mb-3 rounded-lg bg-error-surface px-4 py-3 text-note text-status-error"
        data-test="question-secret-warning"
      >
        {@subject.name} would hold this secret's value itself. CYFR could no longer keep it to the
        requests it attaches it to: the reagent can send it anywhere its manifest reaches. After it
        reads the secret, this run starts no other reagent and calls no tool, and its output is
        masked of the value. Allow it only for a reagent you trust with this secret.
      </p>
      <%!-- The card's last read of the question failed: it offers
        nothing the store may no longer take, until a read answers. --%>
      <p :if={@unread} class="mb-3 text-note text-status-warning" data-test="question-unread">
        CYFR could not read this question again, so it offers no answer until it can.
      </p>
      <p :if={left?(@subject)} class="mb-3 text-note text-text-secondary" data-test="question-left">
        {left_words(visitor(@subject))}
      </p>
      <p
        :if={not left?(@subject)}
        class="mb-3 text-note text-text-secondary"
        data-test="question-at-zero"
      >
        If the time runs out, the work stops and this card then offers no more than "Always".
      </p>
      <%!-- An answer that lasts on a shared tincture's line serves
        everyone it is shared with, so the card says so. --%>
      <p
        :if={shared?(@subject)}
        class="mb-3 text-note text-status-warning"
        data-test="question-shared"
      >
        This tincture is shared: an answer that lasts here also lets everyone you shared it with
        through.
      </p>
      <div class="relative">
        <%!-- Closed as each card opens: a new question is a new element (its
          ref in its id), and once the person opens or closes it the
          browser's `open` is theirs, kept through every patch of the card. --%>
        <details
          id={"question-details-#{@subject.ref}"}
          phx-mounted={JS.ignore_attributes(["open"])}
          data-test="question-details"
        >
          <summary class="cursor-pointer rounded-md py-2 pr-24 text-note font-semibold text-text-primary">
            Details
          </summary>
          <div class="space-y-3 pt-1">
            <%!-- Set apart by its own border, scroll and plain text, so the
              reagent's words never pass for CYFR's or for a button. --%>
            <div
              class="rounded-lg border border-dashed border-border-control bg-surface-base px-4 py-3"
              data-test="question-words"
            >
              <div
                class="max-h-56 overflow-auto [overflow-wrap:anywhere] [contain:paint]"
                tabindex="0"
                role="region"
                aria-label={"What #{@subject.name} says it will run"}
                data-test="question-block"
              >
                <pre
                  class="whitespace-pre-wrap font-mono text-label text-text-primary"
                  data-test="question-operation"
                >{@subject.operation}</pre>
              </div>
              <p
                :if={@subject.masked}
                class="mt-2 text-label text-text-secondary"
                data-test="question-masked"
              >
                CYFR hid credentials it gave this run from these words.
              </p>
            </div>

            <%!-- The full names the sentence shortens: who started it, by its
              kind and publisher, and the reagent with its publisher, so a
              reagent named like CYFR is seen for what it is. --%>
            <dl
              class="grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 text-note"
              data-test="question-frame"
            >
              <dt class="text-text-secondary">Started by</dt>
              <dd class="[overflow-wrap:anywhere]" data-test="question-started-by">
                {caller_words(@subject.caller, caller_name(@subject))}
              </dd>
              <%= if visitor(@subject) do %>
                <dt class="text-text-secondary">Visited by</dt>
                <dd class="[overflow-wrap:anywhere]" data-test="question-visited-by">
                  {visitor(@subject)}
                </dd>
              <% end %>
              <dt class="text-text-secondary">Reagent</dt>
              <dd class="[overflow-wrap:anywhere]" data-test="question-reagent">
                {@subject.publisher}.{@subject.name}
              </dd>
              <%= unless left?(@subject) do %>
                <dt class="text-text-secondary">Waits until</dt>
                <dd>
                  <.local_time
                    at={@subject.deadline}
                    clock
                    data-test="question-deadline"
                    class="whitespace-nowrap"
                  />
                </dd>
              <% end %>
            </dl>
            <p
              :if={match?({:ok, {:tincture, _}}, Caller.decode(@subject.caller))}
              class="text-label text-text-secondary"
              data-glossary="tincture"
            >
              {Prima.Glossary.sentence(:tincture)}
            </p>
          </div>
        </details>
        <%!-- How long it still waits, which the layer's script counts down
          each second; plain text, read once where a screen reader reaches
          it, never announced as it changes. A question its run left waits
          for no deadline: it says so instead, above. --%>
        <time
          :if={not left?(@subject)}
          datetime={DateTime.to_iso8601(@subject.deadline)}
          data-countdown
          data-test="question-countdown"
          class="absolute right-0 top-0 py-2 text-label tabular-nums text-text-secondary"
        ></time>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :prompt, :map, required: true
  attr :myself, :any, required: true

  @doc """
  The entries a `credential` or `secret` line's card offers, each a
  radio button that chooses it (`question_entry`), the chosen one
  checked; the allowed marked, and the suggestion. None fitting is said.
  Nothing on any other line.
  """
  def entries(assigns) do
    subject = assigns.prompt.subject

    assigns =
      assign(assigns,
        shown: entry_line?(subject),
        entries: Map.get(subject, :entries, []),
        chosen: selected(assigns.prompt)
      )

    ~H"""
    <div :if={@shown} class="space-y-2">
      <p
        :if={@entries == []}
        class="text-note text-status-warning"
        data-test="question-no-entries"
      >
        No entry in your vault fits what this asks for, so it can only be refused. Add one on the
        Vault page, and the reagent's next call asks again.
      </p>
      <div
        :if={@entries != []}
        role="radiogroup"
        aria-labelledby={"#{@id}-question-entries-label"}
        class="space-y-2"
        data-test="question-entries"
      >
        <p id={"#{@id}-question-entries-label"} class="text-note text-text-secondary">Which entry</p>
        <button
          :for={entry <- @entries}
          type="button"
          role="radio"
          aria-checked={to_string(identity(entry) == @chosen)}
          phx-click="question_entry"
          phx-target={@myself}
          phx-value-id={@prompt.id}
          phx-value-entry={entry_value(entry)}
          data-test="question-entry"
          data-entry={entry_value(entry)}
          data-allowed={entry.allowed}
          data-suggested={entry.suggested}
          class={[
            "flex min-h-12 w-full items-center gap-3 rounded-lg border px-4 py-2 text-left text-read",
            if(identity(entry) == @chosen,
              do: "border-status-success bg-work-surface font-semibold text-status-success",
              else: "border-border-control text-text-primary hover:bg-surface-overlay"
            )
          ]}
        >
          <span class="min-w-0 flex-1 [overflow-wrap:anywhere]">{entry.name}</span>
          <span :if={entry.allowed} class="text-label text-status-success">allowed</span>
          <span :if={entry.suggested} class="text-label text-text-secondary">suggested</span>
          <.icon :if={identity(entry) == @chosen} name="check" />
        </button>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :prompt, :map, required: true
  attr :offered, :list, required: true
  attr :myself, :any, required: true

  @doc """
  The choices `offered` names (`offered/1`, as the layer draws them), each
  sending `question_answer` with its name, under the question "Allow
  this?", in a group named for the caller that started the run. Their row
  stays above the card's foot while the rest scrolls: the group and what
  holds it draw no box, so the row sticks within the whole card.
  """
  def choices(assigns) do
    ~H"""
    <div :if={@offered != []} class="contents" data-test="question-choices">
      <p class="mb-3 text-read font-semibold" data-test="question-ask">Allow this?</p>

      <fieldset class="contents" data-test="question-caller-row">
        <legend class="mb-2 text-note text-text-secondary [overflow-wrap:anywhere]">
          <.group_name
            caller={@prompt.subject.caller}
            caller_name={caller_name(@prompt.subject)}
          />
        </legend>
        <div class={[
          "grid grid-cols-2 gap-2 sm:flex sm:flex-nowrap",
          "sticky bottom-(--card-foot) z-10 bg-surface-raised pb-2 last:mb-2",
          "before:pointer-events-none before:absolute before:inset-x-0 before:bottom-full before:h-2",
          "before:bg-linear-to-t before:from-surface-raised before:to-transparent"
        ]}>
          <%= for name <- @offered do %>
            <.minutes :if={name == minutes()} id={@id} prompt={@prompt} myself={@myself} />
            <button
              :if={name != minutes()}
              type="button"
              phx-click="question_answer"
              phx-target={@myself}
              phx-value-id={@prompt.id}
              phx-value-choice={name}
              data-test="question-choice"
              data-choice={name}
              class={[button_class("secondary"), "only:col-span-2"]}
            >
              {label(name)}
            </button>
          <% end %>
        </div>
        <p
          :if={always_offered?(@offered)}
          class="mb-4 text-label text-text-secondary [overflow-wrap:anywhere]"
          data-test="question-always-covers"
        >
          {lasting_words(@prompt, minutes() in @offered)}
        </p>
      </fieldset>
    </div>
    """
  end

  attr :caller, :string, required: true
  attr :caller_name, :string, default: nil

  # The caller's group's name: "For you", or "For" and the caller's name in
  # italics, as the sentence draws it.
  defp group_name(assigns) do
    {name, you} =
      case name(assigns.caller, assigns.caller_name) do
        :you -> {nil, "you"}
        {:named, name} -> {name, nil}
        {:words, words} -> {words, nil}
      end

    assigns = assign(assigns, name: name, you: you)

    ~H"""
    For {@you}<em :if={@name} class="italic" data-test="question-group-caller">{@name}</em>
    """
  end

  # What a left card says of itself: that its attempt ended at the
  # question, a visit's that its visitor waits; and Don't allow, which
  # every left card offers, as no once. It guesses no reason the attempt
  # ended and promises no next run: a schedule that fires once has none.
  defp left_words(visitor), do: ended(visitor) <> " " <> @left_no

  defp ended(nil), do: "This attempt ended at a question."
  defp ended(visitor), do: "#{visitor} is waiting for you, so the visit stopped here."

  defp always_offered?(offered), do: @always in offered

  # What an allow that lasts covers on this card's line, "Always" or for
  # the minutes: for whom, what, how wide, and where the person takes it
  # back. It stands for its caller alone (`Sanctum.Questions`), so it names the starter, as the buttons' group
  # does, and promises nothing of another's runs.
  defp lasting_words(%{subject: subject} = prompt, minutes?) do
    line = line(subject)

    if(minutes?, do: "For those minutes, or always: ", else: "Always: ") <>
      covers(line, subject, another_allowed?(prompt)) <> " " <> take_back(line, subject.name)
  end

  # Another entry than the one the card's allow names is allowed for this
  # caller already: with two, a run that names neither asks.
  defp another_allowed?(%{subject: subject} = prompt) do
    chosen = selected(prompt)
    Enum.any?(Map.get(subject, :entries, []), &(&1.allowed and identity(&1) != chosen))
  end

  # A turn's step is asked for the soul whichever member's turn it is
  # (`Sanctum.Questions.ask_step/3`), so its answer serves the crew too.
  defp covers({:tool, key}, _subject, _another),
    do: "Aqua and its crew may use #{key}, whatever the details, without asking."

  defp covers({kind, _line}, %{name: name} = subject, true) when kind in @with_entry do
    "#{when_started(subject)}, #{name} may use this key too. With two keys allowed, a run " <>
      "that does not name its key still asks."
  end

  defp covers(line, %{name: name} = subject, _another) do
    may =
      case line do
        {:http, host} -> "read from and send to #{host}"
        {:credential, {_need, at}} -> "use this key at #{at}"
        {:storage, {act, path}} -> Line.storing(act, path, "anything")
        {:secret, _need} -> "read this secret"
        {:ask, _action} -> "do this action, on anything,"
      end

    "#{when_started(subject)}, #{name} may #{may} without asking."
  end

  # Who starts the runs an Always covers: the card's caller, and no other.
  # Toward CYFR a crew member's run is Aqua's (`Opus.Record`), so Aqua's
  # answer covers the crew's too.
  defp when_started(subject) do
    case name(subject.caller, caller_name(subject)) do
      :you ->
        "when you start it yourself"

      {:named, name} ->
        "when #{if name == Prima.AgentRef.soul_name(), do: "Aqua or its crew", else: name} starts it"

      {:words, words} ->
        "when #{words} starts it"
    end
  end

  # A reagent's answers stand on its own page, which its row in the
  # Compendium opens by "Run" and its name.
  defp take_back({:tool, _key}, _name),
    do: "Take it back under Tool Permissions on Aqua's page, in Settings."

  defp take_back(_line, name),
    do:
      "Take it back in the Compendium, in Settings: #{name}, then Run #{name}, under Permissions."

  defp label(@once), do: "This time only"
  defp label(@always), do: "Always"

  defp minutes, do: @minutes

  attr :id, :string, required: true
  attr :prompt, :map, required: true
  attr :myself, :any, required: true

  # An allow for the next minutes: the button that gives it and, joined to
  # it, the field that says how many. What the person typed there is the
  # browser's, kept through every patch of the card.
  defp minutes(assigns) do
    assigns = assign(assigns, choice: @minutes, most: @most_minutes)

    ~H"""
    <form
      id={"#{@id}-minutes"}
      phx-submit="question_answer"
      phx-target={@myself}
      class="col-span-2 flex"
    >
      <input type="hidden" name="prompt_id" value={@prompt.id} />
      <input type="hidden" name="choice" value={@choice} />
      <button
        type="submit"
        aria-labelledby={"#{@id}-minutes-for #{@id}-minutes-field #{@id}-minutes-unit"}
        data-test="question-choice"
        data-choice={@choice}
        class={[button_class("secondary"), "rounded-r-none"]}
      >
        <span id={"#{@id}-minutes-for"}>For the next</span>
      </button>
      <span
        id={"#{@id}-minutes-#{@prompt.id}"}
        phx-update="ignore"
        class="flex items-center gap-2 rounded-r-full border border-l-0 border-border-control pr-5 pl-2 text-read"
      >
        <input
          id={"#{@id}-minutes-field"}
          name="minutes"
          type="number"
          inputmode="numeric"
          min="1"
          max={@most}
          step="1"
          value="10"
          required
          aria-labelledby={"#{@id}-minutes-unit"}
          data-test="question-minutes"
          class={["w-20 py-1.5!", field_class()]}
        />
        <span id={"#{@id}-minutes-unit"}>minutes</span>
      </span>
    </form>
    """
  end
end
