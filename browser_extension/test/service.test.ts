import assert from 'node:assert/strict';
import { test } from 'node:test';
import { handleMessage } from '../src/messages.js';
import { ExtensionService } from '../src/service.js';
import { FakeBridge, MemoryStore } from './fake_bridge.js';

function setup() {
  const bridge = new FakeBridge();
  const store = new MemoryStore();
  return { bridge, store, service: new ExtensionService(store, bridge.fetch) };
}

test('capture before pairing is queued, not lost', async () => {
  const { service } = setup();
  const outcome = await service.capture({ preset: 'bookmark', title: 'A', url: 'https://example.com' });
  assert.equal(outcome.queued, true);
  assert.equal(outcome.delivered, false);
  assert.equal(outcome.state.pending, 1);
  assert.equal(outcome.state.paired, false);
});

test('pairing then flushing delivers what was queued earlier', async () => {
  const { service, bridge } = setup();
  await service.capture({ preset: 'note', title: 'early' });
  bridge.createCode();
  const state = await service.pair('12345678', 'Chrome');
  assert.equal(state.paired, true);
  await service.flush();
  assert.equal(bridge.items.size, 1);
  assert.equal((await service.state()).pending, 0);
});

test('capture while the app is closed reports queued but not delivered, then catches up', async () => {
  const { service, bridge } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  bridge.online = false;
  const outcome = await service.capture({ preset: 'task', title: 'Call the supplier', category: 'Work' });
  assert.equal(outcome.delivered, false);
  assert.equal(outcome.state.pending, 1);
  bridge.online = true;
  await service.flush();
  assert.equal(bridge.items.size, 1);
  assert.equal((await service.state()).lastError, undefined);
});

test('delivered captures report delivered', async () => {
  const { service, bridge } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  const outcome = await service.capture({ preset: 'bookmark', title: 'Docs', url: 'https://example.com/a' });
  assert.equal(outcome.delivered, true);
  const [stored] = [...bridge.items.values()];
  assert.equal(stored?.['kind'], 'bookmark');
  assert.equal(stored?.['url'], 'https://example.com/a');
});

test('revocation in the app flips needsPairing and keeps the queue', async () => {
  const { service, bridge } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  bridge.revoked.add('client-1');
  const outcome = await service.capture({ preset: 'note', title: 'x' });
  assert.equal(outcome.delivered, false);
  assert.equal(outcome.state.needsPairing, true);
  assert.equal(outcome.state.pending, 1);
  // Pairing again clears the flag and delivers the backlog.
  bridge.createCode('87654321');
  await service.pair('87654321', 'Chrome');
  await service.flush();
  assert.equal((await service.state()).needsPairing, false);
  assert.equal(bridge.items.size, 1);
});

test('meta falls back to the cached copy when the app is closed', async () => {
  const { service, bridge } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  const online = await service.meta();
  assert.equal(online.fresh, true);
  bridge.online = false;
  const offline = await service.meta();
  assert.equal(offline.fresh, false);
  assert.deepEqual(offline.meta?.categories, ['Work', 'Knowledge/Bookmarks']);
});

test('forget removes the token but keeps queued captures', async () => {
  const { service, bridge, store } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  bridge.online = false;
  await service.capture({ preset: 'note', title: 'keep me' });
  const state = await service.forget();
  assert.equal(state.paired, false);
  assert.equal(state.pending, 1);
  assert.equal(await store.get('settings'), undefined);
});

test('the token is only stored in the settings key', async () => {
  const { service, bridge, store } = setup();
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  await service.capture({ preset: 'note', title: 'x' });
  const dump = JSON.stringify([...store.data.entries()].filter(([k]) => k !== 'settings'));
  assert.equal(dump.includes('tok-1'), false);
});

test('handleMessage validates input and never throws', async () => {
  const { service } = setup();
  assert.deepEqual(await handleMessage(service, 'nope'), { ok: false, error: 'Unknown request.' });
  assert.deepEqual(await handleMessage(service, { type: 'bogus' }), { ok: false, error: 'Unknown request.' });
  const bad = await handleMessage(service, { type: 'pair', code: 'abc', name: 'x' });
  assert.equal(bad.ok, false);
  const state = await handleMessage(service, { type: 'state' });
  assert.equal(state.ok, true);
  const badCapture = await handleMessage(service, { type: 'capture', input: { title: 5 } });
  assert.equal(badCapture.ok, false);
});
