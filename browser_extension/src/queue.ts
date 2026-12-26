import type { BridgeClient, CapturePayload } from './protocol.js';
import { BridgeError } from './protocol.js';

/** Storage abstraction: chrome.storage.local in the browser, a Map in tests. */
export interface KeyValueStore {
  get(key: string): Promise<unknown>;
  set(key: string, value: unknown): Promise<void>;
  remove(key: string): Promise<void>;
}

export interface QueuedCapture extends CapturePayload {
  createdAt: string;
  attempts: number;
}

export interface FailedCapture extends QueuedCapture {
  error: string;
}

export const MAX_PENDING = 500;
export const MAX_FAILED = 50;
export const BATCH_SIZE = 25;

const PENDING_KEY = 'queue.pending';
const FAILED_KEY = 'queue.failed';

export interface FlushResult {
  sent: number;
  failed: number;
  remaining: number;
  /** Set when the app could not be reached or rejected our token. */
  stopped?: 'offline' | 'unauthorized';
}

/**
 * Durable outbox. Captures are written here first and removed only after the
 * app confirms them, so nothing is lost if the app is closed or the browser
 * restarts. All operations are serialised so two callers never interleave.
 */
export class CaptureQueue {
  private chain: Promise<unknown> = Promise.resolve();

  constructor(private readonly store: KeyValueStore) {}

  private serial<T>(work: () => Promise<T>): Promise<T> {
    const run = this.chain.then(work, work);
    this.chain = run.catch(() => undefined);
    return run;
  }

  private async readPending(): Promise<QueuedCapture[]> {
    const value = await this.store.get(PENDING_KEY);
    return Array.isArray(value) ? (value as QueuedCapture[]) : [];
  }

  private async readFailed(): Promise<FailedCapture[]> {
    const value = await this.store.get(FAILED_KEY);
    return Array.isArray(value) ? (value as FailedCapture[]) : [];
  }

  enqueue(payload: CapturePayload): Promise<void> {
    return this.serial(async () => {
      const pending = await this.readPending();
      if (pending.some((p) => p.clientId === payload.clientId)) return;
      if (pending.length >= MAX_PENDING) {
        throw new Error('The offline queue is full. Open the app so it can catch up.');
      }
      pending.push({ ...payload, createdAt: new Date().toISOString(), attempts: 0 });
      await this.store.set(PENDING_KEY, pending);
    });
  }

  counts(): Promise<{ pending: number; failed: number }> {
    return this.serial(async () => ({
      pending: (await this.readPending()).length,
      failed: (await this.readFailed()).length,
    }));
  }

  failedItems(): Promise<FailedCapture[]> {
    return this.serial(() => this.readFailed());
  }

  discardFailed(clientId?: string): Promise<void> {
    return this.serial(async () => {
      if (clientId === undefined) {
        await this.store.remove(FAILED_KEY);
        return;
      }
      const failed = (await this.readFailed()).filter((f) => f.clientId !== clientId);
      await this.store.set(FAILED_KEY, failed);
    });
  }

  /** Moves a failed capture back to the outbox so it can be retried after a fix. */
  retryFailed(clientId: string): Promise<void> {
    return this.serial(async () => {
      const failed = await this.readFailed();
      const item = failed.find((f) => f.clientId === clientId);
      if (!item) return;
      const { error: _error, ...rest } = item;
      const pending = await this.readPending();
      pending.push({ ...rest, attempts: 0 });
      await this.store.set(PENDING_KEY, pending);
      await this.store.set(FAILED_KEY, failed.filter((f) => f.clientId !== clientId));
    });
  }

  /** Sends everything pending in batches. Never throws for connectivity problems. */
  flush(client: BridgeClient): Promise<FlushResult> {
    return this.serial(async () => {
      let pending = await this.readPending();
      let sent = 0;
      let failedCount = 0;
      let stopped: FlushResult['stopped'];

      while (pending.length > 0 && !stopped) {
        const batch = pending.slice(0, BATCH_SIZE);
        let results;
        try {
          results = await client.captureBatch(batch);
        } catch (error) {
          if (error instanceof BridgeError && error.kind === 'rejected') {
            // The whole batch was refused (for example it was too large). Treat
            // each item as failed rather than retrying forever.
            const failed = await this.readFailed();
            for (const item of batch) failed.push({ ...item, error: error.message });
            await this.store.set(FAILED_KEY, failed.slice(-MAX_FAILED));
            failedCount += batch.length;
            pending = pending.slice(batch.length);
            await this.store.set(PENDING_KEY, pending);
            continue;
          }
          stopped = error instanceof BridgeError && error.kind === 'unauthorized' ? 'unauthorized' : 'offline';
          pending = pending.map((p) => (batch.includes(p) ? { ...p, attempts: p.attempts + 1 } : p));
          await this.store.set(PENDING_KEY, pending);
          break;
        }

        const byId = new Map(results.map((r) => [r.clientId, r]));
        const failedNow: FailedCapture[] = [];
        const keep: QueuedCapture[] = [];
        for (const item of batch) {
          const result = byId.get(item.clientId);
          if (result?.ok) {
            sent++;
          } else if (result) {
            failedNow.push({ ...item, error: result.error ?? 'Rejected by the app.' });
          } else {
            keep.push({ ...item, attempts: item.attempts + 1 }); // no verdict: retry later
          }
        }
        if (failedNow.length > 0) {
          const failed = await this.readFailed();
          await this.store.set(FAILED_KEY, [...failed, ...failedNow].slice(-MAX_FAILED));
          failedCount += failedNow.length;
        }
        pending = [...keep, ...pending.slice(batch.length)];
        await this.store.set(PENDING_KEY, pending);
        if (keep.length === batch.length) break; // made no progress; avoid spinning
      }

      const result: FlushResult = { sent, failed: failedCount, remaining: pending.length };
      if (stopped) result.stopped = stopped;
      return result;
    });
  }
}
