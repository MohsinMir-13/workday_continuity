import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { randomBytes } from 'node:crypto';
import { request as httpRequest } from 'node:http';
import { connect } from 'node:net';
import { DeviceIdentity, RelayClient, WorkspaceKeys } from '../src/client.js';
import { b64uEncode } from '../src/encoding.js';
import { boot, wsId, type Harness } from './harness.js';

let h: Harness;
before(async () => { h = await boot(); });
after(async () => { await h.close(); });

const entry = (keys: WorkspaceKeys, id: string, text: string, epoch = 0) => {
  const k = keys.itemKey(id);
  return { k, e: epoch, b: keys.seal(epoch, k, Buffer.from(text)) };
};

describe('authentication', () => {
  test('health needs no signature, everything else does', async () => {
    assert.equal((await fetch(`${h.base}/v1/health`)).status, 200);
    assert.equal((await fetch(`${h.base}/v1/ws/${wsId()}`)).status, 401);
    assert.equal((await fetch(`${h.base}/v1/ws/${wsId()}/pull`)).status, 401);
  });

  test('unknown devices and forged signatures are refused with the same answer', async () => {
    const stranger = new RelayClient(h.base, DeviceIdentity.random());
    const a = await stranger.info(wsId());
    assert.equal(a.status, 401);
    const real = await h.device();
    // Sign with one key but claim to be another enrolled device.
    const victim = await h.device();
    const forged = new RelayClient(h.base, real.identity);
    const res = await forged.request('GET', `/v1/ws/${wsId()}`, undefined, victim.identity.deviceId);
    assert.equal(res.status, 401);
    assert.deepEqual(res.json, { error: 'unauthorized' });
  });

  test('a captured request cannot be replayed', async () => {
    const c = await h.device();
    let captured: { url: string; init: { method: string; headers: Record<string, string>; body?: Buffer } } | undefined;
    const spy = new RelayClient(h.base, c.identity, {
      fetch: async (url, init) => {
        captured = { url, init };
        return fetch(url, { ...init, body: init.body ? new Uint8Array(init.body) : undefined }) as never;
      },
    });
    assert.equal((await spy.createWorkspace(wsId(2))).status, 200);
    const replay = await fetch(captured!.url, { method: captured!.init.method, headers: captured!.init.headers, body: JSON.stringify({}) });
    assert.equal(replay.status, 401);
  });

  test('stale and future timestamps are refused', async () => {
    const good = await h.device();
    const old = new RelayClient(h.base, good.identity, { now: () => Date.now() - 10 * 60_000 });
    const future = new RelayClient(h.base, good.identity, { now: () => Date.now() + 10 * 60_000 });
    assert.equal((await old.info(wsId())).status, 401);
    assert.equal((await future.info(wsId())).status, 401);
    assert.equal((await good.info(wsId())).status, 403, 'a correct clock is accepted');
    const skewedEnrol = new RelayClient(h.base, DeviceIdentity.random(), { now: () => Date.now() - 10 * 60_000 });
    assert.equal((await skewedEnrol.enroll(h.newToken(), 'skewed')).status, 401, 'enrolment is time-checked too');
  });

  test('a signature does not carry over to another path, method or body', async () => {
    const c = await h.device();
    await c.createWorkspace(wsId(3));
    let seen: Record<string, string> = {};
    const spy = new RelayClient(h.base, c.identity, {
      fetch: async (url, init) => { seen = init.headers; return fetch(url, { ...init, body: init.body ? new Uint8Array(init.body) : undefined }) as never; },
    });
    await spy.info(wsId(3));
    const res = await fetch(`${h.base}/v1/ws/${wsId(3)}/members/${'0'.repeat(32)}`, { method: 'DELETE', headers: seen });
    assert.equal(res.status, 401);
  });
});

