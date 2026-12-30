// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The first files of an entry a person writes: ones that build as they are,
// to be changed from there. A reagent's are the first example of the shipped
// scroll's `builder`.

/** A path in a source, and what the file holds. */
export type Written = [path: string, text: string];

export const WORLD = `package local:starter@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;

    export api: interface {
        /// Greets someone by name.
        greet: async func(name: string) -> string;
    }
}
`;

export const PROGRAM = `wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use exports::api::Guest;

struct Reagent;

impl Guest for Reagent {
    async fn greet(name: String) -> String {
        format!("Hello, {name}.")
    }
}

export!(Reagent);
`;

const skill = (name: string) => `---
name: ${name}
description: Say here when a program should read this.
---

# ${name}

Write here what it should know or do.
`;

/** The file of a source that says what it makes. */
export const MANIFEST = "cyfr-manifest.json";
/** The files the reagent or the scroll `entry` begins with, its manifest first. */
export function starter(entry: string, version = "0.1.0"): [Written, ...Written[]] {
  const [kind, named = ""] = entry.split(":");
  const dot = named.lastIndexOf(".");
  const name = named.slice(dot + 1);
  const manifest = (more: object): Written => [MANIFEST, `${JSON.stringify({ name, publisher: named.slice(0, dot), version, ...more }, null, 2)}\n`];
  return kind === "s"
    ? [manifest({ description: `What ${name} is for`, scroll: {} }), ["SKILL.md", skill(name)]]
    : [manifest({ description: "Greets someone by name" }), ["wit/world.wit", WORLD], ["src/lib.rs", PROGRAM]];
}

/** The version after `version` that says something was added. */
export function raised(version: string): string {
  const [major = "0", minor = "0"] = version.split(/[.+-]/);
  return `${major}.${BigInt(minor) + 1n}.0`;
}
