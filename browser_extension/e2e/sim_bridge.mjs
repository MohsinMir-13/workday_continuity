// A Node stand-in for lib/bridge/extension_bridge.dart. It applies the same
// rules (loopback Host check, extension-only Origin, CORS preflight answers,
// one-time pairing code with 5 attempts, bearer tokens, idempotent ids, kind
// whitelist, batch cap) so the real extension can be run against it in a real
// browser. It validates the EXTENSION; it does not test the Dart server.
import { createHash, randomBytes } from 'node:crypto';
import { createServer } from 'node:http';

const EXT_ORIGIN = /^(chrome|moz|safari-web)-extension:\/\//;

export class SimBridge {
  constructor(port = 47821) {
    this.port = port;
    this.code = undefined;
    this.attempts = 0;
    this.tokens = new Map();
    this.items = new Map();
    this.log = [];
    this.server = undefined;
  }

  createCode(code = '12345678') {
    this.code = code;
    this.attempts = 0;
    return code;
  }

  revokeAll() {
    this.tokens.clear();
  }

  start() {
    this.server = createServer((req, res) => void this.handle(req, res));
    return new Promise((resolve, reject) => {
      this.server.once('error', reject);
      this.server.listen(this.port, '127.0.0.1', resolve);
    });
  }

  stop() {
    return new Promise((resolve) => {
      if (!this.server) return resolve();
      this.server.close(() => resolve());
      this.server.closeAllConnections();
      this.server = undefined;
    });
  }

  json(res, status, body, origin) {
    const data = JSON.stringify(body);
    const headers = { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' };
    if (origin) Object.assign(headers, cors(origin));
    res.writeHead(status, headers);
    res.end(data);
  }

  async handle(req, res) {
    const origin = req.headers.origin;
    const host = req.headers.host ?? '';
    const url = new URL(req.url ?? '/', 'http://x');
    this.log.push({ method: req.method, path: url.pathname, origin, auth: Boolean(req.headers.authorization) });

    if (host !== `127.0.0.1:${this.port}` && host !== `localhost:${this.port}`) return this.json(res, 421, { error: 'bad_host' });
    if (origin !== undefined && !EXT_ORIGIN.test(origin)) return this.json(res, 403, { error: 'origin_not_allowed' });
    if (req.method === 'OPTIONS') {
      res.writeHead(204, cors(origin ?? ''));
      return res.end();
    }
    if (req.method === 'GET' && url.pathname === '/v1/ping') return this.json(res, 200, { app: 'workday-continuity', v: 1 }, origin);

    const body = await readJson(req);
    if (req.method === 'POST' && url.pathname === '/v1/pair') {
      if (origin === undefined) return this.json(res, 403, { error: 'origin_not_allowed' }, origin);
      if (!this.code) return this.json(res, 403, { error: 'no_active_code' }, origin);
      if (++this.attempts > 5) { this.code = undefined; return this.json(res, 429, { error: 'too_many_attempts' }, origin); }
      if (body.code !== this.code) return this.json(res, 403, { error: 'wrong_code' }, origin);
      this.code = undefined;
      const token = randomBytes(32).toString('base64url');
      const clientId = `client-${this.tokens.size + 1}`;
      this.tokens.set(token, clientId);
      return this.json(res, 200, { ok: true, token, clientId }, origin);
    }

    const auth = req.headers.authorization;
    const token = auth?.startsWith('Bearer ') ? auth.slice(7) : undefined;
    if (!token || !this.tokens.has(token)) return this.json(res, 401, { error: 'unauthorized' }, origin);

    if (req.method === 'GET' && url.pathname === '/v1/meta') {
      return this.json(res, 200, { ok: true, workspace: 'Personal', categories: ['Work', 'Knowledge/Bookmarks'], projects: [{ id: 'p1', title: 'Construction' }] }, origin);
    }
    if (req.method === 'POST' && url.pathname === '/v1/capture/batch') {
      if (!Array.isArray(body.items) || body.items.length > 50) return this.json(res, 400, { error: 'invalid_batch' }, origin);
      return this.json(res, 200, { ok: true, results: body.items.map((i) => this.capture(i)) }, origin);
    }
    if (req.method === 'POST' && url.pathname === '/v1/capture') return this.json(res, 200, this.capture(body), origin);
    return this.json(res, 404, { error: 'not_found' }, origin);
  }

  capture(body) {
    const clientId = body.clientId;
    if (typeof clientId !== 'string' || !clientId) return { ok: false, clientId: null, error: 'clientId is required' };
    if (!['bookmark', 'note', 'task', 'idea', 'reminder', 'auto'].includes(body.kind)) return { ok: false, clientId, error: 'unsupported kind' };
    if (body.kind === 'auto' && (typeof body.text !== 'string' || !body.text.trim() || body.text.length > 4000)) return { ok: false, clientId, error: 'text is required' };
    const id = 'x-' + createHash('sha256').update(`ext:${clientId}`).digest('hex').slice(0, 40);
    if (this.items.has(id)) return { ok: true, clientId, id, duplicate: true };
    this.items.set(id, body);
    return { ok: true, clientId, id, duplicate: false };
  }
}

function cors(origin) {
  return {
    'Access-Control-Allow-Origin': origin,
    Vary: 'Origin',
    'Access-Control-Allow-Headers': 'Authorization, Content-Type',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Access-Control-Max-Age': '600',
  };
}

async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > 256 * 1024) return {};
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'); } catch { return {}; }
}
