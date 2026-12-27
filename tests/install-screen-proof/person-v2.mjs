// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The first person of the CYFR that the V2 install proof set up in its guest
// (run-v2.sh), as their browser does it: an account of theirs at the guest's
// account directory, the setup link `cyfr up` printed, their passkey's
// signature, and the session the home then opens.
//
//   node tests/install-screen-proof/person-v2.mjs < { accounts, name, directory,
//     stand_in, origin, at, token }
//
// `accounts` is the file that keeps the account's keys, `directory` the
// directory as the home names it and `stand_in` where this machine finds it;
// `origin` is the home's own address and `at` where this machine finds that;
// `token` is the setup link's. It answers one line of JSON, what each step came
// to, with no key, cookie or token in it, and exits 1, saying why, where a
// step that has to be done was refused.
//
//   node tests/install-screen-proof/person-v2.mjs again < { accounts, name, origin, at }
//
// signs that same account in once more, and answers who the home says it is:
// the person, their athanor, and whether they administer the home.

import { readFileSync } from "node:fs";

import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home, Refused } from "../lib/home.mjs";

/** How a home refused what `asks` asked of it, as its status and its reason, or `done`. */
async function answered(asks) {
  try {
    await asks();
    return "done";
  } catch (why) {
    if (!(why instanceof Refused)) throw why;
    return `${why.status} ${why.rejection.reason ?? "with no reason"}`;
  }
}

const who = async (session) => (await session.call("athanor.get", {})).athanor;

/** Who the account `name` is at its home, by a sign-in of its own. */
async function signsInAgain({ accounts, name, origin, at }) {
  const { person, athanor, administrator } = await who(await new Home({ origin, at }).signIn(accountsIn(accounts)[name]));
  if (!person || !athanor) throw new Error("the home does not say who is signed in");
  return { person, athanor, administrator };
}

/** What each step of the first person's came to, by the setup link's `token`. */
async function setsUp({ accounts, name, directory, stand_in, origin, at, token }) {
  const [account, stranger] = accountsOf(accounts, directory, [name, `${name}-stranger`]);
  for (const one of [account, stranger]) await published(stand_in, one);
  const home = new Home({ origin, at });

  const before = await answered(() => home.signIn(account));
  const session = await home.setUp(account, token);
  const first = await who(session);
  const again = await who(await home.signIn(account));
  return {
    // Nobody is let in before the link is used, nor by it a second time.
    before,
    spent: await answered(() => home.setUp(stranger, token)),
    cookie: home.cookieName,
    administrator: first.administrator,
    // The session's own, and the one a later sign-in by the account alone opens.
    same: Boolean(first.person) && first.person === again.person && first.athanor === again.athanor,
    without: await answered(() => who(home.session("", account))),
    forged: await answered(() => who(home.session(session.cookie.split("").reverse().join(""), account))),
  };
}

try {
  const steps = process.argv[2] === "again" ? signsInAgain : setsUp;
  console.log(JSON.stringify(await steps(JSON.parse(readFileSync(0, "utf8")))));
} catch (why) {
  console.error(`person: ${why.message}`);
  process.exit(1);
}
