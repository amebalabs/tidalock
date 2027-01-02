'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {analyze} = require('./trace.cjs');
const header = 'uptime_s,stage,bytes,elapsed_s,sequence\n';

test('pairs only complete Linux frame timings even if the writer interleaves stages', () => {
  const result = analyze(header + [
    '1.005,Encode,1024,0.005,0', '1.020,Encode,200,0.002,1',
    '1.009,Decode ACK,0,,0', '1.025,Decode ACK,0,,2',
  ].join('\n'));
  assert.deepEqual(result.encodeStartToDecodeAckMs, {samples: 1, p50: 9, p95: 9, p99: 9, max: 9});
  assert.equal(result.stages.Encode.intervalMs.p50, 15);
  assert.equal(result.stages.Encode.workMs.p95, 5);
  assert.equal(result.stages['Decode ACK'].workMs, null);
});

test('Mac stages need no sequence; idle intervals remain visible', () => {
  const result = analyze(header + '9,Capture,0,0.002,\n10,Capture,0,0,\n');
  assert.equal(result.stages.Capture.intervalMs.max, 1000);
  assert.equal(result.encodeStartToDecodeAckMs, null);
  assert.throws(() => analyze(header));
  assert.throws(() => analyze(header + 'bad,Decode,0,0,1'));
  assert.throws(() => analyze(header + '1,Encode,0,0,'));
});
