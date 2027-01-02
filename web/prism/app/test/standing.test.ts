// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page knows of a program, from its list, what the program says and
// what is done with it, in every order.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Program } from "../src/gen/program.ts";
import { type Came, type Course, type Models, type Stands, type Step, after, aquaStands, cameOf, isReady, isSet, isStale, isThere, listedAt, mayAnswer, nextOf, says, standingOf, standsBy, unansweredBy } from "../src/standing.ts";
import { addedBy, adds, KNOWN } from "../../shared/src/setups.ts";

const program = (revision = 1, more: Partial<Program> = {}): Program => ({ program: "claude-code", way: "brain", command: "cyfr-claude-code claude", revision, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [], ...more });
const heard = (...steps: Step[]) => steps.reduce(after, listedAt(1));
const ready: Stands = { state: "signed_in", plan: "Max", version: "1" };
const saw = (nth: number, stands: Stands, revision = 1, at = 0): Step => ({ saw: nth, as: { revision, stands, at } });
/** How it stands by what was heard, in the word, the button and what is said beside them. */
const reads = (is: Course, of = program()) => {
  const stands = standingOf(is, of);
  return [says(stands, of).word, nextOf(stands, of, false)?.says, stands.came?.says];
};

test("in every order of two looks, an act, what its person did at its terminal and a change elsewhere, a page shows nothing that was read before any of them, and ends with how the program stands", () => {
  let count = 0;
  const follows = (moves: string[], isDone: boolean) => {
    // What the home has: at which revision the program is, and the nth way in which it stands. Each thing that is done makes that another.
    const home = { revision: 1, nth: 1 };
    let is = listedAt(1);
    let nth = 0;
    /** The look on its way, with what the home read for it. One goes at a time, also where nobody waits for it any more. */
    let look: { nth: number; read?: { revision: number; nth: number } } | undefined;
    let act: { nth: number; isMade?: boolean } | undefined;
    /** The lists on their way, by the revision each has. */
    const lists: number[] = [];
    /** How the home stood as the page was last told of something that was done: nothing older is shown. */
    let since = 0;
    let looked = 0;
    let came: Came | undefined;
    const steps = (step: Step) => {
      is = after(is, step);
      const shown = standingOf(is, program(is.revision));
      // As it is asked once more, what is known of it is said to be of before.
      if (shown.version !== undefined && !shown.isAsked && !act) assert.ok(Number(shown.version) >= since, `${moves}: version ${shown.version} was read before ${since}`);
      assert.deepEqual(shown.came, act ? undefined : came, `${moves}: what came of the act`);
      if (act) assert.equal(shown.state, "installing");
    };
    const goes = () => {
      if (look || !is.isOwed || is.acts !== undefined) return;
      look = { nth: ++nth };
      looked++;
      steps({ looks: look.nth });
    };
    const MOVES: Record<string, () => void> = {
      // The page wants to know, where it has not for a while.
      wants: () => isStale(is, 1e12) && steps({ wanted: true }),
      // The home answers the look as the program stands now, and the answer arrives.
      reads: () => void (look && !look.read && (look.read = { ...home })),
      arrives: () => {
        if (!look) return;
        const { nth, read = home } = look;
        look = undefined;
        // It may tell of a change before the list does: that is another program, of which nothing was done here.
        if (is.looks === nth && read.revision > is.revision) came = undefined;
        steps(saw(nth, { ...ready, version: String(read.nth) }, read.revision));
      },
      // It comes back without having asked it: nothing that runs programs was there. What it was to look at is looked at after all.
      misses: () => {
        if (!look) return;
        const { nth } = look;
        look = undefined;
        steps({ saw: nth });
      },
      // An install begins, the home makes it, and its answer arrives.
      begins: () => {
        if (act) return;
        [act, came] = [{ nth: ++nth }, undefined];
        steps({ acts: act.nth });
      },
      makes: () => void (act && !act.isMade && ((act.isMade = true), home.nth++)),
      ends: () => {
        if (!act) return;
        const { nth, isMade } = act;
        if (!isMade) home.nth++;
        act = undefined;
        since = home.nth;
        came = isDone ? undefined : { says: "no" };
        steps({ did: nth, came });
      },
      // Its person signs in at its terminal.
      signs: () => {
        since = ++home.nth;
        came = undefined;
        steps({ changed: true });
      },
      // Another window changes the program, and the page's list has it some time after.
      changes: () => {
        home.nth++;
        lists.push(++home.revision);
      },
      lists: () => {
        const revision = lists.shift();
        if (revision === undefined) return;
        if (revision > is.revision) came = undefined;
        steps({ listed: revision });
      },
    };
    const move = (one: string) => {
      (MOVES[one] as () => void)();
      goes();
    };
    move("wants");
    for (const one of moves) move(one);
    for (let turn = 0; look || act || lists.length > 0; turn++) {
      assert.ok(turn < 20, `${moves}: it comes to rest`);
      move(lists.length > 0 ? "lists" : act ? "ends" : "arrives");
    }
    const { state, version, isAsked, came: said } = standingOf(is, program(home.revision));
    // Of a change elsewhere the page hears by its list alone: it is asked again for that.
    assert.deepEqual([state, version, isAsked, said, is.revision], ["signed_in", String(home.nth), false, came, home.revision], `${moves}`);
    assert.ok(looked <= 2 + moves.length, `${moves}: ${looked} looks`);
    count++;
  };
  const all = ["wants", "reads", "arrives", "misses", "begins", "makes", "ends", "signs", "changes", "lists"];
  const goesOn = (moves: string[], left: number) => {
    for (const isDone of [true, false]) follows(moves, isDone);
    if (left > 0) for (const move of all) goesOn([...moves, move], left - 1);
  };
  goesOn([], 5);
  assert.equal(count, 2 * [0, 1, 2, 3, 4, 5].reduce((sum, length) => sum + all.length ** length, 0));
});

