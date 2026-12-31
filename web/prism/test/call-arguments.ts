// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { readFileSync } from "node:fs";
import { Ajv, type AnySchema, type ErrorObject, type ValidateFunction } from "ajv";

const { operations } = JSON.parse(readFileSync(new URL("./generated/call-arguments.json", import.meta.url), "utf8")) as { operations: Record<string, AnySchema> };
const ajv = new Ajv({ allErrors: true, ownProperties: true });
ajv.addKeyword({
  keyword: "maxDocumentBytes",
  type: "object",
  schemaType: "number",
  validate: (most: number, value: unknown) => Buffer.byteLength(JSON.stringify(value), "utf8") <= most,
});
const validators = new Map<string, ValidateFunction>();

function field({ instancePath, schemaPath, keyword, params, message }: ErrorObject): string {
  const path = instancePath.split("/").slice(1).map((part) => part.replaceAll("~1", "/").replaceAll("~0", "~"));
  if (keyword === "required") return `${[...path, params.missingProperty].join(".")} is required`;
  if (keyword === "additionalProperties") return `${[...path, params.additionalProperty].join(".")} is unknown`;
  if (keyword === "maxDocumentBytes") return `${path.join(".")} exceeds the document byte limit`;
  if (keyword === "pattern") {
    const why = schemaPath.startsWith("#/anyOf/") ? "must contain visible text" : "has the wrong identifier kind or spelling";
    return `${path.join(".")} ${why}`;
  }
  return `${path.join(".") || "arguments"} ${message}`;
}

/** Refuses the arguments that would reach a home over JSON. */
export function callProblem(op: string, args: unknown): string | undefined {
  if (!Object.hasOwn(operations, op)) return `${op}: unknown operation`;
  let validate = validators.get(op);
  if (!validate) {
    validate = ajv.compile(operations[op]!);
    validators.set(op, validate);
  }
  const json = JSON.stringify(args);
  if (!validate(json === undefined ? undefined : JSON.parse(json))) {
    return `${op}: ${[...new Set(validate.errors?.map(field))].join("; ")}`;
  }
}

export class CallArgumentsError extends Error {}
