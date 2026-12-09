import 'dart:typed_data';

Future<Uint8List> readLocalSkillArchiveBytes(
  String path, {
  required int maxBytes,
}) async {
  throw UnsupportedError('当前环境不支持直接读取本地文件路径，请在轻芽桌面端操作。');
}
