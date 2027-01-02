// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach, and
//! every statement that reads or writes them.

/// Marks a statement as this crate's.
pub(crate) enum OpusTables {}

/// Where each of this crate's consumers keeps its place, and what it gave up
/// on.
pub(crate) const CURSORS: &str = "opus_cursors";
pub(crate) const GIVEN_UP: &str = "opus_parked";

arca::domain! {
    OpusTables, prefix = "opus_", after = ["sanctum_", "compendium_"];
    migrations = "migrations/";
    tables {
        opus_runs: Athanor,
        opus_attempts: Athanor,
        opus_live: Home,
        opus_trees: Home,
        opus_kept: Athanor,
        opus_uncertain: Athanor,
        opus_lines: Athanor,
        opus_pins: Athanor,
        opus_run_events: Athanor,
        opus_rates: Athanor,
        opus_holds: Athanor,
        opus_schedules: Athanor,
        opus_schedule_occurrences: Athanor,
        opus_fires: Athanor,
        opus_due: Home,
        opus_webhooks: Athanor,
        opus_slugs: Home,
        opus_deliveries: Athanor,
        opus_armed: Athanor,
        opus_notes: Athanor,
        opus_feeds: Athanor,
        opus_feed_results: Athanor,
        opus_definitions: Athanor,
        opus_programs: Athanor,
        opus_sessions: Athanor,
        opus_unheard: Athanor,
        opus_attached: Home,
        opus_folders: Home,
        opus_disks: Home,
        opus_disks_left: Home,
        opus_tool_servers: Athanor,
        opus_file_trees: Athanor,
        opus_tools: Athanor,
        opus_tool_asks: Home,
        opus_files: Athanor,
        opus_file_offers: Shared,
        opus_file_receipts: Athanor,
        opus_file_sweeps: Home,
        opus_usage: Home,
        opus_usage_athanors: Home,
        opus_usage_reports: Home,
        opus_cursors: Home,
        opus_parked: Home,
    }
    blobs {
        opus_files.digest held_by holder,
        opus_file_offers.snapshot held_by holder,
        opus_file_receipts.custody held_by holder,
    }
    row_bytes { opus_kept.stored_bytes yields yields_bytes }
    sources {
        // What a run says, and why it ended, is from what it has read by then:
        // that is added there before it is told any of it (`READS`).
        opus_runs (function, changes) from read_scopes,
        opus_schedules (title, starts) from source_scopes,
        opus_notes (note) from source_scopes,
        // Its result is its run's, which has its own, and people alone read it.
        opus_feeds (name, binding) from source_scopes,
        opus_files (digest) from source_scopes,
        // What the last of a path is called is from `name_scopes` as well, which
        // a file keeps by itself where its whole folder is moved. This is a list
        // for each folder.
        opus_files (path, folder) from folder_scopes,
        opus_file_offers (name, digest) from source_scopes,
        opus_file_receipts (name, folder, digest) from source_scopes,
    }
    sourceless {
        opus_attempts: "How far an attempt of a run is.",
        opus_kept: "Numbers.",
        opus_uncertain: "By which key a run sent something.",
        opus_lines: "What a run asked for is its own, whose row has them.",
        opus_pins: "Where a run was let go, which its row says the sources of.",
        opus_run_events: "What a run said, whose row has them.",
        opus_rates: "Numbers.",
        opus_holds: "Numbers.",
        opus_schedule_occurrences: "When a schedule was due, and which run that began.",
        opus_fires: "Times.",
        opus_webhooks: "A person alone sets one.",
        opus_deliveries: "What was sent from outside, by its id.",
        opus_armed: "Numbers.",
        opus_feed_results: "A number.",
        opus_definitions: "A number.",
        opus_programs: "A person alone sets one.",
        opus_sessions: "How far a session of a program is.",
        opus_unheard: "Which process of a program nobody heard out.",
        opus_tool_servers: "A person alone sets one.",
        opus_file_trees: "Numbers.",
        opus_tools: "What a tool server says of itself.",
    }
}

