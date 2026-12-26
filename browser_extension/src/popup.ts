import { PRESETS, cleanUrl, type PresetId } from './capture.js';
import type { Meta } from './protocol.js';
import { el, send, setStatus } from './ui.js';

interface PageInfo {
  title: string;
  url: string;
  selection: string;
}

async function readPage(): Promise<PageInfo> {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const info: PageInfo = { title: tab?.title ?? '', url: tab?.url ?? '', selection: '' };
  if (tab?.id !== undefined && cleanUrl(tab.url)) {
    try {
      const [injection] = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: () => String(window.getSelection() ?? ''),
      });
      if (typeof injection?.result === 'string') info.selection = injection.result.slice(0, 20000);
    } catch {
      // Restricted pages (store, PDF viewer, about:) cannot be read: skip the selection.
    }
  }
  return info;
}

function fillMeta(meta: Meta | undefined): void {
  const categories = el<HTMLDataListElement>('categories');
  categories.replaceChildren(
    ...(meta?.categories ?? []).map((c) => Object.assign(document.createElement('option'), { value: c })),
  );
  const project = el<HTMLSelectElement>('project');
  project.replaceChildren(
    Object.assign(document.createElement('option'), { value: '', textContent: 'No project' }),
    ...(meta?.projects ?? []).map((p) =>
      Object.assign(document.createElement('option'), { value: p.id, textContent: p.title }),
    ),
  );
}

async function main(): Promise<void> {
  const status = el('status');
  const save = el<HTMLButtonElement>('save');
  const form = el<HTMLFormElement>('form');
  const presetBox = el('presets');
  const category = el<HTMLInputElement>('category');

  const page = await readPage();
  el<HTMLInputElement>('title').value = page.title;
  el('url').textContent = cleanUrl(page.url) ?? 'This page cannot be saved as a link.';
  el<HTMLTextAreaElement>('selection').value = page.selection;
  el('selection-row').hidden = page.selection.length === 0;

  let preset: PresetId = 'bookmark';
  for (const p of PRESETS) {
    const label = document.createElement('label');
    const radio = Object.assign(document.createElement('input'), { type: 'radio', name: 'preset', value: p.id, checked: p.id === preset });
    radio.addEventListener('change', () => {
      preset = p.id;
      category.placeholder = p.category;
    });
    label.append(radio, ' ', p.label);
    presetBox.append(label);
  }
  category.placeholder = PRESETS[0]!.category;

  const first = await send({ type: 'state' });
  if (first.ok && !first.state.paired) {
    setStatus(status, 'Not paired yet. Open the extension options and enter the code from the app.', 'error');
    save.disabled = true;
    el('open-options').hidden = false;
  } else if (first.ok && first.state.needsPairing) {
    setStatus(status, 'The app no longer trusts this extension. Pair it again in the options.', 'error');
    el('open-options').hidden = false;
  } else if (first.ok && first.state.pending > 0) {
    setStatus(status, `${first.state.pending} capture(s) waiting for the app.`, 'info');
  }
  el('open-options').addEventListener('click', () => void chrome.runtime.openOptionsPage());
  el('dictate').addEventListener('click', () => {
    void chrome.tabs.create({ url: chrome.runtime.getURL('voice.html') });
    window.close();
  });

  const metaReply = await send({ type: 'meta' });
  if (metaReply.ok) fillMeta(metaReply.meta?.meta);

  form.addEventListener('submit', (event) => {
    event.preventDefault();
    save.disabled = true;
    setStatus(status, 'Saving…', 'info');
    void (async () => {
      const includeSelection = el<HTMLInputElement>('include-selection').checked;
      const reply = await send({
        type: 'capture',
        input: {
          preset,
          title: el<HTMLInputElement>('title').value,
          note: el<HTMLTextAreaElement>('note').value,
          selection: includeSelection ? el<HTMLTextAreaElement>('selection').value : '',
          url: page.url,
          category: category.value,
          tags: el<HTMLInputElement>('tags').value,
          parentId: el<HTMLSelectElement>('project').value || undefined,
        },
      });
      if (!reply.ok) {
        setStatus(status, reply.error, 'error');
        save.disabled = false;
        return;
      }
      if (reply.outcome?.delivered) {
        setStatus(status, 'Saved to Kept.', 'ok');
        setTimeout(() => window.close(), 700);
      } else {
        setStatus(status, 'Saved here. It will be sent when the app is open and the bridge is on.', 'info');
        save.disabled = false;
      }
    })();
  });
}

void main();
