import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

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

Future<Directory> _resolveExportDirectory() async {
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    try {
      final dl = await getDownloadsDirectory();
      if (dl != null && await dl.exists()) return dl;
    } catch (_) {}
    try {
      return await getApplicationDocumentsDirectory();
    } catch (_) {}
    return getTemporaryDirectory();
  }

  if (Platform.isAndroid) {
    final publicDownload = Directory('/storage/emulated/0/Download');
    try {
      if (await publicDownload.exists()) {
        final probe = File(
          '${publicDownload.path}/.qingya_probe_${DateTime.now().microsecondsSinceEpoch}',
        );
        await probe.writeAsBytes(const <int>[], flush: true);
        await probe.delete();
        return publicDownload;
      }
    } catch (_) {}
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) return ext;
    } catch (_) {}
  }

  try {
    return await getApplicationDocumentsDirectory();
  } catch (_) {
    return getTemporaryDirectory();
  }
}

Future<SproutCardExportResult> saveSproutCardPng(
  Uint8List pngBytes, {
  required String fileName,
}) async {
  final dir = await _resolveExportDirectory();
  if (!await dir.exists()) {
    await dir.create(recursive: true);
  }
  final safeName = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  final sep = Platform.pathSeparator;
  final path = dir.path.endsWith(sep)
      ? '${dir.path}$safeName'
      : '${dir.path}$sep$safeName';
  final file = File(path);
  await file.writeAsBytes(pngBytes, flush: true);
  return SproutCardExportResult(
    savedPath: file.path,
    canRevealInFolder:
        Platform.isWindows || Platform.isMacOS || Platform.isLinux,
  );
}

Future<bool> revealExportedSproutCard(String savedPath) async {
  try {
    if (Platform.isWindows) {
      await Process.run('explorer.exe', ['/select,', savedPath]);
      return true;
    }
    if (Platform.isMacOS) {
      await Process.run('open', ['-R', savedPath]);
      return true;
    }
    if (Platform.isLinux) {
      await Process.run('xdg-open', [File(savedPath).parent.path]);
      return true;
    }
  } catch (_) {}
  return false;
}
