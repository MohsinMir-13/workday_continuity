import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { createServer as createHttpsServer } from 'node:https';
import { canonicalRequest, verifyEd25519 } from './auth.js';
import { DEVICE_PATTERN, ID_PATTERN, KEY_PATTERN, b64uDecode, b64uEncode, deviceIdFor } from './encoding.js';
import { RateLimiter } from './limits.js';
import { Store, StoreError, type DeviceRow } from './store.js';

export interface RelayConfig {
  dbPath: string;
  /** PEM files. When set the server speaks HTTPS itself; otherwise run it behind a TLS proxy. */
  tls?: { cert: string; key: string };
  trustProxy: boolean;
  maxConnections: number;
  clockSkewMs: number;
  nonceTtlMs: number;
  workspaceQuotaBytes: number;
  maxWorkspacesPerDevice: number;
  maxMembersPerWorkspace: number;
  maxDevices: number;
  maxEntriesPerPush: number;
  maxEntryBytes: number;
  headersTimeoutMs: number;
  requestTimeoutMs: number;
  maxBlobPartBytes: number;
  maxBlobParts: number;
  /** Requests per minute. */
  devicePerMinute: number;
  ipPerMinute: number;
  enrollPerHourPerIp: number;
  now: () => number;
  log: (line: string) => void;
}

export const DEFAULT_CONFIG: Omit<RelayConfig, 'dbPath'> = {
  trustProxy: false,
  maxConnections: 256,
  clockSkewMs: 120_000,
  nonceTtlMs: 600_000,
  workspaceQuotaBytes: 512 * 1024 * 1024,
  maxWorkspacesPerDevice: 50,
  maxMembersPerWorkspace: 25,
  maxDevices: 200,
  maxEntriesPerPush: 50,
  maxEntryBytes: 768 * 1024,
  headersTimeoutMs: 10_000,
  requestTimeoutMs: 30_000,
  maxBlobPartBytes: 1024 * 1024 + 256,
  maxBlobParts: 32,
  devicePerMinute: 600,
  ipPerMinute: 1200,
  enrollPerHourPerIp: 10,
  now: () => Date.now(),
  log: () => undefined,
};

class HttpError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    readonly headers: Record<string, string> = {},
  ) {
    super(code);
  }
}

const PUSH_BODY_MAX = 4 * 1024 * 1024;
const SMALL_BODY_MAX = 16 * 1024;
// After refusing an oversized body, keep discarding input for a short, bounded
// time so the client can read the 413 instead of failing with EPIPE/ECONNRESET.
const LINGER_MS = 2_000;
const LINGER_MAX_BYTES = 8 * 1024 * 1024;
const PULL_RESPONSE_MAX = 3 * 1024 * 1024;
const MAX_DELETE_KEYS = 200;
const MAX_TARGET_LENGTH = 2048;
const MIN_ENVELOPE = 1 + 4 + 12 + 16;

export interface Relay {
  server: Server;
  store: Store;
  config: RelayConfig;
  close(): Promise<void>;
}

