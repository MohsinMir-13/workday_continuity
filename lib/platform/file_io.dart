import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:url_launcher/url_launcher.dart';

/// All plugin-specific file and URL handling lives here so a plugin API change
/// only touches one file.
class PickedFile {
  const PickedFile(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
}

class FileIo {
  /// Lets the user choose files to attach. Files are read into memory (the app
  /// limits attachments to 20 MB) so no plaintext copy stays on disk.
  static Future<List<PickedFile>> pickFiles({bool multiple = true}) async {
    final files = multiple
        ? await FilePicker.pickFiles()
        : [?await FilePicker.pickFile()];
    return [
      for (final file in files) PickedFile(file.name, await file.readAsBytes()),
    ];
  }

  /// Saves bytes where the user chooses. Returns false if cancelled.
  /// The plugin writes [bytes] itself on every platform.
  static Future<bool> saveFile({
    required String suggestedName,
    required Uint8List bytes,
  }) async {
    final uri = await FilePicker.saveFile(
      dialogTitle: 'Save',
      fileName: suggestedName,
      bytes: bytes,
    );
    return uri != null;
  }

  /// Opens http(s) links only.
  static Future<bool> openWebLink(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https'))
      return false;
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

String guessMime(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final extension = dot < 0 ? '' : fileName.substring(dot + 1).toLowerCase();
  return switch (extension) {
    'pdf' => 'application/pdf',
    'doc' => 'application/msword',
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls' => 'application/vnd.ms-excel',
    'xlsx' =>
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt' => 'application/vnd.ms-powerpoint',
    'pptx' =>
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'txt' || 'md' => 'text/plain',
    'csv' => 'text/csv',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'm4a' => 'audio/mp4',
    'mp3' => 'audio/mpeg',
    'wav' => 'audio/wav',
    _ => 'application/octet-stream',
  };
}
