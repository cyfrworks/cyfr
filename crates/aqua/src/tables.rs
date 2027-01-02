// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

use std::str::FromStr;

use aqua_core::{Asks, Mark, Settlement, TurnState};
use arca::{Head, Record, Row, StoreError, Value, WallTime};
use prima::canvas::Pointing;
use prima::digest::Digest;
use prima::{
    CardId, Generation, MessageId, PersonId, Revision, RunId, ScopeSet, Seq, SharedThreadId,
    StandingId, ThreadId, ThreadRef, TileId, TurnId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::ops::thread::Unanswered;

/// Marks a statement as this crate's.
pub(crate) enum AquaTables {}

/// Where each of this crate's consumers keeps its place, and what it gave up
/// on.
pub(crate) const CURSORS: &str = "aqua_outbox_cursors";
pub(crate) const GIVEN_UP: &str = "aqua_parked";

arca::domain! {
    AquaTables, prefix = "aqua_", after = ["sanctum_", "compendium_", "opus_"];
    migrations = "migrations/";
    tables {
        aqua_threads: Athanor,
        aqua_messages: Either,
        aqua_turns: Athanor,
        aqua_steps: Athanor,
        aqua_settled: Athanor,
        aqua_live: Home,
        aqua_crew: Athanor,
        aqua_crew_revisions: Athanor,
        aqua_notes: Athanor,
        aqua_tiles: Either,
        aqua_attachments: Either,
        aqua_seen: Athanor,
        aqua_outbox_cursors: Home,
        aqua_parked: Home,
    }
    blobs {
        aqua_attachments.digest held_by holder,
    }
    sources {
        aqua_messages (body, pointing) from source_scopes,
        aqua_turns (state, brain_session) from read_scopes,
        aqua_notes (body) from source_scopes,
        aqua_tiles (kind, title, text, asks, choices, params, words) from source_scopes,
    }
    sourceless {
        aqua_threads: "A person names their threads.",
        aqua_steps: "A step is its turn's, whose row says all it was decided and answered from.",
        aqua_settled: "Which card was answered, and how.",
        aqua_crew: "A person names their crew, and a release its own.",
        aqua_crew_revisions: "A person writes their crew, and a release its own.",
        aqua_attachments: "What a person sent with a message.",
        aqua_seen: "How far its person has seen a thread, as a number.",
    }
}

arca::statements! { AquaTables;
    THREAD = query "SELECT t.* FROM own_aqua_threads t WHERE t.thread_id = :thread";
    DAILY = query "SELECT t.* FROM own_aqua_threads t WHERE t.day = :day";
    THREAD_MADE = query "SELECT t.* FROM own_aqua_threads t WHERE t.idem = :idem";
    THREADS = query "SELECT t.* FROM own_aqua_threads t
        WHERE t.archived = :archived AND t.thread_id < :before
        ORDER BY t.thread_id DESC LIMIT :limit";
    ADD_THREAD = insert aqua_threads (thread_id, kind, day, title, archived, member, idem, at);
    SET_THREAD = update aqua_threads set "title = :title, archived = :archived"
        where "thread_id = :thread";
    STOP_THREAD = update aqua_threads set "stopped_at = :at" where "thread_id = :thread";
    // Those in which something is to be done and no turn goes on.
    WAITING_THREADS = query "SELECT t.thread_id FROM own_aqua_threads t
        WHERE NOT EXISTS (
            SELECT 1 FROM own_aqua_turns l WHERE l.thread_id = t.thread_id AND l.live = 1
        ) AND (EXISTS (
            SELECT 1 FROM own_aqua_turns s
            WHERE s.thread_id = t.thread_id AND s.live = 0 AND s.is_settled = 1
        ) OR EXISTS (
            SELECT 1 FROM own_aqua_messages m
            WHERE m.thread_id = t.thread_id AND m.author != 'aqua'
                AND (m.waits = 1 OR m.seq > coalesce(t.stopped_at, 0) AND m.seq > coalesce((
                    SELECT max(a.asked) FROM own_aqua_turns a WHERE a.thread_id = t.thread_id
                ), 0))
        )) ORDER BY t.thread_id";

    ADD_MESSAGE = insert aqua_messages (
        thread_id, seq, message_id, person_id, standing_id, standing_rev, author, member, called,
        as_aqua, unbegun, body, turn_id, source_scopes, surface, beside, pointing, zone, idem, at, record
    );
    MESSAGE = query "SELECT m.* FROM own_aqua_messages m WHERE m.message_id = :message";
    SENT = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.person_id = :person AND m.idem = :idem";
    LAST_MESSAGES = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread ORDER BY m.seq DESC LIMIT :limit";
    MESSAGES_AFTER = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :after ORDER BY m.seq LIMIT :limit";
    // What was said by `:standing`, and what the turns it began said.
    MESSAGES_OF = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :after AND m.standing_id = :standing
        ORDER BY m.seq LIMIT :limit";
    // What was said to its person's Aqua after `:answered`, and no turn began
    // for, the oldest first.
    UNANSWERED = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :after AND m.author != 'aqua'
            AND (m.seq > :answered OR m.waits = 1)
        ORDER BY m.seq LIMIT :limit";
    // The last of that in each place it was said in: in CYFR, and in each chat.
    LAST_ASKED = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq IN (
            SELECT max(w.seq) FROM own_aqua_messages w
            WHERE w.thread_id = :thread AND w.author != 'aqua'
                AND (w.seq > :answered OR w.waits = 1)
            GROUP BY w.standing_id
        ) ORDER BY m.seq";
    // Whether what was said at `:seq` is still to be answered, though what was
    // said after it is.
    HOLD_MESSAGE = update aqua_messages set "waits = :waits"
        where "thread_id = :thread AND seq = :seq";
    // The first that its person said since, to be answered.
    SAID_SINCE = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :answered AND m.author = 'person'
        ORDER BY m.seq LIMIT 1";
    FIRST_WAITING = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.waits = 1 ORDER BY m.seq LIMIT 1";
    // A stop holds all of that back too.
    DROP_WAITS = update aqua_messages set "waits = 0" where "thread_id = :thread AND waits = 1";
    // All else that was said there, the newest first.
    ANSWERED = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread
            AND (m.author = 'aqua' OR m.seq <= :answered AND m.waits = 0)
        ORDER BY m.seq DESC LIMIT :limit";

    ADD_ATTACHMENT = insert aqua_attachments (
        message_id, place, name, media_type, size, digest, holder
    );
    ATTACHMENTS = query "SELECT a.* FROM own_aqua_attachments a
        WHERE a.message_id = :message ORDER BY a.place";
    ATTACHMENT = query "SELECT a.* FROM own_aqua_attachments a
        CROSS JOIN own_aqua_messages m ON m.message_id = a.message_id
        WHERE a.message_id = :message AND a.place = :place AND m.thread_id = :thread";
    ATTACHED_AFTER = query "SELECT a.* FROM own_aqua_attachments a
        CROSS JOIN own_aqua_messages m ON m.message_id = a.message_id
        WHERE m.thread_id = :thread AND m.seq > :after AND m.seq <= :through
        ORDER BY a.message_id, a.place";

    ADD_TURN = insert aqua_turns (
        turn_id, thread_id, person_id, seq, asked, fence, live, shown, state, member,
        standing_id, standing_rev, beside, read_scopes, ended, brain_program, brain_session,
        brain_began, brain_posts, brain_heard, brain_unheard, crew_revisions,
        is_settled, began_with, brain_missed, stopped_by, at, record, began_after, thinks_with,
        called, as_aqua
    );
    SAVE_TURN = update aqua_turns
        set "seq = :seq, asked = :asked, began_with = :began_with, fence = :fence,
            live = :live, shown = :shown, state = :state, read_scopes = :read_scopes,
            ended = :ended, brain_session = :brain_session, brain_began = :brain_began,
            brain_posts = :brain_posts, brain_heard = :brain_heard,
            brain_unheard = :brain_unheard, brain_missed = :brain_missed, is_settled = :is_settled,
            stopped_by = :stopped_by, at = :at, record = :record, began_after = :began_after"
        where "turn_id = :turn";
    TURN = query "SELECT t.* FROM own_aqua_turns t WHERE t.turn_id = :turn";
    TURNED_BY = query "SELECT t.member, t.called, t.as_aqua FROM own_aqua_turns t
        WHERE t.turn_id = :turn";
    // What was asked by `:standing` before its revision was kept beside it.
    LOST_MESSAGES = update aqua_messages set "standing_rev = :gone"
        where "standing_id = :standing AND standing_rev IS NULL";
    LOST_TURNS = update aqua_turns set "standing_rev = :gone"
        where "standing_id = :standing AND standing_rev IS NULL";
    LAST_TURN = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread ORDER BY t.asked DESC LIMIT 1";
    // The one that changed last: whoever goes on in a thread does so alone.
    LATEST_TURN = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread ORDER BY t.seq DESC LIMIT 1";
    LIVE_TURN = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.live = 1";
    // By their names alone, so that one that does not read is by itself.
    GOING_TURNS = query "SELECT t.turn_id FROM own_aqua_turns t
        WHERE t.live = 1 ORDER BY t.turn_id";
    LIVE_TURNS = query "SELECT t.* FROM own_aqua_turns t WHERE t.live = 1 ORDER BY t.turn_id";
    SETTLED_TURNS = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.live = 0 AND t.is_settled = 1
        ORDER BY t.asked";
    ENDED_AT_CARDS = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.live = 0 AND t.ended = 'waiting'
        ORDER BY t.asked";
    // Those that ended at a card which nobody has settled, the last first.
    TURNS_AT_CARDS = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.live = 0 AND t.ended = 'waiting'
            AND t.is_settled = 0
        ORDER BY t.asked DESC LIMIT :limit";
    OPEN_FENCE = query "SELECT t.fence, t.read_scopes, t.thread_id, t.beside, t.standing_id,
            t.record, t.member, t.called, t.as_aqua
        FROM own_aqua_turns t WHERE t.turn_id = :turn AND t.live = 1";
    // The session that a turn is to go on with which has its name alone: the
    // one that the last turn of the thread to be in one of that name was in.
    SESSION_NAMED = query "SELECT t.brain_began FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.brain_program IS :program
            AND t.brain_session = :session AND t.brain_began IS NOT NULL
        ORDER BY t.asked DESC LIMIT 1";
    // What the program of that session was told, as the turn left it that went on
    // in it last.
    TOLD_IN_SESSION = query "SELECT t.brain_heard, t.brain_missed FROM own_aqua_turns t
        WHERE t.brain_began = :began ORDER BY t.seq DESC LIMIT 1";
    READ_IN_SESSION = query "SELECT DISTINCT t.read_scopes FROM own_aqua_turns t
        WHERE t.brain_began = :began";
    READ_BY_PROGRAMS = query "SELECT DISTINCT t.read_scopes FROM own_aqua_turns t
        WHERE t.brain_began IS NOT NULL";
    SESSION_OVER = update aqua_turns set "brain_session = NULL" where "brain_began = :began";
    NAME_TAKEN = update aqua_turns set "brain_session = NULL"
        where "brain_program = :program AND brain_session = :session";
    // When one of the crew last posted something, as itself or as its person's
    // Aqua, in a turn that was answered and that `:with` thought for
    // (`crew::thinks_with`). One that only ended, as its
    // person said no to what it waited for, has answered nothing.
    LAST_ANSWERED = query "SELECT s.at FROM own_aqua_turns t
        CROSS JOIN own_aqua_steps s ON s.turn_id = t.turn_id AND s.decision = 'post_message'
        WHERE t.thinks_with = :with AND t.member = :member AND t.ended = 'answered'
        ORDER BY t.turn_id DESC, s.seq DESC LIMIT 1";
    LAST_CHANGE = query "SELECT t.seq, t.turn_id, t.shown, t.live, t.member, t.called, t.as_aqua
        FROM own_aqua_turns t
        WHERE t.thread_id = :thread ORDER BY t.seq DESC LIMIT 1";
    CHANGES_AFTER = query "SELECT t.seq, t.turn_id, t.shown, t.live, t.member, t.called, t.as_aqua
        FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.seq > :after ORDER BY t.seq LIMIT :limit";
    // Those of the turns `:standing` began, and that it stopped another's.
    CHANGES_OF = query "SELECT t.seq, t.turn_id, t.shown, t.live, t.member, t.called, t.as_aqua
        FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.seq > :after
            AND (t.standing_id = :standing OR (t.stopped_by = :standing AND t.shown = 'stopped'))
        ORDER BY t.seq LIMIT :limit";

    ADD_LIVE = insert aqua_live (
        turn_id, athanor_id, person_id, thread_id, beside, fence
    );
    LIVE_BESIDE = query "SELECT l.* FROM aqua_live l
        WHERE l.person_id = :person AND l.beside = :beside ORDER BY l.turn_id";
    SET_LIVE = update aqua_live set "fence = :fence" where "turn_id = :turn_id";
    DROP_LIVE = delete aqua_live where "turn_id = :turn_id";
    LIVE_AFTER = query "SELECT l.* FROM aqua_live l
        WHERE l.turn_id > :after ORDER BY l.turn_id LIMIT :limit";
    DROP_LIVE_OF = delete aqua_live where "athanor_id = :scope";

    ADD_STEP = insert aqua_steps (
        turn_id, seq, decision, call_id, idem, run_id, card_id, outcome, at
    );
    STEPS = query "SELECT s.* FROM own_aqua_steps s WHERE s.turn_id = :turn ORDER BY s.seq";
    LAST_STEP = query "SELECT s.* FROM own_aqua_steps s
        WHERE s.turn_id = :turn ORDER BY s.seq DESC LIMIT 1";
    PENDING_STEPS = query "SELECT s.* FROM own_aqua_steps s
        WHERE s.turn_id = :turn AND s.outcome = 'pending' ORDER BY s.seq";
    SETTLE_STEP = update aqua_steps set "outcome = :outcome"
        where "turn_id = :turn AND seq = :seq AND outcome = 'pending'";
    NOTE_RUN = update aqua_steps set "run_id = :run_id"
        where "turn_id = :turn AND seq = :seq AND outcome = 'pending'";
    HAND_OUT = update aqua_steps set "handed_out = 1"
        where "turn_id = :turn AND seq = :seq AND outcome = 'pending'";
    NOTE_PICTURE = update aqua_steps set "picture = :picture"
        where "turn_id = :turn AND seq = :seq";
    NOTE_CARD = update aqua_steps set "card_id = :card_id"
        where "turn_id = :turn AND seq = :seq";
    // The last that waits there: a call that is made again may wait at the
    // card it had.
    STEP_OF_CARD = query "SELECT s.* FROM own_aqua_steps s WHERE s.card_id = :card
        ORDER BY s.seq DESC LIMIT 1";
    // The cards that a call of a turn waited at, each time it was made.
    CARDS_OF_CALL = query "SELECT DISTINCT s.card_id FROM own_aqua_steps s
        WHERE s.turn_id = :turn AND s.call_id = :call AND s.card_id IS NOT NULL";
    // Of a turn that goes on: one that ended waits for nothing. They are
    // few, and each finds its own steps, however many there ever were.
    STEP_OF_RUN = query "SELECT s.* FROM own_aqua_turns t
        CROSS JOIN own_aqua_steps s ON s.turn_id = t.turn_id
        WHERE t.live = 1 AND s.run_id = :run AND s.outcome = 'pending'";
    BEING_CALLED = query "SELECT s.* FROM own_aqua_steps s
        CROSS JOIN own_aqua_turns t ON t.turn_id = s.turn_id
        WHERE t.live = 1 AND s.outcome = 'pending' AND s.decision = 'call_tool'
            AND s.card_id IS NULL AND s.run_id IS NULL
        LIMIT 1";

    ADD_SETTLED = insert aqua_settled (card_id, settled_as, record, at);
    SETTLED = query "SELECT s.* FROM own_aqua_settled s WHERE s.card_id = :card";
    DROP_SETTLED = delete aqua_settled where "card_id = :card";
    DROP_ALL_SETTLED = delete aqua_settled where "at >= 0";

    CREW = query "SELECT c.name, c.kind, c.revision, c.retired, c.shipped, c.offered,
            r.title, r.text, r.tools, r.brain, r.content
        FROM own_aqua_crew c CROSS JOIN own_aqua_crew_revisions r
            ON r.name = c.name AND r.revision = c.revision
        WHERE c.kind = :kind AND c.name > :after ORDER BY c.name LIMIT :limit";
    CREW_ONE = query "SELECT c.name, c.kind, c.revision, c.retired, c.shipped, c.offered,
            r.title, r.text, r.tools, r.brain, r.content
        FROM own_aqua_crew c CROSS JOIN own_aqua_crew_revisions r
            ON r.name = c.name AND r.revision = c.revision
        WHERE c.name = :name";
    CREW_HEAD = query "SELECT c.kind, c.retired FROM own_aqua_crew c WHERE c.name = :name";
    // Who of the crew their person's Aqua is: one of them at most.
    ROLE_OF = query "SELECT c.name FROM own_aqua_crew c WHERE c.is_aqua = 1";
    DROP_ROLE = update aqua_crew set "is_aqua = 0" where "is_aqua = 1";
    GIVE_ROLE = update aqua_crew set "is_aqua = 1" where "name = :name";
    ADD_CREW = insert aqua_crew (name, kind, revision, retired, shipped, offered, at);
    SET_CREW = update aqua_crew
        set "revision = :revision, retired = :retired, shipped = :shipped,
            offered = :offered, at = :at"
        where "name = :name";
    ADD_REVISION = insert aqua_crew_revisions (
        name, revision, title, text, tools, brain, content, at
    );
    // One whose person chose its face, and the face of one, for whoever is
    // shown the crew. Who answers a turn is read without it.
    FACE_AT = query "SELECT r.avatar FROM own_aqua_crew_revisions r
        WHERE r.name = :name AND r.revision = :revision";
    ADD_FACED_REVISION = insert aqua_crew_revisions (
        name, revision, title, text, tools, brain, avatar, content, at
    );
    CREW_AT = query "SELECT c.name, c.kind, r.revision, c.retired, c.shipped, c.offered,
            r.title, r.text, r.tools, r.brain, r.content
        FROM own_aqua_crew c CROSS JOIN own_aqua_crew_revisions r ON r.name = c.name
        WHERE c.name = :name AND r.revision = :revision";
    // What a release brought last of it, whatever its person made of it.
    CREW_SHIPPED = query "SELECT c.name, c.kind, r.revision, c.retired, c.shipped, c.offered,
            r.title, r.text, r.tools, r.brain, r.content
        FROM own_aqua_crew c CROSS JOIN own_aqua_crew_revisions r ON r.name = c.name
        WHERE c.name = :name AND r.content = c.shipped ORDER BY r.revision DESC LIMIT 1";
    LAST_REVISION = query "SELECT r.revision FROM own_aqua_crew_revisions r
        WHERE r.name = :name ORDER BY r.revision DESC LIMIT 1";

    SEEN = query "SELECT s.* FROM own_aqua_seen s WHERE s.thread_id = :thread";
    ADD_SEEN = insert aqua_seen (thread_id, seq);
    SET_SEEN = update aqua_seen set "seq = :seq" where "thread_id = :thread";
    // Of a person's own: those in which something that is not their own words
    // stands after what they have seen, with the place of the last of it. What
    // a turn did stands once it ended.
    UNSEEN = query "SELECT t.thread_id, max(
            coalesce((
                SELECT max(m.seq) FROM own_aqua_messages m
                WHERE m.thread_id = t.thread_id AND m.seq > coalesce(s.seq, 0)
                    AND m.author != 'person' AND NOT EXISTS (
                        SELECT 1 FROM own_aqua_turns l WHERE l.turn_id = m.turn_id AND l.live = 1
                    )
            ), 0),
            coalesce((
                SELECT max(c.seq) FROM own_aqua_tiles c
                WHERE c.thread_id = t.thread_id AND c.seq > coalesce(s.seq, 0) AND NOT EXISTS (
                    SELECT 1 FROM own_aqua_turns l WHERE l.turn_id = c.turn_id AND l.live = 1
                )
            ), 0),
            coalesce((
                SELECT max(u.seq) FROM own_aqua_turns u
                WHERE u.thread_id = t.thread_id AND u.seq > coalesce(s.seq, 0)
                    AND u.shown = 'failed'
            ), 0)
        ) AS latest FROM own_aqua_threads t
        LEFT JOIN own_aqua_seen s ON s.thread_id = t.thread_id
        WHERE latest > 0";
    // Of a shared one: the last thing after `:seen` that is none of
    // `:person`'s, nor of their Aqua's.
    NEWER_MESSAGE = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :seen AND m.person_id != :person
        ORDER BY m.seq DESC LIMIT 1";
    NEWER_TILE = query "SELECT c.* FROM own_aqua_tiles c
        WHERE c.thread_id = :thread AND c.seq > :seen AND c.person_id != :person
        ORDER BY c.seq DESC LIMIT 1";

    ADD_NOTE = insert aqua_notes (
        number, gone, body, person_id, author, turn_id, source_scopes, idem, at
    );
    NOTES = query "SELECT n.* FROM own_aqua_notes n
        WHERE n.gone = 0 AND n.number < :before ORDER BY n.number DESC LIMIT :limit";
    LAST_NOTE = query "SELECT n.* FROM own_aqua_notes n ORDER BY n.number DESC LIMIT 1";
    NOTE_MADE = query "SELECT n.* FROM own_aqua_notes n WHERE n.idem = :idem";
    DROP_NOTE = update aqua_notes set "gone = 1, body = '', source_scopes = '[]'"
        where "number = :number AND gone = 0";

    ADD_TILE = insert aqua_tiles (
        tile_id, thread_id, number, seq, person_id, turn_id, standing_id, kind, title, text,
        mark, asks, choices, inside, follows, params, picked, words, answered_at, dismissed_at,
        closed_at, revision, source_scopes, made_at, changed_at
    );
    SAVE_TILE = update aqua_tiles
        set "kind = :kind, title = :title, text = :text, mark = :mark, asks = :asks,
            choices = :choices, inside = :inside, follows = :follows, params = :params,
            picked = :picked, words = :words, answered_at = :answered_at,
            dismissed_at = :dismissed_at, closed_at = :closed_at, revision = :revision,
            source_scopes = :source_scopes, standing_id = :standing_id,
            changed_at = :changed_at"
        where "tile_id = :tile";
    TILE = query "SELECT c.* FROM own_aqua_tiles c WHERE c.tile_id = :tile";
    LAST_TILE = query "SELECT c.* FROM own_aqua_tiles c
        WHERE c.thread_id = :thread ORDER BY c.seq DESC LIMIT 1";
    TILES_AFTER = query "SELECT c.* FROM own_aqua_tiles c
        WHERE c.thread_id = :thread AND c.seq > :after ORDER BY c.seq LIMIT :limit";
    // Those nothing but `:standing` has put or changed.
    TILES_BY = query "SELECT c.* FROM own_aqua_tiles c
        WHERE c.thread_id = :thread AND c.seq > :after AND c.standing_id = :standing
        ORDER BY c.seq LIMIT :limit";
    TILES_OF = query "SELECT c.tile_id, c.thread_id, c.number, NULL AS day, c.kind, c.mark,
            c.asks, c.answered_at, c.dismissed_at, c.closed_at, c.inside, c.changed_at,
            c.revision
        FROM own_aqua_tiles c
        WHERE c.thread_id = :thread ORDER BY c.made_at, c.seq";
    DAILY_TILES = query "SELECT c.tile_id, c.thread_id, c.number, t.day, c.kind, c.mark,
            c.asks, c.answered_at, c.dismissed_at, c.closed_at, c.inside, c.changed_at,
            c.revision
        FROM own_aqua_threads t
        CROSS JOIN own_aqua_tiles c ON c.thread_id = t.thread_id
        WHERE t.kind = 'daily' AND t.day <= :day ORDER BY c.made_at, t.day, c.seq";
    WORKSPACE_TILES = query "SELECT c.tile_id, c.thread_id, c.number, NULL AS day, c.kind,
            c.mark, c.asks, c.answered_at, c.dismissed_at, c.closed_at, c.inside, c.changed_at, c.revision
        FROM own_aqua_threads t
        CROSS JOIN own_aqua_tiles c ON c.thread_id = t.thread_id
        WHERE t.kind = 'workspace' AND t.archived = 0 ORDER BY c.made_at, c.seq";
    WORKSPACES = query "SELECT t.* FROM own_aqua_threads t
        WHERE t.kind = 'workspace' AND t.archived = 0 ORDER BY t.thread_id";
}

