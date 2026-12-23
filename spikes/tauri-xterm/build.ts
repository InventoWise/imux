import { cp, mkdir } from 'node:fs/promises';

await mkdir('dist', { recursive: true });
const result = await Bun.build({ entrypoints: ['src/main.ts'], outdir: 'dist', target: 'browser', minify: true });
if (!result.success) {
  console.error(result.logs);
  process.exit(1);
}
await cp('index.html', 'dist/index.html');
await cp('src/style.css', 'dist/style.css');
await cp('node_modules/@xterm/xterm/css/xterm.css', 'dist/xterm.css');