arca::statements! { OpusTables;
    // --- Runs ---

    // An open attempt, or one that ended of late, by its run's id alone.
    LIVE = query "SELECT l.athanor_id, l.person_id, l.standing_id, l.generation, l.opening, l.runner,
        l.claim_until, l.lease_until, l.deadline, l.ended, l.closed_digest, l.closed_answer
        FROM opus_live l WHERE l.run_id = :run_id";
    ADD_LIVE = insert opus_live (run_id, athanor_id, person_id, standing_id, generation, opening,
        runner, claim_until, lease_until, deadline, settling, ended, refusal, written, closed_digest,
        closed_answer, kill_owed, kept_until, record);
    // What asked for a run or a session of a program that is open, by its place
    // among the home's records.
    ASKED_BY = query "SELECT l.record AS n FROM opus_live l WHERE l.run_id = :run_id
        UNION ALL SELECT a.record AS n FROM opus_attached a WHERE a.session_id = :run_id LIMIT 1";
    GIVE_OUT = update opus_live set "deadline = :deadline, claim_until = :claim_until"
        where "run_id = :run_id AND ended IS NULL";
    CLAIM = update opus_live set "runner = :runner, lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL AND runner IS NULL";
    RENEW = update opus_live set "lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL";
    // While its end is written down it is this opening's to hold, whoever
    // held it before.
    SETTLING = update opus_live set "settling = 1" where "run_id = :run_id AND ended IS NULL";
    // The first end stands, and goes behind every other of its athanor.
    END_LIVE = update opus_live set "ended = :ended, refusal = :refusal, written = :written, kill_owed = :kill_owed, kept_until = :kept_until, settling = 0,
        ended_at = max(:now,
            (SELECT coalesce(max(o.ended_at), 0) + 1 FROM opus_live o WHERE o.athanor_id = opus_live.athanor_id),
            (SELECT coalesce(max(t.ended_at), 0) + 1 FROM opus_trees t WHERE t.athanor_id = opus_live.athanor_id))"
        where "run_id = :run_id AND ended IS NULL";
    CLOSE_LIVE = update opus_live set "closed_digest = :closed_digest, closed_answer = :closed_answer"
        where "run_id = :run_id";
    // Every attempt nobody holds any more: unclaimed past its time to be
    // claimed, or claimed and past its lease.
    LAPSED = query "SELECT l.run_id FROM opus_live l
        WHERE l.ended IS NULL AND ((l.runner IS NULL AND l.claim_until <= :claim_until)
            OR (l.runner IS NOT NULL AND l.lease_until <= :lease_until)) ORDER BY l.run_id LIMIT 64";
    // Every attempt another opening gave out and left open.
    ORPHANED = query "SELECT l.run_id FROM opus_live l
        WHERE l.ended IS NULL AND l.opening <> :opening ORDER BY l.run_id LIMIT 64";
    // Every attempt of one opening that a runner has.
    CLAIMED = query "SELECT l.run_id, l.generation, l.runner, l.athanor_id FROM opus_live l
        WHERE l.ended IS NULL AND l.opening = :opening AND l.runner IS NOT NULL ORDER BY l.run_id";
    OWED = query "SELECT l.run_id, l.athanor_id, l.opening FROM opus_live l WHERE l.kill_owed = 1 ORDER BY l.run_id";
    TOLD = update opus_live set "kill_owed = 0" where "run_id = :run_id";
    OVER = delete opus_live where "ended IS NOT NULL AND written = 1 AND kill_owed = 0 AND kept_until <= :kept_until";
    // The ends of an athanor's runs that its own rows do not say yet. They
    // are looked for in the home's list, which is short, and not among every
    // run there was.
    UNWRITTEN = query "SELECT l.run_id, l.ended, l.refusal FROM opus_live l
        CROSS JOIN own_opus_runs r ON r.run_id = l.run_id
        WHERE l.athanor_id = :athanor_id AND l.ended IS NOT NULL AND l.written = 0
        ORDER BY l.run_id LIMIT :most";
    // The end of one run, where only the home's list says it.
    FIRST_END = query "SELECT l.run_id, l.ended, l.refusal FROM opus_live l
        WHERE l.run_id = :run_id AND l.ended IS NOT NULL AND l.written = 0";
    ENDED_AT = query "SELECT l.ended_at AS n FROM opus_live l WHERE l.run_id = :run_id AND l.ended_at IS NOT NULL";
    WRITTEN = update opus_live set "written = 1" where "run_id = :run_id";

    // A run of this athanor, with how its attempt stands while it is open. Of
    // a tree that is being deleted nobody is told, whatever is left of it.
    RUN = query "SELECT r.run_id, r.entry, r.manifest, r.artifact, r.changes, r.most_output, r.function, r.origin, r.standing_id, r.thread_id, r.parent_id, r.root_id, r.depth,
        r.read_scopes, r.started_at, r.ended_at, r.output, r.answered, l.runner, l.claim_until, l.lease_until,
        coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal
        FROM own_opus_runs r LEFT JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id = :run_id AND NOT EXISTS (SELECT 1 FROM opus_trees t
            WHERE t.root_id = r.root_id AND t.state = 'going')";
    RUNS = query "SELECT r.run_id, r.entry, r.manifest, r.artifact, r.changes, r.most_output, r.function, r.origin, r.standing_id, r.thread_id, r.parent_id, r.root_id, r.depth,
        r.read_scopes, r.started_at, r.ended_at, NULL AS output, r.answered, l.runner, l.claim_until, l.lease_until,
        coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal
        FROM own_opus_runs r LEFT JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id < :before AND (:named IS NULL OR instr(lower(r.entry), :named) > 0)
            AND (:open = 0 OR coalesce(r.ended, l.ended) IS NULL)
            AND NOT EXISTS (SELECT 1 FROM opus_trees t
            WHERE t.root_id = r.root_id AND t.state = 'going')
        ORDER BY r.run_id DESC LIMIT :most";
    // What one was called with, as far as it is kept.
    INPUT = query "SELECT r.input FROM own_opus_runs r WHERE r.run_id = :run_id AND r.input IS NOT NULL AND NOT EXISTS (SELECT 1 FROM opus_trees t
            WHERE t.root_id = r.root_id AND t.state = 'going')";
    // What a page draws of the last ones.
    RECENT_RUNS = query "SELECT r.run_id, r.parent_id, r.entry, r.function, r.origin, r.started_at, r.ended_at,
            coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal, r.answered
        FROM own_opus_runs r LEFT JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id < :before AND NOT EXISTS (SELECT 1 FROM opus_trees t
            WHERE t.root_id = r.root_id AND t.state = 'going')
        ORDER BY r.run_id DESC LIMIT :most";
    // The column `connection` is written and read by nothing: to drop it would
    // write every run there is anew as the home opens.
    ADD_RUN = insert opus_runs (run_id, entry, manifest, artifact, changes, most_output, function, origin, standing_id, thread_id, parent_id,
        root_id, depth, call_key, call_digest, read_scopes, started_at, ended, refusal,
        output, ended_at, input, answered, began_after);
    // The first end stands.
    END_RUN = update opus_runs set "ended = :ended, refusal = :refusal, output = :output, answered = :answered, not_allowed = :not_allowed, ended_at = :ended_at"
        where "run_id = :run_id AND ended IS NULL";
    TREE = query "SELECT r.run_id, r.parent_id, r.ended FROM own_opus_runs r
        WHERE r.root_id = :root_id ORDER BY r.run_id";
    OPEN_UNDER = query "SELECT r.run_id FROM own_opus_runs r
        WHERE r.standing_id = :standing_id AND r.ended IS NULL ORDER BY r.run_id";
    // Those that began before a record, of what one standing started or of all.
    OPEN_BEFORE = query "SELECT r.run_id FROM own_opus_runs r
        WHERE r.ended IS NULL AND r.began_after < :before
            AND (:standing_id IS NULL OR r.standing_id = :standing_id) ORDER BY r.run_id";
    READS = update opus_runs set "read_scopes = :read_scopes" where "run_id = :run_id";
    BY_KEY = query "SELECT r.run_id FROM own_opus_runs r WHERE r.call_key = :call_key AND NOT EXISTS (SELECT 1 FROM opus_trees t
            WHERE t.root_id = r.root_id AND t.state = 'going')";
    LAST_GIVEN = query "SELECT r.run_id FROM own_opus_runs r
        WHERE r.call_key > :begins AND r.call_key < :ends
        AND substr(r.call_key, length(:begins) + 1) NOT GLOB '*[^0-9]*'
        ORDER BY r.run_id DESC LIMIT 1";
    CALLED = query "SELECT r.run_id, r.call_digest, r.ended
        FROM own_opus_runs r WHERE r.call_key = :call_key";
    // Whether an attempt of a run of this athanor is open and still held at
    // the time given for both of its deadlines, or this very transaction
    // writes down its end.
    HOLDS = query "SELECT count(*) AS n
        FROM own_opus_runs r JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id = :run_id AND l.generation = :generation AND l.ended IS NULL
            AND (l.settling = 1 OR (l.runner IS NULL AND l.claim_until > :claim_until)
                OR (l.runner IS NOT NULL AND l.lease_until > :lease_until))";

    ATTEMPT = query "SELECT a.state, a.holds_credential FROM own_opus_attempts a
        WHERE a.run_id = :run_id AND a.generation = :generation";
    ADD_ATTEMPT = insert opus_attempts (run_id, generation, opening, state, holds_credential);
    SET_ATTEMPT = update opus_attempts set "state = :state"
        where "run_id = :run_id AND generation = :generation";
    HOLDS_CREDENTIAL = update opus_attempts set "holds_credential = 1"
        where "run_id = :run_id AND generation = :generation";

    // The posts of a run whose effect nobody knows. One that was sent and not
    // answered is on its way for as long as the run goes on.
    UNSURE = query "SELECT u.op, u.post_key FROM own_opus_uncertain u
        WHERE u.run_id = :run_id AND (u.state = 'unknown' OR (u.state = 'sent' AND :over = 1)) ORDER BY u.n";
    POSTS = query "SELECT count(*) AS n FROM own_opus_uncertain u WHERE u.run_id = :run_id";
    POST = query "SELECT u.state FROM own_opus_uncertain u
        WHERE u.run_id = :run_id AND u.op = :op AND u.post_key = :post_key";
    ADD_POST = insert opus_uncertain (run_id, op, post_key, state, n);
    SET_POST = update opus_uncertain set "state = :state"
        where "run_id = :run_id AND op = :op AND post_key = :post_key";

    LINE = query "SELECT l.digest, l.state, l.card_id, l.pin_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.ask_no = :ask_no";
    LAST_ANSWER = query "SELECT l.digest, l.state, l.card_id, l.pin_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.digest = :digest AND l.state IN ('spent', 'no', 'denied')
        ORDER BY l.ask_no DESC LIMIT 1";
    // How often a run was told that a call of its own was not allowed.
    REFUSALS = query "SELECT count(*) AS n FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.digest = :digest AND l.state IN ('denied', 'unanswered')";
    ADD_LINE = insert opus_lines (run_id, ask_no, digest, state, card_id, pin_id);
    SET_LINE = update opus_lines set "state = :state, card_id = :card_id, pin_id = :pin_id"
        where "run_id = :run_id AND ask_no = :ask_no";
    // The card a run waits at, if a call of it waits at one.
    PARKED = query "SELECT l.card_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.state = 'open' ORDER BY l.ask_no LIMIT 1";
    // Those that go on: one that ended is told nothing more.
    WAITING_AT = query "SELECT DISTINCT l.run_id FROM own_opus_lines l
        JOIN own_opus_runs r ON r.run_id = l.run_id
        WHERE l.card_id = :card_id AND l.state = 'open' AND r.ended IS NULL ORDER BY l.run_id";
    // What the last guarded call of a run came to, by its number.
    LAST_ASKED = query "SELECT l.state FROM own_opus_lines l
        WHERE l.run_id = :run_id ORDER BY l.ask_no DESC LIMIT 1";
    NOT_ALLOWED = query "SELECT r.not_allowed AS state FROM own_opus_runs r
        WHERE r.run_id = :run_id AND r.not_allowed IS NOT NULL";
    // The last of the numbers the home itself gave a run's calls.
    LAST_LINE = query "SELECT coalesce(max(l.ask_no), 0) AS n FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.ask_no >= :first";
    SETTLE = update opus_lines set "state = :state" where "card_id = :card_id AND state = 'open'";

    PIN = query "SELECT p.ask_no, p.origin, p.address, p.expires_at FROM own_opus_pins p
        WHERE p.run_id = :run_id AND p.pin_id = :pin_id";
    ADD_PIN = insert opus_pins (run_id, pin_id, ask_no, origin, address, expires_at);

    // What it said alone, and that with each state it went into.
    EVENTS = query "SELECT e.seq, e.event FROM own_opus_run_events e
        WHERE e.run_id = :run_id AND e.seq > :seq AND e.event IS NOT NULL ORDER BY e.seq LIMIT :most";
    TOLD_OF = query "SELECT e.seq, e.event, e.state, e.card_id FROM own_opus_run_events e
        WHERE e.run_id = :run_id AND e.seq > :seq ORDER BY e.seq LIMIT :most";
    LAST_EVENT = query "SELECT coalesce(max(e.seq), 0) AS n FROM own_opus_run_events e WHERE e.run_id = :run_id";
    ADD_EVENT = insert opus_run_events (run_id, seq, event, state, card_id);

    RATE = query "SELECT t.began, t.taken FROM own_opus_rates t
        WHERE t.run_id = :run_id AND t.bucket = :bucket";
    ADD_RATE = insert opus_rates (run_id, bucket, began, taken);
    SET_RATE = update opus_rates set "began = :began, taken = :taken"
        where "run_id = :run_id AND bucket = :bucket";

    // What a tree holds and has taken of one kind, by whoever holds it.
    TAKEN = query "SELECT coalesce(sum(h.held), 0) AS held, coalesce(sum(h.spent), 0) AS spent
        FROM own_opus_holds h WHERE h.root_id = :root_id AND h.kind = :kind";
    HELD = query "SELECT h.held, h.spent FROM own_opus_holds h
        WHERE h.root_id = :root_id AND h.kind = :kind AND h.held_by = :held_by";
    ADD_HOLD = insert opus_holds (root_id, kind, held_by, held, spent);
    SET_HOLD = update opus_holds set "held = :held, spent = :spent"
        where "root_id = :root_id AND kind = :kind AND held_by = :held_by";
    LET_GO = update opus_holds set "held = 0" where "root_id = :root_id AND held_by = :held_by";

    // --- What is kept of a tree, and for how long ---

    // Every tree there is, for whoever has entered nobody's rows.
    TREE_ROW = query "SELECT t.said FROM opus_trees t WHERE t.root_id = :root_id";
    ADD_TREE = insert opus_trees (root_id, athanor_id, said, state, due_at, ended_at);
    // The first end stands, and how far the home is with it.
    TREE_ENDS = update opus_trees set "state = 'over', due_at = :due_at, ended_at = :ended_at"
        where "root_id = :root_id AND state = 'open'";
    TREE_SAID = update opus_trees set "said = :said" where "root_id = :root_id";
    TREE_STANDS = update opus_trees set "state = :state, due_at = :due_at" where "root_id = :root_id";
    FORGOTTEN = delete opus_trees where "root_id = :root_id";
    COUNTING = query "SELECT t.counted, t.at_run, t.at_seq FROM opus_trees t WHERE t.root_id = :root_id";
    COUNTS_ON = update opus_trees set "counted = :counted, at_run = :at_run, at_seq = :at_seq"
        where "root_id = :root_id";
    // What is kept of a tree is charged by its one row here.
    KEPT = query "SELECT count(*) AS n FROM own_opus_kept k WHERE k.root_id = :root_id";
    ADD_KEPT = insert opus_kept (root_id, stored_bytes, yields_bytes);
    KEPT_YIELDS = update opus_kept set "yields_bytes = stored_bytes * :yields" where "root_id = :root_id";
    DROP_KEPT = delete opus_kept where "root_id = :root_id";
    // The next of those the home knows, whether or not anything of theirs is
    // due, and how far their history was looked at where that is due. None of
    // it waits past the latest there is by now but for a clock that was ahead.
    TURNS = query "SELECT a.athanor_id, a.person_id,
            CASE WHEN a.history_at <= :now OR a.history_at > :latest THEN a.history END AS history
        FROM opus_usage_athanors a WHERE a.athanor_id > :after ORDER BY a.athanor_id LIMIT :most";
    // Nobody has its end to read from now on, and it is kept until then.
    TREE_TOLD = update opus_trees set "state = 'told', due_at = :due_at, kept_until = :kept_until"
        where "root_id = :root_id";
    KEPT_UNTIL = query "SELECT coalesce(t.kept_until, 0) AS n FROM opus_trees t WHERE t.root_id = :root_id";
    DUE_TREE = query "SELECT t.root_id, t.state FROM opus_trees t
        WHERE t.athanor_id = :athanor_id AND t.due_at <= :now ORDER BY t.due_at LIMIT 1";
    // Those that may go before their time and have anything to give back, the
    // one that ended first before any other: those that were read, and those
    // that waited long enough for whoever was told of them.
    GIVES_WAY = query "SELECT t.root_id, t.counted FROM opus_trees t
        WHERE t.athanor_id = :athanor_id AND t.state IN ('told', 'read')
            AND (t.state = 'read' OR t.due_at <= :now) AND t.counted > 0
        ORDER BY t.ended_at, t.root_id LIMIT :most";
    // So many of the times that a clock which was ahead gave.
    TREES_AHEAD = update opus_trees set "due_at = :due_at, kept_until = min(kept_until, :kept_until)" where "rowid IN
        (SELECT t.rowid FROM opus_trees t WHERE t.state = :state AND t.due_at > :latest LIMIT :most)";
    HISTORY_STANDS = update opus_usage_athanors set "history = :history, history_at = 0" where "athanor_id = :athanor_id";
    HISTORY_WAITS = update opus_usage_athanors set "history_at = :history_at" where "athanor_id = :athanor_id";
    TENDED = update opus_usage_athanors set "tended_as = :tended_as" where "athanor_id = :athanor_id";
    TENDS = query "SELECT count(*) AS n FROM opus_usage_athanors a
        WHERE a.athanor_id = :athanor_id AND a.tended_as = :run_id";
    HISTORY = query "SELECT r.run_id, r.parent_id, r.ended, coalesce(r.ended_at, r.started_at) AS ended_at
        FROM own_opus_runs r
        WHERE r.run_id > :after ORDER BY r.run_id LIMIT :most";

    // So many of what one run left of each kind: what is deleted of a tree is
    // deleted in pieces.
    DROP_LINES = delete opus_lines where "run_id = :run_id AND ask_no IN
        (SELECT l.ask_no FROM own_opus_lines l WHERE l.run_id = :run_id LIMIT :most)";
    DROP_PINS = delete opus_pins where "run_id = :run_id AND pin_id IN
        (SELECT p.pin_id FROM own_opus_pins p WHERE p.run_id = :run_id LIMIT :most)";
    DROP_RATES = delete opus_rates where "run_id = :run_id AND bucket IN
        (SELECT t.bucket FROM own_opus_rates t WHERE t.run_id = :run_id LIMIT :most)";
    DROP_POSTS = delete opus_uncertain where "run_id = :run_id AND (op, post_key) IN
        (SELECT u.op, u.post_key FROM own_opus_uncertain u WHERE u.run_id = :run_id LIMIT :most)";
    DROP_EVENTS = delete opus_run_events where "run_id = :run_id AND seq <= :upto";
    // The first events a run still has after one, and how many bytes each is.
    EVENT_BYTES = query "SELECT e.seq, coalesce(length(CAST(e.event AS BLOB)), 0) AS bytes
        FROM own_opus_run_events e WHERE e.run_id = :run_id AND e.seq > :after ORDER BY e.seq LIMIT :most";
    DROP_HOLDS = delete opus_holds where "root_id = :root_id AND (kind, held_by) IN
        (SELECT h.kind, h.held_by FROM own_opus_holds h WHERE h.root_id = :root_id LIMIT :most)";
    DROP_ATTEMPTS = delete opus_attempts where "run_id = :run_id AND generation IN
        (SELECT a.generation FROM own_opus_attempts a WHERE a.run_id = :run_id LIMIT :most)";
    RUN_BYTES = query "SELECT coalesce(length(CAST(r.input AS BLOB)), 0)
            + coalesce(length(CAST(r.changes AS BLOB)), 0)
            + coalesce(length(CAST(r.output AS BLOB)), 0) AS bytes
        FROM own_opus_runs r WHERE r.run_id = :run_id";
    DROP_RUN = delete opus_runs where "run_id = :run_id";
    DROP_ITS_OCCURRENCES = delete opus_schedule_occurrences where "run_id = :run_id";

    // --- Triggers ---

    // What is due by a time, after the last one looked at, and when the
    // first after that time is.
    DUE = query "SELECT d.standing_id, d.kind, d.due_at FROM opus_due d
        WHERE d.due_at <= :now AND (d.due_at > :due_at OR (d.due_at = :due_at AND d.standing_id > :standing_id))
        ORDER BY d.due_at, d.standing_id LIMIT 64";
    DUE_AFTER = query "SELECT min(d.due_at) AS due_at FROM opus_due d WHERE d.due_at > :now";
    FIRST_DUE = query "SELECT min(d.due_at) AS due_at FROM opus_due d";
    // When the first is due of all that is done with nobody there.
    FIRST_WAKE = query "SELECT min(w.due_at) AS due_at FROM (SELECT min(d.due_at) AS due_at FROM opus_due d
        UNION ALL SELECT min(s.due_at) AS due_at FROM opus_file_sweeps s) w";
    // The attempts and the sessions of programs that go on, whoever's they are.
    AT_WORK = query "SELECT (SELECT count(*) FROM opus_live l WHERE l.ended IS NULL)
        + (SELECT count(*) FROM opus_attached a WHERE a.ended IS NULL) AS n";
    // What is due later than a time.
    AHEAD = query "SELECT d.standing_id, d.kind, d.due_at FROM opus_due d
        WHERE d.due_at > :now AND d.standing_id > :standing_id ORDER BY d.standing_id LIMIT 64";
    EVERY_DUE = query "SELECT d.standing_id, d.kind, d.due_at FROM opus_due d
        WHERE d.standing_id > :standing_id ORDER BY d.standing_id LIMIT 64";
    DUE_OF = query "SELECT d.standing_id, d.kind, d.due_at FROM opus_due d WHERE d.standing_id = :standing_id";
    ADD_DUE = insert opus_due (standing_id, athanor_id, kind, due_at);
    DROP_DUE = delete opus_due where "standing_id = :standing_id";
    SLUG = query "SELECT s.standing_id FROM opus_slugs s WHERE s.slug = :slug";
    ADD_SLUG = insert opus_slugs (slug, athanor_id, standing_id);
    DROP_SLUG = delete opus_slugs where "standing_id = :standing_id";
    // The runs an athanor has open, by the home's own list alone.
    OPEN_OF = query "SELECT l.run_id FROM opus_live l
        WHERE l.athanor_id = :athanor_id AND l.ended IS NULL ORDER BY l.run_id";

    // The run a schedule, a feed or a webhook last started is said for as long
    // as it is kept.
    SCHEDULE = query "SELECT s.standing_id, s.title, s.due, s.starts, s.defined, s.last_at,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = s.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, s.last_run IS NOT NULL AS has_begun,
            (SELECT coalesce(o.refused, '') FROM own_opus_schedule_occurrences o WHERE o.standing_id = s.standing_id
                AND o.fired_at = s.last_at ORDER BY o.due_at DESC LIMIT 1) AS noted, s.source_scopes, d.due_at
        FROM own_opus_schedules s LEFT JOIN opus_due d ON d.standing_id = s.standing_id
        WHERE s.standing_id = :standing_id";
    SCHEDULES = query "SELECT s.standing_id, s.title, s.due, s.starts, s.defined, s.last_at,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = s.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, s.last_run IS NOT NULL AS has_begun,
            (SELECT coalesce(o.refused, '') FROM own_opus_schedule_occurrences o WHERE o.standing_id = s.standing_id
                AND o.fired_at = s.last_at ORDER BY o.due_at DESC LIMIT 1) AS noted, s.source_scopes, d.due_at
        FROM own_opus_schedules s LEFT JOIN opus_due d ON d.standing_id = s.standing_id
        WHERE s.standing_id > :after ORDER BY s.standing_id LIMIT :most";
    SCHEDULE_CALLED = query "SELECT s.standing_id FROM own_opus_schedules s WHERE s.call_key = :call_key";
    // Every one there is: no person has more of them than they may
    // (`triggers::has_room`).
    STANDINGS = query "SELECT s.standing_id, s.title, s.due, s.starts, s.defined, s.last_at,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = s.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, s.last_run IS NOT NULL AS has_begun,
            (SELECT coalesce(o.refused, '') FROM own_opus_schedule_occurrences o WHERE o.standing_id = s.standing_id
                AND o.fired_at = s.last_at ORDER BY o.due_at DESC LIMIT 1) AS noted,
            s.run_count, s.error_count, s.revision, s.source_scopes, d.due_at
        FROM own_opus_schedules s LEFT JOIN opus_due d ON d.standing_id = s.standing_id
        ORDER BY s.standing_id";
    ADD_SCHEDULE = insert opus_schedules (standing_id, title, due, starts, entry, call_key, last_at, last_run,
        run_count, error_count, revision, source_scopes);
    SCHEDULE_MOVED = update opus_schedules set "revision = max(revision + 1, :now)"
        where "standing_id = :standing_id";
    // Of what a run of its own came to.
    SCHEDULE_FAILED = update opus_schedules
        set "error_count = error_count + 1, revision = max(revision + 1, :now)"
        where "standing_id = (SELECT r.standing_id FROM own_opus_runs r
            WHERE r.run_id = :run_id AND r.origin = 'schedule' AND r.parent_id IS NULL)";
    SET_SCHEDULE = update opus_schedules set "title = :title, due = :due, starts = :starts, entry = :entry,
            source_scopes = :source_scopes"
        where "standing_id = :standing_id";
    SCHEDULE_DEFINED = update opus_schedules set "defined = :defined" where "standing_id = :standing_id";
    SCHEDULE_TURNED = update opus_schedules set "source_scopes = :source_scopes" where "standing_id = :standing_id";
    SCHEDULE_CAME_DUE = update opus_schedules
        set "last_at = :last_at, last_run = :last_run, run_count = run_count + 1,
            error_count = error_count + :failed, revision = max(revision + 1, :now)"
        where "standing_id = :standing_id";
    ADD_OCCURRENCE = insert opus_schedule_occurrences (standing_id, due_at, fired_at, run_id, refused);
    // All but the last so many of them, and the last of each schedule, which says
    // how that went.
    PAST_OCCURRENCES = delete opus_schedule_occurrences
        where "(fired_at, standing_id, due_at) <= (SELECT o.fired_at, o.standing_id, o.due_at
            FROM own_opus_schedule_occurrences o
            ORDER BY o.fired_at DESC, o.standing_id DESC, o.due_at DESC LIMIT 1 OFFSET :most)
            AND (standing_id, fired_at) NOT IN (SELECT s.standing_id, s.last_at
                FROM own_opus_schedules s WHERE s.last_at IS NOT NULL)";
    DROP_OCCURRENCES = delete opus_schedule_occurrences where "standing_id = :standing_id";
    OCCURRENCES = query "SELECT o.standing_id, o.due_at, o.fired_at, o.run_id, o.refused, r.ended_at,
            coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal
        FROM own_opus_schedule_occurrences o
        LEFT JOIN own_opus_runs r ON r.run_id = o.run_id
        LEFT JOIN opus_live l ON l.run_id = o.run_id
        ORDER BY o.fired_at DESC, o.standing_id DESC, o.due_at DESC LIMIT :most";
    DROP_SCHEDULE = delete opus_schedules where "standing_id = :standing_id";

    WEBHOOK = query "SELECT w.standing_id, w.slug, w.title, w.sent, w.starts, s.standing_id AS taken
        FROM own_opus_webhooks w LEFT JOIN opus_slugs s ON s.standing_id = w.standing_id
        WHERE w.standing_id = :standing_id";
    WEBHOOKS = query "SELECT w.standing_id, w.slug, w.title, w.sent, w.starts, s.standing_id AS taken
        FROM own_opus_webhooks w LEFT JOIN opus_slugs s ON s.standing_id = w.standing_id
        WHERE w.standing_id > :after ORDER BY w.standing_id LIMIT :most";
    WEBHOOK_CALLED = query "SELECT w.standing_id FROM own_opus_webhooks w WHERE w.call_key = :call_key";
    ADD_WEBHOOK = insert opus_webhooks (standing_id, slug, title, sent, starts, entry, call_key);
    DROP_WEBHOOK = delete opus_webhooks where "standing_id = :standing_id";

    FEED = query "SELECT f.standing_id, f.binding, f.version, f.defined, f.last_at, f.result_at, f.last_run IS NOT NULL AS has_begun, f.result_run = f.last_run AS is_kept,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = f.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, f.source_scopes, d.due_at
        FROM own_opus_feeds f LEFT JOIN opus_due d ON d.standing_id = f.standing_id
        WHERE f.standing_id = :standing_id";
    FEEDS = query "SELECT f.standing_id, f.binding, f.version, f.defined, f.last_at, f.result_at, f.last_run IS NOT NULL AS has_begun, f.result_run = f.last_run AS is_kept,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = f.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, f.source_scopes, d.due_at
        FROM own_opus_feeds f LEFT JOIN opus_due d ON d.standing_id = f.standing_id
        WHERE f.name > :after ORDER BY f.name LIMIT :most";
    FEED_NAMED = query "SELECT f.standing_id, f.binding, f.version, f.defined, f.last_at, f.result_at, f.last_run IS NOT NULL AS has_begun, f.result_run = f.last_run AS is_kept,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = f.last_run AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run, f.source_scopes, d.due_at
        FROM own_opus_feeds f LEFT JOIN opus_due d ON d.standing_id = f.standing_id
        WHERE f.name = :name";
    // The last result of each, or of the one named, in the order they came.
    RESULTS = query "SELECT f.standing_id, f.binding, f.result, f.revision, f.result_at
        FROM own_opus_feeds f WHERE f.revision > :after AND (:name IS NULL OR f.name = :name)
        ORDER BY f.revision LIMIT :most";
    ADD_FEED = insert opus_feeds (standing_id, name, binding, entry, version, result, revision, result_at, last_at, last_run,
        source_scopes);
    SET_FEED = update opus_feeds set "binding = :binding, entry = :entry, version = :version, source_scopes = :source_scopes, result = NULL, revision = NULL, result_at = NULL, result_run = NULL, last_at = NULL, last_run = NULL"
        where "standing_id = :standing_id";
    FEED_DEFINED = update opus_feeds set "defined = :defined" where "standing_id = :standing_id";
    FEED_TURNED = update opus_feeds set "source_scopes = :source_scopes" where "standing_id = :standing_id";
    KEEP_RESULT = update opus_feeds set "result = :result, revision = :revision, result_at = :result_at, result_run = :result_run"
        where "standing_id = :standing_id";
    FEED_STARTED = update opus_feeds set "last_at = :last_at, last_run = :last_run"
        where "standing_id = :standing_id";
    DROP_FEED = delete opus_feeds where "standing_id = :standing_id";
    LAST_RESULT = query "SELECT coalesce(max(r.revision), 0) AS n FROM own_opus_feed_results r";
    ADD_RESULT = insert opus_feed_results (revision);
    FORGET_RESULTS = delete opus_feed_results where "revision < :revision";

    // What starts an entry, whichever version of it.
    STARTS_ENTRY = query "SELECT s.standing_id FROM own_opus_schedules s WHERE s.entry = :entry
        UNION ALL SELECT w.standing_id FROM own_opus_webhooks w WHERE w.entry = :entry
        UNION ALL SELECT f.standing_id FROM own_opus_feeds f WHERE f.entry = :entry
        ORDER BY 1";

    // How much of a person's starts by itself, whatever starts it.
    TRIGGERS = query "SELECT (SELECT count(*) FROM own_opus_schedules) + (SELECT count(*) FROM own_opus_webhooks)
        + (SELECT count(*) FROM own_opus_feeds) AS n";

    // The fires a time falls among, few of which end after it, and the last
    // that ended before it.
    FIRES_ABOUT = query "SELECT f.first_at, f.last_at, f.due FROM own_opus_fires f
        WHERE f.standing_id = :standing_id AND f.last_at >= :at AND +f.first_at <= :at";
    FIRES_BEFORE = query "SELECT f.first_at, f.last_at, f.due FROM own_opus_fires f
        WHERE f.standing_id = :standing_id AND f.last_at < :at ORDER BY f.last_at DESC, f.first_at DESC LIMIT 1";
    ADD_FIRES = insert opus_fires (standing_id, first_at, last_at, due);
    FIRES_GO_ON = update opus_fires set "last_at = :last_at"
        where "standing_id = :standing_id AND first_at = :first_at";

    DELIVERED = query "SELECT count(*) AS n FROM own_opus_deliveries d
        WHERE d.standing_id = :standing_id AND d.delivery_id = :delivery_id";
    LAST_DELIVERY = query "SELECT d.received_at AS last_at,
            (SELECT r.run_id FROM own_opus_runs r WHERE r.run_id = d.run_id AND NOT EXISTS (SELECT 1 FROM opus_trees t
                WHERE t.root_id = r.root_id AND t.state = 'going')) AS last_run FROM own_opus_deliveries d
        WHERE d.standing_id = :standing_id ORDER BY d.received_at DESC, d.delivery_id DESC LIMIT 1";
    ADD_DELIVERY = insert opus_deliveries (standing_id, delivery_id, digest, received_at, run_id);

    ARMED = query "SELECT a.standing_rev FROM own_opus_armed a WHERE a.standing_id = :standing_id";
    ADD_ARMED = insert opus_armed (standing_id, standing_rev);
    SET_ARMED = update opus_armed set "standing_rev = :standing_rev" where "standing_id = :standing_id";
    DROP_ARMED = delete opus_armed where "standing_id = :standing_id";

    ADD_NOTE = insert opus_notes (source_id, standing_id, standing_rev, owed, thread_id, note, source_scopes);
    NOTE = query "SELECT n.standing_id, n.standing_rev, n.thread_id, n.note, n.source_scopes FROM own_opus_notes n
        WHERE n.source_id = :source_id";
    DROP_NOTE = delete opus_notes where "source_id = :source_id";
    // Some of those of one standing, or of all, whose record is before a place.
    DROP_NOTES_BEFORE = delete opus_notes
        where "source_id IN (SELECT n.source_id FROM own_opus_notes n
            WHERE n.owed < :before AND (:standing_id IS NULL OR n.standing_id = :standing_id) LIMIT :most)";

    // At most so many of what is left of one that was ended.
    DROP_DELIVERIES = delete opus_deliveries
        where "standing_id = :standing_id AND delivery_id IN
            (SELECT d.delivery_id FROM own_opus_deliveries d WHERE d.standing_id = :standing_id LIMIT :most)";
    DROP_FIRES = delete opus_fires
        where "standing_id = :standing_id AND first_at IN
            (SELECT f.first_at FROM own_opus_fires f WHERE f.standing_id = :standing_id LIMIT :most)";

    // --- Usage ---

    // A counter says all there was since its boot, and only ever more.
    RAISE_USE = update opus_usage set "amount = max(amount, :amount)"
        where "athanor_id = :athanor_id AND day = :day AND role = :role AND boot = :boot AND kind = :kind AND subject = :subject";
    ADD_USE = insert opus_usage (athanor_id, day, role, boot, kind, subject, amount);
    USES_OF_A_DAY = query "SELECT count(*) AS n FROM opus_usage u WHERE u.day = :day AND u.role = :role";
    SWEEP_USE = delete opus_usage
        where "rowid IN (SELECT u.rowid FROM opus_usage u WHERE u.day < :day LIMIT :most)";

    // Of one athanor, which the caller entered: a program's name is read from
    // that athanor's own row of it, by what the backends service knows it by.
    USE_OF_ONE = query "SELECT u.day, u.kind, p.name AS program, sum(u.amount) AS amount
        FROM opus_usage u LEFT JOIN own_opus_programs p ON p.server_id = u.subject
        WHERE u.athanor_id = :athanor_id AND u.day BETWEEN :first AND :last
        GROUP BY u.day, u.kind, p.name
        ORDER BY u.day DESC, sum(u.amount) DESC, u.kind, p.name LIMIT :most";
    // Of everyone but one, each day in all, and how many of them there are in
    // it: a total of one is that one's own use.
    USE_OF_OTHERS = query "SELECT u.day, sum(u.amount) AS amount, count(DISTINCT u.athanor_id) AS people
        FROM opus_usage u WHERE u.athanor_id <> :athanor_id AND u.day BETWEEN :first AND :last
        GROUP BY u.day ORDER BY u.day DESC";
    // The same by person and kind, for an administrator alone.
    USE_OF_EACH = query "SELECT a.person_id, u.day, u.kind, sum(u.amount) AS amount
        FROM opus_usage u JOIN opus_usage_athanors a ON a.athanor_id = u.athanor_id
        WHERE u.athanor_id <> :athanor_id AND u.day BETWEEN :first AND :last
        GROUP BY u.day, a.person_id, u.kind
        ORDER BY u.day DESC, sum(u.amount) DESC, a.person_id, u.kind LIMIT :most";

    HAS_ATHANOR = query "SELECT count(*) AS n FROM opus_usage_athanors a WHERE a.athanor_id = :athanor_id";
    ADD_ATHANOR = insert opus_usage_athanors (athanor_id, person_id);

    READ_TO = query "SELECT r.boot, r.seen FROM opus_usage_reports r WHERE r.role = :role";
    ADD_REPORT = insert opus_usage_reports (role, boot, seen);
    SET_REPORT = update opus_usage_reports set "boot = :boot, seen = :seen" where "role = :role";

    // --- Files ---

    FILE_TREE = query "SELECT t.revision, t.run_id, t.generation FROM own_opus_file_trees t";
    ADD_FILE_TREE = insert opus_file_trees (revision, run_id, generation);
    REVISED = update opus_file_trees set "revision = :revision" where "revision < :revision";

    FILE = query "SELECT f.digest, f.holder, f.size, f.revision, f.written_at, f.source_scopes, f.name_scopes, f.folder_scopes
        FROM own_opus_files f WHERE f.path = :path";
    FILES_IN = query "SELECT f.path, f.size, f.revision, f.written_at FROM own_opus_files f
        WHERE f.folder = :folder AND f.path > :after ORDER BY f.path LIMIT :most";
    // The next folder that has a file of its own, up to where a folder ends.
    NEXT_FOLDER = query "SELECT f.folder FROM own_opus_files f
        WHERE f.folder > :after AND f.folder < :end ORDER BY f.folder, f.path LIMIT 1";
    // Of one in `:folder`, which ends at `:end`, however deep: all in it say the
    // same of that folder and of those it is in.
    FOLDER_NAMED = query "SELECT f.folder_scopes FROM own_opus_files f
        WHERE f.folder >= :folder AND f.folder < :end ORDER BY f.folder, f.path LIMIT 1";
    // What the files between two paths were written and named from.
    SOURCES_AMONG = query "SELECT DISTINCT f.source_scopes, f.name_scopes, f.folder_scopes FROM own_opus_files f
        WHERE f.path >= :from AND f.path < :end";
    FILES_UNDER = query "SELECT f.path, f.holder, f.source_scopes, f.name_scopes, f.folder_scopes FROM own_opus_files f
        WHERE f.path > :after AND f.path < :end ORDER BY f.path LIMIT :most";
    // Of those, the ones that came to where they are by a revision.
    FILES_UPTO = query "SELECT f.path, f.holder, f.source_scopes, f.name_scopes, f.folder_scopes FROM own_opus_files f
        WHERE f.path > :after AND f.path < :end AND f.placed <= :upto ORDER BY f.path LIMIT :most";
    // All of a folder, by what its files were written and named from: how many
    // they are and what they come to, with the revision of each.
    FOLDER_WHOLE = query "SELECT count(*) AS n, sum(f.size) AS size, group_concat(f.revision) AS revisions, f.source_scopes, f.name_scopes, f.folder_scopes
        FROM own_opus_files f WHERE f.path > :after AND f.path < :end GROUP BY f.source_scopes, f.name_scopes, f.folder_scopes";
    // A file that was accepted has its room before it is in its place.
    FILES_HELD = query "SELECT count(*) + (SELECT count(*) FROM own_opus_file_receipts r WHERE r.state = 'received') AS n
        FROM own_opus_files f";
    ADD_FILE = insert opus_files (path, folder, digest, holder, size, revision, placed, written_at, source_scopes, name_scopes, folder_scopes);
    SET_FILE = update opus_files
        set "digest = :digest, size = :size, revision = :revision, placed = :revision, written_at = :written_at, source_scopes = :source_scopes"
        where "path = :path";
    SET_READ_FOR = update opus_files set "source_scopes = :source_scopes" where "path = :path";
    MOVE_FILE = update opus_files
        set "path = :to, folder = :folder, placed = :placed, name_scopes = :name_scopes, folder_scopes = :folder_scopes" where "path = :path";
    // Everything in the folder `:from`, which ends at `:end`. Of the folders on
    // the way to it and of itself each says `:was`, and `:now` from here on, as
    // its path begins with `:from` and then with `:to`.
    MOVE_FOLDER = update opus_files
        set "path = :to || substr(path, length(:from) + 1), folder = :to || substr(folder, length(:from) + 1), placed = :placed,
            folder_scopes = :now || substr(folder_scopes, length(:was) + 1)"
        where "path > :from AND path < :end";
    DROP_FILE = delete opus_files where "path = :path";

    // An offer is its two people's: whoever else sits in the thread finds
    // none of it here, and changes none. Where its files were written from is
    // its sender's to know.
    OFFER = query "SELECT o.offer_id, o.sender, o.recipient, o.name, o.size, o.digest, o.state, o.thread_rev, o.offered_at, o.expires_at,
        CASE WHEN o.sender = :seat THEN o.source_scopes ELSE '[]' END AS source_scopes
        FROM own_opus_file_offers o
        WHERE o.offer_id = :offer_id AND :seat IN (o.sender, o.recipient) ORDER BY o.n";
    OFFERS = query "SELECT o.offer_id, o.sender, o.recipient, o.name, o.size, o.digest, o.state, o.thread_rev, o.offered_at, o.expires_at,
        CASE WHEN o.sender = :seat THEN o.source_scopes ELSE '[]' END AS source_scopes
        FROM own_opus_file_offers o
        WHERE o.offer_id IN (SELECT i.offer_id FROM own_opus_file_offers i
            WHERE i.n = 1 AND i.offer_id < :offer_id AND :seat IN (i.sender, i.recipient)
            ORDER BY i.offer_id DESC LIMIT :most)
        ORDER BY o.offer_id DESC, o.n";
    OFFERED_UNDER = query "SELECT o.offer_id, o.expires_at FROM own_opus_file_offers o
        WHERE o.n = 1 AND o.sender = :seat AND o.call_key = :call_key";
    ADD_OFFER = insert opus_file_offers (offer_id, n, sender, recipient, name, size, digest, source_scopes,
        snapshot, holder, state, thread_rev, offered_at, expires_at, call_key);
    // The first end stands, and lets the copies go.
    END_OFFER = end opus_file_offers by offer_id of (sender, recipient)
        from state "offered" to "ended" since thread_rev until expires_at
        letting go of snapshot held by holder;

    RECEIPTS = query "SELECT r.n, r.name, r.folder, r.size, r.digest, r.state, r.place, r.source_scopes
        FROM own_opus_file_receipts r WHERE r.offer_id = :offer_id ORDER BY r.n";
    ADD_RECEIPT = insert opus_file_receipts (offer_id, n, name, folder, size, digest, custody, holder,
        state, place, completer, completer_until, source_scopes);
    // One claim holds at a time, and each until its time has run out: from
    // then on it changes nothing, whether or not another has begun.
    CLAIM_RECEIPT = update opus_file_receipts set "completer = :completer, completer_until = :completer_until"
        where "offer_id = :offer_id AND n = :n AND state <> 'completed' AND (completer IS NULL OR completer_until <= :now)";
    PUBLISHED = update opus_file_receipts set "state = 'published', place = :place"
        where "offer_id = :offer_id AND n = :n AND completer = :completer AND completer_until > :now AND state = 'received'";
    COMPLETED = update opus_file_receipts set "state = 'completed', custody = NULL, holder = NULL, completer = NULL, completer_until = NULL"
        where "offer_id = :offer_id AND n = :n AND completer = :completer AND completer_until > :now AND state = 'published'";
    UNCLAIM = update opus_file_receipts set "completer = NULL, completer_until = NULL"
        where "offer_id = :offer_id AND n = :n AND completer = :completer AND completer_until > :now";

    // Whether an athanor's transfers are what this execution goes on for, and
    // there is anything left of them to do.
    TRANSFERS = query "SELECT count(*) AS n FROM own_opus_file_trees t
        JOIN opus_file_sweeps s ON s.run_id = t.run_id AND s.generation = t.generation
        WHERE t.run_id = :run_id AND t.generation = :generation";
    DUE_SWEEPS = query "SELECT s.offer_id, s.scope_id, s.person_id, s.run_id, s.generation
        FROM opus_file_sweeps s WHERE s.due_at <= :due_at ORDER BY s.due_at LIMIT :most";
    // The open offers of one thread that are to or by one person and older than
    // a revision of it.
    OFFERS_BEFORE = query "SELECT s.offer_id FROM opus_file_sweeps s
        WHERE s.scope_id = :scope_id AND s.kind = 'offer' AND :person_id IN (s.person_id, s.recipient)
        AND s.thread_rev < :thread_rev LIMIT :most";
    ADD_SWEEP = insert opus_file_sweeps (kind, offer_id, scope_id, person_id, recipient, thread_rev, run_id, generation, due_at);
    PUT_OFF = update opus_file_sweeps set "due_at = :due_at" where "kind = :kind AND offer_id = :offer_id";
    DROP_SWEEP = delete opus_file_sweeps where "kind = :kind AND offer_id = :offer_id";

    // --- Tool servers ---

    TOOL_SERVER = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, s.answered_by, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s WHERE s.name = :name";
    TOOL_SERVERS = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, s.answered_by, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s ORDER BY s.name";
    // The one an ask is of, while it is as it was when it was to be asked.
    TOOL_SERVER_ASKED = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, s.answered_by, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s WHERE s.ask_id = :ask_id AND s.revision = :revision";
    LAST_REVISION = query "SELECT d.revision FROM own_opus_definitions d";
    ADD_DEFINITIONS = insert opus_definitions (revision);
    REVISED_DEFINITIONS = update opus_definitions set "revision = :revision" where "revision < :revision";
    // The change a call made, while no other was made after it.
    TOOL_SERVER_CALLED = query "SELECT s.name, s.revision FROM own_opus_tool_servers s
        WHERE s.call_key = :call_key";
    ADD_TOOL_SERVER = insert opus_tool_servers (name, ask_id, reached, patterns, revision, state,
        reason, tools_digest, answered_by, call_key);
    SET_TOOL_SERVER = update opus_tool_servers set "reached = :reached, patterns = :patterns, revision = :revision, state = 'unasked', reason = NULL, tools_digest = NULL, answered_by = NULL, call_key = :call_key"
        where "name = :name AND revision = :seen";
    SET_TOOL_SERVER_STATE = update opus_tool_servers set "state = :state, reason = :reason, tools_digest = :tools_digest, answered_by = :answered_by"
        where "name = :name";
    DROP_TOOL_SERVER = delete opus_tool_servers where "name = :name";

    TOOL = query "SELECT t.tool, t.description, t.input_schema, t.digest FROM own_opus_tools t
        WHERE t.server = :server AND t.tool = :tool";
    TOOLS_AFTER = query "SELECT t.tool, t.description, t.input_schema, t.digest FROM own_opus_tools t
        WHERE t.server = :server AND t.tool > :after ORDER BY t.tool LIMIT :most";
    TOOL_DIGESTS = query "SELECT t.tool, t.digest FROM own_opus_tools t WHERE t.server = :server";
    ADD_TOOL = insert opus_tools (server, tool, description, input_schema, digest);
    DROP_TOOL = delete opus_tools where "server = :server AND tool = :tool";
    DROP_TOOLS = delete opus_tools where "server = :server";

    TOOL_ASK = query "SELECT a.ask_id, a.person_id, a.revision, a.used_at, a.asked_at, a.due_at, a.failed,
        a.looks, a.heard FROM opus_tool_asks a WHERE a.ask_id = :ask_id";
    DUE_TOOL_ASKS = query "SELECT a.ask_id, a.person_id, a.revision, a.used_at, a.asked_at, a.due_at, a.failed,
        a.looks, a.heard FROM opus_tool_asks a WHERE a.due_at <= :now ORDER BY a.due_at LIMIT :most";
    NEXT_TOOL_ASK = query "SELECT min(a.due_at) AS due_at FROM opus_tool_asks a";
    ADD_TOOL_ASK = insert opus_tool_asks (ask_id, athanor_id, person_id, revision, used_at, asked_at,
        due_at, failed, looks, heard);
    SET_TOOL_ASK = update opus_tool_asks set "revision = :revision, used_at = :used_at, asked_at = :asked_at, due_at = :due_at, failed = :failed, looks = :looks, heard = :heard"
        where "ask_id = :ask_id";
    DROP_TOOL_ASK = delete opus_tool_asks where "ask_id = :ask_id";

    // --- Programs ---

    PROGRAM = query "SELECT p.name, p.server_id, p.way, p.definition, p.revision, p.epoch, p.folder_id,
        p.shown, p.faults, p.faulted_at, p.fault_no FROM own_opus_programs p WHERE p.name = :name";
    PROGRAM_OF = query "SELECT p.name, p.server_id, p.way, p.definition, p.revision, p.epoch, p.folder_id,
        p.shown, p.faults, p.faulted_at, p.fault_no FROM own_opus_programs p WHERE p.server_id = :server_id";
    PROGRAMS = query "SELECT p.name, p.server_id, p.way, p.definition, p.revision, p.epoch, p.folder_id,
        p.shown, p.faults, p.faulted_at, p.fault_no FROM own_opus_programs p ORDER BY p.name";
    PROGRAM_BY_KEY = query "SELECT p.name, p.server_id, p.way, p.definition, p.revision, p.epoch, p.folder_id,
        p.shown, p.faults, p.faulted_at, p.fault_no FROM own_opus_programs p WHERE p.call_key = :call_key";
    ADD_PROGRAM = insert opus_programs (name, server_id, way, definition, revision, epoch, folder_id, shown, faults,
        faulted_at, fault_no, call_key);
    // From the revision its person changed it from, and from no other. What
    // it did as it was before is held against it no more.
    SET_PROGRAM = update opus_programs set "definition = :definition, revision = :revision, account_no = account_no + 1, epoch = epoch + 1, folder_id = :folder_id, faults = 0, faulted_at = 0, call_key = :call_key"
        where "name = :name AND revision = :seen";
    SET_FOLDER = update opus_programs set "folder_id = :folder_id" where "name = :name";
    // Which that is nobody can say while somebody is at its terminal.
    ACCOUNT = query "SELECT p.server_id || '/' || p.account_no AS account FROM own_opus_programs p
        WHERE p.name = :name AND NOT EXISTS (
            SELECT 1 FROM own_opus_sessions s
            WHERE s.server_id = p.server_id AND s.way = 'terminal' AND s.state <> 'ended'
        )";
    ANOTHER_ACCOUNT = update opus_programs set "account_no = account_no + 1" where "server_id = :server_id";
    DROP_PROGRAM = delete opus_programs where "name = :name";
    // Its next session is of another version than the last ones were.
    NEXT_VERSION = update opus_programs set "epoch = epoch + 1"
        where "server_id = :server_id AND epoch = :epoch";
    SHOWN_VERSION = update opus_programs set "shown = :shown" where "server_id = :server_id";
    FAULTS_OF = update opus_programs set "faults = :faults, faulted_at = :faulted_at, fault_no = :fault_no" where "server_id = :server_id";
    OPEN_OF_VERSION = query "SELECT s.session_id FROM own_opus_sessions s
        WHERE s.server_id = :server_id AND s.epoch = :epoch AND s.state <> 'ended' ORDER BY s.session_id";

    // A session as its athanor's rows have it, or as the home's own list
    // does where they do not say yet how it ended.
    SESSION = query "SELECT s.session_id, s.server_id, s.way, s.generation, s.epoch, s.opened_at, s.fault_no, s.once,
        CASE WHEN a.ended IS NULL THEN s.state ELSE 'ended' END AS state, coalesce(s.reason, a.ended) AS reason
        FROM own_opus_sessions s LEFT JOIN opus_attached a ON a.session_id = s.session_id
        WHERE s.session_id = :session_id";
    SESSION_BY_KEY = query "SELECT s.session_id, s.server_id, s.way, s.generation, s.epoch, s.opened_at, s.fault_no, s.once,
        CASE WHEN a.ended IS NULL THEN s.state ELSE 'ended' END AS state, coalesce(s.reason, a.ended) AS reason
        FROM own_opus_sessions s LEFT JOIN opus_attached a ON a.session_id = s.session_id
        WHERE s.call_key = :call_key";
    // Those of one program: the ones that go on, the last one opened first,
    // and then the others, the last one that ended first.
    SESSIONS_OF = query "SELECT s.session_id, s.server_id, s.way, s.generation, s.epoch, s.opened_at, s.fault_no, s.once,
        CASE WHEN a.ended IS NULL THEN s.state ELSE 'ended' END AS state, coalesce(s.reason, a.ended) AS reason
        FROM own_opus_sessions s LEFT JOIN opus_attached a ON a.session_id = s.session_id
        WHERE s.server_id = :server_id
        ORDER BY s.ended_no IS NOT NULL, s.ended_no DESC, s.session_id DESC";
    ADD_SESSION = insert opus_sessions (session_id, server_id, way, generation, epoch, folder_id, state,
        reason, call_key, opened_at, fault_no, ended_no, once);
    RUNS_SESSION = update opus_sessions set "state = 'open'" where "session_id = :session_id AND state = 'opening'";
    TAKE_SESSION = update opus_sessions set "generation = :generation" where "session_id = :session_id";
    // The first end stands.
    END_SESSION = update opus_sessions set "state = 'ended', reason = :reason,
        ended_no = 1 + (SELECT coalesce(max(o.ended_no), 0) FROM own_opus_sessions o)"
        where "session_id = :session_id AND state <> 'ended'";
    DROP_SESSION = delete opus_sessions where "session_id = :session_id AND state = 'ended'";
    // The process that goes on with what runs under a key, until it was heard
    // out.
    UNHEARD = query "SELECT u.session_id FROM own_opus_unheard u
        WHERE u.server_id = :server_id AND u.process_key = :process_key";
    ADD_UNHEARD = insert opus_unheard (server_id, process_key, session_id);
    DROP_UNHEARD = delete opus_unheard where "server_id = :server_id AND process_key = :process_key";
    HEARD_OUT = delete opus_unheard
        where "server_id = :server_id AND process_key = :process_key AND session_id = :session_id";
    DROP_UNHEARD_OF = delete opus_unheard where "server_id = :server_id";
    // Whether a session of this athanor is open and held at this generation.
    HOLDS_SESSION = query "SELECT count(*) AS n
        FROM own_opus_sessions s JOIN opus_attached a ON a.session_id = s.session_id
        WHERE s.session_id = :session_id AND s.generation = :generation AND s.state <> 'ended' AND a.ended IS NULL";

    ATTACHED = query "SELECT a.session_id, a.athanor_id, a.person_id, a.server_id, a.generation, a.epoch,
        a.opening, a.folder_id, a.process_key, a.mode, a.lifetime
        FROM opus_attached a WHERE a.session_id = :session_id AND a.ended IS NULL";
    // Each that is open, by the opening that asked for it, or by whose it is
    // and what started it.
    ATTACHED_BEFORE = query "SELECT a.session_id FROM opus_attached a
        WHERE a.ended IS NULL AND a.opening <> :opening ORDER BY a.session_id LIMIT 64";
    ATTACHED_NOW = query "SELECT a.session_id FROM opus_attached a WHERE a.ended IS NULL ORDER BY a.session_id";
    ATTACHED_UNDER = query "SELECT a.session_id FROM opus_attached a
        WHERE a.ended IS NULL AND a.athanor_id = :athanor_id AND a.record < :before
            AND (:standing_id IS NULL OR a.standing_id = :standing_id)
        ORDER BY a.session_id";
    ADD_ATTACHED = insert opus_attached (session_id, athanor_id, person_id, standing_id, server_id, generation, epoch,
        opening, folder_id, process_key, mode, lifetime, ended, written, close_owed, record);
    ASK_ATTACHED = update opus_attached set "lifetime = :lifetime" where "session_id = :session_id AND ended IS NULL";
    TAKE_ATTACHED = update opus_attached set "generation = :generation" where "session_id = :session_id AND ended IS NULL";
    // The first end stands. One that was asked for is to be closed, whatever came of asking.
    END_ATTACHED = update opus_attached set "ended = :ended, written = :written, close_owed = (lifetime IS NOT NULL)"
        where "session_id = :session_id AND ended IS NULL";
    // The processes the service is still to be told to end.
    CLOSES_OWED = query "SELECT a.session_id, a.athanor_id, a.person_id, a.server_id, a.generation, a.epoch,
        a.opening, a.folder_id, a.process_key, a.mode, a.lifetime
        FROM opus_attached a WHERE a.close_owed = 1 ORDER BY a.session_id";
    CLOSED = update opus_attached set "close_owed = 0" where "session_id = :session_id";
    DETACHED = delete opus_attached where "ended IS NOT NULL AND written = 1 AND close_owed = 0";
    // The ends of an athanor's sessions that its own rows do not say yet.
    UNWRITTEN_ENDS = query "SELECT s.session_id, a.ended FROM own_opus_sessions s
        JOIN opus_attached a ON a.session_id = s.session_id
        WHERE a.ended IS NOT NULL AND a.written = 0 ORDER BY s.session_id";
    // The end of one session, where only the home's list says it.
    FIRST_SESSION_END = query "SELECT a.session_id, a.ended FROM opus_attached a
        WHERE a.session_id = :session_id AND a.ended IS NOT NULL AND a.written = 0";
    WRITTEN_END = update opus_attached set "written = 1" where "session_id = :session_id";

    ADD_FOLDER = insert opus_folders (folder_id, athanor_id);
    DROP_FOLDER = delete opus_folders where "folder_id = :folder_id";
    FOLDER_OF = query "SELECT f.athanor_id FROM opus_folders f WHERE f.folder_id = :folder_id";
    FOLDERS = query "SELECT f.folder_id FROM opus_folders f ORDER BY f.folder_id";

    // --- Where the disk of each athanor is ---

    DISK = query "SELECT d.node_id FROM opus_disks d WHERE d.athanor_id = :athanor_id";
    KEEPS_A_FOLDER = query "SELECT count(*) AS n FROM opus_folders f WHERE f.athanor_id = :athanor_id";
    ADD_DISK = insert opus_disks (athanor_id, node_id, disk_incarnation, checkpoint_seq);
    // One that is on a node stays there.
    MOVE_DISK = update opus_disks set "node_id = :node_id, disk_incarnation = NULL, checkpoint_seq = NULL"
        where "athanor_id = :athanor_id AND node_id IS NULL";
    // Another disk, or the same and no earlier than it was.
    SAY_DISK = update opus_disks set "disk_incarnation = :disk_incarnation, checkpoint_seq = :checkpoint_seq"
        where "athanor_id = :athanor_id
            AND (disk_incarnation IS NOT :disk_incarnation OR checkpoint_seq <= :checkpoint_seq)";
    // Neither another disk, nor the same as it was before.
    SAY_DISK_ON = update opus_disks set "checkpoint_seq = :checkpoint_seq"
        where "athanor_id = :athanor_id AND disk_incarnation = :disk_incarnation AND checkpoint_seq <= :checkpoint_seq";
    ADD_DISK_LEFT = insert opus_disks_left (node_id);
    MORE_DISKS_LEFT = update opus_disks_left set "rev = rev + 1" where "node_id = :node_id";
    DISKS_LEFT = query "SELECT l.node_id, l.rev FROM opus_disks_left l ORDER BY l.node_id";
    DROP_DISK_LEFT = delete opus_disks_left where "node_id = :node_id AND rev = :rev";
    ATHANORS_AT_WORK = query "SELECT DISTINCT a.athanor_id FROM opus_attached a
        WHERE a.ended IS NULL OR a.close_owed = 1";
    ATHANORS_THAT_RUN = query "SELECT DISTINCT l.athanor_id FROM opus_live l
        WHERE l.ended IS NULL OR l.kill_owed = 1";

    // --- What the home's own lists have of a scope that is erased ---

    DROP_LIVE_OF = delete opus_live where "athanor_id = :scope";
    DROP_TREES_OF = delete opus_trees
        where "rowid IN (SELECT t.rowid FROM opus_trees t WHERE t.athanor_id = :scope LIMIT :most)";
    DROP_DUE_OF = delete opus_due where "athanor_id = :scope";
    DROP_SLUGS_OF = delete opus_slugs where "athanor_id = :scope";
    DROP_ATTACHED_OF = delete opus_attached where "athanor_id = :scope";
    DROP_FOLDERS_OF = delete opus_folders where "athanor_id = :scope";
    DROP_DISK_OF = delete opus_disks where "athanor_id = :scope";
    DROP_USE_OF = delete opus_usage
        where "rowid IN (SELECT u.rowid FROM opus_usage u WHERE u.athanor_id = :scope LIMIT :most)";
    DROP_COUNTED_OF = delete opus_usage_athanors where "athanor_id = :scope";
    DROP_TOOL_ASKS_OF = delete opus_tool_asks where "athanor_id = :scope";
    DROP_SWEEPS_OF = delete opus_file_sweeps where "scope_id = :scope";
}

