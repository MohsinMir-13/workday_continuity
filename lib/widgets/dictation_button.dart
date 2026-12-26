import 'package:flutter/material.dart';

import '../voice/speech_service.dart';

/// Microphone button for any text field. Dictated words are appended to the
/// text that was already in the field when listening started.
class DictationButton extends StatefulWidget {
  const DictationButton({
    super.key,
    required this.speech,
    required this.controller,
    this.onChanged,
    this.onFinished,
  });

  final SpeechService speech;
  final TextEditingController controller;
  final VoidCallback? onChanged;

  /// Called with the dictated text once recognition ends.
  final ValueChanged<String>? onFinished;

  @override
  State<DictationButton> createState() => _DictationButtonState();
}

class _DictationButtonState extends State<DictationButton> {
  bool _listening = false;
  String _prefix = '';
  String _last = '';

  @override
  void dispose() {
    if (_listening) widget.speech.cancel();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_listening) {
      await widget.speech.stop();
      return;
    }
    final existing = widget.controller.text;
    _prefix =
        existing.isEmpty || existing.endsWith(' ') || existing.endsWith('\n')
        ? existing
        : '$existing ';
    _last = '';
    setState(() => _listening = true);
    await widget.speech.start(
      onText: (text, isFinal) {
        _last = text;
        widget.controller.value = TextEditingValue(
          text: '$_prefix$text',
          selection: TextSelection.collapsed(offset: '$_prefix$text'.length),
        );
        widget.onChanged?.call();
      },
      onError: (message) {
        if (!mounted) return;
        setState(() => _listening = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      },
      onDone: () {
        if (!mounted) return;
        final wasListening = _listening;
        setState(() => _listening = false);
        if (wasListening && _last.isNotEmpty) widget.onFinished?.call(_last);
      },
    );
  }

  @override
  Widget build(BuildContext context) => IconButton.filledTonal(
    tooltip: _listening ? 'Stop dictation' : 'Dictate',
    onPressed: _toggle,
    isSelected: _listening,
    icon: const Icon(Icons.mic_none),
    selectedIcon: const Icon(Icons.mic),
  );
}
