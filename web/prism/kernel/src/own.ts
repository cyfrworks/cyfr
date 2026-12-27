// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own page: what lets something act for its person, and only
// the kernel may change. Which devices sign in as them, what they answered
// for good, which chats reach their Aqua, and what was suspended. It is
// opened from the kernel's bar alone, and no lower ring can ask for it.

import type { Confirmations } from "./confirm.ts";
import { el } from "./dom.ts";
import { type Forms, PLATFORMS } from "./forms.ts";
import { isObject } from "./wire/port.ts";

type Held = Record<string, unknown>;
type Act = [label: string, op: string, args: Held];

const again = (item: unknown): Act => ["Use again", "system.reenable", { item }];
const part = (title: string, rows: HTMLElement[], none = ""): HTMLElement[] => [el("h3", {}, title), ...(rows.length > 0 ? rows : [el("p", {}, none)])];

/** Reads how all of it stands and shows it, if `may` still says so by then. */
export async function showOwn(calls: Confirmations, forms: Forms, may: () => boolean): Promise<void> {
  const status = el("p", { class: "status", role: "status" });
  /** What could not be read is said, and never shown as nothing. */
  let unread = "";
  const missed = () => ((unread = "Not all of this could be read. Open this page again."), undefined);
  const read = async (op: string, name: string): Promise<Held> => {
    const outcome = await calls.call(op, {});
    const answer = "ok" in outcome && isObject(outcome.ok) ? outcome.ok[name] : undefined;
    return (isObject(answer) ? answer : missed()) ?? {};
  };
  const list = async (op: string, name: string, key: string) => (await calls.list(op, name, key)) ?? missed() ?? [];
  /** One thing, how it stands, and what its person can do about it. */
  const row = (what: unknown, stands: string, ...acts: Act[]): HTMLElement => {
    const made = el("div", { class: "row" }, el("p", {}, el("strong", {}, String(what)), ` ${stands}`));
    for (const [label, op, args] of acts) {
      const button = el("button", { type: "button" }, label);
      button.addEventListener("click", async () => {
        // A click that was on its way before the page was there gives nobody anything.
        if (performance.now() < forms.armedAt) return;
        button.disabled = true;
        const outcome = await calls.call(op, args);
        button.disabled = false;
        if (!("refusal" in outcome)) made.replaceChildren(el("p", {}, `${what}: done.`));
        // A change to sign for is asked by the home's card, over this page.
        else if (outcome.refusal.class !== "confirmation_required") status.textContent = outcome.refusal.message;
      });
      made.append(button);
    }
    return made;
  };
  const invite = el("button", { type: "button" }, "Invite someone");
  invite.addEventListener("click", () => void (performance.now() < forms.armedAt || forms.invite()));

  const [waiting, listed, me, answers, chats, entries] = await Promise.all([
    read("pairing.waiting", "waiting"),
    read("session.list", "listed"),
    read("athanor.get", "athanor"),
    list("system.answers", "answers", "answer"),
    list("channel.list", "channels", "channel"),
    list("vault.list", "entries", "entry"),
  ]);
  if (!may()) return;
  const those = (devices: unknown) => (Array.isArray(devices) ? devices.filter(isObject) : []);
  const devices = [
    ...those(waiting.devices).map(({ device, name }) =>
      row(name, "asks to sign in as you", ["Refuse", "pairing.settle", { device, verdict: "refuse" }], ["Let in", "pairing.settle", { device, verdict: "admit" }]),
    ),
    ...those(listed.devices).filter(({ state }) => state === "removed").map(({ device, name }) => row(name, "removed", ["Let back in", "pairing.readmit", { device }])),
  ];
  const answered = answers.map(({ answer, verdict, caller, about }) => {
    const broaden: Act[] = verdict === "allow" && String(caller).startsWith("r:") ? [["Allow for any reagent", "system.broaden", { answer }]] : [];
    return row(caller, `${verdict === "allow" ? "always allowed" : "always denied"}: ${about}`, ["Forget", "system.forget", { answer }], ...broaden);
  });
  const reaching = chats.filter(({ state }) => state !== "revoked").map(({ channel, platform, label, chat, state, reason, allow_once }) => {
    const update = (label: string, change: Held): Act[] => [[label, "channel.update", { channel, ...change }]];
    // One that waits for its code is neither paused nor suspended. What else took one away is given back by a signature.
    const goes = state === "active" ? update("Pause", { paused: true }) : reason === "paused" ? update("Go on", { paused: false }) : reason === "unpaired" ? [] : [again(channel)];
    const once = allow_once === true ? update("Stop allowing from it", { allow_once: false }) : update("Let it allow once", { allow_once: true });
    const stands = [chat, reason ?? state, allow_once === true ? "may allow something once" : ""].filter(Boolean).join(", ");
    return row(label ?? PLATFORMS[String(platform)], stands, ...once, ...goes);
  });
  const suspended = entries.filter(({ state }) => state === "suspended").map(({ entry, name }) => row(name, "suspended", again(entry)));
  status.textContent = unread;
  void forms.ask("Security", "What may act for you here. Only this page of your CYFR can change it.", [
    ...part("Devices", devices, "None waits."),
    ...part("Answered for good", answered, "Nothing: you are asked each time."),
    ...part("Chats", reaching, "None reaches your Aqua."),
    ...(suspended.length > 0 ? part("Suspended credentials", suspended) : []),
    ...(me.administrator === true ? part("People", [invite]) : []),
    status,
  ]);
}
