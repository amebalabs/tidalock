'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {runInNewContext} = require('node:vm');
const {summarize, analyze} = require('./analyze.cjs');

// Rasterize the workload's marker rectangles at quarter width, without a GUI.
const script = readFileSync(`${__dirname}/workload.html`, 'utf8').split('<script>')[1].split('</script>')[0];
let row, offsetY = 0;
const ctx = {
  save() {}, restore() { offsetY = 0; }, beginPath() {}, rect() {}, clip() {},
  translate(x, y) { offsetY += y; }, fillText() {},
  fillRect(x, y, w, h) {
    y += offsetY;
    if (y <= 54 && y+h > 54) row.fill(this.fillStyle === '#fff' ? 235 : 16, x/4, (x+w)/4);
  },
};
const draw = runInNewContext(`${script}\ndraw`, {
  location: {hash: ''}, document: {querySelector: () => ({getContext: () => ctx})}, requestAnimationFrame() {},
});
function marker(id) {
  row = Buffer.alloc(480);
  draw(id);
  return row;
}

test('120 Hz clock, click patch and fixed reference chart', () => {
  const labels = [];
  const patches = [];
  const canvas = {getContext: () => ({
    ...ctx, fillText: text => labels.push(text),
    fillRect(x, y, w, h) {
      if (x === 1450 && y === 120) patches.push(this.fillStyle);
      ctx.fillRect.call(this, x, y, w, h);
    },
  })};
  const run = hash => {
    let next;
    runInNewContext(script, {
      location: {hash}, document: {querySelector: () => canvas}, requestAnimationFrame(fn) { next = fn; },
    });
    return next;
  };
  const tick = run('#120');
  row = Buffer.alloc(480);
  tick(0);
  canvas.onpointerdown();
  tick(1000);
  assert.deepEqual(row, marker(120));
  assert.deepEqual(patches, ['#000', '#fff']);
  patches.length = 0;
  assert.equal(run('#click'), undefined);
  canvas.onpointerdown();
  canvas.onpointerdown();
  assert.deepEqual(patches, ['#000', '#fff', '#000']);
  labels.length = 0;
  assert.equal(run('#text'), undefined);
  assert.equal(labels.length, 20);
  assert.match(labels[0], /^10px/);
  assert.match(labels.at(-1), /^29px/);
});

const ids = [0, 0, 3, 3, 3, 3, 3, 3, 3, 3, 9, 10, 11, 12, 12, 12, 12, 12, 12, 12, 12];
const rows = Buffer.concat(ids.map(marker));
const times = ids.map((_, i) => i*50);
const expected = {
  samples: 21, durationMs: 1000, changes: 5, changesPerSecond: 5, skippedTicks: 7,
  intervalMs: {p50: 50, p95: 400, p99: 400}, trailingHoldMs: 350, longestHoldMs: 400,
  freezes: 2, frozenMs: 750,
};

test('completed intervals, skipped ticks and final freeze', () => {
  assert.deepEqual(summarize(rows, times), expected);
});

test('nearest-rank percentiles use recording timestamps', () => {
  const ticks = Array.from({length: 101}, (_, i) => i);
  assert.deepEqual(summarize(Buffer.concat(ticks.map(marker)), ticks.map(i => i*(i+1)/2)).intervalMs,
    {p50: 50, p95: 95, p99: 99});
});

test('reject invalid recordings rather than bridge them', () => {
  assert.throws(() => summarize(rows.subarray(1), times), /missing/);
  for (const t of [NaN, 0, 101]) assert.throws(() => summarize(rows, [0, t, ...times.slice(2)]), /timestamp/);
  assert.throws(() => summarize(Buffer.from(rows).fill(128, 0, 10), times), /ambiguous/);
  assert.throws(() => summarize(Buffer.from(rows).fill(235, 80, 90), times), /complement/);
  assert.throws(() => summarize(Buffer.concat(ids.map(() => marker(0))), times), /change/);
  assert.throws(() => summarize(Buffer.concat(ids.toReversed().map(marker)), times), /reversed/);
});

test('FFmpeg decodes a synthetic YUV4MPEG recording', () => {
  const chunks = [Buffer.from('YUV4MPEG2 W480 H120 F20:1 Ip A1:1 Cmono\n')];
  for (const id of ids) {
    const stripe = marker(id);
    chunks.push(Buffer.from('FRAME\n'), Buffer.alloc(480*12, stripe), Buffer.alloc(480*108, 16));
  }
  assert.deepEqual(analyze('pipe:0', Buffer.concat(chunks)), expected);
});
