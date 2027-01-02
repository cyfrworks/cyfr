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
/** The models each program lists, by its driver, and the one it takes where none is chosen. */
const MODELS: Record<string, { models: { model: string; name: string }[]; default: string }> = {
  "cyfr-claude-code": { models: [{ model: "opus", name: "Opus" }, { model: "sonnet", name: "Sonnet" }], default: "opus" },
  "cyfr-codex": { models: [{ model: "gpt-5.2-codex", name: "GPT-5.2 Codex" }, { model: "gpt-5.2", name: "GPT-5.2" }], default: "gpt-5.2-codex" },
};
/** What a program that is installed names as its version, and the plan that whoever signs in has. */
const [VERSION, PLAN] = ["2.1.358", "Max"];

export class StubPrograms {
  readonly #all: { program: Json; stands: StubStands; isInstalling?: boolean; folder?: string; signsIn?: AtTerminal }[];
  readonly #opens: Opens;
  /** Whether a session is over, by its name. */
  readonly #isOver: (session: string) => boolean;
  /** How long an installer takes, or what it goes on until, and how long a program that is asked. */
  installs: number | Promise<void> = 600;
  asks = 120;
  /** Nothing that runs programs is there. */
  away = false;
  /** What the next installer writes as it fails, and what a program writes that does not say how it stands. */
  fails: string | undefined;
  silent: string | undefined;
  #folders = 0;
  #revision = 0;

  constructor(all: readonly StubProgram[], opens: Opens, isOver: (session: string) => boolean) {
    [this.#opens, this.#isOver] = [opens, isOver];
    this.#all = all.map(({ program, command, ...stands }) => ({ program: this.#made({ program, command, way: "brain", folder: { kept: { megabytes: 5120 } } }), stands }));
  }

  #made({ environment = [], keys = [], ...args }: Json): Json {
    return { ...args, environment: environment.map(({ name }: Json) => name), keys: keys.map(({ provider }: Json) => provider), revision: ++this.#revision, sessions: [], ended: [] };
  }

  /** Has `program` stand so from now on, whatever it said before: a sign-in ends at its maker's at any time, and nobody here is told. */
  standsAs(program: string, stands: StubStands): void {
    const one = this.#all.find((one) => one.program.program === program);
    if (one) one.stands = stands;
  }
  /** How `program` stands, or nothing where it is not there. */
  standsOf(program: string): StubStands | undefined {
    return this.#all.find((one) => one.program.program === program)?.stands;
  }

  /** What its home refuses of `op` before anybody is asked to sign for it: there is one program of a name. */
  refuses(op: string, args: Json): Json | undefined {
    const isTaken = op === "program.create" && this.#all.some(({ program }) => program.program === args.program);
    return isTaken ? { refusal: { class: "conflict", reason: "program_exists", message: "You have a program of this name already.", stage: "handler" } } : undefined;
  }

  /** What the folder is called that `one` keeps now. One that is emptied keeps another. */
  #folderOf(one: { folder?: string }): string {
    return (one.folder ??= `fld_${String(++this.#folders).padStart(32, "0")}`);
  }