/// Rises with everything `thread.events` tells of.
pub(crate) const EVENTS: Head = Head::new("aqua.thread.events");
/// Rises with every tile that is put or changed, and with every thread
/// that is made, renamed or put away: with all a canvas draws of either.
pub(crate) const TILE_CHANGED: Head = Head::new("aqua.tile.changed");

/// Rises within an athanor with every thread there that is made, renamed or
/// put away, with every change of the crew, and with what is seen or stands
/// unseen there; and within a shared thread with all that is said and put
/// there: with all `thread.list` and `thread.unread` tell.
pub(crate) const LISTED: Head = Head::new("aqua.thread.listed");

/// A number as a column holds it. None of these comes near a column's end.
pub(crate) fn integer(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

pub(crate) fn maybe(text: Option<&str>) -> Value<'_> {
    text.map_or(Value::Null, Value::Text)
}

pub(crate) fn json<T: Serialize + ?Sized>(value: &T) -> Result<String, StoreError> {
    serde_json::to_string(value).map_err(|_| StoreError::Internal)
}

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

fn number(row: &Row<'_>, column: &'static str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(column)?).map_err(|_| corrupt(column))
}

fn parsed<T: FromStr>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    row.text(column)?.parse().map_err(|_| corrupt(column))
}

fn read_json<T: DeserializeOwned>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    serde_json::from_str(row.text(column)?).map_err(|_| corrupt(column))
}

