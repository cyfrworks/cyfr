// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The five shipped tinctures, as their own folders have them, and what each
// is opened on: the vectors its streams were made to, with a link in one
// card for a page to draw.

import { readFileSync, readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";

import type { Json, Opening } from "./tincture-home.ts";

const SEEDS = new URL("../../../seed/entries/local/t/", import.meta.url);
const fixture = (path: string): Json => JSON.parse(readFileSync(new URL(`../../../${path}`, import.meta.url), "utf8"));
const files = (folder: URL): string[] => readdirSync(folder, { recursive: true, withFileTypes: true }).filter((it) => it.isFile()).map((it) => `${it.parentPath}/${it.name}`);

export interface Seed {
  name: string;
  /** Its version's folder, and the page a frame opens with. */
  folder: string;
  page: string;
  /** What its manifest reads, and the members of `window.cyfr` its own source names. */
  data: string[];
  members: string[];
  /** The scripts a home serves of it, as they shipped. */
  scripts: string;
  model: string | undefined;
}

export const seeds: Seed[] = readdirSync(SEEDS).sort().map((name) => {
  const [version, ...others] = readdirSync(new URL(`${name}/`, SEEDS));
  if (!version || others.length > 0) throw new Error(`${name} ships one version`);
  const folder = new URL(`${name}/${version}/`, SEEDS);
  const { tincture } = JSON.parse(readFileSync(new URL("cyfr-manifest.json", folder), "utf8"));
  const all = files(folder);
  const built = all.some((path) => path.includes("/dist/"));
  const source = all.filter((path) => (built ? /\/src\/[^/]+\.tsx?$/ : /\/app\.js$/).test(path)).map((path) => readFileSync(path, "utf8"));
  const code = source.join("\n").replace(/^\s*\/\/.*$/gm, "");
  return {
    name,
    folder: fileURLToPath(folder),
    page: tincture.entry,
    data: tincture.canvas?.data ?? [],
    members: [...new Set([...code.matchAll(/\b(?:cyfr|sdk)\.([a-zA-Z]+)\b/g)].map(([, member]) => member as string))].sort(),
    scripts: all.filter((path) => (built ? /\/dist\/.*\.js$/ : /\/app\.js$/).test(path)).map((path) => readFileSync(path, "utf8")).join("\n"),
    model: built ? new URL("src/model.ts", folder).href : undefined,
  };
});

/** A card whose text links to `link`, and the workspace thread it is in, as the daily thread that shows both. */
export function opening({ name, page, data }: Seed, frame: string, link: string, empty = false): Opening {
  const path = `/_t/${frame}/${page}`;
  if (data.length === 0) return { frame, path, streams: {} };
  const { workspace, daily } = fixture("tests/fixtures/cards_stream.json").bindings;
  const own = { ...daily.picture.find(({ id }: Json) => id === "daily"), open_more: 0, at_work: [] };
  const cards = workspace.picture.map((item: Json) => (item.card_kind === "note" ? { ...item, text: `The plan is at ${link}, as agreed.` } : item));
  const streams: Record<string, Json[]> = {
    "cards.changes": empty ? [own] : [own, ...cards],
    "runs.changes": empty ? [] : fixture("tests/fixtures/tincture_wire.json").stream_events["runs.changes"].map(({ event }: Json) => event),
    "schedules.changes": [],
    "schedule_runs.changes": [],
    "attention.changes": [],
  };
  const safe_areas = { top: 0, right: 0, bottom: 0, left: 0 };
  return {
    frame,
    path,
    canvas: {
      prefs: { document: { widgets: {}, canvas: {} }, revision: 3 },
      appearance: { mode: "dark", accent: "#6366f1", locale: "en-GB", time_zone: "Europe/Lisbon", safe_areas },
      person: { name: "Ada" },
    },
    thread: { kind: "daily", id: "daily", title: "Today" },
    streams: Object.fromEntries(data.map((stream) => [stream, streams[stream] as Json[]])),
  };
}
