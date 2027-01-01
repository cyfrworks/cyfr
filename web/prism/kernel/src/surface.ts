// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface: the host says what is asked, one thing
// at a time, and this shows it in the kernel's own dialogs and hands back
// what its person chose. The host decides what is asked next and whether an
// answer counts, by its own guard, and which calls a form may make: nothing
// here is more than a wish.

import { KEYRING_LOCKED, account, idEnd, quoted } from "../../shared/src/names.ts";
import { Asking } from "./asking.ts";
import { CardDialog, secondsTo } from "./card.ts";
import { el } from "./dom.ts";
import { AT_WORK, FormDialog, field, line } from "./form.ts";
import { Forms, SHARE } from "./forms.ts";
import type { Guard } from "./guard.ts";
import type { Home } from "./home.ts";
import { type Outcome, undone } from "./outcome.ts";
import { showOwn } from "./own.ts";
import { refused } from "./wire/rejection.ts";
import type { AccountFace, Failure, FormName, FromSurface, HomeFace, HomeRow, HostPage, Notice, Request, Showing, Submission, ToSurface } from "./wire/surface.ts";

/** What is said while the system asks whether its person is there, for as long as the card may be answered. Closing this window ends that, and the card is asked again. */
const PRESENCE = "Your computer asks whether it is you. If you see no such window, close this one and sign again.";
/** What is said once they were there: the computer asks no more, and the card is signed. */
const SIGNED = "Signed. Waiting for your CYFR.";
/** What is said of an answer the host did not take: something moved or came between as it was given. */
const NOT_TAKEN = "Something moved as you pressed. Press it again.";
/** What a page comes to that the host shows again as it was, and says nothing of. */
const AS_IT_WAS = () => refused("conflict", "shown_again", "");
/** What a call comes to whose form is gone: nobody is there to be told. */
const GONE = () => refused("cancelled", "form_closed", "");

/** How long a sign-in may take, as the host counts it (`native_sign_in.json`, `attempt_ms`). */
const SIGN_IN_LASTS = "ten minutes";
/** Why a sign-in came to nothing, and what to do about it. */
const FAILED: Record<Failure, string> = {
  not_answered: "You did not sign in in your browser. Try again when you are ready.",
  expired: `That took longer than ${SIGN_IN_LASTS}. Try again.`,
  not_listed: "Your account does not list this computer. Try again, and confirm in your browser that both show the same code.",
  not_trusted: "The record of your account does not hold together, so this app does not go by it. Nobody was signed in.",
  unreachable: "Your account’s record could not be read. This app goes on trying.",
  no_key: "This computer has no keyring that this app can keep your key in, so nobody can sign in here. Use CYFR in your browser.",
  key_locked: "Your computer’s keyring is locked. Unlock it, then try again.",
  lock_unwatched: "This app cannot tell when this computer is locked, so it signs nothing here. Use CYFR in your browser.",
  other_account: "Your browser came back with another account than this one. Try again with this one, or use another.",
  key_unopened: "This app’s key does not open on this computer, as after you moved to a new one. Sign in again, and it gets a new key.",
  unread: "What this app kept on this computer could not be read. Sign in again, then add your CYFRs again.",
};

/** How a home stands, in words. */
const STANDS: Record<HomeRow["state"], string> = {
  live: "connected",
  lost: "reconnecting…",
  locked: "locked, as this computer is",
  key_locked: "your keyring is locked",
  mismatch: "of another version than this app",
  signed_out: "not let in",
};

