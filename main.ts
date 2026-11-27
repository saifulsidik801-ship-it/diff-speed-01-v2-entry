// main.ts — the program the harness runs: node /bot/main.ts (node22).
// Reads every case from /input/cases.json, answers each with the WASM engine
// in solve.js (raw bytes, zero-copy), and writes /output/answers.json.
// Outside a container MAKEFUN_INPUT_DIR and MAKEFUN_OUTPUT_DIR stand in for
// /input and /output. Only answers.json is written, never the whole /output dir.
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { setFlagsFromString } from 'node:v8';

// V8's incremental marking off, set before solve.js is imported so all of its
// work runs under it (the house baseline runs with the same flag).
setFlagsFromString('--no-incremental-marking');

const { runCases, runCasesFallback } = (await import(new URL('./solve.js', import.meta.url).href)) as {
  runCases: (buf: Buffer) => Uint8Array | null;
  runCasesFallback: (buf: Buffer) => unknown[];
};

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';

const buf = readFileSync(join(INPUT_DIR, 'cases.json'));
let out: Uint8Array | null = null;
try {
  out = runCases(buf);
} catch {
  out = null;
}
if (out === null) {
  const answers = runCasesFallback(buf);
  out = Buffer.from(JSON.stringify(answers), 'utf8');
}
try {
  mkdirSync(OUTPUT_DIR, { recursive: true });
} catch {
  // the output directory already exists in the harness; nothing to do
}
writeFileSync(join(OUTPUT_DIR, 'answers.json'), out);
