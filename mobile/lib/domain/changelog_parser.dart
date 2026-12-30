/// 更新日志条目类型（与 Arke 风格 `CHANGELOG.md` 胶囊标签一致）。
enum ChangelogItemKind {
  added,
  changed,
  fixed,
  highlight,
  other,
}

/// 单条更新日志内容。
class ChangelogBullet {
  const ChangelogBullet({
    required this.kind,
    required this.text,
    this.title = '',
  });

  final ChangelogItemKind kind;
  final String text;
  final String title;

  String get badgeLabel => switch (kind) {
        ChangelogItemKind.added => '新增',
        ChangelogItemKind.changed => '变更',
        ChangelogItemKind.fixed => '修复',
        ChangelogItemKind.highlight => '重点',
        ChangelogItemKind.other => '',
      };
}

/// 更新日志中的模块分区（如「重点」「用起来不一样的地方」「用量与调用记录」）。
class ChangelogSection {
  const ChangelogSection({
    required this.title,
    required this.items,
  });

  final String title;
  final List<ChangelogBullet> items;
}

/// 单个版本的完整更新日志。
class ChangelogEntry {
  const ChangelogEntry({
    required this.version,
    this.date = '',
    this.sections = const [],
    this.rawNotes = '',
    this.fromRemote = false,
  });

  final String version;
  final String date;
  final List<ChangelogSection> sections;
  final String rawNotes;
  final bool fromRemote;

  String get normalizedVersion => normalizeChangelogVersion(version);
  String get tag => 'v$normalizedVersion';

  /// 供右下角新版本小通知展示的单行摘要。
  String get firstSummary {
    for (final s in sections) {
      for (final item in s.items) {
        if (item.title.isNotEmpty && item.text.isNotEmpty) {
          return '${item.title}：${item.text}';
        }
        if (item.text.isNotEmpty) {
          return item.text;
        }
      }
    }
    return '';
  }
}

/// 历史发布接口返回的原始单项。
class ReleaseHistoryItem {
  const ReleaseHistoryItem({
    required this.version,
    required this.tag,
    this.publishedAt,
    this.notes = '',
  });

  final String version;
  final String tag;
  final DateTime? publishedAt;
  final String notes;

  factory ReleaseHistoryItem.fromJson(Map<String, dynamic> json) {
    final rawMs = json['published_at_ms'];
    DateTime? publishedAt;
    if (rawMs is num && rawMs.toInt() > 0) {
      publishedAt = DateTime.fromMillisecondsSinceEpoch(rawMs.toInt());
    }
    return ReleaseHistoryItem(
      version: '${json['version'] ?? ''}'.trim(),
      tag: '${json['tag'] ?? ''}'.trim(),
      publishedAt: publishedAt,
      notes: '${json['notes'] ?? ''}'.trim(),
    );
  }
}

/// 规范化版本号（去除 `v` 前缀与 `+build` 后缀）。
String normalizeChangelogVersion(String raw) {
  var clean = raw.trim();
  if (clean.startsWith('v') || clean.startsWith('V')) {
    clean = clean.substring(1);
  }
  final plusIdx = clean.indexOf('+');
  if (plusIdx > 0) {
    clean = clean.substring(0, plusIdx);
  }
  return clean.trim();
}

int compareChangelogVersionDesc(String a, String b) {
  final pa = normalizeChangelogVersion(a).split('.');
  final pb = normalizeChangelogVersion(b).split('.');
  final maxLen = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < maxLen; i++) {
    final va = i < pa.length ? int.tryParse(pa[i].split('-').first) ?? 0 : 0;
    final vb = i < pb.length ? int.tryParse(pb[i].split('-').first) ?? 0 : 0;
    if (va != vb) return vb.compareTo(va);
  }
  return 0;
}

ChangelogBullet _parseBulletLine(String line, {required bool isHighlight}) {
  final clean = line.trim().replaceFirst(RegExp(r'^[-*]\s+'), '').trim();
  if (isHighlight || clean.startsWith('**')) {
    final m = RegExp(r'^\*\*(.+?)\*\*\s*[：:]\s*(.+)$').firstMatch(clean);
    if (m != null) {
      return ChangelogBullet(
        kind: ChangelogItemKind.highlight,
        title: m.group(1)!.trim(),
        text: m.group(2)!.trim(),
      );
    }
  }
  final tagged = RegExp(r'^`(新增|变更|修复|New|Changed|Fixed)`\s+(.+)$')
      .firstMatch(clean);
  if (tagged != null) {
    final rawTag = tagged.group(1)!;
    final kind = switch (rawTag) {
      '新增' || 'New' => ChangelogItemKind.added,
      '变更' || 'Changed' => ChangelogItemKind.changed,
      '修复' || 'Fixed' => ChangelogItemKind.fixed,
      _ => ChangelogItemKind.other,
    };
    return ChangelogBullet(kind: kind, text: tagged.group(2)!.trim());
  }
  return ChangelogBullet(kind: ChangelogItemKind.other, text: clean);
}

