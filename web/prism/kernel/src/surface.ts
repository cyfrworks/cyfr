// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface: the host says what is asked, one thing
// at a time, and this shows it in the kernel's own dialogs and hands back
// what its person chose. The host decides what is asked next and whether an
// answer counts, by its own guard, and which calls a form may make: nothing
// here is more than a wish.

import { account, quoted } from "../../shared/src/names.ts";
import { Asking } from "./asking.ts";
import { CardDialog, drawn, howEnded, secondsTo } from "./card.ts";
import { el } from "./dom.ts";
import { AT_WORK, FormDialog } from "./form.ts";
import { Forms, SHARE } from "./forms.ts";
import type { Guard } from "./guard.ts";
import type { Home } from "./home.ts";
import { NOT_CONFIRMED, type Outcome, undone } from "./outcome.ts";
import { showOwn } from "./own.ts";
import { making } from "./making.ts";
import { type Draws, signIn } from "./signin.ts";
import { refused } from "./wire/rejection.ts";
import type { FormName, FromSurface, HomeFace, HostPage, Notice, Request, Showing, Submission, ToSurface } from "./wire/surface.ts";
import { aqua, goesOn, medal, menuOpen, more, moving, nothingPasted, tiled, trouble, yours } from "./yours.ts";

/** What is said while the system asks whether its person is there, for as long as the card may be answered. Closing this window ends that, and the card is asked again. */
const PRESENCE = "Your computer is asking if it’s you. Don’t see its window? Close this one and sign again.";
/** What is said once they were there: the computer asks no more, and the card is signed. */
const SIGNED = "Signed. Waiting for this CYFR.";
/** What is said of an answer the host did not take: something moved or came between as it was given. */
const NOT_TAKEN = "That press didn’t count. Press again.";
/** What a page comes to that the host shows again as it was, and says nothing of. */
const AS_IT_WAS = () => refused("conflict", "shown_again", "");
/** What a call comes to whose form is gone: nobody is there to be told. */
const GONE = () => refused("cancelled", "form_closed", "");

/** What is said where a card went because its CYFR did, while the system asked for it, and whether it is asked again. */
const lost = (again: boolean): [title: string, sentence: string] => ["This CYFR is out of reach", `It went out of reach while your computer asked if it’s you. Nothing was signed.${again ? " You’ll be asked again once it is back, if there is still time." : ""}`];
/** What stands over the home's own words for an answer that came to a card that was over. */
const LATE = "Your answer came too late";
/** What is said of a provider's page that led back to nothing that is open here. */
const NOT_FINISHED = ["Account not connected", "Connect it again under Settings → Credentials."] as const;
/** What is said once where what changed could not be written on the computer. */
const NOT_KEPT = { title: "Couldn’t save your last change", says: "This computer’s disk may be full.", more: "If it isn’t saved before you close CYFR, that change will be gone next time.", browser: "Your browser can still sign you in here. Close its page if you don’t want that." } as const;
/** What is said of a sign-in that came back and that nobody here began: a link of somebody else's may have had this app's person sign it. */
const unasked = (accounts: string) => ({ title: "This app didn’t ask for that sign-in", says: `Nothing was changed here. If someone sent you to that page, look through your passkeys at ${accounts}/account/passkeys.`, more: "They may have wanted to get into your account. Remove any passkey there that isn’t yours, and under Security in each of your CYFRs any computer that isn’t yours." });


/** Every one of `names`, as they are said one after another. */
const all = (names: string[]): string => (names.length > 1 ? `${names.slice(0, -1).join(", ")} and ${names.at(-1)}` : (names[0] ?? ""));

/** That what its person wrote in threads of `homes` is not sent, and is gone `once` that is so. */
function notSent(homes: string[], once: string): string {
  return `You wrote something in ${all(homes.map((name) => quoted(name)))} that isn’t sent yet. It’ll be lost when ${once}.`;
}