  /** What `op` is answered, or nothing where it is no operation of theirs. */
  async answers(op: string, args: Json): Promise<Json | undefined> {
    const one = this.#all.find(({ program }) => program.program === args.program);
    const waits = (ms: number) => new Promise((done) => setTimeout(done, ms));
    const none = { refusal: { class: "not_found", reason: "no_such_program", message: "You have no such program.", stage: "handler" } };
    const installing = { refusal: { class: "conflict", reason: "program_being_installed", message: "The program is being installed.", stage: "handler" } };
    const nowhere = { refusal: { class: "unavailable", reason: "locus_unavailable", message: "Nothing can run just now.", stage: "handler" } };
    switch (op) {
      case "program.list":
        return { ok: { programs: { programs: this.#all.map(({ program }) => ({ ...program, sessions: program.sessions.filter(({ session }: Json) => !this.#isOver(session)) })) } } };
      case "program.create":
        if (one) return this.refuses(op, args);
        this.#all.push({ program: this.#made(args), stands: { is: "missing" } });
        return { ok: { created: { program: args.program, revision: this.#revision } } };
      case "program.delete":
        if (!one) return none;
        if (one.program.revision !== args.seen) return { refusal: { class: "conflict", reason: "program_changed", message: "The program was changed in the meantime. Look at it again.", stage: "handler" } };
        this.#all.splice(this.#all.indexOf(one), 1);
        return { ok: { deleted: { program: args.program } } };
      case "program.status":
        if (!one) return none;
        // That one is being installed is the home's to say, and the program is asked nothing.
        if (one.isInstalling) return { ok: { status: { program: args.program, revision: one.program.revision, is: "installing", installs: false, updates: false } } };
        await waits(this.asks);
        if (this.silent !== undefined && !this.away) return { ok: { unanswered: { program: args.program, why: "failed", says: this.silent } } };
        return this.away ? nowhere : { ok: { status: { program: args.program, revision: one.program.revision, installs: one.stands.is === "missing", updates: one.stands.is !== "missing", ...one.stands } } };
      case "program.models":
        if (!one) return none;
        if (one.isInstalling) return installing;
        await waits(this.asks);
        return { ok: { models: { program: args.program, revision: one.program.revision, ...(MODELS[String(one.program.command).split(" ")[0] ?? ""] ?? MODELS["cyfr-claude-code"]) } } };
      case "program.install":
        if (!one) return none;
        if (one.isInstalling) return installing;
        // What is open at its terminal goes on.
        if (one.program.sessions.some(({ session }: Json) => !this.#isOver(session))) return { refusal: { class: "conflict", reason: "program_in_use", message: "Its terminal is open. End it first.", stage: "handler" } };
        one.isInstalling = true;
        await (typeof this.installs === "number" ? waits(this.installs) : this.installs);
        one.isInstalling = false;
        if (this.away) return nowhere;
        if (this.fails !== undefined) {
          const says = this.fails;
          this.fails = undefined;
          return { ok: { not_done: { program: args.program, why: "failed", says } } };
        }
        // What is signed in to stays so in its folder, whichever version is there.
        const { is, version, account = { is: one.program.command.startsWith("cyfr-opencode") ? "unknown" : "signed_out" } } = one.stands;
        one.stands = { is: "available", version: VERSION, account };
        return { ok: { done: { program: args.program, did: is === "missing" ? "installed" : version === VERSION ? "unchanged" : "updated", version: VERSION } } };
      // How much is in it is known while something of it runs.
      case "program.folder": {
        if (!one) return none;
        if (!("kept" in one.program.folder)) return { refusal: { class: "conflict", reason: "program_keeps_no_folder", message: "The program keeps no folder: what it writes is gone as each session ends. Change it to keep one first.", stage: "handler" } };
        const runs = one.program.sessions.some(({ session }: Json) => !this.#isOver(session));
        return { ok: { folder: { program: args.program, folder: this.#folderOf(one), megabytes: one.program.folder.kept.megabytes, ...(runs && { bytes: one.stands.is === "missing" ? 0 : 342_000_000 }) } } };
      }
      case "program.empty":
        if (!one) return none;
        if (this.#folderOf(one) === args.seen) {
          delete one.folder;
          one.stands = { is: "missing" };
        }
        return { ok: { emptied: { program: args.program } } };
      case "program.session": {
        const { open } = args.act;
        // What is done at a terminal that is open is the home's.
        if (!one || !open) return one ? undefined : none;
        if (one.isInstalling) return installing;
        if (this.away) return nowhere;
        // There is one sign-in of a program at a time.
        if (open.sign_in !== undefined) one.signsIn?.ends("It was closed.");
        const session = this.#opens({ columns: open.columns, rows: open.rows }, (at) => {
          if (open.sign_in !== undefined) one.signsIn = at;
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
