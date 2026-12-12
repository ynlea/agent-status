import 'dart:convert';
import 'dart:typed_data';

/// 技能打包排除目录/文件名（与服务端 `internal/skills/bundle.go` 保持一致）。
const Set<String> _kExcludedEntryNames = {
  '.git',
  '.hg',
  '.svn',
  'node_modules',
  '__pycache__',
  '.ds_store',
  'thumbs.db',
  '__macosx',
};

/// 判断相对路径片段是否应在技能归档打包时被过滤。
bool shouldExcludeLocalSkillEntry(String name) {
  final lower = name.trim().toLowerCase();
  return lower.isEmpty || _kExcludedEntryNames.contains(lower);
}

/// 纯 Dart POSIX USTAR + PAX TAR 编码器（无第三方依赖，兼容 Go `archive/tar` 严格解包校验）。
class LocalSkillTarEntry {
  const LocalSkillTarEntry({
    required this.relativePath,
    required this.bytes,
    this.mode = 0x1A4, // 0644
  });

  /// POSIX 风格相对路径（如 `SKILL.md`、`references/guide.md`）。
  final String relativePath;
  final Uint8List bytes;
  final int mode;
}

/// 将有序文件条目编码为标准 POSIX USTAR/PAX `.tar` 字节流。
Uint8List encodeLocalSkillTar(List<LocalSkillTarEntry> entries) {
  final sorted = List<LocalSkillTarEntry>.from(entries)
    ..sort((a, b) => a.relativePath.compareTo(b.relativePath));

  final out = BytesBuilder(copy: false);
  for (final entry in sorted) {
    final normPath = entry.relativePath
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'^\./+'), '')
        .replaceFirst(RegExp(r'^/+'), '');
    if (normPath.isEmpty ||
        normPath == '.' ||
        normPath == '..' ||
        normPath.contains('../') ||
        normPath.endsWith('/..')) {
      throw ArgumentError('非法归档相对路径: ${entry.relativePath}');
    }

    final pathBytes = utf8.encode(normPath);
    final isAscii = pathBytes.every((b) => b < 0x80);
    // 路径超 100 字节或包含非 ASCII 字符时写入 PAX 扩展头（typeflag='x'），保证 Go archive/tar 无损还原路径。
    if (pathBytes.length > 100 || !isAscii) {
      final paxPayload = _buildPaxPathRecord(normPath);
      final paxHeader = _buildTarHeader(
        nameBytes: _asciiTruncate('PaxHeader/${_safeAsciiBasename(normPath)}', 99),
        mode: 0x1A4,
        size: paxPayload.length,
        typeFlag: 0x78, // 'x'
      );
      out.add(paxHeader);
      out.add(paxPayload);
      _appendTarPadding(out, paxPayload.length);
    }

    final headerNameBytes = (pathBytes.length <= 100 && isAscii)
        ? pathBytes
        : _asciiTruncate(normPath, 99);
    final safeMode = (entry.mode & 0x49) != 0 ? 0x1ED : 0x1A4; // 0755 or 0644
    final fileHeader = _buildTarHeader(
      nameBytes: headerNameBytes,
      mode: safeMode,
      size: entry.bytes.length,
      typeFlag: 0x30, // '0' regular file
    );
    out.add(fileHeader);
    if (entry.bytes.isNotEmpty) {
      out.add(entry.bytes);
      _appendTarPadding(out, entry.bytes.length);
    }
  }

  // TAR 结束标记：两个 512 字节全零块。
  out.add(Uint8List(1024));
  return out.takeBytes();
}

Uint8List _buildPaxPathRecord(String path) {
  final body = ' path=$path\n';
  final bodyBytes = utf8.encode(body);
  var totalLen = bodyBytes.length + 1;
  while (true) {
    final lenPrefix = '$totalLen';
    final nextLen = lenPrefix.length + bodyBytes.length;
    if (nextLen == totalLen) {
      return Uint8List.fromList([...utf8.encode(lenPrefix), ...bodyBytes]);
    }
    totalLen = nextLen;
  }
}

Uint8List _buildTarHeader({
  required List<int> nameBytes,
  required int mode,
  required int size,
  required int typeFlag,
}) {
  final header = Uint8List(512);
  _writeBytes(header, 0, nameBytes, 100);
  _writeOctal(header, 100, 8, mode);
  _writeOctal(header, 108, 8, 0); // uid
  _writeOctal(header, 116, 8, 0); // gid
  _writeOctal(header, 124, 12, size);
  _writeOctal(header, 136, 12, 0); // 固定 mtime=0，保持归档确定性
  // 计算校验和前先将 148..155 填充为空格
  for (var i = 148; i < 156; i++) {
    header[i] = 0x20;
  }
  header[156] = typeFlag;
  // POSIX USTAR 魔数 "ustar\0" + 版本 "00"
  _writeBytes(header, 257, const [0x75, 0x73, 0x74, 0x61, 0x72, 0x00], 6);
  _writeBytes(header, 263, const [0x30, 0x30], 2);

  var checksum = 0;
  for (var i = 0; i < 512; i++) {
    checksum += header[i];
  }
  final chkStr = checksum.toRadixString(8).padLeft(6, '0');
  _writeBytes(header, 148, ascii.encode(chkStr), 6);
  header[154] = 0;
  header[155] = 0x20;
  return header;
}

void _writeBytes(Uint8List dst, int offset, List<int> src, int maxLen) {
  final n = src.length < maxLen ? src.length : maxLen;
  for (var i = 0; i < n; i++) {
    dst[offset + i] = src[i];
  }
}

void _writeOctal(Uint8List dst, int offset, int width, int value) {
  final digits = value.toRadixString(8);
  final maxDigits = width - 1;
  final padded = digits.length >= maxDigits
      ? digits.substring(digits.length - maxDigits)
      : digits.padLeft(maxDigits, '0');
  _writeBytes(dst, offset, ascii.encode(padded), maxDigits);
  dst[offset + maxDigits] = 0;
}

void _appendTarPadding(BytesBuilder out, int length) {
  final rem = length % 512;
  if (rem != 0) {
    out.add(Uint8List(512 - rem));
  }
}

List<int> _asciiTruncate(String input, int maxLen) {
  final out = <int>[];
  for (final code in input.codeUnits) {
    final c = (code >= 0x20 && code <= 0x7E) ? code : 0x5F; // '_'
    out.add(c);
    if (out.length >= maxLen) break;
  }
  return out;
}

String _safeAsciiBasename(String path) {
  final base = path.split('/').last;
  return base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
}
