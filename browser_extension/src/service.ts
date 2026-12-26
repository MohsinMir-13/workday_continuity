import { buildAutoPayload, buildPayload, type CaptureInput } from './capture.js';
import { BridgeClient, BridgeError, type CapturePayload, type FetchLike, type Meta } from './protocol.js';
import { CaptureQueue, type FailedCapture, type FlushResult, type KeyValueStore } from './queue.js';

export interface Settings {
  token?: string;
  clientId?: string;
  port?: number;
}

export interface ExtensionState {
  paired: boolean;
  pending: number;
  failed: number;
  /** True once the app has rejected our token; the user must pair again. */
  needsPairing: boolean;
  lastSync?: string;
  lastError?: string;
}

export interface CaptureOutcome {
  /** The capture is stored (always true unless storage itself failed). */
  queued: boolean;
  /** The app confirmed it. */
  delivered: boolean;
  state: ExtensionState;
}

const SETTINGS_KEY = 'settings';
const META_KEY = 'meta';
const STATUS_KEY = 'status';

interface Status {
  needsPairing?: boolean;
  lastSync?: string;
  lastError?: string;
}

/**
 * All extension behaviour that is not DOM or browser-API glue. The background
 * worker owns one instance; popup and options talk to it through messages.
 */
export class ExtensionService {
  readonly queue: CaptureQueue;

  constructor(
    private readonly store: KeyValueStore,
    private readonly fetchFn: FetchLike,
  ) {
    this.queue = new CaptureQueue(store);
  }

  private async settings(): Promise<Settings> {
    const value = await this.store.get(SETTINGS_KEY);
    return value && typeof value === 'object' ? (value as Settings) : {};
  }

  private async status(): Promise<Status> {
    const value = await this.store.get(STATUS_KEY);
    return value && typeof value === 'object' ? (value as Status) : {};
  }

  private async setStatus(patch: Status): Promise<void> {
    await this.store.set(STATUS_KEY, { ...(await this.status()), ...patch });
  }

  private async client(requireToken = true): Promise<BridgeClient> {
    const s = await this.settings();
    if (requireToken && !s.token) throw new BridgeError('unauthorized', 'Pair this extension with the app first.');
    return new BridgeClient(this.fetchFn, { token: s.token, port: s.port });
  }

  async state(): Promise<ExtensionState> {
    const [s, status, counts] = await Promise.all([this.settings(), this.status(), this.queue.counts()]);
    return {
      paired: Boolean(s.token),
      pending: counts.pending,
      failed: counts.failed,
      needsPairing: Boolean(status.needsPairing),
      lastSync: status.lastSync,
      lastError: status.lastError,
    };
  }

  async pair(code: string, deviceName: string): Promise<ExtensionState> {
    const client = await this.client(false);
    const result = await client.pair(code, deviceName);
    await this.store.set(SETTINGS_KEY, { token: result.token, clientId: result.clientId, port: result.port });
    await this.store.set(STATUS_KEY, { lastSync: new Date().toISOString() });
    await this.store.remove(META_KEY);
    return this.state();
  }

  /** Forgets the token locally. The app still lists the client until it is revoked there. */
  async forget(): Promise<ExtensionState> {
    await this.store.remove(SETTINGS_KEY);
    await this.store.remove(STATUS_KEY);
    await this.store.remove(META_KEY);
    return this.state();
  }

  async flush(): Promise<FlushResult | undefined> {
    const s = await this.settings();
    if (!s.token) return undefined;
    const client = await this.client();
    const result = await this.queue.flush(client);
    if (client.currentPort !== undefined && client.currentPort !== s.port) {
      await this.store.set(SETTINGS_KEY, { ...s, port: client.currentPort });
    }
    if (result.stopped === 'unauthorized') {
      await this.setStatus({ needsPairing: true, lastError: 'The app no longer trusts this extension.' });
    } else if (result.stopped === 'offline') {
      await this.setStatus({ lastError: 'The app is not reachable. Captures are queued.' });
    } else {
      const patch: Status = { needsPairing: false, lastError: undefined };
      if (result.sent > 0 || result.remaining === 0) patch.lastSync = new Date().toISOString();
      await this.setStatus(patch);
    }
    return result;
  }

  async capture(input: CaptureInput): Promise<CaptureOutcome> {
    return this.submit(buildPayload(input));
  }

  /** Free text or dictation: the app decides what it is. */
  async captureText(text: string, spoken: boolean): Promise<CaptureOutcome> {
    return this.submit(buildAutoPayload(text, spoken));
  }

  private async submit(payload: CapturePayload): Promise<CaptureOutcome> {
    await this.queue.enqueue(payload); // durable first
    let delivered = false;
    try {
      await this.flush();
      const failed = await this.queue.failedItems();
      const counts = await this.queue.counts();
      delivered = counts.pending === 0 && !failed.some((f) => f.clientId === payload.clientId);
    } catch {
      delivered = false;
    }
    return { queued: true, delivered, state: await this.state() };
  }

  /** Categories and projects, cached so the popup works offline with the last known lists. */
  async meta(): Promise<{ meta: Meta | undefined; fresh: boolean }> {
    const cached = await this.store.get(META_KEY);
    const s = await this.settings();
    if (s.token) {
      try {
        const meta = await (await this.client()).meta();
        await this.store.set(META_KEY, meta);
        return { meta, fresh: true };
      } catch (error) {
        if (error instanceof BridgeError && error.kind === 'unauthorized') {
          await this.setStatus({ needsPairing: true });
        }
      }
    }
    return { meta: cached && typeof cached === 'object' ? (cached as Meta) : undefined, fresh: false };
  }

  failedItems(): Promise<FailedCapture[]> {
    return this.queue.failedItems();
  }
}