/// A column that may hold nothing.
pub(crate) fn unless_null<T>(
    row: &Row<'_>,
    column: &'static str,
    read: impl FnOnce() -> Result<T, StoreError>,
) -> Result<Option<T>, StoreError> {
    match row.get(column)? {
        Value::Null => Ok(None),
        Value::Integer(_) | Value::Text(_) | Value::Blob(_) => read().map(Some),
    }
}

fn text(row: &Row<'_>, column: &'static str) -> Result<Option<String>, StoreError> {
    unless_null(row, column, || row.text(column).map(str::to_owned))
}

fn flag(row: &Row<'_>, column: &'static str) -> Result<bool, StoreError> {
    Ok(row.integer(column)? == 1)
}

/// What kind of thread of a person's own one is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ThreadKind {
    Daily,
    Workspace,
    Crew,
}

impl ThreadKind {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Daily => "daily",
            Self::Workspace => "workspace",
            Self::Crew => "crew",
        }
    }
}

pub(crate) struct ThreadRow {
    pub(crate) id: ThreadId,
    pub(crate) kind: ThreadKind,
    pub(crate) title: String,
    pub(crate) day: Option<u64>,
    pub(crate) member: Option<String>,
    pub(crate) archived: bool,
    /// The place up to which its person stopped what goes on there.
    pub(crate) stopped_at: Option<Seq>,
    pub(crate) at: WallTime,
}

