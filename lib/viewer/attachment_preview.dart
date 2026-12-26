import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

/// What the in-app viewer can show. Everything is parsed locally, from bytes
/// already in memory, with hard limits so a hostile file cannot exhaust memory
/// or time. Nothing is executed, rendered as HTML or sent anywhere.
sealed class AttachmentPreview {
  const AttachmentPreview();
}

class ImagePreview extends AttachmentPreview {
  const ImagePreview(this.bytes);
  final Uint8List bytes;
}

class TextPreview extends AttachmentPreview {
  const TextPreview(this.text, {this.truncated = false});
  final String text;
  final bool truncated;
}

class TablePreview extends AttachmentPreview {
  const TablePreview(this.rows, {this.truncated = false, this.sheetName});
  final List<List<String>> rows;
  final bool truncated;
  final String? sheetName;
}

/// Shown page by page by the platform's PDF engine; see PdfPagesView.
class PdfPreview extends AttachmentPreview {
  const PdfPreview(this.bytes);
  final Uint8List bytes;
}

class UnsupportedPreview extends AttachmentPreview {
  const UnsupportedPreview(this.reason);
  final String reason;
}

class PreviewLimits {
  static const int maxTextChars = 200000;
  static const int maxRows = 500;
  static const int maxColumns = 50;
  static const int maxCellChars = 500;
  static const int maxZipEntries = 5000;
  static const int maxXmlBytes = 8 * 1024 * 1024;
  static const int maxParagraphs = 3000;
  static const int maxPdfBytes = 20 * 1024 * 1024;
}

AttachmentPreview previewAttachment(String name, String mime, Uint8List bytes) {
  final lower = name.toLowerCase();
  String ext() =>
      lower.contains('.') ? lower.substring(lower.lastIndexOf('.') + 1) : '';
  final extension = ext();

  final image = _sniffImage(bytes);
  if (image != null) return ImagePreview(bytes);

  try {
    if (extension == 'docx' ||
        mime ==
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document') {
      return _docx(bytes);
    }
    if (extension == 'xlsx' ||
        mime ==
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet') {
      return _xlsx(bytes);
    }
  } on _PreviewFailure catch (failure) {
    return UnsupportedPreview(failure.message);
  } on ArchiveException {
    return const UnsupportedPreview(
      'This file is not a valid Office document.',
    );
  } on XmlException {
    return const UnsupportedPreview('The document text could not be read.');
  } on FormatException {
    return const UnsupportedPreview('The document text could not be read.');
  }

  if (extension == 'csv' || mime == 'text/csv') {
    final (text, _) = _decodeText(bytes);
    return parseCsv(text);
  }
  if (extension == 'pdf' || mime == 'application/pdf') {
    if (bytes.length > PreviewLimits.maxPdfBytes) {
      return const UnsupportedPreview(
        'This PDF is too large to preview (over 20 MB). Save a decrypted copy to open it elsewhere.',
      );
    }
    if (!_looksLikePdf(bytes)) {
      return const UnsupportedPreview('This file is not a valid PDF.');
    }
    return PdfPreview(bytes);
  }
  if (extension == 'svg' || mime == 'image/svg+xml') {
    return const UnsupportedPreview(
      'SVG images can contain scripts, so they are not displayed. Save a copy to open it.',
    );
  }
  const textExtensions = {
    'txt',
    'md',
    'markdown',
    'json',
    'log',
    'xml',
    'yaml',
    'yml',
    'ini',
    'toml',
    'html',
    'htm',
  };
  if (mime.startsWith('text/') ||
      mime == 'application/json' ||
      textExtensions.contains(extension)) {
    final (text, truncated) = _decodeText(bytes);
    return TextPreview(text, truncated: truncated);
  }
  return const UnsupportedPreview(
    'There is no preview for this kind of file. Save a decrypted copy to open it.',
  );
}

