-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Who the home knows, whose each athanor is, where people sit together,
-- and what stands on them: the door, sessions and devices, standings with
-- their channels, credentials and shares, cards and their journal,
-- frames, decisions, rates and the home's settings.
-- Every table is Sanctum's alone.

CREATE TABLE sanctum_people (
    person_id TEXT PRIMARY KEY,
    account TEXT NOT NULL UNIQUE,
    administrator INTEGER NOT NULL CHECK (administrator IN (0, 1)),
    state TEXT NOT NULL CHECK (state IN ('admitted', 'denied')),
    security_rev INTEGER NOT NULL,
    account_log TEXT NOT NULL,
    read_at INTEGER NOT NULL,
    -- How much of what they do waits until their account's log is read
    -- again: 0 for nothing, 1 for what they are reached by from outside (a
    -- chat, a webhook), 2 for all of it.
    paused INTEGER NOT NULL CHECK (paused IN (0, 1, 2))
) STRICT;

CREATE TABLE sanctum_athanors (
    athanor_id TEXT PRIMARY KEY,
    person_id TEXT NOT NULL UNIQUE REFERENCES sanctum_people (person_id),
    name TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('live', 'archived', 'purging')),
    security_rev INTEGER NOT NULL,
    -- When it was last archived. None for one that never was.
    archived_at INTEGER
) STRICT;

-- A pair is of two people, named in `pair_of` in the order of their ids: the
-- two have one, and it opens again when both are let in.
CREATE TABLE sanctum_shared_threads (
    shared_thread_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('group', 'pair')),
    title TEXT NOT NULL,
    pair_of TEXT UNIQUE,
    creator TEXT NOT NULL REFERENCES sanctum_people (person_id),
    state TEXT NOT NULL CHECK (state IN ('open', 'closed', 'purging')),
    audience_rev INTEGER NOT NULL,
    security_rev INTEGER NOT NULL,
    closed_at INTEGER,
    -- The key of the creator's call that made it. None for a pair, which is
    -- found by the two it is of.
    made_under TEXT
) STRICT;

CREATE UNIQUE INDEX sanctum_shared_threads_by_creator
    ON sanctum_shared_threads (creator, made_under);

CREATE TABLE sanctum_seats (
    shared_thread_id TEXT NOT NULL REFERENCES sanctum_shared_threads (shared_thread_id),
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    aqua_listens INTEGER NOT NULL CHECK (aqua_listens IN (0, 1)),
    archived INTEGER NOT NULL CHECK (archived IN (0, 1)),
    seated_at INTEGER NOT NULL,
    -- The revision of the thread that gave it: what is older was begun by
    -- somebody who has left since.
    since INTEGER NOT NULL,
    PRIMARY KEY (shared_thread_id, person_id)
) STRICT;

CREATE INDEX sanctum_seats_by_person ON sanctum_seats (person_id);

-- A rule is of an account, which is its id. An invitation has an id of its
-- own and the hash of its code.
CREATE TABLE sanctum_door (
    door_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('allow', 'deny', 'invitation')),
    token_hash TEXT UNIQUE,
    label TEXT,
    expires_at INTEGER,
    by_person TEXT NOT NULL REFERENCES sanctum_people (person_id),
    at INTEGER NOT NULL
) STRICT;

-- A session a device unlocked names it, and is locked with it.
CREATE TABLE sanctum_sessions (
    session_id TEXT PRIMARY KEY,
    token_hash TEXT NOT NULL UNIQUE,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    address TEXT NOT NULL,
    signing_kid TEXT NOT NULL,
    ingress TEXT NOT NULL,
    device_kid TEXT,
    opened_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    ended INTEGER NOT NULL CHECK (ended IN (0, 1))
) STRICT;

CREATE INDEX sanctum_sessions_by_person ON sanctum_sessions (person_id);

