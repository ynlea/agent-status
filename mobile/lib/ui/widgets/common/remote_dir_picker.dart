import 'dart:async';

import 'package:flutter/material.dart';

import '../../../theme/qingya_theme.dart';
import 'glass_surface.dart';
import 'qingya_form_widgets.dart';

/// 远程目录快捷入口（如主目录、根目录、Windows 盘符）。
class RemoteDirShortcut {
  const RemoteDirShortcut({
    required this.label,
    required this.path,
  });

  final String label;
  final String path;

  factory RemoteDirShortcut.fromJson(Map<String, dynamic> json) {
    return RemoteDirShortcut(
      label: '${json['label'] ?? ''}'.trim(),
      path: '${json['path'] ?? ''}'.trim(),
    );
  }
}

/// 单个远程子目录条目。
class RemoteDirEntry {
  const RemoteDirEntry({
    required this.name,
    required this.path,
  });

  final String name;
  final String path;

  factory RemoteDirEntry.fromJson(Map<String, dynamic> json) {
    return RemoteDirEntry(
      name: '${json['name'] ?? ''}'.trim(),
      path: '${json['path'] ?? ''}'.trim(),
    );
  }
}

/// 远程 `fs_list_dirs` 返回的目录浏览结果。
class RemoteDirListing {
  const RemoteDirListing({
    required this.currentPath,
    this.parentPath,
    this.shortcuts = const [],
    this.entries = const [],
    this.truncated = false,
  });

  final String currentPath;
  final String? parentPath;
  final List<RemoteDirShortcut> shortcuts;
  final List<RemoteDirEntry> entries;
  final bool truncated;

  factory RemoteDirListing.fromJson(Map<String, dynamic> json) {
    final rawShortcuts = json['shortcuts'];
    final rawEntries = json['entries'];
    final parent = '${json['parent_path'] ?? ''}'.trim();
    return RemoteDirListing(
      currentPath: '${json['current_path'] ?? ''}'.trim(),
      parentPath: parent.isEmpty ? null : parent,
      shortcuts: [
        if (rawShortcuts is List)
          for (final item in rawShortcuts)
            if (item is Map)
              RemoteDirShortcut.fromJson(item.cast<String, dynamic>()),
      ],
      entries: [
        if (rawEntries is List)
          for (final item in rawEntries)
            if (item is Map)
              RemoteDirEntry.fromJson(item.cast<String, dynamic>()),
      ],
      truncated: json['truncated'] == true,
    );
  }
}

/// 远程目录浏览选择回调签名。
typedef RemoteDirLoader = Future<RemoteDirListing> Function({
  String path,
  bool showHidden,
});

/// 弹出轻量级远程目录浏览弹窗（适配深浅双主题）。
Future<String?> showRemoteDirectoryPickerSheet(
  BuildContext context, {
  required String machineName,
  required RemoteDirLoader loadDirectories,
  String initialPath = '',
  String title = '浏览机器目录',
}) {
  return showQingyaAdaptiveSheet<String>(
    context: context,
    desktopMaxWidth: 560,
    mobileHeightFactor: 0.86,
    expandMobileHeight: true,
    builder: (_) => _RemoteDirectoryPickerSheet(
      machineName: machineName,
      initialPath: initialPath,
      title: title,
      loadDirectories: loadDirectories,
    ),
  );
}

class _RemoteDirectoryPickerSheet extends StatefulWidget {
  const _RemoteDirectoryPickerSheet({
    required this.machineName,
    required this.initialPath,
    required this.title,
    required this.loadDirectories,
  });

  final String machineName;
  final String initialPath;
  final String title;
  final RemoteDirLoader loadDirectories;

  @override
  State<_RemoteDirectoryPickerSheet> createState() =>
      _RemoteDirectoryPickerSheetState();
}

