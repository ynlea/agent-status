import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

@JS('document.createElement')
external _JSAnchorElement _createElement(String tag);

extension type _JSAnchorElement._(JSObject _) implements JSObject {
  external set href(String value);
  external set download(String value);
  external void click();
}

class SproutCardExportResult {
  const SproutCardExportResult({
    required this.savedPath,
    this.downloadedInBrowser = false,
    this.canRevealInFolder = false,
  });

  final String savedPath;
  final bool downloadedInBrowser;
  final bool canRevealInFolder;
}

Future<SproutCardExportResult> saveSproutCardPng(
  Uint8List pngBytes, {
  required String fileName,
}) async {
  final safeName = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  final b64 = base64Encode(pngBytes);
  final anchor = _createElement('a')
    ..href = 'data:image/png;base64,$b64'
    ..download = safeName;
  anchor.click();
  return SproutCardExportResult(
    savedPath: safeName,
    downloadedInBrowser: true,
  );
}

Future<bool> revealExportedSproutCard(String savedPath) async => false;
