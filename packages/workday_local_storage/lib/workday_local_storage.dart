import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter/services.dart';

/// Native file-policy helpers. If the native method is unavailable, the
/// caller receives a MissingPluginException and must not silently continue
/// when a policy is mandatory for the selected platform.
class WorkdayLocalStorage {
  static const MethodChannel _channel =
      MethodChannel('workday_continuity/native_storage');

  static Future<void> excludeDirectoryFromBackup(String directoryPath) async {
    await _channel.invokeMethod<void>(
      'excludeDirectoryFromBackup',
      {'path': directoryPath},
    );
  }
}

/// An open PDF, rendered page by page by the operating system's own PDF
/// engine (PDFKit on Apple platforms, PdfRenderer on Android). Pages come
/// back as PNG images only; nothing in the PDF is run. Call [close] when done.
class NativePdf {
  NativePdf._(this._handle, this.pageCount, this.pageSizes);

  static const MethodChannel _channel = MethodChannel('workday_continuity/pdf');

  final int _handle;

  /// Pages in the file. Only the first [pageSizes].length can be shown.
  final int pageCount;

  /// Width and height in points of each page that can be shown.
  final List<Size> pageSizes;

  static Future<NativePdf> open(Uint8List bytes) async {
    final reply = await _channel.invokeMapMethod<String, Object?>('open', {
      'bytes': bytes,
    });
    final handle = reply?['handle'];
    final count = reply?['pageCount'];
    final raw = reply?['sizes'];
    if (handle is! int || count is! int || raw is! List) {
      throw PlatformException(code: 'INVALID_PDF');
    }
    final sizes = <Size>[
      for (var i = 0; i + 1 < raw.length; i += 2)
        Size((raw[i] as num).toDouble(), (raw[i + 1] as num).toDouble()),
    ];
    return NativePdf._(handle, count, sizes);
  }

  /// PNG of page [index] (0-based), [widthPx] pixels wide (capped natively).
  Future<Uint8List> render(int index, int widthPx) async {
    final png = await _channel.invokeMethod<Uint8List>('render', {
      'handle': _handle,
      'page': index,
      'width': widthPx,
    });
    if (png == null) throw PlatformException(code: 'RENDER_FAILED');
    return png;
  }

  Future<void> close() =>
      _channel.invokeMethod<void>('close', {'handle': _handle});
}
