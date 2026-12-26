// Builds dist/chrome (Chrome and Edge) and dist/firefox from src/ and static/.
// Usage: node scripts/build.mjs   (requires `tsc` on PATH or node_modules/.bin)
import { execFileSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, readdirSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const local = join(root, 'node_modules', '.bin', 'tsc');
const tsc = existsSync(local) ? local : 'tsc';

rmSync(join(root, 'dist'), { recursive: true, force: true });
execFileSync(tsc, ['-p', 'tsconfig.json'], { cwd: root, stdio: 'inherit' });

const compiled = readdirSync(join(root, 'dist')).filter((f) => f.endsWith('.js'));
const shared = readdirSync(join(root, 'static')).filter((f) => !f.startsWith('manifest.'));

for (const [target, manifest] of [['chrome', 'manifest.chrome.json'], ['firefox', 'manifest.firefox.json']]) {
  const out = join(root, 'dist', target);
  mkdirSync(out, { recursive: true });
  for (const file of compiled) cpSync(join(root, 'dist', file), join(out, file));
  for (const file of shared) cpSync(join(root, 'static', file), join(out, file));
  cpSync(join(root, 'static', manifest), join(out, 'manifest.json'));
}
for (const file of compiled) rmSync(join(root, 'dist', file));
for (const file of readdirSync(join(root, 'dist')).filter((f) => f.endsWith('.d.ts'))) {
  rmSync(join(root, 'dist', file));
}
console.log('Built dist/chrome and dist/firefox');