#[cfg(test)]
mod tests {
    use arca::testkit::{clock, opening_in, read_by_hand};
    use arca::{Domain, Shape, Statements, Table, TableScope};

    use super::OpusTables;
    use crate::purge::Purge;
    use crate::runs::Settled;
    use crate::triggers::tests::Folder;
    use crate::usage::Counted;

    /// What there is more of with every run there ever was, with every
    /// delivery that came, with the times that were fired and with each day
    /// something runs, and how much of an index finds what is one run's, one
    /// tree's or one card's of it, one row of one trigger's, or some days'.
    const GROWS: [(&str, usize); 12] = [
        ("opus_kept", 2),
        ("opus_runs", 2),
        ("opus_attempts", 2),
        ("opus_uncertain", 2),
        ("opus_lines", 2),
        ("opus_pins", 2),
        ("opus_run_events", 2),
        ("opus_rates", 2),
        ("opus_holds", 2),
        ("opus_deliveries", 3),
        ("opus_fires", 3),
        ("opus_usage", 2),
    ];

    /// `sql` with each parameter some value, and none that SQLite knows as it
    /// plans: it would leave out what a value it knows makes needless.
    fn given(sql: &str) -> String {
        let mut parts = sql.split(':');
        let mut given = parts.next().unwrap().to_owned();
        for part in parts {
            let rest = part.trim_start_matches(|c: char| c.is_ascii_lowercase() || c == '_');
            // One that names nothing is a colon.
            given.push_str(if rest == part {
                ":"
            } else {
                "(SELECT max(name) FROM sqlite_schema)"
            });
            given.push_str(rest);
        }
        given
    }

