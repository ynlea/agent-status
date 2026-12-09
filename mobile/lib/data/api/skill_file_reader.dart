import 'dart:typed_data';

import 'skill_file_reader_stub.dart'
    if (dart.library.io) 'skill_file_reader_io.dart' as impl;

/// 读取本地技能归档文件字节（仅桌面端 IO 环境可用，超限时抛出异常）。
Future<Uint8List> readLocalSkillArchiveBytes(
  String path, {
  required int maxBytes,
}) {
  return impl.readLocalSkillArchiveBytes(path, maxBytes: maxBytes);
}
