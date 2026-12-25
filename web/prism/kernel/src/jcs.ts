// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canonical form of a JSON value (RFC 8785): members in the order of
// their names' UTF-16 units, numbers and strings as ECMAScript writes them,
// and no space. Two sides that hold the same value write the same bytes.

/** `value` in its canonical form. Throws for what JSON does not hold. */
export function canonical(value: unknown): string {
  if (value === null || typeof value === "boolean" || typeof value === "string") {
    return JSON.stringify(value);
  }
  if (typeof value === "number") {
    if (!Number.isFinite(value)) throw new TypeError("no canonical form: a number JSON has none of");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (typeof value === "object") {
    const held = value as Record<string, unknown>;
    const members = Object.keys(held)
      .filter((name) => held[name] !== undefined)
      .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))
      .map((name) => `${JSON.stringify(name)}:${canonical(held[name])}`);
    return `{${members.join(",")}}`;
  }
  throw new TypeError("no canonical form: not a JSON value");
}
