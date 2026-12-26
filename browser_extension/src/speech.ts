// Dictation, kept free of DOM and browser globals so it can be tested. The page
// (voice.ts) supplies the real recogniser; tests supply a fake one.
//
// Privacy rule: speech is recognised on the device. Browsers that cannot do
// that (older Chrome sends audio to an online service) are not used unless
// the person explicitly allows the online service for this recording.

export interface RecognizerLike {
  lang: string;
  continuous: boolean;
  interimResults: boolean;
  processLocally?: boolean;
  onresult: ((event: SpeechEventLike) => void) | null;
  onerror: ((event: { error: string }) => void) | null;
  onend: (() => void) | null;
  start(): void;
  stop(): void;
  abort(): void;
}

export interface SpeechEventLike {
  resultIndex: number;
  results: ArrayLike<ArrayLike<{ transcript: string }> & { isFinal: boolean }>;
}

export type DictationAvailability = 'on-device' | 'online-only' | 'unsupported';

export interface RecognizerFactory {
  create(): RecognizerLike | undefined;
  /** Whether the browser can run recognition without sending audio away. */
  supportsLocal(recognizer: RecognizerLike): boolean;
}

export function availability(factory: RecognizerFactory): DictationAvailability {
  const probe = factory.create();
  if (!probe) return 'unsupported';
  return factory.supportsLocal(probe) ? 'on-device' : 'online-only';
}

export type DictationEvent =
  | { type: 'text'; finalText: string; interim: string }
  | { type: 'error'; message: string }
  | { type: 'end' };

const MESSAGES: Record<string, string> = {
  'not-allowed': 'Microphone access was refused. Allow it for this extension and try again.',
  'service-not-allowed': 'Speech recognition is not permitted here.',
  'no-speech': 'Nothing was heard.',
  'audio-capture': 'No microphone was found.',
  'language-not-supported': 'This language is not available on the device.',
  network: 'The online speech service could not be reached.',
};
const MAX_CHARS = 4000;

/**
 * One recording at a time. It never restarts itself: when the browser ends the
 * session (silence, error) it stops and waits for the person to press the
 * button again, so a failing microphone can never spin in a loop.
 */
export class Dictation {
  private recognizer: RecognizerLike | undefined;
  private finalText = '';

  constructor(
    private readonly factory: RecognizerFactory,
    private readonly emit: (event: DictationEvent) => void,
  ) {}

  get listening(): boolean {
    return this.recognizer !== undefined;
  }

  start(options: { lang: string; allowOnline: boolean; existing?: string }): boolean {
    if (this.recognizer) return false;
    const recognizer = this.factory.create();
    if (!recognizer) {
      this.emit({ type: 'error', message: 'This browser has no speech recognition.' });
      return false;
    }
    const local = this.factory.supportsLocal(recognizer);
    if (!local && !options.allowOnline) {
      this.emit({
        type: 'error',
        message: 'This browser cannot recognise speech on the device. Tick the box to use its online speech service, or type instead.',
      });
      return false;
    }
    recognizer.lang = options.lang;
    recognizer.continuous = true;
    recognizer.interimResults = true;
    if (local) recognizer.processLocally = true;
    this.finalText = options.existing ? options.existing.trim() + ' ' : '';
    recognizer.onresult = (event) => {
      let interim = '';
      for (let i = event.resultIndex; i < event.results.length; i++) {
        const result = event.results[i];
        const best = result?.[0]?.transcript ?? '';
        if (result?.isFinal) this.finalText = (this.finalText + best.trim() + ' ').slice(0, MAX_CHARS);
        else interim += best;
      }
      this.emit({ type: 'text', finalText: this.finalText.trim(), interim: interim.slice(0, MAX_CHARS) });
    };
    recognizer.onerror = (event) => {
      if (event.error !== 'aborted') this.emit({ type: 'error', message: MESSAGES[event.error] ?? `Speech recognition failed (${event.error}).` });
    };
    recognizer.onend = () => {
      this.recognizer = undefined;
      this.emit({ type: 'end' });
    };
    this.recognizer = recognizer;
    try {
      recognizer.start();
    } catch {
      this.recognizer = undefined;
      this.emit({ type: 'error', message: 'Could not start the microphone.' });
      return false;
    }
    return true;
  }

  stop(): void {
    this.recognizer?.stop();
  }

  /** Drops the session without waiting for a final result (page closing). */
  cancel(): void {
    const r = this.recognizer;
    this.recognizer = undefined;
    if (r) {
      r.onresult = r.onerror = r.onend = null;
      try { r.abort(); } catch { /* already stopped */ }
    }
  }
}
