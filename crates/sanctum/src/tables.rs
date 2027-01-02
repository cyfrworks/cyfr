// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum's own tables, and every statement that reads or writes them. All
//! but the two its consumer keeps its place in are security tables, which
//! no other domain reads.

use std::ops::Deref;

use arca::{
    Change, Head, OutboxRecord, Params, Query, Record, Row, SecurityRead, SecurityTx, StoreError,
    Value,
};
use prima::chat::Platform;
use prima::device::wire::Ways;
use prima::digest::Digest;
use prima::identity::directory::Name;
use prima::identity::grammar::Home;
use prima::link::{PeerKey, PlainLink};
use prima::op::CameTo;
use prima::placement::Placement;
use prima::teller::{Envelope, Held};
use prima::{
    AthanorId, CardId, EntryId, Ingress, PersonId, RestoreId, ScopeId, Seq, SessionId, ShareId,
    SharedThreadId, StandingId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::authority::StandingKind;
use crate::entropy;
use crate::events::authority_reduced;
use crate::ops::system::Verdict;
use crate::rows::{
    AnswerRow, Asking, AthanorRow, AthanorState, Audience, Bridged, CardEvent, CardKind, CardRow,
    CardState, Carried, ChannelRow, DecisionRow, DeviceRow, DeviceState, DisclosureRow, Door,
    DoorRow, EntryRow, EntryState, Grantee, Kept, LinkPeerRow, NamedRow, Paused, PendingCode,
    PendingGrant, PersonRow, SeatRow, SessionRow, SettingsRow, SetupRow, ShareRow, ShareUse,
    SharedThreadRow, StandingRow, StandingState, ThreadKind, ThreadState, Through,
};
use crate::witness::takes::{Takes, shuts};

/// Marks a statement as Sanctum's.
pub(crate) enum SanctumTables {}

arca::domain! {
    SanctumTables, prefix = "sanctum_", after = [];
    migrations = "migrations/";
    tables {
        sanctum_people: Security,
        sanctum_athanors: Security,
        sanctum_shared_threads: Security,
        sanctum_seats: Security,
        sanctum_door: Security,
        sanctum_sessions: Security,
        sanctum_devices: Security,
        sanctum_standings: Security,
        sanctum_channels: Security,
        sanctum_vault_entries: Security,
        sanctum_vault_envelopes: Security,
        sanctum_shares: Security,
        sanctum_share_uses: Security,
        sanctum_cards: Security,
        sanctum_card_events: Security,
        sanctum_card_places: Security,
        sanctum_answers: Security,
        sanctum_disclosures: Security,
        sanctum_decisions: Security,
        sanctum_decision_places: Security,
        sanctum_settings: Security,
        sanctum_setup: Security,
        sanctum_ways: Security,
        sanctum_link_peers: Security,
        sanctum_names: Security,
        sanctum_cursors: Home,
        sanctum_parked: Home,
    }
}

/// Whether the home follows the account of the person `p` at `:now`: they are
/// paused, or something here stands on it. Whoever is read, and told to the
/// registry, is by this and by nothing else.
macro_rules! followed {
    () => {
        "(p.paused <> 0 \
         OR EXISTS (SELECT 1 FROM sanctum_sessions s WHERE s.person_id = p.person_id AND s.ended = 0 AND s.expires_at > :now) \
         OR EXISTS (SELECT 1 FROM sanctum_devices d WHERE d.person_id = p.person_id AND d.state <> 'removed') \
         OR EXISTS (SELECT 1 FROM sanctum_standings st JOIN sanctum_athanors a ON a.athanor_id = st.athanor_id WHERE a.person_id = p.person_id AND st.state = 'active') \
         OR EXISTS (SELECT 1 FROM sanctum_shares sh JOIN sanctum_athanors a ON a.athanor_id = sh.athanor_id WHERE a.person_id = p.person_id AND sh.state = 'live') \
         OR p.person_id IN (SELECT by_person FROM sanctum_door WHERE kind = 'invitation' AND expires_at > :now) \
         OR p.administrator = 1 AND p.person_id IN (SELECT a.person_id FROM sanctum_vault_entries c JOIN sanctum_athanors a ON a.athanor_id = c.athanor_id WHERE c.kind = 'oauth_client' AND c.state = 'live'))"
    };
}

arca::statements! { SanctumTables;
    PERSON = query "SELECT person_id, account, administrator, state, security_rev, account_log, read_at, paused, closed_after, unread FROM sanctum_people WHERE person_id = :person_id";
    PERSON_OF = query "SELECT person_id, account, administrator, state, security_rev, account_log, read_at, paused, closed_after, unread FROM sanctum_people WHERE account = :account";
    PEOPLE = query "SELECT count(*) AS count FROM sanctum_people";
    ADMINISTRATORS = query "SELECT count(*) AS count FROM sanctum_people WHERE administrator = 1 AND state = 'admitted' AND NOT (paused = 2 AND read_at = 0)";
    PEOPLE_AFTER = query "SELECT person_id, account, administrator, state, security_rev, account_log, read_at, paused, closed_after, unread FROM sanctum_people WHERE account > :after ORDER BY account LIMIT :most";
    PEOPLE_HERE = query concat!("SELECT person_id, account, administrator, state, security_rev, account_log, read_at, paused, closed_after, unread FROM sanctum_people p WHERE state = 'admitted' AND ", followed!(), " ORDER BY person_id");
    ADD_PERSON = insert sanctum_people (person_id, account, administrator, state, security_rev, account_log, read_at, paused, closed_after, unread);
    SET_PERSON = update sanctum_people set "administrator = :administrator, state = :state, security_rev = :security_rev, account_log = :account_log, read_at = :read_at, paused = :paused, closed_after = :closed_after, unread = :unread" where "person_id = :person_id";

    ATHANOR = query "SELECT athanor_id, person_id, name, state, security_rev, archived_at FROM sanctum_athanors WHERE athanor_id = :athanor_id";
    ATHANOR_OF = query "SELECT athanor_id, person_id, name, state, security_rev, archived_at FROM sanctum_athanors WHERE person_id = :person_id";
    ADD_ATHANOR = insert sanctum_athanors (athanor_id, person_id, name, state, security_rev, archived_at);
    SET_ATHANOR = update sanctum_athanors set "state = :state, security_rev = :security_rev, archived_at = :archived_at" where "athanor_id = :athanor_id";

    // What is deleted of an athanor that is being erased, up to so many rows
    // of it at a time.
    PURGE_CARD_EVENTS = delete sanctum_card_events
        where "rowid IN (SELECT gone.rowid FROM sanctum_card_events gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_CARDS = delete sanctum_cards
        where "rowid IN (SELECT gone.rowid FROM sanctum_cards gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_ANSWERS = delete sanctum_answers
        where "rowid IN (SELECT gone.rowid FROM sanctum_answers gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_DISCLOSURES = delete sanctum_disclosures
        where "rowid IN (SELECT gone.rowid FROM sanctum_disclosures gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_SHARE_USES = delete sanctum_share_uses
        where "rowid IN (SELECT gone.rowid FROM sanctum_share_uses gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_SHARES = delete sanctum_shares
        where "rowid IN (SELECT gone.rowid FROM sanctum_shares gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_ENVELOPES = delete sanctum_vault_envelopes
        where "rowid IN (SELECT gone.rowid FROM sanctum_vault_envelopes gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_ENTRIES = delete sanctum_vault_entries
        where "rowid IN (SELECT gone.rowid FROM sanctum_vault_entries gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_CHANNELS = delete sanctum_channels
        where "rowid IN (SELECT gone.rowid FROM sanctum_channels gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_STANDINGS = delete sanctum_standings
        where "rowid IN (SELECT gone.rowid FROM sanctum_standings gone WHERE gone.athanor_id = :athanor_id LIMIT :most)";
    PURGE_SESSIONS = delete sanctum_sessions
        where "rowid IN (SELECT gone.rowid FROM sanctum_sessions gone WHERE gone.person_id = :person_id LIMIT :most)";
    PURGE_LINK_PEERS = delete sanctum_link_peers
        where "rowid IN (SELECT gone.rowid FROM sanctum_link_peers gone WHERE gone.person_id = :person_id LIMIT :most)";
    PURGE_DEVICES = delete sanctum_devices
        where "rowid IN (SELECT gone.rowid FROM sanctum_devices gone WHERE gone.person_id = :person_id LIMIT :most)";
    DROP_ATHANOR = delete sanctum_athanors where "athanor_id = :athanor_id";

    THREAD = query "SELECT shared_thread_id, kind, title, pair_of, creator, state, audience_rev, security_rev, closed_at, made_under FROM sanctum_shared_threads WHERE shared_thread_id = :shared_thread_id";
    THREAD_OF_PAIR = query "SELECT shared_thread_id, kind, title, pair_of, creator, state, audience_rev, security_rev, closed_at, made_under FROM sanctum_shared_threads WHERE pair_of = :pair_of";
    THREAD_MADE_UNDER = query "SELECT shared_thread_id, kind, title, pair_of, creator, state, audience_rev, security_rev, closed_at, made_under FROM sanctum_shared_threads WHERE creator = :creator AND made_under = :made_under";
    THREADS_MADE = query "SELECT count(*) AS count FROM sanctum_shared_threads WHERE creator = :creator AND kind = 'group' AND state <> 'purging'";
    ADD_THREAD = insert sanctum_shared_threads (shared_thread_id, kind, title, pair_of, creator, state, audience_rev, security_rev, closed_at, made_under);
    THREADS_OVER = query "SELECT t.shared_thread_id, t.kind, t.title, t.pair_of, t.creator, t.state, t.audience_rev, t.security_rev, t.closed_at, t.made_under FROM sanctum_shared_threads t WHERE t.state = 'closed' AND t.closed_at <= :before AND (t.pair_of IS NULL OR NOT EXISTS (SELECT 1 FROM sanctum_people p WHERE p.person_id IN (substr(t.pair_of, 1, instr(t.pair_of, ' ') - 1), substr(t.pair_of, instr(t.pair_of, ' ') + 1)) AND p.state = 'admitted')) ORDER BY t.shared_thread_id LIMIT 100";
    SET_THREAD = update sanctum_shared_threads set "title = :title, state = :state, audience_rev = :audience_rev, security_rev = :security_rev, closed_at = :closed_at" where "shared_thread_id = :shared_thread_id";

    PURGE_SEATS = delete sanctum_seats where "shared_thread_id = :shared_thread_id";
    DROP_THREAD = delete sanctum_shared_threads where "shared_thread_id = :shared_thread_id";

    SEAT = query "SELECT shared_thread_id, person_id, aqua_listens, archived, seated_at, since FROM sanctum_seats WHERE shared_thread_id = :shared_thread_id AND person_id = :person_id";
    SEATS = query "SELECT shared_thread_id, person_id, aqua_listens, archived, seated_at, since FROM sanctum_seats WHERE shared_thread_id = :shared_thread_id ORDER BY person_id";
    SEATS_OF = query "SELECT shared_thread_id, person_id, aqua_listens, archived, seated_at, since FROM sanctum_seats WHERE person_id = :person_id ORDER BY shared_thread_id";
    PAIRS_OF = query "SELECT count(*) AS count FROM sanctum_seats s JOIN sanctum_shared_threads t ON t.shared_thread_id = s.shared_thread_id WHERE s.person_id = :person_id AND t.kind = 'pair'";
    ADD_SEAT = insert sanctum_seats (shared_thread_id, person_id, aqua_listens, archived, seated_at, since);
    SET_SEAT = update sanctum_seats set "aqua_listens = :aqua_listens, archived = :archived" where "shared_thread_id = :shared_thread_id AND person_id = :person_id";
    DROP_SEAT = delete sanctum_seats where "shared_thread_id = :shared_thread_id AND person_id = :person_id";

    DOOR = query "SELECT door_id, kind, token_hash, label, expires_at, by_person, at FROM sanctum_door WHERE door_id = :door_id";
    DOOR_BY = query "SELECT door_id, kind, token_hash, label, expires_at, by_person, at FROM sanctum_door WHERE token_hash = :token_hash";
    DOOR_RULES_AFTER = query "SELECT door_id, kind, token_hash, label, expires_at, by_person, at FROM sanctum_door WHERE kind IN ('allow', 'deny') AND door_id > :after ORDER BY door_id LIMIT :most";
    DOOR_INVITATIONS_AFTER = query "SELECT door_id, kind, token_hash, label, expires_at, by_person, at FROM sanctum_door WHERE kind = 'invitation' AND expires_at > :now AND door_id > :after ORDER BY door_id LIMIT :most";
    INVITATIONS_OVER = query "SELECT count(*) AS count FROM sanctum_door WHERE kind = 'invitation' AND expires_at <= :now";
    ADD_DOOR = insert sanctum_door (door_id, kind, token_hash, label, expires_at, by_person, at);
    DROP_DOOR = delete sanctum_door where "door_id = :door_id";
    DROP_INVITATIONS_OVER = delete sanctum_door
        where "rowid IN (SELECT gone.rowid FROM sanctum_door gone WHERE gone.kind = 'invitation' AND gone.expires_at <= :now LIMIT :most)";
    DROP_INVITATIONS_OF = delete sanctum_door where "kind = 'invitation' AND by_person = :by_person";

    SESSION = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, device_kid, opened_at, expires_at, ended FROM sanctum_sessions WHERE session_id = :session_id";
    SESSION_BY = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, device_kid, opened_at, expires_at, ended FROM sanctum_sessions WHERE token_hash = :token_hash";
    SESSIONS_OF = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, device_kid, opened_at, expires_at, ended FROM sanctum_sessions WHERE person_id = :person_id AND ended = 0 ORDER BY session_id";
    ADD_SESSION = insert sanctum_sessions (session_id, token_hash, person_id, address, signing_kid, ingress, device_kid, opened_at, expires_at, ended);
    SET_SESSION = update sanctum_sessions set "expires_at = :expires_at, ended = :ended" where "session_id = :session_id";

    DEVICE = query "SELECT device_kid, person_id, name, calls_itself, certificate, signing_kid, state, suspended, at, here_at, ended_by FROM sanctum_devices WHERE device_kid = :device_kid";
    DEVICES_OF = query "SELECT device_kid, person_id, name, calls_itself, certificate, signing_kid, state, suspended, at, here_at, ended_by FROM sanctum_devices WHERE person_id = :person_id ORDER BY device_kid";
    ADD_DEVICE = insert sanctum_devices (device_kid, person_id, name, calls_itself, certificate, signing_kid, state, suspended, at, here_at, ended_by);
    SET_DEVICE = update sanctum_devices set "name = :name, calls_itself = :calls_itself, certificate = :certificate, signing_kid = :signing_kid, state = :state, suspended = :suspended, at = :at, ended_by = :ended_by" where "device_kid = :device_kid";
    SET_DEVICE_HERE = update sanctum_devices set "here_at = :here_at" where "device_kid = :device_kid";

    STANDING = query "SELECT standing_id, athanor_id, kind, state, reason, signing_entry, security_rev, made_at FROM sanctum_standings WHERE standing_id = :standing_id";
    STANDINGS_OF = query "SELECT standing_id, athanor_id, kind, state, reason, signing_entry, security_rev, made_at FROM sanctum_standings WHERE athanor_id = :athanor_id ORDER BY standing_id";
    ADD_STANDING = insert sanctum_standings (standing_id, athanor_id, kind, state, reason, signing_entry, security_rev, made_at);
    SET_STANDING = update sanctum_standings set "state = :state, reason = :reason, signing_entry = :signing_entry, security_rev = :security_rev" where "standing_id = :standing_id";


    CHANNEL = query "SELECT standing_id, athanor_id, platform, bot, opener, verify_hash, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries, label, token_hash FROM sanctum_channels WHERE standing_id = :standing_id";
    CHANNEL_BY = query "SELECT standing_id, athanor_id, platform, bot, opener, verify_hash, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries, label, token_hash FROM sanctum_channels WHERE token_hash = :token_hash";
    CHANNELS = query "SELECT standing_id, athanor_id, platform, bot, opener, verify_hash, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries, label, token_hash FROM sanctum_channels WHERE platform IS NOT NULL ORDER BY standing_id";
    CHANNELS_AFTER = query "SELECT standing_id, athanor_id, platform, bot, opener, verify_hash, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries, label, token_hash FROM sanctum_channels WHERE athanor_id = :athanor_id AND standing_id > :after ORDER BY standing_id LIMIT :most";
    CHANNELS_BY_TOKEN = query "SELECT count(*) AS count FROM sanctum_channels c JOIN sanctum_standings s ON s.standing_id = c.standing_id WHERE c.athanor_id = :athanor_id AND c.token_hash IS NOT NULL AND s.state <> 'revoked'";
    ADD_CHANNEL = insert sanctum_channels (standing_id, athanor_id, platform, bot, opener, verify_hash, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries, label, token_hash);
    SET_CHANNEL = update sanctum_channels set "chat = :chat, external_user = :external_user, paired_by = :paired_by, allow_once = :allow_once, code_hash = :code_hash, code_expires_at = :code_expires_at, code_tries = :code_tries" where "standing_id = :standing_id";

    ENTRY = query "SELECT entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at FROM sanctum_vault_entries WHERE entry_id = :entry_id";
    ENTRIES = query "SELECT entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at FROM sanctum_vault_entries WHERE athanor_id = :athanor_id ORDER BY name, entry_id";
    ENTRY_OF_GRANT = query "SELECT entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at FROM sanctum_vault_entries WHERE grant_hash = :grant_hash";
    CLIENTS = query "SELECT entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at FROM sanctum_vault_entries WHERE kind = 'oauth_client' AND state = 'live' ORDER BY preferred DESC, entry_id";
    ACCOUNTS = query "SELECT entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at FROM sanctum_vault_entries WHERE kind = 'oauth' AND state IN ('live', 'suspended') ORDER BY entry_id";
    ADD_ENTRY = insert sanctum_vault_entries (entry_id, athanor_id, name, kind, provider, destination, placement, disclosable, preferred, state, revision, entered, oauth, sign_in_url, scopes, expires_at, grant_hash, grant_attempt, grant_asked, grant_expires_at);
    SET_ENTRY = update sanctum_vault_entries set "name = :name, kind = :kind, provider = :provider, destination = :destination, placement = :placement, disclosable = :disclosable, preferred = :preferred, state = :state, revision = :revision, entered = :entered, oauth = :oauth, sign_in_url = :sign_in_url, scopes = :scopes, expires_at = :expires_at, grant_hash = :grant_hash, grant_attempt = :grant_attempt, grant_asked = :grant_asked, grant_expires_at = :grant_expires_at" where "entry_id = :entry_id";

    DROP_ENTRY = delete sanctum_vault_entries where "entry_id = :entry_id";
    DROP_ENTRIES_BEGUN = delete sanctum_vault_entries where "athanor_id = :athanor_id AND state = 'authorizing'";
    DROP_GRANTS_BEGUN = update sanctum_vault_entries set "grant_hash = NULL, grant_attempt = NULL, grant_asked = NULL, grant_expires_at = NULL" where "athanor_id = :athanor_id AND grant_hash IS NOT NULL";

    ENVELOPE = query "SELECT binding, sealed FROM sanctum_vault_envelopes WHERE entry_id = :entry_id AND revision = :revision";
    ENVELOPES = query "SELECT entry_id, revision FROM sanctum_vault_envelopes WHERE athanor_id = :athanor_id ORDER BY entry_id, revision";
    DROP_ENVELOPE = delete sanctum_vault_envelopes where "entry_id = :entry_id AND revision = :revision";
    DROP_ENVELOPES = delete sanctum_vault_envelopes where "entry_id = :entry_id";
    ADD_ENVELOPE = insert sanctum_vault_envelopes (entry_id, revision, athanor_id, binding, sealed);

    SHARE = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE share_id = :share_id";
    SHARES_OF = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE athanor_id = :athanor_id ORDER BY share_id";
    LIVE_SHARES_OF = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE athanor_id = :athanor_id AND state = 'live'";
    LIVE_SHARES_WITH = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE athanor_id = :athanor_id AND state = 'live' AND audience_kind = 'thread' AND audience = :shared_thread_id";
    LIVE_SHARES_WITH_PERSON = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE state = 'live' AND audience_kind = 'person' AND audience = :person_id";
    SHARES_TO = query "SELECT share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision FROM sanctum_shares WHERE state = 'live' AND (audience_kind = 'everyone' OR audience = :person_id OR audience IN (SELECT shared_thread_id FROM sanctum_seats WHERE person_id = :person_id)) ORDER BY share_id";
    ADD_SHARE = insert sanctum_shares (share_id, athanor_id, entry_id, audience_kind, audience, cap_each, cap_all, state, made_at, revision);
    SET_SHARE = update sanctum_shares set "audience_kind = :audience_kind, audience = :audience, cap_each = :cap_each, cap_all = :cap_all, state = :state, revision = revision + 1" where "share_id = :share_id";

    SHARE_USE = query "SELECT share_id, person_id, day, athanor_id, uses FROM sanctum_share_uses WHERE share_id = :share_id AND person_id = :person_id AND day = :day";
    SHARE_USES = query "SELECT share_id, person_id, day, athanor_id, uses FROM sanctum_share_uses WHERE share_id = :share_id AND day = :day ORDER BY person_id";
    ADD_SHARE_USE = insert sanctum_share_uses (share_id, person_id, day, athanor_id, uses);
    SET_SHARE_USE = update sanctum_share_uses set "uses = :uses" where "share_id = :share_id AND person_id = :person_id AND day = :day";

    CARD = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE card_id = :card_id";
    CARDS_WAITING = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE athanor_id = :athanor_id AND state IN ('open', 'left') ORDER BY seq";
    CARDS_LATE = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE state = 'open' AND deadline <= :now ORDER BY deadline LIMIT :most";
    FIRST_END = query "SELECT deadline FROM sanctum_cards WHERE state = 'open' AND deadline IS NOT NULL ORDER BY deadline LIMIT 1";
    CARDS_WAITING_FOR = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE entry = :entry AND state IN ('open', 'left') ORDER BY seq";
    CARD_ASKED = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE athanor_id = :athanor_id AND asker = :asker AND number = :number";
    // By the first change to each, which is that it was made (`raise`).
    CARDS_ABOUT = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE athanor_id = :athanor_id AND asker = :asker AND digest = :digest ORDER BY (SELECT min(e.seq) FROM sanctum_card_events e WHERE e.card_id = sanctum_cards.card_id) DESC";
    CARDS_ALLOWED = query "SELECT card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on FROM sanctum_cards WHERE athanor_id = :athanor_id AND state = 'settled' AND verdict IN ('allow_once', 'sign') ORDER BY seq";
    CARD_EVENTS_AFTER = query "SELECT e.seq, e.athanor_id, e.card_id, e.revision, e.state, e.verdict, e.deadline FROM sanctum_card_events e JOIN sanctum_cards c ON c.card_id = e.card_id WHERE e.athanor_id = :athanor_id AND e.seq > :seq AND (c.asked_of IS NULL OR c.asked_of = :through) AND (c.kept_from IS NULL OR c.kept_from IS NOT :through) ORDER BY e.seq LIMIT :most";
    LAST_CARD_SEQ = query "SELECT coalesce(max(last), 0) AS seq FROM sanctum_card_places";
    LAST_CARD_TOLD = query "SELECT coalesce(max(e.seq), :last) AS seq FROM sanctum_card_events e JOIN sanctum_cards c ON c.card_id = e.card_id WHERE e.seq > :last AND c.asked_of = :through";
    CARD_EVENTS_AT = query "SELECT count(*) AS count FROM sanctum_card_events WHERE seq = :seq";
    ADD_CARD_SEQ = insert sanctum_card_places (id, last);
    SET_CARD_SEQ = update sanctum_card_places set "last = :last" where "id = 1";
    ADD_CARD_EVENT = insert sanctum_card_events (seq, athanor_id, card_id, revision, state, verdict, deadline);
    ADD_CARD = insert sanctum_cards (card_id, athanor_id, kind, asker, number, digest, code, line, entry, stood, shown, thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, kept_from, put_away, answered_on);
    SET_CARD = update sanctum_cards set "code = :code, entry = :entry, shown = :shown, revision = :revision, state = :state, verdict = :verdict, deadline = :deadline, seq = :seq, put_away = :put_away, answered_on = :answered_on" where "card_id = :card_id";

    ANSWER = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE athanor_id = :athanor_id AND caller = :caller AND line = :line";
    ANSWER_NAMED = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE answer_id = :answer_id";
    ANSWERS_AFTER = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE athanor_id = :athanor_id AND answer_id > :after AND (until IS NULL OR until > :now) ORDER BY answer_id LIMIT :most";
    ANSWERS_ALOUD = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE athanor_id = :athanor_id AND caller = :caller AND kind = 'aloud' AND thread = :thread ORDER BY line";
    ANSWERS_OF_KIND = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE athanor_id = :athanor_id AND kind = :kind";
    ANSWERS_SIGNED_WITH = query "SELECT answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition FROM sanctum_answers WHERE entry = :entry AND definition IS NOT NULL ORDER BY named, line";
    DROP_ANSWERS_TO = delete sanctum_answers where "athanor_id = :athanor_id AND instr(caller, :tool) > 0";
    DROP_ANSWER = delete sanctum_answers where "athanor_id = :athanor_id AND caller = :caller AND line = :line";
    DROP_ANSWERS_OF = delete sanctum_answers where "athanor_id = :athanor_id AND definition = :definition";
    DROP_ANSWERS_SIGNED = delete sanctum_answers where "athanor_id = :athanor_id AND definition IS NOT NULL";
    DROP_ANSWERS_BY_ENTRY = delete sanctum_answers where "entry = :entry";
    DROP_ANSWERS_BEFORE = delete sanctum_answers
        where "(entry = :entry OR share IN (SELECT s.share_id FROM sanctum_shares s WHERE s.entry_id = :entry))
            AND bound IS NOT :bound";
    DROP_ANSWERS_BY_SHARE = delete sanctum_answers where "share = :share";
    ADD_ANSWER = insert sanctum_answers (answer_id, athanor_id, caller, line, kind, entry, share, thread, audience_rev, bound, named, about, until, definition);

    DISCLOSURES_TO = query "SELECT athanor_id, recipient, entry_id, revision, field, at FROM sanctum_disclosures WHERE recipient = :recipient ORDER BY entry_id, field";
    DISCLOSURES = query "SELECT athanor_id, recipient, entry_id, revision, field, at FROM sanctum_disclosures WHERE athanor_id = :athanor_id ORDER BY recipient, entry_id, field";
    DROP_DISCLOSURES = delete sanctum_disclosures where "athanor_id = :athanor_id AND recipient = :recipient";
    ADD_DISCLOSURE = insert sanctum_disclosures (athanor_id, recipient, entry_id, revision, field, at);


    // What a declared restore takes away, of a whole table at once.
    // What the snapshot knew of an account lets nobody in from elsewhere.
    RAISE_PEOPLE = update sanctum_people set "security_rev = security_rev + 1, unread = 1" where "1";
    RAISE_ATHANORS = update sanctum_athanors set "security_rev = security_rev + 1" where "1";
    RAISE_THREADS = update sanctum_shared_threads set "security_rev = security_rev + 1" where "1";
    RAISE_STANDINGS = update sanctum_standings set "security_rev = security_rev + 1" where "1";
    SUSPEND_STANDINGS = update sanctum_standings set "state = 'suspended', reason = 'restore'" where "state <> 'revoked'";
    // A first sign-in that nobody finished is no credential, and its name is free.
    DROP_ENTRIES_UNFINISHED = delete sanctum_vault_entries where "state = 'authorizing'";
    SUSPEND_ENTRIES = update sanctum_vault_entries set "state = 'suspended', grant_hash = NULL, grant_attempt = NULL, grant_asked = NULL, grant_expires_at = NULL" where "state <> 'revoked'";
    REVOKE_SHARES = update sanctum_shares set "state = 'revoked', revision = revision + 1" where "state = 'live'";
    DROP_ANSWERS = delete sanctum_answers where "1";
    DROP_CODES = update sanctum_channels set "code_hash = NULL, code_expires_at = NULL, code_tries = 0" where "code_hash IS NOT NULL";
    DROP_INVITATIONS = delete sanctum_door where "kind = 'invitation'";
    // The key that let one in stays with it: what takes that away takes its way
    // back, too. One that only waited to be let in waits on.
    SUSPEND_DEVICES = update sanctum_devices set "suspended = 1, state = 'removed', certificate = NULL, at = :at" where "state = 'admitted'";
    // One whose device its person removed before is out with that, and stays so.
    SUSPEND_LINK_PEERS = update sanctum_link_peers set "state = 'suspended'" where "device_kid IN (SELECT device_kid FROM sanctum_devices WHERE state = 'admitted')";
    // An installation that no device came through, and one of somebody the home
    // lets in no more.
    DROP_STALE_LINK_PEERS = delete sanctum_link_peers
        where "device_kid IS NULL OR person_id NOT IN (SELECT person_id FROM sanctum_people WHERE state = 'admitted')";
    DROP_LINK_PEERS_OF = delete sanctum_link_peers where "person_id = :person_id";
    DROP_LINK_PEERS_BY = delete sanctum_link_peers where "device_kid = :device_kid AND tunnel_key IS NOT :tunnel_key";
    SPEND_SETUP = update sanctum_setup set "spent_at = :spent_at" where "spent_at IS NULL";
    END_EVERY_SESSION = update sanctum_sessions set "ended = 1" where "ended = 0";

    SIGNED_IN_AT = query "SELECT DISTINCT address FROM sanctum_sessions WHERE ended = 0";
    END_SESSIONS_AT = update sanctum_sessions set "ended = 1" where "ended = 0 AND address = :address";

    DECISION = query "SELECT decision_id, person_id, place, actor, named, stream, scope, digest, idem, admitted, refusal, at, ended_at, came_to, read_scopes, more, card_id FROM sanctum_decisions WHERE decision_id = :decision_id";
    DECISION_OF = query "SELECT decision_id, person_id, place, actor, named, stream, scope, digest, idem, admitted, refusal, at, ended_at, came_to, read_scopes, more, card_id FROM sanctum_decisions WHERE person_id = :person_id AND idem = :idem AND digest IS NOT NULL";
    DECISIONS_BEFORE = query "SELECT decision_id, person_id, place, actor, named, stream, scope, digest, idem, admitted, refusal, at, ended_at, came_to, read_scopes, more, card_id FROM sanctum_decisions WHERE person_id = :person_id AND stream = 0 AND place < :before AND (:named IS NULL OR named = :named) AND (:admitted IS NULL OR admitted = :admitted) AND NOT EXISTS (SELECT 1 FROM sanctum_cards c WHERE c.card_id = sanctum_decisions.card_id AND c.asked_of IS NOT :through AND (c.state = 'open' OR (c.state = 'settled' AND c.verdict = 'sign')) AND c.deadline > :now) ORDER BY place DESC LIMIT :limit";
    DECISIONS_OVER = query "SELECT decision_id FROM sanctum_decisions WHERE at <= :before ORDER BY at, decision_id LIMIT :most";
    // Under a person's id their own, and under none the home's.
    LAST_PLACE = query "SELECT last AS decision_id FROM sanctum_decision_places WHERE person_id = :person_id";
    LAST_DECISION_TOLD = query "SELECT coalesce(max(d.place), :last) AS decision_id FROM sanctum_decisions d JOIN sanctum_cards c ON c.card_id = d.card_id WHERE d.person_id = :person_id AND d.place > :last AND c.asked_of = :through";
    DECISIONS_AT = query "SELECT count(*) AS count FROM sanctum_decisions WHERE person_id = :person_id AND place = :place";
    ADD_PLACE = insert sanctum_decision_places (person_id, last);
    SET_PLACE = update sanctum_decision_places set "last = :last" where "person_id = :person_id";
    ADD_DECISION = insert sanctum_decisions (decision_id, person_id, place, actor, named, stream, scope, digest, idem, admitted, refusal, at, ended_at, came_to, read_scopes, more, card_id);
    SET_DECISION = update sanctum_decisions set "digest = :digest, refusal = :refusal, ended_at = :ended_at, came_to = :came_to, read_scopes = :read_scopes" where "decision_id = :decision_id";
    DROP_DECISION = delete sanctum_decisions where "decision_id = :decision_id";

    SETUP = query "SELECT token_hash, spent_at, at FROM sanctum_setup WHERE id = 1";
    ADD_SETUP = insert sanctum_setup (id, token_hash, spent_at, at);
    SET_SETUP = update sanctum_setup set "token_hash = :token_hash, spent_at = :spent_at, at = :at" where "id = 1";

    WAYS = query "SELECT addresses, link, at FROM sanctum_ways WHERE id = 1";
    ADD_WAYS = insert sanctum_ways (id, addresses, link, at);
    SET_WAYS = update sanctum_ways set "addresses = :addresses, link = :link, at = :at" where "id = 1";
    LINK_PEER = query "SELECT tunnel_key, person_id, device_kid, state, was_let_in, at FROM sanctum_link_peers WHERE tunnel_key = :tunnel_key";
    LINK_PEERS_BY = query "SELECT tunnel_key, person_id, device_kid, state, was_let_in, at FROM sanctum_link_peers WHERE device_kid = :device_kid";
    LINK_PEERS_OF = query "SELECT tunnel_key, person_id, device_kid, state, was_let_in, at FROM sanctum_link_peers WHERE person_id = :person_id";
    ADD_LINK_PEER = insert sanctum_link_peers (tunnel_key, person_id, device_kid, state, was_let_in, at);
    SET_LINK_PEER = update sanctum_link_peers set "person_id = :person_id, device_kid = :device_kid, state = :state, was_let_in = :was_let_in, at = :at" where "tunnel_key = :tunnel_key";
    // The invitations that would let someone in now: each within its time,
    // and given by someone who administers the home still.
    INVITATIONS_OPEN = query "SELECT count(*) AS count FROM sanctum_door d JOIN sanctum_people p ON p.person_id = d.by_person WHERE d.kind = 'invitation' AND d.expires_at > :now AND p.state = 'admitted' AND p.administrator = 1 AND NOT (p.paused = 2 AND p.read_at = 0)";

    // Whoever may be seated, which is whoever the home lets in whose athanor
    // is live (`live::whose`), each with what it last read of their name.
    NAMED = query "SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_athanors a ON a.person_id = p.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.state = 'admitted' AND p.person_id = :person_id";
    NAMED_AFTER = query "SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_athanors a ON a.person_id = p.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.state = 'admitted' AND p.person_id > :after ORDER BY p.person_id LIMIT :most";
    // Everyone who may be seated and is called so, or by no name.
    PEOPLE_CALLED = query "SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_athanors a ON a.person_id = p.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.state = 'admitted' AND n.name IS :name ORDER BY p.person_id";
    // The same of one person, whether or not the home lets them in.
    NAME_READ = query "SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.person_id = :person_id";
    // How many people the home knows had a name as it last read theirs.
    NAMES_ALIKE = query "SELECT count(*) AS count FROM sanctum_names WHERE name = :name";
    // Who invited a person, while that one is of the home as everybody who is
    // named there is: let in, with an athanor that lives.
    INVITED_BY = query "SELECT b.person_id, b.account, n.name FROM sanctum_people p JOIN sanctum_people b ON b.person_id = p.invited_by AND b.state = 'admitted' JOIN sanctum_athanors a ON a.person_id = b.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = b.person_id WHERE p.person_id = :person_id";
    SET_INVITED_BY = update sanctum_people set "invited_by = :invited_by" where "person_id = :person_id";
    NAME_ANSWERED = query "SELECT count(*) AS count FROM sanctum_names WHERE person_id = :person_id AND read_at IS NOT NULL";
    // Whoever may be seated whose name is due: the home follows them at `now`
    // (`followed`), and the registry never answered of them, or
    // answered at `before` or earlier. Nobody else is told to the registry.
    // Whoever was asked of longest ago comes first, and before them whoever
    // never was. One of them is asked the same of at the moment of asking.
    NAMES_DUE = query concat!("SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_athanors a ON a.person_id = p.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.state = 'admitted' AND (n.read_at IS NULL OR n.read_at <= :before) AND ", followed!(), " ORDER BY coalesce(n.asked_at, -1), p.person_id LIMIT :most");
    NAME_DUE = query concat!("SELECT p.person_id, p.account, n.name FROM sanctum_people p JOIN sanctum_athanors a ON a.person_id = p.person_id AND a.state = 'live' LEFT JOIN sanctum_names n ON n.person_id = p.person_id WHERE p.state = 'admitted' AND p.person_id = :person_id AND (n.read_at IS NULL OR n.read_at <= :before) AND ", followed!());
    // What was read of someone without a name counts as never answered.
    AWAIT_NAME = update sanctum_names set "read_at = NULL" where "person_id = :person_id AND name IS NULL";
    ADD_NAME = insert sanctum_names (person_id, name, read_at, asked_at);
    SET_NAME = update sanctum_names set "name = :name, read_at = :asked_at, asked_at = :asked_at" where "person_id = :person_id";
    SET_NAME_ASKED = update sanctum_names set "asked_at = :asked_at" where "person_id = :person_id";

    SETTINGS = query "SELECT settings, revision FROM sanctum_settings WHERE id = 1";
    ADD_SETTINGS = insert sanctum_settings (id, settings, revision);
    SET_SETTINGS = update sanctum_settings set "settings = :settings, revision = :revision" where "id = 1";
}

/// A value on its way into a statement.
enum Bound {
    Null,
    Integer(i64),
    Text(String),
}

/// The values of one statement, each by its column's name.
struct Binds(Vec<(&'static str, Bound)>);

impl Binds {
    /// These values alone: a statement is bound what it names and no more.
    fn only(mut self, names: &[&str]) -> Self {
        self.0.retain(|(name, _)| names.contains(name));
        self
    }
}

impl Params for Binds {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>)) {
        for (name, value) in &self.0 {
            let value = match value {
                Bound::Null => Value::Null,
                Bound::Integer(value) => Value::Integer(*value),
                Bound::Text(text) => Value::Text(text),
            };
            bind(name, value);
        }
    }
}

fn text(value: impl ToString) -> Bound {
    Bound::Text(value.to_string())
}

/// A count or a time. None of them comes near the most a column holds.
fn number(value: u64) -> Bound {
    Bound::Integer(i64::try_from(value).unwrap_or(i64::MAX))
}

/// How many rows at most.
fn count(most: usize) -> Bound {
    number(most as u64)
}

fn flag(value: bool) -> Bound {
    Bound::Integer(i64::from(value))
}

fn maybe<T>(value: Option<T>, bound: impl FnOnce(T) -> Bound) -> Bound {
    value.map_or(Bound::Null, bound)
}

/// A row that is not what this release wrote.
const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

/// The columns of one row, read as what they hold.
struct Read<'a, 'r> {
    row: &'a Row<'r>,
    table: &'static str,
}

impl<'r> Read<'_, 'r> {
    fn text(&self, name: &str) -> Kept<&'r str> {
        self.row.text(name)
    }

    fn maybe_text(&self, name: &str) -> Kept<Option<&'r str>> {
        match self.row.get(name)? {
            Value::Null => Ok(None),
            Value::Text(text) => Ok(Some(text)),
            Value::Integer(_) | Value::Blob(_) => Err(corrupt(self.table)),
        }
    }

    fn number(&self, name: &str) -> Kept<u64> {
        u64::try_from(self.row.integer(name)?).map_err(|_| corrupt(self.table))
    }

    fn maybe_number(&self, name: &str) -> Kept<Option<u64>> {
        match self.row.get(name)? {
            Value::Null => Ok(None),
            Value::Integer(value) => u64::try_from(value)
                .map(Some)
                .map_err(|_| corrupt(self.table)),
            Value::Text(_) | Value::Blob(_) => Err(corrupt(self.table)),
        }
    }

    fn flag(&self, name: &str) -> Kept<bool> {
        Ok(self.row.integer(name)? != 0)
    }

    /// A column that holds what `parse` reads.
    fn parsed<T, E>(&self, name: &str, parse: impl FnOnce(&str) -> Result<T, E>) -> Kept<T> {
        parse(self.text(name)?).map_err(|_| corrupt(self.table))
    }

    fn maybe_parsed<T, E>(
        &self,
        name: &str,
        parse: impl FnOnce(&str) -> Result<T, E>,
    ) -> Kept<Option<T>> {
        let text = self.maybe_text(name)?;
        text.map(|text| parse(text).map_err(|_| corrupt(self.table)))
            .transpose()
    }
}

