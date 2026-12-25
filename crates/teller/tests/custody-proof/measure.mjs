// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Starts a teller again and again as its own user, asks it for jobs as the
// home's, and writes the medians of how long each step took and how much
// memory the teller held after it. It runs as root, which alone can start
// both.
//
//   node measure.mjs <teller's uid> <home's uid> <runs> < {"hello", "send"}

import { spawn } from "node:child_process";
import { readFileSync, rmSync } from "node:fs";
import { connect } from "node:net";
import { createInterface } from "node:readline";

const [teller, home, runs] = process.argv.slice(2).map(Number);
const jobs = JSON.parse(readFileSync(0, "utf8"));
const socket = "/run/cyfr/teller.sock";
const steps = {};
const note = (name, value) => (steps[name] ??= []).push(value);
const median = (values) => {
  const sorted = values.toSorted((a, b) => a - b);
  const [low, high] = [sorted[Math.ceil(sorted.length / 2) - 1], sorted[Math.floor(sorted.length / 2)]];
  return (low + high) / 2;
};
const ms = (since) => Number(process.hrtime.bigint() - since) / 1e6;
const listens = () =>
  new Promise((done) => {
    const stream = connect(socket);
    stream.on("connect", () => (stream.destroy(), done(true)));
    stream.on("error", () => done(false));
  });
const LISTENS_WITHIN_MS = 10_000;
/** Waits for `served` to listen. One that ends first, or never does, is an error. */
const listening = async (served, began) => {
  while (!(await listens())) {
    if (served.exitCode !== null || served.signalCode !== null)
      throw new Error(`the teller ended before it listened: ${served.exitCode ?? served.signalCode}`);
    if (ms(began) > LISTENS_WITHIN_MS) {
      served.kill("SIGKILL");
      throw new Error(`the teller did not listen within ${LISTENS_WITHIN_MS} ms`);
    }
    await new Promise(setImmediate);
  }
};
const memory = (pid, step) => {
  const status = readFileSync(`/proc/${pid}/status`, "utf8");
  for (const field of ["VmRSS", "RssAnon"]) note(`${step} ${field} kB`, Number(status.match(`${field}:\\s+(\\d+)`)[1]));
};

for (let run = 0; run < runs; run++) {
  rmSync(socket, { force: true });
  const args = ["--dir", "/teller", "--socket", socket, "--home-uid", `${home}`];
  const began = process.hrtime.bigint();
  const served = spawn("/bin/cyfr/cyfr-teller", args, { uid: teller, gid: home, stdio: ["ignore", "ignore", "inherit"] });
  await listening(served, began);
  note("start to listening ms", ms(began));
  memory(served.pid, "cold");
  const asking = spawn("/bin/cyfr/home", [socket], { uid: home, gid: home, stdio: ["pipe", "pipe", "inherit"] });
  const answers = createInterface({ input: asking.stdout })[Symbol.asyncIterator]();
  const ask = async (step, job) => {
    asking.stdin.write(`${JSON.stringify(job)}\n`);
    const answer = JSON.parse((await answers.next()).value);
    if (answer.ended !== "whole" || answer.answer.answer === "refused") throw new Error(JSON.stringify(answer));
    note(`${step} ms`, answer.us / 1000);
    memory(served.pid, step);
  };
  await ask("first hello (reads the keys)", jobs.hello);
  await ask("warm hello", jobs.hello);
  await ask("first send, 20 of it the upstream's,", jobs.send);
  for (let again = 0; again < 5; again++) await ask("warm send, 20 of it the upstream's,", jobs.send);
  asking.stdin.end();
  served.kill("SIGTERM");
  const code = await new Promise((done) => served.on("exit", done));
  if (code !== 0) throw new Error(`the teller ended with ${code}`);
}
process.stdout.write(`${JSON.stringify(Object.fromEntries(Object.entries(steps).map(([name, values]) => [name, median(values)])))}\n`);