impl Record for ThreadRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let kind = match row.text("kind")? {
            "daily" => ThreadKind::Daily,
            "workspace" => ThreadKind::Workspace,
            "crew" => ThreadKind::Crew,
            _ => return Err(corrupt("kind")),
        };
        Ok(Self {
            id: parsed(row, "thread_id")?,
            kind,
            title: row.text("title")?.to_owned(),
            day: unless_null(row, "day", || number(row, "day"))?,
            member: text(row, "member")?,
            archived: flag(row, "archived")?,
            stopped_at: unless_null(row, "stopped_at", || number(row, "stopped_at"))?.map(Seq),
            at: WallTime(number(row, "at")?),
        })
    }
}

/// The name of a thread or of a turn, and nothing else of it.
pub(crate) struct NamedRow<Id>(pub(crate) Id);

impl Record for NamedRow<ThreadId> {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        parsed(row, "thread_id").map(Self)
    }
}

/// A thread of a person's own with something they have not seen, and where the
/// last of it stands.
pub(crate) struct UnseenRow {
    pub(crate) thread: ThreadId,
    pub(crate) seq: Seq,
}

impl Record for UnseenRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            thread: parsed(row, "thread_id")?,
            seq: Seq(number(row, "latest")?),
        })
    }
}

/// How far somebody has seen a thread.
pub(crate) struct SeenRow(pub(crate) Seq);

