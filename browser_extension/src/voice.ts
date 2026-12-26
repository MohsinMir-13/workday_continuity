import { Dictation, availability, type RecognizerFactory, type RecognizerLike } from './speech.js';
import { el, send, setStatus } from './ui.js';

declare const webkitSpeechRecognition: { new (): RecognizerLike } | undefined;
declare const SpeechRecognition: { new (): RecognizerLike } | undefined;

const factory: RecognizerFactory = {
  create() {
    const Ctor = typeof SpeechRecognition !== 'undefined' ? SpeechRecognition : typeof webkitSpeechRecognition !== 'undefined' ? webkitSpeechRecognition : undefined;
    return Ctor ? new Ctor() : undefined;
  },
  supportsLocal: (recognizer) => 'processLocally' in recognizer,
};

function main(): void {
  const status = el('status');
  const text = el<HTMLTextAreaElement>('text');
  const mic = el<HTMLButtonElement>('mic');
  const save = el<HTMLButtonElement>('save');
  const online = el<HTMLInputElement>('allow-online');
  const lang = el<HTMLInputElement>('lang');
  const interim = el('interim');
  lang.value = navigator.language || 'en-US';

  const mode = availability(factory);
  if (mode === 'unsupported') {
    mic.disabled = true;
    setStatus(status, 'This browser has no speech recognition. Type your note below; it is saved the same way.', 'info');
  } else if (mode === 'online-only') {
    el('online-row').hidden = false;
    setStatus(status, 'On-device recognition is not available here. You can type, or allow the online speech service for this recording.', 'info');
  }

  const dictation = new Dictation(factory, (event) => {
    if (event.type === 'text') {
      text.value = event.finalText;
      interim.textContent = event.interim;
    } else if (event.type === 'error') {
      setStatus(status, event.message, 'error');
    } else {
      mic.textContent = 'Start dictating';
      mic.setAttribute('aria-pressed', 'false');
      interim.textContent = '';
    }
  });

  mic.addEventListener('click', () => {
    if (dictation.listening) {
      dictation.stop();
      return;
    }
    const started = dictation.start({ lang: lang.value || 'en-US', allowOnline: online.checked, existing: text.value });
    if (started) {
      mic.textContent = 'Stop';
      mic.setAttribute('aria-pressed', 'true');
      setStatus(status, 'Listening…', 'info');
    }
  });
  window.addEventListener('pagehide', () => dictation.cancel());

  el<HTMLFormElement>('form').addEventListener('submit', (event) => {
    event.preventDefault();
    const value = text.value.trim();
    if (!value) {
      setStatus(status, 'Say or type something first.', 'error');
      return;
    }
    dictation.stop();
    save.disabled = true;
    void (async () => {
      const reply = await send({ type: 'captureText', text: value, spoken: dictationUsed });
      save.disabled = false;
      if (!reply.ok) return setStatus(status, reply.error, 'error');
      text.value = '';
      dictationUsed = false;
      setStatus(
        status,
        reply.outcome?.delivered ? 'Saved. The app has sorted it into the right place.' : 'Saved here. It will be sent when the app is open and the bridge is on.',
        reply.outcome?.delivered ? 'ok' : 'info',
      );
    })();
  });
  let dictationUsed = false;
  mic.addEventListener('click', () => { dictationUsed = true; });
}

main();