/// The one word `value` serializes to.
fn word(value: &impl Serialize) -> String {
    let written = serde_json::to_value(value).ok();
    let word = written.as_ref().and_then(|value| value.as_str());
    word.unwrap_or_default().to_owned()
}

fn from_word<T: DeserializeOwned>(text: &str) -> Result<T, serde_json::Error> {
    serde_json::from_value(serde_json::Value::String(text.to_owned()))
}

const fn ingress_word(ingress: Ingress) -> &'static str {
    match ingress {
        Ingress::Loopback => "loopback",
        Ingress::Proxy => "proxy",
        Ingress::Tunnel => "tunnel",
        Ingress::HomeSocket => "home_socket",
    }
}

fn ingress_of(text: &str) -> Result<Ingress, ()> {
    match text {
        "loopback" => Ok(Ingress::Loopback),
        "proxy" => Ok(Ingress::Proxy),
        "tunnel" => Ok(Ingress::Tunnel),
        "home_socket" => Ok(Ingress::HomeSocket),
        _ => Err(()),
    }
}

const fn standing_kind_word(kind: StandingKind) -> &'static str {
    match kind {
        StandingKind::Channel => "channel",
        StandingKind::Schedule => "schedule",
        StandingKind::Webhook => "webhook",
        StandingKind::Feed => "feed",
    }
}