/** What there is to say of a home beside that, by its name, and what its person can do from here where that is not to open it. */
const NOTES: Record<string, [said: string, does?: "again" | "browser" | "open"]> = {
  waits: ["It waits for you to let this computer in.", "browser"],
  later: ["It cannot let this computer in now, and is asked again."],
  untrusted: ["Its certificate is none that this computer trusts, so nothing is sent there."],
  elsewhere: ["It says that it is at another address than this one, so this computer does not sign in there. Whoever runs it can put that right."],
  refused: ["It did not let this computer in.", "again"],
  ended: ["This CYFR no longer lets this computer in.", "again"],
  no_home: ["What answers at this address is no CYFR.", "again"],
  other_directory: ["Whoever uses it has their account elsewhere. This app cannot sign in there.", "browser"],
  app_older: ["This app is older than it. Update this app.", "browser"],
  home_older: ["It is older than this app. Update it with “cyfr update”, where it runs.", "browser"],
  unlike: ["It and this app do not match. Update both.", "browser"],
  stopped: ["It stopped again and again on this computer.", "open"],
};
/** What the waiting page says beside the check: how long there is, and what to do where the sign-in was called off in the browser, of which nothing tells the app. */
const CALLED_OFF = `Finish there within ${SIGN_IN_LASTS}. Called it off in the browser? Press Cancel here too.`;
/** What the first window says to whoever has no account: it is got where one signs in. */
const NEWCOMER = "New to CYFR? You get your account there first: an @name of your own, and a passkey.";
/** What the letters behind an account's name are, where its person is asked whether it is theirs: so it is "this" account, which the account's pages call "your" to whoever has just made it. Of an account that holds no name, nothing is said of one. */
const idSaid = ({ id, name }: AccountFace): string => `${quoted(idEnd(id))} is the end of this account’s ID.${name === undefined ? "" : " Its @name can change, the ID never does."}`;
/** What a list with no CYFR in it says: what one is and that this app needs one, and the two ways to one. */
const NO_CYFR_YET = "A CYFR is a workspace for working with AI. It runs on your own computer, or on the computer of someone who invites you. This app only opens CYFRs, so you need one first.";
const INVITED = "Were you invited to one? Paste the link you were given.";
const OWN = "Do you want one of your own? On the computer where it is to live, install the “cyfr” command and run “cyfr up”. Paste the link it prints. The button opens the guide in your browser.";
/** What begins a sign-in is called: with whose account, where this app has one that holds a name. */
const signsIn = (its?: AccountFace): string => (its?.name ? `Sign in as @${its.name}` : "Sign in");
/** What is said of a card that went as its person was looking at it: what became of it, and what that leaves them to do. */
const ENDED: Record<Extract<Notice, { notice: "card" }>["why"], [title: string, sentence: string]> = {
  settled_elsewhere: ["Answered somewhere else", "Nothing more to do here."],
  expired: ["Too late to answer", "Nothing was allowed."],
  withdrawn: ["No longer asked", ""],
};
/** What is said where a card went because its CYFR did, while the system asked for it, and whether it is asked again. */
const lost = (again: boolean): [title: string, sentence: string] => ["Your CYFR is out of reach", `It went out of reach while your computer asked whether it is you. Nothing was signed.${again ? " You are asked again once it is back, if there is still time." : ""}`];
/** What stands over the home's own words for an answer that came to a card that was over. */
const LATE = "Your answer was not taken";
/** What is said of a provider's page that led back to nothing that is open here. */
const NOT_FINISHED = ["That account was not connected", "Connect it again under Settings, Credentials."] as const;
/** What is said once where what changed could not be written on the computer. */
const NOT_KEPT = ["Your last change was not saved", "This app could not write it on this computer, whose disk may be full. It tries again while it is open. If that fails too, the change is gone the next time you open it."] as const;


/** That what its person wrote in threads of `homes` is not sent, and is gone `once` that is so. */
function notSent(homes: string[], once: string): string {
  const names = homes.map((name) => quoted(name));
  const where = [names.slice(0, -1).join(", "), names.at(-1)].filter(Boolean).join(" and ");
  return `You wrote something in ${where} that is not sent yet. It is gone once ${once}.`;
}

/** What is asked of whoever leaves with something not sent, when that is gone, and the yes. */
const LEAVING = { quit: ["Quit CYFR?", "CYFR quits", "Quit"], sign_out: ["Sign out?", "you sign out", "Sign out"] } as const;

