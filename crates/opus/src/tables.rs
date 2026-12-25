// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach, and
//! every statement that reads or writes them.

/// Marks a statement as this crate's.
pub(crate) enum OpusTables {}

arca::domain! {
    OpusTables, prefix = "opus_", after = ["sanctum_", "compendium_"];
    migrations = "migrations/";
    tables {
        opus_attempts: Home,
        opus_uncertain: Home,
        opus_runs: Athanor,
        opus_lines: Athanor,
        opus_pins: Athanor,
        opus_run_events: Athanor,
        opus_rates: Athanor,
        opus_cursors: Home,
        opus_parked: Home,
    }
}

arca::statements! { OpusTables;
    // An attempt, by its run's id alone.
    ATTEMPT = query "SELECT a.opening, a.person_id, a.standing_id, a.fence, a.runner,
        a.claim_until, a.lease_until, a.ended, a.closed_digest, a.closed_answer
        FROM opus_attempts a WHERE a.run_id = :run_id";
    ADD_ATTEMPT = insert opus_attempts (run_id, opening, person_id, standing_id, fence, runner,
        claim_until, lease_until, ended, refusal, closed_digest, closed_answer, kill_owed);
    CLAIM = update opus_attempts set "runner = :runner, lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL AND runner IS NULL";
    RENEW = update opus_attempts set "lease_until = :lease_until"
        where "run_id = :run_id AND ended IS NULL";
    // The first end stands.
    END = update opus_attempts set "ended = :ended, refusal = :refusal, kill_owed = :kill_owed"
        where "run_id = :run_id AND ended IS NULL";
    CLOSE = update opus_attempts set "closed_digest = :closed_digest, closed_answer = :closed_answer"
        where "run_id = :run_id";
    // Its runner exited: the one that held it, or any while none had claimed it.
    EXITED = update opus_attempts set "ended = 'failed', refusal = :refusal"
        where "run_id = :run_id AND fence = :fence AND ended IS NULL
            AND (runner IS NULL OR runner = :runner)";
    // Every attempt nobody holds any more: unclaimed past its time to be
    // claimed, or claimed and past its lease.
    LAPSE = update opus_attempts set "ended = 'failed', refusal = :refusal, kill_owed = 1"
        where "ended IS NULL AND ((runner IS NULL AND claim_until <= :claim_until)
            OR (runner IS NOT NULL AND lease_until <= :lease_until))";
    // Every attempt another opening gave out and left open.
    ORPHAN = update opus_attempts set "ended = 'failed', refusal = :refusal, kill_owed = 1"
        where "ended IS NULL AND opening <> :opening";
    OWED = query "SELECT a.run_id FROM opus_attempts a WHERE a.kill_owed = 1 ORDER BY a.run_id";
    TOLD = update opus_attempts set "kill_owed = 0" where "run_id = :run_id";
    POSTS = query "SELECT u.op, u.post_key FROM opus_uncertain u WHERE u.run_id = :run_id ORDER BY u.n";
    ADD_POST = insert opus_uncertain (run_id, n, op, post_key);

    // A run of this athanor, with how its attempt stands.
    RUN = query "SELECT r.entry, r.function, r.output, a.ended, a.refusal, a.runner,
        a.claim_until, a.lease_until
        FROM own_opus_runs r JOIN opus_attempts a ON a.run_id = r.run_id
        WHERE r.run_id = :run_id";
    ADD_RUN = insert opus_runs (run_id, entry, function, call_key, output);
    BY_KEY = query "SELECT r.run_id FROM own_opus_runs r WHERE r.call_key = :call_key";
    // Whether an attempt of a run of this athanor is open and still held at
    // the time given for both of its deadlines.
    HOLDS = query "SELECT count(*) AS n
        FROM own_opus_runs r JOIN opus_attempts a ON a.run_id = r.run_id
        WHERE r.run_id = :run_id AND a.fence = :fence AND a.ended IS NULL
            AND ((a.runner IS NULL AND a.claim_until > :claim_until)
                OR (a.runner IS NOT NULL AND a.lease_until > :lease_until))";
    OUTPUT = update opus_runs set "output = :output" where "run_id = :run_id";
    // The posts of a run of this athanor.
    UNSURE = query "SELECT u.op, u.post_key
        FROM own_opus_runs r JOIN opus_uncertain u ON u.run_id = r.run_id
        WHERE r.run_id = :run_id ORDER BY u.n";

    LINE = query "SELECT l.digest, l.state, l.card_id, l.pin_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.ask_no = :ask_no";
    ADD_LINE = insert opus_lines (run_id, ask_no, digest, state, card_id, pin_id);
    SET_LINE = update opus_lines set "state = :state, card_id = :card_id, pin_id = :pin_id"
        where "run_id = :run_id AND ask_no = :ask_no";
    // The card a run waits at, if a call of it waits at one.
    PARKED = query "SELECT l.card_id FROM own_opus_lines l
        WHERE l.run_id = :run_id AND l.state = 'open' ORDER BY l.ask_no LIMIT 1";
    SETTLE = update opus_lines set "state = :state" where "card_id = :card_id AND state = 'open'";

    PIN = query "SELECT p.ask_no, p.url, p.address, p.expires_at FROM own_opus_pins p
        WHERE p.run_id = :run_id AND p.pin_id = :pin_id";
    ADD_PIN = insert opus_pins (run_id, pin_id, ask_no, url, address, expires_at);

    EVENTS = query "SELECT e.seq, e.event FROM own_opus_run_events e
        WHERE e.run_id = :run_id AND e.seq > :seq ORDER BY e.seq";
    SAID = query "SELECT count(*) AS n FROM own_opus_run_events e WHERE e.run_id = :run_id";
    ADD_EVENT = insert opus_run_events (run_id, seq, event);

    RATE = query "SELECT t.began, t.taken FROM own_opus_rates t
        WHERE t.run_id = :run_id AND t.bucket = :bucket";
    ADD_RATE = insert opus_rates (run_id, bucket, began, taken);
    SET_RATE = update opus_rates set "began = :began, taken = :taken"
        where "run_id = :run_id AND bucket = :bucket";
}

#[cfg(test)]
mod tests {
    use super::OpusTables;
    use crate::runs::Settled;

    #[test]
    fn no_statement_can_tell_whether_anyone_else_is_in_the_home() {
        arca::testkit::check::<OpusTables>();
    }

    #[test]
    fn the_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<Settled>();
    }
}
