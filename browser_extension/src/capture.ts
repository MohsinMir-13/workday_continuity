import type { CaptureKind, CapturePayload } from './protocol.js';

export const MAX_TITLE = 300;
export const MAX_BODY = 20000;
export const MAX_TAGS = 20;

/** What the user is saving the page as. Each maps onto an item kind and a default folder. */
export type PresetId = 'bookmark' | 'research' | 'task' | 'note';

export interface Preset {
  id: PresetId;
  label: string;
  kind: CaptureKind;
  category: string;
  tags: string[];
}

export const PRESETS: readonly Preset[] = [
  { id: 'bookmark', label: 'Bookmark', kind: 'bookmark', category: 'Knowledge/Bookmarks', tags: [] },
  { id: 'research', label: 'Research', kind: 'note', category: 'Knowledge/Research', tags: ['research'] },
  { id: 'task', label: 'Task', kind: 'task', category: 'Work', tags: [] },
  { id: 'note', label: 'Note', kind: 'note', category: 'Unsorted', tags: [] },
];

export function presetById(id: string): Preset {
  return PRESETS.find((p) => p.id === id) ?? PRESETS[0]!;
}

const TRACKING = /^(utm_[a-z]+|fbclid|gclid|dclid|msclkid|mc_eid|igshid|yclid)$/i;

/**
 * Returns a tidy http(s) URL without credentials, fragment-less tracking
 * parameters or surrounding whitespace, or undefined for anything else
 * (chrome://, file:, javascript:, data:).
 */
export function cleanUrl(raw: string | undefined): string | undefined {
  if (!raw) return undefined;
  let url: URL;
  try {
    url = new URL(raw.trim());
  } catch {
    return undefined;
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return undefined;
  url.username = '';
  url.password = '';
  for (const key of [...url.searchParams.keys()]) {
    if (TRACKING.test(key)) url.searchParams.delete(key);
  }
  return url.toString();
}

/** Accepts "a, b #c" and returns lower-case unique tags without '#'. */
export function parseTags(input: string | string[]): string[] {
  const parts = Array.isArray(input) ? input : input.split(/[\s,;]+/);
  const out: string[] = [];
  for (const part of parts) {
    const tag = part.trim().replace(/^#+/, '').toLowerCase().slice(0, 40);
    if (tag && !out.includes(tag)) out.push(tag);
    if (out.length >= MAX_TAGS) break;
  }
  return out;
}

export function newClientId(): string {
  return globalThis.crypto.randomUUID();
}

export interface CaptureInput {
  preset: PresetId;
  title: string;
  note?: string;
  selection?: string;
  url?: string;
  category?: string;
  tags?: string | string[];
  parentId?: string;
  clientId?: string;
}

/** Builds the payload sent to the app from what the user entered. */
export function buildPayload(input: CaptureInput): CapturePayload {
  const preset = presetById(input.preset);
  const url = cleanUrl(input.url);
  const selection = (input.selection ?? '').trim();
  const note = (input.note ?? '').trim();

  let title = input.title.trim();
  if (!title) title = firstLine(note) || firstLine(selection) || url || 'Untitled capture';
  title = title.slice(0, MAX_TITLE);

  const parts: string[] = [];
  if (note) parts.push(note);
  if (selection) parts.push(selection.split('\n').map((l) => `> ${l}`).join('\n'));
  if (url && preset.kind !== 'bookmark') parts.push(`Source: ${url}`);
  const body = parts.join('\n\n').slice(0, MAX_BODY);

  const category = (input.category ?? '').trim().replace(/^\/+|\/+$/g, '') || preset.category;
  const tags = parseTags([...preset.tags, ...parseTags(input.tags ?? [])]);

  const payload: CapturePayload = {
    clientId: input.clientId ?? newClientId(),
    kind: preset.kind,
    title,
    body,
    category: category.slice(0, 200),
    tags,
  };
  if (url) payload.url = url;
  if (input.parentId) payload.parentId = input.parentId;
  return payload;
}

export const MAX_AUTO_TEXT = 4000;

/** Free text (typed or dictated) that the app parses itself: kind, due date, project, tags. */
export function buildAutoPayload(text: string, spoken: boolean, clientId?: string): CapturePayload {
  const clean = text.replace(/\s+/g, ' ').trim().slice(0, MAX_AUTO_TEXT);
  if (!clean) throw new Error('Nothing to save.');
  return {
    clientId: clientId ?? newClientId(),
    kind: 'auto',
    title: clean.slice(0, MAX_TITLE),
    body: '',
    text: clean,
    spoken,
  };
}

function firstLine(text: string): string {
  const line = text.split('\n').find((l) => l.trim().length > 0) ?? '';
  return line.trim().slice(0, 120);
}
