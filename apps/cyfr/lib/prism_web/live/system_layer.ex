# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer do
  @moduledoc """
  The system layer: what Prism alone draws above every frame —
  credential-entry, sharing, request, confirmation, question and answer
  prompts, a page's own yes or no, the fallback's notice, and the restore
  checklist. It presents a prompt
  and never
  decides one: the operation a confirmation dispatches is decided where
  the change is, in Sanctum, which checks the caller's standing and any
  fresh confirmation the change needs.

  Each view that asks for a sensitive change mounts it once,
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
  page's layer, which listens (`listen: true`, the default). The desktop's
  and the panel's mount with `listen: :own`: each hears the facts of the
  records its own changes asked for, so its own prompts follow them, but
  opens no prompt for any other record and draws no restore checklist. A record one of
  the desktop's own changes waits on is therefore drawn twice in that
  document, in the desktop's prompt and in the page's as another client's
  request (`shows_others?/1`); both follow the one record, so a decision
  in either clears both. `covered` (false by
  default) is the desktop's while a Dashboard page covers it: the layer
  then draws none of the prompts a frame can raise and nothing of them is
  modal, while each keeps its place and what it holds (a credential
  entry's waiting record) and the facts of its records are
  still taken, so it is drawn again as it stands once the layer is
  uncovered. The browser clears a prompt's forms as it closes, so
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
  and ends a credential entry or a share unmade; once nothing is
  left to say no to, it closes the card. Its right button is the card's
  one act, and while a record waits for a proof this client can give,
  that proof. The card's × and Escape put it away when what it asks
  still waits (a question, a schedule's answer, a frame's request, any card
  whose record waits for its proof): that decides nothing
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
  while they wait (`data-away`), with those it was handed and has not
  drawn yet. The hook keeps that list for the tab, in its session
  storage, and hands it to the layer a page change, reload or reconnect
  starts, which puts each of those cards away again as it is drawn,
  whenever that is; another tab or device still draws them. The tab
  keeps no entry a card selected: a card drawn again selects only what
  `PrismWeb.SystemLayer.Question.selected/1` says. The dock's count of what waits
  (`PrismWeb.CanvasLive`) brings them back: its press is one event every layer's hook on the page hears
  (`bring_back`), and each layer draws again what it put away and still
  waits, a listening one reading what waits afresh. No frame brings a
  card back or learns that one waits. A page that asks again for a change
  whose record still waits, as the person presses what asked for it again,
  draws its card again in front, put away or not (`call/5`'s repeat
  answered with the same secret); once the record ran out, the page holds
  no secret and the press asks afresh. A card put away whose record runs
  out goes unread, its outcome reported as any expiry's; one on the
  screen stays to say it expired.

  What a confirmation dispatches, through `PrismWeb.Ops.call_tool/3`:

    * a credential entry — `vault.create`, an `api_key` entry under the
      subject's name holding the one value typed, which travels on the
      shell's LiveView socket, is never assigned, rendered or logged, and
      never reaches a frame (its parameter name is on the redaction
      roster, `Prima.Sanitizer`). The person also names where the value
      may go — the destination's hosts, and optionally its scheme, port,
      methods and paths — and whether the app may read it
      (`destination_params/1`, `disclose_param/1`); nothing is prefilled,
      and disclosure is off until the person turns it on. A value left
      undisclosed is never handed to the app: CYFR attaches it to the requests bound for the
      entry's destination;
    * a share — `share.create` of the entry or tincture the sharing sheet
      names (`PrismWeb.SystemLayer.Share`), with the audience and the caps
      chosen there, a sensitive change the layer confirms like any other
      (`credential_sharing`); the prompt reports `:confirmed` once the
      share is made, and shows a refusal's sentence and stays open
      otherwise;
    * a frame's request — the call the prompt names (`tool` and `args`),
      dispatched as the layer's own change once the person approves it,
      with the preview CYFR built of exactly that call drawn first and
      the frame that asked named beside it, never anything the frame
      drew; the details the operation's owner describes of the call
      (`Sanctum.Catalog.describe/3`) are drawn open. Approving, refusing
      and the left button each first decide the request its prompt names
      at its one authority (`Cyfr.Requests`),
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
      run again from it. A call whose owner describes what it took
      (`Sanctum.Catalog.receipt/4`) reports `:confirmed` and stays open
      the same way, saying Done and what its owner answers it did, each
      by its operation's label, until the person closes it; the frame is
      told only that it was approved;
    * the fallback notice's kept version — `canvas.restore` of the canvas;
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
  the restore suspended and the entries to rotate. A layer that does not
  listen draws none, since it hears no record's confirmation. A
  re-enable (`restore_reenable`) names one of the two operations and an
  item the checklist lists for the page's athanor, and is dispatched as
  the layer's own sensitive change: its `confirmation_required` opens
  that record's confirmation prompt, marked as this client's, which
  reports nothing to the page. Once the record reads confirmed the layer
  makes the change again with the secret it holds, closes the prompt and
  reads the checklist again. A re-enable that finds its item running
  already, done on another screen meanwhile, says so and its row goes,
  and a prompt still asking for it closes with the row, its record
  withdrawn; any
  other refusal is shown as its sentence, in the prompt or, for the first
  dispatch, in the checklist. The listener hears the athanor's API keys
  and webhooks change, and the checklist is read again then, so it
  follows a re-enable made on another screen.

  ## Fresh confirmation

  A sensitive change answers the `confirmation_required` signal, whose
  `id` is the asking request's secret. The asker keeps it on this
  server: the layer for the changes it dispatches itself, a page for its
  own (`call/5`). It is never assigned to anything rendered, never put
  in a flash or a log, and sent nowhere but in the repeat of that one
  change (`PrismWeb.Ops.call_tool/4`'s `confirmation_id:`). The prompt
  names the record by its public ref (`Prima.Confirmation.ref/1`), reads
  the record's preview through `confirmation.pending`, and shows it
  before any proof, with the client that asked as the record names it.
  It offers a passkey of the person's account where the record's
  `methods` offer one: this CYFR mints the record's `confirm` request
  (`confirmation.request`), and the browser opens the account pages with
  it in a new tab (`system_layer:hop`), so this page stays with its
  waiting change; the answer returns to the sign-in page in that tab,
  which confirms the record. Its left button cancels it
  (`confirmation.cancel`).

  Where the proof is given elsewhere than the card, a page's own request
  draws none: its card is put away as it is drawn. On the CYFR app or a
  box's screen the device's own window opens at once
  (`system_layer:confirm_here`), asking its one step where the record
  says this press asked for a change CYFR ships (`one_step`); in a
  browser, that one step opens the passkey's tab during the press. A tab
  or a window that did not open brings the card back (`"not_opened"`), and
  a press again on what asked, while the record waits, opens its surface
  again: the card, or the device's own window. In a CYFR app of a release
  that cannot show the record (`PrismWeb.DeviceUnlockController.older_app?/1`)
  no window opens: the card stands, says so and how to update the app, and
  offers no proof.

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
  it shows while the store cannot answer; only the listener's open waits
  for the store. The
  asking client knows its own record by the ref of the secret it holds
  and marks that prompt as its own. The asking client shows the request waiting, then
  approved once the record's ref reads `confirmed`, wherever the proof
  was given, then the change's actual outcome. It repeats the change
  once, with its secret: the layer dispatches its own changes again, the
  browser resubmits a typed credential's form (the hook answers
  `system_layer:resubmit`, so the server never holds the value; a page's
  own form that typed one is marked with the prompt it asks under, and
  its secrets emptied when that prompt ends), and a
  page is told `{:system_layer, id, :confirmed}` and repeats through
  `call/5`. A repeat answered `confirmation_required` with the same secret
  is still waiting; a repeat refused cancels its record, and the prompt
  shows the refusal; a `voided`, `expired` or `cancelled` fact for the
  ref ends the wait and says so. The layer's own changes repeat the
  same way, and a refused repeat of one cancels its record too.

  Every process that holds a change's secret, a page or its layer, is
  known by the record's ref (`PrismWeb.SystemLayer.Askers`). A page whose
  connection is lost, as a phone's behind the passkey's tab, comes back as
  another process, and its asks come back to it (`returned/1`,
  `take_back/1`), a confirmed one made at once; what a form typed does
  not, since the form went with the old process. A page that hears a
  record a page asked for (a session's, through the screen) confirmed, or
  finds one confirmed as it opens, whose page the person left, or did not
  come back within `@comes_back_ms`, or ended later without making it
  (looked at again each `@comes_back_ms`), cancels it and says, in front, that
  nothing was changed, since the page that asked was closed or lost its
  connection: nothing else could repeat it.

  ## A question

  A run's host asks its person at each guarded call no answer covers, a
  reagent before an action it declares it asks about, and a turn before
  a tool when its soul asks first (`Sanctum.Questions`), and the page's
  listening layer draws its card (`PrismWeb.SystemLayer.Question`) on
  every open screen of the question's recipient. The store alone holds a
  question's state; the layer keeps no copy of its own and reads it again
  through `question.pending`, under its own session, whenever it may have
  changed: a question's `opened` or `expired` fact (a run that ends past
  its deadline leaves its question waiting, announced as both), a vault
  entry's or a share's change (its listener hears both, facts with no
  material), each open of the stream (a reconnect, the grant's deadline),
  the press of the dock's count, and an answer refused because the entry chosen no
  longer fits. Each card it holds is read again in place, keeping its
  place in the line and its put-away mark, so a card put away stays away
  on that screen while its question waits, its attempt's end included; a
  card whose question no longer waits goes; and a question no card holds
  is drawn, so a screen opened while one waits shows it. A read that
  fails leaves its cards offering no answer until a read answers. There
  is one card per question (`Prompt.question_id/1`), so a read that races
  its fact draws one. It leaves at once on the question's `answered` or
  `withdrawn` fact. The desktop's layer and the panel's draw none. A
  choice sends its answer through `question.answer`, a `credential` or
  `secret` line's allow naming the entry chosen on the card
  (`question_entry`); the card's "Don't allow" is "Don't allow",
  once, and its × or Escape puts it away, deciding nothing. No answer the
  card offers needs a fresh confirmation. A card reports to the page
  `:confirmed` once its answer is kept, and `:dismissed` on its "Don't
  allow", so a page that lists permissions reads them again; every other
  answer the layer hears of, given on another of the person's screens, is
  reported `:confirmed` under its card's id whether or not the layer drew
  that card, once for each question. A question's expiry or withdrawal
  reports nothing.

  The confirmation a reagent's page asks for when its form sets an
  answer for every caller, the one answer that needs a fresh
  confirmation, is titled by what it allows: the reagent, the action's
  title and everyone.

  ## What a schedule's run answered

  How a run ended of a schedule the person set themselves
  (`Opus.Schedules.Provider`) waits on its occurrence until they close it,
  and the page's listening layer draws it on each of their open screens,
  one card a schedule (`Prompt.schedule_answer_id/1`): its name, how and
  when it ended, and the answer whole, plain text in a border of its own, since it is
  from outside. The layer reads it through `schedule.answers`, under its own
  session, at each `changed` fact of the schedule and whenever it reads what
  waits; a newer answer takes the older one's place in its card, shown again
  when that one was put away, and the same answer read again says its card
  anew in place. The card's Close takes the answer it was drawn with and
  no other (`schedule.close_answer`), which ends it on every screen; its × puts it
  away; its right button puts it away and opens the schedule. It reports
  nothing.

  The browser half (`assets/js/system_layer/`) draws the prompt in the
  top layer after leaving fullscreen and pointer lock, moves focus into it
  and returns focus on close; Escape puts every prompt away. Focus enters
  at the prompt's first control, except on a question's card, where it
  enters at the heading (`data-focus-first`), so that Enter answers
  nothing, and no choice or scrolling block is ringed as the card opens.
  While a modal prompt is open on any layer of the page, every frame is
  hidden and inert, so no frame holds the pointer or the screen over it.
  Every event the layer pushes names it (`layer`, its id), because a page
  can hold two layers and every hook on a page hears every push.
  Every prompt is modal and holds focus.

  ## The fallback's notice

  When the person's canvas falls back to the shipped one (`Prism.Fallback`),
  the view places a notice with `send_update(
  PrismWeb.SystemLayer, id: id, notice: %{id: id, fallback: fallback,
  standard: standard})`, and takes it away with `notice: nil`. The dock says in a few words what
  happened while it is there (`PrismWeb.CanvasLive`), and a press there opens
  it, so it lies over nothing the person did not ask it to. Its sentence
  names the fallback's reason: the canvas did not start (`:not_ready`), its
  new version could not be used (`:not_validated`), or it stopped
  (`:gone`); then what its place holds, as the view tells it (`standard`):
  the standard canvas showing (`:showing`), or none that could be opened
  (`:none`). It is no prompt: it waits in no
  queue, holds no focus and hides no frame, so the windows, the tiles and
  the assistant stay usable beside it, and a prompt that arrives meanwhile
  opens at once. Its offers are the fallback's: trying again reports
  `{:system_layer, id, {:confirmed, :retry}}` and dispatches nothing; the
  kept version reports `{:confirmed, :kept}` once `canvas.restore`
  answers, and a refusal is said in the sentence's place. The view opens the canvas
  again on either; the layer stops and starts no frame itself.
  """

  use PrismWeb, :live_component

  require Prima.TestSeam

  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.JS
  alias Prism.Fallback
  alias PrismWeb.Ops
  alias PrismWeb.SystemLayer.{Askers, Listener, Prompt, Question, RestoreChecklist, Share}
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
  (`Prompt.ask/2`): `ask`'s `title`, `sentence` (nil for none) and `label`, the act's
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
  record is confirmed, and the page dispatches it again as it arrives;
  the form's secret fields are emptied when the request ends, and what
  else was typed stays. `{:kept, id}` is a form that is left as the person
  has it then, its secret fields too. A page that closes the form says so (`form_closed/2`).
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

  @doc """
  The form whose DOM id is `form` closes: what it asked for and waits to
  be confirmed is released (`release/3`), since the browser has no form to
  send again for it, and must never send another in its place. Nothing
  when the form asked for nothing, or when its approval is already used:
  the change is then being made, and its answer settles it (`answer/6`).
  """
  @spec form_closed(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def form_closed(socket, form) when is_binary(form) do
    socket
    |> asks()
    |> Map.values()
    |> Enum.filter(&(&1.form in [form, {:kept, form}]))
    |> Enum.reduce(socket, fn held, socket ->
      {_released, socket} =
        release_held(socket, held, {:refused, :form_closed}, &closed_unwithdrawn/1)

      socket
    end)
  end

  defp closed_unwithdrawn(%Prima.Refusal{reason: :not_pending}), do: :keep
  defp closed_unwithdrawn(:not_pending), do: :keep
  defp closed_unwithdrawn(_cancel_refused), do: {:refused, :withdraw_failed}

  defp asks(socket), do: Map.get(socket.assigns, @asks, %{})

  defp held_for(socket, tag),
    do: socket |> asks() |> Map.values() |> Enum.find(&(&1.tag == tag))

  # What a layer is told of its page's ask: nothing it repeats by.
  @drawn_ask [:ref, :operation, :expires_at, :form]

  defp ask(socket, %{id: id} = signal, tag, repeat, form, layer) do
    ref = Prima.Confirmation.ref(id)
    prompt_id = Prompt.confirmation_id(ref)

    held = %{
      id: id,
      ref: ref,
      tag: tag,
      repeat: repeat,
      form: form,
      layer: layer,
      operation: Map.get(signal, :operation),
      expires_at: Map.get(signal, :expires_at)
    }

    # What a form typed is gone with its page's process, so such a change
    # cannot be made by the page that comes back.
    page = if repeat, do: page(socket, :page)
    :ok = Askers.hold(ref, page, held, remaining_ms(held.expires_at) || 0)
    send_update(__MODULE__, id: layer, ask: Map.take(held, @drawn_ask))
    Phoenix.Component.assign(socket, @asks, Map.put(asks(socket), prompt_id, held))
  end

  @doc """
  The asks this page held as it lost its connection, held again by the
  process it came back as, each drawn by its layer as it stands now: one
  confirmed meanwhile is reported, and so made, at once.
  """
  @spec returned(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def returned(socket) do
    socket
    |> page(:page)
    |> Askers.take_back()
    |> Enum.reduce(socket, fn {ref, held}, socket ->
      ask = held |> Map.take(@drawn_ask) |> Map.put(:returned, true)
      send_update(__MODULE__, id: held.layer, ask: ask)

      Phoenix.Component.assign(
        socket,
        @asks,
        Map.put(asks(socket), Prompt.confirmation_id(ref), held)
      )
    end)
  end

  @doc """
  The process this page had before its connection was lost has ended of it
  only now, after the page came back: `page`, the page's asks or its
  layer's as `Askers` names them, are taken up as `returned/1` does.
  """
  @spec away(Phoenix.LiveView.Socket.t(), Askers.page()) :: Phoenix.LiveView.Socket.t()
  def away(socket, page) do
    case elem(page, tuple_size(page) - 1) do
      :page ->
        returned(socket)

      {:layer, id} ->
        send_update(__MODULE__, id: id, away: true)
        socket
    end
  end

  # This page of this person, as `Askers` knows it when it connects again.
  # `part` is the page's own asks or the layer's that holds them.
  defp page(%{assigns: %{context: %Context{} = ctx}} = socket, part) do
    if mark = PrismWeb.SystemLayer.Hook.page_mark(),
      do: {ctx.instance, ctx.user_id, ctx.athanor_id, socket.view, mark, part}
  end

  defp page(_no_person, _part), do: nil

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
  # secret dropped either way, unless `unwithdrawn` keeps the ask as it is.
  defp release_held(
         socket,
         held,
         outcome,
         unwithdrawn \\ fn _ -> {:refused, :withdraw_failed} end
       ) do
    # Cancelled while this page still stands registered as its asker, so
    # no other page takes the record as left before it ends (`left?/1`).
    {released, outcome} =
      case Ops.call_tool(socket, "confirmation.cancel", %{"ref" => held.ref}) do
        {:ok, _} -> {:released, outcome}
        {:error, cancel_refused} -> {:cancel_failed, unwithdrawn.(cancel_refused)}
      end

    if outcome == :keep do
      {released, socket}
    else
      outcome(held, outcome)
      {released, drop_ask(socket, Prompt.confirmation_id(held.ref))}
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

  defp drop_ask(socket, prompt_id) do
    case Map.get(asks(socket), prompt_id) do
      %{ref: ref} -> Askers.let_go(ref)
      nil -> :ok
    end

    Phoenix.Component.assign(socket, @asks, Map.delete(asks(socket), prompt_id))
  end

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
       not_arrived: nil,
       covered: false,
       listen: true,
       listening: nil,
       panels: %{},
       held: %{},
       notice: nil,
       notice_error: nil,
       restore_checklist: :unread,
       restore_places: %{},
       restore_notice: nil,
       restore_error: nil,
       reenabling: %{},
       answered_here: MapSet.new(),
       older_app: PrismWeb.SystemLayer.Hook.older_app?(),
       tab: %{away: MapSet.new()},
       waiting: nil,
       back: false
     )}
  end

  @impl true
  # A prompt is drawn without reading the store, so it shows whether or not
  # the store can answer; the read it triggers, the listener's open, runs
  # on a current context (`CyfrWeb.ContextGuard.guard/2`), as does every update that reads the
  # context. A fact of the stream is taken only in the focus its listener
  # was opened for (`deliver/3`).
  def update(%{prompt: prompt} = assigns, socket) do
    socket = socket |> assign(Map.drop(assigns, [:prompt])) |> place(prompt)

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, &{:noreply, listen(&1)})

    {:ok, socket}
  end

  def update(%{fact: fact, tag: tag}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, on_fact(&1, fact)})
      end)

    {:ok, socket}
  end

  # A vault entry or a share changed (`Listener`): the question cards held
  # here read again what they offer, in the focus the listener was opened
  # for.
  def update(%{stale: :questions, tag: tag}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, questions_stale(&1)})
      end)

    {:ok, socket}
  end

  # A file offer of the person's moved (`Listener`): a request's card that
  # says what its act did reads its owner's receipt again.
  def update(%{stale: :receipts, tag: tag}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, receipt_stale(&1)})
      end)

    {:ok, socket}
  end

  # An API key or a webhook of the athanor changed (`Listener`), a
  # re-enable on another screen among them: a checklist drawn here is read
  # again, so it lists what is still to do.
  def update(%{stale: :checklist, tag: tag}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, checklist_stale(&1)})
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

  # A record confirmed while the page that waits on it was away
  # (`take_back/1`), or one whose page did not come back in its time
  # (`look_again/2`).
  def update(%{confirmed: ref}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        case socket.assigns.panels do
          %{^ref => panel} -> {:noreply, fact(socket, ref, panel, :confirmed)}
          _ended -> {:noreply, socket}
        end
      end)

    {:ok, socket}
  end

  def update(%{away: true}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, take_back(&1)})
    {:ok, socket}
  end

  def update(%{look: ref}, socket) do
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, looked(&1, ref)})
    {:ok, socket}
  end

  # An expiry reads no context: it runs whether or not the context stands
  # now, since its timer is sent once. A frame's request it ends is settled
  # in the CYFR the request was held in (`confirmation_ended/3`).
  def update(%{expire: ref}, socket), do: {:ok, expire(socket, ref)}

  def update(%{listen: :ended}, socket) do
    socket = assign(socket, :listening, nil)
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, listen(&1)})
    {:ok, socket}
  end

  # The fallback's notice placed, replaced or taken away.
  def update(%{notice: notice}, socket) do
    case {socket.assigns.notice, notice} do
      {%{id: id}, %{id: id}} -> {:ok, assign(socket, :notice, notice)}
      {_shown, notice} -> {:ok, assign(socket, notice: notice, notice_error: nil)}
    end
  end

  # The view's own assigns: its context, which may have moved to another
  # athanor (a page focused on another).
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> come_back() |> listen() |> read_checklist()}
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
  # deadline, reads the records already pending (`refresh/1`) and the
  # receipt of the request's card on top (`receipt_stale/1`): a fact
  # announced before the listener started, or while it was renewed, is
  # not announced again. A layer mounted with `listen: false` opens
  # nothing.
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
        |> receipt_stale()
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
  # opens no prompt for it, unless a page of this session asked for it and
  # was left (`left_confirmed/2`).
  defp refresh(%{assigns: %{listen: :own}} = socket), do: socket

  #
  # Once both reads answer, a ref the tab put away that neither names no
  # longer waits and leaves the tab's set (`away_refs/3`); a read that
  # failed keeps it.
  defp refresh(socket) do
    {socket, waiting} =
      case pending_entries(socket) do
        {:ok, entries} ->
          socket =
            Enum.reduce(entries, socket, fn entry, socket ->
              cond do
                Map.has_key?(socket.assigns.panels, entry.ref) or not shows_others?(socket) ->
                  socket

                confirmed?(entry) ->
                  left_confirmed(socket, entry)

                true ->
                  open_entry(socket, entry)
              end
            end)

          {socket, MapSet.new(entries, & &1.ref)}

        {:error, _unread} ->
          {socket, nil}
      end

    if shows_others?(socket) do
      {read, refs} = schedule_answers(socket, %{})
      waiting = waiting && refs && MapSet.union(waiting, refs)
      socket |> read_questions(%{}, waiting: waiting) |> draw_answers(%{}, read)
    else
      socket
    end
  end

  # Whether the layer draws a record no change of its own asked for: a
  # listening layer does, the page's. The desktop's does not, yet a record
  # its own change waits on is still drawn by the page's layer beside it,
  # as another client's request. That duplicate is accepted: the desktop
  # and the page are root views of their own, and short of a relay between
  # their processes no layer can draw for both. It is rare (a frame's
  # credential entry that asks for a fresh
  # confirmation), and both prompts follow the one record, so a proof or a
  # cancel in either ends the wait in both. Where both draw it on one page,
  # the browser keeps the asking layer's card and puts the listening one's
  # away (`assets/js/system_layer/index.js`).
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

  # A question opened, or its wait expired (a run that ended past its
  # deadline leaves its question waiting for always or no, announced as
  # expired and then opened): the layer reads that question again from
  # the store, which alone holds its state (`read_questions/2`), when it
  # holds its card or draws others' records. An answer or a withdrawal
  # ends the question, so its card goes wherever it stands.
  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => fact})
       when is_binary(ref) and fact in [:opened, :expired] do
    if shows_others?(socket) or known?(socket, Prompt.question_id(ref)),
      do: read_questions(socket, %{"ref" => ref}),
      else: socket
  end

  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => :answered})
       when is_binary(ref) do
    id = Prompt.question_id(ref)
    socket |> answered(id) |> end_question(id)
  end

  defp on_fact(socket, %{"kind" => :question, "ref" => ref, "fact" => :withdrawn})
       when is_binary(ref),
       do: end_question(socket, Prompt.question_id(ref))

  # What waits of a schedule may have moved: it is read again, and its card
  # drawn, changed or gone by what the read finds.
  defp on_fact(socket, %{"kind" => :schedule_answer, "ref" => id}) when is_binary(id) do
    if shows_others?(socket) or known?(socket, Prompt.schedule_answer_id(id)),
      do: read_answers(socket, %{"schedule_id" => id}),
      else: socket
  end

  defp on_fact(socket, _fact), do: socket

  defp read_answers(socket, args) do
    {read, _refs} = schedule_answers(socket, args)
    draw_answers(socket, args, read)
  end

  # What waits of the person's schedules, or of the one `args` names, by its
  # card, with the refs of all it found; nil for both when it did not read.
  defp schedule_answers(socket, args) do
    case Ops.call_tool(socket.assigns.context, "schedule.answers", args) do
      {:ok, %{answers: entries}} ->
        read =
          for entry <- entries, {:ok, prompt} <- [Prompt.schedule_answer(entry)], do: prompt

        {read, MapSet.new(entries, & &1.answer_id)}

      {:error, _unread} ->
        {nil, nil}
    end
  end

  # The cards `args` covers, as the read left them: one whose answer waits
  # no more goes, a newer answer takes the older one's place, put away or
  # not, the same answer is read again in place, and one no card here holds
  # is drawn. A read that failed leaves them.
  defp draw_answers(socket, _args, nil), do: socket

  defp draw_answers(socket, args, read) do
    covered =
      for %{kind: :schedule_answer, id: id, subject: subject} <- held(socket),
          args == %{} or args["schedule_id"] == subject.schedule_id,
          do: id

    socket = Enum.reduce(covered -- Enum.map(read, & &1.id), socket, &remove_prompt(&2, &1))

    socket =
      Enum.reduce(read, socket, fn %{subject: %{ref: ref}} = prompt, socket ->
        again = &if(&1.subject.ref == ref, do: %{&1 | subject: prompt.subject}, else: prompt)

        if known?(socket, prompt.id),
          do: update_prompt(socket, prompt.id, again),
          else: place(socket, prompt)
      end)

    if is_nil(socket.assigns.current), do: advance(socket), else: socket
  end

  # The person's Close: the answer the card shows is taken. One that waits no
  # more, closed on another screen or replaced by a newer, is read again.
  defp close_answer(socket, %{id: id, subject: %{ref: ref, schedule_id: schedule_id}}) do
    case Ops.call_tool(socket.assigns.context, "schedule.close_answer", %{"answer_id" => ref}) do
      {:ok, _closed} ->
        remove_prompt(socket, id)

      {:error, reason} ->
        socket = read_answers(socket, %{"schedule_id" => schedule_id})

        if match?(%{id: ^id, subject: %{ref: ^ref}}, socket.assigns.current),
          do: assign(socket, :error, Ops.error_message(reason)),
          else: socket
    end
  end

  # The person's waiting questions `args` names (one by its `ref`, or
  # all), read under the layer's own session from the store that holds
  # them, the layer keeping no copy of its own: each card it holds that
  # the read covers is read again in place (`Question.reconcile/2`),
  # keeping its place in the line and its put-away mark; a card whose
  # question no longer waits goes; and a layer that draws others' records
  # draws each question it holds no card for. A read that fails leaves
  # the cards it covers offering nothing until a read answers (`unread`),
  # so no card offers an answer the store may no longer take.
  #
  # The read after the store refused the card `refused` keeps that card
  # when its question no longer waits, saying so and offering nothing
  # (`gone`), so the person learns their answer was not kept; and it
  # keeps a refusal's once-only state (`Question.reconcile/3`).
  defp read_questions(socket, args, opts \\ []) do
    refused = Keyword.get(opts, :refused)
    waiting = Keyword.get(opts, :waiting)

    covered =
      for %{kind: :question, id: id, subject: %{ref: ref}} <- held(socket),
          args == %{} or args["ref"] == ref,
          do: id

    case Ops.call_tool(socket.assigns.context, "question.pending", args) do
      {:ok, %{questions: entries}} ->
        read = Map.new(entries, &{Prompt.question_id(&1.ref), Prompt.question(&1)})

        socket =
          Enum.reduce(covered, socket, fn id, socket ->
            case Map.get(read, id) do
              {:ok, prompt} ->
                update_prompt(socket, id, &Question.reconcile(&1, prompt, id == refused))

              {:error, :invalid_prompt} ->
                unread(socket, id)

              nil when id == refused ->
                gone(socket, id)

              nil ->
                end_question(socket, id)
            end
          end)

        socket =
          if shows_others?(socket),
            do: Enum.reduce(entries, socket, &draw_question(&2, &1)),
            else: socket

        case {Keyword.has_key?(opts, :waiting), waiting} do
          {true, %MapSet{}} ->
            forget_unwaited(socket, MapSet.union(waiting, MapSet.new(entries, & &1.ref)))

          {true, nil} ->
            assign(socket, :waiting, nil)

          {false, _none} ->
            socket
        end

      {:error, _unread} ->
        socket =
          if Keyword.has_key?(opts, :waiting), do: assign(socket, :waiting, nil), else: socket

        Enum.reduce(covered, socket, &unread(&2, &1))
    end
  end

  # A question no card here holds yet, drawn as it was read.
  defp draw_question(socket, entry) do
    case Prompt.question(entry) do
      {:ok, prompt} -> if known?(socket, prompt.id), do: socket, else: place(socket, prompt)
      {:error, :invalid_prompt} -> socket
    end
  end

  defp unread(socket, id), do: update_prompt(socket, id, &Map.put(&1, :unread, true))

  # What waits, as the last whole read of it found (`waiting`, nil once a
  # read failed): the refs the tab put away that no longer wait leave its
  # set, now and when the tab hands its set over (`hold_away/2`).
  defp forget_unwaited(socket, waiting) do
    socket
    |> assign(:waiting, waiting)
    |> assign(:tab, %{away: MapSet.intersection(socket.assigns.tab.away, waiting)})
  end

  # The words a card keeps once the store refused its answer because its
  # question no longer waits.
  @gone "This question is no longer waiting, so your answer was not kept."

  defp gone(socket, id),
    do: update_prompt(socket, id, &(&1 |> Map.put(:gone, true) |> Map.put(:said, @gone)))

  # The prompts the layer holds, shown or waiting.
  defp held(%{assigns: %{current: nil, queue: queue}}), do: queue
  defp held(%{assigns: %{current: current, queue: queue}}), do: [current | queue]

  # Something a question's card offers may have changed under it (a vault
  # entry or a share): the cards held here are read again. A layer that
  # holds none reads nothing.
  defp questions_stale(socket) do
    if Enum.any?(held(socket), &match?(%{kind: :question}, &1)),
      do: read_questions(socket, %{}),
      else: socket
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
        |> place(prompt)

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

  defp fact(socket, ref, %{own: false} = panel, :confirmed) do
    case asker(panel.entry) do
      :gone -> follow_left(socket, ref, panel)
      _here_or_away -> socket |> set_status(ref, :confirmed) |> look_again(ref)
    end
  end

  # A record a page left behind ended: the card keeps what became of it.
  defp fact(socket, _ref, %{origin: :left}, _kind), do: socket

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

    socket =
      case panel.origin do
        :page ->
          report(panel.prompt_id, {:refused, kind})
          clear_forms(socket, panel)

        :layer ->
          confirmation_ended(socket, ref, kind)
      end

    if kind == :expired, do: unseen(socket, panel), else: socket
  end

  defp fact(socket, ref, %{own: false} = panel, kind)
       when kind in [:consumed, :cancelled, :voided, :expired] do
    socket
    |> drop_panel(ref)
    |> remove_prompt(panel.prompt_id)
  end

  defp fact(socket, _ref, _panel, _kind), do: socket

  # A confirmed record whose page is gone (`asker/1`), found as the layer
  # opens: drawn only once its cancel landed, saying so (`follow_left/3`).
  # A cancel refused (its asker made the change between the list and the
  # look) draws nothing: the record ended, and its card would say what is
  # not so.
  defp left_confirmed(socket, %{ref: ref} = entry) do
    case asker(entry) do
      :gone -> if cancelled_left?(socket, ref), do: drawn_left(socket, entry), else: socket
      _here_or_away -> look_again(socket, ref)
    end
  end

  defp drawn_left(socket, %{ref: ref} = entry) do
    socket = open_entry(socket, entry)

    case Map.get(socket.assigns.panels, ref) do
      nil -> socket
      panel -> said_left(socket, ref, panel)
    end
  end

  # How long a confirmed change's page, its connection lost, has to come
  # back and make it before another page says it was not made. A phone
  # drops the page behind the passkey's tab, and takes it up again as that
  # tab closes.
  @comes_back_ms 30_000

  defp look_again(socket, ref) do
    ms =
      Prima.TestSeam.value(@comes_back_ms, fn ->
        Application.get_env(:cyfr, :asker_comes_back_ms, @comes_back_ms)
      end)

    send_update_after(__MODULE__, %{id: socket.assigns.id, look: ref}, ms)
    socket
  end

  # Its time is over: a page still away is taken for gone. One that stands
  # may be a connection lost that this server has not noticed yet, whose
  # change nobody makes, so it is looked at again for as long as it stands.
  defp looked(socket, ref) do
    with {:ok, entry} <- pending_entry(socket, ref),
         true <- confirmed?(entry) do
      cond do
        asker(entry) == :here -> look_again(socket, ref)
        not cancelled_left?(socket, ref) -> socket
        panel = Map.get(socket.assigns.panels, ref) -> said_left(socket, ref, panel)
        true -> drawn_left(socket, entry)
      end
    else
      _ended -> socket
    end
  end

  # Where the page that asked for a record stands (`Askers.stands/1`): a
  # record a page of a person's session asked for through Prism's screen
  # (its stored asker), whose secret goes with its page. An API key's, a
  # paired device's or a frame's record is another kind of asker's; the
  # door (`via`) tells a page's record from one Aqua's turn asked on the
  # same session, which nobody repeats and a page must not take for its
  # own.
  defp asker(%{ref: ref, asker: %{"kind" => "session", "via" => "screen"}}),
    do: Askers.stands(ref)

  defp asker(_entry), do: :here

  # A confirmation given after the page that asked was gone cannot finish:
  # the secret, and what the change needed or makes to be shown once,
  # lived in that page. So its record is cancelled, never left confirmed
  # for nobody, and the card, this layer's from now on, says so; only when
  # the cancel landed, since one refused means the record already ended
  # (its asker made the change and let go before this page looked), and
  # the card is then left to that record's own next fact.
  defp follow_left(socket, ref, panel) do
    if cancelled_left?(socket, ref),
      do: said_left(socket, ref, panel),
      else: set_status(socket, ref, :confirmed)
  end

  defp cancelled_left?(socket, ref),
    do:
      match?(
        {:ok, _},
        Ops.call_tool(socket.assigns.context, "confirmation.cancel", %{"ref" => ref})
      )

  # Drawn in front, put away or not: it is the one word the person gets.
  defp said_left(socket, ref, panel),
    do:
      socket
      |> put_panel(ref, %{panel | own: true, origin: :left, status: {:ended, :left}})
      |> to_front(panel.prompt_id)

  # A page's own request: its prompt, marked as this client's, or the
  # prompt the stream opened for it first, marked now. A proof can land
  # before the ask does: the stream's `confirmed` fact then met no panel,
  # or a panel not yet this client's, and is not delivered again. So a
  # record that already reads confirmed, by the panel or by the home's own
  # read, is approved here and reported to the page once, as the fact
  # would have; a fact arriving after the ask finds it approved and reports
  # nothing more.
  # The ask of a page that came back (`returned/1`) opens nothing again: its
  # card stands where the person left it, or its record ended meanwhile.
  defp on_ask(socket, %{ref: ref} = ask) do
    read = pending_entry(socket, ref)

    if ask[:returned] == true and read == {:error, :not_pending} do
      report(Prompt.confirmation_id(ref), {:refused, :expired})
      socket
    else
      on_ask(socket, ask, read)
    end
  end

  defp on_ask(socket, %{ref: ref} = ask, read) do
    case Map.get(socket.assigns.panels, ref) do
      nil ->
        entry =
          case read do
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
            |> place(prompt)
            |> approve_landed(ref, Map.get(entry, :state) == "confirmed")
            |> confirm_elsewhere(ask, entry, prompt.id)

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
        |> confirm_elsewhere(ask, panel.entry, panel.prompt_id)
    end
  end

  # A page's own request where the proof is given elsewhere than its card,
  # which is then put away and drawn by nothing: on the CYFR app or a box's
  # screen, the device's own window, opened now (or for a change CYFR ships
  # that this press asked for, its proof's system prompt alone, the window
  # showing only where the device has none: `one_step`); in a browser, for
  # that one step alone, the passkey's page in a tab opened during the
  # press, the card coming back where the browser refused the tab
  # (`"not_opened"`). A record already confirmed asks nothing more, and an
  # app too old to show it opens nothing: its card stands and says so.
  defp confirm_elsewhere(socket, %{returned: true}, _entry, _prompt_id), do: socket

  defp confirm_elsewhere(socket, %{ref: ref}, entry, prompt_id) do
    one_step = Map.get(entry, :one_step) == true

    cond do
      Map.get(entry, :state) == "confirmed" or socket.assigns.older_app ->
        socket

      PrismWeb.DeviceUnlockController.shell?(socket.assigns[:context]) ->
        confirm_here(socket, ref, entry, prompt_id)

      one_step and "passkey" in (Map.get(entry, :methods) || []) ->
        socket = hop(socket, ref)

        # A hop that minted no page leaves the card, which says why.
        if match?(%{tab: true}, socket.assigns.panels[ref]),
          do: keep_away(socket, prompt_id),
          else: socket

      true ->
        socket
    end
  end

  # The device's own window opened for the record `ref`, its card put
  # away; a window the device refused to open brings the card back
  # (`"not_opened"`).
  defp confirm_here(socket, ref, entry, prompt_id) do
    one_step = Map.get(entry || %{}, :one_step) == true
    url = PrismWeb.DeviceUnlockController.confirm_url(ref, one_step: one_step)

    socket
    |> push_layer("system_layer:confirm_here", %{url: url, ref: ref})
    |> keep_away(prompt_id)
  end

  # The card `prompt_id` put away where it stands, shown or in line.
  defp keep_away(%{assigns: %{current: %{id: id} = prompt}} = socket, id),
    do: put_away(socket, prompt)

  defp keep_away(socket, prompt_id),
    do:
      assign(
        socket,
        :queue,
        Enum.map(socket.assigns.queue, fn
          %{id: ^prompt_id} = prompt -> Map.put(prompt, :away, true)
          prompt -> prompt
        end)
      )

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

      # The page asked again for a change whose record still waits: the
      # person pressed what asked for it, so its surface opens again: the
      # card, put away or not, or on a device that confirms itself its own
      # window (`confirm_elsewhere/4`).
      panel when outcome == :waiting ->
        socket = set_status(socket, ref, outcome)

        if PrismWeb.DeviceUnlockController.shell?(socket.assigns[:context]) and
             not socket.assigns.older_app,
           do: confirm_here(socket, ref, panel.entry, panel.prompt_id),
           else: to_front(socket, panel.prompt_id)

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
    case Ops.call_tool(socket.assigns.context, "confirmation.pending", args) do
      {:ok, %{confirmations: entries}} -> {:ok, entries}
      {:error, reason} -> {:error, reason}
    end
  end

  # A page's form that typed a credential is marked, in the browser, with
  # the prompt it asks under; when that prompt ends — completed, dismissed,
  # cancelled, voided or expired — every form so marked is emptied of its
  # secrets, so the typed value leaves the page with it; what else the
  # person typed stays, and a page whose change was made closes the form. A
  # form kept as the person has it is neither marked nor emptied.
  defp mark_form(socket, nil, _prompt_id), do: socket
  defp mark_form(socket, {:kept, _form}, _prompt_id), do: socket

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
        socket |> set_status(ref, {:ended, :expired}) |> clear_forms(panel) |> unseen(panel)

      %{own: true, origin: :layer, status: status} = panel when status in [:pending, :waiting] ->
        socket
        |> set_status(ref, {:ended, :expired})
        |> confirmation_ended(ref, :expired)
        |> unseen(panel)

      %{own: false, status: status} = panel when status in [:pending, :confirmed] ->
        socket |> set_status(ref, {:ended, :expired}) |> unseen(panel)

      _settled ->
        socket
    end
  end

  # A card put away whose record ran out goes, unread: nobody is shown
  # that a request they were not looking at expired. One on the screen
  # stays to say so.
  defp unseen(socket, %{prompt_id: prompt_id}) do
    if Enum.any?(socket.assigns.queue, &(&1.id == prompt_id and away?(&1))),
      do: socket |> forget(prompt_id) |> remove_prompt(prompt_id),
      else: socket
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
  # covered layer or on a client that cannot confirm. The drawing and the
  # `question_answer` event both ask here, so no answer is sent that the
  # card does not show.
  defp question_offered(assigns) do
    with %{kind: :question} = prompt <- shown(assigns),
         true <- may_confirm?(assigns[:context], prompt) do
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

  defp push_resubmit(socket, {:kept, form}), do: push_resubmit(socket, form)
  defp push_resubmit(socket, form), do: push_layer(socket, "system_layer:resubmit", %{form: form})

  # ---------------------------------------------------------------------------
  # Arrival and the queue
  # ---------------------------------------------------------------------------

  # Placing a prompt reads nothing, so it is drawn whatever the store
  # answers.
  defp place(socket, prompt) do
    case Prompt.validate(prompt) do
      {:ok, prompt} ->
        socket = panel_for(socket, prompt)

        if known?(socket, prompt.id), do: socket, else: draw(socket, prompt)

      {:error, :invalid_prompt} ->
        report(Prompt.id_of(prompt), {:refused, :invalid_prompt})
        socket
    end
  end

  # A card drawn: shown when nothing is, behind the shown one otherwise;
  # one the tab put away goes to the end of the line, put away.
  defp draw(socket, prompt) do
    {socket, prompt} = from_tab(socket, prompt)

    if is_nil(socket.assigns.current) and not away?(prompt),
      do: assign(socket, current: prompt, error: nil),
      else: assign(socket, queue: socket.assigns.queue ++ [prompt])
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

  defp known?(%{assigns: %{current: current, queue: queue}}, id) do
    match?(%{id: ^id}, current) or Enum.any?(queue, &(&1.id == id))
  end

  defp advance(socket), do: step(socket)

  # The next card in line that is not put away; the ones put away keep
  # their place.
  defp step(%{assigns: %{queue: queue}} = socket) do
    case Enum.split_while(queue, &away?/1) do
      {away, [next | rest]} ->
        assign(socket, current: next, queue: away ++ rest, error: nil)

      {away, []} ->
        assign(socket, current: nil, queue: away, error: nil)
    end
  end

  defp report(id, outcome), do: send(self(), {:system_layer, id, outcome})

  defp settle(socket, prompt, :confirmed) do
    report(prompt.id, :confirmed)

    socket
    |> drop_prompt_asks(prompt.id)
    |> advance()
  end

  defp refuse(socket, prompt, reason, sentence) do
    report(prompt.id, {:refused, reason})
    assign(socket, :error, sentence)
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  # The footer's left button: no to what the card asks. A question card
  # that could not be read decides nothing, no included; one whose
  # question no longer waits closes, deciding nothing; any other
  # question's no is its answer, sent as an allow is (`question_answer/3`).
  @impl true
  def handle_event("dismiss", %{"id" => id} = press, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.current do
        %{id: ^id, kind: :question, unread: true} ->
          {:noreply, socket}

        %{id: ^id, kind: :question, gone: true} ->
          {:noreply, remove_prompt(socket, id)}

        %{id: ^id, kind: :question} = prompt ->
          {:noreply, question_answer(socket, prompt, Question.dismissal())}

        # A press on an answer the card has replaced since closes nothing.
        %{id: ^id, kind: :schedule_answer, subject: %{ref: ref}} = prompt ->
          if press["ref"] == ref,
            do: {:noreply, close_answer(socket, prompt)},
            else: {:noreply, socket}

        %{id: ^id} = prompt ->
          {:noreply, dismiss(socket, prompt)}

        _other ->
          {:noreply, socket}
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

  # The schedule whose answer the card shows, opened on its page: the card
  # is put away first, so it does not stand over that page
  # (`PrismWeb.SystemLayer.Hook`).
  def handle_event("answer_schedule", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:schedule_answer]) do
        {:ok, %{subject: %{schedule_id: schedule_id}} = prompt} ->
          send(
            self(),
            {:system_layer_page, "/schedules?" <> URI.encode_query(%{"id" => schedule_id})}
          )

          {:noreply, put_away(socket, prompt)}

        :none ->
          {:noreply, socket}
      end
    end)
  end

  # The press of the dock's count: every card put away here comes back while its
  # record still waits, and a listening layer reads again what waits.
  def handle_event("bring_back", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, bring_back(&1)})
  end

  # What this tab put away before its page last went, by its records'
  # refs, which the hook keeps for the tab and hands back as the layer
  # mounts or its page reconnects (`hold_away/2`).
  def handle_event("hold_away", %{"refs" => refs}, socket) when is_list(refs) do
    refs = for ref <- refs, is_binary(ref), into: MapSet.new(), do: ref
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, hold_away(&1, refs)})
  end

  # A question card that could not be read, read again on the person's
  # press.
  def handle_event("question_read", %{"id" => id}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open(socket, id, [:question]) do
        {:ok, prompt} -> {:noreply, read_questions(socket, %{"ref" => prompt.subject.ref})}
        :none -> {:noreply, socket}
      end
    end)
  end

  # An entry a credential or secret line's card offers, pressed: the
  # one its allow names from then on.
  def handle_event("question_entry", %{"id" => id, "entry" => value}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, prompt} <- open(socket, id, [:question]),
           {:ok, entry} <- Question.offered_entry(prompt, value) do
        choice = %{Question.choice(prompt) | entry: entry, dropped: false}
        {:noreply, assign(socket, :current, Map.put(prompt, :choice, choice))}
      else
        _unoffered -> {:noreply, socket}
      end
    end)
  end

  # A question's choice its card draws (`question_offered/1`), sent as its
  # answer (`Question.answer/1`), naming the chosen entry on a line that
  # names one.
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
      case open(socket, id, [:ask]) do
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
           false <- request_ended?(prompt.subject),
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
           false <- request_ended?(prompt.subject),
           false <- decided?(socket, prompt.subject) do
        report(id, {:refused, :declined})
        {:noreply, socket |> drop_prompt_asks(id, cancel: true) |> advance()}
      else
        _decided -> {:noreply, socket}
      end
    end)
  end

  # The event carries a token for the value, opened and handed to the
  # dispatch (`CyfrWeb.TypedSecrets`); nothing here assigns, renders or
  # logs it. A credential that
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
        {:noreply, assign(socket, :notice_error, nil)}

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
  # before anything is dispatched; the operation decides the rest. What
  # was sent stays the sheet's choice, so the sheet shows what its proof
  # shares. While that proof waits the sheet sends nothing more
  # (`sharing?/2`): to choose again, the person cancels the proof.
  def handle_event("share_create", %{"prompt_id" => id} = params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, prompt} <- open(socket, id, [:share]),
           false <- sharing?(socket.assigns.held, id) do
        case Share.args(prompt.subject, params) do
          {:ok, args} ->
            sent = Map.take(params, ["audience", "person_daily", "total_daily"])
            prompt = Map.put(prompt, :choice, sent)
            {:noreply, socket |> assign(:current, prompt) |> share_create(prompt, args)}

          {:error, sentence} ->
            {:noreply, assign(socket, :error, sentence)}
        end
      else
        _unsent -> {:noreply, socket}
      end
    end)
  end

  # The sharing sheet's choice as it changes, so the sheet says what the
  # share being made means (`PrismWeb.SystemLayer.Share`). It is kept on
  # the shown prompt itself, so it ends with that prompt, however it ends,
  # and a prompt arriving under the same id starts from none
  # (`Prompt.validate/1` keeps no choice). A change the sheet's form could
  # not have sent is not kept (`Share.choice/2`), nor any change while the
  # share's proof waits (`sharing?/2`).
  def handle_event("share_change", %{"prompt_id" => id} = params, socket) do
    with {:ok, prompt} <- open(socket, id, [:share]),
         false <- sharing?(socket.assigns.held, id),
         {:ok, choice} <- Share.choice(params, prompt.subject) do
      {:noreply, assign(socket, :current, Map.put(prompt, :choice, choice))}
    else
      _unkept -> {:noreply, socket}
    end
  end

  # A passkey of the person's account confirms at the account pages, in a
  # new tab, with the record's request this CYFR mints.
  # The browser refused the tab a one-step proof opened during the press,
  # or the device the window it confirms in (`confirm_elsewhere/4`): the
  # card comes back, its one button the proof.
  def handle_event("not_opened", %{"ref" => ref}, socket) when is_binary(ref) do
    case Map.get(socket.assigns.panels, ref) do
      %{prompt_id: prompt_id} = panel ->
        # A tab is what a passkey's hop marked (`mark_tab/2`); anything
        # else this page opened is the device's own window.
        unopened = if panel.tab, do: :tab, else: :window

        socket =
          put_panel(socket, ref, panel |> Map.put(:tab, false) |> Map.put(:unopened, unopened))

        {:noreply, to_front(socket, prompt_id)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("prove_passkey", %{"ref" => ref}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case open_panel(socket, ref) do
        {:ok, _panel} -> {:noreply, hop(socket, ref)}
        :none -> {:noreply, socket}
      end
    end)
  end

  # The administrator puts away what the checklist says of the people a
  # restore let in again; it is said no more to them.
  def handle_event("restore_people_put_away", %{"id" => id}, socket) when is_binary(id) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      _put = Sanctum.Pairing.put_away_people(socket.assigns.context, id)
      {:noreply, load_checklist(socket)}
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

  defp enter_credential(socket, prompt, params) do
    socket = assign(socket, :not_arrived, nil)

    case TypedSecrets.open(socket, params, &save_credential(socket, prompt, params, &1)) do
      {:error, {:not_arrived, _secret}} ->
        # The browser sends the form again for a record already confirmed:
        # that proof ends, as it does for any change that is not made.
        held = held_of(socket, prompt.id, :resubmit)
        if held, do: cancel_held(socket, held)
        socket |> drop_prompt_asks(prompt.id) |> assign(error: nil, not_arrived: prompt.id)

      %Phoenix.LiveView.Socket{} = socket ->
        socket
    end
  end

  defp save_credential(socket, %{subject: subject} = prompt, params, typed) do
    secret = typed["secret"]
    destination = destination_params(params)

    cond do
      present(secret) == :blank ->
        assign(socket, :error, "Enter the credential to save it.")

      destination["hosts"] == [] ->
        assign(socket, :error, "Name the host the credential may be sent to.")

      true ->
        # A key of one value, built where every page builds one; what the
        # prompt's form says of its destination and disclosure is laid over.
        args =
          %{name: subject.name, value: secret, hosts: destination["hosts"], field: subject.field}
          |> PrismWeb.VaultKey.create_args()
          |> Map.merge(%{"destination" => destination, "disclose" => disclose_param(params)})

        case layer_call(socket, prompt, :resubmit, "vault.create", args) do
          {:asked, socket} -> socket
          {:done, result, socket} -> dispatched(socket, prompt, result)
        end
    end
  end

  @doc """
  The destination a credential form names (`vault.create`'s
  `destination`): `hosts` from the `destination_hosts` field (comma,
  space or line separated, lower-cased), `scheme` from
  `destination_scheme` (`https` unless `http` is chosen), and `port`,
  `methods` and `paths` only when their fields name them. It is what the
  form submitted, as typed; the vault holds the result to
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
          Ops.call_tool(socket, "canvas.restore", %{"canvas" => reference})
        )

      {:error, :not_offered} ->
        socket
    end
  end

  # The kept version restored is a way back; versions published since the
  # canvas fell back are reported, and nothing is merged.
  defp restored(socket, notice, {:ok, _restored}) do
    report(notice.id, {:confirmed, :kept})
    assign(socket, :notice_error, nil)
  end

  defp restored(socket, _notice, {:error, reason}) do
    case Prima.Refusal.classify(reason).class do
      :conflict ->
        assign(
          socket,
          :notice_error,
          "Your canvas's versions changed since it stopped, so nothing was changed. " <>
            "Try again to load it as it is now."
        )

      _other ->
        assign(socket, :notice_error, Ops.error_message(reason))
    end
  end

  defp dispatched(socket, prompt, {:ok, _result}), do: settle(socket, prompt, :confirmed)

  defp dispatched(socket, prompt, {:error, reason}),
    do: refuse(socket, prompt, reason, Ops.error_message(reason))

  # A prompt the view withdrew, open or waiting, ends unconfirmed and is
  # not reported; the others keep their places.
  defp withdraw(socket, prompt_id) do
    {gone, kept} = Enum.split_with(socket.assigns.queue, &match?(%{id: ^prompt_id}, &1))

    socket =
      Enum.reduce(gone, assign(socket, :queue, kept), fn prompt, socket ->
        drop_prompt_asks(socket, prompt.id, cancel: true)
      end)

    case socket.assigns.current do
      %{id: ^prompt_id} -> socket |> drop_prompt_asks(prompt_id, cancel: true) |> advance()
      _other -> socket
    end
  end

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
        # The record held no longer answers this change: it ends, as a
        # page's does (`settle_held/3`), and the change is asked anew.
        if held, do: cancel_held(socket, held)
        socket = drop_prompt_asks(socket, prompt.id, cancel: true)
        ref = Prima.Confirmation.ref(id)

        entry =
          case pending_entry(socket, ref) do
            {:ok, entry} -> entry
            _unread -> nil
          end

        # The view's CYFR, kept with the change it holds: its end may
        # settle a frame's request where no context is read
        # (`confirmation_ended/3`, from an expiry).
        held = %{
          id: id,
          ref: ref,
          prompt_id: prompt.id,
          repeat: repeat,
          instance: socket.assigns.context.instance
        }

        {:asked, socket |> hold(held, prompt, entry) |> assign(:error, nil)}

      # A repeat the operation refused ends its record, so a proof it
      # did not spend never stays behind confirmed for nobody.
      {:error, reason} = result when is_map(held) and not is_uncertain(reason) ->
        cancel_held(socket, held)
        {:done, result, drop_prompt_asks(socket, prompt.id)}

      result ->
        {:done, result, drop_prompt_asks(socket, prompt.id)}
    end
  end

  # The layer's own change `held`, waiting under the card of `prompt`: its
  # secret and its record's panel here, and with `Askers` what the page
  # needs of it if its connection is lost and it comes back
  # (`take_back/1`).
  defp hold(socket, %{ref: ref} = held, prompt, entry) do
    page = if comes_back?(held.repeat), do: page(socket, {:layer, socket.assigns.id})
    left = remaining_ms(entry && Map.get(entry, :expires_at)) || 0
    :ok = Askers.hold(ref, page, %{held: held, prompt: prompt, entry: entry}, left)

    socket
    |> assign(:held, Map.put(socket.assigns.held, ref, held))
    |> put_panel(ref, %{
      prompt_id: held.prompt_id,
      entry: entry,
      own: true,
      origin: :layer,
      status: :waiting
    })
  end

  # A share and a re-enable are whole here. A typed value is gone with the
  # form that held it, and a frame's request ends with its frame.
  defp comes_back?({kind, _of}), do: kind == :share_create
  defp comes_back?({:restore_reenable, _operation, _id}), do: true
  defp comes_back?(_repeat), do: false

  # The layer's own changes that waited as the page lost its connection,
  # once, as it comes back: each card where it stood, before the read of
  # what waits would draw its record as another client's. One confirmed
  # meanwhile is made once the page has read what it needs (`confirmed`).
  defp come_back(%{assigns: %{back: true}} = socket), do: socket

  defp come_back(socket),
    do: if(connected?(socket), do: socket |> assign(:back, true) |> take_back(), else: socket)

  defp take_back(socket) do
    socket
    |> page({:layer, socket.assigns.id})
    |> Askers.take_back()
    |> Enum.reduce(socket, fn {ref, asked}, socket ->
      case pending_entry(socket, ref) do
        {:error, :not_pending} ->
          Askers.let_go(ref)
          socket

        read ->
          entry = with({:ok, entry} <- read, do: entry, else: (_unread -> asked.entry))

          if confirmed?(entry),
            do: send_update(__MODULE__, id: socket.assigns.id, confirmed: ref)

          socket
          |> hold(asked.held, asked.prompt, entry)
          |> reenabling(asked)
          |> draw(asked.prompt)
      end
    end)
  end

  defp reenabling(socket, %{
         prompt: %{id: id},
         held: %{repeat: {:restore_reenable, _, _} = repeat}
       }),
       do: assign(socket, :reenabling, Map.put(socket.assigns.reenabling, id, repeat))

  defp reenabling(socket, _asked), do: socket

  defp confirmed?(entry), do: is_map(entry) and Map.get(entry, :state) == "confirmed"

  defp cancel_held(socket, %{ref: ref}) do
    _cancelled = Ops.call_tool(socket.assigns.context, "confirmation.cancel", %{"ref" => ref})
    :ok
  end

  # Whether a share the sheet of `prompt_id` sent waits for its proof: the
  # layer holds its change.
  defp sharing?(held, prompt_id),
    do:
      Enum.any?(
        Map.values(held),
        &match?(%{prompt_id: ^prompt_id, repeat: {:share_create, _args}}, &1)
      )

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

      # A card put away while its proof waited is drawn again to finish:
      # the proof given elsewhere was the person's moment to choose it.
      %{prompt_id: prompt_id, repeat: repeat} ->
        socket = to_front(socket, prompt_id)

        case socket.assigns.current do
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

      _gone ->
        socket
    end
  end

  # Let go of every secret and panel `prompt_id` holds; `cancel: true`
  # also cancels a request still waiting for its proof.
  defp drop_prompt_asks(socket, prompt_id, opts \\ []) do
    if Keyword.get(opts, :cancel, false) do
      for {ref, %{prompt_id: ^prompt_id}} <- socket.assigns.held, waiting?(socket, ref) do
        Ops.call_tool(socket.assigns.context, "confirmation.cancel", %{"ref" => ref})
      end
    end

    forget(socket, prompt_id)
  end

  # Let go of every secret and panel `prompt_id` holds, reading nothing.
  defp forget(socket, prompt_id) do
    {gone, held} =
      Map.split_with(socket.assigns.held, fn {_ref, held} -> held.prompt_id == prompt_id end)

    Enum.each(Map.keys(gone), &Askers.let_go/1)

    panels =
      Map.reject(socket.assigns.panels, fn {_ref, panel} -> panel.prompt_id == prompt_id end)

    assign(socket, held: held, panels: panels)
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

    socket
    |> drop_prompt_asks(id)
    |> forget_reenable(id)
    |> advance()
  end

  # Saying no to a record still waiting for its proof cancels it,
  # whichever client of the person's asked for it.
  defp end_record(socket, prompt) do
    case panel_of(socket.assigns.panels, prompt) do
      {_ref, %{origin: :layer}} ->
        drop_prompt_asks(socket, prompt.id, cancel: true)

      {ref, panel} ->
        if panel.status in [:pending, :waiting],
          do: Ops.call_tool(socket.assigns.context, "confirmation.cancel", %{"ref" => ref})

        socket |> clear_forms(panel) |> drop_panel(ref)

      nil ->
        socket
    end
  end

  # Whether a card asks something that still waits, which × puts away
  # rather than ends: a question; a schedule's answer; any card whose record waits for its
  # proof; a frame's request not yet decided.
  #
  # A credential entry is the one exception: the value the person typed
  # lives only in the browser's form, which a card put away no longer
  # draws, and its record cannot complete without it. Its × cancels it as
  # its left button does: the value is dropped, the record cancelled and
  # the frame told nothing was saved.
  defp waits?(_panels, %{kind: kind}) when kind in [:question, :schedule_answer], do: true
  defp waits?(_panels, %{kind: :credential_entry}), do: false

  defp waits?(panels, prompt) do
    case panel_of(panels, prompt) do
      {_ref, %{status: status}} -> status in [:pending, :waiting]
      nil -> asked_by_frame?(prompt)
    end
  end

  defp asked_by_frame?(%{kind: :request, subject: subject}), do: not request_ended?(subject)

  defp asked_by_frame?(_prompt), do: false

  # A frame's request that ran: refused, or done and saying what it did.
  defp request_ended?(subject),
    do: Map.has_key?(subject, :refused) or Map.has_key?(subject, :done)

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
  # still wait, and those the tab handed here that no read has drawn yet
  # (a read that failed draws nothing): the root carries them
  # (`data-away`) for the hook to keep for the tab, so a ref no longer
  # waiting leaves the tab's set.
  defp away_refs(queue, panels, tab) do
    queue
    |> Enum.filter(&(away?(&1) and waits?(panels, &1)))
    |> Enum.flat_map(&List.wrap(record_ref(panels, &1)))
    |> Enum.concat(Enum.sort(tab.away))
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  # The record a card asks about: a question's or an answer's own, or the confirmation a
  # card waits on. A frame's request that waits on no record yet
  # has none, and ends with its page.
  defp record_ref(_panels, %{kind: kind, subject: %{ref: ref}})
       when kind in [:question, :schedule_answer],
       do: ref

  defp record_ref(panels, prompt) do
    case panel_of(panels, prompt) do
      {ref, _panel} -> ref
      nil -> nil
    end
  end

  # A page change, reload or reconnect starts a new layer, which draws
  # again what waits. What the tab put away is applied to each card as it
  # is drawn (`from_tab/2`), those held now and those a later read draws:
  # put away again, deciding nothing, and drawn only by the press
  # of the dock's count.
  defp hold_away(socket, refs) do
    socket = assign(socket, :tab, %{away: refs})

    socket =
      case socket.assigns.waiting do
        %MapSet{} = waiting -> forget_unwaited(socket, waiting)
        nil -> socket
      end

    {queue, socket} =
      Enum.map_reduce(socket.assigns.queue, socket, fn prompt, socket ->
        {socket, prompt} = from_tab(socket, prompt)
        {prompt, socket}
      end)

    socket = assign(socket, :queue, queue)

    case socket.assigns.current do
      %{} = current ->
        {socket, current} = from_tab(socket, current)

        if away?(current),
          do: put_away(socket, current),
          else: assign(socket, :current, current)

      nil ->
        socket
    end
  end

  # A card as the tab kept it, applied once: put away while its record
  # waits.
  defp from_tab(socket, prompt) do
    %{away: away} = socket.assigns.tab
    panels = socket.assigns.panels

    case record_ref(panels, prompt) do
      nil ->
        {socket, prompt}

      ref ->
        prompt =
          if MapSet.member?(away, ref) and waits?(panels, prompt),
            do: Map.put(prompt, :away, true),
            else: prompt

        {assign(socket, :tab, %{away: MapSet.delete(away, ref)}), prompt}
    end
  end

  # The cards put away here come back, behind any card shown, while what
  # they ask still waits; one whose record ended meanwhile, which it was
  # told already, goes. What the tab put away and no read drew yet is no
  # longer put away. A listening layer then reads what waits again
  # (`refresh/1`), drawing what no card here holds.
  defp bring_back(socket) do
    socket = assign(socket, :tab, %{away: MapSet.new()})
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
      {_ref, %{origin: origin}} when origin in [:stream, :left] -> false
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
    case Ops.call_tool(socket, "confirmation.request", %{"ref" => ref}) do
      {:ok, %{url: url}} when is_binary(url) ->
        socket
        |> assign(:error, nil)
        |> mark_tab(ref)
        |> push_layer("system_layer:hop", %{url: url, ref: ref})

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
    case layer_call(socket, prompt, {:share_create, args}, "share.create", args) do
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
  # decides nothing there.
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

    case layer_call(socket, prompt, :request, subject.operation, subject.args, ctx) do
      {:asked, socket} ->
        socket

      {:done, result, socket} ->
        _settled = settle_request(socket.assigns.context.instance, subject, :resolved)
        request_ran(socket, prompt, result)
    end
  end

  # A success the operation's owner describes (`Sanctum.Catalog.receipt/4`)
  # stays on the card, saying what was done, until the person closes it;
  # the frame is told it was approved, and nothing more. One it describes
  # but whose receipt cannot be read says so, never an empty Done. The
  # card keeps what its owner keeps to identify the act (`kept`), never the
  # act's answer or a receipt of its own: it draws the owner's latest
  # reading, read again when the owner says something moved and whenever
  # its listener is made or renewed (`receipt_stale/1`).
  defp request_ran(socket, %{subject: subject} = prompt, {:ok, result}) do
    case Sanctum.Catalog.receipt(
           socket.assigns.context,
           subject.operation,
           subject.args,
           result
         ) do
      :none ->
        settle(socket, prompt, :confirmed)

      {:ok, %{kept: kept}} = receipt ->
        report(prompt.id, :confirmed)
        receipt_shown(socket, put_in(prompt.subject[:kept], kept), receipt)

      {:error, _unread} = receipt ->
        report(prompt.id, :confirmed)
        receipt_shown(socket, prompt, receipt)
    end
  end

  defp request_ran(socket, prompt, {:error, reason}) do
    socket
    |> assign(:current, put_in(prompt.subject[:refused], true))
    |> refuse(prompt, reason, Ops.error_message(reason))
  end

  defp receipt_shown(socket, prompt, {:ok, %{details: details}}),
    do: socket |> assign(:current, put_in(prompt.subject[:done], details)) |> assign(:error, nil)

  defp receipt_shown(socket, prompt, {:error, reason}) do
    socket
    |> assign(:current, put_in(prompt.subject[:done], %{}))
    |> assign(:error, Ops.error_message(reason))
  end

  # The card on top that says what its act did reads its owner's receipt
  # of that act again, by what the owner keeps of it; nothing else moves.
  defp receipt_stale(
         %{assigns: %{current: %{kind: :request, subject: %{kept: kept} = subject} = prompt}} =
           socket
       ) do
    case Sanctum.Catalog.receipt(socket.assigns.context, subject.operation, subject.args, kept) do
      :none -> socket
      receipt -> receipt_shown(socket, prompt, receipt)
    end
  end

  defp receipt_stale(socket), do: socket

  # The layer's own change that waited for a fresh confirmation lets go of
  # its secret once the confirmation ended unproven (`kind`: cancelled,
  # voided or expired). A frame's request waiting on it ends with it,
  # cancelled: settled at its registry, where the approval left it
  # waiting, and reported once, since the secret is let go here once.
  defp confirmation_ended(socket, ref, kind) do
    {held, kept} = Map.pop(socket.assigns.held, ref)
    Askers.let_go(ref)
    socket = assign(socket, :held, kept)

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

  # The answer the person chose, an allow or the card's no, as the layer's
  # own change: answered, the card goes; a fresh confirmation it needs is
  # drawn in the card, which repeats the same answer once it is given
  # (`repeat_held/2`). Any refusal, whatever its cause, is said on the
  # card, which then reads the question again from the store and offers
  # only what the store would take now (`read_questions/3`): a question
  # no longer waiting leaves its card saying so, offering nothing, until
  # the person closes it. The card keeps only what the person selected
  # and the read still offers.
  defp question_answer(socket, prompt, answer) do
    allow? = answer["effect"] == "allow"
    entry = if allow?, do: Question.entry_arg(prompt)

    args =
      Prima.MapUtil.put_present(
        %{"ref" => prompt.subject.ref, "answer" => answer},
        "entry",
        entry
      )

    case layer_call(socket, prompt, {:question_answer, answer}, "question.answer", args) do
      {:asked, socket} ->
        socket

      {:done, {:ok, _answered}, socket} ->
        cond do
          allow? -> report(prompt.id, :confirmed)
          reports?(socket, prompt) -> report(prompt.id, :dismissed)
          true -> :ok
        end

        socket |> answered_here(prompt.id) |> remove_prompt(prompt.id)

      {:done, {:error, reason}, socket} ->
        socket
        |> question_refused(prompt.id, reason)
        |> read_questions(%{"ref" => prompt.subject.ref}, refused: prompt.id)
    end
  end

  # A refusal is said on its own card, kept by the card's id wherever it
  # stands, shown or waiting behind another's confirmation, as an ended
  # confirmation's words are (`confirmation_ended/3`). An answer that
  # lasts refused because no installed version asks for the permission in
  # these words would be refused again: from then on the card offers only
  # the answers given once, and says so as it stands (`Question.said/1`).
  defp question_refused(socket, id, %Prima.Refusal{reason: :removed}) do
    update_prompt(socket, id, fn prompt ->
      prompt
      |> Map.delete(:said)
      |> Map.put(:choice, Map.put(Question.choice(prompt), :once_only, true))
    end)
  end

  defp question_refused(socket, id, reason),
    do: update_prompt(socket, id, &Map.put(&1, :said, Ops.error_message(reason)))

  # ---------------------------------------------------------------------------
  # The restore checklist
  # ---------------------------------------------------------------------------

  # Read once per page by a layer that listens, for a person who can
  # confirm, and again after each re-enable, refused or not. A layer that does not listen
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

  defp checklist_stale(%{assigns: %{restore_checklist: %{}}} = socket),
    do: socket |> load_checklist() |> done_elsewhere()

  defp checklist_stale(socket), do: socket

  # A re-enable still asked here whose item another screen re-enabled
  # meanwhile: its record is withdrawn and its prompt closes with its row,
  # and the checklist says it was done already.
  defp done_elsewhere(socket) do
    Enum.reduce(socket.assigns.reenabling, socket, fn
      {prompt_id, {:restore_reenable, operation, id}}, socket ->
        if left?(socket, operation, id) and running?(socket, operation, id) do
          socket
          |> drop_prompt_asks(prompt_id, cancel: true)
          |> forget_reenable(prompt_id)
          |> close_prompt(prompt_id)
          |> assign(:restore_notice, RestoreChecklist.done_already(operation))
        else
          socket
        end

      _other, socket ->
        socket
    end)
  end

  defp left?(socket, operation, id),
    do:
      RestoreChecklist.request(
        socket.assigns.restore_checklist,
        operation,
        id,
        context_athanor(socket)
      ) == :error

  # Whether the item `id` runs now, read as its owner lists it: not revoked
  # and not suspended, re-enabled on another screen.
  defp running?(socket, "key.reenable", id),
    do: listed_running?(Ops.call_tool(socket, "key.list", %{}), :keys, id)

  defp running?(socket, "webhook.reenable", id),
    do: listed_running?(Ops.call_tool(socket, "webhook.list", %{}), :webhooks, id)

  defp listed_running?({:ok, %{} = answer}, list, id),
    do: Enum.any?(Map.get(answer, list, []), &(&1[:id] == id and &1[:suspended] == false))

  defp listed_running?(_unread, _list, _id), do: false

  # Each athanor the checklist's items sit in, and the page's own, by its
  # route and the name the person knows it by: where an item is
  # re-enabled or rotated.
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

          {:error, %Prima.Refusal{reason: :not_suspended}} ->
            socket
            |> load_checklist()
            |> assign(:restore_notice, RestoreChecklist.done_already(operation))

          {:error, reason} ->
            socket |> load_checklist() |> assign(:restore_error, Ops.error_message(reason))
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
        |> hold(held, prompt, entry)
        |> reenabling(%{prompt: prompt, held: held})
        |> place(prompt)

      {:error, :invalid_prompt} ->
        Ops.call_tool(socket, "confirmation.cancel", %{"ref" => ref})

        assign(
          socket,
          :restore_error,
          "The confirmation it needs could not be shown here, so it was withdrawn. " <>
            "Nothing was changed."
        )
    end
  end

  # The confirmed record's change, made again once with its secret. A
  # re-enable done closes its prompt; one refused shows the refusal in the
  # prompt, which the person closes. Either way the checklist is read
  # again: it may have been done on another screen.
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

          {:done, {:error, %Prima.Refusal{reason: :not_suspended}}, socket} ->
            socket
            |> forget_reenable(prompt.id)
            |> advance()
            |> load_checklist()
            |> assign(:restore_notice, RestoreChecklist.done_already(operation))

          {:done, {:error, reason}, socket} ->
            socket |> load_checklist() |> assign(:error, Ops.error_message(reason))
        end

      :error ->
        for {ref, %{prompt_id: prompt_id}} <- socket.assigns.held, prompt_id == prompt.id do
          Ops.call_tool(socket, "confirmation.cancel", %{"ref" => ref})
        end

        # Done on another screen before this yes: said so, the prompt
        # closed; anything else that took the row withdraws the approval.
        if running?(socket, operation, id) do
          socket
          |> drop_prompt_asks(prompt.id)
          |> forget_reenable(prompt.id)
          |> advance()
          |> load_checklist()
          |> assign(:restore_notice, RestoreChecklist.done_already(operation))
        else
          socket
          |> drop_prompt_asks(prompt.id)
          |> assign(
            :error,
            "This page no longer lists it, so its approval was withdrawn. Nothing was changed."
          )
        end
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

  # The prompt drawn: the open one, or none while the layer is covered. An
  # app keeps running under a page and its bridge forwards a verb without
  # the person's input, so no prompt of the desktop's stands modal over the
  # page's own asks.
  defp shown(%{covered: true}), do: nil
  defp shown(%{current: current}), do: current

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    # The prompt drawn, `shown`: the open one, or none while the layer is
    # covered, when it keeps its
    # place and state and is drawn again as it stands. Derived on every
    # render from `covered` and `current` together, so the browser sees the
    # dialog open again once the layer is uncovered, though `current`
    # itself never moved.
    shown = shown(assigns)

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
    act = shown && act(shown, panel, may, proves and not assigns.older_app, shell)

    assigns =
      assign(assigns,
        shown: shown,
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
        away: away_refs(assigns.queue, assigns.panels, assigns.tab),
        said: shown && Question.said(shown),
        focus: context_athanor(%{assigns: assigns})
      )

    ~H"""
    <div
      id={@id}
      phx-hook="SystemLayer"
      class="contents"
      data-open={to_string(not is_nil(@shown))}
      data-prompt-id={@shown && @shown.id}
      data-record={@shown && record_ref(@panels, @shown)}
      data-listens={shows_others?(%{assigns: assigns}) && "true"}
      data-acts={@acts}
      data-away={@away}
    >
      <dialog
        id={"#{@id}-dialog"}
        phx-mounted={JS.ignore_attributes(["open"])}
        role="dialog"
        aria-modal="true"
        aria-labelledby={"#{@id}-title"}
        aria-describedby={@shown && described_by(@shown, @id)}
        class="system-card m-auto w-full bg-transparent text-text-primary backdrop:bg-scrim/35"
      >
        <%!-- Aqua looks on while somebody's work asks for leave, and never
              while the person gives their authority. --%>
        <.peek :if={@shown && @shown.kind == :question} />
        <div
          :if={@shown}
          class={
            [
              "relative scroll-pb-[calc(var(--card-foot)+4rem)] space-y-4 overflow-y-auto rounded-2xl bg-surface-raised px-5 pt-4 shadow-xl sm:px-7",
              # How tall the card's foot is, which a question's answers stand
              # on: its button, and the line of what waits.
              if(@next == [], do: "[--card-foot:4.5rem]", else: "[--card-foot:6.75rem]"),
              # A question leaves Aqua room over its edge, above and, the card
              # being centred, below.
              if(@shown.kind == :question,
                do: "max-h-[calc(100dvh-9.75rem)]",
                else: "max-h-[calc(100dvh-8rem)]"
              )
            ]
          }
          data-kind={@shown.kind}
        >
          <p class="flex min-h-11 items-center gap-2.5 text-note font-semibold text-text-secondary">
            <.icon name="shield" /> CYFR
          </p>
          <h2
            id={"#{@id}-title"}
            tabindex={if @shown.kind == :question, do: "-1"}
            data-focus-first={@shown.kind == :question}
            class={
              if @shown.kind == :question,
                # A sentence of up to some four hundred characters, which a
                # phone holds above the choices; a name is one word as long
                # as the line at most.
                do:
                  "min-w-0 text-heading font-normal [overflow-wrap:anywhere] focus-visible:outline-none",
                # A title names what it asks about, a long name wrapping
                # within the card rather than widening it.
                else: "min-w-0 text-title font-bold text-balance [overflow-wrap:anywhere]"
            }
          >
            <%= cond do %>
              <% @shown.kind == :question -> %>
                <Question.headline subject={@shown.subject} />
              <% @shown.kind == :ask and @shown.subject[:made_at] != nil -> %>
                {String.trim_trailing(title(@shown), "?")} made
                <.local_time at={@shown.subject.made_at} clock />?
              <% true -> %>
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
            class="icon-button absolute top-4 right-3 sm:right-5"
          >
            <.icon name="close" />
          </button>
          <%!-- A question's card says what it asks in its heading alone, as
              does an ask whose title says it all. --%>
          <p
            :if={@shown.kind != :question and sentence(@shown) != nil}
            id={"#{@id}-description"}
            class="-mt-2 text-read text-text-secondary"
          >
            {sentence(@shown)}
          </p>

          <.standing prompt={@shown} may={@may} />

          <.body
            prompt={@shown}
            may={@may}
            myself={@myself}
            id={@id}
            context={assigns[:context]}
            sharing={sharing?(@held, @shown.id)}
            not_arrived={@not_arrived}
          />

          <.record
            :if={@panel}
            panel={@panel}
            kind={@shown.kind}
            id={@id}
            older_app={@older_app}
          />

          <p
            :if={@error}
            role="alert"
            class="rounded-lg bg-error-surface px-4 py-3 text-note text-status-error"
          >
            <span class="font-semibold">Not done:</span> {@error}
          </p>

          <p
            :if={@said}
            role="alert"
            class="rounded-lg bg-error-surface px-4 py-3 text-note text-status-error"
            data-test="question-said"
          >
            {@said}
          </p>

          <Question.choices
            :if={@offered != []}
            id={@id}
            prompt={@shown}
            offered={@offered}
            myself={@myself}
          />

          <%!-- The card's foot stays while the rest scrolls under it, so its
              no is in view however much the card shows. --%>
          <div
            class={[
              "sticky bottom-0 space-y-4 bg-surface-raised pt-1 pb-6",
              "before:pointer-events-none before:absolute before:inset-x-0 before:bottom-full before:h-4",
              "before:bg-linear-to-t before:from-surface-raised before:to-transparent"
            ]}
            data-test="prompt-foot"
          >
            <.footer
              prompt={@shown}
              no={@no}
              act={@act}
              panel={@panel}
              myself={@myself}
              id={@id}
            />

            <p :if={@next != []} class="text-label text-text-secondary">
              {waiting(@next)}
            </p>
          </div>
        </div>
      </dialog>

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
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :notice, :map, required: true
  attr :error, :string, default: nil
  attr :myself, :any, required: true

  # The fallback's notice, which the browser opens above the dock at the
  # press of its button there (`#canvas-notice`), and closes at a press
  # away, the button or Escape.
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
      popover
      role="group"
      aria-label="Your canvas"
      data-test="fallback-notice"
      data-notice-id={@notice.id}
      data-reason={@notice.fallback.reason}
      class="pointer-events-auto fixed inset-auto right-2 bottom-[var(--canvas-foot)] m-0 w-max max-w-[min(22rem,calc(100vw-1rem))] rounded-2xl bg-surface-raised p-5 text-note text-text-primary shadow-xl"
    >
      <p :if={is_nil(@error)}>{@sentence}</p>
      <p :if={@error} role="alert" class="text-status-error">{@error}</p>
      <div class="mt-3 flex flex-wrap gap-2">
        <button
          :for={offered <- @offers}
          type="button"
          phx-click="notice_choose"
          phx-target={@myself}
          phx-value-id={@notice.id}
          phx-value-offer={offered.offer}
          data-offer={offered.offer}
          class={button_class("secondary")}
        >
          {offer_label(offered)}
        </button>
      </div>
    </div>
    """
  end

  defp fallback_sentence(:not_ready), do: "Your canvas did not start."
  defp fallback_sentence(:not_validated), do: "Your canvas's new version could not be used."
  defp fallback_sentence(:gone), do: "Your canvas stopped."

  defp standard_sentence(:showing), do: "Showing the standard one."

  defp standard_sentence(:none), do: "The standard one cannot be opened."

  attr :prompt, :map, required: true
  attr :may, :boolean, required: true

  # Said only where the control is hidden: a client with no person behind
  # it cannot give a proof, and the person confirms from a signed-in browser.
  defp standing(%{prompt: %{action: nil}} = assigns), do: ~H""
  defp standing(%{may: true} = assigns), do: ~H""

  defp standing(assigns) do
    ~H"""
    <p class="text-note" data-standing="none">
      This client has no person behind it, so it cannot confirm this. Confirm it from a
      signed-in browser.
    </p>
    """
  end

  attr :prompt, :map, required: true
  attr :may, :boolean, required: true
  attr :myself, :any, required: true
  attr :id, :string, required: true
  attr :context, :any, default: nil
  attr :sharing, :boolean, default: false
  attr :not_arrived, :string, default: nil

  # What the form holds is the browser's: kept as typed across every
  # update, so the value can be submitted again once its record is
  # confirmed, and gone with the prompt. The form draws one thing itself,
  # under the secret: that it did not arrive.
  defp body(%{prompt: %{kind: :credential_entry}} = assigns) do
    ~H"""
    <form
      id={"#{@id}-credential"}
      phx-submit="enter_credential"
      phx-target={@myself}
      class="space-y-2"
    >
      <div id={"#{@id}-credential-#{@prompt.id}"} phx-update="ignore" class="space-y-2">
        <input type="hidden" name="prompt_id" value={@prompt.id} />
        <label for={"#{@id}-secret"} class="block text-note font-semibold">
          {@prompt.subject.field} for {@prompt.subject.name}
        </label>
        <.secret_field
          id={"#{@id}-secret"}
          field="secret"
          required
          data-test="credential-secret"
          class="font-mono"
        />
      </div>
      <.field_refusal :if={@not_arrived == @prompt.id} id={"#{@id}-secret-refusal"}>
        {TypedSecrets.not_arrived()}
      </.field_refusal>
      <div id={"#{@id}-destination-#{@prompt.id}"} phx-update="ignore" class="space-y-2">
        <fieldset class="space-y-2" data-test="credential-destination">
          <legend class="text-note font-semibold">Where it may be sent</legend>
          <label for={"#{@id}-destination-hosts"} class="block text-label text-text-secondary">
            Hosts (for example api.example.com, or *.example.com)
          </label>
          <input
            id={"#{@id}-destination-hosts"}
            name="destination_hosts"
            type="text"
            autocomplete="off"
            required
            data-test="credential-destination-hosts"
            class={["w-full font-mono", field_class()]}
          />
          <div class="grid grid-cols-2 gap-2">
            <div>
              <label for={"#{@id}-destination-scheme"} class="block text-label text-text-secondary">
                Scheme
              </label>
              <select
                id={"#{@id}-destination-scheme"}
                name="destination_scheme"
                class={["w-full", field_class()]}
              >
                <option value="https">https</option>
                <option value="http">http</option>
              </select>
            </div>
            <div>
              <label for={"#{@id}-destination-port"} class="block text-label text-text-secondary">
                Port (optional)
              </label>
              <input
                id={"#{@id}-destination-port"}
                name="destination_port"
                type="text"
                inputmode="numeric"
                autocomplete="off"
                class={["w-full font-mono", field_class()]}
              />
            </div>
          </div>
          <label for={"#{@id}-destination-methods"} class="block text-label text-text-secondary">
            Methods (optional, for example GET POST)
          </label>
          <input
            id={"#{@id}-destination-methods"}
            name="destination_methods"
            type="text"
            autocomplete="off"
            class={["w-full font-mono", field_class()]}
          />
          <label for={"#{@id}-destination-paths"} class="block text-label text-text-secondary">
            Path prefixes (optional, for example /v1/)
          </label>
          <input
            id={"#{@id}-destination-paths"}
            name="destination_paths"
            type="text"
            autocomplete="off"
            class={["w-full font-mono", field_class()]}
          />
        </fieldset>
        <label class="flex items-start gap-2 text-note">
          <input
            type="checkbox"
            name="disclose"
            value="true"
            data-test="credential-disclose"
            class="mt-1"
          />
          <span>
            Let reagents read the value itself. Left off, the value is never handed
            over: CYFR attaches it to requests bound for the entry's destination, and a request
            for the value itself is refused.
          </span>
        </label>
      </div>
    </form>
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
      sharing={@sharing}
    />
    """
  end

  # The details a card draws open, never under Details: who a share
  # reaches, everyone on this CYFR or its chat, a move of its audience
  # (the change, from whom and to whom: `Sanctum.Shares.change_details/1`),
  # what a sign-in app's change does to its stored secret
  # (`Sanctum.ProviderCredentials.set_change/4`), a share's "Before you
  # share" lines, a removal's What goes list (`consequences`), and which
  # parts a program's change moves (`changes`), and what a webhook runs and
  # is given (`Sanctum.Webhook.creation/1`). Details
  # holds the rest, a long list among them. Each part reads in the
  # preview's order.
  @open_details ~w(audience chat direction from to stored warnings consequences changes runs given)

  # A credential's binding is read before it is confirmed too, never under
  # Details: where its material may be sent, what it is stored as and
  # whether reagents may read it (`Sanctum.Vault.create_details/3`), an
  # account's provider (`Sanctum.Vault.OAuth.account_details/3`), and
  # for a change of destination each part with what it was
  # (`Sanctum.Vault.rebind_details/2`). The names are the vault's own, so
  # only its operations open them: a program's hosts and a file offer's
  # paths stay where their cards put them.
  @binding_details ~w(provider refresh_address sign_in_address sign_in_extras scopes) ++
                     Enum.flat_map(
                       ~w(hosts scheme port methods paths field_names disclosed),
                       &[&1, &1 <> "_before"]
                     )

  # A frame's request: CYFR's preview of the call that runs, every value
  # it binds open, the values its operation's owner bound first
  # (`Sanctum.Catalog.describe/3`), and under Details the frame that asked
  # by its listing's name and reference; an operation that declares no
  # words says so in one plain line over its values. Once it ran, what
  # its owner says it did, each by its label.
  defp body(%{prompt: %{kind: :request, subject: %{done: done}}} = assigns) do
    labels = Prima.Operation.labelled(words_of(assigns.prompt), Map.keys(done))
    assigns = assign(assigns, receipt: for({name, label} <- labels, do: {label, done[name]}))

    ~H"""
    <section data-test="request-done" data-operation={@prompt.subject.operation}>
      <p class="text-note font-medium">Done</p>
      <dl class="mt-1 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-note" data-test="request-receipt">
        <%= for {label, value} <- @receipt do %>
          <dt class="text-text-secondary">{label}</dt>
          <dd class="[overflow-wrap:anywhere]"><.lines value={value} /></dd>
        <% end %>
      </dl>
    </section>
    """
  end

  # The owner's details are drawn beside the preview's, never carried in
  # it: a preview holds text alone (`Prima.Confirmation.Preview`). Their
  # labels are the operation's own, as a stored preview's are, what the
  # owner bound read first.
  defp body(%{prompt: %{kind: :request, subject: subject}} = assigns) do
    bound = Map.get(subject, :bound, [])
    described = Map.get(subject, :described, %{})
    details = Map.merge(subject.preview["details"] || %{}, described)
    words = words_of(assigns.prompt)

    {first, others} =
      words
      |> Prima.Operation.labelled(Map.keys(details))
      |> Enum.split_with(fn {name, _label} -> name in bound end)

    preview =
      Map.merge(subject.preview, %{
        "details" => details,
        "labels" => for({name, label} <- first ++ others, do: [name, label])
      })

    assigns = assign(assigns, open: Map.keys(details), words: words, preview: preview)

    ~H"""
    <section data-test="request" data-operation={@prompt.subject.operation}>
      <p :if={is_nil(@words)} class="text-note" data-test="request-unworded">
        <bdi>{@prompt.subject.asker.name}</bdi>
        asks for {@prompt.subject.operation} with these values.
      </p>
      <.facts
        preview={@preview}
        words={words_of(@prompt)}
        id={"#{@id}-#{@prompt.id}"}
        test="request-preview"
        asker={@prompt.subject.asker}
        open={@open}
      />
    </section>
    """
  end

  # A reagent's question: CYFR's frame around the reagent's words.
  defp body(%{prompt: %{kind: :question}} = assigns) do
    ~H"""
    <Question.card prompt={@prompt} />
    <Question.entries id={@id} prompt={@prompt} myself={@myself} />
    """
  end

  # What a schedule's run answered: text from outside, never read as
  # markup, in a border of its own that scrolls while the card stays.
  defp body(%{prompt: %{kind: :schedule_answer}} = assigns) do
    ~H"""
    <section class="space-y-2" data-test="schedule-answer" data-ended={@prompt.subject.ended}>
      <p class="text-note text-text-secondary">
        {how_ended(@prompt.subject.ended)} <.local_time at={@prompt.subject.at} />
      </p>
      <div
        id={"#{@id}-#{@prompt.id}-text"}
        role="region"
        aria-label={
          if @prompt.subject.ended == "answer", do: "What it answered", else: "What it said"
        }
        tabindex="0"
        class="max-h-[50dvh] overflow-auto rounded-lg border border-border-default px-4 py-3 text-read whitespace-pre-wrap [overflow-wrap:anywhere]"
        data-test="schedule-answer-text"
        phx-no-format
      >{@prompt.subject.text}</div>
    </section>
    """
  end

  # What a page's ask lists beside its title, as a request's facts are drawn.
  defp body(%{prompt: %{kind: :ask, subject: %{lines: _lines}}} = assigns) do
    ~H"""
    <section
      id={"#{@id}-lines"}
      class="text-read [overflow-wrap:anywhere]"
      data-test="ask-lines"
    >
      <.lines value={@prompt.subject.lines} />
    </section>
    """
  end

  defp body(assigns), do: ~H""

  defp how_ended("error"), do: "Answered with an error"
  defp how_ended("failed"), do: "Gave no answer, due"
  defp how_ended(_answered), do: "Answered"

  # The details a card of `preview` draws open, where its caller names none.
  defp open_details(%{"operation" => "vault." <> _action}), do: @open_details ++ @binding_details
  defp open_details(_preview), do: @open_details

  attr :preview, :map, required: true
  attr :words, :map, default: nil
  attr :asker, :map, default: nil
  attr :asked_by, :string, default: nil
  attr :id, :string, required: true
  attr :test, :string, required: true
  attr :open, :list, default: nil

  # A change as CYFR stored or built it: the facts its approval binds
  # open (what it concerns, where, a share's chat and its warnings, and
  # what goes with a removal, as its owner lists it), and under Details each
  # other detail, every one by the label and in the order the preview gives
  # it, the operation's name only when it
  # declares no words, and the frame that asked. Details is closed as each
  # card opens and left as the person sets it: a share's confirm is the
  # share, so who it reaches and its warnings are read before the passkey.
  defp facts(assigns) do
    assigns = assign(assigns, :open, assigns.open || open_details(assigns.preview))

    {open, closed} =
      Enum.split_with(drawn(assigns.preview), fn {name, _fact} -> name in assigns.open end)

    assigns =
      assign(assigns,
        open: for({_name, fact} <- open, do: fact),
        details: for({_name, fact} <- closed, do: fact)
      )

    ~H"""
    <div class="space-y-2" data-test={@test}>
      <dl
        class="grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 rounded-lg bg-surface-base px-4 py-3.5 text-note"
        data-test="confirmation-facts"
      >
        <dt :if={@preview["resource"]} class="text-text-secondary">Concerning</dt>
        <dd :if={@preview["resource"]} class="[overflow-wrap:anywhere]">
          <bdi class="whitespace-pre-wrap">{@preview["resource"]}</bdi>
        </dd>
        <dt class="text-text-secondary">In</dt>
        <dd class="[overflow-wrap:anywhere]">
          <bdi>{@preview["athanor"]}</bdi> at <bdi>{@preview["home"]}</bdi>
        </dd>
        <dt :if={@asked_by} class="text-text-secondary">Asked by</dt>
        <dd :if={@asked_by} class="[overflow-wrap:anywhere]" data-test="confirmation-asker">
          {@asked_by}
        </dd>
        <%= for {label, value} <- @open do %>
          <dt class="text-text-secondary">{label}</dt>
          <dd class="[overflow-wrap:anywhere]"><.lines value={value} /></dd>
        <% end %>
      </dl>
      <details
        :if={@details != [] or is_nil(@words) or @asker}
        id={"#{@id}-details"}
        phx-mounted={JS.ignore_attributes(["open"])}
        data-test="prompt-details"
      >
        <summary class="cursor-pointer rounded-md py-1 text-note text-text-secondary hover:text-text-primary">
          Details
        </summary>
        <dl class="mt-1 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-note">
          <dt :if={is_nil(@words)} class="text-text-secondary">Change</dt>
          <dd :if={is_nil(@words)} class="font-mono">{@preview["operation"]}</dd>
          <%= for {label, value} <- @details do %>
            <dt class="text-text-secondary">{label}</dt>
            <dd class="[overflow-wrap:anywhere]"><.lines value={value} /></dd>
          <% end %>
          <dt :if={@asker} class="text-text-secondary">Asked by</dt>
          <dd :if={@asker} class="[overflow-wrap:anywhere]" data-test="request-asker">
            <bdi>{@asker.name}</bdi> (<bdi>{@asker.ref}</bdi>)
          </dd>
        </dl>
      </details>
    </div>
    """
  end

  attr :value, :any, required: true

  # A value as it is, a line each: text in an isolated element that keeps
  # its white space; what someone said, under its author's name and set apart
  # by an edge along it, so nothing written in it passes for another's line;
  # and a file's name isolated alone, its size or its delivery written beside
  # it in the card's own words (a `line` of `Sanctum.Catalog`'s `detail`), so
  # no name's direction reorders them.
  defp lines(assigns) do
    ~H"""
    <%= for line <- List.wrap(@value) do %>
      <%= case line do %>
        <% {:said, author, words} -> %>
          <bdi class="mt-3 block font-semibold first:mt-0" data-test="said-by">{author}</bdi>
          <bdi
            :if={words != ""}
            class="my-1 block border-l-2 border-border-control pl-3 whitespace-pre-wrap"
            data-test="said"
          >{words}</bdi>
        <% {:file, name, at} -> %>
          <span class="block"><bdi class="whitespace-pre-wrap">{name}</bdi>{file_words(at)}</span>
        <% text -> %>
          <bdi class="block whitespace-pre-wrap">{text}</bdi>
      <% end %>
    <% end %>
    """
  end

  # A file's size, or its delivery in the Files page's words.
  defp file_words(size) when is_integer(size), do: " (#{Prima.Bytes.format(size)})"
  defp file_words(:landed), do: ": landed"
  defp file_words(:landing), do: ": still landing"
  defp file_words(:failed), do: ": could not be delivered"

  # A preview's details, each `{name, {label, value}}`, by its labels and
  # in their order; a record stored without labels reads by the details'
  # own names.
  defp drawn(%{"details" => details, "labels" => labels}),
    do: for([name, label] <- labels, do: {name, {label, details[name]}})

  defp drawn(%{"details" => details}),
    do: for({name, value} <- Enum.sort(details), do: {name, {name, value}})

  defp drawn(_preview), do: []

  # The client that asked for a confirmation, as its record names it
  # (`Sanctum.Consent.Authz`), so the person matches the card against the
  # key or client the command line named; nil for a record that names
  # none.
  defp asked_by(%{"kind" => "key", "name" => name}), do: "the API key #{name}"
  defp asked_by(%{"kind" => "key"}), do: "an API key"
  defp asked_by(%{"kind" => "client"}), do: "a paired device"
  defp asked_by(%{"kind" => "frame", "name" => name}), do: "the tincture #{name}"
  defp asked_by(%{"kind" => "frame"}), do: "a tincture"

  # A session is named by how it signed in, in the person's words: the
  # CYFR app's own (`PrismWeb.DeviceUnlockController`), else a browser's.
  defp asked_by(%{"kind" => "session", "name" => "unlock"}), do: "the CYFR app"

  defp asked_by(%{"kind" => "session", "name" => "passkey"}),
    do: "a browser signed in with a passkey"

  defp asked_by(%{"kind" => "session", "name" => "device"}),
    do: "a browser signed in with a device of your account"

  defp asked_by(%{"kind" => "session"}), do: "a signed-in browser"
  defp asked_by(%{"kind" => "unbound", "name" => address}), do: "a request at #{address}"
  defp asked_by(_asker), do: nil

  attr :panel, :map, required: true
  attr :kind, :atom, required: true
  attr :id, :string, required: true
  attr :older_app, :boolean, required: true

  # The record a card asks about, or a change it made waits on: its facts
  # (a frame's request draws its own call's above) and its status line.
  defp record(assigns) do
    entry = assigns.panel.entry

    assigns =
      assign(assigns,
        preview: entry && entry[:preview],
        words: words_of(%{subject: entry || %{}}),
        older_app: assigns.older_app and assigns.panel.status in [:pending, :waiting]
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
        asked_by={if @kind == :confirmation, do: asked_by(@panel.entry[:asker])}
        id={"#{@id}-#{@panel.ref}"}
        test="confirmation-preview"
      />

      <p
        :if={is_nil(@preview) and @kind != :confirmation}
        class="text-note"
        data-test="confirmation-preview"
      >
        {if @words, do: @words.title, else: @panel.entry && @panel.entry[:operation]}
      </p>

      <p
        class="text-note text-text-secondary"
        role="status"
        data-test="confirmation-status"
        data-status={status_name(@panel.status)}
      >
        <%= if @older_app do %>
          This CYFR app is older than this CYFR and cannot confirm this change. To update it, choose
          <strong class="font-semibold text-text-primary">Update CYFR</strong>
          in the menu at the app's lower left, then do this again. Or do it in a browser signed in to this CYFR, where your passkey confirms it.
        <% else %>
          {status(@panel)}
        <% end %>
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
    <div class="flex flex-wrap items-center justify-between gap-2">
      <button
        type="button"
        phx-click={@no.event}
        phx-target={@myself}
        phx-value-id={@prompt.id}
        phx-value-ref={@no[:ref]}
        data-test={@no.test}
        class={["-ml-5", button_class("ghost")]}
      >
        {@no.label}
      </button>
      <a
        :if={@act == :device}
        href={PrismWeb.DeviceUnlockController.confirm_url(@panel.ref)}
        target="_blank"
        rel="noopener noreferrer"
        data-test="confirm-device"
        class={button_class("primary")}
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
        class={button_class("primary")}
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
        class={button_class("primary")}
      >
        Approve
      </button>
      <button
        :if={@act == :ask}
        type="button"
        phx-click="confirm"
        phx-target={@myself}
        phx-value-id={@prompt.id}
        data-test="ask-act"
        class={button_class(if @prompt.subject[:safe], do: "primary", else: "danger")}
      >
        {@prompt.subject.label}
      </button>
      <button
        :if={@act == :schedule}
        type="button"
        phx-click="answer_schedule"
        phx-target={@myself}
        phx-value-id={@prompt.id}
        data-test="answer-schedule"
        class={button_class("secondary")}
      >
        Open the schedule
      </button>
      <button
        :if={match?({:save, _may}, @act)}
        type="submit"
        form={"#{@id}-credential"}
        data-test="credential-submit"
        class={button_class("primary")}
      >
        {if @act == {:save, true}, do: "Save to vault", else: "Request confirmation"}
      </button>
      <button
        :if={match?({:share, _may}, @act)}
        type="submit"
        form={"#{@id}-share"}
        data-test="share-submit"
        class={button_class("primary")}
      >
        {if @act == {:share, true}, do: "Share", else: "Request confirmation"}
      </button>
    </div>
    """
  end

  # The card's no, on its footer's left: a question is not allowed, once;
  # a record waiting for its proof is cancelled; a frame's request not
  # yet decided is refused; a credential and a share are not made. Once nothing is left to say no to, it closes the card.
  defp no(%{kind: :question, gone: true}, _panel), do: no_button("dismiss", "Close")

  defp no(%{kind: :question, unread: true}, _panel),
    do: %{event: "question_read", label: "Read again", test: "question-read-again"}

  defp no(%{kind: :question}, _panel), do: no_button("dismiss", "Don't allow")

  defp no(_prompt, %{status: status}) when status in [:pending, :waiting],
    do: no_button("dismiss", "Cancel")

  defp no(%{kind: :request, subject: subject}, nil)
       when not is_map_key(subject, :refused) and not is_map_key(subject, :done),
       do: no_button("request_refuse", "Refuse")

  defp no(%{kind: :ask, subject: %{keep: true}}, _panel), do: no_button("dismiss", "Keep it")

  defp no(%{kind: kind}, _panel) when kind in [:credential_entry, :share, :ask],
    do: no_button("dismiss", "Cancel")

  # An answer nobody could read is not closed unread.
  defp no(%{kind: :schedule_answer, subject: %{ended: "unread"}}, _panel),
    do: no_button("put_away", "Put away")

  defp no(%{kind: :schedule_answer, subject: %{ref: ref}}, _panel),
    do: Map.put(no_button("dismiss", "Close"), :ref, ref)

  defp no(_prompt, _panel), do: no_button("dismiss", "Close")

  defp no_button("request_refuse" = event, label),
    do: %{event: event, label: label, test: "request-refuse"}

  defp no_button(event, label), do: %{event: event, label: label, test: "prompt-dismiss"}

  # The card's one act, on its footer's right: while a record waits for a
  # proof this client can give, that proof (on a box's own screen, its
  # device; elsewhere, a passkey where the record's methods offer one);
  # while it waits for another client, or in an app too old to show the
  # record, none; otherwise what the card's kind does.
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
    do: if(request_ended?(subject), do: nil, else: :approve)

  defp act(%{kind: :credential_entry}, _panel, may, _proves, _shell), do: {:save, may}
  defp act(%{kind: :share}, _panel, may, _proves, _shell), do: {:share, may}
  defp act(%{kind: :ask}, _panel, _may, _proves, _shell), do: :ask
  defp act(%{kind: :schedule_answer}, _panel, _may, _proves, _shell), do: :schedule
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

  defp away_label(%{kind: :schedule_answer}, _panels), do: "Put away, and read it later"

  defp away_label(prompt, panels),
    do: if(waits?(panels, prompt), do: "Put away, and decide later", else: "Close")

  defp title(%{kind: :credential_entry, subject: %{asker: %{name: asker}, name: name}}),
    do: "#{asker} asks you to enter a credential for #{name}"

  defp title(%{kind: :credential_entry, subject: %{name: name}}),
    do: "Enter a credential for #{name}"

  # The sheet is headed in the words its share's confirmation is, which
  # another screen shows (`confirmation_title/2`): one declaration.
  defp title(%{kind: :share, subject: %{name: name}}),
    do: "#{Sanctum.Catalog.words("share.create").title} #{name}"

  defp title(%{kind: :ask, subject: %{title: title}}), do: title

  defp title(%{kind: :schedule_answer, subject: %{name: name}}), do: name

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
      %{} = words ->
        <<first::utf8, rest::binary>> = titled(words, subject.preview)
        "#{isolated(name)} asks to #{String.downcase(<<first::utf8>>)}#{rest}"

      _none ->
        "#{isolated(name)} asks you to approve #{subject.operation}"
    end
  end

  # The words a change's operation declares for a person
  # (`Prima.Operation`): those its confirmation's entry carries, or, for a
  # record read without its entry (`Prompt.confirmation/2`'s bare record)
  # and a frame's request, those its declaration gives by its name.
  defp words_of(%{subject: %{words: %{sentence: ""} = words}}), do: %{words | sentence: nil}
  defp words_of(%{subject: %{words: %{} = words}}), do: words

  defp words_of(%{subject: %{operation: operation} = subject}) when is_binary(operation) do
    with %{} = words <- Sanctum.Catalog.words(operation) do
      details = (is_map(subject[:preview]) && subject.preview["details"]) || %{}
      %{words | sentence: Prima.Operation.sentence(words, details)}
    end
  end

  defp words_of(_prompt), do: nil

  defp titled(words, %{"resource" => resource}) when is_binary(resource),
    do: Prima.Operation.title(words, isolated(resource))

  defp titled(words, _preview), do: Prima.Operation.title(words, nil)

  # A value drawn inside CYFR's own words, isolated in direction (U+2068
  # first strong isolate, U+2069 pop), so a name that carries direction
  # marks cannot reorder the words around it.
  defp isolated(value), do: "\u2068" <> value <> "\u2069"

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

  defp description(%{kind: :credential_entry, subject: %{asker: %{name: asker}}}),
    do:
      "The value goes straight to your vault, sealed at rest. No tincture sees it, #{asker} " <>
        "included, and it is never shown again."

  defp description(%{kind: :credential_entry}),
    do:
      "The value goes straight to your vault, sealed at rest. No tincture sees it, and it is " <>
        "never shown again."

  defp description(%{kind: :share, subject: %{tincture: _reference}}),
    do:
      "Offer this tincture to everyone on this CYFR or to one of your threads, to visit as " <>
        "a website. Confirming it here is a fresh confirmation."

  defp description(%{kind: :share}),
    do:
      "Offer this key to everyone on this CYFR or to one of your threads. They allow it to " <>
        "what they run, and confirming it here is a fresh confirmation."

  defp description(%{kind: :request}),
    do:
      "Nothing runs until you approve. This is what CYFR would run, as CYFR shows it: " <>
        "the tincture that asked drew none of it."

  defp description(%{kind: :confirmation}), do: "Nothing changes until you confirm it."
  defp description(%{kind: :ask, subject: %{sentence: sentence}}), do: sentence
  defp description(%{kind: :schedule_answer}), do: nil

  # The card's one sentence: a frame's request's, as the operation's owner
  # says it of this very call (`Sanctum.Catalog.describe/3`), none among
  # its answers; a change's, as its operation's words say it; or what the
  # card's kind says.
  defp sentence(%{kind: :request, subject: %{sentence: sentence}} = prompt) do
    if words_of(prompt), do: sentence, else: description(prompt)
  end

  defp sentence(%{kind: :confirmation} = prompt) do
    case words_of(prompt) do
      %{sentence: sentence} -> sentence
      _none -> description(prompt)
    end
  end

  defp sentence(prompt), do: description(prompt)

  # What the card's dialog is described by: its sentence, or the lines an
  # ask lists. A question's card says what it asks in its heading alone.
  defp described_by(%{kind: :question}, _id), do: nil
  defp described_by(%{kind: :ask, subject: %{lines: _lines}}, id), do: "#{id}-lines"
  defp described_by(prompt, id), do: if(sentence(prompt), do: "#{id}-description")

  defp offer_label(%{offer: :retry}), do: "Try again"
  defp offer_label(%{offer: :kept}), do: "Restore the last working one"

  defp waiting([_one]), do: "One more prompt is waiting."
  defp waiting(queue), do: "#{length(queue)} more prompts are waiting."

  defp status_name({:refused, _reason}), do: "refused"
  defp status_name({:uncertain, _reason}), do: "uncertain"
  defp status_name({:ended, kind}), do: Atom.to_string(kind)
  defp status_name(status) when is_atom(status), do: Atom.to_string(status)

  defp status(%{status: status, tab: true}) when status in [:pending, :waiting],
    do: "Waiting for your passkey: its step opened in a new tab."

  # The surface the proof was to open in did not open (`"not_opened"`).
  defp status(%{status: status, unopened: :window}) when status in [:pending, :waiting],
    do:
      "This device's confirmation window could not be opened. Confirm on this device opens it again."

  defp status(%{status: status, unopened: :tab}) when status in [:pending, :waiting],
    do: "The browser did not open the passkey's page. Confirm with a passkey opens it again."

  defp status(%{status: :pending}), do: "Waiting for your confirmation."
  defp status(%{status: :confirmed}), do: "Confirmed. The client that asked completes the change."

  defp status(%{status: :waiting}),
    do: "Waiting for your confirmation, here or on another of your devices."

  defp status(%{status: :approved}), do: "Approved. Completing the change."

  defp status(%{status: {:ended, :left}} = panel),
    do:
      "Nothing was changed: the page that asked to #{asked_to(panel.entry)} was closed or " <>
        "lost its connection. Ask for it again."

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

  defp status(%{status: {:refused, :form_closed}}),
    do:
      "The form that asked for this was closed, so the request was withdrawn. " <>
        "Nothing was changed."

  defp status(%{status: {:refused, reason}}), do: "Refused: " <> Ops.error_message(reason)

  # What the change said of an outcome it could not learn, as it said it.
  defp status(%{status: {:uncertain, reason}}), do: Ops.error_message(reason)
  defp status(%{status: {:ended, :cancelled}}), do: "Cancelled. Nothing was changed."

  defp status(%{status: {:ended, :voided}}),
    do: "This request was withdrawn. Nothing was changed."

  defp status(%{status: {:ended, :expired}}), do: "This request expired. Nothing was changed."

  # The change a record names, as the words its operation declares say it
  # ("add the credential Company AI"), from the stored record CYFR read.
  defp asked_to(%{words: %{title: title}, preview: preview}) when is_binary(title) do
    named =
      case preview do
        %{"resource" => resource} when is_binary(resource) -> title <> " " <> resource
        _none -> title
      end

    {first, rest} = String.split_at(named, 1)
    String.downcase(first) <> rest
  end

  defp asked_to(_entry), do: "make this change"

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
  # Under the same context it also hears its athanor's vault entries change
  # (`Cyfr.Bus.vault_changed/1`) and any share change (`Cyfr.Bus.shares/0`),
  # each a fact with no material, and tells the layer only that what a
  # question's card offers may have changed (`stale: :questions`): the
  # layer reads the store again under its own session. It hears the
  # person's file offers move (`Cyfr.Bus.file_offers/1`) and tells the
  # layer only that a request's receipt may have (`stale: :receipts`). It
  # hears its athanor's API keys and webhooks change
  # (`Cyfr.Bus.api_keys/1`, `Cyfr.Bus.webhooks/1`), a re-enable on another
  # screen among them, and tells the layer that its restore checklist may
  # have (`stale: :checklist`).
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

  defp run({view, layer}, starter, ready, ctx, grant, tag) do
    monitor = Process.monitor(view)
    actor = Context.actor(ctx)

    with :ok <- Cyfr.Bus.subscribe(actor, Cyfr.Bus.granted_topic(actor, grant)),
         :ok <- Cyfr.Bus.subscribe(actor, Cyfr.Bus.vault_changed(actor)),
         :ok <- Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.shares()),
         :ok <- Cyfr.Bus.subscribe(actor, Cyfr.Bus.api_keys(actor)),
         :ok <- Cyfr.Bus.subscribe(actor, Cyfr.Bus.webhooks(actor)),
         :ok <- file_offers(actor) do
      send(starter, {ready, :subscribed})
      remaining = max(DateTime.diff(grant.deadline, DateTime.utc_now(), :millisecond), 0)
      Process.send_after(self(), {__MODULE__, :deadline}, remaining)
      loop({view, layer}, monitor, grant, tag, payload_struct(grant))
    else
      {:error, reason} -> send(starter, {ready, {:error, reason}})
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

      %Cyfr.Bus.VaultEntryChanged{} ->
        stale(to, monitor, grant, tag, payload)

      %Cyfr.Bus.ShareChanged{} ->
        stale(to, monitor, grant, tag, payload)

      %Cyfr.Bus.FileOffer{} ->
        stale(to, monitor, grant, tag, payload, :receipts)

      %Cyfr.Bus.ApiKeys{} ->
        stale(to, monitor, grant, tag, payload, :checklist)

      %Cyfr.Bus.Webhooks{} ->
        stale(to, monitor, grant, tag, payload, :checklist)

      _other ->
        loop(to, monitor, grant, tag, payload)
    end
  end

  # The person's own topic of file offers; a context with no person has
  # none.
  defp file_offers(%Prima.Actor{user_id: user_id} = actor)
       when is_binary(user_id) and user_id != "",
       do: Cyfr.Bus.subscribe_global(actor.instance, Cyfr.Bus.file_offers(user_id))

  defp file_offers(_actor), do: :ok

  # What a question's card offers, a request's receipt or the Devices list
  # may have changed: the layer is told so, and nothing of the change.
  defp stale({view, layer} = to, monitor, grant, tag, payload, what \\ :questions) do
    if overflowing?() do
      Phoenix.LiveView.send_update(view, PrismWeb.SystemLayer, id: layer, listen: :ended)
    else
      Phoenix.LiveView.send_update(view, PrismWeb.SystemLayer,
        id: layer,
        stale: what,
        tag: tag
      )

      loop(to, monitor, grant, tag, payload)
    end
  end
end
