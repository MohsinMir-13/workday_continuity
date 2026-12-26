import assert from 'node:assert/strict';
import { test } from 'node:test';
import { buildAutoPayload } from '../src/capture.js';
import { handleMessage } from '../src/messages.js';
import { ExtensionService } from '../src/service.js';
import { Dictation, availability, type DictationEvent, type RecognizerFactory, type RecognizerLike, type SpeechEventLike } from '../src/speech.js';
import { FakeBridge, MemoryStore } from './fake_bridge.js';

class FakeRecognizer implements RecognizerLike {
  lang = ''; continuous = false; interimResults = false; processLocally?: boolean;
  onresult: RecognizerLike['onresult'] = null; onerror: RecognizerLike['onerror'] = null; onend: RecognizerLike['onend'] = null;
  starts = 0; stops = 0; aborts = 0; throwOnStart = false;
  start(): void { if (this.throwOnStart) throw new Error('busy'); this.starts++; }
  stop(): void { this.stops++; queueMicrotask(() => this.onend?.()); }
  abort(): void { this.aborts++; }
  say(parts: Array<[string, boolean]>, resultIndex = 0): void {
    const results = parts.map(([transcript, isFinal]) => Object.assign([{ transcript }], { isFinal }));
    this.onresult?.({ resultIndex, results } as unknown as SpeechEventLike);
  }
}

function fixture(local = true) {
  const made: FakeRecognizer[] = [];
  const factory: RecognizerFactory = { create: () => { const r = new FakeRecognizer(); made.push(r); return r; }, supportsLocal: () => local };
  const events: DictationEvent[] = [];
  return { made, factory, events, dictation: new Dictation(factory, (e) => events.push(e)) };
}

test('availability distinguishes on-device, online-only and unsupported browsers', () => {
  assert.equal(availability({ create: () => undefined, supportsLocal: () => false }), 'unsupported');
  assert.equal(availability(fixture(true).factory), 'on-device');
  assert.equal(availability(fixture(false).factory), 'online-only');
});

test('dictation runs on the device and accumulates final text', () => {
  const { dictation, made, events } = fixture();
  assert.ok(dictation.start({ lang: 'en-US', allowOnline: false }));
  const r = made[0]!;
  assert.equal(r.processLocally, true);
  assert.equal(r.continuous, true);
  r.say([['Tomorrow call', true], [' the supplier', false]]);
  r.say([['Tomorrow call', true], [' the supplier about materials', true]], 1);
  const last = events.filter((e) => e.type === 'text').at(-1);
  assert.deepEqual(last, { type: 'text', finalText: 'Tomorrow call the supplier about materials', interim: '' });
});

test('online recognition is refused unless the person allowed it', () => {
  const { dictation, made, events } = fixture(false);
  assert.equal(dictation.start({ lang: 'en', allowOnline: false }), false);
  assert.equal(events[0]?.type, 'error');
  assert.equal(dictation.listening, false);
  assert.equal(dictation.start({ lang: 'en', allowOnline: true }), true);
  assert.notEqual(made.at(-1)!.processLocally, true);
});

test('it never restarts by itself, so a failing microphone cannot loop', async () => {
  const { dictation, made } = fixture();
  dictation.start({ lang: 'en', allowOnline: false });
  const r = made[0]!;
  for (let i = 0; i < 50; i++) { r.onerror?.({ error: 'no-speech' }); }
  r.onend?.();
  assert.equal(r.starts, 1);
  assert.equal(dictation.listening, false);
  assert.equal(made.length, 1, 'no new recogniser was created');
});

test('only one session at a time; start failures are reported and recoverable', () => {
  const { dictation, made, events } = fixture();
  assert.ok(dictation.start({ lang: 'en', allowOnline: false }));
  assert.equal(dictation.start({ lang: 'en', allowOnline: false }), false);
  dictation.cancel();
  made[0]!.throwOnStart = false;
  made.length = 0;
  const f2 = fixture();
  const original = f2.factory.create;
  f2.factory.create = () => { const r = original() as FakeRecognizer; r.throwOnStart = true; return r; };
  const d2 = new Dictation(f2.factory, (e) => f2.events.push(e));
  assert.equal(d2.start({ lang: 'en', allowOnline: false }), false);
  assert.equal(d2.listening, false);
  assert.ok(f2.events.some((e) => e.type === 'error'));
  void events;
});

test('cancel detaches handlers so a closing page gets no stray events', () => {
  const { dictation, made, events } = fixture();
  dictation.start({ lang: 'en', allowOnline: false });
  dictation.cancel();
  made[0]!.onresult?.({ resultIndex: 0, results: [] });
  assert.equal(made[0]!.aborts, 1);
  assert.equal(events.length, 0);
});

test('permission errors give a readable message; aborts are silent', () => {
  const { dictation, made, events } = fixture();
  dictation.start({ lang: 'en', allowOnline: false });
  made[0]!.onerror?.({ error: 'aborted' });
  made[0]!.onerror?.({ error: 'not-allowed' });
  assert.equal(events.length, 1);
  assert.match((events[0] as { message: string }).message, /Microphone access/);
});

test('transcript length is bounded', () => {
  const { dictation, made, events } = fixture();
  dictation.start({ lang: 'en', allowOnline: false });
  for (let i = 0; i < 200; i++) made[0]!.say([['word '.repeat(50), true]]);
  const last = events.at(-1) as { finalText: string };
  assert.ok(last.finalText.length <= 4000);
});

test('auto payloads are bounded, normalised and refuse empty input', () => {
  const p = buildAutoPayload('  Tomorrow,\n call   the supplier ', true, 'id-1');
  assert.equal(p.kind, 'auto');
  assert.equal(p.text, 'Tomorrow, call the supplier');
  assert.equal(p.spoken, true);
  assert.equal(buildAutoPayload('x'.repeat(9000), false).text!.length, 4000);
  assert.throws(() => buildAutoPayload('   ', false));
});

test('dictated text is queued offline and delivered once the app is paired', async () => {
  const bridge = new FakeBridge();
  const service = new ExtensionService(new MemoryStore(), bridge.fetch);
  const offline = await handleMessage(service, { type: 'captureText', text: 'Buy milk and eggs', spoken: true });
  assert.ok(offline.ok && offline.outcome?.delivered === false && offline.state.pending === 1);
  bridge.createCode();
  await service.pair('12345678', 'Chrome');
  await service.flush();
  const stored = [...bridge.items.values()][0]!;
  assert.equal(stored['kind'], 'auto');
  assert.equal(stored['text'], 'Buy milk and eggs');
  const bad = await handleMessage(service, { type: 'captureText', text: '   ', spoken: false });
  assert.equal(bad.ok, false);
  assert.equal((await handleMessage(service, { type: 'captureText', text: 5, spoken: false })).ok, false);
});
