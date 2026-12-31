// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a function is given, as a person fills it in: a field for each argument
// that has to be there and is a text, a number, a yes or no, or one of a few,
// and JSON for the rest, which is held to the function's types before it is
// sent. How each type is written in JSON is `contracts/vectors/json_form.json`.

import { type Child, el } from "./dom.ts";
import { Missing, object } from "./parts.ts";

/** A type, as a functions document writes it: the name of a plain one, or an object of its one kind. */
export type Type = string | { [kind: string]: any } | null;
interface Case {
  name: string;
  type?: Type;
}
/** A function as its reagent's functions document has it. */
export interface Described {
  name: string;
  /** Whether what it takes and answers has a form in JSON: nothing else is called from here. */
  json?: boolean;
  params?: { name: string; type: Type }[];
}
type Given = Record<string, unknown>;

const INTEGER = /^([su])(8|16|32|64)$/;
const kindOf = (type: Type): [kind: string, of: any] => (typeof type === "object" && type !== null ? (Object.entries(type)[0] ?? ["", undefined]) : [type ?? "", undefined]);
const isLeftOut = (type: Type) => kindOf(type)[0] === "option";
/** The names of the few that a value is one of, where it is that. */
const few = (type: Type): string[] | undefined => {
  const [kind, of] = kindOf(type);
  return kind === "enum" ? of.cases.map(({ name }: Case) => name) : undefined;
};
const casesOf = (kind: string, of: any): Case[] => (kind === "result" ? ["ok", "err"].map((name) => ({ name, type: of[name] })) : of.cases);

/** What is written of an option that is `of` something, and is not none: one that may itself be none says so in an object, so that the two are told apart. */
const some = (of: Type): string => (isLeftOut(of) ? `{"some": ${form(of)}}` : form(of));

/** `type` in words, as its value is written in JSON. */
export function form(type: Type): string {
  const [kind, of] = kindOf(type);
  if (INTEGER.test(kind) || kind === "f32" || kind === "f64") return "number";
  switch (kind) {
    case "bool":
      return "true or false";
    case "option":
      return `${some(of)} or null`;
    case "list":
      return of === "u8" ? "bytes in base64" : `[${form(of)}, …]`;
    case "tuple":
      return `[${of.map(form).join(", ")}]`;
    case "record":
      return `{${of.fields.map((one: Case) => `"${one.name}": ${form(one.type ?? null)}`).join(", ")}}`;
    case "enum":
      return of.cases.map(({ name }: Case) => `"${name}"`).join(" or ");
    case "flags":
      return `a list of some of ${of.flags.map(({ name }: Case) => `"${name}"`).join(", ")}, in this order`;
    case "variant":
    case "result":
      return casesOf(kind, of).map(({ name, type }) => (type == null ? `"${name}"` : `{"${name}": ${form(type)}}`)).join(" or ");
    default:
      return "text";
  }
}

