import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/viewer/pdf_pages_view.dart';

// 1×1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

void main() {
  const channel = MethodChannel('workday_continuity/pdf');
  final calls = <MethodCall>[];

  void fake(Future<Object?> Function(MethodCall) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) {
          calls.add(call);
          return handler(call);
        });
  }

  setUp(calls.clear);
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  Widget host() => MaterialApp(
    home: Scaffold(
      body: PdfPagesView(bytes: Uint8List(8), onSave: () {}),
    ),
  );

  testWidgets('pages are rendered on demand and the document is closed', (
    tester,
  ) async {
    fake(
      (call) async => switch (call.method) {
        'open' => {
          'handle': 7,
          'pageCount': 600,
          'sizes': [
            for (var i = 0; i < 500; i++) ...[612.0, 792.0],
          ],
        },
        'render' => _png,
        _ => null,
      },
    );
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    final renders = calls.where((c) => c.method == 'render').toList();
    expect(renders, isNotEmpty);
    expect(renders.length, lessThan(10), reason: 'only visible pages');
    expect((renders.first.arguments as Map)['handle'], 7);
    expect(find.bySemanticsLabel('Page 1 of 600'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    expect(calls.last.method, 'close');
  });

  testWidgets('a locked PDF explains itself and offers saving', (tester) async {
    fake((call) async => throw PlatformException(code: 'LOCKED'));
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(find.text('This PDF is protected by a password.'), findsOneWidget);
    expect(find.text('Save a decrypted copy'), findsOneWidget);
  });

  testWidgets('without the native side it falls back to saving', (
    tester,
  ) async {
    fake((call) async => throw MissingPluginException());
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(
      find.text('PDF preview is not available on this platform.'),
      findsOneWidget,
    );
  });
}
