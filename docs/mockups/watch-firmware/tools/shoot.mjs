// One sheet per direction beside index.html (PNG), and a check of every screen in both widths and
// appearances: console errors, text wider than its box, anything past the screen, small targets.
//   PLAYWRIGHT=/path/to/node_modules/playwright/index.mjs node tools/shoot.mjs
import { fileURLToPath } from 'node:url';
import path from 'node:path';
const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright');
const root = path.dirname(path.dirname(fileURLToPath(import.meta.url))), out = process.env.OUT || root;
const browser = await chromium.launch();
let bad = 0;
await Promise.all(['now', 'A', 'B', 'C'].flatMap((f) => [['light', 375], ['dark', 375], ['light', 430]].map(async ([t, w]) => {
  const page = await browser.newPage({ viewport: { width: 2600, height: 1200 }, deviceScaleFactor: 2 });
  page.on('console', (m) => { if (m.type() === 'error') { bad++; console.log(f, t, w, m.text()); } });
  page.on('pageerror', (e) => { bad++; console.log(f, t, w, e.message); });
  await page.goto(`file://${root}/sheet.html?f=${f}&t=${t}&w=${w}`);
  const issues = await page.evaluate(() => [...document.querySelectorAll('.phone')].flatMap((p) => {
    const z = .8, b = p.getBoundingClientRect(), at = p.dataset.screen, r = [];
    for (const e of p.querySelectorAll('.t')) { const c = e.getBoundingClientRect(); if (c.right > b.right || c.left < b.left || c.bottom > b.bottom || e.scrollWidth > e.clientWidth + 1) r.push(`${at} overflow: ${e.textContent}`); }
    for (const e of p.querySelectorAll('button')) { const h = e.getBoundingClientRect().height / z; if (h < 43.5 && p.dataset.flow !== 'now') r.push(`${at} target ${h.toFixed(0)}: ${e.textContent.trim().slice(0, 40)}`); }
    const mid = p.querySelector('.mid, .body'), end = p.querySelector('.end');
    if (mid && end && mid.scrollHeight > mid.clientHeight + 1) r.push(`${at} runs under the buttons by ${mid.scrollHeight - mid.clientHeight}`);
    return r;
  }));
  if (issues.length) { bad += issues.length; console.log(f, t, w, issues.join(' | ')); }
  if (w === 375) await page.locator('#sheet').screenshot({ path: path.join(out, `${f}-${t}.png`) });
  await page.close();
})));
await browser.close();
console.log(bad ? `${bad} problems` : 'no problems');
process.exit(bad ? 1 : 0);