    /// A statement as the store runs it for one athanor, and the table it
    /// changes.
    fn for_one(shape: &Shape) -> Option<(String, Option<&'static str>)> {
        let own = given("athanor_id = :athanor_id");
        // What the home keeps itself is changed whoever's it is.
        let whose = |table: &str| {
            let mut of = OpusTables::TABLES.iter();
            let homes = of.any(|it| it.name == table && it.scope == TableScope::Home);
            if homes { "1" } else { own.as_str() }
        };
        let grows = |table: &str| GROWS.iter().any(|(name, _)| *name == table);
        // A condition reads its athanor's rows as a query does.
        let read = |sql: &str| {
            let mut sql = given(sql);
            for Table { name, .. } in OpusTables::TABLES {
                let rows = format!("(SELECT * FROM {name} WHERE {own}) ");
                sql = sql.replace(&format!("own_{name} "), &rows);
            }
            sql
        };
        Some(match shape {
            Shape::Query { sql } => (read(sql), None),
            Shape::Update {
                table,
                set,
                condition,
            } if grows(table) => {
                let (set, condition) = (read(set), read(condition));
                let own = whose(table);
                let sql = format!("UPDATE {table} SET {set} WHERE {own} AND ({condition})");
                (sql, Some(*table))
            }
            Shape::Delete { table, condition } if grows(table) => {
                let condition = read(condition);
                let own = whose(table);
                let sql = format!("DELETE FROM {table} WHERE {own} AND ({condition})");
                (sql, Some(*table))
            }
            _ => return None,
        })
    }