/** Where `value` is no `type`, and nothing where it is one: `at` is what it is called. */
export function fault(type: Type, value: unknown, at: string): string | undefined {
  const [kind, of] = kindOf(type);
  const no = `${at} has to be ${form(type)}.`;
  const [, sign, bits] = INTEGER.exec(kind) ?? [];
  if (sign !== undefined) {
    const most = 2 ** (Number(bits) - (sign === "s" ? 1 : 0)) - 1;
    if (!Number.isSafeInteger(value)) return `${at} has to be a whole number.`;
    const [low, number] = [sign === "s" ? -most - 1 : 0, value as number];
    return number < low || number > most ? `${at} has to be a whole number from ${low} to ${most}.` : undefined;
  }
  const isObject = typeof value === "object" && value !== null && !Array.isArray(value);
  switch (kind) {
    case "bool":
      return typeof value === "boolean" ? undefined : no;
    case "f32":
    case "f64":
      return typeof value === "number" || ["NaN", "Infinity", "-Infinity"].includes(value as string) ? undefined : no;
    case "char":
      return typeof value === "string" && [...value].length === 1 ? undefined : `${at} has to be one letter.`;
    case "string":
      return typeof value === "string" ? undefined : no;
    case "option":
      if (value === null) return undefined;
      if (!isLeftOut(of)) return fault(of, value, at);
      return isObject && Object.keys(value as Given).join("\n") === "some" ? fault(of, (value as Given)["some"], `${at}, some,`) : no;
    case "list":
      if (of === "u8") return typeof value === "string" && /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/][AQgw]==|[A-Za-z0-9+/]{2}[AEIMQUYcgkosw048]=)?$/.test(value) ? undefined : no;
      return Array.isArray(value) ? first(value.map((one, nth) => fault(of, one, `${at}, number ${nth + 1},`))) : no;
    case "tuple":
      return Array.isArray(value) && value.length === of.length ? first(of.map((one: Type, nth: number) => fault(one, value[nth], `${at}, number ${nth + 1},`))) : no;
    case "record":
      return isObject ? faults(of.fields, value as Given, `${at}, `) : no;
    case "enum":
      return few(type)?.includes(value as string) ? undefined : no;
    case "flags":
      // Each once, in the order there is.
      return Array.isArray(value) && value.join("\n") === of.flags.map(({ name }: Case) => name).filter((name: string) => value.includes(name)).join("\n") ? undefined : no;
    case "variant":
    case "result": {
      const [name, held, ...more] = isObject ? Object.entries(value as Given).flat() : [value, undefined];
      const chosen = casesOf(kind, of).find((one) => one.name === name);
      if (!chosen || more.length > 0 || isObject !== (chosen.type != null)) return no;
      return chosen.type == null ? undefined : fault(chosen.type, held, `${at}, ${name},`);
    }
    default:
      return undefined;
  }
}
const first = (found: (string | undefined)[]) => found.find((one) => one !== undefined);
/** The first thing wrong with `given`, of what has the names and types `of`: one that is missing, that nobody knows, or that is of another type. */
function faults(of: Case[], given: Given, at = ""): string | undefined {
  const other = Object.keys(given).find((name) => !of.some((one) => one.name === name));
  if (other !== undefined) return `${at}${other} is nothing it takes.`;
  return first(of.map(({ name, type = null }) => (Object.hasOwn(given, name) ? fault(type, given[name], `${at}${name}`) : isLeftOut(type) ? undefined : `${at}${name} is missing.`)));
}

/** A value of `type` to begin from, where its reagent shows none. */
function begun(type: Type): unknown {
  const [kind, of] = kindOf(type);
  if (INTEGER.test(kind) || kind === "f32" || kind === "f64") return 0;
  switch (kind) {
    case "bool":
      return false;
    case "option":
      return null;
    case "list":
      return of === "u8" ? "" : [];
    case "tuple":
      return of.map(begun);
    case "record":
      return Object.fromEntries(of.fields.filter((one: Case) => !isLeftOut(one.type ?? null)).map((one: Case) => [one.name, begun(one.type ?? null)]));
    case "flags":
      return [];
    case "enum":
    case "variant":
    case "result": {
      const [one] = casesOf(kind, of);
      return one?.type == null ? one?.name : { [one.name]: begun(one.type) };
    }
    default:
      return "";
  }
}

/** What stands in the fields of a function's arguments, as it was typed: by the name of each, and what the rest is given as JSON. */
export interface Typed {
  own: Map<string, string>;
  rest?: string | undefined;
}

/** What is filled in of what a function is given. */
export interface Arguments {
  elements: HTMLElement[];
  typed(): Typed;
  /** Has the fields say what was `typed` of the same function before, as far as it has them. */
  takes(typed: Typed): void;
  /** Whether nobody changed any of it: what was there before is no worse for that. */
  isUntouched(): boolean;
  /** Fails, and says why, where the function would take it for none of its arguments. */
  read(): Given;
}
export const labelled = (label: string, control: HTMLElement, ...more: Child[]) => el("label", {}, el("span", {}, label), control, ...more);