class _RemoteDirectoryPickerSheetState
    extends State<_RemoteDirectoryPickerSheet> {
  final _pathCtrl = TextEditingController();
  bool _loading = true;
  bool _showHidden = false;
  int _requestSeq = 0;
  String? _error;
  RemoteDirListing? _listing;

  @override
  void initState() {
    super.initState();
    _pathCtrl.text = widget.initialPath.trim();
    unawaited(_load(path: widget.initialPath.trim()));
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    super.dispose();
  }

  Future<void> _load({required String path}) async {
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.loadDirectories(
        path: path,
        showHidden: _showHidden,
      );
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _listing = res;
        _pathCtrl.text = res.currentPath;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final listing = _listing;
    final currentPath = listing?.currentPath ?? _pathCtrl.text.trim();
    final parentPath = listing?.parentPath;

    return QingyaModalScaffold(
      title: '${widget.title} · ${widget.machineName}',
      subtitle: '点击文件夹进入子目录，定位到项目根目录后点击确认选择',
      scrollable: false,
      bodyPadding: EdgeInsets.zero,
      errorText: _error,
      confirmLabel: '选择当前目录',
      confirmIcon: Icons.check_rounded,
      onConfirm: currentPath.isEmpty
          ? null
          : () => Navigator.of(context).pop(currentPath),
      footerLeading: Align(
        alignment: Alignment.centerLeft,
        child: InkWell(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          onTap: () {
            setState(() => _showHidden = !_showHidden);
            unawaited(_load(path: currentPath));
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _showHidden
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_outlined,
                  size: 15,
                  color: _showHidden ? c.primary : c.textTertiary,
                ),
                const SizedBox(width: 5),
                Text(
                  '显示隐藏目录',
                  style: TextStyle(
                    fontSize: 12,
                    color: _showHidden ? c.primary : c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 路径输入与快捷导航栏
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
            child: Row(
              children: [
                IconButton(
                  tooltip: '返回上级目录',
                  visualDensity: VisualDensity.compact,
                  onPressed: (_loading || parentPath == null)
                      ? null
                      : () => unawaited(_load(path: parentPath)),
                  icon: Icon(
                    Icons.arrow_upward_rounded,
                    size: 18,
                    color: parentPath == null ? c.textTertiary : c.textPrimary,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: SizedBox(
                    height: 34,
                    child: TextField(
                      controller: _pathCtrl,
                      onSubmitted: (v) => unawaited(_load(path: v.trim())),
                      style: qingyaMonoStyle(
                        size: 12,
                        color: c.textPrimary,
                        tabular: false,
                      ),
                      decoration: InputDecoration(
                        hintText: '输入路径后回车跳转…',
                        hintStyle: TextStyle(
                          fontSize: 12,
                          color: c.textTertiary,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 0,
                        ),
                        filled: true,
                        fillColor: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.55 : 0.72,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(color: c.hairline),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(color: c.primary),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '刷新当前目录',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading
                      ? null
                      : () => unawaited(_load(path: _pathCtrl.text.trim())),
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          // 快捷入口（主目录 / 盘符 / 根目录）
          if (listing != null && listing.shortcuts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < listing.shortcuts.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      _ShortcutPill(
                        label: listing.shortcuts[i].label,
                        selected:
                            listing.shortcuts[i].path == listing.currentPath,
                        onTap: () => unawaited(
                          _load(path: listing.shortcuts[i].path),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          Divider(height: 1, color: c.divider),
          // 子目录列表
          Expanded(
            child: _loading
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(32),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : (listing == null || listing.entries.isEmpty)
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            _error != null
                                ? '未能读取该目录，可尝试返回上级或选择其他路径。'
                                : '当前目录下没有子文件夹，可直接点击「选择当前目录」。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                        itemCount: listing.entries.length +
                            (listing.truncated ? 1 : 0),
                        separatorBuilder: (_, __) => const SizedBox(height: 2),
                        itemBuilder: (context, idx) {
                          if (idx >= listing.entries.length) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              child: Text(
                                '仅显示前 ${listing.entries.length} 个子目录，可在顶部输入框直接输入完整路径。',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            );
                          }
                          final item = listing.entries[idx];
                          return InkWell(
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.sm),
                            hoverColor: c.surfaceHover.withValues(
                              alpha: c.isDark ? 0.45 : 0.65,
                            ),
                            onTap: () => unawaited(_load(path: item.path)),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 9,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.folder_outlined,
                                    size: 18,
                                    color: c.primary,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                  ),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 16,
                                    color: c.textTertiary,
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

class _ShortcutPill extends StatelessWidget {
  const _ShortcutPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? c.primarySoft : c.surfaceSubtle,
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            border: Border.all(
              color: selected
                  ? c.primary.withValues(alpha: 0.4)
                  : c.hairline,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? c.primary : c.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
