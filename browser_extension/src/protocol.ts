// Client for the loopback HTTP bridge the desktop app exposes at 127.0.0.1.
// The app is the only server; it accepts requests from extension origins that
// present a bearer token obtained with a one-time pairing code.

export const BASE_PORT = 47821;
export const PORT_SPAN = 10;
export const APP_ID = 'workday-continuity';

export type CaptureKind = 'bookmark' | 'note' | 'task' | 'idea' | 'reminder' | 'auto';

export interface CapturePayload {
  /** Stable per capture; the app derives the item id from it, so retries never duplicate. */
  clientId: string;
  kind: CaptureKind;
  title: string;
  body: string;
  url?: string;
  category?: string;
  tags?: string[];
  parentId?: string;
  /** For kind 'auto': free text the app parses into a task, note, grocery list and so on. */
  text?: string;
  /** The text came from dictation; the app keeps it verbatim in the item body. */
  spoken?: boolean;
}

export interface ProjectRef {
  id: string;
  title: string;
}

export interface Meta {
  workspace: string;
  categories: string[];
  projects: ProjectRef[];
}

export interface BatchResult {
  ok: boolean;
  clientId: string | null;
  error?: string;
  duplicate?: boolean;
}

export interface FetchInit {
  method?: string;
  headers?: Record<string, string>;
  body?: string;
  signal?: AbortSignal;
}

export interface FetchResponse {
  status: number;
  json(): Promise<unknown>;
}

export type FetchLike = (url: string, init?: FetchInit) => Promise<FetchResponse>;

export type BridgeErrorKind =
  /** The app is closed, the bridge is off, or the port could not be found. */
  | 'offline'
  /** The token was rejected: the extension must be paired again. */
  | 'unauthorized'
  /** The app understood the request and refused it (bad code, bad data). */
  | 'rejected';

export class BridgeError extends Error {
  constructor(
    readonly kind: BridgeErrorKind,
    message: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = 'BridgeError';
  }
}

export interface BridgeOptions {
  token?: string;
  /** Port that worked last time; tried first. */
  port?: number;
  timeoutMs?: number;
}

export class BridgeClient {
  private port: number | undefined;
  private readonly token: string | undefined;
  private readonly timeoutMs: number;

  constructor(
    private readonly fetchFn: FetchLike,
    options: BridgeOptions = {},
  ) {
    this.port = options.port;
    this.token = options.token;
    this.timeoutMs = options.timeoutMs ?? 2500;
  }

  get currentPort(): number | undefined {
    return this.port;
  }