/** An argument's own field, where it has to be there and is as plain as that. What is there already and nobody touches is read as it was. */
function plain(name: string, type: Type, was: unknown, example: unknown): { element: HTMLElement; control: { value: string }; isUntouched(): boolean; read(): unknown } | undefined {
  const [kind] = kindOf(type);
  const isNumber = INTEGER.test(kind) || kind === "f32" || kind === "f64";
  const options = kind === "bool" ? [["true", "Yes"], ["false", "No"]] : few(type)?.map((one) => [one, one]);
  if (!options && !isNumber && kind !== "string" && kind !== "char") return undefined;
  if (was !== undefined && fault(type, was, name) !== undefined) return undefined;
  const like = example === undefined ? undefined : String(example);
  const control = options
    ? el("select", {}, ...[["", "Choose one"], ...options].map(([of, words]) => el("option", { value: of }, words)))
    : isNumber
      ? el("input", { type: "number", step: kind.startsWith("f") ? "any" : "1", placeholder: like })
      // A line of a browser's own drops what ends one, and a text may have several.
      : kind === "string" ? el("textarea", { rows: "1", placeholder: like, spellcheck: "false" }) : el("input", { type: "text", placeholder: like, autocomplete: "off" });
  control.value = was === undefined ? "" : String(was);
  const began = control.value;
  return {
    element: labelled(name, control),
    control,
    isUntouched: () => control.value === began,
    read() {
      const { value } = control;
      if (was !== undefined && value === began) return was;
      if (value === "") throw new Missing(`${name} is missing, or cannot be read.`);
      const said = kind === "bool" ? value === "true" : isNumber ? Number(value) : value;
      const why = fault(type, said, name);
      if (why) throw new Missing(why);
      return said;
    },
  };
}

/** What a person fills in of what `called` is given: as it `is`, or begun with what its reagent shows as an `example`. The argument `fills` is the home's to give. */
export function given(called: Described, is: Given | undefined, example: Given = {}, fills?: string): Arguments {
  const params = (called.params ?? []).filter(({ name }) => name !== fills);
  const own = new Map(params.flatMap(({ name, type }) => {
    const field = isLeftOut(type) ? undefined : plain(name, type, is?.[name], example[name]);
    return field ? [[name, field] as const] : [];
  }));
  const others = params.filter(({ name }) => !own.has(name));
  const rest: Given = is ? Object.fromEntries(Object.entries(is).filter(([name]) => !own.has(name))) : Object.fromEntries(others.filter(({ type }) => !isLeftOut(type)).map(({ name, type }) => [name, example[name] ?? begun(type)]));
  const elements = [...own.values()].map(({ element }) => element);
  const isShown = others.length > 0 || Object.keys(rest).length > 0;
  const text = el("textarea", { rows: "4" });
  text.value = JSON.stringify(rest, null, 2);
  const began = text.value;
  if (isShown) {
    const says = others.map(({ name, type }) => `${name}${isLeftOut(type) ? ", which may be left out" : ""}: ${isLeftOut(type) ? some(kindOf(type)[1]) : form(type)}.`);
    elements.push(labelled(own.size > 0 ? "And with" : "With", text, el("span", { class: "quiet" }, `A JSON object. ${says.join(" ")}`)));
  }
  if (elements.length === 0) elements.push(el("p", { class: "quiet" }, `${called.name} is given ${fills === undefined ? "nothing" : "the delivery, and nothing else"}.`));
  return {
    elements,
    // What nobody wrote says nothing of another function.
    typed: () => ({ own: new Map([...own].map(([name, { control }]) => [name, control.value])), rest: isShown && (is || text.value !== began) ? text.value : undefined }),
    takes(typed) {
      for (const [name, { control }] of own) control.value = typed.own.get(name) ?? control.value;
      text.value = typed.rest ?? text.value;
    },
    isUntouched: () => text.value === began && [...own.values()].every((field) => field.isUntouched()),
    read() {
      const read = Object.fromEntries([...own].map(([name, field]) => [name, field.read()]));
      const more = !isShown || text.value === began ? rest : (object(text.value, "What else it is given") as Given);
      const twice = Object.keys(more).find((name) => own.has(name));
      if (twice !== undefined) throw new Missing(`${twice} is given twice: in its own field, and in the JSON. Take it out of the JSON.`);
      const all = { ...more, ...read };
      // What the home fills in is said by whoever asks it whether it does.
      const { [fills ?? ""]: _, ...checked } = all;
      const why = faults(params, checked);
      if (why) throw new Missing(why);
      return all;
    },
  };
}
