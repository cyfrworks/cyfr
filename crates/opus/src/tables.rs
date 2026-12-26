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
        opus_file_trees: Athanor,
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

    // --- Files ---

    FILE_TREE = query "SELECT t.revision, t.run_id, t.generation FROM own_opus_file_trees t";
    ADD_FILE_TREE = insert opus_file_trees (revision, run_id, generation);
    REVISED = update opus_file_trees set "revision = :revision" where "revision < :revision";

    FILE = query "SELECT f.digest, f.holder, f.size, f.revision, f.written_at
        FROM own_opus_files f WHERE f.path = :path";
    FILES_IN = query "SELECT f.path, f.size, f.revision, f.written_at FROM own_opus_files f
        WHERE f.folder = :folder AND f.path > :after ORDER BY f.path LIMIT :most";
    // The next folder that has a file of its own, up to where a folder ends.
    NEXT_FOLDER = query "SELECT f.folder FROM own_opus_files f
        WHERE f.folder > :after AND f.folder < :end ORDER BY f.folder LIMIT 1";
    FILES_UNDER = query "SELECT f.path, f.holder FROM own_opus_files f
        WHERE f.path > :after AND f.path < :end ORDER BY f.path LIMIT :most";
    FILES_HELD = query "SELECT count(*) AS n FROM own_opus_files f";
    ADD_FILE = insert opus_files (path, folder, digest, holder, size, revision, written_at);
    SET_FILE = update opus_files set "digest = :digest, size = :size, revision = :revision, written_at = :written_at"
        where "path = :path";
    MOVE_FILE = update opus_files set "path = :to, folder = :folder" where "path = :path";
    // Everything in the folder `:from`, which ends at `:end`.
    MOVE_FOLDER = update opus_files
        set "path = :to || substr(path, length(:from) + 1), folder = :to || substr(folder, length(:from) + 1)"
        where "path > :from AND path < :end";
    DROP_FILE = delete opus_files where "path = :path";

    // An offer is its two people's: whoever else sits in the thread finds
    // none of it here, and changes none.
    OFFER = query "SELECT o.offer_id, o.sender, o.recipient, o.name, o.size, o.digest, o.state, o.offered_at, o.expires_at
        FROM own_opus_file_offers o
        WHERE o.offer_id = :offer_id AND :seat IN (o.sender, o.recipient) ORDER BY o.n";
    OFFERS = query "SELECT o.offer_id, o.sender, o.recipient, o.name, o.size, o.digest, o.state, o.offered_at, o.expires_at
        FROM own_opus_file_offers o
        WHERE o.offer_id IN (SELECT i.offer_id FROM own_opus_file_offers i
            WHERE i.n = 1 AND i.offer_id < :offer_id AND :seat IN (i.sender, i.recipient)
            ORDER BY i.offer_id DESC LIMIT :most)
        ORDER BY o.offer_id DESC, o.n";
    OPEN_OFFERS = query "SELECT o.offer_id, o.sender, o.recipient FROM own_opus_file_offers o
        WHERE o.n = 1 AND o.state = 'offered' AND :seat IN (o.sender, o.recipient) ORDER BY o.offer_id";
    OFFERED_UNDER = query "SELECT o.offer_id, o.expires_at FROM own_opus_file_offers o
        WHERE o.n = 1 AND o.sender = :seat AND o.call_key = :call_key";
    ADD_OFFER = insert opus_file_offers (offer_id, n, sender, recipient, name, size, digest, snapshot,
        holder, state, offered_at, expires_at, call_key);
    // The first end stands, and lets the copies go.
    END_OFFER = update opus_file_offers set "state = :state, snapshot = NULL, holder = NULL"
        where "offer_id = :offer_id AND state = 'offered' AND :seat IN (sender, recipient)";

    RECEIPTS = query "SELECT r.n, r.name, r.folder, r.size, r.digest, r.state, r.place, r.completer, r.completer_until
        FROM own_opus_file_receipts r WHERE r.offer_id = :offer_id ORDER BY r.n";
    ADD_RECEIPT = insert opus_file_receipts (offer_id, n, name, folder, size, digest, custody, holder,
        state, place, completer, completer_until);
    CLAIM_RECEIPT = update opus_file_receipts set "place = :place, completer = :completer, completer_until = :completer_until"
        where "offer_id = :offer_id AND n = :n";
    PUBLISHED = update opus_file_receipts set "state = 'published', place = :place"
        where "offer_id = :offer_id AND n = :n AND completer = :completer AND state = 'received'";
    COMPLETED = update opus_file_receipts set "state = 'completed', custody = NULL, holder = NULL, completer = NULL, completer_until = NULL"
        where "offer_id = :offer_id AND n = :n AND completer = :completer AND state = 'published'";
    UNCLAIM = update opus_file_receipts set "completer = NULL, completer_until = NULL"
        where "offer_id = :offer_id AND n = :n AND completer = :completer";

    // Whether an athanor's transfers are what this execution goes on for, and
    // there is anything left of them to do.
    TRANSFERS = query "SELECT count(*) AS n FROM own_opus_file_trees t
        JOIN opus_file_sweeps s ON s.run_id = t.run_id AND s.generation = t.generation
        WHERE t.run_id = :run_id AND t.generation = :generation";
    DUE_SWEEPS = query "SELECT s.kind, s.offer_id, s.scope_id, s.person_id, s.run_id, s.generation
        FROM opus_file_sweeps s WHERE s.due_at <= :due_at ORDER BY s.due_at LIMIT :most";
    ADD_SWEEP = insert opus_file_sweeps (kind, offer_id, scope_id, person_id, run_id, generation, due_at);
    PUT_OFF = update opus_file_sweeps set "due_at = :due_at" where "kind = :kind AND offer_id = :offer_id";
    DROP_SWEEP = delete opus_file_sweeps where "kind = :kind AND offer_id = :offer_id";

    // --- What the home's own lists have of a scope that is erased ---

    DROP_LIVE_OF = delete opus_live where "athanor_id = :scope";
    DROP_DUE_OF = delete opus_due where "athanor_id = :scope";
    DROP_SLUGS_OF = delete opus_slugs where "athanor_id = :scope";
    DROP_ATTACHED_OF = delete opus_attached where "athanor_id = :scope";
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
