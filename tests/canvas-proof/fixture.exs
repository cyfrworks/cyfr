# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What the canvas proof puts in its running server beyond the release
# fixture's shared commands (tests/release-boot/fixture.exs), evaluated
# inside it by `bin/cyfr rpc` (tests/canvas-proof/run.sh). The file
# evaluates to a function of the argument list; each command prints nothing
# and answers one line, `CANVAS=` and a JSON object. Every command takes
# the session token of the fixture's person and acts in the athanor that
# session is focused on.
#
# Everything the person does goes through the release fixture's `console`
# command, the console's own path through the gate: writing a canvas
# (`canvas.write`) is that. The rest stands in for what a person cannot
# do from a browser and a run would otherwise do, and starts no execution:
#
#   source TOKEN NAME
#       The feed source `r:local.NAME` at 1.0.0, published through
#       `Compendium.Registry.publish_bytes/4` as the suite's reagent guest
#       (apps/cyfr/test/support/test_wasm/guests/reagent.wasm, with its WIT
#       folder guests/wit/reagent/ as the unit's `wit/`, as
#       `Cyfr.Test.Guests.unit_files(:reagent)` reads it in the suite), whose
#       one function,
#       `api#run`, answers `{"ran": true}`, which is outside the feed's
#       result shape, so a fire's result is refused and a feed's result is
#       only ever one the fixture accepts. Its manifest's `results` declares
#       the shape of `api#run`'s result: a symbol's price and its candles.
#       Beside it, its owner profile, active, and its head consent, minted
#       through Arca's one profile mint as a person's grant leaves one.
#       Answers the reference and the profile id.
#
#   ungranted TOKEN NAME
#       `r:local.NAME` at 1.0.0, the suite's reagent guest published as
#       `source` publishes it, with no profile: a reagent installed and not
#       granted, which no frame opens, for the markets canvas's grant
#       control to ask for. Answers the reference.
#
#   schedule TOKEN NAME
#       A schedule NAME of the person's, paused so no fire of it ever runs,
#       written as `Arca.CronSchedule` keeps one: the `request` step's
#       canvas asks the person to rename it. Answers its id.
#
#   schedule_name TOKEN ID
#       The schedule ID's name as its row reads now.
#
#   expire TOKEN
#       Every request waiting on the person, its expiry come now: the
#       shell that holds it (`Cyfr.Requests.waiting/3` lists it, and its
#       registration under its id names that shell) is sent the message
#       its own five-minute timer sends, so the request ends as an
#       undecided one does, without the proof waiting five minutes.
#       Answers the ids it expired.
#
#   thread TOKEN TITLE CANVAS
#       A workspace thread titled TITLE whose row names the canvas CANVAS
#       (a versionless tincture reference), made as Aqua's turn in the
#       person's daily thread makes one with `workspace.open` and names
#       its canvas with `workspace.canvas`: the person's ask accepted on
#       today's daily thread with the soul's turn
#       (`Arca.TurnStorage.accept_message/3`), the thread opened from that
#       turn (`Arca.TurnStorage.open_workspace/2`), and its canvas named
#       under the turn's fence (`Arca.ThreadStorage.name_workspace/4`),
#       whose commit announces the thread to the person's list, which
#       every open shell hears. The cell runs no Locus runtime, so the
#       opening's turn can never start; the opening is refused for good as
#       `Aqua.Crew` refuses an undeliverable one
#       (`Arca.TurnStorage.refuse_opening/4`), and the thread reads `error`,
#       not working, so a person's archive of it is admitted. The daily
#       thread's turn is left accepted: nothing runs it. Answers the
#       thread's id, title, canvas and state.
#
#   write TOKEN CANVAS KIND DESKTOP_JSON
#       A new version of the canvas CANVAS written with `canvas.write`,
#       through `console`: its page the files KIND names (below), on the
#       vanilla template, and DESKTOP_JSON the parts of its canvas block
#       (what it reads). Answers the console's answer.
#
#   accept TOKEN BINDING DATA_JSON
#       A fixed result accepted for the feed BINDING through the accept
#       path a fire takes once its run answered: the member slot read, the
#       feed's next seq claimed (`Arca.CronSchedule.claim_feed_seq/2`),
#       DATA, the function's result as a run answers it, accepted under
#       both (`Opus.Feeds.accept/5`), and the envelope the committed accept
#       answered published on the athanor's feeds topic. No run executes:
#       the result is DATA as given. Answers the accepted revision and its
#       time, never the result.
#
#   state TOKEN BINDING
#       The feed BINDING's row as `Arca.CronSchedule` reads it: its binding
#       id, whether it is live, its claimed and accepted seqs, the runs and
#       errors its fires recorded, and its `next_run_at`, the cursor the
#       scheduler's claim of a fire advances, with the seconds until it is
#       due against the current UTC time.
#
#   bearer TOKEN REFERENCE
#       A real frame credential of another open, minted for the installed
#       tincture REFERENCE's version through the one production mint
#       (`Sanctum.TinctureAuth.mint_frame_credential/5`), on a frame id of
#       its own. The `policy` step posts with it on a canvas's own data
#       path, which refuses it `frame_path_mismatch` because its frame id is
#       not the path's, and on the shared data routes, which refuse a canvas
#       credential `canvas_path_required`; both refusals come before any
#       authority is read. Answers the bearer and its frame id; the proof
#       keeps neither in the record.
#
#   failed_fire TOKEN BINDING
#       The scheduler's own failed fire leaves a claim the fixture made
#       acceptable. BINDING is a feed bound at an interval of one minute
#       for this alone. The fixture claims a seq `s` under the member slot,
#       then waits, at most 150 seconds, until the scheduler's own fire at
#       a due minute has claimed a later seq and every fire's occurrence
#       has ended, both read through `Arca.CronSchedule`; the feed's
#       accepted seq must not have moved. It then accepts a fixed result
#       under `s` and the slot it read, which must answer an accepted
#       envelope. Answers the seqs, the fire's recorded outcome and the
#       accepted revision.
#
# The pages a written canvas runs (`write`'s KIND), each an ordinary HTML
# page on the vanilla template (`index.html` and `app.js`), which the
# SDK the controller injects into the page gives `window.cyfr`:
#
#   markets       reads the feed `candles` and draws its candles as its own
#                 SVG; a button the person presses calls `cyfr.press` on the
#                 feed's binding, another `cyfr.request` to rename the
#                 schedule the request step names, and `window.__canvas`
#                 offers the presses the activation step drives from a
#                 timer, the self-focus it records and each request's
#                 decision;
#   measure       one line of text: it reads no stream and becomes ready at
#                 once (the measurement opens it);
#   written       one line naming its own version, then ready;
#   broken-quiet  draws a line and never becomes ready: validation records
#                 `not_ready` at its deadline;
#   broken-die    throws from a timer before ready: validation records
#                 `died` (the SDK reports `failed` at stage `load`);
#   broken-crash  becomes ready, then reloads its own frame from a timer:
#                 shown live its frame loads a second time, which the bridge
#                 reports as `frame_gone`, the frame's death, which falls
#                 the canvas back to the shipped one. Its reload comes well
#                 after a
#                 validation frame is torn down, so validation activates it
#                 first.
#
# A step that does not answer `{:ok, _}` raises, and the rpc exits non-zero
# naming it.