CREATE TABLE sanctum_devices (
    device_kid TEXT PRIMARY KEY,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    name TEXT NOT NULL,
    certificate TEXT,
    -- The account key that let it in.
    signing_kid TEXT,
    state TEXT NOT NULL CHECK (state IN ('waiting', 'admitted', 'removed')),
    at INTEGER NOT NULL
) STRICT;

CREATE INDEX sanctum_devices_by_person ON sanctum_devices (person_id);

CREATE TABLE sanctum_standings (
    standing_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    kind TEXT NOT NULL CHECK (kind IN ('channel', 'schedule', 'webhook', 'feed')),
    state TEXT NOT NULL CHECK (state IN ('active', 'suspended', 'revoked')),
    reason TEXT,
    -- The credential whose secret signs what is sent to it.
    signing_entry TEXT,
    security_rev INTEGER NOT NULL,
    made_at INTEGER NOT NULL
) STRICT;

CREATE INDEX sanctum_standings_by_athanor ON sanctum_standings (athanor_id);

-- A chat is carried by a bridge of this home's, through a bot of its person's
-- and paired by a code, or by whoever holds its token. What its person calls
-- the second is its label, and of the token there is the hash alone. Slack is
-- connected to with another token than its bot's, the opener. WhatsApp posts
-- what is written, once it was shown the token there is this hash of: what it
-- posts is signed with the standing's signing credential.
CREATE TABLE sanctum_channels (
    standing_id TEXT PRIMARY KEY REFERENCES sanctum_standings (standing_id),
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    platform TEXT,
    bot TEXT,
    opener TEXT,
    verify_hash TEXT,
    chat TEXT,
    external_user TEXT,
    paired_by TEXT,
    allow_once INTEGER NOT NULL CHECK (allow_once IN (0, 1)),
    code_hash TEXT,
    code_expires_at INTEGER,
    code_tries INTEGER NOT NULL,
    label TEXT,
    token_hash TEXT UNIQUE,
    CHECK ((platform IS NULL) = (bot IS NULL)),
    CHECK ((platform IS 'slack') = (opener IS NOT NULL)),
    CHECK ((platform IS 'whatsapp') = (verify_hash IS NOT NULL)),
    CHECK ((label IS NULL) = (token_hash IS NULL)),
    CHECK ((platform IS NULL) <> (token_hash IS NULL)),
    CHECK (token_hash IS NULL OR (chat IS NULL AND code_hash IS NULL))
) STRICT;

CREATE INDEX sanctum_channels_by_athanor ON sanctum_channels (athanor_id);

-- An account at a provider names the provider, the client it is of and the
-- endpoint its tokens are traded at. A client names the same, and the
-- provider's page its people are sent to. While somebody is at that page
-- their grant waits here: the hash of what they come back with, the attempt
-- the teller sealed, what the account is to be, and until when. An account
-- that is there already stays as it is meanwhile.
CREATE TABLE sanctum_vault_entries (
    entry_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    provider TEXT,
    destination TEXT NOT NULL,
    disclosable INTEGER NOT NULL CHECK (disclosable IN (0, 1)),
    preferred INTEGER NOT NULL CHECK (preferred IN (0, 1)),
    state TEXT NOT NULL CHECK (state IN ('live', 'suspended', 'revoked', 'authorizing')),
    revision INTEGER NOT NULL,
    -- The revision its person last entered it as, or authorized or narrowed
    -- it as. Those after are the home's renewing an account's tokens.
    entered INTEGER NOT NULL,
    oauth TEXT,
    sign_in_url TEXT,
    scopes TEXT,
    expires_at INTEGER,
    grant_hash TEXT UNIQUE,
    grant_attempt TEXT,
    grant_asked TEXT,
    grant_expires_at INTEGER
) STRICT;

CREATE INDEX sanctum_vault_entries_by_athanor ON sanctum_vault_entries (athanor_id);
-- One that ended gives its name back.
CREATE UNIQUE INDEX sanctum_vault_entries_by_name ON sanctum_vault_entries (athanor_id, name)
    WHERE state <> 'revoked';
