import type { CaptureInput } from './capture.js';
import type { Meta } from './protocol.js';
import { BridgeError } from './protocol.js';
import type { FailedCapture } from './queue.js';
import type { CaptureOutcome, ExtensionService, ExtensionState } from './service.js';

export type Request =
  | { type: 'state' }
  | { type: 'capture'; input: CaptureInput }
  | { type: 'captureText'; text: string; spoken: boolean }
  | { type: 'meta' }
  | { type: 'pair'; code: string; name: string }
  | { type: 'forget' }
  | { type: 'flush' }
  | { type: 'failed' }
  | { type: 'discardFailed'; clientId?: string }
  | { type: 'retryFailed'; clientId: string };

export type Reply =
  | { ok: true; state: ExtensionState; outcome?: CaptureOutcome; meta?: { meta: Meta | undefined; fresh: boolean }; failed?: FailedCapture[] }
  | { ok: false; error: string; kind?: string };

function isRequest(value: unknown): value is Request {
  if (!value || typeof value !== 'object') return false;
  const v = value as Record<string, unknown>;
  switch (v['type']) {
    case 'state':
    case 'meta':
    case 'forget':
    case 'flush':
    case 'failed':
      return true;
    case 'capture':
      return typeof v['input'] === 'object' && v['input'] !== null;
    case 'captureText':
      return typeof v['text'] === 'string' && typeof v['spoken'] === 'boolean';
    case 'pair':
      return typeof v['code'] === 'string' && typeof v['name'] === 'string';
    case 'discardFailed':
      return v['clientId'] === undefined || typeof v['clientId'] === 'string';
    case 'retryFailed':
      return typeof v['clientId'] === 'string';
    default:
      return false;
  }
}

/** Runs one popup/options request against the service. Never throws. */
export async function handleMessage(service: ExtensionService, message: unknown): Promise<Reply> {
  if (!isRequest(message)) return { ok: false, error: 'Unknown request.' };
  try {
    switch (message.type) {
      case 'state':
        return { ok: true, state: await service.state() };
      case 'capture': {
        const input = message.input;
        if (typeof input.title !== 'string' || typeof input.preset !== 'string') {
          return { ok: false, error: 'Invalid capture.' };
        }
        const outcome = await service.capture(input);
        return { ok: true, state: outcome.state, outcome };
      }
      case 'captureText': {
        const outcome = await service.captureText(message.text, message.spoken);
        return { ok: true, state: outcome.state, outcome };
      }
      case 'meta': {
        const meta = await service.meta();
        return { ok: true, state: await service.state(), meta };
      }
      case 'pair':
        return { ok: true, state: await service.pair(message.code, message.name) };
      case 'forget':
        return { ok: true, state: await service.forget() };
      case 'flush':
        await service.flush();
        return { ok: true, state: await service.state() };
      case 'failed':
        return { ok: true, state: await service.state(), failed: await service.failedItems() };
      case 'discardFailed':
        await service.queue.discardFailed(message.clientId);
        return { ok: true, state: await service.state(), failed: await service.failedItems() };
      case 'retryFailed':
        await service.queue.retryFailed(message.clientId);
        await service.flush().catch(() => undefined);
        return { ok: true, state: await service.state(), failed: await service.failedItems() };
    }
  } catch (error) {
    if (error instanceof BridgeError) return { ok: false, error: error.message, kind: error.kind };
    return { ok: false, error: error instanceof Error ? error.message : 'Something went wrong.' };
  }
}