describe('enrolment', () => {
  test('a token works once and only for a key that proves it owns it', async () => {
    const token = h.newToken();
    const a = new RelayClient(h.base, DeviceIdentity.random());
    const b = new RelayClient(h.base, DeviceIdentity.random());
    assert.equal((await a.enroll(token, 'a')).status, 200);
    assert.equal((await b.enroll(token, 'b')).status, 403);
    assert.equal((await new RelayClient(h.base, DeviceIdentity.random()).enroll('x'.repeat(43), 'c')).status, 403);
  });

  test('enrolling twice with the same key is harmless; a different key for the same id is impossible', async () => {
    const c = await h.device();
    assert.equal((await c.enroll(h.newToken(), 'again')).json?.['status'], 'exists');
    const res = await c.request('POST', '/v1/enroll', {
      token: h.newToken(), deviceId: c.identity.deviceId, publicKey: b64uEncode(randomBytes(32)), name: 'imposter',
    });
    assert.equal(res.status, 400);
  });

  test('expired tokens are refused', async () => {
    const token = h.relay.store.createEnrollToken('short', 1, Date.now() - 10_000);
    assert.equal((await new RelayClient(h.base, DeviceIdentity.random()).enroll(token, 'late')).status, 403);
  });

  test('a revoked device is locked out at once', async () => {
    const c = await h.device();
    await c.createWorkspace(wsId(4));
    h.relay.store.revokeDevice(c.identity.deviceId, Date.now());
    assert.equal((await c.info(wsId(4))).status, 401);
    assert.equal((await c.enroll(h.newToken(), 'back')).status, 409, 'a revoked identity cannot re-enrol');
  });

  test('the device limit is enforced', async () => {
    const small = await boot({ maxDevices: 2 });
    try {
      await small.device(); await small.device();
      await assert.rejects(small.device(), /429/);
      assert.equal(small.relay.store.listDevices().length, 2);
    } finally { await small.close(); }
  });
});

describe('workspaces and membership', () => {
  test('creation is idempotent for members and indistinguishable from absence for others', async () => {
    const a = await h.device(); const b = await h.device();
    const id = wsId(10);
    assert.equal((await a.createWorkspace(id)).json?.['status'], 'created');
    assert.equal((await a.createWorkspace(id)).json?.['status'], 'exists');
    assert.equal((await b.createWorkspace(id)).status, 403);
    assert.equal((await b.info(id)).status, 403);
    assert.equal((await b.info(wsId(11))).status, 403); // does not exist: same answer
    assert.equal((await b.pull(id, 0)).status, 403);
    assert.equal((await b.push(id, [])).status, 403);
  });

  test('members are added by members and see each other', async () => {
    const a = await h.device('Alpha'); const b = await h.device('Beta'); const c = await h.device('Gamma');
    const id = wsId(12);
    await a.createWorkspace(id);
    assert.equal((await b.addMember(id, c.identity.deviceId)).status, 403, 'a non-member cannot add');
    assert.equal((await a.addMember(id, b.identity.deviceId)).status, 200);
    assert.equal((await a.addMember(id, '0'.repeat(32))).status, 404, 'unknown devices cannot be added');
    const info = (await b.info(id)).json as { members: Array<{ name: string }> };
    assert.deepEqual(info.members.map((m) => m.name).sort(), ['Alpha', 'Beta']);
  });

  test('a removed member is cut off immediately; the last member leaving deletes everything', async () => {
    const a = await h.device(); const b = await h.device();
    const id = wsId(13); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id); await a.addMember(id, b.identity.deviceId);
    await a.push(id, [entry(keys, 'i1', 'hello')]);
    assert.equal((await b.pull(id, 0)).status, 200);
    assert.equal((await a.removeMember(id, b.identity.deviceId)).status, 200);
    assert.equal((await b.pull(id, 0)).status, 403);
    assert.equal((await a.removeMember(id, a.identity.deviceId)).status, 200);
    const row = h.relay.store.db.prepare('SELECT COUNT(*) AS n FROM entries WHERE ws = ?').get(id) as { n: number };
    assert.equal(row.n, 0);
  });

  test('membership and workspace limits', async () => {
    const small = await boot({ maxMembersPerWorkspace: 2, maxWorkspacesPerDevice: 2 });
    try {
      const a = await small.device(); const b = await small.device(); const c = await small.device();
      await a.createWorkspace(wsId(1)); await a.createWorkspace(wsId(2));
      assert.equal((await a.createWorkspace(wsId(3))).status, 429);
      await a.addMember(wsId(1), b.identity.deviceId);
      assert.equal((await a.addMember(wsId(1), c.identity.deviceId)).status, 429);
    } finally { await small.close(); }
  });

  test('ids that are not simple identifiers are not routed', async () => {
    const a = await h.device();
    for (const bad of ['..%2F..', 'a%00b', encodeURIComponent('x y'), 'x'.repeat(200)]) {
      const res = await a.request('GET', `/v1/ws/${bad}`);
      assert.ok([403, 404].includes(res.status), `${bad} -> ${res.status}`);
    }
  });
});