CREATE INDEX sanctum_vault_entries_clients ON sanctum_vault_entries (entry_id)
    WHERE kind = 'oauth_client' AND state = 'live';

-- An envelope opens under exactly what it was sealed for, which is kept with
-- it: what its entry says may have changed since.
CREATE TABLE sanctum_vault_envelopes (
    entry_id TEXT NOT NULL REFERENCES sanctum_vault_entries (entry_id),
    revision INTEGER NOT NULL,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    binding TEXT NOT NULL,
    sealed TEXT NOT NULL,
    PRIMARY KEY (entry_id, revision)
) STRICT;

CREATE INDEX sanctum_vault_envelopes_by_athanor ON sanctum_vault_envelopes (athanor_id);

-- The owner's. Its subject is a credential by its id, or a tincture or a
-- reagent by its reference. Its audience is one person, those seated in one
-- shared thread, or everyone the home lets in.
CREATE TABLE sanctum_shares (
    share_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    subject_kind TEXT NOT NULL CHECK (subject_kind IN ('entry', 'tincture', 'reagent')),
    subject TEXT NOT NULL,
    audience_kind TEXT NOT NULL CHECK (audience_kind IN ('person', 'thread', 'everyone')),
    audience TEXT,
    cap_each INTEGER,
    cap_all INTEGER,
    state TEXT NOT NULL CHECK (state IN ('live', 'revoked')),
    made_at INTEGER NOT NULL
) STRICT;

CREATE INDEX sanctum_shares_by_athanor ON sanctum_shares (athanor_id, share_id);
CREATE INDEX sanctum_shares_by_audience ON sanctum_shares (audience_kind, audience);

CREATE TABLE sanctum_share_uses (
    share_id TEXT NOT NULL REFERENCES sanctum_shares (share_id),
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    day INTEGER NOT NULL,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    uses INTEGER NOT NULL,
    PRIMARY KEY (share_id, person_id, day)
) STRICT;

CREATE INDEX sanctum_share_uses_by_athanor ON sanctum_share_uses (athanor_id);

-- A frame's request keeps the call it would make and the frame that asked,
-- and once the call was made what it came to: `null`, or why it was refused.
-- A line that would speak where others read keeps the thread and how its
-- audience stood.
CREATE TABLE sanctum_cards (
    card_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    kind TEXT NOT NULL CHECK (kind IN (
        'line', 'ask', 'frame_request', 'fresh_confirmation', 'restore_checklist'
    )),
    asker TEXT NOT NULL,
    number INTEGER,
    digest TEXT NOT NULL,
    manifest TEXT,
    line TEXT,
    entry TEXT,
    shown TEXT NOT NULL,
    stored_call TEXT,
    came_to TEXT,
    frame TEXT,
    thread TEXT,
    audience_rev INTEGER,
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER,
    seq INTEGER NOT NULL UNIQUE
) STRICT;

CREATE INDEX sanctum_cards_by_athanor ON sanctum_cards (athanor_id, seq);
CREATE UNIQUE INDEX sanctum_cards_by_call ON sanctum_cards (athanor_id, asker, number)
    WHERE number IS NOT NULL;
CREATE INDEX sanctum_cards_to_call ON sanctum_cards (seq)
    WHERE stored_call IS NOT NULL AND came_to IS NULL;

-- Every change to a card, in order: what `system.cards` is read from.
CREATE TABLE sanctum_card_events (
    seq INTEGER PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    card_id TEXT NOT NULL REFERENCES sanctum_cards (card_id),
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER
) STRICT;

-- The last place a change to any card was given. No other is ever given it,
-- also once what it was given to is erased.
CREATE TABLE sanctum_card_places (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last INTEGER NOT NULL
) STRICT;

CREATE INDEX sanctum_card_events_by_athanor ON sanctum_card_events (athanor_id, seq);
CREATE INDEX sanctum_card_events_by_card ON sanctum_card_events (card_id);

