// solve.js — fast drop-in for makefun-diff 1.0.0.
//
// Primary path: the WASM engine in solve.wasm works on the raw cases.json bytes
// (no JSON.parse, no JS string splitting, no JS Map interning) and writes
// answers.json bytes straight into its output buffer. runCases(buf) is the
// batch entry main.ts uses.
//
// run(input) honors the documented solve.js contract ({ old, new } strings):
// it re-encodes the input as canonical JSON and runs the same WASM path.
// If WASM is unavailable or reports an error, runCasesFallback answers from
// JSON.parse + a plain-JS exact Myers (same rule, slower).
import { readFileSync } from 'node:fs';

const IN_CAP = 0x2000000; // 32 MiB
const PARAMS = 0x2000000;
const OUT = 0x66f0000;

let wasm = null;
try {
  const bytes = readFileSync(new URL('./solve.wasm', import.meta.url));
  wasm = new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports;
} catch {
  wasm = null;
}

/** Locate every case's old/new byte ranges in canonical cases.json bytes. */
function findRanges(buf) {
  const ranges = [];
  let pos = 0;
  for (;;) {
    const o = buf.indexOf('"old":"', pos);
    if (o < 0) break;
    if (o === 0 || buf[o - 1] !== 0x7b) return null; // key must follow '{'
    const oldStart = o + 7;
    const n = buf.indexOf('","new":"', oldStart);
    if (n < 0) return null;
    const newStart = n + 9;
    const e = buf.indexOf('"}}', newStart);
    if (e < 0) return null;
    ranges.push([oldStart, n, newStart, e]);
    pos = e + 2;
  }
  return ranges.length > 0 ? ranges : null;
}

/**
 * Answer every case in raw cases.json bytes.
 * Returns a Uint8Array view of the answers.json bytes, or null on any failure
 * (caller falls back to runCasesFallback).
 */
export function runCases(buf) {
  if (wasm === null || buf.length > IN_CAP) return null;
  const ranges = findRanges(buf);
  if (ranges === null) return null;
  const mem = wasm.memory;
  new Uint8Array(mem.buffer).set(buf, 0);
  const dv = new DataView(mem.buffer);
  dv.setUint32(PARAMS, ranges.length, true);
  for (let i = 0; i < ranges.length; i++) {
    const r = ranges[i];
    for (let j = 0; j < 4; j++) dv.setUint32(PARAMS + 4 + i * 16 + j * 4, r[j], true);
  }
  let outLen;
  try {
    outLen = wasm.runAll(0, buf.length, PARAMS, ranges.length, OUT);
  } catch {
    return null;
  }
  if (outLen < 0) return null;
  return new Uint8Array(mem.buffer, OUT, outLen);
}

/** The documented run(input) contract: input is { old, new }, two strings. */
export function run(input) {
  const buf = Buffer.from(JSON.stringify([{ id: 'x', input }]), 'utf8');
  const out = runCases(buf);
  if (out !== null) return JSON.parse(Buffer.from(out).toString('utf8'))[0];
  return runCasesFallback(buf)[0];
}

// ---------------------------------------------------------------------------
// Pure-JS fallback: exact makefun-diff rule (greedy Myers, deletion wins ties,
// no edge pruning, 3-line context, hunks merged at <= 6 kept lines apart).
// Used only when the WASM path is unavailable or reports an error.

function tokenize(text) {
  const parts = text.split('\n');
  const lines = new Array(parts.length);
  const last = parts.length - 1;
  for (let i = 0; i < last; i++) lines[i] = parts[i] + '\n';
  if (parts[last] !== '') lines[last] = parts[last];
  else lines.length = last;
  return lines;
}

function intern(la, lb) {
  const map = new Map();
  const ia = new Int32Array(la.length);
  const ib = new Int32Array(lb.length);
  let nextId = 0;
  for (let i = 0; i < la.length; i++) {
    let id = map.get(la[i]);
    if (id === undefined) { id = nextId++; map.set(la[i], id); }
    ia[i] = id;
  }
  for (let i = 0; i < lb.length; i++) {
    let id = map.get(lb[i]);
    if (id === undefined) { id = nextId++; map.set(lb[i], id); }
    ib[i] = id;
  }
  return { ia, ib };
}