const fn athanor_state_word(state: AthanorState) -> &'static str {
    match state {
        AthanorState::Live => "live",
        AthanorState::Archived => "archived",
        AthanorState::Purging => "purging",
    }
}

fn athanor_state_of(text: &str) -> Result<AthanorState, ()> {
    match text {
        "live" => Ok(AthanorState::Live),
        "archived" => Ok(AthanorState::Archived),
        "purging" => Ok(AthanorState::Purging),
        _ => Err(()),
    }
}

const fn thread_state_word(state: ThreadState) -> &'static str {
    match state {
        ThreadState::Open => "open",
        ThreadState::Closed => "closed",
        ThreadState::Purging => "purging",
    }
}

fn thread_state_of(text: &str) -> Result<ThreadState, ()> {
    match text {
        "open" => Ok(ThreadState::Open),
        "closed" => Ok(ThreadState::Closed),
        "purging" => Ok(ThreadState::Purging),
        _ => Err(()),
    }
}

/// Two people as a pair names them: the lesser id first.
pub(crate) fn paired(one: PersonId, other: PersonId) -> (PersonId, PersonId) {
    if one.to_string() <= other.to_string() {
        (one, other)
    } else {
        (other, one)
    }
}

/// The two a pair is of, as its row names them: the lesser id first.
fn pair_word((one, other): (PersonId, PersonId)) -> String {
    format!("{one} {other}")
}

fn pair_of(text: &str) -> Result<(PersonId, PersonId), ()> {
    let (one, other) = text.split_once(' ').ok_or(())?;
    let one = PersonId::parse(one).map_err(drop)?;
    let other = PersonId::parse(other).map_err(drop)?;
    Ok((one, other))
}

const fn device_state_word(state: DeviceState) -> &'static str {
    match state {
        DeviceState::Waiting => "waiting",
        DeviceState::Admitted => "admitted",
        DeviceState::Removed => "removed",
    }
}

fn device_state_of(text: &str) -> Result<DeviceState, ()> {
    match text {
        "waiting" => Ok(DeviceState::Waiting),
        "admitted" => Ok(DeviceState::Admitted),
        "removed" => Ok(DeviceState::Removed),
        _ => Err(()),
    }
}

const fn entry_state_word(state: EntryState) -> &'static str {
    match state {
        EntryState::Live => "live",
        EntryState::Suspended => "suspended",
        EntryState::Revoked => "revoked",
        EntryState::Authorizing => "authorizing",
    }
}

fn entry_state_of(text: &str) -> Result<EntryState, ()> {
    match text {
        "live" => Ok(EntryState::Live),
        "suspended" => Ok(EntryState::Suspended),
        "revoked" => Ok(EntryState::Revoked),
        "authorizing" => Ok(EntryState::Authorizing),
        _ => Err(()),
    }
}

/// The caller a standing answer is for, as its row names it: an answer to
/// any caller names none.
const ANY_CALLER: &str = "any";

const fn card_kind_word(kind: CardKind) -> &'static str {
    match kind {
        CardKind::Line => "line",
        CardKind::Ask => "ask",
        CardKind::Fresh => "fresh_confirmation",
        CardKind::News => "news",
    }
}

fn card_kind_of(text: &str) -> Result<CardKind, ()> {
    match text {
        "line" => Ok(CardKind::Line),
        "ask" => Ok(CardKind::Ask),
        "fresh_confirmation" => Ok(CardKind::Fresh),
        "news" => Ok(CardKind::News),
        _ => Err(()),
    }
}

const fn card_state_word(state: CardState) -> &'static str {
    match state {
        CardState::Open => "open",
        CardState::Left => "left",
        CardState::Settled => "settled",
        CardState::Spent => "spent",
        CardState::Expired => "expired",
        CardState::Withdrawn => "withdrawn",
    }
}

fn card_state_of(text: &str) -> Result<CardState, ()> {
    match text {
        "open" => Ok(CardState::Open),
        "left" => Ok(CardState::Left),
        "settled" => Ok(CardState::Settled),
        "spent" => Ok(CardState::Spent),
        "expired" => Ok(CardState::Expired),
        "withdrawn" => Ok(CardState::Withdrawn),
        _ => Err(()),
    }
}

impl Record for PersonRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_people",
        };
        Ok(Self {
            id: read.parsed("person_id", PersonId::parse)?,
            account: read.text("account")?.to_owned(),
            administrator: read.flag("administrator")?,
            admitted: read.text("state")? == "admitted",
            rev: read.number("security_rev")?,
            log: read.text("account_log")?.to_owned(),
            read_at: read.number("read_at")?,
            paused: Paused::of(read.number("paused")?).ok_or(corrupt(read.table))?,
            closed_after: read.maybe_number("closed_after")?.map(Seq),
            unread: read.flag("unread")?,
        })
    }
}

fn person(row: &PersonRow) -> Binds {
    let state = if row.admitted { "admitted" } else { "denied" };
    Binds(vec![
        ("person_id", text(row.id)),
        ("account", text(&row.account)),
        ("administrator", flag(row.administrator)),
        ("state", text(state)),
        ("security_rev", number(row.rev)),
        ("account_log", text(&row.log)),
        ("read_at", number(row.read_at)),
        ("paused", number(row.paused.number())),
        (
            "closed_after",
            maybe(row.closed_after, |Seq(at)| number(at)),
        ),
        ("unread", flag(row.unread)),
    ])
}

impl Record for AthanorRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_athanors",
        };
        Ok(Self {
            id: read.parsed("athanor_id", AthanorId::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            name: read.text("name")?.to_owned(),
            state: read.parsed("state", athanor_state_of)?,
            rev: read.number("security_rev")?,
            archived_at: read.maybe_number("archived_at")?,
        })
    }
}

impl Record for SessionRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_sessions",
        };
        Ok(Self {
            id: read.parsed("session_id", SessionId::parse)?,
            token: read.parsed("token_hash", Digest::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            address: read.text("address")?.to_owned(),
            signer: read.parsed("signing_kid", Digest::parse)?,
            ingress: read.parsed("ingress", ingress_of)?,
            device: read.maybe_parsed("device_kid", Digest::parse)?,
            opened_at: read.number("opened_at")?,
            expires_at: read.number("expires_at")?,
            ended: read.flag("ended")?,
        })
    }
}

impl Record for StandingRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_standings",
        };
        let reason = read.maybe_text("reason")?.unwrap_or_default();
        let state = match read.text("state")? {
            "active" => StandingState::Active,
            "suspended" => StandingState::Suspended(reason.to_owned()),
            "revoked" => StandingState::Revoked,
            _ => return Err(corrupt(read.table)),
        };
        Ok(Self {
            id: read.parsed("standing_id", StandingId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            kind: read.parsed("kind", from_word)?,
            state,
            signing: read.maybe_parsed("signing_entry", EntryId::parse)?,
            rev: read.number("security_rev")?,
            made_at: read.number("made_at")?,
        })
    }
}

fn athanor(row: &AthanorRow) -> Binds {
    Binds(vec![
        ("athanor_id", text(row.id)),
        ("person_id", text(row.person)),
        ("name", text(&row.name)),
        ("state", text(athanor_state_word(row.state))),
        ("security_rev", number(row.rev)),
        ("archived_at", maybe(row.archived_at, number)),
    ])
}

fn standing(row: &StandingRow) -> Binds {
    let reason = match &row.state {
        StandingState::Suspended(reason) => Some(reason),
        StandingState::Active | StandingState::Revoked => None,
    };
    Binds(vec![
        ("standing_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("kind", text(standing_kind_word(row.kind))),
        ("state", text(row.state.word())),
        ("reason", maybe(reason, text)),
        ("signing_entry", maybe(row.signing, text)),
        ("security_rev", number(row.rev)),
        ("made_at", number(row.made_at)),
    ])
}

impl Record for ChannelRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_channels",
        };
        let label = read.maybe_text("label")?.map(str::to_owned);
        let token = read.maybe_parsed("token_hash", Digest::parse)?;
        let by = match label.zip(token) {
            Some((label, hash)) => Carried::Token { label, hash },
            None => Carried::Bridge(bridged(&read)?),
        };
        Ok(Self {
            standing: read.parsed("standing_id", StandingId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            allow_once: read.flag("allow_once")?,
            by,
        })
    }
}

