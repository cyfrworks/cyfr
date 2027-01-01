// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs of a stub home's person, which are installed, signed in to
// and asked how they stand as a home's are. None runs: what its maker's
// sign-in writes is what such a program wrote
// (`contracts/vectors/program_logins.json`).

import { readFileSync } from "node:fs";

import type { AtTerminal } from "./stub-home.ts";

type Json = Record<string, any>;
/** Opens a terminal at which `runs` is what goes on there, and says what its session is called. */
type Opens = (size: AtTerminal["size"], runs: (at: AtTerminal) => void) => string;

/** How one of them stands as it is asked. */
export interface StubStands {
  is: "missing" | "blocked" | "outdated" | "available" | "unknown";
  version?: string;
  account?: { is: string; plan?: string };
}
export interface StubProgram extends StubStands {
  program: string;
  command: string;
}

const LOGINS = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/program_logins.json", import.meta.url), "utf8")).logins as { program: string; writes: string }[];
/** What a program that is installed names as its version, and the plan that whoever signs in has. */
const [VERSION, PLAN] = ["2.1.358", "Max"];

export class StubPrograms {
  readonly #all: { program: Json; stands: StubStands; isInstalling?: boolean }[];
  readonly #opens: Opens;
  /** Whether a session is over, by its name. */
  readonly #isOver: (session: string) => boolean;
  /** How long an installer takes, and a program that is asked. */
  installs = 600;
  asks = 120;
  /** Nothing that runs programs is there. */
  away = false;

  constructor(all: readonly StubProgram[], opens: Opens, isOver: (session: string) => boolean) {
    [this.#opens, this.#isOver] = [opens, isOver];
    this.#all = all.map(({ program, command, ...stands }) => ({ program: this.#made({ program, command, way: "brain", folder: { kept: { megabytes: 5120 } } }), stands }));
  }

  #made({ environment = [], keys = [], ...args }: Json): Json {
    return { ...args, environment: environment.map(({ name }: Json) => name), keys: keys.map(({ provider }: Json) => provider), revision: 1, sessions: [], ended: [] };
  }

  /** What `op` is answered, or nothing where it is no operation of theirs. */
  async answers(op: string, args: Json): Promise<Json | undefined> {
    const one = this.#all.find(({ program }) => program.program === args.program);
    const waits = (ms: number) => new Promise((done) => setTimeout(done, ms));
    const none = { refusal: { class: "not_found", reason: "no_such_program", message: "You have no such program.", stage: "handler" } };
    const nowhere = { refusal: { class: "unavailable", reason: "locus_unavailable", message: "Nothing can run just now.", stage: "handler" } };
    switch (op) {
      case "program.list":
        return { ok: { programs: { programs: this.#all.map(({ program }) => ({ ...program, sessions: program.sessions.filter(({ session }: Json) => !this.#isOver(session)) })) } } };
      case "program.create":
        this.#all.push({ program: this.#made(args), stands: { is: "missing" } });
        return { ok: { created: { program: args.program, revision: 1 } } };
      case "program.delete":
        if (one) this.#all.splice(this.#all.indexOf(one), 1);
        return { ok: { deleted: { program: args.program } } };
      case "program.status":
        if (!one) return none;
        // That one is being installed is the home's to say, and the program is asked nothing.
        if (one.isInstalling) return { ok: { status: { program: args.program, revision: one.program.revision, is: "installing", installs: false, updates: false } } };
        await waits(this.asks);
        return this.away ? nowhere : { ok: { status: { program: args.program, revision: one.program.revision, installs: one.stands.is === "missing", updates: one.stands.is !== "missing", ...one.stands } } };
      case "program.models":
        if (!one) return none;
        await waits(this.asks);
        return { ok: { models: { program: args.program, revision: one.program.revision, models: [{ model: "opus", name: "Opus" }, { model: "sonnet", name: "Sonnet" }], default: "opus" } } };
      case "program.install":
        if (!one) return none;
        if (one.isInstalling) return { refusal: { class: "conflict", reason: "program_being_installed", message: "The program is being installed.", stage: "handler" } };
        one.isInstalling = true;
        await waits(this.installs);
        one.isInstalling = false;
        if (this.away) return nowhere;
        one.stands = { is: "available", version: VERSION, account: { is: one.program.command.startsWith("cyfr-opencode") ? "unknown" : "signed_out" } };
        return { ok: { done: { program: args.program, did: "installed", version: VERSION } } };
      case "program.session": {
        const { open } = args.act;
        // What is done at a terminal that is open is the home's.
        if (!one || !open) return one ? undefined : none;
        const session = this.#opens({ columns: open.columns, rows: open.rows }, (at) => {
          at.writes(open.sign_in === undefined ? "$ " : (LOGINS.find(({ program }) => program === args.program)?.writes ?? "Sign in here.\n").replaceAll("\n", "\r\n"));
          let typed = "";
          // Whoever sends the code is signed in, and the login ends by itself.
          at.typed = (text) => {
            typed += text;
            at.writes(text);
            if (open.sign_in === undefined || !typed.includes("\r")) return;
            one.stands = { ...one.stands, account: { is: "signed_in", plan: PLAN } };
            at.ends("It ended.");
          };
        });
        one.program.sessions = [{ session, way: "terminal", state: "open", opened_at: Date.now() }, ...one.program.sessions];
        return { ok: { opened: { session, revision: one.program.revision } } };
      }
      default:
        return undefined;
    }
  }
}
