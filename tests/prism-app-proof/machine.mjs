// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The proof's homes where a system has no containers: each is the real one,
// `cyfrd`, `cyfr-teller` and Locus as `slice-proof/stack.mjs` lays them out, and
// they run in one small Linux that QEMU emulates (`machine/`). What is outside
// the homes runs on this computer: the world, the edges that end TLS, and the
// account pages.
//
// This computer has one address for all of their names, so one door stands at
// its port 443 and leads each connection on by the name that it asks for. A
// home's own way out leads to a door of its own, since each home has a world of
// its own.

import { spawn } from "node:child_process";
import { mkdir, mkdtemp, open, readFile, rm, writeFile } from "node:fs/promises";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { OUTSIDE, certificates, told } from "../slice-proof/stack.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
/** How long the homes take to begin at most, with every processor of theirs emulated. */
const BEGIN_MS = 90_000;
/** How many times the machine is begun at most: an emulator may stand still as it starts, and then nothing of the homes was tried. */
const TIMES = 3;

/** The files of the machine's that are written for this once, as a kernel unpacks them: an archive of cpio's, after the one that `machine/build.sh` made. */
function archive(files) {
  const pieces = [];
  let number = 0;
  const entry = (name, mode, data = Buffer.alloc(0)) => {
    const fields = [++number, mode, 0, 0, 1, 0, data.length, 0, 0, 0, 0, name.length + 1, 0];
    const head = Buffer.from(`070701${fields.map((field) => field.toString(16).padStart(8, "0")).join("")}${name}\0`);
    for (const piece of [head, data]) pieces.push(piece, Buffer.alloc(-piece.length & 3));
  };
  const folders = new Set(Object.keys(files).flatMap((name) => name.split("/").slice(0, -1).map((_, nth, parts) => parts.slice(0, nth + 1).join("/"))));
  for (const folder of [...folders].sort()) entry(folder, 0o040755);
  for (const [name, data] of Object.entries(files)) entry(name, 0o100644, Buffer.from(data));
  entry("TRAILER!!!", 0);
  return Buffer.concat(pieces);
}

/** The name that a TLS client's first words ask for, once all of them are there. */
function asked(words) {
  if (words.length < 5 || words.length < 5 + words.readUInt16BE(3)) return undefined;
  // Past the head of the record and of the hello, its version and its draw.
  let at = 5 + 4 + 2 + 32;
  at += 1 + words[at];
  at += 2 + words.readUInt16BE(at);
  at += 1 + words[at];
  const end = at + 2 + words.readUInt16BE(at);
  for (at += 2; at < end; at += 4 + words.readUInt16BE(at + 2)) {
    if (words.readUInt16BE(at) === 0) return words.toString("latin1", at + 9, at + 9 + words.readUInt16BE(at + 7));
  }
  return "";
}

/** Has it listen, and says at which port: to this computer alone, but for 443 on a Mac, which gives that to one who is not root at every address or at none. */
const listens = (server, port = 0) => new Promise((resolve, reject) => {
  const host = process.platform === "darwin" && port === 443 ? undefined : "127.0.0.1";
  server.once("error", reject).listen({ port, host }, () => resolve(server.address().port));
});
/** Ports of this computer's that nobody has. */
async function ports(many) {
  const servers = Array.from({ length: many }, () => createServer());
  const free = await Promise.all(servers.map((server) => listens(server)));
  await Promise.all(servers.map((server) => new Promise((resolve) => server.close(resolve))));
  return free;
}

/** Leads whoever comes to `port` on to the port that `names` has for the name they ask for, and says how many are there for one. */
async function door(names, port) {
  const there = new Map();
  const server = createServer((socket) => {
    let words = Buffer.alloc(0);
    socket.on("error", () => socket.destroy());
    socket.on("data", function reads(piece) {
      words = Buffer.concat([words, piece]);
      const name = asked(words);
      if (name === undefined) return;
      socket.off("data", reads);
      socket.pause();
      const leads = names[name];
      if (leads === undefined) return void socket.destroy();
      const on = connect(leads, "127.0.0.1");
      there.set(socket, name);
      for (const [one, other] of [[socket, on], [on, socket]]) {
        one.on("error", () => other.destroy());
        one.on("close", () => other.destroy());
      }
      socket.on("close", () => there.delete(socket));
      on.write(words);
      socket.pipe(on).pipe(socket);
    });
  });
  return { port: await listens(server, port), count: (name) => [...there.values()].filter((it) => it === name).length, close: () => server.close() };
}

/**
 * Begins the homes `homes`, each a name and an id, in the machine whose kernel
 * and root are in `folder`, and resolves once each says that it is ready. They
 * ask for accounts at the name `directory`. What else there is on this computer,
 * `beside` begins: given the folder of the certificates, it says at which port
 * each other name is answered, `directory` among them.
 */
