#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Build the components the runner's JSON boundary is tested through
# (apps/locus/runner/tests/runner/boundary.rs) from the JSON form's vector file,
# contracts/vectors/json_form.json, with _tools/wasm-tools at the version
# scripts/wasm-tools.sh pins:
#
#   types.wit/.wasm    one root function per `types` case: t<N>(v: T) -> T,
#                      and for a type with no JSON form t<N>(v: T); and
#                      numbers(v: list<u32>) -> list<u32>, the threshold
#                      test's list of numbers, and deep(v: T) -> T, T a
#                      list nested 95 deep, the deepest wasm-tools admits
#   files.wit/.wasm    the first `functions` case's document (the files
#                      reagent's api), its functions written back as WIT
#   shapes.wit/.wasm   the second `functions` case's WIT, given whole
#
# each made as the vector's comment describes: `wasm-tools component embed
# --dummy`, then `wasm-tools component new`. The components are compiled
# by the tests, never instantiated.
#
#   build.sh            build and write
#   build.sh --check    build and compare with what is checked in
set -euo pipefail

case "$#:${1:-}" in
  0: | 1:--check) ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../../.." && pwd -P)
vector=$root/contracts/vectors/json_form.json
wasm_tools=$root/_tools/wasm-tools
pinned=$("$root/scripts/wasm-tools.sh" version)
case "$("$wasm_tools" --version 2>/dev/null)" in
  "wasm-tools $pinned "*) ;;
  *) echo "build.sh needs $wasm_tools at $pinned (scripts/wasm-tools.sh install _tools)" >&2; exit 69 ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
out=$work/out
mkdir -p "$out"

python3 -I - "$vector" "$out" <<'PY'
import json, sys

vector, out = sys.argv[1], sys.argv[2]
with open(vector) as f:
    doc = json.load(f)

KEYWORDS = {
    "as", "async", "bool", "borrow", "char", "constructor", "enum", "error-context",
    "export", "f32", "f64", "flags", "float32", "float64", "from", "func", "future",
    "import", "include", "interface", "list", "option", "own", "package", "record",
    "resource", "result", "s16", "s32", "s64", "s8", "static", "stream", "string",
    "tuple", "type", "u16", "u32", "u64", "u8", "use", "variant", "with", "world",
}

def ident(name):
    return "%" + name if name in KEYWORDS else name

def docs(text, indent):
    return "".join(f"{indent}/// {line}\n" for line in text.split("\n")) if text else ""

# types: one root function per case.
defines, seen = [], set()
funcs = []
for n, case in enumerate(doc["types"]):
    define = case.get("define")
    if define and define not in seen:
        seen.add(define)
        defines.append("\n".join("    " + line if line else "" for line in define.split("\n")))
    wit = case["wit"]
    if case["schema"] is None:
        funcs.append(f"    export t{n}: func(v: {wit});")
    else:
        funcs.append(f"    export t{n}: func(v: {wit}) -> {wit};")
funcs.append("    export numbers: func(v: list<u32>) -> list<u32>;")
deep = "list<" * 95 + "u32" + ">" * 95
funcs.append(f"    export deep: func(v: {deep}) -> {deep};")
with open(f"{out}/types.wit", "w") as f:
    f.write("package test:types;\n\nworld types {\n")
    f.write("\n\n".join(defines) + "\n\n")
    f.write("\n".join(funcs) + "\n}\n")

# files: the functions document written back as WIT. Each named type is
# defined once, before its first use.
case = doc["functions"][0]
named, order = {}, []

def wit_type(t):
    if isinstance(t, str):
        return t
    (kind, body), = t.items()
    if kind in ("list", "option"):
        return f"{kind}<{wit_type(body)}>"
    if kind == "tuple":
        return "tuple<" + ", ".join(wit_type(x) for x in body) + ">"
    if kind == "result":
        ok, err = body["ok"], body["err"]
        if ok is None and err is None:
            return "result"
        if ok is None:
            return f"result<_, {wit_type(err)}>"
        if err is None:
            return f"result<{wit_type(ok)}>"
        return f"result<{wit_type(ok)}, {wit_type(err)}>"
    if kind in ("own", "borrow"):
        return f"{kind}<{ident(body)}>"
    if kind in ("stream", "future"):
        return kind if body is None else f"{kind}<{wit_type(body)}>"
    name = body["name"]
    if name not in named:
        named[name] = None
        if kind == "record":
            lines = [docs(x["docs"], "        ") + f"        {ident(x['name'])}: {wit_type(x['type'])},"
                     for x in body["fields"]]
        elif kind == "variant":
            lines = [docs(x["docs"], "        ") + f"        {ident(x['name'])}"
                     + ("" if x["type"] is None else f"({wit_type(x['type'])})") + ","
                     for x in body["cases"]]
        elif kind in ("enum", "flags"):
            key = "cases" if kind == "enum" else "flags"
            lines = [docs(x["docs"], "        ") + f"        {ident(x['name'])}," for x in body[key]]
        else:
            raise SystemExit(f"unknown kind {kind}")
        named[name] = docs(body["docs"], "    ") + f"    {kind} {ident(name)} {{\n" + "\n".join(lines) + "\n    }"
        order.append(name)
    return ident(name)

instances = {}
for fn in case["functions"]:
    instance, func = fn["name"].split("#")
    params = ", ".join(f"{ident(p['name'])}: {wit_type(p['type'])}" for p in fn["params"])
    result = "" if fn["result"] is None else f" -> {wit_type(fn['result'])}"
    instances.setdefault(instance, []).append(docs(fn["docs"], "    ") + f"    {ident(func)}: func({params}){result};")
# A plain-named export (`api`) is an interface the world declares inline.
with open(f"{out}/files.wit", "w") as f:
    f.write("package test:files;\n\nworld files {\n")
    for instance, lines in instances.items():
        f.write(f"    export {ident(instance)}: interface {{\n")
        f.write("\n\n".join("\n".join("    " + l if l else "" for l in named[n].split("\n")) for n in order) + "\n\n")
        f.write("\n".join("    " + l for l in "\n".join(lines).split("\n")) + "\n    }\n")
    f.write("}\n")

# shapes: the second case's WIT, whole.
with open(f"{out}/shapes.wit", "w") as f:
    f.write(doc["functions"][1]["wit"])
PY

for name in types files shapes; do
    "$wasm_tools" component embed --dummy "$out/$name.wit" -o "$work/$name.core.wasm"
    "$wasm_tools" component new "$work/$name.core.wasm" -o "$out/$name.wasm"
    "$wasm_tools" validate --features all "$out/$name.wasm"
done

if [ "${1:-}" = --check ]; then
  status=0
  for file in types.wit types.wasm files.wit files.wasm shapes.wit shapes.wasm; do
    cmp -s "$out/$file" "$here/$file" || { echo "$file differs from what the vector builds" >&2; status=1; }
  done
  exit $status
fi
cp "$out"/*.wit "$out"/*.wasm "$here/"
