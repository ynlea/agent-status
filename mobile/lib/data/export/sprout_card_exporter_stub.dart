import 'dart:typed_data';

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
  throw UnsupportedError('当前运行环境暂不支持直接导出图片文件');
}

Future<bool> revealExportedSproutCard(String savedPath) async => false;