List<ChangelogSection> _parseSections(List<String> bodyLines) {
  final sections = <ChangelogSection>[];
  var currentTitle = '更新内容';
  var currentItems = <ChangelogBullet>[];

  void flush() {
    if (currentItems.isNotEmpty) {
      sections.add(
        ChangelogSection(
          title: currentTitle,
          items: List.unmodifiable(currentItems),
        ),
      );
      currentItems = <ChangelogBullet>[];
    }
  }

  for (final raw in bodyLines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    // GitHub Release 正文底部附带的资产清单与安装脚本不重复塞进应用内更新日志。
    if (line.startsWith('### 本版资产') || line.startsWith('### 安装入口')) {
      break;
    }
    if (line.startsWith('### ')) {
      flush();
      currentTitle = line.substring(4).trim();
      continue;
    }
    if (line.startsWith('- ') || line.startsWith('* ')) {
      currentItems.add(
        _parseBulletLine(
          line,
          isHighlight: currentTitle == '重点' || currentTitle == 'Highlights',
        ),
      );
    }
  }
  flush();
  return sections;
}

/// 解析 Arke 风格 `CHANGELOG.md` 文本为结构化版本列表。
List<ChangelogEntry> parseChangelogMarkdown(String markdown) {
  final entries = <ChangelogEntry>[];
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  String? curVer;
  var curDate = '';
  var curBody = <String>[];

  void flush() {
    final ver = curVer;
    if (ver == null || ver.isEmpty) return;
    entries.add(
      ChangelogEntry(
        version: ver,
        date: curDate,
        sections: _parseSections(curBody),
        rawNotes: curBody.join('\n').trim(),
      ),
    );
    curVer = null;
    curDate = '';
    curBody = <String>[];
  }

  final headRe = RegExp(r'^##\s+v?(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)(?:\s*\(([^)]+)\))?\s*$');
  for (final line in lines) {
    final m = headRe.firstMatch(line.trim());
    if (m != null) {
      flush();
      curVer = normalizeChangelogVersion(m.group(1)!);
      curDate = (m.group(2) ?? '').trim();
    } else if (curVer != null) {
      curBody.add(line);
    }
  }
  flush();
  return entries;
}

/// 解析单条 GitHub Release 正文为结构化版本条目。
ChangelogEntry parseSingleReleaseNotes({
  required String version,
  required String notes,
  DateTime? publishedAt,
  bool fromRemote = true,
}) {
  final cleanVer = normalizeChangelogVersion(version);
  final dateStr = publishedAt == null
      ? ''
      : '${publishedAt.year.toString().padLeft(4, '0')}-${publishedAt.month.toString().padLeft(2, '0')}-${publishedAt.day.toString().padLeft(2, '0')}';
  final bodyLines = notes.replaceAll('\r\n', '\n').split('\n');
  final filtered = bodyLines.where((l) {
    final t = l.trim();
    return !RegExp(r'^##\s+v?\d+\.\d+\.\d+').hasMatch(t);
  }).toList();
  return ChangelogEntry(
    version: cleanVer,
    date: dateStr,
    sections: _parseSections(filtered),
    rawNotes: notes.trim(),
    fromRemote: fromRemote,
  );
}

/// 提取远端发布说明中的第一条简明摘要，供右下角新版本提醒卡片展示。
String changelogFirstSummary(String notes) {
  if (notes.trim().isEmpty) return '';
  return parseSingleReleaseNotes(version: '0.0.0', notes: notes).firstSummary;
}

/// 合并内置离线日志与远端历史发布（优先保留结构更丰富的条目，按版本号降序）。
List<ChangelogEntry> mergeChangelogEntries({
  required List<ChangelogEntry> bundled,
  List<ReleaseHistoryItem> remote = const [],
  ChangelogEntry? pendingUpdate,
}) {
  final byVer = <String, ChangelogEntry>{};
  for (final e in bundled) {
    byVer[e.normalizedVersion] = e;
  }
  for (final r in remote) {
    final key = normalizeChangelogVersion(r.version.isNotEmpty ? r.version : r.tag);
    if (key.isEmpty || r.notes.trim().isEmpty) continue;
    final parsed = parseSingleReleaseNotes(
      version: key,
      notes: r.notes,
      publishedAt: r.publishedAt,
    );
    final existing = byVer[key];
    if (existing == null ||
        (existing.sections.isEmpty && parsed.sections.isNotEmpty)) {
      byVer[key] = parsed;
    }
  }
  if (pendingUpdate != null && pendingUpdate.normalizedVersion.isNotEmpty) {
    final key = pendingUpdate.normalizedVersion;
    final existing = byVer[key];
    if (existing == null ||
        (existing.sections.isEmpty && pendingUpdate.sections.isNotEmpty)) {
      byVer[key] = pendingUpdate;
    }
  }
  final out = byVer.values.toList()
    ..sort((a, b) => compareChangelogVersionDesc(a.version, b.version));
  return out;
}
