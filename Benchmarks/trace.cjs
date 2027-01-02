'use strict';
const fs = require('node:fs');

function distribution(values) {
  if (!values.length) return null;
  values.sort((a, b) => a - b);
  const ms = q => +(values[Math.ceil(q * values.length) - 1] * 1000).toFixed(2);
  return { samples: values.length, p50: ms(.5), p95: ms(.95), p99: ms(.99), max: ms(1) };
}

// No clock synchronization is required. Inspect exactly one local CSV at a time.
function analyze(csv) {
  const lines = csv.trimEnd().split(/\r?\n/);
  if (lines.shift() !== 'uptime_s,stage,bytes,elapsed_s,sequence' || !lines.length) {
    throw new Error('Expected a nonempty Tidalock frame trace');
  }
  const stages = new Map(), frames = new Map();
  for (const line of lines) {
    const fields = line.split(',');
    const [time, name, bytes, elapsed, seq] = fields;
    const number = x => x !== '' && Number.isFinite(+x) && +x >= 0;
    if (fields.length !== 5 || !number(time) || !name || !/^\d+$/.test(bytes) ||
        (elapsed && !number(elapsed)) || (seq && !/^\d+$/.test(seq))) {
      throw new Error('Invalid frame trace row');
    }
    if (!stages.has(name)) stages.set(name, { work: [], gaps: [], last: null, samples: 0 });
    const stage = stages.get(name);
    if (stage.last !== null) {
      if (+time < stage.last) throw new Error(`Out of order ${name} samples`);
      stage.gaps.push(+time - stage.last);
    }
    stage.last = +time;
    stage.samples++;
    if (elapsed) stage.work.push(+elapsed);
    if (name === 'Encode' || name === 'Decode ACK') {
      if (!seq) throw new Error('Missing sequence');
      if (!frames.has(seq)) frames.set(seq, {});
      const frame = frames.get(seq);
      if (name === 'Encode' && elapsed) frame.start = +time - +elapsed;
      if (name === 'Decode ACK') frame.end = +time;
    }
  }
  const ack = [];
  for (const {start, end} of frames.values()) {
    if (start !== undefined && end !== undefined && end >= start) ack.push(end - start);
  }
  return {
    stages: Object.fromEntries([...stages].map(([name, {samples, work, gaps}]) =>
      [name, {samples, workMs: distribution(work), intervalMs: distribution(gaps)}])),
    encodeStartToDecodeAckMs: distribution(ack),
  };
}

if (require.main === module) {
  if (process.argv.length !== 3) throw new Error('Usage: node Benchmarks/trace.cjs frames.csv');
  console.log(JSON.stringify(analyze(fs.readFileSync(process.argv[2], 'utf8')), null, 2));
}
module.exports = {analyze};
