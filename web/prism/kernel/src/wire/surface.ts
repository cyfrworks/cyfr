// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The system port: what the desktop app's host tells its system document,
// and what that answers. `prism_host::system::port` is the host's side, and
// contracts/vectors/system_port.json holds both.

import type { Card, Fact, Verdict } from "../card.ts";
import type { Rejection } from "./rejection.ts";

/** Whose account it is. How that is said is `account()`'s, of what both rings share. */
export type AccountFace = { id: string; name: string };
/** Which home asks, by the host's own record of it. */
export type HomeFace = { name: string; origin: string; account: AccountFace };
/** One presentation, answered by its token once. It is of no home where it is the app's own. */
export type Showing = { token: string; seq: number; home: HomeFace | null };

/** One home in the list of a person's own. */
export type HomeRow = { home: string; name: string; origin: string; state: "live" | "lost" | "locked" | "mismatch" | "signed_out"; waiting: number; shown: boolean };

/** Why a sign-in ended without one. */
export type Failure = "not_answered" | "expired" | "not_listed" | "not_trusted" | "unreachable" | "no_key";

/** The app's own pages, each with what the host read for it. */
export type HostPage =
  | { page: "homes"; homes: HomeRow[] }
  | { page: "sign_in"; step: "start" }
  | { page: "sign_in"; step: "waiting"; name: string; code: string }
  | { page: "sign_in"; step: "confirm_account"; account: AccountFace }
  | { page: "sign_in"; step: "failed"; why: Failure };

/** What the host asks before it does what the application asked for. */
export type Question = "open_link" | "download";

export type ToSurface =
  | { t: "card"; showing: Showing; card: Card }
  | { t: "page"; showing: Showing; page: HostPage }
  | { t: "ask"; showing: Showing; ask: Question; facts: Fact[] }
  /** Nothing changed for the guard's time: it is answered from now on. */
  | { t: "arm"; token: string }
  /** A sign was taken, and the system asks whether its person is there. */
  | { t: "wait"; token: string }
  | { t: "say"; token: string; field?: string; refusal: Rejection }
  | { t: "close"; token: string; why: "answered" | "settled_elsewhere" | "withdrawn" | "expired" | "revoked" | "replaced" };

/** What a page of the app's own sends. */
export type Submission =
  | { page: "homes"; act: { show: { home: string } } | { add: { address: string } } }
  | { page: "sign_in"; act: { start: object } | { cancel: object } | { confirm: object } };

/** Each answer, by the one command it goes by: `system_` and its name. */
export type FromSurface = { t: "verdict"; verdict: Verdict } | { t: "submit"; submit: Submission } | { t: "answer"; yes: boolean } | { t: "closed" };