fn bridged(read: &Read<'_, '_>) -> Kept<Bridged> {
    let hash = read.maybe_parsed("code_hash", Digest::parse)?;
    let expires_at = read.maybe_number("code_expires_at")?;
    let tries = u32::try_from(read.number("code_tries")?).map_err(|_| corrupt(read.table))?;
    let code = hash.zip(expires_at).map(|(hash, expires_at)| PendingCode {
        hash,
        expires_at,
        tries,
    });
    Ok(Bridged {
        platform: read.parsed("platform", |word| Platform::of(word).ok_or(()))?,
        bot: read.parsed("bot", EntryId::parse)?,
        opener: read.maybe_parsed("opener", EntryId::parse)?,
        verify: read.maybe_parsed("verify_hash", Digest::parse)?,
        chat: read.maybe_text("chat")?.map(str::to_owned),
        user: read.maybe_text("external_user")?.map(str::to_owned),
        paired_by: read.maybe_text("paired_by")?.map(str::to_owned),
        code,
    })
}

fn channel(row: &ChannelRow) -> Binds {
    let (bridged, token) = match &row.by {
        Carried::Bridge(bridged) => (Some(bridged), None),
        Carried::Token { label, hash } => (None, Some((label, hash))),
    };
    let code = bridged.and_then(|it| it.code.as_ref());
    let said = |of: fn(&Bridged) -> &Option<String>| {
        let said = bridged.and_then(|bridged| of(bridged).as_ref());
        maybe(said, text)
    };
    Binds(vec![
        ("standing_id", text(row.standing)),
        ("athanor_id", text(row.athanor)),
        (
            "platform",
            maybe(bridged.map(|it| it.platform.word()), text),
        ),
        ("bot", maybe(bridged.map(|it| it.bot), text)),
        ("opener", maybe(bridged.and_then(|it| it.opener), text)),
        ("verify_hash", maybe(bridged.and_then(|it| it.verify), text)),
        ("chat", said(|it| &it.chat)),
        ("external_user", said(|it| &it.user)),
        ("paired_by", said(|it| &it.paired_by)),
        ("allow_once", flag(row.allow_once)),
        ("code_hash", maybe(code.map(|code| code.hash), text)),
        (
            "code_expires_at",
            maybe(code.map(|code| code.expires_at), number),
        ),
        (
            "code_tries",
            number(code.map_or(0, |code| u64::from(code.tries))),
        ),
        ("label", maybe(token.map(|(label, _)| label), text)),
        ("token_hash", maybe(token.map(|(_, hash)| hash), text)),
    ])
}

impl Record for EntryRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_vault_entries",
        };
        Ok(Self {
            id: read.parsed("entry_id", EntryId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            name: read.text("name")?.to_owned(),
            kind: read.parsed("kind", from_word)?,
            provider: read.maybe_text("provider")?.map(str::to_owned),
            destination: read.parsed("destination", |text| serde_json::from_str(text))?,
            placement: read.maybe_parsed("placement", Placement::parse)?,
            disclosable: read.flag("disclosable")?,
            preferred: read.flag("preferred")?,
            state: read.parsed("state", entry_state_of)?,
            revision: read.number("revision")?,
            entered: read.number("entered")?,
            oauth: read.maybe_parsed("oauth", |text| serde_json::from_str(text))?,
            sign_in_url: read.maybe_text("sign_in_url")?.map(str::to_owned),
            scopes: read
                .maybe_parsed("scopes", |text| serde_json::from_str(text))?
                .unwrap_or_default(),
            expires_at: read.maybe_number("expires_at")?,
            grant: grant(&read)?,
        })
    }
}

/// The grant an entry's row says waits. All four of its columns hold
/// something, or none does.
fn grant(read: &Read<'_, '_>) -> Kept<Option<PendingGrant>> {
    let hash = read.maybe_parsed("grant_hash", Digest::parse)?;
    let attempt = read.maybe_text("grant_attempt")?;
    let asked = read.maybe_parsed("grant_asked", |text| serde_json::from_str(text))?;
    let expires_at = read.maybe_number("grant_expires_at")?;
    match (hash, attempt, asked, expires_at) {
        (None, None, None, None) => Ok(None),
        (Some(hash), Some(attempt), Some(asked), Some(expires_at)) => Ok(Some(PendingGrant {
            hash,
            attempt: Envelope(attempt.to_owned()),
            asked,
            expires_at,
        })),
        _ => Err(corrupt(read.table)),
    }
}

fn entry(row: &EntryRow) -> Kept<Binds> {
    let written = |it: Result<String, serde_json::Error>| it.map_err(|_| StoreError::Internal);
    let destination = written(serde_json::to_string(&row.destination))?;
    let maybe_written = |it: Option<Result<String, serde_json::Error>>| {
        it.transpose().map_err(|_| StoreError::Internal)
    };
    let oauth = maybe_written(row.oauth.as_ref().map(serde_json::to_string))?;
    let scopes = (!row.scopes.is_empty()).then(|| serde_json::to_string(&row.scopes));
    let scopes = maybe_written(scopes)?;
    let grant = row.grant.as_ref();
    let asked = maybe_written(grant.map(|it| serde_json::to_string(&it.asked)))?;
    Ok(Binds(vec![
        ("entry_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("name", text(&row.name)),
        ("kind", text(word(&row.kind))),
        ("provider", maybe(row.provider.as_ref(), text)),
        ("destination", text(destination)),
        ("placement", maybe(row.placement.as_ref(), text)),
        ("disclosable", flag(row.disclosable)),
        ("preferred", flag(row.preferred)),
        ("state", text(entry_state_word(row.state))),
        ("revision", number(row.revision)),
        ("entered", number(row.entered)),
        ("oauth", maybe(oauth, text)),
        ("sign_in_url", maybe(row.sign_in_url.as_ref(), text)),
        ("scopes", maybe(scopes, text)),
        ("expires_at", maybe(row.expires_at, number)),
        ("grant_hash", maybe(grant.map(|it| it.hash), text)),
        ("grant_attempt", maybe(grant.map(|it| &it.attempt.0), text)),
        ("grant_asked", maybe(asked, text)),
        (
            "grant_expires_at",
            maybe(grant.map(|it| it.expires_at), number),
        ),
    ]))
}

/// An envelope, with what it was sealed for.
struct Sealed(Held);

impl Record for Sealed {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_vault_envelopes",
        };
        Ok(Self(Held {
            binding: read.parsed("binding", |text| serde_json::from_str(text))?,
            envelope: Envelope(read.text("sealed")?.to_owned()),
        }))
    }
}

/// Which credential and which revision of it an envelope is of.
struct SealedAt {
    entry: EntryId,
    revision: u64,
}

impl Record for SealedAt {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_vault_envelopes",
        };
        Ok(Self {
            entry: read.parsed("entry_id", EntryId::parse)?,
            revision: read.number("revision")?,
        })
    }
}

impl Record for CardRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_cards",
        };
        Ok(Self {
            id: read.parsed("card_id", CardId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            kind: read.parsed("kind", card_kind_of)?,
            asker: read.text("asker")?.to_owned(),
            number: read.maybe_number("number")?,
            digest: read.parsed("digest", Digest::parse)?,
            code: read.parsed("code", asking_of)?,
            line: read.maybe_text("line")?.map(str::to_owned),
            entry: read.maybe_parsed("entry", EntryId::parse)?,
            stood: read.maybe_parsed("stood", Digest::parse)?,
            shown: read.text("shown")?.to_owned(),
            thread: read.maybe_parsed("thread", SharedThreadId::parse)?,
            audience_rev: read.maybe_number("audience_rev")?,
            revision: read.number("revision")?,
            state: read.parsed("state", card_state_of)?,
            verdict: read.maybe_parsed("verdict", from_word::<Verdict>)?,
            deadline: read.maybe_number("deadline")?,
            seq: read.number("seq")?,
            asked_of: read.maybe_parsed("asked_of", |it| Through::parse(it).ok_or(()))?,
            kept_from: read.maybe_parsed("kept_from", |it| Through::parse(it).ok_or(()))?,
            put_away: read.parsed("put_away", |it| {
                let places = it.split_whitespace().map(Through::parse);
                places.collect::<Option<_>>().ok_or(())
            })?,
            answered_on: read.maybe_parsed("answered_on", |it| serde_json::from_str(it))?,
        })
    }
}

/// What asked a card, as its row keeps it: each version by its manifest and the tool
/// it is, if it is one.
fn asking(code: &[Asking]) -> String {
    let of = |it: &Asking| {
        let tool = it.tool.map(|tool| tool.to_string());
        format!("{}/{}", it.manifest, tool.unwrap_or_default())
    };
    code.iter().map(of).collect::<Vec<_>>().join(" ")
}

fn asking_of(text: &str) -> Result<Vec<Asking>, ()> {
    let of = |it: &str| {
        let (manifest, tool) = it.split_once('/')?;
        let tool = (!tool.is_empty()).then(|| Digest::parse(tool));
        Some(Asking {
            manifest: Digest::parse(manifest).ok()?,
            tool: tool.transpose().ok()?,
        })
    };
    text.split_whitespace()
        .map(of)
        .collect::<Option<_>>()
        .ok_or(())
}

/// Whom an answer is to, or any caller.
fn called_by(caller: Option<&Grantee>) -> Bound {
    caller.map_or_else(|| text(ANY_CALLER), text)
}

/// What is kept as JSON in a column of its own.
fn kept_as(value: &impl serde::Serialize) -> String {
    serde_json::to_string(value).unwrap_or_default()
}

fn spaced(places: &[Through]) -> String {
    let places: Vec<_> = places.iter().map(Through::to_string).collect();
    places.join(" ")
}

fn card(row: &CardRow) -> Binds {
    Binds(vec![
        ("card_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("kind", text(card_kind_word(row.kind))),
        ("asker", text(&row.asker)),
        ("number", maybe(row.number, number)),
        ("digest", text(row.digest)),
        ("code", text(asking(&row.code))),
        ("line", maybe(row.line.as_ref(), text)),
        ("entry", maybe(row.entry, text)),
        ("stood", maybe(row.stood, text)),
        ("shown", text(&row.shown)),
        ("thread", maybe(row.thread, text)),
        ("audience_rev", maybe(row.audience_rev, number)),
        ("revision", number(row.revision)),
        ("state", text(card_state_word(row.state))),
        ("verdict", maybe(row.verdict.as_ref().map(word), text)),
        ("deadline", maybe(row.deadline, number)),
        ("seq", number(row.seq)),
        ("asked_of", maybe(row.asked_of, text)),
        ("kept_from", maybe(row.kept_from, text)),
        ("put_away", text(spaced(&row.put_away))),
        (
            "answered_on",
            maybe(row.answered_on.as_ref().map(kept_as), text),
        ),
    ])
}

impl Record for CardEvent {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_card_events",
        };
        Ok(Self {
            seq: read.number("seq")?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            card: read.parsed("card_id", CardId::parse)?,
            revision: read.number("revision")?,
            state: read.parsed("state", card_state_of)?,
            verdict: read.maybe_parsed("verdict", from_word::<Verdict>)?,
            deadline: read.maybe_number("deadline")?,
        })
    }
}

impl Record for AnswerRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_answers",
        };
        let caller = match read.text("caller")? {
            ANY_CALLER => None,
            caller => Some(Grantee::parse(caller).ok_or_else(|| corrupt(read.table))?),
        };
        Ok(Self {
            id: read.text("answer_id")?.to_owned(),
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            caller,
            line: read.text("line")?.to_owned(),
            kind: read.text("kind")?.to_owned(),
            entry: read.maybe_parsed("entry", EntryId::parse)?,
            share: read.maybe_parsed("share", ShareId::parse)?,
            thread: read.maybe_parsed("thread", SharedThreadId::parse)?,
            audience_rev: read.maybe_number("audience_rev")?,
            bound: read.maybe_parsed("bound", Digest::parse)?,
            named: read.text("named")?.to_owned(),
            about: read.text("about")?.to_owned(),
            until: read.maybe_number("until")?,
            definition: read.maybe_text("definition")?.map(str::to_owned),
        })
    }
}

impl Record for DecisionRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_decisions",
        };
        Ok(Self {
            id: read.number("decision_id")?,
            person: read.parsed("person_id", PersonId::parse)?,
            place: read.number("place")?,
            actor: read.maybe_text("actor")?.map(str::to_owned),
            named: read.text("named")?.to_owned(),
            stream: read.flag("stream")?,
            scope: read.maybe_text("scope")?.map(str::to_owned),
            digest: read.maybe_parsed("digest", Digest::parse)?,
            idem: read.maybe_text("idem")?.map(str::to_owned),
            admitted: read.flag("admitted")?,
            refusal: read.maybe_text("refusal")?.map(str::to_owned),
            at: read.number("at")?,
            ended_at: read.maybe_number("ended_at")?,
            came_to: read.maybe_parsed("came_to", |it| CameTo::parse(it).ok_or(()))?,
            read_scopes: read.maybe_text("read_scopes")?.map(str::to_owned),
            more: read.number("more")?,
            card: read.maybe_parsed("card_id", CardId::parse)?,
        })
    }
}

/// How far apart the places are of what a person is told wherever they are.
pub(crate) const APART: u64 = 1 << 20;

/// How far at most what one device or session alone is told is from the last
/// that it was told before.
const BESIDE: u64 = 1 << 12;

/// The next place after `last` of what everyone of a person's is told.
fn place_after(last: u64) -> u64 {
    (last / APART + 1) * APART
}

/// The next place of what one device or session alone is told, after the last
/// that it was `told`. It is none of those that everyone is told, so that nobody
/// else finds one left out. And it goes on from there whatever another was told
/// meanwhile, so that whoever compares two of their own learns of none between.
/// A place is one change's alone, and the rows of two who are told something
/// alone lie beside each other: so the step is drawn, and drawn again where
/// somebody has that place.
fn place_alone(told: u64, is_taken: impl Fn(u64) -> Kept<bool>) -> Kept<u64> {
    loop {
        let drawn = entropy::bytes().map_err(|_| StoreError::Internal)?;
        let place = told + 1 + u64::from(u16::from_le_bytes(drawn)) % BESIDE;
        if !place.is_multiple_of(APART) && !is_taken(place)? {
            return Ok(place);
        }
    }
}

/// Whose number it is: the home's own is nobody's.
fn place_of(person: Option<PersonId>) -> Bound {
    text(person.map_or_else(String::new, |person| person.to_string()))
}

fn decision(row: &DecisionRow) -> Binds {
    Binds(vec![
        ("decision_id", number(row.id)),
        ("person_id", text(row.person)),
        ("place", number(row.place)),
        ("actor", maybe(row.actor.as_ref(), text)),
        ("named", text(&row.named)),
        ("stream", flag(row.stream)),
        ("scope", maybe(row.scope.as_ref(), text)),
        ("digest", maybe(row.digest, text)),
        ("idem", maybe(row.idem.as_ref(), text)),
        ("admitted", flag(row.admitted)),
        ("refusal", maybe(row.refusal.as_ref(), text)),
        ("at", number(row.at)),
        ("ended_at", maybe(row.ended_at, number)),
        ("came_to", maybe(row.came_to, |it| text(it.as_str()))),
        ("read_scopes", maybe(row.read_scopes.as_ref(), text)),
        ("more", number(row.more)),
        ("card_id", maybe(row.card, text)),
    ])
}

/// One number a query answers under `name`.
/// What a standing answer is found by.
fn answer_key(row: &AnswerRow) -> Vec<(&'static str, Bound)> {
    vec![
        ("athanor_id", text(row.athanor)),
        ("caller", called_by(row.caller.as_ref())),
        ("line", text(&row.line)),
    ]
}

impl Record for SharedThreadRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_shared_threads",
        };
        let kind = match read.text("kind")? {
            "group" => ThreadKind::Group,
            "pair" => ThreadKind::Pair,
            _ => return Err(corrupt(read.table)),
        };
        Ok(Self {
            id: read.parsed("shared_thread_id", SharedThreadId::parse)?,
            kind,
            title: read.text("title")?.to_owned(),
            pair_of: read.maybe_parsed("pair_of", pair_of)?,
            creator: read.parsed("creator", PersonId::parse)?,
            state: read.parsed("state", thread_state_of)?,
            audience_rev: read.number("audience_rev")?,
            rev: read.number("security_rev")?,
            closed_at: read.maybe_number("closed_at")?,
            made_under: read.maybe_text("made_under")?.map(str::to_owned),
        })
    }
}