export async function machine({ folder, homes, directory, beside, keeps }) {
  const scratch = await mkdtemp(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-machine-`));
  const children = [];
  const doors = [];
  const files = {};
  /** Starts a program that goes on until all of this ends, and keeps what it says. */
  async function begins(called, command, ...args) {
    const log = join(scratch, `${called}.log`);
    const out = await open(log, "w");
    const child = spawn(command, args.map(String), { stdio: ["ignore", out.fd, out.fd] });
    await out.close();
    child.once("error", (why) => (child.why = why));
    children.push(child);
    const said = () => readFile(log, "utf8");
    /** Waits until it said something that matches `line`. */
    said.until = async (line, most = 20_000) => {
      const end = performance.now() + most;
      for (;;) {
        const match = line.exec(await said());
        if (match) return match;
        const isOver = child.why !== undefined || child.exitCode !== null;
        if (isOver || performance.now() > end) throw new Error(`${called} ${isOver ? `ended with ${child.exitCode}` : "had not come so far"} before it said ${line}: ${child.why ?? (await said()).slice(-2000)}`);
        await new Promise((resolve) => setTimeout(resolve, 50));
      }
    };
    said.ends = () => new Promise((resolve) => (child.exitCode === null && child.kill() ? child.once("exit", resolve) : resolve()));
    return said;
  }
  async function remove(isFailed) {
    for (const child of children) child.kill();
    for (const { close } of doors) close();
    if (isFailed && keeps) console.error(`kept, with what each part wrote: ${scratch}`);
    else await rm(scratch, { recursive: true, force: true });
  }

  try {
    const tls = join(scratch, "tls");
    const names = homes.map(({ host }) => host);
    const { root } = await certificates(tls, [...names, directory]);
    const others = await beside(tls, begins);
    const inside = {};
    const begun = [];
    // All at once: one that is free again could be given twice.
    const free = await ports(5 * homes.length);
    for (const [nth, { host, id }] of homes.entries()) {
      const [world, steered, home, whole, edge] = free.splice(0, 5);
      const said = await begins(`world-${nth}`, process.execPath, join(ROOT, "tests/slice-proof/world.mjs"), tls, join(ROOT, "contracts/vectors/directory_wire.json"), world, steered);
      const out = await door({ [directory]: others[directory], ...Object.fromEntries(OUTSIDE.map((name) => [name, world])) });
      doors.push(out);
      const { description, known, policy, environment } = told({ id, host, directory, root, port: 4200 + nth });
      const says = { "description.json": JSON.stringify(description), "known.json": JSON.stringify(known), "policy.json": JSON.stringify(policy), id, locus: environment.join("\n"), names: `${[directory, ...OUTSIDE].join("\n")}\n`, outside: String(out.port) };
      for (const [file, holds] of Object.entries(says)) files[`told/${nth}/${file}`] = holds;
      await said.until(/"listening"/);
      await (await begins(`edge-${nth}`, process.execPath, join(ROOT, "tests/slice-proof/edge.mjs"), tls, home, edge)).until(/"listening"/);
      if (nth === 0) for (const name of OUTSIDE) inside[name] = world;
      inside[host] = edge;
      const steer = async (path) => (await fetch(`http://127.0.0.1:${steered}${path}`, { method: "POST", body: "{}" })).json();
      begun.push({ nth, host, ways: [`hostfwd=tcp:127.0.0.1:${home}-:${8000 + nth}`, `hostfwd=tcp:127.0.0.1:${whole}-:${8100 + nth}`], asked: () => steer("/asked"), release: () => steer("/release"),
        /** Every file of the home's folder, one after another. */
        folder: () => new Promise((resolve, reject) => {
          const pieces = [];
          connect(whole, "127.0.0.1").on("data", (piece) => pieces.push(piece)).once("error", reject).once("close", () => resolve(Buffer.concat(pieces)));
        }) });
    }
    files["tls/root.crt"] = root;
    const front = await door({ ...others, ...inside }, 443);
    doors.push(front);

    const start = join(scratch, "root");
    const made = await readFile(join(folder, "root"));
    await writeFile(start, Buffer.concat([made, Buffer.alloc(-made.length & 3), archive(files)]));
    const isArm = process.arch === "arm64";
    const starts = () => begins("machine", isArm ? "qemu-system-aarch64" : "qemu-system-x86_64",
      ...(isArm ? ["-machine", "virt", "-cpu", "cortex-a72"] : ["-machine", "q35", "-cpu", "max"]), "-accel", "kvm", "-accel", "tcg,thread=multi,tb-size=1024", "-smp", 3, "-m", 3072,
      "-display", "none", "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel", join(folder, "kernel"), "-initrd", start,
      "-append", `console=${isArm ? "ttyAMA0" : "ttyS0"} quiet panic=-1`,
      "-netdev", ["user,id=out", ...begun.flatMap(({ ways }) => ways)].join(","), "-device", "virtio-net-pci,netdev=out");
    let says;
    for (let times = 1; ; times++) {
      says = await starts();
      try {
        for (const home of begun) {
          home.setup = (await says.until(new RegExp(`${home.nth} setup: (https://${home.host.replace(".", "\\.")}/setup#[0-9a-f]{64})`), BEGIN_MS))[1];
          await says.until(new RegExp(`${home.nth} cyfrd: .*"t":"ready"`), BEGIN_MS);
        }
        break;
      } catch (why) {
        await says.ends();
        if (times === TIMES) throw why;
        console.error(`begun again: ${why.message}`);
      }
    }
    for (const home of begun) {
      /** What each end of the teller's was with. */
      const ends = async () => [...(await says()).matchAll(new RegExp(`^${home.nth} teller: ended with (\\d+)`, "gm"))].map(([, code]) => Number(code));
      home.rested = async () => {
        if ((await ends()).some((code) => code !== 0)) throw new Error(`the teller ended with ${(await ends()).join(", ")}, and was to end with 0 alone`);
      };
      home.report = async (role) => `${role} of ${home.host}: ended with ${(await ends()).join(", ") || "nothing yet"}`;
    }
    return { homes: begun, tls, names: [...names, ...Object.keys(others), ...OUTSIDE], begins, count: front.count, remove, log: says };
  } catch (why) {
    await remove(true);
    throw why;
  }
}