impl Record for SeenRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(Seq(number(row, "seq")?)))
    }
}

impl Record for NamedRow<TurnId> {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        parsed(row, "turn_id").map(Self)
    }
}

impl Record for NamedRow<CardId> {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        parsed(row, "card_id").map(Self)
    }
}

/// Who a message is by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Author {
    Person,
    Aqua,
    /// The home, to the person's Aqua.
    Home,
}

impl Author {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::Aqua => "aqua",
            Self::Home => "home",
        }
    }
}

pub(crate) struct MessageRow {
    pub(crate) thread: ThreadRef,
    pub(crate) seq: Seq,
    pub(crate) id: MessageId,
    pub(crate) person: PersonId,
    /// What said it for them when they were not there, or, for Aqua's, what
    /// began the turn it was said in so.
    pub(crate) via: Option<Via>,
    pub(crate) author: Author,
    /// Who of its person's crew said it, for Aqua's in their own thread.
    pub(crate) by: Option<Who>,
    /// Why no turn could begin, where the home says that in an Aqua's place.
    pub(crate) unbegun: Option<Unanswered>,
    pub(crate) body: String,
    /// The turn it was said in, for Aqua's.
    pub(crate) turn: Option<TurnId>,
    pub(crate) source_scopes: ScopeSet,
    pub(crate) surface: String,
    pub(crate) beside: Option<SharedThreadId>,
    /// What its person points at with it.
    pub(crate) pointing: Option<Pointing>,
    pub(crate) at: WallTime,
    /// How far the clock it was said by is from UTC, in minutes. None where
    /// that is not known.
    pub(crate) zone: Option<i64>,
    /// The place among the home's records of what asked for it.
    pub(crate) record: Seq,
}

impl Record for MessageRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let author = match row.text("author")? {
            "person" => Author::Person,
            "aqua" => Author::Aqua,
            "home" => Author::Home,
            _ => return Err(corrupt("author")),
        };
        Ok(Self {
            thread: parsed(row, "thread_id")?,
            seq: Seq(number(row, "seq")?),
            id: parsed(row, "message_id")?,
            person: parsed(row, "person_id")?,
            via: via(row)?,
            author,
            by: who(row)?,
            unbegun: unless_null(row, "unbegun", || read_json(row, "unbegun"))?,
            body: row.text("body")?.to_owned(),
            turn: unless_null(row, "turn_id", || parsed(row, "turn_id"))?,
            source_scopes: read_json(row, "source_scopes")?,
            surface: row.text("surface")?.to_owned(),
            beside: unless_null(row, "beside", || parsed(row, "beside"))?,
            pointing: unless_null(row, "pointing", || read_json(row, "pointing"))?,
            at: WallTime(number(row, "at")?),
            zone: unless_null(row, "zone", || row.integer("zone"))?,
            record: Seq(number(row, "record")?),
        })
    }
}

/// What acts for a person when they are not there, by the revision of it that
/// did (`Standings::acting`): what that asked for is of no later one. None
/// where it asked before that was kept, and nothing became of its right that
/// was heard of since.
pub(crate) type Via = (StandingId, Option<Revision>);

/// By which revision a standing asked once the right it asked by is gone, where
/// which one that was is not known: a standing's own begin at 1.
pub(crate) const GONE: Revision = Revision(0);

fn via(row: &Row<'_>) -> Result<Option<Via>, StoreError> {
    let of = || {
        let by = unless_null(row, "standing_rev", || number(row, "standing_rev"))?;
        Ok((parsed(row, "standing_id")?, by.map(Revision)))
    };
    unless_null(row, "standing_id", of)
}

pub(crate) struct AttachmentRow {
    pub(crate) message: MessageId,
    pub(crate) name: String,
    pub(crate) media_type: String,
    pub(crate) size: u64,
    pub(crate) digest: Digest,
}

