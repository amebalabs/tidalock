'use strict';
const {spawnSync} = require('node:child_process');
const {resolve} = require('node:path');

const width = 480;
function decode(row) {
  let bits = '';
  for (let x = 0; x < width; x += 10) {
    const center = row.subarray(x+3, x+7);
    if (center.every(v => v < 80)) bits += '0';
    else if (center.every(v => v > 175)) bits += '1';
    else throw Error('ambiguous marker cell');
  }
  const id = parseInt(bits.slice(8, 28), 2);
  if (!bits.startsWith('10110010') || (id ^ parseInt(bits.slice(28), 2)) !== 0xfffff)
    throw Error('bad marker sync or complement');
  return id;
}

function summarize(rows, times) {
  if (!times.length || rows.length !== times.length * width) throw Error('missing frames or timestamps');
  const intervals = [];
  let previous, changed = times[0], skipped = 0;
  for (let i = 0; i < times.length; i++) {
    const gap = times[i] - times[i-1];
    if (!Number.isFinite(times[i]) || (i && !(gap > 0 && gap <= 100)))
      throw Error(`sample ${i}: invalid timestamp or recording gap >100 ms`);
    let id;
    try { id = decode(rows.subarray(i*width, (i+1)*width)); }
    catch (error) { throw Error(`sample ${i}: ${error.message}`); }
    if (i && id < previous) throw Error(`sample ${i}: reversed ID or counter reset`);
    if (i && id !== previous) {
      intervals.push(times[i] - changed);
      skipped += id - previous - 1;
      changed = times[i];
    }
    previous = id;
  }
  const duration = times.at(-1) - times[0];
  if (duration < 1000 || !intervals.length) throw Error('need >=1 second and at least one ID change');
  const tail = times.at(-1) - changed;
  intervals.sort((a,b) => a-b);
  const percentile = p => intervals[Math.ceil(p * intervals.length) - 1];
  const freezes = [...intervals, tail].filter(ms => ms >= 250);
  return {
    samples: times.length, durationMs: duration, changes: intervals.length,
    changesPerSecond: intervals.length * 1000 / duration, skippedTicks: skipped,
    intervalMs: {p50: percentile(.5), p95: percentile(.95), p99: percentile(.99)},
    trailingHoldMs: tail, longestHoldMs: Math.max(intervals.at(-1), tail),
    freezes: freezes.length, frozenMs: freezes.reduce((sum, ms) => sum+ms, 0),
  };
}

function analyze(file, input) {
  // Preserve sample PTS, including duplicates of the same image. Shrink only the marker.
  const filter = 'crop=iw:ih/20:0:ih/40,scale=480:1:flags=area,format=gray,setpts=PTS-STARTPTS,showinfo';
  const result = spawnSync('ffmpeg', ['-hide_banner', '-nostats', '-xerror', '-i', file,
    '-map', '0:v:0', '-vf', filter, '-fps_mode', 'passthrough', '-f', 'rawvideo', 'pipe:1'],
    {input, maxBuffer: 64*1024*1024});
  if (result.error) throw result.error;
  const log = result.stderr.toString();
  if (result.status !== 0) throw Error(log.slice(-800));
  const times = Array.from(log.matchAll(/Parsed_showinfo_\d+[^\n]*?\bpts_time:\s*(\S+)/g),
    match => Math.round(Number(match[1])*1e6)/1000);
  return summarize(result.stdout, times);
}

if (require.main === module) {
  try {
    if (process.argv.length !== 3) throw Error('usage: node analyze.cjs recording.mov');
    console.log(JSON.stringify(analyze(resolve(process.argv[2])), null, 2));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
module.exports = {summarize, analyze};
