import assert from 'node:assert/strict';
import { test } from 'node:test';
import { buildPayload, cleanUrl, parseTags } from '../src/capture.js';

test('cleanUrl keeps http(s), drops credentials and tracking, rejects other schemes', () => {
  assert.equal(cleanUrl('https://user:pw@example.com/a?utm_source=x&id=7&fbclid=abc'), 'https://example.com/a?id=7');
  assert.equal(cleanUrl('  https://example.com/  '), 'https://example.com/');
  assert.equal(cleanUrl('chrome://settings'), undefined);
  assert.equal(cleanUrl('javascript:alert(1)'), undefined);
  assert.equal(cleanUrl('file:///etc/passwd'), undefined);
  assert.equal(cleanUrl('not a url'), undefined);
  assert.equal(cleanUrl(undefined), undefined);
});

test('parseTags normalises, dedupes and caps', () => {
  assert.deepEqual(parseTags('#Research, supplier  ##supplier;Urgent'), ['research', 'supplier', 'urgent']);
  assert.equal(parseTags(Array.from({ length: 50 }, (_, i) => `t${i}`)).length, 20);
  assert.deepEqual(parseTags(''), []);
});

test('bookmark keeps the url in the url field only', () => {
  const p = buildPayload({ preset: 'bookmark', title: 'Docs', url: 'https://example.com/x', clientId: 'c1' });
  assert.equal(p.kind, 'bookmark');
  assert.equal(p.category, 'Knowledge/Bookmarks');
  assert.equal(p.url, 'https://example.com/x');
  assert.equal(p.body, '');
});

test('research capture quotes the selection and cites the source', () => {
  const p = buildPayload({
    preset: 'research',
    title: '',
    note: 'Check lead time',
    selection: 'Line one\nLine two',
    url: 'https://example.com/paper',
    tags: 'steel',
  });
  assert.equal(p.kind, 'note');
  assert.equal(p.title, 'Check lead time');
  assert.equal(p.body, 'Check lead time\n\n> Line one\n> Line two\n\nSource: https://example.com/paper');
  assert.deepEqual(p.tags, ['research', 'steel']);
  assert.match(p.clientId, /^[0-9a-f-]{36}$/);
});

test('custom folder wins, slashes are trimmed, empty title falls back', () => {
  const p = buildPayload({ preset: 'task', title: '', category: '/Work/Suppliers/', clientId: 'c' });
  assert.equal(p.category, 'Work/Suppliers');
  assert.equal(p.title, 'Untitled capture');
  assert.equal(p.kind, 'task');
});

test('oversized text is truncated', () => {
  const p = buildPayload({ preset: 'note', title: 'x'.repeat(1000), note: 'y'.repeat(50000), clientId: 'c' });
  assert.equal(p.title.length, 300);
  assert.equal(p.body.length, 20000);
});

test('unsupported urls are not sent', () => {
  const p = buildPayload({ preset: 'bookmark', title: 't', url: 'chrome://extensions', clientId: 'c' });
  assert.equal(p.url, undefined);
});
