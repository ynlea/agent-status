import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/api/rest_client.dart';
import '../../../data/prefs/settings_store.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/prefs/package_info_provider.dart';
import '../../../data/update/app_update_controller.dart';
import '../../../domain/changelog_parser.dart';
import '../../../theme/qingya_theme.dart';
import 'glass_surface.dart';

/// 弹出历史版本更新日志面板（优先即时加载随包内置的 `CHANGELOG.md`，并静默合并远端更新记录）。
Future<void> showChangelogSheet(
  BuildContext context, {
  String? highlightVersion,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 640,
    builder: (ctx) => _ChangelogSheetBody(highlightVersion: highlightVersion),
  );
}

class _ChangelogSheetBody extends ConsumerStatefulWidget {
  const _ChangelogSheetBody({this.highlightVersion});

  final String? highlightVersion;

  @override
  ConsumerState<_ChangelogSheetBody> createState() =>
      _ChangelogSheetBodyState();
}

class _ChangelogSheetBodyState extends ConsumerState<_ChangelogSheetBody> {
  List<ChangelogEntry> _bundled = const [];
  List<ReleaseHistoryItem> _remote = const [];
  final Set<String> _expanded = {};
  bool _loadingBundled = true;
  bool _syncingRemote = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAll());
  }

  Future<void> _loadAll() async {
    try {
      final raw = await rootBundle.loadString('assets/changelog/CHANGELOG.md');
      if (!mounted) return;
      final entries = parseChangelogMarkdown(raw);
      setState(() {
        _bundled = entries;
        _loadingBundled = false;
        _seedExpanded();
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingBundled = false);
    }
    unawaited(_syncRemoteHistory());
  }

  void _seedExpanded() {
    final update = ref.read(appUpdateControllerProvider);
    final entries = _merged(update);
    if (entries.isEmpty) return;
    final target = widget.highlightVersion == null
        ? ''
        : normalizeChangelogVersion(widget.highlightVersion!);
    if (target.isNotEmpty && entries.any((e) => e.normalizedVersion == target)) {
      _expanded.add(target);
    } else {
      _expanded.add(entries.first.normalizedVersion);
    }
  }

  Future<void> _syncRemoteHistory() async {
    final settings = ref.read(settingsProvider);
    if (settings.demoMode) return;
    final conn = ref.read(activeConnectionProvider);
    if (!conn.isOnlineMode || !conn.canRequestApi) return;
    if (mounted) setState(() => _syncingRemote = true);
    try {
      final client = RestClient(baseUrl: conn.baseUrl, apiKey: conn.apiKey);
      final items = await client.fetchReleaseHistory(limit: 20);
      if (!mounted) return;
      setState(() {
        _remote = items;
        _seedExpanded();
      });
    } catch (_) {
      // 离线或旧版服务端无历史接口时静默回退到随包内置日志。
    } finally {
      if (mounted) setState(() => _syncingRemote = false);
    }
  }

  List<ChangelogEntry> _merged(AppUpdateState update) {
    final res = update.checkResult;
    final pending = (res != null && res.hasUpdate && res.tag.isNotEmpty)
        ? parseSingleReleaseNotes(
            version: res.tag,
            notes: res.releaseNotes,
          )
        : null;
    return mergeChangelogEntries(
      bundled: _bundled,
      remote: _remote,
      pendingUpdate: pending,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final update = ref.watch(appUpdateControllerProvider);
    final pkgAsync = ref.watch(packageInfoProvider);
    final currentVer = pkgAsync.maybeWhen(
      data: (info) => normalizeChangelogVersion(info.version),
      orElse: () => '',
    );
    final entries = _merged(update);
    final maxBodyH = (MediaQuery.sizeOf(context).height * 0.68).clamp(260.0, 580.0);

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxBodyH + 80),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
            child: Row(
              children: [
                Icon(Icons.history_rounded, size: 19, color: c.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '更新日志',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                if (_syncingRemote)
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.8),
                    ),
                  ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: c.textTertiary),
                  visualDensity: VisualDensity.compact,
                  tooltip: '关闭',
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Flexible(
            child: _loadingBundled
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 48),
                    child: Center(child: CircularProgressIndicator()),
                  )
                : entries.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 48),
                        child: Center(
                          child: Text(
                            '暂无更新日志记录',
                            style: TextStyle(color: c.textTertiary, fontSize: 13),
                          ),
                        ),
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                        itemCount: entries.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (context, idx) {
                          final entry = entries[idx];
                          final isCurrent = currentVer.isNotEmpty &&
                              entry.normalizedVersion == currentVer;
                          final isNew = currentVer.isNotEmpty &&
                              compareChangelogVersionDesc(
                                    entry.version,
                                    currentVer,
                                  ) <
                                  0;
                          final expanded =
                              _expanded.contains(entry.normalizedVersion);
                          final res = update.checkResult;
                          final canDownload = isNew &&
                              res != null &&
                              res.hasUpdate &&
                              normalizeChangelogVersion(res.tag) ==
                                  entry.normalizedVersion &&
                              res.hasDownloadSource;

                          return _ChangelogVersionCard(
                            entry: entry,
                            isCurrent: isCurrent,
                            isNew: isNew,
                            expanded: expanded,
                            onToggle: () => setState(() {
                              if (expanded) {
                                _expanded.remove(entry.normalizedVersion);
                              } else {
                                _expanded.add(entry.normalizedVersion);
                              }
                            }),
                            onUpdate: canDownload
                                ? () {
                                    Navigator.of(context).pop();
                                    unawaited(
                                      ref
                                          .read(
                                            appUpdateControllerProvider.notifier,
                                          )
                                          .startDownload(
                                            res,
                                            backgroundOnly: true,
                                          ),
                                    );
                                  }
                                : null,
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

class _ChangelogVersionCard extends StatelessWidget {
  const _ChangelogVersionCard({
    required this.entry,
    required this.isCurrent,
    required this.isNew,
    required this.expanded,
    required this.onToggle,
    this.onUpdate,
  });

  final ChangelogEntry entry;
  final bool isCurrent;
  final bool isNew;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onUpdate;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: isNew ? c.primary.withValues(alpha: 0.45) : c.hairline,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 11, 10, 11),
              child: Row(
                children: [
                  Text(
                    entry.tag,
                    style: qingyaMonoStyle(
                      size: 14,
                      weight: FontWeight.w700,
                      color: c.textPrimary,
                      tabular: false,
                    ),
                  ),
                  if (isCurrent) ...[
                    const SizedBox(width: 8),
                    _VersionPill(
                      label: '当前版本',
                      bg: c.doneSoft,
                      fg: c.done,
                    ),
                  ] else if (isNew) ...[
                    const SizedBox(width: 8),
                    _VersionPill(
                      label: '新版本',
                      bg: c.primarySoft,
                      fg: c.primary,
                    ),
                  ],
                  const Spacer(),
                  if (entry.date.isNotEmpty)
                    Text(
                      entry.date,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  const SizedBox(width: 4),
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: c.textTertiary,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: c.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: entry.sections.isEmpty
                  ? Text(
                      entry.rawNotes.isEmpty ? '本版本暂无详细说明。' : entry.rawNotes,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.5,
                        color: c.textSecondary,
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var sIdx = 0;
                            sIdx < entry.sections.length;
                            sIdx++) ...[
                          if (sIdx > 0) const SizedBox(height: 10),
                          Text(
                            entry.sections[sIdx].title,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 6),
                          for (final item in entry.sections[sIdx].items)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 5),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (item.badgeLabel.isNotEmpty) ...[
                                    Padding(
                                      padding: const EdgeInsets.only(top: 1.5),
                                      child: _VersionPill(
                                        label: item.badgeLabel,
                                        bg: switch (item.kind) {
                                          ChangelogItemKind.added => c.doneSoft,
                                          ChangelogItemKind.changed =>
                                            c.confirmSoft,
                                          ChangelogItemKind.fixed =>
                                            c.workingSoft,
                                          ChangelogItemKind.highlight =>
                                            c.primarySoft,
                                          ChangelogItemKind.other =>
                                            c.surfaceSubtle,
                                        },
                                        fg: switch (item.kind) {
                                          ChangelogItemKind.added => c.done,
                                          ChangelogItemKind.changed => c.confirm,
                                          ChangelogItemKind.fixed => c.working,
                                          ChangelogItemKind.highlight =>
                                            c.primary,
                                          ChangelogItemKind.other =>
                                            c.textSecondary,
                                        },
                                      ),
                                    ),
                                    const SizedBox(width: 7),
                                  ],
                                  Expanded(
                                    child: Text(
                                      item.title.isNotEmpty
                                          ? '${item.title}：${item.text}'
                                          : item.text,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        height: 1.45,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                        if (onUpdate != null) ...[
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton.icon(
                              onPressed: onUpdate,
                              icon: const Icon(
                                Icons.download_rounded,
                                size: 15,
                              ),
                              label: Text(
                                '下载并更新到 ${entry.tag}',
                                style: const TextStyle(fontSize: 12.5),
                              ),
                              style: FilledButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                minimumSize: const Size(0, 32),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        ],
      ),
    );
  }
}

class _VersionPill extends StatelessWidget {
  const _VersionPill({
    required this.label,
    required this.bg,
    required this.fg,
  });

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}
