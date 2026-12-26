import { createHash } from 'node:crypto';
import type { FetchInit, FetchLike, FetchResponse } from '../src/protocol.js';

/**
 * In-memory stand-in for the Dart ExtensionBridge. It mirrors the real
 * server's rules (host, token, one-time code, idempotent ids, kind whitelist)
 * so the client is tested against the same contract.
 */
export class FakeBridge {
  port = 47821;
  online = true;
  /** Ports that answer; other ports refuse the connection. */
  listening = true;
  code: string | undefined;
  codeAttempts = 0;
  tokens = new Map<string, string>();
  revoked = new Set<string>();
  items = new Map<string, Record<string, unknown>>();
  requests: Array<{ method: string; path: string; auth?: string }> = [];
  failNextWith: number | undefined;
  readonly categories = ['Work', 'Knowledge/Bookmarks'];
  readonly projects = [{ id: 'p1', title: 'Construction project' }];

  createCode(code = '12345678'): string {
    this.code = code;
    this.codeAttempts = 0;
    return code;
  }

  readonly fetch: FetchLike = async (url: string, init?: FetchInit): Promise<FetchResponse> => {
    const u = new URL(url);
    if (!this.online || !this.listening || Number(u.port) !== this.port) {
      throw new TypeError('connection refused');
    }
    const method = init?.method ?? 'GET';
    const auth = init?.headers?.['Authorization'];
    this.requests.push({ method, path: u.pathname, auth });
    if (this.failNextWith !== undefined) {
      const status = this.failNextWith;
      this.failNextWith = undefined;
      return reply(status, { error: 'boom' });
    }
    const body = init?.body ? (JSON.parse(init.body) as Record<string, unknown>) : {};

    if (method === 'GET' && u.pathname === '/v1/ping') return reply(200, { app: 'workday-continuity', v: 1 });
    if (method === 'POST' && u.pathname === '/v1/pair') {
      if (!this.code) return reply(403, { error: 'no_active_code' });
      this.codeAttempts++;
      if (this.codeAttempts > 5) {
        this.code = undefined;
        return reply(429, { error: 'too_many_attempts' });
      }
      if (body['code'] !== this.code) return reply(403, { error: 'wrong_code' });
      this.code = undefined;
      const token = `tok-${this.tokens.size + 1}`;
      const clientId = `client-${this.tokens.size + 1}`;
      this.tokens.set(token, clientId);
      return reply(200, { ok: true, token, clientId });
    }

    const token = auth?.startsWith('Bearer ') ? auth.slice(7) : undefined;
    const client = token ? this.tokens.get(token) : undefined;
    if (!client || this.revoked.has(client)) return reply(401, { error: 'unauthorized' });

    if (method === 'GET' && u.pathname === '/v1/meta') {
      return reply(200, { ok: true, workspace: 'Personal', categories: this.categories, projects: this.projects });
    }
    if (method === 'POST' && u.pathname === '/v1/capture/batch') {
      const items = body['items'];
      if (!Array.isArray(items) || items.length > 50) return reply(400, { error: 'invalid_batch' });
      return reply(200, { ok: true, results: items.map((i) => this.capture(i as Record<string, unknown>)) });
    }
    return reply(404, { error: 'not_found' });
  };

  private capture(body: Record<string, unknown>): Record<string, unknown> {
    const clientId = body['clientId'];
    if (typeof clientId !== 'string' || !clientId) return { ok: false, clientId: null, error: 'clientId is required' };
    if (!['bookmark', 'note', 'task', 'idea', 'reminder', 'auto'].includes(String(body['kind']))) {
      return { ok: false, clientId, error: 'unsupported kind' };
    }
    if (body['kind'] === 'auto' && (typeof body['text'] !== 'string' || !body['text'].trim() || body['text'].length > 4000)) {
      return { ok: false, clientId, error: 'text is required' };
    }
    const id = 'x-' + createHash('sha256').update(`ext:${clientId}`).digest('hex').slice(0, 40);
    if (this.items.has(id)) return { ok: true, clientId, id, duplicate: true };
    this.items.set(id, body);
    return { ok: true, clientId, id, duplicate: false };
  }
}

function reply(status: number, data: unknown): FetchResponse {
  return { status, json: async () => data };
}

/** Map-backed KeyValueStore with structured-clone semantics like chrome.storage. */
export class MemoryStore {
  readonly data = new Map<string, unknown>();
  async get(key: string): Promise<unknown> {
    const v = this.data.get(key);
    return v === undefined ? undefined : structuredClone(v);
  }
  async set(key: string, value: unknown): Promise<void> {
    this.data.set(key, structuredClone(value));
  }
  async remove(key: string): Promise<void> {
    this.data.delete(key);
  }
}