function myersRuns(A, B) {
  const N = A.length, M = B.length;
  if (N === 0 && M === 0) return [];
  if (N === 0) return [[2, M]];
  if (M === 0) return [[1, N]];
  const max = N + M;
  const off = max;
  const V = new Int32Array(2 * max + 1).fill(-1);
  const trace = [];
  let D = -1;
  let x = 0;
  while (x < N && x < M && A[x] === B[x]) x++;
  V[off] = x;
  trace.push(new Int32Array([x]));
  if (x >= N && x >= M) D = 0;
  outer:
  for (let d = 1; d <= max && D < 0; d++) {
    const row = new Int32Array(d + 1).fill(-1);
    for (let ki = 0; ki <= d; ki++) {
      const k = -d + 2 * ki;
      const vDel = V[off + k - 1], vIns = V[off + k + 1];
      const canDel = vDel >= 0 && vDel < N;
      const canIns = vIns >= 0 && vIns - k <= M;
      if (!canDel && !canIns) { row[ki] = -1; V[off + k] = -1; continue; }
      const del = canDel ? vDel + 1 : -2;
      const ins = canIns ? vIns : -2;
      let xx = del >= ins ? del : ins;
      let y = xx - k;
      while (xx < N && y < M && A[xx] === B[y]) { xx++; y++; }
      row[ki] = xx;
      V[off + k] = xx;
      if (xx >= N && y >= M) { D = d; trace.push(row); break outer; }
    }
    trace.push(row);
  }
  const runs = [];
  let xx = N, yy = M;
  for (let d = D; d > 0; d--) {
    const k = xx - yy;
    const prev = trace[d - 1];
    const idx = (kk) => (kk + (d - 1)) / 2;
    const vDel = (k - 1 >= -(d - 1) && k - 1 <= d - 1) ? prev[idx(k - 1)] : -1;
    const vIns = (k + 1 >= -(d - 1) && k + 1 <= d - 1) ? prev[idx(k + 1)] : -1;
    const canDel = vDel >= 0 && vDel < N;
    const canIns = vIns >= 0 && vIns - k <= M;
    const del = canDel ? vDel + 1 : -2;
    const ins = canIns ? vIns : -2;
    const isDel = del >= ins;
    const prevX = isDel ? vDel : vIns;
    const stepX = isDel ? prevX + 1 : prevX;
    const keep = xx - stepX;
    if (keep > 0) runs.push([0, keep]);
    runs.push(isDel ? [1, 1] : [2, 1]);
    xx = prevX; yy = prevX - (isDel ? k - 1 : k + 1);
  }
  if (xx > 0) runs.push([0, xx]);
  runs.reverse();
  const merged = [];
  for (const [kind, c] of runs) {
    const l = merged[merged.length - 1];
    if (l && l[0] === kind) l[1] += c; else merged.push([kind, c]);
  }
  return merged;
}

function renderPatch(la, lb, runs) {
  const n = la.length, m = lb.length;
  const changes = [];
  let o = 0, p = 0, deleted = 0, inserted = 0;
  for (const [kind, count] of runs) {
    if (kind === 0) { o += count; p += count; continue; }
    let c = changes[changes.length - 1];
    if (c === undefined || c.o + c.dels !== o || c.p + c.ins !== p) { c = { o, p, dels: 0, ins: 0 }; changes.push(c); }
    if (kind === 1) { c.dels += count; o += count; deleted += count; }
    else { c.ins += count; p += count; inserted += count; }
  }
  const hunks = [];
  for (const c of changes) {
    const h = hunks[hunks.length - 1];
    const prev = h?.[h.length - 1];
    if (prev !== undefined && c.o - (prev.o + prev.dels) <= 6) h.push(c);
    else hunks.push([c]);
  }
  const written = (op, line) => (line.endsWith('\n') ? `${op}${line}` : `${op}${line}\n%\n`);
  const out = [`makefun-diff/1 old=${n} new=${m} hunks=${hunks.length} deleted=${deleted} inserted=${inserted}\n`];
  for (const h of hunks) {
    const first = h[0], last = h[h.length - 1];
    const oldStart = Math.max(0, first.o - 3);
    const newStart = first.p - (first.o - oldStart);
    const after = Math.min(3, n - (last.o + last.dels));
    const oldEnd = last.o + last.dels + after;
    const newEnd = last.p + last.ins + after;
    out.push(`@ ${oldStart + 1} ${oldEnd - oldStart} ${newStart + 1} ${newEnd - newStart}\n`);
    let at = oldStart;
    for (const c of h) {
      for (; at < c.o; at++) out.push(written('=', la[at]));
      for (let i = 0; i < c.dels; i++) out.push(written('-', la[c.o + i]));
      for (let i = 0; i < c.ins; i++) out.push(written('+', lb[c.p + i]));
      at = c.o + c.dels;
    }
    for (; at < oldEnd; at++) out.push(written('=', la[at]));
  }
  return out.join('');
}

function diffPatchJS(input) {
  const la = tokenize(input.old), lb = tokenize(input.new);
  const { ia, ib } = intern(la, lb);
  const n = ia.length, m = ib.length;
  let prefix = 0;
  while (prefix < n && prefix < m && ia[prefix] === ib[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && ia[n - 1 - suffix] === ib[m - 1 - suffix]) suffix++;
  const mid = myersRuns(ia.subarray(prefix, n - suffix), ib.subarray(prefix, m - suffix));
  const runs = [];
  if (prefix > 0) runs.push([0, prefix]);
  runs.push(...mid);
  if (suffix > 0) runs.push([0, suffix]);
  return renderPatch(la, lb, runs);
}

/** Fallback entry: raw cases.json bytes -> answers array (parsed JSON values). */
export function runCasesFallback(buf) {
  const cases = JSON.parse(buf.toString('utf8'));
  return cases.map((c) => diffPatchJS(c.input));
}