/** What the page of whoever signs out says before they do: that they are about to go, and how things stand if that is all they do. */
const STAYS_HERE = ["See you soon", "Your CYFRs stay in this app until you sign in again."] as const;
/** What the page of whoever leaves with something not sent is called, over the key that says what they are about to do. */
const UNSENT = "Something you wrote isn’t sent";
/** Where that is, and when it is gone: the line under that title. */
const unsentIn = (homes: string[], once: string): string => `It’s in ${all(homes.map((name) => quoted(name)))}. It’ll be lost when ${once}.`;
/** What is asked of whoever leaves with something not sent, when that is gone, and the yes. */
const LEAVING = { quit: ["Quit CYFR?", "CYFR quits", "Quit"], newer: ["Start the new version of CYFR?", "the new version starts", "Start"] } as const;

/** Of the app that goes on without its window: where it is seen then, what that is for, and how it is ended there. */
const STAYS = {
  dock: "Closing the window keeps CYFR in the Dock, so notifications still reach you. Choose Quit in the Dock, or Quit CYFR in the menu bar, to stop it.",
  clock: "Closing the window keeps CYFR beside the clock (look under the ^ arrow if hidden), so notifications still reach you. Right-click its icon and choose Quit CYFR to stop it.",
  panel: "Closing the window keeps CYFR’s icon in the panel, so notifications still reach you. Open its menu and choose Quit CYFR to stop it.",
  nowhere: "Closing the window keeps CYFR running in the background, so notifications still reach you. Nothing on this desktop shows that it’s running. To stop it, open CYFR from your apps and choose Quit CYFR in the CYFR menu.",
} as const;
/** And what has the window's close quit it always, by the name that the menu has for that. */
const TURNS_OFF = "To quit CYFR when you close the window, turn off “Keep running when the window is closed” in the CYFR menu.";

/** What each question is called, what comes of its yes where that is not seen yet, and its yes. */
const QUESTIONS = { open_link: ["Open this in your browser?", "", "Open"], download: ["Save this file?", "You choose where it goes next.", "Save"] } as const;

/** What stands there while a form reads its home. */
const READING: Record<FormName, string> = { secret: "Credential", pair: "Connect a chat", share: SHARE, security: "Security" };

/** What is presented now. */
interface Presented {
  token: string;
  /** What it shows, where it is a page: the same page told again keeps what was typed in it. */
  page?: string;
  /** What the page says over which its person is asked for more (`aside`), as the host told it last. */
  under?: string;
  /** What a page or a question stands in. */
  form?: FormDialog;
  /** The last time that the host said it takes an answer, by its number: 0 before that. It says so again, with the next, where it held one back since. What is said brings this back, and an answer under an older one counts for nothing there. */
  arm: number;
  /** What says that its person is done with it, where it is a page or a question. */
  no: FromSurface;
  /** An answer to its card is on its way. */
  given?: true;
  /** The host was told that something is typed in its form that goes with it unsaid. */
  typed?: boolean;
  /** Its page says of a CYFR that it is to say what they sign, as they pressed for it. */
  pressed?: boolean;
  /** The host was told that they are at something else there since. */
  begun?: boolean;
  /** What the page sent, until the host says that it did not take it. */
  sent?: Submission | undefined;
  /** Hears what became of that. */
  taken?: ((outcome: Outcome) => void) | undefined;
  /** Who waits for a call, by its number. */
  calls: Map<number, (outcome: Outcome) => void>;
  /** Says how long there is yet, as time passes. */
  passes?: () => void;
  /** Hears of what the form follows. */
  hears?: { heard(): void; lost(): void } | undefined;
}