fn thread(row: &SharedThreadRow) -> Binds {
    let kind = match row.kind {
        ThreadKind::Group => "group",
        ThreadKind::Pair => "pair",
    };
    Binds(vec![
        ("shared_thread_id", text(row.id)),
        ("kind", text(kind)),
        ("title", text(&row.title)),
        ("pair_of", maybe(row.pair_of.map(pair_word), text)),
        ("creator", text(row.creator)),
        ("state", text(thread_state_word(row.state))),
        ("audience_rev", number(row.audience_rev)),
        ("security_rev", number(row.rev)),
        ("closed_at", maybe(row.closed_at, number)),
        ("made_under", maybe(row.made_under.as_ref(), text)),
    ])
}

impl Record for SeatRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_seats",
        };
        Ok(Self {
            thread: read.parsed("shared_thread_id", SharedThreadId::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            aqua_listens: read.flag("aqua_listens")?,
            archived: read.flag("archived")?,
            seated_at: read.number("seated_at")?,
            since: read.number("since")?,
        })
    }
}

fn seat(row: &SeatRow) -> Binds {
    Binds(vec![
        ("shared_thread_id", text(row.thread)),
        ("person_id", text(row.person)),
        ("aqua_listens", flag(row.aqua_listens)),
        ("archived", flag(row.archived)),
        ("seated_at", number(row.seated_at)),
        ("since", number(row.since)),
    ])
}

impl Record for DoorRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_door",
        };
        let door = match read.text("kind")? {
            "allow" => Door::Allow,
            "deny" => Door::Deny,
            "invitation" => Door::Invitation {
                token: read.parsed("token_hash", Digest::parse)?,
                label: read.text("label")?.to_owned(),
                expires_at: read.number("expires_at")?,
            },
            _ => return Err(corrupt(read.table)),
        };
        Ok(Self {
            id: read.text("door_id")?.to_owned(),
            door,
            by: read.parsed("by_person", PersonId::parse)?,
            at: read.number("at")?,
        })
    }
}

fn door(row: &DoorRow) -> Binds {
    let (kind, token, label, expires_at) = match &row.door {
        Door::Allow => ("allow", None, None, None),
        Door::Deny => ("deny", None, None, None),
        Door::Invitation {
            token,
            label,
            expires_at,
        } => ("invitation", Some(*token), Some(label), Some(*expires_at)),
    };
    Binds(vec![
        ("door_id", text(&row.id)),
        ("kind", text(kind)),
        ("token_hash", maybe(token, text)),
        ("label", maybe(label, text)),
        ("expires_at", maybe(expires_at, number)),
        ("by_person", text(row.by)),
        ("at", number(row.at)),
    ])
}

impl Record for DeviceRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_devices",
        };
        Ok(Self {
            kid: read.parsed("device_kid", Digest::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            name: read.text("name")?.to_owned(),
            calls_itself: read.maybe_text("calls_itself")?.map(str::to_owned),
            certificate: read.maybe_text("certificate")?.map(str::to_owned),
            signer: read.maybe_parsed("signing_kid", Digest::parse)?,
            state: read.parsed("state", device_state_of)?,
            suspended: read.flag("suspended")?,
            at: read.number("at")?,
            here_at: read.number("here_at")?,
            ended_by: read.maybe_parsed("ended_by", |it| serde_json::from_str(it))?,
        })
    }
}

fn device(row: &DeviceRow) -> Binds {
    Binds(vec![
        ("device_kid", text(row.kid)),
        ("person_id", text(row.person)),
        ("name", text(&row.name)),
        ("calls_itself", maybe(row.calls_itself.as_ref(), text)),
        ("certificate", maybe(row.certificate.as_ref(), text)),
        ("signing_kid", maybe(row.signer, text)),
        ("state", text(device_state_word(row.state))),
        ("suspended", flag(row.suspended)),
        ("at", number(row.at)),
        ("here_at", number(row.here_at)),
        ("ended_by", maybe(row.ended_by.as_ref().map(kept_as), text)),
    ])
}

impl Record for SetupRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_setup",
        };
        Ok(Self {
            token: read.parsed("token_hash", Digest::parse)?,
            spent_at: read.maybe_number("spent_at")?,
            at: read.number("at")?,
        })
    }
}

/// What the one row of the ways says.
struct WaysRow(Ways);

impl Record for WaysRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_ways",
        };
        let addresses = |text: &str| {
            let all: Vec<String> = serde_json::from_str(text).map_err(drop)?;
            let all = all.iter().map(|it| Home::parse(it).ok_or(()));
            all.collect::<Result<Vec<_>, ()>>()
        };
        Ok(Self(Ways {
            at: read.number("at")?,
            addresses: read.parsed("addresses", addresses)?,
            link: read.maybe_parsed("link", PlainLink::parse)?,
        }))
    }
}

impl Record for NamedRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_names",
        };
        Ok(Self {
            person: read.parsed("person_id", PersonId::parse)?,
            account: read.text("account")?.to_owned(),
            name: read.maybe_parsed("name", |text| Name::parse(text).ok_or(()))?,
        })
    }
}

impl Record for LinkPeerRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_link_peers",
        };
        let suspended = match read.text("state")? {
            "standing" => false,
            "suspended" => true,
            _ => return Err(corrupt(read.table)),
        };
        Ok(Self {
            key: read.parsed("tunnel_key", |text| PeerKey::parse(text).ok_or(()))?,
            person: read.parsed("person_id", PersonId::parse)?,
            device: read.maybe_parsed("device_kid", Digest::parse)?,
            suspended,
            was_let_in: read.flag("was_let_in")?,
            at: read.number("at")?,
        })
    }
}

fn link_peer(row: &LinkPeerRow) -> Binds {
    let state = if row.suspended {
        "suspended"
    } else {
        "standing"
    };
    Binds(vec![
        ("tunnel_key", text(row.key)),
        ("person_id", text(row.person)),
        ("device_kid", maybe(row.device, text)),
        ("state", text(state)),
        ("was_let_in", flag(row.was_let_in)),
        ("at", number(row.at)),
    ])
}

impl Record for ShareRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_shares",
        };
        let unread = |()| corrupt(read.table);
        let with = read.maybe_text("audience")?;
        let audience = match (read.text("audience_kind")?, with) {
            ("person", Some(person)) => {
                Audience::Person(PersonId::parse(person).map_err(|_| unread(()))?)
            }
            ("thread", Some(thread)) => {
                Audience::Thread(SharedThreadId::parse(thread).map_err(|_| unread(()))?)
            }
            ("everyone", None) => Audience::Everyone,
            _ => return Err(unread(())),
        };
        Ok(Self {
            id: read.parsed("share_id", ShareId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            entry: read.parsed("entry_id", EntryId::parse)?,
            audience,
            cap_each: read.maybe_number("cap_each")?,
            cap_all: read.maybe_number("cap_all")?,
            live: read.text("state")? == "live",
            made_at: read.number("made_at")?,
            revision: read.number("revision")?,
        })
    }
}

fn share(row: &ShareRow) -> Binds {
    let (audience_kind, audience) = match row.audience {
        Audience::Person(person) => ("person", Some(person.to_string())),
        Audience::Thread(thread) => ("thread", Some(thread.to_string())),
        Audience::Everyone => ("everyone", None),
    };
    Binds(vec![
        ("share_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("entry_id", text(row.entry)),
        ("audience_kind", text(audience_kind)),
        ("audience", maybe(audience, text)),
        ("cap_each", maybe(row.cap_each, number)),
        ("cap_all", maybe(row.cap_all, number)),
        ("state", text(if row.live { "live" } else { "revoked" })),
        ("made_at", number(row.made_at)),
        ("revision", number(row.revision)),
    ])
}

impl Record for ShareUse {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_share_uses",
        };
        Ok(Self {
            share: read.parsed("share_id", ShareId::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            day: read.number("day")?,
            uses: read.number("uses")?,
        })
    }
}

impl Record for DisclosureRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_disclosures",
        };
        Ok(Self {
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            recipient: read.text("recipient")?.to_owned(),
            entry: read.parsed("entry_id", EntryId::parse)?,
            revision: read.number("revision")?,
            field: read.text("field")?.to_owned(),
            at: read.number("at")?,
        })
    }
}

impl Record for SettingsRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_settings",
        };
        Ok(Self {
            settings: read.text("settings")?.to_owned(),
            revision: read.number("revision")?,
        })
    }
}

/// An address that somebody signed in at.
struct SignedInAt(String);

impl Record for SignedInAt {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_sessions",
        };
        Ok(Self(read.text("address")?.to_owned()))
    }
}

struct Counted<const NAME: usize>(u64);

const COUNT: usize = 0;
const SEQ: usize = 1;
const DECISION_ID: usize = 2;
const DEADLINE: usize = 3;

impl<const NAME: usize> Record for Counted<NAME> {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let name = ["count", "seq", "decision_id", "deadline"][NAME];
        u64::try_from(row.integer(name)?)
            .map(Self)
            .map_err(|_| StoreError::Internal)
    }
}

/// Sanctum's rows as one transaction sees them: every statement that
/// reads.
pub(crate) struct Rows<'t, 'x>(SecurityRead<'t, 'x>);

/// The same rows in the writer's transaction: every statement that reads,
/// and every one that writes.
pub(crate) struct RowsMut<'t, 'x> {
    read: Rows<'t, 'x>,
    tx: SecurityTx<'t, 'x>,
}

impl<'t, 'x> Rows<'t, 'x> {
    pub(crate) fn of(rows: SecurityRead<'t, 'x>) -> Self {
        Self(rows)
    }
}

impl<'t, 'x> RowsMut<'t, 'x> {
    pub(crate) fn of(rows: SecurityTx<'t, 'x>) -> Self {
        Self {
            read: Rows(rows.read()),
            tx: rows,
        }
    }
}

/// What the writer's transaction reads is what any reads.
impl<'t, 'x> Deref for RowsMut<'t, 'x> {
    type Target = Rows<'t, 'x>;

    fn deref(&self) -> &Rows<'t, 'x> {
        &self.read
    }
}

type Sql = Query<SanctumTables>;

impl Rows<'_, '_> {
    fn one<R: Record>(&self, query: &'static Sql, binds: Binds) -> Kept<Option<R>> {
        self.0.one(query, binds)
    }

    fn many<R: Record>(&self, query: &'static Sql, binds: Binds) -> Kept<Vec<R>> {
        self.0.many(query, binds)
    }

    fn counted<const NAME: usize>(&self, query: &'static Sql) -> Kept<u64> {
        let counted: Option<Counted<NAME>> = self.one(query, Binds(Vec::new()))?;
        Ok(counted.map_or(0, |counted| counted.0))
    }
}

impl Rows<'_, '_> {
    pub(crate) fn person(&self, id: PersonId) -> Kept<Option<PersonRow>> {
        self.one(PERSON, Binds(vec![("person_id", text(id))]))
    }

    pub(crate) fn person_of(&self, account: &str) -> Kept<Option<PersonRow>> {
        self.one(PERSON_OF, Binds(vec![("account", text(account))]))
    }

    pub(crate) fn people(&self) -> Kept<u64> {
        self.counted::<COUNT>(PEOPLE)
    }

    /// Everyone the home lets in for whom something goes on at `now` that
    /// stands on their account: a session, a device or a standing that acts,
    /// what others have of them, which is a share, an invitation or the
    /// client an administrator keeps for the home, and whoever is paused.
    pub(crate) fn people_here(&self, now: u64) -> Kept<Vec<PersonRow>> {
        self.many(PEOPLE_HERE, Binds(vec![("now", number(now))]))
    }

    /// How many of those the home lets in administer it.
    pub(crate) fn administrators(&self) -> Kept<u64> {
        self.counted::<COUNT>(ADMINISTRATORS)
    }

    /// How many bytes `athanor` is charged for.
    pub(crate) fn stored(&self, athanor: AthanorId) -> Kept<u64> {
        self.0.stored(athanor)
    }

    pub(crate) fn athanor_of(&self, person: PersonId) -> Kept<Option<AthanorRow>> {
        self.one(ATHANOR_OF, Binds(vec![("person_id", text(person))]))
    }

    pub(crate) fn athanor(&self, id: AthanorId) -> Kept<Option<AthanorRow>> {
        self.one(ATHANOR, Binds(vec![("athanor_id", text(id))]))
    }

    /// The people the home knows, in the order of their accounts, after
    /// `after`, at most `most` of them.
    pub(crate) fn people_after(&self, after: &str, most: usize) -> Kept<Vec<PersonRow>> {
        let binds = Binds(vec![("after", text(after)), ("most", count(most))]);
        self.many(PEOPLE_AFTER, binds)
    }

    pub(crate) fn thread(&self, id: SharedThreadId) -> Kept<Option<SharedThreadRow>> {
        self.one(THREAD, Binds(vec![("shared_thread_id", text(id))]))
    }

    /// The pair two people have between them, whichever of them is named
    /// first.
    pub(crate) fn thread_of_pair(
        &self,
        one: PersonId,
        other: PersonId,
    ) -> Kept<Option<SharedThreadRow>> {
        let pair = pair_word(paired(one, other));
        self.one(THREAD_OF_PAIR, Binds(vec![("pair_of", text(pair))]))
    }

    /// The thread `creator` made by their call under `key`.
    pub(crate) fn thread_made_under(
        &self,
        creator: PersonId,
        key: &str,
    ) -> Kept<Option<SharedThreadRow>> {
        let binds = Binds(vec![("creator", text(creator)), ("made_under", text(key))]);
        self.one(THREAD_MADE_UNDER, binds)
    }

    /// How many groups `creator` made that are not being erased.
    pub(crate) fn threads_made(&self, creator: PersonId) -> Kept<u64> {
        let binds = Binds(vec![("creator", text(creator))]);
        let made: Option<Counted<COUNT>> = self.one(THREADS_MADE, binds)?;
        Ok(made.map_or(0, |made| made.0))
    }

    /// How many pairs `person` sits in.
    pub(crate) fn pairs_of(&self, person: PersonId) -> Kept<u64> {
        let binds = Binds(vec![("person_id", text(person))]);
        let pairs: Option<Counted<COUNT>> = self.one(PAIRS_OF, binds)?;
        Ok(pairs.map_or(0, |pairs| pairs.0))
    }

    pub(crate) fn seat(&self, thread: SharedThreadId, person: PersonId) -> Kept<Option<SeatRow>> {
        let binds = Binds(vec![
            ("shared_thread_id", text(thread)),
            ("person_id", text(person)),
        ]);
        self.one(SEAT, binds)
    }

    /// Everyone seated in `thread`, in the order of their ids.
    pub(crate) fn seats(&self, thread: SharedThreadId) -> Kept<Vec<SeatRow>> {
        self.many(SEATS, Binds(vec![("shared_thread_id", text(thread))]))
    }

    /// The threads that closed at `before` or earlier and open no more, a
    /// hundred at most. A pair stays while either of its two is let in: it
    /// opens again when both are.
    pub(crate) fn threads_over(&self, before: u64) -> Kept<Vec<SharedThreadRow>> {
        self.many(THREADS_OVER, Binds(vec![("before", number(before))]))
    }

    /// Every seat `person` has.
    pub(crate) fn seats_of(&self, person: PersonId) -> Kept<Vec<SeatRow>> {
        self.many(SEATS_OF, Binds(vec![("person_id", text(person))]))
    }

    /// The door's row for an account, or of an invitation, by its id.
    pub(crate) fn door(&self, id: &str) -> Kept<Option<DoorRow>> {
        self.one(DOOR, Binds(vec![("door_id", text(id))]))
    }

    /// The door's rules, in the order of their accounts, after `after`, at
    /// most `most` of them.
    pub(crate) fn door_rules_after(&self, after: &str, most: usize) -> Kept<Vec<DoorRow>> {
        let binds = Binds(vec![("after", text(after)), ("most", count(most))]);
        self.many(DOOR_RULES_AFTER, binds)
    }

    /// The same of the invitations nobody has used that are good at `now`, in
    /// the order of their ids.
    pub(crate) fn door_invitations_after(
        &self,
        after: &str,
        now: u64,
        most: usize,
    ) -> Kept<Vec<DoorRow>> {
        let binds = Binds(vec![
            ("after", text(after)),
            ("now", number(now)),
            ("most", count(most)),
        ]);
        self.many(DOOR_INVITATIONS_AFTER, binds)
    }

    /// How many invitations are good no more at `now`.
    pub(crate) fn invitations_over(&self, now: u64) -> Kept<u64> {
        let binds = Binds(vec![("now", number(now))]);
        let over: Option<Counted<COUNT>> = self.one(INVITATIONS_OVER, binds)?;
        Ok(over.map_or(0, |over| over.0))
    }