/// Magic-number check. The file name and MIME type come from the sender and are not trusted.
String? _sniffImage(Uint8List b) {
  bool starts(List<int> sig, [int at = 0]) {
    if (b.length < at + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (b[at + i] != sig[i]) return false;
    }
    return true;
  }

  if (starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'png';
  if (starts([0xFF, 0xD8, 0xFF])) return 'jpeg';
  if (starts([0x47, 0x49, 0x46, 0x38])) return 'gif';
  if (starts([0x52, 0x49, 0x46, 0x46]) && starts([0x57, 0x45, 0x42, 0x50], 8))
    return 'webp';
  if (starts([0x42, 0x4D])) return 'bmp';
  return null;
}

(String, bool) _decodeText(Uint8List bytes) {
  // A binary file renamed .txt would otherwise show as noise; NUL bytes give it away.
  final head = bytes.length > 4096 ? bytes.sublist(0, 4096) : bytes;
  if (head.contains(0))
    return (
      'This file looks binary, not text. Save a decrypted copy to open it.',
      false,
    );
  var text = utf8.decode(
    bytes.length > PreviewLimits.maxTextChars * 4
        ? bytes.sublist(0, PreviewLimits.maxTextChars * 4)
        : bytes,
    allowMalformed: true,
  );
  var truncated = bytes.length > PreviewLimits.maxTextChars * 4;
  if (text.length > PreviewLimits.maxTextChars) {
    text = text.substring(0, PreviewLimits.maxTextChars);
    truncated = true;
  }
  return (text, truncated);
}

/// RFC 4180-style CSV with quoted fields, doubled quotes and embedded newlines.
TablePreview parseCsv(String text) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var quoted = false;
  var truncated = false;

  void endCell() {
    if (row.length < PreviewLimits.maxColumns) {
      final value = cell.toString();
      row.add(
        value.length > PreviewLimits.maxCellChars
            ? value.substring(0, PreviewLimits.maxCellChars)
            : value,
      );
    } else {
      truncated = true;
    }
    cell.clear();
  }

  void endRow() {
    endCell();
    if (rows.length < PreviewLimits.maxRows) {
      rows.add(row);
    } else {
      truncated = true;
    }
    row = <String>[];
  }

  for (var i = 0; i < text.length; i++) {
    if (rows.length >= PreviewLimits.maxRows) {
      truncated = true;
      break;
    }
    final c = text[i];
    if (quoted) {
      if (c == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        cell.write(c);
      }
    } else if (c == '"' && cell.isEmpty) {
      quoted = true;
    } else if (c == ',') {
      endCell();
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
      endRow();
    } else {
      cell.write(c);
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) endRow();
  return TablePreview(rows, truncated: truncated);
}

class _PreviewFailure implements Exception {
  const _PreviewFailure(this.message);
  final String message;
}

Archive _openZip(Uint8List bytes) {
  final archive = ZipDecoder().decodeBytes(bytes);
  if (archive.files.length > PreviewLimits.maxZipEntries) {
    throw const _PreviewFailure(
      'This document has too many parts to preview safely.',
    );
  }
  return archive;
}

String _entryText(Archive archive, String path) {
  ArchiveFile? entry;
  for (final file in archive.files) {
    if (file.isFile && file.name == path) {
      entry = file;
      break;
    }
  }
  if (entry == null) throw _PreviewFailure('The document has no "$path" part.');
  // Check the declared size first so a zip bomb is never inflated.
  if (entry.size > PreviewLimits.maxXmlBytes) {
    throw const _PreviewFailure(
      'This document is too large to preview safely.',
    );
  }
  final data = entry.content;
  if (data is! List<int> || data.length > PreviewLimits.maxXmlBytes) {
    throw const _PreviewFailure(
      'This document is too large to preview safely.',
    );
  }
  return utf8.decode(data, allowMalformed: true);
}

String _localName(XmlElement e) => e.name.local;

AttachmentPreview _docx(Uint8List bytes) {
  final archive = _openZip(bytes);
  final document = XmlDocument.parse(_entryText(archive, 'word/document.xml'));
  final paragraphs = <String>[];
  var total = 0;
  var truncated = false;
  for (final p in document.descendants.whereType<XmlElement>().where(
    (e) => _localName(e) == 'p',
  )) {
    if (paragraphs.length >= PreviewLimits.maxParagraphs ||
        total > PreviewLimits.maxTextChars) {
      truncated = true;
      break;
    }
    final line = StringBuffer();
    for (final node in p.descendants.whereType<XmlElement>()) {
      switch (_localName(node)) {
        case 't':
          line.write(node.innerText);
        case 'tab':
          line.write('\t');
        case 'br':
          line.write('\n');
      }
    }
    final text = line.toString();
    paragraphs.add(text);
    total += text.length;
  }
  final joined = paragraphs.join('\n');
  return TextPreview(
    joined.trim().isEmpty ? '(This document has no text.)' : joined,
    truncated: truncated,
  );
}

int _columnIndex(String ref) {
  var n = 0;
  for (final unit in ref.codeUnits) {
    if (unit >= 65 && unit <= 90) {
      n = n * 26 + (unit - 64);
    } else if (unit >= 97 && unit <= 122) {
      n = n * 26 + (unit - 96);
    } else {
      break;
    }
  }
  return n - 1;
}

AttachmentPreview _xlsx(Uint8List bytes) {
  final archive = _openZip(bytes);
  final shared = <String>[];
  if (archive.files.any((f) => f.isFile && f.name == 'xl/sharedStrings.xml')) {
    final doc = XmlDocument.parse(_entryText(archive, 'xl/sharedStrings.xml'));
    for (final si in doc.descendants.whereType<XmlElement>().where(
      (e) => _localName(e) == 'si',
    )) {
      if (shared.length >= 200000) break;
      shared.add(
        si.descendants
            .whereType<XmlElement>()
            .where((e) => _localName(e) == 't')
            .map((e) => e.innerText)
            .join(),
      );
    }
  }
  final sheet = XmlDocument.parse(
    _entryText(archive, 'xl/worksheets/sheet1.xml'),
  );
  final rows = <List<String>>[];
  var truncated = false;
  for (final row in sheet.descendants.whereType<XmlElement>().where(
    (e) => _localName(e) == 'row',
  )) {
    if (rows.length >= PreviewLimits.maxRows) {
      truncated = true;
      break;
    }
    final cells = <String>[];
    for (final c in row.children.whereType<XmlElement>().where(
      (e) => _localName(e) == 'c',
    )) {
      final ref = c.getAttribute('r') ?? '';
      var index = ref.isEmpty ? cells.length : _columnIndex(ref);
      if (index < 0) index = cells.length;
      if (index >= PreviewLimits.maxColumns) {
        truncated = true;
        continue;
      }
      while (cells.length < index) {
        cells.add('');
      }
      final type = c.getAttribute('t');
      String value;
      if (type == 'inlineStr') {
        value = c.descendants
            .whereType<XmlElement>()
            .where((e) => _localName(e) == 't')
            .map((e) => e.innerText)
            .join();
      } else {
        final v = c.children
            .whereType<XmlElement>()
            .where((e) => _localName(e) == 'v')
            .map((e) => e.innerText)
            .join();
        if (type == 's') {
          final at = int.tryParse(v);
          value = at != null && at >= 0 && at < shared.length ? shared[at] : '';
        } else if (type == 'b') {
          value = v == '1' ? 'TRUE' : 'FALSE';
        } else {
          value = v;
        }
      }
      if (value.length > PreviewLimits.maxCellChars)
        value = value.substring(0, PreviewLimits.maxCellChars);
      if (index < cells.length) {
        cells[index] = value;
      } else {
        cells.add(value);
      }
    }
    rows.add(cells);
  }
  return TablePreview(rows, truncated: truncated, sheetName: 'Sheet 1');
}

/// PDFs start with "%PDF-", possibly after a little junk (the spec allows up
/// to 1024 bytes before it).
bool _looksLikePdf(Uint8List bytes) {
  const magic = [0x25, 0x50, 0x44, 0x46, 0x2D];
  final end = bytes.length < 1024 ? bytes.length : 1024;
  for (var i = 0; i + magic.length <= end; i++) {
    var match = true;
    for (var j = 0; j < magic.length && match; j++) {
      match = bytes[i + j] == magic[j];
    }
    if (match) return true;
  }
  return false;
}