impl Record for AttachmentRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            message: parsed(row, "message_id")?,
            name: row.text("name")?.to_owned(),
            media_type: row.text("media_type")?.to_owned(),
            size: number(row, "size")?,
            digest: Digest::parse(row.text("digest")?).map_err(|_| corrupt("digest"))?,
        })
    }
}

fn generation(row: &Row<'_>) -> Result<Generation, StoreError> {
    Generation::new(number(row, "fence")?).ok_or(corrupt("fence"))
}

pub(crate) struct TurnRow {
    pub(crate) id: TurnId,
    pub(crate) thread: ThreadId,
    pub(crate) person: PersonId,
    pub(crate) seq: Seq,
    pub(crate) asked: Seq,
    /// The places of the messages it began with before that one, the oldest
    /// first: what was said before, and what it answers with it. None where that
    /// was not kept.
    pub(crate) began_with: Option<Vec<Seq>>,
    /// Of whoever carries it on.
    pub(crate) fence: Generation,
    pub(crate) live: bool,
    pub(crate) shown: String,
    pub(crate) state: TurnState,
    /// Who of the crew answers it, with a brain of theirs. None where that was not
    /// kept.
    pub(crate) by: Option<Who>,
    /// What asked for its person when they were not there.
    pub(crate) via: Option<Via>,
    /// The program that thinks for it, as its person calls it. None where a
    /// model does.
    pub(crate) brain_program: Option<String>,
    /// What that program calls its session: the one it has,
    /// or is to go on with. None where it is to begin one.
    pub(crate) brain_session: Option<String>,
    /// Which session that is, by the step that began it, once it has it.
    pub(crate) brain_began: Option<String>,
    /// The posts of that session nobody knows its program to have answered.
    pub(crate) posts: Vec<String>,
    /// The place in the thread up to which that session was told what was
    /// said there.
    pub(crate) heard: Seq,
    /// Which of what this turn began with is the first that session was not
    /// told, counted from the oldest.
    pub(crate) unheard: u64,
    /// The places of what was said up to `heard` and that session was not told,
    /// since it was too long to be told at once.
    pub(crate) missed: Vec<Seq>,
    /// The revisions of the crew it began with.
    pub(crate) crew: Pinned,
    /// The chat its person stopped it from, where it was one.
    pub(crate) stopped_by: Option<StandingId>,
    /// When it began, or was last taken up.
    pub(crate) since: u64,
    /// The place among the home's records of what asked for it: of what it
    /// answers, or of its person's yes since.
    pub(crate) record: Seq,
    /// The place of the home's last record as it began, or went on from the
    /// card it had ended at. What a record of a later place takes away, it
    /// began by.
    pub(crate) began_after: Seq,
}

impl Record for TurnRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: parsed(row, "turn_id")?,
            thread: parsed(row, "thread_id")?,
            person: parsed(row, "person_id")?,
            seq: Seq(number(row, "seq")?),
            asked: Seq(number(row, "asked")?),
            began_with: unless_null(row, "began_with", || read_json(row, "began_with"))?,
            fence: generation(row)?,
            live: flag(row, "live")?,
            shown: seen(row)?,
            state: read_json(row, "state")?,
            by: who(row)?,
            via: via(row)?,
            brain_program: text(row, "brain_program")?,
            brain_session: text(row, "brain_session")?,
            brain_began: text(row, "brain_began")?,
            posts: read_json(row, "brain_posts")?,
            heard: Seq(number(row, "brain_heard")?),
            unheard: number(row, "brain_unheard")?,
            missed: read_json(row, "brain_missed")?,
            crew: read_json(row, "crew_revisions")?,
            stopped_by: unless_null(row, "stopped_by", || parsed(row, "stopped_by"))?,
            since: number(row, "at")?,
            record: Seq(number(row, "record")?),
            began_after: Seq(number(row, "began_after")?),
        })
    }
}

/// What is seen of a turn that is over but for a card it left. In its row that
/// is one which waits and does not go on.
pub(crate) const PAUSED: &str = "paused";

/// How the turn of `row` is seen from outside.
fn seen(row: &Row<'_>) -> Result<String, StoreError> {
    let shown = row.text("shown")?;
    let is_over = shown == "waiting" && !flag(row, "live")?;
    Ok(if is_over { PAUSED } else { shown }.to_owned())
}

/// What a row keeps of a turn that is seen as `shown`.
pub(crate) fn stored(shown: &str) -> &str {
    if shown == PAUSED { "waiting" } else { shown }
}

impl TurnRow {
    /// The places of the other messages it answers with the one at `asked`. None
    /// where that was not kept.
    pub(crate) fn asked_with(&self) -> Option<&[Seq]> {
        self.began_with.as_ref()?.get(self.state.history..)
    }

    /// What asked for its person when they were not there, whichever revision
    /// of it did.
    pub(crate) fn standing(&self) -> Option<StandingId> {
        self.via.map(|(id, _)| id)
    }
}

/// The revisions a turn is answered at: the soul's, the rules', and that of whoever
/// of the crew its brain is of. 0 is one that was not written.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, serde::Deserialize)]
pub(crate) struct Pinned(pub(crate) u64, pub(crate) u64, pub(crate) u64);

/// The fence of a turn that goes on, what it has drawn on, who answers it, and where,
/// by what and at which of the home's records it was asked.
pub(crate) struct FenceRow {
    pub(crate) fence: Generation,
    pub(crate) read_scopes: ScopeSet,
    pub(crate) thread: ThreadId,
    pub(crate) beside: Option<SharedThreadId>,
    pub(crate) standing: Option<StandingId>,
    pub(crate) record: Seq,
    pub(crate) by: Option<Who>,
}

impl Record for FenceRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            fence: generation(row)?,
            read_scopes: read_json(row, "read_scopes")?,
            thread: parsed(row, "thread_id")?,
            beside: unless_null(row, "beside", || parsed(row, "beside"))?,
            standing: unless_null(row, "standing_id", || parsed(row, "standing_id"))?,
            record: Seq(number(row, "record")?),
            by: who(row)?,
        })
    }
}

/// What some turn has drawn on.
pub(crate) struct ReadRow(pub(crate) ScopeSet);

impl Record for ReadRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        read_json(row, "read_scopes").map(Self)
    }
}

/// The step that began a session.
pub(crate) struct BeganRow(pub(crate) String);

impl Record for BeganRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("brain_began")?.to_owned()))
    }
}

/// When a turn was answered.
pub(crate) struct AnsweredRow(pub(crate) u64);

impl Record for AnsweredRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "at").map(Self)
    }
}

pub(crate) struct ChangeRow {
    pub(crate) seq: Seq,
    pub(crate) turn: TurnId,
    pub(crate) shown: String,
    pub(crate) by: Option<Who>,
}

