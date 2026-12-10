# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer do
  @moduledoc """
  The system layer: what Prism alone draws above every frame — grant,
  credential-entry, sharing, pairing, request, confirmation and question
  prompts, a page's own yes or no, the fallback's notice, and the restore
  checklist. It presents a prompt
  and never
  decides one: the operation a confirmation dispatches is decided where
  the change is, in Sanctum, which checks the caller's standing and any
  fresh confirmation the change needs.

  Each view that asks for a grant or a sensitive change mounts it once,
  with the view's `context`, beside its `PrismWeb.SystemLayer.Hook`,
  and acts under that context alone: the
  page that asks, as `id: "system-layer"` (`layer_id/0`); the desktop
  (`PrismWeb.ShellLive`), which stands in the same document beside every
  page, as `id: "system-layer-desktop"` (`desktop_layer_id/0`); and the
  person's own panel, nested in the desktop, as `id: "system-layer-panel"`,
  the one layer both views nested in the panel ask on, its Aqua pane and
  an External thread's chat: a shared thread has no layer of its own.
  The component's id is its DOM id and the id every update names.

  Each layer draws what its own view asks for. The person's confirmations,
  the other clients' requests and the restore checklist are drawn by the
  page's layer, which listens (`listen: true`, the default). The panel's
  layer mounts with `listen: false` and opens no stream. The desktop's
  mounts with `listen: :own`: it hears the facts of the records its own
  changes asked for, so its own prompts follow them, but opens no prompt
  for any other record and draws no restore checklist. A record one of
  the desktop's own changes waits on is therefore drawn twice in that
  document, in the desktop's prompt and in the page's as another client's
  request (`shows_others?/1`); both follow the one record, so a decision
  in either clears both. `athanor_route` and
  `athanor_name` name the athanor a grant lands in. `covered` (false by
  default) is the desktop's while a Dashboard page covers it: the layer
  then draws none of the prompts a frame can raise and nothing of them is
  modal, while each keeps its place and what it holds (a grant's walk, a
  credential entry's waiting record) and the facts of its records are
  still taken, so it is drawn again as it stands once the layer is
  uncovered. The pairing prompt alone is drawn over the page: only the
  person's press on the desktop's own chrome raises it, never a frame.
  When it waits behind a prompt hidden under the page, it stays there and
  the layer says, in a line over the page, that something on the desktop
  waits for an answer. The browser clears a prompt's forms as it closes, so
  a typed value is typed again. A prompt
  (`PrismWeb.SystemLayer.Prompt`) arrives by `show/2`, which is
  `send_update(PrismWeb.SystemLayer, id: id, prompt: prompt)`. A prompt that arrives while another is open
  waits behind it in arrival order; one whose id is already open or
  waiting is the same prompt and is taken once. The view withdraws a
  prompt it placed with `send_update(PrismWeb.SystemLayer, id: id,
  withdraw: prompt_id)`: open or waiting, it ends unconfirmed, as does a
  credential entry it raised, each letting go of what it held and
  cancelling a request still waiting for its proof, and the prompts still
  live keep their order. An id neither open nor waiting changes nothing.

  Each prompt's outcome goes to the parent LiveView as
  `{:system_layer, id, :confirmed | :dismissed | {:refused, reason}}`,
  or `{:cancelled, kind}` for a frame's request (below);
  the view's hook (`PrismWeb.SystemLayer.Hook`) takes it. A
  withdrawn prompt, and a credential entry it raised, report nothing: the
  view that withdrew it has let it go; nor does putting a card away. A
  malformed prompt is not drawn and is `{:refused, :invalid_prompt}`. A
  refused confirmation shows its sentence, reports `{:refused, reason}`
  and stays open, so the person can close it. A confirmation prompt the
  layer opened from the stream, for another client's request, reports
  nothing. A nested view asks through the view that renders it, never
  past it: it sends its prompt to its parent, which places it in its own
  layer (`relay/4`) and hands the outcome back (`relayed/2`).

  A prompt that confirms an action (`Sanctum.Pairing`'s action table) is
  shown with a confirm control only to a client with a person behind it
  who can give a proof (`Sanctum.Pairing.can_confirm?/1`); any other
  client is told to confirm it from a signed-in browser. That is a
  display rule and decides nothing: a confirmation that arrives anyway is
  dispatched like any other, and the operation answers it. No client
  holds a rank. Where the rule hides the control of a credential entry,
  the prompt offers "Request confirmation" instead,
  which submits the same request: it answers the `confirmation_required`
  signal, and the change waits for a proof given on another client.

  ## One frame, two ways out

  Every card is drawn in one frame: its title, one sentence (a change's,
  in the words its operation declares, `Prima.Operation`), its body, the
  facts a change binds open and the rest under Details, the status of a
  record it waits on, and one footer. The footer's left button says no:
  it cancels a confirmation still waiting for its proof
  (`confirmation.cancel`, whichever of the person's clients asked for
  it), refuses a frame's request, answers a question "Don't allow", once,
  and ends a grant, a credential entry or a share unmade; once nothing is
  left to say no to, it closes the card. Its right button is the card's
  one act, and while a record waits for a proof this client can give,
  that proof. The card's × and Escape put it away when what it asks
  still waits (a question, a frame's request or the grant a frame asked
  for, any card whose record waits for its proof): that decides nothing
  and reports nothing, and the card keeps what it holds (its record, a
  secret the layer or the page keeps), so a proof given elsewhere still
  completes the change, drawing the card again to finish, and a fact
  still ends it. A card with nothing waiting ends as its left button
  ends it. A credential entry is the one exception: the value the
  person typed lives only in the browser's form inside the card, which
  a card put away no longer draws, so its × cancels it as its left
  button does, the value dropped, the record cancelled and the frame
  told nothing was saved. Each layer keeps the cards it put away, which
  its read of what waits passes over, and its root lists their records
  while they wait (`data-away`). The hook keeps that list for the tab,
  in its session storage, and hands it to the layer a page change,
  reload or reconnect starts, which puts those cards away again; another
  tab or device still draws them. The top bar's count of what waits
  (`PrismWeb.TopbarLive`) brings them back: its press is one event every layer's hook on the page hears
  (`bring_back`), and each layer draws again what it put away and still
  waits, a listening one reading what waits afresh. No frame brings a
  card back or learns that one waits.

  What a confirmation dispatches, through `PrismWeb.Ops.call_tool/3`:

    * a grant — the prompt's body is the consent sheet
      (`PrismWeb.ConsentSheetComponent`), which walks the grant from the
      plan and preview the prompt arrived with (`grant_prompt/4`, which
      opens it with the plan's suggestions bound for the required needs)
      and draws the preview's typed rows itself: the vault entry each need
      of the app and of its dependencies is bound to, the named accounts
      beside each edge's default, how long each binding lives and the
      narrowing the person chooses, each previewed again after each choice, the warnings and what
      changed. It hands the layer the walk as it stands. Confirming asks
      the sheet for its walk at that moment, after every choice that came
      before the confirm, and commits exactly that walk, its decisions,
      through `profile.commit`. A commit that is refused consumed the
      plan's token, so the sheet plans again. A plan whose closure is
      unresolved has no preview and nothing to confirm. A grant is planned
      in one athanor: a prompt whose athanor is no longer the layer's
      context's ends dismissed and commits nothing. The sheet's "Connect
      your <provider> account" places a credential-entry prompt in front
      of the grant, which waits first in line and comes back when that
      prompt ends; an entry made there comes back bound to the need it was
      made for, and the grant plans again, since its plan was read before
      the entry existed. That prompt belongs to its grant's athanor: it
      ends dismissed with its grant, or when the layer's context moves to
      another athanor, and an entry is never sent for it from elsewhere;
    * a credential entry — `vault.create`, an `api_key` entry under the
      subject's name holding the one value typed, which travels on the
      shell's LiveView socket, is never assigned, rendered or logged, and
      never reaches a frame (its parameter name is on the redaction
      roster, `Prima.Sanitizer`). The person also names where the value
      may go — the destination's hosts, and optionally its scheme, port,
      methods and paths — and whether the app may read it
      (`destination_params/1`, `disclose_param/1`). A prompt a grant raised
      for a need is prefilled from it: the entry's name (the provider,
      editable, since names are unique in an athanor), the hosts and paths
      the need declares, and disclosure turned on where the reagent
      reads the value itself; its provider is the entry's
      `provider_hint`. Any other prompt prefills nothing, and disclosure is
      off until the person turns it on. A value left undisclosed is never
      handed to the app: CYFR attaches it to the requests bound for the
      entry's destination;
    * a share — `share.create` of the entry the sharing sheet names
      (`PrismWeb.SystemLayer.Share`), with the audience and the caps
      chosen there, a sensitive change the layer confirms like any other
      (`credential_sharing`); the prompt reports `:confirmed` once the
      share is made, and shows a refusal's sentence and stays open
      otherwise;
    * pairing — `pairing.list` and `pairing.waiting` when it opens, and
      `pairing.remove` and `pairing.allow_again`, each a sensitive change
      the layer confirms like any other;
    * a frame's request — the call the prompt names (`tool` and `args`),
      dispatched as the layer's own change once the person approves it,
      with the preview CYFR built of exactly that call drawn first and
      the frame that asked named beside it, never anything the frame
      drew. Approving, refusing and the left button each first decide the
      request its prompt names at its one authority (`Cyfr.Requests`),
      and only the first decision acts: one that comes after the request
      expired or was decided otherwise runs nothing. Approving reports
      `:confirmed` once the call answers; one that needs a fresh
      confirmation waits for its proof as any of the layer's own changes
      does, the request approved and waiting with it, so the request's
      own expiry ends nothing then. The request ends once its call does
      (`Cyfr.Requests.settle/3`): run, refused, or its confirmation
      ended unproven, which reports `{:cancelled, kind}` (`:cancelled`,
      `:voided` or `:expired`), or cancelled by the prompt's left
      button; its × puts the prompt away and decides nothing. Refusing
      reports `{:refused, :declined}` and ends the prompt; a
      call the gate refuses reports its refusal and stays open, saying
      it, with nothing left to approve, so a decided request is never
      run again from it;
    * the fallback notice's kept version — `canvas.restore` of the canvas,
      under today's grant: a grant that waits for the person raises the
      grant prompt, and once that is confirmed the restore is asked again;
      versions published since the canvas fell back are reported and
      nothing is merged. Trying again dispatches nothing;
    * a re-enable from the restore checklist — `key.reenable` or
      `webhook.reenable` of the item the person chose (below).

  ## A page's yes or no

  A page asks its person before an act of its own (deleting a file,
  revoking a key) with `ask/3`, never the browser's box: an `:ask` card in
  the page's own layer, with the title, sentence and act's label the page
  gives, no record and no passkey. Its × and its Cancel both close it,
  since nothing waits. Its right button closes it and sends back the
  event the page named as it asked, with its params, to the view or
  component that asked (`handle_event/3`, which a view's hook calls,
  `PrismWeb.SystemLayer.Hook`, and a component's `update/2` takes as
  `asked`), and nothing else: the browser's answer names the card alone,
  and only the card this layer shows is answered, so no answer runs
  another event or another row, or reaches another socket. An ask is
  kept in the layer's own state while it is open and nowhere else, never
  stored, broadcast or put in an address, and is a console page's alone:
  no frame raises, sees or answers one. An act that needs a fresh
  confirmation asks for it once it runs, as any of the page's changes.

  ## After a declared restore

  A layer that listens, on the page of a person who can confirm, reads
  the person's restore checklist (`Sanctum.Pairing.restore_checklist/1`)
  once per page and draws it while it lists anything
  (`PrismWeb.SystemLayer.RestoreChecklist`): the API keys and webhooks
  the restore suspended, the profiles to consent to again and the
  entries to rotate. A layer that does not listen draws none, since it
  hears no record's confirmation. A re-enable (`restore_reenable`) names
  one of the two operations and an item the checklist lists for the
  page's athanor, and is dispatched as
  the layer's own sensitive change: its `confirmation_required` opens
  that record's confirmation prompt, marked as this client's, which
  reports nothing to the page. Once the record reads confirmed the layer
  makes the change again with the secret it holds, closes the prompt and
  reads the checklist again. A refusal is shown as its sentence, in the
  prompt or, for the first dispatch, in the checklist.

  ## Fresh confirmation

  A sensitive change answers the `confirmation_required` signal, whose
  `id` is the asking request's secret. The asker keeps it in its own
  process: the layer for the changes it dispatches itself, a page for its
  own (`call/5`). It is never assigned to anything rendered, never put in
  a flash or a log, and sent nowhere but in the repeat of that one change
  (`PrismWeb.Ops.call_tool/4`'s `confirmation_id:`). The prompt names the
  record by its public ref (`Prima.Confirmation.ref/1`), reads the
  record's preview through `confirmation.pending`, and shows it before
  any proof. It offers a passkey of the person's
  account where the record's `methods` offer one: this CYFR mints the
  record's `confirm` request (`confirmation.request`), and the browser
  opens the account pages with it in a new tab (`system_layer:hop`), so
  this page stays with its waiting change; the answer returns to the
  sign-in page in that tab, which confirms the record. Its left button
  cancels it (`confirmation.cancel`).

  The layer listens on `prompt.changes` while it is mounted on a
  connected page with a person behind it, unless it was mounted with
  `listen: false`, which hears no record's facts: one listener process per
  LiveView, opened through the gate's stream admission
  (`Sanctum.Gate.open_stream/3`) under the page's context, ended with the
  LiveView, opened again at its grant's deadline or when the page's focus
  moves, a refused open included. Each open reads `confirmation.pending`
  and shows every record already waiting, since no fact announces them
  again; after that, each of the person's clients opens a prompt on a
  record's `opened` fact. A prompt is drawn without reading the store, so
  it shows while the store cannot answer; only what it reads (the
  listener's open, the pairing prompt's list) waits for the store. The
  asking client knows its own record by the ref of the secret it holds
  and marks that prompt as its own. The asking client shows the request waiting, then
  approved once the record's ref reads `confirmed`, wherever the proof
  was given, then the change's actual outcome. It repeats the change
  once, with its secret: the layer dispatches its own changes again, the
  browser resubmits a typed credential's form (the hook answers
  `system_layer:resubmit`, so the server never holds the value; a page's
  own form that typed one is marked with the prompt it asks under, and
  emptied when that prompt ends), and a
  page is told `{:system_layer, id, :confirmed}` and repeats through
  `call/5`. A repeat answered `confirmation_required` with the same secret
  is still waiting; a repeat refused cancels its record, and the prompt
  shows the refusal; a `voided`, `expired` or `cancelled` fact for the
  ref ends the wait and says so.

  ## A reagent's question

  A reagent asks its person before an action it cannot undo
  (`Sanctum.Questions`), and the page's listening layer draws its card
  (`PrismWeb.SystemLayer.Question`) on every open screen of the person's:
  on a question's `opened` fact it reads that ref through
  `question.pending` under its own session and draws it, and each open of
  the stream reads every question waiting, so a screen opened while one
  waits shows it. There is one card per question (`Prompt.question_id/1`),
  so a read that races its fact draws one. It leaves on the question's
  `answered`, `expired` or `withdrawn` fact, letting go of any
  confirmation it waited on. The desktop's layer and the panel's draw
  none. A choice sends its answer through `question.answer`; the card's
  "Don't allow" is "Don't allow", once, and its × or Escape puts it away,
  answering nothing. A card reports to the page
  `:confirmed` once its answer is kept, and `:dismissed` on its "Don't
  allow", so a page that lists permissions reads them again; every other
  answer the layer hears of, given on another of the person's screens, is
  reported `:confirmed` under its card's id whether or not the layer drew
  that card, once for each question. A question's expiry or withdrawal
  reports nothing.

  "Always allow" for any caller needs a fresh confirmation. It is the
  layer's own change: its confirmation is drawn inside the card, which
  hides its choices, keeps the answer and repeats it once on `confirmed`,
  wherever the card then stands, open or behind another's confirmation;
  cancelled, voided or expired, the confirmation leaves the card and its
  choices show again, unanswered. On every other screen of the person's
  that confirmation arrives from the stream, and goes in front of an open
  question card, which waits first in line and comes back when the
  confirmation leaves: cancelling the confirmation there answers nothing.
  Drawn as its own prompt, that confirmation, and the one the reagent's
  page asks for when its form sets the same answer, is titled by what it
  allows: the reagent, the action's title and everyone.

  The browser half (`assets/js/system_layer/`) draws the prompt in the
  top layer after leaving fullscreen and pointer lock, moves focus into it
  and returns focus on close; Escape puts every prompt away. Focus enters
  at the prompt's first control, except on a question's card and a grant's
  sheet, where it enters at the heading (`data-focus-first`), so that
  Enter answers nothing, no choice or scrolling block is ringed as the
  card opens, and a sheet opens at its top, not scrolled to its first
  control.
  While a modal prompt is open on any layer of the page, every frame is
  hidden and inert, so no frame holds the pointer or the screen over it.
  Every event the layer pushes names it (`layer`, its id), because a page
  can hold two layers and every hook on a page hears every push.
  Every prompt is modal and holds focus.

  ## The fallback's notice

  When the person's canvas falls back to the shipped one (`Prism.Fallback`),
  the view places one line in the shelf's area with `send_update(
  PrismWeb.SystemLayer, id: id, notice: %{id: id, fallback: fallback,
  standard: standard})`, and takes it away with `notice: nil`. Its sentence
  names the fallback's reason: the canvas did not start (`:not_ready`), its
  new version could not be used (`:not_validated`), or it stopped
  (`:gone`); then what its place holds, as the view tells it (`standard`):
  the standard canvas showing (`:showing`), waiting for its grant
  (`:ungranted`), or none that could be opened (`:none`). It is no prompt: it waits in no
  queue, holds no focus and hides no frame, so the windows, the tiles and
  the assistant stay usable beside it, and a prompt that arrives meanwhile
  opens at once. Its offers are the fallback's: trying again reports
  `{:system_layer, id, {:confirmed, :retry}}` and dispatches nothing; the
  kept version reports `{:confirmed, :kept}` once `canvas.restore`
  answers, and a refusal is said on the line. The view opens the canvas
  again on either; the layer stops and starts no frame itself.
  """

  use PrismWeb, :live_component

  alias Phoenix.LiveView.JS
  alias Prism.Fallback
  alias PrismWeb.Ops
  alias PrismWeb.SystemLayer.{Listener, Pairing, Prompt, Question, RestoreChecklist, Share}
  alias Sanctum.Context

  @layer_id "system-layer"
  # A panel ends itself this long after its record's expiry, so the home
  # has refused the record before the page says it expired.
  @expiry_grace_ms 250
  @stream "prompt.changes"

  # Where a page keeps the secrets of the changes it asked for.
  @asks :system_layer_asks
  # Where a view keeps the nested views whose prompts it placed.
  @relays :system_layer_relays

  # A release's outcome that the approval could not be withdrawn: a
  # release's own (`:withdraw_failed`) or a refused repeat's
  # (`{:withdraw_failed, reason}`), and that outcome as a prompt is told it.
  defguardp is_withdraw_failed(reason)
            when reason == :withdraw_failed or
                   (is_tuple(reason) and tuple_size(reason) == 2 and
                      elem(reason, 0) == :withdraw_failed)

  # A change's own answer that its outcome is unknown.
  defguardp is_uncertain(reason)
            when (is_struct(reason, Prima.Refusal) and
                    :erlang.map_get(:class, reason) == :uncertain) or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :uncertain)

  defguardp is_unwithdrawn(outcome)
            when is_tuple(outcome) and tuple_size(outcome) == 2 and elem(outcome, 0) == :refused and
                   is_withdraw_failed(elem(outcome, 1))

  @doc "The id the layer is mounted under on a page that holds one."
  @spec layer_id() :: String.t()
  def layer_id, do: @layer_id

  @doc "The DOM id of the desktop's own layer, beside the page's in the same document."
  @spec desktop_layer_id() :: String.t()
  def desktop_layer_id, do: "system-layer-desktop"

  @doc "Show `prompt` in the layer mounted under `id`."
  @spec show(String.t(), Prompt.t()) :: :ok
  def show(id \\ @layer_id, prompt) do
    send_update(__MODULE__, id: id, prompt: prompt)
    :ok
  end

  @doc """
  Ask the person a page's own yes or no on the layer `id` of this view
  (`Prompt.ask/2`): `ask`'s `title`, `sentence` and `label`, the act's
  name on its right button, and the `event` (with `params`, none when
  absent) its act sends back to the view or component whose `socket`
  asked.
  """
  @spec ask(Phoenix.LiveView.Socket.t(), map(), String.t()) :: Phoenix.LiveView.Socket.t()
  def ask(socket, ask, id \\ @layer_id) do
    to =
      case socket.assigns do
        %{myself: %Phoenix.LiveComponent.CID{} = cid} -> {self(), cid}
        _view -> self()
      end

    {:ok, prompt} = Prompt.ask(ask, to)
    show(id, prompt)
    socket
  end

  # ---------------------------------------------------------------------------
  # A view asking for a grant
  # ---------------------------------------------------------------------------

  @doc """
  The `:grant` prompt `id` for the entry `ref`, read under `ctx` (a
  context, or a socket holding one, as `PrismWeb.Ops.call_tool/3` takes
  it): the consent walk's plan as `profile.plan` answers it, with what its
  head holds (`head_bindings`, and `shape_diff` when the
  shape moved), its preview of what the grant opens with
  (`Prism.ConsentChoices.initial_choices/2`: on a re-grant, what
  the head binds with its lifetime, never wider, and elsewhere the plan's
  suggestions bound for the required needs of the app and of each
  dependency) under the narrowing it holds (`head_narrowing`: a method the head narrowed off,
  or one newly asked for, opens off; a first grant opens on the ask),
  when the
  person's session ends (`session.whoami`'s `session_expires_at`, which
  a "this session" lifetime is held to), and the athanor they were read
  in. A suggestion the home refuses to preview opens the grant with
  nothing bound, for the person to choose, and carries the home's
  sentence for the refusal (`suggestion_refused`), which the sheet shows
  until the person's next choice previews. `opts[:label]` names the
  profile label the grant is for (the `"default"` profile when absent).
  `opts[:account]` names the account the grant is opened for, `%{name,
  dep, from, need}` (`dep` nil for the app's own calls, `from` nil for the
  grant's source, `need` nil for the edge's one credential need; an absent
  key is nil), carried on the subject as `account`: the grant opens with
  that account's row (`Prism.ConsentChoices.open_account/3`), a
  dependency's default a profile lends switched first to the entry it
  lends, so the preview is of that default; an account the plan has no
  edge for opens the grant without it, saying why.
  The sheet the prompt shows takes the walk on from there. A plan whose
  closure is unresolved opens with no preview, naming what is missing,
  and offers nothing to commit. `{:error, reason}` when the plan or the
  preview cannot be read, which the asker shows instead of a prompt.
  """
  @spec grant_prompt(
          Context.t() | Phoenix.LiveView.Socket.t(),
          String.t(),
          String.t(),
          keyword()
        ) :: {:ok, Prompt.t()} | {:error, term()}
  def grant_prompt(ctx_or_socket, id, ref, opts \\ []) when is_binary(id) and is_binary(ref) do
    label = Keyword.get(opts, :label)
    account = account_of(Keyword.get(opts, :account))
    plan_args = Prima.MapUtil.put_present(%{"ref" => ref}, "label", label)

    with %Context{athanor_id: athanor_id} when is_binary(athanor_id) <-
           context_of(ctx_or_socket),
         {:ok, plan} <- Ops.call_tool(ctx_or_socket, "profile/plan", plan_args),
         {:ok, decisions, preview, refused} <-
           first_walk(ctx_or_socket, {ref, label, account}, plan) do
      {:ok,
       %{
         id: id,
         kind: :grant,
         action: :grant,
         subject:
           %{
             ref: ref,
             athanor_id: athanor_id,
             plan: plan,
             preview: preview,
             decisions: decisions
           }
           |> Prima.MapUtil.put_present(:session_expires_at, session_end(ctx_or_socket))
           |> Prima.MapUtil.put_present(:suggestion_refused, refused)
           |> Prima.MapUtil.put_present(:account, account)
       }}
    else
      {:error, reason} -> {:error, reason}
      _no_athanor -> {:error, :no_athanor}
    end
  end

  # The account a grant is opened for with each of its places named, an
  # absent one nil; the prompt holds it to its shape (`Prompt`).
  defp account_of(nil), do: nil

  defp account_of(%{} = account),
    do: Map.merge(%{name: nil, dep: nil, from: nil, need: nil}, account)

  # The decisions the grant opens with, their preview, and why the
  # suggestions were not bound, if they were not: the plan's suggestions
  # bound for the required needs, and the account it is opened for beside
  # its edge's default; with nothing bound when the home
  # refuses to preview the suggestions, so the person chooses, and the
  # home's sentence for that refusal, which the sheet shows.
  defp first_walk(_ctx_or_socket, {ref, label, _account}, %{unresolved: %{}} = plan),
    do: {:ok, first_decisions(ref, label, plan, %{}), nil, nil}

  defp first_walk(ctx_or_socket, {ref, label, account}, plan) do
    initial = Prism.ConsentChoices.initial_choices(plan, DateTime.utc_now())
    suggested = with_account(plan, initial, account)
    decisions = first_decisions(ref, label, plan, suggested)

    case first_preview(ctx_or_socket, decisions) do
      {:ok, preview} ->
        {:ok, decisions, preview, nil}

      {:error, refused} when suggested != %{} ->
        bare = first_decisions(ref, label, plan, %{})

        with {:ok, preview} <- first_preview(ctx_or_socket, bare),
             do: {:ok, bare, preview, Ops.error_message(refused)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The choices with the account placed, a lent default switched to the
  # entry its profile lends; an account the plan has no edge for leaves
  # them as they are, and the sheet says why.
  defp with_account(_plan, choices, nil), do: choices

  defp with_account(plan, choices, %{name: name} = account) when is_binary(name) do
    case Prism.ConsentChoices.open_account(plan, choices, account) do
      {:ok, placed} -> placed
      {:error, _sentence} -> choices
    end
  end

  defp with_account(_plan, choices, _malformed), do: choices

  # A re-grant opens on the narrowing its head holds against the ask
  # (`profile.plan`'s `head_narrowing`), never wider: a method the grant
  # narrowed off opens off, and so does one newly asked for, which the
  # grant never covered. A first grant has none, and opens on the ask.
  defp first_decisions(ref, label, plan, choices) do
    Prism.ConsentChoices.decisions(
      ref,
      label,
      head_narrowing(plan),
      choices,
      head_decisions(plan)
    )
  end

  defp head_narrowing(%{head_narrowing: %{} = narrowing}), do: narrowing
  defp head_narrowing(_first_grant), do: %{}

  # What the head decided that the walk offers no choice of: its invoke
  # mode and an entry's tool servers (`profile.plan`'s
  # `head_decisions`), so the re-grant renews them as they were.
  defp head_decisions(%{head_decisions: %{} = held}), do: held
  defp head_decisions(_first_grant), do: %{}

  defp first_preview(ctx_or_socket, decisions),
    do: Ops.call_tool(ctx_or_socket, "profile/preview", %{"decisions" => decisions})

  # When the person's session ends, as `session.whoami` answers it: none
  # for a credential that is no session, or when it cannot be read.
  defp session_end(ctx_or_socket) do
    case Ops.call_tool(ctx_or_socket, "session/whoami", %{}) do
      {:ok, %{session_expires_at: at}} when is_binary(at) -> at
      _none -> nil
    end
  end

  defp context_of(%Context{} = ctx), do: ctx
  defp context_of(%Phoenix.LiveView.Socket{assigns: %{context: ctx}}), do: ctx
  defp context_of(_other), do: nil

  @doc """
  Place a nested view's prompt in this view's layer `id`, under this
  view's context; its outcome goes back to the nested view's `pid`
  (`relayed/2`).
  """
  @spec relay(Phoenix.LiveView.Socket.t(), pid(), term(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def relay(socket, pid, prompt, id \\ @layer_id) when is_pid(pid) do
    show(id, prompt)

    case Prompt.id_of(prompt) do
      nil ->
        socket

      prompt_id ->
        Phoenix.Component.assign(socket, @relays, Map.put(relays(socket), prompt_id, pid))
    end
  end

  @doc """
  What a view does with its layer's report on a prompt it placed for a
  nested view: the report forwarded to that view, `{:relayed, socket}`,
  which lets go of the view once the prompt ended; `:none` for a report
  on a prompt of this view's own.
  """
  @spec relayed(Phoenix.LiveView.Socket.t(), {:system_layer, String.t(), term()}) ::
          {:relayed, Phoenix.LiveView.Socket.t()} | :none
  def relayed(socket, {:system_layer, prompt_id, outcome} = report) do
    case Map.fetch(relays(socket), prompt_id) do
      {:ok, pid} ->
        send(pid, report)

        socket =
          if ended?(outcome),
            do: Phoenix.Component.assign(socket, @relays, Map.delete(relays(socket), prompt_id)),
            else: socket

        {:relayed, socket}

      :error ->
        :none
    end
  end

  defp relays(socket), do: Map.get(socket.assigns, @relays, %{})

  # A refused confirmation leaves its prompt open; any other outcome, a
  # prompt never drawn included, ends it.
  defp ended?({:refused, :invalid_prompt}), do: true
  defp ended?({:refused, _reason}), do: false
  defp ended?(_outcome), do: true

  # ---------------------------------------------------------------------------
  # A page asking for a sensitive change
  # ---------------------------------------------------------------------------

  @doc """
  Dispatch `tool` with `args` for a page, through `PrismWeb.Ops.call_tool/4`,
  as the change `tag` names (a term the page chooses, one per change it
  can ask for).

  A change the page already asked for under `tag` and still holds the
  secret of is dispatched naming it: the repeat. A repeat the operation
  refuses is released, as `release/3` releases a held ask: its record is
  cancelled, the prompt shows the refusal, and the secret leaves the
  page. A cancel answered `not_pending` (the operation consumed the record
  before it refused, or the record had ended) shows the refusal alone; any
  other failed cancel adds that the approval could not be withdrawn and
  ends at its expiry. Answers:

    * `{:ok, result, socket}` and `{:error, reason, socket}` — the
      operation's own answer, a refused repeat's included;
    * `{:asked, socket}` — the change needs a fresh confirmation: the page
      holds the signal's secret, never rendered, and the layer shows the
      prompt, marked as this client's own. A repeat answered with the same
      secret is still waiting.

  `opts`: `:form`, the DOM id of the form that typed the change, when its
  values must not stay on the server: the browser resubmits it once the
  record is confirmed, and the page dispatches it again as it arrives.
  Without one, the page repeats from `reported/2`, which its hook hands
  to the page's `c:PrismWeb.SystemLayer.Hook.system_layer_repeat/4`. `:layer`, the id of
  the page's layer (`layer_id/0` when absent). `reported/2` needs no id:
  it reads only what this page holds.
  """
  @spec call(Phoenix.LiveView.Socket.t(), term(), String.t(), map(), keyword()) ::
          {:ok, term(), Phoenix.LiveView.Socket.t()}
          | {:error, term(), Phoenix.LiveView.Socket.t()}
          | {:asked, Phoenix.LiveView.Socket.t()}
  def call(socket, tag, tool, args, opts \\ []) do
    result = Ops.call_tool(socket, tool, args, repeating(socket, tag))
    answer(socket, tag, tool, args, result, opts)
  end

  @doc """
  The options a dispatch of the change `tag` names carries
  (`PrismWeb.Ops.call_tool/4`): the secret of the ask the page holds under
  `tag`, which makes the dispatch its repeat, or none. For a page that
  dispatches off its own process, a change whose answer can take longer
  than the browser waits for an event, and hands the answer back to
  `answer/6` on its process; `call/5` is the two in one.
  """
  @spec repeating(Phoenix.LiveView.Socket.t(), term()) :: keyword()
  def repeating(socket, tag) do
    case held_for(socket, tag) do
      nil -> []
      held -> [confirmation_id: held.id]
    end
  end

  @doc """
  What `call/5` answers for `result`, the answer of `tool` dispatched with
  `args` as the change `tag` names, under the options `repeating/2` gave
  it: the held ask settled by it, and a new ask held and shown.
  """
  @spec answer(Phoenix.LiveView.Socket.t(), term(), String.t(), map(), term(), keyword()) ::
          {:ok, term(), Phoenix.LiveView.Socket.t()}
          | {:error, term(), Phoenix.LiveView.Socket.t()}
          | {:asked, Phoenix.LiveView.Socket.t()}
  def answer(socket, tag, tool, args, result, opts \\ []) do
    held = held_for(socket, tag)
    socket = if held, do: settle_held(socket, held, result), else: socket

    case result do
      {:error, {:confirmation_required, %{id: id}}} when is_map(held) and id == held.id ->
        {:asked, socket}

      {:error, {:confirmation_required, %{id: id} = signal}} when is_binary(id) ->
        form = Keyword.get(opts, :form)
        repeat = if form, do: nil, else: {tool, args}
        layer = Keyword.get(opts, :layer, @layer_id)
        {:asked, ask(socket, signal, tag, repeat, form, layer)}

      {:ok, value} ->
        {:ok, value, socket}

      {:error, reason} ->
        {:error, reason, socket}
    end
  end

  @doc """
  Let the change a page holds under `tag` go with no dispatch, when the
  change it binds is no longer to be made: the record is cancelled
  (`confirmation.cancel`), the prompt shows `reason` as the change's
  outcome, and the secret leaves the page. It is the one way a held ask
  ends without its dispatch, which `call/5` also takes for a repeat the
  operation refuses, as `call/5`'s settlement is the way it ends with one,
  so a held proof never stays behind on a page that sends nothing.
  Answers `{:released, socket}`; `{:cancel_failed, socket}` when the
  record could not be cancelled, the secret let go all the same, the
  prompt told so and the record ending at its expiry; or `{:none, socket}`
  when nothing is held under `tag`. The prompt ends on the outcome told
  it, whichever reaches the layer first of it and the record's own
  `cancelled` fact.
  """
  @spec release(Phoenix.LiveView.Socket.t(), term(), term()) ::
          {:released | :cancel_failed | :none, Phoenix.LiveView.Socket.t()}
  def release(socket, tag, reason) do
    case held_for(socket, tag) do
      nil -> {:none, socket}
      held -> release_held(socket, held, {:refused, reason})
    end
  end

  @doc """
  What a page's hook (`PrismWeb.SystemLayer.Hook`) does with what its
  layer reported: `{:repeat, tag, tool, args, socket}` when a change it
  asked for was confirmed and the page repeats it (through `call/5`, with
  the same `tag`), or `{:ok, socket}`.
  A change that ended — dismissed, cancelled, voided or expired — lets
  its secret go.
  """
  @spec reported(Phoenix.LiveView.Socket.t(), {:system_layer, String.t(), term()}) ::
          {:repeat, term(), String.t(), map(), Phoenix.LiveView.Socket.t()}
          | {:ok, Phoenix.LiveView.Socket.t()}
  def reported(socket, {:system_layer, prompt_id, outcome}) do
    case Map.get(asks(socket), prompt_id) do
      nil ->
        {:ok, socket}

      %{repeat: {tool, args}, tag: tag} when outcome == :confirmed ->
        {:repeat, tag, tool, args, socket}

      %{} when outcome == :confirmed ->
        {:ok, socket}

      %{} ->
        {:ok, drop_ask(socket, prompt_id)}
    end
  end

  defp asks(socket), do: Map.get(socket.assigns, @asks, %{})

  defp held_for(socket, tag),
    do: socket |> asks() |> Map.values() |> Enum.find(&(&1.tag == tag))

  defp ask(socket, %{id: id} = signal, tag, repeat, form, layer) do
    ref = Prima.Confirmation.ref(id)
    prompt_id = Prompt.confirmation_id(ref)

    send_update(__MODULE__,
      id: layer,
      ask: %{
        ref: ref,
        operation: Map.get(signal, :operation),
        expires_at: Map.get(signal, :expires_at),
        form: form
      }
    )

    held = %{id: id, ref: ref, tag: tag, repeat: repeat, form: form, layer: layer}
    Phoenix.Component.assign(socket, @asks, Map.put(asks(socket), prompt_id, held))
  end

  # A repeat's answer, told to the layer: the same secret is still waiting;
  # another one means the record no longer answers this change, which is
  # cancelled and asked for again; a completed change is the outcome; a
  # change whose outcome is unknown used its approval, so nothing is
  # withdrawn and the outcome is its own sentence, never a refusal; and
  # any other refused one is released, its record cancelled and its
  # refusal the outcome, so its proof never stays behind confirmed.
  defp settle_held(socket, held, result) do
    prompt_id = Prompt.confirmation_id(held.ref)

    case result do
      {:error, {:confirmation_required, %{id: id}}} when id == held.id ->
        outcome(held, :waiting)
        socket

      {:error, {:confirmation_required, _another}} ->
        {_released, socket} = release_held(socket, held, {:refused, :asked_again})
        socket

      {:ok, _value} ->
        outcome(held, :completed)
        drop_ask(socket, prompt_id)

      {:error, reason} when is_uncertain(reason) ->
        outcome(held, {:uncertain, reason})
        drop_ask(socket, prompt_id)

      {:error, reason} ->
        {_released, socket} =
          release_held(socket, held, {:refused, reason}, &refused_unwithdrawn(reason, &1))

        socket
    end
  end

  # A held ask let go with no dispatch: its record cancelled, then its
  # prompt told what came of it — `outcome` once the cancel landed, and
  # what `unwithdrawn` makes of the cancel's refusal when it did not
  # (by default, that the approval could not be withdrawn) — and its
  # secret dropped either way.
  defp release_held(
         socket,
         held,
         outcome,
         unwithdrawn \\ fn _ -> {:refused, :withdraw_failed} end
       ) do
    socket_after = drop_ask(socket, Prompt.confirmation_id(held.ref))

    case Ops.call_tool(socket, "confirmation/cancel", %{"ref" => held.ref}) do
      {:ok, _} ->
        outcome(held, outcome)
        {:released, socket_after}

      {:error, cancel_refused} ->
        outcome(held, unwithdrawn.(cancel_refused))
        {:cancel_failed, socket_after}
    end
  end

  # A refused repeat whose record could not be cancelled: a record no
  # longer waiting (the operation consumed it before it refused, or it
  # had ended) leaves nothing to withdraw, so the refusal is shown alone;
  # any other failure adds that the approval ends at its expiry.
  defp refused_unwithdrawn(reason, %Prima.Refusal{reason: :not_pending}), do: {:refused, reason}
  defp refused_unwithdrawn(reason, :not_pending), do: {:refused, reason}
  defp refused_unwithdrawn(reason, _cancel_refused), do: {:refused, {:withdraw_failed, reason}}

  defp outcome(%{ref: ref, layer: layer}, outcome),
    do: send_update(__MODULE__, id: layer, outcome: {ref, outcome})

  defp drop_ask(socket, prompt_id),
    do: Phoenix.Component.assign(socket, @asks, Map.delete(asks(socket), prompt_id))

  # ---------------------------------------------------------------------------
  # Mount and updates
  # ---------------------------------------------------------------------------

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       current: nil,
       queue: [],
       error: nil,
       covered: false,
       listen: true,
       listening: nil,
       panels: %{},
       held: %{},
       pairing: nil,
       restoring: %{},
       notice: nil,
       notice_error: nil,
       athanor_route: nil,
       athanor_name: nil,
       restore_checklist: :unread,
       restore_places: %{},
       restore_notice: nil,
       restore_error: nil,
       reenabling: %{},
       answered_here: MapSet.new()
     )}
  end

  @impl true
  # A prompt is drawn without reading the store, so it shows whether or not
  # the store can answer; the reads it triggers — the listener's open and
  # the pairing prompt's list — run on a current context
  # (`CyfrWeb.ContextGuard.guard/2`), as does every update that reads the
  # context. A fact of the stream is taken only in the focus its listener
  # was opened for (`deliver/3`).
  def update(%{prompt: prompt} = assigns, socket) do
    socket = socket |> assign(Map.drop(assigns, [:prompt])) |> place(prompt)

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, &{:noreply, &1 |> listen() |> load_shown()})

    {:ok, socket}
  end

  def update(%{fact: fact, tag: tag}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, on_fact(&1, fact)})
      end)

    {:ok, socket}
  end

  def update(%{ask: ask}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, on_ask(&1, ask)})
    {:ok, socket}
  end

  # The view withdrew a prompt it placed (`withdraw/2`).
  def update(%{withdraw: prompt_id}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, &{:noreply, withdraw(&1, prompt_id)})

    {:ok, socket}
  end

  # A completed change closes its prompt and shows the next, which may
  # read through the context: inside the guard, as every update that acts
  # on it.
  def update(%{outcome: {ref, outcome}}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, &{:noreply, on_outcome(&1, ref, outcome)})

    {:ok, socket}
  end

  # An expiry reads no context: it runs whether or not the context stands
  # now, since its timer is sent once. A frame's request it ends is settled
  # in the CYFR the request was held in (`confirmation_ended/3`).
  def update(%{expire: ref}, socket), do: {:ok, expire(socket, ref)}

  # The grant's walk as the sheet holds it now (`walk/2`).
  def update(%{walk: walk}, socket), do: {:ok, walk(socket, walk)}

  # The sheet's "Paste your <provider> API key": a credential entry in
  # front of the grant that asked for it (`connect/2`).
  def update(%{connect: request}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, connect(&1, request)})
    {:ok, socket}
  end

  # The sheet's walk at the moment the person confirmed, which the layer
  # commits (`commit_walk/2`).
  def update(%{commit: walk}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &commit_walk(&1, walk))
    {:ok, socket}
  end

  def update(%{listen: :ended}, socket) do
    socket = assign(socket, :listening, nil)
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, listen(&1)})
    {:ok, socket}
  end

  # The fallback's notice placed, replaced or taken away: a restore that
  # waited on a grant for a notice no longer shown is let go.
  def update(%{notice: notice}, socket) do
    case {socket.assigns.notice, notice} do
      {%{id: id}, %{id: id}} ->
        {:ok, assign(socket, :notice, notice)}

      {shown, notice} ->
        socket = if shown, do: drop_restoring(socket, shown.id), else: socket
        {:ok, assign(socket, notice: notice, notice_error: nil)}
    end
  end

  # The view's own assigns: its context, which may have moved to another
  # athanor (a page focused on another), so a grant planned in the one
  # it left ends here.
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> end_moved_grants() |> listen() |> read_checklist()}
      )

    {:ok, socket}
  end

  # ---------------------------------------------------------------------------
  # The stream
  # ---------------------------------------------------------------------------

  # Opened once per connected view with a person behind it, in the view's
  # process, so the open is decided and recorded before the listener runs;
  # opened again when the view moves to another athanor, whose records are
  # another topic's. The listener hands its facts back under the focus it
  # was opened for (`CyfrWeb.ContextGuard.capture/1`).
  # A start that was refused is remembered with its focus and tried again
  # when the focus moves. Each open, and each reopen at the grant's
  # deadline, reads the records already pending (`refresh/1`): a fact
  # announced before the listener started is not announced again. A
  # layer mounted with `listen: false` opens nothing.
  defp listen(%{assigns: %{listen: false}} = socket), do: socket

  defp listen(%{assigns: %{listening: %{athanor_id: athanor_id} = listening}} = socket) do
    case socket.assigns[:context] do
      %Context{athanor_id: ^athanor_id} ->
        socket

      _moved ->
        if is_pid(listening.pid), do: Listener.stop(listening.pid)
        socket |> assign(:listening, nil) |> listen()
    end
  end

  defp listen(%{assigns: %{listening: nil, context: %Context{} = ctx}} = socket) do
    if connected?(socket) and listenable?(ctx) do
      tag = CyfrWeb.ContextGuard.capture(socket)

      with {:ok, grant} <- Sanctum.Gate.open_stream(ctx, @stream, nil),
           {:ok, pid} <- Listener.start(self(), socket.assigns.id, ctx, grant, tag) do
        socket
        |> assign(:listening, %{pid: pid, grant_id: grant.grant_id, athanor_id: ctx.athanor_id})
        |> refresh()
      else
        _refused ->
          assign(socket, :listening, %{pid: nil, grant_id: nil, athanor_id: ctx.athanor_id})
      end
    else
      socket
    end
  end

  defp listen(socket), do: socket

  # The person's records still waiting for a proof, each shown as an
  # opened fact would show it: those the layer holds no panel for yet, and
  # none in a layer that hears only its own. A record already confirmed
  # asks nothing more of the person, so a page that mounts after the proof
  # opens no prompt for it, though its asker may never come back to
  # complete it.
  defp refresh(%{assigns: %{listen: :own}} = socket), do: socket

  defp refresh(socket) do
    socket =
      case pending_entries(socket) do
        {:ok, entries} ->
          Enum.reduce(entries, socket, fn entry, socket ->
            if Map.has_key?(socket.assigns.panels, entry.ref) or not shows_others?(socket) or
                 Map.get(entry, :state) == "confirmed",
               do: socket,
               else: open_entry(socket, entry)
          end)

        {:error, _unread} ->
          socket
      end

    if shows_others?(socket), do: open_questions(socket, %{}), else: socket
  end

  # Whether the layer draws a record no change of its own asked for: a
  # listening layer does, the page's. The desktop's does not, yet a record
  # its own change waits on is still drawn by the page's layer beside it,
  # as another client's request. That duplicate is accepted: the desktop
  # and the page are root views of their own, and short of a relay between
  # their processes no layer can draw for both. It is rare (a frame's
  # credential entry or a pairing change that asks for a fresh
  # confirmation), and both prompts follow the one record, so a proof or a
  # cancel in either ends the wait in both.
  defp shows_others?(%{assigns: %{listen: true}}), do: true
  defp shows_others?(_socket), do: false

  defp listenable?(%Context{plane: :external, authenticated: true} = ctx),
    do: present?(ctx.user_id) and present?(ctx.athanor_id)

  defp listenable?(%Context{}), do: false

  defp present?(value), do: is_binary(value) and value != ""

  # A fact of the stream: what happened to one record of the person's. A
  # layer that hears only its own records (`listen: :own`) opens no prompt
  # for another. A kind the layer does not draw is not its to follow.
  defp on_fact(socket, %{"kind" => :confirmation, "ref" => ref, "fact" => happened})
       when is_binary(ref) do
    case Map.get(socket.assigns.panels, ref) do
      nil when happened == :opened ->
        if shows_others?(socket), do: open_from_stream(socket, ref), else: socket

      nil ->
        socket

      panel ->
        fact(socket, ref, panel, happened)
    end
  end

  # A question opens a card on a layer that draws others' records, once:
  # a card already drawn or waiting is the same card. Its ending facts
  # take it away wherever it stands.
  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => :opened})
       when is_binary(ref) do
    if shows_others?(socket) and not known?(socket, Prompt.question_id(ref)),
      do: open_questions(socket, %{"ref" => ref}),
      else: socket
  end

  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => :answered})
       when is_binary(ref) do
    id = Prompt.question_id(ref)
    socket |> answered(id) |> end_question(id)
  end

  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => ended})
       when is_binary(ref) and ended in [:expired, :withdrawn],
       do: end_question(socket, Prompt.question_id(ref))

  defp on_fact(socket, _fact), do: socket

  # The person's waiting questions `args` names (one by its `ref`, or
  # all), each drawn as its card, read under the layer's own session.
  defp open_questions(socket, args) do
    case Ops.call_tool(socket.assigns.context, "question/pending", args) do
      {:ok, %{questions: entries}} ->
        Enum.reduce(entries, socket, fn entry, socket ->
          case Prompt.question(entry) do
            {:ok, prompt} -> arrive(socket, prompt)
            {:error, :invalid_prompt} -> socket
          end
        end)

      {:error, _unread} ->
        socket
    end
  end

  # A question of the person's was answered: the page is told
  # `:confirmed`, since the answer may have left a permission, whether
  # this layer drew its card or not, as when the question opened and was
  # answered elsewhere before this page took its facts. An answer this
  # layer sent itself was reported when it landed (`answered_here/2`), so
  # its fact reports nothing again. A layer that draws no others' records
  # tells its page nothing.
  defp answered(socket, prompt_id) do
    here = socket.assigns.answered_here

    cond do
      MapSet.member?(here, prompt_id) ->
        assign(socket, :answered_here, MapSet.delete(here, prompt_id))

      shows_others?(socket) ->
        report(prompt_id, :confirmed)
        socket

      true ->
        socket
    end
  end

  # An answer this layer sent landed, and its page was told: its fact,
  # arriving after, is not told again.
  defp answered_here(socket, prompt_id),
    do: assign(socket, :answered_here, MapSet.put(socket.assigns.answered_here, prompt_id))

  # A question that stopped waiting: its card goes, open or waiting, and
  # a confirmation it waited on is cancelled.
  defp end_question(socket, prompt_id) do
    if known?(socket, prompt_id),
      do: socket |> drop_prompt_asks(prompt_id, cancel: true) |> remove_prompt(prompt_id),
      else: socket
  end

  # Another client's request, or this one's before it said so: shown with
  # the home's preview and the client that asked, before any proof.
  defp open_from_stream(socket, ref) do
    case pending_entry(socket, ref) do
      {:ok, entry} -> open_entry(socket, entry)
      _unread -> socket
    end
  end

  defp open_entry(socket, entry) do
    case Prompt.confirmation(entry, false) do
      {:ok, prompt} ->
        status = if Map.get(entry, :state) == "confirmed", do: :confirmed, else: :pending

        socket
        |> put_panel(entry.ref, %{
          prompt_id: prompt.id,
          entry: entry,
          own: false,
          origin: :stream,
          status: status
        })
        |> arrive(prompt)

      {:error, :invalid_prompt} ->
        socket
    end
  end

  # This client's own request reads confirmed: approved, and repeated once.
  # A fact delivered again finds it approved already, and repeats nothing.
  defp fact(socket, ref, %{own: true, status: status} = panel, :confirmed)
       when status in [:waiting, :pending] do
    socket = set_status(socket, ref, :approved)

    case panel.origin do
      :page ->
        report(panel.prompt_id, :confirmed)
        if panel.form, do: push_resubmit(socket, panel.form), else: socket

      :layer ->
        repeat_held(socket, ref)
    end
  end

  defp fact(socket, ref, %{own: false}, :confirmed), do: set_status(socket, ref, :confirmed)

  # A page's held ask its release already settled: the prompt keeps the
  # outcome the release told it when the record's own `cancelled` fact
  # arrives after it, since both say the same record ended and the outcome
  # says why. An outcome that the approval could not be withdrawn is the
  # exception: the fact shows the record was cancelled after all.
  defp fact(
         socket,
         _ref,
         %{own: true, origin: :page, status: {:refused, reason}} = panel,
         :cancelled
       )
       when not is_withdraw_failed(reason) do
    report(panel.prompt_id, {:refused, :cancelled})
    clear_forms(socket, panel)
  end

  defp fact(socket, ref, %{own: true} = panel, kind)
       when kind in [:cancelled, :voided, :expired] do
    socket = set_status(socket, ref, {:ended, kind})

    case panel.origin do
      :page ->
        report(panel.prompt_id, {:refused, kind})
        clear_forms(socket, panel)

      :layer ->
        confirmation_ended(socket, ref, kind)
    end
  end

  defp fact(socket, ref, %{own: false} = panel, kind)
       when kind in [:consumed, :cancelled, :voided, :expired] do
    socket
    |> drop_panel(ref)
    |> remove_prompt(panel.prompt_id)
  end

  defp fact(socket, _ref, _panel, _kind), do: socket

  # A page's own request: its prompt, marked as this client's, or the
  # prompt the stream opened for it first, marked now. A proof can land
  # before the ask does: the stream's `confirmed` fact then met no panel,
  # or a panel not yet this client's, and is not delivered again. So a
  # record that already reads confirmed, by the panel or by the home's own
  # read, is approved here and reported to the page once, as the fact
  # would have; a fact arriving after the ask finds it approved and reports
  # nothing more.
  defp on_ask(socket, %{ref: ref} = ask) do
    case Map.get(socket.assigns.panels, ref) do
      nil ->
        entry =
          case pending_entry(socket, ref) do
            {:ok, entry} -> entry
            _unread -> Map.take(ask, [:ref, :operation, :expires_at])
          end

        case Prompt.confirmation(entry, true) do
          {:ok, prompt} ->
            socket
            |> put_panel(ref, %{
              prompt_id: prompt.id,
              entry: entry,
              own: true,
              origin: :page,
              form: ask.form,
              status: :waiting
            })
            |> mark_form(ask.form, prompt.id)
            |> arrive(prompt)
            |> approve_landed(ref, Map.get(entry, :state) == "confirmed")

          {:error, :invalid_prompt} ->
            report(Prompt.confirmation_id(ref), {:refused, :invalid_prompt})
            socket
        end

      panel ->
        landed = panel.status == :confirmed or Map.get(panel.entry, :state) == "confirmed"

        socket
        |> put_panel(ref, %{panel | own: true, origin: :page, form: ask.form, status: :waiting})
        |> mark_form(ask.form, panel.prompt_id)
        |> mark_own(panel.prompt_id)
        |> approve_landed(ref, landed)
    end
  end

  # A proof that landed before its ask: approved, and reported to the page
  # (or its form sent again) as the `confirmed` fact does.
  defp approve_landed(socket, ref, true) do
    case Map.get(socket.assigns.panels, ref) do
      %{own: true, origin: :page} = panel ->
        socket = set_status(socket, ref, :approved)
        report(panel.prompt_id, :confirmed)
        if panel.form, do: push_resubmit(socket, panel.form), else: socket

      _other ->
        socket
    end
  end

  defp approve_landed(socket, _ref, false), do: socket

  # A completed change closes its prompt and lets go of the form that
  # typed it: the page shows what the change made (a secret to copy among
  # it), and nothing is left over it. A release's outcome replaces the
  # record's `cancelled` fact heard before it, so the prompt ends saying
  # why, whichever arrived first; an outcome that the approval could not
  # be withdrawn never does, since the fact shows it was.
  defp on_outcome(socket, ref, outcome) do
    case Map.get(socket.assigns.panels, ref) do
      nil ->
        socket

      %{status: {:ended, :cancelled}} when is_unwithdrawn(outcome) ->
        socket

      panel when outcome == :completed ->
        socket |> clear_forms(panel) |> drop_panel(ref) |> close_prompt(panel.prompt_id)

      _panel ->
        set_status(socket, ref, outcome)
    end
  end

  # A prompt that ended with nothing more to say leaves the layer: the next
  # one waiting is shown in its place.
  defp close_prompt(%{assigns: %{current: %{id: id}}} = socket, id),
    do: socket |> drop_prompt_asks(id) |> advance()

  defp close_prompt(socket, id),
    do: assign(socket, :queue, Enum.reject(socket.assigns.queue, &(&1.id == id)))

  # One record, read by its ref as the `request`.
  defp pending_entry(socket, ref) do
    with {:ok, entries} <- pending_entries(socket, %{"request" => ref}) do
      case Enum.find(entries, &(&1.ref == ref)) do
        nil -> {:error, :not_pending}
        entry -> {:ok, entry}
      end
    end
  end

  defp pending_entries(socket, args \\ %{}) do
    case Ops.call_tool(socket.assigns.context, "confirmation/pending", args) do
      {:ok, %{confirmations: entries}} -> {:ok, entries}
      {:error, reason} -> {:error, reason}
    end
  end

  # A page's form that typed a credential is marked, in the browser, with
  # the prompt it asks under; when that prompt ends — completed, dismissed,
  # cancelled, voided or expired — every form so marked is emptied, so the
  # typed value leaves the page with it.
  defp mark_form(socket, nil, _prompt_id), do: socket

  defp mark_form(socket, form, prompt_id),
    do: push_layer(socket, "system_layer:mark", %{form: form, prompt: prompt_id})

  defp clear_forms(socket, %{form: form, prompt_id: prompt_id}) when is_binary(form),
    do: push_layer(socket, "system_layer:clear", %{prompt: prompt_id, form: form})

  defp clear_forms(socket, _panel), do: socket

  # Every hook on the page hears every push, and a page may hold two
  # layers: each event names the layer whose hook acts on it.
  defp push_layer(socket, event, payload),
    do: push_event(socket, event, Map.put(payload, :layer, socket.assigns.id))

  # ---------------------------------------------------------------------------
  # Panels: one pending confirmation as a prompt shows it
  # ---------------------------------------------------------------------------

  # `panels` holds each record a prompt shows, by its ref: the prompt it is
  # drawn in, the entry `confirmation.pending` answered, whether this
  # client asked for it and who holds the secret (`:page`, `:layer`, or
  # nobody here, `:stream`), its status, the form a browser resubmits, and
  # what a fresh sign-in or a code began.
  defp put_panel(socket, ref, panel) do
    panel =
      Map.merge(
        %{
          status: :pending,
          form: nil,
          entry: nil,
          tab: false
        },
        panel
      )

    unless Map.has_key?(socket.assigns.panels, ref), do: expire_at(socket.assigns.id, ref, panel)
    assign(socket, :panels, Map.put(socket.assigns.panels, ref, panel))
  end

  # A record's expiry is announced only when its asker repeats after it, so
  # a request nobody repeats would wait forever on this page. Each panel
  # ends itself at its record's `expires_at` instead: the wait ends as
  # expired and a form that typed for it is emptied (`expire/2`).
  defp expire_at(id, ref, %{entry: %{expires_at: at}}) do
    case remaining_ms(at) do
      nil -> :ok
      ms -> send_update_after(__MODULE__, %{id: id, expire: ref}, ms + @expiry_grace_ms)
    end
  end

  defp expire_at(_id, _ref, _panel), do: :ok

  defp remaining_ms(%DateTime{} = at),
    do: max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0)

  defp remaining_ms(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> remaining_ms(at)
      _unreadable -> nil
    end
  end

  defp remaining_ms(_at), do: nil

  # A request still waiting past its expiry ends as expired, showing so
  # with no proof control left; one already approved, completed or ended
  # is left to the outcome it has. It reads nothing: the page's own request
  # is reported ended and its typed form let go, the layer's own lets go
  # of its secret, and another client's simply ends.
  defp expire(socket, ref) do
    case Map.get(socket.assigns.panels, ref) do
      %{own: true, origin: :page, status: status} = panel when status in [:pending, :waiting] ->
        report(panel.prompt_id, {:refused, :expired})
        socket |> set_status(ref, {:ended, :expired}) |> clear_forms(panel)

      %{own: true, origin: :layer, status: status} when status in [:pending, :waiting] ->
        socket
        |> set_status(ref, {:ended, :expired})
        |> confirmation_ended(ref, :expired)

      %{own: false, status: status} when status in [:pending, :confirmed] ->
        set_status(socket, ref, {:ended, :expired})

      _settled ->
        socket
    end
  end

  defp drop_panel(socket, ref),
    do: assign(socket, :panels, Map.delete(socket.assigns.panels, ref))

  defp set_status(socket, ref, status) do
    case Map.get(socket.assigns.panels, ref) do
      nil -> socket
      panel -> put_panel(socket, ref, %{panel | status: status})
    end
  end

  defp panel_of(panels, %{id: prompt_id}) do
    Enum.find_value(panels, fn {ref, panel} ->
      if panel.prompt_id == prompt_id, do: {ref, panel}
    end)
  end

  defp panel_of(_panels, nil), do: nil

  # The choices the shown question's card draws, by the names its buttons
  # carry (`Question.offered/1`): none while they are not drawn, under a
  # covered layer, on a client that cannot confirm, or while a
  # confirmation of an earlier choice waits in the card. The drawing and
  # the `question_answer` event both ask here, so no answer is sent that
  # the card does not show.
  defp question_offered(assigns) do
    with %{kind: :question} = prompt <- shown(assigns),
         true <- may_confirm?(assigns[:context], prompt),
         nil <- panel_of(assigns.panels, prompt) do
      Question.offered(prompt)
    else
      _not_drawn -> []
    end
  end

  # The panel of `ref` when its prompt is the open one: a click meant for a
  # prompt already gone never acts on another.
  defp open_panel(socket, ref) do
    with %{} = panel <- Map.get(socket.assigns.panels, ref),
         %{id: id} <- socket.assigns.current,
         true <- id == panel.prompt_id do
      {:ok, panel}
    else
      _other -> :none
    end
  end

  defp mark_own(socket, prompt_id) do
    mark = fn
      %{id: ^prompt_id, kind: :confirmation, subject: subject} = prompt ->
        %{prompt | subject: %{subject | own: true}}

      prompt ->
        prompt
    end

    assign(socket,
      current: socket.assigns.current && mark.(socket.assigns.current),
      queue: Enum.map(socket.assigns.queue, mark)
    )
  end

  defp remove_prompt(socket, prompt_id) do
    case socket.assigns.current do
      %{id: ^prompt_id} -> advance(socket)
      _other -> assign(socket, :queue, Enum.reject(socket.assigns.queue, &(&1.id == prompt_id)))
    end
  end

  defp push_resubmit(socket, form), do: push_layer(socket, "system_layer:resubmit", %{form: form})

  # ---------------------------------------------------------------------------
  # Arrival and the queue
  # ---------------------------------------------------------------------------

  # Placing a prompt reads nothing (`place/2`, `step/1`), so it is drawn
  # whatever the store answers; what a shown prompt reads, the pairing
  # prompt's list, is read after (`load_shown/1`), under the guard.
  defp arrive(socket, prompt), do: socket |> place(prompt) |> load_shown()

  defp place(socket, prompt) do
    case Prompt.validate(prompt) do
      {:ok, prompt} ->
        socket = panel_for(socket, prompt)

        cond do
          known?(socket, prompt.id) ->
            socket

          is_nil(socket.assigns.current) ->
            socket |> assign(current: prompt, error: nil) |> mark_shown()

          in_front?(prompt, socket.assigns.current) ->
            socket
            |> assign(
              current: prompt,
              queue: [socket.assigns.current | socket.assigns.queue],
              error: nil
            )
            |> mark_shown()

          true ->
            assign(socket, queue: socket.assigns.queue ++ [prompt])
        end

      {:error, :invalid_prompt} ->
        report(Prompt.id_of(prompt), {:refused, :invalid_prompt})
        socket
    end
  end

  # A confirmation prompt a parent sent itself shows its record as the
  # layer's own do: the subject is the entry.
  defp panel_for(socket, %{kind: :confirmation, id: id, subject: %{ref: ref} = subject}) do
    if Map.has_key?(socket.assigns.panels, ref) do
      socket
    else
      put_panel(socket, ref, %{
        prompt_id: id,
        entry: subject,
        own: subject.own,
        origin: if(subject.own, do: :page, else: :stream),
        status: if(subject.own, do: :waiting, else: :pending)
      })
    end
  end

  defp panel_for(socket, _prompt), do: socket

  # A confirmation of a question's answer, asked on another screen of the
  # person's, goes in front of an open question card, which waits first
  # in line: the card could otherwise be passed only by closing it, which
  # answers it.
  defp in_front?(%{kind: :confirmation, subject: %{operation: "question.answer"}}, %{
         kind: :question
       }),
       do: true

  defp in_front?(_prompt, _current), do: false

  defp known?(%{assigns: %{current: current, queue: queue}}, id) do
    match?(%{id: ^id}, current) or Enum.any?(queue, &(&1.id == id))
  end

  defp advance(socket), do: socket |> step() |> load_shown()

  # The next card in line that is not put away; the ones put away keep
  # their place.
  defp step(%{assigns: %{queue: queue}} = socket) do
    case Enum.split_while(queue, &away?/1) do
      {away, [next | rest]} ->
        socket
        |> assign(current: next, queue: away ++ rest, error: nil)
        |> mark_shown()

      {away, []} ->
        assign(socket, current: nil, queue: away, error: nil, pairing: nil)
    end
  end

  # The pairing prompt, as it is shown, has its list still to read.
  defp mark_shown(%{assigns: %{current: %{kind: :pairing, id: id}}} = socket),
    do: assign(socket, pairing: %{prompt_id: id, clients: :unread, waiting: :unread})

  defp mark_shown(socket), do: assign(socket, pairing: nil)

  # What a shown prompt reads: for the pairing prompt, the person's paired
  # clients and the passkeys waiting for their account.
  defp load_shown(%{assigns: %{pairing: %{clients: :unread} = pairing}} = socket),
    do:
      assign(socket, :pairing, %{
        pairing
        | clients: clients(socket),
          waiting: waiting_passkeys(socket)
      })

  defp load_shown(socket), do: socket

  defp report(id, outcome), do: send(self(), {:system_layer, id, outcome})

  defp settle(socket, prompt, :confirmed) do
    report(prompt.id, :confirmed)

    socket
    |> drop_prompt_asks(prompt.id)
    |> advance()
    |> restore_after_grant(prompt.id, :confirmed)
  end

  defp refuse(socket, prompt, reason, sentence) do
    report(prompt.id, {:refused, reason})
    assign(socket, :error, sentence)
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  # The footer's left button: no to what the card asks.
  @impl true
  def handle_event("dismiss", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.current do
        %{id: ^id} = prompt -> {:noreply, dismiss(socket, prompt)}
        _other -> {:noreply, socket}
      end
    end)
  end

  # A question's left button while the confirmation of an answer waits in
  # its card: that confirmation is what the card asks now, so it alone is
  # cancelled and the choices return, the question unanswered.
  def handle_event("cancel_answer", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with %{id: ^id, kind: :question} = prompt <- socket.assigns.current,
           {ref, %{status: status}} when status in [:pending, :waiting] <-
             panel_of(socket.assigns.panels, prompt) do
        Ops.call_tool(socket.assigns.context, "confirmation/cancel", %{"ref" => ref})
        {:noreply, confirmation_ended(socket, ref, :cancelled)}
      else
        _other -> {:noreply, socket}
      end
    end)
  end

  # × or Escape: a card whose record still waits is put away, deciding
  # nothing; any other card has nothing to keep and ends as its left
  # button ends it.
  def handle_event("put_away", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.current do
        %{id: ^id} = prompt ->
          if waits?(socket.assigns.panels, prompt),
            do: {:noreply, put_away(socket, prompt)},
            else: {:noreply, dismiss(socket, prompt)}

        _other ->
          {:noreply, socket}
      end
    end)
  end

  # The top bar's press: every card put away here comes back while its
  # record still waits, and a listening layer reads again what waits.
  def handle_event("bring_back", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, bring_back(&1)})
  end

  # What this tab put away before its page last went, by its records'
  # refs, which the hook keeps for the tab and hands back as the layer
  # mounts or its page reconnects (`hold_away/2`).
  def handle_event("hold_away", %{"refs" => refs}, socket) when is_list(refs) do
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, hold_away(&1, MapSet.new(refs))})
  end

  # A question's choice its card draws (`question_offered/1`), sent as its
  # answer (`Question.answer/1`).
  def handle_event("question_answer", %{"id" => id, "choice" => choice}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, prompt} <- open(socket, id, [:question]),
           true <- choice in question_offered(socket.assigns) do
        prompt = Map.delete(prompt, :said)

        {:noreply,
         socket |> assign(:current, prompt) |> question_answer(prompt, Question.answer(choice))}
      else
        _unanswerable -> {:noreply, socket}
      end
    end)
  end

  def handle_event("confirm", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:grant, :ask]) do
        {:ok, prompt} -> confirm(socket, prompt)
        :none -> {:noreply, socket}
      end
    end)
  end

  # A frame's request: approving runs its call as the layer's own change
  # and refusing ends it, each only once it has decided the request at its
  # one authority (`Cyfr.Requests.approve/2`, `Cyfr.Requests.decide/3`),
  # where whatever came first, an expiry or another decision, has already
  # ended it. A late one acts on nothing: the request's actual end is what
  # its frame is told.
  def handle_event("request_approve", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, prompt} <- open(socket, id, [:request]),
           false <- Map.has_key?(prompt.subject, :refused),
           :ok <- Cyfr.Requests.approve(socket.assigns.context.instance, prompt.subject.request) do
        {:noreply, request_run(socket, prompt)}
      else
        _decided -> {:noreply, socket}
      end
    end)
  end

  def handle_event("request_refuse", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, prompt} <- open(socket, id, [:request]),
           false <- Map.has_key?(prompt.subject, :refused),
           false <- decided?(socket, prompt.subject) do
        report(id, {:refused, :declined})
        {:noreply, socket |> drop_prompt_asks(id, cancel: true) |> advance()}
      else
        _decided -> {:noreply, socket}
      end
    end)
  end

  # The value is read out of the event's parameters and handed to the
  # dispatch; nothing here assigns, renders or logs it. A credential that
  # needs a fresh confirmation is typed again by the browser, which keeps
  # the form filled until its record is confirmed.
  def handle_event("enter_credential", %{"prompt_id" => id} = params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:credential_entry]) do
        {:ok, prompt} -> {:noreply, enter_credential(socket, prompt, params)}
        :none -> {:noreply, socket}
      end
    end)
  end

  # Trying again reads nothing and dispatches nothing, so the way back
  # works while the store cannot answer. The event names the notice it was
  # drawn for, so a late click meant for one already gone acts on nothing.
  def handle_event("notice_choose", %{"id" => id, "offer" => "retry"}, socket) do
    case socket.assigns.notice do
      %{id: ^id, fallback: fallback} ->
        if Fallback.choose(fallback, :retry) == :retry, do: report(id, {:confirmed, :retry})
        {:noreply, socket |> drop_restoring(id) |> assign(:notice_error, nil)}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("notice_choose", %{"id" => id, "offer" => "kept"}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.notice do
        %{id: ^id} = notice -> {:noreply, restore(socket, notice)}
        _gone -> {:noreply, socket}
      end
    end)
  end

  def handle_event("notice_choose", _params, socket), do: {:noreply, socket}

  # The sheet's audience and caps, held to `share.create`'s arguments
  # before anything is dispatched; the operation decides the rest.
  def handle_event("share_create", %{"prompt_id" => id} = params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:share]) do
        {:ok, prompt} ->
          case Share.args(prompt.subject, params) do
            {:ok, args} -> {:noreply, share_create(socket, prompt, args)}
            {:error, sentence} -> {:noreply, assign(socket, :error, sentence)}
          end

        :none ->
          {:noreply, socket}
      end
    end)
  end

  # The sharing sheet's choice as it changes, so the sheet says what the
  # share being made means (`PrismWeb.SystemLayer.Share`). It is kept on
  # the shown prompt itself, so it ends with that prompt, however it ends,
  # and a prompt arriving under the same id starts from none
  # (`Prompt.validate/1` keeps no choice). A change the sheet's form could
  # not have sent is not kept (`Share.choice/2`).
  def handle_event("share_change", %{"prompt_id" => id} = params, socket) do
    with {:ok, prompt} <- open(socket, id, [:share]),
         {:ok, choice} <- Share.choice(params, prompt.subject) do
      {:noreply, assign(socket, :current, Map.put(prompt, :choice, choice))}
    else
      _unkept -> {:noreply, socket}
    end
  end

  def handle_event(event, %{"id" => id, "client" => client_id}, socket)
      when event in ["pairing_remove", "pairing_allow_again"] and is_binary(client_id) do
    change = if event == "pairing_remove", do: :pairing_remove, else: :pairing_allow_again

    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:pairing]) do
        {:ok, prompt} -> {:noreply, pairing_change(socket, prompt, {change, client_id})}
        :none -> {:noreply, socket}
      end
    end)
  end

  # An installation of the CYFR app allowed onto the device list: a pasted
  # request is approved as it is; a typed code is resolved once, and the
  # person approves the request it named after comparing its check
  # (`Sanctum.Pairing.resolve/2`).
  def handle_event("pairing_install", %{"prompt" => id, "entry" => entry}, socket)
      when is_binary(entry) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:pairing]) do
        {:ok, prompt} -> {:noreply, pairing_install(socket, prompt, entry)}
        :none -> {:noreply, socket}
      end
    end)
  end

  def handle_event("pairing_approve", %{"id" => id, "request" => request}, socket)
      when is_binary(request) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:pairing]) do
        {:ok, prompt} -> {:noreply, pairing_change(socket, prompt, {:pairing_approve, request})}
        :none -> {:noreply, socket}
      end
    end)
  end

  # A passkey of the person's account confirms at the account pages, in a
  # new tab, with the record's request this CYFR mints.
  def handle_event("prove_passkey", %{"ref" => ref}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open_panel(socket, ref) do
        {:ok, _panel} -> {:noreply, hop(socket, ref)}
        :none -> {:noreply, socket}
      end
    end)
  end

  # A re-enable from the restore checklist: the operation is one of the
  # two and the item one the checklist lists here (`RestoreChecklist`).
  def handle_event("restore_reenable", %{"operation" => operation, "id" => id}, socket)
      when is_binary(operation) and is_binary(id) do
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, restore_reenable(&1, operation, id)})
  end

  # An event names the prompt it was drawn for, so a late click or Escape
  # meant for a prompt already settled never acts on the next one.
  defp open(socket, id, kinds) do
    case socket.assigns.current do
      %{id: ^id, kind: kind} = prompt -> if kind in kinds, do: {:ok, prompt}, else: :none
      _other -> :none
    end
  end

  # ---------------------------------------------------------------------------
  # Confirmations
  # ---------------------------------------------------------------------------

  # A page's yes: the card closes, then its act goes back to the view or
  # component that asked, exactly the event and params it named.
  defp confirm(socket, %{kind: :ask, id: id, subject: %{to: to, event: event, params: params}}) do
    report(id, :confirmed)
    socket = advance(socket)

    case to do
      {pid, cid} -> send_update(pid, cid, asked: {event, params})
      pid -> send(pid, {:system_layer_ask, event, params})
    end

    {:noreply, socket}
  end

  # A grant commits the walk the sheet holds at the moment of the confirm,
  # never one the sheet has moved past: the confirm asks the sheet, which
  # answers after every pick that came before it (`commit_walk/2`). A grant
  # planned in another athanor than the context's commits nothing.
  defp confirm(socket, %{kind: :grant, subject: subject} = prompt) do
    if subject.athanor_id != context_athanor(socket) do
      {:noreply, end_grant(socket, prompt)}
    else
      send_update(PrismWeb.ConsentSheetComponent,
        id: sheet_id(socket.assigns.id, prompt.id),
        confirm: prompt.id
      )

      {:noreply, socket}
    end
  end

  # The walk the sheet answered the confirm with, for the grant prompt it
  # names while that prompt is still the open one: its decisions and
  # bindings, under the plan and the preview of exactly those. While the
  # sheet reads a new preview there is nothing to commit yet.
  defp commit_walk(socket, %{prompt: prompt_id} = walk) do
    case open(socket, prompt_id, [:grant]) do
      {:ok, _prompt} ->
        socket = walk(socket, walk)
        %{subject: subject} = prompt = socket.assigns.current

        cond do
          subject.athanor_id != context_athanor(socket) ->
            {:noreply, end_grant(socket, prompt)}

          is_nil(subject.preview) ->
            {:noreply,
             assign(socket, :error, "Nothing to grant yet: the choices are being previewed.")}

          decided?(socket, subject) ->
            {:noreply, end_grant(socket, prompt)}

          true ->
            # A frame's request is decided by this commit: a refused one
            # leaves the grant open as the person's own, no longer the
            # frame's.
            prompt = %{prompt | subject: Map.delete(subject, :request)}

            args = %{
              "decisions" => subject.decisions,
              "plan_token" => subject.plan.plan_token,
              "proof" => subject.preview.proof,
              "commit_digest" => subject.preview.commit_digest,
              "expected_consent_revision" => Map.get(subject.plan, :expected_consent_revision)
            }

            {:noreply,
             socket
             |> assign(:current, prompt)
             |> dispatched(prompt, Ops.call_tool(socket, "profile/commit", args))}
        end

      :none ->
        {:noreply, socket}
    end
  end

  defp enter_credential(socket, %{subject: subject} = prompt, params) do
    secret = Map.get(params, "secret")
    destination = destination_params(params)
    name = entry_name(subject, params)

    cond do
      not belongs_here?(socket, subject) ->
        end_grant(socket, prompt)

      present(secret) == :blank ->
        assign(socket, :error, "Enter the credential to save it.")

      destination["hosts"] == [] ->
        assign(socket, :error, "Name the host the credential may be sent to.")

      name == :blank ->
        assign(socket, :error, "Name the entry to save it under.")

      true ->
        args =
          %{
            "name" => name,
            "kind" => "api_key",
            "fields" => %{subject.field => secret},
            "destination" => destination,
            "disclose" => disclose_param(params)
          }
          |> Prima.MapUtil.put_present("provider_hint", subject[:provider])

        case layer_call(socket, prompt, :resubmit, "vault/create", args) do
          {:asked, socket} -> socket
          {:done, result, socket} -> entered(socket, prompt, result)
        end
    end
  end

  # The name an entry is saved under: the subject's, or, for an entry a
  # grant asked for, the one the person left in the form's name field.
  defp entry_name(%{return: _return}, params) do
    case String.trim(to_string(Map.get(params, "name", ""))) do
      "" -> :blank
      name -> name
    end
  end

  defp entry_name(subject, _params), do: subject.name

  # An entry a grant asked for goes back to that grant, bound to the need
  # it was made for; the grant plans again before anything is confirmed.
  defp entered(
         socket,
         %{subject: %{return: return} = subject} = prompt,
         {:ok, %{entry: %{id: id}}}
       )
       when is_binary(id) do
    if belongs_here?(socket, subject),
      do: socket |> bind_entered(return, id) |> settle(prompt, :confirmed),
      else: end_grant(socket, prompt)
  end

  defp entered(socket, prompt, result), do: dispatched(socket, prompt, result)

  defp bind_entered(socket, %{prompt: grant_id} = return, entry_id) do
    queue =
      Enum.map(socket.assigns.queue, fn
        %{id: ^grant_id, kind: :grant, subject: subject} = grant ->
          decisions =
            Prism.ConsentChoices.bind_entered(subject.decisions, return, entry_id)

          subject = %{subject | decisions: decisions, preview: nil} |> Map.put(:replan, true)
          %{grant | subject: subject}

        prompt ->
          prompt
      end)

    assign(socket, :queue, queue)
  end

  # The credential entry the open grant's sheet asked for, for the need
  # `request` names: shown now, in front of the grant, which waits first
  # in line and is shown again when the entry's prompt ends. A request for
  # a grant no longer open is late, and shows nothing.
  defp connect(socket, %{return: %{prompt: grant_id}} = request) do
    case socket.assigns.current do
      %{id: ^grant_id, kind: :grant} = grant ->
        prompt = %{
          id: "connect-#{System.unique_integer([:positive])}",
          kind: :credential_entry,
          action: :credential_entry,
          subject: %{
            name: request.provider,
            field: request.field,
            athanor_id: grant.subject.athanor_id,
            provider: request.provider,
            hosts: request.hosts,
            paths: request.paths,
            disclose_needed: request.disclose_needed,
            return: request.return
          }
        }

        case Prompt.validate(prompt) do
          {:ok, prompt} ->
            socket
            |> assign(current: prompt, queue: [grant | socket.assigns.queue], error: nil)
            |> mark_shown()

          {:error, :invalid_prompt} ->
            assign(socket, :error, "This account cannot be entered here.")
        end

      _gone ->
        socket
    end
  end

  defp connect(socket, _request), do: socket

  @doc """
  The destination a credential form names (`vault.create`'s
  `destination`): `hosts` from the `destination_hosts` field (comma,
  space or line separated, lower-cased), `scheme` from
  `destination_scheme` (`https` unless `http` is chosen), and `port`,
  `methods` and `paths` only when their fields name them. It is what the
  form submitted, prefilled or typed; the vault holds the result to
  `Prima.Destination`'s grammar.
  """
  @spec destination_params(map()) :: %{String.t() => term()}
  def destination_params(params) when is_map(params) do
    %{
      "hosts" =>
        params |> Map.get("destination_hosts", "") |> words() |> Enum.map(&String.downcase/1),
      "scheme" => if(Map.get(params, "destination_scheme") == "http", do: "http", else: "https")
    }
    |> put_words(
      "methods",
      params |> Map.get("destination_methods", "") |> words() |> Enum.map(&String.upcase/1)
    )
    |> put_words("paths", params |> Map.get("destination_paths", "") |> words())
    |> put_port(Map.get(params, "destination_port", ""))
  end

  @doc """
  Whether a credential form asks for the value to be disclosed to the
  app: only an explicit `disclose` checkbox turned on. Absent, the entry
  is attach-only.
  """
  @spec disclose_param(map()) :: boolean()
  def disclose_param(params) when is_map(params),
    do: Map.get(params, "disclose") in ["true", "on"]

  defp words(text) when is_binary(text),
    do: text |> String.split(~r/[\s,]+/, trim: true)

  defp words(_other), do: []

  defp put_words(map, _key, []), do: map
  defp put_words(map, key, words), do: Map.put(map, key, words)

  # A port the person typed is sent as typed when it is not a number, so
  # the vault's declaration refuses it rather than this form guessing.
  defp put_port(map, port) when is_binary(port) do
    case String.trim(port) do
      "" ->
        map

      trimmed ->
        case Integer.parse(trimmed) do
          {number, ""} -> Map.put(map, "port", number)
          _ -> Map.put(map, "port", trimmed)
        end
    end
  end

  defp put_port(map, _port), do: map

  defp restore(socket, %{fallback: fallback} = notice) do
    case Fallback.choose(fallback, :kept) do
      {:restore, reference} ->
        restored(
          socket,
          notice,
          Ops.call_tool(socket, "canvas/restore", %{"canvas" => reference})
        )

      {:error, :not_offered} ->
        socket
    end
  end

  # The kept version restored is a way back. A grant that waits for the
  # person comes first, and the restore is asked again once it is
  # confirmed; versions published since the canvas fell back are reported,
  # and nothing is merged.
  defp restored(socket, notice, {:ok, _restored}) do
    report(notice.id, {:confirmed, :kept})
    socket |> drop_restoring(notice.id) |> assign(:notice_error, nil)
  end

  defp restored(socket, notice, {:error, reason}) do
    case Prima.Refusal.classify(reason).class do
      :conflict ->
        assign(
          socket,
          :notice_error,
          "Your canvas's versions changed since it stopped, so nothing was changed. " <>
            "Try again to load it as it is now."
        )

      :consent_required ->
        restore_grant(socket, notice, reason)

      _other ->
        assign(socket, :notice_error, Ops.error_message(reason))
    end
  end

  # The grant is asked for the kept version itself, so the head it writes
  # records what that version reads, whatever the newest reads.
  defp restore_grant(socket, %{fallback: %Fallback{tincture: ref, kept: kept}} = notice, reason) do
    grant_id = "restore-grant-#{System.unique_integer([:positive])}"

    case grant_prompt(socket, grant_id, kept_ref(ref, kept)) do
      {:ok, grant} ->
        socket
        |> assign(:notice_error, nil)
        |> update(:restoring, &Map.put(&1, grant_id, notice.id))
        |> place(grant)

      _unread ->
        assign(socket, :notice_error, Ops.error_message(reason))
    end
  end

  defp kept_ref(ref, kept) when is_binary(kept) do
    case Prima.EntryRef.parse(ref) do
      {:ok, parsed} -> Prima.EntryRef.to_string(%{parsed | version: kept})
      {:error, _unparsed} -> ref
    end
  end

  defp kept_ref(ref, _no_kept), do: ref

  # A grant raised for a restore ended: confirmed, the restore is asked
  # again while its notice still stands; dismissed, the notice stays as it
  # was.
  defp restore_after_grant(socket, grant_id, outcome) do
    case Map.pop(socket.assigns.restoring, grant_id) do
      {nil, _restoring} ->
        socket

      {notice_id, restoring} ->
        socket = assign(socket, :restoring, restoring)

        case {outcome, socket.assigns.notice} do
          {:confirmed, %{id: ^notice_id} = notice} -> restore(socket, notice)
          _dismissed_or_gone -> socket
        end
    end
  end

  defp drop_restoring(socket, notice_id) do
    update(socket, :restoring, fn restoring ->
      restoring |> Enum.reject(fn {_grant, notice} -> notice == notice_id end) |> Map.new()
    end)
  end

  defp dispatched(socket, prompt, {:ok, _result}), do: settle(socket, prompt, :confirmed)

  # A refused commit consumed the walk's plan token whatever it answered:
  # the sheet plans again (the same choices over the same ask, or the grant
  # as it stands over an ask that moved), and the person may try again once
  # it has.
  defp dispatched(socket, %{kind: :grant} = prompt, {:error, reason}) do
    send_update(PrismWeb.ConsentSheetComponent,
      id: sheet_id(socket.assigns.id, prompt.id),
      replan: true
    )

    socket
    |> walk(%{prompt: prompt.id, plan: nil, preview: nil, decisions: prompt.subject.decisions})
    |> refuse(prompt, reason, Ops.error_message(reason))
  end

  defp dispatched(socket, prompt, {:error, reason}),
    do: refuse(socket, prompt, reason, Ops.error_message(reason))

  # ---------------------------------------------------------------------------
  # Grants
  # ---------------------------------------------------------------------------

  # The id of the sheet a grant prompt shows, in this layer.
  defp sheet_id(layer, prompt_id), do: "#{layer}-grant-#{prompt_id}"

  # The sheet's walk, taken into the open grant prompt it was drawn for:
  # the decisions it holds, and the plan and preview of exactly those, the
  # preview `nil` while the sheet reads one, and what the sheet held beside
  # them (`held`), which a sheet drawn again starts from. A walk for a
  # prompt no longer open is late and is dropped. Reads nothing.
  defp walk(
         socket,
         %{prompt: prompt_id, plan: plan, preview: preview, decisions: decisions} = walk
       ) do
    case socket.assigns.current do
      %{id: ^prompt_id, kind: :grant, subject: subject} = prompt ->
        subject =
          %{subject | plan: plan || subject.plan, preview: preview, decisions: decisions}
          |> Map.drop([:replan, :suggestion_refused])
          |> Prima.MapUtil.put_present(:held, Map.get(walk, :held))

        assign(socket, :current, %{prompt | subject: subject})

      _other ->
        socket
    end
  end

  # Every grant prompt planned in another athanor than the context's, and
  # every credential entry a grant raised there, open or waiting, ends
  # unconfirmed, as does a credential entry whose grant is gone: a key
  # typed for one athanor is never stored in another. The layer lets go of
  # what such an entry held, so a request it was waiting on is never made
  # again; the request is cancelled where the context reaches it, and a
  # record left in the athanor it was opened in lapses at its expiry.
  defp end_moved_grants(%{assigns: %{context: %Context{athanor_id: athanor_id}}} = socket) do
    socket |> end_prompts(&moved?(&1, athanor_id)) |> end_orphans()
  end

  defp end_moved_grants(socket), do: socket

  # A prompt the view withdrew, open or waiting, ends unconfirmed, as does
  # a credential entry it raised, and none of them is reported; the others
  # keep their places.
  defp withdraw(socket, prompt_id) do
    socket
    |> end_prompts(&match?(%{id: ^prompt_id}, &1), false)
    |> end_orphans(false)
  end

  # Every credential entry whose grant is no longer open or waiting ends.
  defp end_orphans(socket, report? \\ true) do
    grants =
      for %{kind: :grant, id: id} <- [socket.assigns.current | socket.assigns.queue], do: id

    end_prompts(socket, &orphaned?(&1, grants), report?)
  end

  defp moved?(%{kind: kind, subject: %{athanor_id: id}}, athanor_id)
       when kind in [:grant, :credential_entry],
       do: id != athanor_id

  defp moved?(_prompt, _athanor_id), do: false

  defp orphaned?(%{kind: :credential_entry, subject: %{return: %{prompt: grant}}}, grants),
    do: grant not in grants

  defp orphaned?(_prompt, _grants), do: false

  # Each prompt `ends?` names ends unconfirmed, reported `:dismissed`
  # unless `report?` is false.
  defp end_prompts(socket, ends?, report? \\ true) do
    {gone, kept} = Enum.split_with(socket.assigns.queue, ends?)

    socket =
      Enum.reduce(gone, assign(socket, :queue, kept), fn prompt, socket ->
        if report?, do: report(prompt.id, :dismissed)
        drop_prompt_asks(socket, prompt.id, cancel: true)
      end)

    if ends?.(socket.assigns.current),
      do: end_grant(socket, socket.assigns.current, report?),
      else: socket
  end

  defp end_grant(socket, prompt, report? \\ true) do
    if report?, do: report(prompt.id, :dismissed)
    socket |> drop_prompt_asks(prompt.id, cancel: true) |> advance()
  end

  # Whether a credential entry a grant raised still belongs to this
  # layer's context: the athanor its grant was planned in, and its grant
  # still waiting behind it. An entry no grant raised names neither.
  defp belongs_here?(socket, %{athanor_id: athanor_id, return: %{prompt: grant}}) do
    athanor_id == context_athanor(socket) and
      Enum.any?(socket.assigns.queue, &match?(%{id: ^grant, kind: :grant}, &1))
  end

  defp belongs_here?(_socket, _subject), do: true

  defp context_athanor(%{assigns: %{context: %Context{athanor_id: athanor_id}}}), do: athanor_id
  defp context_athanor(_socket), do: nil

  defp present(secret) when is_binary(secret) do
    if String.trim(secret) == "", do: :blank, else: :ok
  end

  defp present(_secret), do: :blank

  # ---------------------------------------------------------------------------
  # The layer's own sensitive changes
  # ---------------------------------------------------------------------------

  # Dispatch a change the layer asks for in `prompt`, naming the secret it
  # holds for that change when it holds one: `{:asked, socket}` while the
  # change waits for a proof, `{:done, result, socket}` with any other
  # answer. `repeat` says how the change is made again once confirmed:
  # `:resubmit`, by the browser; anything else, by the layer. It runs
  # under the view's context, or `ctx` where the change names one.
  defp layer_call(socket, prompt, repeat, tool, args, ctx \\ nil) do
    held = held_of(socket, prompt.id, repeat)
    opts = if held, do: [confirmation_id: held.id], else: []

    case Ops.call_tool(ctx || socket, tool, args, opts) do
      {:error, {:confirmation_required, %{id: id}}} when is_map(held) and id == held.id ->
        {:asked, set_status(socket, held.ref, :waiting)}

      {:error, {:confirmation_required, %{id: id}}} when is_binary(id) ->
        socket = drop_prompt_asks(socket, prompt.id, cancel: true)
        ref = Prima.Confirmation.ref(id)

        entry =
          case pending_entry(socket, ref) do
            {:ok, entry} -> entry
            _unread -> nil
          end

        socket =
          socket
          |> assign(
            :held,
            # The view's CYFR, kept with the change it holds: its end may
            # settle a frame's request where no context is read
            # (`confirmation_ended/3`, from an expiry).
            Map.put(socket.assigns.held, ref, %{
              id: id,
              ref: ref,
              prompt_id: prompt.id,
              repeat: repeat,
              instance: socket.assigns.context.instance
            })
          )
          |> put_panel(ref, %{
            prompt_id: prompt.id,
            entry: entry,
            own: true,
            origin: :layer,
            status: :waiting
          })
          |> assign(:error, nil)

        {:asked, socket}

      result ->
        {:done, result, drop_prompt_asks(socket, prompt.id)}
    end
  end

  defp held_of(socket, prompt_id, repeat) do
    socket.assigns.held
    |> Map.values()
    |> Enum.find(&(&1.prompt_id == prompt_id and &1.repeat == repeat))
  end

  # The confirmed record of a change the layer holds the secret of: made
  # again once, with it.
  defp repeat_held(socket, ref) do
    case Map.get(socket.assigns.held, ref) do
      %{repeat: :resubmit} ->
        push_resubmit(socket, "#{socket.assigns.id}-credential")

      # A question's card may have stepped behind another's confirmation
      # while its own waited: it is found wherever it stands.
      %{prompt_id: prompt_id, repeat: {:question_answer, answer}} ->
        case prompt_of(socket, prompt_id) do
          %{kind: :question} = prompt -> question_answer(socket, prompt, answer)
          _gone -> socket
        end

      # A card put away while its proof waited is drawn again to finish:
      # the proof given elsewhere was the person's moment to choose it.
      %{prompt_id: prompt_id, repeat: repeat} ->
        socket = to_front(socket, prompt_id)

        case socket.assigns.current do
          %{id: ^prompt_id, kind: :pairing} = prompt ->
            pairing_change(socket, prompt, repeat)

          %{id: ^prompt_id, kind: :share} = prompt ->
            {:share_create, args} = repeat
            share_create(socket, prompt, args)

          %{id: ^prompt_id, kind: :request} = prompt ->
            :request = repeat
            request_run(socket, prompt)

          %{id: ^prompt_id, kind: :confirmation} = prompt ->
            {:restore_reenable, operation, id} = repeat
            reenable_again(socket, prompt, operation, id)

          _gone ->
            socket
        end

      nil ->
        socket
    end
  end

  # The card `prompt_id`, wherever it waits, shown in front: brought back
  # if it was put away, and the card shown till now first in line behind
  # it, so it is shown again as this one ends.
  defp to_front(%{assigns: %{current: %{id: id}}} = socket, id), do: socket

  defp to_front(socket, prompt_id) do
    case Enum.split_with(socket.assigns.queue, &match?(%{id: ^prompt_id}, &1)) do
      {[prompt], queue} ->
        behind = if socket.assigns.current, do: [socket.assigns.current], else: []

        socket
        |> assign(current: Map.delete(prompt, :away), queue: behind ++ queue, error: nil)
        |> mark_shown()
        |> load_shown()

      _gone ->
        socket
    end
  end

  # Let go of every secret and panel `prompt_id` holds; `cancel: true`
  # also cancels a request still waiting for its proof.
  defp drop_prompt_asks(socket, prompt_id, opts \\ []) do
    {gone, kept} =
      Enum.split_with(socket.assigns.held, fn {_ref, held} -> held.prompt_id == prompt_id end)

    if Keyword.get(opts, :cancel, false) do
      for {ref, _held} <- gone, waiting?(socket, ref) do
        Ops.call_tool(socket.assigns.context, "confirmation/cancel", %{"ref" => ref})
      end
    end

    panels =
      socket.assigns.panels
      |> Enum.reject(fn {_ref, panel} -> panel.prompt_id == prompt_id end)
      |> Map.new()

    assign(socket, held: Map.new(kept), panels: panels)
  end

  defp waiting?(socket, ref),
    do: match?(%{status: status} when status in [:waiting, :pending], socket.assigns.panels[ref])

  # The card ended by its left button, or by × when nothing waits: a
  # frame's request still waiting ends here, dismissed, as does one
  # approved and waiting for its fresh confirmation, which this cancels;
  # one decided already keeps that decision. A question is not allowed,
  # once.
  defp dismiss(socket, %{id: id} = prompt) do
    _decided = decided?(socket, prompt.subject)
    _settled = settle_request(socket.assigns.context.instance, prompt.subject, :resolved)
    socket = end_record(socket, prompt)
    if reports?(socket, prompt), do: report(id, :dismissed)
    socket = dismiss_question(socket, prompt)

    socket
    |> drop_prompt_asks(id)
    |> forget_reenable(id)
    |> advance()
    |> restore_after_grant(id, :dismissed)
  end

  # Saying no to a record still waiting for its proof cancels it,
  # whichever client of the person's asked for it.
  defp end_record(socket, prompt) do
    case panel_of(socket.assigns.panels, prompt) do
      {_ref, %{origin: :layer}} ->
        drop_prompt_asks(socket, prompt.id, cancel: true)

      {ref, panel} ->
        if panel.status in [:pending, :waiting],
          do: Ops.call_tool(socket.assigns.context, "confirmation/cancel", %{"ref" => ref})

        socket |> clear_forms(panel) |> drop_panel(ref)

      nil ->
        socket
    end
  end

  # Whether a card asks something that still waits, which × puts away
  # rather than ends: a question; any card whose record waits for its
  # proof; a frame's request not yet decided; a grant a frame asked for.
  #
  # A credential entry is the one exception: the value the person typed
  # lives only in the browser's form, which a card put away no longer
  # draws, and its record cannot complete without it. Its × cancels it as
  # its left button does: the value is dropped, the record cancelled and
  # the frame told nothing was saved.
  defp waits?(_panels, %{kind: :question}), do: true
  defp waits?(_panels, %{kind: :credential_entry}), do: false

  defp waits?(panels, prompt) do
    case panel_of(panels, prompt) do
      {_ref, %{status: status}} -> status in [:pending, :waiting]
      nil -> asked_by_frame?(prompt)
    end
  end

  defp asked_by_frame?(%{kind: :request, subject: subject}),
    do: not Map.has_key?(subject, :refused)

  defp asked_by_frame?(%{kind: :grant, subject: %{request: request}}), do: is_binary(request)
  defp asked_by_frame?(_prompt), do: false

  # A card put away keeps its place at the end of the line and all it
  # holds (its record's panel, a secret the layer or the page keeps), so
  # a proof given elsewhere still completes the change (`to_front/2`) and
  # a fact still ends it; otherwise it is drawn again only by
  # `bring_back/1`.
  defp put_away(socket, prompt),
    do:
      socket
      |> assign(:queue, socket.assigns.queue ++ [Map.put(prompt, :away, true)])
      |> advance()

  defp away?(prompt), do: Map.get(prompt, :away, false)

  # The refs of the records the cards put away here ask about, while they
  # still wait: the root carries them (`data-away`) for the hook to keep
  # for the tab, so a ref no longer waiting leaves the tab's set.
  defp away_refs(queue, panels) do
    queue
    |> Enum.filter(&(away?(&1) and waits?(panels, &1)))
    |> Enum.flat_map(&List.wrap(record_ref(panels, &1)))
    |> Enum.join(" ")
  end

  # The record a card asks about: a question's own, or the confirmation a
  # card waits on. A frame's request or grant that waits on no record yet
  # has none, and ends with its page.
  defp record_ref(_panels, %{kind: :question, subject: %{ref: ref}}), do: ref

  defp record_ref(panels, prompt) do
    case panel_of(panels, prompt) do
      {ref, _panel} -> ref
      nil -> nil
    end
  end

  # A page change, reload or reconnect starts a new layer, which draws
  # again what waits; the cards among them this tab had put away are put
  # away again, deciding nothing, and drawn only by the top bar's press.
  defp hold_away(socket, refs) do
    panels = socket.assigns.panels
    held? = &(MapSet.member?(refs, record_ref(panels, &1)) and waits?(panels, &1))

    queue =
      Enum.map(socket.assigns.queue, &if(held?.(&1), do: Map.put(&1, :away, true), else: &1))

    socket = assign(socket, :queue, queue)

    case socket.assigns.current do
      %{} = current -> if held?.(current), do: put_away(socket, current), else: socket
      nil -> socket
    end
  end

  # The cards put away here come back, behind any card shown, while what
  # they ask still waits; one whose record ended meanwhile, which it was
  # told already, goes. A listening layer then reads what waits again
  # (`refresh/1`), drawing what no card here holds.
  defp bring_back(socket) do
    {away, queue} = Enum.split_with(socket.assigns.queue, &away?/1)
    {back, ended} = Enum.split_with(away, &waits?(socket.assigns.panels, &1))

    socket =
      ended
      |> Enum.reduce(socket, &drop_prompt_asks(&2, &1.id))
      |> assign(:queue, queue ++ Enum.map(back, &Map.delete(&1, :away)))

    socket = if is_nil(socket.assigns.current), do: advance(socket), else: socket
    if shows_others?(socket), do: refresh(socket), else: socket
  end

  # A prompt the stream opened for another client's request reports
  # nothing: its parent never asked for it. Nor does the confirmation of a
  # re-enable the checklist asked for, which is the layer's own.
  defp reports?(%{assigns: %{reenabling: reenabling}}, %{id: id})
       when is_map_key(reenabling, id),
       do: false

  defp reports?(socket, %{kind: :confirmation} = prompt) do
    case panel_of(socket.assigns.panels, prompt) do
      {_ref, %{origin: :stream}} -> false
      _own -> true
    end
  end

  defp reports?(_socket, _prompt), do: true

  # ---------------------------------------------------------------------------
  # Proofs
  # ---------------------------------------------------------------------------

  # The record's `confirm` request, and the account pages opened with it
  # in a new tab, which the prompt then says it waits on.
  defp hop(socket, ref) do
    case Ops.call_tool(socket, "confirmation/request", %{"ref" => ref}) do
      {:ok, %{url: url}} when is_binary(url) ->
        socket
        |> assign(:error, nil)
        |> mark_tab(ref)
        |> push_layer("system_layer:hop", %{url: url})

      {:ok, _no_page} ->
        socket

      {:error, reason} ->
        assign(socket, :error, Ops.error_message(reason))
    end
  end

  defp mark_tab(socket, ref) do
    case Map.get(socket.assigns.panels, ref) do
      nil -> socket
      panel -> put_panel(socket, ref, %{panel | tab: true})
    end
  end

  # ---------------------------------------------------------------------------
  # Sharing
  # ---------------------------------------------------------------------------

  # A share made ends the sheet confirmed; a refusal stays on it, said.
  defp share_create(socket, prompt, args) do
    case layer_call(socket, prompt, {:share_create, args}, "share/create", args) do
      {:asked, socket} -> socket
      {:done, result, socket} -> dispatched(socket, prompt, result)
    end
  end

  # ---------------------------------------------------------------------------
  # A frame's request
  # ---------------------------------------------------------------------------

  # Whether a frame's request the prompt carries was decided before this
  # decision: `false` once this one ends it at the registry, so it acts;
  # `true` when something came first. A prompt that carries no request
  # (a grant no frame asked for) decides nothing there.
  defp decided?(socket, %{request: request}),
    do: Cyfr.Requests.decide(socket.assigns.context.instance, request, :resolved) == :decided

  defp decided?(_socket, _subject), do: false

  # A frame's request the person approved ends once its call has: it ran,
  # was refused, or the fresh confirmation it waited for ended.
  # `instance` is the view's CYFR, which never changes over its life.
  defp settle_request(instance, %{request: request}, outcome),
    do: Cyfr.Requests.settle(instance, request, outcome)

  defp settle_request(_instance, _subject, _outcome), do: :decided

  # The call the request names, as the person approved it, which ends the
  # request once it answers. It runs under the person's context carrying
  # the frame's thread and tincture read from the frame's credential row
  # as it asked (`PrismWeb.ShellLive`), so what it starts is the frame's.
  # A refusal is reported and said, and marks the prompt decided: it
  # offers nothing to approve again.
  defp request_run(socket, %{subject: subject} = prompt) do
    ctx = %{
      socket.assigns.context
      | frame_thread: subject.frame_thread,
        frame_ref: subject.frame_ref
    }

    case layer_call(socket, prompt, :request, subject.tool, subject.args, ctx) do
      {:asked, socket} ->
        socket

      {:done, result, socket} ->
        _settled = settle_request(socket.assigns.context.instance, subject, :resolved)
        request_ran(socket, prompt, result)
    end
  end

  defp request_ran(socket, prompt, {:ok, _result}), do: settle(socket, prompt, :confirmed)

  defp request_ran(socket, prompt, {:error, reason}) do
    socket
    |> assign(:current, put_in(prompt.subject[:refused], true))
    |> refuse(prompt, reason, Ops.error_message(reason))
  end

  # The layer's own change that waited for a fresh confirmation lets go of
  # its secret once the confirmation ended unproven (`kind`: cancelled,
  # voided or expired). A frame's request waiting on it ends with it,
  # cancelled: settled at its registry, where the approval left it
  # waiting, and reported once, since the secret is let go here once.
  defp confirmation_ended(socket, ref, kind) do
    {held, kept} = Map.pop(socket.assigns.held, ref)
    socket = assign(socket, :held, kept)

    # A question's card shows its choices again, the question unanswered,
    # and says why: on that card, wherever it stands, and on no other.
    socket =
      case held do
        %{repeat: {:question_answer, _answer}, prompt_id: prompt_id} ->
          socket
          |> drop_panel(ref)
          |> update_prompt(
            prompt_id,
            &Map.put(&1, :said, "#{ended_words(kind)} The question is still unanswered.")
          )

        _other ->
          socket
      end

    with %{repeat: :request, prompt_id: prompt_id, instance: instance} <- held,
         %{subject: subject} <- prompt_of(socket, prompt_id),
         :ok <-
           settle_request(instance, subject, if(kind == :expired, do: :expired, else: :resolved)) do
      report(prompt_id, {:cancelled, kind})
    end

    socket
  end

  defp prompt_of(%{assigns: %{current: current, queue: queue}}, id),
    do: Enum.find([current | queue], &match?(%{id: ^id}, &1))

  # The prompt `id`, open or waiting, changed by `fun`; the others as they are.
  defp update_prompt(socket, id, fun) do
    change = fn
      %{id: ^id} = prompt -> fun.(prompt)
      prompt -> prompt
    end

    assign(socket,
      current: socket.assigns.current && change.(socket.assigns.current),
      queue: Enum.map(socket.assigns.queue, change)
    )
  end

  # ---------------------------------------------------------------------------
  # A reagent's question
  # ---------------------------------------------------------------------------

  # The answer the person chose, as the layer's own change: answered, the
  # card goes; a fresh confirmation it needs is drawn in the card, which
  # repeats the same answer once it is given (`repeat_held/2`); a question
  # no longer waiting takes its card away; any other refusal is said on it.
  defp question_answer(socket, prompt, answer) do
    args = %{"ref" => prompt.subject.ref, "answer" => answer}

    case layer_call(socket, prompt, {:question_answer, answer}, "question/answer", args) do
      {:asked, socket} ->
        socket

      {:done, {:ok, _answered}, socket} ->
        report(prompt.id, :confirmed)
        socket |> answered_here(prompt.id) |> remove_prompt(prompt.id)

      {:done, {:error, reason}, socket} ->
        if no_longer_waiting?(reason),
          do: remove_prompt(socket, prompt.id),
          else: question_refused(socket, prompt.id, reason)
    end
  end

  # A refusal is said on its own card, kept by the card's id wherever it
  # stands, shown or waiting behind another's confirmation, as an ended
  # confirmation's words are (`confirmation_ended/3`). An answer that
  # lasts refused because no installed version asks for the permission in
  # these words would be refused again: from then on the card offers only
  # the answers given once.
  defp question_refused(socket, id, reason) do
    once_only? = match?(%Prima.Refusal{reason: :removed}, reason)

    update_prompt(socket, id, fn prompt ->
      said = if once_only?, do: Question.once_only_words(), else: Ops.error_message(reason)
      prompt = Map.put(prompt, :said, said)

      if once_only?,
        do: Map.put(prompt, :choice, Map.put(Question.choice(prompt), :once_only, true)),
        else: prompt
    end)
  end

  defp ended_words(:cancelled), do: "The confirmation was cancelled."
  defp ended_words(:voided), do: "The confirmation was withdrawn."
  defp ended_words(:expired), do: "The confirmation expired."

  defp no_longer_waiting?(%Prima.Refusal{reason: :not_pending}), do: true
  defp no_longer_waiting?({:not_found, "question", _ref}), do: true
  defp no_longer_waiting?(_reason), do: false

  # The card's "Don't allow" is that answer, once, whatever its
  # store answers: the card goes either way, and comes back with the next
  # read of what waits if the answer did not land. Its page was told
  # `:dismissed`, so an answer that landed is not told again.
  defp dismiss_question(socket, %{kind: :question, subject: %{ref: ref}} = prompt) do
    case Ops.call_tool(socket, "question/answer", %{
           "ref" => ref,
           "answer" => Question.dismissal()
         }) do
      {:ok, _answered} -> answered_here(socket, prompt.id)
      _unanswered -> socket
    end
  end

  defp dismiss_question(socket, _prompt), do: socket

  # ---------------------------------------------------------------------------
  # Pairing
  # ---------------------------------------------------------------------------

  defp clients(socket) do
    case Ops.call_tool(socket.assigns.context, "pairing/list", %{}) do
      {:ok, %{clients: clients}} -> {:ok, clients}
      {:error, reason} -> {:error, Ops.error_message(reason)}
    end
  end

  defp waiting_passkeys(socket) do
    case Ops.call_tool(socket.assigns.context, "pairing/waiting", %{}) do
      {:ok, %{waiting: waiting}} -> {:ok, waiting}
      {:error, reason} -> {:error, Ops.error_message(reason)}
    end
  end

  # A device removed from this CYFR or allowed again, each confirmed
  # afresh, then the list read again.
  defp pairing_change(socket, prompt, {change, client_id} = repeat)
       when change in [:pairing_remove, :pairing_allow_again] do
    tool = if change == :pairing_remove, do: "pairing/remove", else: "pairing/allow_again"

    case layer_call(socket, prompt, repeat, tool, %{"client_id" => client_id}) do
      {:asked, socket} ->
        socket

      {:done, {:ok, _changed}, socket} ->
        socket
        |> assign(:pairing, %{pairing_of(socket, prompt) | clients: clients(socket)})
        |> assign(:error, nil)

      {:done, {:error, reason}, socket} ->
        refuse(socket, prompt, reason, Ops.error_message(reason))
    end
  end

  # An installation's request, approved afresh; then the list read again.
  defp pairing_change(socket, prompt, {:pairing_approve, request} = repeat) do
    case layer_call(socket, prompt, repeat, "pairing/approve", %{"request" => request}) do
      {:asked, socket} ->
        socket

      {:done, {:ok, _approved}, socket} ->
        socket
        |> assign(
          :pairing,
          Map.merge(pairing_of(socket, prompt), %{clients: clients(socket), install: nil})
        )
        |> assign(:error, nil)

      {:done, {:error, reason}, socket} ->
        refuse(socket, prompt, reason, Ops.error_message(reason))
    end
  end

  defp pairing_install(socket, prompt, entry) do
    case Sanctum.Link.request_key(entry) do
      {:ok, _peer} ->
        pairing_change(socket, prompt, {:pairing_approve, String.trim(entry)})

      :error ->
        case Ops.call_tool(socket.assigns.context, "pairing/resolve", %{"code" => entry}) do
          {:ok, %{request: request, check: check}} ->
            socket
            |> assign(
              :pairing,
              Map.put(pairing_of(socket, prompt), :install, %{request: request, check: check})
            )
            |> assign(:error, nil)

          {:error, reason} ->
            socket
            |> assign(:pairing, Map.put(pairing_of(socket, prompt), :install, nil))
            |> refuse(prompt, reason, Ops.error_message(reason))
        end
    end
  end

  defp pairing_of(socket, prompt) do
    case socket.assigns.pairing do
      %{prompt_id: id} = pairing when id == prompt.id ->
        pairing

      _other ->
        %{prompt_id: prompt.id, clients: {:ok, []}, waiting: {:ok, []}}
    end
  end

  # ---------------------------------------------------------------------------
  # The restore checklist
  # ---------------------------------------------------------------------------

  # Read once per page by a layer that listens, for a person who can
  # confirm, and again after each re-enable. A layer that does not listen
  # hears no record's confirmation, so it could not repeat a re-enable,
  # and the page's own layer draws the checklist once. A read the store
  # does not answer leaves the checklist unread, for the next update.
  defp read_checklist(%{assigns: %{listen: listen}} = socket) when listen != true, do: socket

  defp read_checklist(
         %{assigns: %{restore_checklist: :unread, context: %Context{} = context}} = socket
       ) do
    if can_prove?(context), do: load_checklist(socket), else: socket
  end

  defp read_checklist(socket), do: socket

  defp load_checklist(%{assigns: %{context: %Context{} = context}} = socket) do
    case Sanctum.Pairing.restore_checklist(context) do
      {:ok, nil} ->
        assign(socket, restore_checklist: nil, restore_places: %{})

      {:ok, %{} = checklist} ->
        assign(socket,
          restore_checklist: checklist,
          restore_places: restore_places(checklist, context)
        )

      {:error, _unread} ->
        socket
    end
  end

  defp load_checklist(socket), do: socket

  # Each athanor the checklist's items sit in, and the page's own, by its
  # route and the name the person knows it by: where an item is
  # re-enabled, consented to again or rotated.
  defp restore_places(checklist, %Context{} = context) do
    ids = Enum.uniq([context.athanor_id | RestoreChecklist.athanor_ids(checklist)])

    for id <- ids,
        is_binary(id),
        {:ok, athanor} <- [Sanctum.Tenancy.Athanors.get(context.instance, id)],
        into: %{} do
      {id,
       %{route: Sanctum.Tenancy.Athanors.route_slug(athanor), name: place_name(athanor, context)}}
    end
  end

  defp place_name(athanor, context) do
    if PrismWeb.Athanors.own?(athanor, context),
      do: "your own athanor",
      else: PrismWeb.Athanors.label(athanor, context)
  end

  # A re-enable asked for from the checklist, dispatched as the layer's
  # own sensitive change. Its fresh confirmation opens the record's
  # prompt, marked as this client's: the layer holds the secret and makes
  # the change again once the record is confirmed (`reenable_again/4`).
  defp restore_reenable(socket, operation, id) do
    case RestoreChecklist.request(
           socket.assigns.restore_checklist,
           operation,
           id,
           context_athanor(socket)
         ) do
      {:ok, tool, args} ->
        socket = assign(socket, restore_notice: nil, restore_error: nil)

        case Ops.call_tool(socket, tool, args) do
          {:error, {:confirmation_required, %{id: secret} = signal}} when is_binary(secret) ->
            ask_reenable(socket, signal, {:restore_reenable, operation, id})

          {:ok, _reenabled} ->
            reenabled(socket, operation)

          {:error, reason} ->
            assign(socket, :restore_error, Ops.error_message(reason))
        end

      :error ->
        socket
    end
  end

  # The record's own prompt, with the home's preview when it reads, shown
  # as this client's request; the layer keeps the secret, never drawn.
  defp ask_reenable(socket, %{id: secret} = signal, repeat) do
    ref = Prima.Confirmation.ref(secret)

    entry =
      case pending_entry(socket, ref) do
        {:ok, entry} ->
          entry

        _unread ->
          %{
            ref: ref,
            operation: Map.get(signal, :operation),
            expires_at: Map.get(signal, :expires_at)
          }
      end

    case Prompt.confirmation(entry, true) do
      {:ok, prompt} ->
        held = %{id: secret, ref: ref, prompt_id: prompt.id, repeat: repeat}

        socket
        |> assign(
          held: Map.put(socket.assigns.held, ref, held),
          reenabling: Map.put(socket.assigns.reenabling, prompt.id, repeat)
        )
        |> put_panel(ref, %{
          prompt_id: prompt.id,
          entry: entry,
          own: true,
          origin: :layer,
          status: :waiting
        })
        |> arrive(prompt)

      {:error, :invalid_prompt} ->
        Ops.call_tool(socket, "confirmation/cancel", %{"ref" => ref})

        assign(
          socket,
          :restore_error,
          "The confirmation it needs could not be shown here, so it was withdrawn. " <>
            "Nothing was changed."
        )
    end
  end

  # The confirmed record's change, made again once with its secret. A
  # re-enable done closes its prompt and reads the checklist again; one
  # refused shows the refusal in the prompt, which the person closes.
  defp reenable_again(socket, prompt, operation, id) do
    case RestoreChecklist.request(
           socket.assigns.restore_checklist,
           operation,
           id,
           context_athanor(socket)
         ) do
      {:ok, tool, args} ->
        case layer_call(socket, prompt, {:restore_reenable, operation, id}, tool, args) do
          {:asked, socket} ->
            socket

          {:done, {:ok, _reenabled}, socket} ->
            socket |> forget_reenable(prompt.id) |> advance() |> reenabled(operation)

          {:done, {:error, reason}, socket} ->
            assign(socket, :error, Ops.error_message(reason))
        end

      :error ->
        for {ref, %{prompt_id: prompt_id}} <- socket.assigns.held, prompt_id == prompt.id do
          Ops.call_tool(socket, "confirmation/cancel", %{"ref" => ref})
        end

        socket
        |> drop_prompt_asks(prompt.id)
        |> assign(
          :error,
          "This page no longer lists it, so its approval was withdrawn. Nothing was changed."
        )
    end
  end

  defp reenabled(socket, operation),
    do:
      socket |> load_checklist() |> assign(:restore_notice, RestoreChecklist.reenabled(operation))

  defp forget_reenable(socket, prompt_id),
    do: assign(socket, :reenabling, Map.delete(socket.assigns.reenabling, prompt_id))

  # ---------------------------------------------------------------------------
  # Who can confirm
  # ---------------------------------------------------------------------------

  # A display rule: it hides a control and never decides. A prompt that
  # confirms no action offers its control to every client; one that does,
  # to a client with a person behind it who can give a proof.
  defp may_confirm?(_context, %{action: nil}), do: true

  defp may_confirm?(%Sanctum.Context{} = context, _prompt),
    do: Sanctum.Pairing.can_confirm?(context)

  defp may_confirm?(_context, _prompt), do: false

  defp can_prove?(%Sanctum.Context{} = context), do: Sanctum.Pairing.can_confirm?(context)
  defp can_prove?(_context), do: false

  # What a covered layer still draws over the page. An app keeps running
  # under a page and its bridge forwards a verb without the person's input,
  # so no prompt a frame can raise stands modal over the page's own asks.
  # The pairing prompt carries nothing of a frame's and only the person's
  # press on the desktop's own Devices control raises it, which no frame
  # draws or reaches.
  defp over_page?(%{kind: :pairing}), do: true
  defp over_page?(_prompt), do: false

  # The prompt drawn: the open one, or none while the layer is covered and
  # the open one is not drawn over a page (`render/1`).
  defp shown(%{covered: true, current: current}) do
    if over_page?(current), do: current
  end

  defp shown(%{current: current}), do: current

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    # The prompt drawn, `shown`: the open one, or none while the layer is
    # covered and the open one is not drawn over a page, when it keeps its
    # place and state and is drawn again as it stands. Derived on every
    # render from `covered` and `current` together, so the browser sees the
    # dialog open again once the layer is uncovered, though `current`
    # itself never moved.
    shown = shown(assigns)

    # A prompt drawn over a page that waits behind one hidden there (the
    # devices', behind a frame's) is not put in front of it, which may hold
    # an approved change waiting for its proof; the person is told instead
    # where the hidden one is.
    held_back = assigns.covered and is_nil(shown) and Enum.any?(assigns.queue, &over_page?/1)
    may = shown && may_confirm?(assigns[:context], shown)
    offered = question_offered(assigns)

    panel =
      case panel_of(assigns.panels, shown) do
        {ref, panel} -> Map.put(panel, :ref, ref)
        nil -> nil
      end

    # A record is proven here only by a client with a person behind it;
    # one with none waits for another client of the person.
    proves = panel != nil and can_prove?(assigns[:context])
    shell = PrismWeb.DeviceUnlockController.shell?(assigns[:context])
    no = shown && no(shown, panel)
    act = shown && act(shown, panel, may, proves, shell)

    assigns =
      assign(assigns,
        shown: shown,
        held_back: held_back,
        may: may,
        offered: offered,
        panel: panel,
        shell: shell,
        no: no,
        act: act,
        # What the card offers to press, named: its buttons hold again
        # whenever it changes (`assets/js/system_layer/state.js`).
        acts: shown && acts(no, act, offered),
        away_label: shown && away_label(shown, assigns.panels),
        next: Enum.reject(assigns.queue, &away?/1),
        away: away_refs(assigns.queue, assigns.panels),
        focus: context_athanor(%{assigns: assigns})
      )

    ~H"""
    <div
      id={@id}
      phx-hook="SystemLayer"
      class="contents"
      data-open={to_string(not is_nil(@shown))}
      data-prompt-id={@shown && @shown.id}
      data-acts={@acts}
      data-away={@away}
    >
      <dialog
        id={"#{@id}-dialog"}
        phx-mounted={JS.ignore_attributes(["open"])}
        role="dialog"
        aria-modal="true"
        aria-labelledby={"#{@id}-title"}
        aria-describedby={@shown && @shown.kind != :question && "#{@id}-description"}
        class="m-auto w-full max-w-2xl rounded-lg border border-gray-700 bg-gray-900 p-6 text-gray-100 shadow-xl backdrop:bg-black/70"
      >
        <div :if={@shown} class="space-y-4" data-kind={@shown.kind}>
          <div class="flex items-start justify-between gap-3">
            <h2
              id={"#{@id}-title"}
              tabindex={if @shown.kind in [:question, :grant], do: "-1"}
              data-focus-first={@shown.kind in [:question, :grant]}
              class={
                if @shown.kind == :question,
                  # A sentence of up to some four hundred characters, which a
                  # phone holds above the choices; a name is one word as long
                  # as the line at most.
                  do: "min-w-0 text-base font-normal [overflow-wrap:anywhere] focus:outline-none",
                  else: "min-w-0 text-lg font-semibold focus:outline-none"
              }
            >
              <%= if @shown.kind == :question do %>
                <Question.headline subject={@shown.subject} />
              <% else %>
                {title(@shown)}
              <% end %>
            </h2>
            <%!-- Every card's ×, for a finger as for Escape: what still
              waits is put away and decides nothing; anything else ends as
              its left button ends it. --%>
            <button
              type="button"
              phx-click="put_away"
              phx-target={@myself}
              phx-value-id={@shown.id}
              aria-label={@away_label}
              title={@away_label}
              data-test="prompt-close"
              class="-m-2 flex h-11 w-11 shrink-0 items-center justify-center rounded-md text-gray-300 hover:bg-gray-800 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-300"
            >
              <span aria-hidden="true" class="text-2xl leading-none">×</span>
            </button>
          </div>
          <%!-- A question's card says what it asks in its heading alone. --%>
          <p :if={@shown.kind != :question} id={"#{@id}-description"} class="text-sm text-gray-300">
            {sentence(@shown)}
          </p>

          <.standing prompt={@shown} may={@may} />

          <.body
            prompt={@shown}
            may={@may}
            myself={@myself}
            id={@id}
            pairing={@pairing}
            shell={@shell}
            context={assigns[:context]}
            athanor_route={@athanor_route}
            athanor_name={@athanor_name}
          />

          <.record :if={@panel} panel={@panel} kind={@shown.kind} id={@id} />

          <p :if={@error} role="alert" class="rounded border border-red-500 p-2 text-sm">
            <span class="font-semibold">Not done:</span> {@error}
          </p>

          <p
            :if={@shown[:said]}
            role="alert"
            class="rounded border border-red-500 p-2 text-sm"
            data-test="question-said"
          >
            {@shown[:said]}
          </p>

          <Question.choices
            :if={@offered != []}
            id={@id}
            prompt={@shown}
            offered={@offered}
            myself={@myself}
            button_class={&button_class/1}
          />

          <.footer
            prompt={@shown}
            no={@no}
            act={@act}
            panel={@panel}
            myself={@myself}
            id={@id}
          />

          <p :if={@next != []} class="text-xs text-gray-400">
            {waiting(@next)}
          </p>
        </div>
      </dialog>

      <%!-- Above the Devices chip, at the chips' level, so it stands over
           the page that covers the desktop. --%>
      <p
        :if={@held_back}
        id={"#{@id}-held-back"}
        data-test="held-back"
        role="status"
        class="pointer-events-none absolute bottom-10 left-2 z-[67] max-w-xs rounded-md bg-black/70 px-2 py-1 text-xs text-white/90"
      >
        Something on your canvas is waiting for your answer. Go back to the canvas to see it.
      </p>

      <.notice :if={@notice} id={@id} notice={@notice} error={@notice_error} myself={@myself} />

      <RestoreChecklist.checklist
        :if={is_map(@restore_checklist)}
        id={"#{@id}-restore"}
        checklist={@restore_checklist}
        places={@restore_places}
        athanor_id={@focus}
        notice={@restore_notice}
        error={@restore_error}
        myself={@myself}
        button_class={button_class(false)}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :notice, :map, required: true
  attr :error, :string, default: nil
  attr :myself, :any, required: true

  # The fallback's one line, in the shelf's strip at the shell's chips'
  # level (z-index 67): it starts after the Devices chip on the shelf's left
  # end and stops short of the right end's room (`--canvas-shelf-end`), and
  # it never reaches above the shelf into the apps' area, so a full app keeps
  # all of it. The shelf's stylesheet (`canvas_chrome.css`) centres it in the
  # strip as it does the chips, sets its width, and widens the chips' room
  # to hold it while it stands. One line: the sentence, or a refusal in its
  # place, gives way first, then the offers, each keeping its whole label
  # as its title.
  defp notice(assigns) do
    assigns =
      assign(assigns,
        offers: Fallback.offers(assigns.notice.fallback),
        sentence:
          fallback_sentence(assigns.notice.fallback.reason) <>
            " " <> standard_sentence(assigns.notice.standard)
      )

    ~H"""
    <div
      id={"#{@id}-notice"}
      role="status"
      data-test="fallback-notice"
      data-notice-id={@notice.id}
      class="pointer-events-none absolute bottom-2 left-[4.75rem] z-[67] flex h-[26px] items-center whitespace-nowrap"
    >
      <div class="pointer-events-auto flex h-full min-w-0 max-w-full items-center gap-x-1.5 overflow-hidden rounded-md bg-black/70 px-2 text-xs text-white/90">
        <span :if={is_nil(@error)} title={@sentence} class="min-w-0 shrink-[100] truncate">
          {@sentence}
        </span>
        <span
          :if={@error}
          role="alert"
          title={@error}
          class="min-w-0 shrink-[100] truncate text-red-300"
        >
          {@error}
        </span>
        <%= for {offered, index} <- Enum.with_index(@offers) do %>
          <span :if={index > 0} aria-hidden="true" class="shrink-0">·</span>
          <button
            type="button"
            phx-click="notice_choose"
            phx-target={@myself}
            phx-value-id={@notice.id}
            phx-value-offer={offered.offer}
            data-offer={offered.offer}
            title={offer_label(offered)}
            class="min-w-0 truncate font-medium text-blue-300 underline underline-offset-2 hover:text-blue-200 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-300"
          >
            {offer_label(offered)}
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  defp fallback_sentence(:not_ready), do: "Your canvas did not start."
  defp fallback_sentence(:not_validated), do: "Your canvas's new version could not be used."
  defp fallback_sentence(:gone), do: "Your canvas stopped."

  defp standard_sentence(:showing), do: "Showing the standard one."

  defp standard_sentence(:ungranted),
    do: "The standard one asks for what you have not granted it yet."

  defp standard_sentence(:none), do: "The standard one cannot be opened."

  attr :prompt, :map, required: true
  attr :may, :boolean, required: true

  # Said only where the control is hidden: a client with no person behind
  # it cannot give a proof, and the person confirms from a signed-in browser.
  defp standing(%{prompt: %{action: nil}} = assigns), do: ~H""
  defp standing(%{may: true} = assigns), do: ~H""

  defp standing(assigns) do
    ~H"""
    <p class="text-sm" data-standing="none">
      This client has no person behind it, so it cannot confirm this. Confirm it from a
      signed-in browser.
    </p>
    """
  end

  attr :prompt, :map, required: true
  attr :may, :boolean, required: true
  attr :myself, :any, required: true
  attr :id, :string, required: true
  attr :pairing, :map, default: nil
  attr :shell, :boolean, default: false
  attr :context, :any, default: nil
  attr :athanor_route, :any, default: nil
  attr :athanor_name, :any, default: nil

  # The consent walk: the sheet starts from the plan and preview the
  # prompt arrived with and hands each walk it makes back to this layer.
  defp body(%{prompt: %{kind: :grant}} = assigns) do
    ~H"""
    <p :if={@prompt.subject[:asker]} class="text-sm" data-test="request-asker">
      Asked by {@prompt.subject.asker.name} ({@prompt.subject.asker.ref}).
    </p>
    <div class="max-h-[60vh] overflow-y-auto" data-test="grant-sheet">
      <.live_component
        module={PrismWeb.ConsentSheetComponent}
        id={sheet_id(@id, @prompt.id)}
        ref={@prompt.subject.ref}
        walk={@prompt.subject}
        context={@context}
        athanor_route={@athanor_route}
        athanor_name={grant_place(@athanor_name, @context)}
        layer={@id}
        prompt_id={@prompt.id}
      />
    </div>
    """
  end

  # The form is the browser's: kept as typed across every update, so the
  # value can be submitted again once its record is confirmed, and gone
  # with the prompt.
  defp body(%{prompt: %{kind: :credential_entry}} = assigns) do
    ~H"""
    <div id={"#{@id}-credential-#{@prompt.id}"} phx-update="ignore">
      <form
        id={"#{@id}-credential"}
        phx-submit="enter_credential"
        phx-target={@myself}
        class="space-y-2"
      >
        <input type="hidden" name="prompt_id" value={@prompt.id} />
        <div :if={@prompt.subject[:return]} class="space-y-1">
          <label for={"#{@id}-entry-name"} class="block text-sm font-medium">
            Save it as
          </label>
          <input
            id={"#{@id}-entry-name"}
            name="name"
            type="text"
            value={@prompt.subject.name}
            autocomplete="off"
            required
            data-test="credential-name"
            class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 text-sm focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-400"
          />
        </div>
        <label for={"#{@id}-secret"} class="block text-sm font-medium">
          {@prompt.subject.field} for {if @prompt.subject[:return],
            do: "your #{@prompt.subject.provider} account",
            else: @prompt.subject.name}
        </label>
        <input
          id={"#{@id}-secret"}
          name="secret"
          type="password"
          autocomplete="off"
          required
          data-test="credential-secret"
          class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 font-mono text-sm focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-400"
        />
        <fieldset class="space-y-2" data-test="credential-destination">
          <legend class="text-sm font-medium">Where it may be sent</legend>
          <label for={"#{@id}-destination-hosts"} class="block text-xs text-gray-400">
            Hosts (for example api.example.com, or *.example.com)
          </label>
          <input
            id={"#{@id}-destination-hosts"}
            name="destination_hosts"
            type="text"
            value={prefilled(@prompt.subject[:hosts])}
            autocomplete="off"
            required
            data-test="credential-destination-hosts"
            class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 font-mono text-sm focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-400"
          />
          <div class="grid grid-cols-2 gap-2">
            <div>
              <label for={"#{@id}-destination-scheme"} class="block text-xs text-gray-400">
                Scheme
              </label>
              <select
                id={"#{@id}-destination-scheme"}
                name="destination_scheme"
                class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 text-sm"
              >
                <option value="https">https</option>
                <option value="http">http</option>
              </select>
            </div>
            <div>
              <label for={"#{@id}-destination-port"} class="block text-xs text-gray-400">
                Port (optional)
              </label>
              <input
                id={"#{@id}-destination-port"}
                name="destination_port"
                type="text"
                inputmode="numeric"
                autocomplete="off"
                class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 font-mono text-sm"
              />
            </div>
          </div>
          <label for={"#{@id}-destination-methods"} class="block text-xs text-gray-400">
            Methods (optional, for example GET POST)
          </label>
          <input
            id={"#{@id}-destination-methods"}
            name="destination_methods"
            type="text"
            autocomplete="off"
            class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 font-mono text-sm"
          />
          <label for={"#{@id}-destination-paths"} class="block text-xs text-gray-400">
            Path prefixes (optional, for example /v1/)
          </label>
          <input
            id={"#{@id}-destination-paths"}
            name="destination_paths"
            type="text"
            value={prefilled(@prompt.subject[:paths])}
            autocomplete="off"
            class="w-full rounded-md border border-gray-600 bg-transparent px-2 py-1 font-mono text-sm"
          />
        </fieldset>
        <label class="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            name="disclose"
            value="true"
            checked={@prompt.subject[:disclose_needed] == true}
            data-test="credential-disclose"
            class="mt-1"
          />
          <span>
            Let what you grant it to read the value itself. Left off, the value is never handed
            over: CYFR attaches it to requests bound for the entry's destination, and a request
            for the value itself is refused.
            <span :if={@prompt.subject[:disclose_needed] == true}>
              What asks for this account reads the value itself, so this is on.
            </span>
          </span>
        </label>
      </form>
    </div>
    """
  end

  defp body(%{prompt: %{kind: :share}} = assigns) do
    ~H"""
    <Share.sheet
      id={@id}
      prompt={@prompt}
      administrator={match?(%Context{platform_admin: true}, @context)}
      myself={@myself}
      choice={Share.drawn(@prompt)}
    />
    """
  end

  defp body(%{prompt: %{kind: :pairing}} = assigns) do
    ~H"""
    <Pairing.devices
      prompt_id={@prompt.id}
      pairing={@pairing}
      shell={@shell}
      administrator={match?(%Context{platform_admin: true}, @context)}
      myself={@myself}
      button_class={button_class(false)}
    />
    """
  end

  # A frame's request: CYFR's preview of the call that runs, and under
  # Details the frame that asked by its listing's name and reference.
  defp body(%{prompt: %{kind: :request}} = assigns) do
    ~H"""
    <section data-test="request" data-operation={@prompt.subject.operation}>
      <.facts
        preview={@prompt.subject.preview}
        words={words_of(@prompt)}
        id={"#{@id}-#{@prompt.id}"}
        test="request-preview"
        asker={@prompt.subject.asker}
      />
    </section>
    """
  end

  # A reagent's question: CYFR's frame around the reagent's words.
  defp body(%{prompt: %{kind: :question}} = assigns) do
    ~H"""
    <Question.card prompt={@prompt} />
    """
  end

  defp body(assigns), do: ~H""

  attr :preview, :map, required: true
  attr :words, :map, default: nil
  attr :consequence, :string, default: nil
  attr :asker, :map, default: nil
  attr :id, :string, required: true
  attr :test, :string, required: true

  # A change as CYFR stored or built it: the facts its approval binds
  # open (what it concerns, where, and a program's consequence), and under
  # Details each detail by the label its operation's words give it, the
  # operation's name only when it declares no words, and the frame that
  # asked. Details is closed as each card opens and left as the person
  # sets it.
  defp facts(assigns) do
    assigns =
      assign(assigns,
        details:
          for {name, value} <- Enum.sort(assigns.preview["details"] || %{}) do
            {label(assigns.words, name), value}
          end
      )

    ~H"""
    <div class="space-y-2" data-test={@test}>
      <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
        <dt :if={@preview["resource"]} class="text-gray-400">Concerning</dt>
        <dd :if={@preview["resource"]} class="[overflow-wrap:anywhere]">{@preview["resource"]}</dd>
        <dt class="text-gray-400">In</dt>
        <dd class="[overflow-wrap:anywhere]">{@preview["athanor"]} at {@preview["home"]}</dd>
      </dl>
      <p :if={@consequence} class="text-sm" data-test="confirmation-consequence">
        {@consequence}
      </p>
      <details
        :if={@details != [] or is_nil(@words) or @asker}
        id={"#{@id}-details"}
        phx-mounted={JS.ignore_attributes(["open"])}
        data-test="prompt-details"
      >
        <summary class="cursor-pointer rounded py-1 text-sm text-gray-300 hover:text-white focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-300">
          Details
        </summary>
        <dl class="mt-1 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
          <dt :if={is_nil(@words)} class="text-gray-400">Change</dt>
          <dd :if={is_nil(@words)} class="font-mono">{@preview["operation"]}</dd>
          <%= for {label, value} <- @details do %>
            <dt class="text-gray-400">{label}</dt>
            <dd class="[overflow-wrap:anywhere]">{detail(value)}</dd>
          <% end %>
          <dt :if={@asker} class="text-gray-400">Asked by</dt>
          <dd :if={@asker} class="[overflow-wrap:anywhere]" data-test="request-asker">
            {@asker.name} ({@asker.ref})
          </dd>
        </dl>
      </details>
    </div>
    """
  end

  defp label(%{labels: %{} = labels}, name), do: Map.get(labels, name, name)
  defp label(_words, name), do: name

  attr :panel, :map, required: true
  attr :kind, :atom, required: true
  attr :id, :string, required: true

  # The record a card asks about, or a change it made waits on: its facts
  # (a frame's request draws its own call's above) and its status line.
  defp record(assigns) do
    entry = assigns.panel.entry

    assigns =
      assign(assigns,
        preview: entry && entry[:preview],
        words: words_of(%{subject: entry || %{}}),
        consequence: consequence(entry)
      )

    ~H"""
    <section
      class="space-y-3"
      data-test="confirmation"
      data-ref={@panel.ref}
      data-own={to_string(@panel.own)}
    >
      <.facts
        :if={@preview && @kind != :request}
        preview={@preview}
        words={@words}
        consequence={@consequence}
        id={"#{@id}-#{@panel.ref}"}
        test="confirmation-preview"
      />

      <p
        :if={is_nil(@preview) and @kind != :confirmation}
        class="text-sm"
        data-test="confirmation-preview"
      >
        {if @words, do: @words.title, else: @panel.entry && @panel.entry[:operation]}
      </p>

      <p
        class="text-sm text-gray-300"
        role="status"
        data-test="confirmation-status"
        data-status={status_name(@panel.status)}
      >
        {status(@panel)}
      </p>
    </section>
    """
  end

  attr :prompt, :map, required: true
  attr :no, :map, required: true
  attr :act, :any, required: true
  attr :panel, :map, default: nil
  attr :myself, :any, required: true
  attr :id, :string, required: true

  # The card's one footer: on the left its no, on the right its one act.
  defp footer(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-2 border-t border-gray-700 pt-4">
      <button
        type="button"
        phx-click={@no.event}
        phx-target={@myself}
        phx-value-id={@prompt.id}
        data-test={@no.test}
        class={button_class(false)}
      >
        {@no.label}
      </button>
      <a
        :if={@act == :device}
        href={PrismWeb.DeviceUnlockController.confirm_url(@panel.ref)}
        target="_blank"
        rel="noopener noreferrer"
        data-test="confirm-device"
        class={button_class(true)}
      >
        Confirm on this device
      </a>
      <button
        :if={@act == :passkey}
        type="button"
        phx-click="prove_passkey"
        phx-target={@myself}
        phx-value-ref={@panel.ref}
        data-test="confirm-passkey"
        class={button_class(true)}
      >
        Confirm with a passkey
      </button>
      <button
        :if={@act == :approve}
        type="button"
        phx-click="request_approve"
        phx-target={@myself}
        phx-value-id={@prompt.id}
        data-test="request-approve"
        class={button_class(true)}
      >
        Approve
      </button>
      <button
        :if={match?({:grant, _ready}, @act)}
        type="button"
        phx-click="confirm"
        phx-target={@myself}
        phx-value-id={@prompt.id}
        disabled={@act == {:grant, false}}
        data-test="prompt-confirm"
        class={[button_class(true), "disabled:opacity-50"]}
      >
        Grant
      </button>
      <button
        :if={@act == :ask}
        type="button"
        phx-click="confirm"
        phx-target={@myself}
        phx-value-id={@prompt.id}
        data-test="ask-act"
        class={button_class(:danger)}
      >
        {@prompt.subject.label}
      </button>
      <button
        :if={match?({:save, _may}, @act)}
        type="submit"
        form={"#{@id}-credential"}
        data-test="credential-submit"
        class={button_class(true)}
      >
        {if @act == {:save, true}, do: "Save to vault", else: "Request confirmation"}
      </button>
      <button
        :if={match?({:share, _may}, @act)}
        type="submit"
        form={"#{@id}-share"}
        data-test="share-submit"
        class={button_class(true)}
      >
        {if @act == {:share, true}, do: "Share", else: "Request confirmation"}
      </button>
    </div>
    """
  end

  # The card's no, on its footer's left: a question is not allowed, once,
  # unless an answer's confirmation waits in it, which alone is cancelled;
  # a record waiting for its proof is cancelled; a frame's request not
  # yet decided is refused; a grant, a credential and a share are not
  # made. Once nothing is left to say no to, it closes the card.
  defp no(%{kind: :question}, %{status: status}) when status in [:pending, :waiting],
    do: no_button("cancel_answer", "Cancel")

  defp no(%{kind: :question}, _panel), do: no_button("dismiss", "Don't allow")

  defp no(_prompt, %{status: status}) when status in [:pending, :waiting],
    do: no_button("dismiss", "Cancel")

  defp no(%{kind: :request, subject: subject}, nil) when not is_map_key(subject, :refused),
    do: no_button("request_refuse", "Refuse")

  defp no(%{kind: kind}, _panel) when kind in [:grant, :credential_entry, :share, :ask],
    do: no_button("dismiss", "Cancel")

  defp no(_prompt, _panel), do: no_button("dismiss", "Close")

  defp no_button("request_refuse" = event, label),
    do: %{event: event, label: label, test: "request-refuse"}

  defp no_button(event, label), do: %{event: event, label: label, test: "prompt-dismiss"}

  # The card's one act, on its footer's right: while a record waits for a
  # proof this client can give, that proof (on a box's own screen, its
  # device; elsewhere, a passkey where the record's methods offer one);
  # while it waits for another client, none; otherwise what the card's
  # kind does.
  defp act(_prompt, %{status: status, entry: %{} = entry}, _may, true, shell)
       when status in [:pending, :waiting] do
    cond do
      shell -> :device
      "passkey" in (entry[:methods] || []) -> :passkey
      true -> nil
    end
  end

  defp act(_prompt, %{status: status}, _may, _proves, _shell) when status in [:pending, :waiting],
    do: nil

  defp act(%{kind: :request, subject: subject}, nil, true, _proves, _shell),
    do: if(Map.has_key?(subject, :refused), do: nil, else: :approve)

  defp act(%{kind: :grant, subject: subject}, _panel, true, _proves, _shell),
    do: {:grant, not is_nil(subject.preview)}

  defp act(%{kind: :credential_entry}, _panel, may, _proves, _shell), do: {:save, may}
  defp act(%{kind: :share}, _panel, may, _proves, _shell), do: {:share, may}
  defp act(%{kind: :ask}, _panel, _may, _proves, _shell), do: :ask
  defp act(_prompt, _panel, _may, _proves, _shell), do: nil

  # What the card offers to press, as one name: its no, its act and the
  # question's choices.
  defp acts(no, act, offered) do
    act =
      case act do
        {kind, true} -> Atom.to_string(kind)
        {kind, _false} -> "#{kind}-not-ready"
        kind -> to_string(kind)
      end

    Enum.join([no.label, act, Enum.join(offered, ",")], "|")
  end

  # What × does, as its name says it: a credential entry whose record
  # waits is cancelled by it (`waits?/2`).
  defp away_label(%{kind: :credential_entry} = prompt, panels) do
    case panel_of(panels, prompt) do
      {_ref, %{status: status}} when status in [:pending, :waiting] -> "Cancel"
      _none -> "Close"
    end
  end

  defp away_label(prompt, panels),
    do: if(waits?(panels, prompt), do: "Put away, and decide later", else: "Close")

  # A list a credential form is prefilled with, as its field spells one;
  # nothing when there is none, so the field starts empty.
  defp prefilled([_ | _] = words), do: Enum.join(words, " ")
  defp prefilled(_none), do: nil

  # A button of the card: its act (`true`), an act that cannot be undone
  # (`:danger`, a page's yes), or any other.
  defp button_class(kind) do
    [
      "rounded-md px-3 py-2 text-sm font-semibold focus:outline-none focus-visible:ring-2",
      "focus-visible:ring-blue-300 focus-visible:ring-offset-2 focus-visible:ring-offset-gray-900",
      case kind do
        true -> "bg-blue-600 text-white hover:bg-blue-500"
        :danger -> "bg-red-700 text-white hover:bg-red-600"
        false -> "border border-gray-600 text-gray-100 hover:bg-gray-800"
      end
    ]
  end

  defp title(%{kind: :grant, subject: %{ref: ref}}), do: "Grant #{reference_name(ref)}"

  defp title(%{kind: :credential_entry, subject: %{return: _return, provider: provider}}),
    do: "Paste your #{provider} API key"

  defp title(%{kind: :credential_entry, subject: %{asker: %{name: asker}, name: name}}),
    do: "#{asker} asks you to enter a credential for #{name}"

  defp title(%{kind: :credential_entry, subject: %{name: name}}),
    do: "Enter a credential for #{name}"

  defp title(%{kind: :share, subject: %{name: name}}), do: "Share #{name}"
  defp title(%{kind: :pairing}), do: "Your devices"
  defp title(%{kind: :ask, subject: %{title: title}}), do: title

  # The one answer to a reagent's question that needs a fresh
  # confirmation, from its card or from the reagent's page alike.
  defp title(%{kind: :confirmation, action: :question_always_any, subject: subject}),
    do: always_any_title(subject[:preview])

  defp title(%{kind: :confirmation, subject: subject} = prompt),
    do: confirmation_title(words_of(prompt), subject[:preview])

  # A frame's request names the frame, then the change in its operation's
  # words, its resource after them; an operation that declares none by
  # its name.
  defp title(%{kind: :request, subject: %{asker: %{name: name}} = subject} = prompt) do
    case words_of(prompt) do
      %{title: <<first::utf8, rest::binary>>} ->
        "#{name} asks to #{String.downcase(<<first::utf8>>)}#{rest}#{resource(subject.preview)}"

      _none ->
        "#{name} asks you to approve #{subject.operation}"
    end
  end

  # Where a grant lands, as the person reads it: their own athanor as
  # theirs, any other by its name.
  defp grant_place(name, %Sanctum.Context{athanor_id: id} = ctx) when is_binary(name) do
    if PrismWeb.Athanors.own?(%{id: id}, ctx), do: "your athanor", else: name
  end

  defp grant_place(name, _context), do: name

  # An entry by its name, as a person calls it; the sheet below names
  # its whole reference.
  defp reference_name(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name
      {:error, _unparsed} -> ref
    end
  end

  # The words a change's operation declares for a person
  # (`Prima.Operation`): those its confirmation's entry carries, or, for a
  # record read without its entry (`Prompt.confirmation/2`'s bare record)
  # and a frame's request, those its declaration gives by its name.
  defp words_of(%{subject: %{words: %{} = words}}), do: words

  defp words_of(%{subject: %{operation: operation}}) when is_binary(operation),
    do: Sanctum.Catalog.words(operation)

  defp words_of(_prompt), do: nil

  defp resource(%{"resource" => resource}) when is_binary(resource), do: " " <> resource
  defp resource(_preview), do: ""

  # A change as a question, in the words its operation declares
  # (`Prima.Operation`): the title, then the resource the preview names
  # when it names one; never its `tool.action` name. An operation that
  # declares none is a change by no name.
  defp confirmation_title(%{title: title}, %{"resource" => resource}) when is_binary(resource),
    do: "#{title} #{resource}?"

  defp confirmation_title(%{title: title}, _preview), do: "#{title}?"
  defp confirmation_title(_words, _preview), do: "Confirm a change"

  # An allow, always, for everyone who starts the reagent, named by the
  # reagent and the action's declared title its preview carries.
  defp always_any_title(%{"resource" => resource, "details" => %{"action" => action}})
       when is_binary(resource) and is_binary(action) do
    name = resource |> String.split(".", parts: 2) |> List.last()
    "Always allow #{name} to #{action}, for everyone"
  end

  defp always_any_title(_preview), do: "Always allow a reagent's action, for everyone"

  defp description(%{kind: :grant, subject: %{ref: ref}}),
    do:
      "Approve what this #{PrismWeb.ConsentSheetComponent.word(ref)} may use and reach, as " <>
        "listed below. Nothing is granted until you do."

  defp description(%{kind: :credential_entry, subject: %{asker: %{name: asker}}}),
    do:
      "The value goes straight to your vault, sealed at rest. No tincture sees it, #{asker} " <>
        "included, and it is never shown again."

  defp description(%{kind: :credential_entry}),
    do:
      "The value goes straight to your vault, sealed at rest. No tincture sees it, and it is " <>
        "never shown again."

  defp description(%{kind: :share}),
    do:
      "Offer this key to everyone on this CYFR or to one of your threads. They grant it to " <>
        "what they run, and confirming it here is a fresh confirmation."

  defp description(%{kind: :pairing}),
    do:
      "Remove a device from this CYFR, or allow a removed one again, each with a fresh " <>
        "confirmation. Its key stays on your account: removing it there ends the device " <>
        "everywhere."

  defp description(%{kind: :request}),
    do:
      "Nothing runs until you approve. This is what CYFR would run, as CYFR shows it: " <>
        "the tincture that asked drew none of it."

  defp description(%{kind: :confirmation}), do: "Nothing changes until you confirm it."
  defp description(%{kind: :ask, subject: %{sentence: sentence}}), do: sentence

  # The card's one sentence: what a change does, as its operation's words
  # say it, or what the card's kind says.
  defp sentence(%{kind: kind} = prompt) when kind in [:confirmation, :request] do
    case words_of(prompt) do
      %{sentence: sentence} -> sentence
      _none -> description(prompt)
    end
  end

  defp sentence(prompt), do: description(prompt)

  defp offer_label(%{offer: :retry}), do: "Try again"
  defp offer_label(%{offer: :kept}), do: "Restore the last working one"

  defp waiting([_one]), do: "One more prompt is waiting."
  defp waiting(queue), do: "#{length(queue)} more prompts are waiting."

  defp detail(value) when is_list(value), do: Enum.join(value, ", ")
  defp detail(value), do: value

  # What a program's change does beyond its row, said before it is
  # confirmed: a removal, by a delete or by making the row a tool server
  # elsewhere (`becomes`), ends its sessions and its folder; and every
  # change to a stored row makes the grants that stand on it, which its
  # confirmation names, ask again.
  defp consequence(%{
         action: "program_definition",
         preview: %{"operation" => operation, "details" => details}
       }) do
    becomes =
      case details["becomes"] do
        address when is_binary(address) ->
          ["It stops being a program and becomes a tool server elsewhere at #{address}."]

        _stays ->
          []
      end

    ends =
      cond do
        operation != "mcp_servers.delete" and becomes == [] ->
          []

        details["folder"] == "scratch" ->
          ["Removing it ends its sessions."]

        true ->
          ["Removing it ends its sessions and removes its folder with everything kept there."]
      end

    grants =
      case details["grants_asking_again"] do
        "none" -> [grants_asking_again([])]
        [_ | _] = all -> [grants_asking_again(all)]
        _no_stored_row -> []
      end

    case becomes ++ ends ++ grants do
      [] -> nil
      said -> Enum.join(said, " ")
    end
  end

  defp consequence(_entry), do: nil

  @doc """
  The sentence that names the grants, by their entries, that a change
  to a program row or tool server makes ask again
  (`Sanctum.Mount.granted_to/2`): what a confirmation of the change and
  a tool server's delete say alike.
  """
  @spec grants_asking_again([String.t()]) :: String.t()
  def grants_asking_again([]), do: "No grant uses it."
  def grants_asking_again([one]), do: "The one grant that uses it will ask again: #{one}."

  def grants_asking_again(all) when is_list(all),
    do: "The #{length(all)} grants that use it will ask again: #{Enum.join(all, ", ")}."

  defp status_name({:refused, _reason}), do: "refused"
  defp status_name({:uncertain, _reason}), do: "uncertain"
  defp status_name({:ended, kind}), do: Atom.to_string(kind)
  defp status_name(status) when is_atom(status), do: Atom.to_string(status)

  defp status(%{status: status, tab: true}) when status in [:pending, :waiting],
    do: "Waiting for your passkey: its step opened in a new tab."

  defp status(%{status: :pending}), do: "Waiting for a proof."
  defp status(%{status: :confirmed}), do: "Confirmed. The client that asked completes the change."

  defp status(%{status: :waiting}),
    do: "Waiting for your confirmation, here or on another of your devices."

  defp status(%{status: :approved}), do: "Approved. Completing the change."

  defp status(%{status: {:refused, :asked_again}}),
    do: "The request changed, so it was asked for again. Nothing was changed."

  defp status(%{status: {:refused, :withdraw_failed}}),
    do: "The approval could not be withdrawn; it ends at its expiry. Nothing was changed."

  # A refused repeat whose record could not be cancelled: the refusal,
  # then that its approval ends at its expiry.
  defp status(%{status: {:refused, {:withdraw_failed, reason}}}),
    do:
      "Refused: " <>
        full_stop(Ops.error_message(reason)) <>
        " The approval could not be withdrawn; it ends at its expiry."

  defp status(%{status: {:refused, :form_unreadable}}),
    do: "The form sent again no longer reads, so the approval was withdrawn. Nothing was changed."

  defp status(%{status: {:refused, reason}}), do: "Refused: " <> Ops.error_message(reason)

  # What the change said of an outcome it could not learn, as it said it.
  defp status(%{status: {:uncertain, reason}}), do: Ops.error_message(reason)
  defp status(%{status: {:ended, :cancelled}}), do: "Cancelled. Nothing was changed."

  defp status(%{status: {:ended, :voided}}),
    do: "This request was withdrawn. Nothing was changed."

  defp status(%{status: {:ended, :expired}}), do: "This request expired. Nothing was changed."

  # A sentence ended, so another can follow it.
  defp full_stop(sentence) do
    if String.ends_with?(sentence, [".", "!", "?"]), do: sentence, else: sentence <> "."
  end
end

defmodule PrismWeb.SystemLayer.Listener do
  @moduledoc false
  # The system layer's listener on `prompt.changes`: one process per
  # LiveView that mounts the layer, under the grant the view's open
  # answered. It subscribes to the one topic the grant admits
  # (`Cyfr.Bus.granted_topic/2`), hands each fact to the layer projected
  # to the grant's fields, ends when the view does, and at the grant's
  # deadline tells the layer, which opens the stream again through the
  # gate. It reaches no store.
  #
  # A listener whose mailbox holds more than 1,000 messages has fallen too
  # far behind to hand its facts on faithfully: it ends as at its deadline,
  # rather than drop one, and the layer opens the stream again and reads
  # what is pending afresh.

  alias Sanctum.Context

  @max_backlog 1_000

  @doc false
  # Started subscribed, so no fact published after the grant is missed.
  # It hands its facts to the layer `layer` names in `view`.
  @spec start(pid(), String.t(), Context.t(), Prima.StreamGrant.t(), CyfrWeb.ContextGuard.tag()) ::
          {:ok, pid()} | {:error, term()}
  def start(view, layer, %Context{} = ctx, %Prima.StreamGrant{} = grant, tag) do
    ready = make_ref()
    me = self()

    case Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
           run({view, layer}, me, ready, ctx, grant, tag)
         end) do
      {:ok, pid} ->
        receive do
          {^ready, :subscribed} ->
            {:ok, pid}

          {^ready, {:error, reason}} ->
            {:error, reason}
        after
          5_000 ->
            # A listener that never said it was subscribed is stopped, not
            # left to hear a topic no one reads.
            Task.Supervisor.terminate_child(Prism.TaskSupervisor, pid)
            {:error, :not_subscribed}
        end

      {:error, reason} ->
        {:error, reason}

      _not_started ->
        {:error, :not_started}
    end
  end

  @doc false
  @spec stop(pid()) :: :ok
  def stop(pid) do
    send(pid, {__MODULE__, :stop})
    :ok
  end

  defp run({view, _layer} = to, starter, ready, ctx, grant, tag) do
    monitor = Process.monitor(view)
    actor = Context.actor(ctx)

    case Cyfr.Bus.subscribe(actor, Cyfr.Bus.granted_topic(actor, grant)) do
      :ok ->
        send(starter, {ready, :subscribed})
        remaining = max(DateTime.diff(grant.deadline, DateTime.utc_now(), :millisecond), 0)
        Process.send_after(self(), {__MODULE__, :deadline}, remaining)
        loop(to, monitor, grant, tag, payload_struct(grant))

      {:error, reason} ->
        send(starter, {ready, {:error, reason}})
    end
  end

  defp overflowing? do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, depth} -> depth > @max_backlog
      nil -> false
    end
  end

  # The one struct the grant's topic carries (the bus roster's); anything
  # else in the mailbox is not the stream's to hand on.
  defp payload_struct(%Prima.StreamGrant{topic: key}),
    do: Enum.find_value(Cyfr.Bus.topics(), fn row -> row.key == key && row.struct end)

  defp loop({view, layer} = to, monitor, grant, tag, payload) do
    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :ok

      {__MODULE__, :stop} ->
        :ok

      {__MODULE__, :deadline} ->
        Phoenix.LiveView.send_update(view, PrismWeb.SystemLayer, id: layer, listen: :ended)

      %{__struct__: ^payload} = fact ->
        if overflowing?() do
          Phoenix.LiveView.send_update(view, PrismWeb.SystemLayer, id: layer, listen: :ended)
        else
          Phoenix.LiveView.send_update(view, PrismWeb.SystemLayer,
            id: layer,
            fact: Prima.StreamGrant.project(grant, Map.from_struct(fact)),
            tag: tag
          )

          loop(to, monitor, grant, tag, payload)
        end

      _other ->
        loop(to, monitor, grant, tag, payload)
    end
  end
end
