// Renders every screen to screens/ (lossless WebP), one contact sheet per direction, and the three
// directions on one sheet (compare.png), beside index.html (PNG). Needs cwebp and Playwright's Chromium:
//   PLAYWRIGHT=/path/to/node_modules/playwright/index.mjs node tools/shoot.mjs [filter]
// Reports console errors, text wider than its box, and touch targets under 44 pt.
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';
const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright');
const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const out = process.env.OUT || path.join(root, 'screens');
fs.mkdirSync(out, { recursive: true });
const filter = process.argv[2] ? new RegExp(process.argv[2]) : /./;
const browser = await chromium.launch();
const jobs = [];
const screens = ['settings-one', 'settings-two', 'settings-away', 'page-ready', 'page-recording', 'add-choose', 'add-allow', 'add-done', 'today', 'today-swap', 'glyphs'];
for (const d of ['A', 'B', 'C']) {
  for (const s of screens) for (const w of [375, 430]) for (const t of ['light', 'dark']) jobs.push({ name: `${d}-${s}-${w}-${t}`, d, s, w, t });
  if (d === 'C') for (const s of ['add-none', 'add-declined', 'add-lost', 'add-two']) for (const w of [375, 430]) for (const t of ['light', 'dark']) jobs.push({ name: `C-${s}-${w}-${t}`, d, s, w, t });
  for (const t of ['light', 'dark']) jobs.push({ name: `${d}-settings-two-375-${t}-largest-text`, d, s: 'settings-two', w: 375, t, ax: true });
}
let bad = 0;
for (const j of jobs.filter((j) => filter.test(j.name))) {
  const page = await browser.newPage({ viewport: { width: j.w, height: 812 }, deviceScaleFactor: 2 });
  page.on('console', (m) => { if (m.type() === 'error') { bad++; console.log(j.name, 'console', m.text()); } });
  page.on('pageerror', (e) => { bad++; console.log(j.name, 'error', e.message); });
  await page.goto(`file://${root}/phone.html?d=${j.d}&s=${j.s}&w=${j.w}&t=${j.t}${j.ax ? '&ax=1' : ''}`);
  const issues = await page.evaluate(() => {
    const r = [];
    const phone = document.querySelector('.phone').getBoundingClientRect();
    for (const e of document.querySelectorAll('.phone .t')) {
      const b = e.getBoundingClientRect();
      if (b.right > phone.right + .5 || b.left < phone.left - .5 || e.scrollWidth > e.clientWidth + 1) r.push('overflow: ' + e.textContent);
    }
    for (const e of document.querySelectorAll('.phone button')) { const b = e.getBoundingClientRect(); if (b.height < 43 && !e.classList.contains('smallBordered')) r.push(`target ${Math.round(b.width)}x${Math.round(b.height)}: ` + e.textContent.trim().slice(0, 40)); }
    return r;
  });
  if (issues.length && j.t === 'light') { bad++; console.log(j.name, issues.join(' | ')); }
  const png = path.join(out, j.name + '.png');
  await page.locator('.phone').screenshot({ path: png });
  execFileSync('cwebp', ['-quiet', '-lossless', png, '-o', path.join(out, j.name + '.webp')]);
  fs.unlinkSync(png);
  await page.close();
}
// One contact sheet per direction, beside index.html.
for (const d of ['A', 'B', 'C'].filter((d) => filter.test(`contact-${d}`))) {
  const page = await browser.newPage({ viewport: { width: 2300, height: 1200 }, deviceScaleFactor: 2 });
  page.on('pageerror', (e) => { bad++; console.log('contact', d, e.message); });
  await page.goto(`file://${root}/sheet.html?d=${d}`);
  await page.locator('#sheet').screenshot({ path: path.join(process.env.OUT || root, `contact-${d}.png`) });
  await page.close();
}
// The three directions on one sheet.
if (filter.test('compare')) {
  const page = await browser.newPage({ viewport: { width: 1408, height: 900 }, deviceScaleFactor: 2 });
  page.on('pageerror', (e) => { bad++; console.log('compare', e.message); });
  await page.goto(`file://${root}/sheet.html?d=all`);
  await page.locator('#sheet').screenshot({ path: path.join(process.env.OUT || root, 'compare.png') });
  await page.close();
}
await browser.close();
console.log(bad ? `${bad} to look at` : 'clean');
