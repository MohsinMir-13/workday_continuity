import assert from 'node:assert/strict';
import { test } from 'node:test';
import { BridgeClient, BridgeError } from '../src/protocol.js';
import { FakeBridge } from './fake_bridge.js';

test('findPort scans the span and verifies the app id', async () => {
  const bridge = new FakeBridge();
  bridge.port = 47824;
  const client = new BridgeClient(bridge.fetch);
  assert.equal(await client.findPort(), 47824);
});

test('findPort reports offline when nothing answers', async () => {
  const bridge = new FakeBridge();
  bridge.online = false;
  await assert.rejects(new BridgeClient(bridge.fetch).findPort(), (e: unknown) => e instanceof BridgeError && e.kind === 'offline');
});

test('another program on the port is not mistaken for the app', async () => {
  const impostor = async () => ({ status: 200, json: async () => ({ app: 'something-else' }) });
  await assert.rejects(new BridgeClient(impostor).findPort(), (e: unknown) => e instanceof BridgeError && e.kind === 'offline');
});

test('pairing with the right code returns a token that works', async () => {
  const bridge = new FakeBridge();
  bridge.createCode('12345678');
  const anon = new BridgeClient(bridge.fetch);
  const { token } = await anon.pair('1234 5678', 'Chrome');
  const meta = await new BridgeClient(bridge.fetch, { token }).meta();
  assert.equal(meta.workspace, 'Personal');
  assert.deepEqual(meta.categories, ['Work', 'Knowledge/Bookmarks']);
  assert.deepEqual(meta.projects, [{ id: 'p1', title: 'Construction project' }]);
});

test('the code is single use and wrong codes are rejected with a clear message', async () => {
  const bridge = new FakeBridge();
  bridge.createCode('12345678');
  await assert.rejects(new BridgeClient(bridge.fetch).pair('00000000', 'x'), /not right/);
  await new BridgeClient(bridge.fetch).pair('12345678', 'x');
  await assert.rejects(new BridgeClient(bridge.fetch).pair('12345678', 'x'), /No pairing code/);
});

test('a malformed code never leaves the extension', async () => {
  const bridge = new FakeBridge();
  await assert.rejects(new BridgeClient(bridge.fetch).pair('123', 'x'), /8 digits/);
  assert.equal(bridge.requests.length, 0);
});

test('five wrong attempts lock the code', async () => {
  const bridge = new FakeBridge();
  bridge.createCode('12345678');
  for (let i = 0; i < 5; i++) await assert.rejects(new BridgeClient(bridge.fetch).pair('11111111', 'x'));
  await assert.rejects(new BridgeClient(bridge.fetch).pair('11111111', 'x'), /Too many|No pairing code/);
  await assert.rejects(new BridgeClient(bridge.fetch).pair('12345678', 'x'), /No pairing code/);
});

test('a revoked token yields kind=unauthorized', async () => {
  const bridge = new FakeBridge();
  bridge.createCode();
  const { token, clientId } = await new BridgeClient(bridge.fetch).pair('12345678', 'x');
  bridge.revoked.add(clientId);
  await assert.rejects(new BridgeClient(bridge.fetch, { token }).meta(), (e: unknown) => e instanceof BridgeError && e.kind === 'unauthorized');
});

test('the client rediscovers the app when it moves to another port', async () => {
  const bridge = new FakeBridge();
  bridge.createCode();
  const { token } = await new BridgeClient(bridge.fetch).pair('12345678', 'x');
  const client = new BridgeClient(bridge.fetch, { token, port: 47821 });
  bridge.port = 47826; // app restarted elsewhere
  const meta = await client.meta();
  assert.equal(meta.workspace, 'Personal');
  assert.equal(client.currentPort, 47826);
});

test('the pairing code and token are never put in a URL', async () => {
  const bridge = new FakeBridge();
  bridge.createCode();
  const { token } = await new BridgeClient(bridge.fetch).pair('12345678', 'x');
  await new BridgeClient(bridge.fetch, { token }).meta();
  for (const r of bridge.requests) assert.equal(r.path.includes(token) || r.path.includes('12345678'), false);
});