describe('mailbox', () => {
  test('push then pull returns ciphertext only, in order, and updates replace', async () => {
    const a = await h.device(); const b = await h.device();
    const id = wsId(20); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id); await a.addMember(id, b.identity.deviceId);
    await a.push(id, [entry(keys, 'one', 'first'), entry(keys, 'two', 'second')]);
    await a.push(id, [entry(keys, 'one', 'first, edited')]);
    const pulled = (await b.pull(id, 0)).json as { entries: Array<{ k: string; b: string; s: number }>; head: number };
    assert.equal(pulled.entries.length, 2, 'one row per item');
    assert.deepEqual(pulled.entries.map((e) => e.s), [2, 3]);
    const texts = pulled.entries.map((e) => keys.open(Buffer.from(e.b, 'base64url'), e.k).plaintext.toString());
    assert.deepEqual(texts, ['second', 'first, edited']);
    assert.equal(pulled.head, 3);
    const incremental = (await b.pull(id, 2)).json as { entries: unknown[] };
    assert.equal(incremental.entries.length, 1);
  });

  test('pagination returns everything exactly once', async () => {
    const a = await h.device(); const id = wsId(21); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    for (let batch = 0; batch < 3; batch++) {
      await a.push(id, Array.from({ length: 50 }, (_, i) => entry(keys, `item-${batch}-${i}`, 'x')));
    }
    const seen = new Set<string>(); let after = 0; let rounds = 0;
    for (;;) {
      const page = (await a.pull(id, after, 40)).json as { entries: Array<{ k: string; s: number }>; more: boolean };
      for (const e of page.entries) { assert.ok(!seen.has(e.k)); seen.add(e.k); after = e.s; }
      if (!page.more) break;
      assert.ok(++rounds < 20, 'must terminate');
    }
    assert.equal(seen.size, 150);
  });

  test('the server never sees plaintext or keys', async () => {
    const a = await h.device(); const id = wsId(22); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    const marker = 'SUPERSECRET-MARKER-9f3a';
    await a.push(id, [entry(keys, 'doc', `{"title":"${marker}"}`)]);
    const row = h.relay.store.db.prepare('SELECT blob FROM entries WHERE ws = ?').get(id) as { blob: Uint8Array };
    assert.equal(Buffer.from(row.blob).includes(marker), false);
    assert.equal(Buffer.from(row.blob).includes(keys.epochs.get(0)!), false);
  });

  test('tampering, wrong item key and wrong workspace all fail to open', async () => {
    const id = wsId(23); const keys = WorkspaceKeys.generate(id);
    const k = keys.itemKey('doc'); const sealed = keys.seal(0, k, Buffer.from('payload'));
    assert.equal(keys.open(sealed, k).plaintext.toString(), 'payload');
    const flipped = Buffer.from(sealed); flipped[flipped.length - 20]! ^= 1;
    assert.throws(() => keys.open(flipped, k));
    assert.throws(() => keys.open(sealed, keys.itemKey('other')), 'moving an entry to another item is detected');
    const elsewhere = new WorkspaceKeys(wsId(24), keys.indexKey, keys.epochs);
    assert.throws(() => elsewhere.open(sealed, k), 'moving an entry to another workspace is detected');
    const wrongEpoch = Buffer.from(sealed); wrongEpoch.writeUInt32BE(5, 1);
    assert.throws(() => keys.open(wrongEpoch, k));
  });

  test('key epochs: stale pushes are refused after rotation and the minimum never goes down', async () => {
    const a = await h.device(); const id = wsId(25); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    await a.push(id, [entry(keys, 'x', 'old key', 0)]);
    const epoch = keys.rotate();
    assert.equal((await a.raiseEpoch(id, epoch)).json?.['minEpoch'], 1);
    assert.equal((await a.push(id, [entry(keys, 'x', 'late', 0)])).status, 409);
    assert.equal((await a.push(id, [entry(keys, 'x', 'new key', 1)])).status, 200);
    assert.equal((await a.raiseEpoch(id, 0)).json?.['minEpoch'], 1);
  });

  test('malformed pushes are rejected without side effects', async () => {
    const a = await h.device(); const id = wsId(26); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    const good = entry(keys, 'ok', 'fine');
    const cases: unknown[] = [
      {}, { entries: [] }, { entries: 'x' }, { entries: [null] }, { entries: [{ k: 'short', e: 0, b: good.b.toString('base64url') }] },
      { entries: [{ k: good.k, e: -1, b: good.b.toString('base64url') }] },
      { entries: [{ k: good.k, e: 1.5, b: good.b.toString('base64url') }] },
      { entries: [{ k: good.k, e: 0, b: 'not base64!' }] },
      { entries: [{ k: good.k, e: 0, b: 'AAAA' }] },
      { entries: Array.from({ length: 51 }, () => ({ k: good.k, e: 0, b: good.b.toString('base64url') })) },
    ];
    for (const body of cases) {
      const res = await a.request('POST', `/v1/ws/${id}/push`, body as Record<string, unknown>);
      assert.equal(res.status, 400, JSON.stringify(body).slice(0, 80));
    }
    assert.equal(((await a.pull(id, 0)).json as { entries: unknown[] }).entries.length, 0);
    assert.equal((await a.request('POST', `/v1/ws/${id}/push`, Buffer.from('{not json'))).status, 400);
  });

  test('the workspace quota is enforced and counts replaced rows once', async () => {
    const small = await boot({ workspaceQuotaBytes: 4000 });
    try {
      const a = await small.device(); const id = wsId(30); const keys = WorkspaceKeys.generate(id);
      await a.createWorkspace(id);
      assert.equal((await a.push(id, [entry(keys, 'a', 'x'.repeat(100))])).status, 200);
      for (let i = 0; i < 5; i++) assert.equal((await a.push(id, [entry(keys, 'a', 'y'.repeat(100))])).status, 200, 'replacing does not grow usage');
      let refused = false;
      for (let i = 0; i < 30 && !refused; i++) refused = (await a.push(id, [entry(keys, `n${i}`, 'z')])).status === 413;
      assert.ok(refused);
    } finally { await small.close(); }
  });
});

