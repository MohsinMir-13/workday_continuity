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
