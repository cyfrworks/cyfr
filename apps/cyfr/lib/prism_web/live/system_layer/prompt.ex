# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Prompt do
  @moduledoc """
  The shape of a system layer prompt, held before anything is drawn.

      %{id: binary, kind: kind, action: Sanctum.Pairing.action() | nil, subject: map}

  `action` names the action the prompt confirms, from Sanctum's action
  table (`Sanctum.Pairing.actions/0`): a grant, a credential entry and
  the pairing prompt each name one; a confirmation whose record this
  client could not read carries `nil`. Whether the change needs a fresh
  confirmation is decided where the change is, never by the prompt.
  `subject` is what the prompt shows and what its confirmation
  dispatches:

    * `:grant` — the consent walk the prompt's body, the consent sheet
      (`PrismWeb.ConsentSheetComponent`), starts from and keeps in step:
      `ref`, the `athanor_id` it was planned in, the `plan` as
      `profile.plan` answers it (`plan_token`, `expected_consent_revision`,
      the needs and the vault entries that can meet them, its rows), the
      `preview` of the decisions — a `Prima.ConsentPreview` (`v`, `rows`,
      `commit_digest`, and `removed`, the head's bindings the
      grant would remove) with the `proof` a commit presents, or
      `nil` for a plan whose closure is `unresolved`, which has nothing to
      preview or commit — the `decisions` payload (`%{"ref" => ref,
      "bindings" => [...]}`, with the `selections`, `subset` and `label`
      it names), committed through `profile.commit`, and optionally
      `session_expires_at`, when the person's session ends (RFC 3339, as
      `session.whoami` answers it), which the sheet's "this session"
      lifetime is held to, `suggestion_refused`, the home's sentence
      when it refused to preview the plan's suggestions and the grant
      opened with nothing bound, and `account`, the named account the
      grant opens on: exactly its `name` (an account name,
      `Prima.Authority.Blob.valid_account_name?/1`) and the `dep`, `from`
      and `need` it sits on, each nil or a non-empty string
      (`PrismWeb.SystemLayer.grant_prompt/4` builds it), and, when a
      frame's request asked for the grant, `asker`, that frame
      (`asker?/1`), and `request`, the request's id
      (`Prima.TinctureWire.request_id?/1`), which the grant decides
      (`Cyfr.Requests.decide/3`) before it commits;
    * `:credential_entry` — `name`, the vault entry to create, and
      optionally `field`, the name its one field is stored under
      (`API_KEY` when absent), created through `vault.create` as an `api_key`
      entry with the destination and disclosure the person enters in the
      prompt's form. A prompt a grant's sheet raises for a need ("Connect
      your <provider> account") also names the `athanor_id` its grant was
      planned in, which the entry is made in or not at all, the need's
      `provider`, the `hosts` and `paths` it declares and whether the
      reagent reads the value itself (`disclose_needed`), which the form
      is prefilled from,
      and `return`, the grant it goes back to: `%{prompt, need}` for a need
      of the app, `%{prompt, from, dep, need}` for a dependency's. Any
      other prompt names none of them, and nothing is prefilled; a
      frame's own ask names `asker`, that frame (`asker?/1`), which the
      prompt's title and sentence name;
    * `:share` — the sharing sheet (`PrismWeb.SystemLayer.Share`), under
      the action `:credential_sharing`: `entry_id` and `name`, the
      person's own vault entry it shares, and `threads`, the shared
      threads the person sits in, each `%{id, name}` with the name the
      person reads (a pair's is the other person's), which the sheet offers
      beside everyone as the share's audience, and optionally `preset`,
      one of `Share.presets/0` (the administrator's setup's), which only
      starts the sheet's choice. It creates the share through
      `share.create`. While it is shown the layer keeps the
      sheet's choice on it as `choice` (`Share.choice/2`); an arriving
      prompt carrying one is refused, so a choice ends with its prompt;
    * `:pairing` — nothing: the prompt reads the person's paired clients
      itself, and removes one through `pairing.remove` or allows a removed
      device again through `pairing.allow_again` when the person asks
      (`PrismWeb.SystemLayer.Pairing`);
    * `:request` — a frame's request of one of the person's own acts,
      under the action `:approval`: `operation`, its name (`tool.action`),
      `tool` and `args`, the call that runs once the person approves it,
      `preview`, the JSON map of the `Prima.Confirmation.Preview` CYFR
      built of exactly that call, which is what the prompt shows,
      `asker`, the frame that asked: exactly its `name`, as the person's
      listing names the tincture, and its `ref`, a tincture reference,
      `request`, the request's id, which the prompt decides
      (`Cyfr.Requests.decide/3`) before it runs anything, and
      `frame_thread` and `frame_ref`, the thread (`:unbound` for none)
      and tincture its frame's credential row named as it asked, which
      the call runs under (`Sanctum.Context`);
    * `:confirmation` — one pending confirmation as `confirmation.pending`
      lists it: its public `ref`, the `operation` and `action` it confirms,
      the `preview` the CYFR stored, its `expires_at`, the
      `methods` this client proves it by, the `words` its operation
      declares for a person (`Prima.Operation`), and `own`, whether this
      client asked for it. A client that asked but cannot read the list carries
      the ref, operation and expiry alone, the rest `nil`. The secret the
      asking request was answered never enters a prompt;
    * `:question` — a reagent's question to its person, under the
      action `:approval`, as `question.pending` lists it: its `ref`, and
      its preview (`Prima.Question.Preview`) read under the reader's own
      session: the reagent's `publisher` and `name`, the `action`'s name
      and its declared `title`, the reagent's own `summary` and
      `operation`, the run's `caller` (a caller's text,
      `Prima.Question.Caller`), the `deadline` it waits until, and whether
      a credential was `masked`. While it is held the layer keeps the
      card's choice on it as `choice` (`PrismWeb.SystemLayer.Question`),
      and as `said` why a confirmation its answer waited on ended;
    * `:ask` — a page's own yes or no, with no record and no passkey
      (`ask/2`): the `title`, `sentence` and `label` the card says, the
      last on its one act, and what that act sends back, held here and
      never drawn: the page's `event` with its `params`, to `to`, the
      view (its pid) or the component (`{pid, cid}`) that asked.

  A prompt the layer put away carries `away`, which the layer alone
  sets, while it waits to be brought back (`PrismWeb.SystemLayer`).

  Anything else is refused as `:invalid_prompt`: nothing is drawn.
  """

  @kinds [:grant, :credential_entry, :share, :pairing, :request, :confirmation, :question, :ask]
  @keys [:id, :kind, :action, :subject]
  @max_id_bytes 128

  @default_field "API_KEY"
  @field_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/
  @prefill_keys [:athanor_id, :provider, :hosts, :paths, :disclose_needed, :return]

  @methods ~w(passkey device)

  # A question's preview as the card draws it (`Prima.Question.Preview`),
  # beside its ref.
  @question_fields [
    :publisher,
    :name,
    :action,
    :title,
    :summary,
    :operation,
    :caller,
    :deadline,
    :masked
  ]
  @question_ref ~r/\A[A-Za-z0-9_-]{1,64}\z/

  @typedoc "What a prompt asks for."
  @type kind ::
          :grant
          | :credential_entry
          | :share
          | :pairing
          | :request
          | :confirmation
          | :question
          | :ask

  @typedoc "A prompt."
  @type t :: %{
          optional(:choice) => map(),
          required(:id) => String.t(),
          required(:kind) => kind(),
          required(:action) => Sanctum.Pairing.action() | nil,
          required(:subject) => map()
        }

  @doc "The kinds of prompt the layer draws."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The field a credential entry is stored under when its subject names none."
  @spec default_field() :: String.t()
  def default_field, do: @default_field

  @doc """
  `term` held to a prompt's shape: `{:ok, prompt}` with a credential
  entry's `field` filled in, or `{:error, :invalid_prompt}`.
  """
  @spec validate(term()) :: {:ok, t()} | {:error, :invalid_prompt}
  def validate(%{id: id, kind: kind, action: action, subject: %{} = subject} = prompt)
      when map_size(prompt) == length(@keys) and is_binary(id) and id != "" and
             byte_size(id) <= @max_id_bytes and kind in @kinds do
    with :ok <- action(kind, action),
         {:ok, subject} <- subject(kind, subject) do
      {:ok, %{id: id, kind: kind, action: action, subject: subject}}
    end
  end

  def validate(_other), do: {:error, :invalid_prompt}

  @doc "The id a refusal is reported under: the prompt's own when it has one."
  @spec id_of(term()) :: String.t() | nil
  def id_of(%{id: id}) when is_binary(id), do: id
  def id_of(_other), do: nil

  @doc "The id of the confirmation prompt for the record `ref` names: one per record."
  @spec confirmation_id(String.t()) :: String.t()
  def confirmation_id(ref) when is_binary(ref), do: "confirmation-" <> ref

  @doc """
  The `:confirmation` prompt for `entry`, one `confirmation.pending` entry
  (atom keys, as the operation answers it), or for a bare `%{ref:,
  operation:, expires_at:}` when the list could not be read; `own` says
  whether this client asked for it. `{:error, :invalid_prompt}` for
  anything else.
  """
  @spec confirmation(map(), boolean()) :: {:ok, t()} | {:error, :invalid_prompt}
  def confirmation(%{ref: ref} = entry, own) when is_binary(ref) and is_boolean(own) do
    subject =
      entry
      |> Map.take([
        :ref,
        :operation,
        :preview,
        :expires_at,
        :methods,
        :words
      ])
      |> Map.put(:action, Map.get(entry, :action))
      |> Map.put(:own, own)

    validate(%{
      id: confirmation_id(ref),
      kind: :confirmation,
      action: action_named(Map.get(entry, :action)),
      subject: subject
    })
  end

  def confirmation(_entry, _own), do: {:error, :invalid_prompt}

  @doc "The id of the question prompt for the question `ref` names: one per question."
  @spec question_id(String.t()) :: String.t()
  def question_id(ref) when is_binary(ref), do: "question-" <> ref

  @doc """
  The `:question` prompt for `entry`, one `question.pending` entry: its
  `ref` and its `preview`'s JSON map (`Prima.Question.Preview.to_json/1`).
  `{:error, :invalid_prompt}` for anything else.
  """
  @spec question(map()) :: {:ok, t()} | {:error, :invalid_prompt}
  def question(%{ref: ref, preview: %{} = preview}) when is_binary(ref) do
    subject =
      @question_fields
      |> Map.new(&{&1, Map.get(preview, Atom.to_string(&1))})
      |> Map.put(:ref, ref)
      |> Map.update!(:deadline, &instant/1)

    validate(%{id: question_id(ref), kind: :question, action: :approval, subject: subject})
  end

  def question(_entry), do: {:error, :invalid_prompt}

  @doc """
  The `:ask` prompt for a page's yes or no: `ask`'s `title`, `sentence`,
  `label` and `event`, and its `params` (none when absent), sent back to
  `to` on the card's act. `{:error, :invalid_prompt}` for anything else.
  """
  @spec ask(map(), pid() | {pid(), struct()}) ::
          {:ok, t()} | {:error, :invalid_prompt}
  def ask(%{} = ask, to) do
    validate(%{
      id: "ask-#{System.unique_integer([:positive])}",
      kind: :ask,
      action: nil,
      subject:
        ask
        |> Map.take([:title, :sentence, :label, :event])
        |> Map.put(:params, Map.get(ask, :params, %{}))
        |> Map.put(:to, to)
    })
  end

  def ask(_ask, _to), do: {:error, :invalid_prompt}

  defp instant(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, 0} -> at
      _unread -> nil
    end
  end

  defp instant(_text), do: nil

  # The table's action an entry's `action` spells, or none.
  defp action_named(name) when is_binary(name),
    do: Enum.find(Sanctum.Pairing.actions(), &(Atom.to_string(&1) == name))

  defp action_named(_name), do: nil

  defp action(:confirmation, nil), do: :ok

  defp action(kind, action) when kind in [:grant, :credential_entry, :confirmation] do
    if action in Sanctum.Pairing.actions(), do: :ok, else: {:error, :invalid_prompt}
  end

  defp action(:share, :credential_sharing), do: :ok
  defp action(:request, :approval), do: :ok
  defp action(:question, :approval), do: :ok
  defp action(:pairing, :pairing_revocation), do: :ok
  defp action(:ask, nil), do: :ok

  defp action(_kind, _action), do: {:error, :invalid_prompt}

  defp subject(
         :grant,
         %{
           ref: ref,
           athanor_id: athanor_id,
           plan: %{} = plan,
           preview: preview,
           decisions: decisions
         } = subject
       )
       when is_binary(ref) and ref != "" and is_binary(athanor_id) and athanor_id != "" do
    session_end = Map.get(subject, :session_expires_at)
    refused = Map.get(subject, :suggestion_refused)
    account = Map.get(subject, :account)
    asker = Map.get(subject, :asker)
    request = Map.get(subject, :request)

    if plan?(plan) and preview?(preview, plan) and decisions?(decisions, ref) and
         instant?(session_end) and sentence?(refused) and account?(account) and
         (is_nil(asker) or asker?(asker)) and
         (is_nil(request) or Prima.TinctureWire.request_id?(request)),
       do:
         {:ok,
          %{ref: ref, athanor_id: athanor_id, plan: plan, preview: preview, decisions: decisions}
          |> Prima.MapUtil.put_present(:session_expires_at, session_end)
          |> Prima.MapUtil.put_present(:suggestion_refused, refused)
          |> Prima.MapUtil.put_present(:account, account)
          |> Prima.MapUtil.put_present(:asker, asker)
          |> Prima.MapUtil.put_present(:request, request)},
       else: {:error, :invalid_prompt}
  end

  defp subject(
         :request,
         %{
           operation: operation,
           tool: tool,
           args: args,
           preview: preview,
           asker: asker,
           request: request,
           frame_thread: thread,
           frame_ref: ref
         } = subject
       )
       when map_size(subject) == 8 and is_binary(tool) and is_map(args) and
              not is_struct(args) do
    if Prima.Manifest.Tincture.operation_name?(operation) and
         Prima.TinctureWire.request_id?(request) and frame_thread?(thread) and frame_ref?(ref) and
         tool == String.replace(operation, ".", "/", global: false) and
         match?(
           {:ok, %Prima.Confirmation.Preview{operation: ^operation}},
           Prima.Confirmation.Preview.decode(preview)
         ) and asker?(asker),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(:credential_entry, %{name: name} = subject)
       when is_binary(name) and name != "" do
    field = Map.get(subject, :field, @default_field)
    prefill = Map.take(subject, @prefill_keys)
    asker = Map.get(subject, :asker)

    if map_size(Map.drop(subject, [:name, :field, :asker | @prefill_keys])) == 0 and
         is_binary(field) and Regex.match?(@field_name, field) and prefill?(prefill) and
         (is_nil(asker) or asker?(asker)),
       do:
         {:ok,
          %{name: name, field: field}
          |> Map.merge(prefill)
          |> Prima.MapUtil.put_present(:asker, asker)},
       else: {:error, :invalid_prompt}
  end

  defp subject(:share, %{entry_id: entry_id, name: name, threads: threads} = subject)
       when is_binary(entry_id) and entry_id != "" and is_binary(name) and name != "" and
              is_list(threads) do
    preset = Map.drop(subject, [:entry_id, :name, :threads])

    if Enum.all?(threads, &thread?/1) and
         (preset == %{} or
            (map_size(preset) == 1 and
               Map.get(preset, :preset) in PrismWeb.SystemLayer.Share.presets())),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(:pairing, subject) when map_size(subject) == 0, do: {:ok, %{}}

  defp subject(
         :confirmation,
         %{ref: ref, operation: operation, expires_at: %DateTime{}, own: own} = subject
       )
       when is_boolean(own) do
    optional = Map.drop(subject, [:ref, :operation, :expires_at, :own])

    if Prima.Confirmation.ref?(ref) and Prima.Manifest.Tincture.operation_name?(operation) and
         Enum.all?(optional, &optional_field?/1),
       do:
         {:ok,
          Map.merge(
            %{action: nil, preview: nil, methods: nil, words: nil},
            subject
          )},
       else: {:error, :invalid_prompt}
  end

  defp subject(:question, %{ref: ref, deadline: %DateTime{}, masked: masked} = subject)
       when map_size(subject) == length(@question_fields) + 1 and is_binary(ref) and
              is_boolean(masked) do
    named = Map.take(subject, [:publisher, :name, :action, :title, :caller])

    if Regex.match?(@question_ref, ref) and Enum.all?(named, fn {_key, text} -> ref?(text) end) and
         text?(subject.summary) and text?(subject.operation) and
         match?({:ok, _caller}, Prima.Question.Caller.decode(subject.caller)),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(
         :ask,
         %{title: title, sentence: sentence, label: label, event: event, params: params, to: to} =
           subject
       )
       when map_size(subject) == 6 and is_map(params) and not is_struct(params) do
    if Enum.all?([title, sentence, label, event], &ref?/1) and
         Enum.all?(Map.keys(params), &is_binary/1) and reply_to?(to),
       do: {:ok, subject},
       else: {:error, :invalid_prompt}
  end

  defp subject(_kind, _subject), do: {:error, :invalid_prompt}

  defp reply_to?(pid) when is_pid(pid), do: true
  defp reply_to?({pid, %Phoenix.LiveComponent.CID{}}) when is_pid(pid), do: true
  defp reply_to?(_to), do: false

  # The thread and tincture of the frame whose call it is, read from its
  # credential's row as it asked: a thread, or `:unbound` for a frame no
  # thread runs, and the tincture's pinned reference.
  defp frame_thread?(:unbound), do: true
  defp frame_thread?(thread), do: is_binary(thread) and thread != ""

  defp frame_ref?(%{publisher: publisher, name: name, version: version} = ref),
    do: map_size(ref) == 3 and is_binary(publisher) and is_binary(name) and is_binary(version)

  defp frame_ref?(_ref), do: false

  # A text the card draws: a string, which a summary may leave empty.
  defp text?(text), do: is_binary(text) and String.valid?(text)

  @doc """
  Whether `asker` names a frame that asked: exactly its `name`, 1 to 128
  characters, and its `ref`, a tincture reference.
  """
  @spec asker?(term()) :: boolean()
  def asker?(%{name: name, ref: ref} = asker) when map_size(asker) == 2 do
    is_binary(name) and name != "" and String.length(name) <= 128 and
      match?({:ok, %Prima.EntryRef{kind: "t"}}, Prima.EntryRef.parse(ref))
  end

  def asker?(_asker), do: false

  defp thread?(%{id: id, name: name} = thread),
    do: map_size(thread) == 2 and ref?(id) and is_binary(name) and name != ""

  defp thread?(_thread), do: false

  # What a credential entry raised for a need is prefilled from, and the
  # grant it returns to: all of them or none.
  defp prefill?(prefill) when map_size(prefill) == 0, do: true

  defp prefill?(%{
         athanor_id: athanor_id,
         provider: provider,
         hosts: hosts,
         paths: paths,
         disclose_needed: disclose,
         return: return
       })
       when is_binary(athanor_id) and athanor_id != "" and is_binary(provider) and provider != "" and
              is_boolean(disclose) do
    words?(hosts) and words?(paths) and return?(return)
  end

  defp prefill?(_partial), do: false

  defp words?(list), do: is_list(list) and Enum.all?(list, &(is_binary(&1) and &1 != ""))

  defp return?(%{prompt: prompt, need: need} = return)
       when is_binary(prompt) and prompt != "" and is_binary(need) and need != "" do
    case Map.drop(return, [:prompt, :need]) do
      empty when map_size(empty) == 0 ->
        true

      %{from: from, dep: dep} = dep_return when map_size(dep_return) == 2 ->
        ref?(from) and ref?(dep)

      _other ->
        false
    end
  end

  defp return?(_return), do: false

  defp ref?(ref), do: is_binary(ref) and ref != ""

  # The named account a grant opens on: its name, and where it sits, each
  # place absent (nil) or named.
  defp account?(nil), do: true

  defp account?(%{name: name, dep: dep, from: from, need: need} = account)
       when map_size(account) == 4 do
    Prima.Authority.Blob.valid_account_name?(name) and Enum.all?([dep, from, need], &place?/1)
  end

  defp account?(_account), do: false

  defp place?(nil), do: true
  defp place?(place), do: ref?(place)

  defp sentence?(nil), do: true
  defp sentence?(text), do: is_binary(text) and text != ""

  defp instant?(nil), do: true
  defp instant?(at) when is_binary(at), do: match?({:ok, _at, _offset}, DateTime.from_iso8601(at))
  defp instant?(_at), do: false

  # A confirmation's fields beyond its ref, operation and expiry: absent,
  # or the shape `confirmation.pending` answers.
  defp optional_field?({_key, nil}), do: true
  defp optional_field?({:action, action}), do: is_binary(action)
  defp optional_field?({:preview, %{"operation" => op}}), do: is_binary(op)

  defp optional_field?({:methods, methods}),
    do: is_list(methods) and Enum.all?(methods, &(&1 in @methods))

  defp optional_field?({:words, %{title: title, sentence: sentence, labels: labels}}),
    do: is_binary(title) and is_binary(sentence) and is_map(labels)

  defp optional_field?(_field), do: false

  defp plan?(%{plan_token: token} = plan) when is_binary(token) and token != "" do
    case Map.get(plan, :expected_consent_revision) do
      nil -> true
      revision -> is_integer(revision) and revision >= 0
    end
  end

  defp plan?(_plan), do: false

  # The preview a grant prompt opens with: a `Prima.ConsentPreview`, held
  # to its typed rows and the head's bindings it removes, with the proof
  # the commit presents beside it. A preview that does not say what it
  # removes is refused, never read as removing nothing. A plan whose
  # closure is unresolved has none, and offers nothing to commit.
  defp preview?(nil, %{unresolved: %{}}), do: true

  defp preview?(
         %{
           v: v,
           rows: rows,
           commit_digest: digest,
           removed: removed,
           proof: proof
         },
         _plan
       )
       when is_binary(proof) and proof != "" do
    match?(
      {:ok, %Prima.ConsentPreview{}},
      Prima.ConsentPreview.decode(%{
        "v" => v,
        "rows" => rows,
        "commit_digest" => digest,
        "removed" => removed
      })
    )
  end

  defp preview?(_preview, _plan), do: false

  defp decisions?(%{"ref" => ref, "bindings" => bindings} = decisions, ref)
       when is_list(bindings) do
    is_map(Map.get(decisions, "subset", %{})) and label?(Map.get(decisions, "label"))
  end

  defp decisions?(_decisions, _ref), do: false

  defp label?(nil), do: true
  defp label?(label), do: is_binary(label) and label != ""
end