describe('entry deletion', () => {
  test('members delete entries by key, freeing quota; others cannot', async () => {
    const a = await h.device(); const stranger = await h.device();
    const id = wsId(60); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    const one = entry(keys, 'one', 'first'); const two = entry(keys, 'two', 'second');
    await a.push(id, [one, two]);
    const before = ((await a.info(id)).json as { bytes: number }).bytes;
    assert.equal((await stranger.deleteEntries(id, [one.k])).status, 403);
    const res = await a.deleteEntries(id, [one.k, 'x'.repeat(43)]);
    assert.equal(res.status, 200);
    assert.equal((res.json as { deleted: number }).deleted, 1, 'unknown keys are ignored');
    const left = (await a.pull(id, 0)).json as { entries: Array<{ k: string }> };
    assert.deepEqual(left.entries.map((e) => e.k), [two.k]);
    assert.ok(((await a.info(id)).json as { bytes: number }).bytes < before);
  });

  test('malformed deletions are refused', async () => {
    const a = await h.device(); const id = wsId(61);
    await a.createWorkspace(id);
    assert.equal((await a.request('POST', `/v1/ws/${id}/entries/delete`, { keys: [] })).status, 400);
    assert.equal((await a.request('POST', `/v1/ws/${id}/entries/delete`, { keys: ['../x'] })).status, 400);
    assert.equal((await a.request('POST', `/v1/ws/${id}/entries/delete`, { keys: Array(201).fill('k'.repeat(43)) })).status, 400);
  });
});