/** The surface in this document. `tell` takes what the host says, `answers` hands something back to it, and `looks` is to be called again and again. */
export function surface(guard: Guard, answers: (under: { token: string; arm: number }, answer: FromSurface) => void): { tell(message: ToSurface): void; looks(): void } {
  let now: Presented | undefined;
  /** The number of the last call: each is higher than the one before, whichever form makes it. */
  let last = 0;
  /** What is typed where a CYFR's link goes, for as long as its pages follow one another. */
  let pasted = nothingPasted();
  /** The list as the host told it while a menu stood open over the one before: it is drawn once that is put away, and under no press meanwhile. */
  let held: (() => void) | undefined;
  const shut = (): boolean => {
    const draw = held;
    held = undefined;
    draw?.();
    return draw !== undefined;
  };
  const say = (from: Presented | undefined, answer: FromSurface) => void (from && from === now && answers({ token: from.token, arm: from.arm }, answer));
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
    // The host keeps it as one that was set aside, and asks for the signature next.
    removes() {
      if (now) now.given = true;
      say(now, { t: "removes" });
    },
  });
  const asking = new Asking(guard, [asked.dialog], () => undefined, () => {});
  document.body.append(asked.dialog);

  /** Says that its person is done with the form that stands there. The host takes `closed` at any time but while it is at work, and anything else only once its guard is over: so it is said again each time that is, until the form goes. */
  function refuses(): void {
    if (now?.form?.left && (now.no.t === "closed" || now.arm > 0)) say(now, now.no);
  }
  /** Its person is done with a form, unless another of the kernel's follows it at once. */
  const leaves = () => void setTimeout(refuses);

  /** Puts the home that asks on the line above what it asks, which a page of no home has not: its tile, as the list has it, and beside that its name, its whole origin, and who is signed in. The tile says nothing: its letters are drawn, and are no words of the line. */
  function whose(line: HTMLElement, home: HomeFace | null): void {
    line.hidden = home === null;
    line.replaceChildren(...(home ? [tiled(home.name, home.origin, true), el("div", { class: "name" }, home.name), " ", el("div", { class: "origin" }, home.origin), " ", el("div", { class: "who" }, account(home.account.id, home.account.name))] : []));
  }

  /** Whether the computer is asked, or the home is waited for, for the card that stands there: something moves over its answers meanwhile, and moves none of them. */
  const moves = (is: boolean) => (is ? asked.dialog.setAttribute("data-goes-on", "") : asked.dialog.removeAttribute("data-goes-on"));

  /** Something is presented from here on. The host's guard is not over before the host says so. */
  function holds({ token, rests }: Showing, its: Presented): Presented {
    [its.token, its.arm, its.typed, its.begun] = [token, 0, false, false];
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
    held = undefined;
    moves(false);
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
    const mine = holds(showing, { token, arm: 0, no: { t: "closed" }, calls: new Map(), ...(page === undefined ? {} : { page }) });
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
    if (now) [now.taken, now.sent] = [undefined, undefined];
    taken?.(outcome);
    return taken !== undefined;
  }

  /** Has the page `mine` send `submit`, and resolves to what the host says of it. */
  const sends = (mine: Presented, submit: Submission) =>
    new Promise<Outcome>((resolve) => {
      [mine.taken, mine.sent] = [resolve, submit];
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
  const goes = (mine: Presented, form: FormDialog, label: string, submit: Submission, pressed?: () => void) =>
    guard.button(label, () => mine.taken || (pressed?.(), void sends(mine, submit).then((outcome) => void ("refusal" in outcome && (form.status.textContent = outcome.refusal.message)))));

  /** Asks its person for more before the page `mine` sends something, in that page's place. Where they keep it, `again` shows the page as it was: neither is the end of it. */
  function aside(mine: Presented, form: FormDialog, again: () => void, title: string, sentence: string, fields: HTMLElement[], submit: () => Submission, yes: string, no: string): void {
    marks();
    // What the host tells again is shown again, though it is as it was.
    mine.under = mine.page ?? "";
    delete mine.page;
    void form.ask(title, sentence, fields, () => sends(mine, submit()), { face: "asks", sends: yes, closes: no }).then(({ state }) => {
      if (state !== "closed" || mine !== now) return;
      mine.page = mine.under ?? "";
      delete mine.under;
      again();
    });
  }

  /** Whether a CYFR of `page` is to say what its person signs, as they pressed for it. */
  const isPressed = (page: HostPage) => page.page === "homes" && page.homes.some(({ note }) => note !== undefined && "waits" in note && note.waits.passkey !== undefined && "pressed" in note.waits.passkey);
  /** Whether the page that was told as `told` is the list of a person's CYFRs. */
  const listed = (told: string | undefined) => !!told && (JSON.parse(told) as HostPage).page === "homes";

  /** What a page of the surface's own is drawn with. */
  const draws: Draws<Presented> = { guard, sends, goes, aside, calls: (mine, op, args) => asks(mine, { t: "call", op, args }) };

  /** Takes note of where its person is in the list of their CYFRs, and in the field for a link, before another page takes its place. */
  function marks(): void {
    const { address, list } = pasted;
    pasted.scrolled = list?.scrollTop ?? 0;
    pasted.at = address && document.activeElement === address ? [address.selectionStart ?? 0, address.selectionEnd ?? 0] : undefined;
  }

  /** Whether what the page that stands there sent, and the host took, lets go of the link in it: of one that is gone to, or that somebody else put there. What its person only typed stays theirs. */
  const letsGo = () => now?.sent?.page === "homes" && "stop" in now.sent.act && (pasted.isGoing || !pasted.isTheirs);

  /** Draws the page of a person's CYFRs as `page` tells it, with what they had typed for a link. Whoever comes back from a page of one CYFR has it as the host told it last. */
  function homes(mine: Presented, form: FormDialog, page: Extract<HostPage, { page: "homes" }>): void {
    yours(draws, mine, form, page, pasted, shut, () => void (shut() || homes(mine, form, page)));
  }

  /** Says that what was asked for is being done, or that the home cannot just now. Closed, it is asked again all the same, unless its person lets go of it. */
  function works(mine: Presented, form: FormDialog, later: boolean): void {
    if (later) return void form.ask("This CYFR can’t do this right now", "", [goesOn(), goes(mine, form, "Stop asking", { page: "works", act: { let_go: {} } })]);
    void form.ask(AT_WORK, "You can close this. You’ll see how it ended.", [moving()]);
  }

  /** Says what is over. It is only read, and its one key says that its person has. */
  function says(form: FormDialog, notice: Notice): void {
    // What went wrong is read, and its one key says so: it stays until then.
    if (notice.notice === "not_finished") return void form.ask(...NOT_FINISHED, [], undefined, { face: "notice", closes: "OK", callsOff: false, above: [aqua()] });
    if (notice.notice === "not_confirmed") return void form.ask(...NOT_CONFIRMED, [], undefined, { face: "notice", closes: "OK", callsOff: false, above: [aqua()] });
    // That the app is a newer one is read too, and its one key says so.
    if (notice.notice === "updated") return void form.ask(`CYFR is now ${notice.version}`, "The update is done.", [], undefined, { face: "notice", closes: "OK", callsOff: false, above: [medal("update")] });
    if (notice.notice === "not_kept") return void form.ask(NOT_KEPT.title, "", [trouble({ says: NOT_KEPT.says, tries: true, more: NOT_KEPT.more }), ...(notice.browser ? [el("p", {}, NOT_KEPT.browser)] : [])]);
    if (notice.notice === "unasked") {
      const { title, says, more: rest } = unasked(notice.accounts);
      return void form.ask(title, says, [more(rest)]);
    }
    const card = el("dl", {}, el("dt", {}, "Card"), el("dd", {}, notice.title));
    // What became of the card is said with it, in the home's own words: whoever said no wants to know that somebody had said yes.
    if (notice.notice === "late") return void form.ask(LATE, notice.says ? `It says: ${quoted(notice.says, notice.says.length)}` : "", [card]);
    const [title, sentence] = notice.notice === "lost" ? lost(notice.again) : notice.notice === "undone" ? undone(notice.refusal) : howEnded({ ...notice, state: notice.why === "settled_elsewhere" ? "settled" : notice.why });
    void form.ask(title, sentence, [card]);
  }

  /** What its person wrote that is not sent holds back once that they leave. */
  function unsent(mine: Presented, form: FormDialog, { leaving, homes }: Extract<HostPage, { page: "unsent" }>): void {
    const [title, once, yes] = LEAVING[leaving];
    // The title says how things stand, and the key what they are about to do: for whoever hears it the window is called by what is asked.
    void form.ask(UNSENT, unsentIn(homes, once), [], () => sends(mine, { page: "unsent" }), { sends: yes, closes: "Cancel", face: "leaves", names: title, above: [aqua()] });
  }

  /** Whoever signs out says whether everything of theirs goes from this computer too. */
  function signsOut(mine: Presented, form: FormDialog, { unsent, others, deadline }: Extract<HostPage, { page: "sign_out" }>): void {
    const left = el("p", { class: "lead" });
    if (deadline !== undefined) {
      mine.passes = () => {
        const seconds = secondsTo(deadline);
        // What is about to happen, and not what is done: nothing is signed out before that.
        const says = seconds > 0 ? `Signing out in ${seconds} second${seconds === 1 ? "" : "s"}.` : "Signing out…";
        if (left.textContent !== says) left.textContent = says;
      };
      mine.passes();
    }
    // The title takes leave, and the keys say what is done: for whoever hears it the window is called by what is asked. Where something isn't sent the title says that, as on the page of whoever quits. What removes everything stands under the keys, after what it means.
    const removes = `Giving this computer away? Remove everything: this app’s key and its CYFRs${others ? ", those of other accounts too" : ""}. Nothing in the CYFRs changes.`;
    const act = (act: Extract<Submission, { page: "sign_out" }>["act"]): Submission => ({ page: "sign_out", act });
    const everything = goes(mine, form, "Sign out and remove everything from this computer", act({ remove: {} }));
    everything.setAttribute("class", "quiet wide");
    const [title, line] = unsent.length > 0 ? [UNSENT, unsentIn(unsent, "you sign out")] : STAYS_HERE;
    void form.ask(title, line, deadline === undefined ? [] : [left], () => sends(mine, act({ sign_out: {} })), { sends: "Sign out", closes: "Cancel", face: "leaves", names: "Sign out?", above: [aqua()], below: [el("p", { class: "quiet-line" }, removes), everything] });
  }

  /** The app goes on once its window is closed, which goes as they have read this. */
  function stays(mine: Presented, form: FormDialog, { seen }: Extract<HostPage, { page: "stays" }>): void {
    const quit = goes(mine, form, "Quit CYFR", { page: "stays" });
    quit.setAttribute("class", "quiet wide");
    void form.ask("CYFR keeps running", STAYS[seen], [], undefined, { face: "stays", closes: "OK", callsOff: false, above: [aqua()], below: [quit, el("p", { class: "quiet-line" }, TURNS_OFF)] });
  }

  /** A newer release of the app: its person says whether the app becomes it, and sees it fetched and put in place. Which CYFRs would not open in it is said before they agree. */
  function update(mine: Presented, form: FormDialog, page: Extract<HostPage, { page: "update" }>): void {
    const begins = () => sends(mine, { page: "update" });
    const above = [medal("update")];
    switch (page.step) {
      case "asks": {
        const [older, unknown] = [page.older, page.unknown];
        const wont = older.length > 0 ? `${all(older)} won’t open in it until ${older.length > 1 ? "they are" : "it is"} updated too.` : "";
        const unsent = page.unsent.length > 0 ? [el("p", { class: "lead" }, notSent(page.unsent, "CYFR starts again"))] : [];
        const rest = [page.why === null ? `You have ${page.this}.` : `You have ${page.this}, and ${page.newer} is ready.`, ...(unknown.length > 0 ? [`${all(unknown)} ${unknown.length > 1 ? "haven’t said their version" : "hasn’t said its version"} yet.`] : []), `See what’s new at ${page.notes}.`];
        if (page.why !== null) {
          const first = [trouble({ says: page.why }), ...(wont === "" ? [] : [el("p", { class: "lead" }, wont)])];
          return void form.ask("CYFR wasn’t updated", "", [...first, ...unsent, more(rest.join(" "))], begins, { sends: "Try again", closes: "Not now", onward: page.unsent.length === 0, face: "update", above });
        }
        return void form.ask(`CYFR ${page.newer} is ready`, wont, [...unsent, more(rest.join(" "))], begins, { sends: "Update", closes: "Not now", onward: page.unsent.length === 0, face: "update", names: `Update to CYFR ${page.newer}?`, above });
      }
      case "fetching":
        return void form.ask(`Downloading CYFR ${page.newer}…`, "", [moving()], undefined, { closes: "Cancel", face: "update", above });
      case "installing":
        return form.standsAs({ face: "update", above: () => above, below: () => [moving()] }, `Installing CYFR ${page.newer}…`, "CYFR restarts automatically.");
      case "fetched":
        void form.ask(`Install CYFR ${page.newer}`, "Run this in a terminal. Then quit CYFR and open it again.", [el("p", { class: "link" }, page.command), more("The download was checked: it is what CYFR signed. The command asks for your password, since it installs CYFR for this whole computer.")], begins, { sends: "Copy", closes: "Close", onward: true, face: "update", above });
        // The page stands after it, since it says what to do with the command.
        if (page.copied) form.status.textContent = "Copied.";
    }
  }

  /** The kernel's own forms, for the presentation `mine` of `home` and for no other: what one began is asked and answered under its own token, and of nobody once that is gone. */
  function formsOf(mine: Presented, home: HomeFace, accounts: string): Forms {
    let visits = false;
    /** Has the host open the page that the form leads to, and answers whether the form stands still and it was opened. Pressed twice it opens once. */
    const goes = async (): Promise<boolean> => {
      if (visits) return false;
      visits = true;
      const page = forms.open;
      const came = await asks(mine, { t: "visit" });
      visits = false;
      // Another page stands there by now, or none.
      if (forms.open !== page) return false;
      if ("refusal" in came) forms.status.textContent = came.refusal.message;
      return !("refusal" in came);
    };
    const its: Home = {
      origin: home.origin,
      accounts,
      shownIn: "app",
      call: (op, args) => asks(mine, { t: "call", op, args }),
      // The host follows what a form does for as long as it stands, and says when to read again.
      follows(_stream, hears) {
        mine.hears = hears;
        return { again: () => hears.heard(), end: () => void (mine.hears === hears && (mine.hears = undefined)) };
      },
      // Whatever waits for a card is kept by the host.
      holds: () => true,
      async visit(url) {
        if (await goes()) void forms.ask("Continue in your browser", `Allow it at ${new URL(url).host}. Your browser brings you back.`, []);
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

  function shownForm(mine: Presented, forms: Forms, { form, entry, service, done }: Extract<HostPage, { page: "form" }>): void {
    if (done) {
      const { op, args, title, ...came } = done;
      forms.done({ op, args, idem: "" }, came, title);
      // There may be nothing to say of it. The form of what was signed for is done with then, and any other says itself how all stands now.
      if (forms.open) return;
      if (title !== undefined) return say(mine, { t: "closed" });
    }
    void forms.ask(READING[form], "", [goesOn("Reading…")], undefined, { closes: "Cancel" });
    const reading = forms.open;
    const opened = { secret: () => forms.secret(undefined, { ...(entry !== undefined && { entry }), ...(service !== undefined && { service }) }), pair: () => forms.pair(), share: () => forms.share(), security: () => showOwn(forms, () => forms.open === reading) }[form]();
    void opened.then(() => {
      // It opened nothing, since not all of what it asks from was there to be read.
      if (mine === now && reading !== undefined && forms.open === reading) void forms.ask(READING[form], "Couldn’t read this CYFR. Close this and try again.", []);
    });
  }

  function shows(showing: Showing, page: HostPage): void {
    const told = JSON.stringify(page);
    if (now?.page === told && (now.form?.open || now.form?.left)) {
      // The same page again: what was typed in it stands, all waits anew, and whoever sent it hears next what became of that. Whoever was done with it is so still.
      holds(showing, now);
      return guard.arm();
    }
    // What the system asks for is said at once, over whatever its person was at: its own window says nothing of it.
    const isList = page.page === "homes" && !page.confirms;
    if (isList && now?.form?.open && now.page !== undefined && menuOpen(now.form.dialog)) {
      // What is done with one CYFR stands open over the list: nothing is drawn under it, so that no press meant for it falls on another row. The page is the new one all the same, and answers by its token.
      const [mine, form] = [holds(showing, now), now.form];
      mine.page = told;
      mine.pressed = isPressed(page);
      held = () => homes(mine, form, page);
      return guard.arm();
    }
    if (isList && now?.form?.open && listed(now.under) && !now.taken) {
      // Its person is asked for more about one CYFR, and may be typing its name: that stands while any CYFR comes to stand otherwise. What they send goes by the page the host has now, and whoever goes back has the list as it was told last.
      const [mine, form] = [holds(showing, now), now.form];
      mine.under = told;
      mine.pressed = isPressed(page);
      held = () => homes(mine, form, page);
      return guard.arm();
    }
    if (page.page === "form" && showing.home) {
      const { home } = showing;
      const [mine, forms] = begins(showing, (mine) => formsOf(mine, home, page.accounts), told);
      return shownForm(mine, forms, page);
    }
    const [mine, form] = begins(showing, plain, told);
    if (page.page === "sign_in") signIn(draws, mine, form, page);
    else if (page.page === "homes") {
      mine.pressed = isPressed(page);
      homes(mine, form, page);
    }
    else if (page.page === "works") works(mine, form, page.later === true);
    else if (page.page === "notice") says(form, page);
    else if (page.page === "update") update(mine, form, page);
    else if (page.page === "unsent") unsent(mine, form, page);
    else if (page.page === "sign_out") signsOut(mine, form, page);
    else if (page.page === "stays") stays(mine, form, page);
    // A step of the making that this document does not know is no page of it.
    else if (page.page === "making" && making(draws, mine, form, page)) return;
    // One there is nothing to show of stands in nobody's way: the host goes on with what waits.
    else say(mine, { t: "closed" });
  }

  return {
    looks() {
      asked.passes();
      now?.passes?.();
      asking.looks();
      // What they pressed for does not come over what they are at since: the host hears of that, and the press is over.
      const begun = now?.pressed === true && now.form?.open !== undefined && (now.under !== undefined || menuOpen(now.form.dialog) || now.form.isAtField);
      if (now && (now.begun === true) !== begun && (now.begun = begun)) say(now, { t: "begins" });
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
        const [title, next, yes] = QUESTIONS[message.ask];
        return void form.ask(title, next, [el("dl", {}, ...drawn(message.facts))], () => new Promise((resolve) => {
          mine.taken = resolve;
          say(mine, { t: "answer", yes: true });
        }), { sends: yes });
      }
      // What is said of a presentation that is gone is nobody's.
      if (!now || message.token !== now.token) return;
      switch (message.t) {
        case "arm": {
          const { arm, given } = now;
          now.arm = message.nth;
          guard.awaits(false);
          // Said again, it was held back meanwhile: an answer that was on its way was not taken, and may be given anew.
          if (arm && given) {
            delete now.given;
            asked.says(NOT_TAKEN);
          }
          comes({ refusal: arm ? refused("conflict", "not_taken", NOT_TAKEN) : AS_IT_WAS() });
          return refuses();
        }
        case "hold":
          return guard.awaits(true);
        case "wait":
          guard.lends();
          moves(true);
          return asked.waits(PRESENCE);
        case "signed":
          guard.answered();
          moves(true);
          return asked.waits(SIGNED);
        case "leaves":
          return now.form?.leaves();
        case "say":
          moves(false);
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
          if (message.why === "replaced" && !letsGo()) return marks();
          pasted = nothingPasted();
          if (message.why === "replaced") return;
          ends();
      }
    },
  };
}
