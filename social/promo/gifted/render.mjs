// Renders the Christmas Eve GIFTED post into out/:
//   post.png (1080x1350) and story.png (1080x1920), Instagram's exact sizes,
//   post@3x.png and story@3x.png, the same drawn three times as fine,
//   post-square-crop.png, the profile grid's 1080x1080 crop of the post, to check nothing is cut.
//
//   node social/promo/founding-full/render.mjs
import { execSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import path from 'node:path';
import fs from 'node:fs';

let chromium;
try { ({ chromium } = await import('playwright')); } catch {
  const globalRoot = execSync('npm root -g').toString().trim();
  ({ chromium } = createRequire(path.join(globalRoot, 'noop.js'))('playwright'));
}
const here = path.dirname(fileURLToPath(import.meta.url));
const out = path.join(here, 'out');
fs.mkdirSync(out, { recursive: true });
const SIZES = { post: [1080, 1350], story: [1080, 1920] };

const browser = await chromium.launch({ args: ['--font-render-hinting=none', '--disable-lcd-text', '--force-color-profile=srgb'] });
for (const [frame, [w, h]] of Object.entries(SIZES)) {
  for (const scale of [1, 3]) {
    const page = await browser.newPage({ viewport: { width: w, height: h }, deviceScaleFactor: scale });
    await page.goto(pathToFileURL(path.join(here, 'gifted.html')).href + '?frame=' + frame);
    await page.waitForFunction(() => window.ready === true, null, { timeout: 60000 });
    await page.screenshot({ path: path.join(out, `${frame}${scale === 3 ? '@3x' : ''}.png`), clip: { x: 0, y: 0, width: w, height: h } });
    if (frame === 'post' && scale === 1) {
      await page.screenshot({ path: path.join(out, 'post-square-crop.png'), clip: { x: 0, y: 135, width: 1080, height: 1080 } });
    }
    await page.close();
  }
}
await browser.close();
console.log('wrote', fs.readdirSync(out).join(', '));