    #[test]
    fn no_statement_can_tell_whether_anyone_else_is_in_the_home() {
        arca::testkit::check::<OpusTables>();
    }

    #[test]
    fn each_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<Settled>();
        arca::testkit::check_consumer::<Purge>();
        arca::testkit::check_consumer::<Counted>();
    }

    /// A run is started, goes on and ends in the same time whatever its
    /// person ran before, and a webhook takes a delivery and is forgotten a
    /// batch at a time whatever came to it. Of what grows with every run,
    /// every delivery, every time fired and every day, a statement looks at no
    /// more than one run's, one tree's or one card's, at those that are open,
    /// at one row of one trigger's or at the days it names. It may look at the
    /// first few of a trigger's where it says how many, but finds each row it
    /// changes by itself.
    #[test]
    fn no_statement_reads_all_there_was() {
        let folder = Folder::new();
        let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
        drop(opening_in(&folder.0, None, &domains, &clock()).unwrap());
        let (mut looked, mut all) = (0, Vec::new());
        for statement in OpusTables::ALL {
            let Some((sql, mut changes)) = for_one(&statement.shape) else {
                continue;
            };
            if !GROWS.iter().any(|(table, _)| sql.contains(table)) {
                continue;
            }
            looked += 1;
            let steps = read_by_hand(&folder.0, &format!("EXPLAIN QUERY PLAN {sql}"));
            for step in steps {
                let (_, step) = step.into_iter().find(|(name, _)| name == "detail").unwrap();
                let of = step.split(' ').nth(1).unwrap_or_default();
                let Some((of, one)) = GROWS.iter().find(|(table, _)| *table == of) else {
                    continue;
                };
                // The rows that change are found before any that say which.
                let first = changes.take_if(|table| table == of).is_some();
                let least = if sql.contains("LIMIT") && !first {
                    2
                } else {
                    *one
                };
                let by = match step.rsplit_once('(') {
                    Some((_, "rowid=?)")) => usize::MAX,
                    Some((_, by)) => by.split(" AND ").count(),
                    None => 0,
                };
                if by < least && !step.contains("INDEX opus_runs_open") {
                    all.push(format!("{}: {step}", statement.name));
                }
            }
        }
        assert!(looked >= 30, "{looked}");
        assert_eq!(all, Vec::<String>::new());
    }
}