# Its homes are a browser proof's, whose people's sessions are made at the
# browser address (tests/release-boot/fixture.exs `person`): each is
# established at the proxy listener.
fn args ->
  # The one CYFR this release has open: every command binds to it.
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    answer = fn map -> "CANVAS=" <> Jason.encode!(map) end

    establish = fn token ->
      {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :proxy)
      ctx
    end

    # The release fixture's `console`: the one definition of a console call.
    console = fn token, tool, arguments ->
      release = Path.expand("../release-boot/fixture.exs", __DIR__)
      {release_fixture, _} = Code.eval_file(release)
      "FIXTURE=" <> json = release_fixture.(["console", token, tool, Jason.encode!(arguments)])
      Jason.decode!(json)
    end

    candle_shape = %{
      "type" => "object",
      "fields" => %{
        "symbol" => %{"type" => "string", "max" => 16},
        "price" => %{"type" => "number"},
        "change" => %{"type" => "number", "nullable" => true},
        "at" => %{"type" => "time"},
        "candles" => %{
          "type" => "list",
          "max" => 500,
          "of" => %{
            "type" => "object",
            "fields" => %{
              "t" => %{"type" => "time"},
              "o" => %{"type" => "number"},
              "h" => %{"type" => "number"},
              "l" => %{"type" => "number"},
              "c" => %{"type" => "number"}
            },
            "required" => ["t", "o", "h", "l", "c"]
          }
        }
      },
      "required" => ["symbol", "price", "at"]
    }

    # The suite's reagent guest published as NAME with `manifest`: its
    # WebAssembly binary and its WIT folder, which registration reads beside
    # the binary as the unit's `wit/`. The release has no test support
    # modules, so the folder is read here as `Cyfr.Test.Guests` reads it.
    publish_guest = fn ctx, name, manifest ->
      guests = Path.expand("../../apps/cyfr/test/support/test_wasm/guests", __DIR__)
      wit_root = Path.join(guests, "wit/reagent")

      wit =
        for file <- Path.wildcard(Path.join(wit_root, "**/*.wit")),
            do: {["wit" | Path.split(Path.relative_to(file, wit_root))], File.read!(file)}

      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          File.read!(Path.join(guests, "reagent.wasm")),
          %{
            name: name,
            version: manifest["version"],
            publisher: "local",
            manifest: Jason.encode!(manifest)
          },
          unit_files: wit
        )
    end

    # The page an ordinary vanilla canvas serves: its head carries only its
    # own title (the controller puts the `<base>` and the SDK script first),
    # its body an empty `#root` the page's module fills, and its one module.
    index_html = fn title ->
      ~s(<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><title>) <>
        title <>
        ~s(</title></head><body><main id="root"></main>) <>
        ~s(<script type="module" src="app.js"></script></body></html>\n)
    end

    # Each written canvas's module, by the kind `write` is asked for. The
    # version a page draws is read from its own served path.
    version_from_url =
      ~S|const version = new URL(import.meta.url).pathname.split("/").filter(Boolean).slice(-2)[0]|

    modules = %{
      "markets" => ~S"""
      // A written canvas on the vanilla template: it reads the feed `candles`
      // and draws its candles as its own SVG, and presses the feed's refresh
      // action from a button the person clicks, and asks for a reagent's
      // grant from another. `window.__canvas` offers the presses and the
      // grant the activation and grant steps drive from a timer, so one can
      // leave with no person input, and the self-focus it records.
      const root = document.getElementById("root")
      root.innerHTML =
        '<h1>markets</h1><p id="seen">no result yet</p>' +
        '<svg id="chart" width="320" height="140"></svg>' +
        '<p><button id="press" type="button">Refresh</button>' +
        '<button id="press3" type="button">Refresh three</button>' +
        '<button id="later" type="button">Refresh later</button>' +
        '<button id="grant" type="button">Grant grant-target</button>' +
        '<button id="request" type="button">Request rename</button></p>' +
        '<button id="request-down" type="button" style="display:none">Request on press</button>'
      const chart = document.getElementById("chart")
      const seen = document.getElementById("seen")
      let binding = null
      const press = () => {
        if (!binding) return false
        cyfr.press(binding, "refresh")
        return true
      }
      document.getElementById("press").addEventListener("click", () => press())
      document.getElementById("press3").addEventListener("click", () => {
        press()
        press()
        press()
      })
      document.getElementById("later").addEventListener("click", () => setTimeout(() => press(), 8000))
      const grant = () => cyfr.grant("r:local.grant-target")
      document.getElementById("grant").addEventListener("click", () => grant())

      // The request step names the schedule; each request's id and decision
      // are kept, in the order they were asked.
      let target = null
      const decisions = []
      document.getElementById("request").addEventListener("click", () => requestNow())
      // The `card_double_click` step's button: it asks on the press's
      // pointerdown, before its click, where the step placed it.
      document.getElementById("request-down").addEventListener("pointerdown", () => requestNow())
      function requestNow() {
        if (target === null) return
        const asked = cyfr.request("schedule.update", { schedule_id: target.id, name: target.name })
        const entry = { requested: null, decision: null }
        decisions.push(entry)
        asked.requested.then((id) => {
          entry.requested = id
        })
        asked.then((decision) => {
          entry.decision = decision
        })
      }

      // The focus the `self_focus_quiet` step reads: at its timer, whether
      // the page held activation and its document focus before and after it
      // focused itself (`window` or `element`) or did nothing (`none`).
      const focusRecords = []

      function onEvent(event) {
        const data = event && event.data
        if (!data || data.feed !== "candles") return
        binding = data.binding
        seen.textContent = "revision " + data.revision + (data.refresh === true ? " (refresh)" : "")
        const candles = data.result && Array.isArray(data.result.candles) ? data.result.candles : []
        while (chart.firstChild) chart.removeChild(chart.firstChild)
        candles.forEach((_candle, i) => {
          const rect = document.createElementNS("http://www.w3.org/2000/svg", "rect")
          rect.setAttribute("class", "candle")
          rect.setAttribute("x", String(8 + i * 28))
          rect.setAttribute("y", "10")
          rect.setAttribute("width", "16")
          rect.setAttribute("height", "110")
          chart.appendChild(rect)
        })
      }

      // Keep the stream open: when the shell suspends the canvas its stream
      // closes, and when it is shown again it opens again from its refresh, so
      // a feed rebound while it was away reaches it as the new binding's latest.
      function follow() {
        cyfr.stream("feed.results", "candles", onEvent).then(
          (handle) => {
            const again = () => setTimeout(follow, 600)
            handle.closed.then(again, again)
          },
          () => setTimeout(follow, 600)
        )
      }
      follow()

      window.__canvas = Object.freeze({
        bound: () => binding !== null,
        current: () => binding,
        // A press sent from a timer, so it leaves no evaluation's user gesture
        // behind: with no person input near it, the shell drops it.
        pressAfter: (ms) => {
          setTimeout(() => press(), ms)
        },
        // A grant asked from a timer, with no person input near it.
        grantAfter: (ms) => {
          setTimeout(() => grant(), ms)
        },
        // The schedule the request button renames, and the name it asks for.
        target: (id, name) => {
          target = { id, name }
        },
        decisions: () => decisions.map((d) => ({ requested: d.requested, decision: d.decision })),
        // The canvas focuses itself and then presses from a timer: the
        // activation step records what each browser does with a press that
        // follows a click elsewhere and the canvas's own focus.
        scheduleFocusPress: (mode, ms) => {
          setTimeout(() => {
            if (mode === "window") {
              try {
                window.focus()
              } catch (_error) {
                /* denied */
              }
            } else if (mode === "element") {
              try {
                document.getElementById("press").focus()
              } catch (_error) {
                /* denied */
              }
            }
            press()
          }, ms)
        },
        // As scheduleFocusPress, with what the page held at its timer kept
        // (focusRecords); the step sets the timer past the activation the
        // evaluation that sets it gives.
        scheduleFocusQuiet: (mode, ms) => {
          setTimeout(() => {
            const active = () => (navigator.userActivation ? navigator.userActivation.isActive : null)
            const entry = { mode, active_before: active(), focus_before: document.hasFocus() }
            try {
              if (mode === "window") window.focus()
              else if (mode === "element") document.getElementById("press").focus()
            } catch (_error) {
              entry.threw = true
            }
            entry.focus_after = document.hasFocus()
            entry.element_focused = document.activeElement === document.getElementById("press")
            focusRecords.push(entry)
            press()
          }, ms)
        },
        focusRecords: () => focusRecords.slice(),
        // Places the request-on-press button over the viewport point
        // (x, y) of this frame, as a canvas may place any of its controls.
        placeRequestDown: (x, y) => {
          const el = document.getElementById("request-down")
          el.style.cssText = `display:block;position:fixed;left:${x - 80}px;top:${y - 30}px;width:160px;height:60px;z-index:9`
          return true
        }
      })
      cyfr.ready()
      """,
      "measure" => ~S"""
      // The measured canvas: one line of text, no stream, ready at once.
      document.getElementById("root").textContent = "measure"
      cyfr.ready()
      """,
      "written" => """
      // A written canvas that names its own version and becomes ready.
      #{version_from_url}
      document.getElementById("root").textContent = "written " + version
      cyfr.ready()
      """,
      "broken-quiet" => """
      // Never becomes ready: validation records `not_ready` at its deadline.
      #{version_from_url}
      document.getElementById("root").textContent = "broken " + version + " (quiet)"
      """,
      "broken-die" => """
      // Throws from a timer before ready: the SDK reports `failed` at stage
      // `load`, so validation records `died`.
      #{version_from_url}
      document.getElementById("root").textContent = "broken " + version + " (die)"
      setTimeout(() => {
        throw new Error("canvas-broken dies before ready")
      }, 0)
      """,
      "broken-crash" => """
      // Becomes ready, then reloads its own frame from a timer: shown live
      // the frame loads a second time, its death, which falls the canvas
      // back; a page that only throws after ready does not. The delay is
      // well past a validation frame's teardown, so validation activates
      // this version before any reload, and only the live frame dies.
      #{version_from_url}
      document.getElementById("root").textContent = "broken " + version + " (crash)"
      cyfr.ready()
      setTimeout(() => {
        location.reload()
      }, 2500)
      """
    }

    # The files `write` commits for a kind: the vanilla page's `index.html`
    # and its one module.
    canvas_files = fn kind ->
      module = Map.fetch!(modules, kind)
      %{"index.html" => index_html.(kind), "app.js" => module}
    end

    # The row's `next_run_at`: the cursor the scheduler's claim of a fire
    # advances, read as a UTC time whatever form the read gives it.
    cursor = fn
      %DateTime{} = at ->
        at

      %NaiveDateTime{} = at ->
        DateTime.from_naive!(at, "Etc/UTC")

      at when is_binary(at) ->
        case DateTime.from_iso8601(at) do
          {:ok, parsed, _offset} -> parsed
          _ -> nil
        end

      _ ->
        nil
    end

    feed_state = fn actor, binding ->
      case Arca.CronSchedule.get_feed(actor, binding) do
        {:ok, row} ->
          next = cursor.(Map.get(row, :next_run_at))

          %{
            live: true,
            fire_seq: row.feed_fire_seq,
            result_seq: row.feed_result_seq,
            runs: row.run_count,
            errors: row.error_count,
            next_run_at: next && DateTime.to_iso8601(next),
            next_run_in_s: next && DateTime.diff(next, DateTime.utc_now(), :millisecond) / 1000
          }

        {:error, :not_found} ->
          %{live: false}
      end
    end

    # The accept path a fire takes once its run answered, from the claim the
    # caller made under `slot`.
    accept_fixed = fn ctx, binding, seq, slot, data ->
      actor = Sanctum.Context.actor(ctx)

      {:ok, envelope} = Opus.Feeds.accept(ctx, binding, seq, data, slot)

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.feeds(actor),
          Cyfr.Bus.FeedPublished.new(actor, envelope)
        )

      envelope
    end

    case args do
      ["source", token, name] ->
        ctx = establish.(token)
        version = "1.0.0"
        reference = Prima.EntryRef.build("r", "local", name)

        publish_guest.(ctx, name, %{
          "name" => name,
          "version" => version,
          "publisher" => "local",
          "description" =>
            "The canvas proof's feed source: it declares its result's shape and answers none.",
          "results" => %{"api#run" => candle_shape}
        })

        profile_id = Prima.UUID7.generate_id("prof")
        policy = ~s({"canonical":"jcs-1","nodes":{}})

        {:ok, _} =
          Arca.ConsentStorage.mint_profile_with_revision(
            instance,
            %{
              id: profile_id,
              athanor_id: ctx.athanor_id,
              source_ref: reference,
              kind: "owner",
              label: "default",
              status: "active"
            },
            %{
              profile_id: profile_id,
              revision: 1,
              scope: "versionless",
              pinned_version: "",
              invoke_mode: "open_inert",
              shape_digest: "sha256:" <> String.duplicate("0", 64),
              commit_digest: "sha256:" <> String.duplicate("0", 64),
              blob_digest: Prima.Digest.sha256(policy),
              resolved_policy: policy,
              activation: Jason.encode!(%{}),
              granted_by: ctx.user_id,
              granted_via: "interactive"
            },
            []
          )

        answer.(%{reference: reference, profile_id: profile_id})

      ["ungranted", token, name] ->
        ctx = establish.(token)

        publish_guest.(ctx, name, %{
          "name" => name,
          "version" => "1.0.0",
          "publisher" => "local",
          "description" => "The canvas proof's reagent a canvas asks a grant for."
        })

        answer.(%{reference: Prima.EntryRef.build("r", "local", name)})

      ["schedule", token, name] ->
        ctx = establish.(token)
        actor = Sanctum.Context.actor(ctx)

        {:ok, row} =
          Arca.CronSchedule.create(actor, %{
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            name: name,
            cron_expression: "0 3 * * *",
            reference: "r:local.#{name}",
            resolved_reference: "r:local.#{name}:1.0.0",
            profile_id: "prof-#{name}",
            next_run_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
            cap: 0
          })

        {:ok, _paused} = Arca.CronSchedule.update(actor, row.id, %{status: "paused"})
        answer.(%{id: row.id})

      ["schedule_name", token, id] ->
        ctx = establish.(token)
        {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)
        answer.(%{name: row.name})

      ["expire", token] ->
        ctx = establish.(token)

        expired =
          for %{id: id} <- Cyfr.Requests.waiting(instance, ctx.athanor_id, ctx.user_id),
              [{shell, _held}] <- [Registry.lookup(Cyfr.Requests, id)] do
            send(shell, {:request_expired, id})
            id
          end

        answer.(%{expired: expired})

      # Two questions of a reagent `name` that declares two actions, each
      # opened by a running root of its own as the host hands an ask on
      # (`Sanctum.Questions.ask/4`), with no runner: the
      # `question_double_click` step's queue.
      ["questions", token, name] ->
        # A failure answers its message and the top of its stack (no
        # arguments), so the proof records why no question opened.
        try do
          ctx = establish.(token)

          unless match?(
                   {:ok, _},
                   Compendium.inspect_entry(
                     ctx,
                     Prima.EntryRef.build("r", "local", name, "1.0.0")
                   )
                 ) do
            publish_guest.(ctx, name, %{
              "name" => name,
              "version" => "1.0.0",
              "publisher" => "local",
              "description" => "The canvas proof's reagent whose questions the person answers.",
              "asks" => [
                %{"name" => "delete_table", "title" => "delete a table"},
                %{"name" => "delete_rows", "title" => "delete rows from a table"}
              ]
            })
          end

          reference = Prima.EntryRef.build("r", "local", name, "1.0.0")
          {:ok, %{"release_digest" => digest}} = Compendium.inspect_entry(ctx, reference)

          opened =
            for {action, summary} <- [
                  {"delete_table", "Drop the table users in the project acme"},
                  {"delete_rows", "Delete every row of the table orders in the project acme"}
                ] do
              id = Prima.UUID7.execution_id()

              {:ok, grant} =
                Sanctum.ExecutionStanding.capture(
                  Sanctum.Context.internal(ctx.instance,
                    athanor_id: ctx.athanor_id,
                    scope: :athanor
                  )
                )

              {:ok, %{attempt: attempt}} =
                Arca.Execution.admit(
                  ctx.instance,
                  %{
                    id: id,
                    root_execution_id: id,
                    reference: reference,
                    user_id: ctx.user_id,
                    athanor_id: ctx.athanor_id,
                    function: "api#run",
                    origin: :interactive
                  },
                  boot_id: "canvas-proof@fixture",
                  lease_until: DateTime.add(DateTime.utc_now(), 600, :second),
                  grant: grant,
                  verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
                )

              run = %{
                execution_id: id,
                attempt_id: attempt.attempt,
                root_execution_id: id,
                reagent_ref: reference,
                release_digest: digest,
                caller: "person",
                deadline: DateTime.add(DateTime.utc_now(), 600, :second)
              }

              request = %{action: action, summary: summary, operation: summary, masked: false}

              request =
                Map.put(
                  request,
                  :request_digest,
                  Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(request)),
                    case: :lower
                  )
                )

              {:pending, ref} =
                Sanctum.Questions.ask(%{ctx | origin: :interactive}, run, 1, request)

              %{ref: ref, action: action, execution_id: id, attempt_id: attempt.attempt}
            end

          answer.(%{questions: opened})
        rescue
          error ->
            answer.(%{
              error: Exception.message(error),
              at: __STACKTRACE__ |> Enum.take(4) |> Enum.map(&Exception.format_stacktrace_entry/1)
            })
        end

      # Each question's row as the store holds it: its state and answer.
      ["question_state", token, refs] ->
        ctx = establish.(token)

        states =
          for ref <- Jason.decode!(refs) do
            case Arca.Questions.get(Sanctum.Context.actor(ctx), ref) do
              {:ok, row} ->
                %{
                  ref: ref,
                  action: row.action,
                  state: row.state,
                  none_reason: row.none_reason,
                  standing: row.standing_answer_id != nil,
                  decided_at: row.decided_at
                }

              {:error, reason} ->
                %{ref: ref, error: inspect(reason)}
            end
          end

        answer.(%{questions: states})

      # The runs the questions were asked by, ended, so a question still
      # open is withdrawn and leaves the person's queue.
      ["questions_end", token, runs] ->
        ctx = establish.(token)

        ended =
          for %{"execution_id" => id, "attempt_id" => attempt} <- Jason.decode!(runs) do
            case Arca.Execution.record_end(
                   Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id),
                   id,
                   "cancelled",
                   %{completed_at: DateTime.utc_now(), duration_ms: 1},
                   attempt,
                   grant: :stored,
                   verify: fn _grant -> :ok end
                 ) do
              {:ok, %{closed_questions: closed}} ->
                :ok = Sanctum.Questions.ended(ctx.instance, ctx.athanor_id, closed, :withdrawn)
                %{execution_id: id, closed: length(closed)}

              other ->
                %{execution_id: id, error: inspect(other)}
            end
          end

        answer.(%{ended: ended})

      ["thread", token, title, canvas] ->
        ctx = establish.(token)
        actor = Sanctum.Context.actor(ctx)
        {:ok, daily} = Arca.ThreadStorage.daily(actor, Aqua.Day.today(ctx))
        ask = "Open a workspace thread for " <> title

        {:ok, %{message: asked, turn: turn}} =
          Arca.TurnStorage.accept_message(actor, daily.id, %{
            message: %{
              author: ctx.user_id,
              sent_by: Aqua.Runner.Admission.person(),
              content: ask
            },
            turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
          })

        opening_id = Prima.UUID7.generate_id("msg")

        {:ok, %{workspace: workspace}} =
          Arca.TurnStorage.open_workspace(actor, %{
            daily_id: daily.id,
            id: Prima.UUID7.generate_id("thread"),
            title: title,
            opened_from: asked.id,
            turn: %{id: turn.id, fence: turn.fence},
            opening: %{
              id: opening_id,
              author: ctx.user_id,
              content: ask,
              payload: %{"ask" => ask}
            },
            pointer: %{author: "aqua", sent_by: "aqua", content: title, payload: %{}},
            files: fn _thread, _opening -> {:ok, []} end,
            person_id: ctx.user_id,
            origin: :interactive
          })

        {:ok, named} =
          Arca.ThreadStorage.name_workspace(actor, turn.id, workspace.id, %{
            fence: turn.fence,
            canvas: canvas
          })

        {:ok, _refused} =
          Arca.TurnStorage.refuse_opening(actor, named.id, opening_id, %{
            summary: "the work could not start",
            person_id: ctx.user_id,
            origin: "interactive"
          })

        {:ok, thread} = Arca.ThreadStorage.get(actor, named.id)

        answer.(%{
          id: thread.id,
          title: thread.title,
          canvas: thread.canvas,
          state: thread.workspace_state
        })

      ["write", token, canvas, kind, desktop] ->
        {template, files} = {"vanilla", canvas_files.(kind)}

        arguments =
          Map.merge(Jason.decode!(desktop), %{
            "name" => canvas,
            "template" => template,
            "files" => files
          })

        answer.(console.(token, "canvas/write", arguments))

      ["accept", token, binding, data] ->
        ctx = establish.(token)
        {:ok, slot} = Arca.ControlPlane.member_slot(instance)
        {:ok, seq} = Arca.CronSchedule.claim_feed_seq(Sanctum.Context.actor(ctx), binding)
        envelope = accept_fixed.(ctx, binding, seq, slot, Jason.decode!(data))
        answer.(%{binding: binding, revision: envelope["revision"], at: envelope["at"]})

      ["state", token, binding] ->
        ctx = establish.(token)
        answer.(Map.put(feed_state.(Sanctum.Context.actor(ctx), binding), :binding, binding))

      ["bearer", token, reference] ->
        ctx = establish.(token)

        {:ok, %{"release_digest" => "sha256:" <> _ = digest, "manifest" => _}} =
          Compendium.inspect_entry(ctx, reference)

        {:ok, parsed} = Prima.EntryRef.parse(reference)
        ref = %{publisher: parsed.namespace, name: parsed.name, version: parsed.version}

        {:ok, revision} =
          Compendium.tincture_grant_revision(
            ctx,
            Prima.EntryRef.build("t", parsed.namespace, parsed.name, parsed.version)
          )

        frame_id = "frm_" <> Base.url_encode64(:crypto.strong_rand_bytes(15), padding: false)

        {:ok, minted} =
          Sanctum.TinctureAuth.mint_frame_credential(ctx, ref, digest, revision, frame_id)

        answer.(%{bearer: minted.credential, frame: frame_id})

      ["failed_fire", token, binding] ->
        ctx = establish.(token)
        actor = Sanctum.Context.actor(ctx)
        {:ok, slot} = Arca.ControlPlane.member_slot(instance)
        {:ok, claimed} = Arca.CronSchedule.claim_feed_seq(actor, binding)
        %{live: true, result_seq: accepted_before} = feed_state.(actor, binding)
        started = System.monotonic_time(:millisecond)
        deadline = started + 150_000

        # Every seq but the fixture's own was claimed by a fire, so the fires
        # claimed `fire_seq - 1`, and a fire's occurrence that ended recorded
        # a run or an error.
        ended = fn state ->
          state.fire_seq > claimed and state.runs + state.errors >= state.fire_seq - 1
        end

        wait = fn wait ->
          state = feed_state.(actor, binding)

          cond do
            ended.(state) ->
              state

            System.monotonic_time(:millisecond) > deadline ->
              raise "no fire of #{binding} claimed a seq after #{claimed} and ended within 150 s: " <>
                      inspect(state)

            true ->
              Process.sleep(500)
              wait.(wait)
          end
        end

        fired = wait.(wait)
        waited_ms = System.monotonic_time(:millisecond) - started

        data = %{
          "symbol" => "FIRE",
          "price" => 1,
          "change" => nil,
          "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
          "candles" => []
        }

        envelope = accept_fixed.(ctx, binding, claimed, slot, data)

        answer.(%{
          claimed: claimed,
          fired_seq: fired.fire_seq,
          fires: fired.fire_seq - 1,
          runs: fired.runs,
          errors: fired.errors,
          accepted_before: accepted_before,
          accepted_at_fire: fired.result_seq,
          accepted_revision: envelope["revision"],
          waited_ms: waited_ms
        })
    end
  end)
end