test("what came of the last act is said beside how a program stands, and never in its place", () => {
  const not = (why: "failed" | "signed_out" | "unsupported") => cameOf({ not_done: { program: "claude-code", why, says: "log in" } }, "Claude Code") as Came;
  // One that is ready is so after an update that came to nothing, whatever it was.
  for (const came of [not("failed"), not("signed_out"), not("unsupported"), { says: "Its terminal is open. End it first." }]) {
    const is = heard({ looks: 1 }, saw(1, ready), { acts: 2 }, { did: 2, came }, { looks: 3 }, saw(3, ready));
    assert.deepEqual(reads(is), ["Ready · Max", undefined, came.says]);
    // It is gone with the next act, with what its person does at the program, and with another revision.
    for (const next of [{ acts: 4 }, { changed: true }, { listed: 2 }] as Step[]) assert.equal(standingOf(after(is, next), program()).came, undefined);
  }
  // It says what helps, as far as that is known.
  for (const [state, why, next] of [["missing", "failed", "Install again"], ["missing", "unsupported", undefined], ["outdated", "failed", "Update"], ["outdated", "signed_out", "Sign in"], ["outdated", "unsupported", undefined], ["signed_out", "signed_out", "Sign in"]] as const) {
    assert.deepEqual(reads(heard({ looks: 1 }, saw(1, { state }), { acts: 2 }, { did: 2, came: not(why) }, { looks: 3 }, saw(3, { state }))).slice(1), [next, not(why).says], `${state}, ${why}`);
  }
});

test("an update that found nothing newer says so beside how the program stands, until it is looked at anew", () => {
  const did = (did: "installed" | "updated" | "unchanged" | "unknown", was?: Stands["state"]) => cameOf({ done: { program: "claude-code", did } }, "Claude Code (work)", was);
  for (const one of ["installed", "updated", "unknown"] as const) assert.equal(did(one), undefined);
  const is = heard({ looks: 1 }, saw(1, ready), { acts: 2 }, { did: 2, came: did("unchanged", "signed_in") }, { looks: 3 }, saw(3, ready));
  assert.deepEqual([reads(is), reads(after(after(is, { wanted: true }), { looks: 4 }))[2]], [["Ready · Max", undefined, "Claude Code (work) is up to date."], undefined]);
  // One that is too old still is not said to be up to date, and is no failed install.
  assert.equal(did("unchanged", "outdated")?.says, "No newer version of Claude Code (work) was found.");
  assert.equal(nextOf({ state: "missing", isAsked: false, came: did("unchanged") }, program(), false)?.says, "Install");
});

