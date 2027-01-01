// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a check comes to, and arithmetic that never wraps: a sum or a product
// past what a number holds exactly is a refusal, never a smaller number.

/** What was checked, or a sentence saying why it is not drawn. */
export type Checked<Is> = { ok: Is } | { refused: string };

/** Thrown inside a reader of bytes, and answered as a refusal at its edge. */
export class Unfit extends Error {}

export function unfit(says: string): never {
  throw new Unfit(says);
}

/** Runs a reader, and answers what it threw as a refusal. */
export function checked<Is>(read: () => Is): Checked<Is> {
  try {
    return { ok: read() };
  } catch (error) {
    if (error instanceof Unfit) return { refused: error.message };
    throw error;
  }
}

const whole = (value: number) => (Number.isSafeInteger(value) && value >= 0 ? value : unfit("It holds a count too large for any screen."));

/** The sum of counts, each of them and the whole within what a number holds exactly. */
export function plus(...counts: number[]): number {
  let sum = 0;
  for (const count of counts) sum = whole(sum + whole(count));
  return sum;
}

/** The product of counts, held the same way. */
export function times(...counts: number[]): number {
  let product = 1;
  for (const count of counts) product = whole(product * whole(count));
  return product;
}

/** What a table holds under a name a file wrote: its own entry, and never one every object has. */
export const own = <Is>(table: Readonly<Record<string, Is>>, name: string | number): Is | undefined => (Object.hasOwn(table, name) ? table[name] : undefined);

/** A count read from a file: a whole number that is not negative. */
export const count = (value: unknown): number => (typeof value === "number" ? whole(value) : unfit("It holds a count that is not a number."));
