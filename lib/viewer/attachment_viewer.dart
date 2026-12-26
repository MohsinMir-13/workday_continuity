import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../data/content_repository.dart';
import '../platform/file_io.dart';
import 'attachment_preview.dart';
import 'pdf_pages_view.dart';
import '../brand.dart';

/// Read-only preview of an attachment. The decrypted bytes stay in memory;
/// nothing is written to disk unless the person chooses "Save a decrypted copy".
class AttachmentViewerScreen extends StatefulWidget {
  const AttachmentViewerScreen({
    super.key,
    required this.meta,
    required this.bytes,
  });
  final AttachmentMeta meta;
  final Uint8List bytes;

  @override
  State<AttachmentViewerScreen> createState() => _AttachmentViewerScreenState();
}

class _AttachmentViewerScreenState extends State<AttachmentViewerScreen> {
  late final AttachmentPreview _preview = previewAttachment(
    widget.meta.name,
    widget.meta.mime,
    widget.bytes,
  );

  Future<void> _save() async {
    final ok = await FileIo.saveFile(
      suggestedName: widget.meta.name,
      bytes: widget.bytes,
    );
    if (ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Saved a decrypted copy. It is no longer protected by $kAppName.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.meta.name, overflow: TextOverflow.ellipsis),
      actions: [
        IconButton(
          tooltip: 'Save a decrypted copy',
          icon: const Icon(Icons.download_outlined),
          onPressed: _save,
        ),
      ],
    ),
    body: switch (_preview) {
      ImagePreview(:final bytes) => InteractiveViewer(
        maxScale: 8,
        child: Center(
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => const Padding(
              padding: EdgeInsets.all(24),
              child: Text('This image could not be decoded.'),
            ),
          ),
        ),
      ),
      TextPreview(:final text, :final truncated) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (truncated) const _Notice('Only the first part is shown.'),
          SelectableText(text, style: const TextStyle(height: 1.4)),
        ],
      ),
      TablePreview(:final rows, :final truncated, :final sheetName) => _TableView(
        rows: rows,
        notice: truncated
            ? 'Only the first ${rows.length} rows and ${PreviewLimits.maxColumns} columns are shown.'
            : null,
        sheetName: sheetName,
      ),
      PdfPreview(:final bytes) => PdfPagesView(bytes: bytes, onSave: _save),
      UnsupportedPreview(:final reason) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.insert_drive_file_outlined, size: 48),
              const SizedBox(height: 12),
              Text(reason, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _save,
                icon: const Icon(Icons.download_outlined),
                label: const Text('Save a decrypted copy'),
              ),
            ],
          ),
        ),
      ),
    },
  );
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(text, style: Theme.of(context).textTheme.bodySmall),
  );
}

class _TableView extends StatelessWidget {
  const _TableView({required this.rows, this.notice, this.sheetName});
  final List<List<String>> rows;
  final String? notice;
  final String? sheetName;

  static const double _cellWidth = 160;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty)
      return const Center(child: Text('This file has no rows.'));
    final columns = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (notice != null || sheetName != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              [?sheetName, ?notice].join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: columns * _cellWidth,
              child: ListView.builder(
                itemCount: rows.length,
                itemBuilder: (context, i) => Row(
                  children: [
                    for (var c = 0; c < columns; c++)
                      Container(
                        width: _cellWidth,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(
                              color: Theme.of(context).dividerColor,
                            ),
                            right: BorderSide(
                              color: Theme.of(context).dividerColor,
                            ),
                          ),
                        ),
                        child: Text(
                          c < rows[i].length ? rows[i][c] : '',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: i == 0
                              ? const TextStyle(fontWeight: FontWeight.w600)
                              : null,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