test("a program is known at its revision, and of one that was emptied nothing is known any more", () => {
  const is = heard({ looks: 1 }, saw(1, ready));
  // A page with a later list knows nothing of it. One with an earlier list has it as it is now.
  assert.deepEqual([reads(is, program(2))[0], reads(after(is, { listed: 2 }))[0]], ["Checking…", "Checking…"]);
  assert.deepEqual(reads(heard({ looks: 1 }, saw(1, ready, 5)), program(3))[0], "Ready · Max");
  // A list that was read before says nothing new.
  assert.equal(after(is, { listed: 1 }), is);
  assert.deepEqual([reads(after(is, { changed: true }))[0], standingOf(after(is, { changed: true }), program()).version, standingOf(after(is, { changed: true, isBare: true }), program()).version], ["Checking…", "1", undefined]);
  // Where nobody could ask it, it is to be asked still, and what is known of it is said to be of before.
  const not = after(after(after(is, { changed: true }), { looks: 2 }), { saw: 2 });
  assert.deepEqual([reads(not)[0], not.isOwed, reads([{ looks: 3 } as Step, saw(3, { state: "signed_out" })].reduce(after, not))[0]], ["Checking…", true, "Needs sign-in"]);
  assert.equal(reads(is, program(1, { folder: { scratch: {} } }))[0], "Keeps no folder");
});

test("what a program said is taken for how it stands for ten minutes, and for half a minute where its person has still something to do for it", () => {
  for (const [state, minutes] of [["signed_in", 10], ["key", 10], ["blocked", 10], ["signed_out", 0.5], ["missing", 0.5], ["unknown", 0.5], ["no_answer", 0.5], ["installing", 0]] as const) {
    const is = heard({ looks: 1 }, saw(1, { state }, 1, 1_000));
    const at = 1_000 + minutes * 60_000;
    assert.deepEqual([isStale(is, at), isStale(is, at + 1)], [minutes === 0, true], state);
    // While it is asked, or something is done with it, nobody asks for more.
    for (const step of [{ wanted: true }, { looks: 2 }, { acts: 2 }] as Step[]) assert.equal(isStale(after(is, step), at + 1), false);
  }
});

