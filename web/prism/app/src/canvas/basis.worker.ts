// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The transcoder's worker: it runs the Basis Universal module, which three
// ships and `app/inventory.json` pins, over one KTX2 texture at a time. The
// module unpacks Zstandard by itself, and refuses a level that is not the
// size its texture says.
//
// `work` is started from its own text, so it names nothing outside itself.
// The module speaks Embind. The glue that is published beside it writes
// functions out of text, which the application's policy forbids, and asks a
// network for the module; this binds the one class that is needed, by the
// names the pinned module gives its imports and exports. Another module has
// other names: they are the `wasmImports` and `wasmExports` of its
// `basis_transcoder.js`.

/** The module itself, sent once before anything is asked. */
export interface Begin {
  basis: Uint8Array;
}

/** One texture to transcode: its file, the module's number for the format, and the first level that is wanted. */
export interface Ask {
  file: Uint8Array;
  format: number;
  from: number;
}

export interface Level {
  data: Uint8Array<ArrayBuffer>;
  width: number;
  height: number;
}

/** The levels from the one that was asked for, the largest first, or none where the texture could not be read. */
export interface Answer {
  levels?: Level[];
}

export function work(): void {
  type Call = (...args: number[]) => number;
  /** How a type crosses: out of the module, and into it. */
  interface Wire {
    from(value: number): unknown;
    to(value: unknown): number;
  }
  interface Exports extends WebAssembly.Exports {
    /** Its memory, its table of functions, and what is run once before any of them. */
    L: WebAssembly.Memory;
    P: WebAssembly.Table;
    M(): void;
  }

  async function begin(bytes: Uint8Array<ArrayBuffer>): Promise<(ask: Ask) => Level[]> {
    let exports: Exports;
    const u8 = () => new Uint8Array(exports.L.buffer);
    const u32 = (at: number) => new DataView(exports.L.buffer).getUint32(at, true);
    const text = (at: number) => new TextDecoder("latin1").decode(u8().slice(at, u8().indexOf(0, at)));
    const callable = (at: number) => exports.P.get(at) as Call;

    // What the module holds of this side's values, each by its handle and counted. The first four are fixed.
    const held = new Map<number, { value: unknown; uses: number }>([undefined, null, true, false].map((value, nth) => [2 + nth * 2, { value, uses: Infinity }]));
    let handles = 10;
    const valueOf = (handle: number) => held.get(handle)?.value;
    const hold = (value: unknown) => {
      held.set((handles += 2), { value, uses: 1 });
      return handles;
    };
    const drop = (handle: number) => {
      const one = held.get(handle);
      if (one && --one.uses === 0) held.delete(handle);
    };

    const wires = new Map<number, Wire>();
    /** A type nothing was said of is a pointer, which stays the number it is. */
    const wire = (type: number): Wire => wires.get(type) ?? { from: (value) => value, to: Number };
    /** A function of the module's: the types of what it answers and takes are listed at `types`. */
    const bound = (count: number, types: number, invoker: number, target: number) => {
      const [answers, ...takes] = Array.from({ length: count }, (_, nth) => u32(types + nth * 4));
      return (...args: unknown[]) => wire(answers as number).from(callable(invoker)(target, ...takes.map((type, nth) => wire(type).to(args[nth]))));
    };
    const functions = new Map<string, (...args: unknown[]) => unknown>();
    const classes = new Map<number, string>();
    const named = (name: number) => text(name).split("(")[0];
    const callers: ((of: unknown, made: unknown, args: number) => number)[] = [];
    const fails = () => {
      throw new Error("the transcoder stopped");
    };

    const known: Record<string, (...args: number[]) => unknown> = {
      // What it says of itself as it begins: its types, its classes and its functions.
      J: (type) => void wires.set(type as number, { from: () => undefined, to: () => 0 }),
      I: (type) => void wires.set(type as number, { from: Boolean, to: Number }),
      l: (type, _name, _size, low) => void wires.set(type as number, { from: (value) => (low === 0 ? value >>> 0 : value | 0), to: Number }),
      H: (type) =>
        void wires.set(type as number, {
          from: (handle) => {
            const value = valueOf(handle);
            drop(handle);
            return value;
          },
          to: hold,
        }),
      w: (...said) => {
        const [type, name, destroys] = [said[0], said[10], said[12]] as [number, number, number];
        classes.set(type, text(name));
        functions.set(`${text(name)}.delete`, (at) => callable(destroys)(at as number));
      },
      v: (type, count, types, _signature, invoker, target) => void functions.set(`${classes.get(type as number)}.new`, bound(count as number, types as number, invoker as number, target as number)),
      d: (type, name, count, types, _signature, invoker, target) => void functions.set(`${classes.get(type as number)}.${named(name as number)}`, bound(count as number, types as number, invoker as number, target as number)),
      i: (name, count, types, _signature, invoker, target) => void functions.set(`${named(name as number)}`, bound(count as number, types as number, invoker as number, target as number)),
      // What it does with this side's values: it reads and writes the arrays it is given, and nothing else.
      b: (handle) => drop(handle as number),
      k: (handle) => {
        const one = held.get(handle as number);
        if (one) one.uses++;
      },
      h: (at) => hold(text(at as number)),
      g: (of, key) => hold((valueOf(of as number) as Record<string, unknown>)[valueOf(key as number) as string]),
      n: (handle, type) => wire(type as number).to(valueOf(handle as number)),
      r: (name) => hold(text(name as number) === "HEAP8" ? new Int8Array(exports.L.buffer) : fails()),
      x: (name) => hold(text(name as number) === "Uint8Array" ? Uint8Array : fails()),
      j: (count, types, kind) => {
        const [answers, ...takes] = Array.from({ length: count as number }, (_, nth) => u32((types as number) + nth * 4));
        return (
          callers.push((of, made, at) => {
            const args = takes.map((type, nth) => wire(type).from(u32(at + nth * 8)));
            return wire(answers as number).to(kind === 1 ? Reflect.construct(made as Function, args) : Reflect.apply(made as Function, of, args));
          }) - 1
        );
      },
      q: (caller, made, _destructors, args) => callers[caller as number]?.(undefined, valueOf(made as number), args as number),
      p: (caller, of, name, _destructors, args) => {
        const on = valueOf(of as number);
        return callers[caller as number]?.(on, (on as Record<string, unknown>)[text(name as number)], args as number);
      },
      // Its memory and its end.
      F: (to, from, count) => void u8().copyWithin(to as number, from as number, (from as number) + (count as number)),
      D: (size) => {
        const more = Math.ceil(((size as number) - exports.L.buffer.byteLength) / 65_536);
        try {
          exports.L.grow(more);
          return 1;
        } catch {
          return 0;
        }
      },
      K: fails,
      G: fails,
    };
    const module = await WebAssembly.compile(bytes);
    // What is left is what it says of types nothing here uses, and what it would print.
    const imports = Object.fromEntries(WebAssembly.Module.imports(module).map(({ name }) => [name, known[name] ?? (() => 0)]));
    exports = (await WebAssembly.instantiate(module, { a: imports as WebAssembly.ModuleImports })).exports as Exports;
    exports.M();
    const call = (name: string, ...args: unknown[]) => (functions.get(name) ?? fails)(...args);
    call("initializeBasis");

    return ({ file, format, from }) => {
      const texture = call("KTX2File.new", file);
      const ask = (name: string, ...args: unknown[]) => call(`KTX2File.${name}`, texture, ...args);
      try {
        if (!ask("isValid") || !ask("startTranscoding")) return fails();
        return Array.from({ length: (ask("getLevels") as number) - from }, (_, nth) => {
          const level = from + nth;
          const data = new Uint8Array(ask("getImageTranscodedSizeInBytes", level, 0, 0, format) as number);
          if (!ask("transcodeImage", data, level, 0, 0, format, 0, -1, -1)) return fails();
          return { data, width: Math.max(1, (ask("getWidth") as number) >> level), height: Math.max(1, (ask("getHeight") as number) >> level) };
        });
      } finally {
        ask("close");
        ask("delete");
      }
    };
  }

  /** Answers. Where the levels cannot be sent, that is the answer; where nothing can be, the worker fails aloud, which its starter hears. */
  const says = (answer: Answer) => {
    try {
      self.postMessage(answer, { transfer: (answer.levels ?? []).map((level) => level.data.buffer) });
    } catch (why) {
      if (answer.levels) says({});
      else self.reportError(why);
    }
  };
  let begun: ReturnType<typeof begin>;
  self.addEventListener("message", async ({ data }: MessageEvent<Begin | Ask>) => {
    if ("basis" in data) {
      begun = begin(data.basis as Uint8Array<ArrayBuffer>);
      return;
    }
    let answer: Answer = {};
    try {
      answer = { levels: (await begun)(data) };
    } catch {
      // It could not be read, and the answer says so.
    }
    says(answer);
  });
  // Something that was sent here did not arrive: what waits for it is told.
  self.addEventListener("messageerror", () => says({}));
}