-- A standing answer to one kind of call by one caller. One for any caller
-- names none. `about` is what it answers, in one line of its person's own,
-- and `bound` how the credential it names stood when it was given: an allow
-- is good for no other. One that was left by a signature for a tool server or
-- a program, and not by a card, names which in `definition`.
CREATE TABLE sanctum_answers (
    answer_id TEXT NOT NULL UNIQUE,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    caller TEXT NOT NULL,
    line TEXT NOT NULL,
    kind TEXT NOT NULL,
    verdict TEXT NOT NULL CHECK (verdict IN ('allow', 'deny')),
    entry TEXT,
    share TEXT,
    thread TEXT,
    audience_rev INTEGER,
    bound TEXT,
    named TEXT NOT NULL,
    about TEXT NOT NULL,
    until INTEGER,
    definition TEXT,
    PRIMARY KEY (athanor_id, caller, line)
) STRICT;

-- Written before the value leaves.
CREATE TABLE sanctum_disclosures (
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    recipient TEXT NOT NULL,
    entry_id TEXT NOT NULL REFERENCES sanctum_vault_entries (entry_id),
    revision INTEGER NOT NULL,
    field TEXT NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (recipient, entry_id, revision, field)
) STRICT;

CREATE INDEX sanctum_disclosures_by_entry ON sanctum_disclosures (entry_id, revision);
CREATE INDEX sanctum_disclosures_by_athanor ON sanctum_disclosures (athanor_id);

CREATE TABLE sanctum_frames (
    frame_id TEXT PRIMARY KEY,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    session_id TEXT NOT NULL REFERENCES sanctum_sessions (session_id),
    entry TEXT NOT NULL,
    manifest TEXT NOT NULL,
    binding TEXT NOT NULL,
    -- The share it is a visit by. None for a frame of its person's own.
    share TEXT,
    expires_at INTEGER NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('open', 'ended'))
) STRICT;

CREATE INDEX sanctum_frames_by_session ON sanctum_frames (session_id);
CREATE INDEX sanctum_frames_by_person ON sanctum_frames (person_id);
CREATE INDEX sanctum_frames_by_athanor ON sanctum_frames (athanor_id, state);

CREATE TABLE sanctum_decisions (
    decision_id INTEGER PRIMARY KEY,
    person_id TEXT NOT NULL,
    actor TEXT,
    named TEXT NOT NULL,
    stream INTEGER NOT NULL CHECK (stream IN (0, 1)),
    scope TEXT,
    digest TEXT NOT NULL,
    bytes INTEGER NOT NULL,
    idem TEXT,
    keyed INTEGER NOT NULL CHECK (keyed IN (0, 1)),
    admitted INTEGER NOT NULL CHECK (admitted IN (0, 1)),
    refusal TEXT,
    at INTEGER NOT NULL,
    ended_at INTEGER,
    answer_bytes INTEGER NOT NULL,
    read_scopes TEXT
) STRICT;

CREATE UNIQUE INDEX sanctum_decisions_by_key ON sanctum_decisions (person_id, idem)
    WHERE keyed = 1;
CREATE INDEX sanctum_decisions_by_person ON sanctum_decisions (person_id, decision_id);

-- How often one caller did one kind of thing in the window that began at
-- `began_at`.
CREATE TABLE sanctum_rates (
    caller TEXT NOT NULL,
    bucket TEXT NOT NULL,
    began_at INTEGER NOT NULL,
    count INTEGER NOT NULL,
    PRIMARY KEY (caller, bucket)
) STRICT;

-- One row, of id 1: how the home is set up and the most it lets anyone
-- have, as JSON, and how often that changed.
CREATE TABLE sanctum_settings (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    settings TEXT NOT NULL,
    revision INTEGER NOT NULL
) STRICT;

-- Where each of Sanctum's consumers of records stands, and what it gave up
-- on. The store writes both.
CREATE TABLE sanctum_cursors (
    consumer TEXT NOT NULL PRIMARY KEY,
    seq INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_parked (
    consumer TEXT NOT NULL,
    seq INTEGER NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