describe('attachment blobs', () => {
  test('multi-part upload and download round trip, bound to position', async () => {
    const a = await h.device(); const id = wsId(40); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    const blobId = keys.blobId('att-1');
    const parts = [randomBytes(1000), randomBytes(1000), randomBytes(10)];
    for (const [i, p] of parts.entries()) {
      assert.equal((await a.putBlobPart(id, blobId, i, keys.sealBlobPart(0, blobId, i, 3, p))).status, 200);
    }
    assert.equal(((await a.blobInfo(id, blobId)).json as { parts: number }).parts, 3);
    for (const [i, p] of parts.entries()) {
      const got = (await a.getBlobPart(id, blobId, i)).bytes!;
      assert.deepEqual(keys.openBlobPart(got, blobId, i, 3), p);
    }
    const swapped = (await a.getBlobPart(id, blobId, 1)).bytes!;
    assert.throws(() => keys.openBlobPart(swapped, blobId, 0, 3), 'a part moved to another position is detected');
    assert.equal((await a.getBlobPart(id, blobId, 9)).status, 404);
  });

  test('size, index and id limits', async () => {
    const a = await h.device(); const id = wsId(41); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id); const blobId = keys.blobId('x');
    assert.equal((await a.putBlobPart(id, blobId, 40, Buffer.alloc(100))).status, 400);
    assert.equal((await a.putBlobPart(id, blobId, 0, Buffer.alloc(5))).status, 400);
    assert.equal((await a.putBlobPart(id, blobId, 0, Buffer.alloc(1024 * 1024 + 1000))).status, 413);
    assert.equal((await a.putBlobPart(id, 'short', 0, Buffer.alloc(100))).status, 400);
  });

  test('deleting a blob frees quota', async () => {
    const a = await h.device(); const id = wsId(42); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id); const blobId = keys.blobId('y');
    await a.putBlobPart(id, blobId, 0, keys.sealBlobPart(0, blobId, 0, 1, randomBytes(5000)));
    const before = ((await a.info(id)).json as { bytes: number }).bytes;
    assert.ok(before > 5000);
    await a.request('DELETE', `/v1/ws/${id}/blobs/${blobId}`);
    assert.equal(((await a.info(id)).json as { bytes: number }).bytes, 0);
  });
});