impl Record for ChangeRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            seq: Seq(number(row, "seq")?),
            turn: parsed(row, "turn_id")?,
            shown: seen(row)?,
            by: who(row)?,
        })
    }
}

/// A turn that goes on, as the home keeps it to find it again.
pub(crate) struct LiveRow {
    pub(crate) turn: TurnId,
    pub(crate) person: PersonId,
    pub(crate) fence: Generation,
}

impl Record for LiveRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            turn: parsed(row, "turn_id")?,
            person: parsed(row, "person_id")?,
            fence: generation(row)?,
        })
    }
}

pub(crate) struct StepRow {
    pub(crate) turn: TurnId,
    pub(crate) seq: u64,
    pub(crate) call: Option<String>,
    pub(crate) idem: String,
    pub(crate) run: Option<RunId>,
    /// Whether its call was handed out, and so may have been made.
    pub(crate) handed_out: bool,
    /// When it was written.
    pub(crate) at: WallTime,
}

impl Record for StepRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            turn: parsed(row, "turn_id")?,
            seq: number(row, "seq")?,
            call: text(row, "call_id")?,
            idem: row.text("idem")?.to_owned(),
            run: unless_null(row, "run_id", || parsed(row, "run_id"))?,
            handed_out: flag(row, "handed_out")?,
            at: WallTime(number(row, "at")?),
        })
    }
}

/// Whether one of the crew is there, whatever becomes of reading them.
pub(crate) struct HeadRow {
    pub(crate) kind: String,
    pub(crate) retired: bool,
}

impl Record for HeadRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            kind: row.text("kind")?.to_owned(),
            retired: flag(row, "retired")?,
        })
    }
}

/// Who of a person's crew says or does something, as they were called as they did,
/// and whether as that person's Aqua.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Who {
    pub name: String,
    pub title: String,
    pub as_aqua: bool,
}

impl Who {
    /// Whether `other` speaks as the same: as their person's Aqua too, whoever of the
    /// crew each is, or as the same one of them.
    pub(crate) fn speaks_as(&self, other: &Self) -> bool {
        self.as_aqua == other.as_aqua && (self.as_aqua || self.name == other.name)
    }
}

/// Who of the crew `row` is by. None where that was not kept, or is nobody's to read.
fn who(row: &Row<'_>) -> Result<Option<Who>, StoreError> {
    let (name, title) = (text(row, "member")?, text(row, "called")?);
    let as_aqua = flag(row, "as_aqua")?;
    let who = name.zip(title);
    Ok(who.map(|(name, title)| Who {
        name,
        title,
        as_aqua,
    }))
}

/// Who put a tile, by the turn it was put in.
pub(crate) struct ByRow(pub(crate) Option<Who>);

impl Record for ByRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        who(row).map(Self)
    }
}

/// Who of the crew their person's Aqua is.
pub(crate) struct IsRow(pub(crate) String);

impl Record for IsRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("name")?.to_owned()))
    }
}

/// One of the crew, the soul, the rules or a file, at the revision it is at.
pub(crate) struct CrewRow {
    pub(crate) name: String,
    pub(crate) kind: String,
    pub(crate) revision: u64,
    pub(crate) retired: bool,
    /// The digest of what it shipped with.
    pub(crate) shipped: Option<String>,
    /// The revision a release brought beside what its person changed.
    pub(crate) offered: Option<u64>,
    /// What one of the crew is called, and nobody else.
    pub(crate) title: Option<String>,
    pub(crate) text: String,
    pub(crate) tools: Option<String>,
    pub(crate) brain: Option<String>,
    /// The digest of all this revision is.
    pub(crate) content: String,
}

impl Record for CrewRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            name: row.text("name")?.to_owned(),
            kind: row.text("kind")?.to_owned(),
            revision: number(row, "revision")?,
            retired: flag(row, "retired")?,
            shipped: text(row, "shipped")?,
            offered: unless_null(row, "offered", || number(row, "offered"))?,
            title: text(row, "title")?,
            text: row.text("text")?.to_owned(),
            tools: text(row, "tools")?,
            brain: text(row, "brain")?,
            content: row.text("content")?.to_owned(),
        })
    }
}

/// The face its person chose for one of the crew at a revision, as JSON.
pub(crate) struct FaceRow(pub(crate) Option<String>);

impl Record for FaceRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(text(row, "avatar")?))
    }
}

/// The last revision there is of something of the crew.
pub(crate) struct RevisionRow(pub(crate) u64);

impl Record for RevisionRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "revision").map(Self)
    }
}

pub(crate) struct NoteRow {
    pub(crate) number: u64,
    pub(crate) body: String,
    pub(crate) by_aqua: bool,
    pub(crate) source_scopes: ScopeSet,
    pub(crate) at: WallTime,
}

impl Record for NoteRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            number: number(row, "number")?,
            body: row.text("body")?.to_owned(),
            by_aqua: row.text("author")? == "aqua",
            source_scopes: read_json(row, "source_scopes")?,
            at: WallTime(number(row, "at")?),
        })
    }
}

/// What a person answered a tile.
#[derive(Clone)]
pub(crate) struct Answered {
    /// The places of what was picked among its choices.
    pub(crate) picked: Vec<usize>,
    pub(crate) words: String,
    pub(crate) at: WallTime,
}

/// A tile, whole.
#[derive(Clone)]
pub(crate) struct TileRow {
    pub(crate) id: TileId,
    pub(crate) thread: ThreadRef,
    pub(crate) number: u64,
    pub(crate) seq: Seq,
    /// Whose Aqua put it there, in which of its turns.
    pub(crate) person: PersonId,
    pub(crate) turn: TurnId,
    /// What began every turn that put it or changed it, where that was one
    /// and the same, and not its person in CYFR.
    pub(crate) standing: Option<StandingId>,
    pub(crate) kind: String,
    pub(crate) title: String,
    pub(crate) text: String,
    pub(crate) mark: Mark,
    pub(crate) asks: Asks,
    pub(crate) choices: Vec<String>,
    pub(crate) inside: Option<TileId>,
    pub(crate) follows: Vec<TileId>,
    /// JSON, as its text.
    pub(crate) params: Option<String>,
    pub(crate) answer: Option<Answered>,
    pub(crate) dismissed_at: Option<WallTime>,
    pub(crate) closed_at: Option<WallTime>,
    pub(crate) revision: u64,
    /// Everything it was written from.
    pub(crate) source_scopes: ScopeSet,
    pub(crate) made_at: WallTime,
    pub(crate) changed_at: WallTime,
}