    /// The invitation whose code hashes to `token`.
    pub(crate) fn door_by(&self, token: &Digest) -> Kept<Option<DoorRow>> {
        self.one(DOOR_BY, Binds(vec![("token_hash", text(token))]))
    }

    pub(crate) fn device(&self, kid: &Digest) -> Kept<Option<DeviceRow>> {
        self.one(DEVICE, Binds(vec![("device_kid", text(kid))]))
    }

    pub(crate) fn devices_of(&self, person: PersonId) -> Kept<Vec<DeviceRow>> {
        self.many(DEVICES_OF, Binds(vec![("person_id", text(person))]))
    }

    pub(crate) fn session(&self, id: SessionId) -> Kept<Option<SessionRow>> {
        self.one(SESSION, Binds(vec![("session_id", text(id))]))
    }

    pub(crate) fn session_by(&self, token: &Digest) -> Kept<Option<SessionRow>> {
        self.one(SESSION_BY, Binds(vec![("token_hash", text(token))]))
    }

    /// Every address at which a session was opened that has not ended, once.
    pub(crate) fn signed_in_at(&self) -> Kept<Vec<String>> {
        let all: Vec<SignedInAt> = self.many(SIGNED_IN_AT, Binds(Vec::new()))?;
        Ok(all.into_iter().map(|at| at.0).collect())
    }

    pub(crate) fn sessions_of(&self, person: PersonId) -> Kept<Vec<SessionRow>> {
        self.many(SESSIONS_OF, Binds(vec![("person_id", text(person))]))
    }

    pub(crate) fn standing(&self, id: StandingId) -> Kept<Option<StandingRow>> {
        self.one(STANDING, Binds(vec![("standing_id", text(id))]))
    }

    /// Every standing of `athanor`'s, whatever its state.
    pub(crate) fn standings_of(&self, athanor: AthanorId) -> Kept<Vec<StandingRow>> {
        self.many(STANDINGS_OF, Binds(vec![("athanor_id", text(athanor))]))
    }

    pub(crate) fn channel(&self, standing: StandingId) -> Kept<Option<ChannelRow>> {
        self.one(CHANNEL, Binds(vec![("standing_id", text(standing))]))
    }

    /// The chat whose token hashes to `token`.
    pub(crate) fn channel_by(&self, token: &Digest) -> Kept<Option<ChannelRow>> {
        self.one(CHANNEL_BY, Binds(vec![("token_hash", text(token))]))
    }

    /// How many chats of `athanor`'s call with a token and have not ended.
    pub(crate) fn channels_by_token(&self, athanor: AthanorId) -> Kept<usize> {
        let binds = Binds(vec![("athanor_id", text(athanor))]);
        let held: Option<Counted<COUNT>> = self.one(CHANNELS_BY_TOKEN, binds)?;
        Ok(held.map_or(0, |held| usize::try_from(held.0).unwrap_or(usize::MAX)))
    }

    /// Every chat a bridge of this home's carries or carried.
    pub(crate) fn channels(&self) -> Kept<Vec<ChannelRow>> {
        self.many(CHANNELS, Binds(Vec::new()))
    }

    /// The chats of `athanor`'s from the one after `after`, in the order
    /// they were asked for, at most `most` of them.
    pub(crate) fn channels_after(
        &self,
        athanor: AthanorId,
        after: &str,
        most: usize,
    ) -> Kept<Vec<ChannelRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("after", text(after)),
            ("most", count(most)),
        ]);
        self.many(CHANNELS_AFTER, binds)
    }

    pub(crate) fn entry(&self, id: EntryId) -> Kept<Option<EntryRow>> {
        self.one(ENTRY, Binds(vec![("entry_id", text(id))]))
    }

    pub(crate) fn entries(&self, athanor: AthanorId) -> Kept<Vec<EntryRow>> {
        self.many(ENTRIES, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// The account whose person comes back from its provider with what
    /// hashes to `grant`.
    pub(crate) fn entry_of_grant(&self, grant: &Digest) -> Kept<Option<EntryRow>> {
        self.one(ENTRY_OF_GRANT, Binds(vec![("grant_hash", text(grant))]))
    }

    /// Every live client at a provider, whoever stored it: those their
    /// owners would have used first before the others.
    pub(crate) fn clients(&self) -> Kept<Vec<EntryRow>> {
        self.many(CLIENTS, Binds(Vec::new()))
    }

    /// Every account at a provider, whoever's it is.
    pub(crate) fn accounts(&self) -> Kept<Vec<EntryRow>> {
        self.many(ACCOUNTS, Binds(Vec::new()))
    }

    pub(crate) fn share(&self, id: ShareId) -> Kept<Option<ShareRow>> {
        self.one(SHARE, Binds(vec![("share_id", text(id))]))
    }

    /// Every share `athanor` made, whatever its state.
    pub(crate) fn shares_of(&self, athanor: AthanorId) -> Kept<Vec<ShareRow>> {
        self.many(SHARES_OF, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// Every live share `athanor` made.
    pub(crate) fn live_shares_of(&self, athanor: AthanorId) -> Kept<Vec<ShareRow>> {
        self.many(LIVE_SHARES_OF, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// Those of them that are with `thread`.
    pub(crate) fn live_shares_with(
        &self,
        athanor: AthanorId,
        thread: SharedThreadId,
    ) -> Kept<Vec<ShareRow>> {
        let binds = vec![
            ("athanor_id", text(athanor)),
            ("shared_thread_id", text(thread)),
        ];
        self.many(LIVE_SHARES_WITH, Binds(binds))
    }

    /// Every live share that is with `person` by name, whoever made it.
    pub(crate) fn live_shares_with_person(&self, person: PersonId) -> Kept<Vec<ShareRow>> {
        let binds = Binds(vec![("person_id", text(person))]);
        self.many(LIVE_SHARES_WITH_PERSON, binds)
    }

    /// Every live share whose audience `person` may be of: with them, with
    /// everyone, or with a thread they have a seat in.
    pub(crate) fn shares_to(&self, person: PersonId) -> Kept<Vec<ShareRow>> {
        self.many(SHARES_TO, Binds(vec![("person_id", text(person))]))
    }

    /// How often `person` used `share` on `day`.
    pub(crate) fn share_use(
        &self,
        share: ShareId,
        person: PersonId,
        day: u64,
    ) -> Kept<Option<ShareUse>> {
        let binds = Binds(vec![
            ("share_id", text(share)),
            ("person_id", text(person)),
            ("day", number(day)),
        ]);
        self.one(SHARE_USE, binds)
    }

    /// Everyone who used `share` on `day`, and how often.
    pub(crate) fn share_uses(&self, share: ShareId, day: u64) -> Kept<Vec<ShareUse>> {
        let binds = Binds(vec![("share_id", text(share)), ("day", number(day))]);
        self.many(SHARE_USES, binds)
    }

    /// Every envelope of `athanor`'s credentials, by its entry and its
    /// revision.
    pub(crate) fn envelopes(&self, athanor: AthanorId) -> Kept<Vec<(EntryId, u64)>> {
        let binds = Binds(vec![("athanor_id", text(athanor))]);
        let sealed: Vec<SealedAt> = self.many(ENVELOPES, binds)?;
        Ok(sealed
            .into_iter()
            .map(|it| (it.entry, it.revision))
            .collect())
    }

    /// Everything of `athanor`'s that was disclosed to who may still read
    /// it.
    pub(crate) fn disclosures(&self, athanor: AthanorId) -> Kept<Vec<DisclosureRow>> {
        self.many(DISCLOSURES, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// What was disclosed to `recipient`.
    pub(crate) fn disclosures_to(&self, recipient: &str) -> Kept<Vec<DisclosureRow>> {
        self.many(DISCLOSURES_TO, Binds(vec![("recipient", text(recipient))]))
    }

    /// The home's setup token. None for a home that was given none.
    pub(crate) fn setup(&self) -> Kept<Option<SetupRow>> {
        self.one(SETUP, Binds(Vec::new()))
    }

    /// `person`, if they may be seated, with what the home last read of
    /// their name.
    pub(crate) fn named(&self, person: PersonId) -> Kept<Option<NamedRow>> {
        self.one(NAMED, Binds(vec![("person_id", text(person))]))
    }

    /// Those who may be seated, in the order of their ids, after `after`, at
    /// most `most` of them.
    pub(crate) fn named_after(&self, after: Option<PersonId>, most: usize) -> Kept<Vec<NamedRow>> {
        let after = after.map_or_else(String::new, |after| after.to_string());
        let binds = Binds(vec![("after", text(after)), ("most", count(most))]);
        self.many(NAMED_AFTER, binds)
    }

    /// What the home last read of the name of `person`, who may be let in no
    /// more.
    pub(crate) fn name(&self, person: PersonId) -> Kept<Option<Name>> {
        let row: Option<NamedRow> =
            self.one(NAME_READ, Binds(vec![("person_id", text(person))]))?;
        Ok(row.and_then(|row| row.name))
    }

    /// Everyone who may be seated and holds `name`, or no name the home knows.
    pub(crate) fn people_called(&self, name: Option<&Name>) -> Kept<Vec<PersonId>> {
        let binds = Binds(vec![("name", maybe(name, text))]);
        let called: Vec<NamedRow> = self.many(PEOPLE_CALLED, binds)?;
        Ok(called.into_iter().map(|row| row.person).collect())
    }

    /// Whoever invited `person`, where somebody did and is of the home
    /// still.
    pub(crate) fn invited_by(&self, person: PersonId) -> Kept<Option<PersonId>> {
        let binds = Binds(vec![("person_id", text(person))]);
        let row: Option<NamedRow> = self.one(INVITED_BY, binds)?;
        Ok(row.map(|row| row.person))
    }

    /// Whether the registry has answered of `person`: until it has, that
    /// the home holds no name for them does not say their account has none.
    pub(crate) fn name_answered(&self, person: PersonId) -> Kept<bool> {
        let binds = Binds(vec![("person_id", text(person))]);
        let answered: Option<Counted<COUNT>> = self.one(NAME_ANSWERED, binds)?;
        Ok(answered.is_some_and(|answered| answered.0 > 0))
    }

    /// How many people the home knows were called `name` as it last read
    /// theirs, whether or not it lets them in.
    pub(crate) fn called(&self, name: &Name) -> Kept<u64> {
        let binds = Binds(vec![("name", text(name))]);
        let called: Option<Counted<COUNT>> = self.one(NAMES_ALIKE, binds)?;
        Ok(called.map_or(0, |called| called.0))
    }

    /// At most `most` of those whose name is due: the home follows them at
    /// `now`, and the registry never answered of them or answered at
    /// `before` or earlier. Whoever was asked of longest ago comes first.
    pub(crate) fn names_due(&self, before: u64, now: u64, most: u64) -> Kept<Vec<NamedRow>> {
        let binds = [("before", before), ("now", now), ("most", most)];
        let binds = binds.map(|(name, value)| (name, number(value)));
        self.many(NAMES_DUE, Binds(binds.into()))
    }

    /// `person`, if their name is due as `names_due` has it.
    pub(crate) fn name_due(
        &self,
        person: PersonId,
        before: u64,
        now: u64,
    ) -> Kept<Option<NamedRow>> {
        let binds = vec![
            ("person_id", text(person)),
            ("before", number(before)),
            ("now", number(now)),
        ];
        self.one(NAME_DUE, Binds(binds))
    }

    /// The installation that came through the link by `key`.
    pub(crate) fn link_peer(&self, key: &PeerKey) -> Kept<Option<LinkPeerRow>> {
        self.one(LINK_PEER, Binds(vec![("tunnel_key", text(key))]))
    }

    /// The installations that are listed by the device `kid`.
    pub(crate) fn link_peers_by(&self, kid: &Digest) -> Kept<Vec<LinkPeerRow>> {
        self.many(LINK_PEERS_BY, Binds(vec![("device_kid", text(kid))]))
    }

    /// The installations that are listed as `person`'s.
    pub(crate) fn link_peers_of(&self, person: PersonId) -> Kept<Vec<LinkPeerRow>> {
        self.many(LINK_PEERS_OF, Binds(vec![("person_id", text(person))]))
    }

    /// How many invitations would let someone in at `now`.
    pub(crate) fn invitations_open(&self, now: u64) -> Kept<u64> {
        let binds = Binds(vec![("now", number(now))]);
        let open: Option<Counted<COUNT>> = self.one(INVITATIONS_OPEN, binds)?;
        Ok(open.map_or(0, |open| open.0))
    }

    /// How the home is reached, as its devices were last told.
    pub(crate) fn ways(&self) -> Kept<Option<Ways>> {
        let row: Option<WaysRow> = self.one(WAYS, Binds(Vec::new()))?;
        Ok(row.map(|row| row.0))
    }

    /// How the home is set up. None until anyone set anything.
    pub(crate) fn settings(&self) -> Kept<Option<SettingsRow>> {
        self.one(SETTINGS, Binds(Vec::new()))
    }

    /// The envelope of one revision of a credential, and what it was sealed
    /// for.
    pub(crate) fn envelope(&self, entry: EntryId, revision: u64) -> Kept<Option<Held>> {
        let binds = Binds(vec![
            ("entry_id", text(entry)),
            ("revision", number(revision)),
        ]);
        let sealed: Option<Sealed> = self.one(ENVELOPE, binds)?;
        Ok(sealed.map(|sealed| sealed.0))
    }

    pub(crate) fn card(&self, id: CardId) -> Kept<Option<CardRow>> {
        self.one(CARD, Binds(vec![("card_id", text(id))]))
    }

    pub(crate) fn card_events_after(
        &self,
        (athanor, through): (AthanorId, Option<Through>),
        seq: u64,
        most: usize,
    ) -> Kept<Vec<CardEvent>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("through", maybe(through, text)),
            ("seq", number(seq)),
            ("most", count(most)),
        ]);
        self.many(CARD_EVENTS_AFTER, binds)
    }

    pub(crate) fn cards_waiting(&self, athanor: AthanorId) -> Kept<Vec<CardRow>> {
        self.many(CARDS_WAITING, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// The open cards that have waited past their time at `now`, whoever's they
    /// are: `most` at once, the first that ran out first.
    pub(crate) fn cards_late(&self, now: u64, most: u64) -> Kept<Vec<CardRow>> {
        let binds = Binds(vec![("now", number(now)), ("most", number(most))]);
        self.many(CARDS_LATE, binds)
    }

    /// When the first open card there is will have waited its time out.
    pub(crate) fn first_end(&self) -> Kept<Option<u64>> {
        let first: Option<Counted<DEADLINE>> = self.one(FIRST_END, Binds(Vec::new()))?;
        Ok(first.map(|first| first.0))
    }

    /// The cards that wait for leave to use `entry`, whoever's they are.
    pub(crate) fn cards_waiting_for(&self, entry: EntryId) -> Kept<Vec<CardRow>> {
        self.many(CARDS_WAITING_FOR, Binds(vec![("entry", text(entry))]))
    }

    pub(crate) fn card_asked(
        &self,
        athanor: AthanorId,
        asker: &str,
        number_: u64,
    ) -> Kept<Option<CardRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("asker", text(asker)),
            ("number", number(number_)),
        ]);
        self.one(CARD_ASKED, binds)
    }

    /// The cards on which `asker` asked about exactly `digest`, the one that was made
    /// last first.
    pub(crate) fn cards_about(
        &self,
        athanor: AthanorId,
        asker: &str,
        digest: Digest,
    ) -> Kept<Vec<CardRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("asker", text(asker)),
            ("digest", text(digest)),
        ]);
        self.many(CARDS_ABOUT, binds)
    }

    /// The cards on which `athanor`'s person allowed one call that nothing
    /// was done with, whether or not the time for it is up.
    pub(crate) fn cards_allowed(&self, athanor: AthanorId) -> Kept<Vec<CardRow>> {
        self.many(CARDS_ALLOWED, Binds(vec![("athanor_id", text(athanor))]))
    }

    /// The last place a change to any card was given, by which whoever reads
    /// on from here has read them all.
    fn last_card_seq(&self) -> Kept<u64> {
        self.counted::<SEQ>(LAST_CARD_SEQ)
    }

    /// The last place of a change to a card that whoever calls by `through` was
    /// told.
    pub(crate) fn last_card_told(&self, through: Option<Through>) -> Kept<u64> {
        let last = self.last_card_seq()?;
        let binds = Binds(vec![
            ("last", number(last)),
            ("through", maybe(through, text)),
        ]);
        let told: Option<Counted<SEQ>> = self.one(LAST_CARD_TOLD, binds)?;
        Ok(told.map_or(last, |told| told.0))
    }

    /// The standing answer to `line` asked by `caller`, or by any caller
    /// where none is named.
    pub(crate) fn answer(
        &self,
        athanor: AthanorId,
        caller: Option<&Grantee>,
        line: &str,
    ) -> Kept<Option<AnswerRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("caller", called_by(caller)),
            ("line", text(line)),
        ]);
        self.one(ANSWER, binds)
    }

    /// The standing answers to what `caller` says aloud in `thread`.
    pub(crate) fn answers_aloud(
        &self,
        athanor: AthanorId,
        caller: &Grantee,
        thread: SharedThreadId,
    ) -> Kept<Vec<AnswerRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("caller", text(caller)),
            ("thread", text(thread)),
        ]);
        self.many(ANSWERS_ALOUD, binds)
    }

    /// The standing answer its person names `id`.
    pub(crate) fn answer_named(&self, id: &str) -> Kept<Option<AnswerRow>> {
        self.one(ANSWER_NAMED, Binds(vec![("answer_id", text(id))]))
    }

    /// The standing answers of `athanor` that hold at `now`, from the one
    /// after `after`, at most `most` of them.
    pub(crate) fn answers_after(
        &self,
        athanor: AthanorId,
        after: &str,
        now: u64,
        most: usize,
    ) -> Kept<Vec<AnswerRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("after", text(after)),
            ("now", number(now)),
            ("most", count(most)),
        ]);
        self.many(ANSWERS_AFTER, binds)
    }

    /// Every standing answer of `athanor` to a line of the kind `kind`.
    pub(crate) fn answers_of(&self, athanor: AthanorId, kind: &str) -> Kept<Vec<AnswerRow>> {
        let binds = Binds(vec![("athanor_id", text(athanor)), ("kind", text(kind))]);
        self.many(ANSWERS_OF_KIND, binds)
    }

    /// The answers that a signature for a tool server or a program left, and
    /// that name `entry`.
    pub(crate) fn answers_signed_with(&self, entry: EntryId) -> Kept<Vec<AnswerRow>> {
        self.many(ANSWERS_SIGNED_WITH, Binds(vec![("entry", text(entry))]))
    }

    pub(crate) fn decision_of(&self, person: PersonId, idem: &str) -> Kept<Option<DecisionRow>> {
        let binds = Binds(vec![("person_id", text(person)), ("idem", text(idem))]);
        self.one(DECISION_OF, binds)
    }

    /// The decisions of `person`'s calls before their own `before`, the newest first
    /// and `limit` at most: of the operation `named` where one is, and of
    /// that outcome where one is. One whose card is asked of another than whoever
    /// calls by `through` is not among them while that goes on at `now`
    /// (`CardRow::goes_on`).
    pub(crate) fn decisions_before(
        &self,
        (person, through, now): (PersonId, Option<Through>, u64),
        before: u64,
        (named, admitted): (Option<&str>, Option<bool>),
        limit: u64,
    ) -> Kept<Vec<DecisionRow>> {
        let binds = Binds(vec![
            ("person_id", text(person)),
            ("before", number(before)),
            ("named", maybe(named, text)),
            ("admitted", maybe(admitted, flag)),
            ("through", maybe(through, text)),
            ("now", number(now)),
            ("limit", number(limit)),
        ]);
        self.many(DECISIONS_BEFORE, binds)
    }

    pub(crate) fn decision(&self, id: u64) -> Kept<Option<DecisionRow>> {
        self.one(DECISION, Binds(vec![("decision_id", number(id))]))
    }

    /// The numbers of the decisions of `before` and earlier, the earliest
    /// `most` of them.
    pub(crate) fn decisions_over(&self, before: u64, most: u64) -> Kept<Vec<u64>> {
        let binds = Binds(vec![("before", number(before)), ("most", number(most))]);
        let over: Vec<Counted<DECISION_ID>> = self.many(DECISIONS_OVER, binds)?;
        Ok(over.into_iter().map(|over| over.0).collect())
    }

    /// The last number a decision was given, whether or not that is kept
    /// still: the home's, or the one of `person` alone.
    pub(crate) fn last_decision(&self, person: Option<PersonId>) -> Kept<Option<u64>> {
        let of = Binds(vec![("person_id", place_of(person))]);
        let last: Option<Counted<DECISION_ID>> = self.one(LAST_PLACE, of)?;
        Ok(last.map(|last| last.0))
    }
}