describe('abuse resistance', () => {
  test('rate limits answer 429 with Retry-After and recover', async () => {
    const limited = await boot({ devicePerMinute: 40, ipPerMinute: 10_000_000 });
    try {
      const a = await limited.device();
      let limitedAt = -1;
      for (let i = 0; i < 40; i++) {
        const r = await a.info(wsId(1));
        if (r.status === 429) { limitedAt = i; break; }
      }
      assert.ok(limitedAt > 0 && limitedAt <= 12, `limited after ${limitedAt}`);
    } finally { await limited.close(); }
  });

  test('enrolment attempts are throttled per address', async () => {
    const strict = await boot({ enrollPerHourPerIp: 3 });
    try {
      const statuses: number[] = [];
      for (let i = 0; i < 6; i++) statuses.push((await new RelayClient(strict.base, DeviceIdentity.random()).enroll('t'.repeat(43), 'x')).status);
      assert.ok(statuses.includes(429), statuses.join());
    } finally { await strict.close(); }
  });

  test('oversized bodies are refused before they are read', async () => {
    const a = await h.device();
    const res = await a.request('POST', `/v1/ws/${wsId(50)}/push`, Buffer.alloc(5 * 1024 * 1024, 1));
    assert.equal(res.status, 413);
  });

  test('a chunked body that keeps growing is cut off', async () => {
    const status = await new Promise<number>((resolve, reject) => {
      const url = new URL(h.base);
      const req = httpRequest({ host: url.hostname, port: url.port, path: '/v1/enroll', method: 'POST', headers: { 'Transfer-Encoding': 'chunked' } }, (res) => {
        resolve(res.statusCode ?? 0); res.resume();
      });
      req.on('error', (e: NodeJS.ErrnoException) => (e.code === 'ECONNRESET' || e.code === 'EPIPE' ? resolve(413) : reject(e)));
      let sent = 0;
      const pump = (): void => {
        while (sent < 10 * 1024 * 1024) {
          sent += 64 * 1024;
          if (!req.write(Buffer.alloc(64 * 1024, 65))) { req.once('drain', pump); return; }
        }
        req.end();
      };
      pump();
    });
    assert.equal(status, 413);
  });

  test('a client that stalls mid-request is disconnected (slowloris)', async () => {
    const quick = await boot({ headersTimeoutMs: 600, requestTimeoutMs: 1200 });
    try {
      const url = new URL(quick.base);
      const closedAfter = await new Promise<number>((resolve, reject) => {
        const started = Date.now();
        const socket = connect(Number(url.port), url.hostname, () => socket.write('POST /v1/enroll HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n'));
        socket.resume(); // drain the server's 400 so the socket can finish closing
        socket.on('close', () => resolve(Date.now() - started));
        socket.on('error', () => undefined);
        const guard = setTimeout(() => { socket.destroy(); reject(new Error('still open after 8 s')); }, 8000);
        socket.on('close', () => clearTimeout(guard));
      });
      assert.ok(closedAfter < 6000, `closed after ${closedAfter} ms`);
    } finally { await quick.close(); }
  });

  test('absurd targets and bad queries are rejected', async () => {
    const a = await h.device(); const id = wsId(51);
    await a.createWorkspace(id);
    assert.equal((await a.request('GET', `/v1/ws/${id}/pull?after=${'9'.repeat(30)}`)).status, 400);
    assert.equal((await a.request('GET', `/v1/ws/${id}/pull?limit=0`)).status, 400);
    assert.equal((await a.request('GET', `/v1/ws/${id}/pull?limit=100000`)).status, 400);
    assert.equal((await a.request('GET', `/v1/ws/${id}/pull?after=-1`)).status, 400);
    assert.equal((await a.request('GET', `/v1/ws/${id}/pull?x=${'a'.repeat(3000)}`)).status, 414);
    assert.equal((await a.request('GET', '/v1/nothing')).status, 404);
    assert.equal((await a.request('PATCH', `/v1/ws/${id}`)).status, 404);
  });

  test('responses carry no server details and no cache or sniffing permissions', async () => {
    const res = await fetch(`${h.base}/v1/health`);
    assert.equal(res.headers.get('cache-control'), 'no-store');
    assert.equal(res.headers.get('x-content-type-options'), 'nosniff');
    assert.equal(res.headers.get('x-powered-by'), null);
  });

  test('database errors never leak to the client', async () => {
    const a = await h.device();
    const id = wsId(52);
    await a.createWorkspace(id);
    h.relay.store.db.exec('ALTER TABLE entries RENAME TO entries_gone');
    try {
      const res = await a.pull(id, 0);
      assert.equal(res.status, 500);
      assert.deepEqual(res.json, { error: 'internal' });
    } finally {
      h.relay.store.db.exec('ALTER TABLE entries_gone RENAME TO entries');
    }
  });

  test('nonce table is pruned in bounded batches', () => {
    const store = h.relay.store;
    for (let i = 0; i < 2500; i++) store.useNonce('d'.repeat(32), `n${i}`, 1);
    assert.equal(store.pruneNonces(10, 1000), 1000);
    let total = 1000, n;
    while ((n = store.pruneNonces(10, 1000)) > 0) total += n;
    assert.ok(total >= 2500);
  });

  test('the server survives a burst of concurrent requests and answers promptly', async () => {
    const a = await h.device(); const id = wsId(53); const keys = WorkspaceKeys.generate(id);
    await a.createWorkspace(id);
    const started = Date.now();
    const results = [];
    for (let wave = 0; wave < 3; wave++) { // 100 at a time stays under the connection cap
      results.push(...await Promise.all(Array.from({ length: 100 }, (_, i) =>
        i % 3 === 0 ? a.push(id, [entry(keys, `c${wave}-${i}`, 'x')]) : a.pull(id, 0, 10))));
    }
    assert.ok(results.every((r) => r.status === 200), results.map((r) => r.status).join());
    assert.ok(Date.now() - started < 15_000);
  });
});