test("in every order of what an Aqua answers, what is done with its program here and elsewhere, and when the home is heard, one that cannot say whether it is signed in is ready for as long as it answered as whom it is signed in, and not before: and in any other state it stands by its own word, for as long as that is taken", () => {
  const unknown: Stands = { state: "unknown" };
  /** Every other way in which a program may stand, and whether that is asked about again after a minute. */
  const OTHERS: Partial<Record<Stands["state"], boolean>> = { signed_out: true, missing: true, outdated: true, no_answer: true, unsaid: true, unversioned: true, installing: true, blocked: false, signed_in: false, key: false };
  let count = 0;
  const follows = (moves: string[], isLooking: boolean, other: Stands["state"]) => {
    // Whether it answered is the home's to say: no more once somebody was at its terminal or changed it, and still after it was brought up to date.
    const home = { isAnswered: false, revision: 1, state: "unknown" as Stands["state"] };
    /** What happened when: whoever may be signed in since became another, by what was done here, and by each revision. */
    let now = 0;
    let another = 0;
    const revised = [0, 0];
    /** When the home said last that it answered, of what came by now. */
    let answered = -1;
    let is = heard({ looks: 1 }, saw(1, unknown));
    let nth = 1;
    /** What is on its way, each with what the home said to it. They come in their order, and one that nobody waits for any more too. */
    const ways: { nth: number; of: "look" | "crew" | "models"; said?: { at: number } & typeof home }[] = [];
    let act: number | undefined;
    const asks = () => {
      ways.push({ nth: ++nth, of: "crew" });
      is = after(is, { crew: nth });
    };
    const step = (one: Step) => {
      is = after(is, one);
      if (is.isOwed && is.acts === undefined) {
        ways.push({ nth: ++nth, of: "look" });
        is = after(is, { looks: nth });
      }
    };
    const tells = (one: (typeof ways)[number] | undefined) => void (one && (one.said = { at: now, ...home }));
    const MOVES: Record<string, () => void> = {
      answers: () => void (home.state === "unknown" && (home.isAnswered = true)),
      // In another window its person signs out, or takes it away, and is back as somebody else the next time. No revision tells of that.
      turns: () => Object.assign(home, { state: home.state === "unknown" ? other : "unknown", isAnswered: false }),
      signs: () => {
        home.isAnswered = false;
        another = now;
        step({ changed: true });
      },
      changes: () => {
        home.isAnswered = false;
        revised[++home.revision] = now;
      },
      begins: () => act === undefined && ((act = ++nth), step({ acts: act })),
      ends: () => {
        if (act === undefined) return;
        const did = act;
        act = undefined;
        step({ did });
      },
      looks: asks,
      names: () => {
        ways.push({ nth: ++nth, of: "models" });
        is = after(is, { asks: nth });
      },
      // The home says what it was asked first, or last: nobody waits for the other.
      says: () => tells(ways.find(({ said }) => said === undefined)),
      tells: () => tells(ways.findLast(({ said }) => said === undefined)),
      arrives: () => {
        const one = ways.shift();
        if (!one) return;
        const { at, isAnswered, revision, state } = one.said ?? { at: now, ...home };
        if (one.of === "crew") {
          if (isAnswered) answered = Math.max(answered, at);
          return step({ heard: one.nth, isAnswered });
        }
        // Whoever was seen to be out, or gone, may be another as they are back.
        const isOut = state !== "unknown";
        if (one.of === "models") {
          if (isOut && is.models?.asked === one.nth && is.stands?.state === "unknown") another = Math.max(another, at);
          return step({ named: one.nth, ...(isOut && { why: { state } }) });
        }
        const isCurrent = is.looks === one.nth;
        if (isCurrent && isOut) another = Math.max(another, at);
        step(saw(one.nth, { state }, revision));
        // Whoever looks at it has the home say that too.
        if (isCurrent && !isOut) asks();
      },
    };
    const moved = (move: string) => {
      now++;
      (MOVES[move] as () => void)();
      const { state, isAsked } = standingOf(is, program());
      if (isAsked || act !== undefined) return;
      if (state === "answered") assert.ok(answered >= Math.max(another, revised[is.revision] as number), `${moves}, ${other}: it answered as another`);
      // How long it is taken for that goes by how it stands, and by nothing that was heard of another state.
      if (is.looks === undefined) assert.equal(isStale(is, 60_000), state === "unknown" || OTHERS[state] === true, `${moves}, ${other}: ${state}`);
    };
    if (isLooking) step({ wanted: true });
    for (const move of moves) moved(move);
    for (let turn = 0; ways.length > 0 || act !== undefined; turn++) {
      assert.ok(turn < 30, `${moves}: it comes to rest`);
      moved(act !== undefined ? "ends" : "arrives");
    }
    // The page looks once more as its person comes back.
    step({ wanted: true });
    while (ways.length > 0) moved("arrives");
    const { state, isAsked } = standingOf(is, program());
    assert.deepEqual([state, isAsked], [home.isAnswered ? "answered" : home.state, false], `${moves}, ${other}`);
    count++;
  };
  const all = ["answers", "turns", "signs", "changes", "begins", "ends", "looks", "names", "says", "tells", "arrives"];
  const goesOn = (moves: string[], left: number, other: Stands["state"]) => {
    for (const isLooking of [true, false]) follows(moves, isLooking, other);
    if (left > 0) for (const move of all) goesOn([...moves, move], left - 1, other);
  };
  const orders = (most: number) => 2 * Array.from({ length: most + 1 }, (_, length) => all.length ** length).reduce((sum, one) => sum + one, 0);
  const [first, ...others] = Object.keys(OTHERS) as Stands["state"][];
  goesOn([], 5, first as Stands["state"]);
  for (const other of others) goesOn([], 3, other);
  assert.equal(count, orders(5) + others.length * orders(3));
  // It is said as any that is ready is, asked about as seldom, and offers nothing more to do.
  const ready = heard({ looks: 1 }, saw(1, unknown), { crew: 2 }, { heard: 2, isAnswered: true });
  assert.deepEqual([reads(ready), isStale(ready, 60_000)], [["Ready", undefined, undefined], false]);
  assert.equal(reads(heard({ looks: 1 }, saw(1, unknown), { crew: 2 }))[0], "Checking…");
  // Where that could not be read, it is as it was.
  assert.deepEqual([{ crew: 2 }, { crew: 3 }].map((_, nth) => reads([...(nth ? [{ crew: 2 }, { heard: 2, isAnswered: true }] : []), { crew: 3 }, { heard: 3 }].reduce((is, step) => after(is, step as Step), heard({ looks: 1 }, saw(1, unknown))))[0]), ["Sign-in unconfirmed", "Ready"]);
});

