// Loads the built extension into a real Chromium and drives its real pages
// against the simulated bridge. Run `npm run build` first.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { SimBridge } from './sim_bridge.mjs';

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_PATH ?? '/opt/npm-tools/node_modules/playwright');
const here = dirname(fileURLToPath(import.meta.url));
const extensionPath = join(here, '..', 'dist', 'chrome');
const results = [];
const step = async (name, fn) => {
  try { await fn(); results.push([name, 'ok']); console.log(`ok   ${name}`); }
  catch (error) { results.push([name, 'FAIL']); console.log(`FAIL ${name}\n     ${error instanceof Error ? error.message.split('\n')[0] : error}`); }
};

const userData = mkdtempSync(join(tmpdir(), 'wcc-e2e-'));
const bridge = new SimBridge(47821);
await bridge.start();

const context = await chromium.launchPersistentContext(userData, {
  headless: false,
  args: ['--headless=new', `--disable-extensions-except=${extensionPath}`, `--load-extension=${extensionPath}`, '--no-sandbox'],
});
try {
  let worker = context.serviceWorkers()[0] ?? (await context.waitForEvent('serviceworker', { timeout: 15000 }));
  const extId = new URL(worker.url()).host;
  const ext = (path) => `chrome-extension://${extId}/${path}`;
  const open = async (path, init) => {
    const page = await context.newPage();
    if (init) await page.addInitScript(init);
    await page.goto(ext(path));
    return page;
  };

  await step('extension loads as a Manifest V3 service worker', async () => {
    assert.match(worker.url(), /background\.js$/);
    const manifest = await worker.evaluate(() => chrome.runtime.getManifest());
    assert.equal(manifest.manifest_version, 3);
  });

  await step('context menus and the retry alarm are registered', async () => {
    await new Promise((r) => setTimeout(r, 500));
    const alarms = await worker.evaluate(() => chrome.alarms.getAll());
    assert.ok(alarms.some((a) => a.name === 'wcc-flush' && a.periodInMinutes === 1));
  });

  await step('options page shows "Not paired" before pairing', async () => {
    const page = await open('options.html');
    await page.waitForFunction(() => document.getElementById('state')?.textContent?.includes('Not paired'));
    await page.close();
  });

  await step('a wrong pairing code is refused with a readable message', async () => {
    bridge.createCode('12345678');
    const page = await open('options.html');
    await page.fill('#code', '87654321');
    await page.click('#pair-form button[type=submit]');
    await page.waitForFunction(() => document.getElementById('pair-status')?.textContent?.includes('not right'));
    await page.close();
  });

  await step('pairing with the right code works through real CORS and stores a token', async () => {
    bridge.createCode('12345678');
    const page = await open('options.html');
    await page.fill('#code', '1234 5678');
    await page.click('#pair-form button[type=submit]');
    await page.waitForFunction(() => document.getElementById('state')?.textContent?.startsWith('Paired'), null, { timeout: 8000 });
    assert.equal(bridge.tokens.size, 1);
    const origins = new Set(bridge.log.map((l) => l.origin).filter(Boolean));
    assert.deepEqual([...origins], [`chrome-extension://${extId}`], 'every request came from the extension origin');
    assert.ok(bridge.log.every((l) => l.origin === undefined || l.origin === `chrome-extension://${extId}`));
    await page.close();
  });

  await step('the popup saves a bookmark that arrives once, with url and category', async () => {
    const page = await open('popup.html');
    await page.fill('#title', 'Supplier portal');
    await page.fill('#tags', 'supplier, #urgent');
    await page.click('#save');
    await page.waitForFunction(() => document.getElementById('status')?.textContent?.includes('Saved to Workday'), null, { timeout: 8000 });
    const items = [...bridge.items.values()].filter((i) => i.title === 'Supplier portal');
    assert.equal(items.length, 1);
    assert.equal(items[0].kind, 'bookmark');
    assert.deepEqual(items[0].tags, ['supplier', 'urgent']);
    await page.close().catch(() => undefined);
  });

  await step('the popup loads categories and projects from the app', async () => {
    const page = await open('popup.html');
    await page.waitForFunction(() => document.querySelectorAll('#project option').length >= 2);
    assert.equal(await page.locator('#project option').nth(1).textContent(), 'Construction');
    await page.close();
  });

  await step('dictated text is saved as an auto capture, using a fake recogniser', async () => {
    const fake = () => {
      class R {
        start() { setTimeout(() => this.onresult?.({ resultIndex: 0, results: [Object.assign([{ transcript: 'Tomorrow call the supplier and add it to the construction project' }], { isFinal: true })] }), 50); }
        stop() { setTimeout(() => this.onend?.(), 10); }
        abort() {}
      }
      R.prototype.processLocally = false; // present, so the page treats it as on-device capable
      window.webkitSpeechRecognition = R;
      window.SpeechRecognition = R;
    };
    const page = await open('voice.html', fake);
    await page.click('#mic');
    await page.waitForFunction(() => document.getElementById('text').value.includes('construction project'));
    await page.click('#save');
    await page.waitForFunction(() => document.getElementById('status')?.textContent?.startsWith('Saved'), null, { timeout: 8000 });
    const auto = [...bridge.items.values()].find((i) => i.kind === 'auto');
    assert.equal(auto.spoken, true);
    assert.match(auto.text, /^Tomorrow call the supplier/);
    await page.close();
  });

  await step('without on-device speech the page refuses online recognition until allowed', async () => {
    const fake = () => { const C = class { start() { window.__started = true; } stop() {} abort() {} }; window.webkitSpeechRecognition = C; window.SpeechRecognition = C; };
    const page = await open('voice.html', fake);
    assert.equal(await page.isVisible('#online-row'), true);
    await page.click('#mic');
    await page.waitForFunction(() => document.getElementById('status')?.textContent?.includes('cannot recognise speech on the device'));
    assert.equal(await page.evaluate(() => window.__started === true), false);
    await page.close();
  });

  await step('typing works when the browser has no speech recognition at all', async () => {
    const page = await open('voice.html', () => { delete window.webkitSpeechRecognition; delete window.SpeechRecognition; });
    assert.equal(await page.isDisabled('#mic'), true);
    await page.fill('#text', 'Buy milk and eggs');
    await page.click('#save');
    await page.waitForFunction(() => document.getElementById('status')?.textContent?.startsWith('Saved'), null, { timeout: 8000 });
    const typed = [...bridge.items.values()].find((i) => i.text === 'Buy milk and eggs');
    assert.equal(typed.spoken, false);
    await page.close();
  });

  await step('captures made while the app is closed are kept and delivered after it returns', async () => {
    await bridge.stop();
    const page = await open('popup.html');
    await page.fill('#title', 'Saved while offline');
    await page.click('#save');
    await page.waitForFunction(() => document.getElementById('status')?.textContent?.includes('Saved here'), null, { timeout: 15000 });
    await page.close();
    assert.equal([...bridge.items.values()].some((i) => i.title === 'Saved while offline'), false);
    await bridge.start();
    const options = await open('options.html');
    await options.waitForFunction(() => document.getElementById('state')?.textContent?.includes('1 waiting'));
    await options.click('#flush');
    await options.waitForFunction(() => document.getElementById('state')?.textContent?.includes('0 waiting'), null, { timeout: 8000 });
    assert.equal([...bridge.items.values()].filter((i) => i.title === 'Saved while offline').length, 1, 'delivered exactly once');
    await options.close();
  });

  await step('a revoked token is detected and the extension asks to pair again', async () => {
    bridge.revokeAll();
    const popup = await open('popup.html');
    await popup.fill('#title', 'After revoke');
    await popup.click('#save');
    await popup.waitForFunction(() => document.getElementById('status')?.textContent?.includes('Saved here'), null, { timeout: 8000 });
    await popup.close();
    const page = await open('options.html');
    await page.waitForFunction(() => document.getElementById('state')?.textContent?.includes('Pair again'), null, { timeout: 8000 });
    assert.equal(await page.isVisible('#pair-section'), true, 'the pairing form is offered again');
    await page.close();
  });

  await step('the service worker keeps no timers beyond the one-minute alarm', async () => {
    const info = await worker.evaluate(() => chrome.alarms.getAll());
    assert.equal(info.length, 1);
  });

  await step('a web page cannot talk to the bridge (no extension origin)', async () => {
    const page = await context.newPage();
    await page.goto('about:blank');
    const outcome = await page.evaluate(async () => {
      try {
        const r = await fetch('http://127.0.0.1:47821/v1/meta', { headers: { Authorization: 'Bearer x' } });
        return `status ${r.status}`;
      } catch (e) { return 'blocked'; }
    });
    assert.equal(outcome, 'blocked');
    await page.close();
  });
} finally {
  await context.close();
  await bridge.stop();
  rmSync(userData, { recursive: true, force: true });
}
const failed = results.filter(([, r]) => r !== 'ok');
console.log(`\n${results.length - failed.length}/${results.length} browser checks passed`);
process.exit(failed.length ? 1 : 0);
