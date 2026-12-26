import type { FailedCapture } from './queue.js';
import type { ExtensionState } from './service.js';
import { el, send, setStatus } from './ui.js';

function describe(state: ExtensionState): string {
  if (!state.paired) return 'Not paired.';
  const parts = [state.needsPairing ? 'The app rejected this extension. Pair again.' : 'Paired.'];
  parts.push(`${state.pending} waiting, ${state.failed} failed.`);
  if (state.lastSync) parts.push(`Last contact ${new Date(state.lastSync).toLocaleString()}.`);
  if (state.lastError) parts.push(state.lastError);
  return parts.join(' ');
}

function renderFailed(items: FailedCapture[]): void {
  const list = el('failed');
  list.replaceChildren();
  el('failed-section').hidden = items.length === 0;
  for (const item of items) {
    const li = document.createElement('li');
    const text = document.createElement('span');
    text.textContent = `${item.title} — ${item.error}`;
    const retry = Object.assign(document.createElement('button'), { type: 'button', textContent: 'Retry' });
    const drop = Object.assign(document.createElement('button'), { type: 'button', textContent: 'Discard' });
    retry.addEventListener('click', () => void send({ type: 'retryFailed', clientId: item.clientId }).then(refresh));
    drop.addEventListener('click', () => void send({ type: 'discardFailed', clientId: item.clientId }).then(refresh));
    li.append(text, ' ', retry, ' ', drop);
    list.append(li);
  }
}

async function refresh(): Promise<void> {
  const reply = await send({ type: 'failed' });
  if (!reply.ok) {
    setStatus(el('state'), reply.error, 'error');
    return;
  }
  setStatus(el('state'), describe(reply.state), reply.state.needsPairing ? 'error' : 'info');
  renderFailed(reply.failed ?? []);
  el('pair-section').hidden = reply.state.paired && !reply.state.needsPairing;
  el('forget').hidden = !reply.state.paired;
}

el<HTMLFormElement>('pair-form').addEventListener('submit', (event) => {
  event.preventDefault();
  const status = el('pair-status');
  setStatus(status, 'Pairing…', 'info');
  void (async () => {
    const reply = await send({
      type: 'pair',
      code: el<HTMLInputElement>('code').value,
      name: el<HTMLInputElement>('name').value.trim() || 'Browser extension',
    });
    if (reply.ok) {
      el<HTMLInputElement>('code').value = '';
      setStatus(status, 'Paired. You can close this page.', 'ok');
      await send({ type: 'flush' });
    } else {
      setStatus(status, reply.error, 'error');
    }
    await refresh();
  })();
});

el('flush').addEventListener('click', () => void send({ type: 'flush' }).then(refresh));
el('forget').addEventListener('click', () => {
  if (confirm('Forget the pairing on this browser? Queued captures stay. Also revoke it in the app under Settings → Browser extension.')) {
    void send({ type: 'forget' }).then(refresh);
  }
});

el<HTMLInputElement>('name').value = `${navigator.userAgent.includes('Firefox') ? 'Firefox' : navigator.userAgent.includes('Edg/') ? 'Edge' : 'Chrome'} extension`;
void refresh();