test("the models a program lists go with how it stood as it was asked for them", () => {
  const lists: Models = { program: "claude-code", revision: 1, models: [{ model: "opus", name: "Opus" }] };
  const unknown: Stands = { state: "unknown" };
  const signedOut = unansweredBy({ program: "claude-code", why: "signed_out", says: "no" });
  const of = (...steps: Step[]) => heard({ looks: 1 }, saw(1, unknown), ...steps);
  assert.deepEqual(of({ asks: 2 }, { named: 2, models: lists }).models, { asked: 2, lists });
  // It says by that what it could not as it was asked whether it is signed in.
  assert.equal(reads(of({ asks: 2 }, { named: 2, why: signedOut }))[0], "Needs sign-in");
  // Asked before its person signed in, or before it was asked anew, it says nothing any more. Nor does one that comes after a later one.
  for (const since of [[{ changed: true }], [{ acts: 3 }], [{ listed: 2 }], [{ looks: 3 }, saw(3, unknown)], [{ asks: 3 }]] as Step[][]) {
    const is = of({ asks: 2 }, ...since);
    assert.equal(after(is, { named: 2, models: lists }), is, JSON.stringify(since));
    assert.equal(after(is, { named: 2, why: signedOut }), is, JSON.stringify(since));
  }
  const installed = of({ acts: 2 }, { asks: 3 }, { did: 2 });
  assert.equal(after(installed, { named: 3, models: lists }), installed);
  // Those it listed are there until it lists others, as long as it stands the same.
  const old = of({ asks: 2 }, { named: 2, models: lists }, { looks: 3 }, saw(3, unknown));
  assert.deepEqual([old.models, after(old, { asks: 4 }).models?.lists, after(old, { changed: true }).models], [{ asked: 2, lists, isOld: true }, lists, undefined]);
  assert.equal(of({ asks: 2 }, { named: 2, models: lists }, { looks: 3 }, saw(3, { state: "signed_out" })).models, undefined);
});

