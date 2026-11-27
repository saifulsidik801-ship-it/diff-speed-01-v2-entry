// Rebuilds solve.wasm from solve.wat using the wabt npm package.
// Usage: npm install (once) then node build.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import wabt from 'wabt';

const wat = readFileSync(new URL('./solve.wat', import.meta.url), 'utf8');
const wabtApi = await wabt();
const mod = wabtApi.parseWat('solve.wat', wat);
mod.resolveNames();
mod.validate();
const { buffer } = mod.toBinary({ write_debug_names: false });
writeFileSync(new URL('./solve.wasm', import.meta.url), Buffer.from(buffer));
console.log(`solve.wasm rebuilt: ${buffer.length} bytes`);
