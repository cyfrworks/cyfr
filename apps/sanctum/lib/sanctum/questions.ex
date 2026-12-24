# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Questions do
  @moduledoc """
  The questions a run's host asks its person, and the answers that stand.

  A question names the line a call would cross (`Prima.Question.Line`):
  a guarded host call's `http`, `credential`, `storage` or `secret` line,
  raised by the host for the call's number with its digest; a reagent's
  declared `ask` (`Prima.Manifest.Asks`); or a turn's `tool` step. The
  asker is the running reagent, or the soul for a `tool` line; the caller
  is the root's (`Prima.Question.Caller`), the person's Aqua for a turn's
  step. This module decides, owns the answer door and the standing
  answers, picks and ranks the entries a credential line may use, and
  announces what moves; the rows are `Arca.Questions`'. The host's side
  of the call (`Opus.Host.Question`) checks the attempt is live and paces
  the asks; nothing here bounds them.

  ## The recipient

  A question goes to its recipient (`recipient/1`), who alone answers it:
  the run's person, which is a schedule's or a feed's creator for theirs;
  for a webhook's run, `webhook:<slug>`, the creator of the webhook of
  that slug in the run's athanor. The recipient is the question's
  `user_id`, and every lookup, standing answer and announcement of an
  ask is theirs. A run with none is `none(invalid)`, with no row.

  ## An ask

  `ask/4` decides in this order, and the first that answers ends it:

    1. The request is well formed: a positive ask number, a line, the
       summary one line of at most #{200} characters, with no control or
       format character and no line or paragraph separator; the
       operation any text but a control or format character, keeping its
       line feeds, carriage returns and tabs and its line and paragraph
       separators (U+2028, U+2029); the run's caller a caller's text.
       Otherwise `none(invalid)`.
    2. The run has a recipient. Otherwise `none(invalid)`.
    3. The ask was already decided: its row, keyed by the attempt and the
       ask's number, answers what it holds, whatever changed since; the
       same number with other content is `none(invalid)`.
    4. The run is a reagent's (an `r:` reference) at the running release:
       the reagent's row at the run's version, with the run's release
       digest; an `ask` line names an action its manifest declares, and a
       `credential` or `secret` line a need it declares. Otherwise
       `none(invalid)`.

  An ask that passes is admitted: decided by a standing answer that
  covers it (the row is written answered, naming it), or else the
  question opens. It opens `open`, waiting until the run's deadline, for
  a watched run (a root of origin `interactive`, and its children); for
  any other run it opens `left` and is answered `asked`: nobody watches,
  and the run stops there while the question waits for its recipient. A
  visit's run (its root's row names a `visitor_id`, read for a child's
  ask too) is watched by its visitor and answered by its owner, so its
  question opens `left` whatever its origin, and carries the visitor.
  The row is inserted with its decision in a transaction that checks the
  attempt is current and the run open (`Arca.Questions.admit/2`); a run
  that ended leaves no row. A refusal at 1, 2 or 4 leaves none, and a
  store that cannot answer is `none(unavailable)`, with nothing
  recorded.

  A turn's step asks through `ask_step/3`: the line `tool <key>`, the
  soul as asker, the person's Aqua as caller, the turn's person the
  recipient; it is watched as a run is, by its context's origin. A step
  asks once: a turn resumed after its loop died asks its step again and
  is answered by the question the step already has, as a run's number
  asked again is, so the card, the loop and the gate read one row. A
  step's question still open past its deadline answers `asked`: it can
  no longer be answered, and its turn's end or pause leaves it
  (`Arca.Questions.close_turn!/2`).

  ## Standing answers

  A standing answer covers a line with the same athanor, recipient,
  asker and line, a deadline still to come, and, for an allow, the digest
  it was given under equal to the declaration's: an `ask` line's
  `Prima.Manifest.Asks.digest/1`, every other line's
  `Prima.Question.Line.digest/1`. A
  deny stays. A host line's, and a `tool` line's, covers its exact caller
  alone, so no answer stands for every caller of one; a declared `ask`
  keeps the fallback to an answer for any caller, this caller's first,
  and an unknown caller is covered only by an answer for any. An answer a
  schedule's person gave for its next run alone
  (`Prima.Question.Caller.one_run/2`) covers every question of the one
  occurrence its claim gave it to, before what stands for all its runs.

  A `credential` or `secret` line's allow names the one own entry or
  share it allows, a row each; a deny names none and refuses the line.
  Which entry a call uses: a run naming one of the recipient's own
  entries that fits the line's need uses it when an answer allows it and
  asks for it otherwise; a run naming an entry that is no longer one of
  the recipient's own active entries asks, as for a first use, and no
  answer for another entry stands in for it; unnamed, one allowed entry
  is used, and none or several ask. An allowed entry counts while it is live: an own entry
  still active, a share still offered to the recipient
  (`Sanctum.Shares.offered_with_use/1`). A visit's run uses the owner's
  own entries alone: an answer naming a share given to the owner is not
  counted for it, and its card offers no share, so no third person's key
  passes to the visitor. The entries a card offers are
  every one whose kind and destination serve the need and that
  `Sanctum.VaultReader.fit/3` admits on the line (its fields and scopes,
  and its provider label for an OAuth need or a `secret` line), the
  allowed first, then ranked as the grant sheet ranked them: the need's
  provider label, the fit, own before shared, the name and the id; the
  athanor's default for the provider is marked as a suggestion, and the
  entry the run named as its connection (`named`), allowed or not, is
  marked so.

  A person removes one (`forget/2`); a reagent's go in the transaction
  of its person's uninstall of its last installed release
  (`Arca.EntryStorage.delete_entry/5`), while a reagent that only stops
  registering (its manifest or folder deleted, its unit pruned) keeps
  them, so the same reagent back is covered again. A
  permission answers its asker's lines and nothing else: it adds no reach
  beyond the manifest and satisfies no fresh confirmation.

  ## The answer door

  `answer/4`, `set/7` and `forget/2` are the recipient's, through their
  own session or a paired device of theirs (`Sanctum.Pairing.can_confirm?/1`),
  never a key, a frame or a running chain, and reach only the context's
  own person's rows in its own athanor. An `open` question counts an
  answer while its deadline is to come, its attempt current and its run
  open, read under the transaction's write lock, so of two at once one
  wins. A `left` question takes always or no alone, past its deadline and
  its run's end; "this time only" on it is refused. A standing answer,
  given on a card or set beforehand, closes in its own write the
  recipient's other waiting questions it covers, decided by it, and a
  run that waits at one goes on (`Arca.Questions.put_standing/3`). An allow that lasts
  always and covers any caller, which only a declared `ask` takes, is the
  widest answer there is: its write is decided under
  `:question_always_any`, which needs a fresh confirmation
  (`Sanctum.Pairing`), binding the answer as written and the
  declaration's digest; the proof is checked first (`Authz.check/3`),
  consumed inside the write's transaction (`Authz.consume/2`) and
  announced after its commit (`Authz.consumed/1`). Every other answer
  needs the session alone.

  A standing answer for a reagent is written only while, inside its own
  write and before any proof is spent, an installed release of the
  reagent is held: for an `ask` line, one that declares its action under
  the digest it stores (`Arca.EntryStorage.hold_declaring/6`); for a host
  line, any. A card whose reagent has left can still be answered once,
  which leaves no permission; an answer that would last is refused, and
  the question stays.

  ## What is announced

  After the commit, and only for the write that won:
  `Sanctum.Telemetry.question/5`'s `opened` when a question opens or is
  left, `answered` when its recipient answers or a standing answer closes
  it, and `expired` or `withdrawn` when the write that ended its run
  closed it (`ended/4`). An ask a permission answered announces nothing.
  """

  alias Arca.Questions, as: Store
  alias Prima.Manifest.{Asks, Needs}
  alias Prima.Question.{Answer, Caller, Line, Preview, Standing}
  alias Sanctum.Consent.{Authz, Entries}
  alias Sanctum.{Context, Pairing, Telemetry}

  require Entries

  @reagent "r"
  @summary_max 200
  @wait_ceiling_ms 20_000
  @poll_ms 500
  @digest ~r/\A[0-9a-f]{64}\z/
  @release_digest ~r/\Asha256:[0-9a-f]{64}\z/
  @action ~r/\A[a-z][a-z0-9_]{0,63}\z/
  # A control or format character, or a line or paragraph separator:
  # anything that is not one line of text, which a summary never holds.
  @not_one_line ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u
  # A control or format character but a line feed, a carriage return and a
  # tab; an operation keeps those, and the line and paragraph separators.
  @unprintable_but_lines ~r/[^\P{Cc}\n\r\t]|\p{Cf}/u
  # The lines whose allow names an entry: the need's material crosses.
  @with_entry [:credential, :secret]

  @typedoc "An own entry or a share a credential line uses, by id."
  @type entry :: %{vault_entry_id: String.t()} | %{share_id: String.t()}

  @typedoc """
  What the asking run is told: allowed (naming the entry a `credential`
  or `secret` line uses), denied, asked (its question is `left`, nobody
  watching), or none.
  """
  @type answer ::
          :allowed
          | {:allowed, entry()}
          | :denied
          | :asked
          | {:none, :invalid | :unavailable}

  @typedoc """
  The run that asks: its execution, attempt and root, its reagent's
  versioned reference and release digest, its caller's text
  (`Prima.Question.Caller`) and its deadline.
  """
  @type run :: %{
          execution_id: String.t(),
          attempt_id: String.t(),
          root_execution_id: String.t(),
          reagent_ref: String.t(),
          release_digest: String.t(),
          caller: String.t(),
          deadline: DateTime.t()
        }

  @typedoc "A turn's step that asks: the turn, the step and the turn's deadline."
  @type step :: %{turn_id: String.t(), step_id: String.t(), deadline: DateTime.t()}

  @typedoc """
  The ask: the line, the summary and the operation as masked of the
  run's credentials, whether anything was masked, and the request's
  digest, taken before masking; for a `credential` or `secret` line, the
  run's `connection`, the name of an own entry it names, or nil.
  """
  @type request :: %{
          required(:line) => Line.t(),
          required(:summary) => String.t(),
          required(:operation) => String.t(),
          required(:masked) => boolean(),
          required(:request_digest) => String.t(),
          optional(:connection) => String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # The recipient
  # ---------------------------------------------------------------------------

  @doc """
  The person a question of the context's run goes to: the context's
  person, or for a webhook's run (`webhook:<slug>`) the creator of the
  webhook of that slug in the context's athanor. `:none` when there is
  none; `{:error, :unavailable}` when the webhook's row cannot be read.
  """
  @spec recipient(Context.t()) :: {:ok, String.t()} | :none | {:error, :unavailable}
  def recipient(%Context{athanor_id: athanor_id} = ctx)
      when is_binary(athanor_id) and athanor_id != "" do
    case ctx.user_id do
      "webhook:" <> slug when slug != "" -> creator(ctx, slug)
      user_id -> if Prima.PersonId.person?(user_id), do: {:ok, user_id}, else: :none
    end
  end

  def recipient(%Context{}), do: :none

  # The webhook's creator, read by its slug, and only a webhook of the
  # run's own athanor: a slug names a row of any athanor, and another's
  # creator is never asked here.
  defp creator(ctx, slug) do
    case Arca.WebhookStorage.get_by_slug(ctx.instance, slug) do
      {:ok, %{athanor_id: athanor_id, created_by: creator}} ->
        if athanor_id == ctx.athanor_id and Prima.PersonId.person?(creator),
          do: {:ok, creator},
          else: :none

      {:error, :not_found} ->
        :none

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # ---------------------------------------------------------------------------
  # The asking run's side
  # ---------------------------------------------------------------------------

  @doc """
  The ask `(attempt_id, ask_no)` already admitted for the context's
  recipient: `{:answer, answer}` for a decided one, `{:pending, ref}` for
  one still open, `{:error, :changed}` when its row holds another
  request's digest, and `:none` when it was never admitted. A store that
  cannot answer is `{:answer, {:none, :unavailable}}`.
  """
  @spec find(Context.t(), String.t(), pos_integer(), String.t()) ::
          {:answer, answer()} | {:pending, String.t()} | {:error, :changed} | :none
  def find(%Context{} = ctx, attempt_id, ask_no, request_digest)
      when is_binary(attempt_id) and is_integer(ask_no) and is_binary(request_digest) do
    case recipient(ctx) do
      {:ok, recipient} ->
        case Store.by_key(Context.actor(ctx), recipient, attempt_id, ask_no) do
          {:ok, %{request_digest: ^request_digest} = row} -> held(row)
          {:ok, _another} -> {:error, :changed}
          {:error, :not_found} -> :none
          {:error, _unanswered} -> unavailable()
        end

      :none ->
        :none

      {:error, :unavailable} ->
        unavailable()
    end
  end

  @doc """
  Decide the ask `ask_no` of `run` (`t:run/0`) for `request`
  (`t:request/0`), as the module doc orders it, the recipient and the
  root's origin being the context's: `{:answer, answer}`, or
  `{:pending, ref}` when the question opened.
  """
  @spec ask(Context.t(), run(), pos_integer(), request()) ::
          {:answer, answer()} | {:pending, String.t()}
  def ask(%Context{} = ctx, run, ask_no, request) do
    with :ok <- well_formed(run, ask_no, request),
         {:ok, recipient} <- asked(recipient(ctx)),
         :none <- find(ctx, run.attempt_id, ask_no, request.request_digest),
         {:ok, reagent} <- reagent(run.reagent_ref),
         {:ok, declared} <- declared(ctx, reagent, run, request.line),
         {:ok, visitor} <- visitor(ctx, run.root_execution_id) do
      question = run_question(run, ask_no, request, visitor)
      admit(ctx, recipient, question, request, reagent, declared)
    else
      {:answer, _answer} = held -> held
      {:pending, _ref} = held -> held
      {:error, :unavailable} -> unavailable()
      {:error, _changed_or_invalid} -> invalid()
    end
  end

  @doc """
  Decide a turn's step `step` (`t:step/0`) that would call the tool of
  `request`'s line `tool <key>`: the soul asks, the person's Aqua is the
  caller and the turn's person the recipient, watched as the context's
  origin says. `{:answer, answer}`, or `{:pending, ref}` when the
  question opened. A step that asked already is answered by its own
  question, its request the same, and asks nothing new.
  """
  @spec ask_step(Context.t(), step(), request()) :: {:answer, answer()} | {:pending, String.t()}
  def ask_step(%Context{} = ctx, step, request) do
    with :ok <- well_formed_step(step, request),
         {:ok, recipient} <- asked(recipient(ctx)),
         {:ok, soul} <- asker(Prima.AgentRef.soul_ref()),
         :none <- step_asked(ctx, step, request) do
      question = %{
        turn_id: step.turn_id,
        step_id: step.step_id,
        reagent_ref: Prima.AgentRef.soul_ref(),
        caller: soul_caller(),
        deadline: step.deadline
      }

      admit(ctx, recipient, question, request, soul, %{title: "tool", digest: nil})
    else
      {:error, :unavailable} -> unavailable()
      {:error, _invalid} -> invalid()
      held -> held
    end
  end

  @doc """
  Whether the step `step_id` of the turn `turn_id` asked already, so that its
  question decides it (`ask_step/3`). A store that cannot answer is `true`:
  the ask then refuses.
  """
  @spec step_asked?(Context.t(), String.t(), String.t()) :: boolean()
  def step_asked?(%Context{} = ctx, turn_id, step_id),
    do: Store.by_step(Context.actor(ctx), turn_id, step_id) != {:error, :not_found}

  # The question the step asked already, if it did: its answer, or
  # `none(invalid)` for another request under the same step.
  defp step_asked(ctx, step, request) do
    case Store.by_step(Context.actor(ctx), step.turn_id, step.step_id) do
      {:ok, %{request_digest: digest} = row} when digest == request.request_digest -> held(row)
      {:ok, _changed} -> invalid()
      {:error, :not_found} -> :none
      {:error, _unanswered} -> unavailable()
    end
  end

  @doc """
  Wait up to `max_wait_ms` (at most #{@wait_ceiling_ms}) for the ask
  `(attempt_id, ask_no)` to be decided, reading its row again every
  #{@poll_ms} milliseconds, so an answer given on another member is seen
  without the bus: `{:answer, answer}`, or `:pending` when it still
  waits. An ask never admitted is `none(invalid)`, and a store that
  cannot answer `none(unavailable)`.
  """
  @spec wait(Context.t(), String.t(), pos_integer(), non_neg_integer()) ::
          {:answer, answer()} | :pending
  def wait(%Context{} = ctx, attempt_id, ask_no, max_wait_ms)
      when is_binary(attempt_id) and is_integer(ask_no) and is_integer(max_wait_ms) and
             max_wait_ms >= 0 do
    until = System.monotonic_time(:millisecond) + min(max_wait_ms, @wait_ceiling_ms)
    poll(ctx, attempt_id, ask_no, until)
  end

  defp poll(ctx, attempt_id, ask_no, until) do
    answer =
      case recipient(ctx) do
        {:ok, recipient} ->
          case Store.by_key(Context.actor(ctx), recipient, attempt_id, ask_no) do
            {:ok, row} -> held(row)
            {:error, :not_found} -> invalid()
            {:error, _unanswered} -> unavailable()
          end

        :none ->
          invalid()

        {:error, :unavailable} ->
          unavailable()
      end

    left = until - System.monotonic_time(:millisecond)

    case answer do
      {:pending, _ref} when left > 0 ->
        Process.sleep(min(@poll_ms, left))
        poll(ctx, attempt_id, ask_no, until)

      {:pending, _ref} ->
        :pending

      decided ->
        decided
    end
  end

  @doc """
  What the context's person's question `ref` answers now: `{:answer,
  answer}` or `{:pending, ref}`, as an ask's row does. A question that is
  not theirs is `none(invalid)`; a store that cannot answer
  `none(unavailable)`.
  """
  @spec decision(Context.t(), String.t()) :: {:answer, answer()} | {:pending, String.t()}
  def decision(%Context{} = ctx, ref) when is_binary(ref) do
    case Store.get(Context.actor(ctx), ref) do
      {:ok, row} -> held(row)
      {:error, :not_found} -> invalid()
      {:error, _unanswered} -> unavailable()
    end
  end

  @doc """
  Announce the questions a run-ending write closed (`closed`, each its
  `ref`, `user_id` and `deadline`, as `Arca.Questions.close_run!/2`
  answers them), after that write committed: `:expired` when the run's
  deadline ended it, `:withdrawn` when it ended any other way. It takes
  the athanor's id, since a lapse and a parent's end hold a row and no
  context.
  """
  @spec ended(Prima.Instance.t(), String.t(), [Store.closed()], :expired | :withdrawn) :: :ok
  def ended(instance, athanor_id, closed, stage)
      when is_binary(athanor_id) and athanor_id != "" and is_list(closed) and
             stage in [:expired, :withdrawn] do
    for %{ref: ref, user_id: user_id, deadline: deadline} <- closed do
      Telemetry.question(instance, stage, athanor_id, user_id, %{ref: ref, expires_at: deadline})
    end

    :ok
  end

  @doc """
  Announce the questions a run-ending write left (`closed`, each its
  `ref`, `user_id` and `deadline`), their run's deadline passed, after
  that write committed: each one's wait `:expired`, and it is `:opened`
  again as a left card, read from its row for its label, so its
  recipient's screens draw it taking always or no. A row the store cannot
  give is announced expired alone.
  """
  @spec left(Prima.Instance.t(), String.t(), [Store.closed()]) :: :ok
  def left(instance, athanor_id, closed)
      when is_binary(athanor_id) and athanor_id != "" and is_list(closed) do
    for %{ref: ref, user_id: user_id, deadline: deadline} <- closed do
      Telemetry.question(instance, :expired, athanor_id, user_id, %{
        ref: ref,
        expires_at: deadline
      })

      actor = %{Prima.Actor.in_athanor(instance, athanor_id) | user_id: user_id}

      with {:ok, %{state: "left"} = row} <- Store.get(actor, ref) do
        Telemetry.question(instance, :opened, athanor_id, user_id, %{
          ref: ref,
          expires_at: row.deadline,
          opened_at: row.opened_at,
          label: label(row)
        })
      end
    end

    :ok
  end

  @doc """
  The own entries and shares the context's recipient's standing answers
  allow the asker `asker_ref` (a reagent, or the soul) to use for the
  caller `caller` (its text), by line: `{:ok, %{line => [entry]}}`, each
  entry `%{vault_entry_id: id, name: name}` or `%{share_id: id, name:
  name}`. An answer counts while it stands, for this caller exactly, and
  its entry is live: an own entry still active, a share still offered to
  the recipient. A run with no recipient is allowed none.
  """
  @spec allowed_entries(Context.t(), String.t(), String.t()) ::
          {:ok, %{String.t() => [map()]}} | {:error, :unavailable | :invalid}
  def allowed_entries(%Context{} = ctx, asker_ref, caller)
      when is_binary(asker_ref) and is_binary(caller) do
    with {:ok, asker} <- asker(asker_ref),
         {:ok, recipient} <- asked(recipient(ctx)),
         {:ok, rows} <- read(standing_rows(ctx, recipient, asker)),
         {:ok, sources} <- sources(ctx, recipient) do
      now = DateTime.utc_now()

      {:ok,
       rows
       |> Enum.filter(&(&1.effect == "allow" and &1.caller == caller and standing?(&1, now)))
       |> Enum.flat_map(fn row ->
         case live_entry(row, sources) do
           nil -> []
           entry -> [{row.line, entry}]
         end
       end)
       |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))}
    else
      {:error, :none} -> {:ok, %{}}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _invalid} -> {:error, :invalid}
    end
  end

  @doc """
  Whether the context's recipient's standing answers allow the line `line`
  with no question: whether `standing/4` answers an allow.
  """
  @spec allows(Context.t(), String.t(), String.t(), Line.t()) ::
          {:ok, boolean()} | {:error, :invalid | :unavailable}
  def allows(%Context{} = ctx, reagent_ref, caller, line) do
    with {:ok, answer} <- standing(ctx, reagent_ref, caller, line),
         do: {:ok, match?(%{effect: "allow"}, answer)}
  end

  @doc """
  The standing answer of the context's recipient that decides the line
  `line` (`t:Prima.Question.Line.t/0`) of a run of the reagent at the
  release `reagent_ref` for the caller `caller` (its text; a schedule's
  for its next run): the first answer `ask/4` would give that line now, for
  a run that names no entry. `{:ok, answer}`, its row: an allow's of a
  `credential` or `secret` line that of the one allowed entry that is live
  and fits the need; `{:ok, nil}` when it would ask, or
  the run would have no recipient. A reference that is no reagent's
  release, a caller that is no caller's text, a turn's `tool` line, an
  `ask` line whose action or a `credential` or `secret` line whose need
  the release does not declare is `{:error, :invalid}`, and a store that
  cannot answer `{:error, :unavailable}`. An `http` or `storage` line is
  taken as given, as `ask/4` takes it: the host holds it to the manifest
  before it asks. What a reader asks before it runs a reagent that must
  open no card, and what a page says of a line before a run asks.
  """
  @spec standing(Context.t(), String.t(), String.t(), Line.t()) ::
          {:ok, map() | nil} | {:error, :invalid | :unavailable}
  def standing(%Context{} = ctx, reagent_ref, caller, line)
      when is_binary(reagent_ref) and is_binary(caller) do
    with true <- Line.line?(line) and not match?({:tool, _key}, line),
         {:ok, starter} <- Caller.decode(caller),
         {:ok, %{version: version} = reagent} when is_binary(version) <- reagent(reagent_ref),
         {:ok, recipient} <- asked(recipient(ctx)),
         {:ok, %{manifest: manifest}} <- release_row(ctx, reagent),
         {:ok, declared} <- declaration(manifest, line),
         digest = declared.digest || Line.digest(Line.encode(line)),
         one_run = if(match?({:schedule, _id}, starter), do: Caller.one_run(caller)),
         question = %{caller: caller, connection: nil, one_run: one_run},
         {:ok, rows} <- read(standing_rows(ctx, recipient, reagent)),
         {:ok, covered} <- covered(ctx, recipient, rows, line, digest, question, declared) do
      {:ok, Enum.find(rows, &(&1.id == covered[:standing_answer_id]))}
    else
      {:error, :none} -> {:ok, nil}
      {:error, :unavailable} -> {:error, :unavailable}
      _invalid -> {:error, :invalid}
    end
  end

  @doc """
  What a visit's run of the caller `caller` (its text) would use now of
  the context's recipient's standing answers for the reagent `publisher`
  and `name`, each line decided as `ask/4` decides it for a visit's run:
  an `http` or `storage` line by its one answer that stands now, for this
  caller exactly, under the line's own digest; a `credential` or `secret`
  line by this caller's deny, else by each allow that stands now and
  names one of the recipient's own active entries that fits the need
  declared by the release a visit's root runs, never a share given to the
  recipient. That release is the one the root's admission resolves for the
  caller's dependency (`Sanctum.Consent.Entries.get_entry/5`): the version
  `version` it pins, else the newest installed. An `ask` or `tool` line is
  no use. `{:ok, uses}`, each `%{line: text, effect: "allow" | "deny",
  entry: nil | %{vault_entry_id: id, name: name}}`; `{:ok, []}` for a
  reagent or pinned release not installed or a context with no recipient;
  `{:error, :invalid}` for a caller that is no caller's text;
  `{:error, :unavailable}` for a store that cannot answer.
  What a share's card lists (`Sanctum.Shares`).
  """
  @spec visit_uses(Context.t(), String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, [map()]} | {:error, :invalid | :unavailable}
  def visit_uses(%Context{} = ctx, publisher, name, version, caller)
      when is_binary(publisher) and is_binary(name) and (is_nil(version) or is_binary(version)) and
             is_binary(caller) do
    asker = %Prima.EntryRef{kind: @reagent, namespace: publisher, name: name}

    with {:ok, _caller} <- Caller.decode(caller),
         {:ok, recipient} <- asked(recipient(ctx)),
         {:ok, release} <- installed(Entries.get_entry(ctx, name, version, publisher, @reagent)),
         {:ok, rows} <- read(standing_rows(ctx, recipient, asker)),
         {:ok, sources} <- sources(ctx, recipient) do
      visit = owned(sources, :visit)

      {:ok,
       rows
       |> Enum.map(& &1.line)
       |> Enum.uniq()
       |> Enum.flat_map(&visit_use(rows, &1, caller, release.manifest, visit))}
    else
      {:error, :none} -> {:ok, []}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _invalid} -> {:error, :invalid}
    end
  end

  defp installed({:error, outage}) when Entries.is_outage(outage), do: {:error, :unavailable}
  defp installed({:error, _absent}), do: {:error, :none}
  defp installed({:ok, row}), do: {:ok, row}

  defp visit_use(rows, text, caller, manifest, sources) do
    digest = Line.digest(text)

    case Line.decode(text) do
      {:ok, {kind, _subject} = line} when kind in [:http, :storage] ->
        case covering(rows, line, digest, %{caller: caller}) do
          %{effect: effect} -> [%{line: text, effect: effect, entry: nil}]
          nil -> []
        end

      {:ok, {kind, _subject} = line} when kind in @with_entry ->
        own = own_live(rows, line, digest, %{caller: caller})

        with nil <- Enum.find(own, &(&1.effect == "deny")),
             {:ok, %{need: need}} <- declaration(manifest, line) do
          for {_row, c} <- allowed_pairs(own, candidates(sources, need, kind)),
              do: %{line: text, effect: "allow", entry: Map.put(identity(c), :name, c.name)}
        else
          %{effect: "deny"} -> [%{line: text, effect: "deny", entry: nil}]
          {:error, _undeclared} -> []
        end

      _ask_tool_or_unread ->
        []
    end
  end

  @doc """
  The own entries and shares a card of a `credential` or `secret` line
  (`kind`) would offer the context's recipient for the declared need
  `need` (`Prima.Manifest.Needs.from_manifest/1`'s), ranked as the module
  doc ranks them, whatever any answer allows: `{:ok, entries}`, `[]` when
  none fits. A context with no recipient is offered the athanor's own
  entries alone, since a share is offered to a person. What a reader says
  of whether a need can be met at all, before anything asks.
  """
  @spec offered_entries(Context.t(), map(), :credential | :secret) ::
          {:ok, [map()]} | {:error, :unavailable}
  def offered_entries(%Context{} = ctx, need, kind) when is_map(need) and kind in @with_entry do
    read_sources =
      case recipient(ctx) do
        {:ok, recipient} -> sources(ctx, recipient)
        :none -> own_sources(ctx)
        {:error, :unavailable} -> {:error, :unavailable}
      end

    case read_sources do
      {:ok, sources} -> {:ok, ranked(sources, need, kind, [])}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  What a question's words may hold, the rule `ask/4` and `ask_step/3`
  check a request's by: a `summary` of at most `summary_max` characters
  (code points) in which `summary_refuses` matches nothing, and an
  `operation` in which `operation_refuses` matches nothing. A caller that
  writes a question's words writes them to this rule.
  """
  @spec text_rule() :: %{
          summary_max: pos_integer(),
          summary_refuses: Regex.t(),
          operation_refuses: Regex.t()
        }
  def text_rule do
    %{
      summary_max: @summary_max,
      summary_refuses: @not_one_line,
      operation_refuses: @unprintable_but_lines
    }
  end

  @doc """
  Whether a question of the root run `root`, its own or a run's below it,
  waits on the context's recipient with a deadline no earlier than `until`.
  A store that cannot answer is `false`.
  """
  @spec root_waited?(Context.t(), String.t(), DateTime.t()) :: boolean()
  def root_waited?(%Context{} = ctx, root, %DateTime{} = until) when is_binary(root) do
    with {:ok, recipient} <- recipient(ctx),
         {:ok, rows} <- Store.list_open(Context.actor(ctx), recipient) do
      Enum.any?(
        rows,
        &(&1.root_execution_id == root and DateTime.compare(&1.deadline, until) != :lt)
      )
    else
      _none_or_unanswered -> false
    end
  end

  # ---------------------------------------------------------------------------
  # The person's side
  # ---------------------------------------------------------------------------

  @doc """
  The context's person's questions waiting on them in its athanor,
  `open` and `left`, soonest deadline first, each `%{ref, state, preview,
  entries, caller_name}` (`Prima.Question.Preview`); with `ref`, the one
  it names, if it is theirs and waiting. `caller_name` is the name the
  person reads for the schedule, webhook or API key that started the run
  (a schedule of their athanor, a webhook or key they made), nil for any
  other caller or one whose row is gone. `entries` are, for a `credential` or
  `secret` line, the own entries and shares the card offers, ranked as
  the module doc says, and `[]` for every other line. A preview names
  the person visiting when the question is a visit's, and says whether
  the tincture the run is of is shared now: an "always" on its line
  lets every visit through too. A question a turn asks, or a run of one,
  names the thread the turn works for, by its title as it is now.
  """
  @spec pending(Context.t(), String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def pending(%Context{} = ctx, ref \\ nil) when is_nil(ref) or is_binary(ref) do
    with :ok <- answerer(ctx),
         {:ok, rows} <- read(Store.list_open(Context.actor(ctx), ctx.user_id)),
         {:ok, shown} <- shown(ctx, for(row <- rows, is_nil(ref) or row.ref == ref, do: row)) do
      {:ok, shown}
    else
      {:error, reason} -> refusal(reason, ref)
    end
  end

  defp shown(ctx, rows) do
    with {:ok, shared} <- shared_tinctures(ctx),
         {:ok, callers} <- caller_names(ctx, rows),
         {:ok, threads} <- Store.thread_titles(Context.actor(ctx), Enum.map(rows, & &1.ref)) do
      visitors = visitor_names(ctx, rows)

      shown(
        ctx,
        rows,
        &preview(&1, Map.get(visitors, &1.visitor_id), shared, Map.get(threads, &1.ref)),
        &Map.get(callers, &1.caller)
      )
    end
  end

  defp shown(ctx, rows, preview, caller_name) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case offered(ctx, row) do
        {:ok, entries} ->
          shown = %{
            ref: row.ref,
            state: row.state,
            preview: preview.(row),
            entries: entries,
            caller_name: caller_name.(row)
          }

          {:cont, {:ok, [shown | acc]}}

        {:error, _} = refused ->
          {:halt, refused}
      end
    end)
    |> case do
      {:ok, shown} -> {:ok, Enum.reverse(shown)}
      refused -> refused
    end
  end

  @doc """
  Answer the context's person's waiting question `ref` with `answer`
  (`Prima.Question.Answer`), writing the standing answer it lasts as in
  the same transaction. A `credential` or `secret` line's allow names the
  entry it uses (`t:entry/0`), one the card offers; no other answer names
  one. `{:ok, row}`, the question as answered;
  `{:error, {:confirmation_required, _}}` when the answer needs a fresh
  confirmation not yet given; or a refusal.
  """
  @spec answer(Context.t(), String.t(), Answer.t(), entry() | nil) ::
          {:ok, map()} | {:error, term()}
  def answer(%Context{} = ctx, ref, %Answer{} = answer, entry \\ nil) when is_binary(ref) do
    actor = Context.actor(ctx)

    with :ok <- answerer(ctx),
         {:ok, row} <- own(Store.get(actor, ref), ref),
         :ok <- answerable(row, answer),
         {:ok, asker} <- asker(row.reagent_ref),
         {:ok, line} <- line(row),
         {:ok, chosen} <- chosen(ctx, row, line, answer, entry),
         {:ok, standing} <- lasting(row, asker, line, answer, chosen) do
      change =
        if widest?(standing),
          do:
            change("question.answer", asker, row.title, %{
              ref: ref,
              answer: Answer.to_json(answer),
              declaration_digest: standing.declaration_digest
            })

      # An answer that lasts is written only while a release of the
      # reagent still stands for it, held inside the write before any
      # proof is spent; one given once leaves no permission and needs none.
      confirmed(ctx, change, fn verify ->
        Store.answer(actor, ref, decision(answer.effect), standing,
          verify: fn -> with :ok <- declared_still(ctx, standing, :removed), do: verify.() end,
          entry: chosen
        )
      end)
      |> case do
        {:ok, %{covered: covered} = answered} ->
          Telemetry.question(ctx.instance, :answered, ctx.athanor_id, ctx.user_id, %{
            ref: answered.ref,
            expires_at: answered.deadline
          })

          covered_answered(ctx, covered)
          {:ok, Map.delete(answered, :covered)}

        {:error, reason} ->
          refusal(reason, ref)
      end
    else
      {:error, reason} -> refusal(reason, ref)
    end
  end

  @typedoc "What `answers/3` and `answers/1` list for one asker."
  @type standing_list :: %{
          answers: [map()],
          callers: [String.t()],
          names: %{String.t() => String.t()}
        }

  @doc """
  The context's person's standing answers for the reagent `publisher`
  and `name`, the callers its questions to them have had, and the name
  the person reads for each schedule, webhook or API key among the
  answers' callers and those, as a card names it (`pending/2`), with
  "(revoked)" or "(deleted)" after the name of one that is gone, whose
  runs still going its answer covers:
  `{:ok, %{answers: rows, callers: texts, names: %{text => name}}}`.
  """
  @spec answers(Context.t(), String.t(), String.t()) :: {:ok, standing_list()} | {:error, term()}
  def answers(%Context{} = ctx, publisher, name) when is_binary(publisher) and is_binary(name),
    do: listed(ctx, %Prima.EntryRef{kind: @reagent, namespace: publisher, name: name})

  @doc """
  The context's person's standing answers for Aqua's own tools, the
  `tool` lines the soul asks for them, as `answers/3` lists a reagent's.
  """
  @spec answers(Context.t()) :: {:ok, standing_list()} | {:error, term()}
  def answers(%Context{} = ctx) do
    {:ok, soul} = asker(Prima.AgentRef.soul_ref())
    listed(ctx, soul)
  end

  defp listed(ctx, %Prima.EntryRef{kind: kind, namespace: publisher, name: name}) do
    actor = Context.actor(ctx)

    with :ok <- answerer(ctx),
         {:ok, answers} <- read(Store.standing(actor, ctx.user_id, publisher, kind, name)),
         {:ok, callers} <- read(Store.callers(actor, ctx.user_id, publisher, kind, name)),
         {:ok, names} <-
           caller_names(ctx, answers ++ Enum.map(callers, &%{caller: &1}), &what_became/1) do
      {:ok,
       %{
         answers: answers,
         callers: callers,
         names: for({caller, name} <- names, is_binary(name), into: %{}, do: {caller, name})
       }}
    else
      {:error, reason} -> refusal(reason, nil)
    end
  end

  @doc """
  Set the context's person's standing answer `standing`
  (`Prima.Question.Standing`) for the line `line` (its text) of the
  installed reagent `publisher` and `name`, under `declaration_digest`,
  replacing the answer of the same caller and entry. For an `ask` line
  the digest is that of the action's name and title the person was shown
  (`Prima.Manifest.Asks.digest/1`), stored only when an installed version
  of the reagent declares the action with exactly those words, read
  through the entry-facts port, and refused otherwise, or when the port
  cannot answer. For a host line it is `Prima.Question.Line.digest/1`, an
  installed version of the reagent must be held, and the answer stands
  for one caller; a `credential` or `secret` line's allow names the own
  entry or share it allows (`t:entry/0`), one fitting the need the
  newest installed version declares. A caller of `unknown` is refused:
  it is covered only by an answer for any caller. `{:ok, row}`;
  `{:error, {:confirmation_required, _}}` for an allow, always, for any
  caller not yet confirmed; or a refusal.
  """
  @spec set(
          Context.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          Standing.t(),
          entry() | nil
        ) :: {:ok, map()} | {:error, term()}
  def set(
        %Context{} = ctx,
        publisher,
        name,
        line_text,
        declaration_digest,
        %Standing{} = standing,
        entry \\ nil
      )
      when is_binary(publisher) and is_binary(name) and is_binary(line_text) and
             is_binary(declaration_digest) do
    with :ok <- answerer(ctx),
         {:ok, line} <- reagent_line(line_text),
         :ok <- known_caller(standing.caller),
         :ok <- caller_for(line, standing.caller),
         :ok <- to_come(standing.until),
         {:ok, title, need} <-
           shown_declaration(ctx, publisher, name, line, declaration_digest),
         {:ok, chosen} <- set_entry(ctx, line, need, standing.effect, entry) do
      row =
        Map.merge(
          %{
            publisher: publisher,
            kind: @reagent,
            name: name,
            line: line_text,
            declaration_digest: declaration_digest,
            caller: Standing.caller_text(standing.caller),
            effect: Atom.to_string(standing.effect),
            until: standing.until
          },
          entry_columns(chosen)
        )

      change =
        if widest?(row),
          do:
            change("question.set", %{namespace: publisher, name: name}, title, %{
              publisher: publisher,
              name: name,
              line: line_text,
              standing: Standing.to_json(standing),
              declaration_digest: row.declaration_digest
            })

      # A release standing for the answer is held inside the write, before
      # any proof is spent: a removal or a republication in other words
      # either waits and its cleanup finds this answer, or came first and
      # refuses it.
      confirmed(ctx, change, fn verify ->
        Store.put_standing(Context.actor(ctx), row,
          verify: fn -> with :ok <- declared_still(ctx, row, :undeclared), do: verify.() end
        )
      end)
      |> case do
        {:ok, %{covered: covered} = stored} ->
          covered_answered(ctx, covered)
          {:ok, Map.delete(stored, :covered)}

        {:error, reason} ->
          refusal(reason, line_text)
      end
    else
      {:error, reason} -> refusal(reason, line_text)
    end
  end

  # The waiting questions a standing answer closed in its write, each
  # announced answered once that write committed.
  defp covered_answered(ctx, covered) do
    for %{ref: ref, user_id: user_id, deadline: deadline} <- covered do
      Telemetry.question(ctx.instance, :answered, ctx.athanor_id, user_id, %{
        ref: ref,
        expires_at: deadline
      })
    end

    :ok
  end

  @doc "Remove the context's person's standing answer `id`: `:ok`, or a refusal."
  @spec forget(Context.t(), String.t()) :: :ok | {:error, term()}
  def forget(%Context{} = ctx, id) when is_binary(id) do
    case answerer(ctx) do
      :ok ->
        case Store.delete_standing(Context.actor(ctx), id) do
          :ok -> :ok
          {:error, :not_found} -> {:error, {:not_found, "permission", id}}
          {:error, _unanswered} -> {:error, :unavailable}
        end

      {:error, reason} ->
        refusal(reason, id)
    end
  end

  @doc """
  The context's person's questions that can still be answered, `open`
  before their deadline and `left`, for their attention's refresh: each
  its `ref`, `label` and `opened_at`, as the `opened` announcement names
  them.
  """
  @spec waiting(Context.t()) ::
          {:ok, [%{ref: String.t(), label: String.t(), opened_at: DateTime.t()}]}
          | {:error, :unavailable | :no_athanor}
  def waiting(%Context{user_id: user_id} = ctx) when is_binary(user_id) and user_id != "" do
    case Store.list_open(Context.actor(ctx), user_id) do
      {:ok, rows} ->
        {:ok,
         for(
           row <- rows,
           row.state == "left" or answerable(row, nil) == :ok,
           do: %{ref: row.ref, label: label(row), opened_at: row.opened_at}
         )}

      {:error, :no_athanor} ->
        {:error, :no_athanor}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  def waiting(%Context{}), do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------
  # The decision
  # ---------------------------------------------------------------------------

  defp well_formed(run, ask_no, request) do
    with %{
           execution_id: execution_id,
           attempt_id: attempt_id,
           root_execution_id: root_id,
           reagent_ref: reagent_ref,
           release_digest: release_digest,
           caller: caller,
           deadline: %DateTime{}
         } <- run,
         true <- is_integer(ask_no) and ask_no > 0,
         true <- Enum.all?([execution_id, attempt_id, root_id, reagent_ref], &text?/1),
         true <- text?(release_digest) and Regex.match?(@release_digest, release_digest),
         {:ok, _caller} <- Caller.decode(caller),
         :ok <- well_formed(request),
         true <- not match?({:tool, _key}, request.line) do
      :ok
    else
      _malformed -> {:error, :invalid}
    end
  end

  defp well_formed_step(step, request) do
    with %{turn_id: turn_id, step_id: step_id, deadline: %DateTime{}} <- step,
         true <- text?(turn_id) and text?(step_id),
         :ok <- well_formed(request),
         {:tool, _key} <- request.line do
      :ok
    else
      _malformed -> {:error, :invalid}
    end
  end

  defp well_formed(request) do
    with %{
           line: line,
           summary: summary,
           operation: operation,
           masked: masked,
           request_digest: request_digest
         } <- request,
         true <- Line.line?(line) and action?(line),
         true <- text?(request_digest) and Regex.match?(@digest, request_digest),
         true <- is_boolean(masked),
         true <- summary?(summary),
         true <- operation?(operation),
         true <- connection?(Map.get(request, :connection)) do
      :ok
    else
      _malformed -> {:error, :invalid}
    end
  end

  defp action?({:ask, action}), do: Regex.match?(@action, action)
  defp action?(_line), do: true

  defp connection?(nil), do: true
  defp connection?(name), do: text?(name)

  defp text?(value), do: is_binary(value) and value != "" and String.valid?(value)

  defp summary?(summary) do
    %{summary_max: limit, summary_refuses: refuses} = text_rule()

    is_binary(summary) and String.valid?(summary) and
      length(String.codepoints(summary)) <= limit and not Regex.match?(refuses, summary)
  end

  defp operation?(operation) do
    %{operation_refuses: refuses} = text_rule()
    is_binary(operation) and String.valid?(operation) and not Regex.match?(refuses, operation)
  end

  # A run with no recipient asks nobody: its ask is refused with no row.
  defp asked({:ok, recipient}), do: {:ok, recipient}
  defp asked(:none), do: {:error, :none}
  defp asked({:error, :unavailable}), do: {:error, :unavailable}

  # A run's asker is a reagent: an `r:` reference, pinned to the running
  # version.
  defp reagent(reagent_ref) do
    case Prima.EntryRef.parse(reagent_ref) do
      {:ok, %Prima.EntryRef{kind: @reagent} = parsed} -> {:ok, parsed}
      _other -> {:error, :invalid}
    end
  end

  # Any asker: a reagent, or the soul for a turn's step.
  defp asker(ref) do
    soul = Prima.AgentRef.soul_ref()

    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{kind: @reagent} = parsed} -> {:ok, parsed}
      {:ok, %Prima.EntryRef{} = parsed} when ref == soul -> {:ok, parsed}
      _other -> {:error, :invalid}
    end
  end

  defp soul_caller, do: Caller.encode({:agent, Prima.AgentRef.soul_name()})

  # What the running release declares for the line: an `ask` line's
  # action with its title, a `credential` or `secret` line's need, read
  # from the reagent's row at the run's version, holding the run's release
  # digest; every other line its text.
  defp declared(ctx, reagent, %{release_digest: running}, line) do
    case release_row(ctx, reagent) do
      {:ok, %{release_digest: ^running, manifest: manifest}} -> declaration(manifest, line)
      {:ok, _another_release} -> {:error, :invalid}
      {:error, _absent_or_unread} = refused -> refused
    end
  end

  # The reagent's row at its version: none is `invalid`, a store that
  # cannot answer `unavailable`.
  defp release_row(ctx, reagent) do
    case Entries.get_entry(ctx, reagent.name, reagent.version, reagent.namespace, @reagent) do
      {:ok, row} -> {:ok, row}
      {:error, outage} when Entries.is_outage(outage) -> {:error, :unavailable}
      {:error, _absent} -> {:error, :invalid}
    end
  end

  defp declaration(manifest, {:ask, action}) do
    with {:ok, decoded} <- Prima.Manifest.decode_strict(manifest),
         %{} = declared <- Enum.find(Asks.from_manifest(decoded), &(&1.name == action)) do
      {:ok, %{title: declared.title, digest: Asks.digest(declared)}}
    else
      _undeclared -> {:error, :invalid}
    end
  end

  defp declaration(manifest, {kind, _subject} = line) when kind in @with_entry do
    with {:ok, need} <- need(manifest, line) do
      {:ok, %{title: Atom.to_string(kind), digest: nil, need: need}}
    end
  end

  defp declaration(_manifest, {kind, _subject}),
    do: {:ok, %{title: Atom.to_string(kind), digest: nil}}

  # The need a `credential` or `secret` line names, as the manifest
  # declares it (`Prima.Manifest.Needs.from_manifest/1`).
  defp need(manifest, line) do
    name = need_name(line)

    with {:ok, decoded} <- Prima.Manifest.decode_strict(manifest),
         [_ | _] = needs <- Needs.from_manifest(decoded),
         %{} = need <- Enum.find(needs, &(&1.name == name)) do
      {:ok, need}
    else
      _undeclared -> {:error, :invalid}
    end
  end

  defp need_name({:credential, {need, _target}}), do: need
  defp need_name({:secret, need}), do: need

  defp run_question(run, ask_no, request, visitor) do
    %{
      execution_id: run.execution_id,
      attempt_id: run.attempt_id,
      root_execution_id: run.root_execution_id,
      ask_no: ask_no,
      release_digest: run.release_digest,
      reagent_ref: run.reagent_ref,
      caller: run.caller,
      deadline: run.deadline,
      connection: Map.get(request, :connection),
      visitor_id: visitor
    }
  end

  # The person a visit's run is for: the root's row's `visitor_id`, read
  # for every attempt of the run, a child's included, since a child's row
  # names none (`Arca.Schemas.Execution`). A root that cannot be read in
  # the context's athanor answers no ask.
  defp visitor(ctx, root_execution_id) do
    case Arca.Execution.get_tenant(Context.actor(ctx), root_execution_id) do
      %{id: ^root_execution_id, parent_execution_id: nil} = root -> {:ok, root.visitor_id}
      _unread -> {:error, :unavailable}
    end
  end

  defp admit(ctx, recipient, question, request, asker, declared) do
    line = Line.encode(request.line)
    digest = declared.digest || Line.digest(line)

    with {:ok, first} <-
           first_state(ctx, recipient, asker, request.line, digest, question, declared) do
      row =
        question
        |> Map.delete(:connection)
        |> Map.merge(first)
        |> Map.merge(%{
          ref: mint_ref(),
          user_id: recipient,
          request_digest: request.request_digest,
          line: line,
          title: declared.title,
          summary: request.summary,
          operation: request.operation,
          masked: request.masked
        })

      case Store.admit(Context.actor(ctx), row) do
        {:ok, %{state: state} = admitted} when state in ["open", "left"] ->
          Telemetry.question(ctx.instance, :opened, ctx.athanor_id, recipient, %{
            ref: admitted.ref,
            expires_at: admitted.deadline,
            opened_at: admitted.opened_at,
            label: label(admitted)
          })

          held(admitted)

        {:ok, admitted} ->
          with_entry(held(admitted), first)

        # A racing admission of the same key won: its row answers.
        {:error, :exists} when is_map_key(question, :attempt_id) ->
          case find(ctx, question.attempt_id, question.ask_no, request.request_digest) do
            {:error, :changed} -> invalid()
            :none -> unavailable()
            held -> held
          end

        {:error, _closed_or_unanswered} ->
          unavailable()
      end
    else
      {:error, :unavailable} -> unavailable()
    end
  end

  # The entry a covered `credential` or `secret` line uses is the one the
  # decision chose, whatever the row's columns say.
  defp with_entry({:answer, :allowed}, %{entry: entry}), do: {:answer, {:allowed, entry}}
  defp with_entry(held, _first), do: held

  # The first that applies: a standing answer that covers the line, or
  # the question opens, `open` for a watched run and `left` for any other.
  defp first_state(ctx, recipient, asker, line, digest, question, declared) do
    with {:ok, rows} <- read(standing_rows(ctx, recipient, asker)),
         {:ok, one_run} <- one_run(ctx, question, rows),
         question = Map.put(question, :one_run, one_run),
         {:ok, covered} <- covered(ctx, recipient, rows, line, digest, question, declared) do
      {:ok, first(covered, unanswered(ctx, visit(question)))}
    end
  end

  # The caller an answer for this run alone is kept under, looked up only
  # where the schedule has one: the occurrence the run's root was started for.
  defp one_run(ctx, %{caller: caller, root_execution_id: root}, rows) do
    if Enum.any?(rows, &String.starts_with?(&1.caller, caller <> "/")) do
      case Arca.ScheduleOccurrences.of_execution(Context.actor(ctx), root) do
        {:ok, occurrence_id} -> {:ok, Caller.one_run(caller, occurrence_id)}
        :none -> {:ok, nil}
        {:error, _unread} -> {:error, :unavailable}
      end
    else
      {:ok, nil}
    end
  end

  defp one_run(_ctx, _step, _rows), do: {:ok, nil}

  # A covered line is decided; an uncovered one opens, naming the entry a
  # credential card is for when the run named one.
  defp first(%{state: _decided} = covered, _unanswered), do: covered
  defp first(nil, unanswered), do: unanswered
  defp first(%{} = columns, unanswered), do: Map.merge(unanswered, columns)

  # A visit's run is watched by its visitor and answered by its owner, who
  # is not watching: it stops at the line, as an unwatched run does.
  defp unanswered(_ctx, visitor) when is_binary(visitor), do: %{state: "left"}
  defp unanswered(%Context{origin: :interactive}, nil), do: %{state: "open"}
  defp unanswered(%Context{}, nil), do: %{state: "left"}

  # The visitor of the run a question is for, nil for any other run's.
  defp visit(question), do: Map.get(question, :visitor_id)

  defp standing_rows(ctx, recipient, asker) do
    Store.standing(Context.actor(ctx), recipient, asker.namespace, asker.kind, asker.name)
  end

  # A `credential` or `secret` line is covered by the pick; every other
  # line by its one standing answer.
  defp covered(ctx, recipient, rows, {kind, _subject} = line, digest, question, declared)
       when kind in @with_entry do
    with {:ok, sources} <- sources(ctx, recipient) do
      sources = owned(sources, visit(question))
      candidates = candidates(sources, declared.need, kind)
      {:ok, pick(rows, line, digest, question, candidates, gone?(question, sources))}
    end
  end

  defp covered(_ctx, _recipient, rows, line, digest, question, _declared) do
    case covering(rows, line, digest, question) do
      %{effect: effect, id: id} -> {:ok, %{state: decided_state(effect), standing_answer_id: id}}
      nil -> {:ok, nil}
    end
  end

  # The standing answer that covers `line` for `caller`: the same line, a
  # deadline to come, for an allow the digest of the declaration it was
  # given under. A declared `ask`'s falls back to an answer for any
  # caller, an unknown caller's only to that one; every other line's is
  # its exact caller's alone.
  defp covering(rows, line, digest, question) do
    own = List.first(own_live(rows, line, digest, question))

    case line do
      {:ask, _action} ->
        own || Enum.find(live(rows, line, digest), &(&1.caller == Caller.any()))

      _host_or_tool ->
        own
    end
  end

  defp live(rows, line, digest) do
    text = Line.encode(line)
    now = DateTime.utc_now()

    Enum.filter(rows, fn row ->
      row.line == text and standing?(row, now) and
        (row.effect == "deny" or row.declaration_digest == digest)
    end)
  end

  defp standing?(row, now), do: is_nil(row.until) or DateTime.compare(row.until, now) == :gt

  # Which entry a `credential` or `secret` line uses: this caller's deny
  # refuses it; a named entry that is gone asks, as for a first use, so no
  # answer for another entry stands in for it; a named entry that fits is
  # used when allowed and asked for otherwise; unnamed, the one allowed
  # entry is used, and none or several ask. An allowed entry counts only
  # while it fits and is live.
  defp pick(rows, line, digest, question, candidates, gone?) do
    own = own_live(rows, line, digest, question)
    allowed = allowed_pairs(own, candidates)
    named = Enum.find(candidates, &(&1.source == "own" and &1.name == question.connection))

    cond do
      deny = Enum.find(own, &(&1.effect == "deny")) ->
        %{state: "denied", standing_answer_id: deny.id}

      gone? ->
        nil

      named ->
        case Enum.find(allowed, fn {_row, c} -> c == named end) do
          {row, c} -> allowed_state(row, c)
          nil -> entry_columns(identity(named))
        end

      match?([_], allowed) ->
        [{row, c}] = allowed
        allowed_state(row, c)

      true ->
        nil
    end
  end

  # The run names an entry and none of the recipient's own active entries
  # bears that name: it was revoked, deleted or stopped working after the
  # name was admitted. A live entry of that name that does not fit the
  # line leaves the line unnamed instead.
  defp gone?(%{connection: name}, sources) when is_binary(name),
    do: not Enum.any?(sources.own, &(&1.name == name))

  defp gone?(_question, _sources), do: false

  # The live rows for this run alone, else those of the caller exactly; an
  # unknown caller has none of its own.
  defp own_live(rows, line, digest, %{caller: caller} = question) do
    live = live(rows, line, digest)

    one_run = Enum.filter(live, &(&1.caller == Map.get(question, :one_run)))

    cond do
      one_run != [] -> one_run
      caller == Caller.encode(:unknown) -> []
      true -> Enum.filter(live, &(&1.caller == caller))
    end
  end

  # Each allow among `own` with the candidate it names.
  defp allowed_pairs(own, candidates),
    do: for(row <- own, row.effect == "allow", c <- candidates, held?(row, c), do: {row, c})

  defp allowed_state(row, candidate) do
    entry = identity(candidate)

    Map.merge(%{state: "allowed", standing_answer_id: row.id, entry: entry}, entry_columns(entry))
  end

  # A standing row names the candidate's own entry or share.
  defp held?(%{vault_entry_id: id}, %{source: "own", entry_id: id}) when is_binary(id), do: true
  defp held?(%{share_id: id}, %{source: "share", share_id: id}) when is_binary(id), do: true
  defp held?(_row, _candidate), do: false

  defp decided_state("allow"), do: "allowed"
  defp decided_state("deny"), do: "denied"

  # What a row answers its asking run or turn. A `left` question was asked
  # of nobody watching; one its run's end closed is answered lost. A
  # turn's step question open past its deadline can no longer be answered:
  # its turn takes it as left.
  defp held(%{state: "open", turn_id: turn_id, ref: ref, deadline: deadline})
       when is_binary(turn_id) do
    if DateTime.compare(deadline, DateTime.utc_now()) == :gt,
      do: {:pending, ref},
      else: {:answer, :asked}
  end

  defp held(%{state: "open", ref: ref}), do: {:pending, ref}
  defp held(%{state: "left"}), do: {:answer, :asked}
  defp held(%{state: "allowed"} = row), do: {:answer, allowed(row)}
  defp held(%{state: "denied"}), do: {:answer, :denied}
  defp held(%{state: "none", none_reason: "invalid"}), do: invalid()
  defp held(_none_or_ended), do: unavailable()

  defp allowed(row) do
    case {Map.get(row, :vault_entry_id), Map.get(row, :share_id)} do
      {id, _} when is_binary(id) -> {:allowed, %{vault_entry_id: id}}
      {_, id} when is_binary(id) -> {:allowed, %{share_id: id}}
      _none -> :allowed
    end
  end

  defp invalid, do: {:answer, {:none, :invalid}}
  defp unavailable, do: {:answer, {:none, :unavailable}}

  # 144 random bits, URL-safe: a question's public name.
  defp mint_ref, do: "q_" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  # ---------------------------------------------------------------------------
  # Entries
  # ---------------------------------------------------------------------------

  # What a line's entries are read from: the athanor's active entries,
  # the shares offered to the recipient (none for a recipient who does
  # not stand) and the athanor's default per provider.
  defp sources(ctx, recipient) do
    with {:ok, own} <- read(Sanctum.Vault.list(ctx)),
         {:ok, defaults} <- read(Sanctum.Vault.defaults(ctx)),
         {:ok, shares} <- offered_shares(%{ctx | user_id: recipient}) do
      {:ok,
       %{own: Enum.filter(own, &(&1.status == "active")), shares: shares, defaults: defaults}}
    end
  end

  # The athanor's own entries and defaults, with no share: what a context
  # with no recipient is offered.
  defp own_sources(ctx) do
    with {:ok, own} <- read(Sanctum.Vault.list(ctx)),
         {:ok, defaults} <- read(Sanctum.Vault.defaults(ctx)) do
      {:ok, %{own: Enum.filter(own, &(&1.status == "active")), shares: [], defaults: defaults}}
    end
  end

  # A visit's run uses its owner's own entries alone: a share given to the
  # owner is theirs to use, never passed on to the person visiting, so no
  # answer naming one counts, and no card of it offers one.
  defp owned(sources, nil), do: sources
  defp owned(sources, _visitor), do: %{sources | shares: []}

  defp offered_shares(ctx) do
    case Sanctum.Shares.offered_with_use(ctx) do
      {:ok, shares} -> {:ok, shares}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _no_standing} -> {:ok, []}
    end
  end

  # A standing row's entry while it is live, with its name.
  defp live_entry(%{vault_entry_id: id}, sources) when is_binary(id) do
    case Enum.find(sources.own, &(&1.id == id)) do
      nil -> nil
      own -> %{vault_entry_id: id, name: own.name}
    end
  end

  defp live_entry(%{share_id: id}, sources) when is_binary(id) do
    case Enum.find(sources.shares, &(&1.id == id)) do
      nil -> nil
      share -> %{share_id: id, name: shared_name(share.owner)}
    end
  end

  defp live_entry(_row, _sources), do: nil

  # The entries a card offers for `need` (`Prima.Manifest.Needs.from_manifest/1`'s)
  # on a line of `kind`, each marked `allowed` when one of `allowed` names
  # it and `suggested` when it is the athanor's default for the need's
  # provider: the allowed first, then the grant sheet's order, the need's
  # own provider label first, an exact fit before a wildcard one, an own
  # entry before a share, then name and id, so the order is total. A
  # candidate is one `Sanctum.VaultReader.fit/3` admits on the line's
  # kind, the fit the attach checks again at use, so a picked entry never
  # asks its line again for not fitting. A `secret` line, whose material
  # the reagent reads itself, is met by a disclosed own entry alone.
  defp ranked(sources, need, kind, allowed) do
    default = Map.get(sources.defaults, need.qualifier)

    sources
    |> candidates(need, kind)
    |> Enum.map(fn candidate ->
      entry = identity(candidate)

      candidate
      |> Map.put(:allowed, entry in allowed)
      |> Map.put(:suggested, suggested?(default, entry))
    end)
    |> Enum.sort_by(&{not &1.allowed, rank(&1)})
  end

  defp suggested?(%{vault_entry_id: id}, %{vault_entry_id: id}), do: true
  defp suggested?(_default, _entry), do: false

  defp candidates(sources, need, kind) do
    reads_itself = kind == :secret or reads_itself?(need)

    own = Enum.flat_map(sources.own, &own_candidate(&1, need, kind, reads_itself))

    shares =
      if reads_itself,
        do: [],
        else: Enum.flat_map(sources.shares, &share_candidate(&1, need, kind))

    own ++ shares
  end

  # A need the reagent reads itself is met by a disclosed entry alone.
  defp reads_itself?(need), do: Needs.disclose_only?(need) or Map.get(need, :disclose) == true

  defp own_candidate(entry, need, kind, reads_itself) do
    candidate =
      %{
        source: "own",
        entry_id: entry.id,
        name: entry.name,
        provider: entry.provider_hint,
        fit: fit(need, entry),
        label_match: entry.provider_hint != "" and entry.provider_hint == need.qualifier
      }

    if candidate.fit != nil and fits?(entry, need, kind) and
         (not entry.attach_only or not reads_itself),
       do: [candidate],
       else: []
  end

  # A share is attach-only: it meets any need it fits that the reagent
  # does not read itself.
  defp share_candidate(share, need, kind) do
    candidate =
      %{
        source: "share",
        share_id: share.id,
        name: shared_name(share.owner),
        owner: share.owner,
        provider: share.provider_hint,
        fit: fit(need, share),
        label_match: share.provider_hint != "" and share.provider_hint == need.qualifier,
        used_today: Map.get(share, :used_today),
        person_daily: Map.get(share, :person_daily)
      }

    if candidate.fit != nil and fits?(share, need, kind),
      do: [candidate],
      else: []
  end

  # How an entry of the need's kind serves it by where it may go
  # (`Prima.Manifest.Needs.fit/2`): "exact", "wildcard", or nil.
  defp fit(%{kind: kind} = need, %{kind: kind, destination: %{} = map}) do
    with {:ok, destination} <- Prima.Destination.from_map(map),
         fit when fit in [:exact, :wildcard] <- Needs.fit(need, destination) do
      Atom.to_string(fit)
    else
      _none -> nil
    end
  end

  defp fit(_need, _entry), do: nil

  # The one fit a credential line's entry is held to, at the card and at
  # the attach (`Sanctum.VaultReader.fit/3`), on the declared need: its
  # provider (its type's qualifier), fields and scopes.
  defp fits?(entry_or_share, need, kind) do
    Sanctum.VaultReader.fits?(
      entry_or_share,
      %{provider: need.qualifier, fields: need.fields, scopes: need.scopes},
      kind
    )
  end

  defp rank(candidate) do
    {not candidate.label_match, candidate.fit == "wildcard", source_rank(candidate.source),
     candidate.name, candidate_id(candidate)}
  end

  defp source_rank("own"), do: 0
  defp source_rank("share"), do: 1

  defp candidate_id(candidate), do: Map.get(candidate, :entry_id) || Map.get(candidate, :share_id)

  defp identity(%{source: "own", entry_id: id}), do: %{vault_entry_id: id}
  defp identity(%{source: "share", share_id: id}), do: %{share_id: id}

  defp entry_columns(nil), do: %{}
  defp entry_columns(%{vault_entry_id: id}), do: %{vault_entry_id: id}
  defp entry_columns(%{share_id: id}), do: %{share_id: id}

  # What a person reads a key shared with them as: whose it is, never the
  # owner's name for the entry.
  defp shared_name(owner), do: "Shared by " <> owner

  # The entries a waiting question's card offers: for a `credential` or
  # `secret` line, every one fitting the need the asking release
  # declares, ranked, the ones this caller's answers allow first, the
  # one its run named marked; none when the release can no longer be
  # read. A waiting row names an entry only as its run's connection.
  defp offered(ctx, row) do
    with {:ok, {kind, _subject} = line} when kind in @with_entry <- line(row),
         {:ok, reagent} <- reagent(row.reagent_ref),
         {:ok, %{need: need}} <- declared(ctx, reagent, row, line),
         {:ok, sources} <- sources(ctx, ctx.user_id),
         {:ok, rows} <- read(standing_rows(ctx, ctx.user_id, reagent)) do
      sources = owned(sources, row.visitor_id)

      allowed =
        for r <- live(rows, line, Line.digest(row.line)),
            r.effect == "allow" and r.caller == row.caller,
            entry = allowed_identity(r),
            do: entry

      named = allowed_identity(row)
      {:ok, Enum.map(ranked(sources, need, kind, allowed), &card_entry(&1, named))}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _no_entries -> {:ok, []}
    end
  end

  defp allowed_identity(%{vault_entry_id: id}) when is_binary(id), do: %{vault_entry_id: id}
  defp allowed_identity(%{share_id: id}) when is_binary(id), do: %{share_id: id}
  defp allowed_identity(_row), do: nil

  defp card_entry(candidate, named) do
    candidate
    |> Map.take([
      :source,
      :name,
      :provider,
      :fit,
      :owner,
      :used_today,
      :person_daily,
      :allowed,
      :suggested
    ])
    |> Map.merge(identity(candidate))
    |> Map.put(:named, identity(candidate) == named)
  end

  # The entry a person's answer names: a `credential` or `secret` line's
  # allow names one its card offers; no other answer names one.
  defp chosen(_ctx, _row, {kind, _subject}, %Answer{effect: :allow}, nil)
       when kind in @with_entry,
       do: {:error, :entry_required}

  defp chosen(ctx, row, {kind, _subject} = line, %Answer{effect: :allow}, entry)
       when kind in @with_entry do
    with {:ok, entry} <- entry(entry),
         {:ok, reagent} <- reagent(row.reagent_ref),
         {:ok, %{need: need}} <- fitting_declared(ctx, reagent, row, line),
         {:ok, sources} <- sources(ctx, ctx.user_id) do
      if Enum.any?(
           candidates(owned(sources, row.visitor_id), need, kind),
           &(identity(&1) == entry)
         ),
         do: {:ok, entry},
         else: {:error, :entry_not_offered}
    end
  end

  defp chosen(_ctx, _row, _line, _answer, nil), do: {:ok, nil}
  defp chosen(_ctx, _row, _line, _answer, _entry), do: {:error, :entry_not_offered}

  # The asking release is gone: no entry can be checked against its need.
  defp fitting_declared(ctx, reagent, row, line) do
    case declared(ctx, reagent, row, line) do
      {:ok, declared} -> {:ok, declared}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _gone} -> {:error, :removed}
    end
  end

  defp entry(%{vault_entry_id: id} = entry) when map_size(entry) == 1 and is_binary(id),
    do: {:ok, entry}

  defp entry(%{share_id: id} = entry) when map_size(entry) == 1 and is_binary(id),
    do: {:ok, entry}

  defp entry(_other), do: {:error, :entry_not_offered}

  # ---------------------------------------------------------------------------
  # The door
  # ---------------------------------------------------------------------------

  # A person who could give a proof, through their own session or a paired
  # device of theirs, in an athanor.
  defp answerer(%Context{} = ctx) do
    if Pairing.can_confirm?(ctx) and Prima.PersonId.person?(ctx.user_id) and
         is_binary(ctx.athanor_id) and ctx.athanor_id != "",
       do: :ok,
       else: {:error, :unauthenticated}
  end

  # An `open` question, its deadline to come, takes any answer; a `left`
  # one, whatever its deadline, an allow always or a no. The store reads
  # both again under its lock, so a confirmation is never asked for a
  # question past answering.
  defp answerable(%{state: "open", deadline: deadline}, _answer) do
    if DateTime.compare(deadline, DateTime.utc_now()) == :gt, do: :ok, else: {:error, :closed}
  end

  defp answerable(%{state: "left"}, %Answer{effect: :deny}), do: :ok
  defp answerable(%{state: "left"}, %Answer{effect: :allow, lasts: :always}), do: :ok
  defp answerable(%{state: "left"}, %Answer{}), do: {:error, :left_lasting}
  defp answerable(_decided, _answer), do: {:error, :closed}

  defp own({:ok, row}, _ref), do: {:ok, row}
  defp own({:error, :not_found}, ref), do: {:error, {:not_found, "question", ref}}
  defp own({:error, _unanswered}, _ref), do: {:error, :unavailable}

  defp read({:ok, rows}), do: {:ok, rows}
  defp read({:error, _unanswered}), do: {:error, :unavailable}

  defp line(%{line: text}) do
    case Line.decode(text) do
      {:ok, line} -> {:ok, line}
      {:error, _unknown} -> {:error, :invalid}
    end
  end

  # A line a reagent raises: any but a turn's `tool`.
  defp reagent_line(text) do
    case Line.decode(text) do
      {:ok, {:tool, _key}} ->
        {:error, :unknown_line}

      {:ok, {:ask, _action} = line} ->
        if action?(line), do: {:ok, line}, else: {:error, :undeclared}

      {:ok, line} ->
        {:ok, line}

      {:error, _unknown} ->
        {:error, :unknown_line}
    end
  end

  defp decision(:allow), do: "allowed"
  defp decision(:deny), do: "denied"

  # The standing answer a card's answer writes, or nil for one given once.
  defp lasting(_row, _asker, _line, %Answer{lasts: :once}, _entry), do: {:ok, nil}

  defp lasting(row, asker, line, %Answer{effect: effect, lasts: lasts, covers: covers}, entry) do
    until = with {:until, time} <- lasts, do: time

    with :ok <- to_come(if lasts == :always, do: nil, else: until),
         {:ok, caller} <- covered_caller(covers, line, row.caller) do
      {:ok,
       Map.merge(
         %{
           publisher: asker.namespace,
           kind: asker.kind,
           name: asker.name,
           line: row.line,
           declaration_digest: standing_digest(line, row),
           caller: caller,
           effect: Atom.to_string(effect),
           until: if(lasts == :always, do: nil, else: until)
         },
         entry_columns(entry)
       )}
    end
  end

  defp standing_digest({:ask, action}, row), do: Asks.digest(%{name: action, title: row.title})
  defp standing_digest(_line, row), do: Line.digest(row.line)

  # A host or tool line's answer stands for its caller alone.
  defp covered_caller(:any_caller, {:ask, _action}, _caller), do: {:ok, Caller.any()}
  defp covered_caller(:any_caller, _line, _caller), do: {:error, :exact_caller}

  defp covered_caller(:this_caller, _line, caller) do
    if caller == Caller.encode(:unknown),
      do: {:error, :unknown_caller},
      else: {:ok, caller}
  end

  defp known_caller(:unknown), do: {:error, :unknown_caller}
  defp known_caller(_caller), do: :ok

  defp caller_for({:ask, _action}, _caller), do: :ok
  defp caller_for(_line, :any), do: {:error, :exact_caller}
  defp caller_for(_line, _caller), do: :ok

  defp to_come(nil), do: :ok

  defp to_come(%DateTime{} = until) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt, do: :ok, else: {:error, :until_passed}
  end

  # A set allow of a `credential` or `secret` line names the entry it
  # allows, one fitting the need the newest installed version declares;
  # no other answer names one.
  defp set_entry(ctx, {kind, _subject}, need, :allow, entry) when kind in @with_entry do
    with {:ok, entry} <- if(entry, do: entry(entry), else: {:error, :entry_required}),
         {:ok, sources} <- sources(ctx, ctx.user_id) do
      if Enum.any?(candidates(sources, need, kind), &(identity(&1) == entry)),
        do: {:ok, entry},
        else: {:error, :entry_not_offered}
    end
  end

  defp set_entry(_ctx, _line, _need, _effect, nil), do: {:ok, nil}
  defp set_entry(_ctx, _line, _need, _effect, _entry), do: {:error, :entry_not_offered}

  # The installed version of the reagent that stands for the line under
  # `digest`, and its title: for an `ask` line, one declaring the action
  # in exactly the words the person was shown, read through the
  # entry-facts port, the newest first, then each other installed
  # version, none declaring it so being `:undeclared`, whatever another
  # version says; for any other line, the newest installed version, and
  # `digest` the line's own. A port that cannot answer refuses.
  defp shown_declaration(ctx, publisher, name, line, digest) do
    with {:ok, newest} <- facts(Entries.get_latest(ctx, name, publisher, @reagent)) do
      case line do
        {:ask, action} ->
          case shown_in(newest, action, digest) do
            {:ok, shown} -> {:ok, shown, nil}
            :none -> shown_in_older(ctx, publisher, name, newest.version, action, digest)
          end

        _host ->
          host_declaration(newest, line, digest)
      end
    else
      {:error, :not_found} ->
        {:error, {:not_found, "reagent", Prima.EntryRef.build(@reagent, publisher, name)}}

      {:error, :unavailable} ->
        {:error, :unavailable}
    end
  end

  defp host_declaration(newest, {kind, _subject} = line, digest) do
    text = Line.encode(line)

    cond do
      digest != Line.digest(text) ->
        {:error, :undeclared}

      kind in @with_entry ->
        case need(newest.manifest, line) do
          {:ok, need} -> {:ok, text, need}
          {:error, _undeclared} -> {:error, :undeclared}
        end

      true ->
        {:ok, text, nil}
    end
  end

  # The other installed versions, each read through the port. The store
  # names which versions are installed; what each declares is the port's.
  defp shown_in_older(ctx, publisher, name, newest, action, digest) do
    case Arca.EntryStorage.list_entries(Context.actor(ctx),
           name: name,
           publisher: publisher,
           kind: @reagent,
           limit: :none
         ) do
      {:ok, rows} ->
        rows
        |> Enum.map(& &1.version)
        |> Enum.uniq()
        |> Enum.reject(&(&1 == newest))
        |> Enum.reduce_while({:error, :undeclared}, fn version, undeclared ->
          case facts(Entries.get_entry(ctx, name, version, publisher, @reagent)) do
            {:ok, row} ->
              case shown_in(row, action, digest) do
                {:ok, shown} -> {:halt, {:ok, shown, nil}}
                :none -> {:cont, undeclared}
              end

            {:error, :not_found} ->
              {:cont, undeclared}

            {:error, :unavailable} ->
              {:halt, {:error, :unavailable}}
          end
        end)

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp facts({:ok, row}), do: {:ok, row}
  defp facts({:error, outage}) when Entries.is_outage(outage), do: {:error, :unavailable}
  defp facts({:error, _absent}), do: {:error, :not_found}

  defp shown_in(%{manifest: manifest}, action, digest) do
    with {:ok, %{title: title, digest: ^digest}} <- declaration(manifest, {:ask, action}) do
      {:ok, title}
    else
      _other -> :none
    end
  end

  # The rule every standing answer for a reagent is written under: inside
  # its own write, an installed release of the reagent is held, for an
  # `ask` line one declaring its action under the digest it stores
  # (`Arca.EntryStorage.hold_declaring/6`), for any other line any. None
  # is `gone`, the door's own refusal. The soul's answers rest on no
  # release.
  defp declared_still(_ctx, nil, _gone), do: :ok
  defp declared_still(_ctx, %{kind: kind}, _gone) when kind != @reagent, do: :ok

  defp declared_still(ctx, standing, gone) do
    actor = Context.actor(ctx)

    held =
      case Line.decode(standing.line) do
        {:ok, {:ask, action}} ->
          Arca.EntryStorage.hold_declaring(
            actor,
            standing.publisher,
            standing.kind,
            standing.name,
            action,
            standing.declaration_digest
          )

        {:ok, _host} ->
          if Arca.EntryStorage.has_remaining_versions?(
               actor,
               standing.name,
               standing.publisher,
               standing.kind
             ),
             do: :ok,
             else: {:error, :not_found}

        {:error, _unknown} ->
          {:error, :not_found}
      end

    case held do
      :ok -> :ok
      {:error, :not_found} -> {:error, gone}
    end
  end

  # The widest answer: an allow, always, for any caller.
  defp widest?(%{effect: "allow", until: nil, caller: caller}), do: caller == Caller.any()
  defp widest?(_answer), do: false

  # The change a fresh confirmation binds: the operation, the answer as
  # written and the declaration's digest, with the reagent and the
  # action's title for its preview.
  defp change(operation, reagent, title, arguments) do
    %{
      operation: operation,
      arguments: arguments,
      resource: "#{reagent.namespace}.#{reagent.name}",
      details: %{"action" => title, "caller" => "any"}
    }
  end

  # A write with no confirmation to give runs as it is; one under
  # `:question_always_any` checks the proof first, consumes it inside
  # the write's transaction and announces it after the commit.
  defp confirmed(_ctx, nil, write), do: write.(fn -> :ok end)

  defp confirmed(ctx, change, write) do
    with :ok <- Authz.check(ctx, :question_always_any, change),
         {:ok, row} <- write.(fn -> Authz.consume(ctx, {:question_always_any, change}) end) do
      Authz.consumed(ctx)
      {:ok, row}
    end
  end

  # ---------------------------------------------------------------------------
  # Views and refusals
  # ---------------------------------------------------------------------------

  # The tinctures of the athanor shared now, by publisher and name: a
  # person's "always" on a line of one also lets every visit through.
  defp shared_tinctures(ctx) do
    case Arca.Shares.list(Context.actor(ctx)) do
      {:ok, shares} ->
        {:ok,
         for(%{status: "active", publisher: p, name: n} <- shares, is_binary(p), do: {p, n})
         |> MapSet.new()}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # The name the person reads for the schedule, webhook or API key that
  # started each run, read once per caller under the person's own scope:
  # a schedule of their athanor, a webhook or a key they made. Any other
  # caller, and one whose row is gone, has none; a store that cannot
  # answer refuses the read. `more` says of a row what follows its name.
  defp caller_names(ctx, rows, more \\ fn _row -> "" end) do
    callers = for %{caller: caller} <- rows, is_binary(caller), uniq: true, do: caller

    Enum.reduce_while(callers, {:ok, %{}}, fn caller, {:ok, names} ->
      case caller_name(ctx, caller, more) do
        {:ok, name} -> {:cont, {:ok, Map.put(names, caller, name)}}
        {:error, _unanswered} -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  defp caller_name(ctx, caller, more) do
    actor = Context.actor(ctx)

    case Caller.decode(caller) do
      {:ok, {:schedule, id}} ->
        name_of(Arca.CronSchedule.get(actor, elem(Caller.schedule(id), 0)), more)

      {:ok, {:webhook, id}} ->
        name_of(Arca.WebhookStorage.get_created_webhook(actor, ctx.user_id, id), more)

      {:ok, {:key, id}} ->
        name_of(Arca.ApiKeyStorage.get_created_key(actor, ctx.user_id, id), more)

      _unnamed ->
        {:ok, nil}
    end
  end

  defp name_of({:ok, %{name: name} = row}, more) when is_binary(name) and name != "",
    do: {:ok, name <> more.(row)}

  defp name_of({:ok, _unnamed}, _more), do: {:ok, nil}
  defp name_of({:error, :not_found}, _more), do: {:ok, nil}
  defp name_of({:error, _unanswered} = refused, _more), do: refused

  defp what_became(%{status: "deleted"}), do: " (deleted)"
  defp what_became(%{revoked: true}), do: " (revoked)"
  defp what_became(%{enabled: false}), do: " (revoked)"
  defp what_became(_standing), do: ""

  # Each distinct visitor's name, read once, as people are named.
  defp visitor_names(ctx, rows) do
    visitors = for %{visitor_id: id} <- rows, is_binary(id), uniq: true, do: id
    Map.new(visitors, &{&1, Sanctum.Tenancy.Users.public_name(ctx.instance, &1)})
  end

  # Whether the run's caller is a tincture of the athanor shared now.
  defp shared?(caller, shared) do
    with {:ok, {:tincture, ref}} <- Caller.decode(caller),
         {:ok, %Prima.EntryRef{namespace: publisher, name: name}} <-
           Prima.EntryRef.parse("t:" <> ref) do
      MapSet.member?(shared, {publisher, name})
    else
      _other -> false
    end
  end

  defp preview(row, visitor, shared, thread) do
    {:ok, asker} = Prima.EntryRef.parse(row.reagent_ref)

    %Preview{
      publisher: asker.namespace,
      name: asker.name,
      release_digest: row.release_digest,
      line: row.line,
      title: row.title,
      summary: row.summary,
      operation: row.operation,
      caller: row.caller,
      deadline: row.deadline,
      masked: row.masked,
      visitor: visitor,
      shared: shared?(row.caller, shared),
      thread: thread
    }
  end

  # What a person's attention lists: the asker's name, and an action's
  # title or the line.
  defp label(row) do
    {:ok, asker} = Prima.EntryRef.parse(row.reagent_ref)

    case Line.decode(row.line) do
      {:ok, {:ask, _action}} -> "#{asker.name} wants to #{row.title}"
      _line -> "#{asker.name}: #{row.line}"
    end
  end

  defp refusal(:closed, _ref),
    do: refused(:conflict, :not_pending, "This question is no longer waiting for an answer")

  defp refusal(:left_lasting, _ref),
    do:
      refused(
        :conflict,
        :left_lasting,
        "The run that asked has stopped, so this question takes always or no"
      )

  defp refusal(:exact_caller, _ref),
    do:
      refused(
        :invalid_argument,
        :exact_caller,
        "An answer for this line stands only for the caller that asked"
      )

  defp refusal(:entry_required, _ref),
    do:
      refused(
        :invalid_argument,
        :entry_required,
        "Allowing this credential names the entry it uses"
      )

  defp refusal(:entry_not_offered, _ref),
    do:
      refused(
        :invalid_argument,
        :entry_not_offered,
        "That entry is not one this question can use"
      )

  defp refusal(:unknown_line, _ref),
    do: refused(:invalid_argument, :unknown_line, "That is not a line a reagent asks about")

  defp refusal(:unknown_caller, _ref),
    do:
      refused(
        :invalid_argument,
        :unknown_caller,
        "Who started this run is not known, so an answer can stand only for any caller"
      )

  defp refusal(:until_passed, _ref),
    do: refused(:invalid_argument, :until_passed, "An answer can last only until a time to come")

  defp refusal(:undeclared, line),
    do:
      refused(
        :invalid_argument,
        :undeclared,
        "No installed version of this reagent asks #{inspect(line)} in the words you were shown"
      )

  defp refusal(:removed, _ref),
    do:
      refused(
        :conflict,
        :removed,
        "No installed version asks for this permission in these words, so this answer " <>
          "cannot be kept. You can still allow it once, or not allow it."
      )

  defp refusal(:unauthenticated, _ref),
    do:
      refused(
        :unauthenticated,
        :unauthenticated,
        "Only a person signed in here, or on a device of theirs, can answer a reagent"
      )

  defp refusal(:invalid, _ref), do: refusal(:unavailable, nil)
  defp refusal(:unavailable, _ref), do: {:error, :unavailable}
  defp refusal(reason, _ref), do: {:error, reason}

  defp refused(class, reason, message),
    do: {:error, %Prima.Refusal{class: class, reason: reason, message: message}}
end
