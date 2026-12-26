import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/viewer/attachment_preview.dart';

Uint8List zip(Map<String, String> files) {
  final archive = Archive();
  files.forEach((name, text) {
    final data = utf8.encode(text);
    archive.addFile(ArchiveFile(name, data.length, data));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  test('plain text and markdown are shown as text', () {
    final p = previewAttachment(
      'notes.md',
      'text/markdown',
      Uint8List.fromList(utf8.encode('# Title\nbody')),
    );
    expect(p, isA<TextPreview>());
    expect((p as TextPreview).text, contains('Title'));
  });

  test('long text is cut and flagged', () {
    final p =
        previewAttachment(
              'big.txt',
              'text/plain',
              Uint8List.fromList(utf8.encode('a' * 500000)),
            )
            as TextPreview;
    expect(p.truncated, isTrue);
    expect(p.text.length, PreviewLimits.maxTextChars);
  });

  test('a binary file renamed .txt is not dumped as text', () {
    final bytes = Uint8List.fromList([0x50, 0x4B, 0, 0, 1, 2, 3, 0, 0, 9]);
    final p = previewAttachment('x.txt', 'text/plain', bytes) as TextPreview;
    expect(p.text, contains('binary'));
  });

  test('images are recognised by content, not by the name', () {
    final png = Uint8List.fromList([
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
      0,
      0,
    ]);
    expect(
      previewAttachment('photo.txt', 'text/plain', png),
      isA<ImagePreview>(),
    );
    expect(
      previewAttachment(
        'fake.png',
        'image/png',
        Uint8List.fromList(utf8.encode('not an image')),
      ),
      isNot(isA<ImagePreview>()),
    );
  });

  test('pdf goes to the page renderer only when it is a real, bounded PDF', () {
    final pdf = Uint8List.fromList(utf8.encode('%PDF-1.7\n...'));
    expect(
      previewAttachment('a.pdf', 'application/pdf', pdf),
      isA<PdfPreview>(),
    );
    expect(
      previewAttachment('a.bin', 'application/pdf', pdf),
      isA<PdfPreview>(),
      reason: 'by mime type',
    );
    expect(
      previewAttachment('a.pdf', '', Uint8List.fromList(utf8.encode('hello'))),
      isA<UnsupportedPreview>(),
    );
    final big = Uint8List(PreviewLimits.maxPdfBytes + 1)
      ..setAll(0, utf8.encode('%PDF-'));
    expect(previewAttachment('a.pdf', '', big), isA<UnsupportedPreview>());
  });

  test('svg and fake pdfs are not rendered', () {
    final svg = Uint8List.fromList(
      utf8.encode('<svg><script>alert(1)</script></svg>'),
    );
    expect(
      previewAttachment('a.svg', 'image/svg+xml', svg),
      isA<UnsupportedPreview>(),
    );
    expect(
      previewAttachment('a.pdf', 'application/pdf', Uint8List(10)),
      isA<UnsupportedPreview>(),
    );
  });

  test('csv handles quotes, commas, doubled quotes and newlines in cells', () {
    final t = parseCsv('name,note\r\n"Smith, J","said ""hi""\nthere"\n');
    expect(t.rows, [
      ['name', 'note'],
      ['Smith, J', 'said "hi"\nthere'],
    ]);
  });

  test('csv is bounded in rows, columns and cell size', () {
    final many = List.generate(2000, (i) => 'r$i,${'x' * 2000}').join('\n');
    final t = parseCsv(many);
    expect(t.rows.length, PreviewLimits.maxRows);
    expect(t.truncated, isTrue);
    expect(t.rows.first[1].length, PreviewLimits.maxCellChars);
    final wide = parseCsv(List.generate(200, (i) => 'c$i').join(','));
    expect(wide.rows.single.length, PreviewLimits.maxColumns);
    expect(wide.truncated, isTrue);
  });

  test('docx text is extracted from document.xml', () {
    final bytes = zip({
      'word/document.xml':
          '<w:document xmlns:w="x"><w:body>'
          '<w:p><w:r><w:t>Hello</w:t></w:r><w:r><w:tab/><w:t>world</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>Second &amp; last</w:t></w:r></w:p></w:body></w:document>',
    });
    final p = previewAttachment('letter.docx', '', bytes) as TextPreview;
    expect(p.text, 'Hello\tworld\nSecond & last');
  });

  test('xlsx cells resolve shared strings, numbers, booleans and gaps', () {
    final bytes = zip({
      'xl/sharedStrings.xml':
          '<sst xmlns="x"><si><t>Item</t></si><si><r><t>Qty</t></r></si><si><t>Bolts</t></si></sst>',
      'xl/worksheets/sheet1.xml':
          '<worksheet xmlns="x"><sheetData>'
          '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>'
          '<row r="2"><c r="A2" t="s"><v>2</v></c><c r="C2"><v>42</v></c></row>'
          '<row r="3"><c r="A3" t="b"><v>1</v></c><c r="B3" t="inlineStr"><is><t>inline</t></is></c></row>'
          '</sheetData></worksheet>',
    });
    final p = previewAttachment('stock.xlsx', '', bytes) as TablePreview;
    expect(p.rows, [
      ['Item', 'Qty'],
      ['Bolts', '', '42'],
      ['TRUE', 'inline'],
    ]);
  });

  test(
    'a shared-string index outside the table gives an empty cell, not a crash',
    () {
      final bytes = zip({
        'xl/worksheets/sheet1.xml':
            '<worksheet><sheetData><row><c r="A1" t="s"><v>99</v></c></row></sheetData></worksheet>',
      });
      expect(
        (previewAttachment('x.xlsx', '', bytes) as TablePreview).rows.single,
        [''],
      );
    },
  );

  test('an oversized XML part is refused without being inflated', () {
    final huge =
        '<w:document xmlns:w="x">${'<w:p/>' * 2000000}</w:document>'; // ~12 MB of text
    final bytes = zip({'word/document.xml': huge});
    expect(
      previewAttachment('bomb.docx', '', bytes),
      isA<UnsupportedPreview>(),
    );
  });

  test('corrupt or foreign zip files give a message, not an exception', () {
    expect(
      previewAttachment('x.docx', '', Uint8List.fromList(List.filled(64, 7))),
      isA<UnsupportedPreview>(),
    );
    expect(
      previewAttachment('x.docx', '', zip({'other.txt': 'hi'})),
      isA<UnsupportedPreview>(),
    );
    expect(
      previewAttachment(
        'x.xlsx',
        '',
        zip({'xl/worksheets/sheet1.xml': '<oops'}),
      ),
      isA<UnsupportedPreview>(),
    );
  });

  test('xml entity tricks are not expanded', () {
    final evil = zip({
      'word/document.xml':
          '<?xml version="1.0"?><!DOCTYPE d [<!ENTITY a "AAAAAAAAAA"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">]>'
          '<w:document xmlns:w="x"><w:body><w:p><w:r><w:t>&b;</w:t></w:r></w:p></w:body></w:document>',
    });
    final p = previewAttachment('e.docx', '', evil);
    // Either refused or shown without exponential growth; never hangs or explodes.
    if (p is TextPreview) expect(p.text.length, lessThan(1000));
  });
}
