import type { Reply, Request } from './messages.js';

/** Sends a request to the background worker and returns its reply. */
export async function send(request: Request): Promise<Reply> {
  try {
    const reply = (await chrome.runtime.sendMessage(request)) as Reply | undefined;
    return reply ?? { ok: false, error: 'The extension is starting. Try again.' };
  } catch (error) {
    return { ok: false, error: error instanceof Error ? error.message : 'Could not reach the extension.' };
  }
}

export function el<T extends HTMLElement>(id: string): T {
  const node = document.getElementById(id);
  if (!node) throw new Error(`Missing element #${id}`);
  return node as T;
}

export function setStatus(node: HTMLElement, text: string, kind: 'ok' | 'error' | 'info' = 'info'): void {
  node.textContent = text;
  node.className = `status ${kind}`;
}