export function createRelay(partial: Partial<RelayConfig> & { dbPath: string }): Relay {
  const config: RelayConfig = { ...DEFAULT_CONFIG, ...partial };
  const store = new Store(config.dbPath, config);
  const deviceLimiter = new RateLimiter(config.devicePerMinute / 4, config.devicePerMinute / 60_000);
  const ipLimiter = new RateLimiter(config.ipPerMinute / 4, config.ipPerMinute / 60_000);
  const enrollLimiter = new RateLimiter(config.enrollPerHourPerIp, config.enrollPerHourPerIp / 3_600_000);

  const clientIp = (req: IncomingMessage): string => {
    if (config.trustProxy) {
      const forwarded = req.headers['x-forwarded-for'];
      const last = (Array.isArray(forwarded) ? forwarded.join(',') : (forwarded ?? '')).split(',').pop()?.trim();
      if (last) return last.slice(0, 64);
    }
    return req.socket.remoteAddress ?? 'unknown';
  };

  const send = (res: ServerResponse, status: number, body: unknown, extra: Record<string, string> = {}): void => {
    const payload = Buffer.from(JSON.stringify(body));
    res.writeHead(status, {
      'Content-Type': 'application/json',
      'Content-Length': payload.length,
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': "default-src 'none'",
      ...extra,
    });
    res.end(payload);
  };

  const sendBytes = (res: ServerResponse, data: Buffer): void => {
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Length': data.length,
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    res.end(data);
  };

  function readBody(req: IncomingMessage, max: number): Promise<Buffer> {
    return new Promise((resolve, reject) => {
      const declared = req.headers['content-length'];
      if (declared !== undefined) {
        const n = Number(declared);
        if (!Number.isInteger(n) || n < 0) return reject(new HttpError(400, 'bad_length'));
        if (n > max) return reject(new HttpError(413, 'too_large', { Connection: 'close' }));
      }
      const chunks: Buffer[] = [];
      let size = 0;
      let done = false;
      const fail = (error: Error): void => {
        if (done) return;
        done = true;
        reject(error);
      };
      req.on('data', (chunk: Buffer) => {
        size += chunk.length;
        if (size > max) return fail(new HttpError(413, 'too_large', { Connection: 'close' }));
        chunks.push(chunk);
      });
      req.on('end', () => {
        if (done) return;
        done = true;
        resolve(Buffer.concat(chunks));
      });
      req.on('error', fail);
      req.on('aborted', () => fail(new HttpError(400, 'aborted')));
    });
  }

  function header(req: IncomingMessage, name: string): string | undefined {
    const v = req.headers[name];
    return typeof v === 'string' ? v : undefined;
  }

  /** Verifies the signature and replay protection. [publicKeyOverride] is used only by enrollment. */
  function authenticate(req: IncomingMessage, body: Buffer, now: number, enrolling?: { id: string; key: Buffer }): DeviceRow | { id: string } {
    const deviceId = enrolling?.id ?? header(req, 'x-wc-device');
    const time = header(req, 'x-wc-time');
    const nonce = header(req, 'x-wc-nonce');
    const sig = header(req, 'x-wc-sig');
    if (!deviceId || !DEVICE_PATTERN.test(deviceId) || !time || !/^\d{1,15}$/.test(time) || !nonce || !sig) {
      throw new HttpError(401, 'unauthorized');
    }
    if (Math.abs(now - Number(time)) > config.clockSkewMs) throw new HttpError(401, 'unauthorized');
    const nonceBytes = b64uDecode(nonce, undefined, 64);
    const sigBytes = b64uDecode(sig, 64, 100);
    if (!nonceBytes || nonceBytes.length < 12 || nonceBytes.length > 32 || !sigBytes) throw new HttpError(401, 'unauthorized');

    let key: Buffer;
    let device: DeviceRow | undefined;
    if (enrolling) {
      key = enrolling.key;
    } else {
      device = store.getDevice(deviceId);
      if (!device || device.revokedAt !== null) throw new HttpError(401, 'unauthorized');
      key = device.publicKey;
    }
    const message = canonicalRequest(req.method ?? '', req.url ?? '', time, nonce, body);
    if (!verifyEd25519(key, message, sigBytes)) throw new HttpError(401, 'unauthorized');
    // Only a valid signature may consume nonce storage.
    if (!store.useNonce(deviceId, nonce, now + config.nonceTtlMs)) throw new HttpError(401, 'unauthorized');
    return device ?? { id: deviceId };
  }

  const parseJson = (body: Buffer): Record<string, unknown> => {
    let value: unknown;
    try {
      value = JSON.parse(body.toString('utf8'));
    } catch {
      throw new HttpError(400, 'bad_json');
    }
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new HttpError(400, 'bad_json');
    return value as Record<string, unknown>;
  };

  const intParam = (value: string | null, fallback: number, min: number, max: number): number => {
    if (value === null) return fallback;
    if (!/^\d{1,12}$/.test(value)) throw new HttpError(400, 'bad_param');
    const n = Number(value);
    if (n < min || n > max) throw new HttpError(400, 'bad_param');
    return n;
  };

  async function route(req: IncomingMessage, res: ServerResponse, state: { label: string; device?: string }): Promise<void> {
    const now = config.now();
    const method = req.method ?? '';
    const target = req.url ?? '';
    if (target.length > MAX_TARGET_LENGTH || !target.startsWith('/')) throw new HttpError(414, 'bad_target');

    const ipWait = ipLimiter.take(clientIp(req), now);
    if (ipWait > 0) throw new HttpError(429, 'rate_limited', { 'Retry-After': String(Math.ceil(ipWait / 1000)) });

    const url = new URL(target, 'http://relay.invalid');
    const path = url.pathname;

    if (method === 'GET' && path === '/v1/health') {
      state.label = 'health';
      return send(res, 200, { ok: true, v: 1 });
    }

    if (method === 'POST' && path === '/v1/enroll') {
      state.label = 'enroll';
      const wait = enrollLimiter.take(clientIp(req), now);
      if (wait > 0) throw new HttpError(429, 'rate_limited', { 'Retry-After': String(Math.ceil(wait / 1000)) });
      const body = await readBody(req, SMALL_BODY_MAX);
      const json = parseJson(body);
      const token = json['token'];
      const deviceId = json['deviceId'];
      const publicKey = b64uDecode(json['publicKey'], 32);
      const name = json['name'];
      if (typeof token !== 'string' || token.length < 20 || token.length > 100 || typeof deviceId !== 'string' ||
          !publicKey || typeof name !== 'string' || name.length < 1 || name.length > 80) {
        throw new HttpError(400, 'bad_request');
      }
      if (deviceIdFor(publicKey) !== deviceId) throw new HttpError(400, 'bad_request');
      authenticate(req, body, now, { id: deviceId, key: publicKey }); // proof of possession of the key
      try {
        const outcome = store.enroll(token, deviceId, publicKey, name, now);
        return send(res, 200, { ok: true, status: outcome });
      } catch (error) {
        if (error instanceof StoreError && error.code === 'bad_token') throw new HttpError(403, 'bad_token');
        throw mapStore(error);
      }
    }

    const ws = /^\/v1\/ws\/([^/]+)(?:\/(members|epoch|push|pull|entries|blobs)(?:\/([^/]+))?(?:\/([^/]+))?)?$/.exec(path);
    if (!ws) throw new HttpError(404, 'not_found');
    const wsId = ws[1]!;
    const sub = ws[2];
    const arg1 = ws[3];
    const arg2 = ws[4];
    if (!ID_PATTERN.test(wsId)) throw new HttpError(404, 'not_found');

    const maxBody = sub === 'push' ? PUSH_BODY_MAX : sub === 'blobs' && method === 'PUT' ? config.maxBlobPartBytes : SMALL_BODY_MAX;
    const body = method === 'GET' || method === 'DELETE' ? await readBody(req, 0) : await readBody(req, maxBody);
    const caller = authenticate(req, body, now) as DeviceRow;
    state.device = caller.id.slice(0, 8);
    const cost = sub === 'push' ? 4 : sub === 'blobs' ? 3 : 1;
    const deviceWait = deviceLimiter.take(caller.id, now, cost);
    if (deviceWait > 0) throw new HttpError(429, 'rate_limited', { 'Retry-After': String(Math.ceil(deviceWait / 1000)) });

    // Workspace creation is the only route open to a non-member.
    if (method === 'PUT' && sub === undefined) {
      state.label = 'ws.create';
      try {
        return send(res, 200, { ok: true, status: store.createWorkspace(wsId, caller.id, now) });
      } catch (error) {
        throw mapStore(error);
      }
    }
    // Same answer whether the workspace is missing or the caller is not a member.
    if (!store.isMember(wsId, caller.id)) throw new HttpError(403, 'forbidden');

    try {
      if (method === 'GET' && sub === undefined) {
        state.label = 'ws.info';
        return send(res, 200, { ok: true, ...store.workspaceInfo(wsId) });
      }
      if (sub === 'members' && arg1 && arg2 === undefined) {
        if (!DEVICE_PATTERN.test(arg1)) throw new HttpError(400, 'bad_request');
        if (method === 'PUT') {
          state.label = 'ws.member.add';
          store.addMember(wsId, arg1, caller.id, now);
          return send(res, 200, { ok: true });
        }
        if (method === 'DELETE') {
          state.label = 'ws.member.remove';
          store.removeMember(wsId, arg1);
          return send(res, 200, { ok: true });
        }
      }
      if (sub === 'epoch' && method === 'POST' && arg1 === undefined) {
        state.label = 'ws.epoch';
        const epoch = parseJson(body)['epoch'];
        if (!Number.isInteger(epoch) || (epoch as number) < 0 || (epoch as number) > 2_000_000_000) throw new HttpError(400, 'bad_request');
        return send(res, 200, { ok: true, minEpoch: store.raiseMinEpoch(wsId, epoch as number) });
      }
      if (sub === 'push' && method === 'POST' && arg1 === undefined) {
        state.label = 'ws.push';
        const list = parseJson(body)['entries'];
        if (!Array.isArray(list) || list.length < 1 || list.length > config.maxEntriesPerPush) throw new HttpError(400, 'bad_request');
        const entries: Array<{ k: string; epoch: number; blob: Buffer }> = [];
        let total = 0;
        for (const raw of list) {
          if (!raw || typeof raw !== 'object') throw new HttpError(400, 'bad_request');
          const { k, e, b } = raw as Record<string, unknown>;
          const blob = b64uDecode(b, undefined, Math.ceil(config.maxEntryBytes * 1.4));
          if (typeof k !== 'string' || !KEY_PATTERN.test(k) || !Number.isInteger(e) || (e as number) < 0 ||
              (e as number) > 2_000_000_000 || !blob || blob.length < MIN_ENVELOPE || blob.length > config.maxEntryBytes) {
            throw new HttpError(400, 'bad_request');
          }
          total += blob.length;
          if (total > PUSH_BODY_MAX) throw new HttpError(413, 'too_large');
          entries.push({ k, epoch: e as number, blob });
        }
        return send(res, 200, { ok: true, ...store.push(wsId, caller.id, entries, now) });
      }
      if (sub === 'entries' && arg1 === 'delete' && method === 'POST' && arg2 === undefined) {
        state.label = 'ws.entries.delete';
        const keys = parseJson(body)['keys'];
        if (!Array.isArray(keys) || keys.length < 1 || keys.length > MAX_DELETE_KEYS ||
            !keys.every((k) => typeof k === 'string' && KEY_PATTERN.test(k))) {
          throw new HttpError(400, 'bad_request');
        }
        return send(res, 200, { ok: true, deleted: store.deleteEntries(wsId, keys as string[]) });
      }
      if (sub === 'pull' && method === 'GET' && arg1 === undefined) {
        state.label = 'ws.pull';
        const after = intParam(url.searchParams.get('after'), 0, 0, Number.MAX_SAFE_INTEGER);
        const limit = intParam(url.searchParams.get('limit'), 100, 1, 200);
        const result = store.pull(wsId, after, limit, PULL_RESPONSE_MAX);
        return send(res, 200, {
          ok: true,
          head: result.head,
          more: result.more,
          entries: result.entries.map((e) => ({ k: e.k, e: e.epoch, s: e.seq, b: b64uEncode(e.blob) })),
        });
      }
      if (sub === 'blobs' && arg1) {
        if (!KEY_PATTERN.test(arg1)) throw new HttpError(400, 'bad_request');
        if (arg2 === undefined) {
          if (method === 'GET') {
            state.label = 'blob.info';
            return send(res, 200, { ok: true, ...store.blobInfo(wsId, arg1) });
          }
          if (method === 'DELETE') {
            state.label = 'blob.delete';
            store.deleteBlob(wsId, arg1);
            return send(res, 200, { ok: true });
          }
        } else {
          if (!/^\d{1,2}$/.test(arg2) || Number(arg2) >= config.maxBlobParts) throw new HttpError(400, 'bad_request');
          const part = Number(arg2);
          if (method === 'PUT') {
            state.label = 'blob.put';
            if (body.length < MIN_ENVELOPE || body.length > config.maxBlobPartBytes) throw new HttpError(400, 'bad_request');
            store.putBlobPart(wsId, arg1, part, body);
            return send(res, 200, { ok: true });
          }
          if (method === 'GET') {
            state.label = 'blob.get';
            const data = store.getBlobPart(wsId, arg1, part);
            if (!data) throw new HttpError(404, 'not_found');
            return sendBytes(res, data);
          }
        }
      }
    } catch (error) {
      throw mapStore(error);
    }
    throw new HttpError(404, 'not_found');
  }

  function mapStore(error: unknown): unknown {
    if (!(error instanceof StoreError)) return error;
    switch (error.code) {
      case 'forbidden':
        return new HttpError(403, 'forbidden');
      case 'not_found':
        return new HttpError(404, 'not_found');
      case 'quota':
        return new HttpError(413, 'quota');
      case 'epoch_stale':
        return new HttpError(409, 'epoch_stale');
      case 'limit':
        return new HttpError(429, 'limit');
      case 'conflict':
        return new HttpError(409, 'conflict');
      default:
        return new HttpError(400, error.code);
    }
  }

  /** Discards (never buffers) up to LINGER_MAX_BYTES for at most LINGER_MS, then closes. */
  function lingerThenClose(req: IncomingMessage): void {
    const socket = req.socket;
    if (socket.destroyed) return;
    let discarded = 0;
    const timer = setTimeout(() => socket.destroy(), LINGER_MS);
    timer.unref();
    socket.once('close', () => clearTimeout(timer));
    req.removeAllListeners('data');
    req.on('data', (chunk: Buffer) => {
      discarded += chunk.length;
      if (discarded > LINGER_MAX_BYTES) socket.destroy();
    });
    req.on('end', () => socket.destroy());
    req.resume();
  }

  const handler = (req: IncomingMessage, res: ServerResponse): void => {
    const started = config.now();
    const state: { label: string; device?: string } = { label: 'unrouted' };
    route(req, res, state)
      .catch((error: unknown) => {
        if (res.headersSent) {
          res.destroy();
          return;
        }
        if (error instanceof HttpError) {
          // Connection: close is handled here, not by Node: Node would tear the socket
          // down while the client is still uploading, so the client never sees the 413.
          const { Connection: connection, ...headers } = error.headers;
          send(res, error.status, { error: error.code }, headers);
          if (connection === 'close') res.on('finish', () => lingerThenClose(req));
        } else {
          config.log(`internal error in ${state.label}: ${error instanceof Error ? error.name : 'unknown'}`);
          send(res, 500, { error: 'internal' });
        }
      })
      .finally(() => {
        config.log(
          `${req.method} ${state.label} ${res.statusCode} ${config.now() - started}ms${state.device ? ` dev=${state.device}` : ''}`,
        );
      });
  };

  const options = {
    maxHeaderSize: 8192,
    requestTimeout: config.requestTimeoutMs,
    headersTimeout: config.headersTimeoutMs,
    keepAliveTimeout: 5_000,
    connectionsCheckingInterval: Math.max(250, Math.min(5_000, config.headersTimeoutMs / 2)),
  };
  const server = config.tls
    ? createHttpsServer({ ...options, cert: config.tls.cert, key: config.tls.key, minVersion: 'TLSv1.2' }, handler)
    : createServer(options, handler);
  server.maxConnections = config.maxConnections;
  server.on('clientError', (_error, socket) => {
    if (socket.writable) socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
    else socket.destroy();
  });

  // One bounded maintenance pass a minute; unref so it never keeps the process alive.
  const maintenance = setInterval(() => {
    try {
      store.pruneNonces(config.now());
    } catch (error) {
      config.log(`maintenance failed: ${error instanceof Error ? error.name : 'unknown'}`);
    }
  }, 60_000);
  maintenance.unref();

  return {
    server,
    store,
    config,
    close: () =>
      new Promise<void>((resolve) => {
        clearInterval(maintenance);
        server.close(() => {
          store.close();
          resolve();
        });
        server.closeAllConnections();
      }),
  };
}
