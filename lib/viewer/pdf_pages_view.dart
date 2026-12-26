import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:workday_local_storage/workday_local_storage.dart';

/// Scrollable PDF pages drawn by the operating system's PDF engine. The file
/// is handed over from memory, pages are rendered only when they scroll into
/// view, and a few rendered pages are kept so memory stays bounded.
class PdfPagesView extends StatefulWidget {
  const PdfPagesView({super.key, required this.bytes, required this.onSave});
  final Uint8List bytes;
  final VoidCallback onSave;

  @override
  State<PdfPagesView> createState() => _PdfPagesViewState();
}

class _PdfPagesViewState extends State<PdfPagesView> {
  static const int _cachedPages = 8;

  NativePdf? _pdf;
  String? _error;
  final _cache = LinkedHashMap<String, Future<Uint8List>>();

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final pdf = await NativePdf.open(widget.bytes);
      if (!mounted) {
        await pdf.close();
        return;
      }
      setState(() => _pdf = pdf);
    } on MissingPluginException {
      _fail('PDF preview is not available on this platform.');
    } on PlatformException catch (e) {
      _fail(switch (e.code) {
        'LOCKED' => 'This PDF is protected by a password.',
        'TOO_LARGE' => 'This PDF is too large to preview.',
        _ => 'This file is not a readable PDF.',
      });
    }
  }

  void _fail(String message) {
    if (mounted) setState(() => _error = message);
  }

  @override
  void dispose() {
    _pdf?.close();
    super.dispose();
  }

  Future<Uint8List> _page(int index, int widthPx) {
    // Widths are bucketed so small resizes reuse the rendered image.
    final bucket = ((widthPx + 255) ~/ 256) * 256;
    final key = '$index@$bucket';
    final hit = _cache.remove(key);
    final future = hit ?? _pdf!.render(index, bucket);
    _cache[key] = future;
    while (_cache.length > _cachedPages) {
      _cache.remove(_cache.keys.first);
    }
    return future;
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.picture_as_pdf_outlined, size: 48),
              const SizedBox(height: 12),
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: widget.onSave,
                icon: const Icon(Icons.download_outlined),
                label: const Text('Save a decrypted copy'),
              ),
            ],
          ),
        ),
      );
    }
    final pdf = _pdf;
    if (pdf == null) return const Center(child: CircularProgressIndicator());
    final shown = pdf.pageSizes.length;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = (constraints.maxWidth - 32).clamp(100.0, 900.0);
        return InteractiveViewer(
          maxScale: 4,
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 16),
            itemCount: shown + (pdf.pageCount > shown ? 1 : 0),
            itemBuilder: (context, i) {
              if (i == shown) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    'Only the first $shown of ${pdf.pageCount} pages are shown.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                );
              }
              final size = pdf.pageSizes[i];
              final height = width * size.height / size.width;
              return Center(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Material(
                    elevation: 1,
                    color: Colors.white,
                    child: SizedBox(
                      width: width,
                      height: height.clamp(1.0, width * 3),
                      child: FutureBuilder<Uint8List>(
                        future: _page(i, (width * ratio).round()),
                        builder: (context, snap) {
                          if (snap.hasError) {
                            return const Center(
                              child: Text('This page could not be drawn.'),
                            );
                          }
                          final png = snap.data;
                          if (png == null) {
                            return const Center(
                              child: SizedBox.square(
                                dimension: 24,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            );
                          }
                          return Semantics(
                            label: 'Page ${i + 1} of ${pdf.pageCount}',
                            child: Image.memory(
                              png,
                              fit: BoxFit.fill,
                              gaplessPlayback: true,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
