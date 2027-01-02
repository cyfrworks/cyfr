// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const bridge = fileURLToPath(new URL('./sdk/bridge.mjs', import.meta.url));

function modelListing(t, sdkWait) {
  const dir = mkdtempSync(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ''}cyfr-bridge-close-`));
  const sdk = join(dir, 'standin.mjs');
  writeFileSync(sdk, `
    export function query({ prompt }) {
      let finished = false;
      return {
        supportedModels: async () => [],
        async *[Symbol.asyncIterator]() {
          for await (const post of prompt) {}
          process.stderr.write('waiting for the query\\n');
          await new Promise((resolve) => setTimeout(resolve, ${sdkWait}));
          finished = true;
        },
        close() { process.stderr.write(finished ? 'closed after query\\n' : 'closed early\\n'); }
      };
    }
  `);
  const child = spawn(process.execPath, [bridge, sdk, dir], { stdio: ['pipe', 'pipe', 'pipe', 'pipe'] });
  let out = '';
  let log = '';
  child.stdout.on('data', (data) => { out += data; });
  child.stderr.on('data', (data) => { log += data; });
  const waiting = new Promise((resolve) => {
    child.stderr.on('data', () => {
      if (log.includes('waiting for the query\n')) resolve();
    });
  });
  const exited = once(child, 'close').then(([code, signal]) => {
    assert.equal(signal, null, log);
    assert.equal(code, 0, log);
    assert.deepEqual(JSON.parse(out), { t: 'models', models: [] });
    return log;
  });
  child.stdin.end(JSON.stringify({ op: 'models', claude: '/unused' }) + '\n');
  t.after(() => {
    child.kill();
    rmSync(dir, { recursive: true, force: true });
  });
  return { child, waiting, exited };
}

test('a model listing keeps its ordinary time to end the query', { timeout: 5000 }, async (t) => {
  const { exited } = modelListing(t, 1400);
  assert.match(await exited, /closed after query/);
});

test('a driver close shortens a bridge stop already under way', { timeout: 5000 }, async (t) => {
  const { child, waiting, exited } = modelListing(t, 2400);
  await waiting;
  const began = performance.now();
  child.stdio[3].end(String(Date.now() + 350) + '\n');
  assert.match(await exited, /closed early/);
  const elapsed = performance.now() - began;
  assert.ok(elapsed >= 200 && elapsed < 800, `the bridge spent ${elapsed} ms after the deadline arrived`);
});

test('a message to the session is said with where it came from and none of its words', { timeout: 5000 }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ''}cyfr-bridge-replay-`));
  const sdk = join(dir, 'standin.mjs');
  const origin = { kind: 'peer', from: 'uds:/tmp/7.sock', name: 'Docs', body: 'WORDS' };
  const replay = { type: 'user', isReplay: true, uuid: 'u', message: { role: 'user', content: 'WORDS' }, origin };
  const own = { type: 'user', message: { role: 'user', content: 'a result' } };
  writeFileSync(sdk, `
    export function query({ prompt, options }) {
      const asks = 'replay-user-messages' in (options.extraArgs ?? {});
      return {
        supportedModels: async () => [],
        mcpServerStatus: async () => [],
        interrupt: async () => {},
        async *[Symbol.asyncIterator]() {
          for await (const post of prompt) if (asks) yield* ${JSON.stringify([replay, own])};
        },
        close() {}
      };
    }
  `);
  const child = spawn(process.execPath, [bridge, sdk, dir], { stdio: ['pipe', 'pipe', 'inherit', 'pipe'] });
  t.after(() => {
    child.kill();
    rmSync(dir, { recursive: true, force: true });
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  child.stdin.write(JSON.stringify({ op: 'start', claude: '/unused', session: 's', resume: false, mode: 'default', packs: [], pending: [] }) + '\n');
  assert.equal((await next()).t, 'opened');
  child.stdin.write(JSON.stringify({ op: 'post', uuid: 'u', content: [] }) + '\n');
  assert.deepEqual(await next(), { t: 'message', message: { type: 'user', isReplay: true, origin: { kind: 'peer' } } });
  assert.deepEqual(await next(), { t: 'message', message: own });
  child.stdin.end();
  await once(child, 'close');
});
