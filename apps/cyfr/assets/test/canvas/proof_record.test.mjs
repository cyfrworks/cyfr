// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const proof = fileURLToPath(new URL("../../../../../tests/canvas-proof/proof.mjs", import.meta.url));
const steps = [
  "two_canvases", "attention_moves", "finished_fold", "kanban_layout", "kanban_move", "overview_layout", "overview_answer", "village_layout", "village_act", "switch", "written_canvas", "feed_chart", "app_over_canvas",
  "dock", "window_drag", "tile_narrows", "covered_windows", "frame_kept", "hidden_canvas", "aqua_afloat", "aqua_docked", "controls", "thread_menu",
  "kanban_members", "state_board", "card_link",
  "validation_failures", "crash_fallback", "activation", "request",
  "connection_allowlist", "policy", "playground", "card_double_click", "question_double_click",
  "disconnect", "failed_fire", "page_reload", "walkthrough",
];

function record(hostClass) {
  const host = { name: "record-test", cpu: "test CPU", cores: 4, class: hostClass };
  return {
    date: "2026-11-12T00:00:00Z", host, adapter: "sqlite", viewport: "desktop",
    executed_runs: 0, feed_results: "fixed",
    browsers: { chromium: "test", firefox: "test", webkit: "test" },
    steps: Object.fromEntries(steps.map((step) => [step, {
      browsers: Object.fromEntries(["chromium", "firefox", "webkit"].map((browser) => [browser, {
        result: "held", observation: { executed: false },
      }])),
    }])),
    measurement: {
      date: "2026-11-12T00:00:00Z", host, viewport: "desktop", clock: "performance.now()",
      counts: { open: 20, validation: 20 },
      samples_ms: { open: Array(20).fill(50), validation: Array(20).fill(50) },
      frame_open_ms: { p50: 50, p95: 50 }, validation_ms: { p50: 50, p95: 50 },
    },
  };
}

function check(t, value) {
  const dir = mkdtempSync(join(tmpdir(), "canvas-record-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "canvas-proof.json");
  writeFileSync(path, JSON.stringify(value));
  const result = spawnSync(process.execPath, [proof, "--check-record", path], { encoding: "utf8" });
  assert.ifError(result.error);
  return result;
}

// The reference host holds each number's p95 to 100 ms; GitHub's runners,
// whose CPUs and neighbours vary, hold its median to 160 ms.
for (const [hostClass, stat, budget] of [["reference", "p95", 100], ["github-hosted", "p50", 160]]) {
  for (const [key, label] of [["frame_open_ms", "frame open"], ["validation_ms", "validation"]]) {
    test(`${hostClass} ${label} ${stat} holds at ${budget} ms and fails above it`, (t) => {
      const value = record(hostClass);
      Object.assign(value.measurement[key], { p50: budget, p95: budget });
      assert.equal(check(t, value).status, 0);
      value.measurement[key][stat] = budget + 0.1;
      value.measurement.budget_ms = { frame_open_ms: 1000, validation_ms: 1000 };
      const failed = check(t, value);
      assert.equal(failed.status, 1);
      assert.ok(failed.stderr.includes(`${label} ${stat} is ${budget + 0.1} ms`), failed.stderr);
      assert.ok(failed.stderr.includes(`over its budget of ${budget} ms`), failed.stderr);
    });
  }
}

// A slow tail on GitHub's runners passes while the median holds; the
// reference host's p95 still fails it.
for (const [key, label] of [["frame_open_ms", "frame open"], ["validation_ms", "validation"]]) {
  test(`github-hosted ${label} passes a p95 of 300 ms under a median within budget, and reference fails it`, (t) => {
    const github = record("github-hosted");
    Object.assign(github.measurement[key], { p50: 120, p95: 300 });
    assert.equal(check(t, github).status, 0);
    const reference = record("reference");
    Object.assign(reference.measurement[key], { p50: 50, p95: 100.1 });
    assert.equal(check(t, reference).status, 1);
  });
}

for (const hostClass of [undefined, "other-host"]) {
  test(`a record with host class ${hostClass} has no budget to pass`, (t) => {
    const result = check(t, record(hostClass));
    assert.equal(result.status, 1);
    assert.match(result.stderr, /no host class|has no budget/);
  });
}

// A measurement is complete only with its twenty samples of each number and
// both statistics of each; the saved record is held to that as the live
// proof is, and one short of it fails by name.
for (const hostClass of ["reference", "github-hosted"]) {
  for (const [key, count, label] of [["frame_open_ms", "open", "frame open"], ["validation_ms", "validation", "validation"]]) {
    test(`${hostClass} ${label}: a measurement of one sample, or none, or a bare number fails as incomplete`, (t) => {
      const one = record(hostClass);
      one.measurement.counts[count] = 1;
      one.measurement.samples_ms[count] = [50];
      const short = check(t, one);
      assert.equal(short.status, 1);
      assert.ok(short.stderr.includes(`the measurement has 1 ${label} samples of 20`), short.stderr);

      const none = record(hostClass);
      delete none.measurement.samples_ms;
      const bare = check(t, none);
      assert.equal(bare.status, 1);
      assert.ok(bare.stderr.includes(`the measurement has 0 ${label} samples of 20`), bare.stderr);

      const scalar = record(hostClass);
      scalar.measurement[key] = 0;
      const zero = check(t, scalar);
      assert.equal(zero.status, 1);
      assert.ok(zero.stderr.includes(`the measurement has no ${label} p50 and p95`), zero.stderr);
    });
  }
}
