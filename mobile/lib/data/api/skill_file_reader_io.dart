import 'dart:io';
import 'dart:typed_data';

Future<Uint8List> readLocalSkillArchiveBytes(
  String path, {
  required int maxBytes,
}) async {
  final file = File(path.trim());
  if (!await file.exists()) {
    throw StateError('未找到本地归档文件：$path');
  }
  final len = await file.length();
  if (len <= 0) {
    throw StateError('归档文件为空：$path');
  }
  if (len > maxBytes) {
    throw StateError('归档体积超过上限（最大 ${(maxBytes / (1024 * 1024)).toStringAsFixed(0)} MiB）');
  }
  return file.readAsBytes();
}