impl RowsMut<'_, '_> {
    /// When the transaction began, in Unix milliseconds.
    pub(crate) fn now(&self) -> u64 {
        self.tx.now().0
    }

    /// Runs a change, of however many rows it is.
    fn run(&self, change: &'static Change<SanctumTables>, binds: Binds) -> Kept<()> {
        self.tx.run(change, binds).map(drop)
    }

    /// Runs one that drops what somebody was given, which takes that away where
    /// there was any.
    fn takes(&self, change: &'static Change<SanctumTables>, binds: Binds) -> Kept<()> {
        match self.tx.run(change, binds)?.0 {
            0 => Ok(()),
            _ => self.reduces(),
        }
    }

    /// Counts the transaction among those that take authority away, if `now`
    /// takes some in the place of the row there `was`.
    fn replaces<R: Takes>(&self, was: Option<R>, now: &R) -> Kept<()> {
        match was {
            Some(was) if now.takes_from(&was) => self.reduces(),
            _ => Ok(()),
        }
    }

    /// Counts the transaction among those that take authority away, and owes
    /// the record of that, once however often it is said. Every change here
    /// that takes some says so itself, and so does the Gate of every operation
    /// that is declared to.
    pub(crate) fn reduces(&self) -> Kept<()> {
        match self.tx.reduces()? {
            Some(mark) => self.tx.emit(None, authority_reduced(mark)?).map(drop),
            None => Ok(()),
        }
    }
}

impl RowsMut<'_, '_> {
    pub(crate) fn add_person(&self, row: &PersonRow) -> Kept<()> {
        self.run(ADD_PERSON, person(row))
    }

    /// Keeps that `by` invited `person`, who came in by their invitation.
    pub(crate) fn invited(&self, person: PersonId, by: PersonId) -> Kept<()> {
        let binds = vec![("person_id", text(person)), ("invited_by", text(by))];
        self.run(SET_INVITED_BY, Binds(binds))
    }

    pub(crate) fn set_person(&self, row: &PersonRow) -> Kept<()> {
        self.replaces(self.person(row.id)?, row)?;
        let names = [
            "person_id",
            "administrator",
            "state",
            "security_rev",
            "account_log",
            "read_at",
            "paused",
            "closed_after",
            "unread",
        ];
        self.run(SET_PERSON, person(row).only(&names))
    }

    pub(crate) fn add_athanor(&self, row: &AthanorRow) -> Kept<()> {
        self.run(ADD_ATHANOR, athanor(row))
    }

    pub(crate) fn set_athanor(&self, row: &AthanorRow) -> Kept<()> {
        self.replaces(self.athanor(row.id)?, row)?;
        let names = ["athanor_id", "state", "security_rev", "archived_at"];
        self.run(SET_ATHANOR, athanor(row).only(&names))
    }

    /// Deletes up to `most` rows of what Sanctum keeps of `athanor`, which is
    /// its `person`'s, each table after those that refer to it. The athanor
    /// goes last, once it has nothing else: true when it did. The person stays
    /// known to the door, and what the Gate wrote of their calls stays written.
    pub(crate) fn purge_athanor(
        &self,
        athanor: AthanorId,
        person: PersonId,
        most: u64,
    ) -> Kept<bool> {
        let of_athanor = [
            PURGE_CARD_EVENTS,
            PURGE_CARDS,
            PURGE_ANSWERS,
            PURGE_DISCLOSURES,
            PURGE_SHARE_USES,
            PURGE_SHARES,
            PURGE_ENVELOPES,
            PURGE_ENTRIES,
            PURGE_CHANNELS,
            PURGE_STANDINGS,
        ];
        let of_athanor = of_athanor.map(|change| (change, ("athanor_id", text(athanor))));
        let of_person = [PURGE_SESSIONS, PURGE_LINK_PEERS, PURGE_DEVICES];
        let of_person = of_person.map(|change| (change, ("person_id", text(person))));
        let mut left = most;
        for (change, whose) in of_athanor.into_iter().chain(of_person) {
            let binds = Binds(vec![whose, ("most", number(left))]);
            left = left.saturating_sub(self.tx.run(change, binds)?.0);
            if left == 0 {
                return Ok(false);
            }
        }
        self.run(DROP_ATHANOR, Binds(vec![("athanor_id", text(athanor))]))?;
        Ok(true)
    }

    /// Deletes a shared thread nobody sits in, with what is left of its
    /// seats.
    pub(crate) fn purge_thread(&self, thread: SharedThreadId) -> Kept<()> {
        for change in [PURGE_SEATS, DROP_THREAD] {
            self.run(change, Binds(vec![("shared_thread_id", text(thread))]))?;
        }
        Ok(())
    }

    pub(crate) fn add_thread(&self, row: &SharedThreadRow) -> Kept<()> {
        self.run(ADD_THREAD, thread(row))
    }

    pub(crate) fn set_thread(&self, row: &SharedThreadRow) -> Kept<()> {
        self.replaces(self.thread(row.id)?, row)?;
        let names = [
            "shared_thread_id",
            "title",
            "state",
            "audience_rev",
            "security_rev",
            "closed_at",
        ];
        self.run(SET_THREAD, thread(row).only(&names))
    }

    pub(crate) fn add_seat(&self, row: &SeatRow) -> Kept<()> {
        self.run(ADD_SEAT, seat(row))
    }

    pub(crate) fn set_seat(&self, row: &SeatRow) -> Kept<()> {
        let names = ["shared_thread_id", "person_id", "aqua_listens", "archived"];
        self.run(SET_SEAT, seat(row).only(&names))
    }

    pub(crate) fn drop_seat(&self, thread: SharedThreadId, person: PersonId) -> Kept<()> {
        let binds = Binds(vec![
            ("shared_thread_id", text(thread)),
            ("person_id", text(person)),
        ]);
        self.takes(DROP_SEAT, binds)
    }

    /// Keeps `row` in the place of whatever the door had under its id.
    pub(crate) fn put_door(&self, row: &DoorRow) -> Kept<()> {
        self.changes_door(&row.id, Some(row))?;
        self.run(ADD_DOOR, door(row))
    }

    pub(crate) fn drop_door(&self, id: &str) -> Kept<()> {
        self.changes_door(id, None)
    }

    /// Drops what the door has under `id`, where `now` is to be in its place.
    fn changes_door(&self, id: &str, now: Option<&DoorRow>) -> Kept<()> {
        if shuts(self.door(id)?.as_ref(), now) {
            self.reduces()?;
        }
        self.run(DROP_DOOR, Binds(vec![("door_id", text(id))]))
    }

    /// Lists no installation as `person`'s any more.
    pub(crate) fn drop_link_peers_of(&self, person: PersonId) -> Kept<()> {
        self.takes(DROP_LINK_PEERS_OF, Binds(vec![("person_id", text(person))]))
    }

    /// Lists no installation by the device `kid` any more, but for `but`.
    pub(crate) fn drop_link_peers_by(&self, kid: &Digest, but: Option<&PeerKey>) -> Kept<()> {
        let binds = Binds(vec![
            ("device_kid", text(kid)),
            ("tunnel_key", maybe(but, text)),
        ]);
        self.takes(DROP_LINK_PEERS_BY, binds)
    }

    /// Drops every invitation of `by`'s that nobody has used.
    pub(crate) fn drop_invitations_of(&self, by: PersonId) -> Kept<()> {
        self.takes(DROP_INVITATIONS_OF, Binds(vec![("by_person", text(by))]))
    }

    /// Drops `most` of the invitations that are good no more at `now`, and says
    /// how many went. It takes nothing away: they let nobody in.
    pub(crate) fn drop_invitations_over(&self, now: u64, most: u64) -> Kept<u64> {
        let binds = Binds(vec![("now", number(now)), ("most", number(most))]);
        Ok(self.tx.run(DROP_INVITATIONS_OVER, binds)?.0)
    }

    pub(crate) fn add_device(&self, row: &DeviceRow) -> Kept<()> {
        self.run(ADD_DEVICE, device(row))
    }

    pub(crate) fn set_device(&self, row: &DeviceRow) -> Kept<()> {
        self.replaces(self.device(&row.kid)?, row)?;
        let names = [
            "device_kid",
            "name",
            "calls_itself",
            "certificate",
            "signing_kid",
            "state",
            "suspended",
            "at",
            "ended_by",
        ];
        self.run(SET_DEVICE, device(row).only(&names))
    }

    /// Keeps that the device `kid` was last here at `now`.
    pub(crate) fn set_device_here(&self, kid: &Digest, now: u64) -> Kept<()> {
        let binds = [("device_kid", text(kid)), ("here_at", number(now))];
        self.run(SET_DEVICE_HERE, Binds(binds.into()))
    }

    pub(crate) fn add_share(&self, row: &ShareRow) -> Kept<()> {
        self.run(ADD_SHARE, share(row))
    }

    /// Keeps a change to a share, which is at its next revision by it.
    pub(crate) fn set_share(&self, row: &ShareRow) -> Kept<()> {
        self.replaces(self.share(row.id)?, row)?;
        let names = [
            "share_id",
            "audience_kind",
            "audience",
            "cap_each",
            "cap_all",
            "state",
        ];
        self.run(SET_SHARE, share(row).only(&names))
    }

    /// Counts `used` in the place of what was counted of the same share,
    /// person and day before.
    pub(crate) fn put_share_use(&self, athanor: AthanorId, used: &ShareUse) -> Kept<()> {
        let key = || {
            vec![
                ("share_id", text(used.share)),
                ("person_id", text(used.person)),
                ("day", number(used.day)),
            ]
        };
        let mut binds = key();
        binds.push(("uses", number(used.uses)));
        if self.share_use(used.share, used.person, used.day)?.is_some() {
            return self.run(SET_SHARE_USE, Binds(binds));
        }
        binds.push(("athanor_id", text(athanor)));
        self.run(ADD_SHARE_USE, Binds(binds))
    }

    pub(crate) fn add_disclosure(&self, row: &DisclosureRow) -> Kept<()> {
        let binds = Binds(vec![
            ("athanor_id", text(row.athanor)),
            ("recipient", text(&row.recipient)),
            ("entry_id", text(row.entry)),
            ("revision", number(row.revision)),
            ("field", text(&row.field)),
            ("at", number(row.at)),
        ]);
        self.run(ADD_DISCLOSURE, binds)
    }

