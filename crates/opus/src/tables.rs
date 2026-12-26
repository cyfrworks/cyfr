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
        opus_uncertain: Athanor,
        opus_lines: Athanor,
        opus_pins: Athanor,
        opus_run_events: Athanor,
        opus_rates: Athanor,
        opus_holds: Athanor,
        opus_schedules: Athanor,
        opus_fires: Athanor,
        opus_due: Home,
        opus_webhooks: Athanor,
        opus_slugs: Home,
        opus_deliveries: Athanor,
        opus_feeds: Athanor,
        opus_programs: Athanor,
        opus_sessions: Athanor,
        opus_attached: Home,
        opus_tool_servers: Athanor,
        opus_tools: Athanor,
        opus_tool_asks: Home,
        opus_files: Athanor,
        opus_file_offers: Shared,
        opus_file_receipts: Athanor,
        opus_file_sweeps: Home,
        opus_usage: Athanor,
        opus_usage_days: Home,
        opus_usage_machines: Home,
        opus_cursors: Home,
        opus_parked: Home,
    }
    blobs {
        opus_files.digest held_by holder,
        opus_file_offers.snapshot held_by holder,
        opus_file_receipts.custody held_by holder,
    }
}

arca::statements! { OpusTables;
    // --- Runs ---

    // An open attempt, or one that ended of late, by its run's id alone.
    LIVE = query "SELECT l.athanor_id, l.person_id, l.standing_id, l.generation, l.opening, l.runner,
        l.claim_until, l.lease_until, l.ended, l.closed_digest, l.closed_answer
        FROM opus_live l WHERE l.run_id = :run_id";
    ADD_LIVE = insert opus_live (run_id, athanor_id, person_id, standing_id, generation, opening,
        runner, claim_until, lease_until, settling, ended, refusal, written, closed_digest,
        closed_answer, kill_owed, kept_until);
    CLAIM = update opus_live set "runner = :runner, lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL AND runner IS NULL";
    RENEW = update opus_live set "lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL";
    // While its end is written down it is this opening's to hold, whoever
    // held it before.
    SETTLING = update opus_live set "settling = 1" where "run_id = :run_id AND ended IS NULL";
    // The first end stands.
    END_LIVE = update opus_live set "ended = :ended, refusal = :refusal, written = :written, kill_owed = :kill_owed, kept_until = :kept_until, settling = 0"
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
    OWED = query "SELECT l.run_id FROM opus_live l WHERE l.kill_owed = 1 ORDER BY l.run_id";
    TOLD = update opus_live set "kill_owed = 0" where "run_id = :run_id";
    OVER = delete opus_live where "ended IS NOT NULL AND written = 1 AND kill_owed = 0 AND kept_until <= :kept_until";
    // The ends of an athanor's runs that its own rows do not say yet.
    UNWRITTEN = query "SELECT l.run_id, l.ended, l.refusal FROM own_opus_runs r
        JOIN opus_live l ON l.run_id = r.run_id
        WHERE l.ended IS NOT NULL AND l.written = 0 ORDER BY l.run_id";
    WRITTEN = update opus_live set "written = 1" where "run_id = :run_id";

    // A run of this athanor, with how its attempt stands while it is open.
    RUN = query "SELECT r.run_id, r.entry, r.function, r.origin, r.standing_id, r.parent_id, r.root_id, r.depth,
        r.read_scopes, r.started_at, r.ended_at, r.output, l.runner, l.claim_until, l.lease_until,
        coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal
        FROM own_opus_runs r LEFT JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id = :run_id";
    RUNS = query "SELECT r.run_id, r.entry, r.function, r.origin, r.standing_id, r.parent_id, r.root_id, r.depth,
        r.read_scopes, r.started_at, r.ended_at, NULL AS output, l.runner, l.claim_until, l.lease_until,
        coalesce(r.ended, l.ended) AS ended, coalesce(r.refusal, l.refusal) AS refusal
        FROM own_opus_runs r LEFT JOIN opus_live l ON l.run_id = r.run_id
        WHERE r.run_id < :before AND (:entry IS NULL OR r.entry = :entry OR r.entry LIKE :entry || ':%')
            AND (:open = 0 OR coalesce(r.ended, l.ended) IS NULL)
        ORDER BY r.run_id DESC LIMIT :most";
    ADD_RUN = insert opus_runs (run_id, entry, manifest, function, origin, standing_id, parent_id,
        root_id, depth, call_key, read_scopes, started_at, ended, refusal, output, ended_at);
    // The first end stands.
    END_RUN = update opus_runs set "ended = :ended, refusal = :refusal, output = :output, ended_at = :ended_at"
        where "run_id = :run_id AND ended IS NULL";
    TREE = query "SELECT r.run_id, r.parent_id, r.ended FROM own_opus_runs r
        WHERE r.root_id = :root_id ORDER BY r.run_id";
    OPEN_UNDER = query "SELECT r.run_id FROM own_opus_runs r
        WHERE r.standing_id = :standing_id AND r.ended IS NULL ORDER BY r.run_id";
    OPEN_RUNS = query "SELECT r.run_id FROM own_opus_runs r WHERE r.ended IS NULL ORDER BY r.run_id";
    READS = update opus_runs set "read_scopes = :read_scopes" where "run_id = :run_id";
    BY_KEY = query "SELECT r.run_id FROM own_opus_runs r WHERE r.call_key = :call_key";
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
    ADD_LINE = insert opus_lines (run_id, ask_no, digest, state, card_id, pin_id);
    SET_LINE = update opus_lines set "state = :state, card_id = :card_id, pin_id = :pin_id"
        where "run_id = :run_id AND ask_no = :ask_no";
    // The card a run waits at, if a call of it waits at one.
    PARKED = query "SELECT l.card_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.state = 'open' ORDER BY l.ask_no LIMIT 1";
    WAITING_AT = query "SELECT DISTINCT l.run_id FROM own_opus_lines l
        WHERE l.card_id = :card_id AND l.state = 'open' ORDER BY l.run_id";
    SETTLE = update opus_lines set "state = :state" where "card_id = :card_id AND state = 'open'";

    PIN = query "SELECT p.ask_no, p.url, p.address, p.expires_at FROM own_opus_pins p
        WHERE p.run_id = :run_id AND p.pin_id = :pin_id";
    ADD_PIN = insert opus_pins (run_id, pin_id, ask_no, url, address, expires_at);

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

    // --- Tool servers ---

    TOOL_SERVER = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s WHERE s.name = :name";
    TOOL_SERVERS = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s ORDER BY s.name";
    // The one an ask is of, while it is as it was when it was to be asked.
    TOOL_SERVER_ASKED = query "SELECT s.name, s.ask_id, s.reached, s.patterns, s.revision, s.state, s.reason,
        s.tools_digest, (SELECT count(*) FROM own_opus_tools t WHERE t.server = s.name) AS tools
        FROM own_opus_tool_servers s WHERE s.ask_id = :ask_id AND s.revision = :revision";
    // The change a call made, while no other was made after it.
    TOOL_SERVER_CALLED = query "SELECT s.name, s.revision FROM own_opus_tool_servers s
        WHERE s.call_key = :call_key";
    ADD_TOOL_SERVER = insert opus_tool_servers (name, ask_id, reached, patterns, revision, state,
        reason, tools_digest, call_key);
    SET_TOOL_SERVER = update opus_tool_servers set "reached = :reached, patterns = :patterns, revision = revision + 1, state = 'unasked', reason = NULL, tools_digest = NULL, call_key = :call_key"
        where "name = :name AND revision = :seen";
    SET_TOOL_SERVER_STATE = update opus_tool_servers set "state = :state, reason = :reason, tools_digest = :tools_digest"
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

    TOOL_ASK = query "SELECT a.ask_id, a.person_id, a.revision, a.used_at, a.asked_at, a.due_at, a.failed
        FROM opus_tool_asks a WHERE a.ask_id = :ask_id";
    DUE_TOOL_ASKS = query "SELECT a.ask_id, a.person_id, a.revision, a.used_at, a.asked_at, a.due_at, a.failed
        FROM opus_tool_asks a WHERE a.due_at <= :now ORDER BY a.due_at LIMIT :most";
    NEXT_TOOL_ASK = query "SELECT min(a.due_at) AS due_at FROM opus_tool_asks a";
    ADD_TOOL_ASK = insert opus_tool_asks (ask_id, athanor_id, person_id, revision, used_at, asked_at,
        due_at, failed);
    SET_TOOL_ASK = update opus_tool_asks set "revision = :revision, used_at = :used_at, asked_at = :asked_at, due_at = :due_at, failed = :failed"
        where "ask_id = :ask_id";
    DROP_TOOL_ASK = delete opus_tool_asks where "ask_id = :ask_id";

    // --- What the home's own lists have of a scope that is erased ---

    DROP_LIVE_OF = delete opus_live where "athanor_id = :scope";
    DROP_DUE_OF = delete opus_due where "athanor_id = :scope";
    DROP_SLUGS_OF = delete opus_slugs where "athanor_id = :scope";
    DROP_ATTACHED_OF = delete opus_attached where "athanor_id = :scope";
    DROP_TOOL_ASKS_OF = delete opus_tool_asks where "athanor_id = :scope";
    DROP_USAGE_DAYS_OF = delete opus_usage_days where "athanor_id = :scope";
    DROP_SWEEPS_OF = delete opus_file_sweeps where "scope_id = :scope";
}

#[cfg(test)]
mod tests {
    use super::OpusTables;
    use crate::purge::Purge;
    use crate::runs::Settled;

    #[test]
    fn no_statement_can_tell_whether_anyone_else_is_in_the_home() {
        arca::testkit::check::<OpusTables>();
    }

    #[test]
    fn each_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<Settled>();
        arca::testkit::check_consumer::<Purge>();
    }
}