/// A time that may not have come.
fn time(row: &Row<'_>, column: &'static str) -> Result<Option<WallTime>, StoreError> {
    unless_null(row, column, || number(row, column).map(WallTime))
}

impl Record for TileRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let answered = |at| {
            Ok::<_, StoreError>(Answered {
                picked: read_json(row, "picked")?,
                words: row.text("words")?.to_owned(),
                at,
            })
        };
        Ok(Self {
            id: parsed(row, "tile_id")?,
            thread: parsed(row, "thread_id")?,
            number: number(row, "number")?,
            seq: Seq(number(row, "seq")?),
            person: parsed(row, "person_id")?,
            turn: parsed(row, "turn_id")?,
            standing: unless_null(row, "standing_id", || parsed(row, "standing_id"))?,
            kind: row.text("kind")?.to_owned(),
            title: row.text("title")?.to_owned(),
            text: row.text("text")?.to_owned(),
            mark: Mark::parse(row.text("mark")?).ok_or(corrupt("mark"))?,
            asks: Asks::parse(row.text("asks")?).ok_or(corrupt("asks"))?,
            choices: read_json(row, "choices")?,
            inside: unless_null(row, "inside", || parsed(row, "inside"))?,
            follows: read_json(row, "follows")?,
            params: text(row, "params")?,
            answer: time(row, "answered_at")?.map(answered).transpose()?,
            dismissed_at: time(row, "dismissed_at")?,
            closed_at: time(row, "closed_at")?,
            revision: number(row, "revision")?,
            source_scopes: read_json(row, "source_scopes")?,
            made_at: WallTime(number(row, "made_at")?),
            changed_at: WallTime(number(row, "changed_at")?),
        })
    }
}

/// How a tile stands among the others, and none of its words.
#[derive(Clone)]
pub(crate) struct StandsRow {
    pub(crate) id: TileId,
    pub(crate) thread: ThreadRef,
    pub(crate) number: u64,
    /// The day of its thread, where that was asked for.
    pub(crate) day: Option<u64>,
    pub(crate) is_task: bool,
    pub(crate) mark: Mark,
    /// Whether it asks something nobody answered.
    pub(crate) asks: bool,
    pub(crate) dismissed: bool,
    pub(crate) closed_at: Option<WallTime>,
    pub(crate) inside: Option<TileId>,
    pub(crate) changed_at: WallTime,
    pub(crate) revision: u64,
}

impl Record for StandsRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let asks = Asks::parse(row.text("asks")?).ok_or(corrupt("asks"))?;
        Ok(Self {
            id: parsed(row, "tile_id")?,
            thread: parsed(row, "thread_id")?,
            number: number(row, "number")?,
            day: unless_null(row, "day", || number(row, "day"))?,
            is_task: row.text("kind")? == "task",
            mark: Mark::parse(row.text("mark")?).ok_or(corrupt("mark"))?,
            asks: asks != Asks::None && time(row, "answered_at")?.is_none(),
            dismissed: time(row, "dismissed_at")?.is_some(),
            closed_at: time(row, "closed_at")?,
            inside: unless_null(row, "inside", || parsed(row, "inside"))?,
            changed_at: WallTime(number(row, "changed_at")?),
            revision: number(row, "revision")?,
        })
    }
}

/// How a card was settled, as `settled_as` says it.
pub(crate) const fn settled_as(how: Settlement) -> &'static str {
    match how {
        Settlement::Allowed => "allowed",
        Settlement::Denied => "denied",
        Settlement::Unanswered => "unanswered",
        Settlement::Gone => "gone",
    }
}

fn settlement(row: &Row<'_>) -> Result<Settlement, StoreError> {
    let word = row.text("settled_as")?;
    let all = [
        Settlement::Allowed,
        Settlement::Denied,
        Settlement::Unanswered,
        Settlement::Gone,
    ];
    let known = all.into_iter().find(|how| settled_as(*how) == word);
    known.ok_or(StoreError::Internal)
}

/// What the program of a session was told (`TurnRow::heard`, `TurnRow::missed`).
pub(crate) struct ToldRow {
    pub(crate) heard: Seq,
    pub(crate) missed: Vec<Seq>,
}

impl Record for ToldRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            heard: Seq(number(row, "brain_heard")?),
            missed: read_json(row, "brain_missed")?,
        })
    }
}

/// How a card was settled before any step said it waits at it.
pub(crate) struct SettledRow {
    pub(crate) outcome: Settlement,
    /// The place of their yes among the home's records, where it was one.
    pub(crate) said_yes: Option<Seq>,
}

impl Record for SettledRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            outcome: settlement(row)?,
            said_yes: unless_null(row, "record", || number(row, "record"))?.map(Seq),
        })
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit::{clock, opening_in, read_by_hand};
    use arca::{Shape, Statements};

    use super::*;

    #[test]
    fn every_statement_is_of_these_tables() {
        arca::testkit::check::<AquaTables>();
    }

    /// Which turn waits for a run is asked of every run that ends, and of
    /// every tree of them that is looked after. It is found by the turns that
    /// go on, and reads none of the steps of those that ended.
    #[test]
    fn a_run_s_step_is_found_by_the_turns_that_go_on() {
        let folder = std::env::temp_dir().join(format!("aqua-steps-{}", std::process::id()));
        let domains = [
            sanctum::DOMAIN,
            compendium::DOMAIN,
            opus::DOMAIN,
            canvas::DOMAIN,
            crate::DOMAIN,
        ];
        drop(opening_in(&folder, None, &domains, &clock()).unwrap());
        let mut all = AquaTables::ALL.iter();
        let found = all.find(|it| it.name == "STEP_OF_RUN").unwrap();
        let Shape::Query { sql } = found.shape else {
            panic!("it is a query")
        };
        let mut sql = sql.replace(":run", "(SELECT max(name) FROM sqlite_schema)");
        for table in ["aqua_turns", "aqua_steps"] {
            let own = format!("(SELECT * FROM {table} WHERE athanor_id = 'ath') ");
            sql = sql.replace(&format!("own_{table} "), &own);
        }
        let plan = read_by_hand(&folder, &format!("EXPLAIN QUERY PLAN {sql}"));
        let plan = plan.into_iter().flatten();
        let plan: Vec<String> = plan
            .filter(|(name, _)| name == "detail")
            .map(|(_, step)| step)
            .collect();
        std::fs::remove_dir_all(&folder).unwrap();
        assert!(plan[0].contains("INDEX aqua_turns_live"), "{plan:?}");
        assert!(
            plan[1].contains("PRIMARY KEY (athanor_id=? AND turn_id=?)"),
            "{plan:?}"
        );
    }
}