test("an Aqua stands in one of a few named ways, by what it uses and how that stands, and nothing is said of one that could not be read", () => {
  const stands = (is: Stands, isAsked = false) => ({ ...is, isAsked });
  const uses = { is: { program: "claude-code" } };
  const of = (...args: Parameters<typeof aquaStands>) => {
    const { is, word } = aquaStands(...args);
    return [is, word, isSet(is), mayAnswer(is)];
  };
  assert.deepEqual(of(undefined, undefined, undefined), ["unread", "", undefined, false]);
  // Nobody of the crew is it: that alone is not set up, whatever programs are there.
  assert.deepEqual(of({ is: { nobody: true } }, undefined, undefined), ["unset", "Not set up", false, false]);
  assert.deepEqual(of({ is: { nobody: true } }, program(), stands(ready)), ["unset", "Not set up", false, false]);
  // Whoever is it uses a model that a key goes to, one that none goes to, or one that is asked where nobody here knows.
  assert.deepEqual(of({ is: { asked: "a.example", fits: true, mine: true, lent: [] } }, undefined, undefined), ["ready", "Ready", true, true]);
  assert.deepEqual(of({ is: { asked: "a.example", fits: false, mine: false, lent: [] } }, undefined, undefined), ["cannot", "No key", true, false]);
  assert.deepEqual(of({ is: undefined }, undefined, undefined), ["own", "", true, true]);
  // One that is set up stays so, whether or not its program answers now, or is there at all.
  assert.deepEqual(of(uses, undefined, undefined), ["cannot", "Program removed", true, false]);
  assert.deepEqual(of(uses, program(), undefined), ["away", "Not ready", true, false]);
  assert.deepEqual([aquaStands({ is: { asked: "a.example", fits: false, mine: false, lent: [] } }, undefined, undefined).tone, aquaStands(uses, undefined, undefined).tone], ["warn", "warn"]);
  const ways: [Stands, string, string, boolean][] = [
    [ready, "ready", "Ready", true],
    [{ state: "signed_in", plan: "Max" }, "ready", "Ready", true],
    [{ state: "unknown" }, "unsure", "Sign-in unconfirmed", true],
    [{ state: "no_answer" }, "unsure", "No answer", true],
    [{ state: "signed_out" }, "cannot", "Needs sign-in", false],
    [{ state: "installing" }, "cannot", "Installing…", false],
    [{ state: "asking" }, "asking", "Checking…", false],
  ];
  for (const [is, named, word, may] of ways) assert.deepEqual(of(uses, program(), stands(is)), [named, word, true, may], JSON.stringify(is));
  // As it is asked once more it stands as it did, and says that it is asked.
  assert.deepEqual(of(uses, program(), stands(ready, true)), ["ready", "Checking…", true, true]);
  assert.deepEqual(of(uses, program(), stands({ state: "signed_out" }, true)), ["cannot", "Checking…", true, false]);
});

test("every way a program stands says in the one table whether it is installed, whether it answers, and whether its person has something to do", () => {
  const all = ["asking", "installing", "missing", "blocked", "outdated", "unversioned", "no_answer", "unsaid", "signed_in", "key", "not_needed", "signed_out", "unknown", "answered", "no_folder"] as const;
  const known = { command: "cyfr-claude-code claude" };
  const of = (state: (typeof all)[number]) => ({ state, isAsked: false });
  // What answers is what an Aqua may be set to, whatever colour its word has.
  assert.deepEqual(all.filter((state) => isReady(of(state), known)), ["signed_in", "key", "not_needed", "answered"]);
  // What is installed is there to sign in to.
  assert.deepEqual(all.filter(isThere), ["unsaid", "signed_in", "key", "not_needed", "signed_out", "unknown", "answered"]);
  // What its person may have put right elsewhere is asked again after half a minute, and what answers after ten.
  const stale = (state: (typeof all)[number], after: number) => isStale({ ...listedAt(1), stands: { state, at: 0 } }, after);
  assert.deepEqual(all.filter((state) => state !== "installing" && stale(state, 31_000)), ["missing", "outdated", "unversioned", "no_answer", "unsaid", "signed_out", "unknown"]);
  assert.deepEqual(all.filter((state) => !stale(state, 601_000)), []);
  // One that answers without a sign-in is ready though it cannot say whether it is signed in.
  assert.equal(isReady(of("unknown"), { command: "cyfr-opencode opencode" }), true);
});

test("what a program says of itself is one way of standing", () => {
  assert.deepEqual(standsBy({ program: "claude-code", revision: 1, is: "available", installs: false, updates: true }), { state: "unsaid", version: undefined, plan: undefined, isInstallable: true });
});

test("a call that one press makes is known from one that a person filled in, if only by what they left empty", () => {
  for (const known of KNOWN) for (const name of [known.name, `${known.name}-2`, `${known.name}-13`]) assert.equal(addedBy(JSON.parse(JSON.stringify(adds(known, name)))), known);
  const [known] = KNOWN as [(typeof KNOWN)[number]];
  const args = adds(known, known.name);
  for (const more of [{ hosts: ["api.anthropic.com"] }, { environment: [] }, { keys: [] }, { folder: { kept: { megabytes: 64 } } }, { folder: { scratch: {} } }, { way: "terminal" }, { command: `${known.command} --debug` }, { program: "work" }, { program: `${known.name}-0` }, { program: 1 }]) assert.equal(addedBy({ ...args, ...more }), undefined, JSON.stringify(more));
});
