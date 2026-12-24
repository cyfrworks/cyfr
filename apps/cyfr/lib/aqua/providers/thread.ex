# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Thread do
  @moduledoc """
  Chat on the wire: the `thread` tool, and the `crew` tool beside it.

  Exposes Aqua thread addressing, queuing and history to MCP clients
  through the thread runner.

  `thread.post` is the one action of `thread` a running turn writes with:
  a post into the thread its turn runs in, under its fence, with text, the
  files it hands (stored under the post's own row first), links, which
  are shown and never fetched, and a screenshot the same attempt of the
  turn took (`Aqua.Attachments.drafted/3`), copied into the post with
  the read threads it was taken with. The lineage the gate stamps names the
  thread and the turn; no argument does. The soul's post may name a card
  of its thread by key (`card`), and its files then stand on that card
  (`Arca.Cards.read/3`); a crew member's post names none.

  ## Recall

  `thread.search` and `thread.events` are the two a turn reads with, as
  the person does at the door: a search finds past posts and card rows of
  the athanor's daily and workspace threads by a plain substring of their
  text, case folded (`Arca.ThreadStorage.search/3`), and answers each as a pointer (its
  thread, the day or the title, the post, its `seq`, who wrote it, when,
  and 240 bytes around the match); `events` then reads that thread
  after a `seq`, in a turn fifty posts at most, each worded and named as
  `Aqua.Reader` reads it to a model; the person's replay is the rows' own
  text. In a turn both read on past what they withhold: where to go on
  (`cursor`, `next`) is the last post answered. A crew member's thread is
  neither searched nor read, and another athanor's is not found. A turn
  reads only while the person's Aqua holds it, the holder that made the
  call: before a read answers, the one rule decides what it answers and
  records it under the turn's fence (`Aqua.Tape.join_read/5`): the thread
  `events` asked to read, and for each post answered its thread, the
  threads it carries (a pointer's or a report's workspace thread, an
  opening's daily thread, a reply's helper thread, a report's kept read
  threads, a copied file's) and the read threads of the turns whose words
  it is. A post of which one no longer stands is not answered and records
  nothing. So deleting a thread a turn read finds that turn, and
    blanks the read's result (`Arca.ThreadStorage.delete/4`); a thread
  deleted before the join is not answered.

  `crew` is the second tool this provider serves: `ask` and `list`, the
  soul's hand-off to a crew member from inside its turn (`Aqua.Crew`).
  `threads` is the third: `list`, `read` and `search`, the person's
  shared threads as their own Aqua reads them when a question needs it,
  under the person's own seat (`Sanctum.SharedThreads.listed/1`,
  `Aqua.RoomExcerpt`); `page`, which places one of the person's canvas
  versions as a shared thread's page (`Sanctum.SharedThreads.set_page/4`);
  and `state` and `put`, which read a thread's state and write one key of
  it (`Arca.FrameState`): the turn's own thread's without `thread`, the
  Daily shelf's from a daily thread, and with it a shared thread's alone,
  under the person's seat. For a question asked beside a chat (the
  `room` its send bound, `Aqua.Tape.asked_beside/1`), every one of them
  that names a shared thread addresses that chat alone, `list` names only
  it, and any other thread is refused by name; a question asked outside
  any chat reaches every thread the person sits in. Every one is in a
  chain only. `list`, `read` and `search` answer an open turn of that person's Aqua
  (`Aqua.Tape.calling_turn/2`, the rule `crew` keeps too): a reagent's
  run that holds the grant reads nothing, refused `:not_in_a_turn`.
  `page`, `state` and `put` answer only the soul's own step in such a
  turn (`Arca.TurnStorage.own_turn/3`): a page's step, a reagent's run and
  a crew member's turn are refused `:not_in_a_turn`. The stores the writes
  call check the turn and the seat again at their commit. Aqua's put is
  never a send, and nothing here writes a line: a line reaches a shared
  thread only when the person says it aloud. The
  provider's `service/0` is `"aqua"` for all three, so `system.status`
  and the call log's `routed_to` read one label.

  Every turn-shaped action here **wraps `Aqua.Runner`** — there
  is no second implementation of a turn, and no path that starts one
  without the runner's gates. The rest wrap the domain verbs the console
  itself uses: `today` is `Aqua.Day.current/1`, the person's daily thread
  of today, made when there is none (how a headless client gets an id at
  all), `list` is `Arca.ThreadStorage`, and `aloud` is
  `Aqua.Aloud.post/4` with every rule decided there. A `send` that names
  no thread, or names a daily thread, joins the daily thread current when
  it is accepted (`Aqua.Day`).

  It lives beside the runner because the assistant owns its providers,
  as every domain does. `Aqua.ToolSeamTest` keeps the other arrow
  pointing one way — the assistant dispatches through the gate only at
  `Aqua.Ops` — and the Boundary compiler keeps it from naming `Emissary`.

  ## Starting turns

  Start chat turns through the runner so the turn pins the profile it
  runs under. Direct execution of the agent does not establish
  this thread state.

  ## Two gates, on different axes

    * **Plane.** `Sanctum.Gate.call_external/4` refuses a
      `:guest` context outright, and these actions but `post`, `search`
      and `events` declare `planes: [:external]` so they never appear
      in-chain. A running agent cannot speak or post into a thread but
      its own, and reads only its own athanor's daily and
      workspace threads — never other people's.
    * **Surface.** Every action declares `consent: :interactive`, which the
      registry's dispatch gate holds to
      `Sanctum.Consent.Authz.authorize_interactive/1` — a signed-in session
      or a paired device and nothing else — and inside a running chain to
      `authorize_interactive_in_chain/1`, a session's chain alone, so **no
      API key can drive somebody's chat, a `*` key included**.
      A standing credential is exactly the thing that should not be able to
      speak as a person; the plane gate says nothing about this axis.
      Declared on the annotation rather than checked in the handler so the
      three surfaces that read it cannot drift: dispatch refuses,
      `tools/list` hides the tool from a caller who would be refused, and
      the refusal renders as the typed `consent_class_required` code
      instead of a generic tool error.

  ## Streams

  Two streams a canvas reads ride beside the tools (`streams/0`), each
  with its shape and refresh:

    * `threads.changes` is one person's list of threads, on their own
      topic, so its subject is the grant holder's own id, which the gate
      binds: their athanor's daily and workspace threads, each saying
      whether it is archived and a workspace thread's tags, and the
      active shared threads they sit in
      (`Aqua.ThreadList`).
    * `activity.changes` is the athanor's crew at work, a job's start and
      end, and takes no subject (`Aqua.Crew.Activity`). It is declared
      here, beside the `crew` tool, as the assistant's one provider.
  """

  @behaviour Prima.Provider

  # The most lines one `aloud` may carry: each one copies bytes into the
  # shared thread, so a call moves a slice, never a thread.
  @aloud_max 50

  alias Aqua.{Runner, Tape}
  alias Sanctum.Context

  @impl true
  def service, do: "aqua"

  # Three tools, one service. The service label is the provider's, so
  # `system.status` and the call log's `routed_to` read one label for
  # both; a tool name and a service name are already different things
  # (`Opus.Provider` and `Opus.ToolServers.Provider` both answer
  # `"opus"`).
  @impl true
  def tools, do: [definition(), crew_definition(), threads_definition()]

  # A day: the longest a grant on either stream lives.
  @deadline_bound 86_400

  # Fifteen minutes: how long a picture of either stream stands before it
  # is read again. Each change is announced, so a read only mends one the
  # bus lost.
  @stale_after 900

  @doc """
  The streams a canvas reads: `threads.changes` and `activity.changes`,
  each with its shape and refresh (the moduledoc's).
  """
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "threads.changes",
        topic: :threads,
        projection:
          [
            "kind",
            "id",
            "title",
            "tags",
            "people",
            "last_activity",
            "waits_on_you",
            "unread",
            "archived"
          ] ++
            Prima.Provider.Stream.delivery_fields(),
        subject: ~S"\Ausr_[A-Za-z0-9_-]{1,128}\z",
        bind: :holder,
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(threads_shape()),
        reads:
          "reads your threads: each one's title and tags, who is in it, when it last moved, whether it " <>
            "waits on you or is archived, and how many messages you have not read",
        refresh: {Aqua.ThreadList, :listed},
        key: "id",
        removal: "removed",
        stale_after: @stale_after
      },
      %Prima.Provider.Stream{
        name: "activity.changes",
        topic: :crew_activity,
        projection:
          ["kind", "id", "member", "asked_by", "title", "since", "status"] ++
            Prima.Provider.Stream.delivery_fields(),
        deadline_bound: @deadline_bound,
        shape: Prima.Provider.Stream.delivered(activity_shape()),
        reads:
          "reads the jobs your crew has open: each one's title, who is on it, who asked, when " <>
            "it was taken on and how it stands",
        refresh: {Aqua.Crew.Activity, :open},
        key: "id",
        removal: "ended",
        stale_after: @stale_after
      }
    ]
  end

  # A removal carries its kind and id alone, so every other field is
  # nullable. A title is at most the 200 characters either store keeps;
  # a daily and a shared thread carry an empty list of tags.
  defp threads_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{
          "type" => "enum",
          "values" => Enum.map(Cyfr.Bus.ThreadListed.kinds(), &Atom.to_string/1)
        },
        "id" => %{"type" => "string"},
        "title" => %{"type" => "string", "max" => 200, "nullable" => true},
        "tags" => %{
          "type" => "list",
          "max" => Aqua.Crew.tags_max(),
          "nullable" => true,
          "of" => %{"type" => "string", "max" => Aqua.Crew.tag_max()}
        },
        "people" => %{
          "type" => "list",
          "max" => 1000,
          "nullable" => true,
          "of" => %{"type" => "string", "max" => 4096}
        },
        "last_activity" => %{"type" => "time", "nullable" => true},
        "waits_on_you" => %{"type" => "boolean", "nullable" => true},
        "unread" => %{"type" => "integer", "nullable" => true},
        "archived" => %{"type" => "boolean", "nullable" => true}
      },
      "required" => [
        "kind",
        "id",
        "title",
        "tags",
        "people",
        "last_activity",
        "waits_on_you",
        "unread",
        "archived"
      ]
    })
  end

  defp activity_shape do
    normalized(%{
      "type" => "object",
      "fields" => %{
        "kind" => %{"type" => "enum", "values" => ["started", "ended"]},
        "id" => %{"type" => "string"},
        "member" => %{"type" => "string"},
        "asked_by" => %{"type" => "string", "max" => 4096, "nullable" => true},
        "title" => %{"type" => "string", "max" => Aqua.Crew.title_max(), "nullable" => true},
        "since" => %{"type" => "time", "nullable" => true},
        "status" => %{"type" => "enum", "values" => Prima.TurnState.statuses()}
      },
      "required" => ["kind", "id", "member", "asked_by", "title", "since", "status"]
    })
  end

  # Declared in the normalized form the stream table keeps
  # (`Prima.Provider.Stream.valid?/1`).
  defp normalized(shape) do
    {:ok, normalized} = Prima.Canvas.Shape.validate(shape)
    normalized
  end

  # The bounds of a read: a search's query in bytes, the posts it
  # answers, a snippet's bytes, and the rows a turn's read of a thread
  # answers in one page.
  @query_max 200
  @search_max 20
  @snippet_max 240
  @read_page_max 50

  # The most links one post shows.
  @links_max 20
  @url_max 2048
  @link_title_max 200

  @doc false
  def definition do
    alias Prima.{Arg, Operation}
    # `:external` on every action but `post`, `search` and `events`: a
    # running agent must not speak or post but into its own thread, and
    # `post` reaches only that one, named by the lineage; `search` and
    # `events` read, for the person and for a turn of theirs, the
    # athanor's daily and workspace threads. And `:interactive` on every
    # action but `post`: only a person's own session, or its chain, may
    # speak or read as them — never a standing credential.
    # Advisory: maxLength counts graphemes; the governing bound is
    # the runner's 32 KiB byte check, which every sender passes
    # through (the console included).
    Operation.tool(
      [
        Operation.new("thread", "today", "Today's thread", [],
          answers: [today_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new("thread", "list", "List thread", [],
          answers: [threads_answer()],
          kind: :read,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "get",
          "Get thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            )
          ],
          answers: [
            thread_answer("thread", "The thread, and whether a turn runs in it", waiting_fields())
          ],
          kind: :read,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "send",
          "Send thread",
          [
            Arg.new("thread", :string,
              description:
                "send: a workspace thread; with none, or a daily thread, the send joins today's daily thread"
            ),
            Arg.new("message", :string,
              description:
                "send: the text to say (at most 32 KiB of text); a send says a line or carries files",
              max: 32768
            ),
            Arg.new(
              "attachments",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("filename", :string, required: true),
                    Arg.new("stored_name", :string, required: true),
                    Arg.new("media_type", :string, required: true),
                    Arg.new("size", :integer, required: true)
                  ]}
               )},
              description: "send: the refs `attach` answered for this message id"
            ),
            Arg.new("client_id", :string,
              required: true,
              min: 1,
              # An id of white space names nothing a retry could find.
              pattern: "\\S",
              description:
                "send: the sender's own id for this send, kept for every retry of it, so a retry answers the same message; a second message carries a new one"
            ),
            Arg.new("id", :string,
              description:
                "send: a pre-minted message id (mint one, attach the files under it, then send)"
            ),
            Arg.new("model", :string, description: "send: a model override for this turn"),
            Arg.new(
              "room",
              {:record,
               [
                 Arg.new("shared_thread_id", :string, required: true),
                 Arg.new("title", :string)
               ]},
              description:
                "send: the shared thread the question is asked beside (shared_thread_id, title), bound into the turn it opens: that turn's threads reads address that chat alone"
            ),
            Arg.new("time_zone", :string,
              description:
                "send: the time zone of the screen this message was written on, such as Asia/Singapore, which the times it names are read in; it says nothing of any other message"
            )
          ],
          answers: [accepted_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "attach",
          "Attach thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("message_id", :string,
              required: true,
              description: "attach: the message the files belong to"
            ),
            Arg.new(
              "files",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("filename", :string, required: true),
                    Arg.new("media_type", :string, required: true),
                    Arg.new("data", :string, required: true, bulk: true)
                  ]}
               )},
              required: true,
              description: "attach: the files as {filename, media_type, data} with base64 data"
            )
          ],
          answers: [attached_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "discard",
          "Discard thread attachments",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("message_id", :string,
              required: true,
              description:
                "discard: the unsent message whose files this session attached, which go"
            )
          ],
          answers: [discarded_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "stop",
          "Stop thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            )
          ],
          answers: [stopped_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "reply",
          "Answer a program's question",
          [
            Arg.new("thread", :string,
              required: true,
              description: "The thread whose program asked its person something in its work"
            ),
            Arg.new("question", :string,
              required: true,
              description: "The question's row in the thread, as the thread shows it"
            ),
            Arg.new("choice", :string,
              description:
                "The id of one of the question's options, exactly as the program gave it"
            ),
            Arg.new("form", :string,
              bulk: true,
              description:
                "A form's values as one JSON object, by field name: what the person typed, which no record of the call keeps"
            ),
            Arg.new("decline", :boolean,
              description: "Decline the question, where its program documents a way to"
            )
          ],
          answers: [
            record("replied", [flag("replied")],
              description: "The answer was handed to the program, once"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          words: %{
            title: "Answer the program's question",
            sentence: "The program gets this answer once. It goes on from there.",
            labels: [{"thread", "Thread"}, {"question", "Question"}, {"choice", "Choice"}]
          }
        ),
        Operation.new(
          "thread",
          "start_afresh",
          "Start a thread afresh",
          [
            Arg.new("thread", :string,
              required: true,
              description:
                "The thread whose program did not say whether it still has its session: the session is let go, nothing is sent, and the next turn starts on the thread's posts"
            ),
            Arg.new("generation", :integer,
              required: true,
              description:
                "The session's generation as the failure's line names it (afresh): refused once the thread holds another"
            )
          ],
          answers: [
            record("afresh", [flag("afresh")], description: "The next turn starts a new session")
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          words: %{
            title: "Start the thread afresh",
            sentence: "Its program's own session of it is let go. The thread's posts stay.",
            labels: [{"thread", "Thread"}, {"generation", "Session"}]
          }
        ),
        Operation.new(
          "thread",
          "events",
          "Events thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("after_seq", :integer,
              description:
                "events: replay messages after this seq. Omit to start from the beginning."
            ),
            Arg.new("limit", :integer,
              description:
                "events: rows per page (default and ceiling 500; in a turn, posts only, at most #{@read_page_max}). Page by passing the returned cursor as after_seq."
            )
          ],
          answers: [
            messages_answer("messages", "The thread's messages, read outside a turn", []),
            messages_answer(
              "turn_messages",
              "The thread's posts, read in a turn, with the threads they carry",
              [read_threads_field()]
            )
          ],
          kind: :read,
          threads: {__MODULE__, :read_threads},
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe
        ),
        Operation.new(
          "thread",
          "search",
          "Search threads",
          [
            Arg.new("q", :string,
              required: true,
              max: @query_max,
              description:
                "search: the words to find in past posts and cards of the daily and workspace threads, matched as written, case ignored (at most #{@query_max} bytes)"
            ),
            Arg.new("limit", :integer,
              min: 1,
              max: @search_max,
              description:
                "search: how many posts to answer at most (default and ceiling #{@search_max})"
            ),
            Arg.new("before", :string,
              description: "search: the next a previous answer gave, for older posts"
            )
          ],
          answers: [
            results_answer("results", "The posts found, outside a turn", []),
            results_answer(
              "turn_results",
              "The posts found in a turn, with the threads they carry",
              [read_threads_field()]
            )
          ],
          kind: :read,
          threads: {__MODULE__, :read_threads},
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe
        ),
        Operation.new(
          "thread",
          "aloud",
          "Aloud thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("message_ids", {:array, Arg.new(nil, :string)},
              required: true,
              description:
                "aloud: your own messages to copy, in any order — or your assistant's replies to you in your own athanor"
            ),
            Arg.new("target_thread", :string,
              required: true,
              description: "aloud: the shared thread (sth_…) to say them in, which you sit in"
            ),
            Arg.new("client_id", :string,
              required: true,
              min: 1,
              # An id of white space names nothing a retry could find.
              pattern: "\\S",
              description:
                "aloud: the caller's own id for this paste, kept for every retry of it, so a retry posts no line twice; a new paste carries a new one"
            )
          ],
          answers: [pasted_answer()],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          describe: {__MODULE__, :described_aloud},
          words: %{
            title: "Paste aloud into the chat",
            sentence: "Everyone in it can read them, and they cannot be taken back.",
            labels: [
              {"thread", "From thread"},
              {"message_ids", "Lines"},
              {"target_thread", "Chat id"},
              {"client_id", "Paste id"},
              {"lines", "Says"},
              {"chat", "Into"},
              {"pasted", "Pasted"}
            ]
          }
        ),
        Operation.new(
          "thread",
          "archive",
          "Archive thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            )
          ],
          answers: [
            thread_answer("archived", "A daily or workspace thread, archived", [
              Arg.new("archived", :boolean, required: true)
            ]),
            thread_answer("retired", "A crew member's thread, retired", [
              Arg.new("retired", :boolean, required: true)
            ])
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          describe: {__MODULE__, :described_archive},
          words: %{
            title: "Archive the thread",
            sentence: nil,
            labels: [{"thread", "Thread"}]
          }
        ),
        Operation.new(
          "thread",
          "tags",
          "Tag thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            # Bounded by their rule alone (`Aqua.Crew.parse_tags/2`), which
            # measures them as kept.
            Arg.new("tags", {:array, Arg.new(nil, :string)},
              required: true,
              description:
                "tags: a workspace thread's tags, its whole new list, at most #{Aqua.Crew.tags_max()} of at most #{Aqua.Crew.tag_max()} characters each, on one line with no comma; an empty list clears them"
            )
          ],
          answers: [thread_answer("thread", "The workspace thread with its new tags")],
          kind: :write,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "runs_on",
          "Choose whom thread runs on",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("member", :string,
              required: true,
              description:
                "runs_on: the crew member, by name, a workspace thread's Aqua runs on from its next turn; an empty name for the one Aqua runs on everywhere else"
            )
          ],
          answers: [
            thread_answer("thread", "The workspace thread with whom it runs on", [
              text("member", nullable: true)
            ])
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          words: %{
            title: "Choose whom the thread runs on",
            sentence: "Aqua answers there on that crew member's program or key.",
            labels: [{"thread", "Thread"}, {"member", "Crew member"}]
          }
        ),
        Operation.new(
          "thread",
          "post",
          "Post in thread",
          [
            Arg.new("text", :string,
              description: "post: the post's text (at most 32 KiB)",
              max: 32768
            ),
            Arg.new(
              "files",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("filename", :string, required: true),
                    Arg.new("media_type", :string, required: true),
                    Arg.new("data", :string, required: true, bulk: true)
                  ]}
               )},
              description:
                "post: files the post carries, as {filename, media_type, data} with base64 data"
            ),
            Arg.new(
              "links",
              {:array,
               Arg.new(
                 nil,
                 {:record,
                  [
                    Arg.new("url", :string, required: true),
                    Arg.new("title", :string)
                  ]}
               )},
              description: "post: links the post shows, each {url, title}; never fetched"
            ),
            Arg.new("screenshot", :string,
              max: 64,
              description:
                "post: the message_id a browser.screenshot of this turn answered; the post shows that picture"
            ),
            Arg.new("card", :string,
              description:
                "post: the key of a card of this thread the post is on, like C17; its files then stand on that card"
            )
          ],
          answers: [posted_answer()],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new(
          "thread",
          "deletion",
          "What deleting a thread takes",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            )
          ],
          answers: [deletion_answer()],
          kind: :read,
          planes: [:external],
          consent: :interactive
        ),
        Operation.new(
          "thread",
          "delete",
          "Delete thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "Thread id (all actions except today and list)"
            ),
            Arg.new("shown_threads", {:array, Arg.new(nil, :string)},
              required: true,
              description:
                "delete: the ids of the threads that go, as thread.deletion answers them; the delete is refused when they moved"
            ),
            Arg.new("shown_readers", {:array, Arg.new(nil, :string)},
              required: true,
              description:
                "delete: the ids of the threads that read them, as thread.deletion answers them; the delete is refused when they moved"
            ),
            Arg.new("shown_working", {:array, Arg.new(nil, :string)},
              required: true,
              description:
                "delete: the ids of the work it ends, as thread.deletion answers them (working); the delete is refused when it would end work not among them"
            )
          ],
          answers: [deleted_answer()],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          describe: {__MODULE__, :described_delete},
          destroys: "thread",
          words: %{
            title: "Delete the thread",
            sentence: "It cannot be brought back.",
            labels: [
              {"thread", "Thread"},
              {"shown_threads", "Thread ids"},
              {"shown_readers", "Reader ids"},
              {"shown_working", "Ends work"},
              {"goes", "Goes"},
              {"forgets", "Forgets it"},
              {"work", "Work"},
              {"deleted", "Deleted"},
              {"readers", "Forgot it"},
              {"stopped", "Stopped"},
              {"not_stopped", "Not confirmed stopped"},
              {"copies", "Copies"}
            ]
          }
        )
      ],
      description:
        "Talk to an agent: find today's thread or list threads, send a message, follow the reply, stop a turn, archive a thread (a daily or workspace thread goes behind the list's Archived filter until new work there, nothing else changing; a crew member's thread is retired; neither while work runs in it), read what deleting a thread takes and delete exactly that, change a workspace thread's tags, and say one of your own private lines aloud into a shared thread you sit in; a running turn posts into its own thread, with files and links. A send with no thread joins today's daily thread and is addressed to the athanor's assistant, which hands a job to a crew member when one is named or fits; the member works in a thread of its own under it, which can be read and not sent to, and what the member replies goes to the assistant. A send carries the sender's own client id, kept for its retries, and may carry a pre-minted id with files attached under it, a model, and the shared thread open beside it. Wraps the same runner and the same verbs the console drives, with the same gates — this is not a second way to run an agent.",
      title: "Threads"
    )
  end

  @doc false
  def crew_definition do
    alias Prima.{Arg, Operation}
    # In a chain only: the soul's turn hands a job to a crew member, the
    # one way a job reaches one. The answer is the
    # request's id and the roster the athanor's own files hold, so
    # neither carries a thread's posts.
    Operation.tool(
      [
        Operation.new(
          "crew",
          "ask",
          "Ask crew",
          [
            Arg.new("member", :string,
              required: true,
              description: "ask: the crew member to hand the job to (crew.list names them)"
            ),
            Arg.new("task", :string,
              required: true,
              description:
                "ask: the job, with everything the member needs to do it (at most 32 KiB)",
              max: 32768
            ),
            Arg.new("title", :string,
              description:
                "ask: a short title for the job, plain text on one line of at most #{Aqua.Crew.title_max()} characters, that a canvas shows for it; omit for none",
              max: Aqua.Crew.title_max()
            ),
            Arg.new("card", :string,
              description:
                "ask: the key of a card of this thread the job is on, like C17; the member reads its title and text as they are now, after the job"
            ),
            Arg.new("scrolls", {:array, Arg.new(nil, :string)},
              description:
                "ask: the full names of this athanor's scrolls the member is to follow, each its pack and its name like 'mine:research', handed over with the job and read after it"
            ),
            Arg.new("options", {:map, Arg.new(nil, :json)},
              description: "ask: options for the member's brain, those it declares"
            ),
            Arg.new("files", :boolean,
              description:
                "ask: true to pass on with the job every file of the message this turn answers, which the member finds in its own thread; the answer says how many went"
            )
          ],
          answers: [
            asked_answer("asked", "The job handed over", []),
            asked_answer("asked_with_files", "The job handed over with the files it passed on", [
              count("files", description: "How many files went with the job")
            ])
          ],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new("crew", "list", "List crew", [],
          answers: [members_answer()],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe
        )
      ],
      description:
        "Hand a job to a crew member: ask sends it, and the member works it in a thread of its own under this one and replies here when it is done, failed or stopped, or when it needs the person; nothing waits for the reply, which arrives as a message of its own. list names the members whose brain is ready, with what each is good at and what to avoid.",
      title: "Crew"
    )
  end

  @doc false
  def threads_definition do
    alias Prima.{Arg, Operation}

    thread =
      Arg.new("thread", :string,
        description:
          "page, state, put: the id of a shared thread the person sits in, as threads.list names it, and for a question asked beside a chat that chat alone; state and put without it act on this thread's own state, the Daily shelf's from a daily thread; any other thread named, this one among them, is not found"
      )

    # In a chain only; page, state and put from the soul's own step alone.
    Operation.tool(
      [
        Operation.new("threads", "list", "List threads", [],
          answers: [shared_threads_answer()],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "threads",
          "read",
          "Read thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "read: the thread's id, as threads.list names it"
            )
          ],
          answers: [
            excerpt_answer(
              "excerpt",
              "The thread's newest lines",
              "unread",
              "How many of its lines the person has not seen"
            )
          ],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "threads",
          "search",
          "Search a thread",
          [
            Arg.new("thread", :string,
              required: true,
              description: "search: the thread's id, as threads.list names it"
            ),
            Arg.new("q", :string,
              required: true,
              min: 1,
              max: 256,
              description:
                "search: the words a line holds, matched as they are written, case folded"
            )
          ],
          answers: [
            excerpt_answer(
              "found",
              "The thread's lines that hold the words",
              "count",
              "How many lines hold them"
            )
          ],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "threads",
          "page",
          "Place a thread's page",
          [
            %{thread | required: true},
            Arg.new("canvas", :string,
              required: true,
              description:
                "the canvas page places: one of the person's canvas versions, its reference with its version, like t:publisher.name:1.0.0"
            )
          ],
          answers: [placed_answer()],
          kind: :write,
          planes: [:in_chain]
        ),
        Operation.new(
          "threads",
          "state",
          "Read a thread's state",
          [
            thread,
            Arg.new("key", :string,
              description:
                "state: one key; none reads every key that fits the answer's 16 KiB, newest first"
            )
          ],
          answers: [
            state_answer("state", "The thread's state, every key that fits", []),
            state_answer("cut", "The thread's state cut short, with how many keys did not fit", [
              count("left_out", min: 1, description: "How many keys did not fit")
            ])
          ],
          kind: :read,
          planes: [:in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "threads",
          "put",
          "Put a thread's state",
          [
            thread,
            Arg.new("key", :string, required: true, description: "put: the key written"),
            Arg.new("value", :string,
              required: true,
              bulk: true,
              description: "put: the key's new value as JSON text; null removes the key"
            ),
            Arg.new("base", :integer,
              required: true,
              min: 0,
              description:
                "put: the key's revision as state answered it, 0 for a key it did not hold"
            )
          ],
          answers: [written_answer()],
          kind: :write,
          planes: [:in_chain]
        )
      ],
      description:
        "The person's shared threads, the ones they sit in with other people: list names each with its people, when it last moved, how many of its messages the person has not seen and whether the person archived it; read gives a thread's newest lines, each by who said it, with those the person has not seen marked (unread); search gives up to 20 of its lines that hold the words asked, newest first. Reading marks nothing read and writes nothing. Read a thread only when the person's question needs it. A question asked beside a chat addresses that chat alone: list names only it, marked asked_here, and any other thread named is refused. page places one of the person's canvases as a shared thread's page; state reads a thread's state, newest first, each key with who set it, by a page or by an Aqua, as many as fit 16 KiB, an answer cut short naming in left_out how many keys it left out; put writes one key. Place a page, or put a shared thread's state, only when the person asks; nothing here writes a line.",
      title: "Shared threads"
    )
  end

  # What thread's, crew's and threads' actions answer, as their handlers
  # build it below. No word of an entry names an action: a view of a tool
  # shows these to a caller shown only some of its actions. An entry
  # sharing a field with another of its action's declares it alike.

  defp text(name, opts \\ []), do: Prima.Arg.new(name, :string, [required: true] ++ opts)
  defp count(name, opts \\ []), do: Prima.Arg.new(name, :integer, [required: true] ++ opts)
  defp flag(name, opts \\ []), do: Prima.Arg.new(name, :boolean, [required: true] ++ opts)
  defp record(name, fields, opts), do: Prima.Arg.new(name, {:record, fields}, opts)

  defp list_of(name, item, opts \\ []),
    do: Prima.Arg.new(name, {:array, item}, [required: true] ++ opts)

  defp ids(name, opts \\ []), do: list_of(name, Prima.Arg.new(nil, :string), opts)

  defp read_threads_field,
    do: ids("read_threads", description: "The threads whose posts the answer carries")

  # A thread as `render_thread/1` answers it; a daily thread's carries its
  # day, any other's null.
  defp thread_fields(day \\ [nullable: true]) do
    [
      text("id"),
      text("title"),
      text("kind"),
      ids("tags"),
      text("day", [description: "A daily thread's date, ISO 8601"] ++ day),
      text("parent_id", nullable: true),
      text("agent", nullable: true, description: "A crew member's thread's member"),
      text("archived_at", nullable: true, description: "ISO 8601"),
      text("retired_at", nullable: true, description: "ISO 8601"),
      text("created_by"),
      text("last_message_at", nullable: true, description: "ISO 8601"),
      text("at", description: "When it was made, ISO 8601")
    ]
  end

  # Whether a turn runs in the thread and how many wait behind it
  # (`waiting/2`).
  defp waiting_fields, do: [flag("sent"), flag("running"), count("queued")]

  # Today's thread is a daily thread, so it always carries its day.
  defp today_answer,
    do:
      record("thread", thread_fields([]),
        description: "Today's daily thread, made if there was none"
      )

  defp thread_answer(name, description, more \\ []),
    do: record(name, thread_fields() ++ more, description: description)

  defp threads_answer do
    record(
      "threads",
      [list_of("threads", record(nil, thread_fields(), [])), count("count")],
      description: "The person's threads"
    )
  end

  defp accepted_answer do
    record(
      "accepted",
      [
        flag("accepted"),
        text("message_id"),
        count("seq"),
        text("turn_id", nullable: true),
        flag("replayed", description: "Whether its client id was accepted before"),
        text("admitted",
          description:
            "How it was taken: a turn of its own, a steer of the running one, or content"
        ),
        text("thread", description: "The thread it joined")
      ] ++ waiting_fields(),
      description: "The message accepted"
    )
  end

  # `Aqua.Attachments.store/4`'s ref of one stored file.
  defp stored_file do
    record(
      nil,
      [text("filename"), text("stored_name"), text("media_type"), count("size")],
      []
    )
  end

  defp attached_answer do
    record("attached", [text("message_id"), list_of("attachments", stored_file())],
      description: "The files stored under the message, by the refs a message names them with"
    )
  end

  defp discarded_answer do
    record("discarded", [text("message_id"), ids("discarded", description: "Stored names")],
      description: "The files of the unsent message that went"
    )
  end

  defp stopped_answer, do: record("stopped", [flag("stopped")], description: "The turn stopped")

  # A message as `render/1` answers it; in a turn its content is worded
  # as `Aqua.Reader` reads it to a model.
  defp message_record do
    record(
      nil,
      [
        text("id"),
        count("seq"),
        text("author"),
        text("kind"),
        text("content"),
        text("status", nullable: true),
        text("sent_by"),
        outside(),
        text("reply_to", nullable: true),
        text("outcome", nullable: true, enum: Prima.OutboxRecord.reply_outcomes()),
        text("workspace", nullable: true),
        text("at", description: "ISO 8601")
      ],
      []
    )
  end

  defp messages_answer(name, description, more) do
    record(
      name,
      [
        text("thread"),
        list_of("messages", message_record()),
        count("cursor",
          nullable: true,
          description: "The seq of the last message answered, to read on after; null for none"
        )
      ] ++ more,
      description: description
    )
  end

  defp outside do
    flag("outside",
      outside: true,
      description:
        "Whether it holds words from outside: what a schedule's reagent found, its own or quoted"
    )
  end

  # One post found (`pointer/2`): a daily thread's by its day, any other's
  # by its title.
  defp found_post do
    record(
      nil,
      [
        text("thread"),
        text("kind"),
        text("message"),
        count("seq"),
        text("by"),
        outside(),
        text("at", description: "ISO 8601"),
        text("snippet"),
        Prima.Arg.new("day", :string, description: "A daily thread's date, ISO 8601"),
        Prima.Arg.new("title", :string, description: "Any other thread's title")
      ],
      []
    )
  end

  defp results_answer(name, description, more) do
    record(
      name,
      [
        list_of("results", found_post()),
        count("count"),
        text("next", nullable: true, description: "Where older posts start; null for none")
      ] ++ more,
      description: description
    )
  end

  defp pasted_answer do
    record(
      "pasted",
      [
        count("said_aloud", description: "Lines said now"),
        count("already_there", description: "Lines a paste sent again found there already"),
        text("target_thread")
      ],
      description: "The lines said aloud into the shared thread"
    )
  end

  defp posted_answer do
    record(
      "posted",
      [
        text("posted", description: "The post's id"),
        text("thread"),
        count("seq"),
        count("files", description: "How many files it carries")
      ],
      description: "The turn's post"
    )
  end

  defp named(fields), do: record(nil, fields, [])

  defp deletion_answer do
    record(
      "deletion",
      [
        text("thread"),
        list_of("threads", named([text("id"), text("name")]),
          min: 1,
          description: "The threads that go, the thread among them"
        ),
        list_of("readers", named([text("id"), text("name")]),
          description: "The threads that forget them"
        ),
        list_of("working", named([text("id"), text("thread")]),
          description: "The work it ends, by the thread it runs in"
        )
      ],
      description: "What deleting the thread takes"
    )
  end

  defp deleted_answer do
    record(
      "deleted",
      [
        text("thread"),
        ids("deleted", min: 1, description: "The threads that went, the thread among them"),
        ids("readers", description: "The threads that forgot them"),
        ids("stopped", description: "The turns stopped"),
        ids("not_stopped", description: "The turns not confirmed stopped"),
        ids("copies", description: "The programs that may keep copies of it, by title")
      ],
      description: "What went"
    )
  end

  # A job asked to carry the message's files says how many went.
  defp asked_answer(name, description, more) do
    record(
      name,
      [
        text("request", description: "The request's id"),
        text("member"),
        text("status"),
        text("note")
      ] ++ more,
      description: description
    )
  end

  defp members_answer do
    member = named([text("name"), text("brain"), text("good_at"), text("avoid")])

    record("members", [list_of("members", member), count("count")],
      description: "The crew members whose brain is ready"
    )
  end

  defp shared_threads_answer do
    shared =
      named([
        text("id"),
        text("title", nullable: true),
        ids("people"),
        text("last_activity", description: "ISO 8601"),
        count("unread"),
        flag("archived"),
        Prima.Arg.new("asked_here", :boolean,
          description: "Present for a question asked beside this chat"
        )
      ])

    record("threads", [list_of("threads", shared), count("count")],
      description: "The shared threads the person sits in"
    )
  end

  defp excerpt_answer(name, description, counted, counted_description) do
    record(name, [text("thread"), count(counted, description: counted_description), text("text")],
      description: description
    )
  end

  defp placed_answer do
    record("placed", [text("thread"), text("page", description: "The canvas version placed")],
      description: "The shared thread's page"
    )
  end

  # An answer cut short at 16 KiB says how many keys it left out.
  defp state_answer(name, description, more) do
    item =
      named([
        text("key"),
        Prima.Arg.new("value", :json, required: true, nullable: true),
        count("revision"),
        text("by", nullable: true),
        text("via")
      ])

    record(name, [list_of("items", item, description: "Newest first")] ++ more,
      description: description
    )
  end

  defp written_answer do
    record("written", [text("key"), count("revision")], description: "The key written")
  end

  @impl true
  def handle("thread", %Context{} = ctx, %{"action" => "post"} = args), do: post(ctx, args)
  def handle("thread", %Context{} = ctx, %{"action" => "search"} = args), do: search(ctx, args)

  def handle("thread", %Context{plane: :guest} = ctx, %{"action" => "events"} = args),
    do: read_thread(ctx, args)

  def handle("thread", %Context{} = ctx, args), do: dispatch(ctx, args)
  def handle("crew", %Context{} = ctx, %{"action" => "ask"} = args), do: Aqua.Crew.ask(ctx, args)

  def handle("crew", %Context{} = ctx, %{"action" => "list"} = args),
    do: Aqua.Crew.list(ctx, args)

  def handle("crew", _ctx, _args),
    do: {:error, {:invalid_argument, "crew takes the action ask or list"}}

  def handle("threads", %Context{} = ctx, %{"action" => "list"} = args),
    do: shared_threads(ctx, args)

  def handle("threads", %Context{} = ctx, %{"action" => "read", "thread" => id} = args)
      when is_binary(id),
      do: shared_thread(ctx, id, args)

  def handle(
        "threads",
        %Context{} = ctx,
        %{"action" => "search", "thread" => id, "q" => q} = args
      )
      when is_binary(id) and is_binary(q),
      do: search_thread(ctx, id, q, args)

  def handle("threads", %Context{} = ctx, %{"action" => "page", "thread" => id} = args)
      when is_binary(id),
      do: place_page(ctx, id, args)

  def handle("threads", %Context{} = ctx, %{"action" => "state"} = args), do: state(ctx, args)
  def handle("threads", %Context{} = ctx, %{"action" => "put"} = args), do: put_state(ctx, args)

  def handle("threads", _ctx, _args),
    do:
      {:error,
       {:invalid_argument,
        "threads takes the action list, read or page with a thread, search with a thread and q, state or put"}}

  # ---------------------------------------------------------------------------
  # Actions
  # ---------------------------------------------------------------------------

  # The interactive-surface gate is NOT here: it is the `consent:
  # :interactive` declaration on every action, enforced by the registry
  # before the handler runs.

  # `today` and `list` name no thread — they are how a headless client
  # gets an id in the first place, which is what makes this the same
  # surface the console has rather than one that assumes it.
  defp dispatch(ctx, %{"action" => "today"}) do
    case Aqua.Day.current(ctx) do
      {:ok, thread} ->
        Aqua.ThreadList.changed(ctx, thread.id)
        {:ok, render_thread(thread)}

      {:error, reason} ->
        {:error, refusal(reason, nil)}
    end
  end

  defp dispatch(ctx, %{"action" => "list"}) do
    case Arca.ThreadStorage.list(Sanctum.Context.actor(ctx)) do
      rows when is_list(rows) ->
        {:ok, %{threads: Enum.map(rows, &render_thread/1), count: length(rows)}}

      {:error, _} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  # A send that says nothing, refused before a thread is
  # chosen, and by admission (`:empty`) for a line that trims to nothing.
  @says_nothing "A send says a line or carries files."

  # A send that names no thread, or names a daily thread of today or
  # another day, joins the daily thread its client id was accepted in, or
  # else the one current when it is accepted (`daily_lands/2`). Its files
  # are stored under the thread they were attached to, so a send that
  # carries files names that thread: a workspace thread, or a daily thread
  # that is still today's. One whose day has turned since is refused and
  # leaves nothing behind: no row, no new day's thread, and none of the
  # files this caller stored under the message, so a message never names
  # files another thread holds. A send that says nothing is refused before
  # a thread is chosen, so it makes no thread.
  defp dispatch(ctx, %{"action" => "send"} = args) do
    if String.trim(args["message"] || "") == "" and (args["attachments"] || []) == [] do
      {:error, {:invalid_argument, @says_nothing}}
    else
      case sends_to(ctx, args["thread"], args["attachments"] || [], args["client_id"]) do
        {:ok, id} ->
          act("send", ctx, id, args)

        {:error, :day_turned} ->
          _ = discard_files(ctx, args)
          {:error, refusal(:day_turned, args["thread"])}

        {:error, reason} ->
          {:error, refusal(reason, args["thread"])}
      end
    end
  end

  defp dispatch(ctx, %{"action" => action, "thread" => id} = args)
       when is_binary(id) and id != "" do
    act(action, ctx, id, args)
  end

  defp dispatch(_ctx, _args),
    do: {:error, {:invalid_argument, "thread requires an 'action' and a 'thread'"}}

  # The one way a send bound for a daily thread is given its thread: where
  # its client id was already accepted across the person's daily threads
  # (`Arca.ThreadStorage.daily_message/2`), else today's. So the day's
  # turning never splits one send in two: the runner there answers the
  # same send's receipt and refuses any other under that id.
  defp daily_lands(ctx, client_id) when is_binary(client_id) do
    case Arca.ThreadStorage.daily_message(Sanctum.Context.actor(ctx), client_id) do
      {:ok, %{thread_id: id}} -> {:ok, id}
      {:error, :not_found} -> today_id(ctx)
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp sends_to(ctx, id, files, client_id) when is_binary(id) and id != "" do
    case Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), id) do
      {:ok, %{kind: "daily", day: day}} when files != [] ->
        if day == Aqua.Day.today(ctx), do: {:ok, id}, else: {:error, :day_turned}

      {:ok, %{kind: "daily"}} ->
        daily_lands(ctx, client_id)

      {:ok, %{id: id}} ->
        {:ok, id}

      {:error, _} = refused ->
        refused
    end
  end

  defp sends_to(_ctx, _none, [_ | _], _client_id), do: {:error, :files_need_thread}
  defp sends_to(ctx, _none, [], client_id), do: daily_lands(ctx, client_id)

  # What this caller's own session stored under the refused message, and
  # nothing anyone else stored (`Aqua.Attachments.discard_unsent/3`).
  defp discard_files(ctx, %{"thread" => thread_id, "id" => message_id})
       when is_binary(thread_id) and is_binary(message_id),
       do: Aqua.Attachments.discard_unsent(ctx, thread_id, message_id)

  defp discard_files(_ctx, _args), do: :ok

  defp today_id(ctx) do
    with {:ok, thread} <- Aqua.Day.current(ctx), do: {:ok, thread.id}
  end

  # A person's own send: beside the chat its client names, or, naming
  # none, typed outside any chat.
  defp send_reach(nil), do: {:ok, :no_chat}

  defp send_reach(%{"shared_thread_id" => id} = room) when is_binary(id) and id != "",
    do: {:ok, {:beside, room}}

  defp send_reach(_room),
    do: {:error, {:invalid_argument, "room names a shared thread by its shared_thread_id"}}

  # The whole send envelope: the text, a pre-minted id and the refs
  # attached under it, the model, the sender's client id, and the shared
  # thread the question is asked beside, bound into the turn's options
  # (`Aqua.Tape.asked_beside/1`). The gate has cast every argument against
  # the declaration, and an empty send was refused before a thread was
  # chosen.
  defp act("send", ctx, id, args) do
    text = args["message"] || ""
    attachments = args["attachments"] || []

    message_id =
      case args["id"] do
        mid when is_binary(mid) and mid != "" -> mid
        _ -> Prima.UUID7.generate_id("msg")
      end

    opts =
      [id: message_id, attachments: attachments, client_id: args["client_id"]]
      |> put_opt(:model, args["model"])
      |> put_opt(:time_zone, args["time_zone"])

    with {:ok, reach} <- send_reach(args["room"]) do
      case Runner.send_message(ctx, id, text, reach, opts) do
        {:ok, accepted} ->
          {:ok, accepted |> Map.merge(waiting(ctx, id)) |> Map.put(:thread, id)}

        {:error, reason} ->
          {:error, refusal(reason, id)}
      end
    end
  end

  defp act("get", ctx, id, _args) do
    with {:ok, thread} <- Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), id) do
      {:ok, Map.merge(render_thread(thread), waiting(ctx, id))}
    else
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  # The files a message carries are written under its id before the
  # send names them, so the bytes are the sender's own write.
  defp act("attach", ctx, id, %{"message_id" => message_id, "files" => files})
       when is_binary(message_id) and is_list(files) do
    with {:ok, _thread} <- Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), id),
         {:ok, decoded} <- decode_files(files),
         {:ok, refs} <- Aqua.Attachments.store(ctx, id, message_id, decoded) do
      {:ok, %{message_id: message_id, attachments: refs}}
    else
      {:error, :not_found} ->
        {:error, {:not_found, "thread", id}}

      {:error, {:invalid_argument, _} = reason} ->
        {:error, reason}

      {:error, reason} when reason in [:message_sent, :attachment_exists, :database_error] ->
        {:error, attachment_refusal(reason)}

      {:error, reason} ->
        {:error, {:invalid_argument, "attach refused: " <> Sanctum.Refusals.render(reason)}}
    end
  end

  # A send refused after its files were stored, or a held one given up:
  # the files this caller's own session stored under the message go, and
  # nothing anyone else stored (`Aqua.Attachments.discard_unsent/3`).
  defp act("discard", ctx, id, %{"message_id" => message_id}) when is_binary(message_id) do
    with {:ok, _thread} <- Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), id),
         {:ok, names} <- Aqua.Attachments.discard_unsent(ctx, id, message_id) do
      {:ok, %{message_id: message_id, discarded: names}}
    else
      {:error, :not_found} -> {:error, {:not_found, "thread", id}}
      {:error, reason} -> {:error, attachment_refusal(reason)}
    end
  end

  # What a deletion takes, read before the person is asked: the threads
  # that go, the readers that forget them and the work it ends
  # (`Aqua.Tape.deletion/2`), each thread by its id and its name, each
  # piece of work by its id and the thread it runs in.
  defp act("deletion", ctx, id, _args) do
    case Tape.deletion(ctx, id) do
      {:ok, %{threads: threads, readers: readers, working: working}} ->
        {:ok,
         %{
           thread: id,
           threads: Enum.map(threads, &%{id: &1.id, name: thread_name(&1)}),
           readers: Enum.map(readers, &%{id: &1.id, name: reader_name(&1)}),
           working: Enum.map(working, &%{id: &1.id, thread: &1.thread_id})
         }}

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  # A thread is deleted whole — its rows and its blobs, and a room's crew
  # threads with it, the work in them and the open turns of the threads
  # that read them cancelled and the runtime still holding them stopped
  # (`Aqua.Tape.delete_thread/3`) — exactly as the person was shown it takes (`shown_threads`,
  # `shown_readers`, `shown_working`, read by `thread.deletion`), refused when that moved.
  # The deletion runs in a task of `Aqua.TaskSupervisor`, linked to no
  # caller: a caller that dies once the rows are gone (a gate's caller
  # killed, a closed page) leaves the task to stop the work they ended
  # and erase their files. Only the worker tree's own end, which takes
  # every loop with it, ends the task first.
  defp act("delete", ctx, id, %{
         "shown_threads" => threads,
         "shown_readers" => readers,
         "shown_working" => working
       })
       when is_list(threads) and is_list(readers) and is_list(working) do
    shown = %{threads: threads, readers: readers, working: working}
    task = Task.Supervisor.async_nolink(Aqua.TaskSupervisor, fn -> delete(ctx, id, shown) end)

    case Task.yield(task, :infinity) do
      {:ok, answer} -> answer
      {:exit, _reason} -> {:error, refusal(:unconfirmed, id)}
    end
  end

  # A daily or a workspace thread is archived: behind the list's Archived
  # filter, with nothing else about it changed. A crew member's thread is
  # retired: it admits nothing more and the next request to the member
  # opens a new one. Neither while work remains in it, which the person
  # stops first: an archive never cancels work.
  defp act("archive", ctx, id, _args) do
    case Tape.archive(ctx, id) do
      {:ok, archived} ->
        {:ok, Map.put(render_thread(archived), :archived, true)}

      {:error, :not_a_room} ->
        retire(ctx, id)

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  # A workspace thread's tags, archived or not, written whole as the
  # person gives them, held to the one rule Aqua's are
  # (`Aqua.Crew.parse_tags/2`).
  defp act("tags", ctx, id, args) do
    with {:ok, tags} when is_list(tags) <- Aqua.Crew.parse_tags(args["tags"], "thread.tags"),
         {:ok, thread} <-
           Arca.ThreadStorage.change_workspace(Sanctum.Context.actor(ctx), id, %{tags: tags}) do
      {:ok, render_thread(thread)}
    else
      {:ok, nil} ->
        {:error, {:invalid_argument, "thread.tags takes the thread's 'tags' as a list"}}

      {:error, :not_a_workspace} ->
        {:error, {:invalid_argument, "thread.tags changes a workspace thread's tags"}}

      {:error, {:invalid_argument, _}} = refused ->
        refused

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  # The crew member a workspace thread's Aqua runs on from its next turn,
  # held to the one rule Aqua's own change is (`Aqua.Crew.parse_member/4`).
  defp act("runs_on", ctx, id, %{"member" => name}) when is_binary(name) do
    with {:ok, member} <- Aqua.Crew.parse_member(ctx, nil, name, "thread.runs_on"),
         {:ok, thread} <-
           Arca.ThreadStorage.change_workspace(Sanctum.Context.actor(ctx), id, %{member: member}) do
      {:ok, Map.put(render_thread(thread), :member, member)}
    else
      {:error, :not_a_workspace} ->
        {:error,
         {:invalid_argument,
          "thread.runs_on changes a workspace thread: a daily thread runs on the crew member Aqua does"}}

      {:error, {kind, _}} = refused when kind in [:invalid_argument, :unavailable] ->
        refused

      {:error, {:crew_unready, _member, _state}} = refused ->
        refused

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  defp act("stop", ctx, id, _args) do
    case Runner.stop_turn(ctx, id) do
      :ok -> {:ok, %{stopped: true}}
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  # A program's question answered by its person alone: this operation is
  # the person's own plane's (`planes: [:external]`, `consent:
  # :interactive`), so no turn, crew member, schedule or key can call it.
  # The form's values go to the program and nowhere else.
  defp act("reply", ctx, id, %{"question" => question} = args) do
    with {:ok, reply} <- replied(args),
         :ok <- Tape.reply(ctx, id, question, reply) do
      {:ok, %{replied: true}}
    else
      {:error, :not_found} -> {:error, {:not_found, "question", question}}
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  defp act("start_afresh", ctx, id, %{"generation" => generation}) do
    case Tape.start_afresh(ctx, id, generation) do
      :ok -> {:ok, %{afresh: true}}
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  # The durable truth of a thread is `messages.seq`, so replay is a
  # cursor over rows. Deliberately NOT `Opus.events_since/3`:
  # that is keyed by execution id and carries a turn's in-flight tool
  # deltas, which are the runner's business. A client that reconnects wants
  # what was SAID, and the final rows are enough.
  defp act("events", ctx, id, args) do
    with {:ok, _thread} <- Arca.ThreadStorage.get(Sanctum.Context.actor(ctx), id) do
      case Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), id, message_opts(args)) do
        rows when is_list(rows) ->
          rows = Enum.map(rows, &render/1)
          {:ok, %{thread: id, messages: rows, cursor: cursor(rows)}}

        {:error, _} ->
          {:error, {:unavailable, "Storage"}}
      end
    else
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  # Saying your own lines aloud into a shared thread you sit in. Everything
  # that matters is decided in `Aqua.Aloud.post/4` — the source athanor's
  # owner, the target's seat, author-only, byte-copied attachments —
  # this wraps it exactly as every other action wraps the runner.
  defp act("aloud", ctx, id, %{
         "message_ids" => ids,
         "target_thread" => target_thread,
         "client_id" => client_id
       })
       when is_list(ids) and is_binary(target_thread) and is_binary(client_id) and
              client_id != "" do
    # Bounded in number too: every selected message copies bytes into
    # the shared thread.
    if length(ids) > @aloud_max,
      do: {:error, {:invalid_argument, "aloud takes at most #{@aloud_max} messages at a time"}},
      else: say_aloud(ctx, id, ids, target_thread, client_id)
  end

  defp say_aloud(ctx, id, ids, target_thread, client_id) do
    case Aqua.Aloud.post(ctx, id, ids, target_thread, client_id) do
      # A line its identity landed already is answered as there, never
      # as said now.
      {:ok, rows} ->
        already = Enum.count(rows, &Map.get(&1, :replayed, false))

        {:ok,
         %{
           said_aloud: length(rows) - already,
           already_there: already,
           target_thread: target_thread
         }}

      {:error, reason} ->
        {:error, aloud_refusal(reason, id)}
    end
  end

  # What a paste aloud is refused with, here and before the person is
  # asked (`described_aloud/2`): never a word of the selected lines, which
  # are the person's alone until the paste is made. A refusal partway says
  # what landed and why the next did not, never that nothing was said.
  defp aloud_refusal({:partly_posted, posted, reason}, id) do
    {:conflict,
     "posted: #{length(posted)} of the selected lines landed in the chat and stay there; " <>
       "the next was refused, and nothing after it was said: " <>
       Sanctum.Refusals.render(refusal(reason, id))}
  end

  # A selected line the chat cannot take (`Sanctum.SharedThreads.postable/2`),
  # refused before the first post.
  defp aloud_refusal({:invalid_argument, why}, _id) when is_binary(why),
    do: {:invalid_argument, why <> " — nothing was said aloud"}

  defp aloud_refusal(reason, id) do
    case reason do
      :not_a_member ->
        {:invalid_argument, "aloud reads only threads of your own athanor"}

      :not_the_author ->
        {:invalid_argument,
         "only your own lines can be said aloud — or your own assistant's, from your own athanor"}

      :same_thread ->
        {:invalid_argument, "that line is already in this thread"}

      :nothing_to_say ->
        {:invalid_argument, "aloud requires at least one message id"}

      :not_found ->
        {:invalid_argument,
         "a selected message is not a line of this thread — nothing was said aloud"}

      :attachment_missing ->
        {:invalid_argument,
         "an attachment on the selected lines is missing — nothing was said aloud"}

      :identity_used ->
        {:conflict,
         "this paste id was used for another paste — nothing was said aloud; a new paste carries a new id"}

      reason ->
        refusal(reason, id)
    end
  end

  @doc """
  What a paste aloud says, for the person's own eyes on CYFR's card
  before they approve it (`Prima.Operation`'s `describe`): each line by
  its author, an excerpt of its words and its files' names and sizes,
  and the chat it goes into (`Aqua.Aloud.selection/4`), refused as the
  paste refuses. What it did, after: how many lines it pasted, and how
  many a paste sent again found already there. Neither
  reaches the tincture that asked, which is told only that it was
  approved.
  """
  @spec described_aloud(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_aloud(%Context{} = ctx, %{
        "thread" => id,
        "message_ids" => ids,
        "target_thread" => target
      })
      when is_binary(id) and is_list(ids) and is_binary(target) do
    cond do
      length(ids) > @aloud_max ->
        {:error, {:invalid_argument, "aloud takes at most #{@aloud_max} messages at a time"}}

      true ->
        case Aqua.Aloud.selection(ctx, id, ids, target) do
          {:ok, %{lines: lines, chat: chat}} ->
            {:ok, %{details: %{"lines" => said(lines), "chat" => chat}, takes: %{}}}

          {:error, reason} ->
            {:error, aloud_refusal(reason, id)}
        end
    end
  end

  @spec described_aloud(Context.t(), map(), map()) :: {:ok, map()}
  def described_aloud(_ctx, _args, %{said_aloud: count} = answer) do
    details =
      case Map.get(answer, :already_there, 0) do
        0 -> %{"pasted" => lines_said(count)}
        there -> %{"pasted" => lines_said(count), "already there" => lines_said(there)}
      end

    {:ok, %{details: details, kept: %{said_aloud: count}}}
  end

  defp lines_said(1), do: "1 line"
  defp lines_said(count), do: "#{count} lines"

  # Each line as the card lists it: its author and words, then each file
  # it carries, by name and size (`Sanctum.Catalog`'s `line`).
  defp said(lines) do
    Enum.flat_map(lines, fn %{author: author, excerpt: excerpt, files: files} ->
      words = if excerpt == "", do: "#{author}:", else: "#{author}: #{excerpt}"
      [words | Enum.map(files, &{:file, &1.name, &1.size})]
    end)
  end

  @doc """
  What an archive says before it (`Prima.Operation`'s `describe`): of a
  crew member's thread, which is never picked up again
  (`Aqua.Tape.retire/2`), that the member's next job starts a new one, and
  nothing of a daily or a workspace thread. After it, the thread by name.
  """
  @spec described_archive(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_archive(%Context{} = ctx, %{"thread" => id}) when is_binary(id) do
    case Tape.thread(ctx, id) do
      {:ok, %{kind: "crew", agent: agent}} when is_binary(agent) ->
        {:ok, %{details: %{}, takes: %{}, sentence: "#{agent}'s next job starts a new one."}}

      {:ok, _room} ->
        {:ok, %{details: %{}, takes: %{}}}

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  @spec described_archive(Context.t(), map(), map()) :: {:ok, map()}
  def described_archive(_ctx, _args, %{id: _} = archived) do
    kept = Map.take(archived, [:id, :kind, :agent, :title])
    {:ok, %{details: %{"thread" => thread_name(kept)}, kept: kept}}
  end

  @doc """
  What a delete takes, read before the person approves it
  (`Prima.Operation`'s `describe`): the threads that go, the threads that
  forget them and the threads whose work it ends, by name
  (`Aqua.Tape.deletion/2`); what it read is bound into the call
  (`shown_threads`, `shown_readers`, `shown_working`), so the delete
  takes what the person was shown or is refused, and its sentence says
  whose work stops when any runs, and which programs may keep copies of it
  (`Arca.ThreadStorage.deletion/2`, `programs`). What it took, after: how many threads went,
  forgot it and how many turns it stopped, how many it could not
  confirm stopped when any, and those programs when any.
  """
  @spec described_delete(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_delete(%Context{} = ctx, %{"thread" => id}) when is_binary(id) do
    case Tape.deletion(ctx, id) do
      {:ok, %{threads: threads, readers: readers, working: working, programs: rows}} ->
        {:ok,
         %{
           details:
             %{
               "goes" => Enum.map(threads, &thread_name/1),
               "work" => work_line(threads, readers, working)
             }
             |> put_lines("forgets", Enum.map(readers, &reader_name/1)),
           takes: %{
             "shown_threads" => Enum.map(threads, & &1.id),
             "shown_readers" => Enum.map(readers, & &1.id),
             "shown_working" => Enum.map(working, & &1.id)
           },
           sentence: delete_sentence(id, running(threads, readers, working), titles(ctx, rows))
         }}

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  @spec described_delete(Context.t(), map(), map()) :: {:ok, map()}
  def described_delete(
        _ctx,
        _args,
        %{deleted: deleted, readers: readers, stopped: stopped, not_stopped: not_stopped} = ran
      ) do
    kept = Map.take(ran, [:deleted, :readers, :stopped, :not_stopped, :copies])

    details =
      %{
        "deleted" => counted(length(deleted), "thread"),
        "readers" => counted(length(readers), "thread"),
        "stopped" => counted(length(stopped), "turn")
      }

    details =
      if not_stopped == [],
        do: details,
        else: Map.put(details, "not_stopped", counted(length(not_stopped), "turn"))

    details =
      if copies = may_keep(ran.copies), do: Map.put(details, "copies", copies), else: details

    {:ok, %{details: details, kept: kept}}
  end

  # The programs of the rows `ids`, by title, in the order of their titles: a
  # row that is gone took its folder, and what was in it.
  defp titles(ctx, ids) do
    titles =
      for id <- ids,
          {:ok, row} <- [Arca.ProgramStorage.get_by_id(Context.actor(ctx), id)],
          %{title: title} <- [Prima.Drivers.named(Arca.ProgramStorage.driver(row))],
          uniq: true,
          do: title

    Enum.sort(titles)
  end

  # What a delete says: that it is for good, after the work it
  # stops, which may run in another thread that read the one deleted: that
  # one is named, and so is every one where several have work; and then
  # which programs may keep a copy.
  defp delete_sentence(_id, [], copies),
    do: Enum.join(["It cannot be brought back." | List.wrap(may_keep(copies))], " ")

  defp delete_sentence(id, running, copies) do
    where =
      case running do
        [{^id, _name}] -> "it"
        [{_id, name}] -> name
        several -> several |> Enum.map(&elem(&1, 1)) |> and_list()
      end

    stops = "Work running in #{where} stops, and it cannot be brought back."
    Enum.join([stops | List.wrap(may_keep(copies))], " ")
  end

  # What stays of a deleted thread where a program that worked in it is not
  # known to have removed its own copy, by title.
  defp may_keep([]), do: nil

  defp may_keep([title]),
    do: "#{title} may keep copies. Reset folder in Programs clears its local files."

  defp may_keep(titles),
    do: "#{and_list(titles)} may keep copies. Reset folder in Programs clears their local files."

  defp and_list(names),
    do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  defp work_line(threads, readers, working) do
    case running(threads, readers, working) do
      [] -> "None running"
      running -> "Running in #{Enum.map_join(running, ", ", &elem(&1, 1))}, and it stops"
    end
  end

  # The threads whose work a delete ends, each once, by its id and name.
  defp running(threads, readers, working) do
    names =
      Map.merge(
        Map.new(threads, &{&1.id, thread_name(&1)}),
        Map.new(readers, &{&1.id, reader_name(&1)})
      )

    working
    |> Enum.map(&{&1.thread_id, Map.get(names, &1.thread_id, &1.thread_id)})
    |> Enum.uniq()
  end

  defp put_lines(details, _key, []), do: details
  defp put_lines(details, key, lines), do: Map.put(details, key, lines)

  defp counted(1, noun), do: "1 #{noun}"
  defp counted(count, noun), do: "#{count} #{noun}s"

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, _key, ""), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp attachment_refusal(:message_sent),
    do: {:conflict, "That message was sent; its attachments stay as they are"}

  defp attachment_refusal(:attachment_exists),
    do:
      {:conflict,
       "A file of that name is already under that message; discard the message's files " <>
         "(thread.discard) first to replace it"}

  defp attachment_refusal(:database_error), do: {:unavailable, "Storage"}

  defp decode_files(files) do
    Enum.reduce_while(files, {:ok, []}, fn
      %{"filename" => name, "media_type" => media, "data" => data}, {:ok, acc}
      when is_binary(name) and is_binary(media) and is_binary(data) ->
        case Base.decode64(data) do
          {:ok, bytes} ->
            {:cont,
             {:ok, acc ++ [%{"filename" => name, "media_type" => media, "bytes" => bytes}]}}

          :error ->
            {:halt, {:error, {:invalid_argument, "attach: '#{name}' is not base64"}}}
        end

      _, _ ->
        {:halt,
         {:error, {:invalid_argument, "attach: each file needs filename, media_type and data"}}}
    end)
  end

  # What a client is told after speaking: whether a turn runs and how
  # many wait behind it. The message is already accepted by the time this
  # runs, so a faulty status read degrades to "not running, nothing
  # queued" rather than turning the accepted send into an error.
  defp waiting(ctx, id) do
    live =
      case Runner.state(ctx.instance, id, ctx.athanor_id) do
        %{} = state -> state
        _ -> %{}
      end

    %{
      sent: true,
      running: live[:running] || false,
      queued: live[:queued] || 0
    }
  end

  @events_page_max 500

  defp message_opts(args) do
    opts =
      case args["after_seq"] do
        seq when is_integer(seq) -> [after_seq: seq]
        _ -> []
      end

    # Bounded like the console's read: an un-cursored `events` on a
    # long-lived thread must not load every row. The cursor pages.
    case args["limit"] do
      n when is_integer(n) and n > 0 -> [{:limit, min(n, @events_page_max)} | opts]
      _ -> [{:limit, @events_page_max} | opts]
    end
  end

  # Runner and storage refusals, translated to the typed vocabulary at the
  # boundary: an atom is the runner's business, and rendered raw it
  # collapses to a generic "the tool call failed". `translate/2`'s
  # catch-all passes anything it does not name through untouched, a
  # reason already in the vocabulary included; what it does name is this
  # domain's spelling and wins over a shared one — `:unavailable` here is
  # the thread store, not the storage-unit outcome `Prima.Refusal` maps.
  # A crew member's thread `thread.archive` names is retired.
  defp retire(ctx, id) do
    case Tape.retire(ctx, id) do
      {:ok, retired} -> {:ok, Map.put(render_thread(retired), :retired, true)}
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  # A thread as a deletion names it: a crew member's by its member, any
  # other by its title, the one name it is listed by.
  defp thread_name(%{kind: "crew", agent: agent}) when is_binary(agent), do: "#{agent}'s thread"
  defp thread_name(%{title: title}) when is_binary(title), do: title
  defp thread_name(%{id: id}), do: id

  # A thread that read the one deleted: a crew member's with its room,
  # which is never one that goes (`Arca.ThreadStorage.deletion/2`), so a
  # person reads that what it forgets, and work it ends, is in another
  # place; any other as a thread that goes is named.
  defp reader_name(%{kind: "crew", agent: agent, room: room})
       when is_binary(agent) and is_binary(room),
       do: "#{agent}'s thread in #{room}"

  defp reader_name(thread), do: thread_name(thread)

  # The deletion, then the stop of the work it ended, with the steps it
  # answered, before any thread hears its turn finished, and only then the
  # erasure of the files: nothing is erased while what it ended may still
  # run. A turn whose stop could not be confirmed is answered as such,
  # never as stopped.
  defp delete(ctx, id, shown) do
    case Tape.delete_thread(ctx, id, shown) do
      {:ok, %{deleted: deleted, readers: forgot, cancelled: cancelled, programs: rows}} ->
        not_stopped =
          case Runner.stop_cancelled(ctx.instance, cancelled) do
            :ok -> []
            {:error, {:not_stopped, turn_ids}} -> turn_ids
          end

        :ok = Tape.ended(ctx, cancelled)
        :ok = Arca.ThreadStorage.erase(Sanctum.Context.actor(ctx), deleted)

        {:ok,
         %{
           thread: id,
           deleted: deleted,
           readers: forgot,
           stopped: Enum.map(cancelled, & &1.turn_id) -- not_stopped,
           not_stopped: not_stopped,
           copies: titles(ctx, rows)
         }}

      {:error, reason} ->
        {:error, refusal(reason, id)}
    end
  end

  defp refusal(reason, id), do: translate(reason, id)

  # One answer: a choice, a form's values as a JSON object, or a decline.
  defp replied(%{"choice" => choice} = args) when is_binary(choice) and choice != "",
    do: alone(args, "choice", %{outcome: "chosen", choice: choice})

  defp replied(%{"form" => form} = args) when is_binary(form) do
    case Jason.decode(form) do
      {:ok, %{} = values} -> alone(args, "form", %{outcome: "submitted", form: values})
      _not_an_object -> {:error, :reply_unread}
    end
  end

  defp replied(%{"decline" => true} = args), do: alone(args, "decline", %{outcome: "declined"})
  defp replied(_args), do: {:error, :reply_unread}

  defp alone(args, given, reply) do
    others = Map.take(args, ~w(choice form decline) -- [given])
    if map_size(others) == 0, do: {:ok, reply}, else: {:error, :reply_unread}
  end

  defp translate(:not_found, id), do: {:not_found, "thread", id}

  defp translate(:working, _id),
    do: {:conflict, "Work is still running in this thread. Stop its work first, then archive it."}

  defp translate(:moved, _id),
    do:
      {:conflict,
       "What this delete takes changed since it was shown: a thread was made or read it, or work started. Read what it takes again (thread.deletion) and ask again."}

  defp translate(:turn_open, _id),
    do: {:conflict, "Work is running in this thread. Stop it first, then start afresh."}

  defp translate(:answered, _id), do: {:conflict, "This question was already answered."}

  defp translate(:ended, _id),
    do: {:conflict, "This question has ended, so your answer was not sent."}

  defp translate({:gone, program}, _id),
    do: {:conflict, "#{program} no longer needs an answer, so yours was not sent."}

  defp translate({:unconfirmed, program}, _id),
    do: {:conflict, "#{program} may not have received your answer."}

  defp translate(:expired, _id),
    do: {:conflict, "This question was not answered in time, so your answer was not sent."}

  defp translate(:gone, _id),
    do: {:conflict, "The program no longer needs an answer, so yours was not sent."}

  defp translate(:not_offered, _id),
    do: {:invalid_argument, "That is not an answer this question takes."}

  defp translate(:not_sent, _id),
    do: {:conflict, "Your answer was not sent. Press it again."}

  defp translate({:not_received, program}, _id),
    do: {:conflict, "#{program} may not have received your answer, and its question has ended."}

  defp translate(:unfit, _id),
    do:
      {:invalid_argument,
       "This answer does not fit what was asked. Check each field and send it again."}

  defp translate(:reply_unread, _id),
    do: {:invalid_argument, "An answer is one choice, a form's values, or a decline."}

  defp translate(:session_moved, _id),
    do: {:conflict, "This thread has gone on since, so there is nothing to start afresh."}

  defp translate(:empty, _id), do: {:invalid_argument, @says_nothing}

  defp translate(:day_turned, _id),
    do:
      {:conflict,
       "The day has turned since these files were attached. Attach them again and send."}

  defp translate(:files_need_thread, _id),
    do: {:invalid_argument, "A send with files names the thread they were attached to."}

  defp translate(:unconfirmed, _id),
    do:
      {:conflict,
       "The delete ended before it answered: whether the thread went, and its work with it, is not confirmed. Read the thread list again."}

  defp translate(:unavailable, _id), do: {:unavailable, "Threads"}
  defp translate(:database_error, _id), do: {:unavailable, "Storage"}

  defp translate(:superseded, _id),
    do: {:conflict, "The turn's owner changed. Retry the operation."}

  defp translate(:not_open, _id),
    do: {:conflict, "The turn changed while this request was running. Retry the operation."}

  defp translate(:workers_not_stopped, _id),
    do: {:timeout, "Some workers have not stopped yet. Retry Stop."}

  defp translate(:workers_unavailable, _id), do: {:unavailable, "Worker coordination"}

  # An unmapped reason stays as it is — the router logs it and answers
  # generically, which is the visible cue that a new refusal needs a row
  # above.
  defp translate(other, _id), do: other

  # ---------------------------------------------------------------------------
  # A turn's post
  # ---------------------------------------------------------------------------

  # Into the thread the turn runs in, which the lineage names, under the
  # turn's fence: its files stored under the post's own id first, and
  # discarded when the post is not written. A chain with no turn behind it
  # posts nothing.
  defp post(%Context{plane: :guest} = ctx, args) do
    text = String.trim(args["text"] || "")
    shot = args["screenshot"]

    with {:ok, files} <- decode_files(args["files"] || []),
         {:ok, links} <- links(args["links"]),
         :ok <- something(text, files ++ List.wrap(shot), links),
         {:ok, turn} <- calling(ctx, args),
         {:ok, card_id} <- post_card(ctx, args, args["card"]),
         {:ok, drafted} <- drafted(ctx, turn, shot) do
      id = Prima.UUID7.generate_id("msg")

      with {:ok, refs} <- Aqua.Attachments.copy(ctx, turn.thread_id, id, files ++ drafted),
           {:ok, row} <-
             Tape.post(ctx, turn, %{
               id: id,
               content: text,
               payload: posted(refs, links),
               card_id: card_id
             }) do
        # Published: the draft's own bytes go, the post keeps its copy.
        drop_draft(ctx, turn, shot)
        {:ok, %{posted: row.id, thread: turn.thread_id, seq: row.seq, files: length(refs)}}
      else
        {:error, reason} ->
          _ = Aqua.Attachments.discard(ctx, turn.thread_id, id)
          release_draft(ctx, turn, shot)
          {:error, post_refusal(reason)}
      end
    end
  end

  defp post(%Context{}, _args), do: {:error, :not_in_a_turn}

  # The screenshot this attempt of the turn took and has not posted,
  # claimed for this post (`Aqua.Attachments.drafted/3`).
  defp drafted(_ctx, _turn, nil), do: {:ok, []}

  defp drafted(ctx, turn, shot) do
    case Aqua.Attachments.drafted(ctx, turn, shot) do
      {:ok, file} -> {:ok, [file]}
      {:error, :not_a_draft} -> {:error, {:invalid_argument, not_a_draft()}}
      {:error, reason} -> {:error, post_refusal(reason)}
    end
  end

  defp drop_draft(_ctx, _turn, nil), do: :ok
  defp drop_draft(ctx, turn, shot), do: _ = Aqua.Attachments.discard(ctx, turn.thread_id, shot)

  defp release_draft(_ctx, _turn, nil), do: :ok
  defp release_draft(ctx, turn, shot), do: Aqua.Attachments.release(ctx, turn.thread_id, shot)

  @doc false
  def not_a_draft,
    do:
      "That screenshot is not one this turn took and has not posted yet; take the screenshot again and post the message id it answers."

  defp calling(ctx, args) do
    case Tape.held_turn(ctx, args) do
      {:ok, turn} -> {:ok, turn}
      {:error, :not_addressable} -> {:error, :not_in_a_turn}
      {:error, reason} -> {:error, post_refusal(reason)}
    end
  end

  # The card a post is on, by its key as the turn's thread names it: a call
  # of Aqua's own turn's alone, judged by the marks card.put is
  # (`Aqua.Providers.Card.own_turn/2`), so a page's call and a reagent's
  # through the turn name none.
  defp post_card(_ctx, _args, nil), do: {:ok, nil}

  defp post_card(ctx, args, key) when is_binary(key) do
    with {:ok, turn} <- Aqua.Providers.Card.own_turn(ctx, args) do
      case Arca.Cards.read(Sanctum.Context.actor(ctx), turn.thread_id, card: key, per_card: 0) do
        {:ok, %{cards: [%{card: card}]}} -> {:ok, card.id}
        {:error, :not_found} -> {:error, {:not_found, "card", key}}
        {:error, _unread} -> {:error, {:unavailable, "Cards"}}
      end
    end
  end

  defp something("", [], []),
    do:
      {:error, {:invalid_argument, "post requires a 'text', 'files', 'links' or a 'screenshot'"}}

  defp something(text, _files, _links) when byte_size(text) > 32 * 1024,
    do: {:error, :message_too_long}

  defp something(_text, _files, _links), do: :ok

  # A post the turn wrote through `post`: the model reads it from its own
  # call (`Aqua.Loop.Request`), never twice.
  defp posted(refs, links) do
    %{"post" => true}
    |> then(fn p -> if refs == [], do: p, else: Map.put(p, "attachments", refs) end)
    |> then(fn p -> if links == [], do: p, else: Map.put(p, "links", links) end)
  end

  # A link is an http or https address with a host, shown and never
  # fetched, with a title of plain text.
  defp links(nil), do: {:ok, []}

  defp links(links) when is_list(links) and length(links) > @links_max,
    do: {:error, {:invalid_argument, "post shows at most #{@links_max} links"}}

  defp links(links) when is_list(links) do
    Enum.reduce_while(links, {:ok, []}, fn link, {:ok, acc} ->
      case link(link) do
        {:ok, link} -> {:cont, {:ok, acc ++ [link]}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
  end

  defp links(_links), do: {:error, {:invalid_argument, "post takes 'links' as {url, title}"}}

  defp link(%{"url" => url} = link) when is_binary(url) and byte_size(url) <= @url_max do
    title = String.trim(link["title"] || "")

    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, %{"url" => url, "title" => String.slice(title, 0, @link_title_max)}}

      _ ->
        {:error, {:invalid_argument, "post shows only http and https links"}}
    end
  end

  defp link(_link), do: {:error, {:invalid_argument, "post takes 'links' as {url, title}"}}

  defp post_refusal(reason)
       when reason in [:too_many_attachments, :attachment_too_large, :storage_full],
       do: {:invalid_argument, "post refused: " <> Sanctum.Refusals.render(reason)}

  defp post_refusal(reason), do: refusal(reason, nil)

  # ---------------------------------------------------------------------------
  # Recall: searching past posts, and a turn's read of a thread
  # ---------------------------------------------------------------------------

  @doc """
  The threads whose posts a read's answer carries (`search` and `events`,
  their `threads:` declaration, `Prima.Operation.read_threads/3`): those
  the read joined into its turn before it answered
  (`Aqua.Tape.join_read/5`), which the answer names. An answer that names
  none, the person's own read at the door, carries none.
  """
  @spec read_threads(Prima.Actor.t() | nil, term()) :: [String.t()]
  def read_threads(_actor, %{read_threads: threads}) when is_list(threads), do: threads
  def read_threads(_actor, _answer), do: []

  # Past posts of the athanor's daily and workspace threads, newest first,
  # each as a pointer to open with `events`. From a turn, the posts it
  # answers join the turn's read threads first, under its fence, and only
  # those the one rule hands over are answered (`recalled/6`).
  defp search(ctx, args) do
    limit = min(args["limit"] || @search_max, @search_max) |> max(1)

    with {:ok, needle} <- query(args["q"]),
         {:ok, reader} <- recall_reader(ctx, args),
         {:ok, found} <-
           storage(older(ctx, needle, args["before"], limit), "before", args["before"]),
         {:ok, posts, next, threads} <- recalled(ctx, reader, needle, found, limit) do
      results = Enum.map(posts, &pointer(&1, needle))
      {:ok, with_threads(%{results: results, count: length(results), next: next}, threads)}
    end
  end

  defp older(ctx, needle, before, limit) do
    Arca.ThreadStorage.search(Sanctum.Context.actor(ctx), needle, limit: limit, before: before)
  end

  # A turn's read of one daily or workspace thread of its athanor: its
  # posts after `after_seq`, at most fifty, joined into the turn's read
  # threads before they are answered. Where to read on is the last post
  # answered, so no answer names one withheld. A crew member's thread, or
  # one of another athanor, is not found.
  defp read_thread(ctx, %{"thread" => id} = args) when is_binary(id) and id != "" do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, {:turn, turn}} <- recall_reader(ctx, args),
         {:ok, %{kind: kind}} when kind in ["daily", "workspace"] <-
           Arca.ThreadStorage.get(actor, id),
         {:ok, messages, threads} <- reread(ctx, turn, id, past(args), page(args)) do
      {:ok, with_threads(%{thread: id, messages: messages, cursor: cursor(messages)}, threads)}
    else
      {:ok, %{}} -> {:error, {:not_found, "thread", id}}
      {:error, :not_found} -> {:error, {:not_found, "thread", id}}
      {:error, {_kind, _detail} = refusal} -> {:error, refusal}
      {:error, {_kind, _a, _b} = refusal} -> {:error, refusal}
      {:error, reason} -> {:error, refusal(reason, id)}
    end
  end

  defp read_thread(_ctx, _args),
    do: {:error, {:invalid_argument, "events requires a 'thread'"}}

  defp past(args), do: if(is_integer(args["after_seq"]), do: args["after_seq"])

  defp page(args) do
    case args["limit"] do
      n when is_integer(n) and n > 0 -> min(n, @read_page_max)
      _ -> @read_page_max
    end
  end

  defp query(q) when is_binary(q) do
    cond do
      byte_size(q) > @query_max ->
        {:error, {:invalid_argument, "search takes a query of at most #{@query_max} bytes"}}

      String.trim(q) == "" ->
        {:error, {:invalid_argument, "search needs a query"}}

      true ->
        {:ok, String.trim(q)}
    end
  end

  defp query(_q), do: {:error, {:invalid_argument, "search needs a query"}}

  # Who reads: the person at the door, or in a chain the open turn of the
  # person's Aqua the lineage names, held by the holder that made the call.
  defp recall_reader(%Context{plane: :guest, user_id: user_id} = ctx, args)
       when is_binary(user_id) do
    case Tape.held_turn(ctx, args) do
      {:ok, %{requested_by: ^user_id} = turn} -> {:ok, {:turn, turn}}
      {:ok, _someone_else} -> {:error, :not_in_a_turn}
      {:error, :not_addressable} -> {:error, :not_in_a_turn}
      {:error, reason} -> {:error, refusal(reason, nil)}
    end
  end

  defp recall_reader(%Context{plane: :guest}, _args), do: {:error, :not_in_a_turn}
  defp recall_reader(%Context{}, _args), do: {:ok, :person}

  # A turn's reread of the thread `id` past the seq `past`: posts are read
  # a batch at a time until `most` are handed over or none is left, so
  # what is withheld is passed here and never by the caller. Each is
  # worded as the reader words it to one who has no roles to show it by,
  # named.
  defp reread(ctx, turn, id, past, most, answered \\ [], threads \\ []) do
    opts = [limit: @read_page_max, posts: true] ++ if past, do: [after_seq: past], else: []

    with rows when is_list(rows) <-
           Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), id, opts),
         {:ok, worded, joined} <- worded(ctx, turn, id, rows, most - length(answered)) do
      answered = answered ++ worded
      threads = Enum.sort(Enum.uniq(threads ++ joined))

      if length(answered) == most or length(rows) < @read_page_max,
        do: {:ok, answered, threads},
        else: reread(ctx, turn, id, List.last(rows).seq, most, answered, threads)
    end
  end

  defp worded(ctx, turn, id, rows, most) do
    case Aqua.Reader.join(ctx, turn, rows, [id], most) do
      {:ok, %{rows: handed, reading: reading, read_threads: joined}} ->
        reading = %{reading | removed: Aqua.Reader.removed(ctx, handed)}

        worded =
          for row <- handed, {:said, text} <- [Aqua.Reader.read(row, reading)] do
            %{render(row) | content: text, outside: Aqua.Reader.outside?(row, reading)}
          end

        {:ok, worded, joined}

      {:error, reason} ->
        {:error, refusal(reason, nil)}
    end
  end

  # The posts a search answers, where an older page starts, and the
  # threads they joined. The person's search joins and withholds nothing.
  # A turn's goes through the one rule (`Aqua.Tape.join_read/5`) a batch at
  # a time until its page is full or no match is left: it records what the
  # posts it answers depend on and nothing of those it withholds, and
  # where to go on is the last it answered.
  defp recalled(ctx, reader, needle, found, limit, so_far \\ {[], []})

  defp recalled(_ctx, :person, _needle, found, _limit, _so_far),
    do: {:ok, found.posts, found.next, nil}

  defp recalled(ctx, {:turn, turn} = reader, needle, found, limit, {answered, threads}) do
    rows = Enum.map(found.posts, & &1.message)

    case Tape.join_read(ctx, turn, :search, rows, limit - length(answered)) do
      {:ok, %{rows: handed, read_threads: joined}} ->
        now = Map.new(handed, &{&1.id, &1})

        kept =
          for %{message: %{id: id}} = one <- found.posts, row = now[id], do: %{one | message: row}

        answered = answered ++ kept
        threads = Enum.sort(Enum.uniq(threads ++ joined))

        cond do
          length(answered) == limit ->
            {:ok, answered, List.last(answered).message.id, threads}

          is_nil(found.next) ->
            {:ok, answered, nil, threads}

          true ->
            # A failure past the first batch names nothing of what it passed.
            case older(ctx, needle, found.next, @search_max) do
              {:ok, next} -> recalled(ctx, reader, needle, next, limit, {answered, threads})
              {:error, _} -> {:error, {:unavailable, "Storage"}}
            end
        end

      {:error, reason} ->
        {:error, refusal(reason, nil)}
    end
  end

  defp with_threads(answer, nil), do: answer
  defp with_threads(answer, threads), do: Map.put(answer, :read_threads, threads)

  defp storage({:ok, _} = ok, _arg, _value), do: ok

  defp storage({:error, :not_found}, arg, value),
    do: {:error, {:invalid_argument, "#{arg} '#{value}' is not a post of this athanor"}}

  defp storage({:error, _}, _arg, _value), do: {:error, {:unavailable, "Storage"}}

  # One post a search found: where it is, who wrote it, and the text
  # around the match.
  defp pointer(%{message: message, thread: thread}, needle) do
    %{
      thread: thread.id,
      kind: thread.kind,
      message: message.id,
      seq: message.seq,
      by: said_by(message),
      outside: Aqua.Reader.schedule_of(message) != nil,
      at: message.inserted_at,
      snippet: snippet(message.content || "", needle)
    }
    |> Map.merge(if thread.kind == "daily", do: %{day: thread.day}, else: %{title: thread.title})
  end

  @doc """
  The text of `content` around the first place it holds `needle`, case
  folded as the search folds it: whole characters only, on one line, at
  most #{@snippet_max} bytes, an ellipsis where text was left out.
  """
  @spec snippet(String.t(), String.t()) :: String.t()
  def snippet(content, needle) when is_binary(content) and is_binary(needle) do
    graphemes = content |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.graphemes()
    at = match_at(graphemes, String.downcase(needle))
    from = max(at - 40, 0)
    lead = if from > 0, do: "…", else: ""
    window(Enum.drop(graphemes, from), lead, byte_size(lead))
  end

  # The index of the grapheme the first match begins in, 0 for none.
  defp match_at(graphemes, needle) do
    lowered = Enum.map(graphemes, &String.downcase/1)

    case :binary.match(IO.iodata_to_binary(lowered), needle) do
      {offset, _} ->
        lowered
        |> Enum.scan(0, &(byte_size(&1) + &2))
        |> Enum.find_index(&(&1 > offset))
        |> Kernel.||(0)

      :nomatch ->
        0
    end
  end

  # Graphemes from the start until the bound, leaving room for a closing
  # ellipsis when any are left out.
  defp window(graphemes, lead, used) do
    total = graphemes |> Enum.map(&byte_size/1) |> Enum.sum()

    if used + total <= @snippet_max do
      lead <> Enum.join(graphemes)
    else
      room = @snippet_max - used - byte_size("…")

      {taken, _} =
        Enum.reduce_while(graphemes, {[], 0}, fn g, {acc, size} ->
          if size + byte_size(g) <= room,
            do: {:cont, {[g | acc], size + byte_size(g)}},
            else: {:halt, {acc, size}}
        end)

      lead <> (taken |> Enum.reverse() |> Enum.join()) <> "…"
    end
  end

  # ---------------------------------------------------------------------------
  # Shared threads, read for the person
  # ---------------------------------------------------------------------------

  # From a turn of the person's own Aqua, and under their own seat: the
  # threads they sit in, and only those; for a question asked beside a
  # chat (`asked_beside/2`), that chat alone, marked as where it was
  # asked. A chain with no open turn behind it, such as a reagent's run
  # started by a key, a webhook or a schedule, reads none; the turn's
  # person is the caller's.
  defp shared_threads(ctx, args) do
    with {:ok, turn} <- reader(ctx, args),
         {:ok, listed} <- Sanctum.SharedThreads.listed(ctx.instance, turn.requested_by) do
      beside = Aqua.Tape.asked_beside(turn)

      threads =
        for entry <- listed, asked_beside(turn, entry.id) == :ok do
          %{
            id: entry.id,
            title: entry.title,
            people: entry.people,
            last_activity: entry.last_activity,
            unread: entry.unread,
            archived: entry.archived
          }
          |> then(&if(beside, do: Map.put(&1, :asked_here, true), else: &1))
        end

      {:ok, %{threads: threads, count: length(threads)}}
    end
  end

  # A thread the person's list of threads does not name, one they hold no
  # seat in or one archived, answers as a missing one does.
  defp shared_thread(ctx, id, args) do
    with {:ok, turn} <- reader(ctx, args),
         :ok <- asked_beside(turn, id),
         {:ok, %{text: text, unread: unread}} <-
           Aqua.RoomExcerpt.read_marked(ctx, %{shared_thread_id: id}) do
      {:ok, %{thread: id, unread: unread, text: text}}
    end
  end

  # The thread's lines that hold `q`, newest first, read as `threads.read`
  # reads (`Aqua.RoomExcerpt.find/3`), under the same seat and the same
  # chat.
  defp search_thread(ctx, id, q, args) do
    with {:ok, turn} <- reader(ctx, args),
         :ok <- asked_beside(turn, id),
         {:ok, %{text: text, count: count}} <-
           Aqua.RoomExcerpt.find(ctx, %{shared_thread_id: id}, q) do
      {:ok, %{thread: id, count: count, text: text}}
    end
  end

  defp reader(%Context{user_id: user_id} = ctx, args) when is_binary(user_id) do
    case Aqua.Tape.calling_turn(ctx, args) do
      {:ok, %{requested_by: ^user_id} = turn} -> {:ok, turn}
      {:ok, _someone_else} -> {:error, :not_in_a_turn}
      {:error, :not_addressable} -> {:error, :not_in_a_turn}
      {:error, _} = refused -> refused
    end
  end

  defp reader(_ctx, _args), do: {:error, :not_in_a_turn}

  # The one rule of a tool call that names a shared thread: in a turn
  # whose question was asked beside a chat (`Aqua.Tape.asked_beside/1`,
  # bound at its send and kept by every turn done on the question's
  # behalf, `Aqua.Crew`), that chat alone; in any other turn, any thread
  # the person sits in, as the seat checks after it decide. The refusal
  # names the chat by its id alone: its title is its members' words.
  defp asked_beside(turn, id) do
    case Aqua.Tape.asked_beside(turn) do
      nil ->
        :ok

      %{"shared_thread_id" => ^id} ->
        :ok

      %{"shared_thread_id" => beside} ->
        {:error,
         {:invalid_argument,
          "This question was asked beside the shared thread #{beside}; Aqua reads only that chat for it."}}
    end
  end

  # One of the person's canvas versions placed as a shared thread's page
  # (`Sanctum.SharedThreads.set_page/4`), which checks at its commit, under
  # the thread's lock, the turn held at its fence and the person's seat.
  defp place_page(ctx, id, %{"canvas" => canvas} = args) when is_binary(canvas) do
    with {:ok, turn} <- soul_turn(ctx, args),
         :ok <- seated(ctx, turn, id),
         {:ok, version} <- page_version(ctx, canvas),
         {:ok, _thread} <-
           Sanctum.SharedThreads.set_page(id, ctx, version, %{turn_id: turn.id, fence: turn.fence}) do
      %{publisher: publisher, name: name, version: number} = version.reference
      {:ok, %{thread: id, page: Prima.EntryRef.build("t", publisher, name, number)}}
    end
  end

  defp place_page(_ctx, _id, _args),
    do: {:error, {:invalid_argument, "page takes a thread and the canvas placed there"}}

  # The canvas version `canvas` names, read from the person's own
  # registry: its reference, its release digest, its manifest and its
  # declaration, which `set_page/4` holds to a canvas's.
  defp page_version(ctx, canvas) do
    case Prima.EntryRef.parse(canvas) do
      {:ok, %Prima.EntryRef{kind: "t", namespace: publisher, name: name, version: version}}
      when is_binary(version) ->
        installed(ctx, canvas, %{publisher: publisher, name: name, version: version})

      _no_version ->
        {:error,
         {:invalid_argument,
          "canvas is one of your canvas versions, its reference with its version"}}
    end
  end

  defp installed(ctx, canvas, reference) do
    case Compendium.inspect_entry(ctx, canvas) do
      {:ok, %{"release_digest" => digest, "manifest" => stored}} ->
        manifest = manifest(stored)

        case Compendium.tincture_declaration(manifest) do
          {:ok, declaration} ->
            {:ok,
             %{
               reference: reference,
               version_digest: digest,
               manifest: manifest,
               declaration: declaration
             }}

          {:error, _not_a_tincture} ->
            {:error, {:invalid_argument, "Only a canvas is a thread's page"}}
        end

      {:error, {:not_found, _entry}} ->
        {:error, {:not_found, "canvas", canvas}}

      {:error, _} = unread ->
        unread
    end
  end

  defp manifest(stored) when is_map(stored), do: stored
  defp manifest(stored) when is_binary(stored), do: Jason.decode!(stored)

  # A thread's state as Aqua reads it (`Arca.FrameState.read/4`): every
  # key or one, newest first, the head never among them, cut at the bytes
  # a shared thread's excerpt holds, each with its revision and who set it;
  # an answer cut short names how many keys it left out.
  defp state(ctx, args) do
    with {:ok, turn} <- soul_turn(ctx, args),
         {:ok, scope, reader} <- state_scope(ctx, turn, args["thread"]),
         {:ok, selection} <- selection(args["key"]),
         {:ok, %{items: items}} <-
           read_state(Context.actor(ctx), reader, scope, selection, args["thread"]) do
      fitted = fit_state(items)

      case length(items) - length(fitted) do
        0 -> {:ok, %{items: fitted}}
        left_out -> {:ok, %{items: fitted, left_out: left_out}}
      end
    end
  end

  # One key written as Aqua's, for the person, on the revision it read
  # (`Arca.FrameState.put/4`), which checks the turn and its stamp at its
  # commit, and in a shared thread the person's seat. Never a send.
  defp put_state(ctx, %{"key" => key, "value" => text, "base" => base} = args)
       when is_binary(key) and is_binary(text) and is_integer(base) do
    with {:ok, turn} <- soul_turn(ctx, args),
         {:ok, scope, _reader} <- state_scope(ctx, turn, args["thread"]),
         {:ok, value} <- state_value(text) do
      case Arca.FrameState.put(
             Context.actor(ctx),
             {:turn, turn.id,
              %{
                fence: turn.fence,
                grant: :stored,
                verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
              }},
             scope,
             %{key: key, value: value, base: base, send: false}
           ) do
        {:ok, %{revision: revision}} -> {:ok, %{key: key, revision: revision}}
        {:error, {:stale, revision, _value}} -> {:error, {:stale, revision}}
        {:error, reason} -> {:error, state_refusal(reason, args["thread"])}
      end
    end
  end

  defp put_state(_ctx, _args),
    do: {:error, {:invalid_argument, "put takes a key, its value as JSON text and its base"}}

  # The open turn a chain's call is the soul's own step of: the turn the
  # gate's lineage names, of the person's asking, at the fence it holds
  # (`Arca.TurnStorage.own_turn/3`), whose agent is the soul. A page's step
  # through the turn, a reagent's run, a crew member's turn and a call of
  # no such turn are each `:not_in_a_turn`, the one public refusal.
  defp soul_turn(%Context{user_id: user_id} = ctx, args) when is_binary(user_id) do
    case Arca.TurnStorage.own_turn(Context.actor(ctx), user_id, args) do
      {:ok, turn} ->
        if Prima.AgentRef.soul?(turn.agent), do: {:ok, turn}, else: {:error, :not_in_a_turn}

      {:error, reason} when reason in [:by_page, :by_reagent, :not_open] ->
        {:error, :not_in_a_turn}

      {:error, _} = refused ->
        refused
    end
  end

  defp soul_turn(_ctx, _args), do: {:error, :not_in_a_turn}

  # The state a call reaches: without `thread`, the turn's own thread's,
  # the Daily shelf from a daily turn, read for the athanor; with it, a
  # shared thread's the person sits in, read under their seat.
  defp state_scope(ctx, turn, nil) do
    case Arca.ThreadStorage.get(Context.actor(ctx), turn.thread_id) do
      {:ok, %{kind: "daily"}} -> {:ok, "daily:" <> ctx.athanor_id, :athanor}
      {:ok, %{kind: "workspace"}} -> {:ok, turn.thread_id, :athanor}
      {:ok, _other} -> {:error, :not_in_a_turn}
      {:error, :not_found} -> {:error, :not_in_a_turn}
      {:error, _} = unread -> unread
    end
  end

  defp state_scope(ctx, turn, id) when is_binary(id) do
    with :ok <- seated(ctx, turn, id),
         do: {:ok, id, {:seat, turn.requested_by}}
  end

  defp state_scope(_ctx, _turn, _id),
    do: {:error, {:invalid_argument, "thread is a shared thread's id"}}

  @doc """
  The one rule for the shared thread a turn's tool call names
  (`threads.page`, `threads.state`, `threads.put`, `card.read`,
  `card.put`, `aqua.share_offer`): in a turn whose question was asked
  beside a chat, that chat alone, any other refused by naming it (the
  same rule `threads.list`, `threads.read` and `threads.search` keep);
  then a shared thread the turn's person sits in
  (`Sanctum.SharedThreads.get/3`). Every other target, another of
  the person's own threads, the Daily shelf and the turn's own thread
  among them, is `{:not_found, "Thread", id}`, as a thread without their
  seat is; the caller's omitted `thread` is the turn's own, never this.
  """
  @spec seated(Context.t(), Aqua.Tape.turn(), String.t()) :: :ok | {:error, term()}
  def seated(%Context{} = ctx, %{requested_by: person} = turn, id) when is_binary(id) do
    with :ok <- asked_beside(turn, id) do
      case Sanctum.SharedThreads.get(ctx.instance, person, id) do
        {:ok, _thread} -> :ok
        {:error, {:not_found, _what, _id}} -> {:error, {:not_found, "Thread", id}}
        {:error, _} = unread -> unread
      end
    end
  end

  defp selection(nil), do: {:ok, :all}
  defp selection(key) when is_binary(key), do: {:ok, {:key, key}}
  defp selection(_key), do: {:error, {:invalid_argument, "key is a string"}}

  defp read_state(actor, reader, scope, selection, thread) do
    case Arca.FrameState.read(actor, reader, scope, selection) do
      {:ok, _read} = read -> read
      {:error, reason} -> {:error, state_refusal(reason, thread)}
    end
  end

  defp state_value(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, {:invalid_argument, "value is JSON text; null removes the key"}}
    end
  end

  # A shared thread the person holds no seat in, or one closed, answers as
  # a missing one does.
  defp state_refusal(reason, thread) when reason in [:not_found, :archived] and is_binary(thread),
    do: {:not_found, "Thread", thread}

  defp state_refusal(reason, _thread), do: reason

  # Newest first, as many as fit the bytes `Aqua.RoomExcerpt` cuts a shared
  # thread's lines at (`max_bytes/0`), always the newest one; each
  # names its member and whether a page or an Aqua set it.
  defp fit_state(items) do
    items
    |> Enum.map(fn item ->
      %{
        key: item.key,
        value: item.value,
        revision: item.revision,
        by: item.by,
        via: if(item.by_kind == "agent", do: "aqua", else: "page")
      }
    end)
    |> Enum.reduce_while({[], 0}, fn item, {taken, bytes} ->
      size = byte_size(Jason.encode!(item)) + 1

      if taken == [] or bytes + size <= Aqua.RoomExcerpt.max_bytes(),
        do: {:cont, {[item | taken], bytes + size}},
        else: {:halt, {taken, bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp render_thread(thread) do
    %{
      id: thread.id,
      title: thread.title,
      kind: thread.kind,
      tags: thread.tags || [],
      day: thread.day,
      parent_id: thread.parent_id,
      agent: if(thread.kind == "crew", do: thread.agent),
      archived_at: thread.archived_at,
      retired_at: thread.retired_at,
      created_by: thread.created_by,
      last_message_at: thread.last_message_at,
      at: thread.inserted_at
    }
  end

  defp cursor([]), do: nil
  defp cursor(rows), do: rows |> List.last() |> Map.get(:seq)

  # Whose words a post holds: what a schedule's run came to is the schedule's, never
  # the person's it was sent for.
  defp said_by(msg) do
    case Aqua.Reader.schedule_of(msg) do
      nil -> msg.sent_by
      schedule -> "the schedule \"#{schedule}\""
    end
  end

  defp render(msg) do
    %{
      id: msg.id,
      seq: msg.seq,
      author: msg.author,
      kind: msg.kind,
      content: msg.content,
      status: msg.status,
      sent_by: said_by(msg),
      outside: Aqua.Reader.schedule_of(msg) != nil,
      reply_to: msg.reply_to,
      outcome: msg.outcome,
      workspace: msg.workspace_id,
      at: msg.inserted_at
    }
  end
end
