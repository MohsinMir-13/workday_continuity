import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Dictation used by the capture box, task editor and daily log.
abstract interface class SpeechService {
  Future<bool> initialize();
  bool get isListening;
  Future<void> start({
    required void Function(String text, bool isFinal) onText,
    required void Function(String message) onError,
    void Function()? onDone,
  });
  Future<void> stop();
  Future<void> cancel();
}

/// Uses the operating system's recognizer. By default recognition must run
/// **on the device**; if the OS has no offline model for the language the user
/// gets an explanatory error instead of audio silently leaving the device.
/// Set [allowOnlineRecognition] only if the user has opted in.
class DeviceSpeechService implements SpeechService {
  DeviceSpeechService({this.allowOnlineRecognition = false});

  bool allowOnlineRecognition;
  final SpeechToText _speech = SpeechToText();
  bool _ready = false;
  void Function(String message)? _onError;
  void Function()? _onDone;

  @override
  bool get isListening => _speech.isListening;

  @override
  Future<bool> initialize() async {
    if (_ready) return true;
    _ready = await _speech.initialize(
      onError: (SpeechRecognitionError error) {
        _onError?.call(_describe(error.errorMsg));
      },
      onStatus: (String status) {
        if (status == 'done' || status == 'notListening') _onDone?.call();
      },
    );
    return _ready;
  }

  @override
  Future<void> start({
    required void Function(String text, bool isFinal) onText,
    required void Function(String message) onError,
    void Function()? onDone,
  }) async {
    _onError = onError;
    _onDone = onDone;
    if (!await initialize()) {
      onError(
        'Speech recognition is not available or microphone permission was denied.',
      );
      return;
    }
    await _speech.listen(
      onResult: (SpeechRecognitionResult result) =>
          onText(result.recognizedWords, result.finalResult),
      listenFor: const Duration(minutes: 3),
      pauseFor: const Duration(seconds: 6),
      listenOptions: SpeechListenOptions(
        onDevice: !allowOnlineRecognition,
        partialResults: true,
        cancelOnError: true,
        listenMode: ListenMode.dictation,
      ),
    );
  }

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() => _speech.cancel();

  String _describe(String code) {
    if (code.contains('language_not_supported') ||
        code.contains('language_unavailable') ||
        code.contains('network')) {
      return 'No offline speech model is available for this language on this '
          'device. Install an offline language pack in your system settings, or '
          'enable online recognition in Settings (audio then goes to your OS vendor).';
    }
    if (code.contains('permission')) {
      return 'Microphone or speech-recognition permission was denied.';
    }
    if (code.contains('no_match') || code.contains('speech_timeout')) {
      return 'Nothing was recognised. Try again.';
    }
    return 'Speech recognition stopped ($code).';
  }
}