    /// Forgets what was disclosed to `recipient`, who reads it no more.
    pub(crate) fn drop_disclosures(&self, athanor: AthanorId, recipient: &str) -> Kept<()> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("recipient", text(recipient)),
        ]);
        self.run(DROP_DISCLOSURES, binds)
    }

    /// Has `person`'s name be due again where the home has none for them.
    pub(crate) fn await_name(&self, person: PersonId) -> Kept<()> {
        self.run(AWAIT_NAME, Binds(vec![("person_id", text(person))]))
    }

    /// Keeps that the registry was asked of `person`'s name at `asked_at`,
    /// and with it what it answered, where it did: `read` is the name, or
    /// none for an account that holds none. Where it did not, what the home
    /// had stays.
    pub(crate) fn put_name(
        &self,
        person: PersonId,
        read: Option<Option<&Name>>,
        asked_at: u64,
    ) -> Kept<()> {
        let of = [("person_id", text(person)), ("asked_at", number(asked_at))];
        let changed = match read {
            Some(name) => {
                let binds = Vec::from(of)
                    .into_iter()
                    .chain([("name", maybe(name, text))]);
                self.tx.run(SET_NAME, Binds(binds.collect()))?.0
            }
            None => self.tx.run(SET_NAME_ASKED, Binds(Vec::from(of)))?.0,
        };
        if changed > 0 {
            return Ok(());
        }
        self.run(
            ADD_NAME,
            Binds(vec![
                ("person_id", text(person)),
                ("name", maybe(read.flatten(), text)),
                ("read_at", maybe(read.map(|_| asked_at), number)),
                ("asked_at", number(asked_at)),
            ]),
        )
    }

    /// Keeps `row` as the home's setup token, in the place of any other.
    pub(crate) fn put_setup(&self, row: &SetupRow) -> Kept<()> {
        self.replaces(self.setup()?, row)?;
        let mut binds = vec![
            ("token_hash", text(row.token)),
            ("spent_at", maybe(row.spent_at, number)),
            ("at", number(row.at)),
        ];
        if self.setup()?.is_some() {
            return self.run(SET_SETUP, Binds(binds));
        }
        binds.push(("id", number(1)));
        self.run(ADD_SETUP, Binds(binds))
    }

    /// Keeps `row` in the place of whatever came through the link by its
    /// key before.
    pub(crate) fn put_link_peer(&self, row: &LinkPeerRow) -> Kept<()> {
        self.replaces(self.link_peer(&row.key)?, row)?;
        if self.link_peer(&row.key)?.is_some() {
            return self.run(SET_LINK_PEER, link_peer(row));
        }
        self.run(ADD_LINK_PEER, link_peer(row))
    }

    /// Keeps `told` as what the home's devices are told of how it is reached.
    pub(crate) fn put_ways(&self, told: &Ways) -> Kept<()> {
        let addresses: Vec<_> = told.addresses.iter().map(Home::as_str).collect();
        let addresses = serde_json::to_string(&addresses).map_err(|_| StoreError::Internal)?;
        let mut binds = vec![
            ("addresses", text(addresses)),
            (
                "link",
                maybe(told.link.as_ref(), |link| text(link.as_str())),
            ),
            ("at", number(told.at)),
        ];
        if self.ways()?.is_some() {
            return self.run(SET_WAYS, Binds(binds));
        }
        binds.push(("id", number(1)));
        self.run(ADD_WAYS, Binds(binds))
    }

    /// Keeps `row` as how the home is set up.
    pub(crate) fn put_settings(&self, row: &SettingsRow) -> Kept<()> {
        // A home that nobody set anything in caps nothing.
        let nothing = || SettingsRow {
            settings: "{}".to_owned(),
            revision: 0,
        };
        self.replaces(Some(self.settings()?.unwrap_or_else(nothing)), row)?;
        let mut binds = vec![
            ("settings", text(&row.settings)),
            ("revision", number(row.revision)),
        ];
        if self.settings()?.is_some() {
            return self.run(SET_SETTINGS, Binds(binds));
        }
        binds.push(("id", number(1)));
        self.run(ADD_SETTINGS, Binds(binds))
    }

    pub(crate) fn add_session(&self, row: &SessionRow) -> Kept<()> {
        let binds = Binds(vec![
            ("session_id", text(row.id)),
            ("token_hash", text(row.token)),
            ("person_id", text(row.person)),
            ("address", text(&row.address)),
            ("signing_kid", text(row.signer)),
            ("ingress", text(ingress_word(row.ingress))),
            ("device_kid", maybe(row.device, text)),
            ("opened_at", number(row.opened_at)),
            ("expires_at", number(row.expires_at)),
            ("ended", flag(row.ended)),
        ]);
        self.run(ADD_SESSION, binds)
    }

    pub(crate) fn set_session(&self, row: &SessionRow) -> Kept<()> {
        self.replaces(self.session(row.id)?, row)?;
        let binds = Binds(vec![
            ("session_id", text(row.id)),
            ("expires_at", number(row.expires_at)),
            ("ended", flag(row.ended)),
        ]);
        self.run(SET_SESSION, binds)
    }

    /// Ends every session that was opened at `address`, whoever's.
    pub(crate) fn end_sessions_at(&self, address: &str) -> Kept<()> {
        self.reduces()?;
        self.run(END_SESSIONS_AT, Binds(vec![("address", text(address))]))
    }

    pub(crate) fn add_standing(&self, row: &StandingRow) -> Kept<()> {
        self.run(ADD_STANDING, standing(row))
    }

    pub(crate) fn set_standing(&self, row: &StandingRow) -> Kept<()> {
        self.replaces(self.standing(row.id)?, row)?;
        let names = [
            "standing_id",
            "state",
            "reason",
            "signing_entry",
            "security_rev",
        ];
        self.run(SET_STANDING, standing(row).only(&names))
    }

    pub(crate) fn add_channel(&self, row: &ChannelRow) -> Kept<()> {
        self.run(ADD_CHANNEL, channel(row))
    }

    pub(crate) fn set_channel(&self, row: &ChannelRow) -> Kept<()> {
        self.replaces(self.channel(row.standing)?, row)?;
        let names = [
            "standing_id",
            "chat",
            "external_user",
            "paired_by",
            "allow_once",
            "code_hash",
            "code_expires_at",
            "code_tries",
        ];
        self.run(SET_CHANNEL, channel(row).only(&names))
    }

    pub(crate) fn add_entry(&self, row: &EntryRow) -> Kept<()> {
        self.run(ADD_ENTRY, entry(row)?)
    }

    pub(crate) fn set_entry(&self, row: &EntryRow) -> Kept<()> {
        self.replaces(self.entry(row.id)?, row)?;
        // Everything but whose it is.
        let mut binds = entry(row)?;
        binds.0.retain(|(name, _)| *name != "athanor_id");
        self.run(SET_ENTRY, binds)
    }

    /// Forgets an account that was never made: its person did not come back,
    /// and nothing else is of it.
    pub(crate) fn drop_entry(&self, entry: EntryId) -> Kept<()> {
        self.run(DROP_ENTRY, Binds(vec![("entry_id", text(entry))]))
    }

    /// Drops every grant that waits for `athanor`'s person to be back from a
    /// provider. An account that is not there yet goes with its grant, and one
    /// that is stays as it is.
    pub(crate) fn drop_grants_begun(&self, athanor: AthanorId) -> Kept<()> {
        for change in [DROP_ENTRIES_BEGUN, DROP_GRANTS_BEGUN] {
            self.run(change, Binds(vec![("athanor_id", text(athanor))]))?;
        }
        Ok(())
    }

    /// Keeps an envelope as the one of the revision it was sealed for.
    pub(crate) fn add_envelope(&self, sealed: &Held) -> Kept<()> {
        let Held { binding, envelope } = sealed;
        let written = serde_json::to_string(binding).map_err(|_| StoreError::Internal)?;
        let binds = Binds(vec![
            ("entry_id", text(binding.entry)),
            ("revision", number(binding.revision)),
            ("athanor_id", text(binding.athanor)),
            ("binding", text(written)),
            ("sealed", text(&envelope.0)),
        ]);
        self.run(ADD_ENVELOPE, binds)
    }

    pub(crate) fn drop_envelope(&self, entry: EntryId, revision: u64) -> Kept<()> {
        let binds = Binds(vec![
            ("entry_id", text(entry)),
            ("revision", number(revision)),
        ]);
        self.run(DROP_ENVELOPE, binds)
    }

    /// Deletes every envelope of `entry`, of whichever revision.
    pub(crate) fn drop_envelopes(&self, entry: EntryId) -> Kept<()> {
        self.run(DROP_ENVELOPES, Binds(vec![("entry_id", text(entry))]))
    }

    pub(crate) fn add_card(&self, row: &CardRow) -> Kept<()> {
        self.run(ADD_CARD, card(row))
    }

    pub(crate) fn set_card(&self, row: &CardRow) -> Kept<()> {
        self.replaces(self.card(row.id)?, row)?;
        let names = [
            "card_id",
            "code",
            "entry",
            "shown",
            "revision",
            "state",
            "verdict",
            "deadline",
            "seq",
            "put_away",
            "answered_on",
        ];
        self.run(SET_CARD, card(row).only(&names))
    }

    /// The place of the next change to a card, which nothing else is given: of
    /// one that is asked of `alone`, or of one that everyone of its person's is
    /// asked.
    pub(crate) fn next_card_seq(&self, alone: Option<Through>) -> Kept<u64> {
        if alone.is_some() {
            return place_alone(self.last_card_told(alone)?, |place| {
                let at = Binds(vec![("seq", number(place))]);
                let there: Option<Counted<COUNT>> = self.one(CARD_EVENTS_AT, at)?;
                Ok(there.is_some_and(|there| there.0 > 0))
            });
        }
        let last = self.last_card_seq()?;
        let next = place_after(last);
        let mut place = vec![("last", number(next))];
        let change = if last == 0 {
            place.push(("id", number(1)));
            ADD_CARD_SEQ
        } else {
            SET_CARD_SEQ
        };
        self.run(change, Binds(place))?;
        Ok(next)
    }

    pub(crate) fn add_card_event(&self, event: &CardEvent) -> Kept<()> {
        let binds = Binds(vec![
            ("seq", number(event.seq)),
            ("athanor_id", text(event.athanor)),
            ("card_id", text(event.card)),
            ("revision", number(event.revision)),
            ("state", text(card_state_word(event.state))),
            ("verdict", maybe(event.verdict.as_ref().map(word), text)),
            ("deadline", maybe(event.deadline, number)),
        ]);
        self.run(ADD_CARD_EVENT, binds)
    }

    /// Keeps `row` in the place of whatever answered the same before.
    pub(crate) fn put_answer(&self, row: &AnswerRow) -> Kept<()> {
        self.run(DROP_ANSWER, Binds(answer_key(row)))?;
        let mut binds = answer_key(row);
        binds.extend([
            ("answer_id", text(&row.id)),
            ("kind", text(&row.kind)),
            ("entry", maybe(row.entry, text)),
            ("share", maybe(row.share, text)),
            ("thread", maybe(row.thread, text)),
            ("audience_rev", maybe(row.audience_rev, number)),
            ("bound", maybe(row.bound, text)),
            ("named", text(&row.named)),
            ("about", text(&row.about)),
            ("until", maybe(row.until, number)),
            ("definition", maybe(row.definition.as_ref(), text)),
        ]);
        self.run(ADD_ANSWER, Binds(binds))
    }

    /// Drops every standing answer to `tool`, and to each caller that it is one of.
    pub(crate) fn drop_answers_to(&self, athanor: AthanorId, tool: &Digest) -> Kept<()> {
        let binds = Binds(vec![("athanor_id", text(athanor)), ("tool", text(tool))]);
        self.takes(DROP_ANSWERS_TO, binds)
    }

    /// Drops every standing answer that was signed for with `definition`.
    pub(crate) fn drop_answers_of(&self, athanor: AthanorId, definition: &str) -> Kept<()> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("definition", text(definition)),
        ]);
        self.takes(DROP_ANSWERS_OF, binds)
    }

    /// Drops every standing answer that was signed for with a tool server or
    /// a program of `athanor`'s.
    pub(crate) fn drop_answers_signed(&self, athanor: AthanorId) -> Kept<()> {
        let binds = Binds(vec![("athanor_id", text(athanor))]);
        self.takes(DROP_ANSWERS_SIGNED, binds)
    }

    pub(crate) fn drop_answer(&self, row: &AnswerRow) -> Kept<()> {
        self.reduces()?;
        self.run(DROP_ANSWER, Binds(answer_key(row)))
    }

    /// Drops every answer that names the credential, whoever gave it.
    pub(crate) fn drop_answers_by_entry(&self, entry: EntryId) -> Kept<()> {
        self.takes(DROP_ANSWERS_BY_ENTRY, Binds(vec![("entry", text(entry))]))
    }

    /// Drops every answer that names the credential, or a share of it, as it stood
    /// otherwise than `bound`, whoever gave it.
    pub(crate) fn drop_answers_before(&self, entry: EntryId, bound: &Digest) -> Kept<()> {
        let binds = vec![("entry", text(entry)), ("bound", text(bound))];
        self.takes(DROP_ANSWERS_BEFORE, Binds(binds))
    }

    /// Drops every answer that names the share, whoever gave it.
    pub(crate) fn drop_answers_by_share(&self, share: ShareId) -> Kept<()> {
        self.takes(DROP_ANSWERS_BY_SHARE, Binds(vec![("share", text(share))]))
    }

    /// Takes away at `now` everything a declared restore takes from the rows as
    /// they stand, but for the cards that wait or allowed what is not done: each
    /// of those changes on its own, and for the setup token, which is spent
    /// (`spend_setup`). Who the home lets in, its rules, and who sits where
    /// stay. Whoever restores counts it (`reduces`).
    pub(crate) fn take_away(&self, now: u64) -> Kept<()> {
        for change in [
            RAISE_PEOPLE,
            RAISE_ATHANORS,
            RAISE_THREADS,
            RAISE_STANDINGS,
            SUSPEND_STANDINGS,
            DROP_ENTRIES_UNFINISHED,
            SUSPEND_ENTRIES,
            REVOKE_SHARES,
            DROP_ANSWERS,
            DROP_CODES,
            DROP_INVITATIONS,
            DROP_STALE_LINK_PEERS,
            // While the devices are as they were.
            SUSPEND_LINK_PEERS,
            END_EVERY_SESSION,
        ] {
            self.run(change, Binds(Vec::new()))?;
        }
        self.run(SUSPEND_DEVICES, Binds(vec![("at", number(now))]))
    }

    /// Spends the home's setup token at `now`, if nobody has: one a
    /// snapshot held unspent opens nothing. Its row stays, so that the home
    /// is still one that was given a token.
    pub(crate) fn spend_setup(&self, now: u64) -> Kept<()> {
        self.run(SPEND_SETUP, Binds(vec![("spent_at", number(now))]))
    }

    /// Takes the restore `id` for done, as the last thing its transaction
    /// does.
    pub(crate) fn restored(&self, id: RestoreId) -> Kept<()> {
        self.tx.restored(id)
    }

    /// Writes `row` down under a number of its own, which no decision had
    /// before it, and gives it that.
    pub(crate) fn add_decision(&self, row: &mut DecisionRow) -> Kept<()> {
        row.id = self.next_decision(None, |last| last + 1)?;
        let card = row.card.map(|card| self.card(card)).transpose()?.flatten();
        let alone = card.filter(|card| card.goes_on(self.now()));
        row.place = match alone.and_then(|card| card.asked_of) {
            Some(through) => self.decision_alone(row.person, through)?,
            None => self.next_decision(Some(row.person), place_after)?,
        };
        self.run(ADD_DECISION, decision(row))
    }

    /// A number for a decision of `person`'s that `through` alone is told.
    fn decision_alone(&self, person: PersonId, through: Through) -> Kept<u64> {
        let last = self.last_decision(Some(person))?.unwrap_or_default();
        let binds = Binds(vec![
            ("person_id", text(person)),
            ("last", number(last)),
            ("through", text(through)),
        ]);
        let told: Option<Counted<DECISION_ID>> = self.one(LAST_DECISION_TOLD, binds)?;
        place_alone(told.map_or(last, |told| told.0), |place| {
            let at = Binds(vec![("person_id", text(person)), ("place", number(place))]);
            let there: Option<Counted<COUNT>> = self.one(DECISIONS_AT, at)?;
            Ok(there.is_some_and(|there| there.0 > 0))
        })
    }

    /// The number `after` the last of the home's, or of `person`'s, which is
    /// given to no other.
    fn next_decision(&self, person: Option<PersonId>, after: impl Fn(u64) -> u64) -> Kept<u64> {
        let last = self.last_decision(person)?;
        let next = after(last.unwrap_or_default());
        let place = Binds(vec![
            ("person_id", place_of(person)),
            ("last", number(next)),
        ]);
        self.run(if last.is_some() { SET_PLACE } else { ADD_PLACE }, place)?;
        Ok(next)
    }

    /// Gives a decision's number to none. It changes a row, and says nothing of
    /// anyone.
    #[cfg(feature = "testkit")]
    pub(crate) fn skip_decision(&self) -> Kept<()> {
        self.next_decision(None, |last| last + 1).map(drop)
    }

    pub(crate) fn set_decision(&self, row: &DecisionRow) -> Kept<()> {
        let names = [
            "decision_id",
            "digest",
            "refusal",
            "ended_at",
            "came_to",
            "read_scopes",
        ];
        self.run(SET_DECISION, decision(row).only(&names))
    }

    /// Drops the decision `id`, with the key and the scopes it says.
    pub(crate) fn drop_decision(&self, id: u64) -> Kept<()> {
        self.run(DROP_DECISION, Binds(vec![("decision_id", number(id))]))
    }

    /// The place of the last record the home was given.
    pub(crate) fn last_record(&self) -> Kept<Seq> {
        self.tx.last_record()
    }

    pub(crate) fn emit(&self, athanor: AthanorId, record: OutboxRecord) -> Kept<()> {
        let scope = Some(ScopeId::Athanor(athanor));
        self.tx.emit(scope, record).map(drop)
    }

    /// Owes `record` in the scope of a shared thread.
    pub(crate) fn emit_shared(&self, thread: SharedThreadId, record: OutboxRecord) -> Kept<()> {
        let scope = Some(ScopeId::Shared(thread));
        self.tx.emit(scope, record).map(drop)
    }

    pub(crate) fn signal(&self, head: Head) {
        self.tx.signal(head);
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit::check_consumer;

    use super::SanctumTables;
    use crate::consumers::{EndedWork, EntryChanges};
    use crate::witness::Reductions;

    #[test]
    fn a_home_opens_with_sanctums_tables_and_runs_every_statement() {
        arca::testkit::check::<SanctumTables>();
    }

    #[test]
    fn each_consumer_keeps_its_place_in_the_homes_own_tables() {
        check_consumer::<EntryChanges>();
        check_consumer::<EndedWork>();
        check_consumer::<Reductions>();
    }
}
