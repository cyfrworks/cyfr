// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own page: what lets something act for its person, and only
// the kernel may change. Which devices sign in as them, what they answered
// for good, which chats reach their Aqua and what each may allow, what a
// restore suspended, and who is invited. It is opened from the kernel's
// bar, or as the application asks, which learns no more of it than how it
// ended.

import type { Confirmations } from "./confirm.ts";
import { el } from "./dom.ts";
import { CHATS, type Filled, type Forms } from "./forms.ts";
import { isObject } from "./wire/port.ts";
import { numbers } from "../../shared/src/names.ts";

/** Something its person can do about one thing here. One that `takes` something away, or refuses it, is done whoever the line says is signed in; anything else waits for that. */
type Act = [label: string, op: string, args: Record<string, unknown>, takes?: "takes"];

/** How a chat that does not reach its Aqua stands, by why it is suspended. */
const SUSPENDED = new Map<unknown, string>([
  ["unpaired", "waits for its code"],
  ["paused", "paused"],
  ["restore", "suspended by a restore"],
  ["person_denied", "suspended while you were kept out"],
  ["athanor_archived", "suspended while its athanor was archived"],
]);

/** What stops a chat, or has it reach its Aqua again. `paired` is whether it is known who writes there: a bridge's chat is once it sent its code. */
function turns(channel: unknown, state: unknown, reason: unknown, paired: boolean): Act[] {
  if (state === "active") return [["Pause", "channel.update", { channel, paused: true }, "takes"]];
  // Only its code has a chat act that never sent it, whatever it is suspended for.
  if (!paired || reason === "unpaired") return [];
  // What a restore suspended is given back under a signature.
  if (reason === "restore") return [["Use again", "system.reenable", { item: channel }]];
  return [["Go on", "channel.update", { channel, paused: false }]];
}

/** One thing of the page: its id, its row, and where the row says what it is. */
type Row = { of: string; made: HTMLElement; named: HTMLElement };

/** What there is under `title`. No two stand there in the same words: those that read alike are numbered behind what they are, so that whoever lets one in or ends it knows which. */
function part(title: string, rows: readonly Row[], none: string): HTMLElement[] {
  const behind = numbers(rows.map(({ of, made }) => [of, made.textContent ?? ""]));
  for (const { of, named } of rows) named.append(behind.get(of) ?? "");
  return [el("h3", {}, title), ...(rows.length > 0 ? rows.map(({ made }) => made) : [el("p", {}, none)])];
}

/** Reads how all of it stands and shows it, if `may` still says so by then and whoever asked did not call it off. */
export async function showOwn(calls: Confirmations, forms: Forms, may: () => boolean, called?: AbortSignal): Promise<Filled> {
  /** A button that changes something: a press that was on its way before the page was there changes nothing, and neither does one before the kernel's line says who is signed in, but where it only takes something away. */
  const gives = (label: string, run: () => unknown, takes?: "takes") => forms.guard.button(label, () => void run(), {}, takes ? "guard" : "all");
  /** One thing, how it stands, and what its person can do about it. */
  const row = (of: unknown, what: unknown, stands: string, ...acts: Act[]): Row => {
    const named = el("strong", {}, String(what));
    const made = el("div", { class: "row" }, el("p", {}, named, ` ${stands}`));
    for (const [label, op, args, takes] of acts) {
      const does = gives(label, async () => {
        does.disabled = true;
        const outcome = await calls.call(op, args);
        does.disabled = false;
        // What it says now moves the rows beneath it under the pointer.
        forms.guard.arm();
        if (!("refusal" in outcome)) made.replaceChildren(el("p", {}, `${named.textContent}: done.`));
        // A change to sign for is asked by the home's card, over this page.
        else if (outcome.refusal.class !== "confirmation_required") forms.status.textContent = outcome.refusal.message;
      }, takes);
      made.append(does);
    }
    return { of: String(of), made, named };
  };

  const [waiting, known, answers, entries, chats, me] = await Promise.all([
    calls.list("pairing.waiting", "waiting", "device", "devices"),
    calls.list("session.list", "listed", "device", "devices"),
    calls.list("system.answers", "answers", "answer"),
    calls.list("vault.list", "entries", "entry"),
    calls.list("channel.list", "channels", "channel"),
    calls.call("athanor.get", {}),
  ]);
  if (called?.aborted || !may()) return { state: "closed" };
  /** A device by the name its person let it in by, and by what it calls itself since. */
  const goesBy = (name: unknown, since: unknown) => (since ? `${name}, which calls itself ${since} now,` : name);
  const devices = [
    ...(waiting ?? []).map(({ device, name }) => row(device, name, "asks to sign in as you", ["Refuse", "pairing.settle", { device, verdict: "refuse" }, "takes"], ["Let in", "pairing.settle", { device, verdict: "admit" }])),
    ...(known ?? []).filter(({ state }) => state === "suspended").map(({ device, name, calls_itself }) => row(device, goesBy(name, calls_itself), "put out by a restore, and waits for you", ["Remove", "pairing.remove", { device }, "takes"], ["Let back in", "pairing.readmit", { device }])),
    ...(known ?? []).filter(({ state }) => state === "removed").map(({ device, name, calls_itself }) => row(device, goesBy(name, calls_itself), "removed", ["Let back in", "pairing.readmit", { device }])),
  ];
  const answered = (answers ?? []).map(({ answer, verdict, caller, about, may_be_for_any }) => {
    const broaden: Act[] = may_be_for_any === true ? [["Allow for any reagent", "system.broaden", { answer }]] : [];
    // Forgetting a yes only takes it away. Forgetting a no has it asked again, and waits as whatever gives does.
    const forget: Act = verdict === "allow" ? ["Forget", "system.forget", { answer }, "takes"] : ["Forget", "system.forget", { answer }];
    return row(answer, caller, `${verdict === "allow" ? "always allowed" : "always denied"}: ${about}`, forget, ...broaden);
  });
  const reaching = (chats ?? []).filter(({ state }) => state !== "revoked").map(({ channel, platform, label, chat, state, reason, allow_once }) => {
    const once: Act = allow_once === true ? ["Stop it allowing once", "channel.update", { channel, allow_once: false }, "takes"] : ["Let it allow once", "channel.update", { channel, allow_once: true }];
    const stands = state === "active" ? "active" : (SUSPENDED.get(reason) ?? "suspended");
    return row(channel, label ?? CHATS[String(platform)]?.[0] ?? "Another chat app", [chat, stands, allow_once === true && "may allow something once"].filter(Boolean).join(", "), once, ...turns(channel, state, reason, platform === "external" || Boolean(chat)));
  });
  const suspended = (entries ?? []).filter(({ state }) => state === "suspended").map(({ entry, name }) => row(entry, name, "suspended", ["Use again", "system.reenable", { item: entry }]));
  const isAdministrator = "ok" in me && isObject(me.ok) && isObject(me.ok.athanor) && me.ok.athanor.administrator === true;
  const filled = forms.ask("Security", "What may act for you here. Only this page of your CYFR can change it.", [
    ...part("Devices", devices, "None waits."),
    ...part("Answered for good", answered, "Nothing: you are asked each time."),
    ...part("Chats", reaching, "None reaches your Aqua."),
    ...part("Credentials a restore suspended", suspended, "None."),
    ...(isAdministrator ? [el("h3", {}, "People"), gives("Invite someone", () => forms.invite())] : []),
  ], undefined, called);
  // What could not be read is said, and never shown as nothing.
  if (!waiting || !known || !answers || !entries || !chats || "refusal" in me) forms.status.textContent = "Not all of this could be read. Open this page again.";
  return filled;
}
