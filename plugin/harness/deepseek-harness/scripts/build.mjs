import { execFileSync } from 'node:child_process';
import { rmSync } from 'node:fs';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const tsc = require.resolve('typescript/bin/tsc');

rmSync(new URL('../dist', import.meta.url), { recursive: true, force: true });

for (const project of ['tsconfig.json', 'tsconfig.client.json']) {
  execFileSync(process.execPath, [tsc, '-p', project], {
    stdio: 'inherit',
    cwd: new URL('..', import.meta.url),
  });
}
