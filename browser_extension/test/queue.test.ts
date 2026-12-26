import assert from 'node:assert/strict';
import { test } from 'node:test';
import type { CapturePayload } from '../src/protocol.js';
import { BridgeClient } from '../src/protocol.js';
import { CaptureQueue, MAX_PENDING } from '../src/queue.js';
import { FakeBridge, MemoryStore } from './fake_bridge.js';

const note = (n: number, kind: CapturePayload['kind'] = 'note'): CapturePayload => ({
  clientId: `c${n}`,
  kind,
  title: `t${n}`,
  body: '',
});

async function paired(bridge: FakeBridge): Promise<BridgeClient> {
  bridge.createCode();
  const { token } = await new BridgeClient(bridge.fetch).pair('12345678', 'x');
  return new BridgeClient(bridge.fetch, { token });
}

test('flush delivers everything and empties the queue', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  for (let i = 0; i < 60; i++) await queue.enqueue(note(i)); // spans several batches
  const result = await queue.flush(await paired(bridge));
  assert.deepEqual(result, { sent: 60, failed: 0, remaining: 0 });
  assert.equal(bridge.items.size, 60);
});

test('offline keeps captures and a later flush delivers them once', async () => {
  const bridge = new FakeBridge();
  const store = new MemoryStore();
  const queue = new CaptureQueue(store);
  const client = await paired(bridge);
  await queue.enqueue(note(1));
  bridge.online = false;
  const offline = await queue.flush(client);
  assert.equal(offline.stopped, 'offline');
  assert.equal(offline.remaining, 1);
  assert.deepEqual(await queue.counts(), { pending: 1, failed: 0 });
  bridge.online = true;
  assert.equal((await queue.flush(client)).sent, 1);
  assert.equal(bridge.items.size, 1);
});

test('a retry after a lost response does not duplicate (idempotent client id)', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  const client = await paired(bridge);
  await queue.enqueue(note(1));
  // Simulate the app storing the item but the reply being lost.
  await client.captureBatch([note(1)]);
  const result = await queue.flush(client);
  assert.equal(result.sent, 1);
  assert.equal(bridge.items.size, 1);
});

test('items the app refuses move to failed and do not block the rest', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  await queue.enqueue(note(1));
  await queue.enqueue({ ...note(2), kind: 'voiceNote' as never });
  await queue.enqueue(note(3));
  const result = await queue.flush(await paired(bridge));
  assert.deepEqual(result, { sent: 2, failed: 1, remaining: 0 });
  const failed = await queue.failedItems();
  assert.equal(failed.length, 1);
  assert.equal(failed[0]?.error, 'unsupported kind');
  await queue.discardFailed('c2');
  assert.deepEqual(await queue.counts(), { pending: 0, failed: 0 });
});

test('an unauthorized token stops sending and keeps the captures', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  const client = await paired(bridge);
  bridge.tokens.clear();
  await queue.enqueue(note(1));
  const result = await queue.flush(client);
  assert.equal(result.stopped, 'unauthorized');
  assert.equal(result.remaining, 1);
});

test('a server error keeps the captures for later', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  const client = await paired(bridge);
  await queue.enqueue(note(1));
  bridge.failNextWith = 500;
  assert.equal((await queue.flush(client)).stopped, 'offline');
  assert.equal((await queue.counts()).pending, 1);
});

test('enqueue is idempotent per clientId and bounded', async () => {
  const queue = new CaptureQueue(new MemoryStore());
  await queue.enqueue(note(1));
  await queue.enqueue(note(1));
  assert.equal((await queue.counts()).pending, 1);
  for (let i = 2; i <= MAX_PENDING; i++) await queue.enqueue(note(i));
  await assert.rejects(queue.enqueue(note(9999)), /queue is full/);
});

test('concurrent enqueues and flushes never lose or duplicate captures', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  const client = await paired(bridge);
  await Promise.all([
    ...Array.from({ length: 30 }, (_, i) => queue.enqueue(note(i))),
    queue.flush(client),
    queue.flush(client),
  ]);
  await queue.flush(client);
  assert.equal(bridge.items.size, 30);
  assert.deepEqual(await queue.counts(), { pending: 0, failed: 0 });
});

test('retryFailed puts a refused capture back in the outbox', async () => {
  const bridge = new FakeBridge();
  const queue = new CaptureQueue(new MemoryStore());
  await queue.enqueue({ ...note(1), kind: 'bogus' as never });
  await queue.flush(await paired(bridge));
  assert.equal((await queue.counts()).failed, 1);
  await queue.retryFailed('c1');
  assert.deepEqual(await queue.counts(), { pending: 1, failed: 0 });
});