/** What each question is called, and its yes. */
const QUESTIONS = { open_link: ["Open this in your browser?", "Open"], download: ["Save this file?", "Save"] } as const;

/** What stands there while a form reads its home. */
const READING: Record<FormName, string> = { secret: "Credential", pair: "Pair a chat", share: SHARE, security: "Security" };

/** What is presented now. */
interface Presented {
  token: string;
  /** What it shows, where it is a page: the same page told again keeps what was typed in it. */
  page?: string;
  /** What a page or a question stands in. */
  form?: FormDialog;
  /** The host has said that it takes an answer. It says so again where it held one back since. */
  armed: boolean;
  /** What says that its person is done with it, where it is a page or a question. */
  no: FromSurface;
  /** An answer to its card is on its way. */
  given?: true;
  /** The host was told that something is typed in its form that goes with it unsaid. */
  typed?: boolean;
  /** Hears what became of what the page sent. */
  taken?: ((outcome: Outcome) => void) | undefined;
  /** Who waits for a call, by its number. */
  calls: Map<number, (outcome: Outcome) => void>;
  /** Says how long there is yet, as time passes. */
  passes?: () => void;
  /** Hears of what the form follows. */
  hears?: { heard(): void; lost(): void } | undefined;
}

/** The surface in this document. `tell` takes what the host says, `answers` hands something back to it, and `looks` is to be called again and again. */
export function surface(guard: Guard, answers: (token: string, answer: FromSurface) => void): { tell(message: ToSurface): void; looks(): void } {
  let now: Presented | undefined;
  /** The number of the last call: each is higher than the one before, whichever form makes it. */
  let last = 0;
  /** Where the address of a CYFR is typed, beside so many that are listed, and what was typed there as the list was replaced. */
  let adding: { address: HTMLInputElement; homes: number; typed: string } | undefined;
  const say = (from: Presented | undefined, answer: FromSurface) => void (from && from === now && answers(from.token, answer));
  const asked = new CardDialog({
    guard,
    shown() {},
    answered(_card, verdict) {
      // What was said of the answer before this one is over.
      asked.waits("");
      if (now) now.given = true;
      say(now, { t: "verdict", verdict });
    },
    // Setting a card aside answers nothing: the host keeps it, and its home hears nothing of it.
    later() {
      if (now) now.given = true;
      say(now, { t: "closed" });
    },
  });
  const asking = new Asking(guard, [asked.dialog], () => undefined, () => {});
  document.body.append(asked.dialog);

  /** Says that its person is done with the form that stands there. The host takes `closed` at any time but while it is at work, and anything else only once its guard is over: so it is said again each time that is, until the form goes. */
  function refuses(): void {
    if (now?.form?.left && (now.no.t === "closed" || now.armed)) say(now, now.no);
  }
  /** Its person is done with a form, unless another of the kernel's follows it at once. */
  const leaves = () => void setTimeout(refuses);

  /** Puts the home that asks on the line above what it asks, which a page of no home has not. */
  function whose(line: HTMLElement, home: HomeFace | null): void {
    line.hidden = home === null;
    line.replaceChildren(...(home ? [el("div", {}, home.name), " ", el("div", {}, home.origin), " ", el("div", { class: "who" }, account(home.account.id, home.account.name))] : []));
  }

  /** Something is presented from here on. The host's guard is not over before the host says so. */
  function holds({ token, rests }: Showing, its: Presented): Presented {
    [its.token, its.armed, its.typed] = [token, false, false];
    guard.awaits(true);
    // The document that the system was asking under may have been another: what is typed on is meant for that all the same.
    if (rests) guard.lends();
    guard.back();
    // Who is signed in is the host's own to know, and stands on the line from the first.
    guard.sure(true);
    return (now = its);
  }

  /** Nothing is presented any more: whoever waited for a call hears that nobody does now, and what was typed is gone. */
  function ends(): void {
    const was = now;
    now = undefined;
    for (const gone of was?.calls.values() ?? []) gone({ refusal: GONE() });
    if (!was?.form) return asked.shut();
    // How something ended that a form had asked for is the host's to say, on a page of its own.
    if (was.form instanceof Forms) was.form.over();
    was.form.goes();
    asking.leave(was.form.dialog);
    was.form.dialog.remove();
  }

  /** Presents something new, in `form` where it is a page or a question. */
  function begins<Form extends FormDialog | undefined>(showing: Showing, form: (mine: Presented) => Form, page?: string): [mine: Presented, form: Form] {
    ends();
    const { token, home } = showing;
    const mine = holds(showing, { token, armed: false, no: { t: "closed" }, calls: new Map(), ...(page === undefined ? {} : { page }) });
    const made = form(mine);
    whose((made ?? asked).whose, home);
    if (made) {
      mine.form = made;
      document.body.append(made.dialog);
      asking.watch(made.dialog);
    }
    return [mine, made];
  }
  const plain = () => new FormDialog(guard, () => {}, leaves);

  /** Whoever sent what stands there hears what became of it. Answers whether anybody did. */
  function comes(outcome: Outcome): boolean {
    const taken = now?.taken;
    if (now) now.taken = undefined;
    taken?.(outcome);
    return taken !== undefined;
  }

  /** Has the page `mine` send `submit`, and resolves to what the host says of it. */
  const sends = (mine: Presented, submit: Submission) =>
    new Promise<Outcome>((resolve) => {
      mine.taken = resolve;
      say(mine, { t: "submit", submit });
    });

  /** Asks the host something for the form `mine`, and resolves to what it came to. */
  const asks = (mine: Presented, request: { t: "call"; op: string; args: Record<string, unknown> } | { t: "copy"; text: string } | { t: "visit" } | { t: "sign_out" }) =>
    new Promise<Outcome>((resolve) => {
      if (mine !== now) return resolve({ refusal: GONE() });
      const id = ++last;
      mine.calls.set(id, resolve);
      say(mine, { ...request, id } as Request);
    });

  /** A key of the page `mine` that sends `submit`, and says in its form why the host would not. */
  const goes = (mine: Presented, form: FormDialog, label: string, submit: Submission) =>
    guard.button(label, () => mine.taken || void sends(mine, submit).then((outcome) => void ("refusal" in outcome && (form.status.textContent = outcome.refusal.message))));

  /** Asks its person for more before the page `mine` sends something, in that page's place. Where they keep it, `again` shows the page as it was: neither is the end of it. */
  function aside(mine: Presented, form: FormDialog, again: () => void, title: string, sentence: string, fields: HTMLElement[], submit: () => Submission, yes: string, no: string): void {
    // What the host tells again is shown again, though it is as it was.
    const told = mine.page ?? "";
    delete mine.page;
    void form.ask(title, sentence, fields, () => sends(mine, submit()), { sends: yes, closes: no }).then(({ state }) => {
      if (state !== "closed" || mine !== now) return;
      mine.page = told;
      again();
    });
  }

  function signIn(mine: Presented, form: FormDialog, page: Extract<HostPage, { page: "sign_in" }>): void {
    const act = (act: Extract<Submission, { page: "sign_in" }>["act"]) => sends(mine, { page: "sign_in", act });
    // Whoever leaves a sign-in that is under way calls it off.
    if (page.step === "waiting" || page.step === "confirm_account") mine.no = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } } };
    const again = () => signIn(mine, form, page);
    /** The account this app has, what begins with another, and what has any of them forgotten here. */
    const held = ({ account: its, others }: { account?: AccountFace; others?: true }) => {
      const forget = its && `Forget ${account(its.id, its.name)} on this computer?`;
      return [
        ...(forget ? [
          el("p", { class: "account" }, account(its.id, its.name)),
          el("div", { class: "beside" },
            goes(mine, form, "Use another account", { page: "sign_in", act: { another: {} } }),
            guard.button("Forget this account", () => aside(mine, form, again, forget, "This app forgets its CYFRs and the key it signed in with. Nothing in them changes. They and your account list this computer until you remove it there.", [], () => ({ page: "sign_in", act: { forget: {} } }), "Forget", "Keep"))),
        ] : []),
        ...(others ? [
          el("p", {}, "The CYFRs of another account are kept on this computer too."),
          guard.button("Forget them", () => aside(mine, form, again, "Forget the other accounts on this computer?", "This app forgets their CYFRs. Nothing in them changes.", [], () => ({ page: "sign_in", act: { forget_others: {} } }), "Forget", "Keep")),
        ] : []),
      ];
    };
    switch (page.step) {
      case "start":
        return void form.ask("Sign in to CYFR", `Your browser opens at ${page.accounts}. Sign in there with your passkey, and you come back here.`, page.account ? held(page) : [el("p", {}, NEWCOMER), ...held(page)], () => act({ start: {} }), { sends: signsIn(page.account), closes: "Close", onward: true });
      case "failed":
        return void form.ask("You are not signed in", FAILED[page.why], held(page), () => act({ start: {} }), { sends: "Try again", closes: "Close", onward: true });
      case "waiting":
        return void form.ask("Go on in your browser", `The page is in your browser, at ${page.accounts}, perhaps in front of this window. If the name or the code is not the same there, press Cancel.`, [el("dl", {}, el("dt", {}, "This computer"), el("dd", {}, page.name), el("dt", {}, "Code"), el("dd", { class: "code" }, page.code)), el("p", {}, CALLED_OFF)], undefined, { closes: "Cancel" });
      case "confirm_account":
        return void form.ask("Is this you?", "This computer is on the account below. If that is yours, this app uses it from now on.", [el("p", { class: "account" }, account(page.account.id, page.account.name)), el("p", {}, idSaid(page.account))], () => act({ confirm: {} }), { sends: "This is me", callsOff: true });
    }
  }

  function homes(mine: Presented, form: FormDialog, page: Extract<HostPage, { page: "homes" }>): void {
    type Act = Extract<Submission, { page: "homes" }>["act"];
    const does = (act: Act): Submission => ({ page: "homes", act });
    const again = () => homes(mine, form, page);
    // What is typed there stays while the list becomes another one, but for a CYFR that came of it.
    const address = line({ required: "", autocapitalize: "none", spellcheck: "false", placeholder: "Paste it here" });
    if (adding && page.homes.length <= adding.homes) address.value = adding.address.value || adding.typed;
    adding = { address, homes: page.homes.length, typed: "" };
    const row = ({ home, name, origin, state, note, waiting, shown }: HomeRow) => {
      const [is, of] = Object.entries(note ?? {})[0] ?? [];
      const [said, may] = NOTES[is ?? ""] ?? [];
      const says = (of as { says?: string } | undefined)?.says;
      const key = (label: string, act: Act) => goes(mine, form, label, does(act));
      const browser = () => key("Open in browser", { browse: { home } });
      const opens = may === "open" ? [key("Open again", { show: { home } }), browser()] : [may === "browser" ? browser() : may === "again" ? key("Ask again", { add: { address: origin } }) : said ? "" : shown ? el("p", { class: "now" }, "Open now") : key("Open", { show: { home } })];
      const called = line({ required: "", maxlength: "80", value: name });
      return el("div", { class: "row" },
        el("p", {}, el("strong", {}, name), ` ${origin}`, said ? "" : `, ${[STANDS[state], waiting > 0 && `${waiting} waiting for you`].filter(Boolean).join(", ")}`, ...(said ? [el("br"), said, ...(says ? [` It says: ${quoted(says, says.length)}`] : [])] : [])),
        el("div", { class: "beside" },
          ...opens,
          guard.button("Rename", () => aside(mine, form, again, `Rename ${quoted(name)}`, "", [field("Its name in this app", called)], () => does({ rename: { home, name: called.value.trim() } }), "Save", "Cancel")),
          guard.button("Remove", () => aside(mine, form, again, `Remove ${quoted(name)} from this app?`, "Nothing in it changes. It lists this computer under Security until you remove it there.", [], () => does({ remove: { home } }), "Remove", "Keep"))));
    };
    /** Why it is locked, where that is the keyring: the system's own window for it may have been put away, and a press asks for it again. */
    const keyring = page.homes.some(({ state }) => state === "key_locked") ? [el("div", { class: "row" }, el("p", {}, KEYRING_LOCKED), goes(mine, form, "Unlock keyring", { page: "homes", act: { unlock: {} } }))] : [];
    /** Whoever has none yet is told what one is and the two ways to one. The page that says how to start one is the host's own to name. */
    const none = page.homes.length > 0 ? [] : [el("p", {}, INVITED), el("div", { class: "row" }, el("p", {}, OWN), goes(mine, form, "How to install cyfr", does({ guide: {} })))];
    /** Who is signed in, and the way out: with no CYFR yet no window has the menu that signs out. It stands over what adds one, so that nothing is between the address and the key that sends it. */
    const whose = page.account ? [el("div", { class: "row" }, el("p", {}, `Signed in as ${account(page.account.id, page.account.name)}`), goes(mine, form, "Sign out", does({ sign_out: {} })))] : [];
    void form.ask("Your CYFRs", page.homes.length > 0 ? "" : NO_CYFR_YET, [...keyring, ...page.homes.map(row), ...none, ...whose, el("h3", {}, "Add a CYFR"), field("A link to it, or its address", address)], () => sends(mine, does({ add: { address: address.value.trim() } })), { sends: "Add", closes: "Close" });
  }

  /** Says that what was asked for is being done, or that the home cannot just now. Closed, it is asked again all the same, unless its person lets go of it. */
  function works(mine: Presented, form: FormDialog, later: boolean): void {
    const [title, sentence] = later ? ["Your CYFR cannot do this just now", "It is asked again by itself. "] : [AT_WORK, ""];
    void form.ask(title, `${sentence}You can close this. How it ended is said once it is known.`, later ? [goes(mine, form, "Stop asking", { page: "works", act: { let_go: {} } })] : []);
  }

  /** Says what is over. It is only read, and its one key says that its person has. */
  function says(form: FormDialog, notice: Notice): void {
    if (notice.notice === "not_finished") return void form.ask(...NOT_FINISHED, []);
    if (notice.notice === "not_kept") return void form.ask(...NOT_KEPT, []);
    const [title, sentence] = notice.notice === "late" ? [LATE, notice.says] : notice.notice === "lost" ? lost(notice.again) : notice.notice === "undone" ? undone(notice.refusal) : ENDED[notice.why];
    void form.ask(title, sentence, [el("dl", {}, el("dt", {}, "Card"), el("dd", {}, notice.title))]);
  }

  /** What its person wrote that is not sent holds back once that they leave. */
  function unsent(mine: Presented, form: FormDialog, { leaving, homes, deadline }: Extract<HostPage, { page: "unsent" }>): void {
    const [title, once, yes] = LEAVING[leaving];
    const left = el("p", {});
    if (deadline !== undefined) {
      mine.passes = () => {
        const seconds = secondsTo(deadline);
        const says = seconds > 0 ? `You are signed out in ${seconds} second${seconds === 1 ? "" : "s"}.` : "You are being signed out.";
        if (left.textContent !== says) left.textContent = says;
      };
      mine.passes();
    }
    void form.ask(title, notSent(homes, once), deadline === undefined ? [] : [left], () => sends(mine, { page: "unsent" }), { sends: yes, closes: "Cancel" });
  }

  /** A newer release of the app: its person says whether the app becomes it, and sees it fetched and put in place. Which CYFRs would not open in it is said before they agree. */
  function update(mine: Presented, form: FormDialog, page: Extract<HostPage, { page: "update" }>): void {
    const begins = () => sends(mine, { page: "update" });
    const named = (names: string[], says: string) => (names.length > 0 ? [el("p", {}, `${says} ${names.join(", ")}.`)] : []);
    switch (page.step) {
      case "asks":
        return void form.ask("Update CYFR?", `Version ${page.newer} is ready. You have ${page.this}.`, [
          ...named(page.older, "It may not open these until they are updated:"),
          ...named(page.unknown, "These have not said their version yet:"),
          ...(page.unsent.length > 0 ? [el("p", {}, notSent(page.unsent, "CYFR starts again"))] : []),
          ...(page.why ? [el("p", { class: "warning" }, page.why)] : []),
        ], begins, { sends: "Update", closes: "Not now", onward: page.unsent.length === 0 });
      case "fetching":
        return void form.ask(`Fetching CYFR ${page.newer}…`, "Cancel, and nothing is changed.", [], undefined, { closes: "Cancel" });
      case "installing":
        return form.stands(`Installing CYFR ${page.newer}…`, "CYFR starts again by itself.");
      case "fetched":
        return void form.ask(`CYFR ${page.newer} is ready to install`, "Run this in a terminal, then open CYFR again.", [el("p", { class: "link" }, page.command)], begins, { sends: "Copy", closes: "Close", onward: true });
    }
  }

  /** The kernel's own forms, for the presentation `mine` of `home` and for no other: what one began is asked and answered under its own token, and of nobody once that is gone. */
  function formsOf(mine: Presented, home: HomeFace, accounts: string): Forms {
    let visits = false;
    const its: Home = {
      origin: home.origin,
      accounts,
      shownIn: "app",
      call: (op, args) => asks(mine, { t: "call", op, args }),
      // The host follows what a form does for as long as it stands, and says when to read again.
      follows(_stream, hears) {
        mine.hears = hears;
        return { again: () => hears.heard(), end: () => void (mine.hears = undefined) };
      },
      // Whatever waits for a card is kept by the host.
      holds: () => true,
      async visit(url) {
        // Pressed twice it opens once.
        if (visits) return;
        visits = true;
        const page = forms.open;
        const came = await asks(mine, { t: "visit" });
        visits = false;
        // Another page stands there by now, or none.
        if (forms.open !== page) return;
        if ("refusal" in came) return void (forms.status.textContent = came.refusal.message);
        void forms.ask("Go on in your browser", `Allow there what you asked for, at ${new URL(url).host}. Your browser brings you back here after it.`, []);
      },
    };
    const forms: Forms = new Forms(its, () => false, guard, {
      // The application is in a window of its own, which takes no key while this one is there.
      alone() {},
      shown() {},
      copy: (text) => asks(mine, { t: "copy", text }),
      // The host made the call, and tells the application itself.
      changed() {},
      signOut: () => asks(mine, { t: "sign_out" }),
      inApp: true,
      leaves,
    });
    return forms;
  }

  function shownForm(mine: Presented, forms: Forms, { form, entry, done }: Extract<HostPage, { page: "form" }>): void {
    if (done) {
      const { op, args, title, ...came } = done;
      forms.done({ op, args, idem: "" }, came, title);
      // There may be nothing to say of it. The form of what was signed for is done with then, and any other says itself how all stands now.
      if (forms.open) return;
      if (title !== undefined) return say(mine, { t: "closed" });
    }
    void forms.ask(READING[form], "Reading…", [], undefined, { closes: "Cancel" });
    const reading = forms.open;
    const opened = { secret: () => forms.secret(undefined, entry), pair: () => forms.pair(), share: () => forms.share(), security: () => showOwn(forms, () => forms.open === reading) }[form]();
    void opened.then(() => {
      // It opened nothing, since not all of what it asks from was there to be read.
      if (mine === now && reading !== undefined && forms.open === reading) void forms.ask(READING[form], "Your CYFR could not be read. Close this and try again.", []);
    });
  }

  function shows(showing: Showing, page: HostPage): void {
    const told = JSON.stringify(page);
    if (now?.page === told && (now.form?.open || now.form?.left)) {
      // The same page again: what was typed in it stands, all waits anew, and whoever sent it hears next what became of that. Whoever was done with it is so still.
      holds(showing, now);
      return guard.arm();
    }
    if (page.page === "form" && showing.home) {
      const { home } = showing;
      const [mine, forms] = begins(showing, (mine) => formsOf(mine, home, page.accounts), told);
      return shownForm(mine, forms, page);
    }
    const [mine, form] = begins(showing, plain, told);
    if (page.page === "sign_in") signIn(mine, form, page);
    else if (page.page === "homes") homes(mine, form, page);
    else if (page.page === "works") works(mine, form, page.later === true);
    else if (page.page === "notice") says(form, page);
    else if (page.page === "update") update(mine, form, page);
    else if (page.page === "unsent") unsent(mine, form, page);
    // One there is nothing to show of stands in nobody's way: the host goes on with what waits.
    else say(mine, { t: "closed" });
  }

  return {
    looks() {
      asked.passes();
      now?.passes?.();
      asking.looks();
      // The window's own close is the host's to hear, which has to know by then whether something would go unsaid.
      const typed = now?.form?.untold === true;
      if (now && (now.typed === true) !== typed) say(now, { t: "typed", is: (now.typed = typed) });
    },
    tell(message) {
      if (message.t === "card") {
        begins(message.showing, () => undefined);
        return asked.show(message.card, { again: message.again === true, aside: !message.own, filled: message.filled === true });
      }
      if (message.t === "page") return shows(message.showing, message.page);
      if (message.t === "ask") {
        const [mine, form] = begins(message.showing, plain);
        const [title, yes] = QUESTIONS[message.ask];
        const facts = message.facts.flatMap(({ label, value, untrusted }) => [el("dt", {}, label), el("dd", untrusted ? { class: "untrusted" } : {}, value)]);
        return void form.ask(title, "", [el("dl", {}, ...facts)], () => new Promise((resolve) => {
          mine.taken = resolve;
          say(mine, { t: "answer", yes: true });
        }), { sends: yes });
      }
      // What is said of a presentation that is gone is nobody's.
      if (!now || message.token !== now.token) return;
      switch (message.t) {
        case "arm": {
          const { armed, given } = now;
          now.armed = true;
          guard.awaits(false);
          // Said again, it was held back meanwhile: an answer that was on its way was not taken, and may be given anew.
          if (armed && given) {
            delete now.given;
            asked.says(NOT_TAKEN);
          }
          comes({ refusal: armed ? refused("conflict", "not_taken", NOT_TAKEN) : AS_IT_WAS() });
          return refuses();
        }
        case "wait":
          guard.lends();
          return asked.waits(PRESENCE);
        case "signed":
          return asked.waits(SIGNED);
        case "leaves":
          return now.form?.leaves();
        case "say":
          delete now.given;
          if (asked.card) asked.says(message.refusal.message);
          else if (!comes({ refusal: message.refusal }) && now.form) now.form.status.textContent = message.refusal.message;
          return;
        case "ret": {
          const { t: _, token: __, id, ...outcome } = message;
          const back = now.calls.get(id);
          now.calls.delete(id);
          return back?.(outcome);
        }
        case "changes":
          return message.lost ? now.hears?.lost() : now.hears?.heard();
        case "close":
          // One that is replaced stands until what takes its place is here.
          if (message.why === "replaced") return void (adding && (adding.typed = adding.address.value));
          adding = undefined;
          ends();
      }
    },
  };
}