  private async request(
    port: number,
    method: string,
    path: string,
    body?: unknown,
    authorised = true,
  ): Promise<{ status: number; data: Record<string, unknown> }> {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const headers: Record<string, string> = {};
      if (body !== undefined) headers['Content-Type'] = 'application/json';
      if (authorised && this.token) headers['Authorization'] = `Bearer ${this.token}`;
      const response = await this.fetchFn(`http://127.0.0.1:${port}${path}`, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: controller.signal,
      });
      let data: Record<string, unknown> = {};
      try {
        const parsed = await response.json();
        if (parsed && typeof parsed === 'object') data = parsed as Record<string, unknown>;
      } catch {
        // Non-JSON body: leave data empty.
      }
      return { status: response.status, data };
    } finally {
      clearTimeout(timer);
    }
  }

  /** Finds the port the app is listening on, checking it really is our app. */
  async findPort(): Promise<number> {
    const candidates: number[] = [];
    if (this.port !== undefined) candidates.push(this.port);
    for (let i = 0; i < PORT_SPAN; i++) {
      const port = BASE_PORT + i;
      if (!candidates.includes(port)) candidates.push(port);
    }
    for (const port of candidates) {
      try {
        const { status, data } = await this.request(port, 'GET', '/v1/ping', undefined, false);
        if (status === 200 && data['app'] === APP_ID) {
          this.port = port;
          return port;
        }
      } catch {
        // Closed port, timeout or something that is not our app: try the next.
      }
    }
    throw new BridgeError('offline', 'The Kept app is not reachable. Open it and turn on the browser bridge.');
  }

  private async call(method: string, path: string, body?: unknown, authorised = true) {
    let port = this.port ?? (await this.findPort());
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        const result = await this.request(port, method, path, body, authorised);
        return this.interpret(result.status, result.data);
      } catch (error) {
        if (error instanceof BridgeError) throw error;
        // The app may have restarted on another port: rediscover once.
        if (attempt === 0) {
          this.port = undefined;
          port = await this.findPort();
          continue;
        }
        throw new BridgeError('offline', 'Lost connection to the app.');
      }
    }
    throw new BridgeError('offline', 'Lost connection to the app.');
  }

  private interpret(status: number, data: Record<string, unknown>): Record<string, unknown> {
    if (status >= 200 && status < 300) return data;
    const code = typeof data['error'] === 'string' ? (data['error'] as string) : `http_${status}`;
    if (status === 401) throw new BridgeError('unauthorized', 'The app no longer trusts this extension. Pair it again.', status);
    if (status === 421 || status >= 500) throw new BridgeError('offline', `The app could not handle the request (${code}).`, status);
    throw new BridgeError('rejected', describeError(code), status);
  }

  async pair(code: string, name: string): Promise<{ token: string; clientId: string; port: number }> {
    const digits = code.replace(/\D/g, '');
    if (digits.length !== 8) throw new BridgeError('rejected', 'The pairing code has 8 digits.');
    const data = await this.call('POST', '/v1/pair', { code: digits, name }, false);
    const token = data['token'];
    const clientId = data['clientId'];
    if (typeof token !== 'string' || typeof clientId !== 'string') {
      throw new BridgeError('rejected', 'Unexpected reply from the app.');
    }
    return { token, clientId, port: this.port ?? BASE_PORT };
  }

  async meta(): Promise<Meta> {
    const data = await this.call('GET', '/v1/meta');
    const categories = Array.isArray(data['categories']) ? data['categories'].filter((c): c is string => typeof c === 'string') : [];
    const projects: ProjectRef[] = [];
    if (Array.isArray(data['projects'])) {
      for (const p of data['projects']) {
        if (p && typeof p === 'object') {
          const { id, title } = p as Record<string, unknown>;
          if (typeof id === 'string' && typeof title === 'string') projects.push({ id, title });
        }
      }
    }
    return { workspace: typeof data['workspace'] === 'string' ? data['workspace'] : '', categories, projects };
  }

  async captureBatch(items: CapturePayload[]): Promise<BatchResult[]> {
    const data = await this.call('POST', '/v1/capture/batch', { items });
    const results = data['results'];
    if (!Array.isArray(results)) throw new BridgeError('rejected', 'Unexpected reply from the app.');
    return results.map((r): BatchResult => {
      const o = (r && typeof r === 'object' ? r : {}) as Record<string, unknown>;
      return {
        ok: o['ok'] === true,
        clientId: typeof o['clientId'] === 'string' ? o['clientId'] : null,
        error: typeof o['error'] === 'string' ? o['error'] : undefined,
        duplicate: o['duplicate'] === true,
      };
    });
  }
}

function describeError(code: string): string {
  switch (code) {
    case 'wrong_code':
      return 'That code is not right.';
    case 'no_active_code':
      return 'No pairing code is active. Generate a new one in the app (Settings → Browser extension).';
    case 'too_many_attempts':
      return 'Too many wrong attempts. Generate a new code in the app.';
    case 'slow_down':
      return 'Too many tries at once. Wait a second and try again.';
    case 'busy':
      return 'The app is busy. Try again in a moment.';
    case 'origin_not_allowed':
      return 'The app refused this browser origin.';
    default:
      return `The app refused the request (${code}).`;
  }
}
